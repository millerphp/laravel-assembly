# ============================================================================
#  SQL write statements: preparation, the statement transaction and the
#  transaction statements (x86-64 port of Txn.arm64.s) — D4 part B.
#  Contract: framework/View/ENGINE.md, "SQL engine — writes".
#
#    void     _sqlw_prepare(st)     after parsing: RETURNING columns, PRAGMA
#                                   settings that answer with a row
#    ROWSET*  _sqlw_run(st)         first _sql_step of an STK_WRITE statement
#    void     _sqlw_fail(st)        _sql_step's error path: statement / transaction
#                                   rollback as the failing constraint's conflict
#                                   mode asks (ABORT, FAIL, ROLLBACK)
#
#  Every INSERT / UPDATE / DELETE / DDL statement runs inside a pager
#  savepoint (the statement journal): ABORT rolls back to it, FAIL keeps what
#  was done, ROLLBACK ends the transaction. Without BEGIN / SAVEPOINT the
#  statement is its own transaction (autocommit). BEGIN DEFERRED takes no
#  lock until the first write; SAVEPOINT names stack in DB_SAVEPTS (pager
#  savepoints are opened when the write transaction starts).
#
#  Register mapping: arm x19..x23 → rbx, r12, r13, r14, r15; x24..x26 live in
#  ENTER locals where a routine needs them (noted per routine).
# ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"
.include "sqlthread.inc"

.equ SP_MAX, 64                     # savepoint names kept (DB_SAVEPTS records)
.equ SPR_NAME, 0                    # heap copy
.equ SPR_LEN, 8
.equ SPR_LEVEL, 16                  # pager savepoint level, -1 = not opened yet
.equ SPR_DEFER, 24                  # deferred FK violations when it was opened
.equ SPR_SIZE, 32

SECTION_CSTRING
l_nested:   .asciz "cannot start a transaction within a transaction"
l_nocommit: .asciz "cannot commit - no transaction is active"
l_noroll:   .asciz "cannot rollback - no transaction is active"
l_nosp:     .asciz "no such savepoint: "
l_fk:       .asciz "FOREIGN KEY constraint failed"

SECTION_TEXT

# pager pg() — leaf (rax)
pg:
    LDQ rax, SQT_DB
    mov rax, qword ptr [rax + DB_PAGER]
    ret

# void check(err) — a pager error becomes the statement's
check:
    test rdi, rdi
    jnz 1f
    ret
1:  push rbx                        # rsp 16-aligned
    mov rbx, rdi
    call _sq_errstr
    mov rsi, rax
    mov rdi, rbx
    call _sql_throw_code

# --------------------------------------------------------------------------
#  prepare
# --------------------------------------------------------------------------

# void _sqlw_prepare(st)
#   rbx st, r12 WS*, r13 TB* (target / new column's table), r14 SEL* / column
FN _sqlw_prepare
    ENTER
    mov rbx, rdi
    mov r12, qword ptr [rbx + ST_SEL]   # WS*
    test r12, r12
    jz 20f                          # PRAGMA x = v
    mov rax, qword ptr [r12 + WS_KIND]
    cmp rax, WSK_ADDCOL
    je 30f
    cmp rax, WSK_DELETE
    ja 9f
    cmp qword ptr [r12 + WS_RET], 0
    je 9f
    # RETURNING: SELECT <list> FROM target [AS alias]
    mov rdi, r12
    call _dw_target
    mov r13, rax
    mov rdi, qword ptr [r13 + TB_NAME]
    mov rsi, qword ptr [r13 + TB_NAME + 8]
    mov rdx, qword ptr [r12 + WS_ALIAS]
    mov rcx, qword ptr [r12 + WS_ALIAS + 8]
    test rdx, rdx
    jnz 1f
    mov rdx, rdi
    mov rcx, rsi
1:  xor r8d, r8d
    call _dw_src
    mov rsi, rax
    xor edi, edi
    call _list_push
    mov rdi, rax
    mov rsi, qword ptr [r12 + WS_RET]
    call _dw_sel
    mov r14, rax
    mov rdi, rax
    call _sql_resolve
    mov qword ptr [r12 + WS_PLAN], r14
    mov rax, qword ptr [r14 + SL_NCOL]
    mov qword ptr [rbx + ST_NCOL], rax
    mov rax, qword ptr [r14 + SL_NAMES]
    mov qword ptr [rbx + ST_NAMES], rax
    jmp 9f
20: mov rdi, rbx                    # PRAGMA x = v: some answer with a row
    mov rsi, r12
    call _sqlw_pragma_prepare
9:  LEAVE
30: # ALTER TABLE ADD COLUMN: SQLite's check query (NOT NULL, CHECK,
    # generated, STRICT) gives the statement a result column (no rows)
    mov r13, qword ptr [r12 + WS_AUX]
    mov r14, qword ptr [r13 + TB_COLS]
    mov rax, qword ptr [r14 + CO_FLAGS]
    test rax, COF_GEN
    jnz 31f
    test rax, COF_NOTNULL
    jz 32f
    cmp qword ptr [r14 + CO_DFLT], 0
    je 31f
32:
    cmp qword ptr [r13 + TB_CHECKS], 0
    jne 31f
    mov rdi, qword ptr [r12 + WS_NAME]
    mov rsi, qword ptr [r12 + WS_NAME + 8]
    call _sql_find_table
    test rax, rax
    jz 9b
    cmp qword ptr [rax + TB_CHECKS], 0
    jne 31f
    test qword ptr [rax + TB_FLAGS], TBF_STRICT
    jz 9b
31: mov qword ptr [rbx + ST_NCOL], 1
    mov edi, 16
    call _sql_alloc
    mov qword ptr [rbx + ST_NAMES], rax
    LEAVE

# --------------------------------------------------------------------------
#  the statement transaction
# --------------------------------------------------------------------------

# void _sqlw_begin_write() — a write transaction (and the pager savepoints
# of SAVEPOINTs named before it)
#   rbx db, r12 pager, r13 records, r14 index, r15 record; [rsp] level (x24)
FN _sqlw_begin_write
    ENTER 16
    LDQ rbx, SQT_DB
    mov r12, qword ptr [rbx + DB_PAGER]
    cmp qword ptr [r12 + PG_TXN], 0
    jne 5f
    mov rdi, r12
    call _pager_begin_write
    mov rdi, rax
    call check
5:  mov r13, qword ptr [rbx + DB_SAVEPTS]   # pending savepoints
    xor r14d, r14d
6:  cmp r14, qword ptr [rbx + DB_NSP]
    jae 9f
    imul r15, r14, SPR_SIZE
    add r15, r13
    inc r14
    cmp qword ptr [r15 + SPR_LEVEL], 0
    jge 6b
    mov rdi, r12
    call _pager_savepoint_open
    mov qword ptr [rsp], rax
    mov rdi, rdx
    call check
    mov rax, qword ptr [rsp]
    mov qword ptr [r15 + SPR_LEVEL], rax
    jmp 6b
9:  LEAVE

# ROWSET* _sqlw_run(st)
#   rbx st, r12 WS*, r13 db, r14 kind, r15 savepoint record / index;
#   [rsp] the result / level (x24)
FN _sqlw_run
    ENTER 16
    mov rbx, rdi
    mov r12, qword ptr [rbx + ST_SEL]
    LDQ r13, SQT_DB
    call _dw_reset
    SQLT rax
    mov qword ptr [rax + SQT_TX_SP], -1
    mov qword ptr [rax + SQT_TX_AUTO], 0
    mov qword ptr [rax + SQT_TX_DDL], 0
    mov qword ptr [rax + SQT_DW_OUTER], 0
    test r12, r12
    jz 50f                          # PRAGMA x = v (ST_SEL 0)
    mov r14, qword ptr [r12 + WS_KIND]
    cmp r14, WSK_BEGIN
    je 40f
    cmp r14, WSK_COMMIT
    je 41f
    cmp r14, WSK_ROLLBACK
    je 42f
    cmp r14, WSK_SAVEPOINT
    je 43f
    cmp r14, WSK_RELEASE
    je 44f
    cmp r14, WSK_ROLLBACKTO
    je 45f
    cmp r14, WSK_PRAGMA
    je 50f
    cmp r14, WSK_NOOP
    je 60f
    # INSERT / UPDATE / DELETE / DDL: the statement transaction
    xor eax, eax
    cmp qword ptr [r13 + DB_INTXN], 0
    sete al
    STQ rax, SQT_TX_AUTO, rcx
    call _sqlw_begin_write
    call pg
    mov rdi, rax
    call _pager_savepoint_open
    mov r15, rax
    mov rdi, rdx
    call check
    STQ r15, SQT_TX_SP, rcx
    cmp r14, WSK_DELETE
    ja 20f
    mov rax, qword ptr [r12 + WS_PLAN]  # RETURNING
    test rax, rax
    jz 10f
    STQ rax, SQT_DW_RSEL, rcx
    mov rdi, qword ptr [rax + SL_NCOL]
    call _rs_new
    STQ rax, SQT_DW_RET, rcx
10: mov rdi, r12
    cmp r14, WSK_INSERT
    jne 11f
    call _dw_insert
    jmp 15f
11: cmp r14, WSK_UPDATE
    jne 12f
    call _dw_update
    jmp 15f
12: call _dw_delete
15: mov qword ptr [rsp], rax
    call _dw_autoinc_flush
    call _dw_fk_stmt_end            # immediate foreign keys: at the end
    LDQ rax, SQT_DW_NCHG
    mov qword ptr [r13 + DB_CHANGES], rax
    LDQ rax, SQT_DW_TCHG               # (total_changes: trigger rows too)
    add qword ptr [r13 + DB_TOTAL], rax
    jmp 30f
20: SQLT rax
    mov qword ptr [rax + SQT_TX_DDL], 1
    mov rdi, r12
    call _sqlw_ddl
    mov qword ptr [rsp], 0
30: # done: release the statement savepoint; autocommit
    call pg
    mov rdi, rax
    LDQ rsi, SQT_TX_SP
    call _pager_savepoint_release
    mov rdi, rax
    call check
    SQLT rax
    mov qword ptr [rax + SQT_TX_SP], -1
    cmp qword ptr [rax + SQT_TX_AUTO], 0
    je 31f
    call commit_now
31: mov rax, qword ptr [rsp]
    LEAVE

40: # BEGIN [DEFERRED | IMMEDIATE | EXCLUSIVE]
    cmp qword ptr [r13 + DB_INTXN], 0
    jne 90f
    cmp qword ptr [r12 + WS_AUX], K_DEFERRED
    je 401f
    call _sqlw_begin_write
401: mov qword ptr [r13 + DB_INTXN], 1
    jmp 60f
41: # COMMIT / END
    cmp qword ptr [r13 + DB_INTXN], 0
    je 91f
    cmp qword ptr [r13 + DB_DEFERFK], 0
    jg 94f
    call commit_now
    jmp 60f
42: # ROLLBACK
    cmp qword ptr [r13 + DB_INTXN], 0
    je 92f
    call rollback_all
    jmp 60f
43: # SAVEPOINT name
    cmp qword ptr [r13 + DB_INTXN], 0
    jne 431f
    mov qword ptr [r13 + DB_INTXN], 2   # a transaction started by SAVEPOINT
431: cmp qword ptr [r13 + DB_SAVEPTS], 0
    jne 432f
    mov edi, SP_MAX * SPR_SIZE
    call _heap_alloc
    mov qword ptr [r13 + DB_SAVEPTS], rax
432: mov rax, qword ptr [r13 + DB_NSP]
    cmp rax, SP_MAX
    jae 60f
    imul r15, rax, SPR_SIZE
    add r15, qword ptr [r13 + DB_SAVEPTS]
    inc rax
    mov qword ptr [r13 + DB_NSP], rax
    mov rsi, qword ptr [r12 + WS_NAME2 + 8]  # the name, kept in the heap
    mov qword ptr [r15 + SPR_LEN], rsi
    lea rdi, [rsi + 1]
    call _heap_alloc
    mov qword ptr [r15 + SPR_NAME], rax
    mov rdi, rax
    mov rsi, qword ptr [r12 + WS_NAME2]
    mov rdx, qword ptr [r12 + WS_NAME2 + 8]
    call _mem_copy
    mov rax, qword ptr [r13 + DB_DEFERFK]
    mov qword ptr [r15 + SPR_DEFER], rax
    mov qword ptr [r15 + SPR_LEVEL], -1
    call pg
    cmp qword ptr [rax + PG_TXN], 0
    je 60f
    mov rdi, rax
    call _pager_savepoint_open
    mov qword ptr [rsp], rax
    mov rdi, rdx
    call check
    mov rax, qword ptr [rsp]
    mov qword ptr [r15 + SPR_LEVEL], rax
    jmp 60f
44: # RELEASE name
    mov rdi, r12
    call sp_find
    mov r15, rax                    # index
    test r15, r15
    jnz 441f
    cmp qword ptr [r13 + DB_INTXN], 2   # the outermost of a SAVEPOINT transaction
    jne 441f
    cmp qword ptr [r13 + DB_DEFERFK], 0
    jg 94f
    call commit_now
    jmp 60f
441: imul rax, r15, SPR_SIZE
    add rax, qword ptr [r13 + DB_SAVEPTS]
    mov rsi, qword ptr [rax + SPR_LEVEL]
    test rsi, rsi
    js 442f
    mov qword ptr [rsp], rsi
    call pg
    mov rdi, rax
    mov rsi, qword ptr [rsp]
    call _pager_savepoint_release
    mov rdi, rax
    call check
442: mov rdi, r15
    call sp_pop_to
    jmp 60f
45: # ROLLBACK TO name
    mov rdi, r12
    call sp_find
    mov r15, rax
    imul rcx, r15, SPR_SIZE
    add rcx, qword ptr [r13 + DB_SAVEPTS]
    mov rax, qword ptr [rcx + SPR_DEFER]
    mov qword ptr [r13 + DB_DEFERFK], rax
    mov rsi, qword ptr [rcx + SPR_LEVEL]
    test rsi, rsi
    js 451f
    mov qword ptr [rsp], rsi
    call pg
    mov rdi, rax
    mov rsi, qword ptr [rsp]
    call _pager_savepoint_rollback
    mov rdi, rax
    call check
451: lea rdi, [r15 + 1]
    call sp_pop_to
    call schema_dirty
    jmp 60f
50: mov rdi, rbx
    mov rsi, r12
    call _sqlw_pragma_run
    mov qword ptr [rsp], rax
    jmp 31b
60: xor eax, eax
    LEAVE
90: LA rdi, l_nested
    call _sql_throw
91: LA rdi, l_nocommit
    call _sql_throw
92: LA rdi, l_noroll
    call _sql_throw
94: mov edi, 19
    LA rsi, l_fk
    call _sql_throw_code

# void schema_dirty() — the cached tables may be stale (after a rollback)
schema_dirty:
    sub rsp, 8
    LDQ rdi, SQT_DB
    call _sql_resolve_reset
    add rsp, 8
    ret

# int sp_find(ws) — the newest savepoint named WS_NAME2 (throws when none)
#   rbx ws, r12 db, r13 index, r14 record
sp_find:
    ENTER
    mov rbx, rdi
    LDQ r12, SQT_DB
    mov r13, qword ptr [r12 + DB_NSP]
1:  test r13, r13
    jz 90f
    dec r13
    imul r14, r13, SPR_SIZE
    add r14, qword ptr [r12 + DB_SAVEPTS]
    mov rdi, qword ptr [r14 + SPR_NAME]
    mov rsi, qword ptr [r14 + SPR_LEN]
    mov rdx, qword ptr [rbx + WS_NAME2]
    mov rcx, qword ptr [rbx + WS_NAME2 + 8]
    call _sqlw_name_eq
    test rax, rax
    jz 1b
    mov rax, r13
    LEAVE
90: LA rdi, l_nosp
    mov rsi, qword ptr [rbx + WS_NAME2]
    mov rdx, qword ptr [rbx + WS_NAME2 + 8]
    xor ecx, ecx
    call _sql_msg
    mov rdi, rax
    call _sql_throw

# void sp_pop_to(n) — keep the first n savepoints
#   rbx n, r12 db
sp_pop_to:
    ENTER
    mov rbx, rdi
    LDQ r12, SQT_DB
1:  mov rax, qword ptr [r12 + DB_NSP]
    cmp rax, rbx
    jbe 9f
    dec rax
    mov qword ptr [r12 + DB_NSP], rax
    imul rax, rax, SPR_SIZE
    add rax, qword ptr [r12 + DB_SAVEPTS]
    mov rdi, qword ptr [rax + SPR_NAME]
    call _heap_free
    jmp 1b
9:  LEAVE

# void commit_now() — commit the write transaction (if any); the
# connection is in autocommit mode again
#   rbx db, r12 pager
commit_now:
    ENTER
    LDQ rbx, SQT_DB
    mov r12, qword ptr [rbx + DB_PAGER]
    cmp qword ptr [r12 + PG_TXN], 0
    je 1f
    cmp qword ptr [rbx + DB_DEFERFK], 0  # deferred foreign keys (autocommit too)
    jg 90f
    mov rdi, r12
    call _pager_commit
    mov rdi, rax
    call check
1:  mov qword ptr [rbx + DB_INTXN], 0
    mov qword ptr [rbx + DB_DEFERFK], 0
    xor edi, edi
    call sp_pop_to
    LEAVE
90: mov edi, 19
    LA rsi, l_fk
    call _sql_throw_code

# void rollback_all()
#   rbx db
rollback_all:
    ENTER
    LDQ rbx, SQT_DB
    call pg
    mov rdi, rax
    call _pager_rollback
    mov qword ptr [rbx + DB_INTXN], 0
    mov qword ptr [rbx + DB_DEFERFK], 0
    xor edi, edi
    call sp_pop_to
    call schema_dirty
    LEAVE

# void _sqlw_fail(st) — after an error: undo what the statement did as its
# conflict mode says, end an autocommit transaction
#   rbx db, r12 pager, r13 conflict mode, r14 statement savepoint level
FN _sqlw_fail
    ENTER
    LDQ rbx, SQT_DB
    mov r12, qword ptr [rbx + DB_PAGER]
    LDQ r13, SQT_DW_OE
    SQLT rax
    mov qword ptr [rax + SQT_DW_OE], 0
    mov qword ptr [rax + SQT_DW_DEPTH], 0
    mov qword ptr [rax + SQT_DW_OUTER], 0
    cmp qword ptr [r12 + PG_TXN], 0
    je 90f
    LDQ r14, SQT_TX_SP
    test r14, r14
    js 50f                          # not a statement that writes
    cmp r13, OE_ROLLBACK
    jne 10f
    call rollback_all
    mov qword ptr [rbx + DB_CHANGES], 0
    jmp 90f
10: cmp r13, OE_FAIL
    je 20f
    mov rdi, r12                    # ABORT: undo the statement
    mov rsi, r14
    call _pager_savepoint_rollback
    SQLT rax                        # (a run-time error: changes() = 0)
    cmp qword ptr [rax + SQT_DW_ROWS_DONE], 0
    je 11f
    mov qword ptr [rbx + DB_CHANGES], 0
11: SQLT rax
    cmp qword ptr [rax + SQT_TX_DDL], 0
    je 21f
    call schema_dirty
    jmp 21f
20: LDQ rax, SQT_DW_NCHG               # FAIL: what was done stays
    mov qword ptr [rbx + DB_CHANGES], rax
    LDQ rax, SQT_DW_TCHG
    add qword ptr [rbx + DB_TOTAL], rax
21: mov rdi, r12
    mov rsi, r14
    call _pager_savepoint_release
    SQLT rax
    cmp qword ptr [rax + SQT_TX_AUTO], 0
    je 90f
    cmp r13, OE_FAIL
    jne 30f
    mov rdi, r12                    # autocommit FAIL: commit the part done
    call _pager_commit
    test rax, rax
    jz 31f
30: mov rdi, r12
    call _pager_rollback
31: mov qword ptr [rbx + DB_INTXN], 0
    mov qword ptr [rbx + DB_DEFERFK], 0
    jmp 90f
50: SQLT rax                        # failed around the statement savepoint
    cmp qword ptr [rax + SQT_TX_AUTO], 0
    je 90f                          # (autocommit commit: deferred FKs, busy)
    mov rdi, r12
    call _pager_rollback
    mov qword ptr [rbx + DB_INTXN], 0
    mov qword ptr [rbx + DB_DEFERFK], 0
    mov qword ptr [rbx + DB_CHANGES], 0
    call schema_dirty
90: SQLT rax
    mov qword ptr [rax + SQT_TX_SP], -1
    mov qword ptr [rax + SQT_TX_AUTO], 0
    LEAVE

# --------------------------------------------------------------------------
#  PRAGMA settings
# --------------------------------------------------------------------------

.equ W_FK, 1
.equ W_UV, 2
.equ W_AID, 3
.equ W_JM, 4
.equ W_BT, 5
.equ W_SYNC, 6
.equ W_LEG, 7
.equ W_RT, 8
.equ W_CS, 9                        # M: cache_size (per connection: the pager)

SECTION_CONST
.p2align 3
l_wpragmas:                         # name, id, result column (0 = none on set)
    .quad l_wp1, W_FK, 0
    .quad l_wp2, W_UV, 0
    .quad l_wp3, W_AID, 0
    .quad l_wp4, W_JM, l_wp4
    .quad l_wp5, W_BT, l_wc5
    .quad l_wp6, W_SYNC, l_wp6
    .quad l_wp7, W_LEG, l_wp7
    .quad l_wp8, W_RT, l_wp8
    .quad l_wp9, W_CS, l_wp9
    .quad 0, 0, 0
l_jmodes: .quad l_jm0, l_jm1, l_jm2, l_jm3, l_jm4, l_jm5, 0

SECTION_CSTRING
l_wp1: .asciz "foreign_keys"
l_wp2: .asciz "user_version"
l_wp3: .asciz "application_id"
l_wp4: .asciz "journal_mode"
l_wp5: .asciz "busy_timeout"
l_wc5: .asciz "timeout"
l_wp6: .asciz "synchronous"
l_wp7: .asciz "legacy_alter_table"
l_wp8: .asciz "recursive_triggers"
l_wp9: .asciz "cache_size"
l_jm0: .asciz "delete"
l_jm1: .asciz "truncate"
l_jm2: .asciz "persist"
l_jm3: .asciz "memory"
l_jm4: .asciz "wal"
l_jm5: .asciz "off"
l_on:  .asciz "on"
l_yes: .asciz "yes"
l_true: .asciz "true"
l_full: .asciz "full"
l_normal: .asciz "normal"
l_extra: .asciz "extra"

SECTION_TEXT

# (id, col_cstr) wp_find(st) — the setting a PRAGMA statement names | 0
#   rbx name ptr, r12 name len, r13 table entry
wp_find:
    ENTER
    mov rax, qword ptr [rdi + ST_PRAGMA]
    mov rbx, qword ptr [rax + TK_PTR]
    mov r12, qword ptr [rax + TK_LEN]
    LA r13, l_wpragmas
1:  mov rdx, qword ptr [r13]
    test rdx, rdx
    jz 8f
    mov rdi, rbx
    mov rsi, r12
    call _sqlw_name_eq_cstr
    test rax, rax
    jnz 2f
    add r13, 24
    jmp 1b
2:  mov rax, qword ptr [r13 + 8]
    mov rdx, qword ptr [r13 + 16]
    LEAVE
8:  xor eax, eax
    xor edx, edx
    LEAVE

# void wp_cols(st, col_cstr) — one result column
#   rbx st, r12 col, r13 names
wp_cols:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov qword ptr [rbx + ST_NCOL], 1
    mov edi, 16
    call _sql_alloc
    mov qword ptr [rbx + ST_NAMES], rax
    mov r13, rax
    mov rdi, r12
    call _str_len
    mov qword ptr [r13], r12
    mov qword ptr [r13 + 8], rax
    LEAVE

# bool _sqlw_pragma_read(st) — PRAGMA name (no value) for a setting kept
# here: the statement runs through _sqlw_run (ST_SEL 0)
#   rbx st
FN _sqlw_pragma_read
    ENTER
    mov rbx, rdi
    call wp_find
    cmp rax, W_JM
    jb 8f
    mov qword ptr [rbx + ST_KIND], STK_WRITE
    mov rdi, rbx
    mov rsi, rdx
    call wp_cols
    mov eax, 1
    LEAVE
8:  xor eax, eax
    LEAVE

# void _sqlw_pragma_prepare(st) — PRAGMA name = value
#   rbx st
FN _sqlw_pragma_prepare
    ENTER
    mov rbx, rdi
    call wp_find
    test rdx, rdx
    jz 9f
    cmp rax, W_SYNC
    jae 9f
    mov rdi, rbx
    mov rsi, rdx
    call wp_cols
9:  LEAVE

# (value, ok) parg_int(tok) — integer, on/off/yes/no/true/false,
# full/normal/extra, numeric text
#   rbx tok, r12 ptr (the sign operator), r13 len, r14 table entry
parg_int:
    ENTER
    mov rbx, rdi
    cmp qword ptr [rbx + TK_TYPE], T_OP # a sign: the number follows
    jne 0f
    mov r12, qword ptr [rbx + TK_AUX]
    lea rdi, [rbx + TK_SIZE]
    call parg_int
    mov rcx, rax
    neg rcx
    cmp r12, O_MINUS
    cmove rax, rcx
    LEAVE
0:  cmp qword ptr [rbx + TK_TYPE], T_INT
    jne 1f
    mov rax, qword ptr [rbx + TK_AUX]
    mov edx, 1
    LEAVE
1:  mov r12, qword ptr [rbx + TK_PTR]
    mov r13, qword ptr [rbx + TK_LEN]
    LA r14, l_bools
2:  mov rdx, qword ptr [r14]
    test rdx, rdx
    jz 5f
    mov rdi, r12
    mov rsi, r13
    call _sqlw_name_eq_cstr
    test rax, rax
    jnz 3f
    add r14, 16
    jmp 2b
3:  mov rax, qword ptr [r14 + 8]
    mov edx, 1
    LEAVE
5:  mov edi, V_STR                  # numeric text
    mov rsi, r12
    mov rdx, r13
    mov ecx, AFF_INTEGER
    call _sql_affinity
    xor ecx, ecx
    cmp rax, V_INT
    sete cl
    mov rax, rdx
    mov rdx, rcx
    LEAVE

SECTION_CONST
.p2align 3
l_bools:
    .quad l_on, 1, l_yes, 1, l_true, 1, l_full, 2, l_normal, 1, l_extra, 3
    .quad l_off_, 0, l_no_, 0, l_false_, 0, 0, 0
SECTION_CSTRING
l_off_: .asciz "off"
l_no_: .asciz "no"
l_false_: .asciz "false"
SECTION_TEXT

# ROWSET* one_row(t, a, b) — one row, one column
#   rbx t, r12 a, r13 b, r14 rowset
one_row:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov edi, 1
    call _rs_new
    mov r14, rax
    mov rdi, rax
    call _rs_push
    mov qword ptr [rax], rbx
    mov qword ptr [rax + 8], r12
    mov qword ptr [rax + 16], r13
    mov rax, r14
    LEAVE

# ROWSET* _sqlw_pragma_run(st, ws) — set (and / or report) a setting;
# unknown settings do nothing
#   rbx st, r12 db, r13 id, r14 argument token, r15 value / mode ptr;
#   [rsp] meta offset / mode len (x24), [rsp+8] autocommit flag (x25),
#   [rsp+16] mode index (x26)
FN _sqlw_pragma_run
    ENTER 32
    mov rbx, rdi
    LDQ r12, SQT_DB
    call wp_find
    mov r13, rax
    test r13, r13
    jz 90f
    mov r14, qword ptr [rbx + ST_PARG]
    test r14, r14
    jz 50f                          # a read
    cmp r13, W_JM
    je 30f
    mov rdi, r14
    call parg_int
    test rdx, rdx
    jz 90f
    mov r15, rax
    cmp r13, W_FK
    jne 2f
    cmp qword ptr [r12 + DB_INTXN], 0   # (no effect inside a transaction)
    jne 90f
    xor eax, eax
    test r15, r15
    setne al
    mov qword ptr [r12 + DB_FKON], rax
    jmp 90f
2:  cmp r13, W_AID
    ja 10f
    mov qword ptr [rsp], 60         # user_version / application_id
    jne 3f
    mov qword ptr [rsp], 68
3:  xor eax, eax
    cmp qword ptr [r12 + DB_INTXN], 0
    sete al
    mov qword ptr [rsp + 8], rax
    call _sqlw_begin_write
    call pg
    mov rdi, rax
    mov rsi, qword ptr [rsp]
    mov rdx, r15
    call _pager_set_meta
    mov rdi, rax
    call check
    cmp qword ptr [rsp + 8], 0
    je 90f
    call commit_now
    jmp 90f
10: cmp r13, W_CS
    jne 14f
    movsxd r15, r15d                # sqlite3Atoi: an int
    call pg
    mov qword ptr [rax + PG_CACHESZ], r15
    mov qword ptr [rax + PG_CACHESET], 1
    mov rdi, rax
    call _pager_cache_budget
    jmp 90f
14: cmp r13, W_BT
    jne 11f
    test r15, r15
    jns 101f
    xor r15d, r15d
101: mov qword ptr [r12 + DB_BUSYTO], r15
    mov rax, qword ptr [r12 + DB_PAGER] # phase T: the pager's busy handler
    mov qword ptr [rax + PG_BUSYTO], r15
    jmp 50f
11: cmp r13, W_SYNC
    jne 12f
    cmp r15, 3
    ja 90f
    mov qword ptr [r12 + DB_SYNC], r15
    jmp 90f
12: xor eax, eax
    test r15, r15
    setne al
    mov r15, rax
    cmp r13, W_LEG
    jne 13f
    mov qword ptr [r12 + DB_LEGACY], r15
    jmp 90f
13: mov qword ptr [r12 + DB_RECTRIG], r15
    jmp 90f
30: mov r15, qword ptr [r14 + TK_PTR]   # journal_mode = <mode>
    mov rax, qword ptr [r14 + TK_LEN]
    mov qword ptr [rsp], rax
    mov qword ptr [rsp + 16], 0
31: mov rcx, qword ptr [rsp + 16]
    LA rax, l_jmodes
    mov rdx, qword ptr [rax + rcx*8]
    test rdx, rdx
    jz 50f                          # unknown: reports the current one
    mov rdi, r15
    mov rsi, qword ptr [rsp]
    call _sqlw_name_eq_cstr
    test rax, rax
    jnz 32f
    inc qword ptr [rsp + 16]
    jmp 31b
32: mov rax, qword ptr [rsp + 16]
    cmp rax, 4                      # WAL is not supported: stays as is
    je 50f
    mov qword ptr [r12 + DB_JMODE], rax
50: # the value
    cmp r13, W_JM
    jne 51f
    mov rax, qword ptr [r12 + DB_JMODE]
    LA rcx, l_jmodes
    mov r15, qword ptr [rcx + rax*8]
    mov rdi, r15
    call _str_len
    mov rdx, rax
    mov rsi, r15
    mov edi, V_STR
    call one_row
    LEAVE
51: cmp r13, W_CS
    jne 53f
    call pg
    mov rdi, rax
    call _pager_cache_size
    mov rsi, rax
    jmp 52f
53: mov rsi, qword ptr [r12 + DB_BUSYTO]
    cmp r13, W_BT
    je 52f
    mov rsi, qword ptr [r12 + DB_SYNC]
    cmp r13, W_SYNC
    je 52f
    mov rsi, qword ptr [r12 + DB_LEGACY]
    cmp r13, W_LEG
    je 52f
    mov rsi, qword ptr [r12 + DB_RECTRIG]
    cmp r13, W_RT
    jne 90f
52: mov edi, V_INT
    xor edx, edx
    call one_row
    LEAVE
90: xor eax, eax
    LEAVE
