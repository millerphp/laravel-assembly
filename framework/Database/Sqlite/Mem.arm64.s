// ============================================================================
//  SQL engine values (AArch64) — SQLite's vdbemem.c / util.c equivalents:
//  numeric conversions, affinities, CAST, REAL → TEXT, truth, LIKE / GLOB,
//  plus the engine's plumbing: zeroed arena allocation, errors (throw to
//  the statement's catch point), lists and row sets.
//  Contract: framework/View/ENGINE.md, "SQL engine"; layouts: sqlite.inc,
//  sql.inc.
//
//    ptr        _sql_alloc(size)                zeroed; throws on exhaustion
//    noreturn   _sql_throw(msg_cstr)            / _sql_throw_code(code, msg)
//    cstr       _sql_msg(prefix, ptr, len, suffix)
//    void       _sql_error(ctx, msg)            first error wins
//    us         _sql_now(ctx)
//    -1/0/1     _sql_cmp(slot*, slot*, coll)
//    fn | 0     _sql_coll_find(ptr, len)
//    LIST*      _list_new(), _list_push(list, item) → list
//    ROWSET*    _rs_new(ncol);  slots* _rs_push(rs)
//    (ptr,len)  _sql_flt_text(bits), _sql_int_text(int)
//    (t,a,b)    _sql_to_text / _sql_num (t,a,b); _sql_cast / _sql_affinity (t,a,b,aff)
//    int        _sql_int(t,a,b);  bits _sql_real(t,a,b);  0/1/-1 _sql_is_true(t,a,b)
//    (t,a,b)    _sqlf_like / _sqlf_glob (argv, argc, ctx)
//
//  The catch point: a function that may see an error (prepare, step) stores
//  sp, fp and a resume address in _sql_jmp (SQL_CATCH in sql.inc's users);
//  _sql_throw records the message in the current context (_sql_ctx) and
//  jumps there. The resuming function reloads its state from memory; its
//  LEAVE restores the caller's registers from its own frame.
// ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "mem.inc"
.include "sql.inc"
.include "sqlthread.inc"

SECTION_CSTRING
l_nomem:   .asciz "out of memory"
l_inf:     .asciz "Inf"
l_ninf:    .asciz "-Inf"
l_zero:    .asciz "0.0"
l_binary:  .asciz "BINARY"
l_nocase:  .asciz "NOCASE"
l_rtrim:   .asciz "RTRIM"
l_esc1:    .asciz "ESCAPE expression must be a single character"

SECTION_TEXT

// ptr _sql_alloc(size) — zeroed request-arena memory; throws "out of memory"
FN _sql_alloc
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    add x19, x0, #15
    and x19, x19, #~15
    TCTX x9                         // SQLite's own memory: outside
    mov x10, #1                     // MEMORY_REQUEST_LIMIT (Support/Memory)
    str x10, [x9, #TC_ARENA + ARN_ENGINE]
    mov x0, x19
    bl _arena_alloc
    TCTX x9
    str xzr, [x9, #TC_ARENA + ARN_ENGINE]
    cbz x0, 9f
    mov x9, x0
    add x10, x0, x19
1:  cmp x9, x10
    b.hs 2f
    stp xzr, xzr, [x9], #16
    b 1b
2:  ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret
9:  bl _sql_throw_nomem

// noreturn _sql_throw_nomem() — after a failed arena allocation: "string or
// blob too big" (18) when it was above MEMORY_ITEM_MAX, else "out of memory"
FN _sql_throw_nomem
    bl _arena_error
    cmp x0, #MEM_E_ITEM
    b.eq 1f
    mov x0, #SQ_NOMEM
    LA x1, l_nomem
    b _sql_throw_code
1:  mov x0, #SQ_TOOBIG
    LSTR x1, "string or blob too big"
    b _sql_throw_code

// noreturn _sql_throw(msg_cstr)
FN _sql_throw
    mov x1, x0
    mov x0, #SQ_ERROR
    // fall through
// noreturn _sql_throw_code(code, msg_cstr) — an error already recorded wins
FN _sql_throw_code
    LDQ x9, SQT_CTX
    cbnz x9, 1f
    LAQ x9, SQT_FALLBACK
1:  ldr x10, [x9, #CTX_ERR]
    cbnz x10, 2f
    str x1, [x9, #CTX_ERR]
    str x0, [x9, #CTX_ERRCODE]
2:  LAQ x9, SQT_JMP
    ldp x10, x11, [x9]
    ldr x12, [x9, #16]
    mov sp, x10
    mov x29, x11
    br x12

// void _sql_error(ctx, msg_cstr) — record an error (first one wins)
FN _sql_error
    cbnz x0, 1f
    LDQ x0, SQT_CTX
    cbz x0, 9f
1:  ldr x9, [x0, #CTX_ERR]
    cbnz x9, 9f
    str x1, [x0, #CTX_ERR]
    mov x9, #SQ_ERROR
    str x9, [x0, #CTX_ERRCODE]
9:  ret

// us _sql_now(ctx) — the statement's time (taken on first use)
FN _sql_now
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    cbnz x19, 1f
    LDQ x19, SQT_CTX
1:  ldr x0, [x19, #CTX_NOW]
    cbnz x0, 2f
    bl _now_us
    str x0, [x19, #CTX_NOW]
2:  ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// -1/0/1 _sql_cmp(slot*, slot*, coll) — _sq_value_cmp, a JSON subtype
// ignored (V_JSON compares as the V_STR it is)
FN _sql_cmp
    ldr x9, [x0]
    cmp x9, #V_JSON
    b.eq 1f
    ldr x9, [x1]
    cmp x9, #V_JSON
    b.eq 1f
    b _sq_value_cmp
1:  stp x29, x30, [sp, #-64]!
    mov x29, sp
    ldp x9, x10, [x0]
    ldr x11, [x0, #16]
    cmp x9, #V_JSON
    mov x12, #V_STR
    csel x9, x12, x9, eq
    stp x9, x10, [sp, #16]
    str x11, [sp, #32]
    ldp x9, x10, [x1]
    ldr x11, [x1, #16]
    cmp x9, #V_JSON
    csel x9, x12, x9, eq
    stp x9, x10, [sp, #40]
    str x11, [sp, #56]
    add x0, sp, #16
    add x1, sp, #40
    bl _sq_value_cmp
    ldp x29, x30, [sp], #64
    ret

// cstr _sql_msg(prefix_cstr, ptr, len, suffix_cstr) — "prefix" + slice + "suffix"
FN _sql_msg
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    bl _str_len
    mov x23, x0
    mov x24, #0
    cbz x22, 1f
    mov x0, x22
    bl _str_len
    mov x24, x0
1:  add x0, x23, x21
    add x0, x0, x24
    add x0, x0, #1
    bl _sql_alloc
    mov x25, x0
    mov x1, x19
    mov x2, x23
    bl _mem_copy
    mov x1, x20
    mov x2, x21
    bl _mem_copy
    cbz x22, 2f
    mov x1, x22
    mov x2, x24
    bl _mem_copy
2:  strb wzr, [x0]
    mov x0, x25
    LEAVE

// fn | 0 _sql_coll_find(ptr, len) — BINARY / NOCASE / RTRIM, any case
FN _sql_coll_find
    ENTER
    mov x19, x0
    mov x20, x1
    LA x2, l_binary
    mov x3, #6
    bl coll_is
    LA x9, _coll_binary
    cbnz x0, 8f
    mov x0, x19
    mov x1, x20
    LA x2, l_nocase
    mov x3, #6
    bl coll_is
    LA x9, _coll_nocase
    cbnz x0, 8f
    mov x0, x19
    mov x1, x20
    LA x2, l_rtrim
    mov x3, #5
    bl coll_is
    LA x9, _coll_rtrim
    cbnz x0, 8f
    mov x9, #0
8:  mov x0, x9
    LEAVE

// bool coll_is(p1, l1, p2, l2) — equal ignoring ASCII case
coll_is:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    cmp x1, x3
    b.ne 1f
    bl _coll_nocase
    cmp x0, #0
    cset x0, eq
    ldp x29, x30, [sp], #16
    ret
1:  mov x0, #0
    ldp x29, x30, [sp], #16
    ret

// --------------------------------------------------------------------------
//  Lists and row sets
// --------------------------------------------------------------------------

// LIST* _list_new()
FN _list_new
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x0, #L_SIZE
    bl _sql_alloc
    mov x19, x0
    mov x0, #(8 * 8)
    bl _sql_alloc
    str x0, [x19, #L_DATA]
    mov x9, #8
    str x9, [x19, #L_CAP]
    mov x0, x19
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// LIST* _list_push(list | 0, item) — appends; creates the list when 0
FN _list_push
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    str x21, [sp, #32]
    mov x19, x0
    mov x20, x1
    cbnz x19, 1f
    bl _list_new
    mov x19, x0
1:  ldp x9, x10, [x19, #L_N]        // n, cap
    cmp x9, x10
    b.lo 2f
    lsl x0, x10, #4                 // 2 * cap * 8
    bl _sql_alloc
    mov x21, x0
    ldr x1, [x19, #L_DATA]
    ldr x2, [x19, #L_N]
    lsl x2, x2, #3
    bl _mem_copy
    str x21, [x19, #L_DATA]
    ldr x10, [x19, #L_CAP]
    lsl x10, x10, #1
    str x10, [x19, #L_CAP]
2:  ldr x9, [x19, #L_N]
    ldr x11, [x19, #L_DATA]
    str x20, [x11, x9, lsl #3]
    add x9, x9, #1
    str x9, [x19, #L_N]
    mov x0, x19
    ldp x19, x20, [sp, #16]
    ldr x21, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// ROWSET* _rs_new(ncol)
FN _rs_new
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    mov x0, #RS_SIZE
    bl _sql_alloc
    str x19, [x0, #RS_NCOL]
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// slots* _rs_push(rs) — a new row of NULLs
FN _rs_push
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    str x21, [sp, #32]
    mov x19, x0
    ldp x9, x10, [x19, #RS_N]
    cmp x9, x10
    b.lo 1f
    lsl x10, x10, #1
    cmp x10, #16
    mov x11, #16
    csel x10, x11, x10, lo
    str x10, [x19, #RS_CAP]
    lsl x0, x10, #3
    bl _sql_alloc
    mov x21, x0
    ldr x1, [x19, #RS_ROWS]
    ldr x2, [x19, #RS_N]
    lsl x2, x2, #3
    bl _mem_copy
    str x21, [x19, #RS_ROWS]
1:  ldr x9, [x19, #RS_NCOL]
    mov x10, #SLOT_SIZE
    mul x0, x9, x10
    add x0, x0, #8
    bl _sql_alloc
    mov x20, x0
    ldr x9, [x19, #RS_N]
    ldr x10, [x19, #RS_ROWS]
    str x20, [x10, x9, lsl #3]
    add x9, x9, #1
    str x9, [x19, #RS_N]
    mov x0, x20
    ldp x19, x20, [sp, #16]
    ldr x21, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// --------------------------------------------------------------------------
//  Numbers ↔ text
// --------------------------------------------------------------------------

// (ptr, len) _sql_int_text(int) — decimal, in the arena
FN _sql_int_text
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov x19, x0
    mov x0, #24
    bl _sql_alloc
    mov x20, x0
    add x9, x0, #24                 // write backwards
    mov x10, x19
    cmp x10, #0
    cneg x10, x10, lt               // |n| (INT64_MIN stays, read unsigned)
    mov x11, #10
1:  udiv x12, x10, x11
    msub x13, x12, x11, x10
    add w13, w13, #48
    strb w13, [x9, #-1]!
    mov x10, x12
    cbnz x10, 1b
    tbz x19, #63, 2f
    mov w13, #45
    strb w13, [x9, #-1]!
2:  mov x0, x9
    add x1, x20, #24
    sub x1, x1, x9
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #48
    ret

// (ptr, len) _sql_flt_text(bits) — SQLite's "%!.15g": 15 significant
// digits, trailing zeros dropped but at least one digit after the point,
// exponent (two digits at least) when exp < -4 or exp >= 15; 0 → "0.0",
// ±Inf → "Inf" / "-Inf".
FN _sql_flt_text
    ENTER
    mov x19, x0
    ubfx x9, x19, #52, #11
    cmp x9, #0x7ff
    b.ne 1f
    LA x0, l_inf
    mov x1, #3
    tbz x19, #63, 99f
    LA x0, l_ninf
    mov x1, #4
    b 99f
1:  lsl x9, x19, #1
    cbnz x9, 2f
    LA x0, l_zero
    mov x1, #3
    b 99f
2:  mov x0, x19
    mov x1, #2
    mov x2, #15
    bl _flt_dtoa                    // (digits, nd, decpt)
    mov x20, x0
    mov x21, x1
    mov x22, x2
    mov x0, #48
    bl _sql_alloc
    mov x23, x0                     // out
    mov x24, x0                     // write pointer
    tbz x19, #63, 3f
    mov w9, #45
    strb w9, [x24], #1
3:  sub x25, x22, #1                // exponent
    cmn x25, #4
    b.lt 20f
    cmp x25, #15
    b.ge 20f
    // fixed notation
    cmp x22, #0
    b.gt 10f
    mov w9, #48                     // 0.000ddd
    strb w9, [x24], #1
    mov w9, #46
    strb w9, [x24], #1
    neg x10, x22
4:  cbz x10, 5f
    mov w9, #48
    strb w9, [x24], #1
    sub x10, x10, #1
    b 4b
5:  mov x0, x24
    mov x1, x20
    mov x2, x21
    bl _mem_copy
    mov x24, x0
    b 30f
10: mov x10, #0                     // integer part: decpt digits
11: cmp x10, x22
    b.hs 13f
    mov w9, #48
    cmp x10, x21
    b.hs 12f
    ldrb w9, [x20, x10]
12: strb w9, [x24], #1
    add x10, x10, #1
    b 11b
13: mov w9, #46
    strb w9, [x24], #1
    cmp x21, x22
    b.gt 14f
    mov w9, #48
    strb w9, [x24], #1
    b 30f
14: cmp x10, x21
    b.hs 30f
    ldrb w9, [x20, x10]
    strb w9, [x24], #1
    add x10, x10, #1
    b 14b
20: ldrb w9, [x20]                  // d.ddde±XX
    strb w9, [x24], #1
    mov w9, #46
    strb w9, [x24], #1
    cmp x21, #1
    b.hi 21f
    mov w9, #48
    strb w9, [x24], #1
    b 23f
21: mov x10, #1
22: cmp x10, x21
    b.hs 23f
    ldrb w9, [x20, x10]
    strb w9, [x24], #1
    add x10, x10, #1
    b 22b
23: mov w9, #101
    strb w9, [x24], #1
    mov w9, #43
    cmp x25, #0
    b.ge 24f
    mov w9, #45
    neg x25, x25
24: strb w9, [x24], #1
    cmp x25, #100
    b.lo 25f
    mov x11, #100
    udiv x12, x25, x11
    add w9, w12, #48
    strb w9, [x24], #1
    msub x25, x12, x11, x25
25: mov x11, #10
    udiv x12, x25, x11
    add w9, w12, #48
    strb w9, [x24], #1
    msub x12, x12, x11, x25
    add w9, w12, #48
    strb w9, [x24], #1
30: mov x0, x23
    sub x1, x24, x23
99: LEAVE

// (t,a,b) _sql_to_text(t,a,b) — NULL stays NULL; TEXT stays (with its subtype)
FN _sql_to_text
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    cmp x0, #V_INT
    b.eq 1f
    cmp x0, #V_FLOAT
    b.eq 2f
    cmp x0, #V_BLOB
    b.ne 9f
    mov x0, #V_STR
    b 9f
1:  mov x0, x1
    bl _sql_int_text
    b 3f
2:  mov x0, x1
    bl _sql_flt_text
3:  mov x2, x1
    mov x1, x0
    mov x0, #V_STR
9:  ldp x29, x30, [sp], #16
    ret

// --------------------------------------------------------------------------
//  sql_numscan(ptr, len, out) — SQLite's number syntax at the start of a
//  text: [ws][+-]digits[.digits][(e|E)[+-]digits], or [ws][+-].digits...
//  out (NS_*): kind 0 = none, 1 = integer syntax, 2 = real syntax; plen =
//  bytes of the number (from the start of the text); whole = only white
//  space follows; ival = the integer part (saturating, ovf set when it did
//  not fit); start = offset of the sign / first digit.
// --------------------------------------------------------------------------
.equ NS_KIND, 0
.equ NS_PLEN, 8
.equ NS_WHOLE, 16
.equ NS_IVAL, 24
.equ NS_OVF, 32
.equ NS_START, 40
.equ NS_SIZE, 48

// bool isspace(w9) → flags: eq when white space (space, \t \n \v \f \r)
.macro ISWS reg, tmp
    sub \tmp, \reg, #9
    cmp \tmp, #4
    mov \tmp, #32
    ccmp \reg, \tmp, #4, hi
.endm

sql_numscan:
    mov x3, #0                      // i
1:  cmp x3, x1                      // leading white space
    b.hs 2f
    ldrb w9, [x0, x3]
    ISWS w9, w10
    b.ne 2f
    add x3, x3, #1
    b 1b
2:  str x3, [x2, #NS_START]
    mov x4, #0                      // negative
    cmp x3, x1
    b.hs 3f
    ldrb w9, [x0, x3]
    cmp w9, #45
    b.ne 21f
    mov x4, #1
    add x3, x3, #1
    b 3f
21: cmp w9, #43
    b.ne 3f
    add x3, x3, #1
3:  mov x5, #0                      // digits
    mov x6, #0                      // value (unsigned)
    mov x7, #0                      // overflow
    mov x12, #10
4:  cmp x3, x1
    b.hs 5f
    ldrb w9, [x0, x3]
    sub w9, w9, #48
    cmp w9, #9
    b.hi 5f
    add x5, x5, #1
    add x3, x3, #1
    cbnz x7, 4b
    umulh x10, x6, x12
    cbnz x10, 41f
    mul x10, x6, x12
    adds x10, x10, x9
    b.cs 41f
    mov x6, x10
    b 4b
41: mov x7, #1
    b 4b
5:  mov x8, #0                      // kind
    cbz x5, 51f
    mov x8, #1
51: cmp x3, x1                      // fraction
    b.hs 6f
    ldrb w9, [x0, x3]
    cmp w9, #46
    b.ne 6f
    add x10, x3, #1
    mov x11, #0
52: cmp x10, x1
    b.hs 53f
    ldrb w9, [x0, x10]
    sub w9, w9, #48
    cmp w9, #9
    b.hi 53f
    add x10, x10, #1
    add x11, x11, #1
    b 52b
53: orr x9, x5, x11
    cbz x9, 6f                      // "." alone is not a number
    mov x3, x10
    mov x8, #2
6:  cbz x8, 7f                      // exponent
    cmp x3, x1
    b.hs 7f
    ldrb w9, [x0, x3]
    orr w9, w9, #0x20
    cmp w9, #101
    b.ne 7f
    add x10, x3, #1
    cmp x10, x1
    b.hs 7f
    ldrb w9, [x0, x10]
    cmp w9, #43
    b.eq 61f
    cmp w9, #45
    b.ne 62f
61: add x10, x10, #1
62: cmp x10, x1
    b.hs 7f
    ldrb w9, [x0, x10]
    sub w9, w9, #48
    cmp w9, #9
    b.hi 7f
63: add x10, x10, #1
    cmp x10, x1
    b.hs 64f
    ldrb w9, [x0, x10]
    sub w9, w9, #48
    cmp w9, #9
    b.ls 63b
64: mov x3, x10
    mov x8, #2
7:  str x8, [x2, #NS_KIND]
    cbnz x8, 71f
    mov x3, #0
71: str x3, [x2, #NS_PLEN]
    // integer value: saturate
    mov x10, #0x7fffffffffffffff
    cbz x4, 72f
    add x10, x10, #1                // 2^63 allowed when negative
72: cmp x6, x10
    b.ls 73f
    mov x7, #1
    mov x6, x10
73: str x7, [x2, #NS_OVF]
    cbz x4, 74f
    neg x6, x6
74: str x6, [x2, #NS_IVAL]
    mov x11, #0                     // whole: only white space left
    cbz x8, 76f
75: cmp x3, x1
    b.hs 77f
    ldrb w9, [x0, x3]
    ISWS w9, w10
    b.ne 76f
    add x3, x3, #1
    b 75b
77: mov x11, #1
76: str x11, [x2, #NS_WHOLE]
    ret

// bits ns_real(ptr, ns*) — the double of the scanned number (kind > 0)
ns_real:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    ldr x9, [x1, #NS_START]
    ldr x10, [x1, #NS_PLEN]
    sub x1, x10, x9
    add x0, x0, x9
    bl _flt_strtod
    ldp x29, x30, [sp], #16
    ret

// (ok, int) real_exact_int(bits) — leaf; the double is an integer that
// SQLite would store as one: integral, |r| < 1e17, not -0.0
real_exact_int:
    ubfx x9, x0, #52, #11
    cmp x9, #0x7ff
    b.eq 9f
    fmov d0, x0
    fcvtzs x1, d0
    scvtf d1, x1
    fmov x9, d1
    cmp x9, x0                      // bitwise: -0.0 fails
    b.ne 9f
    mov x9, #0x0000                 // 1e17 = 0x016345785D8A0000
    movk x9, #0x5D8A, lsl #16
    movk x9, #0x4578, lsl #32
    movk x9, #0x0163, lsl #48
    cmp x1, x9
    b.ge 9f
    neg x10, x9
    cmp x1, x10
    b.le 9f
    mov x0, #1
    ret
9:  mov x0, #0
    ret

// int _sql_int(t,a,b) — sqlite3_value_int64
FN _sql_int
    stp x29, x30, [sp, #-80]!
    mov x29, sp
    cmp x0, #V_INT
    b.eq 1f
    cmp x0, #V_BOOL
    b.eq 1f
    cmp x0, #V_FLOAT
    b.eq 2f
    cmp x0, #V_STR
    b.eq 3f
    cmp x0, #V_BLOB
    b.eq 3f
    mov x0, #0
    b 9f
1:  mov x0, x1
    b 9f
2:  mov x0, x1
    bl flt_to_i64_sat
    b 9f
3:  mov x0, x1
    mov x1, x2
    add x2, sp, #16
    bl sql_numscan
    ldr x0, [sp, #(16 + NS_IVAL)]
9:  ldp x29, x30, [sp], #80
    ret

// int flt_to_i64_sat(bits) — leaf; truncation, saturating, NaN → 0
flt_to_i64_sat:
    fmov d0, x0
    fcmp d0, d0
    b.vs 1f
    fcvtzs x0, d0                   // saturates
    ret
1:  mov x0, #0
    ret

// bits _sql_real(t,a,b) — sqlite3_value_double
FN _sql_real
    stp x29, x30, [sp, #-80]!
    mov x29, sp
    str x19, [sp, #64]
    cmp x0, #V_INT
    b.eq 1f
    cmp x0, #V_BOOL
    b.eq 1f
    cmp x0, #V_FLOAT
    b.eq 2f
    cmp x0, #V_STR
    b.eq 3f
    cmp x0, #V_BLOB
    b.eq 3f
    mov x0, #0
    b 9f
1:  scvtf d0, x1
    fmov x0, d0
    b 9f
2:  mov x0, x1
    b 9f
3:  mov x19, x1
    mov x0, x1
    mov x1, x2
    add x2, sp, #16
    bl sql_numscan
    ldr x9, [sp, #(16 + NS_KIND)]
    mov x0, #0
    cbz x9, 9f
    mov x0, x19
    add x1, sp, #16
    bl ns_real
9:  ldr x19, [sp, #64]
    ldp x29, x30, [sp], #80
    ret

// (t,a,b) _sql_num(t,a,b) — arithmetic operand: NULL stays, numbers stay,
// TEXT/BLOB → the numeric prefix (INT when it is an integer that fits)
FN _sql_num
    stp x29, x30, [sp, #-80]!
    mov x29, sp
    str x19, [sp, #64]
    cmp x0, #V_STR
    b.eq 3f
    cmp x0, #V_BLOB
    b.eq 3f
    cmp x0, #V_BOOL
    b.ne 9f
    mov x0, #V_INT
    b 9f
3:  mov x19, x1
    mov x0, x1
    mov x1, x2
    add x2, sp, #16
    bl sql_numscan
    ldr x9, [sp, #(16 + NS_KIND)]
    cbz x9, 4f
    cmp x9, #1
    b.ne 5f
    ldr x10, [sp, #(16 + NS_OVF)]
    cbnz x10, 5f
    mov x0, #V_INT
    ldr x1, [sp, #(16 + NS_IVAL)]
    b 9f
4:  mov x0, #V_INT
    mov x1, #0
    b 9f
5:  mov x0, x19
    add x1, sp, #16
    bl ns_real
    mov x1, x0
    mov x0, #V_FLOAT
9:  ldr x19, [sp, #64]
    ldp x29, x30, [sp], #80
    ret

// (t,a,b) num_to_numeric(t,a,b, whole_only) — TEXT/BLOB → INT / REAL (the
// REAL becomes INT when exact); when whole_only and the text is not wholly
// numeric, the value is returned unchanged. FLOAT → INT when exact.
num_to_numeric:
    stp x29, x30, [sp, #-96]!
    mov x29, sp
    stp x19, x20, [sp, #64]
    stp x21, x22, [sp, #80]
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    cmp x0, #V_FLOAT
    b.eq 6f
    cmp x0, #V_STR
    b.eq 3f
    cmp x0, #V_BLOB
    b.ne 9f
3:  mov x0, x1
    mov x1, x2
    add x2, sp, #16
    bl sql_numscan
    ldr x9, [sp, #(16 + NS_KIND)]
    cbz x22, 31f
    ldr x10, [sp, #(16 + NS_WHOLE)]
    cbz x10, 8f
31: cbz x9, 4f
    cmp x9, #1
    b.ne 5f
    ldr x10, [sp, #(16 + NS_OVF)]
    cbnz x10, 5f
    mov x0, #V_INT
    ldr x1, [sp, #(16 + NS_IVAL)]
    b 9f
4:  mov x0, #V_INT
    mov x1, #0
    b 9f
5:  mov x0, x20
    add x1, sp, #16
    bl ns_real
    mov x20, x0
6:  mov x0, x20
    bl real_exact_int
    cbz x0, 7f
    mov x0, #V_INT
    b 9f
7:  mov x0, #V_FLOAT
    mov x1, x20
    b 9f
8:  mov x0, x19
    mov x1, x20
    mov x2, x21
9:  ldp x19, x20, [sp, #64]
    ldp x21, x22, [sp, #80]
    ldp x29, x30, [sp], #96
    ret

// (t,a,b) _sql_cast(t,a,b, aff) — CAST(x AS type)
FN _sql_cast
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    cmp x0, #V_NULL
    b.eq 9f
    cmp x0, #V_BOOL
    b.ne 1f
    mov x0, #V_INT
1:  cmp x3, #AFF_TEXT
    b.eq 10f
    cmp x3, #AFF_BLOB
    b.eq 20f
    cmp x3, #AFF_INTEGER
    b.eq 30f
    cmp x3, #AFF_REAL
    b.eq 40f
    cmp x3, #AFF_NUMERIC
    b.ne 9f
    cmp x0, #V_INT
    b.eq 9f
    mov x3, #0
    bl num_to_numeric
    b 9f
10: bl _sql_to_text
    b 9f
20: cmp x0, #V_STR
    b.eq 21f
    cmp x0, #V_BLOB
    b.eq 9f
    bl _sql_to_text
21: mov x0, #V_BLOB
    b 9f
30: bl _sql_int
    mov x1, x0
    mov x0, #V_INT
    b 9f
40: bl _sql_real
    mov x1, x0
    mov x0, #V_FLOAT
9:  ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// (t,a,b) _sql_affinity(t,a,b, aff) — column affinity (lossless only)
FN _sql_affinity
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    cmp x3, #AFF_TEXT
    b.eq 10f
    cmp x3, #AFF_NUMERIC
    b.lo 9f
    cmp x3, #AFF_REAL
    b.hi 9f
    b.eq 40f
    cmp x0, #V_STR                  // NUMERIC / INTEGER
    b.ne 9f
    mov x3, #1
    bl num_to_numeric
    b 9f
10: cmp x0, #V_INT
    b.eq 11f
    cmp x0, #V_FLOAT
    b.ne 9f
11: bl _sql_to_text
    b 9f
40: cmp x0, #V_INT                  // REAL
    b.eq 41f
    cmp x0, #V_STR
    b.ne 9f
    mov x3, #1
    bl num_to_numeric
    cmp x0, #V_INT
    b.ne 9f
41: scvtf d0, x1
    fmov x1, d0
    mov x0, #V_FLOAT
9:  ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// 1/0/-1 _sql_is_true(t,a,b) — NULL → -1
FN _sql_is_true
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    cmp x0, #V_NULL
    b.eq 8f
    cmp x0, #V_UNDEF
    b.eq 8f
    cmp x0, #V_INT
    b.eq 1f
    cmp x0, #V_BOOL
    b.eq 1f
    cmp x0, #V_FLOAT
    b.eq 2f
    bl _sql_real
    mov x1, x0
2:  fmov d0, x1
    fcmp d0, #0.0
    cset x0, ne
    b 9f
1:  cmp x1, #0
    cset x0, ne
    b 9f
8:  mov x0, #-1
9:  ldp x29, x30, [sp], #16
    ret

// --------------------------------------------------------------------------
//  LIKE and GLOB (SQLite's patternCompare)
// --------------------------------------------------------------------------
// pattern info (PI_*), caller memory
.equ PI_ALL, 0                      // '%' / '*'
.equ PI_ONE, 8                      // '_' / '?'
.equ PI_OTHER, 16                   // escape char / '[' ; -1 = none
.equ PI_NOCASE, 24
.equ PI_SIZE, 32

// (cp, next) utf8_read(p, end) — leaf; one code point (lenient), p < end
utf8_read:
    ldrb w9, [x0], #1
    cmp w9, #0xc0
    b.lo 9f
    mov w10, #0x1f                  // payload mask of the lead byte
    cmp w9, #0xe0
    b.lo 1f
    mov w10, #0x0f
    cmp w9, #0xf0
    b.lo 1f
    mov w10, #0x07
1:  and w9, w9, w10
2:  cmp x0, x1
    b.hs 9f
    ldrb w11, [x0]
    and w12, w11, #0xc0
    cmp w12, #0x80
    b.ne 9f
    add x0, x0, #1
    and w11, w11, #0x3f
    orr w9, w11, w9, lsl #6
    b 2b
9:  mov x1, x0
    mov w0, w9
    ret

// int pat_cmp(pat, pend, str, send, pi*) — 0 match, 1 no match,
// 2 no match and no later wildcard can match either
pat_cmp:
    ENTER
    mov x19, x0                     // pat
    mov x20, x1                     // pat end
    mov x21, x2                     // str
    mov x22, x3                     // str end
    mov x23, x4                     // info
10: cmp x19, x20
    b.hs 90f
    mov x0, x19
    mov x1, x20
    bl utf8_read
    mov x19, x1
    mov w24, w0                     // c
    ldr x9, [x23, #PI_ALL]
    cmp x24, x9
    b.ne 30f
    // a run of matchAll / matchOne
11: cmp x19, x20
    b.hs 12f
    mov x0, x19
    mov x1, x20
    bl utf8_read
    mov w24, w0
    mov x25, x1
    ldr x9, [x23, #PI_ALL]
    cmp x24, x9
    b.eq 13f
    ldr x9, [x23, #PI_ONE]
    cmp x24, x9
    b.ne 15f
    cmp x21, x22                    // matchOne needs a character
    b.hs 92f
    mov x0, x21
    mov x1, x22
    bl utf8_read
    mov x21, x1
13: mov x19, x25
    b 11b
12: mov x0, #0                      // trailing matchAll: match
    b 99f
15: mov x19, x25                    // c is the next pattern char
    ldr x9, [x23, #PI_OTHER]
    cmp x24, x9
    b.ne 17f
    ldr x10, [x23, #PI_ALL]
    cmp x10, #42                    // GLOB '[': try at every position
    b.ne 16f
    sub x19, x19, #1                // back onto '['
14: cmp x21, x22
    b.hs 92f
    mov x0, x19
    mov x1, x20
    mov x2, x21
    mov x3, x22
    mov x4, x23
    bl pat_cmp
    cmp x0, #1
    b.ne 99f
    mov x0, x21
    mov x1, x22
    bl utf8_read
    mov x21, x1
    b 14b
16: cmp x19, x20                    // LIKE escape: the literal next
    b.hs 92f
    mov x0, x19
    mov x1, x20
    bl utf8_read
    mov x19, x1
    mov w24, w0
17: // try every position where c matches
    ldr x9, [x23, #PI_NOCASE]
    mov w26, w24                    // c folded
    cbz x9, 18f
    cmp w24, #0x80
    b.hs 18f
    sub w10, w24, #65
    cmp w10, #25
    b.hi 18f
    add w26, w24, #32
18: cmp x21, x22
    b.hs 92f
    mov x0, x21
    mov x1, x22
    bl utf8_read
    mov x21, x1
    mov w25, w0
    ldr x9, [x23, #PI_NOCASE]
    cbz x9, 19f
    cmp w25, #0x80
    b.hs 19f
    sub w10, w25, #65
    cmp w10, #25
    b.hi 19f
    add w25, w25, #32
19: cmp w25, w26
    b.ne 18b
    mov x0, x19
    mov x1, x20
    mov x2, x21
    mov x3, x22
    mov x4, x23
    bl pat_cmp
    cmp x0, #1
    b.ne 99f
    b 18b
30: ldr x9, [x23, #PI_OTHER]        // escape / set
    cmp x24, x9
    b.ne 50f
    ldr x10, [x23, #PI_ALL]
    cmp x10, #42
    b.eq 40f
    cmp x19, x20                    // LIKE escape
    b.hs 91f
    mov x0, x19
    mov x1, x20
    bl utf8_read
    mov x19, x1
    mov w24, w0
    mov x26, #1                     // escaped: '_' is literal
    b 53f                           // compare literally
40: cmp x21, x22                    // GLOB [set]
    b.hs 91f
    mov x0, x21
    mov x1, x22
    bl utf8_read
    mov x21, x1
    mov w25, w0                     // c (from the string)
    mov x26, #0                     // seen
    mov x27, #0                     // invert
    mov x28, #0                     // prior_c
    cmp x19, x20
    b.hs 91f
    mov x0, x19
    mov x1, x20
    bl utf8_read
    mov x19, x1
    mov w24, w0                     // c2
    cmp w24, #94                    // '^'
    b.ne 41f
    mov x27, #1
    cmp x19, x20
    b.hs 91f
    mov x0, x19
    mov x1, x20
    bl utf8_read
    mov x19, x1
    mov w24, w0
41: cmp w24, #93                    // ']' first is literal
    b.ne 43f
    cmp w25, #93
    cset x26, eq
    mov x24, #0
    cmp x19, x20
    b.hs 45f
    mov x0, x19
    mov x1, x20
    bl utf8_read
    mov x19, x1
    mov w24, w0
43: cbz w24, 45f
    cmp w24, #93
    b.eq 46f
    cmp w24, #45                    // '-' range
    b.ne 44f
    cmp x19, x20
    b.hs 44f
    ldrb w9, [x19]
    cmp w9, #93
    b.eq 44f
    cbz x28, 44f
    mov x0, x19
    mov x1, x20
    bl utf8_read
    mov x19, x1
    cmp w25, w28
    b.lo 431f
    cmp w25, w0
    b.hi 431f
    mov x26, #1
431: mov x28, #0
    b 47f
44: cmp w24, w25
    b.ne 441f
    mov x26, #1
441: mov w28, w24
47: mov x24, #0
    cmp x19, x20
    b.hs 45f
    mov x0, x19
    mov x1, x20
    bl utf8_read
    mov x19, x1
    mov w24, w0
    b 43b
45: b 91f                           // no closing ']'
46: eor x9, x26, x27
    cbz x9, 91f
    b 10b
50: mov x26, #0                     // a plain character, or matchOne
53: cmp x21, x22
    b.hs 91f
    mov x0, x21
    mov x1, x22
    bl utf8_read
    mov x21, x1
    mov w25, w0
    cmp w24, w25
    b.eq 10b
    ldr x9, [x23, #PI_NOCASE]
    cbz x9, 52f
    cmp w24, #0x80
    b.hs 52f
    cmp w25, #0x80
    b.hs 52f
    orr w10, w24, #0x20
    orr w11, w25, #0x20
    cmp w10, w11
    b.ne 52f
    sub w12, w10, #97
    cmp w12, #25
    b.ls 10b
52: cbnz x26, 91f
    ldr x9, [x23, #PI_ONE]
    cmp x24, x9
    b.ne 91f
    b 10b
90: cmp x21, x22
    cset x0, lo                     // leftover string: no match
    b 99f
91: mov x0, #1
    b 99f
92: mov x0, #2
99: LEAVE

// (t,a,b) like_common(argv, argc, ctx, glob)
like_common:
    ENTER
    sub sp, sp, #PI_SIZE
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x9, #37
    mov x10, #95
    mov x11, #-1
    mov x12, #1
    cbz x22, 1f
    mov x9, #42
    mov x10, #63
    mov x11, #91
    mov x12, #0
1:  stp x9, x10, [sp, #PI_ALL]
    stp x11, x12, [sp, #PI_OTHER]
    ldr x9, [x19]                   // NULL anywhere → NULL
    cbz x9, 80f
    ldr x9, [x19, #SLOT_SIZE]
    cbz x9, 80f
    cmp x20, #3
    b.lo 2f
    ldr x0, [x19, #(2 * SLOT_SIZE)]
    cbz x0, 80f
    ldr x1, [x19, #(2 * SLOT_SIZE + 8)]
    ldr x2, [x19, #(2 * SLOT_SIZE + 16)]
    bl _sql_to_text
    mov x23, x1
    mov x24, x2
    cbz x24, 85f                    // exactly one character
    mov x0, x23
    add x1, x23, x24
    bl utf8_read
    add x9, x23, x24
    cmp x1, x9
    b.ne 85f
    mov w0, w0
    str x0, [sp, #PI_OTHER]
2:  ldp x0, x1, [x19]               // pattern
    ldr x2, [x19, #16]
    bl _sql_to_text
    mov x23, x1
    mov x24, x2
    ldr x0, [x19, #SLOT_SIZE]       // string
    ldr x1, [x19, #(SLOT_SIZE + 8)]
    ldr x2, [x19, #(SLOT_SIZE + 16)]
    bl _sql_to_text
    add x3, x1, x2
    mov x2, x1
    mov x0, x23
    add x1, x23, x24
    mov x4, sp
    // x2 = str, x3 = str end (recomputed: x1 was ptr, x2 len)
    bl pat_cmp_entry
    cmp x0, #0
    cset x1, eq
    mov x0, #V_INT
    mov x2, #0
    b 99f
80: mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
    b 99f
85: mov x0, x21
    LA x1, l_esc1
    bl _sql_error
    b 80b
99: add sp, sp, #PI_SIZE
    LEAVE

// pat_cmp_entry: like pat_cmp — kept separate so like_common's register
// shuffle above stays readable
pat_cmp_entry:
    b pat_cmp

// (t,a,b) _sqlf_like(argv, argc, ctx) — like(pattern, string [, escape])
FN _sqlf_like
    mov x3, #0
    b like_common

// (t,a,b) _sqlf_glob(argv, argc, ctx) — glob(pattern, string)
FN _sqlf_glob
    mov x3, #1
    b like_common
