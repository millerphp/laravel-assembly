# ============================================================================
#  SQLite schema (x86-64 port of Schema.arm64.s) — the rows of sqlite_schema
#  (the table b-tree on page 1), cached per pager in the persistent heap.
#  Contract: framework/View/ENGINE.md, "SQLite storage"; layouts: sqlite.inc.
#
#    (schema, err) _schema_get(pager)      cached; loaded on first use
#    (schema, err) _schema_load(pager)     always reads (caller owns it)
#    void          _schema_free(schema)
#    entry* | 0    _schema_find(schema, name_ptr, name_len)   ASCII case-insensitive
#
#  The pager drops the cached schema whenever the file changed (its page
#  cache is dropped then too). Parsing the CREATE statements is D3's job;
#  here they are kept verbatim (SE_SQL).
# ============================================================================
.include "laravel.inc"
.include "sqlite.inc"

SECTION_TEXT

# (schema, err) _schema_get(pager)
FN _schema_get
    ENTER
    mov rbx, rdi
    mov rax, qword ptr [rbx + PG_SCHEMA]
    test rax, rax
    jnz 1f
    call _schema_load
    test rdx, rdx
    jnz 9f
    mov qword ptr [rbx + PG_SCHEMA], rax
1:  mov edx, SQ_OK
9:  LEAVE

# void _schema_free(schema) — 0 is ignored
#   rbx schema, r12 entry, r13 left
FN _schema_free
    ENTER
    test rdi, rdi
    jz 9f
    mov rbx, rdi
    mov r12, qword ptr [rbx + SCH_ENTRIES]
    mov r13, qword ptr [rbx + SCH_COUNT]
1:  test r13, r13
    jz 2f
    mov rdi, qword ptr [r12 + SE_MEM]
    call _heap_free
    add r12, SE_SIZE
    dec r13
    jmp 1b
2:  mov rdi, qword ptr [rbx + SCH_ENTRIES]
    call _heap_free
    mov rdi, rbx
    call _heap_free
9:  LEAVE

# kind from the type slice (r14, r15): r8 = kind, to 7f when it matches
.macro KIND_IS lit, kind
    mov rdi, r14
    mov rsi, r15
    LSTR rdx, "\lit"
    call _slice_eq_cstr
    mov r8d, \kind
    test rax, rax
    jnz 7f
.endm

# (schema, err) _schema_load(pager)
#   Every row of sqlite_schema in rowid order: type, name, tbl_name,
#   rootpage, sql. A row that is not (text, text, text, int|null,
#   text|null) is SQ_CORRUPT. Tables whose root page is an index b-tree
#   are flagged SEF_WITHOUT_ROWID.
#   rbx pager, r12 schema, r13 slots / entry walk, r14 r15 scratch;
#   [rsp] cursor, [rsp + CUR_SIZE] 5 slots, then field, SE_ offset
.equ SL_SLOTS, CUR_SIZE
.equ SL_FIELD, (CUR_SIZE + 5 * 24)
.equ SL_OFF,   (CUR_SIZE + 5 * 24 + 8)
FN _schema_load
    ENTER (CUR_SIZE + 5 * 24 + 16)
    mov rbx, rdi
    mov edi, SCH_SIZE
    call _heap_alloc
    test rax, rax
    jz 91f
    mov r12, rax                    # schema
    mov rax, qword ptr [rbx + PG_COOKIE]
    mov qword ptr [r12 + SCH_COOKIE], rax
    cmp qword ptr [rbx + PG_NPAGES], 0
    je 50f                          # empty database
    mov rdi, rsp
    mov rsi, rbx
    mov edx, 1
    mov ecx, BT_TABLE
    call _bt_cursor_init
    mov rdi, rsp
    call _bt_first
    test rax, rax
    jnz 90f
10: test rdx, rdx
    jnz 40f
    mov rdi, rsp
    call _bt_payload
    test rcx, rcx
    jnz 94f
    mov rdi, rax
    mov rsi, rdx
    lea rdx, [rsp + SL_SLOTS]
    mov ecx, 5
    xor r8d, r8d
    call _rec_decode
    test rdx, rdx
    jnz 95f
    cmp rax, 5
    jb 93f
    lea r13, [rsp + SL_SLOTS]       # slots
    # type, name, tbl_name: text; rootpage: int or null; sql: text or null
    cmp qword ptr [r13 + 0], V_STR
    jne 93f
    cmp qword ptr [r13 + 24], V_STR
    jne 93f
    cmp qword ptr [r13 + 48], V_STR
    jne 93f
    mov rax, qword ptr [r13 + 72]
    cmp rax, V_INT
    je 11f
    cmp rax, V_NULL
    jne 93f
    mov qword ptr [r13 + 80], 0
11: mov rax, qword ptr [r13 + 96]
    cmp rax, V_STR
    je 12f
    cmp rax, V_NULL
    jne 93f
12: # room for one more entry
    mov rax, qword ptr [r12 + SCH_CAP]
    cmp qword ptr [r12 + SCH_COUNT], rax
    jb 14f
    lea r14, [rax + rax]
    mov eax, 16
    cmp r14, 16
    cmovb r14, rax                  # new capacity
    imul rdi, r14, SE_SIZE
    call _heap_alloc
    test rax, rax
    jz 91f
    mov r15, rax
    mov rsi, qword ptr [r12 + SCH_ENTRIES]
    imul rdx, qword ptr [r12 + SCH_COUNT], SE_SIZE
    test rsi, rsi
    jz 13f
    mov rdi, rax
    call _sq_copy
    mov rdi, qword ptr [r12 + SCH_ENTRIES]
    call _heap_free
13: mov qword ptr [r12 + SCH_ENTRIES], r15
    mov qword ptr [r12 + SCH_CAP], r14
14: imul r14, qword ptr [r12 + SCH_COUNT], SE_SIZE
    add r14, qword ptr [r12 + SCH_ENTRIES]  # the new entry
    # one heap block for the four strings, each NUL-terminated
    mov rdi, qword ptr [r13 + 16]
    add rdi, qword ptr [r13 + 40]
    add rdi, qword ptr [r13 + 64]
    cmp qword ptr [r13 + 96], V_STR
    jne 15f
    add rdi, qword ptr [r13 + 112]
15: add rdi, 4
    call _heap_alloc
    test rax, rax
    jz 91f
    mov qword ptr [r14 + SE_MEM], rax
    mov r15, rax                    # write position
    mov qword ptr [rsp + SL_FIELD], 0   # field: 0 type, 1 name, 2 tbl_name, 4 sql
    mov qword ptr [rsp + SL_OFF], 0     # SE_ offset of the field's pointer
16: imul rax, qword ptr [rsp + SL_FIELD], 24
    add rax, r13                    # slot
    cmp qword ptr [rax], V_STR
    jne 17f
    mov rcx, qword ptr [rsp + SL_OFF]
    add rcx, r14
    mov rdx, qword ptr [rax + 16]
    mov qword ptr [rcx], r15        # ptr
    mov qword ptr [rcx + 8], rdx    # len
    mov rdi, r15
    mov rsi, qword ptr [rax + 8]
    call _sq_copy
    mov byte ptr [rax], 0
    lea r15, [rax + 1]
17: mov rax, qword ptr [rsp + SL_FIELD]
    inc rax
    add qword ptr [rsp + SL_OFF], 16
    cmp rax, 3
    jne 18f
    mov eax, 4                      # skip rootpage
    mov qword ptr [rsp + SL_OFF], SE_SQL
18: mov qword ptr [rsp + SL_FIELD], rax
    cmp rax, 5
    jb 16b
    mov rax, qword ptr [r13 + 80]
    mov rcx, rax
    shr rcx, 32
    jnz 93f                         # not a page number
    mov qword ptr [r14 + SE_ROOT], rax
    mov rax, qword ptr [rsp + CUR_ROWID]
    mov qword ptr [r14 + SE_ROWID], rax
    mov r15, qword ptr [r14 + SE_TYPELEN]   # kind from the type
    mov r14, qword ptr [r14 + SE_TYPE]
    KIND_IS "table", SEK_TABLE
    KIND_IS "index", SEK_INDEX
    KIND_IS "view", SEK_VIEW
    KIND_IS "trigger", SEK_TRIGGER
    mov r8d, SEK_OTHER
7:  mov rax, qword ptr [r12 + SCH_COUNT]
    imul rcx, rax, SE_SIZE
    add rcx, qword ptr [r12 + SCH_ENTRIES]
    mov qword ptr [rcx + SE_KIND], r8
    inc rax
    mov qword ptr [r12 + SCH_COUNT], rax
    mov rdi, rsp
    call _bt_next
    test rax, rax
    jnz 90f
    jmp 10b

40: # WITHOUT ROWID tables: their root page is an index b-tree
    mov r13, qword ptr [r12 + SCH_ENTRIES]
    mov r14, qword ptr [r12 + SCH_COUNT]
41: test r14, r14
    jz 50f
    cmp qword ptr [r13 + SE_KIND], SEK_TABLE
    jne 43f
    mov rsi, qword ptr [r13 + SE_ROOT]
    test rsi, rsi
    jz 43f
    mov rdi, rbx
    call _pager_get
    test rdx, rdx
    jnz 95f
    xor ecx, ecx
    cmp qword ptr [r13 + SE_ROOT], 1
    jne 44f
    mov ecx, 100
44: movzx eax, byte ptr [rax + rcx]
    cmp eax, BTP_LEAF_INDEX
    je 42f
    cmp eax, BTP_INTERIOR_INDEX
    jne 43f
42: mov qword ptr [r13 + SE_FLAGS], SEF_WITHOUT_ROWID
43: add r13, SE_SIZE
    dec r14
    jmp 41b

50: mov rax, r12
    mov edx, SQ_OK
    LEAVE
90: mov r13, rax                    # rax = err
    jmp 99f
91: mov r13d, SQ_NOMEM
    jmp 99f
94: mov r13, rcx                    # _bt_payload: rcx
    jmp 99f
95: mov r13, rdx                    # _pager_get / _rec_decode: rdx
    jmp 99f
93: mov r13d, SQ_CORRUPT
99: mov rdi, r12
    call _schema_free
    xor eax, eax
    mov rdx, r13
    LEAVE

# entry* | 0 _schema_find(schema, name_ptr, name_len) — ASCII case-insensitive
#   rbx name ptr, r12 name len, r13 entry, r14 left
FN _schema_find
    ENTER
    mov rbx, rsi
    mov r12, rdx
    mov r13, qword ptr [rdi + SCH_ENTRIES]
    mov r14, qword ptr [rdi + SCH_COUNT]
1:  test r14, r14
    jz 8f
    mov rcx, qword ptr [r13 + SE_NAMELEN]
    cmp rcx, r12
    jne 2f
    mov rdx, qword ptr [r13 + SE_NAME]
    mov rdi, rbx
    mov rsi, r12
    call _coll_nocase
    test rax, rax
    jz 9f
2:  add r13, SE_SIZE
    dec r14
    jmp 1b
8:  xor r13d, r13d
9:  mov rax, r13
    LEAVE
