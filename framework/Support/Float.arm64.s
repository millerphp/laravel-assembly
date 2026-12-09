// ============================================================================
//  Float — IEEE-754 binary64 with PHP 8.5 semantics (AArch64).
//  Contract: framework/View/ENGINE.md ("Floats").
//
//  A double travels as its raw bits in a general register (V_FLOAT a = bits).
//  The d registers are scratch only here (d0-d7, d16-d31; the callee-saved
//  d8-d15 are never touched).
//
//  Everything is exact, on big integers with 32-bit limbs:
//    _flt_dtoa    the exact decimal expansion of the double, then rounded
//                 half-even on the exact value (zend_dtoa modes 2 and 3), or
//                 the shortest digits inside the rounding interval, nearest
//                 to the value (mode 0, serialize_precision = -1);
//    _flt_strtod  correctly rounded (half-even) decimal -> double, the
//                 zend_strtod grammar (no hex);
//    _flt_pow     musl's pow() (Libm.arm64.s), as PHP links it.
//  Not reentrant: the big integers and digit buffers are static.
// ============================================================================
.include "laravel.inc"

.equ BIG_CAP,  400                  /* u32 limbs (12800 bits) */
.equ BIG_SIZE, 8 + 4 * BIG_CAP      /* [count u64][limbs] */
.equ FW,       864                  /* aligned width of the shortest search */
.equ DBUF,     880                  /* digit buffers */
.equ MAXD,     800                  /* significant digits _flt_strtod keeps */
.equ PADBUF,   720                  /* conv_fp digits (318 + 309 + slack) */

.macro MOV64 reg, val
    movz \reg, #((\val) & 0xffff)
    movk \reg, #(((\val) >> 16) & 0xffff), lsl #16
    movk \reg, #(((\val) >> 32) & 0xffff), lsl #32
    movk \reg, #(((\val) >> 48) & 0xffff), lsl #48
.endm

// w9 = byte at x19[x21], or 0 past x20 (the strtod / scan cursor)
.macro CH
    mov w9, #0
    cmp x21, x20
    b.hs Lch\@
    ldrb w9, [x19, x21]
Lch\@:
.endm


SECTION_CONST
.p2align 3
fl_p10dbl:                          // 1e0 .. 1e22, exact
    .quad 0x3ff0000000000000, 0x4024000000000000, 0x4059000000000000
    .quad 0x408f400000000000, 0x40c3880000000000, 0x40f86a0000000000
    .quad 0x412e848000000000, 0x416312d000000000, 0x4197d78400000000
    .quad 0x41cdcd6500000000, 0x4202a05f20000000, 0x42374876e8000000
    .quad 0x426d1a94a2000000, 0x42a2309ce5400000, 0x42d6bcc41e900000
    .quad 0x430c6bf526340000, 0x4341c37937e08000, 0x4376345785d8a000
    .quad 0x43abc16d674ec800, 0x43e158e460913d00, 0x4415af1d78b58c40
    .quad 0x444b1ae4d6e2ef50, 0x4480f0cf064dd592
fl_pow5tab:                         // 5^0 .. 5^27
    .quad 1, 5, 25, 125, 625, 3125, 15625, 78125, 390625, 1953125
    .quad 9765625, 48828125, 244140625, 1220703125, 6103515625
    .quad 30517578125, 152587890625, 762939453125, 3814697265625
    .quad 19073486328125, 95367431640625, 476837158203125
    .quad 2384185791015625, 11920928955078125, 59604644775390625
    .quad 298023223876953125, 1490116119384765625, 7450580596923828125
fl_pow10tab:                        // 10^0 .. 10^19
    .quad 1, 10, 100, 1000, 10000, 100000, 1000000, 10000000, 100000000
    .quad 1000000000, 10000000000, 100000000000, 1000000000000
    .quad 10000000000000, 100000000000000, 1000000000000000
    .quad 10000000000000000, 100000000000000000, 1000000000000000000
    .quad 0x8AC7230489E80000
fl_longmin: .ascii "9223372036854775808"
fl_one:     .ascii "1"
fl_inf:     .ascii "-INF"
fl_nan:     .ascii "NAN"

SECTION_TEXT
.p2align 2

// ============================================================================
//  Big integers: [count][u32 limbs, little-endian], always trimmed
// ============================================================================

// void fb_set(B, v) — leaf
fb_set:
    str w1, [x0, #8]
    lsr x9, x1, #32
    str w9, [x0, #12]
    mov x10, #2
    cbnz x9, 1f
    cmp x1, #0
    cset x10, ne
1:  str x10, [x0]
    ret

// u64 fb_low64(B) — leaf; the value of a big integer below 2^64
fb_low64:
    ldr x9, [x0]
    mov x10, #0
    cbz x9, 2f
    ldr w10, [x0, #8]
    cmp x9, #1
    b.eq 2f
    ldr w11, [x0, #12]
    orr x10, x10, x11, lsl #32
2:  mov x0, x10
    ret

// void fb_copy(dst, src) — leaf
fb_copy:
    ldr x9, [x1]
    str x9, [x0]
    add x10, x0, #8
    add x11, x1, #8
1:  cbz x9, 2f
    ldr w12, [x11], #4
    str w12, [x10], #4
    sub x9, x9, #1
    b 1b
2:  ret

// void fb_trim(B) — leaf; drop zero top limbs
fb_trim:
    ldr x9, [x0]
    add x10, x0, #8
1:  cbz x9, 2f
    sub x11, x9, #1
    ldr w12, [x10, x11, lsl #2]
    cbnz w12, 2f
    mov x9, x11
    b 1b
2:  str x9, [x0]
    ret

// void fb_muladd(B, m, a) — leaf; B = B * m + a (m != 0 unless B = 0)
fb_muladd:
    ldr x9, [x0]
    add x10, x0, #8
    mov x11, x2                     // carry
    mov x12, #0
1:  cmp x12, x9
    b.hs 2f
    ldr w13, [x10, x12, lsl #2]
    mul x14, x13, x1
    umulh x15, x13, x1
    adds x14, x14, x11
    adc x15, x15, xzr
    str w14, [x10, x12, lsl #2]
    extr x11, x15, x14, #32         // (hi:lo) >> 32
    add x12, x12, #1
    b 1b
2:  cbz x11, 3f
    str w11, [x10, x12, lsl #2]
    add x12, x12, #1
    lsr x11, x11, #32
    b 2b
3:  str x12, [x0]
    ret

// int fb_bitlen(B) — leaf
fb_bitlen:
    ldr x9, [x0]
    cbz x9, 1f
    sub x10, x9, #1
    add x11, x0, #8
    ldr w12, [x11, x10, lsl #2]
    clz w12, w12
    lsl x0, x9, #5
    sub x0, x0, x12
    ret
1:  mov x0, #0
    ret

// void fb_shl(B, s) — leaf; B <<= s bits
fb_shl:
    ldr x9, [x0]
    cbz x9, 9f
    cbz x1, 9f
    lsr x10, x1, #5                 // whole limbs
    and x11, x1, #31                // bits
    mov x12, #32
    sub x12, x12, x11
    add x13, x0, #8
    mov x14, x9                     // i = n .. 0
1:  mov x15, #0
    cmp x14, x9
    b.hs 2f
    ldr w15, [x13, x14, lsl #2]
2:  mov x16, #0
    cbz x14, 3f
    sub x17, x14, #1
    ldr w16, [x13, x17, lsl #2]
3:  lsl x15, x15, x11
    lsr x16, x16, x12               // a u32 shifted by 32 is 0
    orr x15, x15, x16
    add x17, x14, x10
    str w15, [x13, x17, lsl #2]
    cbz x14, 4f
    sub x14, x14, #1
    b 1b
4:  mov x14, #0
5:  cmp x14, x10
    b.hs 6f
    str wzr, [x13, x14, lsl #2]
    add x14, x14, #1
    b 5b
6:  add x9, x9, x10
    add x9, x9, #1
    str x9, [x0]
    b fb_trim
9:  ret

// void fb_shr(B, s) — leaf; B >>= s bits (truncating)
fb_shr:
    ldr x9, [x0]
    lsr x10, x1, #5
    and x11, x1, #31
    cmp x10, x9
    b.lo 1f
    str xzr, [x0]
    ret
1:  mov x12, #32
    sub x12, x12, x11
    add x13, x0, #8
    sub x9, x9, x10                 // new count
    mov x14, #0
2:  cmp x14, x9
    b.hs 4f
    add x15, x14, x10
    ldr w16, [x13, x15, lsl #2]
    add x15, x15, #1
    mov x17, #0
    add x7, x9, x10
    cmp x15, x7
    b.hs 3f
    ldr w17, [x13, x15, lsl #2]
3:  lsr x16, x16, x11
    lsl x17, x17, x12               // for 0 bits: hi << 32 leaves no low bits
    orr x16, x16, x17
    str w16, [x13, x14, lsl #2]
    add x14, x14, #1
    b 2b
4:  str x9, [x0]
    b fb_trim

// void fb_shr1(B) — leaf
fb_shr1:
    mov x1, #1
    b fb_shr

// int fb_cmp(A, B) — leaf; -1 / 0 / 1
fb_cmp:
    ldr x9, [x0]
    ldr x10, [x1]
    cmp x9, x10
    b.ne 8f
    add x11, x0, #8
    add x12, x1, #8
1:  cbz x9, 7f
    sub x9, x9, #1
    ldr w13, [x11, x9, lsl #2]
    ldr w14, [x12, x9, lsl #2]
    cmp w13, w14
    b.eq 1b
8:  cset x0, hi
    csinv x0, x0, xzr, hs
    ret
7:  mov x0, #0
    ret

// void fb_sub(A, B) — leaf; A -= B (A >= B)
fb_sub:
    ldr x9, [x0]
    ldr x10, [x1]
    add x11, x0, #8
    add x12, x1, #8
    mov x13, #0
    mov x14, #0                     // borrow
1:  cmp x13, x9
    b.hs 3f
    ldr w15, [x11, x13, lsl #2]
    mov x16, #0
    cmp x13, x10
    b.hs 2f
    ldr w16, [x12, x13, lsl #2]
2:  sub x15, x15, x16
    sub x15, x15, x14
    lsr x14, x15, #63
    str w15, [x11, x13, lsl #2]
    add x13, x13, #1
    b 1b
3:  b fb_trim

// u32 fb_divsmall(B, d) — leaf; B /= d, returns the remainder
fb_divsmall:
    ldr x9, [x0]
    add x10, x0, #8
    mov x11, #0
    mov x14, x9
1:  cbz x14, 3f
    sub x14, x14, #1
    ldr w12, [x10, x14, lsl #2]
    orr x12, x12, x11, lsl #32
    udiv x13, x12, x1
    msub x11, x13, x1, x12
    str w13, [x10, x14, lsl #2]
    b 1b
3:  cbz x9, 4f
    sub x12, x9, #1
    ldr w13, [x10, x12, lsl #2]
    cbnz w13, 4f
    mov x9, x12
    b 3b
4:  str x9, [x0]
    mov x0, x11
    ret

// (q, sticky) fb_top64(B, shift) — leaf; bits [shift, shift+64) of B and
// whether any bit below them is set
fb_top64:
    add x9, x0, #8
    ldr x10, [x0]
    lsr x11, x1, #5
    and x12, x1, #31
    mov x13, #0
    mov x14, #0
    mov x15, #0
    cmp x11, x10
    b.hs 1f
    ldr w13, [x9, x11, lsl #2]
1:  add x16, x11, #1
    cmp x16, x10
    b.hs 2f
    ldr w14, [x9, x16, lsl #2]
2:  add x16, x11, #2
    cmp x16, x10
    b.hs 3f
    ldr w15, [x9, x16, lsl #2]
3:  cbnz x12, 4f
    orr x0, x13, x14, lsl #32
    mov x2, #0
    b 5f
4:  lsr x0, x13, x12
    mov x16, #32
    sub x16, x16, x12
    lsl x17, x14, x16
    orr x0, x0, x17
    mov x16, #64
    sub x16, x16, x12
    lsl x17, x15, x16
    orr x0, x0, x17
    mov x16, #1
    lsl x16, x16, x12
    sub x16, x16, #1
    and x2, x13, x16
5:  mov x16, #0
6:  cmp x16, x11
    b.hs 7f
    cmp x16, x10
    b.hs 7f
    ldr w17, [x9, x16, lsl #2]
    orr x2, x2, x17
    add x16, x16, #1
    b 6b
7:  cmp x2, #0
    cset x1, ne
    ret

// void fb_mulpow5(B, n) — B *= 5^n
fb_mulpow5:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov x19, x0
    mov x20, x1
1:  cmp x20, #27
    b.lo 2f
    mov x0, x19
    MOV64 x1, 7450580596923828125
    mov x2, #0
    bl fb_muladd
    sub x20, x20, #27
    b 1b
2:  cbz x20, 3f
    LA x9, fl_pow5tab
    ldr x1, [x9, x20, lsl #3]
    mov x0, x19
    mov x2, #0
    bl fb_muladd
3:  ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// count fb_to_dec_right(B, end) — the decimal digits of B written backwards
// from end, in whole groups of nine (so with leading zeros); B is destroyed
fb_to_dec_right:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    mov x19, x0
    mov x20, x1
    mov x21, #0
1:  ldr x9, [x19]
    cbz x9, 9f
    mov x0, x19
    movz x1, #0xca00
    movk x1, #0x3b9a, lsl #16       // 1e9
    bl fb_divsmall
    mov x10, #9
    mov x11, #10
2:  udiv x12, x0, x11
    msub x13, x12, x11, x0
    add w13, w13, #48
    strb w13, [x20, #-1]!
    mov x0, x12
    subs x10, x10, #1
    b.ne 2b
    add x21, x21, #9
    b 1b
9:  mov x0, x21
    ldp x21, x22, [sp, #32]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #48
    ret

// (q, sticky) fl_divq() — _fl_b0 / _fl_b1 when the quotient is below 2^64;
// the remainder is left in _fl_b0 (uses _fl_b2)
fl_divq:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    TLA x0, T_fl_b2
    TLA x1, T_fl_b1
    bl fb_copy
    TLA x0, T_fl_b2
    mov x1, #63
    bl fb_shl
    mov x19, #0
    mov x20, #63
1:  TLA x0, T_fl_b0
    TLA x1, T_fl_b2
    bl fb_cmp
    tbnz x0, #63, 2f
    TLA x0, T_fl_b0
    TLA x1, T_fl_b2
    bl fb_sub
    mov x9, #1
    lsl x9, x9, x20
    orr x19, x19, x9
2:  cbz x20, 3f
    TLA x0, T_fl_b2
    bl fb_shr1
    sub x20, x20, #1
    b 1b
3:  TLA x9, T_fl_b0
    ldr x9, [x9]
    cmp x9, #0
    cset x1, ne
    mov x0, x19
    ldp x21, x22, [sp, #32]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #48
    ret

// (q, sticky, s) fl_div_norm() — q = floor(_fl_b0 * 2^s / _fl_b1) in
// (2^62, 2^64), sticky = remainder != 0
fl_div_norm:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    TLA x0, T_fl_b1
    bl fb_bitlen
    mov x19, x0
    TLA x0, T_fl_b0
    bl fb_bitlen
    sub x21, x19, x0
    add x21, x21, #63               // s
    cmp x21, #0
    b.le 1f
    TLA x0, T_fl_b0
    mov x1, x21
    bl fb_shl
    b 2f
1:  b.eq 2f
    TLA x0, T_fl_b1
    neg x1, x21
    bl fb_shl
2:  bl fl_divq
    mov x2, x21
    ldp x21, x22, [sp, #32]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #48
    ret

// bits fl_assemble(q, sticky, e2) — leaf; the double nearest q * 2^e2
// (+ a sticky fraction below q), half-even; q != 0 or the result is 0
fl_assemble:
    cbz x0, 90f
    cmp x1, #0
    cset x1, ne
    clz x9, x0
    lsl x0, x0, x9
    sub x2, x2, x9
    add x10, x2, #63                // unbiased exponent
    cmp x10, #1023
    b.gt 80f
    cmn x10, #1022
    b.lt 20f
    lsr x11, x0, #11                // 53-bit mantissa
    and x12, x0, #0x7ff
    mov x13, #0
    cmp x12, #0x400
    b.lo 10f
    b.hi 11f
    tst x11, #1
    ccmp x1, #0, #0, eq
    b.eq 10f
11: mov x13, #1
10: add x14, x10, #1022
    lsl x14, x14, #52
    add x0, x14, x11                // the hidden bit carries into the exponent
    add x0, x0, x13
    ret
20: mov x11, #-1074                 // subnormal: shift right by sh
    sub x11, x11, x2
    cmp x11, #64
    b.gt 90f
    b.lt 21f
    lsl x12, x0, #1                 // sh = 64: only the round bit is left
    orr x12, x12, x1
    cmp x12, #0
    cset x0, ne
    ret
21: lsr x12, x0, x11
    mov x13, #1
    lsl x13, x13, x11
    sub x13, x13, #1
    and x14, x0, x13
    sub x15, x11, #1
    mov x16, #1
    lsl x16, x16, x15               // half
    mov x13, #0
    cmp x14, x16
    b.lo 22f
    b.hi 23f
    tst x12, #1
    ccmp x1, #0, #0, eq
    b.eq 22f
23: mov x13, #1
22: add x0, x12, x13
    ret
80: movz x0, #0x7ff0, lsl #48
    ret
90: mov x0, #0
    ret

// bits fl_dec_to_bits(digits, nd, dexp, sticky) — the double nearest
// D * 10^dexp (D = the nd digits, no leading zero; sticky: more nonzero digits
// were dropped after them); positive
fl_dec_to_bits:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    cbz x20, 90f
    add x9, x20, x21
    cmp x9, #310
    b.gt 80f
    cmn x9, #324
    b.lt 90f
    TLA x0, T_fl_b0
    mov x1, #0
    bl fb_set
    mov x23, #0
1:  cmp x23, x20
    b.hs 3f
    sub x24, x20, x23
    cmp x24, #9
    mov x9, #9
    csel x24, x24, x9, lo
    mov x25, #0
    mov x10, #0
2:  cmp x10, x24
    b.hs 21f
    add x11, x23, x10
    ldrb w12, [x19, x11]
    sub x12, x12, #48
    mov x13, #10
    madd x25, x25, x13, x12
    add x10, x10, #1
    b 2b
21: LA x9, fl_pow10tab
    ldr x1, [x9, x24, lsl #3]
    TLA x0, T_fl_b0
    mov x2, x25
    bl fb_muladd
    add x23, x23, x24
    b 1b
3:  tbnz x21, #63, 5f
    TLA x0, T_fl_b0                   // dexp >= 0: an integer
    mov x1, x21
    bl fb_mulpow5
    TLA x0, T_fl_b0
    bl fb_bitlen
    mov x24, x0
    cmp x24, #64
    b.hi 4f
    TLA x0, T_fl_b0
    bl fb_low64
    mov x1, x22
    mov x2, x21
    bl fl_assemble
    LEAVE
4:  sub x25, x24, #64
    TLA x0, T_fl_b0
    mov x1, x25
    bl fb_top64
    orr x1, x1, x22
    add x2, x21, x25
    bl fl_assemble
    LEAVE
5:  TLA x0, T_fl_b1                   // dexp < 0: D / 5^-dexp
    mov x1, #1
    bl fb_set
    TLA x0, T_fl_b1
    neg x1, x21
    bl fb_mulpow5
    bl fl_div_norm
    orr x1, x1, x22
    sub x2, x21, x2
    bl fl_assemble
    LEAVE
80: movz x0, #0x7ff0, lsl #48
    LEAVE
90: mov x0, #0
    LEAVE

// ============================================================================
//  Decimal -> double
// ============================================================================

// (bits, consumed) _flt_strtod(ptr, len) — zend_strtod: [ws][+-]digits[.digits]
// [(e|E)[+-]digits]; consumed = 0 when there is no number (value 0)
FN _flt_strtod
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, #0
1:  CH                              // whitespace
    cmp w9, #32
    b.eq 2f
    sub w10, w9, #9
    cmp w10, #4
    b.hi 3f
    cmp x21, x20
    b.hs 90f
2:  add x21, x21, #1
    b 1b
3:  mov x22, #0                     // sign
    cmp w9, #45
    b.ne 4f
    mov x22, #1
    b 41f
4:  cmp w9, #43
    b.ne 5f
41: add x21, x21, #1
    cmp x21, x20
    b.hs 90f
5:  mov x23, #0                     // digits kept
    mov x24, #0                     // decimal exponent
    mov x25, #0                     // saw a digit
    mov x26, #0                     // sticky
    TLA x27, T_fl_sdig
6:  CH                              // leading zeros
    cmp w9, #48
    b.ne 7f
    mov x25, #1
    add x21, x21, #1
    b 6b
7:  sub w10, w9, #48                // integer digits
    cmp w10, #9
    b.hi 9f
    mov x25, #1
    cmp x23, #MAXD
    b.hs 8f
    strb w9, [x27, x23]
    add x23, x23, #1
    add x21, x21, #1
    CH
    b 7b
8:  cmp w9, #48
    csinc x26, x26, xzr, eq
    add x24, x24, #1
    add x21, x21, #1
    CH
    b 7b
9:  cmp w9, #46
    b.ne 20f
    add x21, x21, #1
    CH
    cbnz x23, 12f
11: cmp w9, #48                     // zeros before the first significant digit
    b.ne 12f
    mov x25, #1
    sub x24, x24, #1
    add x21, x21, #1
    CH
    b 11b
12: sub w10, w9, #48
    cmp w10, #9
    b.hi 20f
    mov x25, #1
    cmp x23, #MAXD
    b.hs 13f
    strb w9, [x27, x23]
    add x23, x23, #1
    sub x24, x24, #1
    b 14f
13: cmp w9, #48
    csinc x26, x26, xzr, eq
14: add x21, x21, #1
    CH
    b 12b
20: cbz x25, 90f
    orr w10, w9, #0x20              // exponent
    cmp w10, #101
    b.ne 30f
    add x10, x21, #1
    mov x11, #0
    cmp x10, x20
    b.hs 30f
    ldrb w12, [x19, x10]
    cmp w12, #45
    b.ne 21f
    mov x11, #1
    b 22f
21: cmp w12, #43
    b.ne 23f
22: add x10, x10, #1
    cmp x10, x20
    b.hs 30f
    ldrb w12, [x19, x10]
23: sub w13, w12, #48
    cmp w13, #9
    b.hi 30f
    mov x14, #0
    mov x15, #10
    mov x16, #19999
24: cmp x10, x20
    b.hs 25f
    ldrb w12, [x19, x10]
    sub w13, w12, #48
    cmp w13, #9
    b.hi 25f
    madd x14, x14, x15, x13
    cmp x14, x16
    csel x14, x16, x14, hi
    add x10, x10, #1
    b 24b
25: mov x21, x10
    cmp x11, #0
    cneg x14, x14, ne
    add x24, x24, x14
30: cbz x23, 32f                    // trailing zeros of the kept digits
    sub x9, x23, #1
    ldrb w10, [x27, x9]
    cmp w10, #48
    b.ne 32f
    mov x23, x9
    add x24, x24, #1
    b 30b
32: mov x0, #0
    cbz x23, 33f
    mov x0, x27
    mov x1, x23
    mov x2, x24
    mov x3, x26
    bl fl_dec_to_bits
33: orr x0, x0, x22, lsl #63
    mov x1, x21
    LEAVE
90: mov x0, #0
    mov x1, #0
    LEAVE

// bits _flt_pow10(n) — the double nearest 10^n (n >= 0)
FN _flt_pow10
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x2, x0
    LA x0, fl_one
    mov x1, #1
    mov x3, #0
    bl fl_dec_to_bits
    ldp x29, x30, [sp], #16
    ret

// (type, value, info) _num_scan(ptr, len, allow_errors) — PHP's
// is_numeric_string_ex: type 0 (not numeric), V_INT (value = int) or V_FLOAT
// (value = bits). info: bit 0 = trailing data was allowed ("12abc", only with
// allow_errors), bit 1 / bit 2 = an integer string overflowed up / down.
// Whitespace " \t\n\r\v\f" is allowed before and after.
FN _num_scan
    ENTER
    mov x19, x0
    mov x20, x1
    mov x28, x2                     // allow errors
    mov x21, #0
    cbz x20, 90f
    ldrb w9, [x19]
    cmp w9, #57                     // first byte > '9': not numeric
    b.hi 90f
1:  CH
    cmp w9, #32
    b.eq 2f
    sub w10, w9, #9
    cmp w10, #4
    b.hi 3f
    cmp x21, x20
    b.hs 90f
2:  add x21, x21, #1
    b 1b
3:  mov x22, x21                    // str (after whitespace)
    mov x23, #0                     // negative
    cmp w9, #45
    b.ne 4f
    mov x23, #1
    add x21, x21, #1
    b 5f
4:  cmp w9, #43
    b.ne 5f
    add x21, x21, #1
5:  mov x26, #0                     // info
    CH
    sub w10, w9, #48
    cmp w10, #9
    b.hi 20f
6:  cmp w9, #48                     // leading zeros
    b.ne 7f
    add x21, x21, #1
    CH
    b 6b
7:  mov x24, #0                     // digits
    mov x25, #0                     // value (wraps)
8:  cmp x24, #20
    b.hs 15f
    CH
    sub w10, w9, #48
    cmp w10, #9
    b.hi 9f
    mov x11, #10
    madd x25, x25, x11, x10
    add x24, x24, #1
    add x21, x21, #1
    b 8b
9:  cmp w9, #46                     // '.'
    b.eq 30f
    orr w10, w9, #0x20
    cmp w10, #101                   // e / E
    b.ne 40f
    add x10, x21, #1
    cmp x10, x20
    b.hs 40f
    ldrb w11, [x19, x10]
    cmp w11, #45
    b.eq 10f
    cmp w11, #43
    b.ne 11f
10: mov x21, x10                    // ptr = e++ (the sign)
    add x10, x10, #1
    cmp x10, x20
    b.hs 40f
    ldrb w11, [x19, x10]
11: sub w11, w11, #48
    cmp w11, #9
    b.ls 30f
    b 40f
15: mov x26, #2                     // 20+ digits: overflow
    cbz x23, 30f
    mov x26, #4
    b 30f
20: cmp w9, #46                     // ".5"
    b.ne 90f
    add x10, x21, #1
    cmp x10, x20
    b.hs 90f
    ldrb w11, [x19, x10]
    sub w11, w11, #48
    cmp w11, #9
    b.hi 90f
30: add x0, x19, x22                // a double
    sub x1, x20, x22
    bl _flt_strtod
    mov x25, x0
    add x21, x22, x1
    mov x27, #V_FLOAT
    b 50f
40: mov x27, #V_INT
50: cmp x21, x20                    // trailing data
    b.eq 55f
    mov x10, x21
51: cmp x10, x20
    b.hs 55f
    ldrb w11, [x19, x10]
    cmp w11, #32
    b.eq 52f
    sub w12, w11, #9
    cmp w12, #4
    b.hi 53f
52: add x10, x10, #1
    b 51b
53: cbz x28, 90f
    orr x26, x26, #1
55: cmp x27, #V_INT
    b.ne 60f
    cmp x24, #19
    b.ne 58f
    sub x10, x21, #19               // strcmp(&ptr[-19], "9223372036854775808")
    add x10, x19, x10
    LA x11, fl_longmin
    mov x12, #0
56: cmp x12, #19
    b.hs 57f
    ldrb w13, [x10, x12]
    ldrb w14, [x11, x12]
    add x12, x12, #1
    cmp w13, w14
    b.eq 56b
    b.lo 58f                        // below: fits
    b 59f
57: sub x13, x20, x21               // all 19 equal: more bytes after compare greater
    cbnz x13, 59f
    cbnz x23, 58f                   // "-9223372036854775808" fits
59: add x0, x19, x22
    sub x1, x20, x22
    bl _flt_strtod
    mov x25, x0
    mov x27, #V_FLOAT
    mov x9, #2
    cbz x23, 591f
    mov x9, #4
591: orr x26, x26, x9
    b 60f
58: cbz x23, 60f
    neg x25, x25
60: mov x0, x27
    mov x1, x25
    mov x2, x26
    LEAVE
90: mov x0, #0
    mov x1, #0
    mov x2, #0
    LEAVE

// ============================================================================
//  Double -> decimal digits
// ============================================================================

// leaf helpers on digit strings
// void fl_fill0(p) — FW '0' bytes
fl_fill0:
    mov x9, #0x3030
    movk x9, #0x3030, lsl #16
    orr x9, x9, x9, lsl #32
    mov x10, #FW
1:  str x9, [x0], #8
    subs x10, x10, #8
    b.ne 1b
    ret

// -1/0/1 fl_memcmp(a, b, n)
fl_memcmp:
    mov x9, #0
1:  cmp x9, x2
    b.hs 2f
    ldrb w10, [x0, x9]
    ldrb w11, [x1, x9]
    add x9, x9, #1
    cmp w10, w11
    b.eq 1b
    cset x0, hi
    csinv x0, x0, xzr, hs
    ret
2:  mov x0, #0
    ret

// bool fl_allzero(p, n) — every byte is '0'
fl_allzero:
1:  cbz x1, 2f
    ldrb w9, [x0], #1
    sub x1, x1, #1
    cmp w9, #48
    b.eq 1b
    mov x0, #0
    ret
2:  mov x0, #1
    ret

// (m, e) fl_split(bits) — leaf; |value| = m * 2^e
fl_split:
    ubfx x9, x0, #52, #11
    and x10, x0, #0xfffffffffffff
    cbz x9, 1f
    orr x0, x10, #0x10000000000000
    sub x1, x9, #1075
    ret
1:  mov x0, x10
    mov x1, #-1074
    ret

// (ptr, nd, decpt) fl_exact(bits) — every digit of |value| (nonzero, finite):
// value = 0.d1d2...dnd * 10^decpt, no leading or trailing zeros
fl_exact:
    ENTER
    bl fl_split
    mov x20, x0
    mov x21, x1
    TLA x0, T_fl_b0
    mov x1, x20
    bl fb_set
    tbnz x21, #63, 1f
    TLA x0, T_fl_b0
    mov x1, x21
    bl fb_shl
    mov x22, #0                     // scale
    b 2f
1:  TLA x0, T_fl_b0
    neg x1, x21
    bl fb_mulpow5
    neg x22, x21
2:  TLA x23, T_fl_dig
    add x1, x23, #DBUF
    TLA x0, T_fl_b0
    bl fb_to_dec_right
    add x9, x23, #DBUF
    sub x24, x9, x0
    mov x25, x0
3:  ldrb w9, [x24]
    cmp w9, #48
    b.ne 4f
    add x24, x24, #1
    sub x25, x25, #1
    b 3b
4:  sub x26, x25, x22               // decpt
5:  sub x9, x25, #1
    ldrb w10, [x24, x9]
    cmp w10, #48
    b.ne 6f
    mov x25, x9
    b 5b
6:  mov x0, x24
    mov x1, x25
    mov x2, x26
    LEAVE

// (ptr, nd, decpt) fl_round_digits(ptr, nd, decpt, p) — leaf; keep p >= 1
// digits, rounding half-even on the exact digits; trailing zeros stripped
fl_round_digits:
    cmp x3, x1
    b.hs 9f
    ldrb w9, [x0, x3]
    mov x10, #0
    cmp w9, #53
    b.lo 2f
    b.hi 1f
    add x11, x3, #1
    cmp x1, x11
    b.hi 1f                         // more digits after the 5
    sub x11, x3, #1
    ldrb w12, [x0, x11]
    tbz w12, #0, 2f                 // even last digit stays
1:  mov x10, #1
2:  mov x1, x3
    cbz x10, 5f
    sub x11, x3, #1
3:  tbnz x11, #63, 4f
    ldrb w12, [x0, x11]
    cmp w12, #57
    b.ne 31f
    mov w12, #48
    strb w12, [x0, x11]
    sub x11, x11, #1
    b 3b
31: add w12, w12, #1
    strb w12, [x0, x11]
    b 5f
4:  mov w12, #49                    // 99..9 -> 1, one place up
    strb w12, [x0]
    mov x1, #1
    add x2, x2, #1
    ret
5:  cbz x1, 9f
    sub x11, x1, #1
    ldrb w12, [x0, x11]
    cmp w12, #48
    b.ne 9f
    mov x1, x11
    b 5b
9:  ret

// (ptr, nd, decpt) fl_shortest(bits) — the shortest digits that read back as
// the same double (|value| nonzero, finite), nearest to it, ties to even
fl_shortest:
    ENTER
    mov x19, x0
    ubfx x9, x19, #52, #11
    and x10, x19, #0xfffffffffffff
    bl fl_split
    mov x20, x0                     // m
    mov x21, x1                     // e
    ubfx x9, x19, #52, #11
    and x10, x19, #0xfffffffffffff
    cmp x10, #0                     // asymmetric interval at a power of two
    ccmp x9, #1, #0, eq
    cset x22, hi
    and x23, x20, #1
    eor x23, x23, #1                // m even: the bounds are included
    sub x24, x21, #2                // f
    TLA x0, T_fl_b3
    mov x1, #1
    bl fb_set
    tbnz x24, #63, 1f
    TLA x0, T_fl_b3
    mov x1, x24
    bl fb_shl
    mov x25, #0                     // decimal scale
    b 2f
1:  TLA x0, T_fl_b3
    neg x1, x24
    bl fb_mulpow5
    neg x25, x24
2:  TLA x0, T_fl_b0                   // high bound (4m + 2) * 2^f
    TLA x1, T_fl_b3
    bl fb_copy
    TLA x0, T_fl_b0
    lsl x1, x20, #2
    add x1, x1, #2
    mov x2, #0
    bl fb_muladd
    TLA x0, T_fl_b1                   // value 4m * 2^f
    TLA x1, T_fl_b3
    bl fb_copy
    TLA x0, T_fl_b1
    lsl x1, x20, #2
    mov x2, #0
    bl fb_muladd
    TLA x0, T_fl_b2                   // low bound (4m - 2 or 4m - 1) * 2^f
    TLA x1, T_fl_b3
    bl fb_copy
    TLA x0, T_fl_b2
    lsl x1, x20, #2
    sub x1, x1, #2
    add x1, x1, x22
    mov x2, #0
    bl fb_muladd
    TLA x0, T_fl_dH
    bl fl_fill0
    TLA x0, T_fl_dV
    bl fl_fill0
    TLA x0, T_fl_dL
    bl fl_fill0
    TLA x0, T_fl_b0
    TLA x1, T_fl_dH
    add x1, x1, #FW
    bl fb_to_dec_right
    TLA x0, T_fl_b1
    TLA x1, T_fl_dV
    add x1, x1, #FW
    bl fb_to_dec_right
    TLA x0, T_fl_b2
    TLA x1, T_fl_dL
    add x1, x1, #FW
    bl fb_to_dec_right
    TLA x26, T_fl_dH
    mov x27, #0
3:  ldrb w9, [x26, x27]
    cmp w9, #48
    b.ne 4f
    add x27, x27, #1
    b 3b
4:  add x27, x27, #1                // p: digits kept
// is the truncation (lo) / truncation + 1 unit (hi) inside the interval?
5:  TLA x0, T_fl_dV
    TLA x1, T_fl_dL
    mov x2, x27
    bl fl_memcmp
    mov x20, #1
    cmp x0, #0
    b.gt 10f
    mov x20, #0
    b.lt 10f
    TLA x0, T_fl_dL
    add x0, x0, x27
    mov x1, #FW
    sub x1, x1, x27
    bl fl_allzero
    and x20, x0, x23
10: TLA x0, T_fl_dT
    TLA x1, T_fl_dV
    mov x2, x27
    bl _mem_copy
    TLA x9, T_fl_dT
    sub x10, x27, #1
11: tbnz x10, #63, 13f
    ldrb w11, [x9, x10]
    cmp w11, #57
    b.ne 12f
    mov w11, #48
    strb w11, [x9, x10]
    sub x10, x10, #1
    b 11b
12: add w11, w11, #1
    strb w11, [x9, x10]
    TLA x0, T_fl_dT
    TLA x1, T_fl_dH
    mov x2, x27
    bl fl_memcmp
    mov x21, #1
    cmp x0, #0
    b.lt 14f
    mov x21, #0
    b.gt 14f
    TLA x0, T_fl_dH
    add x0, x0, x27
    mov x1, #FW
    sub x1, x1, x27
    bl fl_allzero
    eor x0, x0, #1
    orr x21, x0, x23
    b 14f
13: mov x21, #0
14: orr x9, x20, x21
    cbnz x9, 20f
    add x27, x27, #1
    b 5b
20: cbz x21, 30f
    cbz x20, 31f
    cmp x27, #FW                    // both: the nearer, ties to an even digit
    b.hs 30f
    TLA x9, T_fl_dV
    ldrb w10, [x9, x27]
    cmp w10, #53
    b.lo 30f
    b.hi 31f
    TLA x0, T_fl_dV
    add x0, x0, x27
    add x0, x0, #1
    mov x1, #FW
    sub x1, x1, x27
    sub x1, x1, #1
    bl fl_allzero
    cbz x0, 31f
    TLA x9, T_fl_dV
    sub x10, x27, #1
    ldrb w10, [x9, x10]
    tbnz w10, #0, 31f
30: TLA x24, T_fl_dV
    b 32f
31: TLA x24, T_fl_dT
32: mov x9, #0
33: ldrb w10, [x24, x9]
    cmp w10, #48
    b.ne 34f
    add x9, x9, #1
    b 33b
34: mov x10, #FW
    sub x10, x10, x9
    sub x26, x10, x25               // decpt
    sub x19, x27, x9
    add x1, x24, x9
    mov x2, x19
    TLA x0, T_fl_dig
    bl _mem_copy
    TLA x0, T_fl_dig
35: sub x9, x19, #1
    ldrb w10, [x0, x9]
    cmp w10, #48
    b.ne 36f
    mov x19, x9
    b 35b
36: mov x1, x19
    mov x2, x26
    LEAVE

// (ptr, nd, decpt) _flt_dtoa(bits, mode, ndigits) — zend_dtoa of |value|
// (finite): mode 0 shortest, mode 2 max(1, ndigits) significant digits,
// mode 3 ndigits after the point (nd may be 0: "no digits", decpt = -ndigits).
// value = 0.d1d2... * 10^decpt; 0 is "0" with decpt 1. Digits are static.
FN _flt_dtoa
    ENTER
    and x19, x0, #0x7fffffffffffffff
    mov x20, x1
    mov x21, x2
    cbnz x19, 1f
    TLA x0, T_fl_dig
    mov w9, #48
    strb w9, [x0]
    mov x1, #1
    mov x2, #1
    LEAVE
1:  cbnz x20, 2f
    mov x0, x19
    bl fl_shortest
    LEAVE
2:  mov x0, x19
    bl fl_exact
    cmp x20, #3
    b.eq 3f
    cmp x21, #1
    csinc x3, x21, xzr, ge
    bl fl_round_digits
    LEAVE
3:  adds x3, x2, x21                // p = decpt + ndigits
    b.mi 4f
    b.eq 5f
    bl fl_round_digits
    LEAVE
4:  mov x1, #0
    neg x2, x21
    LEAVE
5:  ldrb w9, [x0]                   // compare with half a unit
    cmp w9, #53
    b.hi 6f
    b.lo 4b
    cmp x1, #1
    b.ls 4b
6:  mov w9, #49
    strb w9, [x0]
    mov x1, #1
    add x2, x2, #1
    LEAVE

// ============================================================================
//  Formatting
// ============================================================================

// dst fl_put_uint(dst, n) — leaf; decimal digits
fl_put_uint:
    mov x9, #1                      // digit count
    mov x10, x1
    mov x11, #10
1:  udiv x10, x10, x11
    cbz x10, 2f
    add x9, x9, #1
    b 1b
2:  add x0, x0, x9
    mov x12, x0
3:  udiv x10, x1, x11
    msub x13, x10, x11, x1
    add w13, w13, #48
    strb w13, [x12, #-1]!
    mov x1, x10
    subs x9, x9, #1
    b.ne 3b
    ret

// len _flt_gcvt(bits, ndigit, expchar, buf) — zend_gcvt: ndigit >= 0 rounds
// to that many significant digits (mode 2), < 0 is the shortest round trip
// (mode 0, laid out as if ndigit = 17); exponential when the exponent is
// below -4 or not below ndigit: d.ddd<expchar>(+|-)n
FN _flt_gcvt
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x3                     // dst
    ubfx x9, x19, #52, #11
    cmp x9, #0x7ff
    b.ne 1f
    and x10, x19, #0xfffffffffffff
    cbnz x10, 2f
    LA x1, fl_inf
    mov x2, #4
    tbnz x19, #63, 3f
    add x1, x1, #1
    mov x2, #3
    b 3f
2:  LA x1, fl_nan
    mov x2, #3
3:  mov x0, x23
    bl _mem_copy
    sub x0, x0, x22
    LEAVE
1:  mov x24, #2
    tbz x20, #63, 4f
    mov x24, #0
    mov x20, #17
4:  mov x0, x19
    mov x1, x24
    mov x2, x20
    bl _flt_dtoa
    mov x25, x0
    mov x26, x1
    mov x27, x2
    tbz x19, #63, 5f
    mov w9, #45
    strb w9, [x23], #1
5:  cmp x27, x20
    b.gt 20f
    cmn x27, #3
    b.lt 20f
    tbnz x27, #63, 15f
    mov x9, #0                      // standard: decpt >= 0
6:  cmp x9, x27
    b.hs 8f
    mov w10, #48
    cmp x9, x26
    b.hs 7f
    ldrb w10, [x25, x9]
7:  strb w10, [x23], #1
    add x9, x9, #1
    b 6b
8:  cmp x26, x27
    b.ls 90f
    cbnz x27, 9f
    mov w10, #48
    strb w10, [x23], #1
9:  mov w10, #46
    strb w10, [x23], #1
    add x1, x25, x27
    sub x2, x26, x27
    mov x0, x23
    bl _mem_copy
    mov x23, x0
    b 90f
15: mov w10, #48                    // 0.000ddd
    strb w10, [x23], #1
    mov w10, #46
    strb w10, [x23], #1
    mov w10, #48
    mov x9, x27
16: strb w10, [x23], #1
    adds x9, x9, #1
    b.mi 16b
    mov x0, x23
    mov x1, x25
    mov x2, x26
    bl _mem_copy
    mov x23, x0
    b 90f
20: sub x27, x27, #1                // d.ddde+n
    ldrb w10, [x25]
    strb w10, [x23], #1
    mov w10, #46
    strb w10, [x23], #1
    cmp x26, #1
    b.hi 21f
    mov w10, #48
    strb w10, [x23], #1
    b 22f
21: add x1, x25, #1
    sub x2, x26, #1
    mov x0, x23
    bl _mem_copy
    mov x23, x0
22: strb w21, [x23], #1
    mov w10, #43
    tbz x27, #63, 23f
    mov w10, #45
    neg x27, x27
23: strb w10, [x23], #1
    mov x0, x23
    mov x1, x27
    bl fl_put_uint
    mov x23, x0
90: sub x0, x23, x22
    LEAVE

// (len, negative) _flt_conv_fp(bits, fmt, precision, buf) — php_conv_fp
// (finite values): fmt 'F' = precision digits after the point, 'e'/'E' =
// d.ddd(e|E)(+|-)n with precision digits after the point. The sign is not
// written; -0.0 counts as positive (precision is capped at 318).
FN _flt_conv_fp
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x9, #318
    cmp x21, x9
    csel x21, x9, x21, gt
    cmp x20, #70                    // 'F'
    cset x23, eq
    add x24, x21, #1                // ndigit
    cbz x23, 1f
    mov x24, x21
1:  TLA x25, T_fl_pad
    lsl x9, x19, #1
    cbnz x9, 3f
    mov x28, #0                     // zero: "0" padded to ndigit digits
    eor x27, x23, #1                // decpt: 0 for F, 1 for e
    mov x26, #1
    mov w10, #48
    strb w10, [x25]
    cbz x24, 6f
    mov x26, x24
    mov x9, #0
2:  cmp x9, x24
    b.hs 6f
    strb w10, [x25, x9]
    add x9, x9, #1
    b 2b
3:  lsr x28, x19, #63
    mov x0, x19
    mov x1, #2
    add x1, x1, x23
    mov x2, x24
    bl _flt_dtoa
    mov x27, x2                     // decpt
    mov x26, x24                    // total digits: ndigit (+ decpt for F)
    cbz x23, 4f
    add x26, x24, x2
4:  mov x9, x1
    mov x1, x0
    mov x2, x9
    mov x0, x25
    bl _mem_copy
    mov x10, #48                    // pad with zeros
    sub x11, x0, x25
5:  cmp x11, x26
    b.hs 6f
    strb w10, [x0], #1
    add x11, x11, #1
    b 5b
6:  mov x9, x22                     // dst
    mov x10, x25                    // p
    add x11, x25, x26               // end of p
    cbz x23, 20f
    cmp x27, #0                     // F
    b.gt 10f
    lsl x12, x19, #1
    cbnz x12, 7f
    cbz x21, 30f
7:  mov w12, #48
    strb w12, [x9], #1
    cbz x21, 30f
    mov w12, #46
    strb w12, [x9], #1
    mov w12, #48
8:  tbz x27, #63, 30f
    strb w12, [x9], #1
    add x27, x27, #1
    b 8b
10: mov x12, x27
11: cbz x12, 12f
    ldrb w13, [x10], #1
    strb w13, [x9], #1
    sub x12, x12, #1
    b 11b
12: cbz x21, 30f
    mov w12, #46
    strb w12, [x9], #1
    b 30f
20: ldrb w13, [x10], #1             // e / E
    strb w13, [x9], #1
    cbz x21, 30f
    mov w12, #46
    strb w12, [x9], #1
30: cmp x10, x11                    // the rest of p
    b.hs 31f
    ldrb w13, [x10], #1
    strb w13, [x9], #1
    b 30b
31: cbnz x23, 40f
    strb w20, [x9], #1
    sub x1, x27, #1
    mov w12, #43
    tbz x1, #63, 32f
    mov w12, #45
    neg x1, x1
32: strb w12, [x9], #1
    mov x0, x9
    bl fl_put_uint
    mov x9, x0
40: sub x0, x9, x22
    mov x1, x28
    LEAVE

// (ptr, len) _flt_to_str(bits) — (string)$float: precision = 14 ("%.14G")
FN _flt_to_str
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x1, #14
    mov x2, #69                     // 'E'
    TLA x3, T_fl_out
    bl _flt_gcvt
    mov x1, x0
    TLA x0, T_fl_out
    bl _arena_dup
    ldp x29, x30, [sp], #16
    ret

// (ptr, len) _flt_json(bits) — json_encode / var_export: serialize_precision
// = -1 (shortest round trip, 'e'); the value must be finite
FN _flt_json
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x1, #-1
    mov x2, #101                    // 'e'
    TLA x3, T_fl_out
    bl _flt_gcvt
    mov x1, x0
    TLA x0, T_fl_out
    bl _arena_dup
    ldp x29, x30, [sp], #16
    ret

// ============================================================================
//  Conversions and arithmetic
// ============================================================================

// int _flt_to_int(bits) — leaf; (int) cast, zend_dval_to_lval: NAN/INF -> 0,
// out of range -> modulo 2^64
FN _flt_to_int
    ubfx x9, x0, #52, #11
    cmp x9, #0x7ff
    b.eq 9f
    cmp x9, #1086                   // |d| < 2^63
    b.hs 5f
    fmov d0, x0
    fcvtzs x0, d0
    ret
5:  and x10, x0, #0xfffffffffffff
    orr x10, x10, #0x10000000000000
    sub x9, x9, #1075               // >= 11
    mov x11, #0
    cmp x9, #64
    b.hs 6f
    lsl x11, x10, x9
6:  tbz x0, #63, 7f
    neg x11, x11
7:  mov x0, x11
    ret
9:  mov x0, #0
    ret

// int _flt_to_int_cap(bits) — leaf; numeric strings: saturating, NAN/INF -> 0
FN _flt_to_int_cap
    ubfx x9, x0, #52, #11
    cmp x9, #0x7ff
    b.eq 9f
    fmov d0, x0
    fcvtzs x0, d0
    ret
9:  mov x0, #0
    ret

// bits _flt_fmod(x, y) — leaf; C fmod, exact
FN _flt_fmod
    ubfx x2, x0, #52, #11           // ex
    ubfx x3, x1, #52, #11           // ey
    and x4, x0, #0x8000000000000000
    lsl x5, x1, #1
    cbz x5, 90f
    cmp x2, #0x7ff
    b.eq 90f
    fmov d0, x1
    fcmp d0, d0
    b.vs 90f
    lsl x6, x0, #1
    cmp x6, x5
    b.hi 1f
    b.ne 91f                        // |x| < |y|: x
    b 92f                           // |x| = |y|: 0
1:  cbnz x2, 2f                     // normalise x
    lsl x7, x0, #12
11: tbnz x7, #63, 12f
    sub x2, x2, #1
    lsl x7, x7, #1
    b 11b
12: mov x8, #1
    sub x8, x8, x2
    lsl x6, x0, x8
    b 3f
2:  and x6, x0, #0xfffffffffffff
    orr x6, x6, #0x10000000000000
3:  cbnz x3, 4f                     // normalise y
    lsl x7, x1, #12
31: tbnz x7, #63, 32f
    sub x3, x3, #1
    lsl x7, x7, #1
    b 31b
32: mov x8, #1
    sub x8, x8, x3
    lsl x7, x1, x8
    b 5f
4:  and x7, x1, #0xfffffffffffff
    orr x7, x7, #0x10000000000000
5:  cmp x2, x3                      // long division
    b.le 6f
    subs x8, x6, x7
    b.mi 51f
    cbz x8, 92f
    mov x6, x8
51: lsl x6, x6, #1
    sub x2, x2, #1
    b 5b
6:  subs x8, x6, x7
    b.mi 7f
    cbz x8, 92f
    mov x6, x8
7:  tbnz x6, #52, 8f
    lsl x6, x6, #1
    sub x2, x2, #1
    b 7b
8:  cmp x2, #0
    b.le 81f
    and x6, x6, #0xfffffffffffff
    orr x6, x6, x2, lsl #52
    b 82f
81: mov x8, #1
    sub x8, x8, x2
    lsr x6, x6, x8
82: orr x0, x6, x4
    ret
90: lsl x9, x0, #1                  // (x*y)/(x*y) as x86-64 computes it:
    movz x10, #0xffe0, lsl #48      // x quieted if a NaN, else y quieted if
    cmp x9, x10                     // a NaN, else the default NaN 0xfff8...
    b.hi 93f
    lsl x9, x1, #1
    mov x0, x1
    cmp x9, x10
    b.hi 93f
    movz x0, #0xfff8, lsl #48
    ret
93: orr x0, x0, #0x0008000000000000
    ret
91: ret
92: mov x0, x4
    ret

// bits _flt_pow(x, y) — C pow(): musl's, bit for bit (Libm.arm64.s)
FN _flt_pow
    b _m_pow

// bits _flt_round(bits, places, mode) — PHP 8.5 _php_math_round, modes
// 1 HALF_UP, 2 HALF_DOWN, 3 HALF_EVEN, 4 HALF_ODD
FN _flt_round
    ENTER
    mov x19, x0
    ubfx x9, x19, #52, #11
    cmp x9, #0x7ff
    b.eq 99f
    lsl x9, x19, #1
    cbz x9, 99f
    fmov d0, x19
    cbnz x1, 1f
    frintz d1, d0
    fcmp d0, d1
    b.eq 99f
1:  mov x10, #0x7fffffff            // places as a C int, at least INT_MIN + 1
    cmp x1, x10
    csel x1, x10, x1, gt
    neg x11, x10
    cmp x1, x11
    csel x1, x11, x1, lt
    mov x20, x1
    mov x21, x2
    cmp x20, #0
    cneg x22, x20, lt               // |places|
    cmp x22, #22
    b.hi 2f
    LA x9, fl_p10dbl
    ldr x23, [x9, x22, lsl #3]
    b 3f
2:  mov x23, #0x7ff0000000000000
    cmp x22, #400
    b.hi 3f
    mov x0, x22
    bl _flt_pow10
    mov x23, x0
3:  fmov d0, x19
    fmov d1, x23
    cmp x20, #0
    b.le 4f
    fmul d2, d0, d1
    b 5f
4:  fdiv d2, d0, d1
5:  fmov d6, #1.0
    fcmp d0, #0.0
    b.lt 6f
    frintm d3, d2
    fadd d4, d3, d6
    b 7f
6:  frintp d3, d2
    fsub d4, d3, d6
7:  cmp x20, #0
    b.le 71f
    fdiv d5, d4, d1
    b 72f
71: fmul d5, d4, d1
72: fcmp d5, d0
    b.ne 73f
    fmov d3, d4
73: fabs d5, d3
    movz x9, #0x4341, lsl #48
    movk x9, #0xc379, lsl #32
    movk x9, #0x37e0, lsl #16
    movk x9, #0x8000                // 1e16
    fmov d7, x9
    fcmp d5, d7
    b.ge 99f
    fmov x9, d3                     // the helper
    and x9, x9, #0x8000000000000000
    movz x10, #0x3fe0, lsl #48
    orr x10, x10, x9
    fmov d16, x10                   // copysign(0.5, t)
    movz x10, #0x3ff0, lsl #48
    orr x10, x10, x9
    fmov d17, x10                   // copysign(1.0, t)
    fadd d18, d3, d16
    cmp x20, #0
    b.le 74f
    fdiv d18, d18, d1
    b 75f
74: fmul d18, d18, d1
75: fabs d18, d18                   // edge
    fabs d19, d0                    // |value|
    fadd d20, d3, d17               // t moved away from zero
    fmov d21, #0.5
    fmul d21, d3, d21
    frintz d22, d21
    fcmp d21, d22
    cset x9, eq                     // t even
    fcmp d19, d18
    cmp x21, #2
    b.eq 76f
    cmp x21, #3
    b.eq 77f
    cmp x21, #4
    b.eq 78f
    fcmp d19, d18                   // HALF_UP
    b.ge 79f
    b 80f
76: fcmp d19, d18                   // HALF_DOWN
    b.gt 79f
    b 80f
77: fcmp d19, d18                   // HALF_EVEN
    b.gt 79f
    b.ne 80f
    cbnz x9, 80f
    b 79f
78: fcmp d19, d18                   // HALF_ODD
    b.gt 79f
    b.ne 80f
    cbz x9, 80f
79: fmov d3, d20
80: cmp x22, #23
    b.hs 82f
    cmp x20, #0
    b.le 81f
    fdiv d0, d3, d1
    fmov x0, d0
    LEAVE
81: fmul d0, d3, d1
    fmov x0, d0
    LEAVE
82: fcmp d3, #0.0                   // snprintf("%15fe%d") + strtod
    b.ne 83f
    mov x0, #0
    LEAVE
83: fmov x9, d3
    lsr x24, x9, #63
    fabs d5, d3
    fcvtzu x1, d5
    sub sp, sp, #32
    mov x0, sp
    bl fl_put_uint
    mov x9, sp
    sub x1, x0, x9
    mov x0, sp
    neg x2, x20
    mov x3, #0
    bl fl_dec_to_bits
    add sp, sp, #32
    orr x0, x0, x24, lsl #63
    ubfx x9, x0, #52, #11
    cmp x9, #0x7ff
    b.eq 99f
    LEAVE
99: mov x0, x19
    LEAVE
