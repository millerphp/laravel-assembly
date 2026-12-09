// ============================================================================
//  SQL query planning (AArch64) — once per SELECT core: the join order and,
//  for each table, how its rows are visited (a full scan, a rowid lookup or
//  range, an index equality prefix + range, a full index scan, forwards or
//  backwards). It is SQLite's planner without ANALYZE data, cut down: the
//  same LogEst cost model (whereLoopAddBtree / whereLoopOutputAdjust), the
//  same N-best path search (wherePathSolver) and the same test for an ORDER
//  BY / GROUP BY / DISTINCT that the visiting order already satisfies
//  (wherePathSatisfiesOrderBy), so that rows come out in SQLite's order.
//  The plan only decides which rows are visited and in what order: WHERE is
//  always evaluated in full, so a plan may visit a superset (automatic
//  indexes are costed but executed as scans — they visit the same rows in
//  the same order; an `x IN (...)` seek runs as the scan of the same index
//  in the same order, stopping at the equality prefix before x). INDEXED BY
//  / NOT INDEXED restrict the candidates as SQLite's. Also here: LEFT JOIN →
//  JOIN when WHERE rejects the NULL row, and the ON clauses of inner joins
//  moved into WHERE (both as SQLite).
//  Contract: framework/View/ENGINE.md, "SQL engine"; layouts: sql.inc.
//
//    void _sql_plan(sel)
// ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"
.include "sqlthread.inc"

// a WHERE / ON term
.equ TM_EXPR, 0
.equ TM_MASK, 8                     // sources it refers to (bit = SR_LEVEL)
.equ TM_OWNER, 16                   // SRC* whose ON it is (LEFT / fixed order), -1 none
.equ TM_EQK, 24                     // x = ...: SQLite's selectivity guess (10 / 20), else 0
.equ TM_SIZE, 32

// an index term ("pair"): [colnode, other, TM*], 24 bytes

// a candidate way to visit one source (SQLite's WhereLoop)
.equ WL_SRC, 0
.equ WL_PREREQ, 8                   // sources that must come before it
.equ WL_RRUN, 16                    // LogEst cost per visit
.equ WL_NOUT, 24                    // LogEst rows per visit
.equ WL_RSETUP, 32
.equ WL_PLAN, 40
.equ WL_IDX, 48
.equ WL_EQ, 56
.equ WL_LO, 64
.equ WL_HI, 72
.equ WL_PFL, 80
.equ WL_NEQ, 88
.equ WL_F, 96                       // WF_*
.equ WL_USED, 104                   // LIST of TM* it consumes
.equ WL_INPOS, 112                  // 1 + the index column an IN fills, 0 none
.equ WL_SIZE, 120

.equ WF_ONEROW, 1
.equ WF_IPK, 2                      // in rowid order
.equ WF_AUTO, 4                     // automatic index (costed; executed as a scan)
.equ WF_VIEW, 8                     // full scan of a subquery
.equ WF_INDEX, 16                   // in index order
.equ WF_NOORD, 32                   // no usable order

// an ORDER BY / GROUP BY / DISTINCT term the visiting order may satisfy
.equ OB_EXPR, 0                     // COLLATE stripped
.equ OB_COLL, 8                     // fn, 0 = BINARY
.equ OB_DESC, 16
.equ OB_BIG, 24                     // NULLS FIRST / LAST against the default
.equ OB_MASK, 32
.equ OB_CONST, 40
.equ OB_SIZE, 48

// a partial join order (SQLite's WherePath)
.equ PA_MASK, 0
.equ PA_NROW, 8
.equ PA_COST, 16
.equ PA_UNS, 24
.equ PA_ORD, 32                     // ORDER BY terms satisfied, -1 = not known yet
.equ PA_REV, 40                     // bit per level: visited backwards
.equ PA_LOOPS, 48

// pl_wctrl
.equ W_GROUPBY, 1
.equ W_DISTINCTBY, 2
.equ W_OBLIMIT, 4

.equ RUN_NOORDER, 1                 // Exec's run flag (SL_SORT while running)


SECTION_TEXT

// void _sql_plan(sel)
FN _sql_plan
    ENTER
    mov x19, x0
    ldr x9, [x19, #SL_FLAGS]
    tst x9, #SLF_PLANNED
    b.ne 99f
    orr x9, x9, #SLF_PLANNED
    str x9, [x19, #SL_FLAGS]
    ldr x20, [x19, #SL_FROM]
    cbz x20, 99f
    ldr x21, [x20, #L_N]
    cbz x21, 99f
    STQ x19, SQT_PL_SEL, x9
    STQ x21, SQT_PL_N, x9
    mov x9, #-1
    cmp x21, #63
    b.hs 1f
    mov x9, #1
    lsl x9, x9, x21
    sub x9, x9, #1
1:  STQ x9, SQT_PL_ALL, x10
    lsl x0, x21, #3                 // the sources by SR_LEVEL
    bl _sql_alloc
    mov x22, x0
    STQ x22, SQT_PL_SRCS, x9
    mov x23, #0                     // any RIGHT / FULL join
    mov x24, #0
2:  cmp x24, x21
    b.hs 3f
    ldr x10, [x20, #L_DATA]
    ldr x25, [x10, x24, lsl #3]
    ldr x9, [x25, #SR_LEVEL]
    str x25, [x22, x9, lsl #3]
    ldr x9, [x25, #SR_JOIN]
    and x9, x9, #JT_RIGHT
    orr x23, x23, x9
    str xzr, [x25, #SR_PLAN]
    str xzr, [x25, #SR_PEQ]
    str xzr, [x25, #SR_PLO]
    str xzr, [x25, #SR_PHI]
    str xzr, [x25, #SR_IDX]
    str xzr, [x25, #SR_PFLAGS]
    str xzr, [x25, #SR_KEY]
    str xzr, [x25, #SR_REV]
    ldr x9, [x25, #SR_KIND]         // the columns the query uses
    cmp x9, #SK_TABLE
    b.ne 21f
    ldr x9, [x25, #SR_TAB]
    ldr x0, [x9, #TB_NCOL]
    add x0, x0, #1
    bl _sql_alloc
    str x0, [x25, #SR_USED]
    mov x2, x0
    mov x0, x19
    mov x1, x25
    bl used_sel
21: add x24, x24, #1
    b 2b
3:  cmp x23, #0
    cset x9, ne
    cmp x21, #63
    csinc x9, x9, xzr, lo
    STQ x9, SQT_PL_FIXED, x10
    // LEFT JOIN → JOIN when WHERE rejects the NULL row
    cbnz x9, 5f
    mov x24, #0
4:  cmp x24, x21
    b.hs 5f
    ldr x10, [x20, #L_DATA]
    ldr x25, [x10, x24, lsl #3]
    add x24, x24, #1
    ldr x9, [x25, #SR_JOIN]
    tst x9, #JT_LEFT
    b.eq 4b
    ldr x0, [x19, #SL_WHERE]
    mov x1, x25
    bl inn_top
    cbz x0, 4b
    ldr x9, [x25, #SR_JOIN]
    mov x10, #(JT_LEFT | JT_OUTER)
    bic x9, x9, x10
    orr x9, x9, #JT_INNER
    str x9, [x25, #SR_JOIN]
    b 4b
5:  // the terms: WHERE, then each ON in FROM order
    mov x26, #0
    ldr x0, [x19, #SL_WHERE]
    mov x1, #0
    bl conjuncts
    mov x27, x0
    LDQ x28, SQT_PL_FIXED
    neg x28, x28                    // WHERE terms: no owner, or none can use them
    mov x0, x27
    mov x1, x26
    mov x2, x28
    bl add_terms
    mov x26, x0
    mov x24, #0
6:  cmp x24, x21
    b.hs 7f
    ldr x10, [x20, #L_DATA]
    ldr x25, [x10, x24, lsl #3]
    add x24, x24, #1
    ldr x0, [x25, #SR_ON]
    cbz x0, 6b
    mov x1, #0
    bl conjuncts
    mov x27, x0
    mov x28, #0
    LDQ x9, SQT_PL_FIXED
    ldr x10, [x25, #SR_JOIN]
    and x10, x10, #JT_LEFT
    orr x9, x9, x10
    cbz x9, 61f
    mov x28, x25                    // LEFT (or fixed order): its own ON only
61: mov x0, x27
    mov x1, x26
    mov x2, x28
    bl add_terms
    mov x26, x0
    cbnz x28, 6b
    // an inner join's ON is a WHERE term
    mov x0, #E_SIZE
    bl _sql_alloc
    mov x9, #OP_AND
    str x9, [x0, #E_OP]
    ldr x9, [x19, #SL_WHERE]
    ldr x10, [x25, #SR_ON]
    str x10, [x0, #E_R]
    str x9, [x0, #E_L]
    cbnz x9, 62f
    mov x0, x10
62: str x0, [x19, #SL_WHERE]
    str xzr, [x25, #SR_ON]
    b 6b
7:  STQ x26, SQT_PL_TERMS, x9
    mov x0, x19
    bl ob_setup
    // two passes, as SQLite: the row estimate, then with sorting costs
    STQ xzr, SQT_PL_NROWEST, x9
    bl solve
    cbz x0, 99f
    LDQ x9, SQT_PL_NOB
    cbz x9, 8f
    ldr x9, [x0, #PA_NROW]
    add x9, x9, #1
    STQ x9, SQT_PL_NROWEST, x10
    bl solve
    cbz x0, 99f
8:  mov x0, x0
    bl apply
99: LEAVE

// LIST* add_terms(exprs, list, owner)
add_terms:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    cbz x19, 9f
    mov x22, #0
1:  ldr x9, [x19, #L_N]
    cmp x22, x9
    b.hs 9f
    ldr x10, [x19, #L_DATA]
    ldr x23, [x10, x22, lsl #3]
    add x22, x22, #1
    mov x0, #TM_SIZE
    bl _sql_alloc
    mov x24, x0
    str x23, [x24, #TM_EXPR]
    str x21, [x24, #TM_OWNER]
    mov x0, x23
    bl expr_mask
    cbz x21, 2f                     // an outer join's ON needs its table
    cmn x21, #1
    b.eq 2f
    ldr x9, [x21, #SR_LEVEL]
    mov x10, #1
    lsl x10, x10, x9
    orr x0, x0, x10
2:  str x0, [x24, #TM_MASK]
    mov x0, x23
    bl eq_k
    str x0, [x24, #TM_EQK]
    mov x0, x20
    mov x1, x24
    bl _list_push
    mov x20, x0
    b 1b
9:  mov x0, x20
    LEAVE

// int eq_k(expr) — `col = x` / `col IS x`: 10 for a small integer, else 20
eq_k:
    ENTER
    mov x19, x0
    ldr x9, [x19, #E_OP]
    cmp x9, #OP_EQ
    b.eq 1f
    cmp x9, #OP_IS
    b.ne 8f
    ldr x9, [x19, #E_FLAGS]
    tst x9, #EF_NOT
    b.ne 8f
1:  ldr x0, [x19, #E_L]             // a column of this core on either side
    bl is_core_col
    mov x20, x0
    ldr x0, [x19, #E_R]
    bl is_core_col
    orr x9, x0, x20
    cbz x9, 8f
    mov x21, #20
    ldr x0, [x19, #E_R]             // the other side (commuted when the
    cbz x20, 2f                     // column is on the right)
    b 3f
2:  ldr x0, [x19, #E_L]
3:  bl small_int
    cbz x0, 4f
    mov x21, #10
4:  mov x0, x21
    LEAVE
8:  mov x0, #0
    LEAVE

// bool is_core_col(node) — leaf
is_core_col:
    cbz x0, 8f
    ldr x9, [x0, #E_OP]
    cmp x9, #OP_COL
    b.ne 8f
    ldr x9, [x0, #E_V]
    ldr x9, [x9, #SR_SEL]
    LDQ x10, SQT_PL_SEL
    cmp x9, x10
    b.ne 8f
    mov x0, #1
    ret
8:  mov x0, #0
    ret

// bool small_int(node) — leaf: an integer literal in -1..1
small_int:
    mov x11, #0
    ldr x9, [x0, #E_OP]
    cmp x9, #OP_NEG
    b.ne 1f
    ldr x0, [x0, #E_L]
    cbz x0, 8f
    mov x11, #1
    ldr x9, [x0, #E_OP]
1:  cmp x9, #OP_LIT
    b.ne 8f
    ldr x9, [x0, #E_V]
    cmp x9, #V_INT
    b.ne 8f
    ldr x9, [x0, #(E_V + 8)]
    cbz x11, 2f
    neg x9, x9
2:  add x9, x9, #1
    cmp x9, #2
    b.hi 8f
    mov x0, #1
    ret
8:  mov x0, #0
    ret

// --------------------------------------------------------------------------
//  LEFT JOIN simplification (sqlite3ExprImpliesNonNullRow)
// --------------------------------------------------------------------------

// bool inn_top(expr, src)
inn_top:
    ENTER
    mov x19, x0
    mov x20, x1
1:  cbz x19, 8f
    ldr x9, [x19, #E_OP]
    cmp x9, #OP_COLLATE
    b.ne 2f
    ldr x19, [x19, #E_L]
    b 1b
2:  cmp x9, #OP_ISNULL
    b.ne 3f
    ldr x10, [x19, #E_FLAGS]
    tst x10, #EF_NOT
    b.eq 5f
    ldr x19, [x19, #E_L]            // x NOTNULL: x
    b 5f
3:  cmp x9, #OP_AND
    b.ne 5f
    ldr x0, [x19, #E_L]
    mov x1, x20
    bl inn_top
    cbnz x0, 9f
    ldr x19, [x19, #E_R]
    b 1b
5:  mov x0, x19
    mov x1, x20
    bl inn_walk
    b 9f
8:  mov x0, #0
9:  LEAVE

// bool inn_walk(expr, src) — a column of src that makes expr NULL / false
inn_walk:
    ENTER
    mov x19, x0
    mov x20, x1
    cbz x19, 8f
    ldr x9, [x19, #E_OP]
    cmp x9, #OP_COL
    b.ne 1f
    ldr x10, [x19, #E_V]
    cmp x10, x20
    cset x0, eq
    b 9f
1:  cmp x9, #OP_IS
    b.eq 8f
    cmp x9, #OP_ISNULL
    b.eq 8f
    cmp x9, #OP_VECTOR
    b.eq 8f
    cmp x9, #OP_FUNC
    b.eq 8f
    cmp x9, #OP_CASE
    b.eq 8f
    cmp x9, #OP_LIKE
    b.eq 8f
    cmp x9, #OP_MATCH
    b.eq 8f
    cmp x9, #OP_AGG
    b.eq 8f
    cmp x9, #OP_WIN
    b.eq 8f
    cmp x9, #OP_INSEL
    b.eq 8f
    cmp x9, #OP_SUBQ
    b.eq 8f
    cmp x9, #OP_EXISTS
    b.eq 8f
    cmp x9, #OP_LIT
    b.eq 8f
    cmp x9, #OP_PARAM
    b.eq 8f
    cmp x9, #OP_AND
    b.eq 2f
    cmp x9, #OP_OR
    b.eq 2f
    cmp x9, #OP_BETWEEN
    b.eq 3f
    cmp x9, #OP_INLIST
    b.ne 4f
    ldr x10, [x19, #E_LIST]
    cbz x10, 8f
    ldr x10, [x10, #L_N]
    cbz x10, 8f
3:  ldr x0, [x19, #E_L]
    mov x1, x20
    bl inn_walk
    b 9f
2:  ldr x0, [x19, #E_L]             // both sides
    mov x1, x20
    bl inn_walk
    cbz x0, 9f
    ldr x0, [x19, #E_R]
    mov x1, x20
    bl inn_walk
    b 9f
4:  ldr x0, [x19, #E_L]             // any operand
    mov x1, x20
    bl inn_walk
    cbnz x0, 9f
    ldr x0, [x19, #E_R]
    mov x1, x20
    bl inn_walk
    cbnz x0, 9f
    ldr x0, [x19, #E_X]
    mov x1, x20
    bl inn_walk
    cbnz x0, 9f
    ldr x21, [x19, #E_LIST]
    cbz x21, 8f
    mov x22, #0
5:  ldr x9, [x21, #L_N]
    cmp x22, x9
    b.hs 8f
    ldr x10, [x21, #L_DATA]
    ldr x0, [x10, x22, lsl #3]
    add x22, x22, #1
    mov x1, x20
    bl inn_walk
    cbz x0, 5b
    b 9f
8:  mov x0, #0
9:  LEAVE

// --------------------------------------------------------------------------
//  term analysis
// --------------------------------------------------------------------------

// LIST* conjuncts(expr, list) — the AND-ed terms of expr appended
conjuncts:
    ENTER
    mov x19, x0
    mov x20, x1
    cbz x19, 9f
    ldr x9, [x19, #E_OP]
    cmp x9, #OP_AND
    b.ne 5f
    ldr x0, [x19, #E_L]
    mov x1, x20
    bl conjuncts
    mov x1, x0
    ldr x0, [x19, #E_R]
    bl conjuncts
    mov x20, x0
    b 9f
5:  mov x0, x20
    mov x1, x19
    bl _list_push
    mov x20, x0
9:  mov x0, x20
    LEAVE

// mask expr_mask(expr) — the sources of the core the expression refers to
// (a correlated subquery or an aggregate: all of them)
expr_mask:
    ENTER
    mov x19, x0
    mov x20, #0
    cbz x19, 9f
    ldr x9, [x19, #E_OP]
    cmp x9, #OP_COL
    b.ne 2f
    ldr x10, [x19, #E_V]
    ldr x11, [x10, #SR_SEL]
    LDQ x12, SQT_PL_SEL
    cmp x11, x12
    b.ne 9f
    ldr x11, [x10, #SR_LEVEL]
    mov x20, #1
    lsl x20, x20, x11
    b 9f
2:  cmp x9, #OP_LIT
    b.eq 9f
    cmp x9, #OP_PARAM
    b.eq 9f
    cmp x9, #OP_AGG
    b.eq 7f
    cmp x9, #OP_WIN
    b.eq 7f
    cmp x9, #OP_BOUNDCOL
    b.eq 7f
    cmp x9, #OP_SUBQ
    b.eq 3f
    cmp x9, #OP_EXISTS
    b.eq 3f
    cmp x9, #OP_INSEL
    b.ne 4f
    ldr x0, [x19, #E_L]
    bl expr_mask
    mov x20, x0
3:  ldr x10, [x19, #E_AUX]
    ldr x10, [x10, #SL_FLAGS]
    tst x10, #SLF_CORREL
    b.ne 7f
    b 9f
4:  ldr x0, [x19, #E_L]
    bl expr_mask
    orr x20, x20, x0
    ldr x9, [x19, #E_OP]
    cmp x9, #OP_FUNC
    b.eq 41f
    ldr x0, [x19, #E_R]
    bl expr_mask
    orr x20, x20, x0
41: ldr x0, [x19, #E_X]
    bl expr_mask
    orr x20, x20, x0
    ldr x21, [x19, #E_LIST]
    cbz x21, 9f
    mov x22, #0
5:  ldr x9, [x21, #L_N]
    cmp x22, x9
    b.hs 9f
    ldr x10, [x21, #L_DATA]
    ldr x0, [x10, x22, lsl #3]
    add x22, x22, #1
    bl expr_mask
    orr x20, x20, x0
    b 5b
7:  LDQ x20, SQT_PL_ALL
9:  mov x0, x20
    LEAVE

// bool avail(expr, mask) — computable with the sources in mask positioned
avail:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x1
    bl expr_mask
    bic x0, x0, x19
    cmp x0, #0
    cset x0, eq
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// bool usable(tm, src) — may an index on src use the term
usable:
    ldr x9, [x0, #TM_OWNER]
    cmp x9, x1
    b.eq 7f
    cbnz x9, 8f
    LDQ x10, SQT_PL_FIXED
    cbnz x10, 8f
    ldr x10, [x1, #SR_JOIN]
    tst x10, #JT_LEFT
    b.ne 8f
7:  mov x0, #1
    ret
8:  mov x0, #0
    ret

// (op, colnode, other) match_term(expr, src, mask) — a comparison between a
// column of src and something available; op 0 = not usable. The op is
// turned around when the column is on the right.
match_term:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    ldr x22, [x19, #E_OP]
    cmp x22, #OP_EQ
    b.eq 1f
    cmp x22, #OP_LT
    b.lo 8f
    cmp x22, #OP_GE
    b.hi 8f
1:  ldr x23, [x19, #E_L]
    ldr x24, [x19, #E_R]
    mov x0, x23
    mov x1, x20
    bl is_src_col
    cbz x0, 2f
    mov x0, x24
    mov x1, x21
    bl avail
    cbz x0, 2f
    mov x0, x22
    mov x1, x23
    mov x2, x24
    LEAVE
2:  mov x0, x24
    mov x1, x20
    bl is_src_col
    cbz x0, 8f
    mov x0, x23
    mov x1, x21
    bl avail
    cbz x0, 8f
    mov x0, x22                     // a < col  ≡  col > a
    cmp x22, #OP_LT
    b.ne 3f
    mov x0, #OP_GT
3:  cmp x22, #OP_LE
    b.ne 4f
    mov x0, #OP_GE
4:  cmp x22, #OP_GT
    b.ne 5f
    mov x0, #OP_LT
5:  cmp x22, #OP_GE
    b.ne 6f
    mov x0, #OP_LE
6:  mov x1, x24
    mov x2, x23
    LEAVE
8:  mov x0, #0
    LEAVE

// bool is_src_col(node, src) — leaf
is_src_col:
    ldr x9, [x0, #E_OP]
    cmp x9, #OP_COL
    b.ne 8f
    ldr x9, [x0, #E_V]
    cmp x9, x1
    b.ne 8f
    mov x0, #1
    ret
8:  mov x0, #0
    ret

// int node_col(colnode, src) — leaf: the column; the rowid (and its alias) -1
node_col:
    ldr x9, [x0, #(E_V + 8)]
    ldr x10, [x1, #SR_KIND]
    cmp x10, #SK_TABLE
    b.ne 1f
    ldr x10, [x1, #SR_TAB]
    ldr x10, [x10, #TB_IPK]
    cmp x9, x10
    b.ne 1f
    mov x9, #-1
1:  mov x0, x9
    ret

// bool aff_ok(colnode, other, idx_aff) — SQLite's sqlite3IndexAffinityOk
aff_ok:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x2
    bl _sql_cmp_aff
    cmp x0, #AFF_TEXT
    b.lo 7f
    b.ne 2f
    cmp x19, #AFF_TEXT
    cset x0, eq
    b 9f
2:  cmp x19, #AFF_NUMERIC
    cset x0, hs
    b 9f
7:  mov x0, #1
9:  ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// fn norm_coll(fn) — leaf: BINARY as 0
norm_coll:
    LA x9, _coll_binary
    cmp x0, x9
    csel x0, xzr, x0, eq
    ret

// pair* mk_pair(colnode, other, tm)
mk_pair:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    str x21, [sp, #32]
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x0, #24
    bl _sql_alloc
    stp x19, x20, [x0]
    str x21, [x0, #16]
    ldp x19, x20, [sp, #16]
    ldr x21, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// aff src_aff(src, col) — leaf; -1 = the rowid (INTEGER)
src_aff:
    tbnz x1, #63, 1f
    ldr x9, [x0, #SR_COLS]
    mov x10, #CO_SIZE
    madd x9, x1, x10, x9
    ldr x0, [x9, #CO_AFF]
    ret
1:  mov x0, #AFF_INTEGER
    ret

// pair* | 0 find_eq(src, col, idx_aff, idx_coll, mask, check) — col = x
// (check = 0: any affinity / collation)
find_eq:
    ENTER
    sub sp, sp, #16
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    str x5, [sp]
    mov x24, #0
1:  LDQ x9, SQT_PL_TERMS
    cbz x9, 8f
    ldr x10, [x9, #L_N]
    cmp x24, x10
    b.hs 8f
    ldr x10, [x9, #L_DATA]
    ldr x25, [x10, x24, lsl #3]     // TM*
    add x24, x24, #1
    mov x0, x25
    mov x1, x19
    bl usable
    cbz x0, 1b
    ldr x0, [x25, #TM_EXPR]
    mov x1, x19
    mov x2, x23
    bl match_term
    cmp x0, #OP_EQ
    b.ne 1b
    mov x26, x1
    mov x27, x2
    mov x0, x26
    mov x1, x19
    bl node_col
    cmp x0, x20
    b.ne 1b
    ldr x9, [sp]
    cbz x9, 2f
    mov x0, x26
    mov x1, x27
    mov x2, x21
    bl aff_ok
    cbz x0, 1b
    tbnz x20, #63, 2f               // the rowid: no collation
    mov x0, x26
    mov x1, x27
    bl _sql_cmp_coll
    bl norm_coll
    mov x28, x0
    mov x0, x22
    bl norm_coll
    cmp x0, x28
    b.ne 1b
2:  mov x0, x26
    mov x1, x27
    mov x2, x25
    bl mk_pair
    add sp, sp, #16
    LEAVE
8:  mov x0, #0
    add sp, sp, #16
    LEAVE

// (pair*, nIn) | 0 find_in(src, col, idx_coll, mask) — col IN (list) /
// col IN (SELECT one column) whose right side is available; nIn: the list's
// LogEst size, 46 (25 rows) for a subquery
find_in:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, #0
1:  LDQ x9, SQT_PL_TERMS
    cbz x9, 8f
    ldr x10, [x9, #L_N]
    cmp x23, x10
    b.hs 8f
    ldr x10, [x9, #L_DATA]
    ldr x24, [x10, x23, lsl #3]     // TM*
    add x23, x23, #1
    mov x0, x24
    mov x1, x19
    bl usable
    cbz x0, 1b
    ldr x25, [x24, #TM_EXPR]
    ldr x9, [x25, #E_OP]
    cmp x9, #OP_INLIST
    b.eq 2f
    cmp x9, #OP_INSEL
    b.ne 1b
2:  ldr x9, [x25, #E_FLAGS]
    tst x9, #EF_NOT
    b.ne 1b
    ldr x0, [x25, #E_L]
    mov x1, x19
    bl is_src_col
    cbz x0, 1b
    ldr x0, [x25, #E_L]
    mov x1, x19
    bl node_col
    cmp x0, x20
    b.ne 1b
    ldr x9, [x24, #TM_MASK]         // the rest available
    ldr x10, [x19, #SR_LEVEL]
    mov x11, #1
    lsl x11, x11, x10
    bic x9, x9, x11
    bics xzr, x9, x22
    b.ne 1b
    tbnz x20, #63, 3f               // an index column: its collation
    ldr x0, [x25, #E_L]
    bl _sql_expr_coll
    bl norm_coll
    mov x26, x0
    mov x0, x21
    bl norm_coll
    cmp x0, x26
    b.ne 1b
3:  ldr x9, [x25, #E_OP]
    mov x26, #46
    cmp x9, #OP_INSEL
    b.eq 4f
    ldr x9, [x25, #E_LIST]
    ldr x0, [x9, #L_N]
    cbz x0, 1b
    bl log_est
    mov x26, x0
4:  ldr x0, [x25, #E_L]
    mov x1, #0
    mov x2, x24
    bl mk_pair
    mov x1, x26
    LEAVE
8:  mov x0, #0
    LEAVE

// int find_range(src, col, idx_aff, idx_coll, mask, out*) — bounds found
// (0..2); out: [lo pair, hi pair, flags]
find_range:
    ENTER
    sub sp, sp, #16
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    mov x28, x5
    stp xzr, xzr, [x28]
    str xzr, [x28, #16]
    mov x24, #0
1:  LDQ x9, SQT_PL_TERMS
    cbz x9, 80f
    ldr x10, [x9, #L_N]
    cmp x24, x10
    b.hs 80f
    ldr x10, [x9, #L_DATA]
    ldr x25, [x10, x24, lsl #3]
    add x24, x24, #1
    mov x0, x25
    mov x1, x19
    bl usable
    cbz x0, 1b
    ldr x0, [x25, #TM_EXPR]
    ldr x9, [x0, #E_OP]
    cmp x9, #OP_BETWEEN
    b.eq 20f
    mov x1, x19
    mov x2, x23
    bl match_term
    cmp x0, #OP_LT
    b.lo 1b
    str x0, [sp]                    // op
    mov x26, x1
    mov x27, x2
    mov x0, x26
    mov x1, x19
    bl node_col
    cmp x0, x20
    b.ne 1b
    mov x0, x26
    mov x1, x27
    mov x2, x21
    bl aff_ok
    cbz x0, 1b
    tbnz x20, #63, 11f
    bl coll_chk
    cbz x0, 1b
11: mov x0, x26
    mov x1, x27
    mov x2, x25
    bl mk_pair
    ldr x9, [sp]
    cmp x9, #OP_GT                  // > / >=: the lower bound
    b.lo 12f
    ldr x10, [x28]
    cbnz x10, 1b                    // the first one found wins
    str x0, [x28]
    cmp x9, #OP_GE
    b.ne 1b
    ldr x10, [x28, #16]
    orr x10, x10, #PF_LO_INCL
    str x10, [x28, #16]
    b 1b
12: ldr x10, [x28, #8]
    cbnz x10, 1b
    str x0, [x28, #8]
    cmp x9, #OP_LE
    b.ne 1b
    ldr x10, [x28, #16]
    orr x10, x10, #PF_HI_INCL
    str x10, [x28, #16]
    b 1b
20: // col BETWEEN a AND b
    ldr x9, [x0, #E_FLAGS]
    tst x9, #EF_NOT
    b.ne 1b
    str x0, [sp, #8]
    ldr x0, [x0, #E_L]
    mov x1, x19
    bl is_src_col
    cbz x0, 1b
    ldr x9, [sp, #8]
    ldr x0, [x9, #E_L]
    mov x1, x19
    bl node_col
    cmp x0, x20
    b.ne 1b
    ldr x9, [sp, #8]
    ldr x0, [x9, #E_R]
    mov x1, x23
    bl avail
    cbz x0, 1b
    ldr x9, [sp, #8]
    ldr x0, [x9, #E_X]
    mov x1, x23
    bl avail
    cbz x0, 1b
    ldr x9, [sp, #8]
    ldr x26, [x9, #E_L]
    ldr x27, [x9, #E_R]
    mov x0, x26
    mov x1, x27
    mov x2, x21
    bl aff_ok
    cbz x0, 1b
    tbnz x20, #63, 21f
    bl coll_chk
    cbz x0, 1b
21: ldr x9, [sp, #8]
    ldr x27, [x9, #E_X]
    mov x0, x26
    mov x1, x27
    mov x2, x21
    bl aff_ok
    cbz x0, 1b
    tbnz x20, #63, 22f
    bl coll_chk
    cbz x0, 1b
22: ldr x9, [x28]
    cbnz x9, 23f
    ldr x9, [sp, #8]
    ldr x1, [x9, #E_R]
    mov x0, x26
    mov x2, x25
    bl mk_pair
    str x0, [x28]
    ldr x10, [x28, #16]
    orr x10, x10, #PF_LO_INCL
    str x10, [x28, #16]
23: ldr x9, [x28, #8]
    cbnz x9, 1b
    ldr x9, [sp, #8]
    ldr x1, [x9, #E_X]
    mov x0, x26
    mov x2, x25
    bl mk_pair
    str x0, [x28, #8]
    ldr x10, [x28, #16]
    orr x10, x10, #PF_HI_INCL
    str x10, [x28, #16]
    b 1b
80: mov x0, #0
    ldr x9, [x28]
    cbz x9, 81f
    add x0, x0, #1
81: ldr x9, [x28, #8]
    cbz x9, 82f
    add x0, x0, #1
82: add sp, sp, #16
    LEAVE

// bool coll_chk() — find_range's: the comparison of (x26, x27) collates as
// the index column (x22)
coll_chk:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    mov x0, x26
    mov x1, x27
    bl _sql_cmp_coll
    bl norm_coll
    str x0, [sp, #16]
    mov x0, x22
    bl norm_coll
    ldr x9, [sp, #16]
    cmp x0, x9
    cset x0, eq
    ldp x29, x30, [sp], #32
    ret

// --------------------------------------------------------------------------
//  LogEst arithmetic
// --------------------------------------------------------------------------

// int lea(a, b) — leaf; sqlite3LogEstAdd
lea:
    cmp x0, x1
    b.ge 1f
    mov x9, x0
    mov x0, x1
    mov x1, x9
1:  sub x9, x0, x1
    cmp x9, #49
    b.gt 9f
    cmp x9, #31
    b.le 2f
    add x0, x0, #1
    ret
2:  LA x10, l_leatab
    ldrb w9, [x10, x9]
    add x0, x0, x9
9:  ret

// int estlog(n) — leaf: n <= 10 ? 0 : LogEst(n) - 33
estlog:
    cmp x0, #10
    b.le 8f
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl log_est
    sub x0, x0, #33
    ldp x29, x30, [sp], #16
    ret
8:  mov x0, #0
    ret

SECTION_CONST
l_leatab: .byte 10, 10, 9, 9, 8, 8, 7, 7, 7, 6, 6, 6, 5, 5, 5, 4, 4, 4, 4
          .byte 3, 3, 3, 3, 3, 3, 2, 2, 2, 2, 2, 2, 2
l_rowest: .byte 33, 32, 30, 28, 26
SECTION_TEXT

// --------------------------------------------------------------------------
//  the order the plan may provide: ORDER BY, else GROUP BY, else DISTINCT
// --------------------------------------------------------------------------

// void ob_setup(sel)
ob_setup:
    ENTER
    mov x19, x0
    STQ xzr, SQT_PL_NOB, x9
    STQ xzr, SQT_PL_WCTRL, x9
    STQ xzr, SQT_PL_OB, x9
    STQ xzr, SQT_PL_OBGRP, x9
    ldr x9, [x19, #SL_FLAGS]
    and x10, x9, #SLF_DISTINCT
    STQ x10, SQT_PL_DISTINCT, x11
    ldr x0, [x19, #SL_NCOL]
    add x0, x0, #59
    mov x9, #30
    udiv x0, x0, x9
    bl log_est
    STQ x0, SQT_PL_NCOL, x9
    ldr x9, [x19, #SL_FLAGS]
    tst x9, #SLF_AGG
    b.ne 0f
    tst x9, #SLF_WINDOW
    b.eq 1f
    bl ob_window
    b 99f
0:  tst x9, #SLF_AGG
    b.eq 1f
    ldr x20, [x19, #SL_GROUP]
    mov x21, #0                     // kind: expressions
    mov x22, #W_GROUPBY
    b 3f
1:  ldr x20, [x19, #SL_ORDER]
    cbz x20, 2f
    ldr x10, [x20, #L_N]
    cbz x10, 2f
    ldr x10, [x19, #SL_SORT]        // run flags while running
    tst x10, #RUN_NOORDER
    b.ne 2f
    mov x21, #1                     // ORDER BY terms
    mov x22, #0
    b 3f
2:  tst x9, #SLF_DISTINCT
    b.eq 99f
    ldr x20, [x19, #SL_COLS]
    mov x21, #2                     // result columns
    mov x22, #W_DISTINCTBY
3:  cbz x20, 99f
    ldr x23, [x20, #L_N]
    cbz x23, 99f
    cmp x23, #63
    b.hs 99f
    mov x9, #OB_SIZE
    mul x0, x23, x9
    bl _sql_alloc
    mov x24, x0
    mov x25, #0
4:  cmp x25, x23
    b.hs 9f
    ldr x10, [x20, #L_DATA]
    ldr x26, [x10, x25, lsl #3]
    mov x9, #OB_SIZE
    madd x27, x25, x9, x24
    cmp x21, #1
    b.eq 41f
    cbz x21, 43f
    ldr x26, [x26, #RC_EXPR]
    b 43f
41: ldr x9, [x26, #OT_FLAGS]
    and x10, x9, #OTF_DESC
    str x10, [x27, #OB_DESC]
    mov x11, #OTF_NULLSLAST
    cbz x10, 42f
    mov x11, #OTF_NULLSFIRST
42: and x11, x9, x11
    str x11, [x27, #OB_BIG]
    ldr x9, [x26, #OT_COL]
    ldr x26, [x26, #OT_EXPR]
    tbnz x9, #63, 43f
    ldr x10, [x19, #SL_COLS]
    ldr x10, [x10, #L_DATA]
    ldr x10, [x10, x9, lsl #3]
    ldr x26, [x10, #RC_EXPR]
43: mov x0, x26
    bl _sql_expr_coll
    bl norm_coll
    str x0, [x27, #OB_COLL]
44: ldr x9, [x26, #E_OP]
    cmp x9, #OP_COLLATE
    b.ne 45f
    ldr x26, [x26, #E_L]
    b 44b
45: str x26, [x27, #OB_EXPR]
    mov x0, x26
    bl expr_mask
    str x0, [x27, #OB_MASK]
    ldr x9, [x26, #E_OP]
    ldr x10, [x26, #E_FLAGS]
    and x10, x10, #EF_CONST
    cmp x9, #OP_LIT
    csinc x10, x10, xzr, ne
    cmp x9, #OP_PARAM
    csinc x10, x10, xzr, ne
    str x10, [x27, #OB_CONST]
    add x25, x25, #1
    b 4b
9:  STQ x24, SQT_PL_OB, x9
    STQ x23, SQT_PL_NOB, x9
    STQ x22, SQT_PL_WCTRL, x9
    cmp x22, #W_GROUPBY
    b.ne 99f
    // GROUP BY with an ORDER BY of as many terms: the GROUP BY takes its
    // ASC / DESC; the same terms: the grouping order may serve both
    ldr x25, [x19, #SL_ORDER]
    cbz x25, 99f
    ldr x9, [x25, #L_N]
    cmp x9, x23
    b.ne 99f
    ldr x10, [x19, #SL_SORT]
    tst x10, #RUN_NOORDER
    b.ne 99f
    mov x26, #1                     // identical so far
    mov x27, #0
91: cmp x27, x23
    b.hs 98f
    ldr x10, [x25, #L_DATA]
    ldr x10, [x10, x27, lsl #3]     // OT*
    ldr x11, [x10, #OT_FLAGS]
    and x12, x11, #OTF_DESC
    mov x9, #OB_SIZE
    madd x13, x27, x9, x24
    str x12, [x13, #OB_DESC]
    mov x9, #(OTF_NULLSFIRST | OTF_NULLSLAST)
    tst x11, x9
    csel x26, xzr, x26, ne
    ldr x9, [x10, #OT_COL]
    ldr x0, [x10, #OT_EXPR]
    tbnz x9, #63, 92f
    ldr x10, [x19, #SL_COLS]
    ldr x10, [x10, #L_DATA]
    ldr x10, [x10, x9, lsl #3]
    ldr x0, [x10, #RC_EXPR]
92: ldr x10, [x20, #L_DATA]
    ldr x1, [x10, x27, lsl #3]
    bl same_col
    and x26, x26, x0
    add x27, x27, #1
    b 91b
98: STQ x26, SQT_PL_OBGRP, x9
99: LEAVE

// void ob_window() — x19 = sel: the order the last window sorts its rows
// in (its PARTITION BY, then its ORDER BY), as SQLite's rewrite does
ob_window:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    ldr x9, [x19, #SL_WINS]
    cbz x9, 9f
    ldr x10, [x9, #L_N]
    cbz x10, 9f
    sub x10, x10, #1
    ldr x11, [x9, #L_DATA]
    ldr x11, [x11, x10, lsl #3]
    ldr x20, [x11, #WN_DEF]
    mov x21, #0                     // partition terms
    ldr x9, [x20, #WD_PART]
    cbz x9, 1f
    ldr x21, [x9, #L_N]
1:  mov x22, #0
    ldr x9, [x20, #WD_ORDER]
    cbz x9, 2f
    ldr x22, [x9, #L_N]
2:  add x23, x21, x22
    cbz x23, 9f
    cmp x23, #63
    b.hs 9f
    mov x9, #OB_SIZE
    mul x0, x23, x9
    bl _sql_alloc
    mov x24, x0
    mov x25, #0
3:  cmp x25, x23
    b.hs 8f
    mov x9, #OB_SIZE
    madd x27, x25, x9, x24
    cmp x25, x21
    b.hs 4f
    ldr x9, [x20, #WD_PART]
    ldr x9, [x9, #L_DATA]
    ldr x26, [x9, x25, lsl #3]
    b 6f
4:  ldr x9, [x20, #WD_ORDER]
    ldr x9, [x9, #L_DATA]
    sub x10, x25, x21
    ldr x10, [x9, x10, lsl #3]
    ldr x9, [x10, #OT_FLAGS]
    ldr x26, [x10, #OT_EXPR]
    and x10, x9, #OTF_DESC
    str x10, [x27, #OB_DESC]
    mov x11, #OTF_NULLSLAST
    cbz x10, 5f
    mov x11, #OTF_NULLSFIRST
5:  and x11, x9, x11
    str x11, [x27, #OB_BIG]
6:  mov x0, x26
    bl ob_fill
    add x25, x25, #1
    b 3b
8:  STQ x24, SQT_PL_OB, x9
    STQ x23, SQT_PL_NOB, x9
9:  ldp x29, x30, [sp], #16
    ret

// void ob_fill(expr) — x27 = OB entry: collation, expression, mask
ob_fill:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    bl _sql_expr_coll
    bl norm_coll
    str x0, [x27, #OB_COLL]
1:  ldr x9, [x19, #E_OP]
    cmp x9, #OP_COLLATE
    b.ne 2f
    ldr x19, [x19, #E_L]
    b 1b
2:  str x19, [x27, #OB_EXPR]
    mov x0, x19
    bl expr_mask
    str x0, [x27, #OB_MASK]
    ldr x9, [x19, #E_OP]
    ldr x10, [x19, #E_FLAGS]
    and x10, x10, #EF_CONST
    cmp x9, #OP_LIT
    csinc x10, x10, xzr, ne
    cmp x9, #OP_PARAM
    csinc x10, x10, xzr, ne
    str x10, [x27, #OB_CONST]
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// bool same_col(a, b) — leaf: the same expression, or the same column
same_col:
    cmp x0, x1
    b.eq 7f
    ldr x9, [x0, #E_OP]
    cmp x9, #OP_COL
    b.ne 8f
    ldr x10, [x1, #E_OP]
    cmp x10, #OP_COL
    b.ne 8f
    ldr x9, [x0, #E_V]
    ldr x10, [x1, #E_V]
    cmp x9, x10
    b.ne 8f
    ldr x9, [x0, #(E_V + 8)]
    ldr x10, [x1, #(E_V + 8)]
    cmp x9, x10
    b.ne 8f
7:  mov x0, #1
    ret
8:  mov x0, #0
    ret

// --------------------------------------------------------------------------
//  the path search (wherePathSolver)
// --------------------------------------------------------------------------

.equ SV_FROM, 0
.equ SV_TO, 8
.equ SV_NFROM, 16
.equ SV_NTO, 24
.equ SV_MX, 32
.equ SV_PASZ, 40
.equ SV_ILOOP, 48
.equ SV_MXI, 56
.equ SV_MXCOST, 64
.equ SV_MXUNS, 72
.equ SV_F, 80
.equ SV_I, 88
.equ SV_LIST, 96
.equ SV_LI, 104
.equ SV_REV, 112
.equ SV_SIZE, 128

// PATH* | 0 solve()
solve:
    ENTER
    sub sp, sp, #SV_SIZE
    LDQ x9, SQT_PL_N
    mov x10, #1
    cmp x9, #1
    b.ls 1f
    mov x10, #5
    cmp x9, #2
    b.eq 1f
    mov x10, #10
1:  str x10, [sp, #SV_MX]
    lsl x11, x9, #3
    add x11, x11, #PA_LOOPS
    str x11, [sp, #SV_PASZ]
    mul x0, x10, x11
    bl _sql_alloc
    str x0, [sp, #SV_FROM]
    ldr x10, [sp, #SV_MX]
    ldr x11, [sp, #SV_PASZ]
    mul x0, x10, x11
    bl _sql_alloc
    str x0, [sp, #SV_TO]
    ldr x9, [sp, #SV_FROM]
    LDQ x10, SQT_PL_NOB
    cmp x10, #0
    csetm x10, ne
    str x10, [x9, #PA_ORD]
    mov x9, #1
    str x9, [sp, #SV_NFROM]
    str xzr, [sp, #SV_ILOOP]
10: ldr x9, [sp, #SV_ILOOP]
    LDQ x10, SQT_PL_N
    cmp x9, x10
    b.hs 80f
    str xzr, [sp, #SV_NTO]
    str xzr, [sp, #SV_F]
11: ldr x9, [sp, #SV_F]
    ldr x10, [sp, #SV_NFROM]
    cmp x9, x10
    b.hs 70f
    ldr x11, [sp, #SV_PASZ]
    ldr x12, [sp, #SV_FROM]
    madd x19, x9, x11, x12          // pFrom
    str xzr, [sp, #SV_I]
12: ldr x9, [sp, #SV_I]
    LDQ x10, SQT_PL_N
    cmp x9, x10
    b.hs 69f
    ldr x10, [x19, #PA_MASK]
    lsr x11, x10, x9
    tbnz x11, #0, 68f
    mov x0, x9
    mov x1, x10
    bl allowed
    cbz x0, 68f
    LDQ x10, SQT_PL_SRCS
    ldr x9, [sp, #SV_I]
    ldr x0, [x10, x9, lsl #3]
    ldr x1, [x19, #PA_MASK]
    bl gen_loops
    str x0, [sp, #SV_LIST]
    str xzr, [sp, #SV_LI]
13: ldr x9, [sp, #SV_LIST]
    cbz x9, 68f
    ldr x10, [sp, #SV_LI]
    ldr x11, [x9, #L_N]
    cmp x10, x11
    b.hs 68f
    ldr x12, [x9, #L_DATA]
    ldr x20, [x12, x10, lsl #3]     // WL*
    add x10, x10, #1
    str x10, [sp, #SV_LI]
    ldr x9, [x20, #WL_F]            // no automatic index for < 3 outer rows
    tst x9, #WF_AUTO
    b.eq 14f
    ldr x9, [x19, #PA_NROW]
    cmp x9, #3
    b.lt 13b
14: ldr x9, [x20, #WL_RRUN]
    ldr x10, [x19, #PA_NROW]
    add x1, x9, x10
    ldr x0, [x20, #WL_RSETUP]
    bl lea
    ldr x1, [x19, #PA_UNS]
    bl lea
    mov x21, x0                     // rUnsorted
    ldr x9, [x19, #PA_NROW]
    ldr x10, [x20, #WL_NOUT]
    add x22, x9, x10                // nOut
    ldr x9, [sp, #SV_I]
    mov x10, #1
    lsl x10, x10, x9
    ldr x11, [x19, #PA_MASK]
    orr x23, x11, x10               // maskNew
    ldr x24, [x19, #PA_ORD]
    ldr x25, [x19, #PA_REV]
    tbz x24, #63, 15f
    str xzr, [sp, #SV_REV]
    add x0, x19, #PA_LOOPS
    ldr x1, [sp, #SV_ILOOP]
    mov x2, x20
    LDQ x3, SQT_PL_WCTRL
    add x4, sp, #SV_REV
    bl path_order
    mov x24, x0
    ldr x25, [sp, #SV_REV]
15: LDQ x9, SQT_PL_NROWEST              // first pass: no sorting costs
    cbz x9, 16f
    tbnz x24, #63, 16f
    LDQ x10, SQT_PL_NOB
    cmp x24, x10
    b.ge 16f
    mov x0, x24
    bl sort_cost
    mov x1, x0
    mov x0, x21
    bl lea
    add x26, x0, #3                 // rCost
    b 17f
16: mov x26, x21
    sub x21, x21, #2
17: ldr x9, [sp, #SV_ILOOP]         // a subquery scanned in the outer loop
    cbnz x9, 18f
    ldr x9, [x20, #WL_F]
    tst x9, #WF_VIEW
    b.eq 18f
    LDQ x9, SQT_PL_N
    cmp x9, #1
    b.ls 18f
    sub x26, x26, #10
    sub x22, x22, #30
18: ldr x27, [sp, #SV_TO]           // a path with the same sources and order kind
    mov x28, #0
19: ldr x9, [sp, #SV_NTO]
    cmp x28, x9
    b.hs 30f
    ldr x10, [sp, #SV_PASZ]
    madd x11, x28, x10, x27
    ldr x12, [x11, #PA_MASK]
    cmp x12, x23
    b.ne 191f
    ldr x12, [x11, #PA_ORD]
    eor x12, x12, x24
    tbz x12, #63, 20f
191: add x28, x28, #1
    b 19b
20: ldr x12, [x11, #PA_COST]        // keep it unless the new one is better
    cmp x12, x26
    b.lt 13b
    b.gt 40f
    ldr x12, [x11, #PA_NROW]
    cmp x12, x22
    b.lt 13b
    b.gt 40f
    ldr x12, [x11, #PA_UNS]
    cmp x12, x21
    b.le 13b
    b 40f
30: ldr x9, [sp, #SV_NTO]
    ldr x10, [sp, #SV_MX]
    cmp x9, x10
    b.lo 31f
    ldr x11, [sp, #SV_MXCOST]       // full: only better than the worst
    cmp x26, x11
    b.gt 13b
    b.lt 32f
    ldr x11, [sp, #SV_MXUNS]
    cmp x21, x11
    b.ge 13b
32: ldr x28, [sp, #SV_MXI]
    b 40f
31: mov x28, x9
    add x9, x9, #1
    str x9, [sp, #SV_NTO]
40: ldr x10, [sp, #SV_PASZ]
    ldr x27, [sp, #SV_TO]
    madd x11, x28, x10, x27
    str x23, [x11, #PA_MASK]
    str x22, [x11, #PA_NROW]
    str x26, [x11, #PA_COST]
    str x21, [x11, #PA_UNS]
    str x24, [x11, #PA_ORD]
    str x25, [x11, #PA_REV]
    ldr x9, [sp, #SV_ILOOP]
    mov x12, #0
41: cmp x12, x9
    b.hs 42f
    add x13, x19, #PA_LOOPS
    ldr x14, [x13, x12, lsl #3]
    add x13, x11, #PA_LOOPS
    str x14, [x13, x12, lsl #3]
    add x12, x12, #1
    b 41b
42: add x13, x11, #PA_LOOPS
    str x20, [x13, x9, lsl #3]
    ldr x9, [sp, #SV_NTO]           // full: find the worst
    ldr x10, [sp, #SV_MX]
    cmp x9, x10
    b.lo 13b
    ldr x27, [sp, #SV_TO]
    ldr x11, [sp, #SV_PASZ]
    str xzr, [sp, #SV_MXI]
    ldr x12, [x27, #PA_COST]
    str x12, [sp, #SV_MXCOST]
    ldr x12, [x27, #PA_NROW]        // (sic: SQLite seeds it with nRow)
    str x12, [sp, #SV_MXUNS]
    mov x13, #1
43: cmp x13, x10
    b.hs 13b
    madd x14, x13, x11, x27
    ldr x15, [x14, #PA_COST]
    ldr x16, [sp, #SV_MXCOST]
    cmp x15, x16
    b.gt 44f
    b.lt 45f
    ldr x15, [x14, #PA_UNS]
    ldr x16, [sp, #SV_MXUNS]
    cmp x15, x16
    b.le 45f
44: ldr x15, [x14, #PA_COST]
    str x15, [sp, #SV_MXCOST]
    ldr x15, [x14, #PA_UNS]
    str x15, [sp, #SV_MXUNS]
    str x13, [sp, #SV_MXI]
45: add x13, x13, #1
    b 43b
68: ldr x9, [sp, #SV_I]
    add x9, x9, #1
    str x9, [sp, #SV_I]
    b 12b
69: ldr x9, [sp, #SV_F]
    add x9, x9, #1
    str x9, [sp, #SV_F]
    b 11b
70: ldr x9, [sp, #SV_FROM]
    ldr x10, [sp, #SV_TO]
    str x10, [sp, #SV_FROM]
    str x9, [sp, #SV_TO]
    ldr x9, [sp, #SV_NTO]
    str x9, [sp, #SV_NFROM]
    cbz x9, 90f
    ldr x9, [sp, #SV_ILOOP]
    add x9, x9, #1
    str x9, [sp, #SV_ILOOP]
    b 10b
80: ldr x0, [sp, #SV_FROM]          // the cheapest
    ldr x15, [sp, #SV_FROM]
    ldr x11, [sp, #SV_PASZ]
    mov x12, #1
81: ldr x9, [sp, #SV_NFROM]
    cmp x12, x9
    b.hs 89f
    madd x13, x12, x11, x15
    ldr x14, [x0, #PA_COST]
    ldr x10, [x13, #PA_COST]
    cmp x14, x10
    csel x0, x13, x0, gt
    add x12, x12, #1
    b 81b
89: add sp, sp, #SV_SIZE
    LEAVE
90: mov x0, #0
    add sp, sp, #SV_SIZE
    LEAVE

// bool allowed(level, mask) — a LEFT / CROSS join's right side comes after
// everything written before it; a RIGHT join fixes the whole order
allowed:
    LDQ x10, SQT_PL_SRCS
    ldr x10, [x10, x0, lsl #3]
    LDQ x11, SQT_PL_FIXED
    cbnz x11, 1f
    ldr x10, [x10, #SR_JOIN]
    mov x11, #(JT_LEFT | JT_CROSS)
    tst x10, x11
    b.eq 7f
1:  mov x9, #1
    lsl x9, x9, x0
    sub x9, x9, #1
    and x10, x1, x9
    cmp x10, x9
    cset x0, eq
    ret
7:  mov x0, #1
    ret

// int sort_cost(nsorted) — whereSortingCost
sort_cost:
    ENTER
    mov x19, x0
    LDQ x20, SQT_PL_NROWEST
    LDQ x9, SQT_PL_NCOL
    add x21, x20, x9
    cmp x19, #0
    b.le 1f
    LDQ x10, SQT_PL_NOB
    sub x0, x10, x19
    mov x11, #100
    mul x0, x0, x11
    udiv x0, x0, x10
    bl log_est
    sub x0, x0, #66
    add x21, x21, x0
1:  LDQ x9, SQT_PL_DISTINCT
    cbz x9, 2f
    cmp x20, #10
    b.le 2f
    sub x20, x20, #10
2:  mov x0, x20
    bl estlog
    add x0, x21, x0
    LEAVE

// --------------------------------------------------------------------------
//  does a (partial) join order deliver the rows in the wanted order
//  (wherePathSatisfiesOrderBy): terms satisfied, -1 = maybe with more loops
// --------------------------------------------------------------------------

.equ PO_LOOPS, 0
.equ PO_N, 8
.equ PO_LAST, 16
.equ PO_W, 24
.equ PO_REVP, 32
.equ PO_SAT, 40
.equ PO_OD, 48
.equ PO_ODM, 56
.equ PO_READY, 64
.equ PO_I, 72
.equ PO_L, 80
.equ PO_REVV, 88
.equ PO_REVSET, 96
.equ PO_DC, 104
.equ PO_J, 112
.equ PO_NCOL, 120
.equ PO_NKEY, 128
.equ PO_COL, 136
.equ PO_RIDX, 144
.equ PO_IX, 152
.equ PO_SIZE, 160

// int path_order(loops*, nloop, last, wctrl, revp*)
path_order:
    ENTER
    sub sp, sp, #PO_SIZE
    str x0, [sp, #PO_LOOPS]
    str x1, [sp, #PO_N]
    str x2, [sp, #PO_LAST]
    str x3, [sp, #PO_W]
    str x4, [sp, #PO_REVP]
    LDQ x9, SQT_PL_NOB
    mov x28, #1
    lsl x28, x28, x9
    sub x28, x28, #1                // obDone
    LDQ x27, SQT_PL_OB
    mov x9, #1
    str x9, [sp, #PO_OD]
    str xzr, [sp, #PO_SAT]
    str xzr, [sp, #PO_ODM]
    str xzr, [sp, #PO_READY]
    str xzr, [sp, #PO_I]
    str xzr, [sp, #PO_L]
1:  ldr x9, [sp, #PO_OD]
    cbz x9, 80f
    ldr x9, [sp, #PO_SAT]
    cmp x9, x28
    b.eq 80f
    ldr x9, [sp, #PO_I]
    ldr x10, [sp, #PO_N]
    cmp x9, x10
    b.hi 80f
    cbz x9, 2f
    ldr x11, [sp, #PO_L]            // the previous loop is ready now
    ldr x11, [x11, #WL_SRC]
    ldr x11, [x11, #SR_LEVEL]
    mov x12, #1
    lsl x12, x12, x11
    ldr x13, [sp, #PO_READY]
    orr x13, x13, x12
    str x13, [sp, #PO_READY]
2:  cmp x9, x10
    b.hs 3f
    ldr x11, [sp, #PO_LOOPS]
    ldr x19, [x11, x9, lsl #3]
    str x19, [sp, #PO_L]
    ldr x11, [sp, #PO_W]
    tst x11, #W_OBLIMIT
    b.eq 4f
    add x9, x9, #1
    str x9, [sp, #PO_I]
    b 1b
3:  ldr x19, [sp, #PO_LAST]
    str x19, [sp, #PO_L]
4:  ldr x20, [x19, #WL_SRC]
    ldr x9, [x19, #WL_F]
    tst x9, #WF_NOORD
    b.eq 5f
    str xzr, [sp, #PO_OD]
    b 80f
5:  // ORDER BY terms made constant by `col = <outer>` in WHERE
    mov x21, #0
51: LDQ x9, SQT_PL_NOB
    cmp x21, x9
    b.hs 10f
    ldr x9, [sp, #PO_SAT]
    lsr x9, x9, x21
    tbnz x9, #0, 59f
    mov x9, #OB_SIZE
    madd x22, x21, x9, x27
    ldr x0, [x22, #OB_EXPR]
    mov x1, x20
    bl is_src_col
    cbz x0, 59f
    ldr x0, [x22, #OB_EXPR]
    mov x1, x20
    bl node_col
    mov x23, x0
    mov x0, x20
    mov x1, x23
    mov x2, #0
    mov x3, #0
    ldr x4, [sp, #PO_READY]
    mov x5, #0
    bl find_eq
    cbz x0, 59f
    tbnz x23, #63, 58f
    ldr x1, [x0, #8]
    ldr x0, [x0]
    bl _sql_cmp_coll
    bl norm_coll
    ldr x9, [x22, #OB_COLL]
    cmp x0, x9
    b.ne 59f
58: mov x9, #1
    lsl x9, x9, x21
    ldr x10, [sp, #PO_SAT]
    orr x10, x10, x9
    str x10, [sp, #PO_SAT]
59: add x21, x21, #1
    b 51b
10: ldr x9, [x19, #WL_F]
    tst x9, #WF_ONEROW
    b.ne 40f
    mov x10, #(WF_IPK | WF_VIEW)
    tst x9, x10
    b.eq 11f
    str xzr, [sp, #PO_IX]
    str xzr, [sp, #PO_NKEY]
    mov x10, #1
    str x10, [sp, #PO_NCOL]
    b 12f
11: tst x9, #WF_INDEX
    b.eq 79f                        // automatic index: no order
    ldr x10, [x19, #WL_IDX]
    str x10, [sp, #PO_IX]
    ldr x11, [x10, #IX_NKEY]
    str x11, [sp, #PO_NKEY]
    ldr x11, [x10, #IX_NFIELD]
    str x11, [sp, #PO_NCOL]
    ldr x11, [x10, #IX_UNIQUE]
    cmp x11, #0
    cset x11, ne
    str x11, [sp, #PO_OD]
12: str xzr, [sp, #PO_REVV]
    str xzr, [sp, #PO_REVSET]
    str xzr, [sp, #PO_DC]
    str xzr, [sp, #PO_J]
13: ldr x9, [sp, #PO_J]
    ldr x10, [sp, #PO_NCOL]
    cmp x9, x10
    b.hs 30f
    ldr x10, [x19, #WL_NEQ]
    cmp x9, x10
    b.hs 131f
    ldr x10, [x19, #WL_INPOS]       // an equality column (not the IN one)
    add x11, x9, #1
    cmp x10, x11
    b.ne 29f
131:
    ldr x10, [sp, #PO_IX]
    mov x11, #-1
    mov x12, #0
    cbz x10, 14f
    ldr x13, [x10, #IX_COLS]
    ldr x11, [x13, x9, lsl #3]
    ldr x13, [x10, #IX_DESC]
    ldr x12, [x13, x9, lsl #3]
    tbnz x11, #63, 14f
    ldr x13, [x20, #SR_TAB]
    ldr x13, [x13, #TB_IPK]
    cmp x11, x13
    b.ne 14f
    mov x11, #-1
14: str x11, [sp, #PO_COL]
    str x12, [sp, #PO_RIDX]
    ldr x9, [sp, #PO_OD]            // an unconstrained column that may be NULL
    cbz x9, 15f
    cmn x11, #1
    b.lt 141f
    b.eq 15f
    ldr x13, [x20, #SR_COLS]
    mov x14, #CO_SIZE
    madd x13, x11, x14, x13
    ldr x13, [x13, #CO_FLAGS]
    tst x13, #COF_NOTNULL
    b.ne 15f
141: str xzr, [sp, #PO_OD]
15: mov x21, #0                     // i
    mov x24, #-1                    // the matching term
    mov x25, #1                     // bOnce
16: cbz x25, 20f
    LDQ x9, SQT_PL_NOB
    cmp x21, x9
    b.hs 20f
    ldr x9, [sp, #PO_SAT]
    lsr x9, x9, x21
    tbnz x9, #0, 19f
    ldr x9, [sp, #PO_W]
    tst x9, #(W_GROUPBY | W_DISTINCTBY)
    csel x25, xzr, x25, eq
    ldr x9, [sp, #PO_COL]
    cmn x9, #1
    b.lt 19f
    mov x9, #OB_SIZE
    madd x22, x21, x9, x27
    ldr x0, [x22, #OB_EXPR]
    mov x1, x20
    bl is_src_col
    cbz x0, 19f
    ldr x0, [x22, #OB_EXPR]
    mov x1, x20
    bl node_col
    ldr x9, [sp, #PO_COL]
    cmp x0, x9
    b.ne 19f
    tbnz x9, #63, 18f
    ldr x10, [sp, #PO_IX]
    ldr x10, [x10, #IX_COLLS]
    ldr x9, [sp, #PO_J]
    ldr x0, [x10, x9, lsl #3]
    bl norm_coll
    ldr x9, [x22, #OB_COLL]
    cmp x0, x9
    b.ne 19f
18: mov x24, x21
    b 20f
19: add x21, x21, #1
    b 16b
20: tbnz x24, #63, 25f
    mov x9, #OB_SIZE
    madd x22, x24, x9, x27
    ldr x9, [sp, #PO_W]
    tst x9, #W_GROUPBY
    b.ne 22f
    ldr x10, [x22, #OB_DESC]
    cmp x10, #0
    cset x10, ne
    ldr x11, [sp, #PO_RIDX]
    ldr x12, [sp, #PO_REVSET]
    cbz x12, 21f
    ldr x12, [sp, #PO_REVV]
    eor x12, x12, x11
    cmp x12, x10
    b.eq 22f
    mov x24, #-1
    b 25f
21: eor x12, x11, x10
    str x12, [sp, #PO_REVV]
    mov x13, #1
    str x13, [sp, #PO_REVSET]
    cbz x12, 22f
    ldr x13, [sp, #PO_I]
    mov x14, #1
    lsl x14, x14, x13
    ldr x15, [sp, #PO_REVP]
    ldr x16, [x15]
    orr x16, x16, x14
    str x16, [x15]
22: ldr x10, [x22, #OB_BIG]         // NULLS FIRST / LAST against the default
    cbz x10, 23f
    mov x24, #-1
    b 25f
23: ldr x9, [sp, #PO_COL]
    cmn x9, #1
    b.ne 24f
    mov x10, #1
    str x10, [sp, #PO_DC]
24: mov x9, #1
    lsl x9, x9, x24
    ldr x10, [sp, #PO_SAT]
    orr x10, x10, x9
    str x10, [sp, #PO_SAT]
29: ldr x9, [sp, #PO_J]
    add x9, x9, #1
    str x9, [sp, #PO_J]
    b 13b
25: ldr x9, [sp, #PO_J]             // no match: the order ends here
    cbz x9, 26f
    ldr x10, [sp, #PO_NKEY]
    cmp x9, x10
    b.hs 30f
26: str xzr, [sp, #PO_OD]
30: ldr x9, [sp, #PO_DC]
    cbz x9, 40f
    mov x9, #1
    str x9, [sp, #PO_OD]
40: ldr x9, [sp, #PO_OD]            // distinct so far: terms on these sources
    cbz x9, 49f
    ldr x10, [x20, #SR_LEVEL]
    mov x11, #1
    lsl x11, x11, x10
    ldr x12, [sp, #PO_ODM]
    orr x12, x12, x11
    str x12, [sp, #PO_ODM]
    mov x21, #0
41: LDQ x9, SQT_PL_NOB
    cmp x21, x9
    b.hs 49f
    ldr x10, [sp, #PO_SAT]
    lsr x11, x10, x21
    tbnz x11, #0, 48f
    mov x9, #OB_SIZE
    madd x22, x21, x9, x27
    ldr x11, [x22, #OB_MASK]
    cbnz x11, 42f
    ldr x13, [x22, #OB_CONST]
    cbz x13, 48f
42: ldr x12, [sp, #PO_ODM]
    bics xzr, x11, x12
    b.ne 48f
    mov x9, #1
    lsl x9, x9, x21
    orr x10, x10, x9
    str x10, [sp, #PO_SAT]
48: add x21, x21, #1
    b 41b
49: ldr x9, [sp, #PO_I]
    add x9, x9, #1
    str x9, [sp, #PO_I]
    b 1b
79: mov x0, #0
    b 99f
80: ldr x9, [sp, #PO_SAT]
    cmp x9, x28
    b.ne 81f
    LDQ x0, SQT_PL_NOB
    b 99f
81: ldr x10, [sp, #PO_OD]
    cbnz x10, 85f
    LDQ x11, SQT_PL_NOB
82: sub x11, x11, #1
    cmp x11, #0
    b.le 84f
    mov x12, #1
    lsl x12, x12, x11
    sub x12, x12, #1
    and x13, x9, x12
    cmp x13, x12
    b.ne 82b
    mov x0, x11
    b 99f
84: mov x0, #0
    b 99f
85: mov x0, #-1
99: add sp, sp, #PO_SIZE
    LEAVE

// --------------------------------------------------------------------------
//  the candidate ways to visit one source (whereLoopAddBtree)
// --------------------------------------------------------------------------

.equ GL_IST, 0
.equ GL_SZT, 8
.equ GL_K, 16
.equ GL_IX, 24
.equ GL_COV, 32
.equ GL_SZI, 40
.equ GL_WL, 48
.equ GL_NEQ, 56
.equ GL_RNG, 64                     // 3 quads
.equ GL_NR, 88
.equ GL_TI, 96
.equ GL_INPOS, 104                  // 1 + the column of the IN term, 0 none
.equ GL_NIN, 112                    // its LogEst row count
.equ GL_SIZE, 128

// LIST* gen_loops(src, mask)
gen_loops:
    ENTER
    sub sp, sp, #GL_SIZE
    mov x19, x0
    mov x20, x1
    mov x21, #0
    ldr x22, [x19, #SR_TAB]
    mov x23, #200                   // rows (no ANALYZE: ~1M)
    ldr x9, [x19, #SR_KIND]
    cmp x9, #SK_SUBQ
    b.ne 1f
    ldr x0, [x19, #SR_SUB]
    bl est_rows
    mov x23, x0
1:  mov x0, x23
    bl estlog
    mov x24, x0                     // rLogSize
    mov x9, #0
    ldr x10, [x19, #SR_KIND]
    cmp x10, #SK_TABLE
    b.ne 2f
    ldr x11, [x22, #TB_FLAGS]
    tst x11, #TBF_WITHOUT_ROWID
    cset x9, eq
2:  str x9, [sp, #GL_IST]
    ldr x9, [x19, #SR_JOIN]
    tst x9, #JT_RIGHT
    b.ne 30f
    LDQ x9, SQT_PL_FIXED
    cbnz x9, 30f
    ldr x9, [x19, #SR_HINTL]        // INDEXED BY / NOT INDEXED: none
    cbnz x9, 30f
    // automatic indexes
    ldr x9, [sp, #GL_IST]
    cbnz x9, 3f
    ldr x10, [x19, #SR_KIND]
    cmp x10, #SK_SUBQ
    b.ne 30f
    ldr x10, [x19, #SR_SUB]
    ldr x10, [x10, #SL_FLAGS]
    tst x10, #SLF_CORREL
    b.ne 30f
    ldr x10, [x19, #SR_CTE]
    cbz x10, 3f
    ldr x10, [x10, #CT_REC]
    cbnz x10, 30f
3:  str xzr, [sp, #GL_TI]
4:  LDQ x9, SQT_PL_TERMS
    cbz x9, 30f
    ldr x10, [sp, #GL_TI]
    ldr x11, [x9, #L_N]
    cmp x10, x11
    b.hs 30f
    ldr x12, [x9, #L_DATA]
    ldr x25, [x12, x10, lsl #3]
    add x10, x10, #1
    str x10, [sp, #GL_TI]
    mov x0, x25
    mov x1, x19
    bl usable
    cbz x0, 4b
    ldr x0, [x25, #TM_EXPR]
    ldr x9, [x0, #E_OP]
    cmp x9, #OP_EQ
    b.ne 4b
    mov x1, x19
    mov x2, x20
    bl match_term
    cmp x0, #OP_EQ
    b.ne 4b
    mov x26, x1
    mov x27, x2
    mov x0, x26
    mov x1, x19
    bl node_col
    tbnz x0, #63, 4b
    mov x1, x0
    mov x0, x19
    bl src_aff
    mov x2, x0
    mov x0, x26
    mov x1, x27
    bl aff_ok
    cbz x0, 4b
    bl new_wl
    mov x28, x0
    add x9, x24, x23
    sub x9, x9, #25
    ldr x10, [sp, #GL_IST]
    cbz x10, 5f
    add x9, x9, #53
5:  cmp x9, #0
    csel x9, xzr, x9, lt
    str x9, [x28, #WL_RSETUP]
    mov x9, #43
    str x9, [x28, #WL_NOUT]
    mov x0, x24
    mov x1, #43
    bl lea
    str x0, [x28, #WL_RRUN]
    mov x9, #WF_AUTO
    str x9, [x28, #WL_F]
    mov x0, x26
    mov x1, x27
    mov x2, x25
    bl mk_pair
    mov x1, x0
    mov x0, x28
    bl wl_use
    mov x0, x28
    bl finish
    b 4b
30: // the full scan (INDEXED BY: only the index)
    ldr x9, [x19, #SR_HINTL]
    cmp x9, #0
    b.gt 50f
    bl new_wl
    mov x28, x0
    add x9, x23, #16
    str x9, [x28, #WL_RRUN]
    str x23, [x28, #WL_NOUT]
    mov x9, #WF_IPK
    ldr x10, [sp, #GL_IST]
    cbnz x10, 31f
    mov x9, #WF_NOORD
    ldr x10, [x19, #SR_KIND]
    cmp x10, #SK_SUBQ
    b.ne 31f
    mov x9, #(WF_VIEW | WF_IPK)
31: str x9, [x28, #WL_F]
    ldr x10, [x19, #SR_KIND]        // table-valued functions: after the
    cmp x10, #SK_TVF                // sources their arguments read; cost as
    b.eq 32f                        // SQLite's pragma / json vtabs report
    cmp x10, #SK_PRAGMA
    b.ne 33f
32: mov x9, #WF_NOORD
    str x9, [x28, #WL_F]
    mov x26, #0
    ldr x27, [x19, #SR_ARGS]
    cbz x27, 35f
    mov x25, #0
34: ldr x9, [x27, #L_N]
    cmp x25, x9
    b.hs 35f
    ldr x9, [x27, #L_DATA]
    ldr x0, [x9, x25, lsl #3]
    bl expr_mask
    orr x26, x26, x0
    add x25, x25, #1
    b 34b
35: ldr x9, [x19, #SR_LEVEL]
    mov x10, #1
    lsl x10, x10, x9
    bic x26, x26, x10
    str x26, [x28, #WL_PREREQ]
    mov x9, #43
    str x9, [x28, #WL_RRUN]
    str x9, [x28, #WL_NOUT]
33: mov x0, x28
    bl finish
    ldr x9, [sp, #GL_IST]
    cbz x9, 90f
    ldr x9, [x19, #SR_JOIN]
    tst x9, #JT_RIGHT
    b.ne 90f
    // rowid = x
    mov x0, x19
    mov x1, #-1
    mov x2, #AFF_INTEGER
    mov x3, #0
    mov x4, x20
    mov x5, #1
    bl find_eq
    cbz x0, 40f
    mov x26, x0
    bl new_wl
    mov x28, x0
    str xzr, [x28, #WL_NOUT]
    mov x0, x24
    mov x1, #16
    bl lea
    str x0, [x28, #WL_RRUN]
    mov x9, #(WF_ONEROW | WF_IPK)
    str x9, [x28, #WL_F]
    mov x9, #PL_ROWID_EQ
    str x9, [x28, #WL_PLAN]
    str x26, [x28, #WL_EQ]
    mov x0, x28
    mov x1, x26
    bl wl_use
    mov x0, x28
    bl finish
40: // a rowid range
    mov x0, x19
    mov x1, #-1
    mov x2, #AFF_INTEGER
    mov x3, #0
    mov x4, x20
    add x5, sp, #GL_RNG
    bl find_range
    cbz x0, 45f
    mov x1, x0
    mov x0, x23
    bl range_adj
    mov x26, x0
    bl new_wl
    mov x28, x0
    str x26, [x28, #WL_NOUT]
    mov x0, x24
    add x1, x26, #16
    bl lea
    str x0, [x28, #WL_RRUN]
    mov x9, #WF_IPK
    str x9, [x28, #WL_F]
    mov x9, #PL_ROWID_RANGE
    str x9, [x28, #WL_PLAN]
    bl take_range
    mov x0, x28
    bl finish
45: // rowid IN (...): executed as the rowid-order scan it is equivalent to
    mov x0, x19
    mov x1, #-1
    mov x2, #0
    mov x3, x20
    bl find_in
    cbz x0, 50f
    mov x26, x0
    mov x27, x1
    bl new_wl
    mov x28, x0
    mov x0, x24
    mov x1, #16
    bl lea
    add x0, x0, x27
    str x0, [x28, #WL_RRUN]
    str x27, [x28, #WL_NOUT]
    mov x9, #WF_IPK
    str x9, [x28, #WL_F]
    mov x0, x28
    mov x1, x26
    bl wl_use
    mov x0, x28
    bl finish
50: // indexes, the most recently created first (SQLite's list order)
    mov x0, x22
    bl tab_width
    str x0, [sp, #GL_SZT]
    ldr x9, [x22, #TB_IDX]
    mov x10, #0
    cbz x9, 51f
    ldr x10, [x9, #L_N]
51: ldr x9, [x19, #SR_HINTL]        // NOT INDEXED: no index
    cmn x9, #1
    csel x10, xzr, x10, eq
    str x10, [sp, #GL_K]
52: ldr x10, [sp, #GL_K]
    cbz x10, 90f
    sub x10, x10, #1
    str x10, [sp, #GL_K]
    ldr x9, [x22, #TB_IDX]
    ldr x9, [x9, #L_DATA]
    ldr x25, [x9, x10, lsl #3]      // IX*
    ldr x9, [x19, #SR_HINTL]        // INDEXED BY: that one only
    cmp x9, #0
    b.le 521f
    ldr x9, [x19, #SR_HINT]
    cmp x9, x25
    b.ne 52b
521: str x25, [sp, #GL_IX]
    ldr x9, [x25, #IX_WHERE]
    cbnz x9, 52b
    mov x0, x25
    mov x1, x22
    bl idx_width
    str x0, [sp, #GL_SZI]
    mov x0, x25
    mov x1, x22
    ldr x2, [x19, #SR_USED]
    bl ix_covers
    str x0, [sp, #GL_COV]
    ldr x9, [x19, #SR_HINTL]
    cmp x9, #0
    b.gt 53f
    mov x0, x25
    mov x1, x19
    bl helps_order
    cbnz x0, 53f
    ldr x9, [sp, #GL_COV]
    cbz x9, 60f
    ldr x9, [sp, #GL_SZI]
    ldr x10, [sp, #GL_SZT]
    cmp x9, x10
    b.hs 60f
53: // a full scan of the index
    bl new_wl
    mov x28, x0
    bl idx_ratio
    add x26, x23, x0
    add x26, x26, #1
    ldr x9, [sp, #GL_COV]
    mov x10, #PL_INDEX_SCAN
    cbnz x9, 54f
    mov x0, x25
    mov x1, x19
    bl lookup_red
    add x1, x23, #16
    sub x1, x1, x0
    mov x0, x26
    bl lea
    mov x26, x0
    mov x10, #PL_INDEX
54: str x10, [x28, #WL_PLAN]
    str x26, [x28, #WL_RRUN]
    str x23, [x28, #WL_NOUT]
    str x25, [x28, #WL_IDX]
    mov x9, #WF_INDEX
    str x9, [x28, #WL_F]
    mov x0, x28
    bl finish
60: // equality prefix (+ a range on the next column); one IN (...) may
    // stand for an equality: the seek then stops before it (the index order
    // is the same)
    bl new_wl
    mov x28, x0
    str xzr, [sp, #GL_NEQ]
    str xzr, [sp, #GL_INPOS]
61: ldr x9, [sp, #GL_NEQ]
    ldr x10, [x25, #IX_NKEY]
    cmp x9, x10
    b.hs 63f
    ldr x10, [x25, #IX_COLS]
    ldr x26, [x10, x9, lsl #3]
    tbnz x26, #63, 63f
    mov x0, x19
    mov x1, x26
    bl src_aff
    mov x2, x0
    ldr x9, [sp, #GL_NEQ]
    ldr x10, [x25, #IX_COLLS]
    ldr x3, [x10, x9, lsl #3]
    mov x0, x19
    mov x1, x26
    mov x4, x20
    mov x5, #1
    bl find_eq
    cbnz x0, 62f
    ldr x9, [sp, #GL_INPOS]
    cbnz x9, 63f
    ldr x9, [sp, #GL_NEQ]
    ldr x10, [x25, #IX_COLLS]
    ldr x2, [x10, x9, lsl #3]
    ldr x10, [x25, #IX_COLS]
    ldr x1, [x10, x9, lsl #3]
    mov x0, x19
    mov x3, x20
    bl find_in
    cbz x0, 63f
    str x1, [sp, #GL_NIN]
    ldr x9, [sp, #GL_NEQ]
    add x9, x9, #1
    str x9, [sp, #GL_INPOS]
    mov x1, x0
    mov x0, x28
    bl wl_use
    ldr x9, [sp, #GL_NEQ]
    add x9, x9, #1
    str x9, [sp, #GL_NEQ]
    b 61b
62: mov x26, x0
    ldr x9, [sp, #GL_INPOS]         // after an IN: a filter only
    cbnz x9, 621f
    mov x1, x0
    ldr x0, [x28, #WL_EQ]
    bl _list_push
    str x0, [x28, #WL_EQ]
621: mov x0, x28
    mov x1, x26
    bl wl_use
    ldr x9, [sp, #GL_NEQ]
    add x9, x9, #1
    str x9, [sp, #GL_NEQ]
    b 61b
63: str xzr, [sp, #GL_NR]
    ldr x9, [sp, #GL_NEQ]
    ldr x10, [x25, #IX_NKEY]
    cmp x9, x10
    b.hs 64f
    ldr x10, [x25, #IX_DESC]
    ldr x10, [x10, x9, lsl #3]
    cbnz x10, 64f
    ldr x10, [x25, #IX_COLS]
    ldr x26, [x10, x9, lsl #3]
    tbnz x26, #63, 64f
    mov x0, x19
    mov x1, x26
    bl src_aff
    mov x2, x0
    ldr x9, [sp, #GL_NEQ]
    ldr x10, [x25, #IX_COLLS]
    ldr x3, [x10, x9, lsl #3]
    mov x0, x19
    mov x1, x26
    mov x4, x20
    add x5, sp, #GL_RNG
    bl find_range
    str x0, [sp, #GL_NR]
64: ldr x9, [sp, #GL_NEQ]
    ldr x10, [sp, #GL_NR]
    orr x11, x9, x10
    cbz x11, 52b
    str x9, [x28, #WL_NEQ]
    // rows: SQLite's default index statistics
    mov x26, x23
    cbz x9, 66f
    mov x26, #0
    ldr x10, [x25, #IX_UNIQUE]
    ldr x11, [x25, #IX_NKEY]
    cbz x10, 65f
    cmp x9, x11
    b.eq 66f
65: mov x26, #23
    cmp x9, #5
    b.hi 66f
    LA x10, l_rowest
    sub x11, x9, #1
    ldrb w26, [x10, x11]
66: ldr x1, [sp, #GL_NR]
    cbz x1, 67f
    mov x0, x26
    bl range_adj
    mov x26, x0
    bl take_range
    ldr x9, [sp, #GL_INPOS]
    cbz x9, 67f
    str xzr, [x28, #WL_LO]          // (after an IN: not a seek bound)
    str xzr, [x28, #WL_HI]
    str xzr, [x28, #WL_PFL]
67: str x26, [x28, #WL_NOUT]
    bl idx_ratio
    add x1, x26, x0
    add x1, x1, #1
    mov x0, x24
    bl lea
    ldr x9, [sp, #GL_COV]
    cbnz x9, 68f
    add x1, x26, #16
    bl lea
68: ldr x9, [sp, #GL_INPOS]         // IN: its rows times the visits
    str x9, [x28, #WL_INPOS]
    cbz x9, 682f
    ldr x10, [sp, #GL_NIN]
    add x0, x0, x10
    ldr x11, [x28, #WL_NOUT]
    add x11, x11, x10
    str x11, [x28, #WL_NOUT]
682: str x0, [x28, #WL_RRUN]
    mov x9, #PL_INDEX
    str x9, [x28, #WL_PLAN]
    str x25, [x28, #WL_IDX]
    mov x9, #WF_INDEX               // one row: unique, every column, NOT NULL
    ldr x10, [x25, #IX_UNIQUE]      // (or a single column), no IN
    cbz x10, 69f
    ldr x10, [sp, #GL_INPOS]
    cbnz x10, 69f
    ldr x10, [sp, #GL_NEQ]
    ldr x11, [x25, #IX_NKEY]
    cmp x10, x11
    b.ne 69f
    cmp x11, #1
    b.eq 685f
    mov x12, #0
681: cmp x12, x11
    b.hs 685f
    ldr x13, [x25, #IX_COLS]
    ldr x13, [x13, x12, lsl #3]
    tbnz x13, #63, 69f
    ldr x14, [x19, #SR_COLS]
    mov x15, #CO_SIZE
    madd x14, x13, x15, x14
    ldr x14, [x14, #CO_FLAGS]
    tst x14, #COF_NOTNULL
    b.eq 69f
    add x12, x12, #1
    b 681b
685: orr x9, x9, #WF_ONEROW
69: str x9, [x28, #WL_F]
    mov x0, x28
    bl finish
    b 52b
90: mov x0, x21
    add sp, sp, #GL_SIZE
    LEAVE


// WL* new_wl() — for x19
new_wl:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x0, #WL_SIZE
    bl _sql_alloc
    str x19, [x0, #WL_SRC]
    ldp x29, x30, [sp], #16
    ret

// void finish(wl) — adjust its row estimate by the other terms; append
finish:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x0, [sp, #16]
    mov x1, x23
    bl out_adjust
    mov x0, x21
    ldr x1, [sp, #16]
    bl _list_push
    mov x21, x0
    ldp x29, x30, [sp], #32
    ret

// int idx_ratio() — leaf: (15 * szIdxRow) / szTabRow (gen_loops' frame)
idx_ratio:
    ldr x9, [sp, #GL_SZI]
    ldr x10, [sp, #GL_SZT]
    mov x11, #15
    mul x9, x9, x11
    udiv x0, x9, x10
    ret

// void take_range() — the bounds found into x28 (gen_loops' frame + 16)
take_range:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    ldr x9, [sp, #(GL_RNG + 16)]
    str x9, [x28, #WL_LO]
    ldr x9, [sp, #(GL_RNG + 24)]
    str x9, [x28, #WL_HI]
    ldr x9, [sp, #(GL_RNG + 32)]
    str x9, [x28, #WL_PFL]
    ldr x1, [x28, #WL_LO]
    cbz x1, 1f
    mov x0, x28
    bl wl_use
1:  ldr x1, [x28, #WL_HI]
    cbz x1, 2f
    mov x0, x28
    bl wl_use
2:  ldp x29, x30, [sp], #16
    ret

// void wl_use(wl, pair) — the term is consumed; its other side is a prerequisite
wl_use:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov x19, x0
    mov x20, x1
    ldr x0, [x19, #WL_USED]
    ldr x1, [x20, #16]
    bl _list_push
    str x0, [x19, #WL_USED]
    ldr x0, [x20, #8]
    cbnz x0, 1f
    ldr x9, [x20, #16]              // IN: the term's other sources
    ldr x0, [x9, #TM_MASK]
    ldr x9, [x19, #WL_SRC]
    ldr x9, [x9, #SR_LEVEL]
    mov x10, #1
    lsl x10, x10, x9
    bic x0, x0, x10
    b 2f
1:  bl expr_mask
2:  ldr x9, [x19, #WL_PREREQ]
    orr x9, x9, x0
    str x9, [x19, #WL_PREREQ]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// int range_adj(nout, bounds) — leaf; whereRangeScanEst without STAT4
range_adj:
    mov x9, #20
    mul x10, x1, x9
    sub x10, x0, x10
    cmp x1, #2
    b.ne 1f
    sub x10, x10, #20
1:  cmp x10, #10
    mov x11, #10
    csel x10, x11, x10, lt
    cmp x10, x0
    csel x0, x10, x0, lt
    ret

// void out_adjust(wl, rsize) — whereLoopOutputAdjust
out_adjust:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x9, [x19, #WL_SRC]
    ldr x9, [x9, #SR_LEVEL]
    mov x21, #1
    lsl x21, x21, x9                // self
    ldr x22, [x19, #WL_PREREQ]
    orr x22, x22, x21               // allowed
    mov x23, #0                     // iReduce
    ldr x24, [x19, #WL_NOUT]
    mov x25, #0
1:  LDQ x9, SQT_PL_TERMS
    cbz x9, 8f
    ldr x10, [x9, #L_N]
    cmp x25, x10
    b.hs 8f
    ldr x10, [x9, #L_DATA]
    ldr x26, [x10, x25, lsl #3]
    add x25, x25, #1
    ldr x9, [x26, #TM_MASK]
    bics xzr, x9, x22
    b.ne 1b
    tst x9, x21
    b.eq 1b
    ldr x10, [x19, #WL_USED]        // used by the loop itself
    cbz x10, 3f
    ldr x11, [x10, #L_N]
    ldr x12, [x10, #L_DATA]
2:  cbz x11, 3f
    sub x11, x11, #1
    ldr x13, [x12, x11, lsl #3]
    cmp x13, x26
    b.eq 1b
    b 2b
3:  sub x24, x24, #1
    ldr x9, [x26, #TM_EQK]
    cmp x9, x23
    csel x23, x9, x23, gt
    b 1b
8:  sub x9, x20, x23
    cmp x24, x9
    csel x24, x9, x24, gt
    str x24, [x19, #WL_NOUT]
    LEAVE

// bool helps_order(ix, src) — an ORDER BY term on one of its key columns
// (or the rowid)
helps_order:
    ENTER
    mov x19, x0
    mov x20, x1
    LDQ x21, SQT_PL_OB
    mov x22, #0
1:  LDQ x9, SQT_PL_NOB
    cmp x22, x9
    b.hs 8f
    mov x9, #OB_SIZE
    madd x23, x22, x9, x21
    add x22, x22, #1
    ldr x0, [x23, #OB_EXPR]
    mov x1, x20
    bl is_src_col
    cbz x0, 1b
    ldr x0, [x23, #OB_EXPR]
    mov x1, x20
    bl node_col
    tbnz x0, #63, 7f
    ldr x9, [x19, #IX_NKEY]
    ldr x10, [x19, #IX_COLS]
2:  cbz x9, 1b
    ldr x11, [x10], #8
    cmp x11, x0
    b.eq 7f
    sub x9, x9, #1
    b 2b
7:  mov x0, #1
    LEAVE
8:  mov x0, #0
    LEAVE

// int lookup_red(ix, src) — the leading WHERE terms the index alone can
// evaluate: fewer table lookups
lookup_red:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, #0
    mov x22, #0
1:  LDQ x9, SQT_PL_TERMS
    cbz x9, 8f
    ldr x10, [x9, #L_N]
    cmp x22, x10
    b.hs 8f
    ldr x10, [x9, #L_DATA]
    ldr x23, [x10, x22, lsl #3]
    add x22, x22, #1
    ldr x9, [x20, #SR_TAB]
    ldr x0, [x9, #TB_NCOL]
    add x0, x0, #1
    bl _sql_alloc
    mov x24, x0
    ldr x0, [x23, #TM_EXPR]
    mov x1, x20
    mov x2, x24
    bl used_expr
    mov x0, x19
    ldr x1, [x20, #SR_TAB]
    mov x2, x24
    bl ix_covers
    cbz x0, 8f
    add x21, x21, #1
    ldr x9, [x23, #TM_EQK]
    cbz x9, 1b
    add x21, x21, #19
    b 1b
8:  mov x0, x21
    LEAVE

// LogEst est_rows(sel) — a subquery's rows (nSelectRow, roughly)
est_rows:
    ENTER
    mov x19, x0
    bl core_rows
    mov x20, x0
1:  ldr x19, [x19, #SL_PRIOR]
    cbz x19, 9f
    mov x0, x19
    bl core_rows
    mov x1, x0
    mov x0, x20
    bl lea
    mov x20, x0
    b 1b
9:  mov x0, x20
    LEAVE

// LogEst core_rows(sel)
core_rows:
    ENTER
    mov x19, x0
    ldr x9, [x19, #SL_FLAGS]
    tst x9, #SLF_VALUES
    b.eq 1f
    ldr x9, [x19, #SL_VALUES]
    mov x0, #1
    cbz x9, 11f
    ldr x0, [x9, #L_N]
11: bl log_est
    b 9f
1:  mov x20, #0
    ldr x10, [x19, #SL_FROM]
    cbz x10, 5f
    ldr x11, [x10, #L_N]
    cbz x11, 5f
    tst x9, #SLF_AGG
    b.eq 2f
    ldr x11, [x19, #SL_GROUP]
    cbz x11, 5f
2:  mov x20, #200
    ldr x0, [x19, #SL_WHERE]
    mov x1, #0
    bl conjuncts
    cbz x0, 5f
    ldr x9, [x0, #L_N]
    sub x20, x20, x9
5:  ldr x9, [x19, #SL_LIMIT]        // LIMIT n
    cbz x9, 8f
    ldr x10, [x9, #E_OP]
    cmp x10, #OP_LIT
    b.ne 8f
    ldr x10, [x9, #E_V]
    cmp x10, #V_INT
    b.ne 8f
    ldr x0, [x9, #(E_V + 8)]
    tbnz x0, #63, 8f
    bl log_est
    cmp x0, x20
    csel x20, x0, x20, lt
8:  mov x0, x20
9:  LEAVE

// void apply(path) — the chosen order and access paths into the core
apply:
    ENTER
    mov x19, x0
    LDQ x20, SQT_PL_N
    LDQ x9, SQT_PL_SEL
    ldr x9, [x9, #SL_FROM]
    ldr x21, [x9, #L_DATA]
    ldr x22, [x19, #PA_REV]
    LDQ x9, SQT_PL_WCTRL
    tst x9, #W_DISTINCTBY
    b.eq 1f
    mov x22, #0
    b 3f
1:  LDQ x9, SQT_PL_NOB                  // nothing satisfied: maybe the inner
    cbz x9, 3f                      // loop alone (bOrderedInnerLoop)
    ldr x10, [x19, #PA_ORD]
    cmp x10, #0
    b.gt 2f
    sub x11, x20, #1
    add x12, x19, #PA_LOOPS
    ldr x2, [x12, x11, lsl #3]
    ldr x9, [x2, #WL_F]
    tst x9, #WF_ONEROW
    b.ne 3f
    sub sp, sp, #16
    str xzr, [sp]
    add x0, x19, #PA_LOOPS
    mov x1, x11
    mov x3, #W_OBLIMIT
    mov x4, sp
    bl path_order
    ldr x9, [sp]
    add sp, sp, #16
    LDQ x10, SQT_PL_NOB
    cmp x0, x10
    b.ne 3f
    mov x22, x9
    b 3f
2:  LDQ x11, SQT_PL_OBGRP               // GROUP BY = ORDER BY, all satisfied:
    cbz x11, 3f                     // its ASC / DESC (WHERE_SORTBYGROUP)
    cmp x10, x9
    b.ne 3f
    sub x11, x20, #1
    add x12, x19, #PA_LOOPS
    ldr x2, [x12, x11, lsl #3]
    sub sp, sp, #16
    str xzr, [sp]
    add x0, x19, #PA_LOOPS
    mov x1, x11
    mov x3, #0
    mov x4, sp
    bl path_order
    ldr x9, [sp]
    add sp, sp, #16
    LDQ x10, SQT_PL_NOB
    cmp x0, x10
    b.ne 3f
    mov x22, x9
3:  mov x23, #0
4:  cmp x23, x20
    b.hs 99f
    add x9, x19, #PA_LOOPS
    ldr x24, [x9, x23, lsl #3]      // WL*
    ldr x25, [x24, #WL_SRC]
    str x25, [x21, x23, lsl #3]
    ldr x9, [x24, #WL_PLAN]
    str x9, [x25, #SR_PLAN]
    ldr x9, [x24, #WL_IDX]
    str x9, [x25, #SR_IDX]
    ldr x9, [x24, #WL_EQ]
    str x9, [x25, #SR_PEQ]
    ldr x9, [x24, #WL_LO]
    str x9, [x25, #SR_PLO]
    ldr x9, [x24, #WL_HI]
    str x9, [x25, #SR_PHI]
    ldr x9, [x24, #WL_PFL]
    str x9, [x25, #SR_PFLAGS]
    str xzr, [x25, #SR_KEY]
    lsr x9, x22, x23
    and x9, x9, #1
    ldr x10, [x25, #SR_KIND]
    cmp x10, #SK_TABLE
    csel x9, x9, xzr, eq
    str x9, [x25, #SR_REV]
    add x23, x23, #1
    b 4b
99: LEAVE

// --------------------------------------------------------------------------
//  covering index scans (SQLite: full scan via an index that holds every
//  column the query uses, when its rows are estimated narrower)
// --------------------------------------------------------------------------

// int log_est(x) — leaf; SQLite's sqlite3LogEst
log_est:
    cmp x0, #8
    b.hs 3f
    cmp x0, #2
    b.hs 1f
    mov x0, #0
    ret
1:  mov x9, #40
2:  cmp x0, #8
    b.hs 6f
    sub x9, x9, #10
    lsl x0, x0, #1
    b 2b
3:  mov x9, #40
4:  cmp x0, #255
    b.ls 5f
    add x9, x9, #40
    lsr x0, x0, #4
    b 4b
5:  cmp x0, #15
    b.ls 6f
    add x9, x9, #10
    lsr x0, x0, #1
    b 5b
6:  and x0, x0, #7
    LA x10, l_logtab
    ldrb w0, [x10, x0]
    add x0, x0, x9
    sub x0, x0, #10
    ret

SECTION_CONST
l_logtab: .byte 0, 2, 3, 5, 6, 7, 8, 9
SECTION_TEXT

// int col_szest(co) — SQLite's estimated column width (an integer is 1)
col_szest:
    ENTER
    mov x19, x0
    mov x20, #0                     // v
    ldr x9, [x19, #CO_AFF]
    cmp x9, #AFF_NUMERIC
    b.hs 8f
    mov x20, #16
    ldp x21, x22, [x19, #CO_TYPE]   // "char": the size in parentheses
    cmp x22, #4
    b.lo 8f
    mov x23, #0
1:  add x9, x23, #4
    cmp x9, x22
    b.hi 8f
    ldrb w10, [x21, x23]
    orr w10, w10, #0x20
    cmp w10, #'c'
    b.ne 2f
    add x11, x21, x23
    ldrb w12, [x11, #1]
    orr w12, w12, #0x20
    cmp w12, #'h'
    b.ne 2f
    ldrb w12, [x11, #2]
    orr w12, w12, #0x20
    cmp w12, #'a'
    b.ne 2f
    ldrb w12, [x11, #3]
    orr w12, w12, #0x20
    cmp w12, #'r'
    b.ne 2f
    mov x20, #0                     // found: the first number after it
    add x23, x23, #4
3:  cmp x23, x22
    b.hs 8f
    ldrb w10, [x21, x23]
    sub w10, w10, #'0'
    cmp w10, #9
    b.ls 4f
    add x23, x23, #1
    b 3b
4:  cmp x23, x22
    b.hs 8f
    ldrb w10, [x21, x23]
    sub w10, w10, #'0'
    cmp w10, #9
    b.hi 8f
    mov x11, #10
    madd x20, x20, x11, x10
    add x23, x23, #1
    b 4b
2:  add x23, x23, #1
    b 1b
8:  lsr x0, x20, #2
    add x0, x0, #1
    cmp x0, #255
    mov x9, #255
    csel x0, x9, x0, hi
    LEAVE

// int tab_width(tb) — szTabRow
tab_width:
    ENTER
    mov x19, x0
    mov x20, #0
    mov x21, #0
1:  ldr x9, [x19, #TB_NCOL]
    cmp x21, x9
    b.hs 2f
    ldr x9, [x19, #TB_COLS]
    mov x10, #CO_SIZE
    madd x0, x21, x10, x9
    bl col_szest
    add x20, x20, x0
    add x21, x21, #1
    b 1b
2:  ldr x9, [x19, #TB_IPK]
    tbz x9, #63, 3f
    add x20, x20, #1
3:  lsl x0, x20, #2
    bl log_est
    LEAVE

// int idx_width(ix, tb) — szIdxRow (key columns + rowid)
idx_width:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, #0                     // width
    mov x22, #0
1:  ldr x9, [x19, #IX_NKEY]
    cmp x22, x9
    b.hs 3f
    ldr x10, [x19, #IX_COLS]
    ldr x10, [x10, x22, lsl #3]
    mov x0, #1
    tbnz x10, #63, 2f
    ldr x9, [x20, #TB_COLS]
    mov x11, #CO_SIZE
    madd x0, x10, x11, x9
    bl col_szest
2:  add x21, x21, x0
    add x22, x22, #1
    b 1b
3:  add x21, x21, #1                // the rowid
    lsl x0, x21, #2
    bl log_est
    LEAVE


// bool ix_covers(ix, tb, used)
ix_covers:
    mov x9, #0
1:  ldr x10, [x1, #TB_NCOL]
    cmp x9, x10
    b.hs 7f
    ldrb w11, [x2, x9]
    cbz w11, 5f
    ldr x12, [x1, #TB_IPK]
    cmp x12, x9
    b.eq 5f
    ldr x13, [x0, #IX_NKEY]
    ldr x14, [x0, #IX_COLS]
2:  cbz x13, 8f
    ldr x15, [x14], #8
    cmp x15, x9
    b.eq 5f
    sub x13, x13, #1
    b 2b
5:  add x9, x9, #1
    b 1b
7:  mov x0, #1
    ret
8:  mov x0, #0
    ret

// void used_sel(sel, src, used) — mark the columns of src that sel (and
// everything nested in it) refers to
used_sel:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
1:  cbz x19, 99f
    ldr x0, [x19, #SL_COLS]
    bl used_list_rc
    ldr x0, [x19, #SL_WHERE]
    bl used_expr_r
    ldr x0, [x19, #SL_GROUP]
    bl used_list_r
    ldr x0, [x19, #SL_HAVING]
    bl used_expr_r
    ldr x0, [x19, #SL_ORDER]
    bl used_list_ot
    ldr x22, [x19, #SL_FROM]
    cbz x22, 3f
    mov x23, #0
2:  ldr x9, [x22, #L_N]
    cmp x23, x9
    b.hs 3f
    ldr x10, [x22, #L_DATA]
    ldr x24, [x10, x23, lsl #3]
    ldr x0, [x24, #SR_ON]
    bl used_expr_r
    ldr x0, [x24, #SR_ARGS]
    bl used_list_r
    add x23, x23, #1
    b 2b
3:  ldr x22, [x19, #SL_WINS]        // window definitions
    cbz x22, 5f
    mov x23, #0
4:  ldr x9, [x22, #L_N]
    cmp x23, x9
    b.hs 5f
    ldr x10, [x22, #L_DATA]
    ldr x24, [x10, x23, lsl #3]
    ldr x24, [x24, #WN_DEF]
    ldr x0, [x24, #WD_PART]
    bl used_list_r
    ldr x0, [x24, #WD_ORDER]
    bl used_list_ot
    add x23, x23, #1
    b 4b
5:  ldr x22, [x19, #SL_VALUES]
    cbz x22, 7f
    mov x23, #0
6:  ldr x9, [x22, #L_N]
    cmp x23, x9
    b.hs 7f
    ldr x10, [x22, #L_DATA]
    ldr x0, [x10, x23, lsl #3]
    bl used_list_r
    add x23, x23, #1
    b 6b
7:  ldr x19, [x19, #SL_PRIOR]
    b 1b
99: LEAVE

// helpers bound to x20 = src, x21 = used (callers' registers)
used_expr_r:
    mov x1, x20
    mov x2, x21
    b used_expr
used_list_r:
    cbz x0, 9f
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x22, [sp, #16]
    mov x19, x0
    mov x22, #0
1:  ldr x9, [x19, #L_N]
    cmp x22, x9
    b.hs 8f
    ldr x10, [x19, #L_DATA]
    ldr x0, [x10, x22, lsl #3]
    bl used_expr_r
    add x22, x22, #1
    b 1b
8:  ldp x19, x22, [sp, #16]
    ldp x29, x30, [sp], #32
9:  ret
used_list_rc:
    cbz x0, 9f
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x22, [sp, #16]
    mov x19, x0
    mov x22, #0
1:  ldr x9, [x19, #L_N]
    cmp x22, x9
    b.hs 8f
    ldr x10, [x19, #L_DATA]
    ldr x10, [x10, x22, lsl #3]
    ldr x0, [x10, #RC_EXPR]
    bl used_expr_r
    add x22, x22, #1
    b 1b
8:  ldp x19, x22, [sp, #16]
    ldp x29, x30, [sp], #32
9:  ret
used_list_ot:
    cbz x0, 9f
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x22, [sp, #16]
    mov x19, x0
    mov x22, #0
1:  ldr x9, [x19, #L_N]
    cmp x22, x9
    b.hs 8f
    ldr x10, [x19, #L_DATA]
    ldr x10, [x10, x22, lsl #3]
    ldr x11, [x10, #OT_COL]
    tbz x11, #63, 2f
    ldr x0, [x10, #OT_EXPR]
    bl used_expr_r
2:  add x22, x22, #1
    b 1b
8:  ldp x19, x22, [sp, #16]
    ldp x29, x30, [sp], #32
9:  ret

// void used_expr(expr, src, used)
used_expr:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    cbz x19, 99f
    ldr x9, [x19, #E_OP]
    cmp x9, #OP_COL
    b.ne 2f
    ldr x10, [x19, #E_V]
    cmp x10, x20
    b.ne 99f
    ldr x11, [x19, #(E_V + 8)]
    tbz x11, #63, 1f
    ldr x11, [x20, #SR_NCOL]
1:  mov w12, #1
    strb w12, [x21, x11]
    b 99f
2:  cmp x9, #OP_LIT
    b.eq 99f
    cmp x9, #OP_SUBQ
    b.eq 3f
    cmp x9, #OP_EXISTS
    b.eq 3f
    cmp x9, #OP_INSEL
    b.ne 4f
3:  ldr x0, [x19, #E_AUX]
    mov x1, x20
    mov x2, x21
    bl used_sel
    ldr x9, [x19, #E_OP]
    cmp x9, #OP_INSEL
    b.ne 99f
4:  ldr x0, [x19, #E_L]
    bl used_expr_r
    ldr x9, [x19, #E_OP]
    cmp x9, #OP_FUNC
    b.eq 5f
    cmp x9, #OP_AGG
    b.eq 5f
    cmp x9, #OP_WIN
    b.eq 5f
    ldr x0, [x19, #E_R]
    bl used_expr_r
    b 6f
5:  ldr x0, [x19, #E_TBL]           // ORDER BY inside the call
    bl used_list_ot
6:  ldr x0, [x19, #E_X]
    bl used_expr_r
    ldr x0, [x19, #E_LIST]
    bl used_list_r
99: LEAVE
