# ============================================================================
#  Libm — musl 1.2.6's double-precision math library, ported bit for bit
#  (x86-64). x86-64 port of Libm.arm64.s; contract: framework/View/ENGINE.md
#  ("Libm").
#
#  The reference PHP is a static musl build for x86-64, so PHP's pow(), sin(),
#  ... are musl's C code compiled to scalar SSE2 doubles. Every function here
#  is the same algorithm with the same tables (libm_data.s), the same
#  operations in the same order (C's left-to-right grouping), each one a
#  round-to-nearest SSE2 double operation: no FMA, no x87, no SSE4.1
#  (floor() in __rem_pio2_large is emulated with a truncating convert).
#
#  NaNs are the CPU's own: an operation that creates a NaN (0/0, inf-inf,
#  sqrtsd of a negative) gives the default NaN 0xfff8000000000000, and a NaN
#  operand propagates quieted, the first operand winning when both are NaNs
#  (where C writes `x + y` on two NaNs, x is the destination).
#
#  Interface: doubles travel as raw IEEE-754 bits in general registers,
#  rdi (, rsi) -> rax, like Float.x86_64.s. Every xmm register and every
#  caller-saved general register may be clobbered. Reentrant (no static
#  state).
# ============================================================================
.include "laravel.inc"

# xmm = -xmm / |xmm|
.macro FNEG x
    xorpd \x, xmmword ptr [rip + lm_k_sign]
.endm
.macro FABS x
    andpd \x, xmmword ptr [rip + lm_k_abs]
.endm
# xmm = constant from the pool below
.macro LDK x, k
    movsd \x, qword ptr [rip + \k]
.endm
# xmm = the double with bits val (clobbers tmp)
.macro FCON x, tmp, val
    mov \tmp, \val
    movq \x, \tmp
.endm

SECTION_CONST
    .p2align 4
lm_k_sign:  .quad 0x8000000000000000, 0
lm_k_abs:   .quad 0x7fffffffffffffff, 0
lm_one:     .quad 0x3ff0000000000000    # 1.0
lm_m_one:   .quad 0xbff0000000000000    # -1.0
lm_half:    .quad 0x3fe0000000000000    # 0.5
lm_m_half:  .quad 0xbfe0000000000000    # -0.5
lm_two:     .quad 0x4000000000000000    # 2.0
lm_m_two:   .quad 0xc000000000000000    # -2.0
lm_three:   .quad 0x4008000000000000    # 3.0
lm_six:     .quad 0x4018000000000000    # 6.0
lm_quarter: .quad 0x3fd0000000000000    # 0.25
lm_m_quarter: .quad 0xbfd0000000000000  # -0.25
lm_1_5:     .quad 0x3ff8000000000000    # 1.5
lm_eighth:  .quad 0x3fc0000000000000    # 0.125
lm_eight:   .quad 0x4020000000000000    # 8.0
lm_tiny120: .quad 0x3870000000000000    # (double)0x1p-120f
lm_p24:     .quad 0x4170000000000000    # 0x1p24
lm_m24:     .quad 0x3e70000000000000    # 0x1p-24

# ----------------------------------------------------------------------------
#  Shared tails
# ----------------------------------------------------------------------------
SECTION_TEXT
# __math_invalid(x) for x in rax: (x-x)/(x-x)
    .p2align 4
lm_invalid:
    movq xmm0, rax
    subsd xmm0, xmm0
    movapd xmm1, xmm0
    divsd xmm0, xmm1
    movq rax, xmm0
    ret

# ----------------------------------------------------------------------------
#  sqrt (sqrtsd)
# ----------------------------------------------------------------------------
FN _m_sqrt
    movq xmm0, rdi
    sqrtsd xmm0, xmm0
    movq rax, xmm0
    ret

# ----------------------------------------------------------------------------
#  exp (exp.c)
#  rax ix, rdi table, r10 abstop/ki, r9 not-special, rdx sbits
# ----------------------------------------------------------------------------
FN _m_exp
    mov rax, rdi
    LA rdi, _lm_exp_data
    movq xmm0, rax
    mov r10, rax
    shr r10, 52
    and r10d, 0x7ff                 # abstop
    lea r11d, [r10 - 0x3c9]         # abstop - top12(0x1p-54)
    mov r9d, 1                      # not special
    cmp r11d, 0x3f                  # top12(512) - top12(0x1p-54)
    jb 2f
    test r11d, r11d
    jns 1f
    LDK xmm1, lm_one                # tiny: 1 + x
    addsd xmm1, xmm0
    movq rax, xmm1
    ret
1:  cmp r10d, 0x409                 # abstop >= top12(1024)
    jb 11f
    mov rcx, 0xfff0000000000000
    cmp rax, rcx
    je 3f                           # -inf: 0
    cmp r10d, 0x7ff
    jae 12f
    test rax, rax
    js 3f                           # __math_uflow(0) = +0
    mov rax, 0x7ff0000000000000     # __math_oflow(0) = +inf
    ret
12: LDK xmm1, lm_one                # inf or nan: 1 + x
    addsd xmm1, xmm0
    movq rax, xmm1
    ret
3:  xor eax, eax
    ret
11: xor r9d, r9d                    # large |x|: special case below
2:  movsd xmm1, qword ptr [rdi]     # z = InvLn2N * x
    mulsd xmm1, xmm0
    movsd xmm2, qword ptr [rdi + 8] # kd = z + Shift
    movapd xmm3, xmm1
    addsd xmm3, xmm2
    movq r10, xmm3                  # ki
    subsd xmm3, xmm2                # kd -= Shift
    movsd xmm4, qword ptr [rdi + 16] # r = x + kd*NegLn2hiN + kd*NegLn2loN
    mulsd xmm4, xmm3
    addsd xmm4, xmm0
    movsd xmm5, qword ptr [rdi + 24]
    mulsd xmm5, xmm3
    addsd xmm4, xmm5                # r
    call lm_exp_tmp
    test r9d, r9d
    jz lm_exp_special
    movq xmm0, rdx                  # scale + scale * tmp
    movapd xmm1, xmm0
    mulsd xmm1, xmm9
    addsd xmm0, xmm1
    movq rax, xmm0
    ret

# xmm9 = tmp = tail + r + r2*(C2 + r*C3) + r2*r2*(C4 + r*C5), rdx = sbits
# for r = xmm4, ki = r10, top = (ki + r8) << 45 (rdi = _lm_exp_data;
# clobbers rcx, r11, xmm6, xmm8, xmm10, xmm11)
    .p2align 4
lm_exp_tmp_bias:
    mov r11, r10
    add r11, r8
    jmp 1f
lm_exp_tmp:
    mov r11, r10
1:  shl r11, 45
    mov ecx, r10d
    and ecx, 127
    shl ecx, 4
    movsd xmm6, qword ptr [rdi + rcx + 112]  # tail
    mov rdx, qword ptr [rdi + rcx + 120]
    add rdx, r11                    # sbits
    movapd xmm8, xmm4               # r2
    mulsd xmm8, xmm4
    movapd xmm9, xmm6               # tail + r
    addsd xmm9, xmm4
    movapd xmm10, xmm4              # + r2*(C2 + r*C3)
    mulsd xmm10, qword ptr [rdi + 40]
    addsd xmm10, qword ptr [rdi + 32]
    mulsd xmm10, xmm8
    addsd xmm9, xmm10
    movapd xmm11, xmm8              # + r2*r2*(C4 + r*C5)
    mulsd xmm11, xmm8
    movapd xmm10, xmm4
    mulsd xmm10, qword ptr [rdi + 56]
    addsd xmm10, qword ptr [rdi + 48]
    mulsd xmm11, xmm10
    addsd xmm9, xmm11               # tmp
    ret

# specialcase(tmp xmm9, sbits rdx, ki r10) of exp.c / exp2.c; r8d = 1 for
# exp2 (k > 0 scale: 2 instead of 0x1p1009)
lm_exp_special:
    xor r8d, r8d
lm_exp_special2:
    test r10d, r10d
    js 1f
    test r8d, r8d
    jnz 2f
    mov r11, 0x3f10000000000000
    sub rdx, r11
    movq xmm0, rdx
    movapd xmm1, xmm0
    mulsd xmm1, xmm9
    addsd xmm0, xmm1
    FCON xmm1, r11, 0x7f00000000000000   # 0x1p1009
    mulsd xmm1, xmm0
    movq rax, xmm1
    ret
2:  mov r11, 0x0010000000000000
    sub rdx, r11
    movq xmm0, rdx
    movapd xmm1, xmm0
    mulsd xmm1, xmm9
    addsd xmm0, xmm1
    addsd xmm0, xmm0                # 2 * y
    movq rax, xmm0
    ret
1:  mov r11, 0x3fe0000000000000
    add rdx, r11
    movq xmm0, rdx                  # scale
    movapd xmm1, xmm0               # scale * tmp
    mulsd xmm1, xmm9
    movapd xmm2, xmm0               # y
    addsd xmm2, xmm1
    LDK xmm3, lm_one
    ucomisd xmm2, xmm3
    jae 3f                          # y >= 1 (not a NaN here)
    movapd xmm4, xmm0               # lo = scale - y + scale * tmp
    subsd xmm4, xmm2
    addsd xmm4, xmm1
    movapd xmm5, xmm3               # hi = 1 + y
    addsd xmm5, xmm2
    movapd xmm6, xmm3               # lo = 1 - hi + y + lo
    subsd xmm6, xmm5
    addsd xmm6, xmm2
    addsd xmm6, xmm4
    movapd xmm2, xmm5               # y = (hi + lo) - 1
    addsd xmm2, xmm6
    subsd xmm2, xmm3
    xorpd xmm7, xmm7
    ucomisd xmm2, xmm7
    jne 3f
    xorpd xmm2, xmm2                # avoid -0
3:  FCON xmm1, r11, 0x0010000000000000   # 0x1p-1022 * y
    mulsd xmm1, xmm2
    movq rax, xmm1
    ret

# ----------------------------------------------------------------------------
#  exp2 (exp2.c)
# ----------------------------------------------------------------------------
FN _m_exp2
    mov rax, rdi
    LA rdi, _lm_exp_data
    movq xmm0, rax
    mov r10, rax
    shr r10, 52
    and r10d, 0x7ff                 # abstop
    lea r11d, [r10 - 0x3c9]
    mov r9d, 1
    cmp r11d, 0x3f
    jb 2f
    test r11d, r11d
    jns 1f
    LDK xmm1, lm_one                # tiny: 1 + x
    addsd xmm1, xmm0
    movq rax, xmm1
    ret
1:  cmp r10d, 0x409
    jb 13f
    mov rcx, 0xfff0000000000000
    cmp rax, rcx
    je 3f                           # -inf: 0
    cmp r10d, 0x7ff
    jae 12f
    test rax, rax
    js 11f
    mov rax, 0x7ff0000000000000     # __math_oflow(0)
    ret
11: mov rcx, 0xc090cc0000000000     # -1075.0
    cmp rax, rcx
    jae 3f                          # __math_uflow(0)
    jmp 13f
12: LDK xmm1, lm_one
    addsd xmm1, xmm0
    movq rax, xmm1
    ret
3:  xor eax, eax
    ret
13: lea r11, [rax + rax]            # 2|x| > 2*928: special case below
    mov rcx, 0x811a000000000000
    cmp r11, rcx
    jbe 2f
    xor r9d, r9d
2:  movsd xmm2, qword ptr [rdi + 64] # Shift
    movapd xmm3, xmm0               # kd
    addsd xmm3, xmm2
    movq r10, xmm3                  # ki
    subsd xmm3, xmm2
    movapd xmm4, xmm0               # r = x - kd
    subsd xmm4, xmm3
    mov r11, r10
    shl r11, 45
    mov ecx, r10d
    and ecx, 127
    shl ecx, 4
    movsd xmm6, qword ptr [rdi + rcx + 112]  # tail
    mov rdx, qword ptr [rdi + rcx + 120]
    add rdx, r11                    # sbits
    movapd xmm8, xmm4               # r2
    mulsd xmm8, xmm4
    movapd xmm9, xmm4               # tail + r*C1
    mulsd xmm9, qword ptr [rdi + 72]
    addsd xmm9, xmm6
    movapd xmm10, xmm4              # + r2*(C2 + r*C3)
    mulsd xmm10, qword ptr [rdi + 88]
    addsd xmm10, qword ptr [rdi + 80]
    mulsd xmm10, xmm8
    addsd xmm9, xmm10
    movapd xmm11, xmm8              # + r2*r2*(C4 + r*C5)
    mulsd xmm11, xmm8
    movapd xmm10, xmm4
    mulsd xmm10, qword ptr [rdi + 104]
    addsd xmm10, qword ptr [rdi + 96]
    mulsd xmm11, xmm10
    addsd xmm9, xmm11               # tmp
    test r9d, r9d
    jnz 4f
    mov r8d, 1
    jmp lm_exp_special2
4:  movq xmm0, rdx
    movapd xmm1, xmm0
    mulsd xmm1, xmm9
    addsd xmm0, xmm1
    movq rax, xmm0
    ret

# ----------------------------------------------------------------------------
#  log (log.c)
# ----------------------------------------------------------------------------
FN _m_log
    mov rax, rdi
    LA rdi, _lm_log_data
    movq xmm0, rax
    mov r10, 0x3fee000000000000     # LO = 1 - 0x1p-4
    mov r11, rax
    sub r11, r10
    mov rcx, 0x3ff1090000000000 - 0x3fee000000000000
    cmp r11, rcx
    jae 5f
    mov r10, 0x3ff0000000000000     # close to 1
    cmp rax, r10
    jne 1f
    xor eax, eax
    ret
1:  movapd xmm1, xmm0               # r
    subsd xmm1, qword ptr [rip + lm_one]
    movapd xmm2, xmm1               # r2
    mulsd xmm2, xmm1
    movapd xmm3, xmm1               # r3
    mulsd xmm3, xmm2
    lea r10, [rdi + 56]             # B
    movapd xmm8, xmm1               # B7 + r*B8 + r2*B9 + r3*B10
    mulsd xmm8, qword ptr [r10 + 64]
    addsd xmm8, qword ptr [r10 + 56]
    movapd xmm9, xmm2
    mulsd xmm9, qword ptr [r10 + 72]
    addsd xmm8, xmm9
    movapd xmm9, xmm3
    mulsd xmm9, qword ptr [r10 + 80]
    addsd xmm8, xmm9
    movapd xmm9, xmm1               # B4 + r*B5 + r2*B6 + r3*(...)
    mulsd xmm9, qword ptr [r10 + 40]
    addsd xmm9, qword ptr [r10 + 32]
    movapd xmm10, xmm2
    mulsd xmm10, qword ptr [r10 + 48]
    addsd xmm9, xmm10
    movapd xmm10, xmm3
    mulsd xmm10, xmm8
    movapd xmm8, xmm9
    addsd xmm8, xmm10
    movapd xmm9, xmm1               # B1 + r*B2 + r2*B3 + r3*(...)
    mulsd xmm9, qword ptr [r10 + 16]
    addsd xmm9, qword ptr [r10 + 8]
    movapd xmm10, xmm2
    mulsd xmm10, qword ptr [r10 + 24]
    addsd xmm9, xmm10
    movapd xmm10, xmm3
    mulsd xmm10, xmm8
    movapd xmm8, xmm9
    addsd xmm8, xmm10
    movapd xmm9, xmm3               # y = r3 * (...)
    mulsd xmm9, xmm8
    movapd xmm8, xmm9
    FCON xmm4, r11, 0x41a0000000000000  # w = r * 0x1p27
    mulsd xmm4, xmm1
    movapd xmm5, xmm1               # rhi = r + w - w
    addsd xmm5, xmm4
    subsd xmm5, xmm4
    movapd xmm6, xmm1               # rlo = r - rhi
    subsd xmm6, xmm5
    movsd xmm7, qword ptr [r10]     # B0
    movapd xmm9, xmm5               # w = rhi * rhi * B0
    mulsd xmm9, xmm5
    mulsd xmm9, xmm7
    movapd xmm10, xmm1              # hi = r + w
    addsd xmm10, xmm9
    movapd xmm11, xmm1              # lo = r - hi + w
    subsd xmm11, xmm10
    addsd xmm11, xmm9
    movapd xmm12, xmm7              # lo += B0 * rlo * (rhi + r)
    mulsd xmm12, xmm6
    movapd xmm13, xmm5
    addsd xmm13, xmm1
    mulsd xmm12, xmm13
    addsd xmm11, xmm12
    addsd xmm8, xmm11               # y += lo
    addsd xmm8, xmm10               # y += hi
    movq rax, xmm8
    ret
5:  mov r11, rax                    # top
    shr r11, 48
    lea ecx, [r11 - 0x10]
    cmp ecx, 0x7ff0 - 0x0010
    jb 6f
    lea rcx, [rax + rax]
    test rcx, rcx
    jnz 51f
    mov rax, 0xfff0000000000000     # __math_divzero(1) = -inf
    ret
51: mov rcx, 0x7ff0000000000000
    cmp rax, rcx
    jne 52f
    ret                             # log(inf) = inf
52: test r11d, 0x8000
    jnz lm_invalid
    mov ecx, r11d
    and ecx, 0x7ff0
    cmp ecx, 0x7ff0
    je lm_invalid
    FCON xmm1, rcx, 0x4330000000000000  # subnormal: x * 0x1p52, exponent - 52
    mulsd xmm1, xmm0
    movq rax, xmm1
    mov rcx, 0x0340000000000000
    sub rax, rcx
6:  mov r10, 0x3fe6000000000000     # OFF
    neg r10
    add r10, rax                    # tmp
    mov r11, r10
    shr r11, 45
    and r11d, 127                   # i
    mov rcx, r10
    sar rcx, 52                     # k
    cvtsi2sd xmm6, rcx              # kd
    shl rcx, 52
    mov rdx, rax
    sub rdx, rcx                    # iz
    shl r11d, 4
    lea r8, [rdi + r11 + 144]       # tab: invc, logc; tab2 at +2048: chi, clo
    movq xmm5, rdx                  # z
    subsd xmm5, qword ptr [r8 + 2048] # r = (z - chi - clo) * invc
    subsd xmm5, qword ptr [r8 + 2056]
    mulsd xmm5, qword ptr [r8]
    movapd xmm7, xmm6               # w = kd*Ln2hi + logc
    mulsd xmm7, qword ptr [rdi]
    addsd xmm7, qword ptr [r8 + 8]
    movapd xmm10, xmm7              # hi = w + r
    addsd xmm10, xmm5
    movapd xmm11, xmm7              # lo = w - hi + r + kd*Ln2lo
    subsd xmm11, xmm10
    addsd xmm11, xmm5
    movapd xmm12, xmm6
    mulsd xmm12, qword ptr [rdi + 8]
    addsd xmm11, xmm12
    movapd xmm12, xmm5              # r2
    mulsd xmm12, xmm5
    movapd xmm14, xmm12             # lo + r2*A0
    mulsd xmm14, qword ptr [rdi + 16]
    movapd xmm13, xmm11
    addsd xmm13, xmm14
    movapd xmm15, xmm5              # r2*(A3 + r*A4)
    mulsd xmm15, qword ptr [rdi + 48]
    addsd xmm15, qword ptr [rdi + 40]
    mulsd xmm15, xmm12
    movapd xmm14, xmm5              # A1 + r*A2 + ...
    mulsd xmm14, qword ptr [rdi + 32]
    addsd xmm14, qword ptr [rdi + 24]
    addsd xmm14, xmm15
    movapd xmm15, xmm5              # r*r2*(...)
    mulsd xmm15, xmm12
    mulsd xmm15, xmm14
    addsd xmm13, xmm15
    addsd xmm13, xmm10              # + hi
    movq rax, xmm13
    ret

# ----------------------------------------------------------------------------
#  log2 (log2.c)
# ----------------------------------------------------------------------------
FN _m_log2
    mov rax, rdi
    LA rdi, _lm_log2_data
    movq xmm0, rax
    mov r10, 0x3feea4af00000000     # LO = 1 - 0x1.5b51p-5
    mov r11, rax
    sub r11, r10
    mov rcx, 0x3ff0b55900000000 - 0x3feea4af00000000
    cmp r11, rcx
    jae 5f
    mov r10, 0x3ff0000000000000
    cmp rax, r10
    jne 1f
    xor eax, eax
    ret
1:  movapd xmm1, xmm0               # r
    subsd xmm1, qword ptr [rip + lm_one]
    movq r10, xmm1
    shr r10, 32
    shl r10, 32
    movq xmm2, r10                  # rhi
    movapd xmm3, xmm1               # rlo
    subsd xmm3, xmm2
    movsd xmm4, qword ptr [rdi]     # InvLn2hi
    movapd xmm6, xmm2               # hi = rhi*InvLn2hi
    mulsd xmm6, xmm4
    movapd xmm7, xmm3               # lo = rlo*InvLn2hi + r*InvLn2lo
    mulsd xmm7, xmm4
    movapd xmm8, xmm1
    mulsd xmm8, qword ptr [rdi + 8]
    addsd xmm7, xmm8
    movapd xmm9, xmm1               # r2
    mulsd xmm9, xmm1
    movapd xmm10, xmm9              # r4
    mulsd xmm10, xmm9
    lea r10, [rdi + 64]             # B
    movapd xmm11, xmm1              # p = r2*(B0 + r*B1)
    mulsd xmm11, qword ptr [r10 + 8]
    addsd xmm11, qword ptr [r10]
    mulsd xmm11, xmm9
    movapd xmm12, xmm6              # y = hi + p
    addsd xmm12, xmm11
    movapd xmm13, xmm6              # lo += hi - y + p
    subsd xmm13, xmm12
    addsd xmm13, xmm11
    addsd xmm7, xmm13
    movapd xmm14, xmm1              # B8 + r*B9
    mulsd xmm14, qword ptr [r10 + 72]
    addsd xmm14, qword ptr [r10 + 64]
    mulsd xmm14, xmm9
    movapd xmm15, xmm1              # B6 + r*B7
    mulsd xmm15, qword ptr [r10 + 56]
    addsd xmm15, qword ptr [r10 + 48]
    addsd xmm15, xmm14              # inner
    movapd xmm14, xmm1              # B4 + r*B5
    mulsd xmm14, qword ptr [r10 + 40]
    addsd xmm14, qword ptr [r10 + 32]
    mulsd xmm14, xmm9
    movapd xmm13, xmm1              # B2 + r*B3
    mulsd xmm13, qword ptr [r10 + 24]
    addsd xmm13, qword ptr [r10 + 16]
    addsd xmm13, xmm14
    mulsd xmm15, xmm10              # + r4*inner
    addsd xmm13, xmm15
    mulsd xmm13, xmm10              # lo += r4*(...)
    addsd xmm7, xmm13
    addsd xmm12, xmm7               # y += lo
    movq rax, xmm12
    ret
5:  mov r11, rax                    # top
    shr r11, 48
    lea ecx, [r11 - 0x10]
    cmp ecx, 0x7ff0 - 0x0010
    jb 6f
    lea rcx, [rax + rax]
    test rcx, rcx
    jnz 51f
    mov rax, 0xfff0000000000000     # -inf
    ret
51: mov rcx, 0x7ff0000000000000
    cmp rax, rcx
    jne 52f
    ret
52: test r11d, 0x8000
    jnz lm_invalid
    mov ecx, r11d
    and ecx, 0x7ff0
    cmp ecx, 0x7ff0
    je lm_invalid
    FCON xmm1, rcx, 0x4330000000000000
    mulsd xmm1, xmm0
    movq rax, xmm1
    mov rcx, 0x0340000000000000
    sub rax, rcx
6:  mov r10, 0x3fe6000000000000     # OFF
    neg r10
    add r10, rax                    # tmp
    mov r11, r10
    shr r11, 46
    and r11d, 63                    # i
    mov rcx, r10
    sar rcx, 52                     # k
    cvtsi2sd xmm6, rcx              # kd
    shl rcx, 52
    mov rdx, rax
    sub rdx, rcx                    # iz
    shl r11d, 4
    lea r8, [rdi + r11 + 144]       # tab: invc, logc; tab2 at +1024: chi, clo
    movq xmm5, rdx                  # r = (z - chi - clo) * invc
    subsd xmm5, qword ptr [r8 + 1024]
    subsd xmm5, qword ptr [r8 + 1032]
    mulsd xmm5, qword ptr [r8]
    movq r10, xmm5
    shr r10, 32
    shl r10, 32
    movq xmm7, r10                  # rhi
    movapd xmm8, xmm5               # rlo
    subsd xmm8, xmm7
    movsd xmm9, qword ptr [rdi]     # InvLn2hi
    movapd xmm11, xmm7              # t1 = rhi*InvLn2hi
    mulsd xmm11, xmm9
    movapd xmm12, xmm8              # t2 = rlo*InvLn2hi + r*InvLn2lo
    mulsd xmm12, xmm9
    movapd xmm13, xmm5
    mulsd xmm13, qword ptr [rdi + 8]
    addsd xmm12, xmm13
    movapd xmm13, xmm6              # t3 = kd + logc
    addsd xmm13, qword ptr [r8 + 8]
    movapd xmm14, xmm13             # hi = t3 + t1
    addsd xmm14, xmm11
    movapd xmm15, xmm13             # lo = t3 - hi + t1 + t2
    subsd xmm15, xmm14
    addsd xmm15, xmm11
    addsd xmm15, xmm12
    movapd xmm1, xmm5               # r2
    mulsd xmm1, xmm5
    movapd xmm2, xmm1               # r4
    mulsd xmm2, xmm1
    movapd xmm3, xmm5               # A0 + r*A1
    mulsd xmm3, qword ptr [rdi + 24]
    addsd xmm3, qword ptr [rdi + 16]
    movapd xmm4, xmm5               # + r2*(A2 + r*A3)
    mulsd xmm4, qword ptr [rdi + 40]
    addsd xmm4, qword ptr [rdi + 32]
    mulsd xmm4, xmm1
    addsd xmm3, xmm4
    movapd xmm4, xmm5               # + r4*(A4 + r*A5)
    mulsd xmm4, qword ptr [rdi + 56]
    addsd xmm4, qword ptr [rdi + 48]
    mulsd xmm4, xmm2
    addsd xmm3, xmm4                # p
    mulsd xmm3, xmm1                # y = lo + r2*p + hi
    addsd xmm15, xmm3
    addsd xmm15, xmm14
    movq rax, xmm15
    ret

# ----------------------------------------------------------------------------
#  pow (pow.c)
# ----------------------------------------------------------------------------
# ecx = checkint(iy in rsi): 0 not an integer, 1 odd, 2 even (iy finite,
# != 0); clobbers rdx, r11
    .p2align 4
lm_checkint:
    mov rdx, rsi
    shr rdx, 52
    and edx, 0x7ff
    xor ecx, ecx
    cmp edx, 0x3ff
    jb 1f
    mov ecx, 2
    cmp edx, 0x3ff + 52
    ja 1f
    mov ecx, 0x3ff + 52
    sub ecx, edx
    mov r11d, 1
    shl r11, cl                     # 1 << (0x433 - e)
    lea rdx, [r11 - 1]
    xor ecx, ecx
    test rsi, rdx
    jnz 1f
    mov ecx, 2
    test rsi, r11
    jz 1f
    mov ecx, 1
1:  ret

# rax ix, rsi iy, rdi x, r8 topx, r9 topy, r10 sign_bias
FN _m_pow
    mov rax, rdi
    xor r10d, r10d                  # sign_bias
    mov r8, rax
    shr r8, 52                      # topx
    mov r9, rsi
    shr r9, 52                      # topy
    lea ecx, [r8 - 1]
    cmp ecx, 0x7fe
    jae 1f
    mov ecx, r9d
    and ecx, 0x7ff
    sub ecx, 0x3be
    cmp ecx, 0x80
    jb 20f
1:  lea rcx, [rsi + rsi]            # zeroinfnan(iy)
    sub rcx, 1
    mov r11, 0xffdfffffffffffff
    cmp rcx, r11
    jb 10f
    lea rcx, [rsi + rsi]
    test rcx, rcx
    jz 90f                          # y = 0: 1
    mov r11, 0x3ff0000000000000
    cmp rax, r11
    je 90f                          # x = 1: 1
    lea rcx, [rax + rax]
    mov r11, 0xffe0000000000000
    cmp rcx, r11
    ja 2f
    lea rdx, [rsi + rsi]
    cmp rdx, r11
    jbe 3f
2:  movq xmm0, rax                  # x + y
    movq xmm1, rsi
    addsd xmm0, xmm1
    movq rax, xmm0
    ret
3:  mov r11, 0x7fe0000000000000     # 2 * asuint64(1.0)
    cmp rcx, r11
    je 90f                          # x = -1, y = +-inf: 1
    setb dl                         # |x| < 1
    mov r11, rsi
    shr r11, 63
    xor r11b, 1                     # !(iy >> 63)
    cmp dl, r11b
    je 91f                          # 0
    movq xmm1, rsi                  # y * y
    mulsd xmm1, xmm1
    movq rax, xmm1
    ret
10: lea rcx, [rax + rax]            # zeroinfnan(ix)
    sub rcx, 1
    mov r11, 0xffdfffffffffffff
    cmp rcx, r11
    jb 11f
    movq xmm0, rax
    mulsd xmm0, xmm0                # x2 = x * x
    test rax, rax
    jns 12f
    call lm_checkint
    cmp ecx, 1
    jne 12f
    FNEG xmm0
12: test rsi, rsi
    jns 13f
    LDK xmm1, lm_one                # 1 / x2
    divsd xmm1, xmm0
    movapd xmm0, xmm1
13: movq rax, xmm0
    ret
11: test rax, rax                   # finite x < 0
    jns 14f
    call lm_checkint
    test ecx, ecx
    jz lm_invalid
    cmp ecx, 1
    jne 16f
    mov r10d, 0x800 << 7            # SIGN_BIAS
16: btr rax, 63
    and r8d, 0x7ff
14: mov ecx, r9d
    and ecx, 0x7ff
    sub ecx, 0x3be
    cmp ecx, 0x80
    jb 17f
    mov r11, 0x3ff0000000000000
    cmp rax, r11
    je 90f                          # 1
    mov ecx, r9d
    and ecx, 0x7ff
    cmp ecx, 0x3be
    jae 18f
    LDK xmm0, lm_one                # |y| < 2^-65: 1 +- y
    movq xmm1, rsi
    cmp rax, r11
    jbe 19f
    addsd xmm0, xmm1
    movq rax, xmm0
    ret
19: subsd xmm0, xmm1
    movq rax, xmm0
    ret
18: cmp rax, r11                    # (ix > 1.0) == (topy < 0x800)
    seta cl
    cmp r9d, 0x800
    setb dl
    cmp cl, dl
    jne 91f                         # __math_uflow(0) = 0
    mov rax, 0x7ff0000000000000     # __math_oflow(0) = inf
    ret
17: test r8d, r8d
    jnz 20f                         # subnormal x: normalize
    movq xmm0, rdi
    FCON xmm1, rcx, 0x4330000000000000
    mulsd xmm0, xmm1
    movq rax, xmm0
    btr rax, 63
    mov rcx, 0x0340000000000000
    sub rax, rcx
    jmp 20f
90: mov rax, 0x3ff0000000000000
    ret
91: xor eax, eax
    ret

# main path: ix rax (|x|, normalized), iy rsi, sign_bias r10
20: LA rdi, _lm_pow_log_data
    mov rcx, 0x3fe6955500000000     # OFF
    mov r11, rax
    sub r11, rcx                    # tmp
    mov rcx, r11
    shr rcx, 45
    and ecx, 127                    # i
    mov rdx, r11
    sar rdx, 52                     # k
    cvtsi2sd xmm4, rdx              # kd
    shl rdx, 52
    mov r8, rax
    sub r8, rdx                     # iz
    shl ecx, 5
    lea r9, [rdi + rcx + 72]        # T[i]: invc, pad, logc, logctail
    mov ecx, 0x80000000             # zhi = (iz + 2^31) & -2^32
    lea rdx, [r8 + rcx]
    shr rdx, 32
    shl rdx, 32
    movq xmm5, rdx                  # zhi
    movq xmm6, r8                   # zlo = z - zhi
    subsd xmm6, xmm5
    movapd xmm7, xmm5               # rhi = zhi*invc - 1
    mulsd xmm7, qword ptr [r9]
    subsd xmm7, qword ptr [rip + lm_one]
    movapd xmm8, xmm6               # rlo = zlo*invc
    mulsd xmm8, qword ptr [r9]
    movapd xmm9, xmm7               # r
    addsd xmm9, xmm8
    movapd xmm10, xmm4              # t1 = kd*Ln2hi + logc
    mulsd xmm10, qword ptr [rdi]
    addsd xmm10, qword ptr [r9 + 16]
    movapd xmm11, xmm10             # t2 = t1 + r
    addsd xmm11, xmm9
    movapd xmm12, xmm4              # lo1 = kd*Ln2lo + logctail
    mulsd xmm12, qword ptr [rdi + 8]
    addsd xmm12, qword ptr [r9 + 24]
    movapd xmm13, xmm10             # lo2 = t1 - t2 + r
    subsd xmm13, xmm11
    addsd xmm13, xmm9
    movsd xmm14, qword ptr [rdi + 16] # ar = A0*r
    mulsd xmm14, xmm9
    movapd xmm15, xmm9              # ar2 = r*ar
    mulsd xmm15, xmm14
    movapd xmm0, xmm9               # ar3 = r*ar2
    mulsd xmm0, xmm15
    movsd xmm5, qword ptr [rdi + 16] # arhi = A0*rhi
    mulsd xmm5, xmm7
    movapd xmm6, xmm7               # arhi2 = rhi*arhi
    mulsd xmm6, xmm5
    movapd xmm10, xmm11             # hi = t2 + arhi2
    addsd xmm10, xmm6
    movapd xmm4, xmm14              # lo3 = rlo*(ar + arhi)
    addsd xmm4, xmm5
    mulsd xmm4, xmm8
    movapd xmm1, xmm11              # lo4 = t2 - hi + arhi2
    subsd xmm1, xmm10
    addsd xmm1, xmm6
    movapd xmm2, xmm9               # A5 + r*A6
    mulsd xmm2, qword ptr [rdi + 64]
    addsd xmm2, qword ptr [rdi + 56]
    mulsd xmm2, xmm15               # ar2*(...)
    movapd xmm3, xmm9               # A3 + r*A4 + ar2*(...)
    mulsd xmm3, qword ptr [rdi + 48]
    addsd xmm3, qword ptr [rdi + 40]
    addsd xmm3, xmm2
    mulsd xmm3, xmm15               # ar2*(...)
    movapd xmm5, xmm9               # A1 + r*A2 + ar2*(...)
    mulsd xmm5, qword ptr [rdi + 32]
    addsd xmm5, qword ptr [rdi + 24]
    addsd xmm5, xmm3
    mulsd xmm5, xmm0                # p = ar3*(...)
    addsd xmm12, xmm13              # lo = lo1 + lo2 + lo3 + lo4 + p
    addsd xmm12, xmm4
    addsd xmm12, xmm1
    addsd xmm12, xmm5
    movapd xmm3, xmm10              # y = hi + lo  (log hi)
    addsd xmm3, xmm12
    movapd xmm4, xmm10              # tail = hi - y + lo
    subsd xmm4, xmm3
    addsd xmm4, xmm12
    # ehi + elo = y * (hi + tail), split without fma
    mov rcx, rsi
    shr rcx, 27
    shl rcx, 27
    movq xmm5, rcx                  # yhi
    movq xmm6, rsi                  # y
    movapd xmm7, xmm6               # ylo
    subsd xmm7, xmm5
    movq rcx, xmm3
    shr rcx, 27
    shl rcx, 27
    movq xmm8, rcx                  # lhi
    movapd xmm9, xmm3               # llo = hi - lhi + lo
    subsd xmm9, xmm8
    addsd xmm9, xmm4
    movapd xmm10, xmm5              # ehi = yhi*lhi
    mulsd xmm10, xmm8
    movapd xmm11, xmm7              # elo = ylo*lhi + y*llo
    mulsd xmm11, xmm8
    movapd xmm12, xmm6
    mulsd xmm12, xmm9
    addsd xmm11, xmm12
    # exp_inline(ehi xmm10, elo xmm11, sign_bias r10)
    movq rax, xmm10
    mov rcx, rax
    shr rcx, 52
    and ecx, 0x7ff                  # abstop
    lea r11d, [rcx - 0x3c9]
    mov r9d, 1
    cmp r11d, 0x3f
    jb 32f
    test r11d, r11d
    jns 31f
    LDK xmm0, lm_one                # tiny: +-(1 + x)
    addsd xmm0, xmm10
    test r10d, r10d
    jz 30f
    FNEG xmm0
30: movq rax, xmm0
    ret
31: cmp ecx, 0x409
    jb 33f
    mov r11, r10                    # sign of the result
    shl r11, 45
    test rax, rax
    js 34f
    mov rax, 0x7ff0000000000000     # __math_oflow(sign)
    or rax, r11
    ret
34: mov rax, r11                    # __math_uflow(sign)
    ret
33: xor r9d, r9d
32: LA rdi, _lm_exp_data
    movsd xmm1, qword ptr [rdi]     # z = InvLn2N * x
    mulsd xmm1, xmm10
    movsd xmm2, qword ptr [rdi + 8]
    movapd xmm3, xmm1               # kd = z + Shift
    addsd xmm3, xmm2
    mov r8, r10                     # sign_bias
    movq r10, xmm3                  # ki
    subsd xmm3, xmm2
    movsd xmm4, qword ptr [rdi + 16] # r = x + kd*NegLn2hiN + kd*NegLn2loN
    mulsd xmm4, xmm3
    addsd xmm4, xmm10
    movsd xmm5, qword ptr [rdi + 24]
    mulsd xmm5, xmm3
    addsd xmm4, xmm5
    addsd xmm4, xmm11               # r += xtail
    call lm_exp_tmp_bias
    test r9d, r9d
    jz 40f
    movq xmm0, rdx                  # scale + scale * tmp
    movapd xmm1, xmm0
    mulsd xmm1, xmm9
    addsd xmm0, xmm1
    movq rax, xmm0
    ret
40: test r10d, r10d                 # specialcase (pow.c)
    js 41f
    mov r11, 0x3f10000000000000
    sub rdx, r11
    movq xmm0, rdx
    movapd xmm1, xmm0
    mulsd xmm1, xmm9
    addsd xmm0, xmm1
    FCON xmm1, r11, 0x7f00000000000000   # 0x1p1009
    mulsd xmm1, xmm0
    movq rax, xmm1
    ret
41: mov r11, 0x3fe0000000000000
    add rdx, r11
    movq xmm0, rdx                  # scale (signed)
    movapd xmm1, xmm0               # scale * tmp
    mulsd xmm1, xmm9
    movapd xmm2, xmm0               # y
    addsd xmm2, xmm1
    movapd xmm3, xmm2
    FABS xmm3
    LDK xmm4, lm_one
    ucomisd xmm3, xmm4
    jae 43f
    xorpd xmm5, xmm5                # one = y < 0 ? -1 : 1
    ucomisd xmm5, xmm2
    jbe 42f
    LDK xmm4, lm_m_one
42: movapd xmm5, xmm0               # lo = scale - y + scale * tmp
    subsd xmm5, xmm2
    addsd xmm5, xmm1
    movapd xmm6, xmm4               # hi = one + y
    addsd xmm6, xmm2
    movapd xmm7, xmm4               # lo = one - hi + y + lo
    subsd xmm7, xmm6
    addsd xmm7, xmm2
    addsd xmm7, xmm5
    movapd xmm2, xmm6               # y = (hi + lo) - one
    addsd xmm2, xmm7
    subsd xmm2, xmm4
    xorpd xmm5, xmm5
    ucomisd xmm2, xmm5
    jne 43f
    shr rdx, 63
    shl rdx, 63
    movq xmm2, rdx
43: FCON xmm1, r11, 0x0010000000000000   # 0x1p-1022 * y
    mulsd xmm1, xmm2
    movq rax, xmm1
    ret

# ----------------------------------------------------------------------------
#  log10 (log10.c)
# ----------------------------------------------------------------------------
# xmm6 = R = t2 + t1 for f = xmm1 (s xmm3, z xmm4, w xmm5, hfsq xmm2;
# rdi = _lm_lg_c; clobbers xmm7)
    .p2align 4
lm_lg_r:
    movapd xmm2, xmm1               # hfsq = 0.5*f*f
    mulsd xmm2, qword ptr [rip + lm_half]
    mulsd xmm2, xmm1
    LDK xmm3, lm_two                # s = f/(2+f)
    addsd xmm3, xmm1
    movapd xmm7, xmm1
    divsd xmm7, xmm3
    movapd xmm3, xmm7
    movapd xmm4, xmm3               # z
    mulsd xmm4, xmm3
    movapd xmm5, xmm4               # w
    mulsd xmm5, xmm4
    movapd xmm6, xmm5               # t1 = w*(Lg2+w*(Lg4+w*Lg6))
    mulsd xmm6, qword ptr [rdi + 56]
    addsd xmm6, qword ptr [rdi + 40]
    mulsd xmm6, xmm5
    addsd xmm6, qword ptr [rdi + 24]
    mulsd xmm6, xmm5
    movapd xmm7, xmm5               # t2 = z*(Lg1+w*(Lg3+w*(Lg5+w*Lg7)))
    mulsd xmm7, qword ptr [rdi + 64]
    addsd xmm7, qword ptr [rdi + 48]
    mulsd xmm7, xmm5
    addsd xmm7, qword ptr [rdi + 32]
    mulsd xmm7, xmm5
    addsd xmm7, qword ptr [rdi + 16]
    mulsd xmm7, xmm4
    addsd xmm7, xmm6                # R = t2 + t1
    movapd xmm6, xmm7
    ret

FN _m_log10
    mov rax, rdi
    movq xmm0, rax
    mov r10, rax
    shr r10, 32                     # hx
    xor r11d, r11d                  # k
    cmp r10d, 0x00100000
    jb 1f
    test r10d, r10d
    jns 2f
1:  lea rcx, [rax + rax]
    test rcx, rcx
    jnz 11f
    mov rax, 0xfff0000000000000     # -1/(x*x) = -inf
    ret
11: test r10d, r10d
    js lm_invalid                   # (x-x)/0.0
    FCON xmm1, rcx, 0x4350000000000000  # subnormal: x *= 0x1p54
    mulsd xmm0, xmm1
    movq rax, xmm0
    mov r10, rax
    shr r10, 32
    mov r11d, -54
    jmp 3f
2:  cmp r10d, 0x7ff00000
    jb 21f
    ret                             # inf or nan: x
21: mov rcx, 0x3ff0000000000000
    cmp rax, rcx
    jne 3f
    xor eax, eax
    ret
3:  add r10d, 0x3ff00000 - 0x3fe6a09e
    mov ecx, r10d
    shr ecx, 20
    sub ecx, 0x3ff
    add r11d, ecx                   # k
    and r10d, 0x000fffff
    add r10d, 0x3fe6a09e
    shl r10, 32
    mov eax, eax                    # low word
    or rax, r10
    movq xmm0, rax                  # x in [sqrt(2)/2, sqrt(2)]
    LA rdi, _lm_lg_c
    movapd xmm1, xmm0               # f
    subsd xmm1, qword ptr [rip + lm_one]
    call lm_lg_r
    movapd xmm7, xmm1               # hi = f - hfsq, low word cleared
    subsd xmm7, xmm2
    movq rcx, xmm7
    shr rcx, 32
    shl rcx, 32
    movq xmm7, rcx
    movapd xmm8, xmm1               # lo = f - hi - hfsq + s*(hfsq+R)
    subsd xmm8, xmm7
    subsd xmm8, xmm2
    movapd xmm9, xmm2
    addsd xmm9, xmm6
    mulsd xmm9, xmm3
    addsd xmm8, xmm9
    LA rdi, _lm_log10_c
    movapd xmm14, xmm7              # val_hi = hi*ivln10hi
    mulsd xmm14, qword ptr [rdi]
    cvtsi2sd xmm15, r11d            # dk
    movapd xmm10, xmm15             # y = dk*log10_2hi
    mulsd xmm10, qword ptr [rdi + 16]
    movapd xmm11, xmm15             # val_lo = dk*log10_2lo + (lo+hi)*ivln10lo + lo*ivln10hi
    mulsd xmm11, qword ptr [rdi + 24]
    movapd xmm12, xmm8
    addsd xmm12, xmm7
    mulsd xmm12, qword ptr [rdi + 8]
    addsd xmm11, xmm12
    movapd xmm12, xmm8
    mulsd xmm12, qword ptr [rdi]
    addsd xmm11, xmm12
    movapd xmm12, xmm10             # w = y + val_hi
    addsd xmm12, xmm14
    movapd xmm13, xmm10             # val_lo += (y - w) + val_hi
    subsd xmm13, xmm12
    addsd xmm13, xmm14
    addsd xmm11, xmm13
    addsd xmm11, xmm12              # val_lo + val_hi
    movq rax, xmm11
    ret

# ----------------------------------------------------------------------------
#  log1p (log1p.c)
# ----------------------------------------------------------------------------
FN _m_log1p
    mov rax, rdi
    movq xmm0, rax
    mov r10, rax
    shr r10, 32                     # hx
    mov r11d, 1                     # k
    cmp r10d, 0x3fda827a
    jb 1f
    test r10d, r10d
    jns 5f
1:  cmp r10d, 0xbff00000
    jb 2f
    LDK xmm1, lm_m_one              # x <= -1
    ucomisd xmm0, xmm1
    jne lm_invalid                  # (x-x)/0.0
    jp lm_invalid
    mov rax, 0xfff0000000000000     # x/0.0 = -inf
    ret
2:  lea ecx, [r10 + r10]            # |x| < 2^-53: x
    cmp ecx, 0x3ca00000 << 1
    jae 3f
    ret
3:  cmp r10d, 0xbfd2bec4
    ja 6f
    xor r11d, r11d                  # k = 0, c = 0, f = x
    xorpd xmm8, xmm8                # c
    movapd xmm1, xmm0               # f
    jmp 7f
5:  cmp r10d, 0x7ff00000
    jb 6f
    ret                             # inf or nan: x
6:  LDK xmm2, lm_one                # u = 1 + x
    addsd xmm2, xmm0
    movq rcx, xmm2
    mov rdx, rcx
    shr rdx, 32                     # hu
    add edx, 0x3ff00000 - 0x3fe6a09e
    mov r11d, edx
    shr r11d, 20
    sub r11d, 0x3ff                 # k
    xorpd xmm8, xmm8                # c = 0
    cmp r11d, 54
    jge 61f
    LDK xmm3, lm_one
    cmp r11d, 2
    jl 62f
    movapd xmm9, xmm2               # c = 1 - (u - x)
    subsd xmm9, xmm0
    movapd xmm8, xmm3
    subsd xmm8, xmm9
    jmp 63f
62: movapd xmm9, xmm2               # c = x - (u - 1)
    subsd xmm9, xmm3
    movapd xmm8, xmm0
    subsd xmm8, xmm9
63: divsd xmm8, xmm2                # c /= u
61: and edx, 0x000fffff
    add edx, 0x3fe6a09e
    shl rdx, 32
    mov ecx, ecx                    # low word of u
    or rcx, rdx
    movq xmm1, rcx
    subsd xmm1, qword ptr [rip + lm_one]   # f = u - 1
7:  LA rdi, _lm_lg_c
    call lm_lg_r
    cvtsi2sd xmm9, r11d             # dk
    movapd xmm7, xmm2               # s*(hfsq+R)
    addsd xmm7, xmm6
    mulsd xmm7, xmm3
    movapd xmm10, xmm9              # + (dk*ln2_lo + c)
    mulsd xmm10, qword ptr [rdi + 8]
    addsd xmm10, xmm8
    addsd xmm7, xmm10
    subsd xmm7, xmm2                # - hfsq
    addsd xmm7, xmm1                # + f
    movapd xmm10, xmm9              # + dk*ln2_hi
    mulsd xmm10, qword ptr [rdi]
    addsd xmm7, xmm10
    movq rax, xmm7
    ret

# ----------------------------------------------------------------------------
#  expm1 (expm1.c)
#  rdi table, r10d hx, r11 sign, r8d k, xmm5 c
# ----------------------------------------------------------------------------
FN _m_expm1
    mov rax, rdi
    LA rdi, _lm_expm1_c
    movq xmm0, rax
    mov r10, rax
    shr r10, 32
    and r10d, 0x7fffffff            # hx
    mov r11, rax
    shr r11, 63                     # sign
    cmp r10d, 0x4043687a
    jb 1f
    ucomisd xmm0, xmm0
    jp 9f                           # nan: x
    test r11, r11
    jz 11f
    mov rax, 0xbff0000000000000     # -1
    ret
11: ucomisd xmm0, qword ptr [rdi]   # x > o_threshold: x * 0x1p1023
    jbe 1f
    FCON xmm1, rcx, 0x7fe0000000000000
    mulsd xmm0, xmm1
    movq rax, xmm0
9:  ret
1:  cmp r10d, 0x3fd62e42
    jbe 2f
    cmp r10d, 0x3ff0a2b2
    jae 12f
    test r11, r11
    jnz 13f
    movapd xmm3, xmm0               # hi = x - ln2_hi, lo = ln2_lo
    subsd xmm3, qword ptr [rdi + 8]
    movsd xmm4, qword ptr [rdi + 16]
    mov r8d, 1
    jmp 14f
13: movapd xmm3, xmm0               # hi = x + ln2_hi, lo = -ln2_lo
    addsd xmm3, qword ptr [rdi + 8]
    movsd xmm4, qword ptr [rdi + 16]
    FNEG xmm4
    mov r8d, -1
    jmp 14f
12: movsd xmm5, qword ptr [rdi + 24] # k = invln2*x + (sign ? -0.5 : 0.5)
    mulsd xmm5, xmm0
    LDK xmm6, lm_half
    test r11, r11
    jz 15f
    LDK xmm6, lm_m_half
15: addsd xmm5, xmm6
    cvttsd2si r8d, xmm5
    cvtsi2sd xmm6, r8d              # t = k
    movapd xmm3, xmm6               # hi = x - t*ln2_hi
    mulsd xmm3, qword ptr [rdi + 8]
    movapd xmm7, xmm0
    subsd xmm7, xmm3
    movapd xmm3, xmm7
    movapd xmm4, xmm6               # lo = t*ln2_lo
    mulsd xmm4, qword ptr [rdi + 16]
14: movapd xmm0, xmm3               # x = hi - lo
    subsd xmm0, xmm4
    movapd xmm5, xmm3               # c = (hi - x) - lo
    subsd xmm5, xmm0
    subsd xmm5, xmm4
    jmp 3f
2:  cmp r10d, 0x3c900000
    jae 21f
    ret                             # |x| < 2^-54: x
21: xor r8d, r8d                    # k = 0
3:  movapd xmm6, xmm0               # hfx = 0.5*x
    mulsd xmm6, qword ptr [rip + lm_half]
    movapd xmm7, xmm0               # hxs = x*hfx
    mulsd xmm7, xmm6
    movapd xmm13, xmm7              # r1 = 1 + hxs*(Q1+hxs*(Q2+hxs*(Q3+hxs*(Q4+hxs*Q5))))
    mulsd xmm13, qword ptr [rdi + 64]
    addsd xmm13, qword ptr [rdi + 56]
    mulsd xmm13, xmm7
    addsd xmm13, qword ptr [rdi + 48]
    mulsd xmm13, xmm7
    addsd xmm13, qword ptr [rdi + 40]
    mulsd xmm13, xmm7
    addsd xmm13, qword ptr [rdi + 32]
    mulsd xmm13, xmm7
    LDK xmm14, lm_one
    addsd xmm13, xmm14
    movapd xmm15, xmm13             # t = 3 - r1*hfx
    mulsd xmm15, xmm6
    LDK xmm8, lm_three
    subsd xmm8, xmm15
    movapd xmm15, xmm8
    movapd xmm8, xmm13              # e = hxs*((r1-t)/(6 - x*t))
    subsd xmm8, xmm15
    movapd xmm9, xmm0
    mulsd xmm9, xmm15
    LDK xmm10, lm_six
    subsd xmm10, xmm9
    divsd xmm8, xmm10
    mulsd xmm8, xmm7
    test r8d, r8d
    jnz 4f
    movapd xmm1, xmm0               # x - (x*e - hxs)
    mulsd xmm1, xmm8
    subsd xmm1, xmm7
    subsd xmm0, xmm1
    movq rax, xmm0
    ret
4:  movapd xmm1, xmm8               # e = x*(e-c) - c
    subsd xmm1, xmm5
    mulsd xmm1, xmm0
    subsd xmm1, xmm5
    subsd xmm1, xmm7                # e -= hxs
    cmp r8d, -1
    jne 41f
    movapd xmm2, xmm0               # 0.5*(x-e) - 0.5
    subsd xmm2, xmm1
    LDK xmm3, lm_half
    mulsd xmm2, xmm3
    subsd xmm2, xmm3
    movq rax, xmm2
    ret
41: cmp r8d, 1
    jne 43f
    ucomisd xmm0, qword ptr [rip + lm_m_quarter]
    jae 42f
    movapd xmm3, xmm0               # -2*(e-(x+0.5))
    addsd xmm3, qword ptr [rip + lm_half]
    movapd xmm4, xmm1
    subsd xmm4, xmm3
    mulsd xmm4, qword ptr [rip + lm_m_two]
    movq rax, xmm4
    ret
42: movapd xmm3, xmm0               # 1 + 2*(x-e)
    subsd xmm3, xmm1
    mulsd xmm3, qword ptr [rip + lm_two]
    addsd xmm3, xmm14
    movq rax, xmm3
    ret
43: lea ecx, [r8 + 0x3ff]           # twopk
    shl rcx, 52
    movq xmm2, rcx
    cmp r8d, 0
    jl 44f
    cmp r8d, 56
    jle 45f
44: movapd xmm3, xmm0               # y = x - e + 1
    subsd xmm3, xmm1
    addsd xmm3, xmm14
    cmp r8d, 1024
    jne 46f
    addsd xmm3, xmm3                # y*2*0x1p1023
    FCON xmm4, rcx, 0x7fe0000000000000
    mulsd xmm3, xmm4
    jmp 47f
46: mulsd xmm3, xmm2
47: subsd xmm3, xmm14               # y - 1
    movq rax, xmm3
    ret
45: mov ecx, 0x3ff                  # 2^-k
    sub ecx, r8d
    shl rcx, 52
    movq xmm4, rcx
    cmp r8d, 20
    jge 48f
    movapd xmm3, xmm0               # (x - e + (1 - 2^-k)) * twopk
    subsd xmm3, xmm1
    movapd xmm5, xmm14
    subsd xmm5, xmm4
    addsd xmm3, xmm5
    mulsd xmm3, xmm2
    movq rax, xmm3
    ret
48: movapd xmm3, xmm1               # (x - (e + 2^-k) + 1) * twopk
    addsd xmm3, xmm4
    movapd xmm5, xmm0
    subsd xmm5, xmm3
    addsd xmm5, xmm14
    mulsd xmm5, xmm2
    movq rax, xmm5
    ret

# ----------------------------------------------------------------------------
#  cbrt (cbrt.c)
# ----------------------------------------------------------------------------
FN _m_cbrt
    mov rax, rdi
    movq xmm0, rax
    mov r10, rax
    shr r10, 32
    and r10d, 0x7fffffff            # hx
    cmp r10d, 0x7ff00000
    jb 1f
    addsd xmm0, xmm0                # x + x
    movq rax, xmm0
    ret
1:  mov r9d, 3
    cmp r10d, 0x00100000
    jae 2f
    FCON xmm1, rcx, 0x4350000000000000  # zero or subnormal: u = x*0x1p54
    mulsd xmm1, xmm0
    movq r8, xmm1
    mov r10, r8
    shr r10, 32
    and r10d, 0x7fffffff
    jnz 11f
    ret                             # cbrt(+-0)
11: mov eax, r10d
    xor edx, edx
    div r9d
    lea r10d, [rax + 696219795]     # B2
    jmp 3f
2:  mov r8, rax
    mov eax, r10d
    xor edx, edx
    div r9d
    lea r10d, [rax + 715094163]     # B1
3:  shr r8, 63
    shl r8, 63
    shl r10, 32
    or r8, r10
    movq xmm1, r8                   # t
    LA rdi, _lm_cbrt_c
    movapd xmm2, xmm1               # r = (t*t)*(t/x)
    mulsd xmm2, xmm1
    movapd xmm3, xmm1
    divsd xmm3, xmm0
    mulsd xmm2, xmm3
    movapd xmm8, xmm2               # P0 + r*(P1 + r*P2)
    mulsd xmm8, qword ptr [rdi + 16]
    addsd xmm8, qword ptr [rdi + 8]
    mulsd xmm8, xmm2
    addsd xmm8, qword ptr [rdi]
    movapd xmm9, xmm2               # ((r*r)*r)*(P3 + r*P4)
    mulsd xmm9, xmm2
    mulsd xmm9, xmm2
    movapd xmm10, xmm2
    mulsd xmm10, qword ptr [rdi + 32]
    addsd xmm10, qword ptr [rdi + 24]
    mulsd xmm9, xmm10
    addsd xmm8, xmm9
    mulsd xmm1, xmm8                # t
    movq r8, xmm1                   # round to 23 bits
    mov ecx, 0x80000000
    add r8, rcx
    shr r8, 30
    shl r8, 30
    movq xmm1, r8
    movapd xmm2, xmm1               # s = t*t
    mulsd xmm2, xmm1
    movapd xmm3, xmm0               # r = x/s
    divsd xmm3, xmm2
    movapd xmm4, xmm1               # w = t+t
    addsd xmm4, xmm1
    movapd xmm5, xmm3               # r = (r-t)/(w+r)
    subsd xmm5, xmm1
    addsd xmm4, xmm3
    divsd xmm5, xmm4
    mulsd xmm5, xmm1                # t + t*r
    addsd xmm1, xmm5
    movq rax, xmm1
    ret

# ----------------------------------------------------------------------------
#  hypot (hypot.c)
# ----------------------------------------------------------------------------
# sq: hi lo from x — xc = x*SPLIT; xh = x - xc + xc; xl = x - xh;
# hi = x*x; lo = xh*xh - hi + 2*xh*xl + xl*xl   (SPLIT in xmm7)
.macro LM_SQ hi, lo, x
    movapd xmm8, \x
    mulsd xmm8, xmm7
    movapd xmm9, \x
    subsd xmm9, xmm8
    addsd xmm9, xmm8                # xh
    movapd xmm10, \x
    subsd xmm10, xmm9               # xl
    movapd \hi, \x
    mulsd \hi, \x
    movapd \lo, xmm9
    mulsd \lo, xmm9
    subsd \lo, \hi
    movapd xmm11, xmm9
    addsd xmm11, xmm9
    mulsd xmm11, xmm10
    addsd \lo, xmm11
    movapd xmm11, xmm10
    mulsd xmm11, xmm10
    addsd \lo, xmm11
.endm

FN _m_hypot
    btr rdi, 63
    btr rsi, 63
    mov rax, rdi
    cmp rax, rsi
    jae 1f
    mov rax, rsi
    mov rsi, rdi
1:  mov r10, rax
    shr r10, 52                     # ex
    mov r11, rsi
    shr r11, 52                     # ey
    cmp r11, 0x7ff
    jne 2f
    mov rax, rsi
    ret
2:  cmp r10, 0x7ff
    je 9f
    test rsi, rsi
    jz 9f
    movq xmm0, rax
    movq xmm1, rsi
    mov rcx, r10
    sub rcx, r11
    cmp rcx, 64
    jle 3f
    addsd xmm0, xmm1                # x + y
    movq rax, xmm0
9:  ret
3:  LDK xmm2, lm_one                # z
    cmp r10, 0x3ff + 510
    jle 4f
    FCON xmm2, rcx, 0x6bb0000000000000   # 0x1p700
    FCON xmm3, rcx, 0x1430000000000000   # 0x1p-700
    mulsd xmm0, xmm3
    mulsd xmm1, xmm3
    jmp 5f
4:  cmp r11, 0x3ff - 450
    jge 5f
    FCON xmm2, rcx, 0x1430000000000000
    FCON xmm3, rcx, 0x6bb0000000000000
    mulsd xmm0, xmm3
    mulsd xmm1, xmm3
5:  FCON xmm7, rcx, 0x41a0000002000000   # SPLIT = 0x1p27 + 1
    LM_SQ xmm3, xmm4, xmm0          # hx, lx
    LM_SQ xmm5, xmm6, xmm1          # hy, ly
    addsd xmm6, xmm4                # ly + lx + hy + hx
    addsd xmm6, xmm5
    addsd xmm6, xmm3
    sqrtsd xmm6, xmm6
    mulsd xmm2, xmm6
    movq rax, xmm2
    ret

# ----------------------------------------------------------------------------
#  Hyperbolic functions (sinh.c cosh.c tanh.c __expo2.c asinh.c acosh.c
#  atanh.c). Locals: [rsp] and [rsp + 8] survive the calls.
# ----------------------------------------------------------------------------
# __expo2(x xmm0, sign xmm1) = exp(x - kln2) * (sign * 2^1021) * 2^1021 -> rax
    .p2align 4
lm_expo2:
    ENTER 16
    FCON xmm2, rax, 0x7fc0000000000000  # scale = 2^1021
    mulsd xmm1, xmm2                # sign * scale
    movsd qword ptr [rsp], xmm1
    LA rax, _lm_misc_c
    subsd xmm0, qword ptr [rax]     # x - kln2
    movq rdi, xmm0
    call _m_exp
    movq xmm0, rax
    mulsd xmm0, qword ptr [rsp]
    FCON xmm2, rax, 0x7fc0000000000000
    mulsd xmm0, xmm2
    movq rax, xmm0
    LEAVE

# [rsp] x, [rsp + 8] h, ebx w
FN _m_sinh
    ENTER 16
    mov qword ptr [rsp], rdi        # x
    LDK xmm1, lm_half               # h
    test rdi, rdi
    jns 1f
    LDK xmm1, lm_m_half
1:  movsd qword ptr [rsp + 8], xmm1
    btr rdi, 63                     # |x|
    mov rbx, rdi
    shr rbx, 32                     # w
    cmp ebx, 0x40862e42
    jae 5f
    cmp ebx, 0x3e500000             # w < 0x3ff00000 - (26 << 20): x
    jae 2f
    mov rax, qword ptr [rsp]
    LEAVE
2:  call _m_expm1
    movq xmm0, rax                  # t
    movsd xmm1, qword ptr [rsp + 8] # h
    LDK xmm2, lm_one                # t + 1
    addsd xmm2, xmm0
    cmp ebx, 0x3ff00000
    jae 3f
    movapd xmm3, xmm0               # h*(2*t - t*t/(t+1))
    addsd xmm3, xmm0
    movapd xmm4, xmm0
    mulsd xmm4, xmm0
    divsd xmm4, xmm2
    subsd xmm3, xmm4
    mulsd xmm1, xmm3
    movq rax, xmm1
    LEAVE
3:  movapd xmm3, xmm0               # h*(t + t/(t+1))
    divsd xmm3, xmm2
    addsd xmm0, xmm3
    mulsd xmm1, xmm0
    movq rax, xmm1
    LEAVE
5:  movq xmm0, rdi                  # __expo2(|x|, 2*h)
    addsd xmm1, xmm1
    call lm_expo2
    LEAVE

FN _m_cosh
    ENTER 16
    btr rdi, 63                     # |x|
    mov rbx, rdi
    shr rbx, 32                     # w
    cmp ebx, 0x3fe62e42
    jae 3f
    cmp ebx, 0x3e500000
    jae 2f
    mov rax, 0x3ff0000000000000     # 1
    LEAVE
2:  call _m_expm1                   # 1 + t*t/(2*(1+t))
    movq xmm0, rax
    LDK xmm1, lm_one
    movapd xmm2, xmm0
    mulsd xmm2, xmm0
    movapd xmm3, xmm1
    addsd xmm3, xmm0
    addsd xmm3, xmm3
    divsd xmm2, xmm3
    addsd xmm1, xmm2
    movq rax, xmm1
    LEAVE
3:  cmp ebx, 0x40862e42
    jae 4f
    call _m_exp                     # 0.5*(t + 1/t)
    movq xmm0, rax
    LDK xmm1, lm_one
    divsd xmm1, xmm0
    addsd xmm0, xmm1
    mulsd xmm0, qword ptr [rip + lm_half]
    movq rax, xmm0
    LEAVE
4:  movq xmm0, rdi                  # __expo2(x, 1.0)
    LDK xmm1, lm_one
    call lm_expo2
    LEAVE

# rbx sign
FN _m_tanh
    ENTER 16
    mov rbx, rdi
    shr rbx, 63                     # sign
    btr rdi, 63                     # x = |x|
    movq xmm0, rdi
    mov r10, rdi
    shr r10, 32                     # w
    cmp r10d, 0x3fe193ea
    jbe 3f
    cmp r10d, 0x40340000
    jbe 2f
    xorpd xmm1, xmm1                # |x| > 20 or nan: 1 - 0/x
    divsd xmm1, xmm0
    LDK xmm0, lm_one
    subsd xmm0, xmm1
    jmp 8f
2:  addsd xmm0, xmm0                # t = expm1(2x); 1 - 2/(t+2)
    movq rdi, xmm0
    call _m_expm1
    movq xmm0, rax
    LDK xmm1, lm_two
    addsd xmm0, xmm1
    divsd xmm1, xmm0
    LDK xmm0, lm_one
    subsd xmm0, xmm1
    jmp 8f
3:  cmp r10d, 0x3fd058ae
    jbe 4f
    addsd xmm0, xmm0                # t = expm1(2x); t/(t+2)
    movq rdi, xmm0
    call _m_expm1
    movq xmm0, rax
    movapd xmm1, xmm0
    addsd xmm1, qword ptr [rip + lm_two]
    divsd xmm0, xmm1
    jmp 8f
4:  cmp r10d, 0x00100000
    jb 8f                           # subnormal: x
    mulsd xmm0, qword ptr [rip + lm_m_two]  # t = expm1(-2x); -t/(t+2)
    movq rdi, xmm0
    call _m_expm1
    movq xmm0, rax
    movapd xmm1, xmm0
    addsd xmm1, qword ptr [rip + lm_two]
    FNEG xmm0
    divsd xmm0, xmm1
8:  test rbx, rbx
    jz 9f
    FNEG xmm0
9:  movq rax, xmm0
    LEAVE

# rbx s
FN _m_asinh
    ENTER 16
    mov rbx, rdi
    shr rbx, 63                     # s
    mov r10, rdi
    shr r10, 52
    and r10d, 0x7ff                 # e
    btr rdi, 63                     # x = |x|
    movq xmm0, rdi
    cmp r10d, 0x3ff + 26
    jb 2f
    call _m_log                     # log(x) + ln2
    movq xmm0, rax
    LA rax, _lm_misc_c
    addsd xmm0, qword ptr [rax + 8]
    jmp 8f
2:  cmp r10d, 0x3ff + 1
    jb 3f
    movapd xmm1, xmm0               # log(2*x + 1/(sqrt(x*x+1)+x))
    mulsd xmm1, xmm0
    LDK xmm2, lm_one
    addsd xmm1, xmm2
    sqrtsd xmm1, xmm1
    addsd xmm1, xmm0
    divsd xmm2, xmm1
    addsd xmm0, xmm0
    addsd xmm0, xmm2
    movq rdi, xmm0
    call _m_log
    movq xmm0, rax
    jmp 8f
3:  cmp r10d, 0x3ff - 26
    jb 8f                           # tiny: x
    movapd xmm1, xmm0               # log1p(x + x*x/(sqrt(x*x+1)+1))
    mulsd xmm1, xmm0
    LDK xmm2, lm_one
    movapd xmm3, xmm1
    addsd xmm3, xmm2
    sqrtsd xmm3, xmm3
    addsd xmm3, xmm2
    divsd xmm1, xmm3
    addsd xmm0, xmm1
    movq rdi, xmm0
    call _m_log1p
    movq xmm0, rax
8:  test rbx, rbx
    jz 9f
    FNEG xmm0
9:  movq rax, xmm0
    LEAVE

FN _m_acosh
    ENTER 16
    mov r10, rdi
    shr r10, 52
    and r10d, 0x7ff                 # e
    movq xmm0, rdi
    cmp r10d, 0x3ff + 1
    jae 2f
    movapd xmm1, xmm0               # log1p(x-1 + sqrt((x-1)*(x-1)+2*(x-1)))
    subsd xmm1, qword ptr [rip + lm_one]
    movapd xmm2, xmm1
    mulsd xmm2, xmm1
    movapd xmm3, xmm1
    addsd xmm3, xmm1
    addsd xmm2, xmm3
    sqrtsd xmm2, xmm2
    addsd xmm1, xmm2
    movq rdi, xmm1
    call _m_log1p
    LEAVE
2:  cmp r10d, 0x3ff + 26
    jae 3f
    movapd xmm1, xmm0               # log(2*x - 1/(x+sqrt(x*x-1)))
    mulsd xmm1, xmm0
    LDK xmm2, lm_one
    subsd xmm1, xmm2
    sqrtsd xmm1, xmm1
    addsd xmm1, xmm0
    divsd xmm2, xmm1
    addsd xmm0, xmm0
    subsd xmm0, xmm2
    movq rdi, xmm0
    call _m_log
    LEAVE
3:  call _m_log                     # log(x) + ln2
    movq xmm0, rax
    LA rax, _lm_misc_c
    addsd xmm0, qword ptr [rax + 8]
    movq rax, xmm0
    LEAVE

# rbx s
FN _m_atanh
    ENTER 16
    mov rbx, rdi
    shr rbx, 63                     # s
    mov r10, rdi
    shr r10, 52
    and r10d, 0x7ff                 # e
    btr rdi, 63                     # y = |x|
    movq xmm0, rdi
    LDK xmm1, lm_one
    cmp r10d, 0x3ff - 1
    jae 3f
    cmp r10d, 0x3ff - 32
    jb 8f                           # tiny: y
    movapd xmm2, xmm0               # 0.5*log1p(2*y + 2*y*y/(1-y))
    addsd xmm2, xmm0
    movapd xmm3, xmm2
    mulsd xmm3, xmm0
    subsd xmm1, xmm0
    divsd xmm3, xmm1
    addsd xmm2, xmm3
    movapd xmm0, xmm2
    jmp 4f
3:  subsd xmm1, xmm0                # 0.5*log1p(2*(y/(1-y)))
    divsd xmm0, xmm1
    addsd xmm0, xmm0
4:  movq rdi, xmm0
    call _m_log1p
    movq xmm0, rax
    mulsd xmm0, qword ptr [rip + lm_half]
8:  test rbx, rbx
    jz 9f
    FNEG xmm0
9:  movq rax, xmm0
    LEAVE

# ---------------------------------------------------------------------------
#  Trigonometry: sin cos tan asin acos atan atan2 (musl sin.c cos.c tan.c
#  asin.c acos.c atan.c atan2.c with the kernels __sin __cos __tan
#  __rem_pio2 __rem_pio2_large and scalbn).
# ---------------------------------------------------------------------------

# out = asin.c R(z) (rdi = _lm_asin_c; clobbers xmm2-xmm3; out may be z)
.macro LTR_R z, out
    movapd xmm2, \z                 # p = z*(pS0+z*(pS1+z*(pS2+z*(pS3+z*(pS4+z*pS5)))))
    mulsd xmm2, qword ptr [rdi + 56]
    addsd xmm2, qword ptr [rdi + 48]
    mulsd xmm2, \z
    addsd xmm2, qword ptr [rdi + 40]
    mulsd xmm2, \z
    addsd xmm2, qword ptr [rdi + 32]
    mulsd xmm2, \z
    addsd xmm2, qword ptr [rdi + 24]
    mulsd xmm2, \z
    addsd xmm2, qword ptr [rdi + 16]
    mulsd xmm2, \z
    movapd xmm3, \z                 # q = 1.0+z*(qS1+z*(qS2+z*(qS3+z*qS4)))
    mulsd xmm3, qword ptr [rdi + 88]
    addsd xmm3, qword ptr [rdi + 80]
    mulsd xmm3, \z
    addsd xmm3, qword ptr [rdi + 72]
    mulsd xmm3, \z
    addsd xmm3, qword ptr [rdi + 64]
    mulsd xmm3, \z
    addsd xmm3, qword ptr [rip + lm_one]
    divsd xmm2, xmm3
    movapd \out, xmm2
.endm

# xmm0 = sum_{j=0..jx} x[j]*f[jx+i-j] (rem_pio2_large; i = r11d, jx = r12d;
# clobbers r8, r9, xmm1)
.macro LTR_QDOT
    xorpd xmm0, xmm0
    xor r8d, r8d
Lqd\@:
    cmp r8d, r12d
    jg Lqe\@
    movsd xmm1, qword ptr [rsp + RX + r8 * 8]
    lea r9d, [r12 + r11]
    sub r9d, r8d
    mulsd xmm1, qword ptr [rsp + RF + r9 * 8]
    addsd xmm0, xmm1
    inc r8d
    jmp Lqd\@
Lqe\@:
.endm

# xmm0 = __sin(x = xmm0, y = xmm1, iy = eax) (clobbers xmm2-xmm7, rdi)
    .p2align 4
lm_ksin:
    LA rdi, _lm_sin_c
    movapd xmm2, xmm0               # z
    mulsd xmm2, xmm0
    movapd xmm3, xmm2               # w
    mulsd xmm3, xmm2
    movapd xmm4, xmm2               # S2 + z*(S3 + z*S4)
    mulsd xmm4, qword ptr [rdi + 24]
    addsd xmm4, qword ptr [rdi + 16]
    mulsd xmm4, xmm2
    addsd xmm4, qword ptr [rdi + 8]
    movapd xmm5, xmm2               # + z*w*(S5 + z*S6)
    mulsd xmm5, qword ptr [rdi + 40]
    addsd xmm5, qword ptr [rdi + 32]
    movapd xmm6, xmm2
    mulsd xmm6, xmm3
    mulsd xmm5, xmm6
    addsd xmm4, xmm5                # r
    movapd xmm5, xmm2               # v = z*x
    mulsd xmm5, xmm0
    movsd xmm6, qword ptr [rdi]     # S1
    test eax, eax
    jnz 1f
    movapd xmm7, xmm2               # x + v*(S1 + z*r)
    mulsd xmm7, xmm4
    addsd xmm7, xmm6
    mulsd xmm7, xmm5
    addsd xmm0, xmm7
    ret
1:  movapd xmm7, xmm1               # x - ((z*(0.5*y - v*r) - y) - v*S1)
    mulsd xmm7, qword ptr [rip + lm_half]
    movapd xmm3, xmm5
    mulsd xmm3, xmm4
    subsd xmm7, xmm3
    mulsd xmm7, xmm2
    subsd xmm7, xmm1
    movapd xmm3, xmm5
    mulsd xmm3, xmm6
    subsd xmm7, xmm3
    subsd xmm0, xmm7
    ret

# xmm0 = __cos(x = xmm0, y = xmm1) (clobbers xmm2-xmm7, rdi)
    .p2align 4
lm_kcos:
    LA rdi, _lm_cos_c
    movapd xmm2, xmm0               # z
    mulsd xmm2, xmm0
    movapd xmm3, xmm2               # w
    mulsd xmm3, xmm2
    movapd xmm4, xmm2               # z*(C1+z*(C2+z*C3))
    mulsd xmm4, qword ptr [rdi + 16]
    addsd xmm4, qword ptr [rdi + 8]
    mulsd xmm4, xmm2
    addsd xmm4, qword ptr [rdi]
    mulsd xmm4, xmm2
    movapd xmm5, xmm2               # C4+z*(C5+z*C6)
    mulsd xmm5, qword ptr [rdi + 40]
    addsd xmm5, qword ptr [rdi + 32]
    mulsd xmm5, xmm2
    addsd xmm5, qword ptr [rdi + 24]
    movapd xmm6, xmm3               # w*w
    mulsd xmm6, xmm3
    mulsd xmm5, xmm6
    addsd xmm4, xmm5                # r
    movapd xmm5, xmm2               # hz
    mulsd xmm5, qword ptr [rip + lm_half]
    LDK xmm6, lm_one
    movapd xmm7, xmm6               # w = 1-hz
    subsd xmm7, xmm5
    subsd xmm6, xmm7                # (1-w)-hz
    subsd xmm6, xmm5
    mulsd xmm4, xmm2                # z*r-x*y
    movapd xmm3, xmm0
    mulsd xmm3, xmm1
    subsd xmm4, xmm3
    addsd xmm6, xmm4
    addsd xmm7, xmm6
    movapd xmm0, xmm7
    ret

# xmm0 = __tan(x = xmm0, y = xmm1, odd = eax) (clobbers xmm1-xmm10, rdi,
# rcx, rdx, r8)
    .p2align 4
lm_ktan:
    LA rdi, _lm_tan_c
    movq rdx, xmm0
    shr rdx, 32                     # hx
    mov ecx, edx
    and ecx, 0x7fffffff
    xor r8d, r8d
    cmp ecx, 0x3fe59428
    jb 1f
    mov r8d, 1                      # big: |x| >= 0.6744
    test edx, edx
    jns 2f
    FNEG xmm0
    FNEG xmm1
2:  movsd xmm2, qword ptr [rdi + 104] # x = (pio4 - x) + (pio4lo - y)
    subsd xmm2, xmm0
    movsd xmm3, qword ptr [rdi + 112]
    subsd xmm3, xmm1
    addsd xmm2, xmm3
    movapd xmm0, xmm2
    xorpd xmm1, xmm1
1:  movapd xmm2, xmm0               # z
    mulsd xmm2, xmm0
    movapd xmm3, xmm2               # w
    mulsd xmm3, xmm2
    movapd xmm4, xmm3               # r = T1+w*(T3+w*(T5+w*(T7+w*(T9+w*T11))))
    mulsd xmm4, qword ptr [rdi + 88]
    addsd xmm4, qword ptr [rdi + 72]
    mulsd xmm4, xmm3
    addsd xmm4, qword ptr [rdi + 56]
    mulsd xmm4, xmm3
    addsd xmm4, qword ptr [rdi + 40]
    mulsd xmm4, xmm3
    addsd xmm4, qword ptr [rdi + 24]
    mulsd xmm4, xmm3
    addsd xmm4, qword ptr [rdi + 8]
    movapd xmm5, xmm3               # v = z*(T2+w*(T4+w*(T6+w*(T8+w*(T10+w*T12)))))
    mulsd xmm5, qword ptr [rdi + 96]
    addsd xmm5, qword ptr [rdi + 80]
    mulsd xmm5, xmm3
    addsd xmm5, qword ptr [rdi + 64]
    mulsd xmm5, xmm3
    addsd xmm5, qword ptr [rdi + 48]
    mulsd xmm5, xmm3
    addsd xmm5, qword ptr [rdi + 32]
    mulsd xmm5, xmm3
    addsd xmm5, qword ptr [rdi + 16]
    mulsd xmm5, xmm2
    movapd xmm6, xmm2               # s = z*x
    mulsd xmm6, xmm0
    addsd xmm4, xmm5                # r = y + z*(s*(r+v) + y) + s*T0
    mulsd xmm4, xmm6
    addsd xmm4, xmm1
    mulsd xmm4, xmm2
    movapd xmm7, xmm1
    addsd xmm7, xmm4
    movapd xmm4, xmm7
    movapd xmm7, xmm6
    mulsd xmm7, qword ptr [rdi]
    addsd xmm4, xmm7                # r
    movapd xmm5, xmm0               # w = x + r
    addsd xmm5, xmm4
    test r8d, r8d
    jz 3f
    mov ecx, 1                      # s = 1 - 2*odd
    sub ecx, eax
    sub ecx, eax
    cvtsi2sd xmm6, ecx
    movapd xmm7, xmm5               # v = s - 2.0*(x + (r - w*w/(w+s)))
    mulsd xmm7, xmm5
    movapd xmm8, xmm5
    addsd xmm8, xmm6
    divsd xmm7, xmm8
    movapd xmm8, xmm4
    subsd xmm8, xmm7
    movapd xmm7, xmm0
    addsd xmm7, xmm8
    addsd xmm7, xmm7
    subsd xmm6, xmm7
    movapd xmm0, xmm6
    test edx, edx
    jns 4f
    FNEG xmm0
4:  ret
3:  test eax, eax
    jnz 5f
    movapd xmm0, xmm5
    ret
5:  movq rcx, xmm5                  # w0 = w with the low word cleared
    shr rcx, 32
    shl rcx, 32
    movq xmm8, rcx
    movapd xmm9, xmm8               # v = r - (w0 - x)
    subsd xmm9, xmm0
    movapd xmm7, xmm4
    subsd xmm7, xmm9
    movapd xmm9, xmm7
    LDK xmm10, lm_m_one             # a = -1.0/w
    divsd xmm10, xmm5
    movq rcx, xmm10                 # a0
    shr rcx, 32
    shl rcx, 32
    movq xmm7, rcx
    movapd xmm2, xmm7               # a0 + a*(1.0 + a0*w0 + a0*v)
    mulsd xmm2, xmm8
    LDK xmm3, lm_one
    addsd xmm3, xmm2
    movapd xmm2, xmm7
    mulsd xmm2, xmm9
    addsd xmm3, xmm2
    mulsd xmm3, xmm10
    addsd xmm7, xmm3
    movapd xmm0, xmm7
    ret

# xmm0 = scalbn(xmm0, edi) (clobbers rax, rdi, xmm1)
    .p2align 4
lm_scalbn:
    cmp edi, 1023
    jle 2f
    FCON xmm1, rax, 0x7fe0000000000000  # 0x1p1023
    mulsd xmm0, xmm1
    sub edi, 1023
    cmp edi, 1023
    jle 4f
    mulsd xmm0, xmm1
    sub edi, 1023
    cmp edi, 1023
    jle 4f
    mov edi, 1023
    jmp 4f
2:  cmp edi, -1022
    jge 4f
    FCON xmm1, rax, 0x0360000000000000  # 0x1p-1022 * 0x1p53
    mulsd xmm0, xmm1
    add edi, 969
    cmp edi, -1022
    jge 4f
    mulsd xmm0, xmm1
    add edi, 969
    cmp edi, -1022
    jge 4f
    mov edi, -1022
4:  lea eax, [rdi + 1023]
    shl rax, 52
    movq xmm1, rax
    mulsd xmm0, xmm1
    ret

# eax = n, xmm0 = y0, xmm1 = y1: __rem_pio2(x = xmm0) for finite x
# r9 x bits, r10 sign, r11d ix, rdi table, edx k
# (clobbers the caller-saved registers, xmm0-xmm10)
    .p2align 4
lm_rem_pio2:
    movq r9, xmm0
    mov r10, r9
    shr r10, 63                     # sign
    mov r11, r9
    shr r11, 32
    and r11d, 0x7fffffff            # ix
    LA rdi, _lm_rem_pio2_c
    cmp r11d, 0x400f6a7a
    ja 2f                           # |x| ~> 5pi/4
    mov ecx, r11d
    and ecx, 0xfffff
    cmp ecx, 0x921fb
    je 40f                          # |x| ~= pi/2 or 2pi/2: medium
    mov edx, 1
    cmp r11d, 0x4002d97c
    jbe 30f
    mov edx, 2
    jmp 30f
2:  cmp r11d, 0x401c463b
    ja 25f
    cmp r11d, 0x4015fdbc
    ja 21f
    cmp r11d, 0x4012d97c
    je 40f                          # |x| ~= 3pi/2
    mov edx, 3
    jmp 30f
21: cmp r11d, 0x401921fb
    je 40f                          # |x| ~= 4pi/2
    mov edx, 4
    jmp 30f
25: cmp r11d, 0x413921fb
    jae 50f
    jmp 40f
30: cvtsi2sd xmm2, edx              # k*pio2_1, k*pio2_1t (k = 1..4)
    movsd xmm3, qword ptr [rdi + 24]
    mulsd xmm3, xmm2
    movsd xmm4, qword ptr [rdi + 32]
    mulsd xmm4, xmm2
    test r10, r10
    jnz 31f
    movapd xmm5, xmm0               # z
    subsd xmm5, xmm3
    movapd xmm0, xmm5
    subsd xmm0, xmm4
    movapd xmm1, xmm5
    subsd xmm1, xmm0
    subsd xmm1, xmm4
    mov eax, edx
    ret
31: movapd xmm5, xmm0
    addsd xmm5, xmm3
    movapd xmm0, xmm5
    addsd xmm0, xmm4
    movapd xmm1, xmm5
    subsd xmm1, xmm0
    addsd xmm1, xmm4
    mov eax, edx
    neg eax
    ret
40: movsd xmm2, qword ptr [rdi + 16] # medium: fn = x*invpio2 + toint - toint
    mulsd xmm2, xmm0
    addsd xmm2, qword ptr [rdi]
    subsd xmm2, qword ptr [rdi]
    cvttsd2si eax, xmm2             # n
    movsd xmm3, qword ptr [rdi + 24] # pio2_1
    movsd xmm4, qword ptr [rdi + 32] # pio2_1t
    movapd xmm7, xmm2
    mulsd xmm7, xmm3
    movapd xmm5, xmm0               # r
    subsd xmm5, xmm7
    movapd xmm6, xmm2               # w
    mulsd xmm6, xmm4
    movapd xmm7, xmm5
    subsd xmm7, xmm6
    movsd xmm8, qword ptr [rdi + 8] # pio4
    movapd xmm9, xmm8
    FNEG xmm9
    ucomisd xmm9, xmm7
    ja 41f                          # r - w < -pio4
    ucomisd xmm7, xmm8
    ja 42f                          # r - w > pio4
    jmp 43f
41: dec eax
    subsd xmm2, qword ptr [rip + lm_one]
    jmp 44f
42: inc eax
    addsd xmm2, qword ptr [rip + lm_one]
44: movapd xmm7, xmm2
    mulsd xmm7, xmm3
    movapd xmm5, xmm0
    subsd xmm5, xmm7
    movapd xmm6, xmm2
    mulsd xmm6, xmm4
43: movapd xmm7, xmm5               # y0
    subsd xmm7, xmm6
    mov edx, r11d
    shr edx, 20                     # ex
    movq rcx, xmm7
    shr rcx, 52
    and ecx, 0x7ff                  # ey
    mov r8d, edx
    sub r8d, ecx
    cmp r8d, 16
    jle 45f
    movapd xmm8, xmm5               # 2nd round: t = r
    movapd xmm6, xmm2               # w = fn*pio2_2
    mulsd xmm6, qword ptr [rdi + 40]
    movapd xmm5, xmm8               # r = t - w
    subsd xmm5, xmm6
    movapd xmm9, xmm2               # w = fn*pio2_2t - ((t-r)-w)
    mulsd xmm9, qword ptr [rdi + 48]
    movapd xmm10, xmm8
    subsd xmm10, xmm5
    subsd xmm10, xmm6
    subsd xmm9, xmm10
    movapd xmm6, xmm9
    movapd xmm7, xmm5               # y0 = r - w
    subsd xmm7, xmm6
    movq rcx, xmm7
    shr rcx, 52
    and ecx, 0x7ff
    mov r8d, edx
    sub r8d, ecx
    cmp r8d, 49
    jle 45f
    movapd xmm8, xmm5               # 3rd round
    movapd xmm6, xmm2
    mulsd xmm6, qword ptr [rdi + 56]
    movapd xmm5, xmm8
    subsd xmm5, xmm6
    movapd xmm9, xmm2
    mulsd xmm9, qword ptr [rdi + 64]
    movapd xmm10, xmm8
    subsd xmm10, xmm5
    subsd xmm10, xmm6
    subsd xmm9, xmm10
    movapd xmm6, xmm9
    movapd xmm7, xmm5
    subsd xmm7, xmm6
45: movapd xmm1, xmm5               # y1 = (r - y0) - w
    subsd xmm1, xmm7
    subsd xmm1, xmm6
    movapd xmm0, xmm7
    ret
50: ENTER 48                        # large: [rsp] tx[3], [rsp + 24] ty[2]
    mov rbx, r10                    # sign
    mov rax, r9                     # z = scalbn(|x|, -ilogb(x)+23)
    shl rax, 12
    shr rax, 12
    mov rcx, 0x4160000000000000
    or rax, rcx
    movq xmm2, rax
    LDK xmm3, lm_p24
    cvttsd2si ecx, xmm2
    cvtsi2sd xmm4, ecx
    movsd qword ptr [rsp], xmm4
    subsd xmm2, xmm4
    mulsd xmm2, xmm3
    cvttsd2si ecx, xmm2
    cvtsi2sd xmm4, ecx
    movsd qword ptr [rsp + 8], xmm4
    subsd xmm2, xmm4
    mulsd xmm2, xmm3
    movsd qword ptr [rsp + 16], xmm2
    mov ecx, 3                      # nx: skip zero terms
    xorpd xmm5, xmm5
    ucomisd xmm2, xmm5
    jne 51f
    jp 51f
    mov ecx, 2
    ucomisd xmm4, xmm5
    jne 51f
    jp 51f
    mov ecx, 1
51: mov rdi, rsp
    lea rsi, [rsp + 24]
    mov edx, r11d
    shr edx, 20
    sub edx, 0x3ff + 23
    call lm_rem_pio2_large
    movsd xmm0, qword ptr [rsp + 24]
    movsd xmm1, qword ptr [rsp + 32]
    test rbx, rbx
    jz 52f
    FNEG xmm0
    FNEG xmm1
    neg eax
52: LEAVE

# n&7 = eax: __rem_pio2_large(x = rdi, y = rsi, e0 = edx, nx = ecx, prec = 1)
# ebx n, r12d jx, r13d jv, r14d q0, r15d jz, esi ih; on the stack f[20],
# q[20], fq[20], iq[20], x[3], the y pointer
.equ RF, 0
.equ RQ, 160
.equ RFQ, 320
.equ RIQ, 480
.equ RX, 560
.equ RYP, 584
    .p2align 4
lm_rem_pio2_large:
    ENTER 592
    mov rax, qword ptr [rdi]
    mov qword ptr [rsp + RX], rax
    mov rax, qword ptr [rdi + 8]
    mov qword ptr [rsp + RX + 8], rax
    mov rax, qword ptr [rdi + 16]
    mov qword ptr [rsp + RX + 16], rax
    mov qword ptr [rsp + RYP], rsi
    lea r12d, [rcx - 1]             # jx
    mov r14d, edx                   # e0
    lea eax, [r14 - 3]              # jv = (e0-3)/24, >= 0
    cdq
    mov ecx, 24
    idiv ecx
    test eax, eax
    jns 0f
    xor eax, eax
0:  mov r13d, eax
    lea eax, [r13 + 1]              # q0 = e0-24*(jv+1)
    imul eax, eax, 24
    sub r14d, eax
    mov ecx, r13d                   # f[0..jx+jk] = ipio2[jv-jx ..]
    sub ecx, r12d
    lea edx, [r12 + 4]
    xor r11d, r11d
    LA rsi, _lm_ipio2
1:  cmp r11d, edx
    jg 2f
    xorpd xmm0, xmm0
    test ecx, ecx
    js 11f
    movsxd rax, ecx
    cvtsi2sd xmm0, dword ptr [rsi + rax * 4]
11: movsd qword ptr [rsp + RF + r11 * 8], xmm0
    inc r11d
    inc ecx
    jmp 1b
2:  xor r11d, r11d                  # q[0..jk]
3:  cmp r11d, 4
    jg 4f
    LTR_QDOT
    movsd qword ptr [rsp + RQ + r11 * 8], xmm0
    inc r11d
    jmp 3b
4:  mov r15d, 4                     # jz = jk
5:  movsd xmm0, qword ptr [rsp + RQ + r15 * 8]  # recompute: distill q[] into iq[]
    xor r11d, r11d
    mov edx, r15d
6:  test edx, edx
    jle 7f
    movapd xmm1, xmm0
    mulsd xmm1, qword ptr [rip + lm_m24]
    cvttsd2si ecx, xmm1
    cvtsi2sd xmm1, ecx              # fw
    movapd xmm2, xmm1
    mulsd xmm2, qword ptr [rip + lm_p24]
    movapd xmm3, xmm0
    subsd xmm3, xmm2
    cvttsd2si ecx, xmm3
    mov dword ptr [rsp + RIQ + r11 * 4], ecx
    movsd xmm0, qword ptr [rsp + RQ + rdx * 8 - 8]
    addsd xmm0, xmm1
    inc r11d
    dec edx
    jmp 6b
7:  mov edi, r14d                   # z = scalbn(z, q0)
    call lm_scalbn
    movapd xmm1, xmm0               # z -= 8.0*floor(z*0.125)
    mulsd xmm1, qword ptr [rip + lm_eighth]
    cvttsd2si rax, xmm1             # floor: truncate, then step down
    cvtsi2sd xmm2, rax
    ucomisd xmm2, xmm1
    jbe 70f
    subsd xmm2, qword ptr [rip + lm_one]
70: movsd xmm1, qword ptr [rip + lm_eight]
    mulsd xmm1, xmm2
    subsd xmm0, xmm1
    cvttsd2si ebx, xmm0             # n
    cvtsi2sd xmm1, ebx
    subsd xmm0, xmm1
    xor esi, esi                    # ih
    lea r9d, [r15 - 1]
    cmp r14d, 0
    jl 72f
    je 71f
    mov eax, dword ptr [rsp + RIQ + r9 * 4]  # q0 > 0
    mov ecx, 24
    sub ecx, r14d
    mov edx, eax
    sar edx, cl
    add ebx, edx
    shl edx, cl
    sub eax, edx
    mov dword ptr [rsp + RIQ + r9 * 4], eax
    mov ecx, 23
    sub ecx, r14d
    sar eax, cl
    mov esi, eax
    jmp 73f
71: mov esi, dword ptr [rsp + RIQ + r9 * 4]
    sar esi, 23
    jmp 73f
72: ucomisd xmm0, qword ptr [rip + lm_half]
    jb 73f
    mov esi, 2
73: test esi, esi
    jle 8f
    inc ebx                         # q > 0.5: 1-q
    xor r10d, r10d                  # carry
    xor r11d, r11d
9:  cmp r11d, r15d
    jge 10f
    mov eax, dword ptr [rsp + RIQ + r11 * 4]
    test r10d, r10d
    jnz 91f
    test eax, eax
    jz 92f
    mov r10d, 1
    mov ecx, 0x1000000
    sub ecx, eax
    mov dword ptr [rsp + RIQ + r11 * 4], ecx
    jmp 92f
91: mov ecx, 0xffffff
    sub ecx, eax
    mov dword ptr [rsp + RIQ + r11 * 4], ecx
92: inc r11d
    jmp 9b
10: lea r9d, [r15 - 1]
    mov eax, dword ptr [rsp + RIQ + r9 * 4]
    cmp r14d, 1
    jne 101f
    and eax, 0x7fffff
101: cmp r14d, 2
    jne 102f
    and eax, 0x3fffff
102: mov dword ptr [rsp + RIQ + r9 * 4], eax
    cmp esi, 2
    jne 8f
    LDK xmm1, lm_one
    subsd xmm1, xmm0
    movapd xmm0, xmm1
    test r10d, r10d
    jz 8f
    movapd xmm6, xmm0
    LDK xmm0, lm_one
    mov edi, r14d
    call lm_scalbn
    subsd xmm6, xmm0
    movapd xmm0, xmm6
8:  xorpd xmm1, xmm1                # recomputation needed?
    ucomisd xmm0, xmm1
    jne 20f
    jp 20f
    xor edx, edx
    lea r11d, [r15 - 1]
81: cmp r11d, 4
    jl 82f
    or edx, dword ptr [rsp + RIQ + r11 * 4]
    dec r11d
    jmp 81b
82: test edx, edx
    jnz 20f
    mov r10d, 1                     # k = terms needed
83: mov eax, 4
    sub eax, r10d
    cmp dword ptr [rsp + RIQ + rax * 4], 0
    jne 84f
    inc r10d
    jmp 83b
84: lea r11d, [r15 + 1]
    lea edi, [r15 + r10]
    LA rcx, _lm_ipio2
85: cmp r11d, edi
    jg 86f
    lea eax, [r13 + r11]
    cvtsi2sd xmm1, dword ptr [rcx + rax * 4]
    lea eax, [r12 + r11]
    movsd qword ptr [rsp + RF + rax * 8], xmm1
    LTR_QDOT
    movsd qword ptr [rsp + RQ + r11 * 8], xmm0
    inc r11d
    jmp 85b
86: add r15d, r10d
    jmp 5b
20: xorpd xmm1, xmm1                # chop off zero terms
    ucomisd xmm0, xmm1
    jne 22f
    jp 22f
    dec r15d
    sub r14d, 24
21: cmp dword ptr [rsp + RIQ + r15 * 4], 0
    jne 25f
    dec r15d
    sub r14d, 24
    jmp 21b
22: mov edi, r14d                   # break z into 24-bit if necessary
    neg edi
    call lm_scalbn
    ucomisd xmm0, qword ptr [rip + lm_p24]
    jb 23f
    movapd xmm1, xmm0
    mulsd xmm1, qword ptr [rip + lm_m24]
    cvttsd2si r10d, xmm1
    cvtsi2sd xmm1, r10d
    mulsd xmm1, qword ptr [rip + lm_p24]
    movapd xmm2, xmm0
    subsd xmm2, xmm1
    cvttsd2si eax, xmm2
    mov dword ptr [rsp + RIQ + r15 * 4], eax
    inc r15d
    add r14d, 24
    mov dword ptr [rsp + RIQ + r15 * 4], r10d
    jmp 25f
23: cvttsd2si eax, xmm0
    mov dword ptr [rsp + RIQ + r15 * 4], eax
25: LDK xmm0, lm_one                # q[i] = fw*iq[i], fw = scalbn(1.0, q0)
    mov edi, r14d
    call lm_scalbn
    mov r11d, r15d
26: test r11d, r11d
    js 27f
    cvtsi2sd xmm1, dword ptr [rsp + RIQ + r11 * 4]
    mulsd xmm1, xmm0
    movsd qword ptr [rsp + RQ + r11 * 8], xmm1
    mulsd xmm0, qword ptr [rip + lm_m24]
    dec r11d
    jmp 26b
27: LA rcx, _lm_PIo2                # fq[jz-i] = sum PIo2[k]*q[i+k]
    mov r11d, r15d
28: test r11d, r11d
    js 30f
    xorpd xmm0, xmm0
    xor r8d, r8d
    mov r9d, r15d
    sub r9d, r11d
29: cmp r8d, 4
    jg 291f
    cmp r8d, r9d
    jg 291f
    movsd xmm1, qword ptr [rcx + r8 * 8]
    lea eax, [r11 + r8]
    mulsd xmm1, qword ptr [rsp + RQ + rax * 8]
    addsd xmm0, xmm1
    inc r8d
    jmp 29b
291: movsd qword ptr [rsp + RFQ + r9 * 8], xmm0
    dec r11d
    jmp 28b
30: xorpd xmm0, xmm0                # prec 1: compress fq[] into y[]
    mov r11d, r15d
31: test r11d, r11d
    js 32f
    addsd xmm0, qword ptr [rsp + RFQ + r11 * 8]
    dec r11d
    jmp 31b
32: mov rdx, qword ptr [rsp + RYP]
    movapd xmm2, xmm0
    test esi, esi
    jz 321f
    FNEG xmm2
321: movsd qword ptr [rdx], xmm2
    movsd xmm1, qword ptr [rsp + RFQ]
    subsd xmm1, xmm0
    movapd xmm0, xmm1
    mov r11d, 1
33: cmp r11d, r15d
    jg 34f
    addsd xmm0, qword ptr [rsp + RFQ + r11 * 8]
    inc r11d
    jmp 33b
34: movapd xmm2, xmm0
    test esi, esi
    jz 341f
    FNEG xmm2
341: movsd qword ptr [rdx + 8], xmm2
    mov eax, ebx
    and eax, 7
    LEAVE

# x - x for an inf or NaN x in rdi -> rax
.macro LTR_XMX
    movq xmm0, rdi
    subsd xmm0, xmm0
    movq rax, xmm0
.endm

# bits _m_sin(x)
FN _m_sin
    movq xmm0, rdi
    mov rax, rdi
    shr rax, 32
    and eax, 0x7fffffff
    cmp eax, 0x3fe921fb
    ja 2f
    cmp eax, 0x3e500000
    jb 9f                           # |x| < 2^-26: x
    xorpd xmm1, xmm1
    xor eax, eax
    call lm_ksin
    movq rax, xmm0
    ret
2:  cmp eax, 0x7ff00000
    jae 7f
    call lm_rem_pio2
    and eax, 3
    mov ecx, eax
    mov eax, 1
    cmp ecx, 1
    je 3f
    cmp ecx, 2
    je 4f
    cmp ecx, 3
    je 5f
    call lm_ksin
    jmp 8f
3:  call lm_kcos
    jmp 8f
4:  call lm_ksin
    FNEG xmm0
    jmp 8f
5:  call lm_kcos
    FNEG xmm0
    jmp 8f
7:  LTR_XMX                         # inf or NaN: x - x
    ret
8:  movq rax, xmm0
    ret
9:  mov rax, rdi
    ret

# bits _m_cos(x)
FN _m_cos
    movq xmm0, rdi
    mov rax, rdi
    shr rax, 32
    and eax, 0x7fffffff
    cmp eax, 0x3fe921fb
    ja 2f
    cmp eax, 0x3e46a09e
    jae 1f
    mov rax, 0x3ff0000000000000     # |x| < 2^-27*sqrt(2): 1.0
    ret
1:  xorpd xmm1, xmm1
    call lm_kcos
    movq rax, xmm0
    ret
2:  cmp eax, 0x7ff00000
    jae 7f
    call lm_rem_pio2
    and eax, 3
    mov ecx, eax
    mov eax, 1
    cmp ecx, 1
    je 3f
    cmp ecx, 2
    je 4f
    cmp ecx, 3
    je 5f
    call lm_kcos
    jmp 8f
3:  call lm_ksin
    FNEG xmm0
    jmp 8f
4:  call lm_kcos
    FNEG xmm0
    jmp 8f
5:  call lm_ksin
    jmp 8f
7:  LTR_XMX
    ret
8:  movq rax, xmm0
    ret

# bits _m_tan(x)
FN _m_tan
    movq xmm0, rdi
    mov rax, rdi
    shr rax, 32
    and eax, 0x7fffffff
    cmp eax, 0x3fe921fb
    ja 2f
    cmp eax, 0x3e400000
    jb 9f                           # |x| < 2^-27: x
    xorpd xmm1, xmm1
    xor eax, eax
    call lm_ktan
    movq rax, xmm0
    ret
2:  cmp eax, 0x7ff00000
    jae 7f
    call lm_rem_pio2
    and eax, 1
    call lm_ktan
    movq rax, xmm0
    ret
7:  LTR_XMX
    ret
9:  mov rax, rdi
    ret

# 0/(x-x) for x in rdi -> rax
.macro LTR_ZDIV
    movq xmm1, rdi
    subsd xmm1, xmm1
    xorpd xmm0, xmm0
    divsd xmm0, xmm1
    movq rax, xmm0
.endm

# bits _m_asin(x): r10d hx, r11d ix
FN _m_asin
    mov rax, rdi
    LA rdi, _lm_asin_c
    mov r10, rax
    shr r10, 32                     # hx
    mov r11d, r10d
    and r11d, 0x7fffffff            # ix
    movq xmm0, rax
    cmp r11d, 0x3ff00000
    jb 2f
    lea ecx, [r11 - 0x3ff00000]     # |x| >= 1 or NaN
    or ecx, eax
    jnz 1f
    mulsd xmm0, qword ptr [rdi]     # x*pio2_hi + 0x1p-120
    addsd xmm0, qword ptr [rip + lm_tiny120]
    movq rax, xmm0
    ret
1:  mov rdi, rax                    # 0/(x-x)
    LTR_ZDIV
    ret
2:  cmp r11d, 0x3fe00000
    jae 3f
    cmp r11d, 0x3e500000            # |x| < 0.5
    jae 21f
    cmp r11d, 0x00100000
    jae 9f                          # 2^-1022 <= |x| < 2^-26: x
21: movapd xmm1, xmm0               # x + x*R(x*x)
    mulsd xmm1, xmm0
    LTR_R xmm1, xmm1
    mulsd xmm1, xmm0
    addsd xmm0, xmm1
    movq rax, xmm0
9:  ret
3:  movapd xmm1, xmm0               # z = (1 - |x|)*0.5
    FABS xmm1
    LDK xmm2, lm_one
    subsd xmm2, xmm1
    mulsd xmm2, qword ptr [rip + lm_half]
    movapd xmm8, xmm2               # z
    sqrtsd xmm9, xmm8               # s
    LTR_R xmm8, xmm10               # r
    cmp r11d, 0x3fef3333
    jb 4f
    movapd xmm1, xmm9               # pio2_hi-(2*(s+s*r)-pio2_lo)
    mulsd xmm1, xmm10
    addsd xmm1, xmm9
    addsd xmm1, xmm1
    subsd xmm1, qword ptr [rdi + 8]
    movsd xmm0, qword ptr [rdi]
    subsd xmm0, xmm1
    jmp 5f
4:  movq rcx, xmm9                  # f = s, low word cleared
    shr rcx, 32
    shl rcx, 32
    movq xmm11, rcx
    movapd xmm1, xmm11              # c = (z-f*f)/(s+f)
    mulsd xmm1, xmm11
    movapd xmm2, xmm8
    subsd xmm2, xmm1
    movapd xmm3, xmm9
    addsd xmm3, xmm11
    divsd xmm2, xmm3
    movapd xmm12, xmm2              # c
    LDK xmm3, lm_two                # 0.5*pio2_hi - (2*s*r - (pio2_lo-2*c) - (0.5*pio2_hi-2*f))
    movapd xmm1, xmm3
    mulsd xmm1, xmm9
    mulsd xmm1, xmm10
    movapd xmm2, xmm3
    mulsd xmm2, xmm12
    movsd xmm4, qword ptr [rdi + 8]
    subsd xmm4, xmm2
    subsd xmm1, xmm4
    movsd xmm4, qword ptr [rdi]
    mulsd xmm4, qword ptr [rip + lm_half]
    movapd xmm2, xmm3
    mulsd xmm2, xmm11
    movapd xmm5, xmm4
    subsd xmm5, xmm2
    subsd xmm1, xmm5
    subsd xmm4, xmm1
    movapd xmm0, xmm4
5:  test r10d, r10d
    jns 6f
    FNEG xmm0
6:  movq rax, xmm0
    ret

# bits _m_acos(x): r10d hx, r11d ix
FN _m_acos
    mov rax, rdi
    LA rdi, _lm_asin_c
    mov r10, rax
    shr r10, 32                     # hx
    mov r11d, r10d
    and r11d, 0x7fffffff            # ix
    movq xmm0, rax
    cmp r11d, 0x3ff00000
    jb 2f
    lea ecx, [r11 - 0x3ff00000]     # |x| >= 1 or NaN
    or ecx, eax
    jnz 1f
    test r10d, r10d
    jns 11f
    movsd xmm1, qword ptr [rdi]     # acos(-1) = 2*pio2_hi + 0x1p-120
    addsd xmm1, xmm1
    addsd xmm1, qword ptr [rip + lm_tiny120]
    movq rax, xmm1
    ret
11: xor eax, eax
    ret
1:  mov rdi, rax
    LTR_ZDIV
    ret
2:  cmp r11d, 0x3fe00000
    jae 3f
    cmp r11d, 0x3c600000            # |x| < 0.5
    ja 21f
    movsd xmm0, qword ptr [rdi]     # pio2_hi + 0x1p-120
    addsd xmm0, qword ptr [rip + lm_tiny120]
    movq rax, xmm0
    ret
21: movapd xmm1, xmm0               # pio2_hi - (x - (pio2_lo-x*R(x*x)))
    mulsd xmm1, xmm0
    LTR_R xmm1, xmm1
    mulsd xmm1, xmm0
    movsd xmm2, qword ptr [rdi + 8]
    subsd xmm2, xmm1
    movapd xmm1, xmm0
    subsd xmm1, xmm2
    movsd xmm0, qword ptr [rdi]
    subsd xmm0, xmm1
    movq rax, xmm0
    ret
3:  test r10d, r10d
    jns 4f
    LDK xmm1, lm_one                # x < -0.5: z = (1.0+x)*0.5
    addsd xmm1, xmm0
    mulsd xmm1, qword ptr [rip + lm_half]
    movapd xmm8, xmm1               # z
    sqrtsd xmm9, xmm8               # s
    LTR_R xmm8, xmm10
    mulsd xmm10, xmm9               # w = R(z)*s-pio2_lo
    subsd xmm10, qword ptr [rdi + 8]
    movapd xmm1, xmm9               # 2*(pio2_hi - (s+w))
    addsd xmm1, xmm10
    movsd xmm0, qword ptr [rdi]
    subsd xmm0, xmm1
    addsd xmm0, xmm0
    movq rax, xmm0
    ret
4:  LDK xmm1, lm_one                # x > 0.5: z = (1.0-x)*0.5
    subsd xmm1, xmm0
    mulsd xmm1, qword ptr [rip + lm_half]
    movapd xmm8, xmm1               # z
    sqrtsd xmm9, xmm8               # s
    movq rcx, xmm9                  # df
    shr rcx, 32
    shl rcx, 32
    movq xmm11, rcx
    movapd xmm1, xmm11              # c = (z-df*df)/(s+df)
    mulsd xmm1, xmm11
    movapd xmm2, xmm8
    subsd xmm2, xmm1
    movapd xmm3, xmm9
    addsd xmm3, xmm11
    divsd xmm2, xmm3
    movapd xmm12, xmm2
    LTR_R xmm8, xmm10
    mulsd xmm10, xmm9               # w = R(z)*s+c
    addsd xmm10, xmm12
    movapd xmm0, xmm11              # 2*(df+w)
    addsd xmm0, xmm10
    addsd xmm0, xmm0
    movq rax, xmm0
    ret

# bits _m_atan(x): r10d sign, r11d ix, ecx id
FN _m_atan
    mov rax, rdi
    LA rdi, _lm_atan_c
    mov r11, rax
    shr r11, 32
    mov r10d, r11d
    shr r10d, 31                    # sign
    and r11d, 0x7fffffff            # ix
    movq xmm0, rax
    cmp r11d, 0x44100000
    jb 1f
    lea rcx, [rax + rax]            # |x| >= 2^66: NaN is returned as is
    mov rdx, 0xffe0000000000000
    cmp rcx, rdx
    ja 9f
    movsd xmm0, qword ptr [rdi + 24] # atanhi[3] + 0x1p-120
    addsd xmm0, qword ptr [rip + lm_tiny120]
    jmp 8f
1:  cmp r11d, 0x3fdc0000
    jae 2f
    cmp r11d, 0x3e400000            # |x| < 0.4375
    jb 9f                           # |x| < 2^-27: x
    mov ecx, -1
    jmp 5f
2:  FABS xmm0
    cmp r11d, 0x3ff30000
    jae 3f
    cmp r11d, 0x3fe60000
    jae 21f
    xor ecx, ecx                    # (2.0*x-1.0)/(2.0+x)
    LDK xmm1, lm_two
    mulsd xmm1, xmm0
    subsd xmm1, qword ptr [rip + lm_one]
    LDK xmm2, lm_two
    addsd xmm2, xmm0
    divsd xmm1, xmm2
    movapd xmm0, xmm1
    jmp 5f
21: mov ecx, 1                      # (x-1.0)/(x+1.0)
    LDK xmm2, lm_one
    movapd xmm1, xmm0
    subsd xmm1, xmm2
    addsd xmm2, xmm0
    divsd xmm1, xmm2
    movapd xmm0, xmm1
    jmp 5f
3:  cmp r11d, 0x40038000
    jae 31f
    mov ecx, 2                      # (x-1.5)/(1.0+1.5*x)
    LDK xmm2, lm_1_5
    movapd xmm1, xmm0
    subsd xmm1, xmm2
    mulsd xmm2, xmm0
    LDK xmm3, lm_one
    addsd xmm3, xmm2
    divsd xmm1, xmm3
    movapd xmm0, xmm1
    jmp 5f
31: mov ecx, 3                      # -1.0/x
    LDK xmm1, lm_m_one
    divsd xmm1, xmm0
    movapd xmm0, xmm1
5:  movapd xmm1, xmm0               # z
    mulsd xmm1, xmm0
    movapd xmm2, xmm1               # w
    mulsd xmm2, xmm1
    movapd xmm3, xmm2               # s1 = z*(aT0+w*(aT2+w*(aT4+w*(aT6+w*(aT8+w*aT10)))))
    mulsd xmm3, qword ptr [rdi + 144]
    addsd xmm3, qword ptr [rdi + 128]
    mulsd xmm3, xmm2
    addsd xmm3, qword ptr [rdi + 112]
    mulsd xmm3, xmm2
    addsd xmm3, qword ptr [rdi + 96]
    mulsd xmm3, xmm2
    addsd xmm3, qword ptr [rdi + 80]
    mulsd xmm3, xmm2
    addsd xmm3, qword ptr [rdi + 64]
    mulsd xmm3, xmm1
    movapd xmm4, xmm2               # s2 = w*(aT1+w*(aT3+w*(aT5+w*(aT7+w*aT9))))
    mulsd xmm4, qword ptr [rdi + 136]
    addsd xmm4, qword ptr [rdi + 120]
    mulsd xmm4, xmm2
    addsd xmm4, qword ptr [rdi + 104]
    mulsd xmm4, xmm2
    addsd xmm4, qword ptr [rdi + 88]
    mulsd xmm4, xmm2
    addsd xmm4, qword ptr [rdi + 72]
    mulsd xmm4, xmm2
    addsd xmm3, xmm4                # s1+s2
    mulsd xmm3, xmm0
    test ecx, ecx
    jns 6f
    subsd xmm0, xmm3                # x - x*(s1+s2)
    movq rax, xmm0
    ret
6:  subsd xmm3, qword ptr [rdi + rcx * 8 + 32] # atanhi[id] - (x*(s1+s2) - atanlo[id] - x)
    subsd xmm3, xmm0
    movsd xmm0, qword ptr [rdi + rcx * 8]
    subsd xmm0, xmm3
8:  test r10d, r10d
    jz 81f
    FNEG xmm0
81: movq rax, xmm0
9:  ret

# bits _m_atan2(y, x): ebx m; r10d ix (lx = esi), r11d iy (ly = edi)
FN _m_atan2
    lea rcx, [rdi + rdi]            # a NaN: y + x (y if it is a NaN, else x)
    lea rdx, [rsi + rsi]
    mov rax, 0xffe0000000000000
    cmp rcx, rax
    ja 1f
    cmp rdx, rax
    jbe 3f
1:  movq xmm0, rdi
    movq xmm1, rsi
    addsd xmm0, xmm1
    movq rax, xmm0
    ret
3:  ENTER 16
    mov r10, rsi
    shr r10, 32                     # ix
    mov r11, rdi
    shr r11, 32                     # iy
    lea ecx, [r10 - 0x3ff00000]
    or ecx, esi
    jnz 4f
    call _m_atan                    # x = 1.0: atan(y)
    LEAVE
4:  mov ebx, r11d                   # m = 2*sign(x)+sign(y)
    shr ebx, 31
    mov ecx, r10d
    shr ecx, 30
    and ecx, 2
    or ebx, ecx
    and r10d, 0x7fffffff
    and r11d, 0x7fffffff
    LA rax, _lm_atan2_c
    movsd xmm6, qword ptr [rax]     # pi
    mov ecx, r11d
    or ecx, edi
    jnz 5f
    cmp ebx, 2                      # y = 0: y, y, pi, -pi
    jb 99f
    movapd xmm0, xmm6
    je 98f
    FNEG xmm0
    jmp 98f
5:  mov ecx, r10d
    or ecx, esi
    jnz 6f
51: movapd xmm0, xmm6               # +-pi/2
    mulsd xmm0, qword ptr [rip + lm_half]
    test ebx, 1
    jz 98f
    FNEG xmm0
    jmp 98f
6:  cmp r10d, 0x7ff00000
    jne 7f
    cmp r11d, 0x7ff00000            # x = +-inf
    jne 65f
    movapd xmm0, xmm6               # +-pi/4, +-3*pi/4
    mulsd xmm0, qword ptr [rip + lm_quarter]
    test ebx, 2
    jz 62f
    movapd xmm0, xmm6
    mulsd xmm0, qword ptr [rip + lm_three]
    mulsd xmm0, qword ptr [rip + lm_quarter]
62: test ebx, 1
    jz 98f
    FNEG xmm0
    jmp 98f
65: xorpd xmm0, xmm0                # +-0, +-pi
    test ebx, 2
    jz 66f
    movapd xmm0, xmm6
66: test ebx, 1
    jz 98f
    FNEG xmm0
    jmp 98f
7:  lea ecx, [r10 + (64 << 20)]
    cmp ecx, r11d
    jb 51b                          # |y/x| > 2^64
    cmp r11d, 0x7ff00000
    je 51b                          # y = +-inf
    test ebx, 2
    jz 73f
    lea ecx, [r11 + (64 << 20)]
    cmp ecx, r10d
    jae 73f
    xorpd xmm0, xmm0                # |y/x| < 2^-64, x < 0: z = 0
    jmp 74f
73: movq xmm0, rdi                  # z = atan(|y/x|)
    movq xmm1, rsi
    divsd xmm0, xmm1
    FABS xmm0
    movq rdi, xmm0
    call _m_atan
    movq xmm0, rax
74: LA rax, _lm_atan2_c
    movsd xmm6, qword ptr [rax]     # pi
    movsd xmm7, qword ptr [rax + 8] # pi_lo
    cmp ebx, 1
    jb 98f
    je 75f
    movapd xmm1, xmm0
    subsd xmm1, xmm7
    cmp ebx, 2
    jne 76f
    subsd xmm6, xmm1                # pi - (z-pi_lo)
    movapd xmm0, xmm6
    jmp 98f
75: FNEG xmm0
    jmp 98f
76: subsd xmm1, xmm6                # (z-pi_lo) - pi
    movapd xmm0, xmm1
98: movq rax, xmm0
    LEAVE
99: mov rax, rdi
    LEAVE
