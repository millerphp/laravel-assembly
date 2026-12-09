# ============================================================================
#  SQL query planning (x86-64 port of Plan.arm64.s) — once per SELECT core:
#  the join order and, for each table, how its rows are visited (a full
#  scan, a rowid lookup or range, an index equality prefix + range, a full
#  index scan, forwards or backwards). It is SQLite's planner without
#  ANALYZE data, cut down: the same LogEst cost model (whereLoopAddBtree /
#  whereLoopOutputAdjust), the same N-best path search (wherePathSolver) and
#  the same test for an ORDER BY / GROUP BY / DISTINCT that the visiting
#  order already satisfies (wherePathSatisfiesOrderBy), so that rows come
#  out in SQLite's order. The plan only decides which rows are visited and
#  in what order: WHERE is always evaluated in full, so a plan may visit a
#  superset (automatic indexes are costed but executed as scans — they visit
#  the same rows in the same order; an `x IN (...)` seek runs as the scan of
#  the same index in the same order, stopping at the equality prefix before
#  x). INDEXED BY / NOT INDEXED restrict the candidates as SQLite's. Also
#  here: LEFT JOIN → JOIN when WHERE rejects the NULL row, and the ON
#  clauses of inner joins moved into WHERE (both as SQLite).
#  Contract: framework/View/ENGINE.md, "SQL engine"; layouts: sql.inc.
#
#    void _sql_plan(sel)
#
#  All costs are integer LogEst arithmetic (no floating point). The arm
#  helpers that read their caller's registers / frame (finish, idx_ratio,
#  take_range, coll_chk, ob_window, ob_fill) take explicit arguments here.
# ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"
.include "sqlthread.inc"

# a WHERE / ON term
.equ TM_EXPR, 0
.equ TM_MASK, 8                     # sources it refers to (bit = SR_LEVEL)
.equ TM_OWNER, 16                   # SRC* whose ON it is (LEFT / fixed order), -1 none
.equ TM_EQK, 24                     # x = ...: SQLite's selectivity guess (10 / 20), else 0
.equ TM_SIZE, 32

# an index term ("pair"): [colnode, other, TM*], 24 bytes

# a candidate way to visit one source (SQLite's WhereLoop)
.equ WL_SRC, 0
.equ WL_PREREQ, 8                   # sources that must come before it
.equ WL_RRUN, 16                    # LogEst cost per visit
.equ WL_NOUT, 24                    # LogEst rows per visit
.equ WL_RSETUP, 32
.equ WL_PLAN, 40
.equ WL_IDX, 48
.equ WL_EQ, 56
.equ WL_LO, 64
.equ WL_HI, 72
.equ WL_PFL, 80
.equ WL_NEQ, 88
.equ WL_F, 96                       # WF_*
.equ WL_USED, 104                   # LIST of TM* it consumes
.equ WL_INPOS, 112                  # 1 + the index column an IN fills, 0 none
.equ WL_SIZE, 120

.equ WF_ONEROW, 1
.equ WF_IPK, 2                      # in rowid order
.equ WF_AUTO, 4                     # automatic index (costed; executed as a scan)
.equ WF_VIEW, 8                     # full scan of a subquery
.equ WF_INDEX, 16                   # in index order
.equ WF_NOORD, 32                   # no usable order

# an ORDER BY / GROUP BY / DISTINCT term the visiting order may satisfy
.equ OB_EXPR, 0                     # COLLATE stripped
.equ OB_COLL, 8                     # fn, 0 = BINARY
.equ OB_DESC, 16
.equ OB_BIG, 24                     # NULLS FIRST / LAST against the default
.equ OB_MASK, 32
.equ OB_CONST, 40
.equ OB_SIZE, 48

# a partial join order (SQLite's WherePath)
.equ PA_MASK, 0
.equ PA_NROW, 8
.equ PA_COST, 16
.equ PA_UNS, 24
.equ PA_ORD, 32                     # ORDER BY terms satisfied, -1 = not known yet
.equ PA_REV, 40                     # bit per level: visited backwards
.equ PA_LOOPS, 48

# pl_wctrl
.equ W_GROUPBY, 1
.equ W_DISTINCTBY, 2
.equ W_OBLIMIT, 4

.equ RUN_NOORDER, 1                 # Exec's run flag (SL_SORT while running)


SECTION_TEXT

# void _sql_plan(sel)
#   rbx sel (x19), r12 FROM list (x20), r13 n (x21), r14 srcs (x22),
#   r15 any RIGHT join (x23); [rsp] i (x24), [rsp+8] src (x25),
#   [rsp+16] terms (x26), [rsp+24] owner (x28)
FN _sql_plan
    ENTER 32
    mov rbx, rdi
    mov rax, qword ptr [rbx + SL_FLAGS]
    test rax, SLF_PLANNED
    jnz 99f
    or rax, SLF_PLANNED
    mov qword ptr [rbx + SL_FLAGS], rax
    mov r12, qword ptr [rbx + SL_FROM]
    test r12, r12
    jz 99f
    mov r13, qword ptr [r12 + L_N]
    test r13, r13
    jz 99f
    STQ rbx, SQT_PL_SEL, r11
    STQ r13, SQT_PL_N, r11
    mov rax, -1
    cmp r13, 63
    jae 1f
    mov eax, 1
    mov rcx, r13
    shl rax, cl
    dec rax
1:  STQ rax, SQT_PL_ALL, r11
    lea rdi, [r13 * 8]              # the sources by SR_LEVEL
    call _sql_alloc
    mov r14, rax
    STQ r14, SQT_PL_SRCS, r11
    xor r15d, r15d                  # any RIGHT / FULL join
    mov qword ptr [rsp], 0
2:  mov rax, qword ptr [rsp]
    cmp rax, r13
    jae 3f
    mov r10, qword ptr [r12 + L_DATA]
    mov rcx, qword ptr [r10 + rax * 8]
    mov qword ptr [rsp + 8], rcx
    mov r9, qword ptr [rcx + SR_LEVEL]
    mov qword ptr [r14 + r9 * 8], rcx
    mov r9, qword ptr [rcx + SR_JOIN]
    and r9, JT_RIGHT
    or r15, r9
    mov qword ptr [rcx + SR_PLAN], 0
    mov qword ptr [rcx + SR_PEQ], 0
    mov qword ptr [rcx + SR_PLO], 0
    mov qword ptr [rcx + SR_PHI], 0
    mov qword ptr [rcx + SR_IDX], 0
    mov qword ptr [rcx + SR_PFLAGS], 0
    mov qword ptr [rcx + SR_KEY], 0
    mov qword ptr [rcx + SR_REV], 0
    cmp qword ptr [rcx + SR_KIND], SK_TABLE # the columns the query uses
    jne 21f
    mov r9, qword ptr [rcx + SR_TAB]
    mov rdi, qword ptr [r9 + TB_NCOL]
    inc rdi
    call _sql_alloc
    mov rcx, qword ptr [rsp + 8]
    mov qword ptr [rcx + SR_USED], rax
    mov rdx, rax
    mov rsi, rcx
    mov rdi, rbx
    call used_sel
21: inc qword ptr [rsp]
    jmp 2b
3:  xor eax, eax
    test r15, r15
    setne al
    mov ecx, 1
    cmp r13, 63
    cmovae rax, rcx
    STQ rax, SQT_PL_FIXED, r11
    # LEFT JOIN → JOIN when WHERE rejects the NULL row
    test rax, rax
    jnz 5f
    mov qword ptr [rsp], 0
4:  mov rax, qword ptr [rsp]
    cmp rax, r13
    jae 5f
    mov r10, qword ptr [r12 + L_DATA]
    mov rcx, qword ptr [r10 + rax * 8]
    mov qword ptr [rsp + 8], rcx
    inc qword ptr [rsp]
    test qword ptr [rcx + SR_JOIN], JT_LEFT
    jz 4b
    mov rdi, qword ptr [rbx + SL_WHERE]
    mov rsi, rcx
    call inn_top
    test rax, rax
    jz 4b
    mov rcx, qword ptr [rsp + 8]
    mov rax, qword ptr [rcx + SR_JOIN]
    and rax, ~(JT_LEFT | JT_OUTER)
    or rax, JT_INNER
    mov qword ptr [rcx + SR_JOIN], rax
    jmp 4b
5:  # the terms: WHERE, then each ON in FROM order
    mov qword ptr [rsp + 16], 0
    mov rdi, qword ptr [rbx + SL_WHERE]
    xor esi, esi
    call conjuncts
    mov rdi, rax
    LDQ rdx, SQT_PL_FIXED
    neg rdx                         # WHERE terms: no owner, or none can use them
    mov qword ptr [rsp + 24], rdx
    mov rsi, qword ptr [rsp + 16]
    call add_terms
    mov qword ptr [rsp + 16], rax
    mov qword ptr [rsp], 0
6:  mov rax, qword ptr [rsp]
    cmp rax, r13
    jae 7f
    mov r10, qword ptr [r12 + L_DATA]
    mov rcx, qword ptr [r10 + rax * 8]
    mov qword ptr [rsp + 8], rcx
    inc qword ptr [rsp]
    mov rdi, qword ptr [rcx + SR_ON]
    test rdi, rdi
    jz 6b
    xor esi, esi
    call conjuncts
    mov rdi, rax
    mov rcx, qword ptr [rsp + 8]
    xor edx, edx
    LDQ r9, SQT_PL_FIXED
    mov r10, qword ptr [rcx + SR_JOIN]
    and r10, JT_LEFT
    or r9, r10
    jz 61f
    mov rdx, rcx                    # LEFT (or fixed order): its own ON only
61: mov qword ptr [rsp + 24], rdx
    mov rsi, qword ptr [rsp + 16]
    call add_terms
    mov qword ptr [rsp + 16], rax
    cmp qword ptr [rsp + 24], 0
    jne 6b
    # an inner join's ON is a WHERE term
    mov edi, E_SIZE
    call _sql_alloc
    mov qword ptr [rax + E_OP], OP_AND
    mov r9, qword ptr [rbx + SL_WHERE]
    mov rcx, qword ptr [rsp + 8]
    mov r10, qword ptr [rcx + SR_ON]
    mov qword ptr [rax + E_R], r10
    mov qword ptr [rax + E_L], r9
    test r9, r9
    jnz 62f
    mov rax, r10
62: mov qword ptr [rbx + SL_WHERE], rax
    mov qword ptr [rcx + SR_ON], 0
    jmp 6b
7:  mov rax, qword ptr [rsp + 16]
    STQ rax, SQT_PL_TERMS, r11
    mov rdi, rbx
    call ob_setup
    # two passes, as SQLite: the row estimate, then with sorting costs
    SQLT r11
    mov qword ptr [r11 + SQT_PL_NROWEST], 0
    call solve
    test rax, rax
    jz 99f
    SQLT r11
    cmp qword ptr [r11 + SQT_PL_NOB], 0
    je 8f
    mov r9, qword ptr [rax + PA_NROW]
    inc r9
    STQ r9, SQT_PL_NROWEST, r11
    call solve
    test rax, rax
    jz 99f
8:  mov rdi, rax
    call apply
99: LEAVE

# LIST* add_terms(exprs, list, owner)
#   rbx exprs (x19), r12 list (x20), r13 owner (x21), r14 i (x22),
#   r15 expr (x23); [rsp] TM* (x24)
add_terms:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    test rbx, rbx
    jz 9f
    xor r14d, r14d
1:  cmp r14, qword ptr [rbx + L_N]
    jae 9f
    mov r10, qword ptr [rbx + L_DATA]
    mov r15, qword ptr [r10 + r14 * 8]
    inc r14
    mov edi, TM_SIZE
    call _sql_alloc
    mov qword ptr [rsp], rax
    mov qword ptr [rax + TM_EXPR], r15
    mov qword ptr [rax + TM_OWNER], r13
    mov rdi, r15
    call expr_mask
    test r13, r13                   # an outer join's ON needs its table
    jz 2f
    cmp r13, -1
    je 2f
    mov rcx, qword ptr [r13 + SR_LEVEL]
    xor edx, edx
    bts rdx, rcx
    or rax, rdx
2:  mov rcx, qword ptr [rsp]
    mov qword ptr [rcx + TM_MASK], rax
    mov rdi, r15
    call eq_k
    mov rcx, qword ptr [rsp]
    mov qword ptr [rcx + TM_EQK], rax
    mov rdi, r12
    mov rsi, rcx
    call _list_push
    mov r12, rax
    jmp 1b
9:  mov rax, r12
    LEAVE

# int eq_k(expr) — `col = x` / `col IS x`: 10 for a small integer, else 20
#   rbx expr, r12 left side is a column, r13 result
eq_k:
    ENTER
    mov rbx, rdi
    mov rax, qword ptr [rbx + E_OP]
    cmp rax, OP_EQ
    je 1f
    cmp rax, OP_IS
    jne 8f
    test qword ptr [rbx + E_FLAGS], EF_NOT
    jnz 8f
1:  mov rdi, qword ptr [rbx + E_L]  # a column of this core on either side
    call is_core_col
    mov r12, rax
    mov rdi, qword ptr [rbx + E_R]
    call is_core_col
    or rax, r12
    jz 8f
    mov r13d, 20
    mov rdi, qword ptr [rbx + E_R]  # the other side (commuted when the
    test r12, r12                   # column is on the right)
    jnz 3f
    mov rdi, qword ptr [rbx + E_L]
3:  call small_int
    test rax, rax
    jz 4f
    mov r13d, 10
4:  mov rax, r13
    LEAVE
8:  xor eax, eax
    LEAVE

# bool is_core_col(node) — leaf (r9)
is_core_col:
    test rdi, rdi
    jz 8f
    cmp qword ptr [rdi + E_OP], OP_COL
    jne 8f
    mov r9, qword ptr [rdi + E_V]
    mov r9, qword ptr [r9 + SR_SEL]
    SQLT rax
    cmp r9, qword ptr [rax + SQT_PL_SEL]
    jne 8f
    mov eax, 1
    ret
8:  xor eax, eax
    ret

# bool small_int(node) — leaf (r9, r11): an integer literal in -1..1
small_int:
    xor r11d, r11d
    mov r9, qword ptr [rdi + E_OP]
    cmp r9, OP_NEG
    jne 1f
    mov rdi, qword ptr [rdi + E_L]
    test rdi, rdi
    jz 8f
    mov r11d, 1
    mov r9, qword ptr [rdi + E_OP]
1:  cmp r9, OP_LIT
    jne 8f
    cmp qword ptr [rdi + E_V], V_INT
    jne 8f
    mov r9, qword ptr [rdi + E_V + 8]
    test r11, r11
    jz 2f
    neg r9
2:  inc r9
    cmp r9, 2
    ja 8f
    mov eax, 1
    ret
8:  xor eax, eax
    ret

# --------------------------------------------------------------------------
#  LEFT JOIN simplification (sqlite3ExprImpliesNonNullRow)
# --------------------------------------------------------------------------

# bool inn_top(expr, src)
#   rbx expr, r12 src
inn_top:
    ENTER
    mov rbx, rdi
    mov r12, rsi
1:  test rbx, rbx
    jz 8f
    mov rax, qword ptr [rbx + E_OP]
    cmp rax, OP_COLLATE
    jne 2f
    mov rbx, qword ptr [rbx + E_L]
    jmp 1b
2:  cmp rax, OP_ISNULL
    jne 3f
    test qword ptr [rbx + E_FLAGS], EF_NOT
    jz 5f
    mov rbx, qword ptr [rbx + E_L]  # x NOTNULL: x
    jmp 5f
3:  cmp rax, OP_AND
    jne 5f
    mov rdi, qword ptr [rbx + E_L]
    mov rsi, r12
    call inn_top
    test rax, rax
    jnz 9f
    mov rbx, qword ptr [rbx + E_R]
    jmp 1b
5:  mov rdi, rbx
    mov rsi, r12
    call inn_walk
    jmp 9f
8:  xor eax, eax
9:  LEAVE

# bool inn_walk(expr, src) — a column of src that makes expr NULL / false
#   rbx expr, r12 src, r13 list, r14 i
inn_walk:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    test rbx, rbx
    jz 8f
    mov rax, qword ptr [rbx + E_OP]
    cmp rax, OP_COL
    jne 1f
    xor eax, eax
    cmp qword ptr [rbx + E_V], r12
    sete al
    jmp 9f
1:  cmp rax, OP_IS
    je 8f
    cmp rax, OP_ISNULL
    je 8f
    cmp rax, OP_VECTOR
    je 8f
    cmp rax, OP_FUNC
    je 8f
    cmp rax, OP_CASE
    je 8f
    cmp rax, OP_LIKE
    je 8f
    cmp rax, OP_MATCH
    je 8f
    cmp rax, OP_AGG
    je 8f
    cmp rax, OP_WIN
    je 8f
    cmp rax, OP_INSEL
    je 8f
    cmp rax, OP_SUBQ
    je 8f
    cmp rax, OP_EXISTS
    je 8f
    cmp rax, OP_LIT
    je 8f
    cmp rax, OP_PARAM
    je 8f
    cmp rax, OP_AND
    je 2f
    cmp rax, OP_OR
    je 2f
    cmp rax, OP_BETWEEN
    je 3f
    cmp rax, OP_INLIST
    jne 4f
    mov r10, qword ptr [rbx + E_LIST]
    test r10, r10
    jz 8f
    cmp qword ptr [r10 + L_N], 0
    je 8f
3:  mov rdi, qword ptr [rbx + E_L]
    mov rsi, r12
    call inn_walk
    jmp 9f
2:  mov rdi, qword ptr [rbx + E_L]  # both sides
    mov rsi, r12
    call inn_walk
    test rax, rax
    jz 9f
    mov rdi, qword ptr [rbx + E_R]
    mov rsi, r12
    call inn_walk
    jmp 9f
4:  mov rdi, qword ptr [rbx + E_L]  # any operand
    mov rsi, r12
    call inn_walk
    test rax, rax
    jnz 9f
    mov rdi, qword ptr [rbx + E_R]
    mov rsi, r12
    call inn_walk
    test rax, rax
    jnz 9f
    mov rdi, qword ptr [rbx + E_X]
    mov rsi, r12
    call inn_walk
    test rax, rax
    jnz 9f
    mov r13, qword ptr [rbx + E_LIST]
    test r13, r13
    jz 8f
    xor r14d, r14d
5:  cmp r14, qword ptr [r13 + L_N]
    jae 8f
    mov r10, qword ptr [r13 + L_DATA]
    mov rdi, qword ptr [r10 + r14 * 8]
    inc r14
    mov rsi, r12
    call inn_walk
    test rax, rax
    jz 5b
    jmp 9f
8:  xor eax, eax
9:  LEAVE

# --------------------------------------------------------------------------
#  term analysis
# --------------------------------------------------------------------------

# LIST* conjuncts(expr, list) — the AND-ed terms of expr appended
#   rbx expr, r12 list
conjuncts:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    test rbx, rbx
    jz 9f
    cmp qword ptr [rbx + E_OP], OP_AND
    jne 5f
    mov rdi, qword ptr [rbx + E_L]
    mov rsi, r12
    call conjuncts
    mov rsi, rax
    mov rdi, qword ptr [rbx + E_R]
    call conjuncts
    mov r12, rax
    jmp 9f
5:  mov rdi, r12
    mov rsi, rbx
    call _list_push
    mov r12, rax
9:  mov rax, r12
    LEAVE

# mask expr_mask(expr) — the sources of the core the expression refers to
# (a correlated subquery or an aggregate: all of them)
#   rbx expr, r12 mask, r13 list, r14 i
expr_mask:
    ENTER
    mov rbx, rdi
    xor r12d, r12d
    test rbx, rbx
    jz 9f
    mov rax, qword ptr [rbx + E_OP]
    cmp rax, OP_COL
    jne 2f
    mov r10, qword ptr [rbx + E_V]
    mov r11, qword ptr [r10 + SR_SEL]
    SQLT rax
    cmp r11, qword ptr [rax + SQT_PL_SEL]
    jne 9f
    mov rcx, qword ptr [r10 + SR_LEVEL]
    bts r12, rcx
    jmp 9f
2:  cmp rax, OP_LIT
    je 9f
    cmp rax, OP_PARAM
    je 9f
    cmp rax, OP_AGG
    je 7f
    cmp rax, OP_WIN
    je 7f
    cmp rax, OP_BOUNDCOL
    je 7f
    cmp rax, OP_SUBQ
    je 3f
    cmp rax, OP_EXISTS
    je 3f
    cmp rax, OP_INSEL
    jne 4f
    mov rdi, qword ptr [rbx + E_L]
    call expr_mask
    mov r12, rax
3:  mov r10, qword ptr [rbx + E_AUX]
    test qword ptr [r10 + SL_FLAGS], SLF_CORREL
    jnz 7f
    jmp 9f
4:  mov rdi, qword ptr [rbx + E_L]
    call expr_mask
    or r12, rax
    cmp qword ptr [rbx + E_OP], OP_FUNC
    je 41f
    mov rdi, qword ptr [rbx + E_R]
    call expr_mask
    or r12, rax
41: mov rdi, qword ptr [rbx + E_X]
    call expr_mask
    or r12, rax
    mov r13, qword ptr [rbx + E_LIST]
    test r13, r13
    jz 9f
    xor r14d, r14d
5:  cmp r14, qword ptr [r13 + L_N]
    jae 9f
    mov r10, qword ptr [r13 + L_DATA]
    mov rdi, qword ptr [r10 + r14 * 8]
    inc r14
    call expr_mask
    or r12, rax
    jmp 5b
7:  LDQ r12, SQT_PL_ALL
9:  mov rax, r12
    LEAVE

# bool avail(expr, mask) — computable with the sources in mask positioned
#   rbx mask
avail:
    ENTER
    mov rbx, rsi
    call expr_mask
    mov rcx, rbx
    not rcx
    xor edx, edx
    test rax, rcx
    sete dl
    mov rax, rdx
    LEAVE

# bool usable(tm, src) — leaf (r9): may an index on src use the term
usable:
    mov r9, qword ptr [rdi + TM_OWNER]
    cmp r9, rsi
    je 7f
    test r9, r9
    jnz 8f
    SQLT rax
    cmp qword ptr [rax + SQT_PL_FIXED], 0
    jne 8f
    test qword ptr [rsi + SR_JOIN], JT_LEFT
    jnz 8f
7:  mov eax, 1
    ret
8:  xor eax, eax
    ret

# (op, colnode, other) match_term(expr, src, mask) — a comparison between a
# column of src and something available; op 0 = not usable. The op is
# turned around when the column is on the right. → rax, rdx, rcx
#   rbx expr (x19), r12 src (x20), r13 mask (x21), r14 op (x22),
#   r15 left (x23); [rsp] right (x24)
match_term:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, qword ptr [rbx + E_OP]
    cmp r14, OP_EQ
    je 1f
    cmp r14, OP_LT
    jb 8f
    cmp r14, OP_GE
    ja 8f
1:  mov r15, qword ptr [rbx + E_L]
    mov rax, qword ptr [rbx + E_R]
    mov qword ptr [rsp], rax
    mov rdi, r15
    mov rsi, r12
    call is_src_col
    test rax, rax
    jz 2f
    mov rdi, qword ptr [rsp]
    mov rsi, r13
    call avail
    test rax, rax
    jz 2f
    mov rax, r14
    mov rdx, r15
    mov rcx, qword ptr [rsp]
    LEAVE
2:  mov rdi, qword ptr [rsp]
    mov rsi, r12
    call is_src_col
    test rax, rax
    jz 8f
    mov rdi, r15
    mov rsi, r13
    call avail
    test rax, rax
    jz 8f
    mov rax, r14                    # a < col  ≡  col > a
    cmp r14, OP_LT
    jne 3f
    mov eax, OP_GT
3:  cmp r14, OP_LE
    jne 4f
    mov eax, OP_GE
4:  cmp r14, OP_GT
    jne 5f
    mov eax, OP_LT
5:  cmp r14, OP_GE
    jne 6f
    mov eax, OP_LE
6:  mov rdx, qword ptr [rsp]
    mov rcx, r15
    LEAVE
8:  xor eax, eax
    LEAVE

# bool is_src_col(node, src) — leaf
is_src_col:
    cmp qword ptr [rdi + E_OP], OP_COL
    jne 8f
    cmp qword ptr [rdi + E_V], rsi
    jne 8f
    mov eax, 1
    ret
8:  xor eax, eax
    ret

# int node_col(colnode, src) — leaf (r9): the column; the rowid (and its
# alias) -1
node_col:
    mov rax, qword ptr [rdi + E_V + 8]
    cmp qword ptr [rsi + SR_KIND], SK_TABLE
    jne 1f
    mov r9, qword ptr [rsi + SR_TAB]
    cmp rax, qword ptr [r9 + TB_IPK]
    jne 1f
    mov rax, -1
1:  ret

# bool aff_ok(colnode, other, idx_aff) — SQLite's sqlite3IndexAffinityOk
#   rbx idx_aff
aff_ok:
    ENTER
    mov rbx, rdx
    call _sql_cmp_aff
    cmp rax, AFF_TEXT
    jb 7f
    jne 2f
    xor eax, eax
    cmp rbx, AFF_TEXT
    sete al
    LEAVE
2:  xor eax, eax
    cmp rbx, AFF_NUMERIC
    setae al
    LEAVE
7:  mov eax, 1
    LEAVE

# fn norm_coll(fn) — leaf (r9): BINARY as 0
norm_coll:
    LA r9, _coll_binary
    xor eax, eax
    cmp rdi, r9
    cmovne rax, rdi
    ret

# pair* mk_pair(colnode, other, tm)
#   rbx colnode, r12 other, r13 tm
mk_pair:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov edi, 24
    call _sql_alloc
    mov qword ptr [rax], rbx
    mov qword ptr [rax + 8], r12
    mov qword ptr [rax + 16], r13
    LEAVE

# aff src_aff(src, col) — leaf; -1 = the rowid (INTEGER)
src_aff:
    test rsi, rsi
    js 1f
    imul rsi, rsi, CO_SIZE
    add rsi, qword ptr [rdi + SR_COLS]
    mov rax, qword ptr [rsi + CO_AFF]
    ret
1:  mov eax, AFF_INTEGER
    ret

# pair* | 0 find_eq(src, col, idx_aff, idx_coll, mask, check) — col = x
# (check = 0: any affinity / collation)
#   rbx src (x19), r12 col (x20), r13 idx_aff (x21), r14 idx_coll (x22),
#   r15 mask (x23); [rsp] check, [rsp+8] i (x24), [rsp+16] TM* (x25),
#   [rsp+24] colnode (x26), [rsp+32] other (x27), [rsp+40] coll (x28)
find_eq:
    ENTER 48
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    mov qword ptr [rsp], r9
    mov qword ptr [rsp + 8], 0
1:  LDQ r9, SQT_PL_TERMS
    test r9, r9
    jz 8f
    mov rax, qword ptr [rsp + 8]
    cmp rax, qword ptr [r9 + L_N]
    jae 8f
    mov r10, qword ptr [r9 + L_DATA]
    mov rdi, qword ptr [r10 + rax * 8] # TM*
    mov qword ptr [rsp + 16], rdi
    inc qword ptr [rsp + 8]
    mov rsi, rbx
    call usable
    test rax, rax
    jz 1b
    mov rdi, qword ptr [rsp + 16]
    mov rdi, qword ptr [rdi + TM_EXPR]
    mov rsi, rbx
    mov rdx, r15
    call match_term
    cmp rax, OP_EQ
    jne 1b
    mov qword ptr [rsp + 24], rdx
    mov qword ptr [rsp + 32], rcx
    mov rdi, rdx
    mov rsi, rbx
    call node_col
    cmp rax, r12
    jne 1b
    cmp qword ptr [rsp], 0
    je 2f
    mov rdi, qword ptr [rsp + 24]
    mov rsi, qword ptr [rsp + 32]
    mov rdx, r13
    call aff_ok
    test rax, rax
    jz 1b
    test r12, r12                   # the rowid: no collation
    js 2f
    mov rdi, qword ptr [rsp + 24]
    mov rsi, qword ptr [rsp + 32]
    call _sql_cmp_coll
    mov rdi, rax
    call norm_coll
    mov qword ptr [rsp + 40], rax
    mov rdi, r14
    call norm_coll
    cmp rax, qword ptr [rsp + 40]
    jne 1b
2:  mov rdi, qword ptr [rsp + 24]
    mov rsi, qword ptr [rsp + 32]
    mov rdx, qword ptr [rsp + 16]
    call mk_pair
    LEAVE
8:  xor eax, eax
    LEAVE

# (pair*, nIn) | 0 find_in(src, col, idx_coll, mask) — col IN (list) /
# col IN (SELECT one column) whose right side is available; nIn: the list's
# LogEst size, 46 (25 rows) for a subquery. → rax, rdx
#   rbx src (x19), r12 col (x20), r13 idx_coll (x21), r14 mask (x22),
#   r15 i (x23); [rsp] TM* (x24), [rsp+8] expr (x25), [rsp+16] x26
find_in:
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    xor r15d, r15d
1:  LDQ r9, SQT_PL_TERMS
    test r9, r9
    jz 8f
    cmp r15, qword ptr [r9 + L_N]
    jae 8f
    mov r10, qword ptr [r9 + L_DATA]
    mov rdi, qword ptr [r10 + r15 * 8] # TM*
    mov qword ptr [rsp], rdi
    inc r15
    mov rsi, rbx
    call usable
    test rax, rax
    jz 1b
    mov rax, qword ptr [rsp]
    mov rax, qword ptr [rax + TM_EXPR]
    mov qword ptr [rsp + 8], rax
    mov r9, qword ptr [rax + E_OP]
    cmp r9, OP_INLIST
    je 2f
    cmp r9, OP_INSEL
    jne 1b
2:  test qword ptr [rax + E_FLAGS], EF_NOT
    jnz 1b
    mov rdi, qword ptr [rax + E_L]
    mov rsi, rbx
    call is_src_col
    test rax, rax
    jz 1b
    mov rax, qword ptr [rsp + 8]
    mov rdi, qword ptr [rax + E_L]
    mov rsi, rbx
    call node_col
    cmp rax, r12
    jne 1b
    mov r9, qword ptr [rsp]         # the rest available
    mov r9, qword ptr [r9 + TM_MASK]
    mov r10, qword ptr [rbx + SR_LEVEL]
    btr r9, r10
    mov r11, r14
    not r11
    test r9, r11
    jnz 1b
    test r12, r12                   # an index column: its collation
    js 3f
    mov rax, qword ptr [rsp + 8]
    mov rdi, qword ptr [rax + E_L]
    call _sql_expr_coll
    mov rdi, rax
    call norm_coll
    mov qword ptr [rsp + 16], rax
    mov rdi, r13
    call norm_coll
    cmp rax, qword ptr [rsp + 16]
    jne 1b
3:  mov rax, qword ptr [rsp + 8]
    mov qword ptr [rsp + 16], 46
    cmp qword ptr [rax + E_OP], OP_INSEL
    je 4f
    mov r9, qword ptr [rax + E_LIST]
    mov rdi, qword ptr [r9 + L_N]
    test rdi, rdi
    jz 1b
    call log_est
    mov qword ptr [rsp + 16], rax
4:  mov rax, qword ptr [rsp + 8]
    mov rdi, qword ptr [rax + E_L]
    xor esi, esi
    mov rdx, qword ptr [rsp]
    call mk_pair
    mov rdx, qword ptr [rsp + 16]
    LEAVE
8:  xor eax, eax
    LEAVE

# int find_range(src, col, idx_aff, idx_coll, mask, out*) — bounds found
# (0..2); out: [lo pair, hi pair, flags]
#   rbx src (x19), r12 col (x20), r13 idx_aff (x21), r14 idx_coll (x22),
#   r15 mask (x23); [rsp] op, [rsp+8] BETWEEN expr, [rsp+16] i (x24),
#   [rsp+24] TM* (x25), [rsp+32] colnode (x26), [rsp+40] other (x27),
#   [rsp+48] out (x28)
find_range:
    ENTER 64
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    mov qword ptr [rsp + 48], r9
    mov qword ptr [r9], 0
    mov qword ptr [r9 + 8], 0
    mov qword ptr [r9 + 16], 0
    mov qword ptr [rsp + 16], 0
1:  LDQ r9, SQT_PL_TERMS
    test r9, r9
    jz 80f
    mov rax, qword ptr [rsp + 16]
    cmp rax, qword ptr [r9 + L_N]
    jae 80f
    mov r10, qword ptr [r9 + L_DATA]
    mov rdi, qword ptr [r10 + rax * 8]
    mov qword ptr [rsp + 24], rdi
    inc qword ptr [rsp + 16]
    mov rsi, rbx
    call usable
    test rax, rax
    jz 1b
    mov rdi, qword ptr [rsp + 24]
    mov rdi, qword ptr [rdi + TM_EXPR]
    cmp qword ptr [rdi + E_OP], OP_BETWEEN
    je 20f
    mov rsi, rbx
    mov rdx, r15
    call match_term
    cmp rax, OP_LT
    jb 1b
    mov qword ptr [rsp], rax        # op
    mov qword ptr [rsp + 32], rdx
    mov qword ptr [rsp + 40], rcx
    mov rdi, rdx
    mov rsi, rbx
    call node_col
    cmp rax, r12
    jne 1b
    mov rdi, qword ptr [rsp + 32]
    mov rsi, qword ptr [rsp + 40]
    mov rdx, r13
    call aff_ok
    test rax, rax
    jz 1b
    test r12, r12
    js 11f
    mov rdi, qword ptr [rsp + 32]
    mov rsi, qword ptr [rsp + 40]
    mov rdx, r14
    call coll_chk
    test rax, rax
    jz 1b
11: mov rdi, qword ptr [rsp + 32]
    mov rsi, qword ptr [rsp + 40]
    mov rdx, qword ptr [rsp + 24]
    call mk_pair
    mov r9, qword ptr [rsp]
    mov r8, qword ptr [rsp + 48]
    cmp r9, OP_GT                   # > / >=: the lower bound
    jb 12f
    cmp qword ptr [r8], 0
    jne 1b                          # the first one found wins
    mov qword ptr [r8], rax
    cmp r9, OP_GE
    jne 1b
    or qword ptr [r8 + 16], PF_LO_INCL
    jmp 1b
12: cmp qword ptr [r8 + 8], 0
    jne 1b
    mov qword ptr [r8 + 8], rax
    cmp r9, OP_LE
    jne 1b
    or qword ptr [r8 + 16], PF_HI_INCL
    jmp 1b
20: # col BETWEEN a AND b
    test qword ptr [rdi + E_FLAGS], EF_NOT
    jnz 1b
    mov qword ptr [rsp + 8], rdi
    mov rdi, qword ptr [rdi + E_L]
    mov rsi, rbx
    call is_src_col
    test rax, rax
    jz 1b
    mov r9, qword ptr [rsp + 8]
    mov rdi, qword ptr [r9 + E_L]
    mov rsi, rbx
    call node_col
    cmp rax, r12
    jne 1b
    mov r9, qword ptr [rsp + 8]
    mov rdi, qword ptr [r9 + E_R]
    mov rsi, r15
    call avail
    test rax, rax
    jz 1b
    mov r9, qword ptr [rsp + 8]
    mov rdi, qword ptr [r9 + E_X]
    mov rsi, r15
    call avail
    test rax, rax
    jz 1b
    mov r9, qword ptr [rsp + 8]
    mov rax, qword ptr [r9 + E_L]
    mov qword ptr [rsp + 32], rax
    mov rax, qword ptr [r9 + E_R]
    mov qword ptr [rsp + 40], rax
    mov rdi, qword ptr [rsp + 32]
    mov rsi, qword ptr [rsp + 40]
    mov rdx, r13
    call aff_ok
    test rax, rax
    jz 1b
    test r12, r12
    js 21f
    mov rdi, qword ptr [rsp + 32]
    mov rsi, qword ptr [rsp + 40]
    mov rdx, r14
    call coll_chk
    test rax, rax
    jz 1b
21: mov r9, qword ptr [rsp + 8]
    mov rax, qword ptr [r9 + E_X]
    mov qword ptr [rsp + 40], rax
    mov rdi, qword ptr [rsp + 32]
    mov rsi, qword ptr [rsp + 40]
    mov rdx, r13
    call aff_ok
    test rax, rax
    jz 1b
    test r12, r12
    js 22f
    mov rdi, qword ptr [rsp + 32]
    mov rsi, qword ptr [rsp + 40]
    mov rdx, r14
    call coll_chk
    test rax, rax
    jz 1b
22: mov r8, qword ptr [rsp + 48]
    cmp qword ptr [r8], 0
    jne 23f
    mov r9, qword ptr [rsp + 8]
    mov rsi, qword ptr [r9 + E_R]
    mov rdi, qword ptr [rsp + 32]
    mov rdx, qword ptr [rsp + 24]
    call mk_pair
    mov r8, qword ptr [rsp + 48]
    mov qword ptr [r8], rax
    or qword ptr [r8 + 16], PF_LO_INCL
23: mov r8, qword ptr [rsp + 48]
    cmp qword ptr [r8 + 8], 0
    jne 1b
    mov r9, qword ptr [rsp + 8]
    mov rsi, qword ptr [r9 + E_X]
    mov rdi, qword ptr [rsp + 32]
    mov rdx, qword ptr [rsp + 24]
    call mk_pair
    mov r8, qword ptr [rsp + 48]
    mov qword ptr [r8 + 8], rax
    or qword ptr [r8 + 16], PF_HI_INCL
    jmp 1b
80: xor eax, eax
    mov r8, qword ptr [rsp + 48]
    cmp qword ptr [r8], 0
    je 81f
    inc rax
81: cmp qword ptr [r8 + 8], 0
    je 82f
    inc rax
82: LEAVE

# bool coll_chk(colnode, other, idx_coll) — find_range's: the comparison
# collates as the index column (arm: reads find_range's x26, x27, x22)
#   rbx idx_coll, r12 the comparison's collation
coll_chk:
    ENTER
    mov rbx, rdx
    call _sql_cmp_coll
    mov rdi, rax
    call norm_coll
    mov r12, rax
    mov rdi, rbx
    call norm_coll
    xor ecx, ecx
    cmp rax, r12
    sete cl
    mov rax, rcx
    LEAVE

# --------------------------------------------------------------------------
#  LogEst arithmetic
# --------------------------------------------------------------------------

# int log_add(a, b) — leaf (r9, r10); sqlite3LogEstAdd (arm: `lea`)
log_add:
    mov rax, rdi
    cmp rdi, rsi
    jge 1f
    mov rax, rsi
    mov rsi, rdi
1:  mov r9, rax
    sub r9, rsi
    cmp r9, 49
    jg 9f
    cmp r9, 31
    jle 2f
    inc rax
    ret
2:  LA r10, l_leatab
    movzx r9d, byte ptr [r10 + r9]
    add rax, r9
9:  ret

# int estlog(n) — n <= 10 ? 0 : LogEst(n) - 33 (r9, r10)
estlog:
    cmp rdi, 10
    jle 8f
    sub rsp, 8
    call log_est
    add rsp, 8
    sub rax, 33
    ret
8:  xor eax, eax
    ret

SECTION_CONST
l_leatab: .byte 10, 10, 9, 9, 8, 8, 7, 7, 7, 6, 6, 6, 5, 5, 5, 4, 4, 4, 4
          .byte 3, 3, 3, 3, 3, 3, 2, 2, 2, 2, 2, 2, 2
l_rowest: .byte 33, 32, 30, 28, 26
SECTION_TEXT

# --------------------------------------------------------------------------
#  the order the plan may provide: ORDER BY, else GROUP BY, else DISTINCT
# --------------------------------------------------------------------------

# void ob_setup(sel)
#   rbx sel (x19), r12 term list (x20), r13 kind (x21), r14 wctrl (x22),
#   r15 n (x23); [rsp] OB array (x24), [rsp+8] i / ORDER BY list (x25),
#   [rsp+16] expr / identical so far (x26), [rsp+24] OB entry / j (x27)
ob_setup:
    ENTER 32
    mov rbx, rdi
    xor eax, eax
    STQ rax, SQT_PL_NOB, r10
    STQ rax, SQT_PL_WCTRL, r10
    STQ rax, SQT_PL_OB, r10
    STQ rax, SQT_PL_OBGRP, r10
    mov rax, qword ptr [rbx + SL_FLAGS]
    and rax, SLF_DISTINCT
    STQ rax, SQT_PL_DISTINCT, r10
    mov rax, qword ptr [rbx + SL_NCOL]
    add rax, 59
    mov ecx, 30
    xor edx, edx
    div rcx
    mov rdi, rax
    call log_est
    STQ rax, SQT_PL_NCOL, r11
    mov rax, qword ptr [rbx + SL_FLAGS]
    test rax, SLF_AGG
    jnz 0f
    test rax, SLF_WINDOW
    jz 1f
    mov rdi, rbx
    call ob_window
    jmp 99f
0:  mov r12, qword ptr [rbx + SL_GROUP]
    xor r13d, r13d                  # kind: expressions
    mov r14d, W_GROUPBY
    jmp 3f
1:  mov r12, qword ptr [rbx + SL_ORDER]
    test r12, r12
    jz 2f
    cmp qword ptr [r12 + L_N], 0
    je 2f
    test qword ptr [rbx + SL_SORT], RUN_NOORDER # run flags while running
    jnz 2f
    mov r13d, 1                     # ORDER BY terms
    xor r14d, r14d
    jmp 3f
2:  test rax, SLF_DISTINCT
    jz 99f
    mov r12, qword ptr [rbx + SL_COLS]
    mov r13d, 2                     # result columns
    mov r14d, W_DISTINCTBY
3:  test r12, r12
    jz 99f
    mov r15, qword ptr [r12 + L_N]
    test r15, r15
    jz 99f
    cmp r15, 63
    jae 99f
    imul rdi, r15, OB_SIZE
    call _sql_alloc
    mov qword ptr [rsp], rax
    mov qword ptr [rsp + 8], 0
4:  mov rax, qword ptr [rsp + 8]
    cmp rax, r15
    jae 9f
    mov r10, qword ptr [r12 + L_DATA]
    mov rcx, qword ptr [r10 + rax * 8]
    imul rdx, rax, OB_SIZE
    add rdx, qword ptr [rsp]
    mov qword ptr [rsp + 24], rdx
    cmp r13, 1
    je 41f
    test r13, r13
    jz 43f
    mov rcx, qword ptr [rcx + RC_EXPR]
    jmp 43f
41: mov r9, qword ptr [rcx + OT_FLAGS]
    mov r10, r9
    and r10, OTF_DESC
    mov qword ptr [rdx + OB_DESC], r10
    mov r11d, OTF_NULLSLAST
    test r10, r10
    jz 42f
    mov r11d, OTF_NULLSFIRST
42: and r11, r9
    mov qword ptr [rdx + OB_BIG], r11
    mov r9, qword ptr [rcx + OT_COL]
    mov rcx, qword ptr [rcx + OT_EXPR]
    test r9, r9
    js 43f
    mov r10, qword ptr [rbx + SL_COLS]
    mov r10, qword ptr [r10 + L_DATA]
    mov r10, qword ptr [r10 + r9 * 8]
    mov rcx, qword ptr [r10 + RC_EXPR]
43: mov rdi, rcx
    mov rsi, rdx
    call ob_fill
    inc qword ptr [rsp + 8]
    jmp 4b
9:  mov rax, qword ptr [rsp]
    STQ rax, SQT_PL_OB, r11
    STQ r15, SQT_PL_NOB, r11
    STQ r14, SQT_PL_WCTRL, r11
    cmp r14, W_GROUPBY
    jne 99f
    # GROUP BY with an ORDER BY of as many terms: the GROUP BY takes its
    # ASC / DESC; the same terms: the grouping order may serve both
    mov rax, qword ptr [rbx + SL_ORDER]
    test rax, rax
    jz 99f
    mov qword ptr [rsp + 8], rax
    cmp qword ptr [rax + L_N], r15
    jne 99f
    test qword ptr [rbx + SL_SORT], RUN_NOORDER
    jnz 99f
    mov qword ptr [rsp + 16], 1     # identical so far
    mov qword ptr [rsp + 24], 0
91: mov rax, qword ptr [rsp + 24]
    cmp rax, r15
    jae 98f
    mov r10, qword ptr [rsp + 8]
    mov r10, qword ptr [r10 + L_DATA]
    mov r10, qword ptr [r10 + rax * 8] # OT*
    mov r11, qword ptr [r10 + OT_FLAGS]
    mov rcx, r11
    and rcx, OTF_DESC
    imul rdx, rax, OB_SIZE
    add rdx, qword ptr [rsp]
    mov qword ptr [rdx + OB_DESC], rcx
    test r11, (OTF_NULLSFIRST | OTF_NULLSLAST)
    jz 911f
    mov qword ptr [rsp + 16], 0
911: mov r9, qword ptr [r10 + OT_COL]
    mov rdi, qword ptr [r10 + OT_EXPR]
    test r9, r9
    js 92f
    mov r10, qword ptr [rbx + SL_COLS]
    mov r10, qword ptr [r10 + L_DATA]
    mov r10, qword ptr [r10 + r9 * 8]
    mov rdi, qword ptr [r10 + RC_EXPR]
92: mov r10, qword ptr [r12 + L_DATA]
    mov rsi, qword ptr [r10 + rax * 8]
    call same_col
    and qword ptr [rsp + 16], rax
    inc qword ptr [rsp + 24]
    jmp 91b
98: mov rax, qword ptr [rsp + 16]
    STQ rax, SQT_PL_OBGRP, r11
99: LEAVE

# void ob_window(sel) — the order the last window sorts its rows in (its
# PARTITION BY, then its ORDER BY), as SQLite's rewrite does
#   rbx sel (x19), r12 WDEF (x20), r13 partition terms (x21), r14 order
#   terms (x22), r15 n (x23); [rsp] OB array (x24), [rsp+8] i (x25)
ob_window:
    ENTER 16
    mov rbx, rdi
    mov r9, qword ptr [rbx + SL_WINS]
    test r9, r9
    jz 9f
    mov r10, qword ptr [r9 + L_N]
    test r10, r10
    jz 9f
    dec r10
    mov r11, qword ptr [r9 + L_DATA]
    mov r11, qword ptr [r11 + r10 * 8]
    mov r12, qword ptr [r11 + WN_DEF]
    xor r13d, r13d                  # partition terms
    mov r9, qword ptr [r12 + WD_PART]
    test r9, r9
    jz 1f
    mov r13, qword ptr [r9 + L_N]
1:  xor r14d, r14d
    mov r9, qword ptr [r12 + WD_ORDER]
    test r9, r9
    jz 2f
    mov r14, qword ptr [r9 + L_N]
2:  lea r15, [r13 + r14]
    test r15, r15
    jz 9f
    cmp r15, 63
    jae 9f
    imul rdi, r15, OB_SIZE
    call _sql_alloc
    mov qword ptr [rsp], rax
    mov qword ptr [rsp + 8], 0
3:  mov rax, qword ptr [rsp + 8]
    cmp rax, r15
    jae 8f
    imul rsi, rax, OB_SIZE          # OB entry (x27)
    add rsi, qword ptr [rsp]
    cmp rax, r13
    jae 4f
    mov r9, qword ptr [r12 + WD_PART]
    mov r9, qword ptr [r9 + L_DATA]
    mov rdi, qword ptr [r9 + rax * 8]
    jmp 6f
4:  mov r9, qword ptr [r12 + WD_ORDER]
    mov r9, qword ptr [r9 + L_DATA]
    mov r10, rax
    sub r10, r13
    mov r10, qword ptr [r9 + r10 * 8]
    mov r9, qword ptr [r10 + OT_FLAGS]
    mov rdi, qword ptr [r10 + OT_EXPR]
    mov r10, r9
    and r10, OTF_DESC
    mov qword ptr [rsi + OB_DESC], r10
    mov r11d, OTF_NULLSLAST
    test r10, r10
    jz 5f
    mov r11d, OTF_NULLSFIRST
5:  and r11, r9
    mov qword ptr [rsi + OB_BIG], r11
6:  call ob_fill
    inc qword ptr [rsp + 8]
    jmp 3b
8:  mov rax, qword ptr [rsp]
    STQ rax, SQT_PL_OB, r11
    STQ r15, SQT_PL_NOB, r11
9:  LEAVE

# void ob_fill(expr, ob) — the OB entry's collation, expression, mask
#   rbx expr, r12 OB entry (arm: x27 of the caller)
ob_fill:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    call _sql_expr_coll
    mov rdi, rax
    call norm_coll
    mov qword ptr [r12 + OB_COLL], rax
1:  cmp qword ptr [rbx + E_OP], OP_COLLATE
    jne 2f
    mov rbx, qword ptr [rbx + E_L]
    jmp 1b
2:  mov qword ptr [r12 + OB_EXPR], rbx
    mov rdi, rbx
    call expr_mask
    mov qword ptr [r12 + OB_MASK], rax
    mov r9, qword ptr [rbx + E_OP]
    mov r10, qword ptr [rbx + E_FLAGS]
    and r10, EF_CONST
    mov r11d, 1
    cmp r9, OP_LIT
    cmove r10, r11
    cmp r9, OP_PARAM
    cmove r10, r11
    mov qword ptr [r12 + OB_CONST], r10
    LEAVE

# bool same_col(a, b) — leaf (r9): the same expression, or the same column
same_col:
    cmp rdi, rsi
    je 7f
    cmp qword ptr [rdi + E_OP], OP_COL
    jne 8f
    cmp qword ptr [rsi + E_OP], OP_COL
    jne 8f
    mov r9, qword ptr [rdi + E_V]
    cmp r9, qword ptr [rsi + E_V]
    jne 8f
    mov r9, qword ptr [rdi + E_V + 8]
    cmp r9, qword ptr [rsi + E_V + 8]
    jne 8f
7:  mov eax, 1
    ret
8:  xor eax, eax
    ret

# --------------------------------------------------------------------------
#  the path search (wherePathSolver)
# --------------------------------------------------------------------------

.equ SV_FROM, 0
.equ SV_TO, 8
.equ SV_NFROM, 16
.equ SV_NTO, 24
.equ SV_MX, 32
.equ SV_PASZ, 40
.equ SV_ILOOP, 48
.equ SV_MXI, 56
.equ SV_MXCOST, 64
.equ SV_MXUNS, 72
.equ SV_F, 80
.equ SV_I, 88
.equ SV_LIST, 96
.equ SV_LI, 104
.equ SV_REV, 112
.equ SV_SIZE, 128
.equ SV_X24, SV_SIZE                # isOrdered
.equ SV_X25, SV_SIZE + 8            # revMask
.equ SV_X26, SV_SIZE + 16           # rCost

# PATH* | 0 solve()
#   rbx pFrom (x19), r12 WL* (x20), r13 rUnsorted (x21), r14 nOut (x22),
#   r15 maskNew (x23); [rsp+SV_X24..X26] x24..x26. In the call-free stretch
#   18..45: rdx isOrdered, rcx rCost, r8 aTo (x27), rsi the slot (x28)
solve:
    ENTER (SV_SIZE + 32)
    LDQ r9, SQT_PL_N
    mov r10d, 1
    cmp r9, 1
    jbe 1f
    mov r10d, 5
    cmp r9, 2
    je 1f
    mov r10d, 10
1:  mov qword ptr [rsp + SV_MX], r10
    lea r11, [r9 * 8 + PA_LOOPS]
    mov qword ptr [rsp + SV_PASZ], r11
    mov rdi, r10
    imul rdi, r11
    call _sql_alloc
    mov qword ptr [rsp + SV_FROM], rax
    mov rdi, qword ptr [rsp + SV_MX]
    imul rdi, qword ptr [rsp + SV_PASZ]
    call _sql_alloc
    mov qword ptr [rsp + SV_TO], rax
    mov r9, qword ptr [rsp + SV_FROM]
    LDQ r10, SQT_PL_NOB
    neg r10                         # -1 when there are terms, else 0
    sbb r10, r10
    mov qword ptr [r9 + PA_ORD], r10
    mov qword ptr [rsp + SV_NFROM], 1
    mov qword ptr [rsp + SV_ILOOP], 0
10: mov r9, qword ptr [rsp + SV_ILOOP]
    SQLT r11
    cmp r9, qword ptr [r11 + SQT_PL_N]
    jae 80f
    mov qword ptr [rsp + SV_NTO], 0
    mov qword ptr [rsp + SV_F], 0
11: mov r9, qword ptr [rsp + SV_F]
    cmp r9, qword ptr [rsp + SV_NFROM]
    jae 70f
    mov rbx, r9
    imul rbx, qword ptr [rsp + SV_PASZ]
    add rbx, qword ptr [rsp + SV_FROM] # pFrom
    mov qword ptr [rsp + SV_I], 0
12: mov r9, qword ptr [rsp + SV_I]
    SQLT r11
    cmp r9, qword ptr [r11 + SQT_PL_N]
    jae 69f
    mov r10, qword ptr [rbx + PA_MASK]
    bt r10, r9
    jc 68f
    mov rdi, r9
    mov rsi, r10
    call allowed
    test rax, rax
    jz 68f
    LDQ r10, SQT_PL_SRCS
    mov r9, qword ptr [rsp + SV_I]
    mov rdi, qword ptr [r10 + r9 * 8]
    mov rsi, qword ptr [rbx + PA_MASK]
    call gen_loops
    mov qword ptr [rsp + SV_LIST], rax
    mov qword ptr [rsp + SV_LI], 0
13: mov r9, qword ptr [rsp + SV_LIST]
    test r9, r9
    jz 68f
    mov r10, qword ptr [rsp + SV_LI]
    cmp r10, qword ptr [r9 + L_N]
    jae 68f
    mov r11, qword ptr [r9 + L_DATA]
    mov r12, qword ptr [r11 + r10 * 8] # WL*
    inc r10
    mov qword ptr [rsp + SV_LI], r10
    test qword ptr [r12 + WL_F], WF_AUTO # no automatic index for < 3 outer rows
    jz 14f
    cmp qword ptr [rbx + PA_NROW], 3
    jl 13b
14: mov rsi, qword ptr [r12 + WL_RRUN]
    add rsi, qword ptr [rbx + PA_NROW]
    mov rdi, qword ptr [r12 + WL_RSETUP]
    call log_add
    mov rdi, rax
    mov rsi, qword ptr [rbx + PA_UNS]
    call log_add
    mov r13, rax                    # rUnsorted
    mov r14, qword ptr [rbx + PA_NROW]
    add r14, qword ptr [r12 + WL_NOUT] # nOut
    mov r9, qword ptr [rsp + SV_I]
    mov r15, qword ptr [rbx + PA_MASK]
    bts r15, r9                     # maskNew
    mov rax, qword ptr [rbx + PA_ORD]
    mov qword ptr [rsp + SV_X24], rax
    mov rax, qword ptr [rbx + PA_REV]
    mov qword ptr [rsp + SV_X25], rax
    cmp qword ptr [rsp + SV_X24], 0
    jge 15f
    mov qword ptr [rsp + SV_REV], 0
    lea rdi, [rbx + PA_LOOPS]
    mov rsi, qword ptr [rsp + SV_ILOOP]
    mov rdx, r12
    LDQ rcx, SQT_PL_WCTRL
    lea r8, [rsp + SV_REV]
    call path_order
    mov qword ptr [rsp + SV_X24], rax
    mov rax, qword ptr [rsp + SV_REV]
    mov qword ptr [rsp + SV_X25], rax
15: SQLT r11
    cmp qword ptr [r11 + SQT_PL_NROWEST], 0 # first pass: no sorting costs
    je 16f
    mov rdi, qword ptr [rsp + SV_X24]
    test rdi, rdi
    js 16f
    SQLT r11
    cmp rdi, qword ptr [r11 + SQT_PL_NOB]
    jge 16f
    call sort_cost
    mov rsi, rax
    mov rdi, r13
    call log_add
    add rax, 3                      # rCost
    mov qword ptr [rsp + SV_X26], rax
    jmp 17f
16: mov qword ptr [rsp + SV_X26], r13
    sub r13, 2
17: cmp qword ptr [rsp + SV_ILOOP], 0 # a subquery scanned in the outer loop
    jne 18f
    test qword ptr [r12 + WL_F], WF_VIEW
    jz 18f
    SQLT r11
    cmp qword ptr [r11 + SQT_PL_N], 1
    jbe 18f
    sub qword ptr [rsp + SV_X26], 10
    sub r14, 30
18: mov rcx, qword ptr [rsp + SV_X26] # a path with the same sources and order kind
    mov rdx, qword ptr [rsp + SV_X24]
    mov r8, qword ptr [rsp + SV_TO]
    xor esi, esi
19: cmp rsi, qword ptr [rsp + SV_NTO]
    jae 30f
    mov r11, rsi
    imul r11, qword ptr [rsp + SV_PASZ]
    add r11, r8
    cmp qword ptr [r11 + PA_MASK], r15
    jne 191f
    mov r10, qword ptr [r11 + PA_ORD]
    xor r10, rdx
    jns 20f
191: inc rsi
    jmp 19b
20: cmp qword ptr [r11 + PA_COST], rcx # keep it unless the new one is better
    jl 13b
    jg 40f
    cmp qword ptr [r11 + PA_NROW], r14
    jl 13b
    jg 40f
    cmp qword ptr [r11 + PA_UNS], r13
    jle 13b
    jmp 40f
30: mov r9, qword ptr [rsp + SV_NTO]
    cmp r9, qword ptr [rsp + SV_MX]
    jb 31f
    cmp rcx, qword ptr [rsp + SV_MXCOST] # full: only better than the worst
    jg 13b
    jl 32f
    cmp r13, qword ptr [rsp + SV_MXUNS]
    jge 13b
32: mov rsi, qword ptr [rsp + SV_MXI]
    jmp 40f
31: mov rsi, r9
    inc r9
    mov qword ptr [rsp + SV_NTO], r9
40: mov r8, qword ptr [rsp + SV_TO]
    mov r11, rsi
    imul r11, qword ptr [rsp + SV_PASZ]
    add r11, r8
    mov qword ptr [r11 + PA_MASK], r15
    mov qword ptr [r11 + PA_NROW], r14
    mov qword ptr [r11 + PA_COST], rcx
    mov qword ptr [r11 + PA_UNS], r13
    mov qword ptr [r11 + PA_ORD], rdx
    mov r10, qword ptr [rsp + SV_X25]
    mov qword ptr [r11 + PA_REV], r10
    mov r9, qword ptr [rsp + SV_ILOOP]
    xor r10d, r10d
41: cmp r10, r9
    jae 42f
    mov rax, qword ptr [rbx + PA_LOOPS + r10 * 8]
    mov qword ptr [r11 + PA_LOOPS + r10 * 8], rax
    inc r10
    jmp 41b
42: mov qword ptr [r11 + PA_LOOPS + r9 * 8], r12
    mov r9, qword ptr [rsp + SV_NTO] # full: find the worst
    mov r10, qword ptr [rsp + SV_MX]
    cmp r9, r10
    jb 13b
    mov r8, qword ptr [rsp + SV_TO]
    mov r11, qword ptr [rsp + SV_PASZ]
    mov qword ptr [rsp + SV_MXI], 0
    mov rax, qword ptr [r8 + PA_COST]
    mov qword ptr [rsp + SV_MXCOST], rax
    mov rax, qword ptr [r8 + PA_NROW] # (sic: SQLite seeds it with nRow)
    mov qword ptr [rsp + SV_MXUNS], rax
    mov edi, 1
43: cmp rdi, r10
    jae 13b
    mov rax, rdi
    imul rax, r11
    add rax, r8
    mov rsi, qword ptr [rax + PA_COST]
    cmp rsi, qword ptr [rsp + SV_MXCOST]
    jg 44f
    jl 45f
    mov rsi, qword ptr [rax + PA_UNS]
    cmp rsi, qword ptr [rsp + SV_MXUNS]
    jle 45f
44: mov rsi, qword ptr [rax + PA_COST]
    mov qword ptr [rsp + SV_MXCOST], rsi
    mov rsi, qword ptr [rax + PA_UNS]
    mov qword ptr [rsp + SV_MXUNS], rsi
    mov qword ptr [rsp + SV_MXI], rdi
45: inc rdi
    jmp 43b
68: inc qword ptr [rsp + SV_I]
    jmp 12b
69: inc qword ptr [rsp + SV_F]
    jmp 11b
70: mov r9, qword ptr [rsp + SV_FROM]
    mov r10, qword ptr [rsp + SV_TO]
    mov qword ptr [rsp + SV_FROM], r10
    mov qword ptr [rsp + SV_TO], r9
    mov r9, qword ptr [rsp + SV_NTO]
    mov qword ptr [rsp + SV_NFROM], r9
    test r9, r9
    jz 90f
    inc qword ptr [rsp + SV_ILOOP]
    jmp 10b
80: mov rax, qword ptr [rsp + SV_FROM] # the cheapest
    mov r8, rax
    mov r11, qword ptr [rsp + SV_PASZ]
    mov edx, 1
81: cmp rdx, qword ptr [rsp + SV_NFROM]
    jae 89f
    mov rcx, rdx
    imul rcx, r11
    add rcx, r8
    mov r9, qword ptr [rax + PA_COST]
    cmp r9, qword ptr [rcx + PA_COST]
    cmovg rax, rcx
    inc rdx
    jmp 81b
89: LEAVE
90: xor eax, eax
    LEAVE

# bool allowed(level, mask) — leaf (rcx, r9, r10): a LEFT / CROSS join's
# right side comes after everything written before it; a RIGHT join fixes
# the whole order
allowed:
    LDQ r10, SQT_PL_SRCS
    mov r10, qword ptr [r10 + rdi * 8]
    SQLT rax
    cmp qword ptr [rax + SQT_PL_FIXED], 0
    jne 1f
    test qword ptr [r10 + SR_JOIN], (JT_LEFT | JT_CROSS)
    jz 7f
1:  mov rcx, rdi
    mov r9d, 1
    shl r9, cl
    dec r9
    mov r10, rsi
    and r10, r9
    xor eax, eax
    cmp r10, r9
    sete al
    ret
7:  mov eax, 1
    ret

# int sort_cost(nsorted) — whereSortingCost
#   rbx nsorted (x19), r12 nRowEst (x20), r13 cost (x21)
sort_cost:
    ENTER
    mov rbx, rdi
    LDQ r12, SQT_PL_NROWEST
    LDQ r13, SQT_PL_NCOL
    add r13, r12
    cmp rbx, 0
    jle 1f
    LDQ r10, SQT_PL_NOB
    mov rax, r10
    sub rax, rbx
    imul rax, rax, 100
    xor edx, edx
    div r10
    mov rdi, rax
    call log_est
    sub rax, 66
    add r13, rax
1:  SQLT rdi
    cmp qword ptr [rdi + SQT_PL_DISTINCT], 0
    je 2f
    cmp r12, 10
    jle 2f
    sub r12, 10
2:  mov rdi, r12
    call estlog
    add rax, r13
    LEAVE

# --------------------------------------------------------------------------
#  does a (partial) join order deliver the rows in the wanted order
#  (wherePathSatisfiesOrderBy): terms satisfied, -1 = maybe with more loops
# --------------------------------------------------------------------------

.equ PO_LOOPS, 0
.equ PO_N, 8
.equ PO_LAST, 16
.equ PO_W, 24
.equ PO_REVP, 32
.equ PO_SAT, 40
.equ PO_OD, 48
.equ PO_ODM, 56
.equ PO_READY, 64
.equ PO_I, 72
.equ PO_L, 80
.equ PO_REVV, 88
.equ PO_REVSET, 96
.equ PO_DC, 104
.equ PO_J, 112
.equ PO_NCOL, 120
.equ PO_NKEY, 128
.equ PO_COL, 136
.equ PO_RIDX, 144
.equ PO_IX, 152
.equ PO_SIZE, 160
.equ PO_X24, PO_SIZE                # the matching term
.equ PO_X25, PO_SIZE + 8            # bOnce
.equ PO_X27, PO_SIZE + 16           # the OB array
.equ PO_X28, PO_SIZE + 24           # obDone

# int path_order(loops*, nloop, last, wctrl, revp*)
#   rbx WL* (x19), r12 its SRC* (x20), r13 i (x21), r14 OB entry (x22),
#   r15 column (x23); [rsp+PO_X24..X28] x24, x25, x27, x28
path_order:
    ENTER (PO_SIZE + 32)
    mov qword ptr [rsp + PO_LOOPS], rdi
    mov qword ptr [rsp + PO_N], rsi
    mov qword ptr [rsp + PO_LAST], rdx
    mov qword ptr [rsp + PO_W], rcx
    mov qword ptr [rsp + PO_REVP], r8
    LDQ rcx, SQT_PL_NOB
    mov eax, 1
    shl rax, cl
    dec rax                         # obDone
    mov qword ptr [rsp + PO_X28], rax
    LDQ rax, SQT_PL_OB
    mov qword ptr [rsp + PO_X27], rax
    mov qword ptr [rsp + PO_OD], 1
    mov qword ptr [rsp + PO_SAT], 0
    mov qword ptr [rsp + PO_ODM], 0
    mov qword ptr [rsp + PO_READY], 0
    mov qword ptr [rsp + PO_I], 0
    mov qword ptr [rsp + PO_L], 0
1:  cmp qword ptr [rsp + PO_OD], 0
    je 80f
    mov r9, qword ptr [rsp + PO_SAT]
    cmp r9, qword ptr [rsp + PO_X28]
    je 80f
    mov r9, qword ptr [rsp + PO_I]
    mov r10, qword ptr [rsp + PO_N]
    cmp r9, r10
    ja 80f
    test r9, r9
    jz 2f
    mov r11, qword ptr [rsp + PO_L] # the previous loop is ready now
    mov r11, qword ptr [r11 + WL_SRC]
    mov r11, qword ptr [r11 + SR_LEVEL]
    mov rax, qword ptr [rsp + PO_READY]
    bts rax, r11
    mov qword ptr [rsp + PO_READY], rax
2:  cmp r9, r10
    jae 3f
    mov r11, qword ptr [rsp + PO_LOOPS]
    mov rbx, qword ptr [r11 + r9 * 8]
    mov qword ptr [rsp + PO_L], rbx
    test qword ptr [rsp + PO_W], W_OBLIMIT
    jz 4f
    inc r9
    mov qword ptr [rsp + PO_I], r9
    jmp 1b
3:  mov rbx, qword ptr [rsp + PO_LAST]
    mov qword ptr [rsp + PO_L], rbx
4:  mov r12, qword ptr [rbx + WL_SRC]
    test qword ptr [rbx + WL_F], WF_NOORD
    jz 5f
    mov qword ptr [rsp + PO_OD], 0
    jmp 80f
5:  # ORDER BY terms made constant by `col = <outer>` in WHERE
    xor r13d, r13d
51: SQLT r9
    cmp r13, qword ptr [r9 + SQT_PL_NOB]
    jae 10f
    mov r9, qword ptr [rsp + PO_SAT]
    bt r9, r13
    jc 59f
    imul r14, r13, OB_SIZE
    add r14, qword ptr [rsp + PO_X27]
    mov rdi, qword ptr [r14 + OB_EXPR]
    mov rsi, r12
    call is_src_col
    test rax, rax
    jz 59f
    mov rdi, qword ptr [r14 + OB_EXPR]
    mov rsi, r12
    call node_col
    mov r15, rax
    mov rdi, r12
    mov rsi, r15
    xor edx, edx
    xor ecx, ecx
    mov r8, qword ptr [rsp + PO_READY]
    xor r9d, r9d
    call find_eq
    test rax, rax
    jz 59f
    test r15, r15
    js 58f
    mov rsi, qword ptr [rax + 8]
    mov rdi, qword ptr [rax]
    call _sql_cmp_coll
    mov rdi, rax
    call norm_coll
    cmp rax, qword ptr [r14 + OB_COLL]
    jne 59f
58: mov r9, qword ptr [rsp + PO_SAT]
    bts r9, r13
    mov qword ptr [rsp + PO_SAT], r9
59: inc r13
    jmp 51b
10: mov r9, qword ptr [rbx + WL_F]
    test r9, WF_ONEROW
    jnz 40f
    test r9, (WF_IPK | WF_VIEW)
    jz 11f
    mov qword ptr [rsp + PO_IX], 0
    mov qword ptr [rsp + PO_NKEY], 0
    mov qword ptr [rsp + PO_NCOL], 1
    jmp 12f
11: test r9, WF_INDEX
    jz 79f                          # automatic index: no order
    mov r10, qword ptr [rbx + WL_IDX]
    mov qword ptr [rsp + PO_IX], r10
    mov r11, qword ptr [r10 + IX_NKEY]
    mov qword ptr [rsp + PO_NKEY], r11
    mov r11, qword ptr [r10 + IX_NFIELD]
    mov qword ptr [rsp + PO_NCOL], r11
    xor r11d, r11d
    cmp qword ptr [r10 + IX_UNIQUE], 0
    setne r11b
    mov qword ptr [rsp + PO_OD], r11
12: mov qword ptr [rsp + PO_REVV], 0
    mov qword ptr [rsp + PO_REVSET], 0
    mov qword ptr [rsp + PO_DC], 0
    mov qword ptr [rsp + PO_J], 0
13: mov r9, qword ptr [rsp + PO_J]
    cmp r9, qword ptr [rsp + PO_NCOL]
    jae 30f
    cmp r9, qword ptr [rbx + WL_NEQ]
    jae 131f
    lea r11, [r9 + 1]               # an equality column (not the IN one)
    cmp qword ptr [rbx + WL_INPOS], r11
    jne 29f
131:
    mov r10, qword ptr [rsp + PO_IX]
    mov r11, -1
    xor eax, eax
    test r10, r10
    jz 14f
    mov rcx, qword ptr [r10 + IX_COLS]
    mov r11, qword ptr [rcx + r9 * 8]
    mov rcx, qword ptr [r10 + IX_DESC]
    mov rax, qword ptr [rcx + r9 * 8]
    test r11, r11
    js 14f
    mov rcx, qword ptr [r12 + SR_TAB]
    cmp r11, qword ptr [rcx + TB_IPK]
    jne 14f
    mov r11, -1
14: mov qword ptr [rsp + PO_COL], r11
    mov qword ptr [rsp + PO_RIDX], rax
    cmp qword ptr [rsp + PO_OD], 0  # an unconstrained column that may be NULL
    je 15f
    cmp r11, -1
    jl 141f
    je 15f
    imul rcx, r11, CO_SIZE
    add rcx, qword ptr [r12 + SR_COLS]
    test qword ptr [rcx + CO_FLAGS], COF_NOTNULL
    jnz 15f
141: mov qword ptr [rsp + PO_OD], 0
15: xor r13d, r13d                  # i
    mov qword ptr [rsp + PO_X24], -1 # the matching term
    mov qword ptr [rsp + PO_X25], 1 # bOnce
16: cmp qword ptr [rsp + PO_X25], 0
    je 20f
    SQLT r9
    cmp r13, qword ptr [r9 + SQT_PL_NOB]
    jae 20f
    mov r9, qword ptr [rsp + PO_SAT]
    bt r9, r13
    jc 19f
    test qword ptr [rsp + PO_W], (W_GROUPBY | W_DISTINCTBY)
    jnz 161f
    mov qword ptr [rsp + PO_X25], 0
161: cmp qword ptr [rsp + PO_COL], -1
    jl 19f
    imul r14, r13, OB_SIZE
    add r14, qword ptr [rsp + PO_X27]
    mov rdi, qword ptr [r14 + OB_EXPR]
    mov rsi, r12
    call is_src_col
    test rax, rax
    jz 19f
    mov rdi, qword ptr [r14 + OB_EXPR]
    mov rsi, r12
    call node_col
    mov r9, qword ptr [rsp + PO_COL]
    cmp rax, r9
    jne 19f
    test r9, r9
    js 18f
    mov r10, qword ptr [rsp + PO_IX]
    mov r10, qword ptr [r10 + IX_COLLS]
    mov r9, qword ptr [rsp + PO_J]
    mov rdi, qword ptr [r10 + r9 * 8]
    call norm_coll
    cmp rax, qword ptr [r14 + OB_COLL]
    jne 19f
18: mov qword ptr [rsp + PO_X24], r13
    jmp 20f
19: inc r13
    jmp 16b
20: mov rax, qword ptr [rsp + PO_X24]
    test rax, rax
    js 25f
    imul r14, rax, OB_SIZE
    add r14, qword ptr [rsp + PO_X27]
    test qword ptr [rsp + PO_W], W_GROUPBY
    jnz 22f
    xor r10d, r10d
    cmp qword ptr [r14 + OB_DESC], 0
    setne r10b
    mov r11, qword ptr [rsp + PO_RIDX]
    cmp qword ptr [rsp + PO_REVSET], 0
    je 21f
    mov rcx, qword ptr [rsp + PO_REVV]
    xor rcx, r11
    cmp rcx, r10
    je 22f
    mov qword ptr [rsp + PO_X24], -1
    jmp 25f
21: mov rcx, r11
    xor rcx, r10
    mov qword ptr [rsp + PO_REVV], rcx
    mov qword ptr [rsp + PO_REVSET], 1
    test rcx, rcx
    jz 22f
    mov r9, qword ptr [rsp + PO_I]
    mov r8, qword ptr [rsp + PO_REVP]
    mov rdx, qword ptr [r8]
    bts rdx, r9
    mov qword ptr [r8], rdx
22: cmp qword ptr [r14 + OB_BIG], 0 # NULLS FIRST / LAST against the default
    je 23f
    mov qword ptr [rsp + PO_X24], -1
    jmp 25f
23: cmp qword ptr [rsp + PO_COL], -1
    jne 24f
    mov qword ptr [rsp + PO_DC], 1
24: mov rax, qword ptr [rsp + PO_X24]
    mov r9, qword ptr [rsp + PO_SAT]
    bts r9, rax
    mov qword ptr [rsp + PO_SAT], r9
29: inc qword ptr [rsp + PO_J]
    jmp 13b
25: mov r9, qword ptr [rsp + PO_J]  # no match: the order ends here
    test r9, r9
    jz 26f
    cmp r9, qword ptr [rsp + PO_NKEY]
    jae 30f
26: mov qword ptr [rsp + PO_OD], 0
30: cmp qword ptr [rsp + PO_DC], 0
    je 40f
    mov qword ptr [rsp + PO_OD], 1
40: cmp qword ptr [rsp + PO_OD], 0  # distinct so far: terms on these sources
    je 49f
    mov r10, qword ptr [r12 + SR_LEVEL]
    mov rax, qword ptr [rsp + PO_ODM]
    bts rax, r10
    mov qword ptr [rsp + PO_ODM], rax
    xor r13d, r13d
41: SQLT r9
    cmp r13, qword ptr [r9 + SQT_PL_NOB]
    jae 49f
    mov r10, qword ptr [rsp + PO_SAT]
    bt r10, r13
    jc 48f
    imul r14, r13, OB_SIZE
    add r14, qword ptr [rsp + PO_X27]
    mov r11, qword ptr [r14 + OB_MASK]
    test r11, r11
    jnz 42f
    cmp qword ptr [r14 + OB_CONST], 0
    je 48f
42: mov rax, qword ptr [rsp + PO_ODM]
    not rax
    test r11, rax
    jnz 48f
    bts r10, r13
    mov qword ptr [rsp + PO_SAT], r10
48: inc r13
    jmp 41b
49: inc qword ptr [rsp + PO_I]
    jmp 1b
79: xor eax, eax
    jmp 99f
80: mov r9, qword ptr [rsp + PO_SAT]
    cmp r9, qword ptr [rsp + PO_X28]
    jne 81f
    LDQ rax, SQT_PL_NOB
    jmp 99f
81: cmp qword ptr [rsp + PO_OD], 0
    jne 85f
    LDQ r11, SQT_PL_NOB
82: dec r11
    cmp r11, 0
    jle 84f
    mov rcx, r11
    mov edx, 1
    shl rdx, cl
    dec rdx
    mov rax, r9
    and rax, rdx
    cmp rax, rdx
    jne 82b
    mov rax, r11
    jmp 99f
84: xor eax, eax
    jmp 99f
85: mov rax, -1
99: LEAVE

# --------------------------------------------------------------------------
#  the candidate ways to visit one source (whereLoopAddBtree)
# --------------------------------------------------------------------------

.equ GL_IST, 0
.equ GL_SZT, 8
.equ GL_K, 16
.equ GL_IX, 24
.equ GL_COV, 32
.equ GL_SZI, 40
.equ GL_WL, 48
.equ GL_NEQ, 56
.equ GL_RNG, 64                     # 3 quads
.equ GL_NR, 88
.equ GL_TI, 96
.equ GL_INPOS, 104                  # 1 + the column of the IN term, 0 none
.equ GL_NIN, 112                    # its LogEst row count
.equ GL_SIZE, 128
.equ GX24, GL_SIZE                  # rLogSize
.equ GX25, GL_SIZE + 8              # TM* / IX*
.equ GX26, GL_SIZE + 16
.equ GX27, GL_SIZE + 24
.equ GX28, GL_SIZE + 32             # the WL* being built

# the loop in [rsp+GX28] → finish (out_adjust with r15 rows) → appended to r13
.macro FINISH_WL
    mov rdi, qword ptr [rsp + GX28]
    mov rsi, r15
    mov rdx, r13
    call finish
    mov r13, rax
.endm

# rax = (15 * szIdxRow) / szTabRow
.macro RATIO_IDX
    mov rdi, qword ptr [rsp + GL_SZI]
    mov rsi, qword ptr [rsp + GL_SZT]
    call idx_ratio
.endm

# LIST* gen_loops(src, mask)
#   rbx src (x19), r12 mask (x20), r13 the loops (x21), r14 TB* (x22),
#   r15 rows (x23); [rsp+GX24..GX28] x24..x28 (arm), [rsp+GL_*] as arm's
gen_loops:
    ENTER (GL_SIZE + 48)
    mov rbx, rdi
    mov r12, rsi
    xor r13d, r13d
    mov r14, qword ptr [rbx + SR_TAB]
    mov r15d, 200                   # rows (no ANALYZE: ~1M)
    cmp qword ptr [rbx + SR_KIND], SK_SUBQ
    jne 1f
    mov rdi, qword ptr [rbx + SR_SUB]
    call est_rows
    mov r15, rax
1:  mov rdi, r15
    call estlog
    mov qword ptr [rsp + GX24], rax # rLogSize
    xor eax, eax
    cmp qword ptr [rbx + SR_KIND], SK_TABLE
    jne 2f
    test qword ptr [r14 + TB_FLAGS], TBF_WITHOUT_ROWID
    sete al
2:  mov qword ptr [rsp + GL_IST], rax
    test qword ptr [rbx + SR_JOIN], JT_RIGHT
    jnz 30f
    SQLT r11
    cmp qword ptr [r11 + SQT_PL_FIXED], 0
    jne 30f
    cmp qword ptr [rbx + SR_HINTL], 0 # INDEXED BY / NOT INDEXED: none
    jne 30f
    # automatic indexes
    cmp qword ptr [rsp + GL_IST], 0
    jne 3f
    cmp qword ptr [rbx + SR_KIND], SK_SUBQ
    jne 30f
    mov r10, qword ptr [rbx + SR_SUB]
    test qword ptr [r10 + SL_FLAGS], SLF_CORREL
    jnz 30f
    mov r10, qword ptr [rbx + SR_CTE]
    test r10, r10
    jz 3f
    cmp qword ptr [r10 + CT_REC], 0
    jne 30f
3:  mov qword ptr [rsp + GL_TI], 0
4:  LDQ r9, SQT_PL_TERMS
    test r9, r9
    jz 30f
    mov r10, qword ptr [rsp + GL_TI]
    cmp r10, qword ptr [r9 + L_N]
    jae 30f
    mov r11, qword ptr [r9 + L_DATA]
    mov rax, qword ptr [r11 + r10 * 8]
    mov qword ptr [rsp + GX25], rax
    inc r10
    mov qword ptr [rsp + GL_TI], r10
    mov rdi, rax
    mov rsi, rbx
    call usable
    test rax, rax
    jz 4b
    mov rdi, qword ptr [rsp + GX25]
    mov rdi, qword ptr [rdi + TM_EXPR]
    cmp qword ptr [rdi + E_OP], OP_EQ
    jne 4b
    mov rsi, rbx
    mov rdx, r12
    call match_term
    cmp rax, OP_EQ
    jne 4b
    mov qword ptr [rsp + GX26], rdx
    mov qword ptr [rsp + GX27], rcx
    mov rdi, rdx
    mov rsi, rbx
    call node_col
    test rax, rax
    js 4b
    mov rsi, rax
    mov rdi, rbx
    call src_aff
    mov rdx, rax
    mov rdi, qword ptr [rsp + GX26]
    mov rsi, qword ptr [rsp + GX27]
    call aff_ok
    test rax, rax
    jz 4b
    call new_wl
    mov qword ptr [rsp + GX28], rax
    mov r9, qword ptr [rsp + GX24]
    add r9, r15
    sub r9, 25
    cmp qword ptr [rsp + GL_IST], 0
    je 5f
    add r9, 53
5:  xor r10d, r10d
    cmp r9, 0
    cmovl r9, r10
    mov qword ptr [rax + WL_RSETUP], r9
    mov qword ptr [rax + WL_NOUT], 43
    mov rdi, qword ptr [rsp + GX24]
    mov esi, 43
    call log_add
    mov r9, qword ptr [rsp + GX28]
    mov qword ptr [r9 + WL_RRUN], rax
    mov qword ptr [r9 + WL_F], WF_AUTO
    mov rdi, qword ptr [rsp + GX26]
    mov rsi, qword ptr [rsp + GX27]
    mov rdx, qword ptr [rsp + GX25]
    call mk_pair
    mov rsi, rax
    mov rdi, qword ptr [rsp + GX28]
    call wl_use
    FINISH_WL
    jmp 4b
30: # the full scan (INDEXED BY: only the index)
    cmp qword ptr [rbx + SR_HINTL], 0
    jg 50f
    call new_wl
    mov qword ptr [rsp + GX28], rax
    lea r9, [r15 + 16]
    mov qword ptr [rax + WL_RRUN], r9
    mov qword ptr [rax + WL_NOUT], r15
    mov r9d, WF_IPK
    cmp qword ptr [rsp + GL_IST], 0
    jne 31f
    mov r9d, WF_NOORD
    cmp qword ptr [rbx + SR_KIND], SK_SUBQ
    jne 31f
    mov r9d, (WF_VIEW | WF_IPK)
31: mov qword ptr [rax + WL_F], r9
    mov r10, qword ptr [rbx + SR_KIND] # table-valued functions: after the
    cmp r10, SK_TVF                 # sources their arguments read; cost as
    je 32f                          # SQLite's pragma / json vtabs report
    cmp r10, SK_PRAGMA
    jne 33f
32: mov qword ptr [rax + WL_F], WF_NOORD
    mov qword ptr [rsp + GX26], 0
    mov rax, qword ptr [rbx + SR_ARGS]
    mov qword ptr [rsp + GX27], rax
    test rax, rax
    jz 35f
    mov qword ptr [rsp + GX25], 0
34: mov r9, qword ptr [rsp + GX27]
    mov rax, qword ptr [rsp + GX25]
    cmp rax, qword ptr [r9 + L_N]
    jae 35f
    mov r9, qword ptr [r9 + L_DATA]
    mov rdi, qword ptr [r9 + rax * 8]
    call expr_mask
    or qword ptr [rsp + GX26], rax
    inc qword ptr [rsp + GX25]
    jmp 34b
35: mov r9, qword ptr [rbx + SR_LEVEL]
    mov rax, qword ptr [rsp + GX26]
    btr rax, r9
    mov r10, qword ptr [rsp + GX28]
    mov qword ptr [r10 + WL_PREREQ], rax
    mov qword ptr [r10 + WL_RRUN], 43
    mov qword ptr [r10 + WL_NOUT], 43
33: FINISH_WL
    cmp qword ptr [rsp + GL_IST], 0
    je 90f
    test qword ptr [rbx + SR_JOIN], JT_RIGHT
    jnz 90f
    # rowid = x
    mov rdi, rbx
    mov rsi, -1
    mov edx, AFF_INTEGER
    xor ecx, ecx
    mov r8, r12
    mov r9d, 1
    call find_eq
    test rax, rax
    jz 40f
    mov qword ptr [rsp + GX26], rax
    call new_wl
    mov qword ptr [rsp + GX28], rax
    mov qword ptr [rax + WL_NOUT], 0
    mov rdi, qword ptr [rsp + GX24]
    mov esi, 16
    call log_add
    mov r9, qword ptr [rsp + GX28]
    mov qword ptr [r9 + WL_RRUN], rax
    mov qword ptr [r9 + WL_F], (WF_ONEROW | WF_IPK)
    mov qword ptr [r9 + WL_PLAN], PL_ROWID_EQ
    mov rax, qword ptr [rsp + GX26]
    mov qword ptr [r9 + WL_EQ], rax
    mov rdi, r9
    mov rsi, rax
    call wl_use
    FINISH_WL
40: # a rowid range
    mov rdi, rbx
    mov rsi, -1
    mov edx, AFF_INTEGER
    xor ecx, ecx
    mov r8, r12
    lea r9, [rsp + GL_RNG]
    call find_range
    test rax, rax
    jz 45f
    mov rsi, rax
    mov rdi, r15
    call range_adj
    mov qword ptr [rsp + GX26], rax
    call new_wl
    mov qword ptr [rsp + GX28], rax
    mov r9, qword ptr [rsp + GX26]
    mov qword ptr [rax + WL_NOUT], r9
    mov rdi, qword ptr [rsp + GX24]
    lea rsi, [r9 + 16]
    call log_add
    mov r9, qword ptr [rsp + GX28]
    mov qword ptr [r9 + WL_RRUN], rax
    mov qword ptr [r9 + WL_F], WF_IPK
    mov qword ptr [r9 + WL_PLAN], PL_ROWID_RANGE
    mov rdi, r9
    lea rsi, [rsp + GL_RNG]
    call take_range
    FINISH_WL
45: # rowid IN (...): executed as the rowid-order scan it is equivalent to
    mov rdi, rbx
    mov rsi, -1
    xor edx, edx
    mov rcx, r12
    call find_in
    test rax, rax
    jz 50f
    mov qword ptr [rsp + GX26], rax
    mov qword ptr [rsp + GX27], rdx
    call new_wl
    mov qword ptr [rsp + GX28], rax
    mov rdi, qword ptr [rsp + GX24]
    mov esi, 16
    call log_add
    add rax, qword ptr [rsp + GX27]
    mov r9, qword ptr [rsp + GX28]
    mov qword ptr [r9 + WL_RRUN], rax
    mov rax, qword ptr [rsp + GX27]
    mov qword ptr [r9 + WL_NOUT], rax
    mov qword ptr [r9 + WL_F], WF_IPK
    mov rdi, r9
    mov rsi, qword ptr [rsp + GX26]
    call wl_use
    FINISH_WL
50: # indexes, the most recently created first (SQLite's list order)
    mov rdi, r14
    call tab_width
    mov qword ptr [rsp + GL_SZT], rax
    mov r9, qword ptr [r14 + TB_IDX]
    xor r10d, r10d
    test r9, r9
    jz 51f
    mov r10, qword ptr [r9 + L_N]
51: cmp qword ptr [rbx + SR_HINTL], -1 # NOT INDEXED: no index
    jne 511f
    xor r10d, r10d
511: mov qword ptr [rsp + GL_K], r10
52: mov r10, qword ptr [rsp + GL_K]
    test r10, r10
    jz 90f
    dec r10
    mov qword ptr [rsp + GL_K], r10
    mov r9, qword ptr [r14 + TB_IDX]
    mov r9, qword ptr [r9 + L_DATA]
    mov rax, qword ptr [r9 + r10 * 8] # IX*
    mov qword ptr [rsp + GX25], rax
    cmp qword ptr [rbx + SR_HINTL], 0 # INDEXED BY: that one only
    jle 521f
    cmp qword ptr [rbx + SR_HINT], rax
    jne 52b
521: mov qword ptr [rsp + GL_IX], rax
    cmp qword ptr [rax + IX_WHERE], 0
    jne 52b
    mov rdi, rax
    mov rsi, r14
    call idx_width
    mov qword ptr [rsp + GL_SZI], rax
    mov rdi, qword ptr [rsp + GX25]
    mov rsi, r14
    mov rdx, qword ptr [rbx + SR_USED]
    call ix_covers
    mov qword ptr [rsp + GL_COV], rax
    cmp qword ptr [rbx + SR_HINTL], 0
    jg 53f
    mov rdi, qword ptr [rsp + GX25]
    mov rsi, rbx
    call helps_order
    test rax, rax
    jnz 53f
    cmp qword ptr [rsp + GL_COV], 0
    je 60f
    mov r9, qword ptr [rsp + GL_SZI]
    cmp r9, qword ptr [rsp + GL_SZT]
    jae 60f
53: # a full scan of the index
    call new_wl
    mov qword ptr [rsp + GX28], rax
    RATIO_IDX
    add rax, r15
    inc rax
    mov qword ptr [rsp + GX26], rax
    cmp qword ptr [rsp + GL_COV], 0
    jne 531f
    mov rdi, qword ptr [rsp + GX25]
    mov rsi, rbx
    call lookup_red
    lea rsi, [r15 + 16]
    sub rsi, rax
    mov rdi, qword ptr [rsp + GX26]
    call log_add
    mov qword ptr [rsp + GX26], rax
    mov r10d, PL_INDEX
    jmp 54f
531: mov r10d, PL_INDEX_SCAN
54: mov r9, qword ptr [rsp + GX28]
    mov qword ptr [r9 + WL_PLAN], r10
    mov rax, qword ptr [rsp + GX26]
    mov qword ptr [r9 + WL_RRUN], rax
    mov qword ptr [r9 + WL_NOUT], r15
    mov rax, qword ptr [rsp + GX25]
    mov qword ptr [r9 + WL_IDX], rax
    mov qword ptr [r9 + WL_F], WF_INDEX
    FINISH_WL
60: # equality prefix (+ a range on the next column); one IN (...) may
    # stand for an equality: the seek then stops before it (the index order
    # is the same)
    call new_wl
    mov qword ptr [rsp + GX28], rax
    mov qword ptr [rsp + GL_NEQ], 0
    mov qword ptr [rsp + GL_INPOS], 0
61: mov r9, qword ptr [rsp + GL_NEQ]
    mov r11, qword ptr [rsp + GX25]
    cmp r9, qword ptr [r11 + IX_NKEY]
    jae 63f
    mov r10, qword ptr [r11 + IX_COLS]
    mov rax, qword ptr [r10 + r9 * 8]
    mov qword ptr [rsp + GX26], rax
    test rax, rax
    js 63f
    mov rdi, rbx
    mov rsi, rax
    call src_aff
    mov rdx, rax
    mov r9, qword ptr [rsp + GL_NEQ]
    mov r11, qword ptr [rsp + GX25]
    mov r10, qword ptr [r11 + IX_COLLS]
    mov rcx, qword ptr [r10 + r9 * 8]
    mov rdi, rbx
    mov rsi, qword ptr [rsp + GX26]
    mov r8, r12
    mov r9d, 1
    call find_eq
    test rax, rax
    jnz 62f
    cmp qword ptr [rsp + GL_INPOS], 0
    jne 63f
    mov r9, qword ptr [rsp + GL_NEQ]
    mov r11, qword ptr [rsp + GX25]
    mov r10, qword ptr [r11 + IX_COLLS]
    mov rdx, qword ptr [r10 + r9 * 8]
    mov r10, qword ptr [r11 + IX_COLS]
    mov rsi, qword ptr [r10 + r9 * 8]
    mov rdi, rbx
    mov rcx, r12
    call find_in
    test rax, rax
    jz 63f
    mov qword ptr [rsp + GL_NIN], rdx
    mov r9, qword ptr [rsp + GL_NEQ]
    inc r9
    mov qword ptr [rsp + GL_INPOS], r9
    mov rsi, rax
    mov rdi, qword ptr [rsp + GX28]
    call wl_use
    inc qword ptr [rsp + GL_NEQ]
    jmp 61b
62: mov qword ptr [rsp + GX26], rax
    cmp qword ptr [rsp + GL_INPOS], 0 # after an IN: a filter only
    jne 621f
    mov rsi, rax
    mov r9, qword ptr [rsp + GX28]
    mov rdi, qword ptr [r9 + WL_EQ]
    call _list_push
    mov r9, qword ptr [rsp + GX28]
    mov qword ptr [r9 + WL_EQ], rax
621: mov rdi, qword ptr [rsp + GX28]
    mov rsi, qword ptr [rsp + GX26]
    call wl_use
    inc qword ptr [rsp + GL_NEQ]
    jmp 61b
63: mov qword ptr [rsp + GL_NR], 0
    mov r9, qword ptr [rsp + GL_NEQ]
    mov r11, qword ptr [rsp + GX25]
    cmp r9, qword ptr [r11 + IX_NKEY]
    jae 64f
    mov r10, qword ptr [r11 + IX_DESC]
    cmp qword ptr [r10 + r9 * 8], 0
    jne 64f
    mov r10, qword ptr [r11 + IX_COLS]
    mov rax, qword ptr [r10 + r9 * 8]
    mov qword ptr [rsp + GX26], rax
    test rax, rax
    js 64f
    mov rdi, rbx
    mov rsi, rax
    call src_aff
    mov rdx, rax
    mov r9, qword ptr [rsp + GL_NEQ]
    mov r11, qword ptr [rsp + GX25]
    mov r10, qword ptr [r11 + IX_COLLS]
    mov rcx, qword ptr [r10 + r9 * 8]
    mov rdi, rbx
    mov rsi, qword ptr [rsp + GX26]
    mov r8, r12
    lea r9, [rsp + GL_RNG]
    call find_range
    mov qword ptr [rsp + GL_NR], rax
64: mov r9, qword ptr [rsp + GL_NEQ]
    mov r10, qword ptr [rsp + GL_NR]
    mov r11, r9
    or r11, r10
    jz 52b
    mov r8, qword ptr [rsp + GX28]
    mov qword ptr [r8 + WL_NEQ], r9
    # rows: SQLite's default index statistics
    mov rax, r15
    test r9, r9
    jz 66f
    xor eax, eax
    mov r11, qword ptr [rsp + GX25]
    cmp qword ptr [r11 + IX_UNIQUE], 0
    je 65f
    cmp r9, qword ptr [r11 + IX_NKEY]
    je 66f
65: mov eax, 23
    cmp r9, 5
    ja 66f
    LA r10, l_rowest
    movzx eax, byte ptr [r10 + r9 - 1]
66: mov qword ptr [rsp + GX26], rax
    mov rsi, qword ptr [rsp + GL_NR]
    test rsi, rsi
    jz 67f
    mov rdi, rax
    call range_adj
    mov qword ptr [rsp + GX26], rax
    mov rdi, qword ptr [rsp + GX28]
    lea rsi, [rsp + GL_RNG]
    call take_range
    cmp qword ptr [rsp + GL_INPOS], 0
    je 67f
    mov r9, qword ptr [rsp + GX28]
    mov qword ptr [r9 + WL_LO], 0   # (after an IN: not a seek bound)
    mov qword ptr [r9 + WL_HI], 0
    mov qword ptr [r9 + WL_PFL], 0
67: mov r9, qword ptr [rsp + GX28]
    mov rax, qword ptr [rsp + GX26]
    mov qword ptr [r9 + WL_NOUT], rax
    RATIO_IDX
    lea rsi, [rax + 1]
    add rsi, qword ptr [rsp + GX26]
    mov rdi, qword ptr [rsp + GX24]
    call log_add
    cmp qword ptr [rsp + GL_COV], 0
    jne 68f
    mov rdi, rax
    mov rsi, qword ptr [rsp + GX26]
    add rsi, 16
    call log_add
68: mov r9, qword ptr [rsp + GL_INPOS] # IN: its rows times the visits
    mov r8, qword ptr [rsp + GX28]
    mov qword ptr [r8 + WL_INPOS], r9
    test r9, r9
    jz 682f
    mov r10, qword ptr [rsp + GL_NIN]
    add rax, r10
    add qword ptr [r8 + WL_NOUT], r10
682: mov qword ptr [r8 + WL_RRUN], rax
    mov qword ptr [r8 + WL_PLAN], PL_INDEX
    mov r11, qword ptr [rsp + GX25]
    mov qword ptr [r8 + WL_IDX], r11
    mov r9d, WF_INDEX               # one row: unique, every column, NOT NULL
    cmp qword ptr [r11 + IX_UNIQUE], 0 # (or a single column), no IN
    je 69f
    cmp qword ptr [rsp + GL_INPOS], 0
    jne 69f
    mov r10, qword ptr [rsp + GL_NEQ]
    mov rcx, qword ptr [r11 + IX_NKEY]
    cmp r10, rcx
    jne 69f
    cmp rcx, 1
    je 685f
    xor edx, edx
681: cmp rdx, rcx
    jae 685f
    mov rax, qword ptr [r11 + IX_COLS]
    mov rax, qword ptr [rax + rdx * 8]
    test rax, rax
    js 69f
    imul rax, rax, CO_SIZE
    add rax, qword ptr [rbx + SR_COLS]
    test qword ptr [rax + CO_FLAGS], COF_NOTNULL
    jz 69f
    inc rdx
    jmp 681b
685: or r9, WF_ONEROW
69: mov qword ptr [r8 + WL_F], r9
    FINISH_WL
    jmp 52b
90: mov rax, r13
    LEAVE


# WL* new_wl() — for rbx (gen_loops' src)
new_wl:
    sub rsp, 8
    mov edi, WL_SIZE
    call _sql_alloc
    mov qword ptr [rax + WL_SRC], rbx
    add rsp, 8
    ret

# LIST* finish(wl, rsize, list) — adjust its row estimate by the other
# terms; append (arm: updates gen_loops' x21 from x23)
#   rbx wl, r12 list
finish:
    ENTER
    mov rbx, rdi
    mov r12, rdx
    call out_adjust
    mov rdi, r12
    mov rsi, rbx
    call _list_push
    LEAVE

# int idx_ratio(szIdxRow, szTabRow) — leaf: (15 * szIdxRow) / szTabRow
# (unsigned; a zero divisor gives 0 as arm's udiv)
idx_ratio:
    imul rax, rdi, 15
    test rsi, rsi
    jz 8f
    xor edx, edx
    div rsi
    ret
8:  xor eax, eax
    ret

# void take_range(wl, rng*) — the bounds found (lo, hi, flags) into wl
#   rbx wl, r12 rng
take_range:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov rax, qword ptr [r12]
    mov qword ptr [rbx + WL_LO], rax
    mov rax, qword ptr [r12 + 8]
    mov qword ptr [rbx + WL_HI], rax
    mov rax, qword ptr [r12 + 16]
    mov qword ptr [rbx + WL_PFL], rax
    mov rsi, qword ptr [rbx + WL_LO]
    test rsi, rsi
    jz 1f
    mov rdi, rbx
    call wl_use
1:  mov rsi, qword ptr [rbx + WL_HI]
    test rsi, rsi
    jz 2f
    mov rdi, rbx
    call wl_use
2:  LEAVE

# void wl_use(wl, pair) — the term is consumed; its other side is a prerequisite
#   rbx wl, r12 pair
wl_use:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov rdi, qword ptr [rbx + WL_USED]
    mov rsi, qword ptr [r12 + 16]
    call _list_push
    mov qword ptr [rbx + WL_USED], rax
    mov rdi, qword ptr [r12 + 8]
    test rdi, rdi
    jnz 1f
    mov r9, qword ptr [r12 + 16]    # IN: the term's other sources
    mov rax, qword ptr [r9 + TM_MASK]
    mov r9, qword ptr [rbx + WL_SRC]
    mov r9, qword ptr [r9 + SR_LEVEL]
    btr rax, r9
    jmp 2f
1:  call expr_mask
2:  or qword ptr [rbx + WL_PREREQ], rax
    LEAVE

# int range_adj(nout, bounds) — leaf; whereRangeScanEst without STAT4
range_adj:
    imul r10, rsi, 20
    neg r10
    add r10, rdi
    cmp rsi, 2
    jne 1f
    sub r10, 20
1:  mov r11d, 10
    cmp r10, 10
    cmovl r10, r11
    mov rax, rdi
    cmp r10, rdi
    cmovl rax, r10
    ret

# void out_adjust(wl, rsize) — whereLoopOutputAdjust (no calls)
#   rbx wl (x19), r12 rsize (x20), r13 self (x21), r14 allowed (x22),
#   r15 iReduce (x23), rsi nOut (x24), rdi i (x25), r8 TM* (x26)
out_adjust:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r9, qword ptr [rbx + WL_SRC]
    mov r9, qword ptr [r9 + SR_LEVEL]
    xor r13d, r13d
    bts r13, r9                     # self
    mov r14, qword ptr [rbx + WL_PREREQ]
    or r14, r13                     # allowed
    xor r15d, r15d                  # iReduce
    mov rsi, qword ptr [rbx + WL_NOUT]
    xor edi, edi
1:  LDQ r9, SQT_PL_TERMS
    test r9, r9
    jz 8f
    cmp rdi, qword ptr [r9 + L_N]
    jae 8f
    mov r10, qword ptr [r9 + L_DATA]
    mov r8, qword ptr [r10 + rdi * 8]
    inc rdi
    mov r9, qword ptr [r8 + TM_MASK]
    mov rax, r14
    not rax
    test r9, rax
    jnz 1b
    test r9, r13
    jz 1b
    mov r10, qword ptr [rbx + WL_USED] # used by the loop itself
    test r10, r10
    jz 3f
    mov r11, qword ptr [r10 + L_N]
    mov rcx, qword ptr [r10 + L_DATA]
2:  test r11, r11
    jz 3f
    dec r11
    cmp qword ptr [rcx + r11 * 8], r8
    je 1b
    jmp 2b
3:  dec rsi
    mov r9, qword ptr [r8 + TM_EQK]
    cmp r9, r15
    cmovg r15, r9
    jmp 1b
8:  mov r9, r12
    sub r9, r15
    cmp rsi, r9
    cmovg rsi, r9
    mov qword ptr [rbx + WL_NOUT], rsi
    LEAVE

# bool helps_order(ix, src) — an ORDER BY term on one of its key columns
# (or the rowid)
#   rbx ix, r12 src, r13 OB array, r14 i, r15 OB entry
helps_order:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    LDQ r13, SQT_PL_OB
    xor r14d, r14d
1:  SQLT r11
    cmp r14, qword ptr [r11 + SQT_PL_NOB]
    jae 8f
    imul r15, r14, OB_SIZE
    add r15, r13
    inc r14
    mov rdi, qword ptr [r15 + OB_EXPR]
    mov rsi, r12
    call is_src_col
    test rax, rax
    jz 1b
    mov rdi, qword ptr [r15 + OB_EXPR]
    mov rsi, r12
    call node_col
    test rax, rax
    js 7f
    mov r9, qword ptr [rbx + IX_NKEY]
    mov r10, qword ptr [rbx + IX_COLS]
2:  test r9, r9
    jz 1b
    mov r11, qword ptr [r10]
    add r10, 8
    cmp r11, rax
    je 7f
    dec r9
    jmp 2b
7:  mov eax, 1
    LEAVE
8:  xor eax, eax
    LEAVE

# int lookup_red(ix, src) — the leading WHERE terms the index alone can
# evaluate: fewer table lookups
#   rbx ix (x19), r12 src (x20), r13 result (x21), r14 i (x22),
#   r15 TM* (x23); [rsp] used (x24)
lookup_red:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    xor r13d, r13d
    xor r14d, r14d
1:  LDQ r9, SQT_PL_TERMS
    test r9, r9
    jz 8f
    cmp r14, qword ptr [r9 + L_N]
    jae 8f
    mov r10, qword ptr [r9 + L_DATA]
    mov r15, qword ptr [r10 + r14 * 8]
    inc r14
    mov r9, qword ptr [r12 + SR_TAB]
    mov rdi, qword ptr [r9 + TB_NCOL]
    inc rdi
    call _sql_alloc
    mov qword ptr [rsp], rax
    mov rdi, qword ptr [r15 + TM_EXPR]
    mov rsi, r12
    mov rdx, rax
    call used_expr
    mov rdi, rbx
    mov rsi, qword ptr [r12 + SR_TAB]
    mov rdx, qword ptr [rsp]
    call ix_covers
    test rax, rax
    jz 8f
    inc r13
    cmp qword ptr [r15 + TM_EQK], 0
    je 1b
    add r13, 19
    jmp 1b
8:  mov rax, r13
    LEAVE

# LogEst est_rows(sel) — a subquery's rows (nSelectRow, roughly)
#   rbx sel, r12 rows
est_rows:
    ENTER
    mov rbx, rdi
    call core_rows
    mov r12, rax
1:  mov rbx, qword ptr [rbx + SL_PRIOR]
    test rbx, rbx
    jz 9f
    mov rdi, rbx
    call core_rows
    mov rsi, rax
    mov rdi, r12
    call log_add
    mov r12, rax
    jmp 1b
9:  mov rax, r12
    LEAVE

# LogEst core_rows(sel)
#   rbx sel, r12 rows
core_rows:
    ENTER
    mov rbx, rdi
    mov r9, qword ptr [rbx + SL_FLAGS]
    test r9, SLF_VALUES
    jz 1f
    mov r10, qword ptr [rbx + SL_VALUES]
    mov edi, 1
    test r10, r10
    jz 11f
    mov rdi, qword ptr [r10 + L_N]
11: call log_est
    jmp 9f
1:  xor r12d, r12d
    mov r10, qword ptr [rbx + SL_FROM]
    test r10, r10
    jz 5f
    cmp qword ptr [r10 + L_N], 0
    je 5f
    test r9, SLF_AGG
    jz 2f
    cmp qword ptr [rbx + SL_GROUP], 0
    je 5f
2:  mov r12d, 200
    mov rdi, qword ptr [rbx + SL_WHERE]
    xor esi, esi
    call conjuncts
    test rax, rax
    jz 5f
    sub r12, qword ptr [rax + L_N]
5:  mov r9, qword ptr [rbx + SL_LIMIT] # LIMIT n
    test r9, r9
    jz 8f
    cmp qword ptr [r9 + E_OP], OP_LIT
    jne 8f
    cmp qword ptr [r9 + E_V], V_INT
    jne 8f
    mov rdi, qword ptr [r9 + E_V + 8]
    test rdi, rdi
    js 8f
    call log_est
    cmp rax, r12
    cmovl r12, rax
8:  mov rax, r12
9:  LEAVE

# void apply(path) — the chosen order and access paths into the core
#   rbx path (x19), r12 n (x20), r13 FROM data (x21), r14 revMask (x22),
#   r15 i (x23); [rsp] path_order's revMask out
apply:
    ENTER 16
    mov rbx, rdi
    LDQ r12, SQT_PL_N
    LDQ r9, SQT_PL_SEL
    mov r9, qword ptr [r9 + SL_FROM]
    mov r13, qword ptr [r9 + L_DATA]
    mov r14, qword ptr [rbx + PA_REV]
    SQLT r11
    test qword ptr [r11 + SQT_PL_WCTRL], W_DISTINCTBY
    jz 1f
    xor r14d, r14d
    jmp 3f
1:  LDQ r9, SQT_PL_NOB              # nothing satisfied: maybe the inner
    test r9, r9                     # loop alone (bOrderedInnerLoop)
    jz 3f
    mov r10, qword ptr [rbx + PA_ORD]
    cmp r10, 0
    jg 2f
    lea r11, [r12 - 1]
    mov rdx, qword ptr [rbx + PA_LOOPS + r11 * 8]
    test qword ptr [rdx + WL_F], WF_ONEROW
    jnz 3f
    mov qword ptr [rsp], 0
    lea rdi, [rbx + PA_LOOPS]
    mov rsi, r11
    mov ecx, W_OBLIMIT
    mov r8, rsp
    call path_order
    SQLT r11
    cmp rax, qword ptr [r11 + SQT_PL_NOB]
    jne 3f
    mov r14, qword ptr [rsp]
    jmp 3f
2:  SQLT r11
    cmp qword ptr [r11 + SQT_PL_OBGRP], 0 # GROUP BY = ORDER BY, all satisfied:
    je 3f                           # its ASC / DESC (WHERE_SORTBYGROUP)
    cmp r10, r9
    jne 3f
    lea r11, [r12 - 1]
    mov rdx, qword ptr [rbx + PA_LOOPS + r11 * 8]
    mov qword ptr [rsp], 0
    lea rdi, [rbx + PA_LOOPS]
    mov rsi, r11
    xor ecx, ecx
    mov r8, rsp
    call path_order
    SQLT r11
    cmp rax, qword ptr [r11 + SQT_PL_NOB]
    jne 3f
    mov r14, qword ptr [rsp]
3:  xor r15d, r15d
4:  cmp r15, r12
    jae 99f
    mov r8, qword ptr [rbx + PA_LOOPS + r15 * 8] # WL*
    mov r9, qword ptr [r8 + WL_SRC]
    mov qword ptr [r13 + r15 * 8], r9
    mov rax, qword ptr [r8 + WL_PLAN]
    mov qword ptr [r9 + SR_PLAN], rax
    mov rax, qword ptr [r8 + WL_IDX]
    mov qword ptr [r9 + SR_IDX], rax
    mov rax, qword ptr [r8 + WL_EQ]
    mov qword ptr [r9 + SR_PEQ], rax
    mov rax, qword ptr [r8 + WL_LO]
    mov qword ptr [r9 + SR_PLO], rax
    mov rax, qword ptr [r8 + WL_HI]
    mov qword ptr [r9 + SR_PHI], rax
    mov rax, qword ptr [r8 + WL_PFL]
    mov qword ptr [r9 + SR_PFLAGS], rax
    mov qword ptr [r9 + SR_KEY], 0
    mov rax, r14
    mov rcx, r15
    shr rax, cl
    and eax, 1
    xor edx, edx
    cmp qword ptr [r9 + SR_KIND], SK_TABLE
    cmovne rax, rdx
    mov qword ptr [r9 + SR_REV], rax
    inc r15
    jmp 4b
99: LEAVE

# --------------------------------------------------------------------------
#  covering index scans (SQLite: full scan via an index that holds every
#  column the query uses, when its rows are estimated narrower)
# --------------------------------------------------------------------------

# int log_est(x) — leaf (r9, r10); SQLite's sqlite3LogEst (x unsigned)
log_est:
    mov rax, rdi
    cmp rax, 8
    jae 3f
    cmp rax, 2
    jae 1f
    xor eax, eax
    ret
1:  mov r9d, 40
2:  cmp rax, 8
    jae 6f
    sub r9, 10
    shl rax, 1
    jmp 2b
3:  mov r9d, 40
4:  cmp rax, 255
    jbe 5f
    add r9, 40
    shr rax, 4
    jmp 4b
5:  cmp rax, 15
    jbe 6f
    add r9, 10
    shr rax, 1
    jmp 5b
6:  and eax, 7
    LA r10, l_logtab
    movzx eax, byte ptr [r10 + rax]
    add rax, r9
    sub rax, 10
    ret

SECTION_CONST
l_logtab: .byte 0, 2, 3, 5, 6, 7, 8, 9
SECTION_TEXT

# int col_szest(co) — SQLite's estimated column width (an integer is 1)
#   rbx co, r12 v, r13 type ptr, r14 type len, r15 i (no calls)
col_szest:
    ENTER
    mov rbx, rdi
    xor r12d, r12d                  # v
    cmp qword ptr [rbx + CO_AFF], AFF_NUMERIC
    jae 8f
    mov r12d, 16
    mov r13, qword ptr [rbx + CO_TYPE] # "char": the size in parentheses
    mov r14, qword ptr [rbx + CO_TYPE + 8]
    cmp r14, 4
    jb 8f
    xor r15d, r15d
1:  lea r9, [r15 + 4]
    cmp r9, r14
    ja 8f
    movzx r10d, byte ptr [r13 + r15]
    or r10d, 0x20
    cmp r10d, 'c'
    jne 2f
    lea r11, [r13 + r15]
    movzx eax, byte ptr [r11 + 1]
    or eax, 0x20
    cmp eax, 'h'
    jne 2f
    movzx eax, byte ptr [r11 + 2]
    or eax, 0x20
    cmp eax, 'a'
    jne 2f
    movzx eax, byte ptr [r11 + 3]
    or eax, 0x20
    cmp eax, 'r'
    jne 2f
    xor r12d, r12d                  # found: the first number after it
    add r15, 4
3:  cmp r15, r14
    jae 8f
    movzx r10d, byte ptr [r13 + r15]
    sub r10d, '0'
    cmp r10d, 9
    jbe 4f
    inc r15
    jmp 3b
4:  cmp r15, r14
    jae 8f
    movzx r10d, byte ptr [r13 + r15]
    sub r10d, '0'
    cmp r10d, 9
    ja 8f
    imul r12, r12, 10
    add r12, r10
    inc r15
    jmp 4b
2:  inc r15
    jmp 1b
8:  mov rax, r12
    shr rax, 2
    inc rax
    mov r9d, 255
    cmp rax, 255
    cmova rax, r9
    LEAVE

# int tab_width(tb) — szTabRow
#   rbx tb, r12 sum, r13 i
tab_width:
    ENTER
    mov rbx, rdi
    xor r12d, r12d
    xor r13d, r13d
1:  cmp r13, qword ptr [rbx + TB_NCOL]
    jae 2f
    imul rdi, r13, CO_SIZE
    add rdi, qword ptr [rbx + TB_COLS]
    call col_szest
    add r12, rax
    inc r13
    jmp 1b
2:  cmp qword ptr [rbx + TB_IPK], 0
    jge 3f
    inc r12
3:  lea rdi, [r12 * 4]
    call log_est
    LEAVE

# int idx_width(ix, tb) — szIdxRow (key columns + rowid)
#   rbx ix, r12 tb, r13 width, r14 i
idx_width:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    xor r13d, r13d                  # width
    xor r14d, r14d
1:  cmp r14, qword ptr [rbx + IX_NKEY]
    jae 3f
    mov r10, qword ptr [rbx + IX_COLS]
    mov r10, qword ptr [r10 + r14 * 8]
    mov eax, 1
    test r10, r10
    js 2f
    imul rdi, r10, CO_SIZE
    add rdi, qword ptr [r12 + TB_COLS]
    call col_szest
2:  add r13, rax
    inc r14
    jmp 1b
3:  inc r13                         # the rowid
    lea rdi, [r13 * 4]
    call log_est
    LEAVE


# bool ix_covers(ix, tb, used) — leaf (r9, r10, r11)
ix_covers:
    xor r9d, r9d
1:  cmp r9, qword ptr [rsi + TB_NCOL]
    jae 7f
    cmp byte ptr [rdx + r9], 0
    je 5f
    cmp qword ptr [rsi + TB_IPK], r9
    je 5f
    mov r10, qword ptr [rdi + IX_NKEY]
    mov r11, qword ptr [rdi + IX_COLS]
2:  test r10, r10
    jz 8f
    mov rax, qword ptr [r11]
    add r11, 8
    cmp rax, r9
    je 5f
    dec r10
    jmp 2b
5:  inc r9
    jmp 1b
7:  mov eax, 1
    ret
8:  xor eax, eax
    ret

# void used_sel(sel, src, used) — mark the columns of src that sel (and
# everything nested in it) refers to
#   rbx sel (x19), r12 src (x20), r13 used (x21), r14 list (x22),
#   r15 i (x23); [rsp] item (x24)
used_sel:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
1:  test rbx, rbx
    jz 99f
    mov rdi, qword ptr [rbx + SL_COLS]
    call used_list_rc
    mov rdi, qword ptr [rbx + SL_WHERE]
    call used_expr_r
    mov rdi, qword ptr [rbx + SL_GROUP]
    call used_list_r
    mov rdi, qword ptr [rbx + SL_HAVING]
    call used_expr_r
    mov rdi, qword ptr [rbx + SL_ORDER]
    call used_list_ot
    mov r14, qword ptr [rbx + SL_FROM]
    test r14, r14
    jz 3f
    xor r15d, r15d
2:  cmp r15, qword ptr [r14 + L_N]
    jae 3f
    mov r10, qword ptr [r14 + L_DATA]
    mov rax, qword ptr [r10 + r15 * 8]
    mov qword ptr [rsp], rax
    mov rdi, qword ptr [rax + SR_ON]
    call used_expr_r
    mov rax, qword ptr [rsp]
    mov rdi, qword ptr [rax + SR_ARGS]
    call used_list_r
    inc r15
    jmp 2b
3:  mov r14, qword ptr [rbx + SL_WINS] # window definitions
    test r14, r14
    jz 5f
    xor r15d, r15d
4:  cmp r15, qword ptr [r14 + L_N]
    jae 5f
    mov r10, qword ptr [r14 + L_DATA]
    mov rax, qword ptr [r10 + r15 * 8]
    mov rax, qword ptr [rax + WN_DEF]
    mov qword ptr [rsp], rax
    mov rdi, qword ptr [rax + WD_PART]
    call used_list_r
    mov rax, qword ptr [rsp]
    mov rdi, qword ptr [rax + WD_ORDER]
    call used_list_ot
    inc r15
    jmp 4b
5:  mov r14, qword ptr [rbx + SL_VALUES]
    test r14, r14
    jz 7f
    xor r15d, r15d
6:  cmp r15, qword ptr [r14 + L_N]
    jae 7f
    mov r10, qword ptr [r14 + L_DATA]
    mov rdi, qword ptr [r10 + r15 * 8]
    call used_list_r
    inc r15
    jmp 6b
7:  mov rbx, qword ptr [rbx + SL_PRIOR]
    jmp 1b
99: LEAVE

# helpers bound to r12 = src, r13 = used (callers' registers: used_sel /
# used_expr; the list walkers keep them)
used_expr_r:
    mov rsi, r12
    mov rdx, r13
    jmp used_expr
#   rbx list, r14 i
used_list_r:
    test rdi, rdi
    jz 9f
    ENTER
    mov rbx, rdi
    xor r14d, r14d
1:  cmp r14, qword ptr [rbx + L_N]
    jae 8f
    mov r10, qword ptr [rbx + L_DATA]
    mov rdi, qword ptr [r10 + r14 * 8]
    call used_expr_r
    inc r14
    jmp 1b
8:  LEAVE
9:  ret
used_list_rc:
    test rdi, rdi
    jz 9f
    ENTER
    mov rbx, rdi
    xor r14d, r14d
1:  cmp r14, qword ptr [rbx + L_N]
    jae 8f
    mov r10, qword ptr [rbx + L_DATA]
    mov r10, qword ptr [r10 + r14 * 8]
    mov rdi, qword ptr [r10 + RC_EXPR]
    call used_expr_r
    inc r14
    jmp 1b
8:  LEAVE
9:  ret
used_list_ot:
    test rdi, rdi
    jz 9f
    ENTER
    mov rbx, rdi
    xor r14d, r14d
1:  cmp r14, qword ptr [rbx + L_N]
    jae 8f
    mov r10, qword ptr [rbx + L_DATA]
    mov r10, qword ptr [r10 + r14 * 8]
    cmp qword ptr [r10 + OT_COL], 0
    jge 2f
    mov rdi, qword ptr [r10 + OT_EXPR]
    call used_expr_r
2:  inc r14
    jmp 1b
8:  LEAVE
9:  ret

# void used_expr(expr, src, used)
#   rbx expr, r12 src, r13 used
used_expr:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    test rbx, rbx
    jz 99f
    mov rax, qword ptr [rbx + E_OP]
    cmp rax, OP_COL
    jne 2f
    cmp qword ptr [rbx + E_V], r12
    jne 99f
    mov r11, qword ptr [rbx + E_V + 8]
    test r11, r11
    jns 1f
    mov r11, qword ptr [r12 + SR_NCOL]
1:  mov byte ptr [r13 + r11], 1
    jmp 99f
2:  cmp rax, OP_LIT
    je 99f
    cmp rax, OP_SUBQ
    je 3f
    cmp rax, OP_EXISTS
    je 3f
    cmp rax, OP_INSEL
    jne 4f
3:  mov rdi, qword ptr [rbx + E_AUX]
    mov rsi, r12
    mov rdx, r13
    call used_sel
    cmp qword ptr [rbx + E_OP], OP_INSEL
    jne 99f
4:  mov rdi, qword ptr [rbx + E_L]
    call used_expr_r
    mov rax, qword ptr [rbx + E_OP]
    cmp rax, OP_FUNC
    je 5f
    cmp rax, OP_AGG
    je 5f
    cmp rax, OP_WIN
    je 5f
    mov rdi, qword ptr [rbx + E_R]
    call used_expr_r
    jmp 6f
5:  mov rdi, qword ptr [rbx + E_TBL] # ORDER BY inside the call
    call used_list_ot
6:  mov rdi, qword ptr [rbx + E_X]
    call used_expr_r
    mov rdi, qword ptr [rbx + E_LIST]
    call used_list_r
99: LEAVE
