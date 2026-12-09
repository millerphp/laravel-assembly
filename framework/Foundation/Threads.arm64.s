// ============================================================================
//  The server's thread pool (phase T). Contract: ENGINE.md, "Threads".
//
//  `.env`:
//    MIN_THREADS          the pool never shrinks below (default 1)
//    TARGET_THREADS       started at boot (default: online CPUs)
//    MAX_THREADS          burst ceiling (default 4 × TARGET)
//    THREADS=n            shorthand for MIN = TARGET = MAX = n
//    THREAD_IDLE_TIMEOUT  seconds (or "<n>ms"): a burst worker idle this long
//                         exits (default 30); after 10× it, down to MIN
//    THREAD_STACK         Linux: stack bytes per worker (K/M suffix; default
//                         8 MiB region). Darwin: fixed TSTACK_REGION.
//    THREAD_DEBUG         prints `threads: start|exit #id live=n` to stderr
//
//  Every worker blocks in accept() on the shared listening socket (Linux
//  wakes one; Darwin polls it, non-blocking). The main thread supervises:
//  every 10 ms it reaps exited workers and, when every live worker is busy
//  and a connection is waiting, starts another one (up to MAX). Workers
//  retire themselves: idle THREAD_IDLE_TIMEOUT with more than TARGET live,
//  or idle 10 × THREAD_IDLE_TIMEOUT with more than MIN live (a CAS on
//  _thr_live keeps the floor exact). MAX_THREADS = 1 serves on the main
//  thread, as before phase T.
//
//  SIGINT / SIGTERM: stop accepting (shutdown(SHUT_RD) on the listening
//  socket), let in-flight requests finish, reap every worker, return 0.
//
//    void _threads_config()       from the environment (after _env_load)
//    void _threads_banner()       the config line under the serve banner
//    code _threads_serve(fd)      runs the pool until a signal; 0
// ============================================================================
.include "laravel.inc"

.equ THR_CAP,      1024             /* MAX_THREADS ceiling */
.equ TICK_US,      10000            /* supervisor period */
.equ ACCEPT_MS,    250              /* how often an idle worker looks up */

SECTION_DATA
.p2align 3
.globl _thr_min, _thr_target, _thr_max, _thr_live, _thr_busy, _thr_stop, _log_mutex
_thr_min:     .quad 1
_thr_target:  .quad 1
_thr_max:     .quad 1
_thr_idle_us: .quad 30000000
_thr_region:  .quad TSTACK_REGION   // bytes mapped per worker (context + guard + stack)
_thr_debug:   .quad 0
_thr_live:    .quad 0               // workers in the pool (started, not retired): atomic
_thr_busy:    .quad 0               // workers inside a request: atomic
_thr_stop:    .quad 0               // set by SIGINT / SIGTERM
_thr_listen:  .quad 0
_thr_slots:   .quad 0               // ctx*[THR_CAP + 1] by TC_ID (supervisor only)
_thr_nslots:  .quad 0               // occupied slots (not yet reaped)
_log_mutex:   .quad 0               // one request-log line at a time (Kernel)
thr_one:      .long 1, 0
thr_rcvto:    .quad 5, 0            // a connection's SO_RCVTIMEO: 5 s
thr_accto:    .quad 0, ACCEPT_MS * 1000

// ---------------------------------------------------------------------------
//  configuration
// ---------------------------------------------------------------------------
SECTION_TEXT
.p2align 2
// n thr_env_uint(name, default)
thr_env_uint:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x1
    bl _env
    cbz x0, 1f
    bl _parse_uint
    cbz x1, 1f
    mov x19, x0
1:  mov x0, x19
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

FN _threads_config
    ENTER
    bl _cpu_count
    mov x20, x0                     // target
    mov x19, #1                     // min
    mov x21, #0                     // max (0: 4 × target)
    LSTR x0, "THREADS"
    mov x1, #0
    bl thr_env_uint
    cbz x0, 1f
    mov x19, x0
    mov x20, x0
    mov x21, x0
1:  LSTR x0, "MIN_THREADS"
    mov x1, x19
    bl thr_env_uint
    mov x19, x0
    LSTR x0, "TARGET_THREADS"
    mov x1, x20
    bl thr_env_uint
    mov x20, x0
    LSTR x0, "MAX_THREADS"
    mov x1, x21
    bl thr_env_uint
    mov x21, x0
    // clamp: 1 <= min <= target <= max <= THR_CAP
    mov x9, #THR_CAP
    cmp x19, #1
    csinc x19, x19, xzr, hs
    cmp x19, x9
    csel x19, x19, x9, ls
    cmp x20, x19
    csel x20, x20, x19, hs
    cmp x20, x9
    csel x20, x20, x9, ls
    cbnz x21, 2f
    lsl x21, x20, #2
2:  cmp x21, x20
    csel x21, x21, x20, hs
    cmp x21, x9
    csel x21, x21, x9, ls
    STG x19, _thr_min, x9
    STG x20, _thr_target, x9
    STG x21, _thr_max, x9
    // THREAD_IDLE_TIMEOUT: seconds, or "<n>ms"
    LSTR x0, "THREAD_IDLE_TIMEOUT"
    bl _env
    cbz x0, 4f
    mov x22, x0
    mov x23, x1
    bl _parse_uint
    cbz x1, 4f
    mov x24, x0
    mov x9, #0x4240
    movk x9, #0xf, lsl #16          // 1e6
    mul x25, x24, x9                // seconds → µs
    cmp x23, #2
    b.lo 3f
    add x9, x22, x23
    ldurb w10, [x9, #-2]
    ldurb w11, [x9, #-1]
    cmp w10, #109                   // 'm'
    b.ne 3f
    cmp w11, #115                   // 's'
    b.ne 3f
    mov x9, #1000
    mul x25, x24, x9
3:  cmp x25, #0
    mov x9, #1000
    csel x25, x25, x9, ne           // at least 1 ms
    STG x25, _thr_idle_us, x9
4:  LSTR x0, "THREAD_DEBUG"
    bl _env
    cbz x0, 5f
    bl _parse_uint
    STG x0, _thr_debug, x9
5:
.if OS_LINUX
    LSTR x0, "THREAD_STACK"
    bl _env
    cbz x0, 6f
    bl _mem_parse_size
    cbz x1, 6f
    tbnz x0, #63, 6f
    mov x9, #0x10000                // at least 64 KiB, 64 KiB granular
    cmp x0, x9
    csel x0, x0, x9, hs
    mov x9, #0x10000000             // at most 256 MiB
    cmp x0, x9
    csel x0, x0, x9, ls
    mov x9, #0xffff
    add x0, x0, x9
    and x0, x0, #~0xffff
    add x0, x0, #((TC_PAGES + TSTACK_GUARD) >> 12), lsl #12
    STG x0, _thr_region, x9
6:
.endif
    LEAVE

// void _threads_banner() — "  Threads: min=1 target=8 max=32 idle=30s"
FN _threads_banner
    ENTER
    LSTR x0, "  \033[90mThreads: min="
    bl _print_cstr
    LDG x0, _thr_min
    bl _print_uint
    LSTR x0, " target="
    bl _print_cstr
    LDG x0, _thr_target
    bl _print_uint
    LSTR x0, " max="
    bl _print_cstr
    LDG x0, _thr_max
    bl _print_uint
    LSTR x0, " idle="
    bl _print_cstr
    LDG x19, _thr_idle_us
    mov x9, #0x4240
    movk x9, #0xf, lsl #16
    udiv x0, x19, x9
    msub x10, x0, x9, x19
    cbnz x10, 1f
    bl _print_uint
    LSTR x0, "s\033[0m\n\n"
    bl _print_cstr
    LEAVE
1:  mov x9, #1000
    udiv x0, x19, x9
    bl _print_uint
    LSTR x0, "ms\033[0m\n\n"
    bl _print_cstr
    LEAVE

// ---------------------------------------------------------------------------
//  helpers
// ---------------------------------------------------------------------------
// us thr_now() — monotonic microseconds
thr_now:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x0, #8
    bl _clock_gettime_nsec_np
    mov x9, #1000
    udiv x0, x0, x9
    ldp x29, x30, [sp], #16
    ret

thr_on_signal:
    LA x9, _thr_stop
    mov x10, #1
    str x10, [x9]
    ret

// void thr_debug(msg_cstr, id) — "threads: <msg> #<id> live=<n>\n" on stderr
thr_debug:
    LDG x9, _thr_debug
    cbnz x9, 1f
    ret
1:  ENTER
    sub sp, sp, #128
    mov x19, x0
    mov x20, x1
    mov x0, sp
    LSTR x1, "threads: "
    bl _buf_cstr
    mov x1, x19
    bl _buf_cstr
    LSTR x1, " #"
    bl _buf_cstr
    mov x1, x20
    bl _buf_uint
    LSTR x1, " live="
    bl _buf_cstr
    LDG x1, _thr_live
    bl _buf_uint
    LSTR x1, " busy="
    bl _buf_cstr
    LDG x1, _thr_busy
    bl _buf_uint
    mov w9, #10
    strb w9, [x0], #1
    mov x9, sp
    sub x21, x0, x9
    LA x0, _log_mutex
    bl _mutex_lock
    mov x0, #2
    mov x1, sp
    mov x2, x21
    bl _write_all
    LA x0, _log_mutex
    bl _mutex_unlock
    add sp, sp, #128
    LEAVE

// ---------------------------------------------------------------------------
//  the worker
// ---------------------------------------------------------------------------
// void thr_worker_loop() — accept and serve until stopped or retired
thr_worker_loop:
    ENTER
    TCTX x19
    LDG x20, _thr_listen
    bl thr_now
    str x0, [x19, #TC_IDLE_US]
Lw_next:
    LDG x9, _thr_stop
    cbnz x9, Lw_stopped
.if OS_DARWIN
    mov x0, x20
    mov x1, #ACCEPT_MS
    bl _poll_in
    cmp x0, #0
    b.le Lw_idle
.endif
    mov x0, x20
    mov x1, #0
    mov x2, #0
    bl _accept
    sxtw x21, w0
    tbnz x21, #63, Lw_idle
.if OS_DARWIN
    mov x0, x21                     // the listening socket is non-blocking
    mov x1, #0
    bl _set_nonblock
.endif
    LA x0, _thr_busy
    mov x1, #1
    bl _atomic_add
    mov w9, #TS_BUSY
    str w9, [x19, #TC_STATE]
    mov x0, x21
    mov x1, #SOL_SOCKET
    mov x2, #SO_RCVTIMEO
    LA x3, thr_rcvto
    mov x4, #16
    bl _setsockopt
.if OS_DARWIN                       // Linux relies on SIGPIPE being ignored
    mov x0, x21
    mov x1, #SOL_SOCKET
    mov x2, #SO_NOSIGPIPE
    LA x3, thr_one
    mov x4, #4
    bl _setsockopt
.endif
    mov x0, x21
    bl _http_handle
    mov x0, x21
    bl _close
    LA x0, _thr_busy
    mov x1, #-1
    bl _atomic_add
    mov w9, #TS_IDLE
    str w9, [x19, #TC_STATE]
    ldr x9, [x19, #TC_REQS]
    add x9, x9, #1
    str x9, [x19, #TC_REQS]
    bl thr_now
    str x0, [x19, #TC_IDLE_US]
    b Lw_next

    // nothing accepted (timeout, EINTR, EAGAIN): retire when idle too long
Lw_idle:
    ldr x9, [x19, #TC_ID]
    cbz x9, Lw_next                 // the main thread (MAX_THREADS=1) never retires
    bl thr_now
    ldr x9, [x19, #TC_IDLE_US]
    sub x0, x0, x9                  // idle µs
    LDG x10, _thr_idle_us
    cmp x0, x10
    b.lo Lw_next
    LDG x11, _thr_target
    mov x12, #10
    mul x10, x10, x12
    LDG x12, _thr_min
    cmp x0, x10
    csel x11, x12, x11, hs          // the floor: MIN after 10× the timeout
    LA x9, _thr_live
1:  ldaxr x10, [x9]
    cmp x10, x11
    b.ls 2f
    sub x10, x10, #1
    stlxr w12, x10, [x9]
    cbnz w12, 1b
    b Lw_done                       // retired
2:  clrex
    b Lw_next
Lw_stopped:
    ldr x9, [x19, #TC_ID]
    cbz x9, Lw_done
    LA x0, _thr_live                // leaves the pool
    mov x1, #-1
    bl _atomic_add
Lw_done:
    LEAVE

// void thr_worker_entry(ctx) — a new thread starts here (_thread_start)
thr_worker_entry:
    ENTER
    mov x0, #0
    bl _sig_block                   // signals go to the supervisor
    bl thr_worker_loop
    LDG x9, _tc_exit_hook
    cbz x9, 1f
    TCTX x0
    blr x9
1:  bl _arena_release
    bl _response_release
    TCTX x9
    add x9, x9, #TC_STATE
    mov w10, #TS_EXITING
    stlr w10, [x9]
    LEAVE                           // the thread exits

// ---------------------------------------------------------------------------
//  the supervisor
// ---------------------------------------------------------------------------
// void thr_spawn() — one more worker (when a slot and memory are free)
thr_spawn:
    ENTER
    LDG x19, _thr_slots
    LDG x20, _thr_max
    mov x21, #1                     // id
1:  cmp x21, x20
    b.hi 9f
    ldr x9, [x19, x21, lsl #3]
    cbz x9, 2f
    add x21, x21, #1
    b 1b
2:  LDG x22, _thr_region
.if OS_DARWIN
    // TCTX needs the region aligned to its size: map twice, trim
    mov x0, #0
    lsl x1, x22, #1
    mov x2, #(PROT_READ | PROT_WRITE)
    mov x3, #(MAP_PRIVATE | MAP_ANON | MAP_NORESERVE)
    bl _sys_mmap
    tbnz x0, #63, 9f
    mov x24, x0
    sub x9, x22, #1
    add x23, x0, x9
    bic x23, x23, x9
    subs x1, x23, x24
    b.eq 3f
    mov x0, x24
    bl _sys_munmap
3:  add x0, x23, x22
    add x9, x24, x22, lsl #1
    subs x1, x9, x0
    b.eq 4f
    bl _sys_munmap
4:
.else
    mov x0, #0
    mov x1, x22
    mov x2, #(PROT_READ | PROT_WRITE)
    mov x3, #(MAP_PRIVATE | MAP_ANON | MAP_NORESERVE)
    bl _sys_mmap
    tbnz x0, #63, 9f
    mov x23, x0
.endif
    add x0, x23, #(TC_PAGES >> 12), lsl #12
    mov x1, #TSTACK_GUARD
    mov x2, #0                      // PROT_NONE
    bl _sys_mprotect
    str x23, [x23, #TC_SELF]
    str x21, [x23, #TC_ID]
    str x23, [x23, #TC_REGION]
    str x22, [x23, #TC_RSIZE]
    mov w9, #TS_IDLE
    str w9, [x23, #TC_STATE]
    str x23, [x19, x21, lsl #3]
    LA x0, _thr_live
    mov x1, #1
    bl _atomic_add
    LA x9, _thr_nslots
    ldr x10, [x9]
    add x10, x10, #1
    str x10, [x9]
    mov x0, x23
    LA x1, thr_worker_entry
    bl _thread_start
    tbnz x0, #63, 8f
    LSTR x0, "start"
    mov x1, x21
    bl thr_debug
    LEAVE
8:  str xzr, [x19, x21, lsl #3]     // the OS refused the thread
    LA x0, _thr_live
    mov x1, #-1
    bl _atomic_add
    LA x9, _thr_nslots
    ldr x10, [x9]
    sub x10, x10, #1
    str x10, [x9]
    mov x0, x23
    mov x1, x22
    bl _sys_munmap
9:  LEAVE

// void thr_reap() — unmap the workers that are gone
thr_reap:
    ENTER
    LDG x19, _thr_slots
    LDG x20, _thr_max
    mov x21, #1
1:  cmp x21, x20
    b.hi 9f
    ldr x22, [x19, x21, lsl #3]
    cbz x22, 3f
    add x9, x22, #TC_STATE
    ldar w9, [x9]
    cmp w9, #TS_EXITING
    b.ne 3f
    mov x0, x22
    bl _thread_gone
    cbz x0, 3f
    str xzr, [x19, x21, lsl #3]
    LA x9, _thr_nslots
    ldr x10, [x9]
    sub x10, x10, #1
    str x10, [x9]
    ldr x0, [x22, #TC_REGION]
    ldr x1, [x22, #TC_RSIZE]
    bl _sys_munmap
    LSTR x0, "exit"
    mov x1, x21
    bl thr_debug
3:  add x21, x21, #1
    b 1b
9:  LEAVE

// code _threads_serve(listen_fd)
FN _threads_serve
    ENTER
    STG x0, _thr_listen, x9
    mov x19, x0
    mov x0, #2                      // SIGINT
    LA x1, thr_on_signal
    bl _sig_install
    mov x0, #15                     // SIGTERM
    LA x1, thr_on_signal
    bl _sig_install
.if OS_DARWIN
    mov x0, x19                     // workers poll, then accept without blocking
    mov x1, #1
    bl _set_nonblock
.else
    mov x0, x19                     // accept() gives up after ACCEPT_MS
    mov x1, #SOL_SOCKET
    mov x2, #SO_RCVTIMEO
    LA x3, thr_accto
    mov x4, #16
    bl _setsockopt
.endif
    LDG x9, _thr_max
    cmp x9, #1
    b.hi 1f
    bl thr_worker_loop              // single-threaded: the main thread serves
    b 9f
1:  mov x0, #(THR_CAP + 1) * 8
    bl _heap_alloc
    cbz x0, 9f
    STG x0, _thr_slots, x9
    LDG x20, _thr_target
2:  cbz x20, Ls_loop
    bl thr_spawn
    sub x20, x20, #1
    b 2b
Ls_loop:
    LDG x9, _thr_stop
    cbnz x9, Ls_stop
    bl thr_reap
    LDG x9, _thr_live
    LDG x10, _thr_busy
    LDG x11, _thr_max
    cmp x10, x9
    b.lo 3f                         // someone is free
    cmp x9, x11
    b.hs 3f                         // at MAX
    mov x0, x19
    mov x1, #0
    bl _poll_in
    cmp x0, #0
    b.le 3f
    bl thr_spawn                    // all busy and a connection waits
3:  mov x0, #TICK_US
    bl _sleep_us
    b Ls_loop
Ls_stop:
    mov x0, x19
    mov x1, #0                      // SHUT_RD: blocked accept()s return
    bl _sys_shutdown
4:  bl thr_reap
    LDG x9, _thr_nslots
    cbz x9, 9f
    mov x0, #TICK_US
    bl _sleep_us
    b 4b
9:  mov x0, x19
    bl _close
    LSTR x0, "stopped"
    mov x1, #0
    bl thr_debug
    mov x0, #0
    LEAVE
