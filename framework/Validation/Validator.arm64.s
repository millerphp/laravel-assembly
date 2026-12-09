// ============================================================================
//  Illuminate\Validation\Validator — $request->validate([...]) for forms.
//
//      SECTION_CONST
//      rules: .quad f_name, r_name, f_message, r_message, 0
//      ...    f_name: .asciz "name"   r_name: .asciz "required|max:40"
//
//      LA x0, rules
//      bl _validate
//      cbz x0, invalid               // the response is already a redirect
//
//  Rules: required, max:N, min:N (string length in UTF-8 characters), email,
//  in:a,b,c. Inputs are read like $request->input() (trimmed; "" is null).
//  An empty field that is not required skips its other rules; a failed
//  `required` stops that field's rules (Laravel's implicit-rule behaviour).
//
//  On failure, like ValidationException + the default exception handler:
//  the previous errors and old input are forgotten, the messages (Laravel's
//  English wording, the field name with '_' shown as ' ') and the input
//  (minus password fields) are flashed, and the response is a 303 back: the
//  Referer's path if it is same-origin, else the current path.
// ============================================================================
.include "laravel.inc"
.include "session.inc"

.equ VD_MAX_ERRORS, 32
.equ VD_ERR_SIZE,   24              // field cstr, message ptr, message len

SECTION_CSTRING
l_the:        .asciz "The "
l_selected:   .asciz "The selected "
l_m_required: .asciz " field is required."
l_m_max:      .asciz " field must not be greater than "
l_m_min:      .asciz " field must be at least "
l_m_chars:    .asciz " characters."
l_m_email:    .asciz " field must be a valid email address."
l_m_in:       .asciz " is invalid."
l_nothing:    .asciz ""
l_r_required: .asciz "required"
l_r_max:      .asciz "max"
l_r_min:      .asciz "min"
l_r_email:    .asciz "email"
l_r_in:       .asciz "in"

// bool _validate(rules) — 1 when every field passes; 0 when it failed and
// the redirect back has been written
FN _validate
    ENTER
    sub sp, sp, #(VD_MAX_ERRORS * VD_ERR_SIZE)
    mov x19, x0                     // rules cursor
    mov x20, #0                     // errors collected
1:  ldr x21, [x19]                  // field cstr
    cbz x21, 50f
    ldr x22, [x19, #8]              // rules cstr
    add x19, x19, #16
    mov x0, x21
    bl _request_input
    mov x23, x0                     // value ptr (0 when absent)
    mov x24, x1                     // value len
    mov x0, x24                     // UTF-8 character count
    mov x25, #0
    mov x9, #0
2:  cmp x9, x24
    b.hs 3f
    ldrb w10, [x23, x9]
    and w10, w10, #0xc0
    cmp w10, #0x80
    cinc x25, x25, ne
    add x9, x9, #1
    b 2b
    // one rule: [x22, x26) is "name[:param]"
3:  ldrb w9, [x22]
    cbz w9, 1b                      // no more rules for this field
    mov x26, x22
4:  ldrb w9, [x26]
    cbz w9, 5f
    cmp w9, #124                    // '|'
    b.eq 5f
    add x26, x26, #1
    b 4b
5:  mov x0, x22                     // name length up to ':'
    sub x1, x26, x22
    mov w2, #58
    bl _mem_chr
    sub x27, x26, x22               // name len
    mov x28, x26                    // param ptr (empty)
    tbnz x0, #63, 6f
    mov x27, x0
    add x28, x22, x0
    add x28, x28, #1
6:  // dispatch on the name; x28..x26 is the parameter
    mov x0, x22
    mov x1, x27
    LA x2, l_r_required
    bl _slice_eq_cstr
    cbnz x0, 20f
    cbz x24, 1b                     // empty and not required: skip the rest
    mov x0, x22
    mov x1, x27
    LA x2, l_r_max
    bl _slice_eq_cstr
    cbnz x0, 21f
    mov x0, x22
    mov x1, x27
    LA x2, l_r_min
    bl _slice_eq_cstr
    cbnz x0, 22f
    mov x0, x22
    mov x1, x27
    LA x2, l_r_email
    bl _slice_eq_cstr
    cbnz x0, 23f
    mov x0, x22
    mov x1, x27
    LA x2, l_r_in
    bl _slice_eq_cstr
    cbnz x0, 24f
    b 40f                           // unknown rule: ignored

20: cbnz x24, 40f                   // required
    LA x0, l_the
    LA x3, l_m_required
    bl 60f
    b 1b                            // a failed implicit rule stops the field
21: mov x0, x28                     // max:N
    sub x1, x26, x28
    bl _parse_uint
    cmp x25, x0
    b.ls 40f
    LA x0, l_the
    LA x3, l_m_max
    LA x6, l_m_chars
    bl 61f
    b 40f
22: mov x0, x28                     // min:N
    sub x1, x26, x28
    bl _parse_uint
    cmp x25, x0
    b.hs 40f
    LA x0, l_the
    LA x3, l_m_min
    LA x6, l_m_chars
    bl 61f
    b 40f
23: mov x0, x23                     // email
    mov x1, x24
    bl _vd_is_email
    cbnz x0, 40f
    LA x0, l_the
    LA x3, l_m_email
    bl 60f
    b 40f
24: mov x9, x28                     // in:a,b,c — item [x9, x10)
241: mov x10, x9
242: cmp x10, x26
    b.hs 243f
    ldrb w11, [x10]
    cmp w11, #44                    // ','
    b.eq 243f
    add x10, x10, #1
    b 242b
243: sub x11, x10, x9
    cmp x11, x24
    b.ne 244f
    stp x9, x10, [sp, #-16]!
    mov x0, x9
    mov x1, x23
    mov x2, x24
    bl _mem_eq
    ldp x9, x10, [sp], #16
    cbnz x0, 40f                    // listed
244: cmp x10, x26
    b.hs 245f
    add x9, x10, #1
    b 241b
245: LA x0, l_selected
    LA x3, l_m_in
    bl 60f

40: ldrb w9, [x26]                  // next rule
    cbz w9, 41f
    add x26, x26, #1
41: mov x22, x26
    b 3b

    // record an error: message = x0 . attr . x3 [. param . x6]
60: LA x6, l_nothing
    mov x28, x26                    // no parameter
61: stp x29, x30, [sp, #-16]!
    mov x29, sp
    cmp x20, #VD_MAX_ERRORS
    b.hs 69f
    mov x4, x28
    sub x5, x26, x28
    mov x1, x21
    bl _vd_message
    cbz x0, 69f
    mov x9, #VD_ERR_SIZE
    add x10, x29, #16               // the error list, above this frame
    madd x9, x20, x9, x10
    str x21, [x9]
    stp x0, x1, [x9, #8]
    add x20, x20, #1
69: ldp x29, x30, [sp], #16
    ret

50: cbz x20, 58f
    // failed: flash errors + old input, redirect back
    mov x0, #SK_ERROR
    mov x1, #0
    mov x2, #0
    bl _session_forget
    mov x0, #SK_OLD
    mov x1, #0
    mov x2, #0
    bl _session_forget
    mov x21, #0
51: cmp x21, x20
    b.hs 52f
    mov x9, #VD_ERR_SIZE
    mul x9, x21, x9
    add x22, sp, x9
    ldr x0, [x22]
    bl _str_len
    mov x2, x0
    ldr x1, [x22]
    ldp x3, x4, [x22, #8]
    mov x0, #SK_ERROR
    bl _session_put
    add x21, x21, #1
    b 51b
52: TLDG x0, T_req_query
    TLDG x1, T_req_query_len
    bl _vd_flash_input
    TLDG x0, T_req_body
    TLDG x1, T_req_body_len
    bl _vd_flash_input
    bl _redirect_back
    mov x0, #0
    b 59f
58: mov x0, #1
59: add sp, sp, #(VD_MAX_ERRORS * VD_ERR_SIZE)
    LEAVE

// void _validation_error(field_cstr, message_cstr) —
// throw ValidationException::withMessages([field => message]): flash that
// one error and the old input, 303 back
FN _validation_error
    ENTER
    mov x19, x0
    mov x20, x1
    mov x0, #SK_ERROR
    mov x1, #0
    mov x2, #0
    bl _session_forget
    mov x0, #SK_OLD
    mov x1, #0
    mov x2, #0
    bl _session_forget
    mov x0, x19
    bl _str_len
    mov x21, x0
    mov x0, x20
    bl _str_len
    mov x4, x0
    mov x3, x20
    mov x2, x21
    mov x1, x19
    mov x0, #SK_ERROR
    bl _session_put
    TLDG x0, T_req_query
    TLDG x1, T_req_query_len
    bl _vd_flash_input
    TLDG x0, T_req_body
    TLDG x1, T_req_body_len
    bl _vd_flash_input
    bl _redirect_back
    LEAVE

// (ptr, len) _vd_message(a_cstr, field_cstr, -, b_cstr, param_ptr,
// param_len, c_cstr) — "a" + field (with '_' as ' ') + "b" + param + "c" in
// the arena; (0, 0) when it is exhausted
FN _vd_message
    ENTER
    mov x19, x0
    mov x20, x1
    mov x22, x3
    mov x23, x4
    mov x24, x5
    mov x25, x6
    mov x0, x19
    bl _str_len
    mov x26, x0
    mov x0, x20
    bl _str_len
    add x26, x26, x0
    mov x0, x22
    bl _str_len
    add x26, x26, x0
    mov x0, x25
    bl _str_len
    add x26, x26, x0
    add x0, x26, x24
    add x0, x0, #1
    bl _arena_alloc
    cbz x0, 8f
    mov x21, x0
    mov x1, x19
    bl _buf_cstr
1:  ldrb w9, [x20], #1              // the attribute name
    cbz w9, 2f
    cmp w9, #95                     // '_'
    mov w10, #32
    csel w9, w10, w9, eq
    strb w9, [x0], #1
    b 1b
2:  mov x1, x22
    bl _buf_cstr
    mov x1, x23
    mov x2, x24
    bl _mem_copy
    mov x1, x25
    bl _buf_cstr
    sub x1, x0, x21
    mov x0, x21
    LEAVE
8:  mov x0, #0
    mov x1, #0
    LEAVE

// bool _vd_is_email(ptr, len) — a practical subset of RFC 5322 addr-spec
// (Laravel's default `email` rule): local@domain, one '@'; the local part
// 1-64 bytes of atext and non-ASCII with single inner dots; the domain
// dot-separated labels of letters, digits, '-' and non-ASCII, each 1-63
// bytes and not starting or ending with '-'
FN _vd_is_email
    mov x9, #0                      // index
    mov x10, #-1                    // '@' position
1:  cmp x9, x1
    b.hs 2f
    ldrb w11, [x0, x9]
    cmp w11, #64
    b.ne 11f
    tbz x10, #63, 8f                // a second '@'
    mov x10, x9
11: add x9, x9, #1
    b 1b
2:  tbnz x10, #63, 8f
    cbz x10, 8f                     // empty local part
    cmp x10, #64
    b.hi 8f
    // local part [0, x10)
    mov x9, #0
    mov w12, #46                    // previous byte, '.' = "at a boundary"
3:  cmp x9, x10
    b.hs 4f
    ldrb w11, [x0, x9]
    add x9, x9, #1
    cmp w11, #46
    b.ne 31f
    cmp w12, #46
    b.eq 8f                         // leading or double dot
    mov w12, w11
    b 3b
31: mov w12, w11
    cmp w11, #128
    b.hs 3b
    sub w13, w11, #48               // digits
    cmp w13, #10
    b.lo 3b
    orr w13, w11, #0x20             // letters
    sub w13, w13, #97
    cmp w13, #26
    b.lo 3b
    LA x14, l_atext
32: ldrb w13, [x14], #1
    cbz w13, 8f
    cmp w13, w11
    b.ne 32b
    b 3b
4:  cmp w12, #46
    b.eq 8f                         // trailing dot
    // domain (x10, x1)
    add x9, x10, #1
    cmp x9, x1
    b.hs 8f
    mov x15, #0                     // current label length
    mov w12, #46
5:  cmp x9, x1
    b.hs 6f
    ldrb w11, [x0, x9]
    add x9, x9, #1
    cmp w11, #46
    b.ne 51f
    cbz x15, 8f                     // empty label
    cmp w12, #45
    b.eq 8f                         // label ends with '-'
    mov x15, #0
    mov w12, w11
    b 5b
51: cmp w11, #45
    b.ne 52f
    cbz x15, 8f                     // label starts with '-'
    b 53f
52: cmp w11, #128
    b.hs 53f
    sub w13, w11, #48
    cmp w13, #10
    b.lo 53f
    orr w13, w11, #0x20
    sub w13, w13, #97
    cmp w13, #26
    b.hs 8f
53: mov w12, w11
    add x15, x15, #1
    cmp x15, #63
    b.hi 8f
    b 5b
6:  cbz x15, 8f                     // ends with '.'
    cmp w12, #45
    b.eq 8f
    mov x0, #1
    ret
8:  mov x0, #0
    ret

SECTION_CSTRING
l_atext: .asciz "!#$%&'*+-/=?^_`{|}~"

// void _vd_flash_input(data, len) — flash each form field of an
// x-www-form-urlencoded string as old input (decoded, trimmed), except the
// password fields Laravel never flashes. Too-long fields are not kept.
FN _vd_flash_input
    ENTER
    mov x19, x0                     // cursor
    add x20, x0, x1                 // end
1:  cmp x19, x20
    b.hs 9f
    mov x0, x19
    sub x1, x20, x19
    mov w2, #38                     // '&'
    bl _mem_chr
    sub x21, x20, x19
    cmp x0, #0
    csel x21, x0, x21, ge           // pair length
    mov x0, x19
    mov x1, x21
    mov w2, #61                     // '='
    bl _mem_chr
    mov x22, x21                    // key length
    add x23, x19, x21               // value
    mov x24, #0
    tbnz x0, #63, 2f
    mov x22, x0
    add x23, x19, x0
    add x23, x23, #1
    sub x24, x21, x0
    sub x24, x24, #1
2:  cbz x22, 7f
    cmp x22, #R_KEY_MAX * 3         // even fully %-encoded it can't fit
    b.hi 7f
    mov x9, #R_VAL_MAX * 3
    cmp x24, x9
    b.hi 7f
    mov x0, x19
    mov x1, x22
    bl _url_decode
    cbz x0, 7f
    mov x25, x0
    mov x26, x1
    LA x27, l_dont_flash
3:  ldr x2, [x27], #8
    cbz x2, 4f
    mov x0, x25
    mov x1, x26
    bl _slice_eq_cstr
    cbnz x0, 7f
    b 3b
4:  mov x0, x23
    mov x1, x24
    bl _url_decode
    bl _trim
    mov x3, x0
    mov x4, x1
    cbnz x3, 5f
    mov x4, #0
5:  mov x0, #SK_OLD
    mov x1, x25
    mov x2, x26
    bl _session_put
7:  add x19, x19, x21
    add x19, x19, #1
    b 1b
9:  LEAVE

SECTION_CSTRING
l_dn_pw:      .asciz "password"
l_dn_pwc:     .asciz "password_confirmation"
l_dn_cur:     .asciz "current_password"
SECTION_CONST
.p2align 3
l_dont_flash: .quad l_dn_pw, l_dn_pwc, l_dn_cur, 0

// void _redirect_back() — 303 to url()->previous(): the Referer's path when
// it is http(s)://<this Host>/..., else the current path. The target is
// always a local path ("/x", never "//x" or "/\x") of printable ASCII.
FN _redirect_back
    ENTER
    LSTR x0, "\nreferer:"
    bl _request_header
    mov x19, x0
    mov x20, x1
    cbz x19, 5f
    LSTR x0, "\nhost:"
    bl _request_header
    mov x21, x0
    mov x22, x1
    cbz x21, 5f
    mov x0, x19                     // strip the scheme
    mov x1, x20
    LSTR x2, "http://"
    bl _slice_starts_cstr
    mov x9, #7
    cbnz x0, 1f
    mov x0, x19
    mov x1, x20
    LSTR x2, "https://"
    bl _slice_starts_cstr
    cbz x0, 5f
    mov x9, #8
1:  add x19, x19, x9
    sub x20, x20, x9
    cmp x20, x22                    // then this host, then '/'
    b.ls 5f
    mov x0, x19
    mov x1, x21
    mov x2, x22
    bl _mem_eq
    cbz x0, 5f
    add x19, x19, x22
    sub x20, x20, x22
    mov x0, x19
    mov x1, x20
    bl _vd_local_path
    cbnz x0, 6f
5:  TLDG x19, T_req_path
    TLDG x20, T_req_path_len
    mov x0, x19
    mov x1, x20
    bl _vd_local_path
    cbnz x0, 6f
    LSTR x19, "/"
    mov x20, #1
6:  mov x0, x19
    mov x1, x20
    mov x2, #303
    bl _redirect
    LEAVE

// bool _vd_local_path(ptr, len) — "/" + printable ASCII, not "//" or "/\"
FN _vd_local_path
    cbz x1, 8f
    ldrb w9, [x0]
    cmp w9, #47
    b.ne 8f
    cmp x1, #1
    b.eq 7f
    ldrb w9, [x0, #1]
    cmp w9, #47
    b.eq 8f
    cmp w9, #92
    b.eq 8f
    mov x9, #0
1:  cmp x9, x1
    b.hs 7f
    ldrb w10, [x0, x9]
    add x9, x9, #1
    cmp w10, #33
    b.lo 8f
    cmp w10, #126
    b.hi 8f
    b 1b
7:  mov x0, #1
    ret
8:  mov x0, #0
    ret
