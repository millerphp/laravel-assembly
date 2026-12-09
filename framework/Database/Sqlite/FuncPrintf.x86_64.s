# ============================================================================
#  SQL function library — SQLite's own printf and number <-> text (x86-64
#  port of FuncPrintf.arm64.s). Contract: framework/View/ENGINE.md, "SQL
#  engine" → "Function library".
#
#  SQLite 3.45.2 as PDO links it on x86-64: sqlite3FpDecode and sqlite3AtoF
#  take their "bUseLongDouble" paths, i.e. x87 80-bit arithmetic (a 64-bit
#  significand, round-to-nearest-even after every multiply). As on arm64,
#  that is emulated exactly with 64x64→128-bit integer products (mul), so
#  both arches give identical digits, e.g. quote(0.1+0.2) =
#  3.00000000000000044e-01. No x87 is used.
#
#    (t,a,b)   _sqlf_printf(argv, argc, ctx)       printf(FORMAT, ...) / format()
#    (t,a,b)   _sqlf_quote(argv, argc, ctx)        quote(X)
#    (ptr,len) _sqlu_flt_fmt(bits, prec, flags, width)  one %f/%e/%g/%E/%G
#              conversion into the arena; flags = FF_* | conv char << 24
#    (ptr,len) _sqlu_flt_text(bits)                "%!.15g" (REAL → TEXT)
#    (bits,rc) _sqlu_atof(ptr, len)                sqlite3AtoF: rc > 0 the
#              whole text is a number (1 integer-looking, 2/3 with . / e),
#              -1 a prefix is, 0 none
# ============================================================================
.include "laravel.inc"
.include "mem.inc"
.include "sqlite.inc"
.include "sql.inc"
.include "sqlthread.inc"

.equ FF_ALT2,  1            # '!'
.equ FF_ZERO,  2            # '0'
.equ FF_ALT,   4            # '#'
.equ FF_LEFT,  8            # '-'
# bits 8..15: prefix char ('+', ' ' or 0); 16..23: thousands (','); 24..31: conversion

# conversion types (et* in printf.c)
.equ ET_DECIMAL, 1
.equ ET_RADIX,   2
.equ ET_FLOAT,   3
.equ ET_EXP,     4
.equ ET_GENERIC, 5
.equ ET_SIZE,    6
.equ ET_STRING,  7
.equ ET_PERCENT, 9
.equ ET_CHARX,   10
.equ ET_ESC1,    11         # %q
.equ ET_ESC2,    12         # %Q
.equ ET_ESC3,    13         # %w
.equ ET_POINTER, 14
.equ ET_TOKEN,   15
.equ ET_ORDINAL, 17

.equ FP_LIMIT, 100000000    # SQLITE_FP_PRECISION_LIMIT

.equ QUOTE1, 0x27           # '
.equ QUOTE2, 0x22           # "

# accumulator (caller memory)
.equ ACC_PTR,   0
.equ ACC_LEN,   8
.equ ACC_CAP,   16
.equ ACC_USED,  24          # nonzero once anything was appended (even "")
.equ ACC_ERR,   32
.equ ACC_SIZE,  48

# FpDecode result (static)
SECTION_CONST
.p2align 3
# x87 long double constants (significand with the top bit set, exponent):
# value = m * 2^e, each the correctly rounded 64-bit value of the literal
ld_1e119:  .quad 0x9e9f11c4014dda7e, 332
ld_1e29:   .quad 0xa18f07d736b90be5, 33
ld_1e19:   .quad 0x8ac7230489e80000, 0
ld_1em97:  .quad 0xdab99e59958885c5, -386
ld_1e7:    .quad 0x9896800000000000, -40
ld_1e17:   .quad 0xb1a2bc2ec5000000, -7
ld_1em100: .quad 0xdff9772470297ebd, -396
ld_1em10:  .quad 0xdbe6fecebdedd5bf, -97
ld_1em1:   .quad 0xcccccccccccccccd, -67
ld_1e100:  .quad 0x924d692ca61be758, 269
ld_1e10:   .quad 0x9502f90000000000, -30
ld_1e1:    .quad 0xa000000000000000, -60
# fmtinfo: char, base, flags (1 signed), type, charset, prefix
fmtinfo:
    .byte 'd', 10, 1, ET_DECIMAL, 0, 0
    .byte 's',  0, 4, ET_STRING,  0, 0
    .byte 'g',  0, 1, ET_GENERIC, 30, 0
    .byte 'z',  0, 4, ET_STRING,  0, 0
    .byte 'q',  0, 4, ET_ESC1,    0, 0
    .byte 'Q',  0, 4, ET_ESC2,    0, 0
    .byte 'w',  0, 4, ET_ESC3,    0, 0
    .byte 'c',  0, 0, ET_CHARX,   0, 0
    .byte 'o',  8, 0, ET_RADIX,   0, 2
    .byte 'u', 10, 0, ET_DECIMAL, 0, 0
    .byte 'x', 16, 0, ET_RADIX,   16, 1
    .byte 'X', 16, 0, ET_RADIX,   0, 4
    .byte 'f',  0, 1, ET_FLOAT,   0, 0
    .byte 'e',  0, 1, ET_EXP,     30, 0
    .byte 'E',  0, 1, ET_EXP,     14, 0
    .byte 'G',  0, 1, ET_GENERIC, 14, 0
    .byte 'i', 10, 1, ET_DECIMAL, 0, 0
    .byte 'n',  0, 0, ET_SIZE,    0, 0
    .byte '%',  0, 0, ET_PERCENT, 0, 0
    .byte 'p', 16, 0, ET_POINTER, 0, 1
    .byte 'T',  0, 0, ET_TOKEN,   0, 0
    .byte 'S',  0, 0, ET_TOKEN,   0, 0
    .byte 'r', 10, 1, ET_ORDINAL, 0, 0
    .byte 0
SECTION_CSTRING
adigits:  .ascii "0123456789ABCDEF0123456789abcdef"
aprefix:  .byte '-', 'x', '0', 0, 'X', '0', 0
zord:     .asciz "thstndrd"
s_nan:    .asciz "NaN"
s_null:   .asciz "null"
s_inf:    .asciz "-Inf"
s_NULL:   .asciz "NULL"
s_pNULL:  .asciz "(NULL)"
s_pct:    .asciz "%"
s_empty:  .asciz ""

SECTION_TEXT

# ---------------------------------------------------------------------------
#  x87 extended-precision emulation (positive, nonzero, finite values)
#  The running value rr lives in r12 (significand) / r13 (exponent) inside
#  Lfpdecode and _sqlu_atof (arm x22 / x23).
# ---------------------------------------------------------------------------

# (m, e) Lld_from_double(bits) — leaf; |bits| exactly. rdi → rax, rdx;
# clobbers rcx
Lld_from_double:
    mov rcx, rdi
    shr rcx, 52
    and ecx, 0x7ff
    mov rax, 0xfffffffffffff
    and rax, rdi
    test ecx, ecx
    jz 1f
    bts rax, 52
    shl rax, 11
    lea rdx, [rcx - 1086]
    ret
1:  bsr rcx, rax                    # subnormal (nonzero): normalise
    xor ecx, 63                     # clz
    shl rax, cl
    mov rdx, -1074
    sub rdx, rcx
    ret

# Lmul_rr — leaf; rr (r12, r13) *= the constant at rsi, the product rounded
# half-even to 64 bits. Clobbers rax, rcx, rdx.
Lmul_rr:
    mov rax, r12
    mul qword ptr [rsi]             # rdx:rax
    add r13, qword ptr [rsi + 8]
    bt rdx, 63
    jc 1f
    shld rdx, rax, 1
    shl rax, 1
    add r13, 63
    jmp 2f
1:  add r13, 64
2:  mov rcx, 0x8000000000000000     # rax = the dropped bits
    cmp rax, rcx
    jb 4f
    ja 3f
    test dl, 1
    jz 4f
3:  add rdx, 1
    jnc 4f
    mov rdx, rcx
    inc r13
4:  mov r12, rdx
    ret

# lt Lld_lt(const* rsi) — leaf; rr (r12, r13) < the constant. eax only
Lld_lt:
    cmp r13, qword ptr [rsi + 8]
    jl 1f
    jg 2f
    cmp r12, qword ptr [rsi]
    jb 1f
2:  xor eax, eax
    ret
1:  mov eax, 1
    ret

# bits Lld_to_double(m rdi, e rsi) — leaf; round half-even to binary64
# (subnormals included; an exponent too large gives Inf). Clobbers rax, rcx,
# rdx, r8, r9 (and r10 is left alone)
Lld_to_double:
    lea rdx, [rsi + 63]             # E: exponent of the leading bit
    cmp rdx, -1022
    jl 1f
    mov ecx, 11                     # shift
    lea r8, [rdx + 1022]            # biased - 1
    shl r8, 52
    jmp 2f
1:  mov rcx, -1022
    sub rcx, rdx
    add rcx, 11
    xor r8d, r8d
    cmp rcx, 64
    jg 7f
    je 6f
2:  mov rax, rdi
    shr rax, cl                     # mantissa
    mov r9, rdi
    neg ecx
    shl r9, cl                      # dropped bits, left-aligned
3:  mov rcx, 0x8000000000000000
    cmp r9, rcx
    jb 5f
    ja 4f
    test al, 1
    jz 5f
4:  inc rax
5:  add rax, r8
    # overflow past the largest exponent → Inf
    mov r9, 0x7ff0000000000000
    cmp rax, r9
    cmova rax, r9
    ret
6:  xor eax, eax                    # shift 64: all bits dropped
    mov r9, rdi
    jmp 3b
7:  xor eax, eax
    ret

# ---------------------------------------------------------------------------
#  sqlite3FpDecode(bits, iRound, mxRound) — into fpd_*
#  (arm x19 bits / x24 exp → rbx, x20 iRound → r14, x21 mxRound → r15,
#   x22/x23 rr → r12/r13; after the scaling: x25 v → rax, x26 zBuf → rdi,
#   x27 i → rsi, x28 n → r8, x13 iDP → r9, x14 z → r10, x15 j → r11)
# ---------------------------------------------------------------------------
Lfpdecode:
    ENTER
    mov rbx, rdi
    mov r14, rsi                    # iRound
    mov r15, rdx                    # mxRound
    SQLT r10
    mov qword ptr [r10 + SQT_FPD_SPEC], 0
    mov eax, '+'
    btr rbx, 63
    jnc 1f
    mov eax, '-'
1:  SQLT r10
    mov qword ptr [r10 + SQT_FPD_SIGN], rax
    test rbx, rbx
    jnz 2f
    # zero: "0", n 1, iDP 1 (and the sign is '+', even for -0.0)
    SQLT r10
    mov qword ptr [r10 + SQT_FPD_SIGN], '+'
    LAQ rax, SQT_FPD_BUF
    mov byte ptr [rax], '0'
    SQLT r10
    mov qword ptr [r10 + SQT_FPD_Z], rax
    SQLT r10
    mov qword ptr [r10 + SQT_FPD_N], 1
    SQLT r10
    mov qword ptr [r10 + SQT_FPD_IDP], 1
    LEAVE
2:  mov rax, rbx
    shr rax, 52
    cmp eax, 0x7ff
    jne 3f
    mov rcx, 0x7ff0000000000000
    xor eax, eax
    cmp rbx, rcx
    setne al
    inc eax
    SQLT r10
    mov qword ptr [r10 + SQT_FPD_SPEC], rax
    SQLT r10
    mov qword ptr [r10 + SQT_FPD_N], 0
    SQLT r10
    mov qword ptr [r10 + SQT_FPD_IDP], 0
    LEAVE
3:  mov rdi, rbx
    call Lld_from_double
    mov r12, rax                    # rr.m
    mov r13, rdx                    # rr.e
    xor ebx, ebx                    # exp
    LA rsi, ld_1e19
    call Lld_lt
    test eax, eax
    jnz 20f
10: LA rsi, ld_1e119
    call Lld_lt
    test eax, eax
    jnz 11f
    add rbx, 100
    LA rsi, ld_1em100
    call Lmul_rr
    jmp 10b
11: LA rsi, ld_1e29
    call Lld_lt
    test eax, eax
    jnz 12f
    add rbx, 10
    LA rsi, ld_1em10
    call Lmul_rr
    jmp 11b
12: LA rsi, ld_1e19
    call Lld_lt
    test eax, eax
    jnz 30f
    add rbx, 1
    LA rsi, ld_1em1
    call Lmul_rr
    jmp 12b
20: LA rsi, ld_1em97
    call Lld_lt
    test eax, eax
    jz 21f
    sub rbx, 100
    LA rsi, ld_1e100
    call Lmul_rr
    jmp 20b
21: LA rsi, ld_1e7
    call Lld_lt
    test eax, eax
    jz 22f
    sub rbx, 10
    LA rsi, ld_1e10
    call Lmul_rr
    jmp 21b
22: LA rsi, ld_1e17
    call Lld_lt
    test eax, eax
    jz 30f
    sub rbx, 1
    LA rsi, ld_1e1
    call Lmul_rr
    jmp 22b
30: # v = (u64)rr
    mov rax, r12
    mov rcx, r13
    neg rcx
    shr rax, cl
    test r13, r13
    cmovns rax, r12
    # digits, right to left into zBuf[0..23]
    LAQ rdi, SQT_FPD_BUF
    mov esi, 23                     # i
    mov ecx, 10
31: xor edx, edx
    div rcx
    add dl, '0'
    mov byte ptr [rdi + rsi], dl
    dec rsi
    test rax, rax
    jnz 31b
    mov r8d, 23
    sub r8, rsi                     # n
    lea r9, [r8 + rbx]              # iDP
    # iRound <= 0: relative to the decimal point
    cmp r14, 0
    jg 40f
    mov rax, r9
    sub rax, r14
    mov r14, rax
    test r14, r14
    jnz 40f
    cmp byte ptr [rdi + rsi + 1], '5'
    jb 40f
    mov r14d, 1
    mov byte ptr [rdi + rsi], '0'
    dec rsi
    inc r8
    inc r9
40: cmp r14, 0
    jle 50f
    cmp r14, r8
    jl 41f
    cmp r8, r15
    jle 50f
41: lea r10, [rdi + rsi + 1]        # z = &zBuf[i+1]
    cmp r14, r15
    cmovg r14, r15
    mov r8, r14                     # n = iRound
    cmp byte ptr [r10 + r14], '5'
    jb 50f
    lea r11, [r14 - 1]              # j
42: mov al, byte ptr [r10 + r11]
    inc al
    mov byte ptr [r10 + r11], al
    cmp al, '9'
    jbe 50f
    mov byte ptr [r10 + r11], '0'
    test r11, r11
    jz 43f
    dec r11
    jmp 42b
43: mov byte ptr [rdi + rsi], '1'
    dec rsi
    inc r8
    inc r9
50: lea r10, [rdi + rsi + 1]
51: test r8, r8                     # drop trailing zeros
    jz 52f
    cmp byte ptr [r10 + r8 - 1], '0'
    jne 52f
    dec r8
    jmp 51b
52: SQLT rcx
    mov qword ptr [rcx + SQT_FPD_Z], r10
    SQLT rcx
    mov qword ptr [rcx + SQT_FPD_N], r8
    SQLT rcx
    mov qword ptr [rcx + SQT_FPD_IDP], r9
    LEAVE

# ---------------------------------------------------------------------------
#  (bits, rc) _sqlu_atof(ptr, len) — sqlite3AtoF (UTF-8)
#  (arm x19 z → rbx, x20 zEnd → r14, x21 sign → r15, x22 s / rr.m → r12,
#   x23 d / rr.e → r13, x24 esign → r9, x25 e → r10, x26 eValid → r11,
#   x27 nDigit → [rsp + AT_NDIGIT], x28 eType → [rsp + AT_ETYPE]; the
#   character is ecx, a digit edx, the significand limit rdi)
# ---------------------------------------------------------------------------
.equ AT_NDIGIT, 0
.equ AT_ETYPE,  8

FN _sqlu_atof
    ENTER 16
    mov rbx, rdi                    # z
    lea r14, [rdi + rsi]            # zEnd
    mov r15d, 1                     # sign
    xor r12d, r12d                  # s
    xor r13d, r13d                  # d
    mov r9d, 1                      # esign
    xor r10d, r10d                  # e
    mov r11d, 1                     # eValid
    mov qword ptr [rsp + AT_NDIGIT], 0
    mov qword ptr [rsp + AT_ETYPE], 1
    test rsi, rsi
    jz Latof_zero_rc
1:  cmp rbx, r14                    # leading spaces
    jae Latof_zero_rc
    movzx ecx, byte ptr [rbx]
    call Lisspace
    test eax, eax
    jz 2f
    inc rbx
    jmp 1b
2:  cmp ecx, '-'
    jne 3f
    mov r15, -1
    inc rbx
    jmp 4f
3:  cmp ecx, '+'
    jne 4f
    inc rbx
4:  # significand digits
    mov rdi, 0x1999999999999998     # (LARGEST_UINT64-9)/10
5:  cmp rbx, r14
    jae Latof_calc
    movzx ecx, byte ptr [rbx]
    lea edx, [rcx - '0']
    cmp edx, 9
    ja 7f
    imul r12, r12, 10
    add r12, rdx
    inc rbx
    inc qword ptr [rsp + AT_NDIGIT]
    cmp r12, rdi
    jb 5b
6:  cmp rbx, r14                    # skip non-significant digits
    jae 5b
    movzx ecx, byte ptr [rbx]
    lea edx, [rcx - '0']
    cmp edx, 9
    ja 5b
    inc rbx
    inc r13
    jmp 6b
7:  cmp ecx, '.'
    jne 9f
    inc rbx
    inc qword ptr [rsp + AT_ETYPE]
8:  cmp rbx, r14
    jae Latof_calc
    movzx ecx, byte ptr [rbx]
    lea edx, [rcx - '0']
    cmp edx, 9
    ja 9f
    inc rbx
    cmp r12, rdi
    jae 8b
    imul r12, r12, 10
    add r12, rdx
    dec r13
    inc qword ptr [rsp + AT_NDIGIT]
    jmp 8b
9:  cmp rbx, r14
    jae Latof_calc
    movzx ecx, byte ptr [rbx]
    mov eax, ecx
    or eax, 0x20
    cmp eax, 'e'
    jne 13f
    inc rbx
    xor r11d, r11d
    inc qword ptr [rsp + AT_ETYPE]
    cmp rbx, r14
    jae Latof_calc
    movzx ecx, byte ptr [rbx]
    cmp ecx, '-'
    jne 10f
    mov r9, -1
    inc rbx
    jmp 11f
10: cmp ecx, '+'
    jne 11f
    inc rbx
11: cmp rbx, r14
    jae 13f
    movzx ecx, byte ptr [rbx]
    lea edx, [rcx - '0']
    cmp edx, 9
    ja 13f
    cmp r10, 10000
    jge 12f
    imul r10, r10, 10
    add r10, rdx
    jmp 121f
12: mov r10d, 10000
121:inc rbx
    mov r11d, 1
    jmp 11b
13: cmp rbx, r14                    # trailing spaces
    jae Latof_calc
    movzx ecx, byte ptr [rbx]
    call Lisspace
    test eax, eax
    jz Latof_calc
    inc rbx
    jmp 13b
Latof_calc:
    # r12 = s, exponent = e*esign + d
    test r12, r12
    jnz 1f
    xor eax, eax
    test r15, r15
    jns Latof_ret
    mov rax, 0x8000000000000000
    jmp Latof_ret
1:  imul r10, r9
    add r10, r13                    # e
    mov rdi, 0x1999999999999999     # LARGEST_UINT64/10
2:  cmp r10, 0
    jle 3f
    cmp r12, rdi
    jae 3f
    imul r12, r12, 10
    dec r10
    jmp 2b
3:  mov ecx, 10
4:  cmp r10, 0
    jge 5f
    mov rax, r12
    xor edx, edx
    div rcx
    test rdx, rdx
    jnz 5f
    mov r12, rax
    inc r10
    jmp 4b
5:  test r10, r10
    jnz 6f
    # (double)s, s unsigned: halve with the low bit kept sticky when >= 2^63
    test r12, r12
    js 51f
    cvtsi2sd xmm0, r12
    jmp 52f
51: mov rax, r12
    shr rax, 1
    mov rcx, r12
    and ecx, 1
    or rax, rcx
    cvtsi2sd xmm0, rax
    addsd xmm0, xmm0
52: movq rax, xmm0
    jmp 9f
6:  bsr rcx, r12                    # r = (long double)s, exact
    xor ecx, 63
    shl r12, cl
    mov r13, rcx
    neg r13
    cmp r10, 0
    jl 65f
61: cmp r10, 100
    jl 62f
    sub r10, 100
    LA rsi, ld_1e100
    call Lmul_rr
    jmp 61b
62: cmp r10, 10
    jl 63f
    sub r10, 10
    LA rsi, ld_1e10
    call Lmul_rr
    jmp 62b
63: cmp r10, 1
    jl 7f
    sub r10, 1
    LA rsi, ld_1e1
    call Lmul_rr
    jmp 63b
65: cmp r10, -100
    jg 66f
    add r10, 100
    LA rsi, ld_1em100
    call Lmul_rr
    jmp 65b
66: cmp r10, -10
    jg 67f
    add r10, 10
    LA rsi, ld_1em10
    call Lmul_rr
    jmp 66b
67: cmp r10, -1
    jg 7f
    add r10, 1
    LA rsi, ld_1em1
    call Lmul_rr
    jmp 67b
7:  # r > DBL_MAX (0xfffffffffffff800 * 2^960) → +Inf, else (double)r
    cmp r13, 960
    jg 8f
    jl 71f
    mov rax, 0xfffffffffffff800
    cmp r12, rax
    ja 8f
71: mov rdi, r12
    mov rsi, r13
    call Lld_to_double
    jmp 9f
8:  mov rax, 0x7ff0000000000000
9:  test r15, r15
    jns Latof_ret
    btc rax, 63
Latof_ret:
    # rc: whole text a number → eType; a valid prefix → -1; else 0
    xor edx, edx
    mov rcx, qword ptr [rsp + AT_ETYPE]
    cmp rbx, r14
    jne 2f
    cmp qword ptr [rsp + AT_NDIGIT], 0
    je 2f
    test r11, r11
    jz 2f
    cmp rcx, 0
    jle 2f
    mov rdx, rcx
    LEAVE
2:  cmp rcx, 2
    jl 3f
    cmp qword ptr [rsp + AT_NDIGIT], 0
    je 3f
    cmp rcx, 3
    je 4f
    test r11, r11
    jz 3f
4:  mov rdx, -1
3:  LEAVE
Latof_zero_rc:
    xor eax, eax
    xor edx, edx
    LEAVE

# 0/1 Lisspace(ecx) — leaf; sqlite3Isspace: space, \t \n \v \f \r.
# Clobbers eax, edx
Lisspace:
    mov eax, 1
    cmp ecx, ' '
    je 1f
    lea edx, [rcx - 9]
    cmp edx, 4
    jbe 1f
    xor eax, eax
1:  ret

# ---------------------------------------------------------------------------
#  accumulator
# ---------------------------------------------------------------------------

# ok Lacc_reserve(acc, n) — room for n more bytes
# (arm x19 acc → rbx, x20 new cap → r12, x21 new buffer → r13)
Lacc_reserve:
    ENTER
    mov rbx, rdi
    cmp qword ptr [rdi + ACC_ERR], 0
    jne 8f
    mov rax, qword ptr [rdi + ACC_LEN]
    mov rcx, qword ptr [rdi + ACC_CAP]
    add rax, rsi
    cmp rax, rcx
    jbe 7f
    mov edx, 1000000000             # SQLITE_LIMIT_LENGTH: MEMORY_ITEM_MAX
    LDG r8, _mem_item_max           # (over it: TOOBIG, the result is NULL)
    cmp r8, rdx
    cmovb rdx, r8
    cmp rax, rdx
    jae 8f
    mov rdi, rcx
    lea rsi, [rax + 64]
    call _mem_grow
    mov r12, rax
    mov rdi, rax
    call _arena_alloc
    test rax, rax
    jnz 6f
    call _arena_error               # MEMORY_LIMIT: "out of memory"
    cmp rax, MEM_E_ITEM
    je 8f
    call _sql_throw_nomem
6:  mov r13, rax
    mov rdi, rax
    mov rsi, qword ptr [rbx + ACC_PTR]
    mov rdx, qword ptr [rbx + ACC_LEN]
    call _mem_copy
    mov qword ptr [rbx + ACC_PTR], r13
    mov qword ptr [rbx + ACC_CAP], r12
7:  mov eax, 1
    LEAVE
8:  mov qword ptr [rbx + ACC_ERR], 1
    xor eax, eax
    LEAVE

# Lacc_append(acc, src, n) — sqlite3_str_append (marks the result non-NULL)
Lacc_append:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov qword ptr [rdi + ACC_USED], 1
    mov rsi, rdx
    call Lacc_reserve
    test eax, eax
    jz 9f
    mov rdi, qword ptr [rbx + ACC_PTR]
    mov rax, qword ptr [rbx + ACC_LEN]
    add rdi, rax
    add rax, r13
    mov qword ptr [rbx + ACC_LEN], rax
    mov rsi, r12
    mov rdx, r13
    call _mem_copy
9:  LEAVE

# Lacc_pad(acc, n, ch) — sqlite3_str_appendchar (n <= 0: nothing)
Lacc_pad:
    cmp rsi, 0
    jle 2f
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov qword ptr [rdi + ACC_USED], 1
    call Lacc_reserve
    test eax, eax
    jz 1f
    mov rdi, qword ptr [rbx + ACC_PTR]
    mov rax, qword ptr [rbx + ACC_LEN]
    add rdi, rax
    add rax, r12
    mov qword ptr [rbx + ACC_LEN], rax
3:  mov byte ptr [rdi], r13b
    inc rdi
    dec r12
    jnz 3b
1:  LEAVE
2:  ret

# ---------------------------------------------------------------------------
#  (ptr, len) _sqlu_flt_fmt(bits, precision, flags, width) — the etFLOAT /
#  etEXP / etGENERIC branch of sqlite3_str_vappendf, rendered into the arena
#  (precision < 0 = default 6). ptr 0 when out of memory.
#  (arm x21 flags → rbx, x20 precision → r12, x22 width → r13, x24 xtype →
#   r14, x25 prefix → r15, x26 iDP → [rsp + FF_IDP], x27 e2 → [rsp + FF_E2]
#   then r11; while writing: bufpt rdi, z rsi, n r8, j r9, thousands r10)
# ---------------------------------------------------------------------------
.equ FF_EXPCH, 0            # exponent letter
.equ FF_RTZ,   8
.equ FF_ZOUT,  16
.equ FF_DP,    24
.equ FF_IDP,   32
.equ FF_E2,    40
.equ FF_BITS,  48
.equ FF_FRAME, 64

FN _sqlu_flt_fmt
    ENTER FF_FRAME
    mov qword ptr [rsp + FF_BITS], rdi
    mov r12, rsi                    # precision
    mov rbx, rdx                    # flags
    mov r13, rcx                    # width
    mov rax, rbx
    shr rax, 24
    and eax, 0xff                   # conversion char
    # xtype: 'f' FLOAT; 'e'/'E' EXP; 'g'/'G' GENERIC. Exponent char:
    mov ecx, 'e'
    cmp eax, 'E'
    je 1f
    cmp eax, 'G'
    jne 2f
1:  mov ecx, 'E'
2:  mov qword ptr [rsp + FF_EXPCH], rcx
    mov r14d, ET_FLOAT
    cmp eax, 'f'
    je 3f
    mov r14d, ET_EXP
    or eax, 0x20
    cmp eax, 'e'
    je 3f
    mov r14d, ET_GENERIC
3:  cmp r12, 0
    jge 4f
    mov r12d, 6
4:  mov eax, FP_LIMIT
    cmp r12, rax
    cmovg r12, rax
    # iRound
    cmp r14, ET_FLOAT
    jne 5f
    mov rsi, r12
    neg rsi
    jmp 7f
5:  cmp r14, ET_GENERIC
    jne 6f
    test r12, r12
    jnz 51f
    mov r12d, 1                     # precision 0 → 1
51: mov rsi, r12
    jmp 7f
6:  lea rsi, [r12 + 1]
7:  mov rdi, qword ptr [rsp + FF_BITS]
    mov edx, 16
    test ebx, FF_ALT2
    jz 8f
    mov edx, 26
8:  call Lfpdecode
    LDQ rax, SQT_FPD_SPEC
    test rax, rax
    jz 20f
    # Inf / NaN
    cmp rax, 2
    jne 10f
    LA rdi, s_nan
    mov esi, 3
    test ebx, FF_ZERO
    jz Lff_copy
    LA rdi, s_null
    mov esi, 4
    jmp Lff_copy
10: test ebx, FF_ZERO
    jz 11f
    LAQ rax, SQT_FPD_BUF            # zero pad: 9e+999 style
    mov byte ptr [rax], '9'
    SQLT rcx
    mov qword ptr [rcx + SQT_FPD_Z], rax
    SQLT rcx
    mov qword ptr [rcx + SQT_FPD_N], 1
    SQLT rcx
    mov qword ptr [rcx + SQT_FPD_IDP], 1000
    jmp 20f
11: LAQ rdi, SQT_FPD_BUF            # "-Inf" / "+Inf" / " Inf" / "Inf"
    add rdi, 8
    mov eax, dword ptr [rip + s_inf]
    mov dword ptr [rdi], eax
    mov esi, 4
    SQLT rcx
    cmp qword ptr [rcx + SQT_FPD_SIGN], '-'
    je Lff_copy
    mov rax, rbx
    shr eax, 8
    and eax, 0xff
    jz 12f
    mov byte ptr [rdi], al
    jmp Lff_copy
12: inc rdi
    mov esi, 3
    jmp Lff_copy
20: # prefix
    mov r15, rbx
    shr r15d, 8
    and r15d, 0xff
    SQLT rcx
    cmp qword ptr [rcx + SQT_FPD_SIGN], '-'
    jne 21f
    mov r15d, '-'
21: LDQ rax, SQT_FPD_IDP
    mov qword ptr [rsp + FF_IDP], rax
    lea rcx, [rax - 1]              # exp
    cmp r14, ET_GENERIC
    jne 23f
    cmp r12, 0
    jle 22f
    dec r12
22: # flag_rtz = !alternateform; EXP when exp < -4 || exp > precision
    xor edx, edx
    test ebx, FF_ALT
    sete dl
    cmp rcx, -4
    jl 221f
    cmp rcx, r12
    jg 221f
    sub r12, rcx
    mov r14d, ET_FLOAT
    jmp 24f
221:mov r14d, ET_EXP
    jmp 24f
23: xor edx, edx
    test ebx, FF_ALT2
    setnz dl
24: mov qword ptr [rsp + FF_RTZ], rdx
    xor ecx, ecx                    # e2
    cmp r14, ET_EXP
    je 25f
    mov rcx, qword ptr [rsp + FF_IDP]
    dec rcx
25: mov qword ptr [rsp + FF_E2], rcx
    # buffer: MAX(e2,0) + precision + width + 15 (+ thousands)
    xor eax, eax
    test rcx, rcx
    cmovg rax, rcx
    add rax, r12
    add rax, r13
    add rax, 16
    mov edx, ebx
    shr edx, 16
    and edx, 0xff
    jz 26f
    test rcx, rcx
    jle 26f
    mov r8, rax
    lea rax, [rcx + 2]
    xor edx, edx
    mov ecx, 3
    div rcx
    add rax, r8
26: mov rdi, rax
    call _arena_alloc
    test rax, rax
    jz Lff_fail
    mov qword ptr [rsp + FF_ZOUT], rax
    mov rdi, rax                    # bufpt
    # flag_dp
    xor eax, eax
    test r12, r12
    setg al
    test ebx, FF_ALT
    jz 261f
    mov eax, 1
261:test ebx, FF_ALT2
    jz 262f
    mov eax, 1
262:mov qword ptr [rsp + FF_DP], rax
    test r15, r15
    jz 27f
    mov byte ptr [rdi], r15b
    inc rdi
27: LDQ rsi, SQT_FPD_Z
    LDQ r8, SQT_FPD_N
    xor r9d, r9d                    # j
    mov r10, rbx
    shr r10d, 16
    and r10d, 0xff                  # thousands char
    mov r11, qword ptr [rsp + FF_E2]
    test r11, r11
    jns 28f
    mov byte ptr [rdi], '0'
    inc rdi
    jmp 30f
28: # for(; e2>=0; e2--): digit, then ',' when e2%3==0 && e2>1
    mov al, '0'
    cmp r9, r8
    jge 29f
    mov al, byte ptr [rsi + r9]
    inc r9
29: mov byte ptr [rdi], al
    inc rdi
    test r10, r10
    jz 291f
    cmp r11, 1
    jle 291f
    mov rax, r11
    xor edx, edx
    mov ecx, 3
    div rcx
    test rdx, rdx
    jnz 291f
    mov byte ptr [rdi], r10b
    inc rdi
291:dec r11
    jns 28b
30: cmp qword ptr [rsp + FF_DP], 0
    je 31f
    mov byte ptr [rdi], '.'
    inc rdi
31: inc r11                         # for(e2++; e2<0 && precision>0; ...)
32: test r11, r11
    jns 33f
    cmp r12, 0
    jle 33f
    mov byte ptr [rdi], '0'
    inc rdi
    dec r12
    inc r11
    jmp 32b
33: cmp r12, 0
    jle 35f
    dec r12
    mov al, '0'
    cmp r9, r8
    jge 34f
    mov al, byte ptr [rsi + r9]
    inc r9
34: mov byte ptr [rdi], al
    inc rdi
    jmp 33b
35: cmp qword ptr [rsp + FF_RTZ], 0     # rtz && dp: strip zeros
    je 38f
    cmp qword ptr [rsp + FF_DP], 0
    je 38f
36: mov al, byte ptr [rdi - 1]
    cmp al, '0'
    jne 37f
    dec rdi
    jmp 36b
37: cmp al, '.'
    jne 38f
    test ebx, FF_ALT2
    jz 371f
    mov byte ptr [rdi], '0'
    inc rdi
    jmp 38f
371:dec rdi
38: cmp r14, ET_EXP
    jne 40f
    mov rax, qword ptr [rsp + FF_IDP]
    dec rax                         # exp = iDP - 1
    mov rcx, qword ptr [rsp + FF_EXPCH]
    mov byte ptr [rdi], cl
    inc rdi
    mov cl, '+'
    test rax, rax
    jns 39f
    mov cl, '-'
    neg rax
39: mov byte ptr [rdi], cl
    inc rdi
    cmp rax, 100
    jl 391f
    xor edx, edx
    mov ecx, 100
    div rcx
    add al, '0'
    mov byte ptr [rdi], al
    inc rdi
    mov rax, rdx
391:xor edx, edx
    mov ecx, 10
    div rcx
    add al, '0'
    mov byte ptr [rdi], al
    add dl, '0'
    mov byte ptr [rdi + 1], dl
    add rdi, 2
40: mov rax, qword ptr [rsp + FF_ZOUT]
    mov rdx, rdi
    sub rdx, rax                    # length
    # zero padding (not left-justified, shorter than width)
    test ebx, FF_ZERO
    jz 49f
    test ebx, FF_LEFT
    jnz 49f
    cmp rdx, r13
    jge 49f
    mov r10, r13
    sub r10, rdx                    # nPad
    mov r11, r13                    # for(i=width; i>=nPad; i--) bufpt[i] = bufpt[i-nPad]
41: cmp r11, r10
    jl 42f
    mov rcx, r11
    sub rcx, r10
    movzx ecx, byte ptr [rax + rcx]
    mov byte ptr [rax + r11], cl
    dec r11
    jmp 41b
42: xor r11d, r11d
    test r15, r15
    setnz r11b
43: test r10, r10
    jz 44f
    mov byte ptr [rax + r11], '0'
    inc r11
    dec r10
    jmp 43b
44: mov rdx, r13
49: LEAVE
Lff_copy:
    # a constant string (rdi, rsi): copy it into the arena
    mov rbx, rdi
    mov r12, rsi
    lea rdi, [rsi + 1]
    call _arena_alloc
    test rax, rax
    jz Lff_fail
    mov r13, rax
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r12
    call _mem_copy
    mov rax, r13
    mov rdx, r12
    LEAVE
Lff_fail:
    xor eax, eax
    xor edx, edx
    LEAVE

# (ptr, len) _sqlu_flt_text(bits) — "%!.15g", SQLite's REAL → TEXT
FN _sqlu_flt_text
    mov esi, 15
    mov edx, (FF_ALT2 | ('g' << 24))
    xor ecx, ecx
    jmp _sqlu_flt_fmt

# ---------------------------------------------------------------------------
#  The printf engine: Lvprintf(acc, fmtz, argv, argc) — sqlite3_str_vappendf
#  with SQLITE_PRINTF_SQLFUNC arguments (fmtz is NUL-terminated)
#  (arm x20 fmt → rbx, x27 flags → r12, x25 width → r13, x26 precision →
#   r14, x28 text / longvalue → r15; x19 acc, x21 argv, x22 argc, x23 nUsed
#   and x24 (prefix / type) → frame slots PF_ACC, PF_ARGV, PF_ARGC,
#   PF_NUSED, PF_X24; the format character (w24 while parsing) → r10d.
#   The argument helpers reach the slots through rbp.)
# ---------------------------------------------------------------------------
.equ PF_LONG,     0
.equ PF_LEN,      8
.equ PF_INFO,     16
.equ PF_TMP,      24
.equ PF_BUF,      32        # 16-byte scratch (etCHARX)
.equ PF_ACC,      48
.equ PF_ARGV,     56
.equ PF_ARGC,     64
.equ PF_NUSED,    72
.equ PF_X24,      80
.equ PF_ESC_I,    88
.equ PF_ESC_NULL, 96
.equ PF_ESC_Q,    104
.equ PF_FRAME,    112       # a multiple of 16: [rsp + k] = [rbp + PFB + k]
.equ PFB, -(48 + PF_FRAME)

Lvprintf:
    ENTER PF_FRAME
    mov qword ptr [rsp + PF_ACC], rdi
    mov rbx, rsi                    # fmt
    mov qword ptr [rsp + PF_ARGV], rdx
    mov qword ptr [rsp + PF_ARGC], rcx
    mov qword ptr [rsp + PF_NUSED], 0
Lpf_loop:
    movzx r10d, byte ptr [rbx]
    test r10d, r10d
    jz Lpf_done
    cmp r10d, '%'
    je 2f
    mov r13, rbx
1:  inc rbx
    movzx eax, byte ptr [rbx]
    test eax, eax
    jz 11f
    cmp eax, '%'
    jne 1b
11: mov rdi, qword ptr [rsp + PF_ACC]
    mov rsi, r13
    mov rdx, rbx
    sub rdx, r13
    call Lacc_append
    cmp byte ptr [rbx], 0
    je Lpf_done
2:  inc rbx
    movzx r10d, byte ptr [rbx]
    test r10d, r10d
    jnz 3f
    mov rdi, qword ptr [rsp + PF_ACC]
    LA rsi, s_pct
    mov edx, 1
    call Lacc_append
    jmp Lpf_done
3:  # flags
    xor r13d, r13d                  # width
    mov r14, -1                     # precision
    xor r12d, r12d                  # flags
    mov qword ptr [rsp + PF_LONG], 0
4:  cmp r10d, '-'
    jne 41f
    or r12, FF_LEFT
    jmp 49f
41: cmp r10d, '+'
    jne 42f
    and r12, ~0xff00
    or r12, ('+' << 8)
    jmp 49f
42: cmp r10d, ' '
    jne 43f
    and r12, ~0xff00
    or r12, (' ' << 8)
    jmp 49f
43: cmp r10d, '#'
    jne 44f
    or r12, FF_ALT
    jmp 49f
44: cmp r10d, '!'
    jne 45f
    or r12, FF_ALT2
    jmp 49f
45: cmp r10d, '0'
    jne 46f
    or r12, FF_ZERO
    jmp 49f
46: cmp r10d, ','
    jne 47f
    and r12, ~0xff0000
    or r12, (',' << 16)
    jmp 49f
47: cmp r10d, 'l'
    jne 50f
    mov eax, 1
    inc rbx
    movzx r10d, byte ptr [rbx]
    cmp r10d, 'l'
    jne 471f
    inc rbx
    movzx r10d, byte ptr [rbx]
    mov eax, 2
471:mov qword ptr [rsp + PF_LONG], rax
    jmp Lpf_conv                    # done
50: lea eax, [r10 - '1']
    cmp eax, 8
    ja 55f
    lea eax, [r10 - '0']            # width digits (u32 arithmetic)
51: inc rbx
    movzx r10d, byte ptr [rbx]
    lea ecx, [r10 - '0']
    cmp ecx, 9
    ja 52f
    imul eax, eax, 10
    add eax, ecx
    jmp 51b
52: and eax, 0x7fffffff
    mov r13, rax
    cmp r10d, '.'
    je 53f
    cmp r10d, 'l'
    jne Lpf_conv                    # done
53: dec rbx
    jmp 49f
55: cmp r10d, '*'
    jne 60f
    call Lpf_int_arg
    movsxd r13, eax
    test r13, r13
    jns 56f
    or r12, FF_LEFT
    cmp r13, -2147483647
    jl 551f
    neg r13
    jmp 56f
551:xor r13d, r13d
56: movzx r10d, byte ptr [rbx + 1]
    cmp r10d, '.'
    je 49f
    cmp r10d, 'l'
    je 49f
    inc rbx
    movzx r10d, byte ptr [rbx]
    jmp Lpf_conv
60: cmp r10d, '.'
    jne Lpf_conv                    # default: done
    inc rbx
    movzx r10d, byte ptr [rbx]
    cmp r10d, '*'
    jne 62f
    call Lpf_int_arg
    movsxd r14, eax
    test r14, r14
    jns 61f
    cmp r14, -2147483647
    jl 601f
    neg r14
    jmp 61f
601:mov r14, -1
61: inc rbx
    movzx r10d, byte ptr [rbx]
    jmp 64f
62: xor eax, eax
63: lea ecx, [r10 - '0']
    cmp ecx, 9
    ja 631f
    imul eax, eax, 10
    add eax, ecx
    inc rbx
    movzx r10d, byte ptr [rbx]
    jmp 63b
631:and eax, 0x7fffffff
    mov r14, rax
64: cmp r10d, 'l'
    jne Lpf_conv
    dec rbx
49: inc rbx                         # while( !done && (c=*++fmt)!=0 )
    movzx r10d, byte ptr [rbx]
    test r10d, r10d
    jnz 4b
Lpf_conv:
    # find the conversion
    LA rax, fmtinfo
1:  movzx ecx, byte ptr [rax]
    test ecx, ecx
    jz Lpf_done                     # etINVALID: stop here
    cmp ecx, r10d
    je 2f
    add rax, 6
    jmp 1b
2:  mov qword ptr [rsp + PF_INFO], rax
    movzx ecx, byte ptr [rax + 3]   # type
    cmp ecx, ET_POINTER
    je Lpf_int
    cmp ecx, ET_ORDINAL
    je Lpf_int
    cmp ecx, ET_RADIX
    je Lpf_int
    cmp ecx, ET_DECIMAL
    je Lpf_int
    cmp ecx, ET_FLOAT
    jl 3f
    cmp ecx, ET_GENERIC
    jle Lpf_float
3:  cmp ecx, ET_SIZE
    je Lpf_size
    cmp ecx, ET_PERCENT
    je Lpf_percent
    cmp ecx, ET_CHARX
    je Lpf_charx
    cmp ecx, ET_STRING
    je Lpf_string
    cmp ecx, ET_ESC1
    jl 4f
    cmp ecx, ET_ESC3
    jle Lpf_escape
4:  jmp Lpf_done                    # %T %S: internal only → stop

# --- integers ---------------------------------------------------------------
# (r15 longvalue; after the allocation: bufpt rdi, info rsi)
Lpf_int:
    cmp ecx, ET_DECIMAL
    je 1f
    and r12, ~0xff0000              # cThousand = 0 (radix, ordinal, pointer)
1:  call Lpf_int_arg
    mov r15, rax                    # longvalue
    xor ecx, ecx                    # prefix
    mov rdx, qword ptr [rsp + PF_INFO]
    test byte ptr [rdx + 2], 1
    jz 3f
    test r15, r15
    jns 2f
    neg r15
    mov ecx, '-'
    jmp 3f
2:  mov rcx, r12
    shr ecx, 8
    and ecx, 0xff
3:  mov qword ptr [rsp + PF_X24], rcx
    test r15, r15
    jnz 4f
    and r12, ~FF_ALT
4:  test r12, FF_ZERO
    jz 5f
    xor eax, eax
    test rcx, rcx
    setnz al
    mov rdx, r13
    sub rdx, rax
    cmp r14, rdx
    cmovl r14, rdx
5:  # buffer: precision + 10 + precision/3 (at least 70)
    xor eax, eax
    test r14, r14
    cmovg rax, r14
    mov rcx, rax
    xor edx, edx
    mov r8d, 3
    div r8
    add rax, rcx
    add rax, 80
    mov qword ptr [rsp + PF_TMP], rax
    mov rdi, rax
    call _arena_alloc
    test rax, rax
    jz Lpf_oom
    mov rdi, qword ptr [rsp + PF_TMP]
    lea rdi, [rax + rdi - 1]        # bufpt = &zOut[nOut-1]
    mov qword ptr [rsp + PF_LEN], rdi   # end marker
    mov rsi, qword ptr [rsp + PF_INFO]
    cmp byte ptr [rsi + 3], ET_ORDINAL
    jne 7f
    mov rax, r15
    xor edx, edx
    mov ecx, 10
    div rcx
    mov r8, rdx                     # x = longvalue % 10
    xor edx, edx
    div rcx                         # rdx = (longvalue/10)%10
    cmp r8, 4
    jae 6f
    cmp rdx, 1
    jne 61f
6:  xor r8d, r8d
61: LA r9, zord
    lea r9, [r9 + r8*2]
    mov al, byte ptr [r9 + 1]
    dec rdi
    mov byte ptr [rdi], al
    mov al, byte ptr [r9]
    dec rdi
    mov byte ptr [rdi], al
7:  movzx r8d, byte ptr [rsi + 1]   # base
    movzx r9d, byte ptr [rsi + 4]   # charset
    LA rcx, adigits
    add r9, rcx
    mov rax, r15
8:  xor edx, edx
    div r8
    movzx edx, byte ptr [r9 + rdx]
    dec rdi
    mov byte ptr [rdi], dl
    test rax, rax
    jnz 8b
    mov r10, qword ptr [rsp + PF_LEN]
    sub r10, rdi                    # length
9:  cmp r14, r10
    jle 10f
    dec rdi
    mov byte ptr [rdi], '0'
    inc r10
    jmp 9b
10: mov r11, r12                    # thousands
    shr r11, 16
    and r11d, 0xff
    jz 13f
    lea rax, [r10 - 1]
    xor edx, edx
    mov ecx, 3
    div rcx                         # rax = nn
    lea r8, [rdx + 1]               # ix
    sub rdi, rax
    xor ecx, ecx                    # idx
11: test rax, rax
    jz 13f
    lea rdx, [rcx + rax]
    movzx edx, byte ptr [rdi + rdx]
    mov byte ptr [rdi + rcx], dl
    dec r8
    jnz 12f
    inc rcx
    mov byte ptr [rdi + rcx], r11b
    dec rax
    mov r8d, 3
12: inc rcx
    jmp 11b
13: mov rcx, qword ptr [rsp + PF_X24]
    test rcx, rcx
    jz 14f
    dec rdi
    mov byte ptr [rdi], cl
14: test r12, FF_ALT
    jz 16f
    mov rsi, qword ptr [rsp + PF_INFO]
    movzx eax, byte ptr [rsi + 5]
    test eax, eax
    jz 16f
    LA rcx, aprefix
    add rcx, rax
15: movzx eax, byte ptr [rcx]
    inc rcx
    test eax, eax
    jz 16f
    dec rdi
    mov byte ptr [rdi], al
    jmp 15b
16: mov r10, qword ptr [rsp + PF_LEN]
    sub r10, rdi
    mov r15, rdi
    mov qword ptr [rsp + PF_LEN], r10
    jmp Lpf_out

# --- floats -----------------------------------------------------------------
Lpf_float:
    call Lpf_real_arg
    mov rdi, rax
    mov rcx, qword ptr [rsp + PF_INFO]
    movzx edx, byte ptr [rcx]
    shl rdx, 24
    or rdx, r12
    mov rsi, r14
    mov rcx, r13
    call _sqlu_flt_fmt
    test rax, rax
    jz Lpf_oom
    mov r15, rax
    mov qword ptr [rsp + PF_LEN], rdx
    jmp Lpf_out

Lpf_size:
    LA r15, s_empty
    mov qword ptr [rsp + PF_LEN], 0
    xor r13d, r13d
    jmp Lpf_out

Lpf_percent:
    LA r15, s_pct
    mov qword ptr [rsp + PF_LEN], 1
    jmp Lpf_out

# --- %c ---------------------------------------------------------------------
Lpf_charx:
    call Lpf_text_arg               # (ptr, len, isnull)
    lea r15, [rsp + PF_BUF]
    mov r8d, 1
    mov byte ptr [r15], 0
    test rcx, rcx
    jnz 3f
    xor r9d, r9d
    test rdx, rdx
    jz 1f
    movzx r9d, byte ptr [rax]
1:  mov byte ptr [r15], r9b
    mov ecx, r9d
    and ecx, 0xc0
    cmp ecx, 0xc0
    jne 3f
2:  cmp r8, 4
    jge 3f
    cmp r8, rdx
    jge 3f
    movzx ecx, byte ptr [rax + r8]
    mov r9d, ecx
    and r9d, 0xc0
    cmp r9d, 0x80
    jne 3f
    mov byte ptr [r15 + r8], cl
    inc r8
    jmp 2b
3:  mov qword ptr [rsp + PF_LEN], r8
    cmp r14, 1
    jle 6f
    # precision > 1: the character precision times
    lea rax, [r14 - 1]
    sub r13, rax
    cmp r13, 1
    jle 4f
    test r12, FF_LEFT
    jnz 4f
    mov rdi, qword ptr [rsp + PF_ACC]
    lea rsi, [r13 - 1]
    mov edx, ' '
    call Lacc_pad
    xor r13d, r13d
4:  dec r14
    mov rsi, qword ptr [rsp + PF_LEN]   # room for all copies at once (a size
    imul rsi, r14                       # over the limit fails here, at once)
    mov rdi, qword ptr [rsp + PF_ACC]
    call Lacc_reserve
5:  test r14, r14
    jz 6f
    mov rax, qword ptr [rsp + PF_ACC]
    cmp qword ptr [rax + ACC_ERR], 0
    jne 6f
    mov rdi, qword ptr [rsp + PF_ACC]
    mov rsi, r15
    mov rdx, qword ptr [rsp + PF_LEN]
    call Lacc_append
    dec r14
    jmp 5b
6:  or r12, FF_ALT2
    jmp Lpf_adjust

# --- %s %z ------------------------------------------------------------------
Lpf_string:
    call Lpf_text_arg
    mov r15, rax
    test rax, rax
    jz 1f
    test rcx, rcx
    jz 2f
1:  LA r15, s_empty
    xor edx, edx
2:  # strlen semantics: stop at a NUL
    xor eax, eax
3:  cmp rax, rdx
    jge 4f
    cmp byte ptr [r15 + rax], 0
    je 4f
    inc rax
    jmp 3b
4:  mov rdx, rax                    # available bytes
    test r14, r14
    js 8f
    test r12, FF_ALT2
    jz 6f
    xor eax, eax                    # precision characters
    mov rcx, r14
5:  test rcx, rcx
    jz 7f
    cmp rax, rdx
    jge 7f
    movzx r8d, byte ptr [r15 + rax]
    inc rax
    dec rcx
    cmp r8d, 0xc0
    jb 5b
51: cmp rax, rdx
    jge 7f
    movzx r8d, byte ptr [r15 + rax]
    and r8d, 0xc0
    cmp r8d, 0x80
    jne 5b
    inc rax
    jmp 51b
6:  mov rax, rdx
    cmp r14, rdx
    cmovl rax, r14
7:  mov rdx, rax
8:  mov qword ptr [rsp + PF_LEN], rdx
    jmp Lpf_adjust

# --- %q %Q %w ----------------------------------------------------------------
# (type in PF_X24; counting: i rax, n rcx, k r11, len rdx, isnull r9,
#  quote r10; copying: i r8, j rcx)
Lpf_escape:
    mov rax, qword ptr [rsp + PF_INFO]
    movzx eax, byte ptr [rax + 3]   # type
    mov qword ptr [rsp + PF_X24], rax
    call Lpf_text_arg
    mov r15, rax
    xor r9d, r9d                    # isnull
    test rax, rax
    jz 1f
    test rcx, rcx
    jz 2f
1:  mov r9d, 1
    LA r15, s_pNULL
    mov edx, 6
    cmp qword ptr [rsp + PF_X24], ET_ESC2
    jne 2f
    LA r15, s_NULL
    mov edx, 4
2:  mov r10d, QUOTE1
    cmp qword ptr [rsp + PF_X24], ET_ESC3
    jne 3f
    mov r10d, QUOTE2
3:  xor eax, eax                    # i bytes taken
    xor ecx, ecx                    # n quotes
    mov r11, r14                    # k = precision characters
4:  test r11, r11
    jz 7f
    cmp rax, rdx
    jge 7f
    movzx r8d, byte ptr [r15 + rax]
    test r8d, r8d
    jz 7f
    cmp r8d, r10d
    jne 5f
    inc rcx
5:  test r12, FF_ALT2
    jz 6f
    mov esi, r8d
    and esi, 0xc0
    cmp esi, 0xc0
    jne 6f
51: lea rsi, [rax + 1]
    cmp rsi, rdx
    jge 6f
    movzx edi, byte ptr [r15 + rsi]
    and edi, 0xc0
    cmp edi, 0x80
    jne 6f
    mov rax, rsi
    jmp 51b
6:  inc rax
    dec r11
    jmp 4b
7:  mov qword ptr [rsp + PF_ESC_I], rax
    mov qword ptr [rsp + PF_ESC_NULL], r9
    mov qword ptr [rsp + PF_ESC_Q], r10
    lea rdi, [rax + rcx + 4]
    call _arena_alloc
    test rax, rax
    jz Lpf_oom
    mov r8, qword ptr [rsp + PF_ESC_I]
    mov r9, qword ptr [rsp + PF_ESC_NULL]
    mov r10, qword ptr [rsp + PF_ESC_Q]
    mov r11, qword ptr [rsp + PF_X24]
    xor ecx, ecx                    # j
    test r9, r9
    jnz 8f
    cmp r11, ET_ESC2
    jne 8f
    mov byte ptr [rax + rcx], r10b
    inc rcx
8:  xor edx, edx
9:  cmp rdx, r8
    jge 10f
    movzx esi, byte ptr [r15 + rdx]
    mov byte ptr [rax + rcx], sil
    inc rcx
    cmp esi, r10d
    jne 91f
    mov byte ptr [rax + rcx], sil
    inc rcx
91: inc rdx
    jmp 9b
10: test r9, r9
    jnz 11f
    cmp r11, ET_ESC2
    jne 11f
    mov byte ptr [rax + rcx], r10b
    inc rcx
11: mov r15, rax
    mov qword ptr [rsp + PF_LEN], rcx
    # fall through: adjust_width_for_utf8
Lpf_adjust:
    test r12, FF_ALT2
    jz Lpf_out
    cmp r13, 0
    jle Lpf_out
    mov rax, qword ptr [rsp + PF_LEN]
1:  test rax, rax
    jz Lpf_out
    dec rax
    movzx ecx, byte ptr [r15 + rax]
    and ecx, 0xc0
    cmp ecx, 0x80
    jne 1b
    inc r13
    jmp 1b

# --- the field: r15 = text, PF_LEN = length, r13 = width ----------------------
Lpf_out:
    mov rax, qword ptr [rsp + PF_LEN]
    sub r13, rax
    cmp r13, 0
    jle 2f
    test r12, FF_LEFT
    jnz 1f
    mov rdi, qword ptr [rsp + PF_ACC]
    mov rsi, r13
    mov edx, ' '
    call Lacc_pad
1:  mov rdi, qword ptr [rsp + PF_ACC]
    mov rsi, r15
    mov rdx, qword ptr [rsp + PF_LEN]
    call Lacc_append
    test r12, FF_LEFT
    jz 3f
    mov rdi, qword ptr [rsp + PF_ACC]
    mov rsi, r13
    mov edx, ' '
    call Lacc_pad
    jmp 3f
2:  mov rdi, qword ptr [rsp + PF_ACC]
    mov rsi, r15
    mov rdx, qword ptr [rsp + PF_LEN]
    call Lacc_append
3:  inc rbx
    jmp Lpf_loop
Lpf_oom:
    mov rax, qword ptr [rsp + PF_ACC]
    mov qword ptr [rax + ACC_ERR], 1
Lpf_done:
    LEAVE

# rcx Lpf_slot — leaf; the next argument's slot (rcx) and nUsed++, or CF
# set when none is left (Lvprintf's frame through rbp). Clobbers rax
Lpf_slot:
    mov rax, qword ptr [rbp + PFB + PF_NUSED]
    cmp rax, qword ptr [rbp + PFB + PF_ARGC]
    jge 1f
    lea rcx, [rax + 1]
    mov qword ptr [rbp + PFB + PF_NUSED], rcx
    lea rax, [rax + rax*2]
    mov rcx, qword ptr [rbp + PFB + PF_ARGV]
    lea rcx, [rcx + rax*8]
    clc
    ret
1:  stc
    ret

# int Lpf_int_arg — getIntArg
Lpf_int_arg:
    call Lpf_slot
    jc 1f
    mov rdi, qword ptr [rcx]
    mov rsi, qword ptr [rcx + 8]
    mov rdx, qword ptr [rcx + 16]
    jmp _sql_int
1:  xor eax, eax
    ret

# bits Lpf_real_arg — getDoubleArg
Lpf_real_arg:
    call Lpf_slot
    jc 1f
    mov rdi, qword ptr [rcx]
    mov rsi, qword ptr [rcx + 8]
    mov rdx, qword ptr [rcx + 16]
    jmp _sql_real
1:  xor eax, eax
    ret

# (ptr, len, isnull) Lpf_text_arg — getTextArg (no more arguments: NULL)
Lpf_text_arg:
    call Lpf_slot
    jc 1f
    mov rdi, rcx
    jmp _sqlu_text
1:  xor eax, eax
    xor edx, edx
    mov ecx, 1
    ret

# ---------------------------------------------------------------------------
#  printf(FORMAT, ...) / format(FORMAT, ...) — printfFunc
#  (arm x19 argv → rbx, x20 argc → r12, x21/x22 format text → r13/r14, x23
#   its NUL-terminated copy → r15; the accumulator at [rsp])
# ---------------------------------------------------------------------------
FN _sqlf_printf
    ENTER ACC_SIZE
    mov rbx, rdi
    mov r12, rsi
    cmp r12, 1
    jl 8f
    call _sqlu_text
    test rcx, rcx
    jnz 8f
    mov r13, rax
    mov r14, rdx
    lea rdi, [rdx + 1]              # a NUL-terminated copy
    call _arena_alloc
    test rax, rax
    jz 8f
    mov r15, rax
    mov rdi, rax
    mov rsi, r13
    mov rdx, r14
    call _mem_copy
    mov byte ptr [rax], 0
    xor eax, eax
    mov qword ptr [rsp], rax
    mov qword ptr [rsp + 8], rax
    mov qword ptr [rsp + 16], rax
    mov qword ptr [rsp + 24], rax
    mov qword ptr [rsp + 32], rax
    mov qword ptr [rsp + 40], rax
    mov rdi, rsp
    mov rsi, r15
    lea rdx, [rbx + 24]
    lea rcx, [r12 - 1]
    call Lvprintf
    cmp qword ptr [rsp + ACC_ERR], 0
    jne 8f
    cmp qword ptr [rsp + ACC_USED], 0
    je 8f
    mov eax, V_STR
    mov rdx, qword ptr [rsp + ACC_PTR]
    mov rcx, qword ptr [rsp + ACC_LEN]
    LEAVE
8:  mov eax, V_NULL
    LEAVE

# ---------------------------------------------------------------------------
#  quote(X) — sqlite3QuoteValue
#  (arm x28 ctx → rbx, x21/x22 the value's a/b → r12/r13, x23/x24 the
#   result → r14/r15)
# ---------------------------------------------------------------------------
FN _sqlf_quote
    ENTER
    mov rbx, rdx
    mov rax, qword ptr [rdi]
    mov r12, qword ptr [rdi + 8]
    mov r13, qword ptr [rdi + 16]
    cmp rax, V_FLOAT
    je Lq_real
    cmp rax, V_INT
    je Lq_int
    cmp rax, V_BLOB
    je Lq_blob
    cmp rax, V_STR
    je Lq_text
    mov eax, V_STR
    LA rdx, s_NULL
    mov ecx, 4
    LEAVE
Lq_int:
    mov rdi, rax
    mov rsi, r12
    mov rdx, r13
    call _sql_to_text
    LEAVE
Lq_real:
    # "%!0.15g"; when that does not read back exactly, "%!0.20e"
    mov rdi, r12
    mov esi, 15
    mov edx, (FF_ALT2 | FF_ZERO | ('g' << 24))
    xor ecx, ecx
    call _sqlu_flt_fmt
    test rax, rax
    jz 8f
    mov r14, rax
    mov r15, rdx
    mov rdi, rax
    mov rsi, rdx
    call _sqlu_atof
    cmp rax, r12
    je 1f
    movq xmm0, rax                  # r1 != r2 as doubles (0.0 == -0.0)
    movq xmm1, r12
    ucomisd xmm0, xmm1
    jp 2f
    je 1f
2:  mov rdi, r12
    mov esi, 20
    mov edx, (FF_ALT2 | FF_ZERO | ('e' << 24))
    xor ecx, ecx
    call _sqlu_flt_fmt
    test rax, rax
    jz 8f
    mov r14, rax
    mov r15, rdx
1:  mov eax, V_STR
    mov rdx, r14
    mov rcx, r15
    LEAVE
Lq_blob:
    lea rdi, [r13*2 + 3]
    mov rsi, rbx
    call _sqlu_alloc
    test rax, rax
    jz 8f
    mov r14, rax
    mov byte ptr [rax], 'X'
    mov byte ptr [rax + 1], QUOTE1
    add rax, 2
    LA r8, adigits
    xor ecx, ecx
2:  cmp rcx, r13
    jge 3f
    movzx edx, byte ptr [r12 + rcx]
    mov esi, edx
    shr esi, 4
    movzx esi, byte ptr [r8 + rsi]
    mov byte ptr [rax], sil
    and edx, 15
    movzx edx, byte ptr [r8 + rdx]
    mov byte ptr [rax + 1], dl
    add rax, 2
    inc rcx
    jmp 2b
3:  mov byte ptr [rax], QUOTE1
    inc rax
    mov rdx, r14
    mov rcx, rax
    sub rcx, r14
    mov eax, V_STR
    LEAVE
Lq_text:
    # "%Q": up to the first NUL, ' doubled, in quotes
    xor eax, eax
    xor ecx, ecx                    # quotes
4:  cmp rax, r13
    jge 5f
    movzx edx, byte ptr [r12 + rax]
    test edx, edx
    jz 5f
    cmp edx, QUOTE1
    jne 41f
    inc rcx
41: inc rax
    jmp 4b
5:  mov r15, rax
    lea rdi, [rax + rcx + 2]
    mov rsi, rbx
    call _sqlu_alloc
    test rax, rax
    jz 8f
    mov r14, rax
    mov byte ptr [rax], QUOTE1
    inc rax
    xor ecx, ecx
6:  cmp rcx, r15
    jge 7f
    movzx edx, byte ptr [r12 + rcx]
    mov byte ptr [rax], dl
    inc rax
    cmp edx, QUOTE1
    jne 61f
    mov byte ptr [rax], dl
    inc rax
61: inc rcx
    jmp 6b
7:  mov byte ptr [rax], QUOTE1
    inc rax
    mov rdx, r14
    mov rcx, rax
    sub rcx, r14
    mov eax, V_STR
    LEAVE
8:  mov eax, V_NULL
    LEAVE
