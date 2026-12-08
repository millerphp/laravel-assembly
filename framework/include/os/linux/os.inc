// ============================================================================
//  os.inc — Linux (ELF, static, no libc). The kernel is reached with raw
//  syscalls; framework/Platform/Linux.<arch>.s provides the handful of
//  libc-shaped entry points the framework calls (_read, _socket, ...).
// ============================================================================
.equ OS_DARWIN, 0
.equ OS_LINUX, 1

.macro SECTION_TEXT
    .text
.endm
.macro SECTION_CSTRING
    .section .rodata.str
.endm
.macro SECTION_DATA
    .data
.endm
.macro SECTION_CONST
    .section .rodata
.endm

// Zero-filled storage; does not change the current section.
.macro BSS name, size, align
    .pushsection .bss
    .p2align \align
\name: .space \size
    .popsection
.endm

// <asm-generic/socket.h> (same values on arm64 and x86_64)
.equ SOL_SOCKET,   1
.equ SO_REUSEADDR, 2
.equ SO_RCVTIMEO,  20
// struct sockaddr_in starts with sin_family (u16)
.equ SOCKADDR_FAMILY_HALF, 2
