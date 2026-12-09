// ============================================================================
//  Illuminate\Foundation\Http\Middleware
//  A middleware returns 0 to pass the request on, non-zero to short-circuit
//  (after having written a response).
// ============================================================================
.include "laravel.inc"

// `artisan down` creates storage/framework/down
FN _PreventRequestsDuringMaintenance
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    LSTR x0, "storage/framework/down"
    bl _file_exists
    cbz x0, 1f
    mov x0, #503
    bl _abort
    mov x0, #1
1:  ldp x29, x30, [sp], #16
    ret

// "/posts/" -> 301 "/posts"
FN _RedirectTrailingSlash
    ENTER
    TLDG x19, T_req_path
    TLDG x20, T_req_path_len
    cmp x20, #2
    b.lo 8f
    sub x21, x20, #1
    ldrb w9, [x19, x21]
    cmp w9, #47
    b.ne 8f
    TLDG x22, T_req_query
    TLDG x23, T_req_query_len
    add x0, x20, x23
    add x0, x0, #2
    bl _arena_alloc
    cbz x0, 8f
    mov x24, x0
    mov x1, x19
    mov x2, x21
    bl _mem_copy
    cbz x23, 1f
    mov w9, #63
    strb w9, [x0], #1
    mov x1, x22
    mov x2, x23
    bl _mem_copy
1:  sub x1, x0, x24
    mov x0, x24
    mov x2, #301
    bl _redirect
    mov x0, #1
    LEAVE
8:  mov x0, #0
    LEAVE
