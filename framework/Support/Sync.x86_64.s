// ============================================================================
//  Support\Sync — mutexes, atomics, sleeping, CPU count (phase T), x86-64
//  Linux. Contract: framework/View/ENGINE.md, "Threads"; layouts: thread.inc.
//
//    void _mutex_lock(m*)      m: 8 bytes, zero = unlocked. Not recursive.
//    void _mutex_unlock(m*)
//    void _sleep_us(us)
//    id   _thread_id()         TC_ID of the calling thread (main = 0)
//    n    _cpu_count()         online CPUs; 4 when the system won't say
//    new  _atomic_add(quad*, delta)   returns the new value (lock xadd: a
//                              full barrier)
//    void _spin_pause()        give the CPU away once (sched_yield);
//                              preserves every register and the flags —
//                              for the spinlocks of Chunks/Heap
//    _tc_exit_hook             quad: hook(ctx) runs on a worker just before
//                              it exits (0 = none); the SQL engine's
//
//  The mutex is Drepper's futex mutex ("Futexes Are Tricky", mutex 2) on the
//  low 32 bits (0 free, 1 held, 2 held with waiters): lock cmpxchg 0 → 1,
//  else xchg 2 + FUTEX_WAIT_PRIVATE until the xchg sees 0; unlock is xchg 0
//  and FUTEX_WAKE_PRIVATE one waiter when the old value was 2. xchg with
//  memory is implicitly locked: a full barrier on both sides.
// ============================================================================
.include "laravel.inc"

.equ SYS_futex,             202
.equ SYS_nanosleep,         35
.equ SYS_sched_yield,       24
.equ SYS_sched_getaffinity, 204
.equ FUTEX_WAIT_PRIVATE,    128
.equ FUTEX_WAKE_PRIVATE,    129

SECTION_DATA
.p2align 3
.globl _tc_exit_hook
_tc_exit_hook: .quad 0

# ---------------------------------------------------------------------------
FN _mutex_lock
    xor eax, eax                            # fast path: 0 → 1
    mov ecx, 1
    lock cmpxchg dword ptr [rdi], ecx
    jnz 1f
    ret
1:  mov eax, 2                              # c = xchg(m, 2)
    xchg eax, dword ptr [rdi]
    test eax, eax
    jz 9f                                   # it was free: ours (marked contended)
    mov r8, rdi
    mov esi, FUTEX_WAIT_PRIVATE
    mov edx, 2
    xor r10d, r10d
    mov eax, SYS_futex
    syscall
    mov rdi, r8
    jmp 1b
9:  ret

FN _mutex_unlock
    xor eax, eax                            # old = xchg(m, 0)
    xchg eax, dword ptr [rdi]
    cmp eax, 2
    je 2f
    ret
2:  mov esi, FUTEX_WAKE_PRIVATE
    mov edx, 1
    mov eax, SYS_futex
    syscall
    ret

# _spin_pause — every register and the flags survive (syscall itself
# clobbers rax, rcx, r11)
FN _spin_pause
    pushfq
    push rax
    push rcx
    push r11
    mov eax, SYS_sched_yield
    syscall
    pop r11
    pop rcx
    pop rax
    popfq
    ret

# void _sleep_us(us)
FN _sleep_us
    sub rsp, 24
    mov rax, rdi
    xor edx, edx
    mov ecx, 1000000
    div rcx
    mov qword ptr [rsp], rax                # struct timespec
    imul rdx, rdx, 1000
    mov qword ptr [rsp + 8], rdx
    mov rdi, rsp
    xor esi, esi
    mov eax, SYS_nanosleep
    syscall
    add rsp, 24
    ret

# n _cpu_count() — the bits of sched_getaffinity(0)
FN _cpu_count
    sub rsp, 136
    xor edi, edi
    mov esi, 128
    mov rdx, rsp
    mov eax, SYS_sched_getaffinity
    syscall
    test rax, rax
    jle 8f                                  # rax = bytes of mask written
    xor ecx, ecx                            # byte
    xor edx, edx                            # count
1:  movzx esi, byte ptr [rsp + rcx]
2:  test esi, esi
    jz 3f
    lea edi, [rsi - 1]
    and esi, edi
    inc rdx
    jmp 2b
3:  inc rcx
    cmp rcx, rax
    jb 1b
    test rdx, rdx
    jz 8f
    mov rax, rdx
    add rsp, 136
    ret
8:  mov eax, 4
    add rsp, 136
    ret

# ---------------------------------------------------------------------------
# id _thread_id()
FN _thread_id
    mov rax, qword ptr fs:[TC_ID]
    ret

# new _atomic_add(quad*, delta) — clobbers rax, rdx (nothing else)
FN _atomic_add
    mov rax, rsi
    lock xadd qword ptr [rdi], rax
    add rax, rsi
    ret
