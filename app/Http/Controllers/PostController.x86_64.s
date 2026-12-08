# ============================================================================
#  App\Http\Controllers\PostController
# ============================================================================
.include "laravel.inc"

# GET /posts
FN _PostController_index
    ENTER
    call _Post_all
    mov rsi, rax
    LSTR rdi, "posts"
    call _view_with_collection
    VIEW "posts.index"
    LEAVE

# GET /posts/{slug}   — public function show(string $slug)
FN _PostController_show
    ENTER
    call _Post_where_slug                   # Post::where('slug', $slug)->first()
    test rax, rax
    jnz 1f
    mov edi, 404                            # ...OrFail()
    call _abort
    LEAVE
1:  mov rbx, rax
    call _Post_all
    mov rsi, rax
    mov rdx, rbx
    LSTR rdi, "post"
    call _view_with_row                     # ->with('post', $post)
    VIEW "posts.show"
    LEAVE
