// ============================================================================
//  laravel __btw <db> <script|-> — hidden test hook for the storage write
//  layer (AArch64): runs a script of pager / b-tree operations directly,
//  without the SQL engine (tests/db/run.sh btw:* and crash:*, and the
//  scratch fuzzer). The database is opened read-write (created if missing).
//  One operation per line ('#' starts a comment):
//
//    pagesize N            _pager_set_page_size (before the first write)
//    begin | commit | rollback
//    spopen | sprelease L | sprollback L        savepoints (levels from 0)
//    table T               a table tree + its sqlite_schema row:
//                          CREATE TABLE T(a, b)
//    index I T [desc|nocase]   an index tree on T(a) (filled from T):
//                          CREATE INDEX I ON T(a [DESC | COLLATE NOCASE])
//    drop T                T's tree, its indexes' trees, their schema rows
//    clear T               T and its indexes emptied (_bt_clear_table)
//    ins T ROWID A BLEN    row (a = A, b = BLEN-byte blob) under ROWID,
//                          replacing an old one; every index of T kept in step
//    del T ROWID           (no-op when absent)
//    delrange T LO HI      every row with LO <= rowid <= HI, through the
//                          cursor left by _bt_delete on the following entry
//    uv N | appid N        user_version / application_id
//    count T               prints the rows of T (a full scan)
//    newrowid T            prints _bt_new_rowid
//    pause                 prints "paused", waits for a line on stdin (lock tests)
//
//  A: n (NULL), i:<int>, f:<16 hex digits> (IEEE bits), s:<text>,
//  S:<count>:<char> (the char repeated), x:<hex> (BLOB), X:<count>:<hh>
//  (BLOB, byte k = hh + k). Blob b: byte k = (rowid & 255) * 7 + k * 13.
//  Errors: "btw: line N: <message>" on stderr, exit 1 (an open transaction
//  is rolled back by closing the pager).
// ============================================================================
.include "laravel.inc"
.include "sqlite.inc"

.equ MAXDROP, 64

SECTION_CSTRING
.globl _btw_name
_btw_name: .asciz "__btw"

BSS wt_cur1, CUR_SIZE, 3
BSS wt_cur2, CUR_SIZE, 3
BSS wt_cur3, CUR_SIZE, 3
BSS wt_slots, (8 * 24), 3
BSS wt_old, (4 * 24), 3
BSS wt_ki, 64, 3
BSS wt_drop, (MAXDROP * 16), 3
SECTION_DATA
.p2align 3
wt_pager: .quad 0
wt_line:  .quad 0
wt_args:  .quad 0, 0, 0, 0, 0, 0, 0, 0, 0, 0     // 5 tokens: ptr, len

SECTION_CONST
.p2align 3
wt_ops:
    .quad o_pagesize, op_pagesize
    .quad o_begin, op_begin
    .quad o_commit, op_commit
    .quad o_rollback, op_rollback
    .quad o_spopen, op_spopen
    .quad o_sprelease, op_sprelease
    .quad o_sprollback, op_sprollback
    .quad o_table, op_table
    .quad o_index, op_index
    .quad o_drop, op_drop
    .quad o_clear, op_clear
    .quad o_ins, op_ins
    .quad o_del, op_del
    .quad o_delrange, op_delrange
    .quad o_uv, op_uv
    .quad o_appid, op_appid
    .quad o_count, op_count
    .quad o_newrowid, op_newrowid
    .quad o_pause, op_pause
    .quad 0, 0

SECTION_CSTRING
o_pagesize:   .asciz "pagesize"
o_begin:      .asciz "begin"
o_commit:     .asciz "commit"
o_rollback:   .asciz "rollback"
o_spopen:     .asciz "spopen"
o_sprelease:  .asciz "sprelease"
o_sprollback: .asciz "sprollback"
o_table:      .asciz "table"
o_index:      .asciz "index"
o_drop:       .asciz "drop"
o_clear:      .asciz "clear"
o_ins:        .asciz "ins"
o_del:        .asciz "del"
o_delrange:   .asciz "delrange"
o_uv:         .asciz "uv"
o_appid:      .asciz "appid"
o_count:      .asciz "count"
o_newrowid:   .asciz "newrowid"
o_pause:      .asciz "pause"
s_table:      .asciz "table"
s_index:      .asciz "index"

// ARG n, xp, xl — token n of the current line
.macro ARG n, xp, xl
    LA x9, wt_args
    ldp \xp, \xl, [x9, #(\n * 16)]
.endm

SECTION_TEXT

// int _btw_command(argc, argv)
FN _btw_command
    ENTER
    cmp x0, #4
    b.lt 97f
    mov x19, x1
    ldr x0, [x19, #16]
    mov x1, #(PGF_READWRITE | PGF_CREATE)
    bl _pager_open
    cbnz x1, 96f
    STG x0, wt_pager, x9
    ldr x0, [x19, #24]
    LSTR x1, "-"
    bl _str_cmp_eq
    cbz x0, 1f
    mov x0, #0                      // stdin (phase M: heap, any size;
    bl _fd_read_heap                // was a 4 MiB BSS buffer)
    cbz x0, 97f
    b 3f
1:  ldr x0, [x19, #24]
    bl _file_read_heap
    cbz x0, 97f
3:  mov x19, x0                     // cursor
    add x20, x0, x1                 // end
4:  cmp x19, x20
    b.hs 8f
    mov x21, x19
5:  cmp x19, x20
    b.hs 6f
    ldrb w9, [x19]
    cmp w9, #10
    b.eq 6f
    add x19, x19, #1
    b 5b
6:  mov x22, x19                    // line [x21, x22)
    add x19, x19, #1
    LDG x9, wt_line
    add x9, x9, #1
    STG x9, wt_line, x10
    bl _arena_reset
    mov x0, x21
    mov x1, x22
    bl wt_line_run
    cbz x0, 4b
    mov x21, x0                     // error message
    LSTR x0, "btw: line "
    bl _eprint_cstr
    LDG x0, wt_line
    bl wt_eprint_uint
    LSTR x0, ": "
    bl _eprint_cstr
    mov x0, x21
    bl _eprint_cstr
    LSTR x0, "\n"
    bl _eprint_cstr
    LDG x0, wt_pager
    bl _pager_close
    mov x0, #1
    LEAVE
8:  LDG x0, wt_pager
    bl _pager_close
    mov x0, #0
    LEAVE
96: mov x0, x1
    bl _sq_errstr
    mov x19, x0
    LSTR x0, "btw: "
    bl _eprint_cstr
    mov x0, x19
    bl _eprint_cstr
    LSTR x0, "\n"
    bl _eprint_cstr
    mov x0, #1
    LEAVE
97: LSTR x0, "Usage: laravel __btw <db> <script|->\n"
    bl _eprint_cstr
    mov x0, #1
    LEAVE

// void wt_eprint_uint(n)
wt_eprint_uint:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    add x1, sp, #16
    bl _uint_to_str
    mov x2, x0
    add x1, sp, #16
    mov x0, #2
    bl _write_all
    ldp x29, x30, [sp], #48
    ret

// cstr|0 wt_line_run(start, end) — tokenizes and runs one line
wt_line_run:
    ENTER
    mov x19, x0
    mov x20, x1
    LA x21, wt_args
    mov x22, #0                     // tokens
    mov x9, #0
0:  str xzr, [x21, x9]
    add x9, x9, #8
    cmp x9, #80
    b.lo 0b
1:  cmp x19, x20                    // skip blanks
    b.hs 4f
    ldrb w9, [x19]
    cmp w9, #32
    b.eq 2f
    cmp w9, #9
    b.eq 2f
    cmp w9, #13
    b.eq 2f
    cmp w9, #35                     // '#': comment
    b.eq 4f
    mov x10, x19
3:  add x19, x19, #1
    cmp x19, x20
    b.hs 31f
    ldrb w9, [x19]
    cmp w9, #32
    b.eq 31f
    cmp w9, #9
    b.eq 31f
    cmp w9, #13
    b.eq 31f
    b 3b
31: cmp x22, #5
    b.hs 1b
    sub x11, x19, x10
    add x12, x21, x22, lsl #4
    stp x10, x11, [x12]
    add x22, x22, #1
    b 1b
2:  add x19, x19, #1
    b 1b
4:  cbz x22, 8f
    LA x23, wt_ops
5:  ldp x24, x25, [x23], #16
    cbz x24, 7f
    ldp x0, x1, [x21]
    mov x2, x24
    bl _slice_eq_cstr
    cbz x0, 5b
    blr x25
    LEAVE
7:  LSTR x0, "unknown operation"
    LEAVE
8:  mov x0, #0
    LEAVE

// int64 wt_int(ptr, len) — leaf; signed decimal
wt_int:
    mov x9, #0
    mov x10, #0                     // negative
    cbz x1, 3f
    ldrb w11, [x0]
    cmp w11, #45
    b.ne 1f
    mov x10, #1
    add x0, x0, #1
    sub x1, x1, #1
1:  cbz x1, 3f
    ldrb w11, [x0], #1
    sub w11, w11, #48
    mov x12, #10
    mul x9, x9, x12
    add x9, x9, x11
    sub x1, x1, #1
    b 1b
3:  cmp x10, #0
    cneg x0, x9, ne
    ret

// uint64 wt_hex(ptr, len) — leaf
wt_hex:
    mov x9, #0
1:  cbz x1, 3f
    ldrb w11, [x0], #1
    sub w12, w11, #48
    cmp w12, #10
    b.lo 2f
    orr w11, w11, #0x20
    sub w12, w11, #87
2:  orr x9, x12, x9, lsl #4
    sub x1, x1, #1
    b 1b
3:  mov x0, x9
    ret

// cstr|0 wt_value(ptr, len, slot*) — a value token into a slot
wt_value:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    stp xzr, xzr, [x21]
    str xzr, [x21, #SLOT_B]
    cbz x20, 90f
    ldrb w22, [x19]
    cmp w22, #110                   // n
    b.ne 1f
    mov x0, #0
    LEAVE
1:  cmp x20, #2
    b.lo 90f
    add x23, x19, #2
    sub x24, x20, #2
    cmp w22, #105                   // i:
    b.ne 2f
    mov x0, x23
    mov x1, x24
    bl wt_int
    mov x9, #V_INT
    stp x9, x0, [x21]
    mov x0, #0
    LEAVE
2:  cmp w22, #102                   // f:
    b.ne 3f
    mov x0, x23
    mov x1, x24
    bl wt_hex
    mov x9, #V_FLOAT
    stp x9, x0, [x21]
    mov x0, #0
    LEAVE
3:  cmp w22, #115                   // s:
    b.ne 4f
    mov x9, #V_STR
    stp x9, x23, [x21]
    str x24, [x21, #SLOT_B]
    mov x0, #0
    LEAVE
4:  cmp w22, #120                   // x:
    b.ne 5f
    lsr x25, x24, #1
    mov x0, x25
    add x0, x0, #1
    bl _arena_alloc
    cbz x0, 91f
    mov x26, x0
    mov x27, #0
41: cmp x27, x25
    b.hs 42f
    add x0, x23, x27, lsl #1
    mov x1, #2
    bl wt_hex
    strb w0, [x26, x27]
    add x27, x27, #1
    b 41b
42: mov x9, #V_BLOB
    stp x9, x26, [x21]
    str x25, [x21, #SLOT_B]
    mov x0, #0
    LEAVE
5:  cmp w22, #83                    // S:<count>:<char>
    b.eq 6f
    cmp w22, #88                    // X:<count>:<hh>
    b.ne 90f
6:  mov x27, #0                     // find the second ':'
61: cmp x27, x24
    b.hs 90f
    ldrb w9, [x23, x27]
    cmp w9, #58
    b.eq 62f
    add x27, x27, #1
    b 61b
62: mov x0, x23
    mov x1, x27
    bl wt_int
    mov x25, x0                     // count
    add x23, x23, x27
    add x23, x23, #1                // the char / hh
    sub x24, x24, x27
    sub x24, x24, #1
    add x0, x25, #1
    bl _arena_alloc
    cbz x0, 91f
    mov x26, x0
    mov x9, #V_STR
    cmp w22, #83
    b.ne 63f
    ldrb w10, [x23]
    b 64f
63: mov x0, x23
    mov x1, x24
    bl wt_hex
    mov x10, x0
    mov x9, #V_BLOB
64: mov x27, #0
65: cmp x27, x25
    b.hs 66f
    strb w10, [x26, x27]
    cmp w22, #88
    b.ne 651f
    add w10, w10, #1
651: add x27, x27, #1
    b 65b
66: stp x9, x26, [x21]
    str x25, [x21, #SLOT_B]
    mov x0, #0
    LEAVE
90: LSTR x0, "bad value"
    LEAVE
91: LSTR x0, "out of memory"
    LEAVE

// cstr wt_err(code) — "<op>: <errstr>"
wt_err:
    b _sq_errstr

// (entry|0) wt_find(ptr, len, kind) — a schema entry of that kind
wt_find:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    LDG x0, wt_pager
    bl _schema_get
    cbnz x1, 9f
    mov x1, x19
    mov x2, x20
    bl _schema_find
    cbz x0, 8f
    ldr x9, [x0, #SE_KIND]
    cmp x9, x21
    b.ne 9f
8:  LEAVE
9:  mov x0, #0
    LEAVE

// void wt_keyinfo(entry) — KEYINFO of index entry `entry` into wt_ki:
// one column, DESC / NOCASE from its SQL
wt_keyinfo:
    ENTER
    mov x19, x0
    LA x20, wt_ki
    mov x9, #1
    str x9, [x20, #KI_N]
    stp xzr, xzr, [x20, #KI_COLS]
    ldr x21, [x19, #SE_SQL]
    ldr x22, [x19, #SE_SQLLEN]
    cbz x21, 9f
    mov x23, #0
1:  add x9, x23, #4
    cmp x9, x22
    b.hi 9f
    add x0, x21, x23
    mov x1, #4
    LSTR x2, "DESC"
    bl _slice_eq_cstr
    cbz x0, 2f
    mov x9, #KIF_DESC
    str x9, [x20, #(KI_COLS + KIC_FLAGS)]
2:  add x9, x23, #6
    cmp x9, x22
    b.hi 3f
    add x0, x21, x23
    mov x1, #6
    LSTR x2, "NOCASE"
    bl _slice_eq_cstr
    cbz x0, 3f
    LA x9, _coll_nocase
    str x9, [x20, #(KI_COLS + KIC_COLL)]
3:  add x23, x23, #1
    b 1b
9:  LEAVE

// cstr|0 wt_index_each(tentry, aslot*, rowid, insert) — for every index on
// the table: insert [a, rowid], or find it (must exist) and delete it
wt_index_each:
    ENTER
    sub sp, sp, #64
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    ldp x9, x10, [x20]              // key slots on the stack: a, rowid
    ldr x11, [x20, #SLOT_B]
    stp x9, x10, [sp]
    str x11, [sp, #16]
    mov x9, #V_INT
    stp x9, x21, [sp, #24]
    str xzr, [sp, #40]
    LDG x0, wt_pager
    bl _schema_get
    cbnz x1, 90f
    ldr x23, [x0, #SCH_ENTRIES]
    ldr x24, [x0, #SCH_COUNT]
1:  cbz x24, 8f
    ldr x9, [x23, #SE_KIND]
    cmp x9, #SEK_INDEX
    b.ne 7f
    ldr x0, [x23, #SE_TBL]
    ldr x1, [x23, #SE_TBLLEN]
    ldr x2, [x19, #SE_NAMELEN]
    cmp x1, x2
    b.ne 7f
    ldr x1, [x19, #SE_NAME]
    bl _mem_eq
    cbz x0, 7f
    mov x0, x23
    bl wt_keyinfo
    LA x0, wt_cur2
    LDG x1, wt_pager
    ldr x2, [x23, #SE_ROOT]
    mov x3, #BT_INDEX
    bl _bt_cursor_init
    cbz x22, 3f
    mov x0, sp                      // insert
    mov x1, #2
    bl wt_fmt
    mov x2, x0
    mov x0, sp
    bl _rec_encode
    cbz x0, 91f
    mov x2, x1
    mov x1, x0
    LA x0, wt_cur2
    mov x3, #0
    LA x4, wt_ki
    bl _bt_insert_index
    cbnz x0, 92f
    b 7f
3:  LA x0, wt_cur2                  // delete
    mov x1, sp
    mov x2, #2
    LA x3, wt_ki
    bl _bt_seek_index
    cbnz x0, 92f
    cbnz x1, 93f
    cbz x2, 93f
    LA x0, wt_cur2
    LA x1, wt_ki
    bl _bt_delete
    cbnz x0, 92f
7:  add x23, x23, #SE_SIZE
    sub x24, x24, #1
    b 1b
8:  mov x0, #0
    add sp, sp, #64
    LEAVE
90: mov x0, x1
92: bl _sq_errstr
    add sp, sp, #64
    LEAVE
91: LSTR x0, "out of memory"
    add sp, sp, #64
    LEAVE
93: LSTR x0, "index entry missing"
    add sp, sp, #64
    LEAVE

// flags wt_fmt(slots, n) — REC_FMT4 when the schema format is >= 4 (a
// database created here gets 4 with its first table)
wt_fmt:
    LDG x9, wt_pager
    ldr x9, [x9, #PG_SFORMAT]
    mov x0, #REC_FMT4
    cmp x9, #4
    b.hs 1f
    cbz x9, 1f
    mov x0, #0
1:  ret

// cstr|0 wt_row_a(cur) — the current row's column a into wt_old[0] (copied)
wt_row_a:
    ENTER
    mov x19, x0
    bl _bt_payload
    cbnz x2, 9f
    LA x2, wt_old
    mov x3, #1
    mov x4, #1
    bl _rec_decode
    cbnz x1, 8f
    cbnz x0, 1f
    LA x9, wt_old                   // no field: NULL
    stp xzr, xzr, [x9]
1:  mov x0, #0
    LEAVE
8:  mov x0, x1
    bl _sq_errstr
    LEAVE
9:  mov x0, x2
    bl _sq_errstr
    LEAVE

// cstr|0 wt_schema_add(type, name_ptr, name_len, root, sql_ptr, sql_len)
wt_schema_add:
    ENTER
    sub sp, sp, #(5 * 24 + 16)
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    mov x24, x5
    mov x0, x19
    bl _str_len
    mov x9, #V_STR
    stp x9, x19, [sp]
    str x0, [sp, #16]
    stp x9, x20, [sp, #24]
    str x21, [sp, #40]
    stp x9, x20, [sp, #48]
    str x21, [sp, #64]
    mov x10, #V_INT
    stp x10, x22, [sp, #72]
    str xzr, [sp, #88]
    stp x9, x23, [sp, #96]
    str x24, [sp, #112]
    LA x0, wt_cur3
    LDG x1, wt_pager
    mov x2, #1
    mov x3, #BT_TABLE
    bl _bt_cursor_init
    LA x0, wt_cur3
    bl _bt_new_rowid
    cbnz x1, 90f
    mov x25, x0
    mov x0, sp
    mov x1, #5
    bl wt_fmt
    mov x2, x0
    mov x0, sp
    mov x1, #5
    bl _rec_encode
    cbz x0, 91f
    mov x3, x1
    mov x2, x0
    mov x1, x25
    LA x0, wt_cur3
    bl _bt_insert
    cbnz x0, 92f
    mov x0, #0
    b 99f
90: mov x0, x1
92: bl _sq_errstr
    b 99f
91: LSTR x0, "out of memory"
99: add sp, sp, #(5 * 24 + 16)
    LEAVE

// (ptr, len) wt_cat(a, alen, b, blen, c, clen) — three slices in the arena
wt_cat:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    mov x24, x5
    add x0, x20, x22
    add x0, x0, x24
    bl _arena_alloc
    mov x25, x0
    mov x1, x19
    mov x2, x20
    bl _mem_copy
    mov x1, x21
    mov x2, x22
    bl _mem_copy
    mov x1, x23
    mov x2, x24
    bl _mem_copy
    mov x0, x25
    add x1, x20, x22
    add x1, x1, x24
    LEAVE

// --- operations: cstr|0 op_x() ---------------------------------------------

op_pagesize:
    ENTER
    ARG 1, x0, x1
    bl wt_int
    mov x1, x0
    LDG x0, wt_pager
    bl _pager_set_page_size
    b wt_ret

op_begin:
    ENTER
    LDG x0, wt_pager
    bl _pager_begin_write
    b wt_ret

op_commit:
    ENTER
    LDG x0, wt_pager
    bl _pager_commit
    b wt_ret

op_rollback:
    ENTER
    LDG x0, wt_pager
    bl _pager_rollback
    b wt_ret

op_spopen:
    ENTER
    LDG x0, wt_pager
    bl _pager_savepoint_open
    mov x0, x1
    b wt_ret

op_sprelease:
    ENTER
    ARG 1, x0, x1
    bl wt_int
    mov x1, x0
    LDG x0, wt_pager
    bl _pager_savepoint_release
    b wt_ret

op_sprollback:
    ENTER
    ARG 1, x0, x1
    bl wt_int
    mov x1, x0
    LDG x0, wt_pager
    bl _pager_savepoint_rollback
    b wt_ret

op_uv:
    ENTER
    ARG 1, x0, x1
    bl wt_int
    mov x2, x0
    mov x1, #60
    LDG x0, wt_pager
    bl _pager_set_meta
    b wt_ret

op_appid:
    ENTER
    ARG 1, x0, x1
    bl wt_int
    mov x2, x0
    mov x1, #68
    LDG x0, wt_pager
    bl _pager_set_meta
    b wt_ret

// the common tail: x0 = SQ_* code → 0 or its message (inside ENTER)
wt_ret:
    cbz x0, 1f
    bl _sq_errstr
1:  LEAVE

op_table:
    ENTER
    LDG x0, wt_pager
    mov x1, #BT_TABLE
    bl _bt_create_table
    cbnz x1, 90f
    mov x19, x0
    ARG 1, x20, x21
    LSTR x0, "CREATE TABLE "
    mov x1, #13
    mov x2, x20
    mov x3, x21
    LSTR x4, "(a, b)"
    mov x5, #6
    bl wt_cat
    mov x4, x0
    mov x5, x1
    LA x0, s_table
    mov x1, x20
    mov x2, x21
    mov x3, x19
    bl wt_schema_add
    cbnz x0, 9f
    LDG x0, wt_pager
    bl _pager_bump_schema_cookie
    b wt_ret
90: mov x0, x1
    b wt_ret
9:  LEAVE

op_index:
    ENTER
    sub sp, sp, #32
    ARG 2, x0, x1                   // the table
    mov x2, #SEK_TABLE
    bl wt_find
    cbz x0, 80f
    mov x26, x0
    LDG x0, wt_pager
    mov x1, #BT_INDEX
    bl _bt_create_table
    cbnz x1, 90f
    mov x19, x0                     // root
    ARG 1, x0, x1                   // "CREATE INDEX I ON T(a ...)"
    LSTR x2, " ON "
    mov x3, #4
    ARG 2, x4, x5
    bl wt_cat_left
    mov x20, x0
    mov x21, x1
    ARG 3, x22, x23
    LSTR x24, "(a)"
    mov x25, #3
    cbz x23, 1f
    mov x0, x22
    mov x1, x23
    LSTR x2, "desc"
    bl _slice_eq_cstr
    cbz x0, 2f
    LSTR x24, "(a DESC)"
    mov x25, #8
    b 1f
2:  LSTR x24, "(a COLLATE NOCASE)"
    mov x25, #18
1:  LSTR x0, "CREATE INDEX "
    mov x1, #13
    mov x2, x20
    mov x3, x21
    mov x4, x24
    mov x5, x25
    bl wt_cat
    mov x4, x0
    mov x5, x1
    LA x0, s_index
    ARG 1, x1, x2
    mov x3, x19
    bl wt_schema_add_tbl
    cbnz x0, 9f
    LDG x0, wt_pager
    bl _pager_bump_schema_cookie
    cbnz x0, 91f
    // fill it from the table
    ARG 1, x0, x1
    mov x2, #SEK_INDEX
    bl wt_find
    cbz x0, 80f
    bl wt_keyinfo
    LA x0, wt_cur1
    LDG x1, wt_pager
    ldr x2, [x26, #SE_ROOT]
    mov x3, #BT_TABLE
    bl _bt_cursor_init
    LA x0, wt_cur1
    bl _bt_first
3:  cbnz x0, 91f
    cbnz x1, 8f
    LA x0, wt_cur1
    bl wt_row_a
    cbnz x0, 9f
    LA x9, wt_old
    ldp x10, x11, [x9]
    ldr x12, [x9, #SLOT_B]
    stp x10, x11, [sp]
    str x12, [sp, #16]
    LA x9, wt_cur1
    ldr x10, [x9, #CUR_ROWID]
    mov x11, #V_INT
    LA x9, wt_slots
    stp x11, x10, [x9, #24]
    str xzr, [x9, #40]
    ldp x10, x11, [sp]
    ldr x12, [sp, #16]
    stp x10, x11, [x9]
    str x12, [x9, #16]
    LA x0, wt_cur2
    LDG x1, wt_pager
    mov x2, x19
    mov x3, #BT_INDEX
    bl _bt_cursor_init
    LA x0, wt_slots
    mov x1, #2
    bl wt_fmt
    mov x2, x0
    LA x0, wt_slots
    mov x1, #2
    bl _rec_encode
    cbz x0, 92f
    mov x2, x1
    mov x1, x0
    LA x0, wt_cur2
    mov x3, #0
    LA x4, wt_ki
    bl _bt_insert_index
    cbnz x0, 91f
    LA x0, wt_cur1
    bl _bt_next
    b 3b
8:  mov x0, #0
9:  add sp, sp, #32
    LEAVE
80: LSTR x0, "no such table"
    b 9b
90: mov x0, x1
91: bl _sq_errstr
    b 9b
92: LSTR x0, "out of memory"
    b 9b

// (ptr, len) wt_cat_left(a, alen, b, blen, c, clen) — same as wt_cat
wt_cat_left:
    b wt_cat

// cstr|0 wt_schema_add_tbl(type, name_ptr, name_len, root, sql, sqllen) —
// as wt_schema_add, tbl_name = token 2
wt_schema_add_tbl:
    ENTER
    sub sp, sp, #(5 * 24 + 16)
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    mov x24, x5
    mov x0, x19
    bl _str_len
    mov x9, #V_STR
    stp x9, x19, [sp]
    str x0, [sp, #16]
    stp x9, x20, [sp, #24]
    str x21, [sp, #40]
    ARG 2, x10, x11
    mov x9, #V_STR
    stp x9, x10, [sp, #48]
    str x11, [sp, #64]
    mov x10, #V_INT
    stp x10, x22, [sp, #72]
    str xzr, [sp, #88]
    stp x9, x23, [sp, #96]
    str x24, [sp, #112]
    LA x0, wt_cur3
    LDG x1, wt_pager
    mov x2, #1
    mov x3, #BT_TABLE
    bl _bt_cursor_init
    LA x0, wt_cur3
    bl _bt_new_rowid
    cbnz x1, 90f
    mov x25, x0
    mov x0, sp
    mov x1, #5
    bl wt_fmt
    mov x2, x0
    mov x0, sp
    mov x1, #5
    bl _rec_encode
    cbz x0, 91f
    mov x3, x1
    mov x2, x0
    mov x1, x25
    LA x0, wt_cur3
    bl _bt_insert
    cbnz x0, 92f
    mov x0, #0
    b 99f
90: mov x0, x1
92: bl _sq_errstr
    b 99f
91: LSTR x0, "out of memory"
99: add sp, sp, #(5 * 24 + 16)
    LEAVE

// collect: x0 = name ptr, x1 = len → wt_drop entries [root, schema rowid],
// count in x0 (the table and the indexes on it)
wt_collect:
    ENTER
    mov x19, x0
    mov x20, x1
    LDG x0, wt_pager
    bl _schema_get
    cbnz x1, 9f
    ldr x21, [x0, #SCH_ENTRIES]
    ldr x22, [x0, #SCH_COUNT]
    LA x23, wt_drop
    mov x24, #0
1:  cbz x22, 8f
    ldr x0, [x21, #SE_NAME]
    ldr x1, [x21, #SE_NAMELEN]
    cmp x1, x20
    b.ne 2f
    mov x2, x19
    mov x0, x19
    ldr x1, [x21, #SE_NAME]
    mov x2, x20
    bl _mem_eq
    cbnz x0, 3f
2:  ldr x9, [x21, #SE_KIND]
    cmp x9, #SEK_INDEX
    b.ne 4f
    ldr x1, [x21, #SE_TBLLEN]
    cmp x1, x20
    b.ne 4f
    ldr x1, [x21, #SE_TBL]
    mov x0, x19
    mov x2, x20
    bl _mem_eq
    cbz x0, 4f
3:  cmp x24, #MAXDROP
    b.hs 4f
    ldr x9, [x21, #SE_ROOT]
    ldr x10, [x21, #SE_ROWID]
    add x11, x23, x24, lsl #4
    stp x9, x10, [x11]
    add x24, x24, #1
4:  add x21, x21, #SE_SIZE
    sub x22, x22, #1
    b 1b
8:  mov x0, x24
    LEAVE
9:  mov x0, #0
    LEAVE

op_drop:
    ENTER
    ARG 1, x0, x1
    bl wt_collect
    mov x19, x0
    mov x20, #0
1:  cmp x20, x19
    b.hs 8f
    LA x21, wt_drop
    add x21, x21, x20, lsl #4
    ldr x1, [x21]
    cbz x1, 2f
    LDG x0, wt_pager
    bl _bt_drop_table
    cbnz x0, 9f
2:  LA x0, wt_cur3
    LDG x1, wt_pager
    mov x2, #1
    mov x3, #BT_TABLE
    bl _bt_cursor_init
    LA x0, wt_cur3
    ldr x1, [x21, #8]
    bl _bt_seek_rowid
    cbnz x0, 9f
    cbz x2, 3f
    LA x0, wt_cur3
    mov x1, #0
    bl _bt_delete
    cbnz x0, 9f
3:  add x20, x20, #1
    b 1b
8:  LDG x0, wt_pager
    bl _pager_bump_schema_cookie
9:  b wt_ret

op_clear:
    ENTER
    ARG 1, x0, x1
    bl wt_collect
    mov x19, x0
    mov x20, #0
1:  cmp x20, x19
    b.hs 8f
    LA x21, wt_drop
    add x21, x21, x20, lsl #4
    ldr x1, [x21]
    LDG x0, wt_pager
    bl _bt_clear_table
    mov x0, x1
    cbnz x0, 9f
    add x20, x20, #1
    b 1b
8:  mov x0, #0
9:  b wt_ret

// the table entry of token 1 → x19 (or returns "no such table")
.macro TABLE_ARG
    ARG 1, x0, x1
    mov x2, #SEK_TABLE
    bl wt_find
    cbnz x0, 1f
    LSTR x0, "no such table"
    LEAVE
1:  mov x19, x0
.endm

op_ins:
    ENTER
    TABLE_ARG
    ARG 2, x0, x1
    bl wt_int
    mov x20, x0                     // rowid
    LA x0, wt_cur1
    LDG x1, wt_pager
    ldr x2, [x19, #SE_ROOT]
    mov x3, #BT_TABLE
    bl _bt_cursor_init
    LA x0, wt_cur1                  // an old row: its index entries go
    mov x1, x20
    bl _bt_seek_rowid
    cbnz x0, 90f
    cbz x2, 1f
    LA x0, wt_cur1
    bl wt_row_a
    cbnz x0, 9f
    mov x0, x19
    LA x1, wt_old
    mov x2, x20
    mov x3, #0
    bl wt_index_each
    cbnz x0, 9f
1:  ARG 3, x0, x1                   // a
    LA x2, wt_slots
    bl wt_value
    cbnz x0, 9f
    ARG 4, x0, x1                   // b: a blob of BLEN bytes
    bl wt_int
    mov x21, x0
    add x0, x0, #1
    bl _arena_alloc
    cbz x0, 91f
    mov x22, x0
    and x9, x20, #0xff
    mov x10, #7
    mul x9, x9, x10
    mov x11, #0
2:  cmp x11, x21
    b.hs 3f
    strb w9, [x22, x11]
    add x9, x9, #13
    add x11, x11, #1
    b 2b
3:  LA x9, wt_slots
    mov x10, #V_BLOB
    stp x10, x22, [x9, #24]
    str x21, [x9, #40]
    LA x0, wt_slots
    mov x1, #2
    bl wt_fmt
    mov x2, x0
    LA x0, wt_slots
    mov x1, #2
    bl _rec_encode
    cbz x0, 91f
    mov x3, x1
    mov x2, x0
    mov x1, x20
    LA x0, wt_cur1
    bl _bt_insert
    cbnz x0, 90f
    mov x0, x19
    LA x1, wt_slots
    mov x2, x20
    mov x3, #1
    bl wt_index_each
9:  LEAVE
90: b wt_ret
91: LSTR x0, "out of memory"
    LEAVE

op_del:
    ENTER
    TABLE_ARG
    ARG 2, x0, x1
    bl wt_int
    mov x20, x0
    LA x0, wt_cur1
    LDG x1, wt_pager
    ldr x2, [x19, #SE_ROOT]
    mov x3, #BT_TABLE
    bl _bt_cursor_init
    LA x0, wt_cur1
    mov x1, x20
    bl _bt_seek_rowid
    cbnz x0, 90f
    cbz x2, 8f
    LA x0, wt_cur1
    bl wt_row_a
    cbnz x0, 9f
    LA x0, wt_cur1
    mov x1, #0
    bl _bt_delete
    cbnz x0, 90f
    mov x0, x19
    LA x1, wt_old
    mov x2, x20
    mov x3, #0
    bl wt_index_each
    LEAVE
8:  mov x0, #0
9:  LEAVE
90: b wt_ret

op_delrange:
    ENTER
    TABLE_ARG
    ARG 2, x0, x1
    bl wt_int
    mov x20, x0                     // lo
    ARG 3, x0, x1
    bl wt_int
    mov x21, x0                     // hi
    LA x0, wt_cur1
    LDG x1, wt_pager
    ldr x2, [x19, #SE_ROOT]
    mov x3, #BT_TABLE
    bl _bt_cursor_init
    LA x0, wt_cur1
    mov x1, x20
    bl _bt_seek_rowid
    cbnz x0, 90f
1:  LA x22, wt_cur1
    ldr x9, [x22, #CUR_STATE]
    cbz x9, 8f
    ldr x23, [x22, #CUR_ROWID]
    cmp x23, x21
    b.gt 8f
    bl _arena_reset
    mov x0, x22
    bl wt_row_a
    cbnz x0, 9f
    mov x0, x22
    mov x1, #0
    bl _bt_delete                   // the cursor moves to the next row
    cbnz x0, 90f
    mov x0, x19
    LA x1, wt_old
    mov x2, x23
    mov x3, #0
    bl wt_index_each
    cbnz x0, 9f
    b 1b
8:  mov x0, #0
9:  LEAVE
90: b wt_ret

op_count:
    ENTER
    TABLE_ARG
    LDG x0, wt_pager
    bl _pager_begin_read
    cbnz x0, 90f
    LA x0, wt_cur1
    LDG x1, wt_pager
    ldr x2, [x19, #SE_ROOT]
    mov x3, #BT_TABLE
    bl _bt_cursor_init
    mov x20, #0
    LA x0, wt_cur1
    bl _bt_first
1:  cbnz x0, 90f
    cbnz x1, 2f
    add x20, x20, #1
    LA x0, wt_cur1
    bl _bt_next
    b 1b
2:  LDG x0, wt_pager
    bl _pager_end_read
    mov x0, x20
    bl _print_uint
    LSTR x0, "\n"
    bl _print_cstr
    mov x0, #0
    LEAVE
90: b wt_ret

op_newrowid:
    ENTER
    TABLE_ARG
    LA x0, wt_cur1
    LDG x1, wt_pager
    ldr x2, [x19, #SE_ROOT]
    mov x3, #BT_TABLE
    bl _bt_cursor_init
    LA x0, wt_cur1
    bl _bt_new_rowid
    cbnz x1, 90f
    bl _print_uint
    LSTR x0, "\n"
    bl _print_cstr
    mov x0, #0
    LEAVE
90: mov x0, x1
    b wt_ret

op_pause:
    ENTER
    sub sp, sp, #16
    LSTR x0, "paused\n"
    bl _print_cstr
1:  mov x0, #0
    mov x1, sp
    mov x2, #1
    bl _read
    cmp x0, #1
    b.ne 2f
    ldrb w9, [sp]
    cmp w9, #10
    b.ne 1b
2:  mov x0, #0
    add sp, sp, #16
    LEAVE
