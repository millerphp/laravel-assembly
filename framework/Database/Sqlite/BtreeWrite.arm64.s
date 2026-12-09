// ============================================================================
//  SQLite b-tree writes (AArch64) — insert, delete, balancing, overflow
//  chains, create / drop / clear. Trees stay what SQLite's integrity_check
//  calls valid (balanced, no empty non-root page, exact free space and
//  overflow chains); page layouts are not byte-identical to SQLite's.
//  Contract: framework/View/ENGINE.md, "SQLite storage — write API (D4)".
//
//    err          _bt_insert(cur, rowid, data, len)               table
//    err          _bt_insert_index(cur, rec, len, nkey, keyinfo)  index
//    err          _bt_delete(cur, keyinfo)
//    (rowid, err) _bt_new_rowid(cur)
//    (root, err)  _bt_create_table(pager, kind)
//    err          _bt_drop_table(pager, root)
//    (count, err) _bt_clear_table(pager, root)
//
//  Method. Every page change rebuilds the page from a list of cells (CS:
//  pointers + sizes, the bytes copied into a per-operation pool), packed at
//  the end of the page: no freeblocks, no fragments. A list that does not
//  fit (or leaves a non-root page under a third full) is balanced with up
//  to three siblings (SQLite's balance_nonroot): their cells and the
//  dividers between them are gathered, split into as few pages as fit
//  (then evened out right to left), the old page numbers reused, extra
//  pages allocated or freed, and the parent's list rebuilt — which is
//  balanced in turn, up to the root. A root that overflows moves its
//  content into a new child (balance_deeper); a root left with no cell and
//  one child takes the child's content when it fits (balance_shallower).
//  Appending past the last rowid of the right-most leaf splits off a page
//  with just the new cell (balance_quick), so sequential inserts fill pages.
//  Index cells move between leaf and interior pages as they are (same local
//  payload size); table leaf dividers are the left page's largest rowid.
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
// PUT32 / PUT16 — big-endian stores (clobber w16)
.macro PUT32 ws, base, off
    rev w16, \ws
    str w16, [\base, \off]
.endm
.macro PUT16 ws, base, off
    rev16 w16, \ws
    strh w16, [\base, \off]
.endm
// TOP xd, cur — address of the cursor's current level
.macro TOP xd, cur
    ldr \xd, [\cur, #CUR_DEPTH]
    lsl \xd, \xd, #4
    add \xd, \xd, \cur
    add \xd, \xd, #CUR_STACK
.endm
// LEVEL xd, cur, xL — address of level xL
.macro LEVEL xd, cur, lv
    lsl \xd, \lv, #4
    add \xd, \xd, \cur
    add \xd, \xd, #CUR_STACK
.endm

// --- the per-operation context (caller's stack) ------------------------------
.equ BW_CUR,    0
.equ BW_PAGER,  8
.equ BW_U,      16          /* usable size */
.equ BW_POOL,   24          /* heap chunk list: [next, size] + bytes */
.equ BW_PP,     32          /* bump pointer in the current chunk */
.equ BW_PE,     40          /* its end */
.equ BW_APPEND, 48          /* 1: the new cell went past the leaf's last cell */
.equ BW_KIND,   56          /* BT_TABLE | BT_INDEX */
.equ BW_ROWID,  64          /* table key */
.equ BW_KEY,    72          /* index key slots */
.equ BW_NKEY,   80
.equ BW_KI,     88          /* KEYINFO */
.equ BW_PBUF,   96          /* heap buffer: an assembled overflowing payload */
.equ BW_PBCAP,  104
.equ BW_SIZE,   112

// --- a cell list (pool) ------------------------------------------------------------
.equ CS_N,     0
.equ CS_CAP,   8
.equ CS_RIGHT, 16           /* interior: the right-most child */
.equ CS_TYPE,  24           /* BTP_* of the page it describes */
.equ CS_ARR,   32           /* CS_CAP entries of [ptr, len] */

// --- balance_nonroot's frame (its stack) --------------------------------------------
.equ BN_L,     0
.equ BN_CS,    8
.equ BN_PCS,   16
.equ BN_PIDX,  24
.equ BN_PN,    32
.equ BN_NOLD,  40
.equ BN_FIRST, 48
.equ BN_OLD,   56           /* 3 page numbers */
.equ BN_SIB,   80           /* 3 CS* */
.equ BN_G,     104          /* the gathered cells */
.equ BN_R,     112          /* interior: the last sibling's right child */
.equ BN_K,     120          /* new pages */
.equ BN_START, 128          /* per new page: first cell in G */
.equ BN_END,   136          /*               one past its last */
.equ BN_LOAD,  144          /*               bytes used (cells + pointers) */
.equ BN_NEWP,  152          /*               page number */
.equ BN_TYPE,  160
.equ BN_CAPB,  168          /* bytes a non-root page offers */
.equ BN_SEP,   176          /* 1: a cell separates pages (all but table leaves) */
.equ BN_SIZE,  192

SECTION_TEXT

// ---------------------------------------------------------------------------
//  small leaf helpers
// ---------------------------------------------------------------------------

// size hdrsize(type) — leaf
hdrsize:
    tst x0, #8
    mov x0, #8
    mov x9, #12
    csel x0, x9, x0, eq
    ret

// local bw_local(U, type, P) — leaf: the bytes of a payload of size P kept
// on the page (table leaf X = U-35, else (U-12)*64/255-23; M = (U-12)*32/255-23)
bw_local:
    mov x9, #255
    sub x10, x0, #12
    lsl x11, x10, #5
    udiv x11, x11, x9
    sub x11, x11, #23               // M
    sub x12, x0, #35
    cmp x1, #BTP_LEAF_TABLE
    b.eq 1f
    lsl x12, x10, #6
    udiv x12, x12, x9
    sub x12, x12, #23               // X (index)
1:  cmp x2, x12
    b.hi 2f
    mov x0, x2
    ret
2:  sub x13, x2, x11                // K = M + (P-M) % (U-4)
    sub x14, x0, #4
    udiv x15, x13, x14
    msub x13, x15, x14, x13
    add x13, x13, x11
    cmp x13, x12
    csel x0, x13, x11, ls
    ret

// bytes cs_sum(arr, count) — leaf: cells + their pointers (cells at least 4)
cs_sum:
    mov x9, #0
1:  cbz x1, 2f
    ldr x10, [x0, #8]
    cmp x10, #4
    mov x11, #4
    csel x10, x11, x10, lo
    add x9, x9, x10
    add x9, x9, #2
    add x0, x0, #16
    sub x1, x1, #1
    b 1b
2:  mov x0, x9
    ret

// cost cell_cost(len) — leaf
cell_cost:
    cmp x0, #4
    mov x9, #4
    csel x0, x9, x0, lo
    add x0, x0, #2
    ret

// rowid rowid13(cell) — the rowid of a table leaf cell (trusted bytes)
rowid13:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    mov x1, #9
    bl _sq_varint
    add x0, x19, x1
    mov x1, #9
    bl _sq_varint
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// void cs_insert(cs, idx, ptr, len) — leaf; CS_CAP must allow it
cs_insert:
    ldr x9, [x0, #CS_N]
    add x10, x0, #CS_ARR
1:  cmp x9, x1                      // shift [idx, n) up by one
    b.ls 2f
    sub x11, x9, #1
    add x12, x10, x11, lsl #4
    ldp x13, x14, [x12]
    stp x13, x14, [x12, #16]
    mov x9, x11
    b 1b
2:  add x12, x10, x1, lsl #4
    stp x2, x3, [x12]
    ldr x9, [x0, #CS_N]
    add x9, x9, #1
    str x9, [x0, #CS_N]
    ret

// void cs_remove(cs, idx) — leaf
cs_remove:
    ldr x9, [x0, #CS_N]
    add x10, x0, #CS_ARR
    sub x9, x9, #1
    str x9, [x0, #CS_N]
1:  cmp x1, x9
    b.hs 2f
    add x12, x10, x1, lsl #4
    ldp x13, x14, [x12, #16]
    stp x13, x14, [x12]
    add x1, x1, #1
    b 1b
2:  ret

// void cs_append(cs, ptr, len) — leaf
cs_append:
    ldr x9, [x0, #CS_N]
    add x10, x0, #CS_ARR
    add x10, x10, x9, lsl #4
    stp x1, x2, [x10]
    add x9, x9, #1
    str x9, [x0, #CS_N]
    ret

// ---------------------------------------------------------------------------
//  the pool
// ---------------------------------------------------------------------------

// void bw_init(ctx, cur)
bw_init:
    mov x9, #0
1:  str xzr, [x0, x9]
    add x9, x9, #8
    cmp x9, #BW_SIZE
    b.lo 1b
    str x1, [x0, #BW_CUR]
    ldr x9, [x1, #CUR_PAGER]
    str x9, [x0, #BW_PAGER]
    ldr x10, [x9, #PG_EPOCH]        // a new operation: pages earlier ones
    add x10, x10, #1                // dirtied may be spilled
    str x10, [x9, #PG_EPOCH]
    ldr x9, [x9, #PG_USABLE]
    str x9, [x0, #BW_U]
    ret

// void bw_init_pager(ctx, pager)
bw_init_pager:
    mov x9, #0
1:  str xzr, [x0, x9]
    add x9, x9, #8
    cmp x9, #BW_SIZE
    b.lo 1b
    str x1, [x0, #BW_PAGER]
    ldr x10, [x1, #PG_EPOCH]
    add x10, x10, #1
    str x10, [x1, #PG_EPOCH]
    ldr x9, [x1, #PG_USABLE]
    str x9, [x0, #BW_U]
    ret

// void bw_done(ctx) — frees the pool and the payload buffer
bw_done:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov x19, x0
    ldr x20, [x19, #BW_POOL]
1:  cbz x20, 2f
    mov x0, x20
    ldr x20, [x20]
    bl _heap_free
    b 1b
2:  str xzr, [x19, #BW_POOL]
    str xzr, [x19, #BW_PP]
    str xzr, [x19, #BW_PE]
    ldr x0, [x19, #BW_PBUF]
    bl _heap_free
    str xzr, [x19, #BW_PBUF]
    str xzr, [x19, #BW_PBCAP]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// ptr bw_alloc(ctx, n) — 8-aligned pool bytes, 0 when the heap is full
bw_alloc:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    str x21, [sp, #32]
    mov x19, x0
    add x20, x1, #7
    and x20, x20, #~7
    ldr x9, [x19, #BW_PP]
    ldr x10, [x19, #BW_PE]
    add x11, x9, x20
    cbz x9, 1f
    cmp x11, x10
    b.ls 8f
1:  ldr x9, [x19, #BW_PAGER]        // a new chunk: max(n, 4 pages, 64 KiB)
    ldr x9, [x9, #PG_PSIZE]
    lsl x21, x9, #2
    mov x9, #0x10000
    cmp x21, x9
    csel x21, x9, x21, lo
    cmp x21, x20
    csel x21, x20, x21, lo
    add x0, x21, #16
    bl _heap_alloc
    cbz x0, 9f
    ldr x9, [x19, #BW_POOL]
    str x9, [x0]
    str x0, [x19, #BW_POOL]
    add x9, x0, #16
    add x10, x9, x21
    str x10, [x19, #BW_PE]
    add x11, x9, x20
8:  str x11, [x19, #BW_PP]
    mov x0, x9
9:  ldp x19, x20, [sp, #16]
    ldr x21, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// cs bw_cs_new(ctx, cap, type) — an empty list (0 = heap full)
bw_cs_new:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov x19, x1
    mov x20, x2
    lsl x1, x1, #4
    add x1, x1, #CS_ARR
    bl bw_alloc
    cbz x0, 9f
    str xzr, [x0, #CS_N]
    str x19, [x0, #CS_CAP]
    str xzr, [x0, #CS_RIGHT]
    str x20, [x0, #CS_TYPE]
9:  ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #48
    ret

// ---------------------------------------------------------------------------
//  cells
// ---------------------------------------------------------------------------

// (size, err) bw_cell_size(U, type, cell, avail) — the cell's raw size
bw_cell_size:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, #0                     // header bytes
    cmp x20, #BTP_INTERIOR_TABLE
    b.ne 1f
    cmp x22, #5
    b.lo 90f
    add x0, x21, #4
    sub x1, x22, #4
    bl _sq_varint
    cbz x1, 90f
    add x0, x1, #4
    mov x1, #SQ_OK
    LEAVE
1:  cmp x20, #BTP_INTERIOR_INDEX
    b.ne 2f
    mov x23, #4
2:  cmp x22, x23
    b.ls 90f
    add x0, x21, x23
    sub x1, x22, x23
    bl _sq_varint                   // payload size
    cbz x1, 90f
    add x23, x23, x1
    mov x24, x0
    lsr x9, x24, #31
    cbnz x9, 90f
    cmp x20, #BTP_LEAF_TABLE
    b.ne 3f
    cmp x22, x23
    b.ls 90f
    add x0, x21, x23
    sub x1, x22, x23
    bl _sq_varint                   // rowid
    cbz x1, 90f
    add x23, x23, x1
3:  mov x0, x19
    mov x1, x20
    mov x2, x24
    bl bw_local
    add x23, x23, x0
    cmp x0, x24
    b.hs 4f
    add x23, x23, #4                // first overflow page
4:  cmp x23, x22
    b.hi 90f
    mov x0, x23
    mov x1, #SQ_OK
    LEAVE
90: mov x0, #0
    mov x1, #SQ_CORRUPT
    LEAVE

// (first, count, local_ptr) bw_ovfl_info(U, type, cell) — a payload cell's
// overflow chain: first page and page count (0, 0 when all local); trusted
// bytes (a pool copy or a checked page)
bw_ovfl_info:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    cmp x20, #BTP_INTERIOR_INDEX
    b.ne 1f
    add x21, x21, #4
1:  mov x0, x21
    mov x1, #9
    bl _sq_varint
    add x21, x21, x1
    mov x22, x0                     // P
    cmp x20, #BTP_LEAF_TABLE
    b.ne 2f
    mov x0, x21
    mov x1, #9
    bl _sq_varint
    add x21, x21, x1
2:  mov x0, x19
    mov x1, x20
    mov x2, x22
    bl bw_local
    mov x2, x21                     // local payload
    cmp x0, x22
    b.hs 8f
    BE32 w9, x21, x0
    sub x10, x22, x0                // ceil((P - local) / (U - 4))
    sub x11, x19, #4
    add x10, x10, x11
    sub x10, x10, #1
    udiv x1, x10, x11
    mov x0, x9
    LEAVE
8:  mov x0, #0
    mov x1, #0
    LEAVE

// err bw_free_chain(ctx, first, count) — frees an overflow chain
bw_free_chain:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    ldr x22, [x19, #BW_PAGER]
1:  cbz x21, 8f
    cmp x20, #2
    b.lo 90f
    ldr x9, [x22, #PG_NPAGES]
    cmp x20, x9
    b.hi 90f
    mov x0, x22
    mov x1, x20
    bl _pager_get
    cbnz x1, 91f
    BE32 w23, x0, #0
    mov x0, x22
    mov x1, x20
    bl _pager_free_page
    cbnz x0, 9f
    mov x20, x23
    sub x21, x21, #1
    b 1b
8:  mov x0, #SQ_OK
9:  LEAVE
90: mov x0, #SQ_CORRUPT
    LEAVE
91: mov x0, x1
    LEAVE

// err bw_free_cell_ovfl(ctx, type, cell)
bw_free_cell_ovfl:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    ldr x0, [x19, #BW_U]
    bl bw_ovfl_info
    mov x2, x1
    mov x1, x0
    mov x0, #SQ_OK
    cbz x2, 9f
    mov x0, x19
    bl bw_free_chain
9:  ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// (ptr, size, err) bw_make_cell(ctx, type, rowid, data, len)
//   A table leaf (13) or index leaf (10) cell in the pool; the overflow
//   pages it needs are allocated and written. data must not point into the
//   page cache.
bw_make_cell:
    ENTER
    sub sp, sp, #16
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    ldr x0, [x19, #BW_U]
    mov x1, x20
    mov x2, x23
    bl bw_local
    mov x24, x0                     // local
    mov x0, x23
    bl _sq_varint_len
    mov x25, x0                     // header bytes
    cmp x20, #BTP_LEAF_TABLE
    b.ne 1f
    mov x0, x21
    bl _sq_varint_len
    add x25, x25, x0
1:  add x26, x25, x24               // size
    cmp x24, x23
    b.hs 2f
    add x26, x26, #4
2:  mov x0, x19
    mov x1, x26
    bl bw_alloc
    cbz x0, 91f
    mov x27, x0                     // the cell
    mov x1, x23
    bl _sq_put_varint
    add x28, x27, x0
    cmp x20, #BTP_LEAF_TABLE
    b.ne 3f
    mov x0, x28
    mov x1, x21
    bl _sq_put_varint
    add x28, x28, x0
3:  mov x0, x28
    mov x1, x22
    mov x2, x24
    bl _sq_copy
    mov x28, x0                     // where the first overflow page number goes
    cmp x24, x23
    b.hs 8f
    add x22, x22, x24               // source of the rest
    sub x23, x23, x24               // bytes left
4:  cbz x23, 8f
    ldr x0, [x19, #BW_PAGER]
    bl _pager_alloc_page
    cbnz x2, 92f
    PUT32 w0, x28, #0
    str wzr, [x1]                   // next = 0 (zeroed already)
    mov x28, x1
    add x0, x1, #4
    ldr x9, [x19, #BW_U]
    sub x9, x9, #4
    cmp x23, x9
    csel x2, x23, x9, lo
    str x2, [sp]
    mov x1, x22
    bl _sq_copy
    ldr x9, [sp]
    add x22, x22, x9
    sub x23, x23, x9
    b 4b
8:  mov x0, x27
    mov x1, x26
    mov x2, #SQ_OK
    add sp, sp, #16
    LEAVE
91: mov x2, #SQ_NOMEM
92: mov x0, #0
    mov x1, #0
    add sp, sp, #16
    LEAVE

// (cs, err) bw_load(ctx, pgno, extra) — the page's cells, copied into the
// pool (room for `extra` more)
bw_load:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    ldr x0, [x19, #BW_PAGER]
    mov x1, x20
    bl _pager_get
    cbnz x1, 91f
    mov x22, x0                     // page
    cmp x20, #1
    mov x23, #0
    mov x9, #100
    csel x23, x9, x23, eq           // header offset
    ldrb w24, [x22, x23]            // type
    cmp w24, #BTP_INTERIOR_INDEX
    b.eq 1f
    cmp w24, #BTP_INTERIOR_TABLE
    b.eq 1f
    cmp w24, #BTP_LEAF_INDEX
    b.eq 1f
    cmp w24, #BTP_LEAF_TABLE
    b.ne 90f
1:  add x9, x22, x23
    BE16 w25, x9, #3                // cells
    mov x0, x24
    bl hdrsize
    add x26, x23, x0                // cell pointer array
    add x9, x26, x25, lsl #1
    ldr x10, [x19, #BW_U]
    cmp x9, x10
    b.hi 90f
    mov x0, x19
    add x1, x25, x21
    mov x2, x24
    bl bw_cs_new
    cbz x0, 92f
    mov x27, x0
    tst x24, #8
    b.ne 2f
    add x9, x22, x23
    BE32 w9, x9, #8
    str x9, [x27, #CS_RIGHT]
2:  mov x28, #0
3:  cmp x28, x25
    b.hs 8f
    add x9, x26, x28, lsl #1
    BE16 w10, x22, x9               // cell offset
    add x9, x26, x25, lsl #1
    cmp x10, x9
    b.lo 90f
    ldr x11, [x19, #BW_U]
    sub x12, x11, #4
    cmp x10, x12
    b.hi 90f
    stp x10, xzr, [sp, #-16]!
    ldr x0, [x19, #BW_U]
    mov x1, x24
    add x2, x22, x10
    sub x3, x11, x10
    bl bw_cell_size
    ldp x10, x11, [sp], #16
    cbnz x1, 91f
    stp x10, x0, [sp, #-16]!        // offset, size
    mov x0, x19
    mov x1, x0
    ldr x1, [sp, #8]
    bl bw_alloc
    ldp x10, x11, [sp], #16
    cbz x0, 92f
    stp x0, x11, [sp, #-16]!
    add x1, x22, x10
    mov x2, x11
    bl _sq_copy
    ldp x1, x2, [sp], #16
    mov x0, x27
    bl cs_append
    add x28, x28, #1
    b 3b
8:  mov x0, x27
    mov x1, #SQ_OK
    LEAVE
90: mov x1, #SQ_CORRUPT
    b 91f
92: mov x1, #SQ_NOMEM
91: mov x0, #0
    LEAVE

// err bw_compose(ctx, pgno, type, arr, count, right) — writes the page
// from cells (packed from the end of the usable area down)
bw_compose:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    mov x24, x5
    ldr x0, [x19, #BW_PAGER]
    mov x1, x20
    bl _pager_write
    cbnz x1, 91f
    mov x25, x0                     // page
    cmp x20, #1
    mov x9, #0
    mov x10, #100
    csel x9, x10, x9, eq
    add x26, x25, x9                // b-tree header
    strb w21, [x26]
    strh wzr, [x26, #1]             // no freeblocks
    PUT16 w23, x26, #3
    strb wzr, [x26, #7]             // no fragments
    mov x0, x21
    bl hdrsize
    add x27, x26, x0                // cell pointer array
    cmp x0, #12
    b.ne 1f
    PUT32 w24, x26, #8
1:  ldr x28, [x19, #BW_U]           // top of the content area
2:  cbz x23, 8f
    ldp x1, x2, [x22], #16
    cmp x2, #4
    mov x9, #4
    csel x9, x9, x2, lo
    sub x28, x28, x9
    PUT16 w28, x27, #0
    add x27, x27, #2
    add x0, x25, x28
    bl _sq_copy
    sub x23, x23, #1
    b 2b
8:  PUT16 w28, x26, #5              // 65536 is stored as 0
    mov x0, #SQ_OK
    LEAVE
91: mov x0, x1
    LEAVE

// ---------------------------------------------------------------------------
//  balancing
// ---------------------------------------------------------------------------

// err bw_balance(ctx, L, cs) — make the page at cursor level L hold the
// cells of cs (which may not fit, or leave it nearly empty)
bw_balance:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    ldr x22, [x19, #BW_CUR]
    LEVEL x23, x22, x20
    ldr w24, [x23, #CL_PGNO]
    ldr x25, [x21, #CS_TYPE]
    cmp x24, #1
    mov x26, #0
    mov x9, #100
    csel x26, x9, x26, eq           // header offset
    mov x0, x25
    bl hdrsize
    ldr x9, [x19, #BW_U]
    sub x27, x9, x26
    sub x27, x27, x0                // bytes available
    add x0, x21, #CS_ARR
    ldr x1, [x21, #CS_N]
    bl cs_sum
    mov x28, x0                     // bytes used
    cbnz x20, 50f
    // --- the root ---
    cmp x28, x27
    b.hi 20f
    ldr x9, [x21, #CS_N]
    cbnz x9, 10f
    tst x25, #8
    b.ne 10f
    mov x0, x19                     // no cell, one child: take its content?
    ldr x1, [x21, #CS_RIGHT]
    mov x2, #0
    bl bw_load
    cbnz x1, 91f
    mov x27, x0                     // child's cells
    ldr x0, [x27, #CS_TYPE]
    bl hdrsize
    ldr x9, [x19, #BW_U]
    sub x9, x9, x26
    sub x28, x9, x0
    add x0, x27, #CS_ARR
    ldr x1, [x27, #CS_N]
    bl cs_sum
    cmp x0, x28
    b.hi 10f
    mov x0, x19
    mov x1, x24
    ldr x2, [x27, #CS_TYPE]
    add x3, x27, #CS_ARR
    ldr x4, [x27, #CS_N]
    ldr x5, [x27, #CS_RIGHT]
    bl bw_compose
    cbnz x0, 9f
    ldr x0, [x19, #BW_PAGER]
    ldr x1, [x21, #CS_RIGHT]
    bl _pager_free_page
    b 9f
10: mov x0, x19
    mov x1, x24
    mov x2, x25
    add x3, x21, #CS_ARR
    ldr x4, [x21, #CS_N]
    ldr x5, [x21, #CS_RIGHT]
    bl bw_compose
    b 9f
20: // the root overflows: its content moves into a new child
    ldr x9, [x22, #CUR_DEPTH]
    add x9, x9, #1
    cmp x9, #BT_MAX_DEPTH
    b.hs 90f
    ldr x0, [x19, #BW_PAGER]
    bl _pager_alloc_page
    cbnz x2, 92f
    mov x26, x0                     // the new child
    and x27, x25, #~8               // interior type of the root
    mov x0, x19
    mov x1, x24
    mov x2, x27
    mov x3, #0
    mov x4, #0
    mov x5, x26
    bl bw_compose
    cbnz x0, 9f
    ldr x9, [x22, #CUR_DEPTH]       // shift levels 1.. down by one
1:  cbz x9, 2f
    LEVEL x10, x22, x9
    ldp x11, x12, [x10]
    stp x11, x12, [x10, #CL_SIZE]
    sub x9, x9, #1
    b 1b
2:  ldr x9, [x22, #CUR_DEPTH]
    add x9, x9, #1
    str x9, [x22, #CUR_DEPTH]
    add x10, x22, #CUR_STACK
    str wzr, [x10, #CL_IDX]
    str wzr, [x10, #CL_N]
    str w27, [x10, #CL_TYPE]
    add x10, x10, #CL_SIZE
    str w26, [x10, #CL_PGNO]
    str wzr, [x10, #CL_IDX]
    ldr x9, [x21, #CS_N]
    str w9, [x10, #CL_N]
    str w25, [x10, #CL_TYPE]
    mov x0, x19
    mov x1, #1
    mov x2, x21
    bl bw_balance
    b 9f
50: // --- a non-root page: fits and at least a third full → just write it
    cmp x28, x27
    b.hi 60f
    ldr x9, [x21, #CS_N]
    cbz x9, 60f
    sub x9, x27, x28                // free bytes * 3 > U * 2: too empty
    add x9, x9, x9, lsl #1
    ldr x10, [x19, #BW_U]
    lsl x10, x10, #1
    cmp x9, x10
    b.hi 60f
    mov x0, x19
    mov x1, x24
    mov x2, x25
    add x3, x21, #CS_ARR
    ldr x4, [x21, #CS_N]
    ldr x5, [x21, #CS_RIGHT]
    bl bw_compose
    b 9f
60: mov x0, x19
    mov x1, x20
    mov x2, x21
    bl bw_balance_nonroot
9:  LEAVE
90: mov x0, #SQ_CORRUPT
    LEAVE
91: mov x0, x1
    LEAVE
92: mov x0, x2
    LEAVE

// err bw_balance_nonroot(ctx, L, cs)
bw_balance_nonroot:
    ENTER
    sub sp, sp, #BN_SIZE
    mov x19, x0
    mov x20, sp                     // frame
    str x1, [x20, #BN_L]
    str x2, [x20, #BN_CS]
    ldr x9, [x2, #CS_TYPE]
    str x9, [x20, #BN_TYPE]
    ldr x22, [x19, #BW_CUR]
    sub x9, x1, #1
    LEVEL x23, x22, x9              // the parent's level
    mov x0, x19
    ldr w1, [x23, #CL_PGNO]
    mov x2, #0
    bl bw_load
    cbnz x1, 91f
    str x0, [x20, #BN_PCS]
    ldr x9, [x0, #CS_N]
    str x9, [x20, #BN_PN]
    ldr w10, [x23, #CL_IDX]
    str x10, [x20, #BN_PIDX]
    cmp x10, x9
    b.hi 90f
    // --- balance_quick: appended past the right-most leaf's end
    ldr x11, [x19, #BW_APPEND]
    str xzr, [x19, #BW_APPEND]
    cbz x11, 10f
    ldr x11, [x20, #BN_TYPE]
    cmp x11, #BTP_LEAF_TABLE
    b.ne 10f
    cmp x10, x9
    b.ne 10f
    ldr x21, [x20, #BN_CS]
    ldr x11, [x21, #CS_N]
    cmp x11, #2
    b.lo 10f
    mov x0, x19
    mov x1, x20
    bl bw_quick
    b 9f
10: // --- the siblings: up to 3 around ours
    ldr x9, [x20, #BN_PN]
    add x9, x9, #1                  // children
    mov x11, #3
    cmp x9, x11
    csel x11, x9, x11, lo
    str x11, [x20, #BN_NOLD]
    ldr x10, [x20, #BN_PIDX]
    subs x12, x10, #1
    csel x12, xzr, x12, lo
    sub x13, x9, x11                // first <= children - nOld
    cmp x12, x13
    csel x12, x13, x12, hi
    str x12, [x20, #BN_FIRST]
    mov x24, #0                     // k
11: ldr x9, [x20, #BN_NOLD]
    cmp x24, x9
    b.hs 14f
    ldr x10, [x20, #BN_FIRST]
    add x25, x10, x24               // child index
    ldr x21, [x20, #BN_PCS]
    ldr x9, [x20, #BN_PN]
    cmp x25, x9
    b.hs 12f
    add x9, x21, #CS_ARR
    lsl x10, x25, #4
    ldr x9, [x9, x10]
    BE32 w26, x9, #0
    b 13f
12: ldr x26, [x21, #CS_RIGHT]
13: add x9, x20, #BN_OLD
    str x26, [x9, x24, lsl #3]
    ldr x9, [x20, #BN_PIDX]
    ldr x0, [x20, #BN_CS]
    cmp x25, x9
    b.eq 131f
    mov x0, x19
    mov x1, x26
    mov x2, #0
    bl bw_load
    cbnz x1, 91f
    ldr x9, [x0, #CS_TYPE]
    ldr x10, [x20, #BN_TYPE]
    cmp x9, x10
    b.ne 90f
131: add x9, x20, #BN_SIB
    str x0, [x9, x24, lsl #3]
    add x24, x24, #1
    b 11b
14: mov x0, x19
    mov x1, x20
    bl bw_gather
    cbnz x0, 9f
    ldr x9, [x20, #BN_G]
    ldr x9, [x9, #CS_N]
    cbnz x9, 20f
    // --- nothing left (only below a page-1 root with no cell)
    ldr x9, [x20, #BN_NOLD]
    cmp x9, #1
    b.ne 90f
    ldr x0, [x19, #BW_PAGER]
    ldr x1, [x20, #BN_OLD]
    bl _pager_free_page
    cbnz x0, 9f
    ldr x9, [x20, #BN_TYPE]
    tst x9, #8
    b.eq 15f
    ldr x9, [x20, #BN_L]            // a leaf: the root becomes an empty leaf
    cmp x9, #1
    b.ne 90f
    mov x0, x19
    mov x1, #0
    ldr x2, [x20, #BN_TYPE]
    bl bw_cs_new
    cbz x0, 92f
    mov x2, x0
    b 16f
15: ldr x2, [x20, #BN_PCS]          // interior: its child replaces it
    ldr x9, [x20, #BN_R]
    str x9, [x2, #CS_RIGHT]
16: mov x0, x19
    ldr x1, [x20, #BN_L]
    sub x1, x1, #1
    bl bw_balance
    b 9f
20: mov x0, x19
    mov x1, x20
    bl bw_distribute
    cbnz x0, 9f
    mov x0, x19
    mov x1, x20
    bl bw_write_pages
    cbnz x0, 9f
    mov x0, x19
    mov x1, x20
    bl bw_parent_list
    cbnz x1, 91f
    mov x2, x0
    mov x0, x19
    ldr x1, [x20, #BN_L]
    sub x1, x1, #1
    bl bw_balance
9:  add sp, sp, #BN_SIZE
    LEAVE
90: mov x0, #SQ_CORRUPT
    b 9b
91: mov x0, x1
    b 9b
92: mov x0, #SQ_NOMEM
    b 9b

// err bw_quick(ctx, fr) — balance_quick: the leaf keeps its old cells, a
// new page right of it holds the appended one
bw_quick:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x20, #BN_CS]
    ldr x22, [x21, #CS_N]
    ldr x11, [x19, #BW_CUR]
    ldr x10, [x20, #BN_L]
    LEVEL x9, x11, x10
    ldr w23, [x9, #CL_PGNO]         // our page
    ldr x0, [x19, #BW_PAGER]
    bl _pager_alloc_page
    cbnz x2, 92f
    mov x24, x0                     // the new page
    mov x0, x19
    mov x1, x24
    mov x2, #BTP_LEAF_TABLE
    add x3, x21, #CS_ARR
    sub x9, x22, #1
    add x3, x3, x9, lsl #4
    mov x4, #1
    mov x5, #0
    bl bw_compose
    cbnz x0, 9f
    mov x0, x19
    mov x1, x23
    mov x2, #BTP_LEAF_TABLE
    add x3, x21, #CS_ARR
    sub x4, x22, #1
    mov x5, #0
    bl bw_compose
    cbnz x0, 9f
    add x9, x21, #CS_ARR            // divider: our page, its largest rowid
    sub x10, x22, #2
    lsl x10, x10, #4
    ldr x0, [x9, x10]
    bl rowid13
    mov x25, x0
    mov x0, x19
    mov x1, #16
    bl bw_alloc
    cbz x0, 93f
    mov x26, x0
    PUT32 w23, x26, #0
    add x0, x26, #4
    mov x1, x25
    bl _sq_put_varint
    add x27, x0, #4
    ldr x28, [x20, #BN_PCS]         // parent: + divider, right = new page
    ldr x9, [x28, #CS_N]
    add x1, x9, #1
    mov x0, x19
    ldr x2, [x28, #CS_TYPE]
    bl bw_cs_new
    cbz x0, 93f
    mov x21, x0
    ldr x9, [x28, #CS_N]
    str x9, [x21, #CS_N]
    add x0, x21, #CS_ARR
    add x1, x28, #CS_ARR
    lsl x2, x9, #4
    bl _sq_copy
    mov x0, x21
    mov x1, x26
    mov x2, x27
    bl cs_append
    str x24, [x21, #CS_RIGHT]
    mov x0, x19
    ldr x1, [x20, #BN_L]
    sub x1, x1, #1
    mov x2, x21
    bl bw_balance
9:  LEAVE
92: mov x0, x2
    LEAVE
93: mov x0, #SQ_NOMEM
    LEAVE

// err bw_gather(ctx, fr) — G: every sibling's cells in order, with the
// dividers between them (index leaves: the divider itself; interior pages:
// the divider with the left sibling's right child; table leaves: none)
bw_gather:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x20, #BN_NOLD]
    mov x22, x21                    // capacity: cells + dividers
    mov x23, #0
1:  cmp x23, x21
    b.hs 2f
    add x9, x20, #BN_SIB
    ldr x9, [x9, x23, lsl #3]
    ldr x9, [x9, #CS_N]
    add x22, x22, x9
    add x23, x23, #1
    b 1b
2:  mov x0, x19
    mov x1, x22
    ldr x2, [x20, #BN_TYPE]
    bl bw_cs_new
    cbz x0, 92f
    mov x24, x0
    str x24, [x20, #BN_G]
    mov x23, #0                     // sibling
3:  cmp x23, x21
    b.hs 8f
    add x9, x20, #BN_SIB
    ldr x25, [x9, x23, lsl #3]
    ldr x9, [x24, #CS_N]            // its cells
    add x0, x24, #CS_ARR
    add x0, x0, x9, lsl #4
    add x1, x25, #CS_ARR
    ldr x2, [x25, #CS_N]
    add x9, x9, x2
    str x9, [x24, #CS_N]
    lsl x2, x2, #4
    bl _sq_copy
    sub x9, x21, #1
    cmp x23, x9
    b.hs 7f
    ldr x9, [x20, #BN_FIRST]        // the divider after it
    add x9, x9, x23
    ldr x10, [x20, #BN_PCS]
    add x10, x10, #CS_ARR
    add x10, x10, x9, lsl #4
    ldp x26, x27, [x10]             // ptr, len
    ldr x9, [x20, #BN_TYPE]
    cmp x9, #BTP_LEAF_TABLE
    b.eq 7f
    cmp x9, #BTP_LEAF_INDEX
    b.ne 4f
    mov x0, x24
    add x1, x26, #4
    sub x2, x27, #4
    bl cs_append
    b 7f
4:  mov x0, x19
    mov x1, x27
    bl bw_alloc
    cbz x0, 92f
    mov x28, x0
    ldr x9, [x25, #CS_RIGHT]
    PUT32 w9, x28, #0
    add x0, x28, #4
    add x1, x26, #4
    sub x2, x27, #4
    bl _sq_copy
    mov x0, x24
    mov x1, x28
    mov x2, x27
    bl cs_append
7:  add x23, x23, #1
    b 3b
8:  ldr x9, [x25, #CS_RIGHT]        // the last sibling's right child
    str x9, [x20, #BN_R]
    mov x0, #SQ_OK
    LEAVE
92: mov x0, #SQ_NOMEM
    LEAVE

// err bw_distribute(ctx, fr) — G into the fewest pages that fit, evened out
bw_distribute:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x20, #BN_G]
    ldr x22, [x21, #CS_N]           // m
    ldr x9, [x20, #BN_TYPE]
    cmp x9, #BTP_LEAF_TABLE
    cset x10, ne
    str x10, [x20, #BN_SEP]
    mov x0, x9
    bl hdrsize
    ldr x9, [x19, #BW_U]
    sub x9, x9, x0
    str x9, [x20, #BN_CAPB]
    add x23, x22, #2                // arrays of m + 2
    lsl x23, x23, #3
    mov x0, x19
    lsl x1, x23, #2
    bl bw_alloc
    cbz x0, 92f
    str x0, [x20, #BN_START]
    add x0, x0, x23
    str x0, [x20, #BN_END]
    add x0, x0, x23
    str x0, [x20, #BN_LOAD]
    add x0, x0, x23
    str x0, [x20, #BN_NEWP]
    ldr x24, [x20, #BN_START]
    ldr x25, [x20, #BN_END]
    ldr x26, [x20, #BN_LOAD]
    add x21, x21, #CS_ARR           // G's entries
    mov x27, #0                     // i
    mov x28, #0                     // k
1:  cmp x27, x22                    // greedy: fill each page
    b.hs 6f
    mov x10, x27                    // start
    mov x11, #0                     // load
    ldr x12, [x20, #BN_CAPB]
2:  cmp x27, x22
    b.hs 3f
    add x9, x21, x27, lsl #4
    ldr x0, [x9, #8]
    bl cell_cost
    add x13, x11, x0
    cmp x13, x12
    b.hi 3f
    mov x11, x13
    add x27, x27, #1
    b 2b
3:  cmp x27, x10
    b.eq 90f                        // a cell larger than a page
    str x10, [x24, x28, lsl #3]
    str x27, [x25, x28, lsl #3]
    str x11, [x26, x28, lsl #3]
    add x28, x28, #1
    ldr x9, [x20, #BN_SEP]
    cbz x9, 1b
    cmp x27, x22
    b.hs 1b
    sub x9, x22, #1
    cmp x27, x9
    b.eq 4f
    add x27, x27, #1                // the separator
    b 1b
4:  // the separator would be the last cell: the previous page gives its
    // last cell as separator, this cell becomes a page of its own
    sub x13, x28, #1
    ldr x10, [x24, x13, lsl #3]
    ldr x11, [x25, x13, lsl #3]
    sub x9, x11, x10
    cmp x9, #2
    b.lo 90f
    sub x11, x11, #1
    str x11, [x25, x13, lsl #3]
    add x9, x21, x11, lsl #4
    ldr x0, [x9, #8]
    bl cell_cost
    ldr x12, [x26, x13, lsl #3]
    sub x12, x12, x0
    str x12, [x26, x13, lsl #3]
    str x27, [x24, x28, lsl #3]
    str x22, [x25, x28, lsl #3]
    add x9, x21, x27, lsl #4
    ldr x0, [x9, #8]
    bl cell_cost
    str x0, [x26, x28, lsl #3]
    add x28, x28, #1
    mov x27, x22
6:  str x28, [x20, #BN_K]
    // even out, right to left: move cells right while that evens the loads
    sub x27, x28, #1                // j
7:  cmp x27, #1
    b.lt 8f
    sub x23, x27, #1                // a = j - 1
71: ldr x10, [x24, x23, lsl #3]
    ldr x11, [x25, x23, lsl #3]
    sub x9, x11, x10
    cmp x9, #1
    b.ls 79f
    sub x12, x11, #1                // left's last cell
    add x9, x21, x12, lsl #4
    ldr x0, [x9, #8]
    bl cell_cost
    mov x13, x0                     // its cost
    ldr x9, [x20, #BN_SEP]
    mov x14, x13                    // cost moving right
    cbz x9, 72f
    ldr x11, [x25, x23, lsl #3]
    add x9, x21, x11, lsl #4
    ldr x0, [x9, #8]
    bl cell_cost
    mov x14, x0
72: ldr x9, [x26, x27, lsl #3]
    add x9, x9, x14                 // new right load
    ldr x10, [x26, x23, lsl #3]
    sub x10, x10, x13               // new left load
    ldr x11, [x20, #BN_CAPB]
    cmp x9, x11
    b.hi 79f
    cmp x9, x10
    b.hi 79f
    str x9, [x26, x27, lsl #3]
    str x10, [x26, x23, lsl #3]
    ldr x11, [x25, x23, lsl #3]
    sub x11, x11, #1
    str x11, [x25, x23, lsl #3]
    ldr x11, [x24, x27, lsl #3]
    sub x11, x11, #1
    str x11, [x24, x27, lsl #3]
    b 71b
79: sub x27, x27, #1
    b 7b
8:  mov x0, #SQ_OK
    LEAVE
90: mov x0, #SQ_CORRUPT
    LEAVE
92: mov x0, #SQ_NOMEM
    LEAVE

// err bw_write_pages(ctx, fr) — page numbers (old ones reused, extra ones
// allocated or freed), then every new page composed
bw_write_pages:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x20, #BN_K]
    ldr x22, [x20, #BN_NOLD]
    ldr x23, [x20, #BN_NEWP]
    mov x24, #0
1:  cmp x24, x21
    b.hs 3f
    cmp x24, x22
    b.hs 2f
    add x9, x20, #BN_OLD
    ldr x9, [x9, x24, lsl #3]
    str x9, [x23, x24, lsl #3]
    add x24, x24, #1
    b 1b
2:  ldr x0, [x19, #BW_PAGER]
    bl _pager_alloc_page
    cbnz x2, 92f
    str x0, [x23, x24, lsl #3]
    add x24, x24, #1
    b 1b
3:  cmp x24, x22                    // fewer pages than before: free the rest
    b.hs 4f
    ldr x0, [x19, #BW_PAGER]
    add x9, x20, #BN_OLD
    ldr x1, [x9, x24, lsl #3]
    bl _pager_free_page
    cbnz x0, 9f
    add x24, x24, #1
    b 3b
4:  mov x24, #0
    ldr x25, [x20, #BN_G]
    add x25, x25, #CS_ARR
5:  cmp x24, x21
    b.hs 8f
    ldr x26, [x20, #BN_START]
    ldr x26, [x26, x24, lsl #3]
    ldr x27, [x20, #BN_END]
    ldr x27, [x27, x24, lsl #3]
    mov x5, #0                      // right child
    ldr x9, [x20, #BN_TYPE]
    tst x9, #8
    b.ne 6f
    ldr x5, [x20, #BN_R]
    sub x9, x21, #1
    cmp x24, x9
    b.hs 6f
    lsl x9, x27, #4                 // the separator's child
    ldr x9, [x25, x9]
    BE32 w5, x9, #0
6:  mov x0, x19
    ldr x1, [x23, x24, lsl #3]
    ldr x2, [x20, #BN_TYPE]
    add x3, x25, x26, lsl #4
    sub x4, x27, x26
    bl bw_compose
    cbnz x0, 9f
    add x24, x24, #1
    b 5b
8:  mov x0, #SQ_OK
9:  LEAVE
92: mov x0, x2
    LEAVE

// (cs, err) bw_parent_list(ctx, fr) — the parent's new cells: the window's
// old dividers replaced by the new ones, the pointer past the window
// pointing at the last new page
bw_parent_list:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x20, #BN_PCS]
    ldr x22, [x20, #BN_K]
    ldr x9, [x21, #CS_N]
    add x1, x9, x22
    mov x0, x19
    ldr x2, [x21, #CS_TYPE]
    bl bw_cs_new
    cbz x0, 92f
    mov x23, x0                     // NP
    ldr x9, [x21, #CS_RIGHT]
    str x9, [x23, #CS_RIGHT]
    ldr x9, [x20, #BN_FIRST]        // cells before the window
    str x9, [x23, #CS_N]
    add x0, x23, #CS_ARR
    add x1, x21, #CS_ARR
    lsl x2, x9, #4
    bl _sq_copy
    mov x24, #0                     // j
    ldr x25, [x20, #BN_G]
    add x25, x25, #CS_ARR
1:  sub x9, x22, #1
    cmp x24, x9
    b.hs 6f
    ldr x9, [x20, #BN_NEWP]
    ldr x26, [x9, x24, lsl #3]      // left page
    ldr x9, [x20, #BN_END]
    ldr x27, [x9, x24, lsl #3]      // separator index / one past the page
    ldr x9, [x20, #BN_TYPE]
    cmp x9, #BTP_LEAF_TABLE
    b.ne 2f
    sub x9, x27, #1                 // table leaf: the left page's last rowid
    lsl x9, x9, #4
    ldr x0, [x25, x9]
    bl rowid13
    mov x27, x0
    mov x0, x19
    mov x1, #16
    bl bw_alloc
    cbz x0, 92f
    mov x28, x0
    PUT32 w26, x28, #0
    add x0, x28, #4
    mov x1, x27
    bl _sq_put_varint
    add x2, x0, #4
    mov x0, x23
    mov x1, x28
    bl cs_append
    b 5f
2:  lsl x9, x27, #4                 // the separator cell
    add x9, x25, x9
    ldp x27, x28, [x9]              // ptr, len
    ldr x9, [x20, #BN_TYPE]
    cmp x9, #BTP_LEAF_INDEX
    b.ne 3f
    mov x0, x19                     // leaf index: child pointer in front
    add x1, x28, #4
    bl bw_alloc
    cbz x0, 92f
    stp x0, x28, [sp, #-16]!
    PUT32 w26, x0, #0
    add x0, x0, #4
    mov x1, x27
    mov x2, x28
    bl _sq_copy
    ldp x1, x2, [sp], #16
    add x2, x2, #4
    mov x0, x23
    bl cs_append
    b 5f
3:  mov x0, x19                     // interior: child pointer replaced
    mov x1, x28
    bl bw_alloc
    cbz x0, 92f
    stp x0, x28, [sp, #-16]!
    PUT32 w26, x0, #0
    add x0, x0, #4
    add x1, x27, #4
    sub x2, x28, #4
    bl _sq_copy
    ldp x1, x2, [sp], #16
    mov x0, x23
    bl cs_append
5:  add x24, x24, #1
    b 1b
6:  ldr x9, [x20, #BN_NEWP]         // after the window
    sub x10, x22, #1
    ldr x26, [x9, x10, lsl #3]      // the last new page
    ldr x9, [x20, #BN_FIRST]
    ldr x10, [x20, #BN_NOLD]
    add x9, x9, x10
    sub x24, x9, #1                 // index of the window's last child
    ldr x10, [x21, #CS_N]
    cmp x24, x10
    b.lo 7f
    str x26, [x23, #CS_RIGHT]
    b 8f
7:  add x9, x21, #CS_ARR            // its cell now points at the last new page
    add x9, x9, x24, lsl #4
    ldr x9, [x9]
    PUT32 w26, x9, #0
71: ldr x10, [x21, #CS_N]
    cmp x24, x10
    b.hs 8f
    add x9, x21, #CS_ARR
    add x9, x9, x24, lsl #4
    ldp x1, x2, [x9]
    mov x0, x23
    bl cs_append
    add x24, x24, #1
    b 71b
8:  mov x0, x23
    mov x1, #SQ_OK
    LEAVE
92: mov x0, #0
    mov x1, #SQ_NOMEM
    LEAVE

// ---------------------------------------------------------------------------
//  descent and comparison
// ---------------------------------------------------------------------------

// (ptr, len, err) bw_payload(ctx, type, cell, avail) — a cell's whole
// payload: in place, or assembled into BW_PBUF when it overflows
bw_payload:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    add x22, x2, x3                 // end of what is readable
    cmp x20, #BTP_INTERIOR_INDEX
    b.ne 1f
    add x21, x21, #4
1:  mov x0, x21
    subs x1, x22, x21
    b.ls 90f
    bl _sq_varint
    cbz x1, 90f
    add x21, x21, x1
    mov x23, x0                     // P
    lsr x9, x23, #31
    cbnz x9, 90f
    cmp x20, #BTP_LEAF_TABLE
    b.ne 2f
    mov x0, x21
    subs x1, x22, x21
    b.ls 90f
    bl _sq_varint
    cbz x1, 90f
    add x21, x21, x1
2:  ldr x0, [x19, #BW_U]
    mov x1, x20
    mov x2, x23
    bl bw_local
    mov x24, x0                     // local
    add x9, x21, x24
    cmp x9, x22
    b.hi 90f
    cmp x24, x23
    b.lo 3f
    mov x0, x21
    mov x1, x23
    mov x2, #SQ_OK
    LEAVE
3:  add x9, x9, #4
    cmp x9, x22
    b.hi 90f
    BE32 w25, x21, x24              // first overflow page
    ldr x9, [x19, #BW_PBCAP]
    cmp x9, x23
    b.hs 4f
    ldr x0, [x19, #BW_PBUF]
    bl _heap_free
    str xzr, [x19, #BW_PBUF]
    str xzr, [x19, #BW_PBCAP]
    mov x0, x23
    bl _heap_alloc
    cbz x0, 91f
    str x0, [x19, #BW_PBUF]
    str x23, [x19, #BW_PBCAP]
4:  ldr x0, [x19, #BW_PBUF]
    mov x1, x21
    mov x2, x24
    bl _sq_copy
    mov x26, x0                     // write position
    sub x27, x23, x24               // remaining
    ldr x28, [x19, #BW_PAGER]
5:  cbz x27, 8f
    cmp x25, #2
    b.lo 90f
    ldr x9, [x28, #PG_NPAGES]
    cmp x25, x9
    b.hi 90f
    mov x0, x28
    mov x1, x25
    bl _pager_get
    cbnz x1, 92f
    BE32 w25, x0, #0
    add x1, x0, #4
    ldr x9, [x19, #BW_U]
    sub x9, x9, #4
    cmp x27, x9
    csel x2, x27, x9, lo
    sub x27, x27, x2
    mov x0, x26
    bl _sq_copy
    mov x26, x0
    b 5b
8:  ldr x0, [x19, #BW_PBUF]
    mov x1, x23
    mov x2, #SQ_OK
    LEAVE
90: mov x2, #SQ_CORRUPT
    b 99f
91: mov x2, #SQ_NOMEM
    b 99f
92: mov x2, x1
99: mov x0, #0
    mov x1, #0
    LEAVE

// (c, err) bw_cmp(ctx, level*) — the level's current cell against the key:
// -1 / 0 / 1 (table: rowid vs BW_ROWID; index: record vs BW_KEY)
bw_cmp:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x0, [x19, #BW_PAGER]
    ldr w1, [x20, #CL_PGNO]
    bl _pager_get
    cbnz x1, 91f
    mov x21, x0
    ldr x9, [x19, #BW_KIND]
    cmp x9, #BT_TABLE
    b.ne 2f
    mov x1, x20
    ldr x2, [x19, #BW_U]
    bl _btc_cell_rowid
    cbnz x1, 91f
    ldr x9, [x19, #BW_ROWID]
    cmp x0, x9
    cset x0, gt
    csinv x0, x0, xzr, ge
    mov x1, #SQ_OK
    LEAVE
2:  mov x1, x20
    ldr x2, [x19, #BW_U]
    bl _btc_cell_off
    cbnz x1, 91f
    ldr x9, [x19, #BW_U]
    sub x3, x9, x0
    add x2, x21, x0
    ldr w1, [x20, #CL_TYPE]
    mov x0, x19
    bl bw_payload
    cbnz x2, 92f
    ldr x2, [x19, #BW_KEY]
    ldr x3, [x19, #BW_NKEY]
    ldr x4, [x19, #BW_KI]
    bl _rec_compare
    LEAVE
91: mov x0, #0
    LEAVE
92: mov x0, #0
    mov x1, x2
    LEAVE

// (err, exact) bw_descend(ctx) — from the root to where the key goes: a
// leaf with CL_IDX = the first entry >= the key, or (index trees) the
// level holding an equal entry. exact = an equal entry is there.
bw_descend:
    ENTER
    mov x19, x0
    ldr x20, [x19, #BW_CUR]
    mov x0, x20
    bl _btc_root
    cbnz x0, 9f
    ldr x9, [x20, #CUR_KIND]
    ldr x10, [x19, #BW_KIND]
    cmp x9, x10
    b.ne 93f
1:  TOP x21, x20
    mov x22, #0                     // lo
    ldr w23, [x21, #CL_N]           // hi
    ldr w26, [x21, #CL_N]
2:  cmp x22, x23
    b.hs 4f
    add x24, x22, x23
    lsr x24, x24, #1
    str w24, [x21, #CL_IDX]
    mov x0, x19
    mov x1, x21
    bl bw_cmp
    cbnz x1, 91f
    cmp x0, #0
    b.ge 3f
    add x22, x24, #1
    b 2b
3:  mov x23, x24
    b 2b
4:  str w22, [x21, #CL_IDX]
    mov x25, #0                     // exact
    cmp x22, x26
    b.hs 5f
    mov x0, x19
    mov x1, x21
    bl bw_cmp
    cbnz x1, 91f
    cmp x0, #0
    cset x25, eq
5:  ldr w9, [x21, #CL_TYPE]
    tst x9, #8
    b.ne 8f                         // a leaf
    ldr x10, [x19, #BW_KIND]
    cmp x10, #BT_INDEX
    b.ne 6f
    cbnz x25, 8f                    // index: equal entry on this interior page
6:  mov x0, x20
    bl _btc_child
    cbnz x1, 91f
    mov x1, x0
    mov x0, x20
    bl _btc_push
    cbnz x0, 9f
    b 1b
8:  mov x0, #SQ_OK
    mov x1, x25
    LEAVE
91: mov x0, x1
9:  mov x1, #0
    LEAVE
93: mov x0, #SQ_MISUSE
    b 9b

// ---------------------------------------------------------------------------
//  public: insert / delete
// ---------------------------------------------------------------------------

// err _bt_insert(cur, rowid, data, len) — table b-tree; replaces an
// existing rowid; afterwards the cursor is on the new entry
FN _bt_insert
    ENTER
    sub sp, sp, #BW_SIZE
    mov x19, sp
    mov x20, x0
    mov x21, x1
    mov x22, x2
    mov x23, x3
    mov x0, x19
    mov x1, x20
    bl bw_init
    ldr x9, [x19, #BW_PAGER]
    ldr x9, [x9, #PG_TXN]
    cbz x9, 93f
    mov x9, #BT_TABLE
    str x9, [x19, #BW_KIND]
    str x21, [x19, #BW_ROWID]
    mov x0, x19
    bl bw_descend
    cbnz x0, 90f
    mov x24, x1                     // exact
    mov x0, x19
    mov x1, #BTP_LEAF_TABLE
    mov x2, x21
    mov x3, x22
    mov x4, x23
    bl bw_make_cell
    cbnz x2, 92f
    mov x22, x0
    mov x23, x1
    TOP x25, x20
    mov x0, x19
    ldr w1, [x25, #CL_PGNO]
    mov x2, #1
    bl bw_load
    cbnz x1, 91f
    mov x26, x0
    ldr w27, [x25, #CL_IDX]
    cbz x24, 1f
    add x9, x26, #CS_ARR            // replace: the old cell's chain goes
    add x9, x9, x27, lsl #4
    ldr x2, [x9]
    mov x0, x19
    mov x1, #BTP_LEAF_TABLE
    bl bw_free_cell_ovfl
    cbnz x0, 90f
    add x9, x26, #CS_ARR
    add x9, x9, x27, lsl #4
    stp x22, x23, [x9]
    b 2f
1:  ldr x9, [x26, #CS_N]
    cmp x27, x9
    cset x9, eq
    str x9, [x19, #BW_APPEND]
    mov x0, x26
    mov x1, x27
    mov x2, x22
    mov x3, x23
    bl cs_insert
2:  mov x0, x19
    ldr x1, [x20, #CUR_DEPTH]
    mov x2, x26
    bl bw_balance
    cbnz x0, 90f
    mov x0, x19
    bl bw_done
    mov x0, x20
    mov x1, x21
    bl _bt_seek_rowid
    b 99f
91: mov x0, x1
    b 90f
92: mov x0, x2
    b 90f
93: mov x0, #SQ_MISUSE
90: mov x21, x0
    mov x0, x19
    bl bw_done
    str xzr, [x20, #CUR_STATE]
    mov x0, x21
99: add sp, sp, #BW_SIZE
    LEAVE

// (slots, n, err) bw_key_slots(ctx, rec, len) — a record decoded into pool
// slots (pointing into rec)
bw_key_slots:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x0, x20
    mov x1, x21
    mov x2, #0
    mov x3, #0
    mov x4, #0
    bl _rec_decode                  // count the fields
    cbnz x1, 91f
    mov x22, x0
    mov x0, x19
    mov x9, #SLOT_SIZE
    mul x1, x22, x9
    add x1, x1, #SLOT_SIZE
    bl bw_alloc
    cbz x0, 92f
    mov x23, x0
    mov x0, x20
    mov x1, x21
    mov x2, x23
    mov x3, x22
    mov x4, #0
    bl _rec_decode
    cbnz x1, 91f
    mov x0, x23
    mov x1, x22
    mov x2, #SQ_OK
    LEAVE
91: mov x2, x1
    b 99f
92: mov x2, #SQ_NOMEM
99: mov x0, #0
    mov x1, #0
    LEAVE

// err _bt_insert_index(cur, rec, len, nkey, keyinfo) — index / WITHOUT
// ROWID b-tree; an entry equal on the first nkey fields (0 = all) is
// replaced; afterwards the cursor is on the new entry
FN _bt_insert_index
    ENTER
    sub sp, sp, #BW_SIZE
    mov x19, sp
    mov x20, x0
    mov x21, x1
    mov x22, x2
    mov x23, x3
    mov x24, x4
    mov x0, x19
    mov x1, x20
    bl bw_init
    ldr x9, [x19, #BW_PAGER]
    ldr x9, [x9, #PG_TXN]
    cbz x9, 93f
    mov x9, #BT_INDEX
    str x9, [x19, #BW_KIND]
    str x24, [x19, #BW_KI]
    mov x0, x19
    mov x1, x21
    mov x2, x22
    bl bw_key_slots
    cbnz x2, 92f
    str x0, [x19, #BW_KEY]
    cbz x23, 1f
    cmp x23, x1
    csel x1, x23, x1, lo
1:  str x1, [x19, #BW_NKEY]
    mov x0, x19
    bl bw_descend
    cbnz x0, 90f
    mov x23, x1                     // exact
    mov x0, x19
    mov x1, #BTP_LEAF_INDEX
    mov x2, #0
    mov x3, x21
    mov x4, x22
    bl bw_make_cell
    cbnz x2, 92f
    mov x21, x0                     // cell
    mov x22, x1
    TOP x25, x20
    mov x0, x19
    ldr w1, [x25, #CL_PGNO]
    mov x2, #1
    bl bw_load
    cbnz x1, 91f
    mov x26, x0
    ldr w27, [x25, #CL_IDX]
    cbz x23, 3f
    add x9, x26, #CS_ARR            // replace in place
    add x28, x9, x27, lsl #4
    ldr x2, [x28]
    mov x0, x19
    ldr x1, [x26, #CS_TYPE]
    bl bw_free_cell_ovfl
    cbnz x0, 90f
    ldr x9, [x26, #CS_TYPE]
    tst x9, #8
    b.eq 2f
    stp x21, x22, [x28]
    b 4f
2:  mov x0, x19                     // interior: keep its child pointer
    add x1, x22, #4
    bl bw_alloc
    cbz x0, 94f
    mov x24, x0
    ldr x9, [x28]
    ldr w9, [x9]
    str w9, [x24]
    add x0, x24, #4
    mov x1, x21
    mov x2, x22
    bl _sq_copy
    add x22, x22, #4
    stp x24, x22, [x28]
    b 4f
3:  mov x0, x26
    mov x1, x27
    mov x2, x21
    mov x3, x22
    bl cs_insert
4:  mov x0, x19
    ldr x1, [x20, #CUR_DEPTH]
    mov x2, x26
    bl bw_balance
    cbnz x0, 90f
    mov x0, x20                     // reposition (the key slots are in the pool)
    ldr x1, [x19, #BW_KEY]
    ldr x2, [x19, #BW_NKEY]
    ldr x3, [x19, #BW_KI]
    bl _bt_seek_index
    mov x21, x0
    mov x0, x19
    bl bw_done
    mov x0, x21
    b 99f
91: mov x0, x1
    b 90f
92: mov x0, x2
    b 90f
93: mov x0, #SQ_MISUSE
    b 90f
94: mov x0, #SQ_NOMEM
90: mov x21, x0
    mov x0, x19
    bl bw_done
    str xzr, [x20, #CUR_STATE]
    mov x0, x21
99: add sp, sp, #BW_SIZE
    LEAVE

// err _bt_delete(cur, keyinfo) — the entry the cursor is on; afterwards
// the cursor is on the following entry (CUR_STATE 1) or at eof (0)
FN _bt_delete
    ENTER
    sub sp, sp, #(BW_SIZE + 32)
    mov x19, sp
    mov x20, x0
    mov x28, x1
    mov x0, x19
    mov x1, x20
    bl bw_init
    str x28, [x19, #BW_KI]
    ldr x9, [x19, #BW_PAGER]
    ldr x9, [x9, #PG_TXN]
    cbz x9, 93f
    ldr x9, [x20, #CUR_STATE]
    cbz x9, 93f
    ldr x9, [x20, #CUR_KIND]
    str x9, [x19, #BW_KIND]
    TOP x21, x20
    ldr w22, [x21, #CL_IDX]
    mov x0, x19
    ldr w1, [x21, #CL_PGNO]
    mov x2, #0
    bl bw_load
    cbnz x1, 91f
    mov x23, x0                     // the page's cells
    add x9, x23, #CS_ARR
    add x24, x9, x22, lsl #4        // the entry
    ldr x9, [x19, #BW_KIND]
    cmp x9, #BT_TABLE
    b.ne 20f
    // --- table: drop the cell, balance, seek the rowid again
    ldr x9, [x20, #CUR_ROWID]
    str x9, [x19, #BW_ROWID]
    mov x0, x19
    mov x1, #BTP_LEAF_TABLE
    ldr x2, [x24]
    bl bw_free_cell_ovfl
    cbnz x0, 90f
    mov x0, x23
    mov x1, x22
    bl cs_remove
    mov x0, x19
    ldr x1, [x20, #CUR_DEPTH]
    mov x2, x23
    bl bw_balance
    cbnz x0, 90f
    mov x0, x19
    bl bw_done
    mov x0, x20
    ldr x1, [x19, #BW_ROWID]
    bl _bt_seek_rowid
    b 99f
20: // --- index: keep a copy of the key (to find the place again)
    mov x0, x19
    ldr x1, [x23, #CS_TYPE]
    ldr x2, [x24]
    ldr x3, [x24, #8]
    bl bw_payload
    cbnz x2, 92f
    mov x25, x0
    mov x26, x1
    mov x0, x19
    mov x1, x26
    bl bw_alloc
    cbz x0, 94f
    mov x27, x0
    mov x1, x25
    mov x2, x26
    bl _sq_copy
    mov x0, x19
    mov x1, x27
    mov x2, x26
    bl bw_key_slots
    cbnz x2, 92f
    str x0, [x19, #BW_KEY]
    str x1, [x19, #BW_NKEY]
    ldr x9, [x23, #CS_TYPE]
    tst x9, #8
    b.eq 30f
    mov x0, x19                     // a leaf entry: as for tables
    mov x1, x9
    ldr x2, [x24]
    bl bw_free_cell_ovfl
    cbnz x0, 90f
    mov x0, x23
    mov x1, x22
    bl cs_remove
    mov x0, x19
    ldr x1, [x20, #CUR_DEPTH]
    mov x2, x23
    bl bw_balance
    cbnz x0, 90f
    b 50f
30: // an interior entry: its predecessor (the largest entry of its left
    // subtree, on a leaf) takes its place. The chain is freed at the end:
    // the entry is still compared with while the leaf is balanced.
    ldr x0, [x19, #BW_U]
    mov x1, #BTP_INTERIOR_INDEX
    ldr x2, [x24]
    bl bw_ovfl_info
    stp x0, x1, [sp, #BW_SIZE]      // its chain
    mov x0, x20                     // down the left child, then right-most
    bl _btc_child
    cbnz x1, 91f
    mov x1, x0
    mov x0, x20
    bl _btc_push
    cbnz x0, 90f
31: TOP x21, x20
    ldr w9, [x21, #CL_TYPE]
    tst x9, #8
    b.ne 32f
    ldr w9, [x21, #CL_N]
    str w9, [x21, #CL_IDX]
    mov x0, x20
    bl _btc_child
    cbnz x1, 91f
    mov x1, x0
    mov x0, x20
    bl _btc_push
    cbnz x0, 90f
    b 31b
32: mov x0, x19
    ldr w1, [x21, #CL_PGNO]
    mov x2, #0
    bl bw_load
    cbnz x1, 91f
    mov x23, x0
    ldr x9, [x23, #CS_N]
    cbz x9, 95f
    sub x9, x9, #1
    str x9, [x23, #CS_N]
    add x10, x23, #CS_ARR
    add x10, x10, x9, lsl #4
    ldp x25, x26, [x10]             // the predecessor cell (pool copy)
    mov x0, x19
    ldr x1, [x20, #CUR_DEPTH]
    mov x2, x23
    bl bw_balance
    cbnz x0, 90f
    mov x0, x19                     // where is the entry now?
    bl bw_descend
    cbnz x0, 90f
    cbz x1, 95f
    TOP x21, x20
    mov x0, x19
    ldr w1, [x21, #CL_PGNO]
    mov x2, #0
    bl bw_load
    cbnz x1, 91f
    mov x23, x0
    ldr w9, [x21, #CL_IDX]
    add x10, x23, #CS_ARR
    add x24, x10, x9, lsl #4
    ldr x9, [x23, #CS_TYPE]
    tst x9, #8
    b.eq 33f
    stp x25, x26, [x24]             // now on a leaf: the cell as it is
    b 34f
33: mov x0, x19                     // interior: its child pointer, then the cell
    add x1, x26, #4
    bl bw_alloc
    cbz x0, 94f
    mov x27, x0
    ldr x9, [x24]
    ldr w9, [x9]
    str w9, [x27]
    add x0, x27, #4
    mov x1, x25
    mov x2, x26
    bl _sq_copy
    add x26, x26, #4
    stp x27, x26, [x24]
34: mov x0, x19
    ldr x1, [x20, #CUR_DEPTH]
    mov x2, x23
    bl bw_balance
    cbnz x0, 90f
    mov x0, x19
    ldp x1, x2, [sp, #BW_SIZE]
    bl bw_free_chain
    cbnz x0, 90f
50: mov x0, x20                     // on the entry after the deleted one
    ldr x1, [x19, #BW_KEY]
    ldr x2, [x19, #BW_NKEY]
    ldr x3, [x19, #BW_KI]
    bl _bt_seek_index
    mov x21, x0
    mov x0, x19
    bl bw_done
    mov x0, x21
    b 99f
91: mov x0, x1
    b 90f
92: mov x0, x2
    b 90f
93: mov x0, #SQ_MISUSE
    b 90f
94: mov x0, #SQ_NOMEM
    b 90f
95: mov x0, #SQ_CORRUPT
90: mov x21, x0
    mov x0, x19
    bl bw_done
    str xzr, [x20, #CUR_STATE]
    mov x0, x21
99: add sp, sp, #(BW_SIZE + 32)
    LEAVE

// (rowid, err) _bt_new_rowid(cur) — max rowid + 1 (1 when empty); at the
// largest rowid, random free ones as SQLite (SQ_FULL after 100 tries)
FN _bt_new_rowid
    ENTER
    sub sp, sp, #16
    mov x19, x0
    bl _bt_last
    cbnz x0, 91f
    mov x20, #1
    cbnz x1, 8f
    ldr x20, [x19, #CUR_ROWID]
    mov x9, #0x7fffffffffffffff
    cmp x20, x9
    b.eq 2f
    add x20, x20, #1
    b 8f
2:  mov x21, #100
3:  cbz x21, 92f
    sub x21, x21, #1
    mov x0, sp
    mov x1, #8
    bl _random_bytes
    ldr x20, [sp]
    and x20, x20, #0x3fffffffffffffff
    add x20, x20, #1
    mov x0, x19
    mov x1, x20
    bl _bt_seek_rowid
    cbnz x0, 91f
    cbnz x2, 3b
8:  mov x0, x20
    mov x1, #SQ_OK
    add sp, sp, #16
    LEAVE
91: mov x1, x0
    mov x0, #0
    add sp, sp, #16
    LEAVE
92: mov x0, #0
    mov x1, #SQ_FULL
    add sp, sp, #16
    LEAVE

// ---------------------------------------------------------------------------
//  public: whole trees
// ---------------------------------------------------------------------------

// (root, err) _bt_create_table(pager, kind) — an empty leaf root
FN _bt_create_table
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x9, [x19, #PG_TXN]
    cbz x9, 93f
    mov x0, x19
    bl _pager_alloc_page
    cbnz x2, 92f
    mov x21, x0
    mov w9, #BTP_LEAF_TABLE
    mov w10, #BTP_LEAF_INDEX
    cmp x20, #BT_TABLE
    csel w9, w9, w10, eq
    strb w9, [x1]
    ldr x9, [x19, #PG_USABLE]
    PUT16 w9, x1, #5
    mov x0, x21
    mov x1, #SQ_OK
    LEAVE
92: mov x0, #0
    mov x1, x2
    LEAVE
93: mov x0, #0
    mov x1, #SQ_MISUSE
    LEAVE

// void bw_release(ctx, pool, pp, pe) — back to a pool mark: chunks
// allocated since are freed
bw_release:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
1:  ldr x0, [x19, #BW_POOL]
    cmp x0, x20
    b.eq 2f
    cbz x0, 2f
    ldr x9, [x0]
    str x9, [x19, #BW_POOL]
    bl _heap_free
    b 1b
2:  str x21, [x19, #BW_PP]
    str x22, [x19, #BW_PE]
    ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// (count, err) bw_free_tree(ctx, pgno, depth, keep) — frees the subtree's
// pages and overflow chains (the page itself too unless keep); count =
// entries (leaf cells + interior index cells). The page's cells are read
// into the pool, its children kept in a heap array, the pool released
// before descending (memory stays O(depth))
bw_free_tree:
    ENTER
    sub sp, sp, #32
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    cmp x21, #BT_MAX_DEPTH
    b.hs 90f
    ldr x9, [x19, #BW_POOL]         // pool mark
    ldr x10, [x19, #BW_PP]
    ldr x11, [x19, #BW_PE]
    stp x9, x10, [sp]
    str x11, [sp, #16]
    mov x0, x19
    mov x1, x20
    mov x2, #0
    bl bw_load                      // the cells (pool), checked
    cbnz x1, 91f
    mov x23, x0
    mov x24, #0                     // count
    ldr x25, [x23, #CS_TYPE]
    cmp x25, #BTP_INTERIOR_TABLE
    b.eq 1f
    ldr x24, [x23, #CS_N]
1:  ldr x9, [x23, #CS_N]            // children: n + 1 page numbers
    add x0, x9, #1
    lsl x0, x0, #2
    bl _heap_alloc
    cbz x0, 92f
    mov x28, x0
    mov x26, #0
2:  ldr x9, [x23, #CS_N]
    cmp x26, x9
    b.hs 5f
    add x9, x23, #CS_ARR
    lsl x10, x26, #4
    ldr x27, [x9, x10]              // cell
    cmp x25, #BTP_INTERIOR_TABLE
    b.eq 3f
    mov x0, x19                     // its overflow chain
    mov x1, x25
    mov x2, x27
    bl bw_free_cell_ovfl
    cbnz x0, 89f
3:  ldr w9, [x27]                   // its child (interior)
    str w9, [x28, x26, lsl #2]
    add x26, x26, #1
    b 2b
5:  ldr x9, [x23, #CS_RIGHT]
    rev w9, w9
    str w9, [x28, x26, lsl #2]
    ldr x27, [x23, #CS_N]
    mov x0, x19
    ldp x1, x2, [sp]
    ldr x3, [sp, #16]
    bl bw_release
    tst x25, #8
    b.ne 6f
    mov x26, #0
51: cmp x26, x27
    b.hi 6f
    mov x0, x19
    ldr w1, [x28, x26, lsl #2]
    rev w1, w1
    add x2, x21, #1
    mov x3, #0
    bl bw_free_tree
    cbnz x1, 88f
    add x24, x24, x0
    add x26, x26, #1
    b 51b
6:  mov x0, x28
    bl _heap_free
    cbnz x22, 8f
    ldr x0, [x19, #BW_PAGER]
    mov x1, x20
    bl _pager_free_page
    cbnz x0, 9f
8:  mov x0, x24
    mov x1, #SQ_OK
    add sp, sp, #32
    LEAVE
88: mov x0, x1
89: mov x26, x0
    mov x0, x28
    bl _heap_free
    mov x0, x26
    b 9f
92: mov x0, #SQ_NOMEM
    b 9f
90: mov x0, #SQ_CORRUPT
9:  mov x1, x0
    mov x0, #0
    add sp, sp, #32
    LEAVE
91: mov x0, #0
    add sp, sp, #32
    LEAVE

// err _bt_drop_table(pager, root) — every page of the tree freed
FN _bt_drop_table
    ENTER
    sub sp, sp, #BW_SIZE
    mov x19, sp
    mov x20, x0
    mov x21, x1
    mov x0, x19
    mov x1, x20
    bl bw_init_pager
    mov x22, #SQ_MISUSE
    ldr x9, [x20, #PG_TXN]
    cbz x9, 9f
    cmp x21, #2
    b.lo 9f
    mov x22, #SQ_CORRUPT
    ldr x9, [x20, #PG_NPAGES]
    cmp x21, x9
    b.hi 9f
    mov x0, x19
    mov x1, x21
    mov x2, #0
    mov x3, #0
    bl bw_free_tree
    mov x22, x1
9:  mov x0, x19
    bl bw_done
    mov x0, x22
    add sp, sp, #BW_SIZE
    LEAVE

// (count, err) _bt_clear_table(pager, root) — every page but the root freed;
// the root becomes an empty leaf of the same kind
FN _bt_clear_table
    ENTER
    sub sp, sp, #BW_SIZE
    mov x19, sp
    mov x20, x0
    mov x21, x1
    mov x0, x19
    mov x1, x20
    bl bw_init_pager
    mov x23, #0
    mov x22, #SQ_MISUSE
    ldr x9, [x20, #PG_TXN]
    cbz x9, 9f
    mov x22, #SQ_CORRUPT
    cbz x21, 9f
    ldr x9, [x20, #PG_NPAGES]
    cmp x21, x9
    b.hi 9f
    mov x0, x20
    mov x1, x21
    bl _pager_get
    mov x22, x1
    cbnz x1, 9f
    cmp x21, #1
    mov x9, #0
    mov x10, #100
    csel x9, x10, x9, eq
    ldrb w24, [x0, x9]
    orr x24, x24, #8                // the leaf of its kind
    mov x0, x19
    mov x1, x21
    mov x2, #0
    mov x3, #1
    bl bw_free_tree
    mov x22, x1
    cbnz x1, 9f
    mov x23, x0
    mov x0, x19
    mov x1, x21
    mov x2, x24
    mov x3, #0
    mov x4, #0
    mov x5, #0
    bl bw_compose
    mov x22, x0
9:  mov x0, x19
    bl bw_done
    mov x0, x23
    mov x1, x22
    add sp, sp, #BW_SIZE
    LEAVE
