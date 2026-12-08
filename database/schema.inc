// ============================================================================
//  database/schema.inc — table shapes shared by the models (any architecture)
//  and the data files in database/tables/.
// ============================================================================

// posts: id, slug, title, author, date, excerpt, body
.equ POST_FIELDS, 7
.equ F_SLUG, 1

// guestbook_entries: name, message, number — each entry owns one fixed slot
.equ GB_MAX_ENTRIES, 50
.equ GB_NFIELDS, 3
.equ GB_SLOT, 512
.equ GB_NAME_MAX, 60
.equ GB_MSG_MAX, 400

