# ============================================================================
#  SQL schema statements (x86-64 port of Ddl.arm64.s) — D4 part B: CREATE
#  TABLE / INDEX / VIEW / TRIGGER, DROP, ALTER TABLE. The sqlite_schema rows
#  hold the statement text exactly as SQLite stores it; b-trees come from
#  _bt_create_table. Each statement bumps the schema cookie once and resets
#  the resolver.
#  Contract: framework/View/ENGINE.md, "SQL engine — writes".
#
#    void _sqlw_ddl(ws)
#    LIST _dd_rows(wt)          every row of a table (copied), b-tree order
#    SE*  _dd_find(ptr, len)    sqlite_schema entry by name | 0
#
#  Register mapping: x19..x23 → rbx, r12..r15; arm callee-saved registers
#  beyond those live in ENTER locals (noted per function).
# ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"
.include "sqlthread.inc"

# sqlite_schema row slots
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
l_q:         .asciz "\""
l_comma:     .asciz ", "
l_lp:        .asciz "("
l_nl2:       .asciz "\n  "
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

# pager pg() — leaf; the pager in rax and also in rdi (it is always the
# next call's first argument, as x0 is on arm64)
pg:
    LDQ rax, SQT_DB
    mov rax, qword ptr [rax + DB_PAGER]
    mov rdi, rax
    ret

# ok(err) — leaf unless err (then _dw_bt_ok, which throws)
ok:
    test rdi, rdi
    jnz 1f
    ret
1:  jmp _dw_bt_ok

# cstr cat(prefix, ptr, len)
cat:
    xor ecx, ecx
    jmp _sql_msg

# noreturn thr(prefix, ptr, len, suffix)
thr:
    push rbp
    mov rbp, rsp
    call _sql_msg
    mov rdi, rax
    call _sql_throw

# bool reserved(ptr, len) — "sqlite_" prefix (case-insensitive); leaf,
# clobbers rax, rcx, rdx, r8
reserved:
    cmp rsi, 7
    jb 8f
    LA rdx, l_sqlite_
    xor ecx, ecx
1:  cmp rcx, 6
    jae 7f
    movzx eax, byte ptr [rdi + rcx]
    movzx r8d, byte ptr [rdx + rcx]
    or eax, 0x20
    cmp eax, r8d
    jne 8f
    inc rcx
    jmp 1b
7:  cmp byte ptr [rdi + 6], '_'
    je 9f
8:  xor eax, eax
    ret
9:  mov eax, 1
    ret

# SE* _dd_find(ptr, len)
#   rbx ptr, r12 len, r13 schema
FN _dd_find
    ENTER
    mov rbx, rdi
    mov r12, rsi
    call pg
    call _schema_get
    mov r13, rax
    mov rdi, rdx
    call ok
    mov rdi, r13
    mov rsi, rbx
    mov rdx, r12
    call _schema_find
    LEAVE

# SE* se_at(i) — the i-th schema entry | 0
#   rbx i, r12 schema
se_at:
    ENTER
    mov rbx, rdi
    call pg
    call _schema_get
    mov r12, rax
    mov rdi, rdx
    call ok
    xor eax, eax
    cmp rbx, qword ptr [r12 + SCH_COUNT]
    jae 9f
    imul rax, rbx, SE_SIZE
    add rax, qword ptr [r12 + SCH_ENTRIES]
9:  LEAVE

# WT* schema_wt()
schema_wt:
    push rbp
    mov rbp, rsp
    LA rdi, l_schema
    mov esi, 13
    call _sql_find_table
    mov rdi, rax
    call _dw_wt
    pop rbp
    ret

# void set_text(row, i, ptr, len) — leaf; ptr 0 = NULL. Preserves rdi;
# clobbers rax, rsi, r8
set_text:
    imul rsi, rsi, SLOT_SIZE
    add rsi, rdi
    xor eax, eax
    mov r8d, V_STR
    test rdx, rdx
    cmovnz rax, r8
    mov qword ptr [rsi], rax
    mov qword ptr [rsi + 8], rdx
    mov qword ptr [rsi + 16], rcx
    ret

# void set_int(row, i, v) — leaf; preserves rdi, clobbers rsi
set_int:
    imul rsi, rsi, SLOT_SIZE
    add rsi, rdi
    mov qword ptr [rsi], V_INT
    mov qword ptr [rsi + 8], rdx
    mov qword ptr [rsi + 16], 0
    ret

# slots* sch_row(type_cstr, name, nlen, root) — a new schema row (tbl_name =
# name, sql NULL)
#   rbx type, r12 name, r13 nlen, r14 root, r15 row
sch_row:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov edi, 6
    call _dw_row
    mov r15, rax
    mov rdi, rbx
    call _str_len
    mov rcx, rax
    mov rdx, rbx
    mov rdi, r15
    mov esi, SC_TYPE
    call set_text
    mov rdi, r15
    mov esi, SC_NAME
    mov rdx, r12
    mov rcx, r13
    call set_text
    mov rdi, r15
    mov esi, SC_TBL
    mov rdx, r12
    mov rcx, r13
    call set_text
    mov rdi, r15
    mov esi, SC_ROOT
    mov rdx, r14
    call set_int
    mov rax, r15
    LEAVE

# void sch_put(row) — insert with a new rowid (row[5] NULL) or replace
#   rbx row, r12 wt
sch_put:
    ENTER
    mov rbx, rdi
    call schema_wt
    mov r12, rax
    cmp qword ptr [rbx + SLOT_SIZE * SC_ROWID], 0
    jne 1f
    mov rdi, r12
    call _dw_new_rowid
    mov rdx, rax
    mov rdi, rbx
    mov esi, SC_ROWID
    call set_int
1:  mov rdi, r12
    mov rsi, rbx
    call _dw_raw_insert
    LEAVE

# slots* se_row(se) — the schema row of an entry (for rewriting)
#   rbx se, r12 row
se_row:
    ENTER
    mov rbx, rdi
    mov edi, 6
    call _dw_row
    mov r12, rax
    mov rdi, r12
    mov esi, SC_TYPE
    mov rdx, qword ptr [rbx + SE_TYPE]
    mov rcx, qword ptr [rbx + SE_TYPE + 8]
    call set_text
    mov rdi, r12
    mov esi, SC_NAME
    mov rdx, qword ptr [rbx + SE_NAME]
    mov rcx, qword ptr [rbx + SE_NAME + 8]
    call set_text
    mov rdi, r12
    mov esi, SC_TBL
    mov rdx, qword ptr [rbx + SE_TBL]
    mov rcx, qword ptr [rbx + SE_TBL + 8]
    call set_text
    mov rdi, r12
    mov esi, SC_ROOT
    mov rdx, qword ptr [rbx + SE_ROOT]
    call set_int
    mov rdi, r12
    mov esi, SC_SQL
    mov rdx, qword ptr [rbx + SE_SQL]
    mov rcx, qword ptr [rbx + SE_SQL + 8]
    call set_text
    mov rdi, r12
    mov esi, SC_ROWID
    mov rdx, qword ptr [rbx + SE_ROWID]
    call set_int
    mov rax, r12
    LEAVE

# void sch_del(se) — delete its schema row
#   rbx row
sch_del:
    ENTER
    call se_row
    mov rbx, rax
    call schema_wt
    mov rdi, rax
    mov rsi, rbx
    call _dw_raw_delete
    LEAVE

# void ddl_done() — once per statement: schema cookie, caches
ddl_done:
    push rbp
    mov rbp, rsp
    call pg
    call _pager_bump_schema_cookie
    mov rdi, rax
    call ok
    LDQ rdi, SQT_DB
    call _sql_resolve_reset
    SQLT r11
    mov qword ptr [r11 + SQT_DW_WTS], 0
    pop rbp
    ret

# LIST _dd_rows(wt) — every row (ncol + 1 slots, copied)
#   rbx wt, r12 LIST, r13 TB then the slot index (x21 / x24), r14 eof,
#   r15 row
FN _dd_rows
    ENTER
    mov rbx, rdi
    xor r12d, r12d
    mov r13, qword ptr [rbx + WT_TB]
    call pg
    mov rsi, rax
    mov rdi, qword ptr [rbx + WT_CUR]
    mov rdx, qword ptr [r13 + TB_ROOT]
    mov ecx, BT_TABLE
    mov eax, BT_INDEX
    test qword ptr [r13 + TB_FLAGS], TBF_WITHOUT_ROWID
    cmovnz rcx, rax
    call _bt_cursor_init
    mov rdi, qword ptr [rbx + WT_CUR]
    call _bt_first
    mov r14, rdx
    mov rdi, rax
    call ok
1:  test r14, r14
    jnz 9f
    mov rdi, qword ptr [rbx + WT_NCOL]
    inc rdi
    call _dw_row
    mov r15, rax
    mov rdi, rbx
    mov rsi, r15
    call _dw_cur_row
    xor r13d, r13d
2:  cmp r13, qword ptr [rbx + WT_NCOL]
    ja 3f
    imul rdi, r13, SLOT_SIZE
    add rdi, r15
    call _sql_persist
    inc r13
    jmp 2b
3:  mov rdi, r12
    mov rsi, r15
    call _list_push
    mov r12, rax
    mov rdi, qword ptr [rbx + WT_CUR]
    call _bt_next
    mov r14, rdx
    mov rdi, rax
    call ok
    jmp 1b
9:  mov rax, r12
    LEAVE

# --------------------------------------------------------------------------
#  dispatch
# --------------------------------------------------------------------------

# void _sqlw_ddl(ws) — rdi stays ws for the handler
FN _sqlw_ddl
    ENTER
    mov rbx, rdi
    mov rax, qword ptr [rbx + WS_KIND]
    cmp rax, WSK_CTABLE
    je 10f
    cmp rax, WSK_CINDEX
    je 11f
    cmp rax, WSK_CVIEW
    je 12f
    cmp rax, WSK_CTRIGGER
    je 13f
    cmp rax, WSK_DTABLE
    je 20f
    cmp rax, WSK_DINDEX
    je 21f
    cmp rax, WSK_DVIEW
    je 20f
    cmp rax, WSK_DTRIGGER
    je 23f
    cmp rax, WSK_RENAME
    je 30f
    cmp rax, WSK_RENCOL
    je 31f
    cmp rax, WSK_ADDCOL
    je 32f
    cmp rax, WSK_DROPCOL
    je 33f
    LEAVE
10: call create_table
    LEAVE
11: call create_index
    LEAVE
12: call create_view
    LEAVE
13: call create_trigger
    LEAVE
20: call drop_table
    LEAVE
21: call drop_index
    LEAVE
23: call drop_trigger
    LEAVE
30: call _dd_rename
    LEAVE
31: call _dd_rename_col
    LEAVE
32: call _dd_add_col
    LEAVE
33: call _dd_drop_col
    LEAVE

# bool name_taken(ws, kind_is_index) — an object with WS_NAME exists:
# IF NOT EXISTS → 1 (nothing to do); else the error SQLite gives
#   rbx ws, r12 kind_is_index, r13 entry
name_taken:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov rdi, qword ptr [rbx + WS_NAME]
    mov rsi, qword ptr [rbx + WS_NAME + 8]
    call reserved
    test rax, rax
    jz 1f
    mov rsi, qword ptr [rbx + WS_NAME]
    mov rdx, qword ptr [rbx + WS_NAME + 8]
    LA rdi, l_reserved
    xor ecx, ecx
    call thr
1:  mov rdi, qword ptr [rbx + WS_NAME]
    mov rsi, qword ptr [rbx + WS_NAME + 8]
    call _dd_find
    test rax, rax
    jz 9f
    mov r13, rax
    mov rax, qword ptr [r13 + SE_KIND]  # the same kind: "<type> x already exists"
    cmp rax, SEK_TRIGGER                # (triggers: a name space of their own)
    je 9f
    xor ecx, ecx
    cmp rax, SEK_INDEX
    sete cl
    cmp rcx, r12
    jne 5f
    test qword ptr [rbx + WS_FLAGS], WSF_IFEXISTS
    jnz 8f
3:  mov rsi, qword ptr [r13 + SE_TYPE]
    mov rdx, qword ptr [r13 + SE_TYPE + 8]
    LA rdi, l_empty
    LA rcx, l_sp
    call _sql_msg
    mov rdi, rax
    mov rsi, qword ptr [rbx + WS_NAME]
    mov rdx, qword ptr [rbx + WS_NAME + 8]
    LA rcx, l_exists
    call thr
5:  test r12, r12                       # a table / index clash (even with
    jnz 6f                              # IF NOT EXISTS)
    LA rdi, l_isidx
    mov rsi, qword ptr [rbx + WS_NAME]
    mov rdx, qword ptr [rbx + WS_NAME + 8]
    xor ecx, ecx
    call thr
6:  LA rdi, l_istab
    mov rsi, qword ptr [rbx + WS_NAME]
    mov rdx, qword ptr [rbx + WS_NAME + 8]
    xor ecx, ecx
    call thr
8:  mov eax, 1
    LEAVE
9:  xor eax, eax
    LEAVE

# --------------------------------------------------------------------------
#  CREATE TABLE
# --------------------------------------------------------------------------

# void check_table(tb) — the errors SQLite's parser gives
#   rbx tb, r12 i, r13 j / column, r14 pk count / type walk
check_table:
    ENTER
    mov rbx, rdi
    mov r12d, 1                         # duplicate column names
1:  cmp r12, qword ptr [rbx + TB_NCOL]
    jae 4f
    xor r13d, r13d
2:  cmp r13, r12
    jae 3f
    mov rax, qword ptr [rbx + TB_COLS]
    imul r8, r12, CO_SIZE
    add r8, rax
    imul r9, r13, CO_SIZE
    add r9, rax
    mov rdi, qword ptr [r8 + CO_NAME]
    mov rsi, qword ptr [r8 + CO_NAME + 8]
    mov rdx, qword ptr [r9 + CO_NAME]
    mov rcx, qword ptr [r9 + CO_NAME + 8]
    call _sqlw_name_eq
    test rax, rax
    jnz 90f
    inc r13
    jmp 2b
3:  inc r12
    jmp 1b
4:  mov r13, qword ptr [rbx + TB_UNIQ]  # primary keys
    xor r14d, r14d
    test r13, r13
    jz 6f
    xor r12d, r12d
5:  cmp r12, qword ptr [r13 + L_N]
    jae 6f
    mov rax, qword ptr [r13 + L_DATA]
    mov rax, qword ptr [rax + r12 * 8]
    inc r12
    mov rdi, qword ptr [rax]
    LSTR rsi, "pk"
    call _str_cmp_eq
    add r14, rax
    jmp 5b
6:  cmp r14, 1
    ja 91f
    mov rax, qword ptr [rbx + TB_FLAGS]
    test rax, TBF_AUTOINC
    jz 7f
    cmp qword ptr [rbx + TB_IPK], 0
    jl 92f
    test rax, TBF_WITHOUT_ROWID
    jnz 92f
7:  test qword ptr [rbx + TB_FLAGS], TBF_WITHOUT_ROWID
    jz 8f
    test r14, r14
    jz 93f
8:  test qword ptr [rbx + TB_FLAGS], TBF_STRICT  # STRICT: INT INTEGER REAL TEXT BLOB ANY
    jz 89f
    xor r12d, r12d
81: cmp r12, qword ptr [rbx + TB_NCOL]
    jae 89f
    imul r13, r12, CO_SIZE
    add r13, qword ptr [rbx + TB_COLS]
    inc r12
    cmp qword ptr [r13 + CO_TYPE + 8], 0
    je 94f
    LA r14, l_types
82: cmp byte ptr [r14], 0
    je 95f
    mov rdi, qword ptr [r13 + CO_TYPE]
    mov rsi, qword ptr [r13 + CO_TYPE + 8]
    mov rdx, r14
    call _sqlw_name_eq_cstr
    test rax, rax
    jnz 81b
    mov rdi, r14
    call _str_len
    lea r14, [r14 + rax + 1]
    jmp 82b
89: LEAVE
94: mov rsi, qword ptr [rbx + TB_NAME]
    mov rdx, qword ptr [rbx + TB_NAME + 8]
    LA rdi, l_missdt
    LA rcx, l_dot
    call _sql_msg
    mov rdi, rax
    mov rsi, qword ptr [r13 + CO_NAME]
    mov rdx, qword ptr [r13 + CO_NAME + 8]
    xor ecx, ecx
    call thr
95: mov rsi, qword ptr [rbx + TB_NAME]
    mov rdx, qword ptr [rbx + TB_NAME + 8]
    LA rdi, l_unkdt
    LA rcx, l_dot
    call _sql_msg
    mov rdi, rax
    mov rsi, qword ptr [r13 + CO_NAME]
    mov rdx, qword ptr [r13 + CO_NAME + 8]
    LA rcx, l_colq
    call _sql_msg
    mov rdi, rax
    mov rsi, qword ptr [r13 + CO_TYPE]
    mov rdx, qword ptr [r13 + CO_TYPE + 8]
    LA rcx, l_q
    call thr
90: imul rax, r12, CO_SIZE
    add rax, qword ptr [rbx + TB_COLS]
    mov rsi, qword ptr [rax + CO_NAME]
    mov rdx, qword ptr [rax + CO_NAME + 8]
    LA rdi, l_dupcol
    xor ecx, ecx
    call thr
91: mov rsi, qword ptr [rbx + TB_NAME]
    mov rdx, qword ptr [rbx + TB_NAME + 8]
    LA rdi, l_twopk1
    LA rcx, l_twopk2
    call thr
92: LA rdi, l_autoinc
    call _sql_throw
93: mov rsi, qword ptr [rbx + TB_NAME]
    mov rdx, qword ptr [rbx + TB_NAME + 8]
    LA rdi, l_nopk
    xor ecx, ecx
    call thr

# (ptr, len) autoidx_name(tbl ptr, len, n) — sqlite_autoindex_<t>_<n>
#   rbx ptr, r12 len, r13 n, r14 prefix
autoidx_name:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    LA rdi, l_autoidx
    mov rsi, rbx
    mov rdx, r12
    LA rcx, l_us
    call _sql_msg
    mov r14, rax
    mov rdi, r13
    call _sql_int_text
    mov rsi, rax                        # (rdx = len)
    mov rdi, r14
    call cat
    mov rbx, rax
    mov rdi, rax
    call _str_len
    mov rdx, rax
    mov rax, rbx
    LEAVE

# void table_rows(tb, sql ptr, len) — the table's b-tree and schema rows,
# its autoindexes, sqlite_sequence for AUTOINCREMENT
#   rbx tb, r12 sql (x20) then TB_UNIQ (x24), r13 len (x21) then k (x25),
#   r14 root, r15 row; [rsp] the autoindex number (x26). The arm helper
#   autoidx_fix is inlined.
table_rows:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    call pg
    mov esi, BT_TABLE
    mov eax, BT_INDEX
    test qword ptr [rbx + TB_FLAGS], TBF_WITHOUT_ROWID
    cmovnz rsi, rax
    call _bt_create_table
    mov r14, rax
    mov rdi, rdx
    call ok
    mov qword ptr [rbx + TB_ROOT], r14
    LA rdi, l_table
    mov rsi, qword ptr [rbx + TB_NAME]
    mov rdx, qword ptr [rbx + TB_NAME + 8]
    mov rcx, r14
    call sch_row
    mov r15, rax
    LA rdi, l_ct
    mov rsi, r12
    mov rdx, r13
    call cat
    mov r12, rax
    mov rdi, rax
    call _str_len
    mov rcx, rax
    mov rdx, r12
    mov rdi, r15
    mov esi, SC_SQL
    call set_text
    mov rdi, r15
    call sch_put
    mov r12, qword ptr [rbx + TB_UNIQ]  # autoindexes
    test r12, r12
    jz 5f
    xor r13d, r13d
1:  cmp r13, qword ptr [r12 + L_N]
    jae 5f
    mov rdi, rbx
    mov rsi, r13
    inc r13
    call _sql_uq_index
    test rax, rax
    jz 1b
    mov qword ptr [rsp], rax
    call pg
    mov esi, BT_INDEX
    call _bt_create_table
    mov r14, rax
    mov rdi, rdx
    call ok
    mov rdi, qword ptr [rbx + TB_NAME]
    mov rsi, qword ptr [rbx + TB_NAME + 8]
    mov rdx, qword ptr [rsp]
    call autoidx_name
    mov rsi, rax                        # (rdx = len) the autoindex's schema
    LA rdi, l_index                     # row (tbl_name = the table)
    mov rcx, r14
    call sch_row
    mov r15, rax
    mov rdi, rax
    mov esi, SC_TBL
    mov rdx, qword ptr [rbx + TB_NAME]
    mov rcx, qword ptr [rbx + TB_NAME + 8]
    call set_text
    mov rdi, r15
    call sch_put
    jmp 1b
5:  test qword ptr [rbx + TB_FLAGS], TBF_AUTOINC
    jz 9f
    LA rdi, l_seq
    mov esi, 15
    call _dd_find
    test rax, rax
    jnz 9f
    call pg
    mov esi, BT_TABLE
    call _bt_create_table
    mov r14, rax
    mov rdi, rdx
    call ok
    LA rdi, l_table
    LA rsi, l_seq
    mov edx, 15
    mov rcx, r14
    call sch_row
    mov r15, rax
    LA rdi, l_seqsql
    call _str_len
    mov rcx, rax
    mov rdi, r15
    mov esi, SC_SQL
    LA rdx, l_seqsql
    call set_text
    mov rdi, r15
    call sch_put
9:  LEAVE

# void create_table(ws)
#   rbx ws, r12 TB
create_table:
    ENTER
    mov rbx, rdi
    xor esi, esi
    call name_taken
    test rax, rax
    jnz 9f
    mov r12, qword ptr [rbx + WS_AUX]
    cmp qword ptr [rbx + WS_SEL], 0
    jne 50f
    mov qword ptr [r12 + TB_IPK], -1
    mov rdi, r12
    call _sql_finish_table
    mov rdi, r12
    call check_table
    mov rdi, r12
    mov rsi, qword ptr [rbx + WS_SPAN]
    mov rdx, qword ptr [rbx + WS_SPAN + 8]
    call table_rows
    call ddl_done
9:  LEAVE
50: mov rdi, rbx                        # CREATE TABLE ... AS SELECT
    call ctas
    LEAVE

# bool needs_quote(ptr, len) — not a plain identifier, or a keyword
#   rbx ptr, r12 len
needs_quote:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    test r12, r12
    jz 8f
    movzx eax, byte ptr [rbx]
    sub eax, '0'
    cmp eax, 9
    jbe 8f
    xor ecx, ecx
1:  cmp rcx, r12
    jae 3f
    movzx eax, byte ptr [rbx + rcx]
    inc rcx
    cmp eax, '_'
    je 1b
    cmp eax, 0x80
    jae 1b
    lea edx, [rax - '0']
    cmp edx, 9
    jbe 1b
    mov edx, eax
    or edx, 0x20
    sub edx, 'a'
    cmp edx, 25
    jbe 1b
    jmp 8f
3:  mov rdi, rbx
    mov rsi, r12
    call _sql_kw_lookup
    xor ecx, ecx
    test rax, rax
    setne cl
    mov eax, ecx
    LEAVE
8:  mov eax, 1
    LEAVE

# cstr _dd_ident(prefix, ptr, len) — prefix + the name, "quoted" when needed
#   rbx prefix, r12 ptr, r13 len, r14 buffer; r8 out, r9 in
FN _dd_ident
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, r12
    mov rsi, r13
    call needs_quote
    test rax, rax
    jnz 1f
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cat
    LEAVE
1:  lea rdi, [r13 * 2 + 3]              # "..." with "" doubled
    call _sql_alloc
    mov r14, rax
    mov byte ptr [r14], '"'
    mov r8d, 1
    xor r9d, r9d
2:  cmp r9, r13
    jae 3f
    movzx eax, byte ptr [r12 + r9]
    mov byte ptr [r14 + r8], al
    inc r8
    inc r9
    cmp al, '"'
    jne 2b
    mov byte ptr [r14 + r8], al
    inc r8
    jmp 2b
3:  mov byte ptr [r14 + r8], '"'
    inc r8
    mov rdi, rbx
    mov rsi, r14
    mov rdx, r8
    call cat
    LEAVE

# void ctas(ws) — CREATE TABLE t AS SELECT: columns named as the result
# columns (duplicates "x:1"), typed by affinity; the rows inserted
#   rbx ws (x19), r12 sel (x20), r13 ncol (x21), r14 SQL text (x22),
#   r15 loop index / text (x23); locals x24..x28 and the saved last rowid
.equ CT_X24, 0
.equ CT_X25, 8
.equ CT_X26, 16
.equ CT_X27, 24
.equ CT_X28, 32
.equ CT_LAST, 40
ctas:
    ENTER 48
    mov rbx, rdi
    mov r12, qword ptr [rbx + WS_SEL]
    mov rdi, r12
    xor esi, esi
    call _sql_resolve_in
    mov r13, qword ptr [r12 + SL_NCOL]
    # the SQL: CREATE TABLE name(col TYPE,...)
    mov rsi, qword ptr [rbx + WS_NAME]
    mov rdx, qword ptr [rbx + WS_NAME + 8]
    LA rdi, l_empty
    call _dd_ident
    mov r14, rax
    mov rdi, rax
    call _str_len
    mov qword ptr [rsp + CT_X26], rax   # total length estimate
    mov rdi, r13                        # unique names (ptr, len)
    shl rdi, 4
    call _sql_alloc
    mov qword ptr [rsp + CT_X27], rax
    xor r15d, r15d
1:  cmp r15, r13
    jae 3f
    mov rax, r15
    shl rax, 4
    add rax, qword ptr [r12 + SL_NAMES]
    mov rdi, qword ptr [rax]
    mov rsi, qword ptr [rax + 8]
    mov rdx, qword ptr [rsp + CT_X27]
    mov rcx, r15
    call uniq_name
    mov rcx, r15
    shl rcx, 4
    add rcx, qword ptr [rsp + CT_X27]
    mov qword ptr [rcx], rax
    mov qword ptr [rcx + 8], rdx
    inc r15
    jmp 1b
3:  xor r15d, r15d                      # each "name TYPE"
    mov qword ptr [rsp + CT_X24], 0     # LIST of cstr
4:  cmp r15, r13
    jae 6f
    mov rax, r15
    shl rax, 4
    add rax, qword ptr [rsp + CT_X27]
    mov rsi, qword ptr [rax]
    mov rdx, qword ptr [rax + 8]
    LA rdi, l_empty
    call _dd_ident
    mov qword ptr [rsp + CT_X25], rax
    mov rax, qword ptr [r12 + SL_COLS]
    mov rax, qword ptr [rax + L_DATA]
    mov rax, qword ptr [rax + r15 * 8]
    mov rdi, qword ptr [rax + RC_EXPR]
    call _sql_expr_aff
    LA rsi, l_ty_text
    cmp rax, AFF_TEXT
    je 5f
    LA rsi, l_ty_num
    cmp rax, AFF_NUMERIC
    je 5f
    LA rsi, l_ty_int
    cmp rax, AFF_INTEGER
    je 5f
    LA rsi, l_ty_real
    cmp rax, AFF_REAL
    je 5f
    LA rsi, l_empty
5:  mov qword ptr [rsp + CT_X28], rsi   # ident + type
    mov rdi, qword ptr [rsp + CT_X25]
    call _str_len
    mov rdx, rax
    mov rsi, qword ptr [rsp + CT_X25]
    LA rdi, l_empty
    mov rcx, qword ptr [rsp + CT_X28]
    call _sql_msg
    mov rsi, rax
    mov rdi, qword ptr [rsp + CT_X24]
    call _list_push
    mov qword ptr [rsp + CT_X24], rax
    inc r15
    jmp 4b
6:  # total length: name + "(" + cols with "," + ")" (≥ 50 → one per line)
    xor r15d, r15d
    mov rax, qword ptr [rsp + CT_X26]
    add rax, 2
    mov qword ptr [rsp + CT_X25], rax
61: cmp r15, r13
    jae 62f
    mov rax, qword ptr [rsp + CT_X24]
    mov rax, qword ptr [rax + L_DATA]
    mov rdi, qword ptr [rax + r15 * 8]
    call _str_len
    inc rax
    add qword ptr [rsp + CT_X25], rax
    inc r15
    jmp 61b
62: mov rdi, r14
    LA rsi, l_lp
    mov edx, 1
    call cat
    mov r14, rax
    xor eax, eax
    cmp qword ptr [rsp + CT_X25], 50
    setae al
    mov qword ptr [rsp + CT_X26], rax
    xor r15d, r15d
63: cmp r15, r13
    jae 65f
    cmp qword ptr [rsp + CT_X26], 0
    je 64f
    mov rdi, r14
    LA rsi, l_nl2
    mov edx, 3
    call cat
    mov r14, rax
64: mov rax, qword ptr [rsp + CT_X24]
    mov rax, qword ptr [rax + L_DATA]
    mov rax, qword ptr [rax + r15 * 8]
    mov qword ptr [rsp + CT_X28], rax
    mov rdi, rax
    call _str_len
    mov rdx, rax
    mov rsi, qword ptr [rsp + CT_X28]
    mov rdi, r14
    call cat
    mov r14, rax
    inc r15
    cmp r15, r13
    jae 65f
    mov rdi, r14
    LA rsi, l_comma
    mov edx, 1
    call cat
    mov r14, rax
    jmp 63b
65: mov rdi, r14
    LA rsi, l_rpn
    inc rsi
    mov edx, 1
    cmp qword ptr [rsp + CT_X26], 0
    je 66f
    LA rsi, l_rpn
    mov edx, 2
66: call cat
    mov r14, rax
    # the table: parse the SQL back (as SQLite's schema reload would)
    mov rdi, r14
    call _str_len
    mov rdx, rax
    mov rsi, r14
    LA rdi, l_ct
    call cat
    mov r15, rax
    mov rdi, rax
    call _str_len
    mov rsi, rax
    mov rdi, r15
    call _sql_lex
    mov rdi, rax
    call _sql_parse_table
    mov qword ptr [rsp + CT_X25], rax
    mov qword ptr [rax + TB_IPK], -1
    mov rdi, rax
    call _sql_finish_table
    mov rdi, r14                        # the text after "CREATE TABLE "
    call _str_len
    mov rdx, rax
    mov rsi, r14
    mov rdi, qword ptr [rsp + CT_X25]
    call table_rows
    call ddl_done
    # the rows
    mov rdi, r12
    call _sql_run
    mov r15, rax
    mov rdi, qword ptr [rbx + WS_NAME]
    mov rsi, qword ptr [rbx + WS_NAME + 8]
    call _sql_find_table
    mov rdi, rax
    call _dw_wt
    mov qword ptr [rsp + CT_X24], rax
    mov qword ptr [rsp + CT_X26], 0
7:  mov rax, qword ptr [rsp + CT_X26]
    cmp rax, qword ptr [r15 + RS_N]
    jae 9f
    mov rcx, qword ptr [r15 + RS_ROWS]
    mov rcx, qword ptr [rcx + rax * 8]
    mov qword ptr [rsp + CT_X27], rcx
    inc rax
    mov qword ptr [rsp + CT_X26], rax
    mov qword ptr [rsp + CT_X28], 0
71: mov rax, qword ptr [rsp + CT_X28]
    cmp rax, r13
    jae 72f
    imul rdi, rax, SLOT_SIZE
    add rdi, qword ptr [rsp + CT_X27]
    call _sql_persist
    inc qword ptr [rsp + CT_X28]
    jmp 71b
72: lea rdi, [r13 + 1]
    call _dw_row
    mov qword ptr [rsp + CT_X28], rax
    mov rdi, rax
    mov rsi, qword ptr [rsp + CT_X27]
    mov rdx, r13
    call _dw_copy
    LDQ rax, SQT_DB                     # (no last_insert_rowid change)
    mov rax, qword ptr [rax + DB_LASTID]
    mov qword ptr [rsp + CT_LAST], rax
    mov rdi, qword ptr [rsp + CT_X24]
    mov rsi, qword ptr [rsp + CT_X28]
    xor edx, edx
    xor ecx, ecx
    call _dw_insert_row
    mov rax, qword ptr [rsp + CT_LAST]
    LDQ rcx, SQT_DB
    mov qword ptr [rcx + DB_LASTID], rax
    jmp 7b
9:  LEAVE

# (ptr, len) uniq_name(ptr, len, names, n) — name, or "name:k" when one of
# the first n names is equal (case-insensitive)
#   rbx ptr, r12 len, r13 names, r14 n, r15 current ptr (x23);
#   locals: current len (x24), k (x25), j (x26), prefix (x27)
.equ UN_X24, 0
.equ UN_X25, 8
.equ UN_X26, 16
.equ UN_X27, 24
uniq_name:
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, rbx
    mov qword ptr [rsp + UN_X24], r12
    mov qword ptr [rsp + UN_X25], 0
1:  mov qword ptr [rsp + UN_X26], 0
2:  mov rax, qword ptr [rsp + UN_X26]
    cmp rax, r14
    jae 8f
    shl rax, 4
    add rax, r13
    inc qword ptr [rsp + UN_X26]
    mov rdi, qword ptr [rax]
    mov rsi, qword ptr [rax + 8]
    mov rdx, r15
    mov rcx, qword ptr [rsp + UN_X24]
    call _sqlw_name_eq
    test rax, rax
    jz 2b
    inc qword ptr [rsp + UN_X25]        # taken: name:k
    LA rdi, l_empty
    mov rsi, rbx
    mov rdx, r12
    LA rcx, l_colon
    call _sql_msg
    mov qword ptr [rsp + UN_X27], rax
    mov rdi, qword ptr [rsp + UN_X25]
    call _sql_int_text
    mov rsi, rax                        # (rdx = len)
    mov rdi, qword ptr [rsp + UN_X27]
    call cat
    mov r15, rax
    mov rdi, rax
    call _str_len
    mov qword ptr [rsp + UN_X24], rax
    jmp 1b
8:  mov rax, r15
    mov rdx, qword ptr [rsp + UN_X24]
    LEAVE

# --------------------------------------------------------------------------
#  CREATE INDEX / VIEW / TRIGGER
# --------------------------------------------------------------------------

# TB* table_for(ptr, len, sys_prefix_msg) — a table to attach to; errors as
# SQLite ("no such table: main.x", "table sqlite_master may not be ...")
#   rbx ptr, r12 len, r13 msg, r14 TB
table_for:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    call _sql_find_table
    test rax, rax
    jz 90f
    mov r14, rax
    mov rdi, qword ptr [r14 + TB_NAME]
    mov rsi, qword ptr [r14 + TB_NAME + 8]
    call reserved
    test rax, rax
    jz 8f
    test r13, r13
    jz 8f
    LA rdi, l_sysidx1
    mov rsi, qword ptr [r14 + TB_NAME]
    mov rdx, qword ptr [r14 + TB_NAME + 8]
    cmp qword ptr [r14 + TB_ROOT], 1
    jne 1f
    LA rsi, l_master
    mov edx, 13
1:  mov rcx, r13
    call thr
8:  mov rax, r14
    LEAVE
90: LA rdi, l_nosuchmain
    mov rsi, rbx
    mov rdx, r12
    xor ecx, ecx
    call thr

# void create_index(ws)
#   rbx ws (x19), r12 IX (x20) then SQL text / wt (x24), r13 TB (x21),
#   r14 root (x22) then wix (x25), r15 row (x23) then the rows (x26);
#   [rsp] i (x27), [rsp + 8] row (x28)
create_index:
    ENTER 16
    mov rbx, rdi
    mov r12, qword ptr [rbx + WS_AUX]   # IX* (parsed)
    mov rax, qword ptr [r12 + IX_TAB]
    mov rdi, qword ptr [rax + TK_PTR]
    mov rsi, qword ptr [rax + TK_PTR + 8]
    LA rdx, l_sysidx2
    call table_for
    mov r13, rax
    test qword ptr [r13 + TB_FLAGS], TBF_VIEW
    jnz 90f
    mov rdi, rbx
    mov esi, 1
    call name_taken
    test rax, rax
    jnz 9f
    call pg
    mov esi, BT_INDEX
    call _bt_create_table
    mov r14, rax
    mov rdi, rdx
    call ok
    LA rdi, l_index
    mov rsi, qword ptr [rbx + WS_NAME]
    mov rdx, qword ptr [rbx + WS_NAME + 8]
    mov rcx, r14
    call sch_row
    mov r15, rax
    mov rdi, rax
    mov esi, SC_TBL
    mov rdx, qword ptr [r13 + TB_NAME]
    mov rcx, qword ptr [r13 + TB_NAME + 8]
    call set_text
    LA rdi, l_ci
    LA rax, l_cui
    test qword ptr [rbx + WS_FLAGS], WSF_UNIQUE
    cmovnz rdi, rax
    mov rsi, qword ptr [rbx + WS_SPAN]
    mov rdx, qword ptr [rbx + WS_SPAN + 8]
    call cat
    mov r12, rax
    mov rdi, rax
    call _str_len
    mov rcx, rax
    mov rdx, r12
    mov rdi, r15
    mov esi, SC_SQL
    call set_text
    mov rdi, r15
    call sch_put
    call ddl_done
    # fill it: the reloaded table's index (WT order has it somewhere)
    mov rdi, qword ptr [r13 + TB_NAME]
    mov rsi, qword ptr [r13 + TB_NAME + 8]
    call _sql_find_table
    mov rdi, rax
    call _dw_wt
    mov r12, rax
    mov rdi, qword ptr [rbx + WS_NAME]
    mov rsi, qword ptr [rbx + WS_NAME + 8]
    mov rdx, r12
    call wix_named
    mov r14, rax
    mov rdi, r12
    call _dd_rows
    mov r15, rax
    test r15, r15
    jz 9f
    mov qword ptr [rsp], 0
1:  mov rax, qword ptr [rsp]
    cmp rax, qword ptr [r15 + L_N]
    jae 9f
    mov rcx, qword ptr [r15 + L_DATA]
    mov rcx, qword ptr [rcx + rax * 8]
    mov qword ptr [rsp + 8], rcx
    inc rax
    mov qword ptr [rsp], rax
    mov rax, qword ptr [r14 + WX_IX]
    cmp qword ptr [rax + IX_UNIQUE], 0
    je 2f
    mov rdi, r12
    mov rsi, r14
    mov rdx, qword ptr [rsp + 8]
    xor ecx, ecx
    xor r8d, r8d
    call _dw_ix_conflict
    test rax, rax
    jz 2f
    mov rdi, r12
    mov rsi, qword ptr [r14 + WX_IX]
    call _dw_unique_msg
    mov rsi, rax
    mov edi, OE_ABORT
    call _dw_constraint
2:  mov rdi, r12
    mov rsi, r14
    mov rdx, qword ptr [rsp + 8]
    call _dw_ix_insert
    jmp 1b
9:  LEAVE
90: LA rdi, l_viewidx
    call _sql_throw

# WIX* wix_named(ptr, len, wt)
#   rbx ptr, r12 len, r13 wt, r14 i, r15 wix
wix_named:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    xor r14d, r14d
1:  cmp r14, qword ptr [r13 + WT_NIX]
    jae 8f
    imul r15, r14, WX_SIZE
    add r15, qword ptr [r13 + WT_IXS]
    inc r14
    mov rax, qword ptr [r15 + WX_IX]
    mov rdi, qword ptr [rax + IX_NAME]
    mov rsi, qword ptr [rax + IX_NAME + 8]
    mov rdx, rbx
    mov rcx, r12
    call _sqlw_name_eq
    test rax, rax
    jz 1b
    mov rax, r15
    LEAVE
8:  xor eax, eax
    LEAVE

# void create_view(ws)
#   rbx ws, r12 row, r13 text
create_view:
    ENTER
    mov rbx, rdi
    xor esi, esi
    call name_taken
    test rax, rax
    jnz 9f
    LA rdi, l_view
    mov rsi, qword ptr [rbx + WS_NAME]
    mov rdx, qword ptr [rbx + WS_NAME + 8]
    xor ecx, ecx
    call sch_row
    mov r12, rax
    LA rdi, l_cv
    mov rsi, qword ptr [rbx + WS_SPAN]
    mov rdx, qword ptr [rbx + WS_SPAN + 8]
    call cat
    mov r13, rax
    mov rdi, rax
    call _str_len
    mov rcx, rax
    mov rdx, r13
    mov rdi, r12
    mov esi, SC_SQL
    call set_text
    mov rdi, r12
    call sch_put
    call ddl_done
9:  LEAVE

# void create_trigger(ws)
#   rbx ws, r12 TR, r13 TB, r14 time word / row, r15 text
create_trigger:
    ENTER
    mov rbx, rdi
    mov r12, qword ptr [rbx + WS_AUX]   # TR*
    mov rdi, qword ptr [r12 + TR_TABLE]
    mov rsi, qword ptr [r12 + TR_TABLE + 8]
    xor edx, edx
    call table_for
    mov r13, rax
    mov rdi, qword ptr [r13 + TB_NAME]
    mov rsi, qword ptr [r13 + TB_NAME + 8]
    call reserved
    test rax, rax
    jnz 93f
    mov rax, qword ptr [r12 + TR_TIME]
    test qword ptr [r13 + TB_FLAGS], TBF_VIEW
    jz 1f
    cmp rax, K_INSTEAD
    je 2f
    LA rsi, l_before
    cmp rax, K_BEFORE
    je 11f
    LA rsi, l_after
11: mov r14, rsi
    mov rdi, rsi
    call _str_len
    mov rdx, rax
    mov rsi, r14
    LA rdi, l_trview1
    LA rcx, l_trview2
    call _sql_msg
    mov rdi, rax
    mov rsi, qword ptr [r13 + TB_NAME]
    mov rdx, qword ptr [r13 + TB_NAME + 8]
    xor ecx, ecx
    call thr
1:  cmp rax, K_INSTEAD                  # (rax = TR_TIME)
    jne 2f
    LA rdi, l_trtab
    mov rsi, qword ptr [r13 + TB_NAME]
    mov rdx, qword ptr [r13 + TB_NAME + 8]
    xor ecx, ecx
    call thr
2:  mov rdi, qword ptr [rbx + WS_NAME]
    mov rsi, qword ptr [rbx + WS_NAME + 8]
    call _dd_find
    test rax, rax
    jz 3f
    test qword ptr [rbx + WS_FLAGS], WSF_IFEXISTS
    jnz 9f
    LA rdi, l_empty
    LA rsi, l_trigger
    mov edx, 7
    LA rcx, l_sp
    call _sql_msg
    mov rdi, rax
    mov rsi, qword ptr [rbx + WS_NAME]
    mov rdx, qword ptr [rbx + WS_NAME + 8]
    LA rcx, l_exists
    call thr
3:  LA rdi, l_trigger
    mov rsi, qword ptr [rbx + WS_NAME]
    mov rdx, qword ptr [rbx + WS_NAME + 8]
    xor ecx, ecx
    call sch_row
    mov r14, rax
    mov rdi, rax
    mov esi, SC_TBL
    mov rdx, qword ptr [r13 + TB_NAME]
    mov rcx, qword ptr [r13 + TB_NAME + 8]
    call set_text
    LA rdi, l_ctr
    mov rsi, qword ptr [rbx + WS_SPAN]
    mov rdx, qword ptr [rbx + WS_SPAN + 8]
    call cat
    mov r15, rax
    mov rdi, rax
    call _str_len
    mov rcx, rax
    mov rdx, r15
    mov rdi, r14
    mov esi, SC_SQL
    call set_text
    mov rdi, r14
    call sch_put
    call ddl_done
9:  LEAVE
93: LA rdi, l_trsys
    call _sql_throw

# --------------------------------------------------------------------------
#  DROP
# --------------------------------------------------------------------------

# void drop_objects_of(tbl ptr, len, roots LIST*) — every index / trigger
# row on the table; their roots appended to *roots
#   rbx ptr, r12 len, r13 roots, r14 i, r15 entry
drop_objects_of:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    xor r14d, r14d
1:  mov rdi, r14
    call se_at
    test rax, rax
    jz 9f
    inc r14
    mov r15, rax
    mov rax, qword ptr [r15 + SE_KIND]
    cmp rax, SEK_INDEX
    je 2f
    cmp rax, SEK_TRIGGER
    jne 1b
2:  mov rdi, qword ptr [r15 + SE_TBL]
    mov rsi, qword ptr [r15 + SE_TBL + 8]
    mov rdx, rbx
    mov rcx, r12
    call _sqlw_name_eq
    test rax, rax
    jz 1b
    mov rsi, qword ptr [r15 + SE_ROOT]
    test rsi, rsi
    jz 3f
    mov rdi, qword ptr [r13]
    call _list_push
    mov qword ptr [r13], rax
3:  mov rdi, r15
    call sch_del
    jmp 1b
9:  LEAVE

# void drop_roots(list) — largest root page first (as SQLite's destroyTable)
#   rbx list, r12 largest, r13 its index, r14 i
drop_roots:
    ENTER
    mov rbx, rdi
    test rbx, rbx
    jz 9f
1:  xor r12d, r12d                      # the largest left
    mov r13, -1
    xor r14d, r14d
2:  cmp r14, qword ptr [rbx + L_N]
    jae 3f
    mov rax, qword ptr [rbx + L_DATA]
    mov rax, qword ptr [rax + r14 * 8]
    cmp rax, r12
    jbe 21f
    mov r12, rax
    mov r13, r14
21: inc r14
    jmp 2b
3:  test r13, r13
    js 9f
    mov rax, qword ptr [rbx + L_DATA]
    mov qword ptr [rax + r13 * 8], 0
    call pg
    mov rsi, r12
    call _bt_drop_table
    mov rdi, rax
    call ok
    jmp 1b
9:  LEAVE

# void drop_table(ws) — DROP TABLE / DROP VIEW
#   rbx ws, r12 entry, r13 kind; [rsp] LIST of roots
drop_table:
    ENTER 16
    mov qword ptr [rsp], 0
    mov rbx, rdi
    mov rdi, qword ptr [rbx + WS_NAME]
    mov rsi, qword ptr [rbx + WS_NAME + 8]
    call _dd_find
    mov r12, rax
    mov r13, qword ptr [rbx + WS_KIND]
    test r12, r12
    jz 80f
    mov rax, qword ptr [r12 + SE_KIND]
    cmp r13, WSK_DVIEW
    je 1f
    cmp rax, SEK_VIEW
    je 91f
    cmp rax, SEK_TABLE
    jne 80f
    jmp 2f
1:  cmp rax, SEK_TABLE
    je 92f
    cmp rax, SEK_VIEW
    jne 80f
2:  mov rdi, qword ptr [r12 + SE_NAME]
    mov rsi, qword ptr [r12 + SE_NAME + 8]
    call reserved
    test rax, rax
    jz 3f
    LA rdi, l_sysidx1
    mov rsi, qword ptr [r12 + SE_NAME]
    mov rdx, qword ptr [r12 + SE_NAME + 8]
    LA rcx, l_sysdrop2
    cmp qword ptr [r12 + SE_ROOT], 1
    jne 21f
    LA rsi, l_master
    mov edx, 13
21: call thr
3:  cmp qword ptr [r12 + SE_KIND], SEK_TABLE  # a table: foreign keys (DELETE FROM first)
    jne 4f
    mov rdi, r12
    call _dw_fk_drop
4:  mov rdi, qword ptr [r12 + SE_NAME]
    mov rsi, qword ptr [r12 + SE_NAME + 8]
    mov rdx, rsp
    call drop_objects_of
    mov rdi, qword ptr [r12 + SE_NAME]  # (re-find: the entries moved)
    mov rsi, qword ptr [r12 + SE_NAME + 8]
    call _dd_find
    mov r12, rax
    mov rsi, qword ptr [r12 + SE_ROOT]
    test rsi, rsi
    jz 5f
    mov rdi, qword ptr [rsp]
    call _list_push
    mov qword ptr [rsp], rax
5:  mov rdi, r12
    call sch_del
    mov rdi, qword ptr [r12 + SE_NAME]  # its sqlite_sequence row
    mov rsi, qword ptr [r12 + SE_NAME + 8]
    call _dw_autoinc_drop
    mov rdi, qword ptr [rsp]
    call drop_roots
    call ddl_done
9:  LEAVE
80: test qword ptr [rbx + WS_FLAGS], WSF_IFEXISTS
    jnz 9b
    LA rdi, l_nosuchtab
    cmp r13, WSK_DVIEW
    jne 81f
    LA rdi, l_nosuchview
81: mov rsi, qword ptr [rbx + WS_NAME]
    mov rdx, qword ptr [rbx + WS_NAME + 8]
    xor ecx, ecx
    call thr
91: LA rdi, l_useview
    mov rsi, qword ptr [r12 + SE_NAME]
    mov rdx, qword ptr [r12 + SE_NAME + 8]
    xor ecx, ecx
    call thr
92: LA rdi, l_usetab
    mov rsi, qword ptr [r12 + SE_NAME]
    mov rdx, qword ptr [r12 + SE_NAME + 8]
    xor ecx, ecx
    call thr

# void drop_index(ws)
#   rbx ws, r12 entry, r13 root
drop_index:
    ENTER
    mov rbx, rdi
    mov rdi, qword ptr [rbx + WS_NAME]
    mov rsi, qword ptr [rbx + WS_NAME + 8]
    call _dd_find
    mov r12, rax
    test r12, r12
    jz 80f
    cmp qword ptr [r12 + SE_KIND], SEK_INDEX
    jne 80f
    cmp qword ptr [r12 + SE_SQL], 0
    je 90f
    mov r13, qword ptr [r12 + SE_ROOT]
    mov rdi, r12
    call sch_del
    call pg
    mov rsi, r13
    call _bt_drop_table
    mov rdi, rax
    call ok
    call ddl_done
9:  LEAVE
80: test qword ptr [rbx + WS_FLAGS], WSF_IFEXISTS
    jnz 9b
    LA rdi, l_nosuchidx
    mov rsi, qword ptr [rbx + WS_NAME]
    mov rdx, qword ptr [rbx + WS_NAME + 8]
    xor ecx, ecx
    call thr
90: LA rdi, l_autodrop
    call _sql_throw

# void drop_trigger(ws)
#   rbx ws
drop_trigger:
    ENTER
    mov rbx, rdi
    mov rdi, qword ptr [rbx + WS_NAME]
    mov rsi, qword ptr [rbx + WS_NAME + 8]
    call _dd_find
    test rax, rax
    jz 80f
    cmp qword ptr [rax + SE_KIND], SEK_TRIGGER
    jne 80f
    mov rdi, rax
    call sch_del
    call ddl_done
9:  LEAVE
80: test qword ptr [rbx + WS_FLAGS], WSF_IFEXISTS
    jnz 9b
    LA rdi, l_nosuchtr
    mov rsi, qword ptr [rbx + WS_NAME]
    mov rdx, qword ptr [rbx + WS_NAME + 8]
    xor ecx, ecx
    call thr

# --------------------------------------------------------------------------
#  shared with Alter (same contracts as the local helpers above; set_text
#  and reserved are leaves — see their register notes)
# --------------------------------------------------------------------------
    .globl _dd_se_row, _dd_sch_put, _dd_sch_del, _dd_done, _dd_se_at
    .globl _dd_set_text, _dd_thr, _dd_reserved, _dd_cat, _dd_table_for
_dd_se_row:   jmp se_row
_dd_sch_put:  jmp sch_put
_dd_sch_del:  jmp sch_del
_dd_done:     jmp ddl_done
_dd_se_at:    jmp se_at
_dd_set_text: jmp set_text
_dd_thr:      jmp thr
_dd_reserved: jmp reserved
_dd_cat:      jmp cat
_dd_table_for: jmp table_for
