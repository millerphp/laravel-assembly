# ============================================================================
#  db:dump (x86-64) — port of Dump.arm64.s, the D2 storage oracle hook (a
#  hidden console command). The design notes are in the arm64 file and in
#  framework/View/ENGINE.md, "SQLite storage".
#
#    laravel db:dump [--all] [--check] [--reread] <file>
#
#  One JSON line per b-tree entry, in sqlite_schema order:
#    rowid table      {"table":"t","rowid":N,"values":[...]}
#    WITHOUT ROWID    {"table":"t","values":[...]}
#    index            {"index":"i","key":[...]}
#  blobs as {"blob":"<hex>"}, ±infinity as {"float":"INF"} / {"float":"-INF"}.
#  --check re-finds every entry with the seek calls on a second cursor;
#  --reread dumps twice from one pager, waiting for a line on stdin between.
#
#  int _db_dump_command(argc, argv) → exit status
# ============================================================================
.include "laravel.inc"
.include "sqlite.inc"

.equ DUMP_BUF, 0x10000
.equ DF_ALL,   1
.equ DF_CHECK, 2
.equ DF_REREAD, 4

# dump_tree's frame
.equ D_CUR,   0
.equ D_CHK,   416
.equ D_KI,    832                   # KEYINFO: 8 + 64 columns
.equ D_TMP,   1872                  # +0 vals ARR*, +8 prev rowid, +16 a slot
.equ D_NCOLS, 1936                  # spilled registers (arm x24..x28)
.equ D_HAVE,  1944
.equ D_SCR,   1952
.equ D_IDXCHK, 1960
.equ D_LINE,  1968
.equ D_FRAME, 1984
.equ D_MAXCOLS, 64

BSS _dump_buf, DUMP_BUF, 4
BSS _dump_used, 8, 3
BSS _dump_flags, 8, 3
BSS _dump_pager, 8, 3
BSS _dump_schema, 8, 3
BSS _dump_fails, 8, 3
BSS _dump_prev, 8, 3                # previous index payload (heap), --check
BSS _dump_prevlen, 8, 3
BSS _dump_prevcap, 8, 3
BSS _dump_master, SE_SIZE, 3        # a schema entry for sqlite_schema itself
BSS _dump_byte, 16, 4

SECTION_CSTRING
l_master: .asciz "sqlite_schema"

SECTION_TEXT

# void dump_flush()
.p2align 4
dump_flush:
    sub rsp, 8
    mov rdx, qword ptr [rip + _dump_used]
    test rdx, rdx
    jz 1f
    mov edi, 1
    lea rsi, [rip + _dump_buf]
    call _write_all
    mov qword ptr [rip + _dump_used], 0
1:  add rsp, 8
    ret

# void dump_out(ptr, len) — buffered stdout
#   rbx ptr, r12 len, r13 used
.p2align 4
dump_out:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, qword ptr [rip + _dump_used]
    lea rax, [r13 + r12]
    cmp rax, DUMP_BUF
    jbe 1f
    call dump_flush
    xor r13d, r13d
    cmp r12, DUMP_BUF
    jb 1f
    mov edi, 1
    mov rsi, rbx
    mov rdx, r12
    call _write_all
    LEAVE
1:  lea rdi, [rip + _dump_buf]
    add rdi, r13
    mov rsi, rbx
    mov rdx, r12
    call _sq_copy
    add r13, r12
    mov qword ptr [rip + _dump_used], r13
    LEAVE

# void arr_set(ARR*, key_ptr, key_len, t, a, b)
.p2align 4
arr_set:
    ENTER 32
    mov qword ptr [rsp], rcx
    mov qword ptr [rsp + 8], r8
    mov qword ptr [rsp + 16], r9
    mov rcx, rdx
    mov rdx, rsi
    mov esi, V_STR
    call _arr_slot
    mov rcx, qword ptr [rsp]
    mov qword ptr [rax], rcx
    mov rcx, qword ptr [rsp + 8]
    mov qword ptr [rax + SLOT_A], rcx
    mov rcx, qword ptr [rsp + 16]
    mov qword ptr [rax + SLOT_B], rcx
    LEAVE

# (t, a, b) conv_value(t, a, b) — a stored field as the dump prints it
#   rbx t, r12 a, r13 b, r14 string / hex buffer, r15 its length, [rsp] ARR*
.p2align 4
conv_value:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    cmp rbx, V_BLOB
    je 10f
    cmp rbx, V_FLOAT
    jne 9f
    mov rax, 0x7ff0000000000000
    cmp r12, rax
    jne 1f
    LSTR r14, "INF"
    mov r15d, 3
    jmp 2f
1:  mov rax, 0xfff0000000000000
    cmp r12, rax
    jne 9f
    LSTR r14, "-INF"
    mov r15d, 4
2:  mov edi, 1
    call _arr_new
    mov qword ptr [rsp], rax
    mov rdi, rax
    LSTR rsi, "float"
    mov edx, 5
    mov ecx, V_STR
    mov r8, r14
    mov r9, r15
    call arr_set
    jmp 20f
10: lea rdi, [r13 + r13 + 1]        # blob → {"blob": lowercase hex}
    call _arena_alloc
    test rax, rax
    jz 9f
    mov r14, rax
    xor ecx, ecx
    LSTR r8, "0123456789abcdef"
11: cmp rcx, r13
    jae 12f
    movzx eax, byte ptr [r12 + rcx]
    mov edx, eax
    shr edx, 4
    movzx edx, byte ptr [r8 + rdx]
    mov byte ptr [r14 + rcx * 2], dl
    and eax, 15
    movzx eax, byte ptr [r8 + rax]
    mov byte ptr [r14 + rcx * 2 + 1], al
    inc rcx
    jmp 11b
12: mov edi, 1
    call _arr_new
    mov qword ptr [rsp], rax
    mov rdi, rax
    LSTR rsi, "blob"
    mov edx, 4
    mov ecx, V_STR
    mov r8, r14
    lea r9, [r13 + r13]
    call arr_set
20: mov eax, V_ARRAY
    mov rdx, qword ptr [rsp]
    xor ecx, ecx
    LEAVE
9:  mov rax, rbx
    mov rdx, r12
    mov rcx, r13
    LEAVE

# void dump_fail(entry, msg_cstr) — a --check mismatch
.p2align 4
dump_fail:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    call dump_flush
    LSTR rdi, "db:dump --check: "
    call _eprint_cstr
    mov rdi, qword ptr [rbx + SE_NAME]
    call _eprint_cstr
    LSTR rdi, ": "
    call _eprint_cstr
    mov rdi, r12
    call _eprint_cstr
    LSTR rdi, "\n"
    call _eprint_cstr
    inc qword ptr [rip + _dump_fails]
    LEAVE

# bool word_ieq(ptr, len, cstr) — ASCII case-insensitive
.p2align 4
word_ieq:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, rdx
    call _str_len
    mov rcx, rax
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call _coll_nocase
    xor ecx, ecx
    test rax, rax
    sete cl
    mov rax, rcx
    LEAVE

# bool is_ident(byte edi) — leaf (clobbers ecx): [A-Za-z0-9_$] or a UTF-8 byte
.p2align 4
is_ident:
    cmp edi, 0x80
    jae 1f
    cmp edi, 95
    je 1f
    cmp edi, 36
    je 1f
    lea ecx, [rdi - 48]
    cmp ecx, 10
    jb 1f
    mov ecx, edi
    or ecx, 0x20
    sub ecx, 97
    cmp ecx, 26
    jb 1f
    xor eax, eax
    ret
1:  mov eax, 1
    ret

# bool dump_keyinfo(sql, len, ki) — KEYINFO from "CREATE INDEX ... (cols)":
# per column COLLATE <BINARY|NOCASE|RTRIM> and DESC. 0 when it cannot tell
# (expressions, quoted or unknown collations, > D_MAXCOLS columns).
#   rbx p, r12 end, r13 ki, r14 columns, r15 collation, r9d current byte,
#   [rsp] flags, [rsp+8] previous word was COLLATE, [rsp+16] word, [rsp+24] its length
.p2align 4
dump_keyinfo:
    ENTER 32
    mov rbx, rdi
    lea r12, [rdi + rsi]
    mov r13, rdx
    mov qword ptr [r13 + KI_N], 0
1:  cmp rbx, r12
    jae 90f
    movzx r9d, byte ptr [rbx]
    inc rbx
    cmp r9d, 40                     # (
    jne 1b
    xor r14d, r14d
2:  xor r15d, r15d
    mov qword ptr [rsp], 0
    mov qword ptr [rsp + 8], 0
3:  cmp rbx, r12
    jae 90f
    movzx r9d, byte ptr [rbx]
    cmp r9d, 32
    ja 4f
    inc rbx
    jmp 3b
4:  cmp r9d, 44                     # ,
    je 5f
    cmp r9d, 41                     # )
    je 5f
    cmp r9d, 40
    je 90f                          # an expression
    cmp r9d, 39                     # ' " ` [
    je 6f
    cmp r9d, 34
    je 6f
    cmp r9d, 96
    je 6f
    cmp r9d, 91
    je 61f
    mov edi, r9d
    call is_ident
    test eax, eax
    jnz 7f
    inc rbx
    jmp 3b
5:  cmp r14, D_MAXCOLS              # end of a column term
    jae 90f
    mov rax, r14
    shl rax, 4
    add rax, r13
    mov qword ptr [rax + KI_COLS + KIC_COLL], r15
    mov rcx, qword ptr [rsp]
    mov qword ptr [rax + KI_COLS + KIC_FLAGS], rcx
    inc r14
    inc rbx
    cmp r9d, 41
    jne 2b
    mov qword ptr [r13 + KI_N], r14
    mov eax, 1
    LEAVE
61: mov r9d, 93                     # [ ... ]
6:  cmp qword ptr [rsp + 8], 0      # a quoted collation name
    jne 90f
    inc rbx
62: cmp rbx, r12
    jae 90f
    movzx r10d, byte ptr [rbx]
    inc rbx
    cmp r10d, r9d
    jne 62b
    jmp 3b
7:  mov qword ptr [rsp + 16], rbx   # a word
71: inc rbx
    cmp rbx, r12
    jae 72f
    movzx edi, byte ptr [rbx]
    call is_ident
    test eax, eax
    jnz 71b
72: mov rax, rbx
    sub rax, qword ptr [rsp + 16]
    mov qword ptr [rsp + 24], rax
    cmp qword ptr [rsp + 8], 0
    je 8f
    mov qword ptr [rsp + 8], 0
    xor r15d, r15d
    mov rdi, qword ptr [rsp + 16]
    mov rsi, qword ptr [rsp + 24]
    LSTR rdx, "BINARY"
    call word_ieq
    test rax, rax
    jnz 3b
    lea r15, [rip + _coll_nocase]
    mov rdi, qword ptr [rsp + 16]
    mov rsi, qword ptr [rsp + 24]
    LSTR rdx, "NOCASE"
    call word_ieq
    test rax, rax
    jnz 3b
    lea r15, [rip + _coll_rtrim]
    mov rdi, qword ptr [rsp + 16]
    mov rsi, qword ptr [rsp + 24]
    LSTR rdx, "RTRIM"
    call word_ieq
    test rax, rax
    jnz 3b
    jmp 90f
8:  mov rdi, qword ptr [rsp + 16]
    mov rsi, qword ptr [rsp + 24]
    LSTR rdx, "COLLATE"
    call word_ieq
    mov qword ptr [rsp + 8], rax
    test rax, rax
    jnz 3b
    mov rdi, qword ptr [rsp + 16]
    mov rsi, qword ptr [rsp + 24]
    LSTR rdx, "DESC"
    call word_ieq
    test rax, rax
    jz 81f
    mov qword ptr [rsp], KIF_DESC
    jmp 3b
81: mov rdi, qword ptr [rsp + 16]
    mov rsi, qword ptr [rsp + 24]
    LSTR rdx, "ASC"
    call word_ieq
    test rax, rax
    jz 3b
    mov qword ptr [rsp], 0
    jmp 3b
90: xor eax, eax
    LEAVE

# bool sql_plain(entry) — the CREATE statement mentions neither COLLATE
# nor DESC, so every key column compares BINARY ascending
.p2align 4
sql_plain:
    ENTER
    mov rbx, rdi
    mov rdi, qword ptr [rbx + SE_SQL]
    test rdi, rdi
    jz 8f
    mov rsi, qword ptr [rbx + SE_SQLLEN]
    LSTR rdx, "collate"
    call _mem_find_ci
    test rax, rax
    jns 8f
    mov rdi, qword ptr [rbx + SE_SQL]
    mov rsi, qword ptr [rbx + SE_SQLLEN]
    LSTR rdx, "desc"
    call _mem_find_ci
    test rax, rax
    jns 8f
    mov eax, 1
    LEAVE
8:  xor eax, eax
    LEAVE

# err dump_save_prev(ptr, len) — keep a copy of the payload (heap)
#   rbx ptr, r12 len, r13 new capacity
.p2align 4
dump_save_prev:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    cmp r12, qword ptr [rip + _dump_prevcap]
    jbe 1f
    mov rdi, qword ptr [rip + _dump_prev]
    call _heap_free
    mov r13d, 256
    cmp r12, r13
    cmova r13, r12
    mov rdi, r13
    call _heap_alloc
    mov qword ptr [rip + _dump_prev], rax
    test rax, rax
    jz 9f
    mov qword ptr [rip + _dump_prevcap], r13
1:  mov rdi, qword ptr [rip + _dump_prev]
    mov rsi, rbx
    mov rdx, r12
    call _sq_copy
    mov qword ptr [rip + _dump_prevlen], r12
    mov eax, SQ_OK
    LEAVE
9:  mov qword ptr [rip + _dump_prevcap], 0
    mov eax, SQ_NOMEM
    LEAVE

# bool chk_same(chk_cursor, ptr, len) — the check cursor's payload equals (ptr, len)
#   rbx ptr, r12 len
.p2align 4
chk_same:
    ENTER
    mov rbx, rsi
    mov r12, rdx
    call _bt_payload
    test rcx, rcx
    jnz 1f
    cmp rdx, r12
    jne 1f
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r12
    call _mem_eq
    LEAVE
1:  xor eax, eax
    LEAVE

# err dump_tree(entry, mode) — mode 0 rowid table, 1 WITHOUT ROWID table, 2 index
#   rbx entry  r12 mode  r13/r14 payload (arena copy)  r15 slots
#   [D_NCOLS] ncols  [D_HAVE] have previous entry  [D_SCR] scratch
#   [D_IDXCHK] --check index seeks  [D_LINE] line
.p2align 4
dump_tree:
    ENTER D_FRAME
    mov rbx, rdi
    mov r12, rsi
    mov qword ptr [rsp + D_IDXCHK], 0
    mov qword ptr [rsp + (D_KI + KI_N)], 0
    test qword ptr [rip + _dump_flags], DF_CHECK
    jz 1f
    cmp r12, 1
    jne 2f
    mov rdi, rbx                    # WITHOUT ROWID table: all BINARY ASC?
    call sql_plain
    mov qword ptr [rsp + D_IDXCHK], rax
    jmp 1f
2:  cmp r12, 2
    jne 1f
    mov rdi, qword ptr [rbx + SE_SQL]
    test rdi, rdi
    jz 1f
    mov rsi, qword ptr [rbx + SE_SQLLEN]
    lea rdx, [rsp + D_KI]
    call dump_keyinfo
    mov qword ptr [rsp + D_IDXCHK], rax
    test rax, rax
    jz 1f
    mov rdi, qword ptr [rip + _dump_schema]
    mov rsi, qword ptr [rbx + SE_TBL]
    mov rdx, qword ptr [rbx + SE_TBLLEN]
    call _schema_find
    mov qword ptr [rsp + D_IDXCHK], 0
    test rax, rax
    jz 1f
    mov qword ptr [rsp + D_IDXCHK], 1
    test qword ptr [rax + SE_FLAGS], SEF_WITHOUT_ROWID
    jz 1f
    mov rdi, rax                    # on a WITHOUT ROWID table: its key
    call sql_plain                  # columns must be BINARY ASC too
    mov qword ptr [rsp + D_IDXCHK], rax
1:  mov ecx, BT_INDEX
    mov eax, BT_TABLE
    test r12, r12
    cmovz ecx, eax
    mov qword ptr [rsp + D_SCR], rcx
    lea rdi, [rsp + D_CUR]
    mov rsi, qword ptr [rip + _dump_pager]
    mov rdx, qword ptr [rbx + SE_ROOT]
    call _bt_cursor_init
    lea rdi, [rsp + D_CHK]
    mov rsi, qword ptr [rip + _dump_pager]
    mov rdx, qword ptr [rbx + SE_ROOT]
    mov rcx, qword ptr [rsp + D_SCR]
    call _bt_cursor_init
    mov qword ptr [rsp + D_HAVE], 0
    lea rdi, [rsp + D_CUR]
    call _bt_first

10: test rax, rax                   # rax err, rdx eof
    jnz 99f
    test rdx, rdx
    jnz 80f
    call _arena_reset
    lea rdi, [rsp + D_CUR]
    call _bt_payload
    test rcx, rcx
    jnz 97f
    mov r13, rax
    mov r14, rdx
    mov rdi, r14                    # a stable copy (the page may be evicted)
    call _arena_alloc
    test rax, rax
    jz 98f
    mov rdi, rax
    mov rsi, r13
    mov rdx, r14
    mov r13, rax
    call _sq_copy
    mov rdi, r13
    mov rsi, r14
    xor edx, edx
    xor ecx, ecx
    xor r8d, r8d
    call _rec_decode
    test rdx, rdx
    jnz 96f
    mov qword ptr [rsp + D_NCOLS], rax
    imul rdi, rax, SLOT_SIZE
    add rdi, SLOT_SIZE
    call _arena_alloc
    test rax, rax
    jz 98f
    mov r15, rax
    mov rdi, r13
    mov rsi, r14
    mov rdx, r15
    mov rcx, qword ptr [rsp + D_NCOLS]
    mov r8d, 1
    call _rec_decode
    test rdx, rdx
    jnz 96f

    mov edi, 4                      # the line
    call _arr_new
    mov qword ptr [rsp + D_LINE], rax
    mov rdi, rax
    LSTR rsi, "table"
    cmp r12, 2
    jne 11f
    LSTR rsi, "index"
11: mov edx, 5
    mov ecx, V_STR
    mov r8, qword ptr [rbx + SE_NAME]
    mov r9, qword ptr [rbx + SE_NAMELEN]
    call arr_set
    test r12, r12
    jnz 12f
    mov rdi, qword ptr [rsp + D_LINE]
    LSTR rsi, "rowid"
    mov edx, 5
    mov ecx, V_INT
    mov r8, qword ptr [rsp + (D_CUR + CUR_ROWID)]
    xor r9d, r9d
    call arr_set
12: mov rdi, qword ptr [rsp + D_NCOLS]
    call _arr_new
    mov qword ptr [rsp + D_TMP], rax
    mov qword ptr [rsp + D_SCR], 0
13: mov rax, qword ptr [rsp + D_SCR]
    cmp rax, qword ptr [rsp + D_NCOLS]
    jae 14f
    imul rax, rax, SLOT_SIZE
    add rax, r15
    mov rdi, qword ptr [rax + SLOT_T]
    mov rsi, qword ptr [rax + SLOT_A]
    mov rdx, qword ptr [rax + SLOT_B]
    call conv_value
    mov qword ptr [rsp + (D_TMP + 16)], rax
    mov qword ptr [rsp + (D_TMP + 24)], rdx
    mov qword ptr [rsp + (D_TMP + 32)], rcx
    mov rdi, qword ptr [rsp + D_TMP]
    call _arr_push
    mov rcx, qword ptr [rsp + (D_TMP + 16)]
    mov qword ptr [rax + SLOT_T], rcx
    mov rcx, qword ptr [rsp + (D_TMP + 24)]
    mov qword ptr [rax + SLOT_A], rcx
    mov rcx, qword ptr [rsp + (D_TMP + 32)]
    mov qword ptr [rax + SLOT_B], rcx
    inc qword ptr [rsp + D_SCR]
    jmp 13b
14: mov rdi, qword ptr [rsp + D_LINE]
    LSTR rsi, "values"
    mov edx, 6
    cmp r12, 2
    jne 15f
    LSTR rsi, "key"
    mov edx, 3
15: mov ecx, V_ARRAY
    mov r8, qword ptr [rsp + D_TMP]
    xor r9d, r9d
    call arr_set
    mov edi, V_ARRAY
    mov rsi, qword ptr [rsp + D_LINE]
    xor edx, edx
    call _val_json
    mov rdi, rax
    mov rsi, rdx
    call dump_out
    LSTR rdi, "\n"
    mov esi, 1
    call dump_out

    test qword ptr [rip + _dump_flags], DF_CHECK
    jz 50f
    test r12, r12
    jz 20f
    cmp qword ptr [rsp + D_IDXCHK], 0
    jne 30f
    jmp 50f

20: # --check, rowid table: seek this rowid, and the previous rowid + 1
    mov rsi, qword ptr [rsp + (D_CUR + CUR_ROWID)]
    mov qword ptr [rsp + D_SCR], rsi
    lea rdi, [rsp + D_CHK]
    call _bt_seek_rowid
    test rax, rax
    jnz 99f
    test rdx, rdx
    jnz 21f
    test rcx, rcx
    jz 21f
    mov rax, qword ptr [rsp + (D_CHK + CUR_ROWID)]
    cmp rax, qword ptr [rsp + D_SCR]
    je 22f
21: mov rdi, rbx
    LSTR rsi, "seek of an existing rowid failed"
    call dump_fail
22: cmp qword ptr [rsp + D_HAVE], 0
    je 24f
    mov rsi, qword ptr [rsp + (D_TMP + 8)]
    mov rax, 0x7fffffffffffffff
    cmp rsi, rax
    je 24f
    lea rdi, [rsp + D_CHK]
    inc rsi
    call _bt_seek_rowid
    test rax, rax
    jnz 99f
    test rdx, rdx
    jnz 23f
    mov rax, qword ptr [rsp + (D_CHK + CUR_ROWID)]
    cmp rax, qword ptr [rsp + D_SCR]
    je 24f
23: mov rdi, rbx
    LSTR rsi, "seek of the previous rowid + 1 did not land on the next row"
    call dump_fail
24: mov rax, qword ptr [rsp + D_SCR]
    mov qword ptr [rsp + (D_TMP + 8)], rax
    mov qword ptr [rsp + D_HAVE], 1
    jmp 50f

30: # --check, index: the full key, then the first entry of a new first column
    lea rdi, [rsp + D_CHK]
    mov rsi, r15
    mov rdx, qword ptr [rsp + D_NCOLS]
    lea rcx, [rsp + D_KI]
    call _bt_seek_index
    test rax, rax
    jnz 99f
    test rdx, rdx
    jnz 31f
    test rcx, rcx
    jz 31f
    lea rdi, [rsp + D_CHK]
    mov rsi, r13
    mov rdx, r14
    call chk_same
    test rax, rax
    jnz 32f
31: mov rdi, rbx
    LSTR rsi, "seek of an existing key failed"
    call dump_fail
32: cmp qword ptr [rsp + D_NCOLS], 0
    je 36f
    cmp qword ptr [rsp + D_HAVE], 0
    je 34f
    mov rdi, qword ptr [rip + _dump_prev]   # first column of the previous entry
    mov rsi, qword ptr [rip + _dump_prevlen]
    lea rdx, [rsp + (D_TMP + 16)]
    mov ecx, 1
    xor r8d, r8d
    call _rec_decode
    test rdx, rdx
    jnz 96f
    test rax, rax
    jz 34f
    lea rdi, [rsp + (D_TMP + 16)]
    mov rsi, r15
    xor edx, edx
    cmp qword ptr [rsp + (D_KI + KI_N)], 0
    je 33f
    mov rdx, qword ptr [rsp + (D_KI + KI_COLS)]
33: call _sq_value_cmp
    test rax, rax
    jz 36f
34: lea rdi, [rsp + D_CHK]
    mov rsi, r15
    mov edx, 1
    lea rcx, [rsp + D_KI]
    call _bt_seek_index
    test rax, rax
    jnz 99f
    test rdx, rdx
    jnz 35f
    test rcx, rcx
    jz 35f
    lea rdi, [rsp + D_CHK]
    mov rsi, r13
    mov rdx, r14
    call chk_same
    test rax, rax
    jnz 36f
35: mov rdi, rbx
    LSTR rsi, "seek of a first-column prefix did not land on its first entry"
    call dump_fail
36: mov rdi, r13
    mov rsi, r14
    call dump_save_prev
    test rax, rax
    jnz 99f
    mov qword ptr [rsp + D_HAVE], 1

50: lea rdi, [rsp + D_CUR]
    call _bt_next
    jmp 10b

80: # end: past the last rowid there is nothing
    test qword ptr [rip + _dump_flags], DF_CHECK
    jz 90f
    test r12, r12
    jnz 90f
    cmp qword ptr [rsp + D_HAVE], 0
    je 90f
    mov rsi, qword ptr [rsp + (D_TMP + 8)]
    mov rax, 0x7fffffffffffffff
    cmp rsi, rax
    je 90f
    lea rdi, [rsp + D_CHK]
    inc rsi
    call _bt_seek_rowid
    test rax, rax
    jnz 99f
    test rdx, rdx
    jnz 90f
    mov rdi, rbx
    LSTR rsi, "seek past the last rowid is not at eof"
    call dump_fail
90: mov eax, SQ_OK
    LEAVE
96: mov rax, rdx                    # _rec_decode's err
    jmp 99f
97: mov rax, rcx                    # _bt_payload's err
    jmp 99f
98: mov eax, SQ_NOMEM
99: LEAVE

# int _db_dump_command(argc, argv)
#   rbx argc, r12 argv, r13 path, r14 flags, r15 arg index / pager,
#   [rsp] arg / schema / err, [rsp+8] entry, [rsp+16] entries left
FN _db_dump_command
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    xor r13d, r13d                  # path
    xor r14d, r14d                  # flags
    mov r15d, 2
1:  cmp r15, rbx
    jge 3f
    mov rax, qword ptr [r12 + r15 * 8]
    mov qword ptr [rsp], rax
    inc r15
    mov rdi, rax
    LSTR rsi, "--all"
    call _str_cmp_eq
    test rax, rax
    jz 2f
    or r14, DF_ALL
    jmp 1b
2:  mov rdi, qword ptr [rsp]
    LSTR rsi, "--check"
    call _str_cmp_eq
    test rax, rax
    jz 21f
    or r14, DF_CHECK
    jmp 1b
21: mov rdi, qword ptr [rsp]
    LSTR rsi, "--reread"
    call _str_cmp_eq
    test rax, rax
    jz 22f
    or r14, DF_REREAD
    jmp 1b
22: mov r13, qword ptr [rsp]
    jmp 1b
3:  test r13, r13
    jz 95f
    mov qword ptr [rip + _dump_flags], r14
    mov qword ptr [rip + _dump_used], 0
    mov qword ptr [rip + _dump_fails], 0
    mov qword ptr [rip + _dump_pager], 0
    call _arena_reset
    mov rdi, r13
    xor esi, esi
    call _pager_open
    test rdx, rdx
    jnz 90f
    mov r15, rax
    mov qword ptr [rip + _dump_pager], r15
30: mov rdi, r15
    call _pager_begin_read
    test rax, rax
    jnz 91f
    mov rdi, r15
    call _schema_get
    test rdx, rdx
    jnz 90f
    mov qword ptr [rip + _dump_schema], rax
    mov qword ptr [rsp], rax
    test r14, DF_ALL                # --all: sqlite_schema first
    jz 4f
    lea rdi, [rip + _dump_master]
    lea rax, [rip + l_master]
    mov qword ptr [rdi + SE_NAME], rax
    mov qword ptr [rdi + SE_NAMELEN], 13
    mov qword ptr [rdi + SE_TBL], rax
    mov qword ptr [rdi + SE_TBLLEN], 13
    mov qword ptr [rdi + SE_ROOT], 1
    xor esi, esi
    call dump_tree
    test rax, rax
    jnz 91f
4:  mov rax, qword ptr [rsp]
    mov rcx, qword ptr [rax + SCH_ENTRIES]
    mov qword ptr [rsp + 8], rcx
    mov rcx, qword ptr [rax + SCH_COUNT]
    mov qword ptr [rsp + 16], rcx
5:  cmp qword ptr [rsp + 16], 0
    je 8f
    mov rax, qword ptr [rsp + 8]
    cmp qword ptr [rax + SE_ROOT], 0
    je 7f
    test r14, DF_ALL
    jnz 6f
    mov rdi, qword ptr [rax + SE_NAME]
    mov rsi, qword ptr [rax + SE_NAMELEN]
    cmp rsi, 7
    jb 6f
    mov esi, 7
    LSTR rdx, "sqlite_"
    mov ecx, 7
    call _coll_nocase
    test rax, rax
    jz 7f
6:  mov rdi, qword ptr [rsp + 8]
    mov rax, qword ptr [rdi + SE_KIND]
    mov esi, 2
    cmp rax, SEK_INDEX
    je 61f
    cmp rax, SEK_TABLE
    jne 7f
    mov rsi, qword ptr [rdi + SE_FLAGS]
    and rsi, SEF_WITHOUT_ROWID
61: call dump_tree
    test rax, rax
    jnz 91f
7:  add qword ptr [rsp + 8], SE_SIZE
    dec qword ptr [rsp + 16]
    jmp 5b
8:  call dump_flush
    test r14, DF_REREAD             # --reread: wait for a line, dump again
    jz 81f
    and r14, ~DF_REREAD
    mov rdi, r15
    call _pager_end_read
82: xor edi, edi
    lea rsi, [rip + _dump_byte]
    mov edx, 1
    call _read
    cmp rax, 1
    jne 30b
    movzx eax, byte ptr [rip + _dump_byte]
    cmp eax, 10
    jne 82b
    jmp 30b
81: mov rdi, r15
    call _pager_close
    xor eax, eax
    cmp qword ptr [rip + _dump_fails], 0
    setne al
    LEAVE

90: mov rax, rdx                    # err in rdx
91: mov qword ptr [rsp], rax        # err in rax
    call dump_flush
    LSTR rdi, "db:dump: "
    call _eprint_cstr
    mov rdi, qword ptr [rsp]
    call _sq_errstr
    mov rdi, rax
    call _eprint_cstr
    LSTR rdi, "\n"
    call _eprint_cstr
    mov rdi, qword ptr [rip + _dump_pager]
    call _pager_close
    mov eax, 1
    LEAVE
95: LSTR rdi, "Usage: laravel db:dump [--all] [--check] [--reread] <file>\n"
    call _eprint_cstr
    mov eax, 1
    LEAVE
