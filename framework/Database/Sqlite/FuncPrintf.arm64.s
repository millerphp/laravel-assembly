// ============================================================================
//  SQL function library — SQLite's own printf and number <-> text (AArch64).
//  Contract: framework/View/ENGINE.md, "SQL engine" → "Function library".
//
//  SQLite 3.45.2 as PDO links it on x86-64: sqlite3FpDecode and sqlite3AtoF
//  take their "bUseLongDouble" paths, i.e. x87 80-bit arithmetic (a 64-bit
//  significand, round-to-nearest-even after every multiply). That is
//  emulated here exactly with 64x64→128-bit integer products, so digits such
//  as quote(0.1+0.2) = 3.00000000000000044e-01 come out identical.
//
//    (t,a,b)   _sqlf_printf(argv, argc, ctx)       printf(FORMAT, ...) / format()
//    (t,a,b)   _sqlf_quote(argv, argc, ctx)        quote(X)
//    (ptr,len) _sqlu_flt_fmt(bits, prec, flags, width)  one %f/%e/%g/%E/%G
//              conversion into the arena; flags = FF_* | conv char << 24
//    (ptr,len) _sqlu_flt_text(bits)                "%!.15g" (REAL → TEXT)
//    (bits,rc) _sqlu_atof(ptr, len)                sqlite3AtoF: rc > 0 the
//              whole text is a number (1 integer-looking, 2/3 with . / e),
//              -1 a prefix is, 0 none
// ============================================================================
.include "laravel.inc"
.include "mem.inc"
.include "sqlite.inc"
.include "sql.inc"
.include "sqlthread.inc"

// a 64-bit constant in four moves
.macro MOV64 reg, val
    movz \reg, #((\val) & 0xffff)
    movk \reg, #(((\val) >> 16) & 0xffff), lsl #16
    movk \reg, #(((\val) >> 32) & 0xffff), lsl #32
    movk \reg, #(((\val) >> 48) & 0xffff), lsl #48
.endm

.equ FF_ALT2,  1            // '!'
.equ FF_ZERO,  2            // '0'
.equ FF_ALT,   4            // '#'
.equ FF_LEFT,  8            // '-'
// bits 8..15: prefix char ('+', ' ' or 0); 16..23: thousands (','); 24..31: conversion

// conversion types (et* in printf.c)
.equ ET_DECIMAL, 1
.equ ET_RADIX,   2
.equ ET_FLOAT,   3
.equ ET_EXP,     4
.equ ET_GENERIC, 5
.equ ET_SIZE,    6
.equ ET_STRING,  7
.equ ET_PERCENT, 9
.equ ET_CHARX,   10
.equ ET_ESC1,    11         // %q
.equ ET_ESC2,    12         // %Q
.equ ET_ESC3,    13         // %w
.equ ET_POINTER, 14
.equ ET_TOKEN,   15
.equ ET_ORDINAL, 17

.equ FP_LIMIT, 100000000    // SQLITE_FP_PRECISION_LIMIT

// accumulator (caller memory)
.equ ACC_PTR,   0
.equ ACC_LEN,   8
.equ ACC_CAP,   16
.equ ACC_USED,  24          // nonzero once anything was appended (even "")
.equ ACC_ERR,   32
.equ ACC_SIZE,  48

// FpDecode result (static)
SECTION_CONST
.p2align 3
// x87 long double constants (significand with the top bit set, exponent):
// value = m * 2^e, each the correctly rounded 64-bit value of the literal
ld_1e119:  .quad 0x9e9f11c4014dda7e, 332
ld_1e29:   .quad 0xa18f07d736b90be5, 33
ld_1e19:   .quad 0x8ac7230489e80000, 0
ld_1em97:  .quad 0xdab99e59958885c5, -386
ld_1e7:    .quad 0x9896800000000000, -40
ld_1e17:   .quad 0xb1a2bc2ec5000000, -7
ld_1em100: .quad 0xdff9772470297ebd, -396
ld_1em10:  .quad 0xdbe6fecebdedd5bf, -97
ld_1em1:   .quad 0xcccccccccccccccd, -67
ld_1e100:  .quad 0x924d692ca61be758, 269
ld_1e10:   .quad 0x9502f90000000000, -30
ld_1e1:    .quad 0xa000000000000000, -60
// fmtinfo: char, base, flags (1 signed), type, charset, prefix
fmtinfo:
    .byte 'd', 10, 1, ET_DECIMAL, 0, 0
    .byte 's',  0, 4, ET_STRING,  0, 0
    .byte 'g',  0, 1, ET_GENERIC, 30, 0
    .byte 'z',  0, 4, ET_STRING,  0, 0
    .byte 'q',  0, 4, ET_ESC1,    0, 0
    .byte 'Q',  0, 4, ET_ESC2,    0, 0
    .byte 'w',  0, 4, ET_ESC3,    0, 0
    .byte 'c',  0, 0, ET_CHARX,   0, 0
    .byte 'o',  8, 0, ET_RADIX,   0, 2
    .byte 'u', 10, 0, ET_DECIMAL, 0, 0
    .byte 'x', 16, 0, ET_RADIX,   16, 1
    .byte 'X', 16, 0, ET_RADIX,   0, 4
    .byte 'f',  0, 1, ET_FLOAT,   0, 0
    .byte 'e',  0, 1, ET_EXP,     30, 0
    .byte 'E',  0, 1, ET_EXP,     14, 0
    .byte 'G',  0, 1, ET_GENERIC, 14, 0
    .byte 'i', 10, 1, ET_DECIMAL, 0, 0
    .byte 'n',  0, 0, ET_SIZE,    0, 0
    .byte '%',  0, 0, ET_PERCENT, 0, 0
    .byte 'p', 16, 0, ET_POINTER, 0, 1
    .byte 'T',  0, 0, ET_TOKEN,   0, 0
    .byte 'S',  0, 0, ET_TOKEN,   0, 0
    .byte 'r', 10, 1, ET_ORDINAL, 0, 0
    .byte 0
SECTION_CSTRING
adigits:  .ascii "0123456789ABCDEF0123456789abcdef"
aprefix:  .byte '-', 'x', '0', 0, 'X', '0', 0
zord:     .asciz "thstndrd"
s_nan:    .asciz "NaN"
s_null:   .asciz "null"
s_inf:    .asciz "-Inf"
s_NULL:   .asciz "NULL"
s_pNULL:  .asciz "(NULL)"
s_pct:    .asciz "%"
s_empty:  .asciz ""

SECTION_TEXT

// ---------------------------------------------------------------------------
//  x87 extended-precision emulation (positive, nonzero, finite values)
// ---------------------------------------------------------------------------

// (m, e) Lld_from_double(bits) — leaf; |bits| exactly
Lld_from_double:
    ubfx x9, x0, #52, #11
    and x10, x0, #0xfffffffffffff
    cbz x9, 1f
    orr x10, x10, #0x10000000000000
    lsl x0, x10, #11
    sub x1, x9, #1086
    ret
1:  clz x11, x10
    lsl x0, x10, x11
    mov x1, #-1074
    sub x1, x1, x11
    ret

// (m, e) Lld_mul(m1, e1, m2, e2) — leaf; the product rounded half-even to 64 bits
Lld_mul:
    mul x9, x0, x2
    umulh x10, x0, x2
    add x1, x1, x3
    tbnz x10, #63, 1f
    extr x10, x10, x9, #63
    lsl x9, x9, #1
    add x1, x1, #63
    b 2f
1:  add x1, x1, #64
2:  mov x11, #0x8000000000000000
    cmp x9, x11
    b.lo 4f
    b.hi 3f
    tbz x10, #0, 4f
3:  adds x10, x10, #1
    b.cc 4f
    mov x10, #0x8000000000000000
    add x1, x1, #1
4:  mov x0, x10
    ret

// lt Lld_lt(m1, e1, const*) — leaf; (m1, e1) < the constant
Lld_lt:
    ldp x9, x10, [x2]
    cmp x1, x10
    b.lt 1f
    b.gt 2f
    cmp x0, x9
    b.lo 1f
2:  mov x0, #0
    ret
1:  mov x0, #1
    ret

// bits Lld_to_double(m, e) — leaf; round half-even to binary64 (subnormals
// included; an exponent too large gives Inf)
Lld_to_double:
    add x9, x1, #63                 // E: exponent of the leading bit
    mov x10, #-1022
    cmp x9, x10
    b.lt 1f
    mov x11, #11                    // shift
    add x12, x9, #1022              // biased - 1
    lsl x12, x12, #52
    b 2f
1:  sub x11, x10, x9
    add x11, x11, #11
    mov x12, #0
    cmp x11, #64
    b.gt 7f
    b.eq 6f
2:  lsr x13, x0, x11                // mantissa
    neg x14, x11
    lsl x14, x0, x14                // dropped bits, left-aligned
3:  mov x15, #0x8000000000000000
    cmp x14, x15
    b.lo 5f
    b.hi 4f
    tbz x13, #0, 5f
4:  add x13, x13, #1
5:  add x0, x12, x13
    // overflow past the largest exponent → Inf
    mov x9, #0x7ff0000000000000
    cmp x0, x9
    csel x0, x9, x0, hi
    ret
6:  mov x13, #0                     // shift 64: all bits dropped
    mov x14, x0
    b 3b
7:  mov x0, #0
    ret

// ---------------------------------------------------------------------------
//  sqlite3FpDecode(bits, iRound, mxRound) — into fpd_*
// ---------------------------------------------------------------------------
Lfpdecode:
    ENTER
    mov x19, x0
    mov x20, x1                     // iRound
    mov x21, x2                     // mxRound
    STQ xzr, SQT_FPD_SPEC, x9
    mov x9, #'+'
    tbz x19, #63, 1f
    mov x9, #'-'
    and x19, x19, #0x7fffffffffffffff
1:  STQ x9, SQT_FPD_SIGN, x10
    cbnz x19, 2f
    // zero: "0", n 1, iDP 1 (and the sign is '+', even for -0.0)
    mov x9, #'+'
    STQ x9, SQT_FPD_SIGN, x10
    LAQ x9, SQT_FPD_BUF
    mov w10, #'0'
    strb w10, [x9]
    STQ x9, SQT_FPD_Z, x10
    mov x9, #1
    STQ x9, SQT_FPD_N, x10
    STQ x9, SQT_FPD_IDP, x10
    LEAVE
2:  lsr x9, x19, #52
    cmp x9, #0x7ff
    b.ne 3f
    mov x10, #0x7ff0000000000000
    cmp x19, x10
    cset x9, ne
    add x9, x9, #1
    STQ x9, SQT_FPD_SPEC, x10
    STQ xzr, SQT_FPD_N, x10
    STQ xzr, SQT_FPD_IDP, x10
    LEAVE
3:  mov x0, x19
    bl Lld_from_double
    mov x22, x0                     // rr.m
    mov x23, x1                     // rr.e
    mov x24, #0                     // exp
    LA x2, ld_1e19
    bl Lld_lt
    cbnz x0, 20f
10: mov x0, x22
    mov x1, x23
    LA x2, ld_1e119
    bl Lld_lt
    cbnz x0, 11f
    add x24, x24, #100
    LA x9, ld_1em100
    bl Lmul_rr
    b 10b
11: mov x0, x22
    mov x1, x23
    LA x2, ld_1e29
    bl Lld_lt
    cbnz x0, 12f
    add x24, x24, #10
    LA x9, ld_1em10
    bl Lmul_rr
    b 11b
12: mov x0, x22
    mov x1, x23
    LA x2, ld_1e19
    bl Lld_lt
    cbnz x0, 30f
    add x24, x24, #1
    LA x9, ld_1em1
    bl Lmul_rr
    b 12b
20: mov x0, x22
    mov x1, x23
    LA x2, ld_1em97
    bl Lld_lt
    cbz x0, 21f
    sub x24, x24, #100
    LA x9, ld_1e100
    bl Lmul_rr
    b 20b
21: mov x0, x22
    mov x1, x23
    LA x2, ld_1e7
    bl Lld_lt
    cbz x0, 22f
    sub x24, x24, #10
    LA x9, ld_1e10
    bl Lmul_rr
    b 21b
22: mov x0, x22
    mov x1, x23
    LA x2, ld_1e17
    bl Lld_lt
    cbz x0, 30f
    sub x24, x24, #1
    LA x9, ld_1e1
    bl Lmul_rr
    b 22b
30: // v = (u64)rr
    neg x9, x23
    lsr x25, x22, x9
    cmp x23, #0
    csel x25, x22, x25, ge
    // digits, right to left into zBuf[0..23]
    LAQ x26, SQT_FPD_BUF
    mov x27, #23                    // i
    mov x10, #10
31: udiv x11, x25, x10
    msub x12, x11, x10, x25
    add w12, w12, #'0'
    strb w12, [x26, x27]
    sub x27, x27, #1
    mov x25, x11
    cbnz x25, 31b
    mov x28, #23
    sub x28, x28, x27               // n
    add x13, x28, x24               // iDP
    // iRound <= 0: relative to the decimal point
    cmp x20, #0
    b.gt 40f
    sub x20, x13, x20
    cbnz x20, 40f
    add x9, x26, x27
    ldrb w9, [x9, #1]
    cmp w9, #'5'
    b.lo 40f
    mov x20, #1
    mov w9, #'0'
    strb w9, [x26, x27]
    sub x27, x27, #1
    add x28, x28, #1
    add x13, x13, #1
40: cmp x20, #0
    b.le 50f
    cmp x20, x28
    b.lt 41f
    cmp x28, x21
    b.le 50f
41: add x14, x26, x27
    add x14, x14, #1                // z = &zBuf[i+1]
    cmp x20, x21
    csel x20, x21, x20, gt
    mov x28, x20                    // n = iRound
    ldrb w9, [x14, x20]
    cmp w9, #'5'
    b.lo 50f
    sub x15, x20, #1                // j
42: ldrb w9, [x14, x15]
    add w9, w9, #1
    strb w9, [x14, x15]
    cmp w9, #'9'
    b.ls 50f
    mov w9, #'0'
    strb w9, [x14, x15]
    cbz x15, 43f
    sub x15, x15, #1
    b 42b
43: mov w9, #'1'
    strb w9, [x26, x27]
    sub x27, x27, #1
    add x28, x28, #1
    add x13, x13, #1
50: add x14, x26, x27
    add x14, x14, #1
51: cbz x28, 52f                    // drop trailing zeros
    sub x9, x28, #1
    ldrb w9, [x14, x9]
    cmp w9, #'0'
    b.ne 52f
    sub x28, x28, #1
    b 51b
52: STQ x14, SQT_FPD_Z, x9
    STQ x28, SQT_FPD_N, x9
    STQ x13, SQT_FPD_IDP, x9
    LEAVE

// Lmul_rr — rr (x22, x23) *= constant at x9 (inside Lfpdecode / Latof)
Lmul_rr:
    mov x16, x30
    mov x0, x22
    mov x1, x23
    ldp x2, x3, [x9]
    bl Lld_mul
    mov x22, x0
    mov x23, x1
    ret x16

// ---------------------------------------------------------------------------
//  (bits, rc) _sqlu_atof(ptr, len) — sqlite3AtoF (UTF-8)
// ---------------------------------------------------------------------------
FN _sqlu_atof
    ENTER
    mov x19, x0                     // z
    add x20, x0, x1                 // zEnd
    mov x21, #1                     // sign
    mov x22, #0                     // s
    mov x23, #0                     // d
    mov x24, #1                     // esign
    mov x25, #0                     // e
    mov x26, #1                     // eValid
    mov x27, #0                     // nDigit
    mov x28, #1                     // eType
    cbz x1, Latof_zero_rc
1:  cmp x19, x20                    // leading spaces
    b.hs Latof_zero_rc
    ldrb w9, [x19]
    bl Lisspace
    cbz x0, 2f
    add x19, x19, #1
    b 1b
2:  cmp w9, #'-'
    b.ne 3f
    mov x21, #-1
    add x19, x19, #1
    b 4f
3:  cmp w9, #'+'
    b.ne 4f
    add x19, x19, #1
4:  // significand digits
    MOV64 x10, 0x1999999999999998     // (LARGEST_UINT64-9)/10
5:  cmp x19, x20
    b.hs Latof_calc
    ldrb w9, [x19]
    sub w11, w9, #'0'
    cmp w11, #9
    b.hi 7f
    mov x12, #10
    madd x22, x22, x12, x11
    add x19, x19, #1
    add x27, x27, #1
    cmp x22, x10
    b.lo 5b
6:  cmp x19, x20                    // skip non-significant digits
    b.hs 5b
    ldrb w9, [x19]
    sub w11, w9, #'0'
    cmp w11, #9
    b.hi 5b
    add x19, x19, #1
    add x23, x23, #1
    b 6b
7:  cmp w9, #'.'
    b.ne 9f
    add x19, x19, #1
    add x28, x28, #1
8:  cmp x19, x20
    b.hs Latof_calc
    ldrb w9, [x19]
    sub w11, w9, #'0'
    cmp w11, #9
    b.hi 9f
    add x19, x19, #1
    cmp x22, x10
    b.hs 8b
    mov x12, #10
    madd x22, x22, x12, x11
    sub x23, x23, #1
    add x27, x27, #1
    b 8b
9:  cmp x19, x20
    b.hs Latof_calc
    ldrb w9, [x19]
    orr w11, w9, #0x20
    cmp w11, #'e'
    b.ne 13f
    add x19, x19, #1
    mov x26, #0
    add x28, x28, #1
    cmp x19, x20
    b.hs Latof_calc
    ldrb w9, [x19]
    cmp w9, #'-'
    b.ne 10f
    mov x24, #-1
    add x19, x19, #1
    b 11f
10: cmp w9, #'+'
    b.ne 11f
    add x19, x19, #1
11: cmp x19, x20
    b.hs 13f
    ldrb w9, [x19]
    sub w11, w9, #'0'
    cmp w11, #9
    b.hi 13f
    mov x12, #10000
    cmp x25, x12
    b.ge 12f
    mov x12, #10
    madd x25, x25, x12, x11
    b 121f
12: mov x25, #10000
121:add x19, x19, #1
    mov x26, #1
    b 11b
13: cmp x19, x20                    // trailing spaces
    b.hs Latof_calc
    ldrb w9, [x19]
    bl Lisspace
    cbz x0, Latof_calc
    add x19, x19, #1
    b 13b
Latof_calc:
    // x22 = s, exponent = e*esign + d
    cbnz x22, 1f
    mov x0, #0
    cmp x21, #0
    b.ge Latof_ret
    mov x0, #0x8000000000000000
    b Latof_ret
1:  mul x25, x25, x24
    add x25, x25, x23               // e
    MOV64 x10, 0x1999999999999999     // LARGEST_UINT64/10
2:  cmp x25, #0
    b.le 3f
    cmp x22, x10
    b.hs 3f
    mov x12, #10
    mul x22, x22, x12
    sub x25, x25, #1
    b 2b
3:  mov x12, #10
4:  cmp x25, #0
    b.ge 5f
    udiv x13, x22, x12
    msub x14, x13, x12, x22
    cbnz x14, 5f
    mov x22, x13
    add x25, x25, #1
    b 4b
5:  cbnz x25, 6f
    ucvtf d0, x22
    fmov x0, d0
    b 9f
6:  clz x9, x22                     // r = (long double)s, exact
    lsl x22, x22, x9
    neg x23, x9
    cmp x25, #0
    b.lt 65f
61: cmp x25, #100
    b.lt 62f
    sub x25, x25, #100
    LA x9, ld_1e100
    bl Lmul_rr
    b 61b
62: cmp x25, #10
    b.lt 63f
    sub x25, x25, #10
    LA x9, ld_1e10
    bl Lmul_rr
    b 62b
63: cmp x25, #1
    b.lt 7f
    sub x25, x25, #1
    LA x9, ld_1e1
    bl Lmul_rr
    b 63b
65: cmn x25, #100
    b.gt 66f
    add x25, x25, #100
    LA x9, ld_1em100
    bl Lmul_rr
    b 65b
66: cmn x25, #10
    b.gt 67f
    add x25, x25, #10
    LA x9, ld_1em10
    bl Lmul_rr
    b 66b
67: cmn x25, #1
    b.gt 7f
    add x25, x25, #1
    LA x9, ld_1em1
    bl Lmul_rr
    b 67b
7:  // r > DBL_MAX (0xfffffffffffff800 * 2^960) → +Inf, else (double)r
    mov x9, #960
    cmp x23, x9
    b.gt 8f
    b.lt 71f
    mov x9, #0xfffffffffffff800
    cmp x22, x9
    b.hi 8f
71: mov x0, x22
    mov x1, x23
    bl Lld_to_double
    b 9f
8:  mov x0, #0x7ff0000000000000
9:  cmp x21, #0
    b.ge Latof_ret
    eor x0, x0, #0x8000000000000000
Latof_ret:
    // rc: whole text a number → eType; a valid prefix → -1; else 0
    mov x1, #0
    cmp x19, x20
    b.ne 2f
    cbz x27, 2f
    cbz x26, 2f
    cmp x28, #0
    b.le 2f
    mov x1, x28
    LEAVE
2:  cmp x28, #2
    b.lt 3f
    cbz x27, 3f
    cmp x28, #3
    b.eq 4f
    cbz x26, 3f
4:  mov x1, #-1
3:  LEAVE
Latof_zero_rc:
    mov x0, #0
    mov x1, #0
    LEAVE

// 0/1 Lisspace(w9) — leaf; sqlite3Isspace: space, \t \n \v \f \r
Lisspace:
    mov x0, #1
    cmp w9, #' '
    b.eq 1f
    sub w11, w9, #9
    cmp w11, #4
    b.ls 1f
    mov x0, #0
1:  ret

// ---------------------------------------------------------------------------
//  accumulator
// ---------------------------------------------------------------------------

// ok Lacc_reserve(acc, n) — room for n more bytes
Lacc_reserve:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    mov x19, x0
    ldr x9, [x0, #ACC_ERR]
    cbnz x9, 8f
    ldp x10, x11, [x0, #ACC_LEN]     // len, cap
    add x12, x10, x1
    cmp x12, x11
    b.ls 7f
    MOV64 x9, 1000000000            // SQLITE_LIMIT_LENGTH: MEMORY_ITEM_MAX
    LDG x13, _mem_item_max          // (over it: TOOBIG, the result is NULL)
    cmp x13, x9
    csel x9, x13, x9, lo
    cmp x12, x9
    b.hs 8f
    mov x0, x11
    add x1, x12, #64
    bl _mem_grow
    mov x20, x0
    bl _arena_alloc
    cbnz x0, 6f
    bl _arena_error                 // MEMORY_LIMIT: "out of memory"
    cmp x0, #MEM_E_ITEM
    b.eq 8f
    bl _sql_throw_nomem
6:
    mov x21, x0
    ldr x1, [x19, #ACC_PTR]
    ldr x2, [x19, #ACC_LEN]
    bl _mem_copy
    str x21, [x19, #ACC_PTR]
    str x20, [x19, #ACC_CAP]
7:  mov x0, #1
    b 9f
8:  mov x9, #1
    str x9, [x19, #ACC_ERR]
    mov x0, #0
9:  ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// Lacc_append(acc, src, n) — sqlite3_str_append (marks the result non-NULL)
Lacc_append:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    str x21, [sp, #32]
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x9, #1
    str x9, [x0, #ACC_USED]
    mov x1, x2
    bl Lacc_reserve
    cbz x0, 9f
    ldp x0, x9, [x19, #ACC_PTR]
    add x0, x0, x9
    add x9, x9, x21
    str x9, [x19, #ACC_LEN]
    mov x1, x20
    mov x2, x21
    bl _mem_copy
9:  ldp x19, x20, [sp, #16]
    ldr x21, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// Lacc_pad(acc, n, ch) — sqlite3_str_appendchar (n <= 0: nothing)
Lacc_pad:
    cmp x1, #0
    b.le 2f
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    str x21, [sp, #32]
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x9, #1
    str x9, [x0, #ACC_USED]
    bl Lacc_reserve
    cbz x0, 1f
    ldp x9, x10, [x19, #ACC_PTR]
    add x9, x9, x10
    add x10, x10, x20
    str x10, [x19, #ACC_LEN]
3:  strb w21, [x9], #1
    subs x20, x20, #1
    b.ne 3b
1:  ldp x19, x20, [sp, #16]
    ldr x21, [sp, #32]
    ldp x29, x30, [sp], #48
2:  ret

// ---------------------------------------------------------------------------
//  (ptr, len) _sqlu_flt_fmt(bits, precision, flags, width) — the etFLOAT /
//  etEXP / etGENERIC branch of sqlite3_str_vappendf, rendered into the arena
//  (precision < 0 = default 6). ptr 0 when out of memory.
// ---------------------------------------------------------------------------
FN _sqlu_flt_fmt
    ENTER
    sub sp, sp, #32
    mov x19, x0
    mov x20, x1                     // precision
    mov x21, x2                     // flags
    mov x22, x3                     // width
    lsr x23, x21, #24
    and x23, x23, #0xff             // conversion char
    // xtype: 'f' FLOAT; 'e'/'E' EXP; 'g'/'G' GENERIC. Exponent char:
    mov w9, #'e'
    cmp w23, #'E'
    b.eq 1f
    cmp w23, #'G'
    b.ne 2f
1:  mov w9, #'E'
2:  str x9, [sp]                    // exponent letter
    mov x24, #ET_FLOAT
    cmp w23, #'f'
    b.eq 3f
    mov x24, #ET_EXP
    orr w9, w23, #0x20
    cmp w9, #'e'
    b.eq 3f
    mov x24, #ET_GENERIC
3:  cmp x20, #0
    b.ge 4f
    mov x20, #6
4:  MOV64 x9, FP_LIMIT
    cmp x20, x9
    csel x20, x9, x20, gt
    // iRound
    cmp x24, #ET_FLOAT
    b.ne 5f
    neg x1, x20
    b 7f
5:  cmp x24, #ET_GENERIC
    b.ne 6f
    cmp x20, #0
    csinc x20, x20, xzr, ne         // precision 0 → 1
    mov x1, x20
    b 7f
6:  add x1, x20, #1
7:  mov x0, x19
    mov x2, #16
    tst x21, #FF_ALT2
    b.eq 8f
    mov x2, #26
8:  bl Lfpdecode
    LDQ x9, SQT_FPD_SPEC
    cbz x9, 20f
    // Inf / NaN
    cmp x9, #2
    b.ne 10f
    LA x0, s_nan
    mov x1, #3
    tst x21, #FF_ZERO
    b.eq Lff_copy
    LA x0, s_null
    mov x1, #4
    b Lff_copy
10: tst x21, #FF_ZERO
    b.eq 11f
    LAQ x9, SQT_FPD_BUF                  // zero pad: 9e+999 style
    mov w10, #'9'
    strb w10, [x9]
    STQ x9, SQT_FPD_Z, x10
    mov x9, #1
    STQ x9, SQT_FPD_N, x10
    mov x9, #1000
    STQ x9, SQT_FPD_IDP, x10
    b 20f
11: LAQ x9, SQT_FPD_BUF                  // "-Inf" / "+Inf" / " Inf" / "Inf"
    add x9, x9, #8
    LA x10, s_inf
    ldr w10, [x10]
    str w10, [x9]
    LDQ x10, SQT_FPD_SIGN
    mov x0, x9
    mov x1, #4
    cmp x10, #'-'
    b.eq Lff_copy
    ubfx x10, x21, #8, #8
    cbz x10, 12f
    strb w10, [x9]
    b Lff_copy
12: add x0, x9, #1
    mov x1, #3
    b Lff_copy
20: // prefix
    ubfx x25, x21, #8, #8
    LDQ x9, SQT_FPD_SIGN
    cmp x9, #'-'
    b.ne 21f
    mov x25, #'-'
21: LDQ x26, SQT_FPD_IDP
    sub x27, x26, #1                // exp
    cmp x24, #ET_GENERIC
    b.ne 23f
    cmp x20, #0
    b.le 22f
    sub x20, x20, #1
22: // flag_rtz = !alternateform; EXP when exp < -4 || exp > precision
    tst x21, #FF_ALT
    cset x28, eq
    cmn x27, #4
    b.lt 221f
    cmp x27, x20
    b.gt 221f
    sub x20, x20, x27
    mov x24, #ET_FLOAT
    b 24f
221:mov x24, #ET_EXP
    b 24f
23: tst x21, #FF_ALT2
    cset x28, ne
24: str x28, [sp, #8]               // rtz
    mov x27, #0                     // e2
    cmp x24, #ET_EXP
    b.eq 25f
    sub x27, x26, #1
25: // buffer: MAX(e2,0) + precision + width + 15 (+ thousands)
    cmp x27, #0
    csel x0, x27, xzr, gt
    add x0, x0, x20
    add x0, x0, x22
    add x0, x0, #16
    ubfx x9, x21, #16, #8
    cbz x9, 26f
    cmp x27, #0
    b.le 26f
    add x9, x27, #2
    mov x10, #3
    udiv x9, x9, x10
    add x0, x0, x9
26: bl _arena_alloc
    cbz x0, Lff_fail
    str x0, [sp, #16]               // zOut
    mov x9, x0                      // bufpt
    // flag_dp
    cmp x20, #0
    cset x11, gt
    tst x21, #FF_ALT
    csinc x11, x11, xzr, eq
    tst x21, #FF_ALT2
    csinc x11, x11, xzr, eq
    str x11, [sp, #24]
    cbz x25, 27f
    strb w25, [x9], #1
27: LDQ x12, SQT_FPD_Z
    LDQ x13, SQT_FPD_N
    mov x14, #0                     // j
    ubfx x15, x21, #16, #8          // thousands char
    tbz x27, #63, 28f
    mov w10, #'0'
    strb w10, [x9], #1
    b 30f
28: // for(; e2>=0; e2--): digit, then ',' when e2%3==0 && e2>1
    mov w10, #'0'
    cmp x14, x13
    b.ge 29f
    ldrb w10, [x12, x14]
    add x14, x14, #1
29: strb w10, [x9], #1
    cbz x15, 291f
    cmp x27, #1
    b.le 291f
    mov x10, #3
    udiv x16, x27, x10
    msub x16, x16, x10, x27
    cbnz x16, 291f
    strb w15, [x9], #1
291:sub x27, x27, #1
    tbz x27, #63, 28b
30: ldr x11, [sp, #24]
    cbz x11, 31f
    mov w10, #'.'
    strb w10, [x9], #1
31: add x27, x27, #1                // for(e2++; e2<0 && precision>0; ...)
32: tbz x27, #63, 33f
    cmp x20, #0
    b.le 33f
    mov w10, #'0'
    strb w10, [x9], #1
    sub x20, x20, #1
    add x27, x27, #1
    b 32b
33: cmp x20, #0
    b.le 35f
    sub x20, x20, #1
    mov w10, #'0'
    cmp x14, x13
    b.ge 34f
    ldrb w10, [x12, x14]
    add x14, x14, #1
34: strb w10, [x9], #1
    b 33b
35: ldr x10, [sp, #8]               // rtz && dp: strip zeros
    cbz x10, 38f
    ldr x11, [sp, #24]
    cbz x11, 38f
36: ldurb w10, [x9, #-1]
    cmp w10, #'0'
    b.ne 37f
    sub x9, x9, #1
    b 36b
37: cmp w10, #'.'
    b.ne 38f
    tst x21, #FF_ALT2
    b.eq 371f
    mov w10, #'0'
    strb w10, [x9], #1
    b 38f
371:sub x9, x9, #1
38: cmp x24, #ET_EXP
    b.ne 40f
    sub x10, x26, #1                // exp = iDP - 1
    ldr x11, [sp]
    strb w11, [x9], #1
    mov w11, #'+'
    tbz x10, #63, 39f
    mov w11, #'-'
    neg x10, x10
39: strb w11, [x9], #1
    mov x12, #10
    cmp x10, #100
    b.lt 391f
    mov x13, #100
    udiv x14, x10, x13
    add w15, w14, #'0'
    strb w15, [x9], #1
    msub x10, x14, x13, x10
391:udiv x14, x10, x12
    add w15, w14, #'0'
    strb w15, [x9], #1
    msub x14, x14, x12, x10
    add w15, w14, #'0'
    strb w15, [x9], #1
40: ldr x0, [sp, #16]
    sub x1, x9, x0                  // length
    // zero padding (not left-justified, shorter than width)
    tst x21, #FF_ZERO
    b.eq 49f
    tst x21, #FF_LEFT
    b.ne 49f
    cmp x1, x22
    b.ge 49f
    sub x10, x22, x1                // nPad
    mov x11, x22                    // for(i=width; i>=nPad; i--) bufpt[i] = bufpt[i-nPad]
41: cmp x11, x10
    b.lt 42f
    sub x12, x11, x10
    ldrb w13, [x0, x12]
    strb w13, [x0, x11]
    sub x11, x11, #1
    b 41b
42: cmp x25, #0
    cset x11, ne
    mov w13, #'0'
43: cbz x10, 44f
    strb w13, [x0, x11]
    add x11, x11, #1
    sub x10, x10, #1
    b 43b
44: mov x1, x22
49: add sp, sp, #32
    LEAVE
Lff_copy:
    // a constant string: copy it into the arena
    mov x19, x0
    mov x20, x1
    add x0, x1, #1
    bl _arena_alloc
    cbz x0, Lff_fail
    mov x21, x0
    mov x1, x19
    mov x2, x20
    bl _mem_copy
    mov x0, x21
    mov x1, x20
    add sp, sp, #32
    LEAVE
Lff_fail:
    mov x0, #0
    mov x1, #0
    add sp, sp, #32
    LEAVE

// (ptr, len) _sqlu_flt_text(bits) — "%!.15g", SQLite's REAL → TEXT
FN _sqlu_flt_text
    mov x1, #15
    MOV64 x2, (FF_ALT2 | ('g' << 24))
    mov x3, #0
    b _sqlu_flt_fmt

// ---------------------------------------------------------------------------
//  The printf engine: Lvprintf(acc, fmtz, argv, argc) — sqlite3_str_vappendf
//  with SQLITE_PRINTF_SQLFUNC arguments (fmtz is NUL-terminated)
// ---------------------------------------------------------------------------
// frame locals
.equ PF_WIDTH,  0
.equ PF_PREC,   8
.equ PF_FLAGS,  16
.equ PF_LONG,   24
.equ PF_LEN,    32
.equ PF_INFO,   40
.equ PF_PREFIX, 48
.equ PF_TMP,    56
.equ PF_BUF,    64          // 16-byte scratch (etCHARX / etPERCENT)
.equ PF_FRAME,  96

Lvprintf:
    ENTER
    sub sp, sp, #PF_FRAME
    mov x19, x0                     // acc
    mov x20, x1                     // fmt
    mov x21, x2                     // argv
    mov x22, x3                     // argc
    mov x23, #0                     // nUsed
Lpf_loop:
    ldrb w24, [x20]
    cbz w24, Lpf_done
    cmp w24, #'%'
    b.eq 2f
    mov x25, x20
1:  add x20, x20, #1
    ldrb w9, [x20]
    cbz w9, 11f
    cmp w9, #'%'
    b.ne 1b
11: mov x0, x19
    mov x1, x25
    sub x2, x20, x25
    bl Lacc_append
    ldrb w9, [x20]
    cbz w9, Lpf_done
2:  add x20, x20, #1
    ldrb w24, [x20]
    cbnz w24, 3f
    mov x0, x19
    LA x1, s_pct
    mov x2, #1
    bl Lacc_append
    b Lpf_done
3:  // flags
    mov x25, #0                     // width
    mov x26, #-1                    // precision
    mov x27, #0                     // flags
    str xzr, [sp, #PF_LONG]
4:  cmp w24, #'-'
    b.ne 41f
    orr x27, x27, #FF_LEFT
    b 49f
41: cmp w24, #'+'
    b.ne 42f
    bic x27, x27, #0xff00
    mov x9, #'+'
    bfi x27, x9, #8, #8
    b 49f
42: cmp w24, #' '
    b.ne 43f
    bic x27, x27, #0xff00
    mov x9, #' '
    bfi x27, x9, #8, #8
    b 49f
43: cmp w24, #'#'
    b.ne 44f
    orr x27, x27, #FF_ALT
    b 49f
44: cmp w24, #'!'
    b.ne 45f
    orr x27, x27, #FF_ALT2
    b 49f
45: cmp w24, #'0'
    b.ne 46f
    orr x27, x27, #FF_ZERO
    b 49f
46: cmp w24, #','
    b.ne 47f
    mov x9, #','
    bfi x27, x9, #16, #8
    b 49f
47: cmp w24, #'l'
    b.ne 50f
    mov x9, #1
    add x20, x20, #1
    ldrb w24, [x20]
    cmp w24, #'l'
    b.ne 471f
    add x20, x20, #1
    ldrb w24, [x20]
    mov x9, #2
471:str x9, [sp, #PF_LONG]
    b Lpf_conv                      // done
50: sub w9, w24, #'1'
    cmp w9, #8
    b.hi 55f
    sub w10, w24, #'0'              // width digits (u32 arithmetic)
51: add x20, x20, #1
    ldrb w24, [x20]
    sub w9, w24, #'0'
    cmp w9, #9
    b.hi 52f
    mov w11, #10
    madd w10, w10, w11, w9
    b 51b
52: and x25, x10, #0x7fffffff
    cmp w24, #'.'
    b.eq 53f
    cmp w24, #'l'
    b.ne Lpf_conv                   // done
53: sub x20, x20, #1
    b 49f
55: cmp w24, #'*'
    b.ne 60f
    bl Lpf_int_arg
    sxtw x25, w0
    tbz x25, #63, 56f
    orr x27, x27, #FF_LEFT
    MOV64 x9, -2147483647
    cmp x25, x9
    neg x25, x25
    csel x25, x25, xzr, ge
56: ldrb w24, [x20, #1]
    cmp w24, #'.'
    b.eq 49f
    cmp w24, #'l'
    b.eq 49f
    add x20, x20, #1
    ldrb w24, [x20]
    b Lpf_conv
60: cmp w24, #'.'
    b.ne Lpf_conv                   // default: done
    add x20, x20, #1
    ldrb w24, [x20]
    cmp w24, #'*'
    b.ne 62f
    bl Lpf_int_arg
    sxtw x26, w0
    tbz x26, #63, 61f
    MOV64 x9, -2147483647
    cmp x26, x9
    neg x26, x26
    mov x10, #-1
    csel x26, x26, x10, ge
61: add x20, x20, #1
    ldrb w24, [x20]
    b 64f
62: mov w10, #0
63: sub w9, w24, #'0'
    cmp w9, #9
    b.hi 631f
    mov w11, #10
    madd w10, w10, w11, w9
    add x20, x20, #1
    ldrb w24, [x20]
    b 63b
631:and x26, x10, #0x7fffffff
64: cmp w24, #'l'
    b.ne Lpf_conv
    sub x20, x20, #1
49: add x20, x20, #1                // while( !done && (c=*++fmt)!=0 )
    ldrb w24, [x20]
    cbnz w24, 4b
Lpf_conv:
    // find the conversion
    LA x9, fmtinfo
1:  ldrb w10, [x9]
    cbz w10, Lpf_done               // etINVALID: stop here
    cmp w10, w24
    b.eq 2f
    add x9, x9, #6
    b 1b
2:  str x9, [sp, #PF_INFO]
    ldrb w10, [x9, #3]              // type
    cmp w10, #ET_POINTER
    b.eq Lpf_int
    cmp w10, #ET_ORDINAL
    b.eq Lpf_int
    cmp w10, #ET_RADIX
    b.eq Lpf_int
    cmp w10, #ET_DECIMAL
    b.eq Lpf_int
    cmp w10, #ET_FLOAT
    b.lt 3f
    cmp w10, #ET_GENERIC
    b.le Lpf_float
3:  cmp w10, #ET_SIZE
    b.eq Lpf_size
    cmp w10, #ET_PERCENT
    b.eq Lpf_percent
    cmp w10, #ET_CHARX
    b.eq Lpf_charx
    cmp w10, #ET_STRING
    b.eq Lpf_string
    cmp w10, #ET_ESC1
    b.lt 4f
    cmp w10, #ET_ESC3
    b.le Lpf_escape
4:  b Lpf_done                      // %T %S: internal only → stop

// --- integers ---------------------------------------------------------------
Lpf_int:
    ldrb w10, [x9, #3]
    cmp w10, #ET_DECIMAL
    b.eq 1f
    bic x27, x27, #0xff0000         // cThousand = 0 (radix, ordinal, pointer)
1:  bl Lpf_int_arg
    mov x28, x0                     // longvalue
    mov x24, #0                     // prefix
    ldr x9, [sp, #PF_INFO]
    ldrb w10, [x9, #2]
    tbz w10, #0, 3f
    tbz x28, #63, 2f
    neg x28, x28
    mov x24, #'-'
    b 3f
2:  ubfx x24, x27, #8, #8
3:  cbnz x28, 4f
    bic x27, x27, #FF_ALT
4:  tst x27, #FF_ZERO
    b.eq 5f
    cmp x24, #0
    cset x9, ne
    sub x9, x25, x9
    cmp x26, x9
    csel x26, x9, x26, lt
5:  // buffer: precision + 10 + precision/3 (at least 70)
    mov x9, #3
    cmp x26, #0
    csel x10, x26, xzr, gt
    udiv x9, x10, x9
    add x0, x10, x9
    add x0, x0, #80
    str x0, [sp, #PF_TMP]
    bl _arena_alloc
    cbz x0, Lpf_oom
    ldr x9, [sp, #PF_TMP]
    add x9, x0, x9
    sub x9, x9, #1                  // bufpt = &zOut[nOut-1]
    str x9, [sp, #PF_LEN]           // end marker
    ldr x11, [sp, #PF_INFO]
    ldrb w12, [x11, #3]
    cmp w12, #ET_ORDINAL
    b.ne 7f
    mov x13, #10
    udiv x14, x28, x13
    msub x15, x14, x13, x28         // x = longvalue % 10
    udiv x16, x14, x13
    msub x16, x16, x13, x14         // (longvalue/10)%10
    cmp x15, #4
    b.hs 6f
    cmp x16, #1
    b.ne 61f
6:  mov x15, #0
61: LA x16, zord
    add x16, x16, x15, lsl #1
    ldrb w17, [x16, #1]
    strb w17, [x9, #-1]!
    ldrb w17, [x16]
    strb w17, [x9, #-1]!
7:  ldrb w13, [x11, #1]             // base
    ldrb w14, [x11, #4]             // charset
    LA x15, adigits
    add x15, x15, x14
8:  udiv x16, x28, x13
    msub x17, x16, x13, x28
    ldrb w17, [x15, x17]
    strb w17, [x9, #-1]!
    mov x28, x16
    cbnz x28, 8b
    ldr x10, [sp, #PF_LEN]
    sub x10, x10, x9                // length
9:  cmp x26, x10
    b.le 10f
    mov w17, #'0'
    strb w17, [x9, #-1]!
    add x10, x10, #1
    b 9b
10: ubfx x16, x27, #16, #8          // thousands
    cbz x16, 13f
    sub x12, x10, #1
    mov x13, #3
    udiv x14, x12, x13              // nn
    msub x15, x14, x13, x12
    add x15, x15, #1                // ix
    sub x9, x9, x14
    mov x12, #0                     // idx
11: cbz x14, 13f
    add x17, x12, x14
    ldrb w17, [x9, x17]
    strb w17, [x9, x12]
    sub x15, x15, #1
    cbnz x15, 12f
    add x12, x12, #1
    strb w16, [x9, x12]
    sub x14, x14, #1
    mov x15, #3
12: add x12, x12, #1
    b 11b
13: cbz x24, 14f
    strb w24, [x9, #-1]!
14: tst x27, #FF_ALT
    b.eq 16f
    ldr x11, [sp, #PF_INFO]
    ldrb w12, [x11, #5]
    cbz w12, 16f
    LA x13, aprefix
    add x13, x13, x12
15: ldrb w12, [x13], #1
    cbz w12, 16f
    strb w12, [x9, #-1]!
    b 15b
16: ldr x10, [sp, #PF_LEN]
    sub x10, x10, x9
    mov x28, x9
    str x10, [sp, #PF_LEN]
    b Lpf_out

// --- floats -----------------------------------------------------------------
Lpf_float:
    bl Lpf_real_arg
    ldr x9, [sp, #PF_INFO]
    ldrb w10, [x9]
    orr x2, x27, x10, lsl #24
    mov x1, x26
    mov x3, x25
    bl _sqlu_flt_fmt
    cbz x0, Lpf_oom
    mov x28, x0
    str x1, [sp, #PF_LEN]
    b Lpf_out

Lpf_size:
    LA x28, s_empty
    str xzr, [sp, #PF_LEN]
    mov x25, #0
    b Lpf_out

Lpf_percent:
    LA x28, s_pct
    mov x9, #1
    str x9, [sp, #PF_LEN]
    b Lpf_out

// --- %c ---------------------------------------------------------------------
Lpf_charx:
    bl Lpf_text_arg                 // (ptr, len, isnull)
    add x28, sp, #PF_BUF
    mov x10, #1
    strb wzr, [x28]
    cbnz x2, 3f
    mov w11, #0
    cbz x1, 1f
    ldrb w11, [x0]
1:  strb w11, [x28]
    and w12, w11, #0xc0
    cmp w12, #0xc0
    b.ne 3f
2:  cmp x10, #4
    b.ge 3f
    cmp x10, x1
    b.ge 3f
    ldrb w12, [x0, x10]
    and w13, w12, #0xc0
    cmp w13, #0x80
    b.ne 3f
    strb w12, [x28, x10]
    add x10, x10, #1
    b 2b
3:  str x10, [sp, #PF_LEN]
    cmp x26, #1
    b.le 6f
    // precision > 1: the character precision times
    sub x9, x26, #1
    sub x25, x25, x9
    cmp x25, #1
    b.le 4f
    tst x27, #FF_LEFT
    b.ne 4f
    mov x0, x19
    sub x1, x25, #1
    mov x2, #' '
    bl Lacc_pad
    mov x25, #0
4:  sub x26, x26, #1
    ldr x9, [sp, #PF_LEN]           // room for all copies at once (a size
    mul x1, x9, x26                 // over the limit fails here, at once)
    mov x0, x19
    bl Lacc_reserve
5:  cbz x26, 6f
    ldr x9, [x19, #ACC_ERR]
    cbnz x9, 6f
    mov x0, x19
    mov x1, x28
    ldr x2, [sp, #PF_LEN]
    bl Lacc_append
    sub x26, x26, #1
    b 5b
6:  orr x27, x27, #FF_ALT2
    b Lpf_adjust

// --- %s %z ------------------------------------------------------------------
Lpf_string:
    bl Lpf_text_arg
    mov x28, x0
    cbz x0, 1f
    cbz x2, 2f
1:  LA x28, s_empty
    mov x1, #0
2:  // strlen semantics: stop at a NUL
    mov x9, #0
3:  cmp x9, x1
    b.ge 4f
    ldrb w10, [x28, x9]
    cbz w10, 4f
    add x9, x9, #1
    b 3b
4:  mov x1, x9                      // available bytes
    tbnz x26, #63, 8f
    tst x27, #FF_ALT2
    b.eq 6f
    mov x9, #0                      // precision characters
    mov x10, x26
5:  cbz x10, 7f
    cmp x9, x1
    b.ge 7f
    ldrb w11, [x28, x9]
    add x9, x9, #1
    sub x10, x10, #1
    cmp w11, #0xc0
    b.lo 5b
51: cmp x9, x1
    b.ge 7f
    ldrb w11, [x28, x9]
    and w11, w11, #0xc0
    cmp w11, #0x80
    b.ne 5b
    add x9, x9, #1
    b 51b
6:  cmp x26, x1
    csel x9, x26, x1, lt
7:  mov x1, x9
8:  str x1, [sp, #PF_LEN]
    b Lpf_adjust

// --- %q %Q %w ----------------------------------------------------------------
Lpf_escape:
    ldr x9, [sp, #PF_INFO]
    ldrb w24, [x9, #3]              // type
    bl Lpf_text_arg
    mov x28, x0
    mov x12, #0                     // isnull
    cbz x0, 1f
    cbz x2, 2f
1:  mov x12, #1
    LA x28, s_pNULL
    mov x1, #6
    cmp w24, #ET_ESC2
    b.ne 2f
    LA x28, s_NULL
    mov x1, #4
2:  mov w13, #'\''
    cmp w24, #ET_ESC3
    b.ne 3f
    mov w13, #'"'
3:  // count: i bytes taken, n quotes (k = precision characters)
    mov x9, #0                      // i
    mov x10, #0                     // n
    mov x11, x26                    // k
4:  cbz x11, 7f
    cmp x9, x1
    b.ge 7f
    ldrb w14, [x28, x9]
    cbz w14, 7f
    cmp w14, w13
    b.ne 5f
    add x10, x10, #1
5:  tst x27, #FF_ALT2
    b.eq 6f
    and w15, w14, #0xc0
    cmp w15, #0xc0
    b.ne 6f
51: add x16, x9, #1
    cmp x16, x1
    b.ge 6f
    ldrb w15, [x28, x16]
    and w15, w15, #0xc0
    cmp w15, #0x80
    b.ne 6f
    mov x9, x16
    b 51b
6:  add x9, x9, #1
    sub x11, x11, #1
    b 4b
7:  stp x9, x12, [sp, #PF_TMP]       // PF_TMP, PF_BUF: i, isnull
    str x13, [sp, #PF_BUF + 8]
    add x0, x9, x10
    add x0, x0, #4
    bl _arena_alloc
    cbz x0, Lpf_oom
    ldp x9, x12, [sp, #PF_TMP]
    ldr x13, [sp, #PF_BUF + 8]
    mov x10, #0                     // j
    cbnz x12, 8f
    cmp w24, #ET_ESC2
    b.ne 8f
    strb w13, [x0, x10]
    add x10, x10, #1
8:  mov x11, #0
9:  cmp x11, x9
    b.ge 10f
    ldrb w14, [x28, x11]
    strb w14, [x0, x10]
    add x10, x10, #1
    cmp w14, w13
    b.ne 91f
    strb w14, [x0, x10]
    add x10, x10, #1
91: add x11, x11, #1
    b 9b
10: cbnz x12, 11f
    cmp w24, #ET_ESC2
    b.ne 11f
    strb w13, [x0, x10]
    add x10, x10, #1
11: mov x28, x0
    str x10, [sp, #PF_LEN]
    // fall through: adjust_width_for_utf8
Lpf_adjust:
    tst x27, #FF_ALT2
    b.eq Lpf_out
    cmp x25, #0
    b.le Lpf_out
    ldr x10, [sp, #PF_LEN]
1:  cbz x10, Lpf_out
    sub x10, x10, #1
    ldrb w11, [x28, x10]
    and w11, w11, #0xc0
    cmp w11, #0x80
    b.ne 1b
    add x25, x25, #1
    b 1b

// --- the field: x28 = text, PF_LEN = length, x25 = width ----------------------
Lpf_out:
    ldr x24, [sp, #PF_LEN]
    sub x25, x25, x24
    cmp x25, #0
    b.le 2f
    tst x27, #FF_LEFT
    b.ne 1f
    mov x0, x19
    mov x1, x25
    mov x2, #' '
    bl Lacc_pad
1:  mov x0, x19
    mov x1, x28
    mov x2, x24
    bl Lacc_append
    tst x27, #FF_LEFT
    b.eq 3f
    mov x0, x19
    mov x1, x25
    mov x2, #' '
    bl Lacc_pad
    b 3f
2:  mov x0, x19
    mov x1, x28
    mov x2, x24
    bl Lacc_append
3:  add x20, x20, #1
    b Lpf_loop
Lpf_oom:
    mov x9, #1
    str x9, [x19, #ACC_ERR]
Lpf_done:
    add sp, sp, #PF_FRAME
    LEAVE

// int Lpf_int_arg — getIntArg (uses x21 argv, x22 argc, x23 nUsed)
Lpf_int_arg:
    cmp x23, x22
    b.ge 1f
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x9, #24
    madd x9, x23, x9, x21
    add x23, x23, #1
    ldp x0, x1, [x9]
    ldr x2, [x9, #16]
    bl _sql_int
    ldp x29, x30, [sp], #16
    ret
1:  mov x0, #0
    ret

// bits Lpf_real_arg — getDoubleArg
Lpf_real_arg:
    cmp x23, x22
    b.ge 1f
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x9, #24
    madd x9, x23, x9, x21
    add x23, x23, #1
    ldp x0, x1, [x9]
    ldr x2, [x9, #16]
    bl _sql_real
    ldp x29, x30, [sp], #16
    ret
1:  mov x0, #0
    ret

// (ptr, len, isnull) Lpf_text_arg — getTextArg (no more arguments: NULL)
Lpf_text_arg:
    cmp x23, x22
    b.ge 1f
    mov x9, #24
    madd x0, x23, x9, x21
    add x23, x23, #1
    b _sqlu_text
1:  mov x0, #0
    mov x1, #0
    mov x2, #1
    ret

// ---------------------------------------------------------------------------
//  printf(FORMAT, ...) / format(FORMAT, ...) — printfFunc
// ---------------------------------------------------------------------------
FN _sqlf_printf
    ENTER
    sub sp, sp, #ACC_SIZE
    mov x19, x0
    mov x20, x1
    cmp x20, #1
    b.lt 8f
    bl _sqlu_text
    cbnz x2, 8f
    mov x21, x0
    mov x22, x1
    add x0, x1, #1                  // a NUL-terminated copy
    bl _arena_alloc
    cbz x0, 8f
    mov x23, x0
    mov x1, x21
    mov x2, x22
    bl _mem_copy
    strb wzr, [x0]
    stp xzr, xzr, [sp]
    stp xzr, xzr, [sp, #16]
    stp xzr, xzr, [sp, #32]
    mov x0, sp
    mov x1, x23
    add x2, x19, #24
    sub x3, x20, #1
    bl Lvprintf
    ldr x9, [sp, #ACC_ERR]
    cbnz x9, 8f
    ldr x9, [sp, #ACC_USED]
    cbz x9, 8f
    mov x0, #V_STR
    ldp x1, x2, [sp]
    add sp, sp, #ACC_SIZE
    LEAVE
8:  mov x0, #V_NULL
    add sp, sp, #ACC_SIZE
    LEAVE

// ---------------------------------------------------------------------------
//  quote(X) — sqlite3QuoteValue
// ---------------------------------------------------------------------------
FN _sqlf_quote
    ENTER
    mov x19, x0
    mov x28, x2
    ldp x20, x21, [x0]
    ldr x22, [x0, #16]
    cmp x20, #V_FLOAT
    b.eq Lq_real
    cmp x20, #V_INT
    b.eq Lq_int
    cmp x20, #V_BLOB
    b.eq Lq_blob
    cmp x20, #V_STR
    b.eq Lq_text
    mov x0, #V_STR
    LA x1, s_NULL
    mov x2, #4
    LEAVE
Lq_int:
    mov x0, x20
    mov x1, x21
    mov x2, x22
    bl _sql_to_text
    LEAVE
Lq_real:
    // "%!0.15g"; when that does not read back exactly, "%!0.20e"
    mov x0, x21
    mov x1, #15
    MOV64 x2, (FF_ALT2 | FF_ZERO | ('g' << 24))
    mov x3, #0
    bl _sqlu_flt_fmt
    cbz x0, 8f
    mov x23, x0
    mov x24, x1
    bl _sqlu_atof
    cmp x0, x21
    b.eq 1f
    fmov d0, x0                     // r1 != r2 as doubles (0.0 == -0.0)
    fmov d1, x21
    fcmp d0, d1
    b.eq 1f
    mov x0, x21
    mov x1, #20
    MOV64 x2, (FF_ALT2 | FF_ZERO | ('e' << 24))
    mov x3, #0
    bl _sqlu_flt_fmt
    cbz x0, 8f
    mov x23, x0
    mov x24, x1
1:  mov x0, #V_STR
    mov x1, x23
    mov x2, x24
    LEAVE
Lq_blob:
    lsl x0, x22, #1
    add x0, x0, #3
    mov x1, x28
    bl _sqlu_alloc
    cbz x0, 8f
    mov x23, x0
    mov w9, #'X'
    strb w9, [x0], #1
    mov w9, #'\''
    strb w9, [x0], #1
    LA x10, adigits
    mov x11, #0
2:  cmp x11, x22
    b.ge 3f
    ldrb w12, [x21, x11]
    lsr w13, w12, #4
    ldrb w13, [x10, x13]
    strb w13, [x0], #1
    and w13, w12, #15
    ldrb w13, [x10, x13]
    strb w13, [x0], #1
    add x11, x11, #1
    b 2b
3:  mov w9, #'\''
    strb w9, [x0], #1
    mov x1, x23
    sub x2, x0, x23
    mov x0, #V_STR
    LEAVE
Lq_text:
    // "%Q": up to the first NUL, ' doubled, in quotes
    mov x9, #0
    mov x10, #0                     // quotes
4:  cmp x9, x22
    b.ge 5f
    ldrb w11, [x21, x9]
    cbz w11, 5f
    cmp w11, #'\''
    cinc x10, x10, eq
    add x9, x9, #1
    b 4b
5:  mov x24, x9
    add x0, x9, x10
    add x0, x0, #2
    mov x1, x28
    bl _sqlu_alloc
    cbz x0, 8f
    mov x23, x0
    mov w12, #'\''
    strb w12, [x0], #1
    mov x9, #0
6:  cmp x9, x24
    b.ge 7f
    ldrb w11, [x21, x9]
    strb w11, [x0], #1
    cmp w11, #'\''
    b.ne 61f
    strb w11, [x0], #1
61: add x9, x9, #1
    b 6b
7:  strb w12, [x0], #1
    mov x1, x23
    sub x2, x0, x23
    mov x0, #V_STR
    LEAVE
8:  mov x0, #V_NULL
    LEAVE
