// ============================================================================
//  Persistent heap — memory that outlives a request.
//
//  The per-request arena (Memory.<arch>.s) is reset after every request; the
//  database layer needs memory that stays: the page cache, the schema cache,
//  prepared statements. The heap takes its memory from the chunk pool
//  (Chunks.<arch>.s), so it grows until MEMORY_LIMIT:
//
//    ptr  _heap_alloc(size)   16-byte aligned, zeroed; 0 when the pool
//                             refuses (MEMORY_LIMIT) or size is above
//                             MEMORY_ITEM_MAX. Never a fatal error.
//    void _heap_free(ptr)     0 is ignored; a pointer that is not a live block
//                             of this heap (double free, foreign) is ignored
//                             and counted in _heap_bad_frees
//    (live_bytes, reserved_bytes, live_blocks) _heap_stats()
//
//  Layout: every block is a 16-byte header [cap, tag] followed by `cap`
//  payload bytes (cap is a multiple of 16, so payloads stay 16-aligned). The
//  tag is a 64-bit magic with the kind in its low byte (HP_USED / HP_FREE /
//  HP_LARGE), so foreign pointers are recognized.
//    - small: size <= 64 KiB is rounded up to a power of two, 16 B .. 64 KiB
//      (13 classes); each class has a LIFO free list threaded through the
//      first payload quad. Small blocks are carved from 1 MiB heap runs with
//      a bump pointer and are never split, merged or returned to the pool.
//    - large: size > 64 KiB gets a chunk run of its own (round_up(size + 16,
//      64 KiB)); _heap_free returns the run to the pool at once.
//
//  Threads: the class lists, the bump pointer and the counters are guarded by
//  _heap_lock (the same spinlock protocol as the chunk pool, see Chunks).
//  The pool is called with the heap lock held only to get a new small run
//  (lock order heap → pool); large blocks are allocated and freed outside it.
// ============================================================================
.include "laravel.inc"
.include "mem.inc"

.equ HEAP_CLASSES, 13               // 16 << 0 .. 16 << 12 (64 KiB)
.equ HEAP_SMALL,   0x10000
.equ HEAP_RUN,     0x100000         // small blocks are carved from 1 MiB runs
.equ HP_USED,      0x55             // tag kinds
.equ HP_FREE,      0xF0
.equ HP_LARGE,     0x5A

// HTAG reg, kind — the 64-bit tag "HEAP" << 32 | kind
.macro HTAG reg, kind
    movz \reg, #\kind
    movk \reg, #0x4150, lsl #32
    movk \reg, #0x4845, lsl #48
.endm

BSS _heap_bins, (HEAP_CLASSES*8), 3

SECTION_DATA
.p2align 3
.globl _heap_live, _heap_count, _heap_bad_frees, _heap_reserved
_heap_lock:      .quad 0            // u32 lock word (+ padding)
_heap_cur:       .quad 0            // bump pointer in the current small run
_heap_cend:      .quad 0            // its end
_heap_live:      .quad 0            // payload bytes in live blocks
_heap_count:     .quad 0            // live blocks
_heap_bad_frees: .quad 0
_heap_reserved:  .quad 0            // bytes of chunk runs the heap holds

SECTION_TEXT
.p2align 4

// void hp_lock() / hp_unlock() — clobber x9-x11
hp_lock:
    LA x11, _heap_lock
1:  mov w10, #1
    ldaxr w9, [x11]
    cbnz w9, 2f
    stxr w9, w10, [x11]
    cbnz w9, 1b
    ret
2:  clrex
    mov x10, #64
3:  yield
    ldr w9, [x11]
    cbz w9, 1b
    subs x10, x10, #1
    b.ne 3b
    stp x29, x30, [sp, #-16]!       // still held: give the CPU away
    bl _spin_pause
    ldp x29, x30, [sp], #16
    b 2b

hp_unlock:
    LA x11, _heap_lock
    stlr wzr, [x11]
    ret

// ptr _heap_alloc(size)
FN _heap_alloc
    ENTER
    cmp x0, #1
    csinc x0, x0, xzr, hs           // size 0 → 1
    mov x9, #HEAP_SMALL
    cmp x0, x9
    b.hi Lh_large
    // class k = max(0, ceil(log2 size) - 4)
    mov x19, #0
    cmp x0, #16
    b.ls 1f
    sub x9, x0, #1
    clz x9, x9
    mov x19, #60
    sub x19, x19, x9
1:  mov x20, #16
    lsl x20, x20, x19               // cap
    bl hp_lock
    LA x9, _heap_bins
    ldr x0, [x9, x19, lsl #3]
    cbz x0, 2f
    ldr x10, [x0, #16]              // next free block of the class
    str x10, [x9, x19, lsl #3]
    b Lh_take
2:  add x21, x20, #16               // carve from the current run
    LDG x9, _heap_cur
    LDG x10, _heap_cend
    sub x11, x10, x9
    cmp x21, x11
    b.ls 3f
    mov x0, #HEAP_RUN               // a new run (the old one's tail is left)
    bl _chunk_alloc
    cbz x0, Lh_fail_locked
    mov x9, x0
    mov x10, #HEAP_RUN
    add x10, x9, x10
    STG x10, _heap_cend, x11
    LDG x11, _heap_reserved
    mov x12, #HEAP_RUN
    add x11, x11, x12
    STG x11, _heap_reserved, x12
3:  add x10, x9, x21
    STG x10, _heap_cur, x11
    mov x0, x9

// x0 = block, x20 = cap, lock held: tag it, count it, unlock, zero it
Lh_take:
    HTAG x9, HP_USED
    stp x20, x9, [x0]
    LA x9, _heap_live
    ldr x10, [x9]
    add x10, x10, x20
    str x10, [x9]
    LA x9, _heap_count
    ldr x10, [x9]
    add x10, x10, #1
    str x10, [x9]
    mov x21, x0
    bl hp_unlock
    add x0, x21, #16
    mov x10, x0
    mov x11, x20
5:  stp xzr, xzr, [x10], #16
    subs x11, x11, #16
    b.ne 5b
    LEAVE
Lh_fail_locked:
    bl hp_unlock
    mov x0, #0
    LEAVE

    // a run of its own
Lh_large:
    LDG x9, _mem_item_max
    cmp x0, x9
    b.hi Lh_fail
    add x0, x0, #16
    mov x9, #MEM_CHUNK_MASK
    add x20, x0, x9
    and x20, x20, #~MEM_CHUNK_MASK  // run size
    mov x0, x20
    bl _chunk_alloc
    cbz x0, Lh_fail
    mov x21, x0
    sub x22, x20, #16               // cap
    HTAG x9, HP_LARGE
    stp x22, x9, [x21]
    bl hp_lock
    LA x9, _heap_live
    ldr x10, [x9]
    add x10, x10, x22
    str x10, [x9]
    LA x9, _heap_count
    ldr x10, [x9]
    add x10, x10, #1
    str x10, [x9]
    LA x9, _heap_reserved
    ldr x10, [x9]
    add x10, x10, x20
    str x10, [x9]
    bl hp_unlock
    add x0, x21, #16                // zero the payload (a warm run is dirty)
    mov x10, x0
    mov x11, x22
6:  stp xzr, xzr, [x10], #16
    subs x11, x11, #16
    b.ne 6b
    LEAVE
Lh_fail:
    mov x0, #0
    LEAVE

// void _heap_free(ptr)
FN _heap_free
    cbz x0, 99f
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    tst x0, #15
    b.ne 8f
    sub x19, x0, #16                // block
    ldp x20, x2, [x19]              // cap, tag
    HTAG x9, HP_USED
    cmp x2, x9
    b.eq 1f
    HTAG x9, HP_LARGE
    cmp x2, x9
    b.eq 5f
    b 8f
    // small: the cap must be a class size
1:  cmp x20, #16
    b.lo 8f
    mov x9, #HEAP_SMALL
    cmp x20, x9
    b.hi 8f
    sub x9, x20, #1
    tst x9, x20
    b.ne 8f
    bl hp_lock
    ldr x2, [x19, #8]               // re-read under the lock (a racing free)
    HTAG x9, HP_USED
    cmp x2, x9
    b.ne 7f
    HTAG x9, HP_FREE
    str x9, [x19, #8]
    LA x9, _heap_live
    ldr x10, [x9]
    sub x10, x10, x20
    str x10, [x9]
    LA x9, _heap_count
    ldr x10, [x9]
    sub x10, x10, #1
    str x10, [x9]
    clz x9, x20                     // class = log2(cap) - 4
    mov x10, #59
    sub x9, x10, x9
    LA x10, _heap_bins
    ldr x11, [x10, x9, lsl #3]
    str x11, [x19, #16]
    str x19, [x10, x9, lsl #3]
    bl hp_unlock
    b 9f
    // large: back to the pool
5:  add x9, x20, #16
    tst x9, #MEM_CHUNK_MASK
    b.ne 8f
    bl hp_lock
    ldr x2, [x19, #8]
    HTAG x9, HP_LARGE
    cmp x2, x9
    b.ne 7f
    str xzr, [x19, #8]
    LA x9, _heap_live
    ldr x10, [x9]
    sub x10, x10, x20
    str x10, [x9]
    LA x9, _heap_count
    ldr x10, [x9]
    sub x10, x10, #1
    str x10, [x9]
    LA x9, _heap_reserved
    ldr x10, [x9]
    sub x10, x10, x20
    sub x10, x10, #16
    str x10, [x9]
    bl hp_unlock
    mov x0, x19
    add x1, x20, #16
    bl _chunk_free
    b 9f
7:  bl hp_unlock
8:  bl hp_lock
    LA x9, _heap_bad_frees
    ldr x10, [x9]
    add x10, x10, #1
    str x10, [x9]
    bl hp_unlock
9:  ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
99: ret

// (live_bytes, reserved_bytes, live_blocks) _heap_stats()
FN _heap_stats
    LDG x0, _heap_live
    LDG x1, _heap_reserved
    LDG x2, _heap_count
    ret
