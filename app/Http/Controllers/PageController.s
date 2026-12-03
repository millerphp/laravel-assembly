// ============================================================================
//  App\Http\Controllers\PageController
// ============================================================================
.include "laravel.inc"

// GET /about
FN _PageController_about
    ENTER
    mov x0, #0
    bl _time
    LDG x9, _boot_time
    sub x1, x0, x9
    LSTR x0, "uptime"
    bl _view_with_uint
    LDG x1, _requests_served
    add x1, x1, #1
    LSTR x0, "requests"
    bl _view_with_uint
    VIEW "about"
    LEAVE

// GET /hello/{name}   — public function hello(string $name)
FN _PageController_hello
    ENTER
    mov x2, x1
    mov x1, x0
    LSTR x0, "name"
    bl _view_with
    VIEW "hello"
    LEAVE
