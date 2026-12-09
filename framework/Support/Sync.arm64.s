// ============================================================================
//  Support\Sync — mutexes, atomics, sleeping, CPU count (phase T).
//  Contract: framework/View/ENGINE.md, "Threads"; layouts: thread.inc.
//
//    void _mutex_lock(m*)      m: 8 bytes, zero = unlocked. Not recursive.
//    void _mutex_unlock(m*)
//    void _sleep_us(us)
//    id   _thread_id()         TC_ID of the calling thread (main = 0)
//    n    _cpu_count()         online CPUs; 4 when the system won't say
//    new  _atomic_add(quad*, delta)   returns the new value (full barrier)
//    void _spin_pause()        give the CPU away once (sched_yield);
//                              preserves every register but x30 — for
//                              the spinlocks of Chunks/Heap
//    _tc_exit_hook             quad: hook(ctx) runs on a worker just before
//                              it exits (0 = none); the SQL engine's
//
//  Linux: the mutex is Drepper's futex mutex on the low 32 bits (0 free,
//  1 held, 2 held with waiters), FUTEX_WAIT_PRIVATE / FUTEX_WAKE_PRIVATE.
//  Darwin: os_unfair_lock (a u32, 0 = unlocked) from libSystem.
// ============================================================================
.include "laravel.inc"

.equ SYS_futex,             98
.equ SYS_nanosleep,         101
.equ SYS_sched_yield,       124
.equ SYS_sched_getaffinity, 123
.equ FUTEX_WAIT_PRIVATE,    128
.equ FUTEX_WAKE_PRIVATE,    129

SECTION_DATA
.p2align 3
.globl _tc_exit_hook
_tc_exit_hook: .quad 0

.if OS_DARWIN
// ---------------------------------------------------------------------------
FN _mutex_lock
    b _os_unfair_lock_lock

FN _mutex_unlock
    b _os_unfair_lock_unlock

FN _spin_pause
    stp x29, x30, [sp, #-176]!
    mov x29, sp
    stp x0, x1, [sp, #16]
    stp x2, x3, [sp, #32]
    stp x4, x5, [sp, #48]
    stp x6, x7, [sp, #64]
    stp x8, x9, [sp, #80]
    stp x10, x11, [sp, #96]
    stp x12, x13, [sp, #112]
    stp x14, x15, [sp, #128]
    stp x16, x17, [sp, #144]
    mrs x9, nzcv
    str x9, [sp, #160]
    bl _sched_yield
    ldr x9, [sp, #160]
    msr nzcv, x9
    ldp x0, x1, [sp, #16]
    ldp x2, x3, [sp, #32]
    ldp x4, x5, [sp, #48]
    ldp x6, x7, [sp, #64]
    ldp x8, x9, [sp, #80]
    ldp x10, x11, [sp, #96]
    ldp x12, x13, [sp, #112]
    ldp x14, x15, [sp, #128]
    ldp x16, x17, [sp, #144]
    ldp x29, x30, [sp], #176
    ret

// void _sleep_us(us) — nanosleep (restarted after a signal only by the caller)
FN _sleep_us
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    mov x9, #0x4240
    movk x9, #0xf, lsl #16          // 1,000,000
    udiv x10, x0, x9
    msub x11, x10, x9, x0
    mov x9, #1000
    mul x11, x11, x9
    stp x10, x11, [sp, #16]         // struct timespec
    add x0, sp, #16
    mov x1, #0
    bl _nanosleep
    ldp x29, x30, [sp], #32
    ret

// n _cpu_count() — sysctlbyname("hw.ncpu")
FN _cpu_count
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str wzr, [sp, #16]
    mov x9, #4
    str x9, [sp, #24]               // size_t len
    LSTR x0, "hw.ncpu"
    add x1, sp, #16
    add x2, sp, #24
    mov x3, #0
    mov x4, #0
    bl _sysctlbyname
    ldrsw x9, [sp, #16]
    cmp w0, #0
    mov x10, #4
    csel x0, x9, x10, eq
    cmp x0, #1
    csel x0, x0, x10, ge
    ldp x29, x30, [sp], #32
    ret

.else
// ---------------------------------------------------------------------------
FN _mutex_lock
1:  ldaxr w9, [x0]                  // fast path: 0 → 1
    cbnz w9, 2f
    mov w10, #1
    stxr w11, w10, [x0]
    cbnz w11, 1b
    ret
2:  clrex
    mov x12, x0
3:  ldaxr w9, [x12]                 // c = xchg(m, 2)
    mov w10, #2
    stxr w11, w10, [x12]
    cbnz w11, 3b
    cbz w9, 9f                      // it was free: ours (marked contended)
    mov x0, x12
    mov x1, #FUTEX_WAIT_PRIVATE
    mov x2, #2
    mov x3, #0
    mov x8, #SYS_futex
    svc #0
    b 3b
9:  ret

FN _mutex_unlock
1:  ldxr w9, [x0]                   // old = xchg(m, 0), release
    stlxr w10, wzr, [x0]
    cbnz w10, 1b
    cmp w9, #2
    b.eq 2f
    ret
2:  mov x1, #FUTEX_WAKE_PRIVATE
    mov x2, #1
    mov x8, #SYS_futex
    svc #0
    ret

FN _spin_pause
    stp x0, x8, [sp, #-16]!
    mrs x8, nzcv
    stp x8, xzr, [sp, #-16]!
    mov x8, #SYS_sched_yield
    svc #0
    ldp x8, xzr, [sp], #16
    msr nzcv, x8
    ldp x0, x8, [sp], #16
    ret

// void _sleep_us(us)
FN _sleep_us
    sub sp, sp, #16
    mov x9, #0x4240
    movk x9, #0xf, lsl #16          // 1,000,000
    udiv x10, x0, x9
    msub x11, x10, x9, x0
    mov x9, #1000
    mul x11, x11, x9
    stp x10, x11, [sp]
    mov x0, sp
    mov x1, #0
    mov x8, #SYS_nanosleep
    svc #0
    add sp, sp, #16
    ret

// n _cpu_count() — the bits of sched_getaffinity(0)
FN _cpu_count
    sub sp, sp, #128
    mov x0, #0
    mov x1, #128
    mov x2, sp
    mov x8, #SYS_sched_getaffinity
    svc #0
    cmp x0, #0
    b.le 8f
    mov x10, #0                     // count
    mov x11, #0                     // byte
1:  ldrb w9, [sp, x11]
2:  cbz w9, 3f
    sub w12, w9, #1
    and w9, w9, w12
    add x10, x10, #1
    b 2b
3:  add x11, x11, #1
    cmp x11, x0
    b.lo 1b
    cbz x10, 8f
    mov x0, x10
    add sp, sp, #128
    ret
8:  mov x0, #4
    add sp, sp, #128
    ret
.endif

// ---------------------------------------------------------------------------
// id _thread_id()
FN _thread_id
    TCTX x0
    ldr x0, [x0, #TC_ID]
    ret

// new _atomic_add(quad*, delta) — clobbers x9, x10
FN _atomic_add
1:  ldaxr x9, [x0]
    add x9, x9, x1
    stlxr w10, x9, [x0]
    cbnz w10, 1b
    mov x0, x9
    ret
