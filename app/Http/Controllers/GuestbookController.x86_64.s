# ============================================================================
#  App\Http\Controllers\GuestbookController
# ============================================================================
.include "laravel.inc"

# GET /guestbook
FN _GuestbookController_index
    ENTER
    call _GuestbookEntry_all
    mov rsi, rax
    LSTR rdi, "entries"
    call _view_with_collection
    VIEW "guestbook"
    LEAVE

# POST /guestbook
#   $validated = $request->validate([
#       'name' => 'required|max:40', 'message' => 'required|max:400']);
#   GuestbookEntry::create($validated);
#   return redirect('/guestbook', 303)->with('status', 'Thanks ...');
# A failed validation redirects back with $errors and old() (Validator).
FN _GuestbookController_store
    ENTER
    LA rdi, l_rules
    call _validate
    test rax, rax
    jz 9f
    LSTR rdi, "name"
    call _request_input
    mov rbx, rax
    mov r12, rdx
    LSTR rdi, "message"
    call _request_input
    mov rcx, rdx
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    call _GuestbookEntry_create
    LSTR rdi, "status"
    LSTR rsi, "Thanks for signing the guestbook!"
    call _session_flash_cstr
    LSTR rdi, "/guestbook"
    mov esi, 10
    mov edx, 303
    call _redirect
9:  LEAVE

SECTION_CSTRING
f_name:    .asciz "name"
r_name:    .asciz "required|max:40"
f_message: .asciz "message"
r_message: .asciz "required|max:400"
SECTION_CONST
.p2align 3
l_rules: .quad f_name, r_name, f_message, r_message, 0
