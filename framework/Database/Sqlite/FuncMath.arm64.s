// ============================================================================
//  SQL function library — math (AArch64): SQLite 3.45.2's
//  SQLITE_ENABLE_MATH_FUNCTIONS set (ceilingFunc, logFunc, math1Func,
//  math2Func, piFunc). Contract: framework/View/ENGINE.md, "SQL engine".
//
//  The transcendental functions are musl's, through Support/Libm (_m_*), as
//  the oracle's static-musl PHP computes them: bit-for-bit equal results.
//  ceil/floor/trunc/sqrt/fmod and the degree conversions are exact IEEE
//  operations and are done here.
//
//  A NaN result is NULL (sqlite3_result_double). Arguments go through
//  sqlite3_value_numeric_type (_sqlu_numeric): TEXT that is a well-formed
//  number counts, its value read by SQLite's long-double sqlite3AtoF;
//  anything else gives NULL.
// ============================================================================
.include "laravel.inc"
.include "sqlite.inc"

.macro MOV64 reg, val
    movz \reg, #((\val) & 0xffff)
    movk \reg, #(((\val) >> 16) & 0xffff), lsl #16
    movk \reg, #(((\val) >> 32) & 0xffff), lsl #32
    movk \reg, #(((\val) >> 48) & 0xffff), lsl #48
.endm

.equ M_PI_BITS,  0x400921fb54442d18     // 3.141592653589793
.equ D2R_BITS,   0x3f91df46a2529d39     // M_PI/180.0
.equ R2D_BITS,   0x404ca5dc1a63c1f8     // 180.0/M_PI

SECTION_TEXT

// ---------------------------------------------------------------------------
//  helpers
// ---------------------------------------------------------------------------

// (kind, value) Lnum(slot*) — kind 0: not numeric, 1: INTEGER (value =
// int64), 2: FLOAT (value = bits); sqlite3_value_numeric_type then value
Lnum:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _sqlu_numeric
    cmp x0, #V_INT
    b.eq 1f
    cmp x0, #V_FLOAT
    b.ne 8f
    mov x0, #2
    b 9f
1:  mov x0, #1
    b 9f
8:  mov x0, #0
9:  ldp x29, x30, [sp], #16
    ret

// (ok, bits) Lnum_d(slot*) — math1Func's argument: ok 0 when not numeric
Lnum_d:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl Lnum
    cbz x0, 9f
    cmp x0, #1
    b.ne 1f
    scvtf d0, x1
    fmov x1, d0
1:  mov x0, #1
9:  ldp x29, x30, [sp], #16
    ret

// (t,a,b) Lret_real(bits) — sqlite3_result_double: a NaN is NULL
Lret_real:
    mov x1, x0
    ubfx x9, x1, #52, #11
    cmp x9, #0x7ff
    b.ne 1f
    tst x1, #0x000fffffffffffff
    b.eq 1f
    mov x0, #V_NULL
    ret
1:  mov x0, #V_FLOAT
    ret

// (t,a,b) Lmath1(argv, fn) — math1Func: fn(bits) → bits
Lmath1:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x1
    bl Lnum_d
    cbz x0, 8f
    mov x0, x1
    blr x19
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    b Lret_real
8:  mov x0, #V_NULL
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// (t,a,b) Lmath2(argv, fn) — math2Func: fn(bits, bits) → bits
Lmath2:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    str x21, [sp, #32]
    mov x19, x0
    mov x20, x1
    bl Lnum_d
    cbz x0, 8f
    mov x21, x1
    add x0, x19, #24
    bl Lnum_d
    cbz x0, 8f
    mov x0, x21
    blr x20
    ldp x19, x20, [sp, #16]
    ldr x21, [sp, #32]
    ldp x29, x30, [sp], #48
    b Lret_real
8:  mov x0, #V_NULL
    ldp x19, x20, [sp, #16]
    ldr x21, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// ---------------------------------------------------------------------------
//  exact operations: bits fn(bits)
// ---------------------------------------------------------------------------
Lx_sqrt:
    fmov d0, x0
    fsqrt d0, d0
    fmov x0, d0
    ret

Lx_rad:
    fmov d0, x0
    MOV64 x9, D2R_BITS
    fmov d1, x9
    fmul d0, d0, d1
    fmov x0, d0
    ret

Lx_deg:
    fmov d0, x0
    MOV64 x9, R2D_BITS
    fmov d1, x9
    fmul d0, d0, d1
    fmov x0, d0
    ret

// bits Lx_fmod(xbits, ybits) — fmod(), exact (musl's integer algorithm)
Lx_fmod:
    lsl x9, x0, #1                  // |x| << 1
    lsl x10, x1, #1                 // |y| << 1
    and x15, x0, #0x8000000000000000    // sign of x
    ubfx x11, x0, #52, #11          // ex
    ubfx x12, x1, #52, #11          // ey
    // y == 0, x not finite, y NaN: NaN
    cbz x10, 90f
    cmp x11, #0x7ff
    b.eq 90f
    cmp x12, #0x7ff
    b.ne 1f
    tst x1, #0x000fffffffffffff
    b.ne 90f
    ret                             // y = ±inf: x
1:  cmp x9, x10
    b.hi 2f
    b.ne 91f                        // |x| < |y|: x
    mov x0, x15                     // |x| == |y|: ±0
    ret
91: ret
2:  // mantissas with the implicit bit (subnormals normalised)
    and x13, x0, #0x000fffffffffffff
    cbz x11, 3f
    orr x13, x13, #0x0010000000000000
    b 4f
3:  mov x11, #1
31: tst x13, #0x0010000000000000
    b.ne 4f
    lsl x13, x13, #1
    sub x11, x11, #1
    b 31b
4:  and x14, x1, #0x000fffffffffffff
    cbz x12, 5f
    orr x14, x14, #0x0010000000000000
    b 6f
5:  mov x12, #1
51: tst x14, #0x0010000000000000
    b.ne 6f
    lsl x14, x14, #1
    sub x12, x12, #1
    b 51b
6:  cmp x11, x12
    b.le 7f
    subs x9, x13, x14
    b.lo 61f
    cbz x9, 92f
    mov x13, x9
61: lsl x13, x13, #1
    sub x11, x11, #1
    b 6b
7:  subs x9, x13, x14
    b.lo 71f
    cbz x9, 92f
    mov x13, x9
71: tst x13, #0x0010000000000000
    b.ne 72f
    lsl x13, x13, #1
    sub x11, x11, #1
    b 71b
72: cmp x11, #0
    b.le 73f
    and x13, x13, #0x000fffffffffffff
    orr x0, x13, x11, lsl #52
    orr x0, x0, x15
    ret
73: mov x9, #1                      // subnormal result: shift right 1-ex
    sub x9, x9, x11
    lsr x13, x13, x9
    orr x0, x13, x15
    ret
90: movz x0, #0xfff8, lsl #48
    ret
92: mov x0, x15
    ret

// ---------------------------------------------------------------------------
//  ceil / ceiling / floor / trunc — ceilingFunc
// ---------------------------------------------------------------------------
FN _sqlf_ceil
    mov x9, #0
    b Lceiling
FN _sqlf_floor
    mov x9, #1
    b Lceiling
FN _sqlf_trunc
    mov x9, #2
Lceiling:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x9
    bl Lnum
    cbz x0, 8f
    cmp x0, #1
    b.ne 1f
    mov x0, #V_INT
    b 9f
1:  fmov d0, x1
    cmp x19, #1
    b.eq 2f
    b.gt 3f
    frintp d0, d0
    b 4f
2:  frintm d0, d0
    b 4f
3:  frintz d0, d0
4:  fmov x0, d0
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    b Lret_real
8:  mov x0, #V_NULL
9:  ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// ---------------------------------------------------------------------------
//  ln / log / log10 / log2 / log(B, X) — logFunc
// ---------------------------------------------------------------------------
FN _sqlf_ln
    mov x9, #0
    b Llogf
FN _sqlf_log10
    mov x9, #1
    b Llogf
FN _sqlf_log2
    mov x9, #2
Llogf:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    mov x19, x0
    mov x20, x1
    mov x21, x9
    bl Lnum_d
    cbz x0, 8f
    fmov d0, x1
    fcmp d0, #0.0
    b.ls 8f                         // x <= 0.0 (never NaN here)
    mov x22, x1
    cmp x20, #2
    b.eq 5f
    mov x0, x22
    cmp x21, #1
    b.eq 2f
    b.gt 3f
    bl _m_log
    b 7f
2:  bl _m_log10
    b 7f
3:  bl _m_log2
    b 7f
5:  mov x0, x22                     // log(B, X): log(X)/log(B)
    bl _m_log
    fmov d0, x0
    fcmp d0, #0.0
    b.ls 8f                         // b <= 0.0 (a NaN compares false)
    mov x22, x0
    add x0, x19, #24
    bl _sqlu_value_double                // argv[1] without affinity, as SQLite
    fmov d0, x0
    fcmp d0, #0.0
    b.ls 8f
    bl _m_log
    fmov d0, x0
    fmov d1, x22
    fdiv d0, d0, d1
    fmov x0, d0
7:  ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x29, x30, [sp], #48
    b Lret_real
8:  mov x0, #V_NULL
    ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// pi()
FN _sqlf_pi
    mov x0, #V_FLOAT
    MOV64 x1, M_PI_BITS
    ret

// ---------------------------------------------------------------------------
//  math1Func / math2Func entries
// ---------------------------------------------------------------------------
.macro MATH1 name, fn
FN \name
    LA x1, \fn
    b Lmath1
.endm
.macro MATH2 name, fn
FN \name
    LA x1, \fn
    b Lmath2
.endm

MATH1 _sqlf_exp,     _m_exp
MATH1 _sqlf_acos,    _m_acos
MATH1 _sqlf_asin,    _m_asin
MATH1 _sqlf_atan,    _m_atan
MATH1 _sqlf_cos,     _m_cos
MATH1 _sqlf_sin,     _m_sin
MATH1 _sqlf_tan,     _m_tan
MATH1 _sqlf_cosh,    _m_cosh
MATH1 _sqlf_sinh,    _m_sinh
MATH1 _sqlf_tanh,    _m_tanh
MATH1 _sqlf_acosh,   _m_acosh
MATH1 _sqlf_asinh,   _m_asinh
MATH1 _sqlf_atanh,   _m_atanh
MATH1 _sqlf_sqrt,    Lx_sqrt
MATH1 _sqlf_radians, Lx_rad
MATH1 _sqlf_degrees, Lx_deg
MATH2 _sqlf_pow,     _m_pow
MATH2 _sqlf_atan2,   _m_atan2
MATH2 _sqlf_mod,     Lx_fmod
