# ============================================================================
#  Illuminate\Http\Request — HTTP/1.1 request reading and parsing
#  (x86-64 port of Request.arm64.s)
# ============================================================================
.include "laravel.inc"

.equ REQ_CAP, 65536
BSS _req_buf, REQ_CAP+16, 4

SECTION_DATA
.p2align 3
.globl _req_method, _req_method_len, _req_path, _req_path_len
.globl _req_query, _req_query_len, _req_body, _req_body_len, _req_is_head
_req_total:      .quad 0
_req_hdr_end:    .quad 0
_req_method:     .quad 0
_req_method_len: .quad 0
_req_path:       .quad 0
_req_path_len:   .quad 0
_req_query:      .quad 0
_req_query_len:  .quad 0
_req_body:       .quad 0
_req_body_len:   .quad 0
_req_is_head:    .quad 0

# long _request_read(fd) — reads headers + Content-Length body. <=0 on failure.
#   rbx fd, r12 buffer, r13 total, r14 header end, r15 wanted total
FN _request_read
    ENTER
    mov rbx, rdi
    LA r12, _req_buf
    xor r13d, r13d                          # total
    mov r14, -1                             # header end
1:  mov edx, REQ_CAP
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
    mov eax, REQ_CAP
    cmp r15, rax
    cmovae r15, rax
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
3:  STG r13, _req_total
    test r14, r14
    cmovs r14, r13
    STG r14, _req_hdr_end
    mov byte ptr [r12 + r13], 0
    mov rax, r13
    LEAVE

# bool _request_parse()
#   rbx buffer, r12 header end, r13 total, r14 method len / target len,
#   r15 target start
FN _request_parse
    ENTER
    LA rbx, _req_buf
    LDG r12, _req_hdr_end
    LDG r13, _req_total
    # method
    mov rdi, rbx
    mov rsi, r12
    mov edx, 32
    call _mem_chr
    test rax, rax
    jle 9f
    mov r14, rax
    STG rbx, _req_method
    STG r14, _req_method_len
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
1:  STG rdx, _req_query
    STG r8, _req_query_len
    STG r15, _req_path                      # raw path; route params are decoded
    STG rcx, _req_path_len                  # after matching, so %2F stays in-segment
    # body
    lea rax, [rbx + r12]
    mov rcx, r13
    sub rcx, r12
    STG rax, _req_body
    STG rcx, _req_body_len
    # HEAD?
    LDG rdi, _req_method
    LDG rsi, _req_method_len
    LSTR rdx, "HEAD"
    call _slice_eq_cstr
    STG rax, _req_is_head
    mov eax, 1
    LEAVE
9:  xor eax, eax
    LEAVE

# bool _request_method_is(cstr)
FN _request_method_is
    mov rdx, rdi
    LDG rdi, _req_method
    LDG rsi, _req_method_len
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
    LDG rdi, _req_query
    LDG rsi, _req_query_len
    mov rdx, rbx
    call _form_lookup
    test rcx, rcx
    jnz 5f
    LDG rdi, _req_body
    LDG rsi, _req_body_len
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
