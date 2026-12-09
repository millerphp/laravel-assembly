# ============================================================================
#  Illuminate\Http\Request — HTTP/1.1 request reading and parsing
#  (x86-64 port of Request.arm64.s)
# ============================================================================
.include "laravel.inc"

# The request lives in the arena: up to REQ_HDR_MAX bytes of request line +
# headers are read into a buffer of that size; a Content-Length body that
# does not fit moves everything into one buffer of the full size (bounded
# by MEMORY_ITEM_MAX / MEMORY_LIMIT: past them, PHP's fatal error -> 500).
.equ REQ_HDR_MAX, 65536

SECTION_DATA
.p2align 3

# long _request_read(fd) — reads headers + Content-Length body. <=0 on failure.
#   rbx fd, r12 buffer, r13 total, r14 header end, r15 wanted total,
#   [rsp] capacity, [rsp+8] the new buffer
FN _request_read
    ENTER 16
    mov rbx, rdi
    mov edi, REQ_HDR_MAX + 16
    call _arena_alloc
    test rax, rax
    jz 9f
    mov r12, rax
    TSTG r12, T_req_buf
    mov qword ptr [rsp], REQ_HDR_MAX        # capacity
    xor r13d, r13d                          # total
    mov r14, -1                             # header end
1:  mov rdx, qword ptr [rsp]
    sub rdx, r13
    jz 3f
    mov rdi, rbx
    lea rsi, [r12 + r13]
    call _read
    test rax, rax
    jle 3f
    add r13, rax
    mov rdi, r12
    mov rsi, r13
    LSTR rdx, "\r\n\r\n"
    call _mem_find_cstr
    test rax, rax
    js 1b
    lea r14, [rax + 4]
    # Content-Length
    mov rdi, r12
    mov rsi, r14
    LSTR rdx, "\ncontent-length:"
    call _mem_find_ci
    xor r15d, r15d
    test rax, rax
    js 2f
    add rax, 16
    mov rsi, r14
    sub rsi, rax
    lea rdi, [r12 + rax]
    call _parse_uint
    mov r15, rax
2:  add r15, r14                            # wanted total
    jc 3f
    cmp r15, qword ptr [rsp]
    jbe 21f
    lea rdi, [r15 + 16]                     # a buffer for all of it
    call _arena_alloc
    test rax, rax
    jz 3f
    mov qword ptr [rsp + 8], rax
    mov rdi, rax
    mov rsi, r12
    mov rdx, r13
    call _mem_copy
    mov r12, qword ptr [rsp + 8]
    TSTG r12, T_req_buf
    mov qword ptr [rsp], r15
21: cmp r13, r15
    jae 3f
    mov rdi, rbx
    lea rsi, [r12 + r13]
    mov rdx, r15
    sub rdx, r13
    call _read
    test rax, rax
    jle 3f
    add r13, rax
    jmp 21b
3:  TSTG r13, T_req_total
    test r14, r14
    cmovs r14, r13
    TSTG r14, T_req_hdr_end
    mov byte ptr [r12 + r13], 0
    mov rax, r13
    LEAVE
9:  xor eax, eax
    LEAVE

# bool _request_parse()
#   rbx buffer, r12 header end, r13 total, r14 method len / target len,
#   r15 target start
FN _request_parse
    ENTER
    TLDG rbx, T_req_buf
    TLDG r12, T_req_hdr_end
    TLDG r13, T_req_total
    # method
    mov rdi, rbx
    mov rsi, r12
    mov edx, 32
    call _mem_chr
    test rax, rax
    jle 9f
    mov r14, rax
    TSTG rbx, T_req_method
    TSTG r14, T_req_method_len
    # request target
    lea r15, [rbx + r14 + 1]                # target start
    mov rsi, r12
    sub rsi, r14
    dec rsi
    mov rdi, r15
    mov edx, 32
    call _mem_chr
    test rax, rax
    jle 9f
    mov r14, rax                            # target len
    cmp byte ptr [r15], 47                  # must start with '/'
    jne 9f
    mov rdi, r15
    mov rsi, r14
    mov edx, 63                             # '?'
    call _mem_chr
    mov rcx, r14                            # path len
    xor edx, edx                            # query ptr
    xor r8d, r8d                            # query len
    test rax, rax
    js 1f
    mov rcx, rax
    lea rdx, [r15 + rax + 1]
    mov r8, r14
    sub r8, rax
    dec r8
1:  TSTG rdx, T_req_query
    TSTG r8, T_req_query_len
    TSTG r15, T_req_path                      # raw path; route params are decoded
    TSTG rcx, T_req_path_len                  # after matching, so %2F stays in-segment
    # body
    lea rax, [rbx + r12]
    mov rcx, r13
    sub rcx, r12
    TSTG rax, T_req_body
    TSTG rcx, T_req_body_len
    # HEAD?
    TLDG rdi, T_req_method
    TLDG rsi, T_req_method_len
    LSTR rdx, "HEAD"
    call _slice_eq_cstr
    TSTG rax, T_req_is_head
    mov eax, 1
    LEAVE
9:  xor eax, eax
    LEAVE

# bool _request_method_is(cstr)
FN _request_method_is
    mov rdx, rdi
    TLDG rdi, T_req_method
    TLDG rsi, T_req_method_len
    jmp _slice_eq_cstr

# (ptr, len, found) _form_lookup(data, len, name_cstr) — raw (undecoded) value
#   rbx cursor, r12 end, r13 name, r14 segment len, r15 key len,
#   [rsp] value ptr, [rsp+8] value len
FN _form_lookup
    ENTER 16
    mov rbx, rdi                            # cursor
    lea r12, [rdi + rsi]                    # end
    mov r13, rdx                            # name
1:  cmp rbx, r12
    jae 8f
    mov rdi, rbx
    mov rsi, r12
    sub rsi, rbx
    mov edx, 38                             # '&'
    call _mem_chr
    mov r14, r12
    sub r14, rbx
    test rax, rax
    cmovns r14, rax                         # segment len
    mov rdi, rbx
    mov rsi, r14
    mov edx, 61                             # '='
    call _mem_chr
    mov r15, r14                            # key len
    lea rcx, [rbx + r14]
    mov qword ptr [rsp], rcx                # value ptr
    mov qword ptr [rsp + 8], 0              # value len
    test rax, rax
    js 2f
    mov r15, rax
    lea rcx, [rbx + rax + 1]
    mov qword ptr [rsp], rcx
    mov rcx, r14
    sub rcx, rax
    dec rcx
    mov qword ptr [rsp + 8], rcx
2:  mov rdi, rbx
    mov rsi, r15
    mov rdx, r13
    call _slice_eq_cstr
    test rax, rax
    jnz 7f
    lea rbx, [rbx + r14 + 1]
    jmp 1b
7:  mov rax, qword ptr [rsp]
    mov rdx, qword ptr [rsp + 8]
    mov ecx, 1
    LEAVE
8:  xor eax, eax
    xor edx, edx
    xor ecx, ecx
    LEAVE

# (ptr, len) _request_input(name_cstr) — $request->input('name'), decoded.
# Searches the query string, then a form-encoded body. ptr = 0 when absent.
FN _request_input
    ENTER
    mov rbx, rdi
    TLDG rdi, T_req_query
    TLDG rsi, T_req_query_len
    mov rdx, rbx
    call _form_lookup
    test rcx, rcx
    jnz 5f
    TLDG rdi, T_req_body
    TLDG rsi, T_req_body_len
    mov rdx, rbx
    call _form_lookup
    test rcx, rcx
    jnz 5f
    xor eax, eax
    xor edx, edx
    LEAVE
5:  mov rdi, rax
    mov rsi, rdx
    call _url_decode
    mov rdi, rax
    mov rsi, rdx
    call _trim
    LEAVE

# (ptr, len) _request_header(needle_cstr) — a header's value, trimmed.
# needle is "\n" + the lower-case name + ":", e.g. "\nreferer:". ptr = 0
# when absent. Values point into the request buffer.
#   rbx _req_buf, r12 header block length, r13 needle, r14 needle length
FN _request_header
    ENTER
    mov r13, rdi
    call _str_len
    mov r14, rax                            # needle length
    TLDG rbx, T_req_buf
    TLDG r12, T_req_hdr_end
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call _mem_find_ci
    test rax, rax
    js 8f
    add rax, r14
    lea rdi, [rbx + rax]                    # value start
    lea r8, [rbx + r12]                     # header block end
1:  cmp rdi, r8                             # skip blanks
    jae 8f
    movzx eax, byte ptr [rdi]
    cmp eax, 32
    je 2f
    cmp eax, 9
    jne 3f
2:  inc rdi
    jmp 1b
3:  mov rsi, rdi                            # find end of line
4:  cmp rsi, r8
    jae 5f
    movzx eax, byte ptr [rsi]
    cmp eax, 13
    je 5f
    cmp eax, 10
    je 5f
    inc rsi
    jmp 4b
5:  sub rsi, rdi
    call _trim
    LEAVE
8:  xor eax, eax
    xor edx, edx
    LEAVE

# (ptr, len) _request_cookie(name_cstr) — $request->cookie('name'), raw.
# ptr = 0 when absent.
#   rbx cursor, r12 end, r13 name, r14 segment len, r15 name len
FN _request_cookie
    ENTER
    mov r13, rdi
    LSTR rdi, "\ncookie:"
    call _request_header
    test rax, rax
    jz 8f
    mov rbx, rax                            # cursor
    lea r12, [rax + rdx]                    # end
1:  cmp rbx, r12
    jae 8f
    movzx eax, byte ptr [rbx]               # skip "; " separators
    cmp eax, 32
    je 2f
    cmp eax, 59
    jne 3f
2:  inc rbx
    jmp 1b
3:  mov rdi, rbx                            # segment = up to ';'
    mov rsi, r12
    sub rsi, rbx
    mov edx, 59
    call _mem_chr
    mov r14, r12
    sub r14, rbx
    test rax, rax
    cmovns r14, rax
    mov rdi, rbx                            # name = up to '='
    mov rsi, r14
    mov edx, 61
    call _mem_chr
    test rax, rax
    js 5f
    mov r15, rax
    mov rdi, rbx
    mov rsi, r15
    mov rdx, r13
    call _slice_eq_cstr
    test rax, rax
    jz 5f
    lea rdi, [rbx + r15 + 1]
    mov rsi, r14
    sub rsi, r15
    dec rsi
    call _trim
    LEAVE
5:  add rbx, r14
    jmp 1b
8:  xor eax, eax
    xor edx, edx
    LEAVE

# void _request_spoof_method() — a POST form's _method field (PUT, PATCH or
# DELETE, any case) becomes the request method, as Request::getMethod() does
#   rbx value ptr, r12 value len, r13 table cursor, r14 candidate, r15 its len
FN _request_spoof_method
    ENTER
    LSTR rdi, "POST"
    call _request_method_is
    test rax, rax
    jz 9f
    TLDG rdi, T_req_body
    TLDG rsi, T_req_body_len
    LSTR rdx, "_method"
    call _form_lookup
    test rcx, rcx
    jz 9f
    mov rbx, rax
    mov r12, rdx
    LA r13, l_spoofable
1:  mov r14, qword ptr [r13]
    add r13, 8
    test r14, r14
    jz 9f
    mov rdi, r14
    call _str_len
    cmp rax, r12
    jne 1b
    mov r15, rax                            # ASCII case-insensitive compare
    xor ecx, ecx
2:  cmp rcx, r15
    jae 3f
    movzx eax, byte ptr [rbx + rcx]
    movzx edx, byte ptr [r14 + rcx]
    or eax, 0x20
    or edx, 0x20
    cmp eax, edx
    jne 1b
    inc rcx
    jmp 2b
3:  TSTG r14, T_req_method
    TSTG r15, T_req_method_len
9:  LEAVE

SECTION_CSTRING
l_m_put:    .asciz "PUT"
l_m_patch:  .asciz "PATCH"
l_m_delete: .asciz "DELETE"
SECTION_CONST
.p2align 3
l_spoofable: .quad l_m_put, l_m_patch, l_m_delete, 0
