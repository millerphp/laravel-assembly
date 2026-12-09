// ============================================================================
//  Illuminate\Routing\Router — matches "/posts/{slug}" style URIs
//  Route table is built by the Route_get / Route_post macros in routes/web.s
//  Entry layout (40 bytes): method, uri, handler, action, name
// ============================================================================
.include "laravel.inc"

.equ MAX_PARAMS, 4

SECTION_DATA
.p2align 3
.globl _route_params, _route_param_count, _current_route
_route_param_count: .quad 0
_current_route:     .quad 0
// each param: name ptr, name len, value ptr, value len
_route_params:      .space MAX_PARAMS * 32

// bool _route_match_uri(pattern_cstr, path, len) — fills _route_params
FN _route_match_uri
    LA x9, _route_params
    mov x10, #0                     // param count
    mov x3, x0                      // pattern cursor
    mov x4, x1                      // path cursor
    add x5, x1, x2                  // path end
1:  ldrb w6, [x3]
    cbz w6, 8f
    cmp w6, #123                    // '{'
    b.eq 3f
    cmp x4, x5
    b.hs 9f
    ldrb w7, [x4]
    cmp w6, w7
    b.ne 9f
    add x3, x3, #1
    add x4, x4, #1
    b 1b
3:  add x3, x3, #1
    mov x11, x3                     // name start
4:  ldrb w6, [x3]
    cbz w6, 9f
    cmp w6, #125                    // '}'
    b.eq 5f
    add x3, x3, #1
    b 4b
5:  sub x12, x3, x11                // name len
    add x3, x3, #1
    mov x13, x4                     // value start
6:  cmp x4, x5
    b.hs 7f
    ldrb w7, [x4]
    cmp w7, #47
    b.eq 7f
    add x4, x4, #1
    b 6b
7:  cmp x4, x13
    b.eq 9f                         // empty segment never matches
    cmp x10, #MAX_PARAMS
    b.hs 1b
    lsl x14, x10, #5
    add x14, x9, x14
    stp x11, x12, [x14]
    sub x15, x4, x13
    stp x13, x15, [x14, #16]
    add x10, x10, #1
    b 1b
8:  cmp x4, x5
    b.ne 9f
    STG x10, _route_param_count, x11
    mov x0, #1
    ret
9:  mov x0, #0
    ret

// (entry, method_mismatch) _router_match() — after method spoofing: a POST
// form's _method field (PUT, PATCH, DELETE) becomes the request method
FN _router_match
    ENTER
    bl _request_spoof_method
    LA x19, _routes
    mov x20, #0                     // saw a URI match with another method
1:  ldr x0, [x19]
    cbz x0, 8f
    ldr x0, [x19, #8]
    LDG x1, _req_path
    LDG x2, _req_path_len
    bl _route_match_uri
    cbz x0, 5f
    ldr x0, [x19]
    bl _request_method_is
    cbnz x0, 7f
    // GET routes also answer HEAD
    LDG x9, _req_is_head
    cbz x9, 4f
    ldr x0, [x19]
    LSTR x1, "GET"
    bl _str_cmp_eq
    cbnz x0, 7f
4:  mov x20, #1
5:  add x19, x19, #ROUTE_SIZE
    b 1b
7:  STG x19, _current_route, x9
    LA x21, _route_params           // decode captured values
    LDG x22, _route_param_count
71: cbz x22, 72f
    ldp x0, x1, [x21, #16]
    bl _url_decode_path
    stp x0, x1, [x21, #16]
    add x21, x21, #32
    sub x22, x22, #1
    b 71b
72: mov x0, x19
    mov x1, #0
    LEAVE
8:  mov x0, #0
    mov x1, x20
    LEAVE

// bool _str_cmp_eq(cstr a, cstr b)
FN _str_cmp_eq
1:  ldrb w2, [x0], #1
    ldrb w3, [x1], #1
    cmp w2, w3
    b.ne 2f
    cbnz w2, 1b
    mov x0, #1
    ret
2:  mov x0, #0
    ret

// (ptr, len) _route_param(name_cstr) — $request->route('slug')
FN _route_param
    ENTER
    mov x19, x0
    LA x20, _route_params
    LDG x21, _route_param_count
1:  cbz x21, 8f
    ldp x0, x1, [x20]
    mov x2, x19
    bl _slice_eq_cstr
    cbnz x0, 2f
    add x20, x20, #32
    sub x21, x21, #1
    b 1b
2:  ldp x0, x1, [x20, #16]
    LEAVE
8:  mov x0, #0
    mov x1, #0
    LEAVE

// void _router_dispatch(entry) — calls the controller action with route
// parameters as (ptr,len) argument pairs: show($slug) => x0=ptr, x1=len
FN _router_dispatch
    ENTER
    ldr x19, [x0, #16]
    LA x9, _route_params
    ldp x0, x1, [x9, #16]
    ldp x2, x3, [x9, #48]
    ldp x4, x5, [x9, #80]
    ldp x6, x7, [x9, #112]
    blr x19
    LEAVE

// void _routes_print() — `artisan route:list`
FN _routes_print
    ENTER
    LSTR x0, "\n"
    bl _print_cstr
    LA x19, _routes
    mov x20, #0
1:  ldr x21, [x19]
    cbz x21, 8f
    add x20, x20, #1
    LSTR x0, "  \033[33m"
    bl _print_cstr
    mov x0, x21
    LSTR x1, "GET"
    bl _str_cmp_eq
    cbz x0, 2f
    LSTR x0, "GET|HEAD  "
    bl _print_cstr
    b 3f
2:  mov x0, x21
    bl _print_cstr
    mov x0, x21
    bl _str_len
    mov x22, #10
    sub x22, x22, x0
    bl 50f
3:  LSTR x0, "\033[0m"
    bl _print_cstr
    ldr x0, [x19, #8]
    bl _print_cstr
    ldr x0, [x19, #8]
    bl _str_len
    mov x23, x0
    // dots
    ldr x0, [x19, #32]
    bl _str_len
    mov x24, x0
    ldr x0, [x19, #24]
    bl _str_len
    add x24, x24, x0
    mov x22, #64
    sub x22, x22, x23
    sub x22, x22, x24
    LSTR x0, " \033[90m"
    bl _print_cstr
4:  cmp x22, #1
    b.lt 5f
    LSTR x0, "."
    bl _print_cstr
    sub x22, x22, #1
    b 4b
5:  LSTR x0, "\033[0m "
    bl _print_cstr
    ldr x0, [x19, #32]
    ldrb w9, [x0]
    cbz w9, 6f
    bl _print_cstr
    LSTR x0, " \033[90m›\033[0m "
    bl _print_cstr
6:  ldr x0, [x19, #24]
    bl _print_cstr
    LSTR x0, "\n"
    bl _print_cstr
    add x19, x19, #ROUTE_SIZE
    b 1b
8:  LSTR x0, "\n                                                        \033[34mShowing ["
    bl _print_cstr
    mov x0, x20
    bl _print_uint
    LSTR x0, "] routes\033[0m\n\n"
    bl _print_cstr
    LEAVE
    // pad helper: prints x22 spaces (clobbers x22, x0)
50: stp x29, x30, [sp, #-16]!
51: cmp x22, #1
    b.lt 52f
    LSTR x0, " "
    bl _print_cstr
    sub x22, x22, #1
    b 51b
52: ldp x29, x30, [sp], #16
    ret
