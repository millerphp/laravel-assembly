# ============================================================================
#  ALTER TABLE (x86-64 port of Alter.arm64.s) — D4 part B: RENAME TO,
#  RENAME COLUMN, ADD COLUMN, DROP COLUMN. The stored CREATE statements are
#  rewritten token by token (identifiers equal to the old name get the new
#  one; SQLite's renameEdit works on the parse tree, so a column of another
#  table with the same name in a view or trigger is renamed here too — see
#  ENGINE.md).
#  Contract: framework/View/ENGINE.md, "SQL engine — writes".
#
#  Register mapping: x19..x23 → rbx, r12..r15; arm callee-saved registers
#  beyond those live in ENTER locals (noted per function).
# ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"

SECTION_CSTRING
l_empty:    .asciz ""
l_q:        .asciz "\""
l_nosuchtab: .asciz "no such table: "
l_sysalt1:  .asciz "table "
l_sysalt2:  .asciz " may not be altered"
l_master:   .asciz "sqlite_master"
l_viewalt1: .asciz "view "
l_taken:    .asciz "there is already another table or index with this name: "
l_reserved: .asciz "object name reserved for internal use: "
l_nocol:    .asciz "no such column: \""
l_dupcol:   .asciz "duplicate column name: "
l_addview:  .asciz "Cannot add a column to a view"
l_addpk:    .asciz "Cannot add a PRIMARY KEY column"
l_adduq:    .asciz "Cannot add a UNIQUE column"
l_addnn:    .asciz "Cannot add a NOT NULL column with default value NULL"
l_droppk:   .asciz "cannot drop PRIMARY KEY column: \""
l_dropuq:   .asciz "cannot drop UNIQUE column: \""
l_dropone:  .asciz "cannot drop column \""
l_dropone2: .asciz "\": no other columns exist"
l_ixerr1:   .asciz "error in index "
l_ixerr2:   .asciz " after drop column: no such column: "
l_comma:    .asciz ", "
l_autoidx:  .asciz "sqlite_autoindex_"
l_seq:      .asciz "sqlite_sequence"
l_errtab:   .asciz "error in table "
l_afterren: .asciz " after rename: duplicate column name: "
l_afterdrop: .asciz " after drop column: no such column: "

SECTION_TEXT

# (cstr, n) rewrite(sql, len, old, olen, repl_cstr) — identifiers equal to
# old replaced; n = how many (rdx)
#   rbx sql, r12 len, r13 old, r14 olen, r15 token;
#   locals: repl, n (arm [sp], [sp + 8]), out (x24), copied up to (x25)
.equ RW_REPL, 0
.equ RW_N, 8
.equ RW_OUT, 16
.equ RW_AT, 24
rewrite:
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov qword ptr [rsp + RW_REPL], r8
    mov qword ptr [rsp + RW_N], 0
    mov rdi, rbx
    mov rsi, r12
    call _sql_lex
    mov r15, rax                        # tokens
    LA rax, l_empty                     # out
    mov qword ptr [rsp + RW_OUT], rax
    mov qword ptr [rsp + RW_AT], rbx    # copied up to
1:  mov rax, qword ptr [r15 + TK_TYPE]
    test rax, rax
    jz 8f
    cmp rax, T_QID
    ja 7f
    cmp rax, T_ID
    jb 7f
    mov rdi, qword ptr [r15 + TK_PTR]
    mov rsi, qword ptr [r15 + TK_PTR + 8]
    mov rdx, r13
    mov rcx, r14
    call _sqlw_name_eq
    test rax, rax
    jz 7f
    mov rdi, qword ptr [rsp + RW_OUT]
    mov rsi, qword ptr [rsp + RW_AT]
    mov rdx, qword ptr [r15 + TK_SRC]
    sub rdx, rsi
    mov rcx, qword ptr [rsp + RW_REPL]
    call _sql_msg
    mov qword ptr [rsp + RW_OUT], rax
    mov rax, qword ptr [r15 + TK_SRC]
    add rax, qword ptr [r15 + TK_SLEN]
    mov qword ptr [rsp + RW_AT], rax
    inc qword ptr [rsp + RW_N]
7:  add r15, TK_SIZE
    jmp 1b
8:  mov rdi, qword ptr [rsp + RW_OUT]
    mov rsi, qword ptr [rsp + RW_AT]
    lea rdx, [rbx + r12]
    sub rdx, rsi
    xor ecx, ecx
    call _sql_msg
    mov rdx, qword ptr [rsp + RW_N]
    LEAVE

# cstr quoted(ptr, len) — "name" ("" doubled)
#   rbx ptr, r12 len, r13 buffer; r8 out, r9 in
quoted:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    lea rdi, [r12 * 2 + 3]
    call _sql_alloc
    mov r13, rax
    mov byte ptr [r13], '"'
    mov r8d, 1
    xor r9d, r9d
1:  cmp r9, r12
    jae 2f
    movzx eax, byte ptr [rbx + r9]
    mov byte ptr [r13 + r8], al
    inc r8
    inc r9
    cmp al, '"'
    jne 1b
    mov byte ptr [r13 + r8], al
    inc r8
    jmp 1b
2:  mov byte ptr [r13 + r8], '"'
    mov rax, r13
    LEAVE

# TB* alter_target(ws) — the table (errors as SQLite)
#   rbx ws, r12 TB
alter_target:
    ENTER
    mov rbx, rdi
    mov rdi, qword ptr [rbx + WS_NAME]
    mov rsi, qword ptr [rbx + WS_NAME + 8]
    call _sql_find_table
    test rax, rax
    jz 90f
    mov r12, rax
    mov rdi, qword ptr [r12 + TB_NAME]
    mov rsi, qword ptr [r12 + TB_NAME + 8]
    call _dd_reserved
    test rax, rax
    jnz 91f
    mov rax, r12
    LEAVE
90: LA rdi, l_nosuchtab
    mov rsi, qword ptr [rbx + WS_NAME]
    mov rdx, qword ptr [rbx + WS_NAME + 8]
    xor ecx, ecx
    call _dd_thr
91: LA rdi, l_sysalt1
    mov rsi, qword ptr [r12 + TB_NAME]
    mov rdx, qword ptr [r12 + TB_NAME + 8]
    cmp qword ptr [r12 + TB_ROOT], 1
    jne 1f
    LA rsi, l_master
    mov edx, 13
1:  LA rcx, l_sysalt2
    call _dd_thr

# LIST changed_rows(old ptr, len, repl, tbl ptr, len, mode) — schema rows
# rewritten (mode 0: every entry; 1: entries on the table and views)
# (6 arguments; the table name doubles as the "on the table" test)
#   rbx LIST, r12 i, r13 entry, r14 text, r15 row; the arguments at
#   [rsp] (old), [rsp + 16] (repl), [rsp + 24] (tbl), [rsp + 40] (mode)
changed_rows:
    ENTER 48
    mov qword ptr [rsp], rdi
    mov qword ptr [rsp + 8], rsi
    mov qword ptr [rsp + 16], rdx
    mov qword ptr [rsp + 24], rcx
    mov qword ptr [rsp + 32], r8
    mov qword ptr [rsp + 40], r9
    xor ebx, ebx                        # LIST
    xor r12d, r12d
1:  mov rdi, r12
    call _dd_se_at
    test rax, rax
    jz 9f
    inc r12
    mov r13, rax
    cmp qword ptr [r13 + SE_SQL], 0
    je 1b
    cmp qword ptr [rsp + 40], 0
    je 3f
    mov rdi, qword ptr [r13 + SE_TBL]   # mode 1: on the table, or a view
    mov rsi, qword ptr [r13 + SE_TBL + 8]
    mov rdx, qword ptr [rsp + 24]
    mov rcx, qword ptr [rsp + 32]
    call _sqlw_name_eq
    test rax, rax
    jnz 3f
    cmp qword ptr [r13 + SE_KIND], SEK_VIEW
    jne 1b
    mov rdi, qword ptr [r13 + SE_SQL]   # ... that names the table
    mov rsi, qword ptr [r13 + SE_SQL + 8]
    mov rdx, qword ptr [rsp + 24]
    mov rcx, qword ptr [rsp + 32]
    LA r8, l_empty
    call rewrite
    test rdx, rdx
    jz 1b
3:  mov rdi, qword ptr [r13 + SE_SQL]
    mov rsi, qword ptr [r13 + SE_SQL + 8]
    mov rdx, qword ptr [rsp]
    mov rcx, qword ptr [rsp + 8]
    mov r8, qword ptr [rsp + 16]
    call rewrite
    test rdx, rdx
    jz 1b
    mov r14, rax
    mov rdi, r13
    call _dd_se_row
    mov r15, rax
    mov rdi, r14
    call _str_len
    mov rcx, rax
    mov rdx, r14
    mov rdi, r15
    mov esi, 4
    call _dd_set_text
    mov rdi, rbx
    mov rsi, r15
    call _list_push
    mov rbx, rax
    jmp 1b
9:  mov rax, rbx
    LEAVE

# void put_all(list)
#   rbx list, r12 i
put_all:
    ENTER
    mov rbx, rdi
    test rbx, rbx
    jz 9f
    xor r12d, r12d
1:  cmp r12, qword ptr [rbx + L_N]
    jae 9f
    mov rax, qword ptr [rbx + L_DATA]
    mov rdi, qword ptr [rax + r12 * 8]
    inc r12
    call _dd_sch_put
    jmp 1b
9:  LEAVE

# bool slot_name_eq(row, i, ptr, len) — a TEXT slot equal (case-insensitive)
# (tail call: ptr, len are already rdx, rcx)
slot_name_eq:
    imul rsi, rsi, 24
    add rsi, rdi
    cmp qword ptr [rsi], V_STR
    jne 8f
    mov rdi, qword ptr [rsi + 8]
    mov rsi, qword ptr [rsi + 16]
    jmp _sqlw_name_eq
8:  xor eax, eax
    ret

# void _dd_rename(ws) — ALTER TABLE t RENAME TO u
#   rbx ws (x19), r12 TB (x20), r13 LIST (x21), r14 i / wt (x22),
#   r15 entry / rows (x23); locals j (x24), row (x25), text (x26)
.equ RN_X24, 0
.equ RN_X25, 8
.equ RN_X26, 16
FN _dd_rename
    ENTER 32
    mov rbx, rdi
    call alter_target
    mov r12, rax
    mov rdi, qword ptr [rbx + WS_NAME2]
    mov rsi, qword ptr [rbx + WS_NAME2 + 8]
    call _dd_reserved
    test rax, rax
    jnz 91f
    mov rdi, qword ptr [rbx + WS_NAME2]
    mov rsi, qword ptr [rbx + WS_NAME2 + 8]
    call _dd_find
    test rax, rax
    jnz 90f
    mov rdi, qword ptr [rbx + WS_NAME2]
    mov rsi, qword ptr [rbx + WS_NAME2 + 8]
    call quoted
    mov rdx, rax
    mov rdi, qword ptr [r12 + TB_NAME]
    mov rsi, qword ptr [r12 + TB_NAME + 8]
    mov rcx, rdi
    mov r8, rsi
    xor r9d, r9d
    call changed_rows
    mov r13, rax                        # + rows on the table (names, tbl_name)
    xor r14d, r14d
1:  mov rdi, r14
    call _dd_se_at
    test rax, rax
    jz 5f
    inc r14
    mov r15, rax
    mov rdi, qword ptr [r15 + SE_TBL]
    mov rsi, qword ptr [r15 + SE_TBL + 8]
    mov rdx, qword ptr [r12 + TB_NAME]
    mov rcx, qword ptr [r12 + TB_NAME + 8]
    call _sqlw_name_eq
    test rax, rax
    jz 1b
    mov qword ptr [rsp + RN_X24], 0     # already rewritten?
    test r13, r13
    jz 3f
2:  mov rax, qword ptr [rsp + RN_X24]
    cmp rax, qword ptr [r13 + L_N]
    jae 3f
    mov rcx, qword ptr [r13 + L_DATA]
    mov rcx, qword ptr [rcx + rax * 8]
    mov qword ptr [rsp + RN_X25], rcx
    inc qword ptr [rsp + RN_X24]
    mov rax, qword ptr [rcx + 5 * 24 + 8]
    cmp rax, qword ptr [r15 + SE_ROWID]
    jne 2b
    jmp 4f
3:  mov rdi, r15
    call _dd_se_row
    mov qword ptr [rsp + RN_X25], rax
    mov rsi, rax
    mov rdi, r13
    call _list_push
    mov r13, rax
4:  mov rdi, qword ptr [rsp + RN_X25]   # tbl_name; the table's own name
    mov esi, 2
    mov rdx, qword ptr [rbx + WS_NAME2]
    mov rcx, qword ptr [rbx + WS_NAME2 + 8]
    call _dd_set_text
    mov rdi, qword ptr [rsp + RN_X25]
    mov esi, 1
    mov rdx, qword ptr [r12 + TB_NAME]
    mov rcx, qword ptr [r12 + TB_NAME + 8]
    call slot_name_eq
    test rax, rax
    jz 41f
    mov rdi, qword ptr [rsp + RN_X25]
    mov esi, 1
    mov rdx, qword ptr [rbx + WS_NAME2]
    mov rcx, qword ptr [rbx + WS_NAME2 + 8]
    call _dd_set_text
    jmp 1b
41: cmp qword ptr [r15 + SE_SQL], 0     # sqlite_autoindex_<old>_N
    jne 1b
    LA rdi, l_autoidx
    mov rsi, qword ptr [rbx + WS_NAME2]
    mov rdx, qword ptr [rbx + WS_NAME2 + 8]
    xor ecx, ecx
    call _sql_msg
    mov qword ptr [rsp + RN_X26], rax
    mov rcx, qword ptr [r12 + TB_NLEN]  # "_N"
    add rcx, 17
    mov rsi, qword ptr [r15 + SE_NAME]
    add rsi, rcx
    mov rdx, qword ptr [r15 + SE_NAME + 8]
    sub rdx, rcx
    mov rdi, qword ptr [rsp + RN_X26]
    xor ecx, ecx
    call _sql_msg
    mov qword ptr [rsp + RN_X26], rax
    mov rdi, rax
    call _str_len
    mov rcx, rax
    mov rdx, qword ptr [rsp + RN_X26]
    mov rdi, qword ptr [rsp + RN_X25]
    mov esi, 1
    call _dd_set_text
    jmp 1b
5:  mov rdi, r13
    call put_all
    LA rdi, l_seq                       # sqlite_sequence: the name
    mov esi, 15
    call _sql_find_table
    test rax, rax
    jz 8f
    mov rdi, rax
    call _dw_wt
    mov r14, rax
    mov rdi, rax
    call _dd_rows
    mov r15, rax
    test r15, r15
    jz 8f
    mov qword ptr [rsp + RN_X24], 0
6:  mov rax, qword ptr [rsp + RN_X24]
    cmp rax, qword ptr [r15 + L_N]
    jae 8f
    mov rcx, qword ptr [r15 + L_DATA]
    mov rcx, qword ptr [rcx + rax * 8]
    mov qword ptr [rsp + RN_X25], rcx
    inc qword ptr [rsp + RN_X24]
    mov rdi, rcx
    xor esi, esi
    mov rdx, qword ptr [r12 + TB_NAME]
    mov rcx, qword ptr [r12 + TB_NAME + 8]
    call slot_name_eq
    test rax, rax
    jz 6b
    mov rdi, qword ptr [rsp + RN_X25]
    xor esi, esi
    mov rdx, qword ptr [rbx + WS_NAME2]
    mov rcx, qword ptr [rbx + WS_NAME2 + 8]
    call _dd_set_text
    mov rdi, r14
    mov rsi, qword ptr [rsp + RN_X25]
    call _dw_table_put
    jmp 6b
8:  call _dd_done
    LEAVE
90: LA rdi, l_taken
    mov rsi, qword ptr [rbx + WS_NAME2]
    mov rdx, qword ptr [rbx + WS_NAME2 + 8]
    xor ecx, ecx
    call _dd_thr
91: LA rdi, l_reserved
    mov rsi, qword ptr [rbx + WS_NAME2]
    mov rdx, qword ptr [rbx + WS_NAME2 + 8]
    xor ecx, ecx
    call _dd_thr

# void _dd_rename_col(ws) — ALTER TABLE t RENAME COLUMN a TO b
#   rbx ws, r12 TB
FN _dd_rename_col
    ENTER
    mov rbx, rdi
    call alter_target
    mov r12, rax
    test qword ptr [r12 + TB_FLAGS], TBF_VIEW
    jnz 92f
    mov rdi, r12
    mov rsi, qword ptr [rbx + WS_NAME2]
    mov rdx, qword ptr [rbx + WS_NAME2 + 8]
    call _sql_tb_col
    test rax, rax
    js 90f
    mov rdi, r12
    mov rsi, qword ptr [rbx + WS_NAME3]
    mov rdx, qword ptr [rbx + WS_NAME3 + 8]
    call _sql_tb_col
    test rax, rax
    jns 91f
    LA rdi, l_empty
    mov rsi, qword ptr [rbx + WS_NAME3]
    mov rdx, qword ptr [rbx + WS_NAME3 + 8]
    call _dd_ident
    mov rdx, rax
    mov rdi, qword ptr [rbx + WS_NAME2]
    mov rsi, qword ptr [rbx + WS_NAME2 + 8]
    mov rcx, qword ptr [r12 + TB_NAME]
    mov r8, qword ptr [r12 + TB_NAME + 8]
    mov r9d, 1
    call changed_rows
    mov rdi, rax
    call put_all
    call _dd_done
    LEAVE
90: LA rdi, l_nocol
    mov rsi, qword ptr [rbx + WS_NAME2]
    mov rdx, qword ptr [rbx + WS_NAME2 + 8]
    LA rcx, l_q
    call _dd_thr
91: LA rdi, l_errtab                    # error in table t after rename: ...
    mov rsi, qword ptr [r12 + TB_NAME]
    mov rdx, qword ptr [r12 + TB_NAME + 8]
    LA rcx, l_afterren
    call _sql_msg
    mov rdi, rax
    mov rsi, qword ptr [rbx + WS_NAME3]
    mov rdx, qword ptr [rbx + WS_NAME3 + 8]
    xor ecx, ecx
    call _dd_thr
92: LA rdi, l_viewalt1
    mov rsi, qword ptr [r12 + TB_NAME]
    mov rdx, qword ptr [r12 + TB_NAME + 8]
    LA rcx, l_sysalt2
    call _dd_thr

# (open, close) parens(sql, len) — offsets of the definition's outer '(' and
# its matching ')' (rax, rdx)
#   rbx sql, r12 token, r13 depth, r14 open
parens:
    ENTER
    mov rbx, rdi
    call _sql_lex
    mov r12, rax
    xor r13d, r13d                      # depth
    mov r14, -1
1:  mov rax, qword ptr [r12 + TK_TYPE]
    test rax, rax
    jz 9f
    cmp rax, T_OP
    jne 7f
    mov rcx, qword ptr [r12 + TK_AUX]
    cmp rcx, O_LP
    jne 2f
    test r13, r13
    jnz 11f
    mov r14, qword ptr [r12 + TK_SRC]
    sub r14, rbx
11: inc r13
    jmp 7f
2:  cmp rcx, O_RP
    jne 7f
    dec r13
    jnz 7f
    mov rdx, qword ptr [r12 + TK_SRC]
    sub rdx, rbx
    mov rax, r14
    LEAVE
7:  add r12, TK_SIZE
    jmp 1b
9:  xor eax, eax
    xor edx, edx
    LEAVE

# void _dd_add_col(ws) — ALTER TABLE t ADD [COLUMN] def
#   rbx ws (x19), r12 TB (x20), r13 definition TB (x21), r14 its column
#   (x22), r15 SQL ptr (x23); locals SQL len (x24), offset / text (x25),
#   row (x26)
.equ AC_X24, 0
.equ AC_X25, 8
.equ AC_X26, 16
FN _dd_add_col
    ENTER 32
    mov rbx, rdi
    call alter_target
    mov r12, rax
    test qword ptr [r12 + TB_FLAGS], TBF_VIEW
    jnz 90f
    mov r13, qword ptr [rbx + WS_AUX]   # the one-column TB of the definition
    mov r14, qword ptr [r13 + TB_COLS]
    mov rdi, r12
    mov rsi, qword ptr [r14 + CO_NAME]
    mov rdx, qword ptr [r14 + CO_NAME + 8]
    call _sql_tb_col
    test rax, rax
    jns 95f
    mov rax, qword ptr [r13 + TB_UNIQ]
    test rax, rax
    jz 2f
    mov rax, qword ptr [rax + L_DATA]   # a PRIMARY KEY / UNIQUE constraint
    mov rax, qword ptr [rax]
    mov rdi, qword ptr [rax]
    LSTR rsi, "pk"
    call _str_cmp_eq
    test rax, rax
    jnz 91f
    jmp 92f
2:  test qword ptr [r14 + CO_FLAGS], COF_NOTNULL  # NOT NULL without a default:
    jz 3f                               # only on an empty table
    cmp qword ptr [r14 + CO_DFLT], 0
    jne 3f
    test qword ptr [r14 + CO_FLAGS], COF_GEN
    jnz 3f
    mov rdi, r12
    call _dw_wt
    mov rdi, rax
    call _dd_rows
    test rax, rax
    jnz 93f
3:  mov rax, qword ptr [r12 + TB_SE]    # the new text: ", def" before the last ')'
    mov r15, qword ptr [rax + SE_SQL]
    mov rcx, qword ptr [rax + SE_SQL + 8]
    mov qword ptr [rsp + AC_X24], rcx
    mov rdi, r15
    mov rsi, rcx
    call parens
    mov qword ptr [rsp + AC_X25], rdx
    LA rdi, l_empty
    mov rsi, r15
    mov rdx, qword ptr [rsp + AC_X25]
    LA rcx, l_comma
    call _sql_msg
    mov rdi, rax
    mov rsi, qword ptr [rbx + WS_DEF]
    mov rdx, qword ptr [rbx + WS_DEF + 8]
    xor ecx, ecx
    call _sql_msg
    mov rdi, rax
    mov rsi, r15
    add rsi, qword ptr [rsp + AC_X25]
    mov rdx, qword ptr [rsp + AC_X24]
    sub rdx, qword ptr [rsp + AC_X25]
    xor ecx, ecx
    call _sql_msg
    mov qword ptr [rsp + AC_X25], rax
    mov rdi, qword ptr [r12 + TB_SE]
    call _dd_se_row
    mov qword ptr [rsp + AC_X26], rax
    mov rdi, qword ptr [rsp + AC_X25]
    call _str_len
    mov rcx, rax
    mov rdx, qword ptr [rsp + AC_X25]
    mov rdi, qword ptr [rsp + AC_X26]
    mov esi, 4
    call _dd_set_text
    mov rdi, qword ptr [rsp + AC_X26]
    call _dd_sch_put
    call _dd_done
    LEAVE
90: LA rdi, l_addview
    call _sql_throw
91: LA rdi, l_addpk
    call _sql_throw
92: LA rdi, l_adduq
    call _sql_throw
93: LA rdi, l_addnn
    call _sql_throw
95: LA rdi, l_dupcol
    mov rsi, qword ptr [r14 + CO_NAME]
    mov rdx, qword ptr [r14 + CO_NAME + 8]
    xor ecx, ecx
    call _dd_thr

# void _dd_drop_col(ws) — ALTER TABLE t DROP [COLUMN] c
#   rbx ws (x19), r12 TB (x20), r13 column index (x21), r14 CO (x22),
#   r15 TB_IDX / SQL ptr / wt (x23); locals: the old rows (arm [sp]),
#   x24..x28
.equ DC_ROWS, 0
.equ DC_X24, 8
.equ DC_X25, 16
.equ DC_X26, 24
.equ DC_X27, 32
.equ DC_X28, 40
FN _dd_drop_col
    ENTER 48
    mov rbx, rdi
    call alter_target
    mov r12, rax
    mov rdi, r12
    mov rsi, qword ptr [rbx + WS_NAME2]
    mov rdx, qword ptr [rbx + WS_NAME2 + 8]
    call _sql_tb_col
    test rax, rax
    js 90f
    mov r13, rax                        # the column
    imul r14, r13, CO_SIZE
    add r14, qword ptr [r12 + TB_COLS]
    cmp qword ptr [r14 + CO_PK], 0
    jne 91f
    cmp qword ptr [r12 + TB_NCOL], 1
    jbe 93f
    mov r15, qword ptr [r12 + TB_IDX]   # indexes on it
    test r15, r15
    jz 3f
    mov qword ptr [rsp + DC_X24], 0
1:  mov rax, qword ptr [rsp + DC_X24]
    cmp rax, qword ptr [r15 + L_N]
    jae 3f
    mov rcx, qword ptr [r15 + L_DATA]
    mov rcx, qword ptr [rcx + rax * 8]
    mov qword ptr [rsp + DC_X25], rcx
    inc qword ptr [rsp + DC_X24]
    mov qword ptr [rsp + DC_X26], 0
2:  mov rcx, qword ptr [rsp + DC_X25]
    mov rax, qword ptr [rsp + DC_X26]
    cmp rax, qword ptr [rcx + IX_NKEY]
    jae 1b
    mov rdx, qword ptr [rcx + IX_COLS]
    mov rdx, qword ptr [rdx + rax * 8]
    inc qword ptr [rsp + DC_X26]
    cmp rdx, r13
    jne 2b
    mov rax, qword ptr [rcx + IX_ORIGIN]  # a UNIQUE constraint / an index
    cmp byte ptr [rax], 'u'
    jne 21f
    mov rdi, r12                        # the column's own UNIQUE, or a table
    mov rsi, r13                        # constraint naming it
    call uq_of_col
    test rax, rax
    jnz 92f
    LA rdi, l_errtab
    mov rsi, qword ptr [r12 + TB_NAME]
    mov rdx, qword ptr [r12 + TB_NAME + 8]
    LA rcx, l_afterdrop
    call _sql_msg
    mov rdi, rax
    mov rsi, qword ptr [r14 + CO_NAME]
    mov rdx, qword ptr [r14 + CO_NAME + 8]
    xor ecx, ecx
    call _dd_thr
21: mov rax, qword ptr [rsp + DC_X25]
    LA rdi, l_ixerr1
    mov rsi, qword ptr [rax + IX_NAME]
    mov rdx, qword ptr [rax + IX_NAME + 8]
    LA rcx, l_ixerr2
    call _sql_msg
    mov rdi, rax
    mov rsi, qword ptr [r14 + CO_NAME]
    mov rdx, qword ptr [r14 + CO_NAME + 8]
    xor ecx, ecx
    call _dd_thr
3:  # the rows, read with the old layout
    mov rdi, r12
    call _dw_wt
    mov rdi, rax
    call _dd_rows
    mov qword ptr [rsp + DC_ROWS], rax
    # the text: the definition (and the separating comma) taken out
    mov rax, qword ptr [r12 + TB_SE]
    mov r15, qword ptr [rax + SE_SQL]
    mov rcx, qword ptr [rax + SE_SQL + 8]
    mov qword ptr [rsp + DC_X24], rcx
    mov rdi, r15
    mov rsi, rcx
    mov rdx, r13
    mov rcx, qword ptr [r12 + TB_NCOL]
    call col_cut
    mov qword ptr [rsp + DC_X25], rax   # cut from
    mov qword ptr [rsp + DC_X26], rdx   # cut to
    LA rdi, l_empty
    mov rsi, r15
    mov rdx, qword ptr [rsp + DC_X25]
    xor ecx, ecx
    call _sql_msg
    mov rdi, rax
    mov rsi, r15
    add rsi, qword ptr [rsp + DC_X26]
    mov rdx, qword ptr [rsp + DC_X24]
    sub rdx, qword ptr [rsp + DC_X26]
    xor ecx, ecx
    call _sql_msg
    mov qword ptr [rsp + DC_X25], rax
    mov rdi, qword ptr [r12 + TB_SE]
    call _dd_se_row
    mov qword ptr [rsp + DC_X26], rax
    mov rdi, qword ptr [rsp + DC_X25]
    call _str_len
    mov rcx, rax
    mov rdx, qword ptr [rsp + DC_X25]
    mov rdi, qword ptr [rsp + DC_X26]
    mov esi, 4
    call _dd_set_text
    mov rdi, qword ptr [rsp + DC_X26]
    call _dd_sch_put
    mov rax, qword ptr [rsp + DC_ROWS]  # the old rows
    mov qword ptr [rsp + DC_X27], rax
    mov rax, qword ptr [r12 + TB_NCOL]  # old column count
    mov qword ptr [rsp + DC_X28], rax
    call _dd_done
    # every row again without the column (the table b-tree only)
    mov rdi, qword ptr [rbx + WS_NAME]
    mov rsi, qword ptr [rbx + WS_NAME + 8]
    call _sql_find_table
    mov rdi, rax
    call _dw_wt
    mov r15, rax
    cmp qword ptr [rsp + DC_X27], 0
    je 9f
    mov qword ptr [rsp + DC_X24], 0
5:  mov rax, qword ptr [rsp + DC_X24]
    mov rcx, qword ptr [rsp + DC_X27]
    cmp rax, qword ptr [rcx + L_N]
    jae 9f
    mov rcx, qword ptr [rcx + L_DATA]
    mov rcx, qword ptr [rcx + rax * 8]
    mov qword ptr [rsp + DC_X25], rcx
    inc qword ptr [rsp + DC_X24]
    mov rdi, qword ptr [rsp + DC_X28]
    call _dw_row
    mov qword ptr [rsp + DC_X26], rax
    mov r10, qword ptr [rsp + DC_X25]   # (no calls in the copy loop:
    xor r8d, r8d                        # r8 old slot, r9 new slot,
    xor r9d, r9d                        # r10 old row, rax new row)
6:  cmp r8, qword ptr [rsp + DC_X28]
    ja 7f
    cmp r8, r13
    je 61f
    imul rcx, r8, SLOT_SIZE
    add rcx, r10
    imul rdx, r9, SLOT_SIZE
    add rdx, rax
    mov rsi, qword ptr [rcx]
    mov qword ptr [rdx], rsi
    mov rsi, qword ptr [rcx + 8]
    mov qword ptr [rdx + 8], rsi
    mov rsi, qword ptr [rcx + 16]
    mov qword ptr [rdx + 16], rsi
    inc r9
61: inc r8
    jmp 6b
7:  mov rdi, r15
    mov rsi, qword ptr [rsp + DC_X26]
    call _dw_table_put
    jmp 5b
9:  LEAVE
90: LA rdi, l_nocol
    mov rsi, qword ptr [rbx + WS_NAME2]
    mov rdx, qword ptr [rbx + WS_NAME2 + 8]
    LA rcx, l_q
    call _dd_thr
91: LA rdi, l_droppk
    mov rsi, qword ptr [r14 + CO_NAME]
    mov rdx, qword ptr [r14 + CO_NAME + 8]
    LA rcx, l_q
    call _dd_thr
92: LA rdi, l_dropuq
    mov rsi, qword ptr [r14 + CO_NAME]
    mov rdx, qword ptr [r14 + CO_NAME + 8]
    LA rcx, l_q
    call _dd_thr
93: LA rdi, l_dropone
    mov rsi, qword ptr [r14 + CO_NAME]
    mov rdx, qword ptr [r14 + CO_NAME + 8]
    LA rcx, l_dropone2
    call _dd_thr

# (from, to) col_cut(sql, len, col, ncol) — the byte range ALTER TABLE DROP
# COLUMN removes: the column's definition up to the next one; the last
# column's from the comma before it to its end (SQLite's
# sqlite3AlterDropColumn). Results rax, rdx.
#   rbx sql, r12 TK_AUX (x12; the length is dead after lexing), r13 col,
#   r14 token, r15 depth; no calls after _sql_lex, so caller-saved
#   registers stand in for the rest: r8 segment (x24), r9 start of segment
#   col (x25), r10 comma before it (x26), r11 end of its last token (x27),
#   rsi start flag (x28), rax type (x9), rcx offset (x10), rdx length (x11),
#   rdi scratch (x13); [rsp] the last column
col_cut:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    dec rcx
    mov qword ptr [rsp], rcx            # the last column
    call _sql_lex
    mov r14, rax
    xor r15d, r15d                      # depth
    xor r8d, r8d                        # segment
    mov r9, -1                          # start of segment col
    mov r10, -1                         # comma before it
    mov r11, -1                         # end of its last token
    xor esi, esi                        # 1: at the start of a segment
1:  mov rax, qword ptr [r14 + TK_TYPE]
    test rax, rax
    jz 9f
    mov rcx, qword ptr [r14 + TK_SRC]
    sub rcx, rbx                        # token offset
    mov rdx, qword ptr [r14 + TK_SLEN]
    cmp rax, T_OP
    jne 4f
    mov r12, qword ptr [r14 + TK_AUX]
    cmp r12, O_LP
    jne 2f
    inc r15
    cmp r15, 1
    jne 4f
    mov esi, 1
    jmp 8f
2:  cmp r12, O_RP
    jne 3f
    dec r15
    jz 9f
    jmp 4f
3:  cmp r12, O_COMMA
    jne 4f
    cmp r15, 1
    jne 4f
    inc r8                              # a new segment
    mov esi, 1
    cmp r8, r13
    jne 31f
    mov r10, rcx                        # the comma before our column
31: lea rdi, [r13 + 1]
    cmp r8, rdi
    jne 8f
    cmp r13, qword ptr [rsp]
    je 8f
    mov rax, r9                         # the next definition starts: done
    mov rdx, qword ptr [r14 + TK_SIZE + TK_SRC]
    sub rdx, rbx
    LEAVE
4:  cmp r8, r13                         # a token of a segment
    jne 8f
    test rsi, rsi
    jz 5f
    mov r9, rcx
5:  lea r11, [rcx + rdx]
8:  cmp rax, T_OP                       # (start flag: off after any token but '(' / ',')
    jne 81f
    mov r12, qword ptr [r14 + TK_AUX]
    cmp r12, O_LP
    je 82f
    cmp r12, O_COMMA
    je 82f
81: xor esi, esi
82: add r14, TK_SIZE
    jmp 1b
9:  mov rax, r10                        # the last column: ", def"
    mov rdx, r11
    LEAVE

# bool uq_of_col(tb, col) — a column-level UNIQUE on the column (TB_UNIQ
# entries whose column list holds the CO itself, not a name token)
#   rbx tb, r12 col, r13 TB_UNIQ, r14 i, r15 entry / its column list
uq_of_col:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, qword ptr [rbx + TB_UNIQ]
    test r13, r13
    jz 8f
    xor r14d, r14d
1:  cmp r14, qword ptr [r13 + L_N]
    jae 8f
    mov rax, qword ptr [r13 + L_DATA]
    mov r15, qword ptr [rax + r14 * 8]
    inc r14
    mov r15, qword ptr [r15 + 8]        # the column list
    cmp qword ptr [r15 + L_N], 1
    jne 1b
    mov rax, qword ptr [r15 + L_DATA]
    mov rax, qword ptr [rax]
    cmp qword ptr [rax], 16             # a TK* (table constraint)
    jb 1b
    mov rdi, rbx
    mov rsi, qword ptr [rax + CO_NAME]
    mov rdx, qword ptr [rax + CO_NAME + 8]
    call _sql_tb_col
    cmp rax, r12
    jne 1b
    mov eax, 1
    LEAVE
8:  xor eax, eax
    LEAVE
