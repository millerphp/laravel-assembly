// ============================================================================
//  Illuminate\Http\Response — body buffer, status, headers, redirects, abort()
// ============================================================================
.include "laravel.inc"

.include "mem.inc"

// The body is a chunk-pool run that grows by doubling (_res_grow): no cap
// but MEMORY_ITEM_MAX / MEMORY_LIMIT, where PHP's "Allowed memory size"
// fatal error is raised under a _mem_catch (Support/Memory). A body above
// RES_KEEP is given back to the pool at the next _response_reset.
.equ RES_INIT, 0x40000              // 256 KiB, allocated at the first echo
.equ RES_KEEP, 0x200000             // 2 MiB
.equ RES_EXTRA_CAP, 2048            // headers added with _response_header

SECTION_DATA
.p2align 3

SECTION_CSTRING
l_ctype_html: .asciz "text/html; charset=UTF-8"

// void _response_reset()
FN _response_reset
    mov x9, #200
    TSTG x9, T_res_status, x10
    TSTG xzr, T_res_len, x10
    TSTG xzr, T_res_loc, x10
    TSTG xzr, T_res_loc_len, x10
    TSTG xzr, T_res_extra_len, x10
    LA x9, l_ctype_html
    TSTG x9, T_res_ctype, x10
    TLDG x1, T_res_cap                // a big body goes back to the pool
    mov x9, #RES_KEEP
    cmp x1, x9
    b.hi 1f
    ret
1:  TLDG x0, T_res_buf
    TSTG xzr, T_res_buf, x10
    TSTG xzr, T_res_cap, x10
    b _chunk_free

// void _response_release() — the body buffer back to the pool (a worker
// thread that exits, phase T)
FN _response_release
    TLDG x0, T_res_buf
    TLDG x1, T_res_cap
    TSTG xzr, T_res_buf, x10
    TSTG xzr, T_res_cap, x10
    TSTG xzr, T_res_len, x10
    cbz x0, 1f
    b _chunk_free
1:  ret

// bool _res_grow(need) — capacity for `need` bytes of body (copying what is
// there); 0 when refused (outside a _mem_catch: the caller truncates)
FN _res_grow
    ENTER
    mov x19, x0
    TLDG x20, T_res_cap
    cmp x19, x20
    b.ls 8f
    lsl x21, x20, #1                // max(2 cap, need, RES_INIT)
    cmp x21, x19
    csel x21, x19, x21, lo
    mov x9, #RES_INIT
    cmp x21, x9
    csel x21, x9, x21, lo
    mov x9, #MEM_CHUNK_MASK
    add x21, x21, x9
    and x21, x21, #~MEM_CHUNK_MASK
    LDG x9, _mem_item_max
    cmp x21, x9
    b.ls 1f
    cmp x19, x9                     // over the item cap: as much as allowed
    b.hi 7f
    mov x21, x9
1:  mov x0, x21
    bl _chunk_alloc
    cbz x0, 6f
    mov x22, x0
    TLDG x1, T_res_buf
    TLDG x2, T_res_len
    bl _mem_copy
    TLDG x0, T_res_buf
    mov x1, x20
    bl _chunk_free
    TSTG x22, T_res_buf, x9
    TSTG x21, T_res_cap, x9
8:  mov x0, #1
    LEAVE
7:  mov x1, #MEM_E_ITEM
6:  mov x0, x19
    bl _mem_fail
    mov x0, #0
    LEAVE

// void _response_status(code)
FN _response_status
    TSTG x0, T_res_status, x9
    ret

// void _response_type(cstr)
FN _response_type
    TSTG x0, T_res_ctype, x9
    ret

// void _response_clear() — discard body written so far
FN _response_clear
    TSTG xzr, T_res_len, x9
    ret

// void _echo(ptr, len) — append raw bytes to the response body
FN _echo
    TLA x9, T_res_len
    ldr x10, [x9]
    add x11, x10, x1
    TLDG x12, T_res_cap
    cmp x11, x12
    b.hi 2f
    str x11, [x9]
    TLDG x12, T_res_buf
    add x12, x12, x10
    cbz x1, 9f
1:  ldrb w3, [x0], #1
    strb w3, [x12], #1
    subs x1, x1, #1
    b.ne 1b
9:  ret
2:  stp x29, x30, [sp, #-32]!       // grow, then append
    mov x29, sp
    stp x0, x1, [sp, #16]
    mov x0, x11
    bl _res_grow
    mov x9, x0
    ldp x0, x1, [sp, #16]
    ldp x29, x30, [sp], #32
    cbnz x9, _echo
    ret                             // refused: dropped (no catch)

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

// RES_ROOM — inside _echo_e / _echo_json: x10 = length, x12 = buffer,
// x13 = capacity - 16. When x10 >= x13 the body grows (x0, x1 kept), or the
// rest is dropped (branch to \full).
.macro RES_ROOM full
    cmp x10, x13
    b.lo room_ok_\@
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x0, x1, [sp, #16]
    str x10, [x9]
    add x0, x10, #4096
    add x0, x0, x1
    bl _res_grow
    mov x14, x0
    ldp x0, x1, [sp, #16]
    ldp x29, x30, [sp], #32
    TLA x9, T_res_len
    ldr x10, [x9]
    TLDG x12, T_res_buf
    TLDG x13, T_res_cap
    sub x13, x13, #16
    cbz x14, \full
room_ok_\@:
.endm

// void _echo_e(ptr, len) — {{ }} : htmlspecialchars(ENT_QUOTES)
FN _echo_e
    TLA x9, T_res_len
    ldr x10, [x9]
    TLDG x12, T_res_buf
    TLDG x13, T_res_cap
    subs x13, x13, #16
    csel x13, xzr, x13, lo
1:  cbz x1, 9f
    RES_ROOM 9f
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
    TLA x9, T_res_len
    ldr x10, [x9]
    TLDG x12, T_res_buf
    TLDG x13, T_res_cap
    subs x13, x13, #16
    csel x13, xzr, x13, lo
    RES_ROOM 9f
    mov w3, #34
    strb w3, [x12, x10]
    add x10, x10, #1
1:  cbz x1, 8f
    RES_ROOM 8f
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
8:  TLDG x13, T_res_cap               // the closing quote (the 16 spare bytes)
    cmp x10, x13
    b.hs 9f
    mov w3, #34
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

// void _redirect(ptr, len, code) — RedirectResponse. The Location must fit
// the header buffer (_res_hdr): a longer one is a 400 instead.
.equ LOCATION_MAX, 4096
FN _redirect
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    cmp x20, #LOCATION_MAX
    b.ls 1f
    mov x0, #400
    bl _abort
    LEAVE
1:  bl _arena_dup
    TSTG x0, T_res_loc, x9
    TSTG x1, T_res_loc_len, x9
    TSTG x21, T_res_status, x9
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

// bool _response_header(name_cstr, value_ptr, value_len) — add "Name: value".
// Refused (0) when the value holds CR/LF (header injection) or won't fit.
FN _response_header
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x9, #0
1:  cmp x9, x21
    b.hs 2f
    ldrb w10, [x20, x9]
    cmp w10, #13
    b.eq 8f
    cmp w10, #10
    b.eq 8f
    add x9, x9, #1
    b 1b
2:  bl _str_len
    TLDG x22, T_res_extra_len
    add x9, x22, x0
    add x9, x9, x21
    add x9, x9, #4                  // ": " + CRLF
    cmp x9, #RES_EXTRA_CAP
    b.hi 8f
    TLA x23, T_res_extra
    add x0, x23, x22
    mov x1, x19
    bl _buf_cstr
    mov w9, #58
    strb w9, [x0], #1
    mov w9, #32
    strb w9, [x0], #1
    mov x1, x20
    mov x2, x21
    bl _mem_copy
    mov w9, #13
    strb w9, [x0], #1
    mov w9, #10
    strb w9, [x0], #1
    sub x9, x0, x23
    TSTG x9, T_res_extra_len, x10
    mov x0, #1
    LEAVE
8:  mov x0, #0
    LEAVE

// bool _response_cookie(name_cstr, value_ptr, value_len) — Set-Cookie with
// the session cookie's attributes: Path=/; HttpOnly; SameSite=Lax
FN _response_cookie
    ENTER
    sub sp, sp, #256
    mov x19, x0
    mov x20, x1
    mov x21, x2
    bl _str_len
    add x9, x0, x21
    cmp x9, #200
    b.hi 8f
    mov x0, sp
    mov x1, x19
    bl _buf_cstr
    mov w9, #61
    strb w9, [x0], #1
    mov x1, x20
    mov x2, x21
    bl _mem_copy
    LSTR x1, "; path=/; httponly; samesite=lax"
    bl _buf_cstr
    mov x9, sp
    sub x2, x0, x9
    mov x1, sp
    LSTR x0, "Set-Cookie"
    bl _response_header
    add sp, sp, #256
    LEAVE
8:  mov x0, #0
    add sp, sp, #256
    LEAVE

// void _response_json() — switch content type to JSON
FN _response_json
    LSTR x0, "application/json"
    b _response_type

// void _abort(code) — renders resources/views/errors/<code>.blade.html if present
FN _abort
    ENTER
    sub sp, sp, #64
    mov x19, x0
    TSTG x19, T_res_status, x9
    bl _response_clear
    LA x9, l_ctype_html
    TSTG x9, T_res_ctype, x10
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
2:  TSTG x19, T_res_status, x9
    add sp, sp, #64
    LEAVE

// void _response_send(fd)
FN _response_send
    ENTER
    mov x19, x0
    TLA x20, T_res_hdr
    mov x0, x20
    LSTR x1, "HTTP/1.1 "
    bl _buf_cstr
    TLDG x1, T_res_status
    bl _buf_uint
    mov w9, #32
    strb w9, [x0], #1
    mov x21, x0
    TLDG x0, T_res_status
    bl _status_text
    mov x1, x0
    mov x0, x21
    bl _buf_cstr
    LSTR x1, "\r\nContent-Type: "
    bl _buf_cstr
    TLDG x1, T_res_ctype
    bl _buf_cstr
    LSTR x1, "\r\nContent-Length: "
    bl _buf_cstr
    TLDG x1, T_res_len
    bl _buf_uint
    LSTR x1, "\r\n"
    bl _buf_cstr
    TLDG x2, T_res_loc_len
    cbz x2, 1f
    LSTR x1, "Location: "
    bl _buf_cstr
    TLDG x1, T_res_loc
    TLDG x2, T_res_loc_len
    bl _mem_copy
    LSTR x1, "\r\n"
    bl _buf_cstr
1:  TLA x1, T_res_extra
    TLDG x2, T_res_extra_len
    bl _mem_copy
    LSTR x1, "X-Powered-By: Laravel/Assembly (arm64)\r\nX-Frame-Options: SAMEORIGIN\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n"
    bl _buf_cstr
    sub x2, x0, x20
    mov x1, x20
    mov x0, x19
    bl _write_all
    TLDG x9, T_req_is_head
    cbnz x9, 2f
    mov x0, x19
    TLDG x1, T_res_buf
    TLDG x2, T_res_len
    bl _write_all
2:  LEAVE

// ---------------------------------------------------------------------------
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
