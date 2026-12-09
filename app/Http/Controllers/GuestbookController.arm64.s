// ============================================================================
//  App\Http\Controllers\GuestbookController
// ============================================================================
.include "laravel.inc"

// GET /guestbook
FN _GuestbookController_index
    ENTER
    bl _GuestbookEntry_all
    mov x1, x0
    LSTR x0, "entries"
    bl _view_with_collection
    VIEW "guestbook"
    LEAVE

// POST /guestbook
//   $validated = $request->validate([
//       'name' => 'required|max:40', 'message' => 'required|max:400']);
//   GuestbookEntry::create($validated);
//   return redirect('/guestbook', 303)->with('status', 'Thanks ...');
// A failed validation redirects back with $errors and old() (Validator).
FN _GuestbookController_store
    ENTER
    LA x0, l_rules
    bl _validate
    cbz x0, 9f
    LSTR x0, "name"
    bl _request_input
    mov x19, x0
    mov x20, x1
    LSTR x0, "message"
    bl _request_input
    mov x2, x0
    mov x3, x1
    mov x0, x19
    mov x1, x20
    bl _GuestbookEntry_create
    LSTR x0, "status"
    LSTR x1, "Thanks for signing the guestbook!"
    bl _session_flash_cstr
    LSTR x0, "/guestbook"
    mov x1, #10
    mov x2, #303
    bl _redirect
9:  LEAVE

SECTION_CSTRING
f_name:    .asciz "name"
r_name:    .asciz "required|max:40"
f_message: .asciz "message"
r_message: .asciz "required|max:400"
SECTION_CONST
.p2align 3
l_rules: .quad f_name, r_name, f_message, r_message, 0
