# ============================================================================
#  SQL window functions (x86-64 port of Window.arm64.s) — over the stage rows
#  a windowed SELECT core collected ([source snapshot | aggregate values |
#  window values]): per window, the rows sorted by PARTITION BY + ORDER BY,
#  peer groups, frames (ROWS / RANGE / GROUPS, offsets, EXCLUDE), the
#  built-ins (row_number, rank, dense_rank, percent_rank, cume_dist, ntile,
#  lag, lead, first_value, last_value, nth_value) and aggregates over frames
#  (recomputed per row with a fresh state). The rows then come out in the
#  last window's order through _sql_project.
#  Contract: framework/View/ENGINE.md, "SQL engine"; layouts: sql.inc.
#
#    void _sql_window_run(sel)
#
#  Local leaves (own contracts, documented per function): wc_stage_row
#  keeps every argument register; excluded / range_bound / nth_arg touch
#  only caller-saved registers.
# ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"

# window context (WC), one per window being computed
.equ WC_SEL, 0
.equ WC_WN, 8
.equ WC_DEF, 16
.equ WC_ROWS, 24            # key rows of the current partition (pointer array)
.equ WC_M, 32               # rows in the partition
.equ WC_NP, 40
.equ WC_NO, 48
.equ WC_GRP, 56             # peer group of each row
.equ WC_GS, 64              # first row of each group
.equ WC_GE, 72              # one past the last row of each group
.equ WC_NG, 80
.equ WC_FTYPE, 88
.equ WC_SOFF, 96            # start offset (int, or double bits for RANGE)
.equ WC_EOFF, 104
.equ WC_STAGE, 112          # stage row pointers
.equ WC_DESC, 120           # RANGE: the ORDER BY term is DESC
.equ WC_STYPE, 128
.equ WC_ETYPE, 136
.equ WC_EXCL, 144
.equ WC_KEYS, 152           # RANGE: per row key as double bits (NULL → flag)
.equ WC_KNULL, 160          # per row: key is NULL / TEXT / BLOB
.equ WC_SIZE, 176

SECTION_CSTRING
l_ntile:   .asciz "argument of ntile must be a positive integer"
l_nth:     .asciz "second argument to nth_value must be a positive integer"
l_soff_i:  .asciz "frame starting offset must be a non-negative integer"
l_eoff_i:  .asciz "frame ending offset must be a non-negative integer"
l_soff_n:  .asciz "frame starting offset must be a non-negative number"
l_eoff_n:  .asciz "frame ending offset must be a non-negative number"
l_range1:  .asciz "RANGE with offset PRECEDING/FOLLOWING requires one ORDER BY expression"
l_unsupp:  .asciz "unsupported frame specification"

SECTION_TEXT

# void win_restore(sel, row) — sources, aggregate and window values
#   rbx sel (x19), r12 row (x20), r13 list (x21), r14 i (x22)
win_restore:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    call _sql_snap_restore
    mov r13, qword ptr [rbx + SL_AGGS]
    test r13, r13
    jz 3f
    xor r14d, r14d
1:  cmp r14, qword ptr [r13 + L_N]
    jae 3f
    mov rax, qword ptr [r13 + L_DATA]
    mov rax, qword ptr [rax + r14*8]
    mov rcx, qword ptr [rax + AG_IDX]
    imul rcx, rcx, SLOT_SIZE
    add rcx, r12
    mov rdx, qword ptr [rcx]
    mov qword ptr [rax + AG_VAL], rdx
    mov rdx, qword ptr [rcx + 8]
    mov qword ptr [rax + AG_VAL + 8], rdx
    mov rdx, qword ptr [rcx + 16]
    mov qword ptr [rax + AG_VAL + 16], rdx
    inc r14
    jmp 1b
3:  mov r13, qword ptr [rbx + SL_WINS]
    xor r14d, r14d
4:  cmp r14, qword ptr [r13 + L_N]
    jae 9f
    mov rax, qword ptr [r13 + L_DATA]
    mov rax, qword ptr [rax + r14*8]
    mov rcx, qword ptr [rax + WN_IDX]
    imul rcx, rcx, SLOT_SIZE
    add rcx, r12
    mov rdx, qword ptr [rcx]
    mov qword ptr [rax + WN_VAL], rdx
    mov rdx, qword ptr [rcx + 8]
    mov qword ptr [rax + WN_VAL + 8], rdx
    mov rdx, qword ptr [rcx + 16]
    mov qword ptr [rax + WN_VAL + 16], rdx
    inc r14
    jmp 4b
9:  LEAVE

# row* wc_stage_row(wc, i) — leaf: the stage row of partition row i.
# Clobbers only rax, r10, r11 (rdi, rsi, rdx, rcx, r8 are kept: wc_store
# relies on it).
wc_stage_row:
    mov rax, qword ptr [rdi + WC_ROWS]
    mov rax, qword ptr [rax + rsi*8]        # key row
    mov r10, qword ptr [rdi + WC_NP]
    add r10, qword ptr [rdi + WC_NO]
    imul r10, r10, SLOT_SIZE
    mov rax, qword ptr [rax + r10 + 8]      # its stage index
    mov r11, qword ptr [rdi + WC_STAGE]
    mov rax, qword ptr [r11 + rax*8]
    ret

# void wc_restore(wc, i)
wc_restore:
    call wc_stage_row
    mov rsi, rax
    mov rdi, qword ptr [rdi + WC_SEL]
    jmp win_restore

# (t,a,b) wc_eval_at(wc, i, expr)
#   rbx expr (x19)
wc_eval_at:
    push rbx
    mov rbx, rdx
    call wc_restore
    mov rdi, rbx
    call _sql_eval
    pop rbx
    ret

# void wc_store(wc, i, t, a, b) — the window value of partition row i
wc_store:
    call wc_stage_row                       # keeps rdi, rsi, rdx, rcx, r8
    mov r10, qword ptr [rdi + WC_WN]
    mov r10, qword ptr [r10 + WN_IDX]
    imul r10, r10, SLOT_SIZE
    add rax, r10
    mov qword ptr [rax], rdx
    mov qword ptr [rax + 8], rcx
    mov qword ptr [rax + 16], r8
    ret

# void _sql_window_run(sel)
#   rbx sel (x19), r12 stage rowset (x20), r13 n (x21), r14 wc (x22),
#   r15 SL_WINS (x23) then the final order (x27); [rsp] i (x24),
#   [rsp+8] key width (x26), [rsp+16] final order (x27)
FN _sql_window_run
    ENTER 32
    mov rbx, rdi
    call _sql_win_stage
    mov r12, rax
    mov r13, qword ptr [r12 + RS_N]
    test r13, r13
    jz 99f
    mov edi, WC_SIZE
    call _sql_alloc
    mov r14, rax
    mov qword ptr [r14 + WC_SEL], rbx
    mov rax, qword ptr [r12 + RS_ROWS]
    mov qword ptr [r14 + WC_STAGE], rax
    mov qword ptr [rsp + 16], 0             # the final order (key rows of the last window)
    mov r15, qword ptr [rbx + SL_WINS]
    mov qword ptr [rsp], 0
1:  mov rax, qword ptr [rsp]
    cmp rax, qword ptr [r15 + L_N]
    jae 50f
    mov rcx, qword ptr [r15 + L_DATA]
    mov rcx, qword ptr [rcx + rax*8]        # WN*
    mov qword ptr [r14 + WC_WN], rcx
    mov rdi, r14
    mov rsi, r13
    call win_one
    mov qword ptr [rsp + 16], rax
    inc qword ptr [rsp]
    jmp 1b
50: # output in the last window's order
    mov r15, qword ptr [rsp + 16]
    mov rax, qword ptr [r14 + WC_NP]
    add rax, qword ptr [r14 + WC_NO]
    mov qword ptr [rsp + 8], rax
    mov qword ptr [rsp], 0
51: mov rax, qword ptr [rsp]
    cmp rax, r13
    jae 99f
    mov rcx, qword ptr [r15 + rax*8]
    mov rdx, qword ptr [rsp + 8]
    imul rdx, rdx, SLOT_SIZE
    mov rcx, qword ptr [rcx + rdx + 8]
    mov rdx, qword ptr [r14 + WC_STAGE]
    mov rsi, qword ptr [rdx + rcx*8]
    mov rdi, rbx
    call win_restore
    mov rdi, rbx
    call _sql_project
    inc qword ptr [rsp]
    jmp 51b
99: LEAVE

# row** win_one(wc, n) — computes one window's values for every stage row;
# returns the key rows in the window's order
#   rbx wc (x19), r12 n (x20), r13 def (x21), r14 np (x22), r15 no (x23);
#   [rsp] key rows (x24), [rsp+8] key width / partition end (x25),
#   [rsp+16] row index / full KS (x26), [rsp+24] key row / partition KS (x27),
#   [rsp+32] column / partition start (x28)
win_one:
    ENTER 48
    mov rbx, rdi
    mov r12, rsi
    mov rax, qword ptr [rbx + WC_WN]
    mov r13, qword ptr [rax + WN_DEF]
    mov qword ptr [rbx + WC_DEF], r13
    xor r14d, r14d
    mov rax, qword ptr [r13 + WD_PART]
    test rax, rax
    jz 1f
    mov r14, qword ptr [rax + L_N]
1:  mov qword ptr [rbx + WC_NP], r14
    xor r15d, r15d
    mov rax, qword ptr [r13 + WD_ORDER]
    test rax, rax
    jz 2f
    mov r15, qword ptr [rax + L_N]
2:  mov qword ptr [rbx + WC_NO], r15
    mov rdi, rbx
    call frame_setup
    # key rows [part | order | index]
    lea rdi, [r12*8]
    call _sql_alloc
    mov qword ptr [rsp], rax
    lea rax, [r14 + r15]
    mov qword ptr [rsp + 8], rax
    mov qword ptr [rsp + 16], 0
3:  mov rax, qword ptr [rsp + 16]
    cmp rax, r12
    jae 6f
    mov rdi, qword ptr [rsp + 8]
    inc rdi
    imul rdi, rdi, SLOT_SIZE
    call _sql_alloc
    mov qword ptr [rsp + 24], rax
    mov rcx, qword ptr [rsp]
    mov rdx, qword ptr [rsp + 16]
    mov qword ptr [rcx + rdx*8], rax
    mov rcx, qword ptr [rsp + 8]
    imul rcx, rcx, SLOT_SIZE
    add rcx, rax
    mov qword ptr [rcx], V_INT
    mov qword ptr [rcx + 8], rdx
    mov rax, qword ptr [rbx + WC_STAGE]
    mov rsi, qword ptr [rax + rdx*8]
    mov rdi, qword ptr [rbx + WC_SEL]
    call win_restore
    mov qword ptr [rsp + 32], 0
4:  mov rax, qword ptr [rsp + 32]
    cmp rax, qword ptr [rsp + 8]
    jae 5f
    cmp rax, r14
    jae 41f
    mov rcx, qword ptr [r13 + WD_PART]
    mov rcx, qword ptr [rcx + L_DATA]
    mov rdi, qword ptr [rcx + rax*8]
    jmp 42f
41: mov rcx, qword ptr [r13 + WD_ORDER]
    mov rcx, qword ptr [rcx + L_DATA]
    mov rdx, rax
    sub rdx, r14
    mov rcx, qword ptr [rcx + rdx*8]
    mov rdi, qword ptr [rcx + OT_EXPR]
42: call _sql_eval
    mov r8, qword ptr [rsp + 32]
    imul r8, r8, SLOT_SIZE
    add r8, qword ptr [rsp + 24]
    mov qword ptr [r8], rax
    mov qword ptr [r8 + 8], rdx
    mov qword ptr [r8 + 16], rcx
    inc qword ptr [rsp + 32]
    jmp 4b
5:  inc qword ptr [rsp + 16]
    jmp 3b
6:  # sort by partition, then order
    mov rdi, rbx
    xor esi, esi
    mov rdx, qword ptr [rsp + 8]
    call win_ks
    mov qword ptr [rsp + 16], rax
    mov rdi, qword ptr [rsp]
    mov rsi, r12
    mov rdx, rax
    call _sql_msort
    # partition by partition
    mov rdi, rbx                            # KS of the partition columns only
    xor esi, esi
    mov rdx, r14
    call win_ks
    mov qword ptr [rsp + 24], rax
    mov qword ptr [rsp + 32], 0             # partition start
7:  mov rax, qword ptr [rsp + 32]
    cmp rax, r12
    jae 9f
    inc rax                                 # its end
    mov qword ptr [rsp + 8], rax
8:  mov rcx, qword ptr [rsp + 8]
    cmp rcx, r12
    jae 81f
    test r14, r14
    jz 80f
    mov rdx, qword ptr [rsp]
    mov rdi, qword ptr [rdx + rcx*8]
    mov rax, qword ptr [rsp + 32]
    mov rsi, qword ptr [rdx + rax*8]
    mov rdx, qword ptr [rsp + 24]
    call _sql_row_cmp
    test rax, rax
    jnz 81f
80: inc qword ptr [rsp + 8]
    jmp 8b
81: mov rax, qword ptr [rsp + 32]
    mov rcx, qword ptr [rsp]
    lea rcx, [rcx + rax*8]
    mov qword ptr [rbx + WC_ROWS], rcx
    mov rcx, qword ptr [rsp + 8]
    sub rcx, rax
    mov qword ptr [rbx + WC_M], rcx
    mov rdi, rbx
    call win_partition
    mov rax, qword ptr [rsp + 8]
    mov qword ptr [rsp + 32], rax
    jmp 7b
9:  mov rax, qword ptr [rsp]
    LEAVE

# KS* win_ks(wc, from, to) — key columns [from, to) of the key rows; the
# partition part ascending, the order part with the terms' flags
#   rbx wc (x19), r12 to (x21), r13 ks (x23), r14 entry (x24), r15 def (x25);
#   [rsp] np (x26), [rsp+8] column (x27; starts at from, x20)
win_ks:
    ENTER 16
    mov rbx, rdi
    mov qword ptr [rsp + 8], rsi
    mov r12, rdx
    mov rdi, rdx
    sub rdi, rsi
    imul rdi, rdi, KSE_SIZE
    add rdi, KS_E
    call _sql_alloc
    mov r13, rax
    mov rax, r12
    sub rax, qword ptr [rsp + 8]
    mov qword ptr [r13 + KS_N], rax
    lea r14, [r13 + KS_E]
    mov r15, qword ptr [rbx + WC_DEF]
    mov rax, qword ptr [rbx + WC_NP]
    mov qword ptr [rsp], rax
1:  mov rax, qword ptr [rsp + 8]
    cmp rax, r12
    jae 9f
    mov qword ptr [r14 + KSE_COL], rax
    cmp rax, qword ptr [rsp]
    jae 2f
    mov rcx, qword ptr [r15 + WD_PART]
    mov rcx, qword ptr [rcx + L_DATA]
    mov rdi, qword ptr [rcx + rax*8]
    mov qword ptr [r14 + KSE_FLAGS], 0
    jmp 3f
2:  mov rcx, qword ptr [r15 + WD_ORDER]
    mov rcx, qword ptr [rcx + L_DATA]
    sub rax, qword ptr [rsp]
    mov rcx, qword ptr [rcx + rax*8]
    mov rdx, qword ptr [rcx + OT_FLAGS]
    mov qword ptr [r14 + KSE_FLAGS], rdx
    mov rdi, qword ptr [rcx + OT_EXPR]
3:  call _sql_expr_coll
    LA rcx, _coll_binary
    xor edx, edx
    cmp rax, rcx
    cmove rax, rdx
    mov qword ptr [r14 + KSE_COLL], rax
    add r14, KSE_SIZE
    inc qword ptr [rsp + 8]
    jmp 1b
9:  mov rax, r13
    LEAVE

# void frame_setup(wc) — frame type, bounds and offsets of the window
#   rbx wc (x19), r12 def (x20), r13 ftype (x21), r14 stype (x22),
#   r15 etype (x23)
frame_setup:
    ENTER
    mov rbx, rdi
    mov r12, qword ptr [rbx + WC_DEF]
    mov r13, qword ptr [r12 + WD_FTYPE]
    mov r14, qword ptr [r12 + WD_STYPE]
    mov r15, qword ptr [r12 + WD_ETYPE]
    mov rax, qword ptr [r12 + WD_EXCL]
    mov qword ptr [rbx + WC_EXCL], rax
    cmp r13, FR_ROWS
    jb 1f
    cmp r13, FR_GROUPS
    jbe 2f
1:  # default: RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
    mov r13, FR_RANGE
    mov r14, FB_UNB_PREC
    mov r15, FB_CURRENT
    mov qword ptr [rbx + WC_EXCL], 0
2:  mov qword ptr [rbx + WC_FTYPE], r13
    mov qword ptr [rbx + WC_STYPE], r14
    mov qword ptr [rbx + WC_ETYPE], r15
    # unsupported combinations
    cmp r14, FB_CURRENT
    jne 3f
    cmp r15, FB_PREC
    je 90f
3:  cmp r14, FB_FOLL
    jne 4f
    cmp r15, FB_PREC
    je 90f
    cmp r15, FB_CURRENT
    je 90f
4:  # RANGE with an offset: one ORDER BY term
    cmp r13, FR_RANGE
    jne 5f
    cmp r14, FB_PREC
    je 41f
    cmp r14, FB_FOLL
    je 41f
    cmp r15, FB_PREC
    je 41f
    cmp r15, FB_FOLL
    jne 5f
41: cmp qword ptr [rbx + WC_NO], 1
    jne 91f
    mov rax, qword ptr [r12 + WD_ORDER]
    mov rax, qword ptr [rax + L_DATA]
    mov rax, qword ptr [rax]
    mov rax, qword ptr [rax + OT_FLAGS]
    and rax, OTF_DESC
    mov qword ptr [rbx + WC_DESC], rax
5:  # offsets
    cmp r14, FB_PREC
    je 51f
    cmp r14, FB_FOLL
    jne 52f
51: mov rdi, qword ptr [r12 + WD_SEXPR]
    mov rsi, r13
    xor edx, edx
    call frame_offset
    mov qword ptr [rbx + WC_SOFF], rax
52: cmp r15, FB_PREC
    je 53f
    cmp r15, FB_FOLL
    jne 9f
53: mov rdi, qword ptr [r12 + WD_EEXPR]
    mov rsi, r13
    mov edx, 1
    call frame_offset
    mov qword ptr [rbx + WC_EOFF], rax
9:  LEAVE
90: LA rdi, l_unsupp
    call _sql_throw
91: LA rdi, l_range1
    call _sql_throw

# int|bits frame_offset(expr, ftype, is_end)
#   rbx ftype (x19), r12 is_end (x20)
frame_offset:
    ENTER
    mov rbx, rsi
    mov r12, rdx
    call _sql_eval
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    mov ecx, AFF_NUMERIC
    call _sql_affinity
    cmp rbx, FR_RANGE
    je 5f
    cmp rax, V_INT
    jne 8f
    test rdx, rdx
    js 8f
    mov rax, rdx
    LEAVE
5:  cmp rax, V_INT
    jne 6f
    test rdx, rdx
    js 81f
    cvtsi2sd xmm0, rdx
    movq rax, xmm0
    LEAVE
6:  cmp rax, V_FLOAT
    jne 81f
    movq xmm0, rdx
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jb 81f                                  # < 0 or NaN (arm b.lt)
    mov rax, rdx
    LEAVE
8:  LA rdi, l_soff_i
    test r12, r12
    jz 82f
    LA rdi, l_eoff_i
    jmp 82f
81: LA rdi, l_soff_n
    test r12, r12
    jz 82f
    LA rdi, l_eoff_n
82: call _sql_throw

# void win_partition(wc) — peer groups, then every row's value
#   rbx wc (x19), r12 m (x20), r13 rows (x21), r14 ks (x22), r15 group (x23);
#   [rsp] i (x24)
win_partition:
    ENTER 16
    mov rbx, rdi
    mov r12, qword ptr [rbx + WC_M]
    mov r13, qword ptr [rbx + WC_ROWS]
    # peer groups over the ORDER BY columns
    lea rdi, [r12*8]
    call _sql_alloc
    mov qword ptr [rbx + WC_GRP], rax
    lea rdi, [r12*8 + 8]
    call _sql_alloc
    mov qword ptr [rbx + WC_GS], rax
    lea rdi, [r12*8 + 8]
    call _sql_alloc
    mov qword ptr [rbx + WC_GE], rax
    mov rsi, qword ptr [rbx + WC_NP]
    mov rdx, rsi
    add rdx, qword ptr [rbx + WC_NO]
    mov rdi, rbx
    call win_ks
    mov r14, rax
    xor r15d, r15d                          # group
    mov rax, qword ptr [rbx + WC_GS]
    mov qword ptr [rax], 0
    mov qword ptr [rsp], 0
1:  mov rax, qword ptr [rsp]
    cmp rax, r12
    jae 3f
    test rax, rax
    jz 2f
    cmp qword ptr [rbx + WC_NO], 0
    je 2f
    mov rdi, qword ptr [r13 + rax*8]
    mov rsi, qword ptr [r13 + rax*8 - 8]
    mov rdx, r14
    call _sql_row_cmp
    test rax, rax
    jz 2f
    mov rax, qword ptr [rsp]
    mov rcx, qword ptr [rbx + WC_GE]
    mov qword ptr [rcx + r15*8], rax
    inc r15
    mov rcx, qword ptr [rbx + WC_GS]
    mov qword ptr [rcx + r15*8], rax
2:  mov rax, qword ptr [rsp]
    mov rcx, qword ptr [rbx + WC_GRP]
    mov qword ptr [rcx + rax*8], r15
    inc qword ptr [rsp]
    jmp 1b
3:  mov rcx, qword ptr [rbx + WC_GE]
    mov qword ptr [rcx + r15*8], r12
    inc r15
    mov qword ptr [rbx + WC_NG], r15
    # RANGE offsets: the ORDER BY key of each row as a number
    cmp qword ptr [rbx + WC_FTYPE], FR_RANGE
    jne 5f
    cmp qword ptr [rbx + WC_NO], 1
    jne 5f
    lea rdi, [r12*8]
    call _sql_alloc
    mov qword ptr [rbx + WC_KEYS], rax
    mov rdi, r12
    call _sql_alloc
    mov qword ptr [rbx + WC_KNULL], rax
    mov qword ptr [rsp], 0
4:  mov rax, qword ptr [rsp]
    cmp rax, r12
    jae 5f
    mov rax, qword ptr [r13 + rax*8]
    mov rcx, qword ptr [rbx + WC_NP]
    imul rcx, rcx, SLOT_SIZE
    add rax, rcx
    mov rdi, qword ptr [rax]
    mov rsi, qword ptr [rax + 8]
    mov rdx, qword ptr [rax + 16]
    cmp rdi, V_STR                          # NULL, TEXT, BLOB: no offset arithmetic;
    je 40f                                  # the frame is the row's peers
    cmp rdi, V_BLOB
    je 40f
    test rdi, rdi
    jnz 41f
40: mov rax, qword ptr [rbx + WC_KNULL]
    mov rcx, qword ptr [rsp]
    mov byte ptr [rax + rcx], 1
41: call _sql_real                          # (rdi, rsi, rdx intact)
    cmp qword ptr [rbx + WC_DESC], 0
    je 42f
    btc rax, 63
42: mov rcx, qword ptr [rbx + WC_KEYS]
    mov rdx, qword ptr [rsp]
    mov qword ptr [rcx + rdx*8], rax
    inc qword ptr [rsp]
    jmp 4b
5:  mov qword ptr [rsp], 0
6:  mov rsi, qword ptr [rsp]
    cmp rsi, r12
    jae 9f
    mov rdi, rbx
    call win_value
    inc qword ptr [rsp]
    jmp 6b
9:  LEAVE

# (fs, fe) frame_of(wc, i) — the frame of row i: rows [fs, fe] (fs > fe:
# empty); fs in rax, fe in rdx
#   rbx wc (x19), r12 i (x20), r13 m (x21), r14 group of i (x22),
#   r15 ftype (x23); [rsp] start (x24); the end (x25) is built in rcx
frame_of:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, qword ptr [rbx + WC_M]
    mov rax, qword ptr [rbx + WC_GRP]
    mov r14, qword ptr [rax + r12*8]        # group of i
    mov r15, qword ptr [rbx + WC_FTYPE]
    # start (built in rcx)
    mov rax, qword ptr [rbx + WC_STYPE]
    cmp rax, FB_UNB_PREC
    jne 1f
    xor ecx, ecx
    jmp 20f
1:  cmp rax, FB_CURRENT
    jne 2f
    mov rcx, r12
    cmp r15, FR_ROWS
    je 20f
    mov rdx, qword ptr [rbx + WC_GS]
    mov rcx, qword ptr [rdx + r14*8]
    jmp 20f
2:  cmp rax, FB_UNB_FOLL
    jne 3f
    mov rcx, r13
    jmp 20f
3:  mov r11, qword ptr [rbx + WC_SOFF]
    xor r10d, r10d
    cmp rax, FB_PREC
    sete r10b                               # preceding?
    cmp r15, FR_ROWS
    jne 5f
    test r10, r10
    jz 4f
    mov rcx, r12
    sub rcx, r11
    jge 20f
    xor ecx, ecx
    jmp 20f
4:  lea rcx, [r12 + r11]
    jmp 20f
5:  cmp r15, FR_GROUPS
    jne 7f
    test r10, r10
    jz 6f
    mov rax, r14
    sub rax, r11
    jge 51f
    xor eax, eax
51: mov rdx, qword ptr [rbx + WC_GS]
    mov rcx, qword ptr [rdx + rax*8]
    jmp 20f
6:  lea rax, [r14 + r11]
    mov rcx, r13
    cmp rax, qword ptr [rbx + WC_NG]
    jae 20f
    mov rdx, qword ptr [rbx + WC_GS]
    mov rcx, qword ptr [rdx + rax*8]
    jmp 20f
7:  # RANGE: the first row whose key ≥ key(i) ∓ offset
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r11
    mov rcx, r10
    xor r8d, r8d
    call range_bound
    mov rcx, rax
20: mov qword ptr [rsp], rcx
    # end (built in rcx)
    mov rax, qword ptr [rbx + WC_ETYPE]
    cmp rax, FB_UNB_FOLL
    jne 21f
    lea rcx, [r13 - 1]
    jmp 40f
21: cmp rax, FB_CURRENT
    jne 22f
    mov rcx, r12
    cmp r15, FR_ROWS
    je 40f
    mov rdx, qword ptr [rbx + WC_GE]
    mov rcx, qword ptr [rdx + r14*8]
    dec rcx
    jmp 40f
22: cmp rax, FB_UNB_PREC
    jne 23f
    mov rcx, -1
    jmp 40f
23: mov r11, qword ptr [rbx + WC_EOFF]
    xor r10d, r10d
    cmp rax, FB_PREC
    sete r10b
    cmp r15, FR_ROWS
    jne 25f
    test r10, r10
    jz 24f
    mov rcx, r12
    sub rcx, r11
    jmp 40f
24: lea rcx, [r12 + r11]
    jmp 40f
25: cmp r15, FR_GROUPS
    jne 27f
    test r10, r10
    jz 26f
    mov rcx, -1
    mov rax, r14
    sub rax, r11
    jl 40f
    mov rdx, qword ptr [rbx + WC_GE]
    mov rcx, qword ptr [rdx + rax*8]
    dec rcx
    jmp 40f
26: lea rax, [r14 + r11]
    mov rdx, qword ptr [rbx + WC_NG]
    dec rdx
    cmp rax, rdx
    cmova rax, rdx
    mov rdx, qword ptr [rbx + WC_GE]
    mov rcx, qword ptr [rdx + rax*8]
    dec rcx
    jmp 40f
27: mov rdi, rbx                            # RANGE: the last row whose key ≤ key(i) ∓ offset
    mov rsi, r12
    mov rdx, r11
    mov rcx, r10
    mov r8d, 1
    call range_bound
    mov rcx, rax
40: mov rax, qword ptr [rsp]
    xor edx, edx
    cmp rax, 0
    cmovl rax, rdx
    lea rdx, [r13 - 1]
    cmp rcx, rdx
    cmovg rcx, rdx
    mov rdx, rcx
    LEAVE

# int range_bound(wc, i, off_bits, preceding, is_end) — leaf (caller-saved
# registers only). RANGE frames with an offset: start = first row with
# key ≥ k(i) ∓ off; end = last row with key ≤ k(i) ∓ off (keys negated for
# DESC). A NULL key's frame is its peers (the NULL rows).
range_bound:
    mov r9, qword ptr [rdi + WC_M]
    mov rax, qword ptr [rdi + WC_KNULL]
    movzx eax, byte ptr [rax + rsi]
    test eax, eax
    jz 1f
    mov r10, qword ptr [rdi + WC_GRP]       # NULL: its peer group
    mov r10, qword ptr [r10 + rsi*8]
    mov rax, qword ptr [rdi + WC_GS]
    mov rax, qword ptr [rax + r10*8]
    test r8, r8
    jz 9f
    mov rax, qword ptr [rdi + WC_GE]
    mov rax, qword ptr [rax + r10*8]
    dec rax
    ret
1:  mov rax, qword ptr [rdi + WC_KEYS]
    movq xmm0, qword ptr [rax + rsi*8]
    movq xmm1, rdx
    test rcx, rcx
    jz 2f
    subsd xmm0, xmm1
    jmp 3f
2:  addsd xmm0, xmm1
3:  mov r10, qword ptr [rdi + WC_KEYS]
    mov r11, qword ptr [rdi + WC_KNULL]
    test r8, r8
    jnz 6f
    xor eax, eax                            # start: first non-NULL row with key ≥ t
4:  cmp rax, r9
    jae 9f
    cmp byte ptr [r11 + rax], 0
    jne 5f
    movq xmm1, qword ptr [r10 + rax*8]
    ucomisd xmm1, xmm0
    jae 9f                                  # key ≥ t (unordered: no, as arm b.ge)
5:  inc rax
    jmp 4b
6:  lea rax, [r9 - 1]                       # end: last non-NULL row with key ≤ t
7:  test rax, rax
    js 9f
    cmp byte ptr [r11 + rax], 0
    jne 8f
    movq xmm1, qword ptr [r10 + rax*8]
    ucomisd xmm0, xmm1
    jae 9f                                  # t ≥ key (unordered: no, as arm b.ls)
8:  dec rax
    jmp 7b
9:  ret

# bool excluded(wc, i, j) — leaf (rax, rcx, r8, r9)
excluded:
    mov rcx, qword ptr [rdi + WC_EXCL]
    test rcx, rcx
    jz 8f
    cmp rcx, FX_CURRENT
    jne 1f
    xor eax, eax
    cmp rsi, rdx
    sete al
    ret
1:  mov r8, qword ptr [rdi + WC_GRP]
    mov r9, qword ptr [r8 + rsi*8]
    cmp r9, qword ptr [r8 + rdx*8]
    jne 8f
    cmp rcx, FX_GROUP
    je 7f
    xor eax, eax                            # TIES: the group but not the row
    cmp rsi, rdx
    setne al
    ret
7:  mov eax, 1
    ret
8:  xor eax, eax
    ret

# void win_value(wc, i)
#   rbx wc (x19), r12 i (x20), r13 WN* (x21), r14 kind (x22), r15 group (x23);
#   [rsp..rsp+23] lag/lead default slot (arm's sp scratch), [rsp+32] m (x24),
#   [rsp+40] x25 (args list / fs), [rsp+48] x26 (offset / fe),
#   [rsp+56] x27 (nth / AG*), [rsp+64] x28 (row walked)
win_value:
    ENTER 80
    mov rbx, rdi
    mov r12, rsi
    mov r13, qword ptr [rbx + WC_WN]
    mov r14, qword ptr [r13 + WN_KIND]
    mov rax, qword ptr [rbx + WC_GRP]
    mov r15, qword ptr [rax + r12*8]        # group
    mov rax, qword ptr [rbx + WC_M]
    mov qword ptr [rsp + 32], rax
    test r14, r14
    jz 100f
    cmp r14, WK_ROW_NUMBER
    jne 2f
    lea rcx, [r12 + 1]
    jmp 90f
2:  cmp r14, WK_RANK
    jne 3f
    mov rax, qword ptr [rbx + WC_GS]
    mov rcx, qword ptr [rax + r15*8]
    inc rcx
    jmp 90f
3:  cmp r14, WK_DENSE_RANK
    jne 4f
    lea rcx, [r15 + 1]
    jmp 90f
4:  cmp r14, WK_PERCENT_RANK
    jne 5f
    xorpd xmm0, xmm0
    mov rax, qword ptr [rsp + 32]
    cmp rax, 1
    jbe 91f
    mov rcx, qword ptr [rbx + WC_GS]
    mov rcx, qword ptr [rcx + r15*8]
    cvtsi2sd xmm0, rcx
    dec rax
    cvtsi2sd xmm1, rax
    divsd xmm0, xmm1
    jmp 91f
5:  cmp r14, WK_CUME_DIST
    jne 6f
    mov rcx, qword ptr [rbx + WC_GE]
    mov rcx, qword ptr [rcx + r15*8]
    cvtsi2sd xmm0, rcx
    cvtsi2sd xmm1, qword ptr [rsp + 32]
    divsd xmm0, xmm1
    jmp 91f
6:  cmp r14, WK_NTILE
    jne 7f
    mov rax, qword ptr [r13 + WN_NODE]
    mov rax, qword ptr [rax + E_LIST]
    mov rax, qword ptr [rax + L_DATA]
    mov rdx, qword ptr [rax]
    mov rdi, rbx
    mov rsi, r12
    call wc_eval_at
    test rax, rax
    jz 92f                                  # NULL → NULL
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    call _sql_int
    cmp rax, 0
    jle 95f
    mov r8, rax                             # N
    mov rax, qword ptr [rsp + 32]
    xor edx, edx
    div r8
    mov r9, rax                             # nSize
    test r9, r9
    jnz 61f
    lea rcx, [r12 + 1]
    jmp 90f
61: mov r10, r9
    imul r10, r8
    mov r11, qword ptr [rsp + 32]
    sub r11, r10                            # nLarge = n - N*nSize
    lea r10, [r9 + 1]
    mov rsi, r11
    imul rsi, r10                           # iSmall
    cmp r12, rsi
    jae 62f
    mov rax, r12
    xor edx, edx
    div r10
    lea rcx, [rax + 1]
    jmp 90f
62: mov rax, r12
    sub rax, rsi
    xor edx, edx
    div r9
    add rax, r11
    lea rcx, [rax + 1]
    jmp 90f
7:  cmp r14, WK_LAG
    je 70f
    cmp r14, WK_LEAD
    jne 80f
70: # lag / lead (x, offset = 1, default = NULL)
    mov rax, qword ptr [r13 + WN_NODE]
    mov rax, qword ptr [rax + E_LIST]
    mov qword ptr [rsp + 40], rax
    mov qword ptr [rsp + 48], 1
    cmp qword ptr [rax + L_N], 2
    jb 71f
    mov rdx, qword ptr [rax + L_DATA]
    mov rdx, qword ptr [rdx + 8]
    mov rdi, rbx
    mov rsi, r12
    call wc_eval_at
    test rax, rax
    jz 92f
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    call _sql_int
    mov qword ptr [rsp + 48], rax
71: mov qword ptr [rsp], 0                  # the default
    mov qword ptr [rsp + 8], 0
    mov qword ptr [rsp + 16], 0
    mov rax, qword ptr [rsp + 40]
    cmp qword ptr [rax + L_N], 3
    jb 72f
    mov rdx, qword ptr [rax + L_DATA]
    mov rdx, qword ptr [rdx + 16]
    mov rdi, rbx
    mov rsi, r12
    call wc_eval_at
    mov qword ptr [rsp], rax
    mov qword ptr [rsp + 8], rdx
    mov qword ptr [rsp + 16], rcx
72: mov rax, qword ptr [rsp + 48]
    cmp r14, WK_LAG
    jne 73f
    neg rax
73: mov rsi, r12
    add rsi, rax
    jo 74f
    test rsi, rsi
    js 74f
    cmp rsi, qword ptr [rsp + 32]
    jae 74f
    mov rdx, qword ptr [rsp + 40]
    mov rdx, qword ptr [rdx + L_DATA]
    mov rdx, qword ptr [rdx]
    mov rdi, rbx
    call wc_eval_at
    jmp 93f
74: mov rax, qword ptr [rsp]
    mov rdx, qword ptr [rsp + 8]
    mov rcx, qword ptr [rsp + 16]
    jmp 93f
80: # first_value / last_value / nth_value over the frame
    mov rdi, rbx
    mov rsi, r12
    call frame_of
    mov qword ptr [rsp + 40], rax           # fs
    mov qword ptr [rsp + 48], rdx           # fe
    mov qword ptr [rsp + 56], 1             # nth
    cmp r14, WK_NTH_VALUE
    jne 81f
    mov rax, qword ptr [r13 + WN_NODE]
    mov rax, qword ptr [rax + E_LIST]
    mov rax, qword ptr [rax + L_DATA]
    mov rdx, qword ptr [rax + 8]
    mov rdi, rbx
    mov rsi, r12
    call wc_eval_at
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    call nth_arg
    mov qword ptr [rsp + 56], rax
81: cmp r14, WK_LAST_VALUE
    je 85f
    mov rax, qword ptr [rsp + 40]           # forward: the nth non-excluded row
    mov qword ptr [rsp + 64], rax
82: mov rdx, qword ptr [rsp + 64]
    cmp rdx, qword ptr [rsp + 48]
    jg 92f
    mov rdi, rbx
    mov rsi, r12
    call excluded
    test rax, rax
    jnz 83f
    dec qword ptr [rsp + 56]
    jz 88f
83: inc qword ptr [rsp + 64]
    jmp 82b
85: mov rax, qword ptr [rsp + 48]           # last_value: the last non-excluded row
    mov qword ptr [rsp + 64], rax
86: mov rdx, qword ptr [rsp + 64]
    cmp rdx, qword ptr [rsp + 40]
    jl 92f
    mov rdi, rbx
    mov rsi, r12
    call excluded
    test rax, rax
    jz 88f
    dec qword ptr [rsp + 64]
    jmp 86b
88: mov rax, qword ptr [r13 + WN_NODE]
    mov rax, qword ptr [rax + E_LIST]
    mov rax, qword ptr [rax + L_DATA]
    mov rdx, qword ptr [rax]
    mov rdi, rbx
    mov rsi, qword ptr [rsp + 64]
    call wc_eval_at
    jmp 93f
90: mov rdi, rbx                            # an INTEGER result in rcx
    mov rsi, r12
    mov edx, V_INT
    xor r8d, r8d
    call wc_store
    jmp 99f
91: movq rcx, xmm0                          # a REAL result in xmm0
    mov rdi, rbx
    mov rsi, r12
    mov edx, V_FLOAT
    xor r8d, r8d
    call wc_store
    jmp 99f
92: xor eax, eax                            # V_NULL
    xor edx, edx
    xor ecx, ecx
93: mov r8, rcx                             # (t,a,b) result
    mov rcx, rdx
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    call wc_store
    jmp 99f
95: LA rdi, l_ntile
    call _sql_throw
100: # an aggregate over the frame: a fresh state per row
    mov rdi, rbx
    mov rsi, r12
    call frame_of
    mov qword ptr [rsp + 40], rax           # fs
    mov qword ptr [rsp + 48], rdx           # fe
    mov rdi, qword ptr [r13 + WN_AG]
    mov qword ptr [rsp + 56], rdi
    call _sql_agg_reset
    mov rax, qword ptr [rsp + 40]
    mov qword ptr [rsp + 64], rax
101: mov rdx, qword ptr [rsp + 64]
    cmp rdx, qword ptr [rsp + 48]
    jg 103f
    mov rdi, rbx
    mov rsi, r12
    call excluded
    test rax, rax
    jnz 102f
    mov rdi, rbx
    mov rsi, qword ptr [rsp + 64]
    call wc_restore
    mov rdi, qword ptr [rsp + 56]
    call _sql_agg_step
102: inc qword ptr [rsp + 64]
    jmp 101b
103: mov rdi, qword ptr [rsp + 56]
    call _sql_agg_final
    mov rsi, qword ptr [rsp + 56]
    mov rax, qword ptr [rsi + AG_VAL]
    mov rdx, qword ptr [rsi + AG_VAL + 8]
    mov rcx, qword ptr [rsi + AG_VAL + 16]
    jmp 93b
99: LEAVE

# int nth_arg(t, a, b) — leaf: nth_value's N, a positive integer.
# Out-of-range REALs: x86's cvttsd2si gives INT64_MIN where arm's fcvtzs
# saturates; a positive one is turned into INT64_MAX (NaN fails the
# round-trip test through jp).
nth_arg:
    cmp rdi, V_INT
    jne 1f
    cmp rsi, 0
    jle 8f
    mov rax, rsi
    ret
1:  cmp rdi, V_FLOAT
    jne 8f
    movq xmm0, rsi
    cvttsd2si rax, xmm0
    mov rcx, 0x8000000000000000
    cmp rax, rcx
    jne 2f
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jbe 2f                                  # ≤ 0 or NaN: keep INT64_MIN
    dec rax                                 # INT64_MAX
2:  cvtsi2sd xmm1, rax
    ucomisd xmm0, xmm1
    jp 8f
    jne 8f
    test rax, rax
    jle 8f
    ret
8:  LA rdi, l_nth
    jmp _sql_throw
