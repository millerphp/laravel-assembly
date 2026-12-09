// ============================================================================
//  json_decode() — a JSON reader producing engine values (ENGINE.md, Values).
//  Used by the translator (lang/<locale>.json) and the json_decode() helper.
//
//  Objects become PHP arrays (assoc) or stdClass (ARRF_OBJECT); integers are
//  V_INT; a fraction, an exponent or an integer beyond int64 is a V_FLOAT
//  (correctly rounded, like zend_strtod). Malformed JSON (PHP's
//  syntax errors, control characters in strings, unpaired UTF-16 surrogates,
//  nesting deeper than 512) gives null. Strings are not UTF-8 validated.
// ============================================================================
.include "laravel.inc"

.equ JD_POS,   0
.equ JD_END,   8
.equ JD_ASSOC, 16
.equ JD_ERR,   24
.equ JD_MAX_DEPTH, 512

SECTION_CONST
jd_longmin: .ascii "9223372036854775808"

// (t,a,b) _json_decode(ptr, len, assoc)
FN _json_decode
    ENTER
    TLA x19, T_jd_st
    add x1, x0, x1
    stp x0, x1, [x19, #JD_POS]
    stp x2, xzr, [x19, #JD_ASSOC]
    mov x0, #0
    bl _jd_value
    mov x20, x0
    mov x21, x1
    mov x22, x2
    bl _jd_ws
    ldr x9, [x19, #JD_ERR]
    cbnz x9, 8f
    ldp x9, x10, [x19, #JD_POS]
    cmp x9, x10
    b.ne 8f                         // trailing input
    mov x0, x20
    mov x1, x21
    mov x2, x22
    LEAVE
8:  mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
    LEAVE

// void _jd_ws() — skip JSON whitespace (leaf)
_jd_ws:
    TLA x9, T_jd_st
    ldp x10, x11, [x9, #JD_POS]
1:  cmp x10, x11
    b.hs 2f
    ldrb w12, [x10]
    cmp w12, #32
    b.eq 3f
    cmp w12, #9
    b.eq 3f
    cmp w12, #10
    b.eq 3f
    cmp w12, #13
    b.ne 2f
3:  add x10, x10, #1
    b 1b
2:  str x10, [x9, #JD_POS]
    ret

// (t,a,b) _jd_fail() — record a syntax error, return null (leaf)
_jd_fail:
    TLA x9, T_jd_st
    mov x10, #1
    str x10, [x9, #JD_ERR]
    mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
    ret

// (t,a,b) _jd_value(depth) — one value at the cursor (after whitespace)
_jd_value:
    ENTER
    mov x19, x0
    bl _jd_ws
    TLA x20, T_jd_st
    ldp x21, x22, [x20, #JD_POS]
    cmp x21, x22
    b.hs 90f
    sub x23, x22, x21               // bytes left
    ldrb w9, [x21]
    cmp w9, #123                    // '{'
    b.eq 40f
    cmp w9, #91                     // '['
    b.eq 30f
    cmp w9, #34                     // '"'
    b.eq 20f
    cmp w9, #45                     // '-'
    b.eq 50f
    sub w10, w9, #48
    cmp w10, #10
    b.lo 50f
    // literals
    cmp x23, #4
    b.lo 90f
    ldr w10, [x21]                  // little-endian 4 bytes
    mov w11, #0x7274                // "true"
    movk w11, #0x6575, lsl #16
    cmp w10, w11
    b.ne 1f
    add x21, x21, #4
    str x21, [x20, #JD_POS]
    mov x0, #V_BOOL
    mov x1, #1
    b 99f
1:  mov w11, #0x756e                // "null"
    movk w11, #0x6c6c, lsl #16
    cmp w10, w11
    b.ne 2f
    add x21, x21, #4
    str x21, [x20, #JD_POS]
    mov x0, #V_NULL
    mov x1, #0
    b 99f
2:  cmp x23, #5
    b.lo 90f
    mov w11, #0x6166                // "fals" + 'e'
    movk w11, #0x736c, lsl #16
    cmp w10, w11
    b.ne 90f
    ldrb w10, [x21, #4]
    cmp w10, #101
    b.ne 90f
    add x21, x21, #5
    str x21, [x20, #JD_POS]
    mov x0, #V_BOOL
    mov x1, #0
    b 99f

20: bl _jd_string                   // string
    ldr x9, [x20, #JD_ERR]
    cbnz x9, 90f
    mov x2, x1
    mov x1, x0
    mov x0, #V_STR
    LEAVE

30: cmp x19, #JD_MAX_DEPTH          // array
    b.hs 90f
    add x21, x21, #1
    str x21, [x20, #JD_POS]
    mov x0, #4
    bl _arr_new
    cbz x0, 90f
    mov x24, x0
    bl _jd_ws
    ldp x21, x22, [x20, #JD_POS]
    cmp x21, x22
    b.hs 90f
    ldrb w9, [x21]
    cmp w9, #93                     // ']'
    b.eq 38f
31: add x0, x19, #1
    bl _jd_value
    ldr x9, [x20, #JD_ERR]
    cbnz x9, 90f
    mov x25, x0
    mov x26, x1
    mov x27, x2
    mov x0, x24
    bl _arr_push
    stp x25, x26, [x0]
    str x27, [x0, #16]
    bl _jd_ws
    ldp x21, x22, [x20, #JD_POS]
    cmp x21, x22
    b.hs 90f
    ldrb w9, [x21]
    add x21, x21, #1
    str x21, [x20, #JD_POS]
    cmp w9, #44                     // ','
    b.eq 31b
    cmp w9, #93
    b.ne 90f
    b 39f
38: add x21, x21, #1
    str x21, [x20, #JD_POS]
39: mov x0, #V_ARRAY
    mov x1, x24
    b 99f

40: cmp x19, #JD_MAX_DEPTH          // object
    b.hs 90f
    add x21, x21, #1
    str x21, [x20, #JD_POS]
    mov x0, #4
    bl _arr_new
    cbz x0, 90f
    mov x24, x0
    ldr x9, [x20, #JD_ASSOC]
    cbnz x9, 41f
    mov x9, #ARRF_OBJECT
    str x9, [x24, #ARR_FLAGS]
41: bl _jd_ws
    ldp x21, x22, [x20, #JD_POS]
    cmp x21, x22
    b.hs 90f
    ldrb w9, [x21]
    cmp w9, #125                    // '}'
    b.eq 48f
42: bl _jd_ws
    ldp x21, x22, [x20, #JD_POS]
    cmp x21, x22
    b.hs 90f
    ldrb w9, [x21]
    cmp w9, #34
    b.ne 90f
    bl _jd_string
    ldr x9, [x20, #JD_ERR]
    cbnz x9, 90f
    mov x25, x0                     // key
    mov x26, x1
    bl _jd_ws
    ldp x21, x22, [x20, #JD_POS]
    cmp x21, x22
    b.hs 90f
    ldrb w9, [x21]
    cmp w9, #58                     // ':'
    b.ne 90f
    add x21, x21, #1
    str x21, [x20, #JD_POS]
    add x0, x19, #1
    bl _jd_value
    ldr x9, [x20, #JD_ERR]
    cbnz x9, 90f
    mov x27, x2
    mov x28, x1
    mov x23, x0
    mov x0, x24
    mov x1, #V_STR
    mov x2, x25
    mov x3, x26
    bl _arr_slot
    stp x23, x28, [x0]
    str x27, [x0, #16]
    bl _jd_ws
    ldp x21, x22, [x20, #JD_POS]
    cmp x21, x22
    b.hs 90f
    ldrb w9, [x21]
    add x21, x21, #1
    str x21, [x20, #JD_POS]
    cmp w9, #44
    b.eq 42b
    cmp w9, #125
    b.ne 90f
    b 39b
48: add x21, x21, #1
    str x21, [x20, #JD_POS]
    b 39b

50: mov x23, x21                    // number: JSON grammar, then PHP's
    mov x24, #0                     // int-or-double choice (x24 = negative)
    cmp w9, #45
    b.ne 51f
    mov x24, #1
    add x21, x21, #1
51: cmp x21, x22
    b.hs 90f
    ldrb w9, [x21]
    sub w9, w9, #48
    cmp w9, #10
    b.hs 90f
    mov x26, x21                    // first digit
    add x21, x21, #1
    cbz w9, 53f                     // a leading 0 stands alone
52: bl jd_digits
53: sub x27, x21, x26               // integer digits
    mov x25, #0                     // a fraction or an exponent: a double
    cmp x21, x22
    b.hs 55f
    ldrb w9, [x21]
    cmp w9, #46
    b.ne 54f
    add x21, x21, #1
    bl jd_digit1
    cbz x0, 90f
    mov x25, #1
    cmp x21, x22
    b.hs 55f
    ldrb w9, [x21]
54: orr w9, w9, #0x20
    cmp w9, #101
    b.ne 55f
    add x21, x21, #1
    cmp x21, x22
    b.hs 90f
    ldrb w9, [x21]
    cmp w9, #43
    b.eq 541f
    cmp w9, #45
    b.ne 542f
541: add x21, x21, #1
542: bl jd_digit1
    cbz x0, 90f
    mov x25, #1
55: str x21, [x20, #JD_POS]
    cbnz x25, 57f
    cmp x27, #19                    // ints beyond int64 become doubles
    b.lo 56f
    b.hi 57f
    LA x10, jd_longmin
    mov x11, #0
551: cmp x11, #19
    b.hs 552f
    ldrb w12, [x26, x11]
    ldrb w13, [x10, x11]
    add x11, x11, #1
    cmp w12, w13
    b.eq 551b
    b.lo 56f
    b 57f
552: cbz x24, 57f                   // -9223372036854775808 fits
56: mov x25, #0
    mov x11, #10
561: cmp x26, x21
    b.hs 562f
    ldrb w9, [x26], #1
    sub x9, x9, #48
    madd x25, x25, x11, x9
    b 561b
562: cmp x24, #0
    cneg x1, x25, ne
    mov x0, #V_INT
    b 99f
57: mov x0, x23
    sub x1, x21, x23
    bl _flt_strtod
    mov x1, x0
    mov x0, #V_FLOAT
    b 99f

90: bl _jd_fail
    LEAVE
99: mov x2, #0
    LEAVE

// leaf: advance x21 over decimal digits (to x22)
jd_digits:
1:  cmp x21, x22
    b.hs 2f
    ldrb w9, [x21]
    sub w9, w9, #48
    cmp w9, #10
    b.hs 2f
    add x21, x21, #1
    b 1b
2:  ret

// bool jd_digit1() — leaf: at least one digit at x21, then all of them
jd_digit1:
    mov x0, #0
    cmp x21, x22
    b.hs 2f
    ldrb w9, [x21]
    sub w9, w9, #48
    cmp w9, #10
    b.hs 2f
    mov x0, #1
1:  cmp x21, x22
    b.hs 2f
    ldrb w9, [x21]
    sub w9, w9, #48
    cmp w9, #10
    b.hs 2f
    add x21, x21, #1
    b 1b
2:  ret

// (ptr, len) _jd_string() — the string at the cursor ('"'), unescaped;
// sets the error flag on failure
_jd_string:
    ENTER
    TLA x19, T_jd_st
    ldp x20, x21, [x19, #JD_POS]
    add x20, x20, #1                // contents
    mov x22, x20                    // scan
    mov x23, #0                     // escapes seen
1:  cmp x22, x21
    b.hs 90f
    ldrb w9, [x22]
    cmp w9, #34
    b.eq 2f
    cmp w9, #32
    b.lo 90f
    cmp w9, #92
    b.ne 3f
    mov x23, #1
    add x22, x22, #2
    b 1b
3:  add x22, x22, #1
    b 1b
2:  add x9, x22, #1
    str x9, [x19, #JD_POS]
    cbnz x23, 10f
    mov x0, x20
    sub x1, x22, x20
    LEAVE
    // decode escapes into a buffer no longer than the source
10: sub x0, x22, x20
    add x0, x0, #1
    bl _arena_alloc
    cbz x0, 90f
    mov x24, x0                     // start
    mov x25, x0                     // out
11: cmp x20, x22
    b.hs 19f
    ldrb w9, [x20], #1
    cmp w9, #92
    b.eq 12f
    strb w9, [x25], #1
    b 11b
12: ldrb w9, [x20], #1
    mov w10, #34
    cmp w9, #34
    b.eq 18f
    mov w10, #92
    cmp w9, #92
    b.eq 18f
    mov w10, #47
    cmp w9, #47
    b.eq 18f
    mov w10, #8
    cmp w9, #98
    b.eq 18f
    mov w10, #12
    cmp w9, #102
    b.eq 18f
    mov w10, #10
    cmp w9, #110
    b.eq 18f
    mov w10, #13
    cmp w9, #114
    b.eq 18f
    mov w10, #9
    cmp w9, #116
    b.eq 18f
    cmp w9, #117                    // 'u'
    b.ne 90f
    mov x0, x20
    mov x1, x22
    bl _jd_hex4
    tbnz x0, #63, 90f
    add x20, x20, #4
    mov x26, x0
    mov x9, #0xd800
    sub x10, x26, x9
    cmp x10, #0x800
    b.hs 15f                        // not a surrogate
    cmp x10, #0x400
    b.hs 90f                        // a lone low surrogate
    sub x9, x22, x20                // a high one: "\uDC00".."\uDFFF" must follow
    cmp x9, #6
    b.lt 90f
    ldrb w9, [x20]
    cmp w9, #92
    b.ne 90f
    ldrb w9, [x20, #1]
    cmp w9, #117
    b.ne 90f
    add x0, x20, #2
    mov x1, x22
    bl _jd_hex4
    tbnz x0, #63, 90f
    mov x9, #0xdc00
    sub x9, x0, x9
    cmp x9, #0x400
    b.hs 90f
    add x20, x20, #6
    mov x10, #0xd800
    sub x26, x26, x10
    lsl x26, x26, #10
    add x26, x26, x9
    add x26, x26, #0x10000
15: mov x0, x26                     // UTF-8
    cmp x0, #0x80
    b.hs 16f
    strb w0, [x25], #1
    b 11b
16: cmp x0, #0x800
    b.hs 17f
    lsr x9, x0, #6
    orr x9, x9, #0xc0
    strb w9, [x25], #1
    b 175f
17: cmp x0, #0x10000
    b.hs 171f
    lsr x9, x0, #12
    orr x9, x9, #0xe0
    strb w9, [x25], #1
    b 174f
171: lsr x9, x0, #18
    orr x9, x9, #0xf0
    strb w9, [x25], #1
    lsr x9, x0, #12
    and x9, x9, #0x3f
    orr x9, x9, #0x80
    strb w9, [x25], #1
174: lsr x9, x0, #6
    and x9, x9, #0x3f
    orr x9, x9, #0x80
    strb w9, [x25], #1
175: and x9, x0, #0x3f
    orr x9, x9, #0x80
    strb w9, [x25], #1
    b 11b
18: strb w10, [x25], #1
    b 11b
19: mov x0, x24
    sub x1, x25, x24
    LEAVE
90: mov x9, #1
    str x9, [x19, #JD_ERR]
    mov x0, #0
    mov x1, #0
    LEAVE

// int _jd_hex4(ptr, end) — four hex digits, -1 if not (leaf)
_jd_hex4:
    sub x9, x1, x0
    cmp x9, #4
    b.lt 8f
    mov x10, #0
    mov x11, #4
1:  ldrb w9, [x0], #1
    sub w12, w9, #48
    cmp w12, #10
    b.lo 2f
    orr w9, w9, #0x20
    sub w12, w9, #87                // 'a' - 10
    cmp w12, #10
    b.lo 8f
    cmp w12, #16
    b.hs 8f
2:  lsl x10, x10, #4
    add x10, x10, x12
    subs x11, x11, #1
    b.ne 1b
    mov x0, x10
    ret
8:  mov x0, #-1
    ret

// json_decode(json, associative = null, depth, flags) — depth and flags are
// ignored
FN _fn_json_decode
    ENTER
    mov x19, x0
    mov x20, x1
    cbz x20, 8f
    ldp x0, x1, [x19]
    ldr x2, [x19, #16]
    bl _val_to_str
    mov x21, x0
    mov x22, x1
    mov x23, #0
    cmp x20, #2
    b.lo 1f
    ldp x0, x1, [x19, #24]
    ldr x2, [x19, #40]
    bl _val_truthy
    mov x23, x0
1:  mov x0, x21
    mov x1, x22
    mov x2, x23
    bl _json_decode
    LEAVE
8:  mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
    LEAVE
