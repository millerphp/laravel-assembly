# ============================================================================
#  App\Models\Post — an Eloquent-ish model backed by a static table
#  (rows live in database/tables/posts.s, shared by every architecture)
#
#    Post::all()                    -> _Post_all
#    Post::where('slug', $s)->first() -> _Post_where_slug(ptr, len)
# ============================================================================
.include "laravel.inc"
.include "database/schema.inc"

FN _Post_all
    LA rax, _Post_table
    ret

# row _Post_where_slug(ptr, len) — 0 when not found
FN _Post_where_slug
    ENTER
    mov rbx, rdi
    mov r12, rsi
    LA rax, _Post_table
    mov r13, qword ptr [rax + COLL_COUNT]
    mov r14, qword ptr [rax + COLL_ROWS]
1:  test r13, r13
    jz 8f
    mov rdi, rbx
    mov rsi, r12
    mov rdx, qword ptr [r14 + F_SLUG * 8]
    call _slice_eq_cstr
    test rax, rax
    jnz 2f
    add r14, POST_FIELDS * 8
    dec r13
    jmp 1b
2:  mov rax, r14
    LEAVE
8:  xor eax, eax
    LEAVE
