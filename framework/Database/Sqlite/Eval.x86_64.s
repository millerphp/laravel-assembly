# ============================================================================
#  SQL expression evaluation (x86-64 port of Eval.arm64.s) — the value of a
#  resolved AST node for the current rows of the sources (SR_ROW): SQLite's
#  arithmetic, comparison (affinity + collation), three-valued logic, IN /
#  BETWEEN / LIKE / CASE / CAST, function calls, aggregate / window values
#  and subqueries.
#  Contract: framework/View/ENGINE.md, "SQL engine"; layouts: sql.inc.
#
#    (t,a,b)  _sql_eval(node)                the value, plain (a V_STR never has a subtype)
#    (t,a,b)  _sql_eval_st(node)             the value with its subtype (V_JSON) where
#                                            SQLite keeps it (ENGINE.md, "JSON subtype")
#    0/1/-1   _sql_truth(node)               WHERE / ON / HAVING: -1 = NULL
#    int      _sql_cmp_aff(l_node, r_node)   comparison affinity
#    fn       _sql_cmp_coll(l_node, r_node)  comparison collation (0 = BINARY)
#    -1/0/1/2 _sql_cmp_vals(l*, r*, aff, coll)   2 when either is NULL
#    void     _sql_apply_cmp_aff(slot*, aff)
#    void     _sql_persist(slot*)            copies TEXT / BLOB bytes into the arena
#
#  (t,a,b) results in rax, rdx, rcx. Register mapping: arm x19..x23 → rbx,
#  r12, r13, r14, r15; x24..x28 in ENTER locals (noted per routine).
#  Doubles: scalar SSE2 only.
# ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"
.include "sqlthread.inc"

SECTION_CSTRING
l_subcols1: .asciz "sub-select returns "
l_subcols2: .asciz " columns - expected 1"
l_subcols3: .asciz " columns - expected "
l_empty:    .asciz ""
l_rowvalue: .asciz "row value misused"
l_intovf:   .asciz "integer overflow"

# eval frame (_sql_eval_st): ENTER EV_LOCALS. Three value slots at
# [rsp + EV_*] (also the LIKE call's argv), then arm's x24..x27, addressed
# through rbp ([rbp + EV_X24] ...) because the function-call path moves rsp
# (argv below the frame).
.equ EV_L, 0
.equ EV_R, 24
.equ EV_X, 48
.equ EV_FRAME, 80
.equ EV_LOCALS, EV_FRAME + 32
.equ EV_BASE, -(40 + 8 + EV_LOCALS)     # rsp - rbp after ENTER EV_LOCALS
.equ EV_X24, EV_BASE + EV_FRAME
.equ EV_X25, EV_BASE + EV_FRAME + 8
.equ EV_X26, EV_BASE + EV_FRAME + 16
.equ EV_X27, EV_BASE + EV_FRAME + 24

# arm64 fcvtzs: truncate toward zero, saturating; NaN → 0
.macro FCVTZS dst, xs
    cvttsd2si \dst, \xs
    cmp \dst, 1                     # overflows only for INT64_MIN
    jno .Lfz\@
    ucomisd \xs, \xs
    mov \dst, 0
    jp .Lfz\@
    movq \dst, \xs
    sar \dst, 63
    not \dst
    btc \dst, 63                    # +: INT64_MAX, -: INT64_MIN
.Lfz\@:
.endm

SECTION_TEXT

# void _sql_persist(slot*) — TEXT / BLOB bytes copied into the arena
FN _sql_persist
    mov rax, qword ptr [rdi]
    cmp rax, V_STR
    je 1f
    cmp rax, V_JSON
    je 1f
    cmp rax, V_BLOB
    je 1f
    ret
1:  push rbx                        # rbx = slot (x19)
    mov rbx, rdi
    mov rdi, qword ptr [rbx + SLOT_B]
    inc rdi
    call _arena_alloc
    test rax, rax
    jz 9f
    mov rsi, qword ptr [rbx + SLOT_A]
    mov qword ptr [rbx + SLOT_A], rax
    mov rdi, rax
    mov rdx, qword ptr [rbx + SLOT_B]
    call _mem_copy
    mov byte ptr [rax], 0
    pop rbx
    ret
9:  call _sql_throw_nomem           # noreturn

# aff _sql_cmp_aff(l, r) — SQLite's sqlite3CompareAffinity
# rbx r, r12 a1
FN _sql_cmp_aff
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rsi
    call _sql_expr_aff
    mov r12, rax
    mov rdi, rbx
    call _sql_expr_aff
    cmp r12, AFF_NONE               # a1 r12, a2 rax
    jbe 2f
    cmp rax, AFF_NONE
    jbe 3f
    cmp r12, AFF_NUMERIC
    jae 1f
    cmp rax, AFF_NUMERIC
    jae 1f
    mov eax, AFF_BLOB
    jmp 9f
1:  mov eax, AFF_NUMERIC
    jmp 9f
2:  or rax, AFF_NONE                # a1 none: a2
    jmp 9f
3:  mov rax, r12                    # a2 none: a1
9:  add rsp, 8
    pop r12
    pop rbx
    ret

# fn _sql_cmp_coll(l, r) — explicit left, explicit right, left, right
# rbx l, r12 r, r13 left collation
FN _sql_cmp_coll
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    call _sql_expr_coll             # (coll, explicit)
    mov r13, rax
    test rdx, rdx
    jnz 8f                          # explicit on the left
    mov rdi, r12
    call _sql_expr_coll
    test rdx, rdx
    jnz 9f
    mov rcx, rax
    mov rax, r13
    test rax, rax
    jnz 9f
    mov rax, rcx
    jmp 9f
8:  mov rax, r13
9:  pop r13
    pop r12
    pop rbx
    ret

# void _sql_apply_cmp_aff(slot*, aff) — numeric affinity on TEXT, or TEXT on numbers
# rbx slot, r12 aff
FN _sql_apply_cmp_aff
apply_cmp_aff:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov r12, rsi
    mov rax, qword ptr [rbx]
    cmp r12, AFF_NUMERIC
    jb 2f
    cmp rax, V_STR
    jne 9f
    mov rdi, rax
    mov rsi, qword ptr [rbx + 8]
    mov rdx, qword ptr [rbx + 16]
    mov ecx, AFF_NUMERIC
    call _sql_affinity
    jmp 8f
2:  cmp r12, AFF_TEXT
    jne 9f
    cmp rax, V_INT
    je 3f
    cmp rax, V_FLOAT
    jne 9f
3:  mov rdi, rax
    mov rsi, qword ptr [rbx + 8]
    mov rdx, qword ptr [rbx + 16]
    call _sql_to_text
8:  mov qword ptr [rbx], rax
    mov qword ptr [rbx + 8], rdx
    mov qword ptr [rbx + 16], rcx
9:  add rsp, 8
    pop r12
    pop rbx
    ret

# -1/0/1, 2 = NULL  _sql_cmp_vals(l*, r*, aff, coll) — on copies
# r13 aff, r14 coll; copies at [rsp], [rsp + 24]
FN _sql_cmp_vals
    ENTER 48
    mov r13, rdx
    mov r14, rcx
    mov rax, qword ptr [rdi]
    mov qword ptr [rsp], rax
    mov rax, qword ptr [rdi + 8]
    mov qword ptr [rsp + 8], rax
    mov rax, qword ptr [rdi + 16]
    mov qword ptr [rsp + 16], rax
    mov rax, qword ptr [rsi]
    mov qword ptr [rsp + 24], rax
    mov rax, qword ptr [rsi + 8]
    mov qword ptr [rsp + 32], rax
    mov rax, qword ptr [rsi + 16]
    mov qword ptr [rsp + 40], rax
    cmp qword ptr [rsp], 0
    je 8f
    cmp qword ptr [rsp + 24], 0
    je 8f
    mov rdi, rsp
    mov rsi, r13
    call apply_cmp_aff
    lea rdi, [rsp + 24]
    mov rsi, r13
    call apply_cmp_aff
    mov rdi, rsp
    lea rsi, [rsp + 24]
    mov rdx, r14
    call _sq_value_cmp
    LEAVE
8:  mov eax, 2
    LEAVE

# int cmp_nodes(l_node, r_node, lslot*, rslot*) — compare two evaluated
# operands with the nodes' affinity and collation: -1/0/1, 2 = NULL
# rbx l, r12 r, r13 lslot, r14 rslot, r15 aff
cmp_nodes:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    call _sql_cmp_aff
    mov r15, rax
    mov rdi, rbx
    mov rsi, r12
    call _sql_cmp_coll
    mov rcx, rax
    mov rdi, r13
    mov rsi, r14
    mov rdx, r15
    call _sql_cmp_vals
    LEAVE

# 0/1/-1 _sql_truth(node)
FN _sql_truth
    sub rsp, 8
    call _sql_eval
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    call _sql_is_true
    add rsp, 8
    ret

# helper results (reg must not be rcx; an immediate is fine)
.macro RET_INT reg
    mov rdx, \reg
    mov eax, V_INT
    xor ecx, ecx
    LEAVE
.endm
.macro RET_NULL
    mov eax, V_NULL
    xor edx, edx
    xor ecx, ecx
    LEAVE
.endm

# eval node rbx's child at offset into the stack slot at offset
.macro EVAL_INTO child, off
    mov rdi, qword ptr [rbx + \child]
    call _sql_eval
    mov qword ptr [rsp + \off], rax
    mov qword ptr [rsp + \off + 8], rdx
    mov qword ptr [rsp + \off + 16], rcx
.endm

# (t,a,b) _sql_eval(node) — the value without a subtype
FN _sql_eval
    sub rsp, 8
    call _sql_eval_st
    cmp rax, V_JSON
    jne 1f
    mov eax, V_STR
1:  add rsp, 8
    ret

# (t,a,b) _sql_eval_st(node) — the value, keeping a JSON subtype that
# reaches it: function results (and the SFF_PASS ones' arguments), CASE
# results, COLLATE, CAST AS TEXT, aggregate / window values, subquery and
# json_each rows. Children are evaluated with _sql_eval (no subtype) except
# those positions.
# rbx node, r12 op, r13..r15 = x21..x23; [rbp + EV_X24..EV_X27] = x24..x27
FN _sql_eval_st
    ENTER EV_LOCALS
    mov rbx, rdi
    mov r12, qword ptr [rbx + E_OP]
    cmp r12, OP_COL
    jne 10f
    mov rax, qword ptr [rbx + E_V]      # SRC*
    mov rcx, qword ptr [rbx + E_V + 8]  # column
    test rcx, rcx
    jns 1f
    mov rcx, qword ptr [rax + SR_NCOL]  # the rowid slot
1:  imul rcx, rcx, SLOT_SIZE
    add rcx, qword ptr [rax + SR_ROW]
    mov rax, qword ptr [rcx]
    mov rdx, qword ptr [rcx + 8]
    mov rcx, qword ptr [rcx + 16]
    cmp rax, -1                     # V_UNDEF never escapes
    jne 2f
    mov eax, V_NULL
2:  LEAVE
10: cmp r12, OP_LIT
    jne 11f
    mov rax, qword ptr [rbx + E_V]
    mov rdx, qword ptr [rbx + E_V + 8]
    mov rcx, qword ptr [rbx + E_V + 16]
    LEAVE
11: cmp r12, OP_EQ
    jb 12f
    cmp r12, OP_GE
    jbe 100f
12: cmp r12, OP_AND
    je 200f
    cmp r12, OP_OR
    je 210f
    cmp r12, OP_FUNC
    je 300f
    cmp r12, OP_AGG
    je 320f
    cmp r12, OP_WIN
    je 330f
    cmp r12, OP_ADD
    jb 13f
    cmp r12, OP_MOD
    jbe 400f
13: cmp r12, OP_CONCAT
    je 450f
    cmp r12, OP_BITAND
    jb 14f
    cmp r12, OP_SHR
    jbe 470f
14: cmp r12, OP_NOT
    je 220f
    cmp r12, OP_NEG
    je 500f
    cmp r12, OP_BITNOT
    je 510f
    cmp r12, OP_IS
    je 130f
    cmp r12, OP_ISNULL
    je 140f
    cmp r12, OP_LIKE
    je 600f
    cmp r12, OP_BETWEEN
    je 150f
    cmp r12, OP_INLIST
    je 700f
    cmp r12, OP_INSEL
    je 750f
    cmp r12, OP_CASE
    je 800f
    cmp r12, OP_CAST
    je 850f
    cmp r12, OP_COLLATE
    je 860f
    cmp r12, OP_PARAM
    je 870f
    cmp r12, OP_SUBQ
    je 900f
    cmp r12, OP_EXISTS
    je 920f
    cmp r12, OP_VECTOR
    je 990f
    cmp r12, OP_RAISE               # D4b: RAISE(...) in trigger programs
    jne 994f
    mov rdi, rbx
    call _dw_raise
994: RET_NULL

100: # comparisons
    EVAL_INTO E_L, EV_L
    EVAL_INTO E_R, EV_R
    mov rdi, qword ptr [rbx + E_L]
    mov rsi, qword ptr [rbx + E_R]
    lea rdx, [rsp + EV_L]
    lea rcx, [rsp + EV_R]
    call cmp_nodes
    cmp rax, 2
    je 190f
    xor edx, edx
    cmp r12, OP_EQ
    jne 101f
    test rax, rax
    sete dl
    RET_INT rdx
101: cmp r12, OP_NE
    jne 102f
    test rax, rax
    setne dl
    RET_INT rdx
102: cmp r12, OP_LT
    jne 103f
    test rax, rax
    setl dl
    RET_INT rdx
103: cmp r12, OP_LE
    jne 104f
    test rax, rax
    setle dl
    RET_INT rdx
104: cmp r12, OP_GT
    jne 105f
    test rax, rax
    setg dl
    RET_INT rdx
105: test rax, rax
    setge dl
    RET_INT rdx
190: RET_NULL

130: # IS / IS NOT
    EVAL_INTO E_L, EV_L
    EVAL_INTO E_R, EV_R
    mov rax, qword ptr [rsp + EV_L]
    mov rcx, qword ptr [rsp + EV_R]
    mov r8, rax
    or r8, rcx
    jz 132f                         # both NULL: equal
    test rax, rax
    jz 133f
    test rcx, rcx
    jz 133f
    mov rdi, qword ptr [rbx + E_L]
    mov rsi, qword ptr [rbx + E_R]
    lea rdx, [rsp + EV_L]
    lea rcx, [rsp + EV_R]
    call cmp_nodes
    test rax, rax
    jz 132f
133: xor edx, edx
    jmp 134f
132: mov edx, 1
134: test qword ptr [rbx + E_FLAGS], EF_NOT
    jz 135f
    xor edx, 1
135: RET_INT rdx

140: # ISNULL / NOTNULL
    mov rdi, qword ptr [rbx + E_L]
    call _sql_eval
    xor edx, edx
    cmp rax, V_NULL
    sete dl
    test qword ptr [rbx + E_FLAGS], EF_NOT
    jz 141f
    xor edx, 1
141: RET_INT rdx

150: # BETWEEN: L >= R AND L <= X
    EVAL_INTO E_L, EV_L
    EVAL_INTO E_R, EV_R
    mov rdi, qword ptr [rbx + E_L]
    mov rsi, qword ptr [rbx + E_R]
    lea rdx, [rsp + EV_L]
    lea rcx, [rsp + EV_R]
    call cmp_nodes
    mov r13, -1                     # ge: 1 / 0 / -1 (NULL)
    cmp rax, 2
    je 151f
    xor r13d, r13d
    test rax, rax
    setge r13b
151: EVAL_INTO E_X, EV_R
    mov rdi, qword ptr [rbx + E_L]
    mov rsi, qword ptr [rbx + E_X]
    lea rdx, [rsp + EV_L]
    lea rcx, [rsp + EV_R]
    call cmp_nodes
    mov r14, -1
    cmp rax, 2
    je 152f
    xor r14d, r14d
    test rax, rax
    setle r14b
152: mov rdi, r13                   # AND
    mov rsi, r14
    call and3
    jmp 230f                        # NOT flag, -1 → NULL

200: # AND
    mov rdi, qword ptr [rbx + E_L]
    call _sql_truth
    mov r13, rax
    test r13, r13
    jz 201f
    mov rdi, qword ptr [rbx + E_R]
    call _sql_truth
    mov rsi, rax
    mov rdi, r13
    call and3
    jmp 240f
201: RET_INT 0
210: # OR
    mov rdi, qword ptr [rbx + E_L]
    call _sql_truth
    mov r13, rax
    cmp r13, 1
    je 211f
    mov rdi, qword ptr [rbx + E_R]
    call _sql_truth
    cmp rax, 1
    je 211f
    cmp r13, -1
    je 190b
    cmp rax, -1
    je 190b
    RET_INT 0
211: RET_INT 1
220: # NOT
    mov rdi, qword ptr [rbx + E_L]
    call _sql_truth
    cmp rax, -1
    je 190b
    xor rax, 1
    RET_INT rax
230: # rax = 1/0/-1, apply EF_NOT
    cmp rax, -1
    je 190b
    test qword ptr [rbx + E_FLAGS], EF_NOT
    jz 231f
    xor rax, 1
231: RET_INT rax
240: cmp rax, -1
    je 190b
    RET_INT rax

300: # scalar function call — r13 list, r14 argc, r15 argv bytes (rsp
    # moves down by r15); [rbp + EV_X24] argv, X25 index, X26 ctx, X27 mask
    mov r13, qword ptr [rbx + E_LIST]
    mov r14, qword ptr [r13 + L_N]      # argc
    imul r15, r14, SLOT_SIZE
    add r15, 15
    and r15, -16
    sub rsp, r15
    mov qword ptr [rbp + EV_X24], rsp   # argv
    mov qword ptr [rbp + EV_X25], 0
301: mov rax, qword ptr [rbp + EV_X25]
    cmp rax, r14
    jae 302f
    mov rcx, qword ptr [r13 + L_DATA]
    mov rdi, qword ptr [rcx + rax * 8]
    call _sql_eval_st
    mov r8, qword ptr [rbp + EV_X25]
    imul r8, r8, SLOT_SIZE
    add r8, qword ptr [rbp + EV_X24]
    mov qword ptr [r8], rax
    mov qword ptr [r8 + 8], rdx
    mov qword ptr [r8 + 16], rcx
    inc qword ptr [rbp + EV_X25]
    jmp 301b
302: # subtypes: kept for SFF_SUBTYPE functions; otherwise plain arguments,
    # X27 = bit i set when argument i (< 64) had the JSON subtype
    mov qword ptr [rbp + EV_X27], 0
    mov rax, qword ptr [rbx + E_AUX]
    test qword ptr [rax + SF_FLAGS], SFF_SUBTYPE
    jnz 305f
    xor ecx, ecx                    # index
    mov r8, qword ptr [rbp + EV_X24]
    xor r9d, r9d                    # mask
304: cmp rcx, r14
    jae 3045f
    cmp qword ptr [r8], V_JSON
    jne 3041f
    mov qword ptr [r8], V_STR
    cmp rcx, 64
    jae 3041f
    bts r9, rcx
3041: add r8, SLOT_SIZE
    inc rcx
    jmp 304b
3045: mov qword ptr [rbp + EV_X27], r9
305: mov rdi, r13                   # the call's collation: the first
    call list_coll                  # argument that has one
    LDQ rcx, SQT_CTX
    mov qword ptr [rbp + EV_X26], rcx
    mov qword ptr [rcx + CTX_COLL], rax
    mov rax, qword ptr [rbx + E_AUX]
    mov qword ptr [rcx + CTX_FUNC], rax
    mov r8, qword ptr [rax + SF_FUNC]
    mov rdi, qword ptr [rbp + EV_X24]
    mov rsi, r14
    mov rdx, rcx
    call r8
    # SFF_PASS: a result that is a JSON argument as is keeps the subtype
    mov r9, qword ptr [rbp + EV_X27]
    test r9, r9
    jz 307f
    cmp rax, V_STR
    jne 307f
    mov r8, qword ptr [rbx + E_AUX]
    test qword ptr [r8 + SF_FLAGS], SFF_PASS
    jz 307f
    mov r8, qword ptr [rbp + EV_X24]
306: test r9, r9
    jz 307f
    test r9, 1
    jz 3061f
    cmp qword ptr [r8 + 8], rdx
    jne 3061f
    cmp qword ptr [r8 + 16], rcx
    jne 3061f
    mov eax, V_JSON
    jmp 307f
3061: shr r9, 1
    add r8, SLOT_SIZE
    jmp 306b
307: add rsp, r15
    LDQ r8, SQT_CTX
    cmp qword ptr [r8 + CTX_ERR], 0
    jne 991f
    cmp rax, V_FLOAT                # NaN results are NULL
    jne 303f
    movq xmm0, rdx
    ucomisd xmm0, xmm0
    jnp 303f
    RET_NULL
303: LEAVE

320: # aggregate value
    mov r8, qword ptr [rbx + E_AUX2]
    mov rax, qword ptr [r8 + AG_VAL]
    mov rdx, qword ptr [r8 + AG_VAL + 8]
    mov rcx, qword ptr [r8 + AG_VAL + 16]
    LEAVE
330: # window value
    mov r8, qword ptr [rbx + E_AUX2]
    mov rax, qword ptr [r8 + WN_VAL]
    mov rdx, qword ptr [r8 + WN_VAL + 8]
    mov rcx, qword ptr [r8 + WN_VAL + 16]
    LEAVE

400: # + - * / %
    mov rdi, qword ptr [rbx + E_L]
    call _sql_eval
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    call _sql_num
    mov qword ptr [rsp + EV_L], rax
    mov qword ptr [rsp + EV_L + 8], rdx
    mov rdi, qword ptr [rbx + E_R]
    call _sql_eval
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    call _sql_num
    mov qword ptr [rsp + EV_R], rax
    mov qword ptr [rsp + EV_R + 8], rdx
    mov rax, qword ptr [rsp + EV_L]
    mov rcx, qword ptr [rsp + EV_R]
    test rax, rax
    jz 190b
    test rcx, rcx
    jz 190b
    mov r8, qword ptr [rsp + EV_L + 8]
    mov r9, qword ptr [rsp + EV_R + 8]
    cmp rax, V_INT
    jne 420f
    cmp rcx, V_INT
    jne 420f
    # integer arithmetic; overflow falls back to REAL
    cmp r12, OP_ADD
    jne 401f
    mov r10, r8
    add r10, r9
    jo 420f
    RET_INT r10
401: cmp r12, OP_SUB
    jne 402f
    mov r10, r8
    sub r10, r9
    jo 420f
    RET_INT r10
402: cmp r12, OP_MUL
    jne 403f
    mov r10, r8
    imul r10, r9
    jo 420f
    RET_INT r10
403: test r9, r9                    # x / 0, x % 0: NULL
    jz 190b
    cmp r12, OP_DIV
    jne 404f
    cmp r9, -1                      # INT64_MIN / -1 overflows
    jne 4031f
    mov r10, 0x8000000000000000
    cmp r8, r10
    je 420f
4031: mov rax, r8
    cqo
    idiv r9
    RET_INT rax
404: cmp r9, -1                     # % -1 = 0
    jne 4041f
    RET_INT 0
4041: mov rax, r8
    cqo
    idiv r9
    RET_INT rdx
420: # REAL arithmetic
    mov rdi, qword ptr [rsp + EV_L]
    mov rsi, qword ptr [rsp + EV_L + 8]
    xor edx, edx
    call _sql_real
    mov r13, rax
    mov rdi, qword ptr [rsp + EV_R]
    mov rsi, qword ptr [rsp + EV_R + 8]
    xor edx, edx
    call _sql_real
    movq xmm1, rax
    movq xmm0, r13
    cmp r12, OP_ADD
    jne 421f
    addsd xmm0, xmm1
    jmp 430f
421: cmp r12, OP_SUB
    jne 422f
    subsd xmm0, xmm1
    jmp 430f
422: cmp r12, OP_MUL
    jne 423f
    mulsd xmm0, xmm1
    jmp 430f
423: cmp r12, OP_DIV
    jne 424f
    xorpd xmm2, xmm2
    ucomisd xmm1, xmm2              # arm b.eq: ordered and equal
    jp 4231f
    je 190b
4231: divsd xmm0, xmm1
    jmp 430f
424: # % on REALs: the integer parts, as a REAL
    FCVTZS r8, xmm0
    FCVTZS r9, xmm1
    test r9, r9
    jz 190b
    cmp r9, -1
    jne 4241f
    mov r9d, 1
4241: mov rax, r8
    cqo
    idiv r9
    cvtsi2sd xmm0, rdx
430: ucomisd xmm0, xmm0
    jp 190b                         # NaN → NULL
    movq rdx, xmm0
    mov eax, V_FLOAT
    xor ecx, ecx
    LEAVE

450: # ||
    EVAL_INTO E_L, EV_L
    EVAL_INTO E_R, EV_R
    cmp qword ptr [rsp + EV_L], 0
    je 190b
    cmp qword ptr [rsp + EV_R], 0
    je 190b
    mov rdi, qword ptr [rsp + EV_L]
    mov rsi, qword ptr [rsp + EV_L + 8]
    mov rdx, qword ptr [rsp + EV_L + 16]
    call _sql_to_text
    mov qword ptr [rsp + EV_L], rdx     # (ptr, len)
    mov qword ptr [rsp + EV_L + 8], rcx
    mov rdi, qword ptr [rsp + EV_R]
    mov rsi, qword ptr [rsp + EV_R + 8]
    mov rdx, qword ptr [rsp + EV_R + 16]
    call _sql_to_text
    mov qword ptr [rsp + EV_R], rdx
    mov qword ptr [rsp + EV_R + 8], rcx
    mov rdi, qword ptr [rsp + EV_L + 8]
    add rdi, rcx
    inc rdi
    call _sql_alloc
    mov r13, rax
    mov rdi, rax
    mov rsi, qword ptr [rsp + EV_L]
    mov rdx, qword ptr [rsp + EV_L + 8]
    call _mem_copy
    mov rdi, rax
    mov rsi, qword ptr [rsp + EV_R]
    mov rdx, qword ptr [rsp + EV_R + 8]
    call _mem_copy
    mov eax, V_STR
    mov rdx, r13
    mov rcx, qword ptr [rsp + EV_L + 8]
    add rcx, qword ptr [rsp + EV_R + 8]
    LEAVE

470: # & | << >>  — r13 left, r14 right, r15 the shift op
    EVAL_INTO E_L, EV_L
    EVAL_INTO E_R, EV_R
    cmp qword ptr [rsp + EV_L], 0
    je 190b
    cmp qword ptr [rsp + EV_R], 0
    je 190b
    mov rdi, qword ptr [rsp + EV_R]
    mov rsi, qword ptr [rsp + EV_R + 8]
    mov rdx, qword ptr [rsp + EV_R + 16]
    call _sql_int
    mov r14, rax
    mov rdi, qword ptr [rsp + EV_L]
    mov rsi, qword ptr [rsp + EV_L + 8]
    mov rdx, qword ptr [rsp + EV_L + 16]
    call _sql_int
    mov r13, rax
    cmp r12, OP_BITAND
    jne 471f
    mov rdx, r13
    and rdx, r14
    RET_INT rdx
471: cmp r12, OP_BITOR
    jne 472f
    mov rdx, r13
    or rdx, r14
    RET_INT rdx
472: mov r15, r12                   # shifts: a negative count reverses
    test r14, r14
    jns 473f
    neg r14
    cmp r15, OP_SHL
    mov r15d, OP_SHL
    mov r8d, OP_SHR
    cmove r15, r8
473: cmp r14, 64
    jb 475f
    xor edx, edx                    # shifted out entirely
    cmp r15, OP_SHR
    jne 474f
    test r13, r13
    jns 474f
    mov rdx, -1
474: RET_INT rdx
475: mov rcx, r14
    mov rdx, r13
    cmp r15, OP_SHL
    jne 476f
    shl rdx, cl
    RET_INT rdx
476: sar rdx, cl
    RET_INT rdx

500: # unary -
    mov rdi, qword ptr [rbx + E_L]
    call _sql_eval
    test rax, rax
    jz 190b
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    call _sql_num
    cmp rax, V_INT
    jne 502f
    mov r8, 0x8000000000000000
    cmp rdx, r8
    je 501f
    neg rdx
    RET_INT rdx
501: mov rdx, 0x43e0000000000000    # -INT64_MIN = 9.223372036854776e18
    mov eax, V_FLOAT
    xor ecx, ecx
    LEAVE
502: btc rdx, 63
    mov eax, V_FLOAT
    xor ecx, ecx
    LEAVE
510: # ~
    mov rdi, qword ptr [rbx + E_L]
    call _sql_eval
    test rax, rax
    jz 190b
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    call _sql_int
    not rax
    RET_INT rax

600: # [NOT] LIKE / GLOB: like(pattern, string [, escape]); argv = the
    # EV_* slots, r13 argc
    mov rdi, qword ptr [rbx + E_R]
    call _sql_eval
    mov qword ptr [rsp], rax
    mov qword ptr [rsp + 8], rdx
    mov qword ptr [rsp + 16], rcx
    mov rdi, qword ptr [rbx + E_L]
    call _sql_eval
    mov qword ptr [rsp + 24], rax
    mov qword ptr [rsp + 32], rdx
    mov qword ptr [rsp + 40], rcx
    mov r13d, 2
    mov rdi, qword ptr [rbx + E_X]
    test rdi, rdi
    jz 601f
    call _sql_eval
    mov qword ptr [rsp + 48], rax
    mov qword ptr [rsp + 56], rdx
    mov qword ptr [rsp + 64], rcx
    mov r13d, 3
601: mov rdi, rsp
    mov rsi, r13
    LDQ rdx, SQT_CTX
    test qword ptr [rbx + E_FLAGS], EF_GLOB
    jnz 602f
    call _sqlf_like
    jmp 603f
602: call _sqlf_glob
603: LDQ r8, SQT_CTX
    cmp qword ptr [r8 + CTX_ERR], 0
    jne 991f
    test rax, rax
    jz 190b
    mov rax, rdx
    jmp 230b

700: # [NOT] IN (list) — r13 list, r14 n, r15 index;
    # [rbp + EV_X24] saw NULL, X25 the item node
    mov rdi, qword ptr [rbx + E_L]
    call _sql_eval
    mov qword ptr [rsp + EV_L], rax
    mov qword ptr [rsp + EV_L + 8], rdx
    mov qword ptr [rsp + EV_L + 16], rcx
    mov r13, qword ptr [rbx + E_LIST]
    mov r14, qword ptr [r13 + L_N]
    test r14, r14
    jz 711f                         # x IN () is false, even for NULL
    cmp qword ptr [rsp + EV_L], 0
    je 190b
    xor r15d, r15d                  # index
    mov qword ptr [rbp + EV_X24], 0     # saw NULL
701: cmp r15, r14
    jae 710f
    mov rax, qword ptr [r13 + L_DATA]
    mov rdi, qword ptr [rax + r15 * 8]
    mov qword ptr [rbp + EV_X25], rdi
    inc r15
    call _sql_eval
    mov qword ptr [rsp + EV_R], rax
    mov qword ptr [rsp + EV_R + 8], rdx
    mov qword ptr [rsp + EV_R + 16], rcx
    test rax, rax
    jnz 702f
    mov qword ptr [rbp + EV_X24], 1
    jmp 701b
702: mov rdi, qword ptr [rbx + E_L]
    mov rsi, qword ptr [rbp + EV_X25]
    lea rdx, [rsp + EV_L]
    lea rcx, [rsp + EV_R]
    call cmp_nodes
    test rax, rax
    jnz 701b
    mov eax, 1                      # found
    jmp 230b
710: mov rax, -1
    cmp qword ptr [rbp + EV_X24], 0
    jne 230b
711: xor eax, eax
    jmp 230b

750: # [NOT] IN (SELECT ...) — r13 ROWSET, r14 rows, r15 index;
    # [rbp + EV_X24] saw NULL, X25 subquery expr, X26 aff, X27 coll
    mov rdi, qword ptr [rbx + E_L]
    cmp qword ptr [rdi + E_OP], OP_VECTOR
    jne 753f
    mov rdi, rbx                    # (a, b) IN (SELECT x, y ...)
    call vec_in
    jmp 230b
753: call _sql_eval
    mov qword ptr [rsp + EV_L], rax
    mov qword ptr [rsp + EV_L + 8], rdx
    mov qword ptr [rsp + EV_L + 16], rcx
    mov rdi, qword ptr [rbx + E_AUX]
    mov rsi, -1
    call _sql_exec_subq
    mov r13, rax                    # ROWSET*
    mov rdi, qword ptr [rbx + E_AUX]
    call subq_one_col
    mov r14, qword ptr [r13 + RS_N]
    test r14, r14
    jz 711b
    cmp qword ptr [rsp + EV_L], 0
    je 190b
    mov rdi, qword ptr [rbx + E_L]  # affinity: LHS vs the subquery column
    mov rsi, qword ptr [rbx + E_AUX]
    call subq_first_expr
    mov rsi, rax
    mov qword ptr [rbp + EV_X25], rax
    mov rdi, qword ptr [rbx + E_L]
    call _sql_cmp_aff
    mov qword ptr [rbp + EV_X26], rax
    mov rdi, qword ptr [rbx + E_L]
    mov rsi, qword ptr [rbp + EV_X25]
    call _sql_cmp_coll
    mov qword ptr [rbp + EV_X27], rax
    xor r15d, r15d
    mov qword ptr [rbp + EV_X24], 0
751: cmp r15, r14
    jae 710b
    mov rax, qword ptr [r13 + RS_ROWS]
    mov rsi, qword ptr [rax + r15 * 8]  # row: column 0
    inc r15
    cmp qword ptr [rsi], 0
    jne 752f
    mov qword ptr [rbp + EV_X24], 1
    jmp 751b
752: lea rdi, [rsp + EV_L]
    mov rdx, qword ptr [rbp + EV_X26]
    mov rcx, qword ptr [rbp + EV_X27]
    call _sql_cmp_vals
    test rax, rax
    jnz 751b
    mov eax, 1
    jmp 230b

800: # CASE — r13 list, r14 n, r15 index; [rbp + EV_X24] the WHEN node
    mov r13, qword ptr [rbx + E_LIST]
    mov r14, qword ptr [r13 + L_N]
    xor r15d, r15d
    mov rdi, qword ptr [rbx + E_L]
    test rdi, rdi
    jz 810f
    call _sql_eval                  # CASE base WHEN v THEN r
    mov qword ptr [rsp + EV_L], rax
    mov qword ptr [rsp + EV_L + 8], rdx
    mov qword ptr [rsp + EV_L + 16], rcx
801: cmp r15, r14
    jae 820f
    mov rax, qword ptr [r13 + L_DATA]
    mov rdi, qword ptr [rax + r15 * 8]
    mov qword ptr [rbp + EV_X24], rdi
    cmp qword ptr [rsp + EV_L], 0
    je 802f
    call _sql_eval
    mov qword ptr [rsp + EV_R], rax
    mov qword ptr [rsp + EV_R + 8], rdx
    mov qword ptr [rsp + EV_R + 16], rcx
    test rax, rax
    jz 802f
    mov rdi, qword ptr [rbx + E_L]
    mov rsi, qword ptr [rbp + EV_X24]
    lea rdx, [rsp + EV_L]
    lea rcx, [rsp + EV_R]
    call cmp_nodes
    test rax, rax
    jz 830f
802: add r15, 2
    jmp 801b
810: cmp r15, r14                   # CASE WHEN cond THEN r
    jae 820f
    mov rax, qword ptr [r13 + L_DATA]
    mov rdi, qword ptr [rax + r15 * 8]
    call _sql_truth
    cmp rax, 1
    je 830f
    add r15, 2
    jmp 810b
820: mov rdi, qword ptr [rbx + E_X]
    test rdi, rdi
    jz 190b
    call _sql_eval_st
    LEAVE
830: inc r15
    mov rax, qword ptr [r13 + L_DATA]
    mov rdi, qword ptr [rax + r15 * 8]
    call _sql_eval_st
    LEAVE

850: # CAST: AS TEXT keeps a JSON value (and its subtype) as it is
    mov rdi, qword ptr [rbx + E_L]
    call _sql_eval_st
    mov r8, qword ptr [rbx + E_AUX]
    cmp rax, V_JSON
    jne 851f
    cmp r8, AFF_TEXT
    je 852f
    mov eax, V_STR
851: mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    mov rcx, r8
    call _sql_cast
852: LEAVE
860: # COLLATE: the value itself
    mov rdi, qword ptr [rbx + E_L]
    call _sql_eval_st
    LEAVE
870: # parameter
    LDQ rax, SQT_STMT
    test rax, rax
    jz 190b
    mov rcx, qword ptr [rbx + E_AUX]
    cmp rcx, qword ptr [rax + ST_NPARAM]
    ja 190b
    mov r8, qword ptr [rax + ST_PARAMS]
    test r8, r8
    jz 190b
    imul rcx, rcx, SLOT_SIZE
    add r8, rcx
    mov rax, qword ptr [r8]
    mov rdx, qword ptr [r8 + 8]
    mov rcx, qword ptr [r8 + 16]
    LEAVE

900: # scalar subquery (its value keeps a subtype, unless sorted / deduped)
    mov rdi, qword ptr [rbx + E_AUX]
    mov rsi, SLF_ST_ALL
    call _sql_mark_st
    mov rdi, qword ptr [rbx + E_AUX]
    mov esi, 1
    call _sql_exec_subq
    mov r13, rax
    mov rdi, qword ptr [rbx + E_AUX]
    call subq_one_col
    cmp qword ptr [r13 + RS_N], 0
    je 190b
    mov r8, qword ptr [r13 + RS_ROWS]
    mov r8, qword ptr [r8]
    mov rax, qword ptr [r8]
    mov rdx, qword ptr [r8 + 8]
    mov rcx, qword ptr [r8 + 16]
    LEAVE
920: # EXISTS
    mov rdi, qword ptr [rbx + E_AUX]
    mov esi, 1
    call _sql_exec_subq
    xor edx, edx
    cmp qword ptr [rax + RS_N], 0
    setne dl
    RET_INT rdx

990: LA rdi, l_rowvalue
    call _sql_throw
991: LDQ r8, SQT_CTX                # a function reported an error
    mov rsi, qword ptr [r8 + CTX_ERR]
    mov rdi, qword ptr [r8 + CTX_ERRCODE]
    call _sql_throw_code

# 1/0/-1 and3(a, b) — leaf; three-valued AND
and3:
    test rdi, rdi
    jz 1f
    test rsi, rsi
    jz 1f
    cmp rdi, -1
    je 2f
    cmp rsi, -1
    je 2f
    mov eax, 1
    ret
1:  xor eax, eax
    ret
2:  mov rax, -1
    ret

# fn list_coll(list) — collation of the first expression that has one
# rbx list, r12 index
list_coll:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    xor r12d, r12d
1:  cmp r12, qword ptr [rbx + L_N]
    jae 8f
    mov rax, qword ptr [rbx + L_DATA]
    mov rdi, qword ptr [rax + r12 * 8]
    call _sql_expr_coll
    test rax, rax
    jnz 9f
    inc r12
    jmp 1b
8:  xor eax, eax
9:  add rsp, 8
    pop r12
    pop rbx
    ret

# node* subq_first_expr(lhs, sel) — leaf; the subquery's first result expression
subq_first_expr:
    mov rax, rsi
1:  mov rcx, qword ptr [rax + SL_PRIOR]
    test rcx, rcx
    jz 2f
    mov rax, rcx
    jmp 1b
2:  mov rcx, qword ptr [rax + SL_COLS]
    mov rcx, qword ptr [rcx + L_DATA]
    mov rcx, qword ptr [rcx]
    mov rax, qword ptr [rcx + RC_EXPR]
    ret

# long vec_in(node) — (a, b, ...) IN (SELECT ...): 1 found, 0 not, -1 NULL
# rbx node, r12 LHS list, r13 n, r14 the LHS values, r15 index;
# locals: x24 ROWSET, x25 NULL seen, x26 row, x27 column, x28 a NULL in
# this row, VI_L / VI_R the pair's slots, VI_T the subquery expr / affinity
.equ VI_X24, 0
.equ VI_X25, 8
.equ VI_X26, 16
.equ VI_X27, 24
.equ VI_X28, 32
.equ VI_L, 40
.equ VI_R, 48
.equ VI_T, 56
vec_in:
    ENTER 64
    mov rbx, rdi
    mov rax, qword ptr [rbx + E_L]
    mov r12, qword ptr [rax + E_LIST]
    mov r13, qword ptr [r12 + L_N]      # n
    imul rdi, r13, SLOT_SIZE
    call _sql_alloc
    mov r14, rax                    # the LHS values
    xor r15d, r15d
1:  cmp r15, r13
    jae 2f
    mov rax, qword ptr [r12 + L_DATA]
    mov rdi, qword ptr [rax + r15 * 8]
    call _sql_eval
    imul r8, r15, SLOT_SIZE
    add r8, r14
    mov qword ptr [r8], rax
    mov qword ptr [r8 + 8], rdx
    mov qword ptr [r8 + 16], rcx
    inc r15
    jmp 1b
2:  mov rdi, qword ptr [rbx + E_AUX]
    mov rsi, -1
    call _sql_exec_subq
    mov qword ptr [rsp + VI_X24], rax   # ROWSET*
    mov rax, qword ptr [rbx + E_AUX]
    mov rax, qword ptr [rax + SL_NCOL]
    cmp rax, r13
    jne 90f
    mov qword ptr [rsp + VI_X25], 0     # NULL seen
    mov qword ptr [rsp + VI_X26], 0     # row
3:  mov rax, qword ptr [rsp + VI_X24]
    mov rcx, qword ptr [rsp + VI_X26]
    cmp rcx, qword ptr [rax + RS_N]
    jae 8f
    mov qword ptr [rsp + VI_X27], 0     # column
    mov qword ptr [rsp + VI_X28], 0     # a NULL in this row
4:  mov rcx, qword ptr [rsp + VI_X27]
    cmp rcx, r13
    jae 6f
    imul r8, rcx, SLOT_SIZE
    lea rdi, [r14 + r8]
    mov rax, qword ptr [rsp + VI_X24]
    mov rax, qword ptr [rax + RS_ROWS]
    mov rdx, qword ptr [rsp + VI_X26]
    mov rax, qword ptr [rax + rdx * 8]
    lea rsi, [rax + r8]
    cmp qword ptr [rdi], 0
    je 41f
    cmp qword ptr [rsi], 0
    jne 42f
41: mov qword ptr [rsp + VI_X28], 1
    jmp 5f
42: mov qword ptr [rsp + VI_L], rdi
    mov qword ptr [rsp + VI_R], rsi
    mov rax, qword ptr [r12 + L_DATA]   # affinity / collation of the pair
    mov rdi, qword ptr [rax + rcx * 8]
    mov rsi, qword ptr [rbx + E_AUX]
    mov rdx, rcx
    call subq_expr
    mov qword ptr [rsp + VI_T], rax
    mov rsi, rax
    mov rax, qword ptr [r12 + L_DATA]
    mov rcx, qword ptr [rsp + VI_X27]
    mov rdi, qword ptr [rax + rcx * 8]
    call _sql_cmp_aff
    mov rsi, qword ptr [rsp + VI_T]
    mov qword ptr [rsp + VI_T], rax
    mov rax, qword ptr [r12 + L_DATA]
    mov rcx, qword ptr [rsp + VI_X27]
    mov rdi, qword ptr [rax + rcx * 8]
    call _sql_cmp_coll
    mov rcx, rax
    mov rdx, qword ptr [rsp + VI_T]
    mov rdi, qword ptr [rsp + VI_L]
    mov rsi, qword ptr [rsp + VI_R]
    call _sql_cmp_vals
    test rax, rax
    jnz 7f                          # a mismatch: the next row
5:  inc qword ptr [rsp + VI_X27]
    jmp 4b
6:  cmp qword ptr [rsp + VI_X28], 0
    je 9f                           # every pair equal: found
    mov qword ptr [rsp + VI_X25], 1
7:  inc qword ptr [rsp + VI_X26]
    jmp 3b
8:  mov rax, qword ptr [rsp + VI_X25]   # not found: NULL when a NULL was seen
    neg rax
    LEAVE
9:  mov eax, 1
    LEAVE
90: mov rdi, rax                    # "sub-select returns N columns - expected n"
    call _sql_int_text
    mov rsi, rax
    LA rdi, l_subcols1
    LA rcx, l_subcols3
    call _sql_msg
    mov r14, rax
    mov rdi, r13
    call _sql_int_text
    mov rsi, rax
    mov rdi, r14
    LA rcx, l_empty
    call _sql_msg
    mov rdi, rax
    call _sql_throw

# expr* subq_expr(lhs, sel, k) — leaf: result expression k of the leftmost core
subq_expr:
    mov rax, rsi
1:  mov rcx, qword ptr [rax + SL_PRIOR]
    test rcx, rcx
    jz 2f
    mov rax, rcx
    jmp 1b
2:  mov rcx, qword ptr [rax + SL_COLS]
    mov rcx, qword ptr [rcx + L_DATA]
    mov rcx, qword ptr [rcx + rdx * 8]
    mov rax, qword ptr [rcx + RC_EXPR]
    ret

# void subq_one_col(sel) — "sub-select returns N columns - expected 1"
subq_one_col:
    mov rax, qword ptr [rdi + SL_NCOL]
    cmp rax, 1
    jne 1f
    ret
1:  sub rsp, 8
    mov rdi, rax
    call _sql_int_text
    mov rsi, rax
    LA rdi, l_subcols1
    LA rcx, l_subcols2
    call _sql_msg
    mov rdi, rax
    call _sql_throw
