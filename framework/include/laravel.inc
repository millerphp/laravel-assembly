// ============================================================================
//  Laravel/Assembly — framework macros (AArch64, Mach-O, Apple Silicon)
//
//  Calling convention: standard AAPCS64 / Apple arm64 ABI.
//    x0-x7   arguments / results        x19-x28  callee-saved
//    x9-x15  scratch                    x29 fp, x30 lr, sp 16-byte aligned
//  Strings are usually passed as slices: (x0 = ptr, x1 = len).
// ============================================================================

// Load the address of a symbol (PC-relative, PIE safe).
.macro LA reg, sym
    adrp \reg, \sym@PAGE
    add  \reg, \reg, \sym@PAGEOFF
.endm

// Load a 64-bit global value.
.macro LDG reg, sym
    adrp \reg, \sym@PAGE
    ldr  \reg, [\reg, \sym@PAGEOFF]
.endm

// Store a 64-bit register into a global (clobbers \tmp).
.macro STG reg, sym, tmp
    adrp \tmp, \sym@PAGE
    str  \reg, [\tmp, \sym@PAGEOFF]
.endm

// Load the address of an inline C string literal.
.macro LSTR reg, text
    .section __TEXT,__cstring,cstring_literals
l_str_\@: .asciz "\text"
    .text
    LA \reg, l_str_\@
.endm

// Function entry/exit with a frame record plus N callee-saved pairs.
.macro FN name
    .text
    .globl \name
    .p2align 2
\name:
.endm

.macro ENTER
    stp x29, x30, [sp, #-96]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    stp x23, x24, [sp, #48]
    stp x25, x26, [sp, #64]
    stp x27, x28, [sp, #80]
.endm

.macro LEAVE
    ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x23, x24, [sp, #48]
    ldp x25, x26, [sp, #64]
    ldp x27, x28, [sp, #80]
    ldp x29, x30, [sp], #96
    ret
.endm

// ---------------------------------------------------------------------------
//  Routing  —  routes/web.s uses these like Laravel's Route facade:
//
//      Route_get  "/posts/{slug}", PostController, show, "posts.show"
//
//  Each route entry is 5 quads: method, uri, handler, action, name.
// ---------------------------------------------------------------------------
.macro ROUTE_ENTRY method, uri, ctrl, meth, name
    .section __TEXT,__cstring,cstring_literals
l_rm_\@: .asciz "\method"
l_ru_\@: .asciz "\uri"
l_ra_\@: .asciz "\ctrl@\meth"
l_rn_\@: .asciz "\name"
    .section __DATA,__data
    .p2align 3
    .quad l_rm_\@, l_ru_\@, _\ctrl\()_\meth, l_ra_\@, l_rn_\@
    .text
.endm

.macro Route_get uri, ctrl, meth, name=""
    ROUTE_ENTRY GET, \uri, \ctrl, \meth, \name
.endm
.macro Route_post uri, ctrl, meth, name=""
    ROUTE_ENTRY POST, \uri, \ctrl, \meth, \name
.endm
.macro Route_put uri, ctrl, meth, name=""
    ROUTE_ENTRY PUT, \uri, \ctrl, \meth, \name
.endm
.macro Route_delete uri, ctrl, meth, name=""
    ROUTE_ENTRY DELETE, \uri, \ctrl, \meth, \name
.endm

.macro ROUTES_BEGIN
    .section __DATA,__data
    .p2align 3
    .globl _routes
_routes:
    .text
.endm

.macro ROUTES_END
    .section __DATA,__data
    .quad 0, 0, 0, 0, 0
    .text
.endm

.equ ROUTE_SIZE, 40

// ---------------------------------------------------------------------------
//  Models — a static "table" is a collection:
//      .quad count, nfields, fieldnames_ptr, rows_ptr
//  rows are nfields C-string pointers each.
// ---------------------------------------------------------------------------
.equ COLL_COUNT,   0
.equ COLL_NFIELDS, 8
.equ COLL_FIELDS,  16
.equ COLL_ROWS,    24

// ---------------------------------------------------------------------------
//  Controller helpers
// ---------------------------------------------------------------------------
// view_with "key", <reg holding cstr>
.macro WITH_CSTR key, reg
    mov x1, \reg
    LSTR x0, "\key"
    bl _view_with_cstr
.endm

.macro WITH_LIT key, text
    LSTR x1, "\text"
    LSTR x0, "\key"
    bl _view_with_cstr
.endm

.macro VIEW name
    LSTR x0, "\name"
    bl _view
.endm
