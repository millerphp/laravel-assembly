# ============================================================================
#  App\Http\Controllers\PageController
# ============================================================================
.include "laravel.inc"

# GET /about
FN _PageController_about
    ENTER
    xor edi, edi
    call _time
    LDG rcx, _boot_time
    sub rax, rcx
    mov rsi, rax
    LSTR rdi, "uptime"
    call _view_with_uint
    LDG rsi, _requests_served
    inc rsi
    LSTR rdi, "requests"
    call _view_with_uint
    VIEW "about"
    LEAVE

# GET /hello/{name}   — public function hello(string $name)
FN _PageController_hello
    ENTER
    mov rdx, rsi
    mov rsi, rdi
    LSTR rdi, "name"
    call _view_with
    VIEW "hello"
    LEAVE

# PUT|PATCH|DELETE /spoof — answers with the method the router saw, so a
# POST form with @method('PUT') shows method spoofing at work
FN _PageController_spoof
    ENTER
    LSTR rdi, "text/plain; charset=UTF-8"
    call _response_type
    LSTR rdi, "Method: "
    call _echo_cstr
    TLDG rdi, T_req_method
    TLDG rsi, T_req_method_len
    call _echo
    LSTR rdi, "\n"
    call _echo_cstr
    LEAVE

# GET /blade — the Blade showcase (resources/views/blade.blade.html)
FN _PageController_blade
    ENTER
    call _Post_all
    mov rsi, rax
    LSTR rdi, "posts"
    call _view_with_collection
    VIEW "blade"
    LEAVE

# POST /blade — validates the showcase form and redirects back:
#   $request->validate(['name' => 'required|max:20', 'email' => 'required|email',
#                       'plan' => 'required|in:hobby,team']);
#   return redirect('/blade#forms', 303)->with('status', '...');
# Nothing is stored; a failure redirects back with $errors and old().
FN _PageController_bladeForm
    ENTER
    LA rdi, l_showcase_rules
    call _validate
    test rax, rax
    jz 9f
    LSTR rdi, "status"
    LSTR rsi, "Validation passed. (The showcase stores nothing.)"
    call _session_flash_cstr
    LSTR rdi, "/blade#forms"
    mov esi, 12
    mov edx, 303
    call _redirect
9:  LEAVE

SECTION_CSTRING
sf_name:  .asciz "name"
sr_name:  .asciz "required|max:20"
sf_email: .asciz "email"
sr_email: .asciz "required|email"
sf_plan:  .asciz "plan"
sr_plan:  .asciz "required|in:hobby,team"
SECTION_CONST
.p2align 3
l_showcase_rules: .quad sf_name, sr_name, sf_email, sr_email, sf_plan, sr_plan, 0
