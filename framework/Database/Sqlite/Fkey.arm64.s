// ============================================================================
//  SQL foreign keys (AArch64) — D4 part B: PRAGMA foreign_keys = ON.
//  Contract: framework/View/ENGINE.md, "SQL engine — writes".
//
//    void _dw_fk_row(wt, old, new)     the row as a child (old / new: 0 = none)
//    void _dw_fk_parent(wt, old, new)  the row as a parent: actions / counts
//    void _dw_fk_stmt_end()            immediate violations → the error
//    void _dw_fk_drop(se)              DROP TABLE: an implicit DELETE FROM
//
//  As SQLite (fkey.c): a violation is counted when it appears and uncounted
//  when a later change resolves it — immediate constraints in _dw_fkimm
//  (checked when the statement ends), DEFERRABLE INITIALLY DEFERRED ones in
//  DB_DEFERFK (checked at COMMIT). Lookups scan the tables (no index use).
//  ON DELETE / ON UPDATE actions run one trigger level down (not counted
//  in changes(), as SQLite's action triggers).
// ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"
.include "sqlthread.inc"

// FKI: one foreign key as the writer uses it
.equ FI_FK, 0
.equ FI_CHILD, 8                    // TB*
.equ FI_PARENT, 16                  // TB* | 0 (no such table)
.equ FI_N, 24
.equ FI_CCOLS, 32                   // quad array: child columns
.equ FI_PCOLS, 40                   // quad array: parent columns
.equ FI_SIZE, 48

SECTION_CSTRING
l_fkfail:   .asciz "FOREIGN KEY constraint failed"
l_nosuch:   .asciz "no such table: main."

SECTION_TEXT

// bool fk_on() — leaf
fk_on:
    LDQ x9, SQT_DB
    ldr x0, [x9, #DB_FKON]
    ret

// FKI* fki_new(child TB*, fk) — columns resolved; FI_PARENT 0 when the
// parent table does not exist; FI_N 0 when the key cannot be matched
fki_new:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x0, #FI_SIZE
    bl _sql_alloc
    mov x21, x0
    stp x20, x19, [x21, #FI_FK]
    ldr x22, [x20, #FK_FROM]
    ldr x23, [x22, #L_N]
    str x23, [x21, #FI_N]
    lsl x0, x23, #3
    bl _sql_alloc
    str x0, [x21, #FI_CCOLS]
    lsl x0, x23, #3
    bl _sql_alloc
    str x0, [x21, #FI_PCOLS]
    mov x24, #0
1:  cmp x24, x23
    b.hs 2f
    ldr x10, [x22, #L_DATA]
    ldr x10, [x10, x24, lsl #3]
    mov x0, x19
    ldp x1, x2, [x10, #TK_PTR]
    bl _sql_tb_col
    ldr x9, [x21, #FI_CCOLS]
    str x0, [x9, x24, lsl #3]
    add x24, x24, #1
    b 1b
2:  ldp x0, x1, [x20, #FK_TABLE]
    bl _sql_find_table
    str x0, [x21, #FI_PARENT]
    cbz x0, 9f
    mov x25, x0
    ldr x26, [x20, #FK_TO]
    mov x24, #0
3:  cmp x24, x23
    b.hs 9f
    cbz x26, 4f
    ldr x10, [x26, #L_DATA]         // named parent columns
    ldr x10, [x10, x24, lsl #3]
    mov x0, x25
    ldp x1, x2, [x10, #TK_PTR]
    bl _sql_tb_col
    b 6f
4:  add x27, x24, #1                // the parent's primary key, in order
    mov x0, #0
5:  ldr x9, [x25, #TB_NCOL]
    cmp x0, x9
    b.hs 51f
    ldr x10, [x25, #TB_COLS]
    mov x11, #CO_SIZE
    madd x10, x0, x11, x10
    ldr x10, [x10, #CO_PK]
    cmp x10, x27
    b.eq 6f
    add x0, x0, #1
    b 5b
51: str xzr, [x21, #FI_N]           // no such key: not checked
    b 9f
6:  tbnz x0, #63, 51b
    ldr x9, [x21, #FI_PCOLS]
    str x0, [x9, x24, lsl #3]
    add x24, x24, #1
    b 3b
9:  mov x0, x21
    LEAVE

// bool key_null(row, cols, n) — leaf
key_null:
    mov x9, #0
1:  cmp x9, x2
    b.hs 8f
    ldr x10, [x1, x9, lsl #3]
    mov x11, #SLOT_SIZE
    madd x10, x10, x11, x0
    ldr x10, [x10]
    add x9, x9, #1
    cbnz x10, 1b
    mov x0, #1
    ret
8:  mov x0, #0
    ret

// bool key_eq(rowA, colsA, rowB, colsB, n)
key_eq:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    mov x24, #0
1:  cmp x24, x23
    b.hs 8f
    ldr x9, [x20, x24, lsl #3]
    mov x10, #SLOT_SIZE
    madd x0, x9, x10, x19
    ldr x9, [x22, x24, lsl #3]
    madd x1, x9, x10, x21
    mov x2, #0
    bl _sql_cmp
    add x24, x24, #1
    cbz x0, 1b
    mov x0, #0
    LEAVE
8:  mov x0, #1
    LEAVE

// int matches(tb, rows_tb_cols, key_row, key_cols, n) — rows of tb whose
// columns equal the key: (count, LIST of rows)
matches:
    ENTER
    mov x19, x1
    mov x20, x2
    mov x21, x3
    mov x22, x4
    bl _dw_wt
    bl _dd_rows
    mov x23, x0
    mov x24, #0                     // count
    mov x25, #0                     // LIST
    cbz x23, 9f
    mov x26, #0
1:  ldr x9, [x23, #L_N]
    cmp x26, x9
    b.hs 9f
    ldr x10, [x23, #L_DATA]
    ldr x27, [x10, x26, lsl #3]
    add x26, x26, #1
    mov x0, x27
    mov x1, x19
    mov x2, x20
    mov x3, x21
    mov x4, x22
    bl key_eq
    cbz x0, 1b
    add x24, x24, #1
    mov x0, x25
    mov x1, x27
    bl _list_push
    mov x25, x0
    b 1b
9:  mov x0, x24
    mov x1, x25
    LEAVE

// void bump(fki, delta)
bump:
    ldr x9, [x0, #FI_FK]
    ldr x9, [x9, #FK_DEFER]
    cbnz x9, 1f
    LDQ x10, SQT_DW_FKIMM
    add x10, x10, x1
    STQ x10, SQT_DW_FKIMM, x11
    ret
1:  LDQ x9, SQT_DB
    ldr x10, [x9, #DB_DEFERFK]
    add x10, x10, x1
    str x10, [x9, #DB_DEFERFK]
    ret

// int pending(fki) — leaf: the counter its violations go to
pending:
    ldr x9, [x0, #FI_FK]
    ldr x9, [x9, #FK_DEFER]
    cbnz x9, 1f
    LDQ x0, SQT_DW_FKIMM
    ret
1:  LDQ x9, SQT_DB
    ldr x0, [x9, #DB_DEFERFK]
    ret

// bool parent_has(fki, child_row) — a parent row holds the child's key
// (the child's values with the parent columns' affinity)
parent_has:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x19, #FI_PARENT]
    ldr x22, [x19, #FI_N]
    ldr x0, [x21, #TB_NCOL]
    add x0, x0, #1
    bl _dw_row
    mov x23, x0                     // a parent-shaped key row
    mov x24, #0
1:  cmp x24, x22
    b.hs 2f
    ldr x9, [x19, #FI_CCOLS]
    ldr x9, [x9, x24, lsl #3]
    mov x10, #SLOT_SIZE
    madd x9, x9, x10, x20
    ldr x25, [x19, #FI_PCOLS]
    ldr x25, [x25, x24, lsl #3]
    ldp x0, x1, [x9]
    ldr x2, [x9, #16]
    ldr x10, [x21, #TB_COLS]
    mov x11, #CO_SIZE
    madd x10, x25, x11, x10
    ldr x3, [x10, #CO_AFF]
    bl _dw_aff
    mov x10, #SLOT_SIZE
    madd x9, x25, x10, x23
    stp x0, x1, [x9]
    str x2, [x9, #16]
    add x24, x24, #1
    b 1b
2:  mov x0, x21
    ldr x1, [x19, #FI_PCOLS]
    mov x2, x23
    ldr x3, [x19, #FI_PCOLS]
    mov x4, x22
    bl matches
    cmp x0, #0
    cset x0, ne
    LEAVE

// LIST fkis_child(wt) — the table's own foreign keys
fkis_child:
    ENTER
    mov x19, x0
    ldr x9, [x19, #WT_FKLOADED]
    cbnz x9, 9f
    bl load_fks
9:  ldr x0, [x19, #WT_FKS]
    LEAVE

// LIST fkis_parent(wt) — foreign keys (of any table) that reference it
fkis_parent:
    ENTER
    mov x19, x0
    ldr x9, [x19, #WT_FKLOADED]
    cbnz x9, 9f
    bl load_fks
9:  ldr x0, [x19, #WT_REFBY]
    LEAVE

// void load_fks(wt)
load_fks:
    ENTER
    mov x19, x0
    mov x9, #1
    str x9, [x19, #WT_FKLOADED]
    ldr x20, [x19, #WT_TB]
    mov x21, #0                     // (the count of entries)
0:  mov x0, x21
    bl _dd_se_at
    cbz x0, 1f
    add x21, x21, #1
    b 0b
1:  cbz x21, 9f                     // every table, newest first, and its
    sub x21, x21, #1                // keys last-declared first (SQLite's
    mov x0, x21                     // fkey lists are built by prepending)
    bl _dd_se_at
    ldr x9, [x0, #SE_KIND]
    cmp x9, #SEK_TABLE
    b.ne 1b
    ldp x0, x1, [x0, #SE_NAME]
    bl _sql_find_table
    cbz x0, 1b
    mov x22, x0
    ldr x23, [x22, #TB_FKS]
    cbz x23, 1b
    ldr x24, [x23, #L_N]
2:  cbz x24, 1b
    sub x24, x24, #1
    ldr x10, [x23, #L_DATA]
    ldr x25, [x10, x24, lsl #3]
    ldp x0, x1, [x22, #TB_NAME]     // its own: child side
    ldp x2, x3, [x20, #TB_NAME]
    bl _sqlw_name_eq
    mov x26, x0
    cbz x26, 3f
    mov x0, x20
    mov x1, x25
    bl fki_new
    mov x1, x0
    ldr x0, [x19, #WT_FKS]
    bl _list_push
    str x0, [x19, #WT_FKS]
3:  ldp x0, x1, [x25, #FK_TABLE]    // referencing this table: parent side
    ldp x2, x3, [x20, #TB_NAME]
    bl _sqlw_name_eq
    cbz x0, 2b
    mov x0, x22
    cbz x26, 4f
    mov x0, x20
4:  mov x1, x25
    bl fki_new
    mov x1, x0
    ldr x0, [x19, #WT_REFBY]
    bl _list_push
    str x0, [x19, #WT_REFBY]
    b 2b
9:  LEAVE

// void _dw_fk_row(wt, old, new) — the row as a child
FN _dw_fk_row
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    bl fk_on
    cbz x0, 9f
    mov x0, x19
    bl fkis_child
    mov x22, x0
    cbz x22, 9f
    mov x23, #0
1:  ldr x9, [x22, #L_N]
    cmp x23, x9
    b.hs 9f
    ldr x10, [x22, #L_DATA]
    ldr x24, [x10, x23, lsl #3]
    add x23, x23, #1
    ldr x9, [x24, #FI_PARENT]
    cbz x9, 90f
    ldr x9, [x24, #FI_N]
    cbz x9, 1b
    cbz x20, 3f                     // UPDATE with the same key: nothing
    cbz x21, 3f
    mov x0, x20
    ldr x1, [x24, #FI_CCOLS]
    mov x2, x21
    ldr x3, [x24, #FI_CCOLS]
    ldr x4, [x24, #FI_N]
    bl key_eq
    cbnz x0, 1b
3:  cbz x20, 4f                     // the old key: a violation it held goes
    mov x0, x20
    ldr x1, [x24, #FI_CCOLS]
    ldr x2, [x24, #FI_N]
    bl key_null
    cbnz x0, 4f
    mov x0, x24
    mov x1, x20
    bl parent_has
    cbnz x0, 4f
    mov x0, x24
    mov x1, #-1
    bl bump
4:  cbz x21, 1b                     // the new key: a violation when no parent
    mov x0, x21
    ldr x1, [x24, #FI_CCOLS]
    ldr x2, [x24, #FI_N]
    bl key_null
    cbnz x0, 1b
    mov x0, x24
    mov x1, x21
    bl parent_has
    cbnz x0, 1b
    mov x0, x24
    mov x1, #1
    bl bump
    b 1b
9:  LEAVE
90: ldr x9, [x24, #FI_FK]
    ldp x1, x2, [x9, #FK_TABLE]
    LA x0, l_nosuch
    mov x3, #0
    bl _sql_msg
    bl _sql_throw

// void _dw_fk_parent(wt, old, new) — the row as a parent: its children
FN _dw_fk_parent
    ENTER
    sub sp, sp, #16
    mov x19, x0
    mov x20, x1
    mov x21, x2
    bl fk_on
    cbz x0, 99f
    mov x0, x19
    bl fkis_parent
    mov x22, x0
    cbz x22, 99f
    mov x23, #0
1:  ldr x9, [x22, #L_N]
    cmp x23, x9
    b.hs 99f
    ldr x10, [x22, #L_DATA]
    ldr x24, [x10, x23, lsl #3]
    add x23, x23, #1
    ldr x9, [x24, #FI_N]
    cbz x9, 1b
    cbz x20, 30f                    // INSERT
    cbz x21, 10f                    // DELETE
    mov x0, x20                     // UPDATE: only when the key changed
    ldr x1, [x24, #FI_PCOLS]
    mov x2, x21
    ldr x3, [x24, #FI_PCOLS]
    ldr x4, [x24, #FI_N]
    bl key_eq
    cbnz x0, 1b
10: // children of the old key
    mov x0, x20
    ldr x1, [x24, #FI_PCOLS]
    ldr x2, [x24, #FI_N]
    bl key_null
    cbnz x0, 30f
    ldr x0, [x24, #FI_CHILD]
    ldr x1, [x24, #FI_CCOLS]
    mov x2, x20
    ldr x3, [x24, #FI_PCOLS]
    ldr x4, [x24, #FI_N]
    bl matches
    mov x25, x0
    mov x26, x1
    cbz x25, 30f
    ldr x9, [x24, #FI_FK]           // the action
    ldr x10, [x9, #FK_ONDEL]
    cbz x21, 11f
    ldr x10, [x9, #FK_ONUPD]
11: ldrb w11, [x10]
    cmp w11, #'C'
    b.eq 20f
    cmp w11, #'S'
    b.eq 20f
    cmp w11, #'R'
    b.eq 90f
    mov x0, x24                     // NO ACTION: counted
    mov x1, x25
    bl bump
    b 30f
20: str x10, [sp]
    mov x0, x24
    mov x1, x26
    ldr x2, [sp]
    mov x3, x21
    bl act
30: // the new key: orphans it adopts
    cbz x21, 1b
    mov x0, x24
    bl pending
    cmp x0, #0
    b.le 1b
    mov x0, x21
    ldr x1, [x24, #FI_PCOLS]
    ldr x2, [x24, #FI_N]
    bl key_null
    cbnz x0, 1b
    ldr x0, [x24, #FI_CHILD]
    ldr x1, [x24, #FI_CCOLS]
    mov x2, x21
    ldr x3, [x24, #FI_PCOLS]
    ldr x4, [x24, #FI_N]
    bl matches
    neg x1, x0
    mov x0, x24
    bl bump
    b 1b
90: mov x0, #OE_ABORT               // RESTRICT: at once
    STQ x0, SQT_DW_OE, x9
    mov x0, #19
    LA x1, l_fkfail
    bl _sql_throw_code
99: add sp, sp, #16
    LEAVE

// void act(fki, children LIST, action cstr, new_parent | 0) — CASCADE /
// SET NULL / SET DEFAULT on the child rows (one trigger level down)
act:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    ldr x0, [x19, #FI_CHILD]
    bl _dw_wt
    mov x23, x0
    LDQ x9, SQT_DW_DEPTH
    add x9, x9, #1
    STQ x9, SQT_DW_DEPTH, x10
    LDQ x9, SQT_DB                 // (as a trigger: last_insert_rowid kept)
    ldr x9, [x9, #DB_LASTID]
    str x9, [sp, #-16]!
    mov x24, #0
1:  ldr x9, [x20, #L_N]
    cmp x24, x9
    b.hs 8f
    ldr x10, [x20, #L_DATA]
    ldr x25, [x10, x24, lsl #3]
    add x24, x24, #1
    ldr x0, [x23, #WT_NCOL]         // still there?
    add x0, x0, #1
    bl _dw_row
    mov x26, x0
    mov x0, x23
    mov x1, x25
    mov x2, x26
    bl _dw_load
    cbz x0, 1b
    ldrb w9, [x21]
    cmp w9, #'C'
    b.ne 3f
    cbnz x22, 3f
    mov x0, x23                     // ON DELETE CASCADE
    mov x1, x26
    mov x2, #0
    bl _dw_delete_row
    b 1b
3:  ldr x0, [x23, #WT_NCOL]         // the new child row
    add x0, x0, #1
    bl _dw_row
    mov x27, x0
    mov x1, x26
    ldr x2, [x23, #WT_NCOL]
    add x2, x2, #1
    bl _dw_copy
    mov x28, #0
4:  ldr x9, [x19, #FI_N]
    cmp x28, x9
    b.hs 6f
    ldr x9, [x19, #FI_CCOLS]
    ldr x9, [x9, x28, lsl #3]
    mov x10, #SLOT_SIZE
    madd x9, x9, x10, x27
    ldrb w11, [x21]
    cmp w11, #'C'
    b.ne 41f
    ldr x10, [x19, #FI_PCOLS]       // CASCADE (update): the new key
    ldr x10, [x10, x28, lsl #3]
    mov x11, #SLOT_SIZE
    madd x10, x10, x11, x22
    ldp x12, x13, [x10]
    ldr x14, [x10, #16]
    stp x12, x13, [x9]
    str x14, [x9, #16]
    b 5f
41: ldrb w11, [x21, #4]
    stp xzr, xzr, [x9]              // SET NULL
    str xzr, [x9, #16]
    cmp w11, #'D'
    b.ne 5f
    str x9, [sp, #-16]!             // SET DEFAULT
    ldr x9, [x19, #FI_CCOLS]
    ldr x1, [x9, x28, lsl #3]
    mov x0, x23
    bl _dw_default
    ldr x9, [sp], #16
    stp x0, x1, [x9]
    str x2, [x9, #16]
5:  add x28, x28, #1
    b 4b
6:  mov x0, x23
    mov x1, x26
    mov x2, x27
    mov x3, #0
    bl _dw_update_row
    b 1b
8:  ldr x9, [sp], #16
    LDQ x10, SQT_DB
    str x9, [x10, #DB_LASTID]
    LDQ x9, SQT_DW_DEPTH
    sub x9, x9, #1
    STQ x9, SQT_DW_DEPTH, x10
    LEAVE

// void _dw_fk_stmt_end() — immediate violations left: the statement fails
FN _dw_fk_stmt_end
    LDQ x9, SQT_DW_FKIMM
    cmp x9, #0
    b.gt 1f
    ret
1:  mov x0, #OE_ABORT
    STQ x0, SQT_DW_OE, x9
    mov x0, #19
    LA x1, l_fkfail
    b _sql_throw_code

// void _dw_fk_drop(se) — DROP TABLE with foreign_keys on: its rows are
// deleted first (actions, counts), immediate violations fail the DROP
FN _dw_fk_drop
    ENTER
    mov x19, x0
    bl fk_on
    cbz x0, 9f
    ldp x0, x1, [x19, #SE_NAME]
    bl _sql_find_table
    cbz x0, 9f
    bl _dw_wt
    mov x20, x0
    bl _dd_rows
    mov x21, x0
    cbz x21, 8f
    mov x22, #0
1:  ldr x9, [x21, #L_N]
    cmp x22, x9
    b.hs 8f
    ldr x10, [x21, #L_DATA]
    ldr x1, [x10, x22, lsl #3]
    add x22, x22, #1
    mov x0, x20
    bl _dw_raw_delete_fk
    b 1b
8:  bl _dw_fk_stmt_end
9:  LEAVE

// void _dw_raw_delete_fk(wt, row) — delete without triggers, FK aware
_dw_raw_delete_fk:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x2, #0
    bl _dw_fk_row
    mov x0, x19
    mov x1, x20
    bl _dw_raw_delete
    mov x0, x19
    mov x1, x20
    mov x2, #0
    bl _dw_fk_parent
    LEAVE
