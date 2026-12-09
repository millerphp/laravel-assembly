// ============================================================================
//  SQL expression evaluation (AArch64) — the value of a resolved AST node
//  for the current rows of the sources (SR_ROW): SQLite's arithmetic,
//  comparison (affinity + collation), three-valued logic, IN / BETWEEN /
//  LIKE / CASE / CAST, function calls, aggregate / window values and
//  subqueries.
//  Contract: framework/View/ENGINE.md, "SQL engine"; layouts: sql.inc.
//
//    (t,a,b)  _sql_eval(node)                the value, plain (a V_STR never has a subtype)
//    (t,a,b)  _sql_eval_st(node)             the value with its subtype (V_JSON) where
//                                            SQLite keeps it (ENGINE.md, "JSON subtype")
//    0/1/-1   _sql_truth(node)               WHERE / ON / HAVING: -1 = NULL
//    int      _sql_cmp_aff(l_node, r_node)   comparison affinity
//    fn       _sql_cmp_coll(l_node, r_node)  comparison collation (0 = BINARY)
//    -1/0/1/2 _sql_cmp_vals(l*, r*, aff, coll)   2 when either is NULL
//    void     _sql_persist(slot*)            copies TEXT / BLOB bytes into the arena
// ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"
.include "sqlthread.inc"

SECTION_CSTRING
l_subcols1: .asciz "sub-select returns "
l_subcols2: .asciz " columns - expected 1"
l_subcols3: .asciz " columns - expected "
l_empty:    .asciz ""
l_rowvalue: .asciz "row value misused"
l_intovf:   .asciz "integer overflow"

// eval frame: two value slots on the stack
.equ EV_L, 0
.equ EV_R, 24
.equ EV_X, 48
.equ EV_FRAME, 80

.macro EV_LEAVE
    add sp, sp, #EV_FRAME
    LEAVE
.endm

SECTION_TEXT

// void _sql_persist(slot*) — TEXT / BLOB bytes copied into the arena
FN _sql_persist
    ldr x9, [x0]
    cmp x9, #V_STR
    b.eq 1f
    cmp x9, #V_JSON
    b.eq 1f
    cmp x9, #V_BLOB
    b.eq 1f
    ret
1:  stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov x19, x0
    ldr x0, [x19, #SLOT_B]
    add x0, x0, #1
    bl _arena_alloc
    cbz x0, 9f
    mov x20, x0
    ldr x1, [x19, #SLOT_A]
    ldr x2, [x19, #SLOT_B]
    bl _mem_copy
    strb wzr, [x0]
    str x20, [x19, #SLOT_A]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret
9:  bl _sql_throw_nomem

// aff _sql_cmp_aff(l, r) — SQLite's sqlite3CompareAffinity
FN _sql_cmp_aff
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov x19, x1
    bl _sql_expr_aff
    mov x20, x0
    mov x0, x19
    bl _sql_expr_aff
    cmp x20, #AFF_NONE              // a1 x20, a2 x0
    b.ls 2f
    cmp x0, #AFF_NONE
    b.ls 3f
    cmp x20, #AFF_NUMERIC
    b.hs 1f
    cmp x0, #AFF_NUMERIC
    b.hs 1f
    mov x0, #AFF_BLOB
    b 9f
1:  mov x0, #AFF_NUMERIC
    b 9f
2:  orr x0, x0, #AFF_NONE           // a1 none: a2
    b 9f
3:  mov x0, x20                     // a2 none: a1
9:  ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// fn _sql_cmp_coll(l, r) — explicit left, explicit right, left, right
FN _sql_cmp_coll
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    mov x19, x0
    mov x20, x1
    bl _sql_expr_coll
    mov x21, x0
    cbnz x1, 8f                     // explicit on the left
    mov x0, x20
    bl _sql_expr_coll
    cbnz x1, 9f
    mov x22, x0
    mov x0, x21
    cbnz x0, 9f
    mov x0, x22
    b 9f
8:  mov x0, x21
9:  ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// void _sql_apply_cmp_aff(slot*, aff) — numeric affinity on TEXT, or TEXT on numbers
FN _sql_apply_cmp_aff
apply_cmp_aff:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov x19, x0
    mov x20, x1
    ldr x9, [x19]
    cmp x20, #AFF_NUMERIC
    b.lo 2f
    cmp x9, #V_STR
    b.ne 9f
    ldp x0, x1, [x19]
    ldr x2, [x19, #16]
    mov x3, #AFF_NUMERIC
    bl _sql_affinity
    b 8f
2:  cmp x20, #AFF_TEXT
    b.ne 9f
    cmp x9, #V_INT
    b.eq 3f
    cmp x9, #V_FLOAT
    b.ne 9f
3:  ldp x0, x1, [x19]
    ldr x2, [x19, #16]
    bl _sql_to_text
8:  stp x0, x1, [x19]
    str x2, [x19, #16]
9:  ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// -1/0/1, 2 = NULL  _sql_cmp_vals(l*, r*, aff, coll) — on copies
FN _sql_cmp_vals
    ENTER
    sub sp, sp, #64
    mov x21, x2
    mov x22, x3
    ldp x9, x10, [x0]
    ldr x11, [x0, #16]
    stp x9, x10, [sp]
    str x11, [sp, #16]
    ldp x9, x10, [x1]
    ldr x11, [x1, #16]
    stp x9, x10, [sp, #24]
    str x11, [sp, #40]
    ldr x9, [sp]
    cbz x9, 8f
    ldr x9, [sp, #24]
    cbz x9, 8f
    mov x0, sp
    mov x1, x21
    bl apply_cmp_aff
    add x0, sp, #24
    mov x1, x21
    bl apply_cmp_aff
    mov x0, sp
    add x1, sp, #24
    mov x2, x22
    bl _sq_value_cmp
    b 9f
8:  mov x0, #2
9:  add sp, sp, #64
    LEAVE

// int cmp_nodes(l_node, r_node, lslot*, rslot*) — compare two evaluated
// operands with the nodes' affinity and collation: -1/0/1, 2 = NULL
cmp_nodes:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    bl _sql_cmp_aff
    mov x23, x0
    mov x0, x19
    mov x1, x20
    bl _sql_cmp_coll
    mov x3, x0
    mov x0, x21
    mov x1, x22
    mov x2, x23
    bl _sql_cmp_vals
    LEAVE

// 0/1/-1 _sql_truth(node)
FN _sql_truth
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _sql_eval
    bl _sql_is_true
    ldp x29, x30, [sp], #16
    ret

// (t,a,b) mk_int(v) — helper results
.macro RET_INT reg
    mov x1, \reg
    mov x0, #V_INT
    mov x2, #0
    EV_LEAVE
.endm
.macro RET_NULL
    mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
    EV_LEAVE
.endm

// eval node x19 child at offset into stack slot at offset
.macro EVAL_INTO child, off
    ldr x0, [x19, #\child]
    bl _sql_eval
    stp x0, x1, [sp, #\off]
    str x2, [sp, #(\off + 16)]
.endm

// (t,a,b) _sql_eval(node) — the value without a subtype
FN _sql_eval
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _sql_eval_st
    cmp x0, #V_JSON
    b.ne 1f
    mov x0, #V_STR
1:  ldp x29, x30, [sp], #16
    ret

// (t,a,b) _sql_eval_st(node) — the value, keeping a JSON subtype that
// reaches it: function results (and the SFF_PASS ones' arguments), CASE
// results, COLLATE, CAST AS TEXT, aggregate / window values, subquery and
// json_each rows. Children are evaluated with _sql_eval (no subtype) except
// those positions.
FN _sql_eval_st
    ENTER
    sub sp, sp, #EV_FRAME
    mov x19, x0
    ldr x20, [x19, #E_OP]
    cmp x20, #OP_COL
    b.ne 10f
    ldr x9, [x19, #E_V]             // SRC*
    ldr x10, [x19, #(E_V + 8)]      // column
    tbz x10, #63, 1f
    ldr x10, [x9, #SR_NCOL]         // the rowid slot
1:  ldr x11, [x9, #SR_ROW]
    mov x12, #SLOT_SIZE
    madd x11, x10, x12, x11
    ldp x0, x1, [x11]
    ldr x2, [x11, #16]
    cmn x0, #1                      // V_UNDEF never escapes
    b.ne 2f
    mov x0, #V_NULL
2:  EV_LEAVE
10: cmp x20, #OP_LIT
    b.ne 11f
    ldp x0, x1, [x19, #E_V]
    ldr x2, [x19, #(E_V + 16)]
    EV_LEAVE
11: cmp x20, #OP_EQ
    b.lo 12f
    cmp x20, #OP_GE
    b.ls 100f
12: cmp x20, #OP_AND
    b.eq 200f
    cmp x20, #OP_OR
    b.eq 210f
    cmp x20, #OP_FUNC
    b.eq 300f
    cmp x20, #OP_AGG
    b.eq 320f
    cmp x20, #OP_WIN
    b.eq 330f
    cmp x20, #OP_ADD
    b.lo 13f
    cmp x20, #OP_MOD
    b.ls 400f
13: cmp x20, #OP_CONCAT
    b.eq 450f
    cmp x20, #OP_BITAND
    b.lo 14f
    cmp x20, #OP_SHR
    b.ls 470f
14: cmp x20, #OP_NOT
    b.eq 220f
    cmp x20, #OP_NEG
    b.eq 500f
    cmp x20, #OP_BITNOT
    b.eq 510f
    cmp x20, #OP_IS
    b.eq 130f
    cmp x20, #OP_ISNULL
    b.eq 140f
    cmp x20, #OP_LIKE
    b.eq 600f
    cmp x20, #OP_BETWEEN
    b.eq 150f
    cmp x20, #OP_INLIST
    b.eq 700f
    cmp x20, #OP_INSEL
    b.eq 750f
    cmp x20, #OP_CASE
    b.eq 800f
    cmp x20, #OP_CAST
    b.eq 850f
    cmp x20, #OP_COLLATE
    b.eq 860f
    cmp x20, #OP_PARAM
    b.eq 870f
    cmp x20, #OP_SUBQ
    b.eq 900f
    cmp x20, #OP_EXISTS
    b.eq 920f
    cmp x20, #OP_VECTOR
    b.eq 990f
    cmp x20, #OP_RAISE              // D4b: RAISE(...) in trigger programs
    b.ne 994f
    mov x0, x19
    bl _dw_raise
994: RET_NULL

100: // comparisons
    EVAL_INTO E_L, EV_L
    EVAL_INTO E_R, EV_R
    ldr x0, [x19, #E_L]
    ldr x1, [x19, #E_R]
    add x2, sp, #EV_L
    add x3, sp, #EV_R
    bl cmp_nodes
    cmp x0, #2
    b.eq 190f
    cmp x20, #OP_EQ
    b.ne 101f
    cmp x0, #0
    cset x9, eq
    RET_INT x9
101: cmp x20, #OP_NE
    b.ne 102f
    cmp x0, #0
    cset x9, ne
    RET_INT x9
102: cmp x20, #OP_LT
    b.ne 103f
    cmp x0, #0
    cset x9, lt
    RET_INT x9
103: cmp x20, #OP_LE
    b.ne 104f
    cmp x0, #0
    cset x9, le
    RET_INT x9
104: cmp x20, #OP_GT
    b.ne 105f
    cmp x0, #0
    cset x9, gt
    RET_INT x9
105: cmp x0, #0
    cset x9, ge
    RET_INT x9
190: RET_NULL

130: // IS / IS NOT
    EVAL_INTO E_L, EV_L
    EVAL_INTO E_R, EV_R
    ldr x9, [sp, #EV_L]
    ldr x10, [sp, #EV_R]
    orr x11, x9, x10
    cbz x11, 132f                   // both NULL: equal
    cbz x9, 133f
    cbz x10, 133f
    ldr x0, [x19, #E_L]
    ldr x1, [x19, #E_R]
    add x2, sp, #EV_L
    add x3, sp, #EV_R
    bl cmp_nodes
    cbz x0, 132f
133: mov x9, #0
    b 134f
132: mov x9, #1
134: ldr x10, [x19, #E_FLAGS]
    tst x10, #EF_NOT
    b.eq 135f
    eor x9, x9, #1
135: RET_INT x9

140: // ISNULL / NOTNULL
    ldr x0, [x19, #E_L]
    bl _sql_eval
    cmp x0, #V_NULL
    cset x9, eq
    ldr x10, [x19, #E_FLAGS]
    tst x10, #EF_NOT
    b.eq 141f
    eor x9, x9, #1
141: RET_INT x9

150: // BETWEEN: L >= R AND L <= X
    EVAL_INTO E_L, EV_L
    EVAL_INTO E_R, EV_R
    ldr x0, [x19, #E_L]
    ldr x1, [x19, #E_R]
    add x2, sp, #EV_L
    add x3, sp, #EV_R
    bl cmp_nodes
    mov x21, #-1                    // ge: 1 / 0 / -1 (NULL)
    cmp x0, #2
    b.eq 151f
    cmp x0, #0
    cset x21, ge
151: EVAL_INTO E_X, EV_R
    ldr x0, [x19, #E_L]
    ldr x1, [x19, #E_X]
    add x2, sp, #EV_L
    add x3, sp, #EV_R
    bl cmp_nodes
    mov x22, #-1
    cmp x0, #2
    b.eq 152f
    cmp x0, #0
    cset x22, le
152: mov x0, x21                    // AND
    mov x1, x22
    bl and3
    b 230f                          // NOT flag, -1 → NULL

200: // AND
    ldr x0, [x19, #E_L]
    bl _sql_truth
    mov x21, x0
    cbz x21, 201f
    ldr x0, [x19, #E_R]
    bl _sql_truth
    mov x1, x0
    mov x0, x21
    bl and3
    b 240f
201: RET_INT xzr
210: // OR
    ldr x0, [x19, #E_L]
    bl _sql_truth
    mov x21, x0
    cmp x21, #1
    b.eq 211f
    ldr x0, [x19, #E_R]
    bl _sql_truth
    cmp x0, #1
    b.eq 211f
    cmn x21, #1
    b.eq 190b
    cmn x0, #1
    b.eq 190b
    RET_INT xzr
211: mov x9, #1
    RET_INT x9
220: // NOT
    ldr x0, [x19, #E_L]
    bl _sql_truth
    cmn x0, #1
    b.eq 190b
    eor x9, x0, #1
    RET_INT x9
230: // x0 = 1/0/-1, apply EF_NOT
    cmn x0, #1
    b.eq 190b
    ldr x10, [x19, #E_FLAGS]
    tst x10, #EF_NOT
    b.eq 231f
    eor x0, x0, #1
231: RET_INT x0
240: cmn x0, #1
    b.eq 190b
    RET_INT x0

300: // scalar function call
    ldr x21, [x19, #E_LIST]
    ldr x22, [x21, #L_N]            // argc
    mov x9, #SLOT_SIZE
    mul x23, x22, x9
    add x23, x23, #15
    and x23, x23, #~15
    sub sp, sp, x23
    mov x24, sp                     // argv
    mov x25, #0
301: cmp x25, x22
    b.hs 302f
    ldr x10, [x21, #L_DATA]
    ldr x0, [x10, x25, lsl #3]
    bl _sql_eval_st
    mov x9, #SLOT_SIZE
    madd x9, x25, x9, x24
    stp x0, x1, [x9]
    str x2, [x9, #16]
    add x25, x25, #1
    b 301b
302: // subtypes: kept for SFF_SUBTYPE functions; otherwise plain arguments,
    // x27 = bit i set when argument i (< 64) had the JSON subtype
    mov x27, #0
    ldr x9, [x19, #E_AUX]
    ldr x9, [x9, #SF_FLAGS]
    tst x9, #SFF_SUBTYPE
    b.ne 305f
    mov x25, #0
    mov x10, x24
304: cmp x25, x22
    b.hs 305f
    ldr x11, [x10]
    cmp x11, #V_JSON
    b.ne 3041f
    mov x11, #V_STR
    str x11, [x10]
    mov x12, #1
    lsl x12, x12, x25
    cmp x25, #64
    csel x12, xzr, x12, hs
    orr x27, x27, x12
3041: add x10, x10, #SLOT_SIZE
    add x25, x25, #1
    b 304b
305: mov x0, x21                    // the call's collation: the first
    bl list_coll                    // argument that has one
    LDQ x26, SQT_CTX
    str x0, [x26, #CTX_COLL]
    ldr x9, [x19, #E_AUX]
    str x9, [x26, #CTX_FUNC]
    ldr x10, [x9, #SF_FUNC]
    mov x0, x24
    mov x1, x22
    mov x2, x26
    blr x10
    // SFF_PASS: a result that is a JSON argument as is keeps the subtype
    cbz x27, 307f
    cmp x0, #V_STR
    b.ne 307f
    ldr x9, [x19, #E_AUX]
    ldr x9, [x9, #SF_FLAGS]
    tst x9, #SFF_PASS
    b.eq 307f
    mov x10, x24
306: cbz x27, 307f
    tbz x27, #0, 3061f
    ldp x11, x12, [x10, #8]
    cmp x11, x1
    ccmp x12, x2, #0, eq
    b.ne 3061f
    mov x0, #V_JSON
    b 307f
3061: lsr x27, x27, #1
    add x10, x10, #SLOT_SIZE
    b 306b
307: add sp, sp, x23
    LDQ x9, SQT_CTX
    ldr x10, [x9, #CTX_ERR]
    cbnz x10, 991f
    cmp x0, #V_FLOAT                // NaN results are NULL
    b.ne 303f
    fmov d0, x1
    fcmp d0, d0
    b.vc 303f
    RET_NULL
303: EV_LEAVE

320: // aggregate value
    ldr x9, [x19, #E_AUX2]
    ldp x0, x1, [x9, #AG_VAL]
    ldr x2, [x9, #(AG_VAL + 16)]
    EV_LEAVE
330: // window value
    ldr x9, [x19, #E_AUX2]
    ldp x0, x1, [x9, #WN_VAL]
    ldr x2, [x9, #(WN_VAL + 16)]
    EV_LEAVE

400: // + - * / %
    ldr x0, [x19, #E_L]
    bl _sql_eval
    bl _sql_num
    stp x0, x1, [sp, #EV_L]
    ldr x0, [x19, #E_R]
    bl _sql_eval
    bl _sql_num
    stp x0, x1, [sp, #EV_R]
    ldr x9, [sp, #EV_L]
    ldr x10, [sp, #EV_R]
    cbz x9, 190b
    cbz x10, 190b
    ldr x11, [sp, #(EV_L + 8)]
    ldr x12, [sp, #(EV_R + 8)]
    cmp x9, #V_INT
    b.ne 420f
    cmp x10, #V_INT
    b.ne 420f
    // integer arithmetic; overflow falls back to REAL
    cmp x20, #OP_ADD
    b.ne 401f
    adds x13, x11, x12
    b.vs 420f
    RET_INT x13
401: cmp x20, #OP_SUB
    b.ne 402f
    subs x13, x11, x12
    b.vs 420f
    RET_INT x13
402: cmp x20, #OP_MUL
    b.ne 403f
    mul x13, x11, x12
    smulh x14, x11, x12
    cmp x14, x13, asr #63
    b.ne 420f
    RET_INT x13
403: cbz x12, 190b                  // x / 0, x % 0: NULL
    cmp x20, #OP_DIV
    b.ne 404f
    cmn x12, #1                     // INT64_MIN / -1 overflows
    b.ne 4031f
    mov x14, #0x8000000000000000
    cmp x11, x14
    b.eq 420f
4031: sdiv x13, x11, x12
    RET_INT x13
404: cmn x12, #1                    // % -1 = 0
    b.ne 4041f
    RET_INT xzr
4041: sdiv x13, x11, x12
    msub x13, x13, x12, x11
    RET_INT x13
420: // REAL arithmetic
    ldp x0, x1, [sp, #EV_L]
    mov x2, #0
    bl _sql_real
    mov x21, x0
    ldp x0, x1, [sp, #EV_R]
    mov x2, #0
    bl _sql_real
    fmov d1, x0
    fmov d0, x21
    cmp x20, #OP_ADD
    b.ne 421f
    fadd d0, d0, d1
    b 430f
421: cmp x20, #OP_SUB
    b.ne 422f
    fsub d0, d0, d1
    b 430f
422: cmp x20, #OP_MUL
    b.ne 423f
    fmul d0, d0, d1
    b 430f
423: cmp x20, #OP_DIV
    b.ne 424f
    fcmp d1, #0.0
    b.eq 190b
    fdiv d0, d0, d1
    b 430f
424: // % on REALs: the integer parts, as a REAL
    fcvtzs x13, d0
    fcvtzs x14, d1
    cbz x14, 190b
    cmn x14, #1
    b.ne 4241f
    mov x14, #1
4241: sdiv x15, x13, x14
    msub x15, x15, x14, x13
    scvtf d0, x15
430: fcmp d0, d0
    b.vs 190b                       // NaN → NULL
    fmov x1, d0
    mov x0, #V_FLOAT
    mov x2, #0
    EV_LEAVE

450: // ||
    EVAL_INTO E_L, EV_L
    EVAL_INTO E_R, EV_R
    ldr x9, [sp, #EV_L]
    ldr x10, [sp, #EV_R]
    cbz x9, 190b
    cbz x10, 190b
    ldp x0, x1, [sp, #EV_L]
    ldr x2, [sp, #(EV_L + 16)]
    bl _sql_to_text
    stp x1, x2, [sp, #EV_L]
    ldp x0, x1, [sp, #EV_R]
    ldr x2, [sp, #(EV_R + 16)]
    bl _sql_to_text
    stp x1, x2, [sp, #EV_R]
    ldr x9, [sp, #(EV_L + 8)]
    add x0, x9, x2
    add x0, x0, #1
    bl _sql_alloc
    mov x21, x0
    ldp x1, x2, [sp, #EV_L]
    bl _mem_copy
    ldp x1, x2, [sp, #EV_R]
    bl _mem_copy
    mov x0, #V_STR
    mov x1, x21
    ldr x9, [sp, #(EV_L + 8)]
    ldr x10, [sp, #(EV_R + 8)]
    add x2, x9, x10
    EV_LEAVE

470: // & | << >>
    EVAL_INTO E_L, EV_L
    EVAL_INTO E_R, EV_R
    ldr x9, [sp, #EV_L]
    ldr x10, [sp, #EV_R]
    cbz x9, 190b
    cbz x10, 190b
    ldp x0, x1, [sp, #EV_R]
    ldr x2, [sp, #(EV_R + 16)]
    bl _sql_int
    mov x22, x0
    ldp x0, x1, [sp, #EV_L]
    ldr x2, [sp, #(EV_L + 16)]
    bl _sql_int
    mov x21, x0
    cmp x20, #OP_BITAND
    b.ne 471f
    and x9, x21, x22
    RET_INT x9
471: cmp x20, #OP_BITOR
    b.ne 472f
    orr x9, x21, x22
    RET_INT x9
472: mov x23, x20                   // shifts: a negative count reverses
    tbz x22, #63, 473f
    neg x22, x22
    cmp x23, #OP_SHL
    mov x9, #OP_SHR
    mov x10, #OP_SHL
    csel x23, x9, x10, eq
473: cmp x22, #64
    b.lo 475f
    mov x9, #0                      // shifted out entirely
    cmp x23, #OP_SHR
    b.ne 474f
    tbz x21, #63, 474f
    mov x9, #-1
474: RET_INT x9
475: cmp x23, #OP_SHL
    b.ne 476f
    lsl x9, x21, x22
    RET_INT x9
476: asr x9, x21, x22
    RET_INT x9

500: // unary -
    ldr x0, [x19, #E_L]
    bl _sql_eval
    cbz x0, 190b
    bl _sql_num
    cmp x0, #V_INT
    b.ne 502f
    mov x9, #0x8000000000000000
    cmp x1, x9
    b.eq 501f
    neg x9, x1
    RET_INT x9
501: mov x9, #0x43e0000000000000    // -INT64_MIN = 9.223372036854776e18
    mov x1, x9
    mov x0, #V_FLOAT
    mov x2, #0
    EV_LEAVE
502: eor x1, x1, #0x8000000000000000
    mov x0, #V_FLOAT
    mov x2, #0
    EV_LEAVE
510: // ~
    ldr x0, [x19, #E_L]
    bl _sql_eval
    cbz x0, 190b
    bl _sql_int
    mvn x9, x0
    RET_INT x9

600: // [NOT] LIKE / GLOB: like(pattern, string [, escape])
    sub sp, sp, #80
    ldr x0, [x19, #E_R]
    bl _sql_eval
    stp x0, x1, [sp]
    str x2, [sp, #16]
    ldr x0, [x19, #E_L]
    bl _sql_eval
    stp x0, x1, [sp, #24]
    str x2, [sp, #40]
    mov x21, #2
    ldr x0, [x19, #E_X]
    cbz x0, 601f
    bl _sql_eval
    stp x0, x1, [sp, #48]
    str x2, [sp, #64]
    mov x21, #3
601: mov x0, sp
    mov x1, x21
    LDQ x2, SQT_CTX
    ldr x9, [x19, #E_FLAGS]
    tst x9, #EF_GLOB
    b.ne 602f
    bl _sqlf_like
    b 603f
602: bl _sqlf_glob
603: add sp, sp, #80
    LDQ x9, SQT_CTX
    ldr x10, [x9, #CTX_ERR]
    cbnz x10, 991f
    cbz x0, 190b
    mov x0, x1
    b 230b

700: // [NOT] IN (list)
    ldr x0, [x19, #E_L]
    bl _sql_eval
    stp x0, x1, [sp, #EV_L]
    str x2, [sp, #(EV_L + 16)]
    ldr x21, [x19, #E_LIST]
    ldr x22, [x21, #L_N]
    cbz x22, 711f                   // x IN () is false, even for NULL
    ldr x9, [sp, #EV_L]
    cbz x9, 190b
    mov x23, #0                     // index
    mov x24, #0                     // saw NULL
701: cmp x23, x22
    b.hs 710f
    ldr x10, [x21, #L_DATA]
    ldr x25, [x10, x23, lsl #3]
    add x23, x23, #1
    mov x0, x25
    bl _sql_eval
    stp x0, x1, [sp, #EV_R]
    str x2, [sp, #(EV_R + 16)]
    cbnz x0, 702f
    mov x24, #1
    b 701b
702: ldr x0, [x19, #E_L]
    mov x1, x25
    add x2, sp, #EV_L
    add x3, sp, #EV_R
    bl cmp_nodes
    cbnz x0, 701b
    mov x0, #1                      // found
    b 230b
710: mov x0, #-1
    cbnz x24, 230b
711: mov x0, #0
    b 230b

750: // [NOT] IN (SELECT ...)
    ldr x0, [x19, #E_L]
    ldr x9, [x0, #E_OP]
    cmp x9, #OP_VECTOR
    b.ne 753f
    mov x0, x19                     // (a, b) IN (SELECT x, y ...)
    bl vec_in
    b 230b
753: bl _sql_eval
    stp x0, x1, [sp, #EV_L]
    str x2, [sp, #(EV_L + 16)]
    ldr x0, [x19, #E_AUX]
    mov x1, #-1
    bl _sql_exec_subq
    mov x21, x0                     // ROWSET*
    ldr x0, [x19, #E_AUX]
    bl subq_one_col
    ldr x22, [x21, #RS_N]
    cbz x22, 711b
    ldr x9, [sp, #EV_L]
    cbz x9, 190b
    ldr x0, [x19, #E_L]             // affinity: LHS vs the subquery column
    ldr x1, [x19, #E_AUX]
    bl subq_first_expr
    mov x1, x0
    mov x25, x0
    ldr x0, [x19, #E_L]
    bl _sql_cmp_aff
    mov x26, x0
    ldr x0, [x19, #E_L]
    mov x1, x25
    bl _sql_cmp_coll
    mov x27, x0
    mov x23, #0
    mov x24, #0
751: cmp x23, x22
    b.hs 710b
    ldr x10, [x21, #RS_ROWS]
    ldr x1, [x10, x23, lsl #3]      // row: column 0
    add x23, x23, #1
    ldr x9, [x1]
    cbnz x9, 752f
    mov x24, #1
    b 751b
752: add x0, sp, #EV_L
    mov x2, x26
    mov x3, x27
    bl _sql_cmp_vals
    cbnz x0, 751b
    mov x0, #1
    b 230b

800: // CASE
    ldr x21, [x19, #E_LIST]
    ldr x22, [x21, #L_N]
    mov x23, #0
    ldr x0, [x19, #E_L]
    cbz x0, 810f
    bl _sql_eval                    // CASE base WHEN v THEN r
    stp x0, x1, [sp, #EV_L]
    str x2, [sp, #(EV_L + 16)]
801: cmp x23, x22
    b.hs 820f
    ldr x10, [x21, #L_DATA]
    ldr x24, [x10, x23, lsl #3]
    ldr x9, [sp, #EV_L]
    cbz x9, 802f
    mov x0, x24
    bl _sql_eval
    stp x0, x1, [sp, #EV_R]
    str x2, [sp, #(EV_R + 16)]
    cbz x0, 802f
    ldr x0, [x19, #E_L]
    mov x1, x24
    add x2, sp, #EV_L
    add x3, sp, #EV_R
    bl cmp_nodes
    cbz x0, 830f
802: add x23, x23, #2
    b 801b
810: cmp x23, x22                   // CASE WHEN cond THEN r
    b.hs 820f
    ldr x10, [x21, #L_DATA]
    ldr x0, [x10, x23, lsl #3]
    bl _sql_truth
    cmp x0, #1
    b.eq 830f
    add x23, x23, #2
    b 810b
820: ldr x0, [x19, #E_X]
    cbz x0, 190b
    bl _sql_eval_st
    EV_LEAVE
830: add x23, x23, #1
    ldr x10, [x21, #L_DATA]
    ldr x0, [x10, x23, lsl #3]
    bl _sql_eval_st
    EV_LEAVE

850: // CAST: AS TEXT keeps a JSON value (and its subtype) as it is
    ldr x0, [x19, #E_L]
    bl _sql_eval_st
    ldr x3, [x19, #E_AUX]
    cmp x0, #V_JSON
    b.ne 851f
    cmp x3, #AFF_TEXT
    b.eq 852f
    mov x0, #V_STR
851: bl _sql_cast
852: EV_LEAVE
860: // COLLATE: the value itself
    ldr x0, [x19, #E_L]
    bl _sql_eval_st
    EV_LEAVE
870: // parameter
    LDQ x9, SQT_STMT
    cbz x9, 190b
    ldr x10, [x19, #E_AUX]
    ldr x11, [x9, #ST_NPARAM]
    cmp x10, x11
    b.hi 190b
    ldr x12, [x9, #ST_PARAMS]
    cbz x12, 190b
    mov x13, #SLOT_SIZE
    madd x12, x10, x13, x12
    ldp x0, x1, [x12]
    ldr x2, [x12, #16]
    EV_LEAVE

900: // scalar subquery (its value keeps a subtype, unless sorted / deduped)
    ldr x0, [x19, #E_AUX]
    mov x1, #SLF_ST_ALL
    bl _sql_mark_st
    ldr x0, [x19, #E_AUX]
    mov x1, #1
    bl _sql_exec_subq
    mov x21, x0
    ldr x0, [x19, #E_AUX]
    bl subq_one_col
    ldr x9, [x21, #RS_N]
    cbz x9, 190b
    ldr x10, [x21, #RS_ROWS]
    ldr x10, [x10]
    ldp x0, x1, [x10]
    ldr x2, [x10, #16]
    EV_LEAVE
920: // EXISTS
    ldr x0, [x19, #E_AUX]
    mov x1, #1
    bl _sql_exec_subq
    ldr x9, [x0, #RS_N]
    cmp x9, #0
    cset x9, ne
    RET_INT x9

990: LA x0, l_rowvalue
    bl _sql_throw
991: LDQ x9, SQT_CTX                // a function reported an error
    ldr x1, [x9, #CTX_ERR]
    ldr x0, [x9, #CTX_ERRCODE]
    bl _sql_throw_code

// 1/0/-1 and3(a, b) — leaf; three-valued AND
and3:
    cbz x0, 1f
    cbz x1, 1f
    cmn x0, #1
    b.eq 2f
    cmn x1, #1
    b.eq 2f
    mov x0, #1
    ret
1:  mov x0, #0
    ret
2:  mov x0, #-1
    ret

// fn list_coll(list) — collation of the first expression that has one
list_coll:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    str x21, [sp, #32]
    mov x19, x0
    mov x20, #0
1:  ldr x9, [x19, #L_N]
    cmp x20, x9
    b.hs 8f
    ldr x10, [x19, #L_DATA]
    ldr x0, [x10, x20, lsl #3]
    bl _sql_expr_coll
    cbnz x0, 9f
    add x20, x20, #1
    b 1b
8:  mov x0, #0
9:  ldp x19, x20, [sp, #16]
    ldr x21, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// node* subq_first_expr(lhs, sel) — the subquery's first result expression
subq_first_expr:
    mov x0, x1
1:  ldr x9, [x0, #SL_PRIOR]
    cbz x9, 2f
    mov x0, x9
    b 1b
2:  ldr x9, [x0, #SL_COLS]
    ldr x9, [x9, #L_DATA]
    ldr x9, [x9]
    ldr x0, [x9, #RC_EXPR]
    ret

// long vec_in(node) — (a, b, ...) IN (SELECT ...): 1 found, 0 not, -1 NULL
vec_in:
    ENTER
    mov x19, x0
    ldr x9, [x19, #E_L]
    ldr x20, [x9, #E_LIST]
    ldr x21, [x20, #L_N]            // n
    mov x9, #SLOT_SIZE
    mul x0, x21, x9
    bl _sql_alloc
    mov x22, x0                     // the LHS values
    mov x23, #0
1:  cmp x23, x21
    b.hs 2f
    ldr x9, [x20, #L_DATA]
    ldr x0, [x9, x23, lsl #3]
    bl _sql_eval
    mov x9, #SLOT_SIZE
    madd x9, x23, x9, x22
    stp x0, x1, [x9]
    str x2, [x9, #16]
    add x23, x23, #1
    b 1b
2:  ldr x0, [x19, #E_AUX]
    mov x1, #-1
    bl _sql_exec_subq
    mov x24, x0                     // ROWSET*
    ldr x9, [x19, #E_AUX]
    ldr x9, [x9, #SL_NCOL]
    cmp x9, x21
    b.ne 90f
    mov x25, #0                     // NULL seen
    mov x26, #0                     // row
3:  ldr x9, [x24, #RS_N]
    cmp x26, x9
    b.hs 8f
    mov x27, #0                     // column
    mov x28, #0                     // a NULL in this row
4:  cmp x27, x21
    b.hs 6f
    mov x9, #SLOT_SIZE
    madd x0, x27, x9, x22
    ldr x10, [x24, #RS_ROWS]
    ldr x10, [x10, x26, lsl #3]
    madd x1, x27, x9, x10
    ldr x9, [x0]
    ldr x10, [x1]
    cbz x9, 41f
    cbnz x10, 42f
41: mov x28, #1
    b 5f
42: stp x0, x1, [sp, #-16]!
    ldr x9, [x20, #L_DATA]          // affinity / collation of the pair
    ldr x0, [x9, x27, lsl #3]
    ldr x1, [x19, #E_AUX]
    mov x2, x27
    bl subq_expr
    str x0, [sp, #-16]!
    mov x1, x0
    ldr x9, [x20, #L_DATA]
    ldr x0, [x9, x27, lsl #3]
    bl _sql_cmp_aff
    ldr x1, [sp]
    str x0, [sp]
    ldr x9, [x20, #L_DATA]
    ldr x0, [x9, x27, lsl #3]
    bl _sql_cmp_coll
    mov x3, x0
    ldr x2, [sp], #16
    ldp x0, x1, [sp], #16
    bl _sql_cmp_vals
    cbnz x0, 7f                     // a mismatch: the next row
5:  add x27, x27, #1
    b 4b
6:  cbz x28, 9f                     // every pair equal: found
    mov x25, #1
7:  add x26, x26, #1
    b 3b
8:  neg x0, x25                     // not found: NULL when a NULL was seen
    LEAVE
9:  mov x0, #1
    LEAVE
90: mov x0, x9                      // "sub-select returns N columns - expected n"
    bl _sql_int_text
    mov x2, x1
    mov x1, x0
    LA x0, l_subcols1
    LA x3, l_subcols3
    bl _sql_msg
    mov x22, x0
    mov x0, x21
    bl _sql_int_text
    mov x2, x1
    mov x1, x0
    mov x0, x22
    LA x3, l_empty
    bl _sql_msg
    bl _sql_throw

// expr* subq_expr(sel, k) — leaf: result expression k of the leftmost core
subq_expr:
    mov x0, x1
1:  ldr x9, [x0, #SL_PRIOR]
    cbz x9, 2f
    mov x0, x9
    b 1b
2:  ldr x9, [x0, #SL_COLS]
    ldr x9, [x9, #L_DATA]
    ldr x9, [x9, x2, lsl #3]
    ldr x0, [x9, #RC_EXPR]
    ret

// void subq_one_col(sel) — "sub-select returns N columns - expected 1"
subq_one_col:
    ldr x9, [x0, #SL_NCOL]
    cmp x9, #1
    b.ne 1f
    ret
1:  mov x0, x9
    bl _sql_int_text
    mov x2, x1
    mov x1, x0
    LA x0, l_subcols1
    LA x3, l_subcols2
    bl _sql_msg
    bl _sql_throw
