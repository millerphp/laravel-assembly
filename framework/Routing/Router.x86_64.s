# ============================================================================
#  Illuminate\Routing\Router — matches "/posts/{slug}" style URIs
#  (x86-64 port of Router.arm64.s)
#  Route table is built by the Route_get / Route_post macros in routes/web.s
#  Entry layout (40 bytes): method, uri, handler, action, name
# ============================================================================
.include "laravel.inc"

.equ MAX_PARAMS, 4

SECTION_DATA
.p2align 3
.globl _route_params, _route_param_count, _current_route
_route_param_count: .quad 0
_current_route:     .quad 0
# each param: name ptr, name len, value ptr, value len
_route_params:      .space MAX_PARAMS * 32

# bool _route_match_uri(pattern_cstr, path, len) — fills _route_params
#   rdi pattern cursor, rsi path cursor, r8 path end, r9 params, r10 count,
#   r11 name start, rdx name len, rcx value start
FN _route_match_uri
    LA r9, _route_params
    xor r10d, r10d                          # param count
    lea r8, [rsi + rdx]                     # path end
1:  movzx eax, byte ptr [rdi]
    test eax, eax
    jz 8f
    cmp eax, 123                            # '{'
    je 3f
    cmp rsi, r8
    jae 9f
    cmp al, byte ptr [rsi]
    jne 9f
    inc rdi
    inc rsi
    jmp 1b
3:  inc rdi
    mov r11, rdi                            # name start
4:  movzx eax, byte ptr [rdi]
    test eax, eax
    jz 9f
    cmp eax, 125                            # '}'
    je 5f
    inc rdi
    jmp 4b
5:  mov rdx, rdi
    sub rdx, r11                            # name len
    inc rdi
    mov rcx, rsi                            # value start
6:  cmp rsi, r8
    jae 7f
    cmp byte ptr [rsi], 47
    je 7f
    inc rsi
    jmp 6b
7:  cmp rsi, rcx
    je 9f                                   # empty segment never matches
    cmp r10, MAX_PARAMS
    jae 1b
    mov rax, r10
    shl rax, 5
    add rax, r9
    mov qword ptr [rax], r11
    mov qword ptr [rax + 8], rdx
    mov qword ptr [rax + 16], rcx
    mov rdx, rsi
    sub rdx, rcx
    mov qword ptr [rax + 24], rdx
    inc r10
    jmp 1b
8:  cmp rsi, r8
    jne 9f
    STG r10, _route_param_count
    mov eax, 1
    ret
9:  xor eax, eax
    ret

# (entry, method_mismatch) _router_match() -> rax, rdx
#   rbx route entry, r12 "saw a URI match with another method",
#   r13/r14 param decode cursor/count. Runs after method spoofing: a POST
#   form's _method field (PUT, PATCH, DELETE) becomes the request method.
FN _router_match
    ENTER
    call _request_spoof_method
    LA rbx, _routes
    xor r12d, r12d
1:  cmp qword ptr [rbx], 0
    je 8f
    mov rdi, qword ptr [rbx + 8]
    LDG rsi, _req_path
    LDG rdx, _req_path_len
    call _route_match_uri
    test rax, rax
    jz 5f
    mov rdi, qword ptr [rbx]
    call _request_method_is
    test rax, rax
    jnz 7f
    # GET routes also answer HEAD
    LDG rax, _req_is_head
    test rax, rax
    jz 4f
    mov rdi, qword ptr [rbx]
    LSTR rsi, "GET"
    call _str_cmp_eq
    test rax, rax
    jnz 7f
4:  mov r12d, 1
5:  add rbx, ROUTE_SIZE
    jmp 1b
7:  STG rbx, _current_route
    LA r13, _route_params                   # decode captured values
    LDG r14, _route_param_count
71: test r14, r14
    jz 72f
    mov rdi, qword ptr [r13 + 16]
    mov rsi, qword ptr [r13 + 24]
    call _url_decode_path
    mov qword ptr [r13 + 16], rax
    mov qword ptr [r13 + 24], rdx
    add r13, 32
    dec r14
    jmp 71b
72: mov rax, rbx
    xor edx, edx
    LEAVE
8:  xor eax, eax
    mov rdx, r12
    LEAVE

# bool _str_cmp_eq(cstr a, cstr b)
FN _str_cmp_eq
1:  movzx eax, byte ptr [rdi]
    movzx ecx, byte ptr [rsi]
    inc rdi
    inc rsi
    cmp eax, ecx
    jne 2f
    test eax, eax
    jnz 1b
    mov eax, 1
    ret
2:  xor eax, eax
    ret

# (ptr, len) _route_param(name_cstr) — $request->route('slug')
FN _route_param
    ENTER
    mov rbx, rdi
    LA r12, _route_params
    LDG r13, _route_param_count
1:  test r13, r13
    jz 8f
    mov rdi, qword ptr [r12]
    mov rsi, qword ptr [r12 + 8]
    mov rdx, rbx
    call _slice_eq_cstr
    test rax, rax
    jnz 2f
    add r12, 32
    dec r13
    jmp 1b
2:  mov rax, qword ptr [r12 + 16]
    mov rdx, qword ptr [r12 + 24]
    LEAVE
8:  xor eax, eax
    xor edx, edx
    LEAVE

# void _router_dispatch(entry) — calls the controller action with route
# parameters as (ptr,len) argument pairs: show($slug) => rdi=ptr, rsi=len.
# x86-64 has six argument registers, so at most three pairs arrive this way
# (rdi:rsi, rdx:rcx, r8:r9); a 4th parameter is still reachable through
# _route_param. Unused pairs are stale, as on arm64.
FN _router_dispatch
    ENTER
    mov rax, qword ptr [rdi + 16]
    LA r10, _route_params
    mov rdi, qword ptr [r10 + 16]
    mov rsi, qword ptr [r10 + 24]
    mov rdx, qword ptr [r10 + 48]
    mov rcx, qword ptr [r10 + 56]
    mov r8, qword ptr [r10 + 80]
    mov r9, qword ptr [r10 + 88]
    call rax
    LEAVE

# void _routes_print() — `artisan route:list`
#   rbx route entry, r12 route count, r13 method, r14 padding, r15 uri len
FN _routes_print
    ENTER
    LSTR rdi, "\n"
    call _print_cstr
    LA rbx, _routes
    xor r12d, r12d
1:  mov r13, qword ptr [rbx]
    test r13, r13
    jz 8f
    inc r12
    LSTR rdi, "  \033[33m"
    call _print_cstr
    mov rdi, r13
    LSTR rsi, "GET"
    call _str_cmp_eq
    test rax, rax
    jz 2f
    LSTR rdi, "GET|HEAD  "
    call _print_cstr
    jmp 3f
2:  mov rdi, r13
    call _print_cstr
    mov rdi, r13
    call _str_len
    mov r14d, 10
    sub r14, rax
51: cmp r14, 1                              # pad to 10 columns
    jl 3f
    LSTR rdi, " "
    call _print_cstr
    dec r14
    jmp 51b
3:  LSTR rdi, "\033[0m"
    call _print_cstr
    mov rdi, qword ptr [rbx + 8]
    call _print_cstr
    mov rdi, qword ptr [rbx + 8]
    call _str_len
    mov r15, rax
    # dots
    mov rdi, qword ptr [rbx + 32]
    call _str_len
    mov r14, rax
    mov rdi, qword ptr [rbx + 24]
    call _str_len
    add r14, rax
    mov eax, 64
    sub rax, r15
    sub rax, r14
    mov r14, rax
    LSTR rdi, " \033[90m"
    call _print_cstr
4:  cmp r14, 1
    jl 5f
    LSTR rdi, "."
    call _print_cstr
    dec r14
    jmp 4b
5:  LSTR rdi, "\033[0m "
    call _print_cstr
    mov rdi, qword ptr [rbx + 32]
    cmp byte ptr [rdi], 0
    je 6f
    call _print_cstr
    LSTR rdi, " \033[90m›\033[0m "
    call _print_cstr
6:  mov rdi, qword ptr [rbx + 24]
    call _print_cstr
    LSTR rdi, "\n"
    call _print_cstr
    add rbx, ROUTE_SIZE
    jmp 1b
8:  LSTR rdi, "\n                                                        \033[34mShowing ["
    call _print_cstr
    mov rdi, r12
    call _print_uint
    LSTR rdi, "] routes\033[0m\n\n"
    call _print_cstr
    LEAVE
