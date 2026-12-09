// ============================================================================
//  Illuminate\Http\Request — HTTP/1.1 request reading and parsing
// ============================================================================
.include "laravel.inc"

// The request lives in the arena: up to REQ_HDR_MAX bytes of request line +
// headers are read into a buffer of that size; a Content-Length body that
// does not fit moves everything into one buffer of the full size (bounded
// by MEMORY_ITEM_MAX / MEMORY_LIMIT: past them, PHP's fatal error → 500).
.equ REQ_HDR_MAX, 65536

SECTION_DATA
.p2align 3

// long _request_read(fd) — reads headers + Content-Length body. <=0 on failure.
FN _request_read
    ENTER
    mov x19, x0
    mov x0, #REQ_HDR_MAX
    add x0, x0, #16
    bl _arena_alloc
    cbz x0, 9f
    mov x20, x0
    TSTG x20, T_req_buf, x9
    mov x24, #REQ_HDR_MAX           // capacity
    mov x21, #0                     // total
    mov x22, #-1                    // header end
1:  subs x2, x24, x21
    b.eq 3f
    mov x0, x19
    add x1, x20, x21
    bl _read
    cmp x0, #0
    b.le 3f
    add x21, x21, x0
    mov x0, x20
    mov x1, x21
    LSTR x2, "\r\n\r\n"
    bl _mem_find_cstr
    tbnz x0, #63, 1b
    add x22, x0, #4
    // Content-Length
    mov x0, x20
    mov x1, x22
    LSTR x2, "\ncontent-length:"
    bl _mem_find_ci
    mov x23, #0
    tbnz x0, #63, 2f
    add x0, x0, #16
    sub x1, x22, x0
    add x0, x20, x0
    bl _parse_uint
    mov x23, x0
2:  adds x23, x23, x22              // wanted total
    b.cs 3f
    cmp x23, x24
    b.ls 21f
    add x0, x23, #16                // a buffer for all of it
    bl _arena_alloc
    cbz x0, 3f
    mov x25, x0
    mov x1, x20
    mov x2, x21
    bl _mem_copy
    mov x20, x25
    TSTG x20, T_req_buf, x9
    mov x24, x23
21: cmp x21, x23
    b.hs 3f
    mov x0, x19
    add x1, x20, x21
    sub x2, x23, x21
    bl _read
    cmp x0, #0
    b.le 3f
    add x21, x21, x0
    b 21b
3:  TSTG x21, T_req_total, x9
    cmp x22, #0
    csel x22, x22, x21, ge
    TSTG x22, T_req_hdr_end, x9
    strb wzr, [x20, x21]
    mov x0, x21
    LEAVE
9:  mov x0, #0
    LEAVE

// bool _request_parse()
FN _request_parse
    ENTER
    TLDG x19, T_req_buf
    TLDG x20, T_req_hdr_end
    TLDG x21, T_req_total
    // method
    mov x0, x19
    mov x1, x20
    mov w2, #32
    bl _mem_chr
    cmp x0, #0
    b.le 9f
    mov x22, x0
    TSTG x19, T_req_method, x9
    TSTG x22, T_req_method_len, x9
    // request target
    add x23, x19, x22
    add x23, x23, #1                // target start
    sub x1, x20, x22
    sub x1, x1, #1
    mov x0, x23
    mov w2, #32
    bl _mem_chr
    cmp x0, #0
    b.le 9f
    mov x24, x0                     // target len
    ldrb w9, [x23]
    cmp w9, #47                     // must start with '/'
    b.ne 9f
    mov x0, x23
    mov x1, x24
    mov w2, #63                     // '?'
    bl _mem_chr
    mov x25, x24                    // path len
    mov x26, #0                     // query ptr
    mov x27, #0                     // query len
    tbnz x0, #63, 1f
    mov x25, x0
    add x26, x23, x0
    add x26, x26, #1
    sub x27, x24, x0
    sub x27, x27, #1
1:  TSTG x26, T_req_query, x9
    TSTG x27, T_req_query_len, x9
    TSTG x23, T_req_path, x9          // raw path; route params are decoded
    TSTG x25, T_req_path_len, x9      // after matching, so %2F stays in-segment
    // body
    add x0, x19, x20
    sub x1, x21, x20
    TSTG x0, T_req_body, x9
    TSTG x1, T_req_body_len, x9
    // HEAD?
    TLDG x0, T_req_method
    TLDG x1, T_req_method_len
    LSTR x2, "HEAD"
    bl _slice_eq_cstr
    TSTG x0, T_req_is_head, x9
    mov x0, #1
    LEAVE
9:  mov x0, #0
    LEAVE

// bool _request_method_is(cstr)
FN _request_method_is
    mov x2, x0
    TLDG x0, T_req_method
    TLDG x1, T_req_method_len
    b _slice_eq_cstr

// (ptr, len, found) _form_lookup(data, len, name_cstr) — raw (undecoded) value
FN _form_lookup
    ENTER
    mov x19, x0                     // cursor
    add x20, x0, x1                 // end
    mov x21, x2                     // name
1:  cmp x19, x20
    b.hs 8f
    mov x0, x19
    sub x1, x20, x19
    mov w2, #38                     // '&'
    bl _mem_chr
    sub x22, x20, x19
    cmp x0, #0
    csel x22, x0, x22, ge           // segment len
    mov x0, x19
    mov x1, x22
    mov w2, #61                     // '='
    bl _mem_chr
    mov x23, x22                    // key len
    add x24, x19, x22               // value ptr
    mov x25, #0                     // value len
    tbnz x0, #63, 2f
    mov x23, x0
    add x24, x19, x0
    add x24, x24, #1
    sub x25, x22, x0
    sub x25, x25, #1
2:  mov x0, x19
    mov x1, x23
    mov x2, x21
    bl _slice_eq_cstr
    cbnz x0, 7f
    add x19, x19, x22
    add x19, x19, #1
    b 1b
7:  mov x0, x24
    mov x1, x25
    mov x2, #1
    LEAVE
8:  mov x0, #0
    mov x1, #0
    mov x2, #0
    LEAVE

// (ptr, len) _request_input(name_cstr) — $request->input('name'), decoded.
// Searches the query string, then a form-encoded body. ptr = 0 when absent.
FN _request_input
    ENTER
    mov x19, x0
    TLDG x0, T_req_query
    TLDG x1, T_req_query_len
    mov x2, x19
    bl _form_lookup
    cbnz x2, 5f
    TLDG x0, T_req_body
    TLDG x1, T_req_body_len
    mov x2, x19
    bl _form_lookup
    cbnz x2, 5f
    mov x0, #0
    mov x1, #0
    LEAVE
5:  bl _url_decode
    bl _trim
    LEAVE

// (ptr, len) _request_header(needle_cstr) — a header's value, trimmed.
// needle is "\n" + the lower-case name + ":", e.g. "\nreferer:". ptr = 0
// when absent. Values point into the request buffer.
FN _request_header
    ENTER
    mov x21, x0
    bl _str_len
    mov x22, x0                     // needle length
    TLDG x19, T_req_buf
    TLDG x20, T_req_hdr_end
    mov x0, x19
    mov x1, x20
    mov x2, x21
    bl _mem_find_ci
    tbnz x0, #63, 8f
    add x0, x0, x22
    add x9, x19, x0                 // value start
    add x10, x19, x20               // header block end
1:  cmp x9, x10                     // skip blanks
    b.hs 8f
    ldrb w11, [x9]
    cmp w11, #32
    b.eq 2f
    cmp w11, #9
    b.ne 3f
2:  add x9, x9, #1
    b 1b
3:  mov x12, x9                     // find end of line
4:  cmp x12, x10
    b.hs 5f
    ldrb w11, [x12]
    cmp w11, #13
    b.eq 5f
    cmp w11, #10
    b.eq 5f
    add x12, x12, #1
    b 4b
5:  sub x1, x12, x9
    mov x0, x9
    bl _trim
    LEAVE
8:  mov x0, #0
    mov x1, #0
    LEAVE

// (ptr, len) _request_cookie(name_cstr) — $request->cookie('name'), raw.
// ptr = 0 when absent.
FN _request_cookie
    ENTER
    mov x21, x0
    LSTR x0, "\ncookie:"
    bl _request_header
    cbz x0, 8f
    mov x19, x0                     // cursor
    add x20, x0, x1                 // end
1:  cmp x19, x20
    b.hs 8f
    ldrb w9, [x19]                  // skip "; " separators
    cmp w9, #32
    b.eq 2f
    cmp w9, #59
    b.ne 3f
2:  add x19, x19, #1
    b 1b
3:  mov x0, x19                     // segment = up to ';'
    sub x1, x20, x19
    mov w2, #59
    bl _mem_chr
    sub x22, x20, x19
    cmp x0, #0
    csel x22, x0, x22, ge
    mov x0, x19                     // name = up to '='
    mov x1, x22
    mov w2, #61
    bl _mem_chr
    tbnz x0, #63, 5f
    mov x23, x0
    mov x0, x19
    mov x1, x23
    mov x2, x21
    bl _slice_eq_cstr
    cbz x0, 5f
    add x0, x19, x23
    add x0, x0, #1
    sub x1, x22, x23
    sub x1, x1, #1
    bl _trim
    LEAVE
5:  add x19, x19, x22
    b 1b
8:  mov x0, #0
    mov x1, #0
    LEAVE

// void _request_spoof_method() — a POST form's _method field (PUT, PATCH or
// DELETE, any case) becomes the request method, as Request::getMethod() does
FN _request_spoof_method
    ENTER
    LSTR x0, "POST"
    bl _request_method_is
    cbz x0, 9f
    TLDG x0, T_req_body
    TLDG x1, T_req_body_len
    LSTR x2, "_method"
    bl _form_lookup
    cbz x2, 9f
    mov x19, x0
    mov x20, x1
    LA x21, l_spoofable
1:  ldr x22, [x21], #8
    cbz x22, 9f
    mov x0, x22
    bl _str_len
    cmp x0, x20
    b.ne 1b
    mov x23, x0                     // ASCII case-insensitive compare
    mov x9, #0
2:  cmp x9, x23
    b.hs 3f
    ldrb w10, [x19, x9]
    ldrb w11, [x22, x9]
    orr w10, w10, #0x20
    orr w11, w11, #0x20
    cmp w10, w11
    b.ne 1b
    add x9, x9, #1
    b 2b
3:  TSTG x22, T_req_method, x9
    TSTG x23, T_req_method_len, x9
9:  LEAVE

SECTION_CSTRING
l_m_put:    .asciz "PUT"
l_m_patch:  .asciz "PATCH"
l_m_delete: .asciz "DELETE"
SECTION_CONST
.p2align 3
l_spoofable: .quad l_m_put, l_m_patch, l_m_delete, 0
