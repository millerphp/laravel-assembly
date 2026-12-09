# ============================================================================
#  laravel __sqlfn <file> — hidden test hook for the SQL function library
#  (x86-64 port of FuncTest.arm64.s): calls table entries directly, without
#  the SQL engine.
#  One call per line, fields separated by TAB:
#      name  arg  arg ...            scalar call
#      @name arg ... | arg ... | ... aggregate: one step per row, then final
#      %name arg ...                 table-valued function: all its rows
#  Arguments: n (NULL), i:<int>, r:<decimal> (parsed like an SQL literal),
#  t:<hex bytes> (TEXT), x:<hex bytes> (BLOB), j:<hex bytes> (the value of
#  json(TEXT), so it carries the JSON subtype: V_JSON). As in the engine,
#  only SFF_SUBTYPE functions (and SFF_PASS aggregates) get V_JSON
#  arguments; the others, and TVFs, get the plain V_STR.
#  Output, one line per call: "<type>\t<value>" — integer decimal, real
#  as its 16 hex digits of IEEE bits, text/blob as hex — or "ERR\t<message>".
#  A TVF prints "rows\t<n>" then, per row and column, "\t<type>:<value>"
#  (text/blob values cut at 3000 bytes). The arena is reset before each
#  line (the file is first copied out of it).
#  The PHP side of the comparison lives in tests/db/oracle (fnharness.php).
# ============================================================================
.include "laravel.inc"
.include "sqlite.inc"

.equ MAXARGS, 64
.equ MAXROWS, 64

SECTION_CSTRING
.globl _sqlfn_name
_sqlfn_name: .asciz "__sqlfn"
l_noent:     .asciz "no such function or arity"
l_null:      .asciz "null"
l_int:       .asciz "integer"
l_real:      .asciz "real"
l_text:      .asciz "text"
l_blob:      .asciz "blob"
l_err:       .asciz "ERR\t"
l_hex:       .asciz "0123456789abcdef"
l_nl:        .asciz "\n"
l_rows:      .asciz "rows\t"

BSS fnt_args, (MAXARGS * MAXROWS * 24), 3
BSS fnt_nargs, (MAXROWS * 8), 3
BSS fnt_ctx, 128, 3
BSS fnt_out, 65536, 3
BSS fnt_jctx, 128, 3

SECTION_TEXT

# zero 128 bytes at \sym (clobbers r9, r10)
.macro FNT_ZERO128 sym
    LA r9, \sym
    xor r10d, r10d
77: mov qword ptr [r9 + r10], 0
    add r10, 8
    cmp r10, 128
    jl 77b
.endm

# int _sqlfn_command(argc, argv)
#   (arm x19 cursor → rbx, x20 end → r12, x21 line start → r13; the line
#    slice is kept in r14, r15 across _arena_reset)
FN _sqlfn_command
    ENTER
    cmp rdi, 3
    jl 9f
    mov rbx, rsi
    call _sqlt_get                  # phase T: the SQL block (_sql_error(0, …))
    test rax, rax
    jz 9f
    mov rdi, qword ptr [rbx + 16]
    call _file_read_heap            # the heap: the arena is reset for every
    test rax, rax                   # line (phase M: any size, was 4 MiB BSS)
    jz 9f
    mov rbx, rax                    # cursor
    lea r12, [rax + rdx]            # end
1:  cmp rbx, r12
    jae 8f
    mov r13, rbx                    # line start
2:  cmp rbx, r12
    jae 3f
    cmp byte ptr [rbx], 10
    je 3f
    inc rbx
    jmp 2b
3:  mov r14, r13
    mov r15, rbx
    sub r15, r13
    inc rbx
    test r15, r15
    jz 1b
    call _arena_reset
    mov rdi, r14
    mov rsi, r15
    call Lfnt_line
    jmp 1b
8:  xor eax, eax
    LEAVE
9:  mov eax, 1
    LEAVE

# Lfnt_line(ptr, len)
#   arm x19 line / result type → rbx, x20 end / result a → r12,
#   x21 cursor / agg state / result b → r13, x22 name / out buffer → r14,
#   x23 name len / out cursor → r15, x24 kind → [rsp + 8],
#   x25 row → [rsp + 16], x26 arg in row / entry → [rsp + 24],
#   x27 fnt_args / x28 fnt_nargs: reloaded with LA; [sp] rows → [rsp],
#   the REAL bits scratch → [rsp + 32]
.equ LN_ROWS,  0
.equ LN_KIND,  8
.equ LN_ROW,   16
.equ LN_ARG,   24
.equ LN_TMP,   32
.equ LN_ENTRY, LN_ARG

Lfnt_line:
    ENTER 64
    mov rbx, rdi
    lea r12, [rdi + rsi]
    # name: up to the first TAB
    mov r13, rbx
1:  cmp r13, r12
    jae 2f
    cmp byte ptr [r13], 9
    je 2f
    inc r13
    jmp 1b
2:  mov r14, rbx                    # name
    mov r15, r13
    sub r15, rbx                    # name len
    mov qword ptr [rsp + LN_KIND], 0    # aggregate?
    movzx eax, byte ptr [r14]
    cmp al, '@'
    jne 31f
    mov qword ptr [rsp + LN_KIND], 1
    inc r14
    dec r15
31: cmp al, '%'
    jne 3f
    mov qword ptr [rsp + LN_KIND], 2
    inc r14
    dec r15
3:  # parse rows of arguments
    mov qword ptr [rsp + LN_ROW], 0
    mov qword ptr [rsp + LN_ARG], 0
    LA rax, fnt_nargs
    mov qword ptr [rax], 0
4:  cmp r13, r12
    jae 6f
    inc r13                         # skip TAB
    mov r8, r13
5:  cmp r13, r12
    jae 51f
    cmp byte ptr [r13], 9
    je 51f
    inc r13
    jmp 5b
51: # field [r8, r13)
    mov rdx, r13
    sub rdx, r8
    cmp rdx, 1
    jne 52f
    cmp byte ptr [r8], '|'
    jne 52f
    mov rax, qword ptr [rsp + LN_ROW]
    mov rcx, qword ptr [rsp + LN_ARG]
    LA r9, fnt_nargs
    mov qword ptr [r9 + rax * 8], rcx
    inc qword ptr [rsp + LN_ROW]
    mov qword ptr [rsp + LN_ARG], 0
    jmp 4b
52: mov rax, qword ptr [rsp + LN_ROW]
    imul rax, rax, MAXARGS
    add rax, qword ptr [rsp + LN_ARG]
    imul rax, rax, 24
    LA rdi, fnt_args
    add rdi, rax                    # slot
    mov rsi, r8
    call Lfnt_parse_arg
    inc qword ptr [rsp + LN_ARG]
    jmp 4b
6:  cmp qword ptr [rsp + LN_KIND], 1
    je 61f
    mov rax, qword ptr [rsp + LN_ROW]
    mov rcx, qword ptr [rsp + LN_ARG]
    LA r9, fnt_nargs
    mov qword ptr [r9 + rax * 8], rcx
    inc qword ptr [rsp + LN_ROW]    # scalar: one row
    cmp qword ptr [rsp + LN_KIND], 2
    jne 61f
    mov rdi, r14
    mov rsi, r15
    mov rdx, rcx
    call Lfnt_tvf
    LEAVE
61: mov rax, qword ptr [rsp + LN_ROW]
    mov qword ptr [rsp + LN_ROWS], rax  # rows (aggregate: the "|" count)
    # look the function up: exact arity wins over -1
    LA r9, fnt_nargs
    mov rdx, qword ptr [r9]         # arity = args of the first row
    test rax, rax
    jnz 62f
    mov rdx, -2                     # no rows: any aggregate arity
62: mov rdi, r14
    mov rsi, r15
    mov rcx, qword ptr [rsp + LN_KIND]
    call Lfnt_find
    test rax, rax
    jz Lfnt_noent
    mov qword ptr [rsp + LN_ENTRY], rax
    FNT_ZERO128 fnt_ctx
    mov rax, qword ptr [rsp + LN_ENTRY]
    mov qword ptr [r9 + CTX_FUNC], rax
    # the subtypes the engine would pass on
    mov r10, qword ptr [rax + SF_FLAGS]
    mov edi, 1
    cmp qword ptr [rsp + LN_KIND], 0
    je 70f
    mov rdi, qword ptr [rsp + LN_ROWS]  # aggregate: every row
    test r10, SFF_PASS
    jnz 71f
70: test r10, SFF_SUBTYPE
    jnz 71f
    call Lfnt_strip
71: cmp qword ptr [rsp + LN_KIND], 0
    jne 20f
    mov rax, qword ptr [rsp + LN_ENTRY]
    mov r11, qword ptr [rax + SF_FUNC]
    test r11, r11
    jz Lfnt_noent
    LA rdi, fnt_args
    LA rsi, fnt_nargs
    mov rsi, qword ptr [rsi]
    LA rdx, fnt_ctx
    call r11
    jmp 30f
20: mov rax, qword ptr [rsp + LN_ENTRY]
    mov rdi, qword ptr [rax + SF_STATE]
    add rdi, 16
    call _arena_alloc
    mov r13, rax                    # state
    mov rcx, qword ptr [rsp + LN_ENTRY]
    mov rcx, qword ptr [rcx + SF_STATE]
    xor edx, edx
21: cmp rdx, rcx
    jge 22f
    mov byte ptr [r13 + rdx], 0
    inc rdx
    jmp 21b
22: mov qword ptr [rsp + LN_ROW], 0
23: mov rax, qword ptr [rsp + LN_ROW]
    cmp rax, qword ptr [rsp + LN_ROWS]
    jge 25f
    LA r9, fnt_nargs
    mov rdx, qword ptr [r9 + rax * 8]
    mov rdi, r13
    imul rsi, rax, (MAXARGS * 24)
    LA r9, fnt_args
    add rsi, r9
    LA rcx, fnt_ctx
    mov r9, qword ptr [rsp + LN_ENTRY]
    call qword ptr [r9 + SF_STEP]
    inc qword ptr [rsp + LN_ROW]
    jmp 23b
25: mov rdi, r13
    LA rsi, fnt_ctx
    mov r9, qword ptr [rsp + LN_ENTRY]
    call qword ptr [r9 + SF_FINAL]
30: # print the result (or the error)
    LA r9, fnt_ctx
    cmp qword ptr [r9 + CTX_ERR], 0
    jne 40f
    cmp rax, V_JSON                 # (the subtype is not shown)
    jne 301f
    mov eax, V_STR
301:
    mov rbx, rax
    mov r12, rdx
    mov r13, rcx
    LA r14, fnt_out
    mov r15, r14
    LA rsi, l_null
    cmp rbx, V_INT
    jne 31f
    LA rsi, l_int
31: cmp rbx, V_FLOAT
    jne 32f
    LA rsi, l_real
32: cmp rbx, V_STR
    jne 33f
    LA rsi, l_text
33: cmp rbx, V_BLOB
    jne 34f
    LA rsi, l_blob
34: mov rdi, r15
    call _buf_cstr
    mov r15, rax
    mov byte ptr [r15], 9
    inc r15
    cmp rbx, V_INT
    jne 35f
    mov rdi, r15
    mov rsi, r12
    call Lfnt_int
    mov r15, rax
    jmp 39f
35: cmp rbx, V_FLOAT
    jne 36f
    mov rax, r12
    bswap rax
    mov qword ptr [rsp + LN_TMP], rax
    mov rdi, r15
    lea rsi, [rsp + LN_TMP]
    mov edx, 8
    call Lfnt_hex
    mov r15, rax
    jmp 39f
36: cmp rbx, V_STR
    je 37f
    cmp rbx, V_BLOB
    jne 39f
37: mov rdi, r15
    mov rsi, r12
    mov rdx, r13
    mov ecx, 30000
    cmp rdx, rcx
    cmova rdx, rcx
    call Lfnt_hex
    mov r15, rax
39: mov byte ptr [r15], 10
    inc r15
    mov edi, 1
    mov rsi, r14
    mov rdx, r15
    sub rdx, r14
    call _write_all
    LEAVE
40: LA rdi, l_err
    call _print_cstr
    LA r9, fnt_ctx
    mov rdi, qword ptr [r9 + CTX_ERR]
    call _print_cstr
    LA rdi, l_nl
    call _print_cstr
    LEAVE
Lfnt_noent:
    LA rdi, l_err
    call _print_cstr
    LA rdi, l_noent
    call _print_cstr
    LA rdi, l_nl
    call _print_cstr
    LEAVE

# entry Lfnt_find(name, len, argc, aggregate) — argc -2: any arity
#   (arm x19 name → rbx, x20 len → r12, x21 argc → r13, x25 aggregate → r14,
#    x22 -1 candidate → r15, x23 cursor → [rsp], x24 entry name → [rsp + 8])
Lfnt_find:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    xor r15d, r15d                  # -1 candidate
    LA rax, _sql_functions
    mov qword ptr [rsp], rax
1:  mov rax, qword ptr [rsp]
    mov rdi, qword ptr [rax + SF_NAME]
    test rdi, rdi
    jz 5f
    mov qword ptr [rsp + 8], rdi
    test r14, r14
    jz 11f
    cmp qword ptr [rax + SF_STEP], 0
    je 4f
11: call _str_len
    cmp rax, r12
    jne 4f
    mov rdi, qword ptr [rsp + 8]
    mov rsi, rbx
    mov rdx, r12
    call _mem_eq
    test rax, rax
    jz 4f
    mov rax, qword ptr [rsp]
    cmp r13, -2
    je 6f
    mov rcx, qword ptr [rax + SF_NARGS]
    cmp rcx, r13
    je 6f
    cmp rcx, -1
    jne 4f
    mov r15, rax
4:  add qword ptr [rsp], SF_SIZE
    jmp 1b
5:  mov rax, r15
    LEAVE
6:  mov rax, qword ptr [rsp]
    LEAVE

# Lfnt_parse_arg(slot, ptr, len)
#   (arm x19 slot → rbx, x20 ptr → r12, x21 len → r13, x22 type → r14,
#    x23 buffer → r15, x24 index → [rsp], x25 high nibble → [rsp + 8],
#    x26 kind → [rsp + 16])
Lfnt_parse_arg:
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    xor eax, eax
    mov qword ptr [rbx], rax
    mov qword ptr [rbx + 8], rax
    mov qword ptr [rbx + 16], rax
    movzx eax, byte ptr [r12]
    mov qword ptr [rsp + 16], rax   # the kind
    cmp al, 'n'
    je 9f
    add r12, 2
    sub r13, 2
    cmp al, 'i'
    jne 2f
    # signed decimal
    xor r8d, r8d
    xor r9d, r9d
    cmp byte ptr [r12], '-'
    jne 1f
    mov r9d, 1
    inc r12
    dec r13
1:  test r13, r13
    jz 11f
    movzx ecx, byte ptr [r12]
    inc r12
    sub ecx, '0'
    imul r8, r8, 10
    add r8, rcx
    dec r13
    jmp 1b
11: test r9, r9
    jz 12f
    neg r8
12: mov qword ptr [rbx], V_INT
    mov qword ptr [rbx + 8], r8
    jmp 9f
2:  cmp al, 'r'
    jne 3f
    mov rdi, r12
    mov rsi, r13
    call _sqlu_atof
    mov qword ptr [rbx], V_FLOAT
    mov qword ptr [rbx + 8], rax
    jmp 9f
3:  # t: / x: hex bytes
    mov r14d, V_STR
    cmp al, 'x'
    jne 4f
    mov r14d, V_BLOB
4:  mov rdi, r13
    shr rdi, 1
    inc rdi
    call _arena_alloc
    mov r15, rax
    mov qword ptr [rsp], 0
5:  mov rcx, qword ptr [rsp]
    cmp rcx, r13
    jge 6f
    movzx edi, byte ptr [r12 + rcx]
    call Lfnt_nib
    mov qword ptr [rsp + 8], rax
    mov rcx, qword ptr [rsp]
    movzx edi, byte ptr [r12 + rcx + 1]
    call Lfnt_nib
    mov rcx, qword ptr [rsp + 8]
    shl rcx, 4
    or rax, rcx
    mov rcx, qword ptr [rsp]
    shr rcx, 1
    mov byte ptr [r15 + rcx], al
    add qword ptr [rsp], 2
    jmp 5b
6:  mov rcx, r13
    shr rcx, 1
    mov qword ptr [rbx], r14
    mov qword ptr [rbx + 8], r15
    mov qword ptr [rbx + 16], rcx
    cmp qword ptr [rsp + 16], 'j'
    jne 9f
    # j: the value of json(text)
    FNT_ZERO128 fnt_jctx
    mov rdi, rbx
    mov esi, 1
    LA rdx, fnt_jctx
    call _sqlf_json
    mov qword ptr [rbx], rax
    mov qword ptr [rbx + 8], rdx
    mov qword ptr [rbx + 16], rcx
9:  LEAVE

# Lfnt_strip(rows) — leaf: V_JSON → V_STR in the first rows of fnt_args
Lfnt_strip:
    LA r9, fnt_args
    imul r10, rdi, MAXARGS
1:  test r10, r10
    jz 2f
    cmp qword ptr [r9], V_JSON
    jne 11f
    mov qword ptr [r9], V_STR
11: add r9, 24
    dec r10
    jmp 1b
2:  ret

# nibble Lfnt_nib(char) — leaf
Lfnt_nib:
    mov eax, edi
    sub eax, '0'
    cmp eax, 9
    jbe 1f
    sub eax, ('a' - '0' - 10)
1:  and eax, 15
    ret

# end Lfnt_hex(dst, src, n) — leaf
Lfnt_hex:
    LA r9, l_hex
1:  test rdx, rdx
    jz 2f
    movzx eax, byte ptr [rsi]
    inc rsi
    mov ecx, eax
    shr ecx, 4
    movzx ecx, byte ptr [r9 + rcx]
    mov byte ptr [rdi], cl
    and eax, 15
    movzx eax, byte ptr [r9 + rax]
    mov byte ptr [rdi + 1], al
    add rdi, 2
    dec rdx
    jmp 1b
2:  mov rax, rdi
    ret

# end Lfnt_int(dst, int) — leaf
Lfnt_int:
    sub rsp, 32
    mov rax, rsi
    test rax, rax
    jns 1f
    mov byte ptr [rdi], '-'
    inc rdi
    neg rax
1:  lea r11, [rsp + 32]
    mov r8d, 10
2:  xor edx, edx
    div r8
    add dl, '0'
    dec r11
    mov byte ptr [r11], dl
    test rax, rax
    jnz 2b
    lea r8, [rsp + 32]
3:  cmp r11, r8
    jae 4f
    mov cl, byte ptr [r11]
    inc r11
    mov byte ptr [rdi], cl
    inc rdi
    jmp 3b
4:  mov rax, rdi
    add rsp, 32
    ret

# Lfnt_tvf(name, len, argc) — run a table-valued function on fnt_args and
# print its rows
#   (arm x19 name → rbx, x20 len → r12, x21 argc → r13, x22 entry → r14,
#    x24 rowset → r15, x23 entry name → [rsp], x25 fnt_out → [rsp + 8],
#    x26 row → [rsp + 16], x27 slots → [rsp + 24], x28 column → [rsp + 32],
#    the output cursor (arm x0) → [rsp + 40])
Lfnt_tvf:
    ENTER 48
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    LA r14, _sql_tvfs
1:  mov rdi, qword ptr [r14 + TVF_NAME]
    test rdi, rdi
    jz 8f
    mov qword ptr [rsp], rdi
    call _str_len
    cmp rax, r12
    jne 2f
    mov rdi, qword ptr [rsp]
    mov rsi, rbx
    mov rdx, r12
    call _mem_eq
    test rax, rax
    jnz 3f
2:  add r14, TVF_SIZE
    jmp 1b
3:  cmp r13, qword ptr [r14 + TVF_MIN]
    jl 8f
    cmp r13, qword ptr [r14 + TVF_MAX]
    jg 8f
    FNT_ZERO128 fnt_ctx
    mov edi, 1
    call Lfnt_strip
    LA rdi, fnt_args
    mov rsi, r13
    LA rdx, fnt_ctx
    call qword ptr [r14 + TVF_FUNC]
    mov r15, rax                    # rowset
    LA r9, fnt_ctx
    cmp qword ptr [r9 + CTX_ERR], 0
    jne 7f
    test r15, r15
    jz 8f
    # "rows\t<n>"
    LA rdi, fnt_out
    mov qword ptr [rsp + 8], rdi
    LA rsi, l_rows
    call _buf_cstr
    mov rdi, rax
    mov rsi, qword ptr [r15 + RS_N]
    call Lfnt_int
    mov qword ptr [rsp + 40], rax
    mov qword ptr [rsp + 16], 0     # row
5:  mov rax, qword ptr [rsp + 16]
    cmp rax, qword ptr [r15 + RS_N]
    jge 6f
    mov r9, qword ptr [r15 + RS_ROWS]
    mov r9, qword ptr [r9 + rax * 8]
    mov qword ptr [rsp + 24], r9    # slots
    mov qword ptr [rsp + 32], 0     # column
51: mov rax, qword ptr [rsp + 32]
    cmp rax, qword ptr [r15 + RS_NCOL]
    jge 52f
    mov rdi, qword ptr [rsp + 40]
    mov byte ptr [rdi], 9
    inc rdi
    imul rsi, rax, 24
    add rsi, qword ptr [rsp + 24]
    call Lfnt_fmt
    mov qword ptr [rsp + 40], rax
    inc qword ptr [rsp + 32]
    jmp 51b
52: # flush
    mov edi, 1
    mov rsi, qword ptr [rsp + 8]
    mov rdx, qword ptr [rsp + 40]
    sub rdx, rsi
    call _write_all
    mov rax, qword ptr [rsp + 8]
    mov qword ptr [rsp + 40], rax
    inc qword ptr [rsp + 16]
    jmp 5b
6:  mov rdx, qword ptr [rsp + 40]
    mov byte ptr [rdx], 10
    inc rdx
    mov edi, 1
    mov rsi, qword ptr [rsp + 8]
    sub rdx, rsi
    call _write_all
    LEAVE
7:  LA rdi, l_err
    call _print_cstr
    LA r9, fnt_ctx
    mov rdi, qword ptr [r9 + CTX_ERR]
    call _print_cstr
    LA rdi, l_nl
    call _print_cstr
    LEAVE
8:  LA rdi, l_err
    call _print_cstr
    LA rdi, l_noent
    call _print_cstr
    LA rdi, l_nl
    call _print_cstr
    LEAVE

# end Lfnt_fmt(dst, slot*) — "<type>:<value>"
#   (arm x19 dst → rbx, x20 slot → r12, x21 type → r13, x22 a → r14,
#    x23 b → r15; the REAL bits scratch → [rsp])
Lfnt_fmt:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, qword ptr [r12]
    mov r14, qword ptr [r12 + 8]
    mov r15, qword ptr [r12 + 16]
    cmp r13, V_JSON                 # (the subtype is not shown)
    jne 0f
    mov r13d, V_STR
0:  LA rsi, l_null
    cmp r13, V_INT
    jne 1f
    LA rsi, l_int
1:  cmp r13, V_FLOAT
    jne 2f
    LA rsi, l_real
2:  cmp r13, V_STR
    jne 3f
    LA rsi, l_text
3:  cmp r13, V_BLOB
    jne 4f
    LA rsi, l_blob
4:  mov rdi, rbx
    call _buf_cstr
    mov byte ptr [rax], ':'
    lea rdi, [rax + 1]
    cmp r13, V_INT
    jne 5f
    mov rsi, r14
    call Lfnt_int
    jmp 9f
5:  cmp r13, V_FLOAT
    jne 6f
    mov rax, r14
    bswap rax
    mov qword ptr [rsp], rax
    mov rsi, rsp
    mov edx, 8
    call Lfnt_hex
    jmp 9f
6:  mov rax, rdi                    # NULL: the end is after the ':'
    cmp r13, V_STR
    je 7f
    cmp r13, V_BLOB
    jne 9f
7:  mov rsi, r14
    mov rdx, r15
    mov ecx, 3000
    cmp rdx, rcx
    cmova rdx, rcx
    call Lfnt_hex
9:  LEAVE
