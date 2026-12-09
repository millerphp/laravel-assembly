// ============================================================================
//  Platform — Linux on x86-64. No libc: a static ELF that talks to the kernel
//  with `syscall` (number in rax, args in rdi, rsi, rdx, r10, r8, r9; result
//  or -errno in rax; rcx and r11 are clobbered).
//
//  It provides the process entry point and the libc-shaped functions the
//  framework calls (the same set as framework/Platform/Linux.arm64.s):
//
//    _read _write _open _close _lseek _access
//    _socket _setsockopt _bind _listen _accept _signal
//    _time _clock_gettime_nsec_np _localtime_r _getenv _random_bytes
//
//  Errors come back as -errno rather than -1/errno; every caller only tests
//  the sign. _localtime_r reports UTC (there is no tz database without libc).
// ============================================================================
.include "laravel.inc"

SECTION_CSTRING
.globl _platform_arch, _platform_os, _platform_format
_platform_arch:   .asciz "x86_64"
_platform_os:     .asciz "Linux"
_platform_format: .asciz "ELF"

SECTION_DATA
.p2align 3
_environ: .quad 0

# <asm/unistd_64.h>
.equ SYS_read,          0
.equ SYS_write,         1
.equ SYS_open,          2
.equ SYS_close,         3
.equ SYS_lseek,         8
.equ SYS_rt_sigaction,  13
.equ SYS_access,        21
.equ SYS_socket,        41
.equ SYS_accept,        43
.equ SYS_bind,          49
.equ SYS_listen,        50
.equ SYS_setsockopt,    54
.equ SYS_clock_gettime, 228
.equ SYS_exit_group,    231
.equ SYS_getrandom,     318

.equ CLOCK_REALTIME,  0
.equ CLOCK_MONOTONIC, 1

# ---------------------------------------------------------------------------
#  Process entry. The kernel leaves [rsp] = argc, then argv[], NULL, envp[].
# ---------------------------------------------------------------------------
FN _start
    xor ebp, ebp
    mov rdi, qword ptr [rsp]                # argc
    lea rsi, [rsp + 8]                      # argv
    lea rdx, [rsi + rdi * 8 + 8]            # envp = argv + argc + 1
    mov qword ptr [rip + _environ], rdx
    call _main                              # rsp is 16-aligned here
    mov edi, eax
    mov eax, SYS_exit_group
    syscall

# Pass-through syscalls: the C signature matches the kernel's. (Named
# SYSCALL_FN because macro names would shadow the `syscall` instruction.)
.macro SYSCALL_FN name, nr
FN \name
    mov r10, rcx
    mov eax, \nr
    syscall
    ret
.endm

SYSCALL_FN _read,       SYS_read
SYSCALL_FN _write,      SYS_write
SYSCALL_FN _close,      SYS_close
SYSCALL_FN _lseek,      SYS_lseek
SYSCALL_FN _socket,     SYS_socket
SYSCALL_FN _setsockopt, SYS_setsockopt
SYSCALL_FN _bind,       SYS_bind
SYSCALL_FN _listen,     SYS_listen
SYSCALL_FN _accept,     SYS_accept
SYSCALL_FN _access,     SYS_access

# int _open(path, flags) — open(path, flags, 0)
FN _open
    xor edx, edx
    mov eax, SYS_open
    syscall
    ret

# _signal(sig, handler) — only used for signal(SIGPIPE, SIG_IGN)
FN _signal
    sub rsp, 40                             # struct sigaction: handler, flags, restorer, mask
    mov qword ptr [rsp], rsi
    mov qword ptr [rsp + 8], 0
    mov qword ptr [rsp + 16], 0
    mov qword ptr [rsp + 24], 0
    mov rsi, rsp
    xor edx, edx
    mov r10d, 8                             # sizeof(sigset_t)
    mov eax, SYS_rt_sigaction
    syscall
    add rsp, 40
    ret

# time_t _time(time_t *out) — seconds since the epoch
FN _time
    push rdi
    sub rsp, 16
    mov edi, CLOCK_REALTIME
    mov rsi, rsp
    mov eax, SYS_clock_gettime
    syscall
    mov rax, qword ptr [rsp]
    add rsp, 16
    pop rdi
    test rdi, rdi
    jz 1f
    mov qword ptr [rdi], rax
1:  ret

# uint64 _clock_gettime_nsec_np(clock) — monotonic nanoseconds (clock ignored)
FN _clock_gettime_nsec_np
    sub rsp, 24
    mov edi, CLOCK_MONOTONIC
    mov rsi, rsp
    mov eax, SYS_clock_gettime
    syscall
    imul rax, qword ptr [rsp], 1000000000   # tv_sec
    add rax, qword ptr [rsp + 8]            # tv_nsec
    add rsp, 24
    ret

# struct tm *_localtime_r(const time_t *t, struct tm *out) — UTC.
# Fills tm_sec, tm_min, tm_hour, tm_mday, tm_mon, tm_year (ints at 0..20).
# Date math is Howard Hinnant's civil_from_days. Unsigned: t >= 1970.
FN _localtime_r
    mov r8, rsi                             # out
    mov rax, qword ptr [rdi]
    xor edx, edx
    mov ecx, 86400
    div rcx                                 # rax = days, rdx = second of day
    mov r9, rax                             # days
    mov rax, rdx
    xor edx, edx
    mov ecx, 3600
    div rcx
    mov dword ptr [r8 + 8], eax             # tm_hour
    mov rax, rdx
    xor edx, edx
    mov ecx, 60
    div rcx
    mov dword ptr [r8 + 4], eax             # tm_min
    mov dword ptr [r8], edx                 # tm_sec
    # z = days + 719468; era = z / 146097; doe = z % 146097
    lea rax, [r9 + 719468]
    xor edx, edx
    mov ecx, 146097
    div rcx
    mov r9, rax                             # era
    mov r10, rdx                            # doe
    # yoe = (doe - doe/1460 + doe/36524 - doe/146096) / 365
    mov r11, r10
    mov rax, r10
    xor edx, edx
    mov ecx, 1460
    div rcx
    sub r11, rax
    mov rax, r10
    xor edx, edx
    mov ecx, 36524
    div rcx
    add r11, rax
    mov rax, r10
    xor edx, edx
    mov ecx, 146096
    div rcx
    sub r11, rax
    mov rax, r11
    xor edx, edx
    mov ecx, 365
    div rcx
    mov r11, rax                            # yoe
    # y = yoe + era * 400
    imul r9, r9, 400
    add r9, r11                             # y
    # doy = doe - (365*yoe + yoe/4 - yoe/100)
    imul rsi, r11, 365
    mov rax, r11
    shr rax, 2
    add rsi, rax
    mov rax, r11
    xor edx, edx
    mov ecx, 100
    div rcx
    sub rsi, rax
    sub r10, rsi                            # doy
    # mp = (5*doy + 2) / 153
    lea rax, [r10 + r10 * 4 + 2]
    xor edx, edx
    mov ecx, 153
    div rcx
    mov r11, rax                            # mp
    # d = doy - (153*mp + 2)/5 + 1
    imul rax, r11, 153
    add rax, 2
    xor edx, edx
    mov ecx, 5
    div rcx
    sub r10, rax
    inc r10
    mov dword ptr [r8 + 12], r10d           # tm_mday
    # m = mp < 10 ? mp + 3 : mp - 9 ; tm_mon = m - 1 ; y += (m <= 2)
    lea rax, [r11 + 3]
    lea rcx, [r11 - 9]
    cmp r11, 10
    cmovae rax, rcx                         # m (1..12)
    lea rcx, [rax - 1]
    mov dword ptr [r8 + 16], ecx            # tm_mon
    cmp rax, 2
    ja 1f
    inc r9
1:  sub r9, 1900
    mov dword ptr [r8 + 20], r9d            # tm_year
    mov rax, r8
    ret

# char *_getenv(name) — scans the envp captured by _start
FN _getenv
    mov r8, qword ptr [rip + _environ]
    test r8, r8
    jz 9f
1:  mov r9, qword ptr [r8]                  # "KEY=value"
    add r8, 8
    test r9, r9
    jz 9f
    xor ecx, ecx
2:  movzx eax, byte ptr [rdi + rcx]
    movzx edx, byte ptr [r9 + rcx]
    test eax, eax
    jz 3f
    cmp eax, edx
    jne 1b
    inc rcx
    jmp 2b
3:  cmp edx, 61                             # '='
    jne 1b
    lea rax, [r9 + rcx + 1]
    ret
9:  xor eax, eax
    ret

# ---------------------------------------------------------------------------
#  long _random_bytes(buf, len) — fill buf from the kernel CSPRNG.
#  0 on success, -errno on failure (getrandom may return short reads).
# ---------------------------------------------------------------------------
FN _random_bytes
    mov r8, rdi
    mov r9, rsi
1:  test r9, r9
    jz 2f
    mov rdi, r8
    mov rsi, r9
    xor edx, edx
    mov eax, SYS_getrandom
    syscall
    cmp rax, -4                             # -EINTR: retry
    je 1b
    test rax, rax
    js 3f
    add r8, rax
    sub r9, rax
    jmp 1b
2:  xor eax, eax
3:  ret
