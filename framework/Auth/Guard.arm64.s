// ============================================================================
//  Illuminate\Auth\SessionGuard — the demo login. The authenticated user's id
//  is kept in the session (S_USER); users come from database/tables/users.s.
//
//    Auth::attempt($credentials)  -> _auth_attempt(email, len, password, len)
//    Auth::login($user)           -> _auth_login(id)   (session regenerated)
//    Auth::logout()               -> _auth_logout()    (session invalidated)
//    auth()->check() / guest() / user() / id(), @auth, @guest in views
//
//  There is one guard: a guard name (auth('web'), @auth('admin')) is accepted
//  and ignored.
// ============================================================================
.include "laravel.inc"
.include "session.inc"
.include "database/schema.inc"

// id _auth_attempt(email_ptr, email_len, pass_ptr, pass_len) — 0 on failure.
// Every user's password is compared in constant time (_ct_eq_slice), whether
// or not the email matched.
FN _auth_attempt
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    LA x23, _User_table
    ldr x24, [x23, #COLL_COUNT]
    ldr x25, [x23, #COLL_ROWS]
    LA x26, _user_passwords
    mov x27, #0                     // matching id
    mov x28, #1                     // current id
1:  cmp x28, x24
    b.hi 9f
    mov x0, x19
    mov x1, x20
    ldr x2, [x25, #F_USER_EMAIL * 8]
    bl _slice_eq_cstr
    mov x23, x0                     // email matched (x23 free after setup)
    ldr x0, [x26]
    bl _str_len
    mov x1, x0
    ldr x0, [x26]
    mov x2, x21
    mov x3, x22
    bl _ct_eq_slice
    and x9, x0, x23
    cmp x9, #0
    csel x27, x28, x27, ne
    add x25, x25, #USER_FIELDS * 8
    add x26, x26, #8
    add x28, x28, #1
    b 1b
9:  mov x0, x27
    LEAVE

// void _auth_login(id) — session()->regenerate(), then remember the user
FN _auth_login
    ENTER
    mov x19, x0
    bl _session_regenerate
    TLDG x9, T_sess_cur
    cbz x9, 9f
    str x19, [x9, #S_USER]
9:  LEAVE

// void _auth_logout() — forget the user, invalidate the session
FN _auth_logout
    b _session_invalidate

// id _auth_id() — 0 for a guest (or a user id that no longer exists)
FN _auth_id
    TLDG x9, T_sess_cur
    mov x0, #0
    cbz x9, 1f
    ldr x0, [x9, #S_USER]
    LA x10, _User_table
    ldr x10, [x10, #COLL_COUNT]
    cmp x0, x10
    csel x0, x0, xzr, ls
1:  ret

// row _auth_user_row() — the user's row in _User_table, or 0
FN _auth_user_row
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _auth_id
    cbz x0, 9f
    LA x9, _User_table
    sub x0, x0, #1
    ldr x10, [x9, #COLL_ROWS]
    mov x11, #USER_FIELDS * 8
    madd x0, x0, x11, x10
9:  ldp x29, x30, [sp], #16
    ret

// ---------------------------------------------------------------------------
//  auth() in views — OBJ_AUTH; methods are (t,a,b) handler(recv, argv, argc)
// ---------------------------------------------------------------------------
// auth($guard = null)
FN _fn_auth
    mov x0, #V_OBJECT
    mov x1, #OBJ_AUTH
    mov x2, #0
    ret

// ->guard($name = null) — the one guard there is
FN _aum_guard
    b _fn_auth

FN _aum_check
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _auth_id
    cmp x0, #0
    cset x1, ne
    mov x0, #V_BOOL
    mov x2, #0
    ldp x29, x30, [sp], #16
    ret

FN _aum_guest
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _auth_id
    cmp x0, #0
    cset x1, eq
    mov x0, #V_BOOL
    mov x2, #0
    ldp x29, x30, [sp], #16
    ret

// ->id() — an int, null for a guest
FN _aum_id
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _auth_id
    mov x1, x0
    mov x0, #V_INT
    cbnz x1, 1f
    mov x0, #V_NULL
1:  mov x2, #0
    ldp x29, x30, [sp], #16
    ret

// ->user() — the user's row (->id, ->name, ->email), null for a guest
FN _aum_user
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _auth_user_row
    mov x2, x0
    LA x1, _User_table
    mov x0, #V_ROW
    cbnz x2, 1f
    mov x0, #V_NULL
    mov x1, #0
1:  ldp x29, x30, [sp], #16
    ret

// ---------------------------------------------------------------------------
//  @auth / @guest [('guard')] ... [@elseauth / @elseguest / @else] ... @endauth
//  — conditionals like @if (cursor handler(at, end))
// ---------------------------------------------------------------------------
FN _bd_auth
    ENTER
    mov x20, x1
    bl _auth_id
    cmp x0, #0
    cset x0, ne
    mov x1, x20
    bl _if_tail
    LEAVE

FN _bd_guest
    ENTER
    mov x20, x1
    bl _auth_id
    cmp x0, #0
    cset x0, eq
    mov x1, x20
    bl _if_tail
    LEAVE

// @elseauth / @elseguest reached from a branch that ran: like @else
FN _bd_else_auth
    b _bd_else

// bool _else_auth_cond() — does the @elseauth / @elseguest in _dir_tok hold
// (_if_tail calls this while looking for the branch to run)
FN _else_auth_cond
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    TLA x9, T_dir_tok
    ldr x9, [x9, #DT_NLEN]
    cmp x9, #8                      // "elseauth"; "elseguest" is 9
    cset x10, eq
    str x10, [sp, #-16]!
    bl _auth_id
    ldr x10, [sp], #16
    cmp x0, #0
    cset x0, ne                     // authenticated
    eor x0, x0, x10
    eor x0, x0, #1                  // elseauth: authenticated; elseguest: not
    ldp x29, x30, [sp], #16
    ret
