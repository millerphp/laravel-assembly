// ============================================================================
//  The server's thread pool (phase T), x86-64 Linux. Contract: ENGINE.md, "Threads".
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
_thr_region:  .quad TSTACK_REGION   # bytes mapped per worker (context + guard + stack)
_thr_debug:   .quad 0
_thr_live:    .quad 0               # workers in the pool (started, not retired): atomic
_thr_busy:    .quad 0               # workers inside a request: atomic
_thr_stop:    .quad 0               # set by SIGINT / SIGTERM
_thr_listen:  .quad 0
_thr_slots:   .quad 0               # ctx*[THR_CAP + 1] by TC_ID (supervisor only)
_thr_nslots:  .quad 0               # occupied slots (not yet reaped)
_log_mutex:   .quad 0               # one request-log line at a time (Kernel)
thr_rcvto:    .quad 5, 0            # a connection's SO_RCVTIMEO: 5 s
thr_accto:    .quad 0, ACCEPT_MS * 1000

# ---------------------------------------------------------------------------
#  configuration
# ---------------------------------------------------------------------------
SECTION_TEXT
# n thr_env_uint(name, default)
.p2align 4
thr_env_uint:
    push rbx
    mov rbx, rsi
    call _env                               # rsp 16-aligned (ret + rbx)
    test rax, rax
    jz 1f
    mov rdi, rax
    mov rsi, rdx
    call _parse_uint
    test rdx, rdx
    jz 1f
    mov rbx, rax
1:  mov rax, rbx
    pop rbx
    ret

#   rbx min, r12 target, r13 max, r14/r15 THREAD_IDLE_TIMEOUT slice
FN _threads_config
    ENTER
    call _cpu_count
    mov r12, rax                            # target
    mov ebx, 1                              # min
    xor r13d, r13d                          # max (0: 4 × target)
    LSTR rdi, "THREADS"
    xor esi, esi
    call thr_env_uint
    test rax, rax
    jz 1f
    mov rbx, rax
    mov r12, rax
    mov r13, rax
1:  LSTR rdi, "MIN_THREADS"
    mov rsi, rbx
    call thr_env_uint
    mov rbx, rax
    LSTR rdi, "TARGET_THREADS"
    mov rsi, r12
    call thr_env_uint
    mov r12, rax
    LSTR rdi, "MAX_THREADS"
    mov rsi, r13
    call thr_env_uint
    mov r13, rax
    # clamp: 1 <= min <= target <= max <= THR_CAP
    mov ecx, THR_CAP
    mov edx, 1
    cmp rbx, 1
    cmovb rbx, rdx
    cmp rbx, rcx
    cmova rbx, rcx
    cmp r12, rbx
    cmovb r12, rbx
    cmp r12, rcx
    cmova r12, rcx
    test r13, r13
    jnz 2f
    lea r13, [r12 * 4]
2:  cmp r13, r12
    cmovb r13, r12
    cmp r13, rcx
    cmova r13, rcx
    mov qword ptr [rip + _thr_min], rbx
    mov qword ptr [rip + _thr_target], r12
    mov qword ptr [rip + _thr_max], r13
    # THREAD_IDLE_TIMEOUT: seconds, or "<n>ms"
    LSTR rdi, "THREAD_IDLE_TIMEOUT"
    call _env
    test rax, rax
    jz 4f
    mov r14, rax
    mov r15, rdx
    mov rdi, rax
    mov rsi, rdx
    call _parse_uint
    test rdx, rdx
    jz 4f
    imul rcx, rax, 1000000                  # seconds → µs
    cmp r15, 2
    jb 3f
    cmp byte ptr [r14 + r15 - 2], 109       # 'm'
    jne 3f
    cmp byte ptr [r14 + r15 - 1], 115       # 's'
    jne 3f
    imul rcx, rax, 1000
3:  mov edx, 1000
    test rcx, rcx
    cmovz rcx, rdx                          # at least 1 ms
    mov qword ptr [rip + _thr_idle_us], rcx
4:  LSTR rdi, "THREAD_DEBUG"
    call _env
    test rax, rax
    jz 5f
    mov rdi, rax
    mov rsi, rdx
    call _parse_uint
    mov qword ptr [rip + _thr_debug], rax
5:  LSTR rdi, "THREAD_STACK"
    call _env
    test rax, rax
    jz 6f
    mov rdi, rax
    mov rsi, rdx
    call _mem_parse_size
    test rdx, rdx
    jz 6f
    test rax, rax
    js 6f
    mov ecx, 0x10000                        # at least 64 KiB, 64 KiB granular
    cmp rax, rcx
    cmovb rax, rcx
    mov ecx, 0x10000000                     # at most 256 MiB
    cmp rax, rcx
    cmova rax, rcx
    add rax, 0xffff
    and rax, -0x10000
    add rax, TC_PAGES + TSTACK_GUARD
    mov qword ptr [rip + _thr_region], rax
6:  LEAVE

# void _threads_banner() — "  Threads: min=1 target=8 max=32 idle=30s"
FN _threads_banner
    ENTER
    LSTR rdi, "  \033[90mThreads: min="
    call _print_cstr
    mov rdi, qword ptr [rip + _thr_min]
    call _print_uint
    LSTR rdi, " target="
    call _print_cstr
    mov rdi, qword ptr [rip + _thr_target]
    call _print_uint
    LSTR rdi, " max="
    call _print_cstr
    mov rdi, qword ptr [rip + _thr_max]
    call _print_uint
    LSTR rdi, " idle="
    call _print_cstr
    mov rbx, qword ptr [rip + _thr_idle_us]
    mov rax, rbx
    xor edx, edx
    mov ecx, 1000000
    div rcx
    test rdx, rdx
    jnz 1f
    mov rdi, rax
    call _print_uint
    LSTR rdi, "s\033[0m\n\n"
    call _print_cstr
    LEAVE
1:  mov rax, rbx
    xor edx, edx
    mov ecx, 1000
    div rcx
    mov rdi, rax
    call _print_uint
    LSTR rdi, "ms\033[0m\n\n"
    call _print_cstr
    LEAVE

# ---------------------------------------------------------------------------
#  helpers
# ---------------------------------------------------------------------------
# us thr_now() — monotonic microseconds
.p2align 4
thr_now:
    sub rsp, 8
    mov edi, 8                              # (the x86 wrapper ignores the clock id)
    call _clock_gettime_nsec_np
    xor edx, edx
    mov ecx, 1000
    div rcx
    add rsp, 8
    ret

# the SIGINT / SIGTERM handler (runs on the interrupted thread's stack)
.p2align 4
thr_on_signal:
    mov qword ptr [rip + _thr_stop], 1
    ret

# void thr_debug(msg_cstr, id) — "threads: <msg> #<id> live=<n>\n" on stderr
.p2align 4
thr_debug:
    cmp qword ptr [rip + _thr_debug], 0
    jne 1f
    ret
1:  ENTER 128
    mov rbx, rdi
    mov r12, rsi
    mov rdi, rsp
    LSTR rsi, "threads: "
    call _buf_cstr
    mov rdi, rax
    mov rsi, rbx
    call _buf_cstr
    mov rdi, rax
    LSTR rsi, " #"
    call _buf_cstr
    mov rdi, rax
    mov rsi, r12
    call _buf_uint
    mov rdi, rax
    LSTR rsi, " live="
    call _buf_cstr
    mov rdi, rax
    mov rsi, qword ptr [rip + _thr_live]
    call _buf_uint
    mov rdi, rax
    LSTR rsi, " busy="
    call _buf_cstr
    mov rdi, rax
    mov rsi, qword ptr [rip + _thr_busy]
    call _buf_uint
    mov byte ptr [rax], 10
    inc rax
    sub rax, rsp
    mov r13, rax
    LA rdi, _log_mutex
    call _mutex_lock
    mov edi, 2
    mov rsi, rsp
    mov rdx, r13
    call _write_all
    LA rdi, _log_mutex
    call _mutex_unlock
    LEAVE

# ---------------------------------------------------------------------------
#  the worker
# ---------------------------------------------------------------------------
# void thr_worker_loop() — accept and serve until stopped or retired
#   rbx ctx, r12 listening fd, r13 connection
.p2align 4
thr_worker_loop:
    ENTER
    TCTX rbx
    mov r12, qword ptr [rip + _thr_listen]
    call thr_now
    mov qword ptr [rbx + TC_IDLE_US], rax
Lw_next:
    cmp qword ptr [rip + _thr_stop], 0
    jne Lw_stopped
    mov rdi, r12
    xor esi, esi
    xor edx, edx
    call _accept
    movsxd r13, eax
    test r13, r13
    js Lw_idle
    LA rdi, _thr_busy
    mov esi, 1
    call _atomic_add
    mov dword ptr [rbx + TC_STATE], TS_BUSY
    mov rdi, r13
    mov esi, SOL_SOCKET
    mov edx, SO_RCVTIMEO
    LA rcx, thr_rcvto
    mov r8d, 16
    call _setsockopt                        # SIGPIPE is ignored (Kernel)
    mov rdi, r13
    call _http_handle
    mov rdi, r13
    call _close
    LA rdi, _thr_busy
    mov rsi, -1
    call _atomic_add
    mov dword ptr [rbx + TC_STATE], TS_IDLE
    inc qword ptr [rbx + TC_REQS]
    call thr_now
    mov qword ptr [rbx + TC_IDLE_US], rax
    jmp Lw_next

    # nothing accepted (timeout, EINTR, EAGAIN): retire when idle too long
Lw_idle:
    cmp qword ptr [rbx + TC_ID], 0
    je Lw_next                              # the main thread (MAX_THREADS=1) never retires
    call thr_now
    sub rax, qword ptr [rbx + TC_IDLE_US]   # idle µs
    mov rcx, qword ptr [rip + _thr_idle_us]
    cmp rax, rcx
    jb Lw_next
    mov rsi, qword ptr [rip + _thr_target]
    imul rcx, rcx, 10
    cmp rax, rcx
    cmovae rsi, qword ptr [rip + _thr_min]  # the floor: MIN after 10× the timeout
    mov rax, qword ptr [rip + _thr_live]
1:  cmp rax, rsi
    jbe Lw_next
    lea rdx, [rax - 1]
    lock cmpxchg qword ptr [rip + _thr_live], rdx
    jnz 1b                                  # rax = the current value: retry
    jmp Lw_done                             # retired
Lw_stopped:
    cmp qword ptr [rbx + TC_ID], 0
    je Lw_done
    LA rdi, _thr_live                       # leaves the pool
    mov rsi, -1
    call _atomic_add
Lw_done:
    LEAVE

# void thr_worker_entry(ctx) — a new thread starts here (_thread_start)
.p2align 4
thr_worker_entry:
    ENTER
    xor edi, edi
    call _sig_block                         # signals go to the supervisor
    call thr_worker_loop
    mov rax, qword ptr [rip + _tc_exit_hook]
    test rax, rax
    jz 1f
    TCTX rdi
    call rax
1:  call _arena_release
    call _response_release
    mov dword ptr fs:[TC_STATE], TS_EXITING # a plain store is a release on x86
    LEAVE                                   # the thread exits

# ---------------------------------------------------------------------------
#  the supervisor
# ---------------------------------------------------------------------------
# void thr_spawn() — one more worker (when a slot and memory are free)
#   rbx slots, r12 max, r13 id, r14 region bytes, r15 ctx
.p2align 4
thr_spawn:
    ENTER
    mov rbx, qword ptr [rip + _thr_slots]
    mov r12, qword ptr [rip + _thr_max]
    mov r13d, 1                             # id
1:  cmp r13, r12
    ja 9f
    cmp qword ptr [rbx + r13 * 8], 0
    je 2f
    inc r13
    jmp 1b
2:  mov r14, qword ptr [rip + _thr_region]
    xor edi, edi
    mov rsi, r14
    mov edx, PROT_READ | PROT_WRITE
    mov ecx, MAP_PRIVATE | MAP_ANON | MAP_NORESERVE
    call _sys_mmap
    test rax, rax
    js 9f
    mov r15, rax
    lea rdi, [rax + TC_PAGES]
    mov esi, TSTACK_GUARD
    xor edx, edx                            # PROT_NONE
    call _sys_mprotect
    mov qword ptr [r15 + TC_SELF], r15
    mov qword ptr [r15 + TC_ID], r13
    mov qword ptr [r15 + TC_REGION], r15
    mov qword ptr [r15 + TC_RSIZE], r14
    mov dword ptr [r15 + TC_STATE], TS_IDLE
    mov qword ptr [rbx + r13 * 8], r15
    LA rdi, _thr_live
    mov esi, 1
    call _atomic_add
    inc qword ptr [rip + _thr_nslots]
    mov rdi, r15
    LA rsi, thr_worker_entry
    call _thread_start
    test rax, rax
    js 8f
    LSTR rdi, "start"
    mov rsi, r13
    call thr_debug
    LEAVE
8:  mov qword ptr [rbx + r13 * 8], 0        # the OS refused the thread
    LA rdi, _thr_live
    mov rsi, -1
    call _atomic_add
    dec qword ptr [rip + _thr_nslots]
    mov rdi, r15
    mov rsi, r14
    call _sys_munmap
9:  LEAVE

# void thr_reap() — unmap the workers that are gone
#   rbx slots, r12 max, r13 id, r14 ctx
.p2align 4
thr_reap:
    ENTER
    mov rbx, qword ptr [rip + _thr_slots]
    mov r12, qword ptr [rip + _thr_max]
    mov r13d, 1
1:  cmp r13, r12
    ja 9f
    mov r14, qword ptr [rbx + r13 * 8]
    test r14, r14
    jz 3f
    cmp dword ptr [r14 + TC_STATE], TS_EXITING
    jne 3f
    mov rdi, r14
    call _thread_gone
    test rax, rax
    jz 3f
    mov qword ptr [rbx + r13 * 8], 0
    dec qword ptr [rip + _thr_nslots]
    mov rdi, qword ptr [r14 + TC_REGION]
    mov rsi, qword ptr [r14 + TC_RSIZE]
    call _sys_munmap
    LSTR rdi, "exit"
    mov rsi, r13
    call thr_debug
3:  inc r13
    jmp 1b
9:  LEAVE

# code _threads_serve(listen_fd)
#   rbx listening fd, r12 workers still to start
FN _threads_serve
    ENTER
    mov qword ptr [rip + _thr_listen], rdi
    mov rbx, rdi
    mov edi, 2                              # SIGINT
    LA rsi, thr_on_signal
    call _sig_install
    mov edi, 15                             # SIGTERM
    LA rsi, thr_on_signal
    call _sig_install
    mov rdi, rbx                            # accept() gives up after ACCEPT_MS
    mov esi, SOL_SOCKET
    mov edx, SO_RCVTIMEO
    LA rcx, thr_accto
    mov r8d, 16
    call _setsockopt
    cmp qword ptr [rip + _thr_max], 1
    ja 1f
    call thr_worker_loop                    # single-threaded: the main thread serves
    jmp 9f
1:  mov edi, (THR_CAP + 1) * 8
    call _heap_alloc
    test rax, rax
    jz 9f
    mov qword ptr [rip + _thr_slots], rax
    mov r12, qword ptr [rip + _thr_target]
2:  test r12, r12
    jz Ls_loop
    call thr_spawn
    dec r12
    jmp 2b
Ls_loop:
    cmp qword ptr [rip + _thr_stop], 0
    jne Ls_stop
    call thr_reap
    mov rax, qword ptr [rip + _thr_live]
    cmp qword ptr [rip + _thr_busy], rax
    jb 3f                                   # someone is free
    cmp rax, qword ptr [rip + _thr_max]
    jae 3f                                  # at MAX
    mov rdi, rbx
    xor esi, esi
    call _poll_in
    test rax, rax
    jle 3f
    call thr_spawn                          # all busy and a connection waits
3:  mov edi, TICK_US
    call _sleep_us
    jmp Ls_loop
Ls_stop:
    mov rdi, rbx
    xor esi, esi                            # SHUT_RD: blocked accept()s return
    call _sys_shutdown
4:  call thr_reap
    cmp qword ptr [rip + _thr_nslots], 0
    je 9f
    mov edi, TICK_US
    call _sleep_us
    jmp 4b
9:  mov rdi, rbx
    call _close
    LSTR rdi, "stopped"
    xor esi, esi
    call thr_debug
    xor eax, eax
    LEAVE
