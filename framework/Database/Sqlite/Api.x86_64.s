# ============================================================================
#  SQL engine driver API (x86-64 port of Api.arm64.s) — databases and
#  prepared statements in the shape of SQLite's C API, for the PDO-like layer
#  (D5) and `db:sql`.
#  Contract: framework/View/ENGINE.md, "SQL engine" → "Driver API".
#
#    (db, err)         _sql_open(path)              read-write (read-only fallback)
#    void              _sql_close(db)
#    (stmt, err)       _sql_prepare(db, sql, len)   one statement (a trailing ; ok)
#    err               _sql_bind(stmt, idx, t, a, b)   1-based
#    int               _sql_bind_count(stmt)
#    int               _sql_bind_index(stmt, name_ptr, name_len)   0 = none
#    SQ_ROW|SQ_DONE|err _sql_step(stmt)
#    int               _sql_column_count(stmt)
#    (t,a,b)           _sql_column(stmt, i)          rax, rdx, rcx
#    (ptr, len)        _sql_column_name(stmt, i)     rax, rdx
#    void              _sql_reset(stmt) / _sql_finalize(stmt)
#    cstr / int        _sql_errmsg(db) / _sql_errcode(db)
#    bool              _sql_readonly(stmt)
#    cstr              _sql_sqlstate(code)
#    int               _sql_changes(db) / _sql_total_changes(db) / _sql_last_insert_rowid(db)
#    int               _sql_cli(path, sql, len)     db:sql (exit status)
#
#  Statements live in the request arena. A query runs entirely at its first
#  _sql_step (under one read lock); the rows are then handed out one by one.
#
#  Register mapping: arm x19..x23 → rbx, r12, r13, r14, r15; _sql_cli keeps
#  x24..x28 in ENTER locals.
# ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"
.include "sqlthread.inc"

SECTION_CSTRING
l_err1:   .asciz "SQLSTATE[HY000]: General error: "
l_st12:   .asciz "SQLSTATE[42S02]: Base table or view not found: "
l_st9:    .asciz "SQLSTATE[01002]: Disconnect error: "
l_st22:   .asciz "SQLSTATE[HYC00]: Optional feature not implemented: "
l_st18:   .asciz "SQLSTATE[22001]: String data, right truncated: "
l_st19:   .asciz "SQLSTATE[23000]: Integrity constraint violation: "
l_space:  .asciz " "
l_error:  .asciz "error"
l_chg1:   .asciz "{\"changes\":"
l_chg2:   .asciz ",\"last_insert_id\":\""
l_chg3:   .asciz "\"}\n"
l_kcreate: .asciz "create"
l_ktemp:  .asciz "temp"
l_ktemporary: .asciz "temporary"
l_ktrigger: .asciz "trigger"
l_kend:   .asciz "end"
l_nl:     .asciz "\n"
l_column: .asciz "column"

# SQL_CATCH label — errors thrown below this frame resume at label (rsp, rbp
# as they are here; _sql_throw_code in Mem.x86_64.s jumps there)
.macro SQL_CATCH label
    LAQ rax, SQT_JMP
    mov qword ptr [rax], rsp
    mov qword ptr [rax + 8], rbp
    lea rcx, [rip + \label]
    mov qword ptr [rax + 16], rcx
.endm

SECTION_DATA
    .p2align 3
l_st_tab: .quad 12, l_st12, 9, l_st9, 22, l_st22, 18, l_st18, 19, l_st19, 0, 0

SECTION_TEXT

# (db, err) _sql_open(path)
# rbx pager, r12 path, r13 read-write flag
FN _sql_open
    ENTER
    mov r12, rdi
    mov esi, PGF_READWRITE          # read-write; read-only when that fails
    call _pager_open
    mov r13d, 1
    test rdx, rdx
    jz 1f
    mov rdi, r12
    xor esi, esi
    call _pager_open
    xor r13d, r13d
    test rdx, rdx
    jnz 9f
1:  mov rbx, rax
    mov edi, DB_SIZE
    call _heap_alloc
    test rax, rax
    jz 8f
    xor ecx, ecx                    # zeroed
2:  mov qword ptr [rax + rcx], 0
    add rcx, 8
    cmp rcx, DB_SIZE
    jb 2b
    mov qword ptr [rax + DB_PAGER], rbx
    mov qword ptr [rax + DB_RW], r13
    mov qword ptr [rax + DB_SYNC], 2  # synchronous = FULL
    mov qword ptr [rax + DB_BUSYTO], DB_DEFAULT_BUSYTO  # busy_timeout: PDO's 60 s default
    mov qword ptr [rbx + PG_BUSYTO], DB_DEFAULT_BUSYTO
    xor edx, edx
    LEAVE
8:  mov rdi, rbx
    call _pager_close
    mov edx, SQ_NOMEM
9:  xor eax, eax
    LEAVE

# void _sql_close(db)
FN _sql_close
    test rdi, rdi
    jz 9f
    push rbx
    mov rbx, rdi
    mov rdi, qword ptr [rbx + DB_PAGER]
    call _pager_close
    mov rdi, rbx
    call _heap_free
    pop rbx
9:  ret

# cstr _sql_errmsg(db) / int _sql_errcode(db)
FN _sql_errmsg
    mov rax, qword ptr [rdi + DB_ERRMSG]
    test rax, rax
    jnz 1f
    LA rax, l_notanerror
1:  ret
FN _sql_errcode
    mov rax, qword ptr [rdi + DB_ERRCODE]
    ret

SECTION_CSTRING
l_notanerror: .asciz "not an error"
SECTION_TEXT

# void begin_ctx(st, db) — leaf; the statement's context is the current one
begin_ctx:
    lea rax, [rdi + ST_CTX]
    STQ rax, SQT_CTX, rcx
    mov qword ptr [rax + CTX_ERR], 0
    mov qword ptr [rax + CTX_ERRCODE], SQ_ERROR
    mov qword ptr [rax + CTX_DB], rsi
    mov qword ptr [rax + CTX_STEPS], 0
    STQ rsi, SQT_DB, rcx
    STQ rdi, SQT_STMT, rcx
    ret

# bool stmt_nolock(kind, node) — leaf; BEGIN, COMMIT / END, ROLLBACK,
# SAVEPOINT, RELEASE, ROLLBACK TO (_sql_parse's result): they take the
# locks they need themselves
stmt_nolock:
    xor eax, eax
    cmp rdi, STK_WRITE
    jne 8f
    test rsi, rsi
    jz 8f
    mov rcx, qword ptr [rsi + WS_KIND]
    sub rcx, WSK_BEGIN
    cmp rcx, (WSK_ROLLBACKTO - WSK_BEGIN)
    setbe al
8:  ret

# err read_lock(db)
read_lock:
    mov rdi, qword ptr [rdi + DB_PAGER]
    jmp _pager_begin_read

# (stmt, err) _sql_prepare(db, sql, len)
# rbx stmt, r12 db, r13 pragma columns, r14 their count (r13, r14 the
# parse result (kind, node) until label 3)
FN _sql_prepare
    ENTER
    mov rbx, rdi                    # phase T: this thread's SQL block
    mov r12, rsi
    mov r13, rdx
    call _sqlt_get
    test rax, rax
    jz 97f
    mov rdi, rbx
    STQ rdi, SQT_AP_DB, rax
    STQ r12, SQT_AP_SQL, rax
    STQ r13, SQT_AP_LEN, rax
    mov qword ptr [rdi + DB_ERRMSG], 0
    mov qword ptr [rdi + DB_ERRCODE], 0
    mov edi, ST_SIZE
    call _arena_alloc
    test rax, rax
    jz 97f
    mov rbx, rax
    xor ecx, ecx                    # zero it
1:  cmp rcx, ST_SIZE
    jae 2f
    mov qword ptr [rbx + rcx], 0
    add rcx, 8
    jmp 1b
2:  STQ rbx, SQT_AP_ST, rax
    LDQ r12, SQT_AP_DB
    mov qword ptr [rbx + ST_DB], r12
    LDQ rax, SQT_AP_SQL
    mov qword ptr [rbx + ST_SQL], rax
    LDQ rax, SQT_AP_LEN
    mov qword ptr [rbx + ST_SQLLEN], rax
    mov rdi, rbx
    mov rsi, r12
    call begin_ctx
    SQL_CATCH 90f
    mov rdi, r12
    call _sql_resolve_reset
    LDQ rdi, SQT_AP_SQL
    LDQ rsi, SQT_AP_LEN
    call _sql_lex
    mov rdi, rax
    call _sql_parse                 # (kind, node)
    mov r13, rax
    mov r14, rdx
    LDQ rbx, SQT_AP_ST
    mov rdi, r13                    # phase T: transaction control needs no
    mov rsi, r14                    # lock (as SQLite: a ROLLBACK must work
    call stmt_nolock                # while another connection writes)
    mov qword ptr [rbx + ST_NOLOCK], rax
    test rax, rax
    jnz 3f
    mov rdi, r12
    call read_lock
    test rax, rax
    jz 3f
    mov rbx, rax
    mov rdi, rax
    call _sq_errstr
    mov rsi, rax
    mov rdi, rbx
    call _sql_throw_code
3:  mov rax, r13
    mov rdx, r14
    LDQ rbx, SQT_AP_ST
    mov qword ptr [rbx + ST_KIND], rax
    cmp rax, STK_SELECT
    je 10f
    cmp rax, STK_PRAGMA
    je 20f
    cmp rax, STK_WRITE
    jne 80f
    mov qword ptr [rbx + ST_SEL], rdx   # INSERT / UPDATE / DELETE / DDL / BEGIN ...
    mov rdi, rbx
    call _sqlw_prepare
    jmp 80f
10: mov qword ptr [rbx + ST_SEL], rdx
    mov rdi, rdx
    call _sql_resolve
    LDQ rbx, SQT_AP_ST
    mov rax, qword ptr [rbx + ST_SEL]
    mov rcx, qword ptr [rax + SL_NCOL]
    mov qword ptr [rbx + ST_NCOL], rcx
    mov rcx, qword ptr [rax + SL_NAMES]
    mov qword ptr [rbx + ST_NAMES], rcx
    jmp 80f
20: # PRAGMA name [= value | (value)]
    mov qword ptr [rbx + ST_PRAGMA], rdx
    LDQ rax, SQT_PS_PRAGMA_ARG
    mov qword ptr [rbx + ST_PARG], rax
    LDQ rax, SQT_PS_PRAGMA_EQ
    test rax, rax
    jz 21f
    mov qword ptr [rbx + ST_KIND], STK_WRITE    # a setting (ST_SEL 0): Txn
    mov rdi, rbx
    call _sqlw_prepare
    jmp 80f
21: mov rdi, rbx                    # settings Txn keeps (journal_mode ...)
    call _sqlw_pragma_read
    test rax, rax
    jnz 80f
    mov rdx, qword ptr [rbx + ST_PRAGMA]
    mov rdi, qword ptr [rdx + TK_PTR]
    mov rsi, qword ptr [rdx + TK_PTR + 8]
    call _sql_pragma_find           # (id, cols)
    mov qword ptr [rbx + ST_PSCHEMA], rax   # (the pragma id)
    test rax, rax
    jz 80f                          # unknown: no columns, no rows
    mov rdi, rdx
    call _sql_cols_from
    mov r13, rax
    mov r14, rdx
    mov qword ptr [rbx + ST_NCOL], r14
    mov rdi, r14
    shl rdi, 4
    call _sql_alloc
    mov qword ptr [rbx + ST_NAMES], rax
    xor ecx, ecx
22: cmp rcx, r14
    jae 80f
    imul r8, rcx, CO_SIZE
    add r8, r13
    mov r9, qword ptr [r8 + CO_NAME]
    mov r10, qword ptr [r8 + CO_NAME + 8]
    mov r11, rcx
    shl r11, 4
    add r11, rax
    mov qword ptr [r11], r9
    mov qword ptr [r11 + 8], r10
    inc rcx
    jmp 22b
80: # parameters
    LDQ rbx, SQT_AP_ST
    LDQ rax, SQT_PS_NPARAM
    mov qword ptr [rbx + ST_NPARAM], rax
    lea rdi, [rax + 1]
    imul rdi, rdi, SLOT_SIZE
    call _sql_alloc
    mov qword ptr [rbx + ST_PARAMS], rax
    LDQ rax, SQT_PS_PNAMES
    mov qword ptr [rbx + ST_PNAMES], rax
    LDQ rdi, SQT_AP_DB
    mov rdi, qword ptr [rdi + DB_PAGER]
    call _pager_end_read
    LDQ rax, SQT_AP_ST
    xor edx, edx
    LEAVE
90: # an error
    LDQ rdi, SQT_AP_DB
    mov rdi, qword ptr [rdi + DB_PAGER]
    call _pager_end_read
    LDQ rbx, SQT_AP_ST
    LDQ r12, SQT_AP_DB
    lea rax, [rbx + ST_CTX]
    mov rcx, qword ptr [rax + CTX_ERR]
    mov rdx, qword ptr [rax + CTX_ERRCODE]
    mov qword ptr [r12 + DB_ERRMSG], rcx
    mov qword ptr [r12 + DB_ERRCODE], rdx
    xor eax, eax
    LEAVE
97: xor eax, eax
    mov edx, SQ_NOMEM
    LEAVE

# int _sql_bind_count(stmt)
FN _sql_bind_count
    mov rax, qword ptr [rdi + ST_NPARAM]
    ret

# int _sql_bind_index(stmt, ptr, len) — :name / @name / $name (with its
# prefix, as SQLite's sqlite3_bind_parameter_index)
# rbx stmt, r12 ptr, r13 len, r14 names, r15 index
FN _sql_bind_index
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, qword ptr [rbx + ST_PNAMES]
    test r14, r14
    jz 8f
    mov r15d, 1
1:  cmp r15, qword ptr [r14 + L_N]
    jae 8f
    mov rax, qword ptr [r14 + L_DATA]
    mov rax, qword ptr [rax + r15 * 8]
    test rax, rax
    jz 2f
    mov rdi, qword ptr [rax + TK_SRC]
    cmp qword ptr [rax + TK_SRC + 8], r13
    jne 2f
    mov rsi, r12
    mov rdx, r13
    call _mem_eq
    test rax, rax
    jnz 9f
2:  inc r15
    jmp 1b
8:  xor r15d, r15d
9:  mov rax, r15
    LEAVE

# err _sql_bind(stmt, idx, t, a, b)
FN _sql_bind
    cmp rsi, 1
    jl 8f
    cmp rsi, qword ptr [rdi + ST_NPARAM]
    jg 8f
    imul rax, rsi, SLOT_SIZE
    add rax, qword ptr [rdi + ST_PARAMS]
    mov qword ptr [rax], rdx
    mov qword ptr [rax + 8], rcx
    mov qword ptr [rax + 16], r8
    xor eax, eax
    ret
8:  mov eax, SQ_RANGE
    ret

# int _sql_column_count(stmt)
FN _sql_column_count
    mov rax, qword ptr [rdi + ST_NCOL]
    ret

# (ptr, len) _sql_column_name(stmt, i)
FN _sql_column_name
    mov rcx, rsi
    shl rcx, 4
    add rcx, qword ptr [rdi + ST_NAMES]
    mov rax, qword ptr [rcx]
    mov rdx, qword ptr [rcx + 8]
    ret

# (t,a,b) _sql_column(stmt, i) — never V_UNDEF, never a subtype (V_JSON)
FN _sql_column
    mov rax, qword ptr [rdi + ST_ROW]
    test rax, rax
    jz 8f
    imul rsi, rsi, SLOT_SIZE
    add rsi, rax
    mov rax, qword ptr [rsi]
    mov rdx, qword ptr [rsi + 8]
    mov rcx, qword ptr [rsi + 16]
    cmp rax, -1
    jne 1f
    mov eax, V_NULL
1:  cmp rax, V_JSON
    jne 2f
    mov eax, V_STR
2:  ret
8:  mov eax, V_NULL
    xor edx, edx
    xor ecx, ecx
    ret

# bool _sql_readonly(stmt)
FN _sql_readonly
    xor eax, eax
    cmp qword ptr [rdi + ST_KIND], STK_WRITE
    setne al
    ret

# void _sql_reset(stmt)
FN _sql_reset
    mov qword ptr [rdi + ST_STATE], 0
    mov qword ptr [rdi + ST_RS], 0
    mov qword ptr [rdi + ST_POS], 0
    mov qword ptr [rdi + ST_ROW], 0
    ret

# void _sql_finalize(stmt)
FN _sql_finalize
    ret

# int _sql_step(stmt)
# rbx stmt, r12 db, r13 error code
FN _sql_step
    ENTER
    mov rbx, rdi
    cmp qword ptr [rbx + ST_STATE], 0
    jne 50f
    call _sqlt_get                  # phase T: this thread's SQL block
    test rax, rax
    jz 98f
    STQ rbx, SQT_AP_ST, rax
    mov r12, qword ptr [rbx + ST_DB]
    STQ r12, SQT_AP_DB, rax
    mov qword ptr [r12 + DB_ERRMSG], 0
    mov qword ptr [r12 + DB_ERRCODE], 0
    mov rdi, rbx
    mov rsi, r12
    call begin_ctx
    mov qword ptr [rbx + ST_STATE], 1
    SQLT rax
    inc qword ptr [rax + SQT_GEN]
    SQL_CATCH 90f
    cmp qword ptr [rbx + ST_NOLOCK], 0
    jne 1f
    mov rdi, r12
    call read_lock
    test rax, rax
    jz 1f
    mov r13, rax
    mov rdi, rax
    call _sq_errstr
    mov rsi, rax
    mov rdi, r13
    call _sql_throw_code
1:  LDQ rbx, SQT_AP_ST
    mov rax, qword ptr [rbx + ST_KIND]
    cmp rax, STK_SELECT
    je 10f
    cmp rax, STK_PRAGMA
    je 20f
    cmp rax, STK_WRITE
    je 25f
    xor eax, eax                    # nothing to run
    jmp 30f
25: mov rdi, rbx                    # writes: Txn
    call _sqlw_run
    jmp 30f
10: mov rdi, qword ptr [rbx + ST_SEL]
    call _sql_run
    jmp 30f
20: mov rdi, qword ptr [rbx + ST_PSCHEMA]
    mov rax, rdi
    test rdi, rdi
    jz 30f
    mov rax, qword ptr [rbx + ST_PARG]
    xor esi, esi
    xor edx, edx
    test rax, rax
    jz 21f
    mov rsi, qword ptr [rax + TK_PTR]
    mov rdx, qword ptr [rax + TK_PTR + 8]
21: call _sql_pragma_run
30: LDQ rbx, SQT_AP_ST
    mov qword ptr [rbx + ST_RS], rax
    mov qword ptr [rbx + ST_POS], 0
    LDQ rdi, SQT_AP_DB
    mov rdi, qword ptr [rdi + DB_PAGER]
    call _pager_end_read
    LDQ rbx, SQT_AP_ST
50: mov rax, qword ptr [rbx + ST_RS]
    test rax, rax
    jz 60f
    mov rcx, qword ptr [rbx + ST_POS]
    cmp rcx, qword ptr [rax + RS_N]
    jae 60f
    mov rdx, qword ptr [rax + RS_ROWS]
    mov rdx, qword ptr [rdx + rcx * 8]
    mov qword ptr [rbx + ST_ROW], rdx
    inc rcx
    mov qword ptr [rbx + ST_POS], rcx
    mov eax, SQ_ROW
    LEAVE
60: mov qword ptr [rbx + ST_STATE], 2
    mov qword ptr [rbx + ST_ROW], 0
    mov eax, SQ_DONE
    LEAVE
98: mov eax, SQ_NOMEM               # no memory for the SQL block
    LEAVE
90: LDQ rbx, SQT_AP_ST
    cmp qword ptr [rbx + ST_KIND], STK_WRITE
    jne 91f
    mov rdi, rbx                    # undo as the conflict mode says
    call _sqlw_fail
91: LDQ rdi, SQT_AP_DB
    mov rdi, qword ptr [rdi + DB_PAGER]
    call _pager_end_read
    LDQ rbx, SQT_AP_ST
    LDQ r12, SQT_AP_DB
    lea rcx, [rbx + ST_CTX]
    mov rdx, qword ptr [rcx + CTX_ERR]
    mov rax, qword ptr [rcx + CTX_ERRCODE]
    mov qword ptr [r12 + DB_ERRMSG], rdx
    mov qword ptr [r12 + DB_ERRCODE], rax
    mov qword ptr [rbx + ST_STATE], 2
    mov qword ptr [rbx + ST_RS], 0
    LEAVE

# --------------------------------------------------------------------------
#  db:sql
# --------------------------------------------------------------------------

# len next_stmt(ptr, len) — leaf; bytes up to and excluding the next ';'
# outside quotes and comments (len when there is none)
# rcx index (x9), eax char (w10), r8 (x11), edx (w12), r9d quote (w13)
next_stmt:
    xor ecx, ecx
1:  cmp rcx, rsi
    jae 9f
    movzx eax, byte ptr [rdi + rcx]
    cmp eax, ';'
    je 9f
    cmp eax, '-'
    jne 3f
    lea r8, [rcx + 1]
    cmp r8, rsi
    jae 8f
    movzx edx, byte ptr [rdi + r8]
    cmp edx, '-'
    jne 8f
2:  inc rcx                         # -- to the end of the line
    cmp rcx, rsi
    jae 9f
    movzx eax, byte ptr [rdi + rcx]
    cmp eax, 10
    jne 2b
    jmp 8f
3:  cmp eax, '/'
    jne 5f
    lea r8, [rcx + 1]
    cmp r8, rsi
    jae 8f
    movzx edx, byte ptr [rdi + r8]
    cmp edx, '*'
    jne 8f
    add rcx, 2
4:  cmp rcx, rsi
    jae 9f
    movzx eax, byte ptr [rdi + rcx]
    inc rcx
    cmp eax, '*'
    jne 4b
    cmp rcx, rsi
    jae 9f
    movzx eax, byte ptr [rdi + rcx]
    cmp eax, '/'
    jne 4b
    jmp 8f
5:  mov r9d, eax                    # quotes: ' " ` and [ ]
    cmp eax, '['
    jne 51f
    mov r9d, ']'
    jmp 52f
51: cmp eax, 39
    je 52f
    cmp eax, 34
    je 52f
    cmp eax, 96
    jne 8f
52: inc rcx
6:  cmp rcx, rsi
    jae 9f
    movzx eax, byte ptr [rdi + rcx]
    cmp eax, r9d
    jne 7f
    cmp r9d, ']'
    je 8f
    lea r8, [rcx + 1]               # doubled quote
    cmp r8, rsi
    jae 8f
    movzx edx, byte ptr [rdi + r8]
    cmp edx, r9d
    jne 8f
    add rcx, 2
    jmp 6b
7:  inc rcx
    jmp 6b
8:  inc rcx
    jmp 1b
9:  mov rax, rcx
    ret

# int _sql_changes(db) / rowid _sql_last_insert_rowid(db) / _sql_total_changes(db)
FN _sql_changes
    mov rax, qword ptr [rdi + DB_CHANGES]
    ret
FN _sql_last_insert_rowid
    mov rax, qword ptr [rdi + DB_LASTID]
    ret
FN _sql_total_changes
    mov rax, qword ptr [rdi + DB_TOTAL]
    ret

# void print_changes(db) — PDO's rowCount() and lastInsertId() as run.php
# prints them
# rbx db, r12 the text so far
print_changes:
    ENTER
    mov rbx, rdi
    mov rdi, qword ptr [rbx + DB_CHANGES]
    call _sql_int_text
    mov rsi, rax                    # (rdx = len)
    LA rdi, l_chg1
    LA rcx, l_chg2
    call _sql_msg
    mov r12, rax
    mov rdi, qword ptr [rbx + DB_LASTID]
    call _sql_int_text
    mov rsi, rax
    mov rdi, r12
    LA rcx, l_chg3
    call _sql_msg
    mov r12, rax
    mov rdi, rax
    call _str_len
    mov rdx, rax
    mov rsi, r12
    mov edi, 1
    call _write_all
    LEAVE

# len stmt_len(ptr, len) — next_stmt, except that a CREATE TRIGGER runs
# to a ';' right after END (sqlite3_complete; run.php's split_sql)
# rbx ptr, r12 len, r13 scanned so far, r14 is a trigger
stmt_len:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    xor r13d, r13d
    call is_trigger
    mov r14, rax
1:  lea rdi, [rbx + r13]
    mov rsi, r12
    sub rsi, r13
    call next_stmt
    add r13, rax
    test r14, r14
    jz 9f
    cmp r13, r12
    jae 9f
    mov rdi, rbx                    # the word before the ';' is END?
    mov rsi, r13
    call last_word
    mov rdi, rax
    mov rsi, rdx
    LA rdx, l_kend
    call _sqlw_name_eq_cstr
    test rax, rax
    jnz 9f
    inc r13
    jmp 1b
9:  mov rax, r13
    LEAVE

# (ptr, len) next_word(ptr, len) — leaf: skip whitespace and comments;
# the identifier-like word there (len 0 when none). rcx = bytes consumed
# r8 index (x9), eax char (w10), r9 (x11), r10 word end (x12)
next_word:
    xor r8d, r8d
1:  cmp r8, rsi
    jae 8f
    movzx eax, byte ptr [rdi + r8]
    cmp eax, ' '
    jbe 2f
    cmp eax, '-'
    jne 3f
    lea r9, [r8 + 1]
    cmp r9, rsi
    jae 8f
    movzx r9d, byte ptr [rdi + r9]
    cmp r9d, '-'
    jne 8f
11: inc r8
    cmp r8, rsi
    jae 8f
    movzx eax, byte ptr [rdi + r8]
    cmp eax, 10
    jne 11b
2:  inc r8
    jmp 1b
3:  cmp eax, '/'
    jne 5f
    lea r9, [r8 + 1]
    cmp r9, rsi
    jae 8f
    movzx r9d, byte ptr [rdi + r9]
    cmp r9d, '*'
    jne 8f
    add r8, 2
31: lea r9, [r8 + 1]
    cmp r9, rsi
    jae 8f
    movzx eax, byte ptr [rdi + r8]
    movzx r9d, byte ptr [rdi + r9]
    inc r8
    cmp eax, '*'
    jne 31b
    cmp r9d, '/'
    jne 31b
    inc r8
    jmp 1b
5:  mov r10, r8                     # the word
6:  cmp r10, rsi
    jae 7f
    movzx eax, byte ptr [rdi + r10]
    cmp eax, '_'
    je 61f
    cmp eax, 0x80
    jae 61f
    lea r9d, [rax - '0']
    cmp r9d, 9
    jbe 61f
    mov r9d, eax
    or r9d, 0x20
    sub r9d, 'a'
    cmp r9d, 25
    ja 7f
61: inc r10
    jmp 6b
7:  lea rax, [rdi + r8]
    mov rdx, r10
    sub rdx, r8
    mov rcx, r10
    ret
8:  lea rax, [rdi + r8]
    xor edx, edx
    mov rcx, r8
    ret

# bool is_trigger(ptr, len) — CREATE [TEMP | TEMPORARY] TRIGGER
# rbx ptr, r12 len, r13:r14 the second word
is_trigger:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    call next_word
    add rbx, rcx
    sub r12, rcx
    mov rdi, rax
    mov rsi, rdx
    LA rdx, l_kcreate
    call _sqlw_name_eq_cstr
    test rax, rax
    jz 9f
    mov rdi, rbx
    mov rsi, r12
    call next_word
    add rbx, rcx
    sub r12, rcx
    mov r13, rax
    mov r14, rdx
    mov rdi, rax
    mov rsi, rdx
    LA rdx, l_ktrigger
    call _sqlw_name_eq_cstr
    test rax, rax
    jnz 9f
    mov rdi, r13
    mov rsi, r14
    LA rdx, l_ktemp
    call _sqlw_name_eq_cstr
    test rax, rax
    jnz 1f
    mov rdi, r13
    mov rsi, r14
    LA rdx, l_ktemporary
    call _sqlw_name_eq_cstr
    test rax, rax
    jz 9f
1:  mov rdi, rbx
    mov rsi, r12
    call next_word
    mov rdi, rax
    mov rsi, rdx
    LA rdx, l_ktrigger
    call _sqlw_name_eq_cstr
9:  LEAVE

# (ptr, len) last_word(ptr, len) — leaf: the identifier-like word ending
# the text (trailing whitespace skipped)
# r8 end (x9), r10 start (x12)
last_word:
    mov r8, rsi
1:  test r8, r8
    jz 3f
    movzx eax, byte ptr [rdi + r8 - 1]
    cmp eax, ' '
    ja 3f
    dec r8
    jmp 1b
3:  mov r10, r8
4:  test r10, r10
    jz 5f
    movzx eax, byte ptr [rdi + r10 - 1]
    or eax, 0x20
    sub eax, 'a'
    cmp eax, 25
    ja 5f
    dec r10
    jmp 4b
5:  lea rax, [rdi + r10]
    mov rdx, r8
    sub rdx, r10
    ret

# bool blank_stmt(ptr, len) — only whitespace and comments
blank_stmt:
    sub rsp, 8
    call _sql_lex
    xor ecx, ecx
    cmp qword ptr [rax + TK_TYPE], T_EOF
    sete cl
    mov eax, ecx
    add rsp, 8
    ret

# void print_line(t, a, b) — json_encode of the value, then "\n"
print_line:
    sub rsp, 8
    call _val_json
    mov rsi, rax
    mov edi, 1
    test rdx, rdx
    jz 1f
    call _write_all
1:  mov edi, 1
    LA rsi, l_nl
    mov edx, 1
    call _write_all
    add rsp, 8
    ret

# cstr _sql_sqlstate(code) — leaf: PDO's message prefix for a SQLite
# result code ("SQLSTATE[HY000]: General error: "), as pdo_sqlite maps them
FN _sql_sqlstate
    and edi, 0xff
    LA rax, l_st_tab
1:  mov rcx, qword ptr [rax]
    add rax, 16
    test rcx, rcx
    jz 2f
    cmp rcx, rdi
    jne 1b
    mov rax, qword ptr [rax - 8]
    ret
2:  LA rax, l_err1
    ret

# void print_error(db)
# rbx db, r12 message / array, r13 message, r14 its length;
# [rsp], [rsp + 8] the code's text
print_error:
    ENTER 16
    mov rbx, rdi
    mov rdi, qword ptr [rbx + DB_ERRCODE]
    call _sql_int_text
    mov qword ptr [rsp], rax
    mov qword ptr [rsp + 8], rdx
    mov rdi, qword ptr [rbx + DB_ERRCODE]
    call _sql_sqlstate
    mov rdi, rax
    mov rsi, qword ptr [rsp]
    mov rdx, qword ptr [rsp + 8]
    LA rcx, l_space
    call _sql_msg
    mov r12, rax
    mov r13, qword ptr [rbx + DB_ERRMSG]
    mov rdi, r13
    call _str_len
    mov rdx, rax
    mov rsi, r13
    mov rdi, r12
    xor ecx, ecx
    call _sql_msg
    mov r13, rax
    mov edi, 1
    call _arr_new
    mov r12, rax
    mov rdi, r13
    call _str_len
    mov r14, rax
    LA rdi, l_error
    call _str_len
    mov rcx, rax
    mov rdi, r12
    mov esi, V_STR
    LA rdx, l_error
    call _arr_slot
    mov qword ptr [rax], V_STR
    mov qword ptr [rax + 8], r13
    mov qword ptr [rax + 16], r14
    mov edi, V_ARRAY
    mov rsi, r12
    xor edx, edx
    call print_line
    LEAVE

# int _sql_cli(path, sql, len)
# rbx path, r12 sql (cursor), r13 len left, r14 heap copy, r15 db;
# locals: x24 statement length, x25 stmt, x26 rows array, x27 row array,
# x28 column, CL_SLOT the row's slot being filled
.equ CL_X24, 0
.equ CL_X25, 8
.equ CL_X26, 16
.equ CL_X27, 24
.equ CL_X28, 32
.equ CL_SLOT, 40
FN _sql_cli
    ENTER 48
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    call _sqlt_get                  # phase T: this thread's SQL block
    test rax, rax
    jz 97f
    # the text must outlive the per-statement arena resets
    lea rdi, [r13 + 1]
    call _heap_alloc
    test rax, rax
    jz 97f
    mov r14, rax
    mov rdi, rax
    mov rsi, r12
    mov rdx, r13
    call _mem_copy
    mov r12, r14
    mov rdi, rbx
    call _sql_open
    test rdx, rdx
    jnz 96f
    mov r15, rax                    # db
1:  test r13, r13
    jz 90f
    mov rdi, r12
    mov rsi, r13
    call stmt_len
    mov qword ptr [rsp + CL_X24], rax   # this statement's length
    call _arena_reset
    mov rdi, r12
    mov rsi, qword ptr [rsp + CL_X24]
    call blank_stmt
    test rax, rax
    jnz 80f
    mov rdi, r15
    mov rsi, r12
    mov rdx, qword ptr [rsp + CL_X24]
    call _sql_prepare
    test rdx, rdx
    jnz 70f
    mov qword ptr [rsp + CL_X25], rax   # stmt
    cmp qword ptr [rax + ST_NCOL], 0
    jne 2f
    mov rdi, rax                    # no columns: {"changes":N,"last_insert_id":"X"}
    call _sql_step
    cmp rax, SQ_DONE
    ja 70f
    cmp rax, SQ_ROW
    jb 70f
    mov rdi, r15
    call print_changes
    jmp 80f
2:  mov edi, 4                      # the rows: a list of column → value maps
    call _arr_new
    mov qword ptr [rsp + CL_X26], rax
3:  mov rdi, qword ptr [rsp + CL_X25]
    call _sql_step
    cmp rax, SQ_ROW
    je 4f
    cmp rax, SQ_DONE
    jne 70f
    mov edi, V_ARRAY
    mov rsi, qword ptr [rsp + CL_X26]
    xor edx, edx
    call print_line
    jmp 80f
4:  mov rax, qword ptr [rsp + CL_X25]
    mov rdi, qword ptr [rax + ST_NCOL]
    call _arr_new
    mov qword ptr [rsp + CL_X27], rax
    mov qword ptr [rsp + CL_X28], 0
5:  mov rax, qword ptr [rsp + CL_X25]
    mov rcx, qword ptr [rsp + CL_X28]
    cmp rcx, qword ptr [rax + ST_NCOL]
    jae 6f
    mov rdi, rax
    mov rsi, rcx
    call _sql_column_name
    mov rcx, rdx
    mov rdx, rax
    mov esi, V_STR
    mov rdi, qword ptr [rsp + CL_X27]
    call _arr_slot
    mov qword ptr [rsp + CL_SLOT], rax
    mov rdi, qword ptr [rsp + CL_X25]
    mov rsi, qword ptr [rsp + CL_X28]
    call _sql_column
    cmp rax, V_BLOB                 # PDO hands BLOBs over as strings
    jne 51f
    mov eax, V_STR
51: mov r8, qword ptr [rsp + CL_SLOT]
    mov qword ptr [r8], rax
    mov qword ptr [r8 + 8], rdx
    mov qword ptr [r8 + 16], rcx
    inc qword ptr [rsp + CL_X28]
    jmp 5b
6:  mov rdi, qword ptr [rsp + CL_X26]
    call _arr_push
    mov qword ptr [rax], V_ARRAY
    mov rcx, qword ptr [rsp + CL_X27]
    mov qword ptr [rax + 8], rcx
    mov qword ptr [rax + 16], 0
    jmp 3b
70: sub rsp, 512                    # an error line — on a fresh arena
    mov rsi, qword ptr [r15 + DB_ERRMSG]    # (an "out of memory" statement
    xor ecx, ecx                    # may have used all of it): the message
    test rsi, rsi                   # kept on the stack meanwhile
    jz 72f
71: cmp rcx, 511
    jae 72f
    movzx eax, byte ptr [rsi + rcx]
    mov byte ptr [rsp + rcx], al
    test al, al
    jz 73f
    inc rcx
    jmp 71b
72: mov byte ptr [rsp + rcx], 0
73: call _arena_reset
    mov qword ptr [r15 + DB_ERRMSG], rsp
    mov rdi, r15
    call print_error
    mov qword ptr [r15 + DB_ERRMSG], 0
    add rsp, 512
80: mov rax, qword ptr [rsp + CL_X24]   # past the ';'
    inc rax
    cmp rax, r13
    cmova rax, r13
    add r12, rax
    sub r13, rax
    jmp 1b
90: mov rdi, r15
    call _sql_close
    xor eax, eax
    LEAVE
96: mov rdi, rdx
    call _sq_errstr
    mov rbx, rax
    LSTR rdi, "db:sql: "
    call _eprint_cstr
    mov rdi, rbx
    call _eprint_cstr
    LA rdi, l_nl
    call _eprint_cstr
    mov eax, 1
    LEAVE
97: mov eax, 1
    LEAVE
