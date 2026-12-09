// ============================================================================
//  ALTER TABLE (AArch64) — D4 part B: RENAME TO, RENAME COLUMN, ADD COLUMN,
//  DROP COLUMN. The stored CREATE statements are rewritten token by token
//  (identifiers equal to the old name get the new one; SQLite's renameEdit
//  works on the parse tree, so a column of another table with the same name
//  in a view or trigger is renamed here too — see ENGINE.md).
//  Contract: framework/View/ENGINE.md, "SQL engine — writes".
// ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"

SECTION_CSTRING
l_empty:    .asciz ""
l_q:        .asciz "\""
l_nosuchtab: .asciz "no such table: "
l_sysalt1:  .asciz "table "
l_sysalt2:  .asciz " may not be altered"
l_master:   .asciz "sqlite_master"
l_viewalt1: .asciz "view "
l_taken:    .asciz "there is already another table or index with this name: "
l_reserved: .asciz "object name reserved for internal use: "
l_nocol:    .asciz "no such column: \""
l_dupcol:   .asciz "duplicate column name: "
l_addview:  .asciz "Cannot add a column to a view"
l_addpk:    .asciz "Cannot add a PRIMARY KEY column"
l_adduq:    .asciz "Cannot add a UNIQUE column"
l_addnn:    .asciz "Cannot add a NOT NULL column with default value NULL"
l_droppk:   .asciz "cannot drop PRIMARY KEY column: \""
l_dropuq:   .asciz "cannot drop UNIQUE column: \""
l_dropone:  .asciz "cannot drop column \""
l_dropone2: .asciz "\": no other columns exist"
l_ixerr1:   .asciz "error in index "
l_ixerr2:   .asciz " after drop column: no such column: "
l_comma:    .asciz ", "
l_autoidx:  .asciz "sqlite_autoindex_"
l_seq:      .asciz "sqlite_sequence"
l_errtab:   .asciz "error in table "
l_afterren: .asciz " after rename: duplicate column name: "
l_afterdrop: .asciz " after drop column: no such column: "

SECTION_TEXT

// (cstr, n) rewrite(sql, len, old, olen, repl_cstr) — identifiers equal to
// old replaced; n = how many
rewrite:
    ENTER
    sub sp, sp, #16
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    str x4, [sp]
    str xzr, [sp, #8]
    mov x0, x19
    mov x1, x20
    bl _sql_lex
    mov x23, x0                     // tokens
    LA x24, l_empty                 // out
    mov x25, x19                    // copied up to
1:  ldr x9, [x23, #TK_TYPE]
    cbz x9, 8f
    cmp x9, #T_QID
    b.hi 7f
    cmp x9, #T_ID
    b.lo 7f
    ldp x0, x1, [x23, #TK_PTR]
    mov x2, x21
    mov x3, x22
    bl _sqlw_name_eq
    cbz x0, 7f
    mov x0, x24
    mov x1, x25
    ldr x2, [x23, #TK_SRC]
    sub x2, x2, x25
    ldr x3, [sp]
    bl _sql_msg
    mov x24, x0
    ldp x9, x10, [x23, #TK_SRC]
    add x25, x9, x10
    ldr x9, [sp, #8]
    add x9, x9, #1
    str x9, [sp, #8]
7:  add x23, x23, #TK_SIZE
    b 1b
8:  mov x0, x24
    mov x1, x25
    add x2, x19, x20
    sub x2, x2, x25
    mov x3, #0
    bl _sql_msg
    ldr x1, [sp, #8]
    add sp, sp, #16
    LEAVE

// cstr quoted(ptr, len) — "name" ("" doubled)
quoted:
    ENTER
    mov x19, x0
    mov x20, x1
    lsl x0, x20, #1
    add x0, x0, #3
    bl _sql_alloc
    mov x21, x0
    mov w9, #'"'
    strb w9, [x21]
    mov x10, #1
    mov x11, #0
1:  cmp x11, x20
    b.hs 2f
    ldrb w12, [x19, x11]
    strb w12, [x21, x10]
    add x10, x10, #1
    add x11, x11, #1
    cmp w12, #'"'
    b.ne 1b
    strb w12, [x21, x10]
    add x10, x10, #1
    b 1b
2:  strb w9, [x21, x10]
    mov x0, x21
    LEAVE

// TB* alter_target(ws) — the table (errors as SQLite)
alter_target:
    ENTER
    mov x19, x0
    ldp x0, x1, [x19, #WS_NAME]
    bl _sql_find_table
    cbz x0, 90f
    mov x20, x0
    ldp x0, x1, [x20, #TB_NAME]
    bl _dd_reserved
    cbnz x0, 91f
    mov x0, x20
    LEAVE
90: LA x0, l_nosuchtab
    ldp x1, x2, [x19, #WS_NAME]
    mov x3, #0
    bl _dd_thr
91: LA x0, l_sysalt1
    ldp x1, x2, [x20, #TB_NAME]
    ldr x9, [x20, #TB_ROOT]
    cmp x9, #1
    b.ne 1f
    LA x1, l_master
    mov x2, #13
1:  LA x3, l_sysalt2
    bl _dd_thr

// LIST changed_rows(old ptr, len, repl, tbl ptr, len, mode) — schema rows
// rewritten (mode 0: every entry; 1: entries on the table and views)
// (6 arguments; the table name doubles as the "on the table" test)
changed_rows:
    ENTER
    sub sp, sp, #48
    stp x0, x1, [sp]
    str x2, [sp, #16]
    stp x3, x4, [sp, #24]
    str x5, [sp, #40]
    mov x19, #0                     // LIST
    mov x20, #0
1:  mov x0, x20
    bl _dd_se_at
    cbz x0, 9f
    add x20, x20, #1
    mov x21, x0
    ldr x9, [x21, #SE_SQL]
    cbz x9, 1b
    ldr x9, [sp, #40]
    cbz x9, 3f
    ldp x0, x1, [x21, #SE_TBL]      // mode 1: on the table, or a view
    ldp x2, x3, [sp, #24]
    bl _sqlw_name_eq
    cbnz x0, 3f
    ldr x9, [x21, #SE_KIND]
    cmp x9, #SEK_VIEW
    b.ne 1b
    ldp x0, x1, [x21, #SE_SQL]      // ... that names the table
    ldp x2, x3, [sp, #24]
    LA x4, l_empty
    bl rewrite
    cbz x1, 1b
3:  ldp x0, x1, [x21, #SE_SQL]
    ldp x2, x3, [sp]
    ldr x4, [sp, #16]
    bl rewrite
    cbz x1, 1b
    mov x22, x0
    mov x0, x21
    bl _dd_se_row
    mov x23, x0
    mov x0, x22
    bl _str_len
    mov x3, x0
    mov x2, x22
    mov x0, x23
    mov x1, #4
    bl _dd_set_text
    mov x0, x19
    mov x1, x23
    bl _list_push
    mov x19, x0
    b 1b
9:  mov x0, x19
    add sp, sp, #48
    LEAVE

// void put_all(list)
put_all:
    ENTER
    mov x19, x0
    cbz x19, 9f
    mov x20, #0
1:  ldr x9, [x19, #L_N]
    cmp x20, x9
    b.hs 9f
    ldr x10, [x19, #L_DATA]
    ldr x0, [x10, x20, lsl #3]
    add x20, x20, #1
    bl _dd_sch_put
    b 1b
9:  LEAVE

// bool slot_name_eq(row, i, ptr, len) — a TEXT slot equal (case-insensitive)
slot_name_eq:
    mov x9, #24
    madd x9, x1, x9, x0
    ldr x10, [x9]
    cmp x10, #V_STR
    b.ne 8f
    mov x10, x2
    mov x11, x3
    ldr x0, [x9, #8]
    ldr x1, [x9, #16]
    mov x2, x10
    mov x3, x11
    b _sqlw_name_eq
8:  mov x0, #0
    ret

// void _dd_rename(ws) — ALTER TABLE t RENAME TO u
FN _dd_rename
    ENTER
    mov x19, x0
    bl alter_target
    mov x20, x0
    ldp x0, x1, [x19, #WS_NAME2]
    bl _dd_reserved
    cbnz x0, 91f
    ldp x0, x1, [x19, #WS_NAME2]
    bl _dd_find
    cbnz x0, 90f
    ldp x0, x1, [x19, #WS_NAME2]
    bl quoted
    mov x2, x0
    ldp x0, x1, [x20, #TB_NAME]
    ldp x3, x4, [x20, #TB_NAME]
    mov x5, #0
    bl changed_rows
    mov x21, x0                     // + rows on the table (names, tbl_name)
    mov x22, #0
1:  mov x0, x22
    bl _dd_se_at
    cbz x0, 5f
    add x22, x22, #1
    mov x23, x0
    ldp x0, x1, [x23, #SE_TBL]
    ldp x2, x3, [x20, #TB_NAME]
    bl _sqlw_name_eq
    cbz x0, 1b
    mov x24, #0                     // already rewritten?
    cbz x21, 3f
2:  ldr x9, [x21, #L_N]
    cmp x24, x9
    b.hs 3f
    ldr x10, [x21, #L_DATA]
    ldr x25, [x10, x24, lsl #3]
    add x24, x24, #1
    ldr x9, [x25, #5 * 24 + 8]
    ldr x10, [x23, #SE_ROWID]
    cmp x9, x10
    b.ne 2b
    b 4f
3:  mov x0, x23
    bl _dd_se_row
    mov x25, x0
    mov x1, x0
    mov x0, x21
    bl _list_push
    mov x21, x0
4:  mov x0, x25                     // tbl_name; the table's own name
    mov x1, #2
    ldp x2, x3, [x19, #WS_NAME2]
    bl _dd_set_text
    mov x0, x25
    mov x1, #1
    ldp x2, x3, [x20, #TB_NAME]
    bl slot_name_eq
    cbz x0, 41f
    mov x0, x25
    mov x1, #1
    ldp x2, x3, [x19, #WS_NAME2]
    bl _dd_set_text
    b 1b
41: ldr x9, [x23, #SE_SQL]          // sqlite_autoindex_<old>_N
    cbnz x9, 1b
    ldp x9, x10, [x23, #SE_NAME]
    ldr x11, [x20, #TB_NLEN]
    add x11, x11, #17
    add x1, x9, x11                 // "_N"
    sub x2, x10, x11
    LA x0, l_autoidx
    ldp x1, x2, [x19, #WS_NAME2]
    mov x3, #0
    bl _sql_msg
    mov x26, x0
    ldp x9, x10, [x23, #SE_NAME]
    ldr x11, [x20, #TB_NLEN]
    add x11, x11, #17
    add x1, x9, x11
    sub x2, x10, x11
    mov x0, x26
    mov x3, #0
    bl _sql_msg
    mov x26, x0
    bl _str_len
    mov x3, x0
    mov x2, x26
    mov x0, x25
    mov x1, #1
    bl _dd_set_text
    b 1b
5:  mov x0, x21
    bl put_all
    LA x0, l_seq                    // sqlite_sequence: the name
    mov x1, #15
    bl _sql_find_table
    cbz x0, 8f
    bl _dw_wt
    mov x22, x0
    bl _dd_rows
    mov x23, x0
    cbz x23, 8f
    mov x24, #0
6:  ldr x9, [x23, #L_N]
    cmp x24, x9
    b.hs 8f
    ldr x10, [x23, #L_DATA]
    ldr x25, [x10, x24, lsl #3]
    add x24, x24, #1
    mov x0, x25
    mov x1, #0
    ldp x2, x3, [x20, #TB_NAME]
    bl slot_name_eq
    cbz x0, 6b
    mov x0, x25
    mov x1, #0
    ldp x2, x3, [x19, #WS_NAME2]
    bl _dd_set_text
    mov x0, x22
    mov x1, x25
    bl _dw_table_put
    b 6b
8:  bl _dd_done
    LEAVE
90: LA x0, l_taken
    ldp x1, x2, [x19, #WS_NAME2]
    mov x3, #0
    bl _dd_thr
91: LA x0, l_reserved
    ldp x1, x2, [x19, #WS_NAME2]
    mov x3, #0
    bl _dd_thr

// void _dd_rename_col(ws) — ALTER TABLE t RENAME COLUMN a TO b
FN _dd_rename_col
    ENTER
    mov x19, x0
    bl alter_target
    mov x20, x0
    ldr x9, [x20, #TB_FLAGS]
    tst x9, #TBF_VIEW
    b.ne 92f
    mov x0, x20
    ldp x1, x2, [x19, #WS_NAME2]
    bl _sql_tb_col
    tbnz x0, #63, 90f
    mov x0, x20
    ldp x1, x2, [x19, #WS_NAME3]
    bl _sql_tb_col
    tbz x0, #63, 91f
    LA x0, l_empty
    ldp x1, x2, [x19, #WS_NAME3]
    bl _dd_ident
    mov x2, x0
    ldp x0, x1, [x19, #WS_NAME2]
    ldp x3, x4, [x20, #TB_NAME]
    mov x5, #1
    bl changed_rows
    bl put_all
    bl _dd_done
    LEAVE
90: LA x0, l_nocol
    ldp x1, x2, [x19, #WS_NAME2]
    LA x3, l_q
    bl _dd_thr
91: LA x0, l_errtab                 // error in table t after rename: ...
    ldp x1, x2, [x20, #TB_NAME]
    LA x3, l_afterren
    bl _sql_msg
    ldp x1, x2, [x19, #WS_NAME3]
    mov x3, #0
    bl _dd_thr
92: LA x0, l_viewalt1
    ldp x1, x2, [x20, #TB_NAME]
    LA x3, l_sysalt2
    bl _dd_thr

// (open, close) parens(sql, len) — offsets of the definition's outer '(' and
// its matching ')'
parens:
    ENTER
    mov x19, x0
    bl _sql_lex
    mov x20, x0
    mov x21, #0                     // depth
    mov x22, #-1
1:  ldr x9, [x20, #TK_TYPE]
    cbz x9, 9f
    cmp x9, #T_OP
    b.ne 7f
    ldr x10, [x20, #TK_AUX]
    cmp x10, #O_LP
    b.ne 2f
    cbnz x21, 11f
    ldr x22, [x20, #TK_SRC]
    sub x22, x22, x19
11: add x21, x21, #1
    b 7f
2:  cmp x10, #O_RP
    b.ne 7f
    sub x21, x21, #1
    cbnz x21, 7f
    ldr x1, [x20, #TK_SRC]
    sub x1, x1, x19
    mov x0, x22
    LEAVE
7:  add x20, x20, #TK_SIZE
    b 1b
9:  mov x0, #0
    mov x1, #0
    LEAVE

// void _dd_add_col(ws) — ALTER TABLE t ADD [COLUMN] def
FN _dd_add_col
    ENTER
    mov x19, x0
    bl alter_target
    mov x20, x0
    ldr x9, [x20, #TB_FLAGS]
    tst x9, #TBF_VIEW
    b.ne 90f
    ldr x21, [x19, #WS_AUX]         // the one-column TB of the definition
    ldr x22, [x21, #TB_COLS]
    mov x0, x20
    ldp x1, x2, [x22, #CO_NAME]
    bl _sql_tb_col
    tbz x0, #63, 95f
    ldr x9, [x21, #TB_UNIQ]
    cbz x9, 2f
    ldr x10, [x9, #L_DATA]          // a PRIMARY KEY / UNIQUE constraint
    ldr x10, [x10]
    ldr x0, [x10]
    LSTR x1, "pk"
    bl _str_cmp_eq
    cbnz x0, 91f
    b 92f
2:  ldr x9, [x22, #CO_FLAGS]        // NOT NULL without a default: only on
    tst x9, #COF_NOTNULL            // an empty table
    b.eq 3f
    ldr x9, [x22, #CO_DFLT]
    cbnz x9, 3f
    ldr x9, [x22, #CO_FLAGS]
    tst x9, #COF_GEN
    b.ne 3f
    mov x0, x20
    bl _dw_wt
    bl _dd_rows
    cbnz x0, 93f
3:  ldr x9, [x20, #TB_SE]           // the new text: ", def" before the last ')'
    ldp x23, x24, [x9, #SE_SQL]
    mov x0, x23
    mov x1, x24
    bl parens
    mov x25, x1
    LA x0, l_empty
    mov x1, x23
    mov x2, x25
    LA x3, l_comma
    bl _sql_msg
    ldp x1, x2, [x19, #WS_DEF]
    mov x3, #0
    bl _sql_msg
    add x1, x23, x25
    sub x2, x24, x25
    mov x3, #0
    bl _sql_msg
    mov x25, x0
    ldr x0, [x20, #TB_SE]
    bl _dd_se_row
    mov x26, x0
    mov x0, x25
    bl _str_len
    mov x3, x0
    mov x2, x25
    mov x0, x26
    mov x1, #4
    bl _dd_set_text
    mov x0, x26
    bl _dd_sch_put
    bl _dd_done
    LEAVE
90: LA x0, l_addview
    bl _sql_throw
91: LA x0, l_addpk
    bl _sql_throw
92: LA x0, l_adduq
    bl _sql_throw
93: LA x0, l_addnn
    bl _sql_throw
95: LA x0, l_dupcol
    ldp x1, x2, [x22, #CO_NAME]
    mov x3, #0
    bl _dd_thr

// void _dd_drop_col(ws) — ALTER TABLE t DROP [COLUMN] c
FN _dd_drop_col
    ENTER
    sub sp, sp, #16
    mov x19, x0
    bl alter_target
    mov x20, x0
    mov x0, x20
    ldp x1, x2, [x19, #WS_NAME2]
    bl _sql_tb_col
    tbnz x0, #63, 90f
    mov x21, x0                     // the column
    ldr x9, [x20, #TB_COLS]
    mov x10, #CO_SIZE
    madd x22, x21, x10, x9
    ldr x9, [x22, #CO_PK]
    cbnz x9, 91f
    ldr x9, [x20, #TB_NCOL]
    cmp x9, #1
    b.ls 93f
    ldr x23, [x20, #TB_IDX]         // indexes on it
    cbz x23, 3f
    mov x24, #0
1:  ldr x9, [x23, #L_N]
    cmp x24, x9
    b.hs 3f
    ldr x10, [x23, #L_DATA]
    ldr x25, [x10, x24, lsl #3]
    add x24, x24, #1
    mov x26, #0
2:  ldr x9, [x25, #IX_NKEY]
    cmp x26, x9
    b.hs 1b
    ldr x9, [x25, #IX_COLS]
    ldr x9, [x9, x26, lsl #3]
    add x26, x26, #1
    cmp x9, x21
    b.ne 2b
    ldr x9, [x25, #IX_ORIGIN]       // a UNIQUE constraint / an index
    ldrb w9, [x9]
    cmp w9, #'u'
    b.ne 21f
    mov x0, x20                     // the column's own UNIQUE, or a table
    mov x1, x21                     // constraint naming it
    bl uq_of_col
    cbnz x0, 92f
    LA x0, l_errtab
    ldp x1, x2, [x20, #TB_NAME]
    LA x3, l_afterdrop
    bl _sql_msg
    ldp x1, x2, [x22, #CO_NAME]
    mov x3, #0
    bl _dd_thr
21: LA x0, l_ixerr1
    ldp x1, x2, [x25, #IX_NAME]
    LA x3, l_ixerr2
    bl _sql_msg
    ldp x1, x2, [x22, #CO_NAME]
    mov x3, #0
    bl _dd_thr
3:  // the rows, read with the old layout
    mov x0, x20
    bl _dw_wt
    bl _dd_rows
    str x0, [sp]
    // the text: the definition (and the separating comma) taken out
    ldr x9, [x20, #TB_SE]
    ldp x23, x24, [x9, #SE_SQL]
    mov x0, x23
    mov x1, x24
    mov x2, x21
    ldr x3, [x20, #TB_NCOL]
    bl col_cut
    mov x25, x0                     // cut from
    mov x26, x1                     // cut to
    LA x0, l_empty
    mov x1, x23
    mov x2, x25
    mov x3, #0
    bl _sql_msg
    add x1, x23, x26
    sub x2, x24, x26
    mov x3, #0
    bl _sql_msg
    mov x25, x0
    ldr x0, [x20, #TB_SE]
    bl _dd_se_row
    mov x26, x0
    mov x0, x25
    bl _str_len
    mov x3, x0
    mov x2, x25
    mov x0, x26
    mov x1, #4
    bl _dd_set_text
    mov x0, x26
    bl _dd_sch_put
    ldr x27, [sp]                   // the old rows
    ldr x28, [x20, #TB_NCOL]        // old column count
    bl _dd_done
    // every row again without the column (the table b-tree only)
    ldp x0, x1, [x19, #WS_NAME]
    bl _sql_find_table
    bl _dw_wt
    mov x23, x0
    cbz x27, 9f
    mov x24, #0
5:  ldr x9, [x27, #L_N]
    cmp x24, x9
    b.hs 9f
    ldr x10, [x27, #L_DATA]
    ldr x25, [x10, x24, lsl #3]
    add x24, x24, #1
    mov x0, x28
    bl _dw_row
    mov x26, x0
    mov x9, #0                      // old slot
    mov x10, #0                     // new slot
6:  cmp x9, x28
    b.hi 7f
    cmp x9, x21
    b.eq 61f
    mov x11, #SLOT_SIZE
    madd x12, x9, x11, x25
    madd x13, x10, x11, x26
    ldp x14, x15, [x12]
    stp x14, x15, [x13]
    ldr x14, [x12, #16]
    str x14, [x13, #16]
    add x10, x10, #1
61: add x9, x9, #1
    b 6b
7:  mov x0, x23
    mov x1, x26
    bl _dw_table_put
    b 5b
9:  add sp, sp, #16
    LEAVE
90: LA x0, l_nocol
    ldp x1, x2, [x19, #WS_NAME2]
    LA x3, l_q
    bl _dd_thr
91: LA x0, l_droppk
    ldp x1, x2, [x22, #CO_NAME]
    LA x3, l_q
    bl _dd_thr
92: LA x0, l_dropuq
    ldp x1, x2, [x22, #CO_NAME]
    LA x3, l_q
    bl _dd_thr
93: LA x0, l_dropone
    ldp x1, x2, [x22, #CO_NAME]
    LA x3, l_dropone2
    bl _dd_thr

// (from, to) col_cut(sql, len, col) — the byte range ALTER TABLE DROP COLUMN
// removes: the column's definition up to the next one; the last column's
// from the comma before it to its end (SQLite's sqlite3AlterDropColumn)
col_cut:
    ENTER
    sub sp, sp, #16
    mov x19, x0
    mov x20, x1
    mov x21, x2
    sub x3, x3, #1
    str x3, [sp]                    // the last column
    bl _sql_lex
    mov x22, x0
    mov x23, #0                     // depth
    mov x24, #0                     // segment
    mov x25, #-1                    // start of segment col
    mov x26, #-1                    // comma before it
    mov x27, #-1                    // end of its last token
    mov x28, #0                     // 1: at the start of a segment
1:  ldr x9, [x22, #TK_TYPE]
    cbz x9, 9f
    ldr x10, [x22, #TK_SRC]
    sub x10, x10, x19               // token offset
    ldr x11, [x22, #TK_SLEN]
    cmp x9, #T_OP
    b.ne 4f
    ldr x12, [x22, #TK_AUX]
    cmp x12, #O_LP
    b.ne 2f
    add x23, x23, #1
    cmp x23, #1
    b.ne 4f
    mov x28, #1
    b 8f
2:  cmp x12, #O_RP
    b.ne 3f
    sub x23, x23, #1
    cbz x23, 9f
    b 4f
3:  cmp x12, #O_COMMA
    b.ne 4f
    cmp x23, #1
    b.ne 4f
    add x24, x24, #1                // a new segment
    mov x28, #1
    cmp x24, x21
    b.ne 31f
    mov x26, x10                    // the comma before our column
31: add x13, x21, #1
    cmp x24, x13
    b.ne 8f
    ldr x13, [sp]
    cmp x21, x13
    b.eq 8f
    mov x0, x25                     // the next definition starts: done
    ldr x9, [x22, #TK_SIZE + TK_SRC]
    sub x1, x9, x19
    add sp, sp, #16
    LEAVE
4:  cmp x24, x21                    // a token of a segment
    b.ne 8f
    cbz x28, 5f
    mov x25, x10
5:  add x27, x10, x11
8:  cmp x9, #T_OP                   // (start flag: off after any token but '(' / ',')
    b.ne 81f
    ldr x12, [x22, #TK_AUX]
    cmp x12, #O_LP
    b.eq 82f
    cmp x12, #O_COMMA
    b.eq 82f
81: mov x28, #0
82: add x22, x22, #TK_SIZE
    b 1b
9:  mov x0, x26                     // the last column: ", def"
    mov x1, x27
    add sp, sp, #16
    LEAVE

// bool uq_of_col(tb, col) — a column-level UNIQUE on the column (TB_UNIQ
// entries whose column list holds the CO itself, not a name token)
uq_of_col:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x19, #TB_UNIQ]
    cbz x21, 8f
    mov x22, #0
1:  ldr x9, [x21, #L_N]
    cmp x22, x9
    b.hs 8f
    ldr x10, [x21, #L_DATA]
    ldr x23, [x10, x22, lsl #3]
    add x22, x22, #1
    ldr x23, [x23, #8]              // the column list
    ldr x9, [x23, #L_N]
    cmp x9, #1
    b.ne 1b
    ldr x10, [x23, #L_DATA]
    ldr x24, [x10]
    ldr x9, [x24]
    cmp x9, #16                     // a TK* (table constraint)
    b.lo 1b
    mov x0, x19
    ldp x1, x2, [x24, #CO_NAME]
    bl _sql_tb_col
    cmp x0, x20
    b.ne 1b
    mov x0, #1
    LEAVE
8:  mov x0, #0
    LEAVE
