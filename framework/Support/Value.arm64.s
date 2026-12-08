// ============================================================================
//  Value — PHP value semantics for the Blade engine (AArch64).
//  Contract: framework/View/ENGINE.md ("Value.<arch>.s"); layouts: view.inc.
//
//  A value is (type, a, b) in x0-x2; a stored value is a 24-byte slot.
//  Everything allocated here comes from the per-request arena.
// ============================================================================
.include "laravel.inc"

.equ ARRF_HASINT, 2     /* internal: an int key was inserted, ARR_NEXT is live */
.equ TRASH_SIZE, 0x10000

// JSON writer state (_val_jstate)
.equ JS_BUF, 0
.equ JS_LEN, 8
.equ JS_CAP, 16
.equ JS_ERR, 24

SECTION_DATA
.p2align 3
.globl _val_error
_val_error: .quad 0

BSS _val_trash, TRASH_SIZE, 4
BSS _val_jstate, 32, 3

SECTION_CSTRING
l_v_empty:   .asciz ""
l_v_one:     .asciz "1"
l_v_array:   .asciz "Array"
l_v_null:    .asciz "null"
l_v_true:    .asciz "true"
l_v_false:   .asciz "false"
l_v_e_oom:   .asciz "Out of memory (request arena exhausted)"
l_v_e_unsup: .asciz "Unsupported operand types"
l_v_e_ovf:   .asciz "Integer overflow (floats are not supported)"
l_v_e_float: .asciz "Non-integer result (floats are not supported)"
l_v_e_div0:  .asciz "Division by zero"
l_v_e_mod0:  .asciz "Modulo by zero"
l_v_e_count: .asciz "count(): Argument #1 ($value) must be of type Countable|array"
l_v_e_obj2s: .asciz "Object of class stdClass could not be converted to string"
l_v_e_objarr:.asciz "Cannot use object of type stdClass as array"
l_v_e_stroff:.asciz "Cannot access offset of type string on string"
l_v_e_key:   .asciz "Illegal offset type"

// ============================================================================
//  Errors and memory
// ============================================================================

// void _val_set_error(msg_cstr) — first error wins
FN _val_set_error
    LDG x9, _val_error
    cbnz x9, 1f
    STG x0, _val_error, x10
1:  ret

// ptr val_alloc(size) — arena allocation; never 0 (sets the error instead)
val_alloc:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _arena_alloc
    cbnz x0, 1f
    LA x0, l_v_e_oom
    bl _val_set_error
    LA x0, _val_trash
1:  ldp x29, x30, [sp], #16
    ret

// ============================================================================
//  Numbers <-> strings
// ============================================================================

// (value, ndigits, end, overflow) val_scan_int(ptr, len) — leaf
//   Parses the [ws][+-]digits prefix; the value saturates on overflow.
val_scan_int:
    mov x2, #0
1:  cmp x2, x1
    b.hs 3f
    ldrb w9, [x0, x2]
    cmp w9, #32
    b.eq 2f
    sub w10, w9, #9                 // \t \n \v \f \r
    cmp w10, #4
    b.hi 3f
2:  add x2, x2, #1
    b 1b
3:  mov x11, #0                     // negative?
    cmp x2, x1
    b.hs 5f
    ldrb w9, [x0, x2]
    cmp w9, #45                     // '-'
    b.ne 4f
    mov x11, #1
    add x2, x2, #1
    b 5f
4:  cmp w9, #43                     // '+'
    b.ne 5f
    add x2, x2, #1
5:  mov x12, #0                     // magnitude
    mov x13, #0                     // digits
    mov x3, #0                      // overflow
    mov x14, #10
6:  cmp x2, x1
    b.hs 8f
    ldrb w9, [x0, x2]
    sub w9, w9, #48
    cmp w9, #9
    b.hi 8f
    add x13, x13, #1
    add x2, x2, #1
    cbnz x3, 6b
    umulh x15, x12, x14
    cbnz x15, 7f
    mul x12, x12, x14
    adds x12, x12, x9
    b.cs 7f
    b 6b
7:  mov x3, #1
    b 6b
8:  mov x15, #1
    lsl x15, x15, #63               // 2^63
    cbnz x3, 10f
    cbz x11, 9f
    cmp x12, x15
    b.hi 10f
    neg x0, x12
    b 11f
9:  cmp x12, x15
    b.hs 10f
    mov x0, x12
    b 11f
10: mov x3, #1
    cmp x11, #0
    sub x0, x15, #1                 // INT64_MAX
    csel x0, x15, x0, ne            // INT64_MIN when negative
11: mov x1, x13
    ret

// (ok, value) val_canon_int(ptr, len) — leaf
//   A canonical decimal integer as PHP array keys use it: "7", "-7", "0";
//   not "07", "-0", "+7", " 7" or anything out of int64 range.
val_canon_int:
    cbz x1, 9f
    mov x10, #0
    ldrb w9, [x0]
    cmp w9, #45
    b.ne 1f
    mov x10, #1
    add x0, x0, #1
    sub x1, x1, #1
    cbz x1, 9f
    ldrb w9, [x0]
1:  cmp w9, #48
    b.ne 2f
    cmp x1, #1
    b.ne 9f
    cbnz x10, 9f
    mov x0, #1
    mov x1, #0
    ret
2:  mov x12, #0
    mov x14, #10
    mov x2, #0
3:  cmp x2, x1
    b.hs 4f
    ldrb w9, [x0, x2]
    sub w9, w9, #48
    cmp w9, #9
    b.hi 9f
    umulh x15, x12, x14
    cbnz x15, 9f
    mul x12, x12, x14
    adds x12, x12, x9
    b.cs 9f
    add x2, x2, #1
    b 3b
4:  mov x15, #1
    lsl x15, x15, #63
    cbz x10, 5f
    cmp x12, x15
    b.hi 9f
    neg x1, x12
    mov x0, #1
    ret
5:  cmp x12, x15
    b.hs 9f
    mov x1, x12
    mov x0, #1
    ret
9:  mov x0, #0
    mov x1, #0
    ret

// (ptr, len) val_int_str(n) — signed decimal, NUL-terminated, in the arena
val_int_str:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov x19, x0
    mov x0, #24
    bl val_alloc
    mov x20, x0
    mov x1, x0
    mov x0, x19
    tbz x19, #63, 1f
    mov w9, #45
    strb w9, [x1], #1
    neg x0, x19                     // INT64_MIN stays 2^63 as unsigned
1:  bl _uint_to_str
    lsr x9, x19, #63
    add x1, x0, x9
    strb wzr, [x20, x1]
    mov x0, x20
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// (ok, int) _val_is_numeric(ptr, len) — PHP 8 numeric string, integers only:
//   [ws][+-]digits[ws]
FN _val_is_numeric
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    str x21, [sp, #32]
    mov x19, x0
    mov x20, x1
    bl val_scan_int
    cbz x1, 9f
    cbnz x3, 9f
    mov x21, x0
1:  cmp x2, x20
    b.hs 2f
    ldrb w9, [x19, x2]
    cmp w9, #32
    b.eq 3f
    sub w10, w9, #9
    cmp w10, #4
    b.hi 9f
3:  add x2, x2, #1
    b 1b
2:  mov x0, #1
    mov x1, x21
    b 4f
9:  mov x0, #0
    mov x1, #0
4:  ldr x21, [sp, #32]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #48
    ret

// ============================================================================
//  Conversions
// ============================================================================

// int _val_to_int(t, a, b) — the (int) cast
FN _val_to_int
    cmp x0, #V_INT
    b.eq 1f
    cmp x0, #V_BOOL
    b.eq 1f
    cmp x0, #V_STR
    b.eq 2f
    cmp x0, #V_HTML
    b.eq 2f
    cmp x0, #V_ARRAY
    b.eq 3f
    cmp x0, #V_NULL
    b.eq 4f
    cmn x0, #1                      // V_UNDEF
    b.eq 4f
    mov x0, #1                      // objects
    ret
1:  mov x0, x1
    ret
2:  mov x0, x1
    mov x1, x2
    b val_scan_int                  // leading-integer prefix, 0 if none
3:  ldr x9, [x1, #ARR_FLAGS]
    tbnz x9, #0, 5f
    ldr x9, [x1, #ARR_COUNT]
    cmp x9, #0
    cset x0, ne
    ret
4:  mov x0, #0
    ret
5:  mov x0, #1
    ret

// bool _val_truthy(t, a, b)
FN _val_truthy
    cmp x0, #V_BOOL
    b.eq 1f
    cmp x0, #V_INT
    b.eq 2f
    cmp x0, #V_STR
    b.eq 3f
    cmp x0, #V_ARRAY
    b.eq 4f
    cmp x0, #V_TABLE
    b.eq 5f
    cmp x0, #V_NULL
    b.eq 8f
    cmn x0, #1
    b.eq 8f
9:  mov x0, #1                      // HtmlString, rows, builtin objects
    ret
1:  cmp x1, #0
    cset x0, ne
    ret
2:  cmp x1, #0
    cset x0, ne
    ret
3:  cbz x2, 8f
    cmp x2, #1
    b.ne 9b
    ldrb w9, [x1]
    cmp w9, #48
    cset x0, ne
    ret
4:  ldr x9, [x1, #ARR_FLAGS]
    tbnz x9, #0, 9b                 // stdClass
    ldr x9, [x1, #ARR_COUNT]
    cmp x9, #0
    cset x0, ne
    ret
5:  ldr x9, [x1, #COLL_COUNT]
    cmp x9, #0
    cset x0, ne
    ret
8:  mov x0, #0
    ret

// (ptr, len) _val_to_str(t, a, b)
FN _val_to_str
    cmp x0, #V_STR
    b.eq 1f
    cmp x0, #V_HTML
    b.eq 1f
    cmp x0, #V_INT
    b.eq 2f
    cmp x0, #V_BOOL
    b.eq 3f
    cmp x0, #V_ARRAY
    b.eq 4f
    cmp x0, #V_OBJECT
    b.ne 9f
    b _obj_to_str
9:  LA x0, l_v_empty                // null, false, tables, rows
    mov x1, #0
    ret
1:  mov x0, x1
    mov x1, x2
    ret
2:  mov x0, x1
    b val_int_str
3:  cbz x1, 9b
    LA x0, l_v_one
    mov x1, #1
    ret
4:  ldr x9, [x1, #ARR_FLAGS]
    tbnz x9, #0, 5f
    LA x0, l_v_array
    mov x1, #5
    ret
5:  stp x29, x30, [sp, #-16]!
    mov x29, sp
    LA x0, l_v_e_obj2s
    bl _val_set_error
    ldp x29, x30, [sp], #16
    b 9b

// int _val_count(t, a, b)
FN _val_count
    cmp x0, #V_ARRAY
    b.ne 1f
    ldr x9, [x1, #ARR_FLAGS]
    tbnz x9, #0, 4f                 // stdClass is not Countable
    ldr x0, [x1, #ARR_COUNT]
    ret
1:  cmp x0, #V_TABLE
    b.ne 2f
    ldr x0, [x1, #COLL_COUNT]
    ret
2:  cmp x0, #V_STR
    b.eq 3f
    cmp x0, #V_HTML
    b.ne 4f
3:  mov x0, x2
    ret
4:  stp x29, x30, [sp, #-16]!
    mov x29, sp
    LA x0, l_v_e_count
    bl _val_set_error
    mov x0, #0
    ldp x29, x30, [sp], #16
    ret

// ============================================================================
//  Comparison
// ============================================================================

// -1/0/1 val_strcmp(p1, l1, p2, l2) — leaf; byte order, then length
val_strcmp:
    cmp x1, x3
    csel x4, x1, x3, lo
    mov x5, #0
1:  cmp x5, x4
    b.hs 2f
    ldrb w6, [x0, x5]
    ldrb w7, [x2, x5]
    add x5, x5, #1
    cmp w6, w7
    b.eq 1b
    b 3f
2:  cmp x1, x3
3:  cset x0, ne
    cneg x0, x0, lo
    ret

// -1/0/1 _val_compare(t1,a1,b1, t2,a2,b2) — PHP 8 <=>
//   Uncomparable pairs (different array keys, distinct objects) give 1.
FN _val_compare
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    mov x24, x5
    mov x9, #V_STR
    cmn x19, #1                     // undef -> null, HtmlString -> string
    csel x19, xzr, x19, eq
    cmp x19, #V_HTML
    csel x19, x9, x19, eq
    cmn x22, #1
    csel x22, xzr, x22, eq
    cmp x22, #V_HTML
    csel x22, x9, x22, eq
    cbz x19, 10f
    cbz x22, 20f
    cmp x19, #V_BOOL
    b.eq 30f
    cmp x22, #V_BOOL
    b.eq 30f
    cmp x19, #V_INT
    b.ne 1f
    cmp x22, #V_INT
    b.eq 40f
    cmp x22, #V_STR
    b.eq 50f
    b 90f
1:  cmp x19, #V_STR
    b.ne 2f
    cmp x22, #V_INT
    b.eq 60f
    cmp x22, #V_STR
    b.eq 70f
    b 90f
2:  cmp x19, #V_ARRAY
    b.ne 90f
    cmp x22, #V_ARRAY
    b.eq 80f
    b 90f

// null <=> x: strings compare against "", everything else as bool
10: cmp x22, #V_STR
    b.ne 11f
    cmp x24, #0
    csetm x0, ne
    b 99f
11: mov x0, x22
    mov x1, x23
    mov x2, x24
    bl _val_truthy
    neg x0, x0
    b 99f
// x <=> null
20: cmp x19, #V_STR
    b.ne 21f
    cmp x21, #0
    cset x0, ne
    b 99f
21: mov x0, x19
    mov x1, x20
    mov x2, x21
    bl _val_truthy
    b 99f
// bool <=> x
30: mov x0, x19
    mov x1, x20
    mov x2, x21
    bl _val_truthy
    mov x25, x0
    mov x0, x22
    mov x1, x23
    mov x2, x24
    bl _val_truthy
    sub x0, x25, x0
    b 99f
// int <=> int
40: cmp x20, x23
    cset x0, ne
    cneg x0, x0, lt
    b 99f
// int <=> string: numeric strings compare as numbers, else as strings
50: mov x0, x23
    mov x1, x24
    bl _val_is_numeric
    cbz x0, 51f
    mov x23, x1
    b 40b
51: mov x0, x20
    bl val_int_str
    mov x2, x23
    mov x3, x24
    bl val_strcmp
    b 99f
// string <=> int
60: mov x0, x20
    mov x1, x21
    bl _val_is_numeric
    cbz x0, 61f
    mov x20, x1
    b 40b
61: mov x0, x23
    bl val_int_str
    mov x2, x0
    mov x3, x1
    mov x0, x20
    mov x1, x21
    bl val_strcmp
    b 99f
// string <=> string
70: mov x0, x20
    mov x1, x21
    bl _val_is_numeric
    cbz x0, 71f
    mov x25, x1
    mov x0, x23
    mov x1, x24
    bl _val_is_numeric
    cbz x0, 71f
    mov x20, x25
    mov x23, x1
    b 40b
71: mov x0, x20
    mov x1, x21
    mov x2, x23
    mov x3, x24
    bl val_strcmp
    b 99f
// array <=> array: count first, then op1's keys looked up in op2
80: cmp x20, x23
    b.eq 89f
    ldr x9, [x20, #ARR_FLAGS]
    ldr x10, [x23, #ARR_FLAGS]
    and x9, x9, #ARRF_OBJECT
    and x10, x10, #ARRF_OBJECT
    cmp x9, x10
    b.eq 83f
    cmp x9, #0                      // array vs stdClass: the object is greater
    mov x0, #1
    cneg x0, x0, eq
    b 99f
83:
    ldr x9, [x20, #ARR_COUNT]
    ldr x10, [x23, #ARR_COUNT]
    cmp x9, x10
    b.eq 81f
    cset x0, ne
    cneg x0, x0, lt
    b 99f
81: ldr x25, [x20, #ARR_ENTRIES]
    mov x26, x9
82: cbz x26, 89f
    mov x0, x23
    ldp x1, x2, [x25]
    ldr x3, [x25, #16]
    bl val_arr_lookup
    cbz x0, 88f
    ldp x3, x4, [x0]
    ldr x5, [x0, #16]
    ldp x0, x1, [x25, #ENT_VAL]
    ldr x2, [x25, #ENT_VAL+16]
    bl _val_compare
    cbnz x0, 99f
    add x25, x25, #ENT_SIZE
    sub x26, x26, #1
    b 82b
88: mov x0, #1
    b 99f
89: mov x0, #0
    b 99f
// everything else. An object compared with an int is converted to 1.
90: cmp x22, #V_INT
    b.ne 92f
    mov x0, x19
    mov x1, x20
    bl val_is_obj
    cbz x0, 93f
    mov x20, #1
    b 40b
92: cmp x19, #V_INT
    b.ne 93f
    mov x0, x22
    mov x1, x23
    bl val_is_obj
    cbz x0, 93f
    mov x23, #1
    b 40b
// identical values are equal; arrays beat scalars; the rest is uncomparable
93: cmp x19, x22
    b.ne 91f
    cmp x20, x23
    b.ne 88b
    cmp x21, x24
    b.ne 88b
    b 89b
91: cmp x22, #V_ARRAY
    b.ne 88b
    mov x0, #-1
99: LEAVE

// bool val_is_obj(t, a) — leaf; stdClass, tables, rows, builtin objects
val_is_obj:
    cmp x0, #V_TABLE
    b.ge 1f
    cmp x0, #V_ARRAY
    b.ne 2f
    ldr x9, [x1, #ARR_FLAGS]
    and x0, x9, #ARRF_OBJECT
    ret
1:  mov x0, #1
    ret
2:  mov x0, #0
    ret

// bool _val_loose_eq(t1,a1,b1, t2,a2,b2) — PHP 8 ==
FN _val_loose_eq
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _val_compare
    cmp x0, #0
    cset x0, eq
    ldp x29, x30, [sp], #16
    ret

// bool _val_strict_eq(t1,a1,b1, t2,a2,b2) — ===
FN _val_strict_eq
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    mov x24, x5
    cmn x19, #1
    csel x19, xzr, x19, eq
    cmn x22, #1
    csel x22, xzr, x22, eq
    cmp x19, x22
    b.ne 8f
    cbz x19, 9f
    cmp x19, #V_STR
    b.eq 3f
    cmp x19, #V_ARRAY
    b.eq 4f
    cmp x20, x23
    b.ne 8f
    cmp x19, #V_BOOL
    b.eq 9f
    cmp x19, #V_INT
    b.eq 9f
    cmp x19, #V_TABLE
    b.eq 9f
    cmp x21, x24                    // HtmlString, row, object: same instance
    b.ne 8f
    b 9f
3:  cmp x21, x24
    b.ne 8f
    mov x0, x20
    mov x1, x23
    mov x2, x21
    bl _mem_eq
    b 99f
4:  cmp x20, x23
    b.eq 9f
    ldr x9, [x20, #ARR_FLAGS]
    ldr x10, [x23, #ARR_FLAGS]
    orr x9, x9, x10
    tbnz x9, #0, 8f                 // distinct stdClass instances
    ldr x25, [x20, #ARR_COUNT]
    ldr x9, [x23, #ARR_COUNT]
    cmp x25, x9
    b.ne 8f
    ldr x26, [x20, #ARR_ENTRIES]
    ldr x27, [x23, #ARR_ENTRIES]
5:  cbz x25, 9f
    ldp x0, x1, [x26]               // keys, in order
    ldr x2, [x26, #16]
    ldp x3, x4, [x27]
    ldr x5, [x27, #16]
    bl _val_strict_eq
    cbz x0, 8f
    ldp x0, x1, [x26, #ENT_VAL]
    ldr x2, [x26, #ENT_VAL+16]
    ldp x3, x4, [x27, #ENT_VAL]
    ldr x5, [x27, #ENT_VAL+16]
    bl _val_strict_eq
    cbz x0, 8f
    add x26, x26, #ENT_SIZE
    add x27, x27, #ENT_SIZE
    sub x25, x25, #1
    b 5b
8:  mov x0, #0
    b 99f
9:  mov x0, #1
99: LEAVE

// ============================================================================
//  Arithmetic
// ============================================================================

// (int, ok) val_num(t, a, b) — an arithmetic operand as PHP 8 converts it
val_num:
    cmp x0, #V_INT
    b.eq 1f
    cmp x0, #V_BOOL
    b.eq 1f
    cmp x0, #V_NULL
    b.eq 2f
    cmn x0, #1
    b.eq 2f
    cmp x0, #V_STR
    b.eq 3f
    cmp x0, #V_HTML
    b.eq 3f
    mov x0, #0
    mov x1, #0
    ret
1:  mov x0, x1
    mov x1, #1
    ret
2:  mov x0, #0
    mov x1, #1
    ret
3:  stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x0, x1
    mov x1, x2
    bl val_scan_int
    cmp x1, #0                      // ok = has digits and fits in int64
    ccmp x3, #0, #0, ne
    cset x1, eq
    ldp x29, x30, [sp], #16
    ret

FN _val_add
    mov x6, #0
    b val_arith
FN _val_sub
    mov x6, #1
    b val_arith
FN _val_mul
    mov x6, #2
    b val_arith
FN _val_div
    mov x6, #3
    b val_arith
FN _val_mod
    mov x6, #4
    b val_arith
FN _val_pow
    mov x6, #5
    b val_arith

// (t,a,b) val_arith(t1,a1,b1, t2,a2,b2, op)
val_arith:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    mov x24, x5
    mov x25, x6
    cbnz x25, 1f
    cmp x19, #V_ARRAY
    b.ne 1f
    cmp x22, #V_ARRAY
    b.ne 1f
    ldr x9, [x20, #ARR_FLAGS]
    ldr x10, [x23, #ARR_FLAGS]
    orr x9, x9, x10
    tbnz x9, #0, 80f
    b 70f
1:  mov x0, x19
    mov x1, x20
    mov x2, x21
    bl val_num
    cbz x1, 80f
    mov x26, x0
    mov x0, x22
    mov x1, x23
    mov x2, x24
    bl val_num
    cbz x1, 80f
    mov x27, x0
    cmp x25, #1
    b.lo 10f
    b.eq 11f
    cmp x25, #3
    b.lo 12f
    b.eq 13f
    cmp x25, #4
    b.eq 14f
    b 15f
10: adds x0, x26, x27
    b.vs 81f
    b 90f
11: subs x0, x26, x27
    b.vs 81f
    b 90f
12: mul x0, x26, x27
    smulh x9, x26, x27
    cmp x9, x0, asr #63
    b.ne 81f
    b 90f
13: cbz x27, 83f
    cmn x27, #1
    b.ne 16f
    negs x0, x26                    // INT64_MIN / -1 overflows
    b.vs 81f
    b 90f
16: sdiv x0, x26, x27
    msub x9, x0, x27, x26
    cbnz x9, 82f                    // would be a float
    b 90f
14: cbz x27, 84f
    sdiv x9, x26, x27
    msub x0, x9, x27, x26           // sign follows the dividend
    b 90f
15: tbnz x27, #63, 82f              // negative exponent -> float
    mov x0, #1
    cbz x27, 90f
    cmp x26, #1
    b.eq 90f
    cbz x26, 17f
    cmn x26, #1
    b.eq 18f
19: mul x9, x0, x26
    smulh x10, x0, x26
    cmp x10, x9, asr #63
    b.ne 81f
    mov x0, x9
    subs x27, x27, #1
    b.ne 19b
    b 90f
17: mov x0, #0
    b 90f
18: tst x27, #1
    csinv x0, x0, xzr, eq           // (-1) ** odd = -1
    b 90f
// array + array: union, the left operand's keys win
70: mov x0, x20
    bl _arr_clone
    mov x26, x0
    ldr x27, [x23, #ARR_ENTRIES]
    ldr x28, [x23, #ARR_COUNT]
71: cbz x28, 79f
    mov x0, x26
    ldp x1, x2, [x27]
    ldr x3, [x27, #16]
    bl val_arr_lookup
    cbnz x0, 72f
    mov x0, x26
    ldp x1, x2, [x27]
    ldr x3, [x27, #16]
    bl val_arr_append
    ldp x9, x10, [x27, #ENT_VAL]
    ldr x11, [x27, #ENT_VAL+16]
    stp x9, x10, [x0]
    str x11, [x0, #16]
    cmp x9, #V_ARRAY                // the value is now shared: copy-on-write
    b.ne 72f
    str xzr, [x10, #ARR_OWNER]
72: add x27, x27, #ENT_SIZE
    sub x28, x28, #1
    b 71b
79: mov x0, #V_ARRAY
    mov x1, x26
    mov x2, #0
    b 99f
80: LA x0, l_v_e_unsup
    b 89f
81: LA x0, l_v_e_ovf
    b 89f
82: LA x0, l_v_e_float
    b 89f
83: LA x0, l_v_e_div0
    b 89f
84: LA x0, l_v_e_mod0
89: bl _val_set_error
    mov x0, #0
90: mov x1, x0
    mov x0, #V_INT
    mov x2, #0
99: LEAVE

// (V_STR, ptr, len) _val_concat(t1,a1,b1, t2,a2,b2)
FN _val_concat
    ENTER
    mov x22, x3
    mov x23, x4
    mov x24, x5
    bl _val_to_str
    mov x19, x0
    mov x20, x1
    mov x0, x22
    mov x1, x23
    mov x2, x24
    bl _val_to_str
    mov x21, x0
    mov x22, x1
    cbnz x22, 1f
    mov x1, x19
    mov x2, x20
    b 9f
1:  cbnz x20, 2f
    mov x1, x21
    mov x2, x22
    b 9f
2:  add x0, x20, x22
    add x0, x0, #1
    bl val_alloc
    mov x23, x0
    mov x1, x19
    mov x2, x20
    bl _mem_copy
    mov x1, x21
    mov x2, x22
    bl _mem_copy
    strb wzr, [x0]
    mov x1, x23
    add x2, x20, x22
9:  mov x0, #V_STR
    LEAVE

// ============================================================================
//  Access
// ============================================================================

// (n, ok) val_key_int(t, a, b) — an integer offset (strings must be numeric)
val_key_int:
    cmp x0, #V_INT
    b.eq 1f
    cmp x0, #V_BOOL
    b.eq 1f
    cmp x0, #V_STR
    b.eq 2f
    cmp x0, #V_HTML
    b.eq 2f
    mov x0, #0
    mov x1, #0
    ret
1:  mov x0, x1
    mov x1, #1
    ret
2:  stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x0, x1
    mov x1, x2
    bl _val_is_numeric
    mov x9, x0
    mov x0, x1
    mov x1, x9
    ldp x29, x30, [sp], #16
    ret

// (t,a,b) val_row_col(coll, row, name_ptr, name_len) — a column as V_STR
val_row_col:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    ldr x23, [x19, #COLL_NFIELDS]
    ldr x24, [x19, #COLL_FIELDS]
    mov x25, #0
1:  cmp x25, x23
    b.hs 8f
    mov x0, x21
    mov x1, x22
    ldr x2, [x24, x25, lsl #3]
    bl _slice_eq_cstr
    cbnz x0, 2f
    add x25, x25, #1
    b 1b
2:  ldr x19, [x20, x25, lsl #3]
    mov x0, x19
    bl _str_len
    mov x2, x0
    mov x1, x19
    mov x0, #V_STR
    b 99f
8:  mov x0, #V_UNDEF
    mov x1, #0
    mov x2, #0
99: LEAVE

// (t,a,b) _val_index(t,a,b, kt,ka,kb) — $x[k]
FN _val_index
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    mov x24, x5
    cmp x19, #V_ARRAY
    b.eq 10f
    cmp x19, #V_STR
    b.eq 20f
    cmp x19, #V_HTML
    b.eq 20f
    cmp x19, #V_TABLE
    b.eq 30f
    cmp x19, #V_ROW
    b.eq 40f
    cmp x19, #V_OBJECT              // $attributes['key'] (ArrayAccess)
    b.ne 98f
    cmp x20, #OBJ_ATTRS
    b.ne 98f
    mov x20, x21
    b 11f
10: ldr x9, [x20, #ARR_FLAGS]
    tbz x9, #0, 11f
    LA x0, l_v_e_objarr
    bl _val_set_error
    b 98f
11: mov x0, x20
    mov x1, x22
    mov x2, x23
    mov x3, x24
    bl _arr_find
    cbz x0, 98f
    ldp x1, x2, [x0, #SLOT_A]
    ldr x0, [x0, #SLOT_T]
    b 99f
// string offset: one byte; negative offsets count from the end
20: mov x0, x22
    mov x1, x23
    mov x2, x24
    bl val_key_int
    cbnz x1, 21f
    LA x0, l_v_e_stroff
    bl _val_set_error
    b 98f
21: tbz x0, #63, 22f
    add x0, x0, x21
    tbnz x0, #63, 98f
22: cmp x0, x21
    b.hs 98f
    add x1, x20, x0
    mov x2, #1
    mov x0, #V_STR
    b 99f
// table[i] -> row
30: mov x0, x22
    mov x1, x23
    mov x2, x24
    bl val_key_int
    cbz x1, 98f
    ldr x9, [x20, #COLL_COUNT]
    cmp x0, x9
    b.hs 98f
    ldr x10, [x20, #COLL_NFIELDS]
    ldr x11, [x20, #COLL_ROWS]
    mul x12, x0, x10
    add x2, x11, x12, lsl #3
    mov x1, x20
    mov x0, #V_ROW
    b 99f
// row['column']
40: cmp x22, #V_STR
    b.eq 41f
    cmp x22, #V_HTML
    b.ne 98f
41: mov x0, x20
    mov x1, x21
    mov x2, x23
    mov x3, x24
    bl val_row_col
    b 99f
98: mov x0, #V_UNDEF
    mov x1, #0
    mov x2, #0
99: LEAVE

// (t,a,b) _val_prop(t,a,b, name_ptr, name_len) — $x->name
FN _val_prop
    cmp x0, #V_OBJECT
    b.ne 1f
    b _obj_prop
1:  cmp x0, #V_ROW
    b.ne 2f
    mov x0, x1
    mov x1, x2
    mov x2, x3
    mov x3, x4
    b val_row_col
2:  cmp x0, #V_ARRAY
    b.ne 9f
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x0, x1
    mov x1, #V_STR
    mov x2, x3
    mov x3, x4
    bl _arr_find
    ldp x29, x30, [sp], #16
    cbz x0, 9f
    ldp x1, x2, [x0, #SLOT_A]
    ldr x0, [x0, #SLOT_T]
    ret
9:  mov x0, #V_UNDEF
    mov x1, #0
    mov x2, #0
    ret

// ============================================================================
//  Arrays
// ============================================================================

// ARR* _arr_new(cap)
FN _arr_new
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x9, #4
    cmp x0, x9
    csel x19, x0, x9, hs
    mov x9, #ENT_SIZE
    mul x0, x19, x9
    add x0, x0, #ARR_HDR_SIZE
    bl val_alloc
    add x9, x0, #ARR_HDR_SIZE
    stp xzr, x19, [x0, #ARR_COUNT]  // count, cap
    stp xzr, x9, [x0, #ARR_NEXT]    // next, entries
    stp xzr, xzr, [x0, #ARR_FLAGS]  // flags, owner
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// (t,a,b) _arr_norm_key(t,a,b) — PHP array-key normalisation
FN _arr_norm_key
    cmp x0, #V_INT
    b.ne 1f
    ret
1:  cmp x0, #V_BOOL
    b.ne 2f
    mov x0, #V_INT
    mov x2, #0
    ret
2:  cmp x0, #V_STR
    b.eq 3f
    cmp x0, #V_HTML
    b.eq 3f
    cmp x0, #V_NULL
    b.eq 8f
    cmn x0, #1
    b.eq 8f
    stp x29, x30, [sp, #-16]!       // arrays/objects as keys
    mov x29, sp
    LA x0, l_v_e_key
    bl _val_set_error
    ldp x29, x30, [sp], #16
8:  mov x0, #V_STR
    LA x1, l_v_empty
    mov x2, #0
    ret
3:  mov x5, x1
    mov x6, x2
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x0, x1
    mov x1, x2
    bl val_canon_int                // leaf: x5/x6 survive
    ldp x29, x30, [sp], #16
    cbz x0, 4f
    mov x0, #V_INT
    mov x2, #0
    ret
4:  mov x0, #V_STR
    mov x1, x5
    mov x2, x6
    ret

// slot*|0 val_arr_lookup(ARR*, kt,ka,kb) — key already normalised
val_arr_lookup:
    ENTER
    mov x19, x1
    mov x20, x2
    mov x21, x3
    ldr x22, [x0, #ARR_ENTRIES]
    ldr x23, [x0, #ARR_COUNT]
1:  cbz x23, 8f
    ldr x9, [x22, #ENT_KEY+SLOT_T]
    cmp x9, x19
    b.ne 3f
    ldr x10, [x22, #ENT_KEY+SLOT_A]
    cmp x19, #V_INT
    b.ne 2f
    cmp x10, x20
    b.eq 9f
    b 3f
2:  ldr x11, [x22, #ENT_KEY+SLOT_B]
    cmp x11, x21
    b.ne 3f
    mov x0, x10
    mov x1, x20
    mov x2, x21
    bl _mem_eq
    cbnz x0, 9f
3:  add x22, x22, #ENT_SIZE
    sub x23, x23, #1
    b 1b
8:  mov x0, #0
    b 99f
9:  add x0, x22, #ENT_VAL
99: LEAVE

// slot* val_arr_append(ARR*, kt,ka,kb) — new entry (value null), no lookup
val_arr_append:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    ldp x9, x10, [x19, #ARR_COUNT]  // count, cap
    cmp x9, x10
    b.lo 1f
    lsl x23, x10, #1
    mov x11, #4
    cmp x23, x11
    csel x23, x23, x11, hs
    mov x11, #ENT_SIZE
    mul x0, x23, x11
    bl val_alloc
    mov x24, x0
    ldr x1, [x19, #ARR_ENTRIES]
    ldr x9, [x19, #ARR_COUNT]
    mov x11, #ENT_SIZE
    mul x2, x9, x11
    bl _mem_copy
    str x24, [x19, #ARR_ENTRIES]
    str x23, [x19, #ARR_CAP]
1:  ldr x9, [x19, #ARR_COUNT]
    ldr x10, [x19, #ARR_ENTRIES]
    mov x11, #ENT_SIZE
    madd x23, x9, x11, x10
    stp x20, x21, [x23, #ENT_KEY]
    str x22, [x23, #ENT_KEY+SLOT_B]
    stp xzr, xzr, [x23, #ENT_VAL]   // V_NULL
    str xzr, [x23, #ENT_VAL+SLOT_B]
    add x9, x9, #1
    str x9, [x19, #ARR_COUNT]
    cmp x20, #V_INT
    b.ne 3f
    // PHP >= 8.3: the next key is (largest int key so far) + 1, even if negative
    ldr x10, [x19, #ARR_FLAGS]
    ldr x11, [x19, #ARR_NEXT]
    tbz x10, #1, 2f
    cmp x21, x11
    b.lt 3f
2:  orr x10, x10, #ARRF_HASINT
    str x10, [x19, #ARR_FLAGS]
    adds x11, x21, #1
    b.vs 3f
    str x11, [x19, #ARR_NEXT]
3:  add x0, x23, #ENT_VAL
    LEAVE

// slot*|0 _arr_find(ARR*, kt,ka,kb)
FN _arr_find
    ENTER
    mov x19, x0
    mov x0, x1
    mov x1, x2
    mov x2, x3
    bl _arr_norm_key
    mov x3, x2
    mov x2, x1
    mov x1, x0
    mov x0, x19
    bl val_arr_lookup
    LEAVE

// slot* _arr_slot(ARR*, kt,ka,kb) — find, or append a null entry
FN _arr_slot
    ENTER
    mov x19, x0
    mov x0, x1
    mov x1, x2
    mov x2, x3
    bl _arr_norm_key
    mov x20, x0
    mov x21, x1
    mov x22, x2
    mov x0, x19
    mov x1, x20
    mov x2, x21
    mov x3, x22
    bl val_arr_lookup
    cbnz x0, 1f
    mov x0, x19
    mov x1, x20
    mov x2, x21
    mov x3, x22
    bl val_arr_append
1:  LEAVE

// slot* _arr_push(ARR*) — $a[] = ...
FN _arr_push
    ldr x2, [x0, #ARR_NEXT]
    mov x1, #V_INT
    mov x3, #0
    b val_arr_append

// ARR* _arr_clone(ARR*) — shallow copy, owner 0; nested arrays become shared
FN _arr_clone
    ENTER
    mov x19, x0
    ldr x0, [x19, #ARR_COUNT]
    bl _arr_new
    mov x20, x0
    ldr x21, [x19, #ARR_COUNT]
    mov x9, #ENT_SIZE
    mul x2, x21, x9
    ldr x0, [x20, #ARR_ENTRIES]
    ldr x1, [x19, #ARR_ENTRIES]
    bl _mem_copy
    str x21, [x20, #ARR_COUNT]
    ldr x9, [x19, #ARR_NEXT]
    str x9, [x20, #ARR_NEXT]
    ldr x9, [x19, #ARR_FLAGS]
    str x9, [x20, #ARR_FLAGS]
    ldr x22, [x20, #ARR_ENTRIES]
1:  cbz x21, 2f
    ldr x9, [x22, #ENT_VAL+SLOT_T]
    cmp x9, #V_ARRAY
    b.ne 3f
    ldr x10, [x22, #ENT_VAL+SLOT_A]
    str xzr, [x10, #ARR_OWNER]
3:  add x22, x22, #ENT_SIZE
    sub x21, x21, #1
    b 1b
2:  mov x0, x20
    LEAVE

// ARR* _arr_cow(slot*) — make the array in a V_ARRAY slot writable through it.
//   stdClass arrays (ARRF_OBJECT) are handles, like PHP objects: never cloned.
FN _arr_cow
    ldr x1, [x0, #SLOT_A]
    ldr x9, [x1, #ARR_FLAGS]
    tbnz x9, #0, 1f
    ldr x9, [x1, #ARR_OWNER]
    cmp x9, x0
    b.ne 2f
1:  mov x0, x1
    ret
2:  stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    mov x0, x1
    bl _arr_clone
    str x19, [x0, #ARR_OWNER]
    str x0, [x19, #SLOT_A]
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// ============================================================================
//  JSON (json_encode with default flags)
// ============================================================================

// void val_jreserve(n) — room for n more bytes
val_jreserve:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    LA x19, _val_jstate
    ldr x9, [x19, #JS_LEN]
    ldr x10, [x19, #JS_CAP]
    add x11, x9, x0
    cmp x11, x10
    b.ls 1f
    lsl x20, x10, #1
    cmp x20, x11
    csel x20, x11, x20, lo
    mov x9, #256
    cmp x20, x9
    csel x20, x9, x20, lo
    mov x0, x20
    bl val_alloc
    mov x21, x0
    ldr x1, [x19, #JS_BUF]
    ldr x2, [x19, #JS_LEN]
    bl _mem_copy
    str x21, [x19, #JS_BUF]
    str x20, [x19, #JS_CAP]
1:  ldp x21, x22, [sp, #32]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #48
    ret

// void val_jputc(byte)
val_jputc:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    mov x0, #1
    bl val_jreserve
    LA x9, _val_jstate
    ldr x10, [x9, #JS_BUF]
    ldr x11, [x9, #JS_LEN]
    strb w19, [x10, x11]
    add x11, x11, #1
    str x11, [x9, #JS_LEN]
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// void val_jputs(ptr, len)
val_jputs:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov x19, x0
    mov x20, x1
    mov x0, x1
    bl val_jreserve
    LA x9, _val_jstate
    ldr x10, [x9, #JS_BUF]
    ldr x11, [x9, #JS_LEN]
    add x12, x11, x20
    str x12, [x9, #JS_LEN]
    add x0, x10, x11
    mov x1, x19
    mov x2, x20
    bl _mem_copy
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// void val_jputz(cstr)
val_jputz:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    bl _str_len
    mov x1, x0
    mov x0, x19
    bl val_jputs
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// void val_jhex4(u16) — \uXXXX, lowercase like PHP
val_jhex4:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov x19, x0
    mov x0, #92
    bl val_jputc
    mov x0, #117
    bl val_jputc
    mov x20, #12
1:  lsr x0, x19, x20
    and x0, x0, #15
    cmp x0, #10
    add x9, x0, #48
    add x10, x0, #87
    csel x0, x9, x10, lo
    bl val_jputc
    subs x20, x20, #4
    b.ge 1b
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// void val_jstr(ptr, len) — a quoted, escaped JSON string; bad UTF-8 sets JS_ERR
val_jstr:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, #0
    mov x0, #34
    bl val_jputc
1:  cmp x21, x20
    b.hs 90f
    ldrb w22, [x19, x21]
    cmp w22, #0x80
    b.hs 30f
    add x21, x21, #1
    cmp w22, #34                    // "
    b.eq 10f
    cmp w22, #92                    // backslash
    b.eq 10f
    cmp w22, #47                    // /
    b.eq 10f
    cmp w22, #32
    b.hs 20f
    mov w23, #98                    // \b
    cmp w22, #8
    b.eq 11f
    mov w23, #102                   // \f
    cmp w22, #12
    b.eq 11f
    mov w23, #110                   // \n
    cmp w22, #10
    b.eq 11f
    mov w23, #114                   // \r
    cmp w22, #13
    b.eq 11f
    mov w23, #116                   // \t
    cmp w22, #9
    b.eq 11f
    mov x0, x22
    bl val_jhex4
    b 1b
10: mov w23, w22
11: mov x0, #92
    bl val_jputc
    mov x0, x23
    bl val_jputc
    b 1b
20: mov x0, x22
    bl val_jputc
    b 1b
// multi-byte UTF-8 -> \uXXXX (surrogate pairs above the BMP)
30: cmp w22, #0xC2
    b.lo 80f
    cmp w22, #0xE0
    b.hs 31f
    and x23, x22, #0x1f
    mov x24, #1
    mov x25, #0x80
    b 40f
31: cmp w22, #0xF0
    b.hs 32f
    and x23, x22, #0x0f
    mov x24, #2
    mov x25, #0x800
    b 40f
32: cmp w22, #0xF5
    b.hs 80f
    and x23, x22, #0x07
    mov x24, #3
    mov x25, #0x10000
40: add x9, x21, x24
    cmp x9, x20
    b.hs 80f
    mov x10, #1
41: add x12, x21, x10
    ldrb w11, [x19, x12]
    and w13, w11, #0xC0
    cmp w13, #0x80
    b.ne 80f
    and x11, x11, #0x3f
    orr x23, x11, x23, lsl #6
    add x10, x10, #1
    cmp x10, x24
    b.ls 41b
    cmp x23, x25                    // overlong
    b.lo 80f
    movz x9, #0x10, lsl #16
    movk x9, #0xffff
    cmp x23, x9
    b.hi 80f
    lsr x9, x23, #11                // UTF-16 surrogates are not characters
    cmp x9, #0x1b
    b.eq 80f
    add x21, x21, x24
    add x21, x21, #1
    cmp x23, #0x10, lsl #12
    b.hs 50f
    mov x0, x23
    bl val_jhex4
    b 1b
50: sub x23, x23, #0x10, lsl #12
    lsr x0, x23, #10
    mov x9, #0xD800
    orr x0, x0, x9
    bl val_jhex4
    and x0, x23, #0x3ff
    mov x9, #0xDC00
    orr x0, x0, x9
    bl val_jhex4
    b 1b
80: LA x9, _val_jstate
    mov x10, #1
    str x10, [x9, #JS_ERR]
    b 99f
90: mov x0, #34
    bl val_jputc
99: LEAVE

// void val_jrow(coll, row) — {"field":"value",...}
val_jrow:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x19, #COLL_NFIELDS]
    ldr x22, [x19, #COLL_FIELDS]
    mov x23, #0
    mov x0, #123
    bl val_jputc
1:  cmp x23, x21
    b.hs 2f
    cbz x23, 3f
    mov x0, #44
    bl val_jputc
3:  ldr x24, [x22, x23, lsl #3]
    mov x0, x24
    bl _str_len
    mov x1, x0
    mov x0, x24
    bl val_jstr
    mov x0, #58
    bl val_jputc
    ldr x24, [x20, x23, lsl #3]
    mov x0, x24
    bl _str_len
    mov x1, x0
    mov x0, x24
    bl val_jstr
    add x23, x23, #1
    b 1b
2:  mov x0, #125
    bl val_jputc
    LEAVE

// void val_jarr(ARR*) — list -> [...], anything else / stdClass -> {...}
val_jarr:
    ENTER
    mov x19, x0
    ldr x20, [x19, #ARR_COUNT]
    ldr x21, [x19, #ARR_ENTRIES]
    ldr x9, [x19, #ARR_FLAGS]
    tbnz x9, #0, 20f
    mov x10, #0                     // keys must be 0, 1, 2, ... in order
    mov x11, x21
1:  cmp x10, x20
    b.hs 10f
    ldr x12, [x11, #ENT_KEY+SLOT_T]
    cmp x12, #V_INT
    b.ne 20f
    ldr x12, [x11, #ENT_KEY+SLOT_A]
    cmp x12, x10
    b.ne 20f
    add x10, x10, #1
    add x11, x11, #ENT_SIZE
    b 1b
10: mov x0, #91
    bl val_jputc
    mov x22, #0
11: cmp x22, x20
    b.hs 12f
    cbz x22, 13f
    mov x0, #44
    bl val_jputc
13: mov x9, #ENT_SIZE
    madd x23, x22, x9, x21
    ldp x0, x1, [x23, #ENT_VAL]
    ldr x2, [x23, #ENT_VAL+SLOT_B]
    bl val_jval
    add x22, x22, #1
    b 11b
12: mov x0, #93
    bl val_jputc
    b 99f
20: mov x0, #123
    bl val_jputc
    mov x22, #0
21: cmp x22, x20
    b.hs 22f
    cbz x22, 23f
    mov x0, #44
    bl val_jputc
23: mov x9, #ENT_SIZE
    madd x23, x22, x9, x21
    ldp x0, x1, [x23, #ENT_KEY]
    ldr x2, [x23, #ENT_KEY+SLOT_B]
    bl _val_to_str                  // int keys become "0", "1", ...
    bl val_jstr
    mov x0, #58
    bl val_jputc
    ldp x0, x1, [x23, #ENT_VAL]
    ldr x2, [x23, #ENT_VAL+SLOT_B]
    bl val_jval
    add x22, x22, #1
    b 21b
22: mov x0, #125
    bl val_jputc
99: LEAVE

// void val_jval(t, a, b)
val_jval:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    cmp x19, #V_BOOL
    b.eq 10f
    cmp x19, #V_INT
    b.eq 20f
    cmp x19, #V_STR
    b.eq 30f
    cmp x19, #V_ARRAY
    b.eq 40f
    cmp x19, #V_TABLE
    b.eq 50f
    cmp x19, #V_ROW
    b.eq 60f
    cmp x19, #V_HTML
    b.eq 70f
    cmp x19, #V_OBJECT
    b.eq 70f
    LA x0, l_v_null
    bl val_jputz
    b 99f
10: LA x0, l_v_false
    LA x9, l_v_true
    cmp x20, #0
    csel x0, x9, x0, ne
    bl val_jputz
    b 99f
20: mov x0, x20
    bl val_int_str
    bl val_jputs
    b 99f
30: mov x0, x20
    mov x1, x21
    bl val_jstr
    b 99f
40: mov x0, x20
    bl val_jarr
    b 99f
50: mov x0, #91                     // a table is a list of rows
    bl val_jputc
    mov x22, #0
    ldr x23, [x20, #COLL_COUNT]
    ldr x24, [x20, #COLL_NFIELDS]
    ldr x25, [x20, #COLL_ROWS]
51: cmp x22, x23
    b.hs 52f
    cbz x22, 53f
    mov x0, #44
    bl val_jputc
53: mul x9, x22, x24
    add x1, x25, x9, lsl #3
    mov x0, x20
    bl val_jrow
    add x22, x22, #1
    b 51b
52: mov x0, #93
    bl val_jputc
    b 99f
60: mov x0, x20
    mov x1, x21
    bl val_jrow
    b 99f
70: mov x0, #123                    // objects without public properties
    bl val_jputc
    mov x0, #125
    bl val_jputc
99: LEAVE

// (ptr, len) _val_json(t, a, b) — "" when the value has invalid UTF-8
FN _val_json
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    LA x22, _val_jstate
    stp xzr, xzr, [x22, #JS_BUF]
    stp xzr, xzr, [x22, #JS_CAP]
    mov x0, x19
    mov x1, x20
    mov x2, x21
    bl val_jval
    ldr x9, [x22, #JS_ERR]
    cbnz x9, 1f
    ldp x0, x1, [x22, #JS_BUF]
    b 2f
1:  LA x0, l_v_empty
    mov x1, #0
2:  LEAVE
