# ============================================================================
#  SQL triggers (x86-64 port of Trigger.arm64.s) — D4 part B: BEFORE / AFTER
#  row triggers on tables, WHEN, UPDATE OF, NEW / OLD, RAISE(),
#  recursive_triggers.
#  Contract: framework/View/ENGINE.md, "SQL engine — writes".
#
#    int      _dw_fire(wt, time, event, old_row, new_row)   1 = RAISE(IGNORE)
#                                         in a BEFORE trigger: skip the row
#    noreturn _dw_raise(node)             OP_RAISE (Eval)
#
#  The triggers of a table are its sqlite_schema rows, newest first (as
#  SQLite's pTab->pTrigger list). Each firing parses the trigger again and
#  resolves its statements with NEW / OLD as an enclosing scope (_dw_outer:
#  a SEL whose FROM is two hidden pseudo sources named as the table, aliased
#  new and old, SR_ROW = the rows). The program runs under its own catch
#  point (the outer one saved), so RAISE(IGNORE) ends just this program;
#  any other error restores the outer catch point and goes on to it.
#
#  Register mapping: arm x19..x23 → rbx, r12, r13, r14, r15; x24..x28 live in
#  ENTER locals where a routine needs them (noted per routine).
# ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"
.include "sqlthread.inc"

SECTION_CSTRING
l_new:      .asciz "new"
l_old:      .asciz "old"
l_raise:    .asciz "RAISE() may only be used within a trigger-program"
l_deep:     .asciz "too many levels of trigger recursion"
l_empty:    .asciz ""

SECTION_TEXT

# frame of _dw_fire (at rsp after ENTER)
.equ FR_WT, 0
.equ FR_TIME, 8
.equ FR_EVENT, 16
.equ FR_OLD, 24
.equ FR_NEW, 32
.equ FR_I, 40
.equ FR_JMP, 48                     # 3 quads
.equ FR_OUTER, 72
.equ FR_SETC, 80
.equ FR_LASTID, 88
.equ FR_OE, 96
.equ FR_RET, 104
.equ FR_SE, 112
.equ FR_NACT, 120
.equ FR_X24, 128                    # NEW source (arm x24)
.equ FR_X25, 136                    # OLD source (x25)
.equ FR_X26, 144                    # the NEW / OLD scope SEL (x26)
.equ FR_X27, 152                    # the program: LIST of WS* (x27)
.equ FR_X28, 160                    # its index (x28)
.equ FR_SIZE, 168

# void _tg_reset() — per top-level statement (the lists live in its arena)
FN _tg_reset
    SQLT rax
    mov qword ptr [rax + SQT_TG_ACTIVE], 0
    SQLT rax
    mov qword ptr [rax + SQT_TG_IGNORE], 0
    SQLT rax
    mov qword ptr [rax + SQT_DW_SETCOLS], 0
    SQLT rax
    mov qword ptr [rax + SQT_DW_CUROE], 0
    ret

# void load(wt) — WT_TRIGS: LIST of [SE*, TR*] (newest first)
#   rbx wt, r12 TB*, r13 schema, r14 index, r15 SE*; [rsp] TR* (x24)
load:
    ENTER 16
    mov rbx, rdi
    mov qword ptr [rbx + WT_TLOADED], 1
    mov r12, qword ptr [rbx + WT_TB]
    LDQ rdi, SQT_DB
    mov rdi, qword ptr [rdi + DB_PAGER]
    call _schema_get
    test rdx, rdx
    jnz 9f
    mov r13, rax
    mov r14, qword ptr [r13 + SCH_COUNT]
1:  test r14, r14
    jz 9f
    dec r14
    imul r15, r14, SE_SIZE
    add r15, qword ptr [r13 + SCH_ENTRIES]
    cmp qword ptr [r15 + SE_KIND], SEK_TRIGGER
    jne 1b
    mov rdi, qword ptr [r15 + SE_TBL]
    mov rsi, qword ptr [r15 + SE_TBL + 8]
    mov rdx, qword ptr [r12 + TB_NAME]
    mov rcx, qword ptr [r12 + TB_NAME + 8]
    call _sqlw_name_eq
    test rax, rax
    jz 1b
    mov rdi, r15
    call parse_tr
    mov qword ptr [rsp], rax
    mov edi, 16
    call _sql_alloc
    mov qword ptr [rax], r15
    mov rcx, qword ptr [rsp]
    mov qword ptr [rax + 8], rcx
    mov rsi, rax
    mov rdi, qword ptr [rbx + WT_TRIGS]
    call _list_push
    mov qword ptr [rbx + WT_TRIGS], rax
    jmp 1b
9:  LEAVE

# TR* parse_tr(se) — a fresh parse of the CREATE TRIGGER text
parse_tr:
    sub rsp, 8
    mov rsi, qword ptr [rdi + SE_SQL + 8]
    mov rdi, qword ptr [rdi + SE_SQL]
    call _sql_lex
    mov rdi, rax
    call _sql_parse                 # (kind, node)
    mov rax, qword ptr [rdx + WS_AUX]
    add rsp, 8
    ret

# bool of_matches(tr) — UPDATE OF a, b: one of them is SET
#   rbx OF list, r12 _dw_setcols, r13 i, r14 TK*, r15 j
of_matches:
    ENTER
    mov rbx, qword ptr [rdi + TR_OF]
    mov eax, 1
    test rbx, rbx
    jz 9f
    LDQ r12, SQT_DW_SETCOLS
    test r12, r12
    jz 8f
    xor r13d, r13d
1:  cmp r13, qword ptr [rbx + L_N]
    jae 8f
    mov rax, qword ptr [rbx + L_DATA]
    mov r14, qword ptr [rax + r13*8]    # TK*
    inc r13
    xor r15d, r15d
2:  cmp r15, qword ptr [r12 + L_N]
    jae 1b
    mov rax, qword ptr [r12 + L_DATA]
    mov rax, qword ptr [rax + r15*8]    # US*
    inc r15
    mov rdi, qword ptr [rax + US_NAME]
    mov rsi, qword ptr [rax + US_NAME + 8]
    mov rdx, qword ptr [r14 + TK_PTR]
    mov rcx, qword ptr [r14 + TK_LEN]
    call _sqlw_name_eq
    test rax, rax
    jz 2b
    mov eax, 1
    jmp 9f
8:  xor eax, eax
9:  LEAVE

# bool active(rowid) — leaf: the program is running (recursion)
active:
    LDQ rax, SQT_TG_ACTIVE
    test rax, rax
    jz 8f
    mov rcx, qword ptr [rax + L_N]
    mov rdx, qword ptr [rax + L_DATA]
1:  test rcx, rcx
    jz 8f
    dec rcx
    cmp qword ptr [rdx + rcx*8], rdi
    jne 1b
    mov eax, 1
    ret
8:  xor eax, eax
    ret

# int _dw_fire(wt, time, event, old, new)
#   rbx trigger list / WS*, r12 [SE*, TR*] / SELECT's SEL, r13 SE*, r14 TR*,
#   r15 TB*; x24..x28 in the frame (FR_X24..FR_X28)
FN _dw_fire
    ENTER FR_SIZE
    mov qword ptr [rsp + FR_WT], rdi
    mov qword ptr [rsp + FR_TIME], rsi
    mov qword ptr [rsp + FR_EVENT], rdx
    mov qword ptr [rsp + FR_OLD], rcx
    mov qword ptr [rsp + FR_NEW], r8
    mov qword ptr [rsp + FR_RET], 0
    cmp qword ptr [rdi + WT_TLOADED], 0
    jne 1f
    call load
1:  mov qword ptr [rsp + FR_I], 0
2:  mov rax, qword ptr [rsp + FR_WT]    # the next trigger
    mov rbx, qword ptr [rax + WT_TRIGS]
    test rbx, rbx
    jz 90f
    mov rax, qword ptr [rsp + FR_I]
    cmp rax, qword ptr [rbx + L_N]
    jae 90f
    lea rcx, [rax + 1]
    mov qword ptr [rsp + FR_I], rcx
    mov rcx, qword ptr [rbx + L_DATA]
    mov r12, qword ptr [rcx + rax*8]
    mov r13, qword ptr [r12]        # SE*
    mov r14, qword ptr [r12 + 8]    # TR*
    mov rax, qword ptr [r14 + TR_TIME]
    cmp rax, qword ptr [rsp + FR_TIME]
    jne 2b
    mov rax, qword ptr [r14 + TR_EVENT]
    cmp rax, qword ptr [rsp + FR_EVENT]
    jne 2b
    cmp rax, K_UPDATE
    jne 3f
    mov rdi, r14
    call of_matches
    test rax, rax
    jz 2b
3:  mov rdi, qword ptr [r13 + SE_ROWID] # recursion (by sqlite_schema rowid:
    call active                     # the cached schema may be reloaded)
    test rax, rax
    jz 4f
    LDQ rax, SQT_DB
    cmp qword ptr [rax + DB_RECTRIG], 0
    je 2b
4:  SQLT rax
    cmp qword ptr [rax + SQT_DW_DEPTH], 1000
    jae 95f
    mov qword ptr [rsp + FR_SE], r13
    # a fresh parse; NEW / OLD
    mov rdi, r13
    call parse_tr
    mov r14, rax
    mov rax, qword ptr [rsp + FR_WT]
    mov r15, qword ptr [rax + WT_TB]
    mov rdi, qword ptr [r15 + TB_NAME]
    mov rsi, qword ptr [r15 + TB_NAME + 8]
    LA rdx, l_new
    mov ecx, 3
    mov r8d, 1
    call _dw_src
    mov qword ptr [rsp + FR_X24], rax
    mov rdi, qword ptr [r15 + TB_NAME]
    mov rsi, qword ptr [r15 + TB_NAME + 8]
    LA rdx, l_old
    mov ecx, 3
    mov r8d, 1
    call _dw_src
    mov qword ptr [rsp + FR_X25], rax
    xor edi, edi
    mov rsi, qword ptr [rsp + FR_X24]
    call _list_push
    mov rdi, rax
    mov rsi, qword ptr [rsp + FR_X25]
    call _list_push
    mov rdi, rax
    xor esi, esi
    call _dw_sel
    mov qword ptr [rsp + FR_X26], rax
    mov rdi, rax
    call _sql_resolve
    mov rax, qword ptr [rsp + FR_WT]
    mov rdi, qword ptr [rax + WT_NCOL]
    inc rdi
    call _dw_row                    # (the row a DELETE / INSERT lacks: NULLs)
    mov rcx, qword ptr [rsp + FR_NEW]
    test rcx, rcx
    cmovz rcx, rax
    mov rdx, qword ptr [rsp + FR_X24]
    mov qword ptr [rdx + SR_ROW], rcx
    mov rcx, qword ptr [rsp + FR_OLD]
    test rcx, rcx
    cmovz rcx, rax
    mov rdx, qword ptr [rsp + FR_X25]
    mov qword ptr [rdx + SR_ROW], rcx
    # WHEN
    mov rdi, qword ptr [r14 + TR_WHEN]
    test rdi, rdi
    jz 5f
    mov rsi, qword ptr [rsp + FR_X26]
    call _sql_resolve_expr
    mov rdi, qword ptr [r14 + TR_WHEN]
    call _sql_truth
    cmp rax, 1
    jne 2b
5:  # save the context, run the program under its own catch point
    LAQ rax, SQT_JMP
    mov rcx, qword ptr [rax]
    mov qword ptr [rsp + FR_JMP], rcx
    mov rcx, qword ptr [rax + 8]
    mov qword ptr [rsp + FR_JMP + 8], rcx
    mov rcx, qword ptr [rax + 16]
    mov qword ptr [rsp + FR_JMP + 16], rcx
    LDQ rax, SQT_DW_OUTER
    mov qword ptr [rsp + FR_OUTER], rax
    LDQ rax, SQT_DW_SETCOLS
    mov qword ptr [rsp + FR_SETC], rax
    LDQ rax, SQT_DW_CUROE
    mov qword ptr [rsp + FR_OE], rax
    LDQ rax, SQT_DB
    mov rax, qword ptr [rax + DB_LASTID]
    mov qword ptr [rsp + FR_LASTID], rax
    LDQ rdi, SQT_TG_ACTIVE
    mov rax, qword ptr [rsp + FR_SE]
    mov rsi, qword ptr [rax + SE_ROWID]
    xor eax, eax
    test rdi, rdi
    jz 51f
    mov rax, qword ptr [rdi + L_N]
51: mov qword ptr [rsp + FR_NACT], rax
    call _list_push
    SQLT rcx
    mov qword ptr [rcx + SQT_TG_ACTIVE], rax
    SQLT rcx
    inc qword ptr [rcx + SQT_DW_DEPTH]
    mov rax, qword ptr [rsp + FR_X26]
    SQLT rcx
    mov qword ptr [rcx + SQT_DW_OUTER], rax
    LAQ rax, SQT_JMP                # the catch point (SQL_CATCH 80f)
    mov qword ptr [rax], rsp
    mov qword ptr [rax + 8], rbp
    lea rcx, [rip + 80f]
    mov qword ptr [rax + 16], rcx
    mov rax, qword ptr [r14 + TR_BODY]
    mov qword ptr [rsp + FR_X27], rax
    mov qword ptr [rsp + FR_X28], 0
6:  mov rax, qword ptr [rsp + FR_X27]
    test rax, rax
    jz 70f
    mov rcx, qword ptr [rsp + FR_X28]
    cmp rcx, qword ptr [rax + L_N]
    jae 70f
    mov rdx, qword ptr [rax + L_DATA]
    mov rbx, qword ptr [rdx + rcx*8]    # WS*
    inc rcx
    mov qword ptr [rsp + FR_X28], rcx
    SQLT rax
    inc qword ptr [rax + SQT_GEN]
    cmp qword ptr [rbx + WS_OR], 0  # no OR clause: the outer statement's
    jne 61f
    mov rax, qword ptr [rsp + FR_OE]
    mov qword ptr [rbx + WS_OR], rax
61: mov rax, qword ptr [rbx + WS_KIND]
    mov rdi, rbx
    cmp rax, WSK_INSERT
    jne 62f
    call _dw_insert
    jmp 6b
62: cmp rax, WSK_UPDATE
    jne 63f
    call _dw_update
    jmp 6b
63: cmp rax, WSK_DELETE
    jne 64f
    call _dw_delete
    jmp 6b
64: mov r12, qword ptr [rbx + WS_SEL]   # SELECT: run, rows dropped
    test r12, r12
    jz 6b
    mov rdi, r12
    mov rsi, qword ptr [rsp + FR_X26]
    call _sql_resolve_in
    mov rdi, r12
    call _sql_run
    jmp 6b
70: call restore                    # done: the next trigger
    jmp 2b
80: # a throw inside the program (rsp, rbp as set above)
    call restore
    SQLT rax
    cmp qword ptr [rax + SQT_TG_IGNORE], 0
    je 85f
    SQLT rax
    mov qword ptr [rax + SQT_TG_IGNORE], 0
    xor eax, eax                    # RAISE(IGNORE): skip the row (BEFORE)
    cmp qword ptr [rsp + FR_TIME], K_BEFORE
    sete al
    mov qword ptr [rsp + FR_RET], rax
    jmp 90f
85: LAQ rax, SQT_JMP                # an error: on to the outer catch point
    mov rsp, qword ptr [rax]
    mov rbp, qword ptr [rax + 8]
    jmp qword ptr [rax + 16]
90: mov rax, qword ptr [rsp + FR_RET]
    LEAVE
95: LA rdi, l_deep
    call _sql_throw

# restore — leaf (frame of _dw_fire at rsp + 8, above the return address);
# clobbers rax, rcx, r8
restore:
    lea r8, [rsp + 8]               # the _dw_fire frame
    LAQ rcx, SQT_JMP
    mov rax, qword ptr [r8 + FR_JMP]
    mov qword ptr [rcx], rax
    mov rax, qword ptr [r8 + FR_JMP + 8]
    mov qword ptr [rcx + 8], rax
    mov rax, qword ptr [r8 + FR_JMP + 16]
    mov qword ptr [rcx + 16], rax
    mov rax, qword ptr [r8 + FR_OUTER]
    SQLT rcx
    mov qword ptr [rcx + SQT_DW_OUTER], rax
    mov rax, qword ptr [r8 + FR_SETC]
    SQLT rcx
    mov qword ptr [rcx + SQT_DW_SETCOLS], rax
    mov rax, qword ptr [r8 + FR_OE]
    SQLT rcx
    mov qword ptr [rcx + SQT_DW_CUROE], rax
    LDQ rcx, SQT_DB
    mov rax, qword ptr [r8 + FR_LASTID]
    mov qword ptr [rcx + DB_LASTID], rax
    SQLT rcx
    dec qword ptr [rcx + SQT_DW_DEPTH]
    LDQ rcx, SQT_TG_ACTIVE
    mov rax, qword ptr [r8 + FR_NACT]
    mov qword ptr [rcx + L_N], rax
    ret

# noreturn _dw_raise(node) — RAISE(IGNORE | ROLLBACK | ABORT | FAIL, msg)
#   rbx node, r12 conflict mode
FN _dw_raise
    ENTER
    mov rbx, rdi
    SQLT rax
    cmp qword ptr [rax + SQT_DW_DEPTH], 0
    je 90f
    mov r12, qword ptr [rbx + E_AUX]
    cmp r12, OE_IGNORE
    jne 1f
    SQLT rax
    mov qword ptr [rax + SQT_TG_IGNORE], 1
    LAQ rax, SQT_JMP
    mov rsp, qword ptr [rax]
    mov rbp, qword ptr [rax + 8]
    jmp qword ptr [rax + 16]
1:  mov rdi, qword ptr [rbx + E_L]
    call _sql_eval                  # (t, a, b)
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    mov ecx, AFF_TEXT
    call _sql_affinity
    LA rdi, l_empty
    mov rsi, rdx
    mov rdx, rcx
    xor ecx, ecx
    call _sql_msg
    SQLT rsi
    mov qword ptr [rsi + SQT_DW_OE], r12
    mov edi, 19
    mov rsi, rax
    call _sql_throw_code
90: LA rdi, l_raise
    call _sql_throw
