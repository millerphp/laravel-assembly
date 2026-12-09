# ============================================================================
#  SQL engine values (x86-64 port of Mem.arm64.s) — SQLite's vdbemem.c /
#  util.c equivalents: numeric conversions, affinities, CAST, REAL → TEXT,
#  truth, LIKE / GLOB, plus the engine's plumbing: zeroed arena allocation,
#  errors (throw to the statement's catch point), lists and row sets.
#  Contract: framework/View/ENGINE.md, "SQL engine"; layouts: sqlite.inc,
#  sql.inc.
#
#    ptr        _sql_alloc(size)                zeroed; throws on exhaustion.
#                                               Preserves EVERY register but
#                                               rax (and flags): rdi, rsi, rdx,
#                                               rcx, r8-r11 survive, so callers
#                                               ported 1:1 from arm (which
#                                               relied on x1 surviving) work.
#    noreturn   _sql_throw(msg_cstr)            / _sql_throw_code(code, msg)
#    noreturn   _sql_throw_nomem()              after a failed arena allocation:
#                                               TOOBIG (18) / NOMEM (7)
#    cstr       _sql_msg(prefix, ptr, len, suffix)
#    void       _sql_error(ctx, msg)            first error wins
#    us         _sql_now(ctx)
#    -1/0/1     _sql_cmp(slot*, slot*, coll)
#    fn | 0     _sql_coll_find(ptr, len)
#    LIST*      _list_new(), _list_push(list, item) → list
#    ROWSET*    _rs_new(ncol);  slots* _rs_push(rs)
#    (ptr,len)  _sql_flt_text(bits), _sql_int_text(int)      rax, rdx
#    (t,a,b)    _sql_to_text / _sql_num (t,a,b); _sql_cast / _sql_affinity (t,a,b,aff)
#               in rdi, rsi, rdx (, rcx); out rax, rdx, rcx
#    int        _sql_int(t,a,b);  bits _sql_real(t,a,b);  0/1/-1 _sql_is_true(t,a,b)
#    (t,a,b)    _sqlf_like / _sqlf_glob (argv, argc, ctx)
#
#  The catch point: a function that may see an error (prepare, step) stores
#  rsp, rbp and a resume address in the per-thread block's SQT_JMP
#  (SQL_CATCH in Api.x86_64.s); _sql_throw records the message in the
#  current context (SQT_CTX) and jumps there. The resuming function
#  reloads its state from memory; its LEAVE restores the caller's registers from its own frame.
#
#  Register mapping: arm x19..x23 → rbx, r12, r13, r14, r15; x24..x28 live in
#  ENTER locals where a routine needs them (noted per routine). Doubles:
#  scalar SSE2 only.
# ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "mem.inc"
.include "sql.inc"
.include "sqlthread.inc"

SECTION_CSTRING
l_nomem:   .asciz "out of memory"
l_inf:     .asciz "Inf"
l_ninf:    .asciz "-Inf"
l_zero:    .asciz "0.0"
l_binary:  .asciz "BINARY"
l_nocase:  .asciz "NOCASE"
l_rtrim:   .asciz "RTRIM"
l_esc1:    .asciz "ESCAPE expression must be a single character"

SECTION_TEXT

# ptr _sql_alloc(size) — zeroed request-arena memory; throws "out of memory"
# (or "string or blob too big", _sql_throw_nomem). Preserves all registers
# except rax: every caller-saved register is saved here, since _arena_alloc's
# slow path (a new chunk run) is an ordinary call.
FN _sql_alloc
    push rdi
    push rsi
    push rdx
    push rcx
    push r8
    push r9
    push r10
    push r11                        # rsp ≡ 8 (mod 16) here
    add rdi, 15
    and rdi, -16
    push rdi                        # rounded size; rsp 16-aligned
    mov qword ptr fs:[TC_ARENA + ARN_ENGINE], 1   # SQLite's own memory: outside
    call _arena_alloc                             # MEMORY_REQUEST_LIMIT
    mov qword ptr fs:[TC_ARENA + ARN_ENGINE], 0
    pop rcx                         # rcx = rounded size
    test rax, rax
    jz 9f
    mov rdx, rax
    mov rdi, rax
    xor eax, eax
    rep stosb
    mov rax, rdx
    pop r11
    pop r10
    pop r9
    pop r8
    pop rcx
    pop rdx
    pop rsi
    pop rdi
    ret
9:  jmp _sql_throw_nomem            # rsp as at entry (noreturn)

# noreturn _sql_throw_nomem() — after a failed arena allocation: "string or
# blob too big" (18) when it was above MEMORY_ITEM_MAX, else "out of memory"
FN _sql_throw_nomem
    sub rsp, 8
    call _arena_error
    add rsp, 8
    cmp rax, MEM_E_ITEM
    je 1f
    mov edi, SQ_NOMEM
    LA rsi, l_nomem
    jmp _sql_throw_code
1:  mov edi, SQ_TOOBIG
    LSTR rsi, "string or blob too big"
    jmp _sql_throw_code

# noreturn _sql_throw(msg_cstr)
FN _sql_throw
    mov rsi, rdi
    mov edi, SQ_ERROR
    jmp _sql_throw_code

# noreturn _sql_throw_code(code, msg_cstr) — an error already recorded wins
FN _sql_throw_code
    LDQ rax, SQT_CTX
    test rax, rax
    jnz 1f
    LAQ rax, SQT_FALLBACK
1:  cmp qword ptr [rax + CTX_ERR], 0
    jne 2f
    mov qword ptr [rax + CTX_ERR], rsi
    mov qword ptr [rax + CTX_ERRCODE], rdi
2:  LAQ rax, SQT_JMP
    mov rsp, qword ptr [rax]
    mov rbp, qword ptr [rax + 8]
    jmp qword ptr [rax + 16]

# void _sql_error(ctx, msg_cstr) — record an error (first one wins)
FN _sql_error
    test rdi, rdi
    jnz 1f
    LDQ rdi, SQT_CTX
    test rdi, rdi
    jz 9f
1:  cmp qword ptr [rdi + CTX_ERR], 0
    jne 9f
    mov qword ptr [rdi + CTX_ERR], rsi
    mov qword ptr [rdi + CTX_ERRCODE], SQ_ERROR
9:  ret

# us _sql_now(ctx) — the statement's time (taken on first use)
FN _sql_now
    push rbx                        # rbx = ctx (arm x19)
    mov rbx, rdi
    test rbx, rbx
    jnz 1f
    LDQ rbx, SQT_CTX
1:  mov rax, qword ptr [rbx + CTX_NOW]
    test rax, rax
    jnz 2f
    call _now_us
    mov qword ptr [rbx + CTX_NOW], rax
2:  pop rbx
    ret

# -1/0/1 _sql_cmp(slot*, slot*, coll) — _sq_value_cmp, a JSON subtype
# ignored (V_JSON compares as the V_STR it is)
FN _sql_cmp
    cmp qword ptr [rdi], V_JSON
    je 1f
    cmp qword ptr [rsi], V_JSON
    je 1f
    jmp _sq_value_cmp
1:  sub rsp, 56                     # two slot copies at [rsp], [rsp + 24]
    mov r8d, V_STR
    mov rax, qword ptr [rdi]
    cmp rax, V_JSON
    cmove rax, r8
    mov qword ptr [rsp], rax
    mov rax, qword ptr [rdi + 8]
    mov qword ptr [rsp + 8], rax
    mov rax, qword ptr [rdi + 16]
    mov qword ptr [rsp + 16], rax
    mov rax, qword ptr [rsi]
    cmp rax, V_JSON
    cmove rax, r8
    mov qword ptr [rsp + 24], rax
    mov rax, qword ptr [rsi + 8]
    mov qword ptr [rsp + 32], rax
    mov rax, qword ptr [rsi + 16]
    mov qword ptr [rsp + 40], rax
    mov rdi, rsp
    lea rsi, [rsp + 24]
    call _sq_value_cmp              # rdx = coll, untouched
    add rsp, 56
    ret

# cstr _sql_msg(prefix_cstr, ptr, len, suffix_cstr) — "prefix" + slice + "suffix"
# rbx prefix, r12 ptr, r13 len, r14 suffix, r15 prefix len;
# [rsp] suffix len (x24), [rsp + 8] out (x25)
FN _sql_msg
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    call _str_len
    mov r15, rax
    mov qword ptr [rsp], 0
    test r14, r14
    jz 1f
    mov rdi, r14
    call _str_len
    mov qword ptr [rsp], rax
1:  lea rdi, [r15 + r13 + 1]
    add rdi, qword ptr [rsp]
    call _sql_alloc
    mov qword ptr [rsp + 8], rax
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r15
    call _mem_copy
    mov rdi, rax
    mov rsi, r12
    mov rdx, r13
    call _mem_copy
    test r14, r14
    jz 2f
    mov rdi, rax
    mov rsi, r14
    mov rdx, qword ptr [rsp]
    call _mem_copy
2:  mov byte ptr [rax], 0
    mov rax, qword ptr [rsp + 8]
    LEAVE

# fn | 0 _sql_coll_find(ptr, len) — BINARY / NOCASE / RTRIM, any case
# rbx ptr, r12 len, r13 candidate
FN _sql_coll_find
    ENTER
    mov rbx, rdi
    mov r12, rsi
    LA rdx, l_binary
    mov ecx, 6
    call coll_is
    LA r13, _coll_binary
    test rax, rax
    jnz 8f
    mov rdi, rbx
    mov rsi, r12
    LA rdx, l_nocase
    mov ecx, 6
    call coll_is
    LA r13, _coll_nocase
    test rax, rax
    jnz 8f
    mov rdi, rbx
    mov rsi, r12
    LA rdx, l_rtrim
    mov ecx, 5
    call coll_is
    LA r13, _coll_rtrim
    test rax, rax
    jnz 8f
    xor r13d, r13d
8:  mov rax, r13
    LEAVE

# bool coll_is(p1, l1, p2, l2) — equal ignoring ASCII case
coll_is:
    cmp rsi, rcx
    jne 1f
    sub rsp, 8
    call _coll_nocase
    add rsp, 8
    test rax, rax
    sete al
    movzx eax, al
    ret
1:  xor eax, eax
    ret

# --------------------------------------------------------------------------
#  Lists and row sets
# --------------------------------------------------------------------------

# LIST* _list_new()
FN _list_new
    push rbx                        # rbx = list (arm x19)
    mov edi, L_SIZE
    call _sql_alloc
    mov rbx, rax
    mov edi, 8 * 8
    call _sql_alloc
    mov qword ptr [rbx + L_DATA], rax
    mov qword ptr [rbx + L_CAP], 8
    mov rax, rbx
    pop rbx
    ret

# LIST* _list_push(list | 0, item) — appends; creates the list when 0
# rbx list, r12 item, r13 new data
FN _list_push
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    test rbx, rbx
    jnz 1f
    call _list_new
    mov rbx, rax
1:  mov rax, qword ptr [rbx + L_N]
    cmp rax, qword ptr [rbx + L_CAP]
    jb 2f
    mov rdi, qword ptr [rbx + L_CAP]
    shl rdi, 4                      # 2 * cap * 8
    call _sql_alloc
    mov r13, rax
    mov rdi, rax
    mov rsi, qword ptr [rbx + L_DATA]
    mov rdx, qword ptr [rbx + L_N]
    shl rdx, 3
    call _mem_copy
    mov qword ptr [rbx + L_DATA], r13
    shl qword ptr [rbx + L_CAP], 1
2:  mov rax, qword ptr [rbx + L_N]
    mov rcx, qword ptr [rbx + L_DATA]
    mov qword ptr [rcx + rax * 8], r12
    inc rax
    mov qword ptr [rbx + L_N], rax
    mov rax, rbx
    pop r13
    pop r12
    pop rbx
    ret

# ROWSET* _rs_new(ncol)
FN _rs_new
    push rbx
    mov rbx, rdi
    mov edi, RS_SIZE
    call _sql_alloc
    mov qword ptr [rax + RS_NCOL], rbx
    pop rbx
    ret

# slots* _rs_push(rs) — a new row of NULLs
# rbx rs, r12 row, r13 new rows array
FN _rs_push
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov rax, qword ptr [rbx + RS_N]
    mov rcx, qword ptr [rbx + RS_CAP]
    cmp rax, rcx
    jb 1f
    shl rcx, 1
    cmp rcx, 16
    jae 2f
    mov ecx, 16
2:  mov qword ptr [rbx + RS_CAP], rcx
    lea rdi, [rcx * 8]
    call _sql_alloc
    mov r13, rax
    mov rdi, rax
    mov rsi, qword ptr [rbx + RS_ROWS]
    mov rdx, qword ptr [rbx + RS_N]
    shl rdx, 3
    call _mem_copy
    mov qword ptr [rbx + RS_ROWS], r13
1:  imul rdi, qword ptr [rbx + RS_NCOL], SLOT_SIZE
    add rdi, 8
    call _sql_alloc
    mov r12, rax
    mov rax, qword ptr [rbx + RS_N]
    mov rcx, qword ptr [rbx + RS_ROWS]
    mov qword ptr [rcx + rax * 8], r12
    inc rax
    mov qword ptr [rbx + RS_N], rax
    mov rax, r12
    pop r13
    pop r12
    pop rbx
    ret

# --------------------------------------------------------------------------
#  Numbers ↔ text
# --------------------------------------------------------------------------

# (ptr, len) _sql_int_text(int) — decimal, in the arena
# rbx n, r12 buffer
FN _sql_int_text
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov edi, 24
    call _sql_alloc
    mov r12, rax
    lea rcx, [rax + 24]             # write backwards
    mov rax, rbx
    test rax, rax
    jns 0f
    neg rax                         # |n| (INT64_MIN stays, read unsigned)
0:  mov r8d, 10
1:  xor edx, edx
    div r8
    add dl, 48
    dec rcx
    mov byte ptr [rcx], dl
    test rax, rax
    jnz 1b
    test rbx, rbx
    jns 2f
    dec rcx
    mov byte ptr [rcx], 45
2:  mov rax, rcx
    lea rdx, [r12 + 24]
    sub rdx, rcx
    add rsp, 8
    pop r12
    pop rbx
    ret

# (ptr, len) _sql_flt_text(bits) — SQLite's "%!.15g": 15 significant
# digits, trailing zeros dropped but at least one digit after the point,
# exponent (two digits at least) when exp < -4 or exp >= 15; 0 → "0.0",
# ±Inf → "Inf" / "-Inf".
# rbx bits, r12 digits, r13 nd, r14 decpt, r15 out; rdi write pointer,
# r8 exponent (x24 / x25 of arm: no call in between but _mem_copy)
FN _sql_flt_text
    ENTER
    mov rbx, rdi
    mov rax, rdi
    shr rax, 52
    and eax, 0x7ff
    cmp eax, 0x7ff
    jne 1f
    LA rax, l_inf
    mov edx, 3
    test rbx, rbx
    jns 99f
    LA rax, l_ninf
    mov edx, 4
    jmp 99f
1:  mov rax, rbx
    add rax, rax
    jnz 2f
    LA rax, l_zero
    mov edx, 3
    jmp 99f
2:  mov rdi, rbx
    mov esi, 2
    mov edx, 15
    call _flt_dtoa                  # (digits, nd, decpt)
    mov r12, rax
    mov r13, rdx
    mov r14, rcx
    mov edi, 48
    call _sql_alloc
    mov r15, rax                    # out
    mov rdi, rax                    # write pointer
    test rbx, rbx
    jns 3f
    mov byte ptr [rdi], 45
    inc rdi
3:  lea r8, [r14 - 1]               # exponent
    cmp r8, -4
    jl 20f
    cmp r8, 15
    jge 20f
    # fixed notation
    test r14, r14
    jg 10f
    mov byte ptr [rdi], 48          # 0.000ddd
    mov byte ptr [rdi + 1], 46
    add rdi, 2
    mov rcx, r14
    neg rcx
4:  test rcx, rcx
    jz 5f
    mov byte ptr [rdi], 48
    inc rdi
    dec rcx
    jmp 4b
5:  mov rsi, r12
    mov rdx, r13
    call _mem_copy
    mov rdi, rax
    jmp 30f
10: xor ecx, ecx                    # integer part: decpt digits
11: cmp rcx, r14
    jae 13f
    mov al, 48
    cmp rcx, r13
    jae 12f
    mov al, byte ptr [r12 + rcx]
12: mov byte ptr [rdi], al
    inc rdi
    inc rcx
    jmp 11b
13: mov byte ptr [rdi], 46
    inc rdi
    cmp r13, r14
    jg 14f
    mov byte ptr [rdi], 48
    inc rdi
    jmp 30f
14: cmp rcx, r13
    jae 30f
    mov al, byte ptr [r12 + rcx]
    mov byte ptr [rdi], al
    inc rdi
    inc rcx
    jmp 14b
20: mov al, byte ptr [r12]          # d.ddde±XX
    mov byte ptr [rdi], al
    mov byte ptr [rdi + 1], 46
    add rdi, 2
    cmp r13, 1
    ja 21f
    mov byte ptr [rdi], 48
    inc rdi
    jmp 23f
21: mov ecx, 1
22: cmp rcx, r13
    jae 23f
    mov al, byte ptr [r12 + rcx]
    mov byte ptr [rdi], al
    inc rdi
    inc rcx
    jmp 22b
23: mov byte ptr [rdi], 101
    inc rdi
    mov al, 43
    test r8, r8
    jge 24f
    mov al, 45
    neg r8
24: mov byte ptr [rdi], al
    inc rdi
    cmp r8, 100
    jb 25f
    mov rax, r8
    xor edx, edx
    mov ecx, 100
    div rcx
    add al, 48
    mov byte ptr [rdi], al
    inc rdi
    mov r8, rdx
25: mov rax, r8
    xor edx, edx
    mov ecx, 10
    div rcx
    add al, 48
    mov byte ptr [rdi], al
    add dl, 48
    mov byte ptr [rdi + 1], dl
    add rdi, 2
30: mov rax, r15
    mov rdx, rdi
    sub rdx, r15
99: LEAVE

# (t,a,b) _sql_to_text(t,a,b) — NULL stays NULL; TEXT stays (with its
# subtype: V_JSON passes through unchanged)
FN _sql_to_text
    cmp rdi, V_INT
    je 1f
    cmp rdi, V_FLOAT
    je 2f
    mov rax, rdi
    cmp rdi, V_BLOB
    jne 9f
    mov eax, V_STR
9:  mov rcx, rdx
    mov rdx, rsi
    ret
1:  sub rsp, 8
    mov rdi, rsi
    call _sql_int_text
    jmp 3f
2:  sub rsp, 8
    mov rdi, rsi
    call _sql_flt_text
3:  add rsp, 8
    mov rcx, rdx
    mov rdx, rax
    mov eax, V_STR
    ret

# --------------------------------------------------------------------------
#  sql_numscan(ptr, len, out) — SQLite's number syntax at the start of a
#  text: [ws][+-]digits[.digits][(e|E)[+-]digits], or [ws][+-].digits...
#  out (NS_*): kind 0 = none, 1 = integer syntax, 2 = real syntax; plen =
#  bytes of the number (from the start of the text); whole = only white
#  space follows; ival = the integer part (saturating, ovf set when it did
#  not fit); start = offset of the sign / first digit.
# --------------------------------------------------------------------------
.equ NS_KIND, 0
.equ NS_PLEN, 8
.equ NS_WHOLE, 16
.equ NS_IVAL, 24
.equ NS_OVF, 32
.equ NS_START, 40
.equ NS_SIZE, 48

# leaf (saves rbx, r12, r13). rdi ptr, rsi len, rdx out; rcx i (x3),
# r8 negative (x4), r9 digits (x5), r10 value (x6), r11 overflow (x7),
# rbx kind (x8), eax char (w9), r12 (x10), r13 (x11)
sql_numscan:
    push rbx
    push r12
    push r13
    xor ecx, ecx                    # i
1:  cmp rcx, rsi                    # leading white space
    jae 2f
    movzx eax, byte ptr [rdi + rcx]
    lea r12d, [rax - 9]
    cmp r12d, 4
    jbe 11f
    cmp eax, 32
    jne 2f
11: inc rcx
    jmp 1b
2:  mov qword ptr [rdx + NS_START], rcx
    xor r8d, r8d                    # negative
    cmp rcx, rsi
    jae 3f
    movzx eax, byte ptr [rdi + rcx]
    cmp eax, 45
    jne 21f
    mov r8d, 1
    inc rcx
    jmp 3f
21: cmp eax, 43
    jne 3f
    inc rcx
3:  xor r9d, r9d                    # digits
    xor r10d, r10d                  # value (unsigned)
    xor r11d, r11d                  # overflow
4:  cmp rcx, rsi
    jae 5f
    movzx eax, byte ptr [rdi + rcx]
    sub eax, 48
    cmp eax, 9
    ja 5f
    inc r9
    inc rcx
    test r11, r11
    jnz 4b
    mov r12, 0x1999999999999999     # value * 10 overflows above this
    cmp r10, r12
    ja 41f
    lea r12, [r10 + r10 * 4]
    add r12, r12
    add r12, rax
    jc 41f
    mov r10, r12
    jmp 4b
41: mov r11d, 1
    jmp 4b
5:  xor ebx, ebx                    # kind
    test r9, r9
    jz 51f
    mov ebx, 1
51: cmp rcx, rsi                    # fraction
    jae 6f
    cmp byte ptr [rdi + rcx], 46
    jne 6f
    lea r12, [rcx + 1]
    xor r13d, r13d
52: cmp r12, rsi
    jae 53f
    movzx eax, byte ptr [rdi + r12]
    sub eax, 48
    cmp eax, 9
    ja 53f
    inc r12
    inc r13
    jmp 52b
53: mov rax, r9
    or rax, r13
    jz 6f                           # "." alone is not a number
    mov rcx, r12
    mov ebx, 2
6:  test rbx, rbx                   # exponent
    jz 7f
    cmp rcx, rsi
    jae 7f
    movzx eax, byte ptr [rdi + rcx]
    or eax, 0x20
    cmp eax, 101
    jne 7f
    lea r12, [rcx + 1]
    cmp r12, rsi
    jae 7f
    movzx eax, byte ptr [rdi + r12]
    cmp eax, 43
    je 61f
    cmp eax, 45
    jne 62f
61: inc r12
62: cmp r12, rsi
    jae 7f
    movzx eax, byte ptr [rdi + r12]
    sub eax, 48
    cmp eax, 9
    ja 7f
63: inc r12
    cmp r12, rsi
    jae 64f
    movzx eax, byte ptr [rdi + r12]
    sub eax, 48
    cmp eax, 9
    jbe 63b
64: mov rcx, r12
    mov ebx, 2
7:  mov qword ptr [rdx + NS_KIND], rbx
    test rbx, rbx
    jnz 71f
    xor ecx, ecx
71: mov qword ptr [rdx + NS_PLEN], rcx
    # integer value: saturate
    mov r12, 0x7fffffffffffffff
    test r8, r8
    jz 72f
    inc r12                         # 2^63 allowed when negative
72: cmp r10, r12
    jbe 73f
    mov r11d, 1
    mov r10, r12
73: mov qword ptr [rdx + NS_OVF], r11
    test r8, r8
    jz 74f
    neg r10
74: mov qword ptr [rdx + NS_IVAL], r10
    xor r13d, r13d                  # whole: only white space left
    test rbx, rbx
    jz 76f
75: cmp rcx, rsi
    jae 77f
    movzx eax, byte ptr [rdi + rcx]
    lea r12d, [rax - 9]
    cmp r12d, 4
    jbe 751f
    cmp eax, 32
    jne 76f
751: inc rcx
    jmp 75b
77: mov r13d, 1
76: mov qword ptr [rdx + NS_WHOLE], r13
    pop r13
    pop r12
    pop rbx
    ret

# bits ns_real(ptr, ns*) — the double of the scanned number (kind > 0)
ns_real:
    mov rax, qword ptr [rsi + NS_START]
    mov rcx, qword ptr [rsi + NS_PLEN]
    add rdi, rax
    sub rcx, rax
    mov rsi, rcx
    jmp _flt_strtod

# (ok, int) real_exact_int(bits) — leaf, rax ok, rdx int; the double is an
# integer that SQLite would store as one: integral, |r| < 1e17, not -0.0.
# (cvttsd2si's out-of-range INT64_MIN converts back to a different double
# unless the input is -2^63, which the range check rejects — as arm's
# saturated values are.)
real_exact_int:
    mov rax, rdi
    shr rax, 52
    and eax, 0x7ff
    cmp eax, 0x7ff
    je 9f
    movq xmm0, rdi
    cvttsd2si rdx, xmm0
    cvtsi2sd xmm1, rdx
    movq rax, xmm1
    cmp rax, rdi                    # bitwise: -0.0 fails
    jne 9f
    mov rax, 0x016345785D8A0000     # 1e17
    cmp rdx, rax
    jge 9f
    neg rax
    cmp rdx, rax
    jle 9f
    mov eax, 1
    ret
9:  xor eax, eax
    ret

# int _sql_int(t,a,b) — sqlite3_value_int64
FN _sql_int
    sub rsp, 56                     # NS at [rsp]
    cmp rdi, V_INT
    je 1f
    cmp rdi, V_BOOL
    je 1f
    cmp rdi, V_FLOAT
    je 2f
    cmp rdi, V_STR
    je 3f
    cmp rdi, V_BLOB
    je 3f
    xor eax, eax
    jmp 9f
1:  mov rax, rsi
    jmp 9f
2:  mov rdi, rsi
    call flt_to_i64_sat
    jmp 9f
3:  mov rdi, rsi
    mov rsi, rdx
    mov rdx, rsp
    call sql_numscan
    mov rax, qword ptr [rsp + NS_IVAL]
9:  add rsp, 56
    ret

# int flt_to_i64_sat(bits) — leaf; truncation, saturating (as arm's
# fcvtzs), NaN → 0
flt_to_i64_sat:
    movq xmm0, rdi
    cvttsd2si rax, xmm0
    cmp rax, 1                      # overflows only for INT64_MIN
    jno 1f
    ucomisd xmm0, xmm0
    jp 2f
    mov rax, rdi
    sar rax, 63
    not rax
    btc rax, 63                     # +: INT64_MAX, -: INT64_MIN
1:  ret
2:  xor eax, eax
    ret

# bits _sql_real(t,a,b) — sqlite3_value_double
# rbx text pointer (x19)
FN _sql_real
    push rbx
    sub rsp, 48                     # NS at [rsp]
    cmp rdi, V_INT
    je 1f
    cmp rdi, V_BOOL
    je 1f
    cmp rdi, V_FLOAT
    je 2f
    cmp rdi, V_STR
    je 3f
    cmp rdi, V_BLOB
    je 3f
    xor eax, eax
    jmp 9f
1:  cvtsi2sd xmm0, rsi
    movq rax, xmm0
    jmp 9f
2:  mov rax, rsi
    jmp 9f
3:  mov rbx, rsi
    mov rdi, rsi
    mov rsi, rdx
    mov rdx, rsp
    call sql_numscan
    xor eax, eax
    cmp qword ptr [rsp + NS_KIND], 0
    je 9f
    mov rdi, rbx
    mov rsi, rsp
    call ns_real
9:  add rsp, 48
    pop rbx
    ret

# (t,a,b) _sql_num(t,a,b) — arithmetic operand: NULL stays, numbers stay,
# TEXT/BLOB → the numeric prefix (INT when it is an integer that fits)
# rbx text pointer (x19)
FN _sql_num
    push rbx
    sub rsp, 48                     # NS at [rsp]
    cmp rdi, V_STR
    je 3f
    cmp rdi, V_BLOB
    je 3f
    mov rax, rdi
    mov rcx, rdx
    mov rdx, rsi
    cmp rax, V_BOOL
    jne 9f
    mov eax, V_INT
    jmp 9f
3:  mov rbx, rsi
    mov rdi, rsi
    mov rsi, rdx
    mov rdx, rsp
    call sql_numscan
    mov rax, qword ptr [rsp + NS_KIND]
    test rax, rax
    jz 4f
    cmp rax, 1
    jne 5f
    cmp qword ptr [rsp + NS_OVF], 0
    jne 5f
    mov eax, V_INT
    mov rdx, qword ptr [rsp + NS_IVAL]
    xor ecx, ecx
    jmp 9f
4:  mov eax, V_INT
    xor edx, edx
    xor ecx, ecx
    jmp 9f
5:  mov rdi, rbx
    mov rsi, rsp
    call ns_real
    mov rdx, rax
    mov eax, V_FLOAT
    xor ecx, ecx
9:  add rsp, 48
    pop rbx
    ret

# (t,a,b) num_to_numeric(t,a,b, whole_only) — TEXT/BLOB → INT / REAL (the
# REAL becomes INT when exact); when whole_only and the text is not wholly
# numeric, the value is returned unchanged. FLOAT → INT when exact.
# rbx t, r12 a, r13 b, r14 whole_only (x19..x22)
num_to_numeric:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 56                     # NS at [rsp]
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    cmp rdi, V_FLOAT
    je 6f
    cmp rdi, V_STR
    je 3f
    cmp rdi, V_BLOB
    jne 8f
3:  mov rdi, rsi
    mov rsi, rdx
    mov rdx, rsp
    call sql_numscan
    mov rax, qword ptr [rsp + NS_KIND]
    test r14, r14
    jz 31f
    cmp qword ptr [rsp + NS_WHOLE], 0
    je 8f
31: test rax, rax
    jz 4f
    cmp rax, 1
    jne 5f
    cmp qword ptr [rsp + NS_OVF], 0
    jne 5f
    mov eax, V_INT
    mov rdx, qword ptr [rsp + NS_IVAL]
    xor ecx, ecx
    jmp 9f
4:  mov eax, V_INT
    xor edx, edx
    xor ecx, ecx
    jmp 9f
5:  mov rdi, r12
    mov rsi, rsp
    call ns_real
    mov r12, rax
6:  mov rdi, r12
    call real_exact_int             # rdx = the int
    xor ecx, ecx
    test rax, rax
    jz 7f
    mov eax, V_INT
    jmp 9f
7:  mov eax, V_FLOAT
    mov rdx, r12
    jmp 9f
8:  mov rax, rbx
    mov rdx, r12
    mov rcx, r13
9:  add rsp, 56
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

# (t,a,b) _sql_cast(t,a,b, aff) — CAST(x AS type)
FN _sql_cast
    sub rsp, 8
    mov r8, rcx                     # aff
    cmp rdi, V_NULL
    je 9f
    cmp rdi, V_BOOL
    jne 1f
    mov edi, V_INT
1:  cmp r8, AFF_TEXT
    je 10f
    cmp r8, AFF_BLOB
    je 20f
    cmp r8, AFF_INTEGER
    je 30f
    cmp r8, AFF_REAL
    je 40f
    cmp r8, AFF_NUMERIC
    jne 9f
    cmp rdi, V_INT
    je 9f
    xor ecx, ecx
    call num_to_numeric
    jmp 99f
10: call _sql_to_text
    jmp 99f
20: cmp rdi, V_STR
    je 21f
    cmp rdi, V_BLOB
    je 9f
    call _sql_to_text
    mov eax, V_BLOB
    jmp 99f
21: mov eax, V_BLOB
    mov rcx, rdx
    mov rdx, rsi
    jmp 99f
30: call _sql_int
    mov rdx, rax
    mov eax, V_INT
    xor ecx, ecx
    jmp 99f
40: call _sql_real
    mov rdx, rax
    mov eax, V_FLOAT
    xor ecx, ecx
    jmp 99f
9:  mov rax, rdi
    mov rcx, rdx
    mov rdx, rsi
99: add rsp, 8
    ret

# (t,a,b) _sql_affinity(t,a,b, aff) — column affinity (lossless only)
FN _sql_affinity
    sub rsp, 8
    mov r8, rcx                     # aff
    cmp r8, AFF_TEXT
    je 10f
    cmp r8, AFF_NUMERIC
    jb 9f
    cmp r8, AFF_REAL
    ja 9f
    je 40f
    cmp rdi, V_STR                  # NUMERIC / INTEGER
    jne 9f
    mov ecx, 1
    call num_to_numeric
    jmp 99f
10: cmp rdi, V_INT
    je 11f
    cmp rdi, V_FLOAT
    jne 9f
11: call _sql_to_text
    jmp 99f
40: cmp rdi, V_INT                  # REAL
    je 41f
    cmp rdi, V_STR
    jne 9f
    mov ecx, 1
    call num_to_numeric
    cmp rax, V_INT
    jne 99f
    mov rsi, rdx
41: cvtsi2sd xmm0, rsi
    movq rdx, xmm0
    mov eax, V_FLOAT
    xor ecx, ecx
    jmp 99f
9:  mov rax, rdi
    mov rcx, rdx
    mov rdx, rsi
99: add rsp, 8
    ret

# 1/0/-1 _sql_is_true(t,a,b) — NULL → -1
FN _sql_is_true
    cmp rdi, V_NULL
    je 8f
    cmp rdi, V_UNDEF
    je 8f
    cmp rdi, V_INT
    je 1f
    cmp rdi, V_BOOL
    je 1f
    cmp rdi, V_FLOAT
    je 2f
    sub rsp, 8
    call _sql_real
    add rsp, 8
    mov rsi, rax
2:  movq xmm0, rsi
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1              # arm fcmp + cset ne: NaN is true
    setne al
    setp cl
    or al, cl
    movzx eax, al
    ret
1:  xor eax, eax
    test rsi, rsi
    setne al
    ret
8:  mov rax, -1
    ret

# --------------------------------------------------------------------------
#  LIKE and GLOB (SQLite's patternCompare)
# --------------------------------------------------------------------------
# pattern info (PI_*), caller memory
.equ PI_ALL, 0                      # '%' / '*'
.equ PI_ONE, 8                      # '_' / '?'
.equ PI_OTHER, 16                   # escape char / '[' ; -1 = none
.equ PI_NOCASE, 24
.equ PI_SIZE, 32

# (cp, next) utf8_read(p, end) — leaf; one code point (lenient), p < end.
# rax cp (zero-extended), rdx next; clobbers rax, rcx, rdx, rdi, r8 only
utf8_read:
    movzx eax, byte ptr [rdi]
    inc rdi
    cmp eax, 0xc0
    jb 9f
    mov ecx, 0x1f                   # payload mask of the lead byte
    cmp eax, 0xe0
    jb 1f
    mov ecx, 0x0f
    cmp eax, 0xf0
    jb 1f
    mov ecx, 0x07
1:  and eax, ecx
2:  cmp rdi, rsi
    jae 9f
    movzx ecx, byte ptr [rdi]
    mov r8d, ecx
    and r8d, 0xc0
    cmp r8d, 0x80
    jne 9f
    inc rdi
    and ecx, 0x3f
    shl eax, 6
    or eax, ecx
    jmp 2b
9:  mov rdx, rdi
    ret

# int pat_cmp(pat, pend, str, send, pi*) — 0 match, 1 no match,
# 2 no match and no later wildcard can match either
# rbx pat, r12 pat end, r13 str, r14 str end, r15 info;
# locals: x24 c, x25 temp / string char, x26 folded c / seen / escaped,
# x27 invert, x28 prior_c (all zero-extended code points or flags)
.equ PC_X24, 0
.equ PC_X25, 8
.equ PC_X26, 16
.equ PC_X27, 24
.equ PC_X28, 32
pat_cmp:
    ENTER 48
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
10: cmp rbx, r12
    jae 90f
    mov rdi, rbx
    mov rsi, r12
    call utf8_read
    mov rbx, rdx
    mov qword ptr [rsp + PC_X24], rax   # c
    cmp rax, qword ptr [r15 + PI_ALL]
    jne 30f
    # a run of matchAll / matchOne
11: cmp rbx, r12
    jae 12f
    mov rdi, rbx
    mov rsi, r12
    call utf8_read
    mov qword ptr [rsp + PC_X24], rax
    mov qword ptr [rsp + PC_X25], rdx
    cmp rax, qword ptr [r15 + PI_ALL]
    je 13f
    cmp rax, qword ptr [r15 + PI_ONE]
    jne 15f
    cmp r13, r14                    # matchOne needs a character
    jae 92f
    mov rdi, r13
    mov rsi, r14
    call utf8_read
    mov r13, rdx
13: mov rbx, qword ptr [rsp + PC_X25]
    jmp 11b
12: xor eax, eax                    # trailing matchAll: match
    jmp 99f
15: mov rbx, qword ptr [rsp + PC_X25]   # c is the next pattern char
    mov rax, qword ptr [rsp + PC_X24]
    cmp rax, qword ptr [r15 + PI_OTHER]
    jne 17f
    cmp qword ptr [r15 + PI_ALL], 42    # GLOB '[': try at every position
    jne 16f
    dec rbx                         # back onto '['
14: cmp r13, r14
    jae 92f
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    mov rcx, r14
    mov r8, r15
    call pat_cmp
    cmp rax, 1
    jne 99f
    mov rdi, r13
    mov rsi, r14
    call utf8_read
    mov r13, rdx
    jmp 14b
16: cmp rbx, r12                    # LIKE escape: the literal next
    jae 92f
    mov rdi, rbx
    mov rsi, r12
    call utf8_read
    mov rbx, rdx
    mov qword ptr [rsp + PC_X24], rax
17: # try every position where c matches
    mov rax, qword ptr [rsp + PC_X24]
    cmp qword ptr [r15 + PI_NOCASE], 0
    je 171f
    cmp eax, 0x80
    jae 171f
    lea ecx, [rax - 65]
    cmp ecx, 25
    ja 171f
    add eax, 32
171: mov qword ptr [rsp + PC_X26], rax  # c folded
18: cmp r13, r14
    jae 92f
    mov rdi, r13
    mov rsi, r14
    call utf8_read
    mov r13, rdx
    cmp qword ptr [r15 + PI_NOCASE], 0
    je 19f
    cmp eax, 0x80
    jae 19f
    lea ecx, [rax - 65]
    cmp ecx, 25
    ja 19f
    add eax, 32
19: cmp eax, dword ptr [rsp + PC_X26]
    jne 18b
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    mov rcx, r14
    mov r8, r15
    call pat_cmp
    cmp rax, 1
    jne 99f
    jmp 18b
30: mov rax, qword ptr [rsp + PC_X24]   # escape / set
    cmp rax, qword ptr [r15 + PI_OTHER]
    jne 50f
    cmp qword ptr [r15 + PI_ALL], 42
    je 40f
    cmp rbx, r12                    # LIKE escape
    jae 91f
    mov rdi, rbx
    mov rsi, r12
    call utf8_read
    mov rbx, rdx
    mov qword ptr [rsp + PC_X24], rax
    mov qword ptr [rsp + PC_X26], 1     # escaped: '_' is literal
    jmp 53f                         # compare literally
40: cmp r13, r14                    # GLOB [set]
    jae 91f
    mov rdi, r13
    mov rsi, r14
    call utf8_read
    mov r13, rdx
    mov qword ptr [rsp + PC_X25], rax   # c (from the string)
    mov qword ptr [rsp + PC_X26], 0     # seen
    mov qword ptr [rsp + PC_X27], 0     # invert
    mov qword ptr [rsp + PC_X28], 0     # prior_c
    cmp rbx, r12
    jae 91f
    mov rdi, rbx
    mov rsi, r12
    call utf8_read
    mov rbx, rdx
    mov qword ptr [rsp + PC_X24], rax   # c2
    cmp eax, 94                     # '^'
    jne 41f
    mov qword ptr [rsp + PC_X27], 1
    cmp rbx, r12
    jae 91f
    mov rdi, rbx
    mov rsi, r12
    call utf8_read
    mov rbx, rdx
    mov qword ptr [rsp + PC_X24], rax
41: cmp qword ptr [rsp + PC_X24], 93    # ']' first is literal
    jne 43f
    xor ecx, ecx
    cmp qword ptr [rsp + PC_X25], 93
    sete cl
    mov qword ptr [rsp + PC_X26], rcx
    mov qword ptr [rsp + PC_X24], 0
    cmp rbx, r12
    jae 45f
    mov rdi, rbx
    mov rsi, r12
    call utf8_read
    mov rbx, rdx
    mov qword ptr [rsp + PC_X24], rax
43: mov rax, qword ptr [rsp + PC_X24]
    test eax, eax
    jz 45f
    cmp eax, 93
    je 46f
    cmp eax, 45                     # '-' range
    jne 44f
    cmp rbx, r12
    jae 44f
    cmp byte ptr [rbx], 93
    je 44f
    cmp qword ptr [rsp + PC_X28], 0
    je 44f
    mov rdi, rbx
    mov rsi, r12
    call utf8_read
    mov rbx, rdx
    mov rcx, qword ptr [rsp + PC_X25]
    cmp ecx, dword ptr [rsp + PC_X28]
    jb 431f
    cmp ecx, eax
    ja 431f
    mov qword ptr [rsp + PC_X26], 1
431: mov qword ptr [rsp + PC_X28], 0
    jmp 47f
44: mov rax, qword ptr [rsp + PC_X24]
    cmp eax, dword ptr [rsp + PC_X25]
    jne 441f
    mov qword ptr [rsp + PC_X26], 1
441: mov qword ptr [rsp + PC_X28], rax
47: mov qword ptr [rsp + PC_X24], 0
    cmp rbx, r12
    jae 45f
    mov rdi, rbx
    mov rsi, r12
    call utf8_read
    mov rbx, rdx
    mov qword ptr [rsp + PC_X24], rax
    jmp 43b
45: jmp 91f                         # no closing ']'
46: mov rax, qword ptr [rsp + PC_X26]
    xor rax, qword ptr [rsp + PC_X27]
    jz 91f
    jmp 10b
50: mov qword ptr [rsp + PC_X26], 0     # a plain character, or matchOne
53: cmp r13, r14
    jae 91f
    mov rdi, r13
    mov rsi, r14
    call utf8_read
    mov r13, rdx                    # eax = the string's char (x25)
    mov rcx, qword ptr [rsp + PC_X24]
    cmp ecx, eax
    je 10b
    cmp qword ptr [r15 + PI_NOCASE], 0
    je 52f
    cmp ecx, 0x80
    jae 52f
    cmp eax, 0x80
    jae 52f
    or ecx, 0x20
    or eax, 0x20
    cmp ecx, eax
    jne 52f
    sub ecx, 97
    cmp ecx, 25
    jbe 10b
52: cmp qword ptr [rsp + PC_X26], 0
    jne 91f
    mov rax, qword ptr [rsp + PC_X24]
    cmp rax, qword ptr [r15 + PI_ONE]
    jne 91f
    jmp 10b
90: xor eax, eax
    cmp r13, r14
    setb al                         # leftover string: no match
    jmp 99f
91: mov eax, 1
    jmp 99f
92: mov eax, 2
99: LEAVE

# (t,a,b) like_common(argv, argc, ctx, glob)
# rbx argv, r12 argc, r13 ctx, r14 glob, r15 pattern / escape pointer;
# [rsp] PI, [rsp + PI_SIZE] its length (x24)
like_common:
    ENTER PI_SIZE + 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov qword ptr [rsp + PI_ALL], 37
    mov qword ptr [rsp + PI_ONE], 95
    mov qword ptr [rsp + PI_OTHER], -1
    mov qword ptr [rsp + PI_NOCASE], 1
    test r14, r14
    jz 1f
    mov qword ptr [rsp + PI_ALL], 42
    mov qword ptr [rsp + PI_ONE], 63
    mov qword ptr [rsp + PI_OTHER], 91
    mov qword ptr [rsp + PI_NOCASE], 0
1:  cmp qword ptr [rbx], 0          # NULL anywhere → NULL
    je 80f
    cmp qword ptr [rbx + SLOT_SIZE], 0
    je 80f
    cmp r12, 3
    jb 2f
    mov rdi, qword ptr [rbx + 2 * SLOT_SIZE]
    test rdi, rdi
    jz 80f
    mov rsi, qword ptr [rbx + 2 * SLOT_SIZE + 8]
    mov rdx, qword ptr [rbx + 2 * SLOT_SIZE + 16]
    call _sql_to_text
    mov r15, rdx
    mov qword ptr [rsp + PI_SIZE], rcx
    test rcx, rcx
    jz 85f                          # exactly one character
    mov rdi, r15
    lea rsi, [r15 + rcx]
    call utf8_read
    mov rcx, qword ptr [rsp + PI_SIZE]
    add rcx, r15
    cmp rdx, rcx
    jne 85f
    mov eax, eax
    mov qword ptr [rsp + PI_OTHER], rax
2:  mov rdi, qword ptr [rbx]        # pattern
    mov rsi, qword ptr [rbx + 8]
    mov rdx, qword ptr [rbx + 16]
    call _sql_to_text
    mov r15, rdx
    mov qword ptr [rsp + PI_SIZE], rcx
    mov rdi, qword ptr [rbx + SLOT_SIZE]    # string
    mov rsi, qword ptr [rbx + SLOT_SIZE + 8]
    mov rdx, qword ptr [rbx + SLOT_SIZE + 16]
    call _sql_to_text
    add rcx, rdx                    # str end
    mov rdi, r15
    mov rsi, r15
    add rsi, qword ptr [rsp + PI_SIZE]
    mov r8, rsp
    call pat_cmp                    # rdx = str, rcx = str end
    xor edx, edx
    test rax, rax
    sete dl
    mov eax, V_INT
    xor ecx, ecx
    jmp 99f
80: mov eax, V_NULL
    xor edx, edx
    xor ecx, ecx
    jmp 99f
85: mov rdi, r13
    LA rsi, l_esc1
    call _sql_error
    jmp 80b
99: LEAVE

# (t,a,b) _sqlf_like(argv, argc, ctx) — like(pattern, string [, escape])
FN _sqlf_like
    xor ecx, ecx
    jmp like_common

# (t,a,b) _sqlf_glob(argv, argc, ctx) — glob(pattern, string)
FN _sqlf_glob
    mov ecx, 1
    jmp like_common
