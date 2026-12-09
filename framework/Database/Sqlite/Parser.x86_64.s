# ============================================================================
#  SQL parser (x86-64 port of Parser.arm64.s) — recursive descent over the
#  Lexer's tokens into the AST of sql.inc: SELECT (WITH [RECURSIVE],
#  DISTINCT, joins, WHERE, GROUP BY, HAVING, WINDOW, compound operators,
#  ORDER BY, LIMIT/OFFSET), VALUES, expressions with SQLite's precedence,
#  PRAGMA, and the CREATE TABLE / INDEX / VIEW statements the schema stores.
#  Contract: framework/View/ENGINE.md, "SQL engine"; layouts: sql.inc.
#
#    (kind, node)  _sql_parse(toks)      kind STK_*; node = SEL* (STK_SELECT),
#                                        the PRAGMA name token (STK_PRAGMA),
#                                        WS* (STK_WRITE: ParseW's _sqlw_parse)
#    expr*         _sql_parse_expr_toks(toks)       one expression to T_EOF
#    TB*           _sql_parse_table(toks)            CREATE TABLE
#    IX*           _sql_parse_index(toks)            CREATE INDEX (IX_TAB = table name TK*)
#    (SEL*, cols)  _sql_parse_view(toks)             CREATE VIEW
#    aff           _sql_type_affinity(ptr, len)
#
#  Parser state lives in globals (_ps_*); errors throw (_sql_throw):
#  `near "<token>": syntax error`, or "incomplete input" at the end.
#  Parameters: _ps_nparam (largest index), _ps_pnames (LIST: TK* per index).
#  D4 part B: the helpers ParseW continues with are exported as _psx_* (plain
#  SysV calls to it); _ps_trigger lets parse_primary hand RAISE(...) to
#  _sqlw_parse_raise inside a CREATE TRIGGER program.
#
#  Register mapping (every function, unless its header says otherwise):
#  arm x19 = rbx, x20 = r12, x21 = r13, x22 = r14, x23 = r15; the few
#  functions that also use x24 / x25 keep them in ENTER locals [rsp + X24],
#  [rsp + X25]. Results: (a, b) pairs in rax, rdx as on arm (x0, x1).
#  Frames stay small (ENTER = 64 bytes, + 16 for x24/x25) for deep nesting.
# ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"
.include "sqlthread.inc"

.equ X24, 0
.equ X25, 8

SECTION_CSTRING
l_near:     .asciz "near \""
l_synerr:   .asciz "\": syntax error"
l_ob_before:    .asciz "ORDER BY clause should come after "
l_lim_before:   .asciz "LIMIT clause should come after "
l_not_before:   .asciz " not before"
l_op_union:     .asciz "UNION"
l_op_unionall:  .asciz "UNION ALL"
l_op_intersect: .asciz "INTERSECT"
l_op_except:    .asciz "EXCEPT"
l_incomplete: .asciz "incomplete input"
l_values_n: .asciz "all VALUES must have the same number of terms"
l_arrow:    .asciz "->"
l_arrow2:   .asciz "->>"
l_regexp:   .asciz "regexp"
l_match:    .asciz "match"
l_ct:       .asciz "current_time"
l_cd:       .asciz "current_date"
l_cts:      .asciz "current_timestamp"
l_big63:    .asciz "9223372036854775808"
l_raise:    .asciz "RAISE() may only be used within a trigger-program"
l_unkjoin:  .asciz "unknown join type: OUTER"
l_rowid:    .asciz "rowid"

SECTION_TEXT

# --------------------------------------------------------------------------
#  token helpers (leaf helpers touch only rax, rcx, rdx)
# --------------------------------------------------------------------------

# tok* p_cur() — leaf
    .globl _psx_cur
_psx_cur:
p_cur:
    LDQ rax, SQT_PS_TOK
    ret

# tok* p_advance() — consume the current token (stays on T_EOF); returns it
    .globl _psx_advance
_psx_advance:
p_advance:
    LDQ rax, SQT_PS_TOK
    cmp qword ptr [rax + TK_TYPE], 0
    je 1f
    STQ rax, SQT_PS_PREV, r11
    lea rcx, [rax + TK_SIZE]
    STQ rcx, SQT_PS_TOK, r11
1:  ret

# noreturn p_err() — syntax error at the current token (reached by jumps
# from any stack depth: realigns rsp first)
    .globl _psx_err
_psx_err:
p_err:
    and rsp, -16
    LDQ rcx, SQT_PS_TOK
    cmp qword ptr [rcx + TK_TYPE], 0
    jne 1f
    LA rdi, l_incomplete
    call _sql_throw
1:  LA rdi, l_near
    mov rsi, qword ptr [rcx + TK_SRC]
    mov rdx, qword ptr [rcx + TK_SLEN]
    LA rcx, l_synerr
    call _sql_msg
    mov rdi, rax
    call _sql_throw

# bool p_kw(kw) — leaf; current token is keyword kw
    .globl _psx_kw
_psx_kw:
p_kw:
    LDQ rcx, SQT_PS_TOK
    xor eax, eax
    cmp qword ptr [rcx + TK_TYPE], T_ID
    jne 1f
    cmp qword ptr [rcx + TK_AUX], rdi
    jne 1f
    mov eax, 1
1:  ret

# bool p_kw_at(kw, k) — leaf; the token k positions ahead is keyword kw
    .globl _psx_kw_at
_psx_kw_at:
p_kw_at:
    LDQ rcx, SQT_PS_TOK
    imul rdx, rsi, TK_SIZE
    add rcx, rdx
    xor eax, eax
    cmp qword ptr [rcx + TK_TYPE], T_ID
    jne 1f
    cmp qword ptr [rcx + TK_AUX], rdi
    jne 1f
    mov eax, 1
1:  ret

# bool p_eat_kw(kw)
    .globl _psx_eat_kw
_psx_eat_kw:
p_eat_kw:
    sub rsp, 8
    call p_kw
    test rax, rax
    jz 1f
    call p_advance
    mov eax, 1
1:  add rsp, 8
    ret

# void p_need_kw(kw)
    .globl _psx_need_kw
_psx_need_kw:
p_need_kw:
    sub rsp, 8
    call p_eat_kw
    add rsp, 8
    test rax, rax
    jz p_err
    ret

# bool p_op(op) — leaf
    .globl _psx_op
_psx_op:
p_op:
    LDQ rcx, SQT_PS_TOK
    xor eax, eax
    cmp qword ptr [rcx + TK_TYPE], T_OP
    jne 1f
    cmp qword ptr [rcx + TK_AUX], rdi
    jne 1f
    mov eax, 1
1:  ret

# bool p_op_at(op, k) — leaf
    .globl _psx_op_at
_psx_op_at:
p_op_at:
    LDQ rcx, SQT_PS_TOK
    imul rdx, rsi, TK_SIZE
    add rcx, rdx
    xor eax, eax
    cmp qword ptr [rcx + TK_TYPE], T_OP
    jne 1f
    cmp qword ptr [rcx + TK_AUX], rdi
    jne 1f
    mov eax, 1
1:  ret

# bool p_eat_op(op)
    .globl _psx_eat_op
_psx_eat_op:
p_eat_op:
    sub rsp, 8
    call p_op
    test rax, rax
    jz 1f
    call p_advance
    mov eax, 1
1:  add rsp, 8
    ret

# void p_need_op(op)
    .globl _psx_need_op
_psx_need_op:
p_need_op:
    sub rsp, 8
    call p_eat_op
    add rsp, 8
    test rax, rax
    jz p_err
    ret

# bool p_is_name(allow) — the current token can be a name. allow: 1 = a
# 'string' too, 2 = a join keyword too (LEFT, CROSS, ...)
#   rbx allow
    .globl _psx_is_name
_psx_is_name:
p_is_name:
    push rbx
    mov rbx, rdi
    LDQ rcx, SQT_PS_TOK
    mov rdx, qword ptr [rcx + TK_TYPE]
    cmp rdx, T_QID
    je 8f
    cmp rdx, T_STR
    jne 1f
    test rbx, 1
    jnz 8f
    jmp 9f
1:  cmp rdx, T_ID
    jne 9f
    mov rdi, qword ptr [rcx + TK_AUX]
    test rdi, rdi
    jz 8f
    call _sql_kw_flags
    test rax, rax
    jz 8f
    cmp rax, 2
    jne 9f
    test rbx, 2
    jnz 8f
9:  xor eax, eax
    jmp 10f
8:  mov eax, 1
10: pop rbx
    ret

# (ptr, len) p_name(allow) — consume a name (see p_is_name) or fail
    .globl _psx_name
_psx_name:
p_name:
    sub rsp, 8
    call p_is_name
    test rax, rax
    jz p_err
    call p_advance
    mov rdx, qword ptr [rax + TK_LEN]
    mov rax, qword ptr [rax + TK_PTR]
    add rsp, 8
    ret

# node* p_node(op) — a zeroed expression node
    .globl _psx_node
_psx_node:
p_node:
    push rbx
    mov rbx, rdi
    mov edi, E_SIZE
    call _sql_alloc
    mov qword ptr [rax + E_OP], rbx
    pop rbx
    ret

# node* p_bin(op, l, r)
    .globl _psx_bin
_psx_bin:
p_bin:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rsi
    mov r12, rdx
    call p_node
    mov qword ptr [rax + E_L], rbx
    mov qword ptr [rax + E_R], r12
    add rsp, 8
    pop r12
    pop rbx
    ret

# node* p_span(node, first_tok) — leaf; E_SPAN = source text from first_tok
# to the last consumed token; returns node (callers rely on it, as on arm)
    .globl _psx_span
_psx_span:
p_span:
    LDQ rcx, SQT_PS_PREV
    mov rdx, qword ptr [rsi + TK_SRC]
    mov rax, qword ptr [rcx + TK_SRC]
    add rax, qword ptr [rcx + TK_SLEN]
    sub rax, rdx
    xor ecx, ecx
    cmp rax, 0
    cmovl rax, rcx
    mov qword ptr [rdi + E_SPAN], rdx
    mov qword ptr [rdi + E_SLEN], rax
    mov rax, rdi
    ret

# --------------------------------------------------------------------------
#  entry points
# --------------------------------------------------------------------------

# void p_start(toks)
    .globl _psx_start
_psx_start:
p_start:
    STQ rdi, SQT_PS_TOK, r11
    STQ rdi, SQT_PS_PREV, r11
    ret

# (kind, node) _sql_parse(toks)
#   rbx the result node
FN _sql_parse
    ENTER
    call p_start
    xor eax, eax
    STQ rax, SQT_PS_NPARAM, r11
    STQ rax, SQT_PS_PNAMES, r11
    STQ rax, SQT_PS_PRAGMA_ARG, r11
    STQ rax, SQT_PS_PRAGMA_SCHEMA, r11
    STQ rax, SQT_PS_PRAGMA_EQ, r11
    STQ rax, SQT_PS_TRIGGER, r11        # stale after a throw inside a trigger body
    call p_cur
    cmp qword ptr [rax + TK_TYPE], 0
    jne 1f
    mov eax, STK_EMPTY
    xor edx, edx
    LEAVE
1:  mov edi, K_SELECT
    call p_kw
    test rax, rax
    jnz 10f
    mov edi, K_VALUES
    call p_kw
    test rax, rax
    jnz 10f
    mov edi, K_WITH
    call p_kw
    test rax, rax
    jz 11f
    call with_is_select             # WITH ... SELECT, or WITH ... INSERT / UPDATE / DELETE
    test rax, rax
    jnz 10f
    jmp 15f
11: mov edi, K_PRAGMA
    call p_eat_kw
    test rax, rax
    jnz 20f
15: # a statement that writes (D4 part B: ParseW)
    call _sqlw_parse
    mov rbx, rax
    call p_cur
    cmp qword ptr [rax + TK_TYPE], 0
    jne 90f
    mov eax, STK_WRITE
    mov rdx, rbx
    LEAVE
10: call parse_select
    mov rbx, rax
    call p_cur
    cmp qword ptr [rax + TK_TYPE], 0
    jne 90f
    mov eax, STK_SELECT
    mov rdx, rbx
    LEAVE
20: # PRAGMA [schema.]name [= value | (value)]
    mov edi, 3
    call p_name
    call p_cur                      # the token just consumed is _ps_prev
    LDQ rbx, SQT_PS_PREV
    mov edi, O_DOT
    call p_eat_op
    test rax, rax
    jz 21f
    STQ rbx, SQT_PS_PRAGMA_SCHEMA, r11
    mov edi, 3
    call p_name
    LDQ rbx, SQT_PS_PREV
21: mov edi, O_EQ
    call p_eat_op
    test rax, rax
    jnz 22f
    mov edi, O_LP
    call p_eat_op
    test rax, rax
    jz 25f
    call pragma_value
    mov edi, O_RP
    call p_need_op
    jmp 25f
22: mov eax, 1
    STQ rax, SQT_PS_PRAGMA_EQ, r11
    call pragma_value
25: call p_cur
    cmp qword ptr [rax + TK_TYPE], 0
    jne 90f
    mov eax, STK_PRAGMA
    mov rdx, rbx
    LEAVE
90: call p_err

# bool with_is_select() — leaf: the statement after a WITH clause is a
# SELECT / VALUES (else INSERT / REPLACE / UPDATE / DELETE)
#   rcx token, rdx paren depth, rsi scratch
with_is_select:
    LDQ rcx, SQT_PS_TOK
    xor edx, edx                    # paren depth
1:  mov rax, qword ptr [rcx + TK_TYPE]
    test rax, rax
    jz 8f
    cmp rax, T_OP
    jne 3f
    mov rsi, qword ptr [rcx + TK_AUX]
    cmp rsi, O_LP
    jne 2f
    inc rdx
2:  cmp rsi, O_RP
    jne 5f
    dec rdx
    jmp 5f
3:  cmp rax, T_ID
    jne 5f
    test rdx, rdx
    jnz 5f
    mov rsi, qword ptr [rcx + TK_AUX]
    cmp rsi, K_SELECT
    je 8f
    cmp rsi, K_VALUES
    je 8f
    cmp rsi, K_INSERT
    je 7f
    cmp rsi, K_REPLACE
    je 7f
    cmp rsi, K_UPDATE
    je 7f
    cmp rsi, K_DELETE
    je 7f
5:  add rcx, TK_SIZE
    jmp 1b
7:  xor eax, eax
    ret
8:  mov eax, 1
    ret

# pragma_value — [+-] number | name | string → _ps_pragma_arg
pragma_value:
    sub rsp, 8
    mov edi, O_MINUS
    call p_op
    test rax, rax
    jnz 1f
    mov edi, O_PLUS
    call p_op
    test rax, rax
    jz 2f
1:  call p_advance                  # keep the sign token: the arg is the sign
    STQ rax, SQT_PS_PRAGMA_ARG, r11
    call p_advance
    add rsp, 8
    ret
2:  call p_cur
    mov rcx, qword ptr [rax + TK_TYPE]
    cmp rcx, T_INT
    je 3f
    cmp rcx, T_FLOAT
    je 3f
    cmp rcx, T_STR
    je 3f
    cmp rcx, T_QID
    je 3f
    cmp rcx, T_ID
    jne p_err
3:  STQ rax, SQT_PS_PRAGMA_ARG, r11
    call p_advance
    add rsp, 8
    ret

# expr* _sql_parse_expr_toks(toks) — one expression, then T_EOF
FN _sql_parse_expr_toks
    ENTER
    call p_start
    xor edi, edi
    call parse_expr
    mov rbx, rax
    call p_cur
    cmp qword ptr [rax + TK_TYPE], 0
    jne p_err
    mov rax, rbx
    LEAVE

# --------------------------------------------------------------------------
#  SELECT
# --------------------------------------------------------------------------

# bool p_select_start() — SELECT / VALUES / WITH next
    .globl _psx_select_start
_psx_select_start:
p_select_start:
    sub rsp, 8
    mov edi, K_SELECT
    call p_kw
    test rax, rax
    jnz 1f
    mov edi, K_VALUES
    call p_kw
    test rax, rax
    jnz 1f
    mov edi, K_WITH
    call p_kw
1:  add rsp, 8
    ret

# SEL* parse_select() — [WITH ...] core (op core)* [ORDER BY] [LIMIT]
#   rbx latest core, r12 WITH list, r13 compound op, r14 message prefix,
#   r15 operator name
    .globl _psx_parse_select
_psx_parse_select:
parse_select:
    ENTER
    xor r12d, r12d                  # WITH list
    mov edi, K_WITH
    call p_eat_kw
    test rax, rax
    jz 1f
    call parse_with
    mov r12, rax
1:  call parse_core
    mov rbx, rax                    # the latest core (top of the chain)
2:  xor r13d, r13d                  # compound operator
    mov edi, K_UNION
    call p_eat_kw
    test rax, rax
    jz 3f
    mov r13d, CO_UNION
    mov edi, K_ALL
    call p_eat_kw
    test rax, rax
    jz 5f
    mov r13d, CO_UNIONALL
    jmp 5f
3:  mov edi, K_INTERSECT
    call p_eat_kw
    test rax, rax
    jz 4f
    mov r13d, CO_INTERSECT
    jmp 5f
4:  mov edi, K_EXCEPT
    call p_eat_kw
    test rax, rax
    jz 6f
    mov r13d, CO_EXCEPT
5:  call parse_core
    mov qword ptr [rax + SL_OP], r13
    mov qword ptr [rax + SL_PRIOR], rbx
    mov rbx, rax
    jmp 2b
6:  mov qword ptr [rbx + SL_WITH], r12
    mov edi, K_ORDER
    call p_eat_kw
    test rax, rax
    jz 7f
    mov edi, K_BY
    call p_need_kw
    call parse_order_list
    mov qword ptr [rbx + SL_ORDER], rax
7:  mov edi, K_LIMIT
    call p_eat_kw
    test rax, rax
    jz 9f
    xor edi, edi
    call parse_expr
    mov qword ptr [rbx + SL_LIMIT], rax
    mov edi, K_OFFSET
    call p_eat_kw
    test rax, rax
    jnz 8f
    mov edi, O_COMMA
    call p_eat_op
    test rax, rax
    jz 9f
    xor edi, edi                    # LIMIT a, b = LIMIT b OFFSET a
    call parse_expr
    mov rcx, qword ptr [rbx + SL_LIMIT]
    mov qword ptr [rbx + SL_OFFSET], rcx
    mov qword ptr [rbx + SL_LIMIT], rax
    jmp 9f
8:  xor edi, edi
    call parse_expr
    mov qword ptr [rbx + SL_OFFSET], rax
9:  # ORDER BY / LIMIT, then a compound operator: SQLite's own message
    LA r14, l_ob_before
    cmp qword ptr [rbx + SL_ORDER], 0
    jne 10f
    LA r14, l_lim_before
    cmp qword ptr [rbx + SL_LIMIT], 0
    je 19f
10: mov edi, K_UNION
    call p_kw
    test rax, rax
    jz 11f
    mov edi, K_ALL
    mov esi, 1
    call p_kw_at
    LA rsi, l_op_union
    test rax, rax
    jz 18f
    LA rsi, l_op_unionall
    jmp 18f
11: mov edi, K_INTERSECT
    call p_kw
    LA rsi, l_op_intersect
    test rax, rax
    jnz 18f
    mov edi, K_EXCEPT
    call p_kw
    LA rsi, l_op_except
    test rax, rax
    jz 19f
18: mov r15, rsi
    mov rdi, rsi
    call _str_len
    mov rdx, rax
    mov rsi, r15
    mov rdi, r14
    LA rcx, l_not_before
    call _sql_msg
    mov rdi, rax
    call _sql_throw
19: mov rax, rbx
    LEAVE

# LIST* parse_with() — after WITH: [RECURSIVE] cte (, cte)*
#   rbx list, r12 CTE, r13 column names
    .globl _psx_parse_with
_psx_parse_with:
parse_with:
    ENTER
    mov edi, K_RECURSIVE
    call p_eat_kw
    xor ebx, ebx
1:  mov edi, CT_SIZE
    call _sql_alloc
    mov r12, rax
    xor edi, edi
    call p_name
    mov qword ptr [r12 + CT_NAME], rax
    mov qword ptr [r12 + CT_NLEN], rdx
    mov edi, O_LP
    call p_eat_op
    test rax, rax
    jz 3f
    xor r13d, r13d
2:  xor edi, edi
    call p_name
    LDQ rsi, SQT_PS_PREV
    mov rdi, r13
    call _list_push
    mov r13, rax
    mov edi, O_COMMA
    call p_eat_op
    test rax, rax
    jnz 2b
    mov edi, O_RP
    call p_need_op
    mov qword ptr [r12 + CT_COLS], r13
3:  mov edi, K_AS
    call p_need_kw
    mov edi, K_NOT
    call p_eat_kw
    mov r13, rax                    # NOT MATERIALIZED: no hint
    mov edi, K_MATERIALIZED
    call p_eat_kw
    test rax, rax
    jz 4f
    test r13, r13
    jnz 4f
    mov qword ptr [r12 + CT_MAT], 1 # AS MATERIALIZED (subtypes dropped)
4:  mov edi, O_LP
    call p_need_op
    call parse_select
    mov qword ptr [r12 + CT_SEL], rax
    mov edi, O_RP
    call p_need_op
    mov rdi, rbx
    mov rsi, r12
    call _list_push
    mov rbx, rax
    mov edi, O_COMMA
    call p_eat_op
    test rax, rax
    jnz 1b
    mov rax, rbx
    LEAVE

# SEL* parse_core() — SELECT ... | VALUES (...), ...
#   rbx SEL, r12 rows / result columns / windows, r13 row, r14 terms per row
#   (r13, r14 = window name while parsing WINDOW)
parse_core:
    ENTER
    mov edi, SL_SIZE
    call _sql_alloc
    mov rbx, rax
    mov edi, K_VALUES
    call p_eat_kw
    test rax, rax
    jz 10f
    mov qword ptr [rbx + SL_FLAGS], SLF_VALUES
    xor r12d, r12d                  # rows
    mov r14, -1                     # terms per row
1:  mov edi, O_LP
    call p_need_op
    call parse_expr_list
    mov r13, rax
    mov rcx, qword ptr [r13 + L_N]
    cmp r14, -1
    je 2f
    cmp rcx, r14
    je 2f
    LA rdi, l_values_n
    call _sql_throw
2:  mov r14, rcx
    mov edi, O_RP
    call p_need_op
    mov rdi, r12
    mov rsi, r13
    call _list_push
    mov r12, rax
    mov edi, O_COMMA
    call p_eat_op
    test rax, rax
    jnz 1b
    mov qword ptr [rbx + SL_VALUES], r12
    mov rax, rbx
    LEAVE
10: mov edi, K_SELECT
    call p_need_kw
    mov edi, K_DISTINCT
    call p_eat_kw
    test rax, rax
    jz 11f
    mov qword ptr [rbx + SL_FLAGS], SLF_DISTINCT
    jmp 12f
11: mov edi, K_ALL
    call p_eat_kw
12: xor r12d, r12d                  # result columns
13: call parse_result_column
    mov rsi, rax
    mov rdi, r12
    call _list_push
    mov r12, rax
    mov edi, O_COMMA
    call p_eat_op
    test rax, rax
    jnz 13b
    mov qword ptr [rbx + SL_COLS], r12
    mov edi, K_FROM
    call p_eat_kw
    test rax, rax
    jz 14f
    call parse_from
    mov qword ptr [rbx + SL_FROM], rax
14: mov edi, K_WHERE
    call p_eat_kw
    test rax, rax
    jz 15f
    xor edi, edi
    call parse_expr
    mov qword ptr [rbx + SL_WHERE], rax
15: mov edi, K_GROUP
    call p_eat_kw
    test rax, rax
    jz 16f
    mov edi, K_BY
    call p_need_kw
    call parse_expr_list
    mov qword ptr [rbx + SL_GROUP], rax
16: mov edi, K_HAVING
    call p_eat_kw
    test rax, rax
    jz 17f
    xor edi, edi
    call parse_expr
    mov qword ptr [rbx + SL_HAVING], rax
17: mov edi, K_WINDOW
    call p_kw
    test rax, rax
    jz 19f
    mov edi, K_AS                   # WINDOW name AS (...)
    mov esi, 2
    call p_kw_at
    test rax, rax
    jz 19f
    call p_advance
    xor r12d, r12d
18: xor edi, edi
    call p_name
    mov r13, rax
    mov r14, rdx
    mov edi, K_AS
    call p_need_kw
    mov edi, O_LP
    call p_need_op
    call parse_window_spec
    mov qword ptr [rax + WD_NAME], r13
    mov qword ptr [rax + WD_NLEN], r14
    mov rsi, rax
    mov rdi, r12
    call _list_push
    mov r12, rax
    mov edi, O_COMMA
    call p_eat_op
    test rax, rax
    jnz 18b
    mov qword ptr [rbx + SL_WINDOWS], r12
19: mov rax, rbx
    LEAVE

# RC* parse_result_column() — * | t.* | expr [[AS] alias]
#   rbx RC, r12 node / first token
    .globl _psx_parse_result_column
_psx_parse_result_column:
parse_result_column:
    ENTER
    mov edi, RC_SIZE
    call _sql_alloc
    mov rbx, rax
    mov edi, O_STAR
    call p_eat_op
    test rax, rax
    jz 1f
    mov edi, OP_STAR
    call p_node
    mov qword ptr [rbx + RC_EXPR], rax
    jmp 9f
1:  mov edi, 3                      # name . *
    call p_is_name
    test rax, rax
    jz 2f
    mov edi, O_DOT
    mov esi, 1
    call p_op_at
    test rax, rax
    jz 2f
    mov edi, O_STAR
    mov esi, 2
    call p_op_at
    test rax, rax
    jz 2f
    mov edi, OP_STAR
    call p_node
    mov r12, rax
    call p_advance
    mov rcx, qword ptr [rax + TK_PTR]
    mov rdx, qword ptr [rax + TK_LEN]
    mov qword ptr [r12 + E_TBL], rcx
    mov qword ptr [r12 + E_TLEN], rdx
    call p_advance
    call p_advance
    mov qword ptr [rbx + RC_EXPR], r12
    jmp 9f
2:  call p_cur
    mov r12, rax                    # first token (span)
    xor edi, edi
    call parse_expr
    mov qword ptr [rbx + RC_EXPR], rax
    mov rdi, rax
    mov rsi, r12
    call p_span
    mov edi, K_AS
    call p_eat_kw
    test rax, rax
    jz 3f
    mov edi, 3
    call p_name
    mov qword ptr [rbx + RC_ALIAS], rax
    mov qword ptr [rbx + RC_ALEN], rdx
    jmp 9f
3:  mov edi, 1                      # implicit alias: an id or a string
    call p_is_name
    test rax, rax
    jz 9f
    mov edi, K_WINDOW
    call p_kw
    test rax, rax
    jnz 9f
    mov edi, 1
    call p_name
    mov qword ptr [rbx + RC_ALIAS], rax
    mov qword ptr [rbx + RC_ALEN], rdx
9:  mov rax, rbx
    LEAVE

# LIST* parse_expr_list() — expr (, expr)*
#   rbx list
    .globl _psx_parse_expr_list
_psx_parse_expr_list:
parse_expr_list:
    ENTER
    xor ebx, ebx
1:  xor edi, edi
    call parse_expr
    mov rsi, rax
    mov rdi, rbx
    call _list_push
    mov rbx, rax
    mov edi, O_COMMA
    call p_eat_op
    test rax, rax
    jnz 1b
    mov rax, rbx
    LEAVE

# LIST* parse_order_list() — term (, term)*: expr [ASC|DESC] [NULLS FIRST|LAST]
#   rbx list, r12 term, r13 flags
    .globl _psx_parse_order_list
_psx_parse_order_list:
parse_order_list:
    ENTER
    xor ebx, ebx
1:  mov edi, OT_SIZE
    call _sql_alloc
    mov r12, rax
    mov qword ptr [r12 + OT_COL], -1
    xor edi, edi
    call parse_expr
    mov qword ptr [r12 + OT_EXPR], rax
    xor r13d, r13d
    mov edi, K_ASC
    call p_eat_kw
    test rax, rax
    jnz 2f
    mov edi, K_DESC
    call p_eat_kw
    test rax, rax
    jz 2f
    or r13, OTF_DESC
2:  mov edi, K_NULLS
    call p_eat_kw
    test rax, rax
    jz 4f
    mov edi, K_FIRST
    call p_eat_kw
    test rax, rax
    jz 3f
    or r13, OTF_NULLSFIRST
    jmp 4f
3:  mov edi, K_LAST
    call p_need_kw
    or r13, OTF_NULLSLAST
4:  mov qword ptr [r12 + OT_FLAGS], r13
    mov rdi, rbx
    mov rsi, r12
    call _list_push
    mov rbx, rax
    mov edi, O_COMMA
    call p_eat_op
    test rax, rax
    jnz 1b
    mov rax, rbx
    LEAVE

# --------------------------------------------------------------------------
#  FROM
# --------------------------------------------------------------------------

# LIST* parse_from() — item (joinop item [ON e | USING (names)])*
#   rbx list, r12 join type of the next item, r13 item, r14 USING names
    .globl _psx_parse_from
_psx_parse_from:
parse_from:
    ENTER
    xor ebx, ebx                    # list
    xor r12d, r12d                  # join type of the next item
1:  call parse_from_item
    mov r13, rax
    mov qword ptr [r13 + SR_JOIN], r12
    test rbx, rbx                   # ON / USING (not on the first item)
    jz 3f
    mov edi, K_ON
    call p_eat_kw
    test rax, rax
    jz 2f
    xor edi, edi
    call parse_expr
    mov qword ptr [r13 + SR_ON], rax
    jmp 3f
2:  mov edi, K_USING
    call p_eat_kw
    test rax, rax
    jz 3f
    mov edi, O_LP
    call p_need_op
    xor r14d, r14d
21: xor edi, edi
    call p_name
    LDQ rsi, SQT_PS_PREV
    mov rdi, r14
    call _list_push
    mov r14, rax
    mov edi, O_COMMA
    call p_eat_op
    test rax, rax
    jnz 21b
    mov edi, O_RP
    call p_need_op
    mov qword ptr [r13 + SR_USING], r14
3:  mov rdi, rbx
    mov rsi, r13
    call _list_push
    mov rbx, rax
    # join operator
    mov edi, O_COMMA
    call p_eat_op
    test rax, rax
    jz 4f
    mov r12d, JT_INNER              # a comma: an inner join (not CROSS)
    jmp 1b
4:  xor r12d, r12d
5:  mov edi, K_NATURAL
    call p_eat_kw
    test rax, rax
    jz 51f
    or r12, JT_NATURAL
    jmp 5b
51: mov edi, K_LEFT
    call p_eat_kw
    test rax, rax
    jz 52f
    or r12, JT_LEFT
    jmp 5b
52: mov edi, K_RIGHT
    call p_eat_kw
    test rax, rax
    jz 53f
    or r12, JT_RIGHT
    jmp 5b
53: mov edi, K_FULL
    call p_eat_kw
    test rax, rax
    jz 54f
    or r12, (JT_LEFT | JT_RIGHT)
    jmp 5b
54: mov edi, K_OUTER
    call p_eat_kw
    test rax, rax
    jz 55f
    or r12, JT_OUTER
    jmp 5b
55: mov edi, K_INNER
    call p_eat_kw
    test rax, rax
    jz 56f
    or r12, JT_INNER
    jmp 5b
56: mov edi, K_CROSS
    call p_eat_kw
    test rax, rax
    jz 57f
    or r12, (JT_INNER | JT_CROSS)
    jmp 5b
57: mov edi, K_JOIN
    call p_eat_kw
    test rax, rax
    jnz 58f
    test r12, r12                   # join words without JOIN
    jnz p_err
    mov rax, rbx
    LEAVE
58: test r12, JT_OUTER              # OUTER needs LEFT / RIGHT / FULL
    jz 59f
    test r12, (JT_LEFT | JT_RIGHT)
    jz 60f
59: test r12, (JT_LEFT | JT_RIGHT)
    jnz 1b
    or r12, JT_INNER
    jmp 1b
60: LA rdi, l_unkjoin               # "OUTER JOIN"
    call _sql_throw

# SRC* parse_from_item()
#   rbx SRC, r12 SEL of a ( join ), r13 its * node
parse_from_item:
    ENTER
    mov edi, SR_SIZE
    call _sql_alloc
    mov rbx, rax
    mov edi, O_LP
    call p_eat_op
    test rax, rax
    jz 10f
    call p_select_start
    test rax, rax
    jz 5f
    call parse_select               # ( select )
    mov qword ptr [rbx + SR_SUB], rax
    mov qword ptr [rbx + SR_KIND], SK_SUBQ
    mov edi, O_RP
    call p_need_op
    jmp 20f
5:  # ( join ) — a subquery SELECT * FROM join
    mov edi, SL_SIZE
    call _sql_alloc
    mov r12, rax
    call parse_from
    mov qword ptr [r12 + SL_FROM], rax
    mov edi, OP_STAR
    call p_node
    mov r13, rax
    mov edi, RC_SIZE
    call _sql_alloc
    mov qword ptr [rax + RC_EXPR], r13
    mov rsi, rax
    xor edi, edi
    call _list_push
    mov qword ptr [r12 + SL_COLS], rax
    mov qword ptr [rbx + SR_SUB], r12
    mov qword ptr [rbx + SR_KIND], SK_SUBQ
    mov edi, O_RP
    call p_need_op
    jmp 20f
10: mov edi, 3                      # [schema.]name [(args)]
    call p_name
    mov qword ptr [rbx + SR_NAME], rax
    mov qword ptr [rbx + SR_NLEN], rdx
    mov qword ptr [rbx + SR_KIND], SK_TABLE
    mov edi, O_DOT
    call p_eat_op
    test rax, rax
    jz 11f
    mov edi, 3
    call p_name
    mov qword ptr [rbx + SR_NAME], rax
    mov qword ptr [rbx + SR_NLEN], rdx
11: mov edi, O_LP
    call p_eat_op
    test rax, rax
    jz 20f
    mov qword ptr [rbx + SR_KIND], SK_TVF
    mov edi, O_RP
    call p_eat_op
    test rax, rax
    jnz 20f
    call parse_expr_list
    mov qword ptr [rbx + SR_ARGS], rax
    mov edi, O_RP
    call p_need_op
20: mov rcx, qword ptr [rbx + SR_NAME]  # the alias defaults to the name
    mov rdx, qword ptr [rbx + SR_NLEN]
    mov qword ptr [rbx + SR_ALIAS], rcx
    mov qword ptr [rbx + SR_ALEN], rdx
    mov edi, K_AS
    call p_eat_kw
    test rax, rax
    jz 21f
    mov edi, 3
    call p_name
    mov qword ptr [rbx + SR_ALIAS], rax
    mov qword ptr [rbx + SR_ALEN], rdx
    jmp 22f
21: mov edi, 1                      # implicit alias (not a join keyword)
    call p_is_name
    test rax, rax
    jz 22f
    mov edi, K_WINDOW
    call p_kw
    test rax, rax
    jnz 22f
    mov edi, 1
    call p_name
    mov qword ptr [rbx + SR_ALIAS], rax
    mov qword ptr [rbx + SR_ALEN], rdx
22: mov edi, K_INDEXED              # INDEXED BY name | NOT INDEXED
    call p_eat_kw
    test rax, rax
    jz 23f
    mov edi, K_BY
    call p_need_kw
    xor edi, edi
    call p_name
    mov qword ptr [rbx + SR_HINT], rax
    mov qword ptr [rbx + SR_HINTL], rdx
    jmp 24f
23: mov edi, K_NOT
    call p_kw
    test rax, rax
    jz 24f
    mov edi, K_INDEXED
    mov esi, 1
    call p_kw_at
    test rax, rax
    jz 24f
    call p_advance
    call p_advance
    mov qword ptr [rbx + SR_HINTL], -1
24: mov rax, rbx
    LEAVE

# --------------------------------------------------------------------------
#  window specification (after the '(')
# --------------------------------------------------------------------------

# WD* parse_window_spec() — [base] [PARTITION BY ...] [ORDER BY ...] [frame] ')'
#   rbx WD, r12 frame type / exclusion
parse_window_spec:
    ENTER
    mov edi, WD_SIZE
    call _sql_alloc
    mov rbx, rax
    xor edi, edi                    # a base window name (not a keyword)
    call p_is_name
    test rax, rax
    jz 1f
    mov edi, K_PARTITION
    call p_kw
    test rax, rax
    jnz 1f
    mov edi, K_ORDER
    call p_kw
    test rax, rax
    jnz 1f
    mov edi, K_RANGE
    call p_kw
    test rax, rax
    jnz 1f
    mov edi, K_ROWS
    call p_kw
    test rax, rax
    jnz 1f
    mov edi, K_GROUPS
    call p_kw
    test rax, rax
    jnz 1f
    xor edi, edi
    call p_name
    mov qword ptr [rbx + WD_BASE], rax
    mov qword ptr [rbx + WD_BLEN], rdx
1:  mov edi, K_PARTITION
    call p_eat_kw
    test rax, rax
    jz 2f
    mov edi, K_BY
    call p_need_kw
    call parse_expr_list
    mov qword ptr [rbx + WD_PART], rax
2:  mov edi, K_ORDER
    call p_eat_kw
    test rax, rax
    jz 3f
    mov edi, K_BY
    call p_need_kw
    call parse_order_list
    mov qword ptr [rbx + WD_ORDER], rax
3:  mov r12d, FR_RANGE
    mov edi, K_RANGE
    call p_eat_kw
    test rax, rax
    jnz 4f
    mov r12d, FR_ROWS
    mov edi, K_ROWS
    call p_eat_kw
    test rax, rax
    jnz 4f
    mov r12d, FR_GROUPS
    mov edi, K_GROUPS
    call p_eat_kw
    test rax, rax
    jz 9f
4:  mov qword ptr [rbx + WD_FTYPE], r12
    mov edi, K_BETWEEN
    call p_eat_kw
    test rax, rax
    jz 5f
    call parse_frame_bound
    mov qword ptr [rbx + WD_STYPE], rax
    mov qword ptr [rbx + WD_SEXPR], rdx
    mov edi, K_AND
    call p_need_kw
    call parse_frame_bound
    mov qword ptr [rbx + WD_ETYPE], rax
    mov qword ptr [rbx + WD_EEXPR], rdx
    jmp 6f
5:  call parse_frame_bound
    mov qword ptr [rbx + WD_STYPE], rax
    mov qword ptr [rbx + WD_SEXPR], rdx
    mov qword ptr [rbx + WD_ETYPE], FB_CURRENT
6:  mov edi, K_EXCLUDE
    call p_eat_kw
    test rax, rax
    jz 9f
    mov edi, K_NO
    call p_eat_kw
    test rax, rax
    jz 7f
    mov edi, K_OTHERS
    call p_need_kw
    jmp 9f
7:  mov r12d, FX_CURRENT
    mov edi, K_CURRENT
    call p_eat_kw
    test rax, rax
    jz 71f
    mov edi, K_ROW
    call p_need_kw
    jmp 8f
71: mov r12d, FX_GROUP
    mov edi, K_GROUP
    call p_eat_kw
    test rax, rax
    jnz 8f
    mov r12d, FX_TIES
    mov edi, K_TIES
    call p_need_kw
8:  mov qword ptr [rbx + WD_EXCL], r12
9:  mov edi, O_RP
    call p_need_op
    mov rax, rbx
    LEAVE

# (type, expr) parse_frame_bound()
#   rbx type, r12 expr
parse_frame_bound:
    ENTER
    mov edi, K_UNBOUNDED
    call p_eat_kw
    test rax, rax
    jz 2f
    mov edi, K_PRECEDING
    call p_eat_kw
    mov ebx, FB_UNB_PREC
    test rax, rax
    jnz 8f
    mov edi, K_FOLLOWING
    call p_need_kw
    mov ebx, FB_UNB_FOLL
    jmp 8f
2:  mov edi, K_CURRENT
    call p_kw
    test rax, rax
    jz 3f
    mov edi, K_ROW
    mov esi, 1
    call p_kw_at
    test rax, rax
    jz 3f
    call p_advance
    call p_advance
    mov ebx, FB_CURRENT
    jmp 8f
3:  xor edi, edi
    call parse_expr
    mov r12, rax
    mov ebx, FB_PREC
    mov edi, K_PRECEDING
    call p_eat_kw
    test rax, rax
    jnz 9f
    mov ebx, FB_FOLL
    mov edi, K_FOLLOWING
    call p_need_kw
    jmp 9f
8:  xor r12d, r12d
9:  mov rax, rbx
    mov rdx, r12
    LEAVE

# --------------------------------------------------------------------------
#  expressions
#  precedence: 1 OR, 2 AND, 3 NOT, 4 = == != <> IS IN LIKE GLOB MATCH
#  REGEXP BETWEEN ISNULL NOTNULL, 5 < <= > >=, 6 ESCAPE, 7 & | << >>,
#  8 + -, 9 * / %, 10 || -> ->>, 11 COLLATE, 12 unary
# --------------------------------------------------------------------------

# node* parse_expr(minprec)
#   rbx minimum precedence, r12 left, r13 current token, r14 keyword /
#   operator, r15 NOT flag (EF_*), [rsp + X24] node op / temporaries,
#   [rsp + X25] precedence / temporaries
    .globl _psx_parse_expr
_psx_parse_expr:
parse_expr:
    ENTER 16
    mov rbx, rdi                    # minimum precedence
    cmp rbx, 3
    jg 1f
    mov edi, K_NOT
    call p_kw
    test rax, rax
    jz 1f
    call p_advance                  # NOT EXISTS: NOT applied to EXISTS
    mov edi, 3
    call parse_expr
    mov rsi, rax
    mov edi, OP_NOT
    xor edx, edx
    call p_bin
    mov r12, rax
    jmp 10f
1:  call parse_unary
    mov r12, rax                    # left
10: # binary / postfix operators
    call p_cur
    mov r13, rax
    mov rcx, qword ptr [r13 + TK_TYPE]
    cmp rcx, T_OP
    je 20f
    cmp rcx, T_ID
    jne 99f
    mov r14, qword ptr [r13 + TK_AUX]   # keyword
    cmp r14, K_OR
    jne 11f
    cmp rbx, 1
    jg 99f
    call p_advance
    mov edi, 2
    call parse_expr
    mov rdx, rax
    mov rsi, r12
    mov edi, OP_OR
    call p_bin
    mov r12, rax
    jmp 10b
11: cmp r14, K_AND
    jne 12f
    cmp rbx, 2
    jg 99f
    call p_advance
    mov edi, 3
    call parse_expr
    mov rdx, rax
    mov rsi, r12
    mov edi, OP_AND
    call p_bin
    mov r12, rax
    jmp 10b
12: cmp r14, K_COLLATE
    je 40f
    cmp rbx, 4                      # level 4 keywords
    jg 99f
    xor r15d, r15d                  # NOT flag
    cmp r14, K_NOT
    jne 13f
    mov edi, K_NULL                 # x NOT NULL
    mov esi, 1
    call p_kw_at
    test rax, rax
    jz 121f
    call p_advance
    call p_advance
    mov edi, OP_ISNULL
    mov rsi, r12
    xor edx, edx
    call p_bin
    mov qword ptr [rax + E_FLAGS], EF_NOT
    mov r12, rax
    jmp 10b
121: LDQ rcx, SQT_PS_TOK            # NOT LIKE / GLOB / ... / IN / BETWEEN
    cmp qword ptr [rcx + (TK_SIZE + TK_TYPE)], T_ID
    jne 99f
    mov r14, qword ptr [rcx + (TK_SIZE + TK_AUX)]
    cmp r14, K_LIKE
    je 122f
    cmp r14, K_GLOB
    je 122f
    cmp r14, K_REGEXP
    je 122f
    cmp r14, K_MATCH
    je 122f
    cmp r14, K_IN
    je 122f
    cmp r14, K_BETWEEN
    jne 99f
122: call p_advance
    mov r15d, EF_NOT
13: cmp r14, K_ISNULL
    je 30f
    cmp r14, K_NOTNULL
    je 31f
    cmp r14, K_IS
    je 32f
    cmp r14, K_LIKE
    je 33f
    cmp r14, K_GLOB
    je 33f
    cmp r14, K_REGEXP
    je 35f
    cmp r14, K_MATCH
    je 35f
    cmp r14, K_BETWEEN
    je 36f
    cmp r14, K_IN
    je 37f
    test r15, r15
    jnz p_err
    jmp 99f

20: # operator tokens
    mov r14, qword ptr [r13 + TK_AUX]
    xor eax, eax                    # node op
    xor ecx, ecx                    # precedence
    cmp r14, O_EQ
    jne 201f
    mov eax, OP_EQ
    mov ecx, 4
201: cmp r14, O_NE
    jne 202f
    mov eax, OP_NE
    mov ecx, 4
202: cmp r14, O_LT
    jne 203f
    mov eax, OP_LT
    mov ecx, 5
203: cmp r14, O_LE
    jne 204f
    mov eax, OP_LE
    mov ecx, 5
204: cmp r14, O_GT
    jne 205f
    mov eax, OP_GT
    mov ecx, 5
205: cmp r14, O_GE
    jne 206f
    mov eax, OP_GE
    mov ecx, 5
206: cmp r14, O_BITAND
    jne 207f
    mov eax, OP_BITAND
    mov ecx, 7
207: cmp r14, O_BITOR
    jne 208f
    mov eax, OP_BITOR
    mov ecx, 7
208: cmp r14, O_LSHIFT
    jne 209f
    mov eax, OP_SHL
    mov ecx, 7
209: cmp r14, O_RSHIFT
    jne 210f
    mov eax, OP_SHR
    mov ecx, 7
210: cmp r14, O_PLUS
    jne 211f
    mov eax, OP_ADD
    mov ecx, 8
211: cmp r14, O_MINUS
    jne 212f
    mov eax, OP_SUB
    mov ecx, 8
212: cmp r14, O_STAR
    jne 213f
    mov eax, OP_MUL
    mov ecx, 9
213: cmp r14, O_SLASH
    jne 214f
    mov eax, OP_DIV
    mov ecx, 9
214: cmp r14, O_REM
    jne 215f
    mov eax, OP_MOD
    mov ecx, 9
215: cmp r14, O_CONCAT
    jne 216f
    mov eax, OP_CONCAT
    mov ecx, 10
216: cmp r14, O_PTR
    je 217f
    cmp r14, O_PTR2
    jne 218f
217: mov eax, OP_FUNC
    mov ecx, 10
218: test rcx, rcx
    jz 99f
    cmp rcx, rbx
    jl 99f
    mov qword ptr [rsp + X24], rax
    mov qword ptr [rsp + X25], rcx
    call p_advance
    mov rdi, qword ptr [rsp + X25]  # left associative
    inc rdi
    call parse_expr
    mov rdx, rax
    mov rsi, r12
    mov rdi, qword ptr [rsp + X24]
    call p_bin
    mov r12, rax
    cmp qword ptr [rsp + X24], OP_FUNC  # a -> b: the function "->"(a, b)
    jne 10b
    mov rcx, qword ptr [r12 + E_L]
    mov rdx, qword ptr [r12 + E_R]
    mov qword ptr [rsp + X24], rcx
    mov qword ptr [rsp + X25], rdx
    mov qword ptr [r12 + E_L], 0
    mov qword ptr [r12 + E_R], 0
    xor edi, edi
    mov rsi, qword ptr [rsp + X24]
    call _list_push
    mov rdi, rax
    mov rsi, qword ptr [rsp + X25]
    call _list_push
    mov qword ptr [r12 + E_LIST], rax
    LA rcx, l_arrow
    mov edx, 2
    cmp r14, O_PTR
    je 219f
    LA rcx, l_arrow2
    mov edx, 3
219: mov qword ptr [r12 + E_NAME], rcx
    mov qword ptr [r12 + E_NLEN], rdx
    jmp 10b

30: call p_advance                  # ISNULL
    mov edi, OP_ISNULL
    mov rsi, r12
    xor edx, edx
    call p_bin
    mov r12, rax
    jmp 10b
31: call p_advance                  # NOTNULL
    mov edi, OP_ISNULL
    mov rsi, r12
    xor edx, edx
    call p_bin
    mov qword ptr [rax + E_FLAGS], EF_NOT
    mov r12, rax
    jmp 10b
32: call p_advance                  # IS [NOT] [DISTINCT FROM]
    mov edi, K_NOT
    call p_eat_kw
    test rax, rax
    jz 321f
    xor r15, EF_NOT
321: mov edi, K_DISTINCT
    call p_eat_kw
    test rax, rax
    jz 322f
    xor r15, EF_NOT
    mov edi, K_FROM
    call p_need_kw
322: mov edi, 5
    call parse_expr
    mov rdx, rax
    mov rsi, r12
    mov edi, OP_IS
    call p_bin
    mov qword ptr [rax + E_FLAGS], r15
    mov r12, rax
    jmp 10b
33: call p_advance                  # [NOT] LIKE / GLOB pattern [ESCAPE e]
    mov edi, 5
    call parse_expr
    mov rdx, rax
    mov rsi, r12
    mov edi, OP_LIKE
    call p_bin
    mov r12, rax
    cmp r14, K_GLOB
    jne 331f
    or r15, EF_GLOB
331: mov qword ptr [r12 + E_FLAGS], r15
    mov edi, K_ESCAPE
    call p_eat_kw
    test rax, rax
    jz 10b
    mov edi, 6
    call parse_expr
    mov qword ptr [r12 + E_X], rax
    jmp 10b
35: call p_advance                  # [NOT] REGEXP / MATCH: function(y, x)
    mov edi, 5
    call parse_expr
    mov rsi, rax
    xor edi, edi
    call _list_push
    mov rdi, rax
    mov rsi, r12
    call _list_push
    mov qword ptr [rsp + X24], rax
    mov edi, OP_FUNC
    call p_node
    mov rcx, qword ptr [rsp + X24]
    mov qword ptr [rax + E_LIST], rcx
    LA rcx, l_regexp
    mov edx, 6
    cmp r14, K_REGEXP
    je 351f
    LA rcx, l_match
    mov edx, 5
351: mov qword ptr [rax + E_NAME], rcx
    mov qword ptr [rax + E_NLEN], rdx
    mov r12, rax
    test r15, r15
    jz 10b
    mov rsi, rax
    mov edi, OP_NOT
    xor edx, edx
    call p_bin
    mov r12, rax
    jmp 10b
36: call p_advance                  # [NOT] BETWEEN lo AND hi
    mov edi, 5
    call parse_expr
    mov qword ptr [rsp + X24], rax
    mov edi, K_AND
    call p_need_kw
    mov edi, 5
    call parse_expr
    mov qword ptr [rsp + X25], rax
    mov edi, OP_BETWEEN
    mov rsi, r12
    mov rdx, qword ptr [rsp + X24]
    call p_bin
    mov rcx, qword ptr [rsp + X25]
    mov qword ptr [rax + E_X], rcx
    mov qword ptr [rax + E_FLAGS], r15
    mov r12, rax
    jmp 10b
37: call p_advance                  # [NOT] IN
    mov edi, O_LP
    call p_eat_op
    test rax, rax
    jz 375f
    call p_select_start
    test rax, rax
    jz 372f
    call parse_select               # IN (SELECT ...)
    mov qword ptr [rsp + X24], rax
    mov edi, O_RP
    call p_need_op
    mov edi, OP_INSEL
    mov rsi, r12
    xor edx, edx
    call p_bin
    mov rcx, qword ptr [rsp + X24]
    mov qword ptr [rax + E_AUX], rcx
    jmp 379f
372: mov qword ptr [rsp + X24], 0   # IN (list) / IN ()
    mov edi, O_RP
    call p_eat_op
    test rax, rax
    jnz 373f
    call parse_expr_list
    mov qword ptr [rsp + X24], rax
    mov edi, O_RP
    call p_need_op
373: cmp qword ptr [rsp + X24], 0
    jne 374f
    call _list_new
    mov qword ptr [rsp + X24], rax
374: mov rcx, qword ptr [rsp + X24] # x IN (constant): x = constant, as
    cmp qword ptr [rcx + L_N], 1    # SQLite's parser rewrites it
    jne 378f
    cmp qword ptr [r12 + E_OP], OP_VECTOR
    je 378f
    mov rdx, qword ptr [rcx + L_DATA]
    mov rdx, qword ptr [rdx]
    mov rax, qword ptr [rdx + E_OP]
    cmp rax, OP_LIT
    je 376f
    cmp rax, OP_PARAM
    jne 378f
376: mov edi, OP_EQ
    mov rsi, r12
    call p_bin                      # rdx = the constant
    test r15, r15
    jz 377f
    mov rsi, rax
    mov edi, OP_NOT
    xor edx, edx
    call p_bin
377: mov r12, rax
    jmp 10b
378: mov edi, OP_INLIST
    mov rsi, r12
    xor edx, edx
    call p_bin
    mov rcx, qword ptr [rsp + X24]
    mov qword ptr [rax + E_LIST], rcx
    jmp 379f
375: call parse_from_item           # IN table / IN tvf(args)
    mov qword ptr [rsp + X25], rax
    mov edi, SL_SIZE
    call _sql_alloc
    mov qword ptr [rsp + X24], rax
    xor edi, edi
    mov rsi, qword ptr [rsp + X25]
    call _list_push
    mov rcx, qword ptr [rsp + X24]
    mov qword ptr [rcx + SL_FROM], rax
    mov edi, OP_STAR
    call p_node
    mov qword ptr [rsp + X25], rax
    mov edi, RC_SIZE
    call _sql_alloc
    mov rcx, qword ptr [rsp + X25]
    mov qword ptr [rax + RC_EXPR], rcx
    mov rsi, rax
    xor edi, edi
    call _list_push
    mov rcx, qword ptr [rsp + X24]
    mov qword ptr [rcx + SL_COLS], rax
    mov edi, OP_INSEL
    mov rsi, r12
    xor edx, edx
    call p_bin
    mov rcx, qword ptr [rsp + X24]
    mov qword ptr [rax + E_AUX], rcx
379: mov qword ptr [rax + E_FLAGS], r15
    mov r12, rax
    jmp 10b
40: cmp rbx, 11                     # COLLATE name (postfix)
    jg 99f
    call p_advance
    mov edi, 1
    call p_name
    mov qword ptr [rsp + X24], rax
    mov qword ptr [rsp + X25], rdx
    mov edi, OP_COLLATE
    mov rsi, r12
    xor edx, edx
    call p_bin
    mov rcx, qword ptr [rsp + X24]
    mov qword ptr [rax + E_NAME], rcx
    mov rcx, qword ptr [rsp + X25]
    mov qword ptr [rax + E_NLEN], rcx
    mov r12, rax
    jmp 10b
99: mov rax, r12
    LEAVE

# node* parse_unary() — - + ~ NOT prefix, then a primary
#   rbx operand
parse_unary:
    ENTER
    mov edi, K_NOT
    call p_eat_kw
    test rax, rax
    jz 0f
    mov edi, 3
    call parse_expr
    mov rsi, rax
    mov edi, OP_NOT
    xor edx, edx
    call p_bin
    LEAVE
0:  mov edi, O_MINUS
    call p_eat_op
    test rax, rax
    jz 2f
    call parse_unary
    mov rbx, rax
    cmp qword ptr [rbx + E_OP], OP_LIT  # -<literal>: fold
    jne 1f
    mov rcx, qword ptr [rbx + E_V]
    cmp rcx, V_INT
    je 11f
    cmp rcx, V_FLOAT
    jne 1f
    test qword ptr [rbx + E_FLAGS], EF_ROWID  # 9223372036854775808 → INT64_MIN
    jz 12f
    mov qword ptr [rbx + E_V], V_INT
    movabs rcx, 0x8000000000000000
    mov qword ptr [rbx + (E_V + 8)], rcx
    jmp 13f
12: movabs rcx, 0x8000000000000000
    xor qword ptr [rbx + (E_V + 8)], rcx
    jmp 13f
11: mov rcx, qword ptr [rbx + (E_V + 8)]
    movabs rdx, 0x8000000000000000  # -INT64_MIN cannot be folded
    cmp rcx, rdx
    je 1f
    neg rcx
    mov qword ptr [rbx + (E_V + 8)], rcx
13: mov qword ptr [rbx + E_FLAGS], 0
    mov rax, rbx
    LEAVE
1:  mov edi, OP_NEG
    mov rsi, rbx
    xor edx, edx
    call p_bin
    LEAVE
2:  mov edi, O_PLUS
    call p_eat_op
    test rax, rax
    jz 3f
    call parse_unary
    LEAVE
3:  mov edi, O_BITNOT
    call p_eat_op
    test rax, rax
    jz 4f
    call parse_unary
    mov rsi, rax
    mov edi, OP_BITNOT
    xor edx, edx
    call p_bin
    LEAVE
4:  call parse_primary
    LEAVE

# node* p_lit(type, a, b)
    .globl _psx_lit
_psx_lit:
p_lit:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov edi, OP_LIT
    call p_node
    mov qword ptr [rax + E_V], rbx
    mov qword ptr [rax + (E_V + 8)], r12
    mov qword ptr [rax + (E_V + 16)], r13
    pop r13
    pop r12
    pop rbx
    ret

# node* parse_primary()
#   rbx token, r12 its type / a node, r13 keyword / name ptr / subexpr,
#   r14 name len / list, r15 node, [rsp + X24] window def / CASE list
parse_primary:
    ENTER 16
    call p_cur
    mov rbx, rax
    mov r12, qword ptr [rbx + TK_TYPE]
    cmp r12, T_INT
    jne 1f
    call p_advance
    mov edi, V_INT
    mov rsi, qword ptr [rbx + TK_AUX]
    xor edx, edx
    call p_lit
    LEAVE
1:  cmp r12, T_FLOAT
    jne 2f
    call p_advance
    mov edi, V_FLOAT
    mov rsi, qword ptr [rbx + TK_AUX]
    xor edx, edx
    call p_lit
    mov r12, rax
    mov rdi, qword ptr [rbx + TK_PTR]   # 9223372036854775808: may be negated
    mov rsi, qword ptr [rbx + TK_LEN]
    LA rdx, l_big63
    call _slice_eq_cstr
    test rax, rax
    jz 11f
    mov qword ptr [r12 + E_FLAGS], EF_ROWID
11: mov rax, r12
    LEAVE
2:  cmp r12, T_STR
    jne 3f
    call p_advance
    mov edi, V_STR
    mov rsi, qword ptr [rbx + TK_PTR]
    mov rdx, qword ptr [rbx + TK_LEN]
    call p_lit
    LEAVE
3:  cmp r12, T_BLOB
    jne 4f
    call p_advance
    mov edi, V_BLOB
    mov rsi, qword ptr [rbx + TK_PTR]
    mov rdx, qword ptr [rbx + TK_LEN]
    call p_lit
    LEAVE
4:  cmp r12, T_VAR
    jne 5f
    call p_advance
    call p_param
    LEAVE
5:  cmp r12, T_OP
    jne 6f
    cmp qword ptr [rbx + TK_AUX], O_LP
    jne 90f
    call p_advance
    call p_select_start
    test rax, rax
    jz 51f
    call parse_select               # (SELECT ...)
    mov r13, rax
    mov edi, O_RP
    call p_need_op
    mov edi, OP_SUBQ
    call p_node
    mov qword ptr [rax + E_AUX], r13
    LEAVE
51: xor edi, edi
    call parse_expr
    mov r13, rax
    mov edi, O_COMMA
    call p_op
    test rax, rax
    jz 53f
    xor edi, edi                    # (a, b, ...) row value
    mov rsi, r13
    call _list_push
    mov r14, rax
52: mov edi, O_COMMA
    call p_eat_op
    test rax, rax
    jz 521f
    xor edi, edi
    call parse_expr
    mov rsi, rax
    mov rdi, r14
    call _list_push
    jmp 52b
521: mov edi, O_RP
    call p_need_op
    mov edi, OP_VECTOR
    call p_node
    mov qword ptr [rax + E_LIST], r14
    LEAVE
53: mov edi, O_RP
    call p_need_op
    mov rax, r13
    LEAVE
6:  cmp r12, T_ID
    je 61f
    cmp r12, T_QID
    je 70f
    jmp 90f
61: mov r13, qword ptr [rbx + TK_AUX]   # keywords with a meaning here
    cmp r13, K_NULL
    jne 62f
    call p_advance
    mov edi, V_NULL
    xor esi, esi
    xor edx, edx
    call p_lit
    LEAVE
62: cmp r13, K_CAST
    je 80f
    cmp r13, K_CASE
    je 85f
    cmp r13, K_EXISTS
    je 88f
    cmp r13, K_CURRENT_TIME
    je 63f
    cmp r13, K_CURRENT_DATE
    je 64f
    cmp r13, K_CURRENT_TIMESTAMP
    je 65f
    cmp r13, K_RAISE
    je 89f
    test r13, r13
    jz 70f
    mov rdi, r13
    call _sql_kw_flags
    cmp rax, 1
    je 90f                          # reserved
    jmp 70f
63: LA r14, l_ct
    mov r15d, 12
    jmp 66f
64: LA r14, l_cd
    mov r15d, 12
    jmp 66f
65: LA r14, l_cts
    mov r15d, 17
66: call p_advance
    mov edi, OP_FUNC
    call p_node
    mov qword ptr [rax + E_NAME], r14
    mov qword ptr [rax + E_NLEN], r15
    mov r14, rax
    call _list_new
    mov qword ptr [r14 + E_LIST], rax
    mov rax, r14
    LEAVE
70: # a name: column, t.column, s.t.column, or a function call
    call p_advance
    mov r13, qword ptr [rbx + TK_PTR]
    mov r14, qword ptr [rbx + TK_LEN]
    mov edi, O_LP
    call p_eat_op
    test rax, rax
    jnz 75f
    mov edi, OP_ID
    call p_node
    mov r15, rax
    mov qword ptr [r15 + E_NAME], r13
    mov qword ptr [r15 + E_NLEN], r14
    cmp qword ptr [rbx + TK_TYPE], T_QID    # "x": may fall back to a string
    jne 71f
    mov rcx, qword ptr [rbx + TK_SRC]
    cmp byte ptr [rcx], 34
    jne 71f
    mov qword ptr [r15 + E_FLAGS], EF_DQS
71: mov edi, O_DOT
    call p_eat_op
    test rax, rax
    jz 74f
    mov rcx, qword ptr [r15 + E_NAME]   # the name so far was a qualifier
    mov rdx, qword ptr [r15 + E_NLEN]
    mov qword ptr [r15 + E_TBL], rcx
    mov qword ptr [r15 + E_TLEN], rdx
    mov qword ptr [r15 + E_FLAGS], 0
    mov edi, 2
    call p_name
    mov qword ptr [r15 + E_NAME], rax
    mov qword ptr [r15 + E_NLEN], rdx
    mov edi, O_DOT
    call p_eat_op
    test rax, rax
    jz 74f
    mov rcx, qword ptr [r15 + E_NAME]   # schema.table.column
    mov rdx, qword ptr [r15 + E_NLEN]
    mov qword ptr [r15 + E_TBL], rcx
    mov qword ptr [r15 + E_TLEN], rdx
    mov edi, 2
    call p_name
    mov qword ptr [r15 + E_NAME], rax
    mov qword ptr [r15 + E_NLEN], rdx
74: mov rax, r15
    LEAVE
75: # function call: name ( [DISTINCT|ALL] args | * ) [FILTER (WHERE e)] [OVER ...]
    mov edi, OP_FUNC
    call p_node
    mov r15, rax
    mov qword ptr [r15 + E_NAME], r13
    mov qword ptr [r15 + E_NLEN], r14
    mov edi, O_STAR
    call p_eat_op
    test rax, rax
    jz 751f
    mov qword ptr [r15 + E_FLAGS], EF_STAR
    call _list_new
    mov qword ptr [r15 + E_LIST], rax
    mov edi, O_RP
    call p_need_op
    jmp 76f
751: mov edi, O_RP
    call p_eat_op
    test rax, rax
    jz 752f
    call _list_new
    mov qword ptr [r15 + E_LIST], rax
    jmp 76f
752: mov edi, K_DISTINCT
    call p_eat_kw
    test rax, rax
    jz 753f
    mov qword ptr [r15 + E_FLAGS], EF_DISTINCT
    mov edi, O_RP                   # f(DISTINCT) — no arguments
    call p_eat_op
    test rax, rax
    jz 754f
    call _list_new
    mov qword ptr [r15 + E_LIST], rax
    jmp 76f
753: mov edi, K_ALL
    call p_eat_kw
754: call parse_expr_list
    mov qword ptr [r15 + E_LIST], rax
    mov edi, K_ORDER                # ORDER BY inside the call
    call p_eat_kw
    test rax, rax
    jz 755f
    mov edi, K_BY
    call p_need_kw
    call parse_order_list
    mov qword ptr [r15 + E_TBL], rax
755: mov edi, O_RP
    call p_need_op
76: mov edi, K_FILTER
    call p_kw
    test rax, rax
    jz 77f
    mov edi, O_LP
    mov esi, 1
    call p_op_at
    test rax, rax
    jz 77f
    call p_advance
    call p_advance
    mov edi, K_WHERE
    call p_need_kw
    xor edi, edi
    call parse_expr
    mov qword ptr [r15 + E_X], rax
    mov edi, O_RP
    call p_need_op
77: mov edi, K_OVER
    call p_kw
    test rax, rax
    jz 79f
    mov edi, O_LP                   # OVER ( spec ) | OVER name
    mov esi, 1
    call p_op_at
    test rax, rax
    jnz 78f
    xor edi, edi
    mov esi, 1
    call p_is_name_at
    test rax, rax
    jz 79f
    call p_advance
    mov edi, WD_SIZE
    call _sql_alloc
    mov qword ptr [rsp + X24], rax
    xor edi, edi
    call p_name
    mov rcx, qword ptr [rsp + X24]
    mov qword ptr [rcx + WD_BASE], rax
    mov qword ptr [rcx + WD_BLEN], rdx
    mov qword ptr [rcx + WD_FTYPE], -1  # a bare reference
    mov qword ptr [r15 + E_R], rcx
    jmp 79f
78: call p_advance
    call p_advance
    call parse_window_spec
    mov qword ptr [r15 + E_R], rax
79: mov rax, r15
    LEAVE
80: # CAST ( expr AS type )
    call p_advance
    mov edi, O_LP
    call p_need_op
    xor edi, edi
    call parse_expr
    mov r13, rax
    mov edi, K_AS
    call p_need_kw
    call parse_type_name
    mov r14d, AFF_NUMERIC           # CAST(x AS): NUMERIC (a column: BLOB)
    test rdx, rdx
    jz 81f
    mov rdi, rax
    mov rsi, rdx
    call _sql_type_affinity
    mov r14, rax
81: mov edi, O_RP
    call p_need_op
    mov edi, OP_CAST
    mov rsi, r13
    xor edx, edx
    call p_bin
    mov qword ptr [rax + E_AUX], r14
    LEAVE
85: # CASE [base] WHEN a THEN b ... [ELSE c] END
    call p_advance
    mov edi, OP_CASE
    call p_node
    mov r15, rax
    mov edi, K_WHEN
    call p_kw
    test rax, rax
    jnz 851f
    xor edi, edi
    call parse_expr
    mov qword ptr [r15 + E_L], rax
851: mov qword ptr [rsp + X24], 0
852: mov edi, K_WHEN
    call p_eat_kw
    test rax, rax
    jz 853f
    xor edi, edi
    call parse_expr
    mov rsi, rax
    mov rdi, qword ptr [rsp + X24]
    call _list_push
    mov qword ptr [rsp + X24], rax
    mov edi, K_THEN
    call p_need_kw
    xor edi, edi
    call parse_expr
    mov rsi, rax
    mov rdi, qword ptr [rsp + X24]
    call _list_push
    mov qword ptr [rsp + X24], rax
    jmp 852b
853: mov rcx, qword ptr [rsp + X24]
    test rcx, rcx
    jz p_err
    mov qword ptr [r15 + E_LIST], rcx
    mov edi, K_ELSE
    call p_eat_kw
    test rax, rax
    jz 854f
    xor edi, edi
    call parse_expr
    mov qword ptr [r15 + E_X], rax
854: mov edi, K_END
    call p_need_kw
    mov rax, r15
    LEAVE
88: # EXISTS ( select )
    call p_advance
    mov edi, O_LP
    call p_need_op
    call parse_select
    mov r13, rax
    mov edi, O_RP
    call p_need_op
    mov edi, OP_EXISTS
    call p_node
    mov qword ptr [rax + E_AUX], r13
    LEAVE
89: LDQ rax, SQT_PS_TRIGGER          # inside CREATE TRIGGER: RAISE(...)
    test rax, rax
    jz 891f
    call _sqlw_parse_raise
    LEAVE
891: LA rdi, l_raise
    call _sql_throw
90: call p_err

# bool p_is_name_at(allow, k) — p_is_name on the token k ahead
#   rbx the current token
p_is_name_at:
    push rbx
    LDQ rbx, SQT_PS_TOK
    imul rsi, rsi, TK_SIZE
    add rsi, rbx
    STQ rsi, SQT_PS_TOK, r11
    call p_is_name
    STQ rbx, SQT_PS_TOK, r11
    pop rbx
    ret

# node* p_param() — the T_VAR just consumed (_ps_prev): ?N, ?, :a @a $a
#   rbx token, r12 node, r13 / r14 its text, r15 index,
#   [rsp + X24] _ps_pnames
p_param:
    ENTER 16
    LDQ rbx, SQT_PS_PREV
    mov edi, OP_PARAM
    call p_node
    mov r12, rax
    mov r13, qword ptr [rbx + TK_PTR]
    mov r14, qword ptr [rbx + TK_LEN]
    cmp byte ptr [r13], 63          # ?
    jne 3f
    mov r15, qword ptr [rbx + TK_AUX]
    test r15, r15
    jnz 1f
    LDQ r15, SQT_PS_NPARAM          # bare ?: the next number
    inc r15
1:  LDQ rcx, SQT_PS_NPARAM
    cmp r15, rcx
    jbe 2f
    STQ r15, SQT_PS_NPARAM, rsi
2:  mov rdi, r15
    mov rsi, rbx
    call p_param_name
    jmp 9f
3:  LDQ rax, SQT_PS_PNAMES          # a named parameter seen before?
    mov qword ptr [rsp + X24], rax
    mov r15d, 1
4:  mov rcx, qword ptr [rsp + X24]
    test rcx, rcx
    jz 6f
    cmp r15, qword ptr [rcx + L_N]
    ja 6f
    mov rdx, qword ptr [rcx + L_DATA]
    mov rdx, qword ptr [rdx + r15 * 8 - 8]
    test rdx, rdx
    jz 5f
    mov rdi, qword ptr [rdx + TK_PTR]
    mov rsi, qword ptr [rdx + TK_LEN]
    cmp rsi, r14
    jne 5f
    mov rdx, r13
    mov rcx, r14
    call _coll_binary
    test rax, rax
    jz 9f
5:  inc r15
    jmp 4b
6:  LDQ r15, SQT_PS_NPARAM
    inc r15
    STQ r15, SQT_PS_NPARAM, rsi
    mov rdi, r15
    mov rsi, rbx
    call p_param_name
9:  mov qword ptr [r12 + E_AUX], r15
    mov rax, r12
    LEAVE

# void p_param_name(index, tok) — _ps_pnames[index - 1] = tok (grows with 0s)
#   rbx index, r12 token
p_param_name:
    ENTER
    mov rbx, rdi
    mov r12, rsi
1:  LDQ rdi, SQT_PS_PNAMES
    test rdi, rdi
    jz 2f
    cmp qword ptr [rdi + L_N], rbx
    jae 3f
2:  xor esi, esi
    call _list_push
    STQ rax, SQT_PS_PNAMES, rdi
    jmp 1b
3:  mov rcx, qword ptr [rdi + L_DATA]
    cmp qword ptr [rcx + rbx * 8 - 8], 0
    jne 4f
    mov qword ptr [rcx + rbx * 8 - 8], r12
4:  LEAVE

# (ptr, len) parse_type_name() — id+ [( number [, number] )], the text as written
#   rbx first token
    .globl _psx_parse_type_name
_psx_parse_type_name:
parse_type_name:
    ENTER
    xor ebx, ebx                    # first token
1:  mov edi, 3
    call p_is_name
    test rax, rax
    jz 2f
    mov edi, K_GENERATED
    call p_kw
    test rax, rax
    jnz 2f
    call p_advance
    test rbx, rbx
    jnz 1b
    mov rbx, rax
    jmp 1b
2:  test rbx, rbx
    jz 9f
    mov edi, O_LP
    call p_eat_op
    test rax, rax
    jz 8f
3:  call p_cur                      # signed numbers, commas
    cmp qword ptr [rax + TK_TYPE], T_EOF
    je p_err
    mov edi, O_RP
    call p_eat_op
    test rax, rax
    jnz 8f
    call p_advance
    jmp 3b
8:  LDQ rcx, SQT_PS_PREV
    mov rax, qword ptr [rbx + TK_SRC]
    mov rdx, qword ptr [rcx + TK_SRC]
    add rdx, qword ptr [rcx + TK_SLEN]
    sub rdx, rax
    LEAVE
9:  xor eax, eax
    xor edx, edx
    LEAVE

# aff _sql_type_affinity(ptr, len) — SQLite's rules on the declared type
#   rbx ptr, r12 len, r13 the default (NUMERIC)
FN _sql_type_affinity
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13d, AFF_NUMERIC
    test r12, r12                   # no type: BLOB
    jz 8f
    mov rdi, rbx
    mov rsi, r12
    LSTR rdx, "INT"
    call ty_has
    mov ecx, AFF_INTEGER
    test rax, rax
    jnz 9f
    mov rdi, rbx
    mov rsi, r12
    LSTR rdx, "CHAR"
    call ty_has
    test rax, rax
    jnz 7f
    mov rdi, rbx
    mov rsi, r12
    LSTR rdx, "CLOB"
    call ty_has
    test rax, rax
    jnz 7f
    mov rdi, rbx
    mov rsi, r12
    LSTR rdx, "TEXT"
    call ty_has
    test rax, rax
    jnz 7f
    mov rdi, rbx
    mov rsi, r12
    LSTR rdx, "BLOB"
    call ty_has
    test rax, rax
    jnz 8f
    mov rdi, rbx
    mov rsi, r12
    LSTR rdx, "REAL"
    call ty_has
    mov ecx, AFF_REAL
    test rax, rax
    jnz 9f
    mov rdi, rbx
    mov rsi, r12
    LSTR rdx, "FLOA"
    call ty_has
    mov ecx, AFF_REAL
    test rax, rax
    jnz 9f
    mov rdi, rbx
    mov rsi, r12
    LSTR rdx, "DOUB"
    call ty_has
    mov ecx, AFF_REAL
    test rax, rax
    jnz 9f
    mov rcx, r13
    jmp 9f
7:  mov ecx, AFF_TEXT
    jmp 9f
8:  mov ecx, AFF_BLOB
9:  mov rax, rcx
    LEAVE

# bool ty_has(ptr, len, upper_cstr) — case-insensitive substring
#   rbx ptr, r12 len, r13 needle, r14 needle length, r15 position
ty_has:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, rdx
    call _str_len
    mov r14, rax
    xor r15d, r15d
1:  lea rcx, [r15 + r14]
    cmp rcx, r12
    ja 8f
    xor edx, edx
2:  cmp rdx, r14
    jae 9f
    lea rsi, [r15 + rdx]
    movzx eax, byte ptr [rbx + rsi]
    lea ecx, [rax - 97]
    cmp ecx, 25
    ja 3f
    sub eax, 32
3:  movzx ecx, byte ptr [r13 + rdx]
    cmp eax, ecx
    jne 4f
    inc rdx
    jmp 2b
4:  inc r15
    jmp 1b
8:  xor eax, eax
    LEAVE
9:  mov eax, 1
    LEAVE

# --------------------------------------------------------------------------
#  CREATE TABLE / INDEX / VIEW (the statements sqlite_schema stores)
# --------------------------------------------------------------------------

# bool p_create_prefix(kw) — CREATE [TEMP|TEMPORARY] [UNIQUE] <kw> [IF NOT EXISTS]
# returns 1 when UNIQUE was seen
#   rbx kw, r12 UNIQUE seen
p_create_prefix:
    ENTER
    mov rbx, rdi
    xor r12d, r12d
    mov edi, K_CREATE
    call p_need_kw
    mov edi, K_TEMP
    call p_eat_kw
    mov edi, K_TEMPORARY
    call p_eat_kw
    mov edi, K_UNIQUE
    call p_eat_kw
    mov r12, rax
    mov rdi, rbx
    call p_need_kw
    mov edi, K_IF
    call p_kw
    test rax, rax
    jz 1f
    mov edi, K_NOT
    mov esi, 1
    call p_kw_at
    test rax, rax
    jz 1f
    call p_advance
    call p_advance
    mov edi, K_EXISTS
    call p_need_kw
1:  mov rax, r12
    LEAVE

# (ptr, len) p_qualified_name() — [schema.]name
#   rbx / r12 the name
    .globl _psx_qualified_name
_psx_qualified_name:
p_qualified_name:
    ENTER
    mov edi, 3
    call p_name
    mov rbx, rax
    mov r12, rdx
    mov edi, O_DOT
    call p_eat_op
    test rax, rax
    jz 1f
    mov edi, 3
    call p_name
    mov rbx, rax
    mov r12, rdx
1:  mov rax, rbx
    mov rdx, r12
    LEAVE

# TB* _sql_parse_table(toks)
#   rbx TB, r12 LIST of CO*, r13 column, r14 index, r15 the column
#   definition's first token
FN _sql_parse_table
    ENTER
    call p_start
    mov edi, K_TABLE
    call p_create_prefix
    mov edi, TB_SIZE
    call _sql_alloc
    mov rbx, rax
    mov qword ptr [rbx + TB_IPK], -1
    call p_qualified_name
    mov qword ptr [rbx + TB_NAME], rax
    mov qword ptr [rbx + TB_NLEN], rdx
    mov edi, K_AS                   # CREATE TABLE x AS SELECT: no columns known here
    call p_kw
    test rax, rax
    jnz 90f
    mov edi, O_LP
    call p_need_op
    xor r12d, r12d                  # LIST of CO*
1:  # a table constraint?
    mov edi, K_CONSTRAINT
    call p_kw
    test rax, rax
    jnz 30f
    mov edi, K_PRIMARY
    call p_kw
    test rax, rax
    jnz 30f
    mov edi, K_UNIQUE
    call p_kw
    test rax, rax
    jnz 30f
    mov edi, K_CHECK
    call p_kw
    test rax, rax
    jnz 30f
    mov edi, K_FOREIGN
    call p_kw
    test rax, rax
    jnz 30f
    # column definition: name [type] [constraints]
    mov edi, CO_SIZE
    call _sql_alloc
    mov r13, rax
    call p_cur
    mov r15, rax                    # the definition's first token
    mov edi, 3
    call p_name
    mov qword ptr [r13 + CO_NAME], rax
    mov qword ptr [r13 + CO_NLEN], rdx
    call parse_type_name
    mov qword ptr [r13 + CO_TYPE], rax
    mov qword ptr [r13 + CO_TLEN], rdx
    mov rdi, rax
    mov rsi, rdx
    call _sql_type_affinity
    mov qword ptr [r13 + CO_AFF], rax
    mov rdi, r13
    mov rsi, rbx
    call parse_col_constraints
    mov rcx, qword ptr [r15 + TK_SRC]   # CO_SPAN: the definition as written
    LDQ rdx, SQT_PS_PREV
    mov rax, qword ptr [rdx + TK_SRC]
    add rax, qword ptr [rdx + TK_SLEN]
    sub rax, rcx
    mov qword ptr [r13 + CO_SPAN], rcx
    mov qword ptr [r13 + CO_SLEN], rax
    mov rdi, r12
    mov rsi, r13
    call _list_push
    mov r12, rax
    mov edi, O_COMMA
    call p_eat_op
    test rax, rax
    jnz 1b
    jmp 40f
30: mov rdi, rbx                    # table constraints until ')'
    call parse_table_constraint
    mov edi, O_COMMA
    call p_eat_op
    test rax, rax
    jnz 30b
40: mov edi, O_RP
    call p_need_op
    # [WITHOUT ROWID] [, STRICT]
41: mov edi, K_WITHOUT
    call p_eat_kw
    test rax, rax
    jz 45f
    mov qword ptr [rbx + TB_OPTEND], 1
    xor edi, edi
    call p_name                     # ROWID
    or qword ptr [rbx + TB_FLAGS], TBF_WITHOUT_ROWID
    jmp 42f
45: xor edi, edi                    # STRICT
    call p_is_name
    test rax, rax
    jz 43f
    call p_cur
    mov rdi, qword ptr [rax + TK_PTR]
    mov rsi, qword ptr [rax + TK_LEN]
    LSTR rdx, "STRICT"
    call ty_eq
    test rax, rax
    jz 43f
    call p_advance
    mov qword ptr [rbx + TB_OPTEND], 1
    or qword ptr [rbx + TB_FLAGS], TBF_STRICT
42: mov edi, O_COMMA
    call p_eat_op
    test rax, rax
    jz 43f
    mov edi, K_WITHOUT
    call p_kw
    test rax, rax
    jnz 41b
    jmp 45b
43: # columns into an array
    mov rcx, qword ptr [r12 + L_N]
    mov qword ptr [rbx + TB_NCOL], rcx
    imul rdi, rcx, CO_SIZE
    call _sql_alloc
    mov qword ptr [rbx + TB_COLS], rax
    xor r14d, r14d
44: cmp r14, qword ptr [r12 + L_N]
    jae 90f
    mov rcx, qword ptr [r12 + L_DATA]
    mov rsi, qword ptr [rcx + r14 * 8]
    imul rdi, r14, CO_SIZE
    add rdi, qword ptr [rbx + TB_COLS]
    mov edx, CO_SIZE
    call _mem_copy
    inc r14
    jmp 44b
90: mov rax, rbx
    LEAVE

# void parse_col_constraints(col, table)
#   rbx column, r12 table (uq_add reads it), r13 first token of a DEFAULT /
#   generated expression, r14 the DEFAULT node, r15 an ON CONFLICT (arm x26),
#   [rsp + X24] / [rsp + X25] the CONSTRAINT name (CHECK messages)
    .globl _psx_parse_col_constraints
_psx_parse_col_constraints:
parse_col_constraints:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
1:  mov qword ptr [rsp + X24], 0    # CONSTRAINT name (CHECK messages)
    mov qword ptr [rsp + X25], 0
    mov edi, K_CONSTRAINT
    call p_eat_kw
    test rax, rax
    jz 2f
    mov edi, 3
    call p_name
    mov qword ptr [rsp + X24], rax
    mov qword ptr [rsp + X25], rdx
2:  mov edi, K_PRIMARY
    call p_eat_kw
    test rax, rax
    jz 10f
    mov edi, K_KEY
    call p_need_kw
    mov qword ptr [rbx + CO_PK], 1
    mov edi, K_ASC
    call p_eat_kw
    mov edi, K_DESC
    call p_eat_kw
    test rax, rax
    jz 3f
    or qword ptr [rbx + CO_FLAGS], COF_PKDESC
3:  call parse_conflict
    mov qword ptr [r12 + TB_PKOE], rax
    mov r15, rax
    mov edi, K_AUTOINCREMENT
    call p_eat_kw
    test rax, rax
    jz 4f
    or qword ptr [r12 + TB_FLAGS], TBF_AUTOINC
4:  xor edi, edi                    # the pk's autoindex slot (resolved later)
    mov rsi, rbx
    call _list_push
    mov rdi, rax
    LSTR rsi, "pk"
    mov rdx, r15
    call uq_add
    jmp 1b
10: mov edi, K_NOT
    call p_eat_kw
    test rax, rax
    jz 11f
    mov edi, K_NULL
    call p_need_kw
    call parse_conflict
    mov qword ptr [rbx + CO_NNOE], rax
    or qword ptr [rbx + CO_FLAGS], COF_NOTNULL
    jmp 1b
11: mov edi, K_NULL
    call p_eat_kw
    test rax, rax
    jz 12f
    call parse_conflict
    jmp 1b
12: mov edi, K_UNIQUE
    call p_eat_kw
    test rax, rax
    jz 13f
    call parse_conflict
    mov r15, rax
    xor edi, edi                    # a one-column UNIQUE: list holding the CO
    mov rsi, rbx
    call _list_push
    mov rdi, rax
    LSTR rsi, "u"
    mov rdx, r15
    call uq_add
    jmp 1b
13: mov edi, K_CHECK
    call p_eat_kw
    test rax, rax
    jz 14f
    mov rdi, qword ptr [rsp + X24]
    mov rsi, qword ptr [rsp + X25]
    call parse_check
    jmp 1b
14: mov edi, K_DEFAULT
    call p_eat_kw
    test rax, rax
    jz 18f
    call p_cur
    mov r13, rax                    # first token of the default
    mov edi, O_LP
    call p_eat_op
    test rax, rax
    jz 15f
    call p_cur
    mov r13, rax
    xor edi, edi
    call parse_expr
    mov qword ptr [rbx + CO_DFLT], rax
    mov rdi, rax
    mov rsi, r13
    call p_span
    mov rcx, qword ptr [rax + E_SPAN]
    mov rdx, qword ptr [rax + E_SLEN]
    mov qword ptr [rbx + CO_DSPAN], rcx
    mov qword ptr [rbx + CO_DSLEN], rdx
    mov edi, O_RP
    call p_need_op
    jmp 1b
15: mov edi, O_MINUS                # signed literal | literal | name
    call p_eat_op
    test rax, rax
    jnz 151f
    mov edi, O_PLUS
    call p_eat_op
151: call p_cur
    mov rcx, qword ptr [rax + TK_TYPE]
    cmp rcx, T_ID
    je 16f
    cmp rcx, T_QID
    je 16f
    call parse_primary
    jmp 17f
16: mov rcx, qword ptr [rax + TK_AUX]   # DEFAULT name: a string ('abc'), NULL, TRUE...
    cmp rcx, K_NULL
    je 161f
    cmp rcx, K_CURRENT_TIME
    je 161f
    cmp rcx, K_CURRENT_DATE
    je 161f
    cmp rcx, K_CURRENT_TIMESTAMP
    je 161f
    call p_advance
    mov rsi, qword ptr [rax + TK_PTR]
    mov rdx, qword ptr [rax + TK_LEN]
    mov edi, V_STR
    call p_lit
    jmp 17f
161: call parse_primary
17: mov r14, rax
    cmp qword ptr [r13 + TK_TYPE], T_OP # a leading '-': negate
    jne 171f
    cmp qword ptr [r13 + TK_AUX], O_MINUS
    jne 171f
    mov edi, OP_NEG
    mov rsi, r14
    xor edx, edx
    call p_bin
    mov r14, rax
171: mov qword ptr [rbx + CO_DFLT], r14
    mov rdi, r14
    mov rsi, r13
    call p_span
    mov rcx, qword ptr [r14 + E_SPAN]
    mov rdx, qword ptr [r14 + E_SLEN]
    mov qword ptr [rbx + CO_DSPAN], rcx
    mov qword ptr [rbx + CO_DSLEN], rdx
    jmp 1b
18: mov edi, K_COLLATE
    call p_eat_kw
    test rax, rax
    jz 19f
    mov edi, 1
    call p_name
    mov qword ptr [rbx + CO_CNAME], rax
    mov qword ptr [rbx + CO_CNLEN], rdx
    mov rdi, rax
    mov rsi, rdx
    call _sql_coll_find
    mov qword ptr [rbx + CO_COLL], rax
    jmp 1b
19: mov edi, K_REFERENCES
    call p_kw
    test rax, rax
    jz 20f
    mov rdi, r12
    mov rsi, rbx
    call parse_fk_clause
    jmp 1b
20: mov edi, K_GENERATED
    call p_eat_kw
    test rax, rax
    jz 21f
    mov edi, K_ALWAYS
    call p_need_kw
    mov edi, K_AS
    call p_need_kw
    jmp 22f
21: mov edi, K_AS
    call p_eat_kw
    test rax, rax
    jz 9f
22: mov edi, O_LP                   # generated column
    call p_need_op
    call p_cur
    mov r13, rax
    xor edi, edi
    call parse_expr
    mov qword ptr [rbx + CO_DFLT], rax
    mov edi, O_RP
    call p_need_op
    or qword ptr [rbx + CO_FLAGS], (COF_GEN | COF_HIDDEN)
    xor edi, edi
    call p_is_name
    test rax, rax
    jz 1b
    call p_cur
    mov rdi, qword ptr [rax + TK_PTR]
    mov rsi, qword ptr [rax + TK_LEN]
    LSTR rdx, "STORED"
    call ty_eq
    test rax, rax
    jz 23f
    or qword ptr [rbx + CO_FLAGS], COF_STORED
    call p_advance
    jmp 1b
23: call p_cur
    mov rdi, qword ptr [rax + TK_PTR]
    mov rsi, qword ptr [rax + TK_LEN]
    LSTR rdx, "VIRTUAL"
    call ty_eq
    test rax, rax
    jz 1b
    call p_advance
    jmp 1b
9:  LEAVE

# void uq_add(list, origin_cstr, oe) — append [origin, list, oe] to the
# table in r12's TB_UNIQ (callers keep the table in r12 = arm x20)
#   rbx list, r13 origin, r14 oe
uq_add:
    push rbx
    push r13
    push r14
    mov rbx, rdi
    mov r13, rsi
    mov r14, rdx
    mov edi, 24
    call _sql_alloc
    mov qword ptr [rax], r13
    mov qword ptr [rax + 8], rbx
    mov qword ptr [rax + 16], r14
    mov rsi, rax
    mov rdi, qword ptr [r12 + TB_UNIQ]
    call _list_push
    mov qword ptr [r12 + TB_UNIQ], rax
    pop r14
    pop r13
    pop rbx
    ret

# bool ty_eq(ptr, len, upper_cstr) — equal, ignoring ASCII case
#   rbx ptr, r12 len, r13 needle
ty_eq:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, rdx
    call _str_len
    cmp rax, r12
    jne 8f
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13                    # the needle again (as on arm, where _str_len clobbers x2)
    call ty_has
    jmp 9f
8:  xor eax, eax
9:  pop r13
    pop r12
    pop rbx
    ret

# oe parse_conflict() — [ON CONFLICT (ROLLBACK|ABORT|FAIL|IGNORE|REPLACE)]:
# OE_*, 0 when absent
parse_conflict:
    sub rsp, 8
    mov edi, K_ON
    call p_kw
    test rax, rax
    jz 9f
    mov edi, K_CONFLICT
    mov esi, 1
    call p_kw_at
    test rax, rax
    jz 9f
    call p_advance
    call p_advance
    call _psx_conflict_kw
    add rsp, 8
    ret
9:  xor eax, eax
    add rsp, 8
    ret

# oe _psx_conflict_kw() — ROLLBACK | ABORT | FAIL | IGNORE | REPLACE
#   rbx the result (arm keeps it on the stack across p_advance)
    .globl _psx_conflict_kw
_psx_conflict_kw:
    push rbx
    call p_cur
    cmp qword ptr [rax + TK_TYPE], T_ID
    jne p_err
    mov rcx, qword ptr [rax + TK_AUX]
    mov ebx, OE_ROLLBACK
    cmp rcx, K_ROLLBACK
    je 1f
    mov ebx, OE_ABORT
    cmp rcx, K_ABORT
    je 1f
    mov ebx, OE_FAIL
    cmp rcx, K_FAIL
    je 1f
    mov ebx, OE_IGNORE
    cmp rcx, K_IGNORE
    je 1f
    mov ebx, OE_REPLACE
    cmp rcx, K_REPLACE
    jne p_err
1:  call p_advance
    mov rax, rbx
    pop rbx
    ret

# void parse_check(name_ptr, name_len) — ( expr ): a CK on the table in r12
# (arm x20)
#   rbx CK, r13 / r14 the name, r15 the expression's first token,
#   [rsp + X24] the expression, [rsp + X25] the ')' token
parse_check:
    ENTER 16
    mov r13, rdi
    mov r14, rsi
    mov edi, O_LP
    call p_need_op
    call p_cur
    mov r15, rax                    # the first token of the expression
    xor edi, edi
    call parse_expr
    mov qword ptr [rsp + X24], rax
    call p_cur
    mov qword ptr [rsp + X25], rax  # ')'
    mov edi, O_RP
    call p_need_op
    mov edi, CK_SIZE
    call _sql_alloc
    mov rbx, rax
    mov qword ptr [rbx + CK_NAME], r13
    mov qword ptr [rbx + CK_NLEN], r14
    mov rcx, qword ptr [rsp + X24]
    mov qword ptr [rbx + CK_EXPR], rcx
    mov rcx, qword ptr [r15 + TK_SRC]
    mov rdx, qword ptr [rsp + X25]
    mov rdx, qword ptr [rdx + TK_SRC]
1:  cmp rdx, rcx                    # trailing white space out
    jbe 2f
    movzx eax, byte ptr [rdx - 1]
    cmp eax, 32
    je 11f
    sub eax, 9
    cmp eax, 4
    ja 2f
11: dec rdx
    jmp 1b
2:  sub rdx, rcx
    mov qword ptr [rbx + CK_SPAN], rcx
    mov qword ptr [rbx + CK_SLEN], rdx
    mov rdi, qword ptr [r12 + TB_CHECKS]
    mov rsi, rbx
    call _list_push
    mov qword ptr [r12 + TB_CHECKS], rax
    LEAVE

# void parse_table_constraint(table)
#   rbx table (copied to r12 for uq_add / parse_check), r13 the column list,
#   [rsp + X24] / [rsp + X25] the CONSTRAINT name
    .globl _psx_parse_table_constraint
_psx_parse_table_constraint:
parse_table_constraint:
    ENTER 16
    mov rbx, rdi
    mov r12, rbx
    mov qword ptr [rsp + X24], 0
    mov qword ptr [rsp + X25], 0
    mov edi, K_CONSTRAINT
    call p_eat_kw
    test rax, rax
    jz 1f
    mov edi, 3
    call p_name
    mov qword ptr [rsp + X24], rax
    mov qword ptr [rsp + X25], rdx
1:  mov edi, K_PRIMARY
    call p_eat_kw
    test rax, rax
    jz 2f
    mov edi, K_KEY
    call p_need_kw
    call parse_index_cols           # LIST of TK* (names)
    mov qword ptr [rbx + TB_PKLIST], rax
    mov r13, rax
    call parse_conflict
    mov qword ptr [rbx + TB_PKOE], rax
    mov rdx, rax
    mov rdi, r13
    LSTR rsi, "pk"
    call uq_add
    jmp 9f
2:  mov edi, K_UNIQUE
    call p_eat_kw
    test rax, rax
    jz 3f
    call parse_index_cols
    mov r13, rax
    call parse_conflict
    mov rdx, rax
    mov rdi, r13
    LSTR rsi, "u"
    call uq_add
    jmp 9f
3:  mov edi, K_CHECK
    call p_eat_kw
    test rax, rax
    jz 4f
    mov rdi, qword ptr [rsp + X24]
    mov rsi, qword ptr [rsp + X25]
    call parse_check
    jmp 9f
4:  mov edi, K_FOREIGN
    call p_need_kw
    mov edi, K_KEY
    call p_need_kw
    call parse_index_cols
    mov rsi, rax
    mov rdi, rbx
    call parse_fk_clause_from
9:  LEAVE

# LIST* parse_index_cols() — ( name [COLLATE c] [ASC|DESC], ... ): TK* of the
# names; an expression term is kept as its first token (cid -2)
#   rbx list, r12 first token of the term
parse_index_cols:
    ENTER
    mov edi, O_LP
    call p_need_op
    xor ebx, ebx
1:  call p_cur
    mov r12, rax
    xor edi, edi
    call parse_expr                 # a name, or an expression
    mov rsi, r12
    mov rdi, rbx
    call _list_push
    mov rbx, rax
    mov edi, K_ASC
    call p_eat_kw
    mov edi, K_DESC
    call p_eat_kw
    mov edi, O_COMMA
    call p_eat_op
    test rax, rax
    jnz 1b
    mov edi, O_RP
    call p_need_op
    mov rax, rbx
    LEAVE

# void parse_fk_clause(table, col) — REFERENCES on one column
#   rbx table, r12 column, r13 synthetic token
parse_fk_clause:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov edi, TK_SIZE                # a synthetic token naming the column
    call _sql_alloc
    mov r13, rax
    mov rcx, qword ptr [r12 + CO_NAME]
    mov rdx, qword ptr [r12 + CO_NLEN]
    mov qword ptr [r13 + TK_PTR], rcx
    mov qword ptr [r13 + TK_LEN], rdx
    mov qword ptr [r13 + TK_TYPE], T_QID
    xor edi, edi
    mov rsi, r13
    call _list_push
    mov rsi, rax
    mov rdi, rbx
    call parse_fk_clause_from
    LEAVE

# void parse_fk_clause_from(table, from_list) — REFERENCES tbl [(cols)] [actions]
#   rbx table, r12 FK, r13 from_list, then the action field offset,
#   r14 NOT DEFERRABLE seen (arm x22)
parse_fk_clause_from:
    ENTER
    mov rbx, rdi
    mov r13, rsi                    # (arm keeps x1 across _sql_alloc)
    mov edi, FK_SIZE
    call _sql_alloc
    mov r12, rax
    mov qword ptr [r12 + FK_FROM], r13
    LSTR rcx, "NO ACTION"
    mov qword ptr [r12 + FK_ONDEL], rcx
    mov qword ptr [r12 + FK_ONUPD], rcx
    LSTR rcx, "NONE"
    mov qword ptr [r12 + FK_MATCH], rcx
    mov edi, K_REFERENCES
    call p_need_kw
    mov edi, 3
    call p_name
    mov qword ptr [r12 + FK_TABLE], rax
    mov qword ptr [r12 + FK_TLEN], rdx
    mov edi, O_LP
    call p_op
    test rax, rax
    jz 1f
    call parse_index_cols
    mov qword ptr [r12 + FK_TO], rax
1:  mov edi, K_ON                   # ON DELETE|UPDATE action
    call p_kw
    test rax, rax
    jz 5f
    mov edi, K_CONFLICT
    mov esi, 1
    call p_kw_at
    test rax, rax
    jnz 9f
    call p_advance
    mov r13d, FK_ONDEL
    mov edi, K_DELETE
    call p_eat_kw
    test rax, rax
    jnz 2f
    mov r13d, FK_ONUPD
    mov edi, K_UPDATE
    call p_need_kw
2:  call parse_fk_action
    mov qword ptr [r12 + r13], rax
    jmp 1b
5:  mov edi, K_MATCH
    call p_eat_kw
    test rax, rax
    jz 6f
    xor edi, edi
    call p_name
    jmp 1b
6:  xor r14d, r14d                  # (arm x22: NOT DEFERRABLE seen)
    mov edi, K_NOT                  # [NOT] DEFERRABLE [INITIALLY ...]
    call p_kw
    test rax, rax
    jz 7f
    mov edi, K_DEFERRABLE
    mov esi, 1
    call p_kw_at
    test rax, rax
    jz 9f
    call p_advance
    mov r14d, 1
7:  mov edi, K_DEFERRABLE
    call p_eat_kw
    test rax, rax
    jz 9f
    mov edi, K_INITIALLY
    call p_eat_kw
    test rax, rax
    jz 1b
    mov edi, K_DEFERRED
    call p_eat_kw
    test rax, rax
    jz 71f
    test r14, r14                   # NOT DEFERRABLE ... DEFERRED stays immediate
    jnz 1b
    mov qword ptr [r12 + FK_DEFER], 1
    jmp 1b
71: mov edi, K_IMMEDIATE
    call p_need_kw
    jmp 1b
9:  mov rdi, qword ptr [rbx + TB_FKS]
    mov rsi, r12
    call _list_push
    mov qword ptr [rbx + TB_FKS], rax
    LEAVE

# cstr parse_fk_action() — SET NULL | SET DEFAULT | CASCADE | RESTRICT | NO ACTION
#   rbx the result
parse_fk_action:
    ENTER
    mov edi, K_SET
    call p_eat_kw
    test rax, rax
    jz 2f
    mov edi, K_NULL
    call p_eat_kw
    LSTR rbx, "SET NULL"
    test rax, rax
    jnz 9f
    mov edi, K_DEFAULT
    call p_need_kw
    LSTR rbx, "SET DEFAULT"
    jmp 9f
2:  mov edi, K_CASCADE
    call p_eat_kw
    LSTR rbx, "CASCADE"
    test rax, rax
    jnz 9f
    mov edi, K_RESTRICT
    call p_eat_kw
    LSTR rbx, "RESTRICT"
    test rax, rax
    jnz 9f
    mov edi, K_NO
    call p_need_kw
    mov edi, K_ACTION
    call p_need_kw
    LSTR rbx, "NO ACTION"
9:  mov rax, rbx
    LEAVE

# IX* _sql_parse_index(toks) — IX_TAB = TK* of the table name, IX_COLS =
# LIST of the term expressions (resolved later), IX_DESC = LIST of flags,
# IX_CNAMES = LIST of COLLATE name tokens | 0
#   rbx IX, r12 UNIQUE / exprs, r13 desc flags, r14 this term's flag
FN _sql_parse_index
    ENTER
    call p_start
    mov edi, K_INDEX
    call p_create_prefix
    mov r12, rax
    mov edi, IX_SIZE
    call _sql_alloc
    mov rbx, rax
    mov qword ptr [rbx + IX_UNIQUE], r12
    call p_qualified_name
    mov qword ptr [rbx + IX_NAME], rax
    mov qword ptr [rbx + IX_NLEN], rdx
    mov edi, K_ON
    call p_need_kw
    mov edi, 3
    call p_name
    LDQ rcx, SQT_PS_PREV
    mov qword ptr [rbx + IX_TAB], rcx
    mov edi, O_LP
    call p_need_op
    xor r12d, r12d                  # exprs
    xor r13d, r13d                  # desc flags
1:  xor edi, edi
    call parse_expr
    mov rsi, rax
    mov rdi, r12
    call _list_push
    mov r12, rax
    xor r14d, r14d
    mov edi, K_ASC
    call p_eat_kw
    mov edi, K_DESC
    call p_eat_kw
    test rax, rax
    jz 2f
    mov r14d, 1
2:  mov rdi, r13
    mov rsi, r14
    call _list_push
    mov r13, rax
    mov edi, O_COMMA
    call p_eat_op
    test rax, rax
    jnz 1b
    mov edi, O_RP
    call p_need_op
    mov qword ptr [rbx + IX_COLS], r12
    mov qword ptr [rbx + IX_DESC], r13
    mov edi, K_WHERE
    call p_eat_kw
    test rax, rax
    jz 3f
    xor edi, edi
    call parse_expr
    mov qword ptr [rbx + IX_WHERE], rax
3:  mov rax, rbx
    LEAVE

# (SEL*, cols LIST | 0) _sql_parse_view(toks) — CREATE VIEW name [(cols)] AS select
#   r12 column names
FN _sql_parse_view
    ENTER
    call p_start
    mov edi, K_VIEW
    call p_create_prefix
    call p_qualified_name
    xor r12d, r12d
    mov edi, O_LP
    call p_eat_op
    test rax, rax
    jz 2f
1:  mov edi, 3
    call p_name
    LDQ rsi, SQT_PS_PREV
    mov rdi, r12
    call _list_push
    mov r12, rax
    mov edi, O_COMMA
    call p_eat_op
    test rax, rax
    jnz 1b
    mov edi, O_RP
    call p_need_op
2:  mov edi, K_AS
    call p_need_kw
    call parse_select
    mov rdx, r12
    LEAVE
