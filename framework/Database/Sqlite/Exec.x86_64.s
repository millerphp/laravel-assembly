# ============================================================================
#  SQL execution (x86-64 port of Exec.arm64.s) — runs a resolved SELECT into
#  a ROWSET: the nested-loop join over the FROM items (b-tree cursors, index
#  seeks, materialized subqueries / views / CTEs, table-valued functions, the
#  lazy recursive-CTE queue), LEFT / RIGHT / FULL null extension, WHERE,
#  aggregates (streaming, or GROUP BY over sorted stage rows), HAVING,
#  window functions (Window.<arch>.s), DISTINCT, ORDER BY (a stable sort),
#  LIMIT / OFFSET, compound operators.
#  Contract: framework/View/ENGINE.md, "SQL engine"; layouts: sql.inc.
#
#    ROWSET*  _sql_run(sel)                  the whole statement's rows
#    ROWSET*  _sql_exec_subq(sel, mode)      mode 1: the first row is enough
#    void     _sql_project(sel)              one result row (Window)
#    void     _sql_snap_restore(sel, snap)   SR_ROW of every source → snapshot
#    slots*   _sql_snap_take(sel)
#    void     _sql_msort(ptrs, n, ks)        stable sort of row pointers
#    -1/0/1   _sql_row_cmp(a, b, ks)         (full 64-bit in rax)
#    rax      _sql_agg_step(ag) / void _sql_agg_final(ag) / _sql_agg_reset(ag)
#    ROWSET*  _sql_win_stage(sel)
#    void     _sql_guard()                   the runaway-query guard
#    void     _sql_mark_st(sel, SLF_ST_*)    let the subquery's results keep subtypes
#
#  Register mapping: arm x19..x23 → rbx, r12..r15 unless noted; the extra
#  callee-saved registers live in ENTER locals, noted per routine. Every
#  external callee is assumed to clobber all caller-saved registers.
# ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"
.include "sqlthread.inc"

.equ RUN_NOORDER, 1                 # run_core: ORDER BY / LIMIT not this core's
.equ GUARD_STEPS, 100000000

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

# store (rax, rdx, rcx) into the slot at \p
.macro STSLOT p
    mov qword ptr [\p], rax
    mov qword ptr [\p + 8], rdx
    mov qword ptr [\p + 16], rcx
.endm

# (t,a,b) result in rax, rdx, rcx → arguments rdi, rsi, rdx
.macro TAB_ARGS
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
.endm

SECTION_CSTRING
l_mismatch:  .asciz "datatype mismatch"
l_interrupt: .asciz "interrupted"
l_nomem:     .asciz "out of memory"
l_min:       .asciz "min"
l_max:       .asciz "max"

SECTION_TEXT

# void _sql_guard()
FN _sql_guard
    LDQ rax, SQT_CTX
    mov rcx, qword ptr [rax + CTX_STEPS]
    inc rcx
    mov qword ptr [rax + CTX_STEPS], rcx
    cmp rcx, GUARD_STEPS
    ja 1f
    ret
1:  mov edi, SQ_INTERRUPT
    LA rsi, l_interrupt
    jmp _sql_throw_code

# void bt_check(err rdi) — a storage error becomes the statement's error.
# err == 0: returns with every register intact.
bt_check:
    test rdi, rdi
    jnz 1f
    ret
1:  push rbx                        # (aligns rsp for the calls)
    mov rbx, rdi
    call _sq_errstr
    mov rsi, rax
    mov rdi, rbx
    call _sql_throw_code

# --------------------------------------------------------------------------
#  entry points
# --------------------------------------------------------------------------

# ROWSET* _sql_run(sel)
FN _sql_run
    mov rsi, -1
    xor edx, edx
    jmp run_sel

# ROWSET* _sql_exec_subq(sel, mode)
#   rbx sel (x19), r12 mode (x20)
FN _sql_exec_subq
    ENTER
    mov rbx, rdi
    mov r12, rsi
    test qword ptr [rbx + SL_FLAGS], SLF_CORREL
    jnz 1f
    mov rax, qword ptr [rbx + SL_RESULT]
    test rax, rax
    jz 1f
    mov rcx, qword ptr [rbx + SL_GEN]
    SQLT r11
    cmp rcx, qword ptr [r11 + SQT_GEN]
    je 9f
1:  mov rdi, rbx
    mov rsi, r12
    xor edx, edx
    call run_sel
    test qword ptr [rbx + SL_FLAGS], SLF_CORREL
    jnz 9f
    mov qword ptr [rbx + SL_RESULT], rax
    LDQ rcx, SQT_GEN
    mov qword ptr [rbx + SL_GEN], rcx
9:  LEAVE

# void _sql_mark_st(sel, flag) — leaf. Which subquery results keep a JSON
# subtype (SQLite: the ones that are not stored in between): flag
# SLF_ST_ALL (scalar subquery) on every core, unless ORDER BY or a compound
# operator other than UNION ALL; SLF_ST_COL (FROM subquery / view / CTE:
# SQLite flattens it, so bare columns pass through) also not with DISTINCT,
# aggregates or windows.
FN _sql_mark_st
    cmp qword ptr [rdi + SL_ORDER], 0
    jne 9f
    mov rax, rdi
1:  mov rcx, qword ptr [rax + SL_FLAGS]
    test rcx, rsi
    jnz 9f                          # decided before
    cmp rsi, SLF_ST_COL
    jne 2f
    test rcx, (SLF_DISTINCT | SLF_AGG | SLF_WINDOW)
    jnz 9f
2:  mov rdx, qword ptr [rax + SL_PRIOR]
    test rdx, rdx
    jz 3f
    cmp qword ptr [rax + SL_OP], CO_UNIONALL
    jne 9f
    mov rax, rdx
    jmp 1b
3:  mov rax, rdi
4:  or qword ptr [rax + SL_FLAGS], rsi
    mov rax, qword ptr [rax + SL_PRIOR]
    test rax, rax
    jnz 4b
9:  ret

# ROWSET* run_cached(sel) — whole result, cached unless correlated
run_cached:
    mov rsi, -1
    jmp _sql_exec_subq

# ROWSET* run_sel(sel, cap, flags)
run_sel:
    cmp qword ptr [rdi + SL_PRIOR], 0
    je run_core
    jmp run_compound

# --------------------------------------------------------------------------
#  LIMIT / OFFSET
# --------------------------------------------------------------------------

# int limit_value(expr) — the value as an integer: NUMERIC affinity, must
# end up an INTEGER ("datatype mismatch")
limit_value:
    sub rsp, 8
    call _sql_eval
    TAB_ARGS
    mov ecx, AFF_NUMERIC
    call _sql_affinity
    cmp rax, V_FLOAT                # an integral REAL is fine
    jne 2f
    movq xmm0, rdx
    FCVTZS rcx, xmm0
    cvtsi2sd xmm1, rcx
    ucomisd xmm0, xmm1
    jp 1f
    jne 1f
    mov rdx, rcx
    mov eax, V_INT
2:  cmp rax, V_INT
    jne 1f
    mov rax, rdx
    add rsp, 8
    ret
1:  mov edi, 20
    LA rsi, l_mismatch
    call _sql_throw_code

# void eval_limits(sel, cap) — SL_LIMV (-1 = none) / SL_OFFV; cap ≥ 0 caps
# the rows wanted after the offset
#   rbx sel (x19), r12 cap (x20), r13 limit (x21), r14 offset (x22)
eval_limits:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, -1
    xor r14d, r14d
    mov rdi, qword ptr [rbx + SL_LIMIT]
    test rdi, rdi
    jz 1f
    call limit_value
    mov r13, rax
    test r13, r13
    jns 1f
    mov r13, -1
1:  mov rdi, qword ptr [rbx + SL_OFFSET]
    test rdi, rdi
    jz 2f
    call limit_value
    mov r14, rax
    test r14, r14
    jns 2f
    xor r14d, r14d
2:  test r12, r12                   # the caller's cap
    js 3f
    test r13, r13
    js 21f
    cmp r13, r12
    jbe 3f
21: mov r13, r12
3:  mov qword ptr [rbx + SL_LIMV], r13
    mov qword ptr [rbx + SL_OFFV], r14
    LEAVE

# void slice_rows(rs, off, lim) — leaf
slice_rows:
    mov rax, qword ptr [rdi + RS_N]
    cmp rsi, rax
    cmova rsi, rax
    mov rcx, rax
    sub rcx, rsi                    # rows after the offset
    test rdx, rdx
    js 1f
    cmp rdx, rcx
    cmovb rcx, rdx
1:  mov r8, qword ptr [rdi + RS_ROWS]
    mov qword ptr [rdi + RS_N], rcx
    test rsi, rsi
    jz 3f
    xor r9d, r9d
2:  cmp r9, rcx
    jae 3f
    lea r10, [r9 + rsi]
    mov r10, qword ptr [r8 + r10 * 8]
    mov qword ptr [r8 + r9 * 8], r10
    inc r9
    jmp 2b
3:  ret

# --------------------------------------------------------------------------
#  sorting
# --------------------------------------------------------------------------

# -1/0/1 _sql_row_cmp(a, b, ks)
#   rbx a (x19), r12 b (x20), r13 ks (x21), r14 n (x22), r15 entry (x23);
#   [rsp] flags (x24)
FN _sql_row_cmp
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, qword ptr [r13 + KS_N]
    lea r15, [r13 + KS_E]
1:  test r14, r14
    jz 8f
    imul rax, qword ptr [r15 + KSE_COL], SLOT_SIZE
    lea rdi, [rbx + rax]
    lea rsi, [r12 + rax]
    mov r8, qword ptr [r15 + KSE_FLAGS]
    mov qword ptr [rsp], r8
    mov r9, qword ptr [rdi]
    mov r10, qword ptr [rsi]
    xor ecx, ecx                    # a NULL (V_UNDEF counts as NULL)
    lea r11, [r9 + 1]
    cmp r11, 1
    setbe cl
    xor edx, edx                    # b NULL
    lea r11, [r10 + 1]
    cmp r11, 1
    setbe dl
    mov eax, ecx
    or eax, edx
    jz 4f
    test ecx, edx
    jnz 7f                          # both NULL
    # NULLs first ascending, last descending, unless told otherwise
    xor r11d, r11d
    test r8, OTF_DESC
    sete r11b                       # nulls first?
    test r8, OTF_NULLSFIRST
    jz 2f
    mov r11d, 1
2:  test r8, OTF_NULLSLAST
    jz 3f
    xor r11d, r11d
3:  mov eax, 1                      # a NULL: first when nulls first
    test r11, r11
    jz 31f
    neg rax
31: test ecx, ecx
    jnz 9f
    neg rax                         # b NULL: the other way round
    jmp 9f
4:  mov rdx, qword ptr [r15 + KSE_COLL]
    call _sql_cmp                   # (subtypes ignored)
    movsxd rax, eax
    test rax, rax
    jz 7f
    test qword ptr [rsp], OTF_DESC
    jz 9f
    neg rax
    jmp 9f
7:  add r15, KSE_SIZE
    dec r14
    jmp 1b
8:  xor eax, eax
9:  LEAVE

# void _sql_msort(ptrs, n, ks) — stable merge sort (bottom-up)
#   rbx ptrs (x19), r12 tmp (x22), r13 i (x27), r14 j (x28), r15 k;
#   [rsp] n (x20), [rsp+8] ks (x21), [rsp+16] width (x23), [rsp+24] lo (x24),
#   [rsp+32] mid (x25), [rsp+40] hi (x26)
FN _sql_msort
    ENTER 48
    mov rbx, rdi
    mov qword ptr [rsp], rsi
    mov qword ptr [rsp + 8], rdx
    cmp rsi, 2
    jb 99f
    lea rdi, [rsi * 8]
    call _sql_alloc
    mov r12, rax
    mov qword ptr [rsp + 16], 1
1:  mov rax, qword ptr [rsp + 16]
    cmp rax, qword ptr [rsp]
    jae 99f
    mov qword ptr [rsp + 24], 0
2:  mov rax, qword ptr [rsp + 24]
    mov rcx, qword ptr [rsp]
    cmp rax, rcx
    jae 8f
    add rax, qword ptr [rsp + 16]   # mid
    cmp rax, rcx
    cmova rax, rcx
    mov qword ptr [rsp + 32], rax
    add rax, qword ptr [rsp + 16]   # hi
    cmp rax, rcx
    cmova rax, rcx
    mov qword ptr [rsp + 40], rax
    # merge [lo,mid) [mid,hi) into tmp[lo..hi)
    mov r13, qword ptr [rsp + 24]
    mov r14, qword ptr [rsp + 32]
    mov r15, r13
3:  cmp r13, qword ptr [rsp + 32]
    jae 5f
    cmp r14, qword ptr [rsp + 40]
    jae 4f
    mov rdi, qword ptr [rbx + r14 * 8]
    mov rsi, qword ptr [rbx + r13 * 8]
    mov rdx, qword ptr [rsp + 8]
    call _sql_row_cmp
    test rax, rax
    jns 4f                          # b < a: take b
    mov rax, qword ptr [rbx + r14 * 8]
    mov qword ptr [r12 + r15 * 8], rax
    inc r14
    inc r15
    jmp 3b
4:  mov rax, qword ptr [rbx + r13 * 8]
    mov qword ptr [r12 + r15 * 8], rax
    inc r13
    inc r15
    jmp 3b
5:  cmp r14, qword ptr [rsp + 40]
    jae 6f
    mov rax, qword ptr [rbx + r14 * 8]
    mov qword ptr [r12 + r15 * 8], rax
    inc r14
    inc r15
    jmp 5b
6:  mov rax, qword ptr [rsp + 40]
    mov qword ptr [rsp + 24], rax
    jmp 2b
8:  xor ecx, ecx                    # copy back
81: cmp rcx, qword ptr [rsp]
    jae 82f
    mov rax, qword ptr [r12 + rcx * 8]
    mov qword ptr [rbx + rcx * 8], rax
    inc rcx
    jmp 81b
82: shl qword ptr [rsp + 16], 1
    jmp 1b
99: LEAVE

# KS* ks_all(ncol, colls*) — every column ascending with its collation
#   rbx ncol (x19), r12 colls (x20)
ks_all:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    imul rdi, rbx, KSE_SIZE
    add rdi, KS_E
    call _sql_alloc
    mov qword ptr [rax + KS_N], rbx
    xor ecx, ecx
    lea rdx, [rax + KS_E]
1:  cmp rcx, rbx
    jae 9f
    mov qword ptr [rdx + KSE_COL], rcx
    xor r8d, r8d
    test r12, r12
    jz 2f
    mov r8, qword ptr [r12 + rcx * 8]
2:  mov qword ptr [rdx + KSE_COLL], r8
    add rdx, KSE_SIZE
    inc rcx
    jmp 1b
9:  LEAVE

# fn norm_coll(fn rax) → rax — leaf (clobbers rcx): BINARY is 0
norm_coll:
    LA rcx, _coll_binary
    cmp rax, rcx
    jne 1f
    xor eax, eax
1:  ret

# KS* order_ks(sel, ncol) — ORDER BY over output rows: OT_COL or the hidden
# key columns after ncol
#   rbx sel (x19), r12 ncol (x20), r13 ORDER BY (x21), r14 n (x22),
#   r15 entry (x24); [rsp] ks (x23), [rsp+8] term (x25), [rsp+16] next
#   hidden column (x26)
order_ks:
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, qword ptr [rbx + SL_ORDER]
    mov r14, qword ptr [r13 + L_N]
    imul rdi, r14, KSE_SIZE
    add rdi, KS_E
    call _sql_alloc
    mov qword ptr [rsp], rax
    mov qword ptr [rax + KS_N], r14
    lea r15, [rax + KS_E]
    mov qword ptr [rsp + 8], 0
    mov qword ptr [rsp + 16], r12
1:  mov rcx, qword ptr [rsp + 8]
    cmp rcx, r14
    jae 9f
    mov rax, qword ptr [r13 + L_DATA]
    mov rax, qword ptr [rax + rcx * 8]  # OT*
    mov rdx, qword ptr [rax + OT_FLAGS]
    mov qword ptr [r15 + KSE_FLAGS], rdx
    mov rdx, qword ptr [rax + OT_COL]
    test rdx, rdx
    jns 2f
    mov rcx, qword ptr [rsp + 16]
    mov qword ptr [r15 + KSE_COL], rcx
    inc rcx
    mov qword ptr [rsp + 16], rcx
    mov rdi, qword ptr [rax + OT_EXPR]
    call _sql_expr_coll
    call norm_coll
    mov qword ptr [r15 + KSE_COLL], rax
    jmp 5f
2:  mov qword ptr [r15 + KSE_COL], rdx
    mov rdi, qword ptr [rax + OT_EXPR]  # an explicit COLLATE on the term wins
    cmp qword ptr [rdi + E_OP], OP_COLLATE
    jne 3f
    call _sql_expr_coll
    call norm_coll
    mov qword ptr [r15 + KSE_COLL], rax
    jmp 5f
3:  mov rcx, qword ptr [rbx + SL_RCOLL]
    xor eax, eax
    test rcx, rcx
    jz 4f
    mov rax, qword ptr [rcx + rdx * 8]
4:  call norm_coll
    mov qword ptr [r15 + KSE_COLL], rax
5:  add r15, KSE_SIZE
    inc qword ptr [rsp + 8]
    jmp 1b
9:  mov rax, qword ptr [rsp]
    LEAVE

# int count_hidden(sel) — leaf: ORDER BY terms that need their own key column
count_hidden:
    mov rcx, qword ptr [rdi + SL_ORDER]
    xor eax, eax
    test rcx, rcx
    jz 9f
    mov rdx, qword ptr [rcx + L_N]
    mov rcx, qword ptr [rcx + L_DATA]
1:  test rdx, rdx
    jz 9f
    mov r8, qword ptr [rcx]
    add rcx, 8
    cmp qword ptr [r8 + OT_COL], 0
    jge 2f
    inc rax
2:  dec rdx
    jmp 1b
9:  ret

# void dedupe(rs, ncol, colls*) — keep the first of equal rows, in order.
# The sorted copy is stable, so each run's first element is the one to
# keep; the kept pointers are sorted by address and the original list is
# filtered by membership.
#   rbx rs (x19), r12 ncol / later out (x20 / x28), r13 colls / later in
#   (x21), r14 n (x22), r15 ks (x23); [rsp] sorted (x24), [rsp+8] keep flags
#   (x25), [rsp+16] i / kept count (x26), [rsp+24] rows (x27)
dedupe:
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, qword ptr [rbx + RS_N]
    cmp r14, 2
    jb 99f
    mov rdi, r12
    mov rsi, r13
    call ks_all
    mov r15, rax
    lea rdi, [r14 * 8]              # copy of the row pointers, sorted
    call _sql_alloc
    mov qword ptr [rsp], rax
    mov rdi, rax
    mov rsi, qword ptr [rbx + RS_ROWS]
    lea rdx, [r14 * 8]
    call _mem_copy
    mov rdi, qword ptr [rsp]
    mov rsi, r14
    mov rdx, r15
    call _sql_msort
    mov rdi, r14
    call _sql_alloc                 # keep flags per sorted position
    mov qword ptr [rsp + 8], rax
    mov byte ptr [rax], 1
    mov qword ptr [rsp + 16], 1
1:  mov rcx, qword ptr [rsp + 16]
    cmp rcx, r14
    jae 2f
    mov rax, qword ptr [rsp]
    mov rdi, qword ptr [rax + rcx * 8]
    mov rsi, qword ptr [rax + rcx * 8 - 8]
    mov rdx, r15
    call _sql_row_cmp
    mov rcx, qword ptr [rsp + 16]
    mov rdx, qword ptr [rsp + 8]
    test rax, rax
    setne byte ptr [rdx + rcx]
    inc rcx
    mov qword ptr [rsp + 16], rcx
    jmp 1b
2:  xor ecx, ecx                    # kept count
    xor edx, edx
    mov r8, qword ptr [rsp]
    mov r9, qword ptr [rsp + 8]
3:  cmp rdx, r14
    jae 4f
    cmp byte ptr [r9 + rdx], 0
    je 31f
    mov rax, qword ptr [r8 + rdx * 8]
    mov qword ptr [r8 + rcx * 8], rax
    inc rcx
31: inc rdx
    jmp 3b
4:  mov qword ptr [rsp + 16], rcx
    mov rdi, r8                     # numeric sort of the kept pointers
    mov rsi, rcx
    call ptr_sort
    mov rax, qword ptr [rbx + RS_ROWS]
    mov qword ptr [rsp + 24], rax
    xor r12d, r12d                  # out
    xor r13d, r13d                  # in
5:  cmp r13, r14
    jae 6f
    mov rax, qword ptr [rsp + 24]
    mov rdi, qword ptr [rax + r13 * 8]
    mov rsi, qword ptr [rsp]
    mov rdx, qword ptr [rsp + 16]
    call ptr_find
    test rax, rax
    jz 51f
    mov rcx, qword ptr [rsp + 24]
    mov rax, qword ptr [rcx + r13 * 8]
    mov qword ptr [rcx + r12 * 8], rax
    inc r12
51: inc r13
    jmp 5b
6:  mov qword ptr [rbx + RS_N], r12
99: LEAVE

# void ptr_sort(ptrs, n) — leaf: ascending by address (shell sort, in place)
ptr_sort:
    mov rcx, rsi
1:  shr rcx, 1                      # gap
    jz 9f
    mov rdx, rcx                    # i
2:  cmp rdx, rsi
    jae 1b
    mov r8, qword ptr [rdi + rdx * 8]   # tmp
    mov r9, rdx                     # j
3:  cmp r9, rcx
    jb 4f
    mov r10, r9
    sub r10, rcx
    mov r11, qword ptr [rdi + r10 * 8]
    cmp r11, r8
    jbe 4f
    mov qword ptr [rdi + r9 * 8], r11
    mov r9, r10
    jmp 3b
4:  mov qword ptr [rdi + r9 * 8], r8
    inc rdx
    jmp 2b
9:  ret

# bool ptr_find(p, sorted, n) — leaf, binary search
ptr_find:
    xor ecx, ecx
    mov r8, rdx
1:  cmp rcx, r8
    jae 8f
    lea r9, [rcx + r8]
    shr r9, 1
    mov r10, qword ptr [rsi + r9 * 8]
    cmp r10, rdi
    je 7f
    ja 2f
    lea rcx, [r9 + 1]
    jmp 1b
2:  mov r8, r9
    jmp 1b
7:  mov eax, 1
    ret
8:  xor eax, eax
    ret

# --------------------------------------------------------------------------
#  compound SELECTs
# --------------------------------------------------------------------------

# bool rs_contains(rs, row, ks) — linear
#   rbx rs (x19), r12 row (x20), r13 ks (x21), r14 i (x22)
rs_contains:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    xor r14d, r14d
1:  cmp r14, qword ptr [rbx + RS_N]
    jae 8f
    mov rax, qword ptr [rbx + RS_ROWS]
    mov rdi, qword ptr [rax + r14 * 8]
    mov rsi, r12
    mov rdx, r13
    call _sql_row_cmp
    test rax, rax
    jz 9f
    inc r14
    jmp 1b
8:  xor eax, eax
    LEAVE
9:  mov eax, 1
    LEAVE

# ROWSET* combine(sel, top) — the rows of a compound chain up to sel
#   rbx sel (x19), r12 top (x20), r13 left (x21), r14 right (x22),
#   r15 ks (x23); [rsp] op (x24), [rsp+8] rows / index (x25),
#   [rsp+16] out (x26), [rsp+24] index (x27)
combine:
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov rax, qword ptr [rbx + SL_PRIOR]
    test rax, rax
    jnz 1f
    mov rdi, rbx
    mov rsi, -1
    mov edx, RUN_NOORDER
    call run_core
    LEAVE
1:  mov rdi, rax
    mov rsi, r12
    call combine
    mov r13, rax                    # left
    mov rdi, rbx
    mov rsi, -1
    mov edx, RUN_NOORDER
    call run_core
    mov r14, rax                    # right
    mov rdi, qword ptr [r12 + SL_NCOL]
    mov rsi, qword ptr [r12 + SL_RCOLL]
    call ks_all
    mov r15, rax
    mov rax, qword ptr [rbx + SL_OP]
    mov qword ptr [rsp], rax
    cmp rax, CO_UNIONALL
    je 10f
    cmp rax, CO_UNION
    je 20f
    # INTERSECT / EXCEPT: distinct left rows, sorted, kept when (not) in right
    mov rdi, r13
    mov rsi, r15
    xor edx, edx                    # keep: the last equal row (SQLite's
    cmp qword ptr [r12 + SL_ORDER], 0   # temporary index); with ORDER BY its
    sete dl                         # merge keeps the first
    call sort_distinct
    mov rax, qword ptr [r13 + RS_ROWS]
    mov qword ptr [rsp + 8], rax
    mov qword ptr [rsp + 16], 0     # out
    mov qword ptr [rsp + 24], 0
2:  mov rcx, qword ptr [rsp + 24]
    cmp rcx, qword ptr [r13 + RS_N]
    jae 3f
    mov rdi, r14
    mov rax, qword ptr [rsp + 8]
    mov rsi, qword ptr [rax + rcx * 8]
    mov rdx, r15
    call rs_contains
    cmp qword ptr [rsp], CO_EXCEPT
    jne 4f
    xor rax, 1
4:  test rax, rax
    jz 5f
    mov rcx, qword ptr [rsp + 24]
    mov rdx, qword ptr [rsp + 8]
    mov rax, qword ptr [rdx + rcx * 8]
    mov r8, qword ptr [rsp + 16]
    mov qword ptr [rdx + r8 * 8], rax
    inc r8
    mov qword ptr [rsp + 16], r8
5:  inc qword ptr [rsp + 24]
    jmp 2b
3:  mov rax, qword ptr [rsp + 16]
    mov qword ptr [r13 + RS_N], rax
    mov rax, r13
    LEAVE
10: mov qword ptr [rsp + 8], 0      # UNION ALL: append
11: mov rcx, qword ptr [rsp + 8]
    cmp rcx, qword ptr [r14 + RS_N]
    jae 12f
    mov rdi, r13
    call _rs_push                   # one more row pointer (filled below)
    mov rcx, qword ptr [rsp + 8]
    mov rax, qword ptr [r14 + RS_ROWS]
    mov rax, qword ptr [rax + rcx * 8]
    mov rdx, qword ptr [r13 + RS_ROWS]
    mov r8, qword ptr [r13 + RS_N]
    mov qword ptr [rdx + r8 * 8 - 8], rax
    inc rcx
    mov qword ptr [rsp + 8], rcx
    jmp 11b
12: mov rax, r13
    LEAVE
20: mov qword ptr [rsp + 8], 0      # UNION: append, then sorted distinct
21: mov rcx, qword ptr [rsp + 8]
    cmp rcx, qword ptr [r14 + RS_N]
    jae 22f
    mov rdi, r13
    call _rs_push
    mov rcx, qword ptr [rsp + 8]
    mov rax, qword ptr [r14 + RS_ROWS]
    mov rax, qword ptr [rax + rcx * 8]
    mov rdx, qword ptr [r13 + RS_ROWS]
    mov r8, qword ptr [r13 + RS_N]
    mov qword ptr [rdx + r8 * 8 - 8], rax
    inc rcx
    mov qword ptr [rsp + 8], rcx
    jmp 21b
22: mov rdi, r13
    mov rsi, r15
    xor edx, edx
    cmp qword ptr [r12 + SL_ORDER], 0
    sete dl
    call sort_distinct
    mov rax, r13
    LEAVE

# void sort_distinct(rs, ks, last) — sorted, equal rows collapsed into the
# first of them, or the last (a compound's temporary index: a later equal
# key replaces the entry)
#   rbx rs (x19), r12 ks (x20), r13 rows (x21), r14 n (x22), r15 out (x23);
#   [rsp] i (x24), [rsp+8] last (x25)
sort_distinct:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov qword ptr [rsp + 8], rdx
    mov rdi, qword ptr [rbx + RS_ROWS]
    mov rsi, qword ptr [rbx + RS_N]
    mov rdx, r12
    call _sql_msort
    mov r13, qword ptr [rbx + RS_ROWS]
    mov r14, qword ptr [rbx + RS_N]
    test r14, r14
    jz 9f
    mov r15d, 1                     # out
    mov qword ptr [rsp], 1
1:  mov rcx, qword ptr [rsp]
    cmp rcx, r14
    jae 8f
    mov rdi, qword ptr [r13 + rcx * 8]
    mov rsi, qword ptr [r13 + r15 * 8 - 8]
    mov rdx, r12
    call _sql_row_cmp
    mov rcx, qword ptr [rsp]
    test rax, rax
    jz 2f
    mov rax, qword ptr [r13 + rcx * 8]
    mov qword ptr [r13 + r15 * 8], rax
    inc r15
    jmp 3f
2:  cmp qword ptr [rsp + 8], 0
    je 3f
    mov rax, qword ptr [r13 + rcx * 8]
    mov qword ptr [r13 + r15 * 8 - 8], rax
3:  inc rcx
    mov qword ptr [rsp], rcx
    jmp 1b
8:  mov qword ptr [rbx + RS_N], r15
9:  LEAVE

# ROWSET* run_compound(sel, cap, flags)
#   rbx sel (x19), r12 cap (x20), r13 rows (x21)
run_compound:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov rdi, rbx
    mov rsi, rbx
    call combine
    mov r13, rax
    mov rdi, rbx                    # (after the cores: they reset SL_LIMV)
    mov rsi, r12
    call eval_limits
    cmp qword ptr [rbx + SL_ORDER], 0
    je 1f
    mov rdi, rbx
    mov rsi, qword ptr [rbx + SL_NCOL]
    call order_ks
    mov rdx, rax
    mov rdi, qword ptr [r13 + RS_ROWS]
    mov rsi, qword ptr [r13 + RS_N]
    call _sql_msort
1:  mov rdi, r13
    mov rsi, qword ptr [rbx + SL_OFFV]
    mov rdx, qword ptr [rbx + SL_LIMV]
    call slice_rows
    mov rax, r13
    LEAVE

# --------------------------------------------------------------------------
#  one SELECT core
# --------------------------------------------------------------------------

# ROWSET* run_core(sel, cap, flags)
#   rbx sel (x19), r12 cap (x20), r13 flags (x21), r14 (x22), r15 (x23);
#   [rsp] VALUES row (x24), [rsp+8] out row (x25), [rsp+16] column (x26)
run_core:
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    test r13, RUN_NOORDER
    jnz 1f
    mov rdi, rbx
    mov rsi, r12
    call eval_limits
    mov rdi, rbx
    call count_hidden
    jmp 2f
1:  mov qword ptr [rbx + SL_LIMV], -1
    mov qword ptr [rbx + SL_OFFV], 0
    xor eax, eax
2:  mov qword ptr [rbx + SL_NKEY], rax
    mov qword ptr [rbx + SL_SORT], r13  # run flags (SL_SORT reused)
    mov rdi, qword ptr [rbx + SL_NCOL]
    add rdi, rax
    call _rs_new
    mov qword ptr [rbx + SL_OUT], rax
    mov qword ptr [rbx + SL_STOP], 0
    # LIMIT 0: nothing to do
    cmp qword ptr [rbx + SL_LIMV], 0
    je 80f
    test qword ptr [rbx + SL_FLAGS], SLF_VALUES
    jnz 60f
    mov rdi, rbx
    call core_setup
    test qword ptr [rbx + SL_FLAGS], SLF_AGG
    jz 3f
    mov rdi, rbx
    call agg_begin
3:  test qword ptr [rbx + SL_FLAGS], SLF_WINDOW
    jz 4f
    mov rdi, rbx
    call stage_begin
4:  mov rax, qword ptr [rbx + SL_FROM]
    test rax, rax
    jz 5f
    cmp qword ptr [rax + L_N], 0
    je 5f
    mov rdi, rbx
    xor esi, esi
    call join_level
    mov rdi, rbx
    call right_tail
    jmp 6f
5:  mov rdi, rbx                    # no FROM: one row
    call emit
6:  test qword ptr [rbx + SL_FLAGS], SLF_AGG
    jz 7f
    mov rdi, rbx
    call agg_end
7:  test qword ptr [rbx + SL_FLAGS], SLF_WINDOW
    jz 70f
    mov rdi, rbx
    call _sql_window_run
    jmp 70f
60: # VALUES rows
    mov r14, qword ptr [rbx + SL_VALUES]
    xor r15d, r15d
61: cmp r15, qword ptr [r14 + L_N]
    jae 70f
    mov rax, qword ptr [r14 + L_DATA]
    mov rax, qword ptr [rax + r15 * 8]
    mov qword ptr [rsp], rax
    mov rdi, qword ptr [rbx + SL_OUT]
    call _rs_push
    mov qword ptr [rsp + 8], rax
    mov qword ptr [rsp + 16], 0
62: mov rcx, qword ptr [rsp + 16]
    mov rax, qword ptr [rsp]
    cmp rcx, qword ptr [rax + L_N]
    jae 63f
    mov rax, qword ptr [rax + L_DATA]
    mov rdi, qword ptr [rax + rcx * 8]
    call _sql_eval
    imul r8, qword ptr [rsp + 16], SLOT_SIZE
    add r8, qword ptr [rsp + 8]
    STSLOT r8
    inc qword ptr [rsp + 16]
    jmp 62b
63: inc r15
    jmp 61b
70: # DISTINCT, ORDER BY, OFFSET / LIMIT
    mov r14, qword ptr [rbx + SL_OUT]
    test qword ptr [rbx + SL_FLAGS], SLF_DISTINCT
    jz 71f
    mov rdi, r14
    mov rsi, qword ptr [rbx + SL_NCOL]
    mov rdx, qword ptr [rbx + SL_RCOLL]
    call dedupe
71: test r13, RUN_NOORDER
    jnz 79f
    cmp qword ptr [rbx + SL_ORDER], 0
    je 72f
    mov rdi, rbx
    mov rsi, qword ptr [rbx + SL_NCOL]
    call order_ks
    mov rdx, rax
    mov rdi, qword ptr [r14 + RS_ROWS]
    mov rsi, qword ptr [r14 + RS_N]
    call _sql_msort
72: mov rdi, r14
    mov rsi, qword ptr [rbx + SL_OFFV]
    mov rdx, qword ptr [rbx + SL_LIMV]
    call slice_rows
79: mov rax, r14
    LEAVE
80: mov rax, qword ptr [rbx + SL_OUT]
    LEAVE

# bool streaming(sel) — leaf: rows can stop at LIMIT as they are produced
streaming:
    test qword ptr [rdi + SL_FLAGS], (SLF_DISTINCT | SLF_AGG | SLF_WINDOW)
    jnz 8f
    test qword ptr [rdi + SL_SORT], RUN_NOORDER
    jnz 1f
    cmp qword ptr [rdi + SL_ORDER], 0
    jne 8f
1:  cmp qword ptr [rdi + SL_LIMV], 0
    jl 8f
    mov eax, 1
    ret
8:  xor eax, eax
    ret

# void _sql_project(sel) — evaluate the result row (+ hidden ORDER BY keys)
#   rbx sel (x19), r12 row (x20), r13 cols / ORDER BY (x21), r14 ncol (x22),
#   r15 column (x23); [rsp] term (x24)
FN _sql_project
    ENTER 16
    mov rbx, rdi
    mov rdi, qword ptr [rbx + SL_OUT]
    call _rs_push
    mov r12, rax
    mov r13, qword ptr [rbx + SL_COLS]
    mov r14, qword ptr [rbx + SL_NCOL]
    xor r15d, r15d
1:  cmp r15, r14
    jae 2f
    mov rax, qword ptr [r13 + L_DATA]
    mov rax, qword ptr [rax + r15 * 8]
    mov rdi, qword ptr [rax + RC_EXPR]
    mov rax, qword ptr [rbx + SL_FLAGS] # subquery results that keep a subtype
    test rax, SLF_ST_ALL
    jnz 11f
    test rax, SLF_ST_COL
    jz 12f
    cmp qword ptr [rdi + E_OP], OP_COL
    jne 12f
11: call _sql_eval_st
    jmp 13f
12: call _sql_eval
13: imul r8, r15, SLOT_SIZE
    add r8, r12
    STSLOT r8
    inc r15
    jmp 1b
2:  cmp qword ptr [rbx + SL_NKEY], 0
    je 5f
    mov r13, qword ptr [rbx + SL_ORDER]
    mov qword ptr [rsp], 0
3:  mov rcx, qword ptr [rsp]
    cmp rcx, qword ptr [r13 + L_N]
    jae 5f
    mov rax, qword ptr [r13 + L_DATA]
    mov rax, qword ptr [rax + rcx * 8]
    inc rcx
    mov qword ptr [rsp], rcx
    cmp qword ptr [rax + OT_COL], 0
    jge 3b
    mov rdi, qword ptr [rax + OT_EXPR]
    call _sql_eval
    imul r8, r15, SLOT_SIZE
    add r8, r12
    STSLOT r8
    inc r15
    jmp 3b
5:  mov rdi, rbx
    call streaming
    test rax, rax
    jz 9f
    mov rax, qword ptr [rbx + SL_OUT]
    mov rax, qword ptr [rax + RS_N]
    mov rcx, qword ptr [rbx + SL_LIMV]
    add rcx, qword ptr [rbx + SL_OFFV]
    cmp rax, rcx
    jb 9f
    mov qword ptr [rbx + SL_STOP], 1
9:  LEAVE

# void emit(sel) — one joined row: WHERE, then aggregate / stage / project
#   rbx sel (x19)
emit:
    ENTER
    mov rbx, rdi
    call _sql_guard
    mov rdi, qword ptr [rbx + SL_WHERE]
    test rdi, rdi
    jz 1f
    call _sql_truth
    cmp rax, 1
    jne 9f
1:  mov rax, qword ptr [rbx + SL_FLAGS]
    test rax, SLF_AGG
    jz 2f
    mov rdi, rbx
    call agg_row
    jmp 9f
2:  test rax, SLF_WINDOW
    jz 3f
    mov rdi, rbx
    call stage_row
    jmp 9f
3:  mov rdi, rbx
    call _sql_project
9:  LEAVE

# --------------------------------------------------------------------------
#  snapshots of the sources' current rows
# --------------------------------------------------------------------------

# slots* _sql_snap_take(sel) — the sources' rows (shallow)
#   rbx sel (x19), r12 snapshot (x20)
FN _sql_snap_take
    ENTER
    mov rbx, rdi
    imul rdi, qword ptr [rbx + SL_NSNAP], SLOT_SIZE
    add rdi, 8
    call _sql_alloc
    mov r12, rax
    mov rdi, rbx
    mov rsi, rax
    call snap_into
    mov rax, r12
    LEAVE

# void snap_into(sel, dst) — leaf
# void snap_into_plain(sel, dst) — leaf; without subtypes: the GROUP BY /
# window stage rows (SQLite sorts / stores those rows, which drops them)
#   rdx plain, rcx sources left, r8 list cursor, r9 SRC*, r10 destination,
#   r11 source row, rax slots left, rdi scratch
snap_into_plain:
    mov edx, 1
    jmp 0f
snap_into:
    xor edx, edx
0:  mov rax, qword ptr [rdi + SL_FROM]
    test rax, rax
    jz 9f
    mov rcx, qword ptr [rax + L_N]
    mov r8, qword ptr [rax + L_DATA]
1:  test rcx, rcx
    jz 9f
    mov r9, qword ptr [r8]          # SRC*
    add r8, 8
    imul r10, qword ptr [r9 + SR_SNAP], SLOT_SIZE
    add r10, rsi                    # destination
    mov r11, qword ptr [r9 + SR_ROW]
    mov rax, qword ptr [r9 + SR_NCOL]
    cmp qword ptr [r9 + SR_KIND], SK_TABLE
    jne 2f
    inc rax                         # tables: the rowid slot too
2:  test rax, rax
    jz 3f
    mov rdi, qword ptr [r11]
    test edx, edx
    jz 21f
    cmp rdi, V_JSON
    jne 21f
    mov edi, V_STR
21: mov qword ptr [r10], rdi
    mov rdi, qword ptr [r11 + 8]
    mov qword ptr [r10 + 8], rdi
    mov rdi, qword ptr [r11 + 16]
    mov qword ptr [r10 + 16], rdi
    add r11, SLOT_SIZE
    add r10, SLOT_SIZE
    dec rax
    jmp 2b
3:  dec rcx
    jmp 1b
9:  ret

# void _sql_snap_restore(sel, snap) — leaf
FN _sql_snap_restore
    mov rax, qword ptr [rdi + SL_FROM]
    test rax, rax
    jz 9f
    mov rcx, qword ptr [rax + L_N]
    mov rdx, qword ptr [rax + L_DATA]
1:  test rcx, rcx
    jz 9f
    mov r8, qword ptr [rdx]
    add rdx, 8
    imul r9, qword ptr [r8 + SR_SNAP], SLOT_SIZE
    add r9, rsi
    mov qword ptr [r8 + SR_ROW], r9
    dec rcx
    jmp 1b
9:  ret

# void null_rows(sel) — leaf: every source on its NULL row
null_rows:
    mov rax, qword ptr [rdi + SL_FROM]
    test rax, rax
    jz 9f
    mov rcx, qword ptr [rax + L_N]
    mov rdx, qword ptr [rax + L_DATA]
1:  test rcx, rcx
    jz 9f
    mov r8, qword ptr [rdx]
    add rdx, 8
    mov r9, qword ptr [r8 + SR_NULLROW]
    mov qword ptr [r8 + SR_ROW], r9
    dec rcx
    jmp 1b
9:  ret

# --------------------------------------------------------------------------
#  aggregates
# --------------------------------------------------------------------------

# void agg_reset(sel) — fresh state for every aggregate
#   rbx sel (x19), r12 aggs (x20), r13 i (x21)
agg_reset:
    ENTER
    mov rbx, rdi
    mov r12, qword ptr [rbx + SL_AGGS]
    test r12, r12
    jz 9f
    xor r13d, r13d
1:  cmp r13, qword ptr [r12 + L_N]
    jae 9f
    mov rax, qword ptr [r12 + L_DATA]
    mov rdi, qword ptr [rax + r13 * 8]
    call ag_reset
    inc r13
    jmp 1b
9:  LEAVE

# void _sql_agg_reset(ag)
#   rbx ag (x19)
FN _sql_agg_reset
ag_reset:
    ENTER
    mov rbx, rdi
    mov rax, qword ptr [rbx + AG_SF]
    mov rdi, qword ptr [rax + SF_STATE]
    add rdi, 16
    call _sql_alloc
    mov qword ptr [rbx + AG_STATE], rax
    mov qword ptr [rbx + AG_SEEN], 0
    mov qword ptr [rbx + AG_BUF], 0
    LEAVE

# void agg_begin(sel)
#   rbx sel (x19), r12 aggs (x20), r13 ag (x21), r14 i (x22)
agg_begin:
    ENTER
    mov rbx, rdi
    mov qword ptr [rbx + SL_NROWS], 0
    mov qword ptr [rbx + SL_LAST], 0
    mov qword ptr [rbx + SL_STAGE], 0
    # bare columns: from the row the last min() / max() chose (SQLite's
    # OP_CollSeq register), else from the group's first row
    mov qword ptr [rbx + SL_MINMAX], 0
    mov r12, qword ptr [rbx + SL_AGGS]
    test r12, r12
    jz 2f
    mov r14, qword ptr [r12 + L_N]
0:  test r14, r14
    jz 2f
    dec r14
    mov rax, qword ptr [r12 + L_DATA]
    mov r13, qword ptr [rax + r14 * 8]
    cmp qword ptr [r13 + AG_ARGC], 1
    jne 0b
    mov rax, qword ptr [r13 + AG_SF]
    mov rdi, qword ptr [rax + SF_NAME]
    LA rsi, l_min
    call _str_cmp_eq
    test rax, rax
    jnz 1f
    mov rax, qword ptr [r13 + AG_SF]
    mov rdi, qword ptr [rax + SF_NAME]
    LA rsi, l_max
    call _str_cmp_eq
    test rax, rax
    jz 0b
1:  mov qword ptr [rbx + SL_MINMAX], r13
2:  mov rax, qword ptr [rbx + SL_GROUP]
    test rax, rax
    jnz 3f
    mov rdi, rbx
    call agg_reset
    LEAVE
3:  mov rax, qword ptr [rax + L_N]  # stage rows: [group keys | snapshot]
    mov qword ptr [rbx + SL_NGK], rax
    mov rdi, rax
    add rdi, qword ptr [rbx + SL_NSNAP]
    call _rs_new
    mov qword ptr [rbx + SL_STAGE], rax
    LEAVE

# void agg_row(sel)
#   rbx sel (x19), r12 snapshot / stage row (x20), r13 GROUP BY (x21),
#   r14 key (x22)
agg_row:
    ENTER
    mov rbx, rdi
    cmp qword ptr [rbx + SL_GROUP], 0
    jne 10f
    mov rdi, rbx
    call agg_step_all
    mov rcx, qword ptr [rbx + SL_NROWS]
    lea rdx, [rcx + 1]
    mov qword ptr [rbx + SL_NROWS], rdx
    # keep this row's sources: when min / max chose it, else the first
    cmp qword ptr [rbx + SL_MINMAX], 0
    je 0f
    test rax, rax
    jz 9f
    jmp 1f
0:  test rcx, rcx
    jnz 9f
1:  mov r12, qword ptr [rbx + SL_LAST]
    test r12, r12
    jnz 2f
    imul rdi, qword ptr [rbx + SL_NSNAP], SLOT_SIZE
    add rdi, 8
    call _sql_alloc
    mov r12, rax
    mov qword ptr [rbx + SL_LAST], r12
2:  mov rdi, rbx
    mov rsi, r12
    call snap_into
9:  LEAVE
10: mov rdi, qword ptr [rbx + SL_STAGE] # GROUP BY: a stage row
    call _rs_push
    mov r12, rax
    mov r13, qword ptr [rbx + SL_GROUP]
    xor r14d, r14d
11: cmp r14, qword ptr [r13 + L_N]
    jae 12f
    mov rax, qword ptr [r13 + L_DATA]
    mov rdi, qword ptr [rax + r14 * 8]
    call _sql_eval
    imul r8, r14, SLOT_SIZE
    add r8, r12
    STSLOT r8
    inc r14
    jmp 11b
12: imul rsi, r14, SLOT_SIZE
    add rsi, r12
    mov rdi, rbx
    call snap_into_plain
    LEAVE

# rax agg_step_all(sel) — step every aggregate on the current row; returns
# the min / max selection result
#   rbx sel (x19), r12 aggs (x20), r13 i (x21), r14 ag (x22), r15 result (x23)
agg_step_all:
    ENTER
    mov rbx, rdi
    xor r15d, r15d
    mov r12, qword ptr [rbx + SL_AGGS]
    test r12, r12
    jz 9f
    xor r13d, r13d
1:  cmp r13, qword ptr [r12 + L_N]
    jae 9f
    mov rax, qword ptr [r12 + L_DATA]
    mov r14, qword ptr [rax + r13 * 8]
    mov rdi, r14
    call _sql_agg_step
    cmp qword ptr [rbx + SL_MINMAX], r14
    jne 2f
    mov r15, rax
2:  inc r13
    jmp 1b
9:  mov rax, r15
    LEAVE

# rax _sql_agg_step(ag) — FILTER, DISTINCT, ORDER BY inside the call, step
#   rbx ag (x19), r12 node (x20), r13 args (x21), r14 argc (x22),
#   r15 argv (x23); [rsp] ORDER BY terms (x24), [rsp+8] i / ORDER BY (x25),
#   [rsp+16] key (x26), [rsp+24] with subtypes (x27)
FN _sql_agg_step
    ENTER 32
    mov rbx, rdi
    mov r12, qword ptr [rbx + AG_NODE]
    mov rdi, qword ptr [r12 + E_X]  # FILTER (WHERE ...)
    test rdi, rdi
    jz 1f
    call _sql_truth
    cmp rax, 1
    jne 90f
1:  mov r13, qword ptr [r12 + E_LIST]
    mov r14, qword ptr [rbx + AG_ARGC]
    mov rax, qword ptr [rbx + AG_ORDER] # ORDER BY: buffer [args | keys]
    xor ecx, ecx
    test rax, rax
    jz 2f
    mov rcx, qword ptr [rax + L_N]
2:  mov qword ptr [rsp], rcx
    lea rdi, [r14 + rcx + 1]
    imul rdi, rdi, SLOT_SIZE
    call _sql_alloc
    mov r15, rax                    # argv
    # arguments with subtypes: SFF_SUBTYPE functions, and SFF_PASS ones
    # (min / max) outside windows
    mov rax, qword ptr [rbx + AG_SF]
    mov rax, qword ptr [rax + SF_FLAGS]
    mov qword ptr [rsp + 24], 0
    test rax, SFF_SUBTYPE
    jnz 21f
    test rax, SFF_PASS
    jz 22f
    cmp qword ptr [r12 + E_OP], OP_AGG
    jne 22f
21: mov qword ptr [rsp + 24], 1
22: mov qword ptr [rsp + 8], 0
3:  mov rcx, qword ptr [rsp + 8]
    cmp rcx, r14
    jae 4f
    mov rax, qword ptr [r13 + L_DATA]
    mov rdi, qword ptr [rax + rcx * 8]
    cmp qword ptr [rsp + 24], 0
    je 31f
    call _sql_eval_st
    jmp 32f
31: call _sql_eval
32: imul r8, qword ptr [rsp + 8], SLOT_SIZE
    add r8, r15
    STSLOT r8
    inc qword ptr [rsp + 8]
    jmp 3b
4:  test r14, r14                   # the call's collation: its first argument's
    jz 5f
    mov rax, qword ptr [r13 + L_DATA]
    mov rdi, qword ptr [rax]
    call _sql_expr_coll
    call norm_coll
    mov qword ptr [rbx + AG_COLL], rax
5:  test qword ptr [r12 + E_FLAGS], EF_DISTINCT # DISTINCT: skip values already seen
    jz 6f
    cmp qword ptr [r15], 0
    je 6f                           # NULLs are passed on (ignored by the fn)
    mov rdi, rbx
    mov rsi, r15
    call ag_seen
    test rax, rax
    jnz 90f
6:  cmp qword ptr [rsp], 0
    je 7f
    # ORDER BY: buffered; keys after the arguments
    mov rax, qword ptr [rbx + AG_ORDER]
    mov qword ptr [rsp + 8], rax
    mov qword ptr [rsp + 16], 0
61: mov rcx, qword ptr [rsp + 16]
    cmp rcx, qword ptr [rsp]
    jae 62f
    mov rax, qword ptr [rsp + 8]
    mov rax, qword ptr [rax + L_DATA]
    mov rax, qword ptr [rax + rcx * 8]
    mov rdi, qword ptr [rax + OT_EXPR]
    call _sql_eval
    mov r8, qword ptr [rsp + 16]
    add r8, r14
    imul r8, r8, SLOT_SIZE
    add r8, r15
    STSLOT r8
    inc qword ptr [rsp + 16]
    jmp 61b
62: mov rdi, qword ptr [rbx + AG_BUF]
    test rdi, rdi
    jnz 63f
    mov edi, RS_SIZE
    call _sql_alloc
    mov qword ptr [rbx + AG_BUF], rax
    mov rdi, rax
63: mov rsi, r15
    call ptr_push
    xor eax, eax
    LEAVE
7:  mov rdi, rbx
    mov rsi, r15
    call ag_call_step
    LEAVE
90: xor eax, eax
    LEAVE

# void ptr_push(rs, ptr) — append a row pointer
#   rbx rs (x19), r12 ptr (x20), r13 new array (x21)
ptr_push:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov rax, qword ptr [rbx + RS_N]
    mov rcx, qword ptr [rbx + RS_CAP]
    cmp rax, rcx
    jb 1f
    shl rcx, 1
    cmp rcx, 16
    jae 0f
    mov ecx, 16
0:  mov qword ptr [rbx + RS_CAP], rcx
    lea rdi, [rcx * 8]
    call _sql_alloc
    mov r13, rax
    mov rdi, rax
    mov rsi, qword ptr [rbx + RS_ROWS]
    mov rdx, qword ptr [rbx + RS_N]
    shl rdx, 3
    call _mem_copy
    mov qword ptr [rbx + RS_ROWS], r13
1:  mov rax, qword ptr [rbx + RS_N]
    mov rcx, qword ptr [rbx + RS_ROWS]
    mov qword ptr [rcx + rax * 8], r12
    inc rax
    mov qword ptr [rbx + RS_N], rax
    LEAVE

# rax ag_call_step(ag, argv)
#   rbx ag (x19), r12 argv (x20), r13 ctx (x21), r14 SF (x22)
ag_call_step:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    LDQ r13, SQT_CTX
    mov rax, qword ptr [rbx + AG_COLL]
    mov qword ptr [r13 + CTX_COLL], rax
    mov r14, qword ptr [rbx + AG_SF]
    mov qword ptr [r13 + CTX_FUNC], r14
    mov rdi, qword ptr [rbx + AG_STATE]
    mov rsi, r12
    mov rdx, qword ptr [rbx + AG_ARGC]
    mov rcx, r13
    call qword ptr [r14 + SF_STEP]
    LDQ rcx, SQT_CTX
    mov rsi, qword ptr [rcx + CTX_ERR]
    test rsi, rsi
    jnz 1f
    LEAVE
1:  mov rdi, qword ptr [rcx + CTX_ERRCODE]
    call _sql_throw_code

# bool ag_seen(ag, argv) — DISTINCT: was the value seen in this group
#   rbx ag (x19), r12 argv (x20), r13 seen (x21), r14 i (x22)
ag_seen:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, qword ptr [rbx + AG_SEEN]
    test r13, r13
    jnz 1f
    mov edi, RS_SIZE
    call _sql_alloc
    mov r13, rax
    mov qword ptr [rbx + AG_SEEN], r13
1:  xor r14d, r14d
2:  cmp r14, qword ptr [r13 + RS_N]
    jae 5f
    mov rax, qword ptr [r13 + RS_ROWS]
    mov rdi, qword ptr [rax + r14 * 8]
    mov rsi, r12
    mov rdx, qword ptr [rbx + AG_COLL]
    call _sql_cmp                   # (subtypes ignored)
    test eax, eax
    jz 8f
    inc r14
    jmp 2b
5:  mov edi, SLOT_SIZE
    call _sql_alloc
    mov rcx, qword ptr [r12]
    mov qword ptr [rax], rcx
    mov rcx, qword ptr [r12 + 8]
    mov qword ptr [rax + 8], rcx
    mov rcx, qword ptr [r12 + 16]
    mov qword ptr [rax + 16], rcx
    mov rdi, r13
    mov rsi, rax
    call ptr_push
    xor eax, eax
    LEAVE
8:  mov eax, 1
    LEAVE

# void _sql_agg_final(ag) — the buffered ORDER BY rows, then final → AG_VAL
#   rbx ag (x19), r12 buffer (x20), r13 ORDER BY / ctx (x21), r14 n / SF
#   (x22), r15 ks (x23); [rsp] argc (x24), [rsp+8] i (x25), [rsp+16] entry (x26)
FN _sql_agg_final
    ENTER 32
    mov rbx, rdi
    mov r12, qword ptr [rbx + AG_BUF]
    test r12, r12
    jz 5f
    mov r13, qword ptr [rbx + AG_ORDER] # sort the buffer by the keys
    mov r14, qword ptr [r13 + L_N]
    imul rdi, r14, KSE_SIZE
    add rdi, KS_E
    call _sql_alloc
    mov r15, rax
    mov qword ptr [r15 + KS_N], r14
    mov rax, qword ptr [rbx + AG_ARGC]
    mov qword ptr [rsp], rax
    mov qword ptr [rsp + 8], 0
1:  mov rcx, qword ptr [rsp + 8]
    cmp rcx, r14
    jae 2f
    imul rdx, rcx, KSE_SIZE
    lea rdx, [r15 + rdx + KS_E]
    mov qword ptr [rsp + 16], rdx
    mov rax, qword ptr [rsp]
    add rax, rcx
    mov qword ptr [rdx + KSE_COL], rax
    mov rax, qword ptr [r13 + L_DATA]
    mov rax, qword ptr [rax + rcx * 8]
    mov r8, qword ptr [rax + OT_FLAGS]
    mov qword ptr [rdx + KSE_FLAGS], r8
    mov rdi, qword ptr [rax + OT_EXPR]
    call _sql_expr_coll
    call norm_coll
    mov rdx, qword ptr [rsp + 16]
    mov qword ptr [rdx + KSE_COLL], rax
    inc qword ptr [rsp + 8]
    jmp 1b
2:  mov rdi, qword ptr [r12 + RS_ROWS]
    mov rsi, qword ptr [r12 + RS_N]
    mov rdx, r15
    call _sql_msort
    mov qword ptr [rsp + 8], 0
3:  mov rcx, qword ptr [rsp + 8]
    cmp rcx, qword ptr [r12 + RS_N]
    jae 5f
    mov rax, qword ptr [r12 + RS_ROWS]
    mov rsi, qword ptr [rax + rcx * 8]
    mov rdi, rbx
    call ag_call_step
    inc qword ptr [rsp + 8]
    jmp 3b
5:  LDQ r13, SQT_CTX
    mov rax, qword ptr [rbx + AG_COLL]
    mov qword ptr [r13 + CTX_COLL], rax
    mov r14, qword ptr [rbx + AG_SF]
    mov qword ptr [r13 + CTX_FUNC], r14
    mov rdi, qword ptr [rbx + AG_STATE]
    mov rsi, r13
    call qword ptr [r14 + SF_FINAL]
    mov qword ptr [rbx + AG_VAL], rax
    mov qword ptr [rbx + AG_VAL + 8], rdx
    mov qword ptr [rbx + AG_VAL + 16], rcx
    LDQ rcx, SQT_CTX
    mov rsi, qword ptr [rcx + CTX_ERR]
    test rsi, rsi
    jnz 8f
    LEAVE
8:  mov rdi, qword ptr [rcx + CTX_ERRCODE]
    call _sql_throw_code

# void agg_final_all(sel)
#   rbx sel (x19), r12 aggs (x20), r13 i (x21)
agg_final_all:
    ENTER
    mov rbx, rdi
    mov r12, qword ptr [rbx + SL_AGGS]
    test r12, r12
    jz 9f
    xor r13d, r13d
1:  cmp r13, qword ptr [r12 + L_N]
    jae 9f
    mov rax, qword ptr [r12 + L_DATA]
    mov rdi, qword ptr [rax + r13 * 8]
    call _sql_agg_final
    inc r13
    jmp 1b
9:  LEAVE

# void group_out(sel) — a finished group: HAVING, then stage / project
#   rbx sel (x19)
group_out:
    ENTER
    mov rbx, rdi
    mov rdi, qword ptr [rbx + SL_HAVING]
    test rdi, rdi
    jz 1f
    call _sql_truth
    cmp rax, 1
    jne 9f
1:  test qword ptr [rbx + SL_FLAGS], SLF_WINDOW
    jz 2f
    mov rdi, rbx
    call stage_row
    jmp 9f
2:  mov rdi, rbx
    call _sql_project
9:  LEAVE

# void agg_end(sel)
#   rbx sel (x19), r12 stage (x20), r13 keys (x21), r14 ks (x22),
#   r15 row index (x23); [rsp] row (x24), [rsp+8] the group's chosen row
#   (x25), [rsp+16] ks entry (x24 in the key loop)
agg_end:
    ENTER 32
    mov rbx, rdi
    cmp qword ptr [rbx + SL_GROUP], 0
    jne 10f
    mov rdi, rbx                    # one group: everything
    call agg_final_all
    mov rsi, qword ptr [rbx + SL_LAST]
    test rsi, rsi
    jz 1f
    mov rdi, rbx
    call _sql_snap_restore
    jmp 2f
1:  mov rdi, rbx
    call null_rows
2:  mov rdi, rbx
    call group_out
    LEAVE
10: mov r12, qword ptr [rbx + SL_STAGE] # GROUP BY: sort the stage rows by key
    cmp qword ptr [r12 + RS_N], 0
    je 99f
    mov r13, qword ptr [rbx + SL_NGK]
    imul rdi, r13, KSE_SIZE
    add rdi, KS_E
    call _sql_alloc
    mov r14, rax
    mov qword ptr [r14 + KS_N], r13
    xor r15d, r15d
11: cmp r15, r13
    jae 12f
    imul rax, r15, KSE_SIZE
    lea rax, [r14 + rax + KS_E]
    mov qword ptr [rsp + 16], rax
    mov qword ptr [rax + KSE_COL], r15
    mov rax, qword ptr [rbx + SL_GROUP]
    mov rax, qword ptr [rax + L_DATA]
    mov rdi, qword ptr [rax + r15 * 8]
    call _sql_expr_coll
    call norm_coll
    mov rcx, qword ptr [rsp + 16]
    mov qword ptr [rcx + KSE_COLL], rax
    inc r15
    jmp 11b
12: mov rdi, qword ptr [r12 + RS_ROWS]
    mov rsi, qword ptr [r12 + RS_N]
    mov rdx, r14
    call _sql_msort
    xor r15d, r15d                  # row
    mov qword ptr [rsp + 8], 0      # the group's chosen row
13: cmp r15, qword ptr [r12 + RS_N]
    jae 20f
    mov rax, qword ptr [r12 + RS_ROWS]
    mov rcx, qword ptr [rax + r15 * 8]
    mov qword ptr [rsp], rcx
    test r15, r15
    jz 14f
    mov rdi, rcx
    mov rsi, qword ptr [rax + r15 * 8 - 8]
    mov rdx, r14
    call _sql_row_cmp
    test rax, rax
    jz 15f
    mov rdi, rbx                    # a new group: finish the previous one
    mov rsi, qword ptr [rsp + 8]
    call group_finish
14: mov rdi, rbx
    call agg_reset
    mov qword ptr [rsp + 8], 0
15: imul rsi, r13, SLOT_SIZE        # this row's sources
    add rsi, qword ptr [rsp]
    mov rdi, rbx
    call _sql_snap_restore
    mov rdi, rbx
    call agg_step_all
    cmp qword ptr [rbx + SL_MINMAX], 0
    je 16f
    test rax, rax
    jz 17f
    jmp 18f
16: cmp qword ptr [rsp + 8], 0      # no min / max: the group's first row
    jne 17f
18: mov rax, qword ptr [rsp]
    mov qword ptr [rsp + 8], rax
17: inc r15
    cmp qword ptr [rbx + SL_STOP], 0
    jne 99f
    jmp 13b
20: mov rdi, rbx
    mov rsi, qword ptr [rsp + 8]
    call group_finish
99: LEAVE

# void group_finish(sel, stage_row | 0)
#   rbx sel (x19), r12 row (x20)
group_finish:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov rdi, rbx
    call agg_final_all
    test r12, r12
    jz 1f
    imul rsi, qword ptr [rbx + SL_NGK], SLOT_SIZE
    add rsi, r12
    mov rdi, rbx
    call _sql_snap_restore
1:  mov rdi, rbx
    call group_out
    LEAVE

# --------------------------------------------------------------------------
#  window stage rows: [snapshot | aggregate values | window values]
# --------------------------------------------------------------------------

# void stage_begin(sel)
#   rbx sel (x19), r12 NAGG (x20), r13 wins (x21), r14 NWIN (x22),
#   r15 NSNAP (x23); rcx index (x24, no calls in the loops)
stage_begin:
    ENTER
    mov rbx, rdi
    xor r12d, r12d
    mov rax, qword ptr [rbx + SL_AGGS]
    test rax, rax
    jz 1f
    mov r12, qword ptr [rax + L_N]
1:  mov qword ptr [rbx + SL_NAGG], r12
    mov r13, qword ptr [rbx + SL_WINS]
    mov r14, qword ptr [r13 + L_N]
    mov qword ptr [rbx + SL_NWIN], r14
    mov r15, qword ptr [rbx + SL_NSNAP]
    xor ecx, ecx                    # AG_IDX
2:  cmp rcx, r12
    jae 3f
    mov rax, qword ptr [rbx + SL_AGGS]
    mov rax, qword ptr [rax + L_DATA]
    mov rax, qword ptr [rax + rcx * 8]
    lea rdx, [r15 + rcx]
    mov qword ptr [rax + AG_IDX], rdx
    inc rcx
    jmp 2b
3:  xor ecx, ecx
4:  cmp rcx, r14
    jae 5f
    mov rax, qword ptr [r13 + L_DATA]
    mov rax, qword ptr [rax + rcx * 8]
    lea rdx, [r15 + r12]
    add rdx, rcx
    mov qword ptr [rax + WN_IDX], rdx
    inc rcx
    jmp 4b
5:  lea rdi, [r15 + r12]
    add rdi, r14
    call _rs_new
    test qword ptr [rbx + SL_FLAGS], SLF_AGG    # aggregate + window: groups feed it
    jz 6f
    mov qword ptr [rbx + SL_WSTAGE], rax    # (kept apart from SL_STAGE of GROUP BY)
    LEAVE
6:  mov qword ptr [rbx + SL_STAGE], rax
    LEAVE

# ROWSET* _sql_win_stage(sel) — leaf
FN _sql_win_stage
    test qword ptr [rdi + SL_FLAGS], SLF_AGG
    jz 1f
    mov rax, qword ptr [rdi + SL_WSTAGE]
    ret
1:  mov rax, qword ptr [rdi + SL_STAGE]
    ret

# void stage_row(sel)
#   rbx sel (x19), r12 row (x20), r13 aggs (x21); rcx index (x22, no calls)
stage_row:
    ENTER
    mov rbx, rdi
    call _sql_win_stage
    mov rdi, rax
    call _rs_push
    mov r12, rax
    mov rdi, rbx
    mov rsi, r12
    call snap_into_plain
    mov r13, qword ptr [rbx + SL_AGGS]
    test r13, r13
    jz 9f
    xor ecx, ecx
1:  cmp rcx, qword ptr [r13 + L_N]
    jae 9f
    mov rax, qword ptr [r13 + L_DATA]
    mov rax, qword ptr [rax + rcx * 8]
    imul rdx, qword ptr [rax + AG_IDX], SLOT_SIZE
    add rdx, r12
    mov r8, qword ptr [rax + AG_VAL]
    cmp r8, V_JSON                  # (stored: no subtype)
    jne 2f
    mov r8d, V_STR
2:  mov qword ptr [rdx], r8
    mov r8, qword ptr [rax + AG_VAL + 8]
    mov qword ptr [rdx + 8], r8
    mov r8, qword ptr [rax + AG_VAL + 16]
    mov qword ptr [rdx + 16], r8
    inc rcx
    jmp 1b
9:  LEAVE

# --------------------------------------------------------------------------
#  the join loop
# --------------------------------------------------------------------------

# void join_level(sel, k)
#   rbx sel (x19), r12 k (x20), r13 SRC* (x21), r14 matched (x22)
join_level:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    cmp qword ptr [rbx + SL_STOP], 0
    jne 99f
    mov rax, qword ptr [rbx + SL_FROM]
    cmp r12, qword ptr [rax + L_N]
    jb 1f
    mov rdi, rbx
    call emit
    LEAVE
1:  mov rax, qword ptr [rax + L_DATA]
    mov r13, qword ptr [rax + r12 * 8]  # SRC*
    xor r14d, r14d                  # matched
    mov rdi, r13
    call src_open
2:  cmp qword ptr [rbx + SL_STOP], 0
    jne 99f
    mov rdi, r13
    call src_next
    test rax, rax
    jz 5f
    call _sql_guard
    mov rdi, qword ptr [r13 + SR_ON]
    test rdi, rdi
    jz 3f
    call _sql_truth
    cmp rax, 1
    jne 2b
3:  mov r14d, 1
    test qword ptr [r13 + SR_JOIN], JT_RIGHT
    jz 4f
    mov rax, qword ptr [r13 + SR_MATCH] # RIGHT / FULL: this row found a partner
    mov rcx, qword ptr [r13 + SR_POS]
    mov byte ptr [rax + rcx - 1], 1
4:  mov rdi, rbx
    lea rsi, [r12 + 1]
    call join_level
    jmp 2b
5:  test r14, r14                   # LEFT / FULL: the NULL row
    jnz 99f
    test qword ptr [r13 + SR_JOIN], JT_LEFT
    jz 99f
    mov rax, qword ptr [r13 + SR_NULLROW]
    mov qword ptr [r13 + SR_ROW], rax
    mov rdi, rbx
    lea rsi, [r12 + 1]
    call join_level
99: LEAVE

# void right_tail(sel) — RIGHT / FULL JOIN: the right rows nothing matched,
# with every source to their left on its NULL row
#   rbx sel (x19), r12 FROM (x20), r13 level (x21), r14 SRC* (x22),
#   r15 rows (x23); [rsp] row (x24); rdx left source (x25, no calls)
right_tail:
    ENTER 16
    mov rbx, rdi
    mov r12, qword ptr [rbx + SL_FROM]
    mov r13d, 1
1:  cmp r13, qword ptr [r12 + L_N]
    jae 99f
    mov rax, qword ptr [r12 + L_DATA]
    mov r14, qword ptr [rax + r13 * 8]
    test qword ptr [r14 + SR_JOIN], JT_RIGHT
    jz 8f
    mov r15, qword ptr [r14 + SR_RS]
    mov qword ptr [rsp], 0
2:  mov rcx, qword ptr [rsp]
    cmp rcx, qword ptr [r15 + RS_N]
    jae 8f
    cmp qword ptr [rbx + SL_STOP], 0
    jne 99f
    mov rax, qword ptr [r14 + SR_MATCH]
    cmp byte ptr [rax + rcx], 0
    jne 7f
    xor edx, edx                    # the left sources: NULL
3:  cmp rdx, r13
    jae 4f
    mov rax, qword ptr [r12 + L_DATA]
    mov rax, qword ptr [rax + rdx * 8]
    mov r8, qword ptr [rax + SR_NULLROW]
    mov qword ptr [rax + SR_ROW], r8
    inc rdx
    jmp 3b
4:  mov rax, qword ptr [r15 + RS_ROWS]
    mov rax, qword ptr [rax + rcx * 8]
    mov qword ptr [r14 + SR_ROW], rax
    mov rdi, rbx
    lea rsi, [r13 + 1]
    call join_level
7:  inc qword ptr [rsp]
    jmp 2b
8:  inc r13
    jmp 1b
99: LEAVE

# --------------------------------------------------------------------------
#  sources
# --------------------------------------------------------------------------

# void core_setup(sel) — per run: plans, buffers, RIGHT-join materialization
#   rbx sel (x19), r12 FROM (x20), r13 i (x21), r14 SRC* (x22), r15 rows (x23)
core_setup:
    ENTER
    mov rbx, rdi
    mov r12, qword ptr [rbx + SL_FROM]
    test r12, r12
    jz 99f
    mov rdi, rbx
    call _sql_plan
    xor r13d, r13d
1:  cmp r13, qword ptr [r12 + L_N]
    jae 99f
    mov rax, qword ptr [r12 + L_DATA]
    mov r14, qword ptr [rax + r13 * 8]
    mov qword ptr [r14 + SR_MODE], 0
    cmp qword ptr [r14 + SR_KIND], SK_TABLE
    jne 5f
    cmp qword ptr [r14 + SR_CUR], 0     # cursors and buffers (once)
    jne 2f
    mov edi, CUR_SIZE
    call _sql_alloc
    mov qword ptr [r14 + SR_CUR], rax
    mov edi, CUR_SIZE
    call _sql_alloc
    mov qword ptr [r14 + SR_ICUR], rax
    mov rax, qword ptr [r14 + SR_TAB]   # a record has at most ncol (+1) fields
    mov rdi, qword ptr [rax + TB_NCOL]
    add rdi, 2
    imul rdi, rdi, SLOT_SIZE
    call _sql_alloc
    mov qword ptr [r14 + SR_TMP], rax
    mov rax, qword ptr [r14 + SR_TAB]
    mov rdi, qword ptr [rax + TB_NCOL]
    add rdi, 2
    shl rdi, 1                      # index records: key + rowid / pk
    imul rdi, rdi, SLOT_SIZE
    call _sql_alloc
    mov qword ptr [r14 + SR_IBUF], rax
2:  LDQ rax, SQT_DB                 # copy TEXT / BLOB unless the whole file
    mov rax, qword ptr [rax + DB_PAGER] # stays in the page cache
    mov rcx, qword ptr [rax + PG_NPAGES]
    xor edx, edx
    cmp rcx, qword ptr [rax + PG_MAXCACHE]
    seta dl
    mov qword ptr [r14 + SR_COPY], rdx
5:  test qword ptr [r14 + SR_JOIN], JT_RIGHT    # RIGHT / FULL: materialize the rows
    jz 8f
    mov rdi, r14
    call src_open
    mov rdi, r14                    # collect them
    call src_collect
    mov r15, rax
    mov qword ptr [r14 + SR_RS], r15
    mov qword ptr [r14 + SR_MODE], SM_RS
    mov rdi, qword ptr [r15 + RS_N]
    inc rdi
    call _sql_alloc
    mov qword ptr [r14 + SR_MATCH], rax
8:  inc r13
    jmp 1b
99: LEAVE

# ROWSET* src_collect(src) — the remaining rows, copied
#   rbx src (x19), r12 rows (x20)
src_collect:
    ENTER
    mov rbx, rdi
    mov rdi, qword ptr [rbx + SR_NCOL]
    inc rdi
    call _rs_new
    mov r12, rax
1:  mov rdi, rbx
    call src_next
    test rax, rax
    jz 9f
    mov rdi, r12
    call _rs_push
    mov rdi, rax
    mov rsi, qword ptr [rbx + SR_ROW]
    mov rdx, qword ptr [rbx + SR_NCOL]
    cmp qword ptr [rbx + SR_KIND], SK_TABLE
    jne 2f
    inc rdx
2:  imul rdx, rdx, SLOT_SIZE
    call _mem_copy
    jmp 1b
9:  mov rax, r12
    LEAVE

# void src_open(src)
#   rbx src (x19), r12 CTE* (x20)
src_open:
    ENTER
    mov rbx, rdi
    mov qword ptr [rbx + SR_POS], 0
    mov qword ptr [rbx + SR_EOF], 0
    cmp qword ptr [rbx + SR_MODE], SM_RS
    je 99f
    mov rax, qword ptr [rbx + SR_KIND]
    cmp rax, SK_TABLE
    je 10f
    cmp rax, SK_SUBQ
    je 20f
    cmp rax, SK_RCTE
    je 40f
    cmp rax, SK_RSELF
    je 99f
    # table-valued functions / pragmas: rows for the current arguments
    mov rdi, rbx
    call _sql_tvf_run
    mov qword ptr [rbx + SR_RS], rax
    LEAVE
10: mov rdi, rbx
    call table_open
    LEAVE
20: mov r12, qword ptr [rbx + SR_CTE]   # a CTE: materialized once (uncorrelated)
    test r12, r12
    jz 21f
    mov rdi, qword ptr [rbx + SR_SUB]
    test qword ptr [rdi + SL_FLAGS], SLF_CORREL
    jnz 22f
    mov rax, qword ptr [r12 + CT_RS]
    test rax, rax
    jz 24f
    mov rcx, qword ptr [r12 + CT_GEN]
    SQLT r11
    cmp rcx, qword ptr [r11 + SQT_GEN]
    je 23f
24: cmp qword ptr [r12 + CT_MAT], 0  # AS MATERIALIZED: stored, so no subtype
    jne 25f
    mov rdi, qword ptr [rbx + SR_SUB]
    mov esi, SLF_ST_COL
    call _sql_mark_st
25: mov rdi, qword ptr [rbx + SR_SUB]
    mov rsi, -1
    xor edx, edx
    call run_sel
    mov qword ptr [r12 + CT_RS], rax
    LDQ rcx, SQT_GEN
    mov qword ptr [r12 + CT_GEN], rcx
    jmp 23f
21: mov rdi, qword ptr [rbx + SR_SUB]
    mov esi, SLF_ST_COL
    call _sql_mark_st
    mov rdi, qword ptr [rbx + SR_SUB]
    call run_cached
    jmp 23f
22: cmp qword ptr [r12 + CT_MAT], 0
    jne 26f
    mov esi, SLF_ST_COL             # (rdi = SR_SUB)
    call _sql_mark_st
26: mov rdi, qword ptr [rbx + SR_SUB]
    mov rsi, -1
    xor edx, edx
    call run_sel
23: mov qword ptr [rbx + SR_RS], rax
    LEAVE
40: mov rdi, rbx
    call rcte_open
99: LEAVE

# bool src_next(src) — the next row in SR_ROW
#   rbx src (x19)
src_next:
    ENTER
    mov rbx, rdi
    cmp qword ptr [rbx + SR_MODE], SM_RS
    je 20f
    mov rax, qword ptr [rbx + SR_KIND]
    cmp rax, SK_TABLE
    je 10f
    cmp rax, SK_RCTE
    je 40f
    cmp rax, SK_RSELF
    je 30f
20: mov rax, qword ptr [rbx + SR_RS]    # rows of a ROWSET
    mov rcx, qword ptr [rbx + SR_POS]
    cmp rcx, qword ptr [rax + RS_N]
    jae 8f
    mov rdx, qword ptr [rax + RS_ROWS]
    mov rdx, qword ptr [rdx + rcx * 8]
    mov qword ptr [rbx + SR_ROW], rdx
    inc rcx
    mov qword ptr [rbx + SR_POS], rcx
    mov eax, 1
    LEAVE
10: mov rdi, rbx
    call table_next
    LEAVE
30: cmp qword ptr [rbx + SR_POS], 0
    jne 8f
    mov qword ptr [rbx + SR_POS], 1
    mov rax, qword ptr [rbx + SR_CTE]
    mov rax, qword ptr [rax + CT_CUR]
    mov qword ptr [rbx + SR_ROW], rax
    mov eax, 1
    LEAVE
40: mov rdi, rbx
    call rcte_next
    LEAVE
8:  xor eax, eax
    LEAVE

# --------------------------------------------------------------------------
#  recursive CTEs: a queue fed by the recursive part, one row at a time
# --------------------------------------------------------------------------

# void rcte_open(src)
#   rbx src (x19), r12 CTE* (x20), r13 recursive SEL (x21), r14 initial
#   rows (x22), r15 i (x23)
rcte_open:
    ENTER
    mov rbx, rdi
    mov r12, qword ptr [rbx + SR_CTE]
    mov r13, qword ptr [r12 + CT_RECSEL]
    # LIMIT / OFFSET of the CTE body
    mov rdi, r13
    mov rsi, -1
    call eval_limits
    mov rax, qword ptr [r13 + SL_LIMV]
    mov qword ptr [rbx + SR_LIMLEFT], rax
    mov rax, qword ptr [r13 + SL_OFFV]
    mov qword ptr [rbx + SR_OFFLEFT], rax
    mov rdi, qword ptr [r12 + CT_INITSEL]
    mov rsi, -1
    xor edx, edx
    call run_sel
    mov r14, rax
    mov rdi, qword ptr [r12 + CT_NCOL]
    call _rs_new
    mov qword ptr [rbx + SR_RQ], rax
    mov qword ptr [rbx + SR_RQPOS], 0
    xor r15d, r15d
1:  cmp r15, qword ptr [r14 + RS_N]
    jae 9f
    mov rax, qword ptr [r14 + RS_ROWS]
    mov rsi, qword ptr [rax + r15 * 8]
    mov rdi, rbx
    call rcte_add
    inc r15
    jmp 1b
9:  LEAVE

# void rcte_add(src, row) — queue it (UNION: unless seen before)
#   rbx src (x19), r12 row (x20), r13 queue (x21), r14 CTE* (x22)
rcte_add:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, qword ptr [rbx + SR_RQ]
    mov r14, qword ptr [rbx + SR_CTE]
    mov rax, qword ptr [r14 + CT_RECSEL]
    cmp qword ptr [rax + SL_OP], CO_UNION
    jne 5f
    mov rdi, qword ptr [r14 + CT_NCOL]
    xor esi, esi
    call ks_all
    mov rdx, rax
    mov rdi, r13
    mov rsi, r12
    call rs_contains
    test rax, rax
    jnz 9f
5:  mov rdi, r13
    mov rsi, r12
    call ptr_push
9:  LEAVE

# bool rcte_next(src)
#   rbx src (x19), r12 CTE* (x20), r13 queue (x21), r14 position (x22),
#   r15 row (x23); [rsp] produced rows (x24), [rsp+8] i (x25)
rcte_next:
    ENTER 16
    mov rbx, rdi
    mov r12, qword ptr [rbx + SR_CTE]
1:  cmp qword ptr [rbx + SR_LIMLEFT], 0
    je 8f
    mov r13, qword ptr [rbx + SR_RQ]
    mov r14, qword ptr [rbx + SR_RQPOS]
    cmp r14, qword ptr [r13 + RS_N]
    jae 8f
    call _sql_guard
    mov rdi, rbx                    # the next row: ORDER BY makes the queue
    call rcte_pick                  # a priority queue
    mov r15, rax                    # the row
    inc r14
    mov qword ptr [rbx + SR_RQPOS], r14
    mov qword ptr [r12 + CT_CUR], r15
    # run the recursive part on it
    mov rdi, qword ptr [r12 + CT_RECSEL]
    mov rsi, -1
    mov edx, RUN_NOORDER
    call run_core
    mov qword ptr [rsp], rax
    mov qword ptr [rsp + 8], 0
2:  mov rcx, qword ptr [rsp + 8]
    mov rax, qword ptr [rsp]
    cmp rcx, qword ptr [rax + RS_N]
    jae 3f
    mov rax, qword ptr [rax + RS_ROWS]
    mov rsi, qword ptr [rax + rcx * 8]
    mov rdi, rbx
    call rcte_add
    inc qword ptr [rsp + 8]
    jmp 2b
3:  mov rax, qword ptr [rbx + SR_OFFLEFT]
    test rax, rax
    jz 4f
    dec rax
    mov qword ptr [rbx + SR_OFFLEFT], rax
    jmp 1b
4:  mov rax, qword ptr [rbx + SR_LIMLEFT]
    test rax, rax
    js 5f
    dec rax
    mov qword ptr [rbx + SR_LIMLEFT], rax
5:  mov qword ptr [rbx + SR_ROW], r15
    mov eax, 1
    LEAVE
8:  xor eax, eax
    LEAVE

# row* rcte_pick(src) — the row at SR_RQPOS; with ORDER BY the smallest of
# the rest is swapped there first (ties: queue order)
#   rbx src (x19), r12 CTE* (x20), r13 queue (x21), r14 position (x22),
#   r15 recursive SEL (x23); [rsp] ks (x24), [rsp+8] best (x25),
#   [rsp+16] i (x26)
rcte_pick:
    ENTER 32
    mov rbx, rdi
    mov r12, qword ptr [rbx + SR_CTE]
    mov r13, qword ptr [rbx + SR_RQ]
    mov r14, qword ptr [rbx + SR_RQPOS]
    mov r15, qword ptr [r12 + CT_RECSEL]
    cmp qword ptr [r15 + SL_ORDER], 0
    je 8f
    mov rdi, r15
    mov rsi, qword ptr [r12 + CT_NCOL]
    call order_ks
    mov qword ptr [rsp], rax
    mov qword ptr [rsp + 8], r14    # best
    lea rax, [r14 + 1]
    mov qword ptr [rsp + 16], rax
1:  mov rcx, qword ptr [rsp + 16]
    cmp rcx, qword ptr [r13 + RS_N]
    jae 3f
    mov rax, qword ptr [r13 + RS_ROWS]
    mov rdi, qword ptr [rax + rcx * 8]
    mov rdx, qword ptr [rsp + 8]
    mov rsi, qword ptr [rax + rdx * 8]
    mov rdx, qword ptr [rsp]
    call _sql_row_cmp
    test rax, rax
    jns 2f
    mov rax, qword ptr [rsp + 16]
    mov qword ptr [rsp + 8], rax
2:  inc qword ptr [rsp + 16]
    jmp 1b
3:  mov rcx, qword ptr [rsp + 8]    # move best to the front, keeping the
    cmp rcx, r14                    # others in queue order
    je 8f
    mov rax, qword ptr [r13 + RS_ROWS]
    mov rdx, qword ptr [rax + rcx * 8]
4:  cmp rcx, r14
    jbe 5f
    mov r8, qword ptr [rax + rcx * 8 - 8]
    mov qword ptr [rax + rcx * 8], r8
    dec rcx
    jmp 4b
5:  mov qword ptr [rax + r14 * 8], rdx
8:  mov rax, qword ptr [r13 + RS_ROWS]
    mov rax, qword ptr [rax + r14 * 8]
    LEAVE

# --------------------------------------------------------------------------
#  table cursors
# --------------------------------------------------------------------------

# (pager) pager() — leaf, clobbers rax only
pager:
    LDQ rax, SQT_DB
    mov rax, qword ptr [rax + DB_PAGER]
    ret

# void table_open(src) — position by the plan
#   rbx src (x19), r12 TB* (x20), r13 plan (x21), r14 IX* (x22), r15 key
#   (x23); [rsp] equality terms (x24), [rsp+8] SR_PEQ (x25), [rsp+16] seek
#   fields (x26)
table_open:
    cmp qword ptr [rdi + SR_REV], 0
    jne table_open_rev
    ENTER 32
    mov rbx, rdi
    mov r12, qword ptr [rbx + SR_TAB]
    mov r13, qword ptr [rbx + SR_PLAN]
    cmp r13, PL_INDEX
    jae 30f
    # the table b-tree
    call pager
    mov rsi, rax
    mov rdi, qword ptr [rbx + SR_CUR]
    mov rdx, qword ptr [r12 + TB_ROOT]
    mov ecx, BT_TABLE
    test qword ptr [r12 + TB_FLAGS], TBF_WITHOUT_ROWID
    jz 1f
    mov ecx, BT_INDEX
1:  call _bt_cursor_init
    cmp r13, PL_ROWID_EQ
    je 10f
    cmp r13, PL_ROWID_RANGE
    je 20f
    mov rdi, qword ptr [rbx + SR_CUR]
    call _bt_first
    mov qword ptr [rbx + SR_EOF], rdx
    mov rdi, rax
    call bt_check
    LEAVE
10: mov rax, qword ptr [rbx + SR_PEQ]   # rowid = expr
    mov rdi, qword ptr [rax + 8]
    call _sql_eval
    TAB_ARGS
    mov ecx, AFF_INTEGER
    call _sql_affinity
    cmp rax, V_INT
    jne 18f
    mov rsi, rdx
    mov rdi, qword ptr [rbx + SR_CUR]
    call _bt_seek_rowid             # (err, eof, exact)
    xor r8d, r8d
    test rcx, rcx
    sete r8b
    or r8, rdx
    mov qword ptr [rbx + SR_EOF], r8
    mov qword ptr [rbx + SR_LIMLEFT], -1    # one row only
    mov rdi, rax
    call bt_check
    LEAVE
18: mov qword ptr [rbx + SR_EOF], 1
    LEAVE
20: # rowid range: [lo, hi] as integers (a superset; WHERE decides)
    mov rax, qword ptr [rbx + SR_PLO]
    test rax, rax
    jz 22f
    mov rdi, qword ptr [rax + 8]
    call _sql_eval
    TAB_ARGS
    mov ecx, 1
    call range_int                  # (status, value)
    cmp rax, 2
    je 18b
    test rax, rax
    jz 22f
    mov rsi, rdx
    mov rdi, qword ptr [rbx + SR_CUR]
    call _bt_seek_rowid
    mov qword ptr [rbx + SR_EOF], rdx
    mov rdi, rax
    call bt_check
    jmp 23f
22: mov rdi, qword ptr [rbx + SR_CUR]
    call _bt_first
    mov qword ptr [rbx + SR_EOF], rdx
    mov rdi, rax
    call bt_check
23: mov rax, 0x7fffffffffffffff     # hi
    mov qword ptr [rbx + SR_LIMLEFT], rax
    mov rax, qword ptr [rbx + SR_PHI]
    test rax, rax
    jz 29f
    mov rdi, qword ptr [rax + 8]
    call _sql_eval
    TAB_ARGS
    xor ecx, ecx
    call range_int
    cmp rax, 2
    je 18b
    test rax, rax
    jz 29f
    mov qword ptr [rbx + SR_LIMLEFT], rdx
29: LEAVE
30: # an index b-tree
    call pager
    mov rsi, rax
    mov r14, qword ptr [rbx + SR_IDX]
    mov rdi, qword ptr [rbx + SR_ICUR]
    mov rdx, qword ptr [r14 + IX_ROOT]
    mov ecx, BT_INDEX
    call _bt_cursor_init
    call pager
    mov rsi, rax
    mov rdi, qword ptr [rbx + SR_CUR]
    mov rdx, qword ptr [r12 + TB_ROOT]
    mov ecx, BT_TABLE
    call _bt_cursor_init
    # the key: equality values, then the lower bound
    mov r15, qword ptr [rbx + SR_KEY]
    test r15, r15
    jnz 31f
    mov rdi, qword ptr [r14 + IX_NFIELD]
    inc rdi
    imul rdi, rdi, SLOT_SIZE
    call _sql_alloc
    mov r15, rax
    mov qword ptr [rbx + SR_KEY], r15
31: mov qword ptr [rsp], 0
    mov rax, qword ptr [rbx + SR_PEQ]
    mov qword ptr [rsp + 8], rax
    test rax, rax
    jz 34f
32: mov rcx, qword ptr [rsp]
    mov rax, qword ptr [rsp + 8]
    cmp rcx, qword ptr [rax + L_N]
    jae 34f
    mov rax, qword ptr [rax + L_DATA]
    mov rdi, qword ptr [rax + rcx * 8]
    call term_value
    test rax, rax
    jz 18b                          # = NULL: nothing matches
    imul r8, qword ptr [rsp], SLOT_SIZE
    add r8, r15
    STSLOT r8
    inc qword ptr [rsp]
    jmp 32b
34: mov rax, qword ptr [rsp]
    mov qword ptr [rbx + SR_NEQ], rax
    mov qword ptr [rsp + 16], rax   # key fields for the seek
    mov rdi, qword ptr [rbx + SR_PLO]
    test rdi, rdi
    jz 35f
    call term_value
    test rax, rax
    jz 18b
    imul r8, qword ptr [rsp], SLOT_SIZE
    add r8, r15
    STSLOT r8
    inc qword ptr [rsp + 16]
35: mov rdi, qword ptr [rbx + SR_PHI]   # the upper bound, kept after the key
    test rdi, rdi
    jz 36f
    call term_value
    test rax, rax
    jz 18b
    imul r8, qword ptr [r14 + IX_NFIELD], SLOT_SIZE
    add r8, r15
    STSLOT r8
36: mov rdx, qword ptr [rsp + 16]
    test rdx, rdx
    jz 37f
    mov rdi, qword ptr [rbx + SR_ICUR]
    mov rsi, r15
    mov rcx, qword ptr [r14 + IX_KI]
    call _bt_seek_index
    mov qword ptr [rbx + SR_EOF], rdx
    mov rdi, rax
    call bt_check
    LEAVE
37: mov rdi, qword ptr [rbx + SR_ICUR]
    call _bt_first
    mov qword ptr [rbx + SR_EOF], rdx
    mov rdi, rax
    call bt_check
    LEAVE

# (t,a,b) term_value(pair) — the other side of an index term, with the
# comparison's affinity applied; t = 0 (NULL) never matches
#   rbx pair (x19); [rsp] the value (slot)
term_value:
    ENTER 32
    mov rbx, rdi
    mov rdi, qword ptr [rbx + 8]
    call _sql_eval
    STSLOT rsp
    mov rdi, qword ptr [rbx]
    mov rsi, qword ptr [rbx + 8]
    call _sql_cmp_aff
    mov rsi, rax
    mov rdi, rsp
    call _sql_apply_cmp_aff
    mov rax, qword ptr [rsp]
    mov rdx, qword ptr [rsp + 8]
    mov rcx, qword ptr [rsp + 16]
    LEAVE

# (status, value) range_int(t, a, b, is_lo) — a rowid bound: 0 none,
# 1 value, 2 nothing can match. rax status, rdx value.
#   rbx is_lo (x19)
range_int:
    push rbx                        # (aligns rsp for the call)
    mov rbx, rcx
    mov ecx, AFF_NUMERIC
    call _sql_affinity
    test rax, rax
    jz 7f                           # NULL: nothing
    cmp rax, V_INT
    je 5f
    cmp rax, V_FLOAT
    jne 6f
    movq xmm0, rdx
    mov rcx, 0x43e0000000000000     # 2^63
    movq xmm1, rcx
    ucomisd xmm0, xmm1
    jae 3f                          # (unordered: not taken, as arm b.ge)
    mov rcx, 0xc3e0000000000000     # -2^63
    movq xmm1, rcx
    ucomisd xmm0, xmm1
    jb 4f                           # (unordered: taken, as arm b.lt)
    cvttsd2si rdx, xmm0             # |x| < 2^63: exact truncation
    cvtsi2sd xmm1, rdx
    test rbx, rbx
    jz 2f
    ucomisd xmm1, xmm0              # lo: floor
    jbe 5f
    dec rdx
    jmp 5f
2:  ucomisd xmm1, xmm0              # hi: ceil
    jae 5f
    inc rdx
    jmp 5f
3:  test rbx, rbx                   # ≥ 2^63: lo → nothing, hi → none
    jnz 7f
    jmp 8f
4:  test rbx, rbx                   # < -2^63: hi → nothing, lo → none
    jz 7f
8:  xor eax, eax
    jmp 9f
5:  mov eax, 1
    jmp 9f
6:  xor eax, eax                    # TEXT / BLOB: no integer bound
    test rbx, rbx                   # text > numbers: lo → nothing
    jz 9f
    mov eax, 2
    jmp 9f
7:  mov eax, 2
9:  pop rbx
    ret

# void table_open_rev(src) — backwards: the plan's rowids, collected
# forwards, then visited from the end
#   rbx src (x19), r12 LIST (x20)
table_open_rev:
    ENTER
    mov rbx, rdi
    mov qword ptr [rbx + SR_REV], 0
    call table_open
    xor r12d, r12d
1:  mov rdi, rbx
    call table_next
    test rax, rax
    jz 2f
    mov rax, qword ptr [rbx + SR_TAB]
    imul rax, qword ptr [rax + TB_NCOL], SLOT_SIZE
    add rax, qword ptr [rbx + SR_ROW]
    mov rsi, qword ptr [rax + 8]
    mov rdi, r12
    call _list_push
    mov r12, rax
    jmp 1b
2:  mov qword ptr [rbx + SR_REV], 1
    mov qword ptr [rbx + SR_RBUF], r12
    xor eax, eax
    test r12, r12
    jz 3f
    mov rax, qword ptr [r12 + L_N]
3:  mov qword ptr [rbx + SR_RN], rax
    LEAVE

# bool table_next_rev(src)
#   rbx src (x19), r12 exact (x20)
table_next_rev:
    ENTER
    mov rbx, rdi
1:  mov rax, qword ptr [rbx + SR_RN]
    test rax, rax
    jz 8f
    dec rax
    mov qword ptr [rbx + SR_RN], rax
    mov rcx, qword ptr [rbx + SR_RBUF]
    mov rcx, qword ptr [rcx + L_DATA]
    mov rsi, qword ptr [rcx + rax * 8]
    mov rdi, qword ptr [rbx + SR_CUR]
    call _bt_seek_rowid
    mov r12, rcx
    mov rdi, rax
    call bt_check
    test r12, r12
    jz 1b
    mov rdi, rbx
    call table_row
    mov eax, 1
    LEAVE
8:  xor eax, eax
    LEAVE

# bool table_next(src)
#   rbx src (x19), r12 TB* (x20), r13 plan (x21), r14 IX* (x22), r15 index
#   record (x23); [rsp] payload ptr / key (x24), [rsp+8] payload len /
#   field (x25), [rsp+16] rowid (x26), [rsp+24] exact (x27)
table_next:
    cmp qword ptr [rdi + SR_REV], 0
    jne table_next_rev
    ENTER 32
    mov rbx, rdi
    mov r12, qword ptr [rbx + SR_TAB]
    mov r13, qword ptr [rbx + SR_PLAN]
    cmp r13, PL_INDEX
    jae 30f
    cmp qword ptr [rbx + SR_EOF], 0
    jne 80f
    cmp qword ptr [rbx + SR_POS], 0
    je 2f
    cmp r13, PL_ROWID_EQ
    je 80f
    mov rdi, qword ptr [rbx + SR_CUR]
    call _bt_next
    mov qword ptr [rbx + SR_EOF], rdx
    mov rdi, rax
    call bt_check
    cmp qword ptr [rbx + SR_EOF], 0
    jne 80f
2:  mov qword ptr [rbx + SR_POS], 1
    cmp r13, PL_ROWID_RANGE
    jne 3f
    mov rax, qword ptr [rbx + SR_CUR]
    mov rax, qword ptr [rax + CUR_ROWID]
    cmp rax, qword ptr [rbx + SR_LIMLEFT]
    jg 79f
3:  mov rdi, rbx
    call table_row
    mov eax, 1
    LEAVE
30: # index plans
    mov r14, qword ptr [rbx + SR_IDX]
31: cmp qword ptr [rbx + SR_EOF], 0
    jne 80f
    cmp qword ptr [rbx + SR_POS], 0
    je 32f
    mov rdi, qword ptr [rbx + SR_ICUR]
    call _bt_next
    mov qword ptr [rbx + SR_EOF], rdx
    mov rdi, rax
    call bt_check
    cmp qword ptr [rbx + SR_EOF], 0
    jne 80f
32: mov qword ptr [rbx + SR_POS], 1
    mov rdi, qword ptr [rbx + SR_ICUR]
    call _bt_payload                # (ptr, len, err)
    mov qword ptr [rsp], rax
    mov qword ptr [rsp + 8], rdx
    mov rdi, rcx
    call bt_check
    mov rdi, qword ptr [rsp]
    mov rsi, qword ptr [rsp + 8]
    mov rdx, qword ptr [rbx + SR_IBUF]
    mov rcx, qword ptr [r14 + IX_NFIELD]
    mov r8, qword ptr [rbx + SR_COPY]
    call _rec_decode                # (ncols, err)
    mov rdi, rdx
    call bt_check
    # still within the equality prefix?
    mov r15, qword ptr [rbx + SR_IBUF]
    mov rax, qword ptr [rbx + SR_KEY]
    mov qword ptr [rsp], rax
    mov qword ptr [rsp + 8], 0
33: mov rcx, qword ptr [rsp + 8]
    cmp rcx, qword ptr [rbx + SR_NEQ]
    jae 34f
    imul rax, rcx, SLOT_SIZE
    lea rdi, [r15 + rax]
    mov rsi, qword ptr [rsp]
    add rsi, rax
    mov rdx, qword ptr [r14 + IX_COLLS]
    mov rdx, qword ptr [rdx + rcx * 8]
    call _sq_value_cmp
    test eax, eax
    jnz 79f
    inc qword ptr [rsp + 8]
    jmp 33b
34: cmp qword ptr [rbx + SR_PHI], 0     # the upper bound
    je 35f
    imul rdi, qword ptr [rsp + 8], SLOT_SIZE
    add rdi, r15
    cmp qword ptr [rdi], 0
    je 35f                          # NULL entries: before any bound
    imul rsi, qword ptr [r14 + IX_NFIELD], SLOT_SIZE
    add rsi, qword ptr [rsp]
    mov rdx, qword ptr [r14 + IX_COLLS]
    mov rcx, qword ptr [rsp + 8]
    mov rdx, qword ptr [rdx + rcx * 8]
    call _sq_value_cmp
    cmp eax, 0
    jg 79f
35: # the row: from the index alone (covering), or the table by rowid
    imul rax, qword ptr [r14 + IX_NFIELD], SLOT_SIZE
    lea rax, [r15 + rax - SLOT_SIZE]
    cmp qword ptr [rax], V_INT
    jne 31b                         # corrupt entry: skip
    mov rax, qword ptr [rax + 8]    # rowid
    mov qword ptr [rsp + 16], rax
    cmp r13, PL_INDEX_SCAN
    je 40f
    mov rdi, qword ptr [rbx + SR_CUR]
    mov rsi, rax
    call _bt_seek_rowid
    mov qword ptr [rsp + 24], rcx
    mov rdi, rax
    call bt_check
    cmp qword ptr [rsp + 24], 0
    je 31b
    mov rdi, rbx
    call table_row
    mov eax, 1
    LEAVE
40: # covering: NULL row, then the index fields
    #   r8 row (x27), r9 ncol (x9), r10 i (x10), r11 nkey (x11): real_on_read
    #   keeps them
    mov r8, qword ptr [rbx + SR_BUF]
    mov qword ptr [rbx + SR_ROW], r8
    mov r9, qword ptr [r12 + TB_NCOL]
    xor r10d, r10d
41: cmp r10, r9
    jae 42f
    imul rax, r10, SLOT_SIZE
    add rax, r8
    mov qword ptr [rax], 0
    mov qword ptr [rax + 8], 0
    mov qword ptr [rax + 16], 0
    inc r10
    jmp 41b
42: imul rax, r9, SLOT_SIZE         # the rowid slot
    add rax, r8
    mov rcx, qword ptr [rsp + 16]
    mov qword ptr [rax], V_INT
    mov qword ptr [rax + 8], rcx
    mov qword ptr [rax + 16], 0
    mov rax, qword ptr [r12 + TB_IPK]
    test rax, rax
    js 43f
    imul rax, rax, SLOT_SIZE
    add rax, r8
    mov qword ptr [rax], V_INT
    mov qword ptr [rax + 8], rcx
    mov qword ptr [rax + 16], 0
43: xor r10d, r10d
    mov r11, qword ptr [r14 + IX_NKEY]
44: cmp r10, r11
    jae 46f
    mov rax, qword ptr [r14 + IX_COLS]
    mov rsi, qword ptr [rax + r10 * 8]  # table column
    test rsi, rsi
    js 45f
    imul rax, r10, SLOT_SIZE
    add rax, r15
    imul rdx, rsi, SLOT_SIZE
    add rdx, r8
    mov rcx, qword ptr [rax]
    mov qword ptr [rdx], rcx
    mov rcx, qword ptr [rax + 8]
    mov qword ptr [rdx + 8], rcx
    mov rcx, qword ptr [rax + 16]
    mov qword ptr [rdx + 16], rcx
    mov rdi, r12                    # REAL affinity on read
    call real_on_read
45: inc r10
    mov r11, qword ptr [r14 + IX_NKEY]
    jmp 44b
46: mov eax, 1
    LEAVE
79: mov qword ptr [rbx + SR_EOF], 1
80: xor eax, eax
    LEAVE

# void real_on_read(tb, col, slot*) — leaf, clobbers only rax and xmm0
# (the argument registers and r8..r11 are kept): a REAL column's integer
# value reads back as REAL
real_on_read:
    imul rax, rsi, CO_SIZE
    add rax, qword ptr [rdi + TB_COLS]
    cmp qword ptr [rax + CO_AFF], AFF_REAL
    jne 1f
    cmp qword ptr [rdx], V_INT
    jne 1f
    cvtsi2sd xmm0, qword ptr [rdx + 8]
    movq qword ptr [rdx + 8], xmm0
    mov qword ptr [rdx], V_FLOAT
1:  ret

# void table_row(src) — decode the table cursor's row into SR_BUF
#   rbx src (x19), r12 TB* (x20), r13 fields in the record (x21), r14 row
#   (x22), r15 record (x23); [rsp] TB_RECPOS (x24), [rsp+8] column (x25),
#   [rsp+16] destination (x26), [rsp+24] SR_GENX (x23 in the last loop)
table_row:
    ENTER 32
    mov rbx, rdi
    mov r12, qword ptr [rbx + SR_TAB]
    mov rdi, qword ptr [rbx + SR_CUR]
    call _bt_payload
    mov r13, rax
    mov r14, rdx
    mov rdi, rcx
    call bt_check
    mov rdi, r13
    mov rsi, r14
    mov rdx, qword ptr [rbx + SR_TMP]
    mov rcx, qword ptr [r12 + TB_NCOL]
    inc rcx
    mov r8, qword ptr [rbx + SR_COPY]
    call _rec_decode
    mov r13, rax                    # fields in the record
    mov rdi, rdx
    call bt_check
    mov r14, qword ptr [rbx + SR_BUF]
    mov qword ptr [rbx + SR_ROW], r14
    mov r15, qword ptr [rbx + SR_TMP]
    mov rax, qword ptr [r12 + TB_RECPOS]
    mov qword ptr [rsp], rax
    mov qword ptr [rsp + 8], 0
1:  mov rcx, qword ptr [rsp + 8]
    cmp rcx, qword ptr [r12 + TB_NCOL]
    jae 5f
    imul rdx, rcx, SLOT_SIZE
    add rdx, r14                    # destination
    mov qword ptr [rsp + 16], rdx
    cmp rcx, qword ptr [r12 + TB_IPK]
    jne 2f
    mov rax, qword ptr [rbx + SR_CUR]
    mov rax, qword ptr [rax + CUR_ROWID]
    mov qword ptr [rdx], V_INT
    mov qword ptr [rdx + 8], rax
    mov qword ptr [rdx + 16], 0
    jmp 4f
2:  mov rax, qword ptr [rsp]
    mov rax, qword ptr [rax + rcx * 8]  # record field
    test rax, rax
    js 3f
    cmp rax, r13
    jae 31f                         # past the record: the column's default
    imul rax, rax, SLOT_SIZE
    add rax, r15
    mov r8, qword ptr [rax]
    mov qword ptr [rdx], r8
    mov r8, qword ptr [rax + 8]
    mov qword ptr [rdx + 8], r8
    mov r8, qword ptr [rax + 16]
    mov qword ptr [rdx + 16], r8
    mov rdi, r12
    mov rsi, rcx
    call real_on_read
    jmp 4f
31: mov rdi, r12
    mov rsi, rcx
    call col_default
    mov r8, qword ptr [rsp + 16]
    STSLOT r8
    jmp 4f
3:  mov qword ptr [rdx], 0          # a virtual column: NULL
    mov qword ptr [rdx + 8], 0
    mov qword ptr [rdx + 16], 0
4:  inc qword ptr [rsp + 8]
    jmp 1b
5:  imul rdx, rcx, SLOT_SIZE        # the rowid slot (rcx = TB_NCOL)
    add rdx, r14
    mov rax, qword ptr [rbx + SR_CUR]
    mov rax, qword ptr [rax + CUR_ROWID]
    mov qword ptr [rdx], V_INT
    mov qword ptr [rdx + 8], rax
    mov qword ptr [rdx + 16], 0
    mov rax, qword ptr [rbx + SR_GENX]  # VIRTUAL generated columns: computed
    test rax, rax                   # from the row, with the column's affinity
    jz 9f
    mov qword ptr [rsp + 24], rax
    mov qword ptr [rsp + 8], 0
6:  mov rcx, qword ptr [rsp + 8]
    cmp rcx, qword ptr [r12 + TB_NCOL]
    jae 9f
    mov rax, qword ptr [rsp + 24]
    mov rdi, qword ptr [rax + rcx * 8]
    test rdi, rdi
    jz 7f
    call _sql_eval
    TAB_ARGS
    mov rax, qword ptr [r12 + TB_COLS]
    imul rcx, qword ptr [rsp + 8], CO_SIZE
    mov rcx, qword ptr [rax + rcx + CO_AFF]
    call _sql_affinity
    imul r8, qword ptr [rsp + 8], SLOT_SIZE
    add r8, r14
    STSLOT r8
7:  inc qword ptr [rsp + 8]
    jmp 6b
9:  LEAVE

# (t,a,b) col_default(tb, col) — a column added later: its DEFAULT
col_default:
    mov rax, qword ptr [rdi + TB_COLS]
    imul rsi, rsi, CO_SIZE
    mov rdi, qword ptr [rax + rsi + CO_DFLT]
    test rdi, rdi
    jnz const_value
    xor eax, eax                    # V_NULL
    xor edx, edx
    xor ecx, ecx
    ret

# (t,a,b) const_value(expr) — literals, signs, parentheses
const_value:
    mov rax, qword ptr [rdi + E_OP]
    cmp rax, OP_LIT
    je 1f
    cmp rax, OP_NEG
    je 1f
    xor eax, eax
    xor edx, edx
    xor ecx, ecx
    ret
1:  jmp _sql_eval
