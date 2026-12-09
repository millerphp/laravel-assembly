// ============================================================================
//  database/tables/guestbook_entries.s — storage behind App\Models\GuestbookEntry.
//  Pure data, shared by every architecture: 50 fixed GB_SLOT-byte slots, the row
//  pointer table the views iterate, and two seed rows (a DatabaseSeeder).
// ============================================================================
.include "laravel.inc"
.include "database/schema.inc"

.globl _gb_slots, _gb_rows_dyn, _gb_total, _gb_seed
BSS _gb_slots, GB_MAX_ENTRIES*GB_SLOT, 4
BSS _gb_rows_dyn, GB_MAX_ENTRIES*GB_NFIELDS*8, 4

SECTION_DATA
.p2align 3
/* entries ever created (seeds included) */
_gb_total: .quad 2

.globl _GuestbookEntry_table
_GuestbookEntry_table:
    .quad 2, GB_NFIELDS, _gb_fields, _gb_rows_dyn

SECTION_CSTRING
f_name:    .asciz "name"
f_message: .asciz "message"
f_number:  .asciz "number"
s1_name:   .asciz "Ada"
s1_msg:    .asciz "Finally, a framework where I can see every instruction. Lovely."
s1_num:    .asciz "#2"
s2_name:   .asciz "Grace"
s2_msg:    .asciz "Tried <script>alert(1)</script> in here. The escaping held up."
s2_num:    .asciz "#1"

SECTION_CONST
.p2align 3
_gb_fields: .quad f_name, f_message, f_number
_gb_seed:
    .quad s1_name, s1_msg, s1_num
    .quad s2_name, s2_msg, s2_num
