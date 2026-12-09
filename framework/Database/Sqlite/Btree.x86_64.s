# ============================================================================
#  SQLite b-tree cursors (x86-64 port of Btree.arm64.s) — read side: table
#  (rowid) and index (record key) b-trees, interior-page descent, overflow
#  chains. Contract: framework/View/ENGINE.md, "SQLite storage"; layouts:
#  sqlite.inc.
#
#    void              _bt_cursor_init(cur, pager, root, kind)
#    (err, eof)        _bt_first(cur)                        rax, rdx
#    (err, eof)        _bt_next(cur)                         rax, rdx
#    (err, eof, exact) _bt_seek_rowid(cur, rowid)            rax, rdx, rcx
#    (err, eof, exact) _bt_seek_index(cur, key, nkey, keyinfo)
#    (ptr, len, err)   _bt_payload(cur)                      rax, rdx, rcx
#    (err, eof)        _bt_last(cur)                         rax, rdx  D4
#
#  Internal exports for BtreeWrite.<arch>.s (same contracts as the local
#  names): _btc_cell_off, _btc_push, _btc_child, _btc_parse, _btc_root,
#  _btc_cell_rowid.
#
#  The cursor keeps page numbers, never page pointers: every step asks the
#  pager again (a cache hit is a hash lookup), so eviction cannot leave it
#  dangling. Every offset read from a page is checked; anything that does
#  not fit is SQ_CORRUPT. Cycles through the cursor's own path, more than
#  BT_MAX_DEPTH levels, a page of the wrong kind or an empty non-root page
#  are corrupt as well (as in SQLite's moveToChild).
# ============================================================================
.include "laravel.inc"
.include "sqlite.inc"

# TOP reg, cur — reg = address of the cursor's current level (reg != cur)
.macro TOP reg, cur
    mov \reg, qword ptr [\cur + CUR_DEPTH]
    shl \reg, 4
    lea \reg, [\reg + \cur + CUR_STACK]
.endm

# EMPTY_DB_EOF cur, label — an empty file (0 pages) still has an empty
# sqlite_schema: a cursor on root 1 is simply at eof (clobbers r11 only)
.macro EMPTY_DB_EOF cur, label
    mov r11, qword ptr [\cur + CUR_PAGER]
    cmp qword ptr [r11 + PG_NPAGES], 0
    jne 1f
    cmp qword ptr [\cur + CUR_ROOT], 1
    je \label
1:
.endm

SECTION_TEXT

# void _bt_cursor_init(cur, pager, root, kind)
FN _bt_cursor_init
    mov qword ptr [rdi + CUR_PAGER], rsi
    mov qword ptr [rdi + CUR_ROOT], rdx
    mov qword ptr [rdi + CUR_KIND], rcx
    mov qword ptr [rdi + CUR_STATE], 0
    mov qword ptr [rdi + CUR_DEPTH], -1
    mov qword ptr [rdi + CUR_POVFL], 0
    ret

# (off, err) bt_cell_off(page, level*, usable) — leaf
#   The offset of the level's current cell (CL_IDX), checked to lie in
#   [cell array end, usable - 4] as SQLite's iCellFirst / iCellLast.
.p2align 4
    .globl _btc_cell_off
_btc_cell_off:
bt_cell_off:
    xor r8d, r8d
    cmp dword ptr [rsi + CL_PGNO], 1
    jne 1f
    mov r8d, 100                            # header offset
1:  mov ecx, dword ptr [rsi + CL_TYPE]
    mov r9d, 8
    cmp ecx, BTP_INTERIOR_INDEX
    je 2f
    cmp ecx, BTP_INTERIOR_TABLE
    jne 3f
2:  mov r9d, 12                             # header size
3:  add r8, r9                              # cell pointer array
    mov ecx, dword ptr [rsi + CL_IDX]
    lea r9, [r8 + rcx * 2]
    movzx eax, word ptr [rdi + r9]
    rol ax, 8                               # cell offset
    mov ecx, dword ptr [rsi + CL_N]
    lea r8, [r8 + rcx * 2]                  # first byte after the array
    cmp rax, r8
    jb 9f
    lea r9, [rdx - 4]
    cmp rax, r9
    ja 9f
    mov edx, SQ_OK
    ret
9:  xor eax, eax
    mov edx, SQ_CORRUPT
    ret

# err cur_push(cur, pgno) — descend into page pgno (a new top level)
#   rbx cur, r12 pgno, r13 new depth, r14 b-tree page header, r15 page type
.p2align 4
    .globl _btc_push
_btc_push:
cur_push:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, qword ptr [rbx + CUR_DEPTH]
    inc r13                                 # new depth
    cmp r13, BT_MAX_DEPTH
    jae 90f
    test r13, r13
    jz 2f
    cmp r12, 1                              # page 1 is never a child
    je 90f
    lea r8, [rbx + CUR_STACK]               # cycle through our own path
    xor ecx, ecx
1:  cmp rcx, r13
    jae 2f
    mov r9, rcx
    shl r9, 4
    mov eax, dword ptr [r8 + r9 + CL_PGNO]
    cmp rax, r12
    je 90f
    inc rcx
    jmp 1b
2:  mov rdi, qword ptr [rbx + CUR_PAGER]
    mov rsi, r12
    call _pager_get
    test rdx, rdx
    jnz 91f
    xor ecx, ecx                            # header offset
    cmp r12, 1
    jne 0f
    mov ecx, 100
0:  lea r14, [rax + rcx]                    # b-tree page header
    movzx r15d, byte ptr [r14]              # page type
    mov r8d, BT_TABLE
    mov r9d, 8                              # header size
    cmp r15d, BTP_LEAF_TABLE
    je 3f
    mov r9d, 12
    cmp r15d, BTP_INTERIOR_TABLE
    je 3f
    mov r8d, BT_INDEX
    cmp r15d, BTP_INTERIOR_INDEX
    je 3f
    mov r9d, 8
    cmp r15d, BTP_LEAF_INDEX
    jne 90f
3:  mov r10, qword ptr [rbx + CUR_KIND]
    test r10, r10
    jnz 4f
    test r13, r13
    jnz 90f
    mov qword ptr [rbx + CUR_KIND], r8      # BT_ANY: the root decides
    mov r10, r8
4:  cmp r10, r8
    jne 90f
    movzx r11d, word ptr [r14 + 3]
    rol r11w, 8                             # cells
    add rcx, r9
    lea rcx, [rcx + r11 * 2]
    mov rdi, qword ptr [rbx + CUR_PAGER]
    cmp rcx, qword ptr [rdi + PG_USABLE]
    ja 90f
    test r13, r13
    jz 5f
    test r11, r11
    jz 90f                                  # an empty page below the root
5:  mov qword ptr [rbx + CUR_DEPTH], r13
    TOP rax, rbx
    mov dword ptr [rax + CL_PGNO], r12d
    mov dword ptr [rax + CL_IDX], 0
    mov dword ptr [rax + CL_N], r11d
    mov dword ptr [rax + CL_TYPE], r15d
    mov eax, SQ_OK
    LEAVE
90: mov eax, SQ_CORRUPT
    LEAVE
91: mov rax, rdx
    LEAVE

# (pgno, err) cur_child(cur) — the child the top (interior) level's CL_IDX
# selects: the cell's left pointer, or the right-most pointer at CL_IDX = n
#   rbx cur, r12 level, r13 page
.p2align 4
    .globl _btc_child
_btc_child:
cur_child:
    ENTER
    mov rbx, rdi
    TOP r12, rbx
    mov rdi, qword ptr [rbx + CUR_PAGER]
    mov esi, dword ptr [r12 + CL_PGNO]
    call _pager_get
    test rdx, rdx
    jnz 91f
    mov r13, rax
    mov ecx, dword ptr [r12 + CL_IDX]
    cmp ecx, dword ptr [r12 + CL_N]
    jb 1f
    mov ecx, 8
    cmp dword ptr [r12 + CL_PGNO], 1
    jne 0f
    mov ecx, 108
0:  mov eax, dword ptr [r13 + rcx]
    bswap eax
    jmp 2f
1:  mov rdi, r13
    mov rsi, r12
    mov rcx, qword ptr [rbx + CUR_PAGER]
    mov rdx, qword ptr [rcx + PG_USABLE]
    call bt_cell_off
    test rdx, rdx
    jnz 91f
    mov eax, dword ptr [r13 + rax]
    bswap eax
2:  test rax, rax
    jz 90f
    mov edx, SQ_OK
    LEAVE
90: mov edx, SQ_CORRUPT
91: xor eax, eax
    LEAVE

# err cur_leftmost(cur) — from the top level down to a leaf, leftmost path
# (an interior level's CL_IDX picks the first child)
.p2align 4
cur_leftmost:
    ENTER
    mov rbx, rdi
1:  TOP rax, rbx
    mov ecx, dword ptr [rax + CL_TYPE]
    cmp ecx, BTP_LEAF_TABLE
    je 8f
    cmp ecx, BTP_LEAF_INDEX
    je 8f
    mov rdi, rbx
    call cur_child
    test rdx, rdx
    jnz 9f
    mov rsi, rax
    mov rdi, rbx
    call cur_push
    test rax, rax
    jz 1b
    LEAVE
8:  mov eax, SQ_OK
    LEAVE
9:  mov rax, rdx
    LEAVE

# err cur_parse(cur) — read the cell at the top level's CL_IDX (a leaf
# cell, or an interior index cell): rowid, payload size, local part,
# first overflow page. The cursor is then on that entry.
#   rbx cur, r12 level, r13 usable, r14 cell position, r15 usable end;
#   [rsp] page, [rsp + 8] page type, [rsp + 16] payload size P
.p2align 4
    .globl _btc_parse
_btc_parse:
cur_parse:
    ENTER 32
    mov rbx, rdi
    TOP r12, rbx
    mov rdi, qword ptr [rbx + CUR_PAGER]
    mov r13, qword ptr [rdi + PG_USABLE]
    mov esi, dword ptr [r12 + CL_PGNO]
    call _pager_get
    test rdx, rdx
    jnz 91f
    mov qword ptr [rsp], rax                # page
    mov rdi, rax
    mov rsi, r12
    mov rdx, r13
    call bt_cell_off
    test rdx, rdx
    jnz 91f
    mov rcx, qword ptr [rsp]
    lea r14, [rcx + rax]                    # cell
    lea r15, [rcx + r13]                    # usable end
    mov eax, dword ptr [r12 + CL_TYPE]
    mov qword ptr [rsp + 8], rax
    cmp eax, BTP_INTERIOR_INDEX
    jne 1f
    add r14, 4                              # skip the child pointer
1:  mov rdi, r14
    mov rsi, r15
    sub rsi, r14
    call _sq_varint                         # payload size
    test rdx, rdx
    jz 90f
    add r14, rdx
    mov qword ptr [rsp + 16], rax
    shr rax, 31
    jnz 90f                                 # > 2 GiB: not a real payload
    cmp qword ptr [rsp + 8], BTP_LEAF_TABLE
    jne 2f
    mov rdi, r14
    mov rsi, r15
    sub rsi, r14
    call _sq_varint                         # rowid
    test rdx, rdx
    jz 90f
    add r14, rdx
    mov qword ptr [rbx + CUR_ROWID], rax
2:  # local size: table leaf X = U-35, index X = (U-12)*64/255 - 23
    mov ecx, 255
    lea rax, [r13 - 12]
    shl rax, 5
    xor edx, edx
    div rcx
    lea r8, [rax - 23]                      # M
    lea r9, [r13 - 35]                      # X (table leaf)
    cmp qword ptr [rsp + 8], BTP_LEAF_TABLE
    je 3f
    lea rax, [r13 - 12]
    shl rax, 6
    xor edx, edx
    div rcx
    lea r9, [rax - 23]                      # X (index)
3:  mov r10, qword ptr [rsp + 16]           # P
    mov r11, r10                            # local = P
    xor esi, esi                            # first overflow page
    cmp r10, r9
    jbe 4f
    mov rax, r10                            # K = M + (P-M) % (U-4)
    sub rax, r8
    lea rcx, [r13 - 4]
    xor edx, edx
    div rcx
    add rdx, r8
    mov r11, r8                             # local = K <= X ? K : M
    cmp rdx, r9
    ja 0f
    mov r11, rdx
0:  lea rax, [r14 + r11 + 4]
    cmp rax, r15
    ja 90f
    mov esi, dword ptr [r14 + r11]
    bswap esi
    test rsi, rsi
    jz 90f
    jmp 5f
4:  lea rax, [r14 + r11]
    cmp rax, r15
    ja 90f
5:  mov qword ptr [rbx + CUR_PLEN], r10
    mov qword ptr [rbx + CUR_PLOCAL], r11
    mov rax, r14
    sub rax, qword ptr [rsp]
    mov qword ptr [rbx + CUR_POFF], rax
    mov qword ptr [rbx + CUR_POVFL], rsi
    mov eax, dword ptr [r12 + CL_PGNO]
    mov qword ptr [rbx + CUR_CELLPG], rax
    mov qword ptr [rbx + CUR_STATE], 1
    mov eax, SQ_OK
    LEAVE
90: mov eax, SQ_CORRUPT
    LEAVE
91: mov rax, rdx
    LEAVE

# (err, eof) cur_settle(cur) — the top level is a leaf: if its CL_IDX is
# past the end, climb to the next entry in key order
.p2align 4
cur_settle:
    ENTER
    mov rbx, rdi
1:  TOP rax, rbx
    mov ecx, dword ptr [rax + CL_IDX]
    cmp ecx, dword ptr [rax + CL_N]
    jb 7f
2:  mov rax, qword ptr [rbx + CUR_DEPTH]    # pop
    test rax, rax
    jz 8f
    dec rax
    mov qword ptr [rbx + CUR_DEPTH], rax
    TOP rax, rbx
    mov ecx, dword ptr [rax + CL_IDX]
    mov r8d, dword ptr [rax + CL_N]
    cmp qword ptr [rbx + CUR_KIND], BT_TABLE
    jne 4f
    inc ecx                                 # table: the next child, if any
    mov dword ptr [rax + CL_IDX], ecx
    cmp ecx, r8d
    ja 2b
    mov rdi, rbx
    call cur_child
    test rdx, rdx
    jnz 9f
    mov rsi, rax
    mov rdi, rbx
    call cur_push
    test rax, rax
    jnz 91f
    mov rdi, rbx
    call cur_leftmost
    test rax, rax
    jnz 91f
    jmp 1b
4:  cmp ecx, r8d                            # index: the interior cell itself
    jae 2b
7:  mov rdi, rbx
    call cur_parse
    test rax, rax
    jnz 91f
    xor edx, edx
    LEAVE
8:  mov qword ptr [rbx + CUR_STATE], 0
    mov eax, SQ_OK
    mov edx, 1
    LEAVE
9:  mov rax, rdx
91: mov qword ptr [rbx + CUR_STATE], 0
    mov edx, 1
    LEAVE

# err cur_root(cur) — reset to the root page
.p2align 4
    .globl _btc_root
_btc_root:
cur_root:
    mov qword ptr [rdi + CUR_STATE], 0
    mov qword ptr [rdi + CUR_DEPTH], -1
    mov rsi, qword ptr [rdi + CUR_ROOT]
    jmp cur_push

# (err, eof) _bt_first(cur)
FN _bt_first
    ENTER
    mov rbx, rdi
    EMPTY_DB_EOF rbx, 8f
    mov rdi, rbx
    call cur_root
    test rax, rax
    jnz 9f
    mov rdi, rbx
    call cur_leftmost
    test rax, rax
    jnz 9f
    mov rdi, rbx
    call cur_settle
    LEAVE
8:  mov qword ptr [rbx + CUR_STATE], 0
    mov eax, SQ_OK
9:  mov edx, 1
    LEAVE

# (err, eof) _bt_last(cur) — the largest entry: the right-most path down
# to a leaf, its last cell (in an index b-tree too: the largest key is
# always on a leaf). An empty tree: eof.
#   rbx cur
FN _bt_last
    ENTER
    mov rbx, rdi
    EMPTY_DB_EOF rbx, 8f
    mov rdi, rbx
    call cur_root
    test rax, rax
    jnz 9f
1:  TOP r8, rbx
    mov ecx, dword ptr [r8 + CL_N]
    mov eax, dword ptr [r8 + CL_TYPE]
    cmp eax, BTP_LEAF_TABLE
    je 2f
    cmp eax, BTP_LEAF_INDEX
    je 2f
    mov dword ptr [r8 + CL_IDX], ecx        # interior: the right-most child
    mov rdi, rbx
    call cur_child
    test rdx, rdx
    jnz 91f
    mov rsi, rax
    mov rdi, rbx
    call cur_push
    test rax, rax
    jnz 9f
    jmp 1b
2:  test ecx, ecx
    jz 8f                                   # an empty root leaf
    dec ecx
    mov dword ptr [r8 + CL_IDX], ecx
    mov rdi, rbx
    call cur_parse
    test rax, rax
    jnz 9f
    xor edx, edx
    LEAVE
8:  mov qword ptr [rbx + CUR_STATE], 0
    mov eax, SQ_OK
    mov edx, 1
    LEAVE
91: mov rax, rdx
9:  mov qword ptr [rbx + CUR_STATE], 0
    mov edx, 1
    LEAVE

# (err, eof) _bt_next(cur) — eof stays eof
FN _bt_next
    ENTER
    mov rbx, rdi
    cmp qword ptr [rbx + CUR_STATE], 0
    je 8f
    TOP rax, rbx
    inc dword ptr [rax + CL_IDX]
    cmp dword ptr [rax + CL_TYPE], BTP_INTERIOR_INDEX
    jne 1f
    mov rdi, rbx                            # after an interior index entry: the
    call cur_child                          # leftmost entry of the next subtree
    test rdx, rdx
    jnz 9f
    mov rsi, rax
    mov rdi, rbx
    call cur_push
    test rax, rax
    jnz 91f
    mov rdi, rbx
    call cur_leftmost
    test rax, rax
    jnz 91f
1:  mov rdi, rbx
    call cur_settle
    LEAVE
8:  mov eax, SQ_OK
    mov edx, 1
    LEAVE
9:  mov rax, rdx
91: mov qword ptr [rbx + CUR_STATE], 0
    mov edx, 1
    LEAVE

# (rowid, err) bt_cell_rowid(page, level*, usable) — the key of the
# level's current cell on a table page (interior or leaf)
#   rbx page, r12 level, r13 usable end, r14 cell position
.p2align 4
    .globl _btc_cell_rowid
_btc_cell_rowid:
bt_cell_rowid:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    call bt_cell_off
    test rdx, rdx
    jnz 9f
    lea r14, [rbx + rax]                    # cell
    add r13, rbx                            # usable end
    cmp dword ptr [r12 + CL_TYPE], BTP_INTERIOR_TABLE
    jne 1f
    add r14, 4
    jmp 2f
1:  mov rdi, r14                            # leaf: skip the payload size
    mov rsi, r13
    sub rsi, r14
    call _sq_varint
    test rdx, rdx
    jz 8f
    add r14, rdx
2:  mov rdi, r14
    mov rsi, r13
    sub rsi, r14
    call _sq_varint
    test rdx, rdx
    jz 8f
    mov edx, SQ_OK
    LEAVE
8:  mov edx, SQ_CORRUPT
9:  LEAVE

# (err, eof, exact) _bt_seek_rowid(cur, rowid)
#   Positions a table cursor on the first entry with rowid >= the given one
#   (eof when there is none); exact = 1 when that rowid is equal.
#   rbx cur, r12 rowid, r13 level, r14 lo, r15 hi;
#   [rsp] page, [rsp + 8] usable, [rsp + 16] mid
FN _bt_seek_rowid
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov eax, SQ_OK
    EMPTY_DB_EOF rbx, 90f
    mov rdi, rbx
    call cur_root
    test rax, rax
    jnz 90f
    cmp qword ptr [rbx + CUR_KIND], BT_TABLE
    jne 92f
1:  TOP r13, rbx
    mov rdi, qword ptr [rbx + CUR_PAGER]
    mov rax, qword ptr [rdi + PG_USABLE]
    mov qword ptr [rsp + 8], rax
    mov esi, dword ptr [r13 + CL_PGNO]
    call _pager_get
    test rdx, rdx
    jnz 91f
    mov qword ptr [rsp], rax                # page
    xor r14d, r14d                          # lo
    mov r15d, dword ptr [r13 + CL_N]        # hi
2:  cmp r14, r15                            # first cell with key >= rowid
    jae 4f
    lea rax, [r14 + r15]
    shr rax, 1
    mov qword ptr [rsp + 16], rax
    mov dword ptr [r13 + CL_IDX], eax
    mov rdi, qword ptr [rsp]
    mov rsi, r13
    mov rdx, qword ptr [rsp + 8]
    call bt_cell_rowid
    test rdx, rdx
    jnz 91f
    cmp rax, r12
    jge 3f
    mov r14, qword ptr [rsp + 16]
    inc r14
    jmp 2b
3:  mov r15, qword ptr [rsp + 16]
    jmp 2b
4:  mov dword ptr [r13 + CL_IDX], r14d
    cmp dword ptr [r13 + CL_TYPE], BTP_LEAF_TABLE
    je 5f
    mov rdi, rbx
    call cur_child
    test rdx, rdx
    jnz 91f
    mov rsi, rax
    mov rdi, rbx
    call cur_push
    test rax, rax
    jnz 90f
    jmp 1b
5:  mov rdi, rbx
    call cur_settle
    test rax, rax
    jnz 90f
    xor ecx, ecx
    test rdx, rdx
    jnz 6f
    cmp qword ptr [rbx + CUR_ROWID], r12
    sete cl
6:  LEAVE
91: mov rax, rdx
90: mov qword ptr [rbx + CUR_STATE], 0
    mov edx, 1
    xor ecx, ecx
    LEAVE
92: mov eax, SQ_MISUSE
    jmp 90b

# (err, eof, exact) _bt_seek_index(cur, key, nkey, keyinfo)
#   Positions an index cursor on the first entry whose first nkey fields
#   compare >= key (slots; _rec_compare with keyinfo); exact = 1 when they
#   compare equal.
#   rbx cur, r12 key, r13 nkey, r14 keyinfo, r15 level;
#   [rsp] lo, [rsp + 8] hi, [rsp + 16] mid
FN _bt_seek_index
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov eax, SQ_OK
    EMPTY_DB_EOF rbx, 90f
    mov rdi, rbx
    call cur_root
    test rax, rax
    jnz 90f
    cmp qword ptr [rbx + CUR_KIND], BT_INDEX
    jne 92f
1:  TOP r15, rbx
    mov qword ptr [rsp], 0                  # lo
    mov eax, dword ptr [r15 + CL_N]
    mov qword ptr [rsp + 8], rax            # hi
2:  mov rax, qword ptr [rsp]
    cmp rax, qword ptr [rsp + 8]
    jae 4f
    add rax, qword ptr [rsp + 8]
    shr rax, 1
    mov qword ptr [rsp + 16], rax
    mov dword ptr [r15 + CL_IDX], eax
    mov rdi, rbx
    call cur_parse
    test rax, rax
    jnz 90f
    mov rdi, rbx
    call _bt_payload
    test rcx, rcx
    jnz 94f
    mov rdi, rax
    mov rsi, rdx
    mov rdx, r12
    mov rcx, r13
    mov r8, r14
    call _rec_compare
    test rdx, rdx
    jnz 93f
    test eax, eax
    jns 3f
    mov rax, qword ptr [rsp + 16]
    inc rax
    mov qword ptr [rsp], rax
    jmp 2b
3:  mov rax, qword ptr [rsp + 16]
    mov qword ptr [rsp + 8], rax
    jmp 2b
4:  mov dword ptr [r15 + CL_IDX], eax
    cmp dword ptr [r15 + CL_TYPE], BTP_LEAF_INDEX
    je 5f
    mov rdi, rbx
    call cur_child
    test rdx, rdx
    jnz 93f
    mov rsi, rax
    mov rdi, rbx
    call cur_push
    test rax, rax
    jnz 90f
    jmp 1b
5:  mov rdi, rbx
    call cur_settle
    test rax, rax
    jnz 90f
    test rdx, rdx
    jnz 7f
    mov rdi, rbx
    call _bt_payload
    test rcx, rcx
    jnz 94f
    mov rdi, rax
    mov rsi, rdx
    mov rdx, r12
    mov rcx, r13
    mov r8, r14
    call _rec_compare
    test rdx, rdx
    jnz 93f
    xor ecx, ecx
    test eax, eax
    sete cl
    mov eax, SQ_OK
    xor edx, edx
    LEAVE
7:  mov eax, SQ_OK                          # eof (rdx = 1)
    xor ecx, ecx
    LEAVE
93: mov rax, rdx                            # err from a (x, err) call
    jmp 90f
94: mov rax, rcx                            # err from _bt_payload
90: mov qword ptr [rbx + CUR_STATE], 0
    mov edx, 1
    xor ecx, ecx
    LEAVE
92: mov eax, SQ_MISUSE
    jmp 90b

# (ptr, len, err) _bt_payload(cur)
#   The current entry's payload (a record). Entirely local: a pointer into
#   the page cache, valid until the next pager / cursor call. With overflow
#   pages: assembled into the request arena.
#   rbx cur, r12 pager, r13 next overflow page, r14 write position,
#   r15 remaining; [rsp] local payload, [rsp + 8] payload size,
#   [rsp + 16] buffer, [rsp + 24] bytes per overflow page
FN _bt_payload
    ENTER 32
    mov rbx, rdi
    cmp qword ptr [rbx + CUR_STATE], 0
    je 92f
    mov r12, qword ptr [rbx + CUR_PAGER]
    mov rdi, r12
    mov rsi, qword ptr [rbx + CUR_CELLPG]
    call _pager_get
    test rdx, rdx
    jnz 93f
    add rax, qword ptr [rbx + CUR_POFF]     # local payload
    mov qword ptr [rsp], rax
    mov rdx, qword ptr [rbx + CUR_PLEN]
    mov qword ptr [rsp + 8], rdx
    mov r13, qword ptr [rbx + CUR_POVFL]
    test r13, r13
    jnz 1f
    mov ecx, SQ_OK                          # rax ptr, rdx len
    LEAVE
1:  mov rdi, rdx
    call _arena_alloc
    test rax, rax
    jz 91f
    mov qword ptr [rsp + 16], rax           # buffer
    mov rdi, rax
    mov rsi, qword ptr [rsp]
    mov rdx, qword ptr [rbx + CUR_PLOCAL]
    call _sq_copy
    mov r14, rax                            # write position
    mov r15, qword ptr [rsp + 8]
    sub r15, qword ptr [rbx + CUR_PLOCAL]   # remaining
    mov rax, qword ptr [r12 + PG_USABLE]
    sub rax, 4                              # bytes per overflow page
    mov qword ptr [rsp + 24], rax
2:  test r15, r15
    jz 8f
    test r13, r13
    jz 90f                                  # chain ends early
    mov rdi, r12
    mov rsi, r13
    call _pager_get
    test rdx, rdx
    jnz 93f
    mov r13d, dword ptr [rax]               # next page
    bswap r13d
    lea rsi, [rax + 4]
    mov rdx, qword ptr [rsp + 24]
    cmp r15, rdx
    jae 3f
    mov rdx, r15
3:  sub r15, rdx
    mov rdi, r14
    call _sq_copy
    mov r14, rax
    jmp 2b
8:  mov rax, qword ptr [rsp + 16]
    mov rdx, qword ptr [rsp + 8]
    mov ecx, SQ_OK
    LEAVE
90: mov ecx, SQ_CORRUPT
    jmp 99f
91: mov ecx, SQ_NOMEM
    jmp 99f
92: mov ecx, SQ_MISUSE
    jmp 99f
93: mov rcx, rdx
99: xor eax, eax
    xor edx, edx
    LEAVE
