# ============================================================================
#  Illuminate\Http\Response — body buffer, status, headers, redirects, abort()
#  x86-64 port of Response.arm64.s.
# ============================================================================
.include "laravel.inc"

.equ RES_CAP, 0x200000              # 2 MiB body
BSS _res_body, RES_CAP, 4
BSS _res_hdr, 8192, 4
.equ RES_EXTRA_CAP, 2048            # headers added with _response_header
BSS _res_extra, RES_EXTRA_CAP, 4

SECTION_DATA
.p2align 3
.globl _res_status, _res_len, _res_body
_res_status:  .quad 200
_res_len:     .quad 0
_res_ctype:   .quad 0
_res_loc:     .quad 0
_res_loc_len: .quad 0
_res_extra_len: .quad 0

SECTION_CSTRING
l_ctype_html: .asciz "text/html; charset=UTF-8"

# void _response_reset()
FN _response_reset
    mov qword ptr [rip + _res_status], 200
    mov qword ptr [rip + _res_len], 0
    mov qword ptr [rip + _res_loc], 0
    mov qword ptr [rip + _res_loc_len], 0
    mov qword ptr [rip + _res_extra_len], 0
    lea rax, [rip + l_ctype_html]
    mov qword ptr [rip + _res_ctype], rax
    ret

# void _response_status(code)
FN _response_status
    mov qword ptr [rip + _res_status], rdi
    ret

# void _response_type(cstr)
FN _response_type
    mov qword ptr [rip + _res_ctype], rdi
    ret

# void _response_clear() — discard body written so far
FN _response_clear
    mov qword ptr [rip + _res_len], 0
    ret

# void _echo(ptr, len) — append raw bytes to the response body
FN _echo
    mov rax, qword ptr [rip + _res_len]
    lea rcx, [rax + rsi]
    cmp rcx, RES_CAP
    ja 9f
    mov qword ptr [rip + _res_len], rcx
    mov r8, rdi
    lea rdi, [rip + _res_body]
    add rdi, rax
    mov rcx, rsi
    mov rsi, r8
    rep movsb
9:  ret

# void _echo_cstr(cstr)
FN _echo_cstr
    mov rsi, rdi
1:  cmp byte ptr [rsi], 0
    je 2f
    inc rsi
    jmp 1b
2:  sub rsi, rdi
    jmp _echo

# void _echo_uint(n)
FN _echo_uint
    sub rsp, 40
    mov rsi, rsp
    call _uint_to_str
    mov rsi, rax
    mov rdi, rsp
    call _echo
    add rsp, 40
    ret

# void _echo_e(ptr, len) — {{ }} : htmlspecialchars(ENT_QUOTES)
FN _echo_e
    mov r8, qword ptr [rip + _res_len]
    lea r9, [rip + _res_body]
    mov r10, RES_CAP - 8
1:  test rsi, rsi
    jz 9f
    cmp r8, r10
    jae 9f
    movzx eax, byte ptr [rdi]
    inc rdi
    dec rsi
    cmp eax, 38
    je 10f
    cmp eax, 60
    je 11f
    cmp eax, 62
    je 12f
    cmp eax, 34
    je 13f
    cmp eax, 39
    je 14f
    mov byte ptr [r9 + r8], al
    inc r8
    jmp 1b
10: LSTR rcx, "&amp;"
    jmp 20f
11: LSTR rcx, "&lt;"
    jmp 20f
12: LSTR rcx, "&gt;"
    jmp 20f
13: LSTR rcx, "&quot;"
    jmp 20f
14: LSTR rcx, "&#039;"
20: movzx eax, byte ptr [rcx]
    inc rcx
    test eax, eax
    jz 1b
    mov byte ptr [r9 + r8], al
    inc r8
    jmp 20b
9:  mov qword ptr [rip + _res_len], r8
    ret

# void _echo_json(ptr, len) — a JSON string literal, quoted and escaped
FN _echo_json
    mov r8, qword ptr [rip + _res_len]
    lea r9, [rip + _res_body]
    mov r10, RES_CAP - 16
    cmp r8, r10
    jae 9f
    mov byte ptr [r9 + r8], 34
    inc r8
1:  test rsi, rsi
    jz 8f
    cmp r8, r10
    jae 8f
    movzx eax, byte ptr [rdi]
    inc rdi
    dec rsi
    cmp eax, 34
    je 2f
    cmp eax, 92
    je 2f
    cmp eax, 10
    je 3f
    cmp eax, 32
    jb 4f
    mov byte ptr [r9 + r8], al
    inc r8
    jmp 1b
2:  mov byte ptr [r9 + r8], 92       # \" or \\ .
    mov byte ptr [r9 + r8 + 1], al
    add r8, 2
    jmp 1b
3:  mov byte ptr [r9 + r8], 92       # \n
    mov byte ptr [r9 + r8 + 1], 110
    add r8, 2
    jmp 1b
4:  mov byte ptr [r9 + r8], 32       # other control chars -> space
    inc r8
    jmp 1b
8:  mov byte ptr [r9 + r8], 34
    inc r8
9:  mov qword ptr [rip + _res_len], r8
    ret

# void _echo_json_cstr(cstr)
FN _echo_json_cstr
    mov rsi, rdi
1:  cmp byte ptr [rsi], 0
    je 2f
    inc rsi
    jmp 1b
2:  sub rsi, rdi
    jmp _echo_json

# cstr _status_text(code)
FN _status_text
    lea rcx, [rip + l_status_table]
1:  mov rdx, qword ptr [rcx]
    add rcx, 16
    test rdx, rdx
    jz 2f
    cmp rdx, rdi
    jne 1b
    mov rax, qword ptr [rcx - 8]
    ret
2:  LSTR rax, "Unknown"
    ret

# void _redirect(ptr, len, code) — RedirectResponse. The Location must fit
# the header buffer (_res_hdr): a longer one is a 400 instead.
.equ LOCATION_MAX, 4096
FN _redirect
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    cmp r12, LOCATION_MAX
    jbe 1f
    mov edi, 400
    call _abort
    LEAVE
1:  call _arena_dup
    mov qword ptr [rip + _res_loc], rax
    mov qword ptr [rip + _res_loc_len], rdx
    mov qword ptr [rip + _res_status], r13
    call _response_clear
    LSTR rdi, "<!DOCTYPE html><meta http-equiv='refresh' content='0;url="
    call _echo_cstr
    mov rdi, rbx
    mov rsi, r12
    call _echo_e
    LSTR rdi, "'>Redirecting..."
    call _echo_cstr
    LEAVE

# void _redirect_to(cstr) — 302
FN _redirect_to
    push rbx
    mov rbx, rdi
    call _str_len
    mov rsi, rax
    mov rdi, rbx
    mov edx, 302
    call _redirect
    pop rbx
    ret

# bool _response_header(name_cstr, value_ptr, value_len) — add "Name: value".
# Refused (0) when the value holds CR/LF (header injection) or won't fit.
FN _response_header
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    xor ecx, ecx
1:  cmp rcx, r13
    jae 2f
    movzx eax, byte ptr [r12 + rcx]
    cmp eax, 13
    je 8f
    cmp eax, 10
    je 8f
    inc rcx
    jmp 1b
2:  call _str_len                           # rdi = name still
    LDG r14, _res_extra_len
    lea rcx, [r14 + rax + 4]                # ": " + CRLF
    add rcx, r13
    cmp rcx, RES_EXTRA_CAP
    ja 8f
    LA r15, _res_extra
    lea rdi, [r15 + r14]
    mov rsi, rbx
    call _buf_cstr
    mov word ptr [rax], 0x203a              # ": "
    lea rdi, [rax + 2]
    mov rsi, r12
    mov rdx, r13
    call _mem_copy
    mov word ptr [rax], 0x0a0d              # CRLF
    add rax, 2
    sub rax, r15
    mov qword ptr [rip + _res_extra_len], rax
    mov eax, 1
    LEAVE
8:  xor eax, eax
    LEAVE

# bool _response_cookie(name_cstr, value_ptr, value_len) — Set-Cookie with
# the session cookie's attributes: Path=/; HttpOnly; SameSite=Lax
FN _response_cookie
    ENTER 256
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    call _str_len
    add rax, r13
    cmp rax, 200
    ja 8f
    mov rdi, rsp
    mov rsi, rbx
    call _buf_cstr
    mov byte ptr [rax], 61                  # '='
    lea rdi, [rax + 1]
    mov rsi, r12
    mov rdx, r13
    call _mem_copy
    mov rdi, rax
    LSTR rsi, "; path=/; httponly; samesite=lax"
    call _buf_cstr
    mov rdx, rax
    sub rdx, rsp
    mov rsi, rsp
    LSTR rdi, "Set-Cookie"
    call _response_header
    LEAVE
8:  xor eax, eax
    LEAVE

# void _response_json() — switch content type to JSON
FN _response_json
    LSTR rdi, "application/json"
    jmp _response_type

# void _abort(code) — renders resources/views/errors/<code>.blade.html if present
FN _abort
    ENTER 64
    mov rbx, rdi
    mov qword ptr [rip + _res_status], rbx
    call _response_clear
    lea rax, [rip + l_ctype_html]
    mov qword ptr [rip + _res_ctype], rax
    mov rdi, rsp
    LSTR rsi, "errors."
    call _buf_cstr
    mov rdi, rax
    mov rsi, rbx
    call _buf_uint
    mov byte ptr [rax], 0
    mov rsi, rax
    sub rsi, rsp
    mov rdi, rsp
    call _view_exists
    test rax, rax
    jz 1f
    mov rdi, rbx
    call _status_text
    mov rsi, rax
    LSTR rdi, "message"
    call _view_with_cstr
    mov rdi, rsp
    call _view
    jmp 2f
1:  mov rdi, rbx
    call _echo_uint
    LSTR rdi, " | "
    call _echo_cstr
    mov rdi, rbx
    call _status_text
    mov rdi, rax
    call _echo_cstr
2:  mov qword ptr [rip + _res_status], rbx
    LEAVE

# void _response_send(fd)
FN _response_send
    ENTER
    mov rbx, rdi
    LA r12, _res_hdr
    mov rdi, r12
    LSTR rsi, "HTTP/1.1 "
    call _buf_cstr
    mov rdi, rax
    LDG rsi, _res_status
    call _buf_uint
    mov byte ptr [rax], 32
    lea r13, [rax + 1]
    LDG rdi, _res_status
    call _status_text
    mov rsi, rax
    mov rdi, r13
    call _buf_cstr
    mov rdi, rax
    LSTR rsi, "\r\nContent-Type: "
    call _buf_cstr
    mov rdi, rax
    LDG rsi, _res_ctype
    call _buf_cstr
    mov rdi, rax
    LSTR rsi, "\r\nContent-Length: "
    call _buf_cstr
    mov rdi, rax
    LDG rsi, _res_len
    call _buf_uint
    mov rdi, rax
    LSTR rsi, "\r\n"
    call _buf_cstr
    LDG rdx, _res_loc_len
    test rdx, rdx
    jz 1f
    mov rdi, rax
    LSTR rsi, "Location: "
    call _buf_cstr
    mov rdi, rax
    LDG rsi, _res_loc
    LDG rdx, _res_loc_len
    call _mem_copy
    mov rdi, rax
    LSTR rsi, "\r\n"
    call _buf_cstr
1:  mov rdi, rax
    LA rsi, _res_extra
    LDG rdx, _res_extra_len
    call _mem_copy
    mov rdi, rax
    LSTR rsi, "X-Powered-By: Laravel/Assembly (x86_64)\r\nX-Frame-Options: SAMEORIGIN\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n"
    call _buf_cstr
    mov rdx, rax
    sub rdx, r12
    mov rsi, r12
    mov rdi, rbx
    call _write_all
    LDG rax, _req_is_head
    test rax, rax
    jnz 2f
    mov rdi, rbx
    LA rsi, _res_body
    LDG rdx, _res_len
    call _write_all
2:  LEAVE

# ---------------------------------------------------------------------------
SECTION_CSTRING
s200: .asciz "OK"
s201: .asciz "Created"
s204: .asciz "No Content"
s301: .asciz "Moved Permanently"
s302: .asciz "Found"
s303: .asciz "See Other"
s400: .asciz "Bad Request"
s403: .asciz "Forbidden"
s404: .asciz "Not Found"
s405: .asciz "Method Not Allowed"
s419: .asciz "Page Expired"
s422: .asciz "Unprocessable Content"
s500: .asciz "Internal Server Error"
s503: .asciz "Service Unavailable"

SECTION_CONST
.p2align 3
l_status_table:
    .quad 200, s200, 201, s201, 204, s204, 301, s301, 302, s302, 303, s303
    .quad 400, s400, 403, s403, 404, s404, 405, s405, 419, s419, 422, s422
    .quad 500, s500, 503, s503, 0, 0
