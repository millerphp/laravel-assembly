# ============================================================================
#  SQL function library — math (x86-64 port of FuncMath.arm64.s): SQLite
#  3.45.2's SQLITE_ENABLE_MATH_FUNCTIONS set (ceilingFunc, logFunc,
#  math1Func, math2Func, piFunc). Contract: framework/View/ENGINE.md, "SQL
#  engine".
#
#  The transcendental functions are musl's, through Support/Libm (_m_*), as
#  the oracle's static-musl PHP computes them: bit-for-bit equal results.
#  ceil/floor/trunc/sqrt/fmod and the degree conversions are exact IEEE
#  operations and are done here: scalar SSE2 for sqrt and the products, the
#  roundings and fmod in integer arithmetic (no SSE4.1 roundsd; -0.0 kept).
#
#  A NaN result is NULL (sqlite3_result_double). Arguments go through
#  sqlite3_value_numeric_type (_sqlu_numeric): TEXT that is a well-formed
#  number counts, its value read by SQLite's long-double sqlite3AtoF;
#  anything else gives NULL.
# ============================================================================
.include "laravel.inc"
.include "sqlite.inc"

.equ M_PI_BITS,  0x400921fb54442d18     # 3.141592653589793
.equ D2R_BITS,   0x3f91df46a2529d39     # M_PI/180.0
.equ R2D_BITS,   0x404ca5dc1a63c1f8     # 180.0/M_PI

SECTION_CONST
    .p2align 3
fm_d2r:  .quad D2R_BITS
fm_r2d:  .quad R2D_BITS

SECTION_TEXT

# ---------------------------------------------------------------------------
#  helpers
# ---------------------------------------------------------------------------

# (kind, value) Lnum(slot*) — kind 0: not numeric, 1: INTEGER (value =
# int64), 2: FLOAT (value = bits); sqlite3_value_numeric_type then value
Lnum:
    sub rsp, 8
    call _sqlu_numeric              # (type, a, b) in rax, rdx, rcx
    add rsp, 8
    cmp rax, V_INT
    je 1f
    cmp rax, V_FLOAT
    jne 8f
    mov eax, 2
    ret
1:  mov eax, 1
    ret
8:  xor eax, eax
    ret

# (ok, bits) Lnum_d(slot*) — math1Func's argument: ok 0 when not numeric
Lnum_d:
    sub rsp, 8
    call Lnum
    add rsp, 8
    test rax, rax
    jz 9f
    cmp rax, 1
    jne 1f
    cvtsi2sd xmm0, rdx
    movq rdx, xmm0
1:  mov eax, 1
9:  ret

# (t,a,b) Lret_real(bits in rax) — sqlite3_result_double: a NaN is NULL
Lret_real:
    mov rdx, rax
    mov rcx, rax
    shl rcx, 1
    mov r8, 0xffe0000000000000
    cmp rcx, r8                     # |x| << 1 above the Inf pattern: NaN
    ja 1f
    mov eax, V_FLOAT
    ret
1:  mov eax, V_NULL
    ret

# (t,a,b) Lmath1(argv, fn) — math1Func: fn(bits) → bits
Lmath1:
    push rbx
    mov rbx, rsi
    call Lnum_d
    test rax, rax
    jz 8f
    mov rdi, rdx
    call rbx
    pop rbx
    jmp Lret_real
8:  mov eax, V_NULL
    pop rbx
    ret

# (t,a,b) Lmath2(argv, fn) — math2Func: fn(bits, bits) → bits
# (arm x19 argv → rbx, x20 fn → r12, x21 first value → r13)
Lmath2:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    call Lnum_d
    test rax, rax
    jz 8f
    mov r13, rdx
    lea rdi, [rbx + 24]
    call Lnum_d
    test rax, rax
    jz 8f
    mov rdi, r13
    mov rsi, rdx
    call r12
    pop r13
    pop r12
    pop rbx
    jmp Lret_real
8:  mov eax, V_NULL
    pop r13
    pop r12
    pop rbx
    ret

# ---------------------------------------------------------------------------
#  exact operations: bits fn(bits)
# ---------------------------------------------------------------------------
Lx_sqrt:
    movq xmm0, rdi
    sqrtsd xmm0, xmm0
    movq rax, xmm0
    ret

Lx_rad:
    movq xmm0, rdi
    mulsd xmm0, qword ptr [rip + fm_d2r]
    movq rax, xmm0
    ret

Lx_deg:
    movq xmm0, rdi
    mulsd xmm0, qword ptr [rip + fm_r2d]
    movq rax, xmm0
    ret

# bits Lx_fmod(xbits, ybits) — leaf; fmod(), exact (musl's integer
# algorithm). x rdi, y rsi; |x|<<1 r8, |y|<<1 r9, sign r10, ex r11, ey rcx,
# mx rax, my rdx
Lx_fmod:
    lea r8, [rdi + rdi]             # |x| << 1
    lea r9, [rsi + rsi]             # |y| << 1
    mov r10, rdi
    shr r10, 63
    shl r10, 63                     # sign of x
    mov r11, rdi
    shr r11, 52
    and r11d, 0x7ff                 # ex
    mov rcx, rsi
    shr rcx, 52
    and ecx, 0x7ff                  # ey
    # y == 0, x not finite, y NaN: NaN
    test r9, r9
    jz 90f
    cmp r11, 0x7ff
    je 90f
    cmp rcx, 0x7ff
    jne 1f
    mov rax, 0x000fffffffffffff
    test rsi, rax
    jnz 90f
    mov rax, rdi                    # y = ±inf: x
    ret
1:  cmp r8, r9
    ja 2f
    jne 91f                         # |x| < |y|: x
    mov rax, r10                    # |x| == |y|: ±0
    ret
91: mov rax, rdi
    ret
2:  # mantissas with the implicit bit (subnormals normalised)
    mov rax, 0x000fffffffffffff
    and rax, rdi
    test r11, r11
    jz 3f
    bts rax, 52
    jmp 4f
3:  mov r11d, 1
31: bt rax, 52
    jc 4f
    shl rax, 1
    dec r11
    jmp 31b
4:  mov rdx, 0x000fffffffffffff
    and rdx, rsi
    test rcx, rcx
    jz 5f
    bts rdx, 52
    jmp 6f
5:  mov ecx, 1
51: bt rdx, 52
    jc 6f
    shl rdx, 1
    dec rcx
    jmp 51b
6:  cmp r11, rcx
    jle 7f
    mov r8, rax
    sub r8, rdx
    jb 61f
    jz 92f
    mov rax, r8
61: shl rax, 1
    dec r11
    jmp 6b
7:  mov r8, rax
    sub r8, rdx
    jb 71f
    jz 92f
    mov rax, r8
71: bt rax, 52
    jc 72f
    shl rax, 1
    dec r11
    jmp 71b
72: cmp r11, 0
    jle 73f
    mov r8, 0x000fffffffffffff
    and rax, r8
    shl r11, 52
    or rax, r11
    or rax, r10
    ret
73: mov ecx, 1                      # subnormal result: shift right 1-ex
    sub rcx, r11
    shr rax, cl
    or rax, r10
    ret
90: mov rax, 0xfff8000000000000
    ret
92: mov rax, r10
    ret

# bits Lround(bits rdi, mode rsi) — leaf; ceil (0), floor (1), trunc (2)
# exactly, in integer arithmetic: m = the fraction bits' mask; rounding
# toward zero clears them, away from zero adds m+1 to the cleared value (a
# carry into the exponent is the right result). ±0 keeps its sign, |x| < 1
# gives ±0 or ±1.0, |x| >= 2^52, Inf and NaN come back unchanged.
Lround:
    mov rax, rdi
    mov rdx, rdi
    shr rdx, 52
    and edx, 0x7ff                  # biased exponent
    cmp edx, 0x433
    jae 9f                          # integral already (or Inf / NaN)
    mov r8, rdi
    shr r8, 63                      # negative?
    # away from zero: ceil of a positive, floor of a negative
    xor r9d, r9d
    cmp rsi, 2
    je 1f
    mov r9, rsi
    xor r9, r8
    xor r9, 1                       # ceil(0) & pos(0) → 1; floor(1) & neg(1) → 1
1:  cmp edx, 0x3ff
    jae 5f
    # |x| < 1
    mov rcx, rdi
    shl rcx, 1
    jz 9f                           # ±0
    mov rax, r8
    shl rax, 63                     # ±0
    test r9, r9
    jz 9f
    mov rcx, 0x3ff0000000000000
    or rax, rcx                     # ±1.0
    ret
5:  lea ecx, [rdx - 0x3ff]
    mov r10, 0x000fffffffffffff
    shr r10, cl                     # fraction mask
    test rdi, r10
    jz 9f                           # integral
    mov rax, r10
    not rax
    and rax, rdi                    # toward zero
    test r9, r9
    jz 9f
    lea rax, [rax + r10 + 1]
9:  ret

# ---------------------------------------------------------------------------
#  ceil / ceiling / floor / trunc — ceilingFunc
# ---------------------------------------------------------------------------
FN _sqlf_ceil
    xor eax, eax
    jmp Lceiling
FN _sqlf_floor
    mov eax, 1
    jmp Lceiling
FN _sqlf_trunc
    mov eax, 2
Lceiling:
    push rbx
    mov rbx, rax                    # mode (arm x19)
    call Lnum
    test rax, rax
    jz 8f
    cmp rax, 1
    jne 1f
    mov eax, V_INT                  # INTEGER: unchanged (rdx = value)
    pop rbx
    ret
1:  mov rdi, rdx
    mov rsi, rbx
    call Lround
    pop rbx
    jmp Lret_real
8:  mov eax, V_NULL
    pop rbx
    ret

# ---------------------------------------------------------------------------
#  ln / log / log10 / log2 / log(B, X) — logFunc
#  (arm x19 argv → rbx, x20 argc → r12, x21 mode → r13, x22 value → r14)
# ---------------------------------------------------------------------------
FN _sqlf_ln
    xor eax, eax
    jmp Llogf
FN _sqlf_log10
    mov eax, 1
    jmp Llogf
FN _sqlf_log2
    mov eax, 2
Llogf:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rax
    call Lnum_d
    test rax, rax
    jz 8f
    movq xmm0, rdx
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jp 1f
    jbe 8f                          # x <= 0.0 (never NaN here)
1:  mov r14, rdx
    cmp r12, 2
    je 5f
    mov rdi, r14
    cmp r13, 1
    je 2f
    ja 3f
    call _m_log
    jmp 7f
2:  call _m_log10
    jmp 7f
3:  call _m_log2
    jmp 7f
5:  mov rdi, r14                    # log(B, X): log(X)/log(B)
    call _m_log
    movq xmm0, rax
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jp 8f                           # a NaN compares false: NULL either way
    jbe 8f                          # b <= 0.0
    mov r14, rax
    lea rdi, [rbx + 24]
    call _sqlu_value_double         # argv[1] without affinity, as SQLite
    movq xmm0, rax
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jp 51f
    jbe 8f
51: mov rdi, rax
    call _m_log
    movq xmm0, rax
    movq xmm1, r14
    divsd xmm0, xmm1
    movq rax, xmm0
7:  call Lret_real
    LEAVE
8:  mov eax, V_NULL
    LEAVE

# pi()
FN _sqlf_pi
    mov eax, V_FLOAT
    mov rdx, M_PI_BITS
    ret

# ---------------------------------------------------------------------------
#  math1Func / math2Func entries
# ---------------------------------------------------------------------------
.macro MATH1 name, fn
FN \name
    LA rsi, \fn
    jmp Lmath1
.endm
.macro MATH2 name, fn
FN \name
    LA rsi, \fn
    jmp Lmath2
.endm

MATH1 _sqlf_exp,     _m_exp
MATH1 _sqlf_acos,    _m_acos
MATH1 _sqlf_asin,    _m_asin
MATH1 _sqlf_atan,    _m_atan
MATH1 _sqlf_cos,     _m_cos
MATH1 _sqlf_sin,     _m_sin
MATH1 _sqlf_tan,     _m_tan
MATH1 _sqlf_cosh,    _m_cosh
MATH1 _sqlf_sinh,    _m_sinh
MATH1 _sqlf_tanh,    _m_tanh
MATH1 _sqlf_acosh,   _m_acosh
MATH1 _sqlf_asinh,   _m_asinh
MATH1 _sqlf_atanh,   _m_atanh
MATH1 _sqlf_sqrt,    Lx_sqrt
MATH1 _sqlf_radians, Lx_rad
MATH1 _sqlf_degrees, Lx_deg
MATH2 _sqlf_pow,     _m_pow
MATH2 _sqlf_atan2,   _m_atan2
MATH2 _sqlf_mod,     Lx_fmod
