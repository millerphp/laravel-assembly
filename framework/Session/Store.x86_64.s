# ============================================================================
#  Illuminate\Session\Store + StartSession + VerifyCsrfToken
#  x86-64 port of Store.arm64.s.
#
#  Sessions live in a fixed in-memory table (SESS_MAX records, session.inc),
#  found by the 40-character id in the `laravel_session` cookie. A session
#  is created lazily — the first time a request needs one (csrf_token(), a
#  flash, a login) — so plain page views and bots don't churn the table.
#  The least recently used session is evicted when the table is full.
#
#  Flashed data (SK_FLASH, SK_ERROR, SK_OLD) is visible to the request that
#  flashed it and to the next one, then dropped — Laravel's ageFlashData().
#  The cookie is only sent when the browser doesn't have the id yet (a new
#  session, or a regenerated id after login/logout).
#
#  Routed web requests (everything but /api) run through _web_middleware:
#  StartSession, then VerifyCsrfToken for state-changing methods (419).
#
#  Threads (phase T): the table is shared, guarded by _sess_mutex. A request
#  works on its own copy (T_sess_work in the thread context): StartSession
#  copies the record in, _session_finish writes it back under the id it was
#  loaded with (or into a fresh slot) — Laravel's load-at-start /
#  save-at-end, so concurrent requests of one session are last-write-wins,
#  as with Laravel's file driver, and never see a half-written record.
# ============================================================================
.include "laravel.inc"
.include "session.inc"

BSS _sessions, (SESS_MAX*SESS_SIZE), 4

SECTION_DATA
.p2align 3
_sess_clock:       .quad 0          # LRU clock
_sess_mutex:       .quad 0          # guards _sessions and _sess_clock (phase T)

SECTION_CSTRING
l_alnum:      .ascii "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
l_cookie:     .asciz "laravel_session"
# tests/blade/oracle/render.php: TEST_CSRF_TOKEN
l_test_token: .asciz "TESTTOKEN0000000000000000000000000000000"

# ---------------------------------------------------------------------------
#  ids, tokens, comparisons
# ---------------------------------------------------------------------------
# bool _sess_rand_alnum(dst, n) — n random [A-Za-z0-9]. Unbiased: bytes
# >= 248 (= 4 * 62) are rejected. 0 when the system has no randomness.
# rbx = dst, r12 = n, r13 = index into the 64 random bytes at [rsp]
FN _sess_rand_alnum
    ENTER 64
    mov rbx, rdi
    mov r12, rsi
1:  test r12, r12
    jz 7f
    mov rdi, rsp
    mov esi, 64
    call _random_bytes
    test rax, rax
    js 8f
    xor r13d, r13d
2:  cmp r13, 64
    jae 1b
    test r12, r12
    jz 7f
    movzx eax, byte ptr [rsp + r13]
    inc r13
    cmp eax, 248
    jae 2b
    xor edx, edx
    mov ecx, 62
    div ecx                         # edx = byte % 62
    LA rcx, l_alnum
    movzx eax, byte ptr [rcx + rdx]
    mov byte ptr [rbx], al
    inc rbx
    dec r12
    jmp 2b
7:  mov eax, 1
    LEAVE
8:  xor eax, eax
    LEAVE

# bool _sess_new_ids(slot) — a fresh id and CSRF token
FN _sess_new_ids
    ENTER
    mov rbx, rdi
    lea rdi, [rbx + S_ID]
    mov esi, SESS_ID_LEN
    call _sess_rand_alnum
    test rax, rax
    jz 9f
    lea rdi, [rbx + S_TOKEN]
    mov esi, SESS_ID_LEN
    call _sess_rand_alnum
9:  LEAVE

# bool _ct_eq(a, b, len) — constant-time comparison of len bytes
FN _ct_eq
    xor r8d, r8d
    xor ecx, ecx
1:  cmp rcx, rdx
    jae 2f
    movzx r9d, byte ptr [rdi + rcx]
    movzx r10d, byte ptr [rsi + rcx]
    xor r9d, r10d
    or r8, r9
    inc rcx
    jmp 1b
2:  xor eax, eax
    test r8, r8
    sete al
    ret

# bool _ct_eq_slice(secret, secret_len, given, given_len) — equal slices.
# The time depends only on secret_len: every secret byte is compared (with 0
# past the end of a shorter input), and the length difference is folded in.
FN _ct_eq_slice
    mov r8, rsi
    xor r8, rcx                     # nonzero when the lengths differ
    test rcx, rcx                   # an empty input may have ptr 0
    cmovz rdx, rdi
    xor r9d, r9d
1:  cmp r9, rsi
    jae 2f
    movzx r10d, byte ptr [rdi + r9]
    xor r11d, r11d
    cmp r9, rcx
    cmovb r11, r9
    movzx eax, byte ptr [rdx + r11]
    mov r11d, 0                     # (mov keeps the flags)
    cmovae eax, r11d
    xor r10d, eax
    or r8, r10
    inc r9
    jmp 1b
2:  xor eax, eax
    test r8, r8
    sete al
    ret

# bool _is_token_shaped(ptr, len) — exactly SESS_ID_LEN [A-Za-z0-9]
FN _is_token_shaped
    cmp rsi, SESS_ID_LEN
    jne 8f
1:  test rsi, rsi
    jz 7f
    movzx eax, byte ptr [rdi]
    inc rdi
    dec rsi
    lea ecx, [rax - 48]
    cmp ecx, 10
    jb 1b
    or eax, 0x20
    lea ecx, [rax - 97]
    cmp ecx, 26
    jb 1b
8:  xor eax, eax
    ret
7:  mov eax, 1
    ret

# ---------------------------------------------------------------------------
#  the session table
# ---------------------------------------------------------------------------
# slot _sess_lookup(ptr, len) — the live session with this id, or 0. Every
# live id is compared in constant time.
FN _sess_lookup
    ENTER
    mov rbx, rdi
    mov r12, rsi
    call _is_token_shaped
    test rax, rax
    jz 8f
    LA r13, _sessions
    mov r14d, SESS_MAX
    xor r15d, r15d                  # match
1:  cmp qword ptr [r13 + S_USED], 0
    je 2f
    lea rdi, [r13 + S_ID]
    mov rsi, rbx
    mov edx, SESS_ID_LEN
    call _ct_eq
    test rax, rax
    jz 2f
    mov r15, r13
2:  add r13, SESS_SIZE
    dec r14
    jnz 1b
    mov rax, r15
    LEAVE
8:  xor eax, eax
    LEAVE

# slot _sess_alloc() — a free slot, else the least recently used one; emptied
FN _sess_alloc
    LA r8, _sessions
    mov r9d, SESS_MAX
    mov r10, r8                     # best
    mov r11, -1                     # best clock
1:  mov rax, qword ptr [r8 + S_USED]
    test rax, rax
    jz 3f
    cmp rax, r11
    jae 2f
    mov r11, rax
    mov r10, r8
2:  add r8, SESS_SIZE
    dec r9
    jnz 1b
    mov r8, r10
3:  mov qword ptr [r8 + S_USER], 0
    mov qword ptr [r8 + S_DLEN], 0
    mov rax, r8
    ret

# void _sess_touch(slot) — most recently used
FN _sess_touch
    LDG rax, _sess_clock
    inc rax
    STG rax, _sess_clock
    mov qword ptr [rdi + S_USED], rax
    ret

# void _sess_age(slot) — drop the flash data the previous request already
# saw, mark the rest as seen
# rbx = read cursor, r12 = write cursor, r13 = end, r14 = slot, r15 = size
FN _sess_age
    ENTER
    mov r14, rdi
    lea rbx, [rdi + S_DATA]
    mov r12, rbx
    mov r13, qword ptr [rdi + S_DLEN]
    add r13, rbx
1:  cmp rbx, r13
    jae 5f
    movzx eax, word ptr [rbx + R_KLEN]
    movzx ecx, word ptr [rbx + R_VLEN]
    lea r15, [rax + rcx + R_HDR]    # record size
    cmp byte ptr [rbx + R_KIND], SK_PUT
    je 3f
    cmp byte ptr [rbx + R_AGE], 0
    jne 4f                          # seen once already: drop
    mov byte ptr [rbx + R_AGE], 1
3:  mov rdi, r12
    mov rsi, rbx
    mov rdx, r15
    call _mem_copy                  # forward copy, dst <= src
    mov r12, rax
4:  add rbx, r15
    jmp 1b
5:  lea rax, [r14 + S_DATA]
    mov rcx, r12
    sub rcx, rax
    mov qword ptr [r14 + S_DLEN], rcx
    LEAVE

# ---------------------------------------------------------------------------
#  the current request's session
# ---------------------------------------------------------------------------
# void _session_reset() — per request, before anything else
FN _session_reset
    mov qword ptr fs:[T_sess_cur], 0
    mov qword ptr fs:[T_sess_cookie_due], 0
    mov qword ptr fs:[T_sess_orig + 40], 0  # not loaded from the table
    ret

# int _StartSession() — middleware: pick up the cookie's session (if it is
# still in the table) and age its flash data. Never creates one; see
# _session_ensure. Always passes the request on (0).
FN _StartSession
    ENTER
    LA rdi, l_cookie
    call _request_cookie
    test rax, rax
    jz 9f
    mov r12, rax
    mov r13, rdx
    LA rdi, _sess_mutex
    call _mutex_lock
    mov rdi, r12
    mov rsi, r13
    call _sess_lookup
    test rax, rax
    jz 8f
    mov rbx, rax
    mov rdi, rax
    call _sess_touch
    TLA r12, T_sess_work            # the request's copy
    mov rdx, qword ptr [rbx + S_DLEN]
    add rdx, S_DATA
    mov rdi, r12
    mov rsi, rbx
    call _mem_copy
    LA rdi, _sess_mutex
    call _mutex_unlock
    TLA rdi, T_sess_orig            # the id it was loaded under
    lea rsi, [r12 + S_ID]
    mov edx, SESS_ID_LEN
    call _mem_copy
    mov qword ptr fs:[T_sess_orig + 40], 1
    mov rdi, r12
    call _sess_age
    TSTG r12, T_sess_cur
9:  xor eax, eax
    LEAVE
8:  LA rdi, _sess_mutex
    call _mutex_unlock
    jmp 9b

# slot _session_ensure() — the current session, created (new id and token,
# cookie queued) when there is none. 0 only without randomness.
FN _session_ensure
    ENTER
    TLDG rbx, T_sess_cur
    test rbx, rbx
    jnz 9f
    TLA rbx, T_sess_work            # a new session: written to the table at the end
    mov qword ptr [rbx + S_USER], 0
    mov qword ptr [rbx + S_DLEN], 0
    mov qword ptr [rbx + S_USED], 1
    mov rdi, rbx
    call _sess_new_ids
    test rax, rax
    jnz 1f
    xor ebx, ebx                    # no randomness: no session
    jmp 9f
1:  TSTG rbx, T_sess_cur
    mov qword ptr fs:[T_sess_cookie_due], 1
9:  mov rax, rbx
    LEAVE

# void _session_finish() — queue the session cookie when the browser needs it
FN _session_finish
    ENTER
    TLDG rbx, T_sess_cur
    test rbx, rbx
    jz 9f
    TLA rax, T_sess_work
    cmp rbx, rax
    jne 5f                          # view:render's fake session lives in the table
    LA rdi, _sess_mutex
    call _mutex_lock
    xor r12d, r12d
    TLA r13, T_sess_orig
    cmp qword ptr [r13 + 40], 0
    je 2f
    mov rdi, r13
    mov esi, SESS_ID_LEN
    call _sess_lookup               # still there (not evicted meanwhile)?
    mov r12, rax
2:  test r12, r12
    jnz 3f
    call _sess_alloc
    mov r12, rax
3:  mov rdx, qword ptr [rbx + S_DLEN]
    add rdx, S_DATA
    mov rdi, r12
    mov rsi, rbx
    call _mem_copy
    mov rdi, r12
    call _sess_touch
    LA rdi, _sess_mutex
    call _mutex_unlock
5:  cmp qword ptr fs:[T_sess_cookie_due], 0
    je 9f
    LA rdi, l_cookie
    lea rsi, [rbx + S_ID]
    mov edx, SESS_ID_LEN
    call _response_cookie
9:  LEAVE

# void _session_regenerate() — session()->regenerate(): new id and CSRF
# token, same data (login). Creates the session if needed.
FN _session_regenerate
    ENTER
    call _session_ensure
    test rax, rax
    jz 9f
    mov rdi, rax
    call _sess_new_ids
    mov qword ptr fs:[T_sess_cookie_due], 1
9:  LEAVE

# void _session_invalidate() — session()->invalidate() + regenerateToken():
# no data, no user, new id and token (logout)
FN _session_invalidate
    ENTER
    call _session_ensure
    test rax, rax
    jz 9f
    mov qword ptr [rax + S_DLEN], 0
    mov qword ptr [rax + S_USER], 0
    mov rdi, rax
    call _sess_new_ids
    mov qword ptr fs:[T_sess_cookie_due], 1
9:  LEAVE

# (ptr, len) _session_token() — csrf_token(); starts a session if needed.
# (0, 0) only without randomness.
FN _session_token
    ENTER
    call _session_ensure
    test rax, rax
    jz 1f
    add rax, S_TOKEN
    mov edx, SESS_ID_LEN
    LEAVE
1:  xor edx, edx
    LEAVE

# ---------------------------------------------------------------------------
#  session data
# ---------------------------------------------------------------------------
# bool _sess_kind_match(want, kind) — SK_ANY accepts SK_PUT and SK_FLASH
_sess_kind_match:
    cmp rdi, rsi
    je 1f
    test rdi, rdi
    jnz 2f
    cmp rsi, SK_PUT
    je 1f
    cmp rsi, SK_FLASH
    je 1f
2:  xor eax, eax
    ret
1:  mov eax, 1
    ret

# (vptr, vlen, next) _session_find(kind, kptr, klen, from) — the first
# record at or after data offset `from` with this kind and key (kptr = 0:
# any key). next = the offset after it, or -1 when there is none. The value
# points into the session: copy it before writing to the session again.
# rbx = kind, r12 = kptr, r13 = klen, r14 = cursor, r15 = next record;
# [rsp] data start, [rsp+8] end, [rsp+16] record klen, [rsp+24] record vlen
FN _session_find
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    TLDG rax, T_sess_cur
    test rax, rax
    jz 8f
    lea r8, [rax + S_DATA]
    mov qword ptr [rsp], r8
    mov r9, qword ptr [rax + S_DLEN]
    add r9, r8
    mov qword ptr [rsp + 8], r9     # end
    lea r14, [r8 + rcx]             # cursor
1:  cmp r14, qword ptr [rsp + 8]
    jae 8f
    movzx eax, word ptr [r14 + R_KLEN]
    mov qword ptr [rsp + 16], rax
    movzx ecx, word ptr [r14 + R_VLEN]
    mov qword ptr [rsp + 24], rcx
    lea r15, [r14 + R_HDR]
    add r15, rax
    add r15, rcx                    # next record
    mov rdi, rbx
    movzx esi, byte ptr [r14 + R_KIND]
    call _sess_kind_match
    test rax, rax
    jz 3f
    test r12, r12
    jz 2f
    cmp qword ptr [rsp + 16], r13
    jne 3f
    lea rdi, [r14 + R_HDR]
    mov rsi, r12
    mov rdx, r13
    call _mem_eq
    test rax, rax
    jz 3f
2:  lea rax, [r14 + R_HDR]
    add rax, qword ptr [rsp + 16]
    mov rdx, qword ptr [rsp + 24]
    mov rcx, r15
    sub rcx, qword ptr [rsp]
    LEAVE
3:  mov r14, r15
    jmp 1b
8:  xor eax, eax
    xor edx, edx
    mov rcx, -1
    LEAVE

# void _session_forget(kind, kptr, klen) — remove every matching record
# (kptr = 0: every key of that kind)
# rbx = kind, r12 = kptr, r13 = klen, r14 = read, r15 = write;
# [rsp] session, [rsp+8] end, [rsp+16] record klen, [rsp+24] record size
FN _session_forget
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    TLDG rax, T_sess_cur
    test rax, rax
    jz 9f
    mov qword ptr [rsp], rax
    lea r14, [rax + S_DATA]         # read
    mov r15, r14                    # write
    mov rcx, qword ptr [rax + S_DLEN]
    add rcx, r14
    mov qword ptr [rsp + 8], rcx    # end
1:  cmp r14, qword ptr [rsp + 8]
    jae 5f
    movzx eax, word ptr [r14 + R_KLEN]
    mov qword ptr [rsp + 16], rax
    movzx ecx, word ptr [r14 + R_VLEN]
    lea rcx, [rax + rcx + R_HDR]
    mov qword ptr [rsp + 24], rcx   # size
    mov rdi, rbx
    movzx esi, byte ptr [r14 + R_KIND]
    call _sess_kind_match
    test rax, rax
    jz 3f
    test r12, r12
    jz 4f
    cmp qword ptr [rsp + 16], r13
    jne 3f
    lea rdi, [r14 + R_HDR]
    mov rsi, r12
    mov rdx, r13
    call _mem_eq
    test rax, rax
    jnz 4f
3:  mov rdi, r15
    mov rsi, r14
    mov rdx, qword ptr [rsp + 24]
    call _mem_copy
    mov r15, rax
4:  add r14, qword ptr [rsp + 24]
    jmp 1b
5:  mov rax, qword ptr [rsp]
    lea rcx, [rax + S_DATA]
    mov rdx, r15
    sub rdx, rcx
    mov qword ptr [rax + S_DLEN], rdx
9:  LEAVE

# bool _session_put(kind, kptr, klen, vptr, vlen) — store a copy (creating
# the session if needed). SK_PUT / SK_FLASH replace the key's put or flash
# value, SK_OLD replaces the key's old input, SK_ERROR appends. Refused (0)
# when the key or value is too long or the session's data area is full.
# rbx = kind, r12 = kptr, r13 = klen, r14 = vptr, r15 = vlen; [rsp] session
FN _session_put
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    cmp r13, R_KEY_MAX
    ja 8f
    cmp r15, R_VAL_MAX
    ja 8f
    call _session_ensure
    test rax, rax
    jz 8f
    mov qword ptr [rsp], rax
    cmp rbx, SK_ERROR
    je 1f
    mov edi, SK_ANY
    cmp rbx, SK_OLD
    cmove rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call _session_forget
1:  mov rax, qword ptr [rsp]
    mov rcx, qword ptr [rax + S_DLEN]
    lea rdx, [r13 + r15 + R_HDR]
    add rdx, rcx
    cmp rdx, S_DATA_CAP
    ja 8f
    mov qword ptr [rax + S_DLEN], rdx
    lea rdi, [rax + rcx + S_DATA]
    mov byte ptr [rdi + R_KIND], bl
    mov byte ptr [rdi + R_AGE], 0
    mov word ptr [rdi + R_KLEN], r13w
    mov word ptr [rdi + R_VLEN], r15w
    add rdi, R_HDR
    mov rsi, r12
    mov rdx, r13
    call _mem_copy
    mov rdi, rax
    mov rsi, r14
    mov rdx, r15
    call _mem_copy
    mov eax, 1
    LEAVE
8:  xor eax, eax
    LEAVE

# bool _session_flash_cstr(key_cstr, value_cstr) — session()->flash(k, v)
FN _session_flash_cstr
    ENTER
    mov rbx, rdi
    mov r12, rsi
    call _str_len
    mov r13, rax
    mov rdi, r12
    call _str_len
    mov r8, rax
    mov rcx, r12
    mov rdx, r13
    mov rsi, rbx
    mov edi, SK_FLASH
    call _session_put
    LEAVE

# ---------------------------------------------------------------------------
#  middleware
# ---------------------------------------------------------------------------
# int _web_middleware() — the "web" group for a matched route: StartSession,
# VerifyCsrfToken. /api routes have no session (the "api" group). Non-zero
# when it answered the request itself.
FN _web_middleware
    ENTER
    TLDG rbx, T_req_path
    TLDG r12, T_req_path_len
    mov rdi, rbx
    mov rsi, r12
    LSTR rdx, "/api"
    call _slice_starts_cstr
    test rax, rax
    jz 1f
    cmp r12, 4                      # "/api" or "/api/..."
    je 8f
    cmp byte ptr [rbx + 4], 47
    je 8f
1:  call _StartSession
    call _VerifyCsrfToken
    LEAVE
8:  xor eax, eax
    LEAVE

# int _VerifyCsrfToken() — reading requests pass; others need the session's
# token in the _token input or the X-CSRF-TOKEN header, else 419
FN _VerifyCsrfToken
    ENTER
    LSTR rdi, "GET"
    call _request_method_is
    test rax, rax
    jnz 7f
    LSTR rdi, "HEAD"
    call _request_method_is
    test rax, rax
    jnz 7f
    LSTR rdi, "OPTIONS"
    call _request_method_is
    test rax, rax
    jnz 7f
    TLDG rbx, T_sess_cur
    test rbx, rbx
    jz 8f                           # no session: nothing can match
    LSTR rdi, "_token"
    call _request_input
    test rdx, rdx
    jnz 1f
    LSTR rdi, "\nx-csrf-token:"
    call _request_header
1:  cmp rdx, SESS_ID_LEN
    jne 8f
    mov rdi, rax
    lea rsi, [rbx + S_TOKEN]
    mov edx, SESS_ID_LEN
    call _ct_eq
    test rax, rax
    jz 8f
7:  xor eax, eax
    LEAVE
8:  mov edi, 419
    call _abort
    mov eax, 1
    LEAVE

# ---------------------------------------------------------------------------
#  `laravel view:render` — a session with the oracle's fixed CSRF token,
#  seeded from the file named by $BLADE_STATE (tests/blade/run.sh sets it
#  to tests/blade/state/<case>.tsv when that exists). One entry per line:
#      kind <TAB> key [<TAB> value]
#  kind: error | old | session | flash | user (key = the user id).
#  Other lines (blank, # comments, unknown kinds) are ignored.
# ---------------------------------------------------------------------------
# rbx = session, r12 = cursor, r13 = end, r14 = line length, r15 = kinds;
# [rsp] kind length, [rsp+8] key, [rsp+16] key length, [rsp+24] value,
# [rsp+32] value length
FN _session_fake
    ENTER 48
    call _sess_alloc                # slot 0: the table is empty at startup
    mov rbx, rax
    lea rdi, [rbx + S_TOKEN]
    LA rsi, l_test_token
    mov edx, SESS_ID_LEN
    call _mem_copy
    lea rdi, [rbx + S_ID]
    LA rsi, l_test_token
    mov edx, SESS_ID_LEN
    call _mem_copy
    mov rdi, rbx
    call _sess_touch
    TSTG rbx, T_sess_cur
    LSTR rdi, "BLADE_STATE"
    call _env
    test rax, rax
    jz 9f
    mov rdi, rax
    mov rsi, rdx
    call _arena_dup
    test rax, rax
    jz 9f
    mov rdi, rax
    call _file_read
    test rax, rax
    jz 9f
    mov r12, rax                    # cursor
    lea r13, [rax + rdx]            # end
1:  cmp r12, r13
    jae 9f
    mov rdi, r12                    # line: [r12, r12 + r14)
    mov rsi, r13
    sub rsi, r12
    mov edx, 10
    call _mem_chr
    mov r14, r13
    sub r14, r12
    test rax, rax
    cmovns r14, rax
    mov rdi, r12                    # kind: [r12, r12 + [rsp])
    mov rsi, r14
    mov edx, 9
    call _mem_chr
    test rax, rax
    js 7f
    mov qword ptr [rsp], rax
    lea rcx, [r12 + rax + 1]
    mov qword ptr [rsp + 8], rcx    # key
    lea r8, [r12 + r14]
    mov r9, r8
    sub r9, rcx
    mov qword ptr [rsp + 16], r9    # key length (no value)
    mov qword ptr [rsp + 24], r8    # value: empty, at the end of the line
    mov qword ptr [rsp + 32], 0
    mov rdi, rcx
    mov rsi, r9
    mov edx, 9
    call _mem_chr
    test rax, rax
    js 2f
    mov rcx, qword ptr [rsp + 8]
    lea rdx, [rcx + rax + 1]
    mov qword ptr [rsp + 24], rdx
    mov rdx, qword ptr [rsp + 16]
    sub rdx, rax
    dec rdx
    mov qword ptr [rsp + 32], rdx   # value length
    mov qword ptr [rsp + 16], rax   # key length
2:  LA r15, l_state_kinds
3:  mov rdx, qword ptr [r15]
    add r15, 16
    test rdx, rdx
    jz 7f
    mov rdi, r12
    mov rsi, qword ptr [rsp]
    call _slice_eq_cstr
    test rax, rax
    jz 3b
    mov rdi, qword ptr [r15 - 8]
    test rdi, rdi
    jnz 4f
    mov rdi, qword ptr [rsp + 8]    # user <TAB> id
    mov rsi, qword ptr [rsp + 16]
    call _parse_uint
    mov qword ptr [rbx + S_USER], rax
    jmp 7f
4:  mov rsi, qword ptr [rsp + 8]
    mov rdx, qword ptr [rsp + 16]
    mov rcx, qword ptr [rsp + 24]
    mov r8, qword ptr [rsp + 32]
    call _session_put
7:  lea r12, [r12 + r14 + 1]
    jmp 1b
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
