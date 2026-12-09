# ============================================================================
#  SQL PRAGMAs and table-valued functions (x86-64 port of Pragma.arm64.s) — the read-only
#  PRAGMAs (as statements and as pragma_xxx(...) table-valued functions)
#  and the library's table-valued functions (_sql_tvfs).
#  Contract: framework/View/ENGINE.md, "SQL engine"; layouts: sql.inc.
#
#    (id, cols) _sql_pragma_find(ptr, len)    id 0 = unknown; cols "a,b,c"
#    ROWSET*    _sql_pragma_run(id, arg_ptr, arg_len)   arg 0 = none
#    void       _sql_tvf_setup(src)          FROM item → columns (resolve)
#    ROWSET*    _sql_tvf_run(src)            rows for the current arguments
#    (CO*, n)   _sql_cols_from(cstr)         "a,b" → column array
# ============================================================================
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

SECTION_TEXT

# (id, cols) _sql_pragma_find(ptr, len)
#   rbx ptr, r12 len, r13 table walk, r14 name
FN _sql_pragma_find
    ENTER
    mov rbx, rdi
    mov r12, rsi
    LA r13, l_pragmas
1:  mov r14, qword ptr [r13]
    test r14, r14
    jz 8f
    mov rdi, r14
    call _str_len
    cmp rax, r12
    jne 2f
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r14
    mov rcx, rax
    call _coll_nocase
    test rax, rax
    jz 3f
2:  add r13, 24
    jmp 1b
3:  mov rax, qword ptr [r13 + 8]
    mov rdx, qword ptr [r13 + 16]
    LEAVE
8:  xor eax, eax
    xor edx, edx
    LEAVE

# (CO*, n) _sql_cols_from(cstr) — "a,b,c": columns without type (BLOB)
#   rbx cstr, r12 count, r13 columns, r14 column, r15 start, r8 cursor
FN _sql_cols_from
    ENTER
    mov rbx, rdi
    mov r12d, 1                     # count
    mov r9, rbx
1:  movzx r10d, byte ptr [r9]
    inc r9
    test r10d, r10d
    jz 2f
    cmp r10d, ','
    jne 1b
    inc r12
    jmp 1b
2:  lea rdi, [r12 + 1]
    imul rdi, rdi, CO_SIZE
    call _sql_alloc
    mov r13, rax
    xor r14d, r14d                  # column
    mov r15, rbx                    # start
    mov r8, rbx
3:  movzx r10d, byte ptr [r8]
    test r10d, r10d
    jz 4f
    cmp r10d, ','
    je 4f
    inc r8
    jmp 3b
4:  imul r9, r14, CO_SIZE
    add r9, r13
    mov r11, r8
    sub r11, r15
    mov qword ptr [r9 + CO_NAME], r15
    mov qword ptr [r9 + CO_NAME + 8], r11
    mov qword ptr [r9 + CO_AFF], AFF_BLOB
    inc r14
    movzx r10d, byte ptr [r8]
    test r10d, r10d
    jz 9f
    inc r8
    mov r15, r8
    jmp 3b
9:  mov rax, r13
    mov rdx, r12
    LEAVE

# --- row building ----------------------------------------------------------

# void put_int(row, i, v) / put_str(row, i, ptr, len) / put_cstr(row, i, cstr)
put_int:
    imul rsi, rsi, SLOT_SIZE
    add rsi, rdi
    mov qword ptr [rsi], V_INT
    mov qword ptr [rsi + 8], rdx
    mov qword ptr [rsi + 16], 0
    ret
put_str:
    imul rsi, rsi, SLOT_SIZE
    add rsi, rdi
    mov qword ptr [rsi], V_STR
    mov qword ptr [rsi + 8], rdx
    mov qword ptr [rsi + 16], rcx
    ret
#   rbx row, r12 i, r13 cstr
put_cstr:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, rdx
    call _str_len
    mov rcx, rax
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call put_str
    LEAVE

# ROWSET* one_int(v)
#   rbx v, r12 rowset
one_int:
    ENTER
    mov rbx, rdi
    mov edi, 1
    call _rs_new
    mov r12, rax
    mov rdi, rax
    call _rs_push
    mov rdi, rax
    xor esi, esi
    mov rdx, rbx
    call put_int
    mov rax, r12
    LEAVE

# pager* the_pager()
the_pager:
    LDQ rax, SQT_DB
    mov rax, qword ptr [rax + DB_PAGER]
    ret

# ROWSET* _sql_pragma_run(id, arg_ptr, arg_len)
#   rbx id (x19), r12 arg ptr (x20), r13 arg len (x21), r14 pager (x22),
#   r15 table / rowset (x23); [rsp] view sel (x24), [rsp+8] view column
#   names (x25), [rsp+16] scratch src (x26)
FN _sql_pragma_run
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    call the_pager
    mov r14, rax
    cmp rbx, P_USER_VERSION
    jne 1f
    movsxd rdi, dword ptr [r14 + PG_USERVER]
    jmp 80f
1:  cmp rbx, P_SCHEMA_VERSION
    jne 2f
    mov rdi, qword ptr [r14 + PG_COOKIE]
    jmp 80f
2:  cmp rbx, P_PAGE_SIZE
    jne 3f
    mov rdi, qword ptr [r14 + PG_PSIZE]
    jmp 80f
3:  cmp rbx, P_PAGE_COUNT
    jne 4f
    mov rdi, qword ptr [r14 + PG_NPAGES]
    jmp 80f
4:  cmp rbx, P_FREELIST_COUNT
    jne 5f
    mov rdi, qword ptr [r14 + PG_FREECOUNT]
    jmp 80f
5:  cmp rbx, P_FOREIGN_KEYS
    jne 6f
    LDQ r9, SQT_DB
    mov rdi, qword ptr [r9 + DB_FKON]
    jmp 80f
6:  cmp rbx, P_APPLICATION_ID
    jne 7f
    movsxd rdi, dword ptr [r14 + PG_APPID]
    jmp 80f
7:  cmp rbx, P_ENCODING
    jne 10f
    mov edi, 1
    call _rs_new
    mov r15, rax
    mov rdi, rax
    call _rs_push
    mov rdi, rax
    xor esi, esi
    LA rdx, l_utf8
    call put_cstr
    mov rax, r15
    LEAVE
10: # the rest name a table / an index
    test r12, r12
    jz 90f
    cmp rbx, P_INDEX_INFO
    je 40f
    cmp rbx, P_INDEX_XINFO
    je 40f
    mov rdi, r12
    mov rsi, r13
    call _sql_find_table
    test rax, rax
    jz 90f
    mov r15, rax
    test qword ptr [r15 + TB_FLAGS], TBF_VIEW
    jnz 11f
    cmp rbx, P_INDEX_LIST
    je 30f
    cmp rbx, P_FK_LIST
    je 50f
    mov rdi, r15
    mov rsi, rbx
    call table_info
    LEAVE
11: # a view: its columns (no types beyond what the select gives)
    cmp rbx, P_TABLE_XINFO
    ja 90f
    mov rdi, r15
    call _sql_view_sel
    mov qword ptr [rsp], rax
    mov qword ptr [rsp + 8], rdx
    mov rdi, rax
    call _sql_resolve
    mov edi, SR_SIZE
    call _sql_alloc
    mov qword ptr [rsp + 16], rax
    mov rdi, rax
    mov rsi, qword ptr [rsp]
    mov rdx, qword ptr [rsp + 8]
    call _sql_src_cols
    mov r9, qword ptr [rsp + 16]
    mov rax, qword ptr [r9 + SR_NCOL]
    mov qword ptr [r15 + TB_NCOL], rax
    mov rax, qword ptr [r9 + SR_COLS]
    mov qword ptr [r15 + TB_COLS], rax
    mov rdi, r15
    mov rsi, rbx
    call table_info
    LEAVE
30: mov rdi, r15
    call index_list
    LEAVE
40: mov rdi, r12
    mov rsi, r13
    call find_index
    test rax, rax
    jz 90f
    mov rdi, rax
    mov rsi, rbx
    call index_info
    LEAVE
50: mov rdi, r15
    call fk_list
    LEAVE
80: call one_int
    LEAVE
90: mov edi, 1
    call _rs_new
    LEAVE

# bool slice_ieq_cstr(ptr, len, cstr)
#   rbx ptr, r12 len, r13 cstr
slice_ieq_cstr:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, rdx
    call _str_len
    cmp rax, r12
    jne 8f
    mov rcx, rax
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call _coll_nocase
    xor ecx, ecx
    test rax, rax
    sete cl
    mov rax, rcx
    LEAVE
8:  xor eax, eax
    LEAVE

# (ptr, len) std_type(ptr, len) — INT INTEGER REAL TEXT BLOB ANY in capitals
#   rbx ptr, r12 len, r13 candidate, r14 left
std_type:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    LA r13, l_stdtypes
    mov r14d, 6
1:  mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call slice_ieq_cstr
    test rax, rax
    jnz 5f
    mov rdi, r13
    call _str_len
    lea r13, [r13 + rax + 1]
    dec r14
    jnz 1b
    mov rax, rbx
    mov rdx, r12
    LEAVE
5:  mov rax, r13
    mov rdx, r12
    LEAVE

# ROWSET* table_info(tb, id)
#   rbx tb (x19), r12 id (x20), r13 rowset (x21), r14 column (x22),
#   r15 hidden so far (x23); [rsp] CO* (x24), [rsp+8] flags (x25),
#   [rsp+16] hidden value (x26), [rsp+24] row (x27)
table_info:
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov edi, 7
    call _rs_new
    mov r13, rax
    xor r14d, r14d                  # column
    xor r15d, r15d                  # hidden so far
1:  cmp r14, qword ptr [rbx + TB_NCOL]
    jae 9f
    imul rax, r14, CO_SIZE
    add rax, qword ptr [rbx + TB_COLS]
    mov qword ptr [rsp], rax        # CO*
    mov rcx, qword ptr [rax + CO_FLAGS]
    mov qword ptr [rsp + 8], rcx
    mov qword ptr [rsp + 16], 0     # hidden: 2 virtual, 3 stored
    test rcx, COF_GEN
    jz 2f
    mov qword ptr [rsp + 16], 2
    test rcx, COF_STORED
    jz 11f
    mov qword ptr [rsp + 16], 3
11: cmp r12, P_TABLE_XINFO
    je 2f
    inc r15
    jmp 8f
2:  mov rdi, r13
    call _rs_push
    mov qword ptr [rsp + 24], rax
    mov rdi, rax
    xor esi, esi
    mov rdx, r14
    sub rdx, r15
    call put_int
    mov r9, qword ptr [rsp]
    mov rdx, qword ptr [r9 + CO_NAME]
    mov rcx, qword ptr [r9 + CO_NAME + 8]
    mov rdi, qword ptr [rsp + 24]
    mov esi, 1
    call put_str
    mov r9, qword ptr [rsp]
    mov rdi, qword ptr [r9 + CO_TYPE]
    mov rsi, qword ptr [r9 + CO_TYPE + 8]
    test rdi, rdi
    jnz 3f
    LA rdi, l_empty
    xor esi, esi
3:  call std_type
    mov rcx, rdx
    mov rdx, rax
    mov rdi, qword ptr [rsp + 24]
    mov esi, 2
    call put_str
    mov rdx, qword ptr [rsp + 8]
    and rdx, COF_NOTNULL
    mov rdi, qword ptr [rsp + 24]
    mov esi, 3
    call put_int
    mov r9, qword ptr [rsp]
    mov rdx, qword ptr [r9 + CO_DSPAN]
    mov rcx, qword ptr [r9 + CO_DSPAN + 8]
    test rdx, rdx
    jz 4f
    mov rdi, qword ptr [rsp + 24]
    mov esi, 4
    call put_str
4:  mov r9, qword ptr [rsp]
    mov rdx, qword ptr [r9 + CO_PK]
    mov rdi, qword ptr [rsp + 24]
    mov esi, 5
    call put_int
    cmp r12, P_TABLE_XINFO
    jne 8f
    mov rdi, qword ptr [rsp + 24]
    mov esi, 6
    mov rdx, qword ptr [rsp + 16]
    call put_int
8:  inc r14
    jmp 1b
9:  mov rax, r13
    LEAVE

SECTION_CSTRING
l_empty: .asciz ""
SECTION_TEXT

# ROWSET* index_list(tb) — most recently created first (SQLite's list)
#   rbx tb, r12 rowset, r13 seq, r14 index LIST, r15 left
index_list:
    ENTER
    mov rbx, rdi
    mov edi, 5
    call _rs_new
    mov r12, rax
    xor r13d, r13d                  # seq
                                    # WITHOUT ROWID: its primary key is listed
                                    # after the explicit indexes
    mov r14, qword ptr [rbx + TB_IDX]
    test r14, r14
    jz 5f
    mov r15, qword ptr [r14 + L_N]
1:  test r15, r15
    jz 5f
    dec r15
    mov r10, qword ptr [r14 + L_DATA]
    mov rdi, qword ptr [r10 + r15 * 8]
    mov rsi, r13
    mov rdx, r12
    call index_row
    inc r13
    jmp 1b
5:  mov rdi, qword ptr [rbx + TB_PK]
    test rdi, rdi
    jz 9f
    mov rsi, r13
    mov rdx, r12
    call index_row
9:  mov rax, r12
    LEAVE

# void index_row(ix, seq, rs)
#   rbx ix, r12 seq, r13 row, r14 generated name
index_row:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov rdi, rdx
    call _rs_push
    mov r13, rax
    mov rdi, rax
    xor esi, esi
    mov rdx, r12
    call put_int
    mov rdx, qword ptr [rbx + IX_NAME]
    mov rcx, qword ptr [rbx + IX_NAME + 8]
    test rdx, rdx
    jnz 1f
    mov r9, qword ptr [rbx + IX_TAB] # a WITHOUT ROWID key: sqlite_autoindex_t_1
    mov rsi, qword ptr [r9 + TB_NAME]
    mov rdx, qword ptr [r9 + TB_NAME + 8]
    LA rdi, l_autoidx
    LA rcx, l_one
    call _sql_msg
    mov r14, rax
    mov rdi, rax
    call _str_len
    mov rcx, rax
    mov rdx, r14
1:  mov rdi, r13
    mov esi, 1
    call put_str
    mov rdx, qword ptr [rbx + IX_UNIQUE]
    mov rdi, r13
    mov esi, 2
    call put_int
    mov rdx, qword ptr [rbx + IX_ORIGIN]
    mov rdi, r13
    mov esi, 3
    call put_cstr
    xor edx, edx
    cmp qword ptr [rbx + IX_WHERE], 0
    setne dl
    mov rdi, r13
    mov esi, 4
    call put_int
    LEAVE

SECTION_CSTRING
l_autoidx: .asciz "sqlite_autoindex_"
l_one:     .asciz "_1"
SECTION_TEXT

# IX* | 0 find_index(ptr, len) — an index by name, through its table
#   rbx ptr, r12 len, r13 schema entry, r14 index LIST, r15 i, [rsp] IX* (x24)
find_index:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    LDQ r9, SQT_DB
    mov rdi, qword ptr [r9 + DB_PAGER]
    call _schema_get
    test rdx, rdx
    jnz 8f
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r12
    call _schema_find
    test rax, rax
    jz 8f
    mov r13, rax
    cmp qword ptr [r13 + SE_KIND], SEK_INDEX
    jne 8f
    mov rdi, qword ptr [r13 + SE_TBL]
    mov rsi, qword ptr [r13 + SE_TBL + 8]
    call _sql_find_table
    test rax, rax
    jz 8f
    mov r14, qword ptr [rax + TB_IDX]
    test r14, r14
    jz 8f
    xor r15d, r15d
1:  cmp r15, qword ptr [r14 + L_N]
    jae 8f
    mov r10, qword ptr [r14 + L_DATA]
    mov rax, qword ptr [r10 + r15 * 8]
    mov qword ptr [rsp], rax
    mov rdi, qword ptr [rax + IX_NAME]
    mov rsi, qword ptr [rax + IX_NAME + 8]
    mov rdx, rbx
    mov rcx, r12
    cmp rsi, rcx
    jne 2f
    call _coll_nocase
    test rax, rax
    jz 9f
2:  inc r15
    jmp 1b
8:  xor eax, eax
    LEAVE
9:  mov rax, qword ptr [rsp]
    LEAVE

# ROWSET* index_info(ix, id)
#   rbx ix (x19), r12 id (x20), r13 rowset (x21), r14 count (x22),
#   r15 i (x23); [rsp] row (x24), [rsp+8] table (x25), [rsp+16] column (x26)
index_info:
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov edi, 6
    call _rs_new
    mov r13, rax
    mov r14, qword ptr [rbx + IX_NKEY]
    cmp r12, P_INDEX_XINFO
    jne 1f
    mov r14, qword ptr [rbx + IX_NFIELD]
1:  mov rax, qword ptr [rbx + IX_TAB]
    mov qword ptr [rsp + 8], rax
    xor r15d, r15d
2:  cmp r15, r14
    jae 9f
    mov rdi, r13
    call _rs_push
    mov qword ptr [rsp], rax
    mov rdi, rax
    xor esi, esi
    mov rdx, r15
    call put_int
    mov r9, qword ptr [rbx + IX_COLS]
    mov rdx, qword ptr [r9 + r15 * 8] # column
    mov qword ptr [rsp + 16], rdx
    mov rdi, qword ptr [rsp]
    mov esi, 1
    call put_int
    mov rax, qword ptr [rsp + 16]
    test rax, rax
    js 3f
    imul rax, rax, CO_SIZE
    mov r9, qword ptr [rsp + 8]
    add rax, qword ptr [r9 + TB_COLS]
    mov rdx, qword ptr [rax + CO_NAME]
    mov rcx, qword ptr [rax + CO_NAME + 8]
    mov rdi, qword ptr [rsp]
    mov esi, 2
    call put_str
3:  cmp r12, P_INDEX_XINFO
    jne 8f
    mov r9, qword ptr [rbx + IX_DESC]
    mov rdx, qword ptr [r9 + r15 * 8]
    mov rdi, qword ptr [rsp]
    mov esi, 3
    call put_int
    mov r9, qword ptr [rbx + IX_CNAMES]
    mov rax, r15
    shl rax, 4
    add r9, rax
    mov rdx, qword ptr [r9]
    mov rcx, qword ptr [r9 + 8]
    mov rdi, qword ptr [rsp]
    mov esi, 4
    call put_str
    xor edx, edx
    cmp r15, qword ptr [rbx + IX_NKEY]
    setb dl
    mov rdi, qword ptr [rsp]
    mov esi, 5
    call put_int
8:  inc r15
    jmp 2b
9:  mov rax, r13
    LEAVE

# ROWSET* fk_list(tb) — the last declared first, as SQLite lists them
#   rbx tb (x19), r12 rowset (x20), r13 FK LIST (x21), r14 left (x22),
#   r15 id (x23); [rsp] FK* (x24), [rsp+8] FROM LIST (x25), [rsp+16] seq
#   (x26), [rsp+24] row (x27)
fk_list:
    ENTER 32
    mov rbx, rdi
    mov edi, 8
    call _rs_new
    mov r12, rax
    mov r13, qword ptr [rbx + TB_FKS]
    test r13, r13
    jz 9f
    mov r14, qword ptr [r13 + L_N]
    xor r15d, r15d                  # id
1:  test r14, r14
    jz 9f
    dec r14
    mov r10, qword ptr [r13 + L_DATA]
    mov rax, qword ptr [r10 + r14 * 8] # FK*
    mov qword ptr [rsp], rax
    mov rax, qword ptr [rax + FK_FROM]
    mov qword ptr [rsp + 8], rax
    mov qword ptr [rsp + 16], 0     # seq
2:  mov r9, qword ptr [rsp + 8]
    mov rax, qword ptr [rsp + 16]
    cmp rax, qword ptr [r9 + L_N]
    jae 8f
    mov rdi, r12
    call _rs_push
    mov qword ptr [rsp + 24], rax
    mov rdi, rax
    xor esi, esi
    mov rdx, r15
    call put_int
    mov rdi, qword ptr [rsp + 24]
    mov esi, 1
    mov rdx, qword ptr [rsp + 16]
    call put_int
    mov r9, qword ptr [rsp]
    mov rdx, qword ptr [r9 + FK_TABLE]
    mov rcx, qword ptr [r9 + FK_TABLE + 8]
    mov rdi, qword ptr [rsp + 24]
    mov esi, 2
    call put_str
    mov r9, qword ptr [rsp + 8]
    mov r9, qword ptr [r9 + L_DATA]
    mov rax, qword ptr [rsp + 16]
    mov r9, qword ptr [r9 + rax * 8]
    mov rdx, qword ptr [r9 + TK_PTR]
    mov rcx, qword ptr [r9 + TK_PTR + 8]
    mov rdi, qword ptr [rsp + 24]
    mov esi, 3
    call put_str
    mov r9, qword ptr [rsp]
    mov r9, qword ptr [r9 + FK_TO]
    test r9, r9
    jz 3f
    mov rax, qword ptr [rsp + 16]
    cmp rax, qword ptr [r9 + L_N]
    jae 3f
    mov r9, qword ptr [r9 + L_DATA]
    mov r9, qword ptr [r9 + rax * 8]
    mov rdx, qword ptr [r9 + TK_PTR]
    mov rcx, qword ptr [r9 + TK_PTR + 8]
    mov rdi, qword ptr [rsp + 24]
    mov esi, 4
    call put_str
3:  mov r9, qword ptr [rsp]
    mov rdx, qword ptr [r9 + FK_ONUPD]
    mov rdi, qword ptr [rsp + 24]
    mov esi, 5
    call put_cstr
    mov r9, qword ptr [rsp]
    mov rdx, qword ptr [r9 + FK_ONDEL]
    mov rdi, qword ptr [rsp + 24]
    mov esi, 6
    call put_cstr
    mov r9, qword ptr [rsp]
    mov rdx, qword ptr [r9 + FK_MATCH]
    mov rdi, qword ptr [rsp + 24]
    mov esi, 7
    call put_cstr
    inc qword ptr [rsp + 16]
    jmp 2b
8:  inc r15
    jmp 1b
9:  mov rax, r12
    LEAVE

# --------------------------------------------------------------------------
#  table-valued functions
# --------------------------------------------------------------------------

# TVF* | 0 tvf_find(ptr, len)
#   rbx ptr, r12 len, r13 entry
tvf_find:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    LA r13, _sql_tvfs
1:  mov rdx, qword ptr [r13 + TVF_NAME]
    test rdx, rdx
    jz 8f
    mov rdi, rbx
    mov rsi, r12
    call slice_ieq_cstr
    test rax, rax
    jnz 9f
    add r13, TVF_SIZE
    jmp 1b
8:  xor r13d, r13d
9:  mov rax, r13
    LEAVE

# void _sql_tvf_setup(src)
#   rbx src (x19), r12 name ptr (x20), r13 name len (x21), r14 TVF* (x22),
#   r15 max text ptr (x23), [rsp] max text len (x24), [rsp+8] max (x11)
FN _sql_tvf_setup
    ENTER 16
    mov rbx, rdi
    mov r12, qword ptr [rbx + SR_NAME]
    mov r13, qword ptr [rbx + SR_NAME + 8]
    cmp r13, 7                      # pragma_xxx
    jbe 10f
    mov rdi, r12
    mov esi, 7
    LA rdx, l_pragma_
    call slice_ieq_cstr
    test rax, rax
    jz 10f
    lea rdi, [r12 + 7]
    lea rsi, [r13 - 7]
    call _sql_pragma_find
    test rax, rax
    jz 90f
    mov qword ptr [rbx + SR_TVF], rax
    mov qword ptr [rbx + SR_KIND], SK_PRAGMA
    mov rdi, rdx
    jmp 20f
10: mov rdi, r12
    mov rsi, r13
    call tvf_find
    test rax, rax
    jz 90f
    mov r14, rax
    mov qword ptr [rbx + SR_TVF], r14
    mov r9, qword ptr [rbx + SR_ARGS] # too many arguments
    xor r10d, r10d
    test r9, r9
    jz 11f
    mov r10, qword ptr [r9 + L_N]
11: mov r11, qword ptr [r14 + TVF_MAX]
    mov qword ptr [rsp + 8], r11
    cmp r10, r11
    ja 91f
    mov rdi, qword ptr [r14 + TVF_COLS]
20: call _sql_cols_from
    mov qword ptr [rbx + SR_COLS], rax
    mov qword ptr [rbx + SR_NCOL], rdx
    LEAVE
90: LA rdi, l_nosuchtab
    mov rsi, qword ptr [rbx + SR_NAME]
    mov rdx, qword ptr [rbx + SR_NAME + 8]
    xor ecx, ecx
    call _sql_msg
    mov rdi, rax
    call _sql_throw
91: mov rdi, qword ptr [rsp + 8]
    call _sql_int_text
    mov r15, rax
    mov qword ptr [rsp], rdx
    LA rdi, l_toomany1
    mov rsi, qword ptr [rbx + SR_NAME]
    mov rdx, qword ptr [rbx + SR_NAME + 8]
    LA rcx, l_toomany2
    call _sql_msg
    mov rdi, rax
    mov rsi, r15
    mov rdx, qword ptr [rsp]
    xor ecx, ecx
    call _sql_msg
    mov rdi, rax
    call _sql_throw

# ROWSET* _sql_tvf_run(src)
#   rbx src (x19), r12 argument LIST (x20), r13 argc (x21), r14 argv slots
#   (x22), r15 i / TVF* (x23); [rsp] ctx (x24)
FN _sql_tvf_run
    ENTER 16
    mov rbx, rdi
    mov r12, qword ptr [rbx + SR_ARGS]
    xor r13d, r13d
    test r12, r12
    jz 1f
    mov r13, qword ptr [r12 + L_N]
1:  lea rdi, [r13 + 1]
    imul rdi, rdi, SLOT_SIZE
    call _sql_alloc
    mov r14, rax
    xor r15d, r15d
2:  cmp r15, r13
    jae 3f
    mov r10, qword ptr [r12 + L_DATA]
    mov rdi, qword ptr [r10 + r15 * 8]
    call _sql_eval
    imul r9, r15, SLOT_SIZE
    add r9, r14
    mov qword ptr [r9], rax
    mov qword ptr [r9 + 8], rdx
    mov qword ptr [r9 + 16], rcx
    inc r15
    jmp 2b
3:  cmp qword ptr [rbx + SR_KIND], SK_PRAGMA
    jne 10f
    # pragma_xxx(arg): the argument as text (NULL / none: no rows)
    xor esi, esi
    xor edx, edx
    test r13, r13
    jz 5f
    mov rdi, qword ptr [r14]
    mov rsi, qword ptr [r14 + 8]
    mov rdx, qword ptr [r14 + 16]
    test rdi, rdi
    jz 6f
    call _sql_to_text
    mov rsi, rdx
    mov rdx, rcx
    jmp 5f
6:  xor esi, esi
    xor edx, edx
5:  mov rdi, qword ptr [rbx + SR_TVF]
    call _sql_pragma_run
    LEAVE
10: mov r15, qword ptr [rbx + SR_TVF]
    LDQ rax, SQT_CTX
    mov qword ptr [rsp], rax
    mov qword ptr [rax + CTX_COLL], 0
    mov rdi, r14
    mov rsi, r13
    mov rdx, rax
    call qword ptr [r15 + TVF_FUNC]
    LDQ r9, SQT_CTX
    mov r10, qword ptr [r9 + CTX_ERR]
    test r10, r10
    jnz 11f
    test rax, rax
    jnz 12f
    mov rdi, qword ptr [rbx + SR_NCOL] # no rowset: no rows
    call _rs_new
12: LEAVE
11: mov rdi, qword ptr [r9 + CTX_ERRCODE]
    mov rsi, r10
    call _sql_throw_code
