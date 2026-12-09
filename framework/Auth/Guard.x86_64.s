# ============================================================================
#  Illuminate\Auth\SessionGuard — the demo login. The authenticated user's id
#  is kept in the session (S_USER); users come from database/tables/users.s.
#
#    Auth::attempt($credentials)  -> _auth_attempt(email, len, password, len)
#    Auth::login($user)           -> _auth_login(id)   (session regenerated)
#    Auth::logout()               -> _auth_logout()    (session invalidated)
#    auth()->check() / guest() / user() / id(), @auth, @guest in views
#
#  There is one guard: a guard name (auth('web'), @auth('admin')) is accepted
#  and ignored.
# ============================================================================
.include "laravel.inc"
.include "session.inc"
.include "database/schema.inc"

# id _auth_attempt(email_ptr, email_len, pass_ptr, pass_len) — 0 on failure.
# Every user's password is compared in constant time (_ct_eq_slice), whether
# or not the email matched.
FN _auth_attempt
    ENTER 48                                # [rsp] email ptr, +8 email len,
    mov qword ptr [rsp], rdi                # +16 pass ptr, +24 pass len,
    mov qword ptr [rsp + 8], rsi            # +32 user count
    mov qword ptr [rsp + 16], rdx
    mov qword ptr [rsp + 24], rcx
    LA rax, _User_table
    mov rcx, qword ptr [rax + COLL_COUNT]
    mov qword ptr [rsp + 32], rcx
    mov rbx, qword ptr [rax + COLL_ROWS]    # row cursor
    LA r12, _user_passwords                 # password cursor
    xor r14d, r14d                          # matching id
    mov r13d, 1                             # current id
1:  cmp r13, qword ptr [rsp + 32]
    ja 9f
    mov rdi, qword ptr [rsp]
    mov rsi, qword ptr [rsp + 8]
    mov rdx, qword ptr [rbx + F_USER_EMAIL * 8]
    call _slice_eq_cstr
    mov r15, rax                            # email matched
    mov rdi, qword ptr [r12]
    call _str_len
    mov rsi, rax
    mov rdi, qword ptr [r12]
    mov rdx, qword ptr [rsp + 16]
    mov rcx, qword ptr [rsp + 24]
    call _ct_eq_slice
    and rax, r15
    cmovnz r14, r13
    add rbx, USER_FIELDS * 8
    add r12, 8
    inc r13
    jmp 1b
9:  mov rax, r14
    LEAVE

# void _auth_login(id) — session()->regenerate(), then remember the user
FN _auth_login
    ENTER
    mov rbx, rdi
    call _session_regenerate
    TLDG rax, T_sess_cur
    test rax, rax
    jz 9f
    mov qword ptr [rax + S_USER], rbx
9:  LEAVE

# void _auth_logout() — forget the user, invalidate the session
FN _auth_logout
    jmp _session_invalidate

# id _auth_id() — 0 for a guest (or a user id that no longer exists)
FN _auth_id
    TLDG rcx, T_sess_cur
    xor eax, eax
    test rcx, rcx
    jz 1f
    mov rax, qword ptr [rcx + S_USER]
    LA rdx, _User_table
    mov rdx, qword ptr [rdx + COLL_COUNT]
    xor ecx, ecx
    cmp rax, rdx
    cmova rax, rcx
1:  ret

# row _auth_user_row() — the user's row in _User_table, or 0
FN _auth_user_row
    push rbp
    mov rbp, rsp
    call _auth_id
    test rax, rax
    jz 9f
    dec rax
    imul rax, rax, USER_FIELDS * 8
    LA rcx, _User_table
    add rax, qword ptr [rcx + COLL_ROWS]
9:  pop rbp
    ret

# ---------------------------------------------------------------------------
#  auth() in views — OBJ_AUTH; methods are (t,a,b) handler(recv, argv, argc)
# ---------------------------------------------------------------------------
# auth($guard = null)
FN _fn_auth
    mov eax, V_OBJECT
    mov edx, OBJ_AUTH
    xor ecx, ecx
    ret

# ->guard($name = null) — the one guard there is
FN _aum_guard
    jmp _fn_auth

FN _aum_check
    push rbp
    mov rbp, rsp
    call _auth_id
    xor edx, edx
    test rax, rax
    setne dl
    mov eax, V_BOOL
    xor ecx, ecx
    pop rbp
    ret

FN _aum_guest
    push rbp
    mov rbp, rsp
    call _auth_id
    xor edx, edx
    test rax, rax
    sete dl
    mov eax, V_BOOL
    xor ecx, ecx
    pop rbp
    ret

# ->id() — an int, null for a guest
FN _aum_id
    push rbp
    mov rbp, rsp
    call _auth_id
    mov rdx, rax
    mov eax, V_INT
    test rdx, rdx
    jnz 1f
    mov eax, V_NULL
1:  xor ecx, ecx
    pop rbp
    ret

# ->user() — the user's row (->id, ->name, ->email), null for a guest
FN _aum_user
    push rbp
    mov rbp, rsp
    call _auth_user_row
    mov rcx, rax
    LA rdx, _User_table
    mov eax, V_ROW
    test rcx, rcx
    jnz 1f
    mov eax, V_NULL
    xor edx, edx
1:  pop rbp
    ret

# ---------------------------------------------------------------------------
#  @auth / @guest [('guard')] ... [@elseauth / @elseguest / @else] ... @endauth
#  — conditionals like @if (cursor handler(at, end))
# ---------------------------------------------------------------------------
FN _bd_auth
    ENTER
    mov r12, rsi
    call _auth_id
    xor edi, edi
    test rax, rax
    setne dil
    mov rsi, r12
    call _if_tail
    LEAVE

FN _bd_guest
    ENTER
    mov r12, rsi
    call _auth_id
    xor edi, edi
    test rax, rax
    sete dil
    mov rsi, r12
    call _if_tail
    LEAVE

# @elseauth / @elseguest reached from a branch that ran: like @else
FN _bd_else_auth
    jmp _bd_else

# bool _else_auth_cond() — does the @elseauth / @elseguest in _dir_tok hold
# (_if_tail calls this while looking for the branch to run)
FN _else_auth_cond
    push rbp
    mov rbp, rsp
    push rbx
    sub rsp, 8
    TLA rax, T_dir_tok
    xor ebx, ebx
    cmp qword ptr [rax + DT_NLEN], 8        # "elseauth"; "elseguest" is 9
    sete bl
    call _auth_id
    xor ecx, ecx
    test rax, rax
    setne cl                                # authenticated
    mov eax, ecx
    xor eax, ebx
    xor eax, 1                              # elseauth: authenticated; elseguest: not
    add rsp, 8
    pop rbx
    pop rbp
    ret
