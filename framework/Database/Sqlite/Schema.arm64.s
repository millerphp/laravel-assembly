// ============================================================================
//  SQLite schema (AArch64) — the rows of sqlite_schema (the table b-tree on
//  page 1), cached per pager in the persistent heap.
//  Contract: framework/View/ENGINE.md, "SQLite storage"; layouts: sqlite.inc.
//
//    (schema, err) _schema_get(pager)      cached; loaded on first use
//    (schema, err) _schema_load(pager)     always reads (caller owns it)
//    void          _schema_free(schema)
//    entry* | 0    _schema_find(schema, name_ptr, name_len)   ASCII case-insensitive
//
//  The pager drops the cached schema whenever the file changed (its page
//  cache is dropped then too). Parsing the CREATE statements is D3's job;
//  here they are kept verbatim (SE_SQL).
// ============================================================================
.include "laravel.inc"
.include "sqlite.inc"

SECTION_TEXT

// (schema, err) _schema_get(pager)
FN _schema_get
    ENTER
    mov x19, x0
    ldr x0, [x19, #PG_SCHEMA]
    cbnz x0, 1f
    mov x0, x19
    bl _schema_load
    cbnz x1, 9f
    str x0, [x19, #PG_SCHEMA]
1:  mov x1, #SQ_OK
9:  LEAVE

// void _schema_free(schema) — 0 is ignored
FN _schema_free
    ENTER
    cbz x0, 9f
    mov x19, x0
    ldr x20, [x19, #SCH_ENTRIES]
    ldr x21, [x19, #SCH_COUNT]
1:  cbz x21, 2f
    ldr x0, [x20, #SE_MEM]
    bl _heap_free
    add x20, x20, #SE_SIZE
    sub x21, x21, #1
    b 1b
2:  ldr x0, [x19, #SCH_ENTRIES]
    bl _heap_free
    mov x0, x19
    bl _heap_free
9:  LEAVE

// bool slice_eq_lit(ptr, len, cstr) — exact
.macro KIND_IS lit, kind
    mov x0, x22
    mov x1, x23
    LSTR x2, "\lit"
    bl _slice_eq_cstr
    mov x9, #\kind
    cbnz x0, 7f
.endm

// (schema, err) _schema_load(pager)
//   Every row of sqlite_schema in rowid order: type, name, tbl_name,
//   rootpage, sql. A row that is not (text, text, text, int|null,
//   text|null) is SQ_CORRUPT. Tables whose root page is an index b-tree
//   are flagged SEF_WITHOUT_ROWID.
FN _schema_load
    ENTER
    sub sp, sp, #(CUR_SIZE + 5 * 24 + 16)
    mov x19, x0
    mov x0, #SCH_SIZE
    bl _heap_alloc
    cbz x0, 91f
    mov x20, x0                     // schema
    ldr x9, [x19, #PG_COOKIE]
    str x9, [x20, #SCH_COOKIE]
    ldr x9, [x19, #PG_NPAGES]
    cbz x9, 50f                     // empty database
    mov x0, sp
    mov x1, x19
    mov x2, #1
    mov x3, #BT_TABLE
    bl _bt_cursor_init
    mov x0, sp
    bl _bt_first
    cbnz x0, 90f
10: cbnz x1, 40f
    mov x0, sp
    bl _bt_payload
    cbnz x2, 92f
    add x2, sp, #CUR_SIZE
    mov x3, #5
    mov x4, #0
    bl _rec_decode
    cbnz x1, 90f
    cmp x0, #5
    b.lo 93f
    add x21, sp, #CUR_SIZE          // slots
    // type, name, tbl_name: text; rootpage: int or null; sql: text or null
    ldr x9, [x21, #0]
    cmp x9, #V_STR
    b.ne 93f
    ldr x9, [x21, #24]
    cmp x9, #V_STR
    b.ne 93f
    ldr x9, [x21, #48]
    cmp x9, #V_STR
    b.ne 93f
    ldr x9, [x21, #72]
    cmp x9, #V_INT
    b.eq 11f
    cmp x9, #V_NULL
    b.ne 93f
    str xzr, [x21, #80]
11: ldr x9, [x21, #96]
    cmp x9, #V_STR
    b.eq 12f
    cmp x9, #V_NULL
    b.ne 93f
12: // room for one more entry
    ldr x9, [x20, #SCH_COUNT]
    ldr x10, [x20, #SCH_CAP]
    cmp x9, x10
    b.lo 14f
    lsl x22, x10, #1
    cmp x22, #16
    mov x9, #16
    csel x22, x9, x22, lo           // new capacity
    mov x9, #SE_SIZE
    mul x0, x22, x9
    bl _heap_alloc
    cbz x0, 91f
    mov x23, x0
    ldr x1, [x20, #SCH_ENTRIES]
    ldr x9, [x20, #SCH_COUNT]
    mov x10, #SE_SIZE
    mul x2, x9, x10
    cbz x1, 13f
    bl _sq_copy
    ldr x0, [x20, #SCH_ENTRIES]
    bl _heap_free
13: str x23, [x20, #SCH_ENTRIES]
    str x22, [x20, #SCH_CAP]
14: ldr x9, [x20, #SCH_COUNT]
    mov x10, #SE_SIZE
    ldr x22, [x20, #SCH_ENTRIES]
    madd x22, x9, x10, x22          // the new entry
    // one heap block for the four strings, each NUL-terminated
    ldr x0, [x21, #16]
    ldr x9, [x21, #40]
    add x0, x0, x9
    ldr x9, [x21, #64]
    add x0, x0, x9
    ldr x9, [x21, #96]
    cmp x9, #V_STR
    b.ne 15f
    ldr x9, [x21, #112]
    add x0, x0, x9
15: add x0, x0, #4
    bl _heap_alloc
    cbz x0, 91f
    str x0, [x22, #SE_MEM]
    mov x23, x0                     // write position
    mov x24, #0                     // field: 0 type, 1 name, 2 tbl_name, 4 sql
    mov x25, #0                     // SE_ offset of the field's pointer
16: mov x9, #24
    mul x9, x24, x9
    add x26, x21, x9                // slot
    ldr x9, [x26]
    cmp x9, #V_STR
    b.ne 17f
    add x9, x22, x25
    ldr x2, [x26, #16]
    stp x23, x2, [x9]               // ptr, len
    mov x0, x23
    ldr x1, [x26, #8]
    bl _sq_copy
    strb wzr, [x0]
    add x23, x0, #1
17: add x24, x24, #1
    add x25, x25, #16
    cmp x24, #3
    b.ne 18f
    mov x24, #4                     // skip rootpage
    mov x25, #SE_SQL
18: cmp x24, #5
    b.lo 16b
    ldr x9, [x21, #80]
    lsr x10, x9, #32
    cbnz x10, 93f                   // not a page number
    str x9, [x22, #SE_ROOT]
    ldr x9, [sp, #CUR_ROWID]
    str x9, [x22, #SE_ROWID]
    ldp x22, x23, [x22, #SE_TYPE]   // kind from the type
    KIND_IS "table", SEK_TABLE
    KIND_IS "index", SEK_INDEX
    KIND_IS "view", SEK_VIEW
    KIND_IS "trigger", SEK_TRIGGER
    mov x9, #SEK_OTHER
7:  ldr x10, [x20, #SCH_COUNT]
    mov x11, #SE_SIZE
    ldr x12, [x20, #SCH_ENTRIES]
    madd x12, x10, x11, x12
    str x9, [x12, #SE_KIND]
    add x10, x10, #1
    str x10, [x20, #SCH_COUNT]
    mov x0, sp
    bl _bt_next
    cbnz x0, 90f
    b 10b

40: // WITHOUT ROWID tables: their root page is an index b-tree
    ldr x21, [x20, #SCH_ENTRIES]
    ldr x22, [x20, #SCH_COUNT]
41: cbz x22, 50f
    ldr x9, [x21, #SE_KIND]
    cmp x9, #SEK_TABLE
    b.ne 43f
    ldr x1, [x21, #SE_ROOT]
    cbz x1, 43f
    mov x0, x19
    bl _pager_get
    cbnz x1, 92f
    ldr x9, [x21, #SE_ROOT]
    cmp x9, #1
    mov x9, #0
    mov x10, #100
    csel x9, x10, x9, eq
    ldrb w9, [x0, x9]
    cmp w9, #BTP_LEAF_INDEX
    b.eq 42f
    cmp w9, #BTP_INTERIOR_INDEX
    b.ne 43f
42: mov x9, #SEF_WITHOUT_ROWID
    str x9, [x21, #SE_FLAGS]
43: add x21, x21, #SE_SIZE
    sub x22, x22, #1
    b 41b

50: mov x0, x20
    mov x1, #SQ_OK
    add sp, sp, #(CUR_SIZE + 5 * 24 + 16)
    LEAVE
90: mov x21, x0                     // x0 = err
    b 99f
91: mov x21, #SQ_NOMEM
    b 99f
92: mov x21, x1                     // _pager_get: x1; _bt_payload: x2
    cbnz x21, 99f
    mov x21, x2
    b 99f
93: mov x21, #SQ_CORRUPT
99: mov x0, x20
    bl _schema_free
    mov x0, #0
    mov x1, x21
    add sp, sp, #(CUR_SIZE + 5 * 24 + 16)
    LEAVE

// entry* | 0 _schema_find(schema, name_ptr, name_len) — ASCII case-insensitive
FN _schema_find
    ENTER
    mov x19, x1
    mov x20, x2
    ldr x21, [x0, #SCH_ENTRIES]
    ldr x22, [x0, #SCH_COUNT]
1:  cbz x22, 8f
    ldr x3, [x21, #SE_NAMELEN]
    cmp x3, x20
    b.ne 2f
    ldr x2, [x21, #SE_NAME]
    mov x0, x19
    mov x1, x20
    bl _coll_nocase
    cbz x0, 9f
2:  add x21, x21, #SE_SIZE
    sub x22, x22, #1
    b 1b
8:  mov x21, #0
9:  mov x0, x21
    LEAVE
