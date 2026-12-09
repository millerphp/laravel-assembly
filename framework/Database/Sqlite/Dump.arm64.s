// ============================================================================
//  db:dump (AArch64) — the D2 storage oracle hook (a hidden console command).
//
//    laravel db:dump [--all] [--check] <file>
//
//  Walks every b-tree of the database with the native storage layer and
//  prints one JSON line per entry, in sqlite_schema order (rowid order):
//    rowid table      {"table":"t","rowid":N,"values":[...]}
//    WITHOUT ROWID    {"table":"t","values":[...]}
//    index            {"index":"i","key":[...]}
//  values: the record's stored fields: int, float, string, null; blobs as
//  {"blob":"<hex>"}, ±infinity as {"float":"INF"} / {"float":"-INF"}.
//  Views and triggers (rootpage 0) have no b-tree. Names starting with
//  "sqlite_" are skipped unless --all, which also dumps sqlite_schema itself
//  first. tests/db/oracle/run.php `dump` produces the same lines with PDO.
//
//  --check also exercises the seek paths on a second cursor: every rowid
//  (and rowid+1 of the previous row, and past the last) for rowid tables;
//  for CREATE INDEX indexes, every full key and the first entry of every
//  distinct first column (KEYINFO from the index's column list: COLLATE
//  BINARY/NOCASE/RTRIM and DESC; the table column's declared collation is
//  assumed BINARY); the same for WITHOUT ROWID tables, and indexes on them,
//  whose CREATE TABLE has no COLLATE / DESC at all (all keys BINARY ASC).
//  A mismatch goes to stderr; exit status 1.
//
//  --reread dumps twice from the same pager: after the first pass it drops
//  its lock, waits for a line on stdin, then locks again (re-validating the
//  page cache against the header's change counter) and dumps again — the
//  test of cache invalidation when another process changed the file.
//
//  int _db_dump_command(argc, argv) → exit status
// ============================================================================
.include "laravel.inc"
.include "sqlite.inc"

.equ DUMP_BUF, 0x10000
.equ DF_ALL,   1
.equ DF_CHECK, 2
.equ DF_REREAD, 4

// dump_tree's frame
.equ D_CUR,   0
.equ D_CHK,   416
.equ D_KI,    832                   // KEYINFO: 8 + 64 columns
.equ D_TMP,   1872                  // +0 vals ARR*, +8 prev rowid, +16 a slot
.equ D_FRAME, 1936
.equ D_MAXCOLS, 64

BSS _dump_buf, DUMP_BUF, 4
BSS _dump_used, 8, 3
BSS _dump_flags, 8, 3
BSS _dump_pager, 8, 3
BSS _dump_schema, 8, 3
BSS _dump_fails, 8, 3
BSS _dump_prev, 8, 3                // previous index payload (heap), --check
BSS _dump_prevlen, 8, 3
BSS _dump_prevcap, 8, 3
BSS _dump_master, SE_SIZE, 3        // a schema entry for sqlite_schema itself
BSS _dump_byte, 16, 4

SECTION_CSTRING
l_master: .asciz "sqlite_schema"

SECTION_TEXT

// void dump_flush()
dump_flush:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    LDG x2, _dump_used
    cbz x2, 1f
    mov x0, #1
    LA x1, _dump_buf
    bl _write_all
    STG xzr, _dump_used, x9
1:  ldp x29, x30, [sp], #16
    ret

// void dump_out(ptr, len) — buffered stdout
dump_out:
    ENTER
    mov x19, x0
    mov x20, x1
    LDG x21, _dump_used
    add x9, x21, x20
    mov x10, #DUMP_BUF
    cmp x9, x10
    b.ls 1f
    bl dump_flush
    mov x21, #0
    mov x10, #DUMP_BUF
    cmp x20, x10
    b.lo 1f
    mov x0, #1
    mov x1, x19
    mov x2, x20
    bl _write_all
    LEAVE
1:  LA x0, _dump_buf
    add x0, x0, x21
    mov x1, x19
    mov x2, x20
    bl _sq_copy
    add x21, x21, x20
    STG x21, _dump_used, x9
    LEAVE

// void arr_set(ARR*, key_ptr, key_len, t, a, b)
arr_set:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x3, x4, [sp, #16]
    str x5, [sp, #32]
    mov x3, x2
    mov x2, x1
    mov x1, #V_STR
    bl _arr_slot
    ldp x3, x4, [sp, #16]
    ldr x5, [sp, #32]
    stp x3, x4, [x0]
    str x5, [x0, #SLOT_B]
    ldp x29, x30, [sp], #48
    ret

// (t, a, b) conv_value(t, a, b) — a stored field as the dump prints it
conv_value:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    cmp x19, #V_BLOB
    b.eq 10f
    cmp x19, #V_FLOAT
    b.ne 9f
    movz x9, #0x7ff0, lsl #48
    cmp x20, x9
    b.ne 1f
    LSTR x22, "INF"
    mov x23, #3
    b 2f
1:  movz x9, #0xfff0, lsl #48
    cmp x20, x9
    b.ne 9f
    LSTR x22, "-INF"
    mov x23, #4
2:  mov x0, #1
    bl _arr_new
    mov x24, x0
    LSTR x1, "float"
    mov x2, #5
    mov x3, #V_STR
    mov x4, x22
    mov x5, x23
    bl arr_set
    b 20f
10: lsl x0, x21, #1                 // blob → {"blob": lowercase hex}
    add x0, x0, #1
    bl _arena_alloc
    cbz x0, 9f
    mov x22, x0
    mov x9, #0
    LSTR x12, "0123456789abcdef"
11: cmp x9, x21
    b.hs 12f
    ldrb w10, [x20, x9]
    lsr w11, w10, #4
    ldrb w11, [x12, x11]
    add x13, x22, x9, lsl #1
    strb w11, [x13]
    and w11, w10, #15
    ldrb w11, [x12, x11]
    strb w11, [x13, #1]
    add x9, x9, #1
    b 11b
12: mov x0, #1
    bl _arr_new
    mov x24, x0
    LSTR x1, "blob"
    mov x2, #4
    mov x3, #V_STR
    mov x4, x22
    lsl x5, x21, #1
    bl arr_set
20: mov x0, #V_ARRAY
    mov x1, x24
    mov x2, #0
    LEAVE
9:  mov x0, x19
    mov x1, x20
    mov x2, x21
    LEAVE

// void dump_fail(entry, msg_cstr) — a --check mismatch
dump_fail:
    ENTER
    mov x19, x0
    mov x20, x1
    bl dump_flush
    LSTR x0, "db:dump --check: "
    bl _eprint_cstr
    ldr x0, [x19, #SE_NAME]
    bl _eprint_cstr
    LSTR x0, ": "
    bl _eprint_cstr
    mov x0, x20
    bl _eprint_cstr
    LSTR x0, "\n"
    bl _eprint_cstr
    LA x9, _dump_fails
    ldr x10, [x9]
    add x10, x10, #1
    str x10, [x9]
    LEAVE

// bool word_ieq(ptr, len, cstr) — ASCII case-insensitive
word_ieq:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x0, x2
    bl _str_len
    mov x3, x0
    mov x0, x19
    mov x1, x20
    mov x2, x21
    bl _coll_nocase
    cmp x0, #0
    cset x0, eq
    LEAVE

// bool is_ident(byte w0) — leaf: [A-Za-z0-9_$] or a UTF-8 byte
is_ident:
    cmp w0, #0x80
    b.hs 1f
    cmp w0, #95
    b.eq 1f
    cmp w0, #36
    b.eq 1f
    sub w9, w0, #48
    cmp w9, #10
    b.lo 1f
    orr w9, w0, #0x20
    sub w9, w9, #97
    cmp w9, #26
    b.lo 1f
    mov x0, #0
    ret
1:  mov x0, #1
    ret

// bool dump_keyinfo(sql, len, ki) — KEYINFO from "CREATE INDEX ... (cols)":
// per column COLLATE <BINARY|NOCASE|RTRIM> and DESC. 0 when it cannot tell
// (expressions, quoted or unknown collations, > D_MAXCOLS columns).
dump_keyinfo:
    ENTER
    mov x19, x0                     // p
    add x20, x0, x1                 // end
    mov x21, x2
    str xzr, [x21, #KI_N]
1:  cmp x19, x20
    b.hs 90f
    ldrb w9, [x19], #1
    cmp w9, #40                     // (
    b.ne 1b
    mov x22, #0                     // columns
2:  mov x23, #0                     // collation
    mov x24, #0                     // flags
    mov x25, #0                     // the previous word was COLLATE
3:  cmp x19, x20
    b.hs 90f
    ldrb w9, [x19]
    cmp w9, #32
    b.hi 4f
    add x19, x19, #1
    b 3b
4:  cmp w9, #44                     // ,
    b.eq 5f
    cmp w9, #41                     // )
    b.eq 5f
    cmp w9, #40
    b.eq 90f                        // an expression
    cmp w9, #39                     // ' " ` [
    b.eq 6f
    cmp w9, #34
    b.eq 6f
    cmp w9, #96
    b.eq 6f
    cmp w9, #91
    b.eq 61f
    mov w0, w9
    bl is_ident
    cbnz x0, 7f
    add x19, x19, #1
    b 3b
5:  cmp x22, #D_MAXCOLS             // end of a column term
    b.hs 90f
    add x10, x21, #KI_COLS
    add x10, x10, x22, lsl #4
    stp x23, x24, [x10]
    add x22, x22, #1
    add x19, x19, #1
    cmp w9, #41
    b.ne 2b
    str x22, [x21, #KI_N]
    mov x0, #1
    LEAVE
61: mov w9, #93                     // [ ... ]
6:  cbnz x25, 90f                   // a quoted collation name
    add x19, x19, #1
62: cmp x19, x20
    b.hs 90f
    ldrb w10, [x19], #1
    cmp w10, w9
    b.ne 62b
    b 3b
7:  mov x26, x19                    // a word
71: add x19, x19, #1
    cmp x19, x20
    b.hs 72f
    ldrb w0, [x19]
    bl is_ident
    cbnz x0, 71b
72: sub x27, x19, x26
    cbz x25, 8f
    mov x25, #0
    mov x23, #0
    mov x0, x26
    mov x1, x27
    LSTR x2, "BINARY"
    bl word_ieq
    cbnz x0, 3b
    LA x23, _coll_nocase
    mov x0, x26
    mov x1, x27
    LSTR x2, "NOCASE"
    bl word_ieq
    cbnz x0, 3b
    LA x23, _coll_rtrim
    mov x0, x26
    mov x1, x27
    LSTR x2, "RTRIM"
    bl word_ieq
    cbnz x0, 3b
    b 90f
8:  mov x0, x26
    mov x1, x27
    LSTR x2, "COLLATE"
    bl word_ieq
    mov x25, x0
    cbnz x0, 3b
    mov x0, x26
    mov x1, x27
    LSTR x2, "DESC"
    bl word_ieq
    cbz x0, 81f
    mov x24, #KIF_DESC
    b 3b
81: mov x0, x26
    mov x1, x27
    LSTR x2, "ASC"
    bl word_ieq
    cbz x0, 3b
    mov x24, #0
    b 3b
90: mov x0, #0
    LEAVE

// bool sql_plain(entry) — the CREATE statement mentions neither COLLATE
// nor DESC, so every key column compares BINARY ascending
sql_plain:
    ENTER
    mov x19, x0
    ldr x0, [x19, #SE_SQL]
    cbz x0, 8f
    ldr x1, [x19, #SE_SQLLEN]
    LSTR x2, "collate"
    bl _mem_find_ci
    tbz x0, #63, 8f
    ldr x0, [x19, #SE_SQL]
    ldr x1, [x19, #SE_SQLLEN]
    LSTR x2, "desc"
    bl _mem_find_ci
    tbz x0, #63, 8f
    mov x0, #1
    LEAVE
8:  mov x0, #0
    LEAVE

// err dump_save_prev(ptr, len) — keep a copy of the payload (heap)
dump_save_prev:
    ENTER
    mov x19, x0
    mov x20, x1
    LDG x9, _dump_prevcap
    cmp x20, x9
    b.ls 1f
    LDG x0, _dump_prev
    bl _heap_free
    cmp x20, #256
    mov x21, #256
    csel x21, x20, x21, hi
    mov x0, x21
    bl _heap_alloc
    STG x0, _dump_prev, x9
    cbz x0, 9f
    STG x21, _dump_prevcap, x9
1:  LDG x0, _dump_prev
    mov x1, x19
    mov x2, x20
    bl _sq_copy
    STG x20, _dump_prevlen, x9
    mov x0, #SQ_OK
    LEAVE
9:  STG xzr, _dump_prevcap, x9
    mov x0, #SQ_NOMEM
    LEAVE

// err dump_tree(entry, mode) — mode 0 rowid table, 1 WITHOUT ROWID table, 2 index
//   x19 entry  x20 mode  x21/x22 payload (arena copy)  x23 slots  x24 ncols
//   x25 have previous entry  x26 scratch  x27 --check index seeks  x28 line
dump_tree:
    ENTER
    sub sp, sp, #D_FRAME
    mov x19, x0
    mov x20, x1
    mov x27, #0
    str xzr, [sp, #(D_KI + KI_N)]
    LDG x9, _dump_flags
    tbz x9, #1, 1f
    cmp x20, #1
    b.ne 2f
    mov x0, x19                     // WITHOUT ROWID table: all BINARY ASC?
    bl sql_plain
    mov x27, x0
    b 1f
2:  cmp x20, #2
    b.ne 1f
    ldr x0, [x19, #SE_SQL]
    cbz x0, 1f
    ldr x1, [x19, #SE_SQLLEN]
    add x2, sp, #D_KI
    bl dump_keyinfo
    mov x27, x0
    cbz x27, 1f
    LDG x0, _dump_schema
    ldp x1, x2, [x19, #SE_TBL]
    bl _schema_find
    mov x26, x0
    mov x27, #0
    cbz x0, 1f
    mov x27, #1
    ldr x9, [x26, #SE_FLAGS]
    tst x9, #SEF_WITHOUT_ROWID
    b.eq 1f
    mov x0, x26                     // on a WITHOUT ROWID table: its key
    bl sql_plain                    // columns must be BINARY ASC too
    mov x27, x0
1:  mov x3, #BT_INDEX
    cmp x20, #0
    mov x9, #BT_TABLE
    csel x3, x9, x3, eq
    mov x26, x3
    add x0, sp, #D_CUR
    LDG x1, _dump_pager
    ldr x2, [x19, #SE_ROOT]
    bl _bt_cursor_init
    add x0, sp, #D_CHK
    LDG x1, _dump_pager
    ldr x2, [x19, #SE_ROOT]
    mov x3, x26
    bl _bt_cursor_init
    mov x25, #0
    add x0, sp, #D_CUR
    bl _bt_first

10: cbnz x0, 99f
    cbnz x1, 80f
    bl _arena_reset
    add x0, sp, #D_CUR
    bl _bt_payload
    cbnz x2, 97f
    mov x21, x0
    mov x22, x1
    mov x0, x22                     // a stable copy (the page may be evicted)
    bl _arena_alloc
    cbz x0, 98f
    mov x1, x21
    mov x2, x22
    mov x21, x0
    bl _sq_copy
    mov x0, x21
    mov x1, x22
    mov x2, #0
    mov x3, #0
    mov x4, #0
    bl _rec_decode
    cbnz x1, 96f
    mov x24, x0
    mov x9, #SLOT_SIZE
    mul x0, x24, x9
    add x0, x0, #SLOT_SIZE
    bl _arena_alloc
    cbz x0, 98f
    mov x23, x0
    mov x0, x21
    mov x1, x22
    mov x2, x23
    mov x3, x24
    mov x4, #1
    bl _rec_decode
    cbnz x1, 96f

    mov x0, #4                      // the line
    bl _arr_new
    mov x28, x0
    LSTR x1, "table"
    cmp x20, #2
    b.ne 11f
    LSTR x1, "index"
11: mov x2, #5
    mov x3, #V_STR
    ldp x4, x5, [x19, #SE_NAME]
    bl arr_set
    cbnz x20, 12f
    mov x0, x28
    LSTR x1, "rowid"
    mov x2, #5
    mov x3, #V_INT
    ldr x4, [sp, #(D_CUR + CUR_ROWID)]
    mov x5, #0
    bl arr_set
12: mov x0, x24
    bl _arr_new
    str x0, [sp, #D_TMP]
    mov x26, #0
13: cmp x26, x24
    b.hs 14f
    mov x9, #SLOT_SIZE
    madd x10, x26, x9, x23
    ldp x0, x1, [x10]
    ldr x2, [x10, #SLOT_B]
    bl conv_value
    add x9, sp, #D_TMP
    stp x0, x1, [x9, #16]
    str x2, [x9, #32]
    ldr x0, [sp, #D_TMP]
    bl _arr_push
    add x9, sp, #D_TMP
    ldp x1, x2, [x9, #16]
    ldr x3, [x9, #32]
    stp x1, x2, [x0]
    str x3, [x0, #SLOT_B]
    add x26, x26, #1
    b 13b
14: mov x0, x28
    LSTR x1, "values"
    mov x2, #6
    cmp x20, #2
    b.ne 15f
    LSTR x1, "key"
    mov x2, #3
15: mov x3, #V_ARRAY
    ldr x4, [sp, #D_TMP]
    mov x5, #0
    bl arr_set
    mov x0, #V_ARRAY
    mov x1, x28
    mov x2, #0
    bl _val_json
    bl dump_out
    LSTR x0, "\n"
    mov x1, #1
    bl dump_out

    LDG x9, _dump_flags
    tbz x9, #1, 50f
    cbz x20, 20f
    cbnz x27, 30f
    b 50f

20: // --check, rowid table: seek this rowid, and the previous rowid + 1
    ldr x26, [sp, #(D_CUR + CUR_ROWID)]
    add x0, sp, #D_CHK
    mov x1, x26
    bl _bt_seek_rowid
    cbnz x0, 99f
    cbnz x1, 21f
    cbz x2, 21f
    ldr x9, [sp, #(D_CHK + CUR_ROWID)]
    cmp x9, x26
    b.eq 22f
21: mov x0, x19
    LSTR x1, "seek of an existing rowid failed"
    bl dump_fail
22: cbz x25, 24f
    ldr x9, [sp, #(D_TMP + 8)]
    mov x10, #0x7fffffffffffffff
    cmp x9, x10
    b.eq 24f
    add x0, sp, #D_CHK
    add x1, x9, #1
    bl _bt_seek_rowid
    cbnz x0, 99f
    cbnz x1, 23f
    ldr x9, [sp, #(D_CHK + CUR_ROWID)]
    cmp x9, x26
    b.eq 24f
23: mov x0, x19
    LSTR x1, "seek of the previous rowid + 1 did not land on the next row"
    bl dump_fail
24: str x26, [sp, #(D_TMP + 8)]
    mov x25, #1
    b 50f

30: // --check, index: the full key, then the first entry of a new first column
    add x0, sp, #D_CHK
    mov x1, x23
    mov x2, x24
    add x3, sp, #D_KI
    bl _bt_seek_index
    cbnz x0, 99f
    cbnz x1, 31f
    cbz x2, 31f
    bl 40f
    cbnz x0, 32f
31: mov x0, x19
    LSTR x1, "seek of an existing key failed"
    bl dump_fail
32: cbz x24, 36f
    cbz x25, 34f
    LDG x0, _dump_prev              // first column of the previous entry
    LDG x1, _dump_prevlen
    add x2, sp, #(D_TMP + 16)
    mov x3, #1
    mov x4, #0
    bl _rec_decode
    cbnz x1, 96f
    cbz x0, 34f
    add x0, sp, #(D_TMP + 16)
    mov x1, x23
    mov x2, #0
    ldr x9, [sp, #(D_KI + KI_N)]
    cbz x9, 33f
    ldr x2, [sp, #(D_KI + KI_COLS)]
33: bl _sq_value_cmp
    cbz x0, 36f
34: add x0, sp, #D_CHK
    mov x1, x23
    mov x2, #1
    add x3, sp, #D_KI
    bl _bt_seek_index
    cbnz x0, 99f
    cbnz x1, 35f
    cbz x2, 35f
    bl 40f
    cbnz x0, 36f
35: mov x0, x19
    LSTR x1, "seek of a first-column prefix did not land on its first entry"
    bl dump_fail
36: mov x0, x21
    mov x1, x22
    bl dump_save_prev
    cbnz x0, 99f
    mov x25, #1
    b 50f

    // bool: the check cursor's payload equals the current one (x21, x22)
40: stp x29, x30, [sp, #-16]!
    add x0, sp, #(16 + D_CHK)
    bl _bt_payload
    cbnz x2, 41f
    cmp x1, x22
    b.ne 41f
    mov x1, x21
    mov x2, x22
    bl _mem_eq
    ldp x29, x30, [sp], #16
    ret
41: mov x0, #0
    ldp x29, x30, [sp], #16
    ret

50: add x0, sp, #D_CUR
    bl _bt_next
    b 10b

80: // end: past the last rowid there is nothing
    LDG x9, _dump_flags
    tbz x9, #1, 90f
    cbnz x20, 90f
    cbz x25, 90f
    ldr x9, [sp, #(D_TMP + 8)]
    mov x10, #0x7fffffffffffffff
    cmp x9, x10
    b.eq 90f
    add x0, sp, #D_CHK
    add x1, x9, #1
    bl _bt_seek_rowid
    cbnz x0, 99f
    cbnz x1, 90f
    mov x0, x19
    LSTR x1, "seek past the last rowid is not at eof"
    bl dump_fail
90: mov x0, #SQ_OK
    add sp, sp, #D_FRAME
    LEAVE
96: mov x0, x1
    b 99f
97: mov x0, x2
    b 99f
98: mov x0, #SQ_NOMEM
99: add sp, sp, #D_FRAME
    LEAVE

// int _db_dump_command(argc, argv)
FN _db_dump_command
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, #0                     // path
    mov x22, #0                     // flags
    mov x23, #2
1:  cmp x23, x19
    b.ge 3f
    ldr x24, [x20, x23, lsl #3]
    add x23, x23, #1
    mov x0, x24
    LSTR x1, "--all"
    bl _str_cmp_eq
    cbz x0, 2f
    orr x22, x22, #DF_ALL
    b 1b
2:  mov x0, x24
    LSTR x1, "--check"
    bl _str_cmp_eq
    cbz x0, 21f
    orr x22, x22, #DF_CHECK
    b 1b
21: mov x0, x24
    LSTR x1, "--reread"
    bl _str_cmp_eq
    cbz x0, 22f
    orr x22, x22, #DF_REREAD
    b 1b
22: mov x21, x24
    b 1b
3:  cbz x21, 95f
    STG x22, _dump_flags, x9
    STG xzr, _dump_used, x9
    STG xzr, _dump_fails, x9
    STG xzr, _dump_pager, x9
    bl _arena_reset
    mov x0, x21
    mov x1, #0
    bl _pager_open
    cbnz x1, 90f
    mov x23, x0
    STG x23, _dump_pager, x9
30: mov x0, x23
    bl _pager_begin_read
    cbnz x0, 91f
    mov x0, x23
    bl _schema_get
    cbnz x1, 90f
    STG x0, _dump_schema, x9
    mov x24, x0
    tbz x22, #0, 4f                 // --all: sqlite_schema first
    LA x0, _dump_master
    LA x9, l_master
    mov x10, #13
    stp x9, x10, [x0, #SE_NAME]
    stp x9, x10, [x0, #SE_TBL]
    mov x9, #1
    str x9, [x0, #SE_ROOT]
    mov x1, #0
    bl dump_tree
    cbnz x0, 91f
4:  ldr x25, [x24, #SCH_ENTRIES]
    ldr x26, [x24, #SCH_COUNT]
5:  cbz x26, 8f
    ldr x9, [x25, #SE_ROOT]
    cbz x9, 7f
    tbnz x22, #0, 6f
    ldp x0, x1, [x25, #SE_NAME]
    cmp x1, #7
    b.lo 6f
    mov x1, #7
    LSTR x2, "sqlite_"
    mov x3, #7
    bl _coll_nocase
    cbz x0, 7f
6:  ldr x9, [x25, #SE_KIND]
    mov x1, #2
    cmp x9, #SEK_INDEX
    b.eq 61f
    cmp x9, #SEK_TABLE
    b.ne 7f
    ldr x10, [x25, #SE_FLAGS]
    and x1, x10, #SEF_WITHOUT_ROWID
61: mov x0, x25
    bl dump_tree
    cbnz x0, 91f
7:  add x25, x25, #SE_SIZE
    sub x26, x26, #1
    b 5b
8:  bl dump_flush
    tbz x22, #2, 81f                // --reread: wait for a line, dump again
    bic x22, x22, #DF_REREAD
    mov x0, x23
    bl _pager_end_read
82: mov x0, #0
    LA x1, _dump_byte
    mov x2, #1
    bl _read
    cmp x0, #1
    b.ne 30b
    LDG x9, _dump_byte
    and x9, x9, #0xff
    cmp x9, #10
    b.ne 82b
    b 30b
81: mov x0, x23
    bl _pager_close
    LDG x9, _dump_fails
    cmp x9, #0
    cset x0, ne
    LEAVE

90: mov x0, x1                      // err in x1
91: mov x24, x0                     // err in x0
    bl dump_flush
    LSTR x0, "db:dump: "
    bl _eprint_cstr
    mov x0, x24
    bl _sq_errstr
    bl _eprint_cstr
    LSTR x0, "\n"
    bl _eprint_cstr
    LDG x0, _dump_pager
    bl _pager_close
    mov x0, #1
    LEAVE
95: LSTR x0, "Usage: laravel db:dump [--all] [--check] [--reread] <file>\n"
    bl _eprint_cstr
    mov x0, #1
    LEAVE
