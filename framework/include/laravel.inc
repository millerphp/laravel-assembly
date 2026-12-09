// ============================================================================
//  Laravel/Assembly — framework macros shared by every target
//
//  A build picks one OS and one architecture (see the Makefile):
//      os.inc     framework/include/os/<darwin|linux>/    sections, constants
//      arch.inc   framework/include/arch/<arm64|x86_64>/  LA, LSTR, FN, ENTER...
//
//  This file is included by architecture-specific code AND by pure-data files
//  (routes/web.s, database/tables/*.s), so it must stay instruction-free and
//  only use comments that every assembler accepts: "//" at the start of a
//  line, or C-style block comments.
// ============================================================================
.include "os.inc"
.include "arch.inc"
.include "view.inc"
.include "thread.inc"

// ---------------------------------------------------------------------------
//  Routing  —  routes/web.s uses these like Laravel's Route facade:
//
//      Route_get  "/posts/{slug}", PostController, show, "posts.show"
//
//  Each route entry is 5 quads: method, uri, handler, action, name.
// ---------------------------------------------------------------------------
.macro ROUTE_ENTRY method, uri, ctrl, meth, name
    SECTION_CSTRING
l_rm_\@: .asciz "\method"
l_ru_\@: .asciz "\uri"
l_ra_\@: .asciz "\ctrl@\meth"
l_rn_\@: .asciz "\name"
    SECTION_DATA
    .p2align 3
    .quad l_rm_\@, l_ru_\@, _\ctrl\()_\meth, l_ra_\@, l_rn_\@
    SECTION_TEXT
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
.macro Route_patch uri, ctrl, meth, name=""
    ROUTE_ENTRY PATCH, \uri, \ctrl, \meth, \name
.endm
.macro Route_delete uri, ctrl, meth, name=""
    ROUTE_ENTRY DELETE, \uri, \ctrl, \meth, \name
.endm

.macro ROUTES_BEGIN
    SECTION_DATA
    .p2align 3
    .globl _routes
_routes:
    SECTION_TEXT
.endm

.macro ROUTES_END
    SECTION_DATA
    .quad 0, 0, 0, 0, 0
    SECTION_TEXT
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
//  Blade functions — framework/View/functions.s maps the PHP function names a
//  template may call to their handlers (see framework/View/ENGINE.md):
//
//      BLADE_FUNCTION "strtoupper", _fn_strtoupper
//
//  Each entry is 2 quads: name cstr, handler.
// ---------------------------------------------------------------------------
.macro BLADE_FUNCTIONS_BEGIN
    SECTION_CONST
    .p2align 3
    .globl _blade_functions
_blade_functions:
    SECTION_TEXT
.endm

.macro BLADE_FUNCTION name, handler
    SECTION_CSTRING
l_bf_\@: .asciz "\name"
    SECTION_CONST
    .quad l_bf_\@, \handler
    SECTION_TEXT
.endm

.macro BLADE_FUNCTIONS_END
    SECTION_CONST
    .quad 0, 0
    SECTION_TEXT
.endm

// ---------------------------------------------------------------------------
//  Blade directive table (framework/View/directives.s):
//
//      BLADE_DIRECTIVES_BEGIN
//      BLADE_DIRECTIVE "if", _bd_if, DK_OPEN
//      BLADE_DIRECTIVE "verbatim", _bd_verbatim, DK_RAW, "@endverbatim"
//      BLADE_DIRECTIVES_END
//
//  Each entry is 4 quads (DIR_* in view.inc): name cstr, handler, flags,
//  raw-end cstr (or 0). Write flag expressions without spaces.
// ---------------------------------------------------------------------------
.macro BLADE_DIRECTIVES_BEGIN
    SECTION_CONST
    .p2align 3
    .globl _blade_directives
_blade_directives:
    SECTION_TEXT
.endm

.macro BLADE_DIRECTIVE name, handler, flags=0, rawend
    SECTION_CSTRING
l_bd_\@: .asciz "\name"
.ifnb \rawend
l_bde_\@: .asciz "\rawend"
.endif
    SECTION_CONST
.ifnb \rawend
    .quad l_bd_\@, \handler, \flags, l_bde_\@
.else
    .quad l_bd_\@, \handler, \flags, 0
.endif
    SECTION_TEXT
.endm

.macro BLADE_DIRECTIVES_END
    SECTION_CONST
    .quad 0, 0, 0, 0
    SECTION_TEXT
.endm

// ---------------------------------------------------------------------------
//  Class components — app/View/components.s maps <x-name> tags to asm
//  "classes" (see framework/View/ENGINE.md, components):
//
//      BLADE_COMPONENT "greeting", _Component_Greeting, "name"
//
//  The last field lists the constructor parameters (camelCase, comma
//  separated): those attributes become the handler's data, the rest go to
//  $attributes. The handler is  view_cstr handler(data_ARR)  and binds the
//  component's public properties with _view_with_*. Each entry is 3 quads.
// ---------------------------------------------------------------------------
.macro BLADE_COMPONENTS_BEGIN
    SECTION_CONST
    .p2align 3
    .globl _blade_components
_blade_components:
    SECTION_TEXT
.endm

.macro BLADE_COMPONENT name, handler, params=""
    SECTION_CSTRING
l_bc_\@: .asciz "\name"
l_bcp_\@: .asciz "\params"
    SECTION_CONST
    .quad l_bc_\@, \handler, l_bcp_\@
    SECTION_TEXT
.endm

.macro BLADE_COMPONENTS_END
    SECTION_CONST
    .quad 0, 0, 0
    SECTION_TEXT
.endm
