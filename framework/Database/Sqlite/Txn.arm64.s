// ============================================================================
//  SQL write statements: preparation, the statement transaction and the
//  transaction statements (AArch64) — D4 part B.
//  Contract: framework/View/ENGINE.md, "SQL engine — writes".
//
//    void     _sqlw_prepare(st)     after parsing: RETURNING columns, PRAGMA
//                                   settings that answer with a row
//    ROWSET*  _sqlw_run(st)         first _sql_step of an STK_WRITE statement
//    void     _sqlw_fail(st)        _sql_step's error path: statement / transaction
//                                   rollback as the failing constraint's conflict
//                                   mode asks (ABORT, FAIL, ROLLBACK)
//
//  Every INSERT / UPDATE / DELETE / DDL statement runs inside a pager
//  savepoint (the statement journal): ABORT rolls back to it, FAIL keeps what
//  was done, ROLLBACK ends the transaction. Without BEGIN / SAVEPOINT the
//  statement is its own transaction (autocommit). BEGIN DEFERRED takes no
//  lock until the first write; SAVEPOINT names stack in DB_SAVEPTS (pager
//  savepoints are opened when the write transaction starts).
// ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"
.include "sqlthread.inc"

.equ SP_MAX, 64                     // savepoint names kept (DB_SAVEPTS records)
.equ SPR_NAME, 0                    // heap copy
.equ SPR_LEN, 8
.equ SPR_LEVEL, 16                  // pager savepoint level, -1 = not opened yet
.equ SPR_DEFER, 24                  // deferred FK violations when it was opened
.equ SPR_SIZE, 32

SECTION_CSTRING
l_nested:   .asciz "cannot start a transaction within a transaction"
l_nocommit: .asciz "cannot commit - no transaction is active"
l_noroll:   .asciz "cannot rollback - no transaction is active"
l_nosp:     .asciz "no such savepoint: "
l_fk:       .asciz "FOREIGN KEY constraint failed"

SECTION_TEXT

// pager pg() — leaf
pg:
    LDQ x0, SQT_DB
    ldr x0, [x0, #DB_PAGER]
    ret

// void check(err) — a pager error becomes the statement's
check:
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
//  prepare
// --------------------------------------------------------------------------

// void _sqlw_prepare(st)
FN _sqlw_prepare
    ENTER
    mov x19, x0
    ldr x20, [x19, #ST_SEL]         // WS*
    cbz x20, 20f                    // PRAGMA x = v
    ldr x9, [x20, #WS_KIND]
    cmp x9, #WSK_ADDCOL
    b.eq 30f
    cmp x9, #WSK_DELETE
    b.hi 9f
    ldr x9, [x20, #WS_RET]
    cbz x9, 9f
    // RETURNING: SELECT <list> FROM target [AS alias]
    mov x0, x20
    bl _dw_target
    mov x21, x0
    ldp x0, x1, [x21, #TB_NAME]
    ldp x2, x3, [x20, #WS_ALIAS]
    cbnz x2, 1f
    mov x2, x0
    mov x3, x1
1:  mov x4, #0
    bl _dw_src
    mov x1, x0
    mov x0, #0
    bl _list_push
    ldr x1, [x20, #WS_RET]
    bl _dw_sel
    mov x22, x0
    bl _sql_resolve
    str x22, [x20, #WS_PLAN]
    ldr x9, [x22, #SL_NCOL]
    str x9, [x19, #ST_NCOL]
    ldr x9, [x22, #SL_NAMES]
    str x9, [x19, #ST_NAMES]
    b 9f
20: mov x0, x19                     // PRAGMA x = v: some answer with a row
    mov x1, x20
    bl _sqlw_pragma_prepare
9:  LEAVE
30: // ALTER TABLE ADD COLUMN: SQLite's check query (NOT NULL, CHECK,
    // generated, STRICT) gives the statement a result column (no rows)
    ldr x21, [x20, #WS_AUX]
    ldr x22, [x21, #TB_COLS]
    ldr x9, [x22, #CO_FLAGS]
    tst x9, #COF_GEN
    b.ne 31f
    tst x9, #COF_NOTNULL
    b.eq 32f
    ldr x9, [x22, #CO_DFLT]
    cbz x9, 31f
32:
    ldr x9, [x21, #TB_CHECKS]
    cbnz x9, 31f
    ldp x0, x1, [x20, #WS_NAME]
    bl _sql_find_table
    cbz x0, 9b
    ldr x9, [x0, #TB_CHECKS]
    cbnz x9, 31f
    ldr x9, [x0, #TB_FLAGS]
    tst x9, #TBF_STRICT
    b.eq 9b
31: mov x9, #1
    str x9, [x19, #ST_NCOL]
    mov x0, #16
    bl _sql_alloc
    str x0, [x19, #ST_NAMES]
    LEAVE

// --------------------------------------------------------------------------
//  the statement transaction
// --------------------------------------------------------------------------

// void _sqlw_begin_write() — a write transaction (and the pager savepoints
// of SAVEPOINTs named before it)
FN _sqlw_begin_write
    ENTER
    LDQ x19, SQT_DB
    ldr x20, [x19, #DB_PAGER]
    ldr x9, [x20, #PG_TXN]
    cbnz x9, 5f
    mov x0, x20
    bl _pager_begin_write
    bl check
5:  ldr x21, [x19, #DB_SAVEPTS]     // pending savepoints
    mov x22, #0
6:  ldr x9, [x19, #DB_NSP]
    cmp x22, x9
    b.hs 9f
    mov x9, #SPR_SIZE
    madd x23, x22, x9, x21
    add x22, x22, #1
    ldr x9, [x23, #SPR_LEVEL]
    tbz x9, #63, 6b
    mov x0, x20
    bl _pager_savepoint_open
    mov x24, x0
    mov x0, x1
    bl check
    str x24, [x23, #SPR_LEVEL]
    b 6b
9:  LEAVE

// ROWSET* _sqlw_run(st)
FN _sqlw_run
    ENTER
    mov x19, x0
    ldr x20, [x19, #ST_SEL]
    LDQ x21, SQT_DB
    bl _dw_reset
    mov x9, #-1
    STQ x9, SQT_TX_SP, x10
    STQ xzr, SQT_TX_AUTO, x10
    STQ xzr, SQT_TX_DDL, x10
    STQ xzr, SQT_DW_OUTER, x10
    cbz x20, 50f                    // PRAGMA x = v (ST_SEL 0)
    ldr x22, [x20, #WS_KIND]
    cmp x22, #WSK_BEGIN
    b.eq 40f
    cmp x22, #WSK_COMMIT
    b.eq 41f
    cmp x22, #WSK_ROLLBACK
    b.eq 42f
    cmp x22, #WSK_SAVEPOINT
    b.eq 43f
    cmp x22, #WSK_RELEASE
    b.eq 44f
    cmp x22, #WSK_ROLLBACKTO
    b.eq 45f
    cmp x22, #WSK_PRAGMA
    b.eq 50f
    cmp x22, #WSK_NOOP
    b.eq 60f
    // INSERT / UPDATE / DELETE / DDL: the statement transaction
    ldr x9, [x21, #DB_INTXN]
    cmp x9, #0
    cset x9, eq
    STQ x9, SQT_TX_AUTO, x10
    bl _sqlw_begin_write
    bl pg
    bl _pager_savepoint_open
    mov x23, x0
    mov x0, x1
    bl check
    STQ x23, SQT_TX_SP, x9
    cmp x22, #WSK_DELETE
    b.hi 20f
    ldr x9, [x20, #WS_PLAN]         // RETURNING
    cbz x9, 10f
    STQ x9, SQT_DW_RSEL, x10
    ldr x0, [x9, #SL_NCOL]
    bl _rs_new
    STQ x0, SQT_DW_RET, x9
10: mov x0, x20
    cmp x22, #WSK_INSERT
    b.ne 11f
    bl _dw_insert
    b 15f
11: cmp x22, #WSK_UPDATE
    b.ne 12f
    bl _dw_update
    b 15f
12: bl _dw_delete
15: mov x24, x0
    bl _dw_autoinc_flush
    bl _dw_fk_stmt_end              // immediate foreign keys: at the end
    LDQ x9, SQT_DW_NCHG
    str x9, [x21, #DB_CHANGES]
    ldr x10, [x21, #DB_TOTAL]
    LDQ x9, SQT_DW_TCHG                // (total_changes: trigger rows too)
    add x10, x10, x9
    str x10, [x21, #DB_TOTAL]
    b 30f
20: mov x9, #1
    STQ x9, SQT_TX_DDL, x10
    mov x0, x20
    bl _sqlw_ddl
    mov x24, #0
30: // done: release the statement savepoint; autocommit
    bl pg
    LDQ x1, SQT_TX_SP
    bl _pager_savepoint_release
    bl check
    mov x9, #-1
    STQ x9, SQT_TX_SP, x10
    LDQ x9, SQT_TX_AUTO
    cbz x9, 31f
    bl commit_now
31: mov x0, x24
    LEAVE

40: // BEGIN [DEFERRED | IMMEDIATE | EXCLUSIVE]
    ldr x9, [x21, #DB_INTXN]
    cbnz x9, 90f
    ldr x9, [x20, #WS_AUX]
    cmp x9, #K_DEFERRED
    b.eq 401f
    bl _sqlw_begin_write
401: mov x9, #1
    str x9, [x21, #DB_INTXN]
    b 60f
41: // COMMIT / END
    ldr x9, [x21, #DB_INTXN]
    cbz x9, 91f
    ldr x9, [x21, #DB_DEFERFK]
    cmp x9, #0
    b.gt 94f
    bl commit_now
    b 60f
42: // ROLLBACK
    ldr x9, [x21, #DB_INTXN]
    cbz x9, 92f
    bl rollback_all
    b 60f
43: // SAVEPOINT name
    ldr x9, [x21, #DB_INTXN]
    cbnz x9, 431f
    mov x9, #2                      // a transaction started by SAVEPOINT
    str x9, [x21, #DB_INTXN]
431: ldr x9, [x21, #DB_SAVEPTS]
    cbnz x9, 432f
    mov x0, #(SP_MAX * SPR_SIZE)
    bl _heap_alloc
    str x0, [x21, #DB_SAVEPTS]
432: ldr x9, [x21, #DB_NSP]
    cmp x9, #SP_MAX
    b.hs 60f
    ldr x10, [x21, #DB_SAVEPTS]
    mov x11, #SPR_SIZE
    madd x23, x9, x11, x10
    add x9, x9, #1
    str x9, [x21, #DB_NSP]
    ldp x0, x1, [x20, #WS_NAME2]    // the name, kept in the heap
    str x1, [x23, #SPR_LEN]
    add x0, x1, #1
    bl _heap_alloc
    str x0, [x23, #SPR_NAME]
    ldp x1, x2, [x20, #WS_NAME2]
    bl _mem_copy
    ldr x9, [x21, #DB_DEFERFK]
    str x9, [x23, #SPR_DEFER]
    mov x9, #-1
    str x9, [x23, #SPR_LEVEL]
    bl pg
    ldr x9, [x0, #PG_TXN]
    cbz x9, 60f
    bl _pager_savepoint_open
    mov x24, x0
    mov x0, x1
    bl check
    str x24, [x23, #SPR_LEVEL]
    b 60f
44: // RELEASE name
    mov x0, x20
    bl sp_find
    mov x23, x0                     // index
    cbnz x23, 441f
    ldr x9, [x21, #DB_INTXN]        // the outermost of a SAVEPOINT transaction
    cmp x9, #2
    b.ne 441f
    ldr x9, [x21, #DB_DEFERFK]
    cmp x9, #0
    b.gt 94f
    bl commit_now
    b 60f
441: ldr x10, [x21, #DB_SAVEPTS]
    mov x11, #SPR_SIZE
    madd x10, x23, x11, x10
    ldr x1, [x10, #SPR_LEVEL]
    tbnz x1, #63, 442f
    bl pg
    bl _pager_savepoint_release
    bl check
442: mov x0, x23
    bl sp_pop_to
    b 60f
45: // ROLLBACK TO name
    mov x0, x20
    bl sp_find
    mov x23, x0
    ldr x10, [x21, #DB_SAVEPTS]
    mov x11, #SPR_SIZE
    madd x24, x23, x11, x10
    ldr x9, [x24, #SPR_DEFER]
    str x9, [x21, #DB_DEFERFK]
    ldr x1, [x24, #SPR_LEVEL]
    tbnz x1, #63, 451f
    bl pg
    bl _pager_savepoint_rollback
    bl check
451: add x0, x23, #1
    bl sp_pop_to
    bl schema_dirty
    b 60f
50: mov x0, x19
    mov x1, x20
    bl _sqlw_pragma_run
    mov x24, x0
    b 31b
60: mov x0, #0
    LEAVE
90: LA x0, l_nested
    bl _sql_throw
91: LA x0, l_nocommit
    bl _sql_throw
92: LA x0, l_noroll
    bl _sql_throw
94: mov x0, #19
    LA x1, l_fk
    bl _sql_throw_code

// void schema_dirty() — the cached tables may be stale (after a rollback)
schema_dirty:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    LDQ x0, SQT_DB
    bl _sql_resolve_reset
    ldp x29, x30, [sp], #16
    ret

// int sp_find(ws) — the newest savepoint named WS_NAME2 (throws when none)
sp_find:
    ENTER
    mov x19, x0
    LDQ x20, SQT_DB
    ldr x21, [x20, #DB_NSP]
1:  cbz x21, 90f
    sub x21, x21, #1
    ldr x9, [x20, #DB_SAVEPTS]
    mov x10, #SPR_SIZE
    madd x22, x21, x10, x9
    ldr x0, [x22, #SPR_NAME]
    ldr x1, [x22, #SPR_LEN]
    ldp x2, x3, [x19, #WS_NAME2]
    bl _sqlw_name_eq
    cbz x0, 1b
    mov x0, x21
    LEAVE
90: LA x0, l_nosp
    ldp x1, x2, [x19, #WS_NAME2]
    mov x3, #0
    bl _sql_msg
    bl _sql_throw

// void sp_pop_to(n) — keep the first n savepoints
sp_pop_to:
    ENTER
    mov x19, x0
    LDQ x20, SQT_DB
1:  ldr x9, [x20, #DB_NSP]
    cmp x9, x19
    b.ls 9f
    sub x9, x9, #1
    str x9, [x20, #DB_NSP]
    ldr x10, [x20, #DB_SAVEPTS]
    mov x11, #SPR_SIZE
    madd x10, x9, x11, x10
    ldr x0, [x10, #SPR_NAME]
    bl _heap_free
    b 1b
9:  LEAVE

// void commit_now() — commit the write transaction (if any); the
// connection is in autocommit mode again
commit_now:
    ENTER
    LDQ x19, SQT_DB
    ldr x20, [x19, #DB_PAGER]
    ldr x9, [x20, #PG_TXN]
    cbz x9, 1f
    ldr x9, [x19, #DB_DEFERFK]      // deferred foreign keys (autocommit too)
    cmp x9, #0
    b.gt 90f
    mov x0, x20
    bl _pager_commit
    bl check
1:  str xzr, [x19, #DB_INTXN]
    str xzr, [x19, #DB_DEFERFK]
    mov x0, #0
    bl sp_pop_to
    LEAVE
90: mov x0, #19
    LA x1, l_fk
    bl _sql_throw_code

// void rollback_all()
rollback_all:
    ENTER
    LDQ x19, SQT_DB
    bl pg
    bl _pager_rollback
    str xzr, [x19, #DB_INTXN]
    str xzr, [x19, #DB_DEFERFK]
    mov x0, #0
    bl sp_pop_to
    bl schema_dirty
    LEAVE

// void _sqlw_fail(st) — after an error: undo what the statement did as its
// conflict mode says, end an autocommit transaction
FN _sqlw_fail
    ENTER
    LDQ x19, SQT_DB
    ldr x20, [x19, #DB_PAGER]
    LDQ x21, SQT_DW_OE
    STQ xzr, SQT_DW_OE, x9
    STQ xzr, SQT_DW_DEPTH, x9
    STQ xzr, SQT_DW_OUTER, x9
    ldr x9, [x20, #PG_TXN]
    cbz x9, 90f
    LDQ x22, SQT_TX_SP
    tbnz x22, #63, 50f              // not a statement that writes
    cmp x21, #OE_ROLLBACK
    b.ne 10f
    bl rollback_all
    str xzr, [x19, #DB_CHANGES]
    b 90f
10: cmp x21, #OE_FAIL
    b.eq 20f
    mov x0, x20                     // ABORT: undo the statement
    mov x1, x22
    bl _pager_savepoint_rollback
    LDQ x9, SQT_DW_ROWS_DONE           // (a run-time error: changes() = 0)
    cbz x9, 11f
    str xzr, [x19, #DB_CHANGES]
11: LDQ x9, SQT_TX_DDL
    cbz x9, 21f
    bl schema_dirty
    b 21f
20: LDQ x9, SQT_DW_NCHG                // FAIL: what was done stays
    str x9, [x19, #DB_CHANGES]
    ldr x10, [x19, #DB_TOTAL]
    LDQ x9, SQT_DW_TCHG
    add x10, x10, x9
    str x10, [x19, #DB_TOTAL]
21: mov x0, x20
    mov x1, x22
    bl _pager_savepoint_release
    LDQ x9, SQT_TX_AUTO
    cbz x9, 90f
    cmp x21, #OE_FAIL
    b.ne 30f
    mov x0, x20                     // autocommit FAIL: commit the part done
    bl _pager_commit
    cbz x0, 31f
30: mov x0, x20
    bl _pager_rollback
31: str xzr, [x19, #DB_INTXN]
    str xzr, [x19, #DB_DEFERFK]
    b 90f
50: LDQ x9, SQT_TX_AUTO                 // failed around the statement savepoint
    cbz x9, 90f                     // (autocommit commit: deferred FKs, busy)
    mov x0, x20
    bl _pager_rollback
    str xzr, [x19, #DB_INTXN]
    str xzr, [x19, #DB_DEFERFK]
    str xzr, [x19, #DB_CHANGES]
    bl schema_dirty
90: mov x9, #-1
    STQ x9, SQT_TX_SP, x10
    STQ xzr, SQT_TX_AUTO, x10
    LEAVE

// --------------------------------------------------------------------------
//  PRAGMA settings
// --------------------------------------------------------------------------

.equ W_FK, 1
.equ W_UV, 2
.equ W_AID, 3
.equ W_JM, 4
.equ W_BT, 5
.equ W_SYNC, 6
.equ W_LEG, 7
.equ W_RT, 8
.equ W_CS, 9                        /* M: cache_size (per connection: the pager) */

SECTION_CONST
.p2align 3
l_wpragmas:                         // name, id, result column (0 = none on set)
    .quad l_wp1, W_FK, 0
    .quad l_wp2, W_UV, 0
    .quad l_wp3, W_AID, 0
    .quad l_wp4, W_JM, l_wp4
    .quad l_wp5, W_BT, l_wc5
    .quad l_wp6, W_SYNC, l_wp6
    .quad l_wp7, W_LEG, l_wp7
    .quad l_wp8, W_RT, l_wp8
    .quad l_wp9, W_CS, l_wp9
    .quad 0, 0, 0
l_jmodes: .quad l_jm0, l_jm1, l_jm2, l_jm3, l_jm4, l_jm5, 0

SECTION_CSTRING
l_wp1: .asciz "foreign_keys"
l_wp2: .asciz "user_version"
l_wp3: .asciz "application_id"
l_wp4: .asciz "journal_mode"
l_wp5: .asciz "busy_timeout"
l_wc5: .asciz "timeout"
l_wp6: .asciz "synchronous"
l_wp7: .asciz "legacy_alter_table"
l_wp8: .asciz "recursive_triggers"
l_wp9: .asciz "cache_size"
l_jm0: .asciz "delete"
l_jm1: .asciz "truncate"
l_jm2: .asciz "persist"
l_jm3: .asciz "memory"
l_jm4: .asciz "wal"
l_jm5: .asciz "off"
l_on:  .asciz "on"
l_yes: .asciz "yes"
l_true: .asciz "true"
l_full: .asciz "full"
l_normal: .asciz "normal"
l_extra: .asciz "extra"

SECTION_TEXT

// (id, col_cstr) wp_find(st) — the setting a PRAGMA statement names | 0
wp_find:
    ENTER
    ldr x9, [x0, #ST_PRAGMA]
    ldp x19, x20, [x9, #TK_PTR]
    LA x21, l_wpragmas
1:  ldr x2, [x21]
    cbz x2, 8f
    mov x0, x19
    mov x1, x20
    bl _sqlw_name_eq_cstr
    cbnz x0, 2f
    add x21, x21, #24
    b 1b
2:  ldp x0, x1, [x21, #8]
    LEAVE
8:  mov x0, #0
    mov x1, #0
    LEAVE

// void wp_cols(st, col_cstr) — one result column
wp_cols:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x9, #1
    str x9, [x19, #ST_NCOL]
    mov x0, #16
    bl _sql_alloc
    str x0, [x19, #ST_NAMES]
    mov x21, x0
    mov x0, x20
    bl _str_len
    stp x20, x0, [x21]
    LEAVE

// bool _sqlw_pragma_read(st) — PRAGMA name (no value) for a setting kept
// here: the statement runs through _sqlw_run (ST_SEL 0)
FN _sqlw_pragma_read
    ENTER
    mov x19, x0
    bl wp_find
    cmp x0, #W_JM
    b.lo 8f
    mov x20, x1
    mov x9, #STK_WRITE
    str x9, [x19, #ST_KIND]
    mov x0, x19
    mov x1, x20
    bl wp_cols
    mov x0, #1
    LEAVE
8:  mov x0, #0
    LEAVE

// void _sqlw_pragma_prepare(st) — PRAGMA name = value
FN _sqlw_pragma_prepare
    ENTER
    mov x19, x0
    bl wp_find
    cbz x1, 9f
    cmp x0, #W_SYNC
    b.hs 9f
    mov x0, x19
    bl wp_cols
9:  LEAVE

// (value, ok) parg_int(tok) — integer, on/off/yes/no/true/false,
// full/normal/extra, numeric text
parg_int:
    ENTER
    mov x19, x0
    ldr x9, [x19, #TK_TYPE]
    cmp x9, #T_OP                   // a sign: the number follows
    b.ne 0f
    ldr x20, [x19, #TK_AUX]
    add x0, x19, #TK_SIZE
    bl parg_int
    cmp x20, #O_MINUS
    cneg x0, x0, eq
    LEAVE
0:  cmp x9, #T_INT
    b.ne 1f
    ldr x0, [x19, #TK_AUX]
    mov x1, #1
    LEAVE
1:  ldp x20, x21, [x19, #TK_PTR]
    LA x22, l_bools
2:  ldr x2, [x22]
    cbz x2, 5f
    mov x0, x20
    mov x1, x21
    bl _sqlw_name_eq_cstr
    cbnz x0, 3f
    add x22, x22, #16
    b 2b
3:  ldr x0, [x22, #8]
    mov x1, #1
    LEAVE
5:  mov x0, #V_STR                  // numeric text
    mov x1, x20
    mov x2, x21
    mov x3, #AFF_INTEGER
    bl _sql_affinity
    cmp x0, #V_INT
    cset x9, eq
    mov x0, x1
    mov x1, x9
    LEAVE

SECTION_CONST
.p2align 3
l_bools:
    .quad l_on, 1, l_yes, 1, l_true, 1, l_full, 2, l_normal, 1, l_extra, 3
    .quad l_off_, 0, l_no_, 0, l_false_, 0, 0, 0
SECTION_CSTRING
l_off_: .asciz "off"
l_no_: .asciz "no"
l_false_: .asciz "false"
SECTION_TEXT

// ROWSET* one_row(t, a, b) — one row, one column
one_row:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x0, #1
    bl _rs_new
    mov x22, x0
    bl _rs_push
    stp x19, x20, [x0]
    str x21, [x0, #16]
    mov x0, x22
    LEAVE

// ROWSET* _sqlw_pragma_run(st, ws) — set (and / or report) a setting;
// unknown settings do nothing
FN _sqlw_pragma_run
    ENTER
    mov x19, x0
    LDQ x20, SQT_DB
    bl wp_find
    mov x21, x0
    cbz x21, 90f
    ldr x22, [x19, #ST_PARG]
    cbz x22, 50f                    // a read
    cmp x21, #W_JM
    b.eq 30f
    mov x0, x22
    bl parg_int
    cbz x1, 90f
    mov x23, x0
    cmp x21, #W_FK
    b.ne 2f
    ldr x9, [x20, #DB_INTXN]        // (no effect inside a transaction)
    cbnz x9, 90f
    cmp x23, #0
    cset x9, ne
    str x9, [x20, #DB_FKON]
    b 90f
2:  cmp x21, #W_AID
    b.hi 10f
    mov x24, #60                    // user_version / application_id
    mov x9, #68
    cmp x21, #W_AID
    csel x24, x9, x24, eq
    ldr x9, [x20, #DB_INTXN]
    cmp x9, #0
    cset x25, eq
    bl _sqlw_begin_write
    bl pg
    mov x1, x24
    mov x2, x23
    bl _pager_set_meta
    bl check
    cbz x25, 90f
    bl commit_now
    b 90f
10: cmp x21, #W_CS
    b.ne 14f
    sxtw x23, w23                   // sqlite3Atoi: an int
    bl pg
    str x23, [x0, #PG_CACHESZ]
    mov x9, #1
    str x9, [x0, #PG_CACHESET]
    bl _pager_cache_budget
    b 90f
14: cmp x21, #W_BT
    b.ne 11f
    cmp x23, #0
    csel x23, xzr, x23, lt
    str x23, [x20, #DB_BUSYTO]
    ldr x9, [x20, #DB_PAGER]        // phase T: the pager's busy handler
    str x23, [x9, #PG_BUSYTO]
    b 50f
11: cmp x21, #W_SYNC
    b.ne 12f
    cmp x23, #3
    b.hi 90f
    str x23, [x20, #DB_SYNC]
    b 90f
12: cmp x23, #0
    cset x23, ne
    cmp x21, #W_LEG
    b.ne 13f
    str x23, [x20, #DB_LEGACY]
    b 90f
13: str x23, [x20, #DB_RECTRIG]
    b 90f
30: ldp x23, x24, [x22, #TK_PTR]    // journal_mode = <mode>
    LA x25, l_jmodes
    mov x26, #0
31: ldr x2, [x25, x26, lsl #3]
    cbz x2, 50f                     // unknown: reports the current one
    mov x0, x23
    mov x1, x24
    bl _sqlw_name_eq_cstr
    cbnz x0, 32f
    add x26, x26, #1
    b 31b
32: cmp x26, #4                     // WAL is not supported: stays as is
    b.eq 50f
    str x26, [x20, #DB_JMODE]
50: // the value
    cmp x21, #W_JM
    b.ne 51f
    ldr x9, [x20, #DB_JMODE]
    LA x10, l_jmodes
    ldr x23, [x10, x9, lsl #3]
    mov x0, x23
    bl _str_len
    mov x2, x0
    mov x1, x23
    mov x0, #V_STR
    bl one_row
    LEAVE
51: cmp x21, #W_CS
    b.ne 53f
    bl pg
    bl _pager_cache_size
    mov x1, x0
    b 52f
53: ldr x1, [x20, #DB_BUSYTO]
    cmp x21, #W_BT
    b.eq 52f
    ldr x1, [x20, #DB_SYNC]
    cmp x21, #W_SYNC
    b.eq 52f
    ldr x1, [x20, #DB_LEGACY]
    cmp x21, #W_LEG
    b.eq 52f
    ldr x1, [x20, #DB_RECTRIG]
    cmp x21, #W_RT
    b.ne 90f
52: mov x0, #V_INT
    mov x2, #0
    bl one_row
    LEAVE
90: mov x0, #0
    LEAVE
