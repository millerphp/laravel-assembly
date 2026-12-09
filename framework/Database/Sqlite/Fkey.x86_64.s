# ============================================================================
#  SQL foreign keys (x86-64 port of Fkey.arm64.s) — D4 part B:
#  PRAGMA foreign_keys = ON.
#  Contract: framework/View/ENGINE.md, "SQL engine — writes".
#
#    void _dw_fk_row(wt, old, new)     the row as a child (old / new: 0 = none)
#    void _dw_fk_parent(wt, old, new)  the row as a parent: actions / counts
#    void _dw_fk_stmt_end()            immediate violations → the error
#    void _dw_fk_drop(se)              DROP TABLE: an implicit DELETE FROM
#
#  As SQLite (fkey.c): a violation is counted when it appears and uncounted
#  when a later change resolves it — immediate constraints in _dw_fkimm
#  (checked when the statement ends), DEFERRABLE INITIALLY DEFERRED ones in
#  DB_DEFERFK (checked at COMMIT). Lookups scan the tables (no index use).
#  ON DELETE / ON UPDATE actions run one trigger level down (not counted
#  in changes(), as SQLite's action triggers).
#
#  Register mapping: arm x19..x23 → rbx, r12, r13, r14, r15; x24..x28 live in
#  ENTER locals (noted per routine).
# ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"
.include "sqlthread.inc"

# FKI: one foreign key as the writer uses it
.equ FI_FK, 0
.equ FI_CHILD, 8                    # TB*
.equ FI_PARENT, 16                  # TB* | 0 (no such table)
.equ FI_N, 24
.equ FI_CCOLS, 32                   # quad array: child columns
.equ FI_PCOLS, 40                   # quad array: parent columns
.equ FI_SIZE, 48

SECTION_CSTRING
l_fkfail:   .asciz "FOREIGN KEY constraint failed"
l_nosuch:   .asciz "no such table: main."

SECTION_TEXT

# bool fk_on() — leaf
fk_on:
    LDQ rax, SQT_DB
    mov rax, qword ptr [rax + DB_FKON]
    ret

# FKI* fki_new(child TB*, fk) — columns resolved; FI_PARENT 0 when the
# parent table does not exist; FI_N 0 when the key cannot be matched
#   rbx child, r12 fk, r13 FKI, r14 FK_FROM, r15 n; [rsp] i (x24),
#   [rsp+8] parent TB* (x25), [rsp+16] FK_TO (x26); x27 = r8 (no calls)
fki_new:
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov edi, FI_SIZE
    call _sql_alloc
    mov r13, rax
    mov qword ptr [r13 + FI_FK], r12
    mov qword ptr [r13 + FI_CHILD], rbx
    mov r14, qword ptr [r12 + FK_FROM]
    mov r15, qword ptr [r14 + L_N]
    mov qword ptr [r13 + FI_N], r15
    lea rdi, [r15*8]
    call _sql_alloc
    mov qword ptr [r13 + FI_CCOLS], rax
    lea rdi, [r15*8]
    call _sql_alloc
    mov qword ptr [r13 + FI_PCOLS], rax
    mov qword ptr [rsp], 0
1:  mov rax, qword ptr [rsp]
    cmp rax, r15
    jae 2f
    mov rcx, qword ptr [r14 + L_DATA]
    mov rcx, qword ptr [rcx + rax*8]
    mov rdi, rbx
    mov rsi, qword ptr [rcx + TK_PTR]
    mov rdx, qword ptr [rcx + TK_LEN]
    call _sql_tb_col
    mov rcx, qword ptr [r13 + FI_CCOLS]
    mov rdx, qword ptr [rsp]
    mov qword ptr [rcx + rdx*8], rax
    inc rdx
    mov qword ptr [rsp], rdx
    jmp 1b
2:  mov rdi, qword ptr [r12 + FK_TABLE]
    mov rsi, qword ptr [r12 + FK_TABLE + 8]
    call _sql_find_table
    mov qword ptr [r13 + FI_PARENT], rax
    test rax, rax
    jz 9f
    mov qword ptr [rsp + 8], rax
    mov rax, qword ptr [r12 + FK_TO]
    mov qword ptr [rsp + 16], rax
    mov qword ptr [rsp], 0
3:  mov rcx, qword ptr [rsp]
    cmp rcx, r15
    jae 9f
    mov rdx, qword ptr [rsp + 16]
    test rdx, rdx
    jz 4f
    mov rdx, qword ptr [rdx + L_DATA]   # named parent columns
    mov rdx, qword ptr [rdx + rcx*8]
    mov rdi, qword ptr [rsp + 8]
    mov rsi, qword ptr [rdx + TK_PTR]
    mov rdx, qword ptr [rdx + TK_LEN]
    call _sql_tb_col
    jmp 6f
4:  lea r8, [rcx + 1]               # the parent's primary key, in order
    mov rdx, qword ptr [rsp + 8]
    xor eax, eax
5:  cmp rax, qword ptr [rdx + TB_NCOL]
    jae 51f
    imul rsi, rax, CO_SIZE
    add rsi, qword ptr [rdx + TB_COLS]
    cmp qword ptr [rsi + CO_PK], r8
    je 6f
    inc rax
    jmp 5b
51: mov qword ptr [r13 + FI_N], 0   # no such key: not checked
    jmp 9f
6:  test rax, rax
    js 51b
    mov rcx, qword ptr [r13 + FI_PCOLS]
    mov rdx, qword ptr [rsp]
    mov qword ptr [rcx + rdx*8], rax
    inc rdx
    mov qword ptr [rsp], rdx
    jmp 3b
9:  mov rax, r13
    LEAVE

# bool key_null(row, cols, n) — leaf
key_null:
    xor ecx, ecx
1:  cmp rcx, rdx
    jae 8f
    mov rax, qword ptr [rsi + rcx*8]
    imul rax, rax, SLOT_SIZE
    inc rcx
    cmp qword ptr [rdi + rax], 0
    jne 1b
    mov eax, 1
    ret
8:  xor eax, eax
    ret

# bool key_eq(rowA, colsA, rowB, colsB, n)
#   rbx rowA, r12 colsA, r13 rowB, r14 colsB, r15 n; [rsp] i (x24)
key_eq:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    mov qword ptr [rsp], 0
1:  mov rcx, qword ptr [rsp]
    cmp rcx, r15
    jae 8f
    mov rdi, qword ptr [r12 + rcx*8]
    imul rdi, rdi, SLOT_SIZE
    add rdi, rbx
    mov rsi, qword ptr [r14 + rcx*8]
    imul rsi, rsi, SLOT_SIZE
    add rsi, r13
    xor edx, edx
    call _sql_cmp
    inc qword ptr [rsp]
    test rax, rax
    jz 1b
    xor eax, eax
    LEAVE
8:  mov eax, 1
    LEAVE

# (count, LIST) matches(tb, rows_tb_cols, key_row, key_cols, n) — rows of tb
# whose columns equal the key
#   rbx cols, r12 key row, r13 key cols, r14 n, r15 rows; [rsp] count (x24),
#   [rsp+8] LIST (x25), [rsp+16] index (x26), [rsp+24] row (x27)
matches:
    ENTER 32
    mov rbx, rsi
    mov r12, rdx
    mov r13, rcx
    mov r14, r8
    call _dw_wt                     # rdi = tb
    mov rdi, rax
    call _dd_rows
    mov r15, rax
    mov qword ptr [rsp], 0          # count
    mov qword ptr [rsp + 8], 0      # LIST
    test r15, r15
    jz 9f
    mov qword ptr [rsp + 16], 0
1:  mov rcx, qword ptr [rsp + 16]
    cmp rcx, qword ptr [r15 + L_N]
    jae 9f
    mov rax, qword ptr [r15 + L_DATA]
    mov rdi, qword ptr [rax + rcx*8]
    mov qword ptr [rsp + 24], rdi
    inc rcx
    mov qword ptr [rsp + 16], rcx
    mov rsi, rbx
    mov rdx, r12
    mov rcx, r13
    mov r8, r14
    call key_eq
    test rax, rax
    jz 1b
    inc qword ptr [rsp]
    mov rdi, qword ptr [rsp + 8]
    mov rsi, qword ptr [rsp + 24]
    call _list_push
    mov qword ptr [rsp + 8], rax
    jmp 1b
9:  mov rax, qword ptr [rsp]
    mov rdx, qword ptr [rsp + 8]
    LEAVE

# void bump(fki, delta) — leaf
bump:
    mov rax, qword ptr [rdi + FI_FK]
    cmp qword ptr [rax + FK_DEFER], 0
    jne 1f
    SQLT rax
    add qword ptr [rax + SQT_DW_FKIMM], rsi
    ret
1:  LDQ rax, SQT_DB
    add qword ptr [rax + DB_DEFERFK], rsi
    ret

# int pending(fki) — leaf: the counter its violations go to
pending:
    mov rax, qword ptr [rdi + FI_FK]
    cmp qword ptr [rax + FK_DEFER], 0
    jne 1f
    LDQ rax, SQT_DW_FKIMM
    ret
1:  LDQ rax, SQT_DB
    mov rax, qword ptr [rax + DB_DEFERFK]
    ret

# bool parent_has(fki, child_row) — a parent row holds the child's key
# (the child's values with the parent columns' affinity)
#   rbx fki, r12 child row, r13 parent TB*, r14 n, r15 key row;
#   [rsp] i (x24), [rsp+8] parent column (x25)
parent_has:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, qword ptr [rbx + FI_PARENT]
    mov r14, qword ptr [rbx + FI_N]
    mov rdi, qword ptr [r13 + TB_NCOL]
    inc rdi
    call _dw_row
    mov r15, rax                    # a parent-shaped key row
    mov qword ptr [rsp], 0
1:  mov rcx, qword ptr [rsp]
    cmp rcx, r14
    jae 2f
    mov rax, qword ptr [rbx + FI_CCOLS]
    mov rax, qword ptr [rax + rcx*8]
    imul rax, rax, SLOT_SIZE
    add rax, r12
    mov rdx, qword ptr [rbx + FI_PCOLS]
    mov rdx, qword ptr [rdx + rcx*8]
    mov qword ptr [rsp + 8], rdx
    imul rcx, rdx, CO_SIZE
    add rcx, qword ptr [r13 + TB_COLS]
    mov rcx, qword ptr [rcx + CO_AFF]
    mov rdi, qword ptr [rax]
    mov rsi, qword ptr [rax + 8]
    mov rdx, qword ptr [rax + 16]
    call _dw_aff
    mov rsi, qword ptr [rsp + 8]
    imul rsi, rsi, SLOT_SIZE
    add rsi, r15
    mov qword ptr [rsi], rax
    mov qword ptr [rsi + 8], rdx
    mov qword ptr [rsi + 16], rcx
    inc qword ptr [rsp]
    jmp 1b
2:  mov rdi, r13
    mov rsi, qword ptr [rbx + FI_PCOLS]
    mov rdx, r15
    mov rcx, qword ptr [rbx + FI_PCOLS]
    mov r8, r14
    call matches
    xor ecx, ecx
    test rax, rax
    setne cl
    mov eax, ecx
    LEAVE

# LIST fkis_child(wt) — the table's own foreign keys
#   rbx wt
fkis_child:
    ENTER
    mov rbx, rdi
    cmp qword ptr [rbx + WT_FKLOADED], 0
    jne 9f
    call load_fks
9:  mov rax, qword ptr [rbx + WT_FKS]
    LEAVE

# LIST fkis_parent(wt) — foreign keys (of any table) that reference it
#   rbx wt
fkis_parent:
    ENTER
    mov rbx, rdi
    cmp qword ptr [rbx + WT_FKLOADED], 0
    jne 9f
    call load_fks
9:  mov rax, qword ptr [rbx + WT_REFBY]
    LEAVE

# void load_fks(wt)
#   rbx wt, r12 TB*, r13 entry count / index, r14 the table, r15 its FKs;
#   [rsp] key index (x24), [rsp+8] FK* (x25), [rsp+16] own key (x26)
load_fks:
    ENTER 32
    mov rbx, rdi
    mov qword ptr [rbx + WT_FKLOADED], 1
    mov r12, qword ptr [rbx + WT_TB]
    xor r13d, r13d                  # (the count of entries)
0:  mov rdi, r13
    call _dd_se_at
    test rax, rax
    jz 1f
    inc r13
    jmp 0b
1:  test r13, r13                   # every table, newest first, and its
    jz 9f                           # keys last-declared first (SQLite's
    dec r13                         # fkey lists are built by prepending)
    mov rdi, r13
    call _dd_se_at
    cmp qword ptr [rax + SE_KIND], SEK_TABLE
    jne 1b
    mov rdi, qword ptr [rax + SE_NAME]
    mov rsi, qword ptr [rax + SE_NAME + 8]
    call _sql_find_table
    test rax, rax
    jz 1b
    mov r14, rax
    mov r15, qword ptr [r14 + TB_FKS]
    test r15, r15
    jz 1b
    mov rax, qword ptr [r15 + L_N]
    mov qword ptr [rsp], rax
2:  mov rax, qword ptr [rsp]
    test rax, rax
    jz 1b
    dec rax
    mov qword ptr [rsp], rax
    mov rcx, qword ptr [r15 + L_DATA]
    mov rax, qword ptr [rcx + rax*8]
    mov qword ptr [rsp + 8], rax
    mov rdi, qword ptr [r14 + TB_NAME]  # its own: child side
    mov rsi, qword ptr [r14 + TB_NAME + 8]
    mov rdx, qword ptr [r12 + TB_NAME]
    mov rcx, qword ptr [r12 + TB_NAME + 8]
    call _sqlw_name_eq
    mov qword ptr [rsp + 16], rax
    test rax, rax
    jz 3f
    mov rdi, r12
    mov rsi, qword ptr [rsp + 8]
    call fki_new
    mov rsi, rax
    mov rdi, qword ptr [rbx + WT_FKS]
    call _list_push
    mov qword ptr [rbx + WT_FKS], rax
3:  mov rax, qword ptr [rsp + 8]    # referencing this table: parent side
    mov rdi, qword ptr [rax + FK_TABLE]
    mov rsi, qword ptr [rax + FK_TABLE + 8]
    mov rdx, qword ptr [r12 + TB_NAME]
    mov rcx, qword ptr [r12 + TB_NAME + 8]
    call _sqlw_name_eq
    test rax, rax
    jz 2b
    mov rdi, r14
    cmp qword ptr [rsp + 16], 0
    je 4f
    mov rdi, r12
4:  mov rsi, qword ptr [rsp + 8]
    call fki_new
    mov rsi, rax
    mov rdi, qword ptr [rbx + WT_REFBY]
    call _list_push
    mov qword ptr [rbx + WT_REFBY], rax
    jmp 2b
9:  LEAVE

# void _dw_fk_row(wt, old, new) — the row as a child
#   rbx wt, r12 old, r13 new, r14 FKIs, r15 index; [rsp] FKI (x24)
FN _dw_fk_row
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    call fk_on
    test rax, rax
    jz 9f
    mov rdi, rbx
    call fkis_child
    mov r14, rax
    test r14, r14
    jz 9f
    xor r15d, r15d
1:  cmp r15, qword ptr [r14 + L_N]
    jae 9f
    mov rax, qword ptr [r14 + L_DATA]
    mov rax, qword ptr [rax + r15*8]
    mov qword ptr [rsp], rax
    inc r15
    cmp qword ptr [rax + FI_PARENT], 0
    je 90f
    cmp qword ptr [rax + FI_N], 0
    je 1b
    test r12, r12                   # UPDATE with the same key: nothing
    jz 3f
    test r13, r13
    jz 3f
    mov rdi, r12
    mov rsi, qword ptr [rax + FI_CCOLS]
    mov rdx, r13
    mov rcx, qword ptr [rax + FI_CCOLS]
    mov r8, qword ptr [rax + FI_N]
    call key_eq
    test rax, rax
    jnz 1b
3:  test r12, r12                   # the old key: a violation it held goes
    jz 4f
    mov rax, qword ptr [rsp]
    mov rdi, r12
    mov rsi, qword ptr [rax + FI_CCOLS]
    mov rdx, qword ptr [rax + FI_N]
    call key_null
    test rax, rax
    jnz 4f
    mov rdi, qword ptr [rsp]
    mov rsi, r12
    call parent_has
    test rax, rax
    jnz 4f
    mov rdi, qword ptr [rsp]
    mov rsi, -1
    call bump
4:  test r13, r13                   # the new key: a violation when no parent
    jz 1b
    mov rax, qword ptr [rsp]
    mov rdi, r13
    mov rsi, qword ptr [rax + FI_CCOLS]
    mov rdx, qword ptr [rax + FI_N]
    call key_null
    test rax, rax
    jnz 1b
    mov rdi, qword ptr [rsp]
    mov rsi, r13
    call parent_has
    test rax, rax
    jnz 1b
    mov rdi, qword ptr [rsp]
    mov esi, 1
    call bump
    jmp 1b
9:  LEAVE
90: mov rax, qword ptr [rax + FI_FK]
    mov rsi, qword ptr [rax + FK_TABLE]
    mov rdx, qword ptr [rax + FK_TABLE + 8]
    LA rdi, l_nosuch
    xor ecx, ecx
    call _sql_msg
    mov rdi, rax
    call _sql_throw

# void _dw_fk_parent(wt, old, new) — the row as a parent: its children
#   rbx wt, r12 old, r13 new, r14 FKIs, r15 FKI (x24); [rsp] index (x23),
#   [rsp+8] count (x25), [rsp+16] children (x26), [rsp+24] action cstr
FN _dw_fk_parent
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    call fk_on
    test rax, rax
    jz 99f
    mov rdi, rbx
    call fkis_parent
    mov r14, rax
    test r14, r14
    jz 99f
    mov qword ptr [rsp], 0
1:  mov rcx, qword ptr [rsp]
    cmp rcx, qword ptr [r14 + L_N]
    jae 99f
    mov rax, qword ptr [r14 + L_DATA]
    mov r15, qword ptr [rax + rcx*8]
    inc rcx
    mov qword ptr [rsp], rcx
    cmp qword ptr [r15 + FI_N], 0
    je 1b
    test r12, r12                   # INSERT
    jz 30f
    test r13, r13                   # DELETE
    jz 10f
    mov rdi, r12                    # UPDATE: only when the key changed
    mov rsi, qword ptr [r15 + FI_PCOLS]
    mov rdx, r13
    mov rcx, qword ptr [r15 + FI_PCOLS]
    mov r8, qword ptr [r15 + FI_N]
    call key_eq
    test rax, rax
    jnz 1b
10: # children of the old key
    mov rdi, r12
    mov rsi, qword ptr [r15 + FI_PCOLS]
    mov rdx, qword ptr [r15 + FI_N]
    call key_null
    test rax, rax
    jnz 30f
    mov rdi, qword ptr [r15 + FI_CHILD]
    mov rsi, qword ptr [r15 + FI_CCOLS]
    mov rdx, r12
    mov rcx, qword ptr [r15 + FI_PCOLS]
    mov r8, qword ptr [r15 + FI_N]
    call matches
    mov qword ptr [rsp + 8], rax
    mov qword ptr [rsp + 16], rdx
    test rax, rax
    jz 30f
    mov rax, qword ptr [r15 + FI_FK]    # the action
    mov rcx, qword ptr [rax + FK_ONDEL]
    test r13, r13
    jz 11f
    mov rcx, qword ptr [rax + FK_ONUPD]
11: movzx eax, byte ptr [rcx]
    cmp eax, 'C'
    je 20f
    cmp eax, 'S'
    je 20f
    cmp eax, 'R'
    je 90f
    mov rdi, r15                    # NO ACTION: counted
    mov rsi, qword ptr [rsp + 8]
    call bump
    jmp 30f
20: mov qword ptr [rsp + 24], rcx
    mov rdi, r15
    mov rsi, qword ptr [rsp + 16]
    mov rdx, qword ptr [rsp + 24]
    mov rcx, r13
    call act
30: # the new key: orphans it adopts
    test r13, r13
    jz 1b
    mov rdi, r15
    call pending
    cmp rax, 0
    jle 1b
    mov rdi, r13
    mov rsi, qword ptr [r15 + FI_PCOLS]
    mov rdx, qword ptr [r15 + FI_N]
    call key_null
    test rax, rax
    jnz 1b
    mov rdi, qword ptr [r15 + FI_CHILD]
    mov rsi, qword ptr [r15 + FI_CCOLS]
    mov rdx, r13
    mov rcx, qword ptr [r15 + FI_PCOLS]
    mov r8, qword ptr [r15 + FI_N]
    call matches
    mov rsi, rax
    neg rsi
    mov rdi, r15
    call bump
    jmp 1b
90: SQLT rsi
    mov qword ptr [rsi + SQT_DW_OE], OE_ABORT # RESTRICT: at once
    mov edi, 19
    LA rsi, l_fkfail
    call _sql_throw_code
99: LEAVE

# void act(fki, children LIST, action cstr, new_parent | 0) — CASCADE /
# SET NULL / SET DEFAULT on the child rows (one trigger level down)
#   rbx fki, r12 children, r13 action, r14 new parent, r15 child WT*;
#   [rsp] saved last_insert_rowid, [rsp+8] index (x24), [rsp+16] child key
#   row (x25), [rsp+24] stored row (x26), [rsp+32] new row (x27),
#   [rsp+40] key column index (x28), [rsp+48] SET DEFAULT slot
act:
    ENTER 64
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov rdi, qword ptr [rbx + FI_CHILD]
    call _dw_wt
    mov r15, rax
    SQLT rax
    inc qword ptr [rax + SQT_DW_DEPTH]
    LDQ rax, SQT_DB                 # (as a trigger: last_insert_rowid kept)
    mov rax, qword ptr [rax + DB_LASTID]
    mov qword ptr [rsp], rax
    mov qword ptr [rsp + 8], 0
1:  mov rcx, qword ptr [rsp + 8]
    cmp rcx, qword ptr [r12 + L_N]
    jae 8f
    mov rax, qword ptr [r12 + L_DATA]
    mov rax, qword ptr [rax + rcx*8]
    mov qword ptr [rsp + 16], rax
    inc rcx
    mov qword ptr [rsp + 8], rcx
    mov rdi, qword ptr [r15 + WT_NCOL]  # still there?
    inc rdi
    call _dw_row
    mov qword ptr [rsp + 24], rax
    mov rdi, r15
    mov rsi, qword ptr [rsp + 16]
    mov rdx, rax
    call _dw_load
    test rax, rax
    jz 1b
    cmp byte ptr [r13], 'C'
    jne 3f
    test r14, r14
    jnz 3f
    mov rdi, r15                    # ON DELETE CASCADE
    mov rsi, qword ptr [rsp + 24]
    xor edx, edx
    call _dw_delete_row
    jmp 1b
3:  mov rdi, qword ptr [r15 + WT_NCOL]  # the new child row
    inc rdi
    call _dw_row
    mov qword ptr [rsp + 32], rax
    mov rdi, rax
    mov rsi, qword ptr [rsp + 24]
    mov rdx, qword ptr [r15 + WT_NCOL]
    inc rdx
    call _dw_copy
    mov qword ptr [rsp + 40], 0
4:  mov rcx, qword ptr [rsp + 40]
    cmp rcx, qword ptr [rbx + FI_N]
    jae 6f
    mov rax, qword ptr [rbx + FI_CCOLS]
    mov rax, qword ptr [rax + rcx*8]
    imul rax, rax, SLOT_SIZE
    add rax, qword ptr [rsp + 32]
    cmp byte ptr [r13], 'C'
    jne 41f
    mov rdx, qword ptr [rbx + FI_PCOLS] # CASCADE (update): the new key
    mov rdx, qword ptr [rdx + rcx*8]
    imul rdx, rdx, SLOT_SIZE
    add rdx, r14
    mov rsi, qword ptr [rdx]
    mov qword ptr [rax], rsi
    mov rsi, qword ptr [rdx + 8]
    mov qword ptr [rax + 8], rsi
    mov rsi, qword ptr [rdx + 16]
    mov qword ptr [rax + 16], rsi
    jmp 5f
41: mov qword ptr [rax], 0          # SET NULL
    mov qword ptr [rax + 8], 0
    mov qword ptr [rax + 16], 0
    cmp byte ptr [r13 + 4], 'D'
    jne 5f
    mov qword ptr [rsp + 48], rax   # SET DEFAULT
    mov rax, qword ptr [rbx + FI_CCOLS]
    mov rsi, qword ptr [rax + rcx*8]
    mov rdi, r15
    call _dw_default
    mov rsi, qword ptr [rsp + 48]
    mov qword ptr [rsi], rax
    mov qword ptr [rsi + 8], rdx
    mov qword ptr [rsi + 16], rcx
5:  inc qword ptr [rsp + 40]
    jmp 4b
6:  mov rdi, r15
    mov rsi, qword ptr [rsp + 24]
    mov rdx, qword ptr [rsp + 32]
    xor ecx, ecx
    call _dw_update_row
    jmp 1b
8:  mov rax, qword ptr [rsp]
    LDQ rcx, SQT_DB
    mov qword ptr [rcx + DB_LASTID], rax
    SQLT rcx
    dec qword ptr [rcx + SQT_DW_DEPTH]
    LEAVE

# void _dw_fk_stmt_end() — immediate violations left: the statement fails
FN _dw_fk_stmt_end
    SQLT rax
    cmp qword ptr [rax + SQT_DW_FKIMM], 0
    jg 1f
    ret
1:  SQLT rax
    mov qword ptr [rax + SQT_DW_OE], OE_ABORT
    mov edi, 19
    LA rsi, l_fkfail
    jmp _sql_throw_code

# void _dw_fk_drop(se) — DROP TABLE with foreign_keys on: its rows are
# deleted first (actions, counts), immediate violations fail the DROP
#   rbx se, r12 WT*, r13 rows, r14 index
FN _dw_fk_drop
    ENTER
    mov rbx, rdi
    call fk_on
    test rax, rax
    jz 9f
    mov rdi, qword ptr [rbx + SE_NAME]
    mov rsi, qword ptr [rbx + SE_NAME + 8]
    call _sql_find_table
    test rax, rax
    jz 9f
    mov rdi, rax
    call _dw_wt
    mov r12, rax
    mov rdi, rax
    call _dd_rows
    mov r13, rax
    test r13, r13
    jz 8f
    xor r14d, r14d
1:  cmp r14, qword ptr [r13 + L_N]
    jae 8f
    mov rax, qword ptr [r13 + L_DATA]
    mov rsi, qword ptr [rax + r14*8]
    inc r14
    mov rdi, r12
    call _dw_raw_delete_fk
    jmp 1b
8:  call _dw_fk_stmt_end
9:  LEAVE

# void _dw_raw_delete_fk(wt, row) — delete without triggers, FK aware
#   rbx wt, r12 row
_dw_raw_delete_fk:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    xor edx, edx
    call _dw_fk_row
    mov rdi, rbx
    mov rsi, r12
    call _dw_raw_delete
    mov rdi, rbx
    mov rsi, r12
    xor edx, edx
    call _dw_fk_parent
    LEAVE
