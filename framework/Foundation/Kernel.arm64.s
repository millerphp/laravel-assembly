// ============================================================================
//  Illuminate\Foundation — Application entry point, HTTP Kernel, Console Kernel
//
//    laravel serve        start the HTTP server (port from APP_PORT)
//    laravel route:list   print the route table
//    laravel view:render <view>   render one view to stdout (tests)
//    laravel tinker | db:sql | migrate* | db:seed   see Console.arm64.s
//
//  _kernel_main is the entry: on macOS, libSystem calls _main in
//  framework/Platform/Darwin.arm64.s (which first moves onto a thread
//  region, see thread.inc); on Linux, _start in
//  framework/Platform/Linux.arm64.s does.
// ============================================================================
.include "laravel.inc"
.include "mem.inc"


SECTION_DATA
.p2align 3
.globl _requests_served, _boot_time
_requests_served: .quad 0
_boot_time:       .quad 0
_listen_port:     .quad 8000
_one:             .long 1
                  .long 0

// ---------------------------------------------------------------------------
FN _kernel_main
    ENTER
    sub sp, sp, #32
    mov x19, x0
    mov x20, x1
    bl _env_load
    bl _mem_boot                    // MEMORY_LIMIT & co. (Support/Chunks)
    bl _AppServiceProvider_boot     // App\Providers\AppServiceProvider::boot()
    mov x0, #0
    bl _time
    STG x0, _boot_time, x9
    cmp x19, #2
    b.lt Lserve
    ldr x21, [x20, #8]
    mov x0, x21
    LSTR x1, "route:list"
    bl _str_cmp_eq
    cbz x0, 1f
    bl _routes_print
    mov x0, #0
    b Lexit
1:  mov x0, x21
    LSTR x1, "view:render"
    bl _str_cmp_eq
    cbz x0, 1f
    cmp x19, #3
    b.lt 2f
    ldr x0, [x20, #16]
    bl _view_render_command
    b Lexit
1:  mov x0, x21
    LSTR x1, "serve"
    bl _str_cmp_eq
    cbnz x0, Lserve
    mov x0, x19                     // tinker, db:sql, migrate*, db:seed
    mov x1, x20
    bl _console_command             // (framework/Foundation/Console.arm64.s)
    tbz x0, #63, Lexit
2:  LSTR x0, "\n  Laravel/Assembly Framework (arm64)\n\n  Usage: laravel [serve|route:list|view:render <view>]\n         laravel tinker --execute=<expr> | db:sql <file|-> | db:dump <file>\n         laravel migrate[:fresh|:rollback|:status] | db:seed\n\n"
    bl _print_cstr
    mov x0, #1
    b Lexit

Lserve:
    bl _threads_config              // MIN/TARGET/MAX_THREADS (Foundation/Threads)
    // port
    LSTR x0, "APP_PORT"
    bl _env
    mov x22, #8000
    cbz x0, 2f
    bl _parse_uint
    cbz x1, 2f
    cbz x0, 2f
    mov x22, x0
2:  STG x22, _listen_port, x9
    // bind address: 127.0.0.1 unless APP_HOST=0.0.0.0
    mov w25, #0x007f
    movk w25, #0x0100, lsl #16      // 127.0.0.1 in network byte order
    LSTR x0, "APP_HOST"
    bl _env
    cbz x0, 3f
    LSTR x2, "0.0.0.0"
    bl _slice_eq_cstr
    cbz x0, 3f
    mov w25, #0
3:  mov x0, #13                     // SIGPIPE
    mov x1, #1                      // SIG_IGN
    bl _signal
    mov x0, #2                      // AF_INET
    mov x1, #1                      // SOCK_STREAM
    mov x2, #0
    bl _socket
    sxtw x23, w0
    tbnz x23, #63, Lfail
    mov x0, x23
    mov x1, #SOL_SOCKET
    mov x2, #SO_REUSEADDR
    LA x3, _one
    mov x4, #4
    bl _setsockopt
    // struct sockaddr_in on the stack
    stp xzr, xzr, [sp]
    mov w9, #SOCKADDR_FAMILY_HALF
    strh w9, [sp]                   // [sin_len,] sin_family = AF_INET
    rev16 w9, w22
    strh w9, [sp, #2]               // sin_port (big endian)
    str w25, [sp, #4]               // sin_addr
    mov x0, x23
    mov x1, sp
    mov x2, #16
    bl _bind
    cmp w0, #0
    b.ne Lfail
    mov x0, x23
    mov x1, #128
    bl _listen
    cmp w0, #0
    b.ne Lfail
    // banner
    LSTR x0, "\n  \033[37;44m INFO \033[0m Server running on [\033[1mhttp://"
    bl _print_cstr
    cbz w25, 4f
    LSTR x0, "127.0.0.1:"
    b 5f
4:  LSTR x0, "0.0.0.0:"
5:  bl _print_cstr
    mov x0, x22
    bl _print_uint
    LSTR x0, "\033[0m].\n\n  \033[90mLaravel/Assembly — native "
    bl _print_cstr
    LA x0, _platform_arch
    bl _print_cstr
    LSTR x0, " "
    bl _print_cstr
    LA x0, _platform_format
    bl _print_cstr
    LSTR x0, " for "
    bl _print_cstr
    LA x0, _platform_os
    bl _print_cstr
    LSTR x0, ", no PHP was harmed.\n  Press Ctrl+C to stop the server\033[0m\n\n"
    bl _print_cstr

    bl _threads_banner
    mov x0, x23
    bl _threads_serve               // the pool (Foundation/Threads) until SIGINT/SIGTERM
    b Lexit

Lfail:
    LSTR x0, "\n  \033[37;41m ERROR \033[0m Failed to listen on port "
    bl _print_cstr
    LDG x0, _listen_port
    bl _print_uint
    LSTR x0, " (is it already in use?)\n\n"
    bl _print_cstr
    mov x0, #1
Lexit:
    mov x19, x0
    bl _mem_debug_line              // MEMORY_DEBUG: the memory counters
    mov x0, x19
    add sp, sp, #32
    LEAVE

// ---------------------------------------------------------------------------
//  Illuminate\Foundation\Http\Kernel::handle()
// ---------------------------------------------------------------------------
//  A fatal memory error (PHP's "Allowed memory size of N bytes exhausted")
//  unwinds to the _mem_catch here: it is logged on stderr and the request
//  gets the 500 page, as Laravel's HandleExceptions::handleShutdown renders
//  a FatalError (APP_DEBUG off).
FN _http_handle
    ENTER
    sub sp, sp, #MEMJMP_SIZE
    mov x19, x0
    mov x0, #8                      // CLOCK_UPTIME_RAW
    bl _clock_gettime_nsec_np
    mov x20, x0
    bl _arena_reset
    bl _response_reset
    bl _view_reset
    bl _session_reset
    TSTG xzr, T_route_param_count, x9
    TSTG xzr, T_current_route, x9
    TSTG xzr, T_req_method_len, x9
    TSTG xzr, T_req_path_len, x9
    TSTG xzr, T_req_is_head, x9
    mov x0, sp
    bl _mem_catch
    cbnz x0, 7f
    mov x0, x19
    bl _request_read
    cmp x0, #0
    b.le 8f
    bl _request_parse
    cbnz x0, 1f
    mov x0, #400
    bl _abort
    b 2f
1:  bl _view_share_defaults
    bl _kernel_dispatch
    bl _session_finish              // Set-Cookie, when the browser needs the id
2:  bl _mem_uncatch
    mov x0, x19
    bl _response_send
    LA x0, _requests_served         // shared by every worker
    mov x1, #1
    bl _atomic_add
    mov x0, x20
    bl _log_request
    bl _mem_debug_line
9:  add sp, sp, #MEMJMP_SIZE
    LEAVE
8:  bl _mem_uncatch
    b 9b
    // out of memory: log it, then the 500 page on a fresh arena
7:  bl _mem_fatal_log
    bl _arena_reset
    bl _response_reset
    bl _view_reset
    mov x0, sp
    bl _mem_catch
    cbnz x0, 6f
    mov x0, #500
    bl _abort
    b 2b
6:  bl _response_clear              // the error page itself ran out
    mov x0, #500
    bl _response_status
    LSTR x0, "500 | Internal Server Error"
    bl _echo_cstr
    b 2b

// Variables every view sees, like View::share() in a service provider.
FN _view_share_defaults
    ENTER
    LSTR x0, "APP_NAME"
    LSTR x1, "Laravel"
    bl _env_or
    mov x2, x1
    mov x1, x0
    LSTR x0, "app_name"
    bl _view_with
    LA x1, _platform_arch           // where this binary runs, for the views
    LSTR x0, "platform_arch"
    bl _view_with_cstr
    LA x1, _platform_os
    LSTR x0, "platform_os"
    bl _view_with_cstr
    LA x1, _platform_format
    LSTR x0, "platform_format"
    bl _view_with_cstr
    LSTR x0, "errors"               // ShareErrorsFromSession: the ViewErrorBag
    mov x1, #V_OBJECT
    mov x2, #OBJ_ERRORS
    mov x3, #0
    bl _view_with_value
    bl _view_share_mark             // the above are View::share() data: visible in every view
    LEAVE

// `laravel view:render <view>` — render a view to stdout, outside any request.
// Used by tests/blade/run.sh; VIEW_PATH can point it at another view root.
// Exit status 1 when the view is missing or rendering fails (status >= 500).
// The session has the oracle's fixed CSRF token and the state in
// $BLADE_STATE (_session_fake).
FN _view_render_command
    ENTER
    sub sp, sp, #MEMJMP_SIZE
    mov x19, x0                     // view name (cstr)
    bl _arena_reset
    bl _response_reset
    bl _view_reset
    bl _session_reset
    bl _session_fake
    mov x0, sp
    bl _mem_catch
    cbnz x0, 7f
    bl _view_share_defaults
    mov x0, x19
    bl _view
    bl _mem_uncatch
    TLDG x0, T_res_buf
    TLDG x1, T_res_len
    bl _print
    TLDG x9, T_res_status
    cmp x9, #500
    cset x0, hs
    b 9f
    // a fatal memory error: PHP's message as the CLI displays it
    // (display_errors=STDOUT); what the view rendered so far was in an
    // output buffer, which PHP discards after running out of memory
    // (php_request_shutdown), so it is dropped here too; exit status 255
7:  LSTR x0, "\nFatal error: "
    bl _print_cstr
    bl _mem_fatal_message
    bl _print
    LSTR x0, "\n"
    bl _print_cstr
    mov x0, #255
9:  add sp, sp, #MEMJMP_SIZE
    LEAVE

// Send the request through the global middleware, then the router; a
// matched route runs its group's middleware (_web_middleware: session, CSRF)
// before the controller.
FN _kernel_dispatch
    ENTER
    LA x19, _app_middleware
1:  ldr x9, [x19], #8
    cbz x9, 2f
    blr x9
    cbnz x0, 9f                     // middleware short-circuited
    b 1b
2:  bl _router_match
    cbz x0, 3f
    mov x19, x0
    bl _web_middleware
    cbnz x0, 9f
    mov x0, x19
    bl _router_dispatch
    b 9f
3:  mov x20, x1                     // method mismatch?
    LSTR x0, "GET"
    bl _request_method_is
    TLDG x9, T_req_is_head
    orr x0, x0, x9
    cbz x0, 4f
    bl _serve_static
    cbnz x0, 9f
4:  mov x0, #404
    cbz x20, 5f
    mov x0, #405
5:  bl _abort
9:  LEAVE

// bool _serve_static() — files under public/
FN _serve_static
    ENTER
    TLDG x19, T_req_path
    TLDG x20, T_req_path_len
    cmp x20, #2
    b.lo 8f
    mov x0, x19
    mov x1, x20
    LSTR x2, ".."
    bl _mem_find_cstr
    tbz x0, #63, 8f
    add x0, x20, #8
    bl _arena_alloc
    cbz x0, 8f
    mov x21, x0
    LSTR x1, "public"
    bl _buf_cstr
    mov x1, x19
    mov x2, x20
    bl _mem_copy
    strb wzr, [x0]
    mov x0, x21
    bl _file_read
    cbz x0, 8f
    bl _echo
    // MIME type by extension
    LA x21, l_mime_table
1:  ldp x2, x22, [x21], #16
    cbz x2, 2f
    mov x0, x19
    mov x1, x20
    bl _slice_ends_cstr
    cbz x0, 1b
    mov x0, x22
    b 3f
2:  LSTR x0, "application/octet-stream"
3:  bl _response_type
    mov x0, #1
    LEAVE
8:  mov x0, #0
    LEAVE

// ---------------------------------------------------------------------------
//  Request log line, `php artisan serve` style
// ---------------------------------------------------------------------------
FN _log_request
    ENTER
    sub sp, sp, #96
    mov x21, x0
    mov x0, #8
    bl _clock_gettime_nsec_np
    sub x21, x0, x21                // elapsed ns
    mov x0, sp
    bl _time
    mov x0, sp
    add x1, sp, #16
    bl _localtime_r
    TLA x19, T_log_buf
    mov x0, x19
    LSTR x1, "  \033[90m"
    bl _buf_cstr
    ldr w1, [sp, #36]               // tm_year
    add x1, x1, #1900
    bl _buf_uint
    mov w9, #45
    strb w9, [x0], #1
    ldr w1, [sp, #32]               // tm_mon
    add x1, x1, #1
    bl _buf_uint2
    mov w9, #45
    strb w9, [x0], #1
    ldr w1, [sp, #28]               // tm_mday
    bl _buf_uint2
    mov w9, #32
    strb w9, [x0], #1
    ldr w1, [sp, #24]               // tm_hour
    bl _buf_uint2
    mov w9, #58
    strb w9, [x0], #1
    ldr w1, [sp, #20]               // tm_min
    bl _buf_uint2
    mov w9, #58
    strb w9, [x0], #1
    ldr w1, [sp, #16]               // tm_sec
    bl _buf_uint2
    LSTR x1, "\033[0m "
    bl _buf_cstr
    TLDG x1, T_req_method
    TLDG x2, T_req_method_len
    cmp x2, #10
    b.hi 1f
    mov x22, x2
    bl _mem_copy
    b 2f
1:  mov x22, #0
2:  mov w9, #32
    strb w9, [x0], #1
    TLDG x1, T_req_path
    TLDG x2, T_req_path_len
    mov x9, #120
    cmp x2, x9
    csel x2, x2, x9, lo
    add x22, x22, x2
    bl _mem_copy
    LSTR x1, " \033[90m"
    bl _buf_cstr
    mov x9, #64
    sub x22, x9, x22
    mov w9, #46
3:  cmp x22, #1
    b.lt 4f
    strb w9, [x0], #1
    sub x22, x22, #1
    b 3b
4:  TLDG x23, T_res_status
    LSTR x1, "\033[0m \033[32m"
    cmp x23, #300
    b.lo 5f
    LSTR x1, "\033[0m \033[36m"
    cmp x23, #400
    b.lo 5f
    LSTR x1, "\033[0m \033[33m"
    cmp x23, #500
    b.lo 5f
    LSTR x1, "\033[0m \033[31m"
5:  bl _buf_cstr
    mov x1, x23
    bl _buf_uint
    LSTR x1, "\033[0m \033[90m~ "
    bl _buf_cstr
    mov x9, #1000
    udiv x21, x21, x9               // µs
    udiv x1, x21, x9                // ms
    msub x22, x1, x9, x21           // µs remainder
    bl _buf_uint
    mov w9, #46
    strb w9, [x0], #1
    mov x9, #10
    udiv x1, x22, x9
    bl _buf_uint2
    LSTR x1, "ms\033[0m\n"
    bl _buf_cstr
    sub x20, x0, x19
    LA x0, _log_mutex               // one line at a time across threads
    bl _mutex_lock
    mov x0, x19
    mov x1, x20
    bl _print
    LA x0, _log_mutex
    bl _mutex_unlock
    add sp, sp, #96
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
