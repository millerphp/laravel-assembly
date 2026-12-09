// ============================================================================
//  SQL PRAGMAs and table-valued functions (AArch64) — the read-only
//  PRAGMAs (as statements and as pragma_xxx(...) table-valued functions)
//  and the library's table-valued functions (_sql_tvfs).
//  Contract: framework/View/ENGINE.md, "SQL engine"; layouts: sql.inc.
//
//    (id, cols) _sql_pragma_find(ptr, len)    id 0 = unknown; cols "a,b,c"
//    ROWSET*    _sql_pragma_run(id, arg_ptr, arg_len)   arg 0 = none
//    void       _sql_tvf_setup(src)          FROM item → columns (resolve)
//    ROWSET*    _sql_tvf_run(src)            rows for the current arguments
//    (CO*, n)   _sql_cols_from(cstr)         "a,b" → column array
// ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"
.include "sqlthread.inc"

.equ P_TABLE_INFO, 1
.equ P_TABLE_XINFO, 2
.equ P_INDEX_LIST, 3
.equ P_INDEX_INFO, 4
.equ P_INDEX_XINFO, 5
.equ P_FK_LIST, 6
.equ P_USER_VERSION, 7
.equ P_SCHEMA_VERSION, 8
.equ P_PAGE_SIZE, 9
.equ P_PAGE_COUNT, 10
.equ P_FREELIST_COUNT, 11
.equ P_ENCODING, 12
.equ P_FOREIGN_KEYS, 13
.equ P_APPLICATION_ID, 14

SECTION_CONST
.p2align 3
l_pragmas:
    .quad l_pn1, P_TABLE_INFO, l_pc1
    .quad l_pn2, P_TABLE_XINFO, l_pc2
    .quad l_pn3, P_INDEX_LIST, l_pc3
    .quad l_pn4, P_INDEX_INFO, l_pc4
    .quad l_pn5, P_INDEX_XINFO, l_pc5
    .quad l_pn6, P_FK_LIST, l_pc6
    .quad l_pn7, P_USER_VERSION, l_pn7
    .quad l_pn8, P_SCHEMA_VERSION, l_pn8
    .quad l_pn9, P_PAGE_SIZE, l_pn9
    .quad l_pn10, P_PAGE_COUNT, l_pn10
    .quad l_pn11, P_FREELIST_COUNT, l_pn11
    .quad l_pn12, P_ENCODING, l_pn12
    .quad l_pn13, P_FOREIGN_KEYS, l_pn13
    .quad l_pn14, P_APPLICATION_ID, l_pn14
    .quad 0, 0, 0

SECTION_CSTRING
l_pn1:  .asciz "table_info"
l_pn2:  .asciz "table_xinfo"
l_pn3:  .asciz "index_list"
l_pn4:  .asciz "index_info"
l_pn5:  .asciz "index_xinfo"
l_pn6:  .asciz "foreign_key_list"
l_pn7:  .asciz "user_version"
l_pn8:  .asciz "schema_version"
l_pn9:  .asciz "page_size"
l_pn10: .asciz "page_count"
l_pn11: .asciz "freelist_count"
l_pn12: .asciz "encoding"
l_pn13: .asciz "foreign_keys"
l_pn14: .asciz "application_id"
l_pc1:  .asciz "cid,name,type,notnull,dflt_value,pk"
l_pc2:  .asciz "cid,name,type,notnull,dflt_value,pk,hidden"
l_pc3:  .asciz "seq,name,unique,origin,partial"
l_pc4:  .asciz "seqno,cid,name"
l_pc5:  .asciz "seqno,cid,name,desc,coll,key"
l_pc6:  .asciz "id,seq,table,from,to,on_update,on_delete,match"
l_utf8: .asciz "UTF-8"
l_pragma_: .asciz "pragma_"
l_nosuchtab: .asciz "no such table: "
l_toomany1: .asciz "too many arguments on "
l_toomany2: .asciz "() - max "
l_stdtypes: .asciz "INT"
l_st2:  .asciz "INTEGER"
l_st3:  .asciz "REAL"
l_st4:  .asciz "TEXT"
l_st5:  .asciz "BLOB"
l_st6:  .asciz "ANY"

SECTION_TEXT

// (id, cols) _sql_pragma_find(ptr, len)
FN _sql_pragma_find
    ENTER
    mov x19, x0
    mov x20, x1
    LA x21, l_pragmas
1:  ldr x22, [x21]
    cbz x22, 8f
    mov x0, x22
    bl _str_len
    mov x3, x0
    cmp x3, x20
    b.ne 2f
    mov x0, x19
    mov x1, x20
    mov x2, x22
    bl _coll_nocase
    cbz x0, 3f
2:  add x21, x21, #24
    b 1b
3:  ldr x0, [x21, #8]
    ldr x1, [x21, #16]
    LEAVE
8:  mov x0, #0
    mov x1, #0
    LEAVE

// (CO*, n) _sql_cols_from(cstr) — "a,b,c": columns without type (BLOB)
FN _sql_cols_from
    ENTER
    mov x19, x0
    mov x20, #1                     // count
    mov x9, x19
1:  ldrb w10, [x9], #1
    cbz w10, 2f
    cmp w10, #','
    b.ne 1b
    add x20, x20, #1
    b 1b
2:  add x0, x20, #1
    mov x9, #CO_SIZE
    mul x0, x0, x9
    bl _sql_alloc
    mov x21, x0
    mov x22, #0                     // column
    mov x23, x19                    // start
    mov x24, x19
3:  ldrb w10, [x24]
    cbz w10, 4f
    cmp w10, #','
    b.eq 4f
    add x24, x24, #1
    b 3b
4:  mov x9, #CO_SIZE
    madd x9, x22, x9, x21
    sub x11, x24, x23
    stp x23, x11, [x9, #CO_NAME]
    mov x11, #AFF_BLOB
    str x11, [x9, #CO_AFF]
    add x22, x22, #1
    ldrb w10, [x24]
    cbz w10, 9f
    add x24, x24, #1
    mov x23, x24
    b 3b
9:  mov x0, x21
    mov x1, x20
    LEAVE

// --- row building ----------------------------------------------------------

// void put_int(row, i, v) / put_str(row, i, ptr, len) / put_cstr(row, i, cstr)
put_int:
    mov x9, #SLOT_SIZE
    madd x9, x1, x9, x0
    mov x10, #V_INT
    stp x10, x2, [x9]
    str xzr, [x9, #16]
    ret
put_str:
    mov x9, #SLOT_SIZE
    madd x9, x1, x9, x0
    mov x10, #V_STR
    stp x10, x2, [x9]
    str x3, [x9, #16]
    ret
put_cstr:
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
    bl put_str
    ldp x19, x20, [sp, #16]
    ldr x21, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// ROWSET* one_int(v)
one_int:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    mov x0, #1
    bl _rs_new
    str x0, [sp, #24]
    bl _rs_push
    mov x1, #0
    mov x2, x19
    bl put_int
    ldr x0, [sp, #24]
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// pager* the_pager()
the_pager:
    LDQ x9, SQT_DB
    ldr x0, [x9, #DB_PAGER]
    ret

// ROWSET* _sql_pragma_run(id, arg_ptr, arg_len)
FN _sql_pragma_run
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    bl the_pager
    mov x22, x0
    cmp x19, #P_USER_VERSION
    b.ne 1f
    ldr x0, [x22, #PG_USERVER]
    sxtw x0, w0
    b 80f
1:  cmp x19, #P_SCHEMA_VERSION
    b.ne 2f
    ldr x0, [x22, #PG_COOKIE]
    b 80f
2:  cmp x19, #P_PAGE_SIZE
    b.ne 3f
    ldr x0, [x22, #PG_PSIZE]
    b 80f
3:  cmp x19, #P_PAGE_COUNT
    b.ne 4f
    ldr x0, [x22, #PG_NPAGES]
    b 80f
4:  cmp x19, #P_FREELIST_COUNT
    b.ne 5f
    ldr x0, [x22, #PG_FREECOUNT]
    b 80f
5:  cmp x19, #P_FOREIGN_KEYS
    b.ne 6f
    LDQ x9, SQT_DB
    ldr x0, [x9, #DB_FKON]
    b 80f
6:  cmp x19, #P_APPLICATION_ID
    b.ne 7f
    ldr x0, [x22, #PG_APPID]
    sxtw x0, w0
    b 80f
7:  cmp x19, #P_ENCODING
    b.ne 10f
    mov x0, #1
    bl _rs_new
    mov x23, x0
    bl _rs_push
    mov x1, #0
    LA x2, l_utf8
    bl put_cstr
    mov x0, x23
    LEAVE
10: // the rest name a table / an index
    cbz x20, 90f
    cmp x19, #P_INDEX_INFO
    b.eq 40f
    cmp x19, #P_INDEX_XINFO
    b.eq 40f
    mov x0, x20
    mov x1, x21
    bl _sql_find_table
    cbz x0, 90f
    mov x23, x0
    ldr x9, [x23, #TB_FLAGS]
    tst x9, #TBF_VIEW
    b.ne 11f
    cmp x19, #P_INDEX_LIST
    b.eq 30f
    cmp x19, #P_FK_LIST
    b.eq 50f
    mov x0, x23
    mov x1, x19
    bl table_info
    LEAVE
11: // a view: its columns (no types beyond what the select gives)
    cmp x19, #P_TABLE_XINFO
    b.hi 90f
    mov x0, x23
    bl _sql_view_sel
    mov x24, x0
    mov x25, x1
    bl _sql_resolve
    mov x0, #SR_SIZE
    bl _sql_alloc
    mov x26, x0
    mov x1, x24
    mov x2, x25
    bl _sql_src_cols
    ldr x9, [x26, #SR_NCOL]
    str x9, [x23, #TB_NCOL]
    ldr x9, [x26, #SR_COLS]
    str x9, [x23, #TB_COLS]
    mov x0, x23
    mov x1, x19
    bl table_info
    LEAVE
30: mov x0, x23
    bl index_list
    LEAVE
40: mov x0, x20
    mov x1, x21
    bl find_index
    cbz x0, 90f
    mov x1, x19
    bl index_info
    LEAVE
50: mov x0, x23
    bl fk_list
    LEAVE
80: bl one_int
    LEAVE
90: mov x0, #1
    bl _rs_new
    LEAVE

// bool slice_ieq_cstr(ptr, len, cstr)
slice_ieq_cstr:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    str x21, [sp, #32]
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x0, x2
    bl _str_len
    cmp x0, x20
    b.ne 8f
    mov x3, x0
    mov x0, x19
    mov x1, x20
    mov x2, x21
    bl _coll_nocase
    cmp x0, #0
    cset x0, eq
    b 9f
8:  mov x0, #0
9:  ldp x19, x20, [sp, #16]
    ldr x21, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// (ptr, len) std_type(ptr, len) — INT INTEGER REAL TEXT BLOB ANY in capitals
std_type:
    ENTER
    mov x19, x0
    mov x20, x1
    LA x21, l_stdtypes
    mov x22, #6
1:  mov x0, x19
    mov x1, x20
    mov x2, x21
    bl slice_ieq_cstr
    cbnz x0, 5f
    mov x0, x21
    bl _str_len
    add x21, x21, x0
    add x21, x21, #1
    subs x22, x22, #1
    b.ne 1b
    mov x0, x19
    mov x1, x20
    LEAVE
5:  mov x0, x21
    mov x1, x20
    LEAVE

// ROWSET* table_info(tb, id)
table_info:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x0, #7
    bl _rs_new
    mov x21, x0
    mov x22, #0                     // column
    mov x23, #0                     // hidden so far
1:  ldr x9, [x19, #TB_NCOL]
    cmp x22, x9
    b.hs 9f
    ldr x9, [x19, #TB_COLS]
    mov x10, #CO_SIZE
    madd x24, x22, x10, x9          // CO*
    ldr x25, [x24, #CO_FLAGS]
    mov x26, #0                     // hidden: 2 virtual, 3 stored
    tst x25, #COF_GEN
    b.eq 2f
    mov x26, #2
    tst x25, #COF_STORED
    b.eq 11f
    mov x26, #3
11: cmp x20, #P_TABLE_XINFO
    b.eq 2f
    add x23, x23, #1
    b 8f
2:  mov x0, x21
    bl _rs_push
    mov x27, x0
    mov x1, #0
    sub x2, x22, x23
    bl put_int
    ldp x2, x3, [x24, #CO_NAME]
    mov x0, x27
    mov x1, #1
    bl put_str
    ldp x0, x1, [x24, #CO_TYPE]
    cbnz x0, 3f
    LA x0, l_empty
    mov x1, #0
3:  bl std_type
    mov x2, x0
    mov x3, x1
    mov x0, x27
    mov x1, #2
    bl put_str
    and x2, x25, #COF_NOTNULL
    mov x0, x27
    mov x1, #3
    bl put_int
    ldp x2, x3, [x24, #CO_DSPAN]
    cbz x2, 4f
    mov x0, x27
    mov x1, #4
    bl put_str
4:  ldr x2, [x24, #CO_PK]
    mov x0, x27
    mov x1, #5
    bl put_int
    cmp x20, #P_TABLE_XINFO
    b.ne 8f
    mov x0, x27
    mov x1, #6
    mov x2, x26
    bl put_int
8:  add x22, x22, #1
    b 1b
9:  mov x0, x21
    LEAVE

SECTION_CSTRING
l_empty: .asciz ""
SECTION_TEXT

// ROWSET* index_list(tb) — most recently created first (SQLite's list)
index_list:
    ENTER
    mov x19, x0
    mov x0, #5
    bl _rs_new
    mov x20, x0
    mov x21, #0                     // seq
    ldr x9, [x19, #TB_PK]           // WITHOUT ROWID: its primary key is listed
    cbz x9, 0f                      // after the explicit indexes
0:  ldr x22, [x19, #TB_IDX]
    cbz x22, 5f
    ldr x23, [x22, #L_N]
1:  cbz x23, 5f
    sub x23, x23, #1
    ldr x10, [x22, #L_DATA]
    ldr x0, [x10, x23, lsl #3]
    mov x1, x21
    mov x2, x20
    bl index_row
    add x21, x21, #1
    b 1b
5:  ldr x0, [x19, #TB_PK]
    cbz x0, 9f
    mov x1, x21
    mov x2, x20
    bl index_row
9:  mov x0, x20
    LEAVE

// void index_row(ix, seq, rs)
index_row:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x0, x2
    bl _rs_push
    mov x21, x0
    mov x1, #0
    mov x2, x20
    bl put_int
    ldp x2, x3, [x19, #IX_NAME]
    cbnz x2, 1f
    ldr x9, [x19, #IX_TAB]          // a WITHOUT ROWID key: sqlite_autoindex_t_1
    ldp x1, x2, [x9, #TB_NAME]
    LA x0, l_autoidx
    LA x3, l_one
    bl _sql_msg
    mov x22, x0
    bl _str_len
    mov x3, x0
    mov x2, x22
1:  mov x0, x21
    mov x1, #1
    bl put_str
    ldr x2, [x19, #IX_UNIQUE]
    mov x0, x21
    mov x1, #2
    bl put_int
    ldr x2, [x19, #IX_ORIGIN]
    mov x0, x21
    mov x1, #3
    bl put_cstr
    ldr x2, [x19, #IX_WHERE]
    cmp x2, #0
    cset x2, ne
    mov x0, x21
    mov x1, #4
    bl put_int
    LEAVE

SECTION_CSTRING
l_autoidx: .asciz "sqlite_autoindex_"
l_one:     .asciz "_1"
SECTION_TEXT

// IX* | 0 find_index(ptr, len) — an index by name, through its table
find_index:
    ENTER
    mov x19, x0
    mov x20, x1
    LDQ x9, SQT_DB
    ldr x0, [x9, #DB_PAGER]
    bl _schema_get
    cbnz x1, 8f
    mov x1, x19
    mov x2, x20
    bl _schema_find
    cbz x0, 8f
    mov x21, x0
    ldr x9, [x21, #SE_KIND]
    cmp x9, #SEK_INDEX
    b.ne 8f
    ldp x0, x1, [x21, #SE_TBL]
    bl _sql_find_table
    cbz x0, 8f
    ldr x22, [x0, #TB_IDX]
    cbz x22, 8f
    mov x23, #0
1:  ldr x9, [x22, #L_N]
    cmp x23, x9
    b.hs 8f
    ldr x10, [x22, #L_DATA]
    ldr x24, [x10, x23, lsl #3]
    ldp x0, x1, [x24, #IX_NAME]
    mov x2, x19
    mov x3, x20
    cmp x1, x3
    b.ne 2f
    bl _coll_nocase
    cbz x0, 9f
2:  add x23, x23, #1
    b 1b
8:  mov x0, #0
    LEAVE
9:  mov x0, x24
    LEAVE

// ROWSET* index_info(ix, id)
index_info:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x0, #6
    bl _rs_new
    mov x21, x0
    ldr x22, [x19, #IX_NKEY]
    cmp x20, #P_INDEX_XINFO
    b.ne 1f
    ldr x22, [x19, #IX_NFIELD]
1:  ldr x25, [x19, #IX_TAB]
    mov x23, #0
2:  cmp x23, x22
    b.hs 9f
    mov x0, x21
    bl _rs_push
    mov x24, x0
    mov x1, #0
    mov x2, x23
    bl put_int
    ldr x9, [x19, #IX_COLS]
    ldr x26, [x9, x23, lsl #3]      // column
    mov x0, x24
    mov x1, #1
    mov x2, x26
    bl put_int
    tbnz x26, #63, 3f
    ldr x9, [x25, #TB_COLS]
    mov x10, #CO_SIZE
    madd x9, x26, x10, x9
    ldp x2, x3, [x9, #CO_NAME]
    mov x0, x24
    mov x1, #2
    bl put_str
3:  cmp x20, #P_INDEX_XINFO
    b.ne 8f
    ldr x9, [x19, #IX_DESC]
    ldr x2, [x9, x23, lsl #3]
    mov x0, x24
    mov x1, #3
    bl put_int
    ldr x9, [x19, #IX_CNAMES]
    add x9, x9, x23, lsl #4
    ldp x2, x3, [x9]
    mov x0, x24
    mov x1, #4
    bl put_str
    ldr x9, [x19, #IX_NKEY]
    cmp x23, x9
    cset x2, lo
    mov x0, x24
    mov x1, #5
    bl put_int
8:  add x23, x23, #1
    b 2b
9:  mov x0, x21
    LEAVE

// ROWSET* fk_list(tb) — the last declared first, as SQLite lists them
fk_list:
    ENTER
    mov x19, x0
    mov x0, #8
    bl _rs_new
    mov x20, x0
    ldr x21, [x19, #TB_FKS]
    cbz x21, 9f
    ldr x22, [x21, #L_N]
    mov x23, #0                     // id
1:  cbz x22, 9f
    sub x22, x22, #1
    ldr x10, [x21, #L_DATA]
    ldr x24, [x10, x22, lsl #3]     // FK*
    ldr x25, [x24, #FK_FROM]
    mov x26, #0                     // seq
2:  ldr x9, [x25, #L_N]
    cmp x26, x9
    b.hs 8f
    mov x0, x20
    bl _rs_push
    mov x27, x0
    mov x1, #0
    mov x2, x23
    bl put_int
    mov x0, x27
    mov x1, #1
    mov x2, x26
    bl put_int
    ldp x2, x3, [x24, #FK_TABLE]
    mov x0, x27
    mov x1, #2
    bl put_str
    ldr x9, [x25, #L_DATA]
    ldr x9, [x9, x26, lsl #3]
    ldp x2, x3, [x9, #TK_PTR]
    mov x0, x27
    mov x1, #3
    bl put_str
    ldr x9, [x24, #FK_TO]
    cbz x9, 3f
    ldr x10, [x9, #L_N]
    cmp x26, x10
    b.hs 3f
    ldr x9, [x9, #L_DATA]
    ldr x9, [x9, x26, lsl #3]
    ldp x2, x3, [x9, #TK_PTR]
    mov x0, x27
    mov x1, #4
    bl put_str
3:  ldr x2, [x24, #FK_ONUPD]
    mov x0, x27
    mov x1, #5
    bl put_cstr
    ldr x2, [x24, #FK_ONDEL]
    mov x0, x27
    mov x1, #6
    bl put_cstr
    ldr x2, [x24, #FK_MATCH]
    mov x0, x27
    mov x1, #7
    bl put_cstr
    add x26, x26, #1
    b 2b
8:  add x23, x23, #1
    b 1b
9:  mov x0, x20
    LEAVE

// --------------------------------------------------------------------------
//  table-valued functions
// --------------------------------------------------------------------------

// TVF* | 0 tvf_find(ptr, len)
tvf_find:
    ENTER
    mov x19, x0
    mov x20, x1
    LA x21, _sql_tvfs
1:  ldr x22, [x21, #TVF_NAME]
    cbz x22, 8f
    mov x0, x19
    mov x1, x20
    mov x2, x22
    bl slice_ieq_cstr
    cbnz x0, 9f
    add x21, x21, #TVF_SIZE
    b 1b
8:  mov x21, #0
9:  mov x0, x21
    LEAVE

// void _sql_tvf_setup(src)
FN _sql_tvf_setup
    ENTER
    mov x19, x0
    ldp x20, x21, [x19, #SR_NAME]
    cmp x21, #7                     // pragma_xxx
    b.ls 10f
    mov x0, x20
    mov x1, #7
    LA x2, l_pragma_
    bl slice_ieq_cstr
    cbz x0, 10f
    add x0, x20, #7
    sub x1, x21, #7
    bl _sql_pragma_find
    cbz x0, 90f
    str x0, [x19, #SR_TVF]
    mov x9, #SK_PRAGMA
    str x9, [x19, #SR_KIND]
    mov x0, x1
    b 20f
10: mov x0, x20
    mov x1, x21
    bl tvf_find
    cbz x0, 90f
    mov x22, x0
    str x22, [x19, #SR_TVF]
    ldr x9, [x19, #SR_ARGS]         // too many arguments
    mov x10, #0
    cbz x9, 11f
    ldr x10, [x9, #L_N]
11: ldr x11, [x22, #TVF_MAX]
    cmp x10, x11
    b.hi 91f
    ldr x0, [x22, #TVF_COLS]
20: bl _sql_cols_from
    str x0, [x19, #SR_COLS]
    str x1, [x19, #SR_NCOL]
    LEAVE
90: LA x0, l_nosuchtab
    ldp x1, x2, [x19, #SR_NAME]
    mov x3, #0
    bl _sql_msg
    bl _sql_throw
91: mov x0, x11
    bl _sql_int_text
    mov x23, x0
    mov x24, x1
    LA x0, l_toomany1
    ldp x1, x2, [x19, #SR_NAME]
    LA x3, l_toomany2
    bl _sql_msg
    mov x1, x23
    mov x2, x24
    mov x3, #0
    bl _sql_msg
    bl _sql_throw

// ROWSET* _sql_tvf_run(src)
FN _sql_tvf_run
    ENTER
    mov x19, x0
    ldr x20, [x19, #SR_ARGS]
    mov x21, #0
    cbz x20, 1f
    ldr x21, [x20, #L_N]
1:  add x0, x21, #1
    mov x9, #SLOT_SIZE
    mul x0, x0, x9
    bl _sql_alloc
    mov x22, x0
    mov x23, #0
2:  cmp x23, x21
    b.hs 3f
    ldr x10, [x20, #L_DATA]
    ldr x0, [x10, x23, lsl #3]
    bl _sql_eval
    mov x9, #SLOT_SIZE
    madd x9, x23, x9, x22
    stp x0, x1, [x9]
    str x2, [x9, #16]
    add x23, x23, #1
    b 2b
3:  ldr x9, [x19, #SR_KIND]
    cmp x9, #SK_PRAGMA
    b.ne 10f
    // pragma_xxx(arg): the argument as text (NULL / none: no rows)
    mov x1, #0
    mov x2, #0
    cbz x21, 5f
    ldp x0, x1, [x22]
    ldr x2, [x22, #16]
    cbz x0, 6f
    bl _sql_to_text
    b 5f
6:  mov x1, #0
    mov x2, #0
5:  ldr x0, [x19, #SR_TVF]
    bl _sql_pragma_run
    LEAVE
10: ldr x23, [x19, #SR_TVF]
    LDQ x24, SQT_CTX
    str xzr, [x24, #CTX_COLL]
    mov x0, x22
    mov x1, x21
    mov x2, x24
    ldr x9, [x23, #TVF_FUNC]
    blr x9
    LDQ x9, SQT_CTX
    ldr x10, [x9, #CTX_ERR]
    cbnz x10, 11f
    cbnz x0, 12f
    ldr x0, [x19, #SR_NCOL]         // no rowset: no rows
    bl _rs_new
12: LEAVE
11: ldr x0, [x9, #CTX_ERRCODE]
    mov x1, x10
    bl _sql_throw_code
