// ============================================================================
//  Illuminate\View — the Blade template engine, in assembly.
//
//  Templates live in resources/views/*.blade.html. Expressions inside {{ }},
//  @if(...), @foreach(...) and @php are PHP, evaluated by
//  framework/View/Expression.arm64.s; this file is the renderer and the
//  view-variable scope stack. Contract: framework/View/ENGINE.md
//
//    {{ expr }}  {!! expr !!}  {{-- comment --}}  @@ (literal @)  @{{ (literal {{)
//    @extends @section/@endsection/@show/@append/@overwrite @parent @yield
//    @hasSection @sectionMissing  @push @prepend @pushOnce @pushIf @stack
//    @include @includeIf @includeWhen @includeUnless @includeFirst @each
//    @fragment                                                  (layouts)
//    @if @elseif @else @endif  @unless  @isset  @empty  @env  @production
//    @switch @case @break @default @endswitch
//    @foreach @forelse/@empty @for @while  @break @continue  (optional condition)
//    @class @style @checked @selected @disabled @readonly @required @json @once
//    @php ... @endphp   @php(expr)   @verbatim ... @endverbatim
//    <x-component> tags, <x-slot>, @props, @aware    (Components.arm64.s)
//
//  Directives are looked up in the table in framework/View/directives.s.
//  Control flow runs like the PHP Blade compiles to: conditionals jump
//  forward over untaken branches, loops and @switch live on a control stack
//  (_ctl_stack) and their closing directive jumps back to the body.
// ============================================================================
.include "laravel.inc"

.equ MAX_CAP, 64                    // open @section/@push captures

// the directive just parsed by _dir_parse: _dir_tok, DT_* in view.inc

// control stack entry (a running loop or @switch)
.equ CT_KIND,  0                    // CT_FOREACH / CT_FOR / CT_WHILE / CT_SWITCH
.equ CT_BODY,  8                    // first byte of the body
.equ CT_CLOSE, 16                   // the directive that ends one pass of the body
.equ CT_AFTER, 24                   // where execution continues after the construct
.equ CT_P1,    32                   // foreach: key target; for/while: condition
.equ CT_L1,    40
.equ CT_P2,    48                   // foreach: value target; for: step
.equ CT_L2,    56
.equ CT_COLL,  64                   // foreach: the collection (slot)
.equ CT_LOOP,  88                   // foreach: LOOP*
.equ CT_INDEX, 96                   // iteration number
.equ CT_EMPTY, 104                  // forelse: start of the @empty branch, or 0
.equ CT_SIZE,  112
.equ CT_FOREACH, 1
.equ CT_FOR,     2
.equ CT_WHILE,   3
.equ CT_SWITCH,  4
.equ MAX_CTL,    64
.equ MAX_ITER,   1000000            // runaway-loop guard

// loaded view files (a per-request cache)
.equ VF_HASH, 0                     // FNV-1a of the path
.equ VF_PTR,  8
.equ VF_LEN,  16
.equ VF_SIZE, 24
.equ MAX_FILES, 128
.equ MAX_ONCE, 128

BSS _view_vars, MAX_VARS*VAR_SIZE, 4
BSS _ctl_stack, MAX_CTL*CT_SIZE, 4
BSS _view_files, MAX_FILES*VF_SIZE, 3
BSS _once_keys, MAX_ONCE*16, 3
BSS _cap_stack, MAX_CAP*24, 3

SECTION_DATA
.p2align 3
.globl _view_var_count, _view_frame_base, _current_loop, _view_shared_count
.globl _dir_tok, _last_tag_end
_view_var_count:  .quad 0
_view_frame_base: .quad 0           // first variable of the current frame
_current_loop:    .quad 0           // LOOP* of the innermost running @foreach
_view_depth:      .quad 0
_sections_arr:    .quad 0           // ARR: section name => content
_pushes_arr:      .quad 0           // ARR: stack name => ARR(render count => content)
_prepends_arr:    .quad 0
_cap_top:         .quad 0           // entries in _cap_stack
_render_count:    .quad 0           // views being rendered (Factory::$renderCount)
_pending_ext:     .quad 0, 0        // the running view's @extends(...) arguments
_last_tag_end:    .quad 0           // end of the last directive/echo rendered
_view_shared_count: .quad 0         // variables below this are View::share()d
_view_iso_base:   .quad 0           // first variable of an isolated frame, or 0
_view_path_buf:   .space 512
_view_root:       .quad 0           // view directory (VIEW_PATH or resources/views)
_view_root_len:   .quad 0
_var_overflow:    .space SLOT_SIZE  // scratch slot once MAX_VARS is exhausted
_dir_tok:         .space DT_SIZE
_ctl_top:         .quad 0           // entries in _ctl_stack
_ctl_base:        .quad 0           // first entry owned by the running _render
_view_file_count: .quad 0
_once_count:      .quad 0

// starts-with test at the render cursor (x19 .. x20)
.macro AT lit, target
    mov x0, x19
    sub x1, x20, x19
    LSTR x2, "\lit"
    bl _slice_starts_cstr
    cbnz x0, \target
.endm

// ---------------------------------------------------------------------------
//  View data — the scope stack, and view('x')->with('key', $value)
// ---------------------------------------------------------------------------
FN _view_reset
    STG xzr, _comp_top, x9
    STG xzr, _comp_cur_top, x9
    STG xzr, _view_var_count, x9
    STG xzr, _view_frame_base, x9
    STG xzr, _current_loop, x9
    STG xzr, _view_depth, x9
    STG xzr, _sections_arr, x9
    STG xzr, _pushes_arr, x9
    STG xzr, _prepends_arr, x9
    STG xzr, _cap_top, x9
    STG xzr, _render_count, x9
    STG xzr, _last_tag_end, x9
    STG xzr, _view_shared_count, x9
    STG xzr, _view_iso_base, x9
    LA x9, _pending_ext
    stp xzr, xzr, [x9]
    STG xzr, _ctl_top, x9
    STG xzr, _ctl_base, x9
    STG xzr, _view_file_count, x9
    STG xzr, _once_count, x9
    b _lang_reset                   // the translator's per-request cache

// slot _var_find(name_ptr, name_len) — newest binding of the name, or 0.
// Below an isolated frame (@each, components) only shared variables show.
FN _var_find
    ENTER
    mov x19, x0
    mov x20, x1
    LDG x21, _view_var_count
    LA x22, _view_vars
    LDG x24, _view_iso_base
    LDG x25, _view_shared_count
1:  cbz x21, 8f
    cmp x21, x24
    b.ne 2f
    cbz x24, 2f
    cmp x25, x24                    // jump down to the shared variables
    csel x21, x25, x24, lo
    mov x24, #0
    cbz x21, 8f
2:  sub x21, x21, #1
    mov x9, #VAR_SIZE
    madd x23, x21, x9, x22
    ldr x9, [x23, #VAR_NLEN]
    cmp x9, x20
    b.ne 1b
    ldr x0, [x23, #VAR_NAME]
    mov x1, x19
    mov x2, x20
    bl _mem_eq
    cbz x0, 1b
    add x0, x23, #VAR_SLOT
    LEAVE
8:  mov x0, #0
    LEAVE

// slot _var_slot(name_ptr, name_len) — the binding in the current frame,
// created if absent. A new binding starts as a copy of the same name from an
// outer frame (PHP passes an include its parent's variables by value), else null.
FN _var_slot
    ENTER
    mov x19, x0
    mov x20, x1
    LDG x21, _view_var_count
    LDG x24, _view_frame_base
    LA x22, _view_vars
1:  cmp x21, x24
    b.ls 5f
    sub x21, x21, #1
    mov x9, #VAR_SIZE
    madd x23, x21, x9, x22
    ldr x9, [x23, #VAR_NLEN]
    cmp x9, x20
    b.ne 1b
    ldr x0, [x23, #VAR_NAME]
    mov x1, x19
    mov x2, x20
    bl _mem_eq
    cbz x0, 1b
    add x0, x23, #VAR_SLOT
    LEAVE
5:  mov x0, x19                     // outer binding to copy from?
    mov x1, x20
    bl _var_find
    mov x25, x0
    LDG x21, _view_var_count
    cmp x21, #MAX_VARS
    b.hs 9f
    mov x9, #VAR_SIZE
    madd x23, x21, x9, x22
    stp x19, x20, [x23, #VAR_NAME]
    stp xzr, xzr, [x23, #VAR_SLOT]
    str xzr, [x23, #VAR_SLOT + 16]
    cbz x25, 6f
    ldp x9, x10, [x25]
    ldr x11, [x25, #16]
    stp x9, x10, [x23, #VAR_SLOT]
    str x11, [x23, #VAR_SLOT + 16]
    cmp x9, #V_ARRAY                // a copy: neither holder owns it now
    b.ne 6f
    str xzr, [x10, #ARR_OWNER]
6:  add x21, x21, #1
    STG x21, _view_var_count, x9
    add x0, x23, #VAR_SLOT
    LEAVE
9:  LA x0, _var_overflow
    stp xzr, xzr, [x0]
    str xzr, [x0, #16]
    LEAVE

// saved _view_frame_push() — open a frame (include, component)
FN _view_frame_push
    LDG x0, _view_frame_base
    LDG x9, _view_var_count
    STG x9, _view_frame_base, x10
    ret

// void _view_frame_pop(saved) — drop the frame's variables
FN _view_frame_pop
    LDG x9, _view_frame_base
    STG x9, _view_var_count, x10
    STG x0, _view_frame_base, x10
    ret

// (saved, saved_iso) _view_frame_push_isolated() — a frame that sees only
// the shared variables of the frames below (@each items, components)
FN _view_frame_push_isolated
    LDG x0, _view_frame_base
    LDG x1, _view_iso_base
    LDG x9, _view_var_count
    STG x9, _view_frame_base, x10
    STG x9, _view_iso_base, x10
    ret

// void _view_frame_pop_isolated(saved, saved_iso)
FN _view_frame_pop_isolated
    LDG x9, _view_frame_base
    STG x9, _view_var_count, x10
    STG x0, _view_frame_base, x10
    STG x1, _view_iso_base, x10
    ret

// void _view_share_mark() — the variables bound so far are View::share()d:
// isolated frames still see them. Call after binding the shared data.
FN _view_share_mark
    LDG x9, _view_var_count
    STG x9, _view_shared_count, x10
    ret

// void _view_with_value(name_cstr, t, a, b) — bind in the current frame
FN _view_with_value
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    bl _str_len
    mov x1, x0
    mov x0, x19
    bl _var_slot
    stp x20, x21, [x0]
    str x22, [x0, #16]
    cmp x20, #V_ARRAY
    b.ne 1f
    str xzr, [x21, #ARR_OWNER]
1:  LEAVE

// _view_with(name_cstr, ptr, len) — a string
FN _view_with
    mov x3, x2
    mov x2, x1
    mov x1, #V_STR
    b _view_with_value

// _view_with_cstr(name_cstr, cstr)
FN _view_with_cstr
    mov x2, #0
    cbz x1, 2f
1:  ldrb w9, [x1, x2]
    cbz w9, 2f
    add x2, x2, #1
    b 1b
2:  b _view_with

// _view_with_collection(name_cstr, collection) — a model table
FN _view_with_collection
    mov x2, x1
    mov x1, #V_TABLE
    mov x3, #0
    b _view_with_value

// _view_with_row(name_cstr, collection, row)
FN _view_with_row
    mov x3, x2
    mov x2, x1
    mov x1, #V_ROW
    b _view_with_value

// _view_with_int(name_cstr, n) / _view_with_uint — an int
FN _view_with_uint
FN _view_with_int
    mov x2, x1
    mov x1, #V_INT
    mov x3, #0
    b _view_with_value

// _view_with_bool(name_cstr, b)
FN _view_with_bool
    cmp x1, #0
    cset x2, ne
    mov x1, #V_BOOL
    mov x3, #0
    b _view_with_value

// ---------------------------------------------------------------------------
//  View files — "posts.show" => resources/views/posts/show.blade.html
// ---------------------------------------------------------------------------
// cstr _view_path(name_ptr, name_len) — "<root>/posts/show.blade.html".
// The root is VIEW_PATH (env or .env) when set, else resources/views.
// A name that does not fit yields "", which no file matches.
FN _view_path
    ENTER
    mov x19, x0
    mov x20, x1
    LDG x9, _view_root
    cbnz x9, 1f
    LSTR x0, "VIEW_PATH"
    bl _env
    cbnz x0, 0f
    LSTR x0, "resources/views"
    mov x1, #15
0:  STG x0, _view_root, x9
    STG x1, _view_root_len, x9
1:  LA x21, _view_path_buf
    strb wzr, [x21]
    cmp x20, #200
    b.hi 9f
    LDG x2, _view_root_len
    cmp x2, #256
    b.hi 9f
    mov x0, x21
    LDG x1, _view_root
    bl _mem_copy
    cmp x0, x21
    b.eq 2f
    ldurb w9, [x0, #-1]
    cmp w9, #47
    b.eq 2f
    mov w9, #47                     // root + '/'
    strb w9, [x0], #1
2:  cbz x20, 5f
    ldrb w9, [x19], #1
    sub x20, x20, #1
    cmp w9, #46                     // '.' -> '/'
    b.ne 4f
    mov w9, #47
4:  strb w9, [x0], #1
    b 2b
5:  LSTR x1, ".blade.html"
    bl _buf_cstr
    strb wzr, [x0]
9:  mov x0, x21
    LEAVE

FN _view_exists
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _view_path
    bl _file_exists
    ldp x29, x30, [sp], #16
    ret

// (ptr, len) _view_load(name_ptr, name_len) — the file's bytes, ptr = 0 if
// missing. Files are cached per request, so a view included in a loop is read
// once and keeps one address (which @once keys on).
FN _view_load
    ENTER
    bl _view_path
    mov x21, x0
    mov x22, #0x2325                // FNV-1a 64 of the path
    movk x22, #0x8422, lsl #16
    movk x22, #0x9ce4, lsl #32
    movk x22, #0xcbf2, lsl #48
    mov x23, #0x01b3
    movk x23, #0x100, lsl #32
1:  ldrb w9, [x0], #1
    cbz w9, 2f
    eor x22, x22, x9
    mul x22, x22, x23
    b 1b
2:  LA x24, _view_files
    LDG x25, _view_file_count
    mov x26, #0
3:  cmp x26, x25
    b.hs 5f
    ldr x9, [x24, #VF_HASH]
    cmp x9, x22
    b.ne 4f
    ldr x0, [x24, #VF_PTR]
    ldr x1, [x24, #VF_LEN]
    LEAVE
4:  add x24, x24, #VF_SIZE
    add x26, x26, #1
    b 3b
5:  mov x0, x21
    bl _file_read
    cbz x0, 9f
    cmp x25, #MAX_FILES
    b.hs 9f
    str x22, [x24, #VF_HASH]
    str x0, [x24, #VF_PTR]
    str x1, [x24, #VF_LEN]
    add x25, x25, #1
    STG x25, _view_file_count, x9
9:  LEAVE

// (hash, start) _view_file_of(ptr) — the loaded view file containing ptr,
// or (0, 0)
FN _view_file_of
    LA x9, _view_files
    LDG x10, _view_file_count
1:  cbz x10, 8f
    ldr x11, [x9, #VF_PTR]
    ldr x12, [x9, #VF_LEN]
    cmp x0, x11
    b.lo 2f
    add x12, x11, x12
    cmp x0, x12
    b.hs 2f
    ldr x0, [x9, #VF_HASH]
    mov x1, x11
    ret
2:  add x9, x9, #VF_SIZE
    sub x10, x10, #1
    b 1b
8:  mov x0, #0
    mov x1, #0
    ret

// ---------------------------------------------------------------------------
//  Output capture — ob_start() / ob_get_clean() over the response body, for
//  @section and @push blocks (_cap_stack: name ptr, name len, start offset)
// ---------------------------------------------------------------------------
// (ptr, len) _capture_from(start) — cut what was written since offset start
// into an arena string
FN _capture_from
    ENTER
    mov x19, x0
    LDG x20, _res_len
    cmp x20, x19
    b.lo 8f
    LA x9, _res_body
    add x0, x9, x19
    sub x1, x20, x19
    bl _arena_dup
    STG x19, _res_len, x9
    LEAVE
8:  mov x0, #0
    mov x1, #0
    LEAVE

// void _cap_begin(name_ptr, name_len) — start capturing a block
FN _cap_begin
    LDG x9, _cap_top
    cmp x9, #MAX_CAP
    b.hs 9f
    LA x10, _cap_stack
    mov x11, #24
    madd x10, x9, x11, x10
    stp x0, x1, [x10]
    LDG x11, _res_len
    str x11, [x10, #16]
    add x9, x9, #1
    STG x9, _cap_top, x11
9:  ret

// (name_ptr, name_len, content_ptr, content_len) _cap_end() — finish the
// innermost capture; name_ptr = 0 when none is open
FN _cap_end
    ENTER
    LDG x9, _cap_top
    cbz x9, 8f
    sub x9, x9, #1
    STG x9, _cap_top, x10
    LA x10, _cap_stack
    mov x11, #24
    madd x10, x9, x11, x10
    ldp x19, x20, [x10]
    ldr x0, [x10, #16]
    bl _capture_from
    mov x2, x0
    mov x3, x1
    mov x0, x19
    mov x1, x20
    LEAVE
8:  mov x0, #0
    mov x1, #0
    mov x2, #0
    mov x3, #0
    LEAVE

// (ptr, len) _str_replace_all(hay, hay_len, needle, needle_len, rep, rep_len)
// — str_replace() into the arena; the input itself when nothing matches
FN _str_replace_all
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    mov x24, x5
    cbz x22, 9f
    mov x25, #0                     // matches
    mov x26, #0                     // offset
1:  add x0, x19, x26
    sub x1, x20, x26
    mov x2, x21
    mov x3, x22
    bl _mem_find
    tbnz x0, #63, 2f
    add x25, x25, #1
    add x26, x26, x0
    add x26, x26, x22
    b 1b
2:  cbz x25, 9f
    sub x9, x24, x22
    madd x27, x25, x9, x20          // result length
    add x0, x27, #1
    bl _arena_alloc
    cbz x0, 9f
    mov x28, x0
    mov x25, x0                     // write cursor
    mov x26, #0
3:  add x0, x19, x26
    sub x1, x20, x26
    mov x2, x21
    mov x3, x22
    bl _mem_find
    tbnz x0, #63, 4f
    mov x2, x0
    add x1, x19, x26
    add x26, x26, x0
    add x26, x26, x22
    mov x0, x25
    bl _mem_copy
    mov x1, x23
    mov x2, x24
    bl _mem_copy
    mov x25, x0
    b 3b
4:  mov x0, x25
    add x1, x19, x26
    sub x2, x20, x26
    bl _mem_copy
    mov x0, x28
    mov x1, x27
    LEAVE
9:  mov x0, x19
    mov x1, x20
    LEAVE

// ---------------------------------------------------------------------------
//  Sections — Factory::$sections: name => rendered content. The child view
//  renders first, so its sections exist when the layout's @section/@show
//  runs; @parent leaves a placeholder that the parent's content replaces.
// ---------------------------------------------------------------------------
// slot* _section_slot(name_ptr, name_len, create) — 0 when absent
FN _section_slot
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    LDG x22, _sections_arr
    cbnz x22, 1f
    cbz x21, 8f
    mov x0, #8
    bl _arr_new
    cbz x0, 8f
    mov x22, x0
    STG x22, _sections_arr, x9
1:  mov x0, x22
    mov x1, #V_STR
    mov x2, x19
    mov x3, x20
    cbz x21, 2f
    bl _arr_slot
    LEAVE
2:  bl _arr_find
    LEAVE
8:  mov x0, #0
    LEAVE

// (ptr, len) _parent_placeholder(name_ptr, name_len) —
// "##parent-placeholder-<name>##" (Blade uses sha1(name))
FN _parent_placeholder
    ENTER
    mov x19, x0
    mov x20, x1
    add x0, x1, #24
    bl _arena_alloc
    cbz x0, 8f
    mov x21, x0
    LSTR x1, "##parent-placeholder-"
    bl _buf_cstr
    mov x1, x19
    mov x2, x20
    bl _mem_copy
    mov w9, #35
    strb w9, [x0], #1
    strb w9, [x0], #1
    sub x1, x0, x21
    mov x0, x21
    LEAVE
8:  mov x0, #0
    mov x1, #0
    LEAVE

// void _section_extend(name_ptr, name_len, content_ptr, content_len) —
// extendSection(): a section defined before keeps its content, with our
// content standing in for its @parent
FN _section_extend
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x2, #1
    bl _section_slot
    cbz x0, 9f
    mov x23, x0
    ldr x9, [x23]
    cmp x9, #V_STR
    b.ne 5f
    mov x0, x19
    mov x1, x20
    bl _parent_placeholder
    mov x2, x0
    mov x3, x1
    ldr x0, [x23, #8]
    ldr x1, [x23, #16]
    mov x4, x21
    mov x5, x22
    bl _str_replace_all
    mov x21, x0
    mov x22, x1
5:  mov x9, #V_STR
    str x9, [x23]
    stp x21, x22, [x23, #8]
9:  LEAVE

// void _section_set(name_ptr, name_len, content_ptr, content_len, append) —
// @overwrite (replace) / @append (concatenate)
FN _section_set
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x24, x4
    mov x2, #1
    bl _section_slot
    cbz x0, 9f
    mov x23, x0
    cbz x24, 5f
    ldr x9, [x23]
    cmp x9, #V_STR
    b.ne 5f
    ldr x0, [x23]
    ldr x1, [x23, #8]
    ldr x2, [x23, #16]
    mov x3, #V_STR
    mov x4, x21
    mov x5, x22
    bl _val_concat
    mov x21, x1
    mov x22, x2
5:  mov x9, #V_STR
    str x9, [x23]
    stp x21, x22, [x23, #8]
9:  LEAVE

// (ptr, len, found) _section_yield(name_ptr, name_len) — yieldContent():
// the content without its @parent placeholder ("@@parent" reads "@parent")
FN _section_yield
    ENTER
    mov x19, x0
    mov x20, x1
    mov x2, #0
    bl _section_slot
    cbz x0, 8f
    ldr x9, [x0]
    cmp x9, #V_STR
    b.ne 8f
    ldr x21, [x0, #8]
    ldr x22, [x0, #16]
    mov x0, x21
    mov x1, x22
    LSTR x2, "@@parent"
    mov x3, #8
    LSTR x4, "--parent--holder--"
    mov x5, #18
    bl _str_replace_all
    mov x21, x0
    mov x22, x1
    mov x0, x19
    mov x1, x20
    bl _parent_placeholder
    mov x2, x0
    mov x3, x1
    mov x0, x21
    mov x1, x22
    mov x4, #0
    mov x5, #0
    bl _str_replace_all
    LSTR x2, "--parent--holder--"
    mov x3, #18
    LSTR x4, "@parent"
    mov x5, #7
    bl _str_replace_all
    mov x2, #1
    LEAVE
8:  mov x0, #0
    mov x1, #0
    mov x2, #0
    LEAVE

// ---------------------------------------------------------------------------
//  Stacks — Factory::$pushes / $prepends: stack name => ARR(render count =>
//  content). @stack prints the prepends (newest render first), then pushes.
// ---------------------------------------------------------------------------
// void _stack_extend(name_ptr, name_len, content_ptr, content_len, prepend)
FN _stack_extend
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    LA x24, _pushes_arr
    cbz x23, 1f
    LA x24, _prepends_arr
1:  ldr x0, [x24]
    cbnz x0, 2f
    mov x0, #4
    bl _arr_new
    cbz x0, 9f
    str x0, [x24]
2:  mov x1, #V_STR
    mov x2, x19
    mov x3, x20
    bl _arr_slot
    cbz x0, 9f
    mov x25, x0
    ldr x9, [x25]
    cmp x9, #V_ARRAY
    b.eq 3f
    mov x0, #4
    bl _arr_new
    cbz x0, 9f
    mov x9, #V_ARRAY
    stp x9, x0, [x25]
    str xzr, [x25, #16]
3:  ldr x0, [x25, #8]
    mov x1, #V_INT
    LDG x2, _render_count
    mov x3, #0
    bl _arr_slot
    cbz x0, 9f
    mov x25, x0
    ldr x9, [x25]
    cmp x9, #V_STR
    b.ne 6f
    cbz x23, 4f
    mov x0, #V_STR                  // prepend: new . old
    mov x1, x21
    mov x2, x22
    ldr x3, [x25]
    ldr x4, [x25, #8]
    ldr x5, [x25, #16]
    b 5f
4:  ldr x0, [x25]                   // push: old . new
    ldr x1, [x25, #8]
    ldr x2, [x25, #16]
    mov x3, #V_STR
    mov x4, x21
    mov x5, x22
5:  bl _val_concat
    mov x21, x1
    mov x22, x2
6:  mov x9, #V_STR
    str x9, [x25]
    stp x21, x22, [x25, #8]
9:  LEAVE

// bool _stack_yield(name_ptr, name_len) — yieldPushContent(): echo the
// stack; false when nothing was ever pushed or prepended to it
FN _stack_yield
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, #0
    LDG x0, _prepends_arr
    cbz x0, 3f
    mov x1, #V_STR
    mov x2, x19
    mov x3, x20
    bl _arr_find
    cbz x0, 3f
    ldr x9, [x0]
    cmp x9, #V_ARRAY
    b.ne 3f
    mov x21, #1
    ldr x22, [x0, #8]
    ldr x23, [x22, #ARR_COUNT]
1:  cbz x23, 3f                     // array_reverse()
    sub x23, x23, #1
    ldr x9, [x22, #ARR_ENTRIES]
    mov x10, #ENT_SIZE
    madd x9, x23, x10, x9
    ldr x0, [x9, #ENT_VAL + SLOT_A]
    ldr x1, [x9, #ENT_VAL + SLOT_B]
    bl _echo
    b 1b
3:  LDG x0, _pushes_arr
    cbz x0, 6f
    mov x1, #V_STR
    mov x2, x19
    mov x3, x20
    bl _arr_find
    cbz x0, 6f
    ldr x9, [x0]
    cmp x9, #V_ARRAY
    b.ne 6f
    mov x21, #1
    ldr x22, [x0, #8]
    mov x23, #0
4:  ldr x9, [x22, #ARR_COUNT]
    cmp x23, x9
    b.hs 6f
    ldr x9, [x22, #ARR_ENTRIES]
    mov x10, #ENT_SIZE
    madd x9, x23, x10, x9
    ldr x0, [x9, #ENT_VAL + SLOT_A]
    ldr x1, [x9, #ENT_VAL + SLOT_B]
    bl _echo
    add x23, x23, #1
    b 4b
6:  mov x0, x21
    LEAVE

// ---------------------------------------------------------------------------
//  @once / @pushOnce keys — Blade gives each compiled occurrence a UUID; we
//  key on (view file hash, offset), or on an explicit id
// ---------------------------------------------------------------------------
// bool _once_mark(k1, k2) — true the first time the key is seen
FN _once_mark
    LA x9, _once_keys
    LDG x10, _once_count
    mov x11, #0
1:  cmp x11, x10
    b.hs 4f
    ldp x12, x13, [x9]
    cmp x12, x0
    b.ne 2f
    cmp x13, x1
    b.eq 5f
2:  add x9, x9, #16
    add x11, x11, #1
    b 1b
4:  cmp x10, #MAX_ONCE
    b.hs 41f
    stp x0, x1, [x9]
    add x10, x10, #1
    STG x10, _once_count, x12
41: mov x0, #1
    ret
5:  mov x0, #0
    ret

// bool _once_first_at(at) — for the directive occurrence at `at`
FN _once_first_at
    ENTER
    mov x19, x0
    bl _view_file_of
    sub x1, x19, x1
    bl _once_mark
    LEAVE

// bool _once_first_id(ptr, len) — for an explicit id
FN _once_first_id
    ENTER
    bl _fnv
    mov x1, #-1
    bl _once_mark
    LEAVE

// hash _fnv(ptr, len) — FNV-1a 64
FN _fnv
    mov x9, #0x2325
    movk x9, #0x8422, lsl #16
    movk x9, #0x9ce4, lsl #32
    movk x9, #0xcbf2, lsl #48
    mov x10, #0x01b3
    movk x10, #0x100, lsl #32
1:  cbz x1, 2f
    ldrb w11, [x0], #1
    eor x9, x9, x11
    mul x9, x9, x10
    sub x1, x1, #1
    b 1b
2:  mov x0, x9
    ret

// ---------------------------------------------------------------------------
//  view('name') — View::render(): render the file; a view that used
//  @extends then renders its layout at the end (Blade's compiled footer)
// ---------------------------------------------------------------------------
FN _view
    ENTER
    mov x19, x0
    STG xzr, _sections_arr, x9      // Factory::flushState()
    STG xzr, _pushes_arr, x9
    STG xzr, _prepends_arr, x9
    STG xzr, _cap_top, x9
    STG xzr, _once_count, x9
    STG xzr, _render_count, x9
    STG xzr, _comp_top, x9
    STG xzr, _comp_cur_top, x9
    LA x9, _pending_ext
    stp xzr, xzr, [x9]
    bl _str_len
    mov x20, x0
    mov x0, x19
    mov x1, x20
    bl _view_load
    cbz x0, 8f
    bl _render_file
    LEAVE
8:  mov x0, x19
    mov x1, x20
    bl _view_not_found
    LEAVE

// void _view_not_found(name_ptr, name_len) — 500 "View [name] not found."
FN _view_not_found
    ENTER
    mov x19, x0
    mov x20, x1
    mov x0, #500
    bl _response_status
    LSTR x0, "View ["
    bl _echo_cstr
    mov x0, x19
    mov x1, x20
    bl _echo_e
    LSTR x0, "] not found."
    bl _echo_cstr
    LEAVE

// void _render_file(ptr, len) — one view's contents: render, then the
// @extends layout (in a frame of its own, seeing our variables), then
// ltrim() the whole output as PhpEngine does
FN _render_file
    ENTER
    mov x19, x0
    mov x20, x1
    LDG x21, _res_len
    LA x9, _pending_ext
    ldp x22, x23, [x9]
    stp xzr, xzr, [x9]
    LA x9, _render_count
    ldr x10, [x9]
    cmp x10, #64                    // runaway @extends / @include recursion
    b.hs 9f
    add x10, x10, #1
    str x10, [x9]
    mov x0, x19
    mov x1, x20
    bl _render
    LA x9, _pending_ext
    ldp x24, x25, [x9]
    stp x22, x23, [x9]
    cbz x24, 5f
    LDG x9, _last_tag_end           // the footer is "\n<?php ... ?>"; the
    add x10, x19, x20               // "\n" vanishes when the view ends in "?>"
    cmp x9, x10
    b.eq 1f
    LSTR x0, "\n"
    mov x1, #1
    bl _echo
1:  mov x0, x24
    mov x1, x25
    bl _blade_eval
    cmn x0, #1
    b.eq 5f
    bl _val_to_str
    mov x26, x0
    mov x27, x1
    bl _view_load
    cbz x0, 4f
    mov x24, x0
    mov x25, x1
    bl _view_frame_push
    mov x28, x0
    mov x0, x24
    mov x1, x25
    bl _render_file
    mov x0, x28
    bl _view_frame_pop
    b 5f
4:  mov x0, x26
    mov x1, x27
    bl _view_not_found
5:  LA x9, _render_count
    ldr x10, [x9]
    sub x10, x10, #1
    str x10, [x9]
    mov x0, x21
    bl _response_ltrim_from
    LEAVE
9:  LA x9, _pending_ext
    stp x22, x23, [x9]
    LEAVE

// ---------------------------------------------------------------------------
//  Expressions — the bridge to Expression.arm64.s, with error reporting
// ---------------------------------------------------------------------------
// (t, a, b) _blade_eval(ptr, len) — V_UNDEF when the expression failed
FN _blade_eval
    ENTER
    mov x19, x0
    mov x20, x1
    STG xzr, _val_error, x9
    bl _expr_eval
    LDG x9, _val_error
    cbz x9, 9f
    mov x0, x19
    mov x1, x20
    bl _blade_report
    mov x0, #V_UNDEF
    mov x1, #0
    mov x2, #0
9:  LEAVE

// void _blade_exec(ptr, len) — @php block statements
FN _blade_exec
    ENTER
    mov x19, x0
    mov x20, x1
    STG xzr, _val_error, x9
    bl _expr_exec
    LDG x9, _val_error
    cbz x9, 9f
    mov x0, x19
    mov x1, x20
    bl _blade_report
9:  LEAVE

// void _blade_assign(lv_ptr, lv_len, t, a, b) — @foreach targets
FN _blade_assign
    ENTER
    mov x19, x0
    mov x20, x1
    STG xzr, _val_error, x9
    bl _expr_assign
    LDG x9, _val_error
    cbz x9, 9f
    mov x0, x19
    mov x1, x20
    bl _blade_report
9:  LEAVE

// void _blade_report(expr_ptr, expr_len) — "Blade: <error> in: <expr>" on stderr
FN _blade_report
    ENTER
    mov x19, x0
    mov x20, x1
    mov x0, #2
    LSTR x1, "Blade: "
    mov x2, #7
    bl _write_all
    LDG x21, _val_error
    mov x0, x21
    bl _str_len
    mov x2, x0
    mov x1, x21
    mov x0, #2
    bl _write_all
    mov x0, #2
    LSTR x1, " in: "
    mov x2, #5
    bl _write_all
    mov x0, #2
    mov x1, x19
    mov x2, x20
    bl _write_all
    mov x0, #2
    LSTR x1, "\n"
    mov x2, #1
    bl _write_all
    LEAVE

// index _find_top_level(ptr, len, needle_cstr) — first match outside quotes
// and outside (), [], {}; -1 if none
FN _find_top_level
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, #0                     // offset
    mov x23, #0                     // nesting depth
    mov x24, #0                     // open quote char, or 0
1:  cmp x22, x20
    b.hs 9f
    ldrb w9, [x19, x22]
    cbz x24, 3f
    cmp w9, #92                     // backslash inside a string
    b.ne 2f
    add x22, x22, #2
    b 1b
2:  cmp x9, x24
    b.ne 8f
    mov x24, #0
    b 8f
3:  cmp w9, #39
    b.eq 4f
    cmp w9, #34
    b.ne 5f
4:  mov x24, x9
    b 8f
5:  cmp w9, #40
    b.eq 6f
    cmp w9, #91
    b.eq 6f
    cmp w9, #123
    b.eq 6f
    cmp w9, #41
    b.eq 7f
    cmp w9, #93
    b.eq 7f
    cmp w9, #125
    b.eq 7f
    cbnz x23, 8f
    add x0, x19, x22
    sub x1, x20, x22
    mov x2, x21
    bl _slice_starts_cstr
    cbz x0, 8f
    mov x0, x22
    LEAVE
6:  add x23, x23, #1
    b 8f
7:  cbz x23, 8f
    sub x23, x23, #1
8:  add x22, x22, #1
    b 1b
9:  mov x0, #-1
    LEAVE

// index _find_close_paren(start, end) — the ')' closing an already-open '(',
// skipping quoted strings (with backslash escapes); -1 if none
FN _find_close_paren
    mov x2, x0
    mov x3, #1                      // depth
    mov w5, #0                      // open quote char, or 0
1:  cmp x2, x1
    b.hs 9f
    ldrb w4, [x2]
    cbz w5, 2f
    cmp w4, #92
    b.ne 11f
    add x2, x2, #2
    b 1b
11: cmp w4, w5
    b.ne 4f
    mov w5, #0
    b 4f
2:  cmp w4, #39
    b.eq 12f
    cmp w4, #34
    b.ne 13f
12: mov w5, w4
    b 4f
13: cmp w4, #40
    b.ne 3f
    add x3, x3, #1
    b 4f
3:  cmp w4, #41
    b.ne 4f
    subs x3, x3, #1
    b.eq 8f
4:  add x2, x2, #1
    b 1b
8:  sub x0, x2, x0
    ret
9:  mov x0, #-1
    ret

// ---------------------------------------------------------------------------
//  Directive parsing
// ---------------------------------------------------------------------------
// bool _is_word(c) — [A-Za-z0-9_] (PCRE \w); clobbers x1
FN _is_word
    sub w1, w0, #48
    cmp w1, #9
    b.ls 1f
    cmp w0, #95
    b.eq 1f
    orr w1, w0, #0x20
    sub w1, w1, #97
    cmp w1, #25
    b.ls 1f
    mov x0, #0
    ret
1:  mov x0, #1
    ret

// bool _cstr_eq_ci(cstr, ptr, len) — slice equals the lower-case cstr,
// ignoring the slice's case
FN _cstr_eq_ci
    mov x3, #0
1:  ldrb w4, [x0, x3]
    cmp x3, x2
    b.eq 3f
    cbz w4, 8f
    ldrb w5, [x1, x3]
    sub w6, w5, #65
    cmp w6, #25
    b.hi 2f
    orr w5, w5, #0x20
2:  cmp w4, w5
    b.ne 8f
    add x3, x3, #1
    b 1b
3:  cbnz w4, 8f
    mov x0, #1
    ret
8:  mov x0, #0
    ret

// entry _dir_parse(at, end) — the directive starting at '@', or 0 if this is
// not one. Blade's rule: '@' not preceded by a word character, then the
// longest \w+ name, then optionally [ \t]* and a balanced (...). Fills _dir_tok.
FN _dir_parse
    ENTER
    mov x19, x0
    mov x20, x1
    add x21, x19, #1                // name start
    mov x22, x21
1:  cmp x22, x20
    b.hs 2f
    ldrb w0, [x22]
    bl _is_word
    cbz x0, 2f
    add x22, x22, #1
    b 1b
2:  sub x22, x22, x21               // name length
    cbz x22, 8f
    ldurb w0, [x19, #-1]            // \B@ — "a@b" is not a directive
    bl _is_word
    cbz x0, 3f
    mov x0, x19                     // ... unless '@' starts the file
    bl _view_file_of
    cmp x1, x19
    b.ne 8f
3:  LA x23, _blade_directives
4:  ldr x0, [x23, #DIR_NAME]
    cbz x0, 8f
    mov x1, x21
    mov x2, x22
    bl _cstr_eq_ci
    cbnz x0, 5f
    add x23, x23, #DIR_SIZE
    b 4b
5:  add x24, x21, x22               // name end
    mov x25, x24
6:  cmp x25, x20                    // [ \t]* then '(' => arguments
    b.hs 7f
    ldrb w9, [x25]
    cmp w9, #32
    b.eq 61f
    cmp w9, #9
    b.ne 62f
61: add x25, x25, #1
    b 6b
62: cmp w9, #40
    b.ne 7f
    add x0, x25, #1
    mov x1, x20
    bl _find_close_paren
    tbnz x0, #63, 7f
    add x26, x25, #1                // args
    mov x27, x0                     // args length
    add x28, x26, x27
    add x28, x28, #1                // after ')'
    b 70f
7:  mov x26, #0                     // no (...): the whitespace stays text
    mov x27, #0
    mov x28, x24
70: ldr x9, [x23, #DIR_FLAGS]
    and x24, x9, #7
    ubfx x25, x9, #DF_ALT_SHIFT, #3
    tst x9, #DF_IF_ARGS
    b.eq 71f
    cbnz x26, 71f
    mov x24, x25
71: tst x9, #DF_IF_NOARGS
    b.eq 72f
    cbz x26, 72f
    mov x24, x25
72: tst x9, #DF_IF_COMMA
    b.eq 73f
    cbz x26, 73f
    mov x0, x26
    mov x1, x27
    LSTR x2, ","
    bl _find_top_level
    tbnz x0, #63, 73f
    mov x24, x25
73: LA x9, _dir_tok
    str x23, [x9, #DT_ENTRY]
    str x21, [x9, #DT_NAME]
    str x22, [x9, #DT_NLEN]
    str x26, [x9, #DT_ARGS]
    str x27, [x9, #DT_ALEN]
    str x28, [x9, #DT_AFTER]
    str x24, [x9, #DT_KIND]
    mov x0, x23
    LEAVE
8:  mov x0, #0
    LEAVE

// at _dir_find_end(ptr, end) — the next MID or CLOSE directive at nesting
// depth 0 (nested blocks, comments and raw blocks are stepped over), or 0.
// _dir_tok describes it.
FN _dir_find_end
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, #0                     // depth
1:  cmp x19, x20
    b.hs 9f
    ldrb w9, [x19]
    cmp w9, #123
    b.eq 20f
    cmp w9, #64
    b.eq 30f
21: add x19, x19, #1
    b 1b
20: mov x0, x19                     // {{-- comment --}}
    sub x1, x20, x19
    LSTR x2, "{{--"
    bl _slice_starts_cstr
    cbz x0, 21b
    add x0, x19, #4
    sub x1, x20, x0
    LSTR x2, "--}}"
    bl _mem_find_cstr
    tbnz x0, #63, 9f
    add x19, x19, x0
    add x19, x19, #8
    b 1b
30: add x9, x19, #1
    cmp x9, x20
    b.hs 9f
    ldrb w9, [x19, #1]              // "@@name" is text
    cmp w9, #64
    b.ne 31f
    add x19, x19, #2
    b 1b
31: mov x0, x19
    mov x1, x20
    bl _dir_parse
    cbz x0, 21b
    LA x9, _dir_tok
    ldr x10, [x9, #DT_KIND]
    ldr x22, [x9, #DT_AFTER]
    cmp x10, #DK_OPEN
    b.ne 32f
    add x21, x21, #1
    b 39f
32: cmp x10, #DK_CLOSE
    b.ne 33f
    cbz x21, 8f
    sub x21, x21, #1
    b 39f
33: cmp x10, #DK_MID
    b.ne 34f
    cbz x21, 8f
    b 39f
34: cmp x10, #DK_RAW
    b.ne 39f
    ldr x11, [x9, #DT_ENTRY]
    ldr x23, [x11, #DIR_RAWEND]
    mov x0, x22
    sub x1, x20, x22
    mov x2, x23
    bl _mem_find_cstr
    tbnz x0, #63, 9f
    add x22, x22, x0
    mov x0, x23
    bl _str_len
    add x22, x22, x0
39: mov x19, x22
    b 1b
8:  mov x0, x19
    LEAVE
9:  mov x0, #0
    LEAVE

// at _dir_skip_block(ptr, end) — the CLOSE directive ending the block whose
// body starts at ptr (depth-0 MIDs are passed over), or 0. _dir_tok describes it.
FN _dir_skip_block
    ENTER
    mov x19, x0
    mov x20, x1
1:  mov x0, x19
    mov x1, x20
    bl _dir_find_end
    cbz x0, 9f
    LA x9, _dir_tok
    ldr x10, [x9, #DT_KIND]
    cmp x10, #DK_CLOSE
    b.eq 9f
    ldr x19, [x9, #DT_AFTER]
    b 1b
9:  LEAVE

// cursor _tok_next(end) — after the parsed directive, and the one newline
// PHP's "?>" swallows
FN _tok_next
    mov x1, x0
    LA x9, _dir_tok
    ldr x0, [x9, #DT_AFTER]
    b _skip_nl

// ---------------------------------------------------------------------------
//  The control stack — running loops and @switch blocks. Each _render owns
//  the entries from _ctl_base up, so @break can't escape an @include.
// ---------------------------------------------------------------------------
// entry _ctl_push() — a zeroed entry, or 0 when full
FN _ctl_push
    LDG x9, _ctl_top
    cmp x9, #MAX_CTL
    b.hs 8f
    LA x10, _ctl_stack
    mov x11, #CT_SIZE
    madd x0, x9, x11, x10
    add x9, x9, #1
    STG x9, _ctl_top, x11
    mov x11, #0
1:  str xzr, [x0, x11]
    add x11, x11, #8
    cmp x11, #CT_SIZE
    b.lo 1b
    ret
8:  mov x0, #0
    ret

// entry _ctl_peek() — the innermost entry of this render, or 0
FN _ctl_peek
    LDG x9, _ctl_top
    LDG x10, _ctl_base
    cmp x9, x10
    b.ls 8f
    sub x9, x9, #1
    LA x10, _ctl_stack
    mov x11, #CT_SIZE
    madd x0, x9, x11, x10
    ret
8:  mov x0, #0
    ret

// cursor _ctl_pop_exit() — leave the innermost construct: pop it (a foreach
// also pops its $loop) and return its CT_AFTER
FN _ctl_pop_exit
    ENTER
    bl _ctl_peek
    cbz x0, 8f
    mov x19, x0
    LDG x9, _ctl_top
    sub x9, x9, #1
    STG x9, _ctl_top, x10
    ldr x9, [x19, #CT_KIND]
    cmp x9, #CT_FOREACH
    b.ne 5f
    ldr x20, [x19, #CT_LOOP]        // popLoop(); $loop = parent or null
    cbz x20, 5f
    ldr x9, [x20, #LOOP_PARENT]
    STG x9, _current_loop, x10
    LSTR x0, "loop"
    mov x1, #4
    bl _var_slot
    ldr x9, [x20, #LOOP_PARENT]
    cbz x9, 4f
    mov x10, #V_OBJECT
    mov x11, #OBJ_LOOP
    stp x10, x11, [x0]
    str x9, [x0, #16]
    b 5f
4:  stp xzr, xzr, [x0]
    str xzr, [x0, #16]
5:  ldr x0, [x19, #CT_AFTER]
    LEAVE
8:  mov x0, #0
    LEAVE

// cursor _ctl_advance(entry) — end of one pass through a loop body (the
// closing directive, or @continue): start the next pass, or leave the loop.
// The entry must be the innermost one.
FN _ctl_advance
    ENTER
    mov x19, x0
    ldr x9, [x19, #CT_INDEX]
    add x9, x9, #1
    str x9, [x19, #CT_INDEX]
    mov x10, #(MAX_ITER & 0xffff)
    movk x10, #(MAX_ITER >> 16), lsl #16
    cmp x9, x10
    b.hs 8f
    ldr x9, [x19, #CT_KIND]
    cmp x9, #CT_FOREACH
    b.ne 2f
    mov x0, x19
    bl _foreach_step
    b 7f
2:  cmp x9, #CT_FOR
    b.ne 3f
    ldp x0, x1, [x19, #CT_P2]       // for: the step expressions
    bl _eval_list
3:  ldp x0, x1, [x19, #CT_P1]       // for/while: the condition
    bl _eval_list
    bl _val_truthy
7:  cbz x0, 8f
    ldr x0, [x19, #CT_BODY]
    LEAVE
8:  bl _ctl_pop_exit
    LEAVE

// bool _foreach_step(entry) — bind the targets and $loop for iteration
// CT_INDEX; false when the collection is exhausted
FN _foreach_step
    ENTER
    mov x19, x0
    ldr x28, [x19, #CT_INDEX]
    ldr x9, [x19, #CT_COLL]
    cmp x9, #V_ARRAY
    b.eq 1f
    cmp x9, #V_TABLE
    b.eq 3f
    b 8f
1:  ldr x10, [x19, #CT_COLL + 8]    // array entry
    ldr x11, [x10, #ARR_COUNT]
    cmp x28, x11
    b.hs 8f
    ldr x12, [x10, #ARR_ENTRIES]
    mov x13, #ENT_SIZE
    madd x25, x28, x13, x12
    ldp x0, x1, [x19, #CT_P1]
    cbz x0, 2f
    ldr x2, [x25, #ENT_KEY + SLOT_T]
    ldr x3, [x25, #ENT_KEY + SLOT_A]
    ldr x4, [x25, #ENT_KEY + SLOT_B]
    bl _blade_assign
2:  ldp x0, x1, [x19, #CT_P2]
    ldr x2, [x25, #ENT_VAL + SLOT_T]
    ldr x3, [x25, #ENT_VAL + SLOT_A]
    ldr x4, [x25, #ENT_VAL + SLOT_B]
    bl _blade_assign
    b 5f
3:  ldr x10, [x19, #CT_COLL + 8]    // table row
    ldr x11, [x10, #COLL_COUNT]
    cmp x28, x11
    b.hs 8f
    ldp x0, x1, [x19, #CT_P1]
    cbz x0, 4f
    mov x2, #V_INT
    mov x3, x28
    mov x4, #0
    bl _blade_assign
4:  ldr x10, [x19, #CT_COLL + 8]
    ldr x11, [x10, #COLL_NFIELDS]
    ldr x12, [x10, #COLL_ROWS]
    mul x13, x28, x11
    add x4, x12, x13, lsl #3
    mov x3, x10
    mov x2, #V_ROW
    ldp x0, x1, [x19, #CT_P2]
    bl _blade_assign
5:  ldr x27, [x19, #CT_LOOP]        // $loop = $__env->getLastLoop()
    str x28, [x27, #LOOP_INDEX]
    LSTR x0, "loop"
    mov x1, #4
    bl _var_slot
    mov x9, #V_OBJECT
    mov x10, #OBJ_LOOP
    stp x9, x10, [x0]
    str x27, [x0, #16]
    mov x0, #1
    LEAVE
8:  mov x0, #0
    LEAVE

// (t, a, b) _eval_list(ptr, len) — PHP's comma list in a for(;;) clause:
// evaluate each expression, return the last value; true when empty
FN _eval_list
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, #V_BOOL
    mov x22, #1
    mov x23, #0
1:  mov x0, x19
    mov x1, x20
    bl _trim
    cbz x1, 9f
    mov x0, x19
    mov x1, x20
    LSTR x2, ","
    bl _find_top_level
    mov x24, x0
    tbz x24, #63, 2f
    mov x24, x20
2:  mov x0, x19
    mov x1, x24
    bl _blade_eval
    mov x21, x0
    mov x22, x1
    mov x23, x2
    cmp x24, x20
    b.hs 9f
    add x24, x24, #1
    add x19, x19, x24
    sub x20, x20, x24
    b 1b
9:  mov x0, x21
    mov x1, x22
    mov x2, x23
    LEAVE

// ---------------------------------------------------------------------------
//  The renderer
// ---------------------------------------------------------------------------
// void _render(ptr, len)
FN _render
    ENTER
    LDG x28, _ctl_base              // this render's control-stack frame
    LDG x9, _ctl_top
    STG x9, _ctl_base, x10
    LA x9, _view_depth
    ldr x10, [x9]
    add x10, x10, #1
    str x10, [x9]
    cmp x10, #64
    b.hi Lr_done
    mov x19, x0
    add x20, x0, x1
Lr_loop:
    cmp x19, x20
    b.hs Lr_done
    mov x21, x19
1:  cmp x21, x20
    b.hs 2f
    ldrb w9, [x21]
    cmp w9, #123
    b.eq 2f
    cmp w9, #64
    b.eq 2f
    cmp w9, #60
    b.eq 2f
    add x21, x21, #1
    b 1b
2:  cmp x21, x19
    b.eq 3f
    mov x0, x19
    sub x1, x21, x19
    bl _echo
    mov x19, x21
    b Lr_loop
3:  ldrb w9, [x19]
    cmp w9, #64
    b.eq Lr_at
    cmp w9, #60
    b.eq Lr_tag
    AT "{{--", Lr_comment
    AT "{{", Lr_echo
    AT "{!!", Lr_raw
    b Lr_literal1

Lr_comment:
    add x0, x19, #4
    sub x1, x20, x0
    LSTR x2, "--}}"
    bl _mem_find_cstr
    tbnz x0, #63, Lr_done
    add x19, x19, #8
    add x19, x19, x0
    b Lr_loop

Lr_echo:
    add x21, x19, #2
    mov x0, x21
    sub x1, x20, x21
    LSTR x2, "}}"
    bl _mem_find_cstr
    tbnz x0, #63, Lr_literal1
    mov x22, x0
    mov x0, x21
    mov x1, x22
    bl _blade_eval
    cmn x0, #1                      // failed: output nothing
    b.eq 4f
    bl _echo_value_e                // e(): Htmlable values are not escaped
4:  add x19, x21, x22
    add x19, x19, #2
    STG x19, _last_tag_end, x9
    b Lr_loop

Lr_raw:
    add x21, x19, #3
    mov x0, x21
    sub x1, x20, x21
    LSTR x2, "!!}"
    bl _mem_find_cstr
    tbnz x0, #63, Lr_literal1
    mov x22, x0
    mov x0, x21
    mov x1, x22
    bl _blade_eval
    cmn x0, #1
    b.eq 4f
    bl _val_to_str
    bl _echo
4:  add x19, x21, x22
    add x19, x19, #3
    STG x19, _last_tag_end, x9
    b Lr_loop

Lr_tag:                             // <x-component> / <x-slot> (Components.arm64.s)
    mov x0, x19
    mov x1, x20
    bl _comp_tag
    cbz x0, Lr_literal1
    mov x19, x0
    b Lr_loop

Lr_literal1:
    mov x0, x19
    mov x1, #1
    bl _echo
    add x19, x19, #1
    b Lr_loop

Lr_at:
    AT "@@", Lr_atat
    AT "@{{", Lr_atbrace
    mov x0, x19
    mov x1, x20
    bl _dir_parse
    cbz x0, Lr_literal1
    ldr x23, [x0, #DIR_HANDLER]     // cursor handler(at, end)
    LA x9, _dir_tok
    ldr x22, [x9, #DT_AFTER]
    mov x0, x19
    mov x1, x20
    blr x23
    mov x19, x0
    LA x9, _dir_tok                 // the last tag handled: a closing
    ldr x10, [x9, #DT_AFTER]        // directive the handler jumped to, or ours
    cmp x10, x22
    b.ls 1f
    cmp x10, x19
    b.hi 1f
    mov x22, x10
1:  LA x9, _bd_extends              // (@extends compiles to nothing)
    cmp x23, x9
    b.eq Lr_loop
    STG x22, _last_tag_end, x9
    b Lr_loop

Lr_atat:
    add x0, x19, #1
    mov x1, #1
    bl _echo
    add x19, x19, #2
    b Lr_loop

Lr_atbrace:                         // @{{ => literal "{{"
    add x0, x19, #1
    mov x1, #2
    bl _echo
    add x19, x19, #3
    b Lr_loop

Lr_done:
1:  bl _ctl_peek                    // unwind constructs left open
    cbz x0, 2f
    bl _ctl_pop_exit
    b 1b
2:  STG x28, _ctl_base, x9
    LA x9, _view_depth
    ldr x10, [x9]
    sub x10, x10, #1
    str x10, [x9]
    LEAVE

// ---------------------------------------------------------------------------
//  Directive handlers: cursor handler(at, end), the directive in _dir_tok.
//  Statement directives compile to <?php ... ?>, so most end in _tok_next.
// ---------------------------------------------------------------------------
// @endif @endunless @endisset @endempty @endenv @endproduction @endforelse
// @endonce — nothing left to do
FN _bd_end
    mov x0, x1
    b _tok_next

// cursor _if_tail(cond, end) — the rest of an @if-like directive: run the
// body, or jump to the first @elseif that holds, the @else, or past the end
FN _if_tail
    ENTER
    mov x20, x1
    LA x9, _dir_tok
    ldr x19, [x9, #DT_AFTER]
    cbz x0, 1f
    mov x0, x19
    mov x1, x20
    bl _skip_nl
    LEAVE
1:  mov x0, x19
    mov x1, x20
    bl _dir_find_end
    cbz x0, 8f
    LA x9, _dir_tok
    ldr x19, [x9, #DT_AFTER]
    ldr x10, [x9, #DT_KIND]
    cmp x10, #DK_CLOSE
    b.eq 7f
    ldr x11, [x9, #DT_ENTRY]
    ldr x12, [x11, #DIR_HANDLER]
    LA x13, _bd_else_auth           // @elseauth / @elseguest (Auth/Guard)
    cmp x12, x13
    b.ne 2f
    bl _else_auth_cond
    cbz x0, 1b
    b 7f
2:  LA x13, _bd_else
    cmp x12, x13
    b.ne 1b
    ldr x10, [x9, #DT_NLEN]
    cmp x10, #4                     // "else"
    b.eq 7f
    ldr x0, [x9, #DT_ARGS]          // "elseif"
    ldr x1, [x9, #DT_ALEN]
    cbz x0, 1b
    bl _blade_eval
    bl _val_truthy
    cbz x0, 1b
7:  mov x0, x19
    mov x1, x20
    bl _skip_nl
    LEAVE
8:  mov x0, x20
    LEAVE

// @if(cond)
FN _bd_if
    ENTER
    mov x20, x1
    LA x9, _dir_tok
    ldr x0, [x9, #DT_ARGS]
    ldr x1, [x9, #DT_ALEN]
    bl _blade_eval
    bl _val_truthy
    mov x1, x20
    bl _if_tail
    LEAVE

// @unless(cond)
FN _bd_unless
    ENTER
    mov x20, x1
    LA x9, _dir_tok
    ldr x0, [x9, #DT_ARGS]
    ldr x1, [x9, #DT_ALEN]
    bl _blade_eval
    bl _val_truthy
    eor x0, x0, #1
    mov x1, x20
    bl _if_tail
    LEAVE

// @isset(...) / @empty(...) — the name and its (...) are already the PHP
// expression isset(...) / empty(...)
FN _bd_isset
    ENTER
    mov x20, x1
    LA x9, _dir_tok
    ldr x0, [x9, #DT_NAME]
    ldr x10, [x9, #DT_ARGS]
    ldr x11, [x9, #DT_ALEN]
    mov x12, x0
    mov x0, #0
    cbz x10, 1f
    mov x0, x12
    add x1, x10, x11
    add x1, x1, #1
    sub x1, x1, x0
    bl _blade_eval
    bl _val_truthy
1:  mov x1, x20
    bl _if_tail
    LEAVE

// @empty(x) is a conditional; a bare @empty ends a @forelse body
FN _bd_empty
    LA x9, _dir_tok
    ldr x10, [x9, #DT_ARGS]
    cbnz x10, _bd_isset_tramp
    b _bd_loop_end
_bd_isset_tramp:
    b _bd_isset

// @env('local') / @env(['local', 'staging']) / @env('a', 'b') —
// app()->environment(...): does APP_ENV equal any of them
FN _bd_env
    ENTER
    mov x20, x1
    bl _app_env
    mov x21, x0
    mov x22, x1
    LA x9, _dir_tok
    ldr x23, [x9, #DT_ARGS]
    ldr x24, [x9, #DT_ALEN]
    mov x25, #0                     // result
    cbz x23, 9f
1:  mov x0, x23
    mov x1, x24
    LSTR x2, ","
    bl _find_top_level
    mov x26, x0
    tbz x26, #63, 2f
    mov x26, x24
2:  mov x0, x23
    mov x1, x26
    bl _blade_eval
    cmp x0, #V_STR
    b.ne 4f
    mov x3, x21
    mov x4, x22
    bl _slice_eq
    orr x25, x25, x0
    b 6f
4:  cmp x0, #V_ARRAY
    b.ne 6f
    ldr x27, [x1, #ARR_ENTRIES]
    ldr x28, [x1, #ARR_COUNT]
5:  cbz x28, 6f
    ldr x9, [x27, #ENT_VAL + SLOT_T]
    cmp x9, #V_STR
    b.ne 51f
    ldr x1, [x27, #ENT_VAL + SLOT_A]
    ldr x2, [x27, #ENT_VAL + SLOT_B]
    mov x3, x21
    mov x4, x22
    bl _slice_eq
    orr x25, x25, x0
51: add x27, x27, #ENT_SIZE
    sub x28, x28, #1
    b 5b
6:  cmp x26, x24
    b.hs 9f
    add x26, x26, #1
    add x23, x23, x26
    sub x24, x24, x26
    b 1b
9:  mov x0, x25
    mov x1, x20
    bl _if_tail
    LEAVE

// @production — app()->environment('production')
FN _bd_production
    ENTER
    mov x20, x1
    bl _app_env
    mov x3, x0
    mov x4, x1
    LSTR x1, "production"
    mov x2, #10
    bl _slice_eq
    mov x1, x20
    bl _if_tail
    LEAVE

// (ptr, len) _app_env() — APP_ENV, "production" when unset
FN _app_env
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    LSTR x0, "APP_ENV"
    bl _env
    cbnz x0, 1f
    LSTR x0, "production"
    mov x1, #10
1:  ldp x29, x30, [sp], #16
    ret

// bool _slice_eq(_, p1, l1, p2, l2) — x0 ignored (so a V_STR value's
// (t, a, b) can be passed straight through)
FN _slice_eq
    cmp x2, x4
    b.ne 8f
    mov x0, x1
    mov x1, x3
    b _mem_eq
8:  mov x0, #0
    ret

// @elseif / @else reached from a branch that ran: skip to the block's end
FN _bd_else
    ENTER
    mov x20, x1
    LA x9, _dir_tok
    ldr x0, [x9, #DT_AFTER]
    mov x1, x20
    bl _dir_skip_block
    cbz x0, 8f
    mov x0, x20
    bl _tok_next
    LEAVE
8:  mov x0, x20
    LEAVE

// @switch(x) — compiled as "switch(x):" with the text up to the first @case
// inside the PHP tag, so that text never prints. Jumps to the matching @case
// (loose ==, in order), else @default, else past @endswitch.
FN _bd_switch
    ENTER
    sub sp, sp, #32
    mov x20, x1
    LA x9, _dir_tok
    ldr x0, [x9, #DT_ARGS]
    ldr x1, [x9, #DT_ALEN]
    ldr x19, [x9, #DT_AFTER]
    bl _blade_eval
    stp x0, x1, [sp]                // the subject
    str x2, [sp, #16]
    mov x21, #0                     // matching case: body start
    mov x22, #0                     // @default: body start
1:  mov x0, x19
    mov x1, x20
    bl _dir_find_end
    cbz x0, 8f
    mov x23, x0
    LA x9, _dir_tok
    ldr x19, [x9, #DT_AFTER]
    ldr x10, [x9, #DT_KIND]
    cmp x10, #DK_CLOSE
    b.eq 5f
    ldr x11, [x9, #DT_ENTRY]
    ldr x12, [x11, #DIR_HANDLER]
    LA x13, _bd_case
    cmp x12, x13
    b.ne 1b
    cbnz x21, 1b                    // matched already: just find the end
    ldr x10, [x9, #DT_NLEN]
    cmp x10, #7                     // "default"
    b.eq 3f
    ldr x0, [x9, #DT_ARGS]
    ldr x1, [x9, #DT_ALEN]
    cbz x0, 1b
    bl _blade_eval
    mov x3, x0
    mov x4, x1
    mov x5, x2
    ldp x0, x1, [sp]
    ldr x2, [sp, #16]
    bl _val_loose_eq
    cbz x0, 1b
    mov x0, x19
    mov x1, x20
    bl _skip_nl
    mov x21, x0
    b 1b
3:  cbnz x22, 1b
    mov x0, x19
    mov x1, x20
    bl _skip_nl
    mov x22, x0
    b 1b
5:  mov x0, x19                     // x23 = @endswitch
    mov x1, x20
    bl _skip_nl
    mov x24, x0
    cbnz x21, 6f
    mov x21, x22
    cbnz x21, 6f
    mov x0, x24
    b 9f
6:  bl _ctl_push
    cbz x0, 7f
    mov x9, #CT_SWITCH
    str x9, [x0, #CT_KIND]
    str x23, [x0, #CT_CLOSE]
    str x24, [x0, #CT_AFTER]
7:  mov x0, x21
9:  add sp, sp, #32
    LEAVE
8:  mov x0, x20
    b 9b

// @case / @default reached by falling through
FN _bd_case
    mov x0, x1
    b _tok_next

// @endswitch
FN _bd_endswitch
    ENTER
    mov x19, x0
    mov x20, x1
    bl _ctl_peek
    cbz x0, 1f
    ldr x9, [x0, #CT_KIND]
    cmp x9, #CT_SWITCH
    b.ne 1f
    ldr x9, [x0, #CT_CLOSE]
    cmp x9, x19
    b.ne 1f
    bl _ctl_pop_exit
1:  mov x0, x20
    bl _tok_next
    LEAVE

// @break / @break(cond) — leave the innermost loop or @switch
FN _bd_break
    ENTER
    mov x20, x1
    LA x9, _dir_tok
    ldr x0, [x9, #DT_ARGS]
    ldr x1, [x9, #DT_ALEN]
    cbz x0, 1f
    bl _blade_eval
    bl _val_truthy
    cbz x0, 7f
1:  bl _ctl_peek
    cbz x0, 7f
    bl _ctl_pop_exit
    LEAVE
7:  mov x0, x20
    bl _tok_next
    LEAVE

// @continue / @continue(cond) — next pass of the innermost loop (PHP treats
// a @switch as a loop here, so inside one it acts like @break)
FN _bd_continue
    ENTER
    mov x20, x1
    LA x9, _dir_tok
    ldr x0, [x9, #DT_ARGS]
    ldr x1, [x9, #DT_ALEN]
    cbz x0, 1f
    bl _blade_eval
    bl _val_truthy
    cbz x0, 7f
1:  bl _ctl_peek
    cbz x0, 7f
    ldr x9, [x0, #CT_KIND]
    cmp x9, #CT_SWITCH
    b.ne 2f
    bl _ctl_pop_exit
    LEAVE
2:  bl _ctl_advance
    LEAVE
7:  mov x0, x20
    bl _tok_next
    LEAVE

// @endforeach @endfor @endwhile, and a bare @empty in @forelse: if this is
// the innermost loop's closing directive, take the next pass
FN _bd_loop_end
    ENTER
    mov x19, x0
    mov x20, x1
    bl _ctl_peek
    cbz x0, 1f
    ldr x9, [x0, #CT_CLOSE]
    cmp x9, x19
    b.ne 1f
    bl _ctl_advance
    LEAVE
1:  mov x0, x20
    bl _tok_next
    LEAVE

// @foreach(EXPR as $v) / (EXPR as $k => $v)
FN _bd_foreach
    mov x2, #0
    b _foreach_begin

// @forelse(EXPR as ...) ... @empty ... @endforelse
FN _bd_forelse
    mov x2, #1
    b _foreach_begin

// cursor _foreach_begin(at, end, is_forelse)
FN _foreach_begin
    ENTER
    mov x20, x1
    mov x26, x2
    LA x9, _dir_tok
    ldr x21, [x9, #DT_ARGS]
    ldr x22, [x9, #DT_ALEN]
    ldr x0, [x9, #DT_AFTER]
    mov x1, x20
    bl _skip_nl
    mov x23, x0                     // body
    mov x25, #0                     // forelse: after the bare @empty
    mov x27, #0                     // the bare @empty
1:  mov x1, x20                     // find the end of the body
    bl _dir_find_end
    cbz x0, 8f
    mov x24, x0
    LA x9, _dir_tok
    ldr x10, [x9, #DT_KIND]
    cmp x10, #DK_CLOSE
    b.eq 3f
    cbz x26, 2f                     // a depth-0 MID: @forelse's @empty?
    cbnz x27, 2f
    ldr x11, [x9, #DT_ENTRY]
    ldr x12, [x11, #DIR_HANDLER]
    LA x13, _bd_empty
    cmp x12, x13
    b.ne 2f
    mov x27, x24
    mov x0, x20
    bl _tok_next
    mov x25, x0
    b 1b
2:  LA x9, _dir_tok
    ldr x0, [x9, #DT_AFTER]
    b 1b
3:  cbnz x27, 4f                    // CT_CLOSE: @empty if present, else the end
    mov x27, x24
4:  mov x0, x20
    bl _tok_next
    mov x28, x0                     // after the whole construct
    bl _ctl_push
    cbz x0, 8f
    mov x19, x0
    mov x9, #CT_FOREACH
    str x9, [x19, #CT_KIND]
    str x23, [x19, #CT_BODY]
    str x27, [x19, #CT_CLOSE]
    str x28, [x19, #CT_AFTER]
    str x25, [x19, #CT_EMPTY]
    mov x0, x21                     // "EXPR as TARGETS"
    mov x1, x22
    LSTR x2, " as "
    bl _find_top_level
    tbnz x0, #63, 6f
    mov x24, x0
    add x0, x21, x24
    add x0, x0, #4
    sub x1, x22, x24
    sub x1, x1, #4
    bl _trim
    mov x26, x0
    mov x27, x1
    LSTR x2, "=>"
    bl _find_top_level
    tbnz x0, #63, 41f
    mov x28, x0
    mov x0, x26
    mov x1, x28
    bl _trim
    stp x0, x1, [x19, #CT_P1]       // $key
    add x0, x26, x28
    add x0, x0, #2
    sub x1, x27, x28
    sub x1, x1, #2
    bl _trim
    stp x0, x1, [x19, #CT_P2]       // $value
    b 5f
41: stp x26, x27, [x19, #CT_P2]
5:  mov x0, x21                     // the collection
    mov x1, x24
    bl _blade_eval
    stp x0, x1, [x19, #CT_COLL]
    str x2, [x19, #CT_COLL + 16]
    mov x26, #-1                    // count, if countable
    cmp x0, #V_ARRAY
    b.eq 51f
    cmp x0, #V_TABLE
    b.ne 52f
51: bl _val_count
    mov x26, x0
52: mov x0, #LOOP_SIZE              // $__env->addLoop()
    bl _arena_alloc
    cbz x0, 6f
    mov x27, x0
    LDG x9, _current_loop
    str xzr, [x27, #LOOP_INDEX]
    str x26, [x27, #LOOP_COUNT]
    mov x10, #0
    cbz x9, 53f
    ldr x10, [x9, #LOOP_DEPTH]
53: add x10, x10, #1
    str x10, [x27, #LOOP_DEPTH]
    str x9, [x27, #LOOP_PARENT]
    STG x27, _current_loop, x9
    str x27, [x19, #CT_LOOP]
    ldr x9, [x19, #CT_COLL]         // iterate a snapshot: writes to the
    cmp x9, #V_ARRAY                // variable must copy, not mutate it
    b.ne 54f
    ldr x10, [x19, #CT_COLL + 8]
    str xzr, [x10, #ARR_OWNER]
54: mov x0, x19
    bl _foreach_step
    cbz x0, 6f
    ldr x0, [x19, #CT_BODY]
    LEAVE
6:  ldr x21, [x19, #CT_EMPTY]       // nothing to iterate
    bl _ctl_pop_exit
    cbz x21, 7f
    mov x0, x21                     // @forelse: run the @empty branch
7:  LEAVE
8:  mov x0, x20
    LEAVE

// @for(init; cond; step)
FN _bd_for
    ENTER
    mov x20, x1
    LA x9, _dir_tok
    ldr x21, [x9, #DT_ARGS]
    ldr x22, [x9, #DT_ALEN]
    ldr x0, [x9, #DT_AFTER]
    mov x1, x20
    bl _skip_nl
    mov x23, x0                     // body
    mov x1, x20
    bl _dir_skip_block
    cbz x0, 8f
    mov x24, x0                     // @endfor
    mov x0, x20
    bl _tok_next
    mov x25, x0                     // after
    mov x0, x21
    mov x1, x22
    LSTR x2, ";"
    bl _find_top_level
    tbnz x0, #63, 7f
    mov x26, x0                     // init length
    add x27, x21, x26
    add x27, x27, #1                // cond start
    sub x28, x22, x26
    sub x28, x28, #1
    mov x0, x27
    mov x1, x28
    LSTR x2, ";"
    bl _find_top_level
    tbnz x0, #63, 7f
    mov x22, x0                     // cond length
    bl _ctl_push
    cbz x0, 7f
    mov x19, x0
    mov x9, #CT_FOR
    str x9, [x19, #CT_KIND]
    str x23, [x19, #CT_BODY]
    str x24, [x19, #CT_CLOSE]
    str x25, [x19, #CT_AFTER]
    stp x27, x22, [x19, #CT_P1]
    add x0, x27, x22
    add x0, x0, #1
    sub x1, x28, x22
    sub x1, x1, #1
    stp x0, x1, [x19, #CT_P2]
    mov x0, x21
    mov x1, x26
    bl _eval_list                   // init
    ldp x0, x1, [x19, #CT_P1]
    bl _eval_list
    bl _val_truthy
    cbz x0, 6f
    mov x0, x23
    LEAVE
6:  bl _ctl_pop_exit
    LEAVE
7:  mov x0, x25                     // malformed: skip the loop
    LEAVE
8:  mov x0, x20
    LEAVE

// @while(cond)
FN _bd_while
    ENTER
    mov x20, x1
    LA x9, _dir_tok
    ldr x21, [x9, #DT_ARGS]
    ldr x22, [x9, #DT_ALEN]
    ldr x0, [x9, #DT_AFTER]
    mov x1, x20
    bl _skip_nl
    mov x23, x0                     // body
    mov x1, x20
    bl _dir_skip_block
    cbz x0, 8f
    mov x24, x0                     // @endwhile
    mov x0, x20
    bl _tok_next
    mov x25, x0                     // after
    bl _ctl_push
    cbz x0, 7f
    mov x19, x0
    mov x9, #CT_WHILE
    str x9, [x19, #CT_KIND]
    str x23, [x19, #CT_BODY]
    str x24, [x19, #CT_CLOSE]
    str x25, [x19, #CT_AFTER]
    stp x21, x22, [x19, #CT_P1]
    mov x0, x21
    mov x1, x22
    bl _eval_list
    bl _val_truthy
    cbz x0, 6f
    mov x0, x23
    LEAVE
6:  bl _ctl_pop_exit
    LEAVE
7:  mov x0, x25
    LEAVE
8:  mov x0, x20
    LEAVE

// @once ... @endonce / @once('id') — once per render, keyed by the
// directive's place in its view file (Blade keys each compiled occurrence)
FN _bd_once
    ENTER
    mov x19, x0
    mov x20, x1
    LA x9, _dir_tok
    ldr x0, [x9, #DT_ARGS]
    ldr x1, [x9, #DT_ALEN]
    cbz x0, 1f
    bl _blade_eval
    bl _val_to_str
    bl _once_first_id
    b 2f
1:  mov x0, x19
    bl _once_first_at
2:  cbz x0, 5f
    mov x0, x20
    bl _tok_next
    LEAVE
5:  LA x9, _dir_tok                 // rendered before: skip the block
    ldr x0, [x9, #DT_AFTER]
    mov x1, x20
    bl _skip_past_block
    LEAVE

// @checked(c) @selected(c) @disabled(c) @readonly(c) @required(c)
FN _bd_attr
    ENTER
    mov x20, x1
    LA x9, _dir_tok
    ldr x21, [x9, #DT_ENTRY]
    ldr x0, [x9, #DT_ARGS]
    ldr x1, [x9, #DT_ALEN]
    cbz x0, 8f
    bl _blade_eval
    bl _val_truthy
    cbz x0, 8f
    ldr x0, [x21, #DIR_NAME]
    bl _echo_cstr
8:  mov x0, x20
    bl _tok_next
    LEAVE

// @class([...]) => class="..." (Arr::toCssClasses)
FN _bd_class
    mov x2, #0
    b _css_list

// @style([...]) => style="...;" (Arr::toCssStyles)
FN _bd_style
    mov x2, #1
    b _css_list

// cursor _css_list(at, end, is_style). Int keys always contribute their
// value, string keys contribute themselves when their value is truthy.
// Compiles to attr="<?php echo ...; ?>", so no newline is eaten.
FN _css_list
    ENTER
    mov x21, x2
    LA x9, _dir_tok
    ldr x19, [x9, #DT_AFTER]
    ldr x0, [x9, #DT_ARGS]
    ldr x1, [x9, #DT_ALEN]
    cbz x0, 9f
    bl _blade_eval
    mov x23, x0
    mov x24, x1
    mov x25, x2
    LA x0, l_class_open
    cbz x21, 1f
    LA x0, l_style_open
1:  bl _echo_cstr
    mov x26, #1                     // first item
    cmp x23, #V_ARRAY
    b.ne 20f
    ldr x27, [x24, #ARR_ENTRIES]
    ldr x28, [x24, #ARR_COUNT]
3:  cbz x28, 8f
    ldr x9, [x27, #ENT_KEY + SLOT_T]
    ldr x0, [x27, #ENT_VAL + SLOT_T]
    ldr x1, [x27, #ENT_VAL + SLOT_A]
    ldr x2, [x27, #ENT_VAL + SLOT_B]
    cmp x9, #V_INT
    b.ne 4f
    bl _val_to_str
    b 5f
4:  bl _val_truthy
    cbz x0, 6f
    ldr x0, [x27, #ENT_KEY + SLOT_A]
    ldr x1, [x27, #ENT_KEY + SLOT_B]
5:  mov x2, x21
    mov x3, x26
    bl _css_item
    mov x26, #0
6:  add x27, x27, #ENT_SIZE
    sub x28, x28, #1
    b 3b
20: cmp x23, #V_NULL                // Arr::wrap: null => [], x => [x]
    b.eq 8f
    cmn x23, #1
    b.eq 8f
    mov x0, x23
    mov x1, x24
    mov x2, x25
    bl _val_to_str
    mov x2, x21
    mov x3, x26
    bl _css_item
8:  LA x0, l_dquote
    bl _echo_cstr
9:  mov x0, x19
    LEAVE

// void _css_item(ptr, len, is_style, first) — " " between items; a style
// gets its trailing ';'s replaced by one
FN _css_item
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    cbnz x3, 1f
    LSTR x0, " "
    bl _echo_cstr
1:  cbz x21, 3f
2:  cbz x20, 3f
    sub x9, x20, #1
    ldrb w10, [x19, x9]
    cmp w10, #59
    b.ne 3f
    mov x20, x9
    b 2b
3:  mov x0, x19
    mov x1, x20
    bl _echo
    cbz x21, 9f
    LSTR x0, ";"
    bl _echo_cstr
9:  LEAVE

// @json(x) — compiles to json_encode(parts...) after a plain explode(',')
// of the arguments: one part gets JSON_HEX_TAG|APOS|AMP|QUOT; with commas
// the parts are re-joined as the call's arguments (so an array literal
// with commas ends up with flags 512, or none: default escaping).
FN _bd_json
    ENTER
    mov x20, x1
    LA x9, _dir_tok
    ldr x21, [x9, #DT_ARGS]
    ldr x22, [x9, #DT_ALEN]
    cbz x21, 9f
    mov x0, x21
    mov x1, x22
    mov w2, #44
    bl _mem_chr
    tbz x0, #63, 5f
    mov x0, x21                     // no comma
    mov x1, x22
    bl _blade_eval
    cmn x0, #1
    b.eq 9f
    bl _val_json
    bl _json_hex
    bl _echo
    b 9f
5:  mov x23, x0                     // first comma
    add x0, x21, x23
    add x0, x0, #1
    sub x1, x22, x23
    sub x1, x1, #1
    mov w2, #44
    bl _mem_chr
    mov x26, #0                     // append ",512"?
    tbz x0, #63, 6f
    mov x24, x22                    // two parts: json_encode(p0, p1, 512)
    mov x26, #1
    b 7f
6:  add x24, x23, x0                // second comma
    add x24, x24, #2                // start of the third part
    add x0, x21, x24
    sub x1, x22, x24
    mov w2, #44
    bl _mem_chr
    add x9, x24, x0                 // a 4th part is dropped
    tst x0, x0
    csel x24, x9, x22, ge
7:  add x0, x24, #20
    bl _arena_alloc
    cbz x0, 9f
    mov x25, x0
    LSTR x1, "json_encode("
    bl _buf_cstr
    mov x1, x21
    mov x2, x24
    bl _mem_copy
    cbz x26, 71f
    LSTR x1, ",512"
    bl _buf_cstr
71: LSTR x1, ")"
    bl _buf_cstr
    sub x1, x0, x25
    mov x0, x25
    bl _blade_eval
    cmn x0, #1
    b.eq 9f
    bl _val_to_str
    bl _echo
9:  mov x0, x20
    bl _tok_next
    LEAVE

// (ptr, len) _json_hex(ptr, len) — JSON_HEX_TAG|APOS|AMP|QUOT applied to
// json_encode output: < > ' & and \" become < > ' & "
FN _json_hex
    ENTER
    mov x19, x0
    mov x20, x1
    mov x9, #6
    mul x0, x1, x9
    add x0, x0, #1
    bl _arena_alloc
    cbz x0, 9f
    mov x21, x0
    mov x22, x0
    add x20, x19, x20               // end
    LA x23, l_json_hex
1:  cmp x19, x20
    b.hs 8f
    ldrb w9, [x19], #1
    cmp w9, #92
    b.ne 3f
    cmp x19, x20                    // an escape: copy the pair, but \" => "
    b.hs 2f
    ldrb w10, [x19], #1
    cmp w10, #34
    b.ne 11f
    mov x12, #0
    b 5f
11: strb w9, [x22], #1
    strb w10, [x22], #1
    b 1b
2:  strb w9, [x22], #1
    b 1b
3:  mov x12, #6
    cmp w9, #38                     // &
    b.eq 5f
    mov x12, #12
    cmp w9, #39                     // '
    b.eq 5f
    mov x12, #18
    cmp w9, #60                     // <
    b.eq 5f
    mov x12, #24
    cmp w9, #62                     // >
    b.eq 5f
    strb w9, [x22], #1
    b 1b
5:  add x12, x23, x12
    ldr w13, [x12]
    str w13, [x22]
    ldrh w13, [x12, #4]
    strh w13, [x22, #4]
    add x22, x22, #6
    b 1b
8:  mov x0, x21
    sub x1, x22, x21
    LEAVE
9:  mov x0, x19                     // out of memory: unchanged
    LEAVE

// @php(expr) — evaluate, discard. @php ... @endphp — run the statements.
FN _bd_php
    ENTER
    mov x19, x0
    mov x20, x1
    LA x9, _dir_tok
    ldr x21, [x9, #DT_AFTER]
    ldr x0, [x9, #DT_ARGS]
    ldr x1, [x9, #DT_ALEN]
    cbz x0, 2f
    bl _blade_eval
    mov x0, x20
    bl _tok_next
    LEAVE
2:  mov x0, x21
    sub x1, x20, x21
    LSTR x2, "@endphp"
    bl _mem_find_cstr
    tbnz x0, #63, 8f
    mov x22, x0
    mov x0, x21
    mov x1, x22
    bl _blade_exec
    add x0, x21, x22
    add x0, x0, #7
    mov x1, x20
    bl _skip_nl
    LEAVE
8:  mov x0, x19                     // no @endphp: plain text
    bl _bd_literal
    LEAVE

// cursor _bd_literal(at) — print the '@' as text
FN _bd_literal
    ENTER
    mov x19, x0
    mov x1, #1
    bl _echo
    add x0, x19, #1
    LEAVE

// @verbatim ... @endverbatim => the contents, raw
FN _bd_verbatim
    ENTER
    mov x19, x0
    mov x20, x1
    add x21, x19, #9
    mov x0, x21
    sub x1, x20, x21
    LSTR x2, "@endverbatim"
    bl _mem_find_cstr
    tbnz x0, #63, 8f
    mov x22, x0
    mov x0, x21
    mov x1, x22
    bl _echo
    add x0, x21, x22
    add x0, x0, #12
    LEAVE
8:  mov x0, x20
    LEAVE

// --- directive arguments ---------------------------------------------------
// ARR* _dir_args() — the directive's (...) evaluated as a PHP argument list
// (the array literal "[args]"); 0 without arguments or on error
FN _dir_args
    ENTER
    LA x9, _dir_tok
    ldr x19, [x9, #DT_ARGS]
    ldr x20, [x9, #DT_ALEN]
    cbz x19, 8f
    add x0, x20, #2
    bl _arena_alloc
    cbz x0, 8f
    mov x21, x0
    mov w9, #91
    strb w9, [x0], #1
    mov x1, x19
    mov x2, x20
    bl _mem_copy
    mov w9, #93
    strb w9, [x0]
    mov x0, x21
    add x1, x20, #2
    bl _blade_eval
    cmp x0, #V_ARRAY
    b.ne 8f
    mov x0, x1
    LEAVE
8:  mov x0, #0
    LEAVE

// (t, a, b) _arg(ARR*, i) — argument i, V_NULL when missing
FN _arg
    cbz x0, 8f
    ldr x9, [x0, #ARR_COUNT]
    cmp x1, x9
    b.hs 8f
    ldr x9, [x0, #ARR_ENTRIES]
    mov x10, #ENT_SIZE
    madd x9, x1, x10, x9
    ldr x0, [x9, #ENT_VAL + SLOT_T]
    ldr x1, [x9, #ENT_VAL + SLOT_A]
    ldr x2, [x9, #ENT_VAL + SLOT_B]
    ret
8:  mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
    ret

// (ptr, len) _arg_str(ARR*, i) — argument i as a string
FN _arg_str
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _arg
    bl _val_to_str
    ldp x29, x30, [sp], #16
    ret

// ARR* _arg_arr(ARR*, i) — argument i if it is an array, else 0
FN _arg_arr
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _arg
    cmp x0, #V_ARRAY
    mov x0, x1
    b.eq 1f
    mov x0, #0
1:  ldp x29, x30, [sp], #16
    ret

// void _echo_value_e(t, a, b) — e(): escaped unless Htmlable
FN _echo_value_e
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    bl _val_is_htmlable
    mov x9, x0
    mov x0, x19
    mov x1, x20
    mov x2, x21
    cbz x9, 1f
    bl _val_to_str
    bl _echo
    LEAVE
1:  bl _val_to_str
    bl _echo_e
    LEAVE

// cursor _skip_past_block(after, end) — an untaken block: past its closing
// directive and the newline after it
FN _skip_past_block
    ENTER
    mov x20, x1
    bl _dir_skip_block
    cbz x0, 8f
    mov x0, x20
    bl _tok_next
    LEAVE
8:  mov x0, x20
    LEAVE

// handler prologue/epilogue: x19 = after the directive, x20 = end
.macro DIR_BEGIN
    ENTER
    mov x20, x1
    LA x9, _dir_tok
    ldr x19, [x9, #DT_AFTER]
.endm
.macro DIR_END_NL
    mov x0, x19
    mov x1, x20
    bl _skip_nl
    LEAVE
.endm

// --- layouts -------------------------------------------------------------------
// @extends('layout') — compiles to nothing here (so the newline stays) and
// to a footer that renders the layout once this view is done
FN _bd_extends
    LA x9, _dir_tok
    ldr x10, [x9, #DT_ARGS]
    ldr x11, [x9, #DT_ALEN]
    ldr x0, [x9, #DT_AFTER]
    cbz x10, 1f
    LA x12, _pending_ext
    stp x10, x11, [x12]
1:  ret

// @section('name') ... / @section('name', 'content')
FN _bd_section
    DIR_BEGIN
    bl _dir_args
    cbz x0, 9f
    mov x21, x0
    mov x1, #0
    bl _arg_str
    mov x22, x0
    mov x23, x1
    ldr x9, [x21, #ARR_COUNT]
    cmp x9, #2
    b.hs 2f
    mov x0, x22
    mov x1, x23
    bl _cap_begin
    b 9f
2:  LDG x24, _res_len               // extendSection(name, e(content))
    mov x0, x21
    mov x1, #1
    bl _arg
    bl _echo_value_e
    mov x0, x24
    bl _capture_from
    mov x2, x0
    mov x3, x1
    mov x0, x22
    mov x1, x23
    bl _section_extend
9:  DIR_END_NL

// @endsection / @stop
FN _bd_endsection
    DIR_BEGIN
    bl _cap_end
    cbz x0, 9f
    bl _section_extend
9:  DIR_END_NL

// @show — end the section and yield it at once
FN _bd_show
    DIR_BEGIN
    bl _cap_end
    cbz x0, 9f
    mov x21, x0
    mov x22, x1
    bl _section_extend
    mov x0, x21
    mov x1, x22
    bl _section_yield
    cbz x2, 9f
    bl _echo
9:  DIR_END_NL

// @append
FN _bd_append
    DIR_BEGIN
    bl _cap_end
    cbz x0, 9f
    mov x4, #1
    bl _section_set
9:  DIR_END_NL

// @overwrite
FN _bd_overwrite
    DIR_BEGIN
    bl _cap_end
    cbz x0, 9f
    mov x4, #0
    bl _section_set
9:  DIR_END_NL

// @parent — the placeholder of the section being captured
FN _bd_parent
    DIR_BEGIN
    LDG x9, _cap_top
    cbz x9, 9f
    sub x9, x9, #1
    LA x10, _cap_stack
    mov x11, #24
    madd x10, x9, x11, x10
    ldp x0, x1, [x10]
    bl _parent_placeholder
    bl _echo
9:  DIR_END_NL

// @yield('name') / @yield('name', 'default') — the default is escaped
FN _bd_yield
    DIR_BEGIN
    bl _dir_args
    cbz x0, 9f
    mov x21, x0
    mov x1, #0
    bl _arg_str
    bl _section_yield
    cbz x2, 3f
    bl _echo
    b 9f
3:  mov x0, x21
    mov x1, #1
    bl _arg
    bl _echo_value_e
9:  DIR_END_NL

// @hasSection('name') / @sectionMissing('name') ... @endif:
// ! empty(trim(yieldContent('name')))
FN _bd_has_section
    mov x2, #0
    b _section_cond
FN _bd_section_missing
    mov x2, #1
FN _section_cond
    ENTER
    mov x20, x1
    mov x21, x2
    bl _dir_args
    mov x1, #0
    bl _arg_str
    bl _section_yield
    cbnz x2, 1f
    mov x0, #0
    mov x1, #0
1:  bl _trim
    mov x2, x1
    mov x1, x0
    mov x0, #V_STR
    bl _val_truthy
    eor x0, x0, x21
    mov x1, x20
    bl _if_tail
    LEAVE

// --- stacks --------------------------------------------------------------------
// @push('stack') / @prepend('stack') ... ; @push('stack', 'content')
FN _bd_push
    mov x2, #0
    b _push_open
FN _bd_prepend
    mov x2, #1
FN _push_open
    DIR_BEGIN
    mov x21, x2
    bl _dir_args
    cbz x0, 9f
    mov x22, x0
    mov x1, #0
    bl _arg_str
    mov x23, x0
    mov x24, x1
    ldr x9, [x22, #ARR_COUNT]
    cmp x9, #2
    b.hs 2f
    mov x0, x23
    mov x1, x24
    bl _cap_begin
    b 9f
2:  mov x0, x22
    mov x1, #1
    bl _arg_str
    mov x2, x0
    mov x3, x1
    mov x0, x23
    mov x1, x24
    mov x4, x21
    bl _stack_extend
9:  DIR_END_NL

// @endpush @endPushOnce @endPushIf / @endprepend @endPrependOnce
FN _bd_endpush
    mov x2, #0
    b _push_close
FN _bd_endprepend
    mov x2, #1
FN _push_close
    DIR_BEGIN
    mov x21, x2
    bl _cap_end
    cbz x0, 9f
    mov x4, x21
    bl _stack_extend
9:  DIR_END_NL

// @pushOnce('stack') / @prependOnce('stack') / ('stack', 'id') — the closing
// directive decides push or prepend, as in Blade
FN _bd_push_once
    DIR_BEGIN
    mov x21, x0
    bl _dir_args
    cbz x0, 9f
    mov x22, x0
    ldr x9, [x22, #ARR_COUNT]
    cmp x9, #2
    b.hs 1f
    mov x0, x21
    bl _once_first_at
    b 2f
1:  mov x0, x22
    mov x1, #1
    bl _arg_str
    bl _once_first_id
2:  cbz x0, 5f
    mov x0, x22
    mov x1, #0
    bl _arg_str
    bl _cap_begin
9:  DIR_END_NL
5:  mov x0, x19
    mov x1, x20
    bl _skip_past_block
    LEAVE

// @pushIf(cond, 'stack') ... @endPushIf
FN _bd_push_if
    DIR_BEGIN
    bl _dir_args
    cbz x0, 5f
    mov x22, x0
    mov x1, #0
    bl _arg
    bl _val_truthy
    cbz x0, 5f
    mov x0, x22
    mov x1, #1
    bl _arg_str
    bl _cap_begin
    DIR_END_NL
5:  mov x0, x19
    mov x1, x20
    bl _skip_past_block
    LEAVE

// @stack('name') / @stack('name', 'default')
FN _bd_stack
    DIR_BEGIN
    bl _dir_args
    cbz x0, 9f
    mov x21, x0
    mov x1, #0
    bl _arg_str
    bl _stack_yield
    cbnz x0, 9f
    mov x0, x21
    mov x1, #1
    bl _arg_str
    bl _echo
9:  DIR_END_NL

// --- includes ------------------------------------------------------------------
// bool _include(name_ptr, name_len, data_ARR, isolated) — render a view in a
// frame of its own: our variables (or only the shared ones, when isolated)
// plus the data array's string keys
FN _include
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    bl _view_load
    cbz x0, 8f
    mov x23, x0
    mov x24, x1
    cbz x22, 1f
    bl _view_frame_push_isolated
    b 2f
1:  bl _view_frame_push
    mov x1, #-1
2:  mov x25, x0
    mov x26, x1
    mov x0, x21
    bl _bind_data
    mov x0, x23
    mov x1, x24
    bl _render_file
    mov x0, x25
    cmn x26, #1
    b.eq 3f
    mov x1, x26
    bl _view_frame_pop_isolated
    b 4f
3:  bl _view_frame_pop
4:  mov x0, #1
    LEAVE
8:  mov x0, #0
    LEAVE

// void _bind_data(ARR*) — each string key becomes a variable of this frame
FN _bind_data
    ENTER
    cbz x0, 9f
    mov x19, x0
    mov x20, #0
1:  ldr x9, [x19, #ARR_COUNT]
    cmp x20, x9
    b.hs 9f
    ldr x9, [x19, #ARR_ENTRIES]
    mov x10, #ENT_SIZE
    madd x21, x20, x10, x9
    add x20, x20, #1
    ldr x9, [x21, #ENT_KEY + SLOT_T]
    cmp x9, #V_STR
    b.ne 1b
    ldr x0, [x21, #ENT_KEY + SLOT_A]
    ldr x1, [x21, #ENT_KEY + SLOT_B]
    bl _var_slot
    ldr x9, [x21, #ENT_VAL + SLOT_T]
    ldr x10, [x21, #ENT_VAL + SLOT_A]
    ldr x11, [x21, #ENT_VAL + SLOT_B]
    stp x9, x10, [x0]
    str x11, [x0, #16]
    cmp x9, #V_ARRAY
    b.ne 1b
    str xzr, [x10, #ARR_OWNER]
    b 1b
9:  LEAVE

// @include('view', [data]) / @includeIf('view', [data])
FN _bd_include
    DIR_BEGIN
    bl _dir_args
    cbz x0, 9f
    mov x21, x0
    mov x1, #0
    bl _arg_str
    mov x22, x0
    mov x23, x1
    mov x0, x21
    mov x1, #1
    bl _arg_arr
    mov x2, x0
    mov x0, x22
    mov x1, x23
    mov x3, #0
    bl _include
9:  DIR_END_NL

// @includeWhen(cond, 'view', [data]) / @includeUnless(cond, ...)
FN _bd_include_when
    mov x2, #0
    b _include_cond
FN _bd_include_unless
    mov x2, #1
FN _include_cond
    DIR_BEGIN
    mov x24, x2
    bl _dir_args
    cbz x0, 9f
    mov x21, x0
    mov x1, #0
    bl _arg
    bl _val_truthy
    eor x0, x0, x24
    cbz x0, 9f
    mov x0, x21
    mov x1, #1
    bl _arg_str
    mov x22, x0
    mov x23, x1
    mov x0, x21
    mov x1, #2
    bl _arg_arr
    mov x2, x0
    mov x0, x22
    mov x1, x23
    mov x3, #0
    bl _include
9:  DIR_END_NL

// @includeFirst(['a', 'b'], [data]) — the first view that exists
FN _bd_include_first
    DIR_BEGIN
    bl _dir_args
    cbz x0, 9f
    mov x21, x0
    mov x1, #0
    bl _arg_arr
    cbz x0, 9f
    mov x22, x0
    mov x24, #0
1:  ldr x9, [x22, #ARR_COUNT]
    cmp x24, x9
    b.hs 9f
    ldr x9, [x22, #ARR_ENTRIES]
    mov x10, #ENT_SIZE
    madd x9, x24, x10, x9
    add x24, x24, #1
    ldr x0, [x9, #ENT_VAL + SLOT_T]
    ldr x1, [x9, #ENT_VAL + SLOT_A]
    ldr x2, [x9, #ENT_VAL + SLOT_B]
    bl _val_to_str
    mov x25, x0
    mov x26, x1
    bl _view_exists
    cbz x0, 1b
    mov x0, x21
    mov x1, #1
    bl _arg_arr
    mov x2, x0
    mov x0, x25
    mov x1, x26
    mov x3, #0
    bl _include
9:  DIR_END_NL

// @each('view', $items, 'item', 'empty') — renderEach(): every item alone
// with $key and the item variable (plus shared data); 'empty' is a view, or
// "raw|text"
FN _bd_each
    DIR_BEGIN
    bl _dir_args
    cbz x0, 9f
    mov x21, x0
    mov x1, #0
    bl _arg_str
    mov x22, x0                     // view
    mov x23, x1
    mov x0, x21
    mov x1, #2
    bl _arg_str
    mov x24, x0                     // item variable
    mov x25, x1
    mov x0, x21
    mov x1, #1
    bl _arg
    mov x26, x0                     // collection: type, a
    mov x27, x1
    mov x9, #0
    cmp x26, #V_ARRAY
    b.ne 1f
    ldr x9, [x27, #ARR_COUNT]
1:  cmp x26, #V_TABLE
    b.ne 2f
    ldr x9, [x27, #COLL_COUNT]
2:  cbz x9, 6f
    mov x28, #0
3:  mov x9, #0                      // (the count again: arrays may move)
    cmp x26, #V_ARRAY
    b.ne 31f
    ldr x9, [x27, #ARR_COUNT]
31: cmp x26, #V_TABLE
    b.ne 32f
    ldr x9, [x27, #COLL_COUNT]
32: cmp x28, x9
    b.hs 9f
    bl _view_frame_push_isolated
    stp x0, x1, [sp, #-16]!
    mov x0, x26
    mov x1, x27
    mov x2, x28
    mov x3, x24
    mov x4, x25
    bl _each_bind
    mov x0, x22
    mov x1, x23
    bl _view_load
    cbz x0, 4f
    bl _render_file
4:  ldp x0, x1, [sp], #16
    bl _view_frame_pop_isolated
    add x28, x28, #1
    b 3b
6:  mov x0, x21                     // no items: the empty view / raw text
    mov x1, #3
    bl _arg
    cbz x0, 9f                      // V_NULL: none given
    bl _val_to_str
    mov x22, x0
    mov x23, x1
    LSTR x2, "raw|"
    bl _slice_starts_cstr
    cbz x0, 7f
    add x0, x22, #4
    sub x1, x23, #4
    bl _echo
    b 9f
7:  mov x0, x22
    mov x1, x23
    mov x2, #0
    mov x3, #1
    bl _include
9:  DIR_END_NL

// void _each_bind(coll_t, coll_a, index, name_ptr, name_len) — $key and the
// item variable for @each
FN _each_bind
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    LSTR x0, "key"
    mov x1, #3
    bl _var_slot
    mov x24, x0
    cmp x19, #V_TABLE
    b.eq 5f
    ldr x9, [x20, #ARR_ENTRIES]
    mov x10, #ENT_SIZE
    madd x25, x21, x10, x9
    ldp x9, x10, [x25, #ENT_KEY]
    ldr x11, [x25, #ENT_KEY + 16]
    stp x9, x10, [x24]
    str x11, [x24, #16]
    mov x0, x22
    mov x1, x23
    bl _var_slot
    ldp x9, x10, [x25, #ENT_VAL]
    ldr x11, [x25, #ENT_VAL + 16]
    stp x9, x10, [x0]
    str x11, [x0, #16]
    cmp x9, #V_ARRAY
    b.ne 9f
    str xzr, [x10, #ARR_OWNER]
    b 9f
5:  mov x9, #V_INT
    stp x9, x21, [x24]
    str xzr, [x24, #16]
    mov x0, x22
    mov x1, x23
    bl _var_slot
    ldr x11, [x20, #COLL_NFIELDS]
    ldr x12, [x20, #COLL_ROWS]
    mul x13, x21, x11
    add x12, x12, x13, lsl #3
    mov x9, #V_ROW
    stp x9, x20, [x0]
    str x12, [x0, #16]
9:  LEAVE

SECTION_CSTRING
l_class_open: .asciz "class=\""
l_style_open: .asciz "style=\""
l_dquote:     .asciz "\""
l_json_hex:   .asciz "\\u0022\\u0026\\u0027\\u003C\\u003E"
SECTION_TEXT

// ---------------------------------------------------------------------------
//  Whitespace, the way compiled Blade behaves
// ---------------------------------------------------------------------------
// ptr _skip_nl(ptr, end) — step over one "\n" or "\r\n". A statement directive
// compiles to <?php ... ?>, and PHP swallows the newline right after "?>".
FN _skip_nl
    cmp x0, x1
    b.hs 9f
    ldrb w2, [x0]
    cmp w2, #10
    b.ne 1f
    add x0, x0, #1
    ret
1:  cmp w2, #13
    b.ne 9f
    add x3, x0, #1
    cmp x3, x1
    b.hs 9f
    ldrb w2, [x3]
    cmp w2, #10
    b.ne 9f
    add x0, x0, #2
9:  ret

// void _response_ltrim_from(start) — ltrim() the body written since offset
// `start` (" \t\n\r\0\x0B", PHP's default), as PhpEngine does to every view.
FN _response_ltrim_from
    LDG x1, _res_len
    LA x2, _res_body
    add x3, x2, x0                  // region start
    add x4, x2, x1                  // body end
    mov x5, x3
1:  cmp x5, x4
    b.hs 2f
    ldrb w6, [x5]
    cmp w6, #32
    b.eq 3f
    cbz w6, 3f
    cmp w6, #13
    b.eq 3f
    sub w7, w6, #9                  // \t \n \v
    cmp w7, #2
    b.ls 3f
    b 2f
3:  add x5, x5, #1
    b 1b
2:  sub x6, x5, x3                  // bytes to drop
    cbz x6, 9f
4:  cmp x5, x4
    b.hs 5f
    ldrb w7, [x5], #1
    strb w7, [x3], #1
    b 4b
5:  sub x1, x1, x6
    STG x1, _res_len, x9
9:  ret
