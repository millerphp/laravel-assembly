# ============================================================================
#  Illuminate\Validation\Validator — $request->validate([...]) for forms.
#
#      SECTION_CONST
#      rules: .quad f_name, r_name, f_message, r_message, 0
#      ...    f_name: .asciz "name"   r_name: .asciz "required|max:40"
#
#      LA rdi, rules
#      call _validate
#      test rax, rax
#      jz invalid                    # the response is already a redirect
#
#  Rules: required, max:N, min:N (string length in UTF-8 characters), email,
#  in:a,b,c. Inputs are read like $request->input() (trimmed; "" is null).
#  An empty field that is not required skips its other rules; a failed
#  `required` stops that field's rules (Laravel's implicit-rule behaviour).
#
#  On failure, like ValidationException + the default exception handler:
#  the previous errors and old input are forgotten, the messages (Laravel's
#  English wording, the field name with '_' shown as ' ') and the input
#  (minus password fields) are flashed, and the response is a 303 back: the
#  Referer's path if it is same-origin, else the current path.
# ============================================================================
.include "laravel.inc"
.include "session.inc"

.equ VD_MAX_ERRORS, 32
.equ VD_ERR_SIZE,   24              # field cstr, message ptr, message len

# _validate's frame, addressed from rbp (so the local error recorder, entered
# with `call`, sees the same slots). ENTER puts its locals at rbp - 48 - size.
.equ VD_LOCALS, 64 + VD_MAX_ERRORS * VD_ERR_SIZE
.equ V_BASE,  -(48 + VD_LOCALS)
.equ V_RULES, V_BASE + 0            # rules cursor
.equ V_NERR,  V_BASE + 8            # errors collected
.equ V_VPTR,  V_BASE + 16           # value ptr (0 when absent)
.equ V_CHARS, V_BASE + 24           # value length in UTF-8 characters
.equ V_NLEN,  V_BASE + 32           # rule name length
.equ V_TMP,   V_BASE + 40           # in: end of the current item
.equ V_ERRS,  V_BASE + 64           # VD_MAX_ERRORS records

SECTION_CSTRING
l_the:        .asciz "The "
l_selected:   .asciz "The selected "
l_m_required: .asciz " field is required."
l_m_max:      .asciz " field must not be greater than "
l_m_min:      .asciz " field must be at least "
l_m_chars:    .asciz " characters."
l_m_email:    .asciz " field must be a valid email address."
l_m_in:       .asciz " is invalid."
l_nothing:    .asciz ""
l_r_required: .asciz "required"
l_r_max:      .asciz "max"
l_r_min:      .asciz "min"
l_r_email:    .asciz "email"
l_r_in:       .asciz "in"

# bool _validate(rules) — 1 when every field passes; 0 when it failed and
# the redirect back has been written
#   rbx field cstr, r12 rule start, r13 rule end, r14 parameter ptr
#   (r14..r13 is the parameter), r15 value len
FN _validate
    ENTER VD_LOCALS
    mov qword ptr [rbp + V_RULES], rdi
    mov qword ptr [rbp + V_NERR], 0
1:  mov rax, qword ptr [rbp + V_RULES]
    mov rbx, qword ptr [rax]                # field cstr
    test rbx, rbx
    jz 50f
    mov r12, qword ptr [rax + 8]            # rules cstr
    add rax, 16
    mov qword ptr [rbp + V_RULES], rax
    mov rdi, rbx
    call _request_input
    mov qword ptr [rbp + V_VPTR], rax
    mov r15, rdx
    xor eax, eax                            # UTF-8 character count
    xor ecx, ecx
    mov rsi, qword ptr [rbp + V_VPTR]
2:  cmp rax, r15
    jae 19f
    movzx edx, byte ptr [rsi + rax]
    and edx, 0xc0
    xor edi, edi
    cmp edx, 0x80
    setne dil
    add rcx, rdi
    inc rax
    jmp 2b
19: mov qword ptr [rbp + V_CHARS], rcx
    # one rule: [r12, r13) is "name[:param]"
3:  movzx eax, byte ptr [r12]
    test eax, eax
    jz 1b                                   # no more rules for this field
    mov r13, r12
4:  movzx eax, byte ptr [r13]
    test eax, eax
    jz 5f
    cmp eax, 124                            # '|'
    je 5f
    inc r13
    jmp 4b
5:  mov rdi, r12                            # name length up to ':'
    mov rsi, r13
    sub rsi, r12
    mov edx, 58
    call _mem_chr
    mov rcx, r13
    sub rcx, r12
    mov qword ptr [rbp + V_NLEN], rcx       # name len
    mov r14, r13                            # param ptr (empty)
    test rax, rax
    js 6f
    mov qword ptr [rbp + V_NLEN], rax
    lea r14, [r12 + rax + 1]
6:  # dispatch on the name; r14..r13 is the parameter
    mov rdi, r12
    mov rsi, qword ptr [rbp + V_NLEN]
    LA rdx, l_r_required
    call _slice_eq_cstr
    test rax, rax
    jnz 20f
    test r15, r15
    jz 1b                                   # empty and not required: skip the rest
    mov rdi, r12
    mov rsi, qword ptr [rbp + V_NLEN]
    LA rdx, l_r_max
    call _slice_eq_cstr
    test rax, rax
    jnz 21f
    mov rdi, r12
    mov rsi, qword ptr [rbp + V_NLEN]
    LA rdx, l_r_min
    call _slice_eq_cstr
    test rax, rax
    jnz 22f
    mov rdi, r12
    mov rsi, qword ptr [rbp + V_NLEN]
    LA rdx, l_r_email
    call _slice_eq_cstr
    test rax, rax
    jnz 23f
    mov rdi, r12
    mov rsi, qword ptr [rbp + V_NLEN]
    LA rdx, l_r_in
    call _slice_eq_cstr
    test rax, rax
    jnz 24f
    jmp 40f                                 # unknown rule: ignored

20: test r15, r15                           # required
    jnz 40f
    LA rdi, l_the
    LA rcx, l_m_required
    call 60f
    jmp 1b                                  # a failed implicit rule stops the field
21: mov rdi, r14                            # max:N
    mov rsi, r13
    sub rsi, r14
    call _parse_uint
    cmp qword ptr [rbp + V_CHARS], rax
    jbe 40f
    LA rdi, l_the
    LA rcx, l_m_max
    LA r10, l_m_chars
    call 61f
    jmp 40f
22: mov rdi, r14                            # min:N
    mov rsi, r13
    sub rsi, r14
    call _parse_uint
    cmp qword ptr [rbp + V_CHARS], rax
    jae 40f
    LA rdi, l_the
    LA rcx, l_m_min
    LA r10, l_m_chars
    call 61f
    jmp 40f
23: mov rdi, qword ptr [rbp + V_VPTR]       # email
    mov rsi, r15
    call _vd_is_email
    test rax, rax
    jnz 40f
    LA rdi, l_the
    LA rcx, l_m_email
    call 60f
    jmp 40f
24: # in:a,b,c — item [r14, rcx); r14 is free to move (60 resets it)
241: mov rcx, r14
242: cmp rcx, r13
    jae 243f
    cmp byte ptr [rcx], 44                  # ','
    je 243f
    inc rcx
    jmp 242b
243: mov qword ptr [rbp + V_TMP], rcx
    mov rdx, rcx
    sub rdx, r14
    cmp rdx, r15
    jne 244f
    mov rdi, r14
    mov rsi, qword ptr [rbp + V_VPTR]
    call _mem_eq
    test rax, rax
    jnz 40f                                 # listed
244: mov rcx, qword ptr [rbp + V_TMP]
    cmp rcx, r13
    jae 245f
    lea r14, [rcx + 1]
    jmp 241b
245: LA rdi, l_selected
    LA rcx, l_m_in
    call 60f

40: movzx eax, byte ptr [r13]               # next rule
    test eax, eax
    jz 41f
    inc r13
41: mov r12, r13
    jmp 3b

    # record an error (local subroutine; rbp is still _validate's frame):
    # message = rdi . field . rcx [. param . r10]
60: LA r10, l_nothing
    mov r14, r13                            # no parameter
61: cmp qword ptr [rbp + V_NERR], VD_MAX_ERRORS
    jae 69f
    sub rsp, 24                             # realign; [rsp] = 7th argument
    mov qword ptr [rsp], r10
    mov r8, r14
    mov r9, r13
    sub r9, r14
    mov rsi, rbx
    call _vd_message
    add rsp, 24
    test rax, rax
    jz 69f
    mov rcx, qword ptr [rbp + V_NERR]
    imul r9, rcx, VD_ERR_SIZE
    lea r9, [rbp + r9 + V_ERRS]
    mov qword ptr [r9], rbx
    mov qword ptr [r9 + 8], rax
    mov qword ptr [r9 + 16], rdx
    inc rcx
    mov qword ptr [rbp + V_NERR], rcx
69: ret

50: cmp qword ptr [rbp + V_NERR], 0
    je 58f
    # failed: flash errors + old input, redirect back
    mov edi, SK_ERROR
    xor esi, esi
    xor edx, edx
    call _session_forget
    mov edi, SK_OLD
    xor esi, esi
    xor edx, edx
    call _session_forget
    xor ebx, ebx
51: cmp rbx, qword ptr [rbp + V_NERR]
    jae 52f
    imul r12, rbx, VD_ERR_SIZE
    lea r12, [rbp + r12 + V_ERRS]
    mov rdi, qword ptr [r12]
    call _str_len
    mov rdx, rax
    mov rsi, qword ptr [r12]
    mov rcx, qword ptr [r12 + 8]
    mov r8, qword ptr [r12 + 16]
    mov edi, SK_ERROR
    call _session_put
    inc rbx
    jmp 51b
52: TLDG rdi, T_req_query
    TLDG rsi, T_req_query_len
    call _vd_flash_input
    TLDG rdi, T_req_body
    TLDG rsi, T_req_body_len
    call _vd_flash_input
    call _redirect_back
    xor eax, eax
    jmp 59f
58: mov eax, 1
59: LEAVE

# void _validation_error(field_cstr, message_cstr) —
# throw ValidationException::withMessages([field => message]): flash that
# one error and the old input, 303 back
FN _validation_error
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov edi, SK_ERROR
    xor esi, esi
    xor edx, edx
    call _session_forget
    mov edi, SK_OLD
    xor esi, esi
    xor edx, edx
    call _session_forget
    mov rdi, rbx
    call _str_len
    mov r13, rax
    mov rdi, r12
    call _str_len
    mov r8, rax
    mov rcx, r12
    mov rdx, r13
    mov rsi, rbx
    mov edi, SK_ERROR
    call _session_put
    TLDG rdi, T_req_query
    TLDG rsi, T_req_query_len
    call _vd_flash_input
    TLDG rdi, T_req_body
    TLDG rsi, T_req_body_len
    call _vd_flash_input
    call _redirect_back
    LEAVE

# (ptr, len) _vd_message(a_cstr, field_cstr, -, b_cstr, param_ptr,
# param_len, c_cstr) — "a" + field (with '_' as ' ') + "b" + param + "c" in
# the arena; (0, 0) when it is exhausted. c_cstr, the 7th argument, is on
# the stack (SysV: [rsp + 8] at entry).
FN _vd_message
    ENTER 16                                # [rsp] c_cstr, [rsp + 8] size / base
    mov rbx, rdi
    mov r12, rsi
    mov r13, rcx
    mov r14, r8
    mov r15, r9
    mov rax, qword ptr [rbp + 16]
    mov qword ptr [rsp], rax
    mov rdi, rbx
    call _str_len
    mov qword ptr [rsp + 8], rax
    mov rdi, r12
    call _str_len
    add qword ptr [rsp + 8], rax
    mov rdi, r13
    call _str_len
    add qword ptr [rsp + 8], rax
    mov rdi, qword ptr [rsp]
    call _str_len
    add rax, qword ptr [rsp + 8]
    lea rdi, [rax + r15 + 1]
    call _arena_alloc
    test rax, rax
    jz 8f
    mov qword ptr [rsp + 8], rax            # base
    mov rdi, rax
    mov rsi, rbx
    call _buf_cstr
    mov rdi, rax
1:  movzx ecx, byte ptr [r12]               # the attribute name
    inc r12
    test ecx, ecx
    jz 2f
    cmp ecx, 95                             # '_'
    jne 11f
    mov ecx, 32
11: mov byte ptr [rdi], cl
    inc rdi
    jmp 1b
2:  mov rsi, r13
    call _buf_cstr
    mov rdi, rax
    mov rsi, r14
    mov rdx, r15
    call _mem_copy
    mov rdi, rax
    mov rsi, qword ptr [rsp]
    call _buf_cstr
    mov rdx, rax
    mov rax, qword ptr [rsp + 8]
    sub rdx, rax
    LEAVE
8:  xor eax, eax
    xor edx, edx
    LEAVE

# bool _vd_is_email(ptr, len) — a practical subset of RFC 5322 addr-spec
# (Laravel's default `email` rule): local@domain, one '@'; the local part
# 1-64 bytes of atext and non-ASCII with single inner dots; the domain
# dot-separated labels of letters, digits, '-' and non-ASCII, each 1-63
# bytes and not starting or ending with '-'
#   rcx index, r8 '@' position, eax byte, r9d previous byte, rdx label length
FN _vd_is_email
    xor ecx, ecx                            # index
    mov r8, -1                              # '@' position
1:  cmp rcx, rsi
    jae 2f
    movzx eax, byte ptr [rdi + rcx]
    cmp eax, 64
    jne 11f
    test r8, r8
    jns 8f                                  # a second '@'
    mov r8, rcx
11: inc rcx
    jmp 1b
2:  test r8, r8
    js 8f
    jz 8f                                   # empty local part
    cmp r8, 64
    ja 8f
    # local part [0, r8)
    xor ecx, ecx
    mov r9d, 46                             # previous byte, '.' = "at a boundary"
3:  cmp rcx, r8
    jae 4f
    movzx eax, byte ptr [rdi + rcx]
    inc rcx
    cmp eax, 46
    jne 31f
    cmp r9d, 46
    je 8f                                   # leading or double dot
    mov r9d, eax
    jmp 3b
31: mov r9d, eax
    cmp eax, 128
    jae 3b
    lea r10d, [rax - 48]                    # digits
    cmp r10d, 10
    jb 3b
    mov r10d, eax                           # letters
    or r10d, 0x20
    sub r10d, 97
    cmp r10d, 26
    jb 3b
    LA r11, l_atext
32: movzx r10d, byte ptr [r11]
    inc r11
    test r10d, r10d
    jz 8f
    cmp r10d, eax
    jne 32b
    jmp 3b
4:  cmp r9d, 46
    je 8f                                   # trailing dot
    # domain (r8, rsi)
    lea rcx, [r8 + 1]
    cmp rcx, rsi
    jae 8f
    xor edx, edx                            # current label length
    mov r9d, 46
5:  cmp rcx, rsi
    jae 6f
    movzx eax, byte ptr [rdi + rcx]
    inc rcx
    cmp eax, 46
    jne 51f
    test rdx, rdx
    jz 8f                                   # empty label
    cmp r9d, 45
    je 8f                                   # label ends with '-'
    xor edx, edx
    mov r9d, eax
    jmp 5b
51: cmp eax, 45
    jne 52f
    test rdx, rdx
    jz 8f                                   # label starts with '-'
    jmp 53f
52: cmp eax, 128
    jae 53f
    lea r10d, [rax - 48]
    cmp r10d, 10
    jb 53f
    mov r10d, eax
    or r10d, 0x20
    sub r10d, 97
    cmp r10d, 26
    jae 8f
53: mov r9d, eax
    inc rdx
    cmp rdx, 63
    ja 8f
    jmp 5b
6:  test rdx, rdx
    jz 8f                                   # ends with '.'
    cmp r9d, 45
    je 8f
    mov eax, 1
    ret
8:  xor eax, eax
    ret

SECTION_CSTRING
l_atext: .asciz "!#$%&'*+-/=?^_`{|}~"

# void _vd_flash_input(data, len) — flash each form field of an
# x-www-form-urlencoded string as old input (decoded, trimmed), except the
# password fields Laravel never flashes. Too-long fields are not kept.
#   rbx cursor, r12 end, r13 pair length, r14/r15 decoded key
FN _vd_flash_input
    ENTER 32                                # [rsp] key len, +8 value ptr,
    mov rbx, rdi                            # +16 value len, +24 l_dont_flash cursor
    lea r12, [rdi + rsi]
1:  cmp rbx, r12
    jae 9f
    mov rdi, rbx
    mov rsi, r12
    sub rsi, rbx
    mov edx, 38                             # '&'
    call _mem_chr
    mov r13, r12
    sub r13, rbx
    test rax, rax
    cmovns r13, rax                         # pair length
    mov rdi, rbx
    mov rsi, r13
    mov edx, 61                             # '='
    call _mem_chr
    mov qword ptr [rsp], r13                # key length
    lea rcx, [rbx + r13]
    mov qword ptr [rsp + 8], rcx            # value
    mov qword ptr [rsp + 16], 0
    test rax, rax
    js 2f
    mov qword ptr [rsp], rax
    lea rcx, [rbx + rax + 1]
    mov qword ptr [rsp + 8], rcx
    mov rcx, r13
    sub rcx, rax
    dec rcx
    mov qword ptr [rsp + 16], rcx
2:  mov rax, qword ptr [rsp]
    test rax, rax
    jz 7f
    cmp rax, R_KEY_MAX * 3                  # even fully %-encoded it can't fit
    ja 7f
    cmp qword ptr [rsp + 16], R_VAL_MAX * 3
    ja 7f
    mov rdi, rbx
    mov rsi, rax
    call _url_decode
    test rax, rax
    jz 7f
    mov r14, rax
    mov r15, rdx
    LA rax, l_dont_flash
    mov qword ptr [rsp + 24], rax
3:  mov rax, qword ptr [rsp + 24]
    mov rdx, qword ptr [rax]
    add rax, 8
    mov qword ptr [rsp + 24], rax
    test rdx, rdx
    jz 4f
    mov rdi, r14
    mov rsi, r15
    call _slice_eq_cstr
    test rax, rax
    jnz 7f
    jmp 3b
4:  mov rdi, qword ptr [rsp + 8]
    mov rsi, qword ptr [rsp + 16]
    call _url_decode
    mov rdi, rax
    mov rsi, rdx
    call _trim
    mov rcx, rax
    mov r8, rdx
    test rcx, rcx
    jnz 5f
    xor r8d, r8d
5:  mov edi, SK_OLD
    mov rsi, r14
    mov rdx, r15
    call _session_put
7:  lea rbx, [rbx + r13 + 1]
    jmp 1b
9:  LEAVE

SECTION_CSTRING
l_dn_pw:      .asciz "password"
l_dn_pwc:     .asciz "password_confirmation"
l_dn_cur:     .asciz "current_password"
SECTION_CONST
.p2align 3
l_dont_flash: .quad l_dn_pw, l_dn_pwc, l_dn_cur, 0

# void _redirect_back() — 303 to url()->previous(): the Referer's path when
# it is http(s)://<this Host>/..., else the current path. The target is
# always a local path ("/x", never "//x" or "/\x") of printable ASCII.
FN _redirect_back
    ENTER
    LSTR rdi, "\nreferer:"
    call _request_header
    mov rbx, rax
    mov r12, rdx
    test rbx, rbx
    jz 5f
    LSTR rdi, "\nhost:"
    call _request_header
    mov r13, rax
    mov r14, rdx
    test r13, r13
    jz 5f
    mov rdi, rbx                            # strip the scheme
    mov rsi, r12
    LSTR rdx, "http://"
    call _slice_starts_cstr
    mov r15d, 7
    test rax, rax
    jnz 1f
    mov rdi, rbx
    mov rsi, r12
    LSTR rdx, "https://"
    call _slice_starts_cstr
    test rax, rax
    jz 5f
    mov r15d, 8
1:  add rbx, r15
    sub r12, r15
    cmp r12, r14                            # then this host, then '/'
    jbe 5f
    mov rdi, rbx
    mov rsi, r13
    mov rdx, r14
    call _mem_eq
    test rax, rax
    jz 5f
    add rbx, r14
    sub r12, r14
    mov rdi, rbx
    mov rsi, r12
    call _vd_local_path
    test rax, rax
    jnz 6f
5:  TLDG rbx, T_req_path
    TLDG r12, T_req_path_len
    mov rdi, rbx
    mov rsi, r12
    call _vd_local_path
    test rax, rax
    jnz 6f
    LSTR rbx, "/"
    mov r12d, 1
6:  mov rdi, rbx
    mov rsi, r12
    mov edx, 303
    call _redirect
    LEAVE

# bool _vd_local_path(ptr, len) — "/" + printable ASCII, not "//" or "/\"
FN _vd_local_path
    test rsi, rsi
    jz 8f
    cmp byte ptr [rdi], 47
    jne 8f
    cmp rsi, 1
    je 7f
    movzx eax, byte ptr [rdi + 1]
    cmp eax, 47
    je 8f
    cmp eax, 92
    je 8f
    xor ecx, ecx
1:  cmp rcx, rsi
    jae 7f
    movzx eax, byte ptr [rdi + rcx]
    inc rcx
    cmp eax, 33
    jb 8f
    cmp eax, 126
    ja 8f
    jmp 1b
7:  mov eax, 1
    ret
8:  xor eax, eax
    ret
