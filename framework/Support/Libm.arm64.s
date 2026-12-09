// ============================================================================
//  Libm — musl 1.2.6's double-precision math library, ported bit for bit
//  (AArch64). Contract: framework/View/ENGINE.md ("Libm").
//
//  The reference PHP is a static musl build for x86-64, so PHP's pow(), sin(),
//  ... are musl's C code compiled to SSE2 doubles without FMA. Every function
//  here is the same algorithm with the same tables (libm_data.s), the same
//  operations in the same order, each one a round-to-nearest double
//  operation: no fused multiply-add anywhere (fmadd/fmsub/fnmadd/fnmsub are
//  never used), so the results equal PHP's bit for bit.
//
//  x86-64 NaN rules are reproduced: an operation that creates a NaN (0/0,
//  inf-inf, sqrt(-1), ...) gives the x86 "default NaN" 0xfff8000000000000,
//  not AArch64's 0x7ff8000000000000 (see LM_NAN); a NaN operand propagates
//  quieted, as on both CPUs.
//
//  Interface: doubles travel as raw IEEE-754 bits in general registers,
//  x0 (, x1) -> x0, like Float.arm64.s. Only d0-d7 and d16-d31 are used
//  (d8-d15 are never touched). The functions are reentrant (no static
//  state).
// ============================================================================
.include "laravel.inc"

// reg = 64-bit immediate
.macro LMOV reg, val
    movz \reg, #((\val) & 0xffff)
    movk \reg, #(((\val) >> 16) & 0xffff), lsl #16
    movk \reg, #(((\val) >> 32) & 0xffff), lsl #32
    movk \reg, #(((\val) >> 48) & 0xffff), lsl #48
.endm

// dreg = the double with bits val (clobbers xtmp)
.macro FCON dreg, xtmp, val
    LMOV \xtmp, \val
    fmov \dreg, \xtmp
.endm

// xreg = x86-64's default NaN (the "real indefinite", sign set)
.macro LM_NAN xreg
    movz \xreg, #0xfff8, lsl #48
.endm

// d = sqrt(s) with x86 sqrtsd's NaN: sqrt of a negative number (not -0,
// not a NaN) is 0xfff8000000000000 (clobbers x16, x17)
.macro LM_SQRT d, s
    fmov x16, \s
    fsqrt \d, \s
    tbz x16, #63, Lsq\@
    lsl x17, x16, #1
    cbz x17, Lsq\@                  // -0
    lsr x17, x16, #52
    cmp x17, #0xfff
    b.ne Lsq1\@                     // negative finite
    tst x16, #0x000fffffffffffff
    b.ne Lsq\@                      // NaN: propagated by fsqrt
Lsq1\@:
    LM_NAN x17
    fmov \d, x17
Lsq\@:
.endm

// after an operation d = a op b: a NaN created from non-NaN operands
// becomes x86's default NaN (clobbers x16)
.macro LM_FIXNAN d, a, b
    fcmp \d, \d
    b.vc Lfn\@
    fcmp \a, \b
    b.vs Lfn\@
    LM_NAN x16
    fmov \d, x16
Lfn\@:
.endm

// ----------------------------------------------------------------------------
//  Shared tails
// ----------------------------------------------------------------------------
SECTION_TEXT
.p2align 2
// __math_invalid(x) for x in x0: (x-x)/(x-x) — x quieted when it is a NaN,
// else the default NaN
lm_invalid:
    fmov d0, x0
    fcmp d0, d0
    b.vs 1f
    LM_NAN x0
    ret
1:  orr x0, x0, #0x0008000000000000
    ret

// a + b (bits x0, x1) when one of them is a NaN, as SSE does it: the first
// operand if it is a NaN, else the second, quieted (AArch64 would prefer a
// signaling NaN in either place)
lm_nan2:
    lsl x9, x0, #1
    movz x10, #0xffe0, lsl #48
    cmp x9, x10
    csel x0, x0, x1, hi
    orr x0, x0, #0x0008000000000000
    ret

// ----------------------------------------------------------------------------
//  sqrt (x86-64 sqrtsd: a negative operand gives the default NaN)
// ----------------------------------------------------------------------------
FN _m_sqrt
    fmov d0, x0
    LM_SQRT d0, d0
    fmov x0, d0
    ret

// ----------------------------------------------------------------------------
//  exp (exp.c)
// ----------------------------------------------------------------------------
FN _m_exp
    LA x9, _lm_exp_data
    fmov d0, x0
    ubfx x10, x0, #52, #11          // abstop
    sub w11, w10, #0x3c9            // abstop - top12(0x1p-54)
    mov x15, #1                     // not special
    cmp w11, #0x3f                  // top12(512) - top12(0x1p-54)
    b.lo 2f
    tbz w11, #31, 1f
    fmov d1, #1.0                   // tiny: 1 + x
    fadd d0, d1, d0
    fmov x0, d0
    ret
1:  cmp x10, #0x409                 // abstop >= top12(1024)
    b.lo 11f
    LMOV x12, 0xfff0000000000000
    cmp x0, x12
    b.eq 3f                         // -inf: 0
    cmp x10, #0x7ff
    b.hs 12f
    tbnz x0, #63, 3f                // __math_uflow(0) = +0
    mov x0, #0x7ff0000000000000     // __math_oflow(0) = +inf
    ret
12: fmov d1, #1.0                   // inf or nan: 1 + x
    fadd d0, d1, d0
    fmov x0, d0
    ret
3:  mov x0, #0
    ret
11: mov x15, #0                     // large |x|: special case below
2:  ldr d1, [x9]                    // z = InvLn2N * x
    fmul d1, d1, d0
    ldr d2, [x9, #8]                // kd = z + Shift
    fadd d3, d1, d2
    fmov x10, d3                    // ki
    fsub d3, d3, d2                 // kd -= Shift
    ldp d4, d5, [x9, #16]           // NegLn2hiN, NegLn2loN
    fmul d4, d3, d4
    fadd d4, d0, d4
    fmul d5, d3, d5
    fadd d4, d4, d5                 // r
    and x11, x10, #127
    add x12, x9, #112               // tab
    add x12, x12, x11, lsl #4
    ldp d6, d7, [x12]               // tail, sbits(without top)
    fmov x13, d7
    add x13, x13, x10, lsl #45      // sbits
    ldp d16, d17, [x9, #32]         // C2, C3
    ldp d18, d19, [x9, #48]         // C4, C5
    fmul d20, d4, d4                // r2
    fadd d21, d6, d4                // tail + r
    fmul d22, d4, d17
    fadd d22, d16, d22
    fmul d22, d20, d22
    fadd d21, d21, d22
    fmul d23, d20, d20
    fmul d22, d4, d19
    fadd d22, d18, d22
    fmul d23, d23, d22
    fadd d21, d21, d23              // tmp
    cbz x15, lm_exp_special
    fmov d0, x13                    // scale + scale * tmp
    fmul d1, d0, d21
    fadd d0, d0, d1
    fmov x0, d0
    ret

// specialcase(tmp d21, sbits x13, ki x10) of exp.c / exp2.c; w14 = 1 for
// exp2 (k > 0 scale: 2 instead of 0x1p1009)
lm_exp_special:
    mov w14, #0
lm_exp_special2:
    tbnz w10, #31, 1f
    cbnz w14, 2f
    movz x11, #0x3f10, lsl #48
    sub x13, x13, x11
    fmov d0, x13
    fmul d1, d0, d21
    fadd d0, d0, d1
    movz x11, #0x7f00, lsl #48      // 0x1p1009
    fmov d1, x11
    fmul d0, d1, d0
    fmov x0, d0
    ret
2:  movz x11, #0x0010, lsl #48
    sub x13, x13, x11
    fmov d0, x13
    fmul d1, d0, d21
    fadd d0, d0, d1
    fadd d0, d0, d0                 // 2 * y
    fmov x0, d0
    ret
1:  movz x11, #0x3fe0, lsl #48
    add x13, x13, x11
    fmov d0, x13                    // scale
    fmul d1, d0, d21                // scale * tmp
    fadd d2, d0, d1                 // y
    fmov d3, #1.0
    fcmp d2, d3
    b.pl 3f                         // y >= 1 (not a NaN here)
    fsub d4, d0, d2                 // lo = scale - y + scale * tmp
    fadd d4, d4, d1
    fadd d5, d3, d2                 // hi = 1 + y
    fsub d6, d3, d5                 // lo = 1 - hi + y + lo
    fadd d6, d6, d2
    fadd d4, d6, d4
    fadd d2, d5, d4                 // y = (hi + lo) - 1
    fsub d2, d2, d3
    fcmp d2, #0.0
    b.ne 3f
    movi d2, #0                     // avoid -0
3:  movz x11, #0x0010, lsl #48      // 0x1p-1022
    fmov d1, x11
    fmul d0, d1, d2
    fmov x0, d0
    ret

// ----------------------------------------------------------------------------
//  exp2 (exp2.c)
// ----------------------------------------------------------------------------
FN _m_exp2
    LA x9, _lm_exp_data
    fmov d0, x0
    ubfx x10, x0, #52, #11          // abstop
    sub w11, w10, #0x3c9
    mov x15, #1
    cmp w11, #0x3f
    b.lo 2f
    tbz w11, #31, 1f
    fmov d1, #1.0                   // tiny: 1 + x
    fadd d0, d1, d0
    fmov x0, d0
    ret
1:  cmp x10, #0x409
    b.lo 13f
    LMOV x12, 0xfff0000000000000
    cmp x0, x12
    b.eq 3f                         // -inf: 0
    cmp x10, #0x7ff
    b.hs 12f
    tbnz x0, #63, 11f
    mov x0, #0x7ff0000000000000     // __math_oflow(0)
    ret
11: LMOV x12, 0xc090cc0000000000    // -1075.0
    cmp x0, x12
    b.hs 3f                         // __math_uflow(0)
    b 13f
12: fmov d1, #1.0
    fadd d0, d1, d0
    fmov x0, d0
    ret
3:  mov x0, #0
    ret
13: lsl x11, x0, #1                 // 2|x| > 2*928: special case below
    LMOV x12, (0x408d000000000000 << 1) & 0xffffffffffffffff
    cmp x11, x12
    b.ls 2f
    mov x15, #0
2:  ldr d2, [x9, #64]               // Shift
    fadd d3, d0, d2                 // kd
    fmov x10, d3                    // ki
    fsub d3, d3, d2
    fsub d4, d0, d3                 // r = x - kd
    and x11, x10, #127
    add x12, x9, #112
    add x12, x12, x11, lsl #4
    ldp d6, d7, [x12]
    fmov x13, d7
    add x13, x13, x10, lsl #45      // sbits
    ldp d16, d17, [x9, #72]         // C1, C2
    ldp d18, d19, [x9, #88]         // C3, C4
    ldr d24, [x9, #104]             // C5
    fmul d20, d4, d4                // r2
    fmul d21, d4, d16               // tail + r*C1
    fadd d21, d6, d21
    fmul d22, d4, d18               // + r2*(C2 + r*C3)
    fadd d22, d17, d22
    fmul d22, d20, d22
    fadd d21, d21, d22
    fmul d23, d20, d20              // + r2*r2*(C4 + r*C5)
    fmul d22, d4, d24
    fadd d22, d19, d22
    fmul d23, d23, d22
    fadd d21, d21, d23              // tmp
    cbnz x15, 4f
    mov w14, #1
    b lm_exp_special2
4:  fmov d0, x13
    fmul d1, d0, d21
    fadd d0, d0, d1
    fmov x0, d0
    ret

// ----------------------------------------------------------------------------
//  log (log.c)
// ----------------------------------------------------------------------------
FN _m_log
    LA x9, _lm_log_data
    fmov d0, x0
    LMOV x10, 0x3fee000000000000    // LO = 1 - 0x1p-4
    sub x11, x0, x10
    LMOV x12, 0x3ff1090000000000 - 0x3fee000000000000
    cmp x11, x12
    b.hs 5f
    movz x10, #0x3ff0, lsl #48      // close to 1
    cmp x0, x10
    b.ne 1f
    mov x0, #0
    ret
1:  fmov d1, #1.0
    fsub d1, d0, d1                 // r
    fmul d2, d1, d1                 // r2
    fmul d3, d1, d2                 // r3
    add x10, x9, #56                // B
    ldp d4, d5, [x10, #56]          // B7, B8
    ldp d6, d7, [x10, #72]          // B9, B10
    fmul d16, d1, d5
    fadd d16, d4, d16
    fmul d17, d2, d6
    fadd d16, d16, d17
    fmul d17, d3, d7
    fadd d16, d16, d17              // B7 + r*B8 + r2*B9 + r3*B10
    ldp d4, d5, [x10, #32]          // B4, B5
    ldr d6, [x10, #48]              // B6
    fmul d17, d1, d5
    fadd d17, d4, d17
    fmul d18, d2, d6
    fadd d17, d17, d18
    fmul d18, d3, d16
    fadd d16, d17, d18              // B4 + ... + r3*(...)
    ldp d4, d5, [x10, #8]           // B1, B2
    ldr d6, [x10, #24]              // B3
    fmul d17, d1, d5
    fadd d17, d4, d17
    fmul d18, d2, d6
    fadd d17, d17, d18
    fmul d18, d3, d16
    fadd d16, d17, d18
    fmul d16, d3, d16               // y
    movz x11, #0x41a0, lsl #48      // w = r * 0x1p27
    fmov d4, x11
    fmul d4, d1, d4
    fadd d5, d1, d4                 // rhi = r + w - w
    fsub d5, d5, d4
    fsub d6, d1, d5                 // rlo = r - rhi
    ldr d7, [x10]                   // B0
    fmul d17, d5, d5                // w = rhi * rhi * B0
    fmul d17, d17, d7
    fadd d18, d1, d17               // hi = r + w
    fsub d19, d1, d18               // lo = r - hi + w
    fadd d19, d19, d17
    fmul d20, d7, d6                // lo += B0 * rlo * (rhi + r)
    fadd d21, d5, d1
    fmul d20, d20, d21
    fadd d19, d19, d20
    fadd d16, d16, d19              // y += lo
    fadd d0, d16, d18               // y += hi
    fmov x0, d0
    ret
5:  lsr x11, x0, #48                // top
    sub w12, w11, #0x10
    mov w13, #(0x7ff0 - 0x0010)
    cmp w12, w13
    b.lo 6f
    lsl x12, x0, #1
    cbnz x12, 51f
    LMOV x0, 0xfff0000000000000     // __math_divzero(1) = -inf
    ret
51: mov x12, #0x7ff0000000000000
    cmp x0, x12
    b.ne 52f
    ret                             // log(inf) = inf
52: tbnz w11, #15, lm_invalid
    and w12, w11, #0x7ff0
    mov w13, #0x7ff0
    cmp w12, w13
    b.eq lm_invalid
    movz x12, #0x4330, lsl #48      // subnormal: x * 0x1p52, exponent - 52
    fmov d1, x12
    fmul d1, d0, d1
    fmov x0, d1
    movz x12, #0x0340, lsl #48
    sub x0, x0, x12
6:  LMOV x10, 0x3fe6000000000000    // OFF
    sub x10, x0, x10                // tmp
    ubfx x11, x10, #45, #7          // i
    asr x12, x10, #52               // k
    and x13, x10, #0xfff0000000000000
    sub x13, x0, x13                // iz
    add x14, x9, #144               // tab: invc, logc
    add x14, x14, x11, lsl #4
    ldp d1, d2, [x14]
    add x14, x14, #(2192 - 144)     // tab2: chi, clo
    ldp d3, d4, [x14]
    fmov d5, x13                    // z
    fsub d5, d5, d3                 // r = (z - chi - clo) * invc
    fsub d5, d5, d4
    fmul d5, d5, d1
    scvtf d6, x12                   // kd
    ldp d16, d17, [x9]              // Ln2hi, Ln2lo
    fmul d7, d6, d16                // w = kd*Ln2hi + logc
    fadd d7, d7, d2
    fadd d18, d7, d5                // hi = w + r
    fsub d19, d7, d18               // lo = w - hi + r + kd*Ln2lo
    fadd d19, d19, d5
    fmul d20, d6, d17
    fadd d19, d19, d20
    fmul d20, d5, d5                // r2
    ldp d21, d22, [x9, #16]         // A0, A1
    ldp d23, d24, [x9, #32]         // A2, A3
    ldr d25, [x9, #48]              // A4
    fmul d26, d20, d21              // lo + r2*A0
    fadd d26, d19, d26
    fmul d27, d5, d25               // A3 + r*A4
    fadd d27, d24, d27
    fmul d27, d20, d27              // r2*(...)
    fmul d28, d5, d23               // A1 + r*A2
    fadd d28, d22, d28
    fadd d27, d28, d27
    fmul d28, d5, d20               // r*r2
    fmul d27, d28, d27
    fadd d26, d26, d27
    fadd d0, d26, d18               // + hi
    fmov x0, d0
    ret

// ----------------------------------------------------------------------------
//  log2 (log2.c)
// ----------------------------------------------------------------------------
FN _m_log2
    LA x9, _lm_log2_data
    fmov d0, x0
    LMOV x10, 0x3feea4af00000000    // LO = 1 - 0x1.5b51p-5
    sub x11, x0, x10
    LMOV x12, 0x3ff0b55900000000 - 0x3feea4af00000000
    cmp x11, x12
    b.hs 5f
    movz x10, #0x3ff0, lsl #48
    cmp x0, x10
    b.ne 1f
    mov x0, #0
    ret
1:  fmov d1, #1.0
    fsub d1, d0, d1                 // r
    fmov x10, d1
    and x10, x10, #0xffffffff00000000
    fmov d2, x10                    // rhi
    fsub d3, d1, d2                 // rlo
    ldp d4, d5, [x9]                // InvLn2hi, InvLn2lo
    fmul d6, d2, d4                 // hi = rhi*InvLn2hi
    fmul d7, d3, d4                 // lo = rlo*InvLn2hi + r*InvLn2lo
    fmul d16, d1, d5
    fadd d7, d7, d16
    fmul d17, d1, d1                // r2
    fmul d18, d17, d17              // r4
    add x10, x9, #64                // B
    ldp d19, d20, [x10]             // B0, B1
    fmul d21, d1, d20               // p = r2*(B0 + r*B1)
    fadd d21, d19, d21
    fmul d21, d17, d21
    fadd d22, d6, d21               // y = hi + p
    fsub d23, d6, d22               // lo += hi - y + p
    fadd d23, d23, d21
    fadd d7, d7, d23
    ldp d19, d20, [x10, #48]        // B6, B7
    ldp d24, d25, [x10, #64]        // B8, B9
    fmul d26, d1, d25               // B8 + r*B9
    fadd d26, d24, d26
    fmul d26, d17, d26
    fmul d27, d1, d20               // B6 + r*B7
    fadd d27, d19, d27
    fadd d26, d27, d26              // inner
    ldp d19, d20, [x10, #16]        // B2, B3
    ldp d24, d25, [x10, #32]        // B4, B5
    fmul d27, d1, d25               // B4 + r*B5
    fadd d27, d24, d27
    fmul d27, d17, d27
    fmul d28, d1, d20               // B2 + r*B3
    fadd d28, d19, d28
    fadd d27, d28, d27
    fmul d26, d18, d26              // + r4*inner
    fadd d27, d27, d26
    fmul d27, d18, d27              // lo += r4*(...)
    fadd d7, d7, d27
    fadd d0, d22, d7                // y += lo
    fmov x0, d0
    ret
5:  lsr x11, x0, #48                // top
    sub w12, w11, #0x10
    mov w13, #(0x7ff0 - 0x0010)
    cmp w12, w13
    b.lo 6f
    lsl x12, x0, #1
    cbnz x12, 51f
    LMOV x0, 0xfff0000000000000     // -inf
    ret
51: mov x12, #0x7ff0000000000000
    cmp x0, x12
    b.ne 52f
    ret
52: tbnz w11, #15, lm_invalid
    and w12, w11, #0x7ff0
    mov w13, #0x7ff0
    cmp w12, w13
    b.eq lm_invalid
    movz x12, #0x4330, lsl #48
    fmov d1, x12
    fmul d1, d0, d1
    fmov x0, d1
    movz x12, #0x0340, lsl #48
    sub x0, x0, x12
6:  LMOV x10, 0x3fe6000000000000    // OFF
    sub x10, x0, x10                // tmp
    ubfx x11, x10, #46, #6          // i
    asr x12, x10, #52               // k
    and x13, x10, #0xfff0000000000000
    sub x13, x0, x13                // iz
    add x14, x9, #144               // tab
    add x14, x14, x11, lsl #4
    ldp d1, d2, [x14]               // invc, logc
    add x14, x14, #(1168 - 144)
    ldp d3, d4, [x14]               // chi, clo
    fmov d5, x13
    scvtf d6, x12                   // kd
    fsub d5, d5, d3                 // r
    fsub d5, d5, d4
    fmul d5, d5, d1
    fmov x10, d5
    and x10, x10, #0xffffffff00000000
    fmov d7, x10                    // rhi
    fsub d16, d5, d7                // rlo
    ldp d17, d18, [x9]              // InvLn2hi, InvLn2lo
    fmul d19, d7, d17               // t1
    fmul d20, d16, d17              // t2 = rlo*InvLn2hi + r*InvLn2lo
    fmul d21, d5, d18
    fadd d20, d20, d21
    fadd d21, d6, d2                // t3 = kd + logc
    fadd d22, d21, d19              // hi = t3 + t1
    fsub d23, d21, d22              // lo = t3 - hi + t1 + t2
    fadd d23, d23, d19
    fadd d23, d23, d20
    fmul d24, d5, d5                // r2
    fmul d25, d24, d24              // r4
    ldp d16, d17, [x9, #16]         // A0, A1
    ldp d18, d19, [x9, #32]         // A2, A3
    ldp d20, d21, [x9, #48]         // A4, A5
    fmul d26, d5, d17               // A0 + r*A1
    fadd d26, d16, d26
    fmul d27, d5, d19               // + r2*(A2 + r*A3)
    fadd d27, d18, d27
    fmul d27, d24, d27
    fadd d26, d26, d27
    fmul d27, d5, d21               // + r4*(A4 + r*A5)
    fadd d27, d20, d27
    fmul d27, d25, d27
    fadd d26, d26, d27              // p
    fmul d26, d24, d26              // y = lo + r2*p + hi
    fadd d26, d23, d26
    fadd d0, d26, d22
    fmov x0, d0
    ret

// ----------------------------------------------------------------------------
//  pow (pow.c)
// ----------------------------------------------------------------------------
// w0 = checkint(iy in x1): 0 not an integer, 1 odd, 2 even (iy finite, != 0)
lm_checkint:
    ubfx x9, x1, #52, #11
    mov w0, #0
    cmp w9, #0x3ff
    b.lo 1f
    mov w0, #2
    cmp w9, #(0x3ff + 52)
    b.hi 1f
    mov w10, #(0x3ff + 52)
    sub w10, w10, w9
    mov x11, #1
    lsl x11, x11, x10               // 1 << (0x433 - e)
    sub x12, x11, #1
    mov w0, #0
    tst x1, x12
    b.ne 1f
    mov w0, #2
    tst x1, x11
    b.eq 1f
    mov w0, #1
1:  ret

FN _m_pow
    mov x8, x30                     // leaf apart from lm_checkint
    mov x4, #0                      // sign_bias
    mov x5, x0                      // x
    lsr x2, x0, #52                 // topx
    lsr x3, x1, #52                 // topy
    sub w9, w2, #1
    mov w10, #0x7fe
    cmp w9, w10
    b.hs 1f
    and w9, w3, #0x7ff
    sub w9, w9, #0x3be
    cmp w9, #0x80
    b.lo 20f
1:  lsl x9, x1, #1                  // zeroinfnan(iy)
    sub x9, x9, #1
    LMOV x10, 0xffdfffffffffffff
    cmp x9, x10
    b.lo 10f
    lsl x9, x1, #1
    cbz x9, 90f                     // y = 0: 1
    movz x10, #0x3ff0, lsl #48
    cmp x0, x10
    b.eq 90f                        // x = 1: 1
    lsl x9, x0, #1
    movz x10, #0xffe0, lsl #48
    cmp x9, x10
    b.hi 2f
    lsl x11, x1, #1
    cmp x11, x10
    b.ls 3f
2:  b lm_nan2                       // x + y
3:  movz x10, #0x7fe0, lsl #48      // 2 * asuint64(1.0)
    cmp x9, x10
    b.eq 90f                        // x = -1, y = +-inf: 1
    cset w11, lo                    // |x| < 1
    lsr x12, x1, #63
    eor w12, w12, #1                // !(iy >> 63)
    cmp w11, w12
    b.eq 91f                        // 0
    fmov d1, x1                     // y * y
    fmul d0, d1, d1
    fmov x0, d0
    ret
10: lsl x9, x0, #1                  // zeroinfnan(ix)
    sub x9, x9, #1
    LMOV x10, 0xffdfffffffffffff
    cmp x9, x10
    b.lo 11f
    fmov d0, x0
    fmul d0, d0, d0                 // x2 = x * x
    tbz x0, #63, 12f
    bl lm_checkint
    cmp w0, #1
    b.ne 12f
    fneg d0, d0
12: tbz x1, #63, 13f
    fmov d1, #1.0                   // 1 / x2
    fdiv d0, d1, d0
13: fmov x0, d0
    ret x8
11: tbz x0, #63, 14f                // finite x < 0
    mov x5, x0
    bl lm_checkint
    cbnz w0, 15f
    mov x0, x5
    mov x30, x8
    b lm_invalid
15: cmp w0, #1
    b.ne 16f
    mov x4, #(0x800 << 7)           // SIGN_BIAS
16: mov x0, x5
    and x0, x0, #0x7fffffffffffffff
    and w2, w2, #0x7ff
14: and w9, w3, #0x7ff
    sub w9, w9, #0x3be
    cmp w9, #0x80
    b.lo 17f
    movz x10, #0x3ff0, lsl #48
    cmp x0, x10
    b.eq 90f                        // 1
    and w9, w3, #0x7ff
    cmp w9, #0x3be
    b.hs 18f
    fmov d0, #1.0                   // |y| < 2^-65: 1 +- y
    fmov d1, x1
    cmp x0, x10
    b.ls 19f
    fadd d0, d0, d1
    fmov x0, d0
    ret x8
19: fsub d0, d0, d1
    fmov x0, d0
    ret x8
18: cmp x0, x10                     // (ix > 1.0) == (topy < 0x800)
    cset w11, hi
    cmp w3, #0x800
    cset w12, lo
    cmp w11, w12
    b.ne 91f                        // __math_uflow(0) = 0
    mov x0, #0x7ff0000000000000     // __math_oflow(0) = inf
    ret x8
17: cbnz w2, 20f                    // subnormal x: normalize
    fmov d0, x5
    movz x10, #0x4330, lsl #48
    fmov d1, x10
    fmul d0, d0, d1
    fmov x0, d0
    and x0, x0, #0x7fffffffffffffff
    movz x10, #0x0340, lsl #48
    sub x0, x0, x10
    b 20f
90: movz x0, #0x3ff0, lsl #48
    ret x8
91: mov x0, #0
    ret x8

// main path: ix x0 (|x|, normalized), iy x1, sign_bias x4
20: LA x9, _lm_pow_log_data
    LMOV x10, 0x3fe6955500000000    // OFF
    sub x10, x0, x10                // tmp
    ubfx x11, x10, #45, #7          // i
    asr x12, x10, #52               // k
    and x13, x10, #0xfff0000000000000
    sub x13, x0, x13                // iz
    add x14, x9, #72
    add x14, x14, x11, lsl #5
    ldr d1, [x14]                   // invc
    ldp d2, d3, [x14, #16]          // logc, logctail
    scvtf d4, x12                   // kd
    mov x15, #0x80000000            // zhi = (iz + 2^31) & -2^32
    add x15, x13, x15
    and x15, x15, #0xffffffff00000000
    fmov d5, x15                    // zhi
    fmov d6, x13                    // z
    fsub d6, d6, d5                 // zlo
    fmul d7, d5, d1                 // rhi = zhi*invc - 1
    fmov d16, #1.0
    fsub d7, d7, d16
    fmul d16, d6, d1                // rlo = zlo*invc
    fadd d17, d7, d16               // r
    ldp d18, d19, [x9]              // Ln2hi, Ln2lo
    fmul d20, d4, d18               // t1 = kd*Ln2hi + logc
    fadd d20, d20, d2
    fadd d21, d20, d17              // t2 = t1 + r
    fmul d22, d4, d19               // lo1 = kd*Ln2lo + logctail
    fadd d22, d22, d3
    fsub d23, d20, d21              // lo2 = t1 - t2 + r
    fadd d23, d23, d17
    ldr d24, [x9, #16]              // A0
    fmul d25, d24, d17              // ar = A0*r
    fmul d26, d17, d25              // ar2 = r*ar
    fmul d27, d17, d26              // ar3 = r*ar2
    fmul d28, d24, d7               // arhi = A0*rhi
    fmul d29, d7, d28               // arhi2 = rhi*arhi
    fadd d30, d21, d29              // hi = t2 + arhi2
    fadd d31, d25, d28              // lo3 = rlo*(ar + arhi)
    fmul d31, d16, d31
    fsub d0, d21, d30               // lo4 = t2 - hi + arhi2
    fadd d0, d0, d29
    ldp d1, d2, [x9, #56]           // A5, A6
    fmul d2, d17, d2
    fadd d1, d1, d2                 // A5 + r*A6
    ldp d2, d3, [x9, #40]           // A3, A4
    fmul d3, d17, d3
    fadd d2, d2, d3                 // A3 + r*A4
    fmul d1, d26, d1
    fadd d1, d2, d1                 // A3 + r*A4 + ar2*(...)
    ldp d2, d3, [x9, #24]           // A1, A2
    fmul d3, d17, d3
    fadd d2, d2, d3                 // A1 + r*A2
    fmul d1, d26, d1
    fadd d1, d2, d1
    fmul d1, d27, d1                // p
    fadd d2, d22, d23               // lo = lo1 + lo2 + lo3 + lo4 + p
    fadd d2, d2, d31
    fadd d2, d2, d0
    fadd d2, d2, d1
    fadd d3, d30, d2                // y = hi + lo  (log hi)
    fsub d4, d30, d3                // tail = hi - y + lo
    fadd d4, d4, d2
    // ehi + elo = y * (hi + tail), split without fma
    and x10, x1, #0xfffffffff8000000
    fmov d5, x10                    // yhi
    fmov d6, x1                     // y
    fsub d7, d6, d5                 // ylo
    fmov x10, d3
    and x10, x10, #0xfffffffff8000000
    fmov d16, x10                   // lhi
    fsub d17, d3, d16               // llo = hi - lhi + lo
    fadd d17, d17, d4
    fmul d18, d5, d16               // ehi = yhi*lhi
    fmul d19, d7, d16               // elo = ylo*lhi + y*llo
    fmul d20, d6, d17
    fadd d19, d19, d20
    // exp_inline(ehi d18, elo d19, sign_bias x4)
    fmov x0, d18
    ubfx x10, x0, #52, #11          // abstop
    sub w11, w10, #0x3c9
    mov x15, #1
    cmp w11, #0x3f
    b.lo 32f
    tbz w11, #31, 31f
    fmov d1, #1.0                   // tiny: +-(1 + x)
    fadd d0, d1, d18
    cbz x4, 30f
    fneg d0, d0
30: fmov x0, d0
    ret x8
31: cmp x10, #0x409
    b.lo 33f
    lsl x11, x4, #45                // sign of the result
    tbnz x0, #63, 34f
    mov x0, #0x7ff0000000000000     // __math_oflow(sign)
    orr x0, x0, x11
    ret x8
34: mov x0, x11                     // __math_uflow(sign)
    ret x8
33: mov x15, #0
32: LA x9, _lm_exp_data
    ldr d1, [x9]                    // z = InvLn2N * x
    fmul d1, d1, d18
    ldr d2, [x9, #8]
    fadd d3, d1, d2                 // kd = z + Shift
    fmov x10, d3                    // ki
    fsub d3, d3, d2
    ldp d4, d5, [x9, #16]
    fmul d4, d3, d4                 // r = x + kd*NegLn2hiN + kd*NegLn2loN
    fadd d4, d18, d4
    fmul d5, d3, d5
    fadd d4, d4, d5
    fadd d4, d4, d19                // r += xtail
    and x11, x10, #127
    add x12, x9, #112
    add x12, x12, x11, lsl #4
    ldp d6, d7, [x12]
    fmov x13, d7
    add x14, x10, x4                // top = (ki + sign_bias) << 45
    add x13, x13, x14, lsl #45      // sbits
    ldp d16, d17, [x9, #32]
    ldp d18, d19, [x9, #48]
    fmul d20, d4, d4                // tmp, as in exp
    fadd d21, d6, d4
    fmul d22, d4, d17
    fadd d22, d16, d22
    fmul d22, d20, d22
    fadd d21, d21, d22
    fmul d23, d20, d20
    fmul d22, d4, d19
    fadd d22, d18, d22
    fmul d23, d23, d22
    fadd d21, d21, d23
    cbz x15, 40f
    fmov d0, x13                    // scale + scale * tmp
    fmul d1, d0, d21
    fadd d0, d0, d1
    fmov x0, d0
    ret x8
40: tbnz w10, #31, 41f              // specialcase (pow.c)
    movz x11, #0x3f10, lsl #48
    sub x13, x13, x11
    fmov d0, x13
    fmul d1, d0, d21
    fadd d0, d0, d1
    movz x11, #0x7f00, lsl #48      // 0x1p1009
    fmov d1, x11
    fmul d0, d1, d0
    fmov x0, d0
    ret x8
41: movz x11, #0x3fe0, lsl #48
    add x13, x13, x11
    fmov d0, x13                    // scale (signed)
    fmul d1, d0, d21                // scale * tmp
    fadd d2, d0, d1                 // y
    fabs d3, d2
    fmov d4, #1.0
    fcmp d3, d4
    b.pl 43f
    fcmp d2, #0.0                   // one = y < 0 ? -1 : 1
    b.pl 42f
    fmov d4, #-1.0
42: fsub d5, d0, d2                 // lo = scale - y + scale * tmp
    fadd d5, d5, d1
    fadd d6, d4, d2                 // hi = one + y
    fsub d7, d4, d6                 // lo = one - hi + y + lo
    fadd d7, d7, d2
    fadd d5, d7, d5
    fadd d2, d6, d5                 // y = (hi + lo) - one
    fsub d2, d2, d4
    fcmp d2, #0.0
    b.ne 43f
    and x11, x13, #0x8000000000000000
    fmov d2, x11
43: movz x11, #0x0010, lsl #48      // 0x1p-1022 * y
    fmov d1, x11
    fmul d0, d1, d2
    fmov x0, d0
    ret x8

// ----------------------------------------------------------------------------
//  log10 (log10.c)
// ----------------------------------------------------------------------------
FN _m_log10
    fmov d0, x0
    lsr x10, x0, #32                // hx
    mov w11, #0                     // k
    mov w12, #0x00100000
    cmp w10, w12
    b.lo 1f
    tbz w10, #31, 2f
1:  lsl x12, x0, #1
    cbnz x12, 11f
    LMOV x0, 0xfff0000000000000     // -1/(x*x) = -inf
    ret
11: tbnz w10, #31, lm_invalid       // (x-x)/0.0
    movz x12, #0x4350, lsl #48      // subnormal: x *= 0x1p54
    fmov d1, x12
    fmul d0, d0, d1
    fmov x0, d0
    lsr x10, x0, #32
    mov w11, #-54
    b 3f
2:  mov w12, #0x7ff00000
    cmp w10, w12
    b.lo 21f
    ret                             // inf or nan: x
21: movz x12, #0x3ff0, lsl #48
    cmp x0, x12
    b.ne 3f
    mov x0, #0
    ret
3:  mov w12, #0x5f62                // 0x3ff00000 - 0x3fe6a09e
    movk w12, #0x9, lsl #16
    add w10, w10, w12               // hx += 0x3ff00000 - 0x3fe6a09e
    lsr w12, w10, #20
    sub w12, w12, #0x3ff
    add w11, w11, w12               // k
    and w10, w10, #0x000fffff
    mov w12, #0xa09e
    movk w12, #0x3fe6, lsl #16
    add w10, w10, w12
    mov w12, w0                     // low word
    orr x12, x12, x10, lsl #32
    fmov d0, x12                    // x in [sqrt(2)/2, sqrt(2)]
    LA x9, _lm_lg_c
    fmov d1, #1.0
    fsub d1, d0, d1                 // f
    fmov d2, #0.5
    fmul d2, d2, d1                 // hfsq = 0.5*f*f
    fmul d2, d2, d1
    fmov d3, #2.0
    fadd d3, d3, d1
    fdiv d3, d1, d3                 // s = f/(2+f)
    fmul d4, d3, d3                 // z
    fmul d5, d4, d4                 // w
    ldp d16, d17, [x9, #16]         // Lg1, Lg2
    ldp d18, d19, [x9, #32]         // Lg3, Lg4
    ldp d20, d21, [x9, #48]         // Lg5, Lg6
    ldr d22, [x9, #64]              // Lg7
    fmul d6, d5, d21                // t1 = w*(Lg2+w*(Lg4+w*Lg6))
    fadd d6, d19, d6
    fmul d6, d5, d6
    fadd d6, d17, d6
    fmul d6, d5, d6
    fmul d7, d5, d22                // t2 = z*(Lg1+w*(Lg3+w*(Lg5+w*Lg7)))
    fadd d7, d20, d7
    fmul d7, d5, d7
    fadd d7, d18, d7
    fmul d7, d5, d7
    fadd d7, d16, d7
    fmul d7, d4, d7
    fadd d6, d7, d6                 // R = t2 + t1
    fsub d7, d1, d2                 // hi = f - hfsq, low word cleared
    fmov x12, d7
    and x12, x12, #0xffffffff00000000
    fmov d7, x12
    fsub d16, d1, d7                // lo = f - hi - hfsq + s*(hfsq+R)
    fsub d16, d16, d2
    fadd d17, d2, d6
    fmul d17, d3, d17
    fadd d16, d16, d17
    LA x9, _lm_log10_c
    ldp d18, d19, [x9]              // ivln10hi, ivln10lo
    ldp d20, d21, [x9, #16]         // log10_2hi, log10_2lo
    fmul d22, d7, d18               // val_hi = hi*ivln10hi
    scvtf d23, w11                  // dk
    fmul d24, d23, d20              // y = dk*log10_2hi
    fmul d25, d23, d21              // val_lo = dk*log10_2lo + (lo+hi)*ivln10lo + lo*ivln10hi
    fadd d26, d16, d7
    fmul d26, d26, d19
    fadd d25, d25, d26
    fmul d26, d16, d18
    fadd d25, d25, d26
    fadd d26, d24, d22              // w = y + val_hi
    fsub d27, d24, d26              // val_lo += (y - w) + val_hi
    fadd d27, d27, d22
    fadd d25, d25, d27
    fadd d0, d25, d26               // val_lo + val_hi
    fmov x0, d0
    ret

// ----------------------------------------------------------------------------
//  log1p (log1p.c)
// ----------------------------------------------------------------------------
FN _m_log1p
    fmov d0, x0
    lsr x10, x0, #32                // hx
    mov w11, #1                     // k
    mov w12, #0x827a
    movk w12, #0x3fda, lsl #16
    cmp w10, w12
    b.lo 1f
    tbz w10, #31, 5f
1:  mov w12, #0xbff00000
    cmp w10, w12
    b.lo 2f
    fmov d1, #-1.0                  // x <= -1
    fcmp d0, d1
    b.ne lm_invalid                 // (x-x)/0.0
    LMOV x0, 0xfff0000000000000     // x/0.0 = -inf
    ret
2:  lsl w12, w10, #1                // |x| < 2^-53: x
    mov w13, #0x3ca00000
    lsl w13, w13, #1
    cmp w12, w13
    b.hs 3f
    ret
3:  mov w12, #0xbec4
    movk w12, #0xbfd2, lsl #16
    cmp w10, w12
    b.hi 6f
    mov w11, #0                     // k = 0, c = 0, f = x
    movi d16, #0                    // c
    fmov d1, d0                     // f
    b 7f
5:  mov w12, #0x7ff00000
    cmp w10, w12
    b.lo 6f
    ret                             // inf or nan: x
6:  fmov d2, #1.0                   // u = 1 + x
    fadd d2, d2, d0
    fmov x12, d2
    lsr x13, x12, #32               // hu
    mov w14, #0x5f62                // 0x3ff00000 - 0x3fe6a09e
    movk w14, #0x9, lsl #16
    add w13, w13, w14
    lsr w11, w13, #20
    sub w11, w11, #0x3ff            // k
    movi d16, #0                    // c = 0
    cmp w11, #54
    b.ge 61f
    fmov d3, #1.0
    cmp w11, #2
    b.lt 62f
    fsub d16, d2, d0                // c = 1 - (u - x)
    fsub d16, d3, d16
    b 63f
62: fsub d16, d2, d3                // c = x - (u - 1)
    fsub d16, d0, d16
63: fdiv d16, d16, d2               // c /= u
61: and w13, w13, #0x000fffff
    mov w14, #0xa09e
    movk w14, #0x3fe6, lsl #16
    add w13, w13, w14
    mov w12, w12                    // low word of u
    orr x12, x12, x13, lsl #32
    fmov d1, x12
    fmov d3, #1.0
    fsub d1, d1, d3                 // f = u - 1
7:  LA x9, _lm_lg_c
    fmov d2, #0.5
    fmul d2, d2, d1                 // hfsq = 0.5*f*f
    fmul d2, d2, d1
    fmov d3, #2.0
    fadd d3, d3, d1
    fdiv d3, d1, d3                 // s
    fmul d4, d3, d3                 // z
    fmul d5, d4, d4                 // w
    ldp d17, d18, [x9, #16]         // Lg1, Lg2
    ldp d19, d20, [x9, #32]         // Lg3, Lg4
    ldp d21, d22, [x9, #48]         // Lg5, Lg6
    ldr d23, [x9, #64]              // Lg7
    fmul d6, d5, d22                // t1
    fadd d6, d20, d6
    fmul d6, d5, d6
    fadd d6, d18, d6
    fmul d6, d5, d6
    fmul d7, d5, d23                // t2
    fadd d7, d21, d7
    fmul d7, d5, d7
    fadd d7, d19, d7
    fmul d7, d5, d7
    fadd d7, d17, d7
    fmul d7, d4, d7
    fadd d6, d7, d6                 // R
    scvtf d24, w11                  // dk
    ldp d25, d26, [x9]              // ln2_hi, ln2_lo
    fadd d7, d2, d6                 // s*(hfsq+R)
    fmul d7, d3, d7
    fmul d27, d24, d26              // + (dk*ln2_lo + c)
    fadd d27, d27, d16
    fadd d7, d7, d27
    fsub d7, d7, d2                 // - hfsq
    fadd d7, d7, d1                 // + f
    fmul d27, d24, d25              // + dk*ln2_hi
    fadd d0, d7, d27
    fmov x0, d0
    ret

// ----------------------------------------------------------------------------
//  expm1 (expm1.c)
// ----------------------------------------------------------------------------
FN _m_expm1
    LA x9, _lm_expm1_c
    fmov d0, x0
    ubfx x10, x0, #32, #31          // hx
    lsr x11, x0, #63                // sign
    mov w12, #0x687a
    movk w12, #0x4043, lsl #16
    cmp w10, w12
    b.lo 1f
    fcmp d0, d0
    b.vs 9f                         // nan: x
    cbz x11, 11f
    LMOV x0, 0xbff0000000000000     // -1
    ret
11: ldr d1, [x9]                    // x > o_threshold: x * 0x1p1023
    fcmp d0, d1
    b.le 1f
    movz x12, #0x7fe0, lsl #48
    fmov d1, x12
    fmul d0, d0, d1
    fmov x0, d0
9:  ret
1:  mov w12, #0x2e42
    movk w12, #0x3fd6, lsl #16
    cmp w10, w12
    b.ls 2f
    ldp d1, d2, [x9, #8]            // ln2_hi, ln2_lo
    mov w12, #0xa2b2
    movk w12, #0x3ff0, lsl #16
    cmp w10, w12
    b.hs 12f
    cbnz x11, 13f
    fsub d3, d0, d1                 // hi = x - ln2_hi, lo = ln2_lo
    fmov d4, d2
    mov w13, #1
    b 14f
13: fadd d3, d0, d1                 // hi = x + ln2_hi, lo = -ln2_lo
    fneg d4, d2
    mov w13, #-1
    b 14f
12: ldr d5, [x9, #24]               // k = invln2*x + (sign ? -0.5 : 0.5)
    fmul d5, d5, d0
    fmov d6, #0.5
    cbz x11, 15f
    fmov d6, #-0.5
15: fadd d5, d5, d6
    fcvtzs w13, d5
    scvtf d6, w13                   // t = k
    fmul d3, d6, d1                 // hi = x - t*ln2_hi
    fsub d3, d0, d3
    fmul d4, d6, d2                 // lo = t*ln2_lo
14: fsub d0, d3, d4                 // x = hi - lo
    fsub d5, d3, d0                 // c = (hi - x) - lo
    fsub d5, d5, d4
    b 3f
2:  mov w12, #0x3c900000
    cmp w10, w12
    b.hs 21f
    ret                             // |x| < 2^-54: x
21: mov w13, #0                     // k = 0
3:  fmov d6, #0.5
    fmul d6, d6, d0                 // hfx = 0.5*x
    fmul d7, d0, d6                 // hxs = x*hfx
    ldp d16, d17, [x9, #32]         // Q1, Q2
    ldp d18, d19, [x9, #48]         // Q3, Q4
    ldr d20, [x9, #64]              // Q5
    fmul d21, d7, d20               // r1 = 1 + hxs*(Q1+hxs*(Q2+hxs*(Q3+hxs*(Q4+hxs*Q5))))
    fadd d21, d19, d21
    fmul d21, d7, d21
    fadd d21, d18, d21
    fmul d21, d7, d21
    fadd d21, d17, d21
    fmul d21, d7, d21
    fadd d21, d16, d21
    fmul d21, d7, d21
    fmov d22, #1.0
    fadd d21, d22, d21
    fmul d23, d21, d6               // t = 3 - r1*hfx
    fmov d24, #3.0
    fsub d23, d24, d23
    fsub d24, d21, d23              // e = hxs*((r1-t)/(6 - x*t))
    fmul d25, d0, d23
    fmov d26, #6.0
    fsub d25, d26, d25
    fdiv d24, d24, d25
    fmul d24, d7, d24
    cbnz w13, 4f
    fmul d1, d0, d24                // x - (x*e - hxs)
    fsub d1, d1, d7
    fsub d0, d0, d1
    fmov x0, d0
    ret
4:  fsub d1, d24, d5                // e = x*(e-c) - c
    fmul d1, d0, d1
    fsub d1, d1, d5
    fsub d1, d1, d7                 // e -= hxs
    cmn w13, #1
    b.ne 41f
    fsub d2, d0, d1                 // 0.5*(x-e) - 0.5
    fmov d3, #0.5
    fmul d2, d3, d2
    fsub d0, d2, d3
    fmov x0, d0
    ret
41: cmp w13, #1
    b.ne 43f
    fmov d2, #-0.25
    fcmp d0, d2
    b.pl 42f
    fmov d3, #0.5                   // -2*(e-(x+0.5))
    fadd d3, d0, d3
    fsub d3, d1, d3
    fmov d4, #-2.0
    fmul d0, d4, d3
    fmov x0, d0
    ret
42: fsub d3, d0, d1                 // 1 + 2*(x-e)
    fmov d4, #2.0
    fmul d3, d4, d3
    fadd d0, d22, d3
    fmov x0, d0
    ret
43: add w14, w13, #0x3ff            // twopk
    lsl x14, x14, #52
    fmov d2, x14
    cmp w13, #0
    b.lt 44f
    cmp w13, #56
    b.le 45f
44: fsub d3, d0, d1                 // y = x - e + 1
    fadd d3, d3, d22
    cmp w13, #1024
    b.ne 46f
    fadd d3, d3, d3                 // y*2*0x1p1023
    movz x14, #0x7fe0, lsl #48
    fmov d4, x14
    fmul d3, d3, d4
    b 47f
46: fmul d3, d3, d2
47: fsub d0, d3, d22                // y - 1
    fmov x0, d0
    ret
45: mov w14, #0x3ff                 // 2^-k
    sub w14, w14, w13
    lsl x14, x14, #52
    fmov d4, x14
    cmp w13, #20
    b.ge 48f
    fsub d3, d0, d1                 // (x - e + (1 - 2^-k)) * twopk
    fsub d5, d22, d4
    fadd d3, d3, d5
    fmul d0, d3, d2
    fmov x0, d0
    ret
48: fadd d3, d1, d4                 // (x - (e + 2^-k) + 1) * twopk
    fsub d3, d0, d3
    fadd d3, d3, d22
    fmul d0, d3, d2
    fmov x0, d0
    ret

// ----------------------------------------------------------------------------
//  cbrt (cbrt.c)
// ----------------------------------------------------------------------------
FN _m_cbrt
    fmov d0, x0
    ubfx x10, x0, #32, #31          // hx
    mov w11, #0x7ff00000
    cmp w10, w11
    b.lo 1f
    fadd d0, d0, d0                 // x + x
    fmov x0, d0
    ret
1:  mov w12, #3
    mov w11, #0x00100000
    cmp w10, w11
    b.hs 2f
    movz x11, #0x4350, lsl #48      // zero or subnormal: u = x*0x1p54
    fmov d1, x11
    fmul d1, d0, d1
    fmov x13, d1
    ubfx x10, x13, #32, #31
    cbnz w10, 11f
    ret                             // cbrt(+-0)
11: udiv w10, w10, w12
    mov w11, #0x7893                // B2 = 696219795
    movk w11, #0x297f, lsl #16
    add w10, w10, w11
    b 3f
2:  mov x13, x0
    udiv w10, w10, w12
    mov w11, #0x7893                // B1 = 715094163
    movk w11, #0x2a9f, lsl #16
    add w10, w10, w11
3:  and x13, x13, #0x8000000000000000
    orr x13, x13, x10, lsl #32
    fmov d1, x13                    // t
    LA x9, _lm_cbrt_c
    fmul d2, d1, d1                 // r = (t*t)*(t/x)
    fdiv d3, d1, d0
    fmul d2, d2, d3
    ldp d4, d5, [x9]                // P0, P1
    ldp d6, d7, [x9, #16]           // P2, P3
    ldr d16, [x9, #32]              // P4
    fmul d17, d2, d6                // P0 + r*(P1 + r*P2)
    fadd d17, d5, d17
    fmul d17, d2, d17
    fadd d17, d4, d17
    fmul d18, d2, d2                // ((r*r)*r)*(P3 + r*P4)
    fmul d18, d18, d2
    fmul d19, d2, d16
    fadd d19, d7, d19
    fmul d18, d18, d19
    fadd d17, d17, d18
    fmul d1, d1, d17                // t
    fmov x13, d1                    // round to 23 bits
    mov x14, #0x80000000
    add x13, x13, x14
    and x13, x13, #0xffffffffc0000000
    fmov d1, x13
    fmul d2, d1, d1                 // s = t*t
    fdiv d3, d0, d2                 // r = x/s
    fadd d4, d1, d1                 // w = t+t
    fsub d5, d3, d1                 // r = (r-t)/(w+r)
    fadd d6, d4, d3
    fdiv d5, d5, d6
    fmul d5, d1, d5                 // t + t*r
    fadd d0, d1, d5
    fmov x0, d0
    ret

// ----------------------------------------------------------------------------
//  hypot (hypot.c)
// ----------------------------------------------------------------------------
// sq: hi d(out) lo from x — xc = x*SPLIT; xh = x - xc + xc; xl = x - xh;
// hi = x*x; lo = xh*xh - hi + 2*xh*xl + xl*xl   (SPLIT in d7)
.macro LM_SQ hi, lo, x
    fmul d16, \x, d7
    fsub d17, \x, d16
    fadd d17, d17, d16              // xh
    fsub d18, \x, d17               // xl
    fmul \hi, \x, \x
    fmul \lo, d17, d17
    fsub \lo, \lo, \hi
    fadd d19, d17, d17
    fmul d19, d19, d18
    fadd \lo, \lo, d19
    fmul d19, d18, d18
    fadd \lo, \lo, d19
.endm

FN _m_hypot
    and x0, x0, #0x7fffffffffffffff
    and x1, x1, #0x7fffffffffffffff
    cmp x0, x1
    b.hs 1f
    mov x9, x0
    mov x0, x1
    mov x1, x9
1:  lsr x10, x0, #52                // ex
    lsr x11, x1, #52                // ey
    cmp x11, #0x7ff
    b.ne 2f
    mov x0, x1
    ret
2:  cmp x10, #0x7ff
    b.eq 9f
    cbz x1, 9f
    fmov d0, x0
    fmov d1, x1
    sub x12, x10, x11
    cmp x12, #64
    b.le 3f
    fadd d0, d0, d1                 // x + y
    fmov x0, d0
9:  ret
3:  fmov d2, #1.0                   // z
    cmp x10, #(0x3ff + 510)
    b.le 4f
    movz x12, #0x6bb0, lsl #48      // 0x1p700
    fmov d2, x12
    movz x12, #0x1430, lsl #48      // 0x1p-700
    fmov d3, x12
    fmul d0, d0, d3
    fmul d1, d1, d3
    b 5f
4:  cmp x11, #(0x3ff - 450)
    b.ge 5f
    movz x12, #0x1430, lsl #48
    fmov d2, x12
    movz x12, #0x6bb0, lsl #48
    fmov d3, x12
    fmul d0, d0, d3
    fmul d1, d1, d3
5:  FCON d7, x12, 0x41a0000002000000 // SPLIT = 0x1p27 + 1
    LM_SQ d3, d4, d0                // hx, lx
    LM_SQ d5, d6, d1                // hy, ly
    fadd d6, d6, d4                 // ly + lx + hy + hx
    fadd d6, d6, d5
    fadd d6, d6, d3
    fsqrt d6, d6
    fmul d0, d2, d6
    fmov x0, d0
    ret

// ----------------------------------------------------------------------------
//  Hyperbolic functions (sinh.c cosh.c tanh.c __expo2.c asinh.c acosh.c
//  atanh.c)
// ----------------------------------------------------------------------------
// __expo2(x d0, sign d1) = exp(x - kln2) * (sign * 2^1021) * 2^1021 -> x0
lm_expo2:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    movz x9, #0x7fc0, lsl #48       // scale = 2^1021
    fmov d2, x9
    fmul d1, d1, d2                 // sign * scale
    str d1, [sp, #16]
    LA x9, _lm_misc_c
    ldr d2, [x9]                    // kln2
    fsub d0, d0, d2
    fmov x0, d0
    bl _m_exp
    fmov d0, x0
    ldr d1, [sp, #16]
    fmul d0, d0, d1
    movz x9, #0x7fc0, lsl #48
    fmov d2, x9
    fmul d0, d0, d2
    fmov x0, d0
    ldp x29, x30, [sp], #32
    ret

FN _m_sinh
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    str x0, [sp, #16]               // x
    fmov d1, #0.5                   // h
    tbz x0, #63, 1f
    fmov d1, #-0.5
1:  str d1, [sp, #24]
    and x0, x0, #0x7fffffffffffffff // |x|
    lsr x10, x0, #32                // w
    mov w11, #0x2e42
    movk w11, #0x4086, lsl #16
    cmp w10, w11
    b.hs 5f
    mov w11, #0x3e500000            // w < 0x3ff00000 - (26 << 20): x
    cmp w10, w11
    b.hs 2f
    ldr x0, [sp, #16]
    b 9f
2:  str w10, [sp, #32]
    bl _m_expm1
    fmov d0, x0                     // t
    ldr d1, [sp, #24]               // h
    ldr w10, [sp, #32]
    fmov d2, #1.0
    fadd d2, d0, d2                 // t + 1
    mov w11, #0x3ff00000
    cmp w10, w11
    b.hs 3f
    fadd d3, d0, d0                 // h*(2*t - t*t/(t+1))
    fmul d4, d0, d0
    fdiv d4, d4, d2
    fsub d3, d3, d4
    fmul d0, d1, d3
    fmov x0, d0
    b 9f
3:  fdiv d3, d0, d2                 // h*(t + t/(t+1))
    fadd d3, d0, d3
    fmul d0, d1, d3
    fmov x0, d0
    b 9f
5:  fmov d0, x0                     // __expo2(|x|, 2*h)
    fadd d1, d1, d1
    bl lm_expo2
9:  ldp x29, x30, [sp], #48
    ret

FN _m_cosh
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    and x0, x0, #0x7fffffffffffffff // |x|
    lsr x10, x0, #32                // w
    mov w11, #0x2e42
    movk w11, #0x3fe6, lsl #16
    cmp w10, w11
    b.hs 3f
    mov w11, #0x3e500000
    cmp w10, w11
    b.hs 2f
    movz x0, #0x3ff0, lsl #48       // 1
    b 9f
2:  bl _m_expm1                     // 1 + t*t/(2*(1+t))
    fmov d0, x0
    fmov d1, #1.0
    fmul d2, d0, d0
    fadd d3, d1, d0
    fadd d3, d3, d3
    fdiv d2, d2, d3
    fadd d0, d1, d2
    fmov x0, d0
    b 9f
3:  mov w11, #0x2e42
    movk w11, #0x4086, lsl #16
    cmp w10, w11
    b.hs 4f
    bl _m_exp                       // 0.5*(t + 1/t)
    fmov d0, x0
    fmov d1, #1.0
    fdiv d1, d1, d0
    fadd d0, d0, d1
    fmov d1, #0.5
    fmul d0, d1, d0
    fmov x0, d0
    b 9f
4:  fmov d0, x0                     // __expo2(x, 1.0)
    fmov d1, #1.0
    bl lm_expo2
9:  ldp x29, x30, [sp], #32
    ret

FN _m_tanh
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    lsr x9, x0, #63
    str x9, [sp, #16]               // sign
    and x0, x0, #0x7fffffffffffffff // x = |x|
    fmov d0, x0
    lsr x10, x0, #32                // w
    mov w11, #0x93ea
    movk w11, #0x3fe1, lsl #16
    cmp w10, w11
    b.ls 3f
    mov w11, #0x40340000
    cmp w10, w11
    b.ls 2f
    movi d1, #0                     // |x| > 20 or nan: 1 - 0/x
    fdiv d1, d1, d0
    fmov d2, #1.0
    fsub d0, d2, d1
    b 8f
2:  fadd d0, d0, d0                 // t = expm1(2x); 1 - 2/(t+2)
    fmov x0, d0
    bl _m_expm1
    fmov d0, x0
    fmov d1, #2.0
    fadd d2, d0, d1
    fdiv d2, d1, d2
    fmov d1, #1.0
    fsub d0, d1, d2
    b 8f
3:  mov w11, #0x58ae
    movk w11, #0x3fd0, lsl #16
    cmp w10, w11
    b.ls 4f
    fadd d0, d0, d0                 // t = expm1(2x); t/(t+2)
    fmov x0, d0
    bl _m_expm1
    fmov d0, x0
    fmov d1, #2.0
    fadd d1, d0, d1
    fdiv d0, d0, d1
    b 8f
4:  mov w11, #0x00100000
    cmp w10, w11
    b.lo 8f                         // subnormal: x
    fmov d1, #-2.0                  // t = expm1(-2x); -t/(t+2)
    fmul d0, d1, d0
    fmov x0, d0
    bl _m_expm1
    fmov d0, x0
    fmov d1, #2.0
    fadd d1, d0, d1
    fneg d0, d0
    fdiv d0, d0, d1
8:  ldr x9, [sp, #16]
    cbz x9, 9f
    fneg d0, d0
9:  fmov x0, d0
    ldp x29, x30, [sp], #32
    ret

FN _m_asinh
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    lsr x9, x0, #63
    str x9, [sp, #16]               // s
    ubfx x10, x0, #52, #11          // e
    and x0, x0, #0x7fffffffffffffff // x = |x|
    fmov d0, x0
    cmp x10, #(0x3ff + 26)
    b.lo 2f
    bl _m_log                       // log(x) + ln2
    fmov d0, x0
    LA x9, _lm_misc_c
    ldr d1, [x9, #8]
    fadd d0, d0, d1
    b 8f
2:  cmp x10, #(0x3ff + 1)
    b.lo 3f
    fmul d1, d0, d0                 // log(2*x + 1/(sqrt(x*x+1)+x))
    fmov d2, #1.0
    fadd d1, d1, d2
    fsqrt d1, d1
    fadd d1, d1, d0
    fdiv d1, d2, d1
    fadd d3, d0, d0
    fadd d0, d3, d1
    fmov x0, d0
    bl _m_log
    fmov d0, x0
    b 8f
3:  cmp x10, #(0x3ff - 26)
    b.lo 8f                         // tiny: x
    fmul d1, d0, d0                 // log1p(x + x*x/(sqrt(x*x+1)+1))
    fmov d2, #1.0
    fadd d3, d1, d2
    fsqrt d3, d3
    fadd d3, d3, d2
    fdiv d1, d1, d3
    fadd d0, d0, d1
    fmov x0, d0
    bl _m_log1p
    fmov d0, x0
8:  ldr x9, [sp, #16]
    cbz x9, 9f
    fneg d0, d0
9:  fmov x0, d0
    ldp x29, x30, [sp], #32
    ret

FN _m_acosh
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    ubfx x10, x0, #52, #11          // e
    fmov d0, x0
    cmp x10, #(0x3ff + 1)
    b.hs 2f
    fmov d1, #1.0                   // log1p(x-1 + sqrt((x-1)*(x-1)+2*(x-1)))
    fsub d1, d0, d1
    fmul d2, d1, d1
    fadd d3, d1, d1
    fadd d2, d2, d3
    LM_SQRT d2, d2
    fadd d0, d1, d2
    fmov x0, d0
    bl _m_log1p
    b 9f
2:  cmp x10, #(0x3ff + 26)
    b.hs 3f
    fmul d1, d0, d0                 // log(2*x - 1/(x+sqrt(x*x-1)))
    fmov d2, #1.0
    fsub d1, d1, d2
    LM_SQRT d1, d1
    fadd d1, d0, d1
    fdiv d1, d2, d1
    fadd d3, d0, d0
    fsub d0, d3, d1
    fmov x0, d0
    bl _m_log
    b 9f
3:  bl _m_log                       // log(x) + ln2
    fmov d0, x0
    LA x9, _lm_misc_c
    ldr d1, [x9, #8]
    fadd d0, d0, d1
    fmov x0, d0
9:  ldp x29, x30, [sp], #32
    ret

FN _m_atanh
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    lsr x9, x0, #63
    str x9, [sp, #16]               // s
    ubfx x10, x0, #52, #11          // e
    and x0, x0, #0x7fffffffffffffff // y = |x|
    fmov d0, x0
    fmov d1, #1.0
    cmp x10, #(0x3ff - 1)
    b.hs 3f
    cmp x10, #(0x3ff - 32)
    b.lo 8f                         // tiny: y
    fadd d2, d0, d0                 // 0.5*log1p(2*y + 2*y*y/(1-y))
    fmul d3, d2, d0
    fsub d4, d1, d0
    fdiv d3, d3, d4
    fadd d0, d2, d3
    b 4f
3:  fsub d2, d1, d0                 // 0.5*log1p(2*(y/(1-y)))
    fdiv d3, d0, d2
    LM_FIXNAN d3, d0, d2            // inf/-inf
    fmov d2, d3
    fadd d0, d2, d2
4:  fmov x0, d0
    bl _m_log1p
    fmov d0, x0
    fmov d1, #0.5
    fmul d0, d1, d0
8:  ldr x9, [sp, #16]
    cbz x9, 9f
    fneg d0, d0
9:  fmov x0, d0
    ldp x29, x30, [sp], #32
    ret

// ---------------------------------------------------------------------------
//  Trigonometry: sin cos tan asin acos atan atan2 (musl sin.c cos.c tan.c
//  asin.c acos.c atan.c atan2.c with the kernels __sin __cos __tan
//  __rem_pio2 __rem_pio2_large and scalbn).
// ---------------------------------------------------------------------------

// x0 = the NaN of C's (x-x)-based invalid result: x quieted if x is a NaN,
// else x86's default NaN (clobbers x14, x15)
.macro LTR_INVAL
    lsl x14, x0, #1
    movz x15, #0xffe0, lsl #48
    cmp x14, x15
    orr x14, x0, #0x0008000000000000
    LM_NAN x15
    csel x0, x14, x15, hi
.endm

// out = asin.c R(z) (x9 = _lm_asin_c; clobbers d2-d4; out may be z)
.macro LTR_R z, out
    ldr d2, [x9, #56]               // pS5
    fmul d2, \z, d2
    ldr d3, [x9, #48]               // pS4
    fadd d2, d3, d2
    fmul d2, \z, d2
    ldr d3, [x9, #40]               // pS3
    fadd d2, d3, d2
    fmul d2, \z, d2
    ldr d3, [x9, #32]               // pS2
    fadd d2, d3, d2
    fmul d2, \z, d2
    ldr d3, [x9, #24]               // pS1
    fadd d2, d3, d2
    fmul d2, \z, d2
    ldr d3, [x9, #16]               // pS0
    fadd d2, d3, d2
    fmul d2, \z, d2                 // p
    ldr d3, [x9, #88]               // qS4
    fmul d3, \z, d3
    ldr d4, [x9, #80]               // qS3
    fadd d3, d4, d3
    fmul d3, \z, d3
    ldr d4, [x9, #72]               // qS2
    fadd d3, d4, d3
    fmul d3, \z, d3
    ldr d4, [x9, #64]               // qS1
    fadd d3, d4, d3
    fmul d3, \z, d3
    fmov d4, #1.0
    fadd d3, d4, d3                 // q
    fdiv \out, d2, d3
.endm

// d0 = sum_{j=0..jx} x[j]*f[jx+i-j] (rem_pio2_large; i = w11, jx = w21,
// x = x19, f = x27; clobbers w12, w13, d1, d2)
.macro LTR_QDOT
    movi d0, #0
    mov w12, #0
Lqd\@:
    cmp w12, w21
    b.gt Lqe\@
    ldr d1, [x19, w12, sxtw #3]
    add w13, w21, w11
    sub w13, w13, w12
    ldr d2, [x27, w13, sxtw #3]
    fmul d1, d1, d2
    fadd d0, d0, d1
    add w12, w12, #1
    b Lqd\@
Lqe\@:
.endm

// d0 = __sin(x = d0, y = d1, iy = w0) (clobbers d2-d7, x9)
    SECTION_TEXT
    .p2align 2
lm_ksin:
    LA x9, _lm_sin_c
    fmul d2, d0, d0                 // z
    fmul d3, d2, d2                 // w
    ldr d4, [x9, #24]               // S4
    fmul d4, d2, d4
    ldr d5, [x9, #16]               // S3
    fadd d4, d5, d4
    fmul d4, d2, d4
    ldr d5, [x9, #8]                // S2
    fadd d4, d5, d4
    ldr d5, [x9, #40]               // S6
    fmul d5, d2, d5
    ldr d6, [x9, #32]               // S5
    fadd d5, d6, d5
    fmul d6, d2, d3                 // z*w
    fmul d5, d6, d5
    fadd d4, d4, d5                 // r
    fmul d5, d2, d0                 // v
    ldr d6, [x9]                    // S1
    cbnz w0, 1f
    fmul d7, d2, d4                 // x + v*(S1 + z*r)
    fadd d7, d6, d7
    fmul d7, d5, d7
    fadd d0, d0, d7
    ret
1:  fmov d7, #0.5                   // x - ((z*(0.5*y - v*r) - y) - v*S1)
    fmul d7, d7, d1
    fmul d3, d5, d4
    fsub d7, d7, d3
    fmul d7, d2, d7
    fsub d7, d7, d1
    fmul d3, d5, d6
    fsub d7, d7, d3
    fsub d0, d0, d7
    ret

// d0 = __cos(x = d0, y = d1) (clobbers d2-d7, x9)
    .p2align 2
lm_kcos:
    LA x9, _lm_cos_c
    fmul d2, d0, d0                 // z
    fmul d3, d2, d2                 // w
    ldr d4, [x9, #16]               // z*(C1+z*(C2+z*C3))
    fmul d4, d2, d4
    ldr d5, [x9, #8]
    fadd d4, d5, d4
    fmul d4, d2, d4
    ldr d5, [x9]
    fadd d4, d5, d4
    fmul d4, d2, d4
    ldr d5, [x9, #40]               // C4+z*(C5+z*C6)
    fmul d5, d2, d5
    ldr d6, [x9, #32]
    fadd d5, d6, d5
    fmul d5, d2, d5
    ldr d6, [x9, #24]
    fadd d5, d6, d5
    fmul d6, d3, d3                 // w*w
    fmul d5, d6, d5
    fadd d4, d4, d5                 // r
    fmov d5, #0.5
    fmul d5, d5, d2                 // hz
    fmov d6, #1.0
    fsub d7, d6, d5                 // w = 1-hz
    fsub d6, d6, d7                 // (1-w)-hz
    fsub d6, d6, d5
    fmul d4, d2, d4                 // z*r-x*y
    fmul d3, d0, d1
    fsub d4, d4, d3
    fadd d6, d6, d4
    fadd d0, d7, d6
    ret

// d0 = __tan(x = d0, y = d1, odd = w0) (clobbers d1-d7, d16-d18, x9-x13)
    .p2align 2
lm_ktan:
    LA x9, _lm_tan_c
    fmov x10, d0
    lsr x10, x10, #32               // hx
    and w11, w10, #0x7fffffff
    movz w12, #0x3fe5, lsl #16
    movk w12, #0x9428
    cmp w11, w12
    cset w13, hs                    // big: |x| >= 0.6744
    b.lo 1f
    tbz w10, #31, 2f
    fneg d0, d0
    fneg d1, d1
2:  ldr d2, [x9, #104]              // x = (pio4 - x) + (pio4lo - y)
    fsub d2, d2, d0
    ldr d3, [x9, #112]
    fsub d3, d3, d1
    fadd d0, d2, d3
    movi d1, #0
1:  fmul d2, d0, d0                 // z
    fmul d3, d2, d2                 // w
    ldr d4, [x9, #88]               // r = T1+w*(T3+w*(T5+w*(T7+w*(T9+w*T11))))
    fmul d4, d3, d4
    ldr d5, [x9, #72]
    fadd d4, d5, d4
    fmul d4, d3, d4
    ldr d5, [x9, #56]
    fadd d4, d5, d4
    fmul d4, d3, d4
    ldr d5, [x9, #40]
    fadd d4, d5, d4
    fmul d4, d3, d4
    ldr d5, [x9, #24]
    fadd d4, d5, d4
    fmul d4, d3, d4
    ldr d5, [x9, #8]
    fadd d4, d5, d4
    ldr d5, [x9, #96]               // v = z*(T2+w*(T4+w*(T6+w*(T8+w*(T10+w*T12)))))
    fmul d5, d3, d5
    ldr d6, [x9, #80]
    fadd d5, d6, d5
    fmul d5, d3, d5
    ldr d6, [x9, #64]
    fadd d5, d6, d5
    fmul d5, d3, d5
    ldr d6, [x9, #48]
    fadd d5, d6, d5
    fmul d5, d3, d5
    ldr d6, [x9, #32]
    fadd d5, d6, d5
    fmul d5, d3, d5
    ldr d6, [x9, #16]
    fadd d5, d6, d5
    fmul d5, d2, d5
    fmul d6, d2, d0                 // s = z*x
    fadd d4, d4, d5                 // r = y + z*(s*(r+v) + y) + s*T0
    fmul d4, d6, d4
    fadd d4, d4, d1
    fmul d4, d2, d4
    fadd d4, d1, d4
    ldr d7, [x9]
    fmul d7, d6, d7
    fadd d4, d4, d7                 // r
    fadd d5, d0, d4                 // w = x + r
    cbz w13, 3f
    mov w12, #1                     // s = 1 - 2*odd
    sub w12, w12, w0, lsl #1
    scvtf d6, w12
    fmul d7, d5, d5                 // v = s - 2.0*(x + (r - w*w/(w+s)))
    fadd d16, d5, d6
    fdiv d7, d7, d16
    fsub d7, d4, d7
    fadd d7, d0, d7
    fadd d7, d7, d7
    fsub d0, d6, d7
    tbz w10, #31, 4f
    fneg d0, d0
4:  ret
3:  cbnz w0, 5f
    fmov d0, d5
    ret
5:  fmov x11, d5                    // w0 = w with the low word cleared
    and x11, x11, #0xffffffff00000000
    fmov d16, x11
    fsub d17, d16, d0               // v = r - (w0 - x)
    fsub d17, d4, d17
    fmov d18, #-1.0                 // a = -1.0/w
    fdiv d18, d18, d5
    fmov x11, d18                   // a0
    and x11, x11, #0xffffffff00000000
    fmov d7, x11
    fmul d2, d7, d16                // a0 + a*(1.0 + a0*w0 + a0*v)
    fmov d3, #1.0
    fadd d2, d3, d2
    fmul d3, d7, d17
    fadd d2, d2, d3
    fmul d2, d18, d2
    fadd d0, d7, d2
    ret

// d0 = scalbn(d0, w0) (clobbers x9, x10, d1)
    .p2align 2
lm_scalbn:
    mov w10, #1023
    cmp w0, w10
    b.le 2f
    movz x9, #0x7fe0, lsl #48       // 0x1p1023
    fmov d1, x9
    fmul d0, d0, d1
    sub w0, w0, w10
    cmp w0, w10
    b.le 4f
    fmul d0, d0, d1
    sub w0, w0, w10
    cmp w0, w10
    csel w0, w10, w0, gt
    b 4f
2:  mov w10, #-1022
    cmp w0, w10
    b.ge 4f
    movz x9, #0x0360, lsl #48       // 0x1p-1022 * 0x1p53
    fmov d1, x9
    fmul d0, d0, d1
    add w0, w0, #969
    cmp w0, w10
    b.ge 4f
    fmul d0, d0, d1
    add w0, w0, #969
    cmp w0, w10
    csel w0, w10, w0, lt
4:  add w9, w0, #1023
    lsl x9, x9, #52
    fmov d1, x9
    fmul d0, d0, d1
    ret

// n = w0, y0 = d0, y1 = d1: __rem_pio2(x = d0) for finite x
// (clobbers x9-x15, d2-d7, d16-d18; the large path calls lm_rem_pio2_large)
    .p2align 2
lm_rem_pio2:
    fmov x9, d0
    lsr x10, x9, #63                // sign
    ubfx x11, x9, #32, #31          // ix
    LA x12, _lm_rem_pio2_c
    movz w13, #0x400f, lsl #16
    movk w13, #0x6a7a
    cmp w11, w13
    b.hi 2f                         // |x| ~> 5pi/4
    and w14, w11, #0xfffff
    movz w15, #0x9, lsl #16
    movk w15, #0x21fb
    cmp w14, w15
    b.eq 40f                        // |x| ~= pi/2 or 2pi/2: medium
    mov w14, #1
    movz w13, #0x4002, lsl #16
    movk w13, #0xd97c
    cmp w11, w13
    b.ls 30f
    mov w14, #2
    b 30f
2:  movz w13, #0x401c, lsl #16
    movk w13, #0x463b
    cmp w11, w13
    b.hi 25f
    movz w13, #0x4015, lsl #16
    movk w13, #0xfdbc
    cmp w11, w13
    b.hi 21f
    movz w13, #0x4012, lsl #16
    movk w13, #0xd97c
    cmp w11, w13
    b.eq 40f                        // |x| ~= 3pi/2
    mov w14, #3
    b 30f
21: movz w13, #0x4019, lsl #16
    movk w13, #0x21fb
    cmp w11, w13
    b.eq 40f                        // |x| ~= 4pi/2
    mov w14, #4
    b 30f
25: movz w13, #0x4139, lsl #16
    movk w13, #0x21fb
    cmp w11, w13
    b.hs 50f
    b 40f
30: scvtf d2, w14                   // k*pio2_1, k*pio2_1t (k = 1..4)
    ldr d3, [x12, #24]
    fmul d3, d2, d3
    ldr d4, [x12, #32]
    fmul d4, d2, d4
    cbnz x10, 31f
    fsub d5, d0, d3                 // z
    fsub d0, d5, d4
    fsub d1, d5, d0
    fsub d1, d1, d4
    mov w0, w14
    ret
31: fadd d5, d0, d3
    fadd d0, d5, d4
    fsub d1, d5, d0
    fadd d1, d1, d4
    neg w0, w14
    ret
40: ldr d2, [x12, #16]              // medium: fn = x*invpio2 + toint - toint
    fmul d2, d0, d2
    ldr d3, [x12]
    fadd d2, d2, d3
    fsub d2, d2, d3
    fcvtzs w0, d2                   // n
    ldr d3, [x12, #24]              // pio2_1
    ldr d4, [x12, #32]              // pio2_1t
    fmul d5, d2, d3
    fsub d5, d0, d5                 // r
    fmul d6, d2, d4                 // w
    fsub d7, d5, d6
    ldr d16, [x12, #8]              // pio4
    fneg d17, d16
    fcmp d7, d17
    b.mi 41f
    fcmp d7, d16
    b.gt 42f
    b 43f
41: sub w0, w0, #1
    fmov d17, #1.0
    fsub d2, d2, d17
    b 44f
42: add w0, w0, #1
    fmov d17, #1.0
    fadd d2, d2, d17
44: fmul d5, d2, d3
    fsub d5, d0, d5
    fmul d6, d2, d4
43: fsub d7, d5, d6                 // y0
    lsr w14, w11, #20               // ex
    fmov x13, d7
    ubfx x13, x13, #52, #11         // ey
    sub w15, w14, w13
    cmp w15, #16
    b.le 45f
    fmov d16, d5                    // 2nd round: t = r
    ldr d17, [x12, #40]             // pio2_2
    fmul d6, d2, d17
    fsub d5, d16, d6
    ldr d17, [x12, #48]             // pio2_2t
    fmul d17, d2, d17
    fsub d18, d16, d5
    fsub d18, d18, d6
    fsub d6, d17, d18
    fsub d7, d5, d6
    fmov x13, d7
    ubfx x13, x13, #52, #11
    sub w15, w14, w13
    cmp w15, #49
    b.le 45f
    fmov d16, d5                    // 3rd round
    ldr d17, [x12, #56]             // pio2_3
    fmul d6, d2, d17
    fsub d5, d16, d6
    ldr d17, [x12, #64]             // pio2_3t
    fmul d17, d2, d17
    fsub d18, d16, d5
    fsub d18, d18, d6
    fsub d6, d17, d18
    fsub d7, d5, d6
45: fsub d1, d5, d7                 // y1 = (r - y0) - w
    fsub d1, d1, d6
    fmov d0, d7
    ret
50: stp x29, x30, [sp, #-64]!       // large: [16] sign [24..40] tx [48..56] ty
    mov x29, sp
    str x10, [sp, #16]
    and x13, x9, #0x000fffffffffffff
    movz x14, #0x4160, lsl #48      // z = scalbn(|x|, -ilogb(x)+23)
    orr x13, x13, x14
    fmov d2, x13
    movz x14, #0x4170, lsl #48      // 0x1p24
    fmov d3, x14
    fcvtzs w15, d2
    scvtf d4, w15
    str d4, [sp, #24]
    fsub d2, d2, d4
    fmul d2, d2, d3
    fcvtzs w15, d2
    scvtf d4, w15
    str d4, [sp, #32]
    fsub d2, d2, d4
    fmul d2, d2, d3
    str d2, [sp, #40]
    mov w3, #3                      // nx: skip zero terms
    fcmp d2, #0.0
    b.ne 51f
    mov w3, #2
    fcmp d4, #0.0
    b.ne 51f
    mov w3, #1
51: add x0, sp, #24
    add x1, sp, #48
    lsr w2, w11, #20
    sub w2, w2, #(0x3ff + 23)
    bl lm_rem_pio2_large
    ldp d0, d1, [sp, #48]
    ldr x10, [sp, #16]
    cbz x10, 52f
    fneg d0, d0
    fneg d1, d1
    neg w0, w0
52: ldp x29, x30, [sp], #64
    ret

// n&7 = w0: __rem_pio2_large(x = x0, y = x1, e0 = w2, nx = w3, prec = 1)
// x19 x, x20 y, w21 jx, w22 jv, w23 q0, w24 jz, w25 n, w26 ih, x27 f[20],
// x16 q[20], x15 fq[20], x17 iq[20], x28 ipio2, d20 0x1p-24, d21 0x1p24
    .p2align 2
lm_rem_pio2_large:
    ENTER
    sub sp, sp, #576
    mov x19, x0
    mov x20, x1
    mov x27, sp
    add x16, x27, #160
    add x15, x27, #320
    add x17, x27, #480
    LA x28, _lm_ipio2
    movz x9, #0x3e70, lsl #48
    fmov d20, x9
    movz x9, #0x4170, lsl #48
    fmov d21, x9
    sub w21, w3, #1                 // jx
    sub w9, w2, #3                  // jv = (e0-3)/24, >= 0
    mov w10, #24
    sdiv w22, w9, w10
    cmp w22, #0
    csel w22, wzr, w22, lt
    add w9, w22, #1                 // q0 = e0-24*(jv+1)
    mul w9, w9, w10
    sub w23, w2, w9
    sub w9, w22, w21                // f[0..jx+jk] = ipio2[jv-jx ..]
    add w10, w21, #4
    mov w11, #0
1:  cmp w11, w10
    b.gt 2f
    movi d0, #0
    tbnz w9, #31, 11f
    ldr w12, [x28, w9, sxtw #2]
    scvtf d0, w12
11: str d0, [x27, w11, sxtw #3]
    add w11, w11, #1
    add w9, w9, #1
    b 1b
2:  mov w11, #0                     // q[0..jk]
3:  cmp w11, #4
    b.gt 4f
    LTR_QDOT
    str d0, [x16, w11, sxtw #3]
    add w11, w11, #1
    b 3b
4:  mov w24, #4                     // jz = jk
5:  ldr d0, [x16, w24, sxtw #3]     // recompute: distill q[] into iq[]
    mov w11, #0
    mov w12, w24
6:  cmp w12, #0
    b.le 7f
    fmul d1, d0, d20
    fcvtzs w13, d1
    scvtf d1, w13                   // fw
    fmul d2, d1, d21
    fsub d2, d0, d2
    fcvtzs w13, d2
    str w13, [x17, w11, sxtw #2]
    sub w14, w12, #1
    ldr d2, [x16, w14, sxtw #3]
    fadd d0, d2, d1
    add w11, w11, #1
    sub w12, w12, #1
    b 6b
7:  mov w0, w23                     // z = scalbn(z, q0)
    bl lm_scalbn
    fmov d1, #0.125                 // z -= 8.0*floor(z*0.125)
    fmul d1, d0, d1
    frintm d1, d1
    fmov d2, #8.0
    fmul d1, d2, d1
    fsub d0, d0, d1
    fcvtzs w25, d0                  // n
    scvtf d1, w25
    fsub d0, d0, d1
    mov w26, #0                     // ih
    sub w9, w24, #1
    cmp w23, #0
    b.lt 72f
    b.eq 71f
    ldr w10, [x17, w9, sxtw #2]     // q0 > 0
    mov w11, #24
    sub w11, w11, w23
    asr w12, w10, w11
    add w25, w25, w12
    lsl w12, w12, w11
    sub w10, w10, w12
    str w10, [x17, w9, sxtw #2]
    mov w11, #23
    sub w11, w11, w23
    asr w26, w10, w11
    b 73f
71: ldr w10, [x17, w9, sxtw #2]
    asr w26, w10, #23
    b 73f
72: fmov d1, #0.5
    fcmp d0, d1
    b.lt 73f
    mov w26, #2
73: cmp w26, #0
    b.le 8f
    add w25, w25, #1                // q > 0.5: 1-q
    mov w13, #0                     // carry
    mov w11, #0
9:  cmp w11, w24
    b.ge 10f
    ldr w10, [x17, w11, sxtw #2]
    cbnz w13, 91f
    cbz w10, 92f
    mov w13, #1
    mov w12, #0x1000000
    sub w10, w12, w10
    str w10, [x17, w11, sxtw #2]
    b 92f
91: mov w12, #0xffffff
    sub w10, w12, w10
    str w10, [x17, w11, sxtw #2]
92: add w11, w11, #1
    b 9b
10: sub w9, w24, #1
    ldr w10, [x17, w9, sxtw #2]
    cmp w23, #1
    b.ne 101f
    and w10, w10, #0x7fffff
101: cmp w23, #2
    b.ne 102f
    and w10, w10, #0x3fffff
102: str w10, [x17, w9, sxtw #2]
    cmp w26, #2
    b.ne 8f
    fmov d1, #1.0
    fsub d0, d1, d0
    cbz w13, 8f
    fmov d22, d0
    fmov d0, #1.0
    mov w0, w23
    bl lm_scalbn
    fsub d0, d22, d0
8:  fcmp d0, #0.0                   // recomputation needed?
    b.ne 20f
    mov w12, #0
    sub w11, w24, #1
81: cmp w11, #4
    b.lt 82f
    ldr w10, [x17, w11, sxtw #2]
    orr w12, w12, w10
    sub w11, w11, #1
    b 81b
82: cbnz w12, 20f
    mov w14, #1                     // k = terms needed
83: mov w10, #4
    sub w10, w10, w14
    ldr w10, [x17, w10, sxtw #2]
    cbnz w10, 84f
    add w14, w14, #1
    b 83b
84: add w11, w24, #1
    add w7, w24, w14
85: cmp w11, w7
    b.gt 86f
    add w10, w22, w11
    ldr w10, [x28, w10, sxtw #2]
    scvtf d1, w10
    add w12, w21, w11
    str d1, [x27, w12, sxtw #3]
    LTR_QDOT
    str d0, [x16, w11, sxtw #3]
    add w11, w11, #1
    b 85b
86: add w24, w24, w14
    b 5b
20: fcmp d0, #0.0                   // chop off zero terms
    b.ne 22f
    sub w24, w24, #1
    sub w23, w23, #24
21: ldr w10, [x17, w24, sxtw #2]
    cbnz w10, 25f
    sub w24, w24, #1
    sub w23, w23, #24
    b 21b
22: neg w0, w23                     // break z into 24-bit if necessary
    bl lm_scalbn
    fcmp d0, d21
    b.lt 23f
    fmul d1, d0, d20
    fcvtzs w10, d1
    scvtf d1, w10
    fmul d2, d1, d21
    fsub d2, d0, d2
    fcvtzs w11, d2
    str w11, [x17, w24, sxtw #2]
    add w24, w24, #1
    add w23, w23, #24
    str w10, [x17, w24, sxtw #2]
    b 25f
23: fcvtzs w10, d0
    str w10, [x17, w24, sxtw #2]
25: fmov d0, #1.0                   // q[i] = fw*iq[i], fw = scalbn(1.0, q0)
    mov w0, w23
    bl lm_scalbn
    mov w11, w24
26: tbnz w11, #31, 27f
    ldr w10, [x17, w11, sxtw #2]
    scvtf d1, w10
    fmul d1, d0, d1
    str d1, [x16, w11, sxtw #3]
    fmul d0, d0, d20
    sub w11, w11, #1
    b 26b
27: LA x6, _lm_PIo2                 // fq[jz-i] = sum PIo2[k]*q[i+k]
    mov w11, w24
28: tbnz w11, #31, 30f
    movi d0, #0
    mov w12, #0
    sub w13, w24, w11
29: cmp w12, #4
    b.gt 291f
    cmp w12, w13
    b.gt 291f
    ldr d1, [x6, w12, sxtw #3]
    add w14, w11, w12
    ldr d2, [x16, w14, sxtw #3]
    fmul d1, d1, d2
    fadd d0, d0, d1
    add w12, w12, #1
    b 29b
291: str d0, [x15, w13, sxtw #3]
    sub w11, w11, #1
    b 28b
30: movi d0, #0                     // prec 1: compress fq[] into y[]
    mov w11, w24
31: tbnz w11, #31, 32f
    ldr d1, [x15, w11, sxtw #3]
    fadd d0, d0, d1
    sub w11, w11, #1
    b 31b
32: fneg d2, d0
    cmp w26, #0
    fcsel d2, d0, d2, eq
    str d2, [x20]
    ldr d1, [x15]
    fsub d0, d1, d0
    mov w11, #1
33: cmp w11, w24
    b.gt 34f
    ldr d1, [x15, w11, sxtw #3]
    fadd d0, d0, d1
    add w11, w11, #1
    b 33b
34: fneg d2, d0
    cmp w26, #0
    fcsel d2, d0, d2, eq
    str d2, [x20, #8]
    and w0, w25, #7
    add sp, sp, #576
    LEAVE

// bits _m_sin(x)
FN _m_sin
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    fmov d0, x0
    lsr x9, x0, #32
    and w9, w9, #0x7fffffff
    movz w10, #0x3fe9, lsl #16
    movk w10, #0x21fb
    cmp w9, w10
    b.hi 2f
    movz w10, #0x3e50, lsl #16
    cmp w9, w10
    b.lo 9f                         // |x| < 2^-26: x
    movi d1, #0
    mov w0, #0
    bl lm_ksin
    b 8f
2:  lsr w10, w9, #20
    cmp w10, #0x7ff
    b.eq 7f
    bl lm_rem_pio2
    and w9, w0, #3
    mov w0, #1
    cmp w9, #1
    b.eq 3f
    cmp w9, #2
    b.eq 4f
    cmp w9, #3
    b.eq 5f
    bl lm_ksin
    b 8f
3:  bl lm_kcos
    b 8f
4:  bl lm_ksin
    fneg d0, d0
    b 8f
5:  bl lm_kcos
    fneg d0, d0
    b 8f
7:  LTR_INVAL                       // inf or NaN: x - x
    b 9f
8:  fmov x0, d0
9:  ldp x29, x30, [sp], #16
    ret

// bits _m_cos(x)
FN _m_cos
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    fmov d0, x0
    lsr x9, x0, #32
    and w9, w9, #0x7fffffff
    movz w10, #0x3fe9, lsl #16
    movk w10, #0x21fb
    cmp w9, w10
    b.hi 2f
    movz w10, #0x3e46, lsl #16
    movk w10, #0xa09e
    cmp w9, w10
    b.hs 1f
    movz x0, #0x3ff0, lsl #48       // |x| < 2^-27*sqrt(2): 1.0
    b 9f
1:  movi d1, #0
    bl lm_kcos
    b 8f
2:  lsr w10, w9, #20
    cmp w10, #0x7ff
    b.eq 7f
    bl lm_rem_pio2
    and w9, w0, #3
    mov w0, #1
    cmp w9, #1
    b.eq 3f
    cmp w9, #2
    b.eq 4f
    cmp w9, #3
    b.eq 5f
    bl lm_kcos
    b 8f
3:  bl lm_ksin
    fneg d0, d0
    b 8f
4:  bl lm_kcos
    fneg d0, d0
    b 8f
5:  bl lm_ksin
    b 8f
7:  LTR_INVAL
    b 9f
8:  fmov x0, d0
9:  ldp x29, x30, [sp], #16
    ret

// bits _m_tan(x)
FN _m_tan
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    fmov d0, x0
    lsr x9, x0, #32
    and w9, w9, #0x7fffffff
    movz w10, #0x3fe9, lsl #16
    movk w10, #0x21fb
    cmp w9, w10
    b.hi 2f
    movz w10, #0x3e40, lsl #16
    cmp w9, w10
    b.lo 9f                         // |x| < 2^-27: x
    movi d1, #0
    mov w0, #0
    bl lm_ktan
    b 8f
2:  lsr w10, w9, #20
    cmp w10, #0x7ff
    b.eq 7f
    bl lm_rem_pio2
    and w0, w0, #1
    bl lm_ktan
    b 8f
7:  LTR_INVAL
    b 9f
8:  fmov x0, d0
9:  ldp x29, x30, [sp], #16
    ret

// bits _m_asin(x)
FN _m_asin
    LA x9, _lm_asin_c
    lsr x10, x0, #32                // hx
    and w11, w10, #0x7fffffff       // ix
    fmov d0, x0
    movz w12, #0x3ff0, lsl #16
    cmp w11, w12
    b.lo 2f
    sub w13, w11, w12               // |x| >= 1 or NaN
    orr w13, w13, w0
    cbnz w13, 1f
    ldr d1, [x9]                    // x*pio2_hi + 0x1p-120
    fmul d0, d0, d1
    movz x12, #0x3870, lsl #48
    fmov d1, x12
    fadd d0, d0, d1
    fmov x0, d0
    ret
1:  LTR_INVAL                       // 0/(x-x)
    ret
2:  movz w12, #0x3fe0, lsl #16
    cmp w11, w12
    b.hs 3f
    movz w12, #0x3e50, lsl #16      // |x| < 0.5
    cmp w11, w12
    b.hs 21f
    movz w12, #0x10, lsl #16
    cmp w11, w12
    b.hs 9f                         // 2^-1022 <= |x| < 2^-26: x
21: fmul d1, d0, d0                 // x + x*R(x*x)
    LTR_R d1, d1
    fmul d1, d0, d1
    fadd d0, d0, d1
    fmov x0, d0
9:  ret
3:  fabs d1, d0                     // z = (1 - |x|)*0.5
    fmov d2, #1.0
    fsub d1, d2, d1
    fmov d2, #0.5
    fmul d16, d1, d2
    fsqrt d17, d16                  // s
    LTR_R d16, d18                  // r
    movz w12, #0x3fef, lsl #16
    movk w12, #0x3333
    cmp w11, w12
    b.lo 4f
    fmul d1, d17, d18               // pio2_hi-(2*(s+s*r)-pio2_lo)
    fadd d1, d17, d1
    fadd d1, d1, d1
    ldr d2, [x9, #8]
    fsub d1, d1, d2
    ldr d2, [x9]
    fsub d0, d2, d1
    b 5f
4:  fmov x12, d17                   // f = s, low word cleared
    and x12, x12, #0xffffffff00000000
    fmov d19, x12
    fmul d1, d19, d19               // c = (z-f*f)/(s+f)
    fsub d1, d16, d1
    fadd d2, d17, d19
    fdiv d20, d1, d2
    fmov d3, #2.0                   // 0.5*pio2_hi - (2*s*r - (pio2_lo-2*c) - (0.5*pio2_hi-2*f))
    fmul d1, d3, d17
    fmul d1, d1, d18
    fmul d2, d3, d20
    ldr d4, [x9, #8]
    fsub d2, d4, d2
    fsub d1, d1, d2
    ldr d4, [x9]
    fmov d5, #0.5
    fmul d4, d5, d4
    fmul d2, d3, d19
    fsub d2, d4, d2
    fsub d1, d1, d2
    fsub d0, d4, d1
5:  tbz w10, #31, 6f
    fneg d0, d0
6:  fmov x0, d0
    ret

// bits _m_acos(x)
FN _m_acos
    LA x9, _lm_asin_c
    lsr x10, x0, #32                // hx
    and w11, w10, #0x7fffffff       // ix
    fmov d0, x0
    movz w12, #0x3ff0, lsl #16
    cmp w11, w12
    b.lo 2f
    sub w13, w11, w12               // |x| >= 1 or NaN
    orr w13, w13, w0
    cbnz w13, 1f
    tbz w10, #31, 11f
    ldr d1, [x9]                    // acos(-1) = 2*pio2_hi + 0x1p-120
    fadd d1, d1, d1
    movz x12, #0x3870, lsl #48
    fmov d2, x12
    fadd d0, d1, d2
    fmov x0, d0
    ret
11: mov x0, #0
    ret
1:  LTR_INVAL
    ret
2:  movz w12, #0x3fe0, lsl #16
    cmp w11, w12
    b.hs 3f
    movz w12, #0x3c60, lsl #16      // |x| < 0.5
    cmp w11, w12
    b.hi 21f
    ldr d1, [x9]                    // pio2_hi + 0x1p-120
    movz x12, #0x3870, lsl #48
    fmov d2, x12
    fadd d0, d1, d2
    fmov x0, d0
    ret
21: fmul d1, d0, d0                 // pio2_hi - (x - (pio2_lo-x*R(x*x)))
    LTR_R d1, d1
    fmul d1, d0, d1
    ldr d2, [x9, #8]
    fsub d1, d2, d1
    fsub d1, d0, d1
    ldr d2, [x9]
    fsub d0, d2, d1
    fmov x0, d0
    ret
3:  tbz w10, #31, 4f
    fmov d1, #1.0                   // x < -0.5: z = (1.0+x)*0.5
    fadd d1, d1, d0
    fmov d2, #0.5
    fmul d16, d1, d2
    fsqrt d17, d16                  // s
    LTR_R d16, d18
    fmul d18, d18, d17              // w = R(z)*s-pio2_lo
    ldr d2, [x9, #8]
    fsub d18, d18, d2
    fadd d1, d17, d18               // 2*(pio2_hi - (s+w))
    ldr d2, [x9]
    fsub d1, d2, d1
    fadd d0, d1, d1
    fmov x0, d0
    ret
4:  fmov d1, #1.0                   // x > 0.5: z = (1.0-x)*0.5
    fsub d1, d1, d0
    fmov d2, #0.5
    fmul d16, d1, d2
    fsqrt d17, d16                  // s
    fmov x12, d17                   // df
    and x12, x12, #0xffffffff00000000
    fmov d19, x12
    fmul d1, d19, d19               // c = (z-df*df)/(s+df)
    fsub d1, d16, d1
    fadd d2, d17, d19
    fdiv d20, d1, d2
    LTR_R d16, d18
    fmul d18, d18, d17              // w = R(z)*s+c
    fadd d18, d18, d20
    fadd d1, d19, d18               // 2*(df+w)
    fadd d0, d1, d1
    fmov x0, d0
    ret

// bits _m_atan(x) (clobbers x9-x13, d0-d5 only: _m_atan2 relies on it)
FN _m_atan
    LA x9, _lm_atan_c
    lsr x10, x0, #32
    lsr w11, w10, #31               // sign
    and w10, w10, #0x7fffffff       // ix
    fmov d0, x0
    movz w12, #0x4410, lsl #16
    cmp w10, w12
    b.lo 1f
    lsl x12, x0, #1                 // |x| >= 2^66: NaN is returned as is
    movz x13, #0xffe0, lsl #48
    cmp x12, x13
    b.hi 9f
    ldr d0, [x9, #24]               // atanhi[3] + 0x1p-120
    movz x12, #0x3870, lsl #48
    fmov d1, x12
    fadd d0, d0, d1
    b 8f
1:  movz w12, #0x3fdc, lsl #16
    cmp w10, w12
    b.hs 2f
    movz w12, #0x3e40, lsl #16      // |x| < 0.4375
    cmp w10, w12
    b.lo 9f                         // |x| < 2^-27: x
    mov w13, #-1
    b 5f
2:  fabs d0, d0
    movz w12, #0x3ff3, lsl #16
    cmp w10, w12
    b.hs 3f
    movz w12, #0x3fe6, lsl #16
    cmp w10, w12
    b.hs 21f
    mov w13, #0                     // (2.0*x-1.0)/(2.0+x)
    fmov d1, #2.0
    fmul d1, d1, d0
    fmov d2, #1.0
    fsub d1, d1, d2
    fmov d2, #2.0
    fadd d2, d2, d0
    fdiv d0, d1, d2
    b 5f
21: mov w13, #1                     // (x-1.0)/(x+1.0)
    fmov d2, #1.0
    fsub d1, d0, d2
    fadd d2, d0, d2
    fdiv d0, d1, d2
    b 5f
3:  movz w12, #0x4003, lsl #16
    movk w12, #0x8000
    cmp w10, w12
    b.hs 31f
    mov w13, #2                     // (x-1.5)/(1.0+1.5*x)
    fmov d2, #1.5
    fsub d1, d0, d2
    fmul d2, d2, d0
    fmov d3, #1.0
    fadd d2, d3, d2
    fdiv d0, d1, d2
    b 5f
31: mov w13, #3                     // -1.0/x
    fmov d1, #-1.0
    fdiv d0, d1, d0
5:  fmul d1, d0, d0                 // z
    fmul d2, d1, d1                 // w
    ldr d3, [x9, #144]              // s1 = z*(aT0+w*(aT2+w*(aT4+w*(aT6+w*(aT8+w*aT10)))))
    fmul d3, d2, d3
    ldr d4, [x9, #128]
    fadd d3, d4, d3
    fmul d3, d2, d3
    ldr d4, [x9, #112]
    fadd d3, d4, d3
    fmul d3, d2, d3
    ldr d4, [x9, #96]
    fadd d3, d4, d3
    fmul d3, d2, d3
    ldr d4, [x9, #80]
    fadd d3, d4, d3
    fmul d3, d2, d3
    ldr d4, [x9, #64]
    fadd d3, d4, d3
    fmul d3, d1, d3
    ldr d4, [x9, #136]              // s2 = w*(aT1+w*(aT3+w*(aT5+w*(aT7+w*aT9))))
    fmul d4, d2, d4
    ldr d5, [x9, #120]
    fadd d4, d5, d4
    fmul d4, d2, d4
    ldr d5, [x9, #104]
    fadd d4, d5, d4
    fmul d4, d2, d4
    ldr d5, [x9, #88]
    fadd d4, d5, d4
    fmul d4, d2, d4
    ldr d5, [x9, #72]
    fadd d4, d5, d4
    fmul d4, d2, d4
    fadd d3, d3, d4                 // s1+s2
    fmul d3, d0, d3
    tbz w13, #31, 6f
    fsub d0, d0, d3                 // x - x*(s1+s2)
    fmov x0, d0
    ret
6:  add x12, x9, w13, uxtw #3       // atanhi[id] - (x*(s1+s2) - atanlo[id] - x)
    ldr d4, [x12, #32]
    fsub d3, d3, d4
    fsub d3, d3, d0
    ldr d4, [x12]
    fsub d0, d4, d3
8:  cbz w11, 81f
    fneg d0, d0
81: fmov x0, d0
9:  ret

// bits _m_atan2(y, x)
FN _m_atan2
    movz x13, #0xffe0, lsl #48      // a NaN: C's x+y gives y (PHP's build), else x
    lsl x12, x0, #1
    cmp x12, x13
    b.hi 1f
    lsl x12, x1, #1
    cmp x12, x13
    b.hi 2f
    b 3f
1:  orr x0, x0, #0x0008000000000000
    ret
2:  orr x0, x1, #0x0008000000000000
    ret
3:  stp x29, x30, [sp, #-16]!
    mov x29, sp
    lsr x10, x1, #32                // ix (lx = w1)
    lsr x11, x0, #32                // iy (ly = w0)
    movz w12, #0x3ff0, lsl #16
    sub w13, w10, w12
    orr w13, w13, w1
    cbnz w13, 4f
    bl _m_atan                      // x = 1.0: atan(y)
    b 99f
4:  lsr w14, w11, #31               // m = 2*sign(x)+sign(y)
    lsr w15, w10, #30
    and w15, w15, #2
    orr w14, w14, w15
    and w10, w10, #0x7fffffff
    and w11, w11, #0x7fffffff
    LA x9, _lm_atan2_c
    ldr d6, [x9]                    // pi
    orr w13, w11, w0
    cbnz w13, 5f
    cmp w14, #2                     // y = 0: y, y, pi, -pi
    b.lo 99f
    fmov d0, d6
    b.eq 98f
    fneg d0, d0
    b 98f
5:  orr w13, w10, w1
    cbnz w13, 6f
51: fmov d1, #0.5                   // +-pi/2
    fmul d0, d6, d1
    tbz w14, #0, 98f
    fneg d0, d0
    b 98f
6:  movz w12, #0x7ff0, lsl #16
    cmp w10, w12
    b.ne 7f
    cmp w11, w12                    // x = +-inf
    b.ne 65f
    fmov d1, #0.25                  // +-pi/4, +-3*pi/4
    fmul d0, d6, d1
    tbz w14, #1, 62f
    fmov d2, #3.0
    fmul d0, d6, d2
    fmul d0, d0, d1
62: tbz w14, #0, 98f
    fneg d0, d0
    b 98f
65: movi d0, #0                     // +-0, +-pi
    tbz w14, #1, 66f
    fmov d0, d6
66: tbz w14, #0, 98f
    fneg d0, d0
    b 98f
7:  movz w15, #0x400, lsl #16       // 64<<20
    add w13, w10, w15
    cmp w13, w11
    b.lo 51b                        // |y/x| > 2^64
    cmp w11, w12
    b.eq 51b                        // y = +-inf
    tbz w14, #1, 73f
    add w13, w11, w15
    cmp w13, w10
    b.hs 73f
    movi d0, #0                     // |y/x| < 2^-64, x < 0: z = 0
    b 74f
73: fmov d0, x0                     // z = atan(|y/x|)
    fmov d1, x1
    fdiv d0, d0, d1
    fabs d0, d0
    fmov x0, d0
    bl _m_atan
    fmov d0, x0
74: LA x9, _lm_atan2_c
    ldr d6, [x9]                    // pi
    ldr d7, [x9, #8]                // pi_lo
    cmp w14, #1
    b.lo 98f
    b.eq 75f
    fsub d1, d0, d7
    cmp w14, #2
    b.ne 76f
    fsub d0, d6, d1                 // pi - (z-pi_lo)
    b 98f
75: fneg d0, d0
    b 98f
76: fsub d0, d1, d6                 // (z-pi_lo) - pi
98: fmov x0, d0
99: ldp x29, x30, [sp], #16
    ret
