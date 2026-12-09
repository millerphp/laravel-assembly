# ============================================================================
#  SQLite b-tree writes (x86-64 port of BtreeWrite.arm64.s) — insert,
#  delete, balancing, overflow chains, create / drop / clear. Trees stay
#  what SQLite's integrity_check calls valid (balanced, no empty non-root
#  page, exact free space and overflow chains); page layouts are not
#  byte-identical to SQLite's (but are to the arm64 build: same algorithm).
#  Contract: framework/View/ENGINE.md, "SQLite storage — write API (D4)".
#
#    err          _bt_insert(cur, rowid, data, len)               table
#    err          _bt_insert_index(cur, rec, len, nkey, keyinfo)  index
#    err          _bt_delete(cur, keyinfo)
#    (rowid, err) _bt_new_rowid(cur)                    rax, rdx
#    (root, err)  _bt_create_table(pager, kind)         rax, rdx
#    err          _bt_drop_table(pager, root)
#    (count, err) _bt_clear_table(pager, root)          rax, rdx
#
#  Method. Every page change rebuilds the page from a list of cells (CS:
#  pointers + sizes, the bytes copied into a per-operation pool), packed at
#  the end of the page: no freeblocks, no fragments. A list that does not
#  fit (or leaves a non-root page under a third full) is balanced with up
#  to three siblings (SQLite's balance_nonroot): their cells and the
#  dividers between them are gathered, split into as few pages as fit
#  (then evened out right to left), the old page numbers reused, extra
#  pages allocated or freed, and the parent's list rebuilt — which is
#  balanced in turn, up to the root. A root that overflows moves its
#  content into a new child (balance_deeper); a root left with no cell and
#  one child takes the child's content when it fits (balance_shallower).
#  Appending past the last rowid of the right-most leaf splits off a page
#  with just the new cell (balance_quick), so sequential inserts fill pages.
#  Index cells move between leaf and interior pages as they are (same local
#  payload size); table leaf dividers are the left page's largest rowid.
#
#  Register notes: the arm64 version keeps up to ten values in x19..x28;
#  here the first five live in rbx, r12..r15 and the rest in ENTER locals
#  (each function's header comment gives the mapping). Nothing is kept in
#  a caller-saved register across a call, except where a leaf helper's
#  clobber list (given in its header) allows it.
# ============================================================================
.include "laravel.inc"
.include "sqlite.inc"

# TOP reg, cur — reg = address of the cursor's current level (reg != cur)
.macro TOP reg, cur
    mov \reg, qword ptr [\cur + CUR_DEPTH]
    shl \reg, 4
    lea \reg, [\reg + \cur + CUR_STACK]
.endm

# COST dst, src — a cell's cost on a page: max(len, 4) + 2 (dst != src;
# the arm64 cell_cost)
.macro COST dst, src
    mov \dst, \src
    cmp \dst, 4
    jae .Lcost\@
    mov \dst, 4
.Lcost\@:
    add \dst, 2
.endm

# --- the per-operation context (caller's stack) ------------------------------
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

# --- a cell list (pool) ------------------------------------------------------
.equ CS_N,     0
.equ CS_CAP,   8
.equ CS_RIGHT, 16           /* interior: the right-most child */
.equ CS_TYPE,  24           /* BTP_* of the page it describes */
.equ CS_ARR,   32           /* CS_CAP entries of [ptr, len] */

# --- balance_nonroot's frame (its stack) -------------------------------------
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

# ---------------------------------------------------------------------------
#  small leaf helpers
# ---------------------------------------------------------------------------

# size hdrsize(type) — leaf; clobbers rax only
.p2align 4
hdrsize:
    mov eax, 8
    test dil, 8
    jnz 1f
    mov eax, 12
1:  ret

# local bw_local(U, type, P) — leaf: the bytes of a payload of size P kept
# on the page (table leaf X = U-35, else (U-12)*64/255-23; M = (U-12)*32/255-23)
#   clobbers rax, rcx, rdx, r8..r11
.p2align 4
bw_local:
    mov r8, rdx                             # P
    mov ecx, 255
    lea r9, [rdi - 12]
    mov rax, r9
    shl rax, 5
    xor edx, edx
    div rcx
    lea r10, [rax - 23]                     # M
    lea r11, [rdi - 35]                     # X (table leaf)
    cmp rsi, BTP_LEAF_TABLE
    je 1f
    mov rax, r9
    shl rax, 6
    xor edx, edx
    div rcx
    lea r11, [rax - 23]                     # X (index)
1:  mov rax, r8
    cmp r8, r11
    jbe 9f
    sub rax, r10                            # K = M + (P-M) % (U-4)
    lea rcx, [rdi - 4]
    xor edx, edx
    div rcx
    add rdx, r10
    mov rax, r10                            # K <= X ? K : M
    cmp rdx, r11
    cmovbe rax, rdx
9:  ret

# bytes cs_sum(arr, count) — leaf: cells + their pointers (cells at least 4)
#   clobbers rax, rcx, rsi, rdi
.p2align 4
cs_sum:
    xor eax, eax
1:  test rsi, rsi
    jz 2f
    mov rcx, qword ptr [rdi + 8]
    cmp rcx, 4
    jae 3f
    mov ecx, 4
3:  lea rax, [rax + rcx + 2]
    add rdi, 16
    dec rsi
    jmp 1b
2:  ret

# rowid rowid13(cell) — the rowid of a table leaf cell (trusted bytes)
.p2align 4
rowid13:
    push rbx
    mov rbx, rdi
    mov esi, 9
    call _sq_varint
    lea rdi, [rbx + rdx]
    mov esi, 9
    call _sq_varint
    pop rbx
    ret

# void cs_insert(cs, idx, ptr, len) — leaf; CS_CAP must allow it
#   clobbers rax, r8..r11
.p2align 4
cs_insert:
    mov r8, qword ptr [rdi + CS_N]
    lea r9, [rdi + CS_ARR]
1:  cmp r8, rsi                             # shift [idx, n) up by one
    jbe 2f
    lea r10, [r8 - 1]
    mov r11, r10
    shl r11, 4
    add r11, r9
    mov rax, qword ptr [r11]
    mov qword ptr [r11 + 16], rax
    mov rax, qword ptr [r11 + 8]
    mov qword ptr [r11 + 24], rax
    mov r8, r10
    jmp 1b
2:  mov r11, rsi
    shl r11, 4
    add r11, r9
    mov qword ptr [r11], rdx
    mov qword ptr [r11 + 8], rcx
    inc qword ptr [rdi + CS_N]
    ret

# void cs_remove(cs, idx) — leaf; clobbers rax, rsi, r8, r9, r11
.p2align 4
cs_remove:
    mov r8, qword ptr [rdi + CS_N]
    dec r8
    mov qword ptr [rdi + CS_N], r8
    lea r9, [rdi + CS_ARR]
1:  cmp rsi, r8
    jae 2f
    mov r11, rsi
    shl r11, 4
    add r11, r9
    mov rax, qword ptr [r11 + 16]
    mov qword ptr [r11], rax
    mov rax, qword ptr [r11 + 24]
    mov qword ptr [r11 + 8], rax
    inc rsi
    jmp 1b
2:  ret

# void cs_append(cs, ptr, len) — leaf; clobbers r8, r9
.p2align 4
cs_append:
    mov r8, qword ptr [rdi + CS_N]
    mov r9, r8
    shl r9, 4
    lea r9, [rdi + r9 + CS_ARR]
    mov qword ptr [r9], rsi
    mov qword ptr [r9 + 8], rdx
    inc r8
    mov qword ptr [rdi + CS_N], r8
    ret

# ---------------------------------------------------------------------------
#  the pool
# ---------------------------------------------------------------------------

# void bw_init(ctx, cur) — leaf
.p2align 4
bw_init:
    xor eax, eax
    xor ecx, ecx
1:  mov qword ptr [rdi + rcx], rax
    add rcx, 8
    cmp rcx, BW_SIZE
    jb 1b
    mov qword ptr [rdi + BW_CUR], rsi
    mov rax, qword ptr [rsi + CUR_PAGER]
    mov qword ptr [rdi + BW_PAGER], rax
    inc qword ptr [rax + PG_EPOCH]  # a new operation: pages earlier ones
                                    # dirtied may be spilled
    mov rax, qword ptr [rax + PG_USABLE]
    mov qword ptr [rdi + BW_U], rax
    ret

# void bw_init_pager(ctx, pager) — leaf
.p2align 4
bw_init_pager:
    xor eax, eax
    xor ecx, ecx
1:  mov qword ptr [rdi + rcx], rax
    add rcx, 8
    cmp rcx, BW_SIZE
    jb 1b
    mov qword ptr [rdi + BW_PAGER], rsi
    inc qword ptr [rsi + PG_EPOCH]
    mov rax, qword ptr [rsi + PG_USABLE]
    mov qword ptr [rdi + BW_U], rax
    ret

# void bw_done(ctx) — frees the pool and the payload buffer
#   rbx ctx, r12 chunk
.p2align 4
bw_done:
    ENTER
    mov rbx, rdi
    mov r12, qword ptr [rbx + BW_POOL]
1:  test r12, r12
    jz 2f
    mov rdi, r12
    mov r12, qword ptr [r12]
    call _heap_free
    jmp 1b
2:  mov qword ptr [rbx + BW_POOL], 0
    mov qword ptr [rbx + BW_PP], 0
    mov qword ptr [rbx + BW_PE], 0
    mov rdi, qword ptr [rbx + BW_PBUF]
    call _heap_free
    mov qword ptr [rbx + BW_PBUF], 0
    mov qword ptr [rbx + BW_PBCAP], 0
    LEAVE

# ptr bw_alloc(ctx, n) — 8-aligned pool bytes, 0 when the heap is full
#   rbx ctx, r12 n (rounded), r13 chunk size
.p2align 4
bw_alloc:
    ENTER
    mov rbx, rdi
    lea r12, [rsi + 7]
    and r12, -8
    mov r8, qword ptr [rbx + BW_PP]
    lea r10, [r8 + r12]
    test r8, r8
    jz 1f
    cmp r10, qword ptr [rbx + BW_PE]
    jbe 8f
1:  mov rax, qword ptr [rbx + BW_PAGER]     # a new chunk: max(n, 4 pages, 64 KiB)
    mov r13, qword ptr [rax + PG_PSIZE]
    shl r13, 2
    cmp r13, 0x10000
    jae 2f
    mov r13d, 0x10000
2:  cmp r13, r12
    jae 3f
    mov r13, r12
3:  lea rdi, [r13 + 16]
    call _heap_alloc
    test rax, rax
    jz 9f
    mov rcx, qword ptr [rbx + BW_POOL]
    mov qword ptr [rax], rcx
    mov qword ptr [rbx + BW_POOL], rax
    lea r8, [rax + 16]
    lea rcx, [r8 + r13]
    mov qword ptr [rbx + BW_PE], rcx
    lea r10, [r8 + r12]
8:  mov qword ptr [rbx + BW_PP], r10
    mov rax, r8
9:  LEAVE

# cs bw_cs_new(ctx, cap, type) — an empty list (0 = heap full)
#   rbx cap, r12 type
.p2align 4
bw_cs_new:
    ENTER
    mov rbx, rsi
    mov r12, rdx
    shl rsi, 4
    add rsi, CS_ARR
    call bw_alloc
    test rax, rax
    jz 9f
    mov qword ptr [rax + CS_N], 0
    mov qword ptr [rax + CS_CAP], rbx
    mov qword ptr [rax + CS_RIGHT], 0
    mov qword ptr [rax + CS_TYPE], r12
9:  LEAVE

# ---------------------------------------------------------------------------
#  cells
# ---------------------------------------------------------------------------

# (size, err) bw_cell_size(U, type, cell, avail) — the cell's raw size
#   rbx U, r12 type, r13 cell, r14 avail, r15 header bytes; [rsp] P
.p2align 4
bw_cell_size:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    xor r15d, r15d                          # header bytes
    cmp r12, BTP_INTERIOR_TABLE
    jne 1f
    cmp r14, 5
    jb 90f
    lea rdi, [r13 + 4]
    lea rsi, [r14 - 4]
    call _sq_varint
    test rdx, rdx
    jz 90f
    lea rax, [rdx + 4]
    mov edx, SQ_OK
    LEAVE
1:  cmp r12, BTP_INTERIOR_INDEX
    jne 2f
    mov r15d, 4
2:  cmp r14, r15
    jbe 90f
    lea rdi, [r13 + r15]
    mov rsi, r14
    sub rsi, r15
    call _sq_varint                         # payload size
    test rdx, rdx
    jz 90f
    add r15, rdx
    mov qword ptr [rsp], rax
    shr rax, 31
    jnz 90f
    cmp r12, BTP_LEAF_TABLE
    jne 3f
    cmp r14, r15
    jbe 90f
    lea rdi, [r13 + r15]
    mov rsi, r14
    sub rsi, r15
    call _sq_varint                         # rowid
    test rdx, rdx
    jz 90f
    add r15, rdx
3:  mov rdi, rbx
    mov rsi, r12
    mov rdx, qword ptr [rsp]
    call bw_local
    add r15, rax
    cmp rax, qword ptr [rsp]
    jae 4f
    add r15, 4                              # first overflow page
4:  cmp r15, r14
    ja 90f
    mov rax, r15
    mov edx, SQ_OK
    LEAVE
90: xor eax, eax
    mov edx, SQ_CORRUPT
    LEAVE

# (first, count, local_ptr) bw_ovfl_info(U, type, cell) — a payload cell's
# overflow chain: first page and page count (0, 0 when all local); trusted
# bytes (a pool copy or a checked page)
#   rbx U, r12 type, r13 position, r14 P
.p2align 4
bw_ovfl_info:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    cmp r12, BTP_INTERIOR_INDEX
    jne 1f
    add r13, 4
1:  mov rdi, r13
    mov esi, 9
    call _sq_varint
    add r13, rdx
    mov r14, rax                            # P
    cmp r12, BTP_LEAF_TABLE
    jne 2f
    mov rdi, r13
    mov esi, 9
    call _sq_varint
    add r13, rdx
2:  mov rdi, rbx
    mov rsi, r12
    mov rdx, r14
    call bw_local
    cmp rax, r14
    jae 8f
    mov r8d, dword ptr [r13 + rax]
    bswap r8d                               # first
    mov rcx, r14                            # ceil((P - local) / (U - 4))
    sub rcx, rax
    lea r9, [rbx - 4]
    lea rax, [rcx + r9 - 1]
    xor edx, edx
    div r9
    mov rdx, rax
    mov rax, r8
    mov rcx, r13                            # local payload
    LEAVE
8:  xor eax, eax
    xor edx, edx
    mov rcx, r13
    LEAVE

# err bw_free_chain(ctx, first, count) — frees an overflow chain
#   rbx ctx, r12 page, r13 count, r14 pager, r15 next
.p2align 4
bw_free_chain:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, qword ptr [rbx + BW_PAGER]
1:  test r13, r13
    jz 8f
    cmp r12, 2
    jb 90f
    cmp r12, qword ptr [r14 + PG_NPAGES]
    ja 90f
    mov rdi, r14
    mov rsi, r12
    call _pager_get
    test rdx, rdx
    jnz 91f
    mov r15d, dword ptr [rax]
    bswap r15d
    mov rdi, r14
    mov rsi, r12
    call _pager_free_page
    test rax, rax
    jnz 9f
    mov r12, r15
    dec r13
    jmp 1b
8:  mov eax, SQ_OK
9:  LEAVE
90: mov eax, SQ_CORRUPT
    LEAVE
91: mov rax, rdx
    LEAVE

# err bw_free_cell_ovfl(ctx, type, cell)
#   rbx ctx
.p2align 4
bw_free_cell_ovfl:
    push rbx
    mov rbx, rdi
    mov rdi, qword ptr [rbx + BW_U]
    call bw_ovfl_info                       # rsi type, rdx cell
    test rdx, rdx
    jz 8f
    mov rdi, rbx
    mov rsi, rax
    call bw_free_chain                      # rdx count
    pop rbx
    ret
8:  mov eax, SQ_OK
    pop rbx
    ret

# (ptr, size, err) bw_make_cell(ctx, type, rowid, data, len)
#   A table leaf (13) or index leaf (10) cell in the pool; the overflow
#   pages it needs are allocated and written. data must not point into the
#   page cache.
#   rbx ctx, r12 type, r13 rowid, r14 data, r15 len (bytes left);
#   [rsp] local, [8] header bytes, [16] size, [24] the cell,
#   [32] where the next overflow page number goes, [40] chunk
.p2align 4
bw_make_cell:
    ENTER 48
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    mov rdi, qword ptr [rbx + BW_U]
    mov rsi, r12
    mov rdx, r15
    call bw_local
    mov qword ptr [rsp], rax                # local
    mov rdi, r15
    call _sq_varint_len
    mov qword ptr [rsp + 8], rax            # header bytes
    cmp r12, BTP_LEAF_TABLE
    jne 1f
    mov rdi, r13
    call _sq_varint_len
    add qword ptr [rsp + 8], rax
1:  mov rax, qword ptr [rsp + 8]
    add rax, qword ptr [rsp]                # size
    cmp qword ptr [rsp], r15
    jae 2f
    add rax, 4
2:  mov qword ptr [rsp + 16], rax
    mov rdi, rbx
    mov rsi, rax
    call bw_alloc
    test rax, rax
    jz 91f
    mov qword ptr [rsp + 24], rax           # the cell
    mov rdi, rax
    mov rsi, r15
    call _sq_put_varint
    add rax, qword ptr [rsp + 24]
    mov qword ptr [rsp + 32], rax
    cmp r12, BTP_LEAF_TABLE
    jne 3f
    mov rdi, rax
    mov rsi, r13
    call _sq_put_varint
    add qword ptr [rsp + 32], rax
3:  mov rdi, qword ptr [rsp + 32]
    mov rsi, r14
    mov rdx, qword ptr [rsp]
    call _sq_copy
    mov qword ptr [rsp + 32], rax           # where the first overflow page number goes
    mov rax, qword ptr [rsp]
    cmp rax, r15
    jae 8f
    add r14, rax                            # source of the rest
    sub r15, rax                            # bytes left
4:  test r15, r15
    jz 8f
    mov rdi, qword ptr [rbx + BW_PAGER]
    call _pager_alloc_page                  # (pgno, page, err)
    test rcx, rcx
    jnz 92f
    mov r8, qword ptr [rsp + 32]
    bswap eax
    mov dword ptr [r8], eax
    mov dword ptr [rdx], 0                  # next = 0 (zeroed already)
    mov qword ptr [rsp + 32], rdx
    lea rdi, [rdx + 4]
    mov rdx, qword ptr [rbx + BW_U]
    sub rdx, 4
    cmp r15, rdx
    jae 5f
    mov rdx, r15
5:  mov qword ptr [rsp + 40], rdx
    mov rsi, r14
    call _sq_copy
    mov rax, qword ptr [rsp + 40]
    add r14, rax
    sub r15, rax
    jmp 4b
8:  mov rax, qword ptr [rsp + 24]
    mov rdx, qword ptr [rsp + 16]
    mov ecx, SQ_OK
    LEAVE
91: mov ecx, SQ_NOMEM
92: xor eax, eax
    xor edx, edx
    LEAVE

# (cs, err) bw_load(ctx, pgno, extra) — the page's cells, copied into the
# pool (room for `extra` more)
#   rbx ctx, r12 page, r13 cs, r14 i, r15 cell pointer array offset;
#   [rsp] pgno, [8] extra, [16] header offset, [24] type, [32] cells,
#   [40] cell offset, [48] cell size, [56] its copy
.p2align 4
bw_load:
    ENTER 64
    mov rbx, rdi
    mov qword ptr [rsp], rsi
    mov qword ptr [rsp + 8], rdx
    mov rdi, qword ptr [rbx + BW_PAGER]
    call _pager_get
    test rdx, rdx
    jnz 91f
    mov r12, rax                            # page
    xor ecx, ecx
    cmp qword ptr [rsp], 1
    jne 0f
    mov ecx, 100
0:  mov qword ptr [rsp + 16], rcx           # header offset
    movzx eax, byte ptr [r12 + rcx]         # type
    mov qword ptr [rsp + 24], rax
    cmp eax, BTP_INTERIOR_INDEX
    je 1f
    cmp eax, BTP_INTERIOR_TABLE
    je 1f
    cmp eax, BTP_LEAF_INDEX
    je 1f
    cmp eax, BTP_LEAF_TABLE
    jne 90f
1:  movzx eax, word ptr [r12 + rcx + 3]
    rol ax, 8
    mov qword ptr [rsp + 32], rax           # cells
    mov rdi, qword ptr [rsp + 24]
    call hdrsize
    mov r15, qword ptr [rsp + 16]
    add r15, rax                            # cell pointer array
    mov rax, qword ptr [rsp + 32]
    lea rax, [r15 + rax * 2]
    cmp rax, qword ptr [rbx + BW_U]
    ja 90f
    mov rdi, rbx
    mov rsi, qword ptr [rsp + 32]
    add rsi, qword ptr [rsp + 8]
    mov rdx, qword ptr [rsp + 24]
    call bw_cs_new
    test rax, rax
    jz 92f
    mov r13, rax
    test byte ptr [rsp + 24], 8
    jnz 2f
    mov rcx, qword ptr [rsp + 16]
    mov eax, dword ptr [r12 + rcx + 8]
    bswap eax
    mov qword ptr [r13 + CS_RIGHT], rax
2:  xor r14d, r14d
3:  cmp r14, qword ptr [rsp + 32]
    jae 8f
    lea rax, [r12 + r15]
    movzx eax, word ptr [rax + r14 * 2]
    rol ax, 8                               # cell offset
    mov rcx, qword ptr [rsp + 32]
    lea rcx, [r15 + rcx * 2]
    cmp rax, rcx
    jb 90f
    mov rcx, qword ptr [rbx + BW_U]
    lea rdx, [rcx - 4]
    cmp rax, rdx
    ja 90f
    mov qword ptr [rsp + 40], rax
    mov rdi, qword ptr [rbx + BW_U]
    mov rsi, qword ptr [rsp + 24]
    lea rdx, [r12 + rax]
    sub rcx, rax
    call bw_cell_size
    test rdx, rdx
    jnz 91f
    mov qword ptr [rsp + 48], rax           # size
    mov rdi, rbx
    mov rsi, rax
    call bw_alloc
    test rax, rax
    jz 92f
    mov qword ptr [rsp + 56], rax
    mov rdi, rax
    mov rsi, qword ptr [rsp + 40]
    add rsi, r12
    mov rdx, qword ptr [rsp + 48]
    call _sq_copy
    mov rdi, r13
    mov rsi, qword ptr [rsp + 56]
    mov rdx, qword ptr [rsp + 48]
    call cs_append
    inc r14
    jmp 3b
8:  mov rax, r13
    mov edx, SQ_OK
    LEAVE
90: mov edx, SQ_CORRUPT
    jmp 91f
92: mov edx, SQ_NOMEM
91: xor eax, eax
    LEAVE

# err bw_compose(ctx, pgno, type, arr, count, right) — writes the page
# from cells (packed from the end of the usable area down)
#   rbx ctx, r12 arr, r13 count, r14 b-tree header, r15 cell pointer;
#   [rsp] pgno, [8] type, [16] right, [24] page, [32] top of the content
.p2align 4
bw_compose:
    ENTER 48
    mov rbx, rdi
    mov qword ptr [rsp], rsi
    mov qword ptr [rsp + 8], rdx
    mov r12, rcx
    mov r13, r8
    mov qword ptr [rsp + 16], r9
    mov rdi, qword ptr [rbx + BW_PAGER]
    call _pager_write                       # rsi = pgno
    test rdx, rdx
    jnz 91f
    mov qword ptr [rsp + 24], rax           # page
    xor ecx, ecx
    cmp qword ptr [rsp], 1
    jne 0f
    mov ecx, 100
0:  lea r14, [rax + rcx]                    # b-tree header
    mov rax, qword ptr [rsp + 8]
    mov byte ptr [r14], al
    mov word ptr [r14 + 1], 0               # no freeblocks
    mov eax, r13d
    rol ax, 8
    mov word ptr [r14 + 3], ax
    mov byte ptr [r14 + 7], 0               # no fragments
    mov rdi, qword ptr [rsp + 8]
    call hdrsize
    lea r15, [r14 + rax]                    # cell pointer array
    cmp rax, 12
    jne 1f
    mov rax, qword ptr [rsp + 16]
    bswap eax
    mov dword ptr [r14 + 8], eax
1:  mov rax, qword ptr [rbx + BW_U]         # top of the content area
    mov qword ptr [rsp + 32], rax
2:  test r13, r13
    jz 8f
    mov rsi, qword ptr [r12]
    mov rdx, qword ptr [r12 + 8]
    add r12, 16
    mov rax, rdx
    cmp rax, 4
    jae 3f
    mov eax, 4
3:  mov rcx, qword ptr [rsp + 32]
    sub rcx, rax
    mov qword ptr [rsp + 32], rcx
    mov eax, ecx
    rol ax, 8
    mov word ptr [r15], ax
    add r15, 2
    mov rdi, qword ptr [rsp + 24]
    add rdi, rcx
    call _sq_copy
    dec r13
    jmp 2b
8:  mov rax, qword ptr [rsp + 32]           # 65536 is stored as 0
    rol ax, 8
    mov word ptr [r14 + 5], ax
    mov eax, SQ_OK
    LEAVE
91: mov rax, rdx
    LEAVE

# ---------------------------------------------------------------------------
#  balancing
# ---------------------------------------------------------------------------

# err bw_balance(ctx, L, cs) — make the page at cursor level L hold the
# cells of cs (which may not fit, or leave it nearly empty)
#   rbx ctx, r12 L, r13 cs, r14 cur, r15 pgno;
#   [rsp] type, [8] header offset / the new child, [16] bytes available /
#   the child's cells / the root's interior type, [24] bytes used
.p2align 4
bw_balance:
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, qword ptr [rbx + BW_CUR]
    mov rax, r12
    shl rax, 4
    mov r15d, dword ptr [r14 + rax + CUR_STACK + CL_PGNO]
    mov rax, qword ptr [r13 + CS_TYPE]
    mov qword ptr [rsp], rax
    xor ecx, ecx
    cmp r15, 1
    jne 0f
    mov ecx, 100
0:  mov qword ptr [rsp + 8], rcx            # header offset
    mov rdi, qword ptr [rsp]
    call hdrsize
    mov rcx, qword ptr [rbx + BW_U]
    sub rcx, qword ptr [rsp + 8]
    sub rcx, rax
    mov qword ptr [rsp + 16], rcx           # bytes available
    lea rdi, [r13 + CS_ARR]
    mov rsi, qword ptr [r13 + CS_N]
    call cs_sum
    mov qword ptr [rsp + 24], rax           # bytes used
    test r12, r12
    jnz 50f
    # --- the root ---
    cmp rax, qword ptr [rsp + 16]
    ja 20f
    cmp qword ptr [r13 + CS_N], 0
    jne 10f
    test byte ptr [rsp], 8
    jnz 10f
    mov rdi, rbx                            # no cell, one child: take its content?
    mov rsi, qword ptr [r13 + CS_RIGHT]
    xor edx, edx
    call bw_load
    test rdx, rdx
    jnz 91f
    mov qword ptr [rsp + 16], rax           # child's cells
    mov rdi, qword ptr [rax + CS_TYPE]
    call hdrsize
    mov rcx, qword ptr [rbx + BW_U]
    sub rcx, qword ptr [rsp + 8]
    sub rcx, rax
    mov qword ptr [rsp + 24], rcx
    mov rax, qword ptr [rsp + 16]
    lea rdi, [rax + CS_ARR]
    mov rsi, qword ptr [rax + CS_N]
    call cs_sum
    cmp rax, qword ptr [rsp + 24]
    ja 10f
    mov rax, qword ptr [rsp + 16]
    mov rdi, rbx
    mov rsi, r15
    mov rdx, qword ptr [rax + CS_TYPE]
    lea rcx, [rax + CS_ARR]
    mov r8, qword ptr [rax + CS_N]
    mov r9, qword ptr [rax + CS_RIGHT]
    call bw_compose
    test rax, rax
    jnz 9f
    mov rdi, qword ptr [rbx + BW_PAGER]
    mov rsi, qword ptr [r13 + CS_RIGHT]
    call _pager_free_page
    jmp 9f
10: mov rdi, rbx
    mov rsi, r15
    mov rdx, qword ptr [rsp]
    lea rcx, [r13 + CS_ARR]
    mov r8, qword ptr [r13 + CS_N]
    mov r9, qword ptr [r13 + CS_RIGHT]
    call bw_compose
    jmp 9f
20: # the root overflows: its content moves into a new child
    mov rax, qword ptr [r14 + CUR_DEPTH]
    inc rax
    cmp rax, BT_MAX_DEPTH
    jae 90f
    mov rdi, qword ptr [rbx + BW_PAGER]
    call _pager_alloc_page
    test rcx, rcx
    jnz 92f
    mov qword ptr [rsp + 8], rax            # the new child
    mov rcx, qword ptr [rsp]
    and rcx, ~8
    mov qword ptr [rsp + 16], rcx           # interior type of the root
    mov rdi, rbx
    mov rsi, r15
    mov rdx, rcx
    xor ecx, ecx
    xor r8d, r8d
    mov r9, qword ptr [rsp + 8]
    call bw_compose
    test rax, rax
    jnz 9f
    mov rcx, qword ptr [r14 + CUR_DEPTH]    # shift levels 1.. down by one
1:  test rcx, rcx
    jz 2f
    mov rax, rcx
    shl rax, 4
    lea rax, [r14 + rax + CUR_STACK]
    mov rdx, qword ptr [rax]
    mov r8, qword ptr [rax + 8]
    mov qword ptr [rax + CL_SIZE], rdx
    mov qword ptr [rax + CL_SIZE + 8], r8
    dec rcx
    jmp 1b
2:  inc qword ptr [r14 + CUR_DEPTH]
    lea rax, [r14 + CUR_STACK]
    mov dword ptr [rax + CL_IDX], 0
    mov dword ptr [rax + CL_N], 0
    mov ecx, dword ptr [rsp + 16]
    mov dword ptr [rax + CL_TYPE], ecx
    add rax, CL_SIZE
    mov ecx, dword ptr [rsp + 8]
    mov dword ptr [rax + CL_PGNO], ecx
    mov dword ptr [rax + CL_IDX], 0
    mov rcx, qword ptr [r13 + CS_N]
    mov dword ptr [rax + CL_N], ecx
    mov ecx, dword ptr [rsp]
    mov dword ptr [rax + CL_TYPE], ecx
    mov rdi, rbx
    mov esi, 1
    mov rdx, r13
    call bw_balance
    jmp 9f
50: # --- a non-root page: fits and at least a third full → just write it
    cmp rax, qword ptr [rsp + 16]
    ja 60f
    cmp qword ptr [r13 + CS_N], 0
    je 60f
    mov rcx, qword ptr [rsp + 16]           # free bytes * 3 > U * 2: too empty
    sub rcx, rax
    lea rcx, [rcx + rcx * 2]
    mov rdx, qword ptr [rbx + BW_U]
    shl rdx, 1
    cmp rcx, rdx
    ja 60f
    mov rdi, rbx
    mov rsi, r15
    mov rdx, qword ptr [rsp]
    lea rcx, [r13 + CS_ARR]
    mov r8, qword ptr [r13 + CS_N]
    mov r9, qword ptr [r13 + CS_RIGHT]
    call bw_compose
    jmp 9f
60: mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call bw_balance_nonroot
9:  LEAVE
90: mov eax, SQ_CORRUPT
    LEAVE
91: mov rax, rdx
    LEAVE
92: mov rax, rcx
    LEAVE

# err bw_balance_nonroot(ctx, L, cs)
#   rbx ctx, r12 frame (BN_*, = rsp), r13 parent level / a CS, r14 k,
#   r15 child index
.p2align 4
bw_balance_nonroot:
    ENTER BN_SIZE
    mov rbx, rdi
    mov r12, rsp                            # frame
    mov qword ptr [r12 + BN_L], rsi
    mov qword ptr [r12 + BN_CS], rdx
    mov rax, qword ptr [rdx + CS_TYPE]
    mov qword ptr [r12 + BN_TYPE], rax
    mov rax, qword ptr [rbx + BW_CUR]
    lea rcx, [rsi - 1]
    shl rcx, 4
    lea r13, [rax + rcx + CUR_STACK]        # the parent's level
    mov rdi, rbx
    mov esi, dword ptr [r13 + CL_PGNO]
    xor edx, edx
    call bw_load
    test rdx, rdx
    jnz 91f
    mov qword ptr [r12 + BN_PCS], rax
    mov rcx, qword ptr [rax + CS_N]
    mov qword ptr [r12 + BN_PN], rcx
    mov eax, dword ptr [r13 + CL_IDX]
    mov qword ptr [r12 + BN_PIDX], rax
    cmp rax, rcx
    ja 90f
    # --- balance_quick: appended past the right-most leaf's end
    mov rdx, qword ptr [rbx + BW_APPEND]
    mov qword ptr [rbx + BW_APPEND], 0
    test rdx, rdx
    jz 10f
    cmp qword ptr [r12 + BN_TYPE], BTP_LEAF_TABLE
    jne 10f
    cmp rax, rcx
    jne 10f
    mov r13, qword ptr [r12 + BN_CS]
    cmp qword ptr [r13 + CS_N], 2
    jb 10f
    mov rdi, rbx
    mov rsi, r12
    call bw_quick
    jmp 9f
10: # --- the siblings: up to 3 around ours
    mov rax, qword ptr [r12 + BN_PN]
    inc rax                                 # children
    mov ecx, 3
    cmp rax, rcx
    jae 0f
    mov rcx, rax
0:  mov qword ptr [r12 + BN_NOLD], rcx
    mov rdx, qword ptr [r12 + BN_PIDX]      # first = max(pidx - 1, 0) ..
    test rdx, rdx
    jz 0f
    dec rdx
0:  sub rax, rcx                            # .. <= children - nOld
    cmp rdx, rax
    jbe 0f
    mov rdx, rax
0:  mov qword ptr [r12 + BN_FIRST], rdx
    xor r14d, r14d                          # k
11: cmp r14, qword ptr [r12 + BN_NOLD]
    jae 14f
    mov r15, qword ptr [r12 + BN_FIRST]
    add r15, r14                            # child index
    mov r13, qword ptr [r12 + BN_PCS]
    cmp r15, qword ptr [r12 + BN_PN]
    jae 12f
    mov rax, r15
    shl rax, 4
    mov rax, qword ptr [r13 + rax + CS_ARR]
    mov eax, dword ptr [rax]
    bswap eax
    jmp 13f
12: mov rax, qword ptr [r13 + CS_RIGHT]
13: mov qword ptr [r12 + r14 * 8 + BN_OLD], rax
    cmp r15, qword ptr [r12 + BN_PIDX]
    jne 0f
    mov rax, qword ptr [r12 + BN_CS]
    jmp 131f
0:  mov rdi, rbx
    mov rsi, rax
    xor edx, edx
    call bw_load
    test rdx, rdx
    jnz 91f
    mov rcx, qword ptr [rax + CS_TYPE]
    cmp rcx, qword ptr [r12 + BN_TYPE]
    jne 90f
131: mov qword ptr [r12 + r14 * 8 + BN_SIB], rax
    inc r14
    jmp 11b
14: mov rdi, rbx
    mov rsi, r12
    call bw_gather
    test rax, rax
    jnz 9f
    mov rax, qword ptr [r12 + BN_G]
    cmp qword ptr [rax + CS_N], 0
    jne 20f
    # --- nothing left (only below a page-1 root with no cell)
    cmp qword ptr [r12 + BN_NOLD], 1
    jne 90f
    mov rdi, qword ptr [rbx + BW_PAGER]
    mov rsi, qword ptr [r12 + BN_OLD]
    call _pager_free_page
    test rax, rax
    jnz 9f
    test byte ptr [r12 + BN_TYPE], 8
    jz 15f
    cmp qword ptr [r12 + BN_L], 1           # a leaf: the root becomes an empty leaf
    jne 90f
    mov rdi, rbx
    xor esi, esi
    mov rdx, qword ptr [r12 + BN_TYPE]
    call bw_cs_new
    test rax, rax
    jz 92f
    mov rdx, rax
    jmp 16f
15: mov rdx, qword ptr [r12 + BN_PCS]       # interior: its child replaces it
    mov rax, qword ptr [r12 + BN_R]
    mov qword ptr [rdx + CS_RIGHT], rax
16: mov rdi, rbx
    mov rsi, qword ptr [r12 + BN_L]
    dec rsi
    call bw_balance
    jmp 9f
20: mov rdi, rbx
    mov rsi, r12
    call bw_distribute
    test rax, rax
    jnz 9f
    mov rdi, rbx
    mov rsi, r12
    call bw_write_pages
    test rax, rax
    jnz 9f
    mov rdi, rbx
    mov rsi, r12
    call bw_parent_list
    test rdx, rdx
    jnz 91f
    mov rdx, rax
    mov rdi, rbx
    mov rsi, qword ptr [r12 + BN_L]
    dec rsi
    call bw_balance
9:  LEAVE
90: mov eax, SQ_CORRUPT
    LEAVE
91: mov rax, rdx
    LEAVE
92: mov eax, SQ_NOMEM
    LEAVE

# err bw_quick(ctx, fr) — balance_quick: the leaf keeps its old cells, a
# new page right of it holds the appended one
#   rbx ctx, r12 fr, r13 cs (then the parent's new list), r14 n, r15 our page;
#   [rsp] the new page, [8] divider rowid, [16] divider cell, [24] its size,
#   [32] the parent's cells
.p2align 4
bw_quick:
    ENTER 48
    mov rbx, rdi
    mov r12, rsi
    mov r13, qword ptr [r12 + BN_CS]
    mov r14, qword ptr [r13 + CS_N]
    mov rax, qword ptr [rbx + BW_CUR]
    mov rcx, qword ptr [r12 + BN_L]
    shl rcx, 4
    mov r15d, dword ptr [rax + rcx + CUR_STACK + CL_PGNO]   # our page
    mov rdi, qword ptr [rbx + BW_PAGER]
    call _pager_alloc_page
    test rcx, rcx
    jnz 92f
    mov qword ptr [rsp], rax                # the new page
    mov rdi, rbx
    mov rsi, rax
    mov edx, BTP_LEAF_TABLE
    lea rcx, [r14 - 1]
    shl rcx, 4
    lea rcx, [r13 + rcx + CS_ARR]
    mov r8d, 1
    xor r9d, r9d
    call bw_compose
    test rax, rax
    jnz 9f
    mov rdi, rbx
    mov rsi, r15
    mov edx, BTP_LEAF_TABLE
    lea rcx, [r13 + CS_ARR]
    lea r8, [r14 - 1]
    xor r9d, r9d
    call bw_compose
    test rax, rax
    jnz 9f
    lea rax, [r14 - 2]                      # divider: our page, its largest rowid
    shl rax, 4
    mov rdi, qword ptr [r13 + rax + CS_ARR]
    call rowid13
    mov qword ptr [rsp + 8], rax
    mov rdi, rbx
    mov esi, 16
    call bw_alloc
    test rax, rax
    jz 93f
    mov qword ptr [rsp + 16], rax
    mov ecx, r15d
    bswap ecx
    mov dword ptr [rax], ecx
    lea rdi, [rax + 4]
    mov rsi, qword ptr [rsp + 8]
    call _sq_put_varint
    add rax, 4
    mov qword ptr [rsp + 24], rax
    mov rax, qword ptr [r12 + BN_PCS]       # parent: + divider, right = new page
    mov qword ptr [rsp + 32], rax
    mov rsi, qword ptr [rax + CS_N]
    inc rsi
    mov rdx, qword ptr [rax + CS_TYPE]
    mov rdi, rbx
    call bw_cs_new
    test rax, rax
    jz 93f
    mov r13, rax
    mov rsi, qword ptr [rsp + 32]
    mov rdx, qword ptr [rsi + CS_N]
    mov qword ptr [r13 + CS_N], rdx
    lea rdi, [r13 + CS_ARR]
    add rsi, CS_ARR
    shl rdx, 4
    call _sq_copy
    mov rdi, r13
    mov rsi, qword ptr [rsp + 16]
    mov rdx, qword ptr [rsp + 24]
    call cs_append
    mov rax, qword ptr [rsp]
    mov qword ptr [r13 + CS_RIGHT], rax
    mov rdi, rbx
    mov rsi, qword ptr [r12 + BN_L]
    dec rsi
    mov rdx, r13
    call bw_balance
9:  LEAVE
92: mov rax, rcx
    LEAVE
93: mov eax, SQ_NOMEM
    LEAVE

# err bw_gather(ctx, fr) — G: every sibling's cells in order, with the
# dividers between them (index leaves: the divider itself; interior pages:
# the divider with the left sibling's right child; table leaves: none)
#   rbx ctx, r12 fr, r13 sibling, r14 G, r15 the sibling's cells;
#   [rsp] divider ptr, [8] its size, [16] new cell
.p2align 4
bw_gather:
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov rsi, qword ptr [r12 + BN_NOLD]      # capacity: cells + dividers
    xor ecx, ecx
1:  cmp rcx, qword ptr [r12 + BN_NOLD]
    jae 2f
    mov rax, qword ptr [r12 + rcx * 8 + BN_SIB]
    add rsi, qword ptr [rax + CS_N]
    inc rcx
    jmp 1b
2:  mov rdi, rbx
    mov rdx, qword ptr [r12 + BN_TYPE]
    call bw_cs_new
    test rax, rax
    jz 92f
    mov r14, rax
    mov qword ptr [r12 + BN_G], rax
    xor r13d, r13d                          # sibling
3:  cmp r13, qword ptr [r12 + BN_NOLD]
    jae 8f
    mov r15, qword ptr [r12 + r13 * 8 + BN_SIB]
    mov rax, qword ptr [r14 + CS_N]         # its cells
    mov rdx, qword ptr [r15 + CS_N]
    mov rdi, rax
    shl rdi, 4
    lea rdi, [r14 + rdi + CS_ARR]
    lea rsi, [r15 + CS_ARR]
    add rax, rdx
    mov qword ptr [r14 + CS_N], rax
    shl rdx, 4
    call _sq_copy
    mov rax, qword ptr [r12 + BN_NOLD]
    dec rax
    cmp r13, rax
    jae 7f
    mov rax, qword ptr [r12 + BN_FIRST]     # the divider after it
    add rax, r13
    shl rax, 4
    add rax, qword ptr [r12 + BN_PCS]
    mov rcx, qword ptr [rax + CS_ARR]
    mov qword ptr [rsp], rcx                # ptr
    mov rcx, qword ptr [rax + CS_ARR + 8]
    mov qword ptr [rsp + 8], rcx            # len
    mov rax, qword ptr [r12 + BN_TYPE]
    cmp rax, BTP_LEAF_TABLE
    je 7f
    cmp rax, BTP_LEAF_INDEX
    jne 4f
    mov rdi, r14
    mov rsi, qword ptr [rsp]
    add rsi, 4
    mov rdx, qword ptr [rsp + 8]
    sub rdx, 4
    call cs_append
    jmp 7f
4:  mov rdi, rbx
    mov rsi, qword ptr [rsp + 8]
    call bw_alloc
    test rax, rax
    jz 92f
    mov qword ptr [rsp + 16], rax
    mov ecx, dword ptr [r15 + CS_RIGHT]
    bswap ecx
    mov dword ptr [rax], ecx
    lea rdi, [rax + 4]
    mov rsi, qword ptr [rsp]
    add rsi, 4
    mov rdx, qword ptr [rsp + 8]
    sub rdx, 4
    call _sq_copy
    mov rdi, r14
    mov rsi, qword ptr [rsp + 16]
    mov rdx, qword ptr [rsp + 8]
    call cs_append
7:  inc r13
    jmp 3b
8:  mov rax, qword ptr [r15 + CS_RIGHT]     # the last sibling's right child
    mov qword ptr [r12 + BN_R], rax
    mov eax, SQ_OK
    LEAVE
92: mov eax, SQ_NOMEM
    LEAVE

# err bw_distribute(ctx, fr) — G into the fewest pages that fit, evened out
#   rbx fr, r12 G's entries, r13 m, r14 i / j, r15 k; after the one call
#   (bw_alloc) nothing is called: r8 start[], r9 end[], r10 load[],
#   rcx/rdx/rsi/rdi/r11 the arm64 x10/x11/x13/x12,x14/x23 temporaries
.p2align 4
bw_distribute:
    ENTER
    mov rbx, rsi
    mov r12, qword ptr [rbx + BN_G]
    mov r13, qword ptr [r12 + CS_N]         # m
    mov rax, qword ptr [rbx + BN_TYPE]
    xor ecx, ecx
    cmp rax, BTP_LEAF_TABLE
    setne cl
    mov qword ptr [rbx + BN_SEP], rcx
    mov r14, rdi                            # ctx
    mov rdi, rax
    call hdrsize
    mov rcx, qword ptr [r14 + BW_U]
    sub rcx, rax
    mov qword ptr [rbx + BN_CAPB], rcx
    lea r15, [r13 + 2]                      # arrays of m + 2
    shl r15, 3
    mov rdi, r14
    lea rsi, [r15 * 4]
    call bw_alloc
    test rax, rax
    jz 92f
    mov qword ptr [rbx + BN_START], rax
    add rax, r15
    mov qword ptr [rbx + BN_END], rax
    add rax, r15
    mov qword ptr [rbx + BN_LOAD], rax
    add rax, r15
    mov qword ptr [rbx + BN_NEWP], rax
    mov r8, qword ptr [rbx + BN_START]
    mov r9, qword ptr [rbx + BN_END]
    mov r10, qword ptr [rbx + BN_LOAD]
    add r12, CS_ARR                         # G's entries
    xor r14d, r14d                          # i
    xor r15d, r15d                          # k
1:  cmp r14, r13                            # greedy: fill each page
    jae 6f
    mov rcx, r14                            # start
    xor edx, edx                            # load
    mov rdi, qword ptr [rbx + BN_CAPB]
2:  cmp r14, r13
    jae 3f
    mov rax, r14
    shl rax, 4
    mov rax, qword ptr [r12 + rax + 8]
    COST rsi, rax
    add rsi, rdx
    cmp rsi, rdi
    ja 3f
    mov rdx, rsi
    inc r14
    jmp 2b
3:  cmp r14, rcx
    je 90f                                  # a cell larger than a page
    mov qword ptr [r8 + r15 * 8], rcx
    mov qword ptr [r9 + r15 * 8], r14
    mov qword ptr [r10 + r15 * 8], rdx
    inc r15
    cmp qword ptr [rbx + BN_SEP], 0
    je 1b
    cmp r14, r13
    jae 1b
    lea rax, [r13 - 1]
    cmp r14, rax
    je 4f
    inc r14                                 # the separator
    jmp 1b
4:  # the separator would be the last cell: the previous page gives its
    # last cell as separator, this cell becomes a page of its own
    lea rsi, [r15 - 1]
    mov rcx, qword ptr [r8 + rsi * 8]
    mov rdx, qword ptr [r9 + rsi * 8]
    mov rax, rdx
    sub rax, rcx
    cmp rax, 2
    jb 90f
    dec rdx
    mov qword ptr [r9 + rsi * 8], rdx
    mov rax, rdx
    shl rax, 4
    mov rax, qword ptr [r12 + rax + 8]
    COST r11, rax
    mov rdi, qword ptr [r10 + rsi * 8]
    sub rdi, r11
    mov qword ptr [r10 + rsi * 8], rdi
    mov qword ptr [r8 + r15 * 8], r14
    mov qword ptr [r9 + r15 * 8], r13
    mov rax, r14
    shl rax, 4
    mov rax, qword ptr [r12 + rax + 8]
    COST r11, rax
    mov qword ptr [r10 + r15 * 8], r11
    inc r15
    mov r14, r13
6:  mov qword ptr [rbx + BN_K], r15
    # even out, right to left: move cells right while that evens the loads
    lea r14, [r15 - 1]                      # j
7:  cmp r14, 1
    jl 8f
    lea r11, [r14 - 1]                      # a = j - 1
71: mov rcx, qword ptr [r8 + r11 * 8]
    mov rdx, qword ptr [r9 + r11 * 8]
    mov rax, rdx
    sub rax, rcx
    cmp rax, 1
    jbe 79f
    lea rax, [rdx - 1]                      # left's last cell
    shl rax, 4
    mov rax, qword ptr [r12 + rax + 8]
    COST rsi, rax                           # its cost
    mov rdi, rsi                            # cost moving right
    cmp qword ptr [rbx + BN_SEP], 0
    je 72f
    mov rax, rdx
    shl rax, 4
    mov rax, qword ptr [r12 + rax + 8]
    COST rdi, rax
72: mov rax, qword ptr [r10 + r14 * 8]
    add rax, rdi                            # new right load
    mov rcx, qword ptr [r10 + r11 * 8]
    sub rcx, rsi                            # new left load
    cmp rax, qword ptr [rbx + BN_CAPB]
    ja 79f
    cmp rax, rcx
    ja 79f
    mov qword ptr [r10 + r14 * 8], rax
    mov qword ptr [r10 + r11 * 8], rcx
    dec qword ptr [r9 + r11 * 8]
    dec qword ptr [r8 + r14 * 8]
    jmp 71b
79: dec r14
    jmp 7b
8:  mov eax, SQ_OK
    LEAVE
90: mov eax, SQ_CORRUPT
    LEAVE
92: mov eax, SQ_NOMEM
    LEAVE

# err bw_write_pages(ctx, fr) — page numbers (old ones reused, extra ones
# allocated or freed), then every new page composed
#   rbx ctx, r12 fr, r13 new page numbers, r14 i, r15 G's entries
.p2align 4
bw_write_pages:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, qword ptr [r12 + BN_NEWP]
    xor r14d, r14d
1:  cmp r14, qword ptr [r12 + BN_K]
    jae 3f
    cmp r14, qword ptr [r12 + BN_NOLD]
    jae 2f
    mov rax, qword ptr [r12 + r14 * 8 + BN_OLD]
    mov qword ptr [r13 + r14 * 8], rax
    inc r14
    jmp 1b
2:  mov rdi, qword ptr [rbx + BW_PAGER]
    call _pager_alloc_page
    test rcx, rcx
    jnz 92f
    mov qword ptr [r13 + r14 * 8], rax
    inc r14
    jmp 1b
3:  cmp r14, qword ptr [r12 + BN_NOLD]      # fewer pages than before: free the rest
    jae 4f
    mov rdi, qword ptr [rbx + BW_PAGER]
    mov rsi, qword ptr [r12 + r14 * 8 + BN_OLD]
    call _pager_free_page
    test rax, rax
    jnz 9f
    inc r14
    jmp 3b
4:  xor r14d, r14d
    mov r15, qword ptr [r12 + BN_G]
    add r15, CS_ARR
5:  cmp r14, qword ptr [r12 + BN_K]
    jae 8f
    mov rcx, qword ptr [r12 + BN_START]
    mov rcx, qword ptr [rcx + r14 * 8]      # first cell
    mov r8, qword ptr [r12 + BN_END]
    mov r8, qword ptr [r8 + r14 * 8]        # one past the last
    xor r9d, r9d                            # right child
    test byte ptr [r12 + BN_TYPE], 8
    jnz 6f
    mov r9, qword ptr [r12 + BN_R]
    mov rax, qword ptr [r12 + BN_K]
    dec rax
    cmp r14, rax
    jae 6f
    mov rax, r8                             # the separator's child
    shl rax, 4
    mov rax, qword ptr [r15 + rax]
    mov r9d, dword ptr [rax]
    bswap r9d
6:  sub r8, rcx
    shl rcx, 4
    add rcx, r15
    mov rdi, rbx
    mov rsi, qword ptr [r13 + r14 * 8]
    mov rdx, qword ptr [r12 + BN_TYPE]
    call bw_compose
    test rax, rax
    jnz 9f
    inc r14
    jmp 5b
8:  mov eax, SQ_OK
9:  LEAVE
92: mov rax, rcx
    LEAVE

# (cs, err) bw_parent_list(ctx, fr) — the parent's new cells: the window's
# old dividers replaced by the new ones, the pointer past the window
# pointing at the last new page
#   rbx ctx, r12 fr, r13 the parent's cells, r14 NP, r15 j;
#   [rsp] G's entries, [8] left page, [16] rowid / separator ptr,
#   [24] new cell / separator size, [32] new cell
.p2align 4
bw_parent_list:
    ENTER 48
    mov rbx, rdi
    mov r12, rsi
    mov r13, qword ptr [r12 + BN_PCS]
    mov rsi, qword ptr [r13 + CS_N]
    add rsi, qword ptr [r12 + BN_K]
    mov rdx, qword ptr [r13 + CS_TYPE]
    call bw_cs_new                          # rdi = ctx
    test rax, rax
    jz 92f
    mov r14, rax                            # NP
    mov rax, qword ptr [r13 + CS_RIGHT]
    mov qword ptr [r14 + CS_RIGHT], rax
    mov rdx, qword ptr [r12 + BN_FIRST]     # cells before the window
    mov qword ptr [r14 + CS_N], rdx
    lea rdi, [r14 + CS_ARR]
    lea rsi, [r13 + CS_ARR]
    shl rdx, 4
    call _sq_copy
    xor r15d, r15d                          # j
    mov rax, qword ptr [r12 + BN_G]
    add rax, CS_ARR
    mov qword ptr [rsp], rax
1:  mov rax, qword ptr [r12 + BN_K]
    dec rax
    cmp r15, rax
    jae 6f
    mov rax, qword ptr [r12 + BN_NEWP]
    mov rax, qword ptr [rax + r15 * 8]
    mov qword ptr [rsp + 8], rax            # left page
    mov rax, qword ptr [r12 + BN_END]
    mov rax, qword ptr [rax + r15 * 8]      # separator index / one past the page
    cmp qword ptr [r12 + BN_TYPE], BTP_LEAF_TABLE
    jne 2f
    dec rax                                 # table leaf: the left page's last rowid
    shl rax, 4
    add rax, qword ptr [rsp]
    mov rdi, qword ptr [rax]
    call rowid13
    mov qword ptr [rsp + 16], rax
    mov rdi, rbx
    mov esi, 16
    call bw_alloc
    test rax, rax
    jz 92f
    mov qword ptr [rsp + 24], rax
    mov ecx, dword ptr [rsp + 8]
    bswap ecx
    mov dword ptr [rax], ecx
    lea rdi, [rax + 4]
    mov rsi, qword ptr [rsp + 16]
    call _sq_put_varint
    lea rdx, [rax + 4]
    mov rdi, r14
    mov rsi, qword ptr [rsp + 24]
    call cs_append
    jmp 5f
2:  shl rax, 4                              # the separator cell
    add rax, qword ptr [rsp]
    mov rcx, qword ptr [rax]
    mov qword ptr [rsp + 16], rcx           # ptr
    mov rcx, qword ptr [rax + 8]
    mov qword ptr [rsp + 24], rcx           # len
    cmp qword ptr [r12 + BN_TYPE], BTP_LEAF_INDEX
    jne 3f
    mov rdi, rbx                            # leaf index: child pointer in front
    mov rsi, qword ptr [rsp + 24]
    add rsi, 4
    call bw_alloc
    test rax, rax
    jz 92f
    mov qword ptr [rsp + 32], rax
    mov ecx, dword ptr [rsp + 8]
    bswap ecx
    mov dword ptr [rax], ecx
    lea rdi, [rax + 4]
    mov rsi, qword ptr [rsp + 16]
    mov rdx, qword ptr [rsp + 24]
    call _sq_copy
    mov rdi, r14
    mov rsi, qword ptr [rsp + 32]
    mov rdx, qword ptr [rsp + 24]
    add rdx, 4
    call cs_append
    jmp 5f
3:  mov rdi, rbx                            # interior: child pointer replaced
    mov rsi, qword ptr [rsp + 24]
    call bw_alloc
    test rax, rax
    jz 92f
    mov qword ptr [rsp + 32], rax
    mov ecx, dword ptr [rsp + 8]
    bswap ecx
    mov dword ptr [rax], ecx
    lea rdi, [rax + 4]
    mov rsi, qword ptr [rsp + 16]
    add rsi, 4
    mov rdx, qword ptr [rsp + 24]
    sub rdx, 4
    call _sq_copy
    mov rdi, r14
    mov rsi, qword ptr [rsp + 32]
    mov rdx, qword ptr [rsp + 24]
    call cs_append
5:  inc r15
    jmp 1b
6:  mov rax, qword ptr [r12 + BN_NEWP]      # after the window
    mov rcx, qword ptr [r12 + BN_K]
    mov rax, qword ptr [rax + rcx * 8 - 8]  # the last new page
    mov r15, qword ptr [r12 + BN_FIRST]
    add r15, qword ptr [r12 + BN_NOLD]
    dec r15                                 # index of the window's last child
    cmp r15, qword ptr [r13 + CS_N]
    jb 7f
    mov qword ptr [r14 + CS_RIGHT], rax
    jmp 8f
7:  mov rcx, r15                            # its cell now points at the last new page
    shl rcx, 4
    mov rcx, qword ptr [r13 + rcx + CS_ARR]
    bswap eax
    mov dword ptr [rcx], eax
71: cmp r15, qword ptr [r13 + CS_N]
    jae 8f
    mov rax, r15
    shl rax, 4
    add rax, r13
    mov rsi, qword ptr [rax + CS_ARR]
    mov rdx, qword ptr [rax + CS_ARR + 8]
    mov rdi, r14
    call cs_append
    inc r15
    jmp 71b
8:  mov rax, r14
    mov edx, SQ_OK
    LEAVE
92: xor eax, eax
    mov edx, SQ_NOMEM
    LEAVE

# ---------------------------------------------------------------------------
#  descent and comparison
# ---------------------------------------------------------------------------

# (ptr, len, err) bw_payload(ctx, type, cell, avail) — a cell's whole
# payload: in place, or assembled into BW_PBUF when it overflows
#   rbx ctx, r12 type, r13 position, r14 end of what is readable, r15 P;
#   [rsp] local, [8] next overflow page, [16] write position, [24] remaining
.p2align 4
bw_payload:
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    lea r14, [rdx + rcx]
    cmp r12, BTP_INTERIOR_INDEX
    jne 1f
    add r13, 4
1:  mov rsi, r14
    sub rsi, r13
    jbe 90f
    mov rdi, r13
    call _sq_varint
    test rdx, rdx
    jz 90f
    add r13, rdx
    mov r15, rax                            # P
    shr rax, 31
    jnz 90f
    cmp r12, BTP_LEAF_TABLE
    jne 2f
    mov rsi, r14
    sub rsi, r13
    jbe 90f
    mov rdi, r13
    call _sq_varint
    test rdx, rdx
    jz 90f
    add r13, rdx
2:  mov rdi, qword ptr [rbx + BW_U]
    mov rsi, r12
    mov rdx, r15
    call bw_local
    mov qword ptr [rsp], rax                # local
    lea rcx, [r13 + rax]
    cmp rcx, r14
    ja 90f
    cmp rax, r15
    jb 3f
    mov rax, r13
    mov rdx, r15
    mov ecx, SQ_OK
    LEAVE
3:  add rcx, 4
    cmp rcx, r14
    ja 90f
    mov ecx, dword ptr [r13 + rax]          # first overflow page
    bswap ecx
    mov qword ptr [rsp + 8], rcx
    cmp qword ptr [rbx + BW_PBCAP], r15
    jae 4f
    mov rdi, qword ptr [rbx + BW_PBUF]
    call _heap_free
    mov qword ptr [rbx + BW_PBUF], 0
    mov qword ptr [rbx + BW_PBCAP], 0
    mov rdi, r15
    call _heap_alloc
    test rax, rax
    jz 91f
    mov qword ptr [rbx + BW_PBUF], rax
    mov qword ptr [rbx + BW_PBCAP], r15
4:  mov rdi, qword ptr [rbx + BW_PBUF]
    mov rsi, r13
    mov rdx, qword ptr [rsp]
    call _sq_copy
    mov qword ptr [rsp + 16], rax           # write position
    mov rax, r15
    sub rax, qword ptr [rsp]
    mov qword ptr [rsp + 24], rax           # remaining
5:  cmp qword ptr [rsp + 24], 0
    je 8f
    mov rsi, qword ptr [rsp + 8]
    cmp rsi, 2
    jb 90f
    mov rdi, qword ptr [rbx + BW_PAGER]
    cmp rsi, qword ptr [rdi + PG_NPAGES]
    ja 90f
    call _pager_get
    test rdx, rdx
    jnz 92f
    mov ecx, dword ptr [rax]
    bswap ecx
    mov qword ptr [rsp + 8], rcx
    lea rsi, [rax + 4]
    mov rdx, qword ptr [rbx + BW_U]
    sub rdx, 4
    mov rcx, qword ptr [rsp + 24]
    cmp rcx, rdx
    jae 0f
    mov rdx, rcx
0:  sub qword ptr [rsp + 24], rdx
    mov rdi, qword ptr [rsp + 16]
    call _sq_copy
    mov qword ptr [rsp + 16], rax
    jmp 5b
8:  mov rax, qword ptr [rbx + BW_PBUF]
    mov rdx, r15
    mov ecx, SQ_OK
    LEAVE
90: mov ecx, SQ_CORRUPT
    jmp 99f
91: mov ecx, SQ_NOMEM
    jmp 99f
92: mov rcx, rdx
99: xor eax, eax
    xor edx, edx
    LEAVE

# (c, err) bw_cmp(ctx, level*) — the level's current cell against the key:
# -1 / 0 / 1 (table: rowid vs BW_ROWID; index: record vs BW_KEY)
#   rbx ctx, r12 level, r13 page
.p2align 4
bw_cmp:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov rdi, qword ptr [rbx + BW_PAGER]
    mov esi, dword ptr [r12 + CL_PGNO]
    call _pager_get
    test rdx, rdx
    jnz 91f
    mov r13, rax
    cmp qword ptr [rbx + BW_KIND], BT_TABLE
    jne 2f
    mov rdi, rax
    mov rsi, r12
    mov rdx, qword ptr [rbx + BW_U]
    call _btc_cell_rowid
    test rdx, rdx
    jnz 91f
    xor ecx, ecx
    mov rdx, -1
    cmp rax, qword ptr [rbx + BW_ROWID]
    setg cl
    cmovl rcx, rdx
    mov rax, rcx
    mov edx, SQ_OK
    LEAVE
2:  mov rdi, rax
    mov rsi, r12
    mov rdx, qword ptr [rbx + BW_U]
    call _btc_cell_off
    test rdx, rdx
    jnz 91f
    mov rcx, qword ptr [rbx + BW_U]
    sub rcx, rax
    lea rdx, [r13 + rax]
    mov esi, dword ptr [r12 + CL_TYPE]
    mov rdi, rbx
    call bw_payload
    test rcx, rcx
    jnz 92f
    mov rdi, rax
    mov rsi, rdx
    mov rdx, qword ptr [rbx + BW_KEY]
    mov rcx, qword ptr [rbx + BW_NKEY]
    mov r8, qword ptr [rbx + BW_KI]
    call _rec_compare
    LEAVE
91: xor eax, eax
    LEAVE
92: xor eax, eax
    mov rdx, rcx
    LEAVE

# (err, exact) bw_descend(ctx) — from the root to where the key goes: a
# leaf with CL_IDX = the first entry >= the key, or (index trees) the
# level holding an equal entry. exact = an equal entry is there.
#   rbx ctx, r12 cur, r13 level, r14 lo, r15 hi; [rsp] mid, [8] exact, [16] n
.p2align 4
bw_descend:
    ENTER 32
    mov rbx, rdi
    mov r12, qword ptr [rbx + BW_CUR]
    mov rdi, r12
    call _btc_root
    test rax, rax
    jnz 9f
    mov rax, qword ptr [r12 + CUR_KIND]
    cmp rax, qword ptr [rbx + BW_KIND]
    jne 93f
1:  TOP r13, r12
    xor r14d, r14d                          # lo
    mov r15d, dword ptr [r13 + CL_N]        # hi
    mov qword ptr [rsp + 16], r15
2:  cmp r14, r15
    jae 4f
    lea rax, [r14 + r15]
    shr rax, 1
    mov qword ptr [rsp], rax
    mov dword ptr [r13 + CL_IDX], eax
    mov rdi, rbx
    mov rsi, r13
    call bw_cmp
    test rdx, rdx
    jnz 91f
    test eax, eax
    jns 3f
    mov r14, qword ptr [rsp]
    inc r14
    jmp 2b
3:  mov r15, qword ptr [rsp]
    jmp 2b
4:  mov dword ptr [r13 + CL_IDX], r14d
    mov qword ptr [rsp + 8], 0              # exact
    cmp r14, qword ptr [rsp + 16]
    jae 5f
    mov rdi, rbx
    mov rsi, r13
    call bw_cmp
    test rdx, rdx
    jnz 91f
    xor ecx, ecx
    test eax, eax
    sete cl
    mov qword ptr [rsp + 8], rcx
5:  test byte ptr [r13 + CL_TYPE], 8
    jnz 8f                                  # a leaf
    cmp qword ptr [rbx + BW_KIND], BT_INDEX
    jne 6f
    cmp qword ptr [rsp + 8], 0
    jne 8f                                  # index: equal entry on this interior page
6:  mov rdi, r12
    call _btc_child
    test rdx, rdx
    jnz 91f
    mov rdi, r12
    mov rsi, rax
    call _btc_push
    test rax, rax
    jnz 9f
    jmp 1b
8:  mov eax, SQ_OK
    mov rdx, qword ptr [rsp + 8]
    LEAVE
91: mov rax, rdx
9:  xor edx, edx
    LEAVE
93: mov eax, SQ_MISUSE
    jmp 9b

# ---------------------------------------------------------------------------
#  public: insert / delete
# ---------------------------------------------------------------------------

# err _bt_insert(cur, rowid, data, len) — table b-tree; replaces an
# existing rowid; afterwards the cursor is on the new entry
#   rbx ctx (BW_*, = rsp), r12 cur, r13 rowid, r14 data / cell,
#   r15 len / cell size; [BW_SIZE] exact, [+8] top level, [+16] cs, [+24] idx
.equ BI_EXACT, BW_SIZE
.equ BI_LEVEL, BW_SIZE + 8
.equ BI_CS,    BW_SIZE + 16
.equ BI_IDX,   BW_SIZE + 24
FN _bt_insert
    ENTER (BW_SIZE + 32)
    mov rbx, rsp
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov rdi, rbx
    mov rsi, r12
    call bw_init
    mov rax, qword ptr [rbx + BW_PAGER]
    cmp qword ptr [rax + PG_TXN], 0
    je 93f
    mov qword ptr [rbx + BW_KIND], BT_TABLE
    mov qword ptr [rbx + BW_ROWID], r13
    mov rdi, rbx
    call bw_descend
    test rax, rax
    jnz 90f
    mov qword ptr [rbx + BI_EXACT], rdx     # exact
    mov rdi, rbx
    mov esi, BTP_LEAF_TABLE
    mov rdx, r13
    mov rcx, r14
    mov r8, r15
    call bw_make_cell
    test rcx, rcx
    jnz 92f
    mov r14, rax
    mov r15, rdx
    TOP rax, r12
    mov qword ptr [rbx + BI_LEVEL], rax
    mov rdi, rbx
    mov esi, dword ptr [rax + CL_PGNO]
    mov edx, 1
    call bw_load
    test rdx, rdx
    jnz 91f
    mov qword ptr [rbx + BI_CS], rax
    mov rcx, qword ptr [rbx + BI_LEVEL]
    mov ecx, dword ptr [rcx + CL_IDX]
    mov qword ptr [rbx + BI_IDX], rcx
    cmp qword ptr [rbx + BI_EXACT], 0
    je 1f
    shl rcx, 4                              # replace: the old cell's chain goes
    mov rdx, qword ptr [rax + rcx + CS_ARR]
    mov rdi, rbx
    mov esi, BTP_LEAF_TABLE
    call bw_free_cell_ovfl
    test rax, rax
    jnz 90f
    mov rax, qword ptr [rbx + BI_CS]
    mov rcx, qword ptr [rbx + BI_IDX]
    shl rcx, 4
    mov qword ptr [rax + rcx + CS_ARR], r14
    mov qword ptr [rax + rcx + CS_ARR + 8], r15
    jmp 2f
1:  xor edx, edx
    cmp rcx, qword ptr [rax + CS_N]
    sete dl
    mov qword ptr [rbx + BW_APPEND], rdx
    mov rdi, rax
    mov rsi, rcx
    mov rdx, r14
    mov rcx, r15
    call cs_insert
2:  mov rdi, rbx
    mov rsi, qword ptr [r12 + CUR_DEPTH]
    mov rdx, qword ptr [rbx + BI_CS]
    call bw_balance
    test rax, rax
    jnz 90f
    mov rdi, rbx
    call bw_done
    mov rdi, r12
    mov rsi, r13
    call _bt_seek_rowid
    jmp 99f
91: mov rax, rdx
    jmp 90f
92: mov rax, rcx
    jmp 90f
93: mov eax, SQ_MISUSE
90: mov r13, rax
    mov rdi, rbx
    call bw_done
    mov qword ptr [r12 + CUR_STATE], 0
    mov rax, r13
99: LEAVE

# (slots, n, err) bw_key_slots(ctx, rec, len) — a record decoded into pool
# slots (pointing into rec)
#   rbx ctx, r12 rec, r13 len, r14 n, r15 slots
.p2align 4
bw_key_slots:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, r12
    mov rsi, r13
    xor edx, edx
    xor ecx, ecx
    xor r8d, r8d
    call _rec_decode                        # count the fields
    test rdx, rdx
    jnz 91f
    mov r14, rax
    imul rsi, rax, SLOT_SIZE
    add rsi, SLOT_SIZE
    mov rdi, rbx
    call bw_alloc
    test rax, rax
    jz 92f
    mov r15, rax
    mov rdi, r12
    mov rsi, r13
    mov rdx, r15
    mov rcx, r14
    xor r8d, r8d
    call _rec_decode
    test rdx, rdx
    jnz 91f
    mov rax, r15
    mov rdx, r14
    mov ecx, SQ_OK
    LEAVE
91: mov rcx, rdx
    jmp 99f
92: mov ecx, SQ_NOMEM
99: xor eax, eax
    xor edx, edx
    LEAVE

# err _bt_insert_index(cur, rec, len, nkey, keyinfo) — index / WITHOUT
# ROWID b-tree; an entry equal on the first nkey fields (0 = all) is
# replaced; afterwards the cursor is on the new entry
#   rbx ctx (BW_*, = rsp), r12 cur, r13 rec / cell, r14 len / cell size,
#   r15 nkey / exact; [BW_SIZE] top level, [+8] cs, [+16] idx,
#   [+24] the entry (CS slot), [+32] keyinfo / new interior cell
.equ BX_LEVEL, BW_SIZE
.equ BX_CS,    BW_SIZE + 8
.equ BX_IDX,   BW_SIZE + 16
.equ BX_ENTRY, BW_SIZE + 24
.equ BX_TMP,   BW_SIZE + 32
FN _bt_insert_index
    ENTER (BW_SIZE + 48)
    mov rbx, rsp
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov qword ptr [rbx + BX_TMP], r8
    mov rdi, rbx
    mov rsi, r12
    call bw_init
    mov rax, qword ptr [rbx + BW_PAGER]
    cmp qword ptr [rax + PG_TXN], 0
    je 93f
    mov qword ptr [rbx + BW_KIND], BT_INDEX
    mov rax, qword ptr [rbx + BX_TMP]
    mov qword ptr [rbx + BW_KI], rax
    mov rdi, rbx
    mov rsi, r13
    mov rdx, r14
    call bw_key_slots
    test rcx, rcx
    jnz 92f
    mov qword ptr [rbx + BW_KEY], rax
    test r15, r15
    jz 1f
    cmp r15, rdx
    jae 1f
    mov rdx, r15
1:  mov qword ptr [rbx + BW_NKEY], rdx
    mov rdi, rbx
    call bw_descend
    test rax, rax
    jnz 90f
    mov r15, rdx                            # exact
    mov rdi, rbx
    mov esi, BTP_LEAF_INDEX
    xor edx, edx
    mov rcx, r13
    mov r8, r14
    call bw_make_cell
    test rcx, rcx
    jnz 92f
    mov r13, rax                            # cell
    mov r14, rdx
    TOP rax, r12
    mov qword ptr [rbx + BX_LEVEL], rax
    mov rdi, rbx
    mov esi, dword ptr [rax + CL_PGNO]
    mov edx, 1
    call bw_load
    test rdx, rdx
    jnz 91f
    mov qword ptr [rbx + BX_CS], rax
    mov rcx, qword ptr [rbx + BX_LEVEL]
    mov ecx, dword ptr [rcx + CL_IDX]
    mov qword ptr [rbx + BX_IDX], rcx
    test r15, r15
    jz 3f
    shl rcx, 4                              # replace in place
    lea rcx, [rax + rcx + CS_ARR]
    mov qword ptr [rbx + BX_ENTRY], rcx
    mov rdx, qword ptr [rcx]
    mov rsi, qword ptr [rax + CS_TYPE]
    mov rdi, rbx
    call bw_free_cell_ovfl
    test rax, rax
    jnz 90f
    mov rax, qword ptr [rbx + BX_CS]
    test byte ptr [rax + CS_TYPE], 8
    jz 2f
    mov rcx, qword ptr [rbx + BX_ENTRY]
    mov qword ptr [rcx], r13
    mov qword ptr [rcx + 8], r14
    jmp 4f
2:  mov rdi, rbx                            # interior: keep its child pointer
    lea rsi, [r14 + 4]
    call bw_alloc
    test rax, rax
    jz 94f
    mov qword ptr [rbx + BX_TMP], rax
    mov rcx, qword ptr [rbx + BX_ENTRY]
    mov rcx, qword ptr [rcx]
    mov ecx, dword ptr [rcx]
    mov dword ptr [rax], ecx
    lea rdi, [rax + 4]
    mov rsi, r13
    mov rdx, r14
    call _sq_copy
    add r14, 4
    mov rcx, qword ptr [rbx + BX_ENTRY]
    mov rax, qword ptr [rbx + BX_TMP]
    mov qword ptr [rcx], rax
    mov qword ptr [rcx + 8], r14
    jmp 4f
3:  mov rdi, rax                            # rax cs, rcx idx
    mov rsi, rcx
    mov rdx, r13
    mov rcx, r14
    call cs_insert
4:  mov rdi, rbx
    mov rsi, qword ptr [r12 + CUR_DEPTH]
    mov rdx, qword ptr [rbx + BX_CS]
    call bw_balance
    test rax, rax
    jnz 90f
    mov rdi, r12                            # reposition (the key slots are in the pool)
    mov rsi, qword ptr [rbx + BW_KEY]
    mov rdx, qword ptr [rbx + BW_NKEY]
    mov rcx, qword ptr [rbx + BW_KI]
    call _bt_seek_index
    mov r13, rax
    mov rdi, rbx
    call bw_done
    mov rax, r13
    jmp 99f
91: mov rax, rdx
    jmp 90f
92: mov rax, rcx
    jmp 90f
93: mov eax, SQ_MISUSE
    jmp 90f
94: mov eax, SQ_NOMEM
90: mov r13, rax
    mov rdi, rbx
    call bw_done
    mov qword ptr [r12 + CUR_STATE], 0
    mov rax, r13
99: LEAVE

# err _bt_delete(cur, keyinfo) — the entry the cursor is on; afterwards
# the cursor is on the following entry (CUR_STATE 1) or at eof (0)
#   rbx ctx (BW_*, = rsp), r12 cur, r13 level, r14 idx, r15 the page's cells;
#   [BW_SIZE] the entry (CS slot), [+8] payload / predecessor cell,
#   [+16] its size, [+24] keyinfo / key copy / new cell,
#   [+32] the interior entry's chain (first, count)
.equ BD_ENTRY, BW_SIZE
.equ BD_PTR,   BW_SIZE + 8
.equ BD_LEN,   BW_SIZE + 16
.equ BD_TMP,   BW_SIZE + 24
.equ BD_CHAIN, BW_SIZE + 32
FN _bt_delete
    ENTER (BW_SIZE + 48)
    mov rbx, rsp
    mov r12, rdi
    mov qword ptr [rbx + BD_TMP], rsi
    mov rdi, rbx
    mov rsi, r12
    call bw_init
    mov rax, qword ptr [rbx + BD_TMP]
    mov qword ptr [rbx + BW_KI], rax
    mov rax, qword ptr [rbx + BW_PAGER]
    cmp qword ptr [rax + PG_TXN], 0
    je 93f
    cmp qword ptr [r12 + CUR_STATE], 0
    je 93f
    mov rax, qword ptr [r12 + CUR_KIND]
    mov qword ptr [rbx + BW_KIND], rax
    TOP r13, r12
    mov r14d, dword ptr [r13 + CL_IDX]
    mov rdi, rbx
    mov esi, dword ptr [r13 + CL_PGNO]
    xor edx, edx
    call bw_load
    test rdx, rdx
    jnz 91f
    mov r15, rax                            # the page's cells
    mov rax, r14
    shl rax, 4
    lea rax, [r15 + rax + CS_ARR]
    mov qword ptr [rbx + BD_ENTRY], rax     # the entry
    cmp qword ptr [rbx + BW_KIND], BT_TABLE
    jne 20f
    # --- table: drop the cell, balance, seek the rowid again
    mov rax, qword ptr [r12 + CUR_ROWID]
    mov qword ptr [rbx + BW_ROWID], rax
    mov rax, qword ptr [rbx + BD_ENTRY]
    mov rdx, qword ptr [rax]
    mov rdi, rbx
    mov esi, BTP_LEAF_TABLE
    call bw_free_cell_ovfl
    test rax, rax
    jnz 90f
    mov rdi, r15
    mov rsi, r14
    call cs_remove
    mov rdi, rbx
    mov rsi, qword ptr [r12 + CUR_DEPTH]
    mov rdx, r15
    call bw_balance
    test rax, rax
    jnz 90f
    mov rdi, rbx
    call bw_done
    mov rdi, r12
    mov rsi, qword ptr [rbx + BW_ROWID]
    call _bt_seek_rowid
    jmp 99f
20: # --- index: keep a copy of the key (to find the place again)
    mov rax, qword ptr [rbx + BD_ENTRY]
    mov rdi, rbx
    mov rsi, qword ptr [r15 + CS_TYPE]
    mov rdx, qword ptr [rax]
    mov rcx, qword ptr [rax + 8]
    call bw_payload
    test rcx, rcx
    jnz 92f
    mov qword ptr [rbx + BD_PTR], rax
    mov qword ptr [rbx + BD_LEN], rdx
    mov rdi, rbx
    mov rsi, rdx
    call bw_alloc
    test rax, rax
    jz 94f
    mov qword ptr [rbx + BD_TMP], rax
    mov rdi, rax
    mov rsi, qword ptr [rbx + BD_PTR]
    mov rdx, qword ptr [rbx + BD_LEN]
    call _sq_copy
    mov rdi, rbx
    mov rsi, qword ptr [rbx + BD_TMP]
    mov rdx, qword ptr [rbx + BD_LEN]
    call bw_key_slots
    test rcx, rcx
    jnz 92f
    mov qword ptr [rbx + BW_KEY], rax
    mov qword ptr [rbx + BW_NKEY], rdx
    mov rsi, qword ptr [r15 + CS_TYPE]
    test sil, 8
    jz 30f
    mov rax, qword ptr [rbx + BD_ENTRY]     # a leaf entry: as for tables
    mov rdx, qword ptr [rax]
    mov rdi, rbx
    call bw_free_cell_ovfl
    test rax, rax
    jnz 90f
    mov rdi, r15
    mov rsi, r14
    call cs_remove
    mov rdi, rbx
    mov rsi, qword ptr [r12 + CUR_DEPTH]
    mov rdx, r15
    call bw_balance
    test rax, rax
    jnz 90f
    jmp 50f
30: # an interior entry: its predecessor (the largest entry of its left
    # subtree, on a leaf) takes its place. The chain is freed at the end:
    # the entry is still compared with while the leaf is balanced.
    mov rax, qword ptr [rbx + BD_ENTRY]
    mov rdi, qword ptr [rbx + BW_U]
    mov esi, BTP_INTERIOR_INDEX
    mov rdx, qword ptr [rax]
    call bw_ovfl_info
    mov qword ptr [rbx + BD_CHAIN], rax     # its chain
    mov qword ptr [rbx + BD_CHAIN + 8], rdx
    mov rdi, r12                            # down the left child, then right-most
    call _btc_child
    test rdx, rdx
    jnz 91f
    mov rdi, r12
    mov rsi, rax
    call _btc_push
    test rax, rax
    jnz 90f
31: TOP r13, r12
    test byte ptr [r13 + CL_TYPE], 8
    jnz 32f
    mov eax, dword ptr [r13 + CL_N]
    mov dword ptr [r13 + CL_IDX], eax
    mov rdi, r12
    call _btc_child
    test rdx, rdx
    jnz 91f
    mov rdi, r12
    mov rsi, rax
    call _btc_push
    test rax, rax
    jnz 90f
    jmp 31b
32: mov rdi, rbx
    mov esi, dword ptr [r13 + CL_PGNO]
    xor edx, edx
    call bw_load
    test rdx, rdx
    jnz 91f
    mov r15, rax
    mov rcx, qword ptr [r15 + CS_N]
    test rcx, rcx
    jz 95f
    dec rcx
    mov qword ptr [r15 + CS_N], rcx
    shl rcx, 4
    mov rax, qword ptr [r15 + rcx + CS_ARR] # the predecessor cell (pool copy)
    mov qword ptr [rbx + BD_PTR], rax
    mov rax, qword ptr [r15 + rcx + CS_ARR + 8]
    mov qword ptr [rbx + BD_LEN], rax
    mov rdi, rbx
    mov rsi, qword ptr [r12 + CUR_DEPTH]
    mov rdx, r15
    call bw_balance
    test rax, rax
    jnz 90f
    mov rdi, rbx                            # where is the entry now?
    call bw_descend
    test rax, rax
    jnz 90f
    test rdx, rdx
    jz 95f
    TOP r13, r12
    mov rdi, rbx
    mov esi, dword ptr [r13 + CL_PGNO]
    xor edx, edx
    call bw_load
    test rdx, rdx
    jnz 91f
    mov r15, rax
    mov eax, dword ptr [r13 + CL_IDX]
    shl rax, 4
    lea rax, [r15 + rax + CS_ARR]
    mov qword ptr [rbx + BD_ENTRY], rax
    test byte ptr [r15 + CS_TYPE], 8
    jz 33f
    mov rcx, qword ptr [rbx + BD_PTR]       # now on a leaf: the cell as it is
    mov qword ptr [rax], rcx
    mov rcx, qword ptr [rbx + BD_LEN]
    mov qword ptr [rax + 8], rcx
    jmp 34f
33: mov rdi, rbx                            # interior: its child pointer, then the cell
    mov rsi, qword ptr [rbx + BD_LEN]
    add rsi, 4
    call bw_alloc
    test rax, rax
    jz 94f
    mov qword ptr [rbx + BD_TMP], rax
    mov rcx, qword ptr [rbx + BD_ENTRY]
    mov rcx, qword ptr [rcx]
    mov ecx, dword ptr [rcx]
    mov dword ptr [rax], ecx
    lea rdi, [rax + 4]
    mov rsi, qword ptr [rbx + BD_PTR]
    mov rdx, qword ptr [rbx + BD_LEN]
    call _sq_copy
    mov rcx, qword ptr [rbx + BD_ENTRY]
    mov rax, qword ptr [rbx + BD_TMP]
    mov qword ptr [rcx], rax
    mov rax, qword ptr [rbx + BD_LEN]
    add rax, 4
    mov qword ptr [rcx + 8], rax
34: mov rdi, rbx
    mov rsi, qword ptr [r12 + CUR_DEPTH]
    mov rdx, r15
    call bw_balance
    test rax, rax
    jnz 90f
    mov rdi, rbx
    mov rsi, qword ptr [rbx + BD_CHAIN]
    mov rdx, qword ptr [rbx + BD_CHAIN + 8]
    call bw_free_chain
    test rax, rax
    jnz 90f
50: mov rdi, r12                            # on the entry after the deleted one
    mov rsi, qword ptr [rbx + BW_KEY]
    mov rdx, qword ptr [rbx + BW_NKEY]
    mov rcx, qword ptr [rbx + BW_KI]
    call _bt_seek_index
    mov r13, rax
    mov rdi, rbx
    call bw_done
    mov rax, r13
    jmp 99f
91: mov rax, rdx
    jmp 90f
92: mov rax, rcx
    jmp 90f
93: mov eax, SQ_MISUSE
    jmp 90f
94: mov eax, SQ_NOMEM
    jmp 90f
95: mov eax, SQ_CORRUPT
90: mov r13, rax
    mov rdi, rbx
    call bw_done
    mov qword ptr [r12 + CUR_STATE], 0
    mov rax, r13
99: LEAVE

# (rowid, err) _bt_new_rowid(cur) — max rowid + 1 (1 when empty); at the
# largest rowid, random free ones as SQLite (SQ_FULL after 100 tries)
#   rbx cur, r12 rowid, r13 tries left; [rsp] random bytes
FN _bt_new_rowid
    ENTER 16
    mov rbx, rdi
    call _bt_last
    test rax, rax
    jnz 91f
    mov r12d, 1
    test rdx, rdx
    jnz 8f
    mov r12, qword ptr [rbx + CUR_ROWID]
    mov rax, 0x7fffffffffffffff
    cmp r12, rax
    je 2f
    inc r12
    jmp 8f
2:  mov r13d, 100
3:  test r13, r13
    jz 92f
    dec r13
    mov rdi, rsp
    mov esi, 8
    call _random_bytes
    mov r12, qword ptr [rsp]
    mov rax, 0x3fffffffffffffff
    and r12, rax
    inc r12
    mov rdi, rbx
    mov rsi, r12
    call _bt_seek_rowid                     # (err, eof, exact)
    test rax, rax
    jnz 91f
    test rcx, rcx
    jnz 3b
8:  mov rax, r12
    mov edx, SQ_OK
    LEAVE
91: mov rdx, rax
    xor eax, eax
    LEAVE
92: xor eax, eax
    mov edx, SQ_FULL
    LEAVE

# ---------------------------------------------------------------------------
#  public: whole trees
# ---------------------------------------------------------------------------

# (root, err) _bt_create_table(pager, kind) — an empty leaf root
#   rbx pager, r12 kind
FN _bt_create_table
    ENTER
    mov rbx, rdi
    mov r12, rsi
    cmp qword ptr [rbx + PG_TXN], 0
    je 93f
    call _pager_alloc_page                  # (pgno, page, err)
    test rcx, rcx
    jnz 92f
    mov ecx, BTP_LEAF_TABLE
    cmp r12, BT_TABLE
    je 1f
    mov ecx, BTP_LEAF_INDEX
1:  mov byte ptr [rdx], cl
    mov rcx, qword ptr [rbx + PG_USABLE]
    rol cx, 8
    mov word ptr [rdx + 5], cx
    mov edx, SQ_OK
    LEAVE
92: xor eax, eax
    mov rdx, rcx
    LEAVE
93: xor eax, eax
    mov edx, SQ_MISUSE
    LEAVE

# void bw_release(ctx, pool, pp, pe) — back to a pool mark: chunks
# allocated since are freed
#   rbx ctx, r12 pool, r13 pp, r14 pe
.p2align 4
bw_release:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
1:  mov rdi, qword ptr [rbx + BW_POOL]
    cmp rdi, r12
    je 2f
    test rdi, rdi
    jz 2f
    mov rax, qword ptr [rdi]
    mov qword ptr [rbx + BW_POOL], rax
    call _heap_free
    jmp 1b
2:  mov qword ptr [rbx + BW_PP], r13
    mov qword ptr [rbx + BW_PE], r14
    LEAVE

# (count, err) bw_free_tree(ctx, pgno, depth, keep) — frees the subtree's
# pages and overflow chains (the page itself too unless keep); count =
# entries (leaf cells + interior index cells). The page's cells are read
# into the pool, its children kept in a heap array, the pool released
# before descending (memory stays O(depth))
#   rbx ctx, r12 children (big-endian u32s), r13 cs, r14 count, r15 i;
#   [rsp] pgno, [8] depth, [16] keep, [24] type, [32] cell / cells,
#   [40..56] the pool mark
.p2align 4
bw_free_tree:
    ENTER 64
    mov rbx, rdi
    mov qword ptr [rsp], rsi
    mov qword ptr [rsp + 8], rdx
    mov qword ptr [rsp + 16], rcx
    cmp rdx, BT_MAX_DEPTH
    jae 90f
    mov rax, qword ptr [rbx + BW_POOL]      # pool mark
    mov qword ptr [rsp + 40], rax
    mov rax, qword ptr [rbx + BW_PP]
    mov qword ptr [rsp + 48], rax
    mov rax, qword ptr [rbx + BW_PE]
    mov qword ptr [rsp + 56], rax
    mov rdi, rbx
    xor edx, edx
    call bw_load                            # the cells (pool), checked
    test rdx, rdx
    jnz 91f
    mov r13, rax
    xor r14d, r14d                          # count
    mov rax, qword ptr [r13 + CS_TYPE]
    mov qword ptr [rsp + 24], rax
    cmp rax, BTP_INTERIOR_TABLE
    je 1f
    mov r14, qword ptr [r13 + CS_N]
1:  mov rdi, qword ptr [r13 + CS_N]         # children: n + 1 page numbers
    inc rdi
    shl rdi, 2
    call _heap_alloc
    test rax, rax
    jz 92f
    mov r12, rax
    xor r15d, r15d
2:  cmp r15, qword ptr [r13 + CS_N]
    jae 5f
    mov rax, r15
    shl rax, 4
    mov rdx, qword ptr [r13 + rax + CS_ARR] # cell
    mov qword ptr [rsp + 32], rdx
    cmp qword ptr [rsp + 24], BTP_INTERIOR_TABLE
    je 3f
    mov rdi, rbx                            # its overflow chain
    mov rsi, qword ptr [rsp + 24]
    call bw_free_cell_ovfl
    test rax, rax
    jnz 89f
3:  mov rdx, qword ptr [rsp + 32]           # its child (interior)
    mov eax, dword ptr [rdx]
    mov dword ptr [r12 + r15 * 4], eax
    inc r15
    jmp 2b
5:  mov eax, dword ptr [r13 + CS_RIGHT]
    bswap eax
    mov dword ptr [r12 + r15 * 4], eax
    mov rax, qword ptr [r13 + CS_N]
    mov qword ptr [rsp + 32], rax
    mov rdi, rbx
    mov rsi, qword ptr [rsp + 40]
    mov rdx, qword ptr [rsp + 48]
    mov rcx, qword ptr [rsp + 56]
    call bw_release
    test byte ptr [rsp + 24], 8
    jnz 6f
    xor r15d, r15d
51: cmp r15, qword ptr [rsp + 32]
    ja 6f
    mov rdi, rbx
    mov esi, dword ptr [r12 + r15 * 4]
    bswap esi
    mov rdx, qword ptr [rsp + 8]
    inc rdx
    xor ecx, ecx
    call bw_free_tree
    test rdx, rdx
    jnz 88f
    add r14, rax
    inc r15
    jmp 51b
6:  mov rdi, r12
    call _heap_free
    cmp qword ptr [rsp + 16], 0
    jne 8f
    mov rdi, qword ptr [rbx + BW_PAGER]
    mov rsi, qword ptr [rsp]
    call _pager_free_page
    test rax, rax
    jnz 9f
8:  mov rax, r14
    mov edx, SQ_OK
    LEAVE
88: mov rax, rdx
89: mov r15, rax
    mov rdi, r12
    call _heap_free
    mov rax, r15
    jmp 9f
92: mov eax, SQ_NOMEM
    jmp 9f
90: mov eax, SQ_CORRUPT
9:  mov rdx, rax
    xor eax, eax
    LEAVE
91: xor eax, eax                            # rdx = err
    LEAVE

# err _bt_drop_table(pager, root) — every page of the tree freed
#   rbx ctx (BW_*, = rsp), r12 pager, r13 root, r14 result
FN _bt_drop_table
    ENTER BW_SIZE
    mov rbx, rsp
    mov r12, rdi
    mov r13, rsi
    mov rdi, rbx
    mov rsi, r12
    call bw_init_pager
    mov r14d, SQ_MISUSE
    cmp qword ptr [r12 + PG_TXN], 0
    je 9f
    cmp r13, 2
    jb 9f
    mov r14d, SQ_CORRUPT
    cmp r13, qword ptr [r12 + PG_NPAGES]
    ja 9f
    mov rdi, rbx
    mov rsi, r13
    xor edx, edx
    xor ecx, ecx
    call bw_free_tree
    mov r14, rdx
9:  mov rdi, rbx
    call bw_done
    mov rax, r14
    LEAVE

# (count, err) _bt_clear_table(pager, root) — every page but the root freed;
# the root becomes an empty leaf of the same kind
#   rbx ctx (BW_*, = rsp), r12 pager, r13 root, r14 err, r15 count;
#   [BW_SIZE] the root's leaf type
FN _bt_clear_table
    ENTER (BW_SIZE + 16)
    mov rbx, rsp
    mov r12, rdi
    mov r13, rsi
    mov rdi, rbx
    mov rsi, r12
    call bw_init_pager
    xor r15d, r15d
    mov r14d, SQ_MISUSE
    cmp qword ptr [r12 + PG_TXN], 0
    je 9f
    mov r14d, SQ_CORRUPT
    test r13, r13
    jz 9f
    cmp r13, qword ptr [r12 + PG_NPAGES]
    ja 9f
    mov rdi, r12
    mov rsi, r13
    call _pager_get
    mov r14, rdx
    test rdx, rdx
    jnz 9f
    xor ecx, ecx
    cmp r13, 1
    jne 0f
    mov ecx, 100
0:  movzx eax, byte ptr [rax + rcx]
    or eax, 8                               # the leaf of its kind
    mov qword ptr [rbx + BW_SIZE], rax
    mov rdi, rbx
    mov rsi, r13
    xor edx, edx
    mov ecx, 1
    call bw_free_tree
    mov r14, rdx
    test rdx, rdx
    jnz 9f
    mov r15, rax
    mov rdi, rbx
    mov rsi, r13
    mov rdx, qword ptr [rbx + BW_SIZE]
    xor ecx, ecx
    xor r8d, r8d
    xor r9d, r9d
    call bw_compose
    mov r14, rax
9:  mov rdi, rbx
    call bw_done
    mov rax, r15
    mov rdx, r14
    LEAVE
