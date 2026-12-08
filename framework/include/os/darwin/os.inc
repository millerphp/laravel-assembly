// ============================================================================
//  os.inc — macOS (Mach-O). Kernel calls go through libSystem, which macOS
//  requires instead of raw syscalls: read, write, open, socket, ...
// ============================================================================
.equ OS_DARWIN, 1
.equ OS_LINUX, 0

.macro SECTION_TEXT
    .text
.endm
.macro SECTION_CSTRING
    .section __TEXT,__cstring,cstring_literals
.endm
.macro SECTION_DATA
    .section __DATA,__data
.endm
.macro SECTION_CONST
    .section __DATA,__const
.endm

// Zero-filled storage; does not change the current section.
.macro BSS name, size, align
    .zerofill __DATA,__bss,\name,\size,\align
.endm

// <sys/socket.h>
.equ SOL_SOCKET,   0xffff
.equ SO_REUSEADDR, 0x0004
.equ SO_RCVTIMEO,  0x1006
.equ SO_NOSIGPIPE, 0x1022
// struct sockaddr_in starts with sin_len (u8), then sin_family (u8)
.equ SOCKADDR_FAMILY_HALF, (2 << 8) | 16
