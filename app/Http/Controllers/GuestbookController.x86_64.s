# ============================================================================
#  App\Http\Controllers\GuestbookController
# ============================================================================
.include "laravel.inc"

# GET /guestbook
FN _GuestbookController_index
    ENTER
    LSTR rdi, "signed"
    call _request_input
    test rax, rax
    jz 1f
    WITH_LIT "flash", "Thanks for signing the guestbook!"
1:  call _GuestbookEntry_all
    mov rsi, rax
    LSTR rdi, "entries"
    call _view_with_collection
    VIEW "guestbook"
    LEAVE

# POST /guestbook
#   $request->validate(['name' => 'required|max:40', 'message' => 'required|max:280'])
FN _GuestbookController_store
    ENTER
    LSTR rdi, "name"
    call _request_input
    mov rbx, rax                            # name ptr
    mov r12, rdx                            # name len
    LSTR rdi, "message"
    call _request_input
    mov r13, rax                            # message ptr
    mov r14, rdx                            # message len

    LSTR r15, "The name field is required."
    test r12, r12
    jz 5f
    LSTR r15, "The name field must not be greater than 40 characters."
    cmp r12, 40
    ja 5f
    LSTR r15, "The message field is required."
    test r14, r14
    jz 5f
    LSTR r15, "The message field must not be greater than 280 characters."
    cmp r14, 280
    ja 5f

    # valid: GuestbookEntry::create($validated)
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    mov rcx, r14
    call _GuestbookEntry_create
    LSTR rdi, "/guestbook?signed=1"
    mov esi, 19
    mov edx, 303
    call _redirect
    LEAVE

    # invalid: re-render with the error and old() input, 422
5:  mov edi, 422
    call _response_status
    WITH_CSTR "error", r15
    LSTR rdi, "old_name"
    mov rsi, rbx
    mov rdx, r12
    call _view_with
    LSTR rdi, "old_message"
    mov rsi, r13
    mov rdx, r14
    call _view_with
    call _GuestbookEntry_all
    mov rsi, rax
    LSTR rdi, "entries"
    call _view_with_collection
    VIEW "guestbook"
    LEAVE
