// ============================================================================
//  App\Http\Controllers\DocsController — /docs/{page} => view("docs.{page}")
// ============================================================================
.include "laravel.inc"

// GET /docs
FN _DocsController_index
    ENTER
    LSTR x0, "/docs/installation"
    bl _redirect_to
    LEAVE

// GET /docs/{page}   — public function show(string $page)
FN _DocsController_show
    ENTER
    mov x19, x0                     // page ptr
    mov x20, x1                     // page len
    // the slug must be [a-z-]{1,40}: it becomes part of a file path
    cbz x20, 9f
    cmp x20, #40
    b.hi 9f
    mov x9, #0
1:  cmp x9, x20
    b.hs 2f
    ldrb w10, [x19, x9]
    add x9, x9, #1
    cmp w10, #45                    // '-'
    b.eq 1b
    sub w10, w10, #97               // 'a'..'z'
    cmp w10, #25
    b.ls 1b
    b 9f
    // view name: "docs." . $page
2:  add x0, x20, #8
    bl _arena_alloc
    cbz x0, 9f
    mov x21, x0
    LSTR x1, "docs."
    bl _buf_cstr
    mov x1, x19
    mov x2, x20
    bl _mem_copy
    strb wzr, [x0]
    mov x0, x21
    add x1, x20, #5
    bl _view_exists
    cbz x0, 9f
    // highlight the sidebar: share "nav_{page}" => "active" ('-' becomes '_')
    add x0, x20, #8
    bl _arena_alloc
    cbz x0, 9f
    mov x22, x0
    LSTR x1, "nav_"
    bl _buf_cstr
    mov x9, #0
3:  cmp x9, x20
    b.hs 4f
    ldrb w10, [x19, x9]
    cmp w10, #45
    mov w11, #95
    csel w10, w11, w10, eq
    strb w10, [x0], #1
    add x9, x9, #1
    b 3b
4:  strb wzr, [x0]
    mov x0, x22
    LSTR x1, "active"
    bl _view_with_cstr
    LSTR x0, "page"
    mov x1, x19
    mov x2, x20
    bl _view_with
    mov x0, x21
    bl _view
    LEAVE
9:  mov x0, #404
    bl _abort
    LEAVE
