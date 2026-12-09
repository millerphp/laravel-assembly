# ============================================================================
#  Illuminate\Http\Response — body buffer, status, headers, redirects, abort()
#  x86-64 port of Response.arm64.s.
# ============================================================================
.include "laravel.inc"

.include "mem.inc"

# The body is a chunk-pool run that grows by doubling (_res_grow): no cap
# but MEMORY_ITEM_MAX / MEMORY_LIMIT, where PHP's "Allowed memory size"
# fatal error is raised under a _mem_catch (Support/Memory). A body above
# RES_KEEP is given back to the pool at the next _response_reset.
.equ RES_INIT, 0x40000              # 256 KiB, allocated at the first echo
.equ RES_KEEP, 0x200000             # 2 MiB
.equ RES_EXTRA_CAP, 2048            # headers added with _response_header

SECTION_DATA
.p2align 3

SECTION_CSTRING
l_ctype_html: .asciz "text/html; charset=UTF-8"

# void _response_reset()
FN _response_reset
    mov qword ptr fs:[T_res_status], 200
    mov qword ptr fs:[T_res_len], 0
    mov qword ptr fs:[T_res_loc], 0
    mov qword ptr fs:[T_res_loc_len], 0
    mov qword ptr fs:[T_res_extra_len], 0
    lea rax, [rip + l_ctype_html]
    mov qword ptr fs:[T_res_ctype], rax
    TLDG rsi, T_res_cap               # a big body goes back to the pool
    cmp rsi, RES_KEEP
    ja 1f
    ret
1:  TLDG rdi, T_res_buf
    mov qword ptr fs:[T_res_buf], 0
    mov qword ptr fs:[T_res_cap], 0
    jmp _chunk_free

# void _response_release() — the body buffer back to the pool (a worker
# thread that exits, phase T)
FN _response_release
    TLDG rdi, T_res_buf
    TLDG rsi, T_res_cap
    mov qword ptr fs:[T_res_buf], 0
    mov qword ptr fs:[T_res_cap], 0
    mov qword ptr fs:[T_res_len], 0
    test rdi, rdi
    jz 1f
    jmp _chunk_free
1:  ret

# bool _res_grow(need) — capacity for `need` bytes of body (copying what is
# there); 0 when refused (outside a _mem_catch: the caller truncates)
FN _res_grow
    ENTER
    mov rbx, rdi
    TLDG r12, T_res_cap
    cmp rbx, r12
    jbe 8f
    lea r13, [r12 + r12]            # max(2 cap, need, RES_INIT)
    cmp r13, rbx
    cmovb r13, rbx
    mov eax, RES_INIT
    cmp r13, rax
    cmovb r13, rax
    add r13, MEM_CHUNK_MASK
    and r13, ~MEM_CHUNK_MASK
    LDG rax, _mem_item_max
    cmp r13, rax
    jbe 1f
    cmp rbx, rax                    # over the item cap: as much as allowed
    ja 7f
    mov r13, rax
1:  mov rdi, r13
    call _chunk_alloc
    test rax, rax
    jz 6f
    mov r14, rax
    mov rdi, rax
    TLDG rsi, T_res_buf
    TLDG rdx, T_res_len
    call _mem_copy
    TLDG rdi, T_res_buf
    mov rsi, r12
    call _chunk_free
    mov qword ptr fs:[T_res_buf], r14
    mov qword ptr fs:[T_res_cap], r13
8:  mov eax, 1
    LEAVE
7:  mov edx, MEM_E_ITEM
6:  mov rsi, rdx                    # the reason
    mov rdi, rbx
    call _mem_fail
    xor eax, eax
    LEAVE

# void _response_status(code)
FN _response_status
    mov qword ptr fs:[T_res_status], rdi
    ret

# void _response_type(cstr)
FN _response_type
    mov qword ptr fs:[T_res_ctype], rdi
    ret

# void _response_clear() — discard body written so far
FN _response_clear
    mov qword ptr fs:[T_res_len], 0
    ret

# void _echo(ptr, len) — append raw bytes to the response body
FN _echo
    mov rax, qword ptr fs:[T_res_len]
    lea rcx, [rax + rsi]
    cmp rcx, qword ptr fs:[T_res_cap]
    ja 2f
    mov qword ptr fs:[T_res_len], rcx
    mov r8, rdi
    mov rdi, qword ptr fs:[T_res_buf]
    add rdi, rax
    mov rcx, rsi
    mov rsi, r8
    rep movsb
    ret
2:  push rdi                        # grow, then append
    push rsi
    sub rsp, 8
    mov rdi, rcx
    call _res_grow
    add rsp, 8
    pop rsi
    pop rdi
    test rax, rax
    jnz _echo
    ret                             # refused: dropped (no catch)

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

# RES_ROOM — inside _echo_e / _echo_json: r8 = length, r9 = buffer,
# r10 = capacity - 16. When r8 >= r10 the body grows (rdi, rsi kept), or the
# rest is dropped (jump to \full). Clobbers rax.
.macro RES_ROOM full
    cmp r8, r10
    jb .Lroom_ok_\@
    mov qword ptr fs:[T_res_len], r8
    push rdi
    push rsi
    sub rsp, 8
    lea rdi, [r8 + rsi + 4096]
    call _res_grow
    add rsp, 8
    pop rsi
    pop rdi
    TLDG r8, T_res_len
    TLDG r9, T_res_buf
    TLDG r10, T_res_cap
    sub r10, 16
    test rax, rax
    jz \full
.Lroom_ok_\@:
.endm

# void _echo_e(ptr, len) — {{ }} : htmlspecialchars(ENT_QUOTES)
FN _echo_e
    mov r8, qword ptr fs:[T_res_len]
    mov r9, qword ptr fs:[T_res_buf]
    mov r10, qword ptr fs:[T_res_cap]
    xor eax, eax
    sub r10, 16
    cmovb r10, rax
1:  test rsi, rsi
    jz 9f
    RES_ROOM 9f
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
9:  mov qword ptr fs:[T_res_len], r8
    ret

# void _echo_json(ptr, len) — a JSON string literal, quoted and escaped
FN _echo_json
    mov r8, qword ptr fs:[T_res_len]
    mov r9, qword ptr fs:[T_res_buf]
    mov r10, qword ptr fs:[T_res_cap]
    xor eax, eax
    sub r10, 16
    cmovb r10, rax
    RES_ROOM 9f
    mov byte ptr [r9 + r8], 34
    inc r8
1:  test rsi, rsi
    jz 8f
    RES_ROOM 8f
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
8:  cmp r8, qword ptr fs:[T_res_cap]  # the closing quote (the 16 spare bytes)
    jae 9f
    mov byte ptr [r9 + r8], 34
    inc r8
9:  mov qword ptr fs:[T_res_len], r8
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
    mov qword ptr fs:[T_res_loc], rax
    mov qword ptr fs:[T_res_loc_len], rdx
    mov qword ptr fs:[T_res_status], r13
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
    TLDG r14, T_res_extra_len
    lea rcx, [r14 + rax + 4]                # ": " + CRLF
    add rcx, r13
    cmp rcx, RES_EXTRA_CAP
    ja 8f
    TLA r15, T_res_extra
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
    mov qword ptr fs:[T_res_extra_len], rax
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
    mov qword ptr fs:[T_res_status], rbx
    call _response_clear
    lea rax, [rip + l_ctype_html]
    mov qword ptr fs:[T_res_ctype], rax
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
2:  mov qword ptr fs:[T_res_status], rbx
    LEAVE

# void _response_send(fd)
FN _response_send
    ENTER
    mov rbx, rdi
    TLA r12, T_res_hdr
    mov rdi, r12
    LSTR rsi, "HTTP/1.1 "
    call _buf_cstr
    mov rdi, rax
    TLDG rsi, T_res_status
    call _buf_uint
    mov byte ptr [rax], 32
    lea r13, [rax + 1]
    TLDG rdi, T_res_status
    call _status_text
    mov rsi, rax
    mov rdi, r13
    call _buf_cstr
    mov rdi, rax
    LSTR rsi, "\r\nContent-Type: "
    call _buf_cstr
    mov rdi, rax
    TLDG rsi, T_res_ctype
    call _buf_cstr
    mov rdi, rax
    LSTR rsi, "\r\nContent-Length: "
    call _buf_cstr
    mov rdi, rax
    TLDG rsi, T_res_len
    call _buf_uint
    mov rdi, rax
    LSTR rsi, "\r\n"
    call _buf_cstr
    TLDG rdx, T_res_loc_len
    test rdx, rdx
    jz 1f
    mov rdi, rax
    LSTR rsi, "Location: "
    call _buf_cstr
    mov rdi, rax
    TLDG rsi, T_res_loc
    TLDG rdx, T_res_loc_len
    call _mem_copy
    mov rdi, rax
    LSTR rsi, "\r\n"
    call _buf_cstr
1:  mov rdi, rax
    TLA rsi, T_res_extra
    TLDG rdx, T_res_extra_len
    call _mem_copy
    mov rdi, rax
    LSTR rsi, "X-Powered-By: Laravel/Assembly (x86_64)\r\nX-Frame-Options: SAMEORIGIN\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n"
    call _buf_cstr
    mov rdx, rax
    sub rdx, r12
    mov rsi, r12
    mov rdi, rbx
    call _write_all
    TLDG rax, T_req_is_head
    test rax, rax
    jnz 2f
    mov rdi, rbx
    TLDG rsi, T_res_buf
    TLDG rdx, T_res_len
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
