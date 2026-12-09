// ============================================================================
//  SQL parser, write statements (AArch64) — D4 part B. Continues Parser's
//  recursive descent (its helpers are exported as _psx_*) for everything
//  that is not a query: INSERT / REPLACE (VALUES, SELECT, DEFAULT VALUES,
//  upsert, RETURNING), UPDATE (SET, FROM, RETURNING), DELETE, CREATE TABLE /
//  INDEX / VIEW / TRIGGER, DROP, ALTER TABLE, transactions and savepoints.
//  Contract: framework/View/ENGINE.md, "SQL engine — writes"; layouts: sql.inc
//  (WS_*, US_*, UP_*, TR_*).
//
//    WS*    _sqlw_parse()            at the statement's first token
//    node*  _sqlw_parse_raise()      RAISE(...) inside a trigger program
// ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"
.include "sqlthread.inc"

SECTION_CSTRING
l_temp:     .asciz "temporary objects are not supported"
l_explain:  .asciz "EXPLAIN is not supported"
l_vecn1:    .asciz " columns assigned "
l_vecn2:    .asciz " values"
l_strict:   .asciz "STRICT"
l_rowvec:   .asciz "row value misused"
l_empty:    .asciz ""

SECTION_TEXT

// WS* pw_new(kind)
pw_new:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    mov x0, #WS_SIZE
    bl _sql_alloc
    str x19, [x0, #WS_KIND]
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// tok* tok_at(k) — leaf: the token k positions ahead (stops at T_EOF)
tok_at:
    LDQ x9, SQT_PS_TOK
1:  cbz x0, 2f
    ldr x10, [x9, #TK_TYPE]
    cbz x10, 2f
    add x9, x9, #TK_SIZE
    sub x0, x0, #1
    b 1b
2:  mov x0, x9
    ret

// kw tok_kw(tok) — leaf: its keyword id, 0 when not a keyword
tok_kw:
    ldr x9, [x0, #TK_TYPE]
    cmp x9, #T_ID
    b.ne 1f
    ldr x0, [x0, #TK_AUX]
    ret
1:  mov x0, #0
    ret

// (end) trim_end(start, end) — leaf: back over white space
trim_end:
1:  cmp x1, x0
    b.ls 9f
    ldrb w9, [x1, #-1]
    cmp w9, #32
    b.eq 2f
    sub w9, w9, #9
    cmp w9, #4
    b.hi 9f
2:  sub x1, x1, #1
    b 1b
9:  mov x0, x1
    ret

// --------------------------------------------------------------------------
//  entry
// --------------------------------------------------------------------------

// WS* _sqlw_parse()
FN _sqlw_parse
    ENTER
    mov x19, #0                     // WITH list
    mov x0, #K_WITH
    bl _psx_eat_kw
    cbz x0, 1f
    bl _psx_parse_with
    mov x19, x0
1:  bl _psx_cur
    bl tok_kw
    mov x20, x0
    cmp x20, #K_INSERT
    b.eq 10f
    cmp x20, #K_REPLACE
    b.eq 10f
    cmp x20, #K_UPDATE
    b.eq 11f
    cmp x20, #K_DELETE
    b.eq 12f
    cbnz x19, 90f                   // WITH must lead to one of those
    cmp x20, #K_CREATE
    b.eq 20f
    cmp x20, #K_DROP
    b.eq 21f
    cmp x20, #K_ALTER
    b.eq 22f
    cmp x20, #K_BEGIN
    b.eq 30f
    cmp x20, #K_COMMIT
    b.eq 31f
    cmp x20, #K_END
    b.eq 31f
    cmp x20, #K_ROLLBACK
    b.eq 32f
    cmp x20, #K_SAVEPOINT
    b.eq 33f
    cmp x20, #K_RELEASE
    b.eq 34f
    cmp x20, #K_ANALYZE
    b.eq 40f
    cmp x20, #K_REINDEX
    b.eq 40f
    cmp x20, #K_VACUUM
    b.eq 40f
    cmp x20, #K_EXPLAIN
    b.eq 41f
    b 90f
10: mov x0, x19
    bl pw_insert
    LEAVE
11: mov x0, x19
    bl pw_update
    LEAVE
12: mov x0, x19
    bl pw_delete
    LEAVE
20: bl pw_create
    LEAVE
21: bl pw_drop
    LEAVE
22: bl pw_alter
    LEAVE
30: // BEGIN [DEFERRED | IMMEDIATE | EXCLUSIVE] [TRANSACTION [name]]
    bl _psx_advance
    mov x0, #WSK_BEGIN
    bl pw_new
    mov x19, x0
    mov x9, #K_DEFERRED
    str x9, [x19, #WS_AUX]
    bl _psx_cur
    bl tok_kw
    cmp x0, #K_DEFERRED
    b.eq 301f
    cmp x0, #K_IMMEDIATE
    b.eq 301f
    cmp x0, #K_EXCLUSIVE
    b.ne 302f
301: str x0, [x19, #WS_AUX]
    bl _psx_advance
302: bl pw_txn_name
    mov x0, x19
    LEAVE
31: // COMMIT | END [TRANSACTION [name]]
    bl _psx_advance
    mov x0, #WSK_COMMIT
    bl pw_new
    mov x19, x0
    bl pw_txn_name
    mov x0, x19
    LEAVE
32: // ROLLBACK [TRANSACTION [name]] [TO [SAVEPOINT] name]
    bl _psx_advance
    mov x0, #WSK_ROLLBACK
    bl pw_new
    mov x19, x0
    bl pw_txn_name
    mov x0, #K_TO
    bl _psx_eat_kw
    cbz x0, 321f
    mov x9, #WSK_ROLLBACKTO
    str x9, [x19, #WS_KIND]
    mov x0, #K_SAVEPOINT
    bl _psx_eat_kw
    mov x0, #3
    bl _psx_name
    stp x0, x1, [x19, #WS_NAME2]
321: mov x0, x19
    LEAVE
33: // SAVEPOINT name
    bl _psx_advance
    mov x0, #WSK_SAVEPOINT
    bl pw_new
    mov x19, x0
    mov x0, #3
    bl _psx_name
    stp x0, x1, [x19, #WS_NAME2]
    mov x0, x19
    LEAVE
34: // RELEASE [SAVEPOINT] name
    bl _psx_advance
    mov x0, #WSK_RELEASE
    bl pw_new
    mov x19, x0
    mov x0, #K_SAVEPOINT
    bl _psx_eat_kw
    mov x0, #3
    bl _psx_name
    stp x0, x1, [x19, #WS_NAME2]
    mov x0, x19
    LEAVE
40: // ANALYZE / REINDEX / VACUUM [...]: nothing to do here
    mov x0, #WSK_NOOP
    bl pw_new
    mov x19, x0
401: bl _psx_cur
    ldr x9, [x0, #TK_TYPE]
    cbz x9, 402f
    bl _psx_advance
    b 401b
402: mov x0, x19
    LEAVE
41: LA x0, l_explain
    bl _sql_throw
90: bl _psx_err

// void pw_txn_name() — [TRANSACTION [name]]
pw_txn_name:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x0, #K_TRANSACTION
    bl _psx_eat_kw
    cbz x0, 9f
    mov x0, #0
    bl _psx_is_name
    cbz x0, 9f
    bl _psx_advance
9:  ldp x29, x30, [sp], #16
    ret

// --------------------------------------------------------------------------
//  INSERT / UPDATE / DELETE
// --------------------------------------------------------------------------

// WS* pw_insert(with)
pw_insert:
    ENTER
    mov x20, x0
    mov x0, #WSK_INSERT
    bl pw_new
    mov x19, x0
    str x20, [x19, #WS_WITH]
    mov x0, #K_REPLACE
    bl _psx_eat_kw
    cbz x0, 1f
    mov x9, #OE_REPLACE
    str x9, [x19, #WS_OR]
    b 2f
1:  mov x0, #K_INSERT
    bl _psx_need_kw
    mov x0, #K_OR
    bl _psx_eat_kw
    cbz x0, 2f
    bl _psx_conflict_kw
    str x0, [x19, #WS_OR]
2:  mov x0, #K_INTO
    bl _psx_need_kw
    bl _psx_qualified_name
    stp x0, x1, [x19, #WS_NAME]
    mov x0, #K_AS
    bl _psx_eat_kw
    cbz x0, 3f
    mov x0, #3
    bl _psx_name
    stp x0, x1, [x19, #WS_ALIAS]
3:  mov x0, #O_LP                   // (column, ...)
    bl _psx_eat_op
    cbz x0, 5f
4:  mov x0, #3
    bl _psx_name
    LDQ x1, SQT_PS_PREV
    ldr x0, [x19, #WS_COLS]
    bl _list_push
    str x0, [x19, #WS_COLS]
    mov x0, #O_COMMA
    bl _psx_eat_op
    cbnz x0, 4b
    mov x0, #O_RP
    bl _psx_need_op
5:  mov x0, #K_DEFAULT
    bl _psx_eat_kw
    cbz x0, 6f
    mov x0, #K_VALUES
    bl _psx_need_kw
    ldr x9, [x19, #WS_FLAGS]
    orr x9, x9, #WSF_DEFAULTV
    str x9, [x19, #WS_FLAGS]
    b 7f
6:  bl _psx_select_start
    cbz x0, 90f
    bl _psx_parse_select
    str x0, [x19, #WS_SEL]
7:  mov x0, x19
    bl pw_upserts
    mov x0, x19
    bl pw_returning
    mov x0, x19
    LEAVE
90: bl _psx_err

// void pw_upserts(ws) — ON CONFLICT [(target) [WHERE e]] DO NOTHING |
// DO UPDATE SET ... [WHERE e], repeated
pw_upserts:
    ENTER
    mov x19, x0
1:  mov x0, #K_ON
    bl _psx_kw
    cbz x0, 9f
    mov x0, #K_CONFLICT
    mov x1, #1
    bl _psx_kw_at
    cbz x0, 9f
    bl _psx_advance
    bl _psx_advance
    mov x0, #UP_SIZE
    bl _sql_alloc
    mov x20, x0
    mov x0, #O_LP
    bl _psx_eat_op
    cbz x0, 2f
    bl _psx_parse_order_list
    str x0, [x20, #UP_TARGET]
    mov x0, #O_RP
    bl _psx_need_op
    mov x0, #K_WHERE
    bl _psx_eat_kw
    cbz x0, 2f
    mov x0, #0
    bl _psx_parse_expr
    str x0, [x20, #UP_TWHERE]
2:  mov x0, #K_DO
    bl _psx_need_kw
    mov x0, #K_NOTHING
    bl _psx_eat_kw
    cbnz x0, 3f
    mov x0, #K_UPDATE
    bl _psx_need_kw
    mov x0, #K_SET
    bl _psx_need_kw
    bl pw_setlist
    str x0, [x20, #UP_SET]
    mov x0, #K_WHERE
    bl _psx_eat_kw
    cbz x0, 3f
    mov x0, #0
    bl _psx_parse_expr
    str x0, [x20, #UP_WHERE]
3:  ldr x0, [x19, #WS_UPSERT]
    mov x1, x20
    bl _list_push
    str x0, [x19, #WS_UPSERT]
    b 1b
9:  LEAVE

// void pw_returning(ws) — [RETURNING result-column, ...]
pw_returning:
    ENTER
    mov x19, x0
    mov x0, #K_RETURNING
    bl _psx_eat_kw
    cbz x0, 9f
1:  bl _psx_parse_result_column
    mov x1, x0
    ldr x0, [x19, #WS_RET]
    bl _list_push
    str x0, [x19, #WS_RET]
    mov x0, #O_COMMA
    bl _psx_eat_op
    cbnz x0, 1b
9:  LEAVE

// US* us_new(name_ptr, name_len, expr)
us_new:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    str x21, [sp, #32]
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x0, #US_SIZE
    bl _sql_alloc
    stp x19, x20, [x0, #US_NAME]
    str x21, [x0, #US_EXPR]
    ldp x19, x20, [sp, #16]
    ldr x21, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// LIST* pw_setlist() — name = expr | (name, ...) = (expr, ...), ...
pw_setlist:
    ENTER
    mov x19, #0                     // LIST of US*
1:  mov x0, #O_LP
    bl _psx_eat_op
    cbnz x0, 10f
    mov x0, #3
    bl _psx_name
    mov x20, x0
    mov x21, x1
    mov x0, #O_EQ
    bl _psx_need_op
    mov x0, #0
    bl _psx_parse_expr
    mov x2, x0
    mov x0, x20
    mov x1, x21
    bl us_new
    mov x1, x0
    mov x0, x19
    bl _list_push
    mov x19, x0
    b 30f
10: mov x20, #0                     // (names) = vector
11: mov x0, #3
    bl _psx_name
    LDQ x1, SQT_PS_PREV
    mov x0, x20
    bl _list_push
    mov x20, x0
    mov x0, #O_COMMA
    bl _psx_eat_op
    cbnz x0, 11b
    mov x0, #O_RP
    bl _psx_need_op
    mov x0, #O_EQ
    bl _psx_need_op
    LDQ x25, SQT_PS_TOK                // (a subquery is parsed again per column)
    mov x0, #0
    bl _psx_parse_expr
    mov x21, x0
    ldr x9, [x21, #E_OP]
    cmp x9, #OP_VECTOR
    b.ne 20f
    ldr x22, [x21, #E_LIST]
    ldr x9, [x22, #L_N]
    ldr x10, [x20, #L_N]
    cmp x9, x10
    b.ne 21f
    mov x23, #0
12: ldr x9, [x20, #L_N]
    cmp x23, x9
    b.hs 30f
    ldr x10, [x20, #L_DATA]
    ldr x10, [x10, x23, lsl #3]
    ldp x0, x1, [x10, #TK_PTR]
    ldr x11, [x22, #L_DATA]
    ldr x2, [x11, x23, lsl #3]
    bl us_new
    mov x1, x0
    mov x0, x19
    bl _list_push
    mov x19, x0
    add x23, x23, #1
    b 12b
20: cmp x9, #OP_SUBQ                // (a, b) = (SELECT x, y)
    b.eq 22f
    mov x22, #1                     // a scalar: "N columns assigned 1 values"
    b 23f
21: ldr x22, [x22, #L_N]
23: ldr x0, [x20, #L_N]
    bl _sql_int_text
    mov x2, x1
    mov x1, x0
    LA x0, l_empty
    LA x3, l_vecn1
    bl _sql_msg
    mov x24, x0
    mov x0, x22
    bl _sql_int_text
    mov x2, x1
    mov x1, x0
    mov x0, x24
    LA x3, l_vecn2
    bl _sql_msg
    bl _sql_throw
22: ldr x9, [x21, #E_AUX]           // (a, b) = (SELECT x, y ...): one
    ldr x9, [x9, #SL_COLS]          // subquery per column, each keeping
    ldr x9, [x9, #L_N]              // its own result column
    ldr x10, [x20, #L_N]
    cmp x9, x10
    b.ne 29f
    LDQ x26, SQT_PS_TOK                // (where the parse goes on)
    mov x23, #0
24: ldr x9, [x20, #L_N]
    cmp x23, x9
    b.hs 28f
    STQ x25, SQT_PS_TOK, x9
    mov x0, #0
    bl _psx_parse_expr
    mov x22, x0
    ldr x24, [x22, #E_AUX]
    ldr x9, [x24, #SL_COLS]
    ldr x9, [x9, #L_DATA]
    ldr x1, [x9, x23, lsl #3]
    mov x0, #0
    bl _list_push
    str x0, [x24, #SL_COLS]
    ldr x10, [x20, #L_DATA]
    ldr x10, [x10, x23, lsl #3]
    ldp x0, x1, [x10, #TK_PTR]
    mov x2, x22
    bl us_new
    mov x1, x0
    mov x0, x19
    bl _list_push
    mov x19, x0
    add x23, x23, #1
    b 24b
28: STQ x26, SQT_PS_TOK, x9
    b 30f
29: LA x0, l_rowvec
    bl _sql_throw
30: mov x0, #O_COMMA
    bl _psx_eat_op
    cbnz x0, 1b
    mov x0, x19
    LEAVE

// void pw_indexed() — [INDEXED BY name | NOT INDEXED] (accepted, ignored)
pw_indexed:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x0, #K_INDEXED
    bl _psx_eat_kw
    cbz x0, 1f
    mov x0, #K_BY
    bl _psx_need_kw
    mov x0, #3
    bl _psx_name
    b 9f
1:  mov x0, #K_NOT
    bl _psx_kw
    cbz x0, 9f
    mov x0, #K_INDEXED
    mov x1, #1
    bl _psx_kw_at
    cbz x0, 9f
    bl _psx_advance
    bl _psx_advance
9:  ldp x29, x30, [sp], #16
    ret

// void pw_target(ws) — [schema.]name [AS alias] [INDEXED BY ...]
pw_target:
    ENTER
    mov x19, x0
    bl _psx_qualified_name
    stp x0, x1, [x19, #WS_NAME]
    mov x0, #K_AS
    bl _psx_eat_kw
    cbz x0, 1f
    mov x0, #3
    bl _psx_name
    stp x0, x1, [x19, #WS_ALIAS]
1:  bl pw_indexed
    LEAVE

// WS* pw_update(with)
pw_update:
    ENTER
    mov x20, x0
    mov x0, #WSK_UPDATE
    bl pw_new
    mov x19, x0
    str x20, [x19, #WS_WITH]
    mov x0, #K_UPDATE
    bl _psx_need_kw
    mov x0, #K_OR
    bl _psx_eat_kw
    cbz x0, 1f
    bl _psx_conflict_kw
    str x0, [x19, #WS_OR]
1:  mov x0, x19
    bl pw_target
    mov x0, #K_SET
    bl _psx_need_kw
    bl pw_setlist
    str x0, [x19, #WS_COLS]
    mov x0, #K_FROM
    bl _psx_eat_kw
    cbz x0, 2f
    bl _psx_parse_from
    str x0, [x19, #WS_FROM]
2:  mov x0, #K_WHERE
    bl _psx_eat_kw
    cbz x0, 3f
    mov x0, #0
    bl _psx_parse_expr
    str x0, [x19, #WS_WHERE]
3:  mov x0, x19
    bl pw_returning
    mov x0, x19
    LEAVE

// WS* pw_delete(with)
pw_delete:
    ENTER
    mov x20, x0
    mov x0, #WSK_DELETE
    bl pw_new
    mov x19, x0
    str x20, [x19, #WS_WITH]
    mov x0, #K_DELETE
    bl _psx_need_kw
    mov x0, #K_FROM
    bl _psx_need_kw
    mov x0, x19
    bl pw_target
    mov x0, #K_WHERE
    bl _psx_eat_kw
    cbz x0, 3f
    mov x0, #0
    bl _psx_parse_expr
    str x0, [x19, #WS_WHERE]
3:  mov x0, x19
    bl pw_returning
    mov x0, x19
    LEAVE

// --------------------------------------------------------------------------
//  CREATE
// --------------------------------------------------------------------------

// (name_tok, flags) ddl_head(create_tok) — leaf-ish: the object's name token
// (unqualified) and WSF_IFEXISTS / WSF_TEMP / WSF_UNIQUE of a CREATE statement
ddl_head:
    mov x9, x0
    mov x11, #0                     // flags
    add x9, x9, #TK_SIZE            // past CREATE
    ldr x10, [x9, #TK_AUX]
    cmp x10, #K_TEMP
    b.eq 1f
    cmp x10, #K_TEMPORARY
    b.ne 2f
1:  orr x11, x11, #WSF_TEMP
    add x9, x9, #TK_SIZE
2:  ldr x10, [x9, #TK_AUX]
    cmp x10, #K_UNIQUE
    b.ne 3f
    orr x11, x11, #WSF_UNIQUE
    add x9, x9, #TK_SIZE
3:  add x9, x9, #TK_SIZE            // past TABLE / INDEX / VIEW / TRIGGER
    ldr x10, [x9, #TK_TYPE]
    cmp x10, #T_ID
    b.ne 4f
    ldr x10, [x9, #TK_AUX]
    cmp x10, #K_IF
    b.ne 4f
    orr x11, x11, #WSF_IFEXISTS
    add x9, x9, #(3 * TK_SIZE)
4:  ldr x10, [x9, #(TK_SIZE + TK_TYPE)]   // schema.name
    cmp x10, #T_OP
    b.ne 5f
    ldr x10, [x9, #(TK_SIZE + TK_AUX)]
    cmp x10, #O_DOT
    b.ne 5f
    add x9, x9, #(2 * TK_SIZE)
5:  mov x0, x9
    mov x1, x11
    ret

// WS* pw_create()
pw_create:
    ENTER
    bl _psx_cur
    mov x20, x0                     // the CREATE token
    mov x0, #1
    bl tok_at
    bl tok_kw
    cmp x0, #K_TEMP
    b.eq 1f
    cmp x0, #K_TEMPORARY
    b.ne 2f
1:  LA x0, l_temp
    bl _sql_throw
2:  cmp x0, #K_UNIQUE
    b.ne 3f
    mov x0, #2
    bl tok_at
    bl tok_kw
3:  cmp x0, #K_TABLE
    b.eq 10f
    cmp x0, #K_INDEX
    b.eq 20f
    cmp x0, #K_VIEW
    b.eq 30f
    cmp x0, #K_TRIGGER
    b.eq 40f
    bl _psx_advance                 // CREATE VIRTUAL ... and the rest
    bl _psx_err
10: // CREATE TABLE
    mov x0, #WSK_CTABLE
    bl pw_new
    mov x19, x0
    mov x0, x20
    bl ddl_head
    mov x21, x0
    str x1, [x19, #WS_FLAGS]
    mov x0, x20
    bl _sql_parse_table             // restarts at x20
    str x0, [x19, #WS_AUX]
    mov x22, x0
    ldp x9, x10, [x22, #TB_NAME]
    stp x9, x10, [x19, #WS_NAME]
    mov x0, #K_AS
    bl _psx_eat_kw
    cbz x0, 11f
    bl _psx_parse_select
    str x0, [x19, #WS_SEL]
    b 19f
11: ldr x9, [x21, #TK_SRC]          // the text from the name on
    ldr x10, [x22, #TB_OPTEND]
    cbz x10, 12f
    LDQ x11, SQT_PS_TOK                // table options: up to the next token
    ldr x11, [x11, #TK_SRC]
    b 13f
12: LDQ x11, SQT_PS_PREV               // else to the end of ')'
    ldp x11, x12, [x11, #TK_SRC]
    add x11, x11, x12
13: sub x11, x11, x9
    stp x9, x11, [x19, #WS_SPAN]
19: mov x0, x19
    LEAVE
20: // CREATE [UNIQUE] INDEX
    mov x0, #WSK_CINDEX
    bl pw_new
    mov x19, x0
    mov x0, x20
    bl ddl_head
    mov x21, x0
    str x1, [x19, #WS_FLAGS]
    mov x0, x20
    bl _sql_parse_index
    str x0, [x19, #WS_AUX]
    ldp x9, x10, [x0, #IX_NAME]
    stp x9, x10, [x19, #WS_NAME]
    ldr x9, [x21, #TK_SRC]          // to the start of the next token
    LDQ x11, SQT_PS_TOK
    ldr x11, [x11, #TK_SRC]
    sub x11, x11, x9
    stp x9, x11, [x19, #WS_SPAN]
    mov x0, x19
    LEAVE
30: // CREATE VIEW
    mov x0, #WSK_CVIEW
    bl pw_new
    mov x19, x0
    mov x0, x20
    bl ddl_head
    mov x21, x0
    str x1, [x19, #WS_FLAGS]
    ldp x9, x10, [x21, #TK_PTR]
    stp x9, x10, [x19, #WS_NAME]
    mov x0, x20
    bl _sql_parse_view
    str x0, [x19, #WS_SEL]
    str x1, [x19, #WS_VCOLS]
    ldr x0, [x21, #TK_SRC]          // to the next token, white space trimmed
    LDQ x1, SQT_PS_TOK
    ldr x1, [x1, #TK_SRC]
    bl trim_end
    ldr x9, [x21, #TK_SRC]
    sub x10, x0, x9
    stp x9, x10, [x19, #WS_SPAN]
    mov x0, x19
    LEAVE
40: mov x0, x20
    bl pw_trigger
    LEAVE

// WS* pw_trigger(create_tok)
//   CREATE TRIGGER [IF NOT EXISTS] name [BEFORE|AFTER|INSTEAD OF]
//   DELETE|INSERT|UPDATE [OF cols] ON tbl [FOR EACH ROW] [WHEN e]
//   BEGIN stmt; ... END
pw_trigger:
    ENTER
    mov x20, x0
    mov x0, #WSK_CTRIGGER
    bl pw_new
    mov x19, x0
    mov x0, x20
    bl ddl_head
    mov x21, x0                     // name token
    str x1, [x19, #WS_FLAGS]
    mov x0, #TR_SIZE
    bl _sql_alloc
    mov x22, x0
    str x22, [x19, #WS_AUX]
    mov x0, #K_CREATE               // the header up to the name
    bl _psx_need_kw
    mov x0, #K_TRIGGER
    bl _psx_need_kw
    ldr x9, [x19, #WS_FLAGS]
    tst x9, #WSF_IFEXISTS
    b.eq 1f
    bl _psx_advance                 // IF NOT EXISTS
    bl _psx_advance
    bl _psx_advance
1:  bl _psx_qualified_name
    stp x0, x1, [x22, #TR_NAME]
    stp x0, x1, [x19, #WS_NAME]
    mov x9, #K_BEFORE
    str x9, [x22, #TR_TIME]
    mov x0, #K_BEFORE
    bl _psx_eat_kw
    cbnz x0, 3f
    mov x0, #K_AFTER
    bl _psx_eat_kw
    cbz x0, 2f
    mov x9, #K_AFTER
    str x9, [x22, #TR_TIME]
    b 3f
2:  mov x0, #K_INSTEAD
    bl _psx_eat_kw
    cbz x0, 3f
    mov x0, #K_OF
    bl _psx_need_kw
    mov x9, #K_INSTEAD
    str x9, [x22, #TR_TIME]
3:  bl _psx_cur
    bl tok_kw
    str x0, [x22, #TR_EVENT]
    cmp x0, #K_DELETE
    b.eq 4f
    cmp x0, #K_INSERT
    b.eq 4f
    cmp x0, #K_UPDATE
    b.ne 90f
    bl _psx_advance
    mov x0, #K_OF
    bl _psx_eat_kw
    cbz x0, 5f
    mov x23, #0
31: mov x0, #3
    bl _psx_name
    LDQ x1, SQT_PS_PREV
    mov x0, x23
    bl _list_push
    mov x23, x0
    mov x0, #O_COMMA
    bl _psx_eat_op
    cbnz x0, 31b
    str x23, [x22, #TR_OF]
    b 5f
4:  bl _psx_advance
5:  mov x0, #K_ON
    bl _psx_need_kw
    bl _psx_qualified_name
    stp x0, x1, [x22, #TR_TABLE]
    mov x0, #K_FOR
    bl _psx_eat_kw
    cbz x0, 6f
    mov x0, #K_EACH
    bl _psx_need_kw
    mov x0, #K_ROW
    bl _psx_need_kw
6:  mov x9, #1                      // RAISE() allowed from here on
    STQ x9, SQT_PS_TRIGGER, x10
    mov x0, #K_WHEN
    bl _psx_eat_kw
    cbz x0, 7f
    mov x0, #0
    bl _psx_parse_expr
    str x0, [x22, #TR_WHEN]
7:  mov x0, #K_BEGIN
    bl _psx_need_kw
    mov x23, #0                     // body statements
8:  bl _psx_cur
    bl tok_kw
    cmp x0, #K_UPDATE
    b.eq 81f
    cmp x0, #K_INSERT
    b.eq 82f
    cmp x0, #K_REPLACE
    b.eq 82f
    cmp x0, #K_DELETE
    b.eq 83f
    cmp x0, #K_SELECT
    b.eq 84f
    cmp x0, #K_VALUES
    b.eq 84f
    cmp x0, #K_WITH
    b.eq 84f
    b 90f
81: mov x0, #0
    bl pw_update
    b 85f
82: mov x0, #0
    bl pw_insert
    b 85f
83: mov x0, #0
    bl pw_delete
    b 85f
84: bl _psx_parse_select
    mov x24, x0
    mov x0, #WSK_SELECT
    bl pw_new
    str x24, [x0, #WS_SEL]
85: mov x1, x0
    mov x0, x23
    bl _list_push
    mov x23, x0
    bl _psx_cur                     // each statement ends with ';'
    ldr x9, [x0, #TK_TYPE]
    cmp x9, #T_SEMI
    b.ne 90f
    bl _psx_advance
    mov x0, #K_END
    bl _psx_eat_kw
    cbz x0, 8b
    str x23, [x22, #TR_BODY]
    STQ xzr, SQT_PS_TRIGGER, x10
    ldr x9, [x21, #TK_SRC]          // the text: name ... END
    LDQ x10, SQT_PS_PREV
    ldp x10, x11, [x10, #TK_SRC]
    add x10, x10, x11
    sub x10, x10, x9
    stp x9, x10, [x19, #WS_SPAN]
    mov x0, x19
    LEAVE
90: STQ xzr, SQT_PS_TRIGGER, x10
    bl _psx_err

// node* _sqlw_parse_raise() — RAISE ( IGNORE | (ROLLBACK|ABORT|FAIL) , msg )
FN _sqlw_parse_raise
    ENTER
    bl _psx_advance                 // RAISE
    mov x0, #O_LP
    bl _psx_need_op
    mov x0, #OP_RAISE
    bl _psx_node
    mov x19, x0
    mov x0, #K_IGNORE
    bl _psx_eat_kw
    cbz x0, 1f
    mov x9, #OE_IGNORE
    str x9, [x19, #E_AUX]
    b 2f
1:  bl _psx_conflict_kw
    cmp x0, #OE_IGNORE
    b.hs 3f
    str x0, [x19, #E_AUX]
    mov x0, #O_COMMA
    bl _psx_need_op
    mov x0, #0
    bl _psx_parse_expr
    str x0, [x19, #E_L]
2:  mov x0, #O_RP
    bl _psx_need_op
    mov x0, x19
    LEAVE
3:  bl _psx_err

// --------------------------------------------------------------------------
//  DROP / ALTER
// --------------------------------------------------------------------------

// WS* pw_drop() — DROP TABLE|INDEX|VIEW|TRIGGER [IF EXISTS] [schema.]name
pw_drop:
    ENTER
    bl _psx_advance                 // DROP
    bl _psx_cur
    bl tok_kw
    mov x20, #WSK_DTABLE
    cmp x0, #K_TABLE
    b.eq 1f
    mov x20, #WSK_DINDEX
    cmp x0, #K_INDEX
    b.eq 1f
    mov x20, #WSK_DVIEW
    cmp x0, #K_VIEW
    b.eq 1f
    mov x20, #WSK_DTRIGGER
    cmp x0, #K_TRIGGER
    b.ne 90f
1:  bl _psx_advance
    mov x0, x20
    bl pw_new
    mov x19, x0
    mov x0, #K_IF
    bl _psx_eat_kw
    cbz x0, 2f
    mov x0, #K_EXISTS
    bl _psx_need_kw
    mov x9, #WSF_IFEXISTS
    str x9, [x19, #WS_FLAGS]
2:  bl _psx_qualified_name
    stp x0, x1, [x19, #WS_NAME]
    mov x0, x19
    LEAVE
90: bl _psx_err

// WS* pw_alter() — ALTER TABLE [schema.]t RENAME TO n | RENAME [COLUMN] a TO b
// | ADD [COLUMN] definition | DROP [COLUMN] c
pw_alter:
    ENTER
    bl _psx_advance                 // ALTER
    mov x0, #K_TABLE
    bl _psx_need_kw
    mov x0, #0
    bl pw_new
    mov x19, x0
    bl _psx_qualified_name
    stp x0, x1, [x19, #WS_NAME]
    mov x0, #K_RENAME
    bl _psx_eat_kw
    cbz x0, 10f
    mov x0, #K_TO
    bl _psx_eat_kw
    cbz x0, 5f
    mov x9, #WSK_RENAME
    str x9, [x19, #WS_KIND]
    mov x0, #3
    bl _psx_name
    stp x0, x1, [x19, #WS_NAME2]
    b 80f
5:  mov x9, #WSK_RENCOL
    str x9, [x19, #WS_KIND]
    mov x0, #K_COLUMN
    bl _psx_eat_kw
    mov x0, #3
    bl _psx_name
    stp x0, x1, [x19, #WS_NAME2]
    mov x0, #K_TO
    bl _psx_need_kw
    mov x0, #3
    bl _psx_name
    stp x0, x1, [x19, #WS_NAME3]
    b 80f
10: mov x0, #K_ADD
    bl _psx_eat_kw
    cbz x0, 20f
    mov x9, #WSK_ADDCOL
    str x9, [x19, #WS_KIND]
    mov x0, #K_COLUMN
    bl _psx_eat_kw
    mov x0, #TB_SIZE                // a one-column table for the definition
    bl _sql_alloc
    mov x20, x0
    mov x9, #-1
    str x9, [x20, #TB_IPK]
    str x20, [x19, #WS_AUX]
    mov x0, #CO_SIZE
    bl _sql_alloc
    mov x21, x0
    str x21, [x20, #TB_COLS]
    mov x9, #1
    str x9, [x20, #TB_NCOL]
    bl _psx_cur
    mov x22, x0                     // the definition's first token
    mov x0, #3
    bl _psx_name
    stp x0, x1, [x21, #CO_NAME]
    bl _psx_parse_type_name
    stp x0, x1, [x21, #CO_TYPE]
    bl _sql_type_affinity
    str x0, [x21, #CO_AFF]
    mov x0, x21
    mov x1, x20
    bl _psx_parse_col_constraints
    ldr x0, [x22, #TK_SRC]          // the text: to the next token, trimmed
    LDQ x1, SQT_PS_TOK
    ldr x1, [x1, #TK_SRC]
    bl trim_end
    ldr x9, [x22, #TK_SRC]
    sub x10, x0, x9
    stp x9, x10, [x19, #WS_DEF]
    stp x9, x10, [x21, #CO_SPAN]
    b 80f
20: mov x0, #K_DROP
    bl _psx_need_kw
    mov x9, #WSK_DROPCOL
    str x9, [x19, #WS_KIND]
    mov x0, #K_COLUMN
    bl _psx_eat_kw
    mov x0, #3
    bl _psx_name
    stp x0, x1, [x19, #WS_NAME2]
80: mov x0, x19
    LEAVE
