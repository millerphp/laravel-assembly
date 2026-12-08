# ============================================================================
#  App\Http\Controllers\HomeController
# ============================================================================
.include "laravel.inc"

# GET /
FN _HomeController_index
    ENTER
    WITH_LIT "title", "Welcome"
    LDG rsi, _requests_served
    inc rsi
    LSTR rdi, "requests"
    call _view_with_uint
    call _Post_all
    mov rsi, rax
    LSTR rdi, "posts"
    call _view_with_collection
    VIEW "welcome"
    LEAVE
