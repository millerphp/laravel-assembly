// ============================================================================
//  App\Http\Controllers\PostController
// ============================================================================
.include "laravel.inc"

// GET /posts
FN _PostController_index
    ENTER
    bl _Post_all
    mov x1, x0
    LSTR x0, "posts"
    bl _view_with_collection
    VIEW "posts.index"
    LEAVE

// GET /posts/{slug}   — public function show(string $slug)
FN _PostController_show
    ENTER
    bl _Post_where_slug             // Post::where('slug', $slug)->first()
    cbnz x0, 1f
    mov x0, #404                    // ...OrFail()
    bl _abort
    LEAVE
1:  mov x2, x0
    bl _Post_all
    mov x1, x0
    LSTR x0, "post"
    bl _view_with_row
    VIEW "posts.show"
    LEAVE
