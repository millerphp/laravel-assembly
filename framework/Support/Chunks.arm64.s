// ============================================================================
//  The chunk pool (AArch64) — the bottom of the memory manager. Every byte
//  the framework allocates at run time (request arena, persistent heap,
//  response buffer) comes from here, in runs of whole 64 KiB chunks.
//  Contract: framework/View/ENGINE.md, "Memory"; layouts: mem.inc.
//
//    void        _mem_boot()                 config from the environment /
//                                            .env, reserve the region (once)
//    (ptr, err)  _chunk_alloc(bytes)         a run of round_up(bytes, 64 KiB)
//                                            bytes; err MEM_E_LIMIT / MEM_E_OS
//    void        _chunk_free(ptr, bytes)     (bytes as passed to _chunk_alloc)
//    (v, ok, suffixed) _mem_parse_size(ptr, len)   "512M", "-2000", "64k"
//    (live, peak, limit, nmadvise, released, warm) _mem_stats()
//
//  Globals: _mem_limit (MEMORY_LIMIT, bytes), _mem_req_limit
//  (MEMORY_REQUEST_LIMIT, one request's arena), _mem_item_max
//  (MEMORY_ITEM_MAX), _mem_cache_size (DB_CACHE_SIZE, PRAGMA cache_size
//  semantics), _mem_pool (MP_*).
//
//  Address space: MEMORY_LIMIT (at most 64 GiB) is reserved once with
//  PROT_READ|WRITE, MAP_PRIVATE|ANON|NORESERVE — nothing is committed until
//  touched. Runs are carved from it with a bump pointer. If the reservation
//  fails it is retried at half the size down to 16 MiB; when the region is
//  exhausted (or missing) a run is its own mmap. Runs are never unmapped.
//
//  Freed runs: the 4 MiB most recently freed stay committed on the warm list
//  (LIFO, first fit, split from the back); the rest are given back to the
//  kernel with madvise(MADV_RELEASE) — MADV_DONTNEED on Linux, MADV_FREE on
//  macOS — and go on the cold list (address-ordered, neighbours coalesced).
//  Run descriptors live in a separate node array, so a released run is never
//  touched again until it is handed out.
//
//  Accounting: MP_LIVE = bytes in live runs; a run that would take it past
//  MEMORY_LIMIT is refused (MEM_E_LIMIT). The single-allocation cap
//  (MEMORY_ITEM_MAX) is checked by the arena and the heap, which know the
//  caller's size.
//
//  Threads (phase T): every list and MP_LIVE/MP_PEAK change happens under
//  MP_LOCK, a test-and-test-and-set spinlock on a 32-bit word with
//  ldaxr/stxr acquire and stlr release (no LSE needed). The word's values
//  0 free / 1 held (2 = held with sleepers stays reserved). Phase T kept
//  the spinlock (critical sections are a few list operations) but a waiter
//  that spun 64 rounds gives its CPU away (_spin_pause: sched_yield), so an
//  owner preempted under oversubscription runs again. The lock is never held across a system call: mmap and madvise
//  run outside it, on runs no other thread can see yet. Counters touched
//  outside the lock (MP_NMADV, MP_RELEASED, MP_NMAP) use ldxr/stxr loops.
// ============================================================================
.include "laravel.inc"
.include "mem.inc"

// run descriptor node (the node array, NODES_MAX of them)
.equ ND_ADDR,  0
.equ ND_SIZE,  8
.equ ND_NEXT,  16
.equ ND_SIZEOF, 32
.equ NODES_MAX, 65536              // 2 MiB of address space, committed as used

SECTION_DATA
.p2align 6
.globl _mem_pool, _mem_limit, _mem_item_max, _mem_cache_size, _mem_debug, _mem_req_limit
_mem_pool:       .space MP_SIZE
_mem_debug:      .quad 0            // MEMORY_DEBUG set: _mem_debug_line prints
_mem_limit:      .quad MEM_DEF_LIMIT
_mem_item_max:   .quad MEM_DEF_ITEM
_mem_req_limit:  .quad MEM_DEF_REQ      // MEMORY_REQUEST_LIMIT (per request: PHP's memory_limit)
_mem_cache_size: .quad MEM_DEF_CACHE
ck_nodes:        .quad 0            // the node array
ck_nnext:        .quad 0            // nodes handed out so far
ck_nfree:        .quad 0            // recycled nodes (ND_NEXT chain)

SECTION_TEXT

// ---------------------------------------------------------------------------
//  lock, atomics (leaf)
// ---------------------------------------------------------------------------

// void ck_lock(word*) — clobbers w9, w10
ck_lock:
1:  mov w10, #1
    ldaxr w9, [x0]
    cbnz w9, 2f
    stxr w9, w10, [x0]
    cbnz w9, 1b
    ret
2:  clrex
    mov x10, #64
3:  yield
    ldr w9, [x0]
    cbz w9, 1b
    subs x10, x10, #1
    b.ne 3b
    stp x29, x30, [sp, #-16]!       // still held (its owner may be preempted):
    bl _spin_pause                  // give the CPU away (keeps every register)
    ldp x29, x30, [sp], #16
    b 2b

// void ck_unlock(word*)
ck_unlock:
    stlr wzr, [x0]
    ret

// void ck_atomic_add(quad*, delta) — clobbers x9, w10
ck_atomic_add:
1:  ldxr x9, [x0]
    add x9, x9, x1
    stxr w10, x9, [x0]
    cbnz w10, 1b
    ret

// ---------------------------------------------------------------------------
//  run descriptor nodes (called under the lock; leaf)
// ---------------------------------------------------------------------------

// node|0 nd_get() — clobbers x9-x11
nd_get:
    LDG x0, ck_nfree
    cbz x0, 1f
    ldr x9, [x0, #ND_NEXT]
    STG x9, ck_nfree, x10
    ret
1:  LDG x9, ck_nodes
    cbz x9, 2f
    LDG x10, ck_nnext
    mov x11, #NODES_MAX
    cmp x10, x11
    b.hs 2f
    add x11, x10, #1
    STG x11, ck_nnext, x0
    add x0, x9, x10, lsl #5
    ret
2:  mov x0, #0
    ret

// void nd_put(node) — clobbers x9, x10
nd_put:
    LDG x9, ck_nfree
    str x9, [x0, #ND_NEXT]
    STG x0, ck_nfree, x10
    ret

// ---------------------------------------------------------------------------
//  configuration
// ---------------------------------------------------------------------------

// (value, ok, suffixed) _mem_parse_size(ptr, len) — leaf. Optional
// surrounding blanks, an optional '-', decimal digits, an optional K / M / G
// (either case: ×1024, ×1024², ×1024³, as PHP's ini sizes). ok = 0 when
// malformed; suffixed = 1 when a suffix was given.
FN _mem_parse_size
    add x9, x0, x1                  // end
1:  cmp x0, x9                      // leading blanks
    b.hs 90f
    ldrb w10, [x0]
    cmp w10, #32
    b.eq 2f
    cmp w10, #9
    b.ne 3f
2:  add x0, x0, #1
    b 1b
3:  sub x11, x9, #1                 // trailing blanks
    ldrb w10, [x11]
    cmp w10, #32
    b.eq 4f
    cmp w10, #9
    b.ne 5f
4:  mov x9, x11
    b 3b
5:  mov x12, #0                     // negative?
    ldrb w10, [x0]
    cmp w10, #45
    b.ne 6f
    mov x12, #1
    add x0, x0, #1
6:  mov x13, #0                     // value
    mov x14, #0                     // digits seen
    mov x15, #10
7:  cmp x0, x9
    b.hs 8f
    ldrb w10, [x0]
    sub w10, w10, #48
    cmp w10, #9
    b.hi 8f
    umulh x11, x13, x15             // saturate at 2^62
    cbnz x11, 73f                   // value*10 overflowed: saturate
    mul x13, x13, x15
    add x13, x13, x10
    lsr x11, x13, #62
    cbz x11, 72f
73: mov x13, #0x4000000000000000
72: add x14, x14, #1
    add x0, x0, #1
    b 7b
8:  cbz x14, 90f
    mov x2, #0
    cmp x0, x9
    b.eq 89f
    ldrb w10, [x0], #1
    orr w10, w10, #0x20             // lower case
    mov x11, #10
    cmp w10, #107                   // k
    b.eq 81f
    mov x11, #20
    cmp w10, #109                   // m
    b.eq 81f
    mov x11, #30
    cmp w10, #103                   // g
    b.ne 90f
81: cmp x0, x9
    b.ne 90f
    mov x2, #1
    lsr x10, x13, #32               // saturate
    cbnz x10, 82f
    lsl x13, x13, x11
    b 89f
82: mov x13, #0x4000000000000000
89: cmp x12, #0
    cneg x0, x13, ne
    mov x1, #1
    ret
90: mov x0, #0
    mov x1, #0
    mov x2, #0
    ret

// (value, ok, suffixed) env_size(name_cstr)
env_size:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _env
    cbz x0, 1f
    bl _mem_parse_size
    ldp x29, x30, [sp], #16
    ret
1:  mov x1, #0
    mov x2, #0
    ldp x29, x30, [sp], #16
    ret

// void _mem_boot() — MEMORY_LIMIT, MEMORY_REQUEST_LIMIT, MEMORY_ITEM_MAX,
// DB_CACHE_SIZE from the
// environment / .env (call after _env_load), then the reservation. Runs
// once; _chunk_alloc calls it if nobody did.
FN _mem_boot
    ENTER
    LA x19, _mem_pool
    ldr x9, [x19, #MP_INIT]
    cbnz x9, 99f
    mov x9, #1
    str x9, [x19, #MP_INIT]
    // MEMORY_LIMIT: bytes; -1 = unlimited; at least MEM_MIN_LIMIT
    LSTR x0, "MEMORY_LIMIT"
    bl env_size
    cbz x1, 2f
    cmn x0, #1
    b.ne 1f
    mov x0, #MEM_UNLIMITED
    b 11f
1:  mov x9, #MEM_MIN_LIMIT
    cmp x0, x9
    csel x0, x9, x0, lt
11: STG x0, _mem_limit, x9
    // MEMORY_REQUEST_LIMIT: one request's arena; -1 = unlimited; at least
    // MEM_MIN_LIMIT
2:  LSTR x0, "MEMORY_REQUEST_LIMIT"
    bl env_size
    cbz x1, 22f
    cmn x0, #1
    b.ne 12f
    mov x0, #MEM_UNLIMITED
    b 13f
12: mov x9, #MEM_MIN_LIMIT
    cmp x0, x9
    csel x0, x9, x0, lt
13: STG x0, _mem_req_limit, x9
    // MEMORY_ITEM_MAX: bytes; -1 (or 0) = no cap beyond the limit
22: LSTR x0, "MEMORY_ITEM_MAX"
    bl env_size
    cbz x1, 3f
    cmp x0, #0
    b.gt 21f
    mov x0, #MEM_UNLIMITED
21: STG x0, _mem_item_max, x9
    // DB_CACHE_SIZE: PRAGMA cache_size semantics (pages, or -KiB); with a
    // K/M/G suffix it is a byte budget: -(bytes / 1024)
3:  LSTR x0, "DB_CACHE_SIZE"
    bl env_size
    cbz x1, 4f
    cbz x2, 31f
    asr x0, x0, #10
    cmp x0, #0
    cneg x0, x0, gt
31: mov x9, #0x7fffffff             // an int, as SQLite's
    cmp x0, x9
    csel x0, x9, x0, gt
    mov x9, #-0x80000000
    cmp x0, x9
    csel x0, x9, x0, lt
    STG x0, _mem_cache_size, x9
    // MEMORY_DEBUG: anything but empty / 0 / false
4:  LSTR x0, "MEMORY_DEBUG"
    bl _env
    cbz x1, 41f
    cmp x1, #1
    b.ne 40f
    ldrb w9, [x0]
    cmp w9, #48
    b.eq 41f
40: cmp x1, #5
    b.ne 401f
    LSTR x2, "false"
    bl _slice_eq_cstr
    cbnz x0, 41f
401: mov x9, #1
    STG x9, _mem_debug, x10
    // the node array
41: mov x0, #0
    mov x1, #(NODES_MAX * ND_SIZEOF)
    mov x2, #(PROT_READ | PROT_WRITE)
    mov x3, #(MAP_PRIVATE | MAP_ANON | MAP_NORESERVE)
    bl _sys_mmap
    tbnz x0, #63, 5f
    STG x0, ck_nodes, x9
    // the region: MEMORY_LIMIT of address space (≤ 64 GiB), halved on refusal
5:  LDG x20, _mem_limit
    mov x9, #MEM_RESV_MAX
    cmp x20, x9
    csel x20, x9, x20, hi
    mov x9, #MEM_CHUNK_MASK
    add x20, x20, x9
    and x20, x20, #~MEM_CHUNK_MASK
6:  mov x9, #MEM_RESV_MIN
    cmp x20, x9
    b.lo 99f                        // no region: every run is its own mmap
    mov x0, #0
    mov x1, x20
    mov x2, #(PROT_READ | PROT_WRITE)
    mov x3, #(MAP_PRIVATE | MAP_ANON | MAP_NORESERVE)
    bl _sys_mmap
    tbz x0, #63, 7f
    lsr x20, x20, #1
    and x20, x20, #~MEM_CHUNK_MASK
    b 6b
7:  str x0, [x19, #MP_BASE]
    str x0, [x19, #MP_BUMP]
    add x9, x0, x20
    str x9, [x19, #MP_END]
    str x20, [x19, #MP_RESV]
99: LEAVE

// ---------------------------------------------------------------------------
//  runs
// ---------------------------------------------------------------------------

// (ptr, err) _chunk_alloc(bytes)
FN _chunk_alloc
    ENTER
    mov x19, x0
    LA x20, _mem_pool
    ldr x9, [x20, #MP_INIT]
    cbnz x9, 1f
    bl _mem_boot
1:  mov x9, #MEM_UNLIMITED          // absurd sizes: over any limit
    cmp x19, x9
    b.hs 92f
    cmp x19, #1
    csinc x19, x19, xzr, hs
    mov x9, #MEM_CHUNK_MASK
    add x19, x19, x9
    and x19, x19, #~MEM_CHUNK_MASK  // x19 = run size
    mov x0, x20
    bl ck_lock
    ldr x9, [x20, #MP_LIVE]
    add x21, x9, x19                // live after
    LDG x10, _mem_limit
    cmp x21, x10
    b.hi 91f
    // the warm list (LIFO), then the cold list (by address): first fit,
    // a larger run is split from its back
    add x22, x20, #MP_WARM
    mov x23, #MP_WARMB
2:  mov x12, x22                    // x12 = address of the link
3:  ldr x13, [x12]
    cbz x13, 5f
    ldr x14, [x13, #ND_SIZE]
    cmp x14, x19
    b.hs 4f
    add x12, x13, #ND_NEXT
    b 3b
4:  ldr x15, [x20, x23]
    sub x15, x15, x19
    str x15, [x20, x23]
    ldr x0, [x13, #ND_ADDR]
    sub x14, x14, x19
    cbz x14, 41f
    str x14, [x13, #ND_SIZE]        // keep the front, hand out the back
    add x0, x0, x14
    b 8f
41: ldr x15, [x13, #ND_NEXT]        // exact: unlink, recycle the node
    str x15, [x12]
    mov x24, x0
    mov x0, x13
    bl nd_put
    mov x0, x24
    b 8f
5:  cmp x23, #MP_COLDB
    b.eq 6f
    add x22, x20, #MP_COLD
    mov x23, #MP_COLDB
    b 2b
    // the region's bump pointer
6:  ldr x13, [x20, #MP_BUMP]
    ldr x14, [x20, #MP_END]
    sub x15, x14, x13
    cmp x15, x19
    b.lo 7f
    add x15, x13, x19
    str x15, [x20, #MP_BUMP]
    mov x0, x13
    b 8f
    // beyond the region: a mapping of its own (the live bytes are claimed
    // first, so a concurrent caller sees them)
7:  str x21, [x20, #MP_LIVE]
    ldr x9, [x20, #MP_PEAK]
    cmp x21, x9
    csel x9, x21, x9, hi
    str x9, [x20, #MP_PEAK]
    mov x0, x20
    bl ck_unlock
    mov x0, #0
    mov x1, x19
    mov x2, #(PROT_READ | PROT_WRITE)
    mov x3, #(MAP_PRIVATE | MAP_ANON)
    bl _sys_mmap
    tbnz x0, #63, 71f
    mov x21, x0
    add x0, x20, #MP_NMAP
    mov x1, #1
    bl ck_atomic_add
    mov x0, x21
    mov x1, #MEM_OK
    LEAVE
71: mov x0, x20
    bl ck_lock
    ldr x9, [x20, #MP_LIVE]
    sub x9, x9, x19
    str x9, [x20, #MP_LIVE]
    mov x0, x20
    bl ck_unlock
    mov x0, #0
    mov x1, #MEM_E_OS
    LEAVE
8:  str x21, [x20, #MP_LIVE]
    ldr x9, [x20, #MP_PEAK]
    cmp x21, x9
    csel x9, x21, x9, hi
    str x9, [x20, #MP_PEAK]
    mov x21, x0
    mov x0, x20
    bl ck_unlock
    mov x0, x21
    mov x1, #MEM_OK
    LEAVE
91: mov x0, x20
    bl ck_unlock
92: mov x0, #0
    mov x1, #MEM_E_LIMIT
    LEAVE

// void _chunk_free(ptr, bytes) — 0 is ignored
FN _chunk_free
    ENTER
    cbz x0, 99f
    mov x19, x0
    cmp x1, #1
    csinc x1, x1, xzr, hs
    mov x9, #MEM_CHUNK_MASK
    add x20, x1, x9
    and x20, x20, #~MEM_CHUNK_MASK  // x20 = run size
    LA x21, _mem_pool
    mov x0, x21
    bl ck_lock
    ldr x9, [x21, #MP_LIVE]
    sub x9, x9, x20
    str x9, [x21, #MP_LIVE]
    ldr x22, [x21, #MP_WARMB]       // room on the warm list?
    add x22, x22, x20
    mov x10, #MEM_WARM_MAX
    cmp x22, x10
    b.hi 2f
    bl nd_get
    cbz x0, 2f
    str x22, [x21, #MP_WARMB]
    stp x19, x20, [x0, #ND_ADDR]
    ldr x10, [x21, #MP_WARM]
    str x10, [x0, #ND_NEXT]
    str x0, [x21, #MP_WARM]
    mov x0, x21
    bl ck_unlock
    LEAVE
    // cold: give the pages back first (the run is ours alone until listed)
2:  mov x0, x21
    bl ck_unlock
    mov x0, x19
    mov x1, x20
    mov x2, #MADV_RELEASE
    bl _sys_madvise
    add x0, x21, #MP_NMADV
    mov x1, #1
    bl ck_atomic_add
    add x0, x21, #MP_RELEASED
    mov x1, x20
    bl ck_atomic_add
    mov x0, x21
    bl ck_lock
    ldr x9, [x21, #MP_COLDB]
    add x9, x9, x20
    str x9, [x21, #MP_COLDB]
    // insert by address: x22 = link, x23 = previous node (0 = head)
    add x22, x21, #MP_COLD
    mov x23, #0
3:  ldr x24, [x22]
    cbz x24, 4f
    ldr x9, [x24, #ND_ADDR]
    cmp x9, x19
    b.hi 4f
    mov x23, x24
    add x22, x24, #ND_NEXT
    b 3b
    // x24 = next (or 0). Merge into the previous run when adjacent.
4:  cbz x23, 5f
    ldp x9, x10, [x23, #ND_ADDR]
    add x9, x9, x10
    cmp x9, x19
    b.ne 5f
    add x10, x10, x20
    str x10, [x23, #ND_SIZE]
    mov x25, x23                    // the merged node
    b 6f
5:  bl nd_get
    cbz x0, 9f                      // no node left: the run's address space is lost
    stp x19, x20, [x0, #ND_ADDR]
    str x24, [x0, #ND_NEXT]
    str x0, [x22]
    mov x25, x0
    // ... and the next one into it
6:  cbz x24, 9f
    ldp x9, x10, [x25, #ND_ADDR]
    add x9, x9, x10
    ldr x11, [x24, #ND_ADDR]
    cmp x9, x11
    b.ne 9f
    ldr x11, [x24, #ND_SIZE]
    add x10, x10, x11
    str x10, [x25, #ND_SIZE]
    ldr x11, [x24, #ND_NEXT]
    str x11, [x25, #ND_NEXT]
    mov x0, x24
    bl nd_put
9:  mov x0, x21
    bl ck_unlock
99: LEAVE

// (live, peak, limit, nmadvise, released, warm) _mem_stats()
FN _mem_stats
    LA x9, _mem_pool
    ldr x0, [x9, #MP_LIVE]
    ldr x1, [x9, #MP_PEAK]
    LDG x2, _mem_limit
    ldr x3, [x9, #MP_NMADV]
    ldr x4, [x9, #MP_RELEASED]
    ldr x5, [x9, #MP_WARMB]
    ret

// void _mem_debug_line() — with MEMORY_DEBUG set, one line on stderr:
// "memory: live=… peak=… arena=… heap=… warm=… madvise=… released=…"
FN _mem_debug_line
    LDG x9, _mem_debug
    cbnz x9, 1f
    ret
1:  ENTER
    sub sp, sp, #256
    mov x19, sp
    mov x0, x19
    LSTR x1, "memory: live="
    bl _buf_cstr
    LA x20, _mem_pool
    ldr x1, [x20, #MP_LIVE]
    bl _buf_uint
    LSTR x1, " peak="
    bl _buf_cstr
    ldr x1, [x20, #MP_PEAK]
    bl _buf_uint
    LSTR x1, " arena="
    bl _buf_cstr
    TCTX x9
    add x9, x9, #TC_ARENA
    ldr x1, [x9, #ARN_BYTES]
    bl _buf_uint
    LSTR x1, " heap="
    bl _buf_cstr
    LDG x1, _heap_reserved
    bl _buf_uint
    LSTR x1, " warm="
    bl _buf_cstr
    ldr x1, [x20, #MP_WARMB]
    bl _buf_uint
    LSTR x1, " madvise="
    bl _buf_cstr
    ldr x1, [x20, #MP_NMADV]
    bl _buf_uint
    LSTR x1, " released="
    bl _buf_cstr
    ldr x1, [x20, #MP_RELEASED]
    bl _buf_uint
    mov w9, #10
    strb w9, [x0], #1
    sub x2, x0, x19
    mov x1, x19
    mov x0, #2
    bl _write_all
    add sp, sp, #256
    LEAVE
