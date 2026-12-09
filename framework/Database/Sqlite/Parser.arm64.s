// ============================================================================
//  SQL parser (AArch64) — recursive descent over the Lexer's tokens into
//  the AST of sql.inc: SELECT (WITH [RECURSIVE], DISTINCT, joins, WHERE,
//  GROUP BY, HAVING, WINDOW, compound operators, ORDER BY, LIMIT/OFFSET),
//  VALUES, expressions with SQLite's precedence, PRAGMA, and the CREATE
//  TABLE / INDEX / VIEW statements the schema stores.
//  Contract: framework/View/ENGINE.md, "SQL engine"; layouts: sql.inc.
//
//    (kind, node)  _sql_parse(toks)      kind STK_*; node = SEL* (STK_SELECT),
//                                        the PRAGMA name token (STK_PRAGMA)
//    expr*         _sql_parse_expr_toks(toks)       one expression to T_EOF
//    TB*           _sql_parse_table(toks)            CREATE TABLE
//    IX*           _sql_parse_index(toks)            CREATE INDEX (IX_TAB = table name TK*)
//    SEL*          _sql_parse_view(toks)             CREATE VIEW (SL_WITH... CT-like cols in x1)
//
//  Parser state lives in globals (_ps_*); errors throw (_sql_throw):
//  `near "<token>": syntax error`, or "incomplete input" at the end.
//  Parameters: _ps_nparam (largest index), _ps_pnames (LIST: TK* per index).
// ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"
.include "sqlthread.inc"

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

// --------------------------------------------------------------------------
//  token helpers
// --------------------------------------------------------------------------

// tok* p_cur() — leaf
    .globl _psx_cur
_psx_cur:
p_cur:
    LDQ x0, SQT_PS_TOK
    ret

// tok* p_advance() — consume the current token (stays on T_EOF)
    .globl _psx_advance
_psx_advance:
p_advance:
    LDQ x0, SQT_PS_TOK
    ldr x9, [x0, #TK_TYPE]
    cbz x9, 1f
    STQ x0, SQT_PS_PREV, x10
    add x9, x0, #TK_SIZE
    STQ x9, SQT_PS_TOK, x10
1:  ret

// noreturn p_err() — syntax error at the current token
    .globl _psx_err
_psx_err:
p_err:
    LDQ x9, SQT_PS_TOK
    ldr x10, [x9, #TK_TYPE]
    cbnz x10, 1f
    LA x0, l_incomplete
    b _sql_throw
1:  LA x0, l_near
    ldp x1, x2, [x9, #TK_SRC]
    LA x3, l_synerr
    bl _sql_msg
    b _sql_throw

// bool p_kw(kw) — leaf; current token is keyword kw
    .globl _psx_kw
_psx_kw:
p_kw:
    LDQ x9, SQT_PS_TOK
    ldr x10, [x9, #TK_TYPE]
    cmp x10, #T_ID
    b.ne 1f
    ldr x10, [x9, #TK_AUX]
    cmp x10, x0
    b.ne 1f
    mov x0, #1
    ret
1:  mov x0, #0
    ret

// bool p_kw_at(kw, k) — leaf; the token k positions ahead is keyword kw
    .globl _psx_kw_at
_psx_kw_at:
p_kw_at:
    LDQ x9, SQT_PS_TOK
    mov x11, #TK_SIZE
    madd x9, x1, x11, x9
    ldr x10, [x9, #TK_TYPE]
    cmp x10, #T_ID
    b.ne 1f
    ldr x10, [x9, #TK_AUX]
    cmp x10, x0
    b.ne 1f
    mov x0, #1
    ret
1:  mov x0, #0
    ret

// bool p_eat_kw(kw)
    .globl _psx_eat_kw
_psx_eat_kw:
p_eat_kw:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl p_kw
    cbz x0, 1f
    bl p_advance
    mov x0, #1
1:  ldp x29, x30, [sp], #16
    ret

// void p_need_kw(kw)
    .globl _psx_need_kw
_psx_need_kw:
p_need_kw:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl p_eat_kw
    cbz x0, p_err
    ldp x29, x30, [sp], #16
    ret

// bool p_op(op) — leaf
    .globl _psx_op
_psx_op:
p_op:
    LDQ x9, SQT_PS_TOK
    ldr x10, [x9, #TK_TYPE]
    cmp x10, #T_OP
    b.ne 1f
    ldr x10, [x9, #TK_AUX]
    cmp x10, x0
    b.ne 1f
    mov x0, #1
    ret
1:  mov x0, #0
    ret

// bool p_op_at(op, k) — leaf
    .globl _psx_op_at
_psx_op_at:
p_op_at:
    LDQ x9, SQT_PS_TOK
    mov x11, #TK_SIZE
    madd x9, x1, x11, x9
    ldr x10, [x9, #TK_TYPE]
    cmp x10, #T_OP
    b.ne 1f
    ldr x10, [x9, #TK_AUX]
    cmp x10, x0
    b.ne 1f
    mov x0, #1
    ret
1:  mov x0, #0
    ret

// bool p_eat_op(op)
    .globl _psx_eat_op
_psx_eat_op:
p_eat_op:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl p_op
    cbz x0, 1f
    bl p_advance
    mov x0, #1
1:  ldp x29, x30, [sp], #16
    ret

// void p_need_op(op)
    .globl _psx_need_op
_psx_need_op:
p_need_op:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl p_eat_op
    cbz x0, p_err
    ldp x29, x30, [sp], #16
    ret

// bool p_is_name(allow) — the current token can be a name. allow: 1 = a
// 'string' too, 2 = a join keyword too (LEFT, CROSS, ...)
    .globl _psx_is_name
_psx_is_name:
p_is_name:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    LDQ x9, SQT_PS_TOK
    ldr x10, [x9, #TK_TYPE]
    cmp x10, #T_QID
    b.eq 8f
    cmp x10, #T_STR
    b.ne 1f
    tst x19, #1
    b.ne 8f
    b 9f
1:  cmp x10, #T_ID
    b.ne 9f
    ldr x0, [x9, #TK_AUX]
    cbz x0, 8f
    bl _sql_kw_flags
    cbz x0, 8f
    cmp x0, #2
    b.ne 9f
    tst x19, #2
    b.ne 8f
9:  mov x0, #0
    b 10f
8:  mov x0, #1
10: ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// (ptr, len) p_name(allow) — consume a name (see p_is_name) or fail
    .globl _psx_name
_psx_name:
p_name:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl p_is_name
    cbz x0, p_err
    bl p_advance
    ldp x0, x1, [x0, #TK_PTR]
    ldp x29, x30, [sp], #16
    ret

// node* p_node(op) — a zeroed expression node
    .globl _psx_node
_psx_node:
p_node:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    mov x0, #E_SIZE
    bl _sql_alloc
    str x19, [x0, #E_OP]
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// node* p_bin(op, l, r)
    .globl _psx_bin
_psx_bin:
p_bin:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov x19, x1
    mov x20, x2
    bl p_node
    stp x19, x20, [x0, #E_L]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// void p_span(node, first_tok) — E_SPAN = source text from first_tok to the
// last consumed token
    .globl _psx_span
_psx_span:
p_span:
    LDQ x9, SQT_PS_PREV
    ldr x10, [x1, #TK_SRC]
    ldp x11, x12, [x9, #TK_SRC]
    add x11, x11, x12
    sub x11, x11, x10
    cmp x11, #0
    csel x11, xzr, x11, lt
    stp x10, x11, [x0, #E_SPAN]
    ret

// --------------------------------------------------------------------------
//  entry points
// --------------------------------------------------------------------------

// void p_start(toks)
    .globl _psx_start
_psx_start:
p_start:
    STQ x0, SQT_PS_TOK, x9
    STQ x0, SQT_PS_PREV, x9
    ret

// (kind, node) _sql_parse(toks)
FN _sql_parse
    ENTER
    bl p_start
    STQ xzr, SQT_PS_NPARAM, x9
    STQ xzr, SQT_PS_PNAMES, x9
    STQ xzr, SQT_PS_PRAGMA_ARG, x9
    STQ xzr, SQT_PS_PRAGMA_SCHEMA, x9
    STQ xzr, SQT_PS_PRAGMA_EQ, x9
    STQ xzr, SQT_PS_TRIGGER, x9         // stale after a throw inside a trigger body
    bl p_cur
    ldr x9, [x0, #TK_TYPE]
    cbnz x9, 1f
    mov x0, #STK_EMPTY
    mov x1, #0
    LEAVE
1:  mov x0, #K_SELECT
    bl p_kw
    cbnz x0, 10f
    mov x0, #K_VALUES
    bl p_kw
    cbnz x0, 10f
    mov x0, #K_WITH
    bl p_kw
    cbz x0, 11f
    bl with_is_select               // WITH ... SELECT, or WITH ... INSERT / UPDATE / DELETE
    cbnz x0, 10f
    b 15f
11: mov x0, #K_PRAGMA
    bl p_eat_kw
    cbnz x0, 20f
15: // a statement that writes (D4 part B: ParseW)
    bl _sqlw_parse
    mov x19, x0
    bl p_cur
    ldr x9, [x0, #TK_TYPE]
    cbnz x9, 90f
    mov x0, #STK_WRITE
    mov x1, x19
    LEAVE
10: bl parse_select
    mov x19, x0
    bl p_cur
    ldr x9, [x0, #TK_TYPE]
    cbnz x9, 90f
    mov x0, #STK_SELECT
    mov x1, x19
    LEAVE
20: // PRAGMA [schema.]name [= value | (value)]
    mov x0, #3
    bl p_name
    bl p_cur                        // the token just consumed is _ps_prev
    LDQ x19, SQT_PS_PREV
    mov x0, #O_DOT
    bl p_eat_op
    cbz x0, 21f
    STQ x19, SQT_PS_PRAGMA_SCHEMA, x9
    mov x0, #3
    bl p_name
    LDQ x19, SQT_PS_PREV
21: mov x0, #O_EQ
    bl p_eat_op
    cbnz x0, 22f
    mov x0, #O_LP
    bl p_eat_op
    cbz x0, 25f
    bl pragma_value
    mov x0, #O_RP
    bl p_need_op
    b 25f
22: mov x9, #1
    STQ x9, SQT_PS_PRAGMA_EQ, x10
    bl pragma_value
25: bl p_cur
    ldr x9, [x0, #TK_TYPE]
    cbnz x9, 90f
    mov x0, #STK_PRAGMA
    mov x1, x19
    LEAVE
90: bl p_err

// bool with_is_select() — leaf: the statement after a WITH clause is a
// SELECT / VALUES (else INSERT / REPLACE / UPDATE / DELETE)
with_is_select:
    LDQ x9, SQT_PS_TOK
    mov x10, #0                     // paren depth
1:  ldr x11, [x9, #TK_TYPE]
    cbz x11, 8f
    cmp x11, #T_OP
    b.ne 3f
    ldr x12, [x9, #TK_AUX]
    cmp x12, #O_LP
    cinc x10, x10, eq
    cmp x12, #O_RP
    b.ne 5f
    sub x10, x10, #1
    b 5f
3:  cmp x11, #T_ID
    b.ne 5f
    cbnz x10, 5f
    ldr x12, [x9, #TK_AUX]
    cmp x12, #K_SELECT
    b.eq 8f
    cmp x12, #K_VALUES
    b.eq 8f
    cmp x12, #K_INSERT
    b.eq 7f
    cmp x12, #K_REPLACE
    b.eq 7f
    cmp x12, #K_UPDATE
    b.eq 7f
    cmp x12, #K_DELETE
    b.eq 7f
5:  add x9, x9, #TK_SIZE
    b 1b
7:  mov x0, #0
    ret
8:  mov x0, #1
    ret

// pragma_value — [+-] number | name | string → _ps_pragma_arg
pragma_value:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x0, #O_MINUS
    bl p_op
    cbnz x0, 1f
    mov x0, #O_PLUS
    bl p_op
    cbz x0, 2f
1:  bl p_advance                    // keep the sign token: the arg is the sign
    STQ x0, SQT_PS_PRAGMA_ARG, x9
    bl p_advance
    ldp x29, x30, [sp], #16
    ret
2:  bl p_cur
    ldr x9, [x0, #TK_TYPE]
    cmp x9, #T_INT
    b.eq 3f
    cmp x9, #T_FLOAT
    b.eq 3f
    cmp x9, #T_STR
    b.eq 3f
    cmp x9, #T_QID
    b.eq 3f
    cmp x9, #T_ID
    b.ne p_err
3:  STQ x0, SQT_PS_PRAGMA_ARG, x9
    bl p_advance
    ldp x29, x30, [sp], #16
    ret

// expr* _sql_parse_expr_toks(toks) — one expression, then T_EOF
FN _sql_parse_expr_toks
    ENTER
    bl p_start
    mov x0, #0
    bl parse_expr
    mov x19, x0
    bl p_cur
    ldr x9, [x0, #TK_TYPE]
    cbnz x9, p_err
    mov x0, x19
    LEAVE

// --------------------------------------------------------------------------
//  SELECT
// --------------------------------------------------------------------------

// bool p_select_start() — SELECT / VALUES / WITH next
    .globl _psx_select_start
_psx_select_start:
p_select_start:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x0, #K_SELECT
    bl p_kw
    cbnz x0, 1f
    mov x0, #K_VALUES
    bl p_kw
    cbnz x0, 1f
    mov x0, #K_WITH
    bl p_kw
1:  ldp x29, x30, [sp], #16
    ret

// SEL* parse_select() — [WITH ...] core (op core)* [ORDER BY] [LIMIT]
    .globl _psx_parse_select
_psx_parse_select:
parse_select:
    ENTER
    mov x20, #0                     // WITH list
    mov x0, #K_WITH
    bl p_eat_kw
    cbz x0, 1f
    bl parse_with
    mov x20, x0
1:  bl parse_core
    mov x19, x0                     // the latest core (top of the chain)
2:  mov x21, #0                     // compound operator
    mov x0, #K_UNION
    bl p_eat_kw
    cbz x0, 3f
    mov x21, #CO_UNION
    mov x0, #K_ALL
    bl p_eat_kw
    cbz x0, 5f
    mov x21, #CO_UNIONALL
    b 5f
3:  mov x0, #K_INTERSECT
    bl p_eat_kw
    cbz x0, 4f
    mov x21, #CO_INTERSECT
    b 5f
4:  mov x0, #K_EXCEPT
    bl p_eat_kw
    cbz x0, 6f
    mov x21, #CO_EXCEPT
5:  bl parse_core
    str x21, [x0, #SL_OP]
    str x19, [x0, #SL_PRIOR]
    mov x19, x0
    b 2b
6:  str x20, [x19, #SL_WITH]
    mov x0, #K_ORDER
    bl p_eat_kw
    cbz x0, 7f
    mov x0, #K_BY
    bl p_need_kw
    bl parse_order_list
    str x0, [x19, #SL_ORDER]
7:  mov x0, #K_LIMIT
    bl p_eat_kw
    cbz x0, 9f
    mov x0, #0
    bl parse_expr
    str x0, [x19, #SL_LIMIT]
    mov x0, #K_OFFSET
    bl p_eat_kw
    cbnz x0, 8f
    mov x0, #O_COMMA
    bl p_eat_op
    cbz x0, 9f
    mov x0, #0                      // LIMIT a, b = LIMIT b OFFSET a
    bl parse_expr
    ldr x9, [x19, #SL_LIMIT]
    str x9, [x19, #SL_OFFSET]
    str x0, [x19, #SL_LIMIT]
    b 9f
8:  mov x0, #0
    bl parse_expr
    str x0, [x19, #SL_OFFSET]
9:  // ORDER BY / LIMIT, then a compound operator: SQLite's own message
    ldr x9, [x19, #SL_ORDER]
    LA x22, l_ob_before
    cbnz x9, 10f
    ldr x9, [x19, #SL_LIMIT]
    LA x22, l_lim_before
    cbz x9, 19f
10: LA x1, l_op_union
    mov x0, #K_UNION
    bl p_kw
    cbz x0, 11f
    mov x0, #K_ALL
    mov x1, #1
    bl p_kw_at
    LA x1, l_op_union
    cbz x0, 18f
    LA x1, l_op_unionall
    b 18f
11: mov x0, #K_INTERSECT
    bl p_kw
    LA x1, l_op_intersect
    cbnz x0, 18f
    mov x0, #K_EXCEPT
    bl p_kw
    LA x1, l_op_except
    cbz x0, 19f
18: mov x0, x22
    mov x23, x1
    mov x0, x1
    bl _str_len
    mov x2, x0
    mov x1, x23
    mov x0, x22
    LA x3, l_not_before
    bl _sql_msg
    bl _sql_throw
19: mov x0, x19
    LEAVE

// LIST* parse_with() — after WITH: [RECURSIVE] cte (, cte)*
    .globl _psx_parse_with
_psx_parse_with:
parse_with:
    ENTER
    mov x0, #K_RECURSIVE
    bl p_eat_kw
    mov x19, #0
1:  mov x0, #CT_SIZE
    bl _sql_alloc
    mov x20, x0
    mov x0, #0
    bl p_name
    stp x0, x1, [x20, #CT_NAME]
    mov x0, #O_LP
    bl p_eat_op
    cbz x0, 3f
    mov x21, #0
2:  mov x0, #0
    bl p_name
    LDQ x1, SQT_PS_PREV
    mov x0, x21
    bl _list_push
    mov x21, x0
    mov x0, #O_COMMA
    bl p_eat_op
    cbnz x0, 2b
    mov x0, #O_RP
    bl p_need_op
    str x21, [x20, #CT_COLS]
3:  mov x0, #K_AS
    bl p_need_kw
    mov x0, #K_NOT
    bl p_eat_kw
    mov x21, x0                     // NOT MATERIALIZED: no hint
    mov x0, #K_MATERIALIZED
    bl p_eat_kw
    cbz x0, 4f
    cbnz x21, 4f
    mov x9, #1                      // AS MATERIALIZED (subtypes dropped)
    str x9, [x20, #CT_MAT]
4:  mov x0, #O_LP
    bl p_need_op
    bl parse_select
    str x0, [x20, #CT_SEL]
    mov x0, #O_RP
    bl p_need_op
    mov x0, x19
    mov x1, x20
    bl _list_push
    mov x19, x0
    mov x0, #O_COMMA
    bl p_eat_op
    cbnz x0, 1b
    mov x0, x19
    LEAVE

// SEL* parse_core() — SELECT ... | VALUES (...), ...
parse_core:
    ENTER
    mov x0, #SL_SIZE
    bl _sql_alloc
    mov x19, x0
    mov x0, #K_VALUES
    bl p_eat_kw
    cbz x0, 10f
    mov x9, #SLF_VALUES
    str x9, [x19, #SL_FLAGS]
    mov x20, #0                     // rows
    mov x22, #-1                    // terms per row
1:  mov x0, #O_LP
    bl p_need_op
    bl parse_expr_list
    mov x21, x0
    ldr x9, [x21, #L_N]
    cmn x22, #1
    b.eq 2f
    cmp x9, x22
    b.eq 2f
    LA x0, l_values_n
    bl _sql_throw
2:  mov x22, x9
    mov x0, #O_RP
    bl p_need_op
    mov x0, x20
    mov x1, x21
    bl _list_push
    mov x20, x0
    mov x0, #O_COMMA
    bl p_eat_op
    cbnz x0, 1b
    str x20, [x19, #SL_VALUES]
    mov x0, x19
    LEAVE
10: mov x0, #K_SELECT
    bl p_need_kw
    mov x0, #K_DISTINCT
    bl p_eat_kw
    cbz x0, 11f
    mov x9, #SLF_DISTINCT
    str x9, [x19, #SL_FLAGS]
    b 12f
11: mov x0, #K_ALL
    bl p_eat_kw
12: mov x20, #0                     // result columns
13: bl parse_result_column
    mov x1, x0
    mov x0, x20
    bl _list_push
    mov x20, x0
    mov x0, #O_COMMA
    bl p_eat_op
    cbnz x0, 13b
    str x20, [x19, #SL_COLS]
    mov x0, #K_FROM
    bl p_eat_kw
    cbz x0, 14f
    bl parse_from
    str x0, [x19, #SL_FROM]
14: mov x0, #K_WHERE
    bl p_eat_kw
    cbz x0, 15f
    mov x0, #0
    bl parse_expr
    str x0, [x19, #SL_WHERE]
15: mov x0, #K_GROUP
    bl p_eat_kw
    cbz x0, 16f
    mov x0, #K_BY
    bl p_need_kw
    bl parse_expr_list
    str x0, [x19, #SL_GROUP]
16: mov x0, #K_HAVING
    bl p_eat_kw
    cbz x0, 17f
    mov x0, #0
    bl parse_expr
    str x0, [x19, #SL_HAVING]
17: mov x0, #K_WINDOW
    bl p_kw
    cbz x0, 19f
    mov x0, #K_AS                   // WINDOW name AS (...)
    mov x1, #2
    bl p_kw_at
    cbz x0, 19f
    bl p_advance
    mov x20, #0
18: mov x0, #0
    bl p_name
    mov x21, x0
    mov x22, x1
    mov x0, #K_AS
    bl p_need_kw
    mov x0, #O_LP
    bl p_need_op
    bl parse_window_spec
    stp x21, x22, [x0, #WD_NAME]
    mov x1, x0
    mov x0, x20
    bl _list_push
    mov x20, x0
    mov x0, #O_COMMA
    bl p_eat_op
    cbnz x0, 18b
    str x20, [x19, #SL_WINDOWS]
19: mov x0, x19
    LEAVE

// RC* parse_result_column() — * | t.* | expr [[AS] alias]
    .globl _psx_parse_result_column
_psx_parse_result_column:
parse_result_column:
    ENTER
    mov x0, #RC_SIZE
    bl _sql_alloc
    mov x19, x0
    mov x0, #O_STAR
    bl p_eat_op
    cbz x0, 1f
    mov x0, #OP_STAR
    bl p_node
    str x0, [x19, #RC_EXPR]
    b 9f
1:  mov x0, #3                      // name . *
    bl p_is_name
    cbz x0, 2f
    mov x0, #O_DOT
    mov x1, #1
    bl p_op_at
    cbz x0, 2f
    mov x0, #O_STAR
    mov x1, #2
    bl p_op_at
    cbz x0, 2f
    mov x0, #OP_STAR
    bl p_node
    mov x20, x0
    bl p_advance
    ldp x9, x10, [x0, #TK_PTR]
    stp x9, x10, [x20, #E_TBL]
    bl p_advance
    bl p_advance
    str x20, [x19, #RC_EXPR]
    b 9f
2:  bl p_cur
    mov x20, x0                     // first token (span)
    mov x0, #0
    bl parse_expr
    str x0, [x19, #RC_EXPR]
    mov x1, x20
    bl p_span
    mov x0, #K_AS
    bl p_eat_kw
    cbz x0, 3f
    mov x0, #3
    bl p_name
    stp x0, x1, [x19, #RC_ALIAS]
    b 9f
3:  mov x0, #1                      // implicit alias: an id or a string
    bl p_is_name
    cbz x0, 9f
    mov x0, #K_WINDOW
    bl p_kw
    cbnz x0, 9f
    mov x0, #1
    bl p_name
    stp x0, x1, [x19, #RC_ALIAS]
9:  mov x0, x19
    LEAVE

// LIST* parse_expr_list() — expr (, expr)*
    .globl _psx_parse_expr_list
_psx_parse_expr_list:
parse_expr_list:
    ENTER
    mov x19, #0
1:  mov x0, #0
    bl parse_expr
    mov x1, x0
    mov x0, x19
    bl _list_push
    mov x19, x0
    mov x0, #O_COMMA
    bl p_eat_op
    cbnz x0, 1b
    mov x0, x19
    LEAVE

// LIST* parse_order_list() — term (, term)*: expr [ASC|DESC] [NULLS FIRST|LAST]
    .globl _psx_parse_order_list
_psx_parse_order_list:
parse_order_list:
    ENTER
    mov x19, #0
1:  mov x0, #OT_SIZE
    bl _sql_alloc
    mov x20, x0
    mov x9, #-1
    str x9, [x20, #OT_COL]
    mov x0, #0
    bl parse_expr
    str x0, [x20, #OT_EXPR]
    mov x21, #0
    mov x0, #K_ASC
    bl p_eat_kw
    cbnz x0, 2f
    mov x0, #K_DESC
    bl p_eat_kw
    cbz x0, 2f
    orr x21, x21, #OTF_DESC
2:  mov x0, #K_NULLS
    bl p_eat_kw
    cbz x0, 4f
    mov x0, #K_FIRST
    bl p_eat_kw
    cbz x0, 3f
    orr x21, x21, #OTF_NULLSFIRST
    b 4f
3:  mov x0, #K_LAST
    bl p_need_kw
    orr x21, x21, #OTF_NULLSLAST
4:  str x21, [x20, #OT_FLAGS]
    mov x0, x19
    mov x1, x20
    bl _list_push
    mov x19, x0
    mov x0, #O_COMMA
    bl p_eat_op
    cbnz x0, 1b
    mov x0, x19
    LEAVE

// --------------------------------------------------------------------------
//  FROM
// --------------------------------------------------------------------------

// LIST* parse_from() — item (joinop item [ON e | USING (names)])*
    .globl _psx_parse_from
_psx_parse_from:
parse_from:
    ENTER
    mov x19, #0                     // list
    mov x20, #0                     // join type of the next item
1:  bl parse_from_item
    mov x21, x0
    str x20, [x21, #SR_JOIN]
    cbz x19, 3f                     // ON / USING (not on the first item)
    mov x0, #K_ON
    bl p_eat_kw
    cbz x0, 2f
    mov x0, #0
    bl parse_expr
    str x0, [x21, #SR_ON]
    b 3f
2:  mov x0, #K_USING
    bl p_eat_kw
    cbz x0, 3f
    mov x0, #O_LP
    bl p_need_op
    mov x22, #0
21: mov x0, #0
    bl p_name
    LDQ x1, SQT_PS_PREV
    mov x0, x22
    bl _list_push
    mov x22, x0
    mov x0, #O_COMMA
    bl p_eat_op
    cbnz x0, 21b
    mov x0, #O_RP
    bl p_need_op
    str x22, [x21, #SR_USING]
3:  mov x0, x19
    mov x1, x21
    bl _list_push
    mov x19, x0
    // join operator
    mov x0, #O_COMMA
    bl p_eat_op
    cbz x0, 4f
    mov x20, #JT_INNER               // a comma: an inner join (not CROSS)
    b 1b
4:  mov x20, #0
5:  mov x0, #K_NATURAL
    bl p_eat_kw
    cbz x0, 51f
    orr x20, x20, #JT_NATURAL
    b 5b
51: mov x0, #K_LEFT
    bl p_eat_kw
    cbz x0, 52f
    orr x20, x20, #JT_LEFT
    b 5b
52: mov x0, #K_RIGHT
    bl p_eat_kw
    cbz x0, 53f
    orr x20, x20, #JT_RIGHT
    b 5b
53: mov x0, #K_FULL
    bl p_eat_kw
    cbz x0, 54f
    orr x20, x20, #(JT_LEFT | JT_RIGHT)
    b 5b
54: mov x0, #K_OUTER
    bl p_eat_kw
    cbz x0, 55f
    orr x20, x20, #JT_OUTER
    b 5b
55: mov x0, #K_INNER
    bl p_eat_kw
    cbz x0, 56f
    orr x20, x20, #JT_INNER
    b 5b
56: mov x0, #K_CROSS
    bl p_eat_kw
    cbz x0, 57f
    mov x9, #(JT_INNER | JT_CROSS)
    orr x20, x20, x9
    b 5b
57: mov x0, #K_JOIN
    bl p_eat_kw
    cbnz x0, 58f
    cbnz x20, p_err                 // join words without JOIN
    mov x0, x19
    LEAVE
58: tst x20, #JT_OUTER              // OUTER needs LEFT / RIGHT / FULL
    b.eq 59f
    tst x20, #(JT_LEFT | JT_RIGHT)
    b.eq 60f
59: tst x20, #(JT_LEFT | JT_RIGHT)
    b.ne 1b
    orr x20, x20, #JT_INNER
    b 1b
60: LA x0, l_unkjoin                // "OUTER JOIN"
    bl _sql_throw

// SRC* parse_from_item()
parse_from_item:
    ENTER
    mov x0, #SR_SIZE
    bl _sql_alloc
    mov x19, x0
    mov x0, #O_LP
    bl p_eat_op
    cbz x0, 10f
    bl p_select_start
    cbz x0, 5f
    bl parse_select                 // ( select )
    str x0, [x19, #SR_SUB]
    mov x9, #SK_SUBQ
    str x9, [x19, #SR_KIND]
    mov x0, #O_RP
    bl p_need_op
    b 20f
5:  // ( join ) — a subquery SELECT * FROM join
    mov x0, #SL_SIZE
    bl _sql_alloc
    mov x20, x0
    bl parse_from
    str x0, [x20, #SL_FROM]
    mov x0, #OP_STAR
    bl p_node
    mov x21, x0
    mov x0, #RC_SIZE
    bl _sql_alloc
    str x21, [x0, #RC_EXPR]
    mov x1, x0
    mov x0, #0
    bl _list_push
    str x0, [x20, #SL_COLS]
    str x20, [x19, #SR_SUB]
    mov x9, #SK_SUBQ
    str x9, [x19, #SR_KIND]
    mov x0, #O_RP
    bl p_need_op
    b 20f
10: mov x0, #3                      // [schema.]name [(args)]
    bl p_name
    stp x0, x1, [x19, #SR_NAME]
    mov x9, #SK_TABLE
    str x9, [x19, #SR_KIND]
    mov x0, #O_DOT
    bl p_eat_op
    cbz x0, 11f
    mov x0, #3
    bl p_name
    stp x0, x1, [x19, #SR_NAME]
11: mov x0, #O_LP
    bl p_eat_op
    cbz x0, 20f
    mov x9, #SK_TVF
    str x9, [x19, #SR_KIND]
    mov x0, #O_RP
    bl p_eat_op
    cbnz x0, 20f
    bl parse_expr_list
    str x0, [x19, #SR_ARGS]
    mov x0, #O_RP
    bl p_need_op
20: ldp x9, x10, [x19, #SR_NAME]    // the alias defaults to the name
    stp x9, x10, [x19, #SR_ALIAS]
    mov x0, #K_AS
    bl p_eat_kw
    cbz x0, 21f
    mov x0, #3
    bl p_name
    stp x0, x1, [x19, #SR_ALIAS]
    b 22f
21: mov x0, #1                      // implicit alias (not a join keyword)
    bl p_is_name
    cbz x0, 22f
    mov x0, #K_WINDOW
    bl p_kw
    cbnz x0, 22f
    mov x0, #1
    bl p_name
    stp x0, x1, [x19, #SR_ALIAS]
22: mov x0, #K_INDEXED              // INDEXED BY name | NOT INDEXED
    bl p_eat_kw
    cbz x0, 23f
    mov x0, #K_BY
    bl p_need_kw
    mov x0, #0
    bl p_name
    stp x0, x1, [x19, #SR_HINT]
    b 24f
23: mov x0, #K_NOT
    bl p_kw
    cbz x0, 24f
    mov x0, #K_INDEXED
    mov x1, #1
    bl p_kw_at
    cbz x0, 24f
    bl p_advance
    bl p_advance
    mov x9, #-1
    str x9, [x19, #SR_HINTL]
24: mov x0, x19
    LEAVE

// --------------------------------------------------------------------------
//  window specification (after the '(')
// --------------------------------------------------------------------------

// WD* parse_window_spec() — [base] [PARTITION BY ...] [ORDER BY ...] [frame] ')'
parse_window_spec:
    ENTER
    mov x0, #WD_SIZE
    bl _sql_alloc
    mov x19, x0
    mov x0, #0                      // a base window name (not a keyword)
    bl p_is_name
    cbz x0, 1f
    mov x0, #K_PARTITION
    bl p_kw
    cbnz x0, 1f
    mov x0, #K_ORDER
    bl p_kw
    cbnz x0, 1f
    mov x0, #K_RANGE
    bl p_kw
    cbnz x0, 1f
    mov x0, #K_ROWS
    bl p_kw
    cbnz x0, 1f
    mov x0, #K_GROUPS
    bl p_kw
    cbnz x0, 1f
    mov x0, #0
    bl p_name
    stp x0, x1, [x19, #WD_BASE]
1:  mov x0, #K_PARTITION
    bl p_eat_kw
    cbz x0, 2f
    mov x0, #K_BY
    bl p_need_kw
    bl parse_expr_list
    str x0, [x19, #WD_PART]
2:  mov x0, #K_ORDER
    bl p_eat_kw
    cbz x0, 3f
    mov x0, #K_BY
    bl p_need_kw
    bl parse_order_list
    str x0, [x19, #WD_ORDER]
3:  mov x20, #FR_RANGE
    mov x0, #K_RANGE
    bl p_eat_kw
    cbnz x0, 4f
    mov x20, #FR_ROWS
    mov x0, #K_ROWS
    bl p_eat_kw
    cbnz x0, 4f
    mov x20, #FR_GROUPS
    mov x0, #K_GROUPS
    bl p_eat_kw
    cbz x0, 9f
4:  str x20, [x19, #WD_FTYPE]
    mov x0, #K_BETWEEN
    bl p_eat_kw
    cbz x0, 5f
    bl parse_frame_bound
    stp x0, x1, [x19, #WD_STYPE]
    mov x0, #K_AND
    bl p_need_kw
    bl parse_frame_bound
    stp x0, x1, [x19, #WD_ETYPE]
    b 6f
5:  bl parse_frame_bound
    stp x0, x1, [x19, #WD_STYPE]
    mov x9, #FB_CURRENT
    str x9, [x19, #WD_ETYPE]
6:  mov x0, #K_EXCLUDE
    bl p_eat_kw
    cbz x0, 9f
    mov x0, #K_NO
    bl p_eat_kw
    cbz x0, 7f
    mov x0, #K_OTHERS
    bl p_need_kw
    b 9f
7:  mov x20, #FX_CURRENT
    mov x0, #K_CURRENT
    bl p_eat_kw
    cbz x0, 71f
    mov x0, #K_ROW
    bl p_need_kw
    b 8f
71: mov x20, #FX_GROUP
    mov x0, #K_GROUP
    bl p_eat_kw
    cbnz x0, 8f
    mov x20, #FX_TIES
    mov x0, #K_TIES
    bl p_need_kw
8:  str x20, [x19, #WD_EXCL]
9:  mov x0, #O_RP
    bl p_need_op
    mov x0, x19
    LEAVE

// (type, expr) parse_frame_bound()
parse_frame_bound:
    ENTER
    mov x0, #K_UNBOUNDED
    bl p_eat_kw
    cbz x0, 2f
    mov x0, #K_PRECEDING
    bl p_eat_kw
    mov x19, #FB_UNB_PREC
    cbnz x0, 8f
    mov x0, #K_FOLLOWING
    bl p_need_kw
    mov x19, #FB_UNB_FOLL
    b 8f
2:  mov x0, #K_CURRENT
    bl p_kw
    cbz x0, 3f
    mov x0, #K_ROW
    mov x1, #1
    bl p_kw_at
    cbz x0, 3f
    bl p_advance
    bl p_advance
    mov x19, #FB_CURRENT
    b 8f
3:  mov x0, #0
    bl parse_expr
    mov x20, x0
    mov x19, #FB_PREC
    mov x0, #K_PRECEDING
    bl p_eat_kw
    cbnz x0, 9f
    mov x19, #FB_FOLL
    mov x0, #K_FOLLOWING
    bl p_need_kw
    b 9f
8:  mov x20, #0
9:  mov x0, x19
    mov x1, x20
    LEAVE

// --------------------------------------------------------------------------
//  expressions
//  precedence: 1 OR, 2 AND, 3 NOT, 4 = == != <> IS IN LIKE GLOB MATCH
//  REGEXP BETWEEN ISNULL NOTNULL, 5 < <= > >=, 6 ESCAPE, 7 & | << >>,
//  8 + -, 9 * / %, 10 || -> ->>, 11 COLLATE, 12 unary
// --------------------------------------------------------------------------

// node* parse_expr(minprec)
    .globl _psx_parse_expr
_psx_parse_expr:
parse_expr:
    ENTER
    mov x19, x0                     // minimum precedence
    cmp x19, #3
    b.gt 1f
    mov x0, #K_NOT
    bl p_kw
    cbz x0, 1f
    mov x0, #K_EXISTS               // NOT EXISTS: NOT applied to EXISTS
    bl p_advance
    mov x0, #3
    bl parse_expr
    mov x1, x0
    mov x0, #OP_NOT
    mov x2, #0
    bl p_bin
    mov x20, x0
    b 10f
1:  bl parse_unary
    mov x20, x0                     // left
10: // binary / postfix operators
    bl p_cur
    mov x21, x0
    ldr x9, [x21, #TK_TYPE]
    cmp x9, #T_OP
    b.eq 20f
    cmp x9, #T_ID
    b.ne 99f
    ldr x22, [x21, #TK_AUX]         // keyword
    cmp x22, #K_OR
    b.ne 11f
    cmp x19, #1
    b.gt 99f
    bl p_advance
    mov x0, #2
    bl parse_expr
    mov x2, x0
    mov x1, x20
    mov x0, #OP_OR
    bl p_bin
    mov x20, x0
    b 10b
11: cmp x22, #K_AND
    b.ne 12f
    cmp x19, #2
    b.gt 99f
    bl p_advance
    mov x0, #3
    bl parse_expr
    mov x2, x0
    mov x1, x20
    mov x0, #OP_AND
    bl p_bin
    mov x20, x0
    b 10b
12: cmp x22, #K_COLLATE
    b.eq 40f
    cmp x19, #4                     // level 4 keywords
    b.gt 99f
    mov x23, #0                     // NOT flag
    cmp x22, #K_NOT
    b.ne 13f
    mov x0, #K_NULL                 // x NOT NULL
    mov x1, #1
    bl p_kw_at
    cbz x0, 121f
    bl p_advance
    bl p_advance
    mov x0, #OP_ISNULL
    mov x1, x20
    mov x2, #0
    bl p_bin
    mov x9, #EF_NOT
    str x9, [x0, #E_FLAGS]
    mov x20, x0
    b 10b
121: LDQ x9, SQT_PS_TOK                // NOT LIKE / GLOB / ... / IN / BETWEEN
    ldr x10, [x9, #(TK_SIZE + TK_TYPE)]
    cmp x10, #T_ID
    b.ne 99f
    ldr x22, [x9, #(TK_SIZE + TK_AUX)]
    cmp x22, #K_LIKE
    b.eq 122f
    cmp x22, #K_GLOB
    b.eq 122f
    cmp x22, #K_REGEXP
    b.eq 122f
    cmp x22, #K_MATCH
    b.eq 122f
    cmp x22, #K_IN
    b.eq 122f
    cmp x22, #K_BETWEEN
    b.ne 99f
122: bl p_advance
    mov x23, #EF_NOT
13: cmp x22, #K_ISNULL
    b.eq 30f
    cmp x22, #K_NOTNULL
    b.eq 31f
    cmp x22, #K_IS
    b.eq 32f
    cmp x22, #K_LIKE
    b.eq 33f
    cmp x22, #K_GLOB
    b.eq 33f
    cmp x22, #K_REGEXP
    b.eq 35f
    cmp x22, #K_MATCH
    b.eq 35f
    cmp x22, #K_BETWEEN
    b.eq 36f
    cmp x22, #K_IN
    b.eq 37f
    cbnz x23, p_err
    b 99f

20: // operator tokens
    ldr x22, [x21, #TK_AUX]
    mov x24, #0                     // node op
    mov x25, #0                     // precedence
    cmp x22, #O_EQ
    b.ne 201f
    mov x24, #OP_EQ
    mov x25, #4
201: cmp x22, #O_NE
    b.ne 202f
    mov x24, #OP_NE
    mov x25, #4
202: cmp x22, #O_LT
    b.ne 203f
    mov x24, #OP_LT
    mov x25, #5
203: cmp x22, #O_LE
    b.ne 204f
    mov x24, #OP_LE
    mov x25, #5
204: cmp x22, #O_GT
    b.ne 205f
    mov x24, #OP_GT
    mov x25, #5
205: cmp x22, #O_GE
    b.ne 206f
    mov x24, #OP_GE
    mov x25, #5
206: cmp x22, #O_BITAND
    b.ne 207f
    mov x24, #OP_BITAND
    mov x25, #7
207: cmp x22, #O_BITOR
    b.ne 208f
    mov x24, #OP_BITOR
    mov x25, #7
208: cmp x22, #O_LSHIFT
    b.ne 209f
    mov x24, #OP_SHL
    mov x25, #7
209: cmp x22, #O_RSHIFT
    b.ne 210f
    mov x24, #OP_SHR
    mov x25, #7
210: cmp x22, #O_PLUS
    b.ne 211f
    mov x24, #OP_ADD
    mov x25, #8
211: cmp x22, #O_MINUS
    b.ne 212f
    mov x24, #OP_SUB
    mov x25, #8
212: cmp x22, #O_STAR
    b.ne 213f
    mov x24, #OP_MUL
    mov x25, #9
213: cmp x22, #O_SLASH
    b.ne 214f
    mov x24, #OP_DIV
    mov x25, #9
214: cmp x22, #O_REM
    b.ne 215f
    mov x24, #OP_MOD
    mov x25, #9
215: cmp x22, #O_CONCAT
    b.ne 216f
    mov x24, #OP_CONCAT
    mov x25, #10
216: cmp x22, #O_PTR
    b.eq 217f
    cmp x22, #O_PTR2
    b.ne 218f
217: mov x24, #OP_FUNC
    mov x25, #10
218: cbz x25, 99f
    cmp x25, x19
    b.lt 99f
    bl p_advance
    add x0, x25, #1                 // left associative
    bl parse_expr
    mov x2, x0
    mov x1, x20
    mov x0, x24
    bl p_bin
    mov x20, x0
    cmp x24, #OP_FUNC               // a -> b: the function "->"(a, b)
    b.ne 10b
    ldp x24, x25, [x20, #E_L]
    stp xzr, xzr, [x20, #E_L]
    mov x0, #0
    mov x1, x24
    bl _list_push
    mov x1, x25
    bl _list_push
    str x0, [x20, #E_LIST]
    LA x9, l_arrow
    mov x10, #2
    cmp x22, #O_PTR
    b.eq 219f
    LA x9, l_arrow2
    mov x10, #3
219: stp x9, x10, [x20, #E_NAME]
    b 10b

30: bl p_advance                    // ISNULL
    mov x0, #OP_ISNULL
    mov x1, x20
    mov x2, #0
    bl p_bin
    mov x20, x0
    b 10b
31: bl p_advance                    // NOTNULL
    mov x0, #OP_ISNULL
    mov x1, x20
    mov x2, #0
    bl p_bin
    mov x9, #EF_NOT
    str x9, [x0, #E_FLAGS]
    mov x20, x0
    b 10b
32: bl p_advance                    // IS [NOT] [DISTINCT FROM]
    mov x0, #K_NOT
    bl p_eat_kw
    cbz x0, 321f
    eor x23, x23, #EF_NOT
321: mov x0, #K_DISTINCT
    bl p_eat_kw
    cbz x0, 322f
    eor x23, x23, #EF_NOT
    mov x0, #K_FROM
    bl p_need_kw
322: mov x0, #5
    bl parse_expr
    mov x2, x0
    mov x1, x20
    mov x0, #OP_IS
    bl p_bin
    str x23, [x0, #E_FLAGS]
    mov x20, x0
    b 10b
33: bl p_advance                    // [NOT] LIKE / GLOB pattern [ESCAPE e]
    mov x0, #5
    bl parse_expr
    mov x2, x0
    mov x1, x20
    mov x0, #OP_LIKE
    bl p_bin
    mov x20, x0
    cmp x22, #K_GLOB
    b.ne 331f
    orr x23, x23, #EF_GLOB
331: str x23, [x20, #E_FLAGS]
    mov x0, #K_ESCAPE
    bl p_eat_kw
    cbz x0, 10b
    mov x0, #6
    bl parse_expr
    str x0, [x20, #E_X]
    b 10b
35: bl p_advance                    // [NOT] REGEXP / MATCH: function(y, x)
    mov x0, #5
    bl parse_expr
    mov x1, x0
    mov x0, #0
    bl _list_push
    mov x1, x20
    bl _list_push
    mov x24, x0
    mov x0, #OP_FUNC
    bl p_node
    str x24, [x0, #E_LIST]
    LA x9, l_regexp
    mov x10, #6
    cmp x22, #K_REGEXP
    b.eq 351f
    LA x9, l_match
    mov x10, #5
351: stp x9, x10, [x0, #E_NAME]
    mov x20, x0
    cbz x23, 10b
    mov x1, x0
    mov x0, #OP_NOT
    mov x2, #0
    bl p_bin
    mov x20, x0
    b 10b
36: bl p_advance                    // [NOT] BETWEEN lo AND hi
    mov x0, #5
    bl parse_expr
    mov x24, x0
    mov x0, #K_AND
    bl p_need_kw
    mov x0, #5
    bl parse_expr
    mov x25, x0
    mov x0, #OP_BETWEEN
    mov x1, x20
    mov x2, x24
    bl p_bin
    str x25, [x0, #E_X]
    str x23, [x0, #E_FLAGS]
    mov x20, x0
    b 10b
37: bl p_advance                    // [NOT] IN
    mov x0, #O_LP
    bl p_eat_op
    cbz x0, 375f
    bl p_select_start
    cbz x0, 372f
    bl parse_select                 // IN (SELECT ...)
    mov x24, x0
    mov x0, #O_RP
    bl p_need_op
    mov x0, #OP_INSEL
    mov x1, x20
    mov x2, #0
    bl p_bin
    str x24, [x0, #E_AUX]
    b 379f
372: mov x24, #0                    // IN (list) / IN ()
    mov x0, #O_RP
    bl p_eat_op
    cbnz x0, 373f
    bl parse_expr_list
    mov x24, x0
    mov x0, #O_RP
    bl p_need_op
373: cbnz x24, 374f
    bl _list_new
    mov x24, x0
374: ldr x9, [x24, #L_N]            // x IN (constant): x = constant, as
    cmp x9, #1                      // SQLite's parser rewrites it
    b.ne 378f
    ldr x9, [x20, #E_OP]
    cmp x9, #OP_VECTOR
    b.eq 378f
    ldr x10, [x24, #L_DATA]
    ldr x2, [x10]
    ldr x9, [x2, #E_OP]
    cmp x9, #OP_LIT
    b.eq 376f
    cmp x9, #OP_PARAM
    b.ne 378f
376: mov x0, #OP_EQ
    mov x1, x20
    bl p_bin
    cbz x23, 377f
    mov x1, x0
    mov x0, #OP_NOT
    mov x2, #0
    bl p_bin
377: mov x20, x0
    b 10b
378: mov x0, #OP_INLIST
    mov x1, x20
    mov x2, #0
    bl p_bin
    str x24, [x0, #E_LIST]
    b 379f
375: bl parse_from_item              // IN table / IN tvf(args)
    mov x25, x0
    mov x0, #SL_SIZE
    bl _sql_alloc
    mov x24, x0
    mov x0, #0
    mov x1, x25
    bl _list_push
    str x0, [x24, #SL_FROM]
    mov x0, #OP_STAR
    bl p_node
    mov x25, x0
    mov x0, #RC_SIZE
    bl _sql_alloc
    str x25, [x0, #RC_EXPR]
    mov x1, x0
    mov x0, #0
    bl _list_push
    str x0, [x24, #SL_COLS]
    mov x0, #OP_INSEL
    mov x1, x20
    mov x2, #0
    bl p_bin
    str x24, [x0, #E_AUX]
379: str x23, [x0, #E_FLAGS]
    mov x20, x0
    b 10b
40: cmp x19, #11                    // COLLATE name (postfix)
    b.gt 99f
    bl p_advance
    mov x0, #1
    bl p_name
    mov x24, x0
    mov x25, x1
    mov x0, #OP_COLLATE
    mov x1, x20
    mov x2, #0
    bl p_bin
    stp x24, x25, [x0, #E_NAME]
    mov x20, x0
    b 10b
99: mov x0, x20
    LEAVE

// node* parse_unary() — - + ~ NOT prefix, then a primary
parse_unary:
    ENTER
    mov x0, #K_NOT
    bl p_eat_kw
    cbz x0, 0f
    mov x0, #3
    bl parse_expr
    mov x1, x0
    mov x0, #OP_NOT
    mov x2, #0
    bl p_bin
    LEAVE
0:  mov x0, #O_MINUS
    bl p_eat_op
    cbz x0, 2f
    bl parse_unary
    mov x19, x0
    ldr x9, [x19, #E_OP]            // -<literal>: fold
    cmp x9, #OP_LIT
    b.ne 1f
    ldr x10, [x19, #E_V]
    cmp x10, #V_INT
    b.eq 11f
    cmp x10, #V_FLOAT
    b.ne 1f
    ldr x11, [x19, #E_FLAGS]        // 9223372036854775808 → INT64_MIN
    tst x11, #EF_ROWID
    b.eq 12f
    mov x9, #V_INT
    mov x10, #0x8000000000000000
    stp x9, x10, [x19, #E_V]
    b 13f
12: ldr x10, [x19, #(E_V + 8)]
    eor x10, x10, #0x8000000000000000
    str x10, [x19, #(E_V + 8)]
    b 13f
11: ldr x10, [x19, #(E_V + 8)]
    mov x11, #0x8000000000000000    // -INT64_MIN cannot be folded
    cmp x10, x11
    b.eq 1f
    neg x10, x10
    str x10, [x19, #(E_V + 8)]
13: str xzr, [x19, #E_FLAGS]
    mov x0, x19
    LEAVE
1:  mov x0, #OP_NEG
    mov x1, x19
    mov x2, #0
    bl p_bin
    LEAVE
2:  mov x0, #O_PLUS
    bl p_eat_op
    cbz x0, 3f
    bl parse_unary
    LEAVE
3:  mov x0, #O_BITNOT
    bl p_eat_op
    cbz x0, 4f
    bl parse_unary
    mov x1, x0
    mov x0, #OP_BITNOT
    mov x2, #0
    bl p_bin
    LEAVE
4:  bl parse_primary
    LEAVE

// node* lit(type, a, b)
    .globl _psx_lit
_psx_lit:
p_lit:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    str x21, [sp, #32]
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x0, #OP_LIT
    bl p_node
    stp x19, x20, [x0, #E_V]
    str x21, [x0, #(E_V + 16)]
    ldp x19, x20, [sp, #16]
    ldr x21, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// node* parse_primary()
parse_primary:
    ENTER
    bl p_cur
    mov x19, x0
    ldr x20, [x19, #TK_TYPE]
    cmp x20, #T_INT
    b.ne 1f
    bl p_advance
    mov x0, #V_INT
    ldr x1, [x19, #TK_AUX]
    mov x2, #0
    bl p_lit
    LEAVE
1:  cmp x20, #T_FLOAT
    b.ne 2f
    bl p_advance
    mov x0, #V_FLOAT
    ldr x1, [x19, #TK_AUX]
    mov x2, #0
    bl p_lit
    mov x20, x0
    ldp x0, x1, [x19, #TK_PTR]      // 9223372036854775808: may be negated
    LA x2, l_big63
    bl _slice_eq_cstr
    cbz x0, 11f
    mov x9, #EF_ROWID
    str x9, [x20, #E_FLAGS]
11: mov x0, x20
    LEAVE
2:  cmp x20, #T_STR
    b.ne 3f
    bl p_advance
    mov x0, #V_STR
    ldp x1, x2, [x19, #TK_PTR]
    bl p_lit
    LEAVE
3:  cmp x20, #T_BLOB
    b.ne 4f
    bl p_advance
    mov x0, #V_BLOB
    ldp x1, x2, [x19, #TK_PTR]
    bl p_lit
    LEAVE
4:  cmp x20, #T_VAR
    b.ne 5f
    bl p_advance
    bl p_param
    LEAVE
5:  cmp x20, #T_OP
    b.ne 6f
    ldr x9, [x19, #TK_AUX]
    cmp x9, #O_LP
    b.ne 90f
    bl p_advance
    bl p_select_start
    cbz x0, 51f
    bl parse_select                 // (SELECT ...)
    mov x21, x0
    mov x0, #O_RP
    bl p_need_op
    mov x0, #OP_SUBQ
    bl p_node
    str x21, [x0, #E_AUX]
    LEAVE
51: mov x0, #0
    bl parse_expr
    mov x21, x0
    mov x0, #O_COMMA
    bl p_op
    cbz x0, 53f
    mov x0, #0                      // (a, b, ...) row value
    mov x1, x21
    bl _list_push
    mov x22, x0
52: mov x0, #O_COMMA
    bl p_eat_op
    cbz x0, 521f
    mov x0, #0
    bl parse_expr
    mov x1, x0
    mov x0, x22
    bl _list_push
    b 52b
521: mov x0, #O_RP
    bl p_need_op
    mov x0, #OP_VECTOR
    bl p_node
    str x22, [x0, #E_LIST]
    LEAVE
53: mov x0, #O_RP
    bl p_need_op
    mov x0, x21
    LEAVE
6:  cmp x20, #T_ID
    b.eq 61f
    cmp x20, #T_QID
    b.eq 70f
    b 90f
61: ldr x21, [x19, #TK_AUX]         // keywords with a meaning here
    cmp x21, #K_NULL
    b.ne 62f
    bl p_advance
    mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
    bl p_lit
    LEAVE
62: cmp x21, #K_CAST
    b.eq 80f
    cmp x21, #K_CASE
    b.eq 85f
    cmp x21, #K_EXISTS
    b.eq 88f
    cmp x21, #K_CURRENT_TIME
    b.eq 63f
    cmp x21, #K_CURRENT_DATE
    b.eq 64f
    cmp x21, #K_CURRENT_TIMESTAMP
    b.eq 65f
    cmp x21, #K_RAISE
    b.eq 89f
    cbz x21, 70f
    mov x0, x21
    bl _sql_kw_flags
    cmp x0, #1
    b.eq 90f                        // reserved
    b 70f
63: LA x22, l_ct
    mov x23, #12
    b 66f
64: LA x22, l_cd
    mov x23, #12
    b 66f
65: LA x22, l_cts
    mov x23, #17
66: bl p_advance
    mov x0, #OP_FUNC
    bl p_node
    stp x22, x23, [x0, #E_NAME]
    mov x22, x0
    bl _list_new
    str x0, [x22, #E_LIST]
    mov x0, x22
    LEAVE
70: // a name: column, t.column, s.t.column, or a function call
    bl p_advance
    ldp x21, x22, [x19, #TK_PTR]
    mov x0, #O_LP
    bl p_eat_op
    cbnz x0, 75f
    mov x0, #OP_ID
    bl p_node
    mov x23, x0
    stp x21, x22, [x23, #E_NAME]
    ldr x9, [x19, #TK_TYPE]         // "x": may fall back to a string
    cmp x9, #T_QID
    b.ne 71f
    ldr x9, [x19, #TK_SRC]
    ldrb w9, [x9]
    cmp w9, #34
    b.ne 71f
    mov x9, #EF_DQS
    str x9, [x23, #E_FLAGS]
71: mov x0, #O_DOT
    bl p_eat_op
    cbz x0, 74f
    ldp x9, x10, [x23, #E_NAME]     // the name so far was a qualifier
    stp x9, x10, [x23, #E_TBL]
    str xzr, [x23, #E_FLAGS]
    mov x0, #2
    bl p_name
    stp x0, x1, [x23, #E_NAME]
    mov x0, #O_DOT
    bl p_eat_op
    cbz x0, 74f
    ldp x9, x10, [x23, #E_NAME]     // schema.table.column
    stp x9, x10, [x23, #E_TBL]
    mov x0, #2
    bl p_name
    stp x0, x1, [x23, #E_NAME]
74: mov x0, x23
    LEAVE
75: // function call: name ( [DISTINCT|ALL] args | * ) [FILTER (WHERE e)] [OVER ...]
    mov x0, #OP_FUNC
    bl p_node
    mov x23, x0
    stp x21, x22, [x23, #E_NAME]
    mov x0, #O_STAR
    bl p_eat_op
    cbz x0, 751f
    mov x9, #EF_STAR
    str x9, [x23, #E_FLAGS]
    bl _list_new
    str x0, [x23, #E_LIST]
    mov x0, #O_RP
    bl p_need_op
    b 76f
751: mov x0, #O_RP
    bl p_eat_op
    cbz x0, 752f
    bl _list_new
    str x0, [x23, #E_LIST]
    b 76f
752: mov x0, #K_DISTINCT
    bl p_eat_kw
    cbz x0, 753f
    mov x9, #EF_DISTINCT
    str x9, [x23, #E_FLAGS]
    mov x0, #O_RP                   // f(DISTINCT) — no arguments
    bl p_eat_op
    cbz x0, 754f
    bl _list_new
    str x0, [x23, #E_LIST]
    b 76f
753: mov x0, #K_ALL
    bl p_eat_kw
754: bl parse_expr_list
    str x0, [x23, #E_LIST]
    mov x0, #K_ORDER                // ORDER BY inside the call
    bl p_eat_kw
    cbz x0, 755f
    mov x0, #K_BY
    bl p_need_kw
    bl parse_order_list
    str x0, [x23, #E_TBL]
755: mov x0, #O_RP
    bl p_need_op
76: mov x0, #K_FILTER
    bl p_kw
    cbz x0, 77f
    mov x0, #O_LP
    mov x1, #1
    bl p_op_at
    cbz x0, 77f
    bl p_advance
    bl p_advance
    mov x0, #K_WHERE
    bl p_need_kw
    mov x0, #0
    bl parse_expr
    str x0, [x23, #E_X]
    mov x0, #O_RP
    bl p_need_op
77: mov x0, #K_OVER
    bl p_kw
    cbz x0, 79f
    mov x0, #O_LP                   // OVER ( spec ) | OVER name
    mov x1, #1
    bl p_op_at
    cbnz x0, 78f
    mov x0, #0
    mov x1, #1
    bl p_is_name_at
    cbz x0, 79f
    bl p_advance
    mov x0, #WD_SIZE
    bl _sql_alloc
    mov x24, x0
    mov x0, #0
    bl p_name
    stp x0, x1, [x24, #WD_BASE]
    mov x9, #-1                     // a bare reference
    str x9, [x24, #WD_FTYPE]
    str x24, [x23, #E_R]
    b 79f
78: bl p_advance
    bl p_advance
    bl parse_window_spec
    str x0, [x23, #E_R]
79: mov x0, x23
    LEAVE
80: // CAST ( expr AS type )
    bl p_advance
    mov x0, #O_LP
    bl p_need_op
    mov x0, #0
    bl parse_expr
    mov x21, x0
    mov x0, #K_AS
    bl p_need_kw
    bl parse_type_name
    mov x22, #AFF_NUMERIC           // CAST(x AS): NUMERIC (a column: BLOB)
    cbz x1, 81f
    bl _sql_type_affinity
    mov x22, x0
81: mov x0, #O_RP
    bl p_need_op
    mov x0, #OP_CAST
    mov x1, x21
    mov x2, #0
    bl p_bin
    str x22, [x0, #E_AUX]
    LEAVE
85: // CASE [base] WHEN a THEN b ... [ELSE c] END
    bl p_advance
    mov x0, #OP_CASE
    bl p_node
    mov x23, x0
    mov x0, #K_WHEN
    bl p_kw
    cbnz x0, 851f
    mov x0, #0
    bl parse_expr
    str x0, [x23, #E_L]
851: mov x24, #0
852: mov x0, #K_WHEN
    bl p_eat_kw
    cbz x0, 853f
    mov x0, #0
    bl parse_expr
    mov x1, x0
    mov x0, x24
    bl _list_push
    mov x24, x0
    mov x0, #K_THEN
    bl p_need_kw
    mov x0, #0
    bl parse_expr
    mov x1, x0
    mov x0, x24
    bl _list_push
    mov x24, x0
    b 852b
853: cbz x24, p_err
    str x24, [x23, #E_LIST]
    mov x0, #K_ELSE
    bl p_eat_kw
    cbz x0, 854f
    mov x0, #0
    bl parse_expr
    str x0, [x23, #E_X]
854: mov x0, #K_END
    bl p_need_kw
    mov x0, x23
    LEAVE
88: // EXISTS ( select )
    bl p_advance
    mov x0, #O_LP
    bl p_need_op
    bl parse_select
    mov x21, x0
    mov x0, #O_RP
    bl p_need_op
    mov x0, #OP_EXISTS
    bl p_node
    str x21, [x0, #E_AUX]
    LEAVE
89: LDQ x9, SQT_PS_TRIGGER             // inside CREATE TRIGGER: RAISE(...)
    cbz x9, 891f
    bl _sqlw_parse_raise
    LEAVE
891: LA x0, l_raise
    bl _sql_throw
90: bl p_err

// bool p_is_name_at(allow, k) — p_is_name on the token k ahead
p_is_name_at:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    LDQ x19, SQT_PS_TOK
    mov x9, #TK_SIZE
    madd x9, x1, x9, x19
    STQ x9, SQT_PS_TOK, x10
    bl p_is_name
    STQ x19, SQT_PS_TOK, x10
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// node* p_param() — the T_VAR just consumed (_ps_prev): ?N, ?, :a @a $a
p_param:
    ENTER
    LDQ x19, SQT_PS_PREV
    mov x0, #OP_PARAM
    bl p_node
    mov x20, x0
    ldp x21, x22, [x19, #TK_PTR]
    ldrb w9, [x21]
    cmp w9, #63                     // ?
    b.ne 3f
    ldr x23, [x19, #TK_AUX]
    cbnz x23, 1f
    LDQ x23, SQT_PS_NPARAM             // bare ?: the next number
    add x23, x23, #1
1:  LDQ x9, SQT_PS_NPARAM
    cmp x23, x9
    b.ls 2f
    STQ x23, SQT_PS_NPARAM, x9
2:  mov x0, x23
    mov x1, x19
    bl p_param_name
    b 9f
3:  LDQ x24, SQT_PS_PNAMES             // a named parameter seen before?
    mov x23, #1
4:  cbz x24, 6f
    ldr x9, [x24, #L_N]
    cmp x23, x9
    b.hi 6f
    ldr x10, [x24, #L_DATA]
    sub x11, x23, #1
    ldr x10, [x10, x11, lsl #3]
    cbz x10, 5f
    ldp x0, x1, [x10, #TK_PTR]
    cmp x1, x22
    b.ne 5f
    mov x2, x21
    mov x3, x22
    bl _coll_binary
    cbz x0, 9f
5:  add x23, x23, #1
    b 4b
6:  LDQ x23, SQT_PS_NPARAM
    add x23, x23, #1
    STQ x23, SQT_PS_NPARAM, x9
    mov x0, x23
    mov x1, x19
    bl p_param_name
9:  str x23, [x20, #E_AUX]
    mov x0, x20
    LEAVE

// void p_param_name(index, tok) — _ps_pnames[index - 1] = tok (grows with 0s)
p_param_name:
    ENTER
    mov x19, x0
    mov x20, x1
1:  LDQ x0, SQT_PS_PNAMES
    cbz x0, 2f
    ldr x9, [x0, #L_N]
    cmp x9, x19
    b.hs 3f
2:  mov x1, #0
    bl _list_push
    STQ x0, SQT_PS_PNAMES, x9
    b 1b
3:  ldr x10, [x0, #L_DATA]
    sub x11, x19, #1
    ldr x12, [x10, x11, lsl #3]
    cbnz x12, 4f
    str x20, [x10, x11, lsl #3]
4:  LEAVE

// (ptr, len) parse_type_name() — id+ [( number [, number] )], the text as written
    .globl _psx_parse_type_name
_psx_parse_type_name:
parse_type_name:
    ENTER
    mov x19, #0                     // first token
1:  mov x0, #3
    bl p_is_name
    cbz x0, 2f
    mov x0, #K_GENERATED
    bl p_kw
    cbnz x0, 2f
    bl p_advance
    cbnz x19, 1b
    mov x19, x0
    b 1b
2:  cbz x19, 9f
    mov x0, #O_LP
    bl p_eat_op
    cbz x0, 8f
3:  bl p_cur                        // signed numbers, commas
    ldr x9, [x0, #TK_TYPE]
    cmp x9, #T_EOF
    b.eq p_err
    mov x0, #O_RP
    bl p_eat_op
    cbnz x0, 8f
    bl p_advance
    b 3b
8:  LDQ x9, SQT_PS_PREV
    ldr x0, [x19, #TK_SRC]
    ldp x10, x11, [x9, #TK_SRC]
    add x1, x10, x11
    sub x1, x1, x0
    LEAVE
9:  mov x0, #0
    mov x1, #0
    LEAVE

// aff _sql_type_affinity(ptr, len) — SQLite's rules on the declared type
FN _sql_type_affinity
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, #AFF_NUMERIC
    cbz x20, 8f                     // no type: BLOB
    mov x0, x19
    mov x1, x20
    LSTR x2, "INT"
    bl ty_has
    mov x9, #AFF_INTEGER
    cbnz x0, 9f
    mov x0, x19
    mov x1, x20
    LSTR x2, "CHAR"
    bl ty_has
    cbnz x0, 7f
    mov x0, x19
    mov x1, x20
    LSTR x2, "CLOB"
    bl ty_has
    cbnz x0, 7f
    mov x0, x19
    mov x1, x20
    LSTR x2, "TEXT"
    bl ty_has
    cbnz x0, 7f
    mov x0, x19
    mov x1, x20
    LSTR x2, "BLOB"
    bl ty_has
    cbnz x0, 8f
    mov x0, x19
    mov x1, x20
    LSTR x2, "REAL"
    bl ty_has
    mov x9, #AFF_REAL
    cbnz x0, 9f
    mov x0, x19
    mov x1, x20
    LSTR x2, "FLOA"
    bl ty_has
    mov x9, #AFF_REAL               // ty_has clobbers x9
    cbnz x0, 9f
    mov x0, x19
    mov x1, x20
    LSTR x2, "DOUB"
    bl ty_has
    mov x9, #AFF_REAL               // ty_has clobbers x9
    cbnz x0, 9f
    mov x9, x21
    b 9f
7:  mov x9, #AFF_TEXT
    b 9f
8:  mov x9, #AFF_BLOB
9:  mov x0, x9
    LEAVE

// bool ty_has(ptr, len, upper_cstr) — case-insensitive substring
ty_has:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x0, x2
    bl _str_len
    mov x22, x0
    mov x23, #0
1:  add x9, x23, x22
    cmp x9, x20
    b.hi 8f
    mov x10, #0
2:  cmp x10, x22
    b.hs 9f
    add x11, x23, x10
    ldrb w12, [x19, x11]
    sub w13, w12, #97
    cmp w13, #25
    b.hi 3f
    sub w12, w12, #32
3:  ldrb w13, [x21, x10]
    cmp w12, w13
    b.ne 4f
    add x10, x10, #1
    b 2b
4:  add x23, x23, #1
    b 1b
8:  mov x0, #0
    LEAVE
9:  mov x0, #1
    LEAVE

// --------------------------------------------------------------------------
//  CREATE TABLE / INDEX / VIEW (the statements sqlite_schema stores)
// --------------------------------------------------------------------------

// void p_create_prefix(kw) — CREATE [TEMP|TEMPORARY] [UNIQUE] <kw> [IF NOT EXISTS]
// x0 = kw; returns x0 = 1 when UNIQUE was seen
p_create_prefix:
    ENTER
    mov x19, x0
    mov x20, #0
    mov x0, #K_CREATE
    bl p_need_kw
    mov x0, #K_TEMP
    bl p_eat_kw
    mov x0, #K_TEMPORARY
    bl p_eat_kw
    mov x0, #K_UNIQUE
    bl p_eat_kw
    mov x20, x0
    mov x0, x19
    bl p_need_kw
    mov x0, #K_IF
    bl p_kw
    cbz x0, 1f
    mov x0, #K_NOT
    mov x1, #1
    bl p_kw_at
    cbz x0, 1f
    bl p_advance
    bl p_advance
    mov x0, #K_EXISTS
    bl p_need_kw
1:  mov x0, x20
    LEAVE

// (ptr, len) p_qualified_name() — [schema.]name
    .globl _psx_qualified_name
_psx_qualified_name:
p_qualified_name:
    ENTER
    mov x0, #3
    bl p_name
    mov x19, x0
    mov x20, x1
    mov x0, #O_DOT
    bl p_eat_op
    cbz x0, 1f
    mov x0, #3
    bl p_name
    mov x19, x0
    mov x20, x1
1:  mov x0, x19
    mov x1, x20
    LEAVE

// TB* _sql_parse_table(toks)
FN _sql_parse_table
    ENTER
    bl p_start
    mov x0, #K_TABLE
    bl p_create_prefix
    mov x0, #TB_SIZE
    bl _sql_alloc
    mov x19, x0
    mov x9, #-1
    str x9, [x19, #TB_IPK]
    bl p_qualified_name
    stp x0, x1, [x19, #TB_NAME]
    mov x0, #K_AS                   // CREATE TABLE x AS SELECT: no columns known here
    bl p_kw
    cbnz x0, 90f
    mov x0, #O_LP
    bl p_need_op
    mov x20, #0                     // LIST of CO*
1:  // a table constraint?
    mov x0, #K_CONSTRAINT
    bl p_kw
    cbnz x0, 30f
    mov x0, #K_PRIMARY
    bl p_kw
    cbnz x0, 30f
    mov x0, #K_UNIQUE
    bl p_kw
    cbnz x0, 30f
    mov x0, #K_CHECK
    bl p_kw
    cbnz x0, 30f
    mov x0, #K_FOREIGN
    bl p_kw
    cbnz x0, 30f
    // column definition: name [type] [constraints]
    mov x0, #CO_SIZE
    bl _sql_alloc
    mov x21, x0
    bl p_cur
    mov x23, x0                     // the definition's first token
    mov x0, #3
    bl p_name
    stp x0, x1, [x21, #CO_NAME]
    bl parse_type_name
    stp x0, x1, [x21, #CO_TYPE]
    bl _sql_type_affinity
    str x0, [x21, #CO_AFF]
    mov x0, x21
    mov x1, x19
    bl parse_col_constraints
    ldr x9, [x23, #TK_SRC]          // CO_SPAN: the definition as written
    LDQ x10, SQT_PS_PREV
    ldp x11, x12, [x10, #TK_SRC]
    add x11, x11, x12
    sub x11, x11, x9
    stp x9, x11, [x21, #CO_SPAN]
    mov x0, x20
    mov x1, x21
    bl _list_push
    mov x20, x0
    mov x0, #O_COMMA
    bl p_eat_op
    cbnz x0, 1b
    b 40f
30: mov x0, x19                     // table constraints until ')'
    bl parse_table_constraint
    mov x0, #O_COMMA
    bl p_eat_op
    cbnz x0, 30b
40: mov x0, #O_RP
    bl p_need_op
    // [WITHOUT ROWID] [, STRICT]
41: mov x0, #K_WITHOUT
    bl p_eat_kw
    cbz x0, 45f
    mov x9, #1
    str x9, [x19, #TB_OPTEND]
    mov x0, #0
    bl p_name                       // ROWID
    ldr x9, [x19, #TB_FLAGS]
    orr x9, x9, #TBF_WITHOUT_ROWID
    str x9, [x19, #TB_FLAGS]
    b 42f
45: mov x0, #0                      // STRICT
    bl p_is_name
    cbz x0, 43f
    bl p_cur
    ldp x0, x1, [x0, #TK_PTR]
    LSTR x2, "STRICT"
    bl ty_eq
    cbz x0, 43f
    bl p_advance
    mov x9, #1
    str x9, [x19, #TB_OPTEND]
    ldr x9, [x19, #TB_FLAGS]
    orr x9, x9, #TBF_STRICT
    str x9, [x19, #TB_FLAGS]
42: mov x0, #O_COMMA
    bl p_eat_op
    cbz x0, 43f
    mov x0, #K_WITHOUT
    bl p_kw
    cbnz x0, 41b
    b 45b
43: // columns into an array
    ldr x9, [x20, #L_N]
    str x9, [x19, #TB_NCOL]
    mov x10, #CO_SIZE
    mul x0, x9, x10
    bl _sql_alloc
    str x0, [x19, #TB_COLS]
    mov x22, #0
44: ldr x9, [x20, #L_N]
    cmp x22, x9
    b.hs 90f
    ldr x10, [x20, #L_DATA]
    ldr x1, [x10, x22, lsl #3]
    ldr x0, [x19, #TB_COLS]
    mov x11, #CO_SIZE
    madd x0, x22, x11, x0
    mov x2, #CO_SIZE
    bl _mem_copy
    add x22, x22, #1
    b 44b
90: mov x0, x19
    LEAVE

// void parse_col_constraints(col, table)
    .globl _psx_parse_col_constraints
_psx_parse_col_constraints:
parse_col_constraints:
    ENTER
    mov x19, x0
    mov x20, x1
1:  mov x24, #0                     // CONSTRAINT name (CHECK messages)
    mov x25, #0
    mov x0, #K_CONSTRAINT
    bl p_eat_kw
    cbz x0, 2f
    mov x0, #3
    bl p_name
    mov x24, x0
    mov x25, x1
2:  mov x0, #K_PRIMARY
    bl p_eat_kw
    cbz x0, 10f
    mov x0, #K_KEY
    bl p_need_kw
    mov x9, #1
    str x9, [x19, #CO_PK]
    mov x0, #K_ASC
    bl p_eat_kw
    mov x0, #K_DESC
    bl p_eat_kw
    cbz x0, 3f
    ldr x9, [x19, #CO_FLAGS]
    orr x9, x9, #COF_PKDESC
    str x9, [x19, #CO_FLAGS]
3:  bl parse_conflict
    str x0, [x20, #TB_PKOE]
    mov x26, x0
    mov x0, #K_AUTOINCREMENT
    bl p_eat_kw
    cbz x0, 4f
    ldr x9, [x20, #TB_FLAGS]
    orr x9, x9, #TBF_AUTOINC
    str x9, [x20, #TB_FLAGS]
4:  mov x0, #0                      // the pk's autoindex slot (resolved later)
    mov x1, x19
    bl _list_push
    LSTR x1, "pk"
    mov x2, x26
    bl uq_add
    b 1b
10: mov x0, #K_NOT
    bl p_eat_kw
    cbz x0, 11f
    mov x0, #K_NULL
    bl p_need_kw
    bl parse_conflict
    str x0, [x19, #CO_NNOE]
    ldr x9, [x19, #CO_FLAGS]
    orr x9, x9, #COF_NOTNULL
    str x9, [x19, #CO_FLAGS]
    b 1b
11: mov x0, #K_NULL
    bl p_eat_kw
    cbz x0, 12f
    bl parse_conflict
    b 1b
12: mov x0, #K_UNIQUE
    bl p_eat_kw
    cbz x0, 13f
    bl parse_conflict
    mov x26, x0
    mov x0, #0                      // a one-column UNIQUE: list holding the CO
    mov x1, x19
    bl _list_push
    LSTR x1, "u"
    mov x2, x26
    bl uq_add
    b 1b
13: mov x0, #K_CHECK
    bl p_eat_kw
    cbz x0, 14f
    mov x0, x24
    mov x1, x25
    bl parse_check
    b 1b
14: mov x0, #K_DEFAULT
    bl p_eat_kw
    cbz x0, 18f
    bl p_cur
    mov x21, x0                     // first token of the default
    mov x0, #O_LP
    bl p_eat_op
    cbz x0, 15f
    bl p_cur
    mov x21, x0
    mov x0, #0
    bl parse_expr
    str x0, [x19, #CO_DFLT]
    mov x1, x21
    bl p_span
    ldp x9, x10, [x0, #E_SPAN]
    stp x9, x10, [x19, #CO_DSPAN]
    mov x0, #O_RP
    bl p_need_op
    b 1b
15: mov x0, #O_MINUS                // signed literal | literal | name
    bl p_eat_op
    cbnz x0, 151f
    mov x0, #O_PLUS
    bl p_eat_op
151: bl p_cur
    ldr x9, [x0, #TK_TYPE]
    cmp x9, #T_ID
    b.eq 16f
    cmp x9, #T_QID
    b.eq 16f
    bl parse_primary
    b 17f
16: ldr x10, [x0, #TK_AUX]          // DEFAULT name: a string ('abc'), NULL, TRUE...
    cmp x10, #K_NULL
    b.eq 161f
    cmp x10, #K_CURRENT_TIME
    b.eq 161f
    cmp x10, #K_CURRENT_DATE
    b.eq 161f
    cmp x10, #K_CURRENT_TIMESTAMP
    b.eq 161f
    bl p_advance
    ldp x1, x2, [x0, #TK_PTR]
    mov x0, #V_STR
    bl p_lit
    b 17f
161: bl parse_primary
17: mov x22, x0
    ldr x9, [x21, #TK_TYPE]         // a leading '-': negate
    cmp x9, #T_OP
    b.ne 171f
    ldr x9, [x21, #TK_AUX]
    cmp x9, #O_MINUS
    b.ne 171f
    mov x0, #OP_NEG
    mov x1, x22
    mov x2, #0
    bl p_bin
    mov x22, x0
171: str x22, [x19, #CO_DFLT]
    mov x0, x22
    mov x1, x21
    bl p_span
    ldp x9, x10, [x22, #E_SPAN]
    stp x9, x10, [x19, #CO_DSPAN]
    b 1b
18: mov x0, #K_COLLATE
    bl p_eat_kw
    cbz x0, 19f
    mov x0, #1
    bl p_name
    stp x0, x1, [x19, #CO_CNAME]
    bl _sql_coll_find
    str x0, [x19, #CO_COLL]
    b 1b
19: mov x0, #K_REFERENCES
    bl p_kw
    cbz x0, 20f
    mov x0, x20
    mov x1, x19
    bl parse_fk_clause
    b 1b
20: mov x0, #K_GENERATED
    bl p_eat_kw
    cbz x0, 21f
    mov x0, #K_ALWAYS
    bl p_need_kw
    mov x0, #K_AS
    bl p_need_kw
    b 22f
21: mov x0, #K_AS
    bl p_eat_kw
    cbz x0, 9f
22: mov x0, #O_LP                   // generated column
    bl p_need_op
    bl p_cur
    mov x21, x0
    mov x0, #0
    bl parse_expr
    str x0, [x19, #CO_DFLT]
    mov x0, #O_RP
    bl p_need_op
    ldr x9, [x19, #CO_FLAGS]
    orr x9, x9, #(COF_GEN | COF_HIDDEN)
    str x9, [x19, #CO_FLAGS]
    mov x0, #0
    bl p_is_name
    cbz x0, 1b
    bl p_cur
    ldp x0, x1, [x0, #TK_PTR]
    LSTR x2, "STORED"
    bl ty_eq
    cbz x0, 23f
    ldr x9, [x19, #CO_FLAGS]
    orr x9, x9, #COF_STORED
    str x9, [x19, #CO_FLAGS]
    bl p_advance
    b 1b
23: bl p_cur
    ldp x0, x1, [x0, #TK_PTR]
    LSTR x2, "VIRTUAL"
    bl ty_eq
    cbz x0, 1b
    bl p_advance
    b 1b
9:  LEAVE

// void uq_add(list, origin_cstr, oe) — append [origin, list, oe] to the
// table in x20's TB_UNIQ (callers keep the table in x20)
uq_add:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x21, [sp, #16]
    str x22, [sp, #32]
    mov x19, x0
    mov x21, x1
    mov x22, x2
    mov x0, #24
    bl _sql_alloc
    stp x21, x19, [x0]
    str x22, [x0, #16]
    mov x1, x0
    ldr x0, [x20, #TB_UNIQ]
    bl _list_push
    str x0, [x20, #TB_UNIQ]
    ldp x19, x21, [sp, #16]
    ldr x22, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// bool ty_eq(ptr, len, upper_cstr) — equal, ignoring ASCII case
ty_eq:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x0, x2
    bl _str_len
    cmp x0, x20
    b.ne 8f
    mov x0, x19
    mov x1, x20
    mov x2, x21                     // (_str_len clobbers x2)
    bl ty_has
    b 9f
8:  mov x0, #0
9:  ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// oe parse_conflict() — [ON CONFLICT (ROLLBACK|ABORT|FAIL|IGNORE|REPLACE)]:
// OE_*, 0 when absent
parse_conflict:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x0, #K_ON
    bl p_kw
    cbz x0, 9f
    mov x0, #K_CONFLICT
    mov x1, #1
    bl p_kw_at
    cbz x0, 9f
    bl p_advance
    bl p_advance
    bl _psx_conflict_kw
    ldp x29, x30, [sp], #16
    ret
9:  mov x0, #0
    ldp x29, x30, [sp], #16
    ret

// oe _psx_conflict_kw() — ROLLBACK | ABORT | FAIL | IGNORE | REPLACE
    .globl _psx_conflict_kw
_psx_conflict_kw:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl p_cur
    ldr x9, [x0, #TK_TYPE]
    cmp x9, #T_ID
    b.ne p_err
    ldr x9, [x0, #TK_AUX]
    mov x10, #OE_ROLLBACK
    cmp x9, #K_ROLLBACK
    b.eq 1f
    mov x10, #OE_ABORT
    cmp x9, #K_ABORT
    b.eq 1f
    mov x10, #OE_FAIL
    cmp x9, #K_FAIL
    b.eq 1f
    mov x10, #OE_IGNORE
    cmp x9, #K_IGNORE
    b.eq 1f
    mov x10, #OE_REPLACE
    cmp x9, #K_REPLACE
    b.ne p_err
1:  str x10, [sp, #-16]!
    bl p_advance
    ldr x0, [sp], #16
    ldp x29, x30, [sp], #16
    ret

// void parse_check(name_ptr, name_len) — ( expr ): a CK on the table in x20
parse_check:
    ENTER
    mov x21, x0
    mov x22, x1
    mov x0, #O_LP
    bl p_need_op
    bl p_cur
    mov x23, x0                     // the first token of the expression
    mov x0, #0
    bl parse_expr
    mov x24, x0
    bl p_cur
    mov x25, x0                     // ')'
    mov x0, #O_RP
    bl p_need_op
    mov x0, #CK_SIZE
    bl _sql_alloc
    mov x19, x0
    stp x21, x22, [x19, #CK_NAME]
    str x24, [x19, #CK_EXPR]
    ldr x9, [x23, #TK_SRC]
    ldr x10, [x25, #TK_SRC]
1:  cmp x10, x9                     // trailing white space out
    b.ls 2f
    ldrb w11, [x10, #-1]
    cmp w11, #32
    b.eq 11f
    sub w11, w11, #9
    cmp w11, #4
    b.hi 2f
11: sub x10, x10, #1
    b 1b
2:  sub x10, x10, x9
    stp x9, x10, [x19, #CK_SPAN]
    ldr x0, [x20, #TB_CHECKS]
    mov x1, x19
    bl _list_push
    str x0, [x20, #TB_CHECKS]
    LEAVE

// void parse_table_constraint(table)
    .globl _psx_parse_table_constraint
_psx_parse_table_constraint:
parse_table_constraint:
    ENTER
    mov x19, x0
    mov x20, x19
    mov x24, #0
    mov x25, #0
    mov x0, #K_CONSTRAINT
    bl p_eat_kw
    cbz x0, 1f
    mov x0, #3
    bl p_name
    mov x24, x0
    mov x25, x1
1:  mov x0, #K_PRIMARY
    bl p_eat_kw
    cbz x0, 2f
    mov x0, #K_KEY
    bl p_need_kw
    bl parse_index_cols             // LIST of TK* (names)
    str x0, [x19, #TB_PKLIST]
    mov x21, x0
    bl parse_conflict
    str x0, [x19, #TB_PKOE]
    mov x2, x0
    mov x0, x21
    LSTR x1, "pk"
    bl uq_add
    b 9f
2:  mov x0, #K_UNIQUE
    bl p_eat_kw
    cbz x0, 3f
    bl parse_index_cols
    mov x21, x0
    bl parse_conflict
    mov x2, x0
    mov x0, x21
    LSTR x1, "u"
    bl uq_add
    b 9f
3:  mov x0, #K_CHECK
    bl p_eat_kw
    cbz x0, 4f
    mov x0, x24
    mov x1, x25
    bl parse_check
    b 9f
4:  mov x0, #K_FOREIGN
    bl p_need_kw
    mov x0, #K_KEY
    bl p_need_kw
    bl parse_index_cols
    mov x1, x0
    mov x0, x19
    bl parse_fk_clause_from
9:  LEAVE

// LIST* parse_index_cols() — ( name [COLLATE c] [ASC|DESC], ... ): TK* of the
// names; an expression term is kept as its first token (cid -2)
parse_index_cols:
    ENTER
    mov x0, #O_LP
    bl p_need_op
    mov x19, #0
1:  bl p_cur
    mov x20, x0
    mov x0, #0
    bl parse_expr                   // a name, or an expression
    mov x1, x20
    mov x0, x19
    bl _list_push
    mov x19, x0
    mov x0, #K_ASC
    bl p_eat_kw
    mov x0, #K_DESC
    bl p_eat_kw
    mov x0, #O_COMMA
    bl p_eat_op
    cbnz x0, 1b
    mov x0, #O_RP
    bl p_need_op
    mov x0, x19
    LEAVE

// void parse_fk_clause(table, col) — REFERENCES on one column
parse_fk_clause:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x0, #TK_SIZE                // a synthetic token naming the column
    bl _sql_alloc
    mov x21, x0
    ldp x9, x10, [x20, #CO_NAME]
    stp x9, x10, [x21, #TK_PTR]
    mov x9, #T_QID
    str x9, [x21, #TK_TYPE]
    mov x0, #0
    mov x1, x21
    bl _list_push
    mov x1, x0
    mov x0, x19
    bl parse_fk_clause_from
    LEAVE

// void parse_fk_clause_from(table, from_list) — REFERENCES tbl [(cols)] [actions]
parse_fk_clause_from:
    ENTER
    mov x19, x0
    mov x0, #FK_SIZE
    bl _sql_alloc
    mov x20, x0
    str x1, [x20, #FK_FROM]
    LSTR x9, "NO ACTION"
    str x9, [x20, #FK_ONDEL]
    str x9, [x20, #FK_ONUPD]
    LSTR x9, "NONE"
    str x9, [x20, #FK_MATCH]
    mov x0, #K_REFERENCES
    bl p_need_kw
    mov x0, #3
    bl p_name
    stp x0, x1, [x20, #FK_TABLE]
    mov x0, #O_LP
    bl p_op
    cbz x0, 1f
    bl parse_index_cols
    str x0, [x20, #FK_TO]
1:  mov x0, #K_ON                   // ON DELETE|UPDATE action
    bl p_kw
    cbz x0, 5f
    mov x0, #K_CONFLICT
    mov x1, #1
    bl p_kw_at
    cbnz x0, 9f
    bl p_advance
    mov x21, #FK_ONDEL
    mov x0, #K_DELETE
    bl p_eat_kw
    cbnz x0, 2f
    mov x21, #FK_ONUPD
    mov x0, #K_UPDATE
    bl p_need_kw
2:  bl parse_fk_action
    str x0, [x20, x21]
    b 1b
5:  mov x0, #K_MATCH
    bl p_eat_kw
    cbz x0, 6f
    mov x0, #0
    bl p_name
    b 1b
6:  mov x22, #0
    mov x0, #K_NOT                  // [NOT] DEFERRABLE [INITIALLY ...]
    bl p_kw
    cbz x0, 7f
    mov x0, #K_DEFERRABLE
    mov x1, #1
    bl p_kw_at
    cbz x0, 9f
    bl p_advance
    mov x22, #1
7:  mov x0, #K_DEFERRABLE
    bl p_eat_kw
    cbz x0, 9f
    mov x0, #K_INITIALLY
    bl p_eat_kw
    cbz x0, 1b
    mov x0, #K_DEFERRED
    bl p_eat_kw
    cbz x0, 71f
    cbnz x22, 1b                    // NOT DEFERRABLE ... DEFERRED stays immediate
    mov x9, #1
    str x9, [x20, #FK_DEFER]
    b 1b
71: mov x0, #K_IMMEDIATE
    bl p_need_kw
    b 1b
9:  ldr x0, [x19, #TB_FKS]
    mov x1, x20
    bl _list_push
    str x0, [x19, #TB_FKS]
    LEAVE

// cstr parse_fk_action() — SET NULL | SET DEFAULT | CASCADE | RESTRICT | NO ACTION
parse_fk_action:
    ENTER
    mov x0, #K_SET
    bl p_eat_kw
    cbz x0, 2f
    mov x0, #K_NULL
    bl p_eat_kw
    LSTR x19, "SET NULL"
    cbnz x0, 9f
    mov x0, #K_DEFAULT
    bl p_need_kw
    LSTR x19, "SET DEFAULT"
    b 9f
2:  mov x0, #K_CASCADE
    bl p_eat_kw
    LSTR x19, "CASCADE"
    cbnz x0, 9f
    mov x0, #K_RESTRICT
    bl p_eat_kw
    LSTR x19, "RESTRICT"
    cbnz x0, 9f
    mov x0, #K_NO
    bl p_need_kw
    mov x0, #K_ACTION
    bl p_need_kw
    LSTR x19, "NO ACTION"
9:  mov x0, x19
    LEAVE

// IX* _sql_parse_index(toks) — IX_TAB = TK* of the table name, IX_COLS =
// LIST of the term expressions (resolved later), IX_DESC = LIST of flags,
// IX_CNAMES = LIST of COLLATE name tokens | 0
FN _sql_parse_index
    ENTER
    bl p_start
    mov x0, #K_INDEX
    bl p_create_prefix
    mov x20, x0
    mov x0, #IX_SIZE
    bl _sql_alloc
    mov x19, x0
    str x20, [x19, #IX_UNIQUE]
    bl p_qualified_name
    stp x0, x1, [x19, #IX_NAME]
    mov x0, #K_ON
    bl p_need_kw
    mov x0, #3
    bl p_name
    LDQ x9, SQT_PS_PREV
    str x9, [x19, #IX_TAB]
    mov x0, #O_LP
    bl p_need_op
    mov x20, #0                     // exprs
    mov x21, #0                     // desc flags
1:  mov x0, #0
    bl parse_expr
    mov x1, x0
    mov x0, x20
    bl _list_push
    mov x20, x0
    mov x22, #0
    mov x0, #K_ASC
    bl p_eat_kw
    mov x0, #K_DESC
    bl p_eat_kw
    cbz x0, 2f
    mov x22, #1
2:  mov x0, x21
    mov x1, x22
    bl _list_push
    mov x21, x0
    mov x0, #O_COMMA
    bl p_eat_op
    cbnz x0, 1b
    mov x0, #O_RP
    bl p_need_op
    str x20, [x19, #IX_COLS]
    str x21, [x19, #IX_DESC]
    mov x0, #K_WHERE
    bl p_eat_kw
    cbz x0, 3f
    mov x0, #0
    bl parse_expr
    str x0, [x19, #IX_WHERE]
3:  mov x0, x19
    LEAVE

// (SEL*, cols LIST | 0) _sql_parse_view(toks) — CREATE VIEW name [(cols)] AS select
FN _sql_parse_view
    ENTER
    bl p_start
    mov x0, #K_VIEW
    bl p_create_prefix
    bl p_qualified_name
    mov x20, #0
    mov x0, #O_LP
    bl p_eat_op
    cbz x0, 2f
1:  mov x0, #3
    bl p_name
    LDQ x1, SQT_PS_PREV
    mov x0, x20
    bl _list_push
    mov x20, x0
    mov x0, #O_COMMA
    bl p_eat_op
    cbnz x0, 1b
    mov x0, #O_RP
    bl p_need_op
2:  mov x0, #K_AS
    bl p_need_kw
    bl parse_select
    mov x1, x20
    LEAVE
