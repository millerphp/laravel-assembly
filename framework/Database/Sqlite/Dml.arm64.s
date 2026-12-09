// ============================================================================
//  SQL writes (AArch64) — D4 part B: INSERT / REPLACE / UPDATE / DELETE with
//  SQLite 3.45's semantics on top of the storage write API (ENGINE.md
//  "SQLite storage — write API (D4)"): column affinity on store, the rowid
//  and INTEGER PRIMARY KEY, AUTOINCREMENT, NOT NULL / CHECK / UNIQUE /
//  PRIMARY KEY with every conflict mode, upsert, RETURNING, index
//  maintenance (partial and expression indexes), generated columns; the
//  trigger and foreign-key hooks are in Trigger.<arch>.s / Fkey.<arch>.s.
//  Contract: framework/View/ENGINE.md, "SQL engine — writes".
//
//  Rows are slot arrays of ncol + 1 values in table column order, the last
//  one the rowid (NULL for WITHOUT ROWID tables) — the SR_ROW layout, so a
//  write target's pseudo source (WT_SRC) evaluates CHECK / index / generated
//  expressions on them directly.
//
//    void     _dw_reset()                       per top-level statement
//    WT*      _dw_wt(tb)                        the write target for a table
//    ROWSET*  _dw_insert(ws) / _dw_update(ws) / _dw_delete(ws)
//    int      _dw_insert_row(wt, row, oe, ups)  0 written, 1 skipped, 2 upserted
//    int      _dw_update_row(wt, old, new, oe)  0 written, 1 skipped
//    void     _dw_delete_row(wt, old, flags)    flags: 1 = REPLACE's delete
//    bool     _dw_load(wt, key_row, out)        re-read a stored row
//    void     _dw_raw_insert(wt, row) / _dw_raw_delete(wt, row)
//    noreturn _dw_constraint(oe, msg)           SQLITE_CONSTRAINT (19)
// ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"
.include "sqlthread.inc"

.equ SQ_CONSTRAINT, 19
.equ SQ_MISMATCH, 20
.equ MAX_6BYTE, 0x7fffffffffff

SECTION_CSTRING
l_nosuchtab:  .asciz "no such table: "
l_view1:      .asciz "cannot modify "
l_view2:      .asciz " because it is a view"
l_master:     .asciz "table "
l_master2:    .asciz " may not be modified"
l_mastername: .asciz "sqlite_master"
l_nocol1:     .asciz "table "
l_nocol2:     .asciz " has no column named "
l_nosuchcol:  .asciz "no such column: "
l_genins:     .asciz "cannot INSERT into generated column \""
l_genupd:     .asciz "cannot UPDATE generated column \""
l_q:          .asciz "\""
l_ncols1:     .asciz " has "
l_ncols2:     .asciz " columns but "
l_ncols3:     .asciz " values were supplied"
l_nvals1:     .asciz " values for "
l_nvals2:     .asciz " columns"
l_notnull:    .asciz "NOT NULL constraint failed: "
l_unique:     .asciz "UNIQUE constraint failed: "
l_check:      .asciz "CHECK constraint failed: "
l_index1:     .asciz "index '"
l_index2:     .asciz "'"
l_dot:        .asciz "."
l_comma:      .asciz ", "
l_empty:      .asciz ""
l_mismatch:   .asciz "datatype mismatch"
l_rowid:      .asciz "rowid"
l_oid:        .asciz "oid"
l_rowid2:     .asciz "_rowid_"
l_upsert1:    .asciz "ON CONFLICT clause does not match any PRIMARY KEY or UNIQUE constraint"
l_upsert2:    .asciz "excluded"
l_sqlite_:    .asciz "sqlite_"
l_seqname:    .asciz "sqlite_sequence"
l_strict1:    .asciz "cannot store "
l_strict2:    .asciz " value in "
l_strict3:    .asciz " column "
l_t_int:      .asciz "INTEGER"
l_t_real:     .asciz "REAL"
l_t_text:     .asciz "TEXT"
l_t_blob:     .asciz "BLOB"
l_t_any:      .asciz "ANY"
l_t_int2:     .asciz "INT"
l_full:       .asciz "database or disk is full"

SECTION_TEXT

.macro SCOPY dst, src
    ldp x13, x14, [\src]
    ldr x15, [\src, #16]
    stp x13, x14, [\dst]
    str x15, [\dst, #16]
.endm

// --------------------------------------------------------------------------
//  small helpers
// --------------------------------------------------------------------------

// void _dw_reset()
FN _dw_reset
    STQ xzr, SQT_DW_WTS, x9
    STQ xzr, SQT_DW_OE, x9
    STQ xzr, SQT_DW_FKIMM, x9
    STQ xzr, SQT_DW_DEPTH, x9
    STQ xzr, SQT_DW_RET, x9
    STQ xzr, SQT_DW_RSEL, x9
    STQ xzr, SQT_DW_NCHG, x9
    STQ xzr, SQT_DW_ROWS_DONE, x9
    STQ xzr, SQT_DW_TCHG, x9
    b _tg_reset

// void bt_ok(err) — a storage error becomes the statement's error
bt_ok:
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
FN _dw_bt_ok
    b bt_ok

// noreturn _dw_constraint(oe, msg) — SQLITE_CONSTRAINT with the conflict
// mode the statement transaction must honour (Txn reads _dw_oe)
FN _dw_constraint
    STQ x0, SQT_DW_OE, x9
    mov x0, #SQ_CONSTRAINT
    b _sql_throw_code

// slots* _dw_row(n) — n NULL slots
FN _dw_row
    mov x9, #SLOT_SIZE
    mul x0, x0, x9
    b _sql_alloc

// void _dw_copy(dst, src, n) — n slots
FN _dw_copy
    mov x9, #SLOT_SIZE
    mul x2, x2, x9
    b _mem_copy

// pager pager()
pager:
    LDQ x0, SQT_DB
    ldr x0, [x0, #DB_PAGER]
    ret

// cstr cat(prefix_cstr, ptr, len) — prefix + slice
cat:
    mov x3, #0
    b _sql_msg

// cstr cat_col(prefix_cstr, tb, col) — prefix + "t.c"
cat_col:
    ENTER
    mov x19, x1
    mov x20, x2
    ldp x1, x2, [x19, #TB_NAME]
    LA x3, l_dot
    bl _sql_msg
    ldr x9, [x19, #TB_COLS]
    mov x10, #CO_SIZE
    madd x9, x20, x10, x9
    ldp x1, x2, [x9, #CO_NAME]
    bl cat
    LEAVE

// CO* col_at(tb, i) — leaf
col_at:
    ldr x9, [x0, #TB_COLS]
    mov x10, #CO_SIZE
    madd x0, x1, x10, x9
    ret

// bool is_rowid_name(ptr, len)
is_rowid_name:
    ENTER
    mov x19, x0
    mov x20, x1
    LA x2, l_rowid
    bl _sqlw_name_eq_cstr
    cbnz x0, 9f
    mov x0, x19
    mov x1, x20
    LA x2, l_oid
    bl _sqlw_name_eq_cstr
    cbnz x0, 9f
    mov x0, x19
    mov x1, x20
    LA x2, l_rowid2
    bl _sqlw_name_eq_cstr
9:  LEAVE

// bool _sqlw_name_eq_cstr(ptr, len, cstr) — ASCII case-insensitive
FN _sqlw_name_eq_cstr
    mov x9, #0
1:  ldrb w10, [x2, x9]
    cmp x9, x1
    b.eq 8f
    cbz w10, 7f
    ldrb w11, [x0, x9]
    orr w12, w10, #0x20
    orr w13, w11, #0x20
    sub w14, w12, #'a'
    cmp w14, #25
    b.hi 2f
    cmp w12, w13
    b.ne 7f
    b 3f
2:  cmp w10, w11
    b.ne 7f
3:  add x9, x9, #1
    b 1b
7:  mov x0, #0
    ret
8:  cmp w10, #0
    cset x0, eq
    ret

// bool _sqlw_name_eq(p1, l1, p2, l2) — ASCII case-insensitive
FN _sqlw_name_eq
    cmp x1, x3
    b.ne 7f
    mov x9, #0
1:  cmp x9, x1
    b.eq 8f
    ldrb w10, [x0, x9]
    ldrb w11, [x2, x9]
    orr w12, w10, #0x20
    sub w14, w12, #'a'
    cmp w14, #25
    b.hi 2f
    orr w13, w11, #0x20
    cmp w12, w13
    b.ne 7f
    b 3f
2:  cmp w10, w11
    b.ne 7f
3:  add x9, x9, #1
    b 1b
7:  mov x0, #0
    ret
8:  mov x0, #1
    ret

// (t,a,b) _dw_aff(t,a,b, aff) — affinity as a stored value gets it
// (applyAffinity): TEXT converts numbers; NUMERIC / INTEGER also turn an
// integral REAL into an INTEGER; REAL makes numbers REAL
FN _dw_aff
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    cmp x0, #V_STR
    b.eq 1f
    cmp x3, #AFF_TEXT
    b.eq 1f
    cmp x3, #AFF_NUMERIC
    b.lo 9f
    cmp x3, #AFF_REAL
    b.hi 9f
    cmp x0, #V_FLOAT
    b.ne 2f
    cmp x3, #AFF_REAL
    b.eq 9f
    fmov d0, x1                     // NUMERIC / INTEGER: integral REAL → INTEGER
    fcvtzs x9, d0
    scvtf d1, x9
    fcmp d0, d1
    b.ne 9f
    mov x10, #0x7fffffffffffffff
    cmp x9, x10
    b.eq 9f
    add x10, x10, #1
    cmp x9, x10
    b.eq 9f
    mov x0, #V_INT
    mov x1, x9
    b 9f
2:  cmp x0, #V_INT
    b.ne 9f
    cmp x3, #AFF_REAL
    b.ne 9f
1:  bl _sql_affinity
9:  ldp x29, x30, [sp], #16
    ret

// (ok, int) must_int(t,a,b) — OP_MustBeInt after NUMERIC affinity
must_int:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x3, #AFF_INTEGER
    bl _dw_aff
    cmp x0, #V_INT
    b.ne 8f
    mov x0, #1
    ldp x29, x30, [sp], #16
    ret
8:  mov x0, #0
    ldp x29, x30, [sp], #16
    ret

// noreturn mismatch()
mismatch:
    mov x0, #OE_ABORT
    STQ x0, SQT_DW_OE, x9
    mov x0, #SQ_MISMATCH
    LA x1, l_mismatch
    b _sql_throw_code

// --------------------------------------------------------------------------
//  pseudo sources: a FROM item bound to a table whose row the writer sets
// --------------------------------------------------------------------------

// SRC* _dw_src(name, nlen, alias, alen, pseudo)
FN _dw_src
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    mov x0, #SR_SIZE
    bl _sql_alloc
    mov x9, #SK_TABLE
    str x9, [x0, #SR_KIND]
    mov x9, #JT_INNER
    str x9, [x0, #SR_JOIN]
    stp x19, x20, [x0, #SR_NAME]
    stp x21, x22, [x0, #SR_ALIAS]
    str x23, [x0, #SR_PSEUDO]
    LEAVE

// SEL* _dw_sel(from LIST, cols LIST | 0) — a core; cols 0 = one NULL column
FN _dw_sel
    ENTER
    mov x19, x0
    mov x20, x1
    mov x0, #SL_SIZE
    bl _sql_alloc
    mov x21, x0
    str x19, [x21, #SL_FROM]
    cbnz x20, 1f
    mov x0, #E_SIZE
    bl _sql_alloc
    mov x9, #OP_LIT
    str x9, [x0, #E_OP]
    mov x22, x0
    mov x0, #RC_SIZE
    bl _sql_alloc
    str x22, [x0, #RC_EXPR]
    mov x1, x0
    mov x0, #0
    bl _list_push
    mov x20, x0
1:  str x20, [x21, #SL_COLS]
    mov x0, x21
    LEAVE

// --------------------------------------------------------------------------
//  write targets
// --------------------------------------------------------------------------

// WT* _dw_wt(tb)
FN _dw_wt
    ENTER
    mov x19, x0
    LDQ x20, SQT_DW_WTS
    cbz x20, 2f
    mov x21, #0
1:  ldr x9, [x20, #L_N]
    cmp x21, x9
    b.hs 2f
    ldr x10, [x20, #L_DATA]
    ldr x0, [x10, x21, lsl #3]
    ldr x9, [x0, #WT_TB]
    cmp x9, x19
    b.eq 99f
    add x21, x21, #1
    b 1b
2:  mov x0, #WT_SIZE
    bl _sql_alloc
    mov x20, x0
    str x19, [x20, #WT_TB]
    ldr x9, [x19, #TB_NCOL]
    str x9, [x20, #WT_NCOL]
    // the pseudo source (named as the table) and its SEL
    ldp x0, x1, [x19, #TB_NAME]
    mov x2, x0
    mov x3, x1
    mov x4, #0
    bl _dw_src
    mov x21, x0
    str x21, [x20, #WT_SRC]
    mov x1, x21
    mov x0, #0
    bl _list_push
    mov x1, #0
    bl _dw_sel
    str x0, [x20, #WT_SEL]
    bl _sql_resolve
    ldr x9, [x21, #SR_TAB]          // the TB the resolver binds (same cache)
    str x9, [x20, #WT_TB]
    mov x19, x9
    // cursors, buffers
    mov x0, #CUR_SIZE
    bl _sql_alloc
    str x0, [x20, #WT_CUR]
    mov x0, #CUR_SIZE
    bl _sql_alloc
    str x0, [x20, #WT_ICUR]
    ldr x0, [x19, #TB_NCOL]
    add x0, x0, #2
    bl _dw_row
    str x0, [x20, #WT_TMP]
    // fields in a table record
    mov x22, #0
    mov x23, #0
3:  ldr x9, [x19, #TB_NCOL]
    cmp x22, x9
    b.hs 4f
    ldr x10, [x19, #TB_RECPOS]
    ldr x10, [x10, x22, lsl #3]
    tbnz x10, #63, 31f
    add x23, x23, #1
31: add x22, x22, #1
    b 3b
4:  str x23, [x20, #WT_NFLD]
    // CHECK constraints
    ldr x22, [x19, #TB_CHECKS]
    cbz x22, 5f
    ldr x0, [x22, #L_N]
    lsl x0, x0, #3
    bl _sql_alloc
    str x0, [x20, #WT_CHECKS]
    mov x23, #0
41: ldr x9, [x22, #L_N]
    cmp x23, x9
    b.hs 5f
    ldr x10, [x22, #L_DATA]
    ldr x10, [x10, x23, lsl #3]
    ldr x0, [x10, #CK_EXPR]
    mov x1, x21
    ldr x2, [x20, #WT_SEL]
    bl _sql_bind_expr
    ldr x9, [x20, #WT_CHECKS]
    str x0, [x9, x23, lsl #3]
    add x23, x23, #1
    b 41b
5:  // generated columns and defaults
    ldr x0, [x19, #TB_NCOL]
    lsl x0, x0, #3
    bl _sql_alloc
    str x0, [x20, #WT_GEN]
    ldr x0, [x19, #TB_NCOL]
    lsl x0, x0, #3
    bl _sql_alloc
    str x0, [x20, #WT_DFLT]
    mov x22, #0
51: ldr x9, [x19, #TB_NCOL]
    cmp x22, x9
    b.hs 6f
    mov x0, x19
    mov x1, x22
    bl col_at
    mov x23, x0
    ldr x0, [x23, #CO_DFLT]
    cbz x0, 53f
    mov x1, x21
    ldr x2, [x20, #WT_SEL]
    bl _sql_bind_expr
    ldr x9, [x23, #CO_FLAGS]
    tst x9, #COF_GEN
    ldr x10, [x20, #WT_GEN]
    ldr x11, [x20, #WT_DFLT]
    csel x10, x10, x11, ne
    str x0, [x10, x22, lsl #3]
53: add x22, x22, #1
    b 51b
6:  // indexes: newest first, REPLACE constraints last
    ldr x22, [x19, #TB_IDX]
    mov x23, #0
    cbz x22, 61f
    ldr x23, [x22, #L_N]
61: str x23, [x20, #WT_NIX]
    mov x9, #WX_SIZE
    mul x0, x23, x9
    bl _sql_alloc
    str x0, [x20, #WT_IXS]
    mov x24, #0                     // next slot
    mov x25, #0                     // pass 0: not REPLACE, pass 1: REPLACE
62: mov x26, x23                    // from the newest
63: cbz x26, 66f
    sub x26, x26, #1
    ldr x10, [x22, #L_DATA]
    ldr x27, [x10, x26, lsl #3]     // IX*
    ldr x9, [x27, #IX_OE]
    cmp x9, #OE_REPLACE
    cset x9, eq
    cmp x9, x25
    b.ne 63b
    ldr x9, [x20, #WT_IXS]
    mov x10, #WX_SIZE
    madd x28, x24, x10, x9
    add x24, x24, #1
    str x27, [x28, #WX_IX]
    mov x0, x20
    mov x1, x28
    bl wix_setup
    b 63b
66: add x25, x25, #1
    cmp x25, #2
    b.lo 62b
    LDQ x0, SQT_DW_WTS                 // remember it
    mov x1, x20
    bl _list_push
    STQ x0, SQT_DW_WTS, x9
    mov x0, x20
99: LEAVE

// void wix_setup(wt, wix) — bound expressions of an index, key buffer
wix_setup:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x20, #WX_IX]
    ldr x0, [x21, #IX_NFIELD]
    bl _dw_row
    str x0, [x20, #WX_KEY]
    ldr x0, [x21, #IX_NFIELD]
    add x0, x0, #1
    bl _dw_row
    str x0, [x20, #WX_TMP]
    ldr x0, [x21, #IX_NFIELD]
    lsl x0, x0, #3
    bl _sql_alloc
    str x0, [x20, #WX_EXPRS]
    mov x22, #0
1:  ldr x9, [x21, #IX_NFIELD]
    cmp x22, x9
    b.hs 3f
    ldr x9, [x21, #IX_COLS]
    ldr x9, [x9, x22, lsl #3]
    cmn x9, #2
    b.ne 2f
    ldr x9, [x21, #IX_EXPRS]
    ldr x0, [x9, x22, lsl #3]
    ldr x1, [x19, #WT_SRC]
    ldr x2, [x19, #WT_SEL]
    bl _sql_bind_expr
    ldr x9, [x20, #WX_EXPRS]
    str x0, [x9, x22, lsl #3]
2:  add x22, x22, #1
    b 1b
3:  ldr x0, [x21, #IX_WHERE]
    cbz x0, 9f
    ldr x1, [x19, #WT_SRC]
    ldr x2, [x19, #WT_SEL]
    bl _sql_bind_expr
    str x0, [x20, #WX_WHERE]
9:  LEAVE

// void set_row(wt, row) — leaf: the pseudo source reads row
set_row:
    ldr x9, [x0, #WT_SRC]
    str x1, [x9, #SR_ROW]
    ret

// --------------------------------------------------------------------------
//  records and index keys
// --------------------------------------------------------------------------

// (t,a,b) store_val(slot*, aff) — leaf-ish: a REAL column's integral value is
// stored as an INTEGER (OP_MakeRecord's MEM_IntReal)
store_val:
    ldp x9, x10, [x0]
    ldr x11, [x0, #16]
    cmp x1, #AFF_REAL
    b.ne 8f
    cmp x9, #V_FLOAT
    b.ne 8f
    fmov d0, x10
    fcvtzs x12, d0
    scvtf d1, x12
    fcmp d0, d1
    b.ne 8f
    mov x13, #MAX_6BYTE
    cmp x12, x13
    b.gt 8f
    neg x13, x13
    cmp x12, x13
    b.lt 8f
    mov x9, #V_INT
    mov x10, x12
8:  mov x0, x9
    mov x1, x10
    mov x2, x11
    ret

// (ptr, len) rec_flags() — REC_FMT4 when the schema format is ≥ 4
rec_flags:
    LDQ x9, SQT_DB
    ldr x9, [x9, #DB_PAGER]
    ldr x10, [x9, #PG_SFORMAT]
    cmp x10, #4
    cset x0, hs
    cbnz x10, 1f
    mov x0, #1                      // a new database: format 4
1:  ret

// (ptr, len) _dw_record(wt, row) — the table record
FN _dw_record
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x19, #WT_TB]
    ldr x22, [x19, #WT_TMP]
    mov x23, #0
1:  ldr x9, [x21, #TB_NCOL]
    cmp x23, x9
    b.hs 5f
    ldr x10, [x21, #TB_RECPOS]
    ldr x24, [x10, x23, lsl #3]
    tbnz x24, #63, 4f
    mov x9, #SLOT_SIZE
    madd x25, x24, x9, x22          // destination field
    ldr x9, [x21, #TB_IPK]
    cmp x9, x23
    b.ne 2f
    stp xzr, xzr, [x25]             // the rowid alias: NULL in the record
    str xzr, [x25, #16]
    b 4f
2:  mov x9, #SLOT_SIZE
    madd x0, x23, x9, x20
    mov x1, x21
    mov x2, x23
    bl col_aff
    mov x1, x0
    mov x9, #SLOT_SIZE
    madd x0, x23, x9, x20
    bl store_val
    stp x0, x1, [x25]
    str x2, [x25, #16]
4:  add x23, x23, #1
    b 1b
5:  mov x0, x22
    ldr x1, [x19, #WT_NFLD]
    bl rec_flags
    mov x2, x0
    mov x0, x22
    ldr x1, [x19, #WT_NFLD]
    bl _rec_encode
    cbnz x0, 9f
    mov x0, #SQ_NOMEM
    bl bt_ok
9:  LEAVE

// aff col_aff(slot, tb, col) — leaf
col_aff:
    ldr x9, [x1, #TB_COLS]
    mov x10, #CO_SIZE
    madd x9, x2, x10, x9
    ldr x0, [x9, #CO_AFF]
    ret

// slots* _dw_ixkey(wt, wix, row) — the index record's fields (WX_KEY)
FN _dw_ixkey
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    ldr x22, [x20, #WX_IX]
    ldr x23, [x20, #WX_KEY]
    ldr x24, [x19, #WT_TB]
    mov x25, #0
1:  ldr x9, [x22, #IX_NFIELD]
    cmp x25, x9
    b.hs 9f
    mov x9, #SLOT_SIZE
    madd x26, x25, x9, x23
    ldr x9, [x22, #IX_COLS]
    ldr x27, [x9, x25, lsl #3]
    cmn x27, #2
    b.eq 3f
    cmn x27, #1
    b.ne 2f
    ldr x27, [x19, #WT_NCOL]        // the rowid
    mov x9, #SLOT_SIZE
    madd x0, x27, x9, x21
    SCOPY x26, x0
    b 8f
2:  mov x0, x24                     // a column
    mov x1, x24
    mov x2, x27
    bl col_aff
    mov x1, x0
    mov x9, #SLOT_SIZE
    madd x0, x27, x9, x21
    bl store_val
    stp x0, x1, [x26]
    str x2, [x26, #16]
    b 8f
3:  mov x0, x19                     // an expression
    mov x1, x21
    bl set_row
    ldr x9, [x20, #WX_EXPRS]
    ldr x0, [x9, x25, lsl #3]
    bl _sql_eval
    stp x0, x1, [x26]
    str x2, [x26, #16]
    mov x0, x26
    bl _sql_persist
8:  add x25, x25, #1
    b 1b
9:  mov x0, x23
    LEAVE

// void _dw_raw_insert(wt, row) — the table entry and every index entry
FN _dw_raw_insert
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x19, #WT_TB]
    mov x0, x19
    mov x1, x20
    bl _dw_table_put
    b 77f

// void _dw_table_put(wt, row) — the table b-tree entry only (replaces)
FN _dw_table_put
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x19, #WT_TB]
    bl _dw_record
    mov x22, x0
    mov x23, x1
    ldr x0, [x19, #WT_CUR]
    bl pager
    mov x1, x0
    ldr x0, [x19, #WT_CUR]
    ldr x2, [x21, #TB_ROOT]
    ldr x9, [x21, #TB_FLAGS]
    tst x9, #TBF_WITHOUT_ROWID
    mov x3, #BT_TABLE
    mov x9, #BT_INDEX
    csel x3, x9, x3, ne
    bl _bt_cursor_init
    ldr x9, [x21, #TB_FLAGS]
    tst x9, #TBF_WITHOUT_ROWID
    b.ne 1f
    ldr x0, [x19, #WT_CUR]
    ldr x9, [x19, #WT_NCOL]
    mov x10, #SLOT_SIZE
    madd x9, x9, x10, x20
    ldr x1, [x9, #8]                // rowid
    mov x2, x22
    mov x3, x23
    bl _bt_insert
    bl bt_ok
    b 2f
1:  ldr x9, [x21, #TB_PK]
    ldr x0, [x19, #WT_CUR]
    mov x1, x22
    mov x2, x23
    ldr x3, [x21, #TB_NPK]
    ldr x4, [x9, #IX_KI]
    bl _bt_insert_index
    bl bt_ok
2:  LEAVE

    // (_dw_raw_insert, continued)
77: mov x24, #0                     // indexes
3:  ldr x9, [x19, #WT_NIX]
    cmp x24, x9
    b.hs 9f
    ldr x9, [x19, #WT_IXS]
    mov x10, #WX_SIZE
    madd x25, x24, x10, x9
    add x24, x24, #1
    mov x0, x19
    mov x1, x25
    mov x2, x20
    bl _dw_ix_insert
    b 3b
9:  LEAVE

// void _dw_ix_insert(wt, wix, row) — the row's entry in one index (none
// when a partial index's WHERE is not true)
FN _dw_ix_insert
    ENTER
    mov x19, x0
    mov x25, x1
    mov x20, x2
    bl wix_applies
    cbz x0, 9f
    mov x0, x19
    mov x1, x25
    mov x2, x20
    bl _dw_ixkey
    ldr x26, [x25, #WX_IX]
    bl rec_flags
    mov x2, x0
    ldr x0, [x25, #WX_KEY]
    ldr x1, [x26, #IX_NFIELD]
    bl _rec_encode
    mov x22, x0
    mov x23, x1
    bl pager
    mov x1, x0
    ldr x0, [x19, #WT_ICUR]
    ldr x2, [x26, #IX_ROOT]
    mov x3, #BT_INDEX
    bl _bt_cursor_init
    ldr x0, [x19, #WT_ICUR]
    mov x1, x22
    mov x2, x23
    mov x3, #0
    ldr x4, [x26, #IX_KI]
    bl _bt_insert_index
    bl bt_ok
9:  LEAVE

// bool wix_applies(wt, wix, row) — a partial index's WHERE is true
wix_applies:
    ENTER
    ldr x19, [x1, #WX_WHERE]
    mov x20, #1
    cbz x19, 9f
    mov x1, x2
    bl set_row
    mov x0, x19
    bl _sql_truth
    cmp x0, #1
    cset x20, eq
9:  mov x0, x20
    LEAVE

// void _dw_raw_delete(wt, row) — every index entry, then the table entry
FN _dw_raw_delete
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x19, #WT_TB]
    mov x24, #0
1:  ldr x9, [x19, #WT_NIX]
    cmp x24, x9
    b.hs 5f
    ldr x9, [x19, #WT_IXS]
    mov x10, #WX_SIZE
    madd x25, x24, x10, x9
    add x24, x24, #1
    mov x0, x19
    mov x1, x25
    mov x2, x20
    bl wix_applies
    cbz x0, 1b
    mov x0, x19
    mov x1, x25
    mov x2, x20
    bl _dw_ixkey
    ldr x26, [x25, #WX_IX]
    bl pager
    mov x1, x0
    ldr x0, [x19, #WT_ICUR]
    ldr x2, [x26, #IX_ROOT]
    mov x3, #BT_INDEX
    bl _bt_cursor_init
    ldr x0, [x19, #WT_ICUR]
    ldr x1, [x25, #WX_KEY]
    ldr x2, [x26, #IX_NFIELD]
    ldr x3, [x26, #IX_KI]
    bl _bt_seek_index
    mov x22, x1
    mov x23, x2
    bl bt_ok
    cbnz x22, 1b                    // not there (should not happen)
    cbz x23, 1b
    ldr x0, [x19, #WT_ICUR]
    ldr x1, [x26, #IX_KI]
    bl _bt_delete
    bl bt_ok
    b 1b
5:  bl pager
    mov x1, x0
    ldr x0, [x19, #WT_CUR]
    ldr x2, [x21, #TB_ROOT]
    ldr x9, [x21, #TB_FLAGS]
    tst x9, #TBF_WITHOUT_ROWID
    b.ne 6f
    mov x3, #BT_TABLE
    bl _bt_cursor_init
    ldr x9, [x19, #WT_NCOL]
    mov x10, #SLOT_SIZE
    madd x9, x9, x10, x20
    ldr x0, [x19, #WT_CUR]
    ldr x1, [x9, #8]
    bl _bt_seek_rowid
    mov x22, x1
    mov x23, x2
    bl bt_ok
    cbnz x22, 9f
    cbz x23, 9f
    ldr x0, [x19, #WT_CUR]
    mov x1, #0
    bl _bt_delete
    bl bt_ok
    b 9f
6:  mov x3, #BT_INDEX               // WITHOUT ROWID: by primary key
    bl _bt_cursor_init
    mov x0, x19
    mov x1, x20
    bl pk_key
    mov x1, x0
    ldr x9, [x21, #TB_PK]
    ldr x0, [x19, #WT_CUR]
    ldr x2, [x21, #TB_NPK]
    ldr x3, [x9, #IX_KI]
    bl _bt_seek_index
    mov x22, x1
    mov x23, x2
    bl bt_ok
    cbnz x22, 9f
    cbz x23, 9f
    ldr x9, [x21, #TB_PK]
    ldr x0, [x19, #WT_CUR]
    ldr x1, [x9, #IX_KI]
    bl _bt_delete
    bl bt_ok
9:  LEAVE

// slots* pk_key(wt, row) — WITHOUT ROWID: the primary-key values in key
// order (WT_TMP)
pk_key:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x19, #WT_TB]
    ldr x22, [x21, #TB_PK]
    ldr x23, [x19, #WT_TMP]
    mov x24, #0
1:  ldr x9, [x21, #TB_NPK]
    cmp x24, x9
    b.hs 9f
    ldr x9, [x22, #IX_COLS]
    ldr x25, [x9, x24, lsl #3]
    mov x0, x21
    mov x1, x21
    mov x2, x25
    bl col_aff
    mov x1, x0
    mov x9, #SLOT_SIZE
    madd x0, x25, x9, x20
    bl store_val
    mov x9, #SLOT_SIZE
    madd x9, x24, x9, x23
    stp x0, x1, [x9]
    str x2, [x9, #16]
    add x24, x24, #1
    b 1b
9:  mov x0, x23
    LEAVE

// --------------------------------------------------------------------------
//  reading a stored row back
// --------------------------------------------------------------------------

// bool _dw_load(wt, key_row, out) — the stored row with key_row's identity
// (its rowid; WITHOUT ROWID: its primary key) into out (ncol + 1 slots)
FN _dw_load
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    ldr x22, [x19, #WT_TB]
    bl pager
    mov x1, x0
    ldr x0, [x19, #WT_CUR]
    ldr x2, [x22, #TB_ROOT]
    ldr x9, [x22, #TB_FLAGS]
    tst x9, #TBF_WITHOUT_ROWID
    b.ne 5f
    mov x3, #BT_TABLE
    bl _bt_cursor_init
    ldr x9, [x19, #WT_NCOL]
    mov x10, #SLOT_SIZE
    madd x9, x9, x10, x20
    ldr x10, [x9]
    cmp x10, #V_INT
    b.ne 90f
    ldr x0, [x19, #WT_CUR]
    ldr x1, [x9, #8]
    bl _bt_seek_rowid
    mov x23, x1
    mov x24, x2
    bl bt_ok
    cbnz x23, 90f
    cbz x24, 90f
    b 10f
5:  mov x3, #BT_INDEX
    bl _bt_cursor_init
    mov x0, x19
    mov x1, x20
    bl pk_key
    mov x1, x0
    ldr x9, [x22, #TB_PK]
    ldr x0, [x19, #WT_CUR]
    ldr x2, [x22, #TB_NPK]
    ldr x3, [x9, #IX_KI]
    bl _bt_seek_index
    mov x23, x1
    mov x24, x2
    bl bt_ok
    cbnz x23, 90f
    cbz x24, 90f
10: mov x0, x19
    mov x1, x21
    bl _dw_cur_row
    mov x0, #1
    LEAVE
90: mov x0, #0
    LEAVE

// void _dw_cur_row(wt, out) — decode the table cursor's entry (copied)
FN _dw_cur_row
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x19, #WT_TB]
    ldr x0, [x19, #WT_CUR]
    bl _bt_payload
    mov x22, x0
    mov x23, x1
    mov x0, x2
    bl bt_ok
    mov x0, x22
    mov x1, x23
    ldr x2, [x19, #WT_TMP]
    ldr x3, [x21, #TB_NCOL]
    add x3, x3, #1
    mov x4, #1
    bl _rec_decode
    mov x22, x0                     // fields present
    mov x0, x1
    bl bt_ok
    ldr x23, [x19, #WT_TMP]
    ldr x24, [x21, #TB_RECPOS]
    ldr x25, [x19, #WT_CUR]
    ldr x25, [x25, #CUR_ROWID]
    ldr x9, [x21, #TB_FLAGS]
    tst x9, #TBF_WITHOUT_ROWID
    b.eq 1f
    mov x25, #0
1:  mov x26, #0
2:  ldr x9, [x21, #TB_NCOL]
    cmp x26, x9
    b.hs 6f
    mov x9, #SLOT_SIZE
    madd x27, x26, x9, x20
    ldr x9, [x21, #TB_IPK]
    cmp x9, x26
    b.ne 3f
    mov x9, #V_INT
    stp x9, x25, [x27]
    str xzr, [x27, #16]
    b 5f
3:  ldr x10, [x24, x26, lsl #3]
    tbnz x10, #63, 4f               // virtual: computed below
    cmp x10, x22
    b.hs 31f
    mov x9, #SLOT_SIZE
    madd x10, x10, x9, x23
    SCOPY x27, x10
    ldr x9, [x27]
    cmp x9, #V_INT                  // a REAL column's integer: REAL
    b.ne 5f
    mov x0, x21
    mov x1, x21
    mov x2, x26
    bl col_aff
    cmp x0, #AFF_REAL
    b.ne 5f
    ldr x9, [x27, #8]
    scvtf d0, x9
    fmov x9, d0
    mov x10, #V_FLOAT
    stp x10, x9, [x27]
    b 5f
31: ldr x9, [x19, #WT_DFLT]         // added later: the DEFAULT
    ldr x0, [x9, x26, lsl #3]
    stp xzr, xzr, [x27]
    str xzr, [x27, #16]
    cbz x0, 5f
    bl _sql_eval
    stp x0, x1, [x27]
    str x2, [x27, #16]
    b 5f
4:  stp xzr, xzr, [x27]
    str xzr, [x27, #16]
5:  add x26, x26, #1
    b 2b
6:  mov x9, #SLOT_SIZE
    madd x27, x26, x9, x20
    stp xzr, xzr, [x27]
    str xzr, [x27, #16]
    ldr x9, [x21, #TB_FLAGS]
    tst x9, #TBF_WITHOUT_ROWID
    b.ne 7f
    mov x9, #V_INT
    stp x9, x25, [x27]
7:  mov x0, x19
    mov x1, x20
    mov x2, #1                      // virtual columns only
    bl _dw_gen
    LEAVE

// --------------------------------------------------------------------------
//  per-row preparation: affinity, generated columns, NOT NULL, CHECK
// --------------------------------------------------------------------------

// void _dw_affinity(wt, row) — column affinities (STRICT: type checks)
FN _dw_affinity
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x19, #WT_TB]
    mov x22, #0
1:  ldr x9, [x21, #TB_NCOL]
    cmp x22, x9
    b.hs 9f
    ldr x9, [x21, #TB_IPK]
    cmp x9, x22
    b.eq 8f
    mov x9, #SLOT_SIZE
    madd x23, x22, x9, x20
    mov x0, x21
    mov x1, x22
    bl col_at
    mov x24, x0
    ldr x9, [x21, #TB_FLAGS]
    tst x9, #TBF_STRICT
    b.ne 5f
    ldp x0, x1, [x23]
    ldr x2, [x23, #16]
    ldr x3, [x24, #CO_AFF]
    bl _dw_aff
    stp x0, x1, [x23]
    str x2, [x23, #16]
    b 8f
5:  mov x0, x19                     // STRICT
    mov x1, x22
    mov x2, x23
    bl strict_val
8:  add x22, x22, #1
    b 1b
9:  LEAVE

// void strict_val(wt, col, slot*) — STRICT tables: INT/INTEGER, REAL, TEXT,
// BLOB, ANY; a value that cannot be stored as the type fails
strict_val:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    ldr x22, [x19, #WT_TB]
    mov x0, x22
    mov x1, x20
    bl col_at
    mov x23, x0
    ldr x9, [x21]
    cbz x9, 9f                      // NULL: NOT NULL decides
    ldp x0, x1, [x23, #CO_TYPE]
    LA x2, l_t_any
    bl _sqlw_name_eq_cstr
    cbz x0, 1f
    ldp x0, x1, [x21]               // ANY: numeric text stays text
    b 9f
1:  ldp x0, x1, [x21]
    ldr x2, [x21, #16]
    ldr x3, [x23, #CO_AFF]
    bl _dw_aff
    stp x0, x1, [x21]
    str x2, [x21, #16]
    ldr x3, [x23, #CO_AFF]
    cmp x3, #AFF_INTEGER
    b.ne 2f
    cmp x0, #V_INT
    b.eq 9f
    b 80f
2:  cmp x3, #AFF_REAL
    b.ne 3f
    cmp x0, #V_FLOAT
    b.eq 9f
    b 80f
3:  cmp x3, #AFF_TEXT
    b.ne 4f
    cmp x0, #V_STR
    b.eq 9f
    b 80f
4:  cmp x0, #V_BLOB                 // BLOB
    b.eq 9f
80: // cannot store <TYPE> value in <COLTYPE> column t.c
    ldr x9, [x21]
    LA x24, l_t_int
    cmp x9, #V_INT
    b.eq 81f
    LA x24, l_t_real
    cmp x9, #V_FLOAT
    b.eq 81f
    LA x24, l_t_text
    cmp x9, #V_STR
    b.eq 81f
    LA x24, l_t_blob
81: mov x0, x24
    bl _str_len
    mov x2, x0
    mov x1, x24
    LA x0, l_strict1
    LA x3, l_strict2
    bl _sql_msg
    ldp x1, x2, [x23, #CO_TYPE]
    bl upper_slice
    LA x3, l_strict3
    bl _sql_msg
    mov x1, x22
    mov x2, x20
    bl cat_col
    mov x1, x0
    mov x0, #OE_ABORT
    STQ x0, SQT_DW_OE, x9
    mov x0, #SQ_CONSTRAINT
    bl _sql_throw_code
9:  LEAVE

// (prefix, ptr, len) upper_slice(prefix, ptr, len) — leaf-ish: an upper-case
// copy of the slice (prefix passed through)
upper_slice:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    add x0, x21, #1
    bl _sql_alloc
    mov x9, #0
1:  cmp x9, x21
    b.hs 2f
    ldrb w10, [x20, x9]
    sub w11, w10, #'a'
    cmp w11, #25
    b.hi 11f
    sub w10, w10, #32
11: strb w10, [x0, x9]
    add x9, x9, #1
    b 1b
2:  mov x1, x0
    mov x0, x19
    mov x2, x21
    LEAVE

// void _dw_gen(wt, row, virtual_only) — generated columns, with affinity
FN _dw_gen
    ENTER
    mov x19, x0
    mov x20, x1
    mov x23, x2
    ldr x21, [x19, #WT_TB]
    mov x0, x19
    mov x1, x20
    bl set_row
    mov x24, #0                     // two passes (one may read another)
0:  mov x22, #0
1:  ldr x9, [x21, #TB_NCOL]
    cmp x22, x9
    b.hs 8f
    ldr x9, [x19, #WT_GEN]
    ldr x0, [x9, x22, lsl #3]
    cbz x0, 7f
    cbz x23, 2f
    mov x25, x0
    mov x0, x21
    mov x1, x22
    bl col_at
    ldr x9, [x0, #CO_FLAGS]
    tst x9, #COF_STORED
    b.ne 7f
    mov x0, x25
2:  bl _sql_eval
    mov x25, x0
    mov x26, x1
    mov x27, x2
    mov x0, x21
    mov x1, x22
    bl col_at
    ldr x3, [x0, #CO_AFF]
    mov x0, x25
    mov x1, x26
    mov x2, x27
    bl _dw_aff
    mov x9, #SLOT_SIZE
    madd x9, x22, x9, x20
    stp x0, x1, [x9]
    str x2, [x9, #16]
    mov x0, x9
    bl _sql_persist
7:  add x22, x22, #1
    b 1b
8:  add x24, x24, #1
    cmp x24, #2
    b.lo 0b
    LEAVE

// (t,a,b) _dw_default(wt, col) — the column's DEFAULT (NULL without one)
FN _dw_default
    ENTER
    ldr x9, [x0, #WT_DFLT]
    ldr x0, [x9, x1, lsl #3]
    cbz x0, 8f
    bl _sql_eval
    LEAVE
8:  mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
    LEAVE

// int _dw_notnull(wt, row, oe) — 0 ok, 1 skip the row (IGNORE); throws
FN _dw_notnull
    ENTER
    mov x19, x0
    mov x20, x1
    mov x23, x2
    ldr x21, [x19, #WT_TB]
    mov x22, #0
1:  ldr x9, [x21, #TB_NCOL]
    cmp x22, x9
    b.hs 8f
    mov x0, x21
    mov x1, x22
    bl col_at
    mov x24, x0
    ldr x9, [x24, #CO_FLAGS]
    tst x9, #COF_NOTNULL
    b.eq 7f
    ldr x9, [x21, #TB_IPK]
    cmp x9, x22
    b.eq 7f
    mov x9, #SLOT_SIZE
    madd x25, x22, x9, x20
    ldr x9, [x25]
    cbnz x9, 7f
    mov x26, x23                    // the conflict mode
    cbnz x26, 2f
    ldr x26, [x24, #CO_NNOE]
    cbnz x26, 2f
    mov x26, #OE_ABORT
2:  cmp x26, #OE_IGNORE
    b.eq 90f
    cmp x26, #OE_REPLACE
    b.ne 3f
    ldr x9, [x19, #WT_DFLT]         // REPLACE: the default, when there is one
    ldr x9, [x9, x22, lsl #3]
    cbz x9, 21f
    mov x0, x19
    mov x1, x22
    bl _dw_default
    ldr x3, [x24, #CO_AFF]
    bl _dw_aff
    stp x0, x1, [x25]
    str x2, [x25, #16]
    cbnz x0, 7f
21: mov x26, #OE_ABORT
3:  LA x0, l_notnull
    mov x1, x21
    mov x2, x22
    bl cat_col
    mov x1, x0
    mov x0, x26
    bl _dw_constraint
7:  add x22, x22, #1
    b 1b
8:  mov x0, #0
    LEAVE
90: mov x0, #1
    LEAVE

// int _dw_checks(wt, row, oe) — 0 ok, 1 skip (IGNORE); throws
FN _dw_checks
    ENTER
    mov x19, x0
    mov x20, x1
    mov x23, x2
    ldr x21, [x19, #WT_TB]
    ldr x24, [x21, #TB_CHECKS]
    cbz x24, 8f
    mov x0, x19
    mov x1, x20
    bl set_row
    mov x22, #0
1:  ldr x9, [x24, #L_N]
    cmp x22, x9
    b.hs 8f
    ldr x9, [x19, #WT_CHECKS]
    ldr x0, [x9, x22, lsl #3]
    bl _sql_truth
    cbnz x0, 7f                     // true or NULL: passes
    cmp x23, #OE_IGNORE
    b.eq 90f
    mov x26, x23
    cmp x26, #OE_REPLACE
    b.eq 2f
    cbnz x26, 3f
2:  mov x26, #OE_ABORT
3:  ldr x10, [x24, #L_DATA]
    ldr x10, [x10, x22, lsl #3]
    ldp x1, x2, [x10, #CK_NAME]
    cbnz x1, 4f
    ldp x1, x2, [x10, #CK_SPAN]
4:  LA x0, l_check
    bl cat
    mov x1, x0
    mov x0, x26
    bl _dw_constraint
7:  add x22, x22, #1
    b 1b
8:  mov x0, #0
    LEAVE
90: mov x0, #1
    LEAVE

// --------------------------------------------------------------------------
//  uniqueness
// --------------------------------------------------------------------------

// (found) _dw_rowid_taken(wt, rowid) — a row with this rowid exists
FN _dw_rowid_taken
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x19, #WT_TB]
    bl pager
    mov x1, x0
    ldr x0, [x19, #WT_CUR]
    ldr x2, [x21, #TB_ROOT]
    mov x3, #BT_TABLE
    bl _bt_cursor_init
    ldr x0, [x19, #WT_CUR]
    mov x1, x20
    bl _bt_seek_rowid
    mov x22, x1
    mov x23, x2
    bl bt_ok
    mov x0, #0
    cbnz x22, 9f
    mov x0, x23
9:  LEAVE

// bool _dw_ix_conflict(wt, wix, row, self_row, out) — another row holds the
// key of a UNIQUE index (WX_IX); out (ncol + 1 slots) = that row's identity
// (rowid / primary key). self_row: the row being changed (UPDATE) | 0
FN _dw_ix_conflict
    ENTER
    sub sp, sp, #32
    mov x19, x0
    mov x20, x1
    mov x21, x2
    stp x3, x4, [sp]
    ldr x22, [x20, #WX_IX]
    mov x0, x19
    mov x1, x20
    mov x2, x21
    bl wix_applies
    cbz x0, 80f
    mov x0, x19
    mov x1, x20
    mov x2, x21
    bl _dw_ixkey
    mov x23, x0                     // key slots
    mov x24, #0                     // a NULL in the key: never a conflict
1:  ldr x9, [x22, #IX_NKEY]
    cmp x24, x9
    b.hs 2f
    mov x9, #SLOT_SIZE
    madd x9, x24, x9, x23
    ldr x9, [x9]
    cbz x9, 80f
    add x24, x24, #1
    b 1b
2:  bl pager
    mov x1, x0
    ldr x0, [x19, #WT_ICUR]
    ldr x2, [x22, #IX_ROOT]
    mov x3, #BT_INDEX
    bl _bt_cursor_init
    ldr x0, [x19, #WT_ICUR]
    mov x1, x23
    ldr x2, [x22, #IX_NKEY]
    ldr x3, [x22, #IX_KI]
    bl _bt_seek_index
    mov x24, x1
    mov x25, x2
    bl bt_ok
    cbnz x24, 80f
    cbz x25, 80f
3:  // an entry with the same key: whose?
    ldr x0, [x19, #WT_ICUR]
    bl _bt_payload
    mov x24, x0
    mov x25, x1
    mov x0, x2
    bl bt_ok
    mov x0, x24                     // still the same key?
    mov x1, x25
    mov x2, x23
    ldr x3, [x22, #IX_NKEY]
    ldr x4, [x22, #IX_KI]
    bl _rec_compare
    mov x26, x0
    mov x0, x1
    bl bt_ok
    cbnz x26, 80f
    mov x0, x24
    mov x1, x25
    ldr x2, [x20, #WX_TMP]
    ldr x3, [x22, #IX_NFIELD]
    mov x4, #1
    bl _rec_decode
    mov x0, x1
    bl bt_ok
    // the identity: rowid (last field) or the pk columns
    ldr x0, [x19, #WT_NCOL]
    add x0, x0, #1
    bl _dw_row
    mov x26, x0
    ldr x27, [x19, #WT_TB]
    ldr x9, [x27, #TB_FLAGS]
    tst x9, #TBF_WITHOUT_ROWID
    b.ne 5f
    ldr x9, [x22, #IX_NFIELD]
    sub x9, x9, #1
    ldr x10, [x20, #WX_TMP]
    mov x11, #SLOT_SIZE
    madd x10, x9, x11, x10
    ldr x12, [x19, #WT_NCOL]
    madd x12, x12, x11, x26
    SCOPY x12, x10
    ldr x9, [sp]                    // self?
    cbz x9, 70f
    ldr x10, [x19, #WT_NCOL]
    mov x11, #SLOT_SIZE
    madd x9, x10, x11, x9
    ldr x9, [x9, #8]
    ldr x10, [x12, #8]
    cmp x9, x10
    b.ne 70f
    b 60f
5:  mov x24, #0                     // WITHOUT ROWID: fields → pk columns
51: ldr x9, [x22, #IX_NFIELD]
    cmp x24, x9
    b.hs 52f
    ldr x9, [x22, #IX_COLS]
    ldr x9, [x9, x24, lsl #3]
    tbnz x9, #63, 511f
    ldr x10, [x20, #WX_TMP]
    mov x11, #SLOT_SIZE
    madd x10, x24, x11, x10
    madd x12, x9, x11, x26
    SCOPY x12, x10
511: add x24, x24, #1
    b 51b
52: ldr x9, [sp]
    cbz x9, 70f
    mov x0, x19
    mov x1, x26
    mov x2, x9
    bl same_pk
    cbz x0, 70f
60: // our own entry: the next one may hold the key too (non-unique prefix)
    ldr x0, [x19, #WT_ICUR]
    bl _bt_next
    mov x24, x1
    bl bt_ok
    cbnz x24, 80f
    b 3b
70: ldr x1, [sp, #8]                // out
    cbz x1, 71f
    ldr x2, [x19, #WT_NCOL]
    add x2, x2, #1
    mov x0, x1
    mov x1, x26
    bl _dw_copy
71: mov x0, #1
    add sp, sp, #32
    LEAVE
80: mov x0, #0
    add sp, sp, #32
    LEAVE

// bool same_pk(wt, row1, row2) — WITHOUT ROWID: equal primary keys
same_pk:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    ldr x22, [x19, #WT_TB]
    ldr x23, [x22, #TB_PK]
    mov x24, #0
1:  ldr x9, [x22, #TB_NPK]
    cmp x24, x9
    b.hs 8f
    ldr x9, [x23, #IX_COLS]
    ldr x25, [x9, x24, lsl #3]
    ldr x9, [x23, #IX_COLLS]
    ldr x2, [x9, x24, lsl #3]
    mov x9, #SLOT_SIZE
    madd x0, x25, x9, x20
    madd x1, x25, x9, x21
    bl _sql_cmp
    cbnz x0, 9f
    add x24, x24, #1
    b 1b
8:  mov x0, #1
    LEAVE
9:  mov x0, #0
    LEAVE

    .globl _dw_unique_msg
_dw_unique_msg:
    b unique_msg
// cstr unique_msg(wt, ix | 0) — "t.a, t.b" (the rowid: the alias or rowid);
// an expression index: "index 'name'"
unique_msg:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x19, #WT_TB]
    cbnz x20, 1f
    ldr x22, [x21, #TB_IPK]         // the rowid
    tbnz x22, #63, 7f
    LA x0, l_unique
    mov x1, x21
    mov x2, x22
    bl cat_col
    LEAVE
7:  LA x0, l_unique
    ldp x1, x2, [x21, #TB_NAME]
    LA x3, l_dot
    bl _sql_msg
    LA x1, l_rowid
    mov x2, #5
    bl cat
    LEAVE
1:  mov x22, #0                     // an expression: the index name
2:  ldr x9, [x20, #IX_NKEY]
    cmp x22, x9
    b.hs 3f
    ldr x9, [x20, #IX_COLS]
    ldr x9, [x9, x22, lsl #3]
    tbnz x9, #63, 6f
    add x22, x22, #1
    b 2b
3:  LA x23, l_unique
    mov x22, #0
4:  ldr x9, [x20, #IX_NKEY]
    cmp x22, x9
    b.hs 5f
    ldr x9, [x20, #IX_COLS]
    ldr x2, [x9, x22, lsl #3]
    mov x0, x23
    mov x1, x21
    bl cat_col
    mov x23, x0
    add x22, x22, #1
    ldr x9, [x20, #IX_NKEY]
    cmp x22, x9
    b.hs 5f
    mov x0, x23
    LA x1, l_comma
    mov x2, #2
    bl cat
    mov x23, x0
    b 4b
5:  mov x0, x23
    LEAVE
6:  LA x0, l_unique
    LA x1, l_index1
    mov x2, #7
    bl cat
    ldp x1, x2, [x20, #IX_NAME]
    LA x3, l_index2
    bl _sql_msg
    LEAVE

// --------------------------------------------------------------------------
//  INSERT one row
// --------------------------------------------------------------------------

// UP* up_for(ups, ix | -1 rowid) — the upsert clause for a conflict on ix
// (a clause without a target matches any), 0 when none
up_for:
    cbz x0, 9f
    mov x9, #0
1:  ldr x10, [x0, #L_N]
    cmp x9, x10
    b.hs 8f
    ldr x11, [x0, #L_DATA]
    ldr x11, [x11, x9, lsl #3]
    add x9, x9, #1
    ldr x12, [x11, #UP_TARGET]
    cbz x12, 7f
    ldr x12, [x11, #UP_IX]
    cmp x12, x1
    b.ne 1b
7:  mov x0, x11
    ret
8:  mov x0, #0
9:  ret

// Frame of _dw_insert_row
.equ IR_OE, 0
.equ IR_UPS, 8
.equ IR_OTHER, 16                   // conflicting row's identity
.equ IR_AUTO, 24                    // the rowid was allocated here
.equ IR_FRAME, 32

// int _dw_insert_row(wt, row, oe, ups) — 0 written, 1 skipped, 2 upserted
FN _dw_insert_row
    ENTER
    sub sp, sp, #IR_FRAME
    mov x19, x0
    mov x20, x1
    str x2, [sp, #IR_OE]
    str x3, [sp, #IR_UPS]
    str xzr, [sp, #IR_AUTO]
    ldr x21, [x19, #WT_TB]
    ldr x22, [x19, #WT_NCOL]
    mov x9, #SLOT_SIZE
    madd x23, x22, x9, x20          // the rowid slot
    // BEFORE INSERT triggers see NEW (the rowid -1 when not given)
    mov x0, x19
    mov x1, #K_BEFORE
    mov x2, #K_INSERT
    mov x3, #0
    mov x4, x20
    bl _dw_fire
    cbnz x0, 90f
    // the rowid / INTEGER PRIMARY KEY
    ldr x9, [x21, #TB_FLAGS]
    tst x9, #TBF_WITHOUT_ROWID
    b.ne 10f
    ldr x9, [x23]
    cbz x9, 5f
    ldp x0, x1, [x23]
    ldr x2, [x23, #16]
    bl must_int
    cbz x0, 95f
    mov x9, #V_INT
    stp x9, x1, [x23]
    str xzr, [x23, #16]
    b 6f
5:  // a new rowid
    mov x0, x19
    bl _dw_new_rowid
    mov x9, #V_INT
    stp x9, x0, [x23]
    str xzr, [x23, #16]
    mov x9, #1
    str x9, [sp, #IR_AUTO]
6:  ldr x9, [x21, #TB_IPK]
    tbnz x9, #63, 10f
    mov x10, #SLOT_SIZE
    madd x9, x9, x10, x20
    SCOPY x9, x23
10: mov x0, x19
    mov x1, x20
    bl _dw_affinity
    mov x0, x19
    mov x1, x20
    mov x2, #0
    bl _dw_gen
    mov x0, x19
    mov x1, x20
    ldr x2, [sp, #IR_OE]
    bl _dw_notnull
    cbnz x0, 90f
    mov x0, x19
    mov x1, x20
    ldr x2, [sp, #IR_OE]
    bl _dw_checks
    cbnz x0, 90f
    // a DO NOTHING without a target: every uniqueness conflict is IGNORE
    ldr x9, [sp, #IR_UPS]
    cbz x9, 11f
    ldr x10, [x9, #L_N]
    cmp x10, #1
    b.ne 11f
    ldr x10, [x9, #L_DATA]
    ldr x10, [x10]
    ldr x11, [x10, #UP_TARGET]
    cbnz x11, 11f
    ldr x11, [x10, #UP_SET]
    cbnz x11, 11f
    mov x9, #OE_IGNORE
    str x9, [sp, #IR_OE]
    str xzr, [sp, #IR_UPS]
11: // the rowid's uniqueness
    ldr x9, [x21, #TB_FLAGS]
    tst x9, #TBF_WITHOUT_ROWID
    b.ne 20f
    ldr x9, [sp, #IR_AUTO]
    cbnz x9, 20f
    mov x0, x19
    ldr x1, [x23, #8]
    bl _dw_rowid_taken
    cbz x0, 20f
    ldr x0, [sp, #IR_UPS]
    mov x1, #-1
    bl up_for
    cbz x0, 12f
    mov x3, x0
    mov x0, x19
    mov x1, x20
    mov x2, x20                     // the identity: our rowid
    bl do_upsert
    b 91f
12: ldr x24, [sp, #IR_OE]
    cbnz x24, 13f
    ldr x24, [x21, #TB_PKOE]
    cbnz x24, 13f
    mov x24, #OE_ABORT
13: cmp x24, #OE_IGNORE
    b.eq 90f
    cmp x24, #OE_REPLACE
    b.ne 14f
    ldr x0, [x19, #WT_NCOL]         // REPLACE: delete the other row
    add x0, x0, #1
    bl _dw_row
    mov x25, x0
    mov x0, x19
    mov x1, x20
    mov x2, x25
    bl _dw_load
    cbz x0, 20f
    mov x0, x19
    mov x1, x25
    mov x2, #1
    bl _dw_delete_row
    b 20f
14: mov x0, x19
    mov x1, #0
    bl unique_msg
    mov x1, x0
    mov x0, x24
    bl _dw_constraint
20: // WITHOUT ROWID: the primary key; then every UNIQUE index
    ldr x9, [x21, #TB_FLAGS]
    tst x9, #TBF_WITHOUT_ROWID
    b.eq 30f
    mov x0, #WX_SIZE                // a WIX for the table's own key
    bl _sql_alloc
    mov x25, x0
    ldr x9, [x21, #TB_PK]
    str x9, [x25, #WX_IX]
    mov x0, x19
    mov x1, x25
    bl wix_setup
    mov x0, x19
    mov x1, x25
    mov x2, x20
    ldr x3, [sp, #IR_OE]
    ldr x4, [sp, #IR_UPS]
    bl ix_unique
    cmp x0, #1
    b.eq 90f
    cmp x0, #2
    b.eq 91f
30: mov x26, #0
31: ldr x9, [x19, #WT_NIX]
    cmp x26, x9
    b.hs 40f
    ldr x9, [x19, #WT_IXS]
    mov x10, #WX_SIZE
    madd x25, x26, x10, x9
    add x26, x26, #1
    ldr x9, [x25, #WX_IX]
    ldr x10, [x9, #IX_UNIQUE]
    cbz x10, 31b
    mov x0, x19
    mov x1, x25
    mov x2, x20
    ldr x3, [sp, #IR_OE]
    ldr x4, [sp, #IR_UPS]
    bl ix_unique
    cmp x0, #1
    b.eq 90f
    cmp x0, #2
    b.eq 91f
    cmp x0, #3                      // REPLACE deleted a row: check again
    b.ne 31b
    sub x26, x26, #1
    b 31b
40: // foreign keys (child side), then the write
    mov x0, x19
    mov x1, #0
    mov x2, x20
    bl _dw_fk_row
    mov x0, x19
    mov x1, x20
    bl _dw_raw_insert
    LDQ x9, SQT_DW_TCHG
    add x9, x9, #1
    STQ x9, SQT_DW_TCHG, x10
    LDQ x9, SQT_DW_DEPTH
    cbnz x9, 41f
    LDQ x9, SQT_DW_NCHG
    add x9, x9, #1
    STQ x9, SQT_DW_NCHG, x10
41: LDQ x9, SQT_DB                 // last_insert_rowid
    ldr x10, [x21, #TB_FLAGS]
    tst x10, #TBF_WITHOUT_ROWID
    b.ne 42f
    ldr x10, [x23, #8]
    str x10, [x9, #DB_LASTID]
    ldr x10, [x21, #TB_FLAGS]
    tst x10, #TBF_AUTOINC
    b.eq 42f
    mov x0, x19
    ldr x1, [x23, #8]
    bl _dw_autoinc_note
42: mov x0, x19                     // parents of this row's key: children
    mov x1, #0                      // that were orphans are no longer
    mov x2, x20
    bl _dw_fk_parent
    mov x0, x19
    mov x1, #K_AFTER
    mov x2, #K_INSERT
    mov x3, #0
    mov x4, x20
    bl _dw_fire
    mov x0, x19
    mov x1, x20
    bl _dw_returning
    mov x0, #0
    add sp, sp, #IR_FRAME
    LEAVE
90: mov x0, #1
    add sp, sp, #IR_FRAME
    LEAVE
91: add sp, sp, #IR_FRAME           // x0 from do_upsert: 1 skipped, 2 upserted
    LEAVE
95: bl mismatch

// int ix_unique(wt, wix, row, oe, ups) — 0 no conflict, 1 skip the row,
// 2 upserted, 3 REPLACE deleted the conflicting row
ix_unique:
    ENTER
    sub sp, sp, #16
    mov x19, x0
    mov x20, x1
    mov x21, x2
    stp x3, x4, [sp]
    ldr x0, [x19, #WT_NCOL]
    add x0, x0, #1
    bl _dw_row
    mov x23, x0
    mov x0, x19
    mov x1, x20
    mov x2, x21
    mov x3, #0
    mov x4, x23
    bl _dw_ix_conflict
    cbz x0, 80f
    ldr x24, [x20, #WX_IX]
    ldr x0, [sp, #8]
    mov x1, x24
    bl up_for
    cbz x0, 1f
    mov x3, x0
    mov x0, x19
    mov x1, x21
    mov x2, x23
    bl do_upsert
    cmp x0, #1
    b.eq 81f
    mov x0, #2
    add sp, sp, #16
    LEAVE
1:  ldr x25, [sp]
    cbnz x25, 2f
    ldr x25, [x24, #IX_OE]
    cbnz x25, 2f
    mov x25, #OE_ABORT
2:  cmp x25, #OE_IGNORE
    b.eq 81f
    cmp x25, #OE_REPLACE
    b.ne 3f
    ldr x0, [x19, #WT_NCOL]
    add x0, x0, #1
    bl _dw_row
    mov x26, x0
    mov x0, x19
    mov x1, x23
    mov x2, x26
    bl _dw_load
    cbz x0, 80f
    mov x0, x19
    mov x1, x26
    mov x2, #1
    bl _dw_delete_row
    mov x0, #3
    add sp, sp, #16
    LEAVE
3:  mov x0, x19
    mov x1, x24
    ldr x9, [x24, #IX_ORIGIN]       // a WITHOUT ROWID key: the pk columns
    bl unique_msg
    mov x1, x0
    mov x0, x25
    bl _dw_constraint
80: mov x0, #0
    add sp, sp, #16
    LEAVE
81: mov x0, #1
    add sp, sp, #16
    LEAVE

// int do_upsert(wt, new_row, other_identity, up) — 1 skipped, 2 updated
do_upsert:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    ldr x9, [x22, #UP_SET]
    cbz x9, 81f                     // DO NOTHING
    ldr x0, [x19, #WT_NCOL]
    add x0, x0, #1
    bl _dw_row
    mov x23, x0                     // the existing row
    mov x0, x19
    mov x1, x21
    mov x2, x23
    bl _dw_load
    cbz x0, 81f
    ldr x24, [x22, #UP_SEL]         // its sources: target, excluded
    ldr x9, [x24, #SL_FROM]
    ldr x9, [x9, #L_DATA]
    ldr x10, [x9]
    str x23, [x10, #SR_ROW]
    ldr x10, [x9, #8]
    str x20, [x10, #SR_ROW]
    ldr x0, [x22, #UP_WHERE]
    cbz x0, 1f
    bl _sql_truth
    cmp x0, #1
    b.ne 81f
1:  ldr x0, [x19, #WT_NCOL]
    add x0, x0, #1
    bl _dw_row
    mov x25, x0                     // the new values
    ldr x2, [x19, #WT_NCOL]
    add x2, x2, #1
    mov x0, x25
    mov x1, x23
    bl _dw_copy
    ldr x0, [x22, #UP_SET]
    mov x1, x25
    mov x2, x19
    bl _dw_apply_set
    LDQ x26, SQT_DW_SETCOLS            // (UPDATE OF triggers see the SET list)
    ldr x9, [x22, #UP_SET]
    STQ x9, SQT_DW_SETCOLS, x10
    mov x0, x19
    mov x1, x23
    mov x2, x25
    mov x3, #0
    bl _dw_update_row
    STQ x26, SQT_DW_SETCOLS, x10
    cbnz x0, 81f
    mov x0, #2
    LEAVE
81: mov x0, #1
    LEAVE

// void _dw_apply_set(set LIST, row, wt) — evaluate every SET expression
// (all of them first, against the current sources), then assign
FN _dw_apply_set
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    ldr x0, [x19, #L_N]
    bl _dw_row
    mov x22, x0
    mov x23, #0
1:  ldr x9, [x19, #L_N]
    cmp x23, x9
    b.hs 2f
    ldr x10, [x19, #L_DATA]
    ldr x10, [x10, x23, lsl #3]
    ldr x0, [x10, #US_EXPR]
    bl _sql_eval
    mov x9, #SLOT_SIZE
    madd x9, x23, x9, x22
    stp x0, x1, [x9]
    str x2, [x9, #16]
    mov x0, x9
    bl _sql_persist
    add x23, x23, #1
    b 1b
2:  mov x23, #0
3:  ldr x9, [x19, #L_N]
    cmp x23, x9
    b.hs 9f
    ldr x10, [x19, #L_DATA]
    ldr x10, [x10, x23, lsl #3]
    ldr x24, [x10, #US_COL]
    mov x9, #SLOT_SIZE
    madd x1, x23, x9, x22
    mov x0, x21
    mov x2, x24
    mov x3, x20
    bl _dw_set_col
    add x23, x23, #1
    b 3b
9:  LEAVE

// void _dw_set_col(wt, slot*, col, row) — leaf-ish: row[col] = value; the
// rowid (col = ncol) and its alias are kept equal
FN _dw_set_col
    ldr x9, [x0, #WT_NCOL]
    ldr x10, [x0, #WT_TB]
    ldr x10, [x10, #TB_IPK]
    cmn x2, #1
    csel x2, x9, x2, eq
    mov x11, #SLOT_SIZE
    madd x12, x2, x11, x3
    ldp x13, x14, [x1]
    ldr x15, [x1, #16]
    stp x13, x14, [x12]
    str x15, [x12, #16]
    cmp x2, x9                      // the rowid → the alias too
    b.ne 1f
    tbnz x10, #63, 9f
    madd x12, x10, x11, x3
    stp x13, x14, [x12]
    str x15, [x12, #16]
    ret
1:  cmp x2, x10                     // the alias → the rowid too
    b.ne 9f
    madd x12, x9, x11, x3
    stp x13, x14, [x12]
    str x15, [x12, #16]
9:  ret

// rowid _dw_new_rowid(wt) — max + 1 (AUTOINCREMENT: also above the
// sqlite_sequence value)
FN _dw_new_rowid
    ENTER
    mov x19, x0
    ldr x21, [x19, #WT_TB]
    bl pager
    mov x1, x0
    ldr x0, [x19, #WT_CUR]
    ldr x2, [x21, #TB_ROOT]
    mov x3, #BT_TABLE
    bl _bt_cursor_init
    ldr x9, [x21, #TB_FLAGS]
    tst x9, #TBF_AUTOINC
    b.ne 5f
    ldr x0, [x19, #WT_CUR]
    bl _bt_new_rowid
    mov x20, x0
    mov x0, x1
    bl bt_ok
    mov x0, x20
    LEAVE
5:  ldr x0, [x19, #WT_CUR]          // AUTOINCREMENT: max(largest, seq) + 1
    bl _bt_last
    mov x20, x1
    bl bt_ok
    mov x22, #0
    cbnz x20, 6f
    ldr x9, [x19, #WT_CUR]
    ldr x22, [x9, #CUR_ROWID]
6:  mov x0, x19
    bl _dw_autoinc_get
    cmp x0, x22
    csel x22, x0, x22, gt
    mov x9, #0x7fffffffffffffff
    cmp x22, x9
    b.eq 9f
    add x0, x22, #1
    str x0, [x19, #WT_SEQ]          // the register moves on (even when the
    LEAVE                           // row is not inserted after all)
9:  mov x0, #OE_ABORT
    STQ x0, SQT_DW_OE, x9
    mov x0, #SQ_FULL
    LA x1, l_full
    bl _sql_throw_code

// --------------------------------------------------------------------------
//  UPDATE one row
// --------------------------------------------------------------------------

// int _dw_update_row(wt, old, new, oe) — 0 written, 1 skipped
FN _dw_update_row
    ENTER
    sub sp, sp, #16
    mov x19, x0
    mov x20, x1
    mov x21, x2
    str x3, [sp]
    ldr x22, [x19, #WT_TB]
    ldr x9, [x19, #WT_NCOL]
    mov x10, #SLOT_SIZE
    madd x23, x9, x10, x21          // new rowid slot
    madd x24, x9, x10, x20          // old rowid slot
    mov x0, x19
    mov x1, #K_BEFORE
    mov x2, #K_UPDATE
    mov x3, x20
    mov x4, x21
    bl _dw_fire
    cbnz x0, 90f
    ldr x9, [x22, #TB_FLAGS]
    tst x9, #TBF_WITHOUT_ROWID
    b.ne 10f
    ldp x0, x1, [x23]               // the rowid must be an integer
    ldr x2, [x23, #16]
    cbz x0, 95f
    bl must_int
    cbz x0, 95f
    mov x9, #V_INT
    stp x9, x1, [x23]
    str xzr, [x23, #16]
    ldr x9, [x22, #TB_IPK]
    tbnz x9, #63, 10f
    mov x10, #SLOT_SIZE
    madd x9, x9, x10, x21
    SCOPY x9, x23
10: mov x0, x19
    mov x1, x21
    bl _dw_affinity
    mov x0, x19
    mov x1, x21
    mov x2, #0
    bl _dw_gen
    mov x0, x19
    mov x1, x21
    ldr x2, [sp]
    bl _dw_notnull
    cbnz x0, 90f
    mov x0, x19
    mov x1, x21
    ldr x2, [sp]
    bl _dw_checks
    cbnz x0, 90f
    // a changed rowid must be free
    ldr x9, [x22, #TB_FLAGS]
    tst x9, #TBF_WITHOUT_ROWID
    b.ne 20f
    ldr x9, [x23, #8]
    ldr x10, [x24, #8]
    cmp x9, x10
    b.eq 30f
    mov x0, x19
    ldr x1, [x23, #8]
    bl _dw_rowid_taken
    cbz x0, 30f
    ldr x25, [sp]
    cbnz x25, 12f
    ldr x25, [x22, #TB_PKOE]
    cbnz x25, 12f
    mov x25, #OE_ABORT
12: cmp x25, #OE_IGNORE
    b.eq 90f
    cmp x25, #OE_REPLACE
    b.ne 14f
    ldr x0, [x19, #WT_NCOL]
    add x0, x0, #1
    bl _dw_row
    mov x26, x0
    mov x0, x19
    mov x1, x21
    mov x2, x26
    bl _dw_load
    cbz x0, 30f
    mov x0, x19
    mov x1, x26
    mov x2, #1
    bl _dw_delete_row
    b 30f
14: mov x0, x19
    mov x1, #0
    bl unique_msg
    mov x1, x0
    mov x0, x25
    bl _dw_constraint
20: mov x0, #WX_SIZE                // WITHOUT ROWID: the primary key
    bl _sql_alloc
    mov x25, x0
    ldr x9, [x22, #TB_PK]
    str x9, [x25, #WX_IX]
    mov x0, x19
    mov x1, x25
    bl wix_setup
    mov x0, x19
    mov x1, x25
    mov x2, x21
    mov x3, x20
    ldr x4, [sp]
    bl upd_unique
    cmp x0, #1
    b.eq 90f
30: mov x26, #0
31: ldr x9, [x19, #WT_NIX]
    cmp x26, x9
    b.hs 40f
    ldr x9, [x19, #WT_IXS]
    mov x10, #WX_SIZE
    madd x25, x26, x10, x9
    add x26, x26, #1
    ldr x9, [x25, #WX_IX]
    ldr x10, [x9, #IX_UNIQUE]
    cbz x10, 31b
    mov x0, x19
    mov x1, x25
    mov x2, x21
    mov x3, x20
    ldr x4, [sp]
    bl upd_unique
    cmp x0, #1
    b.eq 90f
    cmp x0, #3
    b.ne 31b
    sub x26, x26, #1
    b 31b
40: mov x0, x19                     // foreign keys: this row as a child
    mov x1, x20
    mov x2, x21
    bl _dw_fk_row
    mov x0, x19
    mov x1, x20
    bl _dw_raw_delete
    mov x0, x19
    mov x1, x21
    bl _dw_raw_insert
    mov x0, x19                     // ... and as a parent (actions, after
    mov x1, x20                     // the write, as SQLite's action triggers)
    mov x2, x21
    bl _dw_fk_parent
    LDQ x9, SQT_DW_TCHG
    add x9, x9, #1
    STQ x9, SQT_DW_TCHG, x10
    LDQ x9, SQT_DW_DEPTH
    cbnz x9, 41f
    LDQ x9, SQT_DW_NCHG
    add x9, x9, #1
    STQ x9, SQT_DW_NCHG, x10
41: mov x0, x19
    mov x1, #K_AFTER
    mov x2, #K_UPDATE
    mov x3, x20
    mov x4, x21
    bl _dw_fire
    mov x0, x19
    mov x1, x21
    bl _dw_returning
    mov x0, #0
    add sp, sp, #16
    LEAVE
90: mov x0, #1
    add sp, sp, #16
    LEAVE
95: bl mismatch

// int upd_unique(wt, wix, new, old, oe) — 0 ok, 1 skip, 3 REPLACE deleted
upd_unique:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x27, x4
    ldr x0, [x19, #WT_NCOL]
    add x0, x0, #1
    bl _dw_row
    mov x23, x0
    mov x0, x19
    mov x1, x20
    mov x2, x21
    mov x3, x22
    mov x4, x23
    bl _dw_ix_conflict
    cbz x0, 80f
    ldr x24, [x20, #WX_IX]
    mov x25, x27
    cbnz x25, 2f
    ldr x25, [x24, #IX_OE]
    cbnz x25, 2f
    mov x25, #OE_ABORT
2:  cmp x25, #OE_IGNORE
    b.eq 81f
    cmp x25, #OE_REPLACE
    b.ne 3f
    ldr x0, [x19, #WT_NCOL]
    add x0, x0, #1
    bl _dw_row
    mov x26, x0
    mov x0, x19
    mov x1, x23
    mov x2, x26
    bl _dw_load
    cbz x0, 80f
    mov x0, x19
    mov x1, x26
    mov x2, #1
    bl _dw_delete_row
    mov x0, #3
    LEAVE
3:  mov x0, x19
    mov x1, x24
    bl unique_msg
    mov x1, x0
    mov x0, x25
    bl _dw_constraint
80: mov x0, #0
    LEAVE
81: mov x0, #1
    LEAVE

// --------------------------------------------------------------------------
//  DELETE one row
// --------------------------------------------------------------------------

// void _dw_delete_row(wt, old, flags) — flags 1: deleted by REPLACE (no
// change counted; triggers only with recursive_triggers)
FN _dw_delete_row
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    cbz x21, 1f
    LDQ x9, SQT_DB
    ldr x9, [x9, #DB_RECTRIG]
    cbz x9, 2f
1:  mov x0, x19
    mov x1, #K_BEFORE
    mov x2, #K_DELETE
    mov x3, x20
    mov x4, #0
    bl _dw_fire
    cbnz x0, 9f
2:  mov x0, x19                     // foreign keys: as a child; the
    mov x1, x20                     // write; as a parent (actions)
    mov x2, #0
    bl _dw_fk_row
    mov x0, x19
    mov x1, x20
    bl _dw_raw_delete
    mov x0, x19
    mov x1, x20
    mov x2, #0
    bl _dw_fk_parent
    cbnz x21, 3f
    LDQ x9, SQT_DW_TCHG
    add x9, x9, #1
    STQ x9, SQT_DW_TCHG, x10
    LDQ x9, SQT_DW_DEPTH
    cbnz x9, 3f
    LDQ x9, SQT_DW_NCHG
    add x9, x9, #1
    STQ x9, SQT_DW_NCHG, x10
3:  cbz x21, 4f
    LDQ x9, SQT_DB
    ldr x9, [x9, #DB_RECTRIG]
    cbz x9, 9f
4:  mov x0, x19
    mov x1, #K_AFTER
    mov x2, #K_DELETE
    mov x3, x20
    mov x4, #0
    bl _dw_fire
    cbnz x21, 9f
    mov x0, x19
    mov x1, x20
    bl _dw_returning
9:  LEAVE

// void _dw_returning(wt, row) — one RETURNING row (the statement's own
// target only)
FN _dw_returning
    ENTER
    LDQ x9, SQT_DW_DEPTH
    cbnz x9, 9f
    LDQ x19, SQT_DW_RSEL
    cbz x19, 9f
    ldr x9, [x19, #SL_FROM]
    ldr x9, [x9, #L_DATA]
    ldr x9, [x9]
    ldr x10, [x9, #SR_TAB]
    ldr x11, [x0, #WT_TB]
    cmp x10, x11
    b.ne 9f
    str x1, [x9, #SR_ROW]
    LDQ x0, SQT_DW_RET
    bl _rs_push
    mov x20, x0
    ldr x21, [x19, #SL_COLS]
    mov x22, #0
1:  ldr x9, [x19, #SL_NCOL]
    cmp x22, x9
    b.hs 9f
    ldr x10, [x21, #L_DATA]
    ldr x10, [x10, x22, lsl #3]
    ldr x0, [x10, #RC_EXPR]
    bl _sql_eval
    mov x9, #SLOT_SIZE
    madd x9, x22, x9, x20
    stp x0, x1, [x9]
    str x2, [x9, #16]
    mov x0, x9
    bl _sql_persist
    add x22, x22, #1
    b 1b
9:  LEAVE

// --------------------------------------------------------------------------
//  statements
// --------------------------------------------------------------------------

// TB* _dw_target(ws) — the table the statement writes (errors as SQLite)
FN _dw_target
    ENTER
    mov x19, x0
    ldp x0, x1, [x19, #WS_NAME]
    bl _sql_find_table
    cbz x0, 90f
    mov x20, x0
    ldr x9, [x20, #TB_FLAGS]
    tst x9, #TBF_VIEW
    b.ne 91f
    ldp x0, x1, [x20, #TB_NAME]     // sqlite_schema, sqlite_* (not sqlite_sequence)
    cmp x1, #7
    b.lo 8f
    LA x2, l_sqlite_
    mov x9, #0
1:  cmp x9, #6
    b.hs 3f
    ldrb w10, [x0, x9]
    ldrb w11, [x2, x9]
    orr w10, w10, #0x20
    cmp w10, w11
    b.ne 8f
    add x9, x9, #1
    b 1b
3:  ldrb w10, [x0, #6]
    cmp w10, #'_'
    b.ne 8f
2:  LA x2, l_seqname
    bl _sqlw_name_eq_cstr
    cbnz x0, 8f
    ldp x1, x2, [x20, #TB_NAME]
    ldr x9, [x20, #TB_ROOT]
    cmp x9, #1
    b.ne 4f
    LA x1, l_mastername
    mov x2, #13
4:  LA x0, l_master
    LA x3, l_master2
    bl _sql_msg
    bl _sql_throw
8:  mov x0, x20
    LEAVE
90: ldp x1, x2, [x19, #WS_NAME]
    LA x0, l_nosuchtab
    bl cat
    bl _sql_throw
91: ldp x1, x2, [x20, #TB_NAME]
    LA x0, l_view1
    LA x3, l_view2
    bl _sql_msg
    bl _sql_throw

// void persist_rs(rs) — copy every TEXT / BLOB out of the page cache
persist_rs:
    ENTER
    mov x19, x0
    cbz x19, 9f
    mov x20, #0
1:  ldr x9, [x19, #RS_N]
    cmp x20, x9
    b.hs 9f
    ldr x10, [x19, #RS_ROWS]
    ldr x21, [x10, x20, lsl #3]
    mov x22, #0
2:  ldr x9, [x19, #RS_NCOL]
    cmp x22, x9
    b.hs 3f
    mov x9, #SLOT_SIZE
    madd x0, x22, x9, x21
    bl _sql_persist
    add x22, x22, #1
    b 2b
3:  add x20, x20, #1
    b 1b
9:  LEAVE

// Frame of _dw_insert
.equ IN_MAP, 0                      // slot of each column in a source row, -1
.equ IN_NV, 8                       // values per source row
.equ IN_RS, 16
.equ IN_FRAME, 32

// ROWSET* _dw_insert(ws) — the RETURNING rows (or 0)
FN _dw_insert
    ENTER
    sub sp, sp, #IN_FRAME
    mov x19, x0
    ldr x9, [x19, #WS_OR]
    STQ x9, SQT_DW_CUROE, x10
    bl _dw_target
    mov x20, x0
    bl _dw_wt
    mov x21, x0
    ldr x20, [x21, #WT_TB]
    ldr x22, [x21, #WT_NCOL]
    add x0, x22, #1                 // the column map
    lsl x0, x0, #3
    bl _sql_alloc
    str x0, [sp, #IN_MAP]
    mov x23, x0
    mov x9, #0
    mov x10, #-1
1:  cmp x9, x22
    b.hi 2f
    str x10, [x23, x9, lsl #3]
    add x9, x9, #1
    b 1b
2:  ldr x24, [x19, #WS_COLS]
    cbz x24, 10f
    mov x25, #0                     // (column, ...): each name
3:  ldr x9, [x24, #L_N]
    cmp x25, x9
    b.hs 8f
    ldr x10, [x24, #L_DATA]
    ldr x26, [x10, x25, lsl #3]     // TK*
    mov x0, x20
    ldp x1, x2, [x26, #TK_PTR]
    bl _sql_tb_col
    tbz x0, #63, 5f
    ldr x9, [x20, #TB_FLAGS]        // rowid / oid / _rowid_
    tst x9, #TBF_WITHOUT_ROWID
    b.ne 91f
    ldp x0, x1, [x26, #TK_PTR]
    bl is_rowid_name
    cbz x0, 91f
    mov x0, x22
    b 6f
5:  mov x27, x0
    mov x0, x20
    mov x1, x27
    bl col_at
    ldr x9, [x0, #CO_FLAGS]
    tst x9, #COF_GEN
    b.ne 92f
    mov x0, x27
    ldr x9, [x20, #TB_IPK]
    cmp x9, x0
    b.ne 6f
    str x25, [x23, x22, lsl #3]     // the alias feeds the rowid
6:  str x25, [x23, x0, lsl #3]
    add x25, x25, #1
    b 3b
8:  str x25, [sp, #IN_NV]
    b 20f
10: mov x25, #0                     // no column list: every stored column
    mov x26, #0
11: cmp x26, x22
    b.hs 12f
    mov x0, x20
    mov x1, x26
    bl col_at
    ldr x9, [x0, #CO_FLAGS]
    tst x9, #COF_GEN
    b.ne 111f
    str x25, [x23, x26, lsl #3]
    ldr x9, [x20, #TB_IPK]
    cmp x9, x26
    b.ne 110f
    str x25, [x23, x22, lsl #3]
110: add x25, x25, #1
111: add x26, x26, #1
    b 11b
12: str x25, [sp, #IN_NV]
20: // the source rows
    ldr x9, [x19, #WS_FLAGS]
    tst x9, #WSF_DEFAULTV
    b.eq 21f
    mov x0, #0                      // DEFAULT VALUES: one empty row, all defaults
    bl _rs_new
    mov x24, x0
    bl _rs_push
    mov x9, #-1
    mov x10, #0
201: cmp x10, x22
    b.hi 202f
    str x9, [x23, x10, lsl #3]
    add x10, x10, #1
    b 201b
202: b 30f
21: ldr x24, [x19, #WS_SEL]
    ldr x9, [x24, #SL_WITH]
    cbnz x9, 22f
    ldr x9, [x19, #WS_WITH]
    str x9, [x24, #SL_WITH]
22: mov x0, x24
    LDQ x1, SQT_DW_OUTER
    bl _sql_resolve_in
    ldr x9, [x24, #SL_NCOL]
    ldr x10, [sp, #IN_NV]
    cmp x9, x10
    b.ne 93f
    mov x0, x24
    bl _sql_run
    mov x24, x0
    bl persist_rs
30: str x24, [sp, #IN_RS]
    // upsert clauses: their targets and expressions
    ldr x0, [x19, #WS_UPSERT]
    cbz x0, 31f
    mov x1, x21
    mov x2, x19
    bl _dw_upsert_setup
31: mov x9, #1                      // (errors from here on: run time)
    STQ x9, SQT_DW_ROWS_DONE, x10
    mov x25, #0                     // each row
32: ldr x24, [sp, #IN_RS]
    ldr x9, [x24, #RS_N]
    cmp x25, x9
    b.hs 80f
    ldr x10, [x24, #RS_ROWS]
    ldr x26, [x10, x25, lsl #3]
    add x25, x25, #1
    add x0, x22, #1
    bl _dw_row
    mov x27, x0
    mov x28, #0
33: cmp x28, x22
    b.hi 36f
    ldr x23, [sp, #IN_MAP]
    ldr x9, [x23, x28, lsl #3]
    tbnz x9, #63, 34f
    mov x10, #SLOT_SIZE
    madd x9, x9, x10, x26
    madd x11, x28, x10, x27
    SCOPY x11, x9
    b 35f
34: cmp x28, x22                    // the rowid: NULL (allocated)
    b.eq 35f
    mov x0, x21
    mov x1, x28
    bl _dw_default
    mov x9, #SLOT_SIZE
    madd x9, x28, x9, x27
    stp x0, x1, [x9]
    str x2, [x9, #16]
35: add x28, x28, #1
    b 33b
36: mov x0, x21
    mov x1, x27
    ldr x2, [x19, #WS_OR]
    ldr x3, [x19, #WS_UPSERT]
    bl _dw_insert_row
    b 32b
80: LDQ x0, SQT_DW_RET
    add sp, sp, #IN_FRAME
    LEAVE
91: ldp x1, x2, [x20, #TB_NAME]     // table t has no column named x
    LA x0, l_nocol1
    LA x3, l_nocol2
    bl _sql_msg
    ldp x1, x2, [x26, #TK_PTR]
    bl cat
    bl _sql_throw
92: ldp x1, x2, [x26, #TK_PTR]
    LA x0, l_genins
    LA x3, l_q
    bl _sql_msg
    bl _sql_throw
93: ldr x10, [x19, #WS_COLS]
    cbnz x10, 94f
    mov x0, #0                      // table t has N columns but M values were supplied
    mov x9, #0
931: cmp x9, x22
    b.hs 932f
    ldr x10, [x20, #TB_COLS]
    mov x11, #CO_SIZE
    madd x10, x9, x11, x10
    ldr x10, [x10, #CO_FLAGS]
    tst x10, #COF_HIDDEN
    cinc x0, x0, eq
    add x9, x9, #1
    b 931b
932: mov x25, x0
    ldp x1, x2, [x20, #TB_NAME]
    LA x0, l_nocol1
    LA x3, l_ncols1
    bl _sql_msg
    mov x26, x0
    mov x0, x25
    bl _sql_int_text
    mov x2, x1
    mov x1, x0
    mov x0, x26
    LA x3, l_ncols2
    bl _sql_msg
    mov x26, x0
    ldr x0, [x24, #SL_NCOL]
    bl _sql_int_text
    mov x2, x1
    mov x1, x0
    mov x0, x26
    LA x3, l_ncols3
    bl _sql_msg
    bl _sql_throw
94: ldr x0, [x24, #SL_NCOL]         // M values for N columns
    bl _sql_int_text
    mov x2, x1
    mov x1, x0
    LA x0, l_empty
    LA x3, l_nvals1
    bl _sql_msg
    mov x26, x0
    ldr x0, [sp, #IN_NV]
    bl _sql_int_text
    mov x2, x1
    mov x1, x0
    mov x0, x26
    LA x3, l_nvals2
    bl _sql_msg
    bl _sql_throw

SECTION_TEXT

// void _dw_upsert_setup(ups LIST, wt, ws) — per clause: UP_IX (the target
// index, -1 = the rowid, 0 = none given), UP_SEL (target + excluded), the
// SET columns and expressions resolved
FN _dw_upsert_setup
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, #0
1:  ldr x9, [x19, #L_N]
    cmp x22, x9
    b.hs 9f
    ldr x10, [x19, #L_DATA]
    ldr x23, [x10, x22, lsl #3]     // UP*
    add x22, x22, #1
    // FROM [t AS alias, t AS excluded (qualified only)]
    ldr x24, [x20, #WT_TB]
    ldp x0, x1, [x24, #TB_NAME]
    ldp x2, x3, [x21, #WS_ALIAS]
    cbnz x2, 2f
    mov x2, x0
    mov x3, x1
2:  mov x4, #0
    bl _dw_src
    mov x1, x0
    mov x0, #0
    bl _list_push
    mov x25, x0
    ldp x0, x1, [x24, #TB_NAME]
    LA x2, l_upsert2
    mov x3, #8
    mov x4, #1
    bl _dw_src
    mov x1, x0
    mov x0, x25
    bl _list_push
    mov x1, #0
    bl _dw_sel
    mov x25, x0
    str x25, [x23, #UP_SEL]
    LDQ x1, SQT_DW_OUTER
    bl _sql_resolve_in
    // the target: a set of columns → the rowid or a UNIQUE index
    ldr x0, [x23, #UP_TARGET]
    cbz x0, 5f
    mov x1, x20
    bl up_target
    str x0, [x23, #UP_IX]
5:  ldr x26, [x23, #UP_SET]
    cbz x26, 1b
    mov x27, #0
6:  ldr x9, [x26, #L_N]
    cmp x27, x9
    b.hs 7f
    ldr x10, [x26, #L_DATA]
    ldr x28, [x10, x27, lsl #3]
    add x27, x27, #1
    mov x0, x20
    mov x1, x28
    bl _dw_set_target
    ldr x0, [x28, #US_EXPR]
    mov x1, x25
    bl _sql_resolve_expr
    b 6b
7:  ldr x0, [x23, #UP_WHERE]
    cbz x0, 1b
    mov x1, x25
    bl _sql_resolve_expr
    b 1b
9:  LEAVE

// void _dw_set_target(wt, us) — US_COL from US_NAME (errors as SQLite)
FN _dw_set_target
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x19, #WT_TB]
    mov x0, x21
    ldp x1, x2, [x20, #US_NAME]
    bl _sql_tb_col
    tbz x0, #63, 2f
    ldr x9, [x21, #TB_FLAGS]
    tst x9, #TBF_WITHOUT_ROWID
    b.ne 90f
    ldp x0, x1, [x20, #US_NAME]
    bl is_rowid_name
    cbz x0, 90f
    mov x0, #-1
    b 8f
2:  mov x22, x0
    mov x0, x21
    mov x1, x22
    bl col_at
    ldr x9, [x0, #CO_FLAGS]
    tst x9, #COF_GEN
    b.ne 91f
    mov x0, x22
8:  str x0, [x20, #US_COL]
    LEAVE
90: ldp x1, x2, [x20, #US_NAME]
    LA x0, l_nosuchcol
    bl cat
    bl _sql_throw
91: ldp x1, x2, [x20, #US_NAME]
    LA x0, l_genupd
    LA x3, l_q
    bl _sql_msg
    bl _sql_throw

// IX* | -1 up_target(target OT LIST, wt) — the constraint an ON CONFLICT
// target names: the rowid alias, or a UNIQUE index (WITHOUT ROWID: TB_PK
// too) on exactly those columns
up_target:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x20, #WT_TB]
    ldr x0, [x21, #TB_NCOL]         // columns named (bytes)
    add x0, x0, #1
    bl _sql_alloc
    mov x22, x0
    mov x23, #0
    mov x24, #0                     // distinct columns
1:  ldr x9, [x19, #L_N]
    cmp x23, x9
    b.hs 3f
    ldr x10, [x19, #L_DATA]
    ldr x10, [x10, x23, lsl #3]
    ldr x10, [x10, #OT_EXPR]
    add x23, x23, #1
    ldr x9, [x10, #E_OP]
    cmp x9, #OP_COLLATE
    b.ne 11f
    ldr x10, [x10, #E_L]
    ldr x9, [x10, #E_OP]
11: cmp x9, #OP_ID
    b.ne 90f
    mov x0, x21
    ldp x1, x2, [x10, #E_NAME]
    bl _sql_tb_col
    tbnz x0, #63, 90f
    ldrb w9, [x22, x0]
    cbnz w9, 1b
    mov w9, #1
    strb w9, [x22, x0]
    add x24, x24, #1
    b 1b
3:  cmp x24, #1                     // the rowid alias alone
    b.ne 4f
    ldr x9, [x21, #TB_IPK]
    tbnz x9, #63, 4f
    ldrb w10, [x22, x9]
    cbz w10, 4f
    mov x0, #-1
    LEAVE
4:  ldr x9, [x21, #TB_PK]           // indexes (and a WITHOUT ROWID key)
    cbz x9, 41f
    mov x0, x9
    mov x1, x22
    mov x2, x24
    bl ix_matches
    cbnz x0, 8f
41: ldr x25, [x21, #TB_IDX]
    cbz x25, 90f
    mov x26, #0
5:  ldr x9, [x25, #L_N]
    cmp x26, x9
    b.hs 90f
    ldr x10, [x25, #L_DATA]
    ldr x0, [x10, x26, lsl #3]
    add x26, x26, #1
    ldr x9, [x0, #IX_UNIQUE]
    cbz x9, 5b
    mov x1, x22
    mov x2, x24
    bl ix_matches
    cbz x0, 5b
8:  LEAVE
90: LA x0, l_upsert1
    bl _sql_throw

// IX* | 0 ix_matches(ix, colbytes, n) — its key is exactly those columns
ix_matches:
    ldr x9, [x0, #IX_NKEY]
    cmp x9, x2
    b.ne 8f
    ldr x10, [x0, #IX_WHERE]
    cbnz x10, 8f
    mov x10, #0
1:  cmp x10, x9
    b.hs 9f
    ldr x11, [x0, #IX_COLS]
    ldr x11, [x11, x10, lsl #3]
    tbnz x11, #63, 8f
    ldrb w12, [x1, x11]
    cbz w12, 8f
    add x10, x10, #1
    b 1b
8:  mov x0, #0
9:  ret

// SEL* _dw_scan_sel(ws, wt, extra LIST | 0) — SELECT <every column>, rowid,
// <extra exprs> FROM target [, WS_FROM] WHERE ... — resolved (the first
// ncol + 1 result columns read the target's row)
FN _dw_scan_sel
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    ldr x22, [x20, #WT_TB]
    ldr x23, [x20, #WT_NCOL]
    mov x24, #0                     // cols: placeholders, then extra
    mov x25, #0
1:  cmp x25, x23
    b.hi 2f
    mov x0, #E_SIZE
    bl _sql_alloc
    mov x9, #OP_LIT
    str x9, [x0, #E_OP]
    mov x26, x0
    mov x0, #RC_SIZE
    bl _sql_alloc
    str x26, [x0, #RC_EXPR]
    mov x1, x0
    mov x0, x24
    bl _list_push
    mov x24, x0
    add x25, x25, #1
    b 1b
2:  cbz x21, 4f
    mov x25, #0
3:  ldr x9, [x21, #L_N]
    cmp x25, x9
    b.hs 4f
    ldr x10, [x21, #L_DATA]
    ldr x26, [x10, x25, lsl #3]
    mov x0, #RC_SIZE
    bl _sql_alloc
    str x26, [x0, #RC_EXPR]
    mov x1, x0
    mov x0, x24
    bl _list_push
    mov x24, x0
    add x25, x25, #1
    b 3b
4:  ldp x0, x1, [x22, #TB_NAME]     // FROM target [AS alias], WS_FROM...
    ldp x2, x3, [x19, #WS_ALIAS]
    cbnz x2, 5f
    mov x2, x0
    mov x3, x1
5:  mov x4, #0
    bl _dw_src
    mov x26, x0
    mov x1, x0
    mov x0, #0
    bl _list_push
    mov x27, x0
    ldr x21, [x19, #WS_FROM]
    cbz x21, 7f
    mov x25, #0
6:  ldr x9, [x21, #L_N]
    cmp x25, x9
    b.hs 7f
    ldr x10, [x21, #L_DATA]
    ldr x1, [x10, x25, lsl #3]
    mov x0, x27
    bl _list_push
    mov x27, x0
    add x25, x25, #1
    b 6b
7:  mov x0, x27
    mov x1, x24
    bl _dw_sel
    mov x28, x0
    ldr x9, [x19, #WS_WHERE]
    str x9, [x28, #SL_WHERE]
    ldr x9, [x19, #WS_WITH]
    str x9, [x28, #SL_WITH]
    mov x0, x28
    LDQ x1, SQT_DW_OUTER
    bl _sql_resolve_in
    ldr x9, [x26, #SR_TAB]          // the target's columns: bound by hand
    cmp x9, x22
    b.ne 99f
    mov x25, #0
8:  cmp x25, x23
    b.hi 9f
    mov x0, #E_SIZE
    bl _sql_alloc
    mov x9, #OP_COL
    str x9, [x0, #E_OP]
    str x26, [x0, #E_V]
    cmp x25, x23
    mov x9, #-1
    csel x10, x9, x25, eq
    str x10, [x0, #(E_V + 8)]
    mov x9, #EF_ROWID
    csel x9, x9, xzr, eq
    str x9, [x0, #E_FLAGS]
    ldr x10, [x28, #SL_COLS]
    ldr x10, [x10, #L_DATA]
    ldr x10, [x10, x25, lsl #3]
    str x0, [x10, #RC_EXPR]
    add x25, x25, #1
    b 8b
9:  mov x0, x28
    LEAVE
99: ldp x1, x2, [x19, #WS_NAME]     // (the name found a CTE instead)
    LA x0, l_nosuchtab
    bl cat
    bl _sql_throw

// ROWSET* _dw_update(ws)
FN _dw_update
    ENTER
    mov x19, x0
    ldr x9, [x19, #WS_OR]
    STQ x9, SQT_DW_CUROE, x10
    ldr x9, [x19, #WS_COLS]
    STQ x9, SQT_DW_SETCOLS, x10
    bl _dw_target
    bl _dw_wt
    mov x20, x0
    ldr x21, [x20, #WT_NCOL]
    // SET targets, then the scan (SET expressions as extra columns)
    ldr x22, [x19, #WS_COLS]
    mov x23, #0
    mov x24, #0                     // LIST of the expressions
1:  ldr x9, [x22, #L_N]
    cmp x23, x9
    b.hs 2f
    ldr x10, [x22, #L_DATA]
    ldr x25, [x10, x23, lsl #3]
    add x23, x23, #1
    mov x0, x20
    mov x1, x25
    bl _dw_set_target
    mov x0, x24
    ldr x1, [x25, #US_EXPR]
    bl _list_push
    mov x24, x0
    b 1b
2:  mov x0, x19
    mov x1, x20
    mov x2, x24
    bl _dw_scan_sel
    mov x9, #1                      // (errors from here on: run time)
    STQ x9, SQT_DW_ROWS_DONE, x10
    bl _sql_run
    mov x23, x0
    bl persist_rs
    ldr x0, [x19, #WS_FROM]         // UPDATE ... FROM: each target row once
    cbz x0, 3f
    mov x0, x23
    mov x1, x21
    bl dedupe_rowid
3:  mov x24, #0
4:  ldr x9, [x23, #RS_N]
    cmp x24, x9
    b.hs 9f
    ldr x10, [x23, #RS_ROWS]
    ldr x25, [x10, x24, lsl #3]     // [cols..., rowid, set values...]
    add x24, x24, #1
    cbz x25, 4b
    add x0, x21, #1
    bl _dw_row
    mov x26, x0                     // old: the row as stored now
    mov x0, x20
    mov x1, x25
    mov x2, x26
    bl _dw_load
    cbz x0, 4b
    add x0, x21, #1
    bl _dw_row
    mov x27, x0
    mov x0, x27
    mov x1, x26
    add x2, x21, #1
    bl _dw_copy
    mov x28, #0
5:  ldr x9, [x22, #L_N]
    cmp x28, x9
    b.hs 6f
    ldr x10, [x22, #L_DATA]
    ldr x10, [x10, x28, lsl #3]
    ldr x2, [x10, #US_COL]
    add x9, x21, #1
    add x9, x9, x28
    mov x10, #SLOT_SIZE
    madd x1, x9, x10, x25
    mov x0, x20
    mov x3, x27
    bl _dw_set_col
    add x28, x28, #1
    b 5b
6:  mov x0, x20
    mov x1, x26
    mov x2, x27
    ldr x3, [x19, #WS_OR]
    bl _dw_update_row
    b 4b
9:  LDQ x0, SQT_DW_RET
    LEAVE

// void dedupe_rowid(rs, ncol) — UPDATE FROM: a target row that several
// joined rows match is updated once, with the last match's values (as
// SQLite's ephemeral table keyed by rowid); the earlier rows become 0
dedupe_rowid:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, #0
1:  ldr x9, [x19, #RS_N]
    cmp x21, x9
    b.hs 9f
    ldr x10, [x19, #RS_ROWS]
    ldr x11, [x10, x21, lsl #3]
    cbz x11, 3f
    mov x12, #SLOT_SIZE
    madd x11, x20, x12, x11
    ldr x13, [x11, #8]
    add x14, x21, #1
2:  cmp x14, x9
    b.hs 3f
    ldr x15, [x10, x14, lsl #3]
    add x14, x14, #1
    cbz x15, 2b
    madd x15, x20, x12, x15
    ldr x15, [x15, #8]
    cmp x15, x13
    b.ne 2b
    sub x14, x14, #1                // a later match: the later row wins, at
    ldr x15, [x10, x14, lsl #3]     // the place of the first
    str x15, [x10, x21, lsl #3]
    str xzr, [x10, x14, lsl #3]
    add x14, x14, #1
    b 2b
3:  add x21, x21, #1
    b 1b
9:  LEAVE

// ROWSET* _dw_delete(ws)
FN _dw_delete
    ENTER
    mov x19, x0
    STQ xzr, SQT_DW_CUROE, x10
    bl _dw_target
    bl _dw_wt
    mov x20, x0
    ldr x21, [x20, #WT_NCOL]
    mov x0, x19
    mov x1, x20
    mov x2, #0
    bl _dw_scan_sel
    mov x9, #1                      // (errors from here on: run time)
    STQ x9, SQT_DW_ROWS_DONE, x10
    bl _sql_run
    mov x23, x0
    bl persist_rs
    mov x24, #0
1:  ldr x9, [x23, #RS_N]
    cmp x24, x9
    b.hs 9f
    ldr x10, [x23, #RS_ROWS]
    ldr x25, [x10, x24, lsl #3]
    add x24, x24, #1
    add x0, x21, #1
    bl _dw_row
    mov x26, x0
    mov x0, x20
    mov x1, x25
    mov x2, x26
    bl _dw_load
    cbz x0, 1b
    mov x0, x20
    mov x1, x26
    mov x2, #0
    bl _dw_delete_row
    b 1b
9:  LDQ x0, SQT_DW_RET
    LEAVE

// --------------------------------------------------------------------------
//  AUTOINCREMENT: sqlite_sequence
// --------------------------------------------------------------------------

// WT* seq_wt() — sqlite_sequence's write target | 0
seq_wt:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    LA x0, l_seqname
    mov x1, #15
    bl _sql_find_table
    cbz x0, 9f
    bl _dw_wt
9:  ldp x29, x30, [sp], #16
    ret

// rowid _dw_autoinc_get(wt) — the register (read from sqlite_sequence once)
FN _dw_autoinc_get
    ENTER
    mov x19, x0
    ldr x9, [x19, #WT_SEQLD]
    cbnz x9, 9f
    mov x9, #1
    str x9, [x19, #WT_SEQLD]
    bl seq_wt
    cbz x0, 9f
    mov x20, x0
    bl _dd_rows
    mov x21, x0
    cbz x21, 9f
    ldr x22, [x19, #WT_TB]
    mov x23, #0
1:  ldr x9, [x21, #L_N]
    cmp x23, x9
    b.hs 9f
    ldr x10, [x21, #L_DATA]
    ldr x24, [x10, x23, lsl #3]     // [name, seq, rowid]
    add x23, x23, #1
    ldp x9, x0, [x24]
    cmp x9, #V_STR
    b.ne 1b
    ldr x1, [x24, #16]
    ldp x2, x3, [x22, #TB_NAME]
    cmp x1, x3
    b.ne 1b
    mov x1, x2
    mov x2, x3
    bl _mem_eq
    cbz x0, 1b
    ldr x9, [x24, #48 + 8]          // its rowid
    str x9, [x19, #WT_SEQROW]
    ldp x0, x1, [x24, #24]
    ldr x2, [x24, #40]
    bl must_int
    cbz x0, 9f
    str x1, [x19, #WT_SEQ]
    str x1, [x19, #WT_SEQ0]
9:  ldr x0, [x19, #WT_SEQ]
    LEAVE

// void _dw_autoinc_note(wt, rowid) — an inserted rowid above the register
FN _dw_autoinc_note
    ENTER
    mov x19, x0
    mov x20, x1
    bl _dw_autoinc_get
    cmp x20, x0
    b.le 9f
    str x20, [x19, #WT_SEQ]
9:  LEAVE

// void _dw_autoinc_flush() — every AUTOINCREMENT target of the statement:
// sqlite_sequence = the register when it moved
FN _dw_autoinc_flush
    ENTER
    LDQ x19, SQT_DW_WTS
    cbz x19, 9f
    mov x20, #0
1:  ldr x9, [x19, #L_N]
    cmp x20, x9
    b.hs 9f
    ldr x10, [x19, #L_DATA]
    ldr x21, [x10, x20, lsl #3]
    add x20, x20, #1
    ldr x9, [x21, #WT_SEQLD]
    cbz x9, 1b
    ldr x9, [x21, #WT_SEQ]
    ldr x10, [x21, #WT_SEQ0]
    ldr x11, [x21, #WT_SEQROW]
    cmp x9, x10
    b.ne 2f
    cbnz x11, 1b
    cbz x9, 1b
2:  bl seq_wt
    mov x22, x0
    mov x0, #3
    bl _dw_row
    mov x23, x0
    ldr x24, [x21, #WT_TB]
    ldp x9, x10, [x24, #TB_NAME]
    mov x11, #V_STR
    stp x11, x9, [x23]
    str x10, [x23, #16]
    mov x11, #V_INT
    ldr x9, [x21, #WT_SEQ]
    stp x11, x9, [x23, #24]
    ldr x9, [x21, #WT_SEQROW]
    cbnz x9, 3f
    mov x0, x22
    bl _dw_new_rowid
    mov x9, x0
    str x9, [x21, #WT_SEQROW]
3:  mov x11, #V_INT
    stp x11, x9, [x23, #48]
    mov x0, x22
    mov x1, x23
    bl _dw_raw_insert
    ldr x9, [x21, #WT_SEQ]
    str x9, [x21, #WT_SEQ0]
    b 1b
9:  LEAVE

// void _dw_autoinc_drop(ptr, len) — DROP TABLE: its sqlite_sequence row
FN _dw_autoinc_drop
    ENTER
    mov x19, x0
    mov x20, x1
    bl seq_wt
    cbz x0, 9f
    mov x21, x0
    bl _dd_rows
    mov x22, x0
    cbz x22, 9f
    mov x23, #0
1:  ldr x9, [x22, #L_N]
    cmp x23, x9
    b.hs 9f
    ldr x10, [x22, #L_DATA]
    ldr x24, [x10, x23, lsl #3]
    add x23, x23, #1
    ldp x9, x0, [x24]
    cmp x9, #V_STR
    b.ne 1b
    ldr x1, [x24, #16]
    cmp x1, x20
    b.ne 1b
    mov x2, x19
    mov x3, x20
    bl _sqlw_name_eq
    cbz x0, 1b
    mov x0, x21
    mov x1, x24
    bl _dw_raw_delete
    b 1b
9:  LEAVE
