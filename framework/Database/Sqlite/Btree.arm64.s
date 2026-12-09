// ============================================================================
//  SQLite b-tree cursors (AArch64) — read side: table (rowid) and index
//  (record key) b-trees, interior-page descent, overflow chains.
//  Contract: framework/View/ENGINE.md, "SQLite storage"; layouts: sqlite.inc.
//
//    void              _bt_cursor_init(cur, pager, root, kind)
//    (err, eof)        _bt_first(cur)
//    (err, eof)        _bt_next(cur)
//    (err, eof, exact) _bt_seek_rowid(cur, rowid)
//    (err, eof, exact) _bt_seek_index(cur, key, nkey, keyinfo)
//    (ptr, len, err)   _bt_payload(cur)
//    (err, eof)        _bt_last(cur)                  D4: the largest entry
//
//  Internal exports for BtreeWrite.<arch>.s (same contracts as the local
//  names): _btc_cell_off, _btc_push, _btc_child, _btc_parse, _btc_root,
//  _btc_cell_rowid.
//
//  The cursor keeps page numbers, never page pointers: every step asks the
//  pager again (a cache hit is a hash lookup), so eviction cannot leave it
//  dangling. Every offset read from a page is checked; anything that does
//  not fit is SQ_CORRUPT. Cycles through the cursor's own path, more than
//  BT_MAX_DEPTH levels, a page of the wrong kind or an empty non-root page
//  are corrupt as well (as in SQLite's moveToChild).
// ============================================================================
.include "laravel.inc"
.include "sqlite.inc"

.macro BE16 wd, base, off
    ldrh \wd, [\base, \off]
    rev16 \wd, \wd
.endm
.macro BE32 wd, base, off
    ldr \wd, [\base, \off]
    rev \wd, \wd
.endm

// TOP xd, cur — xd = address of the cursor's current level
.macro TOP xd, cur
    ldr \xd, [\cur, #CUR_DEPTH]
    lsl \xd, \xd, #4
    add \xd, \xd, \cur
    add \xd, \xd, #CUR_STACK
.endm

// EMPTY_DB_EOF cur, label — an empty file (0 pages) still has an empty
// sqlite_schema: a cursor on root 1 is simply at eof
.macro EMPTY_DB_EOF cur, label
    ldr x9, [\cur, #CUR_PAGER]
    ldr x9, [x9, #PG_NPAGES]
    cbnz x9, 1f
    ldr x9, [\cur, #CUR_ROOT]
    cmp x9, #1
    b.eq \label
1:
.endm

SECTION_TEXT

// void _bt_cursor_init(cur, pager, root, kind)
FN _bt_cursor_init
    stp x1, x2, [x0, #CUR_PAGER]
    str x3, [x0, #CUR_KIND]
    str xzr, [x0, #CUR_STATE]
    mov x9, #-1
    str x9, [x0, #CUR_DEPTH]
    str xzr, [x0, #CUR_POVFL]
    ret

// (off, err) bt_cell_off(page, level*, usable) — leaf
//   The offset of the level's current cell (CL_IDX), checked to lie in
//   [cell array end, usable - 4] as SQLite's iCellFirst / iCellLast.
    .globl _btc_cell_off
_btc_cell_off:
bt_cell_off:
    ldr w9, [x1, #CL_PGNO]
    cmp w9, #1
    mov x10, #0
    mov x11, #100
    csel x10, x11, x10, eq          // header offset
    ldr w11, [x1, #CL_TYPE]
    cmp w11, #BTP_INTERIOR_INDEX
    mov x12, #8
    mov x13, #12
    csel x12, x13, x12, eq
    cmp w11, #BTP_INTERIOR_TABLE
    csel x12, x13, x12, eq          // header size
    add x10, x10, x12               // cell pointer array
    ldr w11, [x1, #CL_IDX]
    add x12, x10, x11, lsl #1
    ldrh w13, [x0, x12]
    rev16 w13, w13                  // cell offset
    ldr w11, [x1, #CL_N]
    add x10, x10, x11, lsl #1       // first byte after the array
    cmp x13, x10
    b.lo 9f
    sub x11, x2, #4
    cmp x13, x11
    b.hi 9f
    mov x0, x13
    mov x1, #SQ_OK
    ret
9:  mov x0, #0
    mov x1, #SQ_CORRUPT
    ret

// err cur_push(cur, pgno) — descend into page pgno (a new top level)
    .globl _btc_push
_btc_push:
cur_push:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x19, #CUR_DEPTH]
    add x21, x21, #1                // new depth
    cmp x21, #BT_MAX_DEPTH
    b.hs 90f
    cbz x21, 2f
    cmp x20, #1                     // page 1 is never a child
    b.eq 90f
    add x9, x19, #CUR_STACK         // cycle through our own path
    mov x10, #0
1:  cmp x10, x21
    b.hs 2f
    add x12, x9, x10, lsl #4
    ldr w11, [x12, #CL_PGNO]
    cmp x11, x20
    b.eq 90f
    add x10, x10, #1
    b 1b
2:  ldr x0, [x19, #CUR_PAGER]
    mov x1, x20
    bl _pager_get
    cbnz x1, 91f
    cmp x20, #1
    mov x9, #0
    mov x10, #100
    csel x9, x10, x9, eq
    add x22, x0, x9                 // b-tree page header
    ldrb w23, [x22]                 // page type
    mov x24, #BT_TABLE
    mov x25, #8                     // header size
    cmp w23, #BTP_LEAF_TABLE
    b.eq 3f
    mov x25, #12
    cmp w23, #BTP_INTERIOR_TABLE
    b.eq 3f
    mov x24, #BT_INDEX
    cmp w23, #BTP_INTERIOR_INDEX
    b.eq 3f
    mov x25, #8
    cmp w23, #BTP_LEAF_INDEX
    b.ne 90f
3:  ldr x10, [x19, #CUR_KIND]
    cbnz x10, 4f
    cbnz x21, 90f
    str x24, [x19, #CUR_KIND]       // BT_ANY: the root decides
    mov x10, x24
4:  cmp x10, x24
    b.ne 90f
    BE16 w26, x22, #3               // cells
    add x9, x9, x25
    add x9, x9, x26, lsl #1
    ldr x0, [x19, #CUR_PAGER]
    ldr x10, [x0, #PG_USABLE]
    cmp x9, x10
    b.hi 90f
    cbz x21, 5f
    cbz x26, 90f                    // an empty page below the root
5:  str x21, [x19, #CUR_DEPTH]
    TOP x9, x19
    str w20, [x9, #CL_PGNO]
    str wzr, [x9, #CL_IDX]
    str w26, [x9, #CL_N]
    str w23, [x9, #CL_TYPE]
    mov x0, #SQ_OK
    LEAVE
90: mov x0, #SQ_CORRUPT
    LEAVE
91: mov x0, x1
    LEAVE

// (pgno, err) cur_child(cur) — the child the top (interior) level's CL_IDX
// selects: the cell's left pointer, or the right-most pointer at CL_IDX = n
    .globl _btc_child
_btc_child:
cur_child:
    ENTER
    mov x19, x0
    TOP x20, x19
    ldr x0, [x19, #CUR_PAGER]
    ldr w1, [x20, #CL_PGNO]
    bl _pager_get
    cbnz x1, 91f
    mov x21, x0
    ldr w9, [x20, #CL_IDX]
    ldr w10, [x20, #CL_N]
    cmp w9, w10
    b.lo 1f
    ldr w9, [x20, #CL_PGNO]
    cmp w9, #1
    mov x10, #8
    mov x11, #108
    csel x10, x11, x10, eq
    BE32 w0, x21, x10
    b 2f
1:  mov x0, x21
    mov x1, x20
    ldr x9, [x19, #CUR_PAGER]
    ldr x2, [x9, #PG_USABLE]
    bl bt_cell_off
    cbnz x1, 91f
    BE32 w0, x21, x0
2:  cbz x0, 90f
    mov x1, #SQ_OK
    LEAVE
90: mov x1, #SQ_CORRUPT
91: mov x0, #0
    LEAVE

// err cur_leftmost(cur) — from the top level down to a leaf, leftmost path
// (an interior level's CL_IDX picks the first child)
cur_leftmost:
    ENTER
    mov x19, x0
1:  TOP x9, x19
    ldr w10, [x9, #CL_TYPE]
    cmp w10, #BTP_LEAF_TABLE
    b.eq 8f
    cmp w10, #BTP_LEAF_INDEX
    b.eq 8f
    mov x0, x19
    bl cur_child
    cbnz x1, 9f
    mov x1, x0
    mov x0, x19
    bl cur_push
    cbz x0, 1b
    LEAVE
8:  mov x0, #SQ_OK
    LEAVE
9:  mov x0, x1
    LEAVE

// err cur_parse(cur) — read the cell at the top level's CL_IDX (a leaf
// cell, or an interior index cell): rowid, payload size, local part,
// first overflow page. The cursor is then on that entry.
    .globl _btc_parse
_btc_parse:
cur_parse:
    ENTER
    mov x19, x0
    TOP x20, x19
    ldr x21, [x19, #CUR_PAGER]
    ldr x22, [x21, #PG_USABLE]
    mov x0, x21
    ldr w1, [x20, #CL_PGNO]
    bl _pager_get
    cbnz x1, 91f
    mov x23, x0                     // page
    mov x1, x20
    mov x2, x22
    bl bt_cell_off
    cbnz x1, 91f
    add x24, x23, x0                // cell
    add x25, x23, x22               // usable end
    ldr w26, [x20, #CL_TYPE]
    cmp w26, #BTP_INTERIOR_INDEX
    b.ne 1f
    add x24, x24, #4                // skip the child pointer
1:  mov x0, x24
    sub x1, x25, x24
    bl _sq_varint                   // payload size
    cbz x1, 90f
    add x24, x24, x1
    mov x27, x0
    lsr x9, x27, #31
    cbnz x9, 90f                    // > 2 GiB: not a real payload
    cmp w26, #BTP_LEAF_TABLE
    b.ne 2f
    mov x0, x24
    sub x1, x25, x24
    bl _sq_varint                   // rowid
    cbz x1, 90f
    add x24, x24, x1
    str x0, [x19, #CUR_ROWID]
2:  // local size: table leaf X = U-35, index X = (U-12)*64/255 - 23
    mov x9, #255
    sub x10, x22, #12
    lsl x11, x10, #5
    udiv x11, x11, x9
    sub x11, x11, #23               // M
    sub x12, x22, #35               // X (table leaf)
    cmp w26, #BTP_LEAF_TABLE
    b.eq 3f
    lsl x12, x10, #6
    udiv x12, x12, x9
    sub x12, x12, #23               // X (index)
3:  mov x13, x27                    // local = P
    mov x14, #0                     // first overflow page
    cmp x27, x12
    b.ls 4f
    sub x15, x27, x11               // K = M + (P-M) % (U-4)
    sub x9, x22, #4
    udiv x10, x15, x9
    msub x15, x10, x9, x15
    add x15, x15, x11
    cmp x15, x12
    csel x13, x15, x11, ls
    add x9, x24, x13
    add x9, x9, #4
    cmp x9, x25
    b.hi 90f
    BE32 w14, x24, x13
    cbz x14, 90f
    b 5f
4:  add x9, x24, x13
    cmp x9, x25
    b.hi 90f
5:  str x27, [x19, #CUR_PLEN]
    str x13, [x19, #CUR_PLOCAL]
    sub x9, x24, x23
    str x9, [x19, #CUR_POFF]
    str x14, [x19, #CUR_POVFL]
    ldr w9, [x20, #CL_PGNO]
    str x9, [x19, #CUR_CELLPG]
    mov x9, #1
    str x9, [x19, #CUR_STATE]
    mov x0, #SQ_OK
    LEAVE
90: mov x0, #SQ_CORRUPT
    LEAVE
91: mov x0, x1
    LEAVE

// (err, eof) cur_settle(cur) — the top level is a leaf: if its CL_IDX is
// past the end, climb to the next entry in key order
cur_settle:
    ENTER
    mov x19, x0
1:  TOP x9, x19
    ldr w10, [x9, #CL_IDX]
    ldr w11, [x9, #CL_N]
    cmp w10, w11
    b.lo 7f
2:  ldr x9, [x19, #CUR_DEPTH]       // pop
    cbz x9, 8f
    sub x9, x9, #1
    str x9, [x19, #CUR_DEPTH]
    TOP x9, x19
    ldr w10, [x9, #CL_IDX]
    ldr w11, [x9, #CL_N]
    ldr x12, [x19, #CUR_KIND]
    cmp x12, #BT_TABLE
    b.ne 4f
    add w10, w10, #1                // table: the next child, if any
    str w10, [x9, #CL_IDX]
    cmp w10, w11
    b.hi 2b
    mov x0, x19
    bl cur_child
    cbnz x1, 9f
    mov x1, x0
    mov x0, x19
    bl cur_push
    cbnz x0, 91f
    mov x0, x19
    bl cur_leftmost
    cbnz x0, 91f
    b 1b
4:  cmp w10, w11                    // index: the interior cell itself
    b.hs 2b
7:  mov x0, x19
    bl cur_parse
    cbnz x0, 91f
    mov x1, #0
    LEAVE
8:  str xzr, [x19, #CUR_STATE]
    mov x0, #SQ_OK
    mov x1, #1
    LEAVE
9:  mov x0, x1
91: str xzr, [x19, #CUR_STATE]
    mov x1, #1
    LEAVE

// err cur_root(cur) — reset to the root page
    .globl _btc_root
_btc_root:
cur_root:
    str xzr, [x0, #CUR_STATE]
    mov x9, #-1
    str x9, [x0, #CUR_DEPTH]
    ldr x1, [x0, #CUR_ROOT]
    b cur_push

// (err, eof) _bt_first(cur)
FN _bt_first
    ENTER
    mov x19, x0
    EMPTY_DB_EOF x19, 8f
    bl cur_root
    cbnz x0, 9f
    mov x0, x19
    bl cur_leftmost
    cbnz x0, 9f
    mov x0, x19
    bl cur_settle
    LEAVE
8:  str xzr, [x19, #CUR_STATE]
    mov x0, #SQ_OK
9:  mov x1, #1
    LEAVE

// (err, eof) _bt_last(cur) — the largest entry: the right-most path down
// to a leaf, its last cell (in an index b-tree too: the largest key is
// always on a leaf). An empty tree: eof.
FN _bt_last
    ENTER
    mov x19, x0
    EMPTY_DB_EOF x19, 8f
    bl cur_root
    cbnz x0, 9f
1:  TOP x9, x19
    ldr w10, [x9, #CL_N]
    ldr w11, [x9, #CL_TYPE]
    cmp w11, #BTP_LEAF_TABLE
    b.eq 2f
    cmp w11, #BTP_LEAF_INDEX
    b.eq 2f
    str w10, [x9, #CL_IDX]          // interior: the right-most child
    mov x0, x19
    bl cur_child
    cbnz x1, 91f
    mov x1, x0
    mov x0, x19
    bl cur_push
    cbnz x0, 9f
    b 1b
2:  cbz w10, 8f                     // an empty root leaf
    sub w10, w10, #1
    str w10, [x9, #CL_IDX]
    mov x0, x19
    bl cur_parse
    cbnz x0, 9f
    mov x1, #0
    LEAVE
8:  str xzr, [x19, #CUR_STATE]
    mov x0, #SQ_OK
    mov x1, #1
    LEAVE
91: mov x0, x1
9:  str xzr, [x19, #CUR_STATE]
    mov x1, #1
    LEAVE

// (err, eof) _bt_next(cur) — eof stays eof
FN _bt_next
    ENTER
    mov x19, x0
    ldr x9, [x19, #CUR_STATE]
    cbz x9, 8f
    TOP x9, x19
    ldr w10, [x9, #CL_IDX]
    add w10, w10, #1
    str w10, [x9, #CL_IDX]
    ldr w11, [x9, #CL_TYPE]
    cmp w11, #BTP_INTERIOR_INDEX
    b.ne 1f
    mov x0, x19                     // after an interior index entry: the
    bl cur_child                    // leftmost entry of the next subtree
    cbnz x1, 9f
    mov x1, x0
    mov x0, x19
    bl cur_push
    cbnz x0, 91f
    mov x0, x19
    bl cur_leftmost
    cbnz x0, 91f
1:  mov x0, x19
    bl cur_settle
    LEAVE
8:  mov x0, #SQ_OK
    mov x1, #1
    LEAVE
9:  mov x0, x1
91: str xzr, [x19, #CUR_STATE]
    mov x1, #1
    LEAVE

// (rowid, err) bt_cell_rowid(page, level*, usable) — the key of the
// level's current cell on a table page (interior or leaf)
    .globl _btc_cell_rowid
_btc_cell_rowid:
bt_cell_rowid:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    mov x19, x0
    mov x20, x1
    mov x21, x2
    bl bt_cell_off
    cbnz x1, 9f
    add x22, x19, x0                // cell
    add x21, x19, x21               // usable end
    ldr w9, [x20, #CL_TYPE]
    cmp w9, #BTP_INTERIOR_TABLE
    b.ne 1f
    add x22, x22, #4
    b 2f
1:  mov x0, x22                     // leaf: skip the payload size
    sub x1, x21, x22
    bl _sq_varint
    cbz x1, 8f
    add x22, x22, x1
2:  mov x0, x22
    sub x1, x21, x22
    bl _sq_varint
    cbz x1, 8f
    mov x1, #SQ_OK
    b 9f
8:  mov x1, #SQ_CORRUPT
9:  ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// (err, eof, exact) _bt_seek_rowid(cur, rowid)
//   Positions a table cursor on the first entry with rowid >= the given one
//   (eof when there is none); exact = 1 when that rowid is equal.
FN _bt_seek_rowid
    ENTER
    mov x19, x0
    mov x20, x1
    mov x0, #SQ_OK
    EMPTY_DB_EOF x19, 90f
    mov x0, x19
    bl cur_root
    cbnz x0, 90f
    ldr x9, [x19, #CUR_KIND]
    cmp x9, #BT_TABLE
    b.ne 92f
1:  TOP x21, x19
    ldr x0, [x19, #CUR_PAGER]
    ldr x23, [x0, #PG_USABLE]
    ldr w1, [x21, #CL_PGNO]
    bl _pager_get
    cbnz x1, 91f
    mov x22, x0                     // page
    mov x24, #0                     // lo
    ldr w25, [x21, #CL_N]           // hi
2:  cmp x24, x25                    // first cell with key >= rowid
    b.hs 4f
    add x26, x24, x25
    lsr x26, x26, #1
    str w26, [x21, #CL_IDX]
    mov x0, x22
    mov x1, x21
    mov x2, x23
    bl bt_cell_rowid
    cbnz x1, 91f
    cmp x0, x20
    b.ge 3f
    add x24, x26, #1
    b 2b
3:  mov x25, x26
    b 2b
4:  str w24, [x21, #CL_IDX]
    ldr w9, [x21, #CL_TYPE]
    cmp w9, #BTP_LEAF_TABLE
    b.eq 5f
    mov x0, x19
    bl cur_child
    cbnz x1, 91f
    mov x1, x0
    mov x0, x19
    bl cur_push
    cbnz x0, 90f
    b 1b
5:  mov x0, x19
    bl cur_settle
    cbnz x0, 90f
    mov x2, #0
    cbnz x1, 6f
    ldr x9, [x19, #CUR_ROWID]
    cmp x9, x20
    cset x2, eq
6:  LEAVE
91: mov x0, x1
90: str xzr, [x19, #CUR_STATE]
    mov x1, #1
    mov x2, #0
    LEAVE
92: mov x0, #SQ_MISUSE
    b 90b

// (err, eof, exact) _bt_seek_index(cur, key, nkey, keyinfo)
//   Positions an index cursor on the first entry whose first nkey fields
//   compare >= key (slots; _rec_compare with keyinfo); exact = 1 when they
//   compare equal.
FN _bt_seek_index
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x0, #SQ_OK
    EMPTY_DB_EOF x19, 90f
    mov x0, x19
    bl cur_root
    cbnz x0, 90f
    ldr x9, [x19, #CUR_KIND]
    cmp x9, #BT_INDEX
    b.ne 92f
1:  TOP x23, x19
    mov x24, #0                     // lo
    ldr w25, [x23, #CL_N]           // hi
2:  cmp x24, x25
    b.hs 4f
    add x26, x24, x25
    lsr x26, x26, #1
    str w26, [x23, #CL_IDX]
    mov x0, x19
    bl cur_parse
    cbnz x0, 90f
    mov x0, x19
    bl _bt_payload
    cbnz x2, 91f
    mov x2, x20
    mov x3, x21
    mov x4, x22
    bl _rec_compare
    cbnz x1, 91f
    cmp x0, #0
    b.ge 3f
    add x24, x26, #1
    b 2b
3:  mov x25, x26
    b 2b
4:  str w24, [x23, #CL_IDX]
    ldr w9, [x23, #CL_TYPE]
    cmp w9, #BTP_LEAF_INDEX
    b.eq 5f
    mov x0, x19
    bl cur_child
    cbnz x1, 91f
    mov x1, x0
    mov x0, x19
    bl cur_push
    cbnz x0, 90f
    b 1b
5:  mov x0, x19
    bl cur_settle
    cbnz x0, 90f
    cbnz x1, 7f
    mov x0, x19
    bl _bt_payload
    cbnz x2, 91f
    mov x2, x20
    mov x3, x21
    mov x4, x22
    bl _rec_compare
    cbnz x1, 91f
    cmp x0, #0
    cset x2, eq
    mov x0, #SQ_OK
    mov x1, #0
    LEAVE
7:  mov x0, #SQ_OK
    mov x2, #0
    LEAVE
91: mov x0, x1
    cbnz x0, 90f
    mov x0, x2
90: str xzr, [x19, #CUR_STATE]
    mov x1, #1
    mov x2, #0
    LEAVE
92: mov x0, #SQ_MISUSE
    b 90b

// (ptr, len, err) _bt_payload(cur)
//   The current entry's payload (a record). Entirely local: a pointer into
//   the page cache, valid until the next pager / cursor call. With overflow
//   pages: assembled into the request arena.
FN _bt_payload
    ENTER
    mov x19, x0
    ldr x9, [x19, #CUR_STATE]
    cbz x9, 92f
    ldr x20, [x19, #CUR_PAGER]
    mov x0, x20
    ldr x1, [x19, #CUR_CELLPG]
    bl _pager_get
    cbnz x1, 93f
    ldr x9, [x19, #CUR_POFF]
    add x21, x0, x9                 // local payload
    ldr x22, [x19, #CUR_PLEN]
    ldr x23, [x19, #CUR_POVFL]
    cbnz x23, 1f
    mov x0, x21
    mov x1, x22
    mov x2, #SQ_OK
    LEAVE
1:  mov x0, x22
    bl _arena_alloc
    cbz x0, 91f
    mov x24, x0                     // buffer
    ldr x2, [x19, #CUR_PLOCAL]
    mov x1, x21
    bl _sq_copy
    mov x25, x0                     // write position
    ldr x9, [x19, #CUR_PLOCAL]
    sub x26, x22, x9                // remaining
    ldr x27, [x20, #PG_USABLE]
    sub x27, x27, #4                // bytes per overflow page
2:  cbz x26, 8f
    cbz x23, 90f                    // chain ends early
    mov x0, x20
    mov x1, x23
    bl _pager_get
    cbnz x1, 93f
    BE32 w23, x0, #0                // next page
    add x1, x0, #4
    cmp x26, x27
    csel x2, x26, x27, lo
    sub x26, x26, x2
    mov x0, x25
    bl _sq_copy
    mov x25, x0
    b 2b
8:  mov x0, x24
    mov x1, x22
    mov x2, #SQ_OK
    LEAVE
90: mov x2, #SQ_CORRUPT
    b 99f
91: mov x2, #SQ_NOMEM
    b 99f
92: mov x2, #SQ_MISUSE
    b 99f
93: mov x2, x1
99: mov x0, #0
    mov x1, #0
    LEAVE
