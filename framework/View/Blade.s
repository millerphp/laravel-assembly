// ============================================================================
//  Illuminate\View — the Blade template engine, in assembly.
//
//  Supported syntax (templates live in resources/views/*.blade.html):
//    {{ $var }}  {!! $var !!}  {{-- comment --}}  @@ (literal @)  @{{ (literal {{)
//    {{ $post->title }}  {{ $loop->iteration }}  {{ count($posts) }}  {{ 'literal' }}
//    @extends('layouts.app')  @section('name') ... @endsection
//    @section('title', 'Inline')  @yield('name')  @yield('name', 'default')
//    @include('partials.nav')
//    @foreach($posts as $post) ... @endforeach        (nestable)
//    @if($var) ... @else ... @endif  @if(!$var)      (nestable)
//    @verbatim ... @endverbatim
// ============================================================================
.include "laravel.inc"

.equ MAX_VARS, 64
.equ MAX_SECTIONS, 32

.section __DATA,__data
.p2align 3
_view_var_count:  .quad 0
_section_count:   .quad 0
_view_depth:      .quad 0
// name ptr, type (0 string / 1 collection / 2 row), a, b
_view_vars:       .space MAX_VARS * 32
// name ptr, name len, content ptr, content len
_sections:        .space MAX_SECTIONS * 32
// loop var name ptr, name len, collection, row, index
_loop_ctx:        .space 40
_view_path_buf:   .space 512

// starts-with test at the render cursor (x19 .. x20)
.macro AT lit, target
    mov x0, x19
    sub x1, x20, x19
    LSTR x2, "\lit"
    bl _slice_starts_cstr
    cbnz x0, \target
.endm

// ---------------------------------------------------------------------------
//  View data — view('x')->with('key', $value)
// ---------------------------------------------------------------------------
FN _view_reset
    STG xzr, _view_var_count, x9
    STG xzr, _section_count, x9
    STG xzr, _view_depth, x9
    LA x9, _loop_ctx
    stp xzr, xzr, [x9]
    stp xzr, xzr, [x9, #16]
    str xzr, [x9, #32]
    ret

// internal: x0 name, x3 type, x1 a, x2 b
FN _view_push
    LA x9, _view_var_count
    ldr x10, [x9]
    cmp x10, #MAX_VARS
    b.hs 1f
    LA x11, _view_vars
    add x11, x11, x10, lsl #5
    stp x0, x3, [x11]
    stp x1, x2, [x11, #16]
    add x10, x10, #1
    str x10, [x9]
1:  ret

// _view_with(name_cstr, ptr, len)
FN _view_with
    mov x3, #0
    b _view_push

// _view_with_cstr(name_cstr, cstr)
FN _view_with_cstr
    mov x2, #0
    cbz x1, 2f
1:  ldrb w9, [x1, x2]
    cbz w9, 2f
    add x2, x2, #1
    b 1b
2:  mov x3, #0
    b _view_push

// _view_with_collection(name_cstr, collection)
FN _view_with_collection
    mov x2, #0
    mov x3, #1
    b _view_push

// _view_with_row(name_cstr, collection, row)
FN _view_with_row
    mov x3, #2
    b _view_push

// _view_with_uint(name_cstr, n)
FN _view_with_uint
    ENTER
    mov x19, x0
    mov x20, x1
    mov x0, #32
    bl _arena_alloc
    cbz x0, 1f
    mov x21, x0
    mov x0, x20
    mov x1, x21
    bl _uint_to_str
    mov x2, x0
    mov x1, x21
    mov x0, x19
    bl _view_with
1:  LEAVE

// entry _view_lookup(ptr, len) — newest binding wins
FN _view_lookup
    ENTER
    mov x19, x0
    mov x20, x1
    LDG x21, _view_var_count
    LA x22, _view_vars
1:  cbz x21, 8f
    sub x21, x21, #1
    add x23, x22, x21, lsl #5
    mov x0, x19
    mov x1, x20
    ldr x2, [x23]
    bl _slice_eq_cstr
    cbz x0, 1b
    mov x0, x23
    LEAVE
8:  mov x0, #0
    LEAVE

// ---------------------------------------------------------------------------
//  View files — "posts.show" => resources/views/posts/show.blade.html
// ---------------------------------------------------------------------------
FN _view_path
    LA x9, _view_path_buf
    mov x3, x9
    LSTR x4, "resources/views/"
1:  ldrb w5, [x4], #1
    cbz w5, 2f
    strb w5, [x3], #1
    b 1b
2:  cmp x1, #200
    b.hi 9f
3:  cbz x1, 5f
    ldrb w5, [x0], #1
    sub x1, x1, #1
    cmp w5, #46                     // '.' -> '/'
    b.ne 4f
    mov w5, #47
4:  strb w5, [x3], #1
    b 3b
5:  LSTR x4, ".blade.html"
6:  ldrb w5, [x4], #1
    strb w5, [x3], #1
    cbnz w5, 6b
9:  mov x0, x9
    ret

FN _view_exists
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _view_path
    bl _file_exists
    ldp x29, x30, [sp], #16
    ret

FN _view_load
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _view_path
    bl _file_read
    ldp x29, x30, [sp], #16
    ret

// ---------------------------------------------------------------------------
//  Sections
// ---------------------------------------------------------------------------
// (ptr, len, found) _section_find(name_ptr, name_len)
FN _section_find
    ENTER
    mov x19, x0
    mov x20, x1
    LA x21, _sections
    LDG x22, _section_count
1:  cbz x22, 8f
    ldp x0, x1, [x21]
    cmp x1, x20
    b.ne 2f
    mov x1, x19
    mov x2, x20
    bl _mem_eq
    cbnz x0, 7f
2:  add x21, x21, #32
    sub x22, x22, #1
    b 1b
7:  ldp x0, x1, [x21, #16]
    mov x2, #1
    LEAVE
8:  mov x0, #0
    mov x1, #0
    mov x2, #0
    LEAVE

// _section_add(name_ptr, name_len, content_ptr, content_len) — first wins
FN _section_add
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    bl _section_find
    cbnz x2, 9f
    LA x9, _section_count
    ldr x10, [x9]
    cmp x10, #MAX_SECTIONS
    b.hs 9f
    LA x11, _sections
    add x11, x11, x10, lsl #5
    stp x19, x20, [x11]
    stp x21, x22, [x11, #16]
    add x10, x10, #1
    str x10, [x9]
9:  LEAVE

// _collect_sections(src, len)
FN _collect_sections
    ENTER
    mov x19, x0
    add x20, x0, x1
1:  mov x0, x19
    sub x1, x20, x19
    LSTR x2, "@section('"
    bl _find_skip_verbatim
    tbnz x0, #63, 9f
    add x21, x19, x0
    add x21, x21, #10               // name start
    mov x0, x21
    sub x1, x20, x21
    mov w2, #39
    bl _mem_chr
    tbnz x0, #63, 9f
    mov x22, x0                     // name len
    add x23, x21, x22
    add x23, x23, #1                // after closing quote
    cmp x23, x20
    b.hs 9f
    ldrb w9, [x23]
    cmp w9, #44                     // ',' => inline section
    b.eq 5f
    mov x0, x23
    sub x1, x20, x23
    mov w2, #41
    bl _mem_chr
    tbnz x0, #63, 9f
    add x24, x23, x0
    add x24, x24, #1                // content start
    mov x0, x24
    sub x1, x20, x24
    LSTR x2, "@endsection"
    bl _find_skip_verbatim
    tbnz x0, #63, 9f
    mov x25, x0
    mov x0, x21
    mov x1, x22
    mov x2, x24
    mov x3, x25
    bl _section_add
    add x19, x24, x25
    add x19, x19, #11
    b 1b
5:  add x0, x23, #1
    sub x1, x20, x0
    mov w2, #39
    bl _mem_chr
    tbnz x0, #63, 9f
    add x24, x23, #2
    add x24, x24, x0                // content start
    mov x0, x24
    sub x1, x20, x24
    mov w2, #39
    bl _mem_chr
    tbnz x0, #63, 9f
    mov x25, x0
    mov x0, x21
    mov x1, x22
    mov x2, x24
    mov x3, x25
    bl _section_add
    add x19, x24, x25
    add x19, x19, #1
    b 1b
9:  LEAVE

// index _find_skip_verbatim(ptr, len, cstr) — like _mem_find_cstr, but
// ignores matches inside @verbatim ... @endverbatim
FN _find_skip_verbatim
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, #0                     // search offset
1:  add x0, x19, x22
    sub x1, x20, x22
    mov x2, x21
    bl _mem_find_cstr
    tbnz x0, #63, 9f
    mov x23, x0
    add x0, x19, x22
    sub x1, x20, x22
    LSTR x2, "@verbatim"
    bl _mem_find_cstr
    tbnz x0, #63, 8f
    cmp x0, x23
    b.hs 8f
    add x22, x22, x0
    add x22, x22, #9
    add x0, x19, x22
    sub x1, x20, x22
    LSTR x2, "@endverbatim"
    bl _mem_find_cstr
    tbnz x0, #63, 9f
    add x22, x22, x0
    add x22, x22, #12
    b 1b
8:  add x0, x22, x23
    LEAVE
9:  mov x0, #-1
    LEAVE

// ---------------------------------------------------------------------------
//  view('name') — resolve @extends chain, then render into the response
// ---------------------------------------------------------------------------
FN _view
    ENTER
    mov x19, x0
    STG xzr, _section_count, x9
    bl _str_len
    mov x1, x0
    mov x0, x19
    mov x22, x19
    mov x23, x1
    bl _view_load
    cbz x0, 8f
    mov x20, x0
    mov x21, x1
    mov x24, #0
1:  cmp x24, #8                     // max inheritance depth
    b.hs 5f
    add x24, x24, #1
    mov x0, x20
    mov x1, x21
    LSTR x2, "@extends('"
    bl _find_skip_verbatim
    tbnz x0, #63, 5f
    add x22, x20, x0
    add x22, x22, #10
    mov x0, x22
    add x1, x20, x21
    sub x1, x1, x22
    mov w2, #39
    bl _mem_chr
    tbnz x0, #63, 5f
    mov x23, x0
    mov x0, x20
    mov x1, x21
    bl _collect_sections
    mov x0, x22
    mov x1, x23
    bl _view_load
    cbz x0, 8f
    mov x20, x0
    mov x21, x1
    b 1b
5:  mov x0, x20
    mov x1, x21
    bl _render
    LEAVE
8:  mov x0, #500
    bl _response_status
    LSTR x0, "View ["
    bl _echo_cstr
    mov x0, x22
    mov x1, x23
    bl _echo_e
    LSTR x0, "] not found."
    bl _echo_cstr
    LEAVE

// ---------------------------------------------------------------------------
//  Expressions
// ---------------------------------------------------------------------------
// (type, ptr, len) _coll_field(collection, row, field_ptr, field_len)
FN _coll_field
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    ldr x23, [x19, #COLL_FIELDS]
    ldr x24, [x19, #COLL_NFIELDS]
    mov x25, #0
1:  cmp x25, x24
    b.hs 8f
    mov x0, x21
    mov x1, x22
    ldr x2, [x23, x25, lsl #3]
    bl _slice_eq_cstr
    cbnz x0, 2f
    add x25, x25, #1
    b 1b
2:  ldr x26, [x20, x25, lsl #3]
    mov x0, x26
    bl _str_len
    mov x2, x0
    mov x1, x26
    mov x0, #0
    LEAVE
8:  mov x0, #-1
    LEAVE

// (type, ptr, len) _number_value(n) — formats into the arena
FN _number_value
    ENTER
    mov x19, x0
    mov x0, #32
    bl _arena_alloc
    cbz x0, 8f
    mov x20, x0
    mov x0, x19
    mov x1, x20
    bl _uint_to_str
    mov x2, x0
    mov x1, x20
    mov x0, #0
    LEAVE
8:  mov x0, #-1
    LEAVE

// (type, a, b) _eval(ptr, len)   type: -1 none, 0 string(ptr,len),
//                                 1 collection(coll), 2 row(coll,row)
FN _eval
    ENTER
    bl _trim
    mov x19, x0
    mov x20, x1
    cbz x20, 90f
    // count(expr)
    mov x0, x19
    mov x1, x20
    LSTR x2, "count("
    bl _slice_starts_cstr
    cbz x0, 10f
    add x0, x19, #6
    sub x1, x20, #7
    bl _eval
    cmp x0, #1
    b.ne 2f
    ldr x0, [x1, #COLL_COUNT]
    bl _number_value
    LEAVE
2:  cmp x0, #0
    b.ne 90f
    mov x0, x2
    bl _number_value
    LEAVE
10: ldrb w9, [x19]
    cmp w9, #39                     // 'literal'
    b.ne 20f
    add x0, x19, #1
    sub x1, x20, #1
    mov w2, #39
    bl _mem_chr
    tbnz x0, #63, 90f
    mov x2, x0
    add x1, x19, #1
    mov x0, #0
    LEAVE
20: cmp w9, #36                     // '$'
    b.ne 90f
    add x19, x19, #1
    sub x20, x20, #1
    mov x0, x19
    mov x1, x20
    LSTR x2, "->"
    bl _mem_find_cstr
    tbnz x0, #63, 60f
    mov x21, x0                     // base len
    add x22, x19, x21
    add x22, x22, #2                // field ptr
    sub x23, x20, x21
    sub x23, x23, #2                // field len
    LA x24, _loop_ctx
    ldr x9, [x24, #8]
    cbz x9, 50f                     // no active loop
    // $loop->iteration / $loop->index
    mov x0, x19
    mov x1, x21
    LSTR x2, "loop"
    bl _slice_eq_cstr
    cbz x0, 40f
    ldr x25, [x24, #32]
    mov x0, x22
    mov x1, x23
    LSTR x2, "index"
    bl _slice_eq_cstr
    cbz x0, 30f
    mov x0, x25
    bl _number_value
    LEAVE
30: mov x0, x22
    mov x1, x23
    LSTR x2, "iteration"
    bl _slice_eq_cstr
    cbz x0, 90f
    add x0, x25, #1
    bl _number_value
    LEAVE
    // $item->field for the current loop variable
40: ldp x0, x1, [x24]
    cmp x1, x21
    b.ne 50f
    mov x1, x19
    mov x2, x21
    bl _mem_eq
    cbz x0, 50f
    ldr x0, [x24, #16]
    ldr x1, [x24, #24]
    mov x2, x22
    mov x3, x23
    bl _coll_field
    LEAVE
    // $row->field for a view variable bound with view_with_row
50: mov x0, x19
    mov x1, x21
    bl _view_lookup
    cbz x0, 90f
    ldr x9, [x0, #8]
    cmp x9, #2
    b.ne 90f
    ldp x0, x1, [x0, #16]
    mov x2, x22
    mov x3, x23
    bl _coll_field
    LEAVE
    // plain $name
60: mov x0, x19
    mov x1, x20
    bl _view_lookup
    cbz x0, 90f
    ldr x9, [x0, #8]
    ldp x1, x2, [x0, #16]
    mov x0, x9
    LEAVE
90: mov x0, #-1
    mov x1, #0
    mov x2, #0
    LEAVE

// bool _truthy(ptr, len) — supports a leading '!'
FN _truthy
    ENTER
    bl _trim
    mov x19, x0
    mov x20, x1
    mov x21, #0
    cbz x20, 8f
    ldrb w9, [x19]
    cmp w9, #33
    b.ne 1f
    mov x21, #1
    add x19, x19, #1
    sub x20, x20, #1
1:  mov x0, x19
    mov x1, x20
    bl _eval
    cmp x0, #0
    b.eq 2f
    cmp x0, #1
    b.eq 3f
    cmp x0, #2
    b.eq 4f
    mov x0, #0
    b 7f
2:  cbz x2, 6f                      // "" is falsy
    cmp x2, #1
    b.ne 4f
    ldrb w9, [x1]
    cmp w9, #48                     // "0" is falsy
    b.eq 6f
4:  mov x0, #1
    b 7f
3:  ldr x0, [x1, #COLL_COUNT]
    cmp x0, #0
    cset x0, ne
    b 7f
6:  mov x0, #0
7:  eor x0, x0, x21
    LEAVE
8:  mov x0, #0
    LEAVE

// index _find_close_paren(start, end) — matching ')' at depth 1, -1 if none
FN _find_close_paren
    mov x2, x0
    mov x3, #1
    mov w5, #0
1:  cmp x2, x1
    b.hs 9f
    ldrb w4, [x2]
    cmp w4, #39
    b.ne 2f
    eor w5, w5, #1
    b 4f
2:  cbnz w5, 4f
    cmp w4, #40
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

// (close_ptr, mid_ptr) _find_block(start, end, open, close, mid|0) — nesting aware
FN _find_block
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    mov x24, #0                     // depth
    mov x25, #0                     // mid found
1:  cmp x19, x20
    b.hs 9f
    ldrb w9, [x19]
    cmp w9, #64
    b.ne 5f
    ldrb w9, [x19, #1]              // "@@" escapes a directive: skip it
    cmp w9, #64
    b.ne 0f
    add x19, x19, #2
    b 1b
0:  mov x0, x19
    sub x1, x20, x19
    LSTR x2, "@verbatim"
    bl _slice_starts_cstr
    cbz x0, 0f
    mov x0, x19
    sub x1, x20, x19
    LSTR x2, "@endverbatim"
    bl _mem_find_cstr
    tbnz x0, #63, 9f
    add x19, x19, x0
    add x19, x19, #12
    b 1b
0:  mov x0, x19
    sub x1, x20, x19
    mov x2, x21
    bl _slice_starts_cstr
    cbz x0, 2f
    add x24, x24, #1
    b 5f
2:  mov x0, x19
    sub x1, x20, x19
    mov x2, x22
    bl _slice_starts_cstr
    cbz x0, 3f
    cbz x24, 8f
    sub x24, x24, #1
    b 5f
3:  cbz x23, 5f
    cbnz x24, 5f
    cbnz x25, 5f
    mov x0, x19
    sub x1, x20, x19
    mov x2, x23
    bl _slice_starts_cstr
    cbz x0, 5f
    mov x25, x19
5:  add x19, x19, #1
    b 1b
8:  mov x0, x19
    mov x1, x25
    LEAVE
9:  mov x0, #0
    mov x1, #0
    LEAVE

// ---------------------------------------------------------------------------
//  The renderer
// ---------------------------------------------------------------------------
// void _render(ptr, len)
FN _render
    ENTER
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
    bl _eval
    cbnz x0, 4f
    mov x0, x1
    mov x1, x2
    bl _echo_e
4:  add x19, x21, x22
    add x19, x19, #2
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
    bl _eval
    cbnz x0, 4f
    mov x0, x1
    mov x1, x2
    bl _echo
4:  add x19, x21, x22
    add x19, x19, #3
    b Lr_loop

Lr_literal1:
    mov x0, x19
    mov x1, #1
    bl _echo
    add x19, x19, #1
    b Lr_loop

Lr_at:
    AT "@verbatim", Lr_verbatim
    AT "@@", Lr_atat
    AT "@{{", Lr_atbrace
    AT "@yield('", Lr_yield
    AT "@include('", Lr_include
    AT "@foreach(", Lr_foreach
    AT "@if(", Lr_if
    AT "@extends(", Lr_skip
    b Lr_literal1

Lr_atat:
    add x0, x19, #1
    mov x1, #1
    bl _echo
    add x19, x19, #2
    b Lr_loop

Lr_verbatim:                        // @verbatim ... @endverbatim => raw
    add x21, x19, #9
    mov x0, x21
    sub x1, x20, x21
    LSTR x2, "@endverbatim"
    bl _mem_find_cstr
    tbnz x0, #63, Lr_done
    mov x22, x0
    mov x0, x21
    mov x1, x22
    bl _echo
    add x19, x21, x22
    add x19, x19, #12
    b Lr_loop

Lr_atbrace:                         // @{{ => literal "{{"
    add x0, x19, #1
    mov x1, #2
    bl _echo
    add x19, x19, #3
    b Lr_loop

Lr_skip:                            // drop a directive up to its ')'
    mov x0, x19
    sub x1, x20, x19
    mov w2, #41
    bl _mem_chr
    tbnz x0, #63, Lr_done
    add x19, x19, x0
    add x19, x19, #1
    b Lr_loop

Lr_yield:
    add x21, x19, #8                // name start
    mov x0, x21
    sub x1, x20, x21
    mov w2, #39
    bl _mem_chr
    tbnz x0, #63, Lr_literal1
    mov x22, x0
    add x23, x21, x22               // closing quote
    mov x0, x23
    sub x1, x20, x23
    mov w2, #41
    bl _mem_chr
    tbnz x0, #63, Lr_literal1
    add x24, x23, x0                // ')'
    mov x0, x21
    mov x1, x22
    bl _section_find
    cbz x2, 5f
    bl _render
    b 6f
5:  add x0, x23, #1                 // @yield('name', 'default')
    sub x1, x24, x0
    mov w2, #39
    bl _mem_chr
    tbnz x0, #63, 6f
    add x25, x23, #2
    add x25, x25, x0
    mov x0, x25
    sub x1, x24, x25
    mov w2, #39
    bl _mem_chr
    tbnz x0, #63, 6f
    mov x1, x0
    mov x0, x25
    bl _echo_e
6:  add x19, x24, #1
    b Lr_loop

Lr_include:
    add x21, x19, #10
    mov x0, x21
    sub x1, x20, x21
    mov w2, #39
    bl _mem_chr
    tbnz x0, #63, Lr_literal1
    mov x22, x0
    mov x0, x21
    mov x1, x22
    bl _view_load
    cbz x0, 5f
    bl _render
5:  add x23, x21, x22
    mov x0, x23
    sub x1, x20, x23
    mov w2, #41
    bl _mem_chr
    tbnz x0, #63, Lr_done
    add x19, x23, x0
    add x19, x19, #1
    b Lr_loop

Lr_foreach:
    add x21, x19, #9                // args start
    mov x0, x21
    mov x1, x20
    bl _find_close_paren
    tbnz x0, #63, Lr_literal1
    mov x22, x0                     // args len
    add x23, x21, x22
    add x23, x23, #1                // body start
    mov x0, x23
    mov x1, x20
    LSTR x2, "@foreach("
    LSTR x3, "@endforeach"
    mov x4, #0
    bl _find_block
    cbz x0, Lr_done
    mov x24, x0                     // @endforeach
    mov x0, x21
    mov x1, x22
    LSTR x2, " as "
    bl _mem_find_cstr
    tbnz x0, #63, 9f
    mov x25, x0
    add x0, x21, x25
    add x0, x0, #4
    sub x1, x22, x25
    sub x1, x1, #4
    bl _trim
    cbz x1, 9f
    ldrb w9, [x0]
    cmp w9, #36
    b.ne 1f
    add x0, x0, #1
    sub x1, x1, #1
1:  mov x26, x0
    mov x27, x1
    mov x0, x21
    mov x1, x25
    bl _eval
    cmp x0, #1
    b.ne 9f
    mov x28, x1                     // collection
    sub sp, sp, #48                 // save outer loop context
    LA x9, _loop_ctx
    ldp x10, x11, [x9]
    stp x10, x11, [sp]
    ldp x10, x11, [x9, #16]
    stp x10, x11, [sp, #16]
    ldr x10, [x9, #32]
    str x10, [sp, #32]
    stp x26, x27, [x9]
    str x28, [x9, #16]
    mov x25, #0
2:  ldr x10, [x28, #COLL_COUNT]
    cmp x25, x10
    b.hs 3f
    ldr x11, [x28, #COLL_NFIELDS]
    ldr x12, [x28, #COLL_ROWS]
    mul x13, x25, x11
    add x13, x12, x13, lsl #3
    LA x9, _loop_ctx
    str x13, [x9, #24]
    str x25, [x9, #32]
    mov x0, x23
    sub x1, x24, x23
    bl _render
    add x25, x25, #1
    b 2b
3:  LA x9, _loop_ctx
    ldp x10, x11, [sp]
    stp x10, x11, [x9]
    ldp x10, x11, [sp, #16]
    stp x10, x11, [x9, #16]
    ldr x10, [sp, #32]
    str x10, [x9, #32]
    add sp, sp, #48
9:  add x19, x24, #11
    b Lr_loop

Lr_if:
    add x21, x19, #4
    mov x0, x21
    mov x1, x20
    bl _find_close_paren
    tbnz x0, #63, Lr_literal1
    mov x22, x0
    add x23, x21, x22
    add x23, x23, #1                // body start
    mov x0, x23
    mov x1, x20
    LSTR x2, "@if("
    LSTR x3, "@endif"
    LSTR x4, "@else"
    bl _find_block
    cbz x0, Lr_done
    mov x24, x0                     // @endif
    mov x25, x1                     // @else or 0
    mov x0, x21
    mov x1, x22
    bl _truthy
    cbz x0, 5f
    mov x0, x23
    cmp x25, #0
    csel x1, x25, x24, ne
    sub x1, x1, x23
    bl _render
    b 6f
5:  cbz x25, 6f
    add x0, x25, #5
    sub x1, x24, x0
    bl _render
6:  add x19, x24, #6
    b Lr_loop

Lr_done:
    LA x9, _view_depth
    ldr x10, [x9]
    sub x10, x10, #1
    str x10, [x9]
    LEAVE
