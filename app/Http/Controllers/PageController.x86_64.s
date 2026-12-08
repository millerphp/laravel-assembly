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
