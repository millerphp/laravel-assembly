// ============================================================================
//  App\Models\Post — an Eloquent-ish model backed by a static table
//  (rows live in database/tables/posts.s, shared by every architecture)
//
//    Post::all()                    -> _Post_all
//    Post::where('slug', $s)->first() -> _Post_where_slug(ptr, len)
// ============================================================================
.include "laravel.inc"

.include "database/schema.inc"

FN _Post_all
    LA x0, _Post_table
    ret

// row _Post_where_slug(ptr, len) — 0 when not found
FN _Post_where_slug
    ENTER
    mov x19, x0
    mov x20, x1
    LA x21, _Post_table
    ldr x22, [x21, #COLL_COUNT]
    ldr x23, [x21, #COLL_ROWS]
1:  cbz x22, 8f
    mov x0, x19
    mov x1, x20
    ldr x2, [x23, #F_SLUG * 8]
    bl _slice_eq_cstr
    cbnz x0, 2f
    add x23, x23, #POST_FIELDS * 8
    sub x22, x22, #1
    b 1b
2:  mov x0, x23
    LEAVE
8:  mov x0, #0
    LEAVE
