# ============================================================================
#  App\Http\Controllers\AuthController — the demo login (Breeze-style).
#  The one user lives in database/tables/users.s (demo@example.com /
#  password); the guard is framework/Auth/Guard.x86_64.s.
# ============================================================================
.include "laravel.inc"

# GET /login — the form; signed-in users go home (RedirectIfAuthenticated)
FN _AuthController_create
    ENTER
    call _auth_id
    test rax, rax
    jz 1f
    LSTR rdi, "/"
    call _redirect_to
    LEAVE
1:  VIEW "auth.login"
    LEAVE

# POST /login
#   $credentials = $request->validate(['email' => 'required|email',
#                                      'password' => 'required']);
#   if (! Auth::attempt($credentials)) throw ValidationException::withMessages(
#       ['email' => trans('auth.failed')]);
#   $request->session()->regenerate();
#   return redirect('/', 303)->with('status', 'You are logged in.');
FN _AuthController_store
    ENTER
    LA rdi, l_rules
    call _validate
    test rax, rax
    jz 9f
    LSTR rdi, "email"
    call _request_input
    mov rbx, rax
    mov r12, rdx
    LSTR rdi, "password"
    call _request_input
    mov rcx, rdx
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    call _auth_attempt
    test rax, rax
    jnz 1f
    LA rdi, f_email
    LSTR rsi, "These credentials do not match our records."
    call _validation_error
    LEAVE
1:  mov rdi, rax
    call _auth_login                        # regenerates the session id and token
    LSTR rdi, "status"
    LSTR rsi, "You are logged in."
    call _session_flash_cstr
    LSTR rdi, "/"
    mov esi, 1
    mov edx, 303
    call _redirect
9:  LEAVE

# POST /logout
#   Auth::logout(); $request->session()->invalidate();
#   $request->session()->regenerateToken(); return redirect('/', 303);
FN _AuthController_destroy
    ENTER
    call _auth_logout
    LSTR rdi, "status"
    LSTR rsi, "You are logged out."
    call _session_flash_cstr
    LSTR rdi, "/"
    mov esi, 1
    mov edx, 303
    call _redirect
    LEAVE

SECTION_CSTRING
f_email:    .asciz "email"
r_email:    .asciz "required|email"
f_password: .asciz "password"
r_password: .asciz "required"
SECTION_CONST
.p2align 3
l_rules: .quad f_email, r_email, f_password, r_password, 0
