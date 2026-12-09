// ============================================================================
//  Platform — Linux on arm64. No libc: a static ELF that talks to the kernel
//  with `svc #0` (syscall number in x8, args in x0-x5, result or -errno in x0).
//
//  It provides the process entry point and the libc-shaped functions the
//  framework calls, so the framework itself is the same code as on macOS:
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
_platform_arch:   .asciz "arm64"
_platform_os:     .asciz "Linux"
_platform_format: .asciz "ELF"

SECTION_DATA
.p2align 3
_environ: .quad 0

// <asm-generic/unistd.h>
.equ SYS_faccessat,     48
.equ SYS_openat,        56
.equ SYS_close,         57
.equ SYS_lseek,         62
.equ SYS_read,          63
.equ SYS_write,         64
.equ SYS_exit_group,    94
.equ SYS_clock_gettime, 113
.equ SYS_rt_sigaction,  134
.equ SYS_socket,        198
.equ SYS_bind,          200
.equ SYS_listen,        201
.equ SYS_accept,        202
.equ SYS_setsockopt,    208
.equ SYS_getrandom,     278

.equ AT_FDCWD,        -100
.equ CLOCK_REALTIME,  0
.equ CLOCK_MONOTONIC, 1

// ---------------------------------------------------------------------------
//  Process entry. The kernel leaves [sp] = argc, then argv[], NULL, envp[].
// ---------------------------------------------------------------------------
FN _start
    mov x29, #0
    mov x30, #0
    ldr x0, [sp]                    // argc
    add x1, sp, #8                  // argv
    add x2, x1, x0, lsl #3
    add x2, x2, #8                  // envp = argv + argc + 1
    STG x2, _environ, x9
    bl _main
    mov x8, #SYS_exit_group
    svc #0

// Straight pass-through syscalls: the C signature matches the kernel's.
.macro SYSCALL name, nr
FN \name
    mov x8, #\nr
    svc #0
    ret
.endm

SYSCALL _read,       SYS_read
SYSCALL _write,      SYS_write
SYSCALL _close,      SYS_close
SYSCALL _lseek,      SYS_lseek
SYSCALL _socket,     SYS_socket
SYSCALL _setsockopt, SYS_setsockopt
SYSCALL _bind,       SYS_bind
SYSCALL _listen,     SYS_listen
SYSCALL _accept,     SYS_accept

// int _open(path, flags) — openat(AT_FDCWD, path, flags, 0)
FN _open
    mov x2, x1
    mov x1, x0
    mov x0, #AT_FDCWD
    mov x3, #0
    mov x8, #SYS_openat
    svc #0
    ret

// int _access(path, mode) — faccessat(AT_FDCWD, path, mode)
FN _access
    mov x2, x1
    mov x1, x0
    mov x0, #AT_FDCWD
    mov x8, #SYS_faccessat
    svc #0
    ret

// _signal(sig, handler) — only used for signal(SIGPIPE, SIG_IGN)
FN _signal
    sub sp, sp, #32                 // struct sigaction: handler, flags, restorer, mask
    stp x1, xzr, [sp]
    stp xzr, xzr, [sp, #16]
    mov x1, sp
    mov x2, #0
    mov x3, #8                      // sizeof(sigset_t)
    mov x8, #SYS_rt_sigaction
    svc #0
    add sp, sp, #32
    ret

// time_t _time(time_t *out) — seconds since the epoch
FN _time
    mov x10, x0
    sub sp, sp, #16
    mov x0, #CLOCK_REALTIME
    mov x1, sp
    mov x8, #SYS_clock_gettime
    svc #0
    ldr x0, [sp]
    add sp, sp, #16
    cbz x10, 1f
    str x0, [x10]
1:  ret

// uint64 _clock_gettime_nsec_np(clock) — monotonic nanoseconds (clock ignored)
FN _clock_gettime_nsec_np
    sub sp, sp, #16
    mov x0, #CLOCK_MONOTONIC
    mov x1, sp
    mov x8, #SYS_clock_gettime
    svc #0
    ldp x9, x10, [sp]               // tv_sec, tv_nsec
    add sp, sp, #16
    movz x11, #0xca00
    movk x11, #0x3b9a, lsl #16      // 1,000,000,000
    madd x0, x9, x11, x10
    ret

// struct tm *_localtime_r(const time_t *t, struct tm *out) — UTC.
// Fills tm_sec, tm_min, tm_hour, tm_mday, tm_mon, tm_year (ints at 0..20).
// Date math is Howard Hinnant's civil_from_days.
FN _localtime_r
    ldr x2, [x0]                    // t (assumed >= 1970)
    mov x9, #0x5180
    movk x9, #0x1, lsl #16          // 86400
    udiv x3, x2, x9                 // days
    msub x4, x3, x9, x2             // seconds into the day
    mov x9, #3600
    udiv x5, x4, x9
    str w5, [x1, #8]                // tm_hour
    msub x4, x5, x9, x4
    mov x9, #60
    udiv x5, x4, x9
    str w5, [x1, #4]                // tm_min
    msub x4, x5, x9, x4
    str w4, [x1]                    // tm_sec
    // z = days + 719468; era = z / 146097; doe = z - era * 146097
    mov x9, #0xfa6c
    movk x9, #0xa, lsl #16          // 719468
    add x3, x3, x9
    mov x9, #0x3ab1
    movk x9, #0x2, lsl #16          // 146097
    udiv x4, x3, x9                 // era
    msub x5, x4, x9, x3             // doe
    // yoe = (doe - doe/1460 + doe/36524 - doe/146096) / 365
    mov x9, #1460
    udiv x6, x5, x9
    sub x6, x5, x6
    mov x9, #36524
    udiv x7, x5, x9
    add x6, x6, x7
    mov x9, #0x3ab0
    movk x9, #0x2, lsl #16          // 146096
    udiv x7, x5, x9
    sub x6, x6, x7
    mov x9, #365
    udiv x6, x6, x9                 // yoe
    // y = yoe + era * 400
    mov x9, #400
    madd x7, x4, x9, x6             // y
    // doy = doe - (365*yoe + yoe/4 - yoe/100)
    mov x9, #365
    mul x10, x6, x9
    add x10, x10, x6, lsr #2
    mov x9, #100
    udiv x11, x6, x9
    sub x10, x10, x11
    sub x10, x5, x10                // doy
    // mp = (5*doy + 2) / 153; d = doy - (153*mp + 2)/5 + 1
    add x11, x10, x10, lsl #2
    add x11, x11, #2
    mov x9, #153
    udiv x11, x11, x9               // mp
    mul x12, x11, x9
    add x12, x12, #2
    mov x9, #5
    udiv x12, x12, x9
    sub x12, x10, x12
    add x12, x12, #1
    str w12, [x1, #12]              // tm_mday
    // m = mp < 10 ? mp + 3 : mp - 9 ; tm_mon = m - 1 ; y += (m <= 2)
    add x13, x11, #3
    sub x14, x11, #9
    cmp x11, #10
    csel x13, x13, x14, lo          // m (1..12)
    sub x14, x13, #1
    str w14, [x1, #16]              // tm_mon
    cmp x13, #2
    cinc x7, x7, ls
    sub x7, x7, #1900
    str w7, [x1, #20]               // tm_year
    mov x0, x1
    ret

// char *_getenv(name) — scans the envp captured by _start
FN _getenv
    LDG x9, _environ
    cbz x9, 9f
1:  ldr x10, [x9], #8               // "KEY=value"
    cbz x10, 9f
    mov x11, #0
2:  ldrb w12, [x0, x11]
    ldrb w13, [x10, x11]
    cbz w12, 3f
    cmp w12, w13
    b.ne 1b
    add x11, x11, #1
    b 2b
3:  cmp w13, #61                    // '='
    b.ne 1b
    add x0, x10, x11
    add x0, x0, #1
    ret
9:  mov x0, #0
    ret

// ---------------------------------------------------------------------------
//  long _random_bytes(buf, len) — fill buf from the kernel CSPRNG.
//  0 on success, -errno on failure (getrandom may return short reads).
// ---------------------------------------------------------------------------
FN _random_bytes
    mov x9, x0
    mov x10, x1
1:  cbz x10, 2f
    mov x0, x9
    mov x1, x10
    mov x2, #0
    mov x8, #SYS_getrandom
    svc #0
    cmn x0, #4                      // -EINTR: retry
    b.eq 1b
    tbnz x0, #63, 3f
    add x9, x9, x0
    sub x10, x10, x0
    b 1b
2:  mov x0, #0
3:  ret
