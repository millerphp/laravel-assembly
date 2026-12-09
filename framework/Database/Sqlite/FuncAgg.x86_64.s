# ============================================================================
#  SQL function library — aggregates (x86-64 port of FuncAgg.arm64.s): count,
#  sum, total, avg, min, max, group_concat / string_agg. SQLite 3.45.2's
#  func.c semantics (sum/total/avg use its Kahan-Babuska-Neumaier summation;
#  scalar SSE2, the same operations in the same order as the arm build).
#  Contract: framework/View/ENGINE.md, "SQL engine" → "Function library":
#    rax       step(state, argv, argc, ctx)   1 = this row became the group's
#                                             selected row (min/max)
#    (t,a,b)   final(state, ctx)              in rax, rdx, rcx
#  state = SF_STATE zeroed bytes per group. TEXT/BLOB kept in a state are
#  copied into the arena (argument bytes may live in the page cache).
# ============================================================================
.include "laravel.inc"
.include "mem.inc"
.include "sqlite.inc"

# SumCtx
.equ S_RSUM,   0
.equ S_RERR,   8
.equ S_ISUM,   16
.equ S_CNT,    24
.equ S_APPROX, 32
.equ S_OVRFL,  40
.equ S_SIZE,   48

# min/max: [has, slot]
.equ M_HAS,  0
.equ M_SLOT, 8
.equ M_SIZE, 32

# group_concat: [started, ptr, len, cap]
.equ G_STARTED, 0
.equ G_PTR,     8
.equ G_LEN,     16
.equ G_CAP,     24
.equ G_SIZE,    32

SECTION_CSTRING
l_overflow: .asciz "integer overflow"
l_comma:    .asciz ","

SECTION_TEXT

# ---------------------------------------------------------------------------
#  count(X) / count(*)
# ---------------------------------------------------------------------------
FN _sqlf_count_step
    test rdx, rdx
    jz 1f
    cmp qword ptr [rsi], 0
    je 2f
1:  inc qword ptr [rdi]
2:  xor eax, eax
    ret

FN _sqlf_count_final
    mov rdx, qword ptr [rdi]
    mov eax, V_INT
    ret

# ---------------------------------------------------------------------------
#  Kahan-Babuska-Neumaier summation (kahanBabuskaNeumaierStep etc.)
# ---------------------------------------------------------------------------

# Lkbn_step(p, xmm0 = r) — leaf
Lkbn_step:
    movsd xmm1, qword ptr [rdi + S_RSUM]    # s
    movapd xmm2, xmm1
    addsd xmm2, xmm0                        # t = s + r
    movq rax, xmm1
    btr rax, 63
    movq xmm3, rax                          # |s|
    movq rax, xmm0
    btr rax, 63
    movq xmm4, rax                          # |r|
    movsd xmm5, qword ptr [rdi + S_RERR]
    ucomisd xmm3, xmm4
    jbe 1f                                  # not |s| > |r| (unordered too)
    movapd xmm6, xmm1                       # (s - t) + r
    subsd xmm6, xmm2
    addsd xmm6, xmm0
    jmp 2f
1:  movapd xmm6, xmm0                       # (r - t) + s
    subsd xmm6, xmm2
    addsd xmm6, xmm1
2:  addsd xmm5, xmm6
    movsd qword ptr [rdi + S_RERR], xmm5
    movsd qword ptr [rdi + S_RSUM], xmm2
    ret

# (big, small, isbig) Lkbn_split(i) — leaf, keeps rdi; |i| >= 2^52:
# (i - i%16384, i%16384, 1), else (i, 0, 0). Uses rax, rdx, rcx, r8
Lkbn_split:
    mov rax, rdi
    mov r8, 0x10000000000000
    cmp rdi, r8
    jge 1f
    neg r8
    cmp rdi, r8
    jle 1f
    xor edx, edx
    xor ecx, ecx
    ret
1:  cqo
    mov r8d, 16384
    idiv r8                                 # rdx = C's % (truncating)
    mov rax, rdi
    sub rax, rdx
    mov ecx, 1
    ret

# Lkbn_step_int(p, i)    (arm x19 p → rbx, x20 small → r12, [sp+40] isbig → r13)
Lkbn_step_int:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov rdi, rsi
    call Lkbn_split
    mov r12, rdx
    mov r13, rcx
    cvtsi2sd xmm0, rax
    mov rdi, rbx
    call Lkbn_step
    test r13, r13
    jz 1f
    cvtsi2sd xmm0, r12
    mov rdi, rbx
    call Lkbn_step
1:  pop r13
    pop r12
    pop rbx
    ret

# Lkbn_init(p, i)    (arm x19 p → r9: Lkbn_split leaves it alone)
Lkbn_init:
    sub rsp, 8
    mov r9, rdi
    mov rdi, rsi
    call Lkbn_split
    cvtsi2sd xmm0, rax
    cvtsi2sd xmm1, rdx
    movsd qword ptr [r9 + S_RSUM], xmm0
    movsd qword ptr [r9 + S_RERR], xmm1
    add rsp, 8
    ret

# ---------------------------------------------------------------------------
#  sum(X) / total(X) / avg(X) — sumStep + sumFinalize / totalFinalize /
#  avgFinalize
#  (arm x19 state → rbx, x20 argv → r12, x21 type → r13, x22 value → r14)
# ---------------------------------------------------------------------------
FN _sqlf_sum_step
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov rdi, rsi
    call _sqlu_numeric
    test rax, rax
    jz 9f
    mov r13, rax                    # type
    mov r14, rdx
    inc qword ptr [rbx + S_CNT]
    cmp qword ptr [rbx + S_APPROX], 0
    jne 5f
    cmp r13, V_INT
    je 2f
    mov rdi, rbx
    mov rsi, qword ptr [rbx + S_ISUM]
    call Lkbn_init
    mov qword ptr [rbx + S_APPROX], 1
    jmp 6f
2:  mov rax, qword ptr [rbx + S_ISUM]
    add rax, r14
    jo 3f
    mov qword ptr [rbx + S_ISUM], rax
    jmp 9f
3:  mov qword ptr [rbx + S_OVRFL], 1
    mov rdi, rbx
    mov rsi, qword ptr [rbx + S_ISUM]
    call Lkbn_init
    mov qword ptr [rbx + S_APPROX], 1
    mov rdi, rbx
    mov rsi, r14
    call Lkbn_step_int
    jmp 9f
5:  cmp r13, V_INT
    jne 51f
    mov rdi, rbx
    mov rsi, r14
    call Lkbn_step_int
    jmp 9f
51: mov qword ptr [rbx + S_OVRFL], 0
6:  # the value as a double (sqlite3_value_double of the argument)
    mov rdi, qword ptr [r12]
    mov rsi, qword ptr [r12 + 8]
    mov rdx, qword ptr [r12 + 16]
    call _sql_real
    movq xmm0, rax
    mov rdi, rbx
    call Lkbn_step
9:  xor eax, eax
    LEAVE

# xmm0 Lsum_real(p) — leaf; rSum (+ rErr unless NaN), or (double)iSum
Lsum_real:
    cmp qword ptr [rdi + S_APPROX], 0
    je 2f
    movsd xmm0, qword ptr [rdi + S_RSUM]
    movsd xmm1, qword ptr [rdi + S_RERR]
    ucomisd xmm1, xmm1
    jp 1f
    addsd xmm0, xmm1
1:  ret
2:  cvtsi2sd xmm0, qword ptr [rdi + S_ISUM]
    ret

FN _sqlf_sum_final
    cmp qword ptr [rdi + S_CNT], 0
    je 8f
    cmp qword ptr [rdi + S_APPROX], 0
    jne 1f
    mov rdx, qword ptr [rdi + S_ISUM]
    mov eax, V_INT
    ret
1:  cmp qword ptr [rdi + S_OVRFL], 0
    jne 2f
    sub rsp, 8
    call Lsum_real
    add rsp, 8
    jmp Lret_real
2:  sub rsp, 8
    mov rdi, rsi
    lea rsi, [rip + l_overflow]
    call _sql_error
    add rsp, 8
8:  mov eax, V_NULL
    ret

FN _sqlf_total_final
    sub rsp, 8
    call Lsum_real
    add rsp, 8
    jmp Lret_real

FN _sqlf_avg_final
    mov rax, qword ptr [rdi + S_CNT]
    test rax, rax
    jz 8f
    push rax                        # cnt (arm [sp+16])
    call Lsum_real
    pop rax
    cvtsi2sd xmm1, rax
    divsd xmm0, xmm1
    jmp Lret_real
8:  mov eax, V_NULL
    ret

# (t,a,b) Lret_real(xmm0) — leaf; a REAL result, NaN → NULL
# (sqlite3_result_double)
Lret_real:
    ucomisd xmm0, xmm0
    jp 1f
    movq rdx, xmm0
    mov eax, V_FLOAT
    ret
1:  mov eax, V_NULL
    ret

# ---------------------------------------------------------------------------
#  min(X) / max(X) — minmaxStep + minMaxFinalize. SFF_PASS: outside windows
#  the argument may be V_JSON; _sql_cmp ignores the subtype, the copy and
#  the result keep it (sqlite3VdbeMemCopy / sqlite3_result_value)
#  (arm x19 state → rbx, x20 argv → r12, x21 ctx → r13, x22 is-max → r14)
# ---------------------------------------------------------------------------
FN _sqlf_max_step
    mov r8d, 1
    jmp Lminmax_step
FN _sqlf_min_step
    xor r8d, r8d
Lminmax_step:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rcx
    mov r14, r8
    cmp qword ptr [rsi], 0
    jne 1f
    xor eax, eax                    # NULL: selected only before any value
    cmp qword ptr [rbx + M_HAS], 0
    sete al
    LEAVE
1:  cmp qword ptr [rbx + M_HAS], 0
    je 5f
    lea rdi, [rbx + M_SLOT]
    mov rsi, r12
    mov rdx, qword ptr [r13 + CTX_COLL]
    call _sql_cmp
    test r14, r14
    jz 2f
    test rax, rax
    js 5f                           # max: best < arg
    jmp 8f
2:  test rax, rax
    jg 5f                           # min: best > arg
8:  xor eax, eax
    LEAVE
5:  mov qword ptr [rbx + M_HAS], 1
    lea rdi, [rbx + M_SLOT]
    mov rsi, r12
    call _sqlu_slot_copy
    mov eax, 1
    LEAVE

FN _sqlf_minmax_final
    cmp qword ptr [rdi + M_HAS], 0
    je 1f
    mov rcx, qword ptr [rdi + M_SLOT + 16]
    mov rdx, qword ptr [rdi + M_SLOT + 8]
    mov rax, qword ptr [rdi + M_SLOT]
    ret
1:  mov eax, V_NULL
    ret

# _sqlu_slot_copy(dst, src) — TEXT/BLOB bytes copied into the arena (a
# JSON subtype is kept: min/max return their pick as it came)
# (arm x19 dst → rbx, x20 type → r12, x21 ptr → r13, x22 len → r14)
FN _sqlu_slot_copy
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov rbx, rdi
    mov r12, qword ptr [rsi]
    mov r13, qword ptr [rsi + 8]
    mov r14, qword ptr [rsi + 16]
    mov qword ptr [rbx], r12
    mov qword ptr [rbx + 8], r13
    mov qword ptr [rbx + 16], r14
    cmp r12, V_STR
    je 1f
    cmp r12, V_JSON
    je 1f
    cmp r12, V_BLOB
    jne 9f
1:  lea rdi, [r14 + 1]
    call _arena_alloc
    test rax, rax
    jz 9f
    mov qword ptr [rbx + 8], rax
    mov rdi, rax
    mov rsi, r13
    mov rdx, r14
    call _mem_copy
9:  add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

# ---------------------------------------------------------------------------
#  group_concat(X [, SEP]) / string_agg(X, SEP) — groupConcatStep
#  (arm x19 state → rbx, x20 argv → r12, x21 argc → r13, x22 started → r14)
# ---------------------------------------------------------------------------
FN _sqlf_group_concat_step
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    cmp qword ptr [rsi], 0
    je 9f
    mov r14, qword ptr [rbx + G_STARTED]
    mov qword ptr [rbx + G_STARTED], 1
    test r14, r14
    jz 5f                           # the first value: no separator
    cmp r13, 2
    jge 2f
    mov rdi, rbx
    lea rsi, [rip + l_comma]
    mov edx, 1
    call Lgc_append
    jmp 5f
2:  lea rdi, [r12 + 24]
    call _sqlu_text
    test rcx, rcx
    jnz 5f
    mov rsi, rax
    mov rdi, rbx
    call Lgc_append                 # (n already in rdx)
5:  mov rdi, r12
    call _sqlu_text
    mov rsi, rax
    mov rdi, rbx
    call Lgc_append
9:  xor eax, eax
    LEAVE

FN _sqlf_group_concat_final
    cmp qword ptr [rdi + G_STARTED], 0
    je 1f
    mov rdx, qword ptr [rdi + G_PTR]
    mov rcx, qword ptr [rdi + G_LEN]
    mov eax, V_STR
    ret
1:  mov eax, V_NULL
    ret

# Lgc_append(state, src, n) — grows the arena buffer
# (arm x19 state → rbx, x20 src → r12, x21 n → r13, x22 cap → r14,
#  x23 new buffer → r15)
Lgc_append:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rax, qword ptr [rbx + G_LEN]
    mov rcx, qword ptr [rbx + G_CAP]
    lea r8, [rax + r13]
    cmp r8, rcx
    jbe 2f
    mov rdi, rcx
    lea rsi, [r8 + 64]
    call _mem_grow
    mov r14, rax
    mov rdi, rax
    call _arena_alloc
    test rax, rax
    jnz 1f
    call _sql_throw_nomem           # TOOBIG past MEMORY_ITEM_MAX, else NOMEM
1:  mov r15, rax
    mov rdi, rax
    mov rsi, qword ptr [rbx + G_PTR]
    mov rdx, qword ptr [rbx + G_LEN]
    call _mem_copy
    mov qword ptr [rbx + G_PTR], r15
    mov qword ptr [rbx + G_CAP], r14
2:  mov rdi, qword ptr [rbx + G_PTR]
    mov rax, qword ptr [rbx + G_LEN]
    add rdi, rax
    add rax, r13
    mov qword ptr [rbx + G_LEN], rax
    mov rsi, r12
    mov rdx, r13
    call _mem_copy
9:  pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
