# ============================================================================
#  SQL function library — core scalar functions (x86-64 port of
#  FuncCore.arm64.s). Contract: framework/View/ENGINE.md, "SQL engine" →
#  "Function library"; table: framework/Database/Sqlite/functions.s.
#  SQLite 3.45.2's func.c semantics, function by function (comments name the
#  C function mirrored).
#
#  Handlers: (t,a,b) _sqlf_<name>(argv, argc, ctx) — rdi, rsi, rdx in,
#  rax, rdx, rcx out. Shared helpers for the other Func* files:
#    (ptr, len, isnull) _sqlu_text(slot*)      sqlite3_value_text + bytes
#    ptr               _sqlu_alloc(n, ctx)      arena, n+1 bytes; 0 + "out of memory"
#    (cp, next)        _sqlu_utf8_read(p, end)  sqlite3Utf8Read (lenient); leaf:
#                                               rax, rdx, rcx, rdi, r8 only
#    end               _sqlu_utf8_put(dst, cp)  1-4 bytes (no validation); leaf:
#                                               rax, rcx only
#    (t,a,b)           _sqlu_numeric(slot*)     sqlite3_value_numeric_type's value
#    bits              _sqlu_value_double(slot*)
#    -1/0/1            _sqlu_wrong_args(ctx)    "wrong number of arguments to function X()"
#
#  Register mapping: arm x19..x23 → rbx, r12, r13, r14, r15; the extra
#  callee-saved registers (x24..x28) live in ENTER locals, noted per routine.
#  Doubles are computed in scalar SSE2 only (no FMA, no x87, no SSE4.1).
# ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"
.include "sqlthread.inc"

.equ MAX_LENGTH, 1000000000         # SQLITE_MAX_LENGTH

# load slot \idx of the argv array in \base into \rt, \ra, \rb
# (t is loaded last, so base may be rt; base must not be ra or rb)
.macro LDSLOT base, idx, rt, ra, rb
    mov \rb, qword ptr [\base + ((\idx) * 24 + 16)]
    mov \ra, qword ptr [\base + ((\idx) * 24 + 8)]
    mov \rt, qword ptr [\base + ((\idx) * 24)]
.endm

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

SECTION_CSTRING
l_overflow:  .asciz "integer overflow"
l_toobig:    .asciz "string or blob too big"
l_nomem:     .asciz "out of memory"
l_version:   .asciz "3.45.2"
l_t_null:    .asciz "null"
l_t_int:     .asciz "integer"
l_t_real:    .asciz "real"
l_t_text:    .asciz "text"
l_t_blob:    .asciz "blob"
l_likeli:    .asciz "second argument to likelihood() must be a constant between 0.0 and 1.0"
l_hexdig:    .asciz "0123456789ABCDEF"

SECTION_CONST
.p2align 3
lc_one:      .quad 0x3ff0000000000000   # 1.0
lc_half:     .quad 0x3fe0000000000000   # 0.5
lc_mhalf:    .quad 0xbfe0000000000000   # -0.5

SECTION_TEXT

# ---------------------------------------------------------------------------
#  helpers
# ---------------------------------------------------------------------------

# (ptr, len, isnull) _sqlu_text(slot*) — the value as TEXT bytes (BLOB: the
# same bytes); NULL → (0, 0, 1)
FN _sqlu_text
    mov r8, qword ptr [rdi]
    mov rax, qword ptr [rdi + 8]
    mov rdx, qword ptr [rdi + 16]
    cmp r8, V_STR
    je 1f
    cmp r8, V_BLOB
    je 1f
    test r8, r8
    jz 2f
    cmp r8, V_FLOAT
    je 3f
    sub rsp, 8
    mov rdi, r8
    mov rsi, rax
    call _sql_to_text
    add rsp, 8
    test rax, rax
    jz 2f
    mov rax, rdx
    mov rdx, rcx
1:  xor ecx, ecx
    ret
2:  xor eax, eax
    xor edx, edx
    mov ecx, 1
    ret
3:  sub rsp, 8                      # REAL: SQLite's exact "%!.15g"
    mov rdi, rax
    call _sqlu_flt_text
    add rsp, 8
    xor ecx, ecx
    ret

# ptr _sqlu_alloc(n, ctx) — n+1 arena bytes; 0 (and the error set) when the
# request is too big — above MEMORY_ITEM_MAX, our SQLITE_LIMIT_LENGTH:
# "string or blob too big" — or the memory manager refuses (MEMORY_LIMIT:
# "out of memory")
FN _sqlu_alloc
    push rbx                        # rbx = ctx (arm x19)
    push r12                        # r12 = error code
    sub rsp, 8                      # [rsp] = message
    mov rbx, rsi
    mov eax, MAX_LENGTH
    cmp rdi, rax
    ja 2f
    cmp rdi, qword ptr [rip + _mem_item_max]
    jae 2f                          # n + 1 bytes would be above it
    inc rdi
    call _arena_alloc
    test rax, rax
    jz 3f
    add rsp, 8
    pop r12
    pop rbx
    ret
2:  lea rsi, [rip + l_toobig]
    mov r12d, 18                    # SQLITE_TOOBIG
    jmp 5f
3:  lea rsi, [rip + l_nomem]
    mov r12d, SQ_NOMEM
5:  mov qword ptr [rsp], rsi
    mov rdi, rbx
    call _sql_error
    mov rsi, qword ptr [rsp]
    test rbx, rbx                   # the code too, when this message won
    jz 4f
    cmp qword ptr [rbx + CTX_ERR], rsi
    jne 4f
    mov qword ptr [rbx + CTX_ERRCODE], r12
4:  xor eax, eax
    add rsp, 8
    pop r12
    pop rbx
    ret

# (cp, next) _sqlu_utf8_read(p, end) — leaf; sqlite3Utf8Read bounded by end
# (p < end): a lead byte >= 0xc0 takes every following 10xxxxxx byte; the
# result is U+FFFD when overlong-ish (< 0x80), a surrogate or xFFFE/xFFFF
FN _sqlu_utf8_read
    movzx eax, byte ptr [rdi]
    inc rdi
    cmp eax, 0xc0
    jb 9f
    # sqlite3Utf8Trans1: keep the low bits of the lead byte
    mov ecx, 0x1f
    cmp eax, 0xe0
    jb 1f
    mov ecx, 0x0f
    cmp eax, 0xf0
    jb 1f
    mov ecx, 0x07
    cmp eax, 0xf8
    jb 1f
    mov ecx, 0x03
    cmp eax, 0xfc
    jb 1f
    mov ecx, 0x01
    cmp eax, 0xfe
    jb 1f
    xor ecx, ecx
1:  and eax, ecx
2:  cmp rdi, rsi
    jae 3f
    movzx ecx, byte ptr [rdi]
    mov r8d, ecx
    and r8d, 0xc0
    cmp r8d, 0x80
    jne 3f
    and ecx, 0x3f
    shl eax, 6
    add eax, ecx
    inc rdi
    jmp 2b
3:  cmp eax, 0x80
    jb 4f
    mov ecx, eax
    and ecx, 0xfffff800
    cmp ecx, 0xd800
    je 4f
    mov ecx, eax
    and ecx, 0xfffffffe
    cmp ecx, 0xfffe
    je 4f
9:  mov rdx, rdi
    ret
4:  mov eax, 0xfffd
    jmp 9b

# end _sqlu_utf8_put(dst, cp) — leaf; WRITE_UTF8 (cp < 0x200000)
FN _sqlu_utf8_put
    mov rax, rdi
    cmp rsi, 0x80
    jae 1f
    mov byte ptr [rax], sil
    inc rax
    ret
1:  cmp rsi, 0x800
    jae 2f
    mov rcx, rsi
    shr rcx, 6
    or ecx, 0xc0
    mov byte ptr [rax], cl
    inc rax
    jmp 5f
2:  cmp rsi, 0x10000
    jae 3f
    mov rcx, rsi
    shr rcx, 12
    or ecx, 0xe0
    mov byte ptr [rax], cl
    inc rax
    jmp 4f
3:  mov rcx, rsi
    shr rcx, 18
    and ecx, 0x07
    or ecx, 0xf0
    mov byte ptr [rax], cl
    inc rax
    mov rcx, rsi
    shr rcx, 12
    and ecx, 0x3f
    or ecx, 0x80
    mov byte ptr [rax], cl
    inc rax
4:  mov rcx, rsi
    shr rcx, 6
    and ecx, 0x3f
    or ecx, 0x80
    mov byte ptr [rax], cl
    inc rax
5:  mov ecx, esi
    and ecx, 0x3f
    or ecx, 0x80
    mov byte ptr [rax], cl
    inc rax
    ret

# (t,a,b) _sqlu_numeric(slot*) — sqlite3_value_numeric_type: TEXT that is a
# well-formed number becomes INT/REAL (applyNumericAffinity with
# bTryForInt = 0: '3.0' stays REAL), anything else is returned unchanged
FN _sqlu_numeric
    mov rax, qword ptr [rdi]
    mov rdx, qword ptr [rdi + 8]
    mov rcx, qword ptr [rdi + 16]
    cmp rax, V_STR
    je 1f
    ret
1:  push rbx                        # rbx = ptr (x19)
    push r12                        # r12 = len (x20)
    push r13                        # r13 = rValue (x21); r9 = the integer (x22)
    mov rbx, rdx
    mov r12, rcx
    mov rdi, rdx
    mov rsi, rcx
    call _sqlu_atof
    cmp rdx, 0
    jle 8f                          # not a number: TEXT as it was
    mov r13, rax
    cmp rdx, 1
    jne 7f                          # '.' or exponent: REAL
    # alsoAnInt: sqlite3RealSameAsInt(r, (i64)r) || sqlite3Atoi64(z) == 0
    movq xmm0, r13
    FCVTZS r9, xmm0
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jp 10f
    je 6f
10: cvtsi2sd xmm1, r9
    movq rax, xmm1
    cmp rax, r13
    jne 2f
    mov rax, 0x0008000000000000     # 2^51
    cmp r9, rax
    jge 2f
    neg rax
    cmp r9, rax
    jge 6f
2:  # Atoi64 of the (pure integer) text: [spaces][+-]digits[spaces]
    mov r8, rbx
    lea r10, [rbx + r12]
    xor r11d, r11d                  # negative
3:  cmp r8, r10
    jae 7f
    movzx ecx, byte ptr [r8]
    cmp ecx, ' '
    je 31f
    lea edi, [rcx - 9]
    cmp edi, 4
    ja 32f
31: inc r8
    jmp 3b
32: cmp ecx, '-'
    jne 33f
    mov r11d, 1
    inc r8
    jmp 34f
33: cmp ecx, '+'
    jne 34f
    inc r8
34: xor r9d, r9d                    # magnitude (u64)
    mov esi, 10
4:  cmp r8, r10
    jae 5f
    movzx ecx, byte ptr [r8]
    sub ecx, '0'
    cmp ecx, 9
    ja 5f
    mov rax, r9
    mul rsi
    jc 7f                           # overflow: REAL
    add rax, rcx
    jc 7f
    mov r9, rax
    inc r8
    jmp 4b
5:  mov rax, 0x8000000000000000
    cmp r9, rax
    ja 7f
    test r11, r11
    jnz 51f
    cmp r9, rax
    je 7f                           # +2^63 does not fit
    jmp 6f
51: neg r9
6:  mov eax, V_INT
    mov rdx, r9
    jmp 9f
7:  mov eax, V_FLOAT
    mov rdx, r13
    jmp 9f
8:  mov eax, V_STR
    mov rdx, rbx
    mov rcx, r12
9:  pop r13
    pop r12
    pop rbx
    ret

# bits _sqlu_value_double(slot*) — sqlite3_value_double: TEXT and BLOB
# through sqlite3AtoF (the value of the longest numeric prefix), NULL 0.0
FN _sqlu_value_double
    mov rax, qword ptr [rdi]
    cmp rax, V_INT
    je 1f
    cmp rax, V_FLOAT
    je 2f
    cmp rax, V_NULL
    je 3f
    sub rsp, 8
    call _sqlu_text
    mov rdi, rax
    mov rsi, rdx
    call _sqlu_atof
    add rsp, 8
    ret
1:  cvtsi2sd xmm0, qword ptr [rdi + 8]
    movq rax, xmm0
    ret
2:  mov rax, qword ptr [rdi + 8]
    ret
3:  xor eax, eax
    ret

# _sqlu_wrong_args(ctx) — the resolver's arity message for the current call
# (CTX_FUNC's name); for functions whose minimum arity the table cannot say
FN _sqlu_wrong_args
    push rbx                        # rbx = ctx (x19)
    push r12                        # r12 = name (x20)
    sub rsp, 8                      # [rsp] = message start (arm x9)
    mov rbx, rdi
    mov rax, qword ptr [rdi + CTX_FUNC]
    mov r12, qword ptr [rax + SF_NAME]
    mov rdi, r12
    call _str_len
    lea rdi, [rax + 48]
    call _arena_alloc
    test rax, rax
    jz 9f
    mov qword ptr [rsp], rax
    mov rdi, rax
    lea rsi, [rip + l_wrongargs]
    call _buf_cstr
    mov rdi, rax
    mov rsi, r12
    call _buf_cstr
    mov byte ptr [rax], '('
    mov byte ptr [rax + 1], ')'
    mov byte ptr [rax + 2], 0
    mov rsi, qword ptr [rsp]
    mov rdi, rbx
    call _sql_error
9:  xor eax, eax                    # V_NULL
    add rsp, 8
    pop r12
    pop rbx
    ret

SECTION_CSTRING
l_wrongargs: .asciz "wrong number of arguments to function "
SECTION_TEXT

# ---------------------------------------------------------------------------
#  abs(X) — absFunc
# ---------------------------------------------------------------------------
FN _sqlf_abs
    push rbx                        # rbx = ctx (arm x3)
    mov rbx, rdx
    mov r8, rdi                     # argv (arm x4)
    mov rcx, qword ptr [rdi]
    mov rdx, qword ptr [rdi + 8]
    cmp rcx, V_INT
    jne 2f
    mov eax, V_INT
    test rdx, rdx
    jns 9f
    mov r9, 0x8000000000000000
    cmp rdx, r9
    je 1f
    neg rdx
    jmp 9f
1:  mov rdi, rbx
    lea rsi, [rip + l_overflow]
    call _sql_error
    xor eax, eax
    jmp 9f
2:  xor eax, eax
    test rcx, rcx
    jz 9f
    mov rdi, r8
    call _sqlu_value_double
    movq xmm0, rax
    xorpd xmm1, xmm1
    ucomisd xmm1, xmm0              # negate only when r < 0 (not -0.0, not NaN)
    jbe 3f
    btc rax, 63
3:  mov rdx, rax
    mov eax, V_FLOAT
9:  pop rbx
    ret

# ---------------------------------------------------------------------------
#  char(X1, ..., XN) — charFunc
# ---------------------------------------------------------------------------
FN _sqlf_char
    ENTER
    mov rbx, rdi                    # argv
    mov r12, rsi                    # argc
    lea rdi, [rsi * 4]
    mov rsi, rdx
    call _sqlu_alloc
    test rax, rax
    jz 8f
    mov r13, rax                    # start
    mov r14, rax                    # out
    xor r15d, r15d                  # i
1:  cmp r15, r12
    jge 5f
    lea rax, [r15 + r15 * 2]
    lea rax, [rbx + rax * 8]
    LDSLOT rax, 0, rdi, rsi, rdx
    call _sql_int
    inc r15
    cmp rax, 0x10ffff
    ja 2f                           # also catches x < 0 (unsigned)
    mov esi, eax
    and esi, 0x1fffff
    jmp 3f
2:  mov esi, 0xfffd
3:  mov rdi, r14
    call _sqlu_utf8_put
    mov r14, rax
    jmp 1b
5:  mov eax, V_STR
    mov rdx, r13
    mov rcx, r14
    sub rcx, r13
    LEAVE
8:  xor eax, eax
    LEAVE

# ---------------------------------------------------------------------------
#  coalesce(X, Y, ...) / ifnull(X, Y) — the first non-NULL argument
# ---------------------------------------------------------------------------
FN _sqlf_coalesce
    cmp rsi, 2
    jl Lwrong
    mov r8, rdi
1:  mov rax, qword ptr [r8]
    test rax, rax
    jnz 2f
    add r8, 24
    dec rsi
    jnz 1b
    xor eax, eax
    ret
2:  mov rdx, qword ptr [r8 + 8]
    mov rcx, qword ptr [r8 + 16]
    ret
Lwrong:
    mov rdi, rdx
    jmp _sqlu_wrong_args

# iif(X, Y, Z) — CASE WHEN X THEN Y ELSE Z END
FN _sqlf_iif
    push rbx
    mov rbx, rdi
    LDSLOT rdi, 0, rdi, rsi, rdx
    call _sql_is_true
    lea r8, [rbx + 48]
    cmp rax, 1
    jne 1f
    lea r8, [rbx + 24]
1:  LDSLOT r8, 0, rax, rdx, rcx
    pop rbx
    ret

# likelihood(X, Y) — X; Y must be a REAL in [0, 1] (exprProbability: only a
# floating-point literal qualifies)
FN _sqlf_likelihood
    cmp qword ptr [rdi + 24], V_FLOAT
    jne 1f
    movsd xmm0, qword ptr [rdi + 32]
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jb 1f                           # < 0 or NaN
    ucomisd xmm0, qword ptr [rip + lc_one]
    ja 1f
    LDSLOT rdi, 0, rax, rdx, rcx
    ret
1:  sub rsp, 8
    mov rdi, rdx
    lea rsi, [rip + l_likeli]
    call _sql_error
    add rsp, 8
    xor eax, eax
    ret

# likely(X) / unlikely(X) — X
FN _sqlf_likely
    LDSLOT rdi, 0, rax, rdx, rcx
    ret

# ---------------------------------------------------------------------------
#  concat(X, ...) — concatFunc; concat_ws(SEP, X, ...) — concatwsFunc
# ---------------------------------------------------------------------------
FN _sqlf_concat
    cmp rsi, 1
    jl Lwrong
    mov rcx, rdx
    mov rdx, rsi
    mov rsi, rdi
    xor edi, edi                    # no separator
    xor r8d, r8d
    jmp Lconcat

FN _sqlf_concat_ws
    cmp rsi, 2
    jl Lwrong
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    call _sqlu_text
    test rcx, rcx
    jnz 1f
    mov r8, rdx                     # sep len
    mov rdi, rax                    # sep ptr
    lea rsi, [rbx + 24]
    lea rdx, [r12 - 1]
    mov rcx, r13
    pop r13
    pop r12
    pop rbx
    jmp Lconcat
1:  xor eax, eax
    pop r13
    pop r12
    pop rbx
    ret

# (t,a,b) Lconcat(sep_ptr, argv, argc, ctx, sep_len) — concatFuncCore: the
# non-NULL arguments as text, separated by sep (when sep_ptr != 0 or len)
#   rbx sep ptr (x19), r12 argv (x20), r13 argc (x21), r14 ctx (x22),
#   r15 total (x23) then out (x28); locals: [rsp] (ptr, len) of the current
#   argument, +16 sep len (x24), +24 index (x25), +32 non-NULL count (x26),
#   +40 start (x27)
Lconcat:
    ENTER 48
    mov rbx, rdi
    mov qword ptr [rsp + 16], r8
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    # pass 1: total length
    xor r15d, r15d
    mov qword ptr [rsp + 24], 0
    mov qword ptr [rsp + 32], 0
1:  mov rax, qword ptr [rsp + 24]
    cmp rax, r13
    jge 2f
    lea rdi, [rax + rax * 2]
    lea rdi, [r12 + rdi * 8]
    call _sqlu_text
    inc qword ptr [rsp + 24]
    test rcx, rcx
    jnz 1b
    add r15, rdx
    inc qword ptr [rsp + 32]
    jmp 1b
2:  mov rax, qword ptr [rsp + 32]
    test rax, rax
    jz 3f
    dec rax
    imul rax, qword ptr [rsp + 16]
    add r15, rax
3:  mov rdi, r15
    mov rsi, r14
    call _sqlu_alloc
    test rax, rax
    jz 8f
    mov qword ptr [rsp + 40], rax
    mov r15, rax                    # out
    mov qword ptr [rsp + 24], 0
    mov qword ptr [rsp + 32], 0
4:  mov rax, qword ptr [rsp + 24]
    cmp rax, r13
    jge 6f
    lea rdi, [rax + rax * 2]
    lea rdi, [r12 + rdi * 8]
    call _sqlu_text
    inc qword ptr [rsp + 24]
    test rcx, rcx
    jnz 4b
    mov qword ptr [rsp], rax
    mov qword ptr [rsp + 8], rdx
    cmp qword ptr [rsp + 32], 0
    je 5f
    mov rdi, r15
    mov rsi, rbx
    mov rdx, qword ptr [rsp + 16]
    call _mem_copy
    mov r15, rax
5:  inc qword ptr [rsp + 32]
    mov rsi, qword ptr [rsp]
    mov rdx, qword ptr [rsp + 8]
    mov rdi, r15
    call _mem_copy
    mov r15, rax
    jmp 4b
6:  mov eax, V_STR
    mov rdx, qword ptr [rsp + 40]
    mov rcx, r15
    sub rcx, rdx
    LEAVE
8:  xor eax, eax
    LEAVE

# ---------------------------------------------------------------------------
#  hex(X) — hexFunc (BLOB bytes, or the text of anything else)
# ---------------------------------------------------------------------------
FN _sqlf_hex
    ENTER
    mov r14, rdx                    # ctx (x22)
    call _sqlu_text
    mov rbx, rax                    # bytes (x19)
    mov r12, rdx                    # len (x20)
    lea rdi, [rdx + rdx]
    mov rsi, r14
    call _sqlu_alloc
    test rax, rax
    jz 8f
    mov r13, rax                    # out (x21)
    lea r10, [rip + l_hexdig]
    xor r9d, r9d
    mov rdi, rax
1:  cmp r9, r12
    jge 2f
    movzx r11d, byte ptr [rbx + r9]
    mov ecx, r11d
    shr ecx, 4
    movzx ecx, byte ptr [r10 + rcx]
    mov byte ptr [rdi], cl
    and r11d, 15
    movzx ecx, byte ptr [r10 + r11]
    mov byte ptr [rdi + 1], cl
    add rdi, 2
    inc r9
    jmp 1b
2:  mov rdx, r13
    lea rcx, [r12 + r12]
    mov eax, V_STR
    LEAVE
8:  xor eax, eax
    LEAVE

# ---------------------------------------------------------------------------
#  instr(X, Y) — instrFunc
#   rbx argv (x19) then haystack (x25), r12 haystack type (x20) then isText
#   (x27), r13 needle type (x21) then needle's first byte (x28), r14 N (x22),
#   r15 needle (x23); locals: [rsp] needle len (x24), +8 haystack len (x26)
# ---------------------------------------------------------------------------
FN _sqlf_instr
    ENTER 16
    mov rbx, rdi
    mov r12, qword ptr [rdi]
    mov r13, qword ptr [rdi + 24]
    test r12, r12
    jz 8f
    test r13, r13
    jz 8f
    lea rdi, [rbx + 24]
    call _sqlu_text
    mov r15, rax                    # needle
    mov qword ptr [rsp], rdx
    mov rdi, rbx
    call _sqlu_text
    mov rbx, rax                    # haystack
    mov qword ptr [rsp + 8], rdx
    # isText unless both are BLOBs
    mov eax, 1
    cmp r12, V_BLOB
    jne 1f
    cmp r13, V_BLOB
    jne 1f
    xor eax, eax
1:  mov r12, rax
    mov r14d, 1                     # N
    cmp qword ptr [rsp], 0
    je 7f
    movzx r13d, byte ptr [r15]
2:  mov rax, qword ptr [rsp]
    cmp rax, qword ptr [rsp + 8]
    ja 6f
    movzx eax, byte ptr [rbx]
    cmp eax, r13d
    jne 3f
    mov rdi, rbx
    mov rsi, r15
    mov rdx, qword ptr [rsp]
    call _mem_eq
    test rax, rax
    jnz 7f
3:  inc r14
4:  dec qword ptr [rsp + 8]
    inc rbx
    test r12, r12
    jz 2b
    cmp qword ptr [rsp + 8], 0
    je 2b
    movzx eax, byte ptr [rbx]
    and eax, 0xc0
    cmp eax, 0x80
    je 4b
    jmp 2b
6:  xor r14d, r14d
7:  mov eax, V_INT
    mov rdx, r14
    LEAVE
8:  xor eax, eax
    LEAVE

# ---------------------------------------------------------------------------
#  length(X) — lengthFunc; octet_length(X) — bytelengthFunc
# ---------------------------------------------------------------------------
FN _sqlf_length
    sub rsp, 8
    mov rax, qword ptr [rdi]
    test rax, rax
    jz 8f
    cmp rax, V_STR
    je 1f
    call _sqlu_text                 # BLOB, INT, REAL: bytes
    mov eax, V_INT
    add rsp, 8
    ret
1:  mov r8, qword ptr [rdi + 8]     # TEXT: characters before the first NUL
    mov r9, qword ptr [rdi + 16]
    add r9, r8
    xor edx, edx
2:  cmp r8, r9
    jae 7f
    movzx ecx, byte ptr [r8]
    inc r8
    test ecx, ecx
    jz 7f
    inc rdx
    cmp ecx, 0xc0
    jb 2b
3:  cmp r8, r9
    jae 7f
    movzx ecx, byte ptr [r8]
    and ecx, 0xc0
    cmp ecx, 0x80
    jne 2b
    inc r8
    jmp 3b
7:  mov eax, V_INT
    add rsp, 8
    ret
8:  xor eax, eax
    add rsp, 8
    ret

FN _sqlf_octet_length
    sub rsp, 8
    cmp qword ptr [rdi], 0
    je 8f
    call _sqlu_text
    mov eax, V_INT
    add rsp, 8
    ret
8:  xor eax, eax
    add rsp, 8
    ret

# ---------------------------------------------------------------------------
#  lower(X) / upper(X) — ASCII only (no ICU)
# ---------------------------------------------------------------------------
FN _sqlf_lower
    xor ecx, ecx
    jmp Lcase
FN _sqlf_upper
    mov ecx, 1
Lcase:
    ENTER
    mov rbx, rcx                    # upper? (x19)
    mov r14, rdx                    # ctx (x22)
    call _sqlu_text
    test rcx, rcx
    jnz 8f
    mov r12, rax                    # text (x20)
    mov r13, rdx                    # len (x21)
    mov rdi, rdx
    mov rsi, r14
    call _sqlu_alloc
    test rax, rax
    jz 8f
    xor r9d, r9d
1:  cmp r9, r13
    jge 4f
    movzx r10d, byte ptr [r12 + r9]
    test rbx, rbx
    jz 2f
    lea r11d, [r10 - 'a']
    cmp r11d, 25
    ja 3f
    sub r10d, 32
    jmp 3f
2:  lea r11d, [r10 - 'A']
    cmp r11d, 25
    ja 3f
    add r10d, 32
3:  mov byte ptr [rax + r9], r10b
    inc r9
    jmp 1b
4:  mov rdx, rax
    mov rcx, r13
    mov eax, V_STR
    LEAVE
8:  xor eax, eax
    LEAVE

# ---------------------------------------------------------------------------
#  ltrim / rtrim / trim (X [, Y]) — trimFunc; flags 1 = left, 2 = right
#   rbx argv (x19), r12 argc (x20), r13 flags (x28), r14 zIn (x21),
#   r15 nIn (x22); locals: [rsp] charset (x23), +8 charset end (x24)
# ---------------------------------------------------------------------------
FN _sqlf_ltrim
    mov ecx, 1
    jmp Ltrim
FN _sqlf_rtrim
    mov ecx, 2
    jmp Ltrim
FN _sqlf_trim
    mov ecx, 3
Ltrim:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rcx
    cmp qword ptr [rdi], 0
    je 8f
    call _sqlu_text
    mov r14, rax                    # zIn
    mov r15, rdx                    # nIn
    cmp r12, 2
    jl Ltrim_space
    lea rdi, [rbx + 24]
    call _sqlu_text
    test rcx, rcx
    jnz 8f
    mov qword ptr [rsp], rax        # charset
    # the charset ends at its first NUL
    xor r9d, r9d
1:  cmp r9, rdx
    jge 2f
    cmp byte ptr [rax + r9], 0
    je 2f
    inc r9
    jmp 1b
2:  add r9, rax                     # charset end
    mov qword ptr [rsp + 8], r9
    cmp rax, r9
    je 7f                           # empty charset: unchanged
    test r13, 1
    jz 4f
    # left: strip while some charset character matches at zIn
3:  test r15, r15
    jz 4f
    mov rdi, r14
    mov rsi, r15
    mov rdx, qword ptr [rsp]
    mov rcx, qword ptr [rsp + 8]
    xor r8d, r8d
    call Ltrim_match
    test rax, rax
    jz 4f
    add r14, rax
    sub r15, rax
    jmp 3b
4:  test r13, 2
    jz 7f
5:  test r15, r15
    jz 7f
    mov rdi, r14
    mov rsi, r15
    mov rdx, qword ptr [rsp]
    mov rcx, qword ptr [rsp + 8]
    mov r8d, 1
    call Ltrim_match
    test rax, rax
    jz 7f
    sub r15, rax
    jmp 5b
7:  mov eax, V_STR
    mov rdx, r14
    mov rcx, r15
    LEAVE
8:  xor eax, eax
    LEAVE
Ltrim_space:
    test r13, 1
    jz 2f
1:  test r15, r15
    jz 2f
    cmp byte ptr [r14], ' '
    jne 2f
    inc r14
    dec r15
    jmp 1b
2:  test r13, 2
    jz 7b
3:  test r15, r15
    jz 7b
    cmp byte ptr [r14 + r15 - 1], ' '
    jne 7b
    dec r15
    jmp 3b

# len Ltrim_match(zIn, nIn, cs, cs_end, right) — the byte length of the first
# charset character (UTF-8 sequence, SQLITE_SKIP_UTF8) that matches at the
# start (right = 0) or the end (right = 1) of zIn; 0 = none.
#   r9 cursor (x5), r10 character start (x6), rbx len (x7), r12 base (x8),
#   r11 index (x10)
Ltrim_match:
    push rbx
    push r12
    mov r9, rdx
1:  cmp r9, rcx
    jae 9f
    mov r10, r9                     # character start
    movzx eax, byte ptr [r9]
    inc r9
    cmp eax, 0xc0
    jb 3f
2:  cmp r9, rcx
    jae 3f
    movzx eax, byte ptr [r9]
    and eax, 0xc0
    cmp eax, 0x80
    jne 3f
    inc r9
    jmp 2b
3:  mov rbx, r9                     # len
    sub rbx, r10
    cmp rbx, rsi
    ja 1b
    mov r12, rdi
    test r8, r8
    jz 4f
    mov r12, rsi
    sub r12, rbx
    add r12, rdi
4:  xor r11d, r11d
5:  cmp r11, rbx
    jge 6f
    movzx eax, byte ptr [r12 + r11]
    cmp al, byte ptr [r10 + r11]
    jne 1b
    inc r11
    jmp 5b
6:  mov rax, rbx
    pop r12
    pop rbx
    ret
9:  xor eax, eax
    pop r12
    pop rbx
    ret

# ---------------------------------------------------------------------------
#  max(X, Y, ...) / min(X, Y, ...) — minmaxFunc (scalar); NULL if any is NULL
#   rbx argv (x19), r12 argc (x20), r13 ctx (x21), r14 max? (x22),
#   r15 best (x23); locals: [rsp] index (x24), +8 current slot (x25)
# ---------------------------------------------------------------------------
FN _sqlf_max_scalar
    mov ecx, 1
    jmp Lminmax
FN _sqlf_min_scalar
    xor ecx, ecx
Lminmax:
    cmp rsi, 2
    jl Lwrong
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, rdi                    # best
    cmp qword ptr [rdi], 0
    je 8f
    mov qword ptr [rsp], 1
1:  mov rax, qword ptr [rsp]
    cmp rax, r12
    jge 5f
    lea rcx, [rax + rax * 2]
    lea rcx, [rbx + rcx * 8]
    mov qword ptr [rsp + 8], rcx
    inc qword ptr [rsp]
    cmp qword ptr [rcx], 0
    je 8f
    mov rdi, r15
    mov rsi, rcx
    mov rdx, qword ptr [r13 + CTX_COLL]
    call _sql_cmp
    test r14, r14
    jz 2f
    test rax, rax                   # max: replace when best < arg
    jns 1b
    mov r15, qword ptr [rsp + 8]
    jmp 1b
2:  test rax, rax                   # min: replace when best >= arg
    js 1b
    mov r15, qword ptr [rsp + 8]
    jmp 1b
5:  LDSLOT r15, 0, rax, rdx, rcx
    LEAVE
8:  xor eax, eax
    LEAVE

# nullif(X, Y) — X unless X = Y (the call's collation)
FN _sqlf_nullif
    push rbx
    mov rbx, rdi
    cmp qword ptr [rdi], 0
    je 8f
    cmp qword ptr [rdi + 24], 0
    je 1f
    mov rdx, qword ptr [rdx + CTX_COLL]
    lea rsi, [rdi + 24]
    call _sql_cmp
    test rax, rax
    jz 8f
1:  LDSLOT rbx, 0, rax, rdx, rcx
    pop rbx
    ret
8:  xor eax, eax
    pop rbx
    ret

# ---------------------------------------------------------------------------
#  random() — randomFunc; randomblob(N) — randomBlob
# ---------------------------------------------------------------------------
FN _sqlf_random
    sub rsp, 24
    mov rdi, rsp
    mov esi, 8
    call _random_bytes
    mov rdx, qword ptr [rsp]
    test rdx, rdx
    jns 1f
    btr rdx, 63
    neg rdx
1:  mov eax, V_INT
    add rsp, 24
    ret

FN _sqlf_randomblob
    ENTER
    mov r13, rdx                    # ctx (x21)
    LDSLOT rdi, 0, rdi, rsi, rdx
    call _sql_int
    cmp rax, 1
    jge 1f
    mov eax, 1
1:  mov rbx, rax                    # n (x19)
    mov rdi, rax
    mov rsi, r13
    call _sqlu_alloc
    test rax, rax
    jz 8f
    mov r12, rax                    # blob (x20)
    mov rdi, rax
    mov rsi, rbx
    call _random_bytes
    mov eax, V_BLOB
    mov rdx, r12
    mov rcx, rbx
    LEAVE
8:  xor eax, eax
    LEAVE

# zeroblob(N) — zeroblobFunc
FN _sqlf_zeroblob
    ENTER
    mov r13, rdx                    # ctx (x21)
    LDSLOT rdi, 0, rdi, rsi, rdx
    call _sql_int
    xor ebx, ebx
    test rax, rax
    cmovg rbx, rax                  # n (x19)
    mov rdi, rbx
    mov rsi, r13
    call _sqlu_alloc
    test rax, rax
    jz 8f
    mov r12, rax                    # blob (x20)
    xor r9d, r9d
1:  cmp r9, rbx
    jge 2f
    mov byte ptr [r12 + r9], 0
    inc r9
    jmp 1b
2:  mov eax, V_BLOB
    mov rdx, r12
    mov rcx, rbx
    LEAVE
8:  xor eax, eax
    LEAVE

# ---------------------------------------------------------------------------
#  replace(X, Y, Z) — replaceFunc
#   rbx argv (x19) then i (x28), r12 str (x20), r13 str len (x21),
#   r14 pattern (x22), r15 pattern len (x23); locals: [rsp] rep (x24),
#   +8 rep len (x25), +16 out start (x26), +24 out (x27), +32 ctx (x28),
#   +40 matches (the sizing pass)
# ---------------------------------------------------------------------------
FN _sqlf_replace
    ENTER 48
    mov rbx, rdi
    mov qword ptr [rsp + 32], rdx
    call _sqlu_text
    test rcx, rcx
    jnz 8f
    mov r12, rax                    # str
    mov r13, rdx
    lea rdi, [rbx + 24]
    call _sqlu_text
    test rcx, rcx
    jnz 8f
    test rdx, rdx
    jz 7f                           # empty pattern: X unchanged
    cmp byte ptr [rax], 0
    je 7f
    mov r14, rax                    # pattern
    mov r15, rdx
    lea rdi, [rbx + 48]
    call _sqlu_text
    test rcx, rcx
    jnz 8f
    mov qword ptr [rsp], rax        # rep
    mov qword ptr [rsp + 8], rdx
    # the exact size: count the matches first (so a result just under
    # MEMORY_ITEM_MAX is not refused for a worst-case estimate)
    mov qword ptr [rsp + 40], 0     # matches
    xor ebx, ebx                    # i
11: mov rax, r13
    sub rax, r15
    cmp rbx, rax
    jg 14f
    movzx eax, byte ptr [r12 + rbx]
    cmp al, byte ptr [r14]
    jne 13f
    lea rdi, [r12 + rbx]
    mov rsi, r14
    mov rdx, r15
    call _mem_eq
    test rax, rax
    jz 13f
    inc qword ptr [rsp + 40]
    add rbx, r15
    jmp 11b
13: inc rbx
    jmp 11b
14: mov rax, qword ptr [rsp + 8]    # nStr + matches * (nRep - nPat)
    sub rax, r15
    imul rax, qword ptr [rsp + 40]
    lea rdi, [rax + r13]
    mov rsi, qword ptr [rsp + 32]
    call _sqlu_alloc
    test rax, rax
    jz 8f
    mov qword ptr [rsp + 16], rax   # out start
    mov qword ptr [rsp + 24], rax   # out
    xor ebx, ebx                    # i
1:  mov rax, r13
    sub rax, r15
    cmp rbx, rax
    jg 4f
    test rax, rax
    js 4f
    movzx eax, byte ptr [r12 + rbx]
    cmp al, byte ptr [r14]
    jne 3f
    lea rdi, [r12 + rbx]
    mov rsi, r14
    mov rdx, r15
    call _mem_eq
    test rax, rax
    jz 3f
    mov rdi, qword ptr [rsp + 24]
    mov rsi, qword ptr [rsp]
    mov rdx, qword ptr [rsp + 8]
    call _mem_copy
    mov qword ptr [rsp + 24], rax
    add rbx, r15
    jmp 1b
3:  movzx eax, byte ptr [r12 + rbx]
    mov rcx, qword ptr [rsp + 24]
    mov byte ptr [rcx], al
    inc rcx
    mov qword ptr [rsp + 24], rcx
    inc rbx
    jmp 1b
4:  lea rsi, [r12 + rbx]
    mov rdx, r13
    sub rdx, rbx
    mov rdi, qword ptr [rsp + 24]
    call _mem_copy
    mov rdx, qword ptr [rsp + 16]
    mov rcx, rax
    sub rcx, rdx
    mov eax, V_STR
    LEAVE
7:  mov eax, V_STR                  # X's text unchanged
    mov rdx, r12
    mov rcx, r13
    LEAVE
8:  xor eax, eax
    LEAVE

# ---------------------------------------------------------------------------
#  round(X [, N]) — roundFunc
#   rbx argv (x19), r12 n (x20), r14 ctx (x22)
# ---------------------------------------------------------------------------
FN _sqlf_round
    ENTER
    mov rbx, rdi
    mov r14, rdx
    xor r12d, r12d                  # n
    cmp rsi, 2
    jl 1f
    cmp qword ptr [rdi + 24], 0
    je 8f
    LDSLOT rbx, 1, rdi, rsi, rdx
    call _sql_int
    movsxd rax, eax                 # sqlite3_value_int
    mov ecx, 30
    cmp rax, 30
    cmovg rax, rcx
    test rax, rax
    cmovg r12, rax
1:  cmp qword ptr [rbx], 0
    je 8f
    LDSLOT rbx, 0, rdi, rsi, rdx
    call _sql_real
    # |r| > 2^52 (or NaN): nothing to round
    mov rcx, rax
    btr rcx, 63
    mov rdx, 0x4330000000000000
    cmp rcx, rdx
    ja 7f
    test r12, r12
    jnz 3f
    movq xmm0, rax
    movsd xmm1, qword ptr [rip + lc_half]
    xorpd xmm2, xmm2
    ucomisd xmm2, xmm0              # r < 0: -0.5
    jbe 2f
    movsd xmm1, qword ptr [rip + lc_mhalf]
2:  addsd xmm0, xmm1
    cvttsd2si rcx, xmm0             # |r + 0.5| <= 2^52 + 1: in range
    cvtsi2sd xmm0, rcx
    movq rax, xmm0
    jmp 7f
3:  # sqlite3_mprintf("%!.*f", n, r), then sqlite3AtoF
    mov rdi, rax
    mov rsi, r12
    mov edx, (1 | ('f' << 24))       # FF_ALT2 | 'f'
    xor ecx, ecx
    call _sqlu_flt_fmt
    test rax, rax
    jz 8f
    mov rdi, rax
    mov rsi, rdx
    call _sqlu_atof
7:  mov rdx, rax
    mov eax, V_FLOAT
    LEAVE
8:  xor eax, eax
    LEAVE

# ---------------------------------------------------------------------------
#  sign(X) — signFunc
# ---------------------------------------------------------------------------
FN _sqlf_sign
    sub rsp, 8
    call _sqlu_numeric
    cmp rax, V_INT
    je 1f
    cmp rax, V_FLOAT
    jne 8f
    movq xmm0, rdx
    jmp 2f
1:  cvtsi2sd xmm0, rdx
2:  xor edx, edx
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jp 3f
    je 3f
    mov edx, 1
    ja 3f
    mov rdx, -1
3:  mov eax, V_INT
    add rsp, 8
    ret
8:  xor eax, eax
    add rsp, 8
    ret

# ---------------------------------------------------------------------------
#  substr(X, Y [, Z]) / substring — substrFunc
#   rbx argv (x19), r12 argc (x20) then the text end (x10), r13 p0type (x21),
#   r14 z (x22), r15 bytes (x23); locals: [rsp] p1 (x24), +8 len (x25),
#   +16 p2 (x26), +24 negP2 (x27). After the last call: r8 p1, r9 len,
#   r10 p2, r11 negP2, rdx the cursor (x9).
# ---------------------------------------------------------------------------
FN _sqlf_substr
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    cmp qword ptr [rdi + 24], 0
    je 8f
    cmp r12, 3
    jl 1f
    cmp qword ptr [rdi + 48], 0
    je 8f
1:  mov r13, qword ptr [rdi]        # p0type
    test r13, r13
    jz 8f
    call _sqlu_text
    mov r14, rax                    # z
    mov r15, rdx                    # bytes
    LDSLOT rbx, 1, rdi, rsi, rdx
    call _sql_int
    movsxd rax, eax                 # p1 (sqlite3_value_int)
    mov qword ptr [rsp], rax
    xor ecx, ecx                    # len (text: chars, only when p1 < 0)
    cmp r13, V_BLOB
    jne 2f
    mov rcx, r15
    jmp 4f
2:  test rax, rax
    jns 4f
    mov r9, r14
    lea r10, [r14 + r15]
3:  cmp r9, r10
    jae 4f
    movzx eax, byte ptr [r9]
    inc r9
    test eax, eax
    jz 4f
    inc rcx
    cmp eax, 0xc0
    jb 3b
31: cmp r9, r10
    jae 4f
    movzx eax, byte ptr [r9]
    and eax, 0xc0
    cmp eax, 0x80
    jne 3b
    inc r9
    jmp 31b
4:  mov qword ptr [rsp + 8], rcx
    mov qword ptr [rsp + 24], 0     # negP2
    mov qword ptr [rsp + 16], MAX_LENGTH    # p2 (SQLITE_LIMIT_LENGTH)
    cmp r12, 3
    jl 5f
    LDSLOT rbx, 2, rdi, rsi, rdx
    call _sql_int
    movsxd rax, eax
    test rax, rax
    jns 41f
    neg rax
    mov qword ptr [rsp + 24], 1
41: mov qword ptr [rsp + 16], rax
5:  mov r8, qword ptr [rsp]
    mov r9, qword ptr [rsp + 8]
    mov r10, qword ptr [rsp + 16]
    mov r11, qword ptr [rsp + 24]
    test r8, r8
    jns 6f
    add r8, r9
    jns 7f
    add r10, r8
    test r10, r10
    jg 52f
    xor r10d, r10d
52: xor r8d, r8d
    jmp 7f
6:  test r8, r8
    jz 61f
    dec r8
    jmp 7f
61: test r10, r10
    jle 7f
    dec r10
7:  test r11, r11
    jz 71f
    sub r8, r10
    jns 71f
    add r10, r8
    xor r8d, r8d
71: cmp r13, V_BLOB
    je 75f
    # TEXT: skip p1 characters, then take p2 (both stop at a NUL)
    mov rdx, r14
    lea r12, [r14 + r15]
72: test r8, r8
    jz 73f
    mov rdi, rdx
    mov rsi, r12
    call Lskip_char
    test rax, rax
    jz 73f
    mov rdx, rax
    dec r8
    jmp 72b
73: mov r14, rdx                    # start
74: test r10, r10
    jz 76f
    mov rdi, rdx
    mov rsi, r12
    call Lskip_char
    test rax, rax
    jz 76f
    mov rdx, rax
    dec r10
    jmp 74b
76: mov rcx, rdx
    sub rcx, r14
    mov rdx, r14
    mov eax, V_STR
    LEAVE
75: cmp r8, r9
    jl 77f
    xor r8d, r8d
    xor r10d, r10d
    jmp 78f
77: mov rax, r9
    sub rax, r8
    cmp r10, rax
    jle 78f
    mov r10, rax
78: mov eax, V_BLOB
    lea rdx, [r14 + r8]
    mov rcx, r10
    LEAVE
8:  xor eax, eax
    LEAVE

# next Lskip_char(p, end) — leaf (rax, rcx, rdi); SQLITE_SKIP_UTF8 unless at
# end or a NUL (→ 0)
Lskip_char:
    cmp rdi, rsi
    jae 9f
    movzx ecx, byte ptr [rdi]
    inc rdi
    test ecx, ecx
    jz 9f
    cmp ecx, 0xc0
    jb 2f
1:  cmp rdi, rsi
    jae 2f
    movzx ecx, byte ptr [rdi]
    and ecx, 0xc0
    cmp ecx, 0x80
    jne 2f
    inc rdi
    jmp 1b
2:  mov rax, rdi
    ret
9:  xor eax, eax
    ret

# ---------------------------------------------------------------------------
#  typeof(X), sqlite_version()
# ---------------------------------------------------------------------------
FN _sqlf_typeof
    mov r8, qword ptr [rdi]
    lea rdx, [rip + l_t_null]
    mov ecx, 4
    cmp r8, V_INT
    jne 1f
    lea rdx, [rip + l_t_int]
    mov ecx, 7
1:  cmp r8, V_FLOAT
    jne 2f
    lea rdx, [rip + l_t_real]
    mov ecx, 4
2:  cmp r8, V_STR
    jne 3f
    lea rdx, [rip + l_t_text]
    mov ecx, 4
3:  cmp r8, V_BLOB
    jne 4f
    lea rdx, [rip + l_t_blob]
    mov ecx, 4
4:  mov eax, V_STR
    ret

FN _sqlf_sqlite_version
    mov eax, V_STR
    lea rdx, [rip + l_version]
    mov ecx, 6
    ret

# ---------------------------------------------------------------------------
#  unicode(X) — unicodeFunc
# ---------------------------------------------------------------------------
FN _sqlf_unicode
    sub rsp, 8
    call _sqlu_text
    test rcx, rcx
    jnz 8f
    test rdx, rdx
    jz 8f
    cmp byte ptr [rax], 0
    je 8f
    lea rsi, [rax + rdx]
    mov rdi, rax
    call _sqlu_utf8_read
    mov rdx, rax
    mov eax, V_INT
    add rsp, 8
    ret
8:  xor eax, eax
    add rsp, 8
    ret

# ---------------------------------------------------------------------------
#  unhex(X [, Y]) — unhexFunc
#   rbx argv (x19) then p (x26), r12 argc (x20) then blob (x25), r13 ctx
#   (x28) then the high nibble (x27), r14 zHex (x21), r15 zEnd (x22);
#   locals: [rsp] pass set (x23), +8 its end (x24)
# ---------------------------------------------------------------------------
FN _sqlf_unhex
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    call _sqlu_text
    test rcx, rcx
    jnz 8f
    mov r14, rax                    # zHex
    lea r15, [rax + rdx]            # zEnd
    lea rax, [rip + l_empty]
    mov qword ptr [rsp], rax
    mov qword ptr [rsp + 8], rax    # zPass end
    cmp r12, 2
    jl 1f
    lea rdi, [rbx + 24]
    call _sqlu_text
    test rcx, rcx
    jnz 8f
    mov qword ptr [rsp], rax
    add rax, rdx
    mov qword ptr [rsp + 8], rax
1:  mov rdi, r15
    sub rdi, r14
    shr rdi, 1
    mov rsi, r13
    call _sqlu_alloc
    test rax, rax
    jz 8f
    mov r12, rax                    # blob
    mov rbx, rax                    # p
2:  cmp r14, r15
    jae 7f
    movzx edi, byte ptr [r14]
    test edi, edi
    jz 7f
3:  call Lhexval
    test rax, rax
    jns 5f
    # not a hex digit: one UTF-8 character that must be in the pass set
    mov rdi, r14
    mov rsi, r15
    call _sqlu_utf8_read
    mov r14, rdx
    mov rdi, rax
    mov rsi, qword ptr [rsp]
    mov rdx, qword ptr [rsp + 8]
    call Lset_has
    test rax, rax
    jz 8f
    cmp r14, r15
    jae 7f
    movzx edi, byte ptr [r14]
    test edi, edi
    jz 7f
    jmp 3b
5:  mov r13, rax                    # high nibble
    inc r14
    xor edi, edi
    cmp r14, r15
    jae 6f
    movzx edi, byte ptr [r14]
    inc r14
6:  call Lhexval
    test rax, rax
    js 8f
    shl r13, 4
    or rax, r13
    mov byte ptr [rbx], al
    inc rbx
    jmp 2b
7:  mov eax, V_BLOB
    mov rdx, r12
    mov rcx, rbx
    sub rcx, r12
    LEAVE
8:  xor eax, eax
    LEAVE

# v Lhexval(c) — leaf (rax only); 0..15, or -1
Lhexval:
    lea eax, [rdi - '0']
    cmp eax, 9
    jbe 1f
    mov eax, edi
    or eax, 0x20
    sub eax, 'a'
    cmp eax, 5
    ja 2f
    add eax, 10
1:  ret
2:  mov rax, -1
    ret

# found Lset_has(cp, set, set_end) — the UTF-8 set contains cp
Lset_has:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
1:  cmp r12, r13
    jae 8f
    mov rdi, r12
    mov rsi, r13
    call _sqlu_utf8_read
    mov r12, rdx
    cmp rax, rbx
    jne 1b
    mov eax, 1
    jmp 9f
8:  xor eax, eax
9:  pop r13
    pop r12
    pop rbx
    ret

SECTION_CSTRING
l_empty: .asciz ""
SECTION_TEXT

# ---------------------------------------------------------------------------
#  changes() / total_changes() / last_insert_rowid() — the connection's
#  counters (Api: _sql_changes / _sql_total_changes / _sql_last_insert_rowid)
# ---------------------------------------------------------------------------
FN _sqlf_changes
    sub rsp, 8
    LDQ rdi, SQT_DB
    call _sql_changes
    mov rdx, rax
    mov eax, V_INT
    xor ecx, ecx
    add rsp, 8
    ret

FN _sqlf_total_changes
    sub rsp, 8
    LDQ rdi, SQT_DB
    call _sql_total_changes
    mov rdx, rax
    mov eax, V_INT
    xor ecx, ecx
    add rsp, 8
    ret

FN _sqlf_last_insert_rowid
    sub rsp, 8
    LDQ rdi, SQT_DB
    call _sql_last_insert_rowid
    mov rdx, rax
    mov eax, V_INT
    xor ecx, ecx
    add rsp, 8
    ret
