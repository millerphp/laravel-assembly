// ============================================================================
//  Blade expressions — a recursive-descent parser that evaluates a PHP
//  expression subset as it reads it (no AST). Contract: framework/View/ENGINE.md
//
//    (t,a,b) _expr_eval(ptr, len)        one expression, trailing input = error
//    void    _expr_exec(ptr, len)        @php: statements separated by ';'
//    void    _expr_assign(lv_ptr, lv_len, t,a,b)   store through an lvalue
//
//  Local conventions
//    x27 = cursor, x28 = end of input. They are the parser's "globals": the
//    internal parse functions (PRO/EPI frames) advance x27 and never restore
//    it. Functions that must preserve the cursor (the public entry points,
//    Lx_eval_span, Lx_store_lv) use ENTER/LEAVE, which save x19-x28.
//    Values travel in x0-x2 (type, a, b) like everywhere else in the engine.
//
//  Short-circuiting parses the untaken side with _expr_skip raised: nothing
//  is called, stored or allocated, every result is null.
// ============================================================================
.include "laravel.inc"

.equ MAX_DEPTH, 512                 /* ~2 per nesting level of ( ) */
.equ MAX_ARGS,  16

SECTION_DATA
.p2align 3

SECTION_CSTRING
l_x_eol:    .byte 10, 0
l_x_scalar: .asciz "scalar"
l_xc_inf: .asciz "inf"
l_xc_nan: .asciz "nan"
l_xc_m_pi: .asciz "m_pi"
l_xc_m_e: .asciz "m_e"
l_xc_m_sqrt2: .asciz "m_sqrt2"
l_xc_m_pi_2: .asciz "m_pi_2"
l_xc_m_pi_4: .asciz "m_pi_4"
l_xc_m_1_pi: .asciz "m_1_pi"
l_xc_m_2_pi: .asciz "m_2_pi"
l_xc_m_ln2: .asciz "m_ln2"
l_xc_m_ln10: .asciz "m_ln10"
l_xc_m_log2e: .asciz "m_log2e"
l_xc_m_log10e: .asciz "m_log10e"
l_xc_m_sqrt1_2: .asciz "m_sqrt1_2"
l_xc_php_float_epsilon: .asciz "php_float_epsilon"
l_xc_php_float_max: .asciz "php_float_max"
l_xc_php_float_min: .asciz "php_float_min"
l_xc_php_float_dig: .asciz "php_float_dig"
l_xc_php_int_min: .asciz "php_int_min"
l_xc_php_int_size: .asciz "php_int_size"
l_xc_php_round_half_up: .asciz "php_round_half_up"
l_xc_php_round_half_down: .asciz "php_round_half_down"
l_xc_php_round_half_even: .asciz "php_round_half_even"
l_xc_php_round_half_odd: .asciz "php_round_half_odd"

SECTION_DATA
.p2align 3
// float and int constants: name, type, value (names compare case-insensitively)
l_x_consts:
    .quad l_xc_inf, 9, 0x7ff0000000000000
    .quad l_xc_nan, 9, 0x7ff8000000000000
    .quad l_xc_m_pi, 9, 0x400921fb54442d18
    .quad l_xc_m_e, 9, 0x4005bf0a8b145769
    .quad l_xc_m_sqrt2, 9, 0x3ff6a09e667f3bcd
    .quad l_xc_m_pi_2, 9, 0x3ff921fb54442d18
    .quad l_xc_m_pi_4, 9, 0x3fe921fb54442d18
    .quad l_xc_m_1_pi, 9, 0x3fd45f306dc9c883
    .quad l_xc_m_2_pi, 9, 0x3fe45f306dc9c883
    .quad l_xc_m_ln2, 9, 0x3fe62e42fefa39ef
    .quad l_xc_m_ln10, 9, 0x40026bb1bbb55516
    .quad l_xc_m_log2e, 9, 0x3ff71547652b82fe
    .quad l_xc_m_log10e, 9, 0x3fdbcb7b1526e50e
    .quad l_xc_m_sqrt1_2, 9, 0x3fe6a09e667f3bcd
    .quad l_xc_php_float_epsilon, 9, 0x3cb0000000000000
    .quad l_xc_php_float_max, 9, 0x7fefffffffffffff
    .quad l_xc_php_float_min, 9, 0x10000000000000
    .quad l_xc_php_float_dig, 2, 0xf
    .quad l_xc_php_int_min, 2, 0x8000000000000000
    .quad l_xc_php_int_size, 2, 0x8
    .quad l_xc_php_round_half_up, 2, 0x1
    .quad l_xc_php_round_half_down, 2, 0x2
    .quad l_xc_php_round_half_even, 2, 0x3
    .quad l_xc_php_round_half_odd, 2, 0x4
    .quad 0

// ---------------------------------------------------------------------------
//  Macros
// ---------------------------------------------------------------------------
// frame that keeps x19-x26 (but not the cursor x27/x28)
.macro PRO
    stp x29, x30, [sp, #-80]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    stp x23, x24, [sp, #48]
    stp x25, x26, [sp, #64]
.endm

.macro EPI
    ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x23, x24, [sp, #48]
    ldp x25, x26, [sp, #64]
    ldp x29, x30, [sp], #80
    ret
.endm

// \w = byte at cursor + \off, or 0 past the end (clobbers x16)
.macro PEEK w, off
    add x16, x27, #\off
    cmp x16, x28
    b.hs Lpk0_\@
    ldrb \w, [x16]
    b Lpk1_\@
Lpk0_\@:
    mov \w, #0
Lpk1_\@:
.endm

.macro SKIP_ON
    TLA x9, T_expr_skip
    mov x10, #1
    str x10, [x9]
.endm

.macro SKIP_OFF
    TLA x9, T_expr_skip
    str xzr, [x9]
.endm

// branch to \label if the skip flag is up
.macro IF_SKIP label
    TLDG x9, T_expr_skip
    cbnz x9, \label
.endm

.macro ERR msg
    LSTR x0, "\msg"
    bl _val_set_error
.endm

.macro NULL3
    mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
.endm

.macro SAVE3                       // x19..x21 = x0..x2
    mov x19, x0
    mov x20, x1
    mov x21, x2
.endm

.macro LOAD3                       // x0..x2 = x19..x21
    mov x0, x19
    mov x1, x20
    mov x2, x21
.endm

// operator matchers: if the input is at \text, consume \n bytes and return
// the handler \handler (OPM) / return "no operator" (OPX)
.macro OPM text, n, handler
    LSTR x0, "\text"
    bl Lx_at
    cbz x0, Lom\@
    add x27, x27, #\n
    adr x0, \handler
    b 9f
Lom\@:
.endm

.macro OPX text
    LSTR x0, "\text"
    bl Lx_at
    cbnz x0, 8f
.endm

// ===========================================================================
//  Public entry points
// ===========================================================================

// (t,a,b) _expr_eval(ptr, len)
FN _expr_eval
    ENTER
    mov x27, x0
    add x28, x0, x1
    TLDG x19, T_expr_skip
    SKIP_OFF
    bl Lx_or
    mov x20, x0
    mov x21, x1
    mov x22, x2
    bl Lx_ws
    cmp x27, x28
    b.hs 1f
    ERR "syntax error, unexpected input after expression"
1:  TSTG x19, T_expr_skip, x9
    TLDG x9, T_val_error
    cbnz x9, 2f
    cmp x20, #V_UNDEF
    b.eq 2f
    mov x0, x20
    mov x1, x21
    mov x2, x22
    LEAVE
2:  NULL3
    LEAVE

// void _expr_exec(ptr, len)
FN _expr_exec
    ENTER
    mov x27, x0
    add x28, x0, x1
    TLDG x19, T_expr_skip
    SKIP_OFF
1:  bl Lx_ws
    cmp x27, x28
    b.hs 9f
    TLDG x9, T_val_error
    cbnz x9, 9f
    PEEK w9, 0
    cmp w9, #59                     // ';'
    b.ne 2f
    add x27, x27, #1
    b 1b
2:  bl Lx_or
    bl Lx_ws
    cmp x27, x28
    b.hs 9f
    PEEK w9, 0
    cmp w9, #59
    b.ne 3f
    add x27, x27, #1
    b 1b
3:  ERR "syntax error, expected ';'"
9:  TSTG x19, T_expr_skip, x9
    LEAVE

// void _expr_assign(lv_ptr, lv_len, t, a, b)
FN _expr_assign
    ENTER
    TLDG x19, T_expr_skip
    SKIP_OFF
    add x1, x0, x1
    bl Lx_store_lv
    TSTG x19, T_expr_skip, x9
    LEAVE

// ===========================================================================
//  Lexical helpers (leaf functions unless noted)
// ===========================================================================

// skip whitespace and comments (// …, # …, /* … */)
Lx_ws:
1:  cmp x27, x28
    b.hs 9f
    ldrb w9, [x27]
    cmp w9, #32
    b.eq 2f
    sub w10, w9, #9                 // \t \n \v \f \r
    cmp w10, #4
    b.ls 2f
    cmp w9, #47                     // '/'
    b.eq 3f
    cmp w9, #35                     // '#'
    b.eq 5f
9:  ret
2:  add x27, x27, #1
    b 1b
3:  add x10, x27, #1
    cmp x10, x28
    b.hs 9b
    ldrb w11, [x10]
    cmp w11, #47
    b.eq 7f
    cmp w11, #42                    // '*'
    b.ne 9b
    add x27, x27, #2
4:  cmp x27, x28                    // inside /* */
    b.hs 9b
    ldrb w9, [x27], #1
    cmp w9, #42
    b.ne 4b
    cmp x27, x28
    b.hs 9b
    ldrb w9, [x27]
    cmp w9, #47
    b.ne 4b
    add x27, x27, #1
    b 1b
5:  add x10, x27, #1                // '#[' is an attribute, not a comment
    cmp x10, x28
    b.hs 7f
    ldrb w11, [x10]
    cmp w11, #91
    b.eq 9b
7:  cmp x27, x28                    // to the end of the line
    b.hs 9b
    ldrb w9, [x27], #1
    cmp w9, #10
    b.ne 7b
    b 1b

// bool Lx_at(cstr) — does the input at the cursor start with cstr?
Lx_at:
    mov x10, x27
1:  ldrb w9, [x0], #1
    cbz w9, 2f
    cmp x10, x28
    b.hs 3f
    ldrb w11, [x10], #1
    cmp w9, w11
    b.ne 3f
    b 1b
2:  mov x0, #1
    ret
3:  mov x0, #0
    ret

// bool Lx_isid0(ch) — can ch start an identifier?
Lx_isid0:
    orr w1, w0, #0x20
    sub w1, w1, #97
    cmp w1, #25
    b.ls 1f
    cmp w0, #95
    b.eq 1f
    cmp w0, #128
    b.hs 1f
    mov x0, #0
    ret
1:  mov x0, #1
    ret

// (ptr, len) Lx_name() / Lx_qname() — identifier at the cursor (len 0 if
// none); Lx_qname also accepts namespace separators '\'.
Lx_name:
    mov x12, #0
    b 0f
Lx_qname:
    mov x12, #1
0:  mov x0, x27
    mov x10, x27
1:  cmp x10, x28
    b.hs 8f
    ldrb w9, [x10]
    orr w11, w9, #0x20
    sub w11, w11, #97
    cmp w11, #25
    b.ls 2f
    cmp w9, #95
    b.eq 2f
    cmp w9, #128
    b.hs 2f
    cmp w9, #92
    b.ne 3f
    cbz x12, 8f
    b 2f
3:  sub w11, w9, #48
    cmp w11, #9
    b.hi 8f
    cmp x10, x0                     // no leading digit
    b.eq 8f
2:  add x10, x10, #1
    b 1b
8:  sub x1, x10, x0
    mov x27, x10
    ret

// bool Lx_ieq(ptr, len, lower_cstr) — ASCII case-insensitive equality
Lx_ieq:
1:  ldrb w4, [x2], #1
    cbz w4, 3f
    cbz x1, 4f
    ldrb w3, [x0], #1
    sub w5, w3, #65
    cmp w5, #25
    b.hi 2f
    add w3, w3, #32
2:  cmp w3, w4
    b.ne 4f
    sub x1, x1, #1
    b 1b
3:  cmp x1, #0
    cset x0, eq
    ret
4:  mov x0, #0
    ret

// bool Lx_kw(lower_cstr) — consume the keyword if it is the next word
Lx_kw:
    PRO
    mov x19, x0
    bl Lx_ws
    mov x20, x27
    bl Lx_name
    cbz x1, 8f
    mov x2, x19
    bl Lx_ieq
    cbnz x0, 9f
8:  mov x27, x20
    mov x0, #0
9:  EPI

// bool Lx_expect(ch) — consume ch (after whitespace) or set a syntax error
Lx_expect:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov w19, w0
    bl Lx_ws
    PEEK w9, 0
    cmp w9, w19
    b.ne 1f
    add x27, x27, #1
    mov x0, #1
    b 9f
1:  ERR "syntax error, unexpected token"
    mov x0, #0
9:  ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// (t,a,b) Lx_put(slot, t, a, b) — store a copy of a value into a slot:
// undefined becomes null, an array loses its owner (copy-on-write).
Lx_put:
    cmp x1, #V_UNDEF
    b.ne 1f
    mov x1, #V_NULL
    mov x2, #0
    mov x3, #0
1:  cmp x1, #V_ARRAY
    b.ne 2f
    str xzr, [x2, #ARR_OWNER]
2:  stp x1, x2, [x0]
    str x3, [x0, #16]
    mov x0, x1
    mov x1, x2
    mov x2, x3
    ret

// (t,a,b) Lx_readvar(name_ptr, name_len)
Lx_readvar:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _var_find
    cbz x0, 1f
    ldr x1, [x0, #8]
    ldr x2, [x0, #16]
    ldr x0, [x0]
    b 9f
1:  mov x0, #V_UNDEF
    mov x1, #0
    mov x2, #0
9:  ldp x29, x30, [sp], #16
    ret

// ===========================================================================
//  Precedence levels, loosest first
// ===========================================================================

// or — the top level; also guards the recursion depth
Lx_or:
    PRO
    TLA x9, T_expr_depth
    ldr x10, [x9]
    add x10, x10, #1
    str x10, [x9]
    cmp x10, #MAX_DEPTH
    b.hi 8f
    adr x0, Lx_xor
    mov x1, #1
    adr x2, Lm_or
    bl Lx_sc
    b 9f
8:  ERR "expression nested too deeply"
    NULL3
9:  TLA x9, T_expr_depth
    ldr x10, [x9]
    sub x10, x10, #1
    str x10, [x9]
    EPI

Lx_xor:
    PRO
    bl Lx_andk
    SAVE3
1:  LSTR x0, "xor"
    bl Lx_kw
    cbz x0, 9f
    bl Lx_andk
    IF_SKIP 2f
    mov x22, x0
    mov x23, x1
    mov x24, x2
    LOAD3
    bl _val_truthy
    cmp x0, #0
    cset x25, ne
    mov x0, x22
    mov x1, x23
    mov x2, x24
    bl _val_truthy
    cmp x0, #0
    cset x0, ne
    eor x20, x0, x25
    mov x19, #V_BOOL
    mov x21, #0
    b 1b
2:  mov x19, #V_NULL
    mov x20, #0
    mov x21, #0
    b 1b
9:  LOAD3
    EPI

Lx_andk:
    adr x0, Lx_tern
    mov x1, #0
    adr x2, Lm_andkw
    b Lx_sc

// ternary  c ? x : y   and   c ?: y
// (assignment is handled where its lvalue starts, in Lx_var)
Lx_tern:
    PRO
    bl Lx_coal
    SAVE3
1:  bl Lx_ws
    PEEK w9, 0
    cmp w9, #63                     // '?'
    b.ne 9f
    PEEK w9, 1
    cmp w9, #63
    b.eq 9f
    add x27, x27, #1
    bl Lx_ws
    PEEK w9, 0
    cmp w9, #58                     // ':' — the short ternary
    b.eq 5f
    IF_SKIP 4f
    LOAD3
    bl _val_truthy
    cbz x0, 3f
    bl Lx_or                        // taken: middle
    SAVE3
    mov w0, #58
    bl Lx_expect
    SKIP_ON
    bl Lx_coal
    SKIP_OFF
    b 1b
3:  SKIP_ON                         // not taken: else
    bl Lx_or
    SKIP_OFF
    mov w0, #58
    bl Lx_expect
    bl Lx_coal
    SAVE3
    b 1b
4:  bl Lx_or                        // skipping both
    mov w0, #58
    bl Lx_expect
    bl Lx_coal
    b 6f
5:  add x27, x27, #1
    IF_SKIP 7f
    LOAD3
    bl _val_truthy
    cbz x0, 51f
    SKIP_ON
    bl Lx_coal
    SKIP_OFF
    b 1b
51: bl Lx_coal
    SAVE3
    b 1b
7:  bl Lx_coal
6:  mov x19, #V_NULL
    mov x20, #0
    mov x21, #0
    b 1b
9:  LOAD3
    EPI

// a ?? b  (right-associative)
Lx_coal:
    PRO
    bl Lx_lor
    SAVE3
    bl Lx_ws
    PEEK w9, 0
    cmp w9, #63
    b.ne 9f
    PEEK w9, 1
    cmp w9, #63
    b.ne 9f
    PEEK w9, 2
    cmp w9, #61                     // '??=' is an assignment
    b.eq 9f
    add x27, x27, #2
    IF_SKIP 4f
    cmp x19, #V_NULL
    b.le 3f
    SKIP_ON
    bl Lx_coal
    SKIP_OFF
    b 9f
3:  bl Lx_coal
    SAVE3
    b 9f
4:  bl Lx_coal
    mov x19, #V_NULL
    mov x20, #0
    mov x21, #0
9:  LOAD3
    EPI

Lx_lor:
    adr x0, Lx_land
    mov x1, #1
    adr x2, Lm_oror
    b Lx_sc

Lx_land:
    adr x0, Lx_eq
    mov x1, #0
    adr x2, Lm_andand
    b Lx_sc

Lx_eq:
    adr x0, Lx_rel
    adr x1, Lm_eq
    b Lx_bin

Lx_rel:
    adr x0, Lx_cat
    adr x1, Lm_rel
    b Lx_bin

Lx_cat:
    adr x0, Lx_add
    adr x1, Lm_cat
    b Lx_bin

Lx_add:
    adr x0, Lx_mul
    adr x1, Lm_add
    b Lx_bin

Lx_mul:
    adr x0, Lx_unary
    adr x1, Lm_mul
    b Lx_bin

// (t,a,b) Lx_sc(next, is_or, matcher) — short-circuit logic, result bool.
// matcher() consumes the operator and returns 1, or returns 0.
Lx_sc:
    PRO
    mov x23, x0
    mov x24, x1
    mov x25, x2
    blr x23
    SAVE3
1:  blr x25
    cbz x0, 9f
    IF_SKIP 5f
    LOAD3
    bl _val_truthy
    cmp x0, #0
    cset x0, ne
    cmp x0, x24                     // true for or / false for and decides
    b.eq 4f
    blr x23
    bl _val_truthy
    cmp x0, #0
    cset x20, ne
    mov x19, #V_BOOL
    mov x21, #0
    b 1b
4:  SKIP_ON
    blr x23
    SKIP_OFF
    mov x19, #V_BOOL
    mov x20, x24
    mov x21, #0
    b 1b
5:  blr x23
    mov x19, #V_NULL
    mov x20, #0
    mov x21, #0
    b 1b
9:  LOAD3
    EPI

// (t,a,b) Lx_bin(next, matcher) — left-associative binary operators.
// matcher() consumes the operator and returns its handler
// (t,a,b) handler(t1,a1,b1, t2,a2,b2), or 0.
Lx_bin:
    PRO
    mov x23, x0
    mov x24, x1
    blr x23
    SAVE3
1:  blr x24
    cbz x0, 9f
    mov x25, x0
    blr x23
    IF_SKIP 2f
    mov x3, x0
    mov x4, x1
    mov x5, x2
    LOAD3
    blr x25
    SAVE3
    b 1b
2:  mov x19, #V_NULL
    mov x20, #0
    mov x21, #0
    b 1b
9:  LOAD3
    EPI

// unary ! - + @ and casts; operand binds tighter than * / %, looser than **
Lx_unary:
    PRO
    TLA x9, T_expr_depth
    ldr x10, [x9]
    add x10, x10, #1
    str x10, [x9]
    cmp x10, #MAX_DEPTH
    b.hi Lu_deep
    bl Lx_ws
    PEEK w9, 0
    PEEK w10, 1
    cmp w9, w10                     // ++ / -- : prefix inc/dec (a primary)
    b.ne 1f
    cmp w9, #45
    b.eq Lu_pow
    cmp w9, #43
    b.eq Lu_pow
1:  cmp w9, #33                     // !
    b.eq Lu_not
    cmp w9, #45                     // -
    b.eq Lu_neg
    cmp w9, #43                     // +
    b.eq Lu_pos
    cmp w9, #64                     // @
    b.eq Lu_at
    cmp w9, #40                     // ( — maybe a cast
    b.eq Lu_paren
Lu_pow:
    bl Lx_pow
    b Lu_out
Lu_not:
    add x27, x27, #1
    bl Lx_unary
    IF_SKIP Lu_null
    bl _val_truthy
    cmp x0, #0
    cset x1, eq
    mov x0, #V_BOOL
    mov x2, #0
    b Lu_out
Lu_neg:
    add x27, x27, #1
    bl Lx_unary
    IF_SKIP Lu_null
    mov x3, #V_INT                  // PHP compiles -x as x * -1
    mov x4, #-1
    mov x5, #0
    bl _val_mul
    b Lu_out
Lu_pos:
    add x27, x27, #1
    bl Lx_unary
    IF_SKIP Lu_null
    mov x3, #V_INT                  // and +x as x * 1
    mov x4, #1
    mov x5, #0
    bl _val_mul
    b Lu_out
Lu_at:
    add x27, x27, #1
    bl Lx_unary
    b Lu_out
Lu_paren:
    mov x19, x27
    add x27, x27, #1
    bl Lx_ws
    bl Lx_name
    cbz x1, Lu_restore
    mov x20, x0
    mov x21, x1
    bl Lx_ws
    PEEK w9, 0
    cmp w9, #41                     // )
    b.ne Lu_restore
    mov x22, #1
    mov x0, x20
    mov x1, x21
    LSTR x2, "int"
    bl Lx_ieq
    cbnz x0, Lu_cast
    mov x0, x20
    mov x1, x21
    LSTR x2, "integer"
    bl Lx_ieq
    cbnz x0, Lu_cast
    mov x22, #6
    mov x0, x20
    mov x1, x21
    LSTR x2, "float"
    bl Lx_ieq
    cbnz x0, Lu_cast
    mov x0, x20
    mov x1, x21
    LSTR x2, "double"
    bl Lx_ieq
    cbnz x0, Lu_cast
    mov x22, #2
    mov x0, x20
    mov x1, x21
    LSTR x2, "string"
    bl Lx_ieq
    cbnz x0, Lu_cast
    mov x22, #3
    mov x0, x20
    mov x1, x21
    LSTR x2, "bool"
    bl Lx_ieq
    cbnz x0, Lu_cast
    mov x0, x20
    mov x1, x21
    LSTR x2, "boolean"
    bl Lx_ieq
    cbnz x0, Lu_cast
    mov x22, #4
    mov x0, x20
    mov x1, x21
    LSTR x2, "array"
    bl Lx_ieq
    cbnz x0, Lu_cast
    mov x22, #5
    mov x0, x20
    mov x1, x21
    LSTR x2, "object"
    bl Lx_ieq
    cbnz x0, Lu_cast
Lu_restore:
    mov x27, x19
    b Lu_pow
Lu_cast:
    add x27, x27, #1                // )
    bl Lx_unary
    IF_SKIP Lu_null
    cmp x22, #1
    b.ne 6f
    bl _val_to_int
    mov x1, x0
    mov x0, #V_INT
    mov x2, #0
    b Lu_out
6:  cmp x22, #6
    b.ne 1f
    bl _val_to_float
    mov x1, x0
    mov x0, #V_FLOAT
    mov x2, #0
    b Lu_out
1:  cmp x22, #2
    b.ne 2f
    bl _val_to_str
    mov x2, x1
    mov x1, x0
    mov x0, #V_STR
    b Lu_out
2:  cmp x22, #3
    b.ne 3f
    bl _val_truthy
    cmp x0, #0
    cset x1, ne
    mov x0, #V_BOOL
    mov x2, #0
    b Lu_out
3:  cmp x22, #4
    b.ne 4f
    bl Lx_to_array
    b Lu_out
4:  bl Lx_to_object
    b Lu_out
Lu_deep:
    ERR "expression nested too deeply"
Lu_null:
    NULL3
Lu_out:
    TLA x9, T_expr_depth
    ldr x10, [x9]
    sub x10, x10, #1
    str x10, [x9]
    EPI

// a ** b — right-associative, binds tighter than unary minus on its left
Lx_pow:
    PRO
    bl Lx_post
    SAVE3
    bl Lx_ws
    PEEK w9, 0
    cmp w9, #42
    b.ne 9f
    PEEK w9, 1
    cmp w9, #42
    b.ne 9f
    PEEK w9, 2
    cmp w9, #61                     // **=
    b.eq 9f
    add x27, x27, #2
    bl Lx_unary
    IF_SKIP 2f
    mov x3, x0
    mov x4, x1
    mov x5, x2
    LOAD3
    bl _val_pow
    SAVE3
    b 9f
2:  mov x19, #V_NULL
    mov x20, #0
    mov x21, #0
9:  LOAD3
    EPI

// postfix: [expr]  ->name  ?->name  ->name(args)
Lx_post:
    PRO
    bl Lx_primary
    SAVE3
    mov x22, #0                     // 1 = a ?-> raised the skip flag
1:  bl Lx_ws
    PEEK w9, 0
    cmp w9, #91                     // [
    b.eq 2f
    cmp w9, #45                     // ->
    b.ne 11f
    PEEK w10, 1
    cmp w10, #62
    b.ne 9f
    add x27, x27, #2
    mov x23, #0
    b 3f
11: cmp w9, #63                     // ?->
    b.ne 9f
    PEEK w10, 1
    cmp w10, #45
    b.ne 9f
    PEEK w10, 2
    cmp w10, #62
    b.ne 9f
    add x27, x27, #3
    mov x23, #1
    b 3f
2:  add x27, x27, #1
    bl Lx_or
    mov x24, x0
    mov x25, x1
    mov x26, x2
    mov w0, #93                     // ]
    bl Lx_expect
    IF_SKIP 21f
    mov x3, x24
    mov x4, x25
    mov x5, x26
    LOAD3
    bl _val_index
    SAVE3
    b 1b
21: mov x19, #V_NULL
    mov x20, #0
    mov x21, #0
    b 1b
3:  bl Lx_ws
    bl Lx_name
    cbz x1, 8f
    mov x24, x0
    mov x25, x1
    cbz x23, 4f
    IF_SKIP 4f
    cmp x19, #V_NULL
    b.gt 4f
    SKIP_ON                         // null?->… : the rest of the chain is null
    mov x22, #1
4:  bl Lx_ws
    PEEK w9, 0
    cmp w9, #40                     // (
    b.ne 5f
    LOAD3
    mov x3, x24
    mov x4, x25
    bl Lx_mcall
    SAVE3
    b 1b
5:  IF_SKIP 21b
    LOAD3
    mov x3, x24
    mov x4, x25
    bl _val_prop
    SAVE3
    b 1b
8:  ERR "syntax error, expected a property name"
9:  cbz x22, 91f
    SKIP_OFF
    mov x19, #V_NULL
    mov x20, #0
    mov x21, #0
91: LOAD3
    EPI

// ===========================================================================
//  Primary expressions
// ===========================================================================
Lx_primary:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    TLDG x9, T_val_error
    cbnz x9, Lp_null
    bl Lx_ws
    PEEK w9, 0
    cmp w9, #36                     // $
    b.eq Lp_var
    sub w10, w9, #48
    cmp w10, #9
    b.ls Lp_num
    cmp w9, #46                     // .5
    b.ne 1f
    PEEK w10, 1
    sub w10, w10, #48
    cmp w10, #9
    b.ls Lp_num
    PEEK w9, 0
1:  cmp w9, #39                     // '
    b.eq Lp_sq
    cmp w9, #34                     // "
    b.eq Lp_dq
    cmp w9, #91                     // [
    b.eq Lp_arr
    cmp w9, #40                     // (
    b.eq Lp_paren
    cmp w9, #43                     // ++$v
    b.eq Lp_inc
    cmp w9, #45                     // --$v
    b.eq Lp_inc
    cmp w9, #92                     // \Name
    b.eq Lp_name
    mov w0, w9
    bl Lx_isid0
    cbnz x0, Lp_name
    ERR "syntax error, unexpected token"
Lp_null:
    NULL3
    b Lp_ret
Lp_var:
    bl Lx_var
    b Lp_ret
Lp_num:
    bl Lx_num
    b Lp_ret
Lp_sq:
    bl Lx_sq
    b Lp_ret
Lp_dq:
    bl Lx_dq
    b Lp_ret
Lp_arr:
    mov w0, #93
    bl Lx_arrlit
    b Lp_ret
Lp_paren:
    add x27, x27, #1
    bl Lx_or
    stp x0, x1, [sp, #-16]!
    str x2, [sp, #-16]!
    mov w0, #41
    bl Lx_expect
    ldr x2, [sp], #16
    ldp x0, x1, [sp], #16
    b Lp_ret
Lp_inc:
    PEEK w10, 1
    cmp w10, w9
    b.ne 1f
    bl Lx_preinc
    b Lp_ret
1:  ERR "syntax error, unexpected token"
    b Lp_null
Lp_name:
    bl Lx_namex
Lp_ret:
    ldp x29, x30, [sp], #16
    ret

// $var — a read, or an assignment when an assignment operator follows the
// lvalue ($var then any [expr] [] ->name).
Lx_var:
    PRO
    mov x22, x27                    // lvalue start ('$')
    add x27, x27, #1
    bl Lx_name
    cbz x1, Lv_syntax
    mov x19, x0
    mov x20, x1
    bl Lx_probe
    cbnz x0, Lv_assign
    IF_SKIP Lv_null
    mov x0, x19
    mov x1, x20
    bl Lx_readvar
    EPI
Lv_syntax:
    ERR "syntax error, expected a variable name"
Lv_null:
    NULL3
    EPI
Lv_assign:
    mov x23, x0                     // operator
    mov x24, x1                     // lvalue end
    cmp x23, #10
    b.hs Lv_postinc
    IF_SKIP Lv_skip
    cmp x23, #9
    b.eq Lv_coal
    bl Lx_tern
    SAVE3
    cmp x23, #1
    b.eq Lv_store
    mov x0, x22                     // compound: current value op rhs
    mov x1, x24
    bl Lx_eval_span
    mov x3, x19
    mov x4, x20
    mov x5, x21
    cmp x23, #2
    b.ne 1f
    bl _val_add
    b 7f
1:  cmp x23, #3
    b.ne 2f
    bl _val_sub
    b 7f
2:  cmp x23, #4
    b.ne 3f
    bl _val_mul
    b 7f
3:  cmp x23, #5
    b.ne 4f
    bl _val_div
    b 7f
4:  cmp x23, #6
    b.ne 5f
    bl _val_concat
    b 7f
5:  cmp x23, #7
    b.ne 6f
    bl _val_mod
    b 7f
6:  bl _val_pow
7:  SAVE3
Lv_store:
    TLDG x9, T_val_error
    cbnz x9, Lv_null
    mov x0, x22
    mov x1, x24
    mov x2, x19
    mov x3, x20
    mov x4, x21
    bl Lx_store_lv
    cmp x19, #V_UNDEF
    b.ne 8f
    b Lv_null
8:  LOAD3
    EPI
Lv_coal:
    mov x0, x22
    mov x1, x24
    bl Lx_eval_span
    cmp x0, #V_NULL
    b.le 1f
    SAVE3
    SKIP_ON
    bl Lx_tern
    SKIP_OFF
    LOAD3
    EPI
1:  bl Lx_tern
    SAVE3
    b Lv_store
Lv_skip:
    bl Lx_tern
    b Lv_null
Lv_postinc:                         // $lv++ / $lv-- : store new, yield old
    IF_SKIP Lv_null
    mov x0, x22
    mov x1, x24
    bl Lx_eval_span
    SAVE3
    mov x3, x23
    bl Lx_incdec
    TLDG x9, T_val_error
    cbnz x9, Lv_null
    mov x2, x0
    mov x3, x1
    mov x4, x2
    mov x0, x22
    mov x1, x24
    bl Lx_store_lv
    LOAD3
    EPI

// (t,a,b) Lx_preinc() — at "++" or "--" followed by an lvalue: store the
// new value and yield it.
Lx_preinc:
    PRO
    PEEK w9, 0
    mov x23, #10
    cmp w9, #43
    b.eq 1f
    mov x23, #11
1:  add x27, x27, #2
    bl Lx_ws
    PEEK w9, 0
    cmp w9, #36
    b.ne 8f
    mov x22, x27                    // lvalue start
    add x27, x27, #1
    bl Lx_name
    cbz x1, 8f
    bl Lx_probe
    cbnz x0, 8f                     // ++$v = … / ++$v++
    mov x24, x1
    mov x27, x24                    // past the lvalue chain
    IF_SKIP 9f
    mov x0, x22
    mov x1, x24
    bl Lx_eval_span
    mov x3, x23
    bl Lx_incdec
    TLDG x9, T_val_error
    cbnz x9, 9f
    SAVE3
    mov x2, x0
    mov x3, x1
    mov x4, x2
    mov x0, x22
    mov x1, x24
    bl Lx_store_lv
    LOAD3
    EPI
8:  ERR "syntax error, ++/-- needs a variable"
9:  NULL3
    EPI

// (t,a,b) Lx_incdec(t,a,b, op) — the value after ++ (op 10) or -- (op 11)
Lx_incdec:
    PRO
    mov x23, x3
    cmp x0, #V_NULL
    b.gt 2f
    cmp x23, #10                    // null++ = 1, null-- = null
    b.ne 1f
    mov x0, #V_INT
    mov x1, #1
    mov x2, #0
    EPI
1:  NULL3
    EPI
2:  cmp x0, #V_BOOL                 // bools: no effect
    b.ne 3f
    EPI
3:  cmp x0, #V_INT
    b.eq 5f
    cmp x0, #V_FLOAT
    b.eq 5f
    cmp x0, #V_STR
    b.ne 7f
    SAVE3
    mov x0, x1
    mov x1, x2
    bl _val_is_numeric
    cbz x0, 6f
    LOAD3
5:  mov x3, #V_INT
    mov x4, #1
    mov x5, #0
    cmp x23, #10
    b.ne 51f
    bl _val_add
    EPI
51: bl _val_sub
    EPI
6:  ERR "Unsupported: string increment/decrement"
    b 8f
7:  ERR "Unsupported operand type for ++/--"
8:  NULL3
    EPI

// (op, lv_end) Lx_probe() — after "$name": scan an lvalue chain (skip mode)
// and an assignment operator. op: 0 none (cursor restored), 1 =, 2 +=, 3 -=,
// 4 *=, 5 /=, 6 .=, 7 %=, 8 **=, 9 ??=, 10 ++, 11 -- (operator consumed).
// With op 0, lv_end is still the end of the chain read.
Lx_probe:
    PRO
    mov x19, x27
    mov x21, x27                    // lvalue end (until the chain is read)
    TLDG x20, T_expr_skip
    SKIP_ON
1:  bl Lx_ws
    PEEK w9, 0
    cmp w9, #91                     // [
    b.ne 3f
    add x27, x27, #1
    bl Lx_ws
    PEEK w9, 0
    cmp w9, #93
    b.eq 2f
    bl Lx_or
    bl Lx_ws
    PEEK w9, 0
    cmp w9, #93
    b.ne 8f
2:  add x27, x27, #1
    b 1b
3:  cmp w9, #45                     // ->name (not a method call)
    b.ne 4f
    PEEK w10, 1
    cmp w10, #62
    b.ne 4f
    add x27, x27, #2
    bl Lx_ws
    bl Lx_name
    cbz x1, 8f
    bl Lx_ws
    PEEK w9, 0
    cmp w9, #40
    b.eq 8f
    b 1b
4:  mov x21, x27                    // lvalue end
    PEEK w9, 0
    PEEK w10, 1
    PEEK w11, 2
    mov x22, #1
    mov x23, #1
    cmp w9, #61                     // '=' but not '==' / '=>'
    b.ne 41f
    cmp w10, #61
    b.eq 8f
    cmp w10, #62
    b.eq 8f
    b 7f
41: mov x23, #2
    cmp w10, #61
    b.ne 45f
    mov x22, #2
    cmp w9, #43                     // +=
    b.eq 7f
    mov x22, #3
    cmp w9, #45                     // -=
    b.eq 7f
    mov x22, #4
    cmp w9, #42                     // *=
    b.eq 7f
    mov x22, #5
    cmp w9, #47                     // /=
    b.eq 7f
    mov x22, #6
    cmp w9, #46                     // .=
    b.eq 7f
    mov x22, #7
    cmp w9, #37                     // %=
    b.eq 7f
    b 8f
45: cmp w9, w10                     // ++ / -- (postfix)
    b.ne 47f
    mov x23, #2
    mov x22, #10
    cmp w9, #43
    b.eq 7f
    mov x22, #11
    cmp w9, #45
    b.eq 7f
47: cmp w11, #61
    b.ne 8f
    mov x23, #3
    mov x22, #8
    cmp w9, #42                     // **=
    b.ne 46f
    cmp w10, #42
    b.eq 7f
46: mov x22, #9
    cmp w9, #63                     // ??=
    b.ne 8f
    cmp w10, #63
    b.eq 7f
    b 8f
7:  add x27, x27, x23
    mov x0, x22
    mov x1, x21
    b 9f
8:  mov x27, x19
    mov x0, #0
    mov x1, x21
9:  TLA x9, T_expr_skip
    str x20, [x9]
    EPI

// (t,a,b) Lx_eval_span(start, end) — evaluate a source range (cursor kept)
Lx_eval_span:
    ENTER
    mov x27, x0
    mov x28, x1
    bl Lx_or
    cmp x0, #V_UNDEF
    b.ne 1f
    NULL3
1:  LEAVE

// void Lx_store_lv(start, end, t, a, b) — store through the lvalue written
// in [start, end): $v, then any [expr] [] ->name (cursor kept).
Lx_store_lv:
    ENTER
    mov x27, x0
    mov x28, x1
    mov x19, x2
    mov x20, x3
    mov x21, x4
    bl Lx_ws
    PEEK w9, 0
    cmp w9, #36
    b.ne Ls_syntax
    add x27, x27, #1
    bl Lx_name
    cbz x1, Ls_syntax
    mov x22, x0
    mov x23, x1
    bl _var_find
    mov x24, x0                     // visible binding (maybe a parent frame's)
    mov x0, x22
    mov x1, x23
    bl _var_slot
    mov x25, x0                     // binding in the current frame
    cbz x25, Ls_full
    bl Lx_ws
    cmp x27, x28
    b.hs Ls_final
    // writing into a parent's variable: start from a copy of its value
    cbz x24, Ls_loop
    cmp x24, x25
    b.eq Ls_loop
    mov x0, x25
    ldr x1, [x24]
    ldr x2, [x24, #8]
    ldr x3, [x24, #16]
    bl Lx_put
Ls_loop:
    bl Lx_ws
    cmp x27, x28
    b.hs Ls_final
    TLDG x9, T_val_error
    cbnz x9, Ls_out
    PEEK w9, 0
    cmp w9, #91                     // [
    b.eq Ls_index
    cmp w9, #45                     // ->
    b.ne Ls_syntax
    PEEK w10, 1
    cmp w10, #62
    b.ne Ls_syntax
    add x27, x27, #2
    bl Lx_ws
    bl Lx_name
    cbz x1, Ls_syntax
    mov x22, x0
    mov x23, x1
    ldr x9, [x25]
    cmp x9, #V_ARRAY
    b.ne Ls_propbad
    ldr x0, [x25, #8]
    ldr x10, [x0, #ARR_FLAGS]
    tbz x10, #0, Ls_propbad         // objects are handles: no copy-on-write
    mov x1, #V_STR
    mov x2, x22
    mov x3, x23
    bl _arr_slot
    mov x25, x0
    b Ls_loop
Ls_index:
    add x27, x27, #1
    bl Lx_ws
    PEEK w9, 0
    cmp w9, #93
    b.ne 2f
    add x27, x27, #1                // []
    mov x0, x25
    bl Lx_vivify
    cbz x0, Ls_out
    bl _arr_push
    mov x25, x0
    b Ls_loop
2:  bl Lx_or
    mov x22, x0
    mov x23, x1
    mov x24, x2
    cmp x22, #V_NULL
    b.ge 3f
    mov x22, #V_NULL
3:  mov w0, #93
    bl Lx_expect
    cbz x0, Ls_out
    mov x0, x25
    bl Lx_vivify
    cbz x0, Ls_out
    mov x1, x22
    mov x2, x23
    mov x3, x24
    bl _arr_slot
    mov x25, x0
    b Ls_loop
Ls_final:
    TLDG x9, T_val_error
    cbnz x9, Ls_out
    mov x0, x25
    mov x1, x19
    mov x2, x20
    mov x3, x21
    bl Lx_put
Ls_out:
    LEAVE
Ls_syntax:
    ERR "syntax error in assignment target"
    b Ls_out
Ls_full:
    ERR "too many view variables"
    b Ls_out
Ls_propbad:
    ERR "Attempt to assign property on non-object"
    b Ls_out

// ARR* Lx_vivify(slot) — the array in a slot, ready to be written: cloned
// if shared (copy-on-write), created if the slot is null/false. 0 = error.
Lx_vivify:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    ldr x9, [x19]
    cmp x9, #V_ARRAY
    b.ne 2f
    ldr x10, [x19, #8]
    ldr x11, [x10, #ARR_FLAGS]
    tbnz x11, #0, 6f
    mov x0, x19
    bl _arr_cow
    b 9f
2:  cmp x9, #V_NULL
    b.le 3f
    cmp x9, #V_BOOL
    b.ne 7f
    ldr x10, [x19, #8]
    cbnz x10, 7f
3:  mov x0, #4
    bl _arr_new
    cbz x0, 9f
    mov x9, #V_ARRAY
    stp x9, x0, [x19]
    str xzr, [x19, #16]
    str x19, [x0, #ARR_OWNER]
    b 9f
6:  ERR "Cannot use object of type stdClass as array"
    mov x0, #0
    b 9f
7:  ERR "Cannot use a scalar value as an array"
    mov x0, #0
9:  ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// number literal: decimal, 0x hex, 0b binary, 0o / leading-0 octal, '_'
// separators; floats 1.5 .5 1. 1e3 1_000.5 1E-3; an integer literal past
// int64 is a float (decimal: strtod; others: accumulated as a double)
Lx_num:
    PRO
    mov x21, x27                    // start
    mov x19, #0
    mov x20, #10
    mov x22, #0                     // int64 overflow
    mov x23, #0                     // the value as a double (bits)
    mov x24, #0                     // leading-0 octal (may still be a float)
    mov x25, #0                     // ... with an 8 or 9 in it
    PEEK w9, 0
    cmp w9, #48
    b.ne 2f
    PEEK w10, 1
    orr w11, w10, #0x20
    cmp w11, #120                   // x
    b.ne 11f
    mov x20, #16
    add x27, x27, #2
    b 2f
11: cmp w11, #98                    // b
    b.ne 12f
    mov x20, #2
    add x27, x27, #2
    b 2f
12: cmp w11, #111                   // o
    b.ne 13f
    mov x20, #8
    add x27, x27, #2
    b 2f
13: sub w12, w10, #48
    cmp w12, #9
    b.hi 2f
    mov x20, #8
    mov x24, #1
2:  PEEK w9, 0
    cmp w9, #95                     // _
    b.ne 3f
    add x27, x27, #1
    b 2b
3:  sub w10, w9, #48
    cmp w10, #9
    b.ls 4f
    orr w10, w9, #0x20
    sub w10, w10, #87               // a → 10
    cmp w10, #10
    b.lo 5f
    cmp w10, #35
    b.hi 5f
4:  cmp x10, x20
    b.lo 41f
    cbz x24, 5f                     // 08 / 09: only valid before . or e
    cmp w10, #10
    b.hs 5f
    mov x25, #1
    add x27, x27, #1
    b 2b
41: umulh x11, x19, x20             // value * base + digit, unsigned
    mul x12, x19, x20
    adds x12, x12, x10
    cinc x11, x11, cs
    cmp x11, #0
    ccmp x12, #0, #8, eq
    b.ge 42f                        // still below 2^63
    mov x22, #1
42: mov x19, x12
    ucvtf d1, x20                   // double = double * base + digit
    fmov d0, x23
    fmul d0, d0, d1
    ucvtf d1, x10
    fadd d0, d0, d1
    fmov x23, d0
    add x27, x27, #1
    b 2b
5:  cmp x20, #10                    // . or e: a float (decimal / leading 0)
    b.eq 51f
    cbz x24, 7f
51: PEEK w9, 0
    cmp w9, #46                     // .
    b.ne 54f
    PEEK w10, 1
    sub w11, w10, #48
    cmp w11, #9
    b.ls 52f
    cmp w10, #46                    // "1." — unless a name, string or
    b.eq 7f                         // variable follows (concatenation)
    cmp w10, #36
    b.eq 7f
    cmp w10, #39
    b.eq 7f
    cmp w10, #34
    b.eq 7f
    cmp w10, #95
    b.eq 7f
    orr w11, w10, #0x20
    cmp w11, #101                   // "1.e3" is a float
    b.ne 521f
    PEEK w12, 2
    cmp w12, #43
    b.eq 522f
    cmp w12, #45
    b.ne 523f
522: PEEK w12, 3
523: sub w12, w12, #48
    cmp w12, #9
    b.ls 52f
521: sub w11, w11, #97
    cmp w11, #25
    b.ls 7f
    cmp w10, #127
    b.hi 7f
52: add x27, x27, #1
53: PEEK w9, 0                      // fraction digits
    cmp w9, #95
    b.eq 531f
    sub w10, w9, #48
    cmp w10, #9
    b.hi 54f
531: add x27, x27, #1
    b 53b
54: orr w9, w9, #0x20               // exponent
    cmp w9, #101
    b.ne 56f
    PEEK w10, 1
    mov x11, #1
    cmp w10, #43
    b.eq 541f
    cmp w10, #45
    b.ne 542f
541: PEEK w10, 2
    mov x11, #2
542: sub w10, w10, #48
    cmp w10, #9
    b.hi 56f
    add x27, x27, x11
55: PEEK w9, 0
    cmp w9, #95
    b.eq 551f
    sub w10, w9, #48
    cmp w10, #9
    b.hi 56f
551: add x27, x27, #1
    b 55b
56: mov x10, x21                    // a '.' or 'e' in the token: a float
57: cmp x10, x27
    b.hs 7f
    ldrb w11, [x10], #1
    cmp w11, #46
    b.eq 60f
    orr w11, w11, #0x20
    cmp w11, #101
    b.eq 60f
    b 57b
60: sub x0, x27, x21                // strtod on the digits without '_'
    add x0, x0, #1
    bl _arena_alloc
    cbz x0, 8f
    mov x9, x0
    mov x10, x21
61: cmp x10, x27
    b.hs 62f
    ldrb w11, [x10], #1
    cmp w11, #95
    b.eq 61b
    strb w11, [x9], #1
    b 61b
62: sub x1, x9, x0
    bl _flt_strtod
    mov x1, x0
    mov x0, #V_FLOAT
    mov x2, #0
    EPI
7:  cbz x25, 71f                    // octal with a stray 8 / 9
    ERR "Invalid numeric literal"
    b 8f
71: cbz x22, 8f
    cmp x20, #10
    b.eq 60b
    mov x0, #V_FLOAT                // past int64 in hex / octal / binary
    mov x1, x23
    mov x2, #0
    EPI
8:  mov x0, #V_INT
    mov x1, x19
    mov x2, #0
    EPI

// '…' — escapes \' and \\ only
Lx_sq:
    PRO
    add x27, x27, #1
    mov x19, x27
    mov x21, #0
1:  cmp x27, x28
    b.hs 8f
    ldrb w9, [x27]
    cmp w9, #39
    b.eq 3f
    cmp w9, #92
    b.ne 2f
    PEEK w10, 1
    cmp w10, #39
    b.eq 15f
    cmp w10, #92
    b.ne 2f
15: mov x21, #1
    add x27, x27, #2
    b 1b
2:  add x27, x27, #1
    b 1b
3:  sub x20, x27, x19
    add x27, x27, #1
    IF_SKIP 9f
    cbnz x21, 4f
    mov x0, #V_STR
    mov x1, x19
    mov x2, x20
    EPI
4:  mov x0, x20
    bl _arena_alloc
    cbz x0, 7f
    mov x22, x0
    mov x23, x0
    mov x24, x19
    add x25, x19, x20
5:  cmp x24, x25
    b.hs 6f
    ldrb w9, [x24], #1
    cmp w9, #92
    b.ne 55f
    cmp x24, x25
    b.hs 55f
    ldrb w10, [x24]
    cmp w10, #39
    b.eq 54f
    cmp w10, #92
    b.ne 55f
54: mov w9, w10
    add x24, x24, #1
55: strb w9, [x23], #1
    b 5b
6:  mov x0, #V_STR
    mov x1, x22
    sub x2, x23, x22
    EPI
7:  ERR "out of memory"
    b 9f
8:  ERR "syntax error, unterminated string"
9:  NULL3
    EPI

// "…" — escapes and interpolation. While building, the cursor walks the
// string contents (x28 = closing quote) so {$expr} can use the parser.
//   x19 segment start, x20 write ptr, x21/x22 result so far, x23 resume, x24 end
.macro DQ_APPEND                    // append (x0 ptr, x1 len) to x21/x22
    cbz x1, Lda1_\@
    cbnz x22, Lda0_\@
    mov x21, x0
    mov x22, x1
    b Lda1_\@
Lda0_\@:
    mov x4, x0
    mov x5, x1
    mov x3, #V_STR
    mov x0, #V_STR
    mov x1, x21
    mov x2, x22
    bl _val_concat
    mov x21, x1
    mov x22, x2
Lda1_\@:
.endm

.macro DQ_FLUSH
    mov x0, x19
    sub x1, x20, x19
    mov x19, x20
    DQ_APPEND
.endm

Lx_dq:
    PRO
    add x27, x27, #1
    mov x19, x27
    mov x21, #0                     // saw \ or $ ?
1:  cmp x27, x28
    b.hs Ldq_unterm
    ldrb w9, [x27]
    cmp w9, #34
    b.eq 3f
    cmp w9, #92
    b.ne 2f
    mov x21, #1
    add x27, x27, #2
    b 1b
2:  cmp w9, #36
    b.ne 21f
    mov x21, #1
21: add x27, x27, #1
    b 1b
3:  mov x20, x27                    // closing quote
    add x27, x27, #1
    IF_SKIP Ldq_null
    cbnz x21, 4f
    mov x0, #V_STR
    mov x1, x19
    sub x2, x20, x19
    EPI
4:  mov x23, x27
    mov x24, x28
    mov x27, x19
    mov x28, x20
    sub x0, x20, x19
    add x0, x0, #1
    bl _arena_alloc
    cbz x0, Ldq_oom
    mov x19, x0
    mov x20, x0
    mov x21, x0
    mov x22, #0
Ldq_loop:
    cmp x27, x28
    b.hs Ldq_done
    ldrb w9, [x27]
    cmp w9, #92
    b.eq Ldq_esc
    cmp w9, #36
    b.eq Ldq_dollar
    cmp w9, #123                    // {$
    b.eq Ldq_brace
Ldq_lit:
    strb w9, [x20], #1
    add x27, x27, #1
    b Ldq_loop
Ldq_brace:
    PEEK w10, 1
    cmp w10, #36
    b.ne Ldq_lit
    DQ_FLUSH
    add x27, x27, #1
    bl Lx_or
    bl _val_to_str
    mov x25, x0
    mov x26, x1
    mov w0, #125                    // }
    bl Lx_expect
    mov x0, x25
    mov x1, x26
    DQ_APPEND
    b Ldq_loop
Ldq_dollar:
    PEEK w0, 1
    bl Lx_isid0
    mov w9, #36
    cbz x0, Ldq_lit
    DQ_FLUSH
    bl Lx_dq_var
    bl _val_to_str
    DQ_APPEND
    b Ldq_loop
Ldq_esc:
    PEEK w10, 1
    mov w11, #10
    cmp w10, #110                   // n
    b.eq 2f
    mov w11, #9
    cmp w10, #116                   // t
    b.eq 2f
    mov w11, #13
    cmp w10, #114                   // r
    b.eq 2f
    mov w11, #11
    cmp w10, #118                   // v
    b.eq 2f
    mov w11, #27
    cmp w10, #101                   // e
    b.eq 2f
    mov w11, #12
    cmp w10, #102                   // f
    b.eq 2f
    mov w11, #92
    cmp w10, #92
    b.eq 2f
    mov w11, #36
    cmp w10, #36
    b.eq 2f
    mov w11, #34
    cmp w10, #34
    b.eq 2f
    cmp w10, #120                   // \xHH
    b.eq 4f
    cmp w10, #117                   // \u{hex}
    b.eq 5f
    sub w12, w10, #48               // \ooo
    cmp w12, #7
    b.ls 3f
1:  mov w9, #92                     // unknown: keep the backslash
    b Ldq_lit
2:  strb w11, [x20], #1
    add x27, x27, #2
    b Ldq_loop
3:  add x27, x27, #1
    mov w11, #0
    mov x13, #0
31: cmp x13, #3
    b.hs 32f
    PEEK w10, 0
    sub w12, w10, #48
    cmp w12, #7
    b.hi 32f
    add w11, w12, w11, lsl #3
    add x27, x27, #1
    add x13, x13, #1
    b 31b
32: strb w11, [x20], #1
    b Ldq_loop
4:  PEEK w10, 2
    bl Ldq_hexval
    cmp w12, #15
    b.hi 1b
    add x27, x27, #2
    mov w11, #0
    mov x13, #0
41: cmp x13, #2
    b.hs 42f
    PEEK w10, 0
    bl Ldq_hexval
    cmp w12, #15
    b.hi 42f
    add w11, w12, w11, lsl #4
    add x27, x27, #1
    add x13, x13, #1
    b 41b
42: strb w11, [x20], #1
    b Ldq_loop
5:  PEEK w10, 2
    cmp w10, #123
    b.ne 1b
    mov x14, x27                    // to rewind on a malformed escape
    add x27, x27, #3
    mov w11, #0
    mov x13, #0
51: PEEK w10, 0
    cmp w10, #125
    b.eq 52f
    bl Ldq_hexval
    cmp w12, #15
    b.hi 59f
    add w11, w12, w11, lsl #4
    add x27, x27, #1
    add x13, x13, #1
    cmp x13, #6
    b.hi 59f
    b 51b
52: cbz x13, 59f
    add x27, x27, #1                // }
    mov w12, #0x110000
    cmp w11, w12
    b.hs 59f
    cmp w11, #0x80                  // UTF-8 encode
    b.hs 53f
    strb w11, [x20], #1
    b Ldq_loop
53: cmp w11, #0x800
    b.hs 54f
    lsr w12, w11, #6
    orr w12, w12, #0xc0
    strb w12, [x20], #1
    b 57f
54: cmp w11, #0x10000
    b.hs 55f
    lsr w12, w11, #12
    orr w12, w12, #0xe0
    strb w12, [x20], #1
    b 56f
55: lsr w12, w11, #18
    orr w12, w12, #0xf0
    strb w12, [x20], #1
    lsr w12, w11, #12
    and w12, w12, #0x3f
    orr w12, w12, #0x80
    strb w12, [x20], #1
56: lsr w12, w11, #6
    and w12, w12, #0x3f
    orr w12, w12, #0x80
    strb w12, [x20], #1
57: and w12, w11, #0x3f
    orr w12, w12, #0x80
    strb w12, [x20], #1
    b Ldq_loop
59: mov x27, x14
    ERR "Invalid UTF-8 codepoint escape sequence"
    b Ldq_done
Ldq_done:
    DQ_FLUSH
    mov x27, x23
    mov x28, x24
    mov x0, #V_STR
    mov x1, x21
    mov x2, x22
    EPI
Ldq_oom:
    mov x27, x23
    mov x28, x24
    ERR "out of memory"
    b Ldq_null
Ldq_unterm:
    ERR "syntax error, unterminated string"
Ldq_null:
    NULL3
    EPI

// w12 = hex value of w10, or > 15 (leaf, clobbers w12 only)
Ldq_hexval:
    sub w12, w10, #48
    cmp w12, #9
    b.ls 1f
    orr w12, w10, #0x20
    sub w12, w12, #87
    cmp w12, #10
    b.hs 1f
    mov w12, #99
1:  ret

// (t,a,b) Lx_dq_var() — simple interpolation at '$': $name, $name[key],
// $name->prop. key: digits, -digits, bare word, or $var.
Lx_dq_var:
    PRO
    add x27, x27, #1
    bl Lx_name
    bl Lx_readvar
    SAVE3
    PEEK w9, 0
    cmp w9, #91
    b.eq 2f
    cmp w9, #45
    b.ne 9f
    PEEK w9, 1
    cmp w9, #62
    b.ne 9f
    PEEK w0, 2
    bl Lx_isid0
    cbz x0, 9f
    add x27, x27, #2
    bl Lx_name
    mov x3, x0
    mov x4, x1
    LOAD3
    bl _val_prop
    SAVE3
    b 9f
2:  add x27, x27, #1
    PEEK w9, 0
    cmp w9, #36
    b.ne 3f
    add x27, x27, #1
    bl Lx_name
    bl Lx_readvar
    b 6f
3:  mov x22, #0                     // negative?
    cmp w9, #45
    b.ne 31f
    mov x22, #1
    add x27, x27, #1
    PEEK w9, 0
31: sub w10, w9, #48
    cmp w10, #9
    b.hi 5f
    mov x23, #0
    mov x24, #10
4:  PEEK w9, 0
    sub w10, w9, #48
    cmp w10, #9
    b.hi 41f
    madd x23, x23, x24, x10
    add x27, x27, #1
    b 4b
41: cbz x22, 42f
    neg x23, x23
42: mov x0, #V_INT
    mov x1, x23
    mov x2, #0
    b 6f
5:  bl Lx_name
    cbz x1, 8f
    mov x2, x1
    mov x1, x0
    mov x0, #V_STR
6:  mov x22, x0
    mov x23, x1
    mov x24, x2
    PEEK w9, 0
    cmp w9, #93
    b.ne 8f
    add x27, x27, #1
    mov x3, x22
    mov x4, x23
    mov x5, x24
    LOAD3
    bl _val_index
    SAVE3
    b 9f
8:  ERR "syntax error in string interpolation"
9:  LOAD3
    EPI

// [ … ] or array( … ): cursor at the opening bracket; w0 = closing char
Lx_arrlit:
    PRO
    mov w19, w0
    add x27, x27, #1
    mov x20, #0
    IF_SKIP 1f
    mov x0, #4
    bl _arr_new
    mov x20, x0
1:  bl Lx_ws
    PEEK w9, 0
    cmp w9, w19
    b.eq 8f
    bl Lx_or
    mov x21, x0
    mov x22, x1
    mov x23, x2
    bl Lx_ws
    PEEK w9, 0
    cmp w9, #61                     // =>
    b.ne 4f
    PEEK w9, 1
    cmp w9, #62
    b.ne 4f
    add x27, x27, #2
    bl Lx_or
    mov x24, x0
    mov x25, x1
    mov x26, x2
    cbz x20, 5f
    cmp x21, #V_NULL
    b.ge 3f
    mov x21, #V_NULL
3:  mov x0, x20
    mov x1, x21
    mov x2, x22
    mov x3, x23
    bl _arr_slot
    mov x1, x24
    mov x2, x25
    mov x3, x26
    bl Lx_put
    b 5f
4:  cbz x20, 5f
    mov x0, x20
    bl _arr_push
    mov x1, x21
    mov x2, x22
    mov x3, x23
    bl Lx_put
5:  bl Lx_ws
    PEEK w9, 0
    cmp w9, #44                     // ,
    b.ne 6f
    add x27, x27, #1
    b 1b
6:  cmp w9, w19
    b.eq 8f
    ERR "syntax error in array literal"
    b 9f
8:  add x27, x27, #1
9:  cbz x20, 91f
    mov x0, #V_ARRAY
    mov x1, x20
    mov x2, #0
    EPI
91: NULL3
    EPI

// names: true/false/null, constants, isset/empty/array(…), function calls,
// Class::method(…) (namespace prefixes are dropped: \Illuminate\Support\Str → Str)
Lx_namex:
    PRO
    bl Lx_qname
    add x9, x0, x1
    mov x19, x0
1:  cmp x0, x9                      // strip up to the last '\'
    b.hs 2f
    ldrb w10, [x0], #1
    cmp w10, #92
    b.ne 1b
    mov x19, x0
    b 1b
2:  sub x20, x9, x19
    cbz x20, Ln_syntax
    PEEK w9, 0
    cmp w9, #58                     // Class::method
    b.ne 3f
    PEEK w9, 1
    cmp w9, #58
    b.ne 3f
    add x27, x27, #2
    bl Lx_name
    cbz x1, Ln_syntax
    add x9, x0, x1
    sub x20, x9, x19
    bl Lx_ws
    PEEK w9, 0
    cmp w9, #40
    b.eq Ln_call
    ERR "class constants are not supported"
    b Ln_null
3:  bl Lx_ws
    PEEK w9, 0
    cmp w9, #40
    b.eq Ln_callish
    mov x0, x19
    mov x1, x20
    LSTR x2, "true"
    bl Lx_ieq
    cbz x0, 4f
    mov x1, #1
    b Ln_bool
4:  mov x0, x19
    mov x1, x20
    LSTR x2, "false"
    bl Lx_ieq
    cbz x0, 5f
    mov x1, #0
    b Ln_bool
5:  mov x0, x19
    mov x1, x20
    LSTR x2, "null"
    bl Lx_ieq
    cbnz x0, Ln_null
    mov x0, x19
    mov x1, x20
    LSTR x2, "php_eol"
    bl Lx_ieq
    cbz x0, 6f
    mov x0, #V_STR
    LA x1, l_x_eol
    mov x2, #1
    EPI
6:  mov x0, x19
    mov x1, x20
    LSTR x2, "php_int_max"
    bl Lx_ieq
    cbz x0, 7f
    mov x1, #-1
    lsr x1, x1, #1
    b Ln_int
7:  mov x21, #0
    mov x0, x19
    mov x1, x20
    LSTR x2, "str_pad_left"
    bl Lx_ieq
    cbnz x0, 71f
    mov x21, #1
    mov x0, x19
    mov x1, x20
    LSTR x2, "str_pad_right"
    bl Lx_ieq
    cbnz x0, 71f
    mov x21, #2
    mov x0, x19
    mov x1, x20
    LSTR x2, "str_pad_both"
    bl Lx_ieq
    cbnz x0, 71f
    LA x21, l_x_consts
72: ldr x2, [x21]
    cbz x2, 73f
    mov x0, x19
    mov x1, x20
    bl Lx_ieq
    cbnz x0, 74f
    add x21, x21, #24
    b 72b
74: ldp x0, x1, [x21, #8]
    mov x2, #0
    EPI
73: ERR "Undefined constant"
    b Ln_null
71: mov x1, x21
Ln_int:
    mov x0, #V_INT
    mov x2, #0
    EPI
Ln_bool:
    mov x0, #V_BOOL
    mov x2, #0
    EPI
Ln_callish:
    mov x0, x19
    mov x1, x20
    LSTR x2, "isset"
    bl Lx_ieq
    cbz x0, 1f
    bl Lx_isset
    EPI
1:  mov x0, x19
    mov x1, x20
    LSTR x2, "empty"
    bl Lx_ieq
    cbz x0, 2f
    bl Lx_empty
    EPI
2:  mov x0, x19
    mov x1, x20
    LSTR x2, "array"
    bl Lx_ieq
    cbz x0, Ln_call
    mov w0, #41
    bl Lx_arrlit
    EPI
Ln_call:
    mov x0, x19
    mov x1, x20
    bl Lx_fcall
    EPI
Ln_syntax:
    ERR "syntax error, unexpected token"
Ln_null:
    NULL3
    EPI

// isset(a, b, …) — true when every argument is set and not null
Lx_isset:
    PRO
    add x27, x27, #1
    mov x19, #1
1:  bl Lx_or
    cmp x0, #V_NULL
    b.gt 2f
    mov x19, #0
2:  bl Lx_ws
    PEEK w9, 0
    cmp w9, #44
    b.ne 3f
    add x27, x27, #1
    bl Lx_ws
    PEEK w9, 0
    cmp w9, #41
    b.eq 8f
    b 1b
3:  cmp w9, #41
    b.eq 8f
    ERR "syntax error in isset()"
    b 9f
8:  add x27, x27, #1
9:  IF_SKIP 91f
    mov x0, #V_BOOL
    mov x1, x19
    mov x2, #0
    EPI
91: NULL3
    EPI

// empty(x)
Lx_empty:
    PRO
    add x27, x27, #1
    bl Lx_or
    SAVE3
    mov w0, #41
    bl Lx_expect
    IF_SKIP 9f
    LOAD3
    bl _val_truthy
    cmp x0, #0
    cset x1, eq
    mov x0, #V_BOOL
    mov x2, #0
    EPI
9:  NULL3
    EPI

// argc Lx_args(argv) — parse "( a, b, … )" into consecutive slots
Lx_args:
    PRO
    mov x19, x0
    mov x20, #0
    add x27, x27, #1
    bl Lx_ws
    PEEK w9, 0
    cmp w9, #41
    b.eq 8f
1:  bl Lx_or
    IF_SKIP 2f
    cmp x20, #MAX_ARGS
    b.hs 15f
    mov x3, x2
    mov x2, x1
    mov x1, x0
    mov x9, #SLOT_SIZE
    madd x0, x20, x9, x19
    bl Lx_put
    b 2f
15: ERR "too many arguments"
2:  add x20, x20, #1
    bl Lx_ws
    PEEK w9, 0
    cmp w9, #44
    b.ne 3f
    add x27, x27, #1
    bl Lx_ws
    PEEK w9, 0
    cmp w9, #41
    b.eq 8f
    b 1b
3:  cmp w9, #41
    b.eq 8f
    ERR "syntax error in argument list"
    b 9f
8:  add x27, x27, #1
9:  mov x0, x20
    cmp x0, #MAX_ARGS
    b.ls 91f
    mov x0, #MAX_ARGS
91: EPI

// (t,a,b) Lx_fcall(name_ptr, name_len) — cursor at '('
Lx_fcall:
    PRO
    sub sp, sp, #(MAX_ARGS * SLOT_SIZE)
    mov x19, x0
    mov x20, x1
    mov x0, sp
    bl Lx_args
    mov x21, x0
    IF_SKIP 9f
    TLDG x9, T_val_error
    cbnz x9, 9f
    mov x0, x19
    mov x1, x20
    mov x2, sp
    mov x3, x21
    bl _call_function
    b 10f
9:  NULL3
10: add sp, sp, #(MAX_ARGS * SLOT_SIZE)
    EPI

// (t,a,b) Lx_mcall(t,a,b receiver, name_ptr, name_len) — cursor at '('
Lx_mcall:
    PRO
    sub sp, sp, #(MAX_ARGS * SLOT_SIZE + 32)
    mov x19, x3
    mov x20, x4
    mov x3, x2
    mov x2, x1
    mov x1, x0
    mov x0, sp
    bl Lx_put                       // receiver slot at [sp]
    add x0, sp, #32
    bl Lx_args
    mov x21, x0
    IF_SKIP 9f
    TLDG x9, T_val_error
    cbnz x9, 9f
    mov x0, sp
    mov x1, x19
    mov x2, x20
    add x3, sp, #32
    mov x4, x21
    bl _call_method
    b 10f
9:  NULL3
10: add sp, sp, #(MAX_ARGS * SLOT_SIZE + 32)
    EPI

// (array) cast
Lx_to_array:
    PRO
    cmp x0, #V_ARRAY
    b.ne 2f
    ldr x9, [x1, #ARR_FLAGS]
    tbz x9, #0, 9f                  // already a plain array
    mov x0, x1
    bl _arr_clone
    ldr x9, [x0, #ARR_FLAGS]
    and x9, x9, #-2
    str x9, [x0, #ARR_FLAGS]
    mov x1, x0
    b 8f
2:  SAVE3
    mov x0, #1
    bl _arr_new
    mov x22, x0
    cmp x19, #V_NULL
    b.le 7f
    bl _arr_push
    mov x1, x19
    mov x2, x20
    mov x3, x21
    bl Lx_put
7:  mov x1, x22
8:  mov x0, #V_ARRAY
    mov x2, #0
9:  EPI

// (object) cast — a stdClass is an array with ARRF_OBJECT
Lx_to_object:
    PRO
    cmp x0, #V_ARRAY
    b.ne 2f
    ldr x9, [x1, #ARR_FLAGS]
    tbnz x9, #0, 9f                 // already an object
    mov x0, x1
    bl _arr_clone
    b 6f
2:  SAVE3
    mov x0, #1
    bl _arr_new
    mov x22, x0
    cmp x19, #V_NULL
    b.le 5f
    mov x1, #V_STR
    LA x2, l_x_scalar
    mov x3, #6
    bl _arr_slot
    mov x1, x19
    mov x2, x20
    mov x3, x21
    bl Lx_put
5:  mov x0, x22
6:  ldr x9, [x0, #ARR_FLAGS]
    orr x9, x9, #ARRF_OBJECT
    str x9, [x0, #ARR_FLAGS]
    mov x1, x0
    mov x0, #V_ARRAY
    mov x2, #0
9:  EPI

// ===========================================================================
//  Operator matchers and handlers
// ===========================================================================
Lm_or:
    LSTR x0, "or"
    b Lx_kw

Lm_andkw:
    LSTR x0, "and"
    b Lx_kw

Lm_oror:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl Lx_ws
    LSTR x0, "||"
    bl Lx_at
    cbz x0, 9f
    add x27, x27, #2
9:  ldp x29, x30, [sp], #16
    ret

Lm_andand:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl Lx_ws
    LSTR x0, "&&"
    bl Lx_at
    cbz x0, 9f
    add x27, x27, #2
9:  ldp x29, x30, [sp], #16
    ret

Lm_eq:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl Lx_ws
    OPM "===", 3, Lo_id
    OPM "!==", 3, Lo_nid
    OPM "==", 2, Lo_eq
    OPM "!=", 2, Lo_ne
    OPM "<=>", 3, Lo_cmp
    OPM "<>", 2, Lo_ne
8:  mov x0, #0
9:  ldp x29, x30, [sp], #16
    ret

Lm_rel:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl Lx_ws
    OPX "<=>"
    OPX "<>"
    OPX "<<"
    OPM "<=", 2, Lo_le
    OPM "<", 1, Lo_lt
    OPX ">>"
    OPM ">=", 2, Lo_ge
    OPM ">", 1, Lo_gt
8:  mov x0, #0
9:  ldp x29, x30, [sp], #16
    ret

Lm_cat:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl Lx_ws
    OPX ".="
    OPX ".."
    OPM ".", 1, Lo_concat
8:  mov x0, #0
9:  ldp x29, x30, [sp], #16
    ret

Lm_add:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl Lx_ws
    OPX "++"
    OPX "+="
    OPM "+", 1, Lo_add
    OPX "--"
    OPX "-="
    OPX "->"
    OPM "-", 1, Lo_sub
8:  mov x0, #0
9:  ldp x29, x30, [sp], #16
    ret

Lm_mul:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl Lx_ws
    OPX "**"
    OPX "*="
    OPM "*", 1, Lo_mul
    OPX "/="
    OPM "/", 1, Lo_div
    OPX "%="
    OPM "%", 1, Lo_mod
8:  mov x0, #0
9:  ldp x29, x30, [sp], #16
    ret

Lo_add:    b _val_add
Lo_sub:    b _val_sub
Lo_mul:    b _val_mul
Lo_div:    b _val_div
Lo_mod:    b _val_mod
Lo_concat: b _val_concat

Lo_eq:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _val_loose_eq
    b Lo_bool
Lo_ne:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _val_loose_eq
    cmp x0, #0
    cset x0, eq
    b Lo_bool
Lo_id:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _val_strict_eq
    b Lo_bool
Lo_nid:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _val_strict_eq
    cmp x0, #0
    cset x0, eq
    b Lo_bool
Lo_cmp:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _val_compare
    sxtw x1, w0
    mov x0, #V_INT
    mov x2, #0
    ldp x29, x30, [sp], #16
    ret
// leaf: (x0..x2) <-> (x3..x5)
Lo_swap:
    mov x9, x0
    mov x10, x1
    mov x11, x2
    mov x0, x3
    mov x1, x4
    mov x2, x5
    mov x3, x9
    mov x4, x10
    mov x5, x11
    ret
Lo_lt:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _val_compare
    cmp w0, #0
    cset x0, lt
    b Lo_bool
Lo_le:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _val_compare
    cmp w0, #0
    cset x0, le
    b Lo_bool
Lo_gt:                              // a > b is b < a (PHP swaps the operands)
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl Lo_swap
    bl _val_compare
    cmp w0, #0
    cset x0, lt
    b Lo_bool
Lo_ge:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl Lo_swap
    bl _val_compare
    cmp w0, #0
    cset x0, le
Lo_bool:
    cmp x0, #0
    cset x1, ne
    mov x0, #V_BOOL
    mov x2, #0
    ldp x29, x30, [sp], #16
    ret
