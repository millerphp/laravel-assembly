// ============================================================================
//  Blade helpers — the PHP functions a template may call, and the builtin
//  objects ($loop). The name → handler table is framework/View/functions.s;
//  the contract is framework/View/ENGINE.md.
//
//  A function handler is   (t,a,b) handler(argv, argc)
//  argv points to argc consecutive 24-byte value slots. New strings live in
//  the per-request arena; a result may also be a slice of an argument (string
//  bytes are immutable). Bad arguments set the error and return null.
// ============================================================================
.include "laravel.inc"

// ---------------------------------------------------------------------------
//  Handler conventions: HANDLER does ENTER and keeps x19 = argv, x20 = argc.
//  Handlers finish through the shared tails (Lh_null, Lh_bool, Lh_int,
//  Lh_str, Lh_arr, Lh_sb, Lh_value), which LEAVE.
// ---------------------------------------------------------------------------
.macro HANDLER name
FN \name
    ENTER
    mov x19, x0
    mov x20, x1
.endm

// raw value of argument i -> x0, x1, x2
.macro ARG i
    ldp x0, x1, [x19, #(\i * 24)]
    ldr x2, [x19, #(\i * 24 + 16)]
.endm

// argument i as a string -> x0 ptr, x1 len ("" when absent)
.macro SARG i
    mov x0, x19
    mov x1, x20
    mov x2, #\i
    bl _h_sarg
.endm

// argument i as an int -> x0 (dflt when absent or null)
.macro IARG i, dflt
    mov x0, x19
    mov x1, x20
    mov x2, #\i
    mov x3, #\dflt
    bl _h_iarg
.endm

// argument i as int|float (Z_PARAM_NUMBER) -> x0 type (V_INT / V_FLOAT), x1
.macro NARG i
    ldp x0, x1, [x19, #(\i * 24)]
    ldr x2, [x19, #(\i * 24 + 16)]
    bl _h_num
    cbz x0, Lh_err_args
.endm

// argument i as a float (Z_PARAM_DOUBLE) -> x0 bits
.macro DARG i
    ldp x0, x1, [x19, #(\i * 24)]
    ldr x2, [x19, #(\i * 24 + 16)]
    bl _h_num
    cbz x0, Lh_err_args
    bl _h_as_dbl
.endm

// at least n arguments
.macro NEED n
    cmp x20, #\n
    b.lo Lh_err_args
.endm

// argument i present and not null, else branch to \none
.macro HAS i, none
    cmp x20, #(\i + 1)
    b.lo \none
    ldr x9, [x19, #(\i * 24)]
    cmp x9, #V_NULL
    b.le \none
.endm

// argument i must be an array: ARR* -> reg
.macro ARR_ARG i, reg
    ldr x9, [x19, #(\i * 24)]
    cmp x9, #V_ARRAY
    b.ne Lh_err_args
    ldr \reg, [x19, #(\i * 24 + 8)]
.endm

// ASCII case mapping of a byte register (\t is scratch)
.macro TOUPPER w, t
    sub \t, \w, #97
    cmp \t, #26
    sub \t, \w, #32
    csel \w, \t, \w, lo
.endm
.macro TOLOWER w, t
    sub \t, \w, #65
    cmp \t, #26
    add \t, \w, #32
    csel \w, \t, \w, lo
.endm

// x0, x1 = a string literal of length len
.macro SLIT text, len
    LSTR x0, "\text"
    mov x1, #\len
.endm


.equ SP_LEFT,  0
.equ SP_PLUS,  8
.equ SP_PAD,   16
.equ SP_WIDTH, 24
.equ SP_PREC,  32
.equ SP_ARGN,  40

SECTION_CONST
h_ws:      .byte 32, 9, 10, 13, 0, 11      // trim(): " \t\n\r\0\x0B"
h_wdelims: .byte 32, 9, 13, 10, 12, 11     // ucwords(): " \t\r\n\f\v"
h_empty:   .byte 0
h_dot:     .ascii "."
h_comma:   .ascii ","
h_space:   .ascii " "
h_dash:    .ascii "-"
h_minus:   .ascii "-"
h_plus:    .ascii "+"
h_dots:    .ascii "..."
.p2align 3
h_pow10:   .quad 1, 10, 100, 1000, 10000, 100000, 1000000, 10000000
           .quad 100000000, 1000000000, 10000000000, 100000000000
           .quad 1000000000000, 10000000000000, 100000000000000
           .quad 1000000000000000, 10000000000000000, 100000000000000000
           .quad 1000000000000000000, 0x8AC7230489E80000
h_at:      .ascii "@"
h_sp_at:   .ascii " at "
hs_ies:    .ascii "ies"
hs_es:     .ascii "es"

// ===========================================================================
//  Shared tails (reached with `b` from a handler that did ENTER)
// ===========================================================================
SECTION_TEXT
.p2align 2
Lh_err_args:
    LSTR x0, "Invalid arguments"
    bl _val_set_error
    b Lh_null
Lh_oom:
    LSTR x0, "Out of memory"
    bl _val_set_error
Lh_null:
    mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
    LEAVE
Lh_true:
    mov x0, #1
    b Lh_bool
Lh_false:
    mov x0, #0
Lh_bool:                            // x0 = 0 / nonzero
    cmp x0, #0
    cset x1, ne
    mov x0, #V_BOOL
    mov x2, #0
    LEAVE
Lh_int:                             // x0 = n
    mov x1, x0
    mov x0, #V_INT
    mov x2, #0
    LEAVE
Lh_float:                           // x0 = bits
    mov x1, x0
    mov x0, #V_FLOAT
    mov x2, #0
    LEAVE
Lh_sb:                              // the string builder's contents
    bl _sb_done
Lh_str:                             // x0 = ptr, x1 = len
    mov x2, x1
    mov x1, x0
    mov x0, #V_STR
    LEAVE
Lh_arr:                             // x0 = ARR*
    mov x1, x0
    mov x0, #V_ARRAY
    mov x2, #0
    LEAVE
Lh_value:                           // x0, x1, x2 already set
    LEAVE

// ===========================================================================
//  Dispatch
// ===========================================================================
// (t,a,b) _call_function(name_ptr, name_len, argv, argc)
FN _call_function
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    LA x23, _blade_functions
1:  ldr x2, [x23]
    cbz x2, 8f
    mov x0, x19
    mov x1, x20
    bl _h_ieq
    cbnz x0, 2f
    add x23, x23, #16
    b 1b
2:  ldr x9, [x23, #8]
    mov x0, x21
    mov x1, x22
    blr x9
    LEAVE
8:  LSTR x0, "Call to undefined function"
    bl _val_set_error
    b Lh_null

// (t,a,b) _call_method(recv_slot, name_ptr, name_len, argv, argc)
// Methods are (class, name, handler) rows in h_methods; a method handler is
// (t,a,b) handler(recv_slot, argv, argc).
FN _call_method
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    ldr x9, [x19]
    cmp x9, #V_OBJECT
    b.ne 8f
    ldr x24, [x19, #8]              // class id
    LA x25, h_methods
1:  ldr x9, [x25]
    cbz x9, 8f
    cmp x9, x24
    b.ne 3f
    mov x0, x20
    mov x1, x21
    ldr x2, [x25, #8]
    bl _h_ieq
    cbnz x0, 2f
3:  add x25, x25, #24
    b 1b
2:  ldr x9, [x25, #16]
    mov x0, x19
    mov x1, x22
    mov x2, x23
    blr x9
    LEAVE
8:  LSTR x0, "Call to undefined method"
    bl _val_set_error
    b Lh_null

// (t,a,b) _obj_prop(t,a,b, name_ptr, name_len) — V_UNDEF when unknown
// Properties are (class, name, getter) rows in h_props; a getter is
// (t,a,b) getter(instance).
FN _obj_prop
    ENTER
    mov x19, x1                     // class
    mov x20, x2                     // instance
    mov x21, x3
    mov x22, x4
    cmp x0, #V_OBJECT
    b.ne 8f
    LA x23, h_props
1:  ldr x9, [x23]
    cbz x9, 8f
    cmp x9, x19
    b.ne 3f
    mov x0, x21
    mov x1, x22
    ldr x2, [x23, #8]
    bl _h_ieq
    cbnz x0, 2f
3:  add x23, x23, #24
    b 1b
2:  ldr x9, [x23, #16]
    mov x0, x20
    blr x9
    LEAVE
8:  mov x0, #V_UNDEF
    mov x1, #0
    mov x2, #0
    LEAVE

// (ptr, len) _obj_to_str(t,a,b) — $loop has no string form; the component
// objects (attribute bags, slots) are rendered by Components.arm64.s
FN _obj_to_str
    cmp x1, #OBJ_LOOP
    b.ne 1f
    LA x0, h_empty
    mov x1, #0
    ret
1:  b _comp_obj_to_str

// ---------------------------------------------------------------------------
//  $loop  (OBJ_LOOP, instance = LOOP*) — leaf getters
// ---------------------------------------------------------------------------
_lp_index:
    ldr x1, [x0, #LOOP_INDEX]
    b 9f
_lp_iteration:
    ldr x1, [x0, #LOOP_INDEX]
    add x1, x1, #1
    b 9f
_lp_remaining:
    ldr x9, [x0, #LOOP_COUNT]
    tbnz x9, #63, 8f
    ldr x10, [x0, #LOOP_INDEX]
    sub x1, x9, x10
    sub x1, x1, #1
    b 9f
_lp_count:
    ldr x1, [x0, #LOOP_COUNT]
    tbnz x1, #63, 8f
    b 9f
_lp_depth:
    ldr x1, [x0, #LOOP_DEPTH]
    b 9f
_lp_first:
    ldr x9, [x0, #LOOP_INDEX]
    cmp x9, #0
    cset x1, eq
    b 7f
_lp_last:
    ldr x9, [x0, #LOOP_COUNT]
    ldr x10, [x0, #LOOP_INDEX]
    add x10, x10, #1
    cmp x9, x10
    cset x1, eq
    b 7f
_lp_even:                           // iteration (index + 1) is even
    ldr x9, [x0, #LOOP_INDEX]
    tst x9, #1
    cset x1, ne
    b 7f
_lp_odd:
    ldr x9, [x0, #LOOP_INDEX]
    tst x9, #1
    cset x1, eq
    b 7f
_lp_parent:
    ldr x2, [x0, #LOOP_PARENT]
    cbz x2, 8f
    mov x0, #V_OBJECT
    mov x1, #OBJ_LOOP
    ret
7:  mov x0, #V_BOOL
    mov x2, #0
    ret
8:  mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
    ret
9:  mov x0, #V_INT
    mov x2, #0
    ret

SECTION_CSTRING
hp_index:     .asciz "index"
hp_iteration: .asciz "iteration"
hp_remaining: .asciz "remaining"
hp_count:     .asciz "count"
hp_first:     .asciz "first"
hp_last:      .asciz "last"
hp_even:      .asciz "even"
hp_odd:       .asciz "odd"
hp_depth:     .asciz "depth"
hp_parent:    .asciz "parent"

SECTION_CONST
.p2align 3
// class, name, getter
h_props:
    .quad OBJ_LOOP, hp_index, _lp_index
    .quad OBJ_LOOP, hp_iteration, _lp_iteration
    .quad OBJ_LOOP, hp_remaining, _lp_remaining
    .quad OBJ_LOOP, hp_count, _lp_count
    .quad OBJ_LOOP, hp_first, _lp_first
    .quad OBJ_LOOP, hp_last, _lp_last
    .quad OBJ_LOOP, hp_even, _lp_even
    .quad OBJ_LOOP, hp_odd, _lp_odd
    .quad OBJ_LOOP, hp_depth, _lp_depth
    .quad OBJ_LOOP, hp_parent, _lp_parent
    .quad OBJ_SLOT, hp_attributes, _sp_attributes
    .quad 0, 0, 0
// class, name, handler — handlers in Components.arm64.s
h_methods:
    .quad OBJ_ATTRS, hm_merge, _am_merge
    .quad OBJ_ATTRS, hm_class, _am_class
    .quad OBJ_ATTRS, hm_style, _am_style
    .quad OBJ_ATTRS, hm_only, _am_only
    .quad OBJ_ATTRS, hm_except, _am_except
    .quad OBJ_ATTRS, hm_has, _am_has
    .quad OBJ_ATTRS, hm_has_any, _am_has_any
    .quad OBJ_ATTRS, hm_get, _am_get
    .quad OBJ_ATTRS, hm_first, _am_first
    .quad OBJ_ATTRS, hm_where_starts, _am_where_starts_with
    .quad OBJ_ATTRS, hm_that_starts, _am_where_starts_with
    .quad OBJ_ATTRS, hm_where_not_starts, _am_where_doesnt_start_with
    .quad OBJ_ATTRS, hm_prepends, _am_prepends
    .quad OBJ_ATTRS, hm_is_empty, _am_is_empty
    .quad OBJ_ATTRS, hm_is_not_empty, _am_is_not_empty
    .quad OBJ_ATTRS, hm_to_html, _am_to_html
    .quad OBJ_ATTRS, hm_all, _am_all
    .quad OBJ_ATTRS, hm_get_attributes, _am_all
    .quad OBJ_SLOT, hm_is_empty, _sm_is_empty
    .quad OBJ_SLOT, hm_is_not_empty, _sm_is_not_empty
    .quad OBJ_SLOT, hm_to_html, _sm_to_html
    // $errors (ViewErrorBag) — handlers in Session.arm64.s
    .quad OBJ_ERRORS, hm_has, _em_has
    .quad OBJ_ERRORS, hm_any, _em_any
    .quad OBJ_ERRORS, hm_first, _em_first
    .quad OBJ_ERRORS, hm_get, _em_get
    .quad OBJ_ERRORS, hm_all, _em_all
    .quad OBJ_ERRORS, hm_count, _em_count
    .quad OBJ_ERRORS, hm_is_empty, _em_is_empty
    .quad OBJ_ERRORS, hm_is_not_empty, _em_is_not_empty
    .quad OBJ_ERRORS, hm_get_bag, _em_get_bag
    // session() — Session.arm64.s
    .quad OBJ_SESSION, hm_get, _ssm_get
    .quad OBJ_SESSION, hm_has, _ssm_has
    .quad OBJ_SESSION, hm_token, _ssm_token
    // auth() — Auth/Guard.arm64.s
    .quad OBJ_AUTH, hm_check, _aum_check
    .quad OBJ_AUTH, hm_guest, _aum_guest
    .quad OBJ_AUTH, hm_id, _aum_id
    .quad OBJ_AUTH, hm_user, _aum_user
    .quad OBJ_AUTH, hm_guard, _aum_guard
    // app(), app('translator') — Translation/Translator.arm64.s
    .quad OBJ_APP, hm_get_locale, _apm_get_locale
    .quad OBJ_APP, hm_current_locale, _apm_get_locale
    .quad OBJ_APP, hm_is_locale, _apm_is_locale
    .quad OBJ_TRANSLATOR, hm_get, _tm_get
    .quad OBJ_TRANSLATOR, hm_choice, _tm_choice
    .quad OBJ_TRANSLATOR, hm_has, _tm_has
    .quad OBJ_TRANSLATOR, hm_get_locale, _apm_get_locale
    .quad 0, 0, 0

SECTION_CSTRING
hp_attributes:       .asciz "attributes"
hm_merge:            .asciz "merge"
hm_any:              .asciz "any"
hm_count:            .asciz "count"
hm_get_bag:          .asciz "getbag"
hm_token:            .asciz "token"
hm_check:            .asciz "check"
hm_guest:            .asciz "guest"
hm_id:               .asciz "id"
hm_user:             .asciz "user"
hm_guard:            .asciz "guard"
hm_get_locale:       .asciz "getlocale"
hm_current_locale:   .asciz "currentlocale"
hm_is_locale:        .asciz "islocale"
hm_choice:           .asciz "choice"
hm_class:            .asciz "class"
hm_style:            .asciz "style"
hm_only:             .asciz "only"
hm_except:           .asciz "except"
hm_has:              .asciz "has"
hm_has_any:          .asciz "hasany"
hm_get:              .asciz "get"
hm_first:            .asciz "first"
hm_where_starts:     .asciz "wherestartswith"
hm_that_starts:      .asciz "thatstartwith"
hm_where_not_starts: .asciz "wheredoesntstartwith"
hm_prepends:         .asciz "prepends"
hm_is_empty:         .asciz "isempty"
hm_is_not_empty:     .asciz "isnotempty"
hm_to_html:          .asciz "tohtml"
hm_all:              .asciz "all"
hm_get_attributes:   .asciz "getattributes"

// Str::plural word lists (a subset of doctrine/inflector)
SECTION_CSTRING
hu_0:  .asciz "audio"
hu_1:  .asciz "bison"
hu_2:  .asciz "cattle"
hu_3:  .asciz "chassis"
hu_4:  .asciz "data"
hu_5:  .asciz "deer"
hu_6:  .asciz "education"
hu_7:  .asciz "equipment"
hu_8:  .asciz "evidence"
hu_9:  .asciz "feedback"
hu_10: .asciz "fish"
hu_11: .asciz "furniture"
hu_12: .asciz "information"
hu_13: .asciz "knowledge"
hu_14: .asciz "metadata"
hu_15: .asciz "money"
hu_16: .asciz "moose"
hu_17: .asciz "news"
hu_18: .asciz "police"
hu_19: .asciz "rice"
hu_20: .asciz "series"
hu_21: .asciz "sheep"
hu_22: .asciz "species"
hu_23: .asciz "staff"
hu_24: .asciz "traffic"
hu_25: .asciz "recommended"
hu_26: .asciz "related"
hi_0s: .asciz "person"
hi_0p: .asciz "people"
hi_1s: .asciz "man"
hi_1p: .asciz "men"
hi_2s: .asciz "woman"
hi_2p: .asciz "women"
hi_3s: .asciz "child"
hi_3p: .asciz "children"
hi_4s: .asciz "tooth"
hi_4p: .asciz "teeth"
hi_5s: .asciz "foot"
hi_5p: .asciz "feet"
hi_6s: .asciz "mouse"
hi_6p: .asciz "mice"
hi_7s: .asciz "goose"
hi_7p: .asciz "geese"
hi_8s: .asciz "ox"
hi_8p: .asciz "oxen"
SECTION_CONST
.p2align 3
h_uncount:
    .quad hu_0, hu_1, hu_2, hu_3, hu_4, hu_5, hu_6, hu_7, hu_8, hu_9
    .quad hu_10, hu_11, hu_12, hu_13, hu_14, hu_15, hu_16, hu_17, hu_18
    .quad hu_19, hu_20, hu_21, hu_22, hu_23, hu_24, hu_25, hu_26, 0
h_irregular:                        // singular, plural
    .quad hi_0s, hi_0p, hi_1s, hi_1p, hi_2s, hi_2p, hi_3s, hi_3p
    .quad hi_4s, hi_4p, hi_5s, hi_5p, hi_6s, hi_6p, hi_7s, hi_7p
    .quad hi_8s, hi_8p, 0, 0
SECTION_TEXT

// ===========================================================================
//  Internal helpers
// ===========================================================================
// bool _h_ieq(ptr, len, cstr) — ASCII case-insensitive slice == cstr (leaf)
.p2align 2
_h_ieq:
1:  ldrb w4, [x2], #1
    cbz x1, 3f
    cbz w4, 4f
    ldrb w3, [x0], #1
    sub x1, x1, #1
    TOLOWER w3, w5
    TOLOWER w4, w5
    cmp w3, w4
    b.ne 4f
    b 1b
3:  cmp w4, #0
    cset x0, eq
    ret
4:  mov x0, #0
    ret

// (ptr, len) _h_sarg(argv, argc, i) — argument as a string, "" if absent
_h_sarg:
    cmp x2, x1
    b.hs 1f
    mov x9, #24
    madd x9, x2, x9, x0
    ldp x0, x1, [x9]
    ldr x2, [x9, #16]
    b _val_to_str
1:  LA x0, h_empty
    mov x1, #0
    ret

// int _h_iarg(argv, argc, i, dflt) — argument as an int, dflt if absent/null
_h_iarg:
    cmp x2, x1
    b.hs 1f
    mov x9, #24
    madd x9, x2, x9, x0
    ldr x10, [x9]
    cmp x10, #V_NULL
    b.le 1f
    ldp x0, x1, [x9]
    ldr x2, [x9, #16]
    b _val_to_int
1:  mov x0, x3
    ret

// (type, value) _h_num(t, a, b) — Z_PARAM_NUMBER: ints and floats as they
// are, bool/null as ints, numeric strings (no trailing data); type 0 for
// anything else
_h_num:
    cmp x0, #V_INT
    b.eq 1f
    cmp x0, #V_FLOAT
    b.eq 1f
    cmp x0, #V_BOOL
    b.eq 2f
    cmp x0, #V_NULL
    b.eq 3f
    cmn x0, #1
    b.eq 3f
    cmp x0, #V_STR
    b.eq 4f
    mov x0, #0
1:  ret
2:  mov x0, #V_INT
    ret
3:  mov x0, #V_INT
    mov x1, #0
    ret
4:  mov x0, x1
    mov x1, x2
    mov x2, #0
    b _num_scan

// bits _h_as_dbl(type, value) — leaf; an _h_num result as a double
_h_as_dbl:
    cmp x0, #V_INT
    b.ne 1f
    scvtf d0, x1
    fmov x0, d0
    ret
1:  mov x0, x1
    ret

// (exact, bits) _h_exact(n) — leaf; (double)n, and whether it converts back
_h_exact:
    scvtf d0, x0
    fmov x1, d0
    movz x9, #0x43e0, lsl #48       // 2^63
    fmov d1, x9
    fcmp d0, d1
    b.ge 1f
    fcvtzs x9, d0
    cmp x9, x0
    cset x0, eq
    ret
1:  mov x0, #0
    ret

// ptr _h_alloc(n) — arena memory; 0 (and the error set) when exhausted
_h_alloc:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _arena_alloc
    cbnz x0, 1f
    LSTR x0, "Out of memory"
    bl _val_set_error
    mov x0, #0
1:  ldp x29, x30, [sp], #16
    ret

// void _h_store3(dst_slot, t, a, b) — copy a value into a slot; a copied
// array loses its owner (copy-on-write)
_h_store3:
    cbz x0, 1f
    stp x1, x2, [x0]
    str x3, [x0, #16]
    cmp x1, #V_ARRAY
    b.ne 1f
    str xzr, [x2, #ARR_OWNER]
1:  ret

// void _h_push_value(arr, t, a, b)
_h_push_value:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    str x21, [sp, #32]
    mov x19, x1
    mov x20, x2
    mov x21, x3
    bl _arr_push
    mov x1, x19
    mov x2, x20
    mov x3, x21
    bl _h_store3
    ldp x19, x20, [sp, #16]
    ldr x21, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// void _h_push_entry(dst_arr, entry, keep_int_keys) — copy one entry: string
// keys (and int keys if keep_int_keys) are kept, other int keys renumbered
_h_push_entry:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x1
    ldr x9, [x19, #ENT_KEY]
    cmp x9, #V_INT
    b.ne 1f
    cbnz x2, 1f
    bl _arr_push
    b 2f
1:  ldp x1, x2, [x19, #ENT_KEY]
    ldr x3, [x19, #ENT_KEY + 16]
    bl _arr_slot
2:  ldp x1, x2, [x19, #ENT_VAL]
    ldr x3, [x19, #ENT_VAL + 16]
    bl _h_store3
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// (ptr, len) _h_case(ptr, len, upper) — ASCII case-mapped copy (ptr 0 = OOM)
_h_case:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x0, x1
    bl _h_alloc
    cbz x0, 9f
    mov x22, x0
    mov x3, #0
1:  cmp x3, x20
    b.hs 8f
    ldrb w0, [x19, x3]
    cbz x21, 2f
    TOUPPER w0, w9
    b 3f
2:  TOLOWER w0, w9
3:  strb w0, [x22, x3]
    add x3, x3, #1
    b 1b
8:  mov x0, x22
    mov x1, x20
9:  LEAVE

// (ptr, len) _h_ucfirst_copy(ptr, len) — copy, first byte upper-cased (ptr 0 = OOM)
_h_ucfirst_copy:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x0, x1
    bl _h_alloc
    cbz x0, 9f
    mov x21, x0
    mov x1, x19
    mov x2, x20
    bl _mem_copy
    cbz x20, 1f
    ldrb w0, [x21]
    TOUPPER w0, w9
    strb w0, [x21]
1:  mov x0, x21
    mov x1, x20
9:  LEAVE

// (ptr, len) _h_concat(p1, l1, p2, l2) (ptr 0 = OOM)
_h_concat:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    add x0, x1, x3
    bl _h_alloc
    cbz x0, 9f
    mov x23, x0
    mov x1, x19
    mov x2, x20
    bl _mem_copy
    mov x1, x21
    mov x2, x22
    bl _mem_copy
    mov x0, x23
    add x1, x20, x22
9:  LEAVE

// n _h_cp_count(ptr, len) — UTF-8 code points (leaf)
_h_cp_count:
    mov x2, #0
1:  cbz x1, 2f
    ldrb w3, [x0], #1
    sub x1, x1, #1
    and w3, w3, #0xc0
    cmp w3, #0x80
    cinc x2, x2, ne
    b 1b
2:  mov x0, x2
    ret

// off _h_cp_offset(ptr, len, k) — byte offset after k code points (leaf)
_h_cp_offset:
    mov x3, #0
1:  cmp x3, x1
    b.hs 3f
    ldrb w4, [x0, x3]
    and w4, w4, #0xc0
    cmp w4, #0x80
    b.eq 2f                         // continuation byte
    cbz x2, 3f                      // a new code point starts: stop at k
    sub x2, x2, #1
2:  add x3, x3, #1
    b 1b
3:  mov x0, x3
    ret

// (ptr, len) _h_trim(ptr, len, chars_ptr, chars_len, mode) — 1 left, 2 right, 3 both
_h_trim:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    tbz x23, #0, 2f
1:  cbz x20, 2f
    mov x0, x21
    mov x1, x22
    ldrb w2, [x19]
    bl _mem_chr
    tbnz x0, #63, 2f
    add x19, x19, #1
    sub x20, x20, #1
    b 1b
2:  tbz x23, #1, 4f
3:  cbz x20, 4f
    mov x0, x21
    mov x1, x22
    sub x9, x20, #1
    ldrb w2, [x19, x9]
    bl _mem_chr
    tbnz x0, #63, 4f
    sub x20, x20, #1
    b 3b
4:  mov x0, x19
    mov x1, x20
    LEAVE

// len _h_utoa(n, base, upper, buf) — unsigned digits, most significant first (leaf)
_h_utoa:
    mov x4, #0
1:  udiv x5, x0, x1
    msub x6, x5, x1, x0
    cmp x6, #10
    b.lo 2f
    add x6, x6, #87                 // 'a' - 10
    cbz x2, 3f
    sub x6, x6, #32
    b 3f
2:  add x6, x6, #48
3:  strb w6, [x3, x4]
    add x4, x4, #1
    mov x0, x5
    cbnz x0, 1b
    mov x5, #0
    sub x6, x4, #1
4:  cmp x5, x6
    b.hs 5f
    ldrb w7, [x3, x5]
    ldrb w8, [x3, x6]
    strb w8, [x3, x5]
    strb w7, [x3, x6]
    add x5, x5, #1
    sub x6, x6, #1
    b 4b
5:  mov x0, x4
    ret

// (value, pos) _h_digits(base, pos, len) — decimal digits at base[pos..] (leaf)
_h_digits:
    mov x3, #0
    mov x5, #10
1:  cmp x1, x2
    b.hs 2f
    ldrb w4, [x0, x1]
    sub w4, w4, #48
    cmp w4, #9
    b.hi 2f
    madd x3, x3, x5, x4
    add x1, x1, #1
    b 1b
2:  mov x0, x3
    ret

// ---------------------------------------------------------------------------
//  String builder (one at a time; arena-backed, grows by doubling)
// ---------------------------------------------------------------------------
// void _sb_start(capacity_hint)
_sb_start:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x9, #16
    cmp x0, x9
    csel x19, x9, x0, lo
    mov x0, x19
    bl _h_alloc
    TLA x9, T_h_sb
    str x0, [x9]
    str xzr, [x9, #8]
    cmp x0, #0
    csel x19, xzr, x19, eq
    str x19, [x9, #16]
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// (ptr, len) _sb_done()
_sb_done:
    TLA x9, T_h_sb
    ldp x0, x1, [x9]
    cbnz x0, 1f
    LA x0, h_empty
    mov x1, #0
1:  ret

// void _sb_put(ptr, len)
_sb_put:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    mov x19, x0
    mov x20, x1
    TLA x21, T_h_sb
    ldr x10, [x21, #8]              // len
    ldr x11, [x21, #16]             // cap
    add x12, x10, x20
    cmp x12, x11
    b.ls 2f
    lsl x13, x11, #1                // grow: max(2 * cap, needed)
    cmp x13, x12
    csel x22, x13, x12, hs
    mov x0, x22
    bl _h_alloc
    cbz x0, 9f
    ldp x1, x2, [x21]
    str x0, [x21]
    str x22, [x21, #16]
    bl _mem_copy
2:  ldp x0, x10, [x21]
    add x0, x0, x10
    mov x1, x19
    mov x2, x20
    bl _mem_copy
    ldr x10, [x21, #8]
    add x10, x10, x20
    str x10, [x21, #8]
9:  ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// void _sb_byte(c)
_sb_byte:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    strb w0, [sp, #16]
    add x0, sp, #16
    mov x1, #1
    bl _sb_put
    ldp x29, x30, [sp], #32
    ret

// void _sb_cycle(pad, pad_len, n) — n bytes of pad, repeated
_sb_cycle:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    cbz x20, 9f
1:  cmp x21, x20
    b.lo 2f
    mov x0, x19
    mov x1, x20
    bl _sb_put
    sub x21, x21, x20
    b 1b
2:  mov x0, x19
    mov x1, x21
    bl _sb_put
9:  LEAVE

// void _sb_fill(c, n)
_sb_fill:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    and x9, x0, #0xff
    mov x10, #0x0101010101010101
    mul x9, x9, x10
    stp x9, x9, [sp, #16]
    mov x2, x1
    add x0, sp, #16
    mov x1, #16
    bl _sb_cycle
    ldp x29, x30, [sp], #32
    ret

// (ptr, len) _h_replace(subj, subj_len, search, search_len, repl, repl_len)
_h_replace:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    mov x24, x5
    cbz x22, 9f
    mov x0, x20
    bl _sb_start
    mov x25, #0
1:  add x0, x19, x25
    sub x1, x20, x25
    mov x2, x21
    mov x3, x22
    bl _mem_find
    tbnz x0, #63, 2f
    mov x26, x0
    add x0, x19, x25
    mov x1, x26
    bl _sb_put
    mov x0, x23
    mov x1, x24
    bl _sb_put
    add x25, x25, x26
    add x25, x25, x22
    b 1b
2:  add x0, x19, x25
    sub x1, x20, x25
    bl _sb_put
    bl _sb_done
    LEAVE
9:  mov x0, x19
    mov x1, x20
    LEAVE

// (ptr, len) _h_escape(ptr, len) — htmlspecialchars(ENT_QUOTES)
_h_escape:
    ENTER
    mov x19, x0
    mov x20, x1
    add x0, x1, #16
    bl _sb_start
    mov x21, #0                     // i
    mov x22, #0                     // start of the pending run
1:  cmp x21, x20
    b.hs 8f
    ldrb w23, [x19, x21]
    cmp w23, #38
    b.eq 2f
    cmp w23, #60
    b.eq 2f
    cmp w23, #62
    b.eq 2f
    cmp w23, #34
    b.eq 2f
    cmp w23, #39
    b.eq 2f
    add x21, x21, #1
    b 1b
2:  add x0, x19, x22
    sub x1, x21, x22
    bl _sb_put
    cmp w23, #38
    b.ne 3f
    SLIT "&amp;", 5
    b 7f
3:  cmp w23, #60
    b.ne 4f
    SLIT "&lt;", 4
    b 7f
4:  cmp w23, #62
    b.ne 5f
    SLIT "&gt;", 4
    b 7f
5:  cmp w23, #34
    b.ne 6f
    SLIT "&quot;", 6
    b 7f
6:  SLIT "&#039;", 6
7:  bl _sb_put
    add x21, x21, #1
    mov x22, x21
    b 1b
8:  add x0, x19, x22
    sub x1, x20, x22
    bl _sb_put
    bl _sb_done
    LEAVE

// void _h_sp_emit(prefix, prefix_len, body, body_len) — one sprintf
// conversion, padded per _h_spec
_h_sp_emit:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    TLA x23, T_h_spec
    ldr x9, [x23, #SP_WIDTH]
    add x10, x20, x22
    subs x24, x9, x10
    csel x24, xzr, x24, lt          // pad count
    ldr x25, [x23, #SP_PAD]
    ldr x9, [x23, #SP_LEFT]
    cbnz x9, 5f
    cmp x25, #48
    b.ne 2f
    mov x0, x19                     // zero padding goes after the sign
    mov x1, x20
    bl _sb_put
    mov x0, x25
    mov x1, x24
    bl _sb_fill
    b 6f
2:  mov x0, x25
    mov x1, x24
    bl _sb_fill
    mov x0, x19
    mov x1, x20
    bl _sb_put
6:  mov x0, x21
    mov x1, x22
    bl _sb_put
    LEAVE
5:  mov x0, x19
    mov x1, x20
    bl _sb_put
    mov x0, x21
    mov x1, x22
    bl _sb_put
    mov x0, x25
    mov x1, x24
    bl _sb_fill
    LEAVE

// ===========================================================================
//  Types
// ===========================================================================
HANDLER _bf_count
    NEED 1
    ARG 0
    bl _val_count
    b Lh_int

HANDLER _bf_is_null
    NEED 1
    ldr x9, [x19]
    cmp x9, #V_NULL
    cset x0, le
    b Lh_bool

HANDLER _bf_is_array
    NEED 1
    ldr x9, [x19]
    cmp x9, #V_ARRAY
    b.ne Lh_false
    ldr x9, [x19, #8]
    ldr x9, [x9, #ARR_FLAGS]
    tst x9, #ARRF_OBJECT
    cset x0, eq
    b Lh_bool

HANDLER _bf_is_string
    NEED 1
    ldr x9, [x19]
    cmp x9, #V_STR
    cset x0, eq
    b Lh_bool

HANDLER _bf_is_int
    NEED 1
    ldr x9, [x19]
    cmp x9, #V_INT
    cset x0, eq
    b Lh_bool

HANDLER _bf_is_bool
    NEED 1
    ldr x9, [x19]
    cmp x9, #V_BOOL
    cset x0, eq
    b Lh_bool

HANDLER _bf_is_numeric
    NEED 1
    ldr x9, [x19]
    cmp x9, #V_INT
    b.eq Lh_true
    cmp x9, #V_FLOAT
    b.eq Lh_true
    cmp x9, #V_STR
    b.ne Lh_false
    ldr x0, [x19, #8]
    ldr x1, [x19, #16]
    bl _val_is_numeric
    b Lh_bool

HANDLER _bf_intval
    NEED 1
    ARG 0
    bl _val_to_int
    b Lh_int

HANDLER _bf_strval
    NEED 1
    SARG 0
    b Lh_str

HANDLER _bf_boolval
    NEED 1
    ARG 0
    bl _val_truthy
    b Lh_bool

// ===========================================================================
//  Arrays
// ===========================================================================
// in_array(needle, array, strict = false)
HANDLER _bf_in_array
    NEED 2
    ARR_ARG 1, x21
    mov x22, #0
    cmp x20, #3
    b.lo 1f
    ARG 2
    bl _val_truthy
    mov x22, x0
1:  ldr x23, [x21, #ARR_COUNT]
    ldr x24, [x21, #ARR_ENTRIES]
2:  cbz x23, Lh_false
    ldp x0, x1, [x19]
    ldr x2, [x19, #16]
    ldp x3, x4, [x24, #ENT_VAL]
    ldr x5, [x24, #ENT_VAL + 16]
    cbz x22, 3f
    bl _val_strict_eq
    b 4f
3:  bl _val_loose_eq
4:  cbnz x0, Lh_true
    add x24, x24, #ENT_SIZE
    sub x23, x23, #1
    b 2b

// array_key_exists(key, array)
HANDLER _bf_array_key_exists
    NEED 2
    ARR_ARG 1, x0
    ldp x1, x2, [x19]
    ldr x3, [x19, #16]
    bl _arr_find
    b Lh_bool

// array_keys(array) / array_values(array)
HANDLER _bf_array_keys
    mov x25, #ENT_KEY
    b Lh_keys_values
HANDLER _bf_array_values
    mov x25, #ENT_VAL
Lh_keys_values:
    NEED 1
    ARR_ARG 0, x21
    ldr x0, [x21, #ARR_COUNT]
    add x0, x0, #1
    bl _arr_new
    cbz x0, Lh_oom
    mov x22, x0
    ldr x23, [x21, #ARR_COUNT]
    ldr x24, [x21, #ARR_ENTRIES]
    add x24, x24, x25
1:  cbz x23, 2f
    mov x0, x22
    ldp x1, x2, [x24]
    ldr x3, [x24, #16]
    bl _h_push_value
    add x24, x24, #ENT_SIZE
    sub x23, x23, #1
    b 1b
2:  mov x0, x22
    b Lh_arr

// array_merge(...arrays)
HANDLER _bf_array_merge
    mov x0, #8
    bl _arr_new
    cbz x0, Lh_oom
    mov x22, x0
    mov x21, #0
1:  cmp x21, x20
    b.hs 9f
    mov x9, #24
    madd x10, x21, x9, x19
    ldr x9, [x10]
    cmp x9, #V_ARRAY
    b.ne Lh_err_args
    ldr x11, [x10, #8]
    ldr x23, [x11, #ARR_COUNT]
    ldr x24, [x11, #ARR_ENTRIES]
2:  cbz x23, 3f
    mov x0, x22
    mov x1, x24
    mov x2, #0
    bl _h_push_entry
    add x24, x24, #ENT_SIZE
    sub x23, x23, #1
    b 2b
3:  add x21, x21, #1
    b 1b
9:  mov x0, x22
    b Lh_arr

// array_slice(array, offset, length = null, preserve_keys = false)
HANDLER _bf_array_slice
    NEED 2
    ARR_ARG 0, x21
    ldr x22, [x21, #ARR_COUNT]
    IARG 1, 0
    mov x23, x0
    cmp x23, #0
    b.ge 1f
    add x23, x23, x22
    cmp x23, #0
    csel x23, xzr, x23, lt
1:  cmp x23, x22
    csel x23, x22, x23, gt          // offset clamped to [0, n]
    sub x24, x22, x23               // length: the rest
    HAS 2, 3f
    IARG 2, 0
    cmp x0, #0
    b.ge 2f
    add x0, x0, x22                 // negative: stop that many from the end
    sub x0, x0, x23
    cmp x0, #0
    csel x24, xzr, x0, lt
    b 3f
2:  cmp x0, x24
    csel x24, x0, x24, lt
3:  mov x25, #0
    cmp x20, #4
    b.lo 4f
    ARG 3
    bl _val_truthy
    mov x25, x0
4:  add x0, x24, #1
    bl _arr_new
    cbz x0, Lh_oom
    mov x26, x0
    ldr x27, [x21, #ARR_ENTRIES]
    mov x9, #ENT_SIZE
    madd x27, x23, x9, x27
5:  cbz x24, 6f
    mov x0, x26
    mov x1, x27
    mov x2, x25
    bl _h_push_entry
    add x27, x27, #ENT_SIZE
    sub x24, x24, #1
    b 5b
6:  mov x0, x26
    b Lh_arr

// array_reverse(array, preserve_keys = false)
HANDLER _bf_array_reverse
    NEED 1
    ARR_ARG 0, x21
    mov x22, #0
    cmp x20, #2
    b.lo 1f
    ARG 1
    bl _val_truthy
    mov x22, x0
1:  ldr x23, [x21, #ARR_COUNT]
    add x0, x23, #1
    bl _arr_new
    cbz x0, Lh_oom
    mov x24, x0
    ldr x25, [x21, #ARR_ENTRIES]
    mov x9, #ENT_SIZE
    madd x25, x23, x9, x25
2:  cbz x23, 3f
    sub x25, x25, #ENT_SIZE
    mov x0, x24
    mov x1, x25
    mov x2, x22
    bl _h_push_entry
    sub x23, x23, #1
    b 2b
3:  mov x0, x24
    b Lh_arr

// array_filter(array) — no callback: keeps truthy values, keys preserved
HANDLER _bf_array_filter
    cmp x20, #1
    b.ne Lh_err_args
    ARR_ARG 0, x21
    ldr x23, [x21, #ARR_COUNT]
    ldr x25, [x21, #ARR_ENTRIES]
    add x0, x23, #1
    bl _arr_new
    cbz x0, Lh_oom
    mov x24, x0
1:  cbz x23, 3f
    ldp x0, x1, [x25, #ENT_VAL]
    ldr x2, [x25, #ENT_VAL + 16]
    bl _val_truthy
    cbz x0, 2f
    mov x0, x24
    mov x1, x25
    mov x2, #1
    bl _h_push_entry
2:  add x25, x25, #ENT_SIZE
    sub x23, x23, #1
    b 1b
3:  mov x0, x24
    b Lh_arr

// array_key_first(array) / array_key_last(array)
HANDLER _bf_array_key_first
    NEED 1
    ARR_ARG 0, x21
    ldr x9, [x21, #ARR_COUNT]
    cbz x9, Lh_null
    ldr x10, [x21, #ARR_ENTRIES]
    b Lh_key_at
HANDLER _bf_array_key_last
    NEED 1
    ARR_ARG 0, x21
    ldr x9, [x21, #ARR_COUNT]
    cbz x9, Lh_null
    ldr x10, [x21, #ARR_ENTRIES]
    sub x9, x9, #1
    mov x11, #ENT_SIZE
    madd x10, x9, x11, x10
Lh_key_at:
    ldp x0, x1, [x10, #ENT_KEY]
    ldr x2, [x10, #ENT_KEY + 16]
    b Lh_value

// array_sum(array)
HANDLER _bf_array_sum
    NEED 1
    ARR_ARG 0, x21
    mov x22, #V_INT
    mov x23, #0
    mov x24, #0
    ldr x25, [x21, #ARR_COUNT]
    ldr x26, [x21, #ARR_ENTRIES]
1:  cbz x25, 2f
    mov x0, x22
    mov x1, x23
    mov x2, x24
    ldp x3, x4, [x26, #ENT_VAL]
    ldr x5, [x26, #ENT_VAL + 16]
    bl _val_add
    mov x22, x0
    mov x23, x1
    mov x24, x2
    add x26, x26, #ENT_SIZE
    sub x25, x25, #1
    b 1b
2:  mov x0, x22
    mov x1, x23
    mov x2, x24
    b Lh_value

// range(start, end, step = 1) — PHP 8.3+: ints, or floats when an end is a
// float or the step is not integral (size = round((hi - lo) / step + 1),
// element i = start +- i * step). Non-numeric strings count as 0.
HANDLER _bf_range
    NEED 2
    mov x23, #1                     // step (magnitude)
    fmov d0, #1.0
    fmov x24, d0                    // the step as a double
    mov x25, #0                     // the step is not integral
    mov x26, #0                     // the step is negative
    cmp x20, #3
    b.lo 5f
    NARG 2
    cmp x0, #V_FLOAT
    b.ne 3f
    ubfx x9, x1, #52, #11
    cmp x9, #0x7ff
    b.eq 97f
    lsr x26, x1, #63
    and x24, x1, #0x7fffffffffffffff
    mov x0, x24
    bl _flt_to_int
    mov x23, x0
    scvtf d0, x23
    fmov d1, x24
    fcmp d0, d1
    cset x25, ne
    b 4f
3:  mov x23, x1
    tbz x23, #63, 31f
    neg x23, x23
    tbnz x23, #63, 97f              // PHP_INT_MIN
    mov x26, #1
31: scvtf d0, x23
    fmov x24, d0
4:  lsl x9, x24, #1
    cbz x9, 97f                     // 0
5:  ARG 0
    bl _h_range_in
    cbz x0, 97f
    mov x27, x0
    mov x21, x1                     // start: int, bits
    mov x22, x2
    ARG 1
    bl _h_range_in
    cbz x0, 97f
    mov x28, x0
    mov x19, x22
    mov x22, x1                     // end: int, bits
    mov x20, x2
    cmp x27, #V_FLOAT
    b.eq 20f
    cmp x28, #V_FLOAT
    b.eq 20f
    cbnz x25, 20f
// ints
    cmp x21, x22
    b.gt 11f
    b.lt 12f
    mov x24, #1                     // one element
    b 13f
11: sub x9, x21, x22                // decreasing
    cmp x9, x23
    b.lo 98f
    neg x23, x23
    b 14f
12: cbnz x26, 99f
    sub x9, x22, x21
    cmp x9, x23
    b.lo 98f
14: cmp x23, #0
    cneg x10, x23, lt
    udiv x9, x9, x10
    add x24, x9, #1
13: mov x10, #0x100000
    cmp x24, x10
    b.hi 96f
    add x0, x24, #1
    bl _arr_new
    cbz x0, Lh_oom
    mov x25, x0
15: cbz x24, 16f
    mov x0, x25
    mov x1, #V_INT
    mov x2, x21
    mov x3, #0
    bl _h_push_value
    add x21, x21, x23
    sub x24, x24, #1
    b 15b
16: mov x0, x25
    b Lh_arr
// floats: x19 start, x20 end (bits), x24 step
20: fmov d0, x19
    fmov d1, x20
    fmov d2, x24
    mov x27, #1                     // direction
    fcmp d0, d1
    b.gt 21f
    b.lt 22f
    mov x0, #2
    bl _arr_new
    cbz x0, Lh_oom
    mov x25, x0
    mov x1, #V_FLOAT
    mov x2, x19
    mov x3, #0
    bl _h_push_value
    b 16b
21: mov x27, #-1                    // decreasing
    fsub d3, d0, d1
    b 23f
22: cbnz x26, 99f
    fsub d3, d1, d0
23: fcmp d3, d2
    b.mi 98f
    fdiv d3, d3, d2                 // size = round((hi - lo) / step + 1)
    fmov d4, #1.0
    fadd d3, d3, d4
    movz x9, #0x4130, lsl #48       // 2^20
    fmov d4, x9
    fcmp d3, d4
    b.ge 96f
    fmov x0, d3
    mov x1, #0
    mov x2, #1
    bl _flt_round
    fmov d3, x0
    fcvtzu x28, d3
    add x0, x28, #1
    bl _arr_new
    cbz x0, Lh_oom
    mov x25, x0
    mov x26, #0                     // i
24: cmp x26, x28
    b.hs 16b
    fmov d0, x19                    // element 0 = start
    cbz x26, 26f
    ucvtf d0, x26                   // element i = start +- i * step
    fmov d2, x24
    fmul d0, d0, d2
    fmov d1, x19
    cmp x27, #0
    b.lt 25f
    fadd d0, d1, d0
    fmov d1, x20
    fcmp d0, d1
    b.gt 16b
    b 26f
25: fsub d0, d1, d0
    fmov d1, x20
    fcmp d0, d1
    b.mi 16b
26: mov x0, x25
    mov x1, #V_FLOAT
    fmov x2, d0
    mov x3, #0
    bl _h_push_value
    add x26, x26, #1
    b 24b
96: LSTR x0, "range(): The supplied range exceeds the maximum array size"
    bl _val_set_error
    b Lh_null
97: LSTR x0, "range(): Argument must be a finite, non-zero number"
    bl _val_set_error
    b Lh_null
98: LSTR x0, "range(): Argument #3 ($step) must be less than the range spanned by argument #1 ($start) and argument #2 ($end)"
    bl _val_set_error
    b Lh_null
99: LSTR x0, "range(): Argument #3 ($step) must be greater than 0 for increasing ranges"
    bl _val_set_error
    b Lh_null

// (type, int, bits) _h_range_in(t, a, b) — a range() end: V_INT or V_FLOAT
// (finite), 0 when invalid
_h_range_in:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    cmp x0, #V_STR
    b.ne 1f
    cbz x2, 3f                      // "" is 0
    mov x0, x1
    mov x1, x2
    mov x2, #0
    bl _num_scan
    cbnz x0, 2f
3:  mov x0, #V_INT                  // non-numeric strings: 0
    mov x1, #0
    b 2f
1:  bl _h_num
    cbz x0, 9f
2:  cmp x0, #V_FLOAT
    b.eq 4f
    scvtf d0, x1
    fmov x2, d0
    b 9f
4:  mov x2, x1
    ubfx x9, x1, #52, #11
    cmp x9, #0x7ff
    csel x0, xzr, x0, eq
9:  ldp x29, x30, [sp], #16
    ret

// implode(separator, array) / implode(array) / join
HANDLER _bf_implode
    NEED 1
    ldr x9, [x19]
    cmp x9, #V_ARRAY
    b.ne 1f
    ldr x21, [x19, #8]              // implode(array [, separator])
    SARG 1
    mov x22, x0
    mov x23, x1
    b 3f
1:  NEED 2
    ARR_ARG 1, x21
    SARG 0
    mov x22, x0
    mov x23, x1
3:  mov x0, #64
    bl _sb_start
    ldr x24, [x21, #ARR_COUNT]
    ldr x25, [x21, #ARR_ENTRIES]
    mov x26, #0
4:  cmp x26, x24
    b.hs Lh_sb
    cbz x26, 5f
    mov x0, x22
    mov x1, x23
    bl _sb_put
5:  ldp x0, x1, [x25, #ENT_VAL]
    ldr x2, [x25, #ENT_VAL + 16]
    bl _val_to_str
    bl _sb_put
    add x25, x25, #ENT_SIZE
    add x26, x26, #1
    b 4b

// explode(separator, string, limit = PHP_INT_MAX)
HANDLER _bf_explode
    NEED 2
    SARG 0
    mov x21, x0
    mov x22, x1
    cbz x22, Lh_err_args
    SARG 1
    mov x23, x0
    mov x24, x1
    mov x25, #-1
    lsr x25, x25, #1
    HAS 2, 1f
    IARG 2, 0
    cmp x0, #0
    csinc x25, x0, xzr, ne          // limit 0 means 1
1:  mov x0, #4
    bl _arr_new
    cbz x0, Lh_oom
    mov x26, x0
    mov x27, #0                     // position in the string
2:  cmp x25, #0
    b.le 3f
    ldr x9, [x26, #ARR_COUNT]
    sub x10, x25, #1
    cmp x9, x10
    b.hs 4f                         // limit reached: the rest is the last piece
3:  add x0, x23, x27
    sub x1, x24, x27
    mov x2, x21
    mov x3, x22
    bl _mem_find
    tbnz x0, #63, 4f
    mov x28, x0
    mov x0, x26
    mov x1, #V_STR
    add x2, x23, x27
    mov x3, x28
    bl _h_push_value
    add x27, x27, x28
    add x27, x27, x22
    b 2b
4:  mov x0, x26
    mov x1, #V_STR
    add x2, x23, x27
    sub x3, x24, x27
    bl _h_push_value
    cmp x25, #0
    b.ge 5f
    ldr x9, [x26, #ARR_COUNT]       // negative limit: drop that many from the end
    adds x9, x9, x25
    csel x9, xzr, x9, lt
    str x9, [x26, #ARR_COUNT]
    str x9, [x26, #ARR_NEXT]
5:  mov x0, x26
    b Lh_arr

// ===========================================================================
//  Strings
// ===========================================================================
HANDLER _bf_strtoupper
    mov x21, #1
    b Lh_case
HANDLER _bf_strtolower
    mov x21, #0
Lh_case:
    NEED 1
    SARG 0
    mov x2, x21
    bl _h_case
    cbz x0, Lh_null
    b Lh_str

HANDLER _bf_ucfirst
    mov x21, #1
    b Lh_first
HANDLER _bf_lcfirst
    mov x21, #0
Lh_first:
    NEED 1
    SARG 0
    cbz x1, Lh_str
    mov x22, x0
    mov x23, x1
    mov x0, x1
    bl _h_alloc
    cbz x0, Lh_null
    mov x24, x0
    mov x1, x22
    mov x2, x23
    bl _mem_copy
    ldrb w0, [x24]
    cbz x21, 1f
    TOUPPER w0, w9
    b 2f
1:  TOLOWER w0, w9
2:  strb w0, [x24]
    mov x0, x24
    mov x1, x23
    b Lh_str

// ucwords(string, delimiters = " \t\r\n\f\v")
HANDLER _bf_ucwords
    NEED 1
    SARG 0
    mov x21, x0
    mov x22, x1
    LA x23, h_wdelims
    mov x24, #6
    cmp x20, #2
    b.lo 1f
    SARG 1
    mov x23, x0
    mov x24, x1
1:  mov x0, x22
    bl _h_alloc
    cbz x0, Lh_null
    mov x25, x0
    mov x1, x21
    mov x2, x22
    bl _mem_copy
    mov x26, #0
2:  cmp x26, x22
    b.hs 4f
    cbz x26, 3f
    sub x9, x26, #1
    ldrb w2, [x21, x9]
    mov x0, x23
    mov x1, x24
    bl _mem_chr
    tbnz x0, #63, 5f
3:  ldrb w0, [x25, x26]
    TOUPPER w0, w9
    strb w0, [x25, x26]
5:  add x26, x26, #1
    b 2b
4:  mov x0, x25
    mov x1, x22
    b Lh_str

// trim / ltrim / rtrim (string, characters = " \t\n\r\0\x0B")
HANDLER _bf_trim
    mov x21, #3
    b Lh_trim
HANDLER _bf_ltrim
    mov x21, #1
    b Lh_trim
HANDLER _bf_rtrim
    mov x21, #2
Lh_trim:
    NEED 1
    SARG 0
    mov x22, x0
    mov x23, x1
    LA x24, h_ws
    mov x25, #6
    cmp x20, #2
    b.lo 1f
    SARG 1
    mov x24, x0
    mov x25, x1
1:  mov x0, x22
    mov x1, x23
    mov x2, x24
    mov x3, x25
    mov x4, x21
    bl _h_trim
    b Lh_str

// str_repeat(string, times)
HANDLER _bf_str_repeat
    NEED 2
    SARG 0
    mov x21, x0
    mov x22, x1
    IARG 1, 0
    mov x23, x0
    tbnz x23, #63, Lh_err_args
    cbnz x22, 4f                    // str_repeat('', n) is '' at once (PHP)
    mov x23, #0
4:  mul x24, x22, x23               // no cap but the memory manager's
    umulh x9, x22, x23
    mov x0, #-1                     // overflow: certainly too big
    cbnz x9, 3f
    add x0, x24, #1
3:  bl _h_alloc
    cbz x0, Lh_null
    mov x25, x0
    mov x26, x0
1:  cbz x23, 2f
    mov x0, x26
    mov x1, x21
    mov x2, x22
    bl _mem_copy
    mov x26, x0
    sub x23, x23, #1
    b 1b
2:  mov x0, x25
    mov x1, x24
    b Lh_str

HANDLER _bf_strlen
    NEED 1
    SARG 0
    mov x0, x1
    b Lh_int

// substr(string, offset, length = null)
HANDLER _bf_substr
    NEED 2
    SARG 0
    mov x21, x0
    mov x22, x1
    IARG 1, 0
    mov x23, x0
    cmp x23, #0
    b.ge 1f
    add x23, x23, x22
    cmp x23, #0
    csel x23, xzr, x23, lt
1:  cmp x23, x22
    csel x23, x22, x23, gt
    sub x24, x22, x23
    HAS 2, 3f
    IARG 2, 0
    cmp x0, #0
    b.ge 2f
    add x0, x0, x22
    sub x0, x0, x23
    cmp x0, #0
    csel x24, xzr, x0, lt
    b 3f
2:  cmp x0, x24
    csel x24, x0, x24, lt
3:  add x0, x21, x23
    mov x1, x24
    b Lh_str

// str_contains / str_starts_with / str_ends_with (haystack, needle)
HANDLER _bf_str_contains
    mov x25, #0
    b Lh_strpos
HANDLER _bf_str_starts_with
    mov x25, #1
    b Lh_strpos
HANDLER _bf_str_ends_with
    mov x25, #2
Lh_strpos:
    NEED 2
    SARG 0
    mov x21, x0
    mov x22, x1
    SARG 1
    mov x23, x0
    mov x24, x1
    cmp x24, x22
    b.hi Lh_false
    cbnz x25, 1f
    mov x0, x21
    mov x1, x22
    mov x2, x23
    mov x3, x24
    bl _mem_find
    cmp x0, #0
    cset x0, ge
    b Lh_bool
1:  mov x0, x21
    cmp x25, #2
    b.ne 2f
    add x0, x21, x22
    sub x0, x0, x24
2:  mov x1, x23
    mov x2, x24
    bl _mem_eq
    b Lh_bool

// str_replace(search, replace, subject) — search may be an array; replace
// then may be an array too (missing replacements are "")
HANDLER _bf_str_replace
    NEED 3
    SARG 2
    mov x21, x0
    mov x22, x1
    ldr x9, [x19]
    cmp x9, #V_ARRAY
    b.eq 5f
    SARG 0
    mov x23, x0
    mov x24, x1
    SARG 1
    mov x4, x0
    mov x5, x1
    mov x0, x21
    mov x1, x22
    mov x2, x23
    mov x3, x24
    bl _h_replace
    b Lh_str
5:  ldr x23, [x19, #8]
    ldr x24, [x23, #ARR_COUNT]
    ldr x25, [x23, #ARR_ENTRIES]
    mov x26, #0
    mov x27, #0
    ldr x9, [x19, #24]
    cmp x9, #V_ARRAY
    b.ne 6f
    ldr x27, [x19, #32]
6:  cmp x26, x24
    b.hs 9f
    ldp x0, x1, [x25, #ENT_VAL]
    ldr x2, [x25, #ENT_VAL + 16]
    bl _val_to_str
    stp x0, x1, [sp, #-16]!
    cbz x27, 7f
    ldr x9, [x27, #ARR_COUNT]
    cmp x26, x9
    b.hs 71f
    ldr x9, [x27, #ARR_ENTRIES]
    mov x10, #ENT_SIZE
    madd x9, x26, x10, x9
    ldp x0, x1, [x9, #ENT_VAL]
    ldr x2, [x9, #ENT_VAL + 16]
    bl _val_to_str
    b 8f
71: LA x0, h_empty
    mov x1, #0
    b 8f
7:  SARG 1
8:  mov x4, x0
    mov x5, x1
    ldp x2, x3, [sp], #16
    mov x0, x21
    mov x1, x22
    bl _h_replace
    mov x21, x0
    mov x22, x1
    add x25, x25, #ENT_SIZE
    add x26, x26, #1
    b 6b
9:  mov x0, x21
    mov x1, x22
    b Lh_str

// nl2br(string) — "<br />" before every \r\n, \n\r, \n, \r
HANDLER _bf_nl2br
    NEED 1
    SARG 0
    mov x21, x0
    mov x22, x1
    add x0, x22, #16
    bl _sb_start
    mov x23, #0                     // i
    mov x24, #0                     // start of the pending run
1:  cmp x23, x22
    b.hs 8f
    ldrb w9, [x21, x23]
    cmp w9, #10
    b.eq 2f
    cmp w9, #13
    b.eq 2f
    add x23, x23, #1
    b 1b
2:  add x0, x21, x24
    sub x1, x23, x24
    bl _sb_put
    SLIT "<br />", 6
    bl _sb_put
    ldrb w25, [x21, x23]
    add x26, x23, #1
    cmp x26, x22
    b.hs 3f
    ldrb w9, [x21, x26]
    cmp w9, #10
    b.eq 4f
    cmp w9, #13
    b.ne 3f
4:  cmp w9, w25
    b.eq 3f
    add x26, x26, #1
3:  mov x24, x23                    // the newline bytes start the next run
    mov x23, x26
    b 1b
8:  add x0, x21, x24
    sub x1, x22, x24
    bl _sb_put
    b Lh_sb

// e(value) — Htmlable values come back as they are
HANDLER _bf_e
    NEED 1
    ldr x9, [x19]
    cmp x9, #V_HTML
    b.ne Lh_escape
    ldr x0, [x19, #8]
    ldr x1, [x19, #16]
    b Lh_str
HANDLER _bf_htmlspecialchars
Lh_escape:
    NEED 1
    SARG 0
    bl _h_escape
    b Lh_str

HANDLER _bf_json_encode
    NEED 1
    ARG 0
    bl _val_json
    cbz x1, Lh_false                // INF / NAN / bad UTF-8: false
    b Lh_str

// number_format(num, decimals = 0, decimal_separator = ".", thousands_separator = ",")
// PHP's two paths: ints (and floats >= 2^52 that fit) are formatted exactly,
// rounding half up for negative decimals; other floats are rounded with
// round() and printed with "%.*F" (php_conv_fp: at most 318 digits, then
// zeros)
HANDLER _bf_number_format
    NEED 1
    NARG 0
    mov x27, x0
    mov x28, x1
    IARG 1, 0
    mov x21, x0                     // decimals
    mov x9, #65536                  // keep the output in reason
    cmp x21, x9
    b.gt Lh_err_args
    LA x23, h_dot
    mov x24, #1
    HAS 2, 1f
    SARG 2
    mov x23, x0
    mov x24, x1
1:  LA x25, h_comma
    mov x26, #1
    HAS 3, 2f
    SARG 3
    mov x25, x0
    mov x26, x1
2:  cmp x27, #V_INT
    b.eq 10f
    fmov d0, x28                    // a float >= 2^52 that fits: the int path
    fabs d1, d0
    movz x9, #0x4330, lsl #48       // 2^52
    fmov d2, x9
    fcmp d1, d2
    b.lt 20f
    movz x9, #0x43e0, lsl #48       // 2^63
    fmov d2, x9
    fcmp d0, d2
    b.ge 20f
    fneg d2, d2
    fcmp d0, d2
    b.lt 20f
    fcvtzs x28, d0
// ints: x28 = n
10: lsr x22, x28, #63               // negative
    cmp x28, #0
    cneg x27, x28, lt               // |n| as unsigned (INT64_MIN stays 2^63)
    tbz x21, #63, 13f
    cmn x21, #19                    // round to tens, hundreds, ...
    b.ge 11f
    mov x27, #0
    b 12f
11: neg x9, x21
    LA x10, h_pow10
    ldr x10, [x10, x9, lsl #3]      // power
    lsr x11, x10, #1                // half
    udiv x12, x27, x10
    msub x13, x12, x10, x27         // rest
    mul x27, x12, x10
    cmp x13, x11
    b.lo 12f
    add x27, x27, x10               // (wraps like PHP's unsigned math)
12: cmp x27, #0
    csel x22, xzr, x22, eq
13: mov x0, x27
    mov x1, #10
    mov x2, #0
    TLA x3, T_h_numbuf
    bl _h_utoa
    mov x1, x0                      // integral digits
    TLA x0, T_h_numbuf
    mov x2, #0                      // no fraction digits
    mov x3, #0
    b 40f
// floats: x28 = bits
20: and x9, x28, #0x7fffffffffffffff
    ubfx x10, x28, #52, #11         // nan / inf (no sign)
    cmp x10, #0x7ff
    b.ne 21f
    and x9, x28, #0xfffffffffffff
    LSTR x0, "inf"
    cbz x9, 211f
    LSTR x0, "nan"
211: mov x1, #3
    b Lh_str
21: lsr x22, x28, #63               // negative (0 and -0 are not)
    cbnz x9, 22f
    mov x22, #0
22: mov x0, x9                      // round(|d|, decimals)
    mov x1, x21
    mov x2, #1
    bl _flt_round
    lsl x9, x0, #1
    cmp x9, #0
    csel x22, xzr, x22, eq
    mov x27, x0
    mov x0, #720
    bl _h_alloc
    cbz x0, Lh_null
    mov x28, x0
    cmp x21, #0
    csel x21, xzr, x21, lt
    mov x0, x27
    mov x1, #70                     // 'F'
    mov x2, x21
    mov x3, x28
    bl _flt_conv_fp
    mov x9, x0                      // length
    mov x1, x0
    mov x2, #0
    mov x3, #0
    cbz x21, 24f
    mov x10, #0                     // the point
23: ldrb w11, [x28, x10]
    cmp w11, #46
    b.eq 231f
    add x10, x10, #1
    b 23b
231: mov x1, x10
    add x2, x28, x10
    add x2, x2, #1
    sub x3, x9, x10
    sub x3, x3, #1
24: mov x0, x28
// emit: x0/x1 integral digits, x2/x3 fraction digits, x21 decimals, x22 sign
40: mov x27, x0
    mov x28, x1
    mov x19, x2
    mov x20, x3
    cmp x21, #0
    csel x9, x21, xzr, gt
    add x0, x28, x28
    add x0, x0, x9
    add x0, x0, #16
    bl _sb_start
    cbz x22, 41f
    mov x0, #45
    bl _sb_byte
41: mov x9, #3                      // first group: 1-3 digits
    udiv x10, x28, x9
    msub x10, x10, x9, x28
    cbnz x10, 42f
    mov x10, #3
42: mov x0, x27
    mov x1, x10
    add x27, x27, x10
    sub x28, x28, x10
    bl _sb_put
43: cbz x28, 44f
    mov x0, x25
    mov x1, x26
    bl _sb_put
    mov x0, x27
    mov x1, #3
    bl _sb_put
    add x27, x27, #3
    sub x28, x28, #3
    b 43b
44: cmp x21, #0
    b.le Lh_sb
    mov x0, x23
    mov x1, x24
    bl _sb_put
    mov x0, x19
    mov x1, x20
    bl _sb_put
    mov x0, #48
    sub x1, x21, x20
    bl _sb_fill
    b Lh_sb

// max(...) / min(...) — one array (zend_hash_minmax), two values (PHP's
// frameless max/min: ints and floats compared as numbers when exact), or
// more (the int / float / generic loop of PHP_FUNCTION(max))
HANDLER _bf_max
    mov x21, #1
    b Lh_extreme
HANDLER _bf_min
    mov x21, #-1
Lh_extreme:
    NEED 1
    cmp x20, #2
    b.eq 20f
    b.hi 30f
    ARR_ARG 0, x9                   // one array
    ldr x24, [x9, #ARR_COUNT]
    ldr x22, [x9, #ARR_ENTRIES]
    add x22, x22, #ENT_VAL
    cbz x24, Lh_err_args
    mov x25, x22
    add x26, x22, #ENT_SIZE
    sub x27, x24, #1
1:  cbz x27, 90f
    ldp x0, x1, [x25]               // compare(best, candidate) * -dir > 0
    ldr x2, [x25, #16]
    ldp x3, x4, [x26]
    ldr x5, [x26, #16]
    bl _val_compare
    neg x9, x21
    mul x0, x0, x9
    cmp x0, #0
    csel x25, x26, x25, gt
    add x26, x26, #ENT_SIZE
    sub x27, x27, #1
    b 1b
// two values: lhs wins when (max) lhs >= rhs / (min) lhs < rhs
20: add x26, x19, #24
    ldp x9, x22, [x19]
    ldp x10, x23, [x26]
    cmp x9, #V_INT
    b.ne 23f
    cmp x10, #V_INT
    b.ne 21f
    cmp x22, x23
    cset x0, ge
    cset x1, lt
    b 28f
21: cmp x10, #V_FLOAT
    b.ne 27f
    mov x0, x22
    bl _h_exact
    cbz x0, 27f
    fmov d0, x1
    fmov d1, x23
    b 26f
23: cmp x9, #V_FLOAT
    b.ne 27f
    fmov d0, x22
    cmp x10, #V_FLOAT
    b.ne 24f
    fmov d1, x23
    b 26f
24: cmp x10, #V_INT
    b.ne 27f
    mov x0, x23
    bl _h_exact
    cbz x0, 27f
    fmov d0, x22
    fmov d1, x1
26: fcmp d0, d1
    cset x0, ge
    cset x1, mi
    b 28f
27: ldp x0, x1, [x19]               // generic: compare(lhs, rhs)
    ldr x2, [x19, #16]
    ldp x3, x4, [x26]
    ldr x5, [x26, #16]
    bl _val_compare
    cmp x0, #0
    cset x1, lt
    cset x0, ge
28: cmp x21, #0                     // x0: max picks lhs, x1: min picks lhs
    csel x0, x0, x1, gt
    cmp x0, #0
    csel x25, x19, x26, ne
    b 90f
// three or more: x27 mode 0 int (x28 = best int), 1 float (x28 = bits), 2 generic
30: mov x25, x19
    mov x26, #1
    ldp x9, x28, [x19]
    mov x27, #2
    cmp x9, #V_INT
    b.ne 31f
    mov x27, #0
    b 32f
31: cmp x9, #V_FLOAT
    b.ne 32f
    mov x27, #1
32: cmp x26, x20
    b.hs 90f
    mov x9, #24
    madd x22, x26, x9, x19          // args[i]
    ldp x9, x23, [x22]
    cmp x27, #1
    b.lo 33f
    b.eq 35f
    b 38f
33: cmp x9, #V_INT                  // int mode
    b.ne 34f
    cmp x21, #0
    b.lt 331f
    cmp x28, x23
    b.ge 39f
    b 332f
331: cmp x28, x23
    b.le 39f
332: mov x28, x23
    mov x25, x22
    b 39f
34: cmp x9, #V_FLOAT
    b.ne 37f
    mov x0, x28
    bl _h_exact
    cbz x0, 37f
    mov x28, x1
    mov x27, #1
    ldp x9, x23, [x22]
35: cmp x9, #V_FLOAT                // float mode
    b.ne 36f
    fmov d1, x23
    b 351f
36: cmp x9, #V_INT
    b.ne 37f
    mov x0, x23
    bl _h_exact
    cbz x0, 37f
    fmov d1, x1
351: fmov d0, x28                   // max: cur < x, min: cur > x
    cmp x21, #0
    b.lt 352f
    fcmp d0, d1
    b.mi 353f
    b 39f
352: fcmp d1, d0
    b.mi 353f
    b 39f
353: fmov x28, d1
    mov x25, x22
    b 39f
37: mov x27, #2                     // generic: compare(args[i], best) * dir > 0
38: ldp x0, x1, [x22]
    ldr x2, [x22, #16]
    ldp x3, x4, [x25]
    ldr x5, [x25, #16]
    bl _val_compare
    mul x0, x0, x21
    cmp x0, #0
    csel x25, x22, x25, gt
39: add x26, x26, #1
    b 32b
90: ldp x0, x1, [x25]
    ldr x2, [x25, #16]
    b Lh_value

// floatval / doubleval: the (float) cast
HANDLER _bf_floatval
    NEED 1
    ARG 0
    bl _val_to_float
    b Lh_float

HANDLER _bf_is_float
    NEED 1
    ldr x9, [x19]
    cmp x9, #V_FLOAT
    cset x0, eq
    b Lh_bool

HANDLER _bf_pi
    movz x0, #0x2d18
    movk x0, #0x5444, lsl #16
    movk x0, #0x21fb, lsl #32
    movk x0, #0x4009, lsl #48
    b Lh_float

HANDLER _bf_sqrt
    NEED 1
    DARG 0
    bl _m_sqrt
    b Lh_float

HANDLER _bf_is_finite
    NEED 1
    DARG 0
    ubfx x9, x0, #52, #11
    cmp x9, #0x7ff
    cset x0, ne
    b Lh_bool

HANDLER _bf_is_infinite
    NEED 1
    DARG 0
    lsl x9, x0, #1
    movz x10, #0xffe0, lsl #48
    cmp x9, x10
    cset x0, eq
    b Lh_bool

HANDLER _bf_is_nan
    NEED 1
    DARG 0
    lsl x9, x0, #1
    movz x10, #0xffe0, lsl #48
    cmp x9, x10
    cset x0, hi
    b Lh_bool

// fdiv: IEEE division (no error for 0)
HANDLER _bf_fdiv
    NEED 2
    DARG 0
    mov x21, x0
    DARG 1
    fmov d0, x21
    fmov d1, x0
    fdiv d2, d0, d1
    fmov x0, d2
    fcmp d2, d2                     // 0/0, inf/inf: x86-64's default NaN
    b.vc Lh_float
    fcmp d0, d1
    b.vs Lh_float
    movz x0, #0xfff8, lsl #48
    b Lh_float

HANDLER _bf_fmod
    NEED 2
    DARG 0
    mov x21, x0
    DARG 1
    mov x1, x0
    mov x0, x21
    bl _flt_fmod
    b Lh_float

// pow(base, exp): the ** operator
HANDLER _bf_pow
    NEED 2
    ARG 1
    mov x3, x0
    mov x4, x1
    mov x5, x2
    ARG 0
    bl _val_pow
    b Lh_value

// The C math functions PHP calls: musl's, bit for bit (Libm.arm64.s)
.macro LIBM1 name, fn
HANDLER \name
    NEED 1
    DARG 0
    bl \fn
    b Lh_float
.endm
.macro LIBM2 name, fn
HANDLER \name
    NEED 2
    DARG 0
    mov x21, x0
    DARG 1
    mov x1, x0
    mov x0, x21
    bl \fn
    b Lh_float
.endm
LIBM1 _bf_exp, _m_exp
LIBM1 _bf_expm1, _m_expm1
LIBM1 _bf_log10, _m_log10
LIBM1 _bf_log1p, _m_log1p
LIBM1 _bf_sin, _m_sin
LIBM1 _bf_cos, _m_cos
LIBM1 _bf_tan, _m_tan
LIBM1 _bf_asin, _m_asin
LIBM1 _bf_acos, _m_acos
LIBM1 _bf_atan, _m_atan
LIBM1 _bf_sinh, _m_sinh
LIBM1 _bf_cosh, _m_cosh
LIBM1 _bf_tanh, _m_tanh
LIBM1 _bf_asinh, _m_asinh
LIBM1 _bf_acosh, _m_acosh
LIBM1 _bf_atanh, _m_atanh
LIBM2 _bf_atan2, _m_atan2
LIBM2 _bf_hypot, _m_hypot

// log(num, base = M_E): base 2 → log2, 10 → log10, 1 → NAN, <= 0 → error,
// else log(num) / log(base)
HANDLER _bf_log
    NEED 1
    DARG 0
    mov x21, x0
    cmp x20, #2
    b.hs 1f
    bl _m_log
    b Lh_float
1:  DARG 1
    mov x22, x0
    fmov d0, x22
    fmov d1, #2.0
    fcmp d0, d1
    b.ne 2f
    mov x0, x21
    bl _m_log2
    b Lh_float
2:  fmov d1, #10.0
    fcmp d0, d1
    b.ne 3f
    mov x0, x21
    bl _m_log10
    b Lh_float
3:  fmov d1, #1.0
    fcmp d0, d1
    b.ne 4f
    movz x0, #0x7ff8, lsl #48       // ZEND_NAN
    b Lh_float
4:  fcmp d0, #0.0
    b.hi 5f
    b.vs 5f
    LSTR x0, "log(): Argument #2 ($base) must be greater than 0"
    bl _val_set_error
    b Lh_null
5:  mov x0, x21
    bl _m_log
    mov x21, x0
    mov x0, x22
    bl _m_log
    fmov d0, x21
    fmov d1, x0
    fdiv d2, d0, d1
    fcmp d2, d2                     // inf/inf: x86's default NaN
    b.vc 6f
    fcmp d0, d1
    b.vs 6f
    movz x0, #0xfff8, lsl #48
    b Lh_float
6:  fmov x0, d2
    b Lh_float

// deg2rad: (num / 180.0) * M_PI; rad2deg: (num / M_PI) * 180.0
HANDLER _bf_deg2rad
    NEED 1
    DARG 0
    fmov d0, x0
    movz x9, #0x4066, lsl #48       // 180.0
    movk x9, #0x8000, lsl #32
    fmov d1, x9
    fdiv d0, d0, d1
    movz x9, #0x2d18
    movk x9, #0x5444, lsl #16
    movk x9, #0x21fb, lsl #32
    movk x9, #0x4009, lsl #48       // M_PI
    fmov d1, x9
    fmul d0, d0, d1
    fmov x0, d0
    b Lh_float

HANDLER _bf_rad2deg
    NEED 1
    DARG 0
    fmov d0, x0
    movz x9, #0x2d18
    movk x9, #0x5444, lsl #16
    movk x9, #0x21fb, lsl #32
    movk x9, #0x4009, lsl #48       // M_PI
    fmov d1, x9
    fdiv d0, d0, d1
    movz x9, #0x4066, lsl #48       // 180.0
    movk x9, #0x8000, lsl #32
    fmov d1, x9
    fmul d0, d0, d1
    fmov x0, d0
    b Lh_float

// floor / ceil: always a float
HANDLER _bf_floor
    NEED 1
    NARG 0
    bl _h_as_dbl
    fmov d0, x0
    frintm d0, d0
    fmov x0, d0
    b Lh_float

HANDLER _bf_ceil
    NEED 1
    NARG 0
    bl _h_as_dbl
    fmov d0, x0
    frintp d0, d0
    fmov x0, d0
    b Lh_float

// round(num, precision = 0, mode = PHP_ROUND_HALF_UP): always a float
HANDLER _bf_round
    NEED 1
    NARG 0
    mov x21, x0
    mov x22, x1
    IARG 1, 0
    mov x9, #0x7fffffff             // as a C int
    cmp x0, x9
    csel x0, x9, x0, gt
    mov x9, #-0x80000000
    cmp x0, x9
    csel x23, x9, x0, lt
    IARG 2, 1
    mov x24, x0
    sub x9, x24, #1
    cmp x9, #3
    b.hi 2f
    mov x0, x21
    mov x1, x22
    bl _h_as_dbl
    cmp x21, #V_INT                 // an int with precision >= 0 is exact
    b.ne 1f
    tbz x23, #63, Lh_float
1:  mov x1, x23
    mov x2, x24
    bl _flt_round
    b Lh_float
2:  LSTR x0, "round(): Argument #3 ($mode) must be a valid rounding mode (RoundingMode::*)"
    bl _val_set_error
    b Lh_null

// intdiv(int, int)
HANDLER _bf_intdiv
    NEED 2
    ARG 0
    bl _h_long
    cbz x1, Lh_err_args
    mov x21, x0
    ARG 1
    bl _h_long
    cbz x1, Lh_err_args
    cbz x0, 1f
    cmn x0, #1
    b.ne 3f
    mov x9, #0x8000000000000000
    cmp x21, x9
    b.eq 2f
3:  sdiv x0, x21, x0
    b Lh_int
1:  LSTR x0, "Division by zero"
    bl _val_set_error
    b Lh_null
2:  LSTR x0, "Division of PHP_INT_MIN by -1 is not an integer"
    bl _val_set_error
    b Lh_null

// (int, ok) _h_long(t, a, b) — Z_PARAM_LONG: floats must be finite and in
// range (then truncated)
_h_long:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _h_num
    cbz x0, 8f
    cmp x0, #V_INT
    b.eq 7f
    fmov d0, x1                     // -2^63 <= d < 2^63 (false for NAN)
    movz x9, #0x43e0, lsl #48
    fmov d1, x9
    fcmp d0, d1
    b.ge 8f
    fneg d1, d1
    fcmp d0, d1
    b.lt 8f
    fcvtzs x1, d0
7:  mov x0, x1
    mov x1, #1
    ldp x29, x30, [sp], #16
    ret
8:  mov x0, #0
    mov x1, #0
    ldp x29, x30, [sp], #16
    ret

// abs(int|float): abs(PHP_INT_MIN) is a float
HANDLER _bf_abs
    NEED 1
    NARG 0
    cmp x0, #V_FLOAT
    b.eq 1f
    cmp x1, #0
    cneg x0, x1, lt
    tbz x0, #63, Lh_int
    movz x0, #0x43e0, lsl #48       // 2^63
    b Lh_float
1:  and x0, x1, #0x7fffffffffffffff
    b Lh_float

// str_pad(string, length, pad_string = " ", pad_type = STR_PAD_RIGHT)
HANDLER _bf_str_pad
    NEED 2
    SARG 0
    mov x21, x0
    mov x22, x1
    IARG 1, 0
    mov x23, x0
    LA x24, h_space
    mov x25, #1
    cmp x20, #3
    b.lo 1f
    SARG 2
    mov x24, x0
    mov x25, x1
    cbz x25, Lh_err_args
1:  IARG 3, 1
    mov x26, x0
    subs x27, x23, x22              // padding needed
    b.le 5f
    mov x28, x27                    // STR_PAD_LEFT (0): all on the left
    cbz x26, 2f
    mov x28, #0                     // STR_PAD_RIGHT (1)
    cmp x26, #2
    b.ne 2f
    lsr x28, x27, #1                // STR_PAD_BOTH (2)
2:  mov x0, x23
    bl _sb_start
    mov x0, x24
    mov x1, x25
    mov x2, x28
    bl _sb_cycle
    mov x0, x21
    mov x1, x22
    bl _sb_put
    mov x0, x24
    mov x1, x25
    sub x2, x27, x28
    bl _sb_cycle
    b Lh_sb
5:  mov x0, x21
    mov x1, x22
    b Lh_str

HANDLER _bf_strrev
    NEED 1
    SARG 0
    mov x21, x0
    mov x22, x1
    mov x0, x22
    bl _h_alloc
    cbz x0, Lh_null
    mov x9, #0
1:  cmp x9, x22
    b.hs 2f
    sub x10, x22, x9
    sub x10, x10, #1
    ldrb w11, [x21, x10]
    strb w11, [x0, x9]
    add x9, x9, #1
    b 1b
2:  mov x1, x22
    b Lh_str

// sprintf(format, ...values) — %[argnum$][flags][width][.precision]spec,
// flags - + 0 space 'c; specs s d u c x X o b, and e E f F g G on integers
HANDLER _bf_sprintf
    NEED 1
    SARG 0
    mov x21, x0                     // format
    mov x22, x1
    add x0, x22, #32
    bl _sb_start
    mov x23, #0                     // position in the format
    mov x24, #1                     // next sequential argument
    TLA x26, T_h_spec
1:  add x0, x21, x23
    sub x1, x22, x23
    mov x2, #37
    bl _mem_chr
    tbnz x0, #63, 90f
    mov x25, x0
    add x0, x21, x23
    mov x1, x25
    bl _sb_put
    add x23, x23, x25
    add x23, x23, #1                // past the '%'
    cmp x23, x22
    b.hs 98f
    ldrb w9, [x21, x23]
    cmp w9, #37
    b.ne 2f
    mov x0, #37
    bl _sb_byte
    add x23, x23, #1
    b 1b
2:  str xzr, [x26, #SP_LEFT]
    str xzr, [x26, #SP_PLUS]
    mov x9, #32
    str x9, [x26, #SP_PAD]
    str xzr, [x26, #SP_WIDTH]
    mov x9, #-1
    str x9, [x26, #SP_PREC]
    str xzr, [x26, #SP_ARGN]
    mov x0, x21                     // argnum$
    mov x1, x23
    mov x2, x22
    bl _h_digits
    cmp x1, x23
    b.eq 3f
    cmp x1, x22
    b.hs 3f
    ldrb w9, [x21, x1]
    cmp w9, #36
    b.ne 3f
    cbz x0, 98f
    str x0, [x26, #SP_ARGN]
    add x23, x1, #1
3:  cmp x23, x22                    // flags
    b.hs 98f
    ldrb w9, [x21, x23]
    cmp w9, #45
    b.ne 31f
    mov x10, #1
    str x10, [x26, #SP_LEFT]
    b 39f
31: cmp w9, #43
    b.ne 32f
    mov x10, #1
    str x10, [x26, #SP_PLUS]
    b 39f
32: cmp w9, #48
    b.eq 33f
    cmp w9, #32
    b.ne 34f
33: str x9, [x26, #SP_PAD]
    b 39f
34: cmp w9, #39
    b.ne 4f
    add x23, x23, #1
    cmp x23, x22
    b.hs 98f
    ldrb w9, [x21, x23]
    str x9, [x26, #SP_PAD]
39: add x23, x23, #1
    b 3b
4:  mov x0, x21                     // width
    mov x1, x23
    mov x2, x22
    bl _h_digits
    str x0, [x26, #SP_WIDTH]
    mov x23, x1
    cmp x23, x22
    b.hs 98f
    ldrb w9, [x21, x23]
    cmp w9, #46
    b.ne 5f
    mov x0, x21                     // .precision
    add x1, x23, #1
    mov x2, x22
    bl _h_digits
    str x0, [x26, #SP_PREC]
    mov x23, x1
5:  cmp x23, x22
    b.hs 98f
    ldrb w27, [x21, x23]            // the conversion
    add x23, x23, #1
    ldr x9, [x26, #SP_ARGN]
    cbnz x9, 51f
    mov x9, x24
    add x24, x24, #1
51: cmp x9, x20
    b.hs 97f
    mov x10, #24
    madd x28, x9, x10, x19          // its argument
    cmp w27, #115
    b.eq 60f
    cmp w27, #100
    b.eq 61f
    cmp w27, #117
    b.eq 62f
    cmp w27, #120
    b.eq 63f
    cmp w27, #88
    b.eq 64f
    cmp w27, #111
    b.eq 65f
    cmp w27, #98
    b.eq 66f
    cmp w27, #99
    b.eq 67f
    cmp w27, #102
    b.eq 70f
    cmp w27, #70
    b.eq 70f
    cmp w27, #101
    b.eq 70f
    cmp w27, #69
    b.eq 70f
    cmp w27, #103
    b.eq 70f
    cmp w27, #71
    b.eq 70f
    b 98f
60: ldp x0, x1, [x28]               // %s
    ldr x2, [x28, #16]
    bl _val_to_str
    ldr x9, [x26, #SP_PREC]
    tbnz x9, #63, 601f
    cmp x1, x9
    csel x1, x9, x1, hi
601: mov x2, x0
    mov x3, x1
    mov x0, #0
    mov x1, #0
    bl _h_sp_emit
    b 1b
61: ldp x0, x1, [x28]               // %d
    ldr x2, [x28, #16]
    bl _val_to_int
    mov x27, x0
    cmp x0, #0
    cneg x0, x0, lt
    mov x1, #10
    mov x2, #0
    TLA x3, T_h_numbuf
    bl _h_utoa
    mov x3, x0
    TLA x2, T_h_numbuf
    tbz x27, #63, 611f
    LA x0, h_minus
    mov x1, #1
    b 613f
611: ldr x9, [x26, #SP_PLUS]
    cbz x9, 612f
    LA x0, h_plus
    mov x1, #1
    b 613f
612: mov x0, #0
    mov x1, #0
613: bl _h_sp_emit
    b 1b
62: mov x25, #10                    // %u
    mov x27, #0
    b 69f
63: mov x25, #16                    // %x
    mov x27, #0
    b 69f
64: mov x25, #16                    // %X
    mov x27, #1
    b 69f
65: mov x25, #8                     // %o
    mov x27, #0
    b 69f
66: mov x25, #2                     // %b
    mov x27, #0
69: ldp x0, x1, [x28]
    ldr x2, [x28, #16]
    bl _val_to_int
    mov x1, x25
    mov x2, x27
    TLA x3, T_h_numbuf
    bl _h_utoa
    mov x3, x0
    TLA x2, T_h_numbuf
    mov x0, #0
    mov x1, #0
    bl _h_sp_emit
    b 1b
// %e %E %f %F %g %G: php_sprintf_appenddouble
70: ldp x0, x1, [x28]
    ldr x2, [x28, #16]
    bl _val_to_float
    mov x25, x0
    ldr x28, [x26, #SP_PREC]        // precision: 6 by default, at most 53
    tbz x28, #63, 71f
    mov x28, #6
71: cmp x28, #53
    mov x9, #53
    csel x28, x9, x28, gt
    ubfx x9, x25, #52, #11
    cmp x9, #0x7ff
    b.eq 78f
    mov x0, #400
    bl _h_alloc
    cbz x0, Lh_null
    mov x3, x0
    str x3, [sp, #-16]!
    orr w9, w27, #0x20
    cmp w9, #103
    b.eq 72f
    mov x0, x25                     // e E f F
    mov w1, w27
    cmp w27, #102
    mov w9, #70
    csel w1, w9, w1, eq
    mov x2, x28
    bl _flt_conv_fp
    mov x3, x0
    ldr x2, [sp], #16
    cbz x1, 74f
    b 73f
72: cmp x28, #0                     // g G: zend_gcvt, precision 0 means 1
    csinc x1, x28, xzr, ne
    mov w2, #101
    cmp w27, #71
    mov w9, #69
    csel w2, w9, w2, eq
    mov x0, x25
    bl _flt_gcvt
    mov x3, x0
    ldr x2, [sp], #16
    ldrb w9, [x2]
    cmp w9, #45
    b.ne 74f
    add x2, x2, #1
    sub x3, x3, #1
73: LA x0, h_minus
    mov x1, #1
    b 76f
74: ldr x9, [x26, #SP_PLUS]
    cbz x9, 75f
    LA x0, h_plus
    mov x1, #1
    b 76f
75: mov x0, #0
    mov x1, #0
76: bl _h_sp_emit
    b 1b
// NaN / INF / -INF: never padded to the width; with '0' padding and a sign
// the sign replaces the first character
78: and x9, x25, #0xfffffffffffff
    cbz x9, 781f
    LSTR x0, "NaN"
    mov x1, #3
    mov x2, #0                      // not negative
    b 782f
781: LSTR x0, "-INF"
    mov x1, #4
    mov x2, #1
    tbnz x25, #63, 782f
    add x0, x0, #1
    mov x1, #3
    mov x2, #0
782: ldr x9, [x26, #SP_PLUS]
    orr x9, x9, x2
    cbz x9, 783f
    ldr x10, [x26, #SP_LEFT]
    cbnz x10, 783f
    ldr x10, [x26, #SP_PAD]
    cmp x10, #48
    b.ne 783f
    mov x27, x0
    mov x28, x1
    mov w0, #45
    mov w9, #43
    cmp x2, #0
    csel w0, w9, w0, eq
    bl _sb_byte
    add x0, x27, #1
    sub x1, x28, #1
783: bl _sb_put
    b 1b
67: ldp x0, x1, [x28]               // %c
    ldr x2, [x28, #16]
    bl _val_to_int
    bl _sb_byte
    b 1b
90: add x0, x21, x23
    sub x1, x22, x23
    bl _sb_put
    b Lh_sb
97: LSTR x0, "sprintf(): too few arguments"
    bl _val_set_error
    b Lh_null
98: LSTR x0, "sprintf(): invalid format"
    bl _val_set_error
    b Lh_null

// ===========================================================================
//  Str::
// ===========================================================================
HANDLER _bf_str_length
    NEED 1
    SARG 0
    bl _h_cp_count
    b Lh_int

// Str::limit(value, limit = 100, end = '...', preserveWords = false)
HANDLER _bf_str_limit
    NEED 1
    SARG 0
    mov x21, x0
    mov x22, x1
    IARG 1, 100
    cmp x0, #0
    csel x23, xzr, x0, lt
    LA x24, h_dots
    mov x25, #3
    cmp x20, #3
    b.lo 1f
    SARG 2
    mov x24, x0
    mov x25, x1
1:  mov x26, #0
    cmp x20, #4
    b.lo 2f
    ARG 3
    bl _val_truthy
    mov x26, x0
2:  mov x0, x21
    mov x1, x22
    bl _h_cp_count
    cmp x0, x23
    b.gt 3f
    mov x0, x21
    mov x1, x22
    b Lh_str
3:  mov x0, x21
    mov x1, x22
    mov x2, x23
    bl _h_cp_offset
    mov x27, x0                     // cut position
    mov x0, x21
    mov x1, x27
    LA x2, h_ws
    mov x3, #6
    mov x4, #2
    bl _h_trim
    cbz x26, 5f
    ldrb w9, [x21, x27]             // preserveWords: a cut inside a word
    cmp w9, #32                     // backs up to the last whitespace
    b.eq 5f
    mov x9, x1
4:  cbz x9, 5f
    sub x9, x9, #1
    ldrb w10, [x0, x9]
    cmp w10, #32
    b.eq 41f
    sub w11, w10, #9
    cmp w11, #4
    b.hi 4b
41: mov x1, x9
5:  mov x2, x24
    mov x3, x25
    bl _h_concat
    cbz x0, Lh_null
    b Lh_str

// Str::title(value) — mb_convert_case(MB_CASE_TITLE), ASCII letters
HANDLER _bf_str_title
    NEED 1
    SARG 0
    mov x21, x0
    mov x22, x1
    mov x0, x22
    bl _h_alloc
    cbz x0, Lh_null
    mov x23, x0
    mov x24, #0                     // i
    mov x25, #0                     // inside a word
1:  cmp x24, x22
    b.hs 8f
    ldrb w0, [x21, x24]
    orr w9, w0, #32
    sub w9, w9, #97
    cmp w9, #26
    b.hs 3f
    cbz x25, 2f
    TOLOWER w0, w9
    b 7f
2:  TOUPPER w0, w9
    mov x25, #1
    b 7f
3:  cmp w0, #39                     // case-ignorable: ' . : ^ `
    b.eq 7f
    cmp w0, #46
    b.eq 7f
    cmp w0, #58
    b.eq 7f
    cmp w0, #94
    b.eq 7f
    cmp w0, #96
    b.eq 7f
    cmp w0, #0x80                   // UTF-8 bytes count as letters
    cset x25, hs
7:  strb w0, [x23, x24]
    add x24, x24, #1
    b 1b
8:  mov x0, x23
    mov x1, x22
    b Lh_str

// Str::slug(title, separator = '-') — ASCII; other bytes are dropped
HANDLER _bf_str_slug
    NEED 1
    SARG 0
    mov x21, x0
    mov x22, x1
    LA x23, h_dash
    mov x24, #1
    cmp x20, #2
    b.lo 1f
    SARG 1
    mov x23, x0
    mov x24, x1
1:  mov x25, #45                    // the "flip" separator becomes a boundary
    cmp x24, #1
    b.ne 2f
    ldrb w9, [x23]
    cmp w9, #45
    b.ne 2f
    mov x25, #95
2:  mov x0, x21                     // '@' → separator "at" separator
    mov x1, x22
    LA x2, h_at
    mov x3, #1
    LA x4, h_sp_at
    mov x5, #4
    bl _h_replace
    mov x21, x0
    mov x22, x1
    add x0, x22, #8
    bl _sb_start
    mov x26, #0                     // i
    mov x27, #0                     // a boundary is pending
    mov x28, #0                     // output is non-empty
3:  cmp x26, x22
    b.hs Lh_sb
    ldrb w9, [x21, x26]
    add x26, x26, #1
    sub w10, w9, #48
    cmp w10, #10
    b.lo 5f
    orr w10, w9, #32
    sub w10, w10, #97
    cmp w10, #26
    b.lo 5f
    cmp w9, #32
    b.eq 4f
    sub w10, w9, #9
    cmp w10, #5
    b.lo 4f
    cmp w9, w25
    b.eq 4f
    mov x0, x23
    mov x1, x24
    mov x2, x9
    bl _mem_chr
    tbnz x0, #63, 3b                // punctuation: dropped
4:  mov x27, #1
    b 3b
5:  TOLOWER w9, w10
    mov x19, x9
    cbz x27, 6f
    cbz x28, 6f
    mov x0, x23
    mov x1, x24
    bl _sb_put
6:  mov x27, #0
    mov x28, #1
    mov x0, x19
    bl _sb_byte
    b 3b

// Str::plural(value, count = 2) — English subset: irregulars, uncountables,
// -y → -ies, -s/-x/-z/-ch/-sh → -es, else -s; an all-caps word stays all caps
HANDLER _bf_str_plural
    NEED 1
    SARG 0
    mov x21, x0
    mov x22, x1
    cmp x20, #2
    b.lo 1f
    ldr x9, [x19, #24]
    cmp x9, #V_ARRAY
    b.ne 12f
    ARG 1
    bl _val_count
    b 13f
12: IARG 1, 2
13: cmp x0, #0
    cneg x0, x0, lt
    cmp x0, #1
    b.eq 99f
1:  cbz x22, 99f
    sub x9, x22, #1
    ldrb w23, [x21, x9]
    orr w24, w23, #32               // last byte, lower case
    sub w9, w23, #48
    cmp w9, #10
    b.lo 11f
    sub w9, w24, #97
    cmp w9, #26
    b.hs 99f                        // must end in a letter or digit
11: LA x25, h_uncount
2:  ldr x2, [x25]
    cbz x2, 3f
    mov x0, x21
    mov x1, x22
    bl _h_ieq
    cbnz x0, 99f
    add x25, x25, #8
    b 2b
3:  mov x26, #1                     // all caps (no lower-case letter)?
    mov x9, #0
31: cmp x9, x22
    b.hs 32f
    ldrb w10, [x21, x9]
    add x9, x9, #1
    sub w10, w10, #97
    cmp w10, #26
    b.hs 31b
    mov x26, #0
32: LA x25, h_irregular
33: ldr x2, [x25]
    cbz x2, 4f
    mov x0, x21
    mov x1, x22
    bl _h_ieq
    cbnz x0, 34f
    add x25, x25, #16
    b 33b
34: ldr x23, [x25, #8]              // irregular plural, in the word's case
    mov x0, x23
    bl _str_len
    mov x1, x0
    mov x0, x23
    cbnz x26, 36f
    ldrb w9, [x21]
    sub w9, w9, #65
    cmp w9, #26
    b.hs Lh_str
    bl _h_ucfirst_copy
    cbz x0, Lh_null
    b Lh_str
36: mov x2, #1
    bl _h_case
    cbz x0, Lh_null
    b Lh_str
4:  mov x27, x22                    // base length
    cmp w24, #121                   // -y after a consonant → -ies
    b.ne 5f
    cmp x22, #2
    b.lo 5f
    sub x9, x22, #2
    ldrb w9, [x21, x9]
    orr w9, w9, #32
    cmp w9, #97
    b.eq 5f
    cmp w9, #101
    b.eq 5f
    cmp w9, #105
    b.eq 5f
    cmp w9, #111
    b.eq 5f
    cmp w9, #117
    b.eq 5f
    sub x27, x22, #1
    LA x28, hs_ies
    mov x23, #3
    b 7f
5:  cmp w24, #115
    b.eq 6f
    cmp w24, #120
    b.eq 6f
    cmp w24, #122
    b.eq 6f
    cmp w24, #104
    b.ne 51f
    cmp x22, #2
    b.lo 51f
    sub x9, x22, #2
    ldrb w9, [x21, x9]
    orr w9, w9, #32
    cmp w9, #99
    b.eq 6f
    cmp w9, #115
    b.eq 6f
51: LA x28, hs_es                   // "s" is the second byte of "es"
    add x28, x28, #1
    mov x23, #1
    b 7f
6:  LA x28, hs_es
    mov x23, #2
7:  mov x0, x21
    mov x1, x27
    mov x2, x28
    mov x3, x23
    bl _h_concat
    cbz x0, Lh_null
    cbz x26, Lh_str
    mov x2, #1
    bl _h_case
    cbz x0, Lh_null
    b Lh_str
99: mov x0, x21
    mov x1, x22
    b Lh_str

// Str::contains / Str::startsWith / Str::endsWith (haystack, needles) —
// needles: a string or an array of strings; empty needles never match.
// Str::contains takes a third ignoreCase argument.
HANDLER _bf_str_s_contains
    mov x27, #0
    b Lh_needles
HANDLER _bf_str_s_starts_with
    mov x27, #1
    b Lh_needles
HANDLER _bf_str_s_ends_with
    mov x27, #2
Lh_needles:
    NEED 2
    SARG 0
    mov x21, x0
    mov x22, x1
    mov x28, #0
    cbnz x27, 1f
    cmp x20, #3
    b.lo 1f
    ARG 2
    bl _val_truthy
    mov x28, x0
    cbz x28, 1f
    mov x0, x21
    mov x1, x22
    mov x2, #0
    bl _h_case
    cbz x0, Lh_null
    mov x21, x0
    mov x22, x1
1:  ldr x9, [x19, #24]
    cmp x9, #V_ARRAY
    b.eq 2f
    add x23, x19, #24
    mov x24, #24
    mov x25, #1
    b 3f
2:  ldr x9, [x19, #32]
    ldr x25, [x9, #ARR_COUNT]
    ldr x23, [x9, #ARR_ENTRIES]
    add x23, x23, #ENT_VAL
    mov x24, #ENT_SIZE
3:  cbz x25, Lh_false
    ldp x0, x1, [x23]
    ldr x2, [x23, #16]
    bl _val_to_str
    cbz x1, 6f
    mov x19, x0
    mov x20, x1
    cbz x28, 4f
    mov x2, #0
    bl _h_case
    cbz x0, Lh_null
    mov x19, x0
    mov x20, x1
4:  cmp x20, x22
    b.hi 6f
    cbnz x27, 41f
    mov x0, x21
    mov x1, x22
    mov x2, x19
    mov x3, x20
    bl _mem_find
    cmp x0, #0
    b.ge Lh_true
    b 6f
41: mov x0, x21
    cmp x27, #2
    b.ne 42f
    add x0, x21, x22
    sub x0, x0, x20
42: mov x1, x19
    mov x2, x20
    bl _mem_eq
    cbnz x0, Lh_true
6:  add x23, x23, x24
    sub x25, x25, #1
    b 3b
