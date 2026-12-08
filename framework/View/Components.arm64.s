// ============================================================================
//  Illuminate\View components — <x-name> tags, slots, the attribute bag,
//  @props and @aware. Called by the renderer (Blade.arm64.s) whenever a '<'
//  starts a component tag. Contract: framework/View/ENGINE.md (components)
//
//    <x-alert type="error" :message="$msg" required/>   anonymous component
//    <x-card> ... <x-slot:header class="b">..</x-slot:header> ... </x-card>
//    <x-form.input/>  (components/form/input, or form/input/index)
//    <x-dynamic-component :component="$name" ... />
//    <x-greeting name="Ada"/>   a class component (app/View/components.s)
//
//  Blade compiles a component tag into PHP that resolves the attributes in
//  the parent's scope, buffers the tag's body (the default slot, with named
//  <x-slot>s captured separately), then renders the component's view in an
//  isolated scope. This file does the same, directly.
// ============================================================================
.include "laravel.inc"

// _ctag — the tag found by _comp_tag_at
.equ TG_KIND,  0
.equ TG_NAME,  8                    // after "x-" / "x:"
.equ TG_NLEN,  16
.equ TG_ATTRS, 24                   // the raw attribute text
.equ TG_ALEN,  32
.equ TG_AFTER, 40                   // first byte after the '>'
.equ TG_SIZE,  48

.equ TK_NONE,       0
.equ TK_OPEN,       1               // <x-name ...>
.equ TK_SELF,       2               // <x-name ... />
.equ TK_CLOSE,      3               // </x-name>
.equ TK_SLOT,       4               // <x-slot ...> / <x-slot:name ...>
.equ TK_SLOT_CLOSE, 5               // </x-slot...>

// a parsed attribute (_comp_parse_attrs)
.equ AT_NAME, 0
.equ AT_NLEN, 8
.equ AT_KIND, 16
.equ AT_VAL,  24
.equ AT_VLEN, 32
.equ AT_SIZE, 40
.equ AK_STATIC, 0                   // a="text {{ $echo }}"
.equ AK_BOUND,  1                   // :a="expr", :$a, {{ $attributes }}
.equ AK_BOOL,   2                   // a  (true)
.equ AK_CLASS,  3                   // @class([...])
.equ AK_STYLE,  4                   // @style([...])
.equ AK_SKIP,   5                   // consumed (x-dynamic-component's "component")

// component stack: components whose body is being rendered
.equ CE_DATA,  0                    // the data ARR (camelCase attribute => value)
.equ CE_SLOTS, 8                    // named slots ARR, or 0
.equ CE_SIZE,  16
.equ MAX_COMP, 32

BSS _comp_stack, MAX_COMP*CE_SIZE, 3
BSS _comp_cur, MAX_COMP*8, 3        // data of the components whose view is rendering

SECTION_DATA
.p2align 3
.globl _comp_top, _comp_cur_top
_comp_top:     .quad 0
_comp_cur_top: .quad 0
_ctag:         .space TG_SIZE

// dst = address of entry idx of an ARR (clobbers x9)
.macro ENTRY dst, arr, idx
    ldr \dst, [\arr, #ARR_ENTRIES]
    mov x9, #ENT_SIZE
    madd \dst, \idx, x9, \dst
.endm

// LEAVE after "sub sp" locals
.macro LEAVE_SP
    mov sp, x29
    LEAVE
.endm

// ---------------------------------------------------------------------------
//  Character classes (leaf, clobber x1)
// ---------------------------------------------------------------------------
SECTION_TEXT
.p2align 2
// bool _cm_is_ws(c) — PCRE \s: space \t \n \v \f \r
_cm_is_ws:
    cmp w0, #32
    b.eq 1f
    sub w1, w0, #9
    cmp w1, #4
    b.ls 1f
    mov x0, #0
    ret
1:  mov x0, #1
    ret

// bool _cm_is_word(c) — [A-Za-z0-9_]
_cm_is_word:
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

// bool _cm_is_namec(c) — a tag name: [\w\-:.]
_cm_is_namec:
    cmp w0, #45
    b.eq 1f
    cmp w0, #58
    b.eq 1f
    cmp w0, #46
    b.eq 1f
    b _cm_is_word
1:  mov x0, #1
    ret

// bool _cm_is_attrc(c) — an attribute name: [\w\-:.@%]
_cm_is_attrc:
    cmp w0, #64
    b.eq 1f
    cmp w0, #37
    b.eq 1f
    b _cm_is_namec
1:  mov x0, #1
    ret

// ---------------------------------------------------------------------------
//  Tag scanning
// ---------------------------------------------------------------------------
// kind _comp_tag_at(at, end) — the component tag starting at the '<' at `at`
// (TK_*), described in _ctag; TK_NONE if there is none. Follows the regular
// expressions of Illuminate\View\Compilers\ComponentTagCompiler.
FN _comp_tag_at
    ENTER
    mov x19, x0
    mov x20, x1
    add x21, x19, #1                // cursor
    mov x22, #0                     // closing tag?
1:  cmp x21, x20                    // \s*
    b.hs 90f
    ldrb w0, [x21]
    bl _cm_is_ws
    cbz x0, 2f
    add x21, x21, #1
    b 1b
2:  ldrb w9, [x21]
    cmp w9, #47                     // '/': a closing tag
    b.ne 4f
    cbnz x22, 90f
    mov x22, #1
    add x21, x21, #1
    b 1b
4:  add x9, x21, #1                 // "x-" or "x:"
    cmp x9, x20
    b.hs 90f
    ldrb w9, [x21]
    cmp w9, #120
    b.ne 90f
    ldrb w9, [x21, #1]
    cmp w9, #45
    b.eq 5f
    cmp w9, #58
    b.ne 90f
5:  add x21, x21, #2
    mov x23, x21                    // name
6:  cmp x21, x20
    b.hs 7f
    ldrb w0, [x21]
    bl _cm_is_namec
    cbz x0, 7f
    add x21, x21, #1
    b 6b
7:  sub x24, x21, x23
    cbz x22, 20f
    // --- closing tag ---------------------------------------------------------
    mov x0, x23
    mov x1, x24
    LSTR x2, "slot"
    bl _slice_starts_cstr
    cbz x0, 12f
10: cmp x21, x20                    // </x-slot[^>]*>
    b.hs 90f
    ldrb w9, [x21], #1
    cmp w9, #62
    b.ne 10b
    mov x26, #TK_SLOT_CLOSE
    mov x25, x21
    mov x27, x21
    b 80f
12: cmp x21, x20                    // </x-name\s*>
    b.hs 90f
    ldrb w0, [x21]
    bl _cm_is_ws
    cbz x0, 13f
    add x21, x21, #1
    b 12b
13: ldrb w9, [x21]
    cmp w9, #62
    b.ne 90f
    add x21, x21, #1
    mov x26, #TK_CLOSE
    mov x25, x21
    mov x27, x21
    b 80f
    // --- opening tag: attributes, then '>' or "/>" --------------------------
20: mov x25, x21                    // attributes start
21: mov x28, #0                     // whitespace before this token
22: cmp x21, x20
    b.hs 90f
    ldrb w0, [x21]
    bl _cm_is_ws
    cbz x0, 23f
    add x21, x21, #1
    add x28, x28, #1
    b 22b
23: ldrb w9, [x21]
    cmp w9, #47                     // "/>"
    b.ne 24f
    add x10, x21, #1
    cmp x10, x20
    b.hs 90f
    ldrb w10, [x21, #1]
    cmp w10, #62
    b.ne 90f
    mov x27, x21                    // attributes end
    add x21, x21, #2
    mov x26, #TK_SELF
    b 70f
24: cmp w9, #62                     // '>' — not after '/', '=' or '-'
    b.ne 26f
    cbnz x28, 25f
    ldurb w10, [x21, #-1]
    cmp w10, #47
    b.eq 90f
    cmp w10, #61
    b.eq 90f
    cmp w10, #45
    b.eq 90f
25: mov x27, x21
    add x21, x21, #1
    mov x26, #TK_OPEN
    b 70f
26: cbz x28, 90f                    // attributes are whitespace-separated
    cmp w9, #64                     // @class( / @style(
    b.ne 30f
    mov x0, x21
    sub x1, x20, x21
    LSTR x2, "@class("
    bl _slice_starts_cstr
    cbnz x0, 27f
    mov x0, x21
    sub x1, x20, x21
    LSTR x2, "@style("
    bl _slice_starts_cstr
    cbz x0, 40f
27: add x0, x21, #7
    mov x1, x20
    bl _find_close_paren
    tbnz x0, #63, 90f
    add x21, x21, #8
    add x21, x21, x0
    b 21b
30: cmp w9, #123                    // {{ $attributes }}
    b.ne 32f
    mov x0, x21
    sub x1, x20, x21
    LSTR x2, "{{"
    bl _slice_starts_cstr
    cbz x0, 90f
    add x0, x21, #2
    sub x1, x20, x0
    LSTR x2, "}}"
    bl _mem_find_cstr
    tbnz x0, #63, 90f
    add x21, x21, #4
    add x21, x21, x0
    b 21b
32: cmp w9, #58                     // :$name
    b.ne 40f
    add x10, x21, #1
    cmp x10, x20
    b.hs 40f
    ldrb w10, [x21, #1]
    cmp w10, #36
    b.ne 40f
    add x21, x21, #2
33: cmp x21, x20
    b.hs 90f
    ldrb w0, [x21]
    bl _cm_is_word
    cbz x0, 21b
    add x21, x21, #1
    b 33b
40: mov x10, x21                    // name[=value]
41: cmp x21, x20
    b.hs 90f
    ldrb w0, [x21]
    bl _cm_is_attrc
    cbz x0, 42f
    add x21, x21, #1
    b 41b
42: cmp x21, x10
    b.eq 90f
    ldrb w9, [x21]
    cmp w9, #61
    b.ne 21b
    add x21, x21, #1
    cmp x21, x20
    b.hs 90f
    ldrb w9, [x21]
    cmp w9, #34
    b.eq 43f
    cmp w9, #39
    b.ne 45f
43: add x21, x21, #1                // quoted: to the matching quote
44: cmp x21, x20
    b.hs 90f
    ldrb w10, [x21], #1
    cmp w10, w9
    b.ne 44b
    b 21b
45: mov x10, x21                    // unquoted
46: cmp x21, x20
    b.hs 47f
    ldrb w0, [x21]
    cmp w0, #62
    b.eq 47f
    cmp w0, #34
    b.eq 47f
    cmp w0, #39
    b.eq 47f
    cmp w0, #61
    b.eq 47f
    cmp w0, #60
    b.eq 47f
    cmp w0, #47
    b.ne 48f
    add x11, x21, #1
    cmp x11, x20
    b.hs 48f
    ldrb w11, [x21, #1]
    cmp w11, #62
    b.eq 47f
48: bl _cm_is_ws
    cbnz x0, 47f
    add x21, x21, #1
    b 46b
47: cmp x21, x10
    b.eq 90f
    b 21b
    // --- slots: "slot" or "slot:name" ----------------------------------------
70: mov x0, x23
    mov x1, x24
    LSTR x2, "slot"
    bl _slice_eq_cstr
    cbnz x0, 71f
    mov x0, x23
    mov x1, x24
    LSTR x2, "slot:"
    bl _slice_starts_cstr
    cbz x0, 80f
71: cmp x26, #TK_SELF
    b.eq 90f
    mov x26, #TK_SLOT
80: LA x9, _ctag
    str x26, [x9, #TG_KIND]
    stp x23, x24, [x9, #TG_NAME]
    sub x10, x27, x25
    stp x25, x10, [x9, #TG_ATTRS]
    str x21, [x9, #TG_AFTER]
    mov x0, x26
    LEAVE
90: LA x9, _ctag
    str xzr, [x9, #TG_KIND]
    mov x0, #TK_NONE
    LEAVE

// (at, after) _comp_find_close(body, end) — the closing tag matching an
// opening tag whose body starts at `body` (nested tags are paired up), or
// (0, 0)
FN _comp_find_close
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, #0                     // depth
1:  cmp x19, x20
    b.hs 9f
    ldrb w9, [x19]
    cmp w9, #60
    b.eq 2f
    add x19, x19, #1
    b 1b
2:  mov x0, x19
    mov x1, x20
    bl _comp_tag_at
    cbz x0, 3f
    LA x9, _ctag
    ldr x22, [x9, #TG_AFTER]
    cmp x0, #TK_OPEN
    b.eq 4f
    cmp x0, #TK_SLOT
    b.eq 4f
    cmp x0, #TK_SELF
    b.eq 5f
    cbz x21, 8f                     // a closing tag
    sub x21, x21, #1
    mov x19, x22
    b 1b
3:  add x19, x19, #1
    b 1b
4:  add x21, x21, #1
5:  mov x19, x22
    b 1b
8:  mov x0, x19
    mov x1, x22
    LEAVE
9:  mov x0, #0
    mov x1, #0
    LEAVE

// (list, count) _comp_parse_attrs(ptr, len) — the attributes of a tag
// (getAttributesFromAttributeString)
FN _comp_parse_attrs
    ENTER
    mov x19, x0
    add x20, x0, x1
    lsr x0, x1, #1
    add x0, x0, #2
    mov x9, #AT_SIZE
    mul x0, x0, x9
    bl _arena_alloc
    mov x21, x0
    mov x22, #0                     // count
    cbz x21, 99f
1:  cmp x19, x20                    // skip whitespace
    b.hs 99f
    ldrb w0, [x19]
    bl _cm_is_ws
    cbz x0, 2f
    add x19, x19, #1
    b 1b
2:  mov x9, #AT_SIZE
    madd x23, x22, x9, x21          // the new entry
    ldrb w9, [x19]
    cmp w9, #64                     // @class(...) / @style(...)
    b.ne 10f
    mov x0, x19
    sub x1, x20, x19
    LSTR x2, "@class("
    bl _slice_starts_cstr
    mov x24, #AK_CLASS
    cbnz x0, 3f
    mov x0, x19
    sub x1, x20, x19
    LSTR x2, "@style("
    bl _slice_starts_cstr
    mov x24, #AK_STYLE
    cbz x0, 30f
3:  add x0, x19, #7
    mov x1, x20
    bl _find_close_paren
    tbnz x0, #63, 99f
    add x9, x19, #7
    stp x9, x0, [x23, #AT_VAL]
    add x19, x19, #8
    add x19, x19, x0
    str x24, [x23, #AT_KIND]
    add x9, x23, #AT_NAME           // name "class" / "style"
    cmp x24, #AK_CLASS
    b.ne 4f
    LSTR x10, "class"
    b 5f
4:  LSTR x10, "style"
5:  mov x11, #5
    stp x10, x11, [x23, #AT_NAME]
    b 90f
10: cmp w9, #123                    // {{ $attributes... }}
    b.ne 20f
    mov x0, x19
    sub x1, x20, x19
    LSTR x2, "{{"
    bl _slice_starts_cstr
    cbz x0, 30f
    add x0, x19, #2
    sub x1, x20, x0
    LSTR x2, "}}"
    bl _mem_find_cstr
    tbnz x0, #63, 99f
    add x24, x19, #2                // inner
    mov x25, x0
    add x19, x24, x0
    add x19, x19, #2
    mov x0, x24
    mov x1, x25
    bl _trim
    stp x0, x1, [x23, #AT_VAL]
    LSTR x2, "$attributes"
    bl _slice_starts_cstr
    cbz x0, 1b
    LSTR x9, "attributes"
    mov x10, #10
    stp x9, x10, [x23, #AT_NAME]
    mov x9, #AK_BOUND
    str x9, [x23, #AT_KIND]
    b 90f
20: cmp w9, #58                     // :$name
    b.ne 30f
    add x10, x19, #1
    cmp x10, x20
    b.hs 30f
    ldrb w10, [x19, #1]
    cmp w10, #36
    b.ne 30f
    add x24, x19, #1                // "$name"
    add x19, x19, #2
21: cmp x19, x20
    b.hs 22f
    ldrb w0, [x19]
    bl _cm_is_word
    cbz x0, 22f
    add x19, x19, #1
    b 21b
22: sub x9, x19, x24
    stp x24, x9, [x23, #AT_VAL]
    add x10, x24, #1
    sub x9, x9, #1
    stp x10, x9, [x23, #AT_NAME]
    mov x9, #AK_BOUND
    str x9, [x23, #AT_KIND]
    b 90f
30: mov x24, x19                    // name
31: cmp x19, x20
    b.hs 32f
    ldrb w0, [x19]
    bl _cm_is_attrc
    cbz x0, 32f
    add x19, x19, #1
    b 31b
32: cmp x19, x24
    b.ne 33f
    add x19, x19, #1                // not an attribute: skip a byte
    b 1b
33: sub x25, x19, x24
    cmp x19, x20
    b.hs 40f
    ldrb w9, [x19]
    cmp w9, #61
    b.ne 40f
    add x19, x19, #1                // =value
    cmp x19, x20
    b.hs 40f
    ldrb w9, [x19]
    cmp w9, #34
    b.eq 34f
    cmp w9, #39
    b.ne 36f
34: add x19, x19, #1                // quoted
    mov x26, x19
35: cmp x19, x20
    b.hs 38f
    ldrb w10, [x19]
    cmp w10, w9
    b.eq 37f
    add x19, x19, #1
    b 35b
37: sub x10, x19, x26
    add x19, x19, #1
    b 39f
38: sub x10, x19, x26
    b 39f
36: mov x26, x19                    // unquoted: [^\s>]+
361: cmp x19, x20
    b.hs 362f
    ldrb w0, [x19]
    cmp w0, #62
    b.eq 362f
    bl _cm_is_ws
    cbnz x0, 362f
    add x19, x19, #1
    b 361b
362: sub x10, x19, x26
39: stp x26, x10, [x23, #AT_VAL]
    mov x9, #AK_STATIC
    ldrb w10, [x24]                 // ":a" bound, "::a" an escaped ":a"
    cmp w10, #58
    b.ne 391f
    cmp x25, #1
    b.ls 391f
    ldrb w10, [x24, #1]
    add x24, x24, #1
    sub x25, x25, #1
    cmp w10, #58
    b.eq 391f
    mov x9, #AK_BOUND
391: str x9, [x23, #AT_KIND]
    stp x24, x25, [x23, #AT_NAME]
    b 90f
40: mov x9, #AK_BOOL                // a bare name: true
    str x9, [x23, #AT_KIND]
    stp xzr, xzr, [x23, #AT_VAL]
    cmp x25, #2
    b.lo 41f
    ldrb w10, [x24]
    cmp w10, #58
    b.ne 41f
    ldrb w10, [x24, #1]
    cmp w10, #58
    b.ne 41f
    add x24, x24, #1
    sub x25, x25, #1
41: stp x24, x25, [x23, #AT_NAME]
90: add x22, x22, #1
    b 1b
99: mov x0, x21
    mov x1, x22
    LEAVE

// ---------------------------------------------------------------------------
//  Strings
// ---------------------------------------------------------------------------
// (ptr, len) _cm_escape(ptr, len) — e() into the arena
FN _cm_escape
    ENTER
    LDG x19, _res_len
    bl _echo_e
    mov x0, x19
    bl _capture_from
    LEAVE

// (ptr, len) _cm_concat(p1, l1, p2, l2) — p1 . p2 in the arena
FN _cm_concat
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    add x0, x1, x3
    add x0, x0, #1
    bl _arena_alloc
    cbz x0, 9f
    mov x23, x0
    mov x1, x19
    mov x2, x20
    bl _mem_copy
    mov x1, x21
    mov x2, x22
    bl _mem_copy
    strb wzr, [x0]
    mov x0, x23
    add x1, x20, x22
    LEAVE
9:  mov x0, x19
    mov x1, x20
    LEAVE

// (ptr, len) _cm_camel(ptr, len) — Str::camel(): "data-x" => "dataX"
FN _cm_camel
    ENTER
    mov x19, x0
    mov x20, x1
    add x0, x1, #1
    bl _arena_alloc
    cbz x0, 9f
    mov x21, x0
    mov x22, #0                     // out length
    mov x23, #0                     // upper-case the next letter
    mov x24, #0
1:  cmp x24, x20
    b.hs 5f
    ldrb w9, [x19, x24]
    add x24, x24, #1
    cmp w9, #45
    b.eq 2f
    cmp w9, #95
    b.eq 2f
    cmp w9, #32
    b.eq 2f
    cbz x23, 3f
    sub w10, w9, #97
    cmp w10, #25
    b.hi 3f
    sub w9, w9, #32
3:  mov x23, #0
    strb w9, [x21, x22]
    add x22, x22, #1
    b 1b
2:  mov x23, #1
    b 1b
5:  strb wzr, [x21, x22]
    cbz x22, 6f
    ldrb w9, [x21]                  // lcfirst
    sub w10, w9, #65
    cmp w10, #25
    b.hi 6f
    add w9, w9, #32
    strb w9, [x21]
6:  mov x0, x21
    mov x1, x22
    LEAVE
9:  mov x0, x19
    mov x1, x20
    LEAVE

// (ptr, len) _cm_kebab(ptr, len) — Str::kebab(): "fooBar" => "foo-bar"
FN _cm_kebab
    ENTER
    mov x19, x0
    mov x20, x1
    lsl x0, x1, #1
    add x0, x0, #1
    bl _arena_alloc
    cbz x0, 9f
    mov x21, x0
    mov x22, #0
    mov x24, #0
1:  cmp x24, x20
    b.hs 5f
    ldrb w9, [x19, x24]
    sub w10, w9, #65
    cmp w10, #25
    b.hi 3f
    add w9, w9, #32                 // upper case: "-" + lower case
    cbz x22, 3f
    mov w10, #45
    strb w10, [x21, x22]
    add x22, x22, #1
3:  strb w9, [x21, x22]
    add x22, x22, #1
    add x24, x24, #1
    b 1b
5:  strb wzr, [x21, x22]
    mov x0, x21
    mov x1, x22
    LEAVE
9:  mov x0, x19
    mov x1, x20
    LEAVE

// (ptr, len) _cm_static_value(ptr, len) — an attribute value with its
// {{ }} / {!! !!} echoes evaluated (compileAttributeEchos)
FN _cm_static_value
    ENTER
    mov x19, x0
    add x20, x0, x1
    mov x21, x1
    mov x0, x19                     // no echoes: the text itself
    mov x1, x21
    LSTR x2, "{{"
    bl _mem_find_cstr
    tbz x0, #63, 1f
    mov x0, x19
    mov x1, x21
    LSTR x2, "{!!"
    bl _mem_find_cstr
    tbz x0, #63, 1f
    mov x0, x19
    mov x1, x21
    LEAVE
1:  LDG x22, _res_len
2:  cmp x19, x20
    b.hs 8f
    mov x23, x19                    // text up to the next '{'
3:  cmp x23, x20
    b.hs 4f
    ldrb w9, [x23]
    cmp w9, #123
    b.eq 4f
    add x23, x23, #1
    b 3b
4:  cmp x23, x19
    b.eq 5f
    mov x0, x19
    sub x1, x23, x19
    bl _echo
    mov x19, x23
    b 2b
5:  mov x0, x19
    sub x1, x20, x19
    LSTR x2, "{!!"
    bl _slice_starts_cstr
    cbnz x0, 6f
    mov x0, x19
    sub x1, x20, x19
    LSTR x2, "{{"
    bl _slice_starts_cstr
    cbnz x0, 7f
    mov x0, x19                     // a lone '{'
    mov x1, #1
    bl _echo
    add x19, x19, #1
    b 2b
6:  add x24, x19, #3                // {!! raw !!}
    mov x0, x24
    sub x1, x20, x24
    LSTR x2, "!!}"
    bl _mem_find_cstr
    tbnz x0, #63, 61f
    mov x25, x0
    mov x0, x24
    mov x1, x25
    bl _blade_eval
    cmn x0, #1
    b.eq 62f
    bl _val_to_str
    bl _echo
62: add x19, x24, x25
    add x19, x19, #3
    b 2b
61: mov x0, x19
    sub x1, x20, x19
    bl _echo
    b 8f
7:  add x24, x19, #2                // {{ escaped }}
    mov x0, x24
    sub x1, x20, x24
    LSTR x2, "}}"
    bl _mem_find_cstr
    tbnz x0, #63, 61b
    mov x25, x0
    mov x0, x24
    mov x1, x25
    bl _blade_eval
    cmn x0, #1
    b.eq 72f
    bl _echo_value_e
72: add x19, x24, x25
    add x19, x19, #2
    b 2b
8:  mov x0, x22
    bl _capture_from
    LEAVE

// ---------------------------------------------------------------------------
//  Values
// ---------------------------------------------------------------------------
// bool _val_is_htmlable(t, a, b) — echoed without escaping: HtmlString,
// attribute bags, slots
FN _val_is_htmlable
    cmp x0, #V_HTML
    b.eq 1f
    cmp x0, #V_OBJECT
    b.ne 8f
    cmp x1, #OBJ_ATTRS
    b.eq 1f
    cmp x1, #OBJ_SLOT
    b.eq 1f
8:  mov x0, #0
    ret
1:  mov x0, #1
    ret

// (t, a, b) _cm_sanitize(t, a, b) — BladeCompiler::sanitizeComponentAttribute():
// strings are escaped, other Stringable objects become their HTML
FN _cm_sanitize
    ENTER
    cmp x0, #V_STR
    b.eq 1f
    cmp x0, #V_HTML
    b.eq 2f
    cmp x0, #V_OBJECT
    b.ne 9f
    cmp x1, #OBJ_SLOT
    b.ne 9f
    ldp x1, x2, [x2, #CSLOT_PTR]
    b 2f
1:  mov x0, x1
    mov x1, x2
    bl _cm_escape
    mov x2, x1
    mov x1, x0
2:  mov x0, #V_STR
9:  LEAVE

// void _cm_store(slot, t, a, b) — assign a copy (arrays lose their owner)
FN _cm_store
    stp x1, x2, [x0]
    str x3, [x0, #16]
    cmp x1, #V_ARRAY
    b.ne 1f
    str xzr, [x2, #ARR_OWNER]
1:  ret

// void _cm_set(ARR, key_ptr, key_len, t, a, b) — $arr['key'] = value
FN _cm_set
    ENTER
    mov x19, x3
    mov x20, x4
    mov x21, x5
    mov x3, x2
    mov x2, x1
    mov x1, #V_STR
    bl _arr_slot
    mov x1, x19
    mov x2, x20
    mov x3, x21
    bl _cm_store
    LEAVE

// void _cm_set_entry(ARR, entry) — copy an entry (key and value) of another ARR
FN _cm_set_entry
    ENTER
    mov x19, x1
    ldr x1, [x19, #ENT_KEY + SLOT_T]
    ldr x2, [x19, #ENT_KEY + SLOT_A]
    ldr x3, [x19, #ENT_KEY + SLOT_B]
    bl _arr_slot
    ldr x1, [x19, #ENT_VAL + SLOT_T]
    ldr x2, [x19, #ENT_VAL + SLOT_A]
    ldr x3, [x19, #ENT_VAL + SLOT_B]
    bl _cm_store
    LEAVE

// slot|0 _cm_find(ARR, key_ptr, key_len)
FN _cm_find
    mov x3, x2
    mov x2, x1
    mov x1, #V_STR
    b _arr_find

// bool _cm_key_is(entry, cstr) — the entry's key is that string
FN _cm_key_is
    ldr x9, [x0, #ENT_KEY + SLOT_T]
    cmp x9, #V_STR
    b.ne 8f
    mov x2, x1
    ldr x1, [x0, #ENT_KEY + SLOT_B]
    ldr x0, [x0, #ENT_KEY + SLOT_A]
    b _slice_eq_cstr
8:  mov x0, #0
    ret

// (ptr, len) _cm_key_str(entry) — the entry's key as a string
FN _cm_key_str
    ldr x9, [x0, #ENT_KEY + SLOT_T]
    ldr x1, [x0, #ENT_KEY + SLOT_A]
    ldr x2, [x0, #ENT_KEY + SLOT_B]
    mov x0, x9
    b _val_to_str

// void _cm_bind(name_ptr, name_len, t, a, b) — a variable in the current frame
FN _cm_bind
    ENTER
    mov x19, x2
    mov x20, x3
    mov x21, x4
    bl _var_slot
    mov x1, x19
    mov x2, x20
    mov x3, x21
    bl _cm_store
    LEAVE

// void _cm_bind_arr(ARR) — every entry as a variable (extract())
FN _cm_bind_arr
    ENTER
    mov x19, x0
    mov x20, #0
    cbz x19, 9f
1:  ldr x9, [x19, #ARR_COUNT]
    cmp x20, x9
    b.hs 9f
    ENTRY x21, x19, x20
    mov x0, x21
    bl _cm_key_str
    ldr x2, [x21, #ENT_VAL + SLOT_T]
    ldr x3, [x21, #ENT_VAL + SLOT_A]
    ldr x4, [x21, #ENT_VAL + SLOT_B]
    bl _cm_bind
    add x20, x20, #1
    b 1b
9:  LEAVE

// (t, a, b) _cm_value(attr) — an attribute's value, evaluated in the
// current (parent) scope
FN _cm_value
    ENTER
    mov x19, x0
    ldr x9, [x19, #AT_KIND]
    ldp x0, x1, [x19, #AT_VAL]
    cmp x9, #AK_STATIC
    b.eq 1f
    cmp x9, #AK_BOUND
    b.eq 2f
    cmp x9, #AK_BOOL
    b.eq 3f
    cmp x9, #AK_SKIP
    b.eq 8f
    // @class / @style: evaluate "[args]", take the first argument
    mov x20, x9
    mov x21, x0
    mov x22, x1
    add x0, x22, #2
    bl _arena_alloc
    cbz x0, 8f
    mov x23, x0
    mov w9, #91
    strb w9, [x0], #1
    mov x1, x21
    mov x2, x22
    bl _mem_copy
    mov w9, #93
    strb w9, [x0]
    mov x0, x23
    add x1, x22, #2
    bl _blade_eval
    cmp x0, #V_ARRAY
    b.ne 8f
    ldr x9, [x1, #ARR_COUNT]
    cbz x9, 8f
    ldr x9, [x1, #ARR_ENTRIES]
    ldr x0, [x9, #ENT_VAL + SLOT_T]
    ldr x1, [x9, #ENT_VAL + SLOT_A]
    ldr x2, [x9, #ENT_VAL + SLOT_B]
    cmp x20, #AK_STYLE
    cset x3, eq
    bl _cm_css
    mov x2, x1
    mov x1, x0
    mov x0, #V_STR
    LEAVE
1:  bl _cm_static_value
    mov x2, x1
    mov x1, x0
    mov x0, #V_STR
    LEAVE
2:  bl _blade_eval
    cmn x0, #1
    b.ne 9f
8:  mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
9:  LEAVE
3:  mov x0, #V_BOOL
    mov x1, #1
    mov x2, #0
    LEAVE

// (ptr, len) _cm_css(t, a, b, style) — Arr::toCssClasses() (style = 0) or
// Arr::toCssStyles() (style = 1) of a list or a single value
FN _cm_css
    ENTER
    sub sp, sp, #32
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    LDG x23, _res_len
    mov x24, #0                     // pieces written
    cmp x19, #V_NULL
    b.eq 8f
    cmn x19, #1
    b.eq 8f
    cmp x19, #V_ARRAY
    b.eq 1f
    mov x0, x19                     // Arr::wrap(value)
    mov x1, x20
    mov x2, x21
    bl _val_to_str
    bl Lcss_piece
    b 8f
1:  mov x25, #0
2:  ldr x9, [x20, #ARR_COUNT]
    cmp x25, x9
    b.hs 8f
    ENTRY x26, x20, x25
    add x25, x25, #1
    ldr x9, [x26, #ENT_KEY + SLOT_T]
    cmp x9, #V_INT
    b.ne 3f
    ldr x0, [x26, #ENT_VAL + SLOT_T]
    ldr x1, [x26, #ENT_VAL + SLOT_A]
    ldr x2, [x26, #ENT_VAL + SLOT_B]
    bl _val_to_str
    bl Lcss_piece
    b 2b
3:  ldr x0, [x26, #ENT_VAL + SLOT_T]
    ldr x1, [x26, #ENT_VAL + SLOT_A]
    ldr x2, [x26, #ENT_VAL + SLOT_B]
    bl _val_truthy
    cbz x0, 2b
    mov x0, x26
    bl _cm_key_str
    bl Lcss_piece
    b 2b
8:  mov x0, x23
    bl _capture_from
    LEAVE_SP
// write one piece (x0, x1): " " between pieces, ';' finished for styles.
// Uses the caller's x22 (style), x24 (count); clobbers x27, x28.
Lcss_piece:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x27, x0
    mov x28, x1
    cbz x24, 1f
    LSTR x0, " "
    mov x1, #1
    bl _echo
1:  add x24, x24, #1
    mov x0, x27
    mov x1, x28
    bl _echo
    cbz x22, 9f
    cbz x28, 2f
    sub x9, x28, #1
    ldrb w9, [x27, x9]
    cmp w9, #59
    b.eq 9f
2:  LSTR x0, ";"
    mov x1, #1
    bl _echo
9:  ldp x29, x30, [sp], #16
    ret

// ---------------------------------------------------------------------------
//  The attribute bag (OBJ_ATTRS) — Illuminate\View\ComponentAttributeBag
// ---------------------------------------------------------------------------
// (ptr, len) _attrs_to_str(ARR) — ' a="v" b="b"' (trimmed): false and null
// are left out, true repeats the name, '"' becomes '\"'
FN _attrs_to_str
    ENTER
    mov x19, x0
    LDG x20, _res_len
    mov x21, #0
    cbz x19, 8f
1:  ldr x9, [x19, #ARR_COUNT]
    cmp x21, x9
    b.hs 8f
    ENTRY x22, x19, x21
    add x21, x21, #1
    ldr x9, [x22, #ENT_VAL + SLOT_T]
    cmp x9, #V_NULL
    b.eq 1b
    cmn x9, #1
    b.eq 1b
    cmp x9, #V_BOOL
    b.ne 3f
    ldr x10, [x22, #ENT_VAL + SLOT_A]
    cbz x10, 1b
    mov x0, x22                     // true: the name, but "" for x-data / wire:*
    bl _cm_key_str
    mov x23, x0
    mov x24, x1
    LSTR x2, "x-data"
    bl _slice_eq_cstr
    cbnz x0, 2f
    mov x0, x23
    mov x1, x24
    LSTR x2, "wire:"
    bl _slice_starts_cstr
    cbz x0, 4f
2:  mov x24, #0
    b 4f
3:  ldr x0, [x22, #ENT_VAL + SLOT_T]
    ldr x1, [x22, #ENT_VAL + SLOT_A]
    ldr x2, [x22, #ENT_VAL + SLOT_B]
    bl _val_to_str
    bl _trim
    mov x23, x0
    mov x24, x1
4:  LSTR x0, " "
    mov x1, #1
    bl _echo
    mov x0, x22
    bl _cm_key_str
    bl _echo
    LSTR x0, "=\""
    mov x1, #2
    bl _echo
    mov x25, #0                     // the value, '"' => '\"'
5:  cmp x25, x24
    b.hs 7f
    ldrb w9, [x23, x25]
    cmp w9, #34
    b.ne 6f
    LSTR x0, "\\\""
    mov x1, #2
    bl _echo
    add x25, x25, #1
    b 5b
6:  add x0, x23, x25
    mov x1, #1
    bl _echo
    add x25, x25, #1
    b 5b
7:  LSTR x0, "\""
    mov x1, #1
    bl _echo
    b 1b
8:  mov x0, x20
    bl _capture_from
    bl _trim
    LEAVE

// (ptr, len) _comp_obj_to_str(t, a, b) — string form of the component objects
FN _comp_obj_to_str
    cmp x1, #OBJ_ATTRS
    b.ne 1f
    mov x0, x2
    b _attrs_to_str
1:  cmp x1, #OBJ_SLOT
    b.ne 2f
    ldp x0, x1, [x2, #CSLOT_PTR]
    ret
2:  cmp x1, #OBJ_APPEND
    b.ne 3f
    ldr x0, [x2, #SLOT_T]
    ldr x1, [x2, #SLOT_A]
    ldr x2, [x2, #SLOT_B]
    b _val_to_str
3:  LSTR x0, ""
    mov x1, #0
    ret

// bool _cm_should_escape(t, a, b, escape) — shouldEscapeAttributeValue()
_cm_should_escape:
    cbz x3, 8f
    cmp x0, #V_NULL
    b.eq 8f
    cmn x0, #1
    b.eq 8f
    cmp x0, #V_BOOL
    b.eq 8f
    cmp x0, #V_HTML
    b.eq 8f
    cmp x0, #V_OBJECT
    b.ne 1f
    cmp x1, #OBJ_ATTRS
    b.eq 8f
    cmp x1, #OBJ_SLOT
    b.eq 8f
1:  mov x0, #1
    ret
8:  mov x0, #0
    ret

// (t, a, b) _cm_escape_value(t, a, b, escape) — e($value) when it should be
FN _cm_escape_value
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    bl _cm_should_escape
    cbz x0, 8f
    mov x0, x19
    mov x1, x20
    mov x2, x21
    bl _val_to_str
    bl _cm_escape
    mov x2, x1
    mov x1, x0
    mov x0, #V_STR
    LEAVE
8:  mov x0, x19
    mov x1, x20
    mov x2, x21
    LEAVE

// (t, a, b) _cm_resolve_default(slot, escape) — a merge default: an
// AppendableAttributeValue's inner value, escaped
FN _cm_resolve_default
    ENTER
    mov x19, x1
    ldr x9, [x0, #SLOT_T]
    ldr x10, [x0, #SLOT_A]
    ldr x2, [x0, #SLOT_B]
    cmp x9, #V_OBJECT
    b.ne 1f
    cmp x10, #OBJ_APPEND
    b.ne 1f
    ldr x0, [x2, #SLOT_T]           // the boxed value
    ldr x1, [x2, #SLOT_A]
    ldr x2, [x2, #SLOT_B]
    mov x3, x19
    bl _cm_escape_value
    LEAVE
1:  mov x0, x9
    mov x1, x10
    LEAVE

// bool _cm_is_append(slot)
_cm_is_append:
    ldr x9, [x0, #SLOT_T]
    ldr x10, [x0, #SLOT_A]
    mov x0, #0
    cmp x9, #V_OBJECT
    b.ne 1f
    cmp x10, #OBJ_APPEND
    cset x0, eq
1:  ret

// ARR _attrs_merge(bag, defaults|0, escape) — ComponentAttributeBag::merge():
// "class" and "style" (and prepends() defaults) are joined with the
// defaults, everything else overrides them
FN _attrs_merge
    ENTER
    sub sp, sp, #64
    mov x19, x0                     // bag
    mov x20, x1                     // defaults
    mov x21, x2                     // escape
    mov x0, #8
    bl _arr_new
    mov x22, x0                     // escaped defaults
    mov x0, #8
    bl _arr_new
    str x0, [sp, #0]                // appendable attributes
    mov x0, #8
    bl _arr_new
    str x0, [sp, #8]                // the others
    mov x23, #0
    cbz x20, 5f
1:  ldr x9, [x20, #ARR_COUNT]       // defaults: escape all but Appendables
    cmp x23, x9
    b.hs 5f
    ENTRY x24, x20, x23
    add x23, x23, #1
    add x0, x24, #ENT_VAL
    bl _cm_is_append
    cbnz x0, 2f
    ldr x0, [x24, #ENT_VAL + SLOT_T]
    ldr x1, [x24, #ENT_VAL + SLOT_A]
    ldr x2, [x24, #ENT_VAL + SLOT_B]
    mov x3, x21
    bl _cm_escape_value
    str x0, [sp, #16]
    str x1, [sp, #24]
    str x2, [sp, #32]
    ldr x1, [x24, #ENT_KEY + SLOT_T]
    ldr x2, [x24, #ENT_KEY + SLOT_A]
    ldr x3, [x24, #ENT_KEY + SLOT_B]
    mov x0, x22
    bl _arr_slot
    ldr x1, [sp, #16]
    ldr x2, [sp, #24]
    ldr x3, [sp, #32]
    bl _cm_store
    b 1b
2:  mov x0, x22
    mov x1, x24
    bl _cm_set_entry
    b 1b
5:  mov x23, #0                     // partition the bag
6:  cbz x19, 20f
    ldr x9, [x19, #ARR_COUNT]
    cmp x23, x9
    b.hs 20f
    ENTRY x24, x19, x23
    add x23, x23, #1
    mov x0, x24
    LSTR x1, "class"
    bl _cm_key_is
    mov x25, #0                     // style?
    cbnz x0, 8f
    mov x0, x24
    LSTR x1, "style"
    bl _cm_key_is
    mov x25, #1
    cbnz x0, 8f
    mov x25, #0
    ldr x1, [x24, #ENT_KEY + SLOT_T]
    ldr x2, [x24, #ENT_KEY + SLOT_A]
    ldr x3, [x24, #ENT_KEY + SLOT_B]
    mov x0, x22
    bl _arr_find
    cbz x0, 7f
    bl _cm_is_append
    cbnz x0, 8f
7:  ldr x0, [sp, #8]                // not appendable
    mov x1, x24
    bl _cm_set_entry
    b 6b
8:  // appendable: implode(' ', array_unique(array_filter([default, value])))
    ldr x1, [x24, #ENT_KEY + SLOT_T]
    ldr x2, [x24, #ENT_KEY + SLOT_A]
    ldr x3, [x24, #ENT_KEY + SLOT_B]
    mov x0, x22
    bl _arr_find
    mov x26, #0                     // default (ptr, len) in x26/x27
    mov x27, #0
    mov x28, #0                     // default kept?
    cbz x0, 10f
    mov x1, x21
    bl _cm_resolve_default
    str x0, [sp, #16]
    str x1, [sp, #24]
    str x2, [sp, #32]
    bl _val_truthy
    mov x28, x0
    ldr x0, [sp, #16]
    ldr x1, [sp, #24]
    ldr x2, [sp, #32]
    bl _val_to_str
    mov x26, x0
    mov x27, x1
    ldr x9, [sp, #16]               // a string default gets its ';'
    cmp x9, #V_STR
    b.ne 10f
    cbz x25, 10f
    cbz x27, 10f
    mov x0, x26
    mov x1, x27
    bl Lmerge_finish
    mov x26, x0
    mov x27, x1
10: ldr x0, [x24, #ENT_VAL + SLOT_T]
    ldr x1, [x24, #ENT_VAL + SLOT_A]
    ldr x2, [x24, #ENT_VAL + SLOT_B]
    str x0, [sp, #16]
    str x1, [sp, #24]
    str x2, [sp, #32]
    bl _val_to_str
    str x0, [sp, #40]
    str x1, [sp, #48]
    cbz x25, 11f
    bl Lmerge_finish                // style values always end in ';'
    str x0, [sp, #40]
    str x1, [sp, #48]
    mov x9, #1
    str x9, [sp, #56]               // ... and are then non-empty
    b 12f
11: ldr x0, [sp, #16]
    ldr x1, [sp, #24]
    ldr x2, [sp, #32]
    bl _val_truthy
    str x0, [sp, #56]               // value kept?
12: LDG x9, _res_len
    str x9, [sp, #16]               // build the joined string
    cbz x28, 13f
    mov x0, x26
    mov x1, x27
    bl _echo
13: ldr x9, [sp, #56]
    cbz x9, 15f
    cbz x28, 14f
    mov x0, x26                     // array_unique
    ldr x1, [sp, #40]
    ldr x2, [sp, #48]
    cmp x27, x2
    b.ne 131f
    mov x2, x27
    bl _mem_eq
    cbnz x0, 15f
131: LSTR x0, " "
    mov x1, #1
    bl _echo
14: ldr x0, [sp, #40]
    ldr x1, [sp, #48]
    bl _echo
15: ldr x0, [sp, #16]
    bl _capture_from
    mov x4, x1
    mov x3, x0
    ldr x0, [sp, #0]
    mov x9, x24
    ldr x1, [x9, #ENT_KEY + SLOT_T]
    ldr x2, [x9, #ENT_KEY + SLOT_A]
    str x3, [sp, #40]
    str x4, [sp, #48]
    ldr x3, [x9, #ENT_KEY + SLOT_B]
    bl _arr_slot
    mov x1, #V_STR
    ldr x2, [sp, #40]
    ldr x3, [sp, #48]
    bl _cm_store
    b 6b
20: mov x0, #8                      // array_merge(defaults, appendables + others)
    bl _arr_new
    mov x26, x0
    mov x23, #0
21: ldr x9, [x22, #ARR_COUNT]
    cmp x23, x9
    b.hs 23f
    ENTRY x24, x22, x23
    add x23, x23, #1
    add x0, x24, #ENT_VAL
    mov x1, x21
    bl _cm_resolve_default
    str x0, [sp, #16]
    str x1, [sp, #24]
    str x2, [sp, #32]
    ldr x1, [x24, #ENT_KEY + SLOT_T]
    ldr x2, [x24, #ENT_KEY + SLOT_A]
    ldr x3, [x24, #ENT_KEY + SLOT_B]
    mov x0, x26
    bl _arr_slot
    ldr x1, [sp, #16]
    ldr x2, [sp, #24]
    ldr x3, [sp, #32]
    bl _cm_store
    b 21b
23: ldr x0, [sp, #0]
    mov x1, x26
    bl Lmerge_into
    ldr x0, [sp, #8]
    mov x1, x26
    bl Lmerge_into
    mov x0, x26
    LEAVE_SP

// (ptr, len) Str::finish(s, ';')
Lmerge_finish:
    cbz x1, 1f
    sub x9, x1, #1
    ldrb w9, [x0, x9]
    cmp w9, #59
    b.ne 1f
    ret
1:  LSTR x2, ";"
    mov x3, #1
    b _cm_concat

// copy every entry of ARR x0 into ARR x1
Lmerge_into:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    mov x19, x0
    mov x20, x1
    mov x21, #0
1:  ldr x9, [x19, #ARR_COUNT]
    cmp x21, x9
    b.hs 9f
    ENTRY x22, x19, x21
    add x21, x21, #1
    mov x0, x20
    mov x1, x22
    bl _cm_set_entry
    b 1b
9:  ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// (t, a, b) Lbag_result(ARR) — a new bag value
Lbag_result:
    mov x2, x0
    mov x0, #V_OBJECT
    mov x1, #OBJ_ATTRS
    ret

// ARR _cm_keys_of(argv, argc) — the keys argument: an array's values, or
// the arguments themselves (Arr::wrap / func_get_args)
FN _cm_keys_of
    ENTER
    mov x19, x0
    mov x20, x1
    cbz x20, 5f
    ldr x9, [x19, #SLOT_T]
    cmp x9, #V_ARRAY
    b.ne 5f
    ldr x0, [x19, #SLOT_A]
    LEAVE
5:  mov x0, #8
    bl _arr_new
    mov x21, x0
    mov x22, #0
6:  cmp x22, x20
    b.hs 8f
    mov x0, x21
    bl _arr_push
    mov x9, #SLOT_SIZE
    madd x9, x22, x9, x19
    ldr x1, [x9, #SLOT_T]
    ldr x2, [x9, #SLOT_A]
    ldr x3, [x9, #SLOT_B]
    bl _cm_store
    add x22, x22, #1
    b 6b
8:  mov x0, x21
    LEAVE

// bool _cm_in_values(ARR, entry) — the entry's key equals one of the ARR's
// values (as strings)
FN _cm_in_values
    ENTER
    mov x19, x0
    mov x0, x1
    bl _cm_key_str
    mov x20, x0
    mov x21, x1
    mov x22, #0
1:  ldr x9, [x19, #ARR_COUNT]
    cmp x22, x9
    b.hs 8f
    ENTRY x23, x19, x22
    add x22, x22, #1
    ldr x0, [x23, #ENT_VAL + SLOT_T]
    ldr x1, [x23, #ENT_VAL + SLOT_A]
    ldr x2, [x23, #ENT_VAL + SLOT_B]
    bl _val_to_str
    cmp x1, x21
    b.ne 1b
    mov x1, x20
    mov x2, x21
    bl _mem_eq
    cbz x0, 1b
    mov x0, #1
    LEAVE
8:  mov x0, #0
    LEAVE

// bool _cm_starts_any(ARR needles, entry) — Str::startsWith(key, needles)
FN _cm_starts_any
    ENTER
    mov x19, x0
    mov x0, x1
    bl _cm_key_str
    mov x20, x0
    mov x21, x1
    mov x22, #0
1:  ldr x9, [x19, #ARR_COUNT]
    cmp x22, x9
    b.hs 8f
    ENTRY x23, x19, x22
    add x22, x22, #1
    ldr x0, [x23, #ENT_VAL + SLOT_T]
    ldr x1, [x23, #ENT_VAL + SLOT_A]
    ldr x2, [x23, #ENT_VAL + SLOT_B]
    bl _val_to_str
    cbz x1, 1b                      // "" never matches
    cmp x1, x21
    b.hi 1b
    mov x2, x1
    mov x1, x0
    mov x0, x20
    bl _mem_eq
    cbz x0, 1b
    mov x0, #1
    LEAVE
8:  mov x0, #0
    LEAVE

// (t, a, b) _cm_filter(recv, argv, argc, mode) — a new bag with the entries
// that pass: 0 only(keys), 1 except(keys), 2 whereStartsWith, 3 whereDoesntStartWith
FN _cm_filter
    ENTER
    ldr x19, [x0, #SLOT_B]          // bag
    mov x20, x3
    mov x0, x1
    mov x1, x2
    bl _cm_keys_of
    mov x21, x0
    mov x0, #8
    bl _arr_new
    mov x22, x0
    mov x23, #0
1:  ldr x9, [x19, #ARR_COUNT]
    cmp x23, x9
    b.hs 8f
    ENTRY x24, x19, x23
    add x23, x23, #1
    mov x0, x21
    mov x1, x24
    cmp x20, #2
    b.hs 2f
    bl _cm_in_values
    b 3f
2:  bl _cm_starts_any
3:  and x9, x20, #1                 // modes 1 and 3 negate
    eor x0, x0, x9
    cbz x0, 1b
    mov x0, x22
    mov x1, x24
    bl _cm_set_entry
    b 1b
8:  mov x0, x22
    bl Lbag_result
    LEAVE

// --- methods: (t, a, b) handler(recv_slot, argv, argc) -----------------------
FN _am_only
    mov x3, #0
    b _cm_filter
FN _am_except
    mov x3, #1
    b _cm_filter
FN _am_where_starts_with
    mov x3, #2
    b _cm_filter
FN _am_where_doesnt_start_with
    mov x3, #3
    b _cm_filter

// $attributes->merge(array $defaults = [], $escape = true)
FN _am_merge
    ENTER
    ldr x19, [x0, #SLOT_B]
    mov x20, #0                     // defaults
    mov x21, #1                     // escape
    cbz x2, 2f
    ldr x9, [x1, #SLOT_T]
    cmp x9, #V_ARRAY
    b.ne 1f
    ldr x20, [x1, #SLOT_A]
1:  cmp x2, #2
    b.lo 2f
    ldr x0, [x1, #SLOT_SIZE + SLOT_T]
    ldr x9, [x1, #SLOT_SIZE + SLOT_B]
    ldr x1, [x1, #SLOT_SIZE + SLOT_A]
    mov x2, x9
    bl _val_truthy
    mov x21, x0
2:  mov x0, x19
    mov x1, x20
    mov x2, x21
    bl _attrs_merge
    bl Lbag_result
    LEAVE

// $attributes->class($list) / ->style($list): merge([name => css])
FN _am_class
    mov x3, #0
    b Lam_css
FN _am_style
    mov x3, #1
Lam_css:
    ENTER
    ldr x19, [x0, #SLOT_B]
    mov x20, x3
    mov x0, #V_NULL
    mov x9, #0
    mov x10, #0
    cbz x2, 1f
    ldr x0, [x1, #SLOT_T]
    ldr x9, [x1, #SLOT_A]
    ldr x10, [x1, #SLOT_B]
1:  mov x1, x9
    mov x2, x10
    mov x3, x20
    bl _cm_css
    mov x21, x0
    mov x22, x1
    mov x0, #1
    bl _arr_new
    mov x23, x0
    mov x3, #V_STR
    mov x4, x21
    mov x5, x22
    LSTR x1, "class"
    cbz x20, 2f
    LSTR x1, "style"
2:  mov x2, #5
    bl _cm_set
    mov x0, x19
    mov x1, x23
    mov x2, #1
    bl _attrs_merge
    bl Lbag_result
    LEAVE

// $attributes->has(...$keys) / ->hasAny(...$keys)
FN _am_has
    mov x3, #0
    b Lam_has
FN _am_has_any
    mov x3, #1
Lam_has:
    ENTER
    ldr x19, [x0, #SLOT_B]
    mov x20, x3
    mov x0, x1
    mov x1, x2
    bl _cm_keys_of
    mov x21, x0
    mov x22, #0
1:  ldr x9, [x21, #ARR_COUNT]
    cmp x22, x9
    b.hs 7f
    ENTRY x23, x21, x22
    add x22, x22, #1
    ldr x1, [x23, #ENT_VAL + SLOT_T]
    ldr x2, [x23, #ENT_VAL + SLOT_A]
    ldr x3, [x23, #ENT_VAL + SLOT_B]
    mov x0, x19
    bl _arr_find
    cmp x0, #0
    cset x0, ne
    cmp x0, x20                     // has: stop at a miss; hasAny: at a hit
    b.eq 8f
    b 1b
7:  eor x0, x20, #1                 // all checked: has => true, hasAny => false
8:  mov x1, x0
    mov x0, #V_BOOL
    mov x2, #0
    LEAVE

// $attributes->get($key, $default = null)
FN _am_get
    ENTER
    ldr x19, [x0, #SLOT_B]
    mov x20, x1
    mov x21, x2
    cbz x21, 8f
    ldr x1, [x20, #SLOT_T]
    ldr x2, [x20, #SLOT_A]
    ldr x3, [x20, #SLOT_B]
    mov x0, x19
    bl _arr_find
    cbz x0, 7f
    ldr x9, [x0, #SLOT_T]           // ?? : null counts as missing
    cmp x9, #V_NULL
    b.eq 7f
    ldr x1, [x0, #SLOT_A]
    ldr x2, [x0, #SLOT_B]
    mov x0, x9
    LEAVE
7:  cmp x21, #2
    b.lo 8f
    ldr x0, [x20, #SLOT_SIZE + SLOT_T]
    ldr x1, [x20, #SLOT_SIZE + SLOT_A]
    ldr x2, [x20, #SLOT_SIZE + SLOT_B]
    LEAVE
8:  mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
    LEAVE

// $attributes->first($default = null)
FN _am_first
    ldr x9, [x0, #SLOT_B]
    ldr x10, [x9, #ARR_COUNT]
    cbz x10, 1f
    ldr x9, [x9, #ARR_ENTRIES]
    ldr x0, [x9, #ENT_VAL + SLOT_T]
    ldr x1, [x9, #ENT_VAL + SLOT_A]
    ldr x2, [x9, #ENT_VAL + SLOT_B]
    ret
1:  cbz x2, 2f
    ldr x0, [x1, #SLOT_T]
    ldr x2, [x1, #SLOT_B]
    ldr x1, [x1, #SLOT_A]
    ret
2:  mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
    ret

// $attributes->prepends($value) — an AppendableAttributeValue
FN _am_prepends
    ENTER
    mov x19, x1
    mov x20, x2
    mov x0, #SLOT_SIZE
    bl _arena_alloc
    cbz x0, 8f
    mov x21, x0
    stp xzr, xzr, [x0]
    str xzr, [x0, #16]
    cbz x20, 1f
    ldr x1, [x19, #SLOT_T]
    ldr x2, [x19, #SLOT_A]
    ldr x3, [x19, #SLOT_B]
    bl _cm_store
1:  mov x0, #V_OBJECT
    mov x1, #OBJ_APPEND
    mov x2, x21
    LEAVE
8:  mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
    LEAVE

// $attributes->isEmpty() / ->isNotEmpty(): trim((string) $this) === ''
FN _am_is_empty
    mov x3, #1
    b Lam_empty
FN _am_is_not_empty
    mov x3, #0
Lam_empty:
    ENTER
    mov x19, x3
    ldr x0, [x0, #SLOT_B]
    bl _attrs_to_str
    cmp x1, #0
    cset x1, eq
    eor x1, x1, x19
    eor x1, x1, #1
    mov x0, #V_BOOL
    mov x2, #0
    LEAVE

// $attributes->toHtml() — the string form, as a plain string
FN _am_to_html
    ENTER
    ldr x0, [x0, #SLOT_B]
    bl _attrs_to_str
    mov x2, x1
    mov x1, x0
    mov x0, #V_STR
    LEAVE

// $attributes->all() / ->getAttributes() — the array
FN _am_all
    ENTER
    ldr x0, [x0, #SLOT_B]
    bl _arr_clone
    mov x1, x0
    mov x0, #V_ARRAY
    mov x2, #0
    LEAVE

// --- slots (OBJ_SLOT) -----------------------------------------------------------
// $slot->isEmpty() / ->isNotEmpty() / ->toHtml()
FN _sm_is_empty
    ldr x9, [x0, #SLOT_B]
    ldr x9, [x9, #CSLOT_LEN]
    cmp x9, #0
    cset x1, eq
    b 1f
FN _sm_is_not_empty
    ldr x9, [x0, #SLOT_B]
    ldr x9, [x9, #CSLOT_LEN]
    cmp x9, #0
    cset x1, ne
1:  mov x0, #V_BOOL
    mov x2, #0
    ret
FN _sm_to_html
    ldr x9, [x0, #SLOT_B]
    ldp x1, x2, [x9, #CSLOT_PTR]
    mov x0, #V_STR
    ret

// $slot->attributes — property getter (instance = CSLOT*)
FN _sp_attributes
    ldr x2, [x0, #CSLOT_ATTRS]
    mov x0, #V_OBJECT
    mov x1, #OBJ_ATTRS
    ret

// ---------------------------------------------------------------------------
//  Rendering a component
// ---------------------------------------------------------------------------
// cursor _comp_tag(at, end) — the renderer met a '<': render the component
// or slot tag there and return where to continue, or 0 if it is not one
FN _comp_tag
    ENTER
    mov x19, x0
    mov x20, x1
    bl _comp_tag_at
    cmp x0, #TK_OPEN
    b.eq 1f
    cmp x0, #TK_SELF
    b.eq 1f
    cmp x0, #TK_SLOT
    b.eq 2f
    mov x0, #0
    LEAVE
1:  mov x0, x19
    mov x1, x20
    bl _comp_component
    LEAVE
2:  mov x0, x19
    mov x1, x20
    bl _comp_slot
    LEAVE

// entry|0 _cm_registry(name_ptr, name_len) — a class component
FN _cm_registry
    ENTER
    mov x19, x0
    mov x20, x1
    LA x21, _blade_components
1:  ldr x2, [x21]
    cbz x2, 8f
    mov x0, x19
    mov x1, x20
    bl _slice_eq_cstr
    cbnz x0, 9f
    add x21, x21, #24
    b 1b
8:  mov x21, #0
9:  mov x0, x21
    LEAVE

// bool _cm_in_list(list_cstr, ptr, len) — ptr..len is one of the
// comma-separated names
FN _cm_in_list
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
1:  ldrb w9, [x19]
    cbz w9, 8f
    mov x22, x19                    // one name
2:  ldrb w9, [x22]
    cbz w9, 3f
    cmp w9, #44
    b.eq 3f
    add x22, x22, #1
    b 2b
3:  sub x9, x22, x19
    cmp x9, x21
    b.ne 4f
    mov x0, x19
    mov x1, x20
    mov x2, x21
    bl _mem_eq
    cbnz x0, 9f
4:  ldrb w9, [x22]
    mov x19, x22
    cbz w9, 8f
    add x19, x19, #1
    b 1b
8:  mov x0, #0
9:  LEAVE

// (ptr, len) _cm_anon_view(name_ptr, name_len) — an anonymous component's
// view: components/<name>, then <name>/index, then <name>/<last segment>
FN _cm_anon_view
    ENTER
    mov x19, x0
    mov x20, x1
    LSTR x0, "components."
    mov x1, #11
    mov x2, x19
    mov x3, x20
    bl _cm_concat
    mov x21, x0
    mov x22, x1
    bl _view_load
    cbnz x0, 9f
    mov x0, x21
    mov x1, x22
    LSTR x2, ".index"
    mov x3, #6
    bl _cm_concat
    bl _view_load
    cbnz x0, 9f
    mov x23, x20                    // the last '.' segment
1:  cbz x23, 2f
    sub x9, x23, #1
    ldrb w9, [x19, x9]
    cmp w9, #46
    b.eq 2f
    sub x23, x23, #1
    b 1b
2:  mov x0, x21
    mov x1, x22
    LSTR x2, "."
    mov x3, #1
    bl _cm_concat
    add x2, x19, x23
    sub x3, x20, x23
    bl _cm_concat
    bl _view_load
9:  LEAVE

// void _cm_report(msg_cstr, name_ptr, name_len) — "Blade: <msg> [name]." on stderr
FN _cm_report
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x0, #2
    LSTR x1, "Blade: "
    mov x2, #7
    bl _write_all
    mov x0, x19
    bl _str_len
    mov x2, x0
    mov x1, x19
    mov x0, #2
    bl _write_all
    mov x0, #2
    LSTR x1, " ["
    mov x2, #2
    bl _write_all
    mov x0, #2
    mov x1, x20
    mov x2, x21
    bl _write_all
    mov x0, #2
    LSTR x1, "].\n"
    mov x2, #3
    bl _write_all
    LEAVE

// (data, bag) _cm_build(list, count, params_cstr|0, all_bound) — evaluate
// a tag's attributes in the current scope. Anonymous components (params 0)
// get every attribute as data (camelCase keys) and in the bag; a class
// component's constructor parameters are data only, the rest bag only.
// Bound values are sanitized in the bag (all of them when all_bound).
FN _cm_build
    ENTER
    sub sp, sp, #48
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x0, #8
    bl _arr_new
    mov x23, x0                     // data
    mov x0, #8
    bl _arr_new
    mov x24, x0                     // bag
    mov x25, #0
1:  cmp x25, x20
    b.hs 20f
    mov x9, #AT_SIZE
    madd x26, x25, x9, x19
    add x25, x25, #1
    ldr x9, [x26, #AT_KIND]
    cmp x9, #AK_SKIP
    b.eq 1b
    mov x0, x26
    bl _cm_value
    str x0, [sp, #0]
    str x1, [sp, #8]
    str x2, [sp, #16]
    ldp x0, x1, [x26, #AT_NAME]
    bl _cm_camel
    str x0, [sp, #24]
    str x1, [sp, #32]
    mov x27, #1                     // to data?
    cbz x21, 2f
    mov x2, x1
    mov x1, x0
    mov x0, x21
    bl _cm_in_list
    mov x27, x0
2:  cbz x27, 3f
    mov x0, x23
    ldr x1, [sp, #24]
    ldr x2, [sp, #32]
    ldr x3, [sp, #0]
    ldr x4, [sp, #8]
    ldr x5, [sp, #16]
    bl _cm_set
    cbnz x21, 1b                    // class component: data only
3:  ldr x0, [sp, #0]
    ldr x1, [sp, #8]
    ldr x2, [sp, #16]
    cbnz x22, 4f
    ldr x9, [x26, #AT_KIND]
    cmp x9, #AK_STATIC
    b.eq 5f
    cmp x9, #AK_BOOL
    b.eq 5f
4:  bl _cm_sanitize
5:  mov x3, x0
    mov x4, x1
    mov x5, x2
    ldp x1, x2, [x26, #AT_NAME]
    mov x0, x24
    bl _cm_set
    b 1b
20: // {{ $attributes }} forwarded: the parent bag merged with ours
    mov x0, x24
    LSTR x1, "attributes"
    mov x2, #10
    bl _cm_find
    cbz x0, 29f
    ldr x9, [x0, #SLOT_T]
    ldr x10, [x0, #SLOT_A]
    cmp x9, #V_OBJECT
    b.ne 29f
    cmp x10, #OBJ_ATTRS
    b.ne 29f
    ldr x26, [x0, #SLOT_B]          // the parent bag
    mov x0, #8
    bl _arr_new
    mov x27, x0                     // ours, without "attributes"
    mov x25, #0
21: ldr x9, [x24, #ARR_COUNT]
    cmp x25, x9
    b.hs 22f
    ENTRY x28, x24, x25
    add x25, x25, #1
    mov x0, x28
    LSTR x1, "attributes"
    bl _cm_key_is
    cbnz x0, 21b
    mov x0, x27
    mov x1, x28
    bl _cm_set_entry
    b 21b
22: mov x0, x26
    mov x1, x27
    mov x2, #0
    bl _attrs_merge
    mov x24, x0
29: mov x0, x23
    mov x1, x24
    LEAVE_SP

// CSLOT* _cm_new_slot(ptr, len, attrs ARR|0)
FN _cm_new_slot
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    cbnz x21, 1f
    mov x0, #1
    bl _arr_new
    mov x21, x0
1:  mov x0, #CSLOT_SIZE
    bl _arena_alloc
    cbz x0, 9f
    stp x19, x20, [x0, #CSLOT_PTR]
    str x21, [x0, #CSLOT_ATTRS]
9:  LEAVE

// (ptr, len) _cm_render_body(ptr, len) — render a tag's body and take the
// output, trimmed (ob_start() ... trim(ob_get_clean()))
FN _cm_render_body
    ENTER
    LDG x19, _res_len
    bl _render
    mov x0, x19
    bl _capture_from
    bl _trim
    LEAVE

// cursor _comp_component(at, end) — <x-name ...> ... </x-name> or <x-name/>
FN _comp_component
    ENTER
    sub sp, sp, #112
    mov x19, x0
    mov x20, x1
    LA x9, _ctag
    ldr x10, [x9, #TG_KIND]
    ldp x21, x22, [x9, #TG_NAME]
    ldp x23, x24, [x9, #TG_ATTRS]
    ldr x27, [x9, #TG_AFTER]
    mov x25, #0                     // body
    mov x26, #0
    str x27, [sp, #96]              // end of the tag (for _last_tag_end)
    cmp x10, #TK_SELF
    b.eq 2f
    mov x0, x27                     // the matching closing tag
    mov x1, x20
    bl _comp_find_close
    cbz x0, 90f
    mov x25, x27
    sub x26, x0, x27
    mov x27, x1
    str x27, [sp, #96]
    add x1, x25, x26                // "?>" eats the newline after the tag
    mov x0, x25
    bl _skip_nl
    add x26, x25, x26
    sub x26, x26, x0
    mov x25, x0
2:  mov x0, x23
    mov x1, x24
    bl _comp_parse_attrs
    mov x28, x0
    str x1, [sp, #0]                // count
    str xzr, [sp, #80]              // all bound (dynamic)
    str xzr, [sp, #24]              // registry entry
    str xzr, [sp, #32]              // view
    str xzr, [sp, #40]
    mov x0, x21
    mov x1, x22
    LSTR x2, "dynamic-component"
    bl _slice_eq_cstr
    cbz x0, 4f
    mov x23, #0                     // <x-dynamic-component component="...">
3:  ldr x9, [sp, #0]
    cmp x23, x9
    b.hs 85f
    mov x9, #AT_SIZE
    madd x24, x23, x9, x28
    add x23, x23, #1
    ldp x0, x1, [x24, #AT_NAME]
    LSTR x2, "component"
    bl _slice_eq_cstr
    cbz x0, 3b
    mov x0, x24
    bl _cm_value
    bl _val_to_str
    mov x21, x0
    mov x22, x1
    mov x9, #AK_SKIP
    str x9, [x24, #AT_KIND]
    mov x9, #1
    str x9, [sp, #80]
4:  mov x0, x21                     // a class, or an anonymous view?
    mov x1, x22
    bl _cm_registry
    str x0, [sp, #24]
    cbnz x0, 5f
    mov x0, x21
    mov x1, x22
    bl _cm_anon_view
    str x0, [sp, #32]
    str x1, [sp, #40]
    cbz x0, 85f
5:  mov x0, x28                     // the attributes, in the parent's scope
    ldr x1, [sp, #0]
    ldr x2, [sp, #24]
    cbz x2, 6f
    ldr x2, [x2, #16]               // constructor parameters
6:  ldr x3, [sp, #80]
    bl _cm_build
    str x0, [sp, #8]                // data
    str x1, [sp, #16]               // bag
    bl _cm_push                     // startComponent()
    mov x0, #0                      // the default slot: the rendered body
    mov x1, #0
    cbz x25, 7f
    mov x0, x25
    mov x1, x26
    bl _cm_render_body
7:  mov x2, #0
    bl _cm_new_slot
    str x0, [sp, #56]
    bl _cm_pop                      // renderComponent()
    str x0, [sp, #48]               // named slots
    ldr x0, [sp, #8]
    bl _cm_cur_push
    bl _view_frame_push_isolated
    str x0, [sp, #64]
    str x1, [sp, #72]
    ldr x9, [sp, #24]
    cbz x9, 10f
    ldr x9, [x9, #8]                // class: the handler binds its properties
    ldr x0, [sp, #8]                // and names its view
    blr x9
    mov x23, x0
    LSTR x0, "componentName"
    mov x1, #13
    mov x2, #V_STR
    mov x3, x21
    mov x4, x22
    bl _cm_bind
    cbz x23, 12f                    // shouldRender() false
    mov x0, x23
    bl _str_len
    mov x1, x0
    mov x0, x23
    bl _view_load
    str x0, [sp, #32]
    str x1, [sp, #40]
    cbnz x0, 12f
    LSTR x0, "View not found for component"
    mov x1, x21
    mov x2, x22
    bl _cm_report
    b 12f
10: ldr x0, [sp, #8]                // anonymous: forwarded attributes,
    LSTR x1, "attributes"           // then the data, as variables
    mov x2, #10
    bl _cm_find
    cbz x0, 11f
    ldr x9, [x0, #SLOT_T]
    ldr x10, [x0, #SLOT_A]
    cmp x9, #V_OBJECT
    b.ne 11f
    cmp x10, #OBJ_ATTRS
    b.ne 11f
    ldr x0, [x0, #SLOT_B]
    bl _cm_bind_arr
11: ldr x0, [sp, #8]
    bl _cm_bind_arr
12: LSTR x0, "attributes"
    mov x1, #10
    mov x2, #V_OBJECT
    mov x3, #OBJ_ATTRS
    ldr x4, [sp, #16]
    bl _cm_bind
    LSTR x0, "slot"
    mov x1, #4
    mov x2, #V_OBJECT
    mov x3, #OBJ_SLOT
    ldr x4, [sp, #56]
    bl _cm_bind
    ldr x0, [sp, #48]
    bl _cm_bind_arr
    ldr x0, [sp, #32]
    cbz x0, 13f
    ldr x1, [sp, #40]
    bl _render_file
13: ldr x0, [sp, #64]
    ldr x1, [sp, #72]
    bl _view_frame_pop_isolated
    bl _cm_cur_pop
    b 80f
85: LSTR x0, "Unable to locate a class or view for component"
    mov x1, x21
    mov x2, x22
    bl _cm_report
80: ldr x0, [sp, #96]
    STG x0, _last_tag_end, x9
    mov x1, x20
    bl _skip_nl
    LEAVE_SP
90: mov x0, #0
    LEAVE_SP

// cursor _comp_slot(at, end) — <x-slot:name ...> or <x-slot name="..."> in a
// component's body: rendered now, handed to the component
FN _comp_slot
    ENTER
    sub sp, sp, #48
    mov x19, x0
    mov x20, x1
    LA x9, _ctag
    ldp x21, x22, [x9, #TG_NAME]
    ldp x23, x24, [x9, #TG_ATTRS]
    ldr x25, [x9, #TG_AFTER]
    mov x0, x25
    mov x1, x20
    bl _comp_find_close
    cbz x0, 90f
    mov x26, x0                     // contents end
    mov x27, x1                     // after </x-slot>
    mov x0, x23
    mov x1, x24
    bl _comp_parse_attrs
    mov x28, x0
    str x1, [sp, #0]
    LSTR x9, "slot"                 // the slot's name
    mov x10, #4
    str x9, [sp, #8]
    str x10, [sp, #16]
    cmp x22, #5
    b.lo 3f
    add x0, x21, #5                 // <x-slot:name>: kebab-case => camelCase
    sub x1, x22, #5
    str x0, [sp, #8]
    str x1, [sp, #16]
    mov x2, #45
    bl Lslot_has_dash
    cbz x0, 5f
    ldr x0, [sp, #8]
    ldr x1, [sp, #16]
    bl _cm_camel
    str x0, [sp, #8]
    str x1, [sp, #16]
    b 5f
3:  mov x23, #0                     // name="..." / :name="..."
4:  ldr x9, [sp, #0]
    cmp x23, x9
    b.hs 5f
    mov x9, #AT_SIZE
    madd x24, x23, x9, x28
    add x23, x23, #1
    ldp x0, x1, [x24, #AT_NAME]
    LSTR x2, "name"
    bl _slice_eq_cstr
    cbz x0, 4b
    ldr x9, [x24, #AT_KIND]
    cmp x9, #AK_BOOL
    b.eq 4b
    mov x0, x24
    bl _cm_value
    bl _val_to_str
    str x0, [sp, #8]
    str x1, [sp, #16]
    mov x9, #AK_SKIP
    str x9, [x24, #AT_KIND]
5:  mov x0, x28                     // its attributes
    ldr x1, [sp, #0]
    mov x2, #0
    mov x3, #0
    bl _cm_build
    str x1, [sp, #24]
    LSTR x0, " "                    // " @slot(...) "
    mov x1, #1
    bl _echo
    mov x0, x25
    sub x1, x26, x25
    bl _cm_render_body
    ldr x2, [sp, #24]
    bl _cm_new_slot
    mov x23, x0
    LDG x9, _comp_top               // into the innermost component's slots
    cbz x9, 8f
    cmp x9, #MAX_COMP
    b.hi 8f
    sub x9, x9, #1
    LA x10, _comp_stack
    add x24, x10, x9, lsl #4
    ldr x0, [x24, #CE_SLOTS]
    cbnz x0, 6f
    mov x0, #4
    bl _arr_new
    str x0, [x24, #CE_SLOTS]
6:  ldr x1, [sp, #8]
    ldr x2, [sp, #16]
    mov x3, #V_OBJECT
    mov x4, #OBJ_SLOT
    mov x5, x23
    bl _cm_set
8:  STG x27, _last_tag_end, x9
    mov x0, x27
    mov x1, x20
    bl _skip_nl
    LEAVE_SP
90: mov x0, #0
    LEAVE_SP

// bool Lslot_has_dash(ptr, len, c)
Lslot_has_dash:
    cbz x1, 8f
    ldrb w9, [x0], #1
    sub x1, x1, #1
    cmp w9, w2
    b.ne Lslot_has_dash
    mov x0, #1
    ret
8:  mov x0, #0
    ret

// --- the component stacks ---------------------------------------------------
// void _cm_push(data) — a component whose body renders next
FN _cm_push
    LDG x9, _comp_top
    cmp x9, #MAX_COMP
    b.hs 9f
    LA x10, _comp_stack
    add x10, x10, x9, lsl #4
    str x0, [x10, #CE_DATA]
    str xzr, [x10, #CE_SLOTS]
9:  add x9, x9, #1
    STG x9, _comp_top, x10
    ret

// slots|0 _cm_pop()
FN _cm_pop
    LDG x9, _comp_top
    mov x0, #0
    cbz x9, 9f
    sub x9, x9, #1
    STG x9, _comp_top, x10
    cmp x9, #MAX_COMP
    b.hs 9f
    LA x10, _comp_stack
    add x10, x10, x9, lsl #4
    ldr x0, [x10, #CE_SLOTS]
9:  ret

// void _cm_cur_push(data) / _cm_cur_pop() — components whose view renders
FN _cm_cur_push
    LDG x9, _comp_cur_top
    cmp x9, #MAX_COMP
    b.hs 9f
    LA x10, _comp_cur
    str x0, [x10, x9, lsl #3]
9:  add x9, x9, #1
    STG x9, _comp_cur_top, x10
    ret
FN _cm_cur_pop
    LDG x9, _comp_cur_top
    cbz x9, 9f
    sub x9, x9, #1
    STG x9, _comp_cur_top, x10
9:  ret

// slot|0 _cm_consume(key_ptr, key_len) — getConsumableComponentData(): the
// rendering components' data (innermost first), then the enclosing
// components that are still collecting their bodies
FN _cm_consume
    ENTER
    mov x19, x0
    mov x20, x1
    LDG x21, _comp_cur_top
    cmp x21, #MAX_COMP
    b.ls 1f
    mov x21, #MAX_COMP
1:  cbz x21, 3f
    sub x21, x21, #1
    LA x9, _comp_cur
    ldr x0, [x9, x21, lsl #3]
    mov x1, x19
    mov x2, x20
    bl _cm_find
    cbnz x0, 9f
    b 1b
3:  LDG x21, _comp_top
    cmp x21, #MAX_COMP
    b.ls 4f
    mov x21, #MAX_COMP
4:  cbz x21, 8f
    sub x21, x21, #1
    LA x9, _comp_stack
    add x9, x9, x21, lsl #4
    ldr x0, [x9, #CE_DATA]
    mov x1, x19
    mov x2, x20
    bl _cm_find
    cbnz x0, 9f
    b 4b
8:  mov x0, #0
9:  LEAVE

// ---------------------------------------------------------------------------
//  @props / @aware (cursor handler(at, end), the directive in _dir_tok)
// ---------------------------------------------------------------------------
// bool _cm_unset_slot(slot) — null or undefined
_cm_is_unset:
    ldr x9, [x0, #SLOT_T]
    cmp x9, #V_NULL
    b.eq 1f
    cmn x9, #1
    b.eq 1f
    mov x0, #0
    ret
1:  mov x0, #1
    ret

// @props(['type' => 'info', 'message']) — declared props become variables
// (attributes first, then the defaults) and leave $attributes; whatever
// stays in $attributes is no longer a variable
FN _bd_props
    ENTER
    sub sp, sp, #32
    mov x20, x1
    LA x9, _dir_tok
    ldr x0, [x9, #DT_ARGS]
    ldr x1, [x9, #DT_ALEN]
    cbz x0, 99f
    bl _blade_eval
    cmp x0, #V_ARRAY
    b.ne 99f
    mov x19, x1                     // the props
    LSTR x0, "attributes"           // $attributes ??= new ComponentAttributeBag
    mov x1, #10
    bl _var_find
    mov x21, #0
    cbz x0, 1f
    ldr x9, [x0, #SLOT_T]
    ldr x10, [x0, #SLOT_A]
    cmp x9, #V_OBJECT
    b.ne 1f
    cmp x10, #OBJ_ATTRS
    b.ne 1f
    ldr x21, [x0, #SLOT_B]
1:  cbnz x21, 2f
    mov x0, #1
    bl _arr_new
    mov x21, x0
2:  mov x0, #8                      // the prop names, and their kebab-case
    bl _arr_new
    mov x22, x0
    mov x23, #0
3:  ldr x9, [x19, #ARR_COUNT]
    cmp x23, x9
    b.hs 5f
    ENTRY x24, x19, x23
    add x23, x23, #1
    ldr x9, [x24, #ENT_KEY + SLOT_T]
    cmp x9, #V_INT
    b.ne 4f
    ldr x0, [x24, #ENT_VAL + SLOT_T]
    ldr x1, [x24, #ENT_VAL + SLOT_A]
    ldr x2, [x24, #ENT_VAL + SLOT_B]
    bl _val_to_str
    b 41f
4:  mov x0, x24
    bl _cm_key_str
41: str x0, [sp, #0]
    str x1, [sp, #8]
    mov x0, x22
    bl _arr_push
    mov x1, #V_STR
    ldr x2, [sp, #0]
    ldr x3, [sp, #8]
    bl _cm_store
    ldr x0, [sp, #0]
    ldr x1, [sp, #8]
    bl _cm_kebab
    str x0, [sp, #0]
    str x1, [sp, #8]
    mov x0, x22
    bl _arr_push
    mov x1, #V_STR
    ldr x2, [sp, #0]
    ldr x3, [sp, #8]
    bl _cm_store
    b 3b
5:  mov x0, #8                      // split the bag
    bl _arr_new
    mov x25, x0                     // the remaining attributes
    mov x23, #0
6:  ldr x9, [x21, #ARR_COUNT]
    cmp x23, x9
    b.hs 8f
    ENTRY x24, x21, x23
    add x23, x23, #1
    mov x0, x22
    mov x1, x24
    bl _cm_in_values
    cbnz x0, 7f
    mov x0, x25
    mov x1, x24
    bl _cm_set_entry
    b 6b
7:  mov x0, x24                     // $$key = $$key ?? $value
    bl _cm_key_str
    bl _var_slot
    mov x26, x0
    bl _cm_is_unset
    cbz x0, 6b
    mov x0, x26
    ldr x1, [x24, #ENT_VAL + SLOT_T]
    ldr x2, [x24, #ENT_VAL + SLOT_A]
    ldr x3, [x24, #ENT_VAL + SLOT_B]
    bl _cm_store
    b 6b
8:  LSTR x0, "attributes"
    mov x1, #10
    mov x2, #V_OBJECT
    mov x3, #OBJ_ATTRS
    mov x4, x25
    bl _cm_bind
    mov x23, #0                     // the defaults
9:  ldr x9, [x19, #ARR_COUNT]
    cmp x23, x9
    b.hs 11f
    ENTRY x24, x19, x23
    add x23, x23, #1
    ldr x9, [x24, #ENT_KEY + SLOT_T]
    cmp x9, #V_STR
    b.ne 9b
    mov x0, x24
    bl _cm_key_str
    bl _var_slot
    mov x26, x0
    bl _cm_is_unset
    cbz x0, 9b
    mov x0, x26
    ldr x1, [x24, #ENT_VAL + SLOT_T]
    ldr x2, [x24, #ENT_VAL + SLOT_A]
    ldr x3, [x24, #ENT_VAL + SLOT_B]
    bl _cm_store
    b 9b
11: mov x23, #0                     // attributes are not variables
12: ldr x9, [x25, #ARR_COUNT]
    cmp x23, x9
    b.hs 99f
    ENTRY x24, x25, x23
    add x23, x23, #1
    mov x0, x24
    bl _cm_key_str
    str x0, [sp, #0]
    str x1, [sp, #8]
    bl _var_find
    cbz x0, 12b
    ldr x0, [sp, #0]
    ldr x1, [sp, #8]
    bl _var_slot
    mov x9, #V_UNDEF
    stp x9, xzr, [x0]
    str xzr, [x0, #16]
    b 12b
99: mov x0, x20
    bl _tok_next
    LEAVE_SP

// @aware(['color' => 'gray']) — values from the enclosing components
FN _bd_aware
    ENTER
    sub sp, sp, #48
    mov x20, x1
    LA x9, _dir_tok
    ldr x0, [x9, #DT_ARGS]
    ldr x1, [x9, #DT_ALEN]
    cbz x0, 99f
    bl _blade_eval
    cmp x0, #V_ARRAY
    b.ne 99f
    mov x19, x1
    mov x23, #0
1:  ldr x9, [x19, #ARR_COUNT]
    cmp x23, x9
    b.hs 99f
    ENTRY x24, x19, x23
    add x23, x23, #1
    ldr x9, [x24, #ENT_KEY + SLOT_T]
    cmp x9, #V_STR
    b.ne 2f
    mov x0, x24                     // 'name' => default
    bl _cm_key_str
    str x0, [sp, #0]
    str x1, [sp, #8]
    ldr x9, [x24, #ENT_VAL + SLOT_T]
    ldr x10, [x24, #ENT_VAL + SLOT_A]
    ldr x11, [x24, #ENT_VAL + SLOT_B]
    b 3f
2:  ldr x0, [x24, #ENT_VAL + SLOT_T] // 'name' (default null)
    ldr x1, [x24, #ENT_VAL + SLOT_A]
    ldr x2, [x24, #ENT_VAL + SLOT_B]
    bl _val_to_str
    str x0, [sp, #0]
    str x1, [sp, #8]
    mov x9, #V_NULL
    mov x10, #0
    mov x11, #0
3:  str x9, [sp, #16]
    str x10, [sp, #24]
    str x11, [sp, #32]
    ldr x0, [sp, #0]
    ldr x1, [sp, #8]
    bl _cm_consume
    cbz x0, 4f
    ldr x9, [x0, #SLOT_T]
    ldr x10, [x0, #SLOT_A]
    ldr x11, [x0, #SLOT_B]
    str x9, [sp, #16]
    str x10, [sp, #24]
    str x11, [sp, #32]
4:  ldr x0, [sp, #0]
    ldr x1, [sp, #8]
    ldr x2, [sp, #16]
    ldr x3, [sp, #24]
    ldr x4, [sp, #32]
    bl _cm_bind
    b 1b
99: mov x0, x20
    bl _tok_next
    LEAVE_SP
