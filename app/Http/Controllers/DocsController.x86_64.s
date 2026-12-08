# ============================================================================
#  App\Http\Controllers\DocsController — /docs/{page} => view("docs.{page}")
# ============================================================================
.include "laravel.inc"

# GET /docs
FN _DocsController_index
    ENTER
    LSTR rdi, "/docs/installation"
    call _redirect_to
    LEAVE

# GET /docs/{page}   — public function show(string $page)
FN _DocsController_show
    ENTER
    mov rbx, rdi                            # page ptr
    mov r12, rsi                            # page len
    # the slug must be [a-z-]{1,40}: it becomes part of a file path
    test r12, r12
    jz 9f
    cmp r12, 40
    ja 9f
    xor ecx, ecx
1:  cmp rcx, r12
    jae 2f
    movzx eax, byte ptr [rbx + rcx]
    inc rcx
    cmp eax, 45                             # '-'
    je 1b
    sub eax, 97                             # 'a'..'z'
    cmp eax, 25
    jbe 1b
    jmp 9f
    # view name: "docs." . $page
2:  lea rdi, [r12 + 8]
    call _arena_alloc
    test rax, rax
    jz 9f
    mov r13, rax
    mov rdi, rax
    LSTR rsi, "docs."
    call _buf_cstr
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r12
    call _mem_copy
    mov byte ptr [rax], 0
    mov rdi, r13
    lea rsi, [r12 + 5]
    call _view_exists
    test rax, rax
    jz 9f
    # highlight the sidebar: share "nav_{page}" => "active" ('-' becomes '_')
    lea rdi, [r12 + 8]
    call _arena_alloc
    test rax, rax
    jz 9f
    mov r14, rax
    mov rdi, rax
    LSTR rsi, "nav_"
    call _buf_cstr
    xor ecx, ecx
3:  cmp rcx, r12
    jae 4f
    movzx edx, byte ptr [rbx + rcx]
    cmp edx, 45
    mov esi, 95
    cmove edx, esi
    mov byte ptr [rax], dl
    inc rax
    inc rcx
    jmp 3b
4:  mov byte ptr [rax], 0
    mov rdi, r14
    LSTR rsi, "active"
    call _view_with_cstr
    LSTR rdi, "page"
    mov rsi, rbx
    mov rdx, r12
    call _view_with
    mov rdi, r13
    call _view
    LEAVE
9:  mov edi, 404
    call _abort
    LEAVE
