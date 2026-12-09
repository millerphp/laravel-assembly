# ============================================================================
#  SQL writes (x86-64 port of Dml.arm64.s) — D4 part B: INSERT / REPLACE /
#  UPDATE / DELETE with SQLite 3.45's semantics on top of the storage write
#  API (ENGINE.md "SQLite storage — write API (D4)"): column affinity on
#  store, the rowid and INTEGER PRIMARY KEY, AUTOINCREMENT, NOT NULL / CHECK /
#  UNIQUE / PRIMARY KEY with every conflict mode, upsert, RETURNING, index
#  maintenance (partial and expression indexes), generated columns; the
#  trigger and foreign-key hooks are in Trigger.<arch>.s / Fkey.<arch>.s.
#  Contract: framework/View/ENGINE.md, "SQL engine — writes".
#
#  Rows are slot arrays of ncol + 1 values in table column order, the last
#  one the rowid (NULL for WITHOUT ROWID tables) — the SR_ROW layout, so a
#  write target's pseudo source (WT_SRC) evaluates CHECK / index / generated
#  expressions on them directly.
#
#    void     _dw_reset()                       per top-level statement
#    WT*      _dw_wt(tb)                        the write target for a table
#    ROWSET*  _dw_insert(ws) / _dw_update(ws) / _dw_delete(ws)
#    int      _dw_insert_row(wt, row, oe, ups)  0 written, 1 skipped, 2 upserted
#    int      _dw_update_row(wt, old, new, oe)  0 written, 1 skipped
#    void     _dw_delete_row(wt, old, flags)    flags: 1 = REPLACE's delete
#    bool     _dw_load(wt, key_row, out)        re-read a stored row
#    void     _dw_raw_insert(wt, row) / _dw_raw_delete(wt, row)
#    noreturn _dw_constraint(oe, msg)           SQLITE_CONSTRAINT (19)
#
#  Register mapping: arm x19..x23 → rbx, r12..r15 unless noted; the extra
#  callee-saved registers (x24..x28) live in ENTER locals, noted per
#  routine. Every external callee is assumed to clobber all caller-saved
#  registers. Local leaf helpers with narrower clobbers say so (col_at,
#  col_aff, set_row: rax only; bt_ok: nothing when err == 0).
# ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"
.include "sqlthread.inc"

.equ SQ_CONSTRAINT, 19
.equ SQ_MISMATCH, 20
.equ MAX_6BYTE, 0x7fffffffffff

SECTION_CSTRING
l_nosuchtab:  .asciz "no such table: "
l_view1:      .asciz "cannot modify "
l_view2:      .asciz " because it is a view"
l_master:     .asciz "table "
l_master2:    .asciz " may not be modified"
l_mastername: .asciz "sqlite_master"
l_nocol1:     .asciz "table "
l_nocol2:     .asciz " has no column named "
l_nosuchcol:  .asciz "no such column: "
l_genins:     .asciz "cannot INSERT into generated column \""
l_genupd:     .asciz "cannot UPDATE generated column \""
l_q:          .asciz "\""
l_ncols1:     .asciz " has "
l_ncols2:     .asciz " columns but "
l_ncols3:     .asciz " values were supplied"
l_nvals1:     .asciz " values for "
l_nvals2:     .asciz " columns"
l_notnull:    .asciz "NOT NULL constraint failed: "
l_unique:     .asciz "UNIQUE constraint failed: "
l_check:      .asciz "CHECK constraint failed: "
l_index1:     .asciz "index '"
l_index2:     .asciz "'"
l_dot:        .asciz "."
l_comma:      .asciz ", "
l_empty:      .asciz ""
l_mismatch:   .asciz "datatype mismatch"
l_rowid:      .asciz "rowid"
l_oid:        .asciz "oid"
l_rowid2:     .asciz "_rowid_"
l_upsert1:    .asciz "ON CONFLICT clause does not match any PRIMARY KEY or UNIQUE constraint"
l_upsert2:    .asciz "excluded"
l_sqlite_:    .asciz "sqlite_"
l_seqname:    .asciz "sqlite_sequence"
l_strict1:    .asciz "cannot store "
l_strict2:    .asciz " value in "
l_strict3:    .asciz " column "
l_t_int:      .asciz "INTEGER"
l_t_real:     .asciz "REAL"
l_t_text:     .asciz "TEXT"
l_t_blob:     .asciz "BLOB"
l_t_any:      .asciz "ANY"
l_t_int2:     .asciz "INT"
l_full:       .asciz "database or disk is full"

SECTION_TEXT

# copy one 24-byte slot (clobbers r10, r11: never pass them as operands)
.macro SCOPY dst, src
    mov r10, qword ptr [\src]
    mov r11, qword ptr [\src + 8]
    mov qword ptr [\dst], r10
    mov qword ptr [\dst + 8], r11
    mov r10, qword ptr [\src + 16]
    mov qword ptr [\dst + 16], r10
.endm

# a NULL slot at \p
.macro ZSLOT p
    mov qword ptr [\p], 0
    mov qword ptr [\p + 8], 0
    mov qword ptr [\p + 16], 0
.endm

# store (rax, rdx, rcx) into the slot at \p
.macro STSLOT p
    mov qword ptr [\p], rax
    mov qword ptr [\p + 8], rdx
    mov qword ptr [\p + 16], rcx
.endm

# (t,a,b) result in rax, rdx, rcx → arguments rdi, rsi, rdx
.macro TAB_ARGS
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
.endm

# the database's pager into \reg
.macro PAGER reg
    LDQ \reg, SQT_DB
    mov \reg, qword ptr [\reg + DB_PAGER]
.endm

# a storage error in rax becomes the statement's error
.macro BTOK
    mov rdi, rax
    call bt_ok
.endm

# arm64 fcvtzs: truncate toward zero, saturating; NaN → 0
.macro FCVTZS dst, xs
    cvttsd2si \dst, \xs
    cmp \dst, 1                     # overflows only for INT64_MIN
    jno .Lfz\@
    ucomisd \xs, \xs
    mov \dst, 0
    jp .Lfz\@
    movq \dst, \xs
    sar \dst, 63
    not \dst
    btc \dst, 63                    # +: INT64_MAX, -: INT64_MIN
.Lfz\@:
.endm

# --------------------------------------------------------------------------
#  small helpers
# --------------------------------------------------------------------------

# void _dw_reset()
FN _dw_reset
    xor eax, eax
    STQ rax, SQT_DW_WTS, r11
    STQ rax, SQT_DW_OE, r11
    STQ rax, SQT_DW_FKIMM, r11
    STQ rax, SQT_DW_DEPTH, r11
    STQ rax, SQT_DW_RET, r11
    STQ rax, SQT_DW_RSEL, r11
    STQ rax, SQT_DW_NCHG, r11
    STQ rax, SQT_DW_ROWS_DONE, r11
    STQ rax, SQT_DW_TCHG, r11
    jmp _tg_reset

# void bt_ok(err rdi) — a storage error becomes the statement's error.
# err == 0: returns with every register intact.
bt_ok:
    test rdi, rdi
    jnz 1f
    ret
1:  push rbx                        # (aligns rsp for the calls)
    mov rbx, rdi
    call _sq_errstr
    mov rsi, rax
    mov rdi, rbx
    call _sql_throw_code
FN _dw_bt_ok
    jmp bt_ok

# noreturn _dw_constraint(oe, msg) — SQLITE_CONSTRAINT with the conflict
# mode the statement transaction must honour (Txn reads _dw_oe)
FN _dw_constraint
    STQ rdi, SQT_DW_OE, r11
    mov edi, SQ_CONSTRAINT
    jmp _sql_throw_code             # rsi = msg

# slots* _dw_row(n) — n NULL slots
FN _dw_row
    imul rdi, rdi, SLOT_SIZE
    jmp _sql_alloc

# void _dw_copy(dst, src, n) — n slots
FN _dw_copy
    imul rdx, rdx, SLOT_SIZE
    jmp _mem_copy

# cstr cat(prefix_cstr, ptr, len) — prefix + slice
cat:
    xor ecx, ecx
    jmp _sql_msg

# cstr cat_col(prefix_cstr, tb, col) — prefix + "t.c"
#   rbx tb (x19), r12 col (x20)
cat_col:
    ENTER
    mov rbx, rsi
    mov r12, rdx
    mov rsi, qword ptr [rbx + TB_NAME]
    mov rdx, qword ptr [rbx + TB_NAME + 8]
    LA rcx, l_dot
    call _sql_msg
    mov rdi, rax
    imul rax, r12, CO_SIZE
    add rax, qword ptr [rbx + TB_COLS]
    mov rsi, qword ptr [rax + CO_NAME]
    mov rdx, qword ptr [rax + CO_NAME + 8]
    call cat
    LEAVE

# CO* col_at(tb, i) — leaf; clobbers only rax
col_at:
    imul rax, rsi, CO_SIZE
    add rax, qword ptr [rdi + TB_COLS]
    ret

# bool is_rowid_name(ptr, len)
#   rbx ptr, r12 len
is_rowid_name:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    LA rdx, l_rowid
    call _sqlw_name_eq_cstr
    test rax, rax
    jnz 9f
    mov rdi, rbx
    mov rsi, r12
    LA rdx, l_oid
    call _sqlw_name_eq_cstr
    test rax, rax
    jnz 9f
    mov rdi, rbx
    mov rsi, r12
    LA rdx, l_rowid2
    call _sqlw_name_eq_cstr
9:  LEAVE

# bool _sqlw_name_eq_cstr(ptr, len, cstr) — ASCII case-insensitive (leaf:
# rax, rcx, r8..r11)
FN _sqlw_name_eq_cstr
    xor r8d, r8d
1:  movzx r9d, byte ptr [rdx + r8]
    cmp r8, rsi
    je 8f
    test r9d, r9d
    jz 7f
    movzx r10d, byte ptr [rdi + r8]
    mov eax, r9d
    or eax, 0x20
    mov ecx, r10d
    or ecx, 0x20
    lea r11d, [rax - 'a']
    cmp r11d, 25
    ja 2f
    cmp eax, ecx
    jne 7f
    jmp 3f
2:  cmp r9d, r10d
    jne 7f
3:  inc r8
    jmp 1b
7:  xor eax, eax
    ret
8:  xor eax, eax
    test r9d, r9d
    sete al
    ret

# bool _sqlw_name_eq(p1, l1, p2, l2) — ASCII case-insensitive (leaf: rax,
# rcx, r8..r11)
FN _sqlw_name_eq
    cmp rsi, rcx
    jne 7f
    xor r8d, r8d
1:  cmp r8, rsi
    je 8f
    movzx r9d, byte ptr [rdi + r8]
    movzx r10d, byte ptr [rdx + r8]
    mov eax, r9d
    or eax, 0x20
    lea r11d, [rax - 'a']
    cmp r11d, 25
    ja 2f
    mov ecx, r10d
    or ecx, 0x20
    cmp eax, ecx
    jne 7f
    jmp 3f
2:  cmp r9d, r10d
    jne 7f
3:  inc r8
    jmp 1b
7:  xor eax, eax
    ret
8:  mov eax, 1
    ret

# (t,a,b) _dw_aff(t,a,b, aff) — affinity as a stored value gets it
# (applyAffinity): TEXT converts numbers; NUMERIC / INTEGER also turn an
# integral REAL into an INTEGER; REAL makes numbers REAL
FN _dw_aff
    sub rsp, 8
    cmp rdi, V_STR
    je 1f
    cmp rcx, AFF_TEXT
    je 1f
    cmp rcx, AFF_NUMERIC
    jb 9f
    cmp rcx, AFF_REAL
    ja 9f
    cmp rdi, V_FLOAT
    jne 2f
    cmp rcx, AFF_REAL
    je 9f
    movq xmm0, rsi                  # NUMERIC / INTEGER: integral REAL → INTEGER
    FCVTZS r8, xmm0
    cvtsi2sd xmm1, r8
    ucomisd xmm0, xmm1
    jp 9f
    jne 9f
    mov r9, 0x7fffffffffffffff
    cmp r8, r9
    je 9f
    inc r9                          # INT64_MIN
    cmp r8, r9
    je 9f
    mov edi, V_INT
    mov rsi, r8
    jmp 9f
2:  cmp rdi, V_INT
    jne 9f
    cmp rcx, AFF_REAL
    jne 9f
1:  call _sql_affinity
    add rsp, 8
    ret
9:  mov rax, rdi
    mov rcx, rdx
    mov rdx, rsi
    add rsp, 8
    ret

# (ok, int) must_int(t,a,b) — OP_MustBeInt after NUMERIC affinity
must_int:
    sub rsp, 8
    mov ecx, AFF_INTEGER
    call _dw_aff
    add rsp, 8
    cmp rax, V_INT
    jne 8f
    mov eax, 1                      # rdx = the integer
    ret
8:  xor eax, eax
    ret

# noreturn mismatch()
mismatch:
    mov eax, OE_ABORT
    STQ rax, SQT_DW_OE, r11
    mov edi, SQ_MISMATCH
    LA rsi, l_mismatch
    jmp _sql_throw_code

# --------------------------------------------------------------------------
#  pseudo sources: a FROM item bound to a table whose row the writer sets
# --------------------------------------------------------------------------

# SRC* _dw_src(name, nlen, alias, alen, pseudo)
#   rbx name, r12 nlen, r13 alias, r14 alen, r15 pseudo
FN _dw_src
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    mov edi, SR_SIZE
    call _sql_alloc
    mov qword ptr [rax + SR_KIND], SK_TABLE
    mov qword ptr [rax + SR_JOIN], JT_INNER
    mov qword ptr [rax + SR_NAME], rbx
    mov qword ptr [rax + SR_NAME + 8], r12
    mov qword ptr [rax + SR_ALIAS], r13
    mov qword ptr [rax + SR_ALIAS + 8], r14
    mov qword ptr [rax + SR_PSEUDO], r15
    LEAVE

# SEL* _dw_sel(from LIST, cols LIST | 0) — a core; cols 0 = one NULL column
#   rbx from, r12 cols, r13 sel, r14 expr
FN _dw_sel
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov edi, SL_SIZE
    call _sql_alloc
    mov r13, rax
    mov qword ptr [r13 + SL_FROM], rbx
    test r12, r12
    jnz 1f
    mov edi, E_SIZE
    call _sql_alloc
    mov qword ptr [rax + E_OP], OP_LIT
    mov r14, rax
    mov edi, RC_SIZE
    call _sql_alloc
    mov qword ptr [rax + RC_EXPR], r14
    mov rsi, rax
    xor edi, edi
    call _list_push
    mov r12, rax
1:  mov qword ptr [r13 + SL_COLS], r12
    mov rax, r13
    LEAVE

# --------------------------------------------------------------------------
#  write targets
# --------------------------------------------------------------------------

# WT* _dw_wt(tb)
#   rbx tb (x19), r12 wt (x20), r13 src / i (x21), r14 (x22), r15 (x23);
#   [rsp] next slot (x24), [rsp + 8] pass (x25), [rsp + 16] index (x26);
#   x27 / x28 → r9 / r8 (no call in between)
FN _dw_wt
    ENTER 32
    mov rbx, rdi
    LDQ r12, SQT_DW_WTS
    test r12, r12
    jz 2f
    xor r13d, r13d
1:  cmp r13, qword ptr [r12 + L_N]
    jae 2f
    mov r10, qword ptr [r12 + L_DATA]
    mov rax, qword ptr [r10 + r13*8]
    cmp qword ptr [rax + WT_TB], rbx
    je 99f
    inc r13
    jmp 1b
2:  mov edi, WT_SIZE
    call _sql_alloc
    mov r12, rax
    mov qword ptr [r12 + WT_TB], rbx
    mov rax, qword ptr [rbx + TB_NCOL]
    mov qword ptr [r12 + WT_NCOL], rax
    # the pseudo source (named as the table) and its SEL
    mov rdi, qword ptr [rbx + TB_NAME]
    mov rsi, qword ptr [rbx + TB_NAME + 8]
    mov rdx, rdi
    mov rcx, rsi
    xor r8d, r8d
    call _dw_src
    mov r13, rax
    mov qword ptr [r12 + WT_SRC], r13
    mov rsi, r13
    xor edi, edi
    call _list_push
    mov rdi, rax
    xor esi, esi
    call _dw_sel
    mov qword ptr [r12 + WT_SEL], rax
    mov rdi, rax
    call _sql_resolve
    mov rax, qword ptr [r13 + SR_TAB]   # the TB the resolver binds (same cache)
    mov qword ptr [r12 + WT_TB], rax
    mov rbx, rax
    # cursors, buffers
    mov edi, CUR_SIZE
    call _sql_alloc
    mov qword ptr [r12 + WT_CUR], rax
    mov edi, CUR_SIZE
    call _sql_alloc
    mov qword ptr [r12 + WT_ICUR], rax
    mov rdi, qword ptr [rbx + TB_NCOL]
    add rdi, 2
    call _dw_row
    mov qword ptr [r12 + WT_TMP], rax
    # fields in a table record
    xor r14d, r14d
    xor r15d, r15d
3:  cmp r14, qword ptr [rbx + TB_NCOL]
    jae 4f
    mov r10, qword ptr [rbx + TB_RECPOS]
    mov r10, qword ptr [r10 + r14*8]
    test r10, r10
    js 31f
    inc r15
31: inc r14
    jmp 3b
4:  mov qword ptr [r12 + WT_NFLD], r15
    # CHECK constraints
    mov r14, qword ptr [rbx + TB_CHECKS]
    test r14, r14
    jz 5f
    mov rdi, qword ptr [r14 + L_N]
    shl rdi, 3
    call _sql_alloc
    mov qword ptr [r12 + WT_CHECKS], rax
    xor r15d, r15d
41: cmp r15, qword ptr [r14 + L_N]
    jae 5f
    mov r10, qword ptr [r14 + L_DATA]
    mov r10, qword ptr [r10 + r15*8]
    mov rdi, qword ptr [r10 + CK_EXPR]
    mov rsi, r13
    mov rdx, qword ptr [r12 + WT_SEL]
    call _sql_bind_expr
    mov r9, qword ptr [r12 + WT_CHECKS]
    mov qword ptr [r9 + r15*8], rax
    inc r15
    jmp 41b
5:  # generated columns and defaults
    mov rdi, qword ptr [rbx + TB_NCOL]
    shl rdi, 3
    call _sql_alloc
    mov qword ptr [r12 + WT_GEN], rax
    mov rdi, qword ptr [rbx + TB_NCOL]
    shl rdi, 3
    call _sql_alloc
    mov qword ptr [r12 + WT_DFLT], rax
    xor r14d, r14d
51: cmp r14, qword ptr [rbx + TB_NCOL]
    jae 6f
    mov rdi, rbx
    mov rsi, r14
    call col_at
    mov r15, rax
    mov rdi, qword ptr [r15 + CO_DFLT]
    test rdi, rdi
    jz 53f
    mov rsi, r13
    mov rdx, qword ptr [r12 + WT_SEL]
    call _sql_bind_expr
    mov r10, qword ptr [r12 + WT_GEN]
    test qword ptr [r15 + CO_FLAGS], COF_GEN
    jnz 52f
    mov r10, qword ptr [r12 + WT_DFLT]
52: mov qword ptr [r10 + r14*8], rax
53: inc r14
    jmp 51b
6:  # indexes: newest first, REPLACE constraints last
    mov r14, qword ptr [rbx + TB_IDX]
    xor r15d, r15d
    test r14, r14
    jz 61f
    mov r15, qword ptr [r14 + L_N]
61: mov qword ptr [r12 + WT_NIX], r15
    imul rdi, r15, WX_SIZE
    call _sql_alloc
    mov qword ptr [r12 + WT_IXS], rax
    mov qword ptr [rsp], 0          # next slot
    mov qword ptr [rsp + 8], 0      # pass 0: not REPLACE, pass 1: REPLACE
62: mov qword ptr [rsp + 16], r15   # from the newest
63: mov rax, qword ptr [rsp + 16]
    test rax, rax
    jz 66f
    dec rax
    mov qword ptr [rsp + 16], rax
    mov r10, qword ptr [r14 + L_DATA]
    mov r9, qword ptr [r10 + rax*8] # IX*
    xor eax, eax
    cmp qword ptr [r9 + IX_OE], OE_REPLACE
    sete al
    cmp rax, qword ptr [rsp + 8]
    jne 63b
    imul r8, qword ptr [rsp], WX_SIZE
    add r8, qword ptr [r12 + WT_IXS]
    inc qword ptr [rsp]
    mov qword ptr [r8 + WX_IX], r9
    mov rdi, r12
    mov rsi, r8
    call wix_setup
    jmp 63b
66: inc qword ptr [rsp + 8]
    cmp qword ptr [rsp + 8], 2
    jb 62b
    LDQ rdi, SQT_DW_WTS             # remember it
    mov rsi, r12
    call _list_push
    STQ rax, SQT_DW_WTS, r11
    mov rax, r12
99: LEAVE

# void wix_setup(wt, wix) — bound expressions of an index, key buffer
#   rbx wt, r12 wix, r13 IX, r14 i
wix_setup:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, qword ptr [r12 + WX_IX]
    mov rdi, qword ptr [r13 + IX_NFIELD]
    call _dw_row
    mov qword ptr [r12 + WX_KEY], rax
    mov rdi, qword ptr [r13 + IX_NFIELD]
    inc rdi
    call _dw_row
    mov qword ptr [r12 + WX_TMP], rax
    mov rdi, qword ptr [r13 + IX_NFIELD]
    shl rdi, 3
    call _sql_alloc
    mov qword ptr [r12 + WX_EXPRS], rax
    xor r14d, r14d
1:  cmp r14, qword ptr [r13 + IX_NFIELD]
    jae 3f
    mov r10, qword ptr [r13 + IX_COLS]
    mov r10, qword ptr [r10 + r14*8]
    cmp r10, -2
    jne 2f
    mov r10, qword ptr [r13 + IX_EXPRS]
    mov rdi, qword ptr [r10 + r14*8]
    mov rsi, qword ptr [rbx + WT_SRC]
    mov rdx, qword ptr [rbx + WT_SEL]
    call _sql_bind_expr
    mov r10, qword ptr [r12 + WX_EXPRS]
    mov qword ptr [r10 + r14*8], rax
2:  inc r14
    jmp 1b
3:  mov rdi, qword ptr [r13 + IX_WHERE]
    test rdi, rdi
    jz 9f
    mov rsi, qword ptr [rbx + WT_SRC]
    mov rdx, qword ptr [rbx + WT_SEL]
    call _sql_bind_expr
    mov qword ptr [r12 + WX_WHERE], rax
9:  LEAVE

# void set_row(wt, row) — leaf (rax only): the pseudo source reads row
set_row:
    mov rax, qword ptr [rdi + WT_SRC]
    mov qword ptr [rax + SR_ROW], rsi
    ret

# --------------------------------------------------------------------------
#  records and index keys
# --------------------------------------------------------------------------

# (t,a,b) store_val(slot*, aff) — leaf (rax, rcx, rdx, r8, r9, xmm0, xmm1):
# a REAL column's integral value is stored as an INTEGER (OP_MakeRecord's
# MEM_IntReal)
store_val:
    mov rax, qword ptr [rdi]
    mov rdx, qword ptr [rdi + 8]
    mov rcx, qword ptr [rdi + 16]
    cmp rsi, AFF_REAL
    jne 8f
    cmp rax, V_FLOAT
    jne 8f
    movq xmm0, rdx
    FCVTZS r8, xmm0
    cvtsi2sd xmm1, r8
    ucomisd xmm0, xmm1
    jp 8f
    jne 8f
    mov r9, MAX_6BYTE
    cmp r8, r9
    jg 8f
    neg r9
    cmp r8, r9
    jl 8f
    mov eax, V_INT
    mov rdx, r8
8:  ret

# flags rec_flags() — leaf (rax, rcx): REC_FMT4 when the schema format is ≥ 4
rec_flags:
    LDQ rax, SQT_DB
    mov rax, qword ptr [rax + DB_PAGER]
    mov rcx, qword ptr [rax + PG_SFORMAT]
    xor eax, eax
    cmp rcx, 4
    setae al
    test rcx, rcx
    jnz 1f
    mov eax, 1                      # a new database: format 4
1:  ret

# (ptr, len) _dw_record(wt, row) — the table record
#   rbx wt, r12 row, r13 TB, r14 TMP (x22), r15 col (x23);
#   [rsp] destination field (x25); x24 → rax (no call in between)
FN _dw_record
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, qword ptr [rbx + WT_TB]
    mov r14, qword ptr [rbx + WT_TMP]
    xor r15d, r15d
1:  cmp r15, qword ptr [r13 + TB_NCOL]
    jae 5f
    mov r10, qword ptr [r13 + TB_RECPOS]
    mov rax, qword ptr [r10 + r15*8]
    test rax, rax
    js 4f
    imul rax, rax, SLOT_SIZE
    add rax, r14                    # destination field
    mov qword ptr [rsp], rax
    cmp qword ptr [r13 + TB_IPK], r15
    jne 2f
    ZSLOT rax                       # the rowid alias: NULL in the record
    jmp 4f
2:  mov rsi, r13
    mov rdx, r15
    call col_aff
    mov rsi, rax
    imul rdi, r15, SLOT_SIZE
    add rdi, r12
    call store_val
    mov r8, qword ptr [rsp]
    STSLOT r8
4:  inc r15
    jmp 1b
5:  call rec_flags
    mov rdx, rax
    mov rdi, r14
    mov rsi, qword ptr [rbx + WT_NFLD]
    call _rec_encode
    test rax, rax
    jnz 9f
    mov edi, SQ_NOMEM
    call bt_ok
9:  LEAVE

# aff col_aff(slot, tb, col) — leaf (rax only)
col_aff:
    imul rax, rdx, CO_SIZE
    add rax, qword ptr [rsi + TB_COLS]
    mov rax, qword ptr [rax + CO_AFF]
    ret

# slots* _dw_ixkey(wt, wix, row) — the index record's fields (WX_KEY)
#   rbx wt, r12 wix, r13 row, r14 IX (x22), r15 key (x23);
#   [rsp] TB (x24), [rsp + 8] i (x25), [rsp + 16] field (x26),
#   [rsp + 24] column (x27)
FN _dw_ixkey
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, qword ptr [r12 + WX_IX]
    mov r15, qword ptr [r12 + WX_KEY]
    mov rax, qword ptr [rbx + WT_TB]
    mov qword ptr [rsp], rax
    mov qword ptr [rsp + 8], 0
1:  mov rax, qword ptr [rsp + 8]
    cmp rax, qword ptr [r14 + IX_NFIELD]
    jae 9f
    imul rcx, rax, SLOT_SIZE
    add rcx, r15
    mov qword ptr [rsp + 16], rcx
    mov r9, qword ptr [r14 + IX_COLS]
    mov r9, qword ptr [r9 + rax*8]
    mov qword ptr [rsp + 24], r9
    cmp r9, -2
    je 3f
    cmp r9, -1
    jne 2f
    mov rax, qword ptr [rbx + WT_NCOL]  # the rowid
    imul rax, rax, SLOT_SIZE
    add rax, r13
    SCOPY rcx, rax
    jmp 8f
2:  mov rsi, qword ptr [rsp]        # a column
    mov rdx, r9
    call col_aff
    mov rsi, rax
    imul rdi, qword ptr [rsp + 24], SLOT_SIZE
    add rdi, r13
    call store_val
    mov r8, qword ptr [rsp + 16]
    STSLOT r8
    jmp 8f
3:  mov rdi, rbx                    # an expression
    mov rsi, r13
    call set_row
    mov r9, qword ptr [r12 + WX_EXPRS]
    mov rax, qword ptr [rsp + 8]
    mov rdi, qword ptr [r9 + rax*8]
    call _sql_eval
    mov r8, qword ptr [rsp + 16]
    STSLOT r8
    mov rdi, r8
    call _sql_persist
8:  inc qword ptr [rsp + 8]
    jmp 1b
9:  mov rax, r15
    LEAVE

# void _dw_raw_insert(wt, row) — the table entry and every index entry
#   rbx wt, r12 row, r13 TB, r14 i (x24), r15 wix (x25)
FN _dw_raw_insert
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, qword ptr [rbx + WT_TB]
    call _dw_table_put              # (rdi, rsi: wt, row)
    xor r14d, r14d                  # indexes
3:  cmp r14, qword ptr [rbx + WT_NIX]
    jae 9f
    imul r15, r14, WX_SIZE
    add r15, qword ptr [rbx + WT_IXS]
    inc r14
    mov rdi, rbx
    mov rsi, r15
    mov rdx, r12
    call _dw_ix_insert
    jmp 3b
9:  LEAVE

# void _dw_table_put(wt, row) — the table b-tree entry only (replaces)
#   rbx wt, r12 row, r13 TB, r14 record (x22), r15 its length (x23)
FN _dw_table_put
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, qword ptr [rbx + WT_TB]
    call _dw_record                 # (rdi, rsi: wt, row)
    mov r14, rax
    mov r15, rdx
    mov rdi, qword ptr [rbx + WT_CUR]
    PAGER rsi
    mov rdx, qword ptr [r13 + TB_ROOT]
    mov ecx, BT_TABLE
    test qword ptr [r13 + TB_FLAGS], TBF_WITHOUT_ROWID
    jz 0f
    mov ecx, BT_INDEX
0:  call _bt_cursor_init
    test qword ptr [r13 + TB_FLAGS], TBF_WITHOUT_ROWID
    jnz 1f
    mov rdi, qword ptr [rbx + WT_CUR]
    imul rax, qword ptr [rbx + WT_NCOL], SLOT_SIZE
    mov rsi, qword ptr [r12 + rax + 8]  # rowid
    mov rdx, r14
    mov rcx, r15
    call _bt_insert
    BTOK
    jmp 2f
1:  mov r9, qword ptr [r13 + TB_PK]
    mov rdi, qword ptr [rbx + WT_CUR]
    mov rsi, r14
    mov rdx, r15
    mov rcx, qword ptr [r13 + TB_NPK]
    mov r8, qword ptr [r9 + IX_KI]
    call _bt_insert_index
    BTOK
2:  LEAVE

# void _dw_ix_insert(wt, wix, row) — the row's entry in one index (none
# when a partial index's WHERE is not true)
#   rbx wt (x19), r12 row (x20), r13 wix (x25), r14 record (x22),
#   r15 its length (x23); [rsp] IX (x26)
FN _dw_ix_insert
    ENTER 16
    mov rbx, rdi
    mov r13, rsi
    mov r12, rdx
    call wix_applies                # (rdi, rsi, rdx: wt, wix, row)
    test rax, rax
    jz 9f
    mov rdi, rbx
    mov rsi, r13
    mov rdx, r12
    call _dw_ixkey
    mov rax, qword ptr [r13 + WX_IX]
    mov qword ptr [rsp], rax
    call rec_flags
    mov rdx, rax
    mov rdi, qword ptr [r13 + WX_KEY]
    mov rax, qword ptr [rsp]
    mov rsi, qword ptr [rax + IX_NFIELD]
    call _rec_encode
    mov r14, rax
    mov r15, rdx
    mov rdi, qword ptr [rbx + WT_ICUR]
    PAGER rsi
    mov rax, qword ptr [rsp]
    mov rdx, qword ptr [rax + IX_ROOT]
    mov ecx, BT_INDEX
    call _bt_cursor_init
    mov rdi, qword ptr [rbx + WT_ICUR]
    mov rsi, r14
    mov rdx, r15
    xor ecx, ecx
    mov rax, qword ptr [rsp]
    mov r8, qword ptr [rax + IX_KI]
    call _bt_insert_index
    BTOK
9:  LEAVE

# bool wix_applies(wt, wix, row) — a partial index's WHERE is true
#   rbx WHERE, r12 result
wix_applies:
    ENTER
    mov rbx, qword ptr [rsi + WX_WHERE]
    mov r12d, 1
    test rbx, rbx
    jz 9f
    mov rsi, rdx
    call set_row
    mov rdi, rbx
    call _sql_truth
    xor r12d, r12d
    cmp rax, 1
    sete r12b
9:  mov rax, r12
    LEAVE

# void _dw_raw_delete(wt, row) — every index entry, then the table entry
#   rbx wt, r12 row, r13 TB, r14 i (x24), r15 wix (x25); [rsp] IX (x26);
#   the seek results (x22, x23) stay in rdx, rcx (bt_ok keeps them)
FN _dw_raw_delete
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, qword ptr [rbx + WT_TB]
    xor r14d, r14d
1:  cmp r14, qword ptr [rbx + WT_NIX]
    jae 5f
    imul r15, r14, WX_SIZE
    add r15, qword ptr [rbx + WT_IXS]
    inc r14
    mov rdi, rbx
    mov rsi, r15
    mov rdx, r12
    call wix_applies
    test rax, rax
    jz 1b
    mov rdi, rbx
    mov rsi, r15
    mov rdx, r12
    call _dw_ixkey
    mov rax, qword ptr [r15 + WX_IX]
    mov qword ptr [rsp], rax
    mov rdi, qword ptr [rbx + WT_ICUR]
    PAGER rsi
    mov rdx, qword ptr [rax + IX_ROOT]
    mov ecx, BT_INDEX
    call _bt_cursor_init
    mov rax, qword ptr [rsp]
    mov rdi, qword ptr [rbx + WT_ICUR]
    mov rsi, qword ptr [r15 + WX_KEY]
    mov rdx, qword ptr [rax + IX_NFIELD]
    mov rcx, qword ptr [rax + IX_KI]
    call _bt_seek_index
    BTOK
    test rdx, rdx                   # not there (should not happen)
    jnz 1b
    test rcx, rcx
    jz 1b
    mov rax, qword ptr [rsp]
    mov rdi, qword ptr [rbx + WT_ICUR]
    mov rsi, qword ptr [rax + IX_KI]
    call _bt_delete
    BTOK
    jmp 1b
5:  mov rdi, qword ptr [rbx + WT_CUR]
    PAGER rsi
    mov rdx, qword ptr [r13 + TB_ROOT]
    test qword ptr [r13 + TB_FLAGS], TBF_WITHOUT_ROWID
    jnz 6f
    mov ecx, BT_TABLE
    call _bt_cursor_init
    imul rax, qword ptr [rbx + WT_NCOL], SLOT_SIZE
    mov rdi, qword ptr [rbx + WT_CUR]
    mov rsi, qword ptr [r12 + rax + 8]
    call _bt_seek_rowid
    BTOK
    test rdx, rdx
    jnz 9f
    test rcx, rcx
    jz 9f
    mov rdi, qword ptr [rbx + WT_CUR]
    xor esi, esi
    call _bt_delete
    BTOK
    jmp 9f
6:  mov ecx, BT_INDEX               # WITHOUT ROWID: by primary key
    call _bt_cursor_init
    mov rdi, rbx
    mov rsi, r12
    call pk_key
    mov rsi, rax
    mov r9, qword ptr [r13 + TB_PK]
    mov rdi, qword ptr [rbx + WT_CUR]
    mov rdx, qword ptr [r13 + TB_NPK]
    mov rcx, qword ptr [r9 + IX_KI]
    call _bt_seek_index
    BTOK
    test rdx, rdx
    jnz 9f
    test rcx, rcx
    jz 9f
    mov r9, qword ptr [r13 + TB_PK]
    mov rdi, qword ptr [rbx + WT_CUR]
    mov rsi, qword ptr [r9 + IX_KI]
    call _bt_delete
    BTOK
9:  LEAVE

# slots* pk_key(wt, row) — WITHOUT ROWID: the primary-key values in key
# order (WT_TMP)
#   rbx wt, r12 row, r13 TB, r14 PK (x22), r15 TMP (x23);
#   [rsp] i (x24), [rsp + 8] column (x25)
pk_key:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, qword ptr [rbx + WT_TB]
    mov r14, qword ptr [r13 + TB_PK]
    mov r15, qword ptr [rbx + WT_TMP]
    mov qword ptr [rsp], 0
1:  mov rax, qword ptr [rsp]
    cmp rax, qword ptr [r13 + TB_NPK]
    jae 9f
    mov r9, qword ptr [r14 + IX_COLS]
    mov rdx, qword ptr [r9 + rax*8]
    mov qword ptr [rsp + 8], rdx
    mov rsi, r13
    call col_aff
    mov rsi, rax
    imul rdi, qword ptr [rsp + 8], SLOT_SIZE
    add rdi, r12
    call store_val
    imul r8, qword ptr [rsp], SLOT_SIZE
    add r8, r15
    STSLOT r8
    inc qword ptr [rsp]
    jmp 1b
9:  mov rax, r15
    LEAVE

# --------------------------------------------------------------------------
#  reading a stored row back
# --------------------------------------------------------------------------

# bool _dw_load(wt, key_row, out) — the stored row with key_row's identity
# (its rowid; WITHOUT ROWID: its primary key) into out (ncol + 1 slots)
#   rbx wt, r12 key_row, r13 out, r14 TB (x22); the seek results (x23,
#   x24) stay in rdx, rcx (bt_ok keeps them)
FN _dw_load
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, qword ptr [rbx + WT_TB]
    mov rdi, qword ptr [rbx + WT_CUR]
    PAGER rsi
    mov rdx, qword ptr [r14 + TB_ROOT]
    test qword ptr [r14 + TB_FLAGS], TBF_WITHOUT_ROWID
    jnz 5f
    mov ecx, BT_TABLE
    call _bt_cursor_init
    imul rax, qword ptr [rbx + WT_NCOL], SLOT_SIZE
    add rax, r12
    cmp qword ptr [rax], V_INT
    jne 90f
    mov rdi, qword ptr [rbx + WT_CUR]
    mov rsi, qword ptr [rax + 8]
    call _bt_seek_rowid
    BTOK
    test rdx, rdx
    jnz 90f
    test rcx, rcx
    jz 90f
    jmp 10f
5:  mov ecx, BT_INDEX
    call _bt_cursor_init
    mov rdi, rbx
    mov rsi, r12
    call pk_key
    mov rsi, rax
    mov r9, qword ptr [r14 + TB_PK]
    mov rdi, qword ptr [rbx + WT_CUR]
    mov rdx, qword ptr [r14 + TB_NPK]
    mov rcx, qword ptr [r9 + IX_KI]
    call _bt_seek_index
    BTOK
    test rdx, rdx
    jnz 90f
    test rcx, rcx
    jz 90f
10: mov rdi, rbx
    mov rsi, r13
    call _dw_cur_row
    mov eax, 1
    LEAVE
90: xor eax, eax
    LEAVE

# void _dw_cur_row(wt, out) — decode the table cursor's entry (copied)
#   rbx wt, r12 out, r13 TB, r14 fields present (x22), r15 TMP (x23);
#   [rsp] rowid (x25), [rsp + 8] col (x26), [rsp + 16] its slot (x27);
#   TB_RECPOS (x24) reloaded
FN _dw_cur_row
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, qword ptr [rbx + WT_TB]
    mov rdi, qword ptr [rbx + WT_CUR]
    call _bt_payload
    mov r14, rax
    mov r15, rdx
    mov rdi, rcx
    call bt_ok
    mov rdi, r14
    mov rsi, r15
    mov rdx, qword ptr [rbx + WT_TMP]
    mov rcx, qword ptr [r13 + TB_NCOL]
    inc rcx
    mov r8d, 1
    call _rec_decode
    mov r14, rax                    # fields present
    mov rdi, rdx
    call bt_ok
    mov r15, qword ptr [rbx + WT_TMP]
    mov rax, qword ptr [rbx + WT_CUR]
    mov rax, qword ptr [rax + CUR_ROWID]
    test qword ptr [r13 + TB_FLAGS], TBF_WITHOUT_ROWID
    jz 1f
    xor eax, eax
1:  mov qword ptr [rsp], rax
    mov qword ptr [rsp + 8], 0
2:  mov rax, qword ptr [rsp + 8]
    cmp rax, qword ptr [r13 + TB_NCOL]
    jae 6f
    imul rcx, rax, SLOT_SIZE
    add rcx, r12
    mov qword ptr [rsp + 16], rcx
    cmp qword ptr [r13 + TB_IPK], rax
    jne 3f
    mov qword ptr [rcx], V_INT
    mov rdx, qword ptr [rsp]
    mov qword ptr [rcx + 8], rdx
    mov qword ptr [rcx + 16], 0
    jmp 5f
3:  mov r9, qword ptr [r13 + TB_RECPOS]
    mov r9, qword ptr [r9 + rax*8]
    test r9, r9                     # virtual: computed below
    js 4f
    cmp r9, r14
    jae 31f
    imul r9, r9, SLOT_SIZE
    add r9, r15
    SCOPY rcx, r9
    cmp qword ptr [rcx], V_INT      # a REAL column's integer: REAL
    jne 5f
    mov rsi, r13
    mov rdx, rax
    call col_aff
    cmp rax, AFF_REAL
    jne 5f
    mov rcx, qword ptr [rsp + 16]
    cvtsi2sd xmm0, qword ptr [rcx + 8]
    mov qword ptr [rcx], V_FLOAT
    movsd qword ptr [rcx + 8], xmm0
    jmp 5f
31: mov r9, qword ptr [rbx + WT_DFLT]   # added later: the DEFAULT
    mov rdi, qword ptr [r9 + rax*8]
    ZSLOT rcx
    test rdi, rdi
    jz 5f
    call _sql_eval
    mov r8, qword ptr [rsp + 16]
    STSLOT r8
    jmp 5f
4:  ZSLOT rcx
5:  inc qword ptr [rsp + 8]
    jmp 2b
6:  imul rcx, rax, SLOT_SIZE        # rax = ncol
    add rcx, r12
    ZSLOT rcx
    test qword ptr [r13 + TB_FLAGS], TBF_WITHOUT_ROWID
    jnz 7f
    mov qword ptr [rcx], V_INT
    mov rdx, qword ptr [rsp]
    mov qword ptr [rcx + 8], rdx
7:  mov rdi, rbx
    mov rsi, r12
    mov edx, 1                      # virtual columns only
    call _dw_gen
    LEAVE

# --------------------------------------------------------------------------
#  per-row preparation: affinity, generated columns, NOT NULL, CHECK
# --------------------------------------------------------------------------

# void _dw_affinity(wt, row) — column affinities (STRICT: type checks)
#   rbx wt, r12 row, r13 TB, r14 col (x22), r15 slot (x23); x24 → rax
FN _dw_affinity
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, qword ptr [rbx + WT_TB]
    xor r14d, r14d
1:  cmp r14, qword ptr [r13 + TB_NCOL]
    jae 9f
    cmp qword ptr [r13 + TB_IPK], r14
    je 8f
    imul r15, r14, SLOT_SIZE
    add r15, r12
    mov rdi, r13
    mov rsi, r14
    call col_at
    test qword ptr [r13 + TB_FLAGS], TBF_STRICT
    jnz 5f
    mov rcx, qword ptr [rax + CO_AFF]
    mov rdi, qword ptr [r15]
    mov rsi, qword ptr [r15 + 8]
    mov rdx, qword ptr [r15 + 16]
    call _dw_aff
    STSLOT r15
    jmp 8f
5:  mov rdi, rbx                    # STRICT
    mov rsi, r14
    mov rdx, r15
    call strict_val
8:  inc r14
    jmp 1b
9:  LEAVE

# void strict_val(wt, col, slot*) — STRICT tables: INT/INTEGER, REAL, TEXT,
# BLOB, ANY; a value that cannot be stored as the type fails
#   rbx wt, r12 col, r13 slot, r14 TB, r15 CO; [rsp] type name (x24)
strict_val:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, qword ptr [rbx + WT_TB]
    mov rdi, r14
    mov rsi, r12
    call col_at
    mov r15, rax
    cmp qword ptr [r13], 0
    je 9f                           # NULL: NOT NULL decides
    mov rdi, qword ptr [r15 + CO_TYPE]
    mov rsi, qword ptr [r15 + CO_TYPE + 8]
    LA rdx, l_t_any
    call _sqlw_name_eq_cstr
    test rax, rax
    jnz 9f                          # ANY: numeric text stays text
1:  mov rdi, qword ptr [r13]
    mov rsi, qword ptr [r13 + 8]
    mov rdx, qword ptr [r13 + 16]
    mov rcx, qword ptr [r15 + CO_AFF]
    call _dw_aff
    STSLOT r13
    mov rcx, qword ptr [r15 + CO_AFF]
    cmp rcx, AFF_INTEGER
    jne 2f
    cmp rax, V_INT
    je 9f
    jmp 80f
2:  cmp rcx, AFF_REAL
    jne 3f
    cmp rax, V_FLOAT
    je 9f
    jmp 80f
3:  cmp rcx, AFF_TEXT
    jne 4f
    cmp rax, V_STR
    je 9f
    jmp 80f
4:  cmp rax, V_BLOB                 # BLOB
    je 9f
80: # cannot store <TYPE> value in <COLTYPE> column t.c
    mov r9, qword ptr [r13]
    LA rax, l_t_int
    cmp r9, V_INT
    je 81f
    LA rax, l_t_real
    cmp r9, V_FLOAT
    je 81f
    LA rax, l_t_text
    cmp r9, V_STR
    je 81f
    LA rax, l_t_blob
81: mov qword ptr [rsp], rax
    mov rdi, rax
    call _str_len
    mov rdx, rax
    mov rsi, qword ptr [rsp]
    LA rdi, l_strict1
    LA rcx, l_strict2
    call _sql_msg
    mov rdi, rax
    mov rsi, qword ptr [r15 + CO_TYPE]
    mov rdx, qword ptr [r15 + CO_TYPE + 8]
    call upper_slice
    LA rcx, l_strict3
    call _sql_msg
    mov rdi, rax
    mov rsi, r14
    mov rdx, r12
    call cat_col
    mov rsi, rax
    mov eax, OE_ABORT
    STQ rax, SQT_DW_OE, rdi
    mov edi, SQ_CONSTRAINT
    call _sql_throw_code
9:  LEAVE

# (prefix, ptr, len) upper_slice(prefix, ptr, len) — an upper-case copy of
# the slice (prefix passed through). x86: the results are returned in rdi,
# rsi, rdx — the next _sql_msg's first arguments.
#   rbx prefix, r12 ptr, r13 len
upper_slice:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    lea rdi, [r13 + 1]
    call _sql_alloc
    xor ecx, ecx
1:  cmp rcx, r13
    jae 2f
    movzx edx, byte ptr [r12 + rcx]
    lea esi, [rdx - 'a']
    cmp esi, 25
    ja 11f
    sub edx, 32
11: mov byte ptr [rax + rcx], dl
    inc rcx
    jmp 1b
2:  mov rdi, rbx
    mov rsi, rax
    mov rdx, r13
    LEAVE

# void _dw_gen(wt, row, virtual_only) — generated columns, with affinity
#   rbx wt, r12 row, r13 TB, r14 col (x22), r15 virtual_only (x23);
#   [rsp] pass (x24), [rsp + 8..24] the value (x25..x27)
FN _dw_gen
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r15, rdx
    mov r13, qword ptr [rbx + WT_TB]
    call set_row                    # (rdi, rsi: wt, row)
    mov qword ptr [rsp], 0          # two passes (one may read another)
0:  xor r14d, r14d
1:  cmp r14, qword ptr [r13 + TB_NCOL]
    jae 8f
    mov r9, qword ptr [rbx + WT_GEN]
    mov rax, qword ptr [r9 + r14*8]
    test rax, rax
    jz 7f
    test r15, r15
    jz 2f
    mov qword ptr [rsp + 8], rax
    mov rdi, r13
    mov rsi, r14
    call col_at
    test qword ptr [rax + CO_FLAGS], COF_STORED
    jnz 7f
    mov rax, qword ptr [rsp + 8]
2:  mov rdi, rax
    call _sql_eval
    mov qword ptr [rsp + 8], rax
    mov qword ptr [rsp + 16], rdx
    mov qword ptr [rsp + 24], rcx
    mov rdi, r13
    mov rsi, r14
    call col_at
    mov rcx, qword ptr [rax + CO_AFF]
    mov rdi, qword ptr [rsp + 8]
    mov rsi, qword ptr [rsp + 16]
    mov rdx, qword ptr [rsp + 24]
    call _dw_aff
    imul r8, r14, SLOT_SIZE
    add r8, r12
    STSLOT r8
    mov rdi, r8
    call _sql_persist
7:  inc r14
    jmp 1b
8:  inc qword ptr [rsp]
    cmp qword ptr [rsp], 2
    jb 0b
    LEAVE

# (t,a,b) _dw_default(wt, col) — the column's DEFAULT (NULL without one)
FN _dw_default
    sub rsp, 8
    mov rax, qword ptr [rdi + WT_DFLT]
    mov rdi, qword ptr [rax + rsi*8]
    test rdi, rdi
    jz 8f
    call _sql_eval
    add rsp, 8
    ret
8:  mov eax, V_NULL
    xor edx, edx
    xor ecx, ecx
    add rsp, 8
    ret

# int _dw_notnull(wt, row, oe) — 0 ok, 1 skip the row (IGNORE); throws
#   rbx wt, r12 row, r13 TB, r14 col (x22), r15 oe (x23);
#   [rsp] CO (x24), [rsp + 8] slot (x25), [rsp + 16] conflict mode (x26)
FN _dw_notnull
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r15, rdx
    mov r13, qword ptr [rbx + WT_TB]
    xor r14d, r14d
1:  cmp r14, qword ptr [r13 + TB_NCOL]
    jae 8f
    mov rdi, r13
    mov rsi, r14
    call col_at
    mov qword ptr [rsp], rax
    test qword ptr [rax + CO_FLAGS], COF_NOTNULL
    jz 7f
    cmp qword ptr [r13 + TB_IPK], r14
    je 7f
    imul rcx, r14, SLOT_SIZE
    add rcx, r12
    mov qword ptr [rsp + 8], rcx
    cmp qword ptr [rcx], 0
    jne 7f
    mov rdx, r15                    # the conflict mode
    test rdx, rdx
    jnz 2f
    mov rdx, qword ptr [rax + CO_NNOE]
    test rdx, rdx
    jnz 2f
    mov edx, OE_ABORT
2:  mov qword ptr [rsp + 16], rdx
    cmp rdx, OE_IGNORE
    je 90f
    cmp rdx, OE_REPLACE
    jne 3f
    mov r9, qword ptr [rbx + WT_DFLT]   # REPLACE: the default, when there is one
    cmp qword ptr [r9 + r14*8], 0
    je 21f
    mov rdi, rbx
    mov rsi, r14
    call _dw_default
    TAB_ARGS
    mov rax, qword ptr [rsp]
    mov rcx, qword ptr [rax + CO_AFF]
    call _dw_aff
    mov r8, qword ptr [rsp + 8]
    STSLOT r8
    test rax, rax
    jnz 7f
21: mov qword ptr [rsp + 16], OE_ABORT
3:  LA rdi, l_notnull
    mov rsi, r13
    mov rdx, r14
    call cat_col
    mov rsi, rax
    mov rdi, qword ptr [rsp + 16]
    call _dw_constraint
7:  inc r14
    jmp 1b
8:  xor eax, eax
    LEAVE
90: mov eax, 1
    LEAVE

# int _dw_checks(wt, row, oe) — 0 ok, 1 skip (IGNORE); throws
#   rbx wt, r12 row, r13 TB, r14 i (x22), r15 oe (x23);
#   [rsp] TB_CHECKS (x24), [rsp + 8] conflict mode (x26)
FN _dw_checks
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r15, rdx
    mov r13, qword ptr [rbx + WT_TB]
    mov rax, qword ptr [r13 + TB_CHECKS]
    mov qword ptr [rsp], rax
    test rax, rax
    jz 8f
    call set_row                    # (rdi, rsi: wt, row)
    xor r14d, r14d
1:  mov rax, qword ptr [rsp]
    cmp r14, qword ptr [rax + L_N]
    jae 8f
    mov r9, qword ptr [rbx + WT_CHECKS]
    mov rdi, qword ptr [r9 + r14*8]
    call _sql_truth
    test rax, rax
    jnz 7f                          # true or NULL: passes
    cmp r15, OE_IGNORE
    je 90f
    mov rdx, r15
    cmp rdx, OE_REPLACE
    je 2f
    test rdx, rdx
    jnz 3f
2:  mov edx, OE_ABORT
3:  mov qword ptr [rsp + 8], rdx
    mov rax, qword ptr [rsp]
    mov r9, qword ptr [rax + L_DATA]
    mov r9, qword ptr [r9 + r14*8]
    mov rsi, qword ptr [r9 + CK_NAME]
    mov rdx, qword ptr [r9 + CK_NAME + 8]
    test rsi, rsi
    jnz 4f
    mov rsi, qword ptr [r9 + CK_SPAN]
    mov rdx, qword ptr [r9 + CK_SPAN + 8]
4:  LA rdi, l_check
    call cat
    mov rsi, rax
    mov rdi, qword ptr [rsp + 8]
    call _dw_constraint
7:  inc r14
    jmp 1b
8:  xor eax, eax
    LEAVE
90: mov eax, 1
    LEAVE

# --------------------------------------------------------------------------
#  uniqueness
# --------------------------------------------------------------------------

# (found) _dw_rowid_taken(wt, rowid) — a row with this rowid exists
#   rbx wt, r12 rowid, r13 TB; the seek results stay in rdx, rcx
FN _dw_rowid_taken
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, qword ptr [rbx + WT_TB]
    mov rdi, qword ptr [rbx + WT_CUR]
    PAGER rsi
    mov rdx, qword ptr [r13 + TB_ROOT]
    mov ecx, BT_TABLE
    call _bt_cursor_init
    mov rdi, qword ptr [rbx + WT_CUR]
    mov rsi, r12
    call _bt_seek_rowid
    BTOK
    xor eax, eax
    test rdx, rdx
    jnz 9f
    mov rax, rcx
9:  LEAVE

# bool _dw_ix_conflict(wt, wix, row, self_row, out) — another row holds the
# key of a UNIQUE index (WX_IX); out (ncol + 1 slots) = that row's identity
# (rowid / primary key). self_row: the row being changed (UPDATE) | 0
#   rbx wt, r12 wix, r13 row, r14 IX (x22), r15 key (x23);
#   [rsp] self_row, [rsp + 8] out, [rsp + 16] payload (x24),
#   [rsp + 24] its length (x25), [rsp + 32] identity row (x26);
#   TB (x27) reloaded
FN _dw_ix_conflict
    ENTER 48
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov qword ptr [rsp], rcx
    mov qword ptr [rsp + 8], r8
    mov r14, qword ptr [r12 + WX_IX]
    call wix_applies                # (rdi, rsi, rdx: wt, wix, row)
    test rax, rax
    jz 80f
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call _dw_ixkey
    mov r15, rax                    # key slots
    xor ecx, ecx                    # a NULL in the key: never a conflict
1:  cmp rcx, qword ptr [r14 + IX_NKEY]
    jae 2f
    imul rax, rcx, SLOT_SIZE
    cmp qword ptr [r15 + rax], 0
    je 80f
    inc rcx
    jmp 1b
2:  mov rdi, qword ptr [rbx + WT_ICUR]
    PAGER rsi
    mov rdx, qword ptr [r14 + IX_ROOT]
    mov ecx, BT_INDEX
    call _bt_cursor_init
    mov rdi, qword ptr [rbx + WT_ICUR]
    mov rsi, r15
    mov rdx, qword ptr [r14 + IX_NKEY]
    mov rcx, qword ptr [r14 + IX_KI]
    call _bt_seek_index
    BTOK
    test rdx, rdx
    jnz 80f
    test rcx, rcx
    jz 80f
3:  # an entry with the same key: whose?
    mov rdi, qword ptr [rbx + WT_ICUR]
    call _bt_payload
    mov qword ptr [rsp + 16], rax
    mov qword ptr [rsp + 24], rdx
    mov rdi, rcx
    call bt_ok
    mov rdi, qword ptr [rsp + 16]   # still the same key?
    mov rsi, qword ptr [rsp + 24]
    mov rdx, r15
    mov rcx, qword ptr [r14 + IX_NKEY]
    mov r8, qword ptr [r14 + IX_KI]
    call _rec_compare
    mov qword ptr [rsp + 32], rax
    mov rdi, rdx
    call bt_ok
    cmp qword ptr [rsp + 32], 0
    jne 80f
    mov rdi, qword ptr [rsp + 16]
    mov rsi, qword ptr [rsp + 24]
    mov rdx, qword ptr [r12 + WX_TMP]
    mov rcx, qword ptr [r14 + IX_NFIELD]
    mov r8d, 1
    call _rec_decode
    mov rdi, rdx
    call bt_ok
    # the identity: rowid (last field) or the pk columns
    mov rdi, qword ptr [rbx + WT_NCOL]
    inc rdi
    call _dw_row
    mov qword ptr [rsp + 32], rax
    mov r9, qword ptr [rbx + WT_TB]
    test qword ptr [r9 + TB_FLAGS], TBF_WITHOUT_ROWID
    jnz 5f
    mov rax, qword ptr [r14 + IX_NFIELD]
    dec rax
    imul rax, rax, SLOT_SIZE
    add rax, qword ptr [r12 + WX_TMP]
    imul rdx, qword ptr [rbx + WT_NCOL], SLOT_SIZE
    add rdx, qword ptr [rsp + 32]
    SCOPY rdx, rax
    mov rax, qword ptr [rsp]        # self?
    test rax, rax
    jz 70f
    imul rcx, qword ptr [rbx + WT_NCOL], SLOT_SIZE
    mov rax, qword ptr [rax + rcx + 8]
    cmp rax, qword ptr [rdx + 8]
    jne 70f
    jmp 60f
5:  xor ecx, ecx                    # WITHOUT ROWID: fields → pk columns
51: cmp rcx, qword ptr [r14 + IX_NFIELD]
    jae 52f
    mov r9, qword ptr [r14 + IX_COLS]
    mov r9, qword ptr [r9 + rcx*8]
    test r9, r9
    js 511f
    imul rax, rcx, SLOT_SIZE
    add rax, qword ptr [r12 + WX_TMP]
    imul rdx, r9, SLOT_SIZE
    add rdx, qword ptr [rsp + 32]
    SCOPY rdx, rax
511: inc rcx
    jmp 51b
52: mov rdx, qword ptr [rsp]
    test rdx, rdx
    jz 70f
    mov rdi, rbx
    mov rsi, qword ptr [rsp + 32]
    call same_pk
    test rax, rax
    jz 70f
60: # our own entry: the next one may hold the key too (non-unique prefix)
    mov rdi, qword ptr [rbx + WT_ICUR]
    call _bt_next
    BTOK                            # (rdx = eof survives)
    test rdx, rdx
    jnz 80f
    jmp 3b
70: mov rdi, qword ptr [rsp + 8]    # out
    test rdi, rdi
    jz 71f
    mov rsi, qword ptr [rsp + 32]
    mov rdx, qword ptr [rbx + WT_NCOL]
    inc rdx
    call _dw_copy
71: mov eax, 1
    LEAVE
80: xor eax, eax
    LEAVE

# bool same_pk(wt, row1, row2) — WITHOUT ROWID: equal primary keys
#   rbx wt, r12 row1, r13 row2, r14 TB, r15 PK; [rsp] i (x24)
same_pk:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, qword ptr [rbx + WT_TB]
    mov r15, qword ptr [r14 + TB_PK]
    mov qword ptr [rsp], 0
1:  mov rcx, qword ptr [rsp]
    cmp rcx, qword ptr [r14 + TB_NPK]
    jae 8f
    mov r9, qword ptr [r15 + IX_COLS]
    mov rax, qword ptr [r9 + rcx*8]
    mov r9, qword ptr [r15 + IX_COLLS]
    mov rdx, qword ptr [r9 + rcx*8]
    imul rax, rax, SLOT_SIZE
    lea rdi, [r12 + rax]
    lea rsi, [r13 + rax]
    call _sql_cmp
    test rax, rax
    jnz 9f
    inc qword ptr [rsp]
    jmp 1b
8:  mov eax, 1
    LEAVE
9:  xor eax, eax
    LEAVE

# cstr unique_msg(wt, ix | 0) — "t.a, t.b" (the rowid: the alias or rowid);
# an expression index: "index 'name'"
#   rbx wt, r12 ix, r13 TB, r14 i, r15 message
    .globl _dw_unique_msg
    .p2align 4
_dw_unique_msg:
unique_msg:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, qword ptr [rbx + WT_TB]
    test r12, r12
    jnz 1f
    mov r14, qword ptr [r13 + TB_IPK]   # the rowid
    test r14, r14
    js 7f
    LA rdi, l_unique
    mov rsi, r13
    mov rdx, r14
    call cat_col
    LEAVE
7:  LA rdi, l_unique
    mov rsi, qword ptr [r13 + TB_NAME]
    mov rdx, qword ptr [r13 + TB_NAME + 8]
    LA rcx, l_dot
    call _sql_msg
    mov rdi, rax
    LA rsi, l_rowid
    mov edx, 5
    call cat
    LEAVE
1:  xor r14d, r14d                  # an expression: the index name
2:  cmp r14, qword ptr [r12 + IX_NKEY]
    jae 3f
    mov r9, qword ptr [r12 + IX_COLS]
    mov r9, qword ptr [r9 + r14*8]
    test r9, r9
    js 6f
    inc r14
    jmp 2b
3:  LA r15, l_unique
    xor r14d, r14d
4:  cmp r14, qword ptr [r12 + IX_NKEY]
    jae 5f
    mov r9, qword ptr [r12 + IX_COLS]
    mov rdx, qword ptr [r9 + r14*8]
    mov rdi, r15
    mov rsi, r13
    call cat_col
    mov r15, rax
    inc r14
    cmp r14, qword ptr [r12 + IX_NKEY]
    jae 5f
    mov rdi, r15
    LA rsi, l_comma
    mov edx, 2
    call cat
    mov r15, rax
    jmp 4b
5:  mov rax, r15
    LEAVE
6:  LA rdi, l_unique
    LA rsi, l_index1
    mov edx, 7
    call cat
    mov rdi, rax
    mov rsi, qword ptr [r12 + IX_NAME]
    mov rdx, qword ptr [r12 + IX_NAME + 8]
    LA rcx, l_index2
    call _sql_msg
    LEAVE

# --------------------------------------------------------------------------
#  INSERT one row
# --------------------------------------------------------------------------

# UP* up_for(ups, ix | -1 rowid) — leaf: the upsert clause for a conflict
# on ix (a clause without a target matches any), 0 when none
up_for:
    test rdi, rdi
    jz 8f
    xor ecx, ecx
1:  cmp rcx, qword ptr [rdi + L_N]
    jae 8f
    mov r9, qword ptr [rdi + L_DATA]
    mov rax, qword ptr [r9 + rcx*8]
    inc rcx
    cmp qword ptr [rax + UP_TARGET], 0
    je 7f
    cmp qword ptr [rax + UP_IX], rsi
    jne 1b
7:  ret
8:  xor eax, eax
    ret

# Frame of _dw_insert_row (ENTER locals)
.equ IR_OE, 0
.equ IR_UPS, 8
.equ IR_OTHER, 16                   # conflicting row's identity
.equ IR_AUTO, 24                    # the rowid was allocated here
.equ IR_X24, 32                     # conflict mode (x24)
.equ IR_X25, 40                     # row / WIX (x25)
.equ IR_FRAME, 48

# int _dw_insert_row(wt, row, oe, ups) — 0 written, 1 skipped, 2 upserted
#   rbx wt, r12 row, r13 TB, r14 index (x26), r15 the rowid slot (x23);
#   x22 (ncol) only feeds x23
FN _dw_insert_row
    ENTER IR_FRAME
    mov rbx, rdi
    mov r12, rsi
    mov qword ptr [rsp + IR_OE], rdx
    mov qword ptr [rsp + IR_UPS], rcx
    mov qword ptr [rsp + IR_AUTO], 0
    mov r13, qword ptr [rbx + WT_TB]
    imul r15, qword ptr [rbx + WT_NCOL], SLOT_SIZE
    add r15, r12                    # the rowid slot
    # BEFORE INSERT triggers see NEW (the rowid -1 when not given)
    mov rdi, rbx
    mov esi, K_BEFORE
    mov edx, K_INSERT
    xor ecx, ecx
    mov r8, r12
    call _dw_fire
    test rax, rax
    jnz 90f
    # the rowid / INTEGER PRIMARY KEY
    test qword ptr [r13 + TB_FLAGS], TBF_WITHOUT_ROWID
    jnz 10f
    cmp qword ptr [r15], 0
    je 5f
    mov rdi, qword ptr [r15]
    mov rsi, qword ptr [r15 + 8]
    mov rdx, qword ptr [r15 + 16]
    call must_int
    test rax, rax
    jz 95f
    mov qword ptr [r15], V_INT
    mov qword ptr [r15 + 8], rdx
    mov qword ptr [r15 + 16], 0
    jmp 6f
5:  # a new rowid
    mov rdi, rbx
    call _dw_new_rowid
    mov qword ptr [r15], V_INT
    mov qword ptr [r15 + 8], rax
    mov qword ptr [r15 + 16], 0
    mov qword ptr [rsp + IR_AUTO], 1
6:  mov rax, qword ptr [r13 + TB_IPK]
    test rax, rax
    js 10f
    imul rax, rax, SLOT_SIZE
    add rax, r12
    SCOPY rax, r15
10: mov rdi, rbx
    mov rsi, r12
    call _dw_affinity
    mov rdi, rbx
    mov rsi, r12
    xor edx, edx
    call _dw_gen
    mov rdi, rbx
    mov rsi, r12
    mov rdx, qword ptr [rsp + IR_OE]
    call _dw_notnull
    test rax, rax
    jnz 90f
    mov rdi, rbx
    mov rsi, r12
    mov rdx, qword ptr [rsp + IR_OE]
    call _dw_checks
    test rax, rax
    jnz 90f
    # a DO NOTHING without a target: every uniqueness conflict is IGNORE
    mov r9, qword ptr [rsp + IR_UPS]
    test r9, r9
    jz 11f
    cmp qword ptr [r9 + L_N], 1
    jne 11f
    mov r9, qword ptr [r9 + L_DATA]
    mov r9, qword ptr [r9]
    cmp qword ptr [r9 + UP_TARGET], 0
    jne 11f
    cmp qword ptr [r9 + UP_SET], 0
    jne 11f
    mov qword ptr [rsp + IR_OE], OE_IGNORE
    mov qword ptr [rsp + IR_UPS], 0
11: # the rowid's uniqueness
    test qword ptr [r13 + TB_FLAGS], TBF_WITHOUT_ROWID
    jnz 20f
    cmp qword ptr [rsp + IR_AUTO], 0
    jne 20f
    mov rdi, rbx
    mov rsi, qword ptr [r15 + 8]
    call _dw_rowid_taken
    test rax, rax
    jz 20f
    mov rdi, qword ptr [rsp + IR_UPS]
    mov rsi, -1
    call up_for
    test rax, rax
    jz 12f
    mov rcx, rax
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r12                    # the identity: our rowid
    call do_upsert
    jmp 91f
12: mov rax, qword ptr [rsp + IR_OE]
    test rax, rax
    jnz 13f
    mov rax, qword ptr [r13 + TB_PKOE]
    test rax, rax
    jnz 13f
    mov eax, OE_ABORT
13: mov qword ptr [rsp + IR_X24], rax
    cmp rax, OE_IGNORE
    je 90f
    cmp rax, OE_REPLACE
    jne 14f
    mov rdi, qword ptr [rbx + WT_NCOL]  # REPLACE: delete the other row
    inc rdi
    call _dw_row
    mov qword ptr [rsp + IR_X25], rax
    mov rdi, rbx
    mov rsi, r12
    mov rdx, rax
    call _dw_load
    test rax, rax
    jz 20f
    mov rdi, rbx
    mov rsi, qword ptr [rsp + IR_X25]
    mov edx, 1
    call _dw_delete_row
    jmp 20f
14: mov rdi, rbx
    xor esi, esi
    call unique_msg
    mov rsi, rax
    mov rdi, qword ptr [rsp + IR_X24]
    call _dw_constraint
20: # WITHOUT ROWID: the primary key; then every UNIQUE index
    test qword ptr [r13 + TB_FLAGS], TBF_WITHOUT_ROWID
    jz 30f
    mov edi, WX_SIZE                # a WIX for the table's own key
    call _sql_alloc
    mov qword ptr [rsp + IR_X25], rax
    mov r9, qword ptr [r13 + TB_PK]
    mov qword ptr [rax + WX_IX], r9
    mov rdi, rbx
    mov rsi, rax
    call wix_setup
    mov rdi, rbx
    mov rsi, qword ptr [rsp + IR_X25]
    mov rdx, r12
    mov rcx, qword ptr [rsp + IR_OE]
    mov r8, qword ptr [rsp + IR_UPS]
    call ix_unique
    cmp rax, 1
    je 90f
    cmp rax, 2
    je 91f
30: xor r14d, r14d
31: cmp r14, qword ptr [rbx + WT_NIX]
    jae 40f
    imul rsi, r14, WX_SIZE
    add rsi, qword ptr [rbx + WT_IXS]
    inc r14
    mov r9, qword ptr [rsi + WX_IX]
    cmp qword ptr [r9 + IX_UNIQUE], 0
    je 31b
    mov rdi, rbx
    mov rdx, r12
    mov rcx, qword ptr [rsp + IR_OE]
    mov r8, qword ptr [rsp + IR_UPS]
    call ix_unique
    cmp rax, 1
    je 90f
    cmp rax, 2
    je 91f
    cmp rax, 3                      # REPLACE deleted a row: check again
    jne 31b
    dec r14
    jmp 31b
40: # foreign keys (child side), then the write
    mov rdi, rbx
    xor esi, esi
    mov rdx, r12
    call _dw_fk_row
    mov rdi, rbx
    mov rsi, r12
    call _dw_raw_insert
    SQLT r9
    inc qword ptr [r9 + SQT_DW_TCHG]
    SQLT r9
    cmp qword ptr [r9 + SQT_DW_DEPTH], 0
    jne 41f
    SQLT r9
    inc qword ptr [r9 + SQT_DW_NCHG]
41: LDQ r9, SQT_DB                  # last_insert_rowid
    test qword ptr [r13 + TB_FLAGS], TBF_WITHOUT_ROWID
    jnz 42f
    mov rax, qword ptr [r15 + 8]
    mov qword ptr [r9 + DB_LASTID], rax
    test qword ptr [r13 + TB_FLAGS], TBF_AUTOINC
    jz 42f
    mov rdi, rbx
    mov rsi, qword ptr [r15 + 8]
    call _dw_autoinc_note
42: mov rdi, rbx                    # parents of this row's key: children
    xor esi, esi                    # that were orphans are no longer
    mov rdx, r12
    call _dw_fk_parent
    mov rdi, rbx
    mov esi, K_AFTER
    mov edx, K_INSERT
    xor ecx, ecx
    mov r8, r12
    call _dw_fire
    mov rdi, rbx
    mov rsi, r12
    call _dw_returning
    xor eax, eax
    LEAVE
90: mov eax, 1
    LEAVE
91: LEAVE                           # rax from do_upsert: 1 skipped, 2 upserted
95: call mismatch

# int ix_unique(wt, wix, row, oe, ups) — 0 no conflict, 1 skip the row,
# 2 upserted, 3 REPLACE deleted the conflicting row
#   rbx wt, r12 wix, r13 row, r14 IX (x24), r15 other identity (x23);
#   [rsp] oe, [rsp + 8] ups, [rsp + 16] conflict mode (x25),
#   [rsp + 24] the stored row (x26)
ix_unique:
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov qword ptr [rsp], rcx
    mov qword ptr [rsp + 8], r8
    mov rdi, qword ptr [rbx + WT_NCOL]
    inc rdi
    call _dw_row
    mov r15, rax
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    xor ecx, ecx
    mov r8, r15
    call _dw_ix_conflict
    test rax, rax
    jz 80f
    mov r14, qword ptr [r12 + WX_IX]
    mov rdi, qword ptr [rsp + 8]
    mov rsi, r14
    call up_for
    test rax, rax
    jz 1f
    mov rcx, rax
    mov rdi, rbx
    mov rsi, r13
    mov rdx, r15
    call do_upsert
    cmp rax, 1
    je 81f
    mov eax, 2
    LEAVE
1:  mov rax, qword ptr [rsp]
    test rax, rax
    jnz 2f
    mov rax, qword ptr [r14 + IX_OE]
    test rax, rax
    jnz 2f
    mov eax, OE_ABORT
2:  mov qword ptr [rsp + 16], rax
    cmp rax, OE_IGNORE
    je 81f
    cmp rax, OE_REPLACE
    jne 3f
    mov rdi, qword ptr [rbx + WT_NCOL]
    inc rdi
    call _dw_row
    mov qword ptr [rsp + 24], rax
    mov rdi, rbx
    mov rsi, r15
    mov rdx, rax
    call _dw_load
    test rax, rax
    jz 80f
    mov rdi, rbx
    mov rsi, qword ptr [rsp + 24]
    mov edx, 1
    call _dw_delete_row
    mov eax, 3
    LEAVE
3:  mov rdi, rbx
    mov rsi, r14
    call unique_msg
    mov rsi, rax
    mov rdi, qword ptr [rsp + 16]
    call _dw_constraint
80: xor eax, eax
    LEAVE
81: mov eax, 1
    LEAVE

# int do_upsert(wt, new_row, other_identity, up) — 1 skipped, 2 updated
#   rbx wt, r12 new_row, r13 other, r14 up, r15 the existing row (x23);
#   [rsp] the new values (x25), [rsp + 8] saved _dw_setcols (x26);
#   x24 → r9 (no call in between)
do_upsert:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    cmp qword ptr [r14 + UP_SET], 0
    je 81f                          # DO NOTHING
    mov rdi, qword ptr [rbx + WT_NCOL]
    inc rdi
    call _dw_row
    mov r15, rax                    # the existing row
    mov rdi, rbx
    mov rsi, r13
    mov rdx, r15
    call _dw_load
    test rax, rax
    jz 81f
    mov r9, qword ptr [r14 + UP_SEL]    # its sources: target, excluded
    mov r9, qword ptr [r9 + SL_FROM]
    mov r9, qword ptr [r9 + L_DATA]
    mov rax, qword ptr [r9]
    mov qword ptr [rax + SR_ROW], r15
    mov rax, qword ptr [r9 + 8]
    mov qword ptr [rax + SR_ROW], r12
    mov rdi, qword ptr [r14 + UP_WHERE]
    test rdi, rdi
    jz 1f
    call _sql_truth
    cmp rax, 1
    jne 81f
1:  mov rdi, qword ptr [rbx + WT_NCOL]
    inc rdi
    call _dw_row
    mov qword ptr [rsp], rax        # the new values
    mov rdx, qword ptr [rbx + WT_NCOL]
    inc rdx
    mov rdi, rax
    mov rsi, r15
    call _dw_copy
    mov rdi, qword ptr [r14 + UP_SET]
    mov rsi, qword ptr [rsp]
    mov rdx, rbx
    call _dw_apply_set
    LDQ rax, SQT_DW_SETCOLS         # (UPDATE OF triggers see the SET list)
    mov qword ptr [rsp + 8], rax
    mov rax, qword ptr [r14 + UP_SET]
    STQ rax, SQT_DW_SETCOLS, rcx
    mov rdi, rbx
    mov rsi, r15
    mov rdx, qword ptr [rsp]
    xor ecx, ecx
    call _dw_update_row
    mov rcx, qword ptr [rsp + 8]
    STQ rcx, SQT_DW_SETCOLS, r11
    test rax, rax
    jnz 81f
    mov eax, 2
    LEAVE
81: mov eax, 1
    LEAVE

# void _dw_apply_set(set LIST, row, wt) — evaluate every SET expression
# (all of them first, against the current sources), then assign
#   rbx set, r12 row, r13 wt, r14 values, r15 i; x24 → rdx
FN _dw_apply_set
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, qword ptr [rbx + L_N]
    call _dw_row
    mov r14, rax
    xor r15d, r15d
1:  cmp r15, qword ptr [rbx + L_N]
    jae 2f
    mov r9, qword ptr [rbx + L_DATA]
    mov r9, qword ptr [r9 + r15*8]
    mov rdi, qword ptr [r9 + US_EXPR]
    call _sql_eval
    imul r8, r15, SLOT_SIZE
    add r8, r14
    STSLOT r8
    mov rdi, r8
    call _sql_persist
    inc r15
    jmp 1b
2:  xor r15d, r15d
3:  cmp r15, qword ptr [rbx + L_N]
    jae 9f
    mov r9, qword ptr [rbx + L_DATA]
    mov r9, qword ptr [r9 + r15*8]
    mov rdx, qword ptr [r9 + US_COL]
    imul rsi, r15, SLOT_SIZE
    add rsi, r14
    mov rdi, r13
    mov rcx, r12
    call _dw_set_col
    inc r15
    jmp 3b
9:  LEAVE

# void _dw_set_col(wt, slot*, col, row) — leaf (rax, rdx, rdi, r8..r11):
# row[col] = value; the rowid (col = ncol) and its alias are kept equal
FN _dw_set_col
    mov r8, qword ptr [rdi + WT_NCOL]
    mov r9, qword ptr [rdi + WT_TB]
    mov r9, qword ptr [r9 + TB_IPK]
    cmp rdx, -1
    jne 0f
    mov rdx, r8
0:  imul rax, rdx, SLOT_SIZE
    add rax, rcx
    mov r10, qword ptr [rsi]
    mov r11, qword ptr [rsi + 8]
    mov rdi, qword ptr [rsi + 16]
    mov qword ptr [rax], r10
    mov qword ptr [rax + 8], r11
    mov qword ptr [rax + 16], rdi
    cmp rdx, r8                     # the rowid → the alias too
    jne 1f
    test r9, r9
    js 9f
    imul rax, r9, SLOT_SIZE
    add rax, rcx
    mov qword ptr [rax], r10
    mov qword ptr [rax + 8], r11
    mov qword ptr [rax + 16], rdi
    ret
1:  cmp rdx, r9                     # the alias → the rowid too
    jne 9f
    imul rax, r8, SLOT_SIZE
    add rax, rcx
    mov qword ptr [rax], r10
    mov qword ptr [rax + 8], r11
    mov qword ptr [rax + 16], rdi
9:  ret

# rowid _dw_new_rowid(wt) — max + 1 (AUTOINCREMENT: also above the
# sqlite_sequence value)
#   rbx wt, r12 result / eof (x20), r13 TB (x21), r14 max (x22)
FN _dw_new_rowid
    ENTER
    mov rbx, rdi
    mov r13, qword ptr [rbx + WT_TB]
    mov rdi, qword ptr [rbx + WT_CUR]
    PAGER rsi
    mov rdx, qword ptr [r13 + TB_ROOT]
    mov ecx, BT_TABLE
    call _bt_cursor_init
    test qword ptr [r13 + TB_FLAGS], TBF_AUTOINC
    jnz 5f
    mov rdi, qword ptr [rbx + WT_CUR]
    call _bt_new_rowid
    mov r12, rax
    mov rdi, rdx
    call bt_ok
    mov rax, r12
    LEAVE
5:  mov rdi, qword ptr [rbx + WT_CUR]   # AUTOINCREMENT: max(largest, seq) + 1
    call _bt_last
    mov r12, rdx
    BTOK
    xor r14d, r14d
    test r12, r12
    jnz 6f
    mov r9, qword ptr [rbx + WT_CUR]
    mov r14, qword ptr [r9 + CUR_ROWID]
6:  mov rdi, rbx
    call _dw_autoinc_get
    cmp rax, r14
    cmovg r14, rax
    mov r9, 0x7fffffffffffffff
    cmp r14, r9
    je 9f
    lea rax, [r14 + 1]
    mov qword ptr [rbx + WT_SEQ], rax   # the register moves on (even when the
    LEAVE                               # row is not inserted after all)
9:  mov eax, OE_ABORT
    STQ rax, SQT_DW_OE, rsi
    mov edi, SQ_FULL
    LA rsi, l_full
    call _sql_throw_code

# --------------------------------------------------------------------------
#  UPDATE one row
# --------------------------------------------------------------------------

# int _dw_update_row(wt, old, new, oe) — 0 written, 1 skipped
#   rbx wt, r12 old, r13 new, r14 TB (x22), r15 new rowid slot (x23);
#   [rsp] oe, [rsp + 8] old rowid slot (x24), [rsp + 16] conflict mode /
#   WIX (x25), [rsp + 24] row / index (x26)
FN _dw_update_row
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov qword ptr [rsp], rcx
    mov r14, qword ptr [rbx + WT_TB]
    imul rax, qword ptr [rbx + WT_NCOL], SLOT_SIZE
    lea r15, [r13 + rax]            # new rowid slot
    add rax, r12
    mov qword ptr [rsp + 8], rax    # old rowid slot
    mov rdi, rbx
    mov esi, K_BEFORE
    mov edx, K_UPDATE
    mov rcx, r12
    mov r8, r13
    call _dw_fire
    test rax, rax
    jnz 90f
    test qword ptr [r14 + TB_FLAGS], TBF_WITHOUT_ROWID
    jnz 10f
    mov rdi, qword ptr [r15]        # the rowid must be an integer
    mov rsi, qword ptr [r15 + 8]
    mov rdx, qword ptr [r15 + 16]
    test rdi, rdi
    jz 95f
    call must_int
    test rax, rax
    jz 95f
    mov qword ptr [r15], V_INT
    mov qword ptr [r15 + 8], rdx
    mov qword ptr [r15 + 16], 0
    mov rax, qword ptr [r14 + TB_IPK]
    test rax, rax
    js 10f
    imul rax, rax, SLOT_SIZE
    add rax, r13
    SCOPY rax, r15
10: mov rdi, rbx
    mov rsi, r13
    call _dw_affinity
    mov rdi, rbx
    mov rsi, r13
    xor edx, edx
    call _dw_gen
    mov rdi, rbx
    mov rsi, r13
    mov rdx, qword ptr [rsp]
    call _dw_notnull
    test rax, rax
    jnz 90f
    mov rdi, rbx
    mov rsi, r13
    mov rdx, qword ptr [rsp]
    call _dw_checks
    test rax, rax
    jnz 90f
    # a changed rowid must be free
    test qword ptr [r14 + TB_FLAGS], TBF_WITHOUT_ROWID
    jnz 20f
    mov rax, qword ptr [r15 + 8]
    mov rcx, qword ptr [rsp + 8]
    cmp rax, qword ptr [rcx + 8]
    je 30f
    mov rdi, rbx
    mov rsi, qword ptr [r15 + 8]
    call _dw_rowid_taken
    test rax, rax
    jz 30f
    mov rax, qword ptr [rsp]
    test rax, rax
    jnz 12f
    mov rax, qword ptr [r14 + TB_PKOE]
    test rax, rax
    jnz 12f
    mov eax, OE_ABORT
12: mov qword ptr [rsp + 16], rax
    cmp rax, OE_IGNORE
    je 90f
    cmp rax, OE_REPLACE
    jne 14f
    mov rdi, qword ptr [rbx + WT_NCOL]
    inc rdi
    call _dw_row
    mov qword ptr [rsp + 24], rax
    mov rdi, rbx
    mov rsi, r13
    mov rdx, rax
    call _dw_load
    test rax, rax
    jz 30f
    mov rdi, rbx
    mov rsi, qword ptr [rsp + 24]
    mov edx, 1
    call _dw_delete_row
    jmp 30f
14: mov rdi, rbx
    xor esi, esi
    call unique_msg
    mov rsi, rax
    mov rdi, qword ptr [rsp + 16]
    call _dw_constraint
20: mov edi, WX_SIZE                # WITHOUT ROWID: the primary key
    call _sql_alloc
    mov qword ptr [rsp + 16], rax
    mov r9, qword ptr [r14 + TB_PK]
    mov qword ptr [rax + WX_IX], r9
    mov rdi, rbx
    mov rsi, rax
    call wix_setup
    mov rdi, rbx
    mov rsi, qword ptr [rsp + 16]
    mov rdx, r13
    mov rcx, r12
    mov r8, qword ptr [rsp]
    call upd_unique
    cmp rax, 1
    je 90f
30: mov qword ptr [rsp + 24], 0
31: mov rax, qword ptr [rsp + 24]
    cmp rax, qword ptr [rbx + WT_NIX]
    jae 40f
    imul rsi, rax, WX_SIZE
    add rsi, qword ptr [rbx + WT_IXS]
    inc qword ptr [rsp + 24]
    mov r9, qword ptr [rsi + WX_IX]
    cmp qword ptr [r9 + IX_UNIQUE], 0
    je 31b
    mov rdi, rbx
    mov rdx, r13
    mov rcx, r12
    mov r8, qword ptr [rsp]
    call upd_unique
    cmp rax, 1
    je 90f
    cmp rax, 3
    jne 31b
    dec qword ptr [rsp + 24]
    jmp 31b
40: mov rdi, rbx                    # foreign keys: this row as a child
    mov rsi, r12
    mov rdx, r13
    call _dw_fk_row
    mov rdi, rbx
    mov rsi, r12
    call _dw_raw_delete
    mov rdi, rbx
    mov rsi, r13
    call _dw_raw_insert
    mov rdi, rbx                    # ... and as a parent (actions, after
    mov rsi, r12                    # the write, as SQLite's action triggers)
    mov rdx, r13
    call _dw_fk_parent
    SQLT rcx
    inc qword ptr [rcx + SQT_DW_TCHG]
    SQLT rcx
    cmp qword ptr [rcx + SQT_DW_DEPTH], 0
    jne 41f
    SQLT rcx
    inc qword ptr [rcx + SQT_DW_NCHG]
41: mov rdi, rbx
    mov esi, K_AFTER
    mov edx, K_UPDATE
    mov rcx, r12
    mov r8, r13
    call _dw_fire
    mov rdi, rbx
    mov rsi, r13
    call _dw_returning
    xor eax, eax
    LEAVE
90: mov eax, 1
    LEAVE
95: call mismatch

# int upd_unique(wt, wix, new, old, oe) — 0 ok, 1 skip, 3 REPLACE deleted
#   rbx wt, r12 wix, r13 new, r14 old, r15 other identity (x23);
#   [rsp] oe (x27), [rsp + 8] IX (x24), [rsp + 16] conflict mode (x25),
#   [rsp + 24] the stored row (x26)
upd_unique:
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov qword ptr [rsp], r8
    mov rdi, qword ptr [rbx + WT_NCOL]
    inc rdi
    call _dw_row
    mov r15, rax
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    mov rcx, r14
    mov r8, r15
    call _dw_ix_conflict
    test rax, rax
    jz 80f
    mov rax, qword ptr [r12 + WX_IX]
    mov qword ptr [rsp + 8], rax
    mov rcx, qword ptr [rsp]
    test rcx, rcx
    jnz 2f
    mov rcx, qword ptr [rax + IX_OE]
    test rcx, rcx
    jnz 2f
    mov ecx, OE_ABORT
2:  mov qword ptr [rsp + 16], rcx
    cmp rcx, OE_IGNORE
    je 81f
    cmp rcx, OE_REPLACE
    jne 3f
    mov rdi, qword ptr [rbx + WT_NCOL]
    inc rdi
    call _dw_row
    mov qword ptr [rsp + 24], rax
    mov rdi, rbx
    mov rsi, r15
    mov rdx, rax
    call _dw_load
    test rax, rax
    jz 80f
    mov rdi, rbx
    mov rsi, qword ptr [rsp + 24]
    mov edx, 1
    call _dw_delete_row
    mov eax, 3
    LEAVE
3:  mov rdi, rbx
    mov rsi, qword ptr [rsp + 8]
    call unique_msg
    mov rsi, rax
    mov rdi, qword ptr [rsp + 16]
    call _dw_constraint
80: xor eax, eax
    LEAVE
81: mov eax, 1
    LEAVE

# --------------------------------------------------------------------------
#  DELETE one row
# --------------------------------------------------------------------------

# void _dw_delete_row(wt, old, flags) — flags 1: deleted by REPLACE (no
# change counted; triggers only with recursive_triggers)
#   rbx wt, r12 old, r13 flags
FN _dw_delete_row
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    test r13, r13
    jz 1f
    LDQ r9, SQT_DB
    cmp qword ptr [r9 + DB_RECTRIG], 0
    je 2f
1:  mov rdi, rbx
    mov esi, K_BEFORE
    mov edx, K_DELETE
    mov rcx, r12
    xor r8d, r8d
    call _dw_fire
    test rax, rax
    jnz 9f
2:  mov rdi, rbx                    # foreign keys: as a child; the
    mov rsi, r12                    # write; as a parent (actions)
    xor edx, edx
    call _dw_fk_row
    mov rdi, rbx
    mov rsi, r12
    call _dw_raw_delete
    mov rdi, rbx
    mov rsi, r12
    xor edx, edx
    call _dw_fk_parent
    test r13, r13
    jnz 3f
    SQLT rax
    inc qword ptr [rax + SQT_DW_TCHG]
    SQLT rax
    cmp qword ptr [rax + SQT_DW_DEPTH], 0
    jne 3f
    SQLT rax
    inc qword ptr [rax + SQT_DW_NCHG]
3:  test r13, r13
    jz 4f
    LDQ r9, SQT_DB
    cmp qword ptr [r9 + DB_RECTRIG], 0
    je 9f
4:  mov rdi, rbx
    mov esi, K_AFTER
    mov edx, K_DELETE
    mov rcx, r12
    xor r8d, r8d
    call _dw_fire
    test r13, r13
    jnz 9f
    mov rdi, rbx
    mov rsi, r12
    call _dw_returning
9:  LEAVE

# void _dw_returning(wt, row) — one RETURNING row (the statement's own
# target only)
#   rbx SEL, r12 result row, r13 cols, r14 i
FN _dw_returning
    ENTER
    SQLT rbx
    cmp qword ptr [rbx + SQT_DW_DEPTH], 0
    jne 9f
    LDQ rbx, SQT_DW_RSEL
    test rbx, rbx
    jz 9f
    mov r9, qword ptr [rbx + SL_FROM]
    mov r9, qword ptr [r9 + L_DATA]
    mov r9, qword ptr [r9]
    mov rax, qword ptr [r9 + SR_TAB]
    cmp rax, qword ptr [rdi + WT_TB]
    jne 9f
    mov qword ptr [r9 + SR_ROW], rsi
    LDQ rdi, SQT_DW_RET
    call _rs_push
    mov r12, rax
    mov r13, qword ptr [rbx + SL_COLS]
    xor r14d, r14d
1:  cmp r14, qword ptr [rbx + SL_NCOL]
    jae 9f
    mov r9, qword ptr [r13 + L_DATA]
    mov r9, qword ptr [r9 + r14*8]
    mov rdi, qword ptr [r9 + RC_EXPR]
    call _sql_eval
    imul r8, r14, SLOT_SIZE
    add r8, r12
    STSLOT r8
    mov rdi, r8
    call _sql_persist
    inc r14
    jmp 1b
9:  LEAVE

# --------------------------------------------------------------------------
#  statements
# --------------------------------------------------------------------------

# TB* _dw_target(ws) — the table the statement writes (errors as SQLite)
#   rbx ws, r12 TB
FN _dw_target
    ENTER
    mov rbx, rdi
    mov rdi, qword ptr [rbx + WS_NAME]
    mov rsi, qword ptr [rbx + WS_NAME + 8]
    call _sql_find_table
    test rax, rax
    jz 90f
    mov r12, rax
    test qword ptr [r12 + TB_FLAGS], TBF_VIEW
    jnz 91f
    mov rdi, qword ptr [r12 + TB_NAME]  # sqlite_schema, sqlite_* (not sqlite_sequence)
    mov rsi, qword ptr [r12 + TB_NAME + 8]
    cmp rsi, 7
    jb 8f
    LA rdx, l_sqlite_
    xor ecx, ecx
1:  cmp rcx, 6
    jae 3f
    movzx r8d, byte ptr [rdi + rcx]
    movzx r9d, byte ptr [rdx + rcx]
    or r8d, 0x20
    cmp r8d, r9d
    jne 8f
    inc rcx
    jmp 1b
3:  cmp byte ptr [rdi + 6], '_'
    jne 8f
2:  LA rdx, l_seqname
    call _sqlw_name_eq_cstr         # (rdi, rsi: the name)
    test rax, rax
    jnz 8f
    mov rsi, qword ptr [r12 + TB_NAME]
    mov rdx, qword ptr [r12 + TB_NAME + 8]
    cmp qword ptr [r12 + TB_ROOT], 1
    jne 4f
    LA rsi, l_mastername
    mov edx, 13
4:  LA rdi, l_master
    LA rcx, l_master2
    call _sql_msg
    mov rdi, rax
    call _sql_throw
8:  mov rax, r12
    LEAVE
90: mov rsi, qword ptr [rbx + WS_NAME]
    mov rdx, qword ptr [rbx + WS_NAME + 8]
    LA rdi, l_nosuchtab
    call cat
    mov rdi, rax
    call _sql_throw
91: mov rsi, qword ptr [r12 + TB_NAME]
    mov rdx, qword ptr [r12 + TB_NAME + 8]
    LA rdi, l_view1
    LA rcx, l_view2
    call _sql_msg
    mov rdi, rax
    call _sql_throw

# void persist_rs(rs) — copy every TEXT / BLOB out of the page cache
#   rbx rs, r12 row index, r13 row, r14 col
persist_rs:
    ENTER
    mov rbx, rdi
    test rbx, rbx
    jz 9f
    xor r12d, r12d
1:  cmp r12, qword ptr [rbx + RS_N]
    jae 9f
    mov r9, qword ptr [rbx + RS_ROWS]
    mov r13, qword ptr [r9 + r12*8]
    xor r14d, r14d
2:  cmp r14, qword ptr [rbx + RS_NCOL]
    jae 3f
    imul rdi, r14, SLOT_SIZE
    add rdi, r13
    call _sql_persist
    inc r14
    jmp 2b
3:  inc r12
    jmp 1b
9:  LEAVE

# Frame of _dw_insert (ENTER locals)
.equ IN_MAP, 0                      # slot of each column in a source row, -1
.equ IN_NV, 8                       # values per source row
.equ IN_RS, 16
.equ IN_X24, 24                     # cols LIST / ROWSET / SEL (x24)
.equ IN_X25, 32                     # i / count (x25)
.equ IN_X26, 40                     # TK* / source row / message (x26)
.equ IN_X27, 48                     # column / the new row (x27)
.equ IN_X28, 56                     # j (x28)
.equ IN_FRAME, 64

# ROWSET* _dw_insert(ws) — the RETURNING rows (or 0)
#   rbx ws, r12 TB (x20), r13 wt (x21), r14 ncol (x22), r15 map (x23)
FN _dw_insert
    ENTER IN_FRAME
    mov rbx, rdi
    mov rax, qword ptr [rbx + WS_OR]
    STQ rax, SQT_DW_CUROE, r11
    call _dw_target                 # (rdi: ws)
    mov r12, rax
    mov rdi, rax
    call _dw_wt
    mov r13, rax
    mov r12, qword ptr [r13 + WT_TB]
    mov r14, qword ptr [r13 + WT_NCOL]
    lea rdi, [r14 + 1]              # the column map
    shl rdi, 3
    call _sql_alloc
    mov qword ptr [rsp + IN_MAP], rax
    mov r15, rax
    xor ecx, ecx
1:  cmp rcx, r14
    ja 2f
    mov qword ptr [r15 + rcx*8], -1
    inc rcx
    jmp 1b
2:  mov rax, qword ptr [rbx + WS_COLS]
    mov qword ptr [rsp + IN_X24], rax
    test rax, rax
    jz 10f
    mov qword ptr [rsp + IN_X25], 0 # (column, ...): each name
3:  mov rax, qword ptr [rsp + IN_X24]
    mov rcx, qword ptr [rsp + IN_X25]
    cmp rcx, qword ptr [rax + L_N]
    jae 8f
    mov r9, qword ptr [rax + L_DATA]
    mov r9, qword ptr [r9 + rcx*8]  # TK*
    mov qword ptr [rsp + IN_X26], r9
    mov rdi, r12
    mov rsi, qword ptr [r9 + TK_PTR]
    mov rdx, qword ptr [r9 + TK_PTR + 8]
    call _sql_tb_col
    test rax, rax
    jns 5f
    test qword ptr [r12 + TB_FLAGS], TBF_WITHOUT_ROWID  # rowid / oid / _rowid_
    jnz 91f
    mov r9, qword ptr [rsp + IN_X26]
    mov rdi, qword ptr [r9 + TK_PTR]
    mov rsi, qword ptr [r9 + TK_PTR + 8]
    call is_rowid_name
    test rax, rax
    jz 91f
    mov rax, r14
    jmp 6f
5:  mov qword ptr [rsp + IN_X27], rax
    mov rdi, r12
    mov rsi, rax
    call col_at
    test qword ptr [rax + CO_FLAGS], COF_GEN
    jnz 92f
    mov rax, qword ptr [rsp + IN_X27]
    cmp qword ptr [r12 + TB_IPK], rax
    jne 6f
    mov rcx, qword ptr [rsp + IN_X25]
    mov qword ptr [r15 + r14*8], rcx    # the alias feeds the rowid
6:  mov rcx, qword ptr [rsp + IN_X25]
    mov qword ptr [r15 + rax*8], rcx
    inc qword ptr [rsp + IN_X25]
    jmp 3b
8:  mov rcx, qword ptr [rsp + IN_X25]
    mov qword ptr [rsp + IN_NV], rcx
    jmp 20f
10: xor ecx, ecx                    # no column list: every stored column
    xor edx, edx                    # (rcx count, rdx col: col_at keeps them)
11: cmp rdx, r14
    jae 12f
    mov rdi, r12
    mov rsi, rdx
    call col_at
    test qword ptr [rax + CO_FLAGS], COF_GEN
    jnz 111f
    mov qword ptr [r15 + rdx*8], rcx
    cmp qword ptr [r12 + TB_IPK], rdx
    jne 110f
    mov qword ptr [r15 + r14*8], rcx
110: inc rcx
111: inc rdx
    jmp 11b
12: mov qword ptr [rsp + IN_NV], rcx
20: # the source rows
    test qword ptr [rbx + WS_FLAGS], WSF_DEFAULTV
    jz 21f
    xor edi, edi                    # DEFAULT VALUES: one empty row, all defaults
    call _rs_new
    mov qword ptr [rsp + IN_X24], rax
    mov rdi, rax
    call _rs_push
    xor ecx, ecx
201: cmp rcx, r14
    ja 202f
    mov qword ptr [r15 + rcx*8], -1
    inc rcx
    jmp 201b
202: mov rax, qword ptr [rsp + IN_X24]
    jmp 30f
21: mov rax, qword ptr [rbx + WS_SEL]
    mov qword ptr [rsp + IN_X24], rax
    cmp qword ptr [rax + SL_WITH], 0
    jne 22f
    mov rcx, qword ptr [rbx + WS_WITH]
    mov qword ptr [rax + SL_WITH], rcx
22: mov rdi, rax
    LDQ rsi, SQT_DW_OUTER
    call _sql_resolve_in
    mov rax, qword ptr [rsp + IN_X24]
    mov rcx, qword ptr [rax + SL_NCOL]
    cmp rcx, qword ptr [rsp + IN_NV]
    jne 93f
    mov rdi, rax
    call _sql_run
    mov qword ptr [rsp + IN_X24], rax
    mov rdi, rax
    call persist_rs
    mov rax, qword ptr [rsp + IN_X24]
30: mov qword ptr [rsp + IN_RS], rax
    # upsert clauses: their targets and expressions
    mov rdi, qword ptr [rbx + WS_UPSERT]
    test rdi, rdi
    jz 31f
    mov rsi, r13
    mov rdx, rbx
    call _dw_upsert_setup
31: SQLT rcx
    mov qword ptr [rcx + SQT_DW_ROWS_DONE], 1 # (errors from here on: run time)
    mov qword ptr [rsp + IN_X25], 0 # each row
32: mov rax, qword ptr [rsp + IN_RS]
    mov rcx, qword ptr [rsp + IN_X25]
    cmp rcx, qword ptr [rax + RS_N]
    jae 80f
    mov r9, qword ptr [rax + RS_ROWS]
    mov r9, qword ptr [r9 + rcx*8]
    mov qword ptr [rsp + IN_X26], r9
    inc qword ptr [rsp + IN_X25]
    lea rdi, [r14 + 1]
    call _dw_row
    mov qword ptr [rsp + IN_X27], rax
    mov qword ptr [rsp + IN_X28], 0
33: mov rcx, qword ptr [rsp + IN_X28]
    cmp rcx, r14
    ja 36f
    mov r15, qword ptr [rsp + IN_MAP]
    mov rax, qword ptr [r15 + rcx*8]
    test rax, rax
    js 34f
    imul rax, rax, SLOT_SIZE
    add rax, qword ptr [rsp + IN_X26]
    imul rdx, rcx, SLOT_SIZE
    add rdx, qword ptr [rsp + IN_X27]
    SCOPY rdx, rax
    jmp 35f
34: cmp rcx, r14                    # the rowid: NULL (allocated)
    je 35f
    mov rdi, r13
    mov rsi, rcx
    call _dw_default
    imul r8, qword ptr [rsp + IN_X28], SLOT_SIZE
    add r8, qword ptr [rsp + IN_X27]
    STSLOT r8
35: inc qword ptr [rsp + IN_X28]
    jmp 33b
36: mov rdi, r13
    mov rsi, qword ptr [rsp + IN_X27]
    mov rdx, qword ptr [rbx + WS_OR]
    mov rcx, qword ptr [rbx + WS_UPSERT]
    call _dw_insert_row
    jmp 32b
80: LDQ rax, SQT_DW_RET
    LEAVE
91: mov rsi, qword ptr [r12 + TB_NAME]  # table t has no column named x
    mov rdx, qword ptr [r12 + TB_NAME + 8]
    LA rdi, l_nocol1
    LA rcx, l_nocol2
    call _sql_msg
    mov rdi, rax
    mov r9, qword ptr [rsp + IN_X26]
    mov rsi, qword ptr [r9 + TK_PTR]
    mov rdx, qword ptr [r9 + TK_PTR + 8]
    call cat
    mov rdi, rax
    call _sql_throw
92: mov r9, qword ptr [rsp + IN_X26]
    mov rsi, qword ptr [r9 + TK_PTR]
    mov rdx, qword ptr [r9 + TK_PTR + 8]
    LA rdi, l_genins
    LA rcx, l_q
    call _sql_msg
    mov rdi, rax
    call _sql_throw
93: cmp qword ptr [rbx + WS_COLS], 0
    jne 94f
    xor eax, eax                    # table t has N columns but M values were supplied
    xor ecx, ecx
931: cmp rcx, r14
    jae 932f
    imul r9, rcx, CO_SIZE
    add r9, qword ptr [r12 + TB_COLS]
    test qword ptr [r9 + CO_FLAGS], COF_HIDDEN
    jnz 933f
    inc rax
933: inc rcx
    jmp 931b
932: mov qword ptr [rsp + IN_X25], rax
    mov rsi, qword ptr [r12 + TB_NAME]
    mov rdx, qword ptr [r12 + TB_NAME + 8]
    LA rdi, l_nocol1
    LA rcx, l_ncols1
    call _sql_msg
    mov qword ptr [rsp + IN_X26], rax
    mov rdi, qword ptr [rsp + IN_X25]
    call _sql_int_text
    mov rsi, rax                    # (rdx = len)
    mov rdi, qword ptr [rsp + IN_X26]
    LA rcx, l_ncols2
    call _sql_msg
    mov qword ptr [rsp + IN_X26], rax
    mov rax, qword ptr [rsp + IN_X24]
    mov rdi, qword ptr [rax + SL_NCOL]
    call _sql_int_text
    mov rsi, rax
    mov rdi, qword ptr [rsp + IN_X26]
    LA rcx, l_ncols3
    call _sql_msg
    mov rdi, rax
    call _sql_throw
94: mov rax, qword ptr [rsp + IN_X24]   # M values for N columns
    mov rdi, qword ptr [rax + SL_NCOL]
    call _sql_int_text
    mov rsi, rax
    LA rdi, l_empty
    LA rcx, l_nvals1
    call _sql_msg
    mov qword ptr [rsp + IN_X26], rax
    mov rdi, qword ptr [rsp + IN_NV]
    call _sql_int_text
    mov rsi, rax
    mov rdi, qword ptr [rsp + IN_X26]
    LA rcx, l_nvals2
    call _sql_msg
    mov rdi, rax
    call _sql_throw

SECTION_TEXT

# void _dw_upsert_setup(ups LIST, wt, ws) — per clause: UP_IX (the target
# index, -1 = the rowid, 0 = none given), UP_SEL (target + excluded), the
# SET columns and expressions resolved
#   rbx ups, r12 wt, r13 ws, r14 i, r15 UP; [rsp] TB (x24),
#   [rsp + 8] FROM / SEL (x25), [rsp + 16] SET (x26), [rsp + 24] j (x27),
#   [rsp + 32] US (x28)
FN _dw_upsert_setup
    ENTER 48
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    xor r14d, r14d
1:  cmp r14, qword ptr [rbx + L_N]
    jae 9f
    mov r9, qword ptr [rbx + L_DATA]
    mov r15, qword ptr [r9 + r14*8] # UP*
    inc r14
    # FROM [t AS alias, t AS excluded (qualified only)]
    mov rax, qword ptr [r12 + WT_TB]
    mov qword ptr [rsp], rax
    mov rdi, qword ptr [rax + TB_NAME]
    mov rsi, qword ptr [rax + TB_NAME + 8]
    mov rdx, qword ptr [r13 + WS_ALIAS]
    mov rcx, qword ptr [r13 + WS_ALIAS + 8]
    test rdx, rdx
    jnz 2f
    mov rdx, rdi
    mov rcx, rsi
2:  xor r8d, r8d
    call _dw_src
    mov rsi, rax
    xor edi, edi
    call _list_push
    mov qword ptr [rsp + 8], rax
    mov rax, qword ptr [rsp]
    mov rdi, qword ptr [rax + TB_NAME]
    mov rsi, qword ptr [rax + TB_NAME + 8]
    LA rdx, l_upsert2
    mov ecx, 8
    mov r8d, 1
    call _dw_src
    mov rsi, rax
    mov rdi, qword ptr [rsp + 8]
    call _list_push
    mov rdi, rax
    xor esi, esi
    call _dw_sel
    mov qword ptr [rsp + 8], rax
    mov qword ptr [r15 + UP_SEL], rax
    mov rdi, rax
    LDQ rsi, SQT_DW_OUTER
    call _sql_resolve_in
    # the target: a set of columns → the rowid or a UNIQUE index
    mov rdi, qword ptr [r15 + UP_TARGET]
    test rdi, rdi
    jz 5f
    mov rsi, r12
    call up_target
    mov qword ptr [r15 + UP_IX], rax
5:  mov rax, qword ptr [r15 + UP_SET]
    mov qword ptr [rsp + 16], rax
    test rax, rax
    jz 1b
    mov qword ptr [rsp + 24], 0
6:  mov rax, qword ptr [rsp + 16]
    mov rcx, qword ptr [rsp + 24]
    cmp rcx, qword ptr [rax + L_N]
    jae 7f
    mov r9, qword ptr [rax + L_DATA]
    mov r9, qword ptr [r9 + rcx*8]
    mov qword ptr [rsp + 32], r9
    inc qword ptr [rsp + 24]
    mov rdi, r12
    mov rsi, r9
    call _dw_set_target
    mov r9, qword ptr [rsp + 32]
    mov rdi, qword ptr [r9 + US_EXPR]
    mov rsi, qword ptr [rsp + 8]
    call _sql_resolve_expr
    jmp 6b
7:  mov rdi, qword ptr [r15 + UP_WHERE]
    test rdi, rdi
    jz 1b
    mov rsi, qword ptr [rsp + 8]
    call _sql_resolve_expr
    jmp 1b
9:  LEAVE

# void _dw_set_target(wt, us) — US_COL from US_NAME (errors as SQLite)
#   rbx wt, r12 us, r13 TB, r14 col
FN _dw_set_target
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, qword ptr [rbx + WT_TB]
    mov rdi, r13
    mov rsi, qword ptr [r12 + US_NAME]
    mov rdx, qword ptr [r12 + US_NAME + 8]
    call _sql_tb_col
    test rax, rax
    jns 2f
    test qword ptr [r13 + TB_FLAGS], TBF_WITHOUT_ROWID
    jnz 90f
    mov rdi, qword ptr [r12 + US_NAME]
    mov rsi, qword ptr [r12 + US_NAME + 8]
    call is_rowid_name
    test rax, rax
    jz 90f
    mov rax, -1
    jmp 8f
2:  mov r14, rax
    mov rdi, r13
    mov rsi, r14
    call col_at
    test qword ptr [rax + CO_FLAGS], COF_GEN
    jnz 91f
    mov rax, r14
8:  mov qword ptr [r12 + US_COL], rax
    LEAVE
90: mov rsi, qword ptr [r12 + US_NAME]
    mov rdx, qword ptr [r12 + US_NAME + 8]
    LA rdi, l_nosuchcol
    call cat
    mov rdi, rax
    call _sql_throw
91: mov rsi, qword ptr [r12 + US_NAME]
    mov rdx, qword ptr [r12 + US_NAME + 8]
    LA rdi, l_genupd
    LA rcx, l_q
    call _sql_msg
    mov rdi, rax
    call _sql_throw

# IX* | -1 up_target(target OT LIST, wt) — the constraint an ON CONFLICT
# target names: the rowid alias, or a UNIQUE index (WITHOUT ROWID: TB_PK
# too) on exactly those columns
#   rbx target, r12 wt, r13 TB, r14 column bytes, r15 i;
#   [rsp] distinct columns (x24), [rsp + 8] TB_IDX (x25), [rsp + 16] j (x26)
up_target:
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, qword ptr [r12 + WT_TB]
    mov rdi, qword ptr [r13 + TB_NCOL]  # columns named (bytes)
    inc rdi
    call _sql_alloc
    mov r14, rax
    xor r15d, r15d
    mov qword ptr [rsp], 0          # distinct columns
1:  cmp r15, qword ptr [rbx + L_N]
    jae 3f
    mov r9, qword ptr [rbx + L_DATA]
    mov r9, qword ptr [r9 + r15*8]
    mov r9, qword ptr [r9 + OT_EXPR]
    inc r15
    mov rax, qword ptr [r9 + E_OP]
    cmp rax, OP_COLLATE
    jne 11f
    mov r9, qword ptr [r9 + E_L]
    mov rax, qword ptr [r9 + E_OP]
11: cmp rax, OP_ID
    jne 90f
    mov rdi, r13
    mov rsi, qword ptr [r9 + E_NAME]
    mov rdx, qword ptr [r9 + E_NAME + 8]
    call _sql_tb_col
    test rax, rax
    js 90f
    cmp byte ptr [r14 + rax], 0
    jne 1b
    mov byte ptr [r14 + rax], 1
    inc qword ptr [rsp]
    jmp 1b
3:  cmp qword ptr [rsp], 1          # the rowid alias alone
    jne 4f
    mov rax, qword ptr [r13 + TB_IPK]
    test rax, rax
    js 4f
    cmp byte ptr [r14 + rax], 0
    je 4f
    mov rax, -1
    LEAVE
4:  mov rdi, qword ptr [r13 + TB_PK]    # indexes (and a WITHOUT ROWID key)
    test rdi, rdi
    jz 41f
    mov rsi, r14
    mov rdx, qword ptr [rsp]
    call ix_matches
    test rax, rax
    jnz 8f
41: mov rax, qword ptr [r13 + TB_IDX]
    mov qword ptr [rsp + 8], rax
    test rax, rax
    jz 90f
    mov qword ptr [rsp + 16], 0
5:  mov rax, qword ptr [rsp + 8]
    mov rcx, qword ptr [rsp + 16]
    cmp rcx, qword ptr [rax + L_N]
    jae 90f
    mov r9, qword ptr [rax + L_DATA]
    mov rdi, qword ptr [r9 + rcx*8]
    inc qword ptr [rsp + 16]
    cmp qword ptr [rdi + IX_UNIQUE], 0
    je 5b
    mov rsi, r14
    mov rdx, qword ptr [rsp]
    call ix_matches
    test rax, rax
    jz 5b
8:  LEAVE
90: LA rdi, l_upsert1
    call _sql_throw

# IX* | 0 ix_matches(ix, colbytes, n) — leaf: its key is exactly those
# columns
ix_matches:
    mov rax, rdi
    mov r9, qword ptr [rax + IX_NKEY]
    cmp r9, rdx
    jne 8f
    cmp qword ptr [rax + IX_WHERE], 0
    jne 8f
    xor ecx, ecx
1:  cmp rcx, r9
    jae 9f
    mov r10, qword ptr [rax + IX_COLS]
    mov r10, qword ptr [r10 + rcx*8]
    test r10, r10
    js 8f
    cmp byte ptr [rsi + r10], 0
    je 8f
    inc rcx
    jmp 1b
8:  xor eax, eax
9:  ret

# SEL* _dw_scan_sel(ws, wt, extra LIST | 0) — SELECT <every column>, rowid,
# <extra exprs> FROM target [, WS_FROM] WHERE ... — resolved (the first
# ncol + 1 result columns read the target's row)
#   rbx ws, r12 wt, r13 extra / WS_FROM, r14 TB, r15 ncol;
#   [rsp] cols (x24), [rsp + 8] i (x25), [rsp + 16] expr / src (x26),
#   [rsp + 24] FROM (x27), [rsp + 32] SEL (x28)
FN _dw_scan_sel
    ENTER 48
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, qword ptr [r12 + WT_TB]
    mov r15, qword ptr [r12 + WT_NCOL]
    mov qword ptr [rsp], 0          # cols: placeholders, then extra
    mov qword ptr [rsp + 8], 0
1:  cmp qword ptr [rsp + 8], r15
    ja 2f
    mov edi, E_SIZE
    call _sql_alloc
    mov qword ptr [rax + E_OP], OP_LIT
    mov qword ptr [rsp + 16], rax
    mov edi, RC_SIZE
    call _sql_alloc
    mov rcx, qword ptr [rsp + 16]
    mov qword ptr [rax + RC_EXPR], rcx
    mov rsi, rax
    mov rdi, qword ptr [rsp]
    call _list_push
    mov qword ptr [rsp], rax
    inc qword ptr [rsp + 8]
    jmp 1b
2:  test r13, r13
    jz 4f
    mov qword ptr [rsp + 8], 0
3:  mov rcx, qword ptr [rsp + 8]
    cmp rcx, qword ptr [r13 + L_N]
    jae 4f
    mov r9, qword ptr [r13 + L_DATA]
    mov r9, qword ptr [r9 + rcx*8]
    mov qword ptr [rsp + 16], r9
    mov edi, RC_SIZE
    call _sql_alloc
    mov rcx, qword ptr [rsp + 16]
    mov qword ptr [rax + RC_EXPR], rcx
    mov rsi, rax
    mov rdi, qword ptr [rsp]
    call _list_push
    mov qword ptr [rsp], rax
    inc qword ptr [rsp + 8]
    jmp 3b
4:  mov rdi, qword ptr [r14 + TB_NAME]  # FROM target [AS alias], WS_FROM...
    mov rsi, qword ptr [r14 + TB_NAME + 8]
    mov rdx, qword ptr [rbx + WS_ALIAS]
    mov rcx, qword ptr [rbx + WS_ALIAS + 8]
    test rdx, rdx
    jnz 5f
    mov rdx, rdi
    mov rcx, rsi
5:  xor r8d, r8d
    call _dw_src
    mov qword ptr [rsp + 16], rax
    mov rsi, rax
    xor edi, edi
    call _list_push
    mov qword ptr [rsp + 24], rax
    mov r13, qword ptr [rbx + WS_FROM]
    test r13, r13
    jz 7f
    mov qword ptr [rsp + 8], 0
6:  mov rcx, qword ptr [rsp + 8]
    cmp rcx, qword ptr [r13 + L_N]
    jae 7f
    mov r9, qword ptr [r13 + L_DATA]
    mov rsi, qword ptr [r9 + rcx*8]
    mov rdi, qword ptr [rsp + 24]
    call _list_push
    mov qword ptr [rsp + 24], rax
    inc qword ptr [rsp + 8]
    jmp 6b
7:  mov rdi, qword ptr [rsp + 24]
    mov rsi, qword ptr [rsp]
    call _dw_sel
    mov qword ptr [rsp + 32], rax
    mov rcx, qword ptr [rbx + WS_WHERE]
    mov qword ptr [rax + SL_WHERE], rcx
    mov rcx, qword ptr [rbx + WS_WITH]
    mov qword ptr [rax + SL_WITH], rcx
    mov rdi, rax
    LDQ rsi, SQT_DW_OUTER
    call _sql_resolve_in
    mov r9, qword ptr [rsp + 16]    # the target's columns: bound by hand
    cmp qword ptr [r9 + SR_TAB], r14
    jne 99f
    mov qword ptr [rsp + 8], 0
8:  cmp qword ptr [rsp + 8], r15
    ja 9f
    mov edi, E_SIZE
    call _sql_alloc
    mov qword ptr [rax + E_OP], OP_COL
    mov r9, qword ptr [rsp + 16]
    mov qword ptr [rax + E_V], r9
    mov rcx, qword ptr [rsp + 8]
    xor edx, edx
    cmp rcx, r15
    jne 81f
    mov rcx, -1
    mov edx, EF_ROWID
81: mov qword ptr [rax + E_V + 8], rcx
    mov qword ptr [rax + E_FLAGS], rdx
    mov r9, qword ptr [rsp + 32]
    mov r9, qword ptr [r9 + SL_COLS]
    mov r9, qword ptr [r9 + L_DATA]
    mov rcx, qword ptr [rsp + 8]
    mov r9, qword ptr [r9 + rcx*8]
    mov qword ptr [r9 + RC_EXPR], rax
    inc qword ptr [rsp + 8]
    jmp 8b
9:  mov rax, qword ptr [rsp + 32]
    LEAVE
99: mov rsi, qword ptr [rbx + WS_NAME]  # (the name found a CTE instead)
    mov rdx, qword ptr [rbx + WS_NAME + 8]
    LA rdi, l_nosuchtab
    call cat
    mov rdi, rax
    call _sql_throw

# ROWSET* _dw_update(ws)
#   rbx ws, r12 wt (x20), r13 ncol (x21), r14 SET list (x22),
#   r15 i / ROWSET (x23); [rsp] expressions / row index (x24),
#   [rsp + 8] US / source row (x25), [rsp + 16] old (x26),
#   [rsp + 24] new (x27), [rsp + 32] j (x28)
FN _dw_update
    ENTER 48
    mov rbx, rdi
    mov rax, qword ptr [rbx + WS_OR]
    STQ rax, SQT_DW_CUROE, r11
    mov rax, qword ptr [rbx + WS_COLS]
    STQ rax, SQT_DW_SETCOLS, r11
    call _dw_target                 # (rdi: ws)
    mov rdi, rax
    call _dw_wt
    mov r12, rax
    mov r13, qword ptr [r12 + WT_NCOL]
    # SET targets, then the scan (SET expressions as extra columns)
    mov r14, qword ptr [rbx + WS_COLS]
    xor r15d, r15d
    mov qword ptr [rsp], 0          # LIST of the expressions
1:  cmp r15, qword ptr [r14 + L_N]
    jae 2f
    mov r9, qword ptr [r14 + L_DATA]
    mov r9, qword ptr [r9 + r15*8]
    mov qword ptr [rsp + 8], r9
    inc r15
    mov rdi, r12
    mov rsi, r9
    call _dw_set_target
    mov r9, qword ptr [rsp + 8]
    mov rsi, qword ptr [r9 + US_EXPR]
    mov rdi, qword ptr [rsp]
    call _list_push
    mov qword ptr [rsp], rax
    jmp 1b
2:  mov rdi, rbx
    mov rsi, r12
    mov rdx, qword ptr [rsp]
    call _dw_scan_sel
    SQLT r11
    mov qword ptr [r11 + SQT_DW_ROWS_DONE], 1 # (errors from here on: run time)
    mov rdi, rax
    call _sql_run
    mov r15, rax
    mov rdi, rax
    call persist_rs
    cmp qword ptr [rbx + WS_FROM], 0    # UPDATE ... FROM: each target row once
    je 3f
    mov rdi, r15
    mov rsi, r13
    call dedupe_rowid
3:  mov qword ptr [rsp], 0
4:  mov rcx, qword ptr [rsp]
    cmp rcx, qword ptr [r15 + RS_N]
    jae 9f
    mov r9, qword ptr [r15 + RS_ROWS]
    mov r9, qword ptr [r9 + rcx*8]  # [cols..., rowid, set values...]
    mov qword ptr [rsp + 8], r9
    inc qword ptr [rsp]
    test r9, r9
    jz 4b
    lea rdi, [r13 + 1]
    call _dw_row
    mov qword ptr [rsp + 16], rax   # old: the row as stored now
    mov rdi, r12
    mov rsi, qword ptr [rsp + 8]
    mov rdx, rax
    call _dw_load
    test rax, rax
    jz 4b
    lea rdi, [r13 + 1]
    call _dw_row
    mov qword ptr [rsp + 24], rax
    mov rdi, rax
    mov rsi, qword ptr [rsp + 16]
    lea rdx, [r13 + 1]
    call _dw_copy
    mov qword ptr [rsp + 32], 0
5:  mov rcx, qword ptr [rsp + 32]
    cmp rcx, qword ptr [r14 + L_N]
    jae 6f
    mov r9, qword ptr [r14 + L_DATA]
    mov r9, qword ptr [r9 + rcx*8]
    mov rdx, qword ptr [r9 + US_COL]
    lea rax, [r13 + rcx + 1]
    imul rsi, rax, SLOT_SIZE
    add rsi, qword ptr [rsp + 8]
    mov rdi, r12
    mov rcx, qword ptr [rsp + 24]
    call _dw_set_col
    inc qword ptr [rsp + 32]
    jmp 5b
6:  mov rdi, r12
    mov rsi, qword ptr [rsp + 16]
    mov rdx, qword ptr [rsp + 24]
    mov rcx, qword ptr [rbx + WS_OR]
    call _dw_update_row
    jmp 4b
9:  LDQ rax, SQT_DW_RET
    LEAVE

# void dedupe_rowid(rs, ncol) — leaf: UPDATE FROM: a target row that
# several joined rows match is updated once, with the last match's values
# (as SQLite's ephemeral table keyed by rowid); the earlier rows become 0
#   rdi rs (x19), rsi ncol (x20), r8 i (x21), r9 n, r10 rows, r11 row,
#   rax rowid offset, rdx rowid (x13), rcx j (x14)
dedupe_rowid:
    xor r8d, r8d
    imul rax, rsi, SLOT_SIZE
1:  mov r9, qword ptr [rdi + RS_N]
    cmp r8, r9
    jae 9f
    mov r10, qword ptr [rdi + RS_ROWS]
    mov r11, qword ptr [r10 + r8*8]
    test r11, r11
    jz 3f
    mov rdx, qword ptr [r11 + rax + 8]
    lea rcx, [r8 + 1]
2:  cmp rcx, r9
    jae 3f
    mov r11, qword ptr [r10 + rcx*8]
    inc rcx
    test r11, r11
    jz 2b
    cmp qword ptr [r11 + rax + 8], rdx
    jne 2b
    dec rcx                         # a later match: the later row wins, at
    mov r11, qword ptr [r10 + rcx*8]    # the place of the first
    mov qword ptr [r10 + r8*8], r11
    mov qword ptr [r10 + rcx*8], 0
    inc rcx
    jmp 2b
3:  inc r8
    jmp 1b
9:  ret

# ROWSET* _dw_delete(ws)
#   rbx ws, r12 wt (x20), r13 ncol (x21), r14 i (x24), r15 ROWSET (x23);
#   [rsp] source row (x25), [rsp + 8] old (x26)
FN _dw_delete
    ENTER 16
    mov rbx, rdi
    SQLT r11
    mov qword ptr [r11 + SQT_DW_CUROE], 0
    call _dw_target                 # (rdi: ws)
    mov rdi, rax
    call _dw_wt
    mov r12, rax
    mov r13, qword ptr [r12 + WT_NCOL]
    mov rdi, rbx
    mov rsi, r12
    xor edx, edx
    call _dw_scan_sel
    SQLT r11
    mov qword ptr [r11 + SQT_DW_ROWS_DONE], 1 # (errors from here on: run time)
    mov rdi, rax
    call _sql_run
    mov r15, rax
    mov rdi, rax
    call persist_rs
    xor r14d, r14d
1:  cmp r14, qword ptr [r15 + RS_N]
    jae 9f
    mov r9, qword ptr [r15 + RS_ROWS]
    mov r9, qword ptr [r9 + r14*8]
    mov qword ptr [rsp], r9
    inc r14
    lea rdi, [r13 + 1]
    call _dw_row
    mov qword ptr [rsp + 8], rax
    mov rdi, r12
    mov rsi, qword ptr [rsp]
    mov rdx, rax
    call _dw_load
    test rax, rax
    jz 1b
    mov rdi, r12
    mov rsi, qword ptr [rsp + 8]
    xor edx, edx
    call _dw_delete_row
    jmp 1b
9:  LDQ rax, SQT_DW_RET
    LEAVE

# --------------------------------------------------------------------------
#  AUTOINCREMENT: sqlite_sequence
# --------------------------------------------------------------------------

# WT* seq_wt() — sqlite_sequence's write target | 0
seq_wt:
    sub rsp, 8
    LA rdi, l_seqname
    mov esi, 15
    call _sql_find_table
    test rax, rax
    jz 9f
    mov rdi, rax
    call _dw_wt
9:  add rsp, 8
    ret

# rowid _dw_autoinc_get(wt) — the register (read from sqlite_sequence once)
#   rbx wt, r12 seq wt, r13 rows, r14 TB, r15 i; [rsp] row (x24)
FN _dw_autoinc_get
    ENTER 16
    mov rbx, rdi
    cmp qword ptr [rbx + WT_SEQLD], 0
    jne 9f
    mov qword ptr [rbx + WT_SEQLD], 1
    call seq_wt
    test rax, rax
    jz 9f
    mov r12, rax
    mov rdi, rax
    call _dd_rows
    mov r13, rax
    test r13, r13
    jz 9f
    mov r14, qword ptr [rbx + WT_TB]
    xor r15d, r15d
1:  cmp r15, qword ptr [r13 + L_N]
    jae 9f
    mov r9, qword ptr [r13 + L_DATA]
    mov r9, qword ptr [r9 + r15*8]  # [name, seq, rowid]
    mov qword ptr [rsp], r9
    inc r15
    cmp qword ptr [r9], V_STR
    jne 1b
    mov rdi, qword ptr [r9 + 8]
    mov rdx, qword ptr [r9 + 16]
    cmp rdx, qword ptr [r14 + TB_NAME + 8]
    jne 1b
    mov rsi, qword ptr [r14 + TB_NAME]
    call _mem_eq
    test rax, rax
    jz 1b
    mov r9, qword ptr [rsp]
    mov rax, qword ptr [r9 + 48 + 8]    # its rowid
    mov qword ptr [rbx + WT_SEQROW], rax
    mov rdi, qword ptr [r9 + 24]
    mov rsi, qword ptr [r9 + 32]
    mov rdx, qword ptr [r9 + 40]
    call must_int
    test rax, rax
    jz 9f
    mov qword ptr [rbx + WT_SEQ], rdx
    mov qword ptr [rbx + WT_SEQ0], rdx
9:  mov rax, qword ptr [rbx + WT_SEQ]
    LEAVE

# void _dw_autoinc_note(wt, rowid) — an inserted rowid above the register
#   rbx wt, r12 rowid
FN _dw_autoinc_note
    ENTER
    mov rbx, rdi
    mov r12, rsi
    call _dw_autoinc_get
    cmp r12, rax
    jle 9f
    mov qword ptr [rbx + WT_SEQ], r12
9:  LEAVE

# void _dw_autoinc_flush() — every AUTOINCREMENT target of the statement:
# sqlite_sequence = the register when it moved
#   rbx wts, r12 i, r13 wt, r14 seq wt, r15 row; x24 → r9
FN _dw_autoinc_flush
    ENTER
    LDQ rbx, SQT_DW_WTS
    test rbx, rbx
    jz 9f
    xor r12d, r12d
1:  cmp r12, qword ptr [rbx + L_N]
    jae 9f
    mov r9, qword ptr [rbx + L_DATA]
    mov r13, qword ptr [r9 + r12*8]
    inc r12
    cmp qword ptr [r13 + WT_SEQLD], 0
    je 1b
    mov rax, qword ptr [r13 + WT_SEQ]
    mov rcx, qword ptr [r13 + WT_SEQ0]
    mov rdx, qword ptr [r13 + WT_SEQROW]
    cmp rax, rcx
    jne 2f
    test rdx, rdx
    jnz 1b
    test rax, rax
    jz 1b
2:  call seq_wt
    mov r14, rax
    mov edi, 3
    call _dw_row
    mov r15, rax
    mov r9, qword ptr [r13 + WT_TB]
    mov qword ptr [r15], V_STR
    mov rax, qword ptr [r9 + TB_NAME]
    mov qword ptr [r15 + 8], rax
    mov rax, qword ptr [r9 + TB_NAME + 8]
    mov qword ptr [r15 + 16], rax
    mov qword ptr [r15 + 24], V_INT
    mov rax, qword ptr [r13 + WT_SEQ]
    mov qword ptr [r15 + 32], rax
    mov rax, qword ptr [r13 + WT_SEQROW]
    test rax, rax
    jnz 3f
    mov rdi, r14
    call _dw_new_rowid
    mov qword ptr [r13 + WT_SEQROW], rax
3:  mov qword ptr [r15 + 48], V_INT
    mov qword ptr [r15 + 56], rax
    mov rdi, r14
    mov rsi, r15
    call _dw_raw_insert
    mov rax, qword ptr [r13 + WT_SEQ]
    mov qword ptr [r13 + WT_SEQ0], rax
    jmp 1b
9:  LEAVE

# void _dw_autoinc_drop(ptr, len) — DROP TABLE: its sqlite_sequence row
#   rbx ptr, r12 len, r13 seq wt, r14 rows, r15 i; [rsp] row (x24)
FN _dw_autoinc_drop
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    call seq_wt
    test rax, rax
    jz 9f
    mov r13, rax
    mov rdi, rax
    call _dd_rows
    mov r14, rax
    test r14, r14
    jz 9f
    xor r15d, r15d
1:  cmp r15, qword ptr [r14 + L_N]
    jae 9f
    mov r9, qword ptr [r14 + L_DATA]
    mov r9, qword ptr [r9 + r15*8]
    mov qword ptr [rsp], r9
    inc r15
    cmp qword ptr [r9], V_STR
    jne 1b
    mov rsi, qword ptr [r9 + 16]
    cmp rsi, r12
    jne 1b
    mov rdi, qword ptr [r9 + 8]
    mov rdx, rbx
    mov rcx, r12
    call _sqlw_name_eq
    test rax, rax
    jz 1b
    mov rdi, r13
    mov rsi, qword ptr [rsp]
    call _dw_raw_delete
    jmp 1b
9:  LEAVE
