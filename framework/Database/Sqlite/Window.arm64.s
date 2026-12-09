// ============================================================================
//  SQL window functions (AArch64) — over the stage rows a windowed SELECT
//  core collected ([source snapshot | aggregate values | window values]):
//  per window, the rows sorted by PARTITION BY + ORDER BY, peer groups,
//  frames (ROWS / RANGE / GROUPS, offsets, EXCLUDE), the built-ins
//  (row_number, rank, dense_rank, percent_rank, cume_dist, ntile, lag,
//  lead, first_value, last_value, nth_value) and aggregates over frames
//  (recomputed per row with a fresh state). The rows then come out in the
//  last window's order through _sql_project.
//  Contract: framework/View/ENGINE.md, "SQL engine"; layouts: sql.inc.
//
//    void _sql_window_run(sel)
// ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"

// window context (WC), one per window being computed
.equ WC_SEL, 0
.equ WC_WN, 8
.equ WC_DEF, 16
.equ WC_ROWS, 24            // key rows of the current partition (pointer array)
.equ WC_M, 32               // rows in the partition
.equ WC_NP, 40
.equ WC_NO, 48
.equ WC_GRP, 56             // peer group of each row
.equ WC_GS, 64              // first row of each group
.equ WC_GE, 72              // one past the last row of each group
.equ WC_NG, 80
.equ WC_FTYPE, 88
.equ WC_SOFF, 96            // start offset (int, or double bits for RANGE)
.equ WC_EOFF, 104
.equ WC_STAGE, 112          // stage row pointers
.equ WC_DESC, 120           // RANGE: the ORDER BY term is DESC
.equ WC_STYPE, 128
.equ WC_ETYPE, 136
.equ WC_EXCL, 144
.equ WC_KEYS, 152           // RANGE: per row key as double bits (NULL → flag)
.equ WC_KNULL, 160          // per row: key is NULL / TEXT / BLOB
.equ WC_SIZE, 176

SECTION_CSTRING
l_ntile:   .asciz "argument of ntile must be a positive integer"
l_nth:     .asciz "second argument to nth_value must be a positive integer"
l_soff_i:  .asciz "frame starting offset must be a non-negative integer"
l_eoff_i:  .asciz "frame ending offset must be a non-negative integer"
l_soff_n:  .asciz "frame starting offset must be a non-negative number"
l_eoff_n:  .asciz "frame ending offset must be a non-negative number"
l_range1:  .asciz "RANGE with offset PRECEDING/FOLLOWING requires one ORDER BY expression"
l_unsupp:  .asciz "unsupported frame specification"

SECTION_TEXT

// void win_restore(sel, row) — sources, aggregate and window values
win_restore:
    ENTER
    mov x19, x0
    mov x20, x1
    bl _sql_snap_restore
    ldr x21, [x19, #SL_AGGS]
    cbz x21, 3f
    mov x22, #0
1:  ldr x9, [x21, #L_N]
    cmp x22, x9
    b.hs 3f
    ldr x10, [x21, #L_DATA]
    ldr x10, [x10, x22, lsl #3]
    ldr x11, [x10, #AG_IDX]
    mov x12, #SLOT_SIZE
    madd x11, x11, x12, x20
    ldp x12, x13, [x11]
    stp x12, x13, [x10, #AG_VAL]
    ldr x12, [x11, #16]
    str x12, [x10, #(AG_VAL + 16)]
    add x22, x22, #1
    b 1b
3:  ldr x21, [x19, #SL_WINS]
    mov x22, #0
4:  ldr x9, [x21, #L_N]
    cmp x22, x9
    b.hs 9f
    ldr x10, [x21, #L_DATA]
    ldr x10, [x10, x22, lsl #3]
    ldr x11, [x10, #WN_IDX]
    mov x12, #SLOT_SIZE
    madd x11, x11, x12, x20
    ldp x12, x13, [x11]
    stp x12, x13, [x10, #WN_VAL]
    ldr x12, [x11, #16]
    str x12, [x10, #(WN_VAL + 16)]
    add x22, x22, #1
    b 4b
9:  LEAVE

// row* wc_stage_row(wc, i) — leaf: the stage row of partition row i
wc_stage_row:
    ldr x9, [x0, #WC_ROWS]
    ldr x9, [x9, x1, lsl #3]        // key row
    ldr x10, [x0, #WC_NP]
    ldr x11, [x0, #WC_NO]
    add x10, x10, x11
    mov x11, #SLOT_SIZE
    madd x9, x10, x11, x9
    ldr x9, [x9, #8]                // its stage index
    ldr x10, [x0, #WC_STAGE]
    ldr x0, [x10, x9, lsl #3]
    ret

// void wc_restore(wc, i)
wc_restore:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    bl wc_stage_row
    mov x1, x0
    ldr x0, [x19, #WC_SEL]
    bl win_restore
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// (t,a,b) wc_eval_at(wc, i, expr)
wc_eval_at:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x2
    bl wc_restore
    mov x0, x19
    bl _sql_eval
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// void wc_store(wc, i, t, a, b) — the window value of partition row i
wc_store:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    mov x19, x0
    mov x20, x2
    mov x21, x3
    mov x22, x4
    bl wc_stage_row
    ldr x9, [x19, #WC_WN]
    ldr x9, [x9, #WN_IDX]
    mov x10, #SLOT_SIZE
    madd x9, x9, x10, x0
    stp x20, x21, [x9]
    str x22, [x9, #16]
    ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// void _sql_window_run(sel)
FN _sql_window_run
    ENTER
    mov x19, x0
    bl _sql_win_stage
    mov x20, x0
    ldr x21, [x20, #RS_N]
    cbz x21, 99f
    mov x0, #WC_SIZE
    bl _sql_alloc
    mov x22, x0
    str x19, [x22, #WC_SEL]
    ldr x9, [x20, #RS_ROWS]
    str x9, [x22, #WC_STAGE]
    mov x27, #0                     // the final order (key rows of the last window)
    ldr x23, [x19, #SL_WINS]
    mov x24, #0
1:  ldr x9, [x23, #L_N]
    cmp x24, x9
    b.hs 50f
    ldr x10, [x23, #L_DATA]
    ldr x25, [x10, x24, lsl #3]     // WN*
    str x25, [x22, #WC_WN]
    mov x0, x22
    mov x1, x21
    bl win_one
    mov x27, x0
    add x24, x24, #1
    b 1b
50: // output in the last window's order
    ldr x9, [x22, #WC_NP]
    ldr x10, [x22, #WC_NO]
    add x26, x9, x10
    mov x24, #0
51: cmp x24, x21
    b.hs 99f
    ldr x9, [x27, x24, lsl #3]
    mov x10, #SLOT_SIZE
    madd x9, x26, x10, x9
    ldr x9, [x9, #8]
    ldr x10, [x22, #WC_STAGE]
    ldr x1, [x10, x9, lsl #3]
    mov x0, x19
    bl win_restore
    mov x0, x19
    bl _sql_project
    add x24, x24, #1
    b 51b
99: LEAVE

// row** win_one(wc, n) — computes one window's values for every stage row;
// returns the key rows in the window's order
win_one:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x9, [x19, #WC_WN]
    ldr x21, [x9, #WN_DEF]
    str x21, [x19, #WC_DEF]
    mov x22, #0
    ldr x9, [x21, #WD_PART]
    cbz x9, 1f
    ldr x22, [x9, #L_N]
1:  str x22, [x19, #WC_NP]
    mov x23, #0
    ldr x9, [x21, #WD_ORDER]
    cbz x9, 2f
    ldr x23, [x9, #L_N]
2:  str x23, [x19, #WC_NO]
    mov x0, x19
    bl frame_setup
    // key rows [part | order | index]
    lsl x0, x20, #3
    bl _sql_alloc
    mov x24, x0
    add x25, x22, x23
    mov x26, #0
3:  cmp x26, x20
    b.hs 6f
    add x0, x25, #1
    mov x9, #SLOT_SIZE
    mul x0, x0, x9
    bl _sql_alloc
    mov x27, x0
    str x27, [x24, x26, lsl #3]
    mov x9, #SLOT_SIZE
    madd x9, x25, x9, x27
    mov x10, #V_INT
    stp x10, x26, [x9]
    ldr x9, [x19, #WC_STAGE]
    ldr x1, [x9, x26, lsl #3]
    ldr x0, [x19, #WC_SEL]
    bl win_restore
    mov x28, #0
4:  cmp x28, x25
    b.hs 5f
    cmp x28, x22
    b.hs 41f
    ldr x9, [x21, #WD_PART]
    ldr x9, [x9, #L_DATA]
    ldr x0, [x9, x28, lsl #3]
    b 42f
41: ldr x9, [x21, #WD_ORDER]
    ldr x9, [x9, #L_DATA]
    sub x10, x28, x22
    ldr x9, [x9, x10, lsl #3]
    ldr x0, [x9, #OT_EXPR]
42: bl _sql_eval
    mov x9, #SLOT_SIZE
    madd x9, x28, x9, x27
    stp x0, x1, [x9]
    str x2, [x9, #16]
    add x28, x28, #1
    b 4b
5:  add x26, x26, #1
    b 3b
6:  // sort by partition, then order
    mov x0, x19
    mov x1, #0
    mov x2, x25
    bl win_ks
    mov x26, x0
    mov x0, x24
    mov x1, x20
    mov x2, x26
    bl _sql_msort
    // partition by partition
    mov x0, x19                     // KS of the partition columns only
    mov x1, #0
    mov x2, x22
    bl win_ks
    mov x27, x0
    mov x28, #0                     // partition start
7:  cmp x28, x20
    b.hs 9f
    add x25, x28, #1                // its end
8:  cmp x25, x20
    b.hs 81f
    cbz x22, 80f
    ldr x0, [x24, x25, lsl #3]
    ldr x1, [x24, x28, lsl #3]
    mov x2, x27
    bl _sql_row_cmp
    cbnz x0, 81f
80: add x25, x25, #1
    b 8b
81: add x9, x24, x28, lsl #3
    str x9, [x19, #WC_ROWS]
    sub x9, x25, x28
    str x9, [x19, #WC_M]
    mov x0, x19
    bl win_partition
    mov x28, x25
    b 7b
9:  mov x0, x24
    LEAVE

// KS* win_ks(wc, from, to) — key columns [from, to) of the key rows; the
// partition part ascending, the order part with the terms' flags
win_ks:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    sub x22, x21, x20
    mov x9, #KSE_SIZE
    mul x0, x22, x9
    add x0, x0, #KS_E
    bl _sql_alloc
    mov x23, x0
    str x22, [x23, #KS_N]
    add x24, x23, #KS_E
    ldr x25, [x19, #WC_DEF]
    ldr x26, [x19, #WC_NP]
    mov x27, x20
1:  cmp x27, x21
    b.hs 9f
    str x27, [x24, #KSE_COL]
    cmp x27, x26
    b.hs 2f
    ldr x9, [x25, #WD_PART]
    ldr x9, [x9, #L_DATA]
    ldr x0, [x9, x27, lsl #3]
    str xzr, [x24, #KSE_FLAGS]
    b 3f
2:  ldr x9, [x25, #WD_ORDER]
    ldr x9, [x9, #L_DATA]
    sub x10, x27, x26
    ldr x9, [x9, x10, lsl #3]
    ldr x10, [x9, #OT_FLAGS]
    str x10, [x24, #KSE_FLAGS]
    ldr x0, [x9, #OT_EXPR]
3:  bl _sql_expr_coll
    LA x9, _coll_binary
    cmp x0, x9
    csel x0, xzr, x0, eq
    str x0, [x24, #KSE_COLL]
    add x24, x24, #KSE_SIZE
    add x27, x27, #1
    b 1b
9:  mov x0, x23
    LEAVE

// void frame_setup(wc) — frame type, bounds and offsets of the window
frame_setup:
    ENTER
    mov x19, x0
    ldr x20, [x19, #WC_DEF]
    ldr x21, [x20, #WD_FTYPE]
    ldr x22, [x20, #WD_STYPE]
    ldr x23, [x20, #WD_ETYPE]
    ldr x9, [x20, #WD_EXCL]
    str x9, [x19, #WC_EXCL]
    cmp x21, #FR_ROWS
    b.lo 1f
    cmp x21, #FR_GROUPS
    b.ls 2f
1:  // default: RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
    mov x21, #FR_RANGE
    mov x22, #FB_UNB_PREC
    mov x23, #FB_CURRENT
    str xzr, [x19, #WC_EXCL]
2:  str x21, [x19, #WC_FTYPE]
    str x22, [x19, #WC_STYPE]
    str x23, [x19, #WC_ETYPE]
    // unsupported combinations
    cmp x22, #FB_CURRENT
    b.ne 3f
    cmp x23, #FB_PREC
    b.eq 90f
3:  cmp x22, #FB_FOLL
    b.ne 4f
    cmp x23, #FB_PREC
    b.eq 90f
    cmp x23, #FB_CURRENT
    b.eq 90f
4:  // RANGE with an offset: one ORDER BY term
    cmp x21, #FR_RANGE
    b.ne 5f
    cmp x22, #FB_PREC
    b.eq 41f
    cmp x22, #FB_FOLL
    b.eq 41f
    cmp x23, #FB_PREC
    b.eq 41f
    cmp x23, #FB_FOLL
    b.ne 5f
41: ldr x9, [x19, #WC_NO]
    cmp x9, #1
    b.ne 91f
    ldr x9, [x20, #WD_ORDER]
    ldr x9, [x9, #L_DATA]
    ldr x9, [x9]
    ldr x10, [x9, #OT_FLAGS]
    and x10, x10, #OTF_DESC
    str x10, [x19, #WC_DESC]
5:  // offsets
    cmp x22, #FB_PREC
    b.eq 51f
    cmp x22, #FB_FOLL
    b.ne 52f
51: ldr x0, [x20, #WD_SEXPR]
    mov x1, x21
    mov x2, #0
    bl frame_offset
    str x0, [x19, #WC_SOFF]
52: cmp x23, #FB_PREC
    b.eq 53f
    cmp x23, #FB_FOLL
    b.ne 9f
53: ldr x0, [x20, #WD_EEXPR]
    mov x1, x21
    mov x2, #1
    bl frame_offset
    str x0, [x19, #WC_EOFF]
9:  LEAVE
90: LA x0, l_unsupp
    bl _sql_throw
91: LA x0, l_range1
    bl _sql_throw

// int|bits frame_offset(expr, ftype, is_end)
frame_offset:
    ENTER
    mov x19, x1
    mov x20, x2
    bl _sql_eval
    mov x3, #AFF_NUMERIC
    bl _sql_affinity
    cmp x19, #FR_RANGE
    b.eq 5f
    cmp x0, #V_INT
    b.ne 8f
    tbnz x1, #63, 8f
    mov x0, x1
    LEAVE
5:  cmp x0, #V_INT
    b.ne 6f
    tbnz x1, #63, 81f
    scvtf d0, x1
    fmov x0, d0
    LEAVE
6:  cmp x0, #V_FLOAT
    b.ne 81f
    fmov d0, x1
    fcmp d0, #0.0
    b.lt 81f
    mov x0, x1
    LEAVE
8:  LA x0, l_soff_i
    cbz x20, 82f
    LA x0, l_eoff_i
    b 82f
81: LA x0, l_soff_n
    cbz x20, 82f
    LA x0, l_eoff_n
82: bl _sql_throw

// void win_partition(wc) — peer groups, then every row's value
win_partition:
    ENTER
    mov x19, x0
    ldr x20, [x19, #WC_M]
    ldr x21, [x19, #WC_ROWS]
    // peer groups over the ORDER BY columns
    lsl x0, x20, #3
    bl _sql_alloc
    str x0, [x19, #WC_GRP]
    add x0, x20, #1
    lsl x0, x0, #3
    bl _sql_alloc
    str x0, [x19, #WC_GS]
    add x0, x20, #1
    lsl x0, x0, #3
    bl _sql_alloc
    str x0, [x19, #WC_GE]
    ldr x9, [x19, #WC_NP]
    ldr x10, [x19, #WC_NO]
    add x2, x9, x10
    mov x1, x9
    mov x0, x19
    bl win_ks
    mov x22, x0
    mov x23, #0                     // group
    ldr x9, [x19, #WC_GS]
    str xzr, [x9]
    mov x24, #0
1:  cmp x24, x20
    b.hs 3f
    cbz x24, 2f
    ldr x9, [x19, #WC_NO]
    cbz x9, 2f
    ldr x0, [x21, x24, lsl #3]
    sub x9, x24, #1
    ldr x1, [x21, x9, lsl #3]
    mov x2, x22
    bl _sql_row_cmp
    cbz x0, 2f
    ldr x9, [x19, #WC_GE]
    str x24, [x9, x23, lsl #3]
    add x23, x23, #1
    ldr x9, [x19, #WC_GS]
    str x24, [x9, x23, lsl #3]
2:  ldr x9, [x19, #WC_GRP]
    str x23, [x9, x24, lsl #3]
    add x24, x24, #1
    b 1b
3:  ldr x9, [x19, #WC_GE]
    str x20, [x9, x23, lsl #3]
    add x23, x23, #1
    str x23, [x19, #WC_NG]
    // RANGE offsets: the ORDER BY key of each row as a number
    ldr x9, [x19, #WC_FTYPE]
    cmp x9, #FR_RANGE
    b.ne 5f
    ldr x9, [x19, #WC_NO]
    cmp x9, #1
    b.ne 5f
    lsl x0, x20, #3
    bl _sql_alloc
    str x0, [x19, #WC_KEYS]
    mov x0, x20
    bl _sql_alloc
    str x0, [x19, #WC_KNULL]
    mov x24, #0
4:  cmp x24, x20
    b.hs 5f
    ldr x9, [x21, x24, lsl #3]
    ldr x10, [x19, #WC_NP]
    mov x11, #SLOT_SIZE
    madd x9, x10, x11, x9
    ldp x0, x1, [x9]
    ldr x2, [x9, #16]
    cmp x0, #V_STR                  // NULL, TEXT, BLOB: no offset arithmetic;
    b.eq 40f                        // the frame is the row's peers
    cmp x0, #V_BLOB
    b.eq 40f
    cbnz x0, 41f
40: ldr x9, [x19, #WC_KNULL]
    mov w10, #1
    strb w10, [x9, x24]
41: bl _sql_real
    ldr x9, [x19, #WC_DESC]
    cbz x9, 42f
    eor x0, x0, #0x8000000000000000
42: ldr x9, [x19, #WC_KEYS]
    str x0, [x9, x24, lsl #3]
    add x24, x24, #1
    b 4b
5:  mov x24, #0
6:  cmp x24, x20
    b.hs 9f
    mov x0, x19
    mov x1, x24
    bl win_value
    add x24, x24, #1
    b 6b
9:  LEAVE

// (fs, fe) frame_of(wc, i) — the frame of row i: rows [fs, fe] (fs > fe:
// empty)
frame_of:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x19, #WC_M]
    ldr x9, [x19, #WC_GRP]
    ldr x22, [x9, x20, lsl #3]      // group of i
    ldr x23, [x19, #WC_FTYPE]
    // start
    ldr x9, [x19, #WC_STYPE]
    cmp x9, #FB_UNB_PREC
    b.ne 1f
    mov x24, #0
    b 20f
1:  cmp x9, #FB_CURRENT
    b.ne 2f
    mov x24, x20
    cmp x23, #FR_ROWS
    b.eq 20f
    ldr x10, [x19, #WC_GS]
    ldr x24, [x10, x22, lsl #3]
    b 20f
2:  cmp x9, #FB_UNB_FOLL
    b.ne 3f
    mov x24, x21
    b 20f
3:  ldr x11, [x19, #WC_SOFF]
    cmp x9, #FB_PREC
    cset x12, eq                    // preceding?
    cmp x23, #FR_ROWS
    b.ne 5f
    cbz x12, 4f
    subs x24, x20, x11
    b.ge 20f
    mov x24, #0
    b 20f
4:  add x24, x20, x11
    b 20f
5:  cmp x23, #FR_GROUPS
    b.ne 7f
    cbz x12, 6f
    subs x13, x22, x11
    csel x13, xzr, x13, lt
    ldr x10, [x19, #WC_GS]
    ldr x24, [x10, x13, lsl #3]
    b 20f
6:  add x13, x22, x11
    ldr x14, [x19, #WC_NG]
    mov x24, x21
    cmp x13, x14
    b.hs 20f
    ldr x10, [x19, #WC_GS]
    ldr x24, [x10, x13, lsl #3]
    b 20f
7:  // RANGE: the first row whose key ≥ key(i) ∓ offset
    mov x0, x19
    mov x1, x20
    mov x2, x11
    mov x3, x12
    mov x4, #0
    bl range_bound
    mov x24, x0
20: // end
    ldr x9, [x19, #WC_ETYPE]
    cmp x9, #FB_UNB_FOLL
    b.ne 21f
    sub x25, x21, #1
    b 40f
21: cmp x9, #FB_CURRENT
    b.ne 22f
    mov x25, x20
    cmp x23, #FR_ROWS
    b.eq 40f
    ldr x10, [x19, #WC_GE]
    ldr x25, [x10, x22, lsl #3]
    sub x25, x25, #1
    b 40f
22: cmp x9, #FB_UNB_PREC
    b.ne 23f
    mov x25, #-1
    b 40f
23: ldr x11, [x19, #WC_EOFF]
    cmp x9, #FB_PREC
    cset x12, eq
    cmp x23, #FR_ROWS
    b.ne 25f
    cbz x12, 24f
    sub x25, x20, x11
    b 40f
24: add x25, x20, x11
    b 40f
25: cmp x23, #FR_GROUPS
    b.ne 27f
    cbz x12, 26f
    subs x13, x22, x11
    mov x25, #-1
    b.lt 40f
    ldr x10, [x19, #WC_GE]
    ldr x25, [x10, x13, lsl #3]
    sub x25, x25, #1
    b 40f
26: add x13, x22, x11
    ldr x14, [x19, #WC_NG]
    sub x14, x14, #1
    cmp x13, x14
    csel x13, x14, x13, hi
    ldr x10, [x19, #WC_GE]
    ldr x25, [x10, x13, lsl #3]
    sub x25, x25, #1
    b 40f
27: mov x0, x19                     // RANGE: the last row whose key ≤ key(i) ∓ offset
    mov x1, x20
    mov x2, x11
    mov x3, x12
    mov x4, #1
    bl range_bound
    mov x25, x0
40: cmp x24, #0
    csel x24, xzr, x24, lt
    sub x9, x21, #1
    cmp x25, x9
    csel x25, x9, x25, gt
    mov x0, x24
    mov x1, x25
    LEAVE

// int range_bound(wc, i, off_bits, preceding, is_end) — RANGE frames with
// an offset: start = first row with key ≥ k(i) ∓ off; end = last row with
// key ≤ k(i) ∓ off (keys negated for DESC). A NULL key's frame is its
// peers (the NULL rows).
range_bound:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x19, #WC_M]
    ldr x9, [x19, #WC_KNULL]
    ldrb w9, [x9, x20]
    cbz w9, 1f
    ldr x9, [x19, #WC_GRP]          // NULL: its peer group
    ldr x9, [x9, x20, lsl #3]
    ldr x10, [x19, #WC_GS]
    ldr x0, [x10, x9, lsl #3]
    cbz x4, 9f
    ldr x10, [x19, #WC_GE]
    ldr x0, [x10, x9, lsl #3]
    sub x0, x0, #1
    b 9f
1:  ldr x9, [x19, #WC_KEYS]
    ldr x9, [x9, x20, lsl #3]
    fmov d0, x9
    fmov d1, x2
    cbz x3, 2f
    fsub d0, d0, d1
    b 3f
2:  fadd d0, d0, d1
3:  ldr x10, [x19, #WC_KEYS]
    ldr x11, [x19, #WC_KNULL]
    cbnz x4, 6f
    mov x0, #0                      // start: first non-NULL row with key ≥ t
4:  cmp x0, x21
    b.hs 9f
    ldrb w12, [x11, x0]
    cbnz w12, 5f
    ldr x12, [x10, x0, lsl #3]
    fmov d1, x12
    fcmp d1, d0
    b.ge 9f
5:  add x0, x0, #1
    b 4b
6:  sub x0, x21, #1                 // end: last non-NULL row with key ≤ t
7:  tbnz x0, #63, 9f
    ldrb w12, [x11, x0]
    cbnz w12, 8f
    ldr x12, [x10, x0, lsl #3]
    fmov d1, x12
    fcmp d1, d0
    b.ls 9f
8:  sub x0, x0, #1
    b 7b
9:  LEAVE

// bool excluded(wc, i, j) — leaf
excluded:
    ldr x9, [x0, #WC_EXCL]
    cbz x9, 8f
    cmp x9, #FX_CURRENT
    b.ne 1f
    cmp x1, x2
    cset x0, eq
    ret
1:  ldr x10, [x0, #WC_GRP]
    ldr x11, [x10, x1, lsl #3]
    ldr x12, [x10, x2, lsl #3]
    cmp x11, x12
    b.ne 8f
    cmp x9, #FX_GROUP
    b.eq 7f
    cmp x1, x2                      // TIES: the group but not the row
    cset x0, ne
    ret
7:  mov x0, #1
    ret
8:  mov x0, #0
    ret

// void win_value(wc, i)
win_value:
    ENTER
    sub sp, sp, #32
    mov x19, x0
    mov x20, x1
    ldr x21, [x19, #WC_WN]
    ldr x22, [x21, #WN_KIND]
    ldr x23, [x19, #WC_GRP]
    ldr x23, [x23, x20, lsl #3]     // group
    ldr x24, [x19, #WC_M]
    cbz x22, 100f
    cmp x22, #WK_ROW_NUMBER
    b.ne 2f
    add x3, x20, #1
    b 90f
2:  cmp x22, #WK_RANK
    b.ne 3f
    ldr x9, [x19, #WC_GS]
    ldr x3, [x9, x23, lsl #3]
    add x3, x3, #1
    b 90f
3:  cmp x22, #WK_DENSE_RANK
    b.ne 4f
    add x3, x23, #1
    b 90f
4:  cmp x22, #WK_PERCENT_RANK
    b.ne 5f
    fmov d0, xzr
    cmp x24, #1
    b.ls 91f
    ldr x9, [x19, #WC_GS]
    ldr x9, [x9, x23, lsl #3]
    scvtf d0, x9
    sub x10, x24, #1
    scvtf d1, x10
    fdiv d0, d0, d1
    b 91f
5:  cmp x22, #WK_CUME_DIST
    b.ne 6f
    ldr x9, [x19, #WC_GE]
    ldr x9, [x9, x23, lsl #3]
    scvtf d0, x9
    scvtf d1, x24
    fdiv d0, d0, d1
    b 91f
6:  cmp x22, #WK_NTILE
    b.ne 7f
    ldr x9, [x21, #WN_NODE]
    ldr x9, [x9, #E_LIST]
    ldr x9, [x9, #L_DATA]
    ldr x2, [x9]
    mov x0, x19
    mov x1, x20
    bl wc_eval_at
    cbz x0, 92f                     // NULL → NULL
    bl _sql_int
    cmp x0, #0
    b.le 95f
    udiv x9, x24, x0                // nSize
    cbnz x9, 61f
    add x3, x20, #1
    b 90f
61: msub x10, x9, x0, x24           // nLarge = n - N*nSize
    add x11, x9, #1
    mul x12, x10, x11               // iSmall
    cmp x20, x12
    b.hs 62f
    udiv x3, x20, x11
    add x3, x3, #1
    b 90f
62: sub x13, x20, x12
    udiv x13, x13, x9
    add x3, x13, x10
    add x3, x3, #1
    b 90f
7:  cmp x22, #WK_LAG
    b.eq 70f
    cmp x22, #WK_LEAD
    b.ne 80f
70: // lag / lead (x, offset = 1, default = NULL)
    ldr x25, [x21, #WN_NODE]
    ldr x25, [x25, #E_LIST]
    mov x26, #1
    ldr x9, [x25, #L_N]
    cmp x9, #2
    b.lo 71f
    ldr x9, [x25, #L_DATA]
    ldr x2, [x9, #8]
    mov x0, x19
    mov x1, x20
    bl wc_eval_at
    cbz x0, 92f
    bl _sql_int
    mov x26, x0
71: stp xzr, xzr, [sp]              // the default
    str xzr, [sp, #16]
    ldr x9, [x25, #L_N]
    cmp x9, #3
    b.lo 72f
    ldr x9, [x25, #L_DATA]
    ldr x2, [x9, #16]
    mov x0, x19
    mov x1, x20
    bl wc_eval_at
    stp x0, x1, [sp]
    str x2, [sp, #16]
72: cmp x22, #WK_LAG
    b.ne 73f
    neg x26, x26
73: adds x27, x20, x26
    b.vs 74f
    tbnz x27, #63, 74f
    cmp x27, x24
    b.hs 74f
    ldr x9, [x25, #L_DATA]
    ldr x2, [x9]
    mov x0, x19
    mov x1, x27
    bl wc_eval_at
    b 93f
74: ldp x0, x1, [sp]
    ldr x2, [sp, #16]
    b 93f
80: // first_value / last_value / nth_value over the frame
    mov x0, x19
    mov x1, x20
    bl frame_of
    mov x25, x0                     // fs
    mov x26, x1                     // fe
    mov x27, #1                     // nth
    cmp x22, #WK_NTH_VALUE
    b.ne 81f
    ldr x9, [x21, #WN_NODE]
    ldr x9, [x9, #E_LIST]
    ldr x9, [x9, #L_DATA]
    ldr x2, [x9, #8]
    mov x0, x19
    mov x1, x20
    bl wc_eval_at
    bl nth_arg
    mov x27, x0
81: cmp x22, #WK_LAST_VALUE
    b.eq 85f
    mov x28, x25                    // forward: the nth non-excluded row
82: cmp x28, x26
    b.gt 92f
    mov x0, x19
    mov x1, x20
    mov x2, x28
    bl excluded
    cbnz x0, 83f
    subs x27, x27, #1
    b.eq 88f
83: add x28, x28, #1
    b 82b
85: mov x28, x26                    // last_value: the last non-excluded row
86: cmp x28, x25
    b.lt 92f
    mov x0, x19
    mov x1, x20
    mov x2, x28
    bl excluded
    cbz x0, 88f
    sub x28, x28, #1
    b 86b
88: ldr x9, [x21, #WN_NODE]
    ldr x9, [x9, #E_LIST]
    ldr x9, [x9, #L_DATA]
    ldr x2, [x9]
    mov x0, x19
    mov x1, x28
    bl wc_eval_at
    b 93f
90: mov x0, x19                     // an INTEGER result in x3
    mov x1, x20
    mov x4, #0
    mov x2, #V_INT
    bl wc_store
    b 99f
91: fmov x3, d0                     // a REAL result in d0
    mov x0, x19
    mov x1, x20
    mov x2, #V_FLOAT
    mov x4, #0
    bl wc_store
    b 99f
92: mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
93: mov x3, x1                      // (t,a,b) result
    mov x4, x2
    mov x2, x0
    mov x0, x19
    mov x1, x20
    bl wc_store
    b 99f
95: LA x0, l_ntile
    bl _sql_throw
100: // an aggregate over the frame: a fresh state per row
    mov x0, x19
    mov x1, x20
    bl frame_of
    mov x25, x0
    mov x26, x1
    ldr x27, [x21, #WN_AG]
    mov x0, x27
    bl _sql_agg_reset
    mov x28, x25
101: cmp x28, x26
    b.gt 103f
    mov x0, x19
    mov x1, x20
    mov x2, x28
    bl excluded
    cbnz x0, 102f
    mov x0, x19
    mov x1, x28
    bl wc_restore
    mov x0, x27
    bl _sql_agg_step
102: add x28, x28, #1
    b 101b
103: mov x0, x27
    bl _sql_agg_final
    ldp x0, x1, [x27, #AG_VAL]
    ldr x2, [x27, #(AG_VAL + 16)]
    b 93b
99: add sp, sp, #32
    LEAVE

// int nth_arg(t, a, b) — nth_value's N: a positive integer
nth_arg:
    cmp x0, #V_INT
    b.ne 1f
    cmp x1, #0
    b.le 8f
    mov x0, x1
    ret
1:  cmp x0, #V_FLOAT
    b.ne 8f
    fmov d0, x1
    fcvtzs x9, d0
    scvtf d1, x9
    fcmp d0, d1
    b.ne 8f
    cmp x9, #0
    b.le 8f
    mov x0, x9
    ret
8:  LA x0, l_nth
    b _sql_throw
