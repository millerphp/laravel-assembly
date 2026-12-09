// ============================================================================
//  App\Http\Controllers\AuthController — the demo login (Breeze-style).
//  The one user lives in database/tables/users.s (demo@example.com /
//  password); the guard is framework/Auth/Guard.arm64.s.
// ============================================================================
.include "laravel.inc"

// GET /login — the form; signed-in users go home (RedirectIfAuthenticated)
FN _AuthController_create
    ENTER
    bl _auth_id
    cbz x0, 1f
    LSTR x0, "/"
    bl _redirect_to
    LEAVE
1:  VIEW "auth.login"
    LEAVE

// POST /login
//   $credentials = $request->validate(['email' => 'required|email',
//                                      'password' => 'required']);
//   if (! Auth::attempt($credentials)) throw ValidationException::withMessages(
//       ['email' => trans('auth.failed')]);
//   $request->session()->regenerate();
//   return redirect('/', 303)->with('status', 'You are logged in.');
FN _AuthController_store
    ENTER
    LA x0, l_rules
    bl _validate
    cbz x0, 9f
    LSTR x0, "email"
    bl _request_input
    mov x19, x0
    mov x20, x1
    LSTR x0, "password"
    bl _request_input
    mov x2, x0
    mov x3, x1
    mov x0, x19
    mov x1, x20
    bl _auth_attempt
    cbnz x0, 1f
    LA x0, f_email
    LSTR x1, "These credentials do not match our records."
    bl _validation_error
    LEAVE
1:  bl _auth_login                  // regenerates the session id and token
    LSTR x0, "status"
    LSTR x1, "You are logged in."
    bl _session_flash_cstr
    LSTR x0, "/"
    mov x1, #1
    mov x2, #303
    bl _redirect
9:  LEAVE

// POST /logout
//   Auth::logout(); $request->session()->invalidate();
//   $request->session()->regenerateToken(); return redirect('/', 303);
FN _AuthController_destroy
    ENTER
    bl _auth_logout
    LSTR x0, "status"
    LSTR x1, "You are logged out."
    bl _session_flash_cstr
    LSTR x0, "/"
    mov x1, #1
    mov x2, #303
    bl _redirect
    LEAVE

SECTION_CSTRING
f_email:    .asciz "email"
r_email:    .asciz "required|email"
f_password: .asciz "password"
r_password: .asciz "required"
SECTION_CONST
.p2align 3
l_rules: .quad f_email, r_email, f_password, r_password, 0
