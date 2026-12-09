# ============================================================================
#  json_decode() — a JSON reader producing engine values (ENGINE.md, Values).
#  Used by the translator (lang/<locale>.json) and the json_decode() helper.
#
#  Objects become PHP arrays (assoc) or stdClass (ARRF_OBJECT); integers are
#  V_INT. There are no floats: a fraction, an exponent or an integer beyond
#  int64 sets the engine error and the result is null. Malformed JSON (PHP's
#  syntax errors, control characters in strings, unpaired UTF-16 surrogates,
#  nesting deeper than 512) gives null. Strings are not UTF-8 validated.
# ============================================================================
.include "laravel.inc"

.equ JD_POS,   0
.equ JD_END,   8
.equ JD_ASSOC, 16
.equ JD_ERR,   24
.equ JD_MAX_DEPTH, 512
BSS _jd_st, 32, 3

# (t,a,b) _json_decode(ptr, len, assoc)
FN _json_decode
    ENTER
    LA rbx, _jd_st
    mov qword ptr [rbx + JD_POS], rdi
    add rsi, rdi
    mov qword ptr [rbx + JD_END], rsi
    mov qword ptr [rbx + JD_ASSOC], rdx
    mov qword ptr [rbx + JD_ERR], 0
    xor edi, edi
    call _jd_value
    mov r12, rax
    mov r13, rdx
    mov r14, rcx
    call _jd_ws
    cmp qword ptr [rbx + JD_ERR], 0
    jne 8f
    mov rax, qword ptr [rbx + JD_POS]
    cmp rax, qword ptr [rbx + JD_END]
    jne 8f                          # trailing input
    mov rax, r12
    mov rdx, r13
    mov rcx, r14
    LEAVE
8:  mov eax, V_NULL
    xor edx, edx
    xor ecx, ecx
    LEAVE

# void _jd_ws() — skip JSON whitespace (leaf; clobbers rax, r8-r10)
_jd_ws:
    LA r8, _jd_st
    mov r9, qword ptr [r8 + JD_POS]
    mov r10, qword ptr [r8 + JD_END]
1:  cmp r9, r10
    jae 2f
    movzx eax, byte ptr [r9]
    cmp eax, 32
    je 3f
    cmp eax, 9
    je 3f
    cmp eax, 10
    je 3f
    cmp eax, 13
    jne 2f
3:  inc r9
    jmp 1b
2:  mov qword ptr [r8 + JD_POS], r9
    ret

# (t,a,b) _jd_fail() — record a syntax error, return null (leaf)
_jd_fail:
    LA r8, _jd_st
    mov qword ptr [r8 + JD_ERR], 1
    mov eax, V_NULL
    xor edx, edx
    xor ecx, ecx
    ret

# (t,a,b) _jd_value(depth) — one value at the cursor (after whitespace)
#   rbx depth, r12 state, r13 cursor, r14 end, r15 array / negative flag
#   [rsp] key ptr, [rsp+8] key len, [rsp+16..32] value (t, a, b)
_jd_value:
    ENTER 48
    mov rbx, rdi
    call _jd_ws
    LA r12, _jd_st
    mov r13, qword ptr [r12 + JD_POS]
    mov r14, qword ptr [r12 + JD_END]
    cmp r13, r14
    jae 90f
    mov rcx, r14
    sub rcx, r13                    # bytes left
    movzx eax, byte ptr [r13]
    cmp eax, 123                    # '{'
    je 40f
    cmp eax, 91                     # '['
    je 30f
    cmp eax, 34                     # '"'
    je 20f
    cmp eax, 45                     # '-'
    je 50f
    lea edx, [rax - 48]
    cmp edx, 10
    jb 50f
    # literals
    cmp rcx, 4
    jb 90f
    mov edx, dword ptr [r13]        # little-endian 4 bytes
    cmp edx, 0x65757274             # "true"
    jne 1f
    add r13, 4
    mov qword ptr [r12 + JD_POS], r13
    mov eax, V_BOOL
    mov edx, 1
    jmp 99f
1:  cmp edx, 0x6c6c756e             # "null"
    jne 2f
    add r13, 4
    mov qword ptr [r12 + JD_POS], r13
    mov eax, V_NULL
    xor edx, edx
    jmp 99f
2:  cmp rcx, 5
    jb 90f
    cmp edx, 0x736c6166             # "fals" + 'e'
    jne 90f
    cmp byte ptr [r13 + 4], 101
    jne 90f
    add r13, 5
    mov qword ptr [r12 + JD_POS], r13
    mov eax, V_BOOL
    xor edx, edx
    jmp 99f

20: call _jd_string                 # string
    cmp qword ptr [r12 + JD_ERR], 0
    jne 90f
    mov rcx, rdx
    mov rdx, rax
    mov eax, V_STR
    LEAVE

30: cmp rbx, JD_MAX_DEPTH           # array
    jae 90f
    inc r13
    mov qword ptr [r12 + JD_POS], r13
    mov edi, 4
    call _arr_new
    test rax, rax
    jz 90f
    mov r15, rax
    call _jd_ws
    mov r13, qword ptr [r12 + JD_POS]
    mov r14, qword ptr [r12 + JD_END]
    cmp r13, r14
    jae 90f
    cmp byte ptr [r13], 93          # ']'
    je 38f
31: lea rdi, [rbx + 1]
    call _jd_value
    cmp qword ptr [r12 + JD_ERR], 0
    jne 90f
    mov qword ptr [rsp + 16], rax
    mov qword ptr [rsp + 24], rdx
    mov qword ptr [rsp + 32], rcx
    mov rdi, r15
    call _arr_push
    test rax, rax
    jz 90f
    mov rdx, qword ptr [rsp + 16]
    mov qword ptr [rax + SLOT_T], rdx
    mov rdx, qword ptr [rsp + 24]
    mov qword ptr [rax + SLOT_A], rdx
    mov rdx, qword ptr [rsp + 32]
    mov qword ptr [rax + SLOT_B], rdx
    call _jd_ws
    mov r13, qword ptr [r12 + JD_POS]
    mov r14, qword ptr [r12 + JD_END]
    cmp r13, r14
    jae 90f
    movzx eax, byte ptr [r13]
    inc r13
    mov qword ptr [r12 + JD_POS], r13
    cmp eax, 44                     # ','
    je 31b
    cmp eax, 93
    jne 90f
    jmp 39f
38: inc r13
    mov qword ptr [r12 + JD_POS], r13
39: mov eax, V_ARRAY
    mov rdx, r15
    jmp 99f

40: cmp rbx, JD_MAX_DEPTH           # object
    jae 90f
    inc r13
    mov qword ptr [r12 + JD_POS], r13
    mov edi, 4
    call _arr_new
    test rax, rax
    jz 90f
    mov r15, rax
    cmp qword ptr [r12 + JD_ASSOC], 0
    jne 41f
    mov qword ptr [r15 + ARR_FLAGS], ARRF_OBJECT
41: call _jd_ws
    mov r13, qword ptr [r12 + JD_POS]
    mov r14, qword ptr [r12 + JD_END]
    cmp r13, r14
    jae 90f
    cmp byte ptr [r13], 125         # '}'
    je 48f
42: call _jd_ws
    mov r13, qword ptr [r12 + JD_POS]
    mov r14, qword ptr [r12 + JD_END]
    cmp r13, r14
    jae 90f
    cmp byte ptr [r13], 34
    jne 90f
    call _jd_string
    cmp qword ptr [r12 + JD_ERR], 0
    jne 90f
    mov qword ptr [rsp], rax        # key
    mov qword ptr [rsp + 8], rdx
    call _jd_ws
    mov r13, qword ptr [r12 + JD_POS]
    mov r14, qword ptr [r12 + JD_END]
    cmp r13, r14
    jae 90f
    cmp byte ptr [r13], 58          # ':'
    jne 90f
    inc r13
    mov qword ptr [r12 + JD_POS], r13
    lea rdi, [rbx + 1]
    call _jd_value
    cmp qword ptr [r12 + JD_ERR], 0
    jne 90f
    mov qword ptr [rsp + 16], rax
    mov qword ptr [rsp + 24], rdx
    mov qword ptr [rsp + 32], rcx
    mov rdi, r15
    mov esi, V_STR
    mov rdx, qword ptr [rsp]
    mov rcx, qword ptr [rsp + 8]
    call _arr_slot
    test rax, rax
    jz 90f
    mov rdx, qword ptr [rsp + 16]
    mov qword ptr [rax + SLOT_T], rdx
    mov rdx, qword ptr [rsp + 24]
    mov qword ptr [rax + SLOT_A], rdx
    mov rdx, qword ptr [rsp + 32]
    mov qword ptr [rax + SLOT_B], rdx
    call _jd_ws
    mov r13, qword ptr [r12 + JD_POS]
    mov r14, qword ptr [r12 + JD_END]
    cmp r13, r14
    jae 90f
    movzx eax, byte ptr [r13]
    inc r13
    mov qword ptr [r12 + JD_POS], r13
    cmp eax, 44
    je 42b
    cmp eax, 125
    jne 90f
    jmp 39b
48: inc r13
    mov qword ptr [r12 + JD_POS], r13
    jmp 39b

50: xor r15d, r15d                  # number: r15 = negative
    cmp eax, 45
    jne 51f
    mov r15d, 1
    inc r13
51: cmp r13, r14
    jae 90f
    movzx eax, byte ptr [r13]
    sub eax, 48
    cmp eax, 10
    jae 90f
    xor r8d, r8d                    # magnitude
    test eax, eax
    jnz 52f
    inc r13                         # a leading 0 stands alone
    jmp 54f
52: mov r9, 0x0ccccccccccccccc      # > (2^64 - 1) / 10 would overflow
53: cmp r13, r14
    jae 54f
    movzx eax, byte ptr [r13]
    sub eax, 48
    cmp eax, 10
    jae 54f
    cmp r8, r9
    ja 58f
    imul r8, r8, 10
    add r8, rax
    inc r13
    jmp 53b
54: cmp r13, r14                    # a fraction or exponent: a float
    jae 55f
    movzx eax, byte ptr [r13]
    cmp eax, 46
    je 58f
    or eax, 0x20
    cmp eax, 101
    je 58f
55: mov r9, 0x7fffffffffffffff
    add r9, r15                     # 2^63 is allowed when negative
    cmp r8, r9
    ja 58f
    mov qword ptr [r12 + JD_POS], r13
    mov rdx, r8
    test r15, r15
    jz 56f
    neg rdx
56: mov eax, V_INT
    jmp 99f
58: LSTR rdi, "json_decode: floats are not supported"
    call _val_set_error

90: call _jd_fail
    LEAVE
99: xor ecx, ecx
    LEAVE

# (ptr, len) _jd_string() — the string at the cursor ('"'), unescaped;
# sets the error flag on failure
#   rbx state, r12 source, r13 end then code point, r14 closing quote,
#   r15 escapes seen then output cursor; [rsp] output start
_jd_string:
    ENTER 16
    LA rbx, _jd_st
    mov r12, qword ptr [rbx + JD_POS]
    mov r13, qword ptr [rbx + JD_END]
    inc r12                         # contents
    mov r14, r12                    # scan
    xor r15d, r15d                  # escapes seen
1:  cmp r14, r13
    jae 90f
    movzx eax, byte ptr [r14]
    cmp eax, 34
    je 2f
    cmp eax, 32
    jb 90f
    cmp eax, 92
    jne 3f
    mov r15d, 1
    add r14, 2
    jmp 1b
3:  inc r14
    jmp 1b
2:  lea rax, [r14 + 1]
    mov qword ptr [rbx + JD_POS], rax
    test r15, r15
    jnz 10f
    mov rax, r12
    mov rdx, r14
    sub rdx, r12
    LEAVE
    # decode escapes into a buffer no longer than the source
10: mov rdi, r14
    sub rdi, r12
    inc rdi
    call _arena_alloc
    test rax, rax
    jz 90f
    mov qword ptr [rsp], rax        # start
    mov r15, rax                    # out
11: cmp r12, r14
    jae 19f
    movzx eax, byte ptr [r12]
    inc r12
    cmp eax, 92
    je 12f
    mov byte ptr [r15], al
    inc r15
    jmp 11b
12: movzx eax, byte ptr [r12]
    inc r12
    mov ecx, 34
    cmp eax, 34
    je 18f
    mov ecx, 92
    cmp eax, 92
    je 18f
    mov ecx, 47
    cmp eax, 47
    je 18f
    mov ecx, 8
    cmp eax, 98
    je 18f
    mov ecx, 12
    cmp eax, 102
    je 18f
    mov ecx, 10
    cmp eax, 110
    je 18f
    mov ecx, 13
    cmp eax, 114
    je 18f
    mov ecx, 9
    cmp eax, 116
    je 18f
    cmp eax, 117                    # 'u'
    jne 90f
    mov rdi, r12
    mov rsi, r14
    call _jd_hex4
    test rax, rax
    js 90f
    add r12, 4
    mov r13, rax
    lea rcx, [rax - 0xd800]
    cmp rcx, 0x800
    jae 15f                         # not a surrogate
    cmp rcx, 0x400
    jae 90f                         # a lone low surrogate
    mov rcx, r14                    # a high one: "\uDC00".."\uDFFF" must follow
    sub rcx, r12
    cmp rcx, 6
    jl 90f
    cmp byte ptr [r12], 92
    jne 90f
    cmp byte ptr [r12 + 1], 117
    jne 90f
    lea rdi, [r12 + 2]
    mov rsi, r14
    call _jd_hex4
    test rax, rax
    js 90f
    sub rax, 0xdc00
    cmp rax, 0x400
    jae 90f
    add r12, 6
    sub r13, 0xd800
    shl r13, 10
    add r13, rax
    add r13, 0x10000
15: mov rax, r13                    # UTF-8
    cmp rax, 0x80
    jae 16f
    mov byte ptr [r15], al
    inc r15
    jmp 11b
16: cmp rax, 0x800
    jae 17f
    mov rcx, rax
    shr rcx, 6
    or ecx, 0xc0
    mov byte ptr [r15], cl
    inc r15
    jmp 175f
17: cmp rax, 0x10000
    jae 171f
    mov rcx, rax
    shr rcx, 12
    or ecx, 0xe0
    mov byte ptr [r15], cl
    inc r15
    jmp 174f
171: mov rcx, rax
    shr rcx, 18
    or ecx, 0xf0
    mov byte ptr [r15], cl
    inc r15
    mov rcx, rax
    shr rcx, 12
    and ecx, 0x3f
    or ecx, 0x80
    mov byte ptr [r15], cl
    inc r15
174: mov rcx, rax
    shr rcx, 6
    and ecx, 0x3f
    or ecx, 0x80
    mov byte ptr [r15], cl
    inc r15
175: mov rcx, rax
    and ecx, 0x3f
    or ecx, 0x80
    mov byte ptr [r15], cl
    inc r15
    jmp 11b
18: mov byte ptr [r15], cl
    inc r15
    jmp 11b
19: mov rax, qword ptr [rsp]
    mov rdx, r15
    sub rdx, rax
    LEAVE
90: mov qword ptr [rbx + JD_ERR], 1
    xor eax, eax
    xor edx, edx
    LEAVE

# int _jd_hex4(ptr, end) — four hex digits, -1 if not (leaf)
_jd_hex4:
    mov rax, rsi
    sub rax, rdi
    cmp rax, 4
    jl 8f
    xor eax, eax
    mov r8d, 4
1:  movzx ecx, byte ptr [rdi]
    inc rdi
    lea edx, [rcx - 48]
    cmp edx, 10
    jb 2f
    or ecx, 0x20
    lea edx, [rcx - 87]             # 'a' - 10
    cmp edx, 10
    jb 8f
    cmp edx, 16
    jae 8f
2:  shl rax, 4
    add rax, rdx
    dec r8d
    jnz 1b
    ret
8:  mov rax, -1
    ret

# json_decode(json, associative = null, depth, flags) — depth and flags are
# ignored
FN _fn_json_decode
    ENTER
    mov rbx, rdi
    mov r12, rsi
    test r12, r12
    jz 8f
    mov rdi, qword ptr [rbx]
    mov rsi, qword ptr [rbx + 8]
    mov rdx, qword ptr [rbx + 16]
    call _val_to_str
    mov r13, rax
    mov r14, rdx
    xor r15d, r15d
    cmp r12, 2
    jb 1f
    mov rdi, qword ptr [rbx + 24]
    mov rsi, qword ptr [rbx + 32]
    mov rdx, qword ptr [rbx + 40]
    call _val_truthy
    mov r15, rax
1:  mov rdi, r13
    mov rsi, r14
    mov rdx, r15
    call _json_decode
    LEAVE
8:  mov eax, V_NULL
    xor edx, edx
    xor ecx, ecx
    LEAVE
