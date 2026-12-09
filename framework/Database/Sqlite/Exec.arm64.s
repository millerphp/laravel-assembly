// ============================================================================
//  SQL execution (AArch64) — runs a resolved SELECT into a ROWSET: the
//  nested-loop join over the FROM items (b-tree cursors, index seeks,
//  materialized subqueries / views / CTEs, table-valued functions, the lazy
//  recursive-CTE queue), LEFT / RIGHT / FULL null extension, WHERE,
//  aggregates (streaming, or GROUP BY over sorted stage rows), HAVING,
//  window functions (Window.<arch>.s), DISTINCT, ORDER BY (a stable sort),
//  LIMIT / OFFSET, compound operators.
//  Contract: framework/View/ENGINE.md, "SQL engine"; layouts: sql.inc.
//
//    ROWSET*  _sql_run(sel)                  the whole statement's rows
//    ROWSET*  _sql_exec_subq(sel, mode)      mode 1: the first row is enough
//    void     _sql_project(sel)              one result row (Window)
//    void     _sql_snap_restore(sel, snap)   SR_ROW of every source → snapshot
//    slots*   _sql_snap_take(sel)
//    void     _sql_msort(ptrs, n, ks)        stable sort of row pointers
//    -1/0/1   _sql_row_cmp(a, b, ks)
//    void     _sql_agg_step(ag) / _sql_agg_final(ag)
//    void     _sql_guard()                   the runaway-query guard
//    void     _sql_mark_st(sel, SLF_ST_*)    let the subquery's results keep subtypes
// ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"
.include "sqlthread.inc"

.equ RUN_NOORDER, 1                 // run_core: ORDER BY / LIMIT not this core's
.equ GUARD_STEPS, 100000000

SECTION_CSTRING
l_mismatch:  .asciz "datatype mismatch"
l_interrupt: .asciz "interrupted"
l_nomem:     .asciz "out of memory"

SECTION_TEXT

// void _sql_guard()
FN _sql_guard
    LDQ x9, SQT_CTX
    ldr x10, [x9, #CTX_STEPS]
    add x10, x10, #1
    str x10, [x9, #CTX_STEPS]
    movz x11, #(GUARD_STEPS & 0xffff)
    movk x11, #(GUARD_STEPS >> 16), lsl #16
    cmp x10, x11
    b.hi 1f
    ret
1:  mov x0, #SQ_INTERRUPT
    LA x1, l_interrupt
    b _sql_throw_code

// void bt_check(err) — a storage error becomes the statement's error
bt_check:
    cbnz x0, 1f
    ret
1:  stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    bl _sq_errstr
    mov x1, x0
    mov x0, x19
    bl _sql_throw_code

// --------------------------------------------------------------------------
//  entry points
// --------------------------------------------------------------------------

// ROWSET* _sql_run(sel)
FN _sql_run
    mov x1, #-1
    mov x2, #0
    b run_sel

// ROWSET* _sql_exec_subq(sel, mode)
FN _sql_exec_subq
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x9, [x19, #SL_FLAGS]
    tst x9, #SLF_CORREL
    b.ne 1f
    ldr x0, [x19, #SL_RESULT]
    cbz x0, 1f
    ldr x9, [x19, #SL_GEN]
    LDQ x10, SQT_GEN
    cmp x9, x10
    b.eq 9f
1:  mov x0, x19
    mov x1, x20
    mov x2, #0
    bl run_sel
    ldr x9, [x19, #SL_FLAGS]
    tst x9, #SLF_CORREL
    b.ne 9f
    str x0, [x19, #SL_RESULT]
    LDQ x10, SQT_GEN
    str x10, [x19, #SL_GEN]
9:  LEAVE

// void _sql_mark_st(sel, flag) — leaf. Which subquery results keep a JSON
// subtype (SQLite: the ones that are not stored in between): flag
// SLF_ST_ALL (scalar subquery) on every core, unless ORDER BY or a compound
// operator other than UNION ALL; SLF_ST_COL (FROM subquery / view / CTE:
// SQLite flattens it, so bare columns pass through) also not with DISTINCT,
// aggregates or windows.
FN _sql_mark_st
    ldr x9, [x0, #SL_ORDER]
    cbnz x9, 9f
    mov x10, x0
1:  ldr x11, [x10, #SL_FLAGS]
    tst x11, x1
    b.ne 9f                         // decided before
    cmp x1, #SLF_ST_COL
    b.ne 2f
    tst x11, #(SLF_DISTINCT | SLF_AGG | SLF_WINDOW)
    b.ne 9f
2:  ldr x12, [x10, #SL_PRIOR]
    cbz x12, 3f
    ldr x13, [x10, #SL_OP]
    cmp x13, #CO_UNIONALL
    b.ne 9f
    mov x10, x12
    b 1b
3:  mov x10, x0
4:  ldr x11, [x10, #SL_FLAGS]
    orr x11, x11, x1
    str x11, [x10, #SL_FLAGS]
    ldr x10, [x10, #SL_PRIOR]
    cbnz x10, 4b
9:  ret

// ROWSET* run_cached(sel) — whole result, cached unless correlated
run_cached:
    mov x1, #-1
    b _sql_exec_subq

// ROWSET* run_sel(sel, cap, flags)
run_sel:
    ldr x9, [x0, #SL_PRIOR]
    cbz x9, run_core
    b run_compound

// --------------------------------------------------------------------------
//  LIMIT / OFFSET
// --------------------------------------------------------------------------

// int limit_value(expr) — the value as an integer: NUMERIC affinity, must
// end up an INTEGER ("datatype mismatch")
limit_value:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _sql_eval
    mov x3, #AFF_NUMERIC
    bl _sql_affinity
    cmp x0, #V_FLOAT                // an integral REAL is fine
    b.ne 2f
    fmov d0, x1
    fcvtzs x9, d0
    scvtf d1, x9
    fcmp d0, d1
    b.ne 1f
    mov x1, x9
    mov x0, #V_INT
2:  cmp x0, #V_INT
    b.ne 1f
    mov x0, x1
    ldp x29, x30, [sp], #16
    ret
1:  mov x0, #20
    LA x1, l_mismatch
    bl _sql_throw_code

// void eval_limits(sel, cap) — SL_LIMV (-1 = none) / SL_OFFV; cap ≥ 0 caps
// the rows wanted after the offset
eval_limits:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, #-1
    mov x22, #0
    ldr x0, [x19, #SL_LIMIT]
    cbz x0, 1f
    bl limit_value
    mov x21, x0
    tbz x21, #63, 1f
    mov x21, #-1
1:  ldr x0, [x19, #SL_OFFSET]
    cbz x0, 2f
    bl limit_value
    mov x22, x0
    tbz x22, #63, 2f
    mov x22, #0
2:  tbnz x20, #63, 3f               // the caller's cap
    tbnz x21, #63, 21f
    cmp x21, x20
    b.ls 3f
21: mov x21, x20
3:  str x21, [x19, #SL_LIMV]
    str x22, [x19, #SL_OFFV]
    LEAVE

// void slice_rows(rs, off, lim)
slice_rows:
    ldr x9, [x0, #RS_N]
    cmp x1, x9
    csel x1, x9, x1, hi
    sub x10, x9, x1                 // rows after the offset
    tbnz x2, #63, 1f
    cmp x2, x10
    csel x10, x2, x10, lo
1:  ldr x11, [x0, #RS_ROWS]
    str x10, [x0, #RS_N]
    cbz x1, 3f
    mov x12, #0
2:  cmp x12, x10
    b.hs 3f
    add x13, x12, x1
    ldr x14, [x11, x13, lsl #3]
    str x14, [x11, x12, lsl #3]
    add x12, x12, #1
    b 2b
3:  ret

// --------------------------------------------------------------------------
//  sorting
// --------------------------------------------------------------------------

// -1/0/1 _sql_row_cmp(a, b, ks)
FN _sql_row_cmp
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    ldr x22, [x21, #KS_N]
    add x23, x21, #KS_E
1:  cbz x22, 8f
    ldr x9, [x23, #KSE_COL]
    mov x10, #SLOT_SIZE
    mul x9, x9, x10
    add x0, x19, x9
    add x1, x20, x9
    ldr x24, [x23, #KSE_FLAGS]
    ldr x10, [x0]
    ldr x11, [x1]
    cmp x10, #V_NULL
    cset x12, eq
    cmn x10, #1
    csinc x12, x12, xzr, ne         // V_UNDEF counts as NULL
    cmp x11, #V_NULL
    cset x13, eq
    cmn x11, #1
    csinc x13, x13, xzr, ne
    orr x14, x12, x13
    cbz x14, 4f
    and x14, x12, x13
    cbnz x14, 7f                    // both NULL
    // NULLs first ascending, last descending, unless told otherwise
    tst x24, #OTF_DESC
    cset x15, eq                    // nulls first?
    tst x24, #OTF_NULLSFIRST
    b.eq 2f
    mov x15, #1
2:  tst x24, #OTF_NULLSLAST
    b.eq 3f
    mov x15, #0
3:  mov x0, #1                      // a NULL: first when nulls first
    cmp x15, #0
    cneg x0, x0, ne
    cbnz x12, 9f
    neg x0, x0                      // b NULL: the other way round
    b 9f
4:  ldr x2, [x23, #KSE_COLL]
    bl _sql_cmp                     // (subtypes ignored)
    cbz x0, 7f
    tst x24, #OTF_DESC
    b.eq 9f
    neg x0, x0
    b 9f
7:  add x23, x23, #KSE_SIZE
    sub x22, x22, #1
    b 1b
8:  mov x0, #0
9:  LEAVE

// void _sql_msort(ptrs, n, ks) — stable merge sort (bottom-up)
FN _sql_msort
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    cmp x20, #2
    b.lo 99f
    lsl x0, x20, #3
    bl _sql_alloc
    mov x22, x0                     // tmp
    mov x23, #1                     // width
1:  cmp x23, x20
    b.hs 90f
    mov x24, #0                     // lo
2:  cmp x24, x20
    b.hs 8f
    add x25, x24, x23               // mid
    cmp x25, x20
    csel x25, x20, x25, hi
    add x26, x25, x23               // hi
    cmp x26, x20
    csel x26, x20, x26, hi
    // merge [lo,mid) [mid,hi) into tmp[lo..hi)
    mov x27, x24                    // i
    mov x28, x25                    // j
    mov x9, x24                     // k
    str x9, [sp, #-16]!
3:  ldr x9, [sp]
    cmp x27, x25
    b.hs 5f
    cmp x28, x26
    b.hs 4f
    ldr x0, [x19, x28, lsl #3]
    ldr x1, [x19, x27, lsl #3]
    mov x2, x21
    bl _sql_row_cmp
    ldr x9, [sp]
    tbz x0, #63, 4f                 // b < a: take b
    ldr x10, [x19, x28, lsl #3]
    str x10, [x22, x9, lsl #3]
    add x28, x28, #1
    add x9, x9, #1
    str x9, [sp]
    b 3b
4:  ldr x10, [x19, x27, lsl #3]
    str x10, [x22, x9, lsl #3]
    add x27, x27, #1
    add x9, x9, #1
    str x9, [sp]
    b 3b
5:  cmp x28, x26
    b.hs 6f
    ldr x10, [x19, x28, lsl #3]
    str x10, [x22, x9, lsl #3]
    add x28, x28, #1
    add x9, x9, #1
    str x9, [sp]
    b 5b
6:  add sp, sp, #16
    mov x24, x26
    b 2b
8:  mov x9, #0                      // copy back
81: cmp x9, x20
    b.hs 82f
    ldr x10, [x22, x9, lsl #3]
    str x10, [x19, x9, lsl #3]
    add x9, x9, #1
    b 81b
82: lsl x23, x23, #1
    b 1b
90:
99: LEAVE

// KS* ks_all(ncol, colls*) — every column ascending with its collation
ks_all:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x9, #KSE_SIZE
    mul x0, x19, x9
    add x0, x0, #KS_E
    bl _sql_alloc
    str x19, [x0, #KS_N]
    mov x9, #0
    add x10, x0, #KS_E
1:  cmp x9, x19
    b.hs 9f
    str x9, [x10, #KSE_COL]
    mov x11, #0
    cbz x20, 2f
    ldr x11, [x20, x9, lsl #3]
2:  str x11, [x10, #KSE_COLL]
    add x10, x10, #KSE_SIZE
    add x9, x9, #1
    b 1b
9:  LEAVE

// fn norm_coll(fn) — BINARY is 0
norm_coll:
    LA x9, _coll_binary
    cmp x0, x9
    csel x0, xzr, x0, eq
    ret

// KS* order_ks(sel, ncol) — ORDER BY over output rows: OT_COL or the hidden
// key columns after ncol
order_ks:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x19, #SL_ORDER]
    ldr x22, [x21, #L_N]
    mov x9, #KSE_SIZE
    mul x0, x22, x9
    add x0, x0, #KS_E
    bl _sql_alloc
    mov x23, x0
    str x22, [x23, #KS_N]
    add x24, x23, #KS_E
    mov x25, #0                     // term
    mov x26, x20                    // next hidden column
1:  cmp x25, x22
    b.hs 9f
    ldr x10, [x21, #L_DATA]
    ldr x27, [x10, x25, lsl #3]     // OT*
    ldr x9, [x27, #OT_FLAGS]
    str x9, [x24, #KSE_FLAGS]
    ldr x28, [x27, #OT_COL]
    tbz x28, #63, 2f
    str x26, [x24, #KSE_COL]
    add x26, x26, #1
    ldr x0, [x27, #OT_EXPR]
    bl _sql_expr_coll
    bl norm_coll
    str x0, [x24, #KSE_COLL]
    b 5f
2:  str x28, [x24, #KSE_COL]
    ldr x0, [x27, #OT_EXPR]         // an explicit COLLATE on the term wins
    ldr x9, [x0, #E_OP]
    cmp x9, #OP_COLLATE
    b.ne 3f
    bl _sql_expr_coll
    bl norm_coll
    str x0, [x24, #KSE_COLL]
    b 5f
3:  ldr x9, [x19, #SL_RCOLL]
    mov x0, #0
    cbz x9, 4f
    ldr x0, [x9, x28, lsl #3]
4:  bl norm_coll
    str x0, [x24, #KSE_COLL]
5:  add x24, x24, #KSE_SIZE
    add x25, x25, #1
    b 1b
9:  mov x0, x23
    LEAVE

// int count_hidden(sel) — ORDER BY terms that need their own key column
count_hidden:
    ldr x9, [x0, #SL_ORDER]
    mov x0, #0
    cbz x9, 9f
    ldr x10, [x9, #L_N]
    ldr x11, [x9, #L_DATA]
1:  cbz x10, 9f
    ldr x12, [x11], #8
    ldr x13, [x12, #OT_COL]
    tbz x13, #63, 2f
    add x0, x0, #1
2:  sub x10, x10, #1
    b 1b
9:  ret

// void dedupe(rs, ncol, colls*) — keep the first of equal rows, in order
dedupe:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    ldr x22, [x19, #RS_N]
    cmp x22, #2
    b.lo 99f
    mov x0, x20
    mov x1, x21
    bl ks_all
    mov x23, x0
    lsl x0, x22, #3                 // copy of the row pointers, sorted
    bl _sql_alloc
    mov x24, x0
    ldr x1, [x19, #RS_ROWS]
    lsl x2, x22, #3
    bl _mem_copy
    mov x0, x24
    mov x1, x22
    mov x2, x23
    bl _sql_msort
    // mark duplicates: rows equal to their predecessor in sorted order.
    // Rows are marked through a parallel set: we flag by nulling the
    // pointer slot in a map keyed by position → use a second pass over
    // the original order with a membership test via the sorted array.
    // Simpler: sorted order keeps equal rows in original order (stable),
    // so each run's first element is the one to keep.
    mov x0, x22
    bl _sql_alloc                   // keep flags per sorted position
    mov x25, x0
    mov w9, #1
    strb w9, [x25]
    mov x26, #1
1:  cmp x26, x22
    b.hs 2f
    ldr x0, [x24, x26, lsl #3]
    sub x9, x26, #1
    ldr x1, [x24, x9, lsl #3]
    mov x2, x23
    bl _sql_row_cmp
    cmp x0, #0
    cset w9, ne
    strb w9, [x25, x26]
    add x26, x26, #1
    b 1b
2:  // the kept rows, in their original order: tag them by negating... we
    // collect kept pointers, then filter the original list by membership
    // using a mark word written into a side table of (ptr) sorted pairs.
    // Rows are distinct objects, so a marker table keyed by pointer works:
    // sort kept pointers numerically and binary-search.
    mov x26, #0                     // kept count
    mov x27, #0
3:  cmp x27, x22
    b.hs 4f
    ldrb w9, [x25, x27]
    cbz w9, 31f
    ldr x10, [x24, x27, lsl #3]
    str x10, [x24, x26, lsl #3]
    add x26, x26, #1
31: add x27, x27, #1
    b 3b
4:  mov x0, x24                     // numeric sort of the kept pointers
    mov x1, x26
    bl ptr_sort
    ldr x27, [x19, #RS_ROWS]
    mov x28, #0                     // out
    mov x21, #0                     // in
5:  cmp x21, x22
    b.hs 6f
    ldr x0, [x27, x21, lsl #3]
    mov x9, x0
    mov x1, x24
    mov x2, x26
    bl ptr_find
    cbz x0, 51f
    ldr x9, [x27, x21, lsl #3]
    str x9, [x27, x28, lsl #3]
    add x28, x28, #1
51: add x21, x21, #1
    b 5b
6:  str x28, [x19, #RS_N]
99: LEAVE

// void ptr_sort(ptrs, n) — ascending by address (heap sort, in place)
ptr_sort:
    // simple shell sort: fine for result-set sizes
    mov x9, x1
1:  lsr x9, x9, #1                  // gap
    cbz x9, 9f
    mov x10, x9                     // i
2:  cmp x10, x1
    b.hs 1b
    ldr x11, [x0, x10, lsl #3]      // tmp
    mov x12, x10                    // j
3:  cmp x12, x9
    b.lo 4f
    sub x13, x12, x9
    ldr x14, [x0, x13, lsl #3]
    cmp x14, x11
    b.ls 4f
    str x14, [x0, x12, lsl #3]
    mov x12, x13
    b 3b
4:  str x11, [x0, x12, lsl #3]
    add x10, x10, #1
    b 2b
9:  ret

// bool ptr_find(p, sorted, n) — leaf, binary search
ptr_find:
    mov x9, #0
    mov x10, x2
1:  cmp x9, x10
    b.hs 8f
    add x11, x9, x10
    lsr x11, x11, #1
    ldr x12, [x1, x11, lsl #3]
    cmp x12, x0
    b.eq 7f
    b.hi 2f
    add x9, x11, #1
    b 1b
2:  mov x10, x11
    b 1b
7:  mov x0, #1
    ret
8:  mov x0, #0
    ret

// --------------------------------------------------------------------------
//  compound SELECTs
// --------------------------------------------------------------------------

// bool rs_contains(rs, row, ks) — via a sorted copy is overkill; linear
rs_contains:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, #0
1:  ldr x9, [x19, #RS_N]
    cmp x22, x9
    b.hs 8f
    ldr x10, [x19, #RS_ROWS]
    ldr x0, [x10, x22, lsl #3]
    mov x1, x20
    mov x2, x21
    bl _sql_row_cmp
    cbz x0, 9f
    add x22, x22, #1
    b 1b
8:  mov x0, #0
    LEAVE
9:  mov x0, #1
    LEAVE

// ROWSET* combine(sel, top) — the rows of a compound chain up to sel
combine:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x9, [x19, #SL_PRIOR]
    cbnz x9, 1f
    mov x0, x19
    mov x1, #-1
    mov x2, #RUN_NOORDER
    bl run_core
    LEAVE
1:  mov x0, x9
    mov x1, x20
    bl combine
    mov x21, x0                     // left
    mov x0, x19
    mov x1, #-1
    mov x2, #RUN_NOORDER
    bl run_core
    mov x22, x0                     // right
    ldr x0, [x20, #SL_NCOL]
    ldr x1, [x20, #SL_RCOLL]
    bl ks_all
    mov x23, x0
    ldr x24, [x19, #SL_OP]
    cmp x24, #CO_UNIONALL
    b.eq 10f
    cmp x24, #CO_UNION
    b.eq 20f
    // INTERSECT / EXCEPT: distinct left rows, sorted, kept when (not) in right
    mov x0, x21
    mov x1, x23
    ldr x2, [x20, #SL_ORDER]        // keep: the last equal row (SQLite's
    cmp x2, #0                      // temporary index); with ORDER BY its
    cset x2, eq                     // merge keeps the first
    bl sort_distinct
    ldr x25, [x21, #RS_ROWS]
    mov x26, #0                     // out
    mov x27, #0
2:  ldr x9, [x21, #RS_N]
    cmp x27, x9
    b.hs 3f
    mov x0, x22
    ldr x1, [x25, x27, lsl #3]
    mov x2, x23
    bl rs_contains
    cmp x24, #CO_EXCEPT
    b.ne 21f
    eor x0, x0, #1
21: cbz x0, 22f
    ldr x9, [x25, x27, lsl #3]
    str x9, [x25, x26, lsl #3]
    add x26, x26, #1
22: add x27, x27, #1
    b 2b
3:  str x26, [x21, #RS_N]
    mov x0, x21
    LEAVE
10: mov x25, #0                     // UNION ALL: append
11: ldr x9, [x22, #RS_N]
    cmp x25, x9
    b.hs 12f
    mov x0, x21
    bl rs_append_slot
    ldr x9, [x22, #RS_ROWS]
    ldr x9, [x9, x25, lsl #3]
    ldr x10, [x21, #RS_ROWS]
    ldr x11, [x21, #RS_N]
    sub x11, x11, #1
    str x9, [x10, x11, lsl #3]
    add x25, x25, #1
    b 11b
12: mov x0, x21
    LEAVE
20: mov x25, #0                     // UNION: append, then sorted distinct
21: ldr x9, [x22, #RS_N]
    cmp x25, x9
    b.hs 22f
    mov x0, x21
    bl rs_append_slot
    ldr x9, [x22, #RS_ROWS]
    ldr x9, [x9, x25, lsl #3]
    ldr x10, [x21, #RS_ROWS]
    ldr x11, [x21, #RS_N]
    sub x11, x11, #1
    str x9, [x10, x11, lsl #3]
    add x25, x25, #1
    b 21b
22: mov x0, x21
    mov x1, x23
    ldr x2, [x20, #SL_ORDER]
    cmp x2, #0
    cset x2, eq
    bl sort_distinct
    mov x0, x21
    LEAVE

// void rs_append_slot(rs) — one more row pointer (filled by the caller)
rs_append_slot:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _rs_push
    ldp x29, x30, [sp], #16
    ret

// void sort_distinct(rs, ks, last) — sorted, equal rows collapsed into the
// first of them, or the last (a compound's temporary index: a later equal
// key replaces the entry)
sort_distinct:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x25, x2
    ldr x0, [x19, #RS_ROWS]
    ldr x1, [x19, #RS_N]
    mov x2, x20
    bl _sql_msort
    ldr x21, [x19, #RS_ROWS]
    ldr x22, [x19, #RS_N]
    cbz x22, 9f
    mov x23, #1                     // out
    mov x24, #1
1:  cmp x24, x22
    b.hs 8f
    ldr x0, [x21, x24, lsl #3]
    sub x9, x23, #1
    ldr x1, [x21, x9, lsl #3]
    mov x2, x20
    bl _sql_row_cmp
    cbz x0, 2f
    ldr x9, [x21, x24, lsl #3]
    str x9, [x21, x23, lsl #3]
    add x23, x23, #1
    b 3f
2:  cbz x25, 3f
    ldr x9, [x21, x24, lsl #3]
    sub x10, x23, #1
    str x9, [x21, x10, lsl #3]
3:  add x24, x24, #1
    b 1b
8:  str x23, [x19, #RS_N]
9:  LEAVE

// ROWSET* run_compound(sel, cap, flags)
run_compound:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x0, x19
    mov x1, x19
    bl combine
    mov x21, x0
    mov x0, x19                     // (after the cores: they reset SL_LIMV)
    mov x1, x20
    bl eval_limits
    ldr x9, [x19, #SL_ORDER]
    cbz x9, 1f
    mov x0, x19
    ldr x1, [x19, #SL_NCOL]
    bl order_ks
    mov x2, x0
    ldr x0, [x21, #RS_ROWS]
    ldr x1, [x21, #RS_N]
    bl _sql_msort
1:  mov x0, x21
    ldr x1, [x19, #SL_OFFV]
    ldr x2, [x19, #SL_LIMV]
    bl slice_rows
    mov x0, x21
    LEAVE

// --------------------------------------------------------------------------
//  one SELECT core
// --------------------------------------------------------------------------

// ROWSET* run_core(sel, cap, flags)
run_core:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    tst x21, #RUN_NOORDER
    b.ne 1f
    mov x0, x19
    mov x1, x20
    bl eval_limits
    mov x0, x19
    bl count_hidden
    b 2f
1:  mov x9, #-1
    str x9, [x19, #SL_LIMV]
    str xzr, [x19, #SL_OFFV]
    mov x0, #0
2:  str x0, [x19, #SL_NKEY]
    str x21, [x19, #SL_SORT]        // run flags (SL_SORT reused)
    ldr x9, [x19, #SL_NCOL]
    add x0, x9, x0
    bl _rs_new
    str x0, [x19, #SL_OUT]
    str xzr, [x19, #SL_STOP]
    // LIMIT 0: nothing to do
    ldr x9, [x19, #SL_LIMV]
    cbz x9, 80f
    ldr x9, [x19, #SL_FLAGS]
    tst x9, #SLF_VALUES
    b.ne 60f
    mov x0, x19
    bl core_setup
    ldr x9, [x19, #SL_FLAGS]
    tst x9, #SLF_AGG
    b.eq 3f
    mov x0, x19
    bl agg_begin
3:  ldr x9, [x19, #SL_FLAGS]
    tst x9, #SLF_WINDOW
    b.eq 4f
    mov x0, x19
    bl stage_begin
4:  ldr x9, [x19, #SL_FROM]
    cbz x9, 5f
    ldr x9, [x9, #L_N]
    cbz x9, 5f
    mov x0, x19
    mov x1, #0
    bl join_level
    mov x0, x19
    bl right_tail
    b 6f
5:  mov x0, x19                     // no FROM: one row
    bl emit
6:  ldr x9, [x19, #SL_FLAGS]
    tst x9, #SLF_AGG
    b.eq 7f
    mov x0, x19
    bl agg_end
7:  ldr x9, [x19, #SL_FLAGS]
    tst x9, #SLF_WINDOW
    b.eq 70f
    mov x0, x19
    bl _sql_window_run
    b 70f
60: // VALUES rows
    ldr x22, [x19, #SL_VALUES]
    mov x23, #0
61: ldr x9, [x22, #L_N]
    cmp x23, x9
    b.hs 70f
    ldr x10, [x22, #L_DATA]
    ldr x24, [x10, x23, lsl #3]
    ldr x0, [x19, #SL_OUT]
    bl _rs_push
    mov x25, x0
    mov x26, #0
62: ldr x9, [x24, #L_N]
    cmp x26, x9
    b.hs 63f
    ldr x10, [x24, #L_DATA]
    ldr x0, [x10, x26, lsl #3]
    bl _sql_eval
    mov x9, #SLOT_SIZE
    madd x9, x26, x9, x25
    stp x0, x1, [x9]
    str x2, [x9, #16]
    add x26, x26, #1
    b 62b
63: add x23, x23, #1
    b 61b
70: // DISTINCT, ORDER BY, OFFSET / LIMIT
    ldr x22, [x19, #SL_OUT]
    ldr x9, [x19, #SL_FLAGS]
    tst x9, #SLF_DISTINCT
    b.eq 71f
    mov x0, x22
    ldr x1, [x19, #SL_NCOL]
    ldr x2, [x19, #SL_RCOLL]
    bl dedupe
71: tst x21, #RUN_NOORDER
    b.ne 79f
    ldr x9, [x19, #SL_ORDER]
    cbz x9, 72f
    mov x0, x19
    ldr x1, [x19, #SL_NCOL]
    bl order_ks
    mov x2, x0
    ldr x0, [x22, #RS_ROWS]
    ldr x1, [x22, #RS_N]
    bl _sql_msort
72: mov x0, x22
    ldr x1, [x19, #SL_OFFV]
    ldr x2, [x19, #SL_LIMV]
    bl slice_rows
79: mov x0, x22
    LEAVE
80: ldr x0, [x19, #SL_OUT]
    LEAVE

// bool streaming(sel) — rows can stop at LIMIT as they are produced
streaming:
    ldr x9, [x0, #SL_FLAGS]
    tst x9, #(SLF_DISTINCT | SLF_AGG | SLF_WINDOW)
    b.ne 8f
    ldr x9, [x0, #SL_SORT]
    tst x9, #RUN_NOORDER
    b.ne 1f
    ldr x9, [x0, #SL_ORDER]
    cbnz x9, 8f
1:  ldr x9, [x0, #SL_LIMV]
    tbnz x9, #63, 8f
    mov x0, #1
    ret
8:  mov x0, #0
    ret

// void _sql_project(sel) — evaluate the result row (+ hidden ORDER BY keys)
FN _sql_project
    ENTER
    mov x19, x0
    ldr x0, [x19, #SL_OUT]
    bl _rs_push
    mov x20, x0
    ldr x21, [x19, #SL_COLS]
    ldr x22, [x19, #SL_NCOL]
    mov x23, #0
1:  cmp x23, x22
    b.hs 2f
    ldr x10, [x21, #L_DATA]
    ldr x10, [x10, x23, lsl #3]
    ldr x0, [x10, #RC_EXPR]
    ldr x9, [x19, #SL_FLAGS]        // subquery results that keep a subtype
    tst x9, #SLF_ST_ALL
    b.ne 11f
    tst x9, #SLF_ST_COL
    b.eq 12f
    ldr x9, [x0, #E_OP]
    cmp x9, #OP_COL
    b.ne 12f
11: bl _sql_eval_st
    b 13f
12: bl _sql_eval
13: mov x9, #SLOT_SIZE
    madd x9, x23, x9, x20
    stp x0, x1, [x9]
    str x2, [x9, #16]
    add x23, x23, #1
    b 1b
2:  ldr x9, [x19, #SL_NKEY]
    cbz x9, 5f
    ldr x21, [x19, #SL_ORDER]
    mov x24, #0
3:  ldr x9, [x21, #L_N]
    cmp x24, x9
    b.hs 5f
    ldr x10, [x21, #L_DATA]
    ldr x10, [x10, x24, lsl #3]
    add x24, x24, #1
    ldr x11, [x10, #OT_COL]
    tbz x11, #63, 3b
    ldr x0, [x10, #OT_EXPR]
    bl _sql_eval
    mov x9, #SLOT_SIZE
    madd x9, x23, x9, x20
    stp x0, x1, [x9]
    str x2, [x9, #16]
    add x23, x23, #1
    b 3b
5:  mov x0, x19
    bl streaming
    cbz x0, 9f
    ldr x9, [x19, #SL_OUT]
    ldr x9, [x9, #RS_N]
    ldr x10, [x19, #SL_LIMV]
    ldr x11, [x19, #SL_OFFV]
    add x10, x10, x11
    cmp x9, x10
    b.lo 9f
    mov x9, #1
    str x9, [x19, #SL_STOP]
9:  LEAVE

// void emit(sel) — one joined row: WHERE, then aggregate / stage / project
emit:
    ENTER
    mov x19, x0
    bl _sql_guard
    ldr x0, [x19, #SL_WHERE]
    cbz x0, 1f
    bl _sql_truth
    cmp x0, #1
    b.ne 9f
1:  ldr x9, [x19, #SL_FLAGS]
    tst x9, #SLF_AGG
    b.eq 2f
    mov x0, x19
    bl agg_row
    b 9f
2:  tst x9, #SLF_WINDOW
    b.eq 3f
    mov x0, x19
    bl stage_row
    b 9f
3:  mov x0, x19
    bl _sql_project
9:  LEAVE

// --------------------------------------------------------------------------
//  snapshots of the sources' current rows
// --------------------------------------------------------------------------

// slots* _sql_snap_take(sel) — the sources' rows (shallow)
FN _sql_snap_take
    ENTER
    mov x19, x0
    ldr x0, [x19, #SL_NSNAP]
    mov x9, #SLOT_SIZE
    mul x0, x0, x9
    add x0, x0, #8
    bl _sql_alloc
    mov x20, x0
    mov x1, x0
    mov x0, x19
    bl snap_into
    mov x0, x20
    LEAVE

// void snap_into(sel, dst) — leaf
// void snap_into_plain(sel, dst) — leaf; without subtypes: the GROUP BY /
// window stage rows (SQLite sorts / stores those rows, which drops them)
snap_into_plain:
    mov x2, #1
    b 0f
snap_into:
    mov x2, #0
0:  ldr x9, [x0, #SL_FROM]
    cbz x9, 9f
    ldr x10, [x9, #L_N]
    ldr x11, [x9, #L_DATA]
1:  cbz x10, 9f
    ldr x12, [x11], #8              // SRC*
    ldr x13, [x12, #SR_SNAP]
    mov x14, #SLOT_SIZE
    madd x13, x13, x14, x1          // destination
    ldr x14, [x12, #SR_ROW]
    ldr x15, [x12, #SR_NCOL]
    ldr x16, [x12, #SR_KIND]
    cmp x16, #SK_TABLE
    cinc x15, x15, eq               // tables: the rowid slot too
2:  cbz x15, 3f
    ldp x16, x17, [x14], #16
    cbz x2, 21f
    cmp x16, #V_JSON
    b.ne 21f
    mov x16, #V_STR
21: stp x16, x17, [x13], #16
    ldr x16, [x14], #8
    str x16, [x13], #8
    sub x15, x15, #1
    b 2b
3:  sub x10, x10, #1
    b 1b
9:  ret

// void _sql_snap_restore(sel, snap) — leaf
FN _sql_snap_restore
    ldr x9, [x0, #SL_FROM]
    cbz x9, 9f
    ldr x10, [x9, #L_N]
    ldr x11, [x9, #L_DATA]
1:  cbz x10, 9f
    ldr x12, [x11], #8
    ldr x13, [x12, #SR_SNAP]
    mov x14, #SLOT_SIZE
    madd x13, x13, x14, x1
    str x13, [x12, #SR_ROW]
    sub x10, x10, #1
    b 1b
9:  ret

// void null_rows(sel) — every source on its NULL row
null_rows:
    ldr x9, [x0, #SL_FROM]
    cbz x9, 9f
    ldr x10, [x9, #L_N]
    ldr x11, [x9, #L_DATA]
1:  cbz x10, 9f
    ldr x12, [x11], #8
    ldr x13, [x12, #SR_NULLROW]
    str x13, [x12, #SR_ROW]
    sub x10, x10, #1
    b 1b
9:  ret

// --------------------------------------------------------------------------
//  aggregates
// --------------------------------------------------------------------------

// void agg_reset(sel) — fresh state for every aggregate
agg_reset:
    ENTER
    mov x19, x0
    ldr x20, [x19, #SL_AGGS]
    cbz x20, 9f
    mov x21, #0
1:  ldr x9, [x20, #L_N]
    cmp x21, x9
    b.hs 9f
    ldr x10, [x20, #L_DATA]
    ldr x0, [x10, x21, lsl #3]
    bl ag_reset
    add x21, x21, #1
    b 1b
9:  LEAVE

// void _sql_agg_reset(ag)
FN _sql_agg_reset
ag_reset:
    ENTER
    mov x19, x0
    ldr x9, [x19, #AG_SF]
    ldr x0, [x9, #SF_STATE]
    add x0, x0, #16
    bl _sql_alloc
    str x0, [x19, #AG_STATE]
    str xzr, [x19, #AG_SEEN]
    str xzr, [x19, #AG_BUF]
    LEAVE

// void agg_begin(sel)
agg_begin:
    ENTER
    mov x19, x0
    str xzr, [x19, #SL_NROWS]
    str xzr, [x19, #SL_LAST]
    str xzr, [x19, #SL_STAGE]
    // bare columns: from the row the last min() / max() chose (SQLite's
    // OP_CollSeq register), else from the group's first row
    str xzr, [x19, #SL_MINMAX]
    ldr x20, [x19, #SL_AGGS]
    cbz x20, 2f
    ldr x22, [x20, #L_N]
0:  cbz x22, 2f
    sub x22, x22, #1
    ldr x10, [x20, #L_DATA]
    ldr x21, [x10, x22, lsl #3]
    ldr x9, [x21, #AG_ARGC]
    cmp x9, #1
    b.ne 0b
    ldr x9, [x21, #AG_SF]
    ldr x0, [x9, #SF_NAME]
    LSTR x1, "min"
    bl _str_cmp_eq
    cbnz x0, 1f
    ldr x9, [x21, #AG_SF]
    ldr x0, [x9, #SF_NAME]
    LSTR x1, "max"
    bl _str_cmp_eq
    cbz x0, 0b
1:  str x21, [x19, #SL_MINMAX]
2:  ldr x9, [x19, #SL_GROUP]
    cbnz x9, 3f
    mov x0, x19
    bl agg_reset
    LEAVE
3:  ldr x9, [x19, #SL_GROUP]        // stage rows: [group keys | snapshot]
    ldr x9, [x9, #L_N]
    str x9, [x19, #SL_NGK]
    ldr x10, [x19, #SL_NSNAP]
    add x0, x9, x10
    bl _rs_new
    str x0, [x19, #SL_STAGE]
    LEAVE

// void agg_row(sel)
agg_row:
    ENTER
    mov x19, x0
    ldr x9, [x19, #SL_GROUP]
    cbnz x9, 10f
    mov x0, x19
    bl agg_step_all
    ldr x10, [x19, #SL_NROWS]
    add x9, x10, #1
    str x9, [x19, #SL_NROWS]
    // keep this row's sources: when min / max chose it, else the first
    ldr x9, [x19, #SL_MINMAX]
    cbz x9, 0f
    cbz x0, 9f
    b 1f
0:  cbnz x10, 9f
1:  ldr x20, [x19, #SL_LAST]
    cbnz x20, 2f
    ldr x0, [x19, #SL_NSNAP]
    mov x9, #SLOT_SIZE
    mul x0, x0, x9
    add x0, x0, #8
    bl _sql_alloc
    mov x20, x0
    str x20, [x19, #SL_LAST]
2:  mov x0, x19
    mov x1, x20
    bl snap_into
9:  LEAVE
10: ldr x0, [x19, #SL_STAGE]        // GROUP BY: a stage row
    bl _rs_push
    mov x20, x0
    ldr x21, [x19, #SL_GROUP]
    mov x22, #0
11: ldr x9, [x21, #L_N]
    cmp x22, x9
    b.hs 12f
    ldr x10, [x21, #L_DATA]
    ldr x0, [x10, x22, lsl #3]
    bl _sql_eval
    mov x9, #SLOT_SIZE
    madd x9, x22, x9, x20
    stp x0, x1, [x9]
    str x2, [x9, #16]
    add x22, x22, #1
    b 11b
12: mov x9, #SLOT_SIZE
    madd x1, x22, x9, x20
    mov x0, x19
    bl snap_into_plain
    LEAVE

// x0 agg_step_all(sel) — step every aggregate on the current row; returns
// the min / max selection result
agg_step_all:
    ENTER
    mov x19, x0
    mov x23, #0
    ldr x20, [x19, #SL_AGGS]
    cbz x20, 9f
    mov x21, #0
1:  ldr x9, [x20, #L_N]
    cmp x21, x9
    b.hs 9f
    ldr x10, [x20, #L_DATA]
    ldr x22, [x10, x21, lsl #3]
    mov x0, x22
    bl _sql_agg_step
    ldr x9, [x19, #SL_MINMAX]
    cmp x9, x22
    b.ne 2f
    mov x23, x0
2:  add x21, x21, #1
    b 1b
9:  mov x0, x23
    LEAVE

// x0 _sql_agg_step(ag) — FILTER, DISTINCT, ORDER BY inside the call, step
FN _sql_agg_step
    ENTER
    mov x19, x0
    ldr x20, [x19, #AG_NODE]
    ldr x0, [x20, #E_X]             // FILTER (WHERE ...)
    cbz x0, 1f
    bl _sql_truth
    cmp x0, #1
    b.ne 90f
1:  ldr x21, [x20, #E_LIST]
    ldr x22, [x19, #AG_ARGC]
    ldr x9, [x19, #AG_ORDER]        // ORDER BY: buffer [args | keys]
    mov x24, #0
    cbz x9, 2f
    ldr x24, [x9, #L_N]
2:  add x0, x22, x24
    add x0, x0, #1
    mov x9, #SLOT_SIZE
    mul x0, x0, x9
    bl _sql_alloc
    mov x23, x0                     // argv
    // arguments with subtypes: SFF_SUBTYPE functions, and SFF_PASS ones
    // (min / max) outside windows
    ldr x9, [x19, #AG_SF]
    ldr x9, [x9, #SF_FLAGS]
    mov x27, #0
    tst x9, #SFF_SUBTYPE
    b.ne 21f
    tst x9, #SFF_PASS
    b.eq 22f
    ldr x10, [x20, #E_OP]
    cmp x10, #OP_AGG
    b.ne 22f
21: mov x27, #1
22: mov x25, #0
3:  cmp x25, x22
    b.hs 4f
    ldr x10, [x21, #L_DATA]
    ldr x0, [x10, x25, lsl #3]
    cbz x27, 31f
    bl _sql_eval_st
    b 32f
31: bl _sql_eval
32: mov x9, #SLOT_SIZE
    madd x9, x25, x9, x23
    stp x0, x1, [x9]
    str x2, [x9, #16]
    add x25, x25, #1
    b 3b
4:  cbz x22, 5f                     // the call's collation: its first argument's
    ldr x10, [x21, #L_DATA]
    ldr x0, [x10]
    bl _sql_expr_coll
    bl norm_coll
    str x0, [x19, #AG_COLL]
5:  ldr x9, [x20, #E_FLAGS]         // DISTINCT: skip values already seen
    tst x9, #EF_DISTINCT
    b.eq 6f
    ldr x9, [x23]
    cbz x9, 6f                      // NULLs are passed on (ignored by the fn)
    mov x0, x19
    mov x1, x23
    bl ag_seen
    cbnz x0, 90f
6:  cbz x24, 7f
    // ORDER BY: buffered; keys after the arguments
    ldr x25, [x19, #AG_ORDER]
    mov x26, #0
61: cmp x26, x24
    b.hs 62f
    ldr x10, [x25, #L_DATA]
    ldr x10, [x10, x26, lsl #3]
    ldr x0, [x10, #OT_EXPR]
    bl _sql_eval
    add x9, x22, x26
    mov x10, #SLOT_SIZE
    madd x9, x9, x10, x23
    stp x0, x1, [x9]
    str x2, [x9, #16]
    add x26, x26, #1
    b 61b
62: ldr x0, [x19, #AG_BUF]
    cbnz x0, 63f
    mov x0, #RS_SIZE
    bl _sql_alloc
    str x0, [x19, #AG_BUF]
63: mov x1, x23
    bl ptr_push
    mov x0, #0
    LEAVE
7:  mov x0, x19
    mov x1, x23
    bl ag_call_step
    LEAVE
90: mov x0, #0
    LEAVE

// void ptr_push(rs, ptr) — append a row pointer
ptr_push:
    ENTER
    mov x19, x0
    mov x20, x1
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
1:  ldr x9, [x19, #RS_N]
    ldr x10, [x19, #RS_ROWS]
    str x20, [x10, x9, lsl #3]
    add x9, x9, #1
    str x9, [x19, #RS_N]
    LEAVE

// x0 ag_call_step(ag, argv)
ag_call_step:
    ENTER
    mov x19, x0
    mov x20, x1
    LDQ x21, SQT_CTX
    ldr x9, [x19, #AG_COLL]
    str x9, [x21, #CTX_COLL]
    ldr x22, [x19, #AG_SF]
    str x22, [x21, #CTX_FUNC]
    ldr x0, [x19, #AG_STATE]
    mov x1, x20
    ldr x2, [x19, #AG_ARGC]
    mov x3, x21
    ldr x9, [x22, #SF_STEP]
    blr x9
    LDQ x9, SQT_CTX
    ldr x10, [x9, #CTX_ERR]
    cbnz x10, 1f
    LEAVE
1:  ldr x0, [x9, #CTX_ERRCODE]
    mov x1, x10
    bl _sql_throw_code

// bool ag_seen(ag, argv) — DISTINCT: was the value seen in this group
ag_seen:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x19, #AG_SEEN]
    cbnz x21, 1f
    mov x0, #RS_SIZE
    bl _sql_alloc
    mov x21, x0
    str x21, [x19, #AG_SEEN]
1:  mov x22, #0
2:  ldr x9, [x21, #RS_N]
    cmp x22, x9
    b.hs 5f
    ldr x10, [x21, #RS_ROWS]
    ldr x0, [x10, x22, lsl #3]
    mov x1, x20
    ldr x2, [x19, #AG_COLL]
    bl _sql_cmp                     // (subtypes ignored)
    cbz x0, 8f
    add x22, x22, #1
    b 2b
5:  mov x0, #SLOT_SIZE
    bl _sql_alloc
    ldp x9, x10, [x20]
    stp x9, x10, [x0]
    ldr x9, [x20, #16]
    str x9, [x0, #16]
    mov x1, x0
    mov x0, x21
    bl ptr_push
    mov x0, #0
    LEAVE
8:  mov x0, #1
    LEAVE

// void _sql_agg_final(ag) — the buffered ORDER BY rows, then final → AG_VAL
FN _sql_agg_final
    ENTER
    mov x19, x0
    ldr x20, [x19, #AG_BUF]
    cbz x20, 5f
    ldr x21, [x19, #AG_ORDER]       // sort the buffer by the keys
    ldr x22, [x21, #L_N]
    mov x9, #KSE_SIZE
    mul x0, x22, x9
    add x0, x0, #KS_E
    bl _sql_alloc
    mov x23, x0
    str x22, [x23, #KS_N]
    ldr x24, [x19, #AG_ARGC]
    mov x25, #0
1:  cmp x25, x22
    b.hs 2f
    mov x9, #KSE_SIZE
    madd x26, x25, x9, x23
    add x26, x26, #KS_E
    add x9, x24, x25
    str x9, [x26, #KSE_COL]
    ldr x10, [x21, #L_DATA]
    ldr x10, [x10, x25, lsl #3]
    ldr x9, [x10, #OT_FLAGS]
    str x9, [x26, #KSE_FLAGS]
    ldr x0, [x10, #OT_EXPR]
    bl _sql_expr_coll
    bl norm_coll
    str x0, [x26, #KSE_COLL]
    add x25, x25, #1
    b 1b
2:  ldr x0, [x20, #RS_ROWS]
    ldr x1, [x20, #RS_N]
    mov x2, x23
    bl _sql_msort
    mov x25, #0
3:  ldr x9, [x20, #RS_N]
    cmp x25, x9
    b.hs 5f
    ldr x10, [x20, #RS_ROWS]
    ldr x1, [x10, x25, lsl #3]
    mov x0, x19
    bl ag_call_step
    add x25, x25, #1
    b 3b
5:  LDQ x21, SQT_CTX
    ldr x9, [x19, #AG_COLL]
    str x9, [x21, #CTX_COLL]
    ldr x22, [x19, #AG_SF]
    str x22, [x21, #CTX_FUNC]
    ldr x0, [x19, #AG_STATE]
    mov x1, x21
    ldr x9, [x22, #SF_FINAL]
    blr x9
    stp x0, x1, [x19, #AG_VAL]
    str x2, [x19, #(AG_VAL + 16)]
    LDQ x9, SQT_CTX
    ldr x10, [x9, #CTX_ERR]
    cbnz x10, 8f
    LEAVE
8:  ldr x0, [x9, #CTX_ERRCODE]
    mov x1, x10
    bl _sql_throw_code

// void agg_final_all(sel)
agg_final_all:
    ENTER
    mov x19, x0
    ldr x20, [x19, #SL_AGGS]
    cbz x20, 9f
    mov x21, #0
1:  ldr x9, [x20, #L_N]
    cmp x21, x9
    b.hs 9f
    ldr x10, [x20, #L_DATA]
    ldr x0, [x10, x21, lsl #3]
    bl _sql_agg_final
    add x21, x21, #1
    b 1b
9:  LEAVE

// void group_out(sel) — a finished group: HAVING, then stage / project
group_out:
    ENTER
    mov x19, x0
    ldr x0, [x19, #SL_HAVING]
    cbz x0, 1f
    bl _sql_truth
    cmp x0, #1
    b.ne 9f
1:  ldr x9, [x19, #SL_FLAGS]
    tst x9, #SLF_WINDOW
    b.eq 2f
    mov x0, x19
    bl stage_row
    b 9f
2:  mov x0, x19
    bl _sql_project
9:  LEAVE

// void agg_end(sel)
agg_end:
    ENTER
    mov x19, x0
    ldr x9, [x19, #SL_GROUP]
    cbnz x9, 10f
    mov x0, x19                     // one group: everything
    bl agg_final_all
    ldr x1, [x19, #SL_LAST]
    cbz x1, 1f
    mov x0, x19
    bl _sql_snap_restore
    b 2f
1:  mov x0, x19
    bl null_rows
2:  mov x0, x19
    bl group_out
    LEAVE
10: ldr x20, [x19, #SL_STAGE]       // GROUP BY: sort the stage rows by key
    ldr x9, [x20, #RS_N]
    cbz x9, 99f
    ldr x21, [x19, #SL_NGK]
    mov x9, #KSE_SIZE
    mul x0, x21, x9
    add x0, x0, #KS_E
    bl _sql_alloc
    mov x22, x0
    str x21, [x22, #KS_N]
    mov x23, #0
11: cmp x23, x21
    b.hs 12f
    mov x9, #KSE_SIZE
    madd x24, x23, x9, x22
    add x24, x24, #KS_E
    str x23, [x24, #KSE_COL]
    ldr x10, [x19, #SL_GROUP]
    ldr x10, [x10, #L_DATA]
    ldr x0, [x10, x23, lsl #3]
    bl _sql_expr_coll
    bl norm_coll
    str x0, [x24, #KSE_COLL]
    add x23, x23, #1
    b 11b
12: ldr x0, [x20, #RS_ROWS]
    ldr x1, [x20, #RS_N]
    mov x2, x22
    bl _sql_msort
    mov x23, #0                     // row
    mov x25, #0                     // the group's chosen row
13: ldr x9, [x20, #RS_N]
    cmp x23, x9
    b.hs 20f
    ldr x10, [x20, #RS_ROWS]
    ldr x24, [x10, x23, lsl #3]
    cbz x23, 14f
    sub x9, x23, #1
    ldr x1, [x10, x9, lsl #3]
    mov x0, x24
    mov x2, x22
    bl _sql_row_cmp
    cbz x0, 15f
    mov x0, x19                     // a new group: finish the previous one
    mov x1, x25
    bl group_finish
14: mov x0, x19
    bl agg_reset
    mov x25, #0
15: mov x9, #SLOT_SIZE              // this row's sources
    madd x1, x21, x9, x24
    mov x0, x19
    bl _sql_snap_restore
    mov x0, x19
    bl agg_step_all
    ldr x9, [x19, #SL_MINMAX]
    cbz x9, 16f
    cbz x0, 17f
    b 18f
16: cbnz x25, 17f                   // no min / max: the group's first row
18: mov x25, x24
17: add x23, x23, #1
    ldr x9, [x19, #SL_STOP]
    cbnz x9, 99f
    b 13b
20: mov x0, x19
    mov x1, x25
    bl group_finish
99: LEAVE

// void group_finish(sel, stage_row | 0)
group_finish:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x0, x19
    bl agg_final_all
    cbz x20, 1f
    ldr x9, [x19, #SL_NGK]
    mov x10, #SLOT_SIZE
    madd x1, x9, x10, x20
    mov x0, x19
    bl _sql_snap_restore
1:  mov x0, x19
    bl group_out
    LEAVE

// --------------------------------------------------------------------------
//  window stage rows: [snapshot | aggregate values | window values]
// --------------------------------------------------------------------------

// void stage_begin(sel)
stage_begin:
    ENTER
    mov x19, x0
    mov x20, #0                     // NAGG
    ldr x9, [x19, #SL_AGGS]
    cbz x9, 1f
    ldr x20, [x9, #L_N]
1:  str x20, [x19, #SL_NAGG]
    ldr x21, [x19, #SL_WINS]
    ldr x22, [x21, #L_N]
    str x22, [x19, #SL_NWIN]
    ldr x23, [x19, #SL_NSNAP]
    mov x24, #0                     // AG_IDX
2:  cmp x24, x20
    b.hs 3f
    ldr x9, [x19, #SL_AGGS]
    ldr x9, [x9, #L_DATA]
    ldr x9, [x9, x24, lsl #3]
    add x10, x23, x24
    str x10, [x9, #AG_IDX]
    add x24, x24, #1
    b 2b
3:  mov x24, #0
4:  cmp x24, x22
    b.hs 5f
    ldr x9, [x21, #L_DATA]
    ldr x9, [x9, x24, lsl #3]
    add x10, x23, x20
    add x10, x10, x24
    str x10, [x9, #WN_IDX]
    add x24, x24, #1
    b 4b
5:  add x0, x23, x20
    add x0, x0, x22
    bl _rs_new
    ldr x9, [x19, #SL_FLAGS]        // aggregate + window: groups feed it
    tst x9, #SLF_AGG
    b.eq 6f
    str x0, [x19, #SL_WSTAGE]       // (kept apart from SL_STAGE of GROUP BY)
    LEAVE
6:  str x0, [x19, #SL_STAGE]
    LEAVE

// ROWSET* _sql_win_stage(sel)
FN _sql_win_stage
    ldr x9, [x0, #SL_FLAGS]
    tst x9, #SLF_AGG
    b.eq 1f
    ldr x0, [x0, #SL_WSTAGE]
    ret
1:  ldr x0, [x0, #SL_STAGE]
    ret

// void stage_row(sel)
stage_row:
    ENTER
    mov x19, x0
    bl _sql_win_stage
    bl _rs_push
    mov x20, x0
    mov x0, x19
    mov x1, x20
    bl snap_into_plain
    ldr x21, [x19, #SL_AGGS]
    cbz x21, 9f
    mov x22, #0
1:  ldr x9, [x21, #L_N]
    cmp x22, x9
    b.hs 9f
    ldr x10, [x21, #L_DATA]
    ldr x10, [x10, x22, lsl #3]
    ldr x11, [x10, #AG_IDX]
    mov x12, #SLOT_SIZE
    madd x11, x11, x12, x20
    ldp x12, x13, [x10, #AG_VAL]
    cmp x12, #V_JSON                // (stored: no subtype)
    mov x14, #V_STR
    csel x12, x14, x12, eq
    stp x12, x13, [x11]
    ldr x12, [x10, #(AG_VAL + 16)]
    str x12, [x11, #16]
    add x22, x22, #1
    b 1b
9:  LEAVE

// --------------------------------------------------------------------------
//  the join loop
// --------------------------------------------------------------------------

// void join_level(sel, k)
join_level:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x9, [x19, #SL_STOP]
    cbnz x9, 99f
    ldr x10, [x19, #SL_FROM]
    ldr x9, [x10, #L_N]
    cmp x20, x9
    b.lo 1f
    mov x0, x19
    bl emit
    LEAVE
1:  ldr x10, [x10, #L_DATA]
    ldr x21, [x10, x20, lsl #3]     // SRC*
    mov x22, #0                     // matched
    mov x0, x21
    bl src_open
2:  ldr x9, [x19, #SL_STOP]
    cbnz x9, 99f
    mov x0, x21
    bl src_next
    cbz x0, 5f
    bl _sql_guard
    ldr x0, [x21, #SR_ON]
    cbz x0, 3f
    bl _sql_truth
    cmp x0, #1
    b.ne 2b
3:  mov x22, #1
    ldr x9, [x21, #SR_JOIN]
    tst x9, #JT_RIGHT
    b.eq 4f
    ldr x9, [x21, #SR_MATCH]        // RIGHT / FULL: this row found a partner
    ldr x10, [x21, #SR_POS]
    sub x10, x10, #1
    mov w11, #1
    strb w11, [x9, x10]
4:  mov x0, x19
    add x1, x20, #1
    bl join_level
    b 2b
5:  cbnz x22, 99f                   // LEFT / FULL: the NULL row
    ldr x9, [x21, #SR_JOIN]
    tst x9, #JT_LEFT
    b.eq 99f
    ldr x9, [x21, #SR_NULLROW]
    str x9, [x21, #SR_ROW]
    mov x0, x19
    add x1, x20, #1
    bl join_level
99: LEAVE

// void right_tail(sel) — RIGHT / FULL JOIN: the right rows nothing matched,
// with every source to their left on its NULL row
right_tail:
    ENTER
    mov x19, x0
    ldr x20, [x19, #SL_FROM]
    mov x21, #1
1:  ldr x9, [x20, #L_N]
    cmp x21, x9
    b.hs 99f
    ldr x10, [x20, #L_DATA]
    ldr x22, [x10, x21, lsl #3]
    ldr x9, [x22, #SR_JOIN]
    tst x9, #JT_RIGHT
    b.eq 8f
    ldr x23, [x22, #SR_RS]
    mov x24, #0
2:  ldr x9, [x23, #RS_N]
    cmp x24, x9
    b.hs 8f
    ldr x9, [x19, #SL_STOP]
    cbnz x9, 99f
    ldr x9, [x22, #SR_MATCH]
    ldrb w9, [x9, x24]
    cbnz w9, 7f
    mov x25, #0                     // the left sources: NULL
3:  cmp x25, x21
    b.hs 4f
    ldr x10, [x20, #L_DATA]
    ldr x10, [x10, x25, lsl #3]
    ldr x11, [x10, #SR_NULLROW]
    str x11, [x10, #SR_ROW]
    add x25, x25, #1
    b 3b
4:  ldr x10, [x23, #RS_ROWS]
    ldr x10, [x10, x24, lsl #3]
    str x10, [x22, #SR_ROW]
    mov x0, x19
    add x1, x21, #1
    bl join_level
7:  add x24, x24, #1
    b 2b
8:  add x21, x21, #1
    b 1b
99: LEAVE

// --------------------------------------------------------------------------
//  sources
// --------------------------------------------------------------------------

// void core_setup(sel) — per run: plans, buffers, RIGHT-join materialization
core_setup:
    ENTER
    mov x19, x0
    ldr x20, [x19, #SL_FROM]
    cbz x20, 99f
    mov x0, x19
    bl _sql_plan
    mov x21, #0
1:  ldr x9, [x20, #L_N]
    cmp x21, x9
    b.hs 99f
    ldr x10, [x20, #L_DATA]
    ldr x22, [x10, x21, lsl #3]
    str xzr, [x22, #SR_MODE]
    ldr x9, [x22, #SR_KIND]
    cmp x9, #SK_TABLE
    b.ne 5f
    ldr x9, [x22, #SR_CUR]          // cursors and buffers (once)
    cbnz x9, 2f
    mov x0, #CUR_SIZE
    bl _sql_alloc
    str x0, [x22, #SR_CUR]
    mov x0, #CUR_SIZE
    bl _sql_alloc
    str x0, [x22, #SR_ICUR]
    ldr x9, [x22, #SR_TAB]          // a record has at most ncol (+1) fields
    ldr x0, [x9, #TB_NCOL]
    add x0, x0, #2
    mov x9, #SLOT_SIZE
    mul x0, x0, x9
    bl _sql_alloc
    str x0, [x22, #SR_TMP]
    ldr x9, [x22, #SR_TAB]
    ldr x0, [x9, #TB_NCOL]
    add x0, x0, #2
    lsl x0, x0, #1                  // index records: key + rowid / pk
    mov x9, #SLOT_SIZE
    mul x0, x0, x9
    bl _sql_alloc
    str x0, [x22, #SR_IBUF]
2:  LDQ x9, SQT_DB                 // copy TEXT / BLOB unless the whole file
    ldr x9, [x9, #DB_PAGER]         // stays in the page cache
    ldr x10, [x9, #PG_NPAGES]
    ldr x11, [x9, #PG_MAXCACHE]
    cmp x10, x11
    cset x10, hi
    str x10, [x22, #SR_COPY]
5:  ldr x9, [x22, #SR_JOIN]         // RIGHT / FULL: materialize the rows
    tst x9, #JT_RIGHT
    b.eq 8f
    mov x0, x22
    bl src_open
    mov x0, x22                     // collect them
    bl src_collect
    mov x23, x0
    str x23, [x22, #SR_RS]
    mov x9, #SM_RS
    str x9, [x22, #SR_MODE]
    ldr x0, [x23, #RS_N]
    add x0, x0, #1
    bl _sql_alloc
    str x0, [x22, #SR_MATCH]
8:  add x21, x21, #1
    b 1b
99: LEAVE

// ROWSET* src_collect(src) — the remaining rows, copied
src_collect:
    ENTER
    mov x19, x0
    ldr x0, [x19, #SR_NCOL]
    add x0, x0, #1
    bl _rs_new
    mov x20, x0
1:  mov x0, x19
    bl src_next
    cbz x0, 9f
    mov x0, x20
    bl _rs_push
    ldr x1, [x19, #SR_ROW]
    ldr x2, [x19, #SR_NCOL]
    ldr x9, [x19, #SR_KIND]
    cmp x9, #SK_TABLE
    cinc x2, x2, eq
    mov x9, #SLOT_SIZE
    mul x2, x2, x9
    bl _mem_copy
    b 1b
9:  mov x0, x20
    LEAVE

// void src_open(src)
src_open:
    ENTER
    mov x19, x0
    str xzr, [x19, #SR_POS]
    str xzr, [x19, #SR_EOF]
    ldr x9, [x19, #SR_MODE]
    cmp x9, #SM_RS
    b.eq 99f
    ldr x9, [x19, #SR_KIND]
    cmp x9, #SK_TABLE
    b.eq 10f
    cmp x9, #SK_SUBQ
    b.eq 20f
    cmp x9, #SK_RCTE
    b.eq 40f
    cmp x9, #SK_RSELF
    b.eq 99f
    // table-valued functions / pragmas: rows for the current arguments
    mov x0, x19
    bl _sql_tvf_run
    str x0, [x19, #SR_RS]
    LEAVE
10: mov x0, x19
    bl table_open
    LEAVE
20: ldr x20, [x19, #SR_CTE]         // a CTE: materialized once (uncorrelated)
    cbz x20, 21f
    ldr x0, [x19, #SR_SUB]
    ldr x9, [x0, #SL_FLAGS]
    tst x9, #SLF_CORREL
    b.ne 22f
    ldr x0, [x20, #CT_RS]
    cbz x0, 24f
    ldr x9, [x20, #CT_GEN]
    LDQ x10, SQT_GEN
    cmp x9, x10
    b.eq 23f
24: ldr x9, [x20, #CT_MAT]          // AS MATERIALIZED: stored, so no subtype
    cbnz x9, 25f
    ldr x0, [x19, #SR_SUB]
    mov x1, #SLF_ST_COL
    bl _sql_mark_st
25: ldr x0, [x19, #SR_SUB]
    mov x1, #-1
    mov x2, #0
    bl run_sel
    str x0, [x20, #CT_RS]
    LDQ x10, SQT_GEN
    str x10, [x20, #CT_GEN]
    b 23f
21: ldr x0, [x19, #SR_SUB]
    mov x1, #SLF_ST_COL
    bl _sql_mark_st
    ldr x0, [x19, #SR_SUB]
    bl run_cached
    b 23f
22: ldr x9, [x20, #CT_MAT]
    cbnz x9, 26f
    mov x1, #SLF_ST_COL
    bl _sql_mark_st
26: ldr x0, [x19, #SR_SUB]
    mov x1, #-1
    mov x2, #0
    bl run_sel
23: str x0, [x19, #SR_RS]
    LEAVE
40: mov x0, x19
    bl rcte_open
99: LEAVE

// bool src_next(src) — the next row in SR_ROW
src_next:
    ENTER
    mov x19, x0
    ldr x9, [x19, #SR_MODE]
    cmp x9, #SM_RS
    b.eq 20f
    ldr x9, [x19, #SR_KIND]
    cmp x9, #SK_TABLE
    b.eq 10f
    cmp x9, #SK_RCTE
    b.eq 40f
    cmp x9, #SK_RSELF
    b.eq 30f
20: ldr x9, [x19, #SR_RS]           // rows of a ROWSET
    ldr x10, [x19, #SR_POS]
    ldr x11, [x9, #RS_N]
    cmp x10, x11
    b.hs 8f
    ldr x12, [x9, #RS_ROWS]
    ldr x12, [x12, x10, lsl #3]
    str x12, [x19, #SR_ROW]
    add x10, x10, #1
    str x10, [x19, #SR_POS]
    mov x0, #1
    LEAVE
10: mov x0, x19
    bl table_next
    LEAVE
30: ldr x10, [x19, #SR_POS]
    cbnz x10, 8f
    mov x9, #1
    str x9, [x19, #SR_POS]
    ldr x9, [x19, #SR_CTE]
    ldr x9, [x9, #CT_CUR]
    str x9, [x19, #SR_ROW]
    mov x0, #1
    LEAVE
40: mov x0, x19
    bl rcte_next
    LEAVE
8:  mov x0, #0
    LEAVE

// --------------------------------------------------------------------------
//  recursive CTEs: a queue fed by the recursive part, one row at a time
// --------------------------------------------------------------------------

// void rcte_open(src)
rcte_open:
    ENTER
    mov x19, x0
    ldr x20, [x19, #SR_CTE]
    ldr x21, [x20, #CT_RECSEL]
    // LIMIT / OFFSET of the CTE body
    mov x0, x21
    mov x1, #-1
    bl eval_limits
    ldr x9, [x21, #SL_LIMV]
    str x9, [x19, #SR_LIMLEFT]
    ldr x9, [x21, #SL_OFFV]
    str x9, [x19, #SR_OFFLEFT]
    ldr x0, [x20, #CT_INITSEL]
    mov x1, #-1
    mov x2, #0
    bl run_sel
    mov x22, x0
    ldr x0, [x20, #CT_NCOL]
    bl _rs_new
    str x0, [x19, #SR_RQ]
    str xzr, [x19, #SR_RQPOS]
    mov x23, #0
1:  ldr x9, [x22, #RS_N]
    cmp x23, x9
    b.hs 9f
    ldr x10, [x22, #RS_ROWS]
    ldr x1, [x10, x23, lsl #3]
    mov x0, x19
    bl rcte_add
    add x23, x23, #1
    b 1b
9:  LEAVE

// void rcte_add(src, row) — queue it (UNION: unless seen before)
rcte_add:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x19, #SR_RQ]
    ldr x22, [x19, #SR_CTE]
    ldr x9, [x22, #CT_RECSEL]
    ldr x9, [x9, #SL_OP]
    cmp x9, #CO_UNION
    b.ne 5f
    ldr x0, [x22, #CT_NCOL]
    mov x1, #0
    bl ks_all
    mov x2, x0
    mov x0, x21
    mov x1, x20
    bl rs_contains
    cbnz x0, 9f
5:  mov x0, x21
    mov x1, x20
    bl ptr_push
9:  LEAVE

// bool rcte_next(src)
rcte_next:
    ENTER
    mov x19, x0
    ldr x20, [x19, #SR_CTE]
1:  ldr x9, [x19, #SR_LIMLEFT]
    cbz x9, 8f
    ldr x21, [x19, #SR_RQ]
    ldr x22, [x19, #SR_RQPOS]
    ldr x9, [x21, #RS_N]
    cmp x22, x9
    b.hs 8f
    bl _sql_guard
    ldr x10, [x21, #RS_ROWS]
    mov x0, x19                     // the next row: ORDER BY makes the queue
    bl rcte_pick                    // a priority queue
    mov x23, x0                     // the row
    add x22, x22, #1
    str x22, [x19, #SR_RQPOS]
    str x23, [x20, #CT_CUR]
    // run the recursive part on it
    ldr x0, [x20, #CT_RECSEL]
    mov x1, #-1
    mov x2, #RUN_NOORDER
    bl run_core
    mov x24, x0
    mov x25, #0
2:  ldr x9, [x24, #RS_N]
    cmp x25, x9
    b.hs 3f
    ldr x10, [x24, #RS_ROWS]
    ldr x1, [x10, x25, lsl #3]
    mov x0, x19
    bl rcte_add
    add x25, x25, #1
    b 2b
3:  ldr x9, [x19, #SR_OFFLEFT]
    cbz x9, 4f
    sub x9, x9, #1
    str x9, [x19, #SR_OFFLEFT]
    b 1b
4:  ldr x9, [x19, #SR_LIMLEFT]
    tbnz x9, #63, 5f
    sub x9, x9, #1
    str x9, [x19, #SR_LIMLEFT]
5:  str x23, [x19, #SR_ROW]
    mov x0, #1
    LEAVE
8:  mov x0, #0
    LEAVE

// row* rcte_pick(src) — the row at SR_RQPOS; with ORDER BY the smallest of
// the rest is swapped there first (ties: queue order)
rcte_pick:
    ENTER
    mov x19, x0
    ldr x20, [x19, #SR_CTE]
    ldr x21, [x19, #SR_RQ]
    ldr x22, [x19, #SR_RQPOS]
    ldr x23, [x20, #CT_RECSEL]
    ldr x9, [x23, #SL_ORDER]
    cbz x9, 8f
    mov x0, x23
    ldr x1, [x20, #CT_NCOL]
    bl order_ks
    mov x24, x0
    mov x25, x22                    // best
    add x26, x22, #1
1:  ldr x9, [x21, #RS_N]
    cmp x26, x9
    b.hs 3f
    ldr x10, [x21, #RS_ROWS]
    ldr x0, [x10, x26, lsl #3]
    ldr x1, [x10, x25, lsl #3]
    mov x2, x24
    bl _sql_row_cmp
    tbz x0, #63, 2f
    mov x25, x26
2:  add x26, x26, #1
    b 1b
3:  cmp x25, x22                    // move best to the front, keeping the
    b.eq 8f                         // others in queue order
    ldr x10, [x21, #RS_ROWS]
    ldr x11, [x10, x25, lsl #3]
4:  cmp x25, x22
    b.ls 5f
    sub x12, x25, #1
    ldr x13, [x10, x12, lsl #3]
    str x13, [x10, x25, lsl #3]
    mov x25, x12
    b 4b
5:  str x11, [x10, x22, lsl #3]
8:  ldr x10, [x21, #RS_ROWS]
    ldr x0, [x10, x22, lsl #3]
    LEAVE

// --------------------------------------------------------------------------
//  table cursors
// --------------------------------------------------------------------------

// (pager) pager()
pager:
    LDQ x9, SQT_DB
    ldr x0, [x9, #DB_PAGER]
    ret

// void table_open(src) — position by the plan
table_open:
    ldr x9, [x0, #SR_REV]
    cbnz x9, table_open_rev
    ENTER
    mov x19, x0
    ldr x20, [x19, #SR_TAB]
    ldr x21, [x19, #SR_PLAN]
    cmp x21, #PL_INDEX
    b.hs 30f
    // the table b-tree
    bl pager
    mov x1, x0
    ldr x0, [x19, #SR_CUR]
    ldr x2, [x20, #TB_ROOT]
    mov x3, #BT_TABLE
    ldr x9, [x20, #TB_FLAGS]
    tst x9, #TBF_WITHOUT_ROWID
    b.eq 1f
    mov x3, #BT_INDEX
1:  bl _bt_cursor_init
    cmp x21, #PL_ROWID_EQ
    b.eq 10f
    cmp x21, #PL_ROWID_RANGE
    b.eq 20f
    ldr x0, [x19, #SR_CUR]
    bl _bt_first
    str x1, [x19, #SR_EOF]
    bl bt_check
    LEAVE
10: ldr x9, [x19, #SR_PEQ]          // rowid = expr
    ldr x0, [x9, #8]
    bl _sql_eval
    mov x3, #AFF_INTEGER
    bl _sql_affinity
    cmp x0, #V_INT
    b.ne 18f
    mov x1, x1
    ldr x0, [x19, #SR_CUR]
    bl _bt_seek_rowid
    cmp x2, #0
    cset x9, eq
    orr x9, x9, x1
    str x9, [x19, #SR_EOF]
    mov x9, #-1                     // one row only
    str x9, [x19, #SR_LIMLEFT]
    bl bt_check
    LEAVE
18: mov x9, #1
    str x9, [x19, #SR_EOF]
    LEAVE
20: // rowid range: [lo, hi] as integers (a superset; WHERE decides)
    ldr x9, [x19, #SR_PLO]
    cbz x9, 22f
    ldr x0, [x9, #8]
    bl _sql_eval
    mov x1, x1
    mov x3, #1
    bl range_int                    // (status, value)
    cmp x0, #2
    b.eq 18b
    cbz x0, 22f
    ldr x0, [x19, #SR_CUR]
    bl _bt_seek_rowid
    str x1, [x19, #SR_EOF]
    bl bt_check
    b 23f
22: ldr x0, [x19, #SR_CUR]
    bl _bt_first
    str x1, [x19, #SR_EOF]
    bl bt_check
23: mov x9, #0x7fffffffffffffff     // hi
    str x9, [x19, #SR_LIMLEFT]
    ldr x9, [x19, #SR_PHI]
    cbz x9, 29f
    ldr x0, [x9, #8]
    bl _sql_eval
    mov x3, #0
    bl range_int
    cmp x0, #2
    b.eq 18b
    cbz x0, 29f
    str x1, [x19, #SR_LIMLEFT]
29: LEAVE
30: // an index b-tree
    bl pager
    mov x1, x0
    ldr x22, [x19, #SR_IDX]
    ldr x0, [x19, #SR_ICUR]
    ldr x2, [x22, #IX_ROOT]
    mov x3, #BT_INDEX
    bl _bt_cursor_init
    bl pager
    mov x1, x0
    ldr x0, [x19, #SR_CUR]
    ldr x2, [x20, #TB_ROOT]
    mov x3, #BT_TABLE
    bl _bt_cursor_init
    // the key: equality values, then the lower bound
    ldr x23, [x19, #SR_KEY]
    cbnz x23, 31f
    ldr x0, [x22, #IX_NFIELD]
    add x0, x0, #1
    mov x9, #SLOT_SIZE
    mul x0, x0, x9
    bl _sql_alloc
    mov x23, x0
    str x23, [x19, #SR_KEY]
31: mov x24, #0
    ldr x25, [x19, #SR_PEQ]
    cbz x25, 34f
32: ldr x9, [x25, #L_N]
    cmp x24, x9
    b.hs 34f
    ldr x10, [x25, #L_DATA]
    ldr x0, [x10, x24, lsl #3]
    bl term_value
    cbz x0, 18b                     // = NULL: nothing matches
    mov x9, #SLOT_SIZE
    madd x9, x24, x9, x23
    stp x0, x1, [x9]
    str x2, [x9, #16]
    add x24, x24, #1
    b 32b
34: str x24, [x19, #SR_NEQ]
    mov x26, x24                    // key fields for the seek
    ldr x0, [x19, #SR_PLO]
    cbz x0, 35f
    bl term_value
    cbz x0, 18b
    mov x9, #SLOT_SIZE
    madd x9, x24, x9, x23
    stp x0, x1, [x9]
    str x2, [x9, #16]
    add x26, x26, #1
35: ldr x0, [x19, #SR_PHI]          // the upper bound, kept after the key
    cbz x0, 36f
    bl term_value
    cbz x0, 18b
    ldr x9, [x22, #IX_NFIELD]
    mov x10, #SLOT_SIZE
    madd x9, x9, x10, x23
    stp x0, x1, [x9]
    str x2, [x9, #16]
36: cbz x26, 37f
    ldr x0, [x19, #SR_ICUR]
    mov x1, x23
    mov x2, x26
    ldr x3, [x22, #IX_KI]
    bl _bt_seek_index
    str x1, [x19, #SR_EOF]
    bl bt_check
    LEAVE
37: ldr x0, [x19, #SR_ICUR]
    bl _bt_first
    str x1, [x19, #SR_EOF]
    bl bt_check
    LEAVE

// (t,a,b) term_value(pair) — the other side of an index term, with the
// comparison's affinity applied; t = 0 (NULL) never matches
term_value:
    ENTER
    mov x19, x0
    ldr x0, [x19, #8]
    bl _sql_eval
    stp x0, x1, [sp, #-32]!
    str x2, [sp, #16]
    ldr x0, [x19]
    ldr x1, [x19, #8]
    bl _sql_cmp_aff
    mov x1, x0
    mov x0, sp
    bl _sql_apply_cmp_aff
    ldp x0, x1, [sp]
    ldr x2, [sp, #16]
    add sp, sp, #32
    LEAVE

// (status, value) range_int(t, a, b, is_lo) — a rowid bound: 0 none,
// 1 value, 2 nothing can match
range_int:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x3
    mov x3, #AFF_NUMERIC
    bl _sql_affinity
    cbz x0, 7f                      // NULL: nothing
    cmp x0, #V_INT
    b.eq 5f
    cmp x0, #V_FLOAT
    b.ne 6f
    fmov d0, x1
    mov x9, #0x43e0000000000000     // 2^63
    fmov d1, x9
    fcmp d0, d1
    b.ge 3f
    fneg d1, d1
    fcmp d0, d1
    b.lt 4f
    cbz x19, 2f
    frintm d0, d0                   // lo: floor
    b 21f
2:  frintp d0, d0                   // hi: ceil
21: fcvtzs x1, d0
    b 5f
3:  cbnz x19, 7f                    // ≥ 2^63: lo → nothing, hi → none
    b 8f
4:  cbz x19, 7f                     // < -2^63: hi → nothing, lo → none
8:  mov x0, #0
    b 9f
5:  mov x0, #1
    b 9f
6:  mov x0, #0                      // TEXT / BLOB: no integer bound
    cbz x19, 9f                     // text > numbers: lo → nothing
    mov x0, #2
    b 9f
7:  mov x0, #2
9:  ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// void table_open_rev(src) — backwards: the plan's rowids, collected
// forwards, then visited from the end
table_open_rev:
    ENTER
    mov x19, x0
    str xzr, [x19, #SR_REV]
    bl table_open
    mov x20, #0
1:  mov x0, x19
    bl table_next
    cbz x0, 2f
    ldr x9, [x19, #SR_ROW]
    ldr x10, [x19, #SR_TAB]
    ldr x10, [x10, #TB_NCOL]
    mov x11, #SLOT_SIZE
    madd x9, x10, x11, x9
    ldr x1, [x9, #8]
    mov x0, x20
    bl _list_push
    mov x20, x0
    b 1b
2:  mov x9, #1
    str x9, [x19, #SR_REV]
    str x20, [x19, #SR_RBUF]
    mov x9, #0
    cbz x20, 3f
    ldr x9, [x20, #L_N]
3:  str x9, [x19, #SR_RN]
    LEAVE

// bool table_next_rev(src)
table_next_rev:
    ENTER
    mov x19, x0
1:  ldr x9, [x19, #SR_RN]
    cbz x9, 8f
    sub x9, x9, #1
    str x9, [x19, #SR_RN]
    ldr x10, [x19, #SR_RBUF]
    ldr x10, [x10, #L_DATA]
    ldr x1, [x10, x9, lsl #3]
    ldr x0, [x19, #SR_CUR]
    bl _bt_seek_rowid
    mov x20, x2
    bl bt_check
    cbz x20, 1b
    mov x0, x19
    bl table_row
    mov x0, #1
    LEAVE
8:  mov x0, #0
    LEAVE

// bool table_next(src)
table_next:
    ldr x9, [x0, #SR_REV]
    cbnz x9, table_next_rev
    ENTER
    mov x19, x0
    ldr x20, [x19, #SR_TAB]
    ldr x21, [x19, #SR_PLAN]
    cmp x21, #PL_INDEX
    b.hs 30f
    ldr x9, [x19, #SR_EOF]
    cbnz x9, 80f
    ldr x9, [x19, #SR_POS]
    cbz x9, 2f
    cmp x21, #PL_ROWID_EQ
    b.eq 80f
    ldr x0, [x19, #SR_CUR]
    bl _bt_next
    str x1, [x19, #SR_EOF]
    bl bt_check
    ldr x9, [x19, #SR_EOF]
    cbnz x9, 80f
2:  mov x9, #1
    str x9, [x19, #SR_POS]
    cmp x21, #PL_ROWID_RANGE
    b.ne 3f
    ldr x9, [x19, #SR_CUR]
    ldr x9, [x9, #CUR_ROWID]
    ldr x10, [x19, #SR_LIMLEFT]
    cmp x9, x10
    b.gt 79f
3:  mov x0, x19
    bl table_row
    mov x0, #1
    LEAVE
30: // index plans
    ldr x22, [x19, #SR_IDX]
31: ldr x9, [x19, #SR_EOF]
    cbnz x9, 80f
    ldr x9, [x19, #SR_POS]
    cbz x9, 32f
    ldr x0, [x19, #SR_ICUR]
    bl _bt_next
    str x1, [x19, #SR_EOF]
    bl bt_check
    ldr x9, [x19, #SR_EOF]
    cbnz x9, 80f
32: mov x9, #1
    str x9, [x19, #SR_POS]
    ldr x0, [x19, #SR_ICUR]
    bl _bt_payload
    mov x23, x0
    mov x0, x2
    bl bt_check
    mov x0, x23
    ldr x2, [x19, #SR_IBUF]
    ldr x3, [x22, #IX_NFIELD]
    ldr x4, [x19, #SR_COPY]
    bl _rec_decode
    mov x0, x1
    bl bt_check
    // still within the equality prefix?
    ldr x23, [x19, #SR_IBUF]
    ldr x24, [x19, #SR_KEY]
    mov x25, #0
33: ldr x9, [x19, #SR_NEQ]
    cmp x25, x9
    b.hs 34f
    mov x9, #SLOT_SIZE
    mul x9, x25, x9
    add x0, x23, x9
    add x1, x24, x9
    ldr x10, [x22, #IX_COLLS]
    ldr x2, [x10, x25, lsl #3]
    bl _sq_value_cmp
    cbnz x0, 79f
    add x25, x25, #1
    b 33b
34: ldr x9, [x19, #SR_PHI]          // the upper bound
    cbz x9, 35f
    mov x9, #SLOT_SIZE
    madd x0, x25, x9, x23
    ldr x9, [x0]
    cbz x9, 35f                     // NULL entries: before any bound
    ldr x10, [x22, #IX_NFIELD]
    mov x9, #SLOT_SIZE
    madd x1, x10, x9, x24
    ldr x10, [x22, #IX_COLLS]
    ldr x2, [x10, x25, lsl #3]
    bl _sq_value_cmp
    cmp x0, #0
    b.gt 79f
35: // the row: from the index alone (covering), or the table by rowid
    ldr x9, [x22, #IX_NFIELD]
    sub x9, x9, #1
    mov x10, #SLOT_SIZE
    madd x9, x9, x10, x23
    ldr x10, [x9]
    cmp x10, #V_INT
    b.ne 31b                        // corrupt entry: skip
    ldr x26, [x9, #8]               // rowid
    cmp x21, #PL_INDEX_SCAN
    b.eq 40f
    ldr x0, [x19, #SR_CUR]
    mov x1, x26
    bl _bt_seek_rowid
    mov x27, x2
    mov x0, x0
    bl bt_check
    cbz x27, 31b
    mov x0, x19
    bl table_row
    mov x0, #1
    LEAVE
40: // covering: NULL row, then the index fields
    ldr x27, [x19, #SR_BUF]
    str x27, [x19, #SR_ROW]
    ldr x9, [x20, #TB_NCOL]
    mov x10, #0
41: cmp x10, x9
    b.hs 42f
    mov x11, #SLOT_SIZE
    madd x11, x10, x11, x27
    stp xzr, xzr, [x11]
    str xzr, [x11, #16]
    add x10, x10, #1
    b 41b
42: mov x11, #SLOT_SIZE             // the rowid slot
    madd x11, x9, x11, x27
    mov x12, #V_INT
    stp x12, x26, [x11]
    str xzr, [x11, #16]
    ldr x12, [x20, #TB_IPK]
    tbnz x12, #63, 43f
    mov x13, #SLOT_SIZE
    madd x13, x12, x13, x27
    mov x14, #V_INT
    stp x14, x26, [x13]
    str xzr, [x13, #16]
43: mov x10, #0
    ldr x11, [x22, #IX_NKEY]
44: cmp x10, x11
    b.hs 46f
    ldr x12, [x22, #IX_COLS]
    ldr x12, [x12, x10, lsl #3]
    tbnz x12, #63, 45f
    mov x13, #SLOT_SIZE
    madd x14, x10, x13, x23
    madd x15, x12, x13, x27
    ldp x16, x17, [x14]
    stp x16, x17, [x15]
    ldr x16, [x14, #16]
    str x16, [x15, #16]
    mov x0, x20                     // REAL affinity on read
    mov x1, x12
    mov x2, x15
    bl real_on_read
45: add x10, x10, #1
    ldr x11, [x22, #IX_NKEY]
    b 44b
46: mov x0, #1
    LEAVE
79: mov x9, #1
    str x9, [x19, #SR_EOF]
80: mov x0, #0
    LEAVE

// void real_on_read(tb, col, slot*) — leaf except registers x9..x17 kept:
// a REAL column's integer value reads back as REAL
real_on_read:
    ldr x9, [x0, #TB_COLS]
    mov x3, #CO_SIZE
    madd x9, x1, x3, x9
    ldr x3, [x9, #CO_AFF]
    cmp x3, #AFF_REAL
    b.ne 1f
    ldr x3, [x2]
    cmp x3, #V_INT
    b.ne 1f
    ldr x3, [x2, #8]
    scvtf d0, x3
    fmov x3, d0
    str x3, [x2, #8]
    mov x3, #V_FLOAT
    str x3, [x2]
1:  ret

// void table_row(src) — decode the table cursor's row into SR_BUF
table_row:
    ENTER
    mov x19, x0
    ldr x20, [x19, #SR_TAB]
    ldr x0, [x19, #SR_CUR]
    bl _bt_payload
    mov x21, x0
    mov x22, x1
    mov x0, x2
    bl bt_check
    mov x0, x21
    mov x1, x22
    ldr x2, [x19, #SR_TMP]
    ldr x3, [x20, #TB_NCOL]
    add x3, x3, #1
    ldr x4, [x19, #SR_COPY]
    bl _rec_decode
    mov x21, x0                     // fields in the record
    mov x0, x1
    bl bt_check
    ldr x22, [x19, #SR_BUF]
    str x22, [x19, #SR_ROW]
    ldr x23, [x19, #SR_TMP]
    ldr x24, [x20, #TB_RECPOS]
    mov x25, #0
1:  ldr x9, [x20, #TB_NCOL]
    cmp x25, x9
    b.hs 5f
    mov x9, #SLOT_SIZE
    madd x26, x25, x9, x22          // destination
    ldr x10, [x20, #TB_IPK]
    cmp x10, x25
    b.ne 2f
    ldr x11, [x19, #SR_CUR]
    ldr x11, [x11, #CUR_ROWID]
    mov x12, #V_INT
    stp x12, x11, [x26]
    str xzr, [x26, #16]
    b 4f
2:  ldr x10, [x24, x25, lsl #3]     // record field
    tbnz x10, #63, 3f
    cmp x10, x21
    b.hs 31f                        // past the record: the column's default
    mov x9, #SLOT_SIZE
    madd x10, x10, x9, x23
    ldp x11, x12, [x10]
    stp x11, x12, [x26]
    ldr x11, [x10, #16]
    str x11, [x26, #16]
    mov x0, x20
    mov x1, x25
    mov x2, x26
    bl real_on_read
    b 4f
31: mov x0, x20
    mov x1, x25
    bl col_default
    stp x0, x1, [x26]
    str x2, [x26, #16]
    b 4f
3:  stp xzr, xzr, [x26]             // a virtual column: NULL
    str xzr, [x26, #16]
4:  add x25, x25, #1
    b 1b
5:  ldr x9, [x20, #TB_FLAGS]        // the rowid slot
    mov x9, #SLOT_SIZE
    madd x26, x25, x9, x22
    ldr x11, [x19, #SR_CUR]
    ldr x11, [x11, #CUR_ROWID]
    mov x12, #V_INT
    stp x12, x11, [x26]
    str xzr, [x26, #16]
    ldr x23, [x19, #SR_GENX]        // VIRTUAL generated columns: computed
    cbz x23, 9f                     // from the row, with the column's affinity
    mov x25, #0
6:  ldr x9, [x20, #TB_NCOL]
    cmp x25, x9
    b.hs 9f
    ldr x0, [x23, x25, lsl #3]
    cbz x0, 7f
    bl _sql_eval
    ldr x9, [x20, #TB_COLS]
    mov x10, #CO_SIZE
    madd x9, x25, x10, x9
    ldr x3, [x9, #CO_AFF]
    bl _sql_affinity
    mov x9, #SLOT_SIZE
    madd x26, x25, x9, x22
    stp x0, x1, [x26]
    str x2, [x26, #16]
7:  add x25, x25, #1
    b 6b
9:  LEAVE

// (t,a,b) col_default(tb, col) — a column added later: its DEFAULT
col_default:
    ENTER
    ldr x9, [x0, #TB_COLS]
    mov x10, #CO_SIZE
    madd x9, x1, x10, x9
    ldr x19, [x9, #CO_DFLT]
    mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
    cbz x19, 9f
    mov x0, x19
    bl const_value
9:  LEAVE

// (t,a,b) const_value(expr) — literals, signs, parentheses
const_value:
    ENTER
    mov x19, x0
    ldr x9, [x19, #E_OP]
    cmp x9, #OP_LIT
    b.eq 1f
    cmp x9, #OP_NEG
    b.eq 1f
    mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
    LEAVE
1:  mov x0, x19
    bl _sql_eval
    LEAVE
