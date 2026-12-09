# ============================================================================
#  laravel __btw <db> <script|-> — hidden test hook for the storage write
#  layer (x86-64 port of WriteTest.arm64.s): runs a script of pager / b-tree
#  operations directly, without the SQL engine (tests/db/run.sh btw:* and
#  crash:*, and the scratch fuzzer). The database is opened read-write
#  (created if missing). One operation per line ('#' starts a comment):
#
#    pagesize N            _pager_set_page_size (before the first write)
#    begin | commit | rollback
#    spopen | sprelease L | sprollback L        savepoints (levels from 0)
#    table T               a table tree + its sqlite_schema row:
#                          CREATE TABLE T(a, b)
#    index I T [desc|nocase]   an index tree on T(a) (filled from T):
#                          CREATE INDEX I ON T(a [DESC | COLLATE NOCASE])
#    drop T                T's tree, its indexes' trees, their schema rows
#    clear T               T and its indexes emptied (_bt_clear_table)
#    ins T ROWID A BLEN    row (a = A, b = BLEN-byte blob) under ROWID,
#                          replacing an old one; every index of T kept in step
#    del T ROWID           (no-op when absent)
#    delrange T LO HI      every row with LO <= rowid <= HI, through the
#                          cursor left by _bt_delete on the following entry
#    uv N | appid N        user_version / application_id
#    count T               prints the rows of T (a full scan)
#    newrowid T            prints _bt_new_rowid
#    pause                 prints "paused", waits for a line on stdin (lock tests)
#
#  A: n (NULL), i:<int>, f:<16 hex digits> (IEEE bits), s:<text>,
#  S:<count>:<char> (the char repeated), x:<hex> (BLOB), X:<count>:<hh>
#  (BLOB, byte k = hh + k). Blob b: byte k = (rowid & 255) * 7 + k * 13.
#  Errors: "btw: line N: <message>" on stderr, exit 1 (an open transaction
#  is rolled back by closing the pager).
# ============================================================================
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
wt_args:  .quad 0, 0, 0, 0, 0, 0, 0, 0, 0, 0     # 5 tokens: ptr, len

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

# ARG n, rp, rl — token n of the current line (clobbers r11)
.macro ARG n, rp, rl
    LA r11, wt_args
    mov \rp, qword ptr [r11 + (\n * 16)]
    mov \rl, qword ptr [r11 + (\n * 16) + 8]
.endm

SECTION_TEXT

# int _btw_command(argc, argv)
#   rbx argv / line cursor, r12 buffer / end, r13 length / line start,
#   r14 line end
FN _btw_command
    ENTER
    cmp rdi, 4
    jl 97f
    mov rbx, rsi
    mov rdi, qword ptr [rbx + 16]
    mov esi, (PGF_READWRITE | PGF_CREATE)
    call _pager_open
    test rdx, rdx
    jnz 96f
    STG rax, wt_pager
    mov rdi, qword ptr [rbx + 24]
    LSTR rsi, "-"
    call _str_cmp_eq
    test rax, rax
    jz 1f
    xor edi, edi                            # stdin (phase M: heap, any size;
    call _fd_read_heap                      # was a 4 MiB BSS buffer)
    test rax, rax
    jz 97f
    jmp 3f
1:  mov rdi, qword ptr [rbx + 24]
    call _file_read_heap
    test rax, rax
    jz 97f
3:  mov rbx, rax                            # cursor
    lea r12, [rax + rdx]                    # end
4:  cmp rbx, r12
    jae 8f
    mov r13, rbx
5:  cmp rbx, r12
    jae 6f
    cmp byte ptr [rbx], 10
    je 6f
    inc rbx
    jmp 5b
6:  mov r14, rbx                            # line [r13, r14)
    inc rbx
    LDG rax, wt_line
    inc rax
    STG rax, wt_line
    call _arena_reset
    mov rdi, r13
    mov rsi, r14
    call wt_line_run
    test rax, rax
    jz 4b
    mov r13, rax                            # error message
    LSTR rdi, "btw: line "
    call _eprint_cstr
    LDG rdi, wt_line
    call wt_eprint_uint
    LSTR rdi, ": "
    call _eprint_cstr
    mov rdi, r13
    call _eprint_cstr
    LSTR rdi, "\n"
    call _eprint_cstr
    LDG rdi, wt_pager
    call _pager_close
    mov eax, 1
    LEAVE
8:  LDG rdi, wt_pager
    call _pager_close
    xor eax, eax
    LEAVE
96: mov rdi, rdx
    call _sq_errstr
    mov rbx, rax
    LSTR rdi, "btw: "
    call _eprint_cstr
    mov rdi, rbx
    call _eprint_cstr
    LSTR rdi, "\n"
    call _eprint_cstr
    mov eax, 1
    LEAVE
97: LSTR rdi, "Usage: laravel __btw <db> <script|->\n"
    call _eprint_cstr
    mov eax, 1
    LEAVE

# void wt_eprint_uint(n)
.p2align 4
wt_eprint_uint:
    sub rsp, 40
    mov rsi, rsp
    call _uint_to_str
    mov rdx, rax
    mov rsi, rsp
    mov edi, 2
    call _write_all
    add rsp, 40
    ret

# cstr|0 wt_line_run(start, end) — tokenizes and runs one line
#   rbx position, r12 end, r13 wt_args, r14 tokens, r15 operation table
.p2align 4
wt_line_run:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    LA r13, wt_args
    xor r14d, r14d                          # tokens
    xor eax, eax
    xor ecx, ecx
0:  mov qword ptr [r13 + rcx], rax
    add rcx, 8
    cmp rcx, 80
    jb 0b
1:  cmp rbx, r12                            # skip blanks
    jae 4f
    movzx eax, byte ptr [rbx]
    cmp eax, 32
    je 2f
    cmp eax, 9
    je 2f
    cmp eax, 13
    je 2f
    cmp eax, 35                             # '#': comment
    je 4f
    mov rcx, rbx
3:  inc rbx
    cmp rbx, r12
    jae 31f
    movzx eax, byte ptr [rbx]
    cmp eax, 32
    je 31f
    cmp eax, 9
    je 31f
    cmp eax, 13
    je 31f
    jmp 3b
31: cmp r14, 5
    jae 1b
    mov rdx, rbx
    sub rdx, rcx
    mov rax, r14
    shl rax, 4
    mov qword ptr [r13 + rax], rcx
    mov qword ptr [r13 + rax + 8], rdx
    inc r14
    jmp 1b
2:  inc rbx
    jmp 1b
4:  test r14, r14
    jz 8f
    LA r15, wt_ops
5:  mov rdx, qword ptr [r15]
    mov rbx, qword ptr [r15 + 8]
    add r15, 16
    test rdx, rdx
    jz 7f
    mov rdi, qword ptr [r13]
    mov rsi, qword ptr [r13 + 8]
    call _slice_eq_cstr
    test eax, eax
    jz 5b
    call rbx
    LEAVE
7:  LSTR rax, "unknown operation"
    LEAVE
8:  xor eax, eax
    LEAVE

# int64 wt_int(ptr, len) — leaf; signed decimal (clobbers rcx, rsi, rdi, r8)
.p2align 4
wt_int:
    xor eax, eax
    xor r8d, r8d                            # negative
    test rsi, rsi
    jz 3f
    cmp byte ptr [rdi], 45
    jne 1f
    mov r8d, 1
    inc rdi
    dec rsi
1:  test rsi, rsi
    jz 3f
    movzx ecx, byte ptr [rdi]
    inc rdi
    sub ecx, 48
    imul rax, rax, 10
    add rax, rcx
    dec rsi
    jmp 1b
3:  test r8, r8
    jz 4f
    neg rax
4:  ret

# uint64 wt_hex(ptr, len) — leaf (clobbers rcx, rdx, rsi, rdi)
.p2align 4
wt_hex:
    xor eax, eax
1:  test rsi, rsi
    jz 3f
    movzx ecx, byte ptr [rdi]
    inc rdi
    lea edx, [ecx - 48]
    cmp edx, 10
    jb 2f
    or ecx, 0x20
    lea edx, [ecx - 87]
2:  shl rax, 4
    or rax, rdx
    dec rsi
    jmp 1b
3:  ret

# cstr|0 wt_value(ptr, len, slot*) — a value token into a slot
#   rbx ptr, r12 len, r13 slot, r14 value text, r15 its length;
#   [rsp] kind char, [8] count, [16] buffer, [24] i, [32] type
.p2align 4
wt_value:
    ENTER 48
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov qword ptr [r13], 0
    mov qword ptr [r13 + 8], 0
    mov qword ptr [r13 + SLOT_B], 0
    test r12, r12
    jz 90f
    movzx eax, byte ptr [rbx]
    mov qword ptr [rsp], rax
    cmp eax, 110                            # n
    jne 1f
    xor eax, eax
    LEAVE
1:  cmp r12, 2
    jb 90f
    lea r14, [rbx + 2]
    lea r15, [r12 - 2]
    cmp qword ptr [rsp], 105                # i:
    jne 2f
    mov rdi, r14
    mov rsi, r15
    call wt_int
    mov qword ptr [r13], V_INT
    mov qword ptr [r13 + 8], rax
    xor eax, eax
    LEAVE
2:  cmp qword ptr [rsp], 102                # f:
    jne 3f
    mov rdi, r14
    mov rsi, r15
    call wt_hex
    mov qword ptr [r13], V_FLOAT
    mov qword ptr [r13 + 8], rax
    xor eax, eax
    LEAVE
3:  cmp qword ptr [rsp], 115                # s:
    jne 4f
    mov qword ptr [r13], V_STR
    mov qword ptr [r13 + 8], r14
    mov qword ptr [r13 + SLOT_B], r15
    xor eax, eax
    LEAVE
4:  cmp qword ptr [rsp], 120                # x:
    jne 5f
    mov rax, r15
    shr rax, 1
    mov qword ptr [rsp + 8], rax
    lea rdi, [rax + 1]
    call _arena_alloc
    test rax, rax
    jz 91f
    mov qword ptr [rsp + 16], rax
    mov qword ptr [rsp + 24], 0
41: mov rcx, qword ptr [rsp + 24]
    cmp rcx, qword ptr [rsp + 8]
    jae 42f
    lea rdi, [r14 + rcx * 2]
    mov esi, 2
    call wt_hex
    mov rcx, qword ptr [rsp + 24]
    mov rdx, qword ptr [rsp + 16]
    mov byte ptr [rdx + rcx], al
    inc qword ptr [rsp + 24]
    jmp 41b
42: mov qword ptr [r13], V_BLOB
    mov rax, qword ptr [rsp + 16]
    mov qword ptr [r13 + 8], rax
    mov rax, qword ptr [rsp + 8]
    mov qword ptr [r13 + SLOT_B], rax
    xor eax, eax
    LEAVE
5:  cmp qword ptr [rsp], 83                 # S:<count>:<char>
    je 6f
    cmp qword ptr [rsp], 88                 # X:<count>:<hh>
    jne 90f
6:  xor ecx, ecx                            # find the second ':'
61: cmp rcx, r15
    jae 90f
    cmp byte ptr [r14 + rcx], 58
    je 62f
    inc rcx
    jmp 61b
62: mov qword ptr [rsp + 24], rcx
    mov rdi, r14
    mov rsi, rcx
    call wt_int
    mov qword ptr [rsp + 8], rax            # count
    mov rcx, qword ptr [rsp + 24]
    lea r14, [r14 + rcx + 1]                # the char / hh
    sub r15, rcx
    dec r15
    lea rdi, [rax + 1]
    call _arena_alloc
    test rax, rax
    jz 91f
    mov qword ptr [rsp + 16], rax
    mov qword ptr [rsp + 32], V_STR
    cmp qword ptr [rsp], 83
    jne 63f
    movzx r8d, byte ptr [r14]
    jmp 64f
63: mov rdi, r14
    mov rsi, r15
    call wt_hex
    mov r8, rax
    mov qword ptr [rsp + 32], V_BLOB
64: xor ecx, ecx
    mov rdx, qword ptr [rsp + 16]
65: cmp rcx, qword ptr [rsp + 8]
    jae 66f
    mov byte ptr [rdx + rcx], r8b
    cmp qword ptr [rsp], 88
    jne 651f
    inc r8d
651: inc rcx
    jmp 65b
66: mov rax, qword ptr [rsp + 32]
    mov qword ptr [r13], rax
    mov qword ptr [r13 + 8], rdx
    mov rax, qword ptr [rsp + 8]
    mov qword ptr [r13 + SLOT_B], rax
    xor eax, eax
    LEAVE
90: LSTR rax, "bad value"
    LEAVE
91: LSTR rax, "out of memory"
    LEAVE

# (entry|0) wt_find(ptr, len, kind) — a schema entry of that kind
#   rbx ptr, r12 len, r13 kind
.p2align 4
wt_find:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    LDG rdi, wt_pager
    call _schema_get
    test rdx, rdx
    jnz 9f
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r12
    call _schema_find
    test rax, rax
    jz 8f
    cmp qword ptr [rax + SE_KIND], r13
    jne 9f
8:  LEAVE
9:  xor eax, eax
    LEAVE

# void wt_keyinfo(entry) — KEYINFO of index entry `entry` into wt_ki:
# one column, DESC / NOCASE from its SQL
#   rbx entry, r12 wt_ki, r13 sql, r14 its length, r15 i
.p2align 4
wt_keyinfo:
    ENTER
    mov rbx, rdi
    LA r12, wt_ki
    mov qword ptr [r12 + KI_N], 1
    mov qword ptr [r12 + KI_COLS], 0
    mov qword ptr [r12 + KI_COLS + 8], 0
    mov r13, qword ptr [rbx + SE_SQL]
    mov r14, qword ptr [rbx + SE_SQLLEN]
    test r13, r13
    jz 9f
    xor r15d, r15d
1:  lea rax, [r15 + 4]
    cmp rax, r14
    ja 9f
    lea rdi, [r13 + r15]
    mov esi, 4
    LSTR rdx, "DESC"
    call _slice_eq_cstr
    test eax, eax
    jz 2f
    mov qword ptr [r12 + KI_COLS + KIC_FLAGS], KIF_DESC
2:  lea rax, [r15 + 6]
    cmp rax, r14
    ja 3f
    lea rdi, [r13 + r15]
    mov esi, 6
    LSTR rdx, "NOCASE"
    call _slice_eq_cstr
    test eax, eax
    jz 3f
    LA rax, _coll_nocase
    mov qword ptr [r12 + KI_COLS + KIC_COLL], rax
3:  inc r15
    jmp 1b
9:  LEAVE

# cstr|0 wt_index_each(tentry, aslot*, rowid, insert) — for every index on
# the table: insert [a, rowid], or find it (must exist) and delete it
#   rbx tentry, r12 insert, r13 schema entry, r14 entries left;
#   [rsp] the key slots: a, rowid
.p2align 4
wt_index_each:
    ENTER 64
    mov rbx, rdi
    mov r12, rcx
    mov rax, qword ptr [rsi]                # key slots on the stack: a, rowid
    mov qword ptr [rsp], rax
    mov rax, qword ptr [rsi + 8]
    mov qword ptr [rsp + 8], rax
    mov rax, qword ptr [rsi + SLOT_B]
    mov qword ptr [rsp + 16], rax
    mov qword ptr [rsp + 24], V_INT
    mov qword ptr [rsp + 32], rdx
    mov qword ptr [rsp + 40], 0
    LDG rdi, wt_pager
    call _schema_get
    test rdx, rdx
    jnz 90f
    mov r13, qword ptr [rax + SCH_ENTRIES]
    mov r14, qword ptr [rax + SCH_COUNT]
1:  test r14, r14
    jz 8f
    cmp qword ptr [r13 + SE_KIND], SEK_INDEX
    jne 7f
    mov rdx, qword ptr [r13 + SE_TBLLEN]
    cmp rdx, qword ptr [rbx + SE_NAMELEN]
    jne 7f
    mov rdi, qword ptr [r13 + SE_TBL]
    mov rsi, qword ptr [rbx + SE_NAME]
    call _mem_eq
    test eax, eax
    jz 7f
    mov rdi, r13
    call wt_keyinfo
    LA rdi, wt_cur2
    LDG rsi, wt_pager
    mov rdx, qword ptr [r13 + SE_ROOT]
    mov ecx, BT_INDEX
    call _bt_cursor_init
    test r12, r12
    jz 3f
    mov rdi, rsp                            # insert
    mov esi, 2
    call wt_fmt
    mov rdx, rax
    mov rdi, rsp
    mov esi, 2
    call _rec_encode
    test rax, rax
    jz 91f
    mov rsi, rax                            # rdx = len
    LA rdi, wt_cur2
    xor ecx, ecx
    LA r8, wt_ki
    call _bt_insert_index
    test rax, rax
    jnz 92f
    jmp 7f
3:  LA rdi, wt_cur2                         # delete
    mov rsi, rsp
    mov edx, 2
    LA rcx, wt_ki
    call _bt_seek_index
    test rax, rax
    jnz 92f
    test rdx, rdx
    jnz 93f
    test rcx, rcx
    jz 93f
    LA rdi, wt_cur2
    LA rsi, wt_ki
    call _bt_delete
    test rax, rax
    jnz 92f
7:  add r13, SE_SIZE
    dec r14
    jmp 1b
8:  xor eax, eax
    LEAVE
90: mov rax, rdx
92: mov rdi, rax
    call _sq_errstr
    LEAVE
91: LSTR rax, "out of memory"
    LEAVE
93: LSTR rax, "index entry missing"
    LEAVE

# flags wt_fmt(slots, n) — REC_FMT4 when the schema format is >= 4 (a
# database created here gets 4 with its first table); leaf, clobbers rcx
.p2align 4
wt_fmt:
    LDG rcx, wt_pager
    mov rcx, qword ptr [rcx + PG_SFORMAT]
    mov eax, REC_FMT4
    cmp rcx, 4
    jae 1f
    test rcx, rcx
    jz 1f
    xor eax, eax
1:  ret

# cstr|0 wt_row_a(cur) — the current row's column a into wt_old[0] (copied)
.p2align 4
wt_row_a:
    ENTER
    call _bt_payload                        # (ptr, len, err)
    test rcx, rcx
    jnz 9f
    mov rdi, rax
    mov rsi, rdx
    LA rdx, wt_old
    mov ecx, 1
    mov r8d, 1
    call _rec_decode
    test rdx, rdx
    jnz 8f
    test rax, rax
    jnz 1f
    LA rcx, wt_old                          # no field: NULL
    mov qword ptr [rcx], 0
    mov qword ptr [rcx + 8], 0
1:  xor eax, eax
    LEAVE
8:  mov rdi, rdx
    call _sq_errstr
    LEAVE
9:  mov rdi, rcx
    call _sq_errstr
    LEAVE

# cstr|0 wt_schema_add(type, name_ptr, name_len, root, sql_ptr, sql_len)
# cstr|0 wt_schema_add_tbl(...) — the same, tbl_name = token 2
#   rbx type, r12 name ptr, r13 name len, r14 root, r15 sql ptr;
#   [rsp] 5 slots, [120] sql len, [128] rowid
.macro SCHEMA_ADD tbl
    ENTER (5 * 24 + 24)
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    mov qword ptr [rsp + 120], r9
    call _str_len                           # rdi = type
    mov qword ptr [rsp], V_STR
    mov qword ptr [rsp + 8], rbx
    mov qword ptr [rsp + 16], rax
    mov qword ptr [rsp + 24], V_STR
    mov qword ptr [rsp + 32], r12
    mov qword ptr [rsp + 40], r13
    mov qword ptr [rsp + 48], V_STR
.if \tbl
    ARG 2, rax, rcx
    mov qword ptr [rsp + 56], rax
    mov qword ptr [rsp + 64], rcx
.else
    mov qword ptr [rsp + 56], r12
    mov qword ptr [rsp + 64], r13
.endif
    mov qword ptr [rsp + 72], V_INT
    mov qword ptr [rsp + 80], r14
    mov qword ptr [rsp + 88], 0
    mov qword ptr [rsp + 96], V_STR
    mov qword ptr [rsp + 104], r15
    mov rax, qword ptr [rsp + 120]
    mov qword ptr [rsp + 112], rax
    LA rdi, wt_cur3
    LDG rsi, wt_pager
    mov edx, 1
    mov ecx, BT_TABLE
    call _bt_cursor_init
    LA rdi, wt_cur3
    call _bt_new_rowid
    test rdx, rdx
    jnz 90f
    mov qword ptr [rsp + 128], rax
    mov rdi, rsp
    mov esi, 5
    call wt_fmt
    mov rdx, rax
    mov rdi, rsp
    mov esi, 5
    call _rec_encode
    test rax, rax
    jz 91f
    mov rcx, rdx
    mov rdx, rax
    mov rsi, qword ptr [rsp + 128]
    LA rdi, wt_cur3
    call _bt_insert
    test rax, rax
    jnz 92f
    xor eax, eax
    LEAVE
90: mov rax, rdx
92: mov rdi, rax
    call _sq_errstr
    LEAVE
91: LSTR rax, "out of memory"
    LEAVE
.endm

.p2align 4
wt_schema_add:
    SCHEMA_ADD 0

.p2align 4
wt_schema_add_tbl:
    SCHEMA_ADD 1

# (ptr, len) wt_cat(a, alen, b, blen, c, clen) — three slices in the arena
#   rbx a, r12 alen, r13 b, r14 blen, r15 c; [rsp] clen, [8] buffer
.p2align 4
wt_cat:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    mov qword ptr [rsp], r9
    lea rdi, [r12 + r14]
    add rdi, r9
    call _arena_alloc
    mov qword ptr [rsp + 8], rax
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r12
    call _mem_copy
    mov rdi, rax
    mov rsi, r13
    mov rdx, r14
    call _mem_copy
    mov rdi, rax
    mov rsi, r15
    mov rdx, qword ptr [rsp]
    call _mem_copy
    mov rax, qword ptr [rsp + 8]
    lea rdx, [r12 + r14]
    add rdx, qword ptr [rsp]
    LEAVE

# (ptr, len) wt_cat_left(a, alen, b, blen, c, clen) — same as wt_cat
wt_cat_left:
    jmp wt_cat

# --- operations: cstr|0 op_x() ----------------------------------------------

.p2align 4
op_pagesize:
    ENTER
    ARG 1, rdi, rsi
    call wt_int
    mov rsi, rax
    LDG rdi, wt_pager
    call _pager_set_page_size
    jmp wt_ret

.p2align 4
op_begin:
    ENTER
    LDG rdi, wt_pager
    call _pager_begin_write
    jmp wt_ret

.p2align 4
op_commit:
    ENTER
    LDG rdi, wt_pager
    call _pager_commit
    jmp wt_ret

.p2align 4
op_rollback:
    ENTER
    LDG rdi, wt_pager
    call _pager_rollback
    jmp wt_ret

.p2align 4
op_spopen:
    ENTER
    LDG rdi, wt_pager
    call _pager_savepoint_open
    mov rax, rdx
    jmp wt_ret

.p2align 4
op_sprelease:
    ENTER
    ARG 1, rdi, rsi
    call wt_int
    mov rsi, rax
    LDG rdi, wt_pager
    call _pager_savepoint_release
    jmp wt_ret

.p2align 4
op_sprollback:
    ENTER
    ARG 1, rdi, rsi
    call wt_int
    mov rsi, rax
    LDG rdi, wt_pager
    call _pager_savepoint_rollback
    jmp wt_ret

.p2align 4
op_uv:
    ENTER
    ARG 1, rdi, rsi
    call wt_int
    mov rdx, rax
    mov esi, 60
    LDG rdi, wt_pager
    call _pager_set_meta
    jmp wt_ret

.p2align 4
op_appid:
    ENTER
    ARG 1, rdi, rsi
    call wt_int
    mov rdx, rax
    mov esi, 68
    LDG rdi, wt_pager
    call _pager_set_meta
    jmp wt_ret

# the common tail: rax = SQ_* code → 0 or its message (inside ENTER)
wt_ret:
    test rax, rax
    jz 1f
    mov rdi, rax
    call _sq_errstr
1:  LEAVE

# rbx root, r12 / r13 the name
.p2align 4
op_table:
    ENTER
    LDG rdi, wt_pager
    mov esi, BT_TABLE
    call _bt_create_table
    test rdx, rdx
    jnz 90f
    mov rbx, rax
    ARG 1, r12, r13
    LSTR rdi, "CREATE TABLE "
    mov esi, 13
    mov rdx, r12
    mov rcx, r13
    LSTR r8, "(a, b)"
    mov r9d, 6
    call wt_cat
    mov r8, rax
    mov r9, rdx
    LA rdi, s_table
    mov rsi, r12
    mov rdx, r13
    mov rcx, rbx
    call wt_schema_add
    test rax, rax
    jnz 9f
    LDG rdi, wt_pager
    call _pager_bump_schema_cookie
    jmp wt_ret
90: mov rax, rdx
    jmp wt_ret
9:  LEAVE

# rbx root, r12 table entry, r13 / r14 "I ON T", r15 column suffix;
# [rsp] its length
.p2align 4
op_index:
    ENTER 16
    ARG 2, rdi, rsi                         # the table
    mov edx, SEK_TABLE
    call wt_find
    test rax, rax
    jz 80f
    mov r12, rax
    LDG rdi, wt_pager
    mov esi, BT_INDEX
    call _bt_create_table
    test rdx, rdx
    jnz 90f
    mov rbx, rax                            # root
    ARG 1, rdi, rsi                         # "CREATE INDEX I ON T(a ...)"
    LSTR rdx, " ON "
    mov ecx, 4
    ARG 2, r8, r9
    call wt_cat_left
    mov r13, rax
    mov r14, rdx
    LSTR r15, "(a)"
    mov qword ptr [rsp], 3
    ARG 3, rdi, rsi
    test rsi, rsi
    jz 1f
    LSTR rdx, "desc"
    call _slice_eq_cstr
    test eax, eax
    jz 2f
    LSTR r15, "(a DESC)"
    mov qword ptr [rsp], 8
    jmp 1f
2:  LSTR r15, "(a COLLATE NOCASE)"
    mov qword ptr [rsp], 18
1:  LSTR rdi, "CREATE INDEX "
    mov esi, 13
    mov rdx, r13
    mov rcx, r14
    mov r8, r15
    mov r9, qword ptr [rsp]
    call wt_cat
    mov r8, rax
    mov r9, rdx
    LA rdi, s_index
    ARG 1, rsi, rdx
    mov rcx, rbx
    call wt_schema_add_tbl
    test rax, rax
    jnz 9f
    LDG rdi, wt_pager
    call _pager_bump_schema_cookie
    test rax, rax
    jnz 91f
    # fill it from the table
    ARG 1, rdi, rsi
    mov edx, SEK_INDEX
    call wt_find
    test rax, rax
    jz 80f
    mov rdi, rax
    call wt_keyinfo
    LA rdi, wt_cur1
    LDG rsi, wt_pager
    mov rdx, qword ptr [r12 + SE_ROOT]
    mov ecx, BT_TABLE
    call _bt_cursor_init
    LA rdi, wt_cur1
    call _bt_first
3:  test rax, rax
    jnz 91f
    test rdx, rdx
    jnz 8f
    LA rdi, wt_cur1
    call wt_row_a
    test rax, rax
    jnz 9f
    LA rcx, wt_slots
    LA rdx, wt_old
    mov rax, qword ptr [rdx]
    mov qword ptr [rcx], rax
    mov rax, qword ptr [rdx + 8]
    mov qword ptr [rcx + 8], rax
    mov rax, qword ptr [rdx + SLOT_B]
    mov qword ptr [rcx + SLOT_B], rax
    LA rdx, wt_cur1
    mov rax, qword ptr [rdx + CUR_ROWID]
    mov qword ptr [rcx + 24], V_INT
    mov qword ptr [rcx + 32], rax
    mov qword ptr [rcx + 40], 0
    LA rdi, wt_cur2
    LDG rsi, wt_pager
    mov rdx, rbx
    mov ecx, BT_INDEX
    call _bt_cursor_init
    LA rdi, wt_slots
    mov esi, 2
    call wt_fmt
    mov rdx, rax
    LA rdi, wt_slots
    mov esi, 2
    call _rec_encode
    test rax, rax
    jz 92f
    mov rsi, rax                            # rdx = len
    LA rdi, wt_cur2
    xor ecx, ecx
    LA r8, wt_ki
    call _bt_insert_index
    test rax, rax
    jnz 91f
    LA rdi, wt_cur1
    call _bt_next
    jmp 3b
8:  xor eax, eax
9:  LEAVE
80: LSTR rax, "no such table"
    jmp 9b
90: mov rax, rdx
91: mov rdi, rax
    call _sq_errstr
    jmp 9b
92: LSTR rax, "out of memory"
    jmp 9b

# count wt_collect(name ptr, len) → wt_drop entries [root, schema rowid]
# (the table and the indexes on it)
#   rbx name ptr, r12 len, r13 entry, r14 entries left, r15 count
.p2align 4
wt_collect:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    LDG rdi, wt_pager
    call _schema_get
    test rdx, rdx
    jnz 9f
    mov r13, qword ptr [rax + SCH_ENTRIES]
    mov r14, qword ptr [rax + SCH_COUNT]
    xor r15d, r15d
1:  test r14, r14
    jz 8f
    cmp qword ptr [r13 + SE_NAMELEN], r12
    jne 2f
    mov rdi, rbx
    mov rsi, qword ptr [r13 + SE_NAME]
    mov rdx, r12
    call _mem_eq
    test eax, eax
    jnz 3f
2:  cmp qword ptr [r13 + SE_KIND], SEK_INDEX
    jne 4f
    cmp qword ptr [r13 + SE_TBLLEN], r12
    jne 4f
    mov rdi, rbx
    mov rsi, qword ptr [r13 + SE_TBL]
    mov rdx, r12
    call _mem_eq
    test eax, eax
    jz 4f
3:  cmp r15, MAXDROP
    jae 4f
    LA rcx, wt_drop
    mov rax, r15
    shl rax, 4
    add rcx, rax
    mov rax, qword ptr [r13 + SE_ROOT]
    mov qword ptr [rcx], rax
    mov rax, qword ptr [r13 + SE_ROWID]
    mov qword ptr [rcx + 8], rax
    inc r15
4:  add r13, SE_SIZE
    dec r14
    jmp 1b
8:  mov rax, r15
    LEAVE
9:  xor eax, eax
    LEAVE

# rbx count, r12 i, r13 wt_drop entry
.p2align 4
op_drop:
    ENTER
    ARG 1, rdi, rsi
    call wt_collect
    mov rbx, rax
    xor r12d, r12d
1:  cmp r12, rbx
    jae 8f
    LA r13, wt_drop
    mov rax, r12
    shl rax, 4
    add r13, rax
    mov rsi, qword ptr [r13]
    test rsi, rsi
    jz 2f
    LDG rdi, wt_pager
    call _bt_drop_table
    test rax, rax
    jnz 9f
2:  LA rdi, wt_cur3
    LDG rsi, wt_pager
    mov edx, 1
    mov ecx, BT_TABLE
    call _bt_cursor_init
    LA rdi, wt_cur3
    mov rsi, qword ptr [r13 + 8]
    call _bt_seek_rowid
    test rax, rax
    jnz 9f
    test rcx, rcx
    jz 3f
    LA rdi, wt_cur3
    xor esi, esi
    call _bt_delete
    test rax, rax
    jnz 9f
3:  inc r12
    jmp 1b
8:  LDG rdi, wt_pager
    call _pager_bump_schema_cookie
9:  jmp wt_ret

# rbx count, r12 i
.p2align 4
op_clear:
    ENTER
    ARG 1, rdi, rsi
    call wt_collect
    mov rbx, rax
    xor r12d, r12d
1:  cmp r12, rbx
    jae 8f
    LA rax, wt_drop
    mov rcx, r12
    shl rcx, 4
    mov rsi, qword ptr [rax + rcx]
    LDG rdi, wt_pager
    call _bt_clear_table
    mov rax, rdx
    test rax, rax
    jnz 9f
    inc r12
    jmp 1b
8:  xor eax, eax
9:  jmp wt_ret

# the table entry of token 1 → rbx (or returns "no such table")
.macro TABLE_ARG
    ARG 1, rdi, rsi
    mov edx, SEK_TABLE
    call wt_find
    test rax, rax
    jnz 1f
    LSTR rax, "no such table"
    LEAVE
1:  mov rbx, rax
.endm

# rbx table entry, r12 rowid, r13 blob length, r14 blob
.p2align 4
op_ins:
    ENTER
    TABLE_ARG
    ARG 2, rdi, rsi
    call wt_int
    mov r12, rax                            # rowid
    LA rdi, wt_cur1
    LDG rsi, wt_pager
    mov rdx, qword ptr [rbx + SE_ROOT]
    mov ecx, BT_TABLE
    call _bt_cursor_init
    LA rdi, wt_cur1                         # an old row: its index entries go
    mov rsi, r12
    call _bt_seek_rowid
    test rax, rax
    jnz 90f
    test rcx, rcx
    jz 1f
    LA rdi, wt_cur1
    call wt_row_a
    test rax, rax
    jnz 9f
    mov rdi, rbx
    LA rsi, wt_old
    mov rdx, r12
    xor ecx, ecx
    call wt_index_each
    test rax, rax
    jnz 9f
1:  ARG 3, rdi, rsi                         # a
    LA rdx, wt_slots
    call wt_value
    test rax, rax
    jnz 9f
    ARG 4, rdi, rsi                         # b: a blob of BLEN bytes
    call wt_int
    mov r13, rax
    lea rdi, [rax + 1]
    call _arena_alloc
    test rax, rax
    jz 91f
    mov r14, rax
    movzx eax, r12b
    imul eax, eax, 7
    xor ecx, ecx
2:  cmp rcx, r13
    jae 3f
    mov byte ptr [r14 + rcx], al
    add eax, 13
    inc rcx
    jmp 2b
3:  LA rcx, wt_slots
    mov qword ptr [rcx + 24], V_BLOB
    mov qword ptr [rcx + 32], r14
    mov qword ptr [rcx + 40], r13
    LA rdi, wt_slots
    mov esi, 2
    call wt_fmt
    mov rdx, rax
    LA rdi, wt_slots
    mov esi, 2
    call _rec_encode
    test rax, rax
    jz 91f
    mov rcx, rdx
    mov rdx, rax
    mov rsi, r12
    LA rdi, wt_cur1
    call _bt_insert
    test rax, rax
    jnz 90f
    mov rdi, rbx
    LA rsi, wt_slots
    mov rdx, r12
    mov ecx, 1
    call wt_index_each
9:  LEAVE
90: jmp wt_ret
91: LSTR rax, "out of memory"
    LEAVE

# rbx table entry, r12 rowid
.p2align 4
op_del:
    ENTER
    TABLE_ARG
    ARG 2, rdi, rsi
    call wt_int
    mov r12, rax
    LA rdi, wt_cur1
    LDG rsi, wt_pager
    mov rdx, qword ptr [rbx + SE_ROOT]
    mov ecx, BT_TABLE
    call _bt_cursor_init
    LA rdi, wt_cur1
    mov rsi, r12
    call _bt_seek_rowid
    test rax, rax
    jnz 90f
    test rcx, rcx
    jz 8f
    LA rdi, wt_cur1
    call wt_row_a
    test rax, rax
    jnz 9f
    LA rdi, wt_cur1
    xor esi, esi
    call _bt_delete
    test rax, rax
    jnz 90f
    mov rdi, rbx
    LA rsi, wt_old
    mov rdx, r12
    xor ecx, ecx
    call wt_index_each
    LEAVE
8:  xor eax, eax
9:  LEAVE
90: jmp wt_ret

# rbx table entry, r12 lo, r13 hi, r14 wt_cur1, r15 the row's rowid
.p2align 4
op_delrange:
    ENTER
    TABLE_ARG
    ARG 2, rdi, rsi
    call wt_int
    mov r12, rax                            # lo
    ARG 3, rdi, rsi
    call wt_int
    mov r13, rax                            # hi
    LA rdi, wt_cur1
    LDG rsi, wt_pager
    mov rdx, qword ptr [rbx + SE_ROOT]
    mov ecx, BT_TABLE
    call _bt_cursor_init
    LA rdi, wt_cur1
    mov rsi, r12
    call _bt_seek_rowid
    test rax, rax
    jnz 90f
1:  LA r14, wt_cur1
    cmp qword ptr [r14 + CUR_STATE], 0
    je 8f
    mov r15, qword ptr [r14 + CUR_ROWID]
    cmp r15, r13
    jg 8f
    call _arena_reset
    mov rdi, r14
    call wt_row_a
    test rax, rax
    jnz 9f
    mov rdi, r14
    xor esi, esi
    call _bt_delete                         # the cursor moves to the next row
    test rax, rax
    jnz 90f
    mov rdi, rbx
    LA rsi, wt_old
    mov rdx, r15
    xor ecx, ecx
    call wt_index_each
    test rax, rax
    jnz 9f
    jmp 1b
8:  xor eax, eax
9:  LEAVE
90: jmp wt_ret

# rbx table entry, r12 rows
.p2align 4
op_count:
    ENTER
    TABLE_ARG
    LDG rdi, wt_pager
    call _pager_begin_read
    test rax, rax
    jnz 90f
    LA rdi, wt_cur1
    LDG rsi, wt_pager
    mov rdx, qword ptr [rbx + SE_ROOT]
    mov ecx, BT_TABLE
    call _bt_cursor_init
    xor r12d, r12d
    LA rdi, wt_cur1
    call _bt_first
1:  test rax, rax
    jnz 90f
    test rdx, rdx
    jnz 2f
    inc r12
    LA rdi, wt_cur1
    call _bt_next
    jmp 1b
2:  LDG rdi, wt_pager
    call _pager_end_read
    mov rdi, r12
    call _print_uint
    LSTR rdi, "\n"
    call _print_cstr
    xor eax, eax
    LEAVE
90: jmp wt_ret

# rbx table entry
.p2align 4
op_newrowid:
    ENTER
    TABLE_ARG
    LA rdi, wt_cur1
    LDG rsi, wt_pager
    mov rdx, qword ptr [rbx + SE_ROOT]
    mov ecx, BT_TABLE
    call _bt_cursor_init
    LA rdi, wt_cur1
    call _bt_new_rowid
    test rdx, rdx
    jnz 90f
    mov rdi, rax
    call _print_uint
    LSTR rdi, "\n"
    call _print_cstr
    xor eax, eax
    LEAVE
90: mov rax, rdx
    jmp wt_ret

# [rsp] the byte read
.p2align 4
op_pause:
    ENTER 16
    LSTR rdi, "paused\n"
    call _print_cstr
1:  xor edi, edi
    mov rsi, rsp
    mov edx, 1
    call _read
    cmp rax, 1
    jne 2f
    cmp byte ptr [rsp], 10
    jne 1b
2:  xor eax, eax
    LEAVE
