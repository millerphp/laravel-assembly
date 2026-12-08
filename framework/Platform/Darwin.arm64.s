// ============================================================================
//  Platform — macOS on Apple Silicon.
//  libSystem provides _main's caller and every kernel call (_read, _socket,
//  _localtime_r, ...), so all that is left to define is who we are.
// ============================================================================
.include "laravel.inc"

SECTION_CSTRING
.globl _platform_arch, _platform_os, _platform_format
_platform_arch:   .asciz "arm64"
_platform_os:     .asciz "macOS"
_platform_format: .asciz "Mach-O"
