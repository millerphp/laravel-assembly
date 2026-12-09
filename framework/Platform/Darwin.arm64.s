// ============================================================================
//  Platform — macOS on Apple Silicon.
//  libSystem provides _main's caller and every kernel call (_read, _socket,
//  _localtime_r, ...), so all that is left to define is who we are, plus
//  the odd wrapper where the libc shape differs from ours.
//
//  The database file layer (contract shared with framework/Platform/Linux.*.s):
//
//    fd    _open3(path, flags, mode)          O_* flags from os.inc
//    n     _sys_pread(fd, buf, len, off)      one call: may be short
//    n     _sys_pwrite(fd, buf, len, off)     one call: may be short
//    0     _sys_fsync(fd)
//    0     _sys_ftruncate(fd, len)
//    size  _fstat_size(fd)
//    0     _sys_unlink(path)
//    0     _fcntl_lock(fd, type, start, len)  F_SETLK, SEEK_SET; busy = -EAGAIN
//    us    _now_us()                          UTC microseconds (gettimeofday)
//
//  The memory manager's (Support/Chunks), libSystem's mmap/munmap/madvise:
//
//    addr  _sys_mmap(addr, len, prot, flags)  anonymous (fd -1, offset 0);
//                                             -errno on failure
//    0     _sys_munmap(addr, len)
//    0     _sys_madvise(addr, len, advice)    MADV_RELEASE (= MADV_FREE)
//
//  The thread runtime's (Foundation/Threads, phase T; same contract as Linux):
//
//    0     _thread_start(ctx, entry)          pthread_create on the region's
//                                             stack (pthread_attr_setstack);
//                                             pthread_t kept in TC_PTHREAD
//    1     _thread_gone(ctx)                  pthread_join (called once the
//                                             worker said TS_EXITING)
//    0     _sys_mprotect(addr, len, prot)
//    0     _sys_shutdown(fd, how)
//    n     _poll_in(fd, timeout_ms)
//    0     _sig_install(sig, handler)         sigaction, no SA_RESTART
//    0     _sig_block(unblock)                pthread_sigmask, SIGINT+SIGTERM
//    0     _set_nonblock(fd, on)
//
//  _main: TPIDR_EL0 is libSystem's, so a thread finds its context at the base
//  of its stack region (thread.inc, TCTX). _main maps a TSTACK_REGION-aligned
//  region for the main thread, moves sp onto it and calls _kernel_main.
//
//  Unlike libSystem (-1 + errno) these return -errno, like raw Linux
//  syscalls, so callers are the same on every target. The plain names
//  (_pread, _unlink, ...) are libSystem's own, hence the _sys_ prefix.
//  open() and fcntl() are variadic: on Apple arm64 the variadic argument
//  goes on the stack, not in a register.
// ============================================================================
.include "laravel.inc"

SECTION_CSTRING
.globl _platform_arch, _platform_os, _platform_format
_platform_arch:   .asciz "arm64"
_platform_os:     .asciz "macOS"
_platform_format: .asciz "Mach-O"

// long _random_bytes(buf, len) — arc4random_buf never fails; always 0
FN _random_bytes
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _arc4random_buf
    mov x0, #0
    ldp x29, x30, [sp], #16
    ret

// Tail of every wrapper: x0 is libSystem's result (-1 on failure). Turn a
// failure into -errno, then pop the 16-byte frame record and return.
// \int = 1 when the result is a C int (sign-extend it first).
.macro ERRNO_RET int
.if \int
    sxtw x0, w0
.endif
    cmn x0, #1
    b.ne 1f
    bl ___error
    ldrsw x0, [x0]
    neg x0, x0
1:  ldp x29, x30, [sp], #16
    ret
.endm

.macro WRAP name, fn, int
FN \name
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl \fn
    ERRNO_RET \int
.endm

WRAP _sys_pread,     _pread,     0
WRAP _sys_pwrite,    _pwrite,    0
WRAP _sys_fsync,     _fsync,     1
WRAP _sys_ftruncate, _ftruncate, 1
WRAP _sys_unlink,    _unlink,    1

WRAP _sys_munmap,    _munmap,    1
WRAP _sys_madvise,   _madvise,   1

// addr _sys_mmap(addr, len, prot, flags) — mmap(addr, len, prot, flags, -1, 0);
// MAP_FAILED (-1) becomes -errno
FN _sys_mmap
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x4, #-1
    mov x5, #0
    bl _mmap
    ERRNO_RET 0

// noreturn _sys_exit(code) — _exit(2): no atexit handlers, no stdio flush
FN _sys_exit
    b __exit

// int _open3(path, flags, mode) — open(path, flags, ...): mode on the stack
FN _open3
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    sub sp, sp, #16
    str x2, [sp]
    bl _open
    add sp, sp, #16
    ERRNO_RET 1

// long _fstat_size(fd) — st_size, or -errno. struct stat (64-bit inodes)
// is 144 bytes with st_size at 96.
FN _fstat_size
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    sub sp, sp, #144
    mov x1, sp
    bl _fstat
    cbnz w0, 1f
    ldr x0, [sp, #96]
    add sp, sp, #144
    ldp x29, x30, [sp], #16
    ret
1:  add sp, sp, #144
    ERRNO_RET 1

// int _fcntl_lock(fd, type, start, len) — fcntl(fd, F_SETLK, &flock).
// Darwin's struct flock: l_start 0, l_len 8, l_pid (int) 16,
// l_type (short) 20, l_whence (short) 22; 24 bytes.
FN _fcntl_lock
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    sub sp, sp, #48
    stp x2, x3, [sp, #16]           // l_start, l_len
    str wzr, [sp, #32]              // l_pid
    strh w1, [sp, #36]              // l_type
    strh wzr, [sp, #38]             // l_whence = SEEK_SET
    add x9, sp, #16
    str x9, [sp]                    // variadic arg: &flock
    mov x1, #F_SETLK
    bl _fcntl
    add sp, sp, #48
    ERRNO_RET 1

// uint64 _now_us() — gettimeofday in microseconds (UTC)
FN _now_us
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    sub sp, sp, #16
    mov x0, sp
    mov x1, #0
    bl _gettimeofday
    ldr x9, [sp]                    // tv_sec
    ldrsw x10, [sp, #8]             // tv_usec (int)
    mov x11, #0x4240
    movk x11, #0xf, lsl #16         // 1,000,000
    madd x0, x9, x11, x10
    add sp, sp, #16
    ldp x29, x30, [sp], #16
    ret

// ---------------------------------------------------------------------------
//  Process entry: the main thread's context + stack region, then the app
// ---------------------------------------------------------------------------
FN _main
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    mov x19, x0
    mov x20, x1
    mov x0, #0
    mov x1, #(2 * TSTACK_REGION)
    mov x2, #(PROT_READ | PROT_WRITE)
    mov x3, #(MAP_PRIVATE | MAP_ANON)
    bl _sys_mmap
    tbnz x0, #63, 8f
    mov x21, x0
    add x22, x0, #(TSTACK_REGION - 1) & 0xfff
    add x22, x22, #((TSTACK_REGION - 1) >> 12), lsl #12
    and x22, x22, #~(TSTACK_REGION - 1)
    subs x1, x22, x21               // trim the head
    b.eq 1f
    mov x0, x21
    bl _sys_munmap
1:  add x0, x22, #(TSTACK_REGION >> 12), lsl #12
    mov x9, #(2 * TSTACK_REGION)
    add x9, x21, x9
    subs x1, x9, x0                 // trim the tail
    b.eq 2f
    bl _sys_munmap
2:  str x22, [x22, #TC_SELF]
    str x22, [x22, #TC_REGION]
    mov x9, #TSTACK_REGION
    str x9, [x22, #TC_RSIZE]
    add x0, x22, #(TC_PAGES >> 12), lsl #12
    mov x1, #TSTACK_GUARD
    mov x2, #0                      // PROT_NONE
    bl _sys_mprotect
    mov x9, sp
    add x10, x22, #(TSTACK_REGION >> 12), lsl #12
    mov sp, x10
    stp x9, xzr, [sp, #-16]!        // the libSystem stack, to return to
    mov x0, x19
    mov x1, x20
    bl _kernel_main
    ldp x9, xzr, [sp], #16
    mov sp, x9
    ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x29, x30, [sp], #48
    ret
8:  mov x0, #70                     // no memory for the main thread's region
    bl __exit

// ---------------------------------------------------------------------------
//  Threads (phase T)
// ---------------------------------------------------------------------------
// 0 _thread_start(ctx, entry)
FN _thread_start
    stp x29, x30, [sp, #-112]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov x19, x0
    mov x20, x1
    add x0, sp, #32                 // pthread_attr_t (64 bytes)
    bl _pthread_attr_init
    add x0, sp, #32
    ldr x1, [x19, #TC_REGION]
    add x1, x1, #((TC_PAGES + TSTACK_GUARD) >> 12), lsl #12
    ldr x2, [x19, #TC_RSIZE]
    sub x2, x2, #((TC_PAGES + TSTACK_GUARD) >> 12), lsl #12
    bl _pthread_attr_setstack
    add x0, x19, #TC_PTHREAD
    add x1, sp, #32
    mov x2, x20
    mov x3, x19
    bl _pthread_create
    mov x20, x0
    add x0, sp, #32
    bl _pthread_attr_destroy
    neg x0, x20                     // pthread_create returns the error number
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #112
    ret

// 1 _thread_gone(ctx) — joins (the worker has finished its work)
FN _thread_gone
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    ldr x0, [x0, #TC_PTHREAD]
    mov x1, #0
    bl _pthread_join
    mov x0, #1
    ldp x29, x30, [sp], #16
    ret

WRAP _sys_mprotect,  _mprotect,  1
WRAP _sys_shutdown,  _shutdown,  1

// n _poll_in(fd, timeout_ms)
FN _poll_in
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str w0, [sp, #16]               // struct pollfd { int fd; short events, revents }
    mov w9, #1                      // POLLIN
    str w9, [sp, #20]
    mov x2, x1
    add x0, sp, #16
    mov x1, #1
    bl _poll
    sxtw x0, w0
    ldp x29, x30, [sp], #32
    ret

// _sig_install(sig, handler) — struct sigaction { handler, mask u32, flags int }
FN _sig_install
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x1, xzr, [sp, #16]
    add x1, sp, #16
    mov x2, #0
    bl _sigaction
    ldp x29, x30, [sp], #32
    ret

// _sig_block(unblock) — SIG_BLOCK 1 / SIG_UNBLOCK 2
FN _sig_block
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    mov w9, #0x4002                 // sigset_t: SIGINT, SIGTERM
    str w9, [sp, #16]
    add x0, x0, #1
    add x1, sp, #16
    mov x2, #0
    bl _pthread_sigmask
    ldp x29, x30, [sp], #32
    ret

// _set_nonblock(fd, on) — fcntl is variadic: its third argument on the stack
FN _set_nonblock
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov x19, x0
    mov x20, x1
    mov x1, #3                      // F_GETFL
    bl _fcntl
    tbnz w0, #31, 9f
    orr w9, w0, #4                  // O_NONBLOCK
    bic w10, w0, #4
    cmp x20, #0
    csel w9, w9, w10, ne
    sub sp, sp, #16
    str x9, [sp]
    mov x0, x19
    mov x1, #4                      // F_SETFL
    bl _fcntl
    add sp, sp, #16
9:  ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #48
    ret
