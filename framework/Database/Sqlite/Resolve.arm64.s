// ============================================================================
//  SQL name resolution (AArch64) — the schema as the engine sees it (tables,
//  columns, affinities, collations, rowid aliases, indexes, views), and the
//  binding of every name in a parsed SELECT: FROM items (tables, views,
//  CTEs, subqueries, table-valued functions), USING / NATURAL, `*`
//  expansion, columns (qualified, unqualified, correlated, result aliases),
//  functions and aggregates, windows, ORDER BY / GROUP BY terms.
//  Contract: framework/View/ENGINE.md, "SQL engine"; layouts: sql.inc.
//
//    void      _sql_resolve_reset(db)       per statement: table cache, scopes
//    TB* | 0   _sql_find_table(ptr, len)    table / view / sqlite_schema
//    void      _sql_resolve(sel)            throws SQLite's messages
//    (SF*, st) _sql_func_find(ptr, len, argc)   st 0 ok, 1 wrong args, 2 unknown
//    aff       _sql_expr_aff(node)
//    (fn, explicit) _sql_expr_coll(node)
//    SEL*      _sql_view_sel(tb)            a fresh parse of a view
// ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"
.include "sqlthread.inc"

SECTION_CSTRING
l_nosuchtab:  .asciz "no such table: "
l_nosuchcol:  .asciz "no such column: "
l_ambigm:     .asciz "ambiguous column name: main."
l_ambig:      .asciz "ambiguous column name: "
l_nosuchfn:   .asciz "no such function: "
l_wrongargs:  .asciz "wrong number of arguments to function "
l_parens:     .asciz "()"
l_misagg:     .asciz "misuse of aggregate: "
l_misaggfn:   .asciz "misuse of aggregate function "
l_miswin:     .asciz "misuse of window function "
l_aggroup:    .asciz "aggregate functions are not allowed in the GROUP BY clause"
l_notables:   .asciz "no tables specified"
l_having:     .asciz "HAVING clause on a non-aggregate query"
l_filter:     .asciz "FILTER may not be used with non-aggregate "
l_nowin:      .asciz "no such window: "
l_rowmisuse:  .asciz "row value misused"
l_nosuchidx:  .asciz "no such index: "
l_matchfn:    .asciz "match"
l_matchctx:   .asciz "unable to use function MATCH in the requested context"
l_cten1:      .asciz "table "
l_cten2:      .asciz " has "
l_cten3:      .asciz " values for "
l_cten4:      .asciz " columns"
l_ovpart:     .asciz "cannot override PARTITION clause of window: "
l_ovorder:    .asciz "cannot override ORDER BY clause of window: "
l_ovframe:    .asciz "cannot override frame specification of window: "
l_using1:     .asciz "cannot join using column "
l_using2:     .asciz " - column not present in both tables"
l_compound1:  .asciz "SELECTs to the left and right of "
l_compound2:  .asciz " do not have the same number of result columns"
l_union:      .asciz "UNION"
l_unionall:   .asciz "UNION ALL"
l_intersect:  .asciz "INTERSECT"
l_except:     .asciz "EXCEPT"
l_obrange1:   .asciz " ORDER BY term out of range - should be between 1 and "
l_gbrange1:   .asciz " GROUP BY term out of range - should be between 1 and "
l_obmatch:    .asciz " ORDER BY term does not match any column in the result set"
l_notwin:     .asciz "() may not be used as a window function"
l_distinct1:  .asciz "DISTINCT aggregates must have exactly one argument"
l_rowid:      .asciz "rowid"
l_oid:        .asciz "oid"
l_rowid2:     .asciz "_rowid_"
l_true:       .asciz "true"
l_false:      .asciz "false"
l_column:     .asciz "column"
l_master1:    .asciz "sqlite_schema"
l_master2:    .asciz "sqlite_master"
l_master3:    .asciz "sqlite_temp_schema"
l_master4:    .asciz "sqlite_temp_master"
l_master_sql: .asciz "CREATE TABLE sqlite_schema(type text,name text,tbl_name text,rootpage int,sql text)"
l_autoidx:    .asciz "sqlite_autoindex_"
l_pragma_:    .asciz "pragma_"
l_c:          .asciz "c"
l_selfref:    .asciz "circular reference: "
l_recagg:     .asciz "recursive aggregate queries not supported"

// window-only built-ins: name, kind, min args, max args
SECTION_CONST
.p2align 3
l_winfns:
    .quad l_wf1, WK_ROW_NUMBER, 0, 0
    .quad l_wf2, WK_RANK, 0, 0
    .quad l_wf3, WK_DENSE_RANK, 0, 0
    .quad l_wf4, WK_PERCENT_RANK, 0, 0
    .quad l_wf5, WK_CUME_DIST, 0, 0
    .quad l_wf6, WK_NTILE, 1, 1
    .quad l_wf7, WK_LAG, 1, 3
    .quad l_wf8, WK_LEAD, 1, 3
    .quad l_wf9, WK_FIRST_VALUE, 1, 1
    .quad l_wf10, WK_LAST_VALUE, 1, 1
    .quad l_wf11, WK_NTH_VALUE, 2, 2
    .quad 0, 0, 0, 0
SECTION_CSTRING
l_wf1: .asciz "row_number"
l_wf2: .asciz "rank"
l_wf3: .asciz "dense_rank"
l_wf4: .asciz "percent_rank"
l_wf5: .asciz "cume_dist"
l_wf6: .asciz "ntile"
l_wf7: .asciz "lag"
l_wf8: .asciz "lead"
l_wf9: .asciz "first_value"
l_wf10: .asciz "last_value"
l_wf11: .asciz "nth_value"

// resolve flags
.equ RF_AGG, 1                      // aggregates allowed
.equ RF_WIN, 2                      // window functions allowed
.equ RF_ALIAS, 4                    // result-column aliases may be used
.equ RF_GROUPBY, 8                  // in GROUP BY (message)
.equ RF_SEEN_AGG, 16
.equ RF_OBNA, 32                    // "misuse of aggregate: f()": ORDER BY of a (so far)
                                    // non-aggregate core, WHERE of an aggregate one

SECTION_TEXT

// bool nm_eq(p1, l1, p2, l2) — names equal, ASCII case-insensitive
nm_eq:
    cmp x1, x3
    b.ne 8f
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _coll_nocase
    cmp x0, #0
    cset x0, eq
    ldp x29, x30, [sp], #16
    ret
8:  mov x0, #0
    ret

// bool nm_eq_cstr(ptr, len, cstr)
nm_eq_cstr:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    str x21, [sp, #32]
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x0, x2
    bl _str_len
    mov x3, x0
    mov x0, x19
    mov x1, x20
    mov x2, x21
    bl nm_eq
    ldp x19, x20, [sp, #16]
    ldr x21, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// noreturn throw_name(prefix_cstr, ptr, len, suffix | 0)
throw_name:
    bl _sql_msg
    b _sql_throw

// void _sql_resolve_reset(db)
FN _sql_resolve_reset
    STQ x0, SQT_DB, x9
    STQ xzr, SQT_RV_TABLES, x9
    STQ xzr, SQT_RV_SCOPE, x9
    STQ xzr, SQT_RV_INAGG, x9
    STQ xzr, SQT_RV_MASTER, x9
    ret

// --------------------------------------------------------------------------
//  schema → TB / IX
// --------------------------------------------------------------------------

// int tb_col(tb, ptr, len) — column index by name, -1
tb_col:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, #0
1:  ldr x9, [x19, #TB_NCOL]
    cmp x22, x9
    b.hs 8f
    ldr x9, [x19, #TB_COLS]
    mov x10, #CO_SIZE
    madd x9, x22, x10, x9
    ldp x0, x1, [x9, #CO_NAME]
    mov x2, x20
    mov x3, x21
    bl nm_eq
    cbnz x0, 9f
    add x22, x22, #1
    b 1b
8:  mov x22, #-1
9:  mov x0, x22
    LEAVE

// (pager) db_pager()
db_schema:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    LDQ x9, SQT_DB
    ldr x0, [x9, #DB_PAGER]
    bl _schema_get
    cbz x1, 1f
    mov x0, x1
    bl _sq_errstr
    mov x1, x0
    mov x0, #SQ_CORRUPT
    bl _sql_throw_code
1:  ldp x29, x30, [sp], #16
    ret

// TB* | 0 _sql_find_table(ptr, len)
FN _sql_find_table
    ENTER
    mov x19, x0
    mov x20, x1
    LDQ x21, SQT_RV_TABLES             // cached?
    cbz x21, 2f
    mov x22, #0
1:  ldr x9, [x21, #L_N]
    cmp x22, x9
    b.hs 2f
    ldr x10, [x21, #L_DATA]
    ldr x23, [x10, x22, lsl #3]
    ldp x0, x1, [x23, #TB_NAME]
    mov x2, x19
    mov x3, x20
    bl nm_eq
    cbnz x0, 90f
    add x22, x22, #1
    b 1b
2:  mov x0, x19                     // sqlite_schema and its aliases
    mov x1, x20
    LA x2, l_master1
    bl nm_eq_cstr
    cbnz x0, 50f
    mov x0, x19
    mov x1, x20
    LA x2, l_master2
    bl nm_eq_cstr
    cbnz x0, 50f
    bl db_schema
    mov x24, x0
    mov x1, x19
    mov x2, x20
    bl _schema_find
    cbz x0, 91f
    mov x25, x0                     // SE*
    ldr x9, [x25, #SE_KIND]
    cmp x9, #SEK_TABLE
    b.eq 10f
    cmp x9, #SEK_VIEW
    b.ne 91f
    // a view
    mov x0, #TB_SIZE
    bl _sql_alloc
    mov x23, x0
    ldp x9, x10, [x25, #SE_NAME]
    stp x9, x10, [x23, #TB_NAME]
    str x25, [x23, #TB_SE]
    mov x9, #TBF_VIEW
    str x9, [x23, #TB_FLAGS]
    mov x9, #-1
    str x9, [x23, #TB_IPK]
    b 80f
10: ldp x0, x1, [x25, #SE_SQL]
    cbz x0, 91f
    bl _sql_lex
    bl _sql_parse_table
    mov x23, x0
    ldp x9, x10, [x25, #SE_NAME]
    stp x9, x10, [x23, #TB_NAME]
    ldr x9, [x25, #SE_ROOT]
    str x9, [x23, #TB_ROOT]
    str x25, [x23, #TB_SE]
    mov x0, x23
    bl finish_table
    mov x0, x23
    mov x1, x24
    bl load_indexes
    b 80f
50: LDQ x23, SQT_RV_MASTER
    cbnz x23, 90f
    LA x0, l_master_sql
    bl _str_len
    mov x1, x0
    LA x0, l_master_sql
    bl _sql_lex
    bl _sql_parse_table
    mov x23, x0
    mov x9, #1
    str x9, [x23, #TB_ROOT]
    mov x0, x23
    bl finish_table
    STQ x23, SQT_RV_MASTER, x9
    b 90f
80: LDQ x0, SQT_RV_TABLES
    mov x1, x23
    bl _list_push
    STQ x0, SQT_RV_TABLES, x9
90: mov x0, x23
    LEAVE
91: mov x0, #0
    LEAVE

// void finish_table(tb) — PK positions, rowid alias, record positions
// (_sql_finish_table: D4b's CREATE TABLE)
    .globl _sql_finish_table
_sql_finish_table:
finish_table:
    ENTER
    mov x19, x0
    ldr x20, [x19, #TB_PKLIST]      // PRIMARY KEY (a, b) table constraint
    cbz x20, 3f
    mov x21, #0
1:  ldr x9, [x20, #L_N]
    cmp x21, x9
    b.hs 3f
    ldr x10, [x20, #L_DATA]
    ldr x10, [x10, x21, lsl #3]
    mov x0, x19
    ldp x1, x2, [x10, #TK_PTR]
    bl tb_col
    tbnz x0, #63, 2f
    ldr x9, [x19, #TB_COLS]
    mov x10, #CO_SIZE
    madd x9, x0, x10, x9
    add x10, x21, #1
    str x10, [x9, #CO_PK]
2:  add x21, x21, #1
    b 1b
3:  mov x21, #0                     // count pk columns, find the alias
    mov x22, #0                     // npk
    mov x23, #-1                    // the pk column (when one)
4:  ldr x9, [x19, #TB_NCOL]
    cmp x21, x9
    b.hs 5f
    ldr x9, [x19, #TB_COLS]
    mov x10, #CO_SIZE
    madd x9, x21, x10, x9
    ldr x10, [x9, #CO_PK]
    cbz x10, 41f
    add x22, x22, #1
    mov x23, x21
41: add x21, x21, #1
    b 4b
5:  str x22, [x19, #TB_NPK]
    ldr x9, [x19, #TB_FLAGS]
    tst x9, #TBF_WITHOUT_ROWID
    b.ne 6f
    cmp x22, #1
    b.ne 6f
    ldr x24, [x19, #TB_COLS]
    mov x10, #CO_SIZE
    madd x24, x23, x10, x24
    ldr x9, [x24, #CO_FLAGS]
    tst x9, #COF_PKDESC
    b.ne 6f
    ldp x0, x1, [x24, #CO_TYPE]
    LSTR x2, "INTEGER"
    bl nm_eq_cstr
    cbz x0, 6f
    str x23, [x19, #TB_IPK]
6:  // record field of each column: rowid tables skip virtual columns;
    // WITHOUT ROWID: primary-key columns first (in key order), then the rest
    ldr x0, [x19, #TB_NCOL]
    add x0, x0, #1
    lsl x0, x0, #3
    bl _sql_alloc
    str x0, [x19, #TB_RECPOS]
    mov x25, x0
    mov x26, #0                     // next field
    ldr x9, [x19, #TB_FLAGS]
    tst x9, #TBF_WITHOUT_ROWID
    b.eq 8f
    mov x27, #1                     // pk position 1..npk
70: cmp x27, x22
    b.hi 8f
    mov x21, #0
71: ldr x9, [x19, #TB_NCOL]
    cmp x21, x9
    b.hs 73f
    ldr x9, [x19, #TB_COLS]
    mov x10, #CO_SIZE
    madd x9, x21, x10, x9
    ldr x10, [x9, #CO_PK]
    cmp x10, x27
    b.ne 72f
    str x26, [x25, x21, lsl #3]
    add x26, x26, #1
72: add x21, x21, #1
    b 71b
73: add x27, x27, #1
    b 70b
8:  mov x21, #0
81: ldr x9, [x19, #TB_NCOL]
    cmp x21, x9
    b.hs 9f
    ldr x9, [x19, #TB_COLS]
    mov x10, #CO_SIZE
    madd x9, x21, x10, x9
    ldr x10, [x9, #CO_FLAGS]
    ldr x11, [x19, #TB_FLAGS]
    tst x11, #TBF_WITHOUT_ROWID
    b.eq 82f
    ldr x12, [x9, #CO_PK]
    cbnz x12, 84f                   // already placed
82: and x12, x10, #(COF_GEN | COF_STORED)
    cmp x12, #COF_GEN               // virtual: not in the record
    b.ne 83f
    mov x12, #-1
    str x12, [x25, x21, lsl #3]
    b 84f
83: str x26, [x25, x21, lsl #3]
    add x26, x26, #1
84: add x21, x21, #1
    b 81b
9:  LEAVE

// void load_indexes(tb, schema)
load_indexes:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x20, #SCH_ENTRIES]
    ldr x22, [x20, #SCH_COUNT]
1:  cbz x22, 8f
    ldr x9, [x21, #SE_KIND]
    cmp x9, #SEK_INDEX
    b.ne 2f
    ldp x0, x1, [x21, #SE_TBL]
    ldp x2, x3, [x19, #TB_NAME]
    bl nm_eq
    cbz x0, 2f
    mov x0, x19
    mov x1, x21
    bl load_index
    cbz x0, 2f
    mov x1, x0
    ldr x0, [x19, #TB_IDX]
    bl _list_push
    str x0, [x19, #TB_IDX]
2:  add x21, x21, #SE_SIZE
    sub x22, x22, #1
    b 1b
8:  ldr x9, [x19, #TB_FLAGS]        // WITHOUT ROWID: the table's own key
    tst x9, #TBF_WITHOUT_ROWID
    b.eq 9f
    mov x0, x19
    bl pk_index
    str x0, [x19, #TB_PK]
9:  LEAVE

// IX* new_index(nkey, nfield)
new_index:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x0, #IX_SIZE
    bl _sql_alloc
    mov x21, x0
    str x19, [x21, #IX_NKEY]
    str x20, [x21, #IX_NFIELD]
    lsl x0, x20, #3
    bl _sql_alloc
    str x0, [x21, #IX_COLS]
    lsl x0, x20, #3
    bl _sql_alloc
    str x0, [x21, #IX_COLLS]
    lsl x0, x20, #3
    bl _sql_alloc
    str x0, [x21, #IX_DESC]
    lsl x0, x20, #4
    bl _sql_alloc
    str x0, [x21, #IX_CNAMES]
    lsl x0, x20, #3
    bl _sql_alloc
    str x0, [x21, #IX_EXPRS]
    mov x0, x21
    LEAVE

// void ix_set(ix, i, col, coll_name_ptr, coll_name_len, desc) — field i
// (coll name 0 = the column's collation, or BINARY)
ix_set:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    mov x24, x5
    ldr x9, [x19, #IX_COLS]
    str x21, [x9, x20, lsl #3]
    ldr x9, [x19, #IX_DESC]
    str x24, [x9, x20, lsl #3]
    cbnz x22, 2f
    LSTR x22, "BINARY"
    mov x23, #6
    tbnz x21, #63, 2f               // rowid / expression
    ldr x9, [x19, #IX_TAB]
    ldr x10, [x9, #TB_COLS]
    mov x11, #CO_SIZE
    madd x10, x21, x11, x10
    ldp x12, x13, [x10, #CO_CNAME]
    cbz x12, 2f
    mov x22, x12
    mov x23, x13
2:  ldr x9, [x19, #IX_CNAMES]
    add x9, x9, x20, lsl #4
    stp x22, x23, [x9]
    mov x0, x22
    mov x1, x23
    bl _sql_coll_find
    LA x9, _coll_binary
    cmp x0, x9
    csel x0, xzr, x0, eq            // BINARY = 0 in KEYINFO
    ldr x9, [x19, #IX_COLLS]
    str x0, [x9, x20, lsl #3]
    LEAVE

// void ix_tail(ix, tb, from) — the fields after the key: rowid, or the
// primary-key columns not already in the key (WITHOUT ROWID); then KEYINFO
ix_tail:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2                     // next field
    ldr x9, [x20, #TB_FLAGS]
    tst x9, #TBF_WITHOUT_ROWID
    b.ne 2f
    mov x0, x19
    mov x1, x21
    mov x2, #-1
    mov x3, #0
    mov x4, #0
    mov x5, #0
    bl ix_set
    add x21, x21, #1
    b 8f
2:  mov x22, #1                     // pk position
3:  ldr x9, [x20, #TB_NPK]
    cmp x22, x9
    b.hi 8f
    mov x23, #0                     // the column with CO_PK == x22
4:  ldr x9, [x20, #TB_COLS]
    mov x10, #CO_SIZE
    madd x9, x23, x10, x9
    ldr x10, [x9, #CO_PK]
    cmp x10, x22
    b.eq 5f
    add x23, x23, #1
    b 4b
5:  ldr x9, [x19, #IX_NKEY]         // already a key column?
    mov x10, #0
6:  cmp x10, x9
    b.hs 7f
    ldr x11, [x19, #IX_COLS]
    ldr x11, [x11, x10, lsl #3]
    cmp x11, x23
    b.eq 71f
    add x10, x10, #1
    b 6b
7:  mov x0, x19
    mov x1, x21
    mov x2, x23
    mov x3, #0
    mov x4, #0
    mov x5, #0
    bl ix_set
    add x21, x21, #1
71: add x22, x22, #1
    b 3b
8:  str x21, [x19, #IX_NFIELD]
    // KEYINFO: every field
    mov x9, #KIC_SIZE
    mul x0, x21, x9
    add x0, x0, #KI_COLS
    bl _sql_alloc
    str x0, [x19, #IX_KI]
    str x21, [x0, #KI_N]
    mov x10, #0
9:  cmp x10, x21
    b.hs 10f
    ldr x11, [x19, #IX_COLLS]
    ldr x11, [x11, x10, lsl #3]
    ldr x12, [x19, #IX_DESC]
    ldr x12, [x12, x10, lsl #3]
    add x13, x0, #KI_COLS
    add x13, x13, x10, lsl #4
    stp x11, x12, [x13]
    add x10, x10, #1
    b 9b
10: LEAVE

// IX* pk_index(tb) — WITHOUT ROWID: the table b-tree's key (pk columns)
pk_index:
    ENTER
    mov x19, x0
    ldr x0, [x19, #TB_NPK]
    ldr x1, [x19, #TB_NCOL]
    bl new_index
    mov x20, x0
    str x19, [x20, #IX_TAB]
    ldr x9, [x19, #TB_ROOT]
    str x9, [x20, #IX_ROOT]
    mov x9, #1
    str x9, [x20, #IX_UNIQUE]
    LSTR x9, "pk"
    str x9, [x20, #IX_ORIGIN]
    ldr x9, [x19, #TB_PKOE]
    str x9, [x20, #IX_OE]
    mov x21, #1
1:  ldr x9, [x19, #TB_NPK]
    cmp x21, x9
    b.hi 5f
    mov x22, #0
2:  ldr x9, [x19, #TB_COLS]
    mov x10, #CO_SIZE
    madd x9, x22, x10, x9
    ldr x10, [x9, #CO_PK]
    cmp x10, x21
    b.eq 3f
    add x22, x22, #1
    b 2b
3:  ldr x10, [x9, #CO_FLAGS]
    and x5, x10, #COF_PKDESC
    cmp x5, #0
    cset x5, ne
    mov x0, x20
    sub x1, x21, #1
    mov x2, x22
    mov x3, #0
    mov x4, #0
    bl ix_set
    add x21, x21, #1
    b 1b
5:  ldr x9, [x19, #TB_NPK]          // KEYINFO over the key only
    str x9, [x20, #IX_NFIELD]
    mov x0, x20
    mov x1, x19
    ldr x2, [x19, #TB_NPK]
    bl ix_keyinfo_only
    mov x0, x20
    LEAVE

// void ix_keyinfo_only(ix, tb, n)
ix_keyinfo_only:
    ENTER
    mov x19, x0
    mov x21, x2
    mov x9, #KIC_SIZE
    mul x0, x21, x9
    add x0, x0, #KI_COLS
    bl _sql_alloc
    str x0, [x19, #IX_KI]
    str x21, [x0, #KI_N]
    mov x10, #0
1:  cmp x10, x21
    b.hs 2f
    ldr x11, [x19, #IX_COLLS]
    ldr x11, [x11, x10, lsl #3]
    ldr x12, [x19, #IX_DESC]
    ldr x12, [x12, x10, lsl #3]
    add x13, x0, #KI_COLS
    add x13, x13, x10, lsl #4
    stp x11, x12, [x13]
    add x10, x10, #1
    b 1b
2:  LEAVE

// IX* | 0 load_index(tb, se)
load_index:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x9, [x20, #SE_SQL]
    cbz x9, 50f
    ldp x0, x1, [x20, #SE_SQL]
    bl _sql_lex
    bl _sql_parse_index
    mov x21, x0                     // parsed: IX_COLS = LIST of exprs
    ldr x22, [x21, #IX_COLS]
    ldr x23, [x21, #IX_DESC]
    ldr x0, [x22, #L_N]
    ldr x1, [x19, #TB_NCOL]
    add x1, x1, x0
    add x1, x1, #1
    bl new_index
    mov x24, x0
    ldp x9, x10, [x20, #SE_NAME]
    stp x9, x10, [x24, #IX_NAME]
    ldr x9, [x20, #SE_ROOT]
    str x9, [x24, #IX_ROOT]
    str x19, [x24, #IX_TAB]
    ldr x9, [x21, #IX_UNIQUE]
    str x9, [x24, #IX_UNIQUE]
    ldr x9, [x21, #IX_WHERE]
    str x9, [x24, #IX_WHERE]
    ldr x9, [x22, #L_N]
    str x9, [x24, #IX_NKEY]
    LA x9, l_c
    str x9, [x24, #IX_ORIGIN]
    mov x25, #0
1:  ldr x9, [x22, #L_N]
    cmp x25, x9
    b.hs 5f
    ldr x10, [x22, #L_DATA]
    ldr x26, [x10, x25, lsl #3]     // term expr
    mov x27, #0                     // coll name
    mov x28, #0
    ldr x9, [x26, #E_OP]
    cmp x9, #OP_COLLATE
    b.ne 2f
    ldp x27, x28, [x26, #E_NAME]
    ldr x26, [x26, #E_L]
2:  mov x2, #-2                     // expression
    ldr x9, [x26, #E_OP]
    cmp x9, #OP_ID
    b.ne 3f
    ldr x9, [x26, #E_TBL]
    cbnz x9, 3f
    mov x0, x19
    ldp x1, x2, [x26, #E_NAME]
    bl tb_col
    mov x2, x0
    cmn x2, #1
    b.ne 3f
    mov x2, #-2
3:  ldr x10, [x24, #IX_EXPRS]
    str x26, [x10, x25, lsl #3]
    ldr x10, [x23, #L_DATA]
    ldr x5, [x10, x25, lsl #3]
    mov x0, x24
    mov x1, x25
    mov x3, x27
    mov x4, x28
    bl ix_set
    add x25, x25, #1
    b 1b
5:  mov x0, x24
    mov x1, x19
    mov x2, x25
    bl ix_tail
    mov x0, x24
    LEAVE
50: // sqlite_autoindex_<table>_<N>: the N-th UNIQUE / PRIMARY KEY constraint
    ldp x21, x22, [x20, #SE_NAME]
    mov x23, #0                     // N from the trailing digits
    mov x24, #1
    mov x9, x22
51: cbz x9, 52f
    sub x9, x9, #1
    ldrb w10, [x21, x9]
    sub w10, w10, #48
    cmp w10, #9
    b.hi 52f
    madd x23, x10, x24, x23
    mov x11, #10
    mul x24, x24, x11
    b 51b
52: ldr x25, [x19, #TB_UNIQ]
    cbz x25, 99f
    mov x26, #0                     // entry index
53: ldr x9, [x25, #L_N]
    cmp x26, x9
    b.hs 99f
    ldr x10, [x25, #L_DATA]
    ldr x28, [x10, x26, lsl #3]     // [origin, LIST]
    mov x0, x19
    mov x1, x26
    add x26, x26, #1
    bl _sql_uq_index                // D4b: numbering as SQLite's
    cmp x0, x23
    b.ne 53b
    ldr x21, [x28, #8]              // the column LIST
    ldr x0, [x21, #L_N]
    ldr x1, [x19, #TB_NCOL]
    add x1, x1, x0
    add x1, x1, #1
    bl new_index
    mov x24, x0
    ldp x9, x10, [x20, #SE_NAME]
    stp x9, x10, [x24, #IX_NAME]
    ldr x9, [x20, #SE_ROOT]
    str x9, [x24, #IX_ROOT]
    str x19, [x24, #IX_TAB]
    mov x9, #1
    str x9, [x24, #IX_UNIQUE]
    ldr x9, [x28]
    str x9, [x24, #IX_ORIGIN]
    ldr x9, [x28, #16]              // D4b: the constraint's ON CONFLICT
    str x9, [x24, #IX_OE]
    ldr x9, [x21, #L_N]
    str x9, [x24, #IX_NKEY]
    mov x25, #0
55: ldr x9, [x21, #L_N]
    cmp x25, x9
    b.hs 58f
    ldr x10, [x21, #L_DATA]
    ldr x26, [x10, x25, lsl #3]     // TK* or CO*
    ldr x9, [x26]
    cmp x9, #16
    b.hs 56f
    mov x0, x19                     // a token naming the column
    ldp x1, x2, [x26, #TK_PTR]
    bl tb_col
    b 57f
56: mov x0, x19                     // a CO* (the parse-time copy): by name
    ldp x1, x2, [x26, #CO_NAME]
    bl tb_col
57: mov x2, x0
    mov x0, x24
    mov x1, x25
    mov x3, #0
    mov x4, #0
    mov x5, #0
    bl ix_set
    add x25, x25, #1
    b 55b
58: mov x0, x24
    mov x1, x19
    mov x2, x25
    bl ix_tail
    mov x0, x24
    LEAVE
99: mov x0, #0
    LEAVE

// SEL* _sql_view_sel(tb) — a fresh parse of the view; x1 = column LIST | 0
FN _sql_view_sel
    ENTER
    ldr x9, [x0, #TB_SE]
    ldp x0, x1, [x9, #SE_SQL]
    bl _sql_lex
    bl _sql_parse_view
    LEAVE

// --------------------------------------------------------------------------
//  functions
// --------------------------------------------------------------------------

// (SF*, status) _sql_func_find(ptr, len, argc) — status 0 ok, 1 wrong
// number of arguments, 2 no such function
FN _sql_func_find
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, #0                     // name seen
    mov x23, #0                     // the any-arity match
    LA x24, _sql_functions
1:  ldr x25, [x24, #SF_NAME]
    cbz x25, 5f
    mov x0, x25
    bl _str_len
    mov x3, x0
    mov x0, x19
    mov x1, x20
    mov x2, x25
    bl nm_eq
    cbz x0, 4f
    mov x22, #1
    ldr x9, [x24, #SF_NARGS]
    cmp x9, x21
    b.eq 8f
    cmn x9, #1
    b.ne 4f
    cbnz x23, 4f
    mov x23, x24
4:  add x24, x24, #SF_SIZE
    b 1b
5:  mov x0, x23
    mov x1, #0
    cbnz x23, 9f
    mov x1, #2
    cbz x22, 9f
    mov x1, #1
    b 9f
8:  mov x0, x24
    mov x1, #0
9:  LEAVE

// (kind, min, max) win_builtin(ptr, len) — kind 0 when not one
win_builtin:
    ENTER
    mov x19, x0
    mov x20, x1
    LA x21, l_winfns
1:  ldr x2, [x21]
    cbz x2, 8f
    mov x0, x19
    mov x1, x20
    bl nm_eq_cstr
    cbnz x0, 2f
    add x21, x21, #32
    b 1b
2:  ldr x0, [x21, #8]
    ldp x1, x2, [x21, #16]
    LEAVE
8:  mov x0, #0
    LEAVE

// --------------------------------------------------------------------------
//  affinity and collation of expressions
// --------------------------------------------------------------------------

// aff _sql_expr_aff(node) — column / CAST / COLLATE / scalar subquery
FN _sql_expr_aff
1:  ldr x9, [x0, #E_OP]
    cmp x9, #OP_COLLATE
    b.ne 2f
    ldr x0, [x0, #E_L]
    b 1b
2:  cmp x9, #OP_CAST
    b.ne 3f
    ldr x0, [x0, #E_AUX]
    ret
3:  cmp x9, #OP_COL
    b.ne 5f
    ldr x10, [x0, #E_V]             // SRC*
    ldr x11, [x0, #(E_V + 8)]       // column
    tbnz x11, #63, 4f
    ldr x12, [x10, #SR_COLS]
    mov x13, #CO_SIZE
    madd x12, x11, x13, x12
    ldr x0, [x12, #CO_AFF]
    ret
4:  mov x0, #AFF_INTEGER            // rowid
    ret
5:  cmp x9, #OP_SUBQ
    b.ne 6f
    ldr x10, [x0, #E_AUX]           // the first result column of the
7:  ldr x11, [x10, #SL_PRIOR]       // leftmost core
    cbz x11, 71f
    mov x10, x11
    b 7b
71: ldr x10, [x10, #SL_COLS]
    cbz x10, 6f
    ldr x11, [x10, #L_N]
    cbz x11, 6f
    ldr x10, [x10, #L_DATA]
    ldr x10, [x10]
    ldr x0, [x10, #RC_EXPR]
    cbz x0, 6f
    b 1b
6:  mov x0, #AFF_NONE
    ret

// (fn, explicit) _sql_expr_coll(node) — COLLATE (explicit) > column's
// collation; for other operators the leftmost operand with an explicit one
FN _sql_expr_coll
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    cbz x19, 8f
    ldr x9, [x19, #E_OP]
    cmp x9, #OP_COLLATE
    b.ne 2f
    ldp x0, x1, [x19, #E_NAME]
    bl _sql_coll_find
    cbnz x0, 1f
    LA x0, l_nocoll
    ldp x1, x2, [x19, #E_NAME]
    mov x3, #0
    bl _sql_msg
    bl _sql_throw
1:  mov x1, #1
    b 9f
2:  cmp x9, #OP_COL
    b.ne 4f
    ldr x10, [x19, #E_V]
    ldr x11, [x19, #(E_V + 8)]
    mov x0, #0
    mov x1, #0
    tbnz x11, #63, 9f
    ldr x12, [x10, #SR_COLS]
    mov x13, #CO_SIZE
    madd x12, x11, x13, x12
    ldr x0, [x12, #CO_COLL]
    mov x1, #0
    b 9f
4:  cmp x9, #OP_CAST                // unary: the operand's
    b.eq 41f
    cmp x9, #OP_NEG
    b.eq 41f
    cmp x9, #OP_BITNOT
    b.eq 41f
    cmp x9, #OP_SUBQ
    b.eq 8f
    cmp x9, #OP_FUNC
    b.eq 8f
    cmp x9, #OP_AGG
    b.eq 8f
    cmp x9, #OP_WIN
    b.eq 8f
    ldr x0, [x19, #E_L]             // binary: an explicit COLLATE in either
    cbz x0, 8f
    bl _sql_expr_coll
    cbnz x1, 9f
    ldr x0, [x19, #E_R]
    cbz x0, 8f
    bl _sql_expr_coll
    cbnz x1, 9f
    b 8f
41: ldr x0, [x19, #E_L]
    bl _sql_expr_coll
    ldr x9, [x19, #E_OP]
    cmp x9, #OP_CAST
    b.ne 9f
    b 9f
8:  mov x0, #0
    mov x1, #0
9:  ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

SECTION_CSTRING
l_nocoll: .asciz "no such collation sequence: "
SECTION_TEXT

// --------------------------------------------------------------------------
//  SELECT resolution
// --------------------------------------------------------------------------

// void _sql_resolve_in(sel, outer) — resolve with an enclosing scope (D4b:
// trigger programs see NEW / OLD through it)
FN _sql_resolve_in
    b resolve_sel

// void _sql_resolve_expr(expr, sel) — resolve one expression in sel's scope
FN _sql_resolve_expr
    mov x2, #0
    b resolve_expr

// expr* _sql_bind_expr(expr, src, sel) — D4b: a copy of a table-level
// expression (CHECK, index term, partial-index WHERE, generated column,
// DEFAULT) whose column names read src's row, resolved in sel
FN _sql_bind_expr
    ENTER
    mov x19, x2
    bl gen_clone
    mov x20, x0
    cbz x20, 9f
    mov x1, x19
    mov x2, #0
    bl resolve_expr
9:  mov x0, x20
    LEAVE

// int _sql_uq_index(tb, k) — the N of sqlite_autoindex_<t>_N that TB_UNIQ
// entry k gets (D4b), 0 when it has no index b-tree of its own: the rowid
// alias's PRIMARY KEY (no index, not numbered), a WITHOUT ROWID table's
// PRIMARY KEY (numbered, the table itself), a constraint on the same
// columns as an earlier one (SQLite drops the duplicate, not numbered)
FN _sql_uq_index
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x19, #TB_UNIQ]
    mov x22, #0                     // j
    mov x23, #0                     // n
1:  cmp x22, x20
    b.hi 90f
    ldr x10, [x21, #L_DATA]
    ldr x24, [x10, x22, lsl #3]
    mov x25, #0                     // 1 = the WITHOUT ROWID pk
    ldr x0, [x24]
    LSTR x1, "pk"
    bl _str_cmp_eq
    cbz x0, 3f
    ldr x9, [x19, #TB_FLAGS]
    tst x9, #TBF_WITHOUT_ROWID
    cset x25, ne
    b.ne 3f
    ldr x9, [x19, #TB_IPK]
    tbz x9, #63, 8f                 // the rowid alias: nothing
3:  mov x26, #0                     // a duplicate of an earlier one?
4:  cmp x26, x22
    b.hs 6f
    ldr x10, [x21, #L_DATA]
    ldr x1, [x10, x26, lsl #3]
    add x26, x26, #1
    ldr x0, [x1]
    LSTR x1, "pk"
    bl _str_cmp_eq
    cbz x0, 5f
    ldr x9, [x19, #TB_IPK]          // (the alias's pk has no index)
    tbz x9, #63, 4b
5:  ldr x10, [x21, #L_DATA]
    sub x9, x26, #1
    ldr x1, [x10, x9, lsl #3]
    mov x0, x19
    mov x2, x24
    bl uq_same
    cbnz x0, 8f
    b 4b
6:  add x23, x23, #1
    cmp x22, x20
    b.ne 8f
    mov x0, x23
    cbz x25, 91f
90: mov x0, #0
91: LEAVE
8:  cmp x22, x20
    b.eq 90b
    add x22, x22, #1
    b 1b

// bool uq_same(tb, e1, e2) — two TB_UNIQ entries on the same columns
uq_same:
    ENTER
    mov x19, x0
    ldr x20, [x1, #8]
    ldr x21, [x2, #8]
    ldr x9, [x20, #L_N]
    ldr x10, [x21, #L_N]
    cmp x9, x10
    b.ne 8f
    mov x22, #0
1:  ldr x9, [x20, #L_N]
    cmp x22, x9
    b.hs 7f
    ldr x10, [x20, #L_DATA]
    ldr x0, [x10, x22, lsl #3]
    mov x1, x19
    bl uq_col
    mov x23, x0
    ldr x10, [x21, #L_DATA]
    ldr x0, [x10, x22, lsl #3]
    mov x1, x19
    bl uq_col
    cmp x0, x23
    b.ne 8f
    add x22, x22, #1
    b 1b
7:  mov x0, #1
    LEAVE
8:  mov x0, #0
    LEAVE

// int uq_col(item, tb) — a TB_UNIQ column item (TK* or CO*) → column index
uq_col:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    ldr x9, [x0]
    cmp x9, #16
    b.hs 1f
    mov x9, x0
    mov x0, x1
    ldp x1, x2, [x9, #TK_PTR]
    bl tb_col
    ldp x29, x30, [sp], #16
    ret
1:  mov x9, x0                      // a CO* (parse-time copy): by name
    mov x0, x1
    ldp x1, x2, [x9, #CO_NAME]
    bl tb_col
    ldp x29, x30, [sp], #16
    ret

// int _sql_tb_col(tb, ptr, len) — column index by name, -1
FN _sql_tb_col
    b tb_col

// void _sql_resolve(sel)
FN _sql_resolve
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x1, #0
    bl resolve_sel
    ldp x29, x30, [sp], #16
    ret

// SEL* leftmost(sel) — leaf
leftmost:
1:  ldr x9, [x0, #SL_PRIOR]
    cbz x9, 2f
    mov x0, x9
    b 1b
2:  ret

// void resolve_sel(sel, outer)
resolve_sel:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x9, [x19, #SL_FLAGS]
    tst x9, #SLF_RESOLVED
    b.ne 99f
    orr x9, x9, #SLF_RESOLVED
    str x9, [x19, #SL_FLAGS]
    LDQ x21, SQT_RV_SCOPE              // WITH: a new CTE scope
    ldr x22, [x19, #SL_WITH]
    cbz x22, 1f
    mov x0, #16
    bl _sql_alloc
    stp x22, x21, [x0]
    STQ x0, SQT_RV_SCOPE, x9
1:  ldr x9, [x19, #SL_PRIOR]
    cbnz x9, 10f
    mov x0, x19                     // a simple core
    mov x1, x20
    mov x2, #1
    bl resolve_core
    b 90f
10: // compound: every core (leftmost first), same column count
    mov x9, x19
11: cbz x9, 12f
    str x20, [x9, #SL_OUTER]
    ldr x9, [x9, #SL_PRIOR]
    b 11b
12: mov x0, x19
    bl resolve_chain_cores
    ldr x0, [x19, #SL_LIMIT]
    mov x1, x19
    mov x2, #0
    bl resolve_expr
    ldr x0, [x19, #SL_OFFSET]
    mov x1, x19
    mov x2, #0
    bl resolve_expr
    ldr x9, [x19, #SL_ORDER]
    cbz x9, 20f
    mov x0, x19
    bl resolve_compound_order
20: mov x0, x19                     // names: the leftmost core's
    bl leftmost
    ldr x9, [x0, #SL_NAMES]
    str x9, [x19, #SL_NAMES]
    mov x0, x19
    bl compound_colls
    mov x0, x19
    bl chain_correl
90: STQ x21, SQT_RV_SCOPE, x9
99: LEAVE

// void gen_exprs(src) — x19 = the core: SR_GENX, a copy of each VIRTUAL
// generated column's expression bound to this source's columns
gen_exprs:
    ENTER
    mov x20, x0
    ldr x21, [x20, #SR_TAB]
    mov x22, #0
    mov x23, #0                     // the array (made on the first one)
1:  ldr x9, [x21, #TB_NCOL]
    cmp x22, x9
    b.hs 9f
    ldr x9, [x21, #TB_COLS]
    mov x10, #CO_SIZE
    madd x24, x22, x10, x9
    ldr x9, [x24, #CO_FLAGS]
    and x9, x9, #(COF_GEN | COF_STORED)
    cmp x9, #COF_GEN
    b.ne 3f
    cbnz x23, 2f
    ldr x9, [x21, #TB_NCOL]
    lsl x0, x9, #3
    bl _sql_alloc
    mov x23, x0
    str x23, [x20, #SR_GENX]
2:  ldr x0, [x24, #CO_DFLT]
    mov x1, x20
    bl gen_clone
    mov x25, x0
    mov x1, x19
    mov x2, #0
    bl resolve_expr
    str x25, [x23, x22, lsl #3]
3:  add x22, x22, #1
    b 1b
9:  LEAVE

// expr* gen_clone(expr, src) — a deep copy; names become src's columns
gen_clone:
    ENTER
    mov x19, x0
    mov x20, x1
    cbz x19, 9f
    ldr x9, [x19, #E_OP]
    cmp x9, #OP_ID
    b.ne 2f
    ldr x21, [x20, #SR_TAB]         // a column of the table
    mov x22, #0
1:  ldr x9, [x21, #TB_NCOL]
    cmp x22, x9
    b.hs 2f
    ldr x9, [x21, #TB_COLS]
    mov x10, #CO_SIZE
    madd x9, x22, x10, x9
    ldp x0, x1, [x9, #CO_NAME]
    ldp x2, x3, [x19, #E_NAME]
    bl nm_eq
    add x22, x22, #1
    cbz x0, 1b
    sub x1, x22, #1
    mov x0, x20
    bl col_node
    ldr x9, [x21, #TB_IPK]          // the rowid alias reads the rowid
    sub x10, x22, #1
    cmp x9, x10
    b.ne 9f
    mov x9, #EF_ROWID
    str x9, [x0, #E_FLAGS]
    b 9f
2:  mov x0, #E_SIZE
    bl _sql_alloc
    mov x21, x0
    mov x1, x19
    mov x2, #E_SIZE
    bl _mem_copy
    ldr x0, [x19, #E_L]
    mov x1, x20
    bl gen_clone
    str x0, [x21, #E_L]
    ldr x0, [x19, #E_R]
    mov x1, x20
    bl gen_clone
    str x0, [x21, #E_R]
    ldr x0, [x19, #E_X]
    mov x1, x20
    bl gen_clone
    str x0, [x21, #E_X]
    ldr x22, [x19, #E_LIST]
    cbz x22, 4f
    mov x23, #0
    mov x24, #0
3:  ldr x9, [x22, #L_N]
    cmp x23, x9
    b.hs 31f
    ldr x9, [x22, #L_DATA]
    ldr x0, [x9, x23, lsl #3]
    mov x1, x20
    bl gen_clone
    mov x1, x0
    mov x0, x24
    bl _list_push
    mov x24, x0
    add x23, x23, #1
    b 3b
31: cbnz x24, 32f
    bl _list_new
    mov x24, x0
32: str x24, [x21, #E_LIST]
4:  mov x0, x21
9:  LEAVE

// void index_hint(src) — SR_HINT: the INDEXED BY name → its IX*
index_hint:
    ENTER
    mov x19, x0
    ldr x9, [x19, #SR_TAB]
    ldr x20, [x9, #TB_IDX]
    cbz x20, 90f
    mov x21, #0
1:  ldr x9, [x20, #L_N]
    cmp x21, x9
    b.hs 90f
    ldr x9, [x20, #L_DATA]
    ldr x22, [x9, x21, lsl #3]
    add x21, x21, #1
    ldp x0, x1, [x22, #IX_NAME]
    ldp x2, x3, [x19, #SR_HINT]
    bl nm_eq
    cbz x0, 1b
    str x22, [x19, #SR_HINT]
    LEAVE
90: LA x0, l_nosuchidx
    ldp x1, x2, [x19, #SR_HINT]
    mov x3, #0
    bl throw_name

// void compound_colls(top) — per column: the collation of the leftmost core
// whose expression has one (a column, COLLATE), else BINARY
compound_colls:
    ENTER
    mov x19, x0
    ldr x20, [x19, #SL_NCOL]
    lsl x0, x20, #3
    add x0, x0, #8
    bl _sql_alloc
    mov x21, x0
    mov x22, #0                     // column
1:  cmp x22, x20
    b.hs 9f
    mov x0, x19
    mov x1, x22
    bl core_coll
    str x0, [x21, x22, lsl #3]
    add x22, x22, #1
    b 1b
9:  str x21, [x19, #SL_RCOLL]
    LEAVE

// (fn, found) core_coll(sel, col) — the chain from sel leftwards
core_coll:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x0, [x19, #SL_PRIOR]
    cbz x0, 1f
    bl core_coll
    cbnz x1, 9f
1:  ldr x9, [x19, #SL_COLS]
    ldr x10, [x9, #L_N]
    mov x0, #0
    mov x1, #0
    cmp x20, x10
    b.hs 9f
    ldr x9, [x9, #L_DATA]
    ldr x9, [x9, x20, lsl #3]
    ldr x21, [x9, #RC_EXPR]
    mov x0, x21
    bl _sql_expr_coll
    cbnz x1, 9f
2:  ldr x9, [x21, #E_OP]            // a column (through CAST) has one
    cmp x9, #OP_CAST
    b.ne 3f
    ldr x21, [x21, #E_L]
    b 2b
3:  cmp x9, #OP_COL
    cset x1, eq
9:  LEAVE

// void chain_correl(top) — a compound is correlated when any core is
chain_correl:
    mov x9, x0
    mov x10, #0
1:  cbz x9, 2f
    ldr x11, [x9, #SL_FLAGS]
    and x11, x11, #SLF_CORREL
    orr x10, x10, x11
    ldr x9, [x9, #SL_PRIOR]
    b 1b
2:  ldr x11, [x0, #SL_FLAGS]
    orr x11, x11, x10
    str x11, [x0, #SL_FLAGS]
    ret

// void resolve_chain_cores(sel) — recursively, prior first
resolve_chain_cores:
    ENTER
    mov x19, x0
    ldr x0, [x19, #SL_PRIOR]
    cbz x0, 1f
    bl resolve_chain_cores
1:  mov x0, x19
    ldr x1, [x19, #SL_OUTER]
    mov x2, #0                      // ORDER BY / LIMIT belong to the compound
    bl resolve_core
    ldr x9, [x19, #SL_PRIOR]
    cbz x9, 9f
    ldr x10, [x9, #SL_NCOL]
    ldr x11, [x19, #SL_NCOL]
    cmp x10, x11
    b.eq 9f
    ldr x9, [x19, #SL_OP]
    LA x1, l_union
    cmp x9, #CO_UNIONALL
    b.ne 2f
    LA x1, l_unionall
2:  cmp x9, #CO_INTERSECT
    b.ne 3f
    LA x1, l_intersect
3:  cmp x9, #CO_EXCEPT
    b.ne 4f
    LA x1, l_except
4:  mov x0, x1
    bl _str_len
    mov x2, x0
    LA x0, l_compound1
    LA x3, l_compound2
    bl throw_name
9:  LEAVE


// cstr ordinal(n) — "1st", "2nd", "3rd", "4th"...
ordinal:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov x19, x0
    bl _sql_int_text
    mov x20, x0
    mov x9, #100
    udiv x10, x19, x9
    msub x10, x10, x9, x19          // n % 100
    LSTR x3, "th"
    sub x11, x10, #11
    cmp x11, #2
    b.ls 1f
    mov x9, #10
    udiv x11, x10, x9
    msub x11, x11, x9, x10          // n % 10
    cmp x11, #1
    b.ne 2f
    LSTR x3, "st"
2:  cmp x11, #2
    b.ne 3f
    LSTR x3, "nd"
3:  cmp x11, #3
    b.ne 1f
    LSTR x3, "rd"
1:  LSTR x0, ""
    mov x2, x1
    mov x1, x20
    bl _sql_msg
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// noreturn term_range_error(index0, ncol, is_group)
term_range_error:
    mov x19, x0
    mov x20, x1
    mov x21, x2
    add x0, x19, #1
    bl ordinal
    mov x22, x0
    mov x0, x20
    bl _sql_int_text
    mov x23, x0
    mov x24, x1
    LA x25, l_obrange1
    cbz x21, 1f
    LA x25, l_gbrange1
1:  mov x0, x25
    bl _str_len
    mov x2, x0
    mov x1, x25
    mov x0, x22
    mov x3, #0
    bl _sql_msg                     // "1st" + " ORDER BY ... and "
    mov x1, x23
    mov x2, x24
    mov x3, #0
    bl _sql_msg
    bl _sql_throw

// int const_int(node) — a plain integer literal (also -n): (ok, value)
const_int:
    ldr x9, [x0, #E_OP]
    cmp x9, #OP_LIT
    b.ne 8f
    ldr x9, [x0, #E_V]
    cmp x9, #V_INT
    b.ne 8f
    ldr x1, [x0, #(E_V + 8)]
    mov x0, #1
    ret
8:  mov x0, #0
    ret

// void resolve_compound_order(top) — terms must name a result column
resolve_compound_order:
    ENTER
    mov x19, x0
    ldr x20, [x19, #SL_ORDER]
    mov x21, #0
1:  ldr x9, [x20, #L_N]
    cmp x21, x9
    b.hs 9f
    ldr x10, [x20, #L_DATA]
    ldr x22, [x10, x21, lsl #3]     // OT*
    ldr x23, [x22, #OT_EXPR]
    ldr x9, [x23, #E_OP]
    cmp x9, #OP_COLLATE
    b.ne 2f
    ldr x23, [x23, #E_L]
2:  mov x0, x23
    bl const_int
    cbz x0, 3f
    sub x1, x1, #1
    ldr x9, [x19, #SL_NCOL]
    cmp x1, x9
    b.hs 8f
    str x1, [x22, #OT_COL]
    b 7f
3:  ldr x9, [x23, #E_OP]            // a name: any core's alias / column name
    cmp x9, #OP_ID
    b.ne 6f
    ldr x9, [x23, #E_TBL]
    cbnz x9, 6f
    mov x24, x19
4:  cbz x24, 6f
    mov x0, x24
    ldp x1, x2, [x23, #E_NAME]
    bl find_result_alias
    tbz x0, #63, 5f
    ldr x24, [x24, #SL_PRIOR]
    b 4b
5:  str x0, [x22, #OT_COL]
    b 7f
6:  mov x0, x19                     // an expression equal to a result column
    mov x1, x23
    bl find_result_expr
    tbnz x0, #63, 81f
    str x0, [x22, #OT_COL]
7:  add x21, x21, #1
    b 1b
8:  mov x0, x21
    ldr x1, [x19, #SL_NCOL]
    mov x2, #0
    bl term_range_error
81: add x0, x21, #1
    bl ordinal
    mov x22, x0
    bl _str_len
    mov x2, x0
    mov x1, x22
    LA x0, l_empty
    LA x3, l_obmatch
    bl throw_name
9:  LEAVE

SECTION_CSTRING
l_empty: .asciz ""
SECTION_TEXT

// int find_result_alias(core, ptr, len) — result column whose alias (or,
// without alias, plain column name) is the name; -1
find_result_alias:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    ldr x22, [x19, #SL_COLS]
    mov x23, #0
1:  ldr x9, [x22, #L_N]
    cmp x23, x9
    b.hs 8f
    ldr x10, [x22, #L_DATA]
    ldr x24, [x10, x23, lsl #3]
    ldp x0, x1, [x24, #RC_ALIAS]
    cbnz x0, 2f
    ldr x9, [x19, #SL_NAMES]        // the column's name
    cbz x9, 3f
    add x9, x9, x23, lsl #4
    ldp x0, x1, [x9]
    ldr x10, [x24, #RC_EXPR]
    ldr x10, [x10, #E_OP]
    cmp x10, #OP_COL
    b.ne 3f
2:  mov x2, x20
    mov x3, x21
    bl nm_eq
    cbnz x0, 9f
3:  add x23, x23, #1
    b 1b
8:  mov x23, #-1
9:  mov x0, x23
    LEAVE

// int find_alias_only(core, ptr, len) — result column with that AS alias, -1
find_alias_only:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    ldr x22, [x19, #SL_COLS]
    mov x23, #0
1:  ldr x9, [x22, #L_N]
    cmp x23, x9
    b.hs 8f
    ldr x10, [x22, #L_DATA]
    ldr x24, [x10, x23, lsl #3]
    ldp x0, x1, [x24, #RC_ALIAS]
    cbz x0, 3f
    mov x2, x20
    mov x3, x21
    bl nm_eq
    cbnz x0, 9f
3:  add x23, x23, #1
    b 1b
8:  mov x23, #-1
9:  mov x0, x23
    LEAVE

// int find_result_expr(top, expr) — a core whose result column is the same
// expression (unresolved: compared structurally by name); -1
find_result_expr:
    ENTER
    mov x19, x0
    mov x20, x1
1:  cbz x19, 8f
    ldr x22, [x19, #SL_COLS]
    mov x23, #0
2:  ldr x9, [x22, #L_N]
    cmp x23, x9
    b.hs 4f
    ldr x10, [x22, #L_DATA]
    ldr x24, [x10, x23, lsl #3]
    ldr x0, [x24, #RC_EXPR]
    mov x1, x20
    bl expr_same
    cbnz x0, 9f
    add x23, x23, #1
    b 2b
4:  ldr x19, [x19, #SL_PRIOR]
    b 1b
8:  mov x23, #-1
9:  mov x0, x23
    LEAVE

// bool expr_same(a, b) — structural equality (ops, names, literals, children)
expr_same:
    ENTER
    mov x19, x0
    mov x20, x1
    cmp x19, x20
    b.eq 7f
    cbz x19, 8f
    cbz x20, 8f
    ldr x9, [x19, #E_OP]
    ldr x10, [x20, #E_OP]
    cmp x9, x10
    b.ne 8f
    cmp x9, #OP_COL
    b.ne 1f
    ldp x9, x10, [x19, #E_V]
    ldp x11, x12, [x20, #E_V]
    cmp x9, x11
    b.ne 8f
    cmp x10, x12
    b.ne 8f
    b 7f
1:  cmp x9, #OP_LIT
    b.ne 2f
    add x0, x19, #E_V
    add x1, x20, #E_V
    mov x2, #0
    bl _sq_value_cmp
    cbnz x0, 8f
    ldr x9, [x19, #E_V]
    ldr x10, [x20, #E_V]
    cmp x9, x10
    b.ne 8f
    b 7f
2:  ldr x9, [x19, #E_FLAGS]
    ldr x10, [x20, #E_FLAGS]
    cmp x9, x10
    b.ne 8f
    ldp x0, x1, [x19, #E_NAME]
    ldp x2, x3, [x20, #E_NAME]
    cmp x1, x3
    b.ne 8f
    cbz x1, 3f
    bl nm_eq
    cbz x0, 8f
3:  ldp x0, x1, [x19, #E_TBL]
    ldp x2, x3, [x20, #E_TBL]
    cmp x1, x3
    b.ne 8f
    cbz x1, 4f
    ldr x9, [x19, #E_OP]
    cmp x9, #OP_FUNC                // E_TBL of a call is its ORDER BY list
    b.eq 8f
    bl nm_eq
    cbz x0, 8f
4:  ldr x0, [x19, #E_L]
    ldr x1, [x20, #E_L]
    bl expr_same
    cbz x0, 8f
    ldr x0, [x19, #E_R]
    ldr x1, [x20, #E_R]
    ldr x9, [x19, #E_OP]
    cmp x9, #OP_FUNC                // E_R of a call is its window
    b.eq 41f
    bl expr_same
    cbz x0, 8f
41: ldr x0, [x19, #E_X]
    ldr x1, [x20, #E_X]
    bl expr_same
    cbz x0, 8f
    ldr x9, [x19, #E_AUX]
    ldr x10, [x20, #E_AUX]
    ldr x11, [x19, #E_OP]
    cmp x11, #OP_CAST
    b.ne 42f
    cmp x9, x10
    b.ne 8f
42: ldr x21, [x19, #E_LIST]
    ldr x22, [x20, #E_LIST]
    cmp x21, x22
    b.eq 7f
    cbz x21, 8f
    cbz x22, 8f
    ldr x9, [x21, #L_N]
    ldr x10, [x22, #L_N]
    cmp x9, x10
    b.ne 8f
    mov x23, #0
5:  ldr x9, [x21, #L_N]
    cmp x23, x9
    b.hs 7f
    ldr x10, [x21, #L_DATA]
    ldr x0, [x10, x23, lsl #3]
    ldr x10, [x22, #L_DATA]
    ldr x1, [x10, x23, lsl #3]
    bl expr_same
    cbz x0, 8f
    add x23, x23, #1
    b 5b
7:  mov x0, #1
    LEAVE
8:  mov x0, #0
    LEAVE

// void resolve_core(sel, outer, own_order) — own_order: ORDER BY / LIMIT are
// this core's (else they belong to the compound and are resolved there)
resolve_core:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x28, x2
    str x20, [x19, #SL_OUTER]
    ldr x9, [x19, #SL_FLAGS]
    orr x9, x9, #SLF_RESOLVED
    str x9, [x19, #SL_FLAGS]
    tst x9, #SLF_VALUES
    b.eq 10f
    // VALUES: the rows' expressions, names column1..N
    ldr x21, [x19, #SL_VALUES]
    mov x22, #0
1:  ldr x9, [x21, #L_N]
    cmp x22, x9
    b.hs 3f
    ldr x10, [x21, #L_DATA]
    ldr x23, [x10, x22, lsl #3]
    mov x24, #0
2:  ldr x9, [x23, #L_N]
    cmp x24, x9
    b.hs 21f
    ldr x10, [x23, #L_DATA]
    ldr x0, [x10, x24, lsl #3]
    mov x1, x19
    mov x2, #0
    bl resolve_expr
    add x24, x24, #1
    b 2b
21: add x22, x22, #1
    b 1b
3:  ldr x10, [x21, #L_DATA]
    ldr x23, [x10]
    ldr x24, [x23, #L_N]
    str x24, [x19, #SL_NCOL]
    lsl x0, x24, #4
    bl _sql_alloc
    str x0, [x19, #SL_NAMES]
    mov x25, x0
    mov x22, #0
4:  cmp x22, x24
    b.hs 5f
    add x0, x22, #1
    bl _sql_int_text
    mov x2, x1
    mov x1, x0
    LA x0, l_column
    mov x3, #0
    bl _sql_msg
    mov x26, x0
    bl _str_len
    add x9, x25, x22, lsl #4
    stp x26, x0, [x9]
    add x22, x22, #1
    b 4b
5:  // a VALUES core as the whole statement / compound part: result columns
    // are the first row's expressions (for collations)
    mov x0, x19
    bl values_rcols
    b 80f
10: // FROM
    mov x0, x19
    bl resolve_from
    // result columns: expand * and t.*
    mov x0, x19
    bl expand_stars
    ldr x21, [x19, #SL_COLS]
    mov x22, #0
11: ldr x9, [x21, #L_N]
    cmp x22, x9
    b.hs 12f
    ldr x10, [x21, #L_DATA]
    ldr x23, [x10, x22, lsl #3]
    ldr x0, [x23, #RC_EXPR]
    mov x1, x19
    mov x2, #(RF_AGG | RF_WIN)
    bl resolve_expr
    add x22, x22, #1
    b 11b
12: ldr x9, [x21, #L_N]
    str x9, [x19, #SL_NCOL]
    mov x0, x19
    bl result_names
    // ON clauses
    ldr x21, [x19, #SL_FROM]
    cbz x21, 14f
    mov x22, #0
13: ldr x9, [x21, #L_N]
    cmp x22, x9
    b.hs 14f
    ldr x10, [x21, #L_DATA]
    ldr x23, [x10, x22, lsl #3]
    ldr x0, [x23, #SR_ON]
    cbz x0, 131f
    mov x1, x19
    mov x2, #0
    bl resolve_expr
131: add x22, x22, #1
    b 13b
14: ldr x0, [x19, #SL_WHERE]
    cbz x0, 15f
    mov x1, x19
    mov x2, #RF_ALIAS
    ldr x9, [x19, #SL_AGGS]         // an aggregate query: the short message
    ldr x10, [x19, #SL_GROUP]
    orr x9, x9, x10
    cbz x9, 141f
    mov x2, #(RF_ALIAS | RF_OBNA)
141: bl resolve_expr
15: ldr x21, [x19, #SL_GROUP]       // GROUP BY: numbers / aliases / exprs
    cbz x21, 17f
    mov x22, #0
16: ldr x9, [x21, #L_N]
    cmp x22, x9
    b.hs 17f
    ldr x10, [x21, #L_DATA]
    ldr x23, [x10, x22, lsl #3]
    mov x0, x23
    bl const_int
    cbz x0, 161f
    sub x1, x1, #1
    ldr x9, [x19, #SL_NCOL]
    cmp x1, x9
    b.hs 162f
    ldr x9, [x19, #SL_COLS]         // the result column's expression
    ldr x9, [x9, #L_DATA]
    ldr x9, [x9, x1, lsl #3]
    ldr x9, [x9, #RC_EXPR]
    ldr x10, [x21, #L_DATA]
    str x9, [x10, x22, lsl #3]
    mov x0, x9
    bl check_no_agg_group
    b 163f
161: mov x0, x23
    mov x1, x19
    mov x2, #(RF_ALIAS | RF_GROUPBY)
    bl resolve_expr
163: add x22, x22, #1
    b 16b
162: mov x0, x22
    ldr x1, [x19, #SL_NCOL]
    mov x2, #1
    bl term_range_error
17: ldr x0, [x19, #SL_HAVING]
    cbz x0, 18f
    mov x1, x19
    mov x2, #(RF_AGG | RF_ALIAS)
    bl resolve_expr
18: cbz x28, 20f                    // ORDER BY (a simple core's)
    ldr x21, [x19, #SL_ORDER]
    cbz x21, 20f
    mov x22, #0
19: ldr x9, [x21, #L_N]
    cmp x22, x9
    b.hs 20f
    ldr x10, [x21, #L_DATA]
    ldr x23, [x10, x22, lsl #3]     // OT*
    ldr x24, [x23, #OT_EXPR]
    mov x0, x24
    bl const_int
    cbz x0, 191f
    sub x1, x1, #1
    ldr x9, [x19, #SL_NCOL]
    cmp x1, x9
    b.hs 193f
    str x1, [x23, #OT_COL]
    b 192f
191: ldr x9, [x24, #E_OP]            // a bare alias of a result column
    cmp x9, #OP_ID
    b.ne 194f
    ldr x9, [x24, #E_TBL]
    cbnz x9, 194f
    mov x0, x19
    ldp x1, x2, [x24, #E_NAME]
    bl find_alias_only
    tbnz x0, #63, 194f
    str x0, [x23, #OT_COL]
    b 192f
194: mov x0, x24
    mov x1, x19
    mov x2, #(RF_AGG | RF_WIN | RF_ALIAS)
    ldr x9, [x19, #SL_AGGS]
    ldr x10, [x19, #SL_GROUP]
    orr x9, x9, x10
    cbnz x9, 195f
    mov x2, #(RF_WIN | RF_ALIAS | RF_OBNA)
195: bl resolve_expr
192: add x22, x22, #1
    b 19b
193: mov x0, x22
    ldr x1, [x19, #SL_NCOL]
    mov x2, #0
    bl term_range_error
20: cbz x28, 21f                    // LIMIT / OFFSET: constants (resolved)
    ldr x0, [x19, #SL_LIMIT]
    cbz x0, 201f
    mov x1, x19
    mov x2, #0
    bl resolve_expr
201: ldr x0, [x19, #SL_OFFSET]
    cbz x0, 21f
    mov x1, x19
    mov x2, #0
    bl resolve_expr
21: // aggregate query?
    ldr x9, [x19, #SL_AGGS]
    ldr x10, [x19, #SL_GROUP]
    orr x9, x9, x10
    cbz x9, 22f
    ldr x9, [x19, #SL_FLAGS]
    orr x9, x9, #SLF_AGG
    str x9, [x19, #SL_FLAGS]
    b 23f
22: ldr x9, [x19, #SL_HAVING]
    cbz x9, 23f
    LA x0, l_having
    bl _sql_throw
23: ldr x9, [x19, #SL_WINS]
    cbz x9, 24f
    ldr x9, [x19, #SL_FLAGS]
    orr x9, x9, #SLF_WINDOW
    str x9, [x19, #SL_FLAGS]
24: mov x0, x19
    bl snapshot_layout
80: mov x0, x19                     // result collations
    bl result_colls
    LEAVE

// void values_rcols(sel) — SL_COLS = RCs of the first VALUES row
values_rcols:
    ENTER
    mov x19, x0
    ldr x9, [x19, #SL_VALUES]
    ldr x9, [x9, #L_DATA]
    ldr x20, [x9]
    mov x21, #0
    mov x22, #0
1:  ldr x9, [x20, #L_N]
    cmp x21, x9
    b.hs 2f
    mov x0, #RC_SIZE
    bl _sql_alloc
    ldr x9, [x20, #L_DATA]
    ldr x9, [x9, x21, lsl #3]
    str x9, [x0, #RC_EXPR]
    mov x1, x0
    mov x0, x22
    bl _list_push
    mov x22, x0
    add x21, x21, #1
    b 1b
2:  str x22, [x19, #SL_COLS]
    LEAVE

// void result_colls(sel) — collation fn per result column
result_colls:
    ENTER
    mov x19, x0
    ldr x20, [x19, #SL_NCOL]
    lsl x0, x20, #3
    add x0, x0, #8
    bl _sql_alloc
    str x0, [x19, #SL_RCOLL]
    mov x21, x0
    mov x22, #0
1:  cmp x22, x20
    b.hs 9f
    ldr x9, [x19, #SL_COLS]
    ldr x9, [x9, #L_DATA]
    ldr x9, [x9, x22, lsl #3]
    ldr x0, [x9, #RC_EXPR]
    bl _sql_expr_coll
    str x0, [x21, x22, lsl #3]
    add x22, x22, #1
    b 1b
9:  LEAVE

// void check_no_agg_group(expr) — an aggregate inside a GROUP BY term
check_no_agg_group:
    ENTER
    mov x19, x0
    cbz x19, 9f
    ldr x9, [x19, #E_OP]
    cmp x9, #OP_AGG
    b.ne 1f
    LA x0, l_aggroup
    bl _sql_throw
1:  ldr x0, [x19, #E_L]
    bl check_no_agg_group
    ldr x0, [x19, #E_R]
    ldr x9, [x19, #E_OP]
    cmp x9, #OP_FUNC
    b.eq 2f
    bl check_no_agg_group
2:  ldr x0, [x19, #E_X]
    bl check_no_agg_group
    ldr x20, [x19, #E_LIST]
    cbz x20, 9f
    mov x21, #0
3:  ldr x9, [x20, #L_N]
    cmp x21, x9
    b.hs 9f
    ldr x10, [x20, #L_DATA]
    ldr x0, [x10, x21, lsl #3]
    bl check_no_agg_group
    add x21, x21, #1
    b 3b
9:  LEAVE

// void snapshot_layout(sel) — SR_SNAP offsets, SL_NSNAP
snapshot_layout:
    ldr x9, [x0, #SL_FROM]
    mov x10, #0                     // slots so far
    cbz x9, 9f
    mov x11, #0
1:  ldr x12, [x9, #L_N]
    cmp x11, x12
    b.hs 9f
    ldr x13, [x9, #L_DATA]
    ldr x13, [x13, x11, lsl #3]
    str x10, [x13, #SR_SNAP]
    ldr x14, [x13, #SR_NCOL]
    add x10, x10, x14
    add x10, x10, #1
    add x11, x11, #1
    b 1b
9:  str x10, [x0, #SL_NSNAP]
    ret

// void result_names(sel) — SL_NAMES: alias | column name | span
result_names:
    ENTER
    mov x19, x0
    ldr x20, [x19, #SL_NCOL]
    lsl x0, x20, #4
    add x0, x0, #16
    bl _sql_alloc
    str x0, [x19, #SL_NAMES]
    mov x21, x0
    mov x22, #0
1:  cmp x22, x20
    b.hs 9f
    ldr x9, [x19, #SL_COLS]
    ldr x9, [x9, #L_DATA]
    ldr x23, [x9, x22, lsl #3]      // RC*
    ldp x0, x1, [x23, #RC_ALIAS]
    cbnz x0, 8f
    ldr x24, [x23, #RC_EXPR]
    ldp x0, x1, [x24, #E_SPAN]
    ldr x9, [x24, #E_OP]
    cmp x9, #OP_COL
    b.ne 8f
    ldr x10, [x24, #E_FLAGS]
    tst x10, #EF_ALIAS
    b.ne 8f
    ldr x10, [x24, #E_V]            // SRC*
    ldr x11, [x24, #(E_V + 8)]
    tbz x11, #63, 2f
    ldp x0, x1, [x24, #E_NAME]      // the rowid, as written
    b 8f
2:  ldr x12, [x10, #SR_COLS]
    mov x13, #CO_SIZE
    madd x12, x11, x13, x12
    ldp x0, x1, [x12, #CO_NAME]
8:  add x9, x21, x22, lsl #4
    stp x0, x1, [x9]
    add x22, x22, #1
    b 1b
9:  LEAVE

// --------------------------------------------------------------------------
//  FROM items
// --------------------------------------------------------------------------

// CTE* | 0 find_cte(ptr, len) — innermost scope first
find_cte:
    ENTER
    mov x19, x0
    mov x20, x1
    LDQ x21, SQT_RV_SCOPE
1:  cbz x21, 8f
    ldr x22, [x21]                  // LIST of CTE*
    mov x23, #0
2:  ldr x9, [x22, #L_N]
    cmp x23, x9
    b.hs 4f
    ldr x10, [x22, #L_DATA]
    ldr x24, [x10, x23, lsl #3]
    ldp x0, x1, [x24, #CT_NAME]
    mov x2, x19
    mov x3, x20
    bl nm_eq
    cbnz x0, 9f
    add x23, x23, #1
    b 2b
4:  ldr x21, [x21, #8]
    b 1b
8:  mov x24, #0
9:  mov x0, x24
    LEAVE

// void _sql_src_cols(src, sel, names LIST | 0) — columns of a subquery
FN _sql_src_cols
src_cols_from_sel:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    ldr x22, [x20, #SL_NCOL]
    str x22, [x19, #SR_NCOL]
    mov x9, #CO_SIZE
    mul x0, x22, x9
    add x0, x0, #CO_SIZE
    bl _sql_alloc
    str x0, [x19, #SR_COLS]
    mov x23, x0
    mov x0, x20
    bl leftmost
    mov x24, x0                     // core holding the result exprs
    mov x25, #0
1:  cmp x25, x22
    b.hs 9f
    mov x9, #CO_SIZE
    madd x26, x25, x9, x23
    ldr x9, [x20, #SL_NAMES]
    add x9, x9, x25, lsl #4
    ldp x10, x11, [x9]
    stp x10, x11, [x26, #CO_NAME]
    cbz x21, 2f                     // CTE / view column list
    ldr x9, [x21, #L_N]
    cmp x25, x9
    b.hs 2f
    ldr x10, [x21, #L_DATA]
    ldr x10, [x10, x25, lsl #3]
    ldp x10, x11, [x10, #TK_PTR]
    stp x10, x11, [x26, #CO_NAME]
2:  ldr x9, [x24, #SL_COLS]
    ldr x9, [x9, #L_DATA]
    ldr x9, [x9, x25, lsl #3]
    ldr x27, [x9, #RC_EXPR]
    mov x0, x27
    bl _sql_expr_aff
    cmp x0, #AFF_NONE               // no affinity → BLOB (none) for a column
    b.ne 3f
    mov x0, #AFF_BLOB
3:  str x0, [x26, #CO_AFF]
    mov x0, x27
    bl _sql_expr_coll
    str x0, [x26, #CO_COLL]
    add x25, x25, #1
    b 1b
9:  LEAVE

// void resolve_from(sel)
resolve_from:
    ENTER
    mov x19, x0
    ldr x20, [x19, #SL_FROM]
    cbz x20, 90f
    mov x21, #0
1:  ldr x9, [x20, #L_N]
    cmp x21, x9
    b.hs 50f
    ldr x10, [x20, #L_DATA]
    ldr x22, [x10, x21, lsl #3]     // SRC*
    str x19, [x22, #SR_SEL]
    str x21, [x22, #SR_LEVEL]
    ldr x9, [x22, #SR_KIND]
    cmp x9, #SK_SUBQ
    b.eq 20f
    cmp x9, #SK_TVF
    b.eq 30f
    // a name: CTE, table or view
    ldp x0, x1, [x22, #SR_NAME]
    bl find_cte
    cbnz x0, 10f
    ldp x0, x1, [x22, #SR_NAME]
    bl _sql_find_table
    cbz x0, 95f
    mov x23, x0
    ldr x9, [x23, #TB_FLAGS]
    tst x9, #TBF_VIEW
    b.ne 15f
    str x23, [x22, #SR_TAB]
    ldr x9, [x23, #TB_NCOL]
    str x9, [x22, #SR_NCOL]
    ldr x9, [x23, #TB_COLS]
    str x9, [x22, #SR_COLS]
    mov x0, x22                     // VIRTUAL generated columns
    bl gen_exprs
    ldr x9, [x22, #SR_HINTL]        // INDEXED BY name: the index
    cmp x9, #0
    b.le 40f
    mov x0, x22
    bl index_hint
    b 40f
10: // a CTE
    mov x23, x0
    str x23, [x22, #SR_CTE]
    ldr x9, [x23, #CT_BUSY]
    cbz x9, 11f
    ldr x10, [x23, #CT_REC]         // inside its own definition: the
    cbz x10, 96f                    // recursive reference
    mov x9, #SK_RSELF
    str x9, [x22, #SR_KIND]
    ldr x9, [x23, #CT_NCOL]
    str x9, [x22, #SR_NCOL]
    ldr x9, [x23, #CT_NAMES]        // CO array prepared by resolve_cte
    str x9, [x22, #SR_COLS]
    b 40f
11: mov x0, x23
    bl resolve_cte
    ldr x9, [x23, #CT_REC]
    mov x10, #SK_SUBQ
    cbz x9, 12f
    mov x10, #SK_RCTE
12: str x10, [x22, #SR_KIND]
    ldr x9, [x23, #CT_SEL]
    str x9, [x22, #SR_SUB]
    ldr x9, [x23, #CT_NCOL]
    str x9, [x22, #SR_NCOL]
    ldr x9, [x23, #CT_NAMES]
    str x9, [x22, #SR_COLS]
    b 40f
15: // a view: a fresh SELECT, resolved without outer scope
    mov x0, x23
    bl _sql_view_sel
    mov x24, x0
    mov x25, x1
    str x24, [x22, #SR_SUB]
    mov x9, #SK_SUBQ
    str x9, [x22, #SR_KIND]
    LDQ x26, SQT_RV_SCOPE
    STQ xzr, SQT_RV_SCOPE, x9
    mov x0, x24
    mov x1, #0
    bl resolve_sel
    STQ x26, SQT_RV_SCOPE, x9
    mov x0, x22
    mov x1, x24
    mov x2, x25
    bl src_cols_from_sel
    b 40f
20: // (subquery)
    ldr x0, [x22, #SR_SUB]
    ldr x1, [x19, #SL_OUTER]
    bl resolve_sel
    mov x0, x22
    ldr x1, [x22, #SR_SUB]
    mov x2, #0
    bl src_cols_from_sel
    ldr x9, [x22, #SR_SUB]          // correlated through it?
    ldr x9, [x9, #SL_FLAGS]
    tst x9, #SLF_CORREL
    b.eq 40f
    ldr x10, [x19, #SL_FLAGS]
    orr x10, x10, #SLF_CORREL
    str x10, [x19, #SL_FLAGS]
    b 40f
30: // table-valued function
    ldr x23, [x22, #SR_ARGS]        // arguments: resolved in the outer scope
    cbz x23, 32f
    mov x24, #0
31: ldr x9, [x23, #L_N]
    cmp x24, x9
    b.hs 32f
    ldr x10, [x23, #L_DATA]
    ldr x0, [x10, x24, lsl #3]
    mov x1, x19                     // earlier FROM items are visible
    mov x2, #0
    bl resolve_expr
    add x24, x24, #1
    b 31b
32: mov x0, x22
    bl _sql_tvf_setup               // Pragma / function table: columns
40: // row buffers
    ldr x9, [x22, #SR_NCOL]
    add x9, x9, #1
    mov x10, #SLOT_SIZE
    mul x0, x9, x10
    bl _sql_alloc
    str x0, [x22, #SR_BUF]
    str x0, [x22, #SR_ROW]
    ldr x9, [x22, #SR_NCOL]
    add x9, x9, #1
    mov x10, #SLOT_SIZE
    mul x0, x9, x10
    bl _sql_alloc
    str x0, [x22, #SR_NULLROW]
    ldr x0, [x22, #SR_NCOL]
    add x0, x0, #1
    bl _sql_alloc
    str x0, [x22, #SR_HIDE]
    ldr x9, [x22, #SR_PSEUDO]       // D4b excluded / new / old: qualified only
    cbz x9, 41f
    ldr x10, [x22, #SR_NCOL]
    add x10, x10, #1
    mov w11, #1
42: subs x10, x10, #1
    b.lo 41f
    strb w11, [x0, x10]
    b 42b
41: add x21, x21, #1
    b 1b
50: // USING / NATURAL → ON terms; hide the right-hand duplicates
    mov x21, #1
51: ldr x9, [x20, #L_N]
    cmp x21, x9
    b.hs 90f
    ldr x10, [x20, #L_DATA]
    ldr x22, [x10, x21, lsl #3]
    ldr x9, [x22, #SR_JOIN]
    tst x9, #JT_NATURAL
    b.eq 52f
    mov x0, x19
    mov x1, x21
    bl natural_using
52: ldr x23, [x22, #SR_USING]
    cbz x23, 59f
    mov x24, #0
53: ldr x9, [x23, #L_N]
    cmp x24, x9
    b.hs 59f
    ldr x10, [x23, #L_DATA]
    ldr x25, [x10, x24, lsl #3]     // TK*
    mov x0, x19
    mov x1, x21
    mov x2, x25
    bl using_term
    add x24, x24, #1
    b 53b
59: add x21, x21, #1
    b 51b
90: LEAVE
95: ldp x1, x2, [x22, #SR_NAME]
    LA x0, l_nosuchtab
    mov x3, #0
    bl throw_name
96: ldp x1, x2, [x22, #SR_NAME]
    LA x0, l_selfref
    mov x3, #0
    bl throw_name

// void natural_using(sel, k) — NATURAL JOIN: USING every column name the
// right item shares with the items to its left
natural_using:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x9, [x19, #SL_FROM]
    ldr x9, [x9, #L_DATA]
    ldr x21, [x9, x20, lsl #3]      // right item
    mov x22, #0                     // column
    mov x23, #0                     // USING list
1:  ldr x9, [x21, #SR_NCOL]
    cmp x22, x9
    b.hs 8f
    ldr x9, [x21, #SR_COLS]
    mov x10, #CO_SIZE
    madd x24, x22, x10, x9
    mov x25, #0                     // any left item with the column?
2:  cmp x25, x20
    b.hs 4f
    ldr x9, [x19, #SL_FROM]
    ldr x9, [x9, #L_DATA]
    ldr x0, [x9, x25, lsl #3]
    ldp x1, x2, [x24, #CO_NAME]
    bl src_col
    tbz x0, #63, 3f
    add x25, x25, #1
    b 2b
3:  mov x0, #TK_SIZE
    bl _sql_alloc
    ldp x9, x10, [x24, #CO_NAME]
    stp x9, x10, [x0, #TK_PTR]
    mov x9, #T_QID
    str x9, [x0, #TK_TYPE]
    mov x1, x0
    mov x0, x23
    bl _list_push
    mov x23, x0
4:  add x22, x22, #1
    b 1b
8:  str x23, [x21, #SR_USING]
    LEAVE

// int src_col(src, ptr, len) — a visible column of the item, -1
src_col:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, #0
1:  ldr x9, [x19, #SR_NCOL]
    cmp x22, x9
    b.hs 8f
    ldr x9, [x19, #SR_COLS]
    mov x10, #CO_SIZE
    madd x9, x22, x10, x9
    ldp x0, x1, [x9, #CO_NAME]
    mov x2, x20
    mov x3, x21
    bl nm_eq
    cbnz x0, 9f
2:  add x22, x22, #1
    b 1b
8:  mov x22, #-1
9:  mov x0, x22
    LEAVE

// void using_term(sel, k, tok) — ON left.c = right.c for USING (c)
using_term:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    ldr x9, [x19, #SL_FROM]
    ldr x9, [x9, #L_DATA]
    ldr x22, [x9, x20, lsl #3]      // right
    mov x0, x22
    ldp x1, x2, [x21, #TK_PTR]
    bl src_col
    tbnz x0, #63, 9f
    mov x23, x0                     // right column
    mov x24, #0                     // left: the first item that has it
1:  cmp x24, x20
    b.hs 9f
    ldr x9, [x19, #SL_FROM]
    ldr x9, [x9, #L_DATA]
    ldr x25, [x9, x24, lsl #3]
    mov x0, x25
    ldp x1, x2, [x21, #TK_PTR]
    bl src_col
    tbz x0, #63, 2f
    add x24, x24, #1
    b 1b
2:  mov x26, x0
    ldr x9, [x25, #SR_HIDE]         // hidden there too: keep looking
    ldrb w9, [x9, x26]
    cbz w9, 3f
    add x24, x24, #1
    b 1b
3:  mov x0, x25                     // left column node
    mov x1, x26
    bl col_node
    mov x27, x0
    mov x0, x22
    mov x1, x23
    bl col_node
    mov x2, x0
    mov x1, x27
    mov x0, #OP_EQ
    bl mk_bin
    mov x27, x0
    ldr x1, [x22, #SR_ON]
    cbz x1, 4f
    mov x2, x1
    mov x1, x27
    mov x0, #OP_AND
    bl mk_bin
    mov x27, x0
4:  str x27, [x22, #SR_ON]
    ldr x9, [x22, #SR_HIDE]
    mov w10, #1
    strb w10, [x9, x23]
    LEAVE
9:  LA x0, l_using1
    ldp x1, x2, [x21, #TK_PTR]
    LA x3, l_using2
    bl throw_name

// node* col_node(src, col) — a bound OP_COL
col_node:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov x19, x0
    mov x20, x1
    mov x0, #E_SIZE
    bl _sql_alloc
    mov x9, #OP_COL
    str x9, [x0, #E_OP]
    stp x19, x20, [x0, #E_V]
    ldr x9, [x19, #SR_COLS]         // name (for result names)
    mov x10, #CO_SIZE
    madd x9, x20, x10, x9
    ldp x10, x11, [x9, #CO_NAME]
    stp x10, x11, [x0, #E_NAME]
    stp x10, x11, [x0, #E_SPAN]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// node* mk_bin(op, l, r)
mk_bin:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    str x21, [sp, #32]
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x0, #E_SIZE
    bl _sql_alloc
    str x19, [x0, #E_OP]
    stp x20, x21, [x0, #E_L]
    ldp x19, x20, [sp, #16]
    ldr x21, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// void vec_rewrite(node) — a comparison of two row values, (a, b) op
// (c, d), becomes scalar comparisons in place: = / IS: a AND chain; <> /
// IS NOT: an OR chain; < <= > >=: a < c OR (a = c AND (b op d)), as
// SQLite's element-by-element rule. Any other mix of a row value (or a
// multi-column subquery) with a scalar: "row value misused".
vec_rewrite:
    ENTER
    mov x19, x0
    ldr x0, [x19, #E_L]
    bl vec_kind
    mov x22, x0
    ldr x0, [x19, #E_R]
    bl vec_kind
    mov x23, x0
    orr x9, x22, x23
    cbz x9, 99f                     // scalars
    cmp x22, #0
    b.le 90f
    cmp x22, x23
    b.ne 90f
    ldr x24, [x19, #E_OP]
    ldr x25, [x19, #E_FLAGS]
    and x25, x25, #EF_NOT
    ldr x9, [x19, #E_L]
    ldr x9, [x9, #E_LIST]
    ldr x27, [x9, #L_DATA]
    ldr x9, [x19, #E_R]
    ldr x9, [x9, #E_LIST]
    ldr x28, [x9, #L_DATA]
    sub x26, x22, #1                // i = n - 1
    cmp x24, #OP_LT
    b.hs 20f
    // = <> IS [NOT]: one comparison per pair
    mov x21, #0                     // accumulated
10: tbnz x26, #63, 50f
    mov x0, x24
    ldr x1, [x27, x26, lsl #3]
    ldr x2, [x28, x26, lsl #3]
    bl mk_bin
    str x25, [x0, #E_FLAGS]
    cbz x21, 12f
    mov x1, x0
    mov x2, x21
    mov x0, #OP_AND
    cmp x24, #OP_NE
    b.eq 11f
    cbz x25, 13f
11: mov x0, #OP_OR
13: bl mk_bin
12: mov x21, x0
    sub x26, x26, #1
    b 10b
20: cmp x24, #OP_IS
    b.eq 30f
    mov x20, #OP_LT                 // < <= > >=: the strict test
    cmp x24, #OP_LE
    b.ls 21f
    mov x20, #OP_GT
21: mov x0, x24
    ldr x1, [x27, x26, lsl #3]
    ldr x2, [x28, x26, lsl #3]
    bl mk_bin
    mov x21, x0
22: sub x26, x26, #1
    tbnz x26, #63, 50f
    mov x0, #OP_EQ
    ldr x1, [x27, x26, lsl #3]
    ldr x2, [x28, x26, lsl #3]
    bl mk_bin
    mov x1, x0
    mov x2, x21
    mov x0, #OP_AND
    bl mk_bin
    mov x21, x0
    mov x0, x20
    ldr x1, [x27, x26, lsl #3]
    ldr x2, [x28, x26, lsl #3]
    bl mk_bin
    mov x1, x0
    mov x2, x21
    mov x0, #OP_OR
    bl mk_bin
    mov x21, x0
    b 22b
30: mov x21, #0                     // (OP_IS is above OP_LT..OP_GE)
    b 10b
50: ldp x22, x23, [x19, #E_SPAN]    // the node becomes the rewrite (its
    mov x0, x19                     // source text kept for column names)
    mov x1, x21
    mov x2, #E_SIZE
    bl _mem_copy
    stp x22, x23, [x19, #E_SPAN]
99: LEAVE
90: LA x0, l_rowmisuse
    bl _sql_throw

// long vec_kind(expr) — leaf: a row value's size; -1: a subquery of more
// than one column; 0: a scalar
vec_kind:
    cbz x0, 8f
    ldr x9, [x0, #E_OP]
    cmp x9, #OP_VECTOR
    b.ne 1f
    ldr x9, [x0, #E_LIST]
    ldr x0, [x9, #L_N]
    ret
1:  cmp x9, #OP_SUBQ
    b.ne 8f
    ldr x9, [x0, #E_AUX]
2:  ldr x10, [x9, #SL_PRIOR]
    cbz x10, 3f
    mov x9, x10
    b 2b
3:  ldr x9, [x9, #SL_COLS]
    ldr x9, [x9, #L_N]
    cmp x9, #1
    b.ls 8f
    mov x0, #-1
    ret
8:  mov x0, #0
    ret

// void expand_stars(sel) — * and t.* into one result column per column
expand_stars:
    ENTER
    mov x19, x0
    ldr x20, [x19, #SL_COLS]
    mov x21, #0                     // new list
    mov x22, #0
1:  ldr x9, [x20, #L_N]
    cmp x22, x9
    b.hs 8f
    ldr x10, [x20, #L_DATA]
    ldr x23, [x10, x22, lsl #3]     // RC*
    ldr x24, [x23, #RC_EXPR]
    ldr x9, [x24, #E_OP]
    cmp x9, #OP_STAR
    b.eq 2f
    mov x0, x21
    mov x1, x23
    bl _list_push
    mov x21, x0
    b 7f
2:  ldr x25, [x19, #SL_FROM]
    cbz x25, 90f
    mov x26, #0                     // FROM item
    mov x28, #0                     // matched a t.*
3:  ldr x9, [x25, #L_N]
    cmp x26, x9
    b.hs 6f
    ldr x10, [x25, #L_DATA]
    ldr x27, [x10, x26, lsl #3]     // SRC*
    ldp x0, x1, [x24, #E_TBL]
    cbz x0, 31f
    ldp x2, x3, [x27, #SR_ALIAS]
    bl nm_eq
    cbz x0, 5f
    mov x28, #1
31: mov x23, #0                     // its columns
4:  ldr x9, [x27, #SR_NCOL]
    cmp x23, x9
    b.hs 5f
    ldp x9, x10, [x24, #E_TBL]      // * hides USING duplicates, t.* does not
    cbnz x9, 41f
    ldr x9, [x27, #SR_HIDE]
    ldrb w9, [x9, x23]
    cbnz w9, 42f
41: mov x0, x25
    mov x1, x27
    mov x2, x23
    bl star_ambig
    mov x0, x27
    mov x1, x23
    bl col_node
    str x0, [sp, #-16]!
    mov x0, #RC_SIZE
    bl _sql_alloc
    ldr x9, [sp], #16
    str x9, [x0, #RC_EXPR]
    mov x1, x0
    mov x0, x21
    bl _list_push
    mov x21, x0
42: add x23, x23, #1
    b 4b
5:  add x26, x26, #1
    b 3b
6:  ldp x0, x1, [x24, #E_TBL]
    cbz x0, 7f
    cbz x28, 91f
7:  add x22, x22, #1
    b 1b
8:  str x21, [x19, #SL_COLS]
    LEAVE
90: LA x0, l_notables
    bl _sql_throw
91: LA x0, l_nosuchtab
    ldp x1, x2, [x24, #E_TBL]
    mov x3, #0
    bl throw_name

// void star_ambig(from, src, col) — `*` expands to main.alias.col: an error
// when another table of the FROM has the same alias and that column
star_ambig:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    ldr x9, [x19, #L_N]
    cmp x9, #2
    b.lo 99f
    ldr x9, [x20, #SR_KIND]
    cmp x9, #SK_TABLE
    b.ne 99f
    ldr x9, [x20, #SR_COLS]
    mov x10, #CO_SIZE
    madd x9, x21, x10, x9
    ldp x22, x23, [x9, #CO_NAME]
    mov x24, #0
1:  ldr x9, [x19, #L_N]
    cmp x24, x9
    b.hs 99f
    ldr x10, [x19, #L_DATA]
    ldr x25, [x10, x24, lsl #3]
    add x24, x24, #1
    cmp x25, x20
    b.eq 1b
    ldr x9, [x25, #SR_KIND]
    cmp x9, #SK_TABLE
    b.ne 1b
    ldp x0, x1, [x25, #SR_ALIAS]
    ldp x2, x3, [x20, #SR_ALIAS]
    bl nm_eq
    cbz x0, 1b
    mov x26, #0
2:  ldr x9, [x25, #SR_NCOL]
    cmp x26, x9
    b.hs 1b
    ldr x9, [x25, #SR_COLS]
    mov x10, #CO_SIZE
    madd x9, x26, x10, x9
    add x26, x26, #1
    ldp x0, x1, [x9, #CO_NAME]
    mov x2, x22
    mov x3, x23
    bl nm_eq
    cbz x0, 2b
    ldr x9, [x25, #SR_HIDE]         // a USING / NATURAL column: not ambiguous
    sub x10, x26, #1
    ldrb w9, [x9, x10]
    cbnz w9, 2b
    ldp x0, x1, [x20, #SR_ALIAS]
    LA x2, l_dot
    bl tmp_join
    mov x2, x1
    mov x1, x0
    mov x3, x22
    mov x4, x23
    LA x0, l_ambigm
    bl msg5
    bl _sql_throw
99: LEAVE

// void resolve_cte(cte) — resolve its SELECT (once); recursive CTEs: the
// initial part first, so the self reference knows its columns
resolve_cte:
    ENTER
    mov x19, x0
    ldr x9, [x19, #CT_NCOL]
    cbnz x9, 99f
    ldr x20, [x19, #CT_SEL]
    // recursive: a compound whose rightmost core refers to the CTE itself
    ldr x9, [x20, #SL_PRIOR]
    cbz x9, 20f
    ldr x9, [x20, #SL_OP]
    cmp x9, #CO_UNION
    b.eq 1f
    cmp x9, #CO_UNIONALL
    b.ne 20f
1:  mov x0, x20
    ldp x1, x2, [x19, #CT_NAME]
    bl sel_refs_name
    cbz x0, 20f
    mov x9, #1
    str x9, [x19, #CT_REC]
    str x20, [x19, #CT_RECSEL]
    ldr x21, [x20, #SL_PRIOR]       // the initial select(s)
    str x21, [x19, #CT_INITSEL]
    mov x9, #1
    str x9, [x19, #CT_BUSY]
    // the initial part: (a chain) resolved as its own select
    ldr x22, [x20, #SL_WITH]        // WITH of the CTE body applies to both
    str x22, [x21, #SL_WITH]
    mov x0, x21
    mov x1, #0
    bl resolve_sel
    mov x0, x19
    mov x1, x21
    bl cte_columns
    // the recursive core (its own ORDER BY / LIMIT are the CTE's: resolved
    // there as a simple core)
    str xzr, [x20, #SL_PRIOR]
    ldr x9, [x20, #SL_FLAGS]
    bic x9, x9, #SLF_RESOLVED
    str x9, [x20, #SL_FLAGS]
    mov x0, x20
    mov x1, #0
    bl resolve_sel
    str x21, [x20, #SL_PRIOR]
    ldr x9, [x20, #SL_AGGS]
    cbnz x9, 90f
    str xzr, [x19, #CT_BUSY]
    b 99f
20: mov x9, #1
    str x9, [x19, #CT_BUSY]
    mov x0, x20
    mov x1, #0
    bl resolve_sel
    str xzr, [x19, #CT_BUSY]
    mov x0, x19
    mov x1, x20
    bl cte_columns
99: LEAVE
90: LA x0, l_recagg
    bl _sql_throw

// void cte_columns(cte, sel) — CT_NCOL, CT_NAMES (a CO array)
cte_columns:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x9, [x19, #CT_COLS]         // a column list: as many as the values
    cbz x9, 1f
    ldr x21, [x9, #L_N]
    ldr x22, [x20, #SL_NCOL]
    cmp x21, x22
    b.eq 1f
    LA x0, l_cten1                  // "table t has N values for M columns"
    ldp x1, x2, [x19, #CT_NAME]
    LA x3, l_cten2
    bl _sql_msg
    mov x23, x0
    mov x0, x22
    bl _sql_int_text
    mov x2, x1
    mov x1, x0
    mov x0, x23
    LA x3, l_cten3
    bl _sql_msg
    mov x23, x0
    mov x0, x21
    bl _sql_int_text
    mov x2, x1
    mov x1, x0
    mov x0, x23
    LA x3, l_cten4
    bl _sql_msg
    bl _sql_throw
1:  sub sp, sp, #SR_SIZE + 16       // a scratch SRC for src_cols_from_sel
    mov x0, sp
    mov x1, x20
    ldr x2, [x19, #CT_COLS]
    bl src_cols_from_sel
    ldr x9, [sp, #SR_NCOL]
    str x9, [x19, #CT_NCOL]
    ldr x9, [sp, #SR_COLS]
    str x9, [x19, #CT_NAMES]
    add sp, sp, #SR_SIZE + 16
    LEAVE

// bool sel_refs_name(sel, ptr, len) — the rightmost core's FROM names it
sel_refs_name:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    ldr x22, [x19, #SL_FROM]
    cbz x22, 8f
    mov x23, #0
1:  ldr x9, [x22, #L_N]
    cmp x23, x9
    b.hs 8f
    ldr x10, [x22, #L_DATA]
    ldr x24, [x10, x23, lsl #3]
    ldr x9, [x24, #SR_KIND]
    cmp x9, #SK_TABLE
    b.ne 2f
    ldp x0, x1, [x24, #SR_NAME]
    mov x2, x20
    mov x3, x21
    bl nm_eq
    cbnz x0, 9f
2:  add x23, x23, #1
    b 1b
8:  mov x0, #0
9:  LEAVE

// --------------------------------------------------------------------------
//  expressions
// --------------------------------------------------------------------------

// (src, col, status) lookup_col(sel, tbl_ptr, tbl_len, ptr, len) — status 0
// none, 1 found, 2 ambiguous
lookup_col:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    mov x24, #0                     // found src
    mov x25, #0                     // found col
    mov x26, #0                     // matches
    ldr x27, [x19, #SL_FROM]
    cbz x27, 8f
    mov x28, #0
1:  ldr x9, [x27, #L_N]
    cmp x28, x9
    b.hs 8f
    ldr x10, [x27, #L_DATA]
    ldr x9, [x10, x28, lsl #3]
    str x9, [sp, #-16]!             // keep the SRC across calls
    cbz x20, 2f
    ldp x0, x1, [x9, #SR_ALIAS]
    mov x2, x20
    mov x3, x21
    bl nm_eq
    cbz x0, 6f
2:  ldr x0, [sp]
    mov x1, x22
    mov x2, x23
    bl src_col
    tbnz x0, #63, 4f
    cbnz x20, 3f                    // unqualified: skip USING duplicates
    ldr x9, [sp]
    ldr x9, [x9, #SR_HIDE]
    ldrb w9, [x9, x0]
    cbnz w9, 6f
3:  ldr x24, [sp]
    mov x25, x0
    add x26, x26, #1
    b 6f
4:  ldr x9, [sp]                    // rowid / oid / _rowid_ of a table
    ldr x10, [x9, #SR_KIND]
    cmp x10, #SK_TABLE
    b.ne 6f
    ldr x10, [x9, #SR_TAB]
    ldr x11, [x10, #TB_FLAGS]
    tst x11, #TBF_WITHOUT_ROWID
    b.ne 6f
    mov x0, x22
    mov x1, x23
    bl is_rowid_name
    cbz x0, 6f
    ldr x24, [sp]
    ldr x10, [x24, #SR_TAB]
    ldr x25, [x10, #TB_IPK]
    add x26, x26, #1
6:  add sp, sp, #16
    add x28, x28, #1
    b 1b
8:  mov x0, x24
    mov x1, x25
    mov x2, #0
    cbz x26, 9f
    mov x2, #1
    cmp x26, #1
    b.eq 9f
    mov x2, #2
9:  LEAVE

// bool is_rowid_name(ptr, len)
is_rowid_name:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov x19, x0
    mov x20, x1
    LA x2, l_rowid
    bl nm_eq_cstr
    cbnz x0, 9f
    mov x0, x19
    mov x1, x20
    LA x2, l_oid
    bl nm_eq_cstr
    cbnz x0, 9f
    mov x0, x19
    mov x1, x20
    LA x2, l_rowid2
    bl nm_eq_cstr
9:  ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// void bind_col(node, src, col, outer) — make node an OP_COL
bind_col:
    ldr x9, [x0, #E_FLAGS]
    and x9, x9, #~(EF_DQS)
    cbz x3, 1f
    orr x9, x9, #EF_OUTER
1:  cmp x2, #0
    b.ge 2f
    orr x9, x9, #EF_ROWID
2:  str x9, [x0, #E_FLAGS]
    mov x9, #OP_COL
    str x9, [x0, #E_OP]
    stp x1, x2, [x0, #E_V]
    ret

// void resolve_id(node, sel, flags)
resolve_id:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x20                    // scope being searched
    mov x23, #0                     // depth (0 = this core)
1:  cbz x22, 20f
    mov x0, x22
    ldp x1, x2, [x19, #E_TBL]
    ldp x3, x4, [x19, #E_NAME]
    bl lookup_col
    cmp x2, #2
    b.eq 90f
    cmp x2, #1
    b.eq 10f
    // a result-column alias (this core only, unqualified)
    cbnz x23, 5f
    tst x21, #RF_ALIAS
    b.eq 5f
    ldr x9, [x19, #E_TBL]
    cbnz x9, 5f
    mov x0, x20
    ldp x1, x2, [x19, #E_NAME]
    bl find_alias_only
    tbnz x0, #63, 5f
    ldr x9, [x20, #SL_COLS]
    ldr x9, [x9, #L_DATA]
    ldr x9, [x9, x0, lsl #3]
    ldr x1, [x9, #RC_EXPR]
    mov x0, x19                     // copy the expression into this node
    mov x2, #E_SIZE
    bl _mem_copy
    ldr x9, [x19, #E_FLAGS]
    orr x9, x9, #EF_ALIAS
    str x9, [x19, #E_FLAGS]
    LEAVE
5:  ldr x22, [x22, #SL_OUTER]
    add x23, x23, #1
    b 1b
10: mov x24, x0
    mov x25, x1
    mov x0, x19
    mov x1, x24
    mov x2, x25
    mov x3, x23
    bl bind_col
    cbz x23, 99f                    // correlated: mark the cores in between
    mov x9, x20
11: cmp x9, x22
    b.eq 99f
    ldr x10, [x9, #SL_FLAGS]
    orr x10, x10, #SLF_CORREL
    str x10, [x9, #SL_FLAGS]
    ldr x9, [x9, #SL_OUTER]
    cbnz x9, 11b
    b 99f
20: // not a column: "x" as a string, TRUE / FALSE
    ldr x9, [x19, #E_FLAGS]
    tst x9, #EF_DQS
    b.eq 21f
    mov x9, #OP_LIT
    str x9, [x19, #E_OP]
    mov x9, #V_STR
    ldp x10, x11, [x19, #E_NAME]
    stp x9, x10, [x19, #E_V]
    str x11, [x19, #(E_V + 16)]
    str xzr, [x19, #E_FLAGS]
    b 99f
21: ldr x9, [x19, #E_TBL]
    cbnz x9, 30f
    ldp x0, x1, [x19, #E_NAME]
    LA x2, l_true
    bl nm_eq_cstr
    mov x24, #1
    cbnz x0, 22f
    ldp x0, x1, [x19, #E_NAME]
    LA x2, l_false
    bl nm_eq_cstr
    mov x24, #0
    cbz x0, 30f
22: mov x9, #OP_LIT
    str x9, [x19, #E_OP]
    mov x9, #V_INT
    stp x9, x24, [x19, #E_V]
    b 99f
30: ldr x9, [x19, #E_TBL]           // no such column: [t.]x
    cbz x9, 31f
    ldp x0, x1, [x19, #E_TBL]
    LA x2, l_dot
    bl tmp_join                     // "t." + name
    ldp x3, x4, [x19, #E_NAME]
    mov x2, x1
    mov x1, x0
    LA x0, l_nosuchcol
    bl msg5
    bl _sql_throw
31: LA x0, l_nosuchcol
    ldp x1, x2, [x19, #E_NAME]
    mov x3, #0
    bl throw_name
90: ldr x9, [x19, #E_TBL]
    cbz x9, 91f
    ldp x0, x1, [x19, #E_TBL]       // t.col
    LA x2, l_dot
    bl tmp_join
    ldp x3, x4, [x19, #E_NAME]
    mov x2, x1
    mov x1, x0
    LA x0, l_ambig
    bl msg5
    bl _sql_throw
91: LA x0, l_ambig
    ldp x1, x2, [x19, #E_NAME]
    mov x3, #0
    bl throw_name
99: LEAVE

SECTION_CSTRING
l_dot: .asciz "."
SECTION_TEXT

// (ptr, len) tmp_join(ptr, len, suffix_cstr)
tmp_join:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x3, x2
    mov x2, x1
    mov x1, x0
    LSTR x0, ""
    bl _sql_msg
    mov x9, x0
    bl _str_len
    mov x1, x0
    mov x0, x9
    ldp x29, x30, [sp], #16
    ret

// cstr msg5(prefix, p1, l1, p2, l2) — prefix + slice + slice
msg5:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    mov x19, x3
    mov x20, x4
    mov x3, #0
    bl _sql_msg
    mov x21, x0
    mov x1, x19
    mov x2, x20
    mov x0, x21
    mov x3, #0
    bl _sql_msg
    ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// void resolve_list(list, sel, flags)
resolve_list:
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
    ldr x0, [x10, x22, lsl #3]
    mov x1, x20
    mov x2, x21
    bl resolve_expr
    add x22, x22, #1
    b 1b
9:  LEAVE

// void resolve_order_list(list of OT*, sel, flags)
resolve_order_list:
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
    ldr x10, [x10, x22, lsl #3]
    ldr x0, [x10, #OT_EXPR]
    mov x1, x20
    mov x2, x21
    bl resolve_expr
    add x22, x22, #1
    b 1b
9:  LEAVE

// void resolve_expr(node, sel, flags)
resolve_expr:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    cbz x19, 99f
    ldr x22, [x19, #E_OP]
    cmp x22, #OP_COL                // already bound (USING, *, aliases)
    b.eq 99f
    cmp x22, #OP_LIT
    b.eq 99f
    cmp x22, #OP_PARAM
    b.eq 99f
    cmp x22, #OP_ID
    b.ne 1f
    mov x0, x19
    mov x1, x20
    mov x2, x21
    bl resolve_id
    b 99f
1:  cmp x22, #OP_EQ                 // a row-value comparison: rewritten
    b.lo 5f
    cmp x22, #OP_IS
    b.hi 5f
    mov x0, x19
    bl vec_rewrite
    ldr x22, [x19, #E_OP]
5:  cmp x22, #OP_SUBQ
    b.eq 2f
    cmp x22, #OP_EXISTS
    b.eq 2f
    cmp x22, #OP_INSEL
    b.ne 3f
    ldr x0, [x19, #E_L]
    mov x1, x20
    mov x2, x21
    bl resolve_expr
2:  ldr x0, [x19, #E_AUX]           // a subquery: this core is its outer
    mov x1, x20
    LDQ x23, SQT_RV_INAGG
    STQ xzr, SQT_RV_INAGG, x9
    bl resolve_sel
    STQ x23, SQT_RV_INAGG, x9
    ldr x9, [x19, #E_AUX]           // correlated beyond this core?
    ldr x9, [x9, #SL_FLAGS]
    b 99f
3:  cmp x22, #OP_FUNC
    b.eq 50f
    cmp x22, #OP_VECTOR
    b.ne 4f
4:  ldr x0, [x19, #E_L]
    mov x1, x20
    mov x2, x21
    bl resolve_expr
    ldr x0, [x19, #E_R]
    mov x1, x20
    mov x2, x21
    bl resolve_expr
    ldr x0, [x19, #E_X]
    mov x1, x20
    mov x2, x21
    bl resolve_expr
    ldr x0, [x19, #E_LIST]
    mov x1, x20
    mov x2, x21
    bl resolve_list
    b 99f

50: // a function call
    ldp x0, x1, [x19, #E_NAME]
    bl win_builtin
    cbz x0, 60f
    mov x23, x0                     // window-only built-in
    mov x24, x1
    mov x25, x2
    ldr x9, [x19, #E_R]
    cbz x9, 91f                     // needs OVER
    tst x21, #RF_WIN
    b.eq 91f
    ldr x9, [x19, #E_LIST]
    ldr x9, [x9, #L_N]
    cmp x9, x24
    b.lo 92f
    cmp x9, x25
    b.hi 92f
    mov x0, #WN_SIZE
    bl _sql_alloc
    mov x26, x0
    str x23, [x26, #WN_KIND]
    b 70f
60: ldp x0, x1, [x19, #E_NAME]
    ldr x2, [x19, #E_LIST]
    ldr x2, [x2, #L_N]
    ldr x9, [x19, #E_FLAGS]
    tst x9, #EF_STAR                // count(*) is count()
    b.eq 61f
    mov x2, #0
61: bl _sql_func_find
    cmp x1, #2
    b.eq 93f
    cmp x1, #1
    b.eq 92f
    mov x23, x0                     // SF*
    str x23, [x19, #E_AUX]
    ldr x9, [x23, #SF_FLAGS]
    tst x9, #SFF_AGG
    b.ne 65f
    // scalar
    ldr x9, [x19, #E_R]
    cbnz x9, 911f                   // OVER on a scalar
    ldr x9, [x19, #E_X]
    cbnz x9, 94f                    // FILTER on a scalar
    b 4b                            // args (E_LIST); E_R/E_X are 0
65: // aggregate
    ldr x9, [x19, #E_FLAGS]
    tst x9, #EF_DISTINCT
    b.eq 66f
    ldr x10, [x19, #E_LIST]
    ldr x10, [x10, #L_N]
    cmp x10, #1
    b.ne 95f
66: ldr x9, [x19, #E_R]
    cbnz x9, 68f
    // a plain aggregate
    tst x21, #RF_AGG
    b.eq 96f
    LDQ x9, SQT_RV_INAGG
    cbnz x9, 97f
    mov x0, #AG_SIZE
    bl _sql_alloc
    mov x24, x0
    str x19, [x24, #AG_NODE]
    str x23, [x24, #AG_SF]
    ldr x9, [x19, #E_LIST]
    ldr x9, [x9, #L_N]
    str x9, [x24, #AG_ARGC]
    ldr x9, [x19, #E_TBL]           // ORDER BY inside the call
    str x9, [x24, #AG_ORDER]
    str x24, [x19, #E_AUX2]
    mov x9, #OP_AGG
    str x9, [x19, #E_OP]
    ldr x0, [x20, #SL_AGGS]
    mov x1, x24
    bl _list_push
    str x0, [x20, #SL_AGGS]
    mov x9, #1
    STQ x9, SQT_RV_INAGG, x10
    ldr x0, [x19, #E_LIST]
    mov x1, x20
    mov x2, x21
    bl resolve_list
    ldr x0, [x19, #E_X]
    mov x1, x20
    mov x2, x21
    bl resolve_expr
    ldr x0, [x24, #AG_ORDER]
    mov x1, x20
    mov x2, x21
    bl resolve_order_list
    STQ xzr, SQT_RV_INAGG, x10
    b 99f
68: tst x21, #RF_WIN                // an aggregate with OVER
    b.eq 91f
    mov x0, #WN_SIZE
    bl _sql_alloc
    mov x26, x0
    mov x0, #AG_SIZE
    bl _sql_alloc
    str x0, [x26, #WN_AG]
    str x19, [x0, #AG_NODE]
    str x23, [x0, #AG_SF]
    ldr x9, [x19, #E_LIST]
    ldr x9, [x9, #L_N]
    str x9, [x0, #AG_ARGC]
70: // a window call: E_AUX2 = WN*
    str x19, [x26, #WN_NODE]
    str x26, [x19, #E_AUX2]
    mov x9, #OP_WIN
    str x9, [x19, #E_OP]
    ldr x0, [x19, #E_R]             // the window definition (named base)
    mov x1, x20
    bl window_def
    str x0, [x26, #WN_DEF]
    ldr x0, [x20, #SL_WINS]
    mov x1, x26
    bl _list_push
    str x0, [x20, #SL_WINS]
    ldr x0, [x19, #E_LIST]          // arguments, FILTER: no windows inside
    mov x1, x20
    and x2, x21, #~RF_WIN
    bl resolve_list
    ldr x0, [x19, #E_X]
    mov x1, x20
    and x2, x21, #~RF_WIN
    bl resolve_expr
    b 99f
91: LA x0, l_miswin
    b 98f
911: LA x0, l_empty
    ldp x1, x2, [x19, #E_NAME]
    LA x3, l_notwin
    bl throw_name
92: LA x0, l_wrongargs
    ldp x1, x2, [x19, #E_NAME]
    LA x3, l_parens
    bl throw_name
93: ldp x0, x1, [x19, #E_NAME]     // match(x, y): SQLite's overloadable stub
    LA x2, l_matchfn
    mov x3, #5
    bl nm_eq
    cbz x0, 931f
    ldr x9, [x19, #E_LIST]
    ldr x9, [x9, #L_N]
    cmp x9, #2
    b.ne 931f
    LA x0, l_matchctx
    bl _sql_throw
931: LA x0, l_nosuchfn
    ldp x1, x2, [x19, #E_NAME]
    mov x3, #0
    bl throw_name
94: LA x0, l_filter
    b 98f
95: LA x0, l_distinct1
    bl _sql_throw
96: tst x21, #RF_GROUPBY
    b.eq 961f
    LA x0, l_aggroup
    bl _sql_throw
961: LA x0, l_misagg                // ORDER BY of a non-aggregate query
    tst x21, #RF_OBNA
    b.ne 98f
97: LA x0, l_misaggfn
98: ldp x1, x2, [x19, #E_NAME]
    LA x3, l_parens
    bl throw_name
99: LEAVE

// WD* window_def(wd, sel) — a reference to a named window, or a spec with
// a base: merged into a resolved definition
window_def:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x9, [x19, #WD_BASE]
    cbz x9, 50f
    // find the named window
    ldr x21, [x20, #SL_WINDOWS]
    cbz x21, 90f
    mov x22, #0
1:  ldr x9, [x21, #L_N]
    cmp x22, x9
    b.hs 90f
    ldr x10, [x21, #L_DATA]
    ldr x23, [x10, x22, lsl #3]
    ldp x0, x1, [x23, #WD_NAME]
    ldp x2, x3, [x19, #WD_BASE]
    bl nm_eq
    cbnz x0, 2f
    add x22, x22, #1
    b 1b
2:  ldr x9, [x19, #WD_FTYPE]        // OVER name: the window itself
    cmn x9, #1
    b.ne 3f
    mov x19, x23
    b 50f
3:  ldr x9, [x19, #WD_PART]         // (base ...): what it may not override
    LA x0, l_ovpart
    cbnz x9, 39f
    ldr x9, [x19, #WD_ORDER]
    ldr x10, [x23, #WD_ORDER]
    LA x0, l_ovorder
    cbz x9, 31f
    cbnz x10, 39f
31: ldr x9, [x23, #WD_FTYPE]
    LA x0, l_ovframe
    cbz x9, 32f
39: ldp x1, x2, [x19, #WD_BASE]
    mov x3, #0
    bl throw_name
32: mov x0, #WD_SIZE                // partition from the base
    bl _sql_alloc
    mov x24, x0
    mov x1, x19
    mov x2, #WD_SIZE
    bl _mem_copy
    ldr x9, [x23, #WD_PART]
    str x9, [x24, #WD_PART]
    ldr x9, [x24, #WD_ORDER]
    cbnz x9, 4f
    ldr x9, [x23, #WD_ORDER]
    str x9, [x24, #WD_ORDER]
4:  ldr x9, [x24, #WD_FTYPE]
    cbnz x9, 5f
    ldp x9, x10, [x23, #WD_FTYPE]
    stp x9, x10, [x24, #WD_FTYPE]
    ldp x9, x10, [x23, #WD_SEXPR]
    stp x9, x10, [x24, #WD_SEXPR]
    ldp x9, x10, [x23, #WD_EEXPR]
    stp x9, x10, [x24, #WD_EEXPR]
5:  mov x19, x24
50: // resolve the definition's expressions (once)
    ldr x9, [x19, #WD_NLEN]
    ldr x0, [x19, #WD_PART]         // (aggregates allowed: an aggregate query)
    mov x1, x20
    mov x2, #RF_AGG
    bl resolve_list
    ldr x0, [x19, #WD_ORDER]
    mov x1, x20
    mov x2, #RF_AGG
    bl resolve_order_list
    ldr x0, [x19, #WD_SEXPR]
    mov x1, x20
    mov x2, #0
    bl resolve_expr
    ldr x0, [x19, #WD_EEXPR]
    mov x1, x20
    mov x2, #0
    bl resolve_expr
    mov x0, x19
    LEAVE
90: LA x0, l_nowin
    ldp x1, x2, [x19, #WD_BASE]
    mov x3, #0
    bl throw_name
