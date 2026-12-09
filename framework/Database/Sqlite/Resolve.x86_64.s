# ============================================================================
#  SQL name resolution (x86-64 port of Resolve.arm64.s) — the schema as the
#  engine sees it (tables, columns, affinities, collations, rowid aliases,
#  indexes, views), and the binding of every name in a parsed SELECT: FROM
#  items (tables, views, CTEs, subqueries, table-valued functions), USING /
#  NATURAL, `*` expansion, columns (qualified, unqualified, correlated,
#  result aliases), functions and aggregates, windows, ORDER BY / GROUP BY
#  terms. Contract: framework/View/ENGINE.md, "SQL engine"; layouts: sql.inc.
#
#    void      _sql_resolve_reset(db)       per statement: table cache, scopes
#    TB* | 0   _sql_find_table(ptr, len)    table / view / sqlite_schema
#    void      _sql_resolve(sel)            throws SQLite's messages
#    (SF*, st) _sql_func_find(ptr, len, argc)   st 0 ok, 1 wrong args, 2 unknown
#    aff       _sql_expr_aff(node)          (leaf: rax, rcx, rdx, rsi)
#    (fn, explicit) _sql_expr_coll(node)
#    (SEL*, cols) _sql_view_sel(tb)         a fresh parse of a view
#    void      _sql_src_cols(src, sel, names LIST | 0)
#
#  Register mapping (every function, unless its header says otherwise):
#  arm x19 = rbx, x20 = r12, x21 = r13, x22 = r14, x23 = r15; arm x24..x28
#  live in ENTER locals [rsp + X24] .. [rsp + X28] where a function needs
#  them. arm x9..x15 temporaries = rax, rcx, rdx, rsi, rdi, r8..r11 (never
#  assumed to survive a call). Results: x0, x1, x2 = rax, rdx, rcx.
#  No callee is assumed to preserve any caller-saved register (the arm code
#  relies on _str_len keeping x1 / x9 in two places: made explicit here).
#  resolve_expr / resolve_list recurse over expression trees: they use no
#  locals (64-byte frames).
# ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"
.include "sqlthread.inc"

.equ X24, 0
.equ X25, 8
.equ X26, 16
.equ X27, 24
.equ X28, 32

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
l_nocoll:     .asciz "no such collation sequence: "
l_empty:      .asciz ""
l_dot:        .asciz "."

# window-only built-ins: name, kind, min args, max args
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

# resolve flags
.equ RF_AGG, 1                      # aggregates allowed
.equ RF_WIN, 2                      # window functions allowed
.equ RF_ALIAS, 4                    # result-column aliases may be used
.equ RF_GROUPBY, 8                  # in GROUP BY (message)
.equ RF_SEEN_AGG, 16
.equ RF_OBNA, 32                    # "misuse of aggregate: f()": ORDER BY of a (so far)
                                    # non-aggregate core, WHERE of an aggregate one

SECTION_TEXT

# bool nm_eq(p1, l1, p2, l2) — names equal, ASCII case-insensitive
nm_eq:
    cmp rsi, rcx
    jne 8f
    sub rsp, 8
    call _coll_nocase
    add rsp, 8
    xor ecx, ecx
    test rax, rax
    sete cl
    mov eax, ecx
    ret
8:  xor eax, eax
    ret

# bool nm_eq_cstr(ptr, len, cstr)
nm_eq_cstr:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, rdx
    call _str_len
    mov rcx, rax
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call nm_eq
    pop r13
    pop r12
    pop rbx
    ret

# noreturn throw_name(prefix_cstr, ptr, len, suffix | 0) — reached by call
# or jump from any depth: realigns rsp first
throw_name:
    and rsp, -16
    call _sql_msg
    mov rdi, rax
    call _sql_throw

# void _sql_resolve_reset(db)
FN _sql_resolve_reset
    STQ rdi, SQT_DB, r11
    xor eax, eax
    STQ rax, SQT_RV_TABLES, r11
    STQ rax, SQT_RV_SCOPE, r11
    STQ rax, SQT_RV_INAGG, r11
    STQ rax, SQT_RV_MASTER, r11
    ret

# --------------------------------------------------------------------------
#  schema → TB / IX
# --------------------------------------------------------------------------

# int tb_col(tb, ptr, len) — column index by name, -1
tb_col:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    xor r14d, r14d
1:  cmp r14, qword ptr [rbx + TB_NCOL]
    jae 8f
    imul rax, r14, CO_SIZE
    add rax, qword ptr [rbx + TB_COLS]
    mov rdi, qword ptr [rax + CO_NAME]
    mov rsi, qword ptr [rax + CO_NLEN]
    mov rdx, r12
    mov rcx, r13
    call nm_eq
    test rax, rax
    jnz 9f
    inc r14
    jmp 1b
8:  mov r14, -1
9:  mov rax, r14
    LEAVE

# schema db_schema() — the statement database's schema; throws on errors
db_schema:
    sub rsp, 8
    LDQ rax, SQT_DB
    mov rdi, qword ptr [rax + DB_PAGER]
    call _schema_get
    test rdx, rdx
    jz 1f
    mov rdi, rdx
    call _sq_errstr
    mov rsi, rax
    mov edi, SQ_CORRUPT
    call _sql_throw_code
1:  add rsp, 8
    ret

# TB* | 0 _sql_find_table(ptr, len)
#   rbx ptr (x19), r12 len (x20), r13 cache list (x21), r14 index (x22) then
#   SE* (x25), r15 TB* (x23), [rsp + X24] schema (x24)
FN _sql_find_table
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    LDQ r13, SQT_RV_TABLES          # cached?
    test r13, r13
    jz 2f
    xor r14d, r14d
1:  cmp r14, qword ptr [r13 + L_N]
    jae 2f
    mov rax, qword ptr [r13 + L_DATA]
    mov r15, qword ptr [rax + r14 * 8]
    mov rdi, qword ptr [r15 + TB_NAME]
    mov rsi, qword ptr [r15 + TB_NLEN]
    mov rdx, rbx
    mov rcx, r12
    call nm_eq
    test rax, rax
    jnz 90f
    inc r14
    jmp 1b
2:  mov rdi, rbx                    # sqlite_schema and its aliases
    mov rsi, r12
    LA rdx, l_master1
    call nm_eq_cstr
    test rax, rax
    jnz 50f
    mov rdi, rbx
    mov rsi, r12
    LA rdx, l_master2
    call nm_eq_cstr
    test rax, rax
    jnz 50f
    call db_schema
    mov qword ptr [rsp + X24], rax
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r12
    call _schema_find
    test rax, rax
    jz 91f
    mov r14, rax                    # SE*
    mov rax, qword ptr [r14 + SE_KIND]
    cmp rax, SEK_TABLE
    je 10f
    cmp rax, SEK_VIEW
    jne 91f
    # a view
    mov edi, TB_SIZE
    call _sql_alloc
    mov r15, rax
    mov rax, qword ptr [r14 + SE_NAME]
    mov qword ptr [r15 + TB_NAME], rax
    mov rax, qword ptr [r14 + SE_NAMELEN]
    mov qword ptr [r15 + TB_NLEN], rax
    mov qword ptr [r15 + TB_SE], r14
    mov qword ptr [r15 + TB_FLAGS], TBF_VIEW
    mov qword ptr [r15 + TB_IPK], -1
    jmp 80f
10: mov rdi, qword ptr [r14 + SE_SQL]
    test rdi, rdi
    jz 91f
    mov rsi, qword ptr [r14 + SE_SQLLEN]
    call _sql_lex
    mov rdi, rax
    call _sql_parse_table
    mov r15, rax
    mov rax, qword ptr [r14 + SE_NAME]
    mov qword ptr [r15 + TB_NAME], rax
    mov rax, qword ptr [r14 + SE_NAMELEN]
    mov qword ptr [r15 + TB_NLEN], rax
    mov rax, qword ptr [r14 + SE_ROOT]
    mov qword ptr [r15 + TB_ROOT], rax
    mov qword ptr [r15 + TB_SE], r14
    mov rdi, r15
    call finish_table
    mov rdi, r15
    mov rsi, qword ptr [rsp + X24]
    call load_indexes
    jmp 80f
50: LDQ r15, SQT_RV_MASTER
    test r15, r15
    jnz 90f
    LA rdi, l_master_sql
    call _str_len
    mov rsi, rax
    LA rdi, l_master_sql
    call _sql_lex
    mov rdi, rax
    call _sql_parse_table
    mov r15, rax
    mov qword ptr [r15 + TB_ROOT], 1
    mov rdi, r15
    call finish_table
    STQ r15, SQT_RV_MASTER, rax
    jmp 90f
80: LDQ rdi, SQT_RV_TABLES
    mov rsi, r15
    call _list_push
    STQ rax, SQT_RV_TABLES, rcx
90: mov rax, r15
    LEAVE
91: xor eax, eax
    LEAVE

# void finish_table(tb) — PK positions, rowid alias, record positions
#   rbx tb, r12 pk list (x20) then the RECPOS array (x25), r13 column (x21),
#   r14 npk (x22), r15 the pk column (x23) then next field (x26), r8 pk
#   position (x27; the loops using it make no calls)
# (_sql_finish_table: D4b's CREATE TABLE)
    .globl _sql_finish_table
_sql_finish_table:
finish_table:
    ENTER
    mov rbx, rdi
    mov r12, qword ptr [rbx + TB_PKLIST]   # PRIMARY KEY (a, b) table constraint
    test r12, r12
    jz 3f
    xor r13d, r13d
1:  cmp r13, qword ptr [r12 + L_N]
    jae 3f
    mov rax, qword ptr [r12 + L_DATA]
    mov rax, qword ptr [rax + r13 * 8]
    mov rdi, rbx
    mov rsi, qword ptr [rax + TK_PTR]
    mov rdx, qword ptr [rax + TK_LEN]
    call tb_col
    test rax, rax
    js 2f
    imul rax, rax, CO_SIZE
    add rax, qword ptr [rbx + TB_COLS]
    lea rcx, [r13 + 1]
    mov qword ptr [rax + CO_PK], rcx
2:  inc r13
    jmp 1b
3:  xor r13d, r13d                  # count pk columns, find the alias
    xor r14d, r14d                  # npk
    mov r15, -1                     # the pk column (when one)
4:  cmp r13, qword ptr [rbx + TB_NCOL]
    jae 5f
    imul rax, r13, CO_SIZE
    add rax, qword ptr [rbx + TB_COLS]
    cmp qword ptr [rax + CO_PK], 0
    je 41f
    inc r14
    mov r15, r13
41: inc r13
    jmp 4b
5:  mov qword ptr [rbx + TB_NPK], r14
    test qword ptr [rbx + TB_FLAGS], TBF_WITHOUT_ROWID
    jnz 6f
    cmp r14, 1
    jne 6f
    imul rax, r15, CO_SIZE
    add rax, qword ptr [rbx + TB_COLS]
    test qword ptr [rax + CO_FLAGS], COF_PKDESC
    jnz 6f
    mov rdi, qword ptr [rax + CO_TYPE]
    mov rsi, qword ptr [rax + CO_TLEN]
    LSTR rdx, "INTEGER"
    call nm_eq_cstr
    test rax, rax
    jz 6f
    mov qword ptr [rbx + TB_IPK], r15
6:  # record field of each column: rowid tables skip virtual columns;
    # WITHOUT ROWID: primary-key columns first (in key order), then the rest
    mov rdi, qword ptr [rbx + TB_NCOL]
    lea rdi, [rdi * 8 + 8]
    call _sql_alloc
    mov qword ptr [rbx + TB_RECPOS], rax
    mov r12, rax
    xor r15d, r15d                  # next field
    test qword ptr [rbx + TB_FLAGS], TBF_WITHOUT_ROWID
    jz 8f
    mov r8d, 1                      # pk position 1..npk
70: cmp r8, r14
    ja 8f
    xor r13d, r13d
71: cmp r13, qword ptr [rbx + TB_NCOL]
    jae 73f
    imul rax, r13, CO_SIZE
    add rax, qword ptr [rbx + TB_COLS]
    cmp qword ptr [rax + CO_PK], r8
    jne 72f
    mov qword ptr [r12 + r13 * 8], r15
    inc r15
72: inc r13
    jmp 71b
73: inc r8
    jmp 70b
8:  xor r13d, r13d
81: cmp r13, qword ptr [rbx + TB_NCOL]
    jae 9f
    imul rax, r13, CO_SIZE
    add rax, qword ptr [rbx + TB_COLS]
    mov rcx, qword ptr [rax + CO_FLAGS]
    test qword ptr [rbx + TB_FLAGS], TBF_WITHOUT_ROWID
    jz 82f
    cmp qword ptr [rax + CO_PK], 0
    jne 84f                         # already placed
82: and ecx, (COF_GEN | COF_STORED)
    cmp ecx, COF_GEN                # virtual: not in the record
    jne 83f
    mov qword ptr [r12 + r13 * 8], -1
    jmp 84f
83: mov qword ptr [r12 + r13 * 8], r15
    inc r15
84: inc r13
    jmp 81b
9:  LEAVE

# void load_indexes(tb, schema)
#   rbx tb, r12 schema, r13 SE*, r14 entries left
load_indexes:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, qword ptr [r12 + SCH_ENTRIES]
    mov r14, qword ptr [r12 + SCH_COUNT]
1:  test r14, r14
    jz 8f
    cmp qword ptr [r13 + SE_KIND], SEK_INDEX
    jne 2f
    mov rdi, qword ptr [r13 + SE_TBL]
    mov rsi, qword ptr [r13 + SE_TBLLEN]
    mov rdx, qword ptr [rbx + TB_NAME]
    mov rcx, qword ptr [rbx + TB_NLEN]
    call nm_eq
    test rax, rax
    jz 2f
    mov rdi, rbx
    mov rsi, r13
    call load_index
    test rax, rax
    jz 2f
    mov rsi, rax
    mov rdi, qword ptr [rbx + TB_IDX]
    call _list_push
    mov qword ptr [rbx + TB_IDX], rax
2:  add r13, SE_SIZE
    dec r14
    jmp 1b
8:  test qword ptr [rbx + TB_FLAGS], TBF_WITHOUT_ROWID   # the table's own key
    jz 9f
    mov rdi, rbx
    call pk_index
    mov qword ptr [rbx + TB_PK], rax
9:  LEAVE

# IX* new_index(nkey, nfield)
new_index:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov edi, IX_SIZE
    call _sql_alloc
    mov r13, rax
    mov qword ptr [r13 + IX_NKEY], rbx
    mov qword ptr [r13 + IX_NFIELD], r12
    lea rdi, [r12 * 8]
    call _sql_alloc
    mov qword ptr [r13 + IX_COLS], rax
    lea rdi, [r12 * 8]
    call _sql_alloc
    mov qword ptr [r13 + IX_COLLS], rax
    lea rdi, [r12 * 8]
    call _sql_alloc
    mov qword ptr [r13 + IX_DESC], rax
    mov rdi, r12
    shl rdi, 4
    call _sql_alloc
    mov qword ptr [r13 + IX_CNAMES], rax
    lea rdi, [r12 * 8]
    call _sql_alloc
    mov qword ptr [r13 + IX_EXPRS], rax
    mov rax, r13
    LEAVE

# void ix_set(ix, i, col, coll_name_ptr, coll_name_len, desc) — field i
# (coll name 0 = the column's collation, or BINARY)
#   rbx ix, r12 i, r13 col, r14 / r15 collation name (x22 / x23)
ix_set:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    mov rax, qword ptr [rbx + IX_COLS]
    mov qword ptr [rax + r12 * 8], r13
    mov rax, qword ptr [rbx + IX_DESC]
    mov qword ptr [rax + r12 * 8], r9
    test r14, r14
    jnz 2f
    LSTR r14, "BINARY"
    mov r15d, 6
    test r13, r13
    js 2f                           # rowid / expression
    mov rax, qword ptr [rbx + IX_TAB]
    imul rcx, r13, CO_SIZE
    add rcx, qword ptr [rax + TB_COLS]
    mov rdx, qword ptr [rcx + CO_CNAME]
    test rdx, rdx
    jz 2f
    mov r14, rdx
    mov r15, qword ptr [rcx + CO_CNLEN]
2:  mov rax, qword ptr [rbx + IX_CNAMES]
    mov rcx, r12
    shl rcx, 4
    mov qword ptr [rax + rcx], r14
    mov qword ptr [rax + rcx + 8], r15
    mov rdi, r14
    mov rsi, r15
    call _sql_coll_find
    LA rcx, _coll_binary
    cmp rax, rcx
    jne 3f
    xor eax, eax                    # BINARY = 0 in KEYINFO
3:  mov rcx, qword ptr [rbx + IX_COLLS]
    mov qword ptr [rcx + r12 * 8], rax
    LEAVE

# void ix_tail(ix, tb, from) — the fields after the key: rowid, or the
# primary-key columns not already in the key (WITHOUT ROWID); then KEYINFO
#   rbx ix, r12 tb, r13 next field, r14 pk position, r15 its column
ix_tail:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    test qword ptr [r12 + TB_FLAGS], TBF_WITHOUT_ROWID
    jnz 2f
    mov rdi, rbx
    mov rsi, r13
    mov rdx, -1
    xor ecx, ecx
    xor r8d, r8d
    xor r9d, r9d
    call ix_set
    inc r13
    jmp 8f
2:  mov r14d, 1                     # pk position
3:  cmp r14, qword ptr [r12 + TB_NPK]
    ja 8f
    xor r15d, r15d                  # the column with CO_PK == r14
4:  imul rax, r15, CO_SIZE
    add rax, qword ptr [r12 + TB_COLS]
    cmp qword ptr [rax + CO_PK], r14
    je 5f
    inc r15
    jmp 4b
5:  mov rax, qword ptr [rbx + IX_NKEY]   # already a key column?
    xor ecx, ecx
6:  cmp rcx, rax
    jae 7f
    mov rdx, qword ptr [rbx + IX_COLS]
    cmp qword ptr [rdx + rcx * 8], r15
    je 71f
    inc rcx
    jmp 6b
7:  mov rdi, rbx
    mov rsi, r13
    mov rdx, r15
    xor ecx, ecx
    xor r8d, r8d
    xor r9d, r9d
    call ix_set
    inc r13
71: inc r14
    jmp 3b
8:  mov qword ptr [rbx + IX_NFIELD], r13
    mov rdi, rbx                    # KEYINFO: every field
    mov rsi, r12
    mov rdx, r13
    call ix_keyinfo_only
    LEAVE

# IX* pk_index(tb) — WITHOUT ROWID: the table b-tree's key (pk columns)
#   rbx tb, r12 ix, r13 pk position, r14 its column
pk_index:
    ENTER
    mov rbx, rdi
    mov rdi, qword ptr [rbx + TB_NPK]
    mov rsi, qword ptr [rbx + TB_NCOL]
    call new_index
    mov r12, rax
    mov qword ptr [r12 + IX_TAB], rbx
    mov rax, qword ptr [rbx + TB_ROOT]
    mov qword ptr [r12 + IX_ROOT], rax
    mov qword ptr [r12 + IX_UNIQUE], 1
    LSTR rax, "pk"
    mov qword ptr [r12 + IX_ORIGIN], rax
    mov rax, qword ptr [rbx + TB_PKOE]
    mov qword ptr [r12 + IX_OE], rax
    mov r13d, 1
1:  cmp r13, qword ptr [rbx + TB_NPK]
    ja 5f
    xor r14d, r14d
2:  imul rax, r14, CO_SIZE
    add rax, qword ptr [rbx + TB_COLS]
    cmp qword ptr [rax + CO_PK], r13
    je 3f
    inc r14
    jmp 2b
3:  xor r9d, r9d
    test qword ptr [rax + CO_FLAGS], COF_PKDESC
    setnz r9b
    mov rdi, r12
    lea rsi, [r13 - 1]
    mov rdx, r14
    xor ecx, ecx
    xor r8d, r8d
    call ix_set
    inc r13
    jmp 1b
5:  mov rdx, qword ptr [rbx + TB_NPK]   # KEYINFO over the key only
    mov qword ptr [r12 + IX_NFIELD], rdx
    mov rdi, r12
    mov rsi, rbx
    call ix_keyinfo_only
    mov rax, r12
    LEAVE

# void ix_keyinfo_only(ix, tb, n)
ix_keyinfo_only:
    ENTER
    mov rbx, rdi
    mov r13, rdx
    imul rdi, r13, KIC_SIZE
    add rdi, KI_COLS
    call _sql_alloc
    mov qword ptr [rbx + IX_KI], rax
    mov qword ptr [rax + KI_N], r13
    xor ecx, ecx
1:  cmp rcx, r13
    jae 2f
    mov rdx, qword ptr [rbx + IX_COLLS]
    mov rdx, qword ptr [rdx + rcx * 8]
    mov rsi, qword ptr [rbx + IX_DESC]
    mov rsi, qword ptr [rsi + rcx * 8]
    mov rdi, rcx
    shl rdi, 4
    add rdi, rax
    mov qword ptr [rdi + KI_COLS + KIC_COLL], rdx
    mov qword ptr [rdi + KI_COLS + KIC_FLAGS], rsi
    inc rcx
    jmp 1b
2:  LEAVE

# IX* | 0 load_index(tb, se)
#   rbx tb (x19), r12 se (x20); CREATE INDEX: r13 parsed IX (x21) then the
#   term index (x25), r14 term LIST (x22), r15 DESC LIST (x23), [X24] new IX,
#   [X26] term, [X27]/[X28] COLLATE name. autoindex: r13 name ptr then the
#   column LIST (x21), r14 name len then field (x22 / x25), r15 N (x23),
#   [X24] new IX, [X25] TB_UNIQ, [X26] entry index, [X28] entry
load_index:
    ENTER 40
    mov rbx, rdi
    mov r12, rsi
    mov rdi, qword ptr [r12 + SE_SQL]
    test rdi, rdi
    jz 50f
    mov rsi, qword ptr [r12 + SE_SQLLEN]
    call _sql_lex
    mov rdi, rax
    call _sql_parse_index
    mov r13, rax                    # parsed: IX_COLS = LIST of exprs
    mov r14, qword ptr [r13 + IX_COLS]
    mov r15, qword ptr [r13 + IX_DESC]
    mov rdi, qword ptr [r14 + L_N]
    mov rsi, qword ptr [rbx + TB_NCOL]
    add rsi, rdi
    inc rsi
    call new_index
    mov qword ptr [rsp + X24], rax
    mov rcx, qword ptr [r12 + SE_NAME]
    mov qword ptr [rax + IX_NAME], rcx
    mov rcx, qword ptr [r12 + SE_NAMELEN]
    mov qword ptr [rax + IX_NLEN], rcx
    mov rcx, qword ptr [r12 + SE_ROOT]
    mov qword ptr [rax + IX_ROOT], rcx
    mov qword ptr [rax + IX_TAB], rbx
    mov rcx, qword ptr [r13 + IX_UNIQUE]
    mov qword ptr [rax + IX_UNIQUE], rcx
    mov rcx, qword ptr [r13 + IX_WHERE]
    mov qword ptr [rax + IX_WHERE], rcx
    mov rcx, qword ptr [r14 + L_N]
    mov qword ptr [rax + IX_NKEY], rcx
    LA rcx, l_c
    mov qword ptr [rax + IX_ORIGIN], rcx
    xor r13d, r13d
1:  cmp r13, qword ptr [r14 + L_N]
    jae 5f
    mov rax, qword ptr [r14 + L_DATA]
    mov rax, qword ptr [rax + r13 * 8]     # term expr
    mov qword ptr [rsp + X26], rax
    mov qword ptr [rsp + X27], 0           # coll name
    mov qword ptr [rsp + X28], 0
    cmp qword ptr [rax + E_OP], OP_COLLATE
    jne 2f
    mov rcx, qword ptr [rax + E_NAME]
    mov qword ptr [rsp + X27], rcx
    mov rcx, qword ptr [rax + E_NLEN]
    mov qword ptr [rsp + X28], rcx
    mov rax, qword ptr [rax + E_L]
    mov qword ptr [rsp + X26], rax
2:  mov rdx, -2                     # expression
    cmp qword ptr [rax + E_OP], OP_ID
    jne 3f
    cmp qword ptr [rax + E_TBL], 0
    jne 3f
    mov rdi, rbx
    mov rsi, qword ptr [rax + E_NAME]
    mov rdx, qword ptr [rax + E_NLEN]
    call tb_col
    mov rdx, rax
    cmp rdx, -1
    jne 3f
    mov rdx, -2
3:  mov rax, qword ptr [rsp + X24]
    mov rcx, qword ptr [rax + IX_EXPRS]
    mov rsi, qword ptr [rsp + X26]
    mov qword ptr [rcx + r13 * 8], rsi
    mov rcx, qword ptr [r15 + L_DATA]
    mov r9, qword ptr [rcx + r13 * 8]
    mov rdi, rax
    mov rsi, r13
    mov rcx, qword ptr [rsp + X27]
    mov r8, qword ptr [rsp + X28]
    call ix_set
    inc r13
    jmp 1b
5:  mov rdi, qword ptr [rsp + X24]
    mov rsi, rbx
    mov rdx, r13
    call ix_tail
    mov rax, qword ptr [rsp + X24]
    LEAVE
50: # sqlite_autoindex_<table>_<N>: the N-th UNIQUE / PRIMARY KEY constraint
    mov r13, qword ptr [r12 + SE_NAME]
    mov r14, qword ptr [r12 + SE_NAMELEN]
    xor r15d, r15d                  # N from the trailing digits
    mov ecx, 1                      # digit weight (no calls in this loop)
    mov rax, r14
51: test rax, rax
    jz 52f
    dec rax
    movzx edx, byte ptr [r13 + rax]
    sub edx, 48
    cmp edx, 9
    ja 52f
    imul rdx, rcx
    add r15, rdx
    imul rcx, rcx, 10
    jmp 51b
52: mov rax, qword ptr [rbx + TB_UNIQ]
    test rax, rax
    jz 99f
    mov qword ptr [rsp + X25], rax
    mov qword ptr [rsp + X26], 0    # entry index
53: mov rax, qword ptr [rsp + X25]
    mov rcx, qword ptr [rsp + X26]
    cmp rcx, qword ptr [rax + L_N]
    jae 99f
    mov rax, qword ptr [rax + L_DATA]
    mov rax, qword ptr [rax + rcx * 8]     # [origin, LIST]
    mov qword ptr [rsp + X28], rax
    mov rdi, rbx
    mov rsi, rcx
    inc qword ptr [rsp + X26]
    call _sql_uq_index              # D4b: numbering as SQLite's
    cmp rax, r15
    jne 53b
    mov rax, qword ptr [rsp + X28]
    mov r13, qword ptr [rax + 8]    # the column LIST
    mov rdi, qword ptr [r13 + L_N]
    mov rsi, qword ptr [rbx + TB_NCOL]
    add rsi, rdi
    inc rsi
    call new_index
    mov qword ptr [rsp + X24], rax
    mov rcx, qword ptr [r12 + SE_NAME]
    mov qword ptr [rax + IX_NAME], rcx
    mov rcx, qword ptr [r12 + SE_NAMELEN]
    mov qword ptr [rax + IX_NLEN], rcx
    mov rcx, qword ptr [r12 + SE_ROOT]
    mov qword ptr [rax + IX_ROOT], rcx
    mov qword ptr [rax + IX_TAB], rbx
    mov qword ptr [rax + IX_UNIQUE], 1
    mov rcx, qword ptr [rsp + X28]
    mov rdx, qword ptr [rcx]
    mov qword ptr [rax + IX_ORIGIN], rdx
    mov rdx, qword ptr [rcx + 16]   # D4b: the constraint's ON CONFLICT
    mov qword ptr [rax + IX_OE], rdx
    mov rcx, qword ptr [r13 + L_N]
    mov qword ptr [rax + IX_NKEY], rcx
    xor r14d, r14d
55: cmp r14, qword ptr [r13 + L_N]
    jae 58f
    mov rax, qword ptr [r13 + L_DATA]
    mov rax, qword ptr [rax + r14 * 8]     # TK* or CO*
    cmp qword ptr [rax], 16
    jae 56f
    mov rdi, rbx                    # a token naming the column
    mov rsi, qword ptr [rax + TK_PTR]
    mov rdx, qword ptr [rax + TK_LEN]
    call tb_col
    jmp 57f
56: mov rdi, rbx                    # a CO* (the parse-time copy): by name
    mov rsi, qword ptr [rax + CO_NAME]
    mov rdx, qword ptr [rax + CO_NLEN]
    call tb_col
57: mov rdx, rax
    mov rdi, qword ptr [rsp + X24]
    mov rsi, r14
    xor ecx, ecx
    xor r8d, r8d
    xor r9d, r9d
    call ix_set
    inc r14
    jmp 55b
58: mov rdi, qword ptr [rsp + X24]
    mov rsi, rbx
    mov rdx, r14
    call ix_tail
    mov rax, qword ptr [rsp + X24]
    LEAVE
99: xor eax, eax
    LEAVE

# (SEL*, cols LIST | 0) _sql_view_sel(tb) — a fresh parse of the view
FN _sql_view_sel
    sub rsp, 8
    mov rax, qword ptr [rdi + TB_SE]
    mov rdi, qword ptr [rax + SE_SQL]
    mov rsi, qword ptr [rax + SE_SQLLEN]
    call _sql_lex
    mov rdi, rax
    call _sql_parse_view
    add rsp, 8
    ret

# --------------------------------------------------------------------------
#  functions
# --------------------------------------------------------------------------

# (SF*, status) _sql_func_find(ptr, len, argc) — status 0 ok, 1 wrong
# number of arguments, 2 no such function
#   rbx ptr, r12 len, r13 argc, r14 entry (x24), r15 any-arity match (x23),
#   [rsp] name seen (x22), [rsp + 8] entry name (x25)
FN _sql_func_find
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov qword ptr [rsp], 0
    xor r15d, r15d
    LA r14, _sql_functions
1:  mov rdi, qword ptr [r14 + SF_NAME]
    test rdi, rdi
    jz 5f
    mov qword ptr [rsp + 8], rdi
    call _str_len
    mov rcx, rax
    mov rdi, rbx
    mov rsi, r12
    mov rdx, qword ptr [rsp + 8]
    call nm_eq
    test rax, rax
    jz 4f
    mov qword ptr [rsp], 1
    mov rax, qword ptr [r14 + SF_NARGS]
    cmp rax, r13
    je 8f
    cmp rax, -1
    jne 4f
    test r15, r15
    jnz 4f
    mov r15, r14
4:  add r14, SF_SIZE
    jmp 1b
5:  mov rax, r15
    xor edx, edx
    test r15, r15
    jnz 9f
    mov edx, 2
    cmp qword ptr [rsp], 0
    je 9f
    mov edx, 1
    jmp 9f
8:  mov rax, r14
    xor edx, edx
9:  LEAVE

# (kind, min, max) win_builtin(ptr, len) — kind 0 when not one
win_builtin:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    LA r13, l_winfns
1:  mov rdx, qword ptr [r13]
    test rdx, rdx
    jz 8f
    mov rdi, rbx
    mov rsi, r12
    call nm_eq_cstr
    test rax, rax
    jnz 2f
    add r13, 32
    jmp 1b
2:  mov rax, qword ptr [r13 + 8]
    mov rdx, qword ptr [r13 + 16]
    mov rcx, qword ptr [r13 + 24]
    LEAVE
8:  xor eax, eax
    LEAVE

# --------------------------------------------------------------------------
#  affinity and collation of expressions
# --------------------------------------------------------------------------

# aff _sql_expr_aff(node) — column / CAST / COLLATE / scalar subquery
# (leaf: rax, rcx, rdx, rsi)
FN _sql_expr_aff
    mov rax, rdi
1:  mov rcx, qword ptr [rax + E_OP]
    cmp rcx, OP_COLLATE
    jne 2f
    mov rax, qword ptr [rax + E_L]
    jmp 1b
2:  cmp rcx, OP_CAST
    jne 3f
    mov rax, qword ptr [rax + E_AUX]
    ret
3:  cmp rcx, OP_COL
    jne 5f
    mov rdx, qword ptr [rax + E_V]          # SRC*
    mov rsi, qword ptr [rax + E_V + 8]      # column
    test rsi, rsi
    js 4f
    imul rsi, rsi, CO_SIZE
    add rsi, qword ptr [rdx + SR_COLS]
    mov rax, qword ptr [rsi + CO_AFF]
    ret
4:  mov eax, AFF_INTEGER            # rowid
    ret
5:  cmp rcx, OP_SUBQ
    jne 6f
    mov rdx, qword ptr [rax + E_AUX]        # the first result column of the
7:  mov rsi, qword ptr [rdx + SL_PRIOR]     # leftmost core
    test rsi, rsi
    jz 71f
    mov rdx, rsi
    jmp 7b
71: mov rdx, qword ptr [rdx + SL_COLS]
    test rdx, rdx
    jz 6f
    cmp qword ptr [rdx + L_N], 0
    je 6f
    mov rdx, qword ptr [rdx + L_DATA]
    mov rdx, qword ptr [rdx]
    mov rax, qword ptr [rdx + RC_EXPR]
    test rax, rax
    jz 6f
    jmp 1b
6:  mov eax, AFF_NONE
    ret

# (fn, explicit) _sql_expr_coll(node) — COLLATE (explicit) > column's
# collation; for other operators the leftmost operand with an explicit one
#   rbx node
FN _sql_expr_coll
    push rbx
    mov rbx, rdi
    test rbx, rbx
    jz 8f
    mov rax, qword ptr [rbx + E_OP]
    cmp rax, OP_COLLATE
    jne 2f
    mov rdi, qword ptr [rbx + E_NAME]
    mov rsi, qword ptr [rbx + E_NLEN]
    call _sql_coll_find
    test rax, rax
    jnz 1f
    LA rdi, l_nocoll
    mov rsi, qword ptr [rbx + E_NAME]
    mov rdx, qword ptr [rbx + E_NLEN]
    xor ecx, ecx
    jmp throw_name
1:  mov edx, 1
    jmp 9f
2:  cmp rax, OP_COL
    jne 4f
    mov rcx, qword ptr [rbx + E_V]
    mov rsi, qword ptr [rbx + E_V + 8]
    xor eax, eax
    xor edx, edx
    test rsi, rsi
    js 9f
    imul rsi, rsi, CO_SIZE
    add rsi, qword ptr [rcx + SR_COLS]
    mov rax, qword ptr [rsi + CO_COLL]
    jmp 9f
4:  cmp rax, OP_CAST                # unary: the operand's
    je 41f
    cmp rax, OP_NEG
    je 41f
    cmp rax, OP_BITNOT
    je 41f
    cmp rax, OP_SUBQ
    je 8f
    cmp rax, OP_FUNC
    je 8f
    cmp rax, OP_AGG
    je 8f
    cmp rax, OP_WIN
    je 8f
    mov rdi, qword ptr [rbx + E_L]  # binary: an explicit COLLATE in either
    test rdi, rdi
    jz 8f
    call _sql_expr_coll
    test rdx, rdx
    jnz 9f
    mov rdi, qword ptr [rbx + E_R]
    test rdi, rdi
    jz 8f
    call _sql_expr_coll
    test rdx, rdx
    jnz 9f
    jmp 8f
41: mov rdi, qword ptr [rbx + E_L]
    call _sql_expr_coll
    jmp 9f
8:  xor eax, eax
    xor edx, edx
9:  pop rbx
    ret

# --------------------------------------------------------------------------
#  SELECT resolution
# --------------------------------------------------------------------------

# void _sql_resolve_in(sel, outer) — resolve with an enclosing scope (D4b:
# trigger programs see NEW / OLD through it)
FN _sql_resolve_in
    jmp resolve_sel

# void _sql_resolve_expr(expr, sel) — resolve one expression in sel's scope
FN _sql_resolve_expr
    xor edx, edx
    jmp resolve_expr

# expr* _sql_bind_expr(expr, src, sel) — D4b: a copy of a table-level
# expression (CHECK, index term, partial-index WHERE, generated column,
# DEFAULT) whose column names read src's row, resolved in sel
#   rbx sel, r12 the copy
FN _sql_bind_expr
    ENTER
    mov rbx, rdx
    call gen_clone
    mov r12, rax
    test r12, r12
    jz 9f
    mov rdi, rax
    mov rsi, rbx
    xor edx, edx
    call resolve_expr
9:  mov rax, r12
    LEAVE

# int _sql_uq_index(tb, k) — the N of sqlite_autoindex_<t>_N that TB_UNIQ
# entry k gets (D4b), 0 when it has no index b-tree of its own: the rowid
# alias's PRIMARY KEY (no index, not numbered), a WITHOUT ROWID table's
# PRIMARY KEY (numbered, the table itself), a constraint on the same
# columns as an earlier one (SQLite drops the duplicate, not numbered)
#   rbx tb, r12 k, r13 TB_UNIQ, r14 j, r15 n, [X24] entry j, [X25] 1 = the
#   WITHOUT ROWID pk, [X26] earlier entry index
FN _sql_uq_index
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, qword ptr [rbx + TB_UNIQ]
    xor r14d, r14d                  # j
    xor r15d, r15d                  # n
1:  cmp r14, r12
    ja 90f
    mov rax, qword ptr [r13 + L_DATA]
    mov rax, qword ptr [rax + r14 * 8]
    mov qword ptr [rsp + X24], rax
    mov qword ptr [rsp + X25], 0
    mov rdi, qword ptr [rax]
    LSTR rsi, "pk"
    call _str_cmp_eq
    test rax, rax
    jz 3f
    test qword ptr [rbx + TB_FLAGS], TBF_WITHOUT_ROWID
    jz 2f
    mov qword ptr [rsp + X25], 1
    jmp 3f
2:  cmp qword ptr [rbx + TB_IPK], 0
    jge 8f                          # the rowid alias: nothing
3:  mov qword ptr [rsp + X26], 0    # a duplicate of an earlier one?
4:  mov rcx, qword ptr [rsp + X26]
    cmp rcx, r14
    jae 6f
    mov rax, qword ptr [r13 + L_DATA]
    mov rax, qword ptr [rax + rcx * 8]
    inc qword ptr [rsp + X26]
    mov rdi, qword ptr [rax]
    LSTR rsi, "pk"
    call _str_cmp_eq
    test rax, rax
    jz 5f
    cmp qword ptr [rbx + TB_IPK], 0 # (the alias's pk has no index)
    jge 4b
5:  mov rcx, qword ptr [rsp + X26]
    dec rcx
    mov rax, qword ptr [r13 + L_DATA]
    mov rsi, qword ptr [rax + rcx * 8]
    mov rdi, rbx
    mov rdx, qword ptr [rsp + X24]
    call uq_same
    test rax, rax
    jnz 8f
    jmp 4b
6:  inc r15
    cmp r14, r12
    jne 8f
    mov rax, r15
    cmp qword ptr [rsp + X25], 0
    je 91f
90: xor eax, eax
91: LEAVE
8:  cmp r14, r12
    je 90b
    inc r14
    jmp 1b

# bool uq_same(tb, e1, e2) — two TB_UNIQ entries on the same columns
#   rbx tb, r12 / r13 the column LISTs, r14 i, r15 e1's column
uq_same:
    ENTER
    mov rbx, rdi
    mov r12, qword ptr [rsi + 8]
    mov r13, qword ptr [rdx + 8]
    mov rax, qword ptr [r12 + L_N]
    cmp rax, qword ptr [r13 + L_N]
    jne 8f
    xor r14d, r14d
1:  cmp r14, qword ptr [r12 + L_N]
    jae 7f
    mov rax, qword ptr [r12 + L_DATA]
    mov rdi, qword ptr [rax + r14 * 8]
    mov rsi, rbx
    call uq_col
    mov r15, rax
    mov rax, qword ptr [r13 + L_DATA]
    mov rdi, qword ptr [rax + r14 * 8]
    mov rsi, rbx
    call uq_col
    cmp rax, r15
    jne 8f
    inc r14
    jmp 1b
7:  mov eax, 1
    LEAVE
8:  xor eax, eax
    LEAVE

# int uq_col(item, tb) — a TB_UNIQ column item (TK* or CO*) → column index
uq_col:
    mov rax, rdi
    mov rdi, rsi
    cmp qword ptr [rax], 16
    jae 1f
    mov rsi, qword ptr [rax + TK_PTR]
    mov rdx, qword ptr [rax + TK_LEN]
    jmp tb_col
1:  mov rsi, qword ptr [rax + CO_NAME]  # a CO* (parse-time copy): by name
    mov rdx, qword ptr [rax + CO_NLEN]
    jmp tb_col

# int _sql_tb_col(tb, ptr, len) — column index by name, -1
FN _sql_tb_col
    jmp tb_col

# void _sql_resolve(sel)
FN _sql_resolve
    sub rsp, 8
    xor esi, esi
    call resolve_sel
    add rsp, 8
    ret

# SEL* leftmost(sel) — leaf (rax, rcx)
leftmost:
    mov rax, rdi
1:  mov rcx, qword ptr [rax + SL_PRIOR]
    test rcx, rcx
    jz 2f
    mov rax, rcx
    jmp 1b
2:  ret

# void resolve_sel(sel, outer)
#   rbx sel, r12 outer, r13 saved CTE scope, r14 WITH list
resolve_sel:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov rax, qword ptr [rbx + SL_FLAGS]
    test rax, SLF_RESOLVED
    jnz 99f
    or rax, SLF_RESOLVED
    mov qword ptr [rbx + SL_FLAGS], rax
    LDQ r13, SQT_RV_SCOPE           # WITH: a new CTE scope
    mov r14, qword ptr [rbx + SL_WITH]
    test r14, r14
    jz 1f
    mov edi, 16
    call _sql_alloc
    mov qword ptr [rax], r14
    mov qword ptr [rax + 8], r13
    STQ rax, SQT_RV_SCOPE, rdi
1:  cmp qword ptr [rbx + SL_PRIOR], 0
    jne 10f
    mov rdi, rbx                    # a simple core
    mov rsi, r12
    mov edx, 1
    call resolve_core
    jmp 90f
10: # compound: every core (leftmost first), same column count
    mov rax, rbx
11: test rax, rax
    jz 12f
    mov qword ptr [rax + SL_OUTER], r12
    mov rax, qword ptr [rax + SL_PRIOR]
    jmp 11b
12: mov rdi, rbx
    call resolve_chain_cores
    mov rdi, qword ptr [rbx + SL_LIMIT]
    mov rsi, rbx
    xor edx, edx
    call resolve_expr
    mov rdi, qword ptr [rbx + SL_OFFSET]
    mov rsi, rbx
    xor edx, edx
    call resolve_expr
    cmp qword ptr [rbx + SL_ORDER], 0
    je 20f
    mov rdi, rbx
    call resolve_compound_order
20: mov rdi, rbx                    # names: the leftmost core's
    call leftmost
    mov rax, qword ptr [rax + SL_NAMES]
    mov qword ptr [rbx + SL_NAMES], rax
    mov rdi, rbx
    call compound_colls
    mov rdi, rbx
    call chain_correl
90: STQ r13, SQT_RV_SCOPE, r11
99: LEAVE

# void gen_exprs(src, core) — SR_GENX, a copy of each VIRTUAL generated
# column's expression bound to this source's columns (the arm version takes
# the core in the caller's x19; here it is the second argument)
#   rbx core (x19), r12 src (x20), r13 tb (x21), r14 column (x22), r15 the
#   array (x23), [X24] CO*, [X25] the copy
gen_exprs:
    ENTER 16
    mov rbx, rsi
    mov r12, rdi
    mov r13, qword ptr [r12 + SR_TAB]
    xor r14d, r14d
    xor r15d, r15d                  # the array (made on the first one)
1:  cmp r14, qword ptr [r13 + TB_NCOL]
    jae 9f
    imul rax, r14, CO_SIZE
    add rax, qword ptr [r13 + TB_COLS]
    mov qword ptr [rsp + X24], rax
    mov rcx, qword ptr [rax + CO_FLAGS]
    and ecx, (COF_GEN | COF_STORED)
    cmp ecx, COF_GEN
    jne 3f
    test r15, r15
    jnz 2f
    mov rdi, qword ptr [r13 + TB_NCOL]
    shl rdi, 3
    call _sql_alloc
    mov r15, rax
    mov qword ptr [r12 + SR_GENX], r15
2:  mov rax, qword ptr [rsp + X24]
    mov rdi, qword ptr [rax + CO_DFLT]
    mov rsi, r12
    call gen_clone
    mov qword ptr [rsp + X25], rax
    mov rdi, rax
    mov rsi, rbx
    xor edx, edx
    call resolve_expr
    mov rax, qword ptr [rsp + X25]
    mov qword ptr [r15 + r14 * 8], rax
3:  inc r14
    jmp 1b
9:  LEAVE

# expr* gen_clone(expr, src) — a deep copy; names become src's columns
#   rbx expr, r12 src, r13 tb then the copy (x21), r14 column / LIST (x22),
#   r15 list index (x23), [X24] new LIST
gen_clone:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov rax, rbx
    test rbx, rbx
    jz 9f
    cmp qword ptr [rbx + E_OP], OP_ID
    jne 2f
    mov r13, qword ptr [r12 + SR_TAB]      # a column of the table
    xor r14d, r14d
1:  cmp r14, qword ptr [r13 + TB_NCOL]
    jae 2f
    imul rax, r14, CO_SIZE
    add rax, qword ptr [r13 + TB_COLS]
    mov rdi, qword ptr [rax + CO_NAME]
    mov rsi, qword ptr [rax + CO_NLEN]
    mov rdx, qword ptr [rbx + E_NAME]
    mov rcx, qword ptr [rbx + E_NLEN]
    call nm_eq
    inc r14
    test rax, rax
    jz 1b
    lea rsi, [r14 - 1]
    mov rdi, r12
    call col_node
    lea rcx, [r14 - 1]              # the rowid alias reads the rowid
    cmp qword ptr [r13 + TB_IPK], rcx
    jne 9f
    mov qword ptr [rax + E_FLAGS], EF_ROWID
    jmp 9f
2:  mov edi, E_SIZE
    call _sql_alloc
    mov r13, rax
    mov rdi, rax
    mov rsi, rbx
    mov edx, E_SIZE
    call _mem_copy
    mov rdi, qword ptr [rbx + E_L]
    mov rsi, r12
    call gen_clone
    mov qword ptr [r13 + E_L], rax
    mov rdi, qword ptr [rbx + E_R]
    mov rsi, r12
    call gen_clone
    mov qword ptr [r13 + E_R], rax
    mov rdi, qword ptr [rbx + E_X]
    mov rsi, r12
    call gen_clone
    mov qword ptr [r13 + E_X], rax
    mov r14, qword ptr [rbx + E_LIST]
    test r14, r14
    jz 4f
    xor r15d, r15d
    mov qword ptr [rsp + X24], 0
3:  cmp r15, qword ptr [r14 + L_N]
    jae 31f
    mov rax, qword ptr [r14 + L_DATA]
    mov rdi, qword ptr [rax + r15 * 8]
    mov rsi, r12
    call gen_clone
    mov rsi, rax
    mov rdi, qword ptr [rsp + X24]
    call _list_push
    mov qword ptr [rsp + X24], rax
    inc r15
    jmp 3b
31: mov rax, qword ptr [rsp + X24]
    test rax, rax
    jnz 32f
    call _list_new
32: mov qword ptr [r13 + E_LIST], rax
4:  mov rax, r13
9:  LEAVE

# void index_hint(src) — SR_HINT: the INDEXED BY name → its IX*
#   rbx src, r12 TB_IDX, r13 index, r14 IX*
index_hint:
    ENTER
    mov rbx, rdi
    mov rax, qword ptr [rbx + SR_TAB]
    mov r12, qword ptr [rax + TB_IDX]
    test r12, r12
    jz 90f
    xor r13d, r13d
1:  cmp r13, qword ptr [r12 + L_N]
    jae 90f
    mov rax, qword ptr [r12 + L_DATA]
    mov r14, qword ptr [rax + r13 * 8]
    inc r13
    mov rdi, qword ptr [r14 + IX_NAME]
    mov rsi, qword ptr [r14 + IX_NLEN]
    mov rdx, qword ptr [rbx + SR_HINT]
    mov rcx, qword ptr [rbx + SR_HINTL]
    call nm_eq
    test rax, rax
    jz 1b
    mov qword ptr [rbx + SR_HINT], r14
    LEAVE
90: LA rdi, l_nosuchidx
    mov rsi, qword ptr [rbx + SR_HINT]
    mov rdx, qword ptr [rbx + SR_HINTL]
    xor ecx, ecx
    jmp throw_name

# void compound_colls(top) — per column: the collation of the leftmost core
# whose expression has one (a column, COLLATE), else BINARY
compound_colls:
    ENTER
    mov rbx, rdi
    mov r12, qword ptr [rbx + SL_NCOL]
    lea rdi, [r12 * 8 + 8]
    call _sql_alloc
    mov r13, rax
    xor r14d, r14d                  # column
1:  cmp r14, r12
    jae 9f
    mov rdi, rbx
    mov rsi, r14
    call core_coll
    mov qword ptr [r13 + r14 * 8], rax
    inc r14
    jmp 1b
9:  mov qword ptr [rbx + SL_RCOLL], r13
    LEAVE

# (fn, found) core_coll(sel, col) — the chain from sel leftwards
#   rbx sel, r12 col, r13 expr
core_coll:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov rdi, qword ptr [rbx + SL_PRIOR]
    test rdi, rdi
    jz 1f
    mov rsi, r12
    call core_coll
    test rdx, rdx
    jnz 9f
1:  mov rcx, qword ptr [rbx + SL_COLS]
    xor eax, eax
    xor edx, edx
    cmp r12, qword ptr [rcx + L_N]
    jae 9f
    mov rcx, qword ptr [rcx + L_DATA]
    mov rcx, qword ptr [rcx + r12 * 8]
    mov r13, qword ptr [rcx + RC_EXPR]
    mov rdi, r13
    call _sql_expr_coll
    test rdx, rdx
    jnz 9f
2:  mov rcx, qword ptr [r13 + E_OP]        # a column (through CAST) has one
    cmp rcx, OP_CAST
    jne 3f
    mov r13, qword ptr [r13 + E_L]
    jmp 2b
3:  xor edx, edx
    cmp rcx, OP_COL
    sete dl
9:  LEAVE

# void chain_correl(top) — leaf; a compound is correlated when any core is
chain_correl:
    mov rax, rdi
    xor ecx, ecx
1:  test rax, rax
    jz 2f
    mov rdx, qword ptr [rax + SL_FLAGS]
    and edx, SLF_CORREL
    or rcx, rdx
    mov rax, qword ptr [rax + SL_PRIOR]
    jmp 1b
2:  or qword ptr [rdi + SL_FLAGS], rcx
    ret

# void resolve_chain_cores(sel) — recursively, prior first
#   rbx sel, r12 operator name
resolve_chain_cores:
    ENTER
    mov rbx, rdi
    mov rdi, qword ptr [rbx + SL_PRIOR]
    test rdi, rdi
    jz 1f
    call resolve_chain_cores
1:  mov rdi, rbx
    mov rsi, qword ptr [rbx + SL_OUTER]
    xor edx, edx                    # ORDER BY / LIMIT belong to the compound
    call resolve_core
    mov rax, qword ptr [rbx + SL_PRIOR]
    test rax, rax
    jz 9f
    mov rcx, qword ptr [rax + SL_NCOL]
    cmp rcx, qword ptr [rbx + SL_NCOL]
    je 9f
    mov rax, qword ptr [rbx + SL_OP]
    LA r12, l_union
    cmp rax, CO_UNIONALL
    jne 2f
    LA r12, l_unionall
2:  cmp rax, CO_INTERSECT
    jne 3f
    LA r12, l_intersect
3:  cmp rax, CO_EXCEPT
    jne 4f
    LA r12, l_except
4:  mov rdi, r12
    call _str_len
    mov rdx, rax
    mov rsi, r12
    LA rdi, l_compound1
    LA rcx, l_compound2
    jmp throw_name
9:  LEAVE

# cstr ordinal(n) — "1st", "2nd", "3rd", "4th"...
#   rbx n, r12 / r13 its decimal text
ordinal:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    call _sql_int_text
    mov r12, rax
    mov r13, rdx
    mov rax, rbx
    xor edx, edx
    mov ecx, 100
    div rcx
    mov r8, rdx                     # n % 100
    LSTR rcx, "th"
    lea r9, [r8 - 11]
    cmp r9, 2
    jbe 1f
    mov rax, r8
    xor edx, edx
    mov r10d, 10
    div r10                         # rdx = n % 10
    cmp rdx, 1
    jne 2f
    LSTR rcx, "st"
2:  cmp rdx, 2
    jne 3f
    LSTR rcx, "nd"
3:  cmp rdx, 3
    jne 1f
    LSTR rcx, "rd"
1:  LA rdi, l_empty
    mov rsi, r12
    mov rdx, r13
    call _sql_msg
    pop r13
    pop r12
    pop rbx
    ret

# noreturn term_range_error(index0, ncol, is_group) — called (keeps the
# callee-saved registers of its caller in its frame)
#   rbx index then the message part, r12 ncol, r13 is_group, r14 ordinal,
#   r15 / [rsp] ncol text
term_range_error:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    lea rdi, [rbx + 1]
    call ordinal
    mov r14, rax
    mov rdi, r12
    call _sql_int_text
    mov r15, rax
    mov qword ptr [rsp], rdx
    LA rbx, l_obrange1
    test r13, r13
    jz 1f
    LA rbx, l_gbrange1
1:  mov rdi, rbx
    call _str_len
    mov rdx, rax
    mov rsi, rbx
    mov rdi, r14
    xor ecx, ecx
    call _sql_msg                   # "1st" + " ORDER BY ... and "
    mov rdi, rax
    mov rsi, r15
    mov rdx, qword ptr [rsp]
    xor ecx, ecx
    call _sql_msg
    mov rdi, rax
    call _sql_throw

# (ok, value) const_int(node) — leaf; a plain integer literal
const_int:
    xor eax, eax
    cmp qword ptr [rdi + E_OP], OP_LIT
    jne 8f
    cmp qword ptr [rdi + E_V], V_INT
    jne 8f
    mov rdx, qword ptr [rdi + E_V + 8]
    mov eax, 1
8:  ret

# void resolve_compound_order(top) — terms must name a result column
#   rbx top, r12 ORDER BY list, r13 term, r14 OT*, r15 expr, [X24] core
resolve_compound_order:
    ENTER 16
    mov rbx, rdi
    mov r12, qword ptr [rbx + SL_ORDER]
    xor r13d, r13d
1:  cmp r13, qword ptr [r12 + L_N]
    jae 9f
    mov rax, qword ptr [r12 + L_DATA]
    mov r14, qword ptr [rax + r13 * 8]     # OT*
    mov r15, qword ptr [r14 + OT_EXPR]
    cmp qword ptr [r15 + E_OP], OP_COLLATE
    jne 2f
    mov r15, qword ptr [r15 + E_L]
2:  mov rdi, r15
    call const_int
    test rax, rax
    jz 3f
    dec rdx
    cmp rdx, qword ptr [rbx + SL_NCOL]
    jae 8f
    mov qword ptr [r14 + OT_COL], rdx
    jmp 7f
3:  cmp qword ptr [r15 + E_OP], OP_ID      # a name: any core's alias / column name
    jne 6f
    cmp qword ptr [r15 + E_TBL], 0
    jne 6f
    mov qword ptr [rsp + X24], rbx
4:  mov rdi, qword ptr [rsp + X24]
    test rdi, rdi
    jz 6f
    mov rsi, qword ptr [r15 + E_NAME]
    mov rdx, qword ptr [r15 + E_NLEN]
    call find_result_alias
    test rax, rax
    jns 5f
    mov rax, qword ptr [rsp + X24]
    mov rax, qword ptr [rax + SL_PRIOR]
    mov qword ptr [rsp + X24], rax
    jmp 4b
5:  mov qword ptr [r14 + OT_COL], rax
    jmp 7f
6:  mov rdi, rbx                    # an expression equal to a result column
    mov rsi, r15
    call find_result_expr
    test rax, rax
    js 81f
    mov qword ptr [r14 + OT_COL], rax
7:  inc r13
    jmp 1b
8:  mov rdi, r13
    mov rsi, qword ptr [rbx + SL_NCOL]
    xor edx, edx
    call term_range_error
81: lea rdi, [r13 + 1]
    call ordinal
    mov r14, rax
    mov rdi, rax
    call _str_len
    mov rdx, rax
    mov rsi, r14
    LA rdi, l_empty
    LA rcx, l_obmatch
    jmp throw_name
9:  LEAVE

# int find_result_alias(core, ptr, len) — result column whose alias (or,
# without alias, plain column name) is the name; -1
#   rbx core, r12 / r13 name, r14 SL_COLS, r15 column
find_result_alias:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, qword ptr [rbx + SL_COLS]
    xor r15d, r15d
1:  cmp r15, qword ptr [r14 + L_N]
    jae 8f
    mov rax, qword ptr [r14 + L_DATA]
    mov rax, qword ptr [rax + r15 * 8]
    mov rdi, qword ptr [rax + RC_ALIAS]
    mov rsi, qword ptr [rax + RC_ALEN]
    test rdi, rdi
    jnz 2f
    mov rcx, qword ptr [rbx + SL_NAMES]    # the column's name
    test rcx, rcx
    jz 3f
    mov rdx, r15
    shl rdx, 4
    mov rdi, qword ptr [rcx + rdx]
    mov rsi, qword ptr [rcx + rdx + 8]
    mov rcx, qword ptr [rax + RC_EXPR]
    cmp qword ptr [rcx + E_OP], OP_COL
    jne 3f
2:  mov rdx, r12
    mov rcx, r13
    call nm_eq
    test rax, rax
    jnz 9f
3:  inc r15
    jmp 1b
8:  mov r15, -1
9:  mov rax, r15
    LEAVE

# int find_alias_only(core, ptr, len) — result column with that AS alias, -1
find_alias_only:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, qword ptr [rbx + SL_COLS]
    xor r15d, r15d
1:  cmp r15, qword ptr [r14 + L_N]
    jae 8f
    mov rax, qword ptr [r14 + L_DATA]
    mov rax, qword ptr [rax + r15 * 8]
    mov rdi, qword ptr [rax + RC_ALIAS]
    mov rsi, qword ptr [rax + RC_ALEN]
    test rdi, rdi
    jz 3f
    mov rdx, r12
    mov rcx, r13
    call nm_eq
    test rax, rax
    jnz 9f
3:  inc r15
    jmp 1b
8:  mov r15, -1
9:  mov rax, r15
    LEAVE

# int find_result_expr(top, expr) — a core whose result column is the same
# expression (unresolved: compared structurally by name); -1
#   rbx core, r12 expr, r14 SL_COLS, r15 column
find_result_expr:
    ENTER
    mov rbx, rdi
    mov r12, rsi
1:  test rbx, rbx
    jz 8f
    mov r14, qword ptr [rbx + SL_COLS]
    xor r15d, r15d
2:  cmp r15, qword ptr [r14 + L_N]
    jae 4f
    mov rax, qword ptr [r14 + L_DATA]
    mov rax, qword ptr [rax + r15 * 8]
    mov rdi, qword ptr [rax + RC_EXPR]
    mov rsi, r12
    call expr_same
    test rax, rax
    jnz 9f
    inc r15
    jmp 2b
4:  mov rbx, qword ptr [rbx + SL_PRIOR]
    jmp 1b
8:  mov r15, -1
9:  mov rax, r15
    LEAVE

# bool expr_same(a, b) — structural equality (ops, names, literals, children)
#   rbx a, r12 b, r13 / r14 their LISTs, r15 index
expr_same:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    cmp rbx, r12
    je 7f
    test rbx, rbx
    jz 8f
    test r12, r12
    jz 8f
    mov rax, qword ptr [rbx + E_OP]
    cmp rax, qword ptr [r12 + E_OP]
    jne 8f
    cmp rax, OP_COL
    jne 1f
    mov rcx, qword ptr [rbx + E_V]
    cmp rcx, qword ptr [r12 + E_V]
    jne 8f
    mov rcx, qword ptr [rbx + E_V + 8]
    cmp rcx, qword ptr [r12 + E_V + 8]
    jne 8f
    jmp 7f
1:  cmp rax, OP_LIT
    jne 2f
    lea rdi, [rbx + E_V]
    lea rsi, [r12 + E_V]
    xor edx, edx
    call _sq_value_cmp
    test rax, rax
    jnz 8f
    mov rcx, qword ptr [rbx + E_V]
    cmp rcx, qword ptr [r12 + E_V]
    jne 8f
    jmp 7f
2:  mov rcx, qword ptr [rbx + E_FLAGS]
    cmp rcx, qword ptr [r12 + E_FLAGS]
    jne 8f
    mov rdi, qword ptr [rbx + E_NAME]
    mov rsi, qword ptr [rbx + E_NLEN]
    mov rdx, qword ptr [r12 + E_NAME]
    mov rcx, qword ptr [r12 + E_NLEN]
    cmp rsi, rcx
    jne 8f
    test rsi, rsi
    jz 3f
    call nm_eq
    test rax, rax
    jz 8f
3:  mov rdi, qword ptr [rbx + E_TBL]
    mov rsi, qword ptr [rbx + E_TLEN]
    mov rdx, qword ptr [r12 + E_TBL]
    mov rcx, qword ptr [r12 + E_TLEN]
    cmp rsi, rcx
    jne 8f
    test rsi, rsi
    jz 4f
    cmp qword ptr [rbx + E_OP], OP_FUNC    # E_TBL of a call is its ORDER BY list
    je 8f
    call nm_eq
    test rax, rax
    jz 8f
4:  mov rdi, qword ptr [rbx + E_L]
    mov rsi, qword ptr [r12 + E_L]
    call expr_same
    test rax, rax
    jz 8f
    cmp qword ptr [rbx + E_OP], OP_FUNC    # E_R of a call is its window
    je 41f
    mov rdi, qword ptr [rbx + E_R]
    mov rsi, qword ptr [r12 + E_R]
    call expr_same
    test rax, rax
    jz 8f
41: mov rdi, qword ptr [rbx + E_X]
    mov rsi, qword ptr [r12 + E_X]
    call expr_same
    test rax, rax
    jz 8f
    cmp qword ptr [rbx + E_OP], OP_CAST
    jne 42f
    mov rax, qword ptr [rbx + E_AUX]
    cmp rax, qword ptr [r12 + E_AUX]
    jne 8f
42: mov r13, qword ptr [rbx + E_LIST]
    mov r14, qword ptr [r12 + E_LIST]
    cmp r13, r14
    je 7f
    test r13, r13
    jz 8f
    test r14, r14
    jz 8f
    mov rax, qword ptr [r13 + L_N]
    cmp rax, qword ptr [r14 + L_N]
    jne 8f
    xor r15d, r15d
5:  cmp r15, qword ptr [r13 + L_N]
    jae 7f
    mov rax, qword ptr [r13 + L_DATA]
    mov rdi, qword ptr [rax + r15 * 8]
    mov rax, qword ptr [r14 + L_DATA]
    mov rsi, qword ptr [rax + r15 * 8]
    call expr_same
    test rax, rax
    jz 8f
    inc r15
    jmp 5b
7:  mov eax, 1
    LEAVE
8:  xor eax, eax
    LEAVE

# void resolve_core(sel, outer, own_order) — own_order: ORDER BY / LIMIT are
# this core's (else they belong to the compound and are resolved there)
#   rbx sel, r12 outer, r13 list (x21), r14 index (x22), r15 item (x23),
#   [X24] (x24), [X25] (x25), [X26] (x26), [X28] own_order (x28)
resolve_core:
    ENTER 40
    mov rbx, rdi
    mov r12, rsi
    mov qword ptr [rsp + X28], rdx
    mov qword ptr [rbx + SL_OUTER], r12
    mov rax, qword ptr [rbx + SL_FLAGS]
    or rax, SLF_RESOLVED
    mov qword ptr [rbx + SL_FLAGS], rax
    test rax, SLF_VALUES
    jz 10f
    # VALUES: the rows' expressions, names column1..N
    mov r13, qword ptr [rbx + SL_VALUES]
    xor r14d, r14d
1:  cmp r14, qword ptr [r13 + L_N]
    jae 3f
    mov rax, qword ptr [r13 + L_DATA]
    mov r15, qword ptr [rax + r14 * 8]
    mov qword ptr [rsp + X24], 0
2:  mov rcx, qword ptr [rsp + X24]
    cmp rcx, qword ptr [r15 + L_N]
    jae 21f
    mov rax, qword ptr [r15 + L_DATA]
    mov rdi, qword ptr [rax + rcx * 8]
    mov rsi, rbx
    xor edx, edx
    call resolve_expr
    inc qword ptr [rsp + X24]
    jmp 2b
21: inc r14
    jmp 1b
3:  mov rax, qword ptr [r13 + L_DATA]
    mov r15, qword ptr [rax]
    mov rax, qword ptr [r15 + L_N]
    mov qword ptr [rsp + X24], rax
    mov qword ptr [rbx + SL_NCOL], rax
    mov rdi, rax
    shl rdi, 4
    call _sql_alloc
    mov qword ptr [rbx + SL_NAMES], rax
    mov qword ptr [rsp + X25], rax
    xor r14d, r14d
4:  cmp r14, qword ptr [rsp + X24]
    jae 5f
    lea rdi, [r14 + 1]
    call _sql_int_text
    mov rsi, rax                    # rdx = its length
    LA rdi, l_column
    xor ecx, ecx
    call _sql_msg
    mov qword ptr [rsp + X26], rax
    mov rdi, rax
    call _str_len
    mov rcx, r14
    shl rcx, 4
    add rcx, qword ptr [rsp + X25]
    mov rdx, qword ptr [rsp + X26]
    mov qword ptr [rcx], rdx
    mov qword ptr [rcx + 8], rax
    inc r14
    jmp 4b
5:  # a VALUES core as the whole statement / compound part: result columns
    # are the first row's expressions (for collations)
    mov rdi, rbx
    call values_rcols
    jmp 80f
10: # FROM
    mov rdi, rbx
    call resolve_from
    # result columns: expand * and t.*
    mov rdi, rbx
    call expand_stars
    mov r13, qword ptr [rbx + SL_COLS]
    xor r14d, r14d
11: cmp r14, qword ptr [r13 + L_N]
    jae 12f
    mov rax, qword ptr [r13 + L_DATA]
    mov rax, qword ptr [rax + r14 * 8]
    mov rdi, qword ptr [rax + RC_EXPR]
    mov rsi, rbx
    mov edx, (RF_AGG | RF_WIN)
    call resolve_expr
    inc r14
    jmp 11b
12: mov rax, qword ptr [r13 + L_N]
    mov qword ptr [rbx + SL_NCOL], rax
    mov rdi, rbx
    call result_names
    # ON clauses
    mov r13, qword ptr [rbx + SL_FROM]
    test r13, r13
    jz 14f
    xor r14d, r14d
13: cmp r14, qword ptr [r13 + L_N]
    jae 14f
    mov rax, qword ptr [r13 + L_DATA]
    mov rax, qword ptr [rax + r14 * 8]
    mov rdi, qword ptr [rax + SR_ON]
    test rdi, rdi
    jz 131f
    mov rsi, rbx
    xor edx, edx
    call resolve_expr
131: inc r14
    jmp 13b
14: mov rdi, qword ptr [rbx + SL_WHERE]
    test rdi, rdi
    jz 15f
    mov rsi, rbx
    mov edx, RF_ALIAS
    mov rax, qword ptr [rbx + SL_AGGS]     # an aggregate query: the short message
    or rax, qword ptr [rbx + SL_GROUP]
    jz 141f
    mov edx, (RF_ALIAS | RF_OBNA)
141: call resolve_expr
15: mov r13, qword ptr [rbx + SL_GROUP]    # GROUP BY: numbers / aliases / exprs
    test r13, r13
    jz 17f
    xor r14d, r14d
16: cmp r14, qword ptr [r13 + L_N]
    jae 17f
    mov rax, qword ptr [r13 + L_DATA]
    mov r15, qword ptr [rax + r14 * 8]
    mov rdi, r15
    call const_int
    test rax, rax
    jz 161f
    dec rdx
    cmp rdx, qword ptr [rbx + SL_NCOL]
    jae 162f
    mov rax, qword ptr [rbx + SL_COLS]     # the result column's expression
    mov rax, qword ptr [rax + L_DATA]
    mov rax, qword ptr [rax + rdx * 8]
    mov rax, qword ptr [rax + RC_EXPR]
    mov rcx, qword ptr [r13 + L_DATA]
    mov qword ptr [rcx + r14 * 8], rax
    mov rdi, rax
    call check_no_agg_group
    jmp 163f
161: mov rdi, r15
    mov rsi, rbx
    mov edx, (RF_ALIAS | RF_GROUPBY)
    call resolve_expr
163: inc r14
    jmp 16b
162: mov rdi, r14
    mov rsi, qword ptr [rbx + SL_NCOL]
    mov edx, 1
    call term_range_error
17: mov rdi, qword ptr [rbx + SL_HAVING]
    test rdi, rdi
    jz 18f
    mov rsi, rbx
    mov edx, (RF_AGG | RF_ALIAS)
    call resolve_expr
18: cmp qword ptr [rsp + X28], 0    # ORDER BY (a simple core's)
    je 20f
    mov r13, qword ptr [rbx + SL_ORDER]
    test r13, r13
    jz 20f
    xor r14d, r14d
19: cmp r14, qword ptr [r13 + L_N]
    jae 20f
    mov rax, qword ptr [r13 + L_DATA]
    mov r15, qword ptr [rax + r14 * 8]     # OT*
    mov rax, qword ptr [r15 + OT_EXPR]
    mov qword ptr [rsp + X24], rax
    mov rdi, rax
    call const_int
    test rax, rax
    jz 191f
    dec rdx
    cmp rdx, qword ptr [rbx + SL_NCOL]
    jae 193f
    mov qword ptr [r15 + OT_COL], rdx
    jmp 192f
191: mov rax, qword ptr [rsp + X24]        # a bare alias of a result column
    cmp qword ptr [rax + E_OP], OP_ID
    jne 194f
    cmp qword ptr [rax + E_TBL], 0
    jne 194f
    mov rdi, rbx
    mov rsi, qword ptr [rax + E_NAME]
    mov rdx, qword ptr [rax + E_NLEN]
    call find_alias_only
    test rax, rax
    js 194f
    mov qword ptr [r15 + OT_COL], rax
    jmp 192f
194: mov rdi, qword ptr [rsp + X24]
    mov rsi, rbx
    mov edx, (RF_AGG | RF_WIN | RF_ALIAS)
    mov rax, qword ptr [rbx + SL_AGGS]
    or rax, qword ptr [rbx + SL_GROUP]
    jnz 195f
    mov edx, (RF_WIN | RF_ALIAS | RF_OBNA)
195: call resolve_expr
192: inc r14
    jmp 19b
193: mov rdi, r14
    mov rsi, qword ptr [rbx + SL_NCOL]
    xor edx, edx
    call term_range_error
20: cmp qword ptr [rsp + X28], 0    # LIMIT / OFFSET: constants (resolved)
    je 21f
    mov rdi, qword ptr [rbx + SL_LIMIT]
    test rdi, rdi
    jz 201f
    mov rsi, rbx
    xor edx, edx
    call resolve_expr
201: mov rdi, qword ptr [rbx + SL_OFFSET]
    test rdi, rdi
    jz 21f
    mov rsi, rbx
    xor edx, edx
    call resolve_expr
21: # aggregate query?
    mov rax, qword ptr [rbx + SL_AGGS]
    or rax, qword ptr [rbx + SL_GROUP]
    jz 22f
    or qword ptr [rbx + SL_FLAGS], SLF_AGG
    jmp 23f
22: cmp qword ptr [rbx + SL_HAVING], 0
    je 23f
    LA rdi, l_having
    call _sql_throw
23: cmp qword ptr [rbx + SL_WINS], 0
    je 24f
    or qword ptr [rbx + SL_FLAGS], SLF_WINDOW
24: mov rdi, rbx
    call snapshot_layout
80: mov rdi, rbx                    # result collations
    call result_colls
    LEAVE

# void values_rcols(sel) — SL_COLS = RCs of the first VALUES row
#   rbx sel, r12 row, r13 index, r14 new LIST
values_rcols:
    ENTER
    mov rbx, rdi
    mov rax, qword ptr [rbx + SL_VALUES]
    mov rax, qword ptr [rax + L_DATA]
    mov r12, qword ptr [rax]
    xor r13d, r13d
    xor r14d, r14d
1:  cmp r13, qword ptr [r12 + L_N]
    jae 2f
    mov edi, RC_SIZE
    call _sql_alloc
    mov rcx, qword ptr [r12 + L_DATA]
    mov rcx, qword ptr [rcx + r13 * 8]
    mov qword ptr [rax + RC_EXPR], rcx
    mov rsi, rax
    mov rdi, r14
    call _list_push
    mov r14, rax
    inc r13
    jmp 1b
2:  mov qword ptr [rbx + SL_COLS], r14
    LEAVE

# void result_colls(sel) — collation fn per result column
result_colls:
    ENTER
    mov rbx, rdi
    mov r12, qword ptr [rbx + SL_NCOL]
    lea rdi, [r12 * 8 + 8]
    call _sql_alloc
    mov qword ptr [rbx + SL_RCOLL], rax
    mov r13, rax
    xor r14d, r14d
1:  cmp r14, r12
    jae 9f
    mov rax, qword ptr [rbx + SL_COLS]
    mov rax, qword ptr [rax + L_DATA]
    mov rax, qword ptr [rax + r14 * 8]
    mov rdi, qword ptr [rax + RC_EXPR]
    call _sql_expr_coll
    mov qword ptr [r13 + r14 * 8], rax
    inc r14
    jmp 1b
9:  LEAVE

# void check_no_agg_group(expr) — an aggregate inside a GROUP BY term
check_no_agg_group:
    ENTER
    mov rbx, rdi
    test rbx, rbx
    jz 9f
    cmp qword ptr [rbx + E_OP], OP_AGG
    jne 1f
    LA rdi, l_aggroup
    call _sql_throw
1:  mov rdi, qword ptr [rbx + E_L]
    call check_no_agg_group
    cmp qword ptr [rbx + E_OP], OP_FUNC
    je 2f
    mov rdi, qword ptr [rbx + E_R]
    call check_no_agg_group
2:  mov rdi, qword ptr [rbx + E_X]
    call check_no_agg_group
    mov r12, qword ptr [rbx + E_LIST]
    test r12, r12
    jz 9f
    xor r13d, r13d
3:  cmp r13, qword ptr [r12 + L_N]
    jae 9f
    mov rax, qword ptr [r12 + L_DATA]
    mov rdi, qword ptr [rax + r13 * 8]
    call check_no_agg_group
    inc r13
    jmp 3b
9:  LEAVE

# void snapshot_layout(sel) — leaf; SR_SNAP offsets, SL_NSNAP
snapshot_layout:
    mov rax, qword ptr [rdi + SL_FROM]
    xor ecx, ecx                    # slots so far
    test rax, rax
    jz 9f
    xor edx, edx
1:  cmp rdx, qword ptr [rax + L_N]
    jae 9f
    mov rsi, qword ptr [rax + L_DATA]
    mov rsi, qword ptr [rsi + rdx * 8]
    mov qword ptr [rsi + SR_SNAP], rcx
    add rcx, qword ptr [rsi + SR_NCOL]
    inc rcx
    inc rdx
    jmp 1b
9:  mov qword ptr [rdi + SL_NSNAP], rcx
    ret

# void result_names(sel) — SL_NAMES: alias | column name | span
#   rbx sel, r12 ncol, r13 names, r14 column, r15 RC*
result_names:
    ENTER
    mov rbx, rdi
    mov r12, qword ptr [rbx + SL_NCOL]
    mov rdi, r12
    shl rdi, 4
    add rdi, 16
    call _sql_alloc
    mov qword ptr [rbx + SL_NAMES], rax
    mov r13, rax
    xor r14d, r14d
1:  cmp r14, r12
    jae 9f
    mov rax, qword ptr [rbx + SL_COLS]
    mov rax, qword ptr [rax + L_DATA]
    mov r15, qword ptr [rax + r14 * 8]     # RC*
    mov rdi, qword ptr [r15 + RC_ALIAS]
    mov rsi, qword ptr [r15 + RC_ALEN]
    test rdi, rdi
    jnz 8f
    mov rax, qword ptr [r15 + RC_EXPR]
    mov rdi, qword ptr [rax + E_SPAN]
    mov rsi, qword ptr [rax + E_SLEN]
    cmp qword ptr [rax + E_OP], OP_COL
    jne 8f
    test qword ptr [rax + E_FLAGS], EF_ALIAS
    jnz 8f
    mov rcx, qword ptr [rax + E_V]         # SRC*
    mov rdx, qword ptr [rax + E_V + 8]
    test rdx, rdx
    jns 2f
    mov rdi, qword ptr [rax + E_NAME]      # the rowid, as written
    mov rsi, qword ptr [rax + E_NLEN]
    jmp 8f
2:  imul rdx, rdx, CO_SIZE
    add rdx, qword ptr [rcx + SR_COLS]
    mov rdi, qword ptr [rdx + CO_NAME]
    mov rsi, qword ptr [rdx + CO_NLEN]
8:  mov rax, r14
    shl rax, 4
    mov qword ptr [r13 + rax], rdi
    mov qword ptr [r13 + rax + 8], rsi
    inc r14
    jmp 1b
9:  LEAVE

# --------------------------------------------------------------------------
#  FROM items
# --------------------------------------------------------------------------

# CTE* | 0 find_cte(ptr, len) — innermost scope first
#   rbx / r12 name, r13 scope, r14 LIST of CTE*, r15 index, [X24] CTE*
find_cte:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    LDQ r13, SQT_RV_SCOPE
1:  test r13, r13
    jz 8f
    mov r14, qword ptr [r13]        # LIST of CTE*
    xor r15d, r15d
2:  cmp r15, qword ptr [r14 + L_N]
    jae 4f
    mov rax, qword ptr [r14 + L_DATA]
    mov rax, qword ptr [rax + r15 * 8]
    mov qword ptr [rsp + X24], rax
    mov rdi, qword ptr [rax + CT_NAME]
    mov rsi, qword ptr [rax + CT_NLEN]
    mov rdx, rbx
    mov rcx, r12
    call nm_eq
    test rax, rax
    jnz 9f
    inc r15
    jmp 2b
4:  mov r13, qword ptr [r13 + 8]
    jmp 1b
8:  mov qword ptr [rsp + X24], 0
9:  mov rax, qword ptr [rsp + X24]
    LEAVE

# void _sql_src_cols(src, sel, names LIST | 0) — columns of a subquery
#   rbx src, r12 sel, r13 names, r14 ncol, r15 CO array, [X24] leftmost
#   core, [X25] column, [X26] CO*, [X27] result expr
FN _sql_src_cols
src_cols_from_sel:
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, qword ptr [r12 + SL_NCOL]
    mov qword ptr [rbx + SR_NCOL], r14
    imul rdi, r14, CO_SIZE
    add rdi, CO_SIZE
    call _sql_alloc
    mov qword ptr [rbx + SR_COLS], rax
    mov r15, rax
    mov rdi, r12
    call leftmost
    mov qword ptr [rsp + X24], rax  # core holding the result exprs
    mov qword ptr [rsp + X25], 0
1:  mov rcx, qword ptr [rsp + X25]
    cmp rcx, r14
    jae 9f
    imul rax, rcx, CO_SIZE
    add rax, r15
    mov qword ptr [rsp + X26], rax
    mov rdx, qword ptr [r12 + SL_NAMES]
    mov rsi, rcx
    shl rsi, 4
    mov rdi, qword ptr [rdx + rsi]
    mov qword ptr [rax + CO_NAME], rdi
    mov rdi, qword ptr [rdx + rsi + 8]
    mov qword ptr [rax + CO_NLEN], rdi
    test r13, r13                   # CTE / view column list
    jz 2f
    cmp rcx, qword ptr [r13 + L_N]
    jae 2f
    mov rdx, qword ptr [r13 + L_DATA]
    mov rdx, qword ptr [rdx + rcx * 8]
    mov rdi, qword ptr [rdx + TK_PTR]
    mov qword ptr [rax + CO_NAME], rdi
    mov rdi, qword ptr [rdx + TK_LEN]
    mov qword ptr [rax + CO_NLEN], rdi
2:  mov rdx, qword ptr [rsp + X24]
    mov rdx, qword ptr [rdx + SL_COLS]
    mov rdx, qword ptr [rdx + L_DATA]
    mov rdx, qword ptr [rdx + rcx * 8]
    mov rdi, qword ptr [rdx + RC_EXPR]
    mov qword ptr [rsp + X27], rdi
    call _sql_expr_aff
    cmp rax, AFF_NONE               # no affinity → BLOB (none) for a column
    jne 3f
    mov eax, AFF_BLOB
3:  mov rcx, qword ptr [rsp + X26]
    mov qword ptr [rcx + CO_AFF], rax
    mov rdi, qword ptr [rsp + X27]
    call _sql_expr_coll
    mov rcx, qword ptr [rsp + X26]
    mov qword ptr [rcx + CO_COLL], rax
    inc qword ptr [rsp + X25]
    jmp 1b
9:  LEAVE

# void resolve_from(sel)
#   rbx sel, r12 FROM, r13 item index (x21), r14 SRC* (x22), r15 TB* / CTE* /
#   list (x23), [X24] view SEL / list index (x24), [X25] view column list,
#   [X26] saved CTE scope
resolve_from:
    ENTER 32
    mov rbx, rdi
    mov r12, qword ptr [rbx + SL_FROM]
    test r12, r12
    jz 90f
    xor r13d, r13d
1:  cmp r13, qword ptr [r12 + L_N]
    jae 50f
    mov rax, qword ptr [r12 + L_DATA]
    mov r14, qword ptr [rax + r13 * 8]     # SRC*
    mov qword ptr [r14 + SR_SEL], rbx
    mov qword ptr [r14 + SR_LEVEL], r13
    mov rax, qword ptr [r14 + SR_KIND]
    cmp rax, SK_SUBQ
    je 20f
    cmp rax, SK_TVF
    je 30f
    # a name: CTE, table or view
    mov rdi, qword ptr [r14 + SR_NAME]
    mov rsi, qword ptr [r14 + SR_NLEN]
    call find_cte
    test rax, rax
    jnz 10f
    mov rdi, qword ptr [r14 + SR_NAME]
    mov rsi, qword ptr [r14 + SR_NLEN]
    call _sql_find_table
    test rax, rax
    jz 95f
    mov r15, rax
    test qword ptr [r15 + TB_FLAGS], TBF_VIEW
    jnz 15f
    mov qword ptr [r14 + SR_TAB], r15
    mov rax, qword ptr [r15 + TB_NCOL]
    mov qword ptr [r14 + SR_NCOL], rax
    mov rax, qword ptr [r15 + TB_COLS]
    mov qword ptr [r14 + SR_COLS], rax
    mov rdi, r14                    # VIRTUAL generated columns
    mov rsi, rbx
    call gen_exprs
    cmp qword ptr [r14 + SR_HINTL], 0      # INDEXED BY name: the index
    jle 40f
    mov rdi, r14
    call index_hint
    jmp 40f
10: # a CTE
    mov r15, rax
    mov qword ptr [r14 + SR_CTE], r15
    cmp qword ptr [r15 + CT_BUSY], 0
    je 11f
    cmp qword ptr [r15 + CT_REC], 0        # inside its own definition: the
    je 96f                                 # recursive reference
    mov qword ptr [r14 + SR_KIND], SK_RSELF
    mov rax, qword ptr [r15 + CT_NCOL]
    mov qword ptr [r14 + SR_NCOL], rax
    mov rax, qword ptr [r15 + CT_NAMES]    # CO array prepared by resolve_cte
    mov qword ptr [r14 + SR_COLS], rax
    jmp 40f
11: mov rdi, r15
    call resolve_cte
    mov ecx, SK_SUBQ
    cmp qword ptr [r15 + CT_REC], 0
    je 12f
    mov ecx, SK_RCTE
12: mov qword ptr [r14 + SR_KIND], rcx
    mov rax, qword ptr [r15 + CT_SEL]
    mov qword ptr [r14 + SR_SUB], rax
    mov rax, qword ptr [r15 + CT_NCOL]
    mov qword ptr [r14 + SR_NCOL], rax
    mov rax, qword ptr [r15 + CT_NAMES]
    mov qword ptr [r14 + SR_COLS], rax
    jmp 40f
15: # a view: a fresh SELECT, resolved without outer scope
    mov rdi, r15
    call _sql_view_sel
    mov qword ptr [rsp + X24], rax
    mov qword ptr [rsp + X25], rdx
    mov qword ptr [r14 + SR_SUB], rax
    mov qword ptr [r14 + SR_KIND], SK_SUBQ
    LDQ rax, SQT_RV_SCOPE
    mov qword ptr [rsp + X26], rax
    xor eax, eax
    STQ rax, SQT_RV_SCOPE, rsi
    mov rdi, qword ptr [rsp + X24]
    xor esi, esi
    call resolve_sel
    mov rax, qword ptr [rsp + X26]
    STQ rax, SQT_RV_SCOPE, rdx
    mov rdi, r14
    mov rsi, qword ptr [rsp + X24]
    mov rdx, qword ptr [rsp + X25]
    call src_cols_from_sel
    jmp 40f
20: # (subquery)
    mov rdi, qword ptr [r14 + SR_SUB]
    mov rsi, qword ptr [rbx + SL_OUTER]
    call resolve_sel
    mov rdi, r14
    mov rsi, qword ptr [r14 + SR_SUB]
    xor edx, edx
    call src_cols_from_sel
    mov rax, qword ptr [r14 + SR_SUB]      # correlated through it?
    test qword ptr [rax + SL_FLAGS], SLF_CORREL
    jz 40f
    or qword ptr [rbx + SL_FLAGS], SLF_CORREL
    jmp 40f
30: # table-valued function
    mov r15, qword ptr [r14 + SR_ARGS]     # arguments: resolved in the outer scope
    test r15, r15
    jz 32f
    mov qword ptr [rsp + X24], 0
31: mov rcx, qword ptr [rsp + X24]
    cmp rcx, qword ptr [r15 + L_N]
    jae 32f
    mov rax, qword ptr [r15 + L_DATA]
    mov rdi, qword ptr [rax + rcx * 8]
    mov rsi, rbx                    # earlier FROM items are visible
    xor edx, edx
    call resolve_expr
    inc qword ptr [rsp + X24]
    jmp 31b
32: mov rdi, r14
    call _sql_tvf_setup             # Pragma / function table: columns
40: # row buffers
    mov rdi, qword ptr [r14 + SR_NCOL]
    inc rdi
    imul rdi, rdi, SLOT_SIZE
    call _sql_alloc
    mov qword ptr [r14 + SR_BUF], rax
    mov qword ptr [r14 + SR_ROW], rax
    mov rdi, qword ptr [r14 + SR_NCOL]
    inc rdi
    imul rdi, rdi, SLOT_SIZE
    call _sql_alloc
    mov qword ptr [r14 + SR_NULLROW], rax
    mov rdi, qword ptr [r14 + SR_NCOL]
    inc rdi
    call _sql_alloc
    mov qword ptr [r14 + SR_HIDE], rax
    cmp qword ptr [r14 + SR_PSEUDO], 0 # D4b excluded / new / old: qualified only
    je 41f
    mov rcx, qword ptr [r14 + SR_NCOL]
    inc rcx
42: sub rcx, 1
    jb 41f
    mov byte ptr [rax + rcx], 1
    jmp 42b
41: inc r13
    jmp 1b
50: # USING / NATURAL → ON terms; hide the right-hand duplicates
    mov r13d, 1
51: cmp r13, qword ptr [r12 + L_N]
    jae 90f
    mov rax, qword ptr [r12 + L_DATA]
    mov r14, qword ptr [rax + r13 * 8]
    test qword ptr [r14 + SR_JOIN], JT_NATURAL
    jz 52f
    mov rdi, rbx
    mov rsi, r13
    call natural_using
52: mov r15, qword ptr [r14 + SR_USING]
    test r15, r15
    jz 59f
    mov qword ptr [rsp + X24], 0
53: mov rcx, qword ptr [rsp + X24]
    cmp rcx, qword ptr [r15 + L_N]
    jae 59f
    mov rax, qword ptr [r15 + L_DATA]
    mov rdx, qword ptr [rax + rcx * 8]     # TK*
    mov rdi, rbx
    mov rsi, r13
    call using_term
    inc qword ptr [rsp + X24]
    jmp 53b
59: inc r13
    jmp 51b
90: LEAVE
95: LA rdi, l_nosuchtab
    mov rsi, qword ptr [r14 + SR_NAME]
    mov rdx, qword ptr [r14 + SR_NLEN]
    xor ecx, ecx
    jmp throw_name
96: LA rdi, l_selfref
    mov rsi, qword ptr [r14 + SR_NAME]
    mov rdx, qword ptr [r14 + SR_NLEN]
    xor ecx, ecx
    jmp throw_name

# void natural_using(sel, k) — NATURAL JOIN: USING every column name the
# right item shares with the items to its left
#   rbx sel, r12 k, r13 right item, r14 column, r15 USING list,
#   [X24] CO*, [X25] left item index
natural_using:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov rax, qword ptr [rbx + SL_FROM]
    mov rax, qword ptr [rax + L_DATA]
    mov r13, qword ptr [rax + r12 * 8]     # right item
    xor r14d, r14d                  # column
    xor r15d, r15d                  # USING list
1:  cmp r14, qword ptr [r13 + SR_NCOL]
    jae 8f
    imul rax, r14, CO_SIZE
    add rax, qword ptr [r13 + SR_COLS]
    mov qword ptr [rsp + X24], rax
    mov qword ptr [rsp + X25], 0    # any left item with the column?
2:  mov rcx, qword ptr [rsp + X25]
    cmp rcx, r12
    jae 4f
    mov rax, qword ptr [rbx + SL_FROM]
    mov rax, qword ptr [rax + L_DATA]
    mov rdi, qword ptr [rax + rcx * 8]
    mov rax, qword ptr [rsp + X24]
    mov rsi, qword ptr [rax + CO_NAME]
    mov rdx, qword ptr [rax + CO_NLEN]
    call src_col
    test rax, rax
    jns 3f
    inc qword ptr [rsp + X25]
    jmp 2b
3:  mov edi, TK_SIZE
    call _sql_alloc
    mov rcx, qword ptr [rsp + X24]
    mov rdx, qword ptr [rcx + CO_NAME]
    mov qword ptr [rax + TK_PTR], rdx
    mov rdx, qword ptr [rcx + CO_NLEN]
    mov qword ptr [rax + TK_LEN], rdx
    mov qword ptr [rax + TK_TYPE], T_QID
    mov rsi, rax
    mov rdi, r15
    call _list_push
    mov r15, rax
4:  inc r14
    jmp 1b
8:  mov qword ptr [r13 + SR_USING], r15
    LEAVE

# int src_col(src, ptr, len) — a column of the item by name, -1
src_col:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    xor r14d, r14d
1:  cmp r14, qword ptr [rbx + SR_NCOL]
    jae 8f
    imul rax, r14, CO_SIZE
    add rax, qword ptr [rbx + SR_COLS]
    mov rdi, qword ptr [rax + CO_NAME]
    mov rsi, qword ptr [rax + CO_NLEN]
    mov rdx, r12
    mov rcx, r13
    call nm_eq
    test rax, rax
    jnz 9f
    inc r14
    jmp 1b
8:  mov r14, -1
9:  mov rax, r14
    LEAVE

# void using_term(sel, k, tok) — ON left.c = right.c for USING (c)
#   rbx sel, r12 k, r13 tok, r14 right item, r15 right column,
#   [X24] left index, [X25] left item, [X26] left column, [X27] node
using_term:
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rax, qword ptr [rbx + SL_FROM]
    mov rax, qword ptr [rax + L_DATA]
    mov r14, qword ptr [rax + r12 * 8]     # right
    mov rdi, r14
    mov rsi, qword ptr [r13 + TK_PTR]
    mov rdx, qword ptr [r13 + TK_LEN]
    call src_col
    test rax, rax
    js 9f
    mov r15, rax                    # right column
    mov qword ptr [rsp + X24], 0    # left: the first item that has it
1:  mov rcx, qword ptr [rsp + X24]
    cmp rcx, r12
    jae 9f
    mov rax, qword ptr [rbx + SL_FROM]
    mov rax, qword ptr [rax + L_DATA]
    mov rdi, qword ptr [rax + rcx * 8]
    mov qword ptr [rsp + X25], rdi
    mov rsi, qword ptr [r13 + TK_PTR]
    mov rdx, qword ptr [r13 + TK_LEN]
    call src_col
    test rax, rax
    jns 2f
    inc qword ptr [rsp + X24]
    jmp 1b
2:  mov qword ptr [rsp + X26], rax
    mov rcx, qword ptr [rsp + X25]  # hidden there too: keep looking
    mov rcx, qword ptr [rcx + SR_HIDE]
    cmp byte ptr [rcx + rax], 0
    je 3f
    inc qword ptr [rsp + X24]
    jmp 1b
3:  mov rdi, qword ptr [rsp + X25]  # left column node
    mov rsi, qword ptr [rsp + X26]
    call col_node
    mov qword ptr [rsp + X27], rax
    mov rdi, r14
    mov rsi, r15
    call col_node
    mov rdx, rax
    mov rsi, qword ptr [rsp + X27]
    mov edi, OP_EQ
    call mk_bin
    mov qword ptr [rsp + X27], rax
    mov rdx, qword ptr [r14 + SR_ON]
    test rdx, rdx
    jz 4f
    mov rsi, rax
    mov edi, OP_AND
    call mk_bin
    mov qword ptr [rsp + X27], rax
4:  mov rax, qword ptr [rsp + X27]
    mov qword ptr [r14 + SR_ON], rax
    mov rax, qword ptr [r14 + SR_HIDE]
    mov byte ptr [rax + r15], 1
    LEAVE
9:  LA rdi, l_using1
    mov rsi, qword ptr [r13 + TK_PTR]
    mov rdx, qword ptr [r13 + TK_LEN]
    LA rcx, l_using2
    jmp throw_name

# node* col_node(src, col) — a bound OP_COL
col_node:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov r12, rsi
    mov edi, E_SIZE
    call _sql_alloc
    mov qword ptr [rax + E_OP], OP_COL
    mov qword ptr [rax + E_V], rbx
    mov qword ptr [rax + E_V + 8], r12
    imul rcx, r12, CO_SIZE          # name (for result names)
    add rcx, qword ptr [rbx + SR_COLS]
    mov rdx, qword ptr [rcx + CO_NAME]
    mov rsi, qword ptr [rcx + CO_NLEN]
    mov qword ptr [rax + E_NAME], rdx
    mov qword ptr [rax + E_NLEN], rsi
    mov qword ptr [rax + E_SPAN], rdx
    mov qword ptr [rax + E_SLEN], rsi
    add rsp, 8
    pop r12
    pop rbx
    ret

# node* mk_bin(op, l, r)
mk_bin:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov edi, E_SIZE
    call _sql_alloc
    mov qword ptr [rax + E_OP], rbx
    mov qword ptr [rax + E_L], r12
    mov qword ptr [rax + E_R], r13
    pop r13
    pop r12
    pop rbx
    ret

# void vec_rewrite(node) — a comparison of two row values, (a, b) op
# (c, d), becomes scalar comparisons in place: = / IS: a AND chain; <> /
# IS NOT: an OR chain; < <= > >=: a < c OR (a = c AND (b op d)), as
# SQLite's element-by-element rule. Any other mix of a row value (or a
# multi-column subquery) with a scalar: "row value misused".
#   rbx node, r12 strict op (x20), r13 accumulated (x21), r14 left kind then
#   op (x22 / x24), r15 right kind then EF_NOT (x23 / x25), [X26] i,
#   [X27] / [X28] left / right L_DATA, [X24] / [X25] the saved span
vec_rewrite:
    ENTER 40
    mov rbx, rdi
    mov rdi, qword ptr [rbx + E_L]
    call vec_kind
    mov r14, rax
    mov rdi, qword ptr [rbx + E_R]
    call vec_kind
    mov r15, rax
    mov rax, r14
    or rax, r15
    jz 99f                          # scalars
    cmp r14, 0
    jle 90f
    cmp r14, r15
    jne 90f
    lea rax, [r14 - 1]              # i = n - 1
    mov qword ptr [rsp + X26], rax
    mov r14, qword ptr [rbx + E_OP]
    mov r15, qword ptr [rbx + E_FLAGS]
    and r15d, EF_NOT
    mov rax, qword ptr [rbx + E_L]
    mov rax, qword ptr [rax + E_LIST]
    mov rax, qword ptr [rax + L_DATA]
    mov qword ptr [rsp + X27], rax
    mov rax, qword ptr [rbx + E_R]
    mov rax, qword ptr [rax + E_LIST]
    mov rax, qword ptr [rax + L_DATA]
    mov qword ptr [rsp + X28], rax
    cmp r14, OP_LT
    jae 20f
    # = <> IS [NOT]: one comparison per pair
    xor r13d, r13d                  # accumulated
10: mov rcx, qword ptr [rsp + X26]
    test rcx, rcx
    js 50f
    mov rax, qword ptr [rsp + X27]
    mov rsi, qword ptr [rax + rcx * 8]
    mov rax, qword ptr [rsp + X28]
    mov rdx, qword ptr [rax + rcx * 8]
    mov rdi, r14
    call mk_bin
    mov qword ptr [rax + E_FLAGS], r15
    test r13, r13
    jz 12f
    mov rsi, rax
    mov rdx, r13
    mov edi, OP_AND
    cmp r14, OP_NE
    je 11f
    test r15, r15
    jz 13f
11: mov edi, OP_OR
13: call mk_bin
12: mov r13, rax
    dec qword ptr [rsp + X26]
    jmp 10b
20: cmp r14, OP_IS
    je 30f
    mov r12d, OP_LT                 # < <= > >=: the strict test
    cmp r14, OP_LE
    jbe 21f
    mov r12d, OP_GT
21: mov rcx, qword ptr [rsp + X26]
    mov rax, qword ptr [rsp + X27]
    mov rsi, qword ptr [rax + rcx * 8]
    mov rax, qword ptr [rsp + X28]
    mov rdx, qword ptr [rax + rcx * 8]
    mov rdi, r14
    call mk_bin
    mov r13, rax
22: dec qword ptr [rsp + X26]
    mov rcx, qword ptr [rsp + X26]
    test rcx, rcx
    js 50f
    mov rax, qword ptr [rsp + X27]
    mov rsi, qword ptr [rax + rcx * 8]
    mov rax, qword ptr [rsp + X28]
    mov rdx, qword ptr [rax + rcx * 8]
    mov edi, OP_EQ
    call mk_bin
    mov rsi, rax
    mov rdx, r13
    mov edi, OP_AND
    call mk_bin
    mov r13, rax
    mov rcx, qword ptr [rsp + X26]
    mov rax, qword ptr [rsp + X27]
    mov rsi, qword ptr [rax + rcx * 8]
    mov rax, qword ptr [rsp + X28]
    mov rdx, qword ptr [rax + rcx * 8]
    mov rdi, r12
    call mk_bin
    mov rsi, rax
    mov rdx, r13
    mov edi, OP_OR
    call mk_bin
    mov r13, rax
    jmp 22b
30: xor r13d, r13d                  # (OP_IS is above OP_LT..OP_GE)
    jmp 10b
50: mov rax, qword ptr [rbx + E_SPAN]      # the node becomes the rewrite (its
    mov qword ptr [rsp + X24], rax         # source text kept for column names)
    mov rax, qword ptr [rbx + E_SLEN]
    mov qword ptr [rsp + X25], rax
    mov rdi, rbx
    mov rsi, r13
    mov edx, E_SIZE
    call _mem_copy
    mov rax, qword ptr [rsp + X24]
    mov qword ptr [rbx + E_SPAN], rax
    mov rax, qword ptr [rsp + X25]
    mov qword ptr [rbx + E_SLEN], rax
99: LEAVE
90: LA rdi, l_rowmisuse
    call _sql_throw

# long vec_kind(expr) — leaf (rax, rcx): a row value's size; -1: a subquery
# of more than one column; 0: a scalar
vec_kind:
    test rdi, rdi
    jz 8f
    mov rax, qword ptr [rdi + E_OP]
    cmp rax, OP_VECTOR
    jne 1f
    mov rax, qword ptr [rdi + E_LIST]
    mov rax, qword ptr [rax + L_N]
    ret
1:  cmp rax, OP_SUBQ
    jne 8f
    mov rax, qword ptr [rdi + E_AUX]
2:  mov rcx, qword ptr [rax + SL_PRIOR]
    test rcx, rcx
    jz 3f
    mov rax, rcx
    jmp 2b
3:  mov rax, qword ptr [rax + SL_COLS]
    cmp qword ptr [rax + L_N], 1
    jbe 8f
    mov rax, -1
    ret
8:  xor eax, eax
    ret

# void expand_stars(sel) — * and t.* into one result column per column
#   rbx sel, r12 old list (x20), r13 new list (x21), r14 index (x22), r15 RC*
#   then column (x23), [X24] the star (x24), [X25] FROM (x25), [X26] FROM
#   item (x26), [X27] SRC* (x27), [X28] matched a t.* (x28), [rsp+40] node
expand_stars:
    ENTER 48
    mov rbx, rdi
    mov r12, qword ptr [rbx + SL_COLS]
    xor r13d, r13d                  # new list
    xor r14d, r14d
1:  cmp r14, qword ptr [r12 + L_N]
    jae 8f
    mov rax, qword ptr [r12 + L_DATA]
    mov r15, qword ptr [rax + r14 * 8]     # RC*
    mov rax, qword ptr [r15 + RC_EXPR]
    mov qword ptr [rsp + X24], rax
    cmp qword ptr [rax + E_OP], OP_STAR
    je 2f
    mov rdi, r13
    mov rsi, r15
    call _list_push
    mov r13, rax
    jmp 7f
2:  mov rax, qword ptr [rbx + SL_FROM]
    test rax, rax
    jz 90f
    mov qword ptr [rsp + X25], rax
    mov qword ptr [rsp + X26], 0    # FROM item
    mov qword ptr [rsp + X28], 0    # matched a t.*
3:  mov rcx, qword ptr [rsp + X26]
    mov rax, qword ptr [rsp + X25]
    cmp rcx, qword ptr [rax + L_N]
    jae 6f
    mov rax, qword ptr [rax + L_DATA]
    mov rax, qword ptr [rax + rcx * 8]     # SRC*
    mov qword ptr [rsp + X27], rax
    mov rcx, qword ptr [rsp + X24]
    mov rdi, qword ptr [rcx + E_TBL]
    mov rsi, qword ptr [rcx + E_TLEN]
    test rdi, rdi
    jz 31f
    mov rdx, qword ptr [rax + SR_ALIAS]
    mov rcx, qword ptr [rax + SR_ALEN]
    call nm_eq
    test rax, rax
    jz 5f
    mov qword ptr [rsp + X28], 1
31: xor r15d, r15d                  # its columns
4:  mov rax, qword ptr [rsp + X27]
    cmp r15, qword ptr [rax + SR_NCOL]
    jae 5f
    mov rcx, qword ptr [rsp + X24]  # * hides USING duplicates, t.* does not
    cmp qword ptr [rcx + E_TBL], 0
    jne 41f
    mov rcx, qword ptr [rax + SR_HIDE]
    cmp byte ptr [rcx + r15], 0
    jne 42f
41: mov rdi, qword ptr [rsp + X25]
    mov rsi, qword ptr [rsp + X27]
    mov rdx, r15
    call star_ambig
    mov rdi, qword ptr [rsp + X27]
    mov rsi, r15
    call col_node
    mov qword ptr [rsp + 40], rax
    mov edi, RC_SIZE
    call _sql_alloc
    mov rcx, qword ptr [rsp + 40]
    mov qword ptr [rax + RC_EXPR], rcx
    mov rsi, rax
    mov rdi, r13
    call _list_push
    mov r13, rax
42: inc r15
    jmp 4b
5:  inc qword ptr [rsp + X26]
    jmp 3b
6:  mov rax, qword ptr [rsp + X24]
    cmp qword ptr [rax + E_TBL], 0
    je 7f
    cmp qword ptr [rsp + X28], 0
    je 91f
7:  inc r14
    jmp 1b
8:  mov qword ptr [rbx + SL_COLS], r13
    LEAVE
90: LA rdi, l_notables
    call _sql_throw
91: LA rdi, l_nosuchtab
    mov rax, qword ptr [rsp + X24]
    mov rsi, qword ptr [rax + E_TBL]
    mov rdx, qword ptr [rax + E_TLEN]
    xor ecx, ecx
    jmp throw_name

# void star_ambig(from, src, col) — `*` expands to main.alias.col: an error
# when another table of the FROM has the same alias and that column
#   rbx from, r12 src, r13 col, r14 / r15 column name, [X24] item index,
#   [X25] other item, [X26] its column + 1
star_ambig:
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    cmp qword ptr [rbx + L_N], 2
    jb 99f
    cmp qword ptr [r12 + SR_KIND], SK_TABLE
    jne 99f
    imul rax, r13, CO_SIZE
    add rax, qword ptr [r12 + SR_COLS]
    mov r14, qword ptr [rax + CO_NAME]
    mov r15, qword ptr [rax + CO_NLEN]
    mov qword ptr [rsp + X24], 0
1:  mov rcx, qword ptr [rsp + X24]
    cmp rcx, qword ptr [rbx + L_N]
    jae 99f
    mov rax, qword ptr [rbx + L_DATA]
    mov rax, qword ptr [rax + rcx * 8]
    mov qword ptr [rsp + X25], rax
    inc qword ptr [rsp + X24]
    cmp rax, r12
    je 1b
    cmp qword ptr [rax + SR_KIND], SK_TABLE
    jne 1b
    mov rdi, qword ptr [rax + SR_ALIAS]
    mov rsi, qword ptr [rax + SR_ALEN]
    mov rdx, qword ptr [r12 + SR_ALIAS]
    mov rcx, qword ptr [r12 + SR_ALEN]
    call nm_eq
    test rax, rax
    jz 1b
    mov qword ptr [rsp + X26], 0
2:  mov rax, qword ptr [rsp + X25]
    mov rcx, qword ptr [rsp + X26]
    cmp rcx, qword ptr [rax + SR_NCOL]
    jae 1b
    imul rdx, rcx, CO_SIZE
    add rdx, qword ptr [rax + SR_COLS]
    inc qword ptr [rsp + X26]
    mov rdi, qword ptr [rdx + CO_NAME]
    mov rsi, qword ptr [rdx + CO_NLEN]
    mov rdx, r14
    mov rcx, r15
    call nm_eq
    test rax, rax
    jz 2b
    mov rax, qword ptr [rsp + X25]  # a USING / NATURAL column: not ambiguous
    mov rax, qword ptr [rax + SR_HIDE]
    mov rcx, qword ptr [rsp + X26]
    cmp byte ptr [rax + rcx - 1], 0
    jne 2b
    mov rdi, qword ptr [r12 + SR_ALIAS]
    mov rsi, qword ptr [r12 + SR_ALEN]
    LA rdx, l_dot
    call tmp_join
    mov rsi, rax                    # rdx = its length
    mov rcx, r14
    mov r8, r15
    LA rdi, l_ambigm
    call msg5
    mov rdi, rax
    call _sql_throw
99: LEAVE

# void resolve_cte(cte) — resolve its SELECT (once); recursive CTEs: the
# initial part first, so the self reference knows its columns
#   rbx cte, r12 sel, r13 initial select(s), r14 WITH
resolve_cte:
    ENTER
    mov rbx, rdi
    cmp qword ptr [rbx + CT_NCOL], 0
    jne 99f
    mov r12, qword ptr [rbx + CT_SEL]
    # recursive: a compound whose rightmost core refers to the CTE itself
    cmp qword ptr [r12 + SL_PRIOR], 0
    je 20f
    mov rax, qword ptr [r12 + SL_OP]
    cmp rax, CO_UNION
    je 1f
    cmp rax, CO_UNIONALL
    jne 20f
1:  mov rdi, r12
    mov rsi, qword ptr [rbx + CT_NAME]
    mov rdx, qword ptr [rbx + CT_NLEN]
    call sel_refs_name
    test rax, rax
    jz 20f
    mov qword ptr [rbx + CT_REC], 1
    mov qword ptr [rbx + CT_RECSEL], r12
    mov r13, qword ptr [r12 + SL_PRIOR]    # the initial select(s)
    mov qword ptr [rbx + CT_INITSEL], r13
    mov qword ptr [rbx + CT_BUSY], 1
    # the initial part: (a chain) resolved as its own select
    mov r14, qword ptr [r12 + SL_WITH]     # WITH of the CTE body applies to both
    mov qword ptr [r13 + SL_WITH], r14
    mov rdi, r13
    xor esi, esi
    call resolve_sel
    mov rdi, rbx
    mov rsi, r13
    call cte_columns
    # the recursive core (its own ORDER BY / LIMIT are the CTE's: resolved
    # there as a simple core)
    mov qword ptr [r12 + SL_PRIOR], 0
    and qword ptr [r12 + SL_FLAGS], (~SLF_RESOLVED)
    mov rdi, r12
    xor esi, esi
    call resolve_sel
    mov qword ptr [r12 + SL_PRIOR], r13
    cmp qword ptr [r12 + SL_AGGS], 0
    jne 90f
    mov qword ptr [rbx + CT_BUSY], 0
    jmp 99f
20: mov qword ptr [rbx + CT_BUSY], 1
    mov rdi, r12
    xor esi, esi
    call resolve_sel
    mov qword ptr [rbx + CT_BUSY], 0
    mov rdi, rbx
    mov rsi, r12
    call cte_columns
99: LEAVE
90: LA rdi, l_recagg
    call _sql_throw

# void cte_columns(cte, sel) — CT_NCOL, CT_NAMES (a CO array)
#   rbx cte, r12 sel, r13 / r14 the column counts, r15 message; a scratch
#   SRC for src_cols_from_sel at [rsp]
cte_columns:
    ENTER SR_SIZE
    mov rbx, rdi
    mov r12, rsi
    mov rax, qword ptr [rbx + CT_COLS]     # a column list: as many as the values
    test rax, rax
    jz 1f
    mov r13, qword ptr [rax + L_N]
    mov r14, qword ptr [r12 + SL_NCOL]
    cmp r13, r14
    je 1f
    LA rdi, l_cten1                 # "table t has N values for M columns"
    mov rsi, qword ptr [rbx + CT_NAME]
    mov rdx, qword ptr [rbx + CT_NLEN]
    LA rcx, l_cten2
    call _sql_msg
    mov r15, rax
    mov rdi, r14
    call _sql_int_text
    mov rsi, rax                    # rdx = its length
    mov rdi, r15
    LA rcx, l_cten3
    call _sql_msg
    mov r15, rax
    mov rdi, r13
    call _sql_int_text
    mov rsi, rax
    mov rdi, r15
    LA rcx, l_cten4
    call _sql_msg
    mov rdi, rax
    call _sql_throw
1:  mov rdi, rsp
    mov rsi, r12
    mov rdx, qword ptr [rbx + CT_COLS]
    call src_cols_from_sel
    mov rax, qword ptr [rsp + SR_NCOL]
    mov qword ptr [rbx + CT_NCOL], rax
    mov rax, qword ptr [rsp + SR_COLS]
    mov qword ptr [rbx + CT_NAMES], rax
    LEAVE

# bool sel_refs_name(sel, ptr, len) — the rightmost core's FROM names it
sel_refs_name:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, qword ptr [rbx + SL_FROM]
    test r14, r14
    jz 8f
    xor r15d, r15d
1:  cmp r15, qword ptr [r14 + L_N]
    jae 8f
    mov rax, qword ptr [r14 + L_DATA]
    mov rax, qword ptr [rax + r15 * 8]
    cmp qword ptr [rax + SR_KIND], SK_TABLE
    jne 2f
    mov rdi, qword ptr [rax + SR_NAME]
    mov rsi, qword ptr [rax + SR_NLEN]
    mov rdx, r12
    mov rcx, r13
    call nm_eq
    test rax, rax
    jnz 9f
2:  inc r15
    jmp 1b
8:  xor eax, eax
9:  LEAVE

# --------------------------------------------------------------------------
#  expressions
# --------------------------------------------------------------------------

# (src, col, status) lookup_col(sel, tbl_ptr, tbl_len, ptr, len) — status 0
# none, 1 found, 2 ambiguous
#   rbx sel, r12 / r13 qualifier, r14 / r15 name, [X24] found src, [X25]
#   found col, [X26] matches, [X27] FROM, [X28] index, [rsp+40] the SRC
lookup_col:
    ENTER 48
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    mov qword ptr [rsp + X24], 0    # found src
    mov qword ptr [rsp + X25], 0    # found col
    mov qword ptr [rsp + X26], 0    # matches
    mov rax, qword ptr [rbx + SL_FROM]
    test rax, rax
    jz 8f
    mov qword ptr [rsp + X27], rax
    mov qword ptr [rsp + X28], 0
1:  mov rax, qword ptr [rsp + X27]
    mov rcx, qword ptr [rsp + X28]
    cmp rcx, qword ptr [rax + L_N]
    jae 8f
    mov rax, qword ptr [rax + L_DATA]
    mov rax, qword ptr [rax + rcx * 8]
    mov qword ptr [rsp + 40], rax   # keep the SRC across calls
    test r12, r12
    jz 2f
    mov rdi, qword ptr [rax + SR_ALIAS]
    mov rsi, qword ptr [rax + SR_ALEN]
    mov rdx, r12
    mov rcx, r13
    call nm_eq
    test rax, rax
    jz 6f
2:  mov rdi, qword ptr [rsp + 40]
    mov rsi, r14
    mov rdx, r15
    call src_col
    test rax, rax
    js 4f
    test r12, r12                   # unqualified: skip USING duplicates
    jnz 3f
    mov rcx, qword ptr [rsp + 40]
    mov rcx, qword ptr [rcx + SR_HIDE]
    cmp byte ptr [rcx + rax], 0
    jne 6f
3:  mov rcx, qword ptr [rsp + 40]
    mov qword ptr [rsp + X24], rcx
    mov qword ptr [rsp + X25], rax
    inc qword ptr [rsp + X26]
    jmp 6f
4:  mov rax, qword ptr [rsp + 40]   # rowid / oid / _rowid_ of a table
    cmp qword ptr [rax + SR_KIND], SK_TABLE
    jne 6f
    mov rcx, qword ptr [rax + SR_TAB]
    test qword ptr [rcx + TB_FLAGS], TBF_WITHOUT_ROWID
    jnz 6f
    mov rdi, r14
    mov rsi, r15
    call is_rowid_name
    test rax, rax
    jz 6f
    mov rax, qword ptr [rsp + 40]
    mov qword ptr [rsp + X24], rax
    mov rcx, qword ptr [rax + SR_TAB]
    mov rcx, qword ptr [rcx + TB_IPK]
    mov qword ptr [rsp + X25], rcx
    inc qword ptr [rsp + X26]
6:  inc qword ptr [rsp + X28]
    jmp 1b
8:  mov rax, qword ptr [rsp + X24]
    mov rdx, qword ptr [rsp + X25]
    xor ecx, ecx
    mov rsi, qword ptr [rsp + X26]
    test rsi, rsi
    jz 9f
    mov ecx, 1
    cmp rsi, 1
    je 9f
    mov ecx, 2
9:  LEAVE

# bool is_rowid_name(ptr, len)
is_rowid_name:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov r12, rsi
    LA rdx, l_rowid
    call nm_eq_cstr
    test rax, rax
    jnz 9f
    mov rdi, rbx
    mov rsi, r12
    LA rdx, l_oid
    call nm_eq_cstr
    test rax, rax
    jnz 9f
    mov rdi, rbx
    mov rsi, r12
    LA rdx, l_rowid2
    call nm_eq_cstr
9:  add rsp, 8
    pop r12
    pop rbx
    ret

# void bind_col(node, src, col, outer) — leaf (rax); make node an OP_COL
bind_col:
    mov rax, qword ptr [rdi + E_FLAGS]
    and rax, (~EF_DQS)
    test rcx, rcx
    jz 1f
    or rax, EF_OUTER
1:  test rdx, rdx
    jns 2f
    or rax, EF_ROWID
2:  mov qword ptr [rdi + E_FLAGS], rax
    mov qword ptr [rdi + E_OP], OP_COL
    mov qword ptr [rdi + E_V], rsi
    mov qword ptr [rdi + E_V + 8], rdx
    ret

# void resolve_id(node, sel, flags)
#   rbx node, r12 sel, r13 flags, r14 scope being searched (x22) then the
#   TRUE / FALSE value (x24), r15 depth (x23; 0 = this core)
resolve_id:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, r12                    # scope being searched
    xor r15d, r15d                  # depth (0 = this core)
1:  test r14, r14
    jz 20f
    mov rdi, r14
    mov rsi, qword ptr [rbx + E_TBL]
    mov rdx, qword ptr [rbx + E_TLEN]
    mov rcx, qword ptr [rbx + E_NAME]
    mov r8, qword ptr [rbx + E_NLEN]
    call lookup_col
    cmp rcx, 2
    je 90f
    cmp rcx, 1
    je 10f
    # a result-column alias (this core only, unqualified)
    test r15, r15
    jnz 5f
    test r13, RF_ALIAS
    jz 5f
    cmp qword ptr [rbx + E_TBL], 0
    jne 5f
    mov rdi, r12
    mov rsi, qword ptr [rbx + E_NAME]
    mov rdx, qword ptr [rbx + E_NLEN]
    call find_alias_only
    test rax, rax
    js 5f
    mov rcx, qword ptr [r12 + SL_COLS]
    mov rcx, qword ptr [rcx + L_DATA]
    mov rcx, qword ptr [rcx + rax * 8]
    mov rsi, qword ptr [rcx + RC_EXPR]
    mov rdi, rbx                    # copy the expression into this node
    mov edx, E_SIZE
    call _mem_copy
    or qword ptr [rbx + E_FLAGS], EF_ALIAS
    LEAVE
5:  mov r14, qword ptr [r14 + SL_OUTER]
    inc r15
    jmp 1b
10: mov rdi, rbx                    # rax src, rdx col
    mov rsi, rax
    mov rcx, r15
    call bind_col
    test r15, r15                   # correlated: mark the cores in between
    jz 99f
    mov rax, r12
11: cmp rax, r14
    je 99f
    or qword ptr [rax + SL_FLAGS], SLF_CORREL
    mov rax, qword ptr [rax + SL_OUTER]
    test rax, rax
    jnz 11b
    jmp 99f
20: # not a column: "x" as a string, TRUE / FALSE
    test qword ptr [rbx + E_FLAGS], EF_DQS
    jz 21f
    mov qword ptr [rbx + E_OP], OP_LIT
    mov qword ptr [rbx + E_V], V_STR
    mov rax, qword ptr [rbx + E_NAME]
    mov qword ptr [rbx + E_V + 8], rax
    mov rax, qword ptr [rbx + E_NLEN]
    mov qword ptr [rbx + E_V + 16], rax
    mov qword ptr [rbx + E_FLAGS], 0
    jmp 99f
21: cmp qword ptr [rbx + E_TBL], 0
    jne 30f
    mov rdi, qword ptr [rbx + E_NAME]
    mov rsi, qword ptr [rbx + E_NLEN]
    LA rdx, l_true
    call nm_eq_cstr
    mov r14d, 1
    test rax, rax
    jnz 22f
    mov rdi, qword ptr [rbx + E_NAME]
    mov rsi, qword ptr [rbx + E_NLEN]
    LA rdx, l_false
    call nm_eq_cstr
    xor r14d, r14d
    test rax, rax
    jz 30f
22: mov qword ptr [rbx + E_OP], OP_LIT
    mov qword ptr [rbx + E_V], V_INT
    mov qword ptr [rbx + E_V + 8], r14
    jmp 99f
30: cmp qword ptr [rbx + E_TBL], 0  # no such column: [t.]x
    je 31f
    mov rdi, qword ptr [rbx + E_TBL]
    mov rsi, qword ptr [rbx + E_TLEN]
    LA rdx, l_dot
    call tmp_join                   # "t." + name
    mov rsi, rax                    # rdx = its length
    mov rcx, qword ptr [rbx + E_NAME]
    mov r8, qword ptr [rbx + E_NLEN]
    LA rdi, l_nosuchcol
    call msg5
    mov rdi, rax
    call _sql_throw
31: LA rdi, l_nosuchcol
    mov rsi, qword ptr [rbx + E_NAME]
    mov rdx, qword ptr [rbx + E_NLEN]
    xor ecx, ecx
    jmp throw_name
90: cmp qword ptr [rbx + E_TBL], 0
    je 91f
    mov rdi, qword ptr [rbx + E_TBL]       # t.col
    mov rsi, qword ptr [rbx + E_TLEN]
    LA rdx, l_dot
    call tmp_join
    mov rsi, rax
    mov rcx, qword ptr [rbx + E_NAME]
    mov r8, qword ptr [rbx + E_NLEN]
    LA rdi, l_ambig
    call msg5
    mov rdi, rax
    call _sql_throw
91: LA rdi, l_ambig
    mov rsi, qword ptr [rbx + E_NAME]
    mov rdx, qword ptr [rbx + E_NLEN]
    xor ecx, ecx
    jmp throw_name
99: LEAVE

# (ptr, len) tmp_join(ptr, len, suffix_cstr)
#   rbx the joined text (the arm version keeps it in x9 across _str_len)
tmp_join:
    push rbx
    mov rcx, rdx
    mov rdx, rsi
    mov rsi, rdi
    LA rdi, l_empty
    call _sql_msg
    mov rbx, rax
    mov rdi, rax
    call _str_len
    mov rdx, rax
    mov rax, rbx
    pop rbx
    ret

# cstr msg5(prefix, p1, l1, p2, l2) — prefix + slice + slice
msg5:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rcx
    mov r12, r8
    xor ecx, ecx
    call _sql_msg
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r12
    xor ecx, ecx
    call _sql_msg
    add rsp, 8
    pop r12
    pop rbx
    ret

# void resolve_list(list, sel, flags)
resolve_list:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    test rbx, rbx
    jz 9f
    xor r14d, r14d
1:  cmp r14, qword ptr [rbx + L_N]
    jae 9f
    mov rax, qword ptr [rbx + L_DATA]
    mov rdi, qword ptr [rax + r14 * 8]
    mov rsi, r12
    mov rdx, r13
    call resolve_expr
    inc r14
    jmp 1b
9:  LEAVE

# void resolve_order_list(list of OT*, sel, flags)
resolve_order_list:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    test rbx, rbx
    jz 9f
    xor r14d, r14d
1:  cmp r14, qword ptr [rbx + L_N]
    jae 9f
    mov rax, qword ptr [rbx + L_DATA]
    mov rax, qword ptr [rax + r14 * 8]
    mov rdi, qword ptr [rax + OT_EXPR]
    mov rsi, r12
    mov rdx, r13
    call resolve_expr
    inc r14
    jmp 1b
9:  LEAVE

# void resolve_expr(node, sel, flags)
#   rbx node (x19), r12 sel (x20), r13 flags (x21), r14 op (x22) then the
#   AG* / WN* (x24 / x26), r15 SF* / window kind / saved _rv_inagg (x23);
#   the window built-in's min / max args (x24 / x25) stay in rdx / rcx (no
#   call in between). No locals: this recurses over expression trees.
resolve_expr:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    test rbx, rbx
    jz 99f
    mov r14, qword ptr [rbx + E_OP]
    cmp r14, OP_COL                 # already bound (USING, *, aliases)
    je 99f
    cmp r14, OP_LIT
    je 99f
    cmp r14, OP_PARAM
    je 99f
    cmp r14, OP_ID
    jne 1f
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call resolve_id
    jmp 99f
1:  cmp r14, OP_EQ                  # a row-value comparison: rewritten
    jb 5f
    cmp r14, OP_IS
    ja 5f
    mov rdi, rbx
    call vec_rewrite
    mov r14, qword ptr [rbx + E_OP]
5:  cmp r14, OP_SUBQ
    je 2f
    cmp r14, OP_EXISTS
    je 2f
    cmp r14, OP_INSEL
    jne 3f
    mov rdi, qword ptr [rbx + E_L]
    mov rsi, r12
    mov rdx, r13
    call resolve_expr
2:  mov rdi, qword ptr [rbx + E_AUX]       # a subquery: this core is its outer
    mov rsi, r12
    LDQ r15, SQT_RV_INAGG
    xor eax, eax
    STQ rax, SQT_RV_INAGG, r11
    call resolve_sel
    STQ r15, SQT_RV_INAGG, r11
    jmp 99f
3:  cmp r14, OP_FUNC
    je 50f
4:  mov rdi, qword ptr [rbx + E_L]
    mov rsi, r12
    mov rdx, r13
    call resolve_expr
    mov rdi, qword ptr [rbx + E_R]
    mov rsi, r12
    mov rdx, r13
    call resolve_expr
    mov rdi, qword ptr [rbx + E_X]
    mov rsi, r12
    mov rdx, r13
    call resolve_expr
    mov rdi, qword ptr [rbx + E_LIST]
    mov rsi, r12
    mov rdx, r13
    call resolve_list
    jmp 99f

50: # a function call
    mov rdi, qword ptr [rbx + E_NAME]
    mov rsi, qword ptr [rbx + E_NLEN]
    call win_builtin
    test rax, rax
    jz 60f
    mov r15, rax                    # window-only built-in (rdx min, rcx max)
    cmp qword ptr [rbx + E_R], 0
    je 91f                          # needs OVER
    test r13, RF_WIN
    jz 91f
    mov rsi, qword ptr [rbx + E_LIST]
    mov rsi, qword ptr [rsi + L_N]
    cmp rsi, rdx
    jb 92f
    cmp rsi, rcx
    ja 92f
    mov edi, WN_SIZE
    call _sql_alloc
    mov r14, rax
    mov qword ptr [r14 + WN_KIND], r15
    jmp 70f
60: mov rdi, qword ptr [rbx + E_NAME]
    mov rsi, qword ptr [rbx + E_NLEN]
    mov rdx, qword ptr [rbx + E_LIST]
    mov rdx, qword ptr [rdx + L_N]
    test qword ptr [rbx + E_FLAGS], EF_STAR    # count(*) is count()
    jz 61f
    xor edx, edx
61: call _sql_func_find
    cmp rdx, 2
    je 93f
    cmp rdx, 1
    je 92f
    mov r15, rax                    # SF*
    mov qword ptr [rbx + E_AUX], r15
    test qword ptr [r15 + SF_FLAGS], SFF_AGG
    jnz 65f
    # scalar
    cmp qword ptr [rbx + E_R], 0
    jne 911f                        # OVER on a scalar
    cmp qword ptr [rbx + E_X], 0
    jne 94f                         # FILTER on a scalar
    jmp 4b                          # args (E_LIST); E_R/E_X are 0
65: # aggregate
    test qword ptr [rbx + E_FLAGS], EF_DISTINCT
    jz 66f
    mov rax, qword ptr [rbx + E_LIST]
    cmp qword ptr [rax + L_N], 1
    jne 95f
66: cmp qword ptr [rbx + E_R], 0
    jne 68f
    # a plain aggregate
    test r13, RF_AGG
    jz 96f
    LDQ rax, SQT_RV_INAGG
    test rax, rax
    jnz 97f
    mov edi, AG_SIZE
    call _sql_alloc
    mov r14, rax
    mov qword ptr [r14 + AG_NODE], rbx
    mov qword ptr [r14 + AG_SF], r15
    mov rax, qword ptr [rbx + E_LIST]
    mov rax, qword ptr [rax + L_N]
    mov qword ptr [r14 + AG_ARGC], rax
    mov rax, qword ptr [rbx + E_TBL]       # ORDER BY inside the call
    mov qword ptr [r14 + AG_ORDER], rax
    mov qword ptr [rbx + E_AUX2], r14
    mov qword ptr [rbx + E_OP], OP_AGG
    mov rdi, qword ptr [r12 + SL_AGGS]
    mov rsi, r14
    call _list_push
    mov qword ptr [r12 + SL_AGGS], rax
    mov eax, 1
    STQ rax, SQT_RV_INAGG, rdx
    mov rdi, qword ptr [rbx + E_LIST]
    mov rsi, r12
    mov rdx, r13
    call resolve_list
    mov rdi, qword ptr [rbx + E_X]
    mov rsi, r12
    mov rdx, r13
    call resolve_expr
    mov rdi, qword ptr [r14 + AG_ORDER]
    mov rsi, r12
    mov rdx, r13
    call resolve_order_list
    xor eax, eax
    STQ rax, SQT_RV_INAGG, r11
    jmp 99f
68: test r13, RF_WIN                # an aggregate with OVER
    jz 91f
    mov edi, WN_SIZE
    call _sql_alloc
    mov r14, rax
    mov edi, AG_SIZE
    call _sql_alloc
    mov qword ptr [r14 + WN_AG], rax
    mov qword ptr [rax + AG_NODE], rbx
    mov qword ptr [rax + AG_SF], r15
    mov rcx, qword ptr [rbx + E_LIST]
    mov rcx, qword ptr [rcx + L_N]
    mov qword ptr [rax + AG_ARGC], rcx
70: # a window call: E_AUX2 = WN*
    mov qword ptr [r14 + WN_NODE], rbx
    mov qword ptr [rbx + E_AUX2], r14
    mov qword ptr [rbx + E_OP], OP_WIN
    mov rdi, qword ptr [rbx + E_R]  # the window definition (named base)
    mov rsi, r12
    call window_def
    mov qword ptr [r14 + WN_DEF], rax
    mov rdi, qword ptr [r12 + SL_WINS]
    mov rsi, r14
    call _list_push
    mov qword ptr [r12 + SL_WINS], rax
    mov rdi, qword ptr [rbx + E_LIST]      # arguments, FILTER: no windows inside
    mov rsi, r12
    mov rdx, r13
    and rdx, (~RF_WIN)
    call resolve_list
    mov rdi, qword ptr [rbx + E_X]
    mov rsi, r12
    mov rdx, r13
    and rdx, (~RF_WIN)
    call resolve_expr
    jmp 99f
91: LA rdi, l_miswin
    jmp 98f
911: LA rdi, l_empty
    mov rsi, qword ptr [rbx + E_NAME]
    mov rdx, qword ptr [rbx + E_NLEN]
    LA rcx, l_notwin
    jmp throw_name
92: LA rdi, l_wrongargs
    mov rsi, qword ptr [rbx + E_NAME]
    mov rdx, qword ptr [rbx + E_NLEN]
    LA rcx, l_parens
    jmp throw_name
93: mov rdi, qword ptr [rbx + E_NAME]      # match(x, y): SQLite's overloadable stub
    mov rsi, qword ptr [rbx + E_NLEN]
    LA rdx, l_matchfn
    mov ecx, 5
    call nm_eq
    test rax, rax
    jz 931f
    mov rax, qword ptr [rbx + E_LIST]
    cmp qword ptr [rax + L_N], 2
    jne 931f
    LA rdi, l_matchctx
    call _sql_throw
931: LA rdi, l_nosuchfn
    mov rsi, qword ptr [rbx + E_NAME]
    mov rdx, qword ptr [rbx + E_NLEN]
    xor ecx, ecx
    jmp throw_name
94: LA rdi, l_filter
    jmp 98f
95: LA rdi, l_distinct1
    call _sql_throw
96: test r13, RF_GROUPBY
    jz 961f
    LA rdi, l_aggroup
    call _sql_throw
961: LA rdi, l_misagg               # ORDER BY of a non-aggregate query
    test r13, RF_OBNA
    jnz 98f
97: LA rdi, l_misaggfn
98: mov rsi, qword ptr [rbx + E_NAME]
    mov rdx, qword ptr [rbx + E_NLEN]
    LA rcx, l_parens
    jmp throw_name
99: LEAVE

# WD* window_def(wd, sel) — a reference to a named window, or a spec with
# a base: merged into a resolved definition
#   rbx wd, r12 sel, r13 WINDOW list then the merged WD (x21 / x24),
#   r14 index, r15 the named window (x23)
window_def:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    cmp qword ptr [rbx + WD_BASE], 0
    je 50f
    # find the named window
    mov r13, qword ptr [r12 + SL_WINDOWS]
    test r13, r13
    jz 90f
    xor r14d, r14d
1:  cmp r14, qword ptr [r13 + L_N]
    jae 90f
    mov rax, qword ptr [r13 + L_DATA]
    mov r15, qword ptr [rax + r14 * 8]
    mov rdi, qword ptr [r15 + WD_NAME]
    mov rsi, qword ptr [r15 + WD_NLEN]
    mov rdx, qword ptr [rbx + WD_BASE]
    mov rcx, qword ptr [rbx + WD_BLEN]
    call nm_eq
    test rax, rax
    jnz 2f
    inc r14
    jmp 1b
2:  cmp qword ptr [rbx + WD_FTYPE], -1     # OVER name: the window itself
    jne 3f
    mov rbx, r15
    jmp 50f
3:  LA rdi, l_ovpart                # (base ...): what it may not override
    cmp qword ptr [rbx + WD_PART], 0
    jne 39f
    LA rdi, l_ovorder
    cmp qword ptr [rbx + WD_ORDER], 0
    je 31f
    cmp qword ptr [r15 + WD_ORDER], 0
    jne 39f
31: LA rdi, l_ovframe
    cmp qword ptr [r15 + WD_FTYPE], 0
    je 32f
39: mov rsi, qword ptr [rbx + WD_BASE]
    mov rdx, qword ptr [rbx + WD_BLEN]
    xor ecx, ecx
    jmp throw_name
32: mov edi, WD_SIZE                # partition from the base
    call _sql_alloc
    mov r13, rax
    mov rdi, rax
    mov rsi, rbx
    mov edx, WD_SIZE
    call _mem_copy
    mov rax, qword ptr [r15 + WD_PART]
    mov qword ptr [r13 + WD_PART], rax
    cmp qword ptr [r13 + WD_ORDER], 0
    jne 4f
    mov rax, qword ptr [r15 + WD_ORDER]
    mov qword ptr [r13 + WD_ORDER], rax
4:  cmp qword ptr [r13 + WD_FTYPE], 0
    jne 5f
    mov rax, qword ptr [r15 + WD_FTYPE]
    mov qword ptr [r13 + WD_FTYPE], rax
    mov rax, qword ptr [r15 + WD_STYPE]
    mov qword ptr [r13 + WD_STYPE], rax
    mov rax, qword ptr [r15 + WD_SEXPR]
    mov qword ptr [r13 + WD_SEXPR], rax
    mov rax, qword ptr [r15 + WD_ETYPE]
    mov qword ptr [r13 + WD_ETYPE], rax
    mov rax, qword ptr [r15 + WD_EEXPR]
    mov qword ptr [r13 + WD_EEXPR], rax
    mov rax, qword ptr [r15 + WD_EXCL]
    mov qword ptr [r13 + WD_EXCL], rax
5:  mov rbx, r13
50: # resolve the definition's expressions (once)
    mov rdi, qword ptr [rbx + WD_PART]     # (aggregates allowed: an aggregate query)
    mov rsi, r12
    mov edx, RF_AGG
    call resolve_list
    mov rdi, qword ptr [rbx + WD_ORDER]
    mov rsi, r12
    mov edx, RF_AGG
    call resolve_order_list
    mov rdi, qword ptr [rbx + WD_SEXPR]
    mov rsi, r12
    xor edx, edx
    call resolve_expr
    mov rdi, qword ptr [rbx + WD_EEXPR]
    mov rsi, r12
    xor edx, edx
    call resolve_expr
    mov rax, rbx
    LEAVE
90: LA rdi, l_nowin
    mov rsi, qword ptr [rbx + WD_BASE]
    mov rdx, qword ptr [rbx + WD_BLEN]
    xor ecx, ecx
    jmp throw_name
