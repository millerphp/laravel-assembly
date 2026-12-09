// ============================================================================
//  Platform — macOS on Apple Silicon.
//  libSystem provides _main's caller and every kernel call (_read, _socket,
//  _localtime_r, ...), so all that is left to define is who we are, plus
//  the odd wrapper where the libc shape differs from ours.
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
