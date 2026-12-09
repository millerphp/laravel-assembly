// ============================================================================
//  SQL schema statements (AArch64) — D4 part B: CREATE TABLE / INDEX / VIEW
//  / TRIGGER, DROP, ALTER TABLE. The sqlite_schema rows hold the statement
//  text exactly as SQLite stores it; b-trees come from _bt_create_table.
//  Each statement bumps the schema cookie once and resets the resolver.
//  Contract: framework/View/ENGINE.md, "SQL engine — writes".
//
//    void _sqlw_ddl(ws)
//    LIST _dd_rows(wt)          every row of a table (copied), b-tree order
//    SE*  _dd_find(ptr, len)    sqlite_schema entry by name | 0
// ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"
.include "sqlthread.inc"

// sqlite_schema row slots
.equ SC_TYPE, 0
.equ SC_NAME, 1
.equ SC_TBL, 2
.equ SC_ROOT, 3
.equ SC_SQL, 4
.equ SC_ROWID, 5

SECTION_CSTRING
l_schema:    .asciz "sqlite_schema"
l_table:     .asciz "table"
l_index:     .asciz "index"
l_view:      .asciz "view"
l_trigger:   .asciz "trigger"
l_ct:        .asciz "CREATE TABLE "
l_ci:        .asciz "CREATE INDEX "
l_cui:       .asciz "CREATE UNIQUE INDEX "
l_cv:        .asciz "CREATE VIEW "
l_ctr:       .asciz "CREATE TRIGGER "
l_autoidx:   .asciz "sqlite_autoindex_"
l_us:        .asciz "_"
l_seq:       .asciz "sqlite_sequence"
l_seqsql:    .asciz "CREATE TABLE sqlite_sequence(name,seq)"
l_sqlite_:   .asciz "sqlite_"
l_reserved:  .asciz "object name reserved for internal use: "
l_exists:    .asciz " already exists"
l_sp:        .asciz " "
l_isidx:     .asciz "there is already an index named "
l_istab:     .asciz "there is already a table named "
l_dupcol:    .asciz "duplicate column name: "
l_twopk1:    .asciz "table \""
l_twopk2:    .asciz "\" has more than one primary key"
l_autoinc:   .asciz "AUTOINCREMENT is only allowed on an INTEGER PRIMARY KEY"
l_nopk:      .asciz "PRIMARY KEY missing on table "
l_nosuchtab: .asciz "no such table: "
l_nosuchmain: .asciz "no such table: main."
l_viewidx:   .asciz "views may not be indexed"
l_sysidx1:   .asciz "table "
l_sysidx2:   .asciz " may not be indexed"
l_sysdrop2:  .asciz " may not be dropped"
l_sysalt2:   .asciz " may not be altered"
l_master:    .asciz "sqlite_master"
l_trview1:   .asciz "cannot create "
l_trview2:   .asciz " trigger on view: "
l_trtab:     .asciz "cannot create INSTEAD OF trigger on table: "
l_before:    .asciz "BEFORE"
l_after:     .asciz "AFTER"
l_trsys:     .asciz "cannot create trigger on system table"
l_nosuchidx: .asciz "no such index: "
l_nosuchview: .asciz "no such view: "
l_nosuchtr:  .asciz "no such trigger: "
l_useview:   .asciz "use DROP VIEW to delete view "
l_usetab:    .asciz "use DROP TABLE to delete table "
l_autodrop:  .asciz "index associated with UNIQUE or PRIMARY KEY constraint cannot be dropped"
l_addview:   .asciz "Cannot add a column to a view"
l_addpk:     .asciz "Cannot add a PRIMARY KEY column"
l_adduq:     .asciz "Cannot add a UNIQUE column"
l_addnn:     .asciz "Cannot add a NOT NULL column with default value NULL"
l_addstored: .asciz "cannot add a STORED column"
l_addnc:     .asciz "Cannot add a column with non-constant default"
l_dropone:   .asciz "cannot drop column \""
l_dropone2:  .asciz "\": no other columns exist"
l_droppk:    .asciz "cannot drop PRIMARY KEY column: \""
l_dropuq:    .asciz "cannot drop UNIQUE column: \""
l_q:         .asciz "\""
l_nosuchcol: .asciz "no such column: \""
l_dupcol2:   .asciz "duplicate column name: "
l_ixerr1:    .asciz "error in index "
l_ixerr2:    .asciz " after drop column: no such column: "
l_comma:     .asciz ", "
l_lp:        .asciz "("
l_rp:        .asciz ")"
l_nl2:       .asciz "\n  "
l_nl:        .asciz "\n"
l_rpn:       .asciz "\n)"
l_ty_text:   .asciz " TEXT"
l_ty_num:    .asciz " NUM"
l_ty_int:    .asciz " INT"
l_ty_real:   .asciz " REAL"
l_empty:     .asciz ""
l_colon:     .asciz ":"
l_dot:       .asciz "."
l_colq:      .asciz ": \""
l_missdt:    .asciz "missing datatype for "
l_unkdt:     .asciz "unknown datatype for "
l_types:     .asciz "INT"
             .asciz "INTEGER"
             .asciz "REAL"
             .asciz "TEXT"
             .asciz "BLOB"
             .asciz "ANY"
             .byte 0

SECTION_TEXT

// pager pg() — leaf
pg:
    LDQ x0, SQT_DB
    ldr x0, [x0, #DB_PAGER]
    ret

// ok(err)
ok:
    cbnz x0, 1f
    ret
1:  b _dw_bt_ok

// cstr cat(prefix, ptr, len)
cat:
    mov x3, #0
    b _sql_msg

// noreturn thr(prefix, ptr, len, suffix)
thr:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _sql_msg
    bl _sql_throw

// bool reserved(ptr, len) — "sqlite_" prefix (case-insensitive)
reserved:
    cmp x1, #7
    b.lo 8f
    LA x2, l_sqlite_
    mov x9, #0
1:  cmp x9, #6
    b.hs 7f
    ldrb w10, [x0, x9]
    ldrb w11, [x2, x9]
    orr w10, w10, #0x20
    cmp w10, w11
    b.ne 8f
    add x9, x9, #1
    b 1b
7:  ldrb w10, [x0, #6]
    cmp w10, #'_'
    b.eq 9f
8:  mov x0, #0
    ret
9:  mov x0, #1
    ret

// SE* _dd_find(ptr, len)
FN _dd_find
    ENTER
    mov x19, x0
    mov x20, x1
    bl pg
    bl _schema_get
    mov x21, x0
    mov x0, x1
    bl ok
    mov x0, x21
    mov x1, x19
    mov x2, x20
    bl _schema_find
    LEAVE

// (SE*, i) se_at(i) — the i-th schema entry | 0
se_at:
    ENTER
    mov x19, x0
    bl pg
    bl _schema_get
    mov x20, x0
    mov x0, x1
    bl ok
    ldr x9, [x20, #SCH_COUNT]
    mov x0, #0
    cmp x19, x9
    b.hs 9f
    ldr x10, [x20, #SCH_ENTRIES]
    mov x11, #SE_SIZE
    madd x0, x19, x11, x10
9:  LEAVE

// WT* schema_wt()
schema_wt:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    LA x0, l_schema
    mov x1, #13
    bl _sql_find_table
    bl _dw_wt
    ldp x29, x30, [sp], #16
    ret

// void set_text(row, i, ptr, len) — leaf; ptr 0 = NULL
set_text:
    mov x9, #SLOT_SIZE
    madd x9, x1, x9, x0
    mov x10, #V_STR
    cmp x2, #0
    csel x10, x10, xzr, ne
    stp x10, x2, [x9]
    str x3, [x9, #16]
    ret

// void set_int(row, i, v) — leaf
set_int:
    mov x9, #SLOT_SIZE
    madd x9, x1, x9, x0
    mov x10, #V_INT
    stp x10, x2, [x9]
    str xzr, [x9, #16]
    ret

// slots* sch_row(type_cstr, name, nlen, root) — a new schema row (tbl_name =
// name, sql NULL)
sch_row:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x0, #6
    bl _dw_row
    mov x23, x0
    mov x0, x19
    bl _str_len
    mov x3, x0
    mov x2, x19
    mov x0, x23
    mov x1, #SC_TYPE
    bl set_text
    mov x0, x23
    mov x1, #SC_NAME
    mov x2, x20
    mov x3, x21
    bl set_text
    mov x0, x23
    mov x1, #SC_TBL
    mov x2, x20
    mov x3, x21
    bl set_text
    mov x0, x23
    mov x1, #SC_ROOT
    mov x2, x22
    bl set_int
    mov x0, x23
    LEAVE

// void sch_put(row) — insert with a new rowid (row[5] NULL) or replace
sch_put:
    ENTER
    mov x19, x0
    bl schema_wt
    mov x20, x0
    mov x9, #SLOT_SIZE * SC_ROWID
    ldr x10, [x19, x9]
    cbnz x10, 1f
    mov x0, x20
    bl _dw_new_rowid
    mov x2, x0
    mov x0, x19
    mov x1, #SC_ROWID
    bl set_int
1:  mov x0, x20
    mov x1, x19
    bl _dw_raw_insert
    LEAVE

// slots* se_row(se) — the schema row of an entry (for rewriting)
se_row:
    ENTER
    mov x19, x0
    mov x0, #6
    bl _dw_row
    mov x20, x0
    ldp x2, x3, [x19, #SE_TYPE]
    mov x1, #SC_TYPE
    bl set_text
    mov x0, x20
    mov x1, #SC_NAME
    ldp x2, x3, [x19, #SE_NAME]
    bl set_text
    mov x0, x20
    mov x1, #SC_TBL
    ldp x2, x3, [x19, #SE_TBL]
    bl set_text
    mov x0, x20
    mov x1, #SC_ROOT
    ldr x2, [x19, #SE_ROOT]
    bl set_int
    mov x0, x20
    mov x1, #SC_SQL
    ldp x2, x3, [x19, #SE_SQL]
    bl set_text
    mov x0, x20
    mov x1, #SC_ROWID
    ldr x2, [x19, #SE_ROWID]
    bl set_int
    mov x0, x20
    LEAVE

// void sch_del(se) — delete its schema row
sch_del:
    ENTER
    bl se_row
    mov x19, x0
    bl schema_wt
    mov x1, x19
    bl _dw_raw_delete
    LEAVE

// void ddl_done() — once per statement: schema cookie, caches
ddl_done:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl pg
    bl _pager_bump_schema_cookie
    bl ok
    LDQ x0, SQT_DB
    bl _sql_resolve_reset
    STQ xzr, SQT_DW_WTS, x9
    ldp x29, x30, [sp], #16
    ret

// LIST _dd_rows(wt) — every row (ncol + 1 slots, copied)
FN _dd_rows
    ENTER
    mov x19, x0
    mov x20, #0
    ldr x21, [x19, #WT_TB]
    bl pg
    mov x1, x0
    ldr x0, [x19, #WT_CUR]
    ldr x2, [x21, #TB_ROOT]
    ldr x9, [x21, #TB_FLAGS]
    tst x9, #TBF_WITHOUT_ROWID
    mov x3, #BT_TABLE
    mov x9, #BT_INDEX
    csel x3, x9, x3, ne
    bl _bt_cursor_init
    ldr x0, [x19, #WT_CUR]
    bl _bt_first
    mov x22, x1
    bl ok
1:  cbnz x22, 9f
    ldr x0, [x19, #WT_NCOL]
    add x0, x0, #1
    bl _dw_row
    mov x23, x0
    mov x0, x19
    mov x1, x23
    bl _dw_cur_row
    mov x24, #0
2:  ldr x9, [x19, #WT_NCOL]
    cmp x24, x9
    b.hi 3f
    mov x9, #SLOT_SIZE
    madd x0, x24, x9, x23
    bl _sql_persist
    add x24, x24, #1
    b 2b
3:  mov x0, x20
    mov x1, x23
    bl _list_push
    mov x20, x0
    ldr x0, [x19, #WT_CUR]
    bl _bt_next
    mov x22, x1
    bl ok
    b 1b
9:  mov x0, x20
    LEAVE

// --------------------------------------------------------------------------
//  dispatch
// --------------------------------------------------------------------------

// void _sqlw_ddl(ws)
FN _sqlw_ddl
    ENTER
    mov x19, x0
    ldr x9, [x19, #WS_KIND]
    cmp x9, #WSK_CTABLE
    b.eq 10f
    cmp x9, #WSK_CINDEX
    b.eq 11f
    cmp x9, #WSK_CVIEW
    b.eq 12f
    cmp x9, #WSK_CTRIGGER
    b.eq 13f
    cmp x9, #WSK_DTABLE
    b.eq 20f
    cmp x9, #WSK_DINDEX
    b.eq 21f
    cmp x9, #WSK_DVIEW
    b.eq 20f
    cmp x9, #WSK_DTRIGGER
    b.eq 23f
    cmp x9, #WSK_RENAME
    b.eq 30f
    cmp x9, #WSK_RENCOL
    b.eq 31f
    cmp x9, #WSK_ADDCOL
    b.eq 32f
    cmp x9, #WSK_DROPCOL
    b.eq 33f
    LEAVE
10: bl create_table
    LEAVE
11: bl create_index
    LEAVE
12: bl create_view
    LEAVE
13: bl create_trigger
    LEAVE
20: bl drop_table
    LEAVE
21: bl drop_index
    LEAVE
23: bl drop_trigger
    LEAVE
30: bl _dd_rename
    LEAVE
31: bl _dd_rename_col
    LEAVE
32: bl _dd_add_col
    LEAVE
33: bl _dd_drop_col
    LEAVE

// bool name_taken(ws, kind_is_index) — an object with WS_NAME exists:
// IF NOT EXISTS → 1 (nothing to do); else the error SQLite gives
name_taken:
    ENTER
    mov x19, x0
    mov x20, x1
    ldp x0, x1, [x19, #WS_NAME]
    bl reserved
    cbz x0, 1f
    ldp x1, x2, [x19, #WS_NAME]
    LA x0, l_reserved
    mov x3, #0
    bl thr
1:  ldp x0, x1, [x19, #WS_NAME]
    bl _dd_find
    cbz x0, 9f
    mov x21, x0
    ldr x9, [x21, #SE_KIND]         // the same kind: "<type> x already exists"
    cmp x9, #SEK_TRIGGER            // (triggers: a name space of their own)
    b.eq 9f
    cmp x9, #SEK_INDEX
    cset x10, eq
    cmp x10, x20
    b.ne 5f
    ldr x9, [x19, #WS_FLAGS]
    tst x9, #WSF_IFEXISTS
    b.ne 8f
3:  ldp x1, x2, [x21, #SE_TYPE]
    LA x0, l_empty
    LA x3, l_sp
    bl _sql_msg
    ldp x1, x2, [x19, #WS_NAME]
    LA x3, l_exists
    bl thr
5:  cbnz x20, 6f                    // a table / index clash (even with
    LA x0, l_isidx                  // IF NOT EXISTS)
    ldp x1, x2, [x19, #WS_NAME]
    mov x3, #0
    bl thr
6:  LA x0, l_istab
    ldp x1, x2, [x19, #WS_NAME]
    mov x3, #0
    bl thr
8:  mov x0, #1
    LEAVE
9:  mov x0, #0
    LEAVE

// --------------------------------------------------------------------------
//  CREATE TABLE
// --------------------------------------------------------------------------

// void check_table(tb) — the errors SQLite's parser gives
check_table:
    ENTER
    mov x19, x0
    mov x20, #1                     // duplicate column names
1:  ldr x9, [x19, #TB_NCOL]
    cmp x20, x9
    b.hs 4f
    mov x21, #0
2:  cmp x21, x20
    b.hs 3f
    ldr x9, [x19, #TB_COLS]
    mov x10, #CO_SIZE
    madd x11, x20, x10, x9
    madd x12, x21, x10, x9
    ldp x0, x1, [x11, #CO_NAME]
    ldp x2, x3, [x12, #CO_NAME]
    bl _sqlw_name_eq
    cbnz x0, 90f
    add x21, x21, #1
    b 2b
3:  add x20, x20, #1
    b 1b
4:  ldr x21, [x19, #TB_UNIQ]        // primary keys
    mov x22, #0
    cbz x21, 6f
    mov x20, #0
5:  ldr x9, [x21, #L_N]
    cmp x20, x9
    b.hs 6f
    ldr x10, [x21, #L_DATA]
    ldr x10, [x10, x20, lsl #3]
    add x20, x20, #1
    ldr x0, [x10]
    LSTR x1, "pk"
    bl _str_cmp_eq
    add x22, x22, x0
    b 5b
6:  cmp x22, #1
    b.hi 91f
    ldr x9, [x19, #TB_FLAGS]
    tst x9, #TBF_AUTOINC
    b.eq 7f
    ldr x10, [x19, #TB_IPK]
    tbnz x10, #63, 92f
    tst x9, #TBF_WITHOUT_ROWID
    b.ne 92f
7:  ldr x9, [x19, #TB_FLAGS]
    tst x9, #TBF_WITHOUT_ROWID
    b.eq 8f
    cbz x22, 93f
8:  ldr x9, [x19, #TB_FLAGS]        // STRICT: INT INTEGER REAL TEXT BLOB ANY
    tst x9, #TBF_STRICT
    b.eq 89f
    mov x20, #0
81: ldr x9, [x19, #TB_NCOL]
    cmp x20, x9
    b.hs 89f
    ldr x9, [x19, #TB_COLS]
    mov x10, #CO_SIZE
    madd x21, x20, x10, x9
    add x20, x20, #1
    ldp x0, x1, [x21, #CO_TYPE]
    cbz x1, 94f
    LA x22, l_types
82: ldrb w9, [x22]
    cbz w9, 95f
    ldp x0, x1, [x21, #CO_TYPE]
    mov x2, x22
    bl _sqlw_name_eq_cstr
    cbnz x0, 81b
    mov x0, x22
    bl _str_len
    add x22, x22, x0
    add x22, x22, #1
    b 82b
89: LEAVE
94: ldp x1, x2, [x19, #TB_NAME]
    LA x0, l_missdt
    LA x3, l_dot
    bl _sql_msg
    ldp x1, x2, [x21, #CO_NAME]
    mov x3, #0
    bl thr
95: ldp x1, x2, [x19, #TB_NAME]
    LA x0, l_unkdt
    LA x3, l_dot
    bl _sql_msg
    ldp x1, x2, [x21, #CO_NAME]
    LA x3, l_colq
    bl _sql_msg
    ldp x1, x2, [x21, #CO_TYPE]
    LA x3, l_q
    bl thr
90: ldr x9, [x19, #TB_COLS]
    mov x10, #CO_SIZE
    madd x11, x20, x10, x9
    ldp x1, x2, [x11, #CO_NAME]
    LA x0, l_dupcol
    mov x3, #0
    bl thr
91: ldp x1, x2, [x19, #TB_NAME]
    LA x0, l_twopk1
    LA x3, l_twopk2
    bl thr
92: LA x0, l_autoinc
    bl _sql_throw
93: ldp x1, x2, [x19, #TB_NAME]
    LA x0, l_nopk
    mov x3, #0
    bl thr

// (ptr, len) autoidx_name(tbl ptr, len, n) — sqlite_autoindex_<t>_<n>
autoidx_name:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    LA x0, l_autoidx
    mov x1, x19
    mov x2, x20
    LA x3, l_us
    bl _sql_msg
    mov x22, x0
    mov x0, x21
    bl _sql_int_text
    mov x2, x1
    mov x1, x0
    mov x0, x22
    bl cat
    mov x19, x0
    bl _str_len
    mov x1, x0
    mov x0, x19
    LEAVE

// void table_rows(tb, sql ptr, len) — the table's b-tree and schema rows,
// its autoindexes, sqlite_sequence for AUTOINCREMENT
table_rows:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    bl pg
    ldr x9, [x19, #TB_FLAGS]
    tst x9, #TBF_WITHOUT_ROWID
    mov x1, #BT_TABLE
    mov x9, #BT_INDEX
    csel x1, x9, x1, ne
    bl _bt_create_table
    mov x22, x0
    mov x0, x1
    bl ok
    str x22, [x19, #TB_ROOT]
    LA x0, l_table
    ldp x1, x2, [x19, #TB_NAME]
    mov x3, x22
    bl sch_row
    mov x23, x0
    LA x0, l_ct
    mov x1, x20
    mov x2, x21
    bl cat
    mov x20, x0
    bl _str_len
    mov x3, x0
    mov x2, x20
    mov x0, x23
    mov x1, #SC_SQL
    bl set_text
    mov x0, x23
    bl sch_put
    ldr x24, [x19, #TB_UNIQ]        // autoindexes
    cbz x24, 5f
    mov x25, #0
1:  ldr x9, [x24, #L_N]
    cmp x25, x9
    b.hs 5f
    mov x0, x19
    mov x1, x25
    add x25, x25, #1
    bl _sql_uq_index
    cbz x0, 1b
    mov x26, x0
    bl pg
    mov x1, #BT_INDEX
    bl _bt_create_table
    mov x22, x0
    mov x0, x1
    bl ok
    ldp x0, x1, [x19, #TB_NAME]
    mov x2, x26
    bl autoidx_name
    mov x2, x1
    mov x1, x0
    LA x0, l_index
    bl autoidx_fix
    b 1b
5:  ldr x9, [x19, #TB_FLAGS]
    tst x9, #TBF_AUTOINC
    b.eq 9f
    LA x0, l_seq
    mov x1, #15
    bl _dd_find
    cbnz x0, 9f
    bl pg
    mov x1, #BT_TABLE
    bl _bt_create_table
    mov x22, x0
    mov x0, x1
    bl ok
    LA x0, l_table
    LA x1, l_seq
    mov x2, #15
    mov x3, x22
    bl sch_row
    mov x23, x0
    LA x2, l_seqsql
    mov x0, x2
    bl _str_len
    mov x3, x0
    mov x0, x23
    mov x1, #SC_SQL
    LA x2, l_seqsql
    bl set_text
    mov x0, x23
    bl sch_put
9:  LEAVE

// helper of table_rows: x0 = type, x1 = name ptr, x2 = len, x22 = root,
// x19 = TB — the autoindex's schema row (tbl_name = the table)
autoidx_fix:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x23, [sp, #16]
    mov x3, x22
    bl sch_row
    mov x23, x0
    mov x1, #SC_TBL
    ldp x2, x3, [x19, #TB_NAME]
    bl set_text
    mov x0, x23
    bl sch_put
    ldr x23, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// void create_table(ws)
create_table:
    ENTER
    mov x19, x0
    mov x1, #0
    bl name_taken
    cbnz x0, 9f
    ldr x20, [x19, #WS_AUX]
    ldr x9, [x19, #WS_SEL]
    cbnz x9, 50f
    mov x9, #-1
    str x9, [x20, #TB_IPK]
    mov x0, x20
    bl _sql_finish_table
    mov x0, x20
    bl check_table
    mov x0, x20
    ldp x1, x2, [x19, #WS_SPAN]
    bl table_rows
    bl ddl_done
9:  LEAVE
50: mov x0, x19                     // CREATE TABLE ... AS SELECT
    bl ctas
    LEAVE

// bool needs_quote(ptr, len) — not a plain identifier, or a keyword
needs_quote:
    ENTER
    mov x19, x0
    mov x20, x1
    cbz x20, 8f
    ldrb w9, [x19]
    sub w10, w9, #'0'
    cmp w10, #9
    b.ls 8f
    mov x9, #0
1:  cmp x9, x20
    b.hs 3f
    ldrb w10, [x19, x9]
    add x9, x9, #1
    cmp w10, #'_'
    b.eq 1b
    cmp w10, #0x80
    b.hs 1b
    sub w11, w10, #'0'
    cmp w11, #9
    b.ls 1b
    orr w11, w10, #0x20
    sub w11, w11, #'a'
    cmp w11, #25
    b.ls 1b
    b 8f
3:  mov x0, x19
    mov x1, x20
    bl _sql_kw_lookup
    cmp x0, #0
    cset x0, ne
    LEAVE
8:  mov x0, #1
    LEAVE

// cstr ident(prefix, ptr, len) — prefix + the name, "quoted" when needed
FN _dd_ident
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x0, x20
    mov x1, x21
    bl needs_quote
    cbnz x0, 1f
    mov x0, x19
    mov x1, x20
    mov x2, x21
    bl cat
    LEAVE
1:  lsl x0, x21, #1                 // "..." with "" doubled
    add x0, x0, #3
    bl _sql_alloc
    mov x22, x0
    mov w9, #'"'
    strb w9, [x22]
    mov x10, #1
    mov x11, #0
2:  cmp x11, x21
    b.hs 3f
    ldrb w12, [x20, x11]
    strb w12, [x22, x10]
    add x10, x10, #1
    add x11, x11, #1
    cmp w12, #'"'
    b.ne 2b
    strb w12, [x22, x10]
    add x10, x10, #1
    b 2b
3:  strb w9, [x22, x10]
    add x10, x10, #1
    mov x0, x19
    mov x1, x22
    mov x2, x10
    bl cat
    LEAVE

// void ctas(ws) — CREATE TABLE t AS SELECT: columns named as the result
// columns (duplicates "x:1"), typed by affinity; the rows inserted
ctas:
    ENTER
    mov x19, x0
    ldr x20, [x19, #WS_SEL]
    mov x0, x20
    mov x1, #0
    bl _sql_resolve_in
    ldr x21, [x20, #SL_NCOL]
    // the SQL: CREATE TABLE name(col TYPE,...)
    ldp x1, x2, [x19, #WS_NAME]
    LA x0, l_empty
    bl _dd_ident
    mov x22, x0
    bl _str_len
    mov x26, x0                     // total length estimate
    lsl x0, x21, #4                 // unique names (ptr, len)
    bl _sql_alloc
    mov x27, x0
    mov x23, #0
1:  cmp x23, x21
    b.hs 3f
    ldr x9, [x20, #SL_NAMES]
    add x9, x9, x23, lsl #4
    ldp x0, x1, [x9]
    mov x2, x27
    mov x3, x23
    bl uniq_name
    add x9, x27, x23, lsl #4
    stp x0, x1, [x9]
    add x23, x23, #1
    b 1b
3:  mov x23, #0                     // each "name TYPE"
    mov x24, #0                     // LIST of cstr
4:  cmp x23, x21
    b.hs 6f
    add x9, x27, x23, lsl #4
    ldp x1, x2, [x9]
    LA x0, l_empty
    bl _dd_ident
    mov x25, x0
    ldr x9, [x20, #SL_COLS]
    ldr x9, [x9, #L_DATA]
    ldr x9, [x9, x23, lsl #3]
    ldr x0, [x9, #RC_EXPR]
    bl _sql_expr_aff
    LA x1, l_ty_text
    cmp x0, #AFF_TEXT
    b.eq 5f
    LA x1, l_ty_num
    cmp x0, #AFF_NUMERIC
    b.eq 5f
    LA x1, l_ty_int
    cmp x0, #AFF_INTEGER
    b.eq 5f
    LA x1, l_ty_real
    cmp x0, #AFF_REAL
    b.eq 5f
    LA x1, l_empty
5:  mov x3, x1                      // ident + type
    mov x0, x25
    bl _str_len
    mov x2, x0
    mov x1, x25
    LA x0, l_empty
    bl _sql_msg
    mov x1, x0
    mov x0, x24
    bl _list_push
    mov x24, x0
    add x23, x23, #1
    b 4b
6:  // total length: name + "(" + cols with "," + ")" (≥ 50 → one per line)
    mov x23, #0
    mov x25, x26
    add x25, x25, #2
61: cmp x23, x21
    b.hs 62f
    ldr x9, [x24, #L_DATA]
    ldr x0, [x9, x23, lsl #3]
    bl _str_len
    add x25, x25, x0
    add x25, x25, #1
    add x23, x23, #1
    b 61b
62: mov x0, x22
    LA x1, l_lp
    mov x2, #1
    bl cat
    mov x22, x0
    cmp x25, #50
    cset x26, hs
    mov x23, #0
63: cmp x23, x21
    b.hs 65f
    cbz x26, 64f
    mov x0, x22
    LA x1, l_nl2
    mov x2, #3
    bl cat
    mov x22, x0
64: ldr x9, [x24, #L_DATA]
    ldr x28, [x9, x23, lsl #3]
    mov x0, x28
    bl _str_len
    mov x2, x0
    mov x1, x28
    mov x0, x22
    bl cat
    mov x22, x0
    add x23, x23, #1
    cmp x23, x21
    b.hs 65f
    mov x0, x22
    LA x1, l_comma
    mov x2, #1
    bl cat
    mov x22, x0
    b 63b
65: mov x0, x22
    LA x1, l_rpn
    add x1, x1, #1
    mov x2, #1
    cbz x26, 66f
    LA x1, l_rpn
    mov x2, #2
66: bl cat
    mov x22, x0
    // the table: parse the SQL back (as SQLite's schema reload would)
    mov x0, x22
    bl _str_len
    mov x2, x0
    mov x1, x22
    LA x0, l_ct
    bl cat
    mov x23, x0
    bl _str_len
    mov x1, x0
    mov x0, x23
    bl _sql_lex
    bl _sql_parse_table
    mov x25, x0
    mov x9, #-1
    str x9, [x25, #TB_IPK]
    mov x0, x25
    bl _sql_finish_table
    mov x0, x22                     // the text after "CREATE TABLE "
    bl _str_len
    mov x2, x0
    mov x1, x22
    mov x0, x25
    bl table_rows
    bl ddl_done
    // the rows
    mov x0, x20
    bl _sql_run
    mov x23, x0
    ldp x0, x1, [x19, #WS_NAME]
    bl _sql_find_table
    bl _dw_wt
    mov x24, x0
    mov x26, #0
7:  ldr x9, [x23, #RS_N]
    cmp x26, x9
    b.hs 9f
    ldr x10, [x23, #RS_ROWS]
    ldr x27, [x10, x26, lsl #3]
    add x26, x26, #1
    mov x28, #0
71: cmp x28, x21
    b.hs 72f
    mov x9, #SLOT_SIZE
    madd x0, x28, x9, x27
    bl _sql_persist
    add x28, x28, #1
    b 71b
72: add x0, x21, #1
    bl _dw_row
    mov x28, x0
    mov x1, x27
    mov x2, x21
    bl _dw_copy
    mov x0, x24
    mov x1, x28
    mov x2, #0
    mov x3, #0
    LDQ x9, SQT_DB                 // (no last_insert_rowid change)
    ldr x9, [x9, #DB_LASTID]
    str x9, [sp, #-16]!
    bl _dw_insert_row
    ldr x9, [sp], #16
    LDQ x10, SQT_DB
    str x9, [x10, #DB_LASTID]
    b 7b
9:  LEAVE

// (ptr, len) uniq_name(ptr, len, names, n) — name, or "name:k" when one of
// the first n names is equal (case-insensitive)
uniq_name:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x19
    mov x24, x20
    mov x25, #0                     // k
1:  mov x26, #0
2:  cmp x26, x22
    b.hs 8f
    add x9, x21, x26, lsl #4
    add x26, x26, #1
    ldp x0, x1, [x9]
    mov x2, x23
    mov x3, x24
    bl _sqlw_name_eq
    cbz x0, 2b
    add x25, x25, #1                // taken: name:k
    LA x0, l_empty
    mov x1, x19
    mov x2, x20
    LA x3, l_colon
    bl _sql_msg
    mov x27, x0
    mov x0, x25
    bl _sql_int_text
    mov x2, x1
    mov x1, x0
    mov x0, x27
    bl cat
    mov x23, x0
    bl _str_len
    mov x24, x0
    b 1b
8:  mov x0, x23
    mov x1, x24
    LEAVE

// --------------------------------------------------------------------------
//  CREATE INDEX / VIEW / TRIGGER
// --------------------------------------------------------------------------

// TB* table_for(ptr, len, sys_prefix_msg) — a table to attach to; errors as
// SQLite ("no such table: main.x", "table sqlite_master may not be ...")
table_for:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    bl _sql_find_table
    cbz x0, 90f
    mov x22, x0
    ldp x0, x1, [x22, #TB_NAME]
    bl reserved
    cbz x0, 8f
    cbz x21, 8f
    LA x0, l_sysidx1
    ldp x1, x2, [x22, #TB_NAME]
    LA x9, l_schema
    ldr x10, [x22, #TB_ROOT]
    cmp x10, #1
    b.ne 1f
    LA x1, l_master
    mov x2, #13
1:  mov x3, x21
    bl thr
8:  mov x0, x22
    LEAVE
90: LA x0, l_nosuchmain
    mov x1, x19
    mov x2, x20
    mov x3, #0
    bl thr

// void create_index(ws)
create_index:
    ENTER
    mov x19, x0
    ldr x20, [x19, #WS_AUX]         // IX* (parsed)
    ldr x9, [x20, #IX_TAB]
    ldp x0, x1, [x9, #TK_PTR]
    LA x2, l_sysidx2
    bl table_for
    mov x21, x0
    ldr x9, [x21, #TB_FLAGS]
    tst x9, #TBF_VIEW
    b.ne 90f
    mov x0, x19
    mov x1, #1
    bl name_taken
    cbnz x0, 9f
    bl pg
    mov x1, #BT_INDEX
    bl _bt_create_table
    mov x22, x0
    mov x0, x1
    bl ok
    LA x0, l_index
    ldp x1, x2, [x19, #WS_NAME]
    mov x3, x22
    bl sch_row
    mov x23, x0
    mov x1, #SC_TBL
    ldp x2, x3, [x21, #TB_NAME]
    bl set_text
    ldr x9, [x19, #WS_FLAGS]
    tst x9, #WSF_UNIQUE
    LA x0, l_ci
    LA x10, l_cui
    csel x0, x10, x0, ne
    ldp x1, x2, [x19, #WS_SPAN]
    bl cat
    mov x24, x0
    bl _str_len
    mov x3, x0
    mov x2, x24
    mov x0, x23
    mov x1, #SC_SQL
    bl set_text
    mov x0, x23
    bl sch_put
    bl ddl_done
    // fill it: the reloaded table's index (WT order has it somewhere)
    ldp x0, x1, [x21, #TB_NAME]
    bl _sql_find_table
    bl _dw_wt
    mov x24, x0
    ldp x0, x1, [x19, #WS_NAME]
    mov x2, x24
    bl wix_named
    mov x25, x0
    mov x0, x24
    bl _dd_rows
    mov x26, x0
    cbz x26, 9f
    mov x27, #0
1:  ldr x9, [x26, #L_N]
    cmp x27, x9
    b.hs 9f
    ldr x10, [x26, #L_DATA]
    ldr x28, [x10, x27, lsl #3]
    add x27, x27, #1
    ldr x9, [x25, #WX_IX]
    ldr x9, [x9, #IX_UNIQUE]
    cbz x9, 2f
    mov x0, x24
    mov x1, x25
    mov x2, x28
    mov x3, #0
    mov x4, #0
    bl _dw_ix_conflict
    cbz x0, 2f
    mov x0, x24
    ldr x1, [x25, #WX_IX]
    bl _dw_unique_msg
    mov x1, x0
    mov x0, #OE_ABORT
    bl _dw_constraint
2:  mov x0, x24
    mov x1, x25
    mov x2, x28
    bl _dw_ix_insert
    b 1b
9:  LEAVE
90: LA x0, l_viewidx
    bl _sql_throw

// WIX* wix_named(ptr, len, wt)
wix_named:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, #0
1:  ldr x9, [x21, #WT_NIX]
    cmp x22, x9
    b.hs 8f
    ldr x9, [x21, #WT_IXS]
    mov x10, #WX_SIZE
    madd x23, x22, x10, x9
    add x22, x22, #1
    ldr x9, [x23, #WX_IX]
    ldp x0, x1, [x9, #IX_NAME]
    mov x2, x19
    mov x3, x20
    bl _sqlw_name_eq
    cbz x0, 1b
    mov x0, x23
    LEAVE
8:  mov x0, #0
    LEAVE

// void create_view(ws)
create_view:
    ENTER
    mov x19, x0
    mov x1, #0
    bl name_taken
    cbnz x0, 9f
    LA x0, l_view
    ldp x1, x2, [x19, #WS_NAME]
    mov x3, #0
    bl sch_row
    mov x20, x0
    LA x0, l_cv
    ldp x1, x2, [x19, #WS_SPAN]
    bl cat
    mov x21, x0
    bl _str_len
    mov x3, x0
    mov x2, x21
    mov x0, x20
    mov x1, #SC_SQL
    bl set_text
    mov x0, x20
    bl sch_put
    bl ddl_done
9:  LEAVE

// void create_trigger(ws)
create_trigger:
    ENTER
    mov x19, x0
    ldr x20, [x19, #WS_AUX]         // TR*
    ldp x0, x1, [x20, #TR_TABLE]
    mov x2, #0
    bl table_for
    mov x21, x0
    ldp x0, x1, [x21, #TB_NAME]
    bl reserved
    cbnz x0, 93f
    ldr x9, [x21, #TB_FLAGS]
    ldr x10, [x20, #TR_TIME]
    tst x9, #TBF_VIEW
    b.eq 1f
    cmp x10, #K_INSTEAD
    b.eq 2f
    LA x1, l_before
    cmp x10, #K_BEFORE
    b.eq 11f
    LA x1, l_after
11: mov x22, x1
    mov x0, x1
    bl _str_len
    mov x2, x0
    mov x1, x22
    LA x0, l_trview1
    LA x3, l_trview2
    bl _sql_msg
    ldp x1, x2, [x21, #TB_NAME]
    mov x3, #0
    bl thr
1:  cmp x10, #K_INSTEAD
    b.ne 2f
    LA x0, l_trtab
    ldp x1, x2, [x21, #TB_NAME]
    mov x3, #0
    bl thr
2:  ldp x0, x1, [x19, #WS_NAME]
    bl _dd_find
    cbz x0, 3f
    ldr x9, [x19, #WS_FLAGS]
    tst x9, #WSF_IFEXISTS
    b.ne 9f
    LA x0, l_empty
    LA x1, l_trigger
    mov x2, #7
    LA x3, l_sp
    bl _sql_msg
    ldp x1, x2, [x19, #WS_NAME]
    LA x3, l_exists
    bl thr
3:  LA x0, l_trigger
    ldp x1, x2, [x19, #WS_NAME]
    mov x3, #0
    bl sch_row
    mov x22, x0
    mov x1, #SC_TBL
    ldp x2, x3, [x21, #TB_NAME]
    bl set_text
    LA x0, l_ctr
    ldp x1, x2, [x19, #WS_SPAN]
    bl cat
    mov x23, x0
    bl _str_len
    mov x3, x0
    mov x2, x23
    mov x0, x22
    mov x1, #SC_SQL
    bl set_text
    mov x0, x22
    bl sch_put
    bl ddl_done
9:  LEAVE
93: LA x0, l_trsys
    bl _sql_throw

// --------------------------------------------------------------------------
//  DROP
// --------------------------------------------------------------------------

// void drop_objects_of(tbl ptr, len, roots LIST*) — every index / trigger
// row on the table; their roots appended to *roots
drop_objects_of:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, #0
1:  mov x0, x22
    bl se_at
    cbz x0, 9f
    add x22, x22, #1
    mov x23, x0
    ldr x9, [x23, #SE_KIND]
    cmp x9, #SEK_INDEX
    b.eq 2f
    cmp x9, #SEK_TRIGGER
    b.ne 1b
2:  ldp x0, x1, [x23, #SE_TBL]
    mov x2, x19
    mov x3, x20
    bl _sqlw_name_eq
    cbz x0, 1b
    ldr x1, [x23, #SE_ROOT]
    cbz x1, 3f
    ldr x0, [x21]
    bl _list_push
    str x0, [x21]
3:  mov x0, x23
    bl sch_del
    b 1b
9:  LEAVE

// void drop_roots(list) — largest root page first (as SQLite's destroyTable)
drop_roots:
    ENTER
    mov x19, x0
    cbz x19, 9f
1:  mov x20, #0                     // the largest left
    mov x21, #-1
    mov x22, #0
2:  ldr x9, [x19, #L_N]
    cmp x22, x9
    b.hs 3f
    ldr x10, [x19, #L_DATA]
    ldr x11, [x10, x22, lsl #3]
    cmp x11, x20
    b.ls 21f
    mov x20, x11
    mov x21, x22
21: add x22, x22, #1
    b 2b
3:  tbnz x21, #63, 9f
    ldr x10, [x19, #L_DATA]
    str xzr, [x10, x21, lsl #3]
    bl pg
    mov x1, x20
    bl _bt_drop_table
    bl ok
    b 1b
9:  LEAVE

// void drop_table(ws) — DROP TABLE / DROP VIEW
drop_table:
    ENTER
    sub sp, sp, #16
    str xzr, [sp]
    mov x19, x0
    ldp x0, x1, [x19, #WS_NAME]
    bl _dd_find
    mov x20, x0
    ldr x21, [x19, #WS_KIND]
    cbz x20, 80f
    ldr x9, [x20, #SE_KIND]
    cmp x21, #WSK_DVIEW
    b.eq 1f
    cmp x9, #SEK_VIEW
    b.eq 91f
    cmp x9, #SEK_TABLE
    b.ne 80f
    b 2f
1:  cmp x9, #SEK_TABLE
    b.eq 92f
    cmp x9, #SEK_VIEW
    b.ne 80f
2:  ldp x0, x1, [x20, #SE_NAME]
    bl reserved
    cbz x0, 3f
    LA x0, l_sysidx1
    ldp x1, x2, [x20, #SE_NAME]
    LA x3, l_sysdrop2
    ldr x9, [x20, #SE_ROOT]
    cmp x9, #1
    b.ne 21f
    LA x1, l_master
    mov x2, #13
21: bl thr
3:  ldr x9, [x20, #SE_KIND]         // a table: foreign keys (DELETE FROM first)
    cmp x9, #SEK_TABLE
    b.ne 4f
    mov x0, x20
    bl _dw_fk_drop
4:  ldp x0, x1, [x20, #SE_NAME]
    mov x2, sp
    bl drop_objects_of
    ldp x0, x1, [x20, #SE_NAME]     // (re-find: the entries moved)
    bl _dd_find
    mov x20, x0
    ldr x1, [x20, #SE_ROOT]
    cbz x1, 5f
    ldr x0, [sp]
    bl _list_push
    str x0, [sp]
5:  mov x0, x20
    bl sch_del
    ldp x0, x1, [x20, #SE_NAME]     // its sqlite_sequence row
    bl _dw_autoinc_drop
    ldr x0, [sp]
    bl drop_roots
    bl ddl_done
9:  add sp, sp, #16
    LEAVE
80: ldr x9, [x19, #WS_FLAGS]
    tst x9, #WSF_IFEXISTS
    b.ne 9b
    LA x0, l_nosuchtab
    cmp x21, #WSK_DVIEW
    b.ne 81f
    LA x0, l_nosuchview
81: ldp x1, x2, [x19, #WS_NAME]
    mov x3, #0
    bl thr
91: LA x0, l_useview
    ldp x1, x2, [x20, #SE_NAME]
    mov x3, #0
    bl thr
92: LA x0, l_usetab
    ldp x1, x2, [x20, #SE_NAME]
    mov x3, #0
    bl thr

// void drop_index(ws)
drop_index:
    ENTER
    mov x19, x0
    ldp x0, x1, [x19, #WS_NAME]
    bl _dd_find
    mov x20, x0
    cbz x20, 80f
    ldr x9, [x20, #SE_KIND]
    cmp x9, #SEK_INDEX
    b.ne 80f
    ldr x9, [x20, #SE_SQL]
    cbz x9, 90f
    ldr x21, [x20, #SE_ROOT]
    mov x0, x20
    bl sch_del
    bl pg
    mov x1, x21
    bl _bt_drop_table
    bl ok
    bl ddl_done
9:  LEAVE
80: ldr x9, [x19, #WS_FLAGS]
    tst x9, #WSF_IFEXISTS
    b.ne 9b
    LA x0, l_nosuchidx
    ldp x1, x2, [x19, #WS_NAME]
    mov x3, #0
    bl thr
90: LA x0, l_autodrop
    bl _sql_throw

// void drop_trigger(ws)
drop_trigger:
    ENTER
    mov x19, x0
    ldp x0, x1, [x19, #WS_NAME]
    bl _dd_find
    cbz x0, 80f
    ldr x9, [x0, #SE_KIND]
    cmp x9, #SEK_TRIGGER
    b.ne 80f
    bl sch_del
    bl ddl_done
9:  LEAVE
80: ldr x9, [x19, #WS_FLAGS]
    tst x9, #WSF_IFEXISTS
    b.ne 9b
    LA x0, l_nosuchtr
    ldp x1, x2, [x19, #WS_NAME]
    mov x3, #0
    bl thr

// --------------------------------------------------------------------------
//  shared with Alter
// --------------------------------------------------------------------------
    .globl _dd_se_row, _dd_sch_put, _dd_sch_del, _dd_done, _dd_se_at
    .globl _dd_set_text, _dd_thr, _dd_reserved, _dd_cat, _dd_table_for
_dd_se_row:   b se_row
_dd_sch_put:  b sch_put
_dd_sch_del:  b sch_del
_dd_done:     b ddl_done
_dd_se_at:    b se_at
_dd_set_text: b set_text
_dd_thr:      b thr
_dd_reserved: b reserved
_dd_cat:      b cat
_dd_table_for: b table_for
