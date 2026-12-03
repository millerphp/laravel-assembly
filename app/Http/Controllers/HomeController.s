// ============================================================================
//  App\Http\Controllers\HomeController
// ============================================================================
.include "laravel.inc"

// GET /
FN _HomeController_index
    ENTER
    WITH_LIT "title", "Welcome"
    LDG x1, _requests_served
    add x1, x1, #1
    LSTR x0, "requests"
    bl _view_with_uint
    bl _Post_all
    mov x1, x0
    LSTR x0, "posts"
    bl _view_with_collection
    VIEW "welcome"
    LEAVE
