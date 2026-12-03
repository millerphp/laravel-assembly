// ============================================================================
//  Illuminate\Http\Response — body buffer, status, headers, redirects, abort()
// ============================================================================
.include "laravel.inc"

.equ RES_CAP, 0x200000              // 2 MiB body
.zerofill __DATA,__bss,_res_body,RES_CAP,4
.zerofill __DATA,__bss,_res_hdr,8192,4

.section __DATA,__data
.p2align 3
.globl _res_status, _res_len
_res_status:  .quad 200
_res_len:     .quad 0
_res_ctype:   .quad 0
_res_loc:     .quad 0
_res_loc_len: .quad 0

.section __TEXT,__cstring,cstring_literals
l_ctype_html: .asciz "text/html; charset=UTF-8"

// void _response_reset()
FN _response_reset
    mov x9, #200
    STG x9, _res_status, x10
    STG xzr, _res_len, x10
    STG xzr, _res_loc, x10
    STG xzr, _res_loc_len, x10
    LA x9, l_ctype_html
    STG x9, _res_ctype, x10
    ret

// void _response_status(code)
FN _response_status
    STG x0, _res_status, x9
    ret

// void _response_type(cstr)
FN _response_type
    STG x0, _res_ctype, x9
    ret

// void _response_clear() — discard body written so far
FN _response_clear
    STG xzr, _res_len, x9
    ret

// void _echo(ptr, len) — append raw bytes to the response body
FN _echo
    LA x9, _res_len
    ldr x10, [x9]
    add x11, x10, x1
    mov x12, #RES_CAP
    cmp x11, x12
    b.hi 9f
    str x11, [x9]
    LA x12, _res_body
    add x12, x12, x10
    cbz x1, 9f
1:  ldrb w3, [x0], #1
    strb w3, [x12], #1
    subs x1, x1, #1
    b.ne 1b
9:  ret

// void _echo_cstr(cstr)
FN _echo_cstr
    mov x9, x0
1:  ldrb w10, [x9], #1
    cbnz w10, 1b
    sub x1, x9, x0
    sub x1, x1, #1
    b _echo

// void _echo_uint(n)
FN _echo_uint
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    add x1, sp, #16
    bl _uint_to_str
    mov x1, x0
    add x0, sp, #16
    bl _echo
    ldp x29, x30, [sp], #48
    ret

// void _echo_e(ptr, len) — {{ }} : htmlspecialchars(ENT_QUOTES)
FN _echo_e
    LA x9, _res_len
    ldr x10, [x9]
    LA x12, _res_body
    mov x13, #RES_CAP
    sub x13, x13, #8
1:  cbz x1, 9f
    cmp x10, x13
    b.hs 9f
    ldrb w3, [x0], #1
    sub x1, x1, #1
    cmp w3, #38
    b.eq 10f
    cmp w3, #60
    b.eq 11f
    cmp w3, #62
    b.eq 12f
    cmp w3, #34
    b.eq 13f
    cmp w3, #39
    b.eq 14f
    strb w3, [x12, x10]
    add x10, x10, #1
    b 1b
10: LSTR x14, "&amp;"
    b 20f
11: LSTR x14, "&lt;"
    b 20f
12: LSTR x14, "&gt;"
    b 20f
13: LSTR x14, "&quot;"
    b 20f
14: LSTR x14, "&#039;"
20: ldrb w3, [x14], #1
    cbz w3, 1b
    strb w3, [x12, x10]
    add x10, x10, #1
    b 20b
9:  str x10, [x9]
    ret

// void _echo_json(ptr, len) — a JSON string literal, quoted and escaped
FN _echo_json
    LA x9, _res_len
    ldr x10, [x9]
    LA x12, _res_body
    mov x13, #RES_CAP
    sub x13, x13, #16
    cmp x10, x13
    b.hs 9f
    mov w3, #34
    strb w3, [x12, x10]
    add x10, x10, #1
1:  cbz x1, 8f
    cmp x10, x13
    b.hs 8f
    ldrb w3, [x0], #1
    sub x1, x1, #1
    cmp w3, #34
    b.eq 2f
    cmp w3, #92
    b.eq 2f
    cmp w3, #10
    b.eq 3f
    cmp w3, #32
    b.lo 4f
    strb w3, [x12, x10]
    add x10, x10, #1
    b 1b
2:  mov w4, #92                     // \" or \\
    strb w4, [x12, x10]
    add x10, x10, #1
    strb w3, [x12, x10]
    add x10, x10, #1
    b 1b
3:  mov w4, #92                     // \n
    strb w4, [x12, x10]
    add x10, x10, #1
    mov w4, #110
    strb w4, [x12, x10]
    add x10, x10, #1
    b 1b
4:  mov w4, #32                     // other control chars -> space
    strb w4, [x12, x10]
    add x10, x10, #1
    b 1b
8:  mov w3, #34
    strb w3, [x12, x10]
    add x10, x10, #1
9:  str x10, [x9]
    ret

// void _echo_json_cstr(cstr)
FN _echo_json_cstr
    mov x9, x0
1:  ldrb w10, [x9], #1
    cbnz w10, 1b
    sub x1, x9, x0
    sub x1, x1, #1
    b _echo_json

// cstr _status_text(code)
FN _status_text
    LA x9, l_status_table
1:  ldr x10, [x9], #16
    cbz x10, 2f
    cmp x10, x0
    b.ne 1b
    ldur x0, [x9, #-8]
    ret
2:  LSTR x0, "Unknown"
    ret

// void _redirect(ptr, len, code) — RedirectResponse
FN _redirect
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    bl _arena_dup
    STG x0, _res_loc, x9
    STG x1, _res_loc_len, x9
    STG x21, _res_status, x9
    bl _response_clear
    LSTR x0, "<!DOCTYPE html><meta http-equiv='refresh' content='0;url="
    bl _echo_cstr
    mov x0, x19
    mov x1, x20
    bl _echo_e
    LSTR x0, "'>Redirecting..."
    bl _echo_cstr
    LEAVE

// void _redirect_to(cstr) — 302
FN _redirect_to
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    bl _str_len
    mov x1, x0
    mov x0, x19
    mov x2, #302
    bl _redirect
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// void _response_json() — switch content type to JSON
FN _response_json
    LSTR x0, "application/json"
    b _response_type

// void _abort(code) — renders resources/views/errors/<code>.blade.html if present
FN _abort
    ENTER
    sub sp, sp, #64
    mov x19, x0
    STG x19, _res_status, x9
    bl _response_clear
    LA x9, l_ctype_html
    STG x9, _res_ctype, x10
    mov x0, sp
    LSTR x1, "errors."
    bl _buf_cstr
    mov x1, x19
    bl _buf_uint
    strb wzr, [x0]
    mov x20, x0
    mov x0, sp
    sub x1, x20, x0
    bl _view_exists
    cbz x0, 1f
    mov x0, x19
    bl _status_text
    mov x1, x0
    LSTR x0, "message"
    bl _view_with_cstr
    mov x0, sp
    bl _view
    b 2f
1:  mov x0, x19
    bl _echo_uint
    LSTR x0, " | "
    bl _echo_cstr
    mov x0, x19
    bl _status_text
    bl _echo_cstr
2:  STG x19, _res_status, x9
    add sp, sp, #64
    LEAVE

// void _response_send(fd)
FN _response_send
    ENTER
    mov x19, x0
    LA x20, _res_hdr
    mov x0, x20
    LSTR x1, "HTTP/1.1 "
    bl _buf_cstr
    LDG x1, _res_status
    bl _buf_uint
    mov w9, #32
    strb w9, [x0], #1
    mov x21, x0
    LDG x0, _res_status
    bl _status_text
    mov x1, x0
    mov x0, x21
    bl _buf_cstr
    LSTR x1, "\r\nContent-Type: "
    bl _buf_cstr
    LDG x1, _res_ctype
    bl _buf_cstr
    LSTR x1, "\r\nContent-Length: "
    bl _buf_cstr
    LDG x1, _res_len
    bl _buf_uint
    LSTR x1, "\r\n"
    bl _buf_cstr
    LDG x2, _res_loc_len
    cbz x2, 1f
    LSTR x1, "Location: "
    bl _buf_cstr
    LDG x1, _res_loc
    LDG x2, _res_loc_len
    bl _mem_copy
    LSTR x1, "\r\n"
    bl _buf_cstr
1:  LSTR x1, "X-Powered-By: Laravel/Assembly (arm64)\r\nX-Frame-Options: SAMEORIGIN\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n"
    bl _buf_cstr
    sub x2, x0, x20
    mov x1, x20
    mov x0, x19
    bl _write_all
    LDG x9, _req_is_head
    cbnz x9, 2f
    mov x0, x19
    LA x1, _res_body
    LDG x2, _res_len
    bl _write_all
2:  LEAVE

// ---------------------------------------------------------------------------
.section __TEXT,__cstring,cstring_literals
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

.section __DATA,__const
.p2align 3
l_status_table:
    .quad 200, s200, 201, s201, 204, s204, 301, s301, 302, s302, 303, s303
    .quad 400, s400, 403, s403, 404, s404, 405, s405, 419, s419, 422, s422
    .quad 500, s500, 503, s503, 0, 0
