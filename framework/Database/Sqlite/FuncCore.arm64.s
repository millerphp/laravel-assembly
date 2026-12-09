// ============================================================================
//  SQL function library — core scalar functions (AArch64).
//  Contract: framework/View/ENGINE.md, "SQL engine" → "Function library";
//  table: framework/Database/Sqlite/functions.s. SQLite 3.45.2's func.c
//  semantics, function by function (comments name the C function mirrored).
//
//  Handlers: (t,a,b) _sqlf_<name>(argv, argc, ctx). Shared helpers for the
//  other Func* files:
//    (ptr, len, isnull) _sqlu_text(slot*)      sqlite3_value_text + bytes
//    ptr               _sqlu_alloc(n, ctx)      arena, n+1 bytes; 0 + "out of memory"
//    (cp, next)        _sqlu_utf8_read(p, end)  sqlite3Utf8Read (lenient)
//    end               _sqlu_utf8_put(dst, cp)  1-4 bytes (no validation)
//    (t,a,b)           _sqlu_numeric(slot*)     sqlite3_value_numeric_type's value
//    -1/0/1            _sqlu_wrong_args(ctx)    "wrong number of arguments to function X()"
// ============================================================================
.include "laravel.inc"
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

.equ MAX_LENGTH, 1000000000         // SQLITE_MAX_LENGTH

// load slot \idx of the argv array in \base into \rt, \ra, \rb
// (rb is loaded first, so base may be rt; base must not be rb)
.macro LDSLOT base, idx, rt, ra, rb
    ldr \rb, [\base, #((\idx) * 24 + 16)]
    ldp \rt, \ra, [\base, #((\idx) * 24)]
.endm

SECTION_CSTRING
l_overflow:  .asciz "integer overflow"
l_toobig:    .asciz "string or blob too big"
l_nomem:     .asciz "out of memory"
l_version:   .asciz "3.45.2"
l_t_null:    .asciz "null"
l_t_int:     .asciz "integer"
l_t_real:    .asciz "real"
l_t_text:    .asciz "text"
l_t_blob:    .asciz "blob"
l_likeli:    .asciz "second argument to likelihood() must be a constant between 0.0 and 1.0"
l_hexdig:    .asciz "0123456789ABCDEF"

SECTION_TEXT

// ---------------------------------------------------------------------------
//  helpers
// ---------------------------------------------------------------------------

// (ptr, len, isnull) _sqlu_text(slot*) — the value as TEXT bytes (BLOB: the
// same bytes); NULL → (0, 0, 1)
FN _sqlu_text
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    ldp x9, x1, [x0]
    ldr x2, [x0, #16]
    cmp x9, #V_STR
    b.eq 1f
    cmp x9, #V_BLOB
    b.eq 1f
    cbz x9, 2f
    cmp x9, #V_FLOAT
    b.eq 3f
    mov x0, x9
    bl _sql_to_text
    cbz x0, 2f
1:  mov x0, x1
    mov x1, x2
    mov x2, #0
    ldp x29, x30, [sp], #16
    ret
2:  mov x0, #0
    mov x1, #0
    mov x2, #1
    ldp x29, x30, [sp], #16
    ret
3:  mov x0, x1                      // REAL: SQLite's exact "%!.15g"
    bl _sqlu_flt_text
    mov x2, #0
    ldp x29, x30, [sp], #16
    ret

// ptr _sqlu_alloc(n, ctx) — n+1 arena bytes; 0 (and the error set) when the
// request is too big — above MEMORY_ITEM_MAX, our SQLITE_LIMIT_LENGTH:
// "string or blob too big" — or the memory manager refuses (MEMORY_LIMIT:
// "out of memory")
FN _sqlu_alloc
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x1
    MOV64 x9, MAX_LENGTH
    cmp x0, x9
    b.hi 2f
    LDG x9, _mem_item_max
    cmp x0, x9
    b.hs 2f                         // n + 1 bytes would be above it
    add x0, x0, #1
    bl _arena_alloc
    cbz x0, 3f
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret
2:  LA x1, l_toobig
    mov x9, #18                     // SQLITE_TOOBIG
    b 5f
3:  LA x1, l_nomem
    mov x9, #SQ_NOMEM
5:  str x9, [sp, #24]
    str x1, [sp, #-16]!
    mov x0, x19
    bl _sql_error
    ldr x1, [sp], #16
    cbz x19, 4f                     // the code too, when this message won
    ldr x10, [x19, #CTX_ERR]
    cmp x10, x1
    b.ne 4f
    ldr x9, [sp, #24]
    str x9, [x19, #CTX_ERRCODE]
4:  mov x0, #0
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// (cp, next) _sqlu_utf8_read(p, end) — leaf; sqlite3Utf8Read bounded by end
// (p < end): a lead byte >= 0xc0 takes every following 10xxxxxx byte; the
// result is U+FFFD when overlong-ish (< 0x80), a surrogate or xFFFE/xFFFF
FN _sqlu_utf8_read
    ldrb w9, [x0], #1
    cmp w9, #0xc0
    b.lo 9f
    // sqlite3Utf8Trans1: keep the low bits of the lead byte
    mov w10, #0x1f
    cmp w9, #0xe0
    b.lo 1f
    mov w10, #0x0f
    cmp w9, #0xf0
    b.lo 1f
    mov w10, #0x07
    cmp w9, #0xf8
    b.lo 1f
    mov w10, #0x03
    cmp w9, #0xfc
    b.lo 1f
    mov w10, #0x01
    cmp w9, #0xfe
    b.lo 1f
    mov w10, #0
1:  and w9, w9, w10
2:  cmp x0, x1
    b.hs 3f
    ldrb w10, [x0]
    and w11, w10, #0xc0
    cmp w11, #0x80
    b.ne 3f
    and w10, w10, #0x3f
    add w9, w10, w9, lsl #6
    add x0, x0, #1
    b 2b
3:  cmp w9, #0x80
    b.lo 4f
    and w10, w9, #0xfffff800
    mov w11, #0xd800
    cmp w10, w11
    b.eq 4f
    and w10, w9, #0xfffffffe
    mov w11, #0xfffe
    cmp w10, w11
    b.eq 4f
9:  mov x1, x0
    mov x0, x9
    ret
4:  mov w9, #0xfffd
    b 9b

// end _sqlu_utf8_put(dst, cp) — leaf; WRITE_UTF8 (cp < 0x200000)
FN _sqlu_utf8_put
    cmp x1, #0x80
    b.hs 1f
    strb w1, [x0], #1
    ret
1:  cmp x1, #0x800
    b.hs 2f
    lsr x9, x1, #6
    orr w9, w9, #0xc0
    strb w9, [x0], #1
    b 5f
2:  cmp x1, #0x10000
    b.hs 3f
    lsr x9, x1, #12
    orr w9, w9, #0xe0
    strb w9, [x0], #1
    b 4f
3:  lsr x9, x1, #18
    and w9, w9, #0x07
    orr w9, w9, #0xf0
    strb w9, [x0], #1
    lsr x9, x1, #12
    and w9, w9, #0x3f
    orr w9, w9, #0x80
    strb w9, [x0], #1
4:  lsr x9, x1, #6
    and w9, w9, #0x3f
    orr w9, w9, #0x80
    strb w9, [x0], #1
5:  and w9, w1, #0x3f
    orr w9, w9, #0x80
    strb w9, [x0], #1
    ret

// (t,a,b) _sqlu_numeric(slot*) — sqlite3_value_numeric_type: TEXT that is a
// well-formed number becomes INT/REAL (applyNumericAffinity with
// bTryForInt = 0: '3.0' stays REAL), anything else is returned unchanged
FN _sqlu_numeric
    ldp x9, x1, [x0]
    ldr x2, [x0, #16]
    cmp x9, #V_STR
    b.eq 1f
    mov x0, x9
    ret
1:  stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    mov x19, x1                     // ptr
    mov x20, x2                     // len
    mov x0, x1
    mov x1, x2
    bl _sqlu_atof
    cmp x1, #0
    b.le 8f                         // not a number: TEXT as it was
    mov x21, x0                     // rValue
    cmp x1, #1
    b.ne 7f                         // '.' or exponent: REAL
    // alsoAnInt: sqlite3RealSameAsInt(r, (i64)r) || sqlite3Atoi64(z) == 0
    fmov d0, x21
    fcvtzs x22, d0
    fcmp d0, #0.0
    b.eq 6f
    scvtf d1, x22
    fmov x9, d1
    cmp x9, x21
    b.ne 2f
    movz x9, #0x8, lsl #48          // 2^51
    cmp x22, x9
    b.ge 2f
    neg x9, x9
    cmp x22, x9
    b.ge 6f
2:  // Atoi64 of the (pure integer) text: [spaces][+-]digits[spaces]
    mov x9, x19
    add x10, x19, x20
    mov x11, #0                     // negative
3:  cmp x9, x10
    b.hs 7f
    ldrb w12, [x9]
    cmp w12, #' '
    b.eq 31f
    sub w13, w12, #9
    cmp w13, #4
    b.hi 32f
31: add x9, x9, #1
    b 3b
32: cmp w12, #'-'
    b.ne 33f
    mov x11, #1
    add x9, x9, #1
    b 34f
33: cmp w12, #'+'
    b.ne 34f
    add x9, x9, #1
34: mov x22, #0                     // magnitude (u64)
    mov x14, #10
4:  cmp x9, x10
    b.hs 5f
    ldrb w12, [x9]
    sub w12, w12, #'0'
    cmp w12, #9
    b.hi 5f
    umulh x13, x22, x14
    cbnz x13, 7f                    // overflow: REAL
    mul x22, x22, x14
    adds x22, x22, x12
    b.cs 7f
    add x9, x9, #1
    b 4b
5:  mov x9, #0x8000000000000000
    cmp x22, x9
    b.hi 7f
    cbz x11, 51f
    neg x22, x22
    b 6f
51: b.eq 7f                         // +2^63 does not fit
6:  mov x0, #V_INT
    mov x1, x22
    b 9f
7:  mov x0, #V_FLOAT
    mov x1, x21
    b 9f
8:  mov x0, #V_STR
    mov x1, x19
    mov x2, x20
9:  ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// bits _sqlu_value_double(slot*) — sqlite3_value_double: TEXT and BLOB
// through sqlite3AtoF (the value of the longest numeric prefix), NULL 0.0
FN _sqlu_value_double
    ldr x9, [x0]
    cmp x9, #V_INT
    b.eq 1f
    cmp x9, #V_FLOAT
    b.eq 2f
    cmp x9, #V_NULL
    b.eq 3f
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _sqlu_text
    bl _sqlu_atof
    ldp x29, x30, [sp], #16
    ret
1:  ldr x9, [x0, #8]
    scvtf d0, x9
    fmov x0, d0
    ret
2:  ldr x0, [x0, #8]
    ret
3:  mov x0, #0
    ret

// _sqlu_wrong_args(ctx) — the resolver's arity message for the current call
// (CTX_FUNC's name); for functions whose minimum arity the table cannot say
FN _sqlu_wrong_args
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov x19, x0
    ldr x9, [x0, #CTX_FUNC]
    ldr x20, [x9, #SF_NAME]
    mov x0, x20
    bl _str_len
    add x0, x0, #48
    bl _arena_alloc
    cbz x0, 9f
    mov x9, x0
    LA x1, l_wrongargs
    bl _buf_cstr
    mov x1, x20
    bl _buf_cstr
    mov w10, #'('
    strb w10, [x0], #1
    mov w10, #')'
    strb w10, [x0], #1
    strb wzr, [x0]
    mov x1, x9
    mov x0, x19
    bl _sql_error
9:  mov x0, #V_NULL
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

SECTION_CSTRING
l_wrongargs: .asciz "wrong number of arguments to function "
SECTION_TEXT

// ---------------------------------------------------------------------------
//  abs(X) — absFunc
// ---------------------------------------------------------------------------
FN _sqlf_abs
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x3, x2
    mov x4, x0
    LDSLOT x0, 0, x9, x1, x2
    cmp x9, #V_INT
    b.ne 2f
    mov x0, #V_INT
    tbz x1, #63, 9f
    mov x10, #0x8000000000000000
    cmp x1, x10
    b.eq 1f
    neg x1, x1
    b 9f
1:  mov x0, x3
    LA x1, l_overflow
    bl _sql_error
    mov x0, #V_NULL
    b 9f
2:  mov x0, #V_NULL
    cbz x9, 9f
    mov x0, x4
    bl _sqlu_value_double
    fmov d0, x0
    fcmp d0, #0.0
    b.pl 3f
    fneg d0, d0
3:  fmov x1, d0
    mov x0, #V_FLOAT
9:  ldp x29, x30, [sp], #16
    ret

// ---------------------------------------------------------------------------
//  char(X1, ..., XN) — charFunc
// ---------------------------------------------------------------------------
FN _sqlf_char
    ENTER
    mov x19, x0
    mov x20, x1
    lsl x0, x1, #2
    mov x1, x2
    bl _sqlu_alloc
    cbz x0, 8f
    mov x21, x0                     // start
    mov x22, x0                     // out
    mov x23, #0
1:  cmp x23, x20
    b.ge 5f
    mov x9, #24
    madd x9, x23, x9, x19
    LDSLOT x9, 0, x0, x1, x2
    bl _sql_int
    add x23, x23, #1
    mov x1, #0xffff
    movk x1, #0x10, lsl #16
    cmp x0, x1
    b.hi 2f                         // also catches x < 0 (unsigned)
    and x1, x0, #0x1fffff
    b 3f
2:  mov x1, #0xfffd
3:  mov x0, x22
    bl _sqlu_utf8_put
    mov x22, x0
    b 1b
5:  mov x0, #V_STR
    mov x1, x21
    sub x2, x22, x21
    LEAVE
8:  mov x0, #V_NULL
    LEAVE

// ---------------------------------------------------------------------------
//  coalesce(X, Y, ...) / ifnull(X, Y) — the first non-NULL argument
// ---------------------------------------------------------------------------
FN _sqlf_coalesce
    cmp x1, #2
    b.lt Lwrong
    mov x9, x0
1:  LDSLOT x9, 0, x0, x10, x11
    cbnz x0, 2f
    add x9, x9, #24
    subs x1, x1, #1
    b.ne 1b
    mov x0, #V_NULL
    ret
2:  mov x1, x10
    mov x2, x11
    ret
Lwrong:
    mov x0, x2
    b _sqlu_wrong_args

// iif(X, Y, Z) — CASE WHEN X THEN Y ELSE Z END
FN _sqlf_iif
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    LDSLOT x0, 0, x0, x1, x2
    bl _sql_is_true
    add x9, x19, #48
    cmp x0, #1
    b.ne 1f
    add x9, x19, #24
1:  LDSLOT x9, 0, x0, x1, x2
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// likelihood(X, Y) — X; Y must be a REAL in [0, 1] (exprProbability: only a
// floating-point literal qualifies)
FN _sqlf_likelihood
    ldr x9, [x0, #24]
    cmp x9, #V_FLOAT
    b.ne 1f
    ldr d0, [x0, #32]
    fcmp d0, #0.0
    b.lt 1f
    fmov d1, #1.0
    fcmp d0, d1
    b.gt 1f
    b.vs 1f
    LDSLOT x0, 0, x0, x1, x2
    ret
1:  mov x0, x2
    LA x1, l_likeli
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _sql_error
    ldp x29, x30, [sp], #16
    mov x0, #V_NULL
    ret

// likely(X) / unlikely(X) — X
FN _sqlf_likely
    LDSLOT x0, 0, x0, x1, x2
    ret

// ---------------------------------------------------------------------------
//  concat(X, ...) — concatFunc; concat_ws(SEP, X, ...) — concatwsFunc
// ---------------------------------------------------------------------------
FN _sqlf_concat
    cmp x1, #1
    b.lt Lwrong
    mov x3, x2
    mov x2, x1
    mov x1, x0
    mov x0, #0                      // no separator
    mov x4, #0
    b Lconcat

FN _sqlf_concat_ws
    cmp x1, #2
    b.lt Lwrong
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    mov x19, x0
    mov x20, x1
    mov x21, x2
    bl _sqlu_text
    cbnz x2, 1f
    mov x4, x1
    mov x9, x0
    add x1, x19, #24
    sub x2, x20, #1
    mov x3, x21
    mov x0, x9
    ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x29, x30, [sp], #48
    b Lconcat
1:  mov x0, #V_NULL
    ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// (t,a,b) Lconcat(sep_ptr, argv, argc, ctx, sep_len) — concatFuncCore: the
// non-NULL arguments as text, separated by sep (when sep_ptr != 0 or len)
Lconcat:
    ENTER
    sub sp, sp, #16
    mov x19, x0                     // sep ptr
    mov x24, x4                     // sep len
    mov x20, x1                     // argv
    mov x21, x2                     // argc
    mov x22, x3                     // ctx
    // pass 1: total length
    mov x23, #0
    mov x25, #0                     // index
    mov x26, #0                     // non-NULL count
1:  cmp x25, x21
    b.ge 2f
    mov x9, #24
    madd x0, x25, x9, x20
    bl _sqlu_text
    add x25, x25, #1
    cbnz x2, 1b
    add x23, x23, x1
    add x26, x26, #1
    b 1b
2:  cbz x26, 3f
    sub x9, x26, #1
    madd x23, x9, x24, x23
3:  mov x0, x23
    mov x1, x22
    bl _sqlu_alloc
    cbz x0, 8f
    mov x27, x0
    mov x28, x0                     // out
    mov x25, #0
    mov x26, #0
4:  cmp x25, x21
    b.ge 6f
    mov x9, #24
    madd x0, x25, x9, x20
    bl _sqlu_text
    add x25, x25, #1
    cbnz x2, 4b
    stp x0, x1, [sp]
    cbz x26, 5f
    mov x0, x28
    mov x1, x19
    mov x2, x24
    bl _mem_copy
    mov x28, x0
5:  add x26, x26, #1
    ldp x1, x2, [sp]
    mov x0, x28
    bl _mem_copy
    mov x28, x0
    b 4b
6:  mov x0, #V_STR
    mov x1, x27
    sub x2, x28, x27
    add sp, sp, #16
    LEAVE
8:  mov x0, #V_NULL
    add sp, sp, #16
    LEAVE

// ---------------------------------------------------------------------------
//  hex(X) — hexFunc (BLOB bytes, or the text of anything else)
// ---------------------------------------------------------------------------
FN _sqlf_hex
    ENTER
    mov x22, x2
    bl _sqlu_text
    mov x19, x0
    mov x20, x1
    lsl x0, x1, #1
    mov x1, x22
    bl _sqlu_alloc
    cbz x0, 8f
    mov x21, x0
    LA x10, l_hexdig
    mov x9, #0
1:  cmp x9, x20
    b.ge 2f
    ldrb w11, [x19, x9]
    lsr w12, w11, #4
    ldrb w12, [x10, x12]
    strb w12, [x0], #1
    and w12, w11, #15
    ldrb w12, [x10, x12]
    strb w12, [x0], #1
    add x9, x9, #1
    b 1b
2:  mov x1, x21
    lsl x2, x20, #1
    mov x0, #V_STR
    LEAVE
8:  mov x0, #V_NULL
    LEAVE

// ---------------------------------------------------------------------------
//  instr(X, Y) — instrFunc
// ---------------------------------------------------------------------------
FN _sqlf_instr
    ENTER
    mov x19, x0
    ldr x20, [x0]                   // haystack type
    ldr x21, [x0, #24]              // needle type
    cbz x20, 8f
    cbz x21, 8f
    add x0, x19, #24
    bl _sqlu_text
    mov x23, x0                     // needle
    mov x24, x1
    mov x0, x19
    bl _sqlu_text
    mov x25, x0                     // haystack
    mov x26, x1
    // isText unless both are BLOBs
    mov x27, #1
    cmp x20, #V_BLOB
    b.ne 1f
    cmp x21, #V_BLOB
    b.ne 1f
    mov x27, #0
1:  mov x22, #1                     // N
    cbz x24, 7f
    ldrb w28, [x23]
2:  cmp x24, x26
    b.hi 6f
    ldrb w9, [x25]
    cmp w9, w28
    b.ne 3f
    mov x0, x25
    mov x1, x23
    mov x2, x24
    bl _mem_eq
    cbnz x0, 7f
3:  add x22, x22, #1
4:  sub x26, x26, #1
    add x25, x25, #1
    cbz x27, 2b
    cbz x26, 2b
    ldrb w9, [x25]
    and w9, w9, #0xc0
    cmp w9, #0x80
    b.eq 4b
    b 2b
6:  mov x22, #0
7:  mov x0, #V_INT
    mov x1, x22
    LEAVE
8:  mov x0, #V_NULL
    LEAVE

// ---------------------------------------------------------------------------
//  length(X) — lengthFunc; octet_length(X) — bytelengthFunc
// ---------------------------------------------------------------------------
FN _sqlf_length
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    ldr x9, [x0]
    cbz x9, 8f
    cmp x9, #V_STR
    b.eq 1f
    bl _sqlu_text                   // BLOB, INT, REAL: bytes
    mov x0, #V_INT
    ldp x29, x30, [sp], #16
    ret
1:  ldp x10, x11, [x0, #8]          // TEXT: characters before the first NUL
    add x11, x10, x11
    mov x1, #0
2:  cmp x10, x11
    b.hs 7f
    ldrb w9, [x10], #1
    cbz w9, 7f
    add x1, x1, #1
    cmp w9, #0xc0
    b.lo 2b
3:  cmp x10, x11
    b.hs 7f
    ldrb w9, [x10]
    and w9, w9, #0xc0
    cmp w9, #0x80
    b.ne 2b
    add x10, x10, #1
    b 3b
7:  mov x0, #V_INT
    ldp x29, x30, [sp], #16
    ret
8:  mov x0, #V_NULL
    ldp x29, x30, [sp], #16
    ret

FN _sqlf_octet_length
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    ldr x9, [x0]
    cbz x9, 8f
    bl _sqlu_text
    mov x0, #V_INT
    ldp x29, x30, [sp], #16
    ret
8:  mov x0, #V_NULL
    ldp x29, x30, [sp], #16
    ret

// ---------------------------------------------------------------------------
//  lower(X) / upper(X) — ASCII only (no ICU)
// ---------------------------------------------------------------------------
FN _sqlf_lower
    mov x3, #0
    b Lcase
FN _sqlf_upper
    mov x3, #1
Lcase:
    ENTER
    mov x19, x3
    mov x22, x2
    bl _sqlu_text
    cbnz x2, 8f
    mov x20, x0
    mov x21, x1
    mov x0, x1
    mov x1, x22
    bl _sqlu_alloc
    cbz x0, 8f
    mov x9, #0
1:  cmp x9, x21
    b.ge 4f
    ldrb w10, [x20, x9]
    cbz x19, 2f
    sub w11, w10, #'a'
    cmp w11, #25
    b.hi 3f
    sub w10, w10, #32
    b 3f
2:  sub w11, w10, #'A'
    cmp w11, #25
    b.hi 3f
    add w10, w10, #32
3:  strb w10, [x0, x9]
    add x9, x9, #1
    b 1b
4:  mov x1, x0
    mov x2, x21
    mov x0, #V_STR
    LEAVE
8:  mov x0, #V_NULL
    LEAVE

// ---------------------------------------------------------------------------
//  ltrim / rtrim / trim (X [, Y]) — trimFunc; flags 1 = left, 2 = right
// ---------------------------------------------------------------------------
FN _sqlf_ltrim
    mov x3, #1
    b Ltrim
FN _sqlf_rtrim
    mov x3, #2
    b Ltrim
FN _sqlf_trim
    mov x3, #3
Ltrim:
    ENTER
    sub sp, sp, #16
    mov x19, x0
    mov x20, x1
    mov x28, x3
    ldr x9, [x0]
    cbz x9, 8f
    bl _sqlu_text
    mov x21, x0                     // zIn
    mov x22, x1                     // nIn
    cmp x20, #2
    b.lt Ltrim_space
    add x0, x19, #24
    bl _sqlu_text
    cbnz x2, 8f
    mov x23, x0                     // charset
    // the charset ends at its first NUL
    mov x9, #0
1:  cmp x9, x1
    b.ge 2f
    ldrb w10, [x0, x9]
    cbz w10, 2f
    add x9, x9, #1
    b 1b
2:  add x24, x23, x9                // charset end
    cmp x23, x24
    b.eq 7f                         // empty charset: unchanged
    tbz x28, #0, 4f
    // left: strip while some charset character matches at zIn
3:  cbz x22, 4f
    mov x0, x21
    mov x1, x22
    mov x2, x23
    mov x3, x24
    mov x4, #0
    bl Ltrim_match
    cbz x0, 4f
    add x21, x21, x0
    sub x22, x22, x0
    b 3b
4:  tbz x28, #1, 7f
5:  cbz x22, 7f
    mov x0, x21
    mov x1, x22
    mov x2, x23
    mov x3, x24
    mov x4, #1
    bl Ltrim_match
    cbz x0, 7f
    sub x22, x22, x0
    b 5b
7:  mov x0, #V_STR
    mov x1, x21
    mov x2, x22
    add sp, sp, #16
    LEAVE
8:  mov x0, #V_NULL
    add sp, sp, #16
    LEAVE
Ltrim_space:
    tbz x28, #0, 2f
1:  cbz x22, 2f
    ldrb w9, [x21]
    cmp w9, #' '
    b.ne 2f
    add x21, x21, #1
    sub x22, x22, #1
    b 1b
2:  tbz x28, #1, 7b
3:  cbz x22, 7b
    sub x9, x22, #1
    ldrb w9, [x21, x9]
    cmp w9, #' '
    b.ne 7b
    sub x22, x22, #1
    b 3b

// len Ltrim_match(zIn, nIn, cs, cs_end, right) — the byte length of the first
// charset character (UTF-8 sequence, SQLITE_SKIP_UTF8) that matches at the
// start (right = 0) or the end (right = 1) of zIn; 0 = none
Ltrim_match:
    mov x5, x2
1:  cmp x5, x3
    b.hs 9f
    mov x6, x5                      // character start
    ldrb w9, [x5], #1
    cmp w9, #0xc0
    b.lo 3f
2:  cmp x5, x3
    b.hs 3f
    ldrb w9, [x5]
    and w9, w9, #0xc0
    cmp w9, #0x80
    b.ne 3f
    add x5, x5, #1
    b 2b
3:  sub x7, x5, x6                  // len
    cmp x7, x1
    b.hi 1b
    mov x8, x0
    cbz x4, 4f
    sub x8, x1, x7
    add x8, x0, x8
4:  mov x10, #0
5:  cmp x10, x7
    b.ge 6f
    ldrb w11, [x8, x10]
    ldrb w12, [x6, x10]
    cmp w11, w12
    b.ne 1b
    add x10, x10, #1
    b 5b
6:  mov x0, x7
    ret
9:  mov x0, #0
    ret

// ---------------------------------------------------------------------------
//  max(X, Y, ...) / min(X, Y, ...) — minmaxFunc (scalar); NULL if any is NULL
// ---------------------------------------------------------------------------
FN _sqlf_max_scalar
    mov x3, #1
    b Lminmax
FN _sqlf_min_scalar
    mov x3, #0
Lminmax:
    cmp x1, #2
    b.lt Lwrong
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x0                     // best
    ldr x9, [x0]
    cbz x9, 8f
    mov x24, #1
1:  cmp x24, x20
    b.ge 5f
    mov x9, #24
    madd x25, x24, x9, x19
    add x24, x24, #1
    ldr x9, [x25]
    cbz x9, 8f
    mov x0, x23
    mov x1, x25
    ldr x2, [x21, #CTX_COLL]
    bl _sql_cmp
    cbz x22, 2f
    tbz x0, #63, 1b                 // max: replace when best < arg
    mov x23, x25
    b 1b
2:  tbnz x0, #63, 1b                // min: replace when best >= arg
    mov x23, x25
    b 1b
5:  LDSLOT x23, 0, x0, x1, x2
    LEAVE
8:  mov x0, #V_NULL
    LEAVE

// nullif(X, Y) — X unless X = Y (the call's collation)
FN _sqlf_nullif
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    ldr x9, [x0]
    cbz x9, 8f
    ldr x9, [x0, #24]
    cbz x9, 1f
    ldr x2, [x2, #CTX_COLL]
    add x1, x0, #24
    bl _sql_cmp
    cbz x0, 8f
1:  LDSLOT x19, 0, x0, x1, x2
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret
8:  mov x0, #V_NULL
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// ---------------------------------------------------------------------------
//  random() — randomFunc; randomblob(N) — randomBlob
// ---------------------------------------------------------------------------
FN _sqlf_random
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    add x0, sp, #16
    mov x1, #8
    bl _random_bytes
    ldr x1, [sp, #16]
    tbz x1, #63, 1f
    and x1, x1, #0x7fffffffffffffff
    neg x1, x1
1:  mov x0, #V_INT
    ldp x29, x30, [sp], #32
    ret

FN _sqlf_randomblob
    ENTER
    mov x21, x2
    LDSLOT x0, 0, x0, x1, x2
    bl _sql_int
    cmp x0, #1
    b.ge 1f
    mov x0, #1
1:  mov x19, x0
    mov x1, x21
    bl _sqlu_alloc
    cbz x0, 8f
    mov x20, x0
    mov x1, x19
    bl _random_bytes
    mov x0, #V_BLOB
    mov x1, x20
    mov x2, x19
    LEAVE
8:  mov x0, #V_NULL
    LEAVE

// zeroblob(N) — zeroblobFunc
FN _sqlf_zeroblob
    ENTER
    mov x21, x2
    LDSLOT x0, 0, x0, x1, x2
    bl _sql_int
    cmp x0, #0
    csel x19, x0, xzr, gt
    mov x0, x19
    mov x1, x21
    bl _sqlu_alloc
    cbz x0, 8f
    mov x20, x0
    mov x9, #0
1:  cmp x9, x19
    b.ge 2f
    strb wzr, [x20, x9]
    add x9, x9, #1
    b 1b
2:  mov x0, #V_BLOB
    mov x1, x20
    mov x2, x19
    LEAVE
8:  mov x0, #V_NULL
    LEAVE

// ---------------------------------------------------------------------------
//  replace(X, Y, Z) — replaceFunc
// ---------------------------------------------------------------------------
FN _sqlf_replace
    ENTER
    mov x19, x0
    mov x28, x2
    bl _sqlu_text
    cbnz x2, 8f
    mov x20, x0                     // str
    mov x21, x1
    add x0, x19, #24
    bl _sqlu_text
    cbnz x2, 8f
    cbz x1, 7f                      // empty pattern: X unchanged
    ldrb w9, [x0]
    cbz w9, 7f
    mov x22, x0                     // pattern
    mov x23, x1
    add x0, x19, #48
    bl _sqlu_text
    cbnz x2, 8f
    mov x24, x0                     // rep
    mov x25, x1
    // the exact size: count the matches first (so a result just under
    // MEMORY_ITEM_MAX is not refused for a worst-case estimate)
    mov x26, #0                     // matches
    mov x27, #0                     // i
11: sub x9, x21, x23
    cmp x27, x9
    b.gt 14f
    ldrb w10, [x20, x27]
    ldrb w11, [x22]
    cmp w10, w11
    b.ne 13f
    add x0, x20, x27
    mov x1, x22
    mov x2, x23
    bl _mem_eq
    cbz x0, 13f
    add x26, x26, #1
    add x27, x27, x23
    b 11b
13: add x27, x27, #1
    b 11b
14: sub x9, x25, x23                // nStr + matches * (nRep - nPat)
    mul x9, x9, x26
    add x0, x9, x21
    mov x1, x28
    bl _sqlu_alloc
    cbz x0, 8f
    mov x26, x0                     // out start
    mov x27, x0                     // out
    mov x28, #0                     // i
1:  sub x9, x21, x23
    cmp x28, x9
    b.gt 4f
    tbnz x9, #63, 4f
    ldrb w10, [x20, x28]
    ldrb w11, [x22]
    cmp w10, w11
    b.ne 3f
    add x0, x20, x28
    mov x1, x22
    mov x2, x23
    bl _mem_eq
    cbz x0, 3f
    mov x0, x27
    mov x1, x24
    mov x2, x25
    bl _mem_copy
    mov x27, x0
    add x28, x28, x23
    b 1b
3:  ldrb w10, [x20, x28]
    strb w10, [x27], #1
    add x28, x28, #1
    b 1b
4:  add x1, x20, x28
    sub x2, x21, x28
    mov x0, x27
    bl _mem_copy
    mov x1, x26
    sub x2, x0, x26
    mov x0, #V_STR
    LEAVE
7:  mov x0, #V_STR                  // X's text unchanged
    mov x1, x20
    mov x2, x21
    LEAVE
8:  mov x0, #V_NULL
    LEAVE

// ---------------------------------------------------------------------------
//  round(X [, N]) — roundFunc
// ---------------------------------------------------------------------------
FN _sqlf_round
    ENTER
    mov x19, x0
    mov x22, x2
    mov x20, #0                     // n
    cmp x1, #2
    b.lt 1f
    ldr x9, [x0, #24]
    cbz x9, 8f
    LDSLOT x19, 1, x0, x1, x2
    bl _sql_int
    sxtw x0, w0                     // sqlite3_value_int
    cmp x0, #30
    mov x9, #30
    csel x0, x9, x0, gt
    cmp x0, #0
    csel x20, x0, xzr, gt
1:  ldr x9, [x19]
    cbz x9, 8f
    LDSLOT x19, 0, x0, x1, x2
    bl _sql_real
    fmov d0, x0
    // |r| > 2^52: nothing to round
    mov x9, #0x4330000000000000
    fmov d1, x9
    fabs d2, d0
    fcmp d2, d1
    b.gt 7f
    b.vs 7f
    cbnz x20, 3f
    fmov d1, #0.5
    fcmp d0, #0.0
    b.pl 2f
    fneg d1, d1
2:  fadd d0, d0, d1
    fcvtzs x9, d0
    scvtf d0, x9
    b 7f
3:  // sqlite3_mprintf("%!.*f", n, r), then sqlite3AtoF
    fmov x0, d0
    mov x1, x20
    MOV64 x2, (1 | ('f' << 24))      // FF_ALT2 | 'f'
    mov x3, #0
    bl _sqlu_flt_fmt
    cbz x0, 8f
    bl _sqlu_atof
    fmov d0, x0
7:  fmov x1, d0
    mov x0, #V_FLOAT
    LEAVE
8:  mov x0, #V_NULL
    LEAVE

// ---------------------------------------------------------------------------
//  sign(X) — signFunc
// ---------------------------------------------------------------------------
FN _sqlf_sign
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _sqlu_numeric
    cmp x0, #V_INT
    b.eq 1f
    cmp x0, #V_FLOAT
    b.ne 8f
    fmov d0, x1
    b 2f
1:  scvtf d0, x1
2:  mov x1, #0
    fcmp d0, #0.0
    b.eq 3f
    b.vs 3f
    mov x1, #1
    b.gt 3f
    mov x1, #-1
3:  mov x0, #V_INT
    ldp x29, x30, [sp], #16
    ret
8:  mov x0, #V_NULL
    ldp x29, x30, [sp], #16
    ret

// ---------------------------------------------------------------------------
//  substr(X, Y [, Z]) / substring — substrFunc
// ---------------------------------------------------------------------------
FN _sqlf_substr
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x9, [x0, #24]
    cbz x9, 8f
    cmp x20, #3
    b.lt 1f
    ldr x9, [x0, #48]
    cbz x9, 8f
1:  ldr x21, [x0]                   // p0type
    cbz x21, 8f
    bl _sqlu_text
    mov x22, x0                     // z
    mov x23, x1                     // bytes
    LDSLOT x19, 1, x0, x1, x2
    bl _sql_int
    sxtw x24, w0                    // p1 (sqlite3_value_int)
    mov x25, #0                     // len (text: chars, only when p1 < 0)
    cmp x21, #V_BLOB
    b.ne 2f
    mov x25, x23
    b 4f
2:  tbz x24, #63, 4f
    mov x9, x22
    add x10, x22, x23
3:  cmp x9, x10
    b.hs 4f
    ldrb w11, [x9], #1
    cbz w11, 4f
    add x25, x25, #1
    cmp w11, #0xc0
    b.lo 3b
31: cmp x9, x10
    b.hs 4f
    ldrb w11, [x9]
    and w11, w11, #0xc0
    cmp w11, #0x80
    b.ne 3b
    add x9, x9, #1
    b 31b
4:  mov x27, #0                     // negP2
    MOV64 x26, MAX_LENGTH            // p2 (SQLITE_LIMIT_LENGTH)
    cmp x20, #3
    b.lt 5f
    LDSLOT x19, 2, x0, x1, x2
    bl _sql_int
    sxtw x26, w0
    tbz x26, #63, 5f
    neg x26, x26
    mov x27, #1
5:  tbz x24, #63, 6f
    adds x24, x24, x25
    b.pl 7f
    add x26, x26, x24
    cmp x26, #0
    csel x26, x26, xzr, gt
    mov x24, #0
    b 7f
6:  cbz x24, 61f
    sub x24, x24, #1
    b 7f
61: cmp x26, #0
    b.le 7f
    sub x26, x26, #1
7:  cbz x27, 71f
    subs x24, x24, x26
    b.pl 71f
    add x26, x26, x24
    mov x24, #0
71: cmp x21, #V_BLOB
    b.eq 75f
    // TEXT: skip p1 characters, then take p2 (both stop at a NUL)
    mov x9, x22
    add x10, x22, x23
72: cbz x24, 73f
    mov x0, x9
    mov x1, x10
    bl Lskip_char
    cbz x0, 73f
    mov x9, x0
    sub x24, x24, #1
    b 72b
73: mov x22, x9                     // start
74: cbz x26, 76f
    mov x0, x9
    mov x1, x10
    bl Lskip_char
    cbz x0, 76f
    mov x9, x0
    sub x26, x26, #1
    b 74b
76: mov x0, #V_STR
    mov x1, x22
    sub x2, x9, x22
    LEAVE
75: cmp x24, x25
    b.lt 77f
    mov x24, #0
    mov x26, #0
    b 78f
77: sub x9, x25, x24
    cmp x26, x9
    csel x26, x9, x26, gt
78: mov x0, #V_BLOB
    add x1, x22, x24
    mov x2, x26
    LEAVE
8:  mov x0, #V_NULL
    LEAVE

// next Lskip_char(p, end) — leaf; SQLITE_SKIP_UTF8 unless at end or a NUL (→ 0)
Lskip_char:
    cmp x0, x1
    b.hs 9f
    ldrb w11, [x0], #1
    cbz w11, 9f
    cmp w11, #0xc0
    b.lo 2f
1:  cmp x0, x1
    b.hs 2f
    ldrb w11, [x0]
    and w11, w11, #0xc0
    cmp w11, #0x80
    b.ne 2f
    add x0, x0, #1
    b 1b
2:  ret
9:  mov x0, #0
    ret

// ---------------------------------------------------------------------------
//  typeof(X), sqlite_version()
// ---------------------------------------------------------------------------
FN _sqlf_typeof
    ldr x9, [x0]
    LA x1, l_t_null
    mov x2, #4
    cmp x9, #V_INT
    b.ne 1f
    LA x1, l_t_int
    mov x2, #7
1:  cmp x9, #V_FLOAT
    b.ne 2f
    LA x1, l_t_real
    mov x2, #4
2:  cmp x9, #V_STR
    b.ne 3f
    LA x1, l_t_text
    mov x2, #4
3:  cmp x9, #V_BLOB
    b.ne 4f
    LA x1, l_t_blob
    mov x2, #4
4:  mov x0, #V_STR
    ret

FN _sqlf_sqlite_version
    mov x0, #V_STR
    LA x1, l_version
    mov x2, #6
    ret

// ---------------------------------------------------------------------------
//  unicode(X) — unicodeFunc
// ---------------------------------------------------------------------------
FN _sqlf_unicode
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _sqlu_text
    cbnz x2, 8f
    cbz x1, 8f
    ldrb w9, [x0]
    cbz w9, 8f
    add x1, x0, x1
    bl _sqlu_utf8_read
    mov x1, x0
    mov x0, #V_INT
    ldp x29, x30, [sp], #16
    ret
8:  mov x0, #V_NULL
    ldp x29, x30, [sp], #16
    ret

// ---------------------------------------------------------------------------
//  unhex(X [, Y]) — unhexFunc
// ---------------------------------------------------------------------------
FN _sqlf_unhex
    ENTER
    mov x19, x0
    mov x20, x1
    mov x28, x2
    bl _sqlu_text
    cbnz x2, 8f
    mov x21, x0                     // zHex
    add x22, x0, x1                 // zEnd
    LA x23, l_empty
    mov x24, x23                    // zPass end
    cmp x20, #2
    b.lt 1f
    add x0, x19, #24
    bl _sqlu_text
    cbnz x2, 8f
    mov x23, x0
    add x24, x0, x1
1:  sub x0, x22, x21
    lsr x0, x0, #1
    mov x1, x28
    bl _sqlu_alloc
    cbz x0, 8f
    mov x25, x0                     // blob
    mov x26, x0                     // p
2:  cmp x21, x22
    b.hs 7f
    ldrb w0, [x21]
    cbz w0, 7f
3:  bl Lhexval
    tbz x0, #63, 5f
    // not a hex digit: one UTF-8 character that must be in the pass set
    mov x0, x21
    mov x1, x22
    bl _sqlu_utf8_read
    mov x21, x1
    mov x1, x23
    mov x2, x24
    bl Lset_has
    cbz x0, 8f
    cmp x21, x22
    b.hs 7f
    ldrb w0, [x21]
    cbz w0, 7f
    b 3b
5:  mov x27, x0                     // high nibble
    add x21, x21, #1
    mov w0, #0
    cmp x21, x22
    b.hs 6f
    ldrb w0, [x21], #1
6:  bl Lhexval
    tbnz x0, #63, 8f
    orr x0, x0, x27, lsl #4
    strb w0, [x26], #1
    b 2b
7:  mov x0, #V_BLOB
    mov x1, x25
    sub x2, x26, x25
    LEAVE
8:  mov x0, #V_NULL
    LEAVE

// v Lhexval(c) — leaf; 0..15, or -1
Lhexval:
    sub w9, w0, #'0'
    cmp w9, #9
    b.ls 1f
    orr w9, w0, #0x20
    sub w9, w9, #'a'
    cmp w9, #5
    b.hi 2f
    add w9, w9, #10
1:  mov x0, x9
    ret
2:  mov x0, #-1
    ret

// found Lset_has(cp, set, set_end) — the UTF-8 set contains cp
Lset_has:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    mov x19, x0
    mov x20, x1
    mov x21, x2
1:  cmp x20, x21
    b.hs 8f
    mov x0, x20
    mov x1, x21
    bl _sqlu_utf8_read
    mov x20, x1
    cmp x0, x19
    b.ne 1b
    mov x0, #1
    b 9f
8:  mov x0, #0
9:  ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

SECTION_CSTRING
l_empty: .asciz ""
SECTION_TEXT

// ---------------------------------------------------------------------------
//  changes() / total_changes() / last_insert_rowid() — the connection's
//  counters (Api: _sql_changes / _sql_total_changes / _sql_last_insert_rowid)
// ---------------------------------------------------------------------------
FN _sqlf_changes
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    LDQ x0, SQT_DB
    bl _sql_changes
    mov x1, x0
    mov x0, #V_INT
    mov x2, #0
    ldp x29, x30, [sp], #16
    ret

FN _sqlf_total_changes
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    LDQ x0, SQT_DB
    bl _sql_total_changes
    mov x1, x0
    mov x0, #V_INT
    mov x2, #0
    ldp x29, x30, [sp], #16
    ret

FN _sqlf_last_insert_rowid
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    LDQ x0, SQT_DB
    bl _sql_last_insert_rowid
    mov x1, x0
    mov x0, #V_INT
    mov x2, #0
    ldp x29, x30, [sp], #16
    ret
