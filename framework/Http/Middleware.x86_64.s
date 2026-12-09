# ============================================================================
#  Illuminate\Foundation\Http\Middleware  (x86-64 port of Middleware.arm64.s)
#  A middleware returns 0 to pass the request on, non-zero to short-circuit
#  (after having written a response).
# ============================================================================
.include "laravel.inc"

# `artisan down` creates storage/framework/down
FN _PreventRequestsDuringMaintenance
    ENTER
    LSTR rdi, "storage/framework/down"
    call _file_exists
    test rax, rax
    jz 1f
    mov edi, 503
    call _abort
    mov eax, 1
1:  LEAVE

# "/posts/" -> 301 "/posts"
#   rbx path, r12 path len, r13 len without the slash, r14 query, r15 query len,
#   [rsp] redirect buffer
FN _RedirectTrailingSlash
    ENTER 16
    TLDG rbx, T_req_path
    TLDG r12, T_req_path_len
    cmp r12, 2
    jb 8f
    lea r13, [r12 - 1]
    cmp byte ptr [rbx + r13], 47
    jne 8f
    TLDG r14, T_req_query
    TLDG r15, T_req_query_len
    lea rdi, [r12 + r15 + 2]
    call _arena_alloc
    test rax, rax
    jz 8f
    mov qword ptr [rsp], rax
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r13
    call _mem_copy
    test r15, r15
    jz 1f
    mov byte ptr [rax], 63
    lea rdi, [rax + 1]
    mov rsi, r14
    mov rdx, r15
    call _mem_copy
1:  mov rdi, qword ptr [rsp]
    mov rsi, rax
    sub rsi, rdi
    mov edx, 301
    call _redirect
    mov eax, 1
    LEAVE
8:  xor eax, eax
    LEAVE
