# ============================================================================
#  Float — IEEE-754 binary64 with PHP 8.5 semantics (x86-64).
#  x86-64 port of Float.arm64.s; contract: framework/View/ENGINE.md ("Floats").
#
#  A double travels as its raw bits in a general register (V_FLOAT a = bits).
#  The xmm registers are scratch only and never live across a call to code
#  outside this file (SysV: no xmm register survives a call). The leaf
#  helpers fl_trunc / fl_floor / fl_ceil / fl_isint document what they touch.
#
#  Everything is exact, on big integers with 32-bit limbs:
#    _flt_dtoa    the exact decimal expansion of the double, then rounded
#                 half-even on the exact value (zend_dtoa modes 2 and 3), or
#                 the shortest digits inside the rounding interval, nearest
#                 to the value (mode 0, serialize_precision = -1);
#    _flt_strtod  correctly rounded (half-even) decimal -> double, the
#                 zend_strtod grammar (no hex);
#    _flt_pow     musl's pow() (Libm.x86_64.s), as PHP links it.
#  Not reentrant: the big integers and digit buffers are static.
#
#  Internal helpers keep the arm64 argument order (rdi, rsi, rdx, rcx) and
#  return in rax, rdx, rcx; leaf helpers only touch caller-saved registers.
# ============================================================================
.include "laravel.inc"

.equ BIG_CAP,  400                  # u32 limbs (12800 bits)
.equ BIG_SIZE, 8 + 4 * BIG_CAP      # [count u64][limbs]
.equ FW,       864                  # aligned width of the shortest search
.equ DBUF,     880                  # digit buffers
.equ MAXD,     800                  # significant digits _flt_strtod keeps
.equ PADBUF,   720                  # conv_fp digits (318 + 309 + slack)

# eax = byte at rbx[r13], or 0 past r12 (the strtod / scan cursor)
.macro CH
    xor eax, eax
    cmp r13, r12
    jae Lch\@
    movzx eax, byte ptr [rbx + r13]
Lch\@:
.endm


SECTION_CONST
.p2align 3
fl_p10dbl:                          # 1e0 .. 1e22, exact
    .quad 0x3ff0000000000000, 0x4024000000000000, 0x4059000000000000
    .quad 0x408f400000000000, 0x40c3880000000000, 0x40f86a0000000000
    .quad 0x412e848000000000, 0x416312d000000000, 0x4197d78400000000
    .quad 0x41cdcd6500000000, 0x4202a05f20000000, 0x42374876e8000000
    .quad 0x426d1a94a2000000, 0x42a2309ce5400000, 0x42d6bcc41e900000
    .quad 0x430c6bf526340000, 0x4341c37937e08000, 0x4376345785d8a000
    .quad 0x43abc16d674ec800, 0x43e158e460913d00, 0x4415af1d78b58c40
    .quad 0x444b1ae4d6e2ef50, 0x4480f0cf064dd592
fl_pow5tab:                         # 5^0 .. 5^27
    .quad 1, 5, 25, 125, 625, 3125, 15625, 78125, 390625, 1953125
    .quad 9765625, 48828125, 244140625, 1220703125, 6103515625
    .quad 30517578125, 152587890625, 762939453125, 3814697265625
    .quad 19073486328125, 95367431640625, 476837158203125
    .quad 2384185791015625, 11920928955078125, 59604644775390625
    .quad 298023223876953125, 1490116119384765625, 7450580596923828125
fl_pow10tab:                        # 10^0 .. 10^19
    .quad 1, 10, 100, 1000, 10000, 100000, 1000000, 10000000, 100000000
    .quad 1000000000, 10000000000, 100000000000, 1000000000000
    .quad 10000000000000, 100000000000000, 1000000000000000
    .quad 10000000000000000, 100000000000000000, 1000000000000000000
    .quad 0x8AC7230489E80000
fl_d_one:   .quad 0x3ff0000000000000    # 1.0
fl_d_half:  .quad 0x3fe0000000000000    # 0.5
fl_d_1e16:  .quad 0x4341c37937e08000    # 1e16
fl_longmin: .ascii "9223372036854775808"
fl_one:     .ascii "1"
fl_inf:     .ascii "-INF"
fl_nan:     .ascii "NAN"

SECTION_TEXT
.p2align 4

# ============================================================================
#  Big integers: [count][u32 limbs, little-endian], always trimmed
# ============================================================================

# void fb_set(B, v) — leaf
fb_set:
    mov dword ptr [rdi + 8], esi
    mov rax, rsi
    shr rax, 32
    mov dword ptr [rdi + 12], eax
    mov ecx, 2
    test rax, rax
    jnz 1f
    xor ecx, ecx
    test rsi, rsi
    setne cl
1:  mov qword ptr [rdi], rcx
    ret

# u64 fb_low64(B) — leaf; the value of a big integer below 2^64
fb_low64:
    mov rcx, qword ptr [rdi]
    xor eax, eax
    test rcx, rcx
    jz 2f
    mov eax, dword ptr [rdi + 8]
    cmp rcx, 1
    je 2f
    mov edx, dword ptr [rdi + 12]
    shl rdx, 32
    or rax, rdx
2:  ret

# void fb_copy(dst, src) — leaf
fb_copy:
    mov rcx, qword ptr [rsi]
    mov qword ptr [rdi], rcx
    xor edx, edx
1:  cmp rdx, rcx
    jae 2f
    mov eax, dword ptr [rsi + 8 + rdx * 4]
    mov dword ptr [rdi + 8 + rdx * 4], eax
    inc rdx
    jmp 1b
2:  ret

# void fb_trim(B) — leaf; drop zero top limbs
fb_trim:
    mov rcx, qword ptr [rdi]
1:  test rcx, rcx
    jz 2f
    cmp dword ptr [rdi + 4 + rcx * 4], 0    # limb rcx - 1
    jne 2f
    dec rcx
    jmp 1b
2:  mov qword ptr [rdi], rcx
    ret

# void fb_muladd(B, m, a) — leaf; B = B * m + a (m != 0 unless B = 0)
fb_muladd:
    mov r8, qword ptr [rdi]
    mov r9, rdx                     # carry
    xor r10d, r10d
1:  cmp r10, r8
    jae 2f
    mov eax, dword ptr [rdi + 8 + r10 * 4]
    mul rsi
    add rax, r9
    adc rdx, 0
    mov dword ptr [rdi + 8 + r10 * 4], eax
    shrd rax, rdx, 32               # (hi:lo) >> 32
    mov r9, rax
    inc r10
    jmp 1b
2:  test r9, r9
    jz 3f
    mov dword ptr [rdi + 8 + r10 * 4], r9d
    inc r10
    shr r9, 32
    jmp 2b
3:  mov qword ptr [rdi], r10
    ret

# int fb_bitlen(B) — leaf
fb_bitlen:
    mov rcx, qword ptr [rdi]
    test rcx, rcx
    jz 1f
    mov edx, dword ptr [rdi + 4 + rcx * 4]
    bsr edx, edx
    jnz 2f
    mov rdx, -1                     # a zero top limb: clz = 32
2:  shl rcx, 5
    lea rax, [rcx + rdx - 31]
    ret
1:  xor eax, eax
    ret

# void fb_shl(B, s) — leaf; B <<= s bits
fb_shl:
    mov r10, qword ptr [rdi]
    test r10, r10
    jz 9f
    test rsi, rsi
    jz 9f
    mov r11, rsi
    shr r11, 5                      # whole limbs
    mov r8, rsi
    and r8, 31                      # bits
    mov r9d, 32
    sub r9, r8
    mov rdx, r10                    # i = n .. 0
1:  xor eax, eax
    cmp rdx, r10
    jae 2f
    mov eax, dword ptr [rdi + 8 + rdx * 4]
2:  xor esi, esi
    test rdx, rdx
    jz 3f
    mov esi, dword ptr [rdi + 4 + rdx * 4]
3:  mov ecx, r8d
    shl rax, cl
    mov ecx, r9d
    shr rsi, cl                     # a u32 shifted by 32 is 0
    or rax, rsi
    lea rcx, [rdx + r11]
    mov dword ptr [rdi + 8 + rcx * 4], eax
    test rdx, rdx
    jz 4f
    dec rdx
    jmp 1b
4:  xor edx, edx
5:  cmp rdx, r11
    jae 6f
    mov dword ptr [rdi + 8 + rdx * 4], 0
    inc rdx
    jmp 5b
6:  lea r10, [r10 + r11 + 1]
    mov qword ptr [rdi], r10
    jmp fb_trim
9:  ret

# void fb_shr(B, s) — leaf; B >>= s bits (truncating)
fb_shr:
    mov r10, qword ptr [rdi]
    mov r11, rsi
    shr r11, 5
    mov r8, rsi
    and r8, 31
    cmp r11, r10
    jb 1f
    mov qword ptr [rdi], 0
    ret
1:  mov r9d, 32
    sub r9, r8
    sub r10, r11                    # new count
    xor edx, edx
2:  cmp rdx, r10
    jae 4f
    lea rsi, [rdx + r11]
    mov eax, dword ptr [rdi + 8 + rsi * 4]
    inc rsi
    lea rcx, [r10 + r11]
    cmp rsi, rcx
    jae 31f
    mov esi, dword ptr [rdi + 8 + rsi * 4]
    jmp 3f
31: xor esi, esi
3:  mov ecx, r8d
    shr rax, cl
    mov ecx, r9d
    shl rsi, cl                     # for 0 bits: hi << 32 leaves no low bits
    or rax, rsi
    mov dword ptr [rdi + 8 + rdx * 4], eax
    inc rdx
    jmp 2b
4:  mov qword ptr [rdi], r10
    jmp fb_trim

# void fb_shr1(B) — leaf
fb_shr1:
    mov esi, 1
    jmp fb_shr

# int fb_cmp(A, B) — leaf; -1 / 0 / 1
fb_cmp:
    mov rcx, qword ptr [rdi]
    mov rdx, qword ptr [rsi]
    cmp rcx, rdx
    jne 8f
1:  test rcx, rcx
    jz 7f
    dec rcx
    mov eax, dword ptr [rdi + 8 + rcx * 4]
    cmp eax, dword ptr [rsi + 8 + rcx * 4]
    je 1b
8:  mov eax, 1
    ja 9f
    mov rax, -1
9:  ret
7:  xor eax, eax
    ret

# void fb_sub(A, B) — leaf; A -= B (A >= B)
fb_sub:
    mov r8, qword ptr [rdi]
    mov r9, qword ptr [rsi]
    xor ecx, ecx
    xor edx, edx                    # borrow
1:  cmp rcx, r8
    jae 3f
    mov eax, dword ptr [rdi + 8 + rcx * 4]
    xor r10d, r10d
    cmp rcx, r9
    jae 2f
    mov r10d, dword ptr [rsi + 8 + rcx * 4]
2:  sub rax, r10
    sub rax, rdx
    mov rdx, rax
    shr rdx, 63
    mov dword ptr [rdi + 8 + rcx * 4], eax
    inc rcx
    jmp 1b
3:  jmp fb_trim

# u32 fb_divsmall(B, d) — leaf; B /= d, returns the remainder
fb_divsmall:
    mov r8, qword ptr [rdi]
    xor r9d, r9d
    mov r10, r8
1:  test r10, r10
    jz 3f
    dec r10
    mov eax, dword ptr [rdi + 8 + r10 * 4]
    shl r9, 32
    or rax, r9
    xor edx, edx
    div rsi
    mov r9, rdx
    mov dword ptr [rdi + 8 + r10 * 4], eax
    jmp 1b
3:  test r8, r8
    jz 4f
    cmp dword ptr [rdi + 4 + r8 * 4], 0
    jne 4f
    dec r8
    jmp 3b
4:  mov qword ptr [rdi], r8
    mov rax, r9
    ret

# (q, sticky) fb_top64(B, shift) — leaf; bits [shift, shift+64) of B and
# whether any bit below them is set
fb_top64:
    mov r8, qword ptr [rdi]
    mov r9, rsi
    shr r9, 5                       # limb index
    mov r10, rsi
    and r10, 31                     # bits
    xor eax, eax
    xor r11d, r11d
    xor esi, esi
    cmp r9, r8
    jae 1f
    mov eax, dword ptr [rdi + 8 + r9 * 4]
1:  lea rcx, [r9 + 1]
    cmp rcx, r8
    jae 2f
    mov r11d, dword ptr [rdi + 8 + rcx * 4]
2:  lea rcx, [r9 + 2]
    cmp rcx, r8
    jae 3f
    mov esi, dword ptr [rdi + 8 + rcx * 4]
3:  test r10, r10
    jnz 4f
    shl r11, 32
    or rax, r11
    xor edx, edx
    jmp 5f
4:  mov rdx, rax
    mov ecx, r10d
    shr rax, cl
    mov ecx, 32
    sub ecx, r10d
    shl r11, cl
    or rax, r11
    mov ecx, 64
    sub ecx, r10d
    shl rsi, cl
    or rax, rsi
    mov ecx, r10d
    mov r11d, 1
    shl r11, cl
    dec r11
    and rdx, r11
5:  xor ecx, ecx
6:  cmp rcx, r9
    jae 7f
    cmp rcx, r8
    jae 7f
    mov r11d, dword ptr [rdi + 8 + rcx * 4]
    or rdx, r11
    inc rcx
    jmp 6b
7:  test rdx, rdx
    setne dl
    movzx edx, dl
    ret

# void fb_mulpow5(B, n) — B *= 5^n
fb_mulpow5:
    ENTER
    mov rbx, rdi
    mov r12, rsi
1:  cmp r12, 27
    jb 2f
    mov rdi, rbx
    mov rsi, 7450580596923828125
    xor edx, edx
    call fb_muladd
    sub r12, 27
    jmp 1b
2:  test r12, r12
    jz 3f
    LA rax, fl_pow5tab
    mov rsi, qword ptr [rax + r12 * 8]
    mov rdi, rbx
    xor edx, edx
    call fb_muladd
3:  LEAVE

# count fb_to_dec_right(B, end) — the decimal digits of B written backwards
# from end, in whole groups of nine (so with leading zeros); B is destroyed
fb_to_dec_right:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    xor r13d, r13d
1:  cmp qword ptr [rbx], 0
    je 9f
    mov rdi, rbx
    mov esi, 1000000000
    call fb_divsmall
    mov r8d, 9
    mov r9d, 10
2:  xor edx, edx
    div r9
    add edx, 48
    dec r12
    mov byte ptr [r12], dl
    dec r8
    jnz 2b
    add r13, 9
    jmp 1b
9:  mov rax, r13
    LEAVE

# (q, sticky) fl_divq() — _fl_b0 / _fl_b1 when the quotient is below 2^64;
# the remainder is left in _fl_b0 (uses _fl_b2)
fl_divq:
    ENTER
    TLA rdi, T_fl_b2
    TLA rsi, T_fl_b1
    call fb_copy
    TLA rdi, T_fl_b2
    mov esi, 63
    call fb_shl
    xor ebx, ebx
    mov r12d, 63
1:  TLA rdi, T_fl_b0
    TLA rsi, T_fl_b2
    call fb_cmp
    test rax, rax
    js 2f
    TLA rdi, T_fl_b0
    TLA rsi, T_fl_b2
    call fb_sub
    mov ecx, r12d
    mov eax, 1
    shl rax, cl
    or rbx, rax
2:  test r12, r12
    jz 3f
    TLA rdi, T_fl_b2
    call fb_shr1
    dec r12
    jmp 1b
3:  xor edx, edx
    cmp qword ptr fs:[T_fl_b0], 0
    setne dl
    mov rax, rbx
    LEAVE

# (q, sticky, s) fl_div_norm() — q = floor(_fl_b0 * 2^s / _fl_b1) in
# (2^62, 2^64), sticky = remainder != 0
fl_div_norm:
    ENTER
    TLA rdi, T_fl_b1
    call fb_bitlen
    mov rbx, rax
    TLA rdi, T_fl_b0
    call fb_bitlen
    mov r13, rbx
    sub r13, rax
    add r13, 63                     # s
    cmp r13, 0
    jle 1f
    TLA rdi, T_fl_b0
    mov rsi, r13
    call fb_shl
    jmp 2f
1:  je 2f
    TLA rdi, T_fl_b1
    mov rsi, r13
    neg rsi
    call fb_shl
2:  call fl_divq
    mov rcx, r13
    LEAVE

# bits fl_assemble(q, sticky, e2) — leaf; the double nearest q * 2^e2
# (+ a sticky fraction below q), half-even; q != 0 or the result is 0
fl_assemble:
    test rdi, rdi
    jz 90f
    xor eax, eax
    test rsi, rsi
    setne al
    mov rsi, rax
    bsr rcx, rdi
    xor ecx, 63                     # clz
    shl rdi, cl
    sub rdx, rcx
    lea r8, [rdx + 63]              # unbiased exponent
    cmp r8, 1023
    jg 80f
    cmp r8, -1022
    jl 20f
    mov r9, rdi
    shr r9, 11                      # 53-bit mantissa
    mov r10, rdi
    and r10, 0x7ff
    xor r11d, r11d
    cmp r10, 0x400
    jb 10f
    ja 11f
    test r9, 1
    jnz 11f
    test rsi, rsi
    jz 10f
11: mov r11d, 1
10: lea rax, [r8 + 1022]
    shl rax, 52
    add rax, r9                     # the hidden bit carries into the exponent
    add rax, r11
    ret
20: mov rcx, -1074                  # subnormal: shift right by sh
    sub rcx, rdx
    cmp rcx, 64
    jg 90f
    jl 21f
    lea r8, [rdi + rdi]             # sh = 64: only the round bit is left
    or r8, rsi
    xor eax, eax
    test r8, r8
    setne al
    ret
21: mov r9, rdi
    shr r9, cl
    mov r10d, 1
    shl r10, cl
    dec r10
    and r10, rdi
    dec ecx
    mov r11d, 1
    shl r11, cl                     # half
    xor eax, eax
    cmp r10, r11
    jb 22f
    ja 23f
    test r9, 1
    jnz 23f
    test rsi, rsi
    jz 22f
23: mov eax, 1
22: add rax, r9
    ret
80: mov rax, 0x7ff0000000000000
    ret
90: xor eax, eax
    ret

# bits fl_dec_to_bits(digits, nd, dexp, sticky) — the double nearest
# D * 10^dexp (D = the nd digits, no leading zero; sticky: more nonzero digits
# were dropped after them); positive
#   rbx digits, r12 nd, r13 dexp, r14 sticky, r15 i, [rsp] chunk length
fl_dec_to_bits:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    test r12, r12
    jz 90f
    lea rax, [r12 + r13]
    cmp rax, 310
    jg 80f
    cmp rax, -324
    jl 90f
    TLA rdi, T_fl_b0
    xor esi, esi
    call fb_set
    xor r15d, r15d
1:  cmp r15, r12
    jae 3f
    mov rax, r12
    sub rax, r15
    cmp rax, 9
    jb 11f
    mov eax, 9
11: mov qword ptr [rsp], rax
    xor edx, edx
    xor ecx, ecx
2:  cmp rcx, rax
    jae 21f
    lea r8, [r15 + rcx]
    movzx r9d, byte ptr [rbx + r8]
    sub r9, 48
    imul rdx, rdx, 10
    add rdx, r9
    inc rcx
    jmp 2b
21: LA r8, fl_pow10tab
    mov rsi, qword ptr [r8 + rax * 8]
    TLA rdi, T_fl_b0
    call fb_muladd
    add r15, qword ptr [rsp]
    jmp 1b
3:  test r13, r13
    js 5f
    TLA rdi, T_fl_b0                  # dexp >= 0: an integer
    mov rsi, r13
    call fb_mulpow5
    TLA rdi, T_fl_b0
    call fb_bitlen
    cmp rax, 64
    ja 4f
    TLA rdi, T_fl_b0
    call fb_low64
    mov rdi, rax
    mov rsi, r14
    mov rdx, r13
    call fl_assemble
    LEAVE
4:  lea r15, [rax - 64]
    TLA rdi, T_fl_b0
    mov rsi, r15
    call fb_top64
    mov rdi, rax
    mov rsi, rdx
    or rsi, r14
    lea rdx, [r13 + r15]
    call fl_assemble
    LEAVE
5:  TLA rdi, T_fl_b1                  # dexp < 0: D / 5^-dexp
    mov esi, 1
    call fb_set
    TLA rdi, T_fl_b1
    mov rsi, r13
    neg rsi
    call fb_mulpow5
    call fl_div_norm
    mov rdi, rax
    mov rsi, rdx
    or rsi, r14
    mov rdx, r13
    sub rdx, rcx
    call fl_assemble
    LEAVE
80: mov rax, 0x7ff0000000000000
    LEAVE
90: xor eax, eax
    LEAVE

# ============================================================================
#  Decimal -> double
# ============================================================================

# (bits, consumed) _flt_strtod(ptr, len) — zend_strtod: [ws][+-]digits[.digits]
# [(e|E)[+-]digits]; consumed = 0 when there is no number (value 0)
#   rbx ptr, r12 len, r13 cursor, r14 sign, r15 digits kept; until the one
#   call at the end: r8 decimal exponent, r9 saw a digit, r10 sticky,
#   r11 _fl_sdig
FN _flt_strtod
    ENTER
    mov rbx, rdi
    mov r12, rsi
    xor r13d, r13d
1:  CH                              # whitespace
    cmp eax, 32
    je 2f
    lea ecx, [rax - 9]
    cmp ecx, 4
    ja 3f
    cmp r13, r12
    jae 90f
2:  inc r13
    jmp 1b
3:  xor r14d, r14d                  # sign
    cmp eax, 45
    jne 4f
    mov r14d, 1
    jmp 41f
4:  cmp eax, 43
    jne 5f
41: inc r13
    cmp r13, r12
    jae 90f
5:  xor r15d, r15d                  # digits kept
    xor r8d, r8d                    # decimal exponent
    xor r9d, r9d                    # saw a digit
    xor r10d, r10d                  # sticky
    TLA r11, T_fl_sdig
6:  CH                              # leading zeros
    cmp eax, 48
    jne 7f
    mov r9d, 1
    inc r13
    jmp 6b
7:  lea ecx, [rax - 48]             # integer digits
    cmp ecx, 9
    ja 9f
    mov r9d, 1
    cmp r15, MAXD
    jae 8f
    mov byte ptr [r11 + r15], al
    inc r15
    inc r13
    CH
    jmp 7b
8:  cmp eax, 48
    je 81f
    mov r10d, 1
81: inc r8
    inc r13
    CH
    jmp 7b
9:  cmp eax, 46
    jne 20f
    inc r13
    CH
    test r15, r15
    jnz 12f
11: cmp eax, 48                     # zeros before the first significant digit
    jne 12f
    mov r9d, 1
    dec r8
    inc r13
    CH
    jmp 11b
12: lea ecx, [rax - 48]
    cmp ecx, 9
    ja 20f
    mov r9d, 1
    cmp r15, MAXD
    jae 13f
    mov byte ptr [r11 + r15], al
    inc r15
    dec r8
    jmp 14f
13: cmp eax, 48
    je 14f
    mov r10d, 1
14: inc r13
    CH
    jmp 12b
20: test r9, r9
    jz 90f
    mov ecx, eax                    # exponent
    or ecx, 0x20
    cmp ecx, 101
    jne 30f
    lea rcx, [r13 + 1]
    xor edx, edx
    cmp rcx, r12
    jae 30f
    movzx esi, byte ptr [rbx + rcx]
    cmp esi, 45
    jne 21f
    mov edx, 1
    jmp 22f
21: cmp esi, 43
    jne 23f
22: inc rcx
    cmp rcx, r12
    jae 30f
    movzx esi, byte ptr [rbx + rcx]
23: lea edi, [rsi - 48]
    cmp edi, 9
    ja 30f
    xor eax, eax
24: cmp rcx, r12
    jae 25f
    movzx esi, byte ptr [rbx + rcx]
    lea edi, [rsi - 48]
    cmp edi, 9
    ja 25f
    imul rax, rax, 10
    add rax, rdi
    cmp rax, 19999
    jbe 241f
    mov eax, 19999
241: inc rcx
    jmp 24b
25: mov r13, rcx
    test rdx, rdx
    jz 251f
    neg rax
251: add r8, rax
30: test r15, r15                   # trailing zeros of the kept digits
    jz 32f
    cmp byte ptr [r11 + r15 - 1], 48
    jne 32f
    dec r15
    inc r8
    jmp 30b
32: xor eax, eax
    test r15, r15
    jz 33f
    mov rdi, r11
    mov rsi, r15
    mov rdx, r8
    mov rcx, r10
    call fl_dec_to_bits
33: shl r14, 63
    or rax, r14
    mov rdx, r13
    LEAVE
90: xor eax, eax
    xor edx, edx
    LEAVE

# bits _flt_pow10(n) — the double nearest 10^n (n >= 0)
FN _flt_pow10
    sub rsp, 8
    mov rdx, rdi
    LA rdi, fl_one
    mov esi, 1
    xor ecx, ecx
    call fl_dec_to_bits
    add rsp, 8
    ret

# (type, value, info) _num_scan(ptr, len, allow_errors) — PHP's
# is_numeric_string_ex: type 0 (not numeric), V_INT (value = int) or V_FLOAT
# (value = bits). info: bit 0 = trailing data was allowed ("12abc", only with
# allow_errors), bit 1 / bit 2 = an integer string overflowed up / down.
# Whitespace " \t\n\r\v\f" is allowed before and after.
#   rbx ptr, r12 len, r13 cursor, r14 start (after whitespace), r15 info,
#   [rsp] negative, [rsp+8] allow errors; r8 digits, r9 value, r10 type
FN _num_scan
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov qword ptr [rsp + 8], rdx    # allow errors
    xor r13d, r13d
    test r12, r12
    jz 90f
    movzx eax, byte ptr [rbx]
    cmp eax, 57                     # first byte > '9': not numeric
    ja 90f
1:  CH
    cmp eax, 32
    je 2f
    lea ecx, [rax - 9]
    cmp ecx, 4
    ja 3f
    cmp r13, r12
    jae 90f
2:  inc r13
    jmp 1b
3:  mov r14, r13                    # str (after whitespace)
    mov qword ptr [rsp], 0          # negative
    cmp eax, 45
    jne 4f
    mov qword ptr [rsp], 1
    inc r13
    jmp 5f
4:  cmp eax, 43
    jne 5f
    inc r13
5:  xor r15d, r15d                  # info
    CH
    lea ecx, [rax - 48]
    cmp ecx, 9
    ja 20f
6:  cmp eax, 48                     # leading zeros
    jne 7f
    inc r13
    CH
    jmp 6b
7:  xor r8d, r8d                    # digits
    xor r9d, r9d                    # value (wraps)
8:  cmp r8, 20
    jae 15f
    CH
    lea ecx, [rax - 48]
    cmp ecx, 9
    ja 9f
    imul r9, r9, 10
    add r9, rcx
    inc r8
    inc r13
    jmp 8b
9:  cmp eax, 46                     # '.'
    je 30f
    mov ecx, eax
    or ecx, 0x20
    cmp ecx, 101                    # e / E
    jne 40f
    lea rcx, [r13 + 1]
    cmp rcx, r12
    jae 40f
    movzx edx, byte ptr [rbx + rcx]
    cmp edx, 45
    je 10f
    cmp edx, 43
    jne 11f
10: mov r13, rcx                    # ptr = e++ (the sign)
    inc rcx
    cmp rcx, r12
    jae 40f
    movzx edx, byte ptr [rbx + rcx]
11: sub edx, 48
    cmp edx, 9
    jbe 30f
    jmp 40f
15: mov r15d, 2                     # 20+ digits: overflow
    cmp qword ptr [rsp], 0
    je 30f
    mov r15d, 4
    jmp 30f
20: cmp eax, 46                     # ".5"
    jne 90f
    lea rcx, [r13 + 1]
    cmp rcx, r12
    jae 90f
    movzx edx, byte ptr [rbx + rcx]
    sub edx, 48
    cmp edx, 9
    ja 90f
30: lea rdi, [rbx + r14]            # a double
    mov rsi, r12
    sub rsi, r14
    call _flt_strtod
    mov r9, rax
    lea r13, [r14 + rdx]
    mov r10d, V_FLOAT
    jmp 50f
40: mov r10d, V_INT
50: cmp r13, r12                    # trailing data
    je 55f
    mov rcx, r13
51: cmp rcx, r12
    jae 55f
    movzx edx, byte ptr [rbx + rcx]
    cmp edx, 32
    je 52f
    lea esi, [rdx - 9]
    cmp esi, 4
    ja 53f
52: inc rcx
    jmp 51b
53: cmp qword ptr [rsp + 8], 0
    je 90f
    or r15, 1
55: cmp r10, V_INT
    jne 60f
    cmp r8, 19
    jne 58f
    lea rcx, [rbx + r13 - 19]       # strcmp(&ptr[-19], "9223372036854775808")
    LA rsi, fl_longmin
    xor edx, edx
56: cmp rdx, 19
    jae 57f
    movzx edi, byte ptr [rcx + rdx]
    movzx r11d, byte ptr [rsi + rdx]
    inc rdx
    cmp edi, r11d
    je 56b
    jb 58f                          # below: fits
    jmp 59f
57: cmp r13, r12                    # all 19 equal: more bytes after compare greater
    jne 59f
    cmp qword ptr [rsp], 0          # "-9223372036854775808" fits
    jne 58f
59: lea rdi, [rbx + r14]
    mov rsi, r12
    sub rsi, r14
    call _flt_strtod
    mov r9, rax
    mov r10d, V_FLOAT
    mov eax, 2
    cmp qword ptr [rsp], 0
    je 591f
    mov eax, 4
591: or r15, rax
    jmp 60f
58: cmp qword ptr [rsp], 0
    je 60f
    neg r9
60: mov rax, r10
    mov rdx, r9
    mov rcx, r15
    LEAVE
90: xor eax, eax
    xor edx, edx
    xor ecx, ecx
    LEAVE

# ============================================================================
#  Double -> decimal digits
# ============================================================================

# leaf helpers on digit strings
# void fl_fill0(p) — FW '0' bytes
fl_fill0:
    mov rax, 0x3030303030303030
    mov ecx, FW / 8
1:  mov qword ptr [rdi], rax
    add rdi, 8
    dec rcx
    jnz 1b
    ret

# -1/0/1 fl_memcmp(a, b, n)
fl_memcmp:
    xor ecx, ecx
1:  cmp rcx, rdx
    jae 2f
    movzx eax, byte ptr [rdi + rcx]
    movzx r8d, byte ptr [rsi + rcx]
    inc rcx
    cmp eax, r8d
    je 1b
    mov eax, 1
    ja 3f
    mov rax, -1
3:  ret
2:  xor eax, eax
    ret

# bool fl_allzero(p, n) — every byte is '0'
fl_allzero:
1:  test rsi, rsi
    jz 2f
    movzx eax, byte ptr [rdi]
    inc rdi
    dec rsi
    cmp eax, 48
    je 1b
    xor eax, eax
    ret
2:  mov eax, 1
    ret

# (m, e) fl_split(bits) — leaf; |value| = m * 2^e
fl_split:
    mov rcx, rdi
    shr rcx, 52
    and ecx, 0x7ff
    mov rax, 0xfffffffffffff
    and rax, rdi
    test rcx, rcx
    jz 1f
    bts rax, 52
    lea rdx, [rcx - 1075]
    ret
1:  mov rdx, -1074
    ret

# (ptr, nd, decpt) fl_exact(bits) — every digit of |value| (nonzero, finite):
# value = 0.d1d2...dnd * 10^decpt, no leading or trailing zeros
#   rbx e, r12 scale, r13 _fl_dig
fl_exact:
    ENTER
    call fl_split
    mov rbx, rdx
    TLA rdi, T_fl_b0
    mov rsi, rax
    call fb_set
    test rbx, rbx
    js 1f
    TLA rdi, T_fl_b0
    mov rsi, rbx
    call fb_shl
    xor r12d, r12d                  # scale
    jmp 2f
1:  TLA rdi, T_fl_b0
    mov rsi, rbx
    neg rsi
    call fb_mulpow5
    mov r12, rbx
    neg r12
2:  TLA r13, T_fl_dig
    lea rsi, [r13 + DBUF]
    TLA rdi, T_fl_b0
    call fb_to_dec_right
    lea rcx, [r13 + DBUF]
    sub rcx, rax                    # ptr
    mov rdx, rax                    # count
3:  cmp byte ptr [rcx], 48
    jne 4f
    inc rcx
    dec rdx
    jmp 3b
4:  mov r8, rdx
    sub r8, r12                     # decpt
5:  cmp byte ptr [rcx + rdx - 1], 48
    jne 6f
    dec rdx
    jmp 5b
6:  mov rax, rcx
    mov rcx, r8
    LEAVE

# (ptr, nd, decpt) fl_round_digits(ptr, nd, decpt, p) — leaf; keep p >= 1
# digits, rounding half-even on the exact digits; trailing zeros stripped
fl_round_digits:
    cmp rcx, rsi
    jae 9f
    movzx eax, byte ptr [rdi + rcx]
    xor r8d, r8d
    cmp eax, 53
    jb 2f
    ja 1f
    lea r9, [rcx + 1]
    cmp rsi, r9
    ja 1f                           # more digits after the 5
    movzx eax, byte ptr [rdi + rcx - 1]
    test eax, 1
    jz 2f                           # even last digit stays
1:  mov r8d, 1
2:  mov rsi, rcx
    test r8, r8
    jz 5f
    lea r9, [rcx - 1]
3:  test r9, r9
    js 4f
    movzx eax, byte ptr [rdi + r9]
    cmp eax, 57
    jne 31f
    mov byte ptr [rdi + r9], 48
    dec r9
    jmp 3b
31: inc eax
    mov byte ptr [rdi + r9], al
    jmp 5f
4:  mov byte ptr [rdi], 49          # 99..9 -> 1, one place up
    mov esi, 1
    inc rdx
    jmp 9f
5:  test rsi, rsi
    jz 9f
    cmp byte ptr [rdi + rsi - 1], 48
    jne 9f
    dec rsi
    jmp 5b
9:  mov rax, rdi
    mov rcx, rdx
    mov rdx, rsi
    ret

# (ptr, nd, decpt) fl_shortest(bits) — the shortest digits that read back as
# the same double (|value| nonzero, finite), nearest to it, ties to even
#   rbx m, then "lo" (truncation inside), then the digit count; r12 "hi"
#   (truncation + 1 inside), then decpt; r13 even (bounds included);
#   r14 decimal scale; r15 p (digits kept); [rsp] asymmetric, [rsp+8] f
fl_shortest:
    ENTER 16
    mov r12, rdi
    call fl_split
    mov rbx, rax                    # m
    lea r8, [rdx - 2]
    mov qword ptr [rsp + 8], r8     # f
    mov rcx, r12
    shr rcx, 52
    and ecx, 0x7ff
    mov rax, 0xfffffffffffff
    and rax, r12
    xor edx, edx                    # asymmetric interval at a power of two
    test rax, rax
    jnz 0f
    cmp rcx, 1
    jbe 0f
    mov edx, 1
0:  mov qword ptr [rsp], rdx
    mov r13, rbx
    and r13, 1
    xor r13, 1                      # m even: the bounds are included
    TLA rdi, T_fl_b3
    mov esi, 1
    call fb_set
    mov rsi, qword ptr [rsp + 8]
    test rsi, rsi
    js 1f
    TLA rdi, T_fl_b3
    call fb_shl
    xor r14d, r14d                  # decimal scale
    jmp 2f
1:  neg rsi
    mov r14, rsi
    TLA rdi, T_fl_b3
    call fb_mulpow5
2:  TLA rdi, T_fl_b0                  # high bound (4m + 2) * 2^f
    TLA rsi, T_fl_b3
    call fb_copy
    TLA rdi, T_fl_b0
    lea rsi, [rbx * 4 + 2]
    xor edx, edx
    call fb_muladd
    TLA rdi, T_fl_b1                  # value 4m * 2^f
    TLA rsi, T_fl_b3
    call fb_copy
    TLA rdi, T_fl_b1
    lea rsi, [rbx * 4]
    xor edx, edx
    call fb_muladd
    TLA rdi, T_fl_b2                  # low bound (4m - 2 or 4m - 1) * 2^f
    TLA rsi, T_fl_b3
    call fb_copy
    TLA rdi, T_fl_b2
    lea rsi, [rbx * 4 - 2]
    add rsi, qword ptr [rsp]
    xor edx, edx
    call fb_muladd
    TLA rdi, T_fl_dH
    call fl_fill0
    TLA rdi, T_fl_dV
    call fl_fill0
    TLA rdi, T_fl_dL
    call fl_fill0
    TLA rdi, T_fl_b0
    TLA rsi, T_fl_dH+FW
    call fb_to_dec_right
    TLA rdi, T_fl_b1
    TLA rsi, T_fl_dV+FW
    call fb_to_dec_right
    TLA rdi, T_fl_b2
    TLA rsi, T_fl_dL+FW
    call fb_to_dec_right
    TLA rcx, T_fl_dH
    xor r15d, r15d
3:  cmp byte ptr [rcx + r15], 48
    jne 4f
    inc r15
    jmp 3b
4:  inc r15                         # p: digits kept
# is the truncation (lo) / truncation + 1 unit (hi) inside the interval?
5:  TLA rdi, T_fl_dV
    TLA rsi, T_fl_dL
    mov rdx, r15
    call fl_memcmp
    mov ebx, 1
    cmp rax, 0
    jg 10f
    mov ebx, 0
    jl 10f
    TLA rdi, T_fl_dL
    add rdi, r15
    mov esi, FW
    sub rsi, r15
    call fl_allzero
    mov rbx, rax
    and rbx, r13
10: TLA rdi, T_fl_dT
    TLA rsi, T_fl_dV
    mov rdx, r15
    call _mem_copy
    TLA rcx, T_fl_dT
    lea rdx, [r15 - 1]
11: test rdx, rdx
    js 13f
    movzx eax, byte ptr [rcx + rdx]
    cmp eax, 57
    jne 12f
    mov byte ptr [rcx + rdx], 48
    dec rdx
    jmp 11b
12: inc eax
    mov byte ptr [rcx + rdx], al
    TLA rdi, T_fl_dT
    TLA rsi, T_fl_dH
    mov rdx, r15
    call fl_memcmp
    mov r12d, 1
    cmp rax, 0
    jl 14f
    mov r12d, 0
    jg 14f
    TLA rdi, T_fl_dH
    add rdi, r15
    mov esi, FW
    sub rsi, r15
    call fl_allzero
    xor rax, 1
    or rax, r13
    mov r12, rax
    jmp 14f
13: xor r12d, r12d
14: mov rax, rbx
    or rax, r12
    jnz 20f
    inc r15
    jmp 5b
20: test r12, r12
    jz 30f
    test rbx, rbx
    jz 31f
    cmp r15, FW                     # both: the nearer, ties to an even digit
    jae 30f
    TLA rcx, T_fl_dV
    movzx eax, byte ptr [rcx + r15]
    cmp eax, 53
    jb 30f
    ja 31f
    TLA rdi, T_fl_dV
    lea rdi, [rdi + r15 + 1]
    mov esi, FW - 1
    sub rsi, r15
    call fl_allzero
    test rax, rax
    jz 31f
    TLA rcx, T_fl_dV
    movzx eax, byte ptr [rcx + r15 - 1]
    test eax, 1
    jnz 31f
30: TLA r8, T_fl_dV
    jmp 32f
31: TLA r8, T_fl_dT
32: xor ecx, ecx
33: cmp byte ptr [r8 + rcx], 48
    jne 34f
    inc rcx
    jmp 33b
34: mov r12d, FW
    sub r12, rcx
    sub r12, r14                    # decpt
    mov rbx, r15
    sub rbx, rcx
    lea rsi, [r8 + rcx]
    mov rdx, rbx
    TLA rdi, T_fl_dig
    call _mem_copy
    TLA rax, T_fl_dig
35: cmp byte ptr [rax + rbx - 1], 48
    jne 36f
    dec rbx
    jmp 35b
36: mov rdx, rbx
    mov rcx, r12
    LEAVE

# (ptr, nd, decpt) _flt_dtoa(bits, mode, ndigits) — zend_dtoa of |value|
# (finite): mode 0 shortest, mode 2 max(1, ndigits) significant digits,
# mode 3 ndigits after the point (nd may be 0: "no digits", decpt = -ndigits).
# value = 0.d1d2... * 10^decpt; 0 is "0" with decpt 1. Digits are static.
FN _flt_dtoa
    ENTER
    mov rbx, rdi
    btr rbx, 63
    mov r12, rsi
    mov r13, rdx
    test rbx, rbx
    jnz 1f
    TLA rax, T_fl_dig
    mov byte ptr [rax], 48
    mov edx, 1
    mov ecx, 1
    LEAVE
1:  test r12, r12
    jnz 2f
    mov rdi, rbx
    call fl_shortest
    LEAVE
2:  mov rdi, rbx
    call fl_exact
    mov rdi, rax                    # (ptr, nd, decpt) as arguments
    mov rsi, rdx
    mov rdx, rcx
    cmp r12, 3
    je 3f
    mov rcx, r13
    cmp rcx, 1
    jge 21f
    mov ecx, 1
21: call fl_round_digits
    LEAVE
3:  mov rcx, rdx                    # p = decpt + ndigits
    add rcx, r13
    js 4f
    jz 5f
    call fl_round_digits
    LEAVE
4:  mov rax, rdi
    xor edx, edx
    mov rcx, r13
    neg rcx
    LEAVE
5:  movzx eax, byte ptr [rdi]       # compare with half a unit
    cmp eax, 53
    ja 6f
    jb 4b
    cmp rsi, 1
    jbe 4b
6:  mov byte ptr [rdi], 49
    lea rcx, [rdx + 1]
    mov rax, rdi
    mov edx, 1
    LEAVE

# ============================================================================
#  Formatting
# ============================================================================

# dst fl_put_uint(dst, n) — leaf; decimal digits
fl_put_uint:
    mov r8d, 1                      # digit count
    mov rax, rsi
    mov r9d, 10
1:  xor edx, edx
    div r9
    test rax, rax
    jz 2f
    inc r8
    jmp 1b
2:  add rdi, r8
    mov r10, rdi
    mov rax, rsi
3:  xor edx, edx
    div r9
    add edx, 48
    dec r10
    mov byte ptr [r10], dl
    dec r8
    jnz 3b
    mov rax, rdi
    ret

# len _flt_gcvt(bits, ndigit, expchar, buf) — zend_gcvt: ndigit >= 0 rounds
# to that many significant digits (mode 2), < 0 is the shortest round trip
# (mode 0, laid out as if ndigit = 17); exponential when the exponent is
# below -4 or not below ndigit: d.ddd<expchar>(+|-)n
#   rbx dst, r12 digits, r13 nd, r14 decpt, r15 ndigit;
#   [rsp] bits, [rsp+8] expchar, [rsp+16] buf
FN _flt_gcvt
    ENTER 32
    mov qword ptr [rsp], rdi
    mov r15, rsi
    mov qword ptr [rsp + 8], rdx
    mov qword ptr [rsp + 16], rcx
    mov rbx, rcx                    # dst
    mov rax, rdi
    shr rax, 52
    and eax, 0x7ff
    cmp eax, 0x7ff
    jne 1f
    mov rax, 0xfffffffffffff
    test rax, rdi
    jnz 2f
    LA rsi, fl_inf
    mov edx, 4
    test rdi, rdi
    js 3f
    inc rsi
    mov edx, 3
    jmp 3f
2:  LA rsi, fl_nan
    mov edx, 3
3:  mov rdi, rbx
    call _mem_copy
    sub rax, qword ptr [rsp + 16]
    LEAVE
1:  mov esi, 2
    test r15, r15
    jns 4f
    xor esi, esi
    mov r15d, 17
4:  mov rdi, qword ptr [rsp]
    mov rdx, r15
    call _flt_dtoa
    mov r12, rax
    mov r13, rdx
    mov r14, rcx
    cmp qword ptr [rsp], 0
    jge 5f
    mov byte ptr [rbx], 45
    inc rbx
5:  cmp r14, r15
    jg 20f
    cmp r14, -3
    jl 20f
    test r14, r14
    js 15f
    xor ecx, ecx                    # standard: decpt >= 0
6:  cmp rcx, r14
    jae 8f
    mov eax, 48
    cmp rcx, r13
    jae 7f
    movzx eax, byte ptr [r12 + rcx]
7:  mov byte ptr [rbx], al
    inc rbx
    inc rcx
    jmp 6b
8:  cmp r13, r14
    jbe 90f
    test r14, r14
    jnz 9f
    mov byte ptr [rbx], 48
    inc rbx
9:  mov byte ptr [rbx], 46
    inc rbx
    lea rsi, [r12 + r14]
    mov rdx, r13
    sub rdx, r14
    mov rdi, rbx
    call _mem_copy
    mov rbx, rax
    jmp 90f
15: mov byte ptr [rbx], 48          # 0.000ddd
    mov byte ptr [rbx + 1], 46
    add rbx, 2
    mov rcx, r14
16: mov byte ptr [rbx], 48
    inc rbx
    inc rcx
    js 16b
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call _mem_copy
    mov rbx, rax
    jmp 90f
20: dec r14                         # d.ddde+n
    movzx eax, byte ptr [r12]
    mov byte ptr [rbx], al
    mov byte ptr [rbx + 1], 46
    add rbx, 2
    cmp r13, 1
    ja 21f
    mov byte ptr [rbx], 48
    inc rbx
    jmp 22f
21: lea rsi, [r12 + 1]
    lea rdx, [r13 - 1]
    mov rdi, rbx
    call _mem_copy
    mov rbx, rax
22: mov rax, qword ptr [rsp + 8]
    mov byte ptr [rbx], al
    inc rbx
    mov eax, 43
    test r14, r14
    jns 23f
    mov eax, 45
    neg r14
23: mov byte ptr [rbx], al
    inc rbx
    mov rdi, rbx
    mov rsi, r14
    call fl_put_uint
    mov rbx, rax
90: mov rax, rbx
    sub rax, qword ptr [rsp + 16]
    LEAVE

# (len, negative) _flt_conv_fp(bits, fmt, precision, buf) — php_conv_fp
# (finite values): fmt 'F' = precision digits after the point, 'e'/'E' =
# d.ddd(e|E)(+|-)n with precision digits after the point. The sign is not
# written; -0.0 counts as positive (precision is capped at 318).
#   rbx bits, r12 precision, r13 is 'F', r14 _fl_pad, r15 decpt;
#   [rsp] fmt, [rsp+8] buf, [rsp+16] negative, [rsp+24] total digits,
#   [rsp+32] ndigit
FN _flt_conv_fp
    ENTER 48
    mov rbx, rdi
    mov qword ptr [rsp], rsi
    mov r12, rdx
    mov qword ptr [rsp + 8], rcx
    cmp r12, 318
    jle 0f
    mov r12d, 318
0:  xor r13d, r13d
    cmp qword ptr [rsp], 70         # 'F'
    sete r13b
    lea rax, [r12 + 1]              # ndigit
    test r13, r13
    jz 1f
    mov rax, r12
1:  mov qword ptr [rsp + 32], rax
    TLA r14, T_fl_pad
    lea rcx, [rbx + rbx]
    test rcx, rcx
    jnz 3f
    mov qword ptr [rsp + 16], 0     # zero: "0" padded to ndigit digits
    mov r15, r13
    xor r15, 1                      # decpt: 0 for F, 1 for e
    mov qword ptr [rsp + 24], 1
    mov byte ptr [r14], 48
    test rax, rax
    jz 6f
    mov qword ptr [rsp + 24], rax
    xor ecx, ecx
2:  cmp rcx, rax
    jae 6f
    mov byte ptr [r14 + rcx], 48
    inc rcx
    jmp 2b
3:  mov rcx, rbx
    shr rcx, 63
    mov qword ptr [rsp + 16], rcx
    mov rdi, rbx
    lea rsi, [r13 + 2]
    mov rdx, rax
    call _flt_dtoa
    mov r15, rcx                    # decpt
    mov r8, qword ptr [rsp + 32]    # total digits: ndigit (+ decpt for F)
    test r13, r13
    jz 4f
    add r8, rcx
4:  mov qword ptr [rsp + 24], r8
    mov rsi, rax
    mov rdi, r14
    call _mem_copy
    mov rcx, rax                    # pad with zeros
    sub rcx, r14
    mov rdx, qword ptr [rsp + 24]
5:  cmp rcx, rdx
    jae 6f
    mov byte ptr [rax], 48
    inc rax
    inc rcx
    jmp 5b
6:  mov r9, qword ptr [rsp + 8]     # dst
    mov r10, r14                    # p
    mov r11, r14
    add r11, qword ptr [rsp + 24]   # end of p
    test r13, r13
    jz 20f
    cmp r15, 0                      # F
    jg 10f
    lea rax, [rbx + rbx]
    test rax, rax
    jnz 7f
    test r12, r12
    jz 30f
7:  mov byte ptr [r9], 48
    inc r9
    test r12, r12
    jz 30f
    mov byte ptr [r9], 46
    inc r9
8:  test r15, r15
    jns 30f
    mov byte ptr [r9], 48
    inc r9
    inc r15
    jmp 8b
10: mov rcx, r15
11: test rcx, rcx
    jz 12f
    movzx eax, byte ptr [r10]
    inc r10
    mov byte ptr [r9], al
    inc r9
    dec rcx
    jmp 11b
12: test r12, r12
    jz 30f
    mov byte ptr [r9], 46
    inc r9
    jmp 30f
20: movzx eax, byte ptr [r10]       # e / E
    inc r10
    mov byte ptr [r9], al
    inc r9
    test r12, r12
    jz 30f
    mov byte ptr [r9], 46
    inc r9
30: cmp r10, r11                    # the rest of p
    jae 31f
    movzx eax, byte ptr [r10]
    inc r10
    mov byte ptr [r9], al
    inc r9
    jmp 30b
31: test r13, r13
    jnz 40f
    mov rax, qword ptr [rsp]
    mov byte ptr [r9], al
    inc r9
    lea rsi, [r15 - 1]
    mov eax, 43
    test rsi, rsi
    jns 32f
    mov eax, 45
    neg rsi
32: mov byte ptr [r9], al
    inc r9
    mov rdi, r9
    call fl_put_uint
    mov r9, rax
40: mov rax, r9
    sub rax, qword ptr [rsp + 8]
    mov rdx, qword ptr [rsp + 16]
    LEAVE

# (ptr, len) _flt_to_str(bits) — (string)$float: precision = 14 ("%.14G")
FN _flt_to_str
    sub rsp, 8
    mov esi, 14
    mov edx, 69                     # 'E'
    TLA rcx, T_fl_out
    call _flt_gcvt
    mov rsi, rax
    TLA rdi, T_fl_out
    call _arena_dup
    add rsp, 8
    ret

# (ptr, len) _flt_json(bits) — json_encode / var_export: serialize_precision
# = -1 (shortest round trip, 'e'); the value must be finite
FN _flt_json
    sub rsp, 8
    mov rsi, -1
    mov edx, 101                    # 'e'
    TLA rcx, T_fl_out
    call _flt_gcvt
    mov rsi, rax
    TLA rdi, T_fl_out
    call _arena_dup
    add rsp, 8
    ret

# ============================================================================
#  Conversions and arithmetic
# ============================================================================

# int _flt_to_int(bits) — leaf; (int) cast, zend_dval_to_lval: NAN/INF -> 0,
# out of range -> modulo 2^64
FN _flt_to_int
    mov rcx, rdi
    shr rcx, 52
    and ecx, 0x7ff
    cmp ecx, 0x7ff
    je 9f
    cmp ecx, 1086                   # |d| < 2^63
    jae 5f
    movq xmm0, rdi
    cvttsd2si rax, xmm0
    ret
5:  mov rax, 0xfffffffffffff
    and rax, rdi
    bts rax, 52
    sub ecx, 1075                   # >= 11
    xor edx, edx
    cmp ecx, 64
    jae 6f
    shl rax, cl
    mov rdx, rax
6:  test rdi, rdi
    jns 7f
    neg rdx
7:  mov rax, rdx
    ret
9:  xor eax, eax
    ret

# int _flt_to_int_cap(bits) — leaf; numeric strings: saturating, NAN/INF -> 0
# (arm64 fcvtzs saturates; cvttsd2si gives 0x8000000000000000 on overflow,
# so |d| >= 2^63 is clamped by hand)
FN _flt_to_int_cap
    mov rcx, rdi
    shr rcx, 52
    and ecx, 0x7ff
    cmp ecx, 0x7ff
    je 9f
    cmp ecx, 1086                   # |d| >= 2^63: saturate
    jae 5f
    movq xmm0, rdi
    cvttsd2si rax, xmm0
    ret
5:  mov rax, 0x7fffffffffffffff
    test rdi, rdi
    jns 6f
    mov rax, 0x8000000000000000
6:  ret
9:  xor eax, eax
    ret

# bits _flt_fmod(x, y) — leaf; C fmod, exact
FN _flt_fmod
    mov r8, rdi
    shr r8, 52
    and r8d, 0x7ff                  # ex
    mov r9, rsi
    shr r9, 52
    and r9d, 0x7ff                  # ey
    mov r10, rdi
    shr r10, 63
    shl r10, 63                     # sign of x
    lea r11, [rsi + rsi]            # |y| << 1
    test r11, r11
    jz 90f
    cmp r8, 0x7ff
    je 90f
    mov rax, 0xffe0000000000000     # y is NAN
    cmp r11, rax
    ja 90f
    lea rax, [rdi + rdi]
    cmp rax, r11
    ja 1f
    jne 91f                         # |x| < |y|: x
    jmp 92f                         # |x| = |y|: 0
1:  test r8, r8                     # normalise x
    jnz 2f
    mov rdx, rdi
    shl rdx, 12
11: test rdx, rdx
    js 12f
    dec r8
    shl rdx, 1
    jmp 11b
12: mov ecx, 1
    sub rcx, r8
    mov rax, rdi
    shl rax, cl
    jmp 3f
2:  mov rax, 0xfffffffffffff
    and rax, rdi
    bts rax, 52
3:  test r9, r9                     # normalise y
    jnz 4f
    mov rdx, rsi
    shl rdx, 12
31: test rdx, rdx
    js 32f
    dec r9
    shl rdx, 1
    jmp 31b
32: mov ecx, 1
    sub rcx, r9
    mov rdx, rsi
    shl rdx, cl
    jmp 5f
4:  mov rdx, 0xfffffffffffff
    and rdx, rsi
    bts rdx, 52
5:  cmp r8, r9                      # long division
    jle 6f
    mov rcx, rax
    sub rcx, rdx
    js 51f
    jz 92f
    mov rax, rcx
51: shl rax, 1
    dec r8
    jmp 5b
6:  mov rcx, rax
    sub rcx, rdx
    js 7f
    jz 92f
    mov rax, rcx
7:  bt rax, 52
    jc 8f
    shl rax, 1
    dec r8
    jmp 7b
8:  cmp r8, 0
    jle 81f
    mov rcx, 0xfffffffffffff
    and rax, rcx
    mov rcx, r8
    shl rcx, 52
    or rax, rcx
    jmp 82f
81: mov ecx, 1
    sub rcx, r8
    shr rax, cl
82: or rax, r10
    ret
90: movq xmm0, rdi                  # (x*y)/(x*y): a NaN operand, quieted,
    movq xmm1, rsi                  # else the default NaN 0xfff8...
    mulsd xmm0, xmm1
    movapd xmm1, xmm0
    divsd xmm0, xmm1
    movq rax, xmm0
    ret
91: mov rax, rdi
    ret
92: mov rax, r10
    ret

# bits fl_trunc(bits) — leaf; round toward zero (frintz), -0.0 kept;
# touches rax, rcx only
fl_trunc:
    mov rcx, rdi
    shr rcx, 52
    and ecx, 0x7ff
    cmp ecx, 1075                   # |x| >= 2^52, INF, NAN: unchanged
    jae 2f
    cmp ecx, 1023                   # |x| < 1: a signed zero
    jb 1f
    neg ecx
    add ecx, 1075                   # fraction bits (1 .. 52)
    mov rax, -1
    shl rax, cl
    and rax, rdi
    ret
1:  mov rax, rdi
    shr rax, 63
    shl rax, 63
    ret
2:  mov rax, rdi
    ret

# bits fl_floor(bits) — leaf (frintm); touches rax, rcx, xmm7 only
fl_floor:
    call fl_trunc
    cmp rax, rdi
    je 1f
    test rdi, rdi
    jns 1f
    movq xmm7, rax                  # exact: |t| < 2^52
    subsd xmm7, qword ptr [rip + fl_d_one]
    movq rax, xmm7
1:  ret

# bits fl_ceil(bits) — leaf (frintp; ceil(-0.5) = -0.0); touches rax, rcx,
# xmm7 only
fl_ceil:
    call fl_trunc
    cmp rax, rdi
    je 1f
    test rdi, rdi
    js 1f
    movq xmm7, rax
    addsd xmm7, qword ptr [rip + fl_d_one]
    movq rax, xmm7
1:  ret

# bool fl_isint(bits) — leaf; frintz(x) == x for a non-NAN x (INF counts as
# an integer); touches rax, rcx only
fl_isint:
    call fl_trunc
    cmp rax, rdi
    sete al
    movzx eax, al
    ret

# bits _flt_pow(x, y) — C pow(): musl's, bit for bit (Libm.x86_64.s)
FN _flt_pow
    jmp _m_pow

# bits _flt_round(bits, places, mode) — PHP 8.5 _php_math_round, modes
# 1 HALF_UP, 2 HALF_DOWN, 3 HALF_EVEN, 4 HALF_ODD
#   rbx value, r12 places, r13 mode, r14 |places|, r15 10^|places|;
#   [rsp .. rsp+31] digit buffer, [rsp+32] sign.
#   xmm0 value, xmm1 10^|places|, xmm2 scaled, xmm3 t, xmm4 t +- 1,
#   xmm6 1.0, xmm8 copysign(0.5, t), xmm9 copysign(1.0, t), xmm10 edge,
#   xmm11 |value|, xmm12 t moved away from zero, xmm13 t / 2.
#   The xmm registers live only across this file's leaf helpers
#   (fl_floor / fl_ceil touch xmm7, fl_isint none).
FN _flt_round
    ENTER 48
    mov rbx, rdi
    mov rax, rbx
    shr rax, 52
    and eax, 0x7ff
    cmp eax, 0x7ff
    je 99f
    lea rax, [rbx + rbx]
    test rax, rax
    jz 99f
    test rsi, rsi
    jnz 1f
    call fl_isint                   # rdi = value; keeps rsi, rdx
    test rax, rax
    jnz 99f
1:  mov eax, 0x7fffffff             # places as a C int, at least INT_MIN + 1
    cmp rsi, rax
    jle 11f
    mov rsi, rax
11: neg rax
    cmp rsi, rax
    jge 12f
    mov rsi, rax
12: mov r12, rsi
    mov r13, rdx
    mov r14, r12                    # |places|
    test r14, r14
    jns 13f
    neg r14
13: cmp r14, 22
    ja 2f
    LA rax, fl_p10dbl
    mov r15, qword ptr [rax + r14 * 8]
    jmp 3f
2:  mov r15, 0x7ff0000000000000
    cmp r14, 400
    ja 3f
    mov rdi, r14
    call _flt_pow10
    mov r15, rax
3:  movq xmm0, rbx
    movq xmm1, r15
    movapd xmm2, xmm0
    test r12, r12
    jle 4f
    mulsd xmm2, xmm1
    jmp 5f
4:  divsd xmm2, xmm1
5:  movsd xmm6, qword ptr [rip + fl_d_one]
    test rbx, rbx                   # value < 0 (nonzero here)
    js 6f
    movq rdi, xmm2
    call fl_floor
    movq xmm3, rax
    movapd xmm4, xmm3
    addsd xmm4, xmm6
    jmp 7f
6:  movq rdi, xmm2
    call fl_ceil
    movq xmm3, rax
    movapd xmm4, xmm3
    subsd xmm4, xmm6
7:  movapd xmm5, xmm4
    test r12, r12
    jle 71f
    divsd xmm5, xmm1
    jmp 72f
71: mulsd xmm5, xmm1
72: ucomisd xmm5, xmm0
    jne 73f
    jp 73f                          # unordered: not equal
    movapd xmm3, xmm4
73: movq rax, xmm3
    btr rax, 63
    movq xmm5, rax
    ucomisd xmm5, qword ptr [rip + fl_d_1e16]
    jae 99f
    movq rax, xmm3                  # the helper
    shr rax, 63
    shl rax, 63
    mov rcx, 0x3fe0000000000000
    or rcx, rax
    movq xmm8, rcx                  # copysign(0.5, t)
    mov rcx, 0x3ff0000000000000
    or rcx, rax
    movq xmm9, rcx                  # copysign(1.0, t)
    movapd xmm10, xmm3
    addsd xmm10, xmm8
    test r12, r12
    jle 74f
    divsd xmm10, xmm1
    jmp 75f
74: mulsd xmm10, xmm1
75: movq rax, xmm10
    btr rax, 63
    movq xmm10, rax                 # edge
    movq rax, xmm0
    btr rax, 63
    movq xmm11, rax                 # |value|
    movapd xmm12, xmm3
    addsd xmm12, xmm9               # t moved away from zero
    movapd xmm13, xmm3
    mulsd xmm13, qword ptr [rip + fl_d_half]
    movq rdi, xmm13
    call fl_isint
    mov rsi, rax                    # t even
    cmp r13, 2
    je 76f
    cmp r13, 3
    je 77f
    cmp r13, 4
    je 78f
    ucomisd xmm11, xmm10            # HALF_UP
    jae 79f
    jmp 80f
76: ucomisd xmm11, xmm10            # HALF_DOWN
    ja 79f
    jmp 80f
77: ucomisd xmm11, xmm10            # HALF_EVEN
    ja 79f
    jne 80f
    jp 80f
    test rsi, rsi
    jnz 80f
    jmp 79f
78: ucomisd xmm11, xmm10            # HALF_ODD
    ja 79f
    jne 80f
    jp 80f
    test rsi, rsi
    jz 80f
79: movapd xmm3, xmm12
80: cmp r14, 23
    jae 82f
    test r12, r12
    jle 81f
    divsd xmm3, xmm1
    movq rax, xmm3
    LEAVE
81: mulsd xmm3, xmm1
    movq rax, xmm3
    LEAVE
82: movq rax, xmm3                  # snprintf("%15fe%d") + strtod
    lea rcx, [rax + rax]
    test rcx, rcx
    jnz 83f
    xor eax, eax
    LEAVE
83: shr rax, 63
    mov qword ptr [rsp + 32], rax
    movq rax, xmm3
    btr rax, 63
    movq xmm5, rax
    cvttsd2si rsi, xmm5             # |t| < 1e16 < 2^63
    mov rdi, rsp
    call fl_put_uint
    mov rsi, rax
    sub rsi, rsp
    mov rdi, rsp
    mov rdx, r12
    neg rdx
    xor ecx, ecx
    call fl_dec_to_bits
    mov rcx, qword ptr [rsp + 32]
    shl rcx, 63
    or rax, rcx
    mov rcx, rax
    shr rcx, 52
    and ecx, 0x7ff
    cmp ecx, 0x7ff
    je 99f
    LEAVE
99: mov rax, rbx
    LEAVE
