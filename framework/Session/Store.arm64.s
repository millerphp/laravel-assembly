// ============================================================================
//  Illuminate\Session\Store + StartSession + VerifyCsrfToken
//
//  Sessions live in a fixed in-memory table (SESS_MAX records, session.inc),
//  found by the 40-character id in the `laravel_session` cookie. A session
//  is created lazily — the first time a request needs one (csrf_token(), a
//  flash, a login) — so plain page views and bots don't churn the table.
//  The least recently used session is evicted when the table is full.
//
//  Flashed data (SK_FLASH, SK_ERROR, SK_OLD) is visible to the request that
//  flashed it and to the next one, then dropped — Laravel's ageFlashData().
//  The cookie is only sent when the browser doesn't have the id yet (a new
//  session, or a regenerated id after login/logout).
//
//  Routed web requests (everything but /api) run through _web_middleware:
//  StartSession, then VerifyCsrfToken for state-changing methods (419).
//
//  Threads (phase T): the table is shared, guarded by _sess_mutex. A request
//  works on its own copy (T_sess_work in the thread context): StartSession
//  copies the record in, _session_finish writes it back under the id it was
//  loaded with (or into a fresh slot) — Laravel's load-at-start /
//  save-at-end, so concurrent requests of one session are last-write-wins,
//  as with Laravel's file driver, and never see a half-written record.
// ============================================================================
.include "laravel.inc"
.include "session.inc"

BSS _sessions, SESS_MAX * SESS_SIZE, 4

SECTION_DATA
.p2align 3
_sess_clock:       .quad 0          // LRU clock
_sess_mutex:       .quad 0          // guards _sessions and _sess_clock (phase T)

SECTION_CSTRING
l_alnum:      .ascii "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
l_cookie:     .asciz "laravel_session"
// tests/blade/oracle/render.php: TEST_CSRF_TOKEN
l_test_token: .asciz "TESTTOKEN0000000000000000000000000000000"

// ---------------------------------------------------------------------------
//  ids, tokens, comparisons
// ---------------------------------------------------------------------------
// bool _sess_rand_alnum(dst, n) — n random [A-Za-z0-9]. Unbiased: bytes
// >= 248 (= 4 * 62) are rejected. 0 when the system has no randomness.
FN _sess_rand_alnum
    ENTER
    sub sp, sp, #64
    mov x19, x0
    mov x20, x1
1:  cbz x20, 7f
    mov x0, sp
    mov x1, #64
    bl _random_bytes
    tbnz x0, #63, 8f
    mov x21, #0
2:  cmp x21, #64
    b.hs 1b
    cbz x20, 7f
    ldrb w9, [sp, x21]
    add x21, x21, #1
    cmp w9, #248
    b.hs 2b
    mov w10, #62
    udiv w11, w9, w10
    msub w9, w11, w10, w9
    LA x10, l_alnum
    ldrb w9, [x10, x9]
    strb w9, [x19], #1
    sub x20, x20, #1
    b 2b
7:  mov x0, #1
    add sp, sp, #64
    LEAVE
8:  mov x0, #0
    add sp, sp, #64
    LEAVE

// bool _sess_new_ids(slot) — a fresh id and CSRF token
FN _sess_new_ids
    ENTER
    mov x19, x0
    add x0, x19, #S_ID
    mov x1, #SESS_ID_LEN
    bl _sess_rand_alnum
    cbz x0, 9f
    add x0, x19, #S_TOKEN
    mov x1, #SESS_ID_LEN
    bl _sess_rand_alnum
9:  LEAVE

// bool _ct_eq(a, b, len) — constant-time comparison of len bytes
FN _ct_eq
    mov x9, #0
    mov x10, #0
1:  cmp x10, x2
    b.hs 2f
    ldrb w11, [x0, x10]
    ldrb w12, [x1, x10]
    eor w11, w11, w12
    orr x9, x9, x11
    add x10, x10, #1
    b 1b
2:  cmp x9, #0
    cset x0, eq
    ret

// bool _ct_eq_slice(secret, secret_len, given, given_len) — equal slices.
// The time depends only on secret_len: every secret byte is compared (with 0
// past the end of a shorter input), and the length difference is folded in.
FN _ct_eq_slice
    eor x9, x1, x3                  // nonzero when the lengths differ
    cmp x3, #0                      // an empty input may have ptr 0
    csel x2, x0, x2, eq
    mov x10, #0
1:  cmp x10, x1
    b.hs 2f
    ldrb w11, [x0, x10]
    cmp x10, x3
    csel x12, x10, xzr, lo
    ldrb w12, [x2, x12]
    csel w12, w12, wzr, lo
    eor w11, w11, w12
    orr x9, x9, x11
    add x10, x10, #1
    b 1b
2:  cmp x9, #0
    cset x0, eq
    ret

// bool _is_token_shaped(ptr, len) — exactly SESS_ID_LEN [A-Za-z0-9]
FN _is_token_shaped
    cmp x1, #SESS_ID_LEN
    b.ne 8f
1:  cbz x1, 7f
    ldrb w9, [x0], #1
    sub x1, x1, #1
    sub w10, w9, #48
    cmp w10, #10
    b.lo 1b
    orr w9, w9, #0x20
    sub w10, w9, #97
    cmp w10, #26
    b.lo 1b
8:  mov x0, #0
    ret
7:  mov x0, #1
    ret

// ---------------------------------------------------------------------------
//  the session table
// ---------------------------------------------------------------------------
// slot _sess_lookup(ptr, len) — the live session with this id, or 0. Every
// live id is compared in constant time.
FN _sess_lookup
    ENTER
    mov x19, x0
    mov x20, x1
    bl _is_token_shaped
    cbz x0, 8f
    LA x21, _sessions
    mov x22, #SESS_MAX
    mov x23, #0                     // match
1:  ldr x9, [x21, #S_USED]
    cbz x9, 2f
    add x0, x21, #S_ID
    mov x1, x19
    mov x2, #SESS_ID_LEN
    bl _ct_eq
    cbz x0, 2f
    mov x23, x21
2:  add x21, x21, #SESS_SIZE
    subs x22, x22, #1
    b.ne 1b
    mov x0, x23
    LEAVE
8:  mov x0, #0
    LEAVE

// slot _sess_alloc() — a free slot, else the least recently used one; emptied
FN _sess_alloc
    LA x9, _sessions
    mov x10, #SESS_MAX
    mov x11, x9                     // best
    mvn x12, xzr                    // best clock
1:  ldr x13, [x9, #S_USED]
    cbz x13, 3f
    cmp x13, x12
    b.hs 2f
    mov x12, x13
    mov x11, x9
2:  add x9, x9, #SESS_SIZE
    subs x10, x10, #1
    b.ne 1b
    mov x9, x11
3:  str xzr, [x9, #S_USER]
    str xzr, [x9, #S_DLEN]
    mov x0, x9
    ret

// void _sess_touch(slot) — most recently used
FN _sess_touch
    LA x9, _sess_clock
    ldr x10, [x9]
    add x10, x10, #1
    str x10, [x9]
    str x10, [x0, #S_USED]
    ret

// void _sess_age(slot) — drop the flash data the previous request already
// saw, mark the rest as seen
FN _sess_age
    ENTER
    mov x22, x0
    add x19, x0, #S_DATA            // read cursor
    mov x20, x19                    // write cursor
    ldr x9, [x0, #S_DLEN]
    add x21, x19, x9                // end
1:  cmp x19, x21
    b.hs 5f
    ldrh w9, [x19, #R_KLEN]
    ldrh w10, [x19, #R_VLEN]
    add x23, x9, x10
    add x23, x23, #R_HDR            // record size
    ldrb w9, [x19, #R_KIND]
    cmp w9, #SK_PUT
    b.eq 3f
    ldrb w9, [x19, #R_AGE]
    cbnz w9, 4f                     // seen once already: drop
    mov w9, #1
    strb w9, [x19, #R_AGE]
3:  mov x0, x20
    mov x1, x19
    mov x2, x23
    bl _mem_copy                    // forward copy, dst <= src
    mov x20, x0
4:  add x19, x19, x23
    b 1b
5:  add x9, x22, #S_DATA
    sub x9, x20, x9
    str x9, [x22, #S_DLEN]
    LEAVE

// ---------------------------------------------------------------------------
//  the current request's session
// ---------------------------------------------------------------------------
// void _session_reset() — per request, before anything else
FN _session_reset
    TSTG xzr, T_sess_cur, x9
    TSTG xzr, T_sess_cookie_due, x9
    TLA x9, T_sess_orig
    str xzr, [x9, #40]              // not loaded from the table
    ret

// int _StartSession() — middleware: pick up the cookie's session (if it is
// still in the table) and age its flash data. Never creates one; see
// _session_ensure. Always passes the request on (0).
FN _StartSession
    ENTER
    LA x0, l_cookie
    bl _request_cookie
    cbz x0, 9f
    mov x20, x0
    mov x21, x1
    LA x0, _sess_mutex
    bl _mutex_lock
    mov x0, x20
    mov x1, x21
    bl _sess_lookup
    cbz x0, 8f
    mov x19, x0
    bl _sess_touch
    TLA x20, T_sess_work            // the request's copy
    ldr x2, [x19, #S_DLEN]
    add x2, x2, #S_DATA
    mov x0, x20
    mov x1, x19
    bl _mem_copy
    LA x0, _sess_mutex
    bl _mutex_unlock
    TLA x0, T_sess_orig             // the id it was loaded under
    add x1, x20, #S_ID
    mov x2, #SESS_ID_LEN
    bl _mem_copy
    TLA x9, T_sess_orig
    mov x10, #1
    str x10, [x9, #40]
    mov x0, x20
    bl _sess_age
    TSTG x20, T_sess_cur, x9
9:  mov x0, #0
    LEAVE
8:  LA x0, _sess_mutex
    bl _mutex_unlock
    b 9b

// slot _session_ensure() — the current session, created (new id and token,
// cookie queued) when there is none. 0 only without randomness.
FN _session_ensure
    ENTER
    TLDG x19, T_sess_cur
    cbnz x19, 9f
    TLA x19, T_sess_work            // a new session: written to the table at the end
    str xzr, [x19, #S_USER]
    str xzr, [x19, #S_DLEN]
    mov x9, #1
    str x9, [x19, #S_USED]
    mov x0, x19
    bl _sess_new_ids
    cbnz x0, 1f
    mov x19, #0                     // no randomness: no session
    b 9f
1:  TSTG x19, T_sess_cur, x9
    mov x9, #1
    TSTG x9, T_sess_cookie_due, x10
9:  mov x0, x19
    LEAVE

// void _session_finish() — queue the session cookie when the browser needs it
FN _session_finish
    ENTER
    TLDG x19, T_sess_cur
    cbz x19, 9f
    TLA x9, T_sess_work
    cmp x19, x9
    b.ne 5f                         // view:render's fake session lives in the table
    LA x0, _sess_mutex
    bl _mutex_lock
    mov x20, #0
    TLA x21, T_sess_orig
    ldr x9, [x21, #40]
    cbz x9, 2f
    mov x0, x21
    mov x1, #SESS_ID_LEN
    bl _sess_lookup                 // still there (not evicted meanwhile)?
    mov x20, x0
2:  cbnz x20, 3f
    bl _sess_alloc
    mov x20, x0
3:  ldr x2, [x19, #S_DLEN]
    add x2, x2, #S_DATA
    mov x0, x20
    mov x1, x19
    bl _mem_copy
    mov x0, x20
    bl _sess_touch
    LA x0, _sess_mutex
    bl _mutex_unlock
5:  TLDG x9, T_sess_cookie_due
    cbz x9, 9f
    LA x0, l_cookie
    add x1, x19, #S_ID
    mov x2, #SESS_ID_LEN
    bl _response_cookie
9:  LEAVE

// void _session_regenerate() — session()->regenerate(): new id and CSRF
// token, same data (login). Creates the session if needed.
FN _session_regenerate
    ENTER
    bl _session_ensure
    cbz x0, 9f
    bl _sess_new_ids
    mov x9, #1
    TSTG x9, T_sess_cookie_due, x10
9:  LEAVE

// void _session_invalidate() — session()->invalidate() + regenerateToken():
// no data, no user, new id and token (logout)
FN _session_invalidate
    ENTER
    bl _session_ensure
    cbz x0, 9f
    str xzr, [x0, #S_DLEN]
    str xzr, [x0, #S_USER]
    bl _sess_new_ids
    mov x9, #1
    TSTG x9, T_sess_cookie_due, x10
9:  LEAVE

// (ptr, len) _session_token() — csrf_token(); starts a session if needed.
// (0, 0) only without randomness.
FN _session_token
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _session_ensure
    cbz x0, 1f
    add x0, x0, #S_TOKEN
    mov x1, #SESS_ID_LEN
    ldp x29, x30, [sp], #16
    ret
1:  mov x1, #0
    ldp x29, x30, [sp], #16
    ret

// ---------------------------------------------------------------------------
//  session data
// ---------------------------------------------------------------------------
// bool _sess_kind_match(want, kind) — SK_ANY accepts SK_PUT and SK_FLASH
_sess_kind_match:
    cmp x0, x1
    b.eq 1f
    cbnz x0, 2f
    cmp x1, #SK_PUT
    b.eq 1f
    cmp x1, #SK_FLASH
    b.eq 1f
2:  mov x0, #0
    ret
1:  mov x0, #1
    ret

// (vptr, vlen, next) _session_find(kind, kptr, klen, from) — the first
// record at or after data offset `from` with this kind and key (kptr = 0:
// any key). next = the offset after it, or -1 when there is none. The value
// points into the session: copy it before writing to the session again.
FN _session_find
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    TLDG x22, T_sess_cur
    cbz x22, 8f
    add x23, x22, #S_DATA
    ldr x9, [x22, #S_DLEN]
    add x24, x23, x9                // end
    add x25, x23, x3                // cursor
1:  cmp x25, x24
    b.hs 8f
    ldrh w26, [x25, #R_KLEN]
    ldrh w27, [x25, #R_VLEN]
    add x28, x25, #R_HDR
    add x28, x28, x26
    add x28, x28, x27               // next record
    mov x0, x19
    ldrb w1, [x25, #R_KIND]
    bl _sess_kind_match
    cbz x0, 3f
    cbz x20, 2f
    cmp x26, x21
    b.ne 3f
    add x0, x25, #R_HDR
    mov x1, x20
    mov x2, x21
    bl _mem_eq
    cbz x0, 3f
2:  add x0, x25, #R_HDR
    add x0, x0, x26
    mov x1, x27
    sub x2, x28, x23
    LEAVE
3:  mov x25, x28
    b 1b
8:  mov x0, #0
    mov x1, #0
    mov x2, #-1
    LEAVE

// void _session_forget(kind, kptr, klen) — remove every matching record
// (kptr = 0: every key of that kind)
FN _session_forget
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    TLDG x22, T_sess_cur
    cbz x22, 9f
    add x23, x22, #S_DATA           // read
    mov x24, x23                    // write
    ldr x9, [x22, #S_DLEN]
    add x25, x23, x9                // end
1:  cmp x23, x25
    b.hs 5f
    ldrh w26, [x23, #R_KLEN]
    ldrh w9, [x23, #R_VLEN]
    add x27, x26, x9
    add x27, x27, #R_HDR            // size
    mov x0, x19
    ldrb w1, [x23, #R_KIND]
    bl _sess_kind_match
    cbz x0, 3f
    cbz x20, 4f
    cmp x26, x21
    b.ne 3f
    add x0, x23, #R_HDR
    mov x1, x20
    mov x2, x21
    bl _mem_eq
    cbnz x0, 4f
3:  mov x0, x24
    mov x1, x23
    mov x2, x27
    bl _mem_copy
    mov x24, x0
4:  add x23, x23, x27
    b 1b
5:  add x9, x22, #S_DATA
    sub x9, x24, x9
    str x9, [x22, #S_DLEN]
9:  LEAVE

// bool _session_put(kind, kptr, klen, vptr, vlen) — store a copy (creating
// the session if needed). SK_PUT / SK_FLASH replace the key's put or flash
// value, SK_OLD replaces the key's old input, SK_ERROR appends. Refused (0)
// when the key or value is too long or the session's data area is full.
FN _session_put
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    cmp x21, #R_KEY_MAX
    b.hi 8f
    cmp x23, #R_VAL_MAX
    b.hi 8f
    bl _session_ensure
    cbz x0, 8f
    mov x24, x0
    cmp x19, #SK_ERROR
    b.eq 1f
    mov x0, #SK_ANY
    cmp x19, #SK_OLD
    csel x0, x19, x0, eq
    mov x1, x20
    mov x2, x21
    bl _session_forget
1:  ldr x25, [x24, #S_DLEN]
    add x9, x21, x23
    add x9, x9, #R_HDR
    add x10, x25, x9
    cmp x10, #S_DATA_CAP
    b.hi 8f
    str x10, [x24, #S_DLEN]
    add x0, x24, #S_DATA
    add x0, x0, x25
    strb w19, [x0, #R_KIND]
    strb wzr, [x0, #R_AGE]
    strh w21, [x0, #R_KLEN]
    strh w23, [x0, #R_VLEN]
    add x0, x0, #R_HDR
    mov x1, x20
    mov x2, x21
    bl _mem_copy
    mov x1, x22
    mov x2, x23
    bl _mem_copy
    mov x0, #1
    LEAVE
8:  mov x0, #0
    LEAVE

// bool _session_flash_cstr(key_cstr, value_cstr) — session()->flash(k, v)
FN _session_flash_cstr
    ENTER
    mov x19, x0
    mov x20, x1
    bl _str_len
    mov x21, x0
    mov x0, x20
    bl _str_len
    mov x4, x0
    mov x3, x20
    mov x2, x21
    mov x1, x19
    mov x0, #SK_FLASH
    bl _session_put
    LEAVE

// ---------------------------------------------------------------------------
//  middleware
// ---------------------------------------------------------------------------
// int _web_middleware() — the "web" group for a matched route: StartSession,
// VerifyCsrfToken. /api routes have no session (the "api" group). Non-zero
// when it answered the request itself.
FN _web_middleware
    ENTER
    TLDG x19, T_req_path
    TLDG x20, T_req_path_len
    mov x0, x19
    mov x1, x20
    LSTR x2, "/api"
    bl _slice_starts_cstr
    cbz x0, 1f
    cmp x20, #4                     // "/api" or "/api/..."
    b.eq 8f
    ldrb w9, [x19, #4]
    cmp w9, #47
    b.eq 8f
1:  bl _StartSession
    bl _VerifyCsrfToken
    LEAVE
8:  mov x0, #0
    LEAVE

// int _VerifyCsrfToken() — reading requests pass; others need the session's
// token in the _token input or the X-CSRF-TOKEN header, else 419
FN _VerifyCsrfToken
    ENTER
    LSTR x0, "GET"
    bl _request_method_is
    cbnz x0, 7f
    LSTR x0, "HEAD"
    bl _request_method_is
    cbnz x0, 7f
    LSTR x0, "OPTIONS"
    bl _request_method_is
    cbnz x0, 7f
    TLDG x19, T_sess_cur
    cbz x19, 8f                     // no session: nothing can match
    LSTR x0, "_token"
    bl _request_input
    cbnz x1, 1f
    LSTR x0, "\nx-csrf-token:"
    bl _request_header
1:  cmp x1, #SESS_ID_LEN
    b.ne 8f
    add x1, x19, #S_TOKEN
    mov x2, #SESS_ID_LEN
    bl _ct_eq
    cbz x0, 8f
7:  mov x0, #0
    LEAVE
8:  mov x0, #419
    bl _abort
    mov x0, #1
    LEAVE

// ---------------------------------------------------------------------------
//  `laravel view:render` — a session with the oracle's fixed CSRF token,
//  seeded from the file named by $BLADE_STATE (tests/blade/run.sh sets it
//  to tests/blade/state/<case>.tsv when that exists). One entry per line:
//      kind <TAB> key [<TAB> value]
//  kind: error | old | session | flash | user (key = the user id).
//  Other lines (blank, # comments, unknown kinds) are ignored.
// ---------------------------------------------------------------------------
FN _session_fake
    ENTER
    bl _sess_alloc                  // slot 0: the table is empty at startup
    mov x19, x0
    add x0, x19, #S_TOKEN
    LA x1, l_test_token
    mov x2, #SESS_ID_LEN
    bl _mem_copy
    add x0, x19, #S_ID
    LA x1, l_test_token
    mov x2, #SESS_ID_LEN
    bl _mem_copy
    mov x0, x19
    bl _sess_touch
    TSTG x19, T_sess_cur, x9
    LSTR x0, "BLADE_STATE"
    bl _env
    cbz x0, 9f
    bl _arena_dup
    cbz x0, 9f
    bl _file_read
    cbz x0, 9f
    mov x20, x0                     // cursor
    add x21, x0, x1                 // end
1:  cmp x20, x21
    b.hs 9f
    mov x0, x20                     // line: [x20, x20 + x22)
    sub x1, x21, x20
    mov w2, #10
    bl _mem_chr
    sub x22, x21, x20
    cmp x0, #0
    csel x22, x0, x22, ge
    mov x0, x20                     // kind: [x20, x20 + x23)
    mov x1, x22
    mov w2, #9
    bl _mem_chr
    tbnz x0, #63, 7f
    mov x23, x0
    add x24, x20, x23
    add x24, x24, #1                // key
    add x9, x20, x22
    sub x25, x9, x24                // key length (no value)
    mov x26, x9                     // value: empty, at the end of the line
    mov x27, #0
    mov x0, x24
    mov x1, x25
    mov w2, #9
    bl _mem_chr
    tbnz x0, #63, 2f
    add x26, x24, x0
    add x26, x26, #1
    sub x27, x25, x0
    sub x27, x27, #1                // value length
    mov x25, x0                     // key length
2:  LA x28, l_state_kinds
3:  ldr x2, [x28], #16
    cbz x2, 7f
    mov x0, x20
    mov x1, x23
    bl _slice_eq_cstr
    cbz x0, 3b
    ldur x0, [x28, #-8]
    cbnz x0, 4f
    mov x0, x24                     // user <TAB> id
    mov x1, x25
    bl _parse_uint
    str x0, [x19, #S_USER]
    b 7f
4:  mov x1, x24
    mov x2, x25
    mov x3, x26
    mov x4, x27
    bl _session_put
7:  add x20, x20, x22
    add x20, x20, #1
    b 1b
9:  LEAVE

SECTION_CSTRING
l_k_error:   .asciz "error"
l_k_old:     .asciz "old"
l_k_session: .asciz "session"
l_k_flash:   .asciz "flash"
l_k_user:    .asciz "user"
SECTION_CONST
.p2align 3
l_state_kinds:
    .quad l_k_error, SK_ERROR, l_k_old, SK_OLD, l_k_session, SK_PUT
    .quad l_k_flash, SK_FLASH, l_k_user, 0, 0, 0
