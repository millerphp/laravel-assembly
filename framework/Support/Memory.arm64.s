// ============================================================================
//  Illuminate\Support\Memory + Filesystem
//  A per-request bump arena (reset after each request), file loading, stdout.
// ============================================================================
.include "laravel.inc"
.include "mem.inc"

//  The request arena: bump allocation over a chain of chunk-pool blocks.
//
//    ptr  _arena_alloc(size)    16-byte aligned, NOT zeroed. Fast path: one
//                               compare against the current block's end.
//                               A size above MEMORY_ITEM_MAX, or a block the
//                               pool refuses (MEMORY_LIMIT), or a new block
//                               past MEMORY_REQUEST_LIMIT (this request's
//                               arena), fails: under a
//                               _mem_catch that is PHP's fatal "Allowed
//                               memory size ..." (a longjmp to the catch);
//                               otherwise (or inside _mem_nothrow_begin/end)
//                               0 is returned and ARN_ERR says why.
//    void _arena_reset()        everything allocated since the last reset is
//                               gone; the first block (ARENA_KEEP, 1 MiB)
//                               stays, the others go back to the pool
//    (ptr, len) _arena_dup(ptr, len)
//    err  _arena_error()        MEM_E_* of the last failure
//
//  Blocks are ARENA_BLOCK (1 MiB) runs; an allocation above ARENA_BIG
//  (256 KiB) gets a run of its own, leaving the current block in use. The
//  arena never grows an allocation in place: callers that need a bigger
//  buffer allocate a new one and copy (the string builders already do), so
//  no code depends on consecutive allocations being adjacent.
//
//  Fatal errors:
//    0/1  _mem_catch(buf)       setjmp-like: 0 now, 1 when a fatal memory
//                               error unwound to here (buf: MEMJMP_SIZE bytes
//                               in the caller's frame; one shot — call again
//                               to re-arm). Registers x19-x30, sp, d8-d15
//                               are as they were at the call.
//    void _mem_uncatch()
//    void _mem_nothrow_begin() / _mem_nothrow_end()  nestable: failures
//                               return 0 even under a catch (the SQL engine
//                               reports SQLITE_NOMEM / TOOBIG itself)
//    noreturn-or-0 _mem_fail(size, reason)   what _arena_alloc does on
//                               failure, for other allocators (response body)
//    (ptr, len) _mem_fatal_message()   "Allowed memory size of <limit> bytes
//                               exhausted (tried to allocate <n> bytes)"
//
//  Threads: the arena is per thread — it lives in the thread's context at
//  TC_ARENA (thread.inc), as do the fatal message buffers; only
//  _chunk_alloc / _chunk_free are shared.
.macro ARENA_CTX reg
    TCTX \reg
    add \reg, \reg, #TC_ARENA
.endm

// void _arena_reset()
FN _arena_reset
    ARENA_CTX x9
    ldr x10, [x9, #ARN_FIRST]
    cbz x10, 9f
    ldr x11, [x10]                  // more blocks than the first?
    cbnz x11, ar_reset_slow
    add x12, x10, #ARENA_HDR
    ldr x13, [x10, #8]
    add x13, x10, x13
    stp x12, x13, [x9, #ARN_PTR]
    str x10, [x9, #ARN_CUR]
9:  ret

ar_reset_slow:
    ENTER
    mov x19, x9
    mov x20, x10
    ldr x21, [x20]                  // the blocks after the first
    str xzr, [x20]
1:  cbz x21, 2f
    mov x0, x21
    ldr x1, [x21, #8]
    ldr x21, [x21]
    ldr x9, [x19, #ARN_BYTES]
    sub x9, x9, x1
    str x9, [x19, #ARN_BYTES]
    bl _chunk_free
    b 1b
2:  str xzr, [x19, #ARN_EBYTES]     // the engine's blocks went too
    add x12, x20, #ARENA_HDR
    ldr x13, [x20, #8]
    add x13, x20, x13
    stp x12, x13, [x19, #ARN_PTR]
    str x20, [x19, #ARN_CUR]
    LEAVE

// void _arena_release() — every block back to the pool, the first included
// (a worker thread that exits, phase T)
FN _arena_release
    ENTER
    bl _arena_reset
    ARENA_CTX x19
    ldr x0, [x19, #ARN_FIRST]
    cbz x0, 9f
    ldr x1, [x0, #8]
    bl _chunk_free
    stp xzr, xzr, [x19, #ARN_PTR]
    stp xzr, xzr, [x19, #ARN_CUR]
    str xzr, [x19, #ARN_BYTES]
    str xzr, [x19, #ARN_EBYTES]
9:  LEAVE

// ptr _arena_alloc(size)
FN _arena_alloc
    adds x0, x0, #15
    b.cs 1f
    and x0, x0, #0xfffffffffffffff0
    ARENA_CTX x9
    ldp x10, x11, [x9, #ARN_PTR]
    add x12, x10, x0
    cmp x12, x11
    b.hs ar_slow                    // (also: no block yet, ptr = end = 0)
    str x12, [x9, #ARN_PTR]
    mov x0, x10
    ret
1:  mov x0, #-1                     // size wrapped: certainly too big

// the slow path: x0 = aligned size (or wrapped: huge)
ar_slow:
    ENTER
    mov x19, x0
    ARENA_CTX x20
    ldr x9, [x20, #ARN_FIRST]
    cbnz x9, 2f
    mov x0, #ARENA_KEEP             // the first block
    bl _chunk_alloc
    cbz x0, 80f
    mov x9, #ARENA_KEEP
    stp xzr, x9, [x0]
    str x0, [x20, #ARN_FIRST]
    str x0, [x20, #ARN_CUR]
    add x10, x0, #ARENA_HDR
    add x11, x0, x9
    stp x10, x11, [x20, #ARN_PTR]
    str x9, [x20, #ARN_BYTES]
2:  ldp x10, x11, [x20, #ARN_PTR]   // fits after all (exactly at the end)?
    sub x12, x11, x10
    cmp x19, x12
    b.hi 3f
    add x12, x10, x19
    str x12, [x20, #ARN_PTR]
    mov x0, x10
    LEAVE
3:  LDG x9, _mem_item_max
    cmp x19, x9
    b.hi 81f
    add x21, x19, #ARENA_HDR        // a new block: own run or ARENA_BLOCK
    mov x22, #ARENA_BLOCK
    mov x9, #ARENA_BIG
    cmp x19, x9
    csel x22, x21, x22, hi
    mov x9, #MEM_CHUNK_MASK
    add x22, x22, x9
    and x22, x22, #~MEM_CHUNK_MASK
    ldr x9, [x20, #ARN_ENGINE]      // MEMORY_REQUEST_LIMIT: this request's
    cbnz x9, 5f                     // arena (PHP's per-request memory_limit),
    ldr x9, [x20, #ARN_BYTES]       // not counting the SQL engine's blocks
    ldr x10, [x20, #ARN_EBYTES]     // (PHP doesn't count SQLite's memory)
    sub x9, x9, x10
    adds x9, x9, x22
    b.cs 83f
    LDG x10, _mem_req_limit
    cmp x9, x10
    b.hi 83f
5:  mov x0, x22
    bl _chunk_alloc
    cbz x0, 80f
    ldr x9, [x20, #ARN_ENGINE]      // an engine block
    cbz x9, 6f
    ldr x9, [x20, #ARN_EBYTES]
    add x9, x9, x22
    str x9, [x20, #ARN_EBYTES]
6:
    ldr x9, [x20, #ARN_FIRST]       // chain it after the first block
    ldr x10, [x9]
    stp x10, x22, [x0]
    str x0, [x9]
    ldr x9, [x20, #ARN_BYTES]
    add x9, x9, x22
    str x9, [x20, #ARN_BYTES]
    add x23, x0, #ARENA_HDR         // the result
    mov x9, #ARENA_BIG
    cmp x19, x9
    b.hi 4f                         // own run: the current block stays
    str x0, [x20, #ARN_CUR]
    add x10, x23, x19
    add x11, x0, x22
    stp x10, x11, [x20, #ARN_PTR]
4:  mov x0, x23
    LEAVE
80: mov x1, x1                      // x1 = the pool's reason
    b 82f
81: mov x1, #MEM_E_ITEM
    b 82f
83: mov x1, #MEM_E_REQ
82: str x1, [x20, #ARN_ERR]
    mov x0, x19
    bl _mem_fail
    LEAVE

// 0 _mem_fail(size, reason) — a failed allocation of `size` bytes: under a
// _mem_catch (and outside nothrow) PHP's fatal error, else 0
FN _mem_fail
    ARENA_CTX x9
    str x1, [x9, #ARN_ERR]
    str xzr, [x9, #ARN_ENGINE]      // _sql_alloc's flag: it may not return
    ldr x10, [x9, #ARN_JMP]
    cbz x10, 9f
    ldr x11, [x9, #ARN_NOTHROW]
    cbnz x11, 9f
    str xzr, [x9, #ARN_JMP]         // one shot
    // PHP's number: a zend_string of this size is size + 24 bytes; above
    // ZEND_MM_MAX_LARGE_SIZE (2 MiB - 4 KiB) it is a huge block rounded to
    // 4 KiB, below that the failing request is a new 2 MiB chunk
    adds x0, x0, #24
    b.cs 1f
    movz x11, #0xf000
    movk x11, #0x1f, lsl #16        // 2093056
    cmp x0, x11
    b.ls 1f
    mov x11, #0xfff
    adds x0, x0, x11
    b.cs 1f
    and x0, x0, #~0xfff
    b 2f
1:  mov x0, #0x200000
2:  TSTG x0, Tl_fatal_tried, x11
    mov x0, x10
    b mem_longjmp
9:  mov x0, #0
    ret

// cap _mem_grow(cap, need) — leaf: the capacity a growing buffer should
// move to: max(2 cap, need), but not past MEMORY_ITEM_MAX - 64 while need
// fits under that (doubling must not fail where the exact size would not;
// the 64 bytes leave room for a caller's NUL / header)
FN _mem_grow
    lsl x9, x0, #1
    cmp x9, x1
    csel x9, x1, x9, lo
    LDG x10, _mem_item_max
    sub x10, x10, #64
    cmp x9, x10
    b.ls 1f
    cmp x1, x10
    csel x9, x10, x1, ls
1:  mov x0, x9
    ret

// err _arena_error()
FN _arena_error
    ARENA_CTX x9
    ldr x0, [x9, #ARN_ERR]
    ret

// 0 _mem_catch(buf) / 1 when a fatal error unwinds to it
FN _mem_catch
    stp x19, x20, [x0]
    stp x21, x22, [x0, #16]
    stp x23, x24, [x0, #32]
    stp x25, x26, [x0, #48]
    stp x27, x28, [x0, #64]
    stp x29, x30, [x0, #80]
    mov x9, sp
    str x9, [x0, #96]
    stp d8, d9, [x0, #112]
    stp d10, d11, [x0, #128]
    stp d12, d13, [x0, #144]
    stp d14, d15, [x0, #160]
    ARENA_CTX x9
    str x0, [x9, #ARN_JMP]
    mov x0, #0
    ret

// noreturn mem_longjmp(buf) — _mem_catch returns 1
mem_longjmp:
    ldp x19, x20, [x0]
    ldp x21, x22, [x0, #16]
    ldp x23, x24, [x0, #32]
    ldp x25, x26, [x0, #48]
    ldp x27, x28, [x0, #64]
    ldp x29, x30, [x0, #80]
    ldr x9, [x0, #96]
    mov sp, x9
    ldp d8, d9, [x0, #112]
    ldp d10, d11, [x0, #128]
    ldp d12, d13, [x0, #144]
    ldp d14, d15, [x0, #160]
    mov x0, #1
    ret

// void _mem_uncatch()
FN _mem_uncatch
    ARENA_CTX x9
    str xzr, [x9, #ARN_JMP]
    ret

// void _mem_nothrow_begin() / _mem_nothrow_end()
FN _mem_nothrow_begin
    ARENA_CTX x9
    ldr x10, [x9, #ARN_NOTHROW]
    add x10, x10, #1
    str x10, [x9, #ARN_NOTHROW]
    ret

FN _mem_nothrow_end
    ARENA_CTX x9
    ldr x10, [x9, #ARN_NOTHROW]
    cbz x10, 1f
    sub x10, x10, #1
    str x10, [x9, #ARN_NOTHROW]
1:  ret

// (ptr, len) _mem_fatal_message() — PHP's text for the last fatal
FN _mem_fatal_message
    ENTER
    TLA x19, Tl_fatal_msg
    mov x0, x19
    LSTR x1, "Allowed memory size of "
    bl _buf_cstr
    mov x20, x0
    LDG x0, _mem_limit              // the limit that was hit: the request's
    ARENA_CTX x9                    // (MEM_E_REQ) or the process's
    ldr x9, [x9, #ARN_ERR]
    cmp x9, #MEM_E_REQ
    b.ne 1f
    LDG x0, _mem_req_limit
1:  mov x1, x20
    bl _uint_to_str
    add x0, x20, x0
    LSTR x1, " bytes exhausted (tried to allocate "
    bl _buf_cstr
    mov x20, x0
    TLDG x0, Tl_fatal_tried
    mov x1, x20
    bl _uint_to_str
    add x0, x20, x0
    LSTR x1, " bytes)"
    bl _buf_cstr
    strb wzr, [x0]
    sub x1, x0, x19
    mov x0, x19
    LEAVE

// void _mem_fatal_log() — "PHP Fatal error:  <message>" on stderr, as PHP
// logs it
FN _mem_fatal_log
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    LA x0, _log_mutex               // the three writes stay one line (threads)
    bl _mutex_lock
    mov x0, #2
    LSTR x1, "PHP Fatal error:  "
    mov x2, #18
    bl _write_all
    bl _mem_fatal_message
    mov x2, x1
    mov x1, x0
    mov x0, #2
    bl _write_all
    mov x0, #2
    LSTR x1, "\n"
    mov x2, #1
    bl _write_all
    LA x0, _log_mutex
    bl _mutex_unlock
    ldp x29, x30, [sp], #16
    ret

// (ptr, len) _arena_dup(ptr, len) — copy a slice into the arena, NUL-terminated
FN _arena_dup
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov x19, x0
    mov x20, x1
    add x0, x1, #1
    bl _arena_alloc
    cbz x0, 1f
    mov x1, x19
    mov x2, x20
    mov x19, x0
    bl _mem_copy
    strb wzr, [x0]
    mov x0, x19
    mov x1, x20
1:  ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// (ptr, len) _fd_read_heap(fd) — everything up to EOF into a persistent-
// heap buffer (NUL-terminated, grown by doubling); ptr 0 on failure. Free
// it with _heap_free.
FN _fd_read_heap
    ENTER
    mov x19, x0
    mov x22, #0x10000               // capacity
    mov x0, x22
    bl _heap_alloc
    cbz x0, 9f
    mov x20, x0
    mov x21, #0                     // length
1:  sub x2, x22, x21
    sub x2, x2, #1
    cbnz x2, 2f
    lsl x23, x22, #1                // full: double
    mov x0, x23
    bl _heap_alloc
    cbz x0, 8f
    mov x24, x0
    mov x1, x20
    mov x2, x21
    bl _mem_copy
    mov x0, x20
    bl _heap_free
    mov x20, x24
    mov x22, x23
    b 1b
2:  mov x0, x19
    add x1, x20, x21
    bl _read
    cmp x0, #0
    b.lt 8f
    b.eq 3f
    add x21, x21, x0
    b 1b
3:  strb wzr, [x20, x21]
    mov x0, x20
    mov x1, x21
    LEAVE
8:  mov x0, x20
    bl _heap_free
9:  mov x0, #0
    mov x1, #0
    LEAVE

// (ptr, len) _file_read_heap(path_cstr) — a whole file into the persistent
// heap (for data that must outlive arena resets); ptr 0 on failure
FN _file_read_heap
    ENTER
    mov x1, #0                      // O_RDONLY
    bl _open
    sxtw x19, w0
    tbnz x19, #63, 9f
    mov x0, x19
    bl _fd_read_heap
    mov x20, x0
    mov x21, x1
    mov x0, x19
    bl _close
    mov x0, x20
    mov x1, x21
    LEAVE
9:  mov x0, #0
    mov x1, #0
    LEAVE

// (ptr, len) _file_read(path_cstr) — whole file into the arena, ptr=0 on failure
FN _file_read
    ENTER
    mov x1, #0                      // O_RDONLY
    bl _open
    sxtw x19, w0
    tbnz x19, #63, 8f
    mov x0, x19
    mov x1, #0
    mov x2, #2                      // SEEK_END
    bl _lseek
    mov x20, x0
    tbnz x20, #63, 7f
    mov x0, x19
    mov x1, #0
    mov x2, #0                      // SEEK_SET
    bl _lseek
    add x0, x20, #1
    bl _arena_alloc
    cbz x0, 7f
    mov x21, x0
    mov x22, #0
1:  cmp x22, x20
    b.hs 2f
    mov x0, x19
    add x1, x21, x22
    sub x2, x20, x22
    bl _read
    cmp x0, #0
    b.lt 7f
    b.eq 2f
    add x22, x22, x0
    b 1b
2:  strb wzr, [x21, x22]
    mov x0, x19
    bl _close
    mov x0, x21
    mov x1, x22
    LEAVE
7:  mov x0, x19
    bl _close
8:  mov x0, #0
    mov x1, #0
    LEAVE

// bool _file_exists(path_cstr)
FN _file_exists
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x1, #0                      // F_OK
    bl _access
    cmp w0, #0
    cset x0, eq
    ldp x29, x30, [sp], #16
    ret

// void _write_all(fd, ptr, len)
FN _write_all
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
1:  cbz x21, 2f
    mov x0, x19
    mov x1, x20
    mov x2, x21
    bl _write
    cmp x0, #0
    b.le 2f
    add x20, x20, x0
    sub x21, x21, x0
    b 1b
2:  LEAVE

// void _print(ptr, len) / _print_cstr(cstr) — to stdout
FN _print
    mov x2, x1
    mov x1, x0
    mov x0, #1
    b _write_all

FN _print_cstr
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    bl _str_len
    mov x1, x0
    mov x0, x19
    bl _print
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// void _print_uint(n)
FN _print_uint
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    add x1, sp, #16
    bl _uint_to_str
    mov x1, x0
    add x0, sp, #16
    bl _print
    ldp x29, x30, [sp], #48
    ret
