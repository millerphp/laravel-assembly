// ============================================================================
//  App\Http\Controllers\GuestbookController
// ============================================================================
.include "laravel.inc"

// GET /guestbook
FN _GuestbookController_index
    ENTER
    LSTR x0, "signed"
    bl _request_input
    cbz x0, 1f
    WITH_LIT "flash", "Thanks for signing the guestbook!"
1:  bl _GuestbookEntry_all
    mov x1, x0
    LSTR x0, "entries"
    bl _view_with_collection
    VIEW "guestbook"
    LEAVE

// POST /guestbook
//   $request->validate(['name' => 'required|max:40', 'message' => 'required|max:280'])
FN _GuestbookController_store
    ENTER
    LSTR x0, "name"
    bl _request_input
    mov x19, x0
    mov x20, x1
    LSTR x0, "message"
    bl _request_input
    mov x21, x0
    mov x22, x1

    LSTR x23, "The name field is required."
    cbz x20, 5f
    LSTR x23, "The name field must not be greater than 40 characters."
    cmp x20, #40
    b.hi 5f
    LSTR x23, "The message field is required."
    cbz x22, 5f
    LSTR x23, "The message field must not be greater than 280 characters."
    cmp x22, #280
    b.hi 5f

    // valid: GuestbookEntry::create($validated)
    mov x0, x19
    mov x1, x20
    mov x2, x21
    mov x3, x22
    bl _GuestbookEntry_create
    LSTR x0, "/guestbook?signed=1"
    mov x1, #19
    mov x2, #303
    bl _redirect
    LEAVE

    // invalid: re-render with the error and old() input, 422
5:  mov x0, #422
    bl _response_status
    WITH_CSTR "error", x23
    LSTR x0, "old_name"
    mov x1, x19
    mov x2, x20
    bl _view_with
    LSTR x0, "old_message"
    mov x1, x21
    mov x2, x22
    bl _view_with
    bl _GuestbookEntry_all
    mov x1, x0
    LSTR x0, "entries"
    bl _view_with_collection
    VIEW "guestbook"
    LEAVE
