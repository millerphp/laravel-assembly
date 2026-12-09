# ============================================================================
#  SQL parser, write statements (x86-64 port of ParseW.arm64.s) — D4 part B.
#  Continues Parser's recursive descent (its helpers are exported as _psx_*)
#  for everything that is not a query: INSERT / REPLACE (VALUES, SELECT,
#  DEFAULT VALUES, upsert, RETURNING), UPDATE (SET, FROM, RETURNING), DELETE,
#  CREATE TABLE / INDEX / VIEW / TRIGGER, DROP, ALTER TABLE, transactions and
#  savepoints.
#  Contract: framework/View/ENGINE.md, "SQL engine — writes"; layouts: sql.inc
#  (WS_*, US_*, UP_*, TR_*).
#
#    WS*    _sqlw_parse()            at the statement's first token
#    node*  _sqlw_parse_raise()      RAISE(...) inside a trigger program
#
#  Register mapping (every function, unless its header says otherwise):
#  arm x19 = rbx, x20 = r12, x21 = r13, x22 = r14, x23 = r15; x24 / x25 /
#  x26 live in ENTER locals [rsp + X24] / [rsp + X25] / [rsp + X26]. The
#  _psx_* helpers are called as plain SysV functions (caller-saved registers
#  assumed clobbered); (ptr, len) results come back in rax, rdx.
# ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"
.include "sqlthread.inc"

.equ X24, 0
.equ X25, 8
.equ X26, 16

SECTION_CSTRING
l_temp:     .asciz "temporary objects are not supported"
l_explain:  .asciz "EXPLAIN is not supported"
l_vecn1:    .asciz " columns assigned "
l_vecn2:    .asciz " values"
l_strict:   .asciz "STRICT"
l_rowvec:   .asciz "row value misused"
l_empty:    .asciz ""

SECTION_TEXT

# WS* pw_new(kind)
pw_new:
    push rbx
    mov rbx, rdi
    mov edi, WS_SIZE
    call _sql_alloc
    mov qword ptr [rax + WS_KIND], rbx
    pop rbx
    ret

# tok* tok_at(k) — leaf: the token k positions ahead (stops at T_EOF)
tok_at:
    LDQ rax, SQT_PS_TOK
1:  test rdi, rdi
    jz 2f
    cmp qword ptr [rax + TK_TYPE], 0
    je 2f
    add rax, TK_SIZE
    dec rdi
    jmp 1b
2:  ret

# kw tok_kw(tok) — leaf: its keyword id, 0 when not a keyword
tok_kw:
    cmp qword ptr [rdi + TK_TYPE], T_ID
    jne 1f
    mov rax, qword ptr [rdi + TK_AUX]
    ret
1:  xor eax, eax
    ret

# (end) trim_end(start, end) — leaf: back over white space
trim_end:
1:  cmp rsi, rdi
    jbe 9f
    movzx eax, byte ptr [rsi - 1]
    cmp eax, 32
    je 2f
    sub eax, 9
    cmp eax, 4
    ja 9f
2:  dec rsi
    jmp 1b
9:  mov rax, rsi
    ret

# --------------------------------------------------------------------------
#  entry
# --------------------------------------------------------------------------

# WS* _sqlw_parse()
#   rbx WITH list, then the statement; r12 its first keyword
FN _sqlw_parse
    ENTER
    xor ebx, ebx                    # WITH list
    mov edi, K_WITH
    call _psx_eat_kw
    test rax, rax
    jz 1f
    call _psx_parse_with
    mov rbx, rax
1:  call _psx_cur
    mov rdi, rax
    call tok_kw
    mov r12, rax
    cmp r12, K_INSERT
    je 10f
    cmp r12, K_REPLACE
    je 10f
    cmp r12, K_UPDATE
    je 11f
    cmp r12, K_DELETE
    je 12f
    test rbx, rbx                   # WITH must lead to one of those
    jnz 90f
    cmp r12, K_CREATE
    je 20f
    cmp r12, K_DROP
    je 21f
    cmp r12, K_ALTER
    je 22f
    cmp r12, K_BEGIN
    je 30f
    cmp r12, K_COMMIT
    je 31f
    cmp r12, K_END
    je 31f
    cmp r12, K_ROLLBACK
    je 32f
    cmp r12, K_SAVEPOINT
    je 33f
    cmp r12, K_RELEASE
    je 34f
    cmp r12, K_ANALYZE
    je 40f
    cmp r12, K_REINDEX
    je 40f
    cmp r12, K_VACUUM
    je 40f
    cmp r12, K_EXPLAIN
    je 41f
    jmp 90f
10: mov rdi, rbx
    call pw_insert
    LEAVE
11: mov rdi, rbx
    call pw_update
    LEAVE
12: mov rdi, rbx
    call pw_delete
    LEAVE
20: call pw_create
    LEAVE
21: call pw_drop
    LEAVE
22: call pw_alter
    LEAVE
30: # BEGIN [DEFERRED | IMMEDIATE | EXCLUSIVE] [TRANSACTION [name]]
    call _psx_advance
    mov edi, WSK_BEGIN
    call pw_new
    mov rbx, rax
    mov qword ptr [rbx + WS_AUX], K_DEFERRED
    call _psx_cur
    mov rdi, rax
    call tok_kw
    cmp rax, K_DEFERRED
    je 301f
    cmp rax, K_IMMEDIATE
    je 301f
    cmp rax, K_EXCLUSIVE
    jne 302f
301: mov qword ptr [rbx + WS_AUX], rax
    call _psx_advance
302: call pw_txn_name
    mov rax, rbx
    LEAVE
31: # COMMIT | END [TRANSACTION [name]]
    call _psx_advance
    mov edi, WSK_COMMIT
    call pw_new
    mov rbx, rax
    call pw_txn_name
    mov rax, rbx
    LEAVE
32: # ROLLBACK [TRANSACTION [name]] [TO [SAVEPOINT] name]
    call _psx_advance
    mov edi, WSK_ROLLBACK
    call pw_new
    mov rbx, rax
    call pw_txn_name
    mov edi, K_TO
    call _psx_eat_kw
    test rax, rax
    jz 321f
    mov qword ptr [rbx + WS_KIND], WSK_ROLLBACKTO
    mov edi, K_SAVEPOINT
    call _psx_eat_kw
    mov edi, 3
    call _psx_name
    mov qword ptr [rbx + WS_NAME2], rax
    mov qword ptr [rbx + WS_N2LEN], rdx
321: mov rax, rbx
    LEAVE
33: # SAVEPOINT name
    call _psx_advance
    mov edi, WSK_SAVEPOINT
    call pw_new
    mov rbx, rax
    mov edi, 3
    call _psx_name
    mov qword ptr [rbx + WS_NAME2], rax
    mov qword ptr [rbx + WS_N2LEN], rdx
    mov rax, rbx
    LEAVE
34: # RELEASE [SAVEPOINT] name
    call _psx_advance
    mov edi, WSK_RELEASE
    call pw_new
    mov rbx, rax
    mov edi, K_SAVEPOINT
    call _psx_eat_kw
    mov edi, 3
    call _psx_name
    mov qword ptr [rbx + WS_NAME2], rax
    mov qword ptr [rbx + WS_N2LEN], rdx
    mov rax, rbx
    LEAVE
40: # ANALYZE / REINDEX / VACUUM [...]: nothing to do here
    mov edi, WSK_NOOP
    call pw_new
    mov rbx, rax
401: call _psx_cur
    cmp qword ptr [rax + TK_TYPE], 0
    je 402f
    call _psx_advance
    jmp 401b
402: mov rax, rbx
    LEAVE
41: LA rdi, l_explain
    call _sql_throw
90: call _psx_err

# void pw_txn_name() — [TRANSACTION [name]]
pw_txn_name:
    sub rsp, 8
    mov edi, K_TRANSACTION
    call _psx_eat_kw
    test rax, rax
    jz 9f
    xor edi, edi
    call _psx_is_name
    test rax, rax
    jz 9f
    call _psx_advance
9:  add rsp, 8
    ret

# --------------------------------------------------------------------------
#  INSERT / UPDATE / DELETE
# --------------------------------------------------------------------------

# WS* pw_insert(with)
#   rbx WS, r12 WITH list
pw_insert:
    ENTER
    mov r12, rdi
    mov edi, WSK_INSERT
    call pw_new
    mov rbx, rax
    mov qword ptr [rbx + WS_WITH], r12
    mov edi, K_REPLACE
    call _psx_eat_kw
    test rax, rax
    jz 1f
    mov qword ptr [rbx + WS_OR], OE_REPLACE
    jmp 2f
1:  mov edi, K_INSERT
    call _psx_need_kw
    mov edi, K_OR
    call _psx_eat_kw
    test rax, rax
    jz 2f
    call _psx_conflict_kw
    mov qword ptr [rbx + WS_OR], rax
2:  mov edi, K_INTO
    call _psx_need_kw
    call _psx_qualified_name
    mov qword ptr [rbx + WS_NAME], rax
    mov qword ptr [rbx + WS_NLEN], rdx
    mov edi, K_AS
    call _psx_eat_kw
    test rax, rax
    jz 3f
    mov edi, 3
    call _psx_name
    mov qword ptr [rbx + WS_ALIAS], rax
    mov qword ptr [rbx + WS_ALEN], rdx
3:  mov edi, O_LP                   # (column, ...)
    call _psx_eat_op
    test rax, rax
    jz 5f
4:  mov edi, 3
    call _psx_name
    LDQ rsi, SQT_PS_PREV
    mov rdi, qword ptr [rbx + WS_COLS]
    call _list_push
    mov qword ptr [rbx + WS_COLS], rax
    mov edi, O_COMMA
    call _psx_eat_op
    test rax, rax
    jnz 4b
    mov edi, O_RP
    call _psx_need_op
5:  mov edi, K_DEFAULT
    call _psx_eat_kw
    test rax, rax
    jz 6f
    mov edi, K_VALUES
    call _psx_need_kw
    or qword ptr [rbx + WS_FLAGS], WSF_DEFAULTV
    jmp 7f
6:  call _psx_select_start
    test rax, rax
    jz 90f
    call _psx_parse_select
    mov qword ptr [rbx + WS_SEL], rax
7:  mov rdi, rbx
    call pw_upserts
    mov rdi, rbx
    call pw_returning
    mov rax, rbx
    LEAVE
90: call _psx_err

# void pw_upserts(ws) — ON CONFLICT [(target) [WHERE e]] DO NOTHING |
# DO UPDATE SET ... [WHERE e], repeated
#   rbx WS, r12 UP
pw_upserts:
    ENTER
    mov rbx, rdi
1:  mov edi, K_ON
    call _psx_kw
    test rax, rax
    jz 9f
    mov edi, K_CONFLICT
    mov esi, 1
    call _psx_kw_at
    test rax, rax
    jz 9f
    call _psx_advance
    call _psx_advance
    mov edi, UP_SIZE
    call _sql_alloc
    mov r12, rax
    mov edi, O_LP
    call _psx_eat_op
    test rax, rax
    jz 2f
    call _psx_parse_order_list
    mov qword ptr [r12 + UP_TARGET], rax
    mov edi, O_RP
    call _psx_need_op
    mov edi, K_WHERE
    call _psx_eat_kw
    test rax, rax
    jz 2f
    xor edi, edi
    call _psx_parse_expr
    mov qword ptr [r12 + UP_TWHERE], rax
2:  mov edi, K_DO
    call _psx_need_kw
    mov edi, K_NOTHING
    call _psx_eat_kw
    test rax, rax
    jnz 3f
    mov edi, K_UPDATE
    call _psx_need_kw
    mov edi, K_SET
    call _psx_need_kw
    call pw_setlist
    mov qword ptr [r12 + UP_SET], rax
    mov edi, K_WHERE
    call _psx_eat_kw
    test rax, rax
    jz 3f
    xor edi, edi
    call _psx_parse_expr
    mov qword ptr [r12 + UP_WHERE], rax
3:  mov rdi, qword ptr [rbx + WS_UPSERT]
    mov rsi, r12
    call _list_push
    mov qword ptr [rbx + WS_UPSERT], rax
    jmp 1b
9:  LEAVE

# void pw_returning(ws) — [RETURNING result-column, ...]
#   rbx WS
pw_returning:
    ENTER
    mov rbx, rdi
    mov edi, K_RETURNING
    call _psx_eat_kw
    test rax, rax
    jz 9f
1:  call _psx_parse_result_column
    mov rsi, rax
    mov rdi, qword ptr [rbx + WS_RET]
    call _list_push
    mov qword ptr [rbx + WS_RET], rax
    mov edi, O_COMMA
    call _psx_eat_op
    test rax, rax
    jnz 1b
9:  LEAVE

# US* us_new(name_ptr, name_len, expr)
#   rbx ptr, r12 len, r13 expr
us_new:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov edi, US_SIZE
    call _sql_alloc
    mov qword ptr [rax + US_NAME], rbx
    mov qword ptr [rax + US_NLEN], r12
    mov qword ptr [rax + US_EXPR], r13
    pop r13
    pop r12
    pop rbx
    ret

# LIST* pw_setlist() — name = expr | (name, ...) = (expr, ...), ...
#   rbx LIST of US*, r12 name / names LIST, r13 name length / the vector
#   expr, r14 its list / a value count / a re-parsed subquery, r15 index,
#   [rsp + X24] message / SEL*, [rsp + X25] the token after '=',
#   [rsp + X26] where the parse goes on
pw_setlist:
    ENTER 32
    xor ebx, ebx                    # LIST of US*
1:  mov edi, O_LP
    call _psx_eat_op
    test rax, rax
    jnz 10f
    mov edi, 3
    call _psx_name
    mov r12, rax
    mov r13, rdx
    mov edi, O_EQ
    call _psx_need_op
    xor edi, edi
    call _psx_parse_expr
    mov rdx, rax
    mov rdi, r12
    mov rsi, r13
    call us_new
    mov rsi, rax
    mov rdi, rbx
    call _list_push
    mov rbx, rax
    jmp 30f
10: xor r12d, r12d                  # (names) = vector
11: mov edi, 3
    call _psx_name
    LDQ rsi, SQT_PS_PREV
    mov rdi, r12
    call _list_push
    mov r12, rax
    mov edi, O_COMMA
    call _psx_eat_op
    test rax, rax
    jnz 11b
    mov edi, O_RP
    call _psx_need_op
    mov edi, O_EQ
    call _psx_need_op
    LDQ rax, SQT_PS_TOK             # (a subquery is parsed again per column)
    mov qword ptr [rsp + X25], rax
    xor edi, edi
    call _psx_parse_expr
    mov r13, rax
    mov rcx, qword ptr [r13 + E_OP]
    cmp rcx, OP_VECTOR
    jne 20f
    mov r14, qword ptr [r13 + E_LIST]
    mov rcx, qword ptr [r14 + L_N]
    cmp rcx, qword ptr [r12 + L_N]
    jne 21f
    xor r15d, r15d
12: cmp r15, qword ptr [r12 + L_N]
    jae 30f
    mov rcx, qword ptr [r12 + L_DATA]
    mov rcx, qword ptr [rcx + r15 * 8]
    mov rdi, qword ptr [rcx + TK_PTR]
    mov rsi, qword ptr [rcx + TK_LEN]
    mov rcx, qword ptr [r14 + L_DATA]
    mov rdx, qword ptr [rcx + r15 * 8]
    call us_new
    mov rsi, rax
    mov rdi, rbx
    call _list_push
    mov rbx, rax
    inc r15
    jmp 12b
20: cmp rcx, OP_SUBQ                # (a, b) = (SELECT x, y)
    je 22f
    mov r14d, 1                     # a scalar: "N columns assigned 1 values"
    jmp 23f
21: mov r14, qword ptr [r14 + L_N]
23: mov rdi, qword ptr [r12 + L_N]
    call _sql_int_text
    mov rsi, rax                    # (rdx = len)
    LA rdi, l_empty
    LA rcx, l_vecn1
    call _sql_msg
    mov qword ptr [rsp + X24], rax
    mov rdi, r14
    call _sql_int_text
    mov rsi, rax
    mov rdi, qword ptr [rsp + X24]
    LA rcx, l_vecn2
    call _sql_msg
    mov rdi, rax
    call _sql_throw
22: mov rcx, qword ptr [r13 + E_AUX] # (a, b) = (SELECT x, y ...): one
    mov rcx, qword ptr [rcx + SL_COLS] # subquery per column, each keeping
    mov rcx, qword ptr [rcx + L_N]  # its own result column
    cmp rcx, qword ptr [r12 + L_N]
    jne 29f
    LDQ rax, SQT_PS_TOK             # (where the parse goes on)
    mov qword ptr [rsp + X26], rax
    xor r15d, r15d
24: cmp r15, qword ptr [r12 + L_N]
    jae 28f
    mov rax, qword ptr [rsp + X25]
    STQ rax, SQT_PS_TOK, r11
    xor edi, edi
    call _psx_parse_expr
    mov r14, rax
    mov rax, qword ptr [r14 + E_AUX]
    mov qword ptr [rsp + X24], rax
    mov rcx, qword ptr [rax + SL_COLS]
    mov rcx, qword ptr [rcx + L_DATA]
    mov rsi, qword ptr [rcx + r15 * 8]
    xor edi, edi
    call _list_push
    mov rcx, qword ptr [rsp + X24]
    mov qword ptr [rcx + SL_COLS], rax
    mov rcx, qword ptr [r12 + L_DATA]
    mov rcx, qword ptr [rcx + r15 * 8]
    mov rdi, qword ptr [rcx + TK_PTR]
    mov rsi, qword ptr [rcx + TK_LEN]
    mov rdx, r14
    call us_new
    mov rsi, rax
    mov rdi, rbx
    call _list_push
    mov rbx, rax
    inc r15
    jmp 24b
28: mov rax, qword ptr [rsp + X26]
    STQ rax, SQT_PS_TOK, r11
    jmp 30f
29: LA rdi, l_rowvec
    call _sql_throw
30: mov edi, O_COMMA
    call _psx_eat_op
    test rax, rax
    jnz 1b
    mov rax, rbx
    LEAVE

# void pw_indexed() — [INDEXED BY name | NOT INDEXED] (accepted, ignored)
pw_indexed:
    sub rsp, 8
    mov edi, K_INDEXED
    call _psx_eat_kw
    test rax, rax
    jz 1f
    mov edi, K_BY
    call _psx_need_kw
    mov edi, 3
    call _psx_name
    jmp 9f
1:  mov edi, K_NOT
    call _psx_kw
    test rax, rax
    jz 9f
    mov edi, K_INDEXED
    mov esi, 1
    call _psx_kw_at
    test rax, rax
    jz 9f
    call _psx_advance
    call _psx_advance
9:  add rsp, 8
    ret

# void pw_target(ws) — [schema.]name [AS alias] [INDEXED BY ...]
#   rbx WS
pw_target:
    ENTER
    mov rbx, rdi
    call _psx_qualified_name
    mov qword ptr [rbx + WS_NAME], rax
    mov qword ptr [rbx + WS_NLEN], rdx
    mov edi, K_AS
    call _psx_eat_kw
    test rax, rax
    jz 1f
    mov edi, 3
    call _psx_name
    mov qword ptr [rbx + WS_ALIAS], rax
    mov qword ptr [rbx + WS_ALEN], rdx
1:  call pw_indexed
    LEAVE

# WS* pw_update(with)
#   rbx WS, r12 WITH list
pw_update:
    ENTER
    mov r12, rdi
    mov edi, WSK_UPDATE
    call pw_new
    mov rbx, rax
    mov qword ptr [rbx + WS_WITH], r12
    mov edi, K_UPDATE
    call _psx_need_kw
    mov edi, K_OR
    call _psx_eat_kw
    test rax, rax
    jz 1f
    call _psx_conflict_kw
    mov qword ptr [rbx + WS_OR], rax
1:  mov rdi, rbx
    call pw_target
    mov edi, K_SET
    call _psx_need_kw
    call pw_setlist
    mov qword ptr [rbx + WS_COLS], rax
    mov edi, K_FROM
    call _psx_eat_kw
    test rax, rax
    jz 2f
    call _psx_parse_from
    mov qword ptr [rbx + WS_FROM], rax
2:  mov edi, K_WHERE
    call _psx_eat_kw
    test rax, rax
    jz 3f
    xor edi, edi
    call _psx_parse_expr
    mov qword ptr [rbx + WS_WHERE], rax
3:  mov rdi, rbx
    call pw_returning
    mov rax, rbx
    LEAVE

# WS* pw_delete(with)
#   rbx WS, r12 WITH list
pw_delete:
    ENTER
    mov r12, rdi
    mov edi, WSK_DELETE
    call pw_new
    mov rbx, rax
    mov qword ptr [rbx + WS_WITH], r12
    mov edi, K_DELETE
    call _psx_need_kw
    mov edi, K_FROM
    call _psx_need_kw
    mov rdi, rbx
    call pw_target
    mov edi, K_WHERE
    call _psx_eat_kw
    test rax, rax
    jz 3f
    xor edi, edi
    call _psx_parse_expr
    mov qword ptr [rbx + WS_WHERE], rax
3:  mov rdi, rbx
    call pw_returning
    mov rax, rbx
    LEAVE

# --------------------------------------------------------------------------
#  CREATE
# --------------------------------------------------------------------------

# (name_tok, flags) ddl_head(create_tok) — leaf: the object's name token
# (unqualified) and WSF_IFEXISTS / WSF_TEMP / WSF_UNIQUE of a CREATE statement
#   rax token (arm x9), rdx flags (x11), rcx scratch (x10)
ddl_head:
    mov rax, rdi
    xor edx, edx                    # flags
    add rax, TK_SIZE                # past CREATE
    mov rcx, qword ptr [rax + TK_AUX]
    cmp rcx, K_TEMP
    je 1f
    cmp rcx, K_TEMPORARY
    jne 2f
1:  or rdx, WSF_TEMP
    add rax, TK_SIZE
2:  mov rcx, qword ptr [rax + TK_AUX]
    cmp rcx, K_UNIQUE
    jne 3f
    or rdx, WSF_UNIQUE
    add rax, TK_SIZE
3:  add rax, TK_SIZE                # past TABLE / INDEX / VIEW / TRIGGER
    cmp qword ptr [rax + TK_TYPE], T_ID
    jne 4f
    cmp qword ptr [rax + TK_AUX], K_IF
    jne 4f
    or rdx, WSF_IFEXISTS
    add rax, (3 * TK_SIZE)
4:  cmp qword ptr [rax + TK_SIZE + TK_TYPE], T_OP   # schema.name
    jne 5f
    cmp qword ptr [rax + TK_SIZE + TK_AUX], O_DOT
    jne 5f
    add rax, (2 * TK_SIZE)
5:  ret

# WS* pw_create()
#   rbx WS, r12 the CREATE token, r13 the name token, r14 TB*
pw_create:
    ENTER
    call _psx_cur
    mov r12, rax                    # the CREATE token
    mov edi, 1
    call tok_at
    mov rdi, rax
    call tok_kw
    cmp rax, K_TEMP
    je 1f
    cmp rax, K_TEMPORARY
    jne 2f
1:  LA rdi, l_temp
    call _sql_throw
2:  cmp rax, K_UNIQUE
    jne 3f
    mov edi, 2
    call tok_at
    mov rdi, rax
    call tok_kw
3:  cmp rax, K_TABLE
    je 10f
    cmp rax, K_INDEX
    je 20f
    cmp rax, K_VIEW
    je 30f
    cmp rax, K_TRIGGER
    je 40f
    call _psx_advance               # CREATE VIRTUAL ... and the rest
    call _psx_err
10: # CREATE TABLE
    mov edi, WSK_CTABLE
    call pw_new
    mov rbx, rax
    mov rdi, r12
    call ddl_head
    mov r13, rax
    mov qword ptr [rbx + WS_FLAGS], rdx
    mov rdi, r12
    call _sql_parse_table           # restarts at r12
    mov qword ptr [rbx + WS_AUX], rax
    mov r14, rax
    mov rcx, qword ptr [r14 + TB_NAME]
    mov rdx, qword ptr [r14 + TB_NLEN]
    mov qword ptr [rbx + WS_NAME], rcx
    mov qword ptr [rbx + WS_NLEN], rdx
    mov edi, K_AS
    call _psx_eat_kw
    test rax, rax
    jz 11f
    call _psx_parse_select
    mov qword ptr [rbx + WS_SEL], rax
    jmp 19f
11: mov rcx, qword ptr [r13 + TK_SRC]   # the text from the name on
    cmp qword ptr [r14 + TB_OPTEND], 0
    je 12f
    LDQ rdx, SQT_PS_TOK             # table options: up to the next token
    mov rdx, qword ptr [rdx + TK_SRC]
    jmp 13f
12: LDQ rax, SQT_PS_PREV            # else to the end of ')'
    mov rdx, qword ptr [rax + TK_SRC]
    add rdx, qword ptr [rax + TK_SLEN]
13: sub rdx, rcx
    mov qword ptr [rbx + WS_SPAN], rcx
    mov qword ptr [rbx + WS_SLEN], rdx
19: mov rax, rbx
    LEAVE
20: # CREATE [UNIQUE] INDEX
    mov edi, WSK_CINDEX
    call pw_new
    mov rbx, rax
    mov rdi, r12
    call ddl_head
    mov r13, rax
    mov qword ptr [rbx + WS_FLAGS], rdx
    mov rdi, r12
    call _sql_parse_index
    mov qword ptr [rbx + WS_AUX], rax
    mov rcx, qword ptr [rax + IX_NAME]
    mov rdx, qword ptr [rax + IX_NLEN]
    mov qword ptr [rbx + WS_NAME], rcx
    mov qword ptr [rbx + WS_NLEN], rdx
    mov rcx, qword ptr [r13 + TK_SRC]   # to the start of the next token
    LDQ rdx, SQT_PS_TOK
    mov rdx, qword ptr [rdx + TK_SRC]
    sub rdx, rcx
    mov qword ptr [rbx + WS_SPAN], rcx
    mov qword ptr [rbx + WS_SLEN], rdx
    mov rax, rbx
    LEAVE
30: # CREATE VIEW
    mov edi, WSK_CVIEW
    call pw_new
    mov rbx, rax
    mov rdi, r12
    call ddl_head
    mov r13, rax
    mov qword ptr [rbx + WS_FLAGS], rdx
    mov rcx, qword ptr [r13 + TK_PTR]
    mov rdx, qword ptr [r13 + TK_LEN]
    mov qword ptr [rbx + WS_NAME], rcx
    mov qword ptr [rbx + WS_NLEN], rdx
    mov rdi, r12
    call _sql_parse_view
    mov qword ptr [rbx + WS_SEL], rax
    mov qword ptr [rbx + WS_VCOLS], rdx
    mov rdi, qword ptr [r13 + TK_SRC]   # to the next token, white space trimmed
    LDQ rsi, SQT_PS_TOK
    mov rsi, qword ptr [rsi + TK_SRC]
    call trim_end
    mov rcx, qword ptr [r13 + TK_SRC]
    sub rax, rcx
    mov qword ptr [rbx + WS_SPAN], rcx
    mov qword ptr [rbx + WS_SLEN], rax
    mov rax, rbx
    LEAVE
40: mov rdi, r12
    call pw_trigger
    LEAVE

# WS* pw_trigger(create_tok)
#   CREATE TRIGGER [IF NOT EXISTS] name [BEFORE|AFTER|INSTEAD OF]
#   DELETE|INSERT|UPDATE [OF cols] ON tbl [FOR EACH ROW] [WHEN e]
#   BEGIN stmt; ... END
#   rbx WS, r12 the CREATE token, r13 the name token, r14 TR, r15 OF list /
#   body statements, [rsp + X24] a body SELECT
pw_trigger:
    ENTER 16
    mov r12, rdi
    mov edi, WSK_CTRIGGER
    call pw_new
    mov rbx, rax
    mov rdi, r12
    call ddl_head
    mov r13, rax                    # name token
    mov qword ptr [rbx + WS_FLAGS], rdx
    mov edi, TR_SIZE
    call _sql_alloc
    mov r14, rax
    mov qword ptr [rbx + WS_AUX], r14
    mov edi, K_CREATE               # the header up to the name
    call _psx_need_kw
    mov edi, K_TRIGGER
    call _psx_need_kw
    test qword ptr [rbx + WS_FLAGS], WSF_IFEXISTS
    jz 1f
    call _psx_advance               # IF NOT EXISTS
    call _psx_advance
    call _psx_advance
1:  call _psx_qualified_name
    mov qword ptr [r14 + TR_NAME], rax
    mov qword ptr [r14 + TR_NLEN], rdx
    mov qword ptr [rbx + WS_NAME], rax
    mov qword ptr [rbx + WS_NLEN], rdx
    mov qword ptr [r14 + TR_TIME], K_BEFORE
    mov edi, K_BEFORE
    call _psx_eat_kw
    test rax, rax
    jnz 3f
    mov edi, K_AFTER
    call _psx_eat_kw
    test rax, rax
    jz 2f
    mov qword ptr [r14 + TR_TIME], K_AFTER
    jmp 3f
2:  mov edi, K_INSTEAD
    call _psx_eat_kw
    test rax, rax
    jz 3f
    mov edi, K_OF
    call _psx_need_kw
    mov qword ptr [r14 + TR_TIME], K_INSTEAD
3:  call _psx_cur
    mov rdi, rax
    call tok_kw
    mov qword ptr [r14 + TR_EVENT], rax
    cmp rax, K_DELETE
    je 4f
    cmp rax, K_INSERT
    je 4f
    cmp rax, K_UPDATE
    jne 90f
    call _psx_advance
    mov edi, K_OF
    call _psx_eat_kw
    test rax, rax
    jz 5f
    xor r15d, r15d
31: mov edi, 3
    call _psx_name
    LDQ rsi, SQT_PS_PREV
    mov rdi, r15
    call _list_push
    mov r15, rax
    mov edi, O_COMMA
    call _psx_eat_op
    test rax, rax
    jnz 31b
    mov qword ptr [r14 + TR_OF], r15
    jmp 5f
4:  call _psx_advance
5:  mov edi, K_ON
    call _psx_need_kw
    call _psx_qualified_name
    mov qword ptr [r14 + TR_TABLE], rax
    mov qword ptr [r14 + TR_TLEN], rdx
    mov edi, K_FOR
    call _psx_eat_kw
    test rax, rax
    jz 6f
    mov edi, K_EACH
    call _psx_need_kw
    mov edi, K_ROW
    call _psx_need_kw
6:  mov eax, 1                      # RAISE() allowed from here on
    STQ rax, SQT_PS_TRIGGER, rdi
    mov edi, K_WHEN
    call _psx_eat_kw
    test rax, rax
    jz 7f
    xor edi, edi
    call _psx_parse_expr
    mov qword ptr [r14 + TR_WHEN], rax
7:  mov edi, K_BEGIN
    call _psx_need_kw
    xor r15d, r15d                  # body statements
8:  call _psx_cur
    mov rdi, rax
    call tok_kw
    cmp rax, K_UPDATE
    je 81f
    cmp rax, K_INSERT
    je 82f
    cmp rax, K_REPLACE
    je 82f
    cmp rax, K_DELETE
    je 83f
    cmp rax, K_SELECT
    je 84f
    cmp rax, K_VALUES
    je 84f
    cmp rax, K_WITH
    je 84f
    jmp 90f
81: xor edi, edi
    call pw_update
    jmp 85f
82: xor edi, edi
    call pw_insert
    jmp 85f
83: xor edi, edi
    call pw_delete
    jmp 85f
84: call _psx_parse_select
    mov qword ptr [rsp + X24], rax
    mov edi, WSK_SELECT
    call pw_new
    mov rcx, qword ptr [rsp + X24]
    mov qword ptr [rax + WS_SEL], rcx
85: mov rsi, rax
    mov rdi, r15
    call _list_push
    mov r15, rax
    call _psx_cur                   # each statement ends with ';'
    cmp qword ptr [rax + TK_TYPE], T_SEMI
    jne 90f
    call _psx_advance
    mov edi, K_END
    call _psx_eat_kw
    test rax, rax
    jz 8b
    mov qword ptr [r14 + TR_BODY], r15
    xor eax, eax
    STQ rax, SQT_PS_TRIGGER, rcx
    mov rcx, qword ptr [r13 + TK_SRC]   # the text: name ... END
    LDQ rdx, SQT_PS_PREV
    mov rax, qword ptr [rdx + TK_SRC]
    add rax, qword ptr [rdx + TK_SLEN]
    sub rax, rcx
    mov qword ptr [rbx + WS_SPAN], rcx
    mov qword ptr [rbx + WS_SLEN], rax
    mov rax, rbx
    LEAVE
90: xor eax, eax
    STQ rax, SQT_PS_TRIGGER, rcx
    call _psx_err

# node* _sqlw_parse_raise() — RAISE ( IGNORE | (ROLLBACK|ABORT|FAIL) , msg )
#   rbx the node
FN _sqlw_parse_raise
    ENTER
    call _psx_advance               # RAISE
    mov edi, O_LP
    call _psx_need_op
    mov edi, OP_RAISE
    call _psx_node
    mov rbx, rax
    mov edi, K_IGNORE
    call _psx_eat_kw
    test rax, rax
    jz 1f
    mov qword ptr [rbx + E_AUX], OE_IGNORE
    jmp 2f
1:  call _psx_conflict_kw
    cmp rax, OE_IGNORE
    jae 3f
    mov qword ptr [rbx + E_AUX], rax
    mov edi, O_COMMA
    call _psx_need_op
    xor edi, edi
    call _psx_parse_expr
    mov qword ptr [rbx + E_L], rax
2:  mov edi, O_RP
    call _psx_need_op
    mov rax, rbx
    LEAVE
3:  call _psx_err

# --------------------------------------------------------------------------
#  DROP / ALTER
# --------------------------------------------------------------------------

# WS* pw_drop() — DROP TABLE|INDEX|VIEW|TRIGGER [IF EXISTS] [schema.]name
#   rbx WS, r12 its kind
pw_drop:
    ENTER
    call _psx_advance               # DROP
    call _psx_cur
    mov rdi, rax
    call tok_kw
    mov r12d, WSK_DTABLE
    cmp rax, K_TABLE
    je 1f
    mov r12d, WSK_DINDEX
    cmp rax, K_INDEX
    je 1f
    mov r12d, WSK_DVIEW
    cmp rax, K_VIEW
    je 1f
    mov r12d, WSK_DTRIGGER
    cmp rax, K_TRIGGER
    jne 90f
1:  call _psx_advance
    mov rdi, r12
    call pw_new
    mov rbx, rax
    mov edi, K_IF
    call _psx_eat_kw
    test rax, rax
    jz 2f
    mov edi, K_EXISTS
    call _psx_need_kw
    mov qword ptr [rbx + WS_FLAGS], WSF_IFEXISTS
2:  call _psx_qualified_name
    mov qword ptr [rbx + WS_NAME], rax
    mov qword ptr [rbx + WS_NLEN], rdx
    mov rax, rbx
    LEAVE
90: call _psx_err

# WS* pw_alter() — ALTER TABLE [schema.]t RENAME TO n | RENAME [COLUMN] a TO b
# | ADD [COLUMN] definition | DROP [COLUMN] c
#   rbx WS, r12 the one-column TB, r13 its CO, r14 the definition's first token
pw_alter:
    ENTER
    call _psx_advance               # ALTER
    mov edi, K_TABLE
    call _psx_need_kw
    xor edi, edi
    call pw_new
    mov rbx, rax
    call _psx_qualified_name
    mov qword ptr [rbx + WS_NAME], rax
    mov qword ptr [rbx + WS_NLEN], rdx
    mov edi, K_RENAME
    call _psx_eat_kw
    test rax, rax
    jz 10f
    mov edi, K_TO
    call _psx_eat_kw
    test rax, rax
    jz 5f
    mov qword ptr [rbx + WS_KIND], WSK_RENAME
    mov edi, 3
    call _psx_name
    mov qword ptr [rbx + WS_NAME2], rax
    mov qword ptr [rbx + WS_N2LEN], rdx
    jmp 80f
5:  mov qword ptr [rbx + WS_KIND], WSK_RENCOL
    mov edi, K_COLUMN
    call _psx_eat_kw
    mov edi, 3
    call _psx_name
    mov qword ptr [rbx + WS_NAME2], rax
    mov qword ptr [rbx + WS_N2LEN], rdx
    mov edi, K_TO
    call _psx_need_kw
    mov edi, 3
    call _psx_name
    mov qword ptr [rbx + WS_NAME3], rax
    mov qword ptr [rbx + WS_N3LEN], rdx
    jmp 80f
10: mov edi, K_ADD
    call _psx_eat_kw
    test rax, rax
    jz 20f
    mov qword ptr [rbx + WS_KIND], WSK_ADDCOL
    mov edi, K_COLUMN
    call _psx_eat_kw
    mov edi, TB_SIZE                # a one-column table for the definition
    call _sql_alloc
    mov r12, rax
    mov qword ptr [r12 + TB_IPK], -1
    mov qword ptr [rbx + WS_AUX], r12
    mov edi, CO_SIZE
    call _sql_alloc
    mov r13, rax
    mov qword ptr [r12 + TB_COLS], r13
    mov qword ptr [r12 + TB_NCOL], 1
    call _psx_cur
    mov r14, rax                    # the definition's first token
    mov edi, 3
    call _psx_name
    mov qword ptr [r13 + CO_NAME], rax
    mov qword ptr [r13 + CO_NLEN], rdx
    call _psx_parse_type_name
    mov qword ptr [r13 + CO_TYPE], rax
    mov qword ptr [r13 + CO_TLEN], rdx
    mov rdi, rax
    mov rsi, rdx
    call _sql_type_affinity
    mov qword ptr [r13 + CO_AFF], rax
    mov rdi, r13
    mov rsi, r12
    call _psx_parse_col_constraints
    mov rdi, qword ptr [r14 + TK_SRC]   # the text: to the next token, trimmed
    LDQ rsi, SQT_PS_TOK
    mov rsi, qword ptr [rsi + TK_SRC]
    call trim_end
    mov rcx, qword ptr [r14 + TK_SRC]
    sub rax, rcx
    mov qword ptr [rbx + WS_DEF], rcx
    mov qword ptr [rbx + WS_DEFLEN], rax
    mov qword ptr [r13 + CO_SPAN], rcx
    mov qword ptr [r13 + CO_SLEN], rax
    jmp 80f
20: mov edi, K_DROP
    call _psx_need_kw
    mov qword ptr [rbx + WS_KIND], WSK_DROPCOL
    mov edi, K_COLUMN
    call _psx_eat_kw
    mov edi, 3
    call _psx_name
    mov qword ptr [rbx + WS_NAME2], rax
    mov qword ptr [rbx + WS_N2LEN], rdx
80: mov rax, rbx
    LEAVE
