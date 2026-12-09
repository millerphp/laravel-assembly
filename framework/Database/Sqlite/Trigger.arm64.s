// ============================================================================
//  SQL triggers (AArch64) — D4 part B: BEFORE / AFTER row triggers on
//  tables, WHEN, UPDATE OF, NEW / OLD, RAISE(), recursive_triggers.
//  Contract: framework/View/ENGINE.md, "SQL engine — writes".
//
//    int      _dw_fire(wt, time, event, old_row, new_row)   1 = RAISE(IGNORE)
//                                         in a BEFORE trigger: skip the row
//    noreturn _dw_raise(node)             OP_RAISE (Eval)
//
//  The triggers of a table are its sqlite_schema rows, newest first (as
//  SQLite's pTab->pTrigger list). Each firing parses the trigger again and
//  resolves its statements with NEW / OLD as an enclosing scope (_dw_outer:
//  a SEL whose FROM is two hidden pseudo sources named as the table, aliased
//  new and old, SR_ROW = the rows). The program runs under its own catch
//  point (the outer one saved), so RAISE(IGNORE) ends just this program;
//  any other error restores the outer catch point and goes on to it.
// ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"
.include "sqlthread.inc"

SECTION_CSTRING
l_new:      .asciz "new"
l_old:      .asciz "old"
l_raise:    .asciz "RAISE() may only be used within a trigger-program"
l_deep:     .asciz "too many levels of trigger recursion"

SECTION_TEXT

// frame of _dw_fire
.equ FR_WT, 0
.equ FR_TIME, 8
.equ FR_EVENT, 16
.equ FR_OLD, 24
.equ FR_NEW, 32
.equ FR_I, 40
.equ FR_JMP, 48                     // 3 quads
.equ FR_OUTER, 72
.equ FR_SETC, 80
.equ FR_LASTID, 88
.equ FR_OE, 96
.equ FR_RET, 104
.equ FR_SE, 112
.equ FR_NACT, 120
.equ FR_SIZE, 128

// void _tg_reset() — per top-level statement (the lists live in its arena)
FN _tg_reset
    STQ xzr, SQT_TG_ACTIVE, x9
    STQ xzr, SQT_TG_IGNORE, x9
    STQ xzr, SQT_DW_SETCOLS, x9
    STQ xzr, SQT_DW_CUROE, x9
    ret

// void load(wt) — WT_TRIGS: LIST of [SE*, TR*] (newest first)
load:
    ENTER
    mov x19, x0
    mov x9, #1
    str x9, [x19, #WT_TLOADED]
    ldr x20, [x19, #WT_TB]
    LDQ x0, SQT_DB
    ldr x0, [x0, #DB_PAGER]
    bl _schema_get
    cbnz x1, 9f
    mov x21, x0
    ldr x22, [x21, #SCH_COUNT]
1:  cbz x22, 9f
    sub x22, x22, #1
    ldr x9, [x21, #SCH_ENTRIES]
    mov x10, #SE_SIZE
    madd x23, x22, x10, x9
    ldr x9, [x23, #SE_KIND]
    cmp x9, #SEK_TRIGGER
    b.ne 1b
    ldp x0, x1, [x23, #SE_TBL]
    ldp x2, x3, [x20, #TB_NAME]
    bl _sqlw_name_eq
    cbz x0, 1b
    mov x0, x23
    bl parse_tr
    mov x24, x0
    mov x0, #16
    bl _sql_alloc
    stp x23, x24, [x0]
    mov x1, x0
    ldr x0, [x19, #WT_TRIGS]
    bl _list_push
    str x0, [x19, #WT_TRIGS]
    b 1b
9:  LEAVE

// TR* parse_tr(se) — a fresh parse of the CREATE TRIGGER text
parse_tr:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    ldp x0, x1, [x0, #SE_SQL]
    bl _sql_lex
    bl _sql_parse
    ldr x0, [x1, #WS_AUX]
    ldp x29, x30, [sp], #16
    ret

// bool of_matches(tr) — UPDATE OF a, b: one of them is SET
of_matches:
    ENTER
    ldr x19, [x0, #TR_OF]
    mov x0, #1
    cbz x19, 9f
    LDQ x20, SQT_DW_SETCOLS
    cbz x20, 8f
    mov x21, #0
1:  ldr x9, [x19, #L_N]
    cmp x21, x9
    b.hs 8f
    ldr x10, [x19, #L_DATA]
    ldr x22, [x10, x21, lsl #3]     // TK*
    add x21, x21, #1
    mov x23, #0
2:  ldr x9, [x20, #L_N]
    cmp x23, x9
    b.hs 1b
    ldr x10, [x20, #L_DATA]
    ldr x10, [x10, x23, lsl #3]     // US*
    add x23, x23, #1
    ldp x0, x1, [x10, #US_NAME]
    ldp x2, x3, [x22, #TK_PTR]
    bl _sqlw_name_eq
    cbz x0, 2b
    mov x0, #1
    b 9f
8:  mov x0, #0
9:  LEAVE

// bool active(rowid) — the program is running (recursion)
active:
    LDQ x9, SQT_TG_ACTIVE
    cbz x9, 8f
    ldr x10, [x9, #L_N]
    ldr x11, [x9, #L_DATA]
1:  cbz x10, 8f
    sub x10, x10, #1
    ldr x12, [x11, x10, lsl #3]
    cmp x12, x0
    b.ne 1b
    mov x0, #1
    ret
8:  mov x0, #0
    ret

// int _dw_fire(wt, time, event, old, new)
FN _dw_fire
    ENTER
    sub sp, sp, #FR_SIZE
    stp x0, x1, [sp, #FR_WT]
    stp x2, x3, [sp, #FR_EVENT]
    str x4, [sp, #FR_NEW]
    str xzr, [sp, #FR_RET]
    ldr x9, [x0, #WT_TLOADED]
    cbnz x9, 1f
    bl load
1:  str xzr, [sp, #FR_I]
2:  ldr x0, [sp, #FR_WT]            // the next trigger
    ldr x19, [x0, #WT_TRIGS]
    cbz x19, 90f
    ldr x9, [sp, #FR_I]
    ldr x10, [x19, #L_N]
    cmp x9, x10
    b.hs 90f
    add x10, x9, #1
    str x10, [sp, #FR_I]
    ldr x11, [x19, #L_DATA]
    ldr x20, [x11, x9, lsl #3]
    ldp x21, x22, [x20]             // SE*, TR*
    ldr x9, [x22, #TR_TIME]
    ldr x10, [sp, #FR_TIME]
    cmp x9, x10
    b.ne 2b
    ldr x9, [x22, #TR_EVENT]
    ldr x10, [sp, #FR_EVENT]
    cmp x9, x10
    b.ne 2b
    cmp x9, #K_UPDATE
    b.ne 3f
    mov x0, x22
    bl of_matches
    cbz x0, 2b
3:  ldr x0, [x21, #SE_ROWID]        // recursion (by sqlite_schema rowid:
    bl active                       // the cached schema may be reloaded)
    cbz x0, 4f
    LDQ x9, SQT_DB
    ldr x9, [x9, #DB_RECTRIG]
    cbz x9, 2b
4:  LDQ x9, SQT_DW_DEPTH
    cmp x9, #1000
    b.hs 95f
    str x21, [sp, #FR_SE]
    // a fresh parse; NEW / OLD
    mov x0, x21
    bl parse_tr
    mov x22, x0
    ldr x0, [sp, #FR_WT]
    ldr x23, [x0, #WT_TB]
    ldp x0, x1, [x23, #TB_NAME]
    LA x2, l_new
    mov x3, #3
    mov x4, #1
    bl _dw_src
    mov x24, x0
    ldp x0, x1, [x23, #TB_NAME]
    LA x2, l_old
    mov x3, #3
    mov x4, #1
    bl _dw_src
    mov x25, x0
    mov x1, x24
    mov x0, #0
    bl _list_push
    mov x1, x25
    bl _list_push
    mov x1, #0
    bl _dw_sel
    mov x26, x0
    bl _sql_resolve
    ldr x0, [sp, #FR_WT]
    ldr x0, [x0, #WT_NCOL]
    add x0, x0, #1
    bl _dw_row                      // (the row a DELETE / INSERT lacks: NULLs)
    ldr x9, [sp, #FR_NEW]
    cmp x9, #0
    csel x9, x0, x9, eq
    str x9, [x24, #SR_ROW]
    ldr x9, [sp, #FR_OLD]
    cmp x9, #0
    csel x9, x0, x9, eq
    str x9, [x25, #SR_ROW]
    // WHEN
    ldr x0, [x22, #TR_WHEN]
    cbz x0, 5f
    mov x1, x26
    bl _sql_resolve_expr
    ldr x0, [x22, #TR_WHEN]
    bl _sql_truth
    cmp x0, #1
    b.ne 2b
5:  // save the context, run the program under its own catch point
    LAQ x9, SQT_JMP
    ldp x10, x11, [x9]
    ldr x12, [x9, #16]
    stp x10, x11, [sp, #FR_JMP]
    str x12, [sp, #FR_JMP + 16]
    LDQ x9, SQT_DW_OUTER
    str x9, [sp, #FR_OUTER]
    LDQ x9, SQT_DW_SETCOLS
    str x9, [sp, #FR_SETC]
    LDQ x9, SQT_DW_CUROE
    str x9, [sp, #FR_OE]
    LDQ x9, SQT_DB
    ldr x9, [x9, #DB_LASTID]
    str x9, [sp, #FR_LASTID]
    LDQ x0, SQT_TG_ACTIVE
    ldr x9, [sp, #FR_SE]
    ldr x1, [x9, #SE_ROWID]
    cbz x0, 51f
    ldr x10, [x0, #L_N]
    str x10, [sp, #FR_NACT]
    b 52f
51: str xzr, [sp, #FR_NACT]
52: bl _list_push
    STQ x0, SQT_TG_ACTIVE, x9
    LDQ x9, SQT_DW_DEPTH
    add x9, x9, #1
    STQ x9, SQT_DW_DEPTH, x10
    STQ x26, SQT_DW_OUTER, x9
    LAQ x9, SQT_JMP
    mov x10, sp
    stp x10, x29, [x9]
    adr x10, 80f
    str x10, [x9, #16]
    ldr x27, [x22, #TR_BODY]
    mov x28, #0
6:  cbz x27, 70f
    ldr x9, [x27, #L_N]
    cmp x28, x9
    b.hs 70f
    ldr x10, [x27, #L_DATA]
    ldr x19, [x10, x28, lsl #3]     // WS*
    add x28, x28, #1
    LDQ x9, SQT_GEN
    add x9, x9, #1
    STQ x9, SQT_GEN, x10
    ldr x9, [sp, #FR_OE]            // no OR clause: the outer statement's
    ldr x10, [x19, #WS_OR]
    cbnz x10, 61f
    str x9, [x19, #WS_OR]
61: ldr x9, [x19, #WS_KIND]
    mov x0, x19
    cmp x9, #WSK_INSERT
    b.ne 62f
    bl _dw_insert
    b 6b
62: cmp x9, #WSK_UPDATE
    b.ne 63f
    bl _dw_update
    b 6b
63: cmp x9, #WSK_DELETE
    b.ne 64f
    bl _dw_delete
    b 6b
64: ldr x20, [x19, #WS_SEL]         // SELECT: run, rows dropped
    cbz x20, 6b
    mov x0, x20
    mov x1, x26
    bl _sql_resolve_in
    mov x0, x20
    bl _sql_run
    b 6b
70: bl restore                      // done: the next trigger
    b 2b
80: // a throw inside the program (sp, x29 as set above)
    bl restore
    LDQ x9, SQT_TG_IGNORE
    cbz x9, 85f
    STQ xzr, SQT_TG_IGNORE, x10
    ldr x9, [sp, #FR_TIME]          // RAISE(IGNORE): skip the row (BEFORE)
    cmp x9, #K_BEFORE
    cset x9, eq
    str x9, [sp, #FR_RET]
    b 90f
85: LAQ x9, SQT_JMP                 // an error: on to the outer catch point
    ldp x10, x11, [x9]
    ldr x12, [x9, #16]
    mov sp, x10
    mov x29, x11
    br x12
90: ldr x0, [sp, #FR_RET]
    add sp, sp, #FR_SIZE
    LEAVE
95: LA x0, l_deep
    bl _sql_throw

// restore — (frame of _dw_fire at sp + 16 after the call's own push)
restore:
    stp x29, x30, [sp, #-16]!
    add x8, sp, #16                 // the _dw_fire frame
    ldp x10, x11, [x8, #FR_JMP]
    ldr x12, [x8, #FR_JMP + 16]
    LAQ x9, SQT_JMP
    stp x10, x11, [x9]
    str x12, [x9, #16]
    ldr x9, [x8, #FR_OUTER]
    STQ x9, SQT_DW_OUTER, x10
    ldr x9, [x8, #FR_SETC]
    STQ x9, SQT_DW_SETCOLS, x10
    ldr x9, [x8, #FR_OE]
    STQ x9, SQT_DW_CUROE, x10
    LDQ x10, SQT_DB
    ldr x9, [x8, #FR_LASTID]
    str x9, [x10, #DB_LASTID]
    LDQ x9, SQT_DW_DEPTH
    sub x9, x9, #1
    STQ x9, SQT_DW_DEPTH, x10
    LDQ x9, SQT_TG_ACTIVE
    ldr x10, [x8, #FR_NACT]
    str x10, [x9, #L_N]
    ldp x29, x30, [sp], #16
    ret

// noreturn _dw_raise(node) — RAISE(IGNORE | ROLLBACK | ABORT | FAIL, msg)
FN _dw_raise
    ENTER
    mov x19, x0
    LDQ x9, SQT_DW_DEPTH
    cbz x9, 90f
    ldr x20, [x19, #E_AUX]
    cmp x20, #OE_IGNORE
    b.ne 1f
    mov x9, #1
    STQ x9, SQT_TG_IGNORE, x10
    LAQ x9, SQT_JMP
    ldp x10, x11, [x9]
    ldr x12, [x9, #16]
    mov sp, x10
    mov x29, x11
    br x12
1:  ldr x0, [x19, #E_L]
    bl _sql_eval
    mov x3, #AFF_TEXT
    bl _sql_affinity
    LA x0, l_empty
    cmp x0, x0
    mov x3, #0
    bl _sql_msg
    mov x21, x0
    STQ x20, SQT_DW_OE, x9
    mov x0, #19
    mov x1, x21
    bl _sql_throw_code
90: LA x0, l_raise
    bl _sql_throw

SECTION_CSTRING
l_empty: .asciz ""
SECTION_TEXT
