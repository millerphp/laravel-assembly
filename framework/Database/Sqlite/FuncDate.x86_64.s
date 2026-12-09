# ============================================================================
#  SQL function library — date and time (x86-64 port of FuncDate.arm64.s):
#  date, time, datetime, julianday, unixepoch, strftime, timediff,
#  current_date/time/timestamp. SQLite 3.45.2's date.c, routine by routine
#  (comments name the C function). Contract: framework/View/ENGINE.md,
#  "SQL engine".
#
#  Deviation: there is no timezone database, so 'localtime' and 'utc' treat
#  local time as UTC (the oracle runs with TZ=UTC, where they agree).
#  'now' is the statement time (_sql_now): the real clock, as PDO's SQLite.
#
#  Floating point: scalar SSE2 only, the arm64 operations one for one (no
#  FMA, no x87, no SSE4.1). arm64's saturating fcvtzs is the FCVTZS macro;
#  fcmp conditions become ucomisd with the operands ordered so that the
#  unordered case falls the same way.
#
#  Register mapping: arm x19..x23 → rbx, r12, r13, r14, r15; the extra
#  callee-saved registers (x24..x28) live in ENTER locals, noted per routine.
#  Internal helpers take their arguments in rdi, rsi, rdx, rcx, r8 (arm
#  x0..x4) and return in rax (, rdx); the leaf helpers note what they touch.
# ============================================================================
.include "laravel.inc"
.include "sqlite.inc"

# arm64 fcvtzs: truncate toward zero, saturating; NaN → 0 (cvttsd2si gives
# 0x8000000000000000 for NaN and out-of-range values; fix those up)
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

# struct DateTime
.equ DT_IJD,    0
.equ DT_Y,      8
.equ DT_M,      16
.equ DT_D,      24
.equ DT_H,      32
.equ DT_MI,     40
.equ DT_TZ,     48
.equ DT_S,      56          # double
.equ DT_VJD,    64
.equ DT_RAWS,   65
.equ DT_VYMD,   66
.equ DT_VHMS,   67
.equ DT_VTZ,    68
.equ DT_TZSET,  69
.equ DT_ERR,    70
.equ DT_SUBSEC, 71
.equ DT_SIZE,   80

.equ JD_EPOCH_MS, 210866760000000     # 1970-01-01 as julian day * 86400000
.equ JD_MAX,      464269060799999     # 9999-12-31 23:59:59.999

.equ FF_ZERO, 2

SECTION_CONST
.p2align 3
# aXformType: nName, name (8 bytes), rLimit (as double), rXform
l_xform:
    .quad 6
    .ascii "second\0\0"
    .quad 0x42fa640480000000, 0x3ff0000000000000
    .quad 6
    .ascii "minute\0\0"
    .quad 0x429c267b20000000, 0x404e000000000000
    .quad 4
    .ascii "hour\0\0\0\0"
    .quad 0x423e073600000000, 0x40ac200000000000
    .quad 3
    .ascii "day\0\0\0\0\0"
    .quad 0x41547f8b40000000, 0x40f5180000000000
    .quad 5
    .ascii "month\0\0\0"
    .quad 0x41058d1000000000, 0x4143c68000000000
    .quad 4
    .ascii "year\0\0\0\0"
    .quad 0x40ccbc8000000000, 0x417e133800000000
    .quad 0

c_1524_5:     .quad 0x4097d20000000000   # 1524.5
c_86400000:   .quad 0x4194997000000000   # 86400000.0
c_1000:       .quad 0x408f400000000000   # 1000.0
c_half:       .quad 0x3fe0000000000000   # 0.5
c_mhalf:      .quad 0xbfe0000000000000   # -0.5
c_one:        .quad 0x3ff0000000000000   # 1.0
c_7:          .quad 0x401c000000000000   # 7.0
c_10:         .quad 0x4024000000000000   # 10.0
c_48:         .quad 0x4048000000000000   # 48.0 (arm: 24.0 + 24.0)
c_5373484_5:  .quad 0x41547f8b20000000   # 5373484.5
c_1867216_25: .quad 0x413c7dd040000000   # 1867216.25
c_36524_25:   .quad 0x40e1d58800000000   # 36524.25
c_122_1:      .quad 0x405e866666666666   # 122.1
c_365_25:     .quad 0x4076d40000000000   # 365.25
c_30_6001:    .quad 0x403e99a027525461   # 30.6001
c_0_001:      .quad 0x3f50624dd2f1a9fc   # 0.001
c_jdepoch:    .quad 0x42e7f907ca644000   # 210866760000000.0
c_jdlimit:    .quad 0x42fa6401072fe000   # 464269060800000.0
c_59_999:     .quad 0x404dffdf3b645a1d   # 59.999

SECTION_CSTRING
s_now:       .asciz "now"
s_subsec:    .asciz "subsec"
s_subsecond: .asciz "subsecond"
s_auto:      .asciz "auto"
s_julianday: .asciz "julianday"
s_localtime: .asciz "localtime"
s_unixepoch: .asciz "unixepoch"
s_utc:       .asciz "utc"
s_weekday:   .asciz "weekday "
s_startof:   .asciz "start of "
s_month:     .asciz "month"
s_year:      .asciz "year"
s_day:       .asciz "day"
s_AM:        .asciz "AMPMampm"

SECTION_TEXT

# ---------------------------------------------------------------------------
#  small helpers
# ---------------------------------------------------------------------------

# 0/1 Lisdigit(c) — leaf (rax)
Lisdigit:
    lea eax, [rdi - '0']
    cmp eax, 9
    setbe al
    movzx eax, al
    ret

# 0/1 Lisspace(c) — leaf (rax); sqlite3Isspace
Lisspace:
    cmp edi, ' '
    je 1f
    lea eax, [rdi - 9]
    cmp eax, 4
    jbe 1f
    xor eax, eax
    ret
1:  mov eax, 1
    ret

# (val, ok) Lgetdig(z, n, min, max, nextc) — leaf (rax, rdx, r9-r11); one
# getDigits() item: exactly n digits in [min, max], followed by nextc
# (0: anything)
Lgetdig:
    xor r9d, r9d
    xor r10d, r10d
1:  cmp r10, rsi
    jge 2f
    movzx r11d, byte ptr [rdi + r10]
    sub r11d, '0'
    cmp r11d, 9
    ja 8f
    imul r9, r9, 10
    add r9, r11
    inc r10
    jmp 1b
2:  cmp r9, rdx
    jl 8f
    cmp r9, rcx
    jg 8f
    test r8, r8
    jz 3f
    movzx r11d, byte ptr [rdi + rsi]
    cmp r11d, r8d
    jne 8f
3:  mov rax, r9
    mov edx, 1
    ret
8:  xor edx, edx
    ret

# eq Lstricmp(z, cstr) — leaf (rax, rcx, rdx, rdi, rsi); sqlite3_stricmp:
# ASCII case-insensitive equal
Lstricmp:
1:  movzx eax, byte ptr [rdi]
    inc rdi
    movzx ecx, byte ptr [rsi]
    inc rsi
    lea edx, [rax - 'A']
    cmp edx, 25
    ja 2f
    add eax, 32
2:  lea edx, [rcx - 'A']
    cmp edx, 25
    ja 3f
    add ecx, 32
3:  cmp eax, ecx
    jne 8f
    test eax, eax
    jnz 1b
    mov eax, 1
    ret
8:  xor eax, eax
    ret

# eq Lstrnicmp(z, cstr, n) — leaf (rax, rcx, rdx, rdi, rsi, r8); first n
# bytes case-insensitively equal
Lstrnicmp:
1:  test rdx, rdx
    jz 9f
    movzx eax, byte ptr [rdi]
    inc rdi
    movzx ecx, byte ptr [rsi]
    inc rsi
    lea r8d, [rax - 'A']
    cmp r8d, 25
    ja 2f
    add eax, 32
2:  lea r8d, [rcx - 'A']
    cmp r8d, 25
    ja 3f
    add ecx, 32
3:  cmp eax, ecx
    jne 8f
    test eax, eax
    jz 9f
    dec rdx
    jmp 1b
9:  mov eax, 1
    ret
8:  xor eax, eax
    ret

# len Lstrlen(z) — leaf (rax)
Lstrlen:
    mov rax, rdi
1:  cmp byte ptr [rax], 0
    je 2f
    inc rax
    jmp 1b
2:  sub rax, rdi
    ret

# datetimeError(p) — leaf (rax)
Ldt_error:
    xor eax, eax
    .irp off, 0, 8, 16, 24, 32, 40, 48, 56, 64, 72
    mov qword ptr [rdi + \off], rax
    .endr
    mov byte ptr [rdi + DT_ERR], 1
    ret

# Ldt_zero2(p) — leaf (rax); memset(p, 0, DT_SIZE)
Ldt_zero2:
    xor eax, eax
    .irp off, 0, 8, 16, 24, 32, 40, 48, 56, 64, 72
    mov qword ptr [rdi + \off], rax
    .endr
    ret

# cstr Ltext_z(slot*) — the value's text, NUL-terminated in the arena; 0 for NULL
Ltext_z:
    push rbx                        # rbx text (x19)
    push r12                        # r12 len (x20)
    sub rsp, 8                      # [rsp] copy
    call _sqlu_text
    test rcx, rcx
    jnz 8f
    mov rbx, rax
    mov r12, rdx
    lea rdi, [rdx + 1]
    call _arena_alloc
    test rax, rax
    jz 8f
    mov qword ptr [rsp], rax
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r12
    call _mem_copy
    mov byte ptr [rax], 0
    mov rax, qword ptr [rsp]
    jmp 9f
8:  xor eax, eax
9:  add rsp, 8
    pop r12
    pop rbx
    ret

# ---------------------------------------------------------------------------
#  parseTimezone(z, p) → 0 ok / 1 error
#   rbx z (x19), r12 p (x20), r13 sign (x21), r14 hours (x22)
# ---------------------------------------------------------------------------
Lparse_tz:
    ENTER
    mov rbx, rdi
    mov r12, rsi
1:  movzx edi, byte ptr [rbx]
    call Lisspace
    test rax, rax
    jz 2f
    inc rbx
    jmp 1b
2:  mov qword ptr [r12 + DT_TZ], 0
    movzx eax, byte ptr [rbx]
    mov r13, -1
    cmp eax, '-'
    je 3f
    mov r13d, 1
    cmp eax, '+'
    je 3f
    mov ecx, eax
    or ecx, 0x20
    cmp ecx, 'z'
    je 5f
    test eax, eax
    setne al
    movzx eax, al
    LEAVE
3:  inc rbx
    mov rdi, rbx
    mov esi, 2
    xor edx, edx
    mov ecx, 14
    mov r8d, ':'
    call Lgetdig
    test rdx, rdx
    jz 8f
    mov r14, rax
    lea rdi, [rbx + 3]
    mov esi, 2
    xor edx, edx
    mov ecx, 59
    xor r8d, r8d
    call Lgetdig
    test rdx, rdx
    jz 8f
    imul rcx, r14, 60
    add rax, rcx
    imul rax, r13
    mov qword ptr [r12 + DT_TZ], rax
    add rbx, 5
    jmp 6f
5:  inc rbx
6:  movzx edi, byte ptr [rbx]
    call Lisspace
    test rax, rax
    jz 7f
    inc rbx
    jmp 6b
7:  mov byte ptr [r12 + DT_TZSET], 1
    movzx eax, byte ptr [rbx]
    test eax, eax
    setne al
    movzx eax, al
    LEAVE
8:  mov eax, 1
    LEAVE

# ---------------------------------------------------------------------------
#  parseHhMmSs(z, p) → 0 ok / 1 error
#   rbx z (x19), r12 p (x20), r13 h (x21), r14 m (x22), r15 s (x23);
#   local [rsp] the fraction's bits (x24)
# ---------------------------------------------------------------------------
Lparse_hms:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov esi, 2
    xor edx, edx
    mov ecx, 24
    mov r8d, ':'
    call Lgetdig
    test rdx, rdx
    jz 8f
    mov r13, rax                    # h
    lea rdi, [rbx + 3]
    mov esi, 2
    xor edx, edx
    mov ecx, 59
    xor r8d, r8d
    call Lgetdig
    test rdx, rdx
    jz 8f
    mov r14, rax                    # m
    add rbx, 5
    xor r15d, r15d                  # s
    mov qword ptr [rsp], 0          # ms bits
    cmp byte ptr [rbx], ':'
    jne 5f
    inc rbx
    mov rdi, rbx
    mov esi, 2
    xor edx, edx
    mov ecx, 59
    xor r8d, r8d
    call Lgetdig
    test rdx, rdx
    jz 8f
    mov r15, rax
    add rbx, 2
    cmp byte ptr [rbx], '.'
    jne 5f
    movzx edi, byte ptr [rbx + 1]
    call Lisdigit
    test rax, rax
    jz 5f
    inc rbx
    xorpd xmm0, xmm0                # ms
    movsd xmm1, qword ptr [rip + c_one]     # rScale
    movsd xmm2, qword ptr [rip + c_10]
1:  movzx eax, byte ptr [rbx]
    lea ecx, [rax - '0']
    cmp ecx, 9
    ja 2f
    mulsd xmm0, xmm2                # ms*10.0 + *zDate - '0', as C groups it
    cvtsi2sd xmm3, eax
    addsd xmm0, xmm3
    subsd xmm0, qword ptr [rip + c_48]
    mulsd xmm1, xmm2
    inc rbx
    jmp 1b
2:  divsd xmm0, xmm1
    movsd qword ptr [rsp], xmm0
5:  mov byte ptr [r12 + DT_VJD], 0
    mov byte ptr [r12 + DT_RAWS], 0
    mov byte ptr [r12 + DT_VHMS], 1
    mov qword ptr [r12 + DT_H], r13
    mov qword ptr [r12 + DT_MI], r14
    cvtsi2sd xmm0, r15
    addsd xmm0, qword ptr [rsp]
    movsd qword ptr [r12 + DT_S], xmm0
    mov rdi, rbx
    mov rsi, r12
    call Lparse_tz
    test rax, rax
    jnz 8f
    cmp qword ptr [r12 + DT_TZ], 0
    setne al
    mov byte ptr [r12 + DT_VTZ], al
    xor eax, eax
    LEAVE
8:  mov eax, 1
    LEAVE

# ---------------------------------------------------------------------------
#  computeJD(p) — leaf (rax, rcx, rdx, rsi, r8-r11, xmm0, xmm1)
#   r8 Y (x10), r9 M (x11), r10 D (x12), rsi B (x9), r11 the result (x14)
# ---------------------------------------------------------------------------
Lcompute_jd:
    cmp byte ptr [rdi + DT_VJD], 0
    je 1f
    ret
1:  mov r8d, 2000
    mov r9d, 1
    mov r10d, 1
    cmp byte ptr [rdi + DT_VYMD], 0
    je 2f
    mov r8, qword ptr [rdi + DT_Y]
    mov r9, qword ptr [rdi + DT_M]
    mov r10, qword ptr [rdi + DT_D]
2:  cmp r8, -4713
    jl Ldt_error
    cmp r8, 9999
    jg Ldt_error
    cmp byte ptr [rdi + DT_RAWS], 0
    jne Ldt_error
    cmp r9, 2
    jg 3f
    dec r8
    add r9, 12
3:  mov rax, r8
    cqo
    mov ecx, 100
    idiv rcx                        # A
    mov r11, rax
    cqo
    mov ecx, 4
    idiv rcx
    mov esi, 2
    sub rsi, r11
    add rsi, rax                    # B
    lea rax, [r8 + 4716]
    imul rax, rax, 36525
    cqo
    mov ecx, 100
    idiv rcx
    mov r11, rax                    # X1
    lea rax, [r9 + 1]
    imul rax, rax, 306001
    cqo
    mov ecx, 10000
    idiv rcx                        # X2
    add r11, rax
    add r11, r10
    add r11, rsi
    cvtsi2sd xmm0, r11
    subsd xmm0, qword ptr [rip + c_1524_5]
    mulsd xmm0, qword ptr [rip + c_86400000]
    FCVTZS r11, xmm0
    mov byte ptr [rdi + DT_VJD], 1
    cmp byte ptr [rdi + DT_VHMS], 0
    je 9f
    imul rax, qword ptr [rdi + DT_H], 3600000
    imul rcx, qword ptr [rdi + DT_MI], 60000
    add rax, rcx
    add r11, rax
    movsd xmm0, qword ptr [rdi + DT_S]
    mulsd xmm0, qword ptr [rip + c_1000]
    addsd xmm0, qword ptr [rip + c_half]
    FCVTZS rax, xmm0
    add r11, rax
    cmp byte ptr [rdi + DT_VTZ], 0
    je 9f
    imul rax, qword ptr [rdi + DT_TZ], 60000
    sub r11, rax
    mov byte ptr [rdi + DT_VYMD], 0
    mov byte ptr [rdi + DT_VHMS], 0
    mov byte ptr [rdi + DT_VTZ], 0
9:  mov qword ptr [rdi + DT_IJD], r11
    ret

# ---------------------------------------------------------------------------
#  parseYyyyMmDd(z, p) → 0 / 1
#   rbx z (x19), r12 p (x20), r13 neg (x21), r14 Y (x22), r15 M (x23);
#   local [rsp] D (x24)
# ---------------------------------------------------------------------------
Lparse_ymd:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    xor r13d, r13d                  # neg
    cmp byte ptr [rbx], '-'
    jne 1f
    inc rbx
    mov r13d, 1
1:  mov rdi, rbx
    mov esi, 4
    xor edx, edx
    mov ecx, 14712
    mov r8d, '-'
    call Lgetdig
    test rdx, rdx
    jz 8f
    mov r14, rax
    lea rdi, [rbx + 5]
    mov esi, 2
    mov edx, 1
    mov ecx, 12
    mov r8d, '-'
    call Lgetdig
    test rdx, rdx
    jz 8f
    mov r15, rax
    lea rdi, [rbx + 8]
    mov esi, 2
    mov edx, 1
    mov ecx, 31
    xor r8d, r8d
    call Lgetdig
    test rdx, rdx
    jz 8f
    mov qword ptr [rsp], rax
    add rbx, 10
2:  movzx edi, byte ptr [rbx]
    cmp edi, 'T'
    je 3f
    call Lisspace
    test rax, rax
    jz 4f
3:  inc rbx
    jmp 2b
4:  mov rdi, rbx
    mov rsi, r12
    call Lparse_hms
    test rax, rax
    jz 5f
    cmp byte ptr [rbx], 0
    jne 8f
    mov byte ptr [r12 + DT_VHMS], 0
5:  mov byte ptr [r12 + DT_VJD], 0
    mov byte ptr [r12 + DT_VYMD], 1
    test r13, r13
    jz 6f
    neg r14
6:  mov qword ptr [r12 + DT_Y], r14
    mov qword ptr [r12 + DT_M], r15
    mov rax, qword ptr [rsp]
    mov qword ptr [r12 + DT_D], rax
    cmp byte ptr [r12 + DT_VTZ], 0
    je 7f
    mov rdi, r12
    call Lcompute_jd
7:  xor eax, eax
    LEAVE
8:  mov eax, 1
    LEAVE

# setDateTimeToCurrent(ctx, p) → 0
Lset_now:
    push rbx
    mov rbx, rsi
    call _sql_now
    cqo
    mov ecx, 1000
    idiv rcx
    mov rcx, JD_EPOCH_MS
    add rax, rcx
    mov qword ptr [rbx + DT_IJD], rax
    mov byte ptr [rbx + DT_VJD], 1
    xor eax, eax
    pop rbx
    ret

# setRawDateNumber(p, xmm0) — leaf (rax, xmm0, xmm1)
Lset_raw:
    movsd qword ptr [rdi + DT_S], xmm0
    mov byte ptr [rdi + DT_RAWS], 1
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jb 1f                           # r < 0 (or NaN)
    ucomisd xmm0, qword ptr [rip + c_5373484_5]
    jae 1f
    mulsd xmm0, qword ptr [rip + c_86400000]
    addsd xmm0, qword ptr [rip + c_half]
    FCVTZS rax, xmm0
    mov qword ptr [rdi + DT_IJD], rax
    mov byte ptr [rdi + DT_VJD], 1
1:  ret

# parseDateOrTime(ctx, z, p) → 0 / 1
#   rbx ctx (x19), r12 z (x20), r13 p (x21)
Lparse_dt:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, r12
    mov rsi, r13
    call Lparse_ymd
    test rax, rax
    jz 7f
    mov rdi, r12
    mov rsi, r13
    call Lparse_hms
    test rax, rax
    jz 7f
    mov rdi, r12
    lea rsi, [rip + s_now]
    call Lstricmp
    test rax, rax
    jz 1f
    mov rdi, rbx
    mov rsi, r13
    call Lset_now
    LEAVE
1:  mov rdi, r12
    call Lstrlen
    mov rsi, rax
    mov rdi, r12
    call _sqlu_atof
    cmp rdx, 0
    jle 2f
    movq xmm0, rax
    mov rdi, r13
    call Lset_raw
    jmp 7f
2:  mov rdi, r12
    lea rsi, [rip + s_subsec]
    call Lstricmp
    test rax, rax
    jnz 3f
    mov rdi, r12
    lea rsi, [rip + s_subsecond]
    call Lstricmp
    test rax, rax
    jz 8f
3:  mov byte ptr [r13 + DT_SUBSEC], 1
    mov rdi, rbx
    mov rsi, r13
    call Lset_now
    LEAVE
7:  xor eax, eax
    LEAVE
8:  mov eax, 1
    LEAVE

# 0/1 Lvalid_jd(iJD) — leaf (rax)
Lvalid_jd:
    test rdi, rdi
    js 8f
    mov rax, JD_MAX
    cmp rdi, rax
    jg 8f
    mov eax, 1
    ret
8:  xor eax, eax
    ret

# computeYMD(p) — leaf (rax, rcx, rdx, rsi, r8-r11, xmm0, xmm1)
#   r8 Z (x10), r9 A then B (x11), r10 C (x12), r11 D (x13), rsi E (x14)
Lcompute_ymd:
    cmp byte ptr [rdi + DT_VYMD], 0
    je 1f
    ret
1:  cmp byte ptr [rdi + DT_VJD], 0
    jne 2f
    mov qword ptr [rdi + DT_Y], 2000
    mov qword ptr [rdi + DT_M], 1
    mov qword ptr [rdi + DT_D], 1
    jmp 9f
2:  mov r8, qword ptr [rdi + DT_IJD]
    test r8, r8
    js Ldt_error
    mov rax, JD_MAX
    cmp r8, rax
    jg Ldt_error
    lea rax, [r8 + 43200000]
    cqo
    mov ecx, 86400000
    idiv rcx
    mov r8, rax                     # Z
    cvtsi2sd xmm0, r8
    subsd xmm0, qword ptr [rip + c_1867216_25]
    divsd xmm0, qword ptr [rip + c_36524_25]
    FCVTZS r9, xmm0                 # A
    mov rax, r9
    cqo
    mov ecx, 4
    idiv rcx
    lea r9, [r8 + r9 + 1]
    sub r9, rax                     # A = Z + 1 + A - A/4
    add r9, 1524                    # B
    cvtsi2sd xmm0, r9
    subsd xmm0, qword ptr [rip + c_122_1]
    divsd xmm0, qword ptr [rip + c_365_25]
    FCVTZS r10, xmm0                # C
    mov rax, r10
    and eax, 32767
    imul rax, rax, 36525
    cqo
    mov ecx, 100
    idiv rcx
    mov r11, rax                    # D
    mov rax, r9
    sub rax, r11
    cvtsi2sd xmm0, rax
    movsd xmm1, qword ptr [rip + c_30_6001]
    divsd xmm0, xmm1
    FCVTZS rsi, xmm0                # E
    cvtsi2sd xmm0, rsi
    mulsd xmm0, xmm1
    FCVTZS rcx, xmm0                # X1
    mov rax, r9
    sub rax, r11
    sub rax, rcx
    mov qword ptr [rdi + DT_D], rax
    lea rax, [rsi - 1]
    lea rcx, [rsi - 13]
    cmp rsi, 14
    cmovge rax, rcx
    mov qword ptr [rdi + DT_M], rax
    lea rcx, [r10 - 4716]
    lea rdx, [r10 - 4715]
    cmp rax, 2
    cmovg rdx, rcx
    mov qword ptr [rdi + DT_Y], rdx
9:  mov byte ptr [rdi + DT_VYMD], 1
    ret

# computeHMS(p) — rax, rcx, rdx, rsi, r8-r11, xmm0, xmm1
Lcompute_hms:
    cmp byte ptr [rdi + DT_VHMS], 0
    je 1f
    ret
1:  push rbx
    mov rbx, rdi
    call Lcompute_jd
    mov rdi, rbx
    mov rax, qword ptr [rdi + DT_IJD]
    add rax, 43200000
    cqo
    mov ecx, 86400000
    idiv rcx                        # rdx = day_ms (C %)
    mov rax, rdx
    cqo
    mov ecx, 60000
    idiv rcx                        # rax = day_ms / 60000, rdx = day_ms % 60000
    cvtsi2sd xmm0, rdx
    divsd xmm0, qword ptr [rip + c_1000]
    movsd qword ptr [rdi + DT_S], xmm0
    cqo
    mov ecx, 60
    idiv rcx
    mov qword ptr [rdi + DT_MI], rdx
    mov qword ptr [rdi + DT_H], rax
    mov byte ptr [rdi + DT_RAWS], 0
    mov byte ptr [rdi + DT_VHMS], 1
    pop rbx
    ret

Lcompute_ymd_hms:
    push rbx
    mov rbx, rdi
    call Lcompute_ymd
    mov rdi, rbx
    call Lcompute_hms
    pop rbx
    ret

# clearYMD_HMS_TZ(p) — leaf (memory only: xmm0 survives)
Lclear_ymd_hms_tz:
    mov byte ptr [rdi + DT_VYMD], 0
    mov byte ptr [rdi + DT_VHMS], 0
    mov byte ptr [rdi + DT_VTZ], 0
    ret

# toLocaltime(p) — local time is UTC here: Y M D h m from iJD, s = whole
# seconds + (iJD % 1000) * 0.001
#   rbx p (x19), r12 the original iJD (x20)
Lto_local:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    call Lcompute_jd
    mov r12, qword ptr [rbx + DT_IJD]
    # a fresh UTC decomposition of iJD truncated to whole seconds
    mov rax, r12
    cqo
    mov ecx, 1000
    idiv rcx
    imul rax, rax, 1000
    mov qword ptr [rbx + DT_IJD], rax
    mov byte ptr [rbx + DT_VYMD], 0
    mov byte ptr [rbx + DT_VHMS], 0
    mov rdi, rbx
    call Lcompute_ymd_hms
    movsd xmm0, qword ptr [rbx + DT_S]
    FCVTZS rax, xmm0
    cvtsi2sd xmm0, rax
    mov rax, r12
    cqo
    mov ecx, 1000
    idiv rcx
    cvtsi2sd xmm1, rdx
    mulsd xmm1, qword ptr [rip + c_0_001]
    addsd xmm0, xmm1
    movsd qword ptr [rbx + DT_S], xmm0
    mov qword ptr [rbx + DT_IJD], r12
    mov byte ptr [rbx + DT_VYMD], 1
    mov byte ptr [rbx + DT_VHMS], 1
    mov byte ptr [rbx + DT_VJD], 0
    mov byte ptr [rbx + DT_RAWS], 0
    mov byte ptr [rbx + DT_VTZ], 0
    mov byte ptr [rbx + DT_ERR], 0
    xor eax, eax
    add rsp, 8
    pop r12
    pop rbx
    ret

# autoAdjustDate(p) — leaf (rax, xmm0, xmm1)
Lauto_adjust:
    cmp byte ptr [rdi + DT_RAWS], 0
    je 1f
    cmp byte ptr [rdi + DT_VJD], 0
    je 2f
1:  mov byte ptr [rdi + DT_RAWS], 0
    ret
2:  movsd xmm0, qword ptr [rdi + DT_S]
    mov rax, -210866760000
    cvtsi2sd xmm1, rax
    ucomisd xmm0, xmm1
    jb 9f
    mov rax, 253402300799
    cvtsi2sd xmm1, rax
    ucomisd xmm0, xmm1
    ja 9f
    mulsd xmm0, qword ptr [rip + c_1000]
    addsd xmm0, qword ptr [rip + c_jdepoch]
    mov byte ptr [rdi + DT_VYMD], 0
    mov byte ptr [rdi + DT_VHMS], 0
    mov byte ptr [rdi + DT_VTZ], 0
    addsd xmm0, qword ptr [rip + c_half]
    FCVTZS rax, xmm0
    mov qword ptr [rdi + DT_IJD], rax
    mov byte ptr [rdi + DT_VJD], 1
    mov byte ptr [rdi + DT_RAWS], 0
9:  ret

# ---------------------------------------------------------------------------
#  parseModifier(ctx, z, n, p, idx) → 0 ok / 1 error
#   rbx ctx (x19), r12 z (x20), r13 n (x21), r14 p (x22), r15 idx / D (x23);
#   locals: PM_R r, PM_R8 scratch (arm [sp, #8]), PM_TX DateTime tx,
#   PM_X24..PM_X28 the arm registers x24..x28
# ---------------------------------------------------------------------------
.equ PM_R,   0              # double r
.equ PM_R8,  8
.equ PM_TX,  16             # DateTime tx (80)
.equ PM_X24, 96
.equ PM_X25, 104
.equ PM_X26, 112
.equ PM_X27, 120
.equ PM_X28, 128
.equ PM_FRAME, 144

Lparse_mod:
    ENTER PM_FRAME
    mov rbx, rdi                    # ctx
    mov r12, rsi                    # z
    mov r13, rdx                    # n
    mov r14, rcx                    # p
    mov r15, r8                     # idx
    movzx ecx, byte ptr [r12]       # z[0] (arm w9), kept for Lpm_num
    mov eax, ecx
    or eax, 0x20
    lea edx, [rax - 'a']
    cmp edx, 25
    ja Lpm_num                      # not a letter
    cmp eax, 'a'
    je Lpm_a
    cmp eax, 'j'
    je Lpm_j
    cmp eax, 'l'
    je Lpm_l
    cmp eax, 'u'
    je Lpm_u
    cmp eax, 'w'
    je Lpm_w
    cmp eax, 's'
    je Lpm_s
    jmp Lpm_fail
Lpm_a:
    mov rdi, r12
    lea rsi, [rip + s_auto]
    call Lstricmp
    test rax, rax
    jz Lpm_fail
    cmp r15, 1
    jg Lpm_fail
    mov rdi, r14
    call Lauto_adjust
    jmp Lpm_ok
Lpm_j:
    mov rdi, r12
    lea rsi, [rip + s_julianday]
    call Lstricmp
    test rax, rax
    jz Lpm_fail
    cmp r15, 1
    jg Lpm_fail
    cmp byte ptr [r14 + DT_VJD], 0
    je Lpm_fail
    cmp byte ptr [r14 + DT_RAWS], 0
    je Lpm_fail
    mov byte ptr [r14 + DT_RAWS], 0
    jmp Lpm_ok
Lpm_l:
    mov rdi, r12
    lea rsi, [rip + s_localtime]
    call Lstricmp
    test rax, rax
    jz Lpm_fail
    mov rdi, r14
    call Lto_local
    jmp Lpm_ok
Lpm_u:
    mov rdi, r12
    lea rsi, [rip + s_unixepoch]
    call Lstricmp
    test rax, rax
    jz 3f
    cmp byte ptr [r14 + DT_RAWS], 0
    je 3f
    cmp r15, 1
    jg Lpm_fail
    movsd xmm0, qword ptr [r14 + DT_S]
    mulsd xmm0, qword ptr [rip + c_1000]
    addsd xmm0, qword ptr [rip + c_jdepoch]
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jb Lpm_fail
    ucomisd xmm0, qword ptr [rip + c_jdlimit]
    jae Lpm_fail
    mov rdi, r14
    call Lclear_ymd_hms_tz          # leaves xmm0 alone
    addsd xmm0, qword ptr [rip + c_half]
    FCVTZS rax, xmm0
    mov qword ptr [r14 + DT_IJD], rax
    mov byte ptr [r14 + DT_VJD], 1
    mov byte ptr [r14 + DT_RAWS], 0
    jmp Lpm_ok
3:  mov rdi, r12
    lea rsi, [rip + s_utc]
    call Lstricmp
    test rax, rax
    jz Lpm_fail
    cmp byte ptr [r14 + DT_TZSET], 0
    jne Lpm_ok
    mov rdi, r14
    call Lcompute_jd
    mov rax, qword ptr [r14 + DT_IJD]
    mov qword ptr [rsp + PM_X24], rax       # iOrigJD
    mov qword ptr [rsp + PM_X25], rax       # iGuess
    mov qword ptr [rsp + PM_X26], 0         # iErr
    mov qword ptr [rsp + PM_X27], 0         # cnt
4:  mov rax, qword ptr [rsp + PM_X25]
    sub rax, qword ptr [rsp + PM_X26]
    mov qword ptr [rsp + PM_X25], rax
    lea rdi, [rsp + PM_TX]
    call Ldt_zero2
    mov rax, qword ptr [rsp + PM_X25]
    mov qword ptr [rsp + PM_TX + DT_IJD], rax
    mov byte ptr [rsp + PM_TX + DT_VJD], 1
    lea rdi, [rsp + PM_TX]
    call Lto_local
    lea rdi, [rsp + PM_TX]
    call Lcompute_jd
    mov rax, qword ptr [rsp + PM_TX + DT_IJD]
    sub rax, qword ptr [rsp + PM_X24]
    mov qword ptr [rsp + PM_X26], rax
    test rax, rax
    jz 5f
    mov rax, qword ptr [rsp + PM_X27]
    inc qword ptr [rsp + PM_X27]
    cmp rax, 3
    jl 4b
5:  mov rdi, r14
    call Ldt_zero2
    mov rax, qword ptr [rsp + PM_X25]
    mov qword ptr [r14 + DT_IJD], rax
    mov byte ptr [r14 + DT_VJD], 1
    mov byte ptr [r14 + DT_TZSET], 1
    jmp Lpm_ok
Lpm_w:
    mov rdi, r12
    lea rsi, [rip + s_weekday]
    mov edx, 8
    call Lstrnicmp
    test rax, rax
    jz Lpm_fail
    lea rdi, [r12 + 8]
    call Lstrlen
    mov rsi, rax
    lea rdi, [r12 + 8]
    call _sqlu_atof
    cmp rdx, 0
    jle Lpm_fail
    movq xmm0, rax
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jb Lpm_fail
    ucomisd xmm0, qword ptr [rip + c_7]
    jae Lpm_fail
    FCVTZS rax, xmm0                # n
    mov qword ptr [rsp + PM_X24], rax
    cvtsi2sd xmm1, rax
    ucomisd xmm0, xmm1
    jne Lpm_fail
    jp Lpm_fail
    mov rdi, r14
    call Lcompute_ymd_hms
    mov byte ptr [r14 + DT_VTZ], 0
    mov byte ptr [r14 + DT_VJD], 0
    mov rdi, r14
    call Lcompute_jd
    mov r8, qword ptr [r14 + DT_IJD]
    lea rax, [r8 + 129600000]
    cqo
    mov ecx, 86400000
    idiv rcx
    cqo
    mov ecx, 7
    idiv rcx                        # rdx = Z
    cmp rdx, qword ptr [rsp + PM_X24]
    jle 1f
    sub rdx, 7
1:  mov rax, qword ptr [rsp + PM_X24]
    sub rax, rdx
    imul rax, rax, 86400000
    add rax, r8
    mov qword ptr [r14 + DT_IJD], rax
    mov rdi, r14
    call Lclear_ymd_hms_tz
    jmp Lpm_ok
Lpm_s:
    mov rdi, r12
    lea rsi, [rip + s_startof]
    mov edx, 9
    call Lstrnicmp
    test rax, rax
    jnz 2f
    mov rdi, r12
    lea rsi, [rip + s_subsec]
    call Lstricmp
    test rax, rax
    jnz 1f
    mov rdi, r12
    lea rsi, [rip + s_subsecond]
    call Lstricmp
    test rax, rax
    jz Lpm_fail
1:  mov byte ptr [r14 + DT_SUBSEC], 1
    jmp Lpm_ok
2:  movzx eax, byte ptr [r14 + DT_VJD]
    or al, byte ptr [r14 + DT_VYMD]
    or al, byte ptr [r14 + DT_VHMS]
    jz Lpm_fail
    add r12, 9
    mov rdi, r14
    call Lcompute_ymd
    mov byte ptr [r14 + DT_VHMS], 1
    mov qword ptr [r14 + DT_H], 0
    mov qword ptr [r14 + DT_MI], 0
    mov qword ptr [r14 + DT_S], 0
    mov byte ptr [r14 + DT_RAWS], 0
    mov byte ptr [r14 + DT_VTZ], 0
    mov byte ptr [r14 + DT_VJD], 0
    mov rdi, r12
    lea rsi, [rip + s_month]
    call Lstricmp
    test rax, rax
    jz 3f
    mov qword ptr [r14 + DT_D], 1
    jmp Lpm_ok
3:  mov rdi, r12
    lea rsi, [rip + s_year]
    call Lstricmp
    test rax, rax
    jz 4f
    mov qword ptr [r14 + DT_M], 1
    mov qword ptr [r14 + DT_D], 1
    jmp Lpm_ok
4:  mov rdi, r12
    lea rsi, [rip + s_day]
    call Lstricmp
    test rax, rax
    jz Lpm_fail
    jmp Lpm_ok

# --- "+NNN units", "+HH:MM[:SS.FFF]", "+YYYY-MM-DD[ HH:MM]" -------------------
#   (ecx = z[0]) PM_X26 z2, PM_X27 z0, PM_X24 Y, PM_X25 M, r15 D,
#   PM_X28 the digits of the date
Lpm_num:
    cmp ecx, '+'
    je 1f
    cmp ecx, '-'
    je 1f
    lea eax, [rcx - '0']
    cmp eax, 9
    ja Lpm_fail
1:  mov qword ptr [rsp + PM_X26], r12   # z2
    mov qword ptr [rsp + PM_X27], rcx   # z0
    mov r13d, 1                         # n
2:  movzx edi, byte ptr [r12 + r13]
    test edi, edi
    jz 5f
    cmp edi, ':'
    je 5f
    call Lisspace
    test rax, rax
    jnz 5f
    cmp byte ptr [r12 + r13], '-'
    jne 4f
    cmp r13, 5
    jne 3f
    lea rdi, [r12 + 1]
    mov esi, 4
    xor edx, edx
    mov ecx, 14712
    xor r8d, r8d
    call Lgetdig
    test rdx, rdx
    jnz 5f
    jmp 4f
3:  cmp r13, 6
    jne 4f
    lea rdi, [r12 + 1]
    mov esi, 5
    xor edx, edx
    mov ecx, 14712
    xor r8d, r8d
    call Lgetdig
    test rdx, rdx
    jnz 5f
4:  inc r13
    jmp 2b
5:  mov rdi, r12
    mov rsi, r13
    call _sqlu_atof
    cmp rdx, 0
    jle Lpm_fail
    mov qword ptr [rsp + PM_R], rax
    cmp byte ptr [r12 + r13], '-'
    jne Lpm_colon
    # (+|-)YYYY-MM-DD
    mov rax, qword ptr [rsp + PM_X27]
    cmp eax, '+'
    je 6f
    cmp eax, '-'
    jne Lpm_fail
6:  lea rax, [r12 + 1]              # digits
    mov qword ptr [rsp + PM_X28], rax
    mov eax, 4
    cmp r13, 5
    je 7f
    mov eax, 5
7:  mov qword ptr [rsp + PM_R8], rax
    mov rdi, qword ptr [rsp + PM_X28]
    mov rsi, rax
    xor edx, edx
    mov ecx, 14712
    mov r8d, '-'
    call Lgetdig
    test rdx, rdx
    jz Lpm_fail
    mov qword ptr [rsp + PM_X24], rax   # Y
    mov rax, qword ptr [rsp + PM_X28]
    add rax, qword ptr [rsp + PM_R8]
    inc rax
    mov qword ptr [rsp + PM_X28], rax
    mov rdi, rax
    mov esi, 2
    xor edx, edx
    mov ecx, 12
    mov r8d, '-'
    call Lgetdig
    test rdx, rdx
    jz Lpm_fail
    mov qword ptr [rsp + PM_X25], rax   # M
    mov rdi, qword ptr [rsp + PM_X28]
    add rdi, 3
    mov esi, 2
    xor edx, edx
    mov ecx, 31
    xor r8d, r8d
    call Lgetdig
    test rdx, rdx
    jz Lpm_fail
    mov r15, rax                    # D (idx no longer needed)
    cmp r13, 6
    jne 8f
    inc r12                         # z++
8:  cmp qword ptr [rsp + PM_X25], 12
    jge Lpm_fail
    cmp r15, 31
    jge Lpm_fail
    mov rdi, r14
    call Lcompute_ymd_hms
    mov byte ptr [r14 + DT_VJD], 0
    mov rdi, qword ptr [r14 + DT_Y]
    mov rsi, qword ptr [r14 + DT_M]
    cmp qword ptr [rsp + PM_X27], '-'
    jne 9f
    sub rdi, qword ptr [rsp + PM_X24]
    sub rsi, qword ptr [rsp + PM_X25]
    neg r15
    jmp 10f
9:  add rdi, qword ptr [rsp + PM_X24]
    add rsi, qword ptr [rsp + PM_X25]
10: call Lnorm_month                # (Y, M) normalised
    mov qword ptr [r14 + DT_Y], rax
    mov qword ptr [r14 + DT_M], rdx
    mov rdi, r14
    call Lcompute_jd
    mov byte ptr [r14 + DT_VHMS], 0
    mov byte ptr [r14 + DT_VYMD], 0
    imul rax, r15, 86400000
    add qword ptr [r14 + DT_IJD], rax
    movzx edi, byte ptr [r12 + 11]
    test edi, edi
    jz Lpm_ok
    call Lisspace
    test rax, rax
    jz Lpm_fail
    lea rdi, [r12 + 12]
    mov esi, 2
    xor edx, edx
    mov ecx, 24
    mov r8d, ':'
    call Lgetdig
    test rdx, rdx
    jz Lpm_fail
    lea rdi, [r12 + 15]
    mov esi, 2
    xor edx, edx
    mov ecx, 59
    xor r8d, r8d
    call Lgetdig
    test rdx, rdx
    jz Lpm_fail
    lea rax, [r12 + 12]
    mov qword ptr [rsp + PM_X26], rax
    mov r13d, 2
Lpm_colon:
    mov rax, qword ptr [rsp + PM_X26]
    cmp byte ptr [rax + r13], ':'
    jne Lpm_units
    movzx edi, byte ptr [rax]
    call Lisdigit
    test rax, rax
    jnz 1f
    inc qword ptr [rsp + PM_X26]
1:  lea rdi, [rsp + PM_TX]
    call Ldt_zero2
    mov rdi, qword ptr [rsp + PM_X26]
    lea rsi, [rsp + PM_TX]
    call Lparse_hms
    test rax, rax
    jnz Lpm_fail
    lea rdi, [rsp + PM_TX]
    call Lcompute_jd
    mov rax, qword ptr [rsp + PM_TX + DT_IJD]
    sub rax, 43200000
    cqo
    mov ecx, 86400000
    idiv rcx                        # rdx = C remainder
    cmp qword ptr [rsp + PM_X27], '-'
    jne 2f
    neg rdx
2:  mov qword ptr [rsp + PM_X24], rdx
    mov rdi, r14
    call Lcompute_jd
    mov rdi, r14
    call Lclear_ymd_hms_tz
    mov rax, qword ptr [rsp + PM_X24]
    add qword ptr [r14 + DT_IJD], rax
    jmp Lpm_ok
Lpm_units:
    add r12, r13
1:  movzx edi, byte ptr [r12]
    call Lisspace
    test rax, rax
    jz 2f
    inc r12
    jmp 1b
2:  mov rdi, r12
    call Lstrlen
    mov r13, rax
    cmp r13, 10
    jg Lpm_fail
    cmp r13, 3
    jl Lpm_fail
    movzx eax, byte ptr [r12 + r13 - 1]
    or eax, 0x20
    cmp eax, 's'
    jne 3f
    dec r13
3:  mov rdi, r14
    call Lcompute_jd
    mov rax, qword ptr [rsp + PM_R] # keep the original r: it picks the rounder
    mov qword ptr [rsp + PM_R8], rax
    lea rax, [rip + l_xform]
    mov qword ptr [rsp + PM_X24], rax
    mov qword ptr [rsp + PM_X25], 0 # i
4:  mov rax, qword ptr [rsp + PM_X24]
    mov rcx, qword ptr [rax]
    test rcx, rcx
    jz Lpm_units_fail
    cmp rcx, r13
    jne 6f
    lea rsi, [rax + 8]
    mov rdi, r12
    mov rdx, r13
    call Lstrnicmp
    test rax, rax
    jz 6f
    mov rax, qword ptr [rsp + PM_X24]
    movsd xmm0, qword ptr [rsp + PM_R]
    movsd xmm1, qword ptr [rax + 16]
    mov rcx, qword ptr [rax + 16]
    btc rcx, 63
    movq xmm2, rcx                  # -rLimit
    ucomisd xmm0, xmm2
    jbe 6f                          # r <= -rLimit (or NaN)
    ucomisd xmm0, xmm1
    jae 6f
    cmp qword ptr [rsp + PM_X25], 4
    jne 5f
    # months
    mov rdi, r14
    call Lcompute_ymd_hms
    movsd xmm0, qword ptr [rsp + PM_R]
    FCVTZS rax, xmm0
    mov rdi, qword ptr [r14 + DT_Y]
    mov rsi, qword ptr [r14 + DT_M]
    add rsi, rax
    call Lnorm_month
    mov qword ptr [r14 + DT_Y], rax
    mov qword ptr [r14 + DT_M], rdx
    mov byte ptr [r14 + DT_VJD], 0
    jmp 51f
5:  cmp qword ptr [rsp + PM_X25], 5
    jne 52f
    mov rdi, r14
    call Lcompute_ymd_hms
    movsd xmm0, qword ptr [rsp + PM_R]
    FCVTZS rax, xmm0
    add qword ptr [r14 + DT_Y], rax
    mov byte ptr [r14 + DT_VJD], 0
51: movsd xmm0, qword ptr [rsp + PM_R]      # r -= (int)r
    FCVTZS rax, xmm0
    cvtsi2sd xmm1, rax
    subsd xmm0, xmm1
    movsd qword ptr [rsp + PM_R], xmm0
52: mov rdi, r14
    call Lcompute_jd
    movsd xmm0, qword ptr [rsp + PM_R]
    mulsd xmm0, qword ptr [rip + c_1000]
    mov rax, qword ptr [rsp + PM_X24]
    mulsd xmm0, qword ptr [rax + 24]
    movsd xmm1, qword ptr [rsp + PM_R8]     # the original r decides the rounder
    movsd xmm2, qword ptr [rip + c_half]
    xorpd xmm3, xmm3
    ucomisd xmm3, xmm1
    jbe 53f
    movsd xmm2, qword ptr [rip + c_mhalf]
53: addsd xmm0, xmm2
    FCVTZS rax, xmm0
    add qword ptr [r14 + DT_IJD], rax
    mov rdi, r14
    call Lclear_ymd_hms_tz
    jmp Lpm_ok
6:  add qword ptr [rsp + PM_X24], 32
    inc qword ptr [rsp + PM_X25]
    jmp 4b
Lpm_units_fail:
    mov rdi, r14
    call Lclear_ymd_hms_tz
Lpm_fail:
    mov eax, 1
    LEAVE
Lpm_ok:
    xor eax, eax
    LEAVE

# (Y, M) Lnorm_month(Y, M) — leaf (rax, rcx, rdx):
# x = M>0 ? (M-1)/12 : (M-12)/12; Y += x; M -= x*12
Lnorm_month:
    mov rax, rsi
    test rsi, rsi
    jle 1f
    dec rax
    jmp 2f
1:  sub rax, 12
2:  cqo
    mov ecx, 12
    idiv rcx                        # x
    imul rcx, rax, 12
    mov rdx, rsi
    sub rdx, rcx
    add rax, rdi
    ret

# ---------------------------------------------------------------------------
#  isDate(ctx, argc, argv, p) → 0 ok / 1 error
#   rbx ctx (x19), r12 argc (x20), r13 argv (x21), r14 p (x22), r15 i (x23);
#   local [rsp] the modifier text (x24)
# ---------------------------------------------------------------------------
Lis_date:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov rdi, r14
    call Ldt_zero2
    test r12, r12
    jnz 1f
    mov rdi, rbx
    mov rsi, r14
    call Lset_now
    LEAVE
1:  mov rax, qword ptr [r13]
    cmp rax, V_INT
    je 2f
    cmp rax, V_FLOAT
    jne 3f
2:  mov rdx, qword ptr [r13 + 16]
    mov rsi, qword ptr [r13 + 8]
    mov rdi, qword ptr [r13]
    call _sql_real
    movq xmm0, rax
    mov rdi, r14
    call Lset_raw
    jmp 4f
3:  mov rdi, r13
    call Ltext_z
    test rax, rax
    jz 8f
    mov rsi, rax
    mov rdi, rbx
    mov rdx, r14
    call Lparse_dt
    test rax, rax
    jnz 8f
4:  mov r15d, 1
5:  cmp r15, r12
    jge 6f
    lea rdi, [r15 + r15 * 2]
    lea rdi, [r13 + rdi * 8]
    call Ltext_z
    test rax, rax
    jz 8f
    mov qword ptr [rsp], rax
    mov rdi, rax
    call Lstrlen
    mov rdx, rax
    mov rsi, qword ptr [rsp]
    mov rdi, rbx
    mov rcx, r14
    mov r8, r15
    call Lparse_mod
    test rax, rax
    jnz 8f
    inc r15
    jmp 5b
6:  mov rdi, r14
    call Lcompute_jd
    cmp byte ptr [r14 + DT_ERR], 0
    jne 8f
    mov rdi, qword ptr [r14 + DT_IJD]
    call Lvalid_jd
    test rax, rax
    jz 8f
    cmp r12, 1
    jne 7f
    cmp byte ptr [r14 + DT_VYMD], 0
    je 7f
    cmp qword ptr [r14 + DT_D], 28
    jle 7f
    mov byte ptr [r14 + DT_VYMD], 0
7:  xor eax, eax
    LEAVE
8:  mov eax, 1
    LEAVE

# ---------------------------------------------------------------------------
#  output helpers: write into the buffer at rdi, return the new end in rax
# ---------------------------------------------------------------------------

# end Lput_num(dst, value, width, zeropad) — leaf (rax, rcx, rdx, rsi, rdi,
# r8-r11); %0<width>d / %<width>d
#   r8 value (x9), r9 negative (x15), r10 digits (x10), rsi count (x12),
#   r11 width (x2), rax pad counter (x14)
Lput_num:
    sub rsp, 32
    mov r11, rdx
    mov r8, rsi
    xor r9d, r9d                    # negative
    test r8, r8
    jns 1f
    neg r8
    mov r9d, 1
1:  lea r10, [rsp + 32]             # digits backward
    mov esi, 10
2:  mov rax, r8
    xor edx, edx
    div rsi
    add edx, '0'
    dec r10
    mov byte ptr [r10], dl
    mov r8, rax
    test r8, r8
    jnz 2b
    lea rsi, [rsp + 32]
    sub rsi, r10                    # digit count
    test rcx, rcx
    jz 5f
    # zero pad: '-' then digits padded to width - neg
    test r9, r9
    jz 3f
    mov byte ptr [rdi], '-'
    inc rdi
3:  mov rax, r11
    sub rax, r9
4:  cmp rsi, rax
    jge 7f
    mov byte ptr [rdi], '0'
    inc rdi
    dec rax
    jmp 4b
5:  lea rax, [rsi + r9]             # space pad to width
6:  cmp rax, r11
    jge 61f
    mov byte ptr [rdi], ' '
    inc rdi
    inc rax
    jmp 6b
61: test r9, r9
    jz 7f
    mov byte ptr [rdi], '-'
    inc rdi
7:  lea rsi, [rsp + 32]
8:  cmp r10, rsi
    jae 9f
    mov al, byte ptr [r10]
    inc r10
    mov byte ptr [rdi], al
    inc rdi
    jmp 8b
9:  mov rax, rdi
    add rsp, 32
    ret

# end Lput_2(dst, value) — leaf (rax, rcx, rdx, r8); '0'+(v/10)%10, '0'+v%10
# (datetimeFunc's digits)
Lput_2:
    mov rax, rsi
    xor edx, edx
    mov ecx, 10
    div rcx
    mov r8, rdx                     # v % 10
    xor edx, edx
    div rcx                         # rdx = (v/10) % 10
    add edx, '0'
    add r8d, '0'
    mov byte ptr [rdi], dl
    mov byte ptr [rdi + 1], r8b
    lea rax, [rdi + 2]
    ret

# end Lput_02d(dst, value) — "%02d"
Lput_02d:
    mov edx, 2
    mov ecx, 1
    jmp Lput_num

# end Lput_flt(dst, bits, prec, flags_conv, width) — one SQLite printf float
Lput_flt:
    push rbx
    mov rbx, rdi
    mov rdi, rsi
    mov rsi, rdx
    mov rdx, rcx
    mov rcx, r8
    call _sqlu_flt_fmt
    mov rsi, rax
    mov rdi, rbx
    call _mem_copy
    pop rbx
    ret

# end Lput_seconds(dst, p) — the "SS" or (subsec) "SS.SSS" of datetime()/time()
Lput_seconds:
    sub rsp, 8
    movsd xmm0, qword ptr [rsi + DT_S]
    cmp byte ptr [rsi + DT_SUBSEC], 0
    je 1f
    mulsd xmm0, qword ptr [rip + c_1000]
    addsd xmm0, qword ptr [rip + c_half]
    FCVTZS rax, xmm0                # s in ms
    cqo
    mov ecx, 1000
    idiv rcx
    mov r9, rdx                     # ms (Lput_2 leaves r9 alone)
    mov rsi, rax
    call Lput_2                     # (s/10000)%10, (s/1000)%10
    mov byte ptr [rax], '.'
    lea rdi, [rax + 1]
    mov rsi, r9
    mov edx, 3
    mov ecx, 1
    call Lput_num
    add rsp, 8
    ret
1:  FCVTZS rax, xmm0
    xor edx, edx
    mov ecx, 100
    div rcx
    mov rsi, rdx
    call Lput_2
    add rsp, 8
    ret

# end Lput_date(dst, p) — "YYYY-MM-DD" ("-YYYY-MM-DD" before year 0)
Lput_date:
    push rbx
    mov rbx, rsi
    mov rsi, qword ptr [rbx + DT_Y]
    test rsi, rsi
    jns 1f
    mov byte ptr [rdi], '-'
    inc rdi
    neg rsi
1:  mov rax, rsi
    xor edx, edx
    mov ecx, 10000
    div rcx
    mov rsi, rdx
    mov edx, 4
    mov ecx, 1
    call Lput_num
    mov byte ptr [rax], '-'
    lea rdi, [rax + 1]
    mov rsi, qword ptr [rbx + DT_M]
    call Lput_2
    mov byte ptr [rax], '-'
    lea rdi, [rax + 1]
    mov rsi, qword ptr [rbx + DT_D]
    call Lput_2
    pop rbx
    ret

# end Lput_time(dst, p) — "HH:MM:SS[.SSS]"
Lput_time:
    push rbx
    mov rbx, rsi
    mov rsi, qword ptr [rbx + DT_H]
    call Lput_2
    mov byte ptr [rax], ':'
    lea rdi, [rax + 1]
    mov rsi, qword ptr [rbx + DT_MI]
    call Lput_2
    mov byte ptr [rax], ':'
    lea rdi, [rax + 1]
    mov rsi, rbx
    call Lput_seconds
    pop rbx
    ret

# ---------------------------------------------------------------------------
#  the SQL functions — DateTime at [rsp + FD_DT], a second at [rsp + FD_DT2]
# ---------------------------------------------------------------------------
.equ FD_DT,    0
.equ FD_DT2,   80
.equ FD_OUT,   160          # timediff: the output start (arm x24)
.equ FD_FRAME, 176

# julianday(...)
FN _sqlf_julianday
    ENTER FD_FRAME
    mov rcx, rsp
    mov rax, rdi
    mov rdi, rdx
    mov rdx, rax
    call Lis_date
    test rax, rax
    jnz Lfd_null
    mov rdi, rsp
    call Lcompute_jd
    cvtsi2sd xmm0, qword ptr [rsp + DT_IJD]
    divsd xmm0, qword ptr [rip + c_86400000]
    movq rdx, xmm0
    mov eax, V_FLOAT
    jmp Lfd_ret
Lfd_null:
    xor eax, eax
Lfd_ret:
    LEAVE

# unixepoch(...)
FN _sqlf_unixepoch
    ENTER FD_FRAME
    mov rcx, rsp
    mov rax, rdi
    mov rdi, rdx
    mov rdx, rax
    call Lis_date
    test rax, rax
    jnz Lfd_null
    mov rdi, rsp
    call Lcompute_jd
    mov rax, qword ptr [rsp + DT_IJD]
    mov rcx, JD_EPOCH_MS
    cmp byte ptr [rsp + DT_SUBSEC], 0
    je 1f
    sub rax, rcx
    cvtsi2sd xmm0, rax
    divsd xmm0, qword ptr [rip + c_1000]
    movq rdx, xmm0
    mov eax, V_FLOAT
    jmp Lfd_ret
1:  mov r8d, 1000
    cqo
    idiv r8
    mov r9, rax
    mov rax, rcx
    cqo
    idiv r8
    mov rdx, r9
    sub rdx, rax
    mov eax, V_INT
    jmp Lfd_ret

# datetime(...), time(...), date(...)
#   rbx the parts (x19: 1 date, 2 time, 3 both), r12 the buffer (x20)
FN _sqlf_datetime
    mov r8d, 3
    jmp Lfd_fmt
FN _sqlf_time
    mov r8d, 2
    jmp Lfd_fmt
FN _sqlf_date
    mov r8d, 1
Lfd_fmt:
    ENTER FD_FRAME
    mov rbx, r8
    mov rcx, rsp
    mov rax, rdi
    mov rdi, rdx
    mov rdx, rax
    call Lis_date
    test rax, rax
    jnz Lfd_null
    mov rdi, rsp
    call Lcompute_ymd_hms
    mov edi, 40
    call _arena_alloc
    test rax, rax
    jz Lfd_null
    mov r12, rax
    mov rdi, rax
    test rbx, 1
    jz 1f
    mov rsi, rsp
    call Lput_date
    cmp rbx, 3
    jne 2f
    mov byte ptr [rax], ' '
    lea rdi, [rax + 1]
1:  mov rsi, rsp
    call Lput_time
2:  mov rdx, r12
    mov rcx, rax
    sub rcx, r12
    mov eax, V_STR
    jmp Lfd_ret

# current_date() / current_time() / current_timestamp()
FN _sqlf_current_date
    xor esi, esi
    jmp _sqlf_date
FN _sqlf_current_time
    xor esi, esi
    jmp _sqlf_time
FN _sqlf_current_timestamp
    xor esi, esi
    jmp _sqlf_datetime

# ---------------------------------------------------------------------------
#  strftime(FORMAT, ...) — strftimeFunc
#   rbx argv (x19) then out (x24), r12 argc (x20) then the conversion
#   character (x25), r13 ctx (x21), r14 zFmt (x22), r15 out start (x23)
# ---------------------------------------------------------------------------
FN _sqlf_strftime
    ENTER FD_FRAME
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    test r12, r12
    jz Lfd_null
    call Ltext_z
    test rax, rax
    jz Lfd_null
    mov r14, rax                    # zFmt
    mov rdi, r13
    lea rsi, [r12 - 1]
    lea rdx, [rbx + 24]
    mov rcx, rsp
    call Lis_date
    test rax, rax
    jnz Lfd_null
    mov rdi, rsp
    call Lcompute_jd
    mov rdi, rsp
    call Lcompute_ymd_hms
    mov rdi, r14
    call Lstrlen
    imul rdi, rax, 40
    add rdi, 16
    call _arena_alloc
    test rax, rax
    jz Lfd_null
    mov r15, rax                    # out start
    mov rbx, rax                    # out
1:  movzx eax, byte ptr [r14]
    inc r14
    test eax, eax
    jz 90f
    cmp eax, '%'
    je 2f
    mov byte ptr [rbx], al
    inc rbx
    jmp 1b
2:  movzx r12d, byte ptr [r14]
    inc r14
    mov rdi, rbx
    cmp r12d, 'd'
    jne 3f
    mov rsi, qword ptr [rsp + DT_D]
    call Lput_02d
    jmp 80f
3:  cmp r12d, 'e'
    jne 4f
    mov rsi, qword ptr [rsp + DT_D]
    mov edx, 2
    xor ecx, ecx
    call Lput_num
    jmp 80f
4:  cmp r12d, 'f'
    jne 5f
    movsd xmm0, qword ptr [rsp + DT_S]
    movsd xmm1, qword ptr [rip + c_59_999]
    ucomisd xmm0, xmm1
    jbe 41f
    movapd xmm0, xmm1
41: movq rsi, xmm0
    mov edx, 3
    mov ecx, (FF_ZERO | ('f' << 24))
    mov r8d, 6
    call Lput_flt
    jmp 80f
5:  cmp r12d, 'F'
    jne 6f
    mov rsi, qword ptr [rsp + DT_Y]
    mov edx, 4
    mov ecx, 1
    call Lput_num
    mov byte ptr [rax], '-'
    lea rdi, [rax + 1]
    mov rsi, qword ptr [rsp + DT_M]
    call Lput_02d
    mov byte ptr [rax], '-'
    lea rdi, [rax + 1]
    mov rsi, qword ptr [rsp + DT_D]
    call Lput_02d
    jmp 80f
6:  cmp r12d, 'H'
    jne 7f
    mov rsi, qword ptr [rsp + DT_H]
    call Lput_02d
    jmp 80f
7:  cmp r12d, 'k'
    jne 8f
    mov rsi, qword ptr [rsp + DT_H]
    mov edx, 2
    xor ecx, ecx
    call Lput_num
    jmp 80f
8:  cmp r12d, 'I'
    je 81f
    cmp r12d, 'l'
    jne 9f
81: mov rsi, qword ptr [rsp + DT_H]
    cmp rsi, 12
    jle 82f
    sub rsi, 12
82: test rsi, rsi
    jnz 83f
    mov esi, 12
83: mov edx, 2
    xor ecx, ecx
    cmp r12d, 'I'
    sete cl
    call Lput_num
    jmp 80f
9:  cmp r12d, 'W'
    je 91f
    cmp r12d, 'j'
    jne 10f
91: # nDay: days since Jan 1 (y = x with M = D = 1)
    lea rdi, [rsp + FD_DT2]
    xor ecx, ecx
92: mov rax, qword ptr [rsp + rcx]
    mov qword ptr [rdi + rcx], rax
    add rcx, 8
    cmp rcx, DT_SIZE
    jl 92b
    mov byte ptr [rdi + DT_VJD], 0
    mov qword ptr [rdi + DT_M], 1
    mov qword ptr [rdi + DT_D], 1
    call Lcompute_jd
    mov rax, qword ptr [rsp + DT_IJD]
    sub rax, qword ptr [rsp + FD_DT2 + DT_IJD]
    add rax, 43200000
    cqo
    mov ecx, 86400000
    idiv rcx
    mov r8, rax                     # nDay
    mov rdi, rbx
    cmp r12d, 'W'
    jne 93f
    mov rax, qword ptr [rsp + DT_IJD]
    add rax, 43200000
    cqo
    mov ecx, 86400000
    idiv rcx
    cqo
    mov ecx, 7
    idiv rcx                        # rdx = wd
    lea rax, [r8 + 7]
    sub rax, rdx
    cqo
    idiv rcx
    mov rsi, rax
    call Lput_02d
    jmp 80f
93: lea rsi, [r8 + 1]
    mov edx, 3
    mov ecx, 1
    call Lput_num
    jmp 80f
10: cmp r12d, 'J'
    jne 11f
    cvtsi2sd xmm0, qword ptr [rsp + DT_IJD]
    divsd xmm0, qword ptr [rip + c_86400000]
    movq rsi, xmm0
    mov edx, 16
    mov ecx, ('g' << 24)
    xor r8d, r8d
    call Lput_flt
    jmp 80f
11: cmp r12d, 'm'
    jne 12f
    mov rsi, qword ptr [rsp + DT_M]
    call Lput_02d
    jmp 80f
12: cmp r12d, 'M'
    jne 13f
    mov rsi, qword ptr [rsp + DT_MI]
    call Lput_02d
    jmp 80f
13: cmp r12d, 'p'
    je 131f
    cmp r12d, 'P'
    jne 14f
131:lea r9, [rip + s_AM]
    cmp qword ptr [rsp + DT_H], 12
    jl 132f
    add r9, 2
132:cmp r12d, 'P'
    jne 133f
    add r9, 4
133:movzx eax, word ptr [r9]
    mov word ptr [rdi], ax
    lea rax, [rdi + 2]
    jmp 80f
14: cmp r12d, 'R'
    jne 15f
    mov rsi, qword ptr [rsp + DT_H]
    call Lput_02d
    mov byte ptr [rax], ':'
    lea rdi, [rax + 1]
    mov rsi, qword ptr [rsp + DT_MI]
    call Lput_02d
    jmp 80f
15: cmp r12d, 's'
    jne 16f
    mov rax, qword ptr [rsp + DT_IJD]
    mov rcx, JD_EPOCH_MS
    cmp byte ptr [rsp + DT_SUBSEC], 0
    je 151f
    sub rax, rcx
    cvtsi2sd xmm0, rax
    divsd xmm0, qword ptr [rip + c_1000]
    movq rsi, xmm0
    mov edx, 3
    mov ecx, ('f' << 24)
    xor r8d, r8d
    call Lput_flt
    jmp 80f
151:mov r8d, 1000
    cqo
    idiv r8
    mov r9, rax
    mov rax, rcx
    cqo
    idiv r8
    mov rsi, r9
    sub rsi, rax
    xor edx, edx
    xor ecx, ecx
    call Lput_num
    jmp 80f
16: cmp r12d, 'S'
    jne 17f
    movsd xmm0, qword ptr [rsp + DT_S]
    FCVTZS rsi, xmm0
    call Lput_02d
    jmp 80f
17: cmp r12d, 'T'
    jne 18f
    mov rsi, qword ptr [rsp + DT_H]
    call Lput_02d
    mov byte ptr [rax], ':'
    lea rdi, [rax + 1]
    mov rsi, qword ptr [rsp + DT_MI]
    call Lput_02d
    mov byte ptr [rax], ':'
    lea rdi, [rax + 1]
    movsd xmm0, qword ptr [rsp + DT_S]
    FCVTZS rsi, xmm0
    call Lput_02d
    jmp 80f
18: cmp r12d, 'u'
    je 181f
    cmp r12d, 'w'
    jne 19f
181:mov rax, qword ptr [rsp + DT_IJD]
    add rax, 129600000
    cqo
    mov ecx, 86400000
    idiv rcx
    cqo
    mov ecx, 7
    idiv rcx
    cmp r12d, 'u'
    jne 182f
    test rdx, rdx
    jnz 182f
    mov edx, 7
182:add edx, '0'
    mov byte ptr [rdi], dl
    lea rax, [rdi + 1]
    jmp 80f
19: cmp r12d, 'Y'
    jne 20f
    mov rsi, qword ptr [rsp + DT_Y]
    mov edx, 4
    mov ecx, 1
    call Lput_num
    jmp 80f
20: cmp r12d, '%'
    jne Lfd_null                    # unknown conversion (or a trailing %): NULL
    mov byte ptr [rdi], '%'
    lea rax, [rdi + 1]
80: mov rbx, rax
    jmp 1b
90: mov eax, V_STR
    mov rdx, r15
    mov rcx, rbx
    sub rcx, r15
    jmp Lfd_ret

# ---------------------------------------------------------------------------
#  timediff(A, B) — timediffFunc
#   rbx argv (x19), r12 ctx (x20), r13 sign (x21), r14 Y (x22), r15 M (x23);
#   d2 (x28) is [rsp + FD_DT2], the output start (x24) [rsp + FD_OUT]
# ---------------------------------------------------------------------------
FN _sqlf_timediff
    ENTER FD_FRAME
    mov rbx, rdi
    mov r12, rdx
    mov rdi, r12
    mov esi, 1
    mov rdx, rbx
    mov rcx, rsp
    call Lis_date
    test rax, rax
    jnz Lfd_null
    mov rdi, r12
    mov esi, 1
    lea rdx, [rbx + 24]
    lea rcx, [rsp + FD_DT2]
    call Lis_date
    test rax, rax
    jnz Lfd_null
    mov rdi, rsp
    call Lcompute_ymd_hms
    lea rdi, [rsp + FD_DT2]
    call Lcompute_ymd_hms
    mov rax, qword ptr [rsp + DT_IJD]
    cmp rax, qword ptr [rsp + FD_DT2 + DT_IJD]
    jl 50f
    mov r13d, '+'
    mov rax, qword ptr [rsp + DT_Y]
    mov r14, rax
    sub r14, qword ptr [rsp + FD_DT2 + DT_Y]    # Y
    test r14, r14
    jz 1f
    mov qword ptr [rsp + FD_DT2 + DT_Y], rax
    mov byte ptr [rsp + FD_DT2 + DT_VJD], 0
    lea rdi, [rsp + FD_DT2]
    call Lcompute_jd
1:  mov rax, qword ptr [rsp + DT_M]
    mov r15, rax
    sub r15, qword ptr [rsp + FD_DT2 + DT_M]    # M
    jns 2f
    dec r14
    add r15, 12
2:  test r15, r15
    jz 3f
    mov qword ptr [rsp + FD_DT2 + DT_M], rax
    mov byte ptr [rsp + FD_DT2 + DT_VJD], 0
    lea rdi, [rsp + FD_DT2]
    call Lcompute_jd
3:  mov rax, qword ptr [rsp + DT_IJD]
    cmp rax, qword ptr [rsp + FD_DT2 + DT_IJD]
    jge 4f
    dec r15
    jns 31f
    mov r15d, 11
    dec r14
31: mov rax, qword ptr [rsp + FD_DT2 + DT_M]
    dec rax
    jg 32f
    mov eax, 12
    dec qword ptr [rsp + FD_DT2 + DT_Y]
32: mov qword ptr [rsp + FD_DT2 + DT_M], rax
    mov byte ptr [rsp + FD_DT2 + DT_VJD], 0
    lea rdi, [rsp + FD_DT2]
    call Lcompute_jd
    jmp 3b
4:  mov rax, qword ptr [rsp + DT_IJD]
    sub rax, qword ptr [rsp + FD_DT2 + DT_IJD]
    jmp 60f
50: mov r13d, '-'
    mov rax, qword ptr [rsp + FD_DT2 + DT_Y]
    mov rcx, qword ptr [rsp + DT_Y]
    mov r14, rax
    sub r14, rcx
    jz 51f
    mov qword ptr [rsp + FD_DT2 + DT_Y], rcx
    mov byte ptr [rsp + FD_DT2 + DT_VJD], 0
    lea rdi, [rsp + FD_DT2]
    call Lcompute_jd
51: mov rax, qword ptr [rsp + FD_DT2 + DT_M]
    mov rcx, qword ptr [rsp + DT_M]
    mov r15, rax
    sub r15, rcx
    jns 52f
    dec r14
    add r15, 12
52: test r15, r15
    jz 53f
    mov qword ptr [rsp + FD_DT2 + DT_M], rcx
    mov byte ptr [rsp + FD_DT2 + DT_VJD], 0
    lea rdi, [rsp + FD_DT2]
    call Lcompute_jd
53: mov rax, qword ptr [rsp + DT_IJD]
    cmp rax, qword ptr [rsp + FD_DT2 + DT_IJD]
    jle 54f
    dec r15
    jns 531f
    mov r15d, 11
    dec r14
531:mov rax, qword ptr [rsp + FD_DT2 + DT_M]
    inc rax
    cmp rax, 12
    jle 532f
    mov eax, 1
    inc qword ptr [rsp + FD_DT2 + DT_Y]
532:mov qword ptr [rsp + FD_DT2 + DT_M], rax
    mov byte ptr [rsp + FD_DT2 + DT_VJD], 0
    lea rdi, [rsp + FD_DT2]
    call Lcompute_jd
    jmp 53b
54: mov rax, qword ptr [rsp + FD_DT2 + DT_IJD]
    sub rax, qword ptr [rsp + DT_IJD]
60: mov rcx, 148699540800000
    add rax, rcx
    mov qword ptr [rsp + DT_IJD], rax
    mov byte ptr [rsp + DT_VYMD], 0
    mov byte ptr [rsp + DT_VHMS], 0
    mov byte ptr [rsp + DT_VTZ], 0
    mov rdi, rsp
    call Lcompute_ymd_hms
    mov edi, 48
    call _arena_alloc
    test rax, rax
    jz Lfd_null
    mov qword ptr [rsp + FD_OUT], rax
    mov byte ptr [rax], r13b
    lea rdi, [rax + 1]
    mov rsi, r14
    mov edx, 4
    mov ecx, 1
    call Lput_num
    mov byte ptr [rax], '-'
    lea rdi, [rax + 1]
    mov rsi, r15
    call Lput_02d
    mov byte ptr [rax], '-'
    lea rdi, [rax + 1]
    mov rsi, qword ptr [rsp + DT_D]
    dec rsi
    call Lput_02d
    mov byte ptr [rax], ' '
    lea rdi, [rax + 1]
    mov rsi, qword ptr [rsp + DT_H]
    call Lput_02d
    mov byte ptr [rax], ':'
    lea rdi, [rax + 1]
    mov rsi, qword ptr [rsp + DT_MI]
    call Lput_02d
    mov byte ptr [rax], ':'
    lea rdi, [rax + 1]
    mov rsi, qword ptr [rsp + DT_S]
    mov edx, 3
    mov ecx, (FF_ZERO | ('f' << 24))
    mov r8d, 6
    call Lput_flt
    mov rdx, qword ptr [rsp + FD_OUT]
    mov rcx, rax
    sub rcx, rdx
    mov eax, V_STR
    jmp Lfd_ret
