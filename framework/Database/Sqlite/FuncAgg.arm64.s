// ============================================================================
//  SQL function library — aggregates (AArch64): count, sum, total, avg,
//  min, max, group_concat / string_agg. SQLite 3.45.2's func.c semantics
//  (sum/total/avg use its Kahan-Babuska-Neumaier summation).
//  Contract: framework/View/ENGINE.md, "SQL engine" → "Function library":
//    x0       step(state, argv, argc, ctx)   1 = this row became the group's
//                                            selected row (min/max)
//    (t,a,b)  final(state, ctx)
//  state = SF_STATE zeroed bytes per group. TEXT/BLOB kept in a state are
//  copied into the arena (argument bytes may live in the page cache).
// ============================================================================
.include "laravel.inc"
.include "mem.inc"
.include "sqlite.inc"

// SumCtx
.equ S_RSUM,   0
.equ S_RERR,   8
.equ S_ISUM,   16
.equ S_CNT,    24
.equ S_APPROX, 32
.equ S_OVRFL,  40
.equ S_SIZE,   48

// min/max: [has, slot]
.equ M_HAS,  0
.equ M_SLOT, 8
.equ M_SIZE, 32

// group_concat: [started, ptr, len, cap]
.equ G_STARTED, 0
.equ G_PTR,     8
.equ G_LEN,     16
.equ G_CAP,     24
.equ G_SIZE,    32

SECTION_CSTRING
l_overflow: .asciz "integer overflow"
l_comma:    .asciz ","

SECTION_TEXT

// ---------------------------------------------------------------------------
//  count(X) / count(*)
// ---------------------------------------------------------------------------
FN _sqlf_count_step
    cbz x2, 1f
    ldr x9, [x1]
    cbz x9, 2f
1:  ldr x9, [x0]
    add x9, x9, #1
    str x9, [x0]
2:  mov x0, #0
    ret

FN _sqlf_count_final
    ldr x1, [x0]
    mov x0, #V_INT
    ret

// ---------------------------------------------------------------------------
//  Kahan-Babuska-Neumaier summation (kahanBabuskaNeumaierStep etc.)
// ---------------------------------------------------------------------------

// Lkbn_step(p, d0) — leaf
Lkbn_step:
    ldr d1, [x0, #S_RSUM]           // s
    fadd d2, d1, d0                 // t = s + r
    fabs d3, d1
    fabs d4, d0
    ldr d5, [x0, #S_RERR]
    fcmp d3, d4
    b.le 1f
    fsub d6, d1, d2                 // (s - t) + r
    fadd d6, d6, d0
    b 2f
1:  fsub d6, d0, d2                 // (r - t) + s
    fadd d6, d6, d1
2:  fadd d5, d5, d6
    str d5, [x0, #S_RERR]
    str d2, [x0, #S_RSUM]
    ret

// (big, small, isbig) Lkbn_split(i) — leaf; |i| >= 2^52: (i - i%16384,
// i%16384, 1), else (i, 0, 0)
Lkbn_split:
    mov x9, #0x10000000000000
    cmp x0, x9
    b.ge 1f
    neg x10, x9
    cmp x0, x10
    b.le 1f
    mov x1, #0
    mov x2, #0
    ret
1:  mov x10, #16384
    sdiv x11, x0, x10
    msub x1, x11, x10, x0           // C's % (truncating)
    sub x0, x0, x1
    mov x2, #1
    ret

// Lkbn_step_int(p, i)
Lkbn_step_int:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    str x21, [sp, #32]
    mov x19, x0
    mov x0, x1
    bl Lkbn_split
    mov x20, x1
    str x2, [sp, #40]
    scvtf d0, x0
    mov x0, x19
    bl Lkbn_step
    ldr x9, [sp, #40]
    cbz x9, 1f
    scvtf d0, x20
    mov x0, x19
    bl Lkbn_step
1:  ldp x19, x20, [sp, #16]
    ldr x21, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// Lkbn_init(p, i)
Lkbn_init:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    mov x0, x1
    bl Lkbn_split
    scvtf d0, x0
    scvtf d1, x1
    str d0, [x19, #S_RSUM]
    str d1, [x19, #S_RERR]
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// ---------------------------------------------------------------------------
//  sum(X) / total(X) / avg(X) — sumStep + sumFinalize / totalFinalize /
//  avgFinalize
// ---------------------------------------------------------------------------
FN _sqlf_sum_step
    ENTER
    mov x19, x0
    mov x20, x1
    mov x0, x1
    bl _sqlu_numeric
    cbz x0, 9f
    mov x21, x0                     // type
    mov x22, x1
    mov x23, x2
    ldr x9, [x19, #S_CNT]
    add x9, x9, #1
    str x9, [x19, #S_CNT]
    ldr x9, [x19, #S_APPROX]
    cbnz x9, 5f
    cmp x21, #V_INT
    b.eq 2f
    mov x0, x19
    ldr x1, [x19, #S_ISUM]
    bl Lkbn_init
    mov x9, #1
    str x9, [x19, #S_APPROX]
    b 6f
2:  ldr x9, [x19, #S_ISUM]
    adds x10, x9, x22
    b.vs 3f
    str x10, [x19, #S_ISUM]
    b 9f
3:  mov x9, #1
    str x9, [x19, #S_OVRFL]
    mov x0, x19
    ldr x1, [x19, #S_ISUM]
    bl Lkbn_init
    mov x9, #1
    str x9, [x19, #S_APPROX]
    mov x0, x19
    mov x1, x22
    bl Lkbn_step_int
    b 9f
5:  cmp x21, #V_INT
    b.ne 51f
    mov x0, x19
    mov x1, x22
    bl Lkbn_step_int
    b 9f
51: str xzr, [x19, #S_OVRFL]
6:  // the value as a double (sqlite3_value_double of the argument)
    ldr x2, [x20, #16]
    ldp x0, x1, [x20]
    bl _sql_real
    fmov d0, x0
    mov x0, x19
    bl Lkbn_step
9:  mov x0, #0
    LEAVE

// d0 Lsum_real(p) — leaf; rSum (+ rErr unless NaN), or (double)iSum
Lsum_real:
    ldr x9, [x0, #S_APPROX]
    cbz x9, 2f
    ldr d0, [x0, #S_RSUM]
    ldr d1, [x0, #S_RERR]
    fcmp d1, d1
    b.vs 1f
    fadd d0, d0, d1
1:  ret
2:  ldr x9, [x0, #S_ISUM]
    scvtf d0, x9
    ret

FN _sqlf_sum_final
    ldr x9, [x0, #S_CNT]
    cbz x9, 8f
    ldr x9, [x0, #S_APPROX]
    cbnz x9, 1f
    mov x9, x0
    mov x0, #V_INT
    ldr x1, [x9, #S_ISUM]
    ret
1:  ldr x9, [x0, #S_OVRFL]
    cbnz x9, 2f
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl Lsum_real
    ldp x29, x30, [sp], #16
    b Lret_real
2:  mov x0, x1
    LA x1, l_overflow
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _sql_error
    ldp x29, x30, [sp], #16
8:  mov x0, #V_NULL
    ret

FN _sqlf_total_final
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl Lsum_real
    ldp x29, x30, [sp], #16
    b Lret_real

FN _sqlf_avg_final
    ldr x9, [x0, #S_CNT]
    cbz x9, 8f
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x9, [sp, #16]
    bl Lsum_real
    ldr x9, [sp, #16]
    ldp x29, x30, [sp], #32
    scvtf d1, x9
    fdiv d0, d0, d1
    b Lret_real
8:  mov x0, #V_NULL
    ret

// (t,a,b) Lret_real(d0) — leaf; a REAL result, NaN → NULL (sqlite3_result_double)
Lret_real:
    fcmp d0, d0
    b.vs 1f
    fmov x1, d0
    mov x0, #V_FLOAT
    ret
1:  mov x0, #V_NULL
    ret

// ---------------------------------------------------------------------------
//  min(X) / max(X) — minmaxStep + minMaxFinalize. SFF_PASS: outside windows
//  the argument may be V_JSON; _sql_cmp ignores the subtype, the copy and
//  the result keep it (sqlite3VdbeMemCopy / sqlite3_result_value)
// ---------------------------------------------------------------------------
FN _sqlf_max_step
    mov x4, #1
    b Lminmax_step
FN _sqlf_min_step
    mov x4, #0
Lminmax_step:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x3
    mov x22, x4
    ldr x9, [x1]
    cbnz x9, 1f
    ldr x9, [x19, #M_HAS]           // NULL: selected only before any value
    cmp x9, #0
    cset x0, eq
    LEAVE
1:  ldr x9, [x19, #M_HAS]
    cbz x9, 5f
    add x0, x19, #M_SLOT
    mov x1, x20
    ldr x2, [x21, #CTX_COLL]
    bl _sql_cmp
    cbz x22, 2f
    tbnz x0, #63, 5f                // max: best < arg
    b 8f
2:  cmp x0, #0
    b.gt 5f                         // min: best > arg
8:  mov x0, #0
    LEAVE
5:  mov x9, #1
    str x9, [x19, #M_HAS]
    add x0, x19, #M_SLOT
    mov x1, x20
    bl _sqlu_slot_copy
    mov x0, #1
    LEAVE

FN _sqlf_minmax_final
    ldr x9, [x0, #M_HAS]
    cbz x9, 1f
    ldr x2, [x0, #(M_SLOT + 16)]
    ldr x1, [x0, #(M_SLOT + 8)]
    ldr x0, [x0, #M_SLOT]
    ret
1:  mov x0, #V_NULL
    ret

// _sqlu_slot_copy(dst, src) — TEXT/BLOB bytes copied into the arena (a
// JSON subtype is kept: min/max return their pick as it came)
FN _sqlu_slot_copy
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    mov x19, x0
    ldp x20, x21, [x1]
    ldr x22, [x1, #16]
    stp x20, x21, [x19]
    str x22, [x19, #16]
    cmp x20, #V_STR
    b.eq 1f
    cmp x20, #V_JSON
    b.eq 1f
    cmp x20, #V_BLOB
    b.ne 9f
1:  add x0, x22, #1
    bl _arena_alloc
    cbz x0, 9f
    str x0, [x19, #8]
    mov x1, x21
    mov x2, x22
    bl _mem_copy
9:  ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// ---------------------------------------------------------------------------
//  group_concat(X [, SEP]) / string_agg(X, SEP) — groupConcatStep
// ---------------------------------------------------------------------------
FN _sqlf_group_concat_step
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    ldr x9, [x1]
    cbz x9, 9f
    ldr x22, [x19, #G_STARTED]
    mov x9, #1
    str x9, [x19, #G_STARTED]
    cbz x22, 5f                     // the first value: no separator
    cmp x21, #2
    b.ge 2f
    mov x0, x19
    LA x1, l_comma
    mov x2, #1
    bl Lgc_append
    b 5f
2:  add x0, x20, #24
    bl _sqlu_text
    cbnz x2, 5f
    mov x2, x1
    mov x1, x0
    mov x0, x19
    bl Lgc_append
5:  mov x0, x20
    bl _sqlu_text
    mov x2, x1
    mov x1, x0
    mov x0, x19
    bl Lgc_append
9:  mov x0, #0
    LEAVE

FN _sqlf_group_concat_final
    ldr x9, [x0, #G_STARTED]
    cbz x9, 1f
    ldr x1, [x0, #G_PTR]
    ldr x2, [x0, #G_LEN]
    mov x0, #V_STR
    ret
1:  mov x0, #V_NULL
    ret

// Lgc_append(state, src, n) — grows the arena buffer
Lgc_append:
    stp x29, x30, [sp, #-64]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    str x23, [sp, #48]
    mov x19, x0
    mov x20, x1
    mov x21, x2
    ldr x9, [x19, #G_LEN]
    ldr x10, [x19, #G_CAP]
    add x11, x9, x21
    cmp x11, x10
    b.ls 2f
    mov x0, x10
    add x1, x11, #64
    bl _mem_grow
    mov x22, x0
    bl _arena_alloc
    cbnz x0, 1f
    bl _sql_throw_nomem             // TOOBIG past MEMORY_ITEM_MAX, else NOMEM
1:  mov x23, x0
    ldr x1, [x19, #G_PTR]
    ldr x2, [x19, #G_LEN]
    bl _mem_copy
    str x23, [x19, #G_PTR]
    str x22, [x19, #G_CAP]
2:  ldr x0, [x19, #G_PTR]
    ldr x9, [x19, #G_LEN]
    add x0, x0, x9
    add x9, x9, x21
    str x9, [x19, #G_LEN]
    mov x1, x20
    mov x2, x21
    bl _mem_copy
9:  ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldr x23, [sp, #48]
    ldp x29, x30, [sp], #64
    ret
