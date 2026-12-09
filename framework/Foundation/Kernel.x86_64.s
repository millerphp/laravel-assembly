# ============================================================================
#  Illuminate\Foundation — Application entry point, HTTP Kernel, Console Kernel
#  (x86-64 port of Kernel.arm64.s)
#
#    laravel serve        start the HTTP server (port from APP_PORT)
#    laravel route:list   print the route table
#    laravel view:render <view>   render one view to stdout (tests)
#
#  _start in framework/Platform/Linux.x86_64.s calls _main(argc, argv).
# ============================================================================
.include "laravel.inc"

BSS _log_buf, 2048, 4

SECTION_DATA
.p2align 3
.globl _requests_served, _boot_time
_requests_served: .quad 0
_boot_time:       .quad 0
_listen_port:     .quad 8000
_one:             .long 1
                  .long 0
_recv_timeout:    .quad 5, 0                    # struct timeval { 5s, 0us }

# ---------------------------------------------------------------------------
# int _main(argc, argv)
#   rbx argc, later the bind address     r12 argv, later the client fd
#   r13 argv[1]                          r14 port      r15 listening socket
#   [rsp .. rsp+16) struct sockaddr_in
# ---------------------------------------------------------------------------
FN _main
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    call _env_load
    call _AppServiceProvider_boot           # App\Providers\AppServiceProvider::boot()
    xor edi, edi
    call _time
    STG rax, _boot_time
    cmp rbx, 2
    jl Lserve
    mov r13, qword ptr [r12 + 8]
    mov rdi, r13
    LSTR rsi, "route:list"
    call _str_cmp_eq
    test rax, rax
    jz 1f
    call _routes_print
    xor eax, eax
    jmp Lexit
1:  mov rdi, r13
    LSTR rsi, "view:render"
    call _str_cmp_eq
    test rax, rax
    jz 1f
    cmp rbx, 3
    jl 2f
    mov rdi, qword ptr [r12 + 16]
    call _view_render_command
    jmp Lexit
1:  mov rdi, r13
    LSTR rsi, "serve"
    call _str_cmp_eq
    test rax, rax
    jnz Lserve
2:  LSTR rdi, "\n  Laravel/Assembly Framework (x86_64)\n\n  Usage: laravel [serve|route:list|view:render <view>]\n\n"
    call _print_cstr
    mov eax, 1
    jmp Lexit

Lserve:
    # port
    LSTR rdi, "APP_PORT"
    call _env
    mov r14d, 8000
    test rax, rax
    jz 2f
    mov rdi, rax
    mov rsi, rdx
    call _parse_uint
    test rdx, rdx
    jz 2f
    test rax, rax
    jz 2f
    mov r14, rax
2:  STG r14, _listen_port
    # bind address: 127.0.0.1 unless APP_HOST=0.0.0.0
    mov ebx, 0x0100007f                     # 127.0.0.1 in network byte order
    LSTR rdi, "APP_HOST"
    call _env
    test rax, rax
    jz 3f
    mov rdi, rax
    mov rsi, rdx
    LSTR rdx, "0.0.0.0"
    call _slice_eq_cstr
    test rax, rax
    jz 3f
    xor ebx, ebx
3:  mov edi, 13                             # SIGPIPE
    mov esi, 1                              # SIG_IGN
    call _signal
    mov edi, 2                              # AF_INET
    mov esi, 1                              # SOCK_STREAM
    xor edx, edx
    call _socket
    movsxd r15, eax
    test r15, r15
    js Lfail
    mov rdi, r15
    mov esi, SOL_SOCKET
    mov edx, SO_REUSEADDR
    LA rcx, _one
    mov r8d, 4
    call _setsockopt
    # struct sockaddr_in on the stack
    mov qword ptr [rsp], 0
    mov qword ptr [rsp + 8], 0
    mov word ptr [rsp], SOCKADDR_FAMILY_HALF    # sin_family = AF_INET
    mov eax, r14d
    xchg al, ah
    mov word ptr [rsp + 2], ax              # sin_port (big endian)
    mov dword ptr [rsp + 4], ebx            # sin_addr
    mov rdi, r15
    mov rsi, rsp
    mov edx, 16
    call _bind
    test eax, eax
    jnz Lfail
    mov rdi, r15
    mov esi, 128
    call _listen
    test eax, eax
    jnz Lfail
    # banner
    LSTR rdi, "\n  \033[37;44m INFO \033[0m Server running on [\033[1mhttp://"
    call _print_cstr
    test ebx, ebx
    jz 4f
    LSTR rdi, "127.0.0.1:"
    jmp 5f
4:  LSTR rdi, "0.0.0.0:"
5:  call _print_cstr
    mov rdi, r14
    call _print_uint
    LSTR rdi, "\033[0m].\n\n  \033[90mLaravel/Assembly — native "
    call _print_cstr
    LA rdi, _platform_arch
    call _print_cstr
    LSTR rdi, " "
    call _print_cstr
    LA rdi, _platform_format
    call _print_cstr
    LSTR rdi, " for "
    call _print_cstr
    LA rdi, _platform_os
    call _print_cstr
    LSTR rdi, ", no PHP was harmed.\n  Press Ctrl+C to stop the server\033[0m\n\n"
    call _print_cstr

Laccept:
    mov rdi, r15
    xor esi, esi
    xor edx, edx
    call _accept
    movsxd r12, eax
    test r12, r12
    js Laccept
    mov rdi, r12
    mov esi, SOL_SOCKET
    mov edx, SO_RCVTIMEO
    LA rcx, _recv_timeout
    mov r8d, 16
    call _setsockopt
    # (no SO_NOSIGPIPE on Linux: _main ignores SIGPIPE instead)
    mov rdi, r12
    call _http_handle
    mov rdi, r12
    call _close
    jmp Laccept

Lfail:
    LSTR rdi, "\n  \033[37;41m ERROR \033[0m Failed to listen on port "
    call _print_cstr
    LDG rdi, _listen_port
    call _print_uint
    LSTR rdi, " (is it already in use?)\n\n"
    call _print_cstr
    mov eax, 1
Lexit:
    LEAVE

# ---------------------------------------------------------------------------
#  Illuminate\Foundation\Http\Kernel::handle()
#    rbx client fd, r12 start time (ns)
# ---------------------------------------------------------------------------
FN _http_handle
    ENTER
    mov rbx, rdi
    mov edi, 8                              # clock id (ignored on Linux)
    call _clock_gettime_nsec_np
    mov r12, rax
    call _arena_reset
    call _response_reset
    call _view_reset
    call _session_reset
    mov qword ptr [rip + _route_param_count], 0
    mov qword ptr [rip + _current_route], 0
    mov qword ptr [rip + _req_method_len], 0
    mov qword ptr [rip + _req_path_len], 0
    mov qword ptr [rip + _req_is_head], 0
    mov rdi, rbx
    call _request_read
    test rax, rax
    jle 9f
    call _request_parse
    test rax, rax
    jnz 1f
    mov edi, 400
    call _abort
    jmp 2f
1:  call _view_share_defaults
    call _kernel_dispatch
    call _session_finish                    # Set-Cookie, when the browser needs the id
2:  mov rdi, rbx
    call _response_send
    inc qword ptr [rip + _requests_served]
    mov rdi, r12
    call _log_request
9:  LEAVE

# Variables every view sees, like View::share() in a service provider.
FN _view_share_defaults
    ENTER
    LSTR rdi, "APP_NAME"
    LSTR rsi, "Laravel"
    call _env_or
    mov rsi, rax                            # rdx = len already
    LSTR rdi, "app_name"
    call _view_with
    LA rsi, _platform_arch                  # where this binary runs, for the views
    LSTR rdi, "platform_arch"
    call _view_with_cstr
    LA rsi, _platform_os
    LSTR rdi, "platform_os"
    call _view_with_cstr
    LA rsi, _platform_format
    LSTR rdi, "platform_format"
    call _view_with_cstr
    LSTR rdi, "errors"                      # ShareErrorsFromSession: the ViewErrorBag
    mov esi, V_OBJECT
    mov edx, OBJ_ERRORS
    xor ecx, ecx
    call _view_with_value
    call _view_share_mark                   # the above are View::share() data: visible in every view
    LEAVE

# `laravel view:render <view>` — render a view to stdout, outside any request.
# Used by tests/blade/run.sh; VIEW_PATH can point it at another view root.
# Exit status 1 when the view is missing or rendering fails (status >= 500).
# The session has the oracle's fixed CSRF token and the state in
# $BLADE_STATE (_session_fake).
FN _view_render_command
    ENTER
    mov rbx, rdi                            # view name (cstr)
    call _arena_reset
    call _response_reset
    call _view_reset
    call _session_reset
    call _session_fake
    call _view_share_defaults
    mov rdi, rbx
    call _view
    LA rdi, _res_body
    LDG rsi, _res_len
    call _print
    xor eax, eax
    cmp qword ptr [rip + _res_status], 500
    setae al
    LEAVE

# Send the request through the global middleware, then the router; a
# matched route runs its group's middleware (_web_middleware: session, CSRF)
# before the controller.
#   rbx middleware cursor (then the matched route), r12 "URI matched with another method"
FN _kernel_dispatch
    ENTER
    LA rbx, _app_middleware
1:  mov rax, qword ptr [rbx]
    add rbx, 8
    test rax, rax
    jz 2f
    call rax
    test rax, rax
    jnz 9f                                  # middleware short-circuited
    jmp 1b
2:  call _router_match
    test rax, rax
    jz 3f
    mov rbx, rax
    call _web_middleware
    test rax, rax
    jnz 9f
    mov rdi, rbx
    call _router_dispatch
    jmp 9f
3:  mov r12, rdx                            # method mismatch?
    LSTR rdi, "GET"
    call _request_method_is
    or rax, qword ptr [rip + _req_is_head]
    jz 4f
    call _serve_static
    test rax, rax
    jnz 9f
4:  mov edi, 404
    test r12, r12
    jz 5f
    mov edi, 405
5:  call _abort
9:  LEAVE

# bool _serve_static() — files under public/
#   rbx path, r12 path len, r13 path buffer / mime cursor, r14 mime type
FN _serve_static
    ENTER
    LDG rbx, _req_path
    LDG r12, _req_path_len
    cmp r12, 2
    jb 8f
    mov rdi, rbx
    mov rsi, r12
    LSTR rdx, ".."
    call _mem_find_cstr
    test rax, rax
    jns 8f
    lea rdi, [r12 + 8]
    call _arena_alloc
    test rax, rax
    jz 8f
    mov r13, rax
    mov rdi, rax
    LSTR rsi, "public"
    call _buf_cstr
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r12
    call _mem_copy
    mov byte ptr [rax], 0
    mov rdi, r13
    call _file_read
    test rax, rax
    jz 8f
    mov rdi, rax
    mov rsi, rdx
    call _echo
    # MIME type by extension
    LA r13, l_mime_table
1:  mov rdx, qword ptr [r13]
    mov r14, qword ptr [r13 + 8]
    add r13, 16
    test rdx, rdx
    jz 2f
    mov rdi, rbx
    mov rsi, r12
    call _slice_ends_cstr
    test rax, rax
    jz 1b
    mov rdi, r14
    jmp 3f
2:  LSTR rdi, "application/octet-stream"
3:  call _response_type
    mov eax, 1
    LEAVE
8:  xor eax, eax
    LEAVE

# ---------------------------------------------------------------------------
#  Request log line, `php artisan serve` style
#    rbx _log_buf, r12 elapsed ns, r13 cursor, r14 column count / µs rest,
#    r15 status; [rsp] time_t, [rsp+16] struct tm
# ---------------------------------------------------------------------------
FN _log_request
    ENTER 80
    mov r12, rdi
    mov edi, 8
    call _clock_gettime_nsec_np
    sub rax, r12
    mov r12, rax                            # elapsed ns
    mov rdi, rsp
    call _time
    mov rdi, rsp
    lea rsi, [rsp + 16]
    call _localtime_r
    LA rbx, _log_buf
    mov rdi, rbx
    LSTR rsi, "  \033[90m"
    call _buf_cstr
    mov esi, dword ptr [rsp + 36]           # tm_year
    add rsi, 1900
    mov rdi, rax
    call _buf_uint
    mov byte ptr [rax], 45
    lea rdi, [rax + 1]
    mov esi, dword ptr [rsp + 32]           # tm_mon
    inc rsi
    call _buf_uint2
    mov byte ptr [rax], 45
    lea rdi, [rax + 1]
    mov esi, dword ptr [rsp + 28]           # tm_mday
    call _buf_uint2
    mov byte ptr [rax], 32
    lea rdi, [rax + 1]
    mov esi, dword ptr [rsp + 24]           # tm_hour
    call _buf_uint2
    mov byte ptr [rax], 58
    lea rdi, [rax + 1]
    mov esi, dword ptr [rsp + 20]           # tm_min
    call _buf_uint2
    mov byte ptr [rax], 58
    lea rdi, [rax + 1]
    mov esi, dword ptr [rsp + 16]           # tm_sec
    call _buf_uint2
    mov rdi, rax
    LSTR rsi, "\033[0m "
    call _buf_cstr
    LDG rsi, _req_method
    LDG rdx, _req_method_len
    cmp rdx, 10
    ja 1f
    mov r14, rdx
    mov rdi, rax
    call _mem_copy
    jmp 2f
1:  xor r14d, r14d
2:  mov byte ptr [rax], 32
    lea rdi, [rax + 1]
    LDG rsi, _req_path
    LDG rdx, _req_path_len
    mov ecx, 120
    cmp rdx, rcx
    cmovae rdx, rcx
    add r14, rdx
    call _mem_copy
    mov rdi, rax
    LSTR rsi, " \033[90m"
    call _buf_cstr
    mov ecx, 64
    sub rcx, r14
3:  cmp rcx, 1
    jl 4f
    mov byte ptr [rax], 46
    inc rax
    dec rcx
    jmp 3b
4:  LDG r15, _res_status
    LSTR rsi, "\033[0m \033[32m"
    cmp r15, 300
    jb 5f
    LSTR rsi, "\033[0m \033[36m"
    cmp r15, 400
    jb 5f
    LSTR rsi, "\033[0m \033[33m"
    cmp r15, 500
    jb 5f
    LSTR rsi, "\033[0m \033[31m"
5:  mov rdi, rax
    call _buf_cstr
    mov rdi, rax
    mov rsi, r15
    call _buf_uint
    mov rdi, rax
    LSTR rsi, "\033[0m \033[90m~ "
    call _buf_cstr
    mov r13, rax
    mov rax, r12
    xor edx, edx
    mov ecx, 1000
    div rcx                                 # µs
    xor edx, edx
    div rcx                                 # ms, rdx = µs remainder
    mov r14, rdx
    mov rdi, r13
    mov rsi, rax
    call _buf_uint
    mov byte ptr [rax], 46
    lea r13, [rax + 1]
    mov rax, r14
    xor edx, edx
    mov ecx, 10
    div rcx
    mov rdi, r13
    mov rsi, rax
    call _buf_uint2
    mov rdi, rax
    LSTR rsi, "ms\033[0m\n"
    call _buf_cstr
    mov rsi, rax
    sub rsi, rbx
    mov rdi, rbx
    call _print
    LEAVE

SECTION_CSTRING
m_css:  .asciz ".css"
m_js:   .asciz ".js"
m_svg:  .asciz ".svg"
m_png:  .asciz ".png"
m_ico:  .asciz ".ico"
m_txt:  .asciz ".txt"
m_html: .asciz ".html"
m_json: .asciz ".json"
t_css:  .asciz "text/css; charset=UTF-8"
t_js:   .asciz "text/javascript; charset=UTF-8"
t_svg:  .asciz "image/svg+xml"
t_png:  .asciz "image/png"
t_ico:  .asciz "image/x-icon"
t_txt:  .asciz "text/plain; charset=UTF-8"
t_html: .asciz "text/html; charset=UTF-8"
t_json: .asciz "application/json"

SECTION_CONST
.p2align 3
l_mime_table:
    .quad m_css, t_css, m_js, t_js, m_svg, t_svg, m_png, t_png
    .quad m_ico, t_ico, m_txt, t_txt, m_html, t_html, m_json, t_json
    .quad 0, 0
