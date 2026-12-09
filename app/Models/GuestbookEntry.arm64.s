// ============================================================================
//  App\Models\GuestbookEntry — in-memory, newest first, capped at 50 rows.
//  Each entry owns a fixed GB_SLOT-byte slot, recycled ring-buffer style.
//  Storage and seed rows: database/tables/guestbook_entries.s
// ============================================================================
.include "laravel.inc"
.include "database/schema.inc"

FN _GuestbookEntry_all
    LA x0, _GuestbookEntry_table
    ret

// void _GuestbookEntry_boot() — seed rows (like a DatabaseSeeder)
FN _GuestbookEntry_boot
    LA x0, _gb_rows_dyn
    LA x1, _gb_seed
    mov x2, #GB_NFIELDS * 2 * 8
    b _mem_copy

// (dst_end) internal: copy at most x3 bytes of slice (x1,x2) to x0, NUL-terminate
_gb_copy:
    cmp x2, x3
    csel x2, x2, x3, lo
1:  cbz x2, 2f
    ldrb w9, [x1], #1
    strb w9, [x0], #1
    sub x2, x2, #1
    b 1b
2:  strb wzr, [x0]
    ret

// void _GuestbookEntry_create(name_ptr, name_len, msg_ptr, msg_len)
FN _GuestbookEntry_create
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    // slot = total % MAX
    LA x23, _gb_total
    ldr x24, [x23]
    mov x9, #GB_MAX_ENTRIES
    udiv x10, x24, x9
    msub x10, x10, x9, x24
    mov x9, #GB_SLOT
    LA x25, _gb_slots
    madd x25, x10, x9, x25          // slot base
    // name @0, number @GB_OFF_NUMBER, message @GB_OFF_MESSAGE
    mov x0, x25
    mov x1, x19
    mov x2, x20
    mov x3, #GB_NAME_MAX
    bl _gb_copy
    add x0, x25, #GB_OFF_NUMBER
    mov w9, #35                     // '#'
    strb w9, [x0], #1
    add x1, x24, #1
    bl _buf_uint
    strb wzr, [x0]
    add x0, x25, #GB_OFF_MESSAGE
    mov x1, x21
    mov x2, x22
    mov x3, #GB_MSG_MAX
    bl _gb_copy
    add x24, x24, #1
    str x24, [x23]
    // shift rows down by one (dropping the oldest when full)
    LA x26, _GuestbookEntry_table
    ldr x27, [x26, #COLL_COUNT]
    cmp x27, #GB_MAX_ENTRIES
    b.lo 1f
    mov x27, #GB_MAX_ENTRIES - 1
1:  LA x28, _gb_rows_dyn
2:  cbz x27, 3f
    mov x9, #GB_NFIELDS * 8
    mul x10, x27, x9                // dst row offset
    sub x11, x10, x9                // src row offset
    add x10, x28, x10
    add x11, x28, x11
    ldp x12, x13, [x11]
    stp x12, x13, [x10]
    ldr x12, [x11, #16]
    str x12, [x10, #16]
    sub x27, x27, #1
    b 2b
3:  str x25, [x28]                  // name
    add x9, x25, #GB_OFF_MESSAGE
    str x9, [x28, #8]               // message
    add x9, x25, #GB_OFF_NUMBER
    str x9, [x28, #16]              // number
    ldr x9, [x26, #COLL_COUNT]
    add x9, x9, #1
    cmp x9, #GB_MAX_ENTRIES
    mov x10, #GB_MAX_ENTRIES
    csel x9, x9, x10, ls
    str x9, [x26, #COLL_COUNT]
    LEAVE
