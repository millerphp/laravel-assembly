# ============================================================================
#  SQL function library — JSON1 (x86-64 port of FuncJson.arm64.s): SQLite
#  3.45.2's json.c, ported routine by routine (comments name the C function
#  mirrored). 3.45 is the JSONB-based design: text is parsed into the
#  internal JSONB blob (jsonTranslateTextToBlob, JSON5 accepted), lookups /
#  edits work on the blob (jsonLookupStep, jsonBlobEdit, jsonMergePatch),
#  output is rendered by jsonTranslateBlobToText / jsonReturnFromBlob. The
#  jsonb_* functions, the parse cache (results are the same without it) and
#  json_parse (debug) are not ported. A BLOB argument that looks like JSONB
#  is used as JSONB, as in the C (jsonFuncArgMightBeBinary /
#  jsonArgIsJsonb); other BLOBs are read as text (json_*) or rejected ("JSON
#  cannot hold BLOB values") where the C does so.
#
#  Contract: framework/View/ENGINE.md, "SQL engine" → "Function library".
#    scalars    (t,a,b) _sqlf_json_*(argv, argc, ctx)       rdi, rsi, rdx →
#                                                           rax, rdx, rcx
#    aggregates rax step(state, argv, argc, ctx) / (t,a,b) final(state, ctx),
#               state = a JsonString (JS_SIZE zeroed bytes)
#    TVFs       ROWSET* _sqltvf_json_each / _sqltvf_json_tree(argv, argc, ctx)
#
#  JSON SUBTYPE (sqlite3_result_subtype 'J'): a JSON text result is V_JSON
#  (V_STR | VF_JSON, sqlite.inc) instead of V_STR. The SFF_SUBTYPE functions
#  (json_array, json_object, json_quote, json_insert / replace / set,
#  json_group_array / object) may get V_JSON arguments — read as TEXT
#  everywhere, and as JSON (not quoted) where the C checks the subtype:
#  jsonAppendSqlValue (Ljs_sqlvalue) and jsonFunctionArgToBlob. Every other
#  function gets plain V_STR arguments (the engine strips the subtype).
#
#  Register mapping (as the arm64 file): arguments x0..x5 → rdi, rsi, rdx,
#  rcx, r8, r9; results x0, x1, x2 → rax, rdx, rcx; callee-saved x19..x23 →
#  rbx, r12, r13, r14, r15; x24..x28 → the ENTER 40 locals [rbp + S24] ..
#  [rbp + S28] (the frame of a routine, the arm `sub sp, sp, #N` area, sits
#  below them at [rsp]). Leaf helpers state the registers they clobber.
#  The recursive routines (text → blob, blob → text, validity check, lookup,
#  merge patch) recurse up to JSON_MAX_DEPTH (1000) levels: frames are small.
# ============================================================================
.include "laravel.inc"
.include "mem.inc"
.include "sqlite.inc"

# the arm64 x24..x28 (ENTER 40 locals, rbp-relative so that rsp may move)
.equ S24, -56
.equ S25, -64
.equ S26, -72
.equ S27, -80
.equ S28, -88

# JSONB element types
.equ JSONB_NULL,    0
.equ JSONB_TRUE,    1
.equ JSONB_FALSE,   2
.equ JSONB_INT,     3
.equ JSONB_INT5,    4
.equ JSONB_FLOAT,   5
.equ JSONB_FLOAT5,  6
.equ JSONB_TEXT,    7
.equ JSONB_TEXTJ,   8
.equ JSONB_TEXT5,   9
.equ JSONB_TEXTRAW, 10
.equ JSONB_ARRAY,   11
.equ JSONB_OBJECT,  12

.equ JSON_MAX_DEPTH,    1000
.equ JSON_INVALID_CHAR, 0x99999

# jsonLookupStep errors (u32): ISERROR(x) = x >= PATHERROR
.equ LOOKUP_ERROR,     0xffffffff
.equ LOOKUP_NOTFOUND,  0xfffffffe
.equ LOOKUP_PATHERROR, 0xfffffffd

.equ JEDIT_DEL,  1
.equ JEDIT_REPL, 2
.equ JEDIT_INS,  3
.equ JEDIT_SET,  4

# function flags (sqlite3_user_data)
.equ JSON_JSON,   1
.equ JSON_SQL,    2
.equ JSON_ABPATH, 3

# jsonParseFuncArg flags
.equ JSON_EDITABLE,  1
.equ JSON_KEEPERROR, 2

# jsonMergePatch results
.equ JSON_MERGE_OK,        0
.equ JSON_MERGE_BADTARGET, 1
.equ JSON_MERGE_BADPATCH,  2
.equ JSON_MERGE_OOM,       3

# characters awkward to write as literals
.equ C_DQ, 0x22
.equ C_SQ, 0x27
.equ C_BS, 0x5c

# JsonParse (64-bit fields; the C's u32 offsets fit)
.equ JP_BLOB,   0           /* aBlob */
.equ JP_NBLOB,  8           /* nBlob */
.equ JP_NALLOC, 16          /* nBlobAlloc: 0 = aBlob is external */
.equ JP_JSON,   24          /* zJson, NUL-terminated (+ zero padding) */
.equ JP_NJSON,  32
.equ JP_IERR,   40
.equ JP_DEPTH,  48
.equ JP_NERR,   56
.equ JP_OOM,    64
.equ JP_NONSTD, 72          /* hasNonstd */
.equ JP_EEDIT,  80
.equ JP_DELTA,  88          /* signed */
.equ JP_NINS,   96
.equ JP_ILABEL, 104
.equ JP_AINS,   112
.equ JP_SIZE,   128

# JsonString: zBuf has 16 bytes of room in front (for the JSON tag)
.equ JS_BUF,   0
.equ JS_USED,  8
.equ JS_ALLOC, 16
.equ JS_ERR,   24           /* JSTRING_* */
.equ JS_CTX,   32
.equ JS_INIT,  40           /* aggregates: 1 once initialized */
.equ JS_SIZE,  48
.equ JSTRING_OOM,       1
.equ JSTRING_MALFORMED, 2
.equ JSTRING_ERR,       4

SECTION_CONST
.p2align 3
# sqlite3CtypeMap: 0x01 space, 0x02 alpha, 0x04 digit, 0x08 xdigit,
# 0x20 lower, 0x40 $ _ and >= 0x80, 0x80 quote
l_jctype:
    .byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x01, 0x01, 0x01, 0x01, 0x00, 0x00
    .byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    .byte 0x01, 0x00, 0x80, 0x00, 0x40, 0x00, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    .byte 0x0c, 0x0c, 0x0c, 0x0c, 0x0c, 0x0c, 0x0c, 0x0c, 0x0c, 0x0c, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    .byte 0x00, 0x0a, 0x0a, 0x0a, 0x0a, 0x0a, 0x0a, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02
    .byte 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x02, 0x80, 0x00, 0x00, 0x00, 0x40
    .byte 0x80, 0x2a, 0x2a, 0x2a, 0x2a, 0x2a, 0x2a, 0x22, 0x22, 0x22, 0x22, 0x22, 0x22, 0x22, 0x22, 0x22
    .byte 0x22, 0x22, 0x22, 0x22, 0x22, 0x22, 0x22, 0x22, 0x22, 0x22, 0x22, 0x00, 0x00, 0x00, 0x00, 0x00
    .byte 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40
    .byte 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40
    .byte 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40
    .byte 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40
    .byte 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40
    .byte 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40
    .byte 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40
    .byte 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40, 0x40
l_jisok:
    .byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    .byte 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
    .byte 0x01, 0x01, 0x00, 0x01, 0x01, 0x01, 0x01, 0x00, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01
    .byte 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01
    .byte 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01
    .byte 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x00, 0x01, 0x01, 0x01
    .byte 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01
    .byte 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01
    .byte 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01
    .byte 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01
    .byte 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01
    .byte 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01
    .byte 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01
    .byte 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01
    .byte 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01
    .byte 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01
# jsonbType[] names, 8 bytes each (NUL padded)
l_jtypes:
    .ascii "null\0\0\0\0"
    .ascii "true\0\0\0\0"
    .ascii "false\0\0\0"
    .ascii "integer\0"
    .ascii "integer\0"
    .ascii "real\0\0\0\0"
    .ascii "real\0\0\0\0"
    .ascii "text\0\0\0\0"
    .ascii "text\0\0\0\0"
    .ascii "text\0\0\0\0"
    .ascii "text\0\0\0\0"
    .ascii "array\0\0\0"
    .ascii "object\0\0"
    .ascii "\0\0\0\0\0\0\0\0"
    .ascii "\0\0\0\0\0\0\0\0"
    .ascii "\0\0\0\0\0\0\0\0"
# jsonAppendString's aSpecial[]
l_jspecial:
    .byte 0, 0, 0, 0, 0, 0, 0, 0, 0x62, 0x74, 0x6e, 0, 0x66, 0x72, 0, 0
    .byte 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
l_jnullblob:  .byte JSONB_NULL                    # jsonFunctionArgToBlob aNull[]
l_jemptyobj:  .byte JSONB_ARRAY, JSONB_OBJECT     # jsonCreateEditSubstructure
l_jesc_dq:    .byte C_BS, C_DQ                    # \"
l_jesc_u0009: .byte C_BS
              .ascii "u0009"
l_jesc_u0000: .byte C_BS
              .ascii "u0000"
l_jesc_u00:   .byte C_BS
              .ascii "u00"
l_jdq_dot:    .byte 0x2e, C_DQ                    # ."

SECTION_CSTRING
l_jhex:       .asciz "0123456789abcdef"
l_jnull:      .asciz "null"
l_jtrue:      .asciz "true"
l_jfalse:     .asciz "false"
l_j9e999:     .asciz "9e999"
l_jm9e999:    .asciz "-9e999"
l_j90e999:    .asciz "9.0e999"
l_jinf:       .asciz "inf"
l_jinfinity:  .asciz "infinity"
l_jinity:     .asciz "inity"
l_jnan:       .asciz "nan"
l_jqnan:      .asciz "qnan"
l_jsnan:      .asciz "snan"
l_jdollar:    .asciz "$"
l_jat:        .asciz "@"
l_jempty_arr: .asciz "[]"
l_jempty_obj: .asciz "{}"
l_jpow63:     .asciz "922337203685477580"
l_jspn:       .asciz "+- \n\t0123456789"
l_jesc_set:   .asciz "\"\\/bfnrt"
l_jmalformed: .asciz "malformed JSON"
l_jblobval:   .asciz "JSON cannot hold BLOB values"
l_jnomem:     .asciz "out of memory"
l_jtoobig:    .asciz "string or blob too big"
l_jbadpath:   .asciz "bad JSON path: "
l_jodd_ins:   .asciz "json_insert() needs an odd number of arguments"
l_jodd_rep:   .asciz "json_replace() needs an odd number of arguments"
l_jodd_set:   .asciz "json_set() needs an odd number of arguments"
l_jobj_even:  .asciz "json_object() requires an even number of arguments"
l_jobj_text:  .asciz "json_object() labels must be TEXT"
l_jvalid_flg: .asciz "FLAGS parameter to json_valid() must be between 1 and 15"

SECTION_TEXT

# ===========================================================================
#  small leaf helpers
# ===========================================================================

# Lmemcpy(dst, src, n) — forward byte copy (also fine when dst < src);
# clobbers rax, rcx only (rdi, rsi, rdx kept)
Lmemcpy:
    xor ecx, ecx
1:  cmp rcx, rdx
    jae 2f
    movzx eax, byte ptr [rsi + rcx]
    mov byte ptr [rdi + rcx], al
    inc rcx
    jmp 1b
2:  ret

# Lmemmove(dst, src, n) — clobbers rax, rcx only
Lmemmove:
    cmp rdi, rsi
    jbe Lmemcpy
    mov rcx, rdx
1:  test rcx, rcx
    jz 2f
    dec rcx
    movzx eax, byte ptr [rsi + rcx]
    mov byte ptr [rdi + rcx], al
    jmp 1b
2:  ret

# len Lstrlen(z) — clobbers rax, rcx
Lstrlen:
    mov rcx, rdi
1:  cmp byte ptr [rcx], 0
    je 2f
    inc rcx
    jmp 1b
2:  mov rax, rcx
    sub rax, rdi
    ret

# 1/0 Lstrneq(z, lit, n) — strncmp(z, lit, n)==0 (lit has no NUL in n);
# clobbers rax, rcx, r8
Lstrneq:
    xor ecx, ecx
1:  cmp rcx, rdx
    jae 2f
    movzx eax, byte ptr [rdi + rcx]
    movzx r8d, byte ptr [rsi + rcx]
    cmp eax, r8d
    jne 3f
    inc rcx
    jmp 1b
2:  mov eax, 1
    ret
3:  xor eax, eax
    ret

# 1/0 Lstrnieq(z, lit, n) — sqlite3StrNICmp(z, lit, n)==0, lit lower-case;
# clobbers rax, rcx, r8, r9
Lstrnieq:
    xor ecx, ecx
1:  cmp rcx, rdx
    jae 2f
    movzx eax, byte ptr [rdi + rcx]
    lea r9d, [eax - 'A']
    cmp r9d, 25
    ja 11f
    add eax, 32
11: movzx r8d, byte ptr [rsi + rcx]
    cmp eax, r8d
    jne 3f
    inc rcx
    jmp 1b
2:  mov eax, 1
    ret
3:  xor eax, eax
    ret

# n Lspn(z) — strspn(z, " \t\n\r"); clobbers rax, rcx
Lspn:
    xor eax, eax
1:  movzx ecx, byte ptr [rdi + rax]
    cmp ecx, 0x20
    je 2f
    cmp ecx, 0x09
    je 2f
    cmp ecx, 0x0a
    je 2f
    cmp ecx, 0x0d
    jne 3f
2:  inc rax
    jmp 1b
3:  ret

# jump to \lbl when the 32-bit register \r is a jsonIsspace() byte
# (\t \n \r space) / is not one
.macro IFSPACE r, lbl
    cmp \r, 0x20
    je \lbl
    cmp \r, 0x09
    je \lbl
    cmp \r, 0x0a
    je \lbl
    cmp \r, 0x0d
    je \lbl
.endm
.macro IFNSPACE r, lbl
    cmp \r, 0x20
    je .Lns\@
    cmp \r, 0x09
    je .Lns\@
    cmp \r, 0x0a
    je .Lns\@
    cmp \r, 0x0d
    jne \lbl
.Lns\@:
.endm

# flags: be (unsigned <=) when the 32-bit \rc is an ASCII digit (\rt = rc-'0')
.macro ISDIGIT rc, rt
    lea \rt, [\rc - '0']
    cmp \rt, 9
.endm

# \rt (32-bit) = sqlite3CtypeMap[\rx] (\rx a 64-bit byte value); clobbers r11
.macro CTYPE rt, rx
    lea r11, [rip + l_jctype]
    movzx \rt, byte ptr [r11 + \rx]
.endm

# 1/0 Lis2hex(z) — jsonIs2Hex; clobbers rax, rcx, r11
Lis2hex:
    lea r11, [rip + l_jctype]
    movzx ecx, byte ptr [rdi]
    test byte ptr [r11 + rcx], 8
    jz 1f
    movzx ecx, byte ptr [rdi + 1]
    test byte ptr [r11 + rcx], 8
    jz 1f
    mov eax, 1
    ret
1:  xor eax, eax
    ret

# 1/0 Lis4hex(z) — jsonIs4Hex; clobbers rax, rcx, r8, r11
Lis4hex:
    lea r11, [rip + l_jctype]
    xor r8d, r8d
1:  movzx ecx, byte ptr [rdi + r8]
    test byte ptr [r11 + rcx], 8
    jz 2f
    inc r8
    cmp r8, 4
    jb 1b
    mov eax, 1
    ret
2:  xor eax, eax
    ret

# 1/0 Lis4hexB(z) — jsonIs4HexB: z[0]=='u' and 4 hex digits follow;
# clobbers rax, rcx, r8, r11 (and rdi)
Lis4hexB:
    cmp byte ptr [rdi], 'u'
    jne 1f
    inc rdi
    jmp Lis4hex
1:  xor eax, eax
    ret

# \rd = jsonHexToInt(\rs) (valid hex digit assumed; 64-bit regs, rd != rs)
.macro HEXVAL rd, rs
    mov \rd, \rs
    shr \rd, 6
    and \rd, 1
    lea \rd, [\rd + \rd * 8]
    add \rd, \rs
    and \rd, 0xf
.endm

# (cp, size) Lutf8_read_limited(z, n) — sqlite3Utf8ReadLimited (n > 0);
# rax = cp, rdx = size; clobbers rcx, r8, rsi
Lutf8_read_limited:
    movzx eax, byte ptr [rdi]
    mov edx, 1
    cmp eax, 0xc0
    jb 9f
    # sqlite3Utf8Trans1[c-0xc0]
    mov ecx, 0x1f
    cmp eax, 0xe0
    jb 4f
    mov ecx, 0x0f
    cmp eax, 0xf0
    jb 4f
    mov ecx, 0x07
    cmp eax, 0xf8
    jb 4f
    mov ecx, 0x03
    cmp eax, 0xfc
    jb 4f
    mov ecx, 0x01
    cmp eax, 0xfe
    jb 4f
    xor ecx, ecx
4:  and eax, ecx
    mov ecx, 4
    cmp rsi, rcx
    cmovg rsi, rcx
5:  cmp rdx, rsi
    jge 9f
    movzx ecx, byte ptr [rdi + rdx]
    mov r8d, ecx
    and r8d, 0xc0
    cmp r8d, 0x80
    jne 9f
    and ecx, 0x3f
    shl eax, 6
    add eax, ecx
    inc rdx
    jmp 5b
9:  ret

# end Lu64_dec(dst, u) — unsigned decimal ("%llu"), returns the end;
# clobbers rax, rcx, rdx, rsi, rdi, r8, r9
Lu64_dec:
    sub rsp, 40
    lea r8, [rsp + 32]
    mov rax, rsi
    mov ecx, 10
1:  xor edx, edx
    div rcx
    add dl, '0'
    dec r8
    mov byte ptr [r8], dl
    test rax, rax
    jnz 1b
    lea r9, [rsp + 32]
2:  cmp r8, r9
    jae 3f
    movzx ecx, byte ptr [r8]
    mov byte ptr [rdi], cl
    inc r8
    inc rdi
    jmp 2b
3:  mov rax, rdi
    add rsp, 40
    ret

# end Li64_dec(dst, i) — signed decimal ("%lld"); clobbers as Lu64_dec
Li64_dec:
    test rsi, rsi
    jns Lu64_dec
    mov byte ptr [rdi], '-'
    inc rdi
    neg rsi
    jmp Lu64_dec

# ===========================================================================
#  memory, errors, the JSON subtype
# ===========================================================================

# Lnomem(ctx) — sqlite3_result_error_nomem
Lnomem:
    push rbx                        # rbx = ctx (arm x19)
    push r12                        # r12 = the message (x20)
    sub rsp, 8
    mov rbx, rdi
    call _arena_error               # past MEMORY_ITEM_MAX: "string or blob too big"
    lea r12, [rip + l_jnomem]
    cmp rax, MEM_E_ITEM
    jne 2f
    lea r12, [rip + l_jtoobig]
2:  mov rdi, rbx
    mov rsi, r12
    call _sql_error
    test rbx, rbx
    jz 1f
    cmp qword ptr [rbx + CTX_ERR], r12
    jne 1f
    mov eax, SQ_NOMEM
    lea rcx, [rip + l_jnomem]
    cmp r12, rcx
    je 3f
    mov eax, SQ_TOOBIG
3:  mov qword ptr [rbx + CTX_ERRCODE], rax
1:  add rsp, 8
    pop r12
    pop rbx
    ret

# Lmalformed(ctx) — sqlite3_result_error(ctx, "malformed JSON")
Lmalformed:
    lea rsi, [rip + l_jmalformed]
    jmp _sql_error

# cstr Ldup(ptr, len, ctx) — NUL-terminated arena copy with 8 zero bytes of
# padding (the C parsers read a few bytes past a NUL); 0 + error on OOM
Ldup:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    lea rdi, [r12 + 8]
    call _arena_alloc
    test rax, rax
    jz 8f
    mov r14, rax
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r12
    call Lmemcpy
    xor ecx, ecx
    mov qword ptr [r14 + r12], rcx
    mov qword ptr [r14 + r12 + 8], rcx
    mov rax, r14
    LEAVE
8:  mov rdi, r13
    call Lnomem
    xor eax, eax
    LEAVE

# cstr Lpath_text(slot*, ctx) — sqlite3_value_text as a C string; 0 for NULL
# (or out of memory)
Lpath_text:
    ENTER
    mov rbx, rsi
    call _sqlu_text
    test rcx, rcx
    jnz 8f
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rbx
    call Ldup
    LEAVE
8:  xor eax, eax
    LEAVE

# Lbad_path(ctx, zPath) — jsonBadPathError: "bad JSON path: %Q"
Lbad_path:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov rdi, rsi
    call Lstrlen
    mov r13, rax
    lea rdi, [r13 * 2 + 24]
    call _arena_alloc
    test rax, rax
    jz 8f
    mov r14, rax
    mov rdi, rax
    lea rsi, [rip + l_jbadpath]
    mov edx, 15
    call Lmemcpy
    lea r8, [r14 + 15]
    mov byte ptr [r8], C_SQ
    inc r8
    xor ecx, ecx
1:  cmp rcx, r13
    jae 2f
    movzx eax, byte ptr [r12 + rcx]
    mov byte ptr [r8], al
    inc r8
    cmp eax, C_SQ
    jne 11f
    mov byte ptr [r8], al
    inc r8
11: inc rcx
    jmp 1b
2:  mov byte ptr [r8], C_SQ
    mov byte ptr [r8 + 1], 0
    mov rdi, rbx
    mov rsi, r14
    call _sql_error
    LEAVE
8:  mov rdi, rbx
    call Lnomem
    LEAVE

# ===========================================================================
#  JsonString
# ===========================================================================

# Ljs_init(js, ctx) — jsonStringInit (leaf; clobbers rax)
Ljs_init:
    xor eax, eax
    mov qword ptr [rdi + JS_BUF], rax
    mov qword ptr [rdi + JS_USED], rax
    mov qword ptr [rdi + JS_ALLOC], rax
    mov qword ptr [rdi + JS_ERR], rax
    mov qword ptr [rdi + JS_CTX], rsi
    mov qword ptr [rdi + JS_INIT], 1
    ret

# 0/1 Ljs_grow(js, N) — jsonStringGrow (1 = failed)
Ljs_grow:
    push rbx                        # js (x19)
    push r12                        # new size (x20)
    push r13                        # new buffer (x21)
    mov rbx, rdi
    cmp qword ptr [rbx + JS_ERR], 0
    jne 8f
    mov rax, qword ptr [rbx + JS_ALLOC]
    cmp rsi, rax
    jae 1f
    mov rdi, rax                    # 2 alloc, kept under MEMORY_ITEM_MAX
    add rsi, rax
    call _mem_grow
    mov r12, rax
    jmp 2f
1:  lea r12, [rax + rsi + 10]
2:  cmp r12, 100
    jae 3f
    mov r12d, 100
3:  lea rdi, [r12 + 1]
    call _arena_alloc
    test rax, rax
    jz 7f
    mov r13, rax
    mov rsi, qword ptr [rbx + JS_BUF]
    mov rdx, qword ptr [rbx + JS_USED]
    test rsi, rsi
    jz 4f
    mov rdi, rax
    call Lmemcpy
4:  mov qword ptr [rbx + JS_BUF], r13
    mov qword ptr [rbx + JS_ALLOC], r12
    xor eax, eax
    jmp 9f
7:  or qword ptr [rbx + JS_ERR], JSTRING_OOM
    mov rdi, qword ptr [rbx + JS_CTX]
    test rdi, rdi
    jz 71f
    call Lnomem
71: xor eax, eax
    mov qword ptr [rbx + JS_BUF], rax
    mov qword ptr [rbx + JS_USED], rax
    mov qword ptr [rbx + JS_ALLOC], rax
8:  mov eax, 1
9:  pop r13
    pop r12
    pop rbx
    ret

# Ljs_raw(js, ptr, n) — jsonAppendRaw
Ljs_raw:
    test rdx, rdx
    jz 9f
    push rbx                        # js (x19)
    push r12                        # ptr (x20)
    push r13                        # n (x21)
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rax, qword ptr [rbx + JS_USED]
    add rax, r13
    cmp rax, qword ptr [rbx + JS_ALLOC]
    jb 1f
    mov rsi, r13
    call Ljs_grow
    test rax, rax
    jnz 8f
1:  mov rdi, qword ptr [rbx + JS_BUF]
    add rdi, qword ptr [rbx + JS_USED]
    mov rsi, r12
    mov rdx, r13
    call Lmemcpy
    add qword ptr [rbx + JS_USED], r13
8:  pop r13
    pop r12
    pop rbx
9:  ret

# Ljs_cstr(js, cstr) — append a C string
Ljs_cstr:
    push rdi
    push rsi
    mov rdi, rsi
    call Lstrlen
    mov rdx, rax
    pop rsi
    pop rdi
    jmp Ljs_raw

# Ljs_char(js, c) — jsonAppendChar
Ljs_char:
    mov rax, qword ptr [rdi + JS_BUF]
    mov rcx, qword ptr [rdi + JS_USED]
    cmp rcx, qword ptr [rdi + JS_ALLOC]
    jae 1f
    mov byte ptr [rax + rcx], sil
    inc rcx
    mov qword ptr [rdi + JS_USED], rcx
    ret
1:  push rbx                        # js (x19)
    push r12                        # c (x20)
    sub rsp, 8
    mov rbx, rdi
    mov r12, rsi
    mov esi, 1
    call Ljs_grow
    test rax, rax
    jnz 2f
    mov rax, qword ptr [rbx + JS_BUF]
    mov rcx, qword ptr [rbx + JS_USED]
    mov byte ptr [rax + rcx], r12b
    inc rcx
    mov qword ptr [rbx + JS_USED], rcx
2:  add rsp, 8
    pop r12
    pop rbx
    ret

# Ljs_trim1(js) — jsonStringTrimOneChar (leaf)
Ljs_trim1:
    cmp qword ptr [rdi + JS_ERR], 0
    jne 1f
    dec qword ptr [rdi + JS_USED]
1:  ret

# Ljs_sep(js) — jsonAppendSeparator
Ljs_sep:
    mov rax, qword ptr [rdi + JS_BUF]
    mov rcx, qword ptr [rdi + JS_USED]
    test rcx, rcx
    jz 1f
    movzx eax, byte ptr [rax + rcx - 1]
    cmp eax, '['
    je 1f
    cmp eax, '{'
    je 1f
    mov esi, ','
    jmp Ljs_char
1:  ret

# Ljs_string(js, z, N) — jsonAppendString: "..." with JSON escapes; z==0
# appends nothing. x24 (the character) → [rbp + S24]
Ljs_string:
    test rsi, rsi
    jz 9f
    ENTER 40
    mov rbx, rdi
    mov r12, rsi                    # z
    mov r13, rdx                    # N (remaining)
    mov rax, qword ptr [rbx + JS_USED]
    lea rax, [rax + r13 + 2]
    cmp rax, qword ptr [rbx + JS_ALLOC]
    jb 1f
    lea rsi, [r13 + 2]
    call Ljs_grow
    test rax, rax
    jnz 99f
1:  mov rax, qword ptr [rbx + JS_BUF]
    mov rcx, qword ptr [rbx + JS_USED]
    mov byte ptr [rax + rcx], C_DQ
    inc qword ptr [rbx + JS_USED]
    lea r14, [rip + l_jisok]
2:  xor r15d, r15d                  # k: run of characters needing no escape
3:  cmp r15, r13
    jae 4f
    movzx eax, byte ptr [r12 + r15]
    cmp byte ptr [r14 + rax], 0
    je 4f
    inc r15
    jmp 3b
4:  test r15, r15
    jz 5f
    mov rdi, qword ptr [rbx + JS_BUF]
    add rdi, qword ptr [rbx + JS_USED]
    mov rsi, r12
    mov rdx, r15
    call Lmemcpy
    add qword ptr [rbx + JS_USED], r15
    add r12, r15
    sub r13, r15
5:  test r13, r13
    jz 50f
    movzx eax, byte ptr [r12]
    mov qword ptr [rbp + S24], rax
    cmp eax, C_DQ
    je 6f
    cmp eax, C_BS
    je 6f
    cmp eax, C_SQ
    jne 7f
    mov rcx, qword ptr [rbx + JS_BUF]
    mov rdx, qword ptr [rbx + JS_USED]
    mov byte ptr [rcx + rdx], al
    inc qword ptr [rbx + JS_USED]
    jmp 8f
6:  mov rax, qword ptr [rbx + JS_USED]
    lea rax, [rax + r13 + 3]
    cmp rax, qword ptr [rbx + JS_ALLOC]
    jbe 61f
    mov rdi, rbx
    lea rsi, [r13 + 3]
    call Ljs_grow
    test rax, rax
    jnz 99f
61: mov rcx, qword ptr [rbx + JS_BUF]
    mov rdx, qword ptr [rbx + JS_USED]
    mov byte ptr [rcx + rdx], C_BS
    mov rax, qword ptr [rbp + S24]
    mov byte ptr [rcx + rdx + 1], al
    add rdx, 2
    mov qword ptr [rbx + JS_USED], rdx
    jmp 8f
7:  lea rcx, [rip + l_jspecial]
    movzx ecx, byte ptr [rcx + rax]
    test ecx, ecx
    jz 71f
    mov qword ptr [rbp + S24], rcx
    jmp 6b
71: mov rax, qword ptr [rbx + JS_USED]
    lea rax, [rax + r13 + 7]
    cmp rax, qword ptr [rbx + JS_ALLOC]
    jbe 72f
    mov rdi, rbx
    lea rsi, [r13 + 7]
    call Ljs_grow
    test rax, rax
    jnz 99f
72: mov rcx, qword ptr [rbx + JS_BUF]
    add rcx, qword ptr [rbx + JS_USED]
    mov byte ptr [rcx], C_BS
    mov byte ptr [rcx + 1], 'u'
    mov byte ptr [rcx + 2], '0'
    mov byte ptr [rcx + 3], '0'
    lea rdx, [rip + l_jhex]
    mov rax, qword ptr [rbp + S24]
    mov r8, rax
    shr r8, 4
    movzx r8d, byte ptr [rdx + r8]
    mov byte ptr [rcx + 4], r8b
    and eax, 15
    movzx eax, byte ptr [rdx + rax]
    mov byte ptr [rcx + 5], al
    add qword ptr [rbx + JS_USED], 6
8:  inc r12
    dec r13
    jmp 2b
50: mov rax, qword ptr [rbx + JS_BUF]
    mov rcx, qword ptr [rbx + JS_USED]
    mov byte ptr [rax + rcx], C_DQ
    inc qword ptr [rbx + JS_USED]
99: LEAVE
9:  ret

# (t,a,b) Ljs_result(js, subtype) — jsonReturnString: V_JSON with the
# JSON subtype, else V_STR
Ljs_result:
    push rbx                        # js (x19)
    push r12                        # subtype (x20)
    sub rsp, 8
    mov rbx, rdi
    mov r12, rsi
    mov r8, qword ptr [rbx + JS_ERR]
    test r8, r8
    jnz 5f
    mov rdx, qword ptr [rbx + JS_BUF]
    mov rcx, qword ptr [rbx + JS_USED]
    test rdx, rdx
    jnz 2f
    lea rdx, [rip + l_jempty_arr + 2]   # nothing was ever appended: ""
2:  mov eax, V_STR
    test r12, r12
    jz 9f
    mov eax, V_JSON
    jmp 9f
5:  test r8, JSTRING_OOM
    jz 6f
    mov rdi, qword ptr [rbx + JS_CTX]
    call Lnomem
    jmp 8f
6:  test r8, JSTRING_MALFORMED
    jz 8f
    mov rdi, qword ptr [rbx + JS_CTX]
    call Lmalformed
8:  xor eax, eax                    # V_NULL
    xor edx, edx
    xor ecx, ecx
9:  add rsp, 8
    pop r12
    pop rbx
    ret

# Ljs_sqlvalue(js, slot*) — jsonAppendSqlValue; frame: [rsp] a JsonParse
Ljs_sqlvalue:
    ENTER
    sub rsp, JP_SIZE
    mov rbx, rdi
    mov r12, rsi
    mov rax, qword ptr [r12]
    cmp rax, V_FLOAT
    je 2f
    cmp rax, V_INT
    je 3f
    cmp rax, V_STR
    je 4f
    cmp rax, V_JSON
    je 40f
    cmp rax, V_BLOB
    je 5f
    # NULL
    mov rdi, rbx
    lea rsi, [rip + l_jnull]
    mov edx, 4
    call Ljs_raw
    LEAVE
2:  mov rdi, qword ptr [r12 + 8]    # "%!0.15g"
    mov esi, 15
    mov edx, (3 | ('g' << 24))
    xor ecx, ecx
    call _sqlu_flt_fmt
    test rax, rax
    jz 21f
    mov rdi, rbx
    mov rsi, rax
    call Ljs_raw                    # rdx = len already
    LEAVE
21: mov rdi, qword ptr [rbx + JS_CTX]
    call Lnomem
    or qword ptr [rbx + JS_ERR], JSTRING_OOM
    LEAVE
3:  mov rdi, qword ptr [r12]
    mov rsi, qword ptr [r12 + 8]
    mov rdx, qword ptr [r12 + 16]
    call _sql_to_text
    mov rdi, rbx
    mov rsi, rdx
    mov rdx, rcx
    call Ljs_raw
    LEAVE
40: mov rsi, qword ptr [r12 + 8]    # JSON subtype: as is
    mov rdx, qword ptr [r12 + 16]
    mov rdi, rbx
    call Ljs_raw
    LEAVE
4:  mov rsi, qword ptr [r12 + 8]
    mov rdx, qword ptr [r12 + 16]
    test rsi, rsi
    jnz 42f
    lea rsi, [rip + l_jnull]        # an empty string still gets its quotes
42: mov rdi, rbx
    call Ljs_string
    LEAVE
5:  mov rdi, r12
    call Larg_might_be_binary
    test rax, rax
    jz 51f
    mov rdi, rsp
    call Ljp_zero
    mov rax, qword ptr [r12 + 8]
    mov qword ptr [rsp + JP_BLOB], rax
    mov rax, qword ptr [r12 + 16]
    mov qword ptr [rsp + JP_NBLOB], rax
    mov rdi, rsp
    xor esi, esi
    mov rdx, rbx
    call Lblob_to_text
    LEAVE
51: cmp qword ptr [rbx + JS_ERR], 0
    jne 52f
    mov rdi, qword ptr [rbx + JS_CTX]
    lea rsi, [rip + l_jblobval]
    call _sql_error
    mov qword ptr [rbx + JS_ERR], JSTRING_ERR
    mov qword ptr [rbx + JS_USED], 0
52: LEAVE

# Ljp_zero(p) — memset(p, 0, sizeof(JsonParse)) (leaf; clobbers rax, rcx)
Ljp_zero:
    xor eax, eax
    xor ecx, ecx
1:  mov qword ptr [rdi + rcx], rax
    add rcx, 8
    cmp rcx, JP_SIZE
    jb 1b
    ret

# ===========================================================================
#  JSONB blob primitives
# ===========================================================================

# (n, sz) Lpayload_size(p, i) — jsonbPayloadSize (leaf): rax = header bytes
# (0 on error), rdx = payload bytes; clobbers rcx, r8-r11 (rdi, rsi kept)
Lpayload_size:
    mov r8, qword ptr [rdi + JP_NBLOB]
    cmp rsi, r8
    ja 90f
    mov r9, qword ptr [rdi + JP_BLOB]
    add r9, rsi
    movzx ecx, byte ptr [r9]
    shr ecx, 4
    cmp ecx, 11
    ja 1f
    mov edx, ecx
    mov eax, 1
    jmp 5f
1:  cmp ecx, 12
    jne 2f
    lea r10, [rsi + 1]
    cmp r10, r8
    jae 90f
    movzx edx, byte ptr [r9 + 1]
    mov eax, 2
    jmp 5f
2:  cmp ecx, 13
    jne 3f
    lea r10, [rsi + 2]
    cmp r10, r8
    jae 90f
    movzx edx, byte ptr [r9 + 1]
    shl edx, 8
    movzx r10d, byte ptr [r9 + 2]
    or edx, r10d
    mov eax, 3
    jmp 5f
3:  cmp ecx, 14
    jne 4f
    lea r10, [rsi + 4]
    cmp r10, r8
    jae 90f
    movzx edx, byte ptr [r9 + 1]
    shl edx, 8
    movzx r10d, byte ptr [r9 + 2]
    or edx, r10d
    shl edx, 8
    movzx r10d, byte ptr [r9 + 3]
    or edx, r10d
    shl edx, 8
    movzx r10d, byte ptr [r9 + 4]
    or edx, r10d
    mov eax, 5
    jmp 5f
4:  lea r10, [rsi + 8]
    cmp r10, r8
    jae 90f
    cmp byte ptr [r9 + 1], 0
    jne 90f
    cmp byte ptr [r9 + 2], 0
    jne 90f
    cmp byte ptr [r9 + 3], 0
    jne 90f
    cmp byte ptr [r9 + 4], 0
    jne 90f
    movzx edx, byte ptr [r9 + 5]
    shl edx, 8
    movzx r10d, byte ptr [r9 + 6]
    or edx, r10d
    shl edx, 8
    movzx r10d, byte ptr [r9 + 7]
    or edx, r10d
    shl edx, 8
    movzx r10d, byte ptr [r9 + 8]
    or edx, r10d
    mov eax, 9
5:  lea r10, [rsi + rdx]
    add r10, rax
    cmp r10, r8
    jbe 6f
    mov r11, r8
    sub r11, qword ptr [rdi + JP_DELTA]
    mov r11d, r11d
    cmp r10, r11
    ja 90f
6:  ret
90: xor eax, eax
    xor edx, edx
    ret

# len Lhdr(dst, eType, sz) — write a node header (leaf; clobbers rax, rcx)
Lhdr:
    cmp rdx, 11
    ja 1f
    mov ecx, edx
    shl ecx, 4
    or ecx, esi
    mov byte ptr [rdi], cl
    mov eax, 1
    ret
1:  cmp rdx, 0xff
    ja 2f
    mov ecx, esi
    or ecx, 0xc0
    mov byte ptr [rdi], cl
    mov byte ptr [rdi + 1], dl
    mov eax, 2
    ret
2:  cmp rdx, 0xffff
    ja 3f
    mov ecx, esi
    or ecx, 0xd0
    mov byte ptr [rdi], cl
    mov ecx, edx
    shr ecx, 8
    mov byte ptr [rdi + 1], cl
    mov byte ptr [rdi + 2], dl
    mov eax, 3
    ret
3:  mov ecx, esi
    or ecx, 0xe0
    mov byte ptr [rdi], cl
    mov ecx, edx
    shr ecx, 24
    mov byte ptr [rdi + 1], cl
    mov ecx, edx
    shr ecx, 16
    mov byte ptr [rdi + 2], cl
    mov ecx, edx
    shr ecx, 8
    mov byte ptr [rdi + 3], cl
    mov byte ptr [rdi + 4], dl
    mov eax, 5
    ret

# 0/1 Lblob_expand(p, N) — jsonBlobExpand (1 = out of memory)
Lblob_expand:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov rax, qword ptr [rbx + JP_NALLOC]
    mov r13d, 100
    test rax, rax
    jz 1f
    mov rdi, rax
    mov rsi, r12
    call _mem_grow
    mov r13, rax
1:  cmp r13, r12
    jae 2f
    lea r13, [r12 + 100]
2:  lea rdi, [r13 + 16]
    call _arena_alloc
    test rax, rax
    jz 8f
    mov r14, rax
    mov rsi, qword ptr [rbx + JP_BLOB]
    mov rdx, qword ptr [rbx + JP_NALLOC]
    test rdx, rdx
    jnz 3f
    mov rdx, qword ptr [rbx + JP_NBLOB]
3:  test rsi, rsi
    jz 4f
    mov rdi, rax
    call Lmemcpy
4:  mov qword ptr [rbx + JP_BLOB], r14
    mov qword ptr [rbx + JP_NALLOC], r13
    xor eax, eax
    LEAVE
8:  mov qword ptr [rbx + JP_OOM], 1
    mov eax, 1
    LEAVE

# 1/0 Lblob_make_editable(p, nExtra) — jsonBlobMakeEditable
Lblob_make_editable:
    ENTER
    mov rbx, rdi
    cmp qword ptr [rbx + JP_OOM], 0
    jne 8f
    cmp qword ptr [rbx + JP_NALLOC], 0
    jne 7f
    mov r12, qword ptr [rbx + JP_BLOB]
    mov r13, qword ptr [rbx + JP_NBLOB]
    mov qword ptr [rbx + JP_BLOB], 0
    add rsi, r13
    call Lblob_expand
    test rax, rax
    jnz 8f
    mov rdi, qword ptr [rbx + JP_BLOB]
    mov rsi, r12
    mov rdx, r13
    call Lmemcpy
7:  mov eax, 1
    LEAVE
8:  xor eax, eax
    LEAVE

# Lblob_append_byte(p, c) — jsonBlobAppendOneByte
Lblob_append_byte:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov rax, qword ptr [rbx + JP_NBLOB]
    cmp rax, qword ptr [rbx + JP_NALLOC]
    jb 1f
    lea rsi, [rax + 1]
    call Lblob_expand
    cmp qword ptr [rbx + JP_OOM], 0
    jne 9f
1:  mov rax, qword ptr [rbx + JP_NBLOB]
    mov rcx, qword ptr [rbx + JP_BLOB]
    mov byte ptr [rcx + rax], r12b
    inc rax
    mov qword ptr [rbx + JP_NBLOB], rax
9:  LEAVE

# Lblob_append_node(p, eType, sz, payload|0) — jsonBlobAppendNode
Lblob_append_node:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov rax, qword ptr [rbx + JP_NBLOB]
    lea rsi, [rax + r13 + 9]
    cmp rsi, qword ptr [rbx + JP_NALLOC]
    jbe 1f
    call Lblob_expand
    test rax, rax
    jnz 9f
1:  mov rdi, qword ptr [rbx + JP_BLOB]
    add rdi, qword ptr [rbx + JP_NBLOB]
    mov rsi, r12
    mov rdx, r13
    call Lhdr
    mov r8, qword ptr [rbx + JP_NBLOB]
    add r8, rax
    mov qword ptr [rbx + JP_NBLOB], r8
    test r14, r14
    jz 9f
    mov rdi, qword ptr [rbx + JP_BLOB]
    add rdi, r8
    add r8, r13
    mov qword ptr [rbx + JP_NBLOB], r8
    mov rsi, r14
    mov rdx, r13
    call Lmemcpy
9:  LEAVE

# delta Lblob_chsize(p, i, szPayload) — jsonBlobChangePayloadSize
# x24 (delta) → [rbp + S24], x25 (nBlob) → [rbp + S25], x26 (newSize) → [rbp + S26]
Lblob_chsize:
    ENTER 40
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    cmp qword ptr [rbx + JP_OOM], 0
    jne 90f
    mov rax, qword ptr [rbx + JP_BLOB]
    movzx eax, byte ptr [rax + r12]
    shr eax, 4
    xor r14d, r14d                  # nExtra
    cmp eax, 11
    jbe 1f
    mov r14d, 1
    cmp eax, 12
    je 1f
    mov r14d, 2
    cmp eax, 13
    je 1f
    mov r14d, 4
1:  xor r15d, r15d                  # nNeeded
    cmp r13, 11
    jbe 2f
    mov r15d, 1
    cmp r13, 0xff
    jbe 2f
    mov r15d, 2
    cmp r13, 0xffff
    jbe 2f
    mov r15d, 4
2:  mov rax, r15
    sub rax, r14                    # delta
    mov qword ptr [rbp + S24], rax
    jz 5f
    mov rcx, qword ptr [rbx + JP_NBLOB]
    mov qword ptr [rbp + S25], rcx
    add rcx, rax                    # newSize
    mov qword ptr [rbp + S26], rcx
    test rax, rax
    js 3f
    cmp rcx, qword ptr [rbx + JP_NALLOC]
    jbe 21f
    mov rdi, rbx
    mov rsi, rcx
    call Lblob_expand
    test rax, rax
    jnz 90f
21: mov rsi, qword ptr [rbx + JP_BLOB]
    lea rsi, [rsi + r12 + 1]
    mov rdi, rsi
    add rdi, qword ptr [rbp + S24]
    mov rdx, qword ptr [rbp + S25]
    sub rdx, r12
    dec rdx
    call Lmemmove
    jmp 4f
3:  mov rdi, qword ptr [rbx + JP_BLOB]
    lea rdi, [rdi + r12 + 1]
    mov rsi, rdi
    sub rsi, qword ptr [rbp + S24]
    mov rdx, qword ptr [rbp + S25]
    sub rdx, r12
    dec rdx
    add rdx, qword ptr [rbp + S24]
    call Lmemmove
4:  mov rax, qword ptr [rbp + S26]
    mov qword ptr [rbx + JP_NBLOB], rax
5:  mov rdi, qword ptr [rbx + JP_BLOB]
    add rdi, r12
    movzx esi, byte ptr [rdi]
    and esi, 0x0f
    mov rdx, r13
    call Lhdr
    mov rax, qword ptr [rbp + S24]
    LEAVE
90: xor eax, eax
    LEAVE

# Ljp_reset(p) — jsonParseReset (the blob only; leaf)
Ljp_reset:
    cmp qword ptr [rdi + JP_NALLOC], 0
    je 1f
    xor eax, eax
    mov qword ptr [rdi + JP_BLOB], rax
    mov qword ptr [rdi + JP_NBLOB], rax
    mov qword ptr [rdi + JP_NALLOC], rax
1:  ret

# u32 Lvalidity_check(p, i, iEnd, depth) — jsonbValidityCheck: 0, or the
# 1-based offset of the first problem.
# rbx = p, r12 = i, r13 = iEnd / seen / cnt, r14 = depth, r15 = n;
# x24 (sz) → [rbp + S24], x25 (z) → [rbp + S25], x26 (x) → [rbp + S26],
# x28 (k) → [rbp + S28]; in the leaf stretches z = r8, x = r11, j = r9,
# k = r10 (Lvc_j1 takes j in r9)
Lvalidity_check:
    ENTER 40
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    cmp r14, JSON_MAX_DEPTH
    ja Lvc_i1
    mov rdi, rbx
    mov rsi, r12
    call Lpayload_size
    mov r15, rax                    # n
    mov qword ptr [rbp + S24], rdx  # sz
    test r15, r15
    jz Lvc_i1
    lea rcx, [r12 + r15]
    add rcx, rdx
    cmp rcx, r13
    jne Lvc_i1
    mov r8, qword ptr [rbx + JP_BLOB]   # z
    mov qword ptr [rbp + S25], r8
    movzx r11d, byte ptr [r8 + r12]
    and r11d, 0x0f                  # x
    mov qword ptr [rbp + S26], r11
    cmp r11d, JSONB_FALSE
    ja 10f
    lea rax, [r15 + rdx]
    cmp rax, 1
    jne Lvc_i1
    jmp Lvc_ok
10: cmp r11d, JSONB_INT
    jne 20f
    test rdx, rdx
    jz Lvc_i1
    lea r9, [r12 + r15]             # j
    cmp byte ptr [r8 + r9], '-'
    jne 11f
    inc r9
    cmp rdx, 2
    jb Lvc_i1
11: lea r10, [r12 + r15]
    add r10, rdx                    # k
12: cmp r9, r10
    jae Lvc_ok
    movzx eax, byte ptr [r8 + r9]
    ISDIGIT eax, ecx
    ja Lvc_j1
    inc r9
    jmp 12b
20: cmp r11d, JSONB_INT5
    jne 30f
    cmp rdx, 3
    jb Lvc_i1
    lea r9, [r12 + r15]
    cmp byte ptr [r8 + r9], '-'
    jne 21f
    cmp rdx, 4
    jb Lvc_i1
    inc r9
21: cmp byte ptr [r8 + r9], '0'
    jne Lvc_i1
    movzx eax, byte ptr [r8 + r9 + 1]
    cmp eax, 'x'
    je 22f
    cmp eax, 'X'
    je 22f
    lea rax, [r9 + 2]
    LEAVE
22: add r9, 2
    lea r10, [r12 + r15]
    add r10, rdx
23: cmp r9, r10
    jae Lvc_ok
    movzx eax, byte ptr [r8 + r9]
    CTYPE ecx, rax
    test ecx, 8
    jz Lvc_j1
    inc r9
    jmp 23b
30: cmp r11d, JSONB_FLOAT5
    ja 40f
    # FLOAT / FLOAT5; r13 reused as "seen" (iEnd no longer needed)
    xor r13d, r13d
    cmp rdx, 2
    jb Lvc_i1
    lea r9, [r12 + r15]             # j
    lea r10, [r9 + rdx]             # k
    cmp byte ptr [r8 + r9], '-'
    jne 31f
    inc r9
    cmp rdx, 3
    jb Lvc_i1
31: movzx eax, byte ptr [r8 + r9]
    cmp eax, '.'
    jne 32f
    cmp r11d, JSONB_FLOAT
    je Lvc_j1
    movzx ecx, byte ptr [r8 + r9 + 1]
    ISDIGIT ecx, esi
    ja Lvc_j1
    add r9, 2
    mov r13d, 1
    jmp 34f
32: cmp eax, '0'
    jne 34f
    cmp r11d, JSONB_FLOAT
    jne 34f
    lea rcx, [r9 + 3]
    cmp rcx, r10
    ja Lvc_j1
    movzx ecx, byte ptr [r8 + r9 + 1]
    cmp ecx, '.'
    je 33f
    cmp ecx, 'e'
    je 33f
    cmp ecx, 'E'
    jne Lvc_j1
33: inc r9
34: cmp r9, r10
    jae 39f
    movzx eax, byte ptr [r8 + r9]
    ISDIGIT eax, ecx
    jbe 38f
    cmp eax, '.'
    jne 35f
    test r13, r13
    jnz Lvc_j1
    cmp r11d, JSONB_FLOAT
    jne 341f
    lea rcx, [r10 - 1]
    cmp r9, rcx
    je Lvc_j1
    movzx ecx, byte ptr [r8 + r9 + 1]
    ISDIGIT ecx, esi
    ja Lvc_j1
341: mov r13d, 1
    jmp 38f
35: cmp eax, 'e'
    je 36f
    cmp eax, 'E'
    jne Lvc_j1
36: cmp r13, 2
    je Lvc_j1
    lea rcx, [r10 - 1]
    cmp r9, rcx
    je Lvc_j1
    movzx esi, byte ptr [r8 + r9 + 1]
    cmp esi, '+'
    je 37f
    cmp esi, '-'
    jne 371f
37: inc r9
    cmp r9, rcx
    je Lvc_j1
371: mov r13d, 2
38: inc r9
    jmp 34b
39: test r13, r13
    jz Lvc_i1
    jmp Lvc_ok
40: cmp r11d, JSONB_TEXT
    jne 50f
    lea r9, [r12 + r15]
    lea r10, [r9 + rdx]
    lea rsi, [rip + l_jisok]
41: cmp r9, r10
    jae Lvc_ok
    movzx eax, byte ptr [r8 + r9]
    cmp byte ptr [rsi + rax], 0
    jne 42f
    cmp eax, C_SQ
    jne Lvc_j1
42: inc r9
    jmp 41b
50: cmp r11d, JSONB_TEXT5
    ja 60f
    # TEXTJ / TEXT5: j = r15, k = r13 (they survive the calls)
    lea rax, [r12 + r15]
    lea r13, [rax + rdx]
    mov r15, rax
51: cmp r15, r13
    jae Lvc_ok
    mov r8, qword ptr [rbp + S25]
    movzx eax, byte ptr [r8 + r15]
    lea rcx, [rip + l_jisok]
    cmp byte ptr [rcx + rax], 0
    jne 59f
    cmp eax, C_SQ
    je 59f
    cmp eax, C_DQ
    jne 52f
    cmp qword ptr [rbp + S26], JSONB_TEXTJ
    je 79f
    jmp 59f
52: cmp eax, C_BS
    jne 79f
    lea rcx, [r15 + 1]
    cmp rcx, r13
    jae 79f
    movzx ecx, byte ptr [r8 + r15 + 1]
    # strchr("\"\\/bfnrt", c) — also true for c == 0 (the terminator)
    test ecx, ecx
    jz 53f
    lea rdx, [rip + l_jesc_set]
54: movzx esi, byte ptr [rdx]
    inc rdx
    test esi, esi
    jz 55f
    cmp esi, ecx
    jne 54b
53: inc r15
    jmp 59f
55: cmp ecx, 'u'
    jne 56f
    lea rcx, [r15 + 5]
    cmp rcx, r13
    jae 79f
    lea rdi, [r8 + r15 + 2]
    call Lis4hex
    test rax, rax
    jz 79f
    inc r15
    jmp 59f
56: cmp qword ptr [rbp + S26], JSONB_TEXT5
    jne 79f
    lea rdi, [r8 + r15]
    mov rsi, r13
    sub rsi, r15
    call Lunescape_one
    cmp rdx, JSON_INVALID_CHAR
    je 79f
    add r15, rax
    dec r15
59: inc r15
    jmp 51b
79: mov r9, r15
    jmp Lvc_j1
60: cmp r11d, JSONB_TEXTRAW
    je Lvc_ok
    cmp r11d, JSONB_OBJECT
    ja Lvc_i1
    # ARRAY / OBJECT: r13 = cnt, r15 = j, [S28] = k, [S24] = end of child
    xor r13d, r13d
    lea rax, [r12 + r15]
    lea rcx, [rax + rdx]
    mov qword ptr [rbp + S28], rcx
    mov r15, rax
61: cmp r15, qword ptr [rbp + S28]
    jae 69f
    mov rdi, rbx
    mov rsi, r15
    call Lpayload_size
    test rax, rax
    jz 79b
    lea rcx, [r15 + rax]
    add rcx, rdx                    # end of the child
    mov qword ptr [rbp + S24], rcx
    cmp rcx, qword ptr [rbp + S28]
    ja 79b
    cmp qword ptr [rbp + S26], JSONB_OBJECT
    jne 62f
    test r13, 1
    jnz 62f
    mov r8, qword ptr [rbp + S25]
    movzx eax, byte ptr [r8 + r15]
    and eax, 0x0f
    cmp eax, JSONB_TEXT
    jb 79b
    cmp eax, JSONB_TEXTRAW
    ja 79b
62: mov rdi, rbx
    mov rsi, r15
    mov rdx, qword ptr [rbp + S24]
    lea rcx, [r14 + 1]
    call Lvalidity_check
    test rax, rax
    jnz Lvc_ret
    inc r13
    mov r15, qword ptr [rbp + S24]
    jmp 61b
69: cmp qword ptr [rbp + S26], JSONB_OBJECT
    jne Lvc_ok
    test r13, 1
    jnz 79b
Lvc_ok:
    xor eax, eax
Lvc_ret:
    LEAVE
Lvc_i1:
    lea rax, [r12 + 1]
    LEAVE
Lvc_j1:
    lea rax, [r9 + 1]
    LEAVE

# ===========================================================================
#  text → JSONB
# ===========================================================================

# n Lws5(z) — json5Whitespace (leaf; clobbers rax, rcx, rdx, r8, r9, r10;
# rdi kept)
Lws5:
    xor eax, eax
Lws5_loop:
    movzx ecx, byte ptr [rdi + rax]
    cmp ecx, 0x09
    jb Lws5_done
    cmp ecx, 0x0d
    jbe Lws5_1
    cmp ecx, 0x20
    je Lws5_1
    cmp ecx, '/'
    je Lws5_slash
    cmp ecx, 0xc2
    je Lws5_c2
    cmp ecx, 0xe1
    je Lws5_e1
    cmp ecx, 0xe2
    je Lws5_e2
    cmp ecx, 0xe3
    je Lws5_e3
    cmp ecx, 0xef
    je Lws5_ef
Lws5_done:
    ret
Lws5_1:
    inc rax
    jmp Lws5_loop
Lws5_slash:
    movzx r8d, byte ptr [rdi + rax + 1]
    cmp r8d, '*'
    jne 5f
    cmp byte ptr [rdi + rax + 2], 0
    je 5f
    lea rdx, [rax + 3]              # block comment: j
1:  movzx r9d, byte ptr [rdi + rdx]
    cmp r9d, '/'
    jne 2f
    cmp byte ptr [rdi + rdx - 1], '*'
    je 3f
2:  test r9d, r9d
    jz Lws5_done
    inc rdx
    jmp 1b
3:  lea rax, [rdx + 1]
    jmp Lws5_loop
5:  cmp r8d, '/'
    jne Lws5_done
    lea rdx, [rax + 2]              # line comment
6:  movzx r9d, byte ptr [rdi + rdx]
    test r9d, r9d
    jz 8f
    cmp r9d, 0x0a
    je 8f
    cmp r9d, 0x0d
    je 8f
    cmp r9d, 0xe2
    jne 7f
    cmp byte ptr [rdi + rdx + 1], 0x80
    jne 7f
    movzx r10d, byte ptr [rdi + rdx + 2]
    cmp r10d, 0xa8
    je 61f
    cmp r10d, 0xa9
    jne 7f
61: add rdx, 2
    jmp 8f
7:  inc rdx
    jmp 6b
8:  mov rax, rdx
    cmp byte ptr [rdi + rax], 0
    je Lws5_loop
    inc rax
    jmp Lws5_loop
Lws5_c2:
    cmp byte ptr [rdi + rax + 1], 0xa0
    jne Lws5_done
    add rax, 2
    jmp Lws5_loop
Lws5_e1:
    cmp byte ptr [rdi + rax + 1], 0x9a
    jne Lws5_done
    cmp byte ptr [rdi + rax + 2], 0x80
    jne Lws5_done
    add rax, 3
    jmp Lws5_loop
Lws5_e2:
    movzx r8d, byte ptr [rdi + rax + 1]
    movzx r9d, byte ptr [rdi + rax + 2]
    cmp r8d, 0x80
    jne 2f
    cmp r9d, 0x80
    jb Lws5_done
    cmp r9d, 0x8a
    jbe 1f
    cmp r9d, 0xa8
    je 1f
    cmp r9d, 0xa9
    je 1f
    cmp r9d, 0xaf
    jne Lws5_done
1:  add rax, 3
    jmp Lws5_loop
2:  cmp r8d, 0x81
    jne Lws5_done
    cmp r9d, 0x9f
    jne Lws5_done
    add rax, 3
    jmp Lws5_loop
Lws5_e3:
    cmp byte ptr [rdi + rax + 1], 0x80
    jne Lws5_done
    cmp byte ptr [rdi + rax + 2], 0x80
    jne Lws5_done
    add rax, 3
    jmp Lws5_loop
Lws5_ef:
    cmp byte ptr [rdi + rax + 1], 0xbb
    jne Lws5_done
    cmp byte ptr [rdi + rax + 2], 0xbf
    jne Lws5_done
    add rax, 3
    jmp Lws5_loop

# pParse->hasNonstd = 1 (rbx = p)
.macro NONSTD
    mov qword ptr [rbx + JP_NONSTD], 1
.endm

# int Ltext_to_blob(p, i) — jsonTranslateTextToBlob: the index past the
# element, 0 at end of input, -1 error, -2 '}', -3 ']', -4 ',', -5 ':'
# (iErr = the index of the seen character / the error).
# rbx = p, r12 = z, r13 = i, r14 = j, r15 = iThis (objects / arrays),
# opcode (strings), t (numbers), isfloat (NaN / Inf names);
# x24 (iStart) → [rbp + S24], x25 (rc / end of label) → [rbp + S25],
# x26 (label opcode) → [rbp + S26], x27 (iBlob) → [rbp + S27],
# x28 (k) → [rbp + S28]; strings: l_jisok = r9, cDelim = r10;
# numbers: seenE = r10
Ltext_to_blob:
    ENTER 40
    mov rbx, rdi
    mov r13, rsi                    # i
    mov r12, qword ptr [rbx + JP_JSON]  # z
Ltb_restart:
    movzx eax, byte ptr [r12 + r13]
    cmp eax, '{'
    je Ltb_obj
    cmp eax, '['
    je Ltb_arr
    cmp eax, C_SQ
    je Ltb_sq
    cmp eax, C_DQ
    je Ltb_dq
    cmp eax, 't'
    je Ltb_true
    cmp eax, 'f'
    je Ltb_false
    cmp eax, '+'
    je Ltb_plus
    cmp eax, '.'
    je Ltb_dot
    cmp eax, '-'
    je Ltb_num
    ISDIGIT eax, ecx
    jbe Ltb_num
    cmp eax, '}'
    je Ltb_rbrace
    cmp eax, ']'
    je Ltb_rbrack
    cmp eax, ','
    je Ltb_comma
    cmp eax, ':'
    je Ltb_colon
    test eax, eax
    jz Ltb_eof
    IFSPACE eax, Ltb_sp
    cmp eax, 0x0b
    je Ltb_ws5
    cmp eax, 0x0c
    je Ltb_ws5
    cmp eax, '/'
    je Ltb_ws5
    cmp eax, 0xc2
    je Ltb_ws5
    cmp eax, 0xe1
    je Ltb_ws5
    cmp eax, 0xe2
    je Ltb_ws5
    cmp eax, 0xe3
    je Ltb_ws5
    cmp eax, 0xef
    je Ltb_ws5
    cmp eax, 'n'
    je Ltb_null
    jmp Ltb_default

Ltb_m1:
    mov rax, -1
    LEAVE
Ltb_err_i:
    mov qword ptr [rbx + JP_IERR], r13
    mov rax, -1
    LEAVE
Ltb_err_j:
    mov qword ptr [rbx + JP_IERR], r14
    mov rax, -1
    LEAVE
Ltb_rbrace:
    mov qword ptr [rbx + JP_IERR], r13
    mov rax, -2
    LEAVE
Ltb_rbrack:
    mov qword ptr [rbx + JP_IERR], r13
    mov rax, -3
    LEAVE
Ltb_comma:
    mov qword ptr [rbx + JP_IERR], r13
    mov rax, -4
    LEAVE
Ltb_colon:
    mov qword ptr [rbx + JP_IERR], r13
    mov rax, -5
    LEAVE
Ltb_eof:
    xor eax, eax
    LEAVE
Ltb_sp:
    lea rdi, [r12 + r13 + 1]
    call Lspn
    lea r13, [r13 + rax + 1]
    jmp Ltb_restart
Ltb_ws5:
    lea rdi, [r12 + r13]
    call Lws5
    test rax, rax
    jz Ltb_err_i
    add r13, rax
    NONSTD
    jmp Ltb_restart

# ---- object -----------------------------------------------------------------
Ltb_obj:
    mov r15, qword ptr [rbx + JP_NBLOB] # iThis
    mov rdi, rbx
    mov esi, JSONB_OBJECT
    mov rdx, qword ptr [rbx + JP_NJSON]
    sub rdx, r13
    xor ecx, ecx
    call Lblob_append_node
    mov rax, qword ptr [rbx + JP_DEPTH]
    inc rax
    mov qword ptr [rbx + JP_DEPTH], rax
    cmp rax, JSON_MAX_DEPTH
    ja Ltb_err_i
    mov rax, qword ptr [rbx + JP_NBLOB] # iStart
    mov qword ptr [rbp + S24], rax
    lea r14, [r13 + 1]              # j
Ltb_o_loop:
    mov rax, qword ptr [rbx + JP_NBLOB] # iBlob
    mov qword ptr [rbp + S27], rax
    mov rdi, rbx
    mov rsi, r14
    call Ltext_to_blob
    mov qword ptr [rbp + S25], rax
    cmp rax, 0
    jg Ltb_o_label
    cmp rax, -2
    jne 1f
    mov r14, qword ptr [rbx + JP_IERR]
    mov rax, qword ptr [rbx + JP_NBLOB]
    cmp rax, qword ptr [rbp + S24]
    je Ltb_o_done
    NONSTD
    jmp Ltb_o_done
1:  lea rdi, [r12 + r14]
    call Lws5
    add r14, rax
    mov qword ptr [rbp + S26], JSONB_TEXT   # op
    movzx eax, byte ptr [r12 + r14]
    CTYPE ecx, rax
    test ecx, 0x42                  # sqlite3JsonId1
    jnz 2f
    cmp eax, C_BS
    jne 4f
    lea rdi, [r12 + r14 + 1]
    call Lis4hexB
    test rax, rax
    jz 4f
    mov qword ptr [rbp + S26], JSONB_TEXTJ
2:  lea rsi, [r14 + 1]              # k (rsi survives Lws5 / Lis4hexB)
3:  movzx eax, byte ptr [r12 + rsi]
    CTYPE ecx, rax
    test ecx, 0x46                  # sqlite3JsonId2
    jz 31f
    lea rdi, [r12 + rsi]
    call Lws5
    test rax, rax
    jnz 31f
    inc rsi
    jmp 3b
31: cmp byte ptr [r12 + rsi], C_BS
    jne 32f
    lea rdi, [r12 + rsi + 1]
    call Lis4hexB
    test rax, rax
    jz 32f
    mov qword ptr [rbp + S26], JSONB_TEXTJ
    inc rsi
    jmp 3b
32: mov qword ptr [rbp + S28], rsi
    mov rdi, rbx
    mov rdx, rsi
    sub rdx, r14
    lea rcx, [r12 + r14]
    mov rsi, qword ptr [rbp + S26]
    call Lblob_append_node
    NONSTD
    mov rax, qword ptr [rbp + S28]
    mov qword ptr [rbp + S25], rax
    jmp Ltb_o_label
4:  cmp qword ptr [rbp + S25], -1
    je Ltb_m1
    jmp Ltb_err_j
Ltb_o_label:
    cmp qword ptr [rbx + JP_OOM], 0
    jne Ltb_m1
    mov rax, qword ptr [rbx + JP_BLOB]
    mov rcx, qword ptr [rbp + S27]
    movzx eax, byte ptr [rax + rcx]
    and eax, 0x0f
    cmp eax, JSONB_TEXT
    jb Ltb_err_j
    cmp eax, JSONB_TEXTRAW
    ja Ltb_err_j
    mov r14, qword ptr [rbp + S25]
    movzx eax, byte ptr [r12 + r14]
    cmp eax, ':'
    jne 1f
    inc r14
    jmp Ltb_o_value
1:  IFNSPACE eax, 3f
2:  inc r14
    movzx eax, byte ptr [r12 + r14]
    IFSPACE eax, 2b
    cmp eax, ':'
    jne 3f
    inc r14
    jmp Ltb_o_value
3:  mov rdi, rbx
    mov rsi, r14
    call Ltext_to_blob
    cmp rax, -5
    je 4f
    cmp rax, -1
    je Ltb_m1
    jmp Ltb_err_j
4:  mov r14, qword ptr [rbx + JP_IERR]
    inc r14
Ltb_o_value:
    mov rdi, rbx
    mov rsi, r14
    call Ltext_to_blob
    cmp rax, 0
    jg 1f
    cmp rax, -1
    je Ltb_m1
    jmp Ltb_err_j
1:  mov r14, rax
    movzx eax, byte ptr [r12 + r14]
    cmp eax, ','
    je Ltb_o_cont
    cmp eax, '}'
    je Ltb_o_done
    IFNSPACE eax, 2f
    lea rdi, [r12 + r14 + 1]
    call Lspn
    lea r14, [r14 + rax + 1]
    movzx eax, byte ptr [r12 + r14]
    cmp eax, ','
    je Ltb_o_cont
    cmp eax, '}'
    je Ltb_o_done
2:  mov rdi, rbx
    mov rsi, r14
    call Ltext_to_blob
    cmp rax, -4
    jne 3f
    mov r14, qword ptr [rbx + JP_IERR]
    jmp Ltb_o_cont
3:  cmp rax, -2
    jne Ltb_err_j
    mov r14, qword ptr [rbx + JP_IERR]
    jmp Ltb_o_done
Ltb_o_cont:
    inc r14
    jmp Ltb_o_loop
Ltb_o_done:
Ltb_c_done:
    mov rdi, rbx
    mov rsi, r15
    mov rdx, qword ptr [rbx + JP_NBLOB]
    sub rdx, qword ptr [rbp + S24]
    call Lblob_chsize
    dec qword ptr [rbx + JP_DEPTH]
    lea rax, [r14 + 1]
    LEAVE

# ---- array ------------------------------------------------------------------
Ltb_arr:
    mov r15, qword ptr [rbx + JP_NBLOB]
    mov rdi, rbx
    mov esi, JSONB_ARRAY
    mov rdx, qword ptr [rbx + JP_NJSON]
    sub rdx, r13
    xor ecx, ecx
    call Lblob_append_node
    mov rax, qword ptr [rbx + JP_NBLOB]
    mov qword ptr [rbp + S24], rax
    cmp qword ptr [rbx + JP_OOM], 0
    jne Ltb_m1
    mov rax, qword ptr [rbx + JP_DEPTH]
    inc rax
    mov qword ptr [rbx + JP_DEPTH], rax
    cmp rax, JSON_MAX_DEPTH
    ja Ltb_err_i
    lea r14, [r13 + 1]
Ltb_a_loop:
    mov rdi, rbx
    mov rsi, r14
    call Ltext_to_blob
    cmp rax, 0
    jg 2f
    cmp rax, -3
    jne 1f
    mov r14, qword ptr [rbx + JP_IERR]
    mov rax, qword ptr [rbx + JP_NBLOB]
    cmp rax, qword ptr [rbp + S24]
    je Ltb_c_done
    NONSTD
    jmp Ltb_c_done
1:  cmp rax, -1
    je Ltb_m1
    jmp Ltb_err_j
2:  mov r14, rax
    movzx eax, byte ptr [r12 + r14]
    cmp eax, ','
    je Ltb_a_cont
    cmp eax, ']'
    je Ltb_c_done
    IFNSPACE eax, 3f
    lea rdi, [r12 + r14 + 1]
    call Lspn
    lea r14, [r14 + rax + 1]
    movzx eax, byte ptr [r12 + r14]
    cmp eax, ','
    je Ltb_a_cont
    cmp eax, ']'
    je Ltb_c_done
3:  mov rdi, rbx
    mov rsi, r14
    call Ltext_to_blob
    cmp rax, -4
    jne 4f
    mov r14, qword ptr [rbx + JP_IERR]
    jmp Ltb_a_cont
4:  cmp rax, -3
    jne Ltb_err_j
    mov r14, qword ptr [rbx + JP_IERR]
    jmp Ltb_c_done
Ltb_a_cont:
    inc r14
    jmp Ltb_a_loop

# ---- strings ----------------------------------------------------------------
Ltb_sq:
    NONSTD
Ltb_dq:
    mov r15d, JSONB_TEXT            # opcode
    movzx r10d, byte ptr [r12 + r13]    # cDelim
    lea r14, [r13 + 1]
    lea r9, [rip + l_jisok]
1:  movzx eax, byte ptr [r12 + r14]
    cmp byte ptr [r9 + rax], 0
    je 2f
    inc r14
    jmp 1b
2:  cmp eax, r10d
    je 9f
    cmp eax, C_BS
    jne 6f
    inc r14
    movzx eax, byte ptr [r12 + r14]
    cmp eax, C_DQ
    je 3f
    cmp eax, C_BS
    je 3f
    cmp eax, '/'
    je 3f
    cmp eax, 'b'
    je 3f
    cmp eax, 'f'
    je 3f
    cmp eax, 'n'
    je 3f
    cmp eax, 'r'
    je 3f
    cmp eax, 't'
    je 3f
    cmp eax, 'u'
    jne 4f
    lea rdi, [r12 + r14 + 1]
    call Lis4hex                    # keeps r9, r10
    test rax, rax
    jz 41f
3:  cmp r15, JSONB_TEXT
    jne 8f
    mov r15d, JSONB_TEXTJ
    jmp 8f
41: movzx eax, byte ptr [r12 + r14]
4:  cmp eax, C_SQ
    je 5f
    cmp eax, '0'
    je 5f
    cmp eax, 'v'
    je 5f
    cmp eax, 0x0a
    je 5f
    cmp eax, 0xe2
    jne 42f
    cmp byte ptr [r12 + r14 + 1], 0x80
    jne Ltb_err_j
    movzx ecx, byte ptr [r12 + r14 + 2]
    cmp ecx, 0xa8
    je 5f
    cmp ecx, 0xa9
    je 5f
    jmp Ltb_err_j
42: cmp eax, 'x'
    jne 43f
    lea rdi, [r12 + r14 + 1]
    call Lis2hex                    # keeps r9, r10
    test rax, rax
    jnz 5f
    jmp Ltb_err_j
43: cmp eax, 0x0d
    jne Ltb_err_j
    cmp byte ptr [r12 + r14 + 1], 0x0a
    jne 5f
    inc r14
5:  mov r15d, JSONB_TEXT5
    NONSTD
    jmp 8f
6:  cmp eax, 0x1f
    jbe Ltb_err_j
    cmp eax, C_DQ
    jne 8f
    mov r15d, JSONB_TEXT5
8:  inc r14
    jmp 1b
9:  mov rdi, rbx
    mov rsi, r15
    mov rdx, r14
    sub rdx, r13
    dec rdx
    lea rcx, [r12 + r13 + 1]
    call Lblob_append_node
    lea rax, [r14 + 1]
    LEAVE

# ---- literals ---------------------------------------------------------------
Ltb_true:
    lea rdi, [r12 + r13]
    lea rsi, [rip + l_jtrue]
    mov edx, 4
    call Lstrneq
    test rax, rax
    jz Ltb_err_i
    movzx eax, byte ptr [r12 + r13 + 4]
    CTYPE ecx, rax
    test ecx, 6
    jnz Ltb_err_i
    mov rdi, rbx
    mov esi, JSONB_TRUE
    call Lblob_append_byte
    lea rax, [r13 + 4]
    LEAVE
Ltb_false:
    lea rdi, [r12 + r13]
    lea rsi, [rip + l_jfalse]
    mov edx, 5
    call Lstrneq
    test rax, rax
    jz Ltb_err_i
    movzx eax, byte ptr [r12 + r13 + 5]
    CTYPE ecx, rax
    test ecx, 6
    jnz Ltb_err_i
    mov rdi, rbx
    mov esi, JSONB_FALSE
    call Lblob_append_byte
    lea rax, [r13 + 5]
    LEAVE
Ltb_null:
    lea rdi, [r12 + r13]
    lea rsi, [rip + l_jnull]
    mov edx, 4
    call Lstrneq
    test rax, rax
    jz Ltb_default
    movzx eax, byte ptr [r12 + r13 + 4]
    CTYPE ecx, rax
    test ecx, 6
    jnz Ltb_default
    mov rdi, rbx
    mov esi, JSONB_NULL
    call Lblob_append_byte
    lea rax, [r13 + 4]
    LEAVE

# NaN / Inf spellings (aNanInfName[]): r14 = length, r15 = 1 FLOAT / 0 NULL
.macro TB_NAME lit, n, isfloat, next
    lea rdi, [r12 + r13]
    lea rsi, [rip + \lit]
    mov edx, \n
    call Lstrnieq
    test rax, rax
    jz \next
    movzx eax, byte ptr [r12 + r13 + \n]
    CTYPE ecx, rax
    test ecx, 6
    jnz \next
    mov r14d, \n
    mov r15d, \isfloat
    jmp Ltb_name_hit
.endm
Ltb_default:
    movzx eax, byte ptr [r12 + r13]
    or eax, 0x20
    cmp eax, 'i'
    je Ltb_d_i
    cmp eax, 'n'
    je Ltb_d_n
    cmp eax, 'q'
    je Ltb_d_q
    cmp eax, 's'
    je Ltb_d_s
    jmp Ltb_err_i
Ltb_d_i:
    TB_NAME l_jinf, 3, 1, Ltb_d_i2
Ltb_d_i2:
    TB_NAME l_jinfinity, 8, 1, Ltb_err_i
Ltb_d_n:
    TB_NAME l_jnan, 3, 0, Ltb_err_i
Ltb_d_q:
    TB_NAME l_jqnan, 4, 0, Ltb_err_i
Ltb_d_s:
    TB_NAME l_jsnan, 4, 0, Ltb_err_i
Ltb_name_hit:
    mov rdi, rbx
    test r15, r15
    jz 1f
    mov esi, JSONB_FLOAT
    mov edx, 5
    lea rcx, [rip + l_j9e999]
    call Lblob_append_node
    jmp 2f
1:  mov esi, JSONB_NULL
    call Lblob_append_byte
2:  NONSTD
    lea rax, [r13 + r14]
    LEAVE

# ---- numbers: r15 = t (bit 0 JSON5, bit 1 FLOAT), r10 = seenE ----------------
Ltb_plus:
    NONSTD
    xor r15d, r15d
    jmp Ltb_pn
Ltb_dot:
    movzx eax, byte ptr [r12 + r13 + 1]
    ISDIGIT eax, ecx
    ja Ltb_err_i
    NONSTD
    mov r15d, 3
    xor r10d, r10d
    jmp Ltb_pn2
Ltb_num:
    xor r15d, r15d
Ltb_pn:
    xor r10d, r10d
    movzx eax, byte ptr [r12 + r13]
    cmp eax, '0'
    ja Ltb_pn2
    jne Ltb_pn_sign
    # '0'
    movzx ecx, byte ptr [r12 + r13 + 1]
    cmp ecx, 'x'
    je 1f
    cmp ecx, 'X'
    jne 2f
1:  movzx edx, byte ptr [r12 + r13 + 2]
    CTYPE r8d, rdx
    test r8d, 8
    jz 2f
    NONSTD
    mov r15d, 1
    lea r14, [r13 + 3]
    jmp Ltb_hexrun
2:  ISDIGIT ecx, edx
    ja Ltb_pn2
    lea rax, [r13 + 1]
    mov qword ptr [rbx + JP_IERR], rax
    jmp Ltb_m1
Ltb_pn_sign:
    movzx ecx, byte ptr [r12 + r13 + 1]
    ISDIGIT ecx, edx
    jbe 5f
    cmp ecx, 'I'
    je 1f
    cmp ecx, 'i'
    jne 3f
1:  lea rdi, [r12 + r13 + 1]
    lea rsi, [rip + l_jinf]
    mov edx, 3
    call Lstrnieq                   # keeps r10
    test rax, rax
    jz 3f
    NONSTD
    mov rdi, rbx
    mov esi, JSONB_FLOAT
    cmp byte ptr [r12 + r13], '-'
    jne 2f
    mov edx, 6
    lea rcx, [rip + l_jm9e999]
    call Lblob_append_node
    jmp 21f
2:  mov edx, 5
    lea rcx, [rip + l_j9e999]
    call Lblob_append_node
21: lea rdi, [r12 + r13 + 4]
    lea rsi, [rip + l_jinity]
    mov edx, 5
    call Lstrnieq
    mov ecx, 4
    mov edx, 9
    test rax, rax
    cmovnz ecx, edx
    lea rax, [r13 + rcx]
    LEAVE
3:  movzx ecx, byte ptr [r12 + r13 + 1]
    cmp ecx, '.'
    jne Ltb_err_i
    NONSTD
    or r15, 1
    jmp Ltb_pn2
5:  cmp ecx, '0'
    jne Ltb_pn2
    movzx edx, byte ptr [r12 + r13 + 2]
    ISDIGIT edx, r8d
    ja 6f
    lea rax, [r13 + 1]
    mov qword ptr [rbx + JP_IERR], rax
    jmp Ltb_m1
6:  cmp edx, 'x'
    je 7f
    cmp edx, 'X'
    jne Ltb_pn2
7:  movzx r8d, byte ptr [r12 + r13 + 3]
    CTYPE r9d, r8
    test r9d, 8
    jz Ltb_pn2
    NONSTD
    or r15, 1
    lea r14, [r13 + 4]
Ltb_hexrun:
    movzx eax, byte ptr [r12 + r14]
    CTYPE ecx, rax
    test ecx, 8
    jz Ltb_pfin
    inc r14
    jmp Ltb_hexrun
Ltb_pn2:
    lea r14, [r13 + 1]
1:  movzx eax, byte ptr [r12 + r14]
    ISDIGIT eax, ecx
    jbe 8f
    cmp eax, '.'
    jne 2f
    test r15, 2
    jnz Ltb_err_j
    or r15, 2
    jmp 8f
2:  cmp eax, 'e'
    je 3f
    cmp eax, 'E'
    jne 9f
3:  movzx ecx, byte ptr [r12 + r14 - 1]
    cmp ecx, '0'
    jae 4f
    cmp ecx, '.'
    jne Ltb_err_j
    lea rdx, [r14 - 2]
    cmp rdx, r13
    jb Ltb_err_j
    movzx edx, byte ptr [r12 + rdx]
    ISDIGIT edx, r8d
    ja Ltb_err_j
    NONSTD
    or r15, 1
4:  test r10, r10
    jnz Ltb_err_j
    or r15, 2
    mov r10d, 1
    movzx eax, byte ptr [r12 + r14 + 1]
    cmp eax, '+'
    je 5f
    cmp eax, '-'
    jne 6f
5:  inc r14
    movzx eax, byte ptr [r12 + r14 + 1]
6:  ISDIGIT eax, ecx
    ja Ltb_err_j
8:  inc r14
    jmp 1b
9:  movzx ecx, byte ptr [r12 + r14 - 1]
    cmp ecx, '0'
    jae Ltb_pfin
    cmp ecx, '.'
    jne Ltb_err_j
    lea rdx, [r14 - 2]
    cmp rdx, r13
    jb Ltb_err_j
    movzx edx, byte ptr [r12 + rdx]
    ISDIGIT edx, r8d
    ja Ltb_err_j
    NONSTD
    or r15, 1
Ltb_pfin:
    cmp byte ptr [r12 + r13], '+'
    jne 1f
    inc r13
1:  mov rdi, rbx
    lea rsi, [r15 + JSONB_INT]
    mov rdx, r14
    sub rdx, r13
    lea rcx, [r12 + r13]
    call Lblob_append_node
    mov rax, r14
    LEAVE

# 0/1 Lconvert_text_to_blob(p, ctx|0) — jsonConvertTextToBlob (1 = error;
# with ctx the error is reported)
Lconvert_text_to_blob:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    xor esi, esi
    call Ltext_to_blob
    mov r13, rax
    cmp qword ptr [rbx + JP_OOM], 0
    je 1f
    mov r13, -1
1:  cmp r13, 0
    jle 5f
    mov r14, qword ptr [rbx + JP_JSON]
2:  movzx eax, byte ptr [r14 + r13]
    IFNSPACE eax, 3f
    inc r13
    jmp 2b
3:  test eax, eax
    jz 9f
    lea rdi, [r14 + r13]
    call Lws5
    add r13, rax
    cmp byte ptr [r14 + r13], 0
    je 4f
    test r12, r12
    jz 31f
    mov rdi, r12
    call Lmalformed
31: mov rdi, rbx
    call Ljp_reset
    mov eax, 1
    LEAVE
4:  mov qword ptr [rbx + JP_NONSTD], 1
    jmp 9f
5:  test r12, r12
    jz 6f
    mov rdi, r12
    cmp qword ptr [rbx + JP_OOM], 0
    je 51f
    call Lnomem
    jmp 6f
51: call Lmalformed
6:  mov rdi, rbx
    call Ljp_reset
    mov eax, 1
    LEAVE
9:  xor eax, eax
    LEAVE

# ===========================================================================
#  JSONB → text
# ===========================================================================

# next Lblob_to_text(p, i, js) — jsonTranslateBlobToText
# rbx = p, r12 = i, r13 = js, r14 = n, r15 = sz; x25 (zIn) → [rbp + S25],
# x26 → [rbp + S26], x27 → [rbp + S27], x28 → [rbp + S28]; [rsp] 32 bytes of
# digits. The INT5 loop keeps k = r9, u = r10, bOverflow = esi, zIn = r8.
Lblob_to_text:
    ENTER 40
    sub rsp, 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    call Lpayload_size
    mov r14, rax                    # n
    mov r15, rdx                    # sz
    test r14, r14
    jnz 1f
    or qword ptr [r13 + JS_ERR], JSTRING_MALFORMED
    mov rax, qword ptr [rbx + JP_NBLOB]
    inc rax
    LEAVE
1:  mov rax, qword ptr [rbx + JP_BLOB]
    movzx ecx, byte ptr [rax + r12]
    and ecx, 0x0f
    add rax, r12
    add rax, r14                    # zIn = payload
    mov qword ptr [rbp + S25], rax
    cmp ecx, JSONB_NULL
    jne 2f
    lea rsi, [rip + l_jnull]
    mov edx, 4
    jmp 3f
2:  cmp ecx, JSONB_TRUE
    jne 21f
    lea rsi, [rip + l_jtrue]
    mov edx, 4
    jmp 3f
21: cmp ecx, JSONB_FALSE
    jne 4f
    lea rsi, [rip + l_jfalse]
    mov edx, 5
3:  mov rdi, r13
    call Ljs_raw
    lea rax, [r12 + 1]
    LEAVE
4:  cmp ecx, JSONB_INT
    je 41f
    cmp ecx, JSONB_FLOAT
    jne 5f
41: test r15, r15
    jz Lbt_malformed
    mov rdi, r13
    mov rsi, rax
    mov rdx, r15
    call Ljs_raw
    jmp Lbt_end
5:  cmp ecx, JSONB_INT5
    jne 6f
    test r15, r15
    jz Lbt_malformed
    mov r9d, 2                      # k
    movzx eax, byte ptr [rax]
    cmp eax, '-'
    jne 51f
    mov rdi, r13
    mov esi, '-'
    call Ljs_char
    mov r9d, 3
    jmp 52f
51: cmp eax, '+'
    jne 52f
    inc r9
52: mov r8, qword ptr [rbp + S25]
    xor r10d, r10d                  # u
    xor esi, esi                    # bOverflow
53: cmp r9, r15
    jae 55f
    movzx eax, byte ptr [r8 + r9]
    CTYPE edx, rax
    test edx, 8
    jnz 54f
    or qword ptr [r13 + JS_ERR], JSTRING_MALFORMED
    jmp 55f
54: mov rdx, r10
    shr rdx, 60
    jz 541f
    mov esi, 1
    jmp 542f
541:
    HEXVAL rdx, rax
    shl r10, 4
    add r10, rdx
542: inc r9
    jmp 53b
55: test esi, esi
    jz 56f
    mov rdi, r13
    lea rsi, [rip + l_j90e999]
    mov edx, 7
    call Ljs_raw
    jmp Lbt_end
56: mov rdi, rsp
    mov rsi, r10
    call Lu64_dec
    mov rdx, rax
    sub rdx, rsp
    mov rsi, rsp
    mov rdi, r13
    call Ljs_raw
    jmp Lbt_end
6:  cmp ecx, JSONB_FLOAT5
    jne 7f
    test r15, r15
    jz Lbt_malformed
    mov qword ptr [rbp + S26], 0
    cmp byte ptr [rax], '-'
    jne 61f
    mov rdi, r13
    mov esi, '-'
    call Ljs_char
    inc qword ptr [rbp + S26]
61: mov rax, qword ptr [rbp + S25]
    mov rcx, qword ptr [rbp + S26]
    cmp byte ptr [rax + rcx], '.'
    jne 62f
    mov rdi, r13
    mov esi, '0'
    call Ljs_char
62: mov rcx, qword ptr [rbp + S26]
    cmp rcx, r15
    jae Lbt_end
    mov rax, qword ptr [rbp + S25]
    movzx esi, byte ptr [rax + rcx]
    mov rdi, r13
    call Ljs_char
    mov rax, qword ptr [rbp + S25]
    mov rcx, qword ptr [rbp + S26]
    cmp byte ptr [rax + rcx], '.'
    jne 64f
    lea rdx, [rcx + 1]
    cmp rdx, r15
    je 63f
    movzx edx, byte ptr [rax + rdx]
    ISDIGIT edx, r8d
    jbe 64f
63: mov rdi, r13
    mov esi, '0'
    call Ljs_char
64: inc qword ptr [rbp + S26]
    jmp 62b
7:  cmp ecx, JSONB_TEXTJ
    ja 8f
    # TEXT / TEXTJ
    mov rdi, r13
    mov esi, C_DQ
    call Ljs_char
    mov rdi, r13
    mov rsi, qword ptr [rbp + S25]
    mov rdx, r15
    call Ljs_raw
    mov rdi, r13
    mov esi, C_DQ
    call Ljs_char
    jmp Lbt_end
8:  cmp ecx, JSONB_TEXT5
    jne 9f
    mov rdi, r13
    mov esi, C_DQ
    call Ljs_char
    mov rax, qword ptr [rbp + S25]
    mov qword ptr [rbp + S26], rax  # zIn
    mov qword ptr [rbp + S27], r15  # sz2
80: cmp qword ptr [rbp + S27], 0
    je 89f
    mov rax, qword ptr [rbp + S26]
    mov rcx, qword ptr [rbp + S27]
    xor edx, edx                    # k
81: cmp rdx, rcx
    jae 82f
    movzx r8d, byte ptr [rax + rdx]
    cmp r8d, C_BS
    je 82f
    cmp r8d, C_DQ
    je 82f
    inc rdx
    jmp 81b
82: mov qword ptr [rbp + S28], rdx
    test rdx, rdx
    jz 83f
    mov rdi, r13
    mov rsi, rax
    call Ljs_raw
    mov rdx, qword ptr [rbp + S28]
    cmp rdx, qword ptr [rbp + S27]
    jae 89f
    add qword ptr [rbp + S26], rdx
    sub qword ptr [rbp + S27], rdx
83: mov rax, qword ptr [rbp + S26]
    cmp byte ptr [rax], C_DQ
    jne 84f
    mov rdi, r13
    lea rsi, [rip + l_jesc_dq]
    mov edx, 2
    call Ljs_raw
    inc qword ptr [rbp + S26]
    dec qword ptr [rbp + S27]
    jmp 80b
84: cmp qword ptr [rbp + S27], 2
    jae 85f
    or qword ptr [r13 + JS_ERR], JSTRING_MALFORMED
    jmp 89f
85: movzx ecx, byte ptr [rax + 1]
    cmp ecx, C_SQ
    jne 851f
    mov rdi, r13
    mov esi, C_SQ
    call Ljs_char
    jmp 88f
851: cmp ecx, 'v'
    jne 852f
    mov rdi, r13
    lea rsi, [rip + l_jesc_u0009]
    mov edx, 6
    call Ljs_raw
    jmp 88f
852: cmp ecx, 'x'
    jne 853f
    cmp qword ptr [rbp + S27], 4
    jae 8521f
    or qword ptr [r13 + JS_ERR], JSTRING_MALFORMED
    mov qword ptr [rbp + S27], 2
    jmp 88f
8521: mov rdi, r13
    lea rsi, [rip + l_jesc_u00]
    mov edx, 4
    call Ljs_raw
    mov rdi, r13
    mov rsi, qword ptr [rbp + S26]
    add rsi, 2
    mov edx, 2
    call Ljs_raw
    add qword ptr [rbp + S26], 2
    sub qword ptr [rbp + S27], 2
    jmp 88f
853: cmp ecx, '0'
    jne 854f
    mov rdi, r13
    lea rsi, [rip + l_jesc_u0000]
    mov edx, 6
    call Ljs_raw
    jmp 88f
854: cmp ecx, 0x0d
    jne 855f
    cmp qword ptr [rbp + S27], 2
    jbe 88f
    cmp byte ptr [rax + 2], 0x0a
    jne 88f
    inc qword ptr [rbp + S26]
    dec qword ptr [rbp + S27]
    jmp 88f
855: cmp ecx, 0x0a
    je 88f
    cmp ecx, 0xe2
    jne 857f
    cmp qword ptr [rbp + S27], 4
    jb 856f
    cmp byte ptr [rax + 2], 0x80
    jne 856f
    movzx edx, byte ptr [rax + 3]
    cmp edx, 0xa8
    je 8551f
    cmp edx, 0xa9
    jne 856f
8551: add qword ptr [rbp + S26], 2
    sub qword ptr [rbp + S27], 2
    jmp 88f
856: or qword ptr [r13 + JS_ERR], JSTRING_MALFORMED
    mov qword ptr [rbp + S27], 2
    jmp 88f
857: mov rdi, r13
    mov rsi, rax
    mov edx, 2
    call Ljs_raw
88: add qword ptr [rbp + S26], 2
    sub qword ptr [rbp + S27], 2
    jmp 80b
89: mov rdi, r13
    mov esi, C_DQ
    call Ljs_char
    jmp Lbt_end
9:  cmp ecx, JSONB_TEXTRAW
    jne 10f
    mov rdi, r13
    mov rsi, rax
    mov rdx, r15
    call Ljs_string
    jmp Lbt_end
10: cmp ecx, JSONB_ARRAY
    jne 11f
    mov rdi, r13
    mov esi, '['
    call Ljs_char
    lea rax, [r12 + r14]            # j
    mov qword ptr [rbp + S26], rax
    add rax, r15                    # iEnd
    mov qword ptr [rbp + S27], rax
101: mov rsi, qword ptr [rbp + S26]
    cmp rsi, qword ptr [rbp + S27]
    jae 102f
    cmp qword ptr [r13 + JS_ERR], 0
    jne 102f
    mov rdi, rbx
    mov rdx, r13
    call Lblob_to_text
    mov qword ptr [rbp + S26], rax
    mov rdi, r13
    mov esi, ','
    call Ljs_char
    jmp 101b
102: mov rax, qword ptr [rbp + S26]
    cmp rax, qword ptr [rbp + S27]
    jbe 103f
    or qword ptr [r13 + JS_ERR], JSTRING_MALFORMED
103: test r15, r15
    jz 104f
    mov rdi, r13
    call Ljs_trim1
104: mov rdi, r13
    mov esi, ']'
    call Ljs_char
    jmp Lbt_end
11: cmp ecx, JSONB_OBJECT
    jne Lbt_malformed
    mov qword ptr [rbp + S28], 0    # x
    mov rdi, r13
    mov esi, '{'
    call Ljs_char
    lea rax, [r12 + r14]
    mov qword ptr [rbp + S26], rax
    add rax, r15
    mov qword ptr [rbp + S27], rax
111: mov rsi, qword ptr [rbp + S26]
    cmp rsi, qword ptr [rbp + S27]
    jae 112f
    cmp qword ptr [r13 + JS_ERR], 0
    jne 112f
    mov rdi, rbx
    mov rdx, r13
    call Lblob_to_text
    mov qword ptr [rbp + S26], rax
    mov esi, ':'
    mov eax, ','
    test qword ptr [rbp + S28], 1
    cmovnz esi, eax
    inc qword ptr [rbp + S28]
    mov rdi, r13
    call Ljs_char
    jmp 111b
112: test qword ptr [rbp + S28], 1
    jnz 113f
    mov rax, qword ptr [rbp + S26]
    cmp rax, qword ptr [rbp + S27]
    jbe 114f
113: or qword ptr [r13 + JS_ERR], JSTRING_MALFORMED
114: test r15, r15
    jz 115f
    mov rdi, r13
    call Ljs_trim1
115: mov rdi, r13
    mov esi, '}'
    call Ljs_char
    jmp Lbt_end
Lbt_malformed:
    or qword ptr [r13 + JS_ERR], JSTRING_MALFORMED
Lbt_end:
    lea rax, [r12 + r14]
    add rax, r15
    LEAVE

# 0/1 Larg_might_be_binary(slot*) — jsonFuncArgMightBeBinary
# rbx = ptr, r12 = len, r13 = the first byte's type; [rsp] a JsonParse
Larg_might_be_binary:
    ENTER
    sub rsp, JP_SIZE
    cmp qword ptr [rdi], V_BLOB
    jne 8f
    mov rbx, qword ptr [rdi + 8]    # ptr, len
    mov r12, qword ptr [rdi + 16]
    cmp r12, 1
    jl 8f
    movzx r13d, byte ptr [rbx]
    and r13d, 0x0f
    cmp r13d, JSONB_OBJECT
    ja 8f
    mov rdi, rsp
    call Ljp_zero
    mov qword ptr [rsp + JP_BLOB], rbx
    mov qword ptr [rsp + JP_NBLOB], r12
    mov rdi, rsp
    xor esi, esi
    call Lpayload_size
    test rax, rax
    jz 8f
    lea rcx, [rax + rdx]
    cmp rcx, r12
    jne 8f
    cmp r13d, JSONB_FALSE
    ja 7f
    test rdx, rdx
    jnz 8f
7:  mov eax, 1
    LEAVE
8:  xor eax, eax
    LEAVE

# k Larray_count(p, iRoot) — jsonbArrayCount
# rbx = p, r12 = iRoot, r13 = n, r14 = iEnd, r15 = i, x24 (k) → [rbp + S24]
Larray_count:
    ENTER 40
    mov rbx, rdi
    mov r12, rsi
    call Lpayload_size
    mov r13, rax                    # n
    lea r14, [r12 + rax]
    add r14, rdx                    # iEnd
    lea r15, [r12 + rax]            # i
    mov qword ptr [rbp + S24], 0    # k
1:  test r13, r13
    jz 2f
    cmp r15, r14
    jae 2f
    mov rdi, rbx
    mov rsi, r15
    call Lpayload_size
    mov r13, rax
    add r15, rax
    add r15, rdx
    inc qword ptr [rbp + S24]
    jmp 1b
2:  mov rax, qword ptr [rbp + S24]
    LEAVE

# Lafter_edit(p, iRoot) — jsonAfterEditSizeAdjust
Lafter_edit:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, qword ptr [rbx + JP_NBLOB]
    mov rax, qword ptr [rbx + JP_NALLOC]
    mov qword ptr [rbx + JP_NBLOB], rax
    call Lpayload_size
    mov qword ptr [rbx + JP_NBLOB], r13
    add rdx, qword ptr [rbx + JP_DELTA]
    mov edx, edx                    # & 0xffffffff
    mov rdi, rbx
    mov rsi, r12
    call Lblob_chsize
    add qword ptr [rbx + JP_DELTA], rax
    LEAVE

# Lblob_edit(p, iDel, nDel, aIns|0, nIns) — jsonBlobEdit
# rbx = p, r12 = iDel, r13 = nDel, r14 = aIns, r15 = nIns, x24 (d) → [rbp + S24]
Lblob_edit:
    ENTER 40
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    mov rax, r15
    sub rax, r13                    # d
    mov qword ptr [rbp + S24], rax
    jz 5f
    mov rsi, qword ptr [rbx + JP_NBLOB]
    add rsi, rax
    cmp rsi, qword ptr [rbx + JP_NALLOC]
    jle 1f
    mov rdi, rbx
    call Lblob_expand
    cmp qword ptr [rbx + JP_OOM], 0
    jne 9f
1:  mov rax, qword ptr [rbx + JP_BLOB]
    lea rdi, [rax + r12]
    add rdi, r15
    lea rsi, [rax + r12]
    add rsi, r13
    mov rdx, qword ptr [rbx + JP_NBLOB]
    sub rdx, r12
    sub rdx, r13
    call Lmemmove
    mov rax, qword ptr [rbp + S24]
    add qword ptr [rbx + JP_NBLOB], rax
    add qword ptr [rbx + JP_DELTA], rax
5:  test r15, r15
    jz 9f
    test r14, r14
    jz 9f
    mov rdi, qword ptr [rbx + JP_BLOB]
    add rdi, r12
    mov rsi, r14
    mov rdx, r15
    call Lmemcpy
9:  LEAVE

# n Lbytes_to_bypass(z, n) — jsonBytesToBypass (leaf; clobbers rax, rcx,
# rdx, r8)
Lbytes_to_bypass:
    xor eax, eax
1:  lea rcx, [rax + 1]
    cmp rcx, rsi
    jae 9f
    cmp byte ptr [rdi + rax], C_BS
    jne 9f
    movzx edx, byte ptr [rdi + rcx]
    cmp edx, 0x0a
    jne 2f
    add rax, 2
    jmp 1b
2:  cmp edx, 0x0d
    jne 3f
    lea r8, [rax + 2]
    cmp r8, rsi
    jae 21f
    cmp byte ptr [rdi + r8], 0x0a
    jne 21f
    add rax, 3
    jmp 1b
21: add rax, 2
    jmp 1b
3:  cmp edx, 0xe2
    jne 9f
    lea r8, [rax + 3]
    cmp r8, rsi
    jae 9f
    cmp byte ptr [rdi + rax + 2], 0x80
    jne 9f
    movzx edx, byte ptr [rdi + rax + 3]
    cmp edx, 0xa8
    je 4f
    cmp edx, 0xa9
    jne 9f
4:  add rax, 4
    jmp 1b
9:  ret

# (size, cp) Lunescape_one(z, n) — jsonUnescapeOneChar (z[0] == '\\'):
# rax = size, rdx = cp. rbx = z, r12 = n, r13 = v / nSkip
Lunescape_one:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    cmp r12, 2
    jb Lu_inv_n
    movzx eax, byte ptr [rbx + 1]
    cmp eax, 'u'
    jne 2f
    cmp r12, 6
    jb Lu_inv_n
    lea rdi, [rbx + 2]
    call Lhex4
    mov r13, rax                    # v
    mov ecx, r13d
    and ecx, 0xfc00
    cmp ecx, 0xd800
    jne 1f
    cmp r12, 12
    jb 1f
    cmp byte ptr [rbx + 6], C_BS
    jne 1f
    cmp byte ptr [rbx + 7], 'u'
    jne 1f
    lea rdi, [rbx + 8]
    call Lhex4
    mov ecx, eax
    and ecx, 0xfc00
    cmp ecx, 0xdc00
    jne 1f
    mov ecx, r13d
    and ecx, 0x3ff
    shl ecx, 10
    and eax, 0x3ff
    add eax, ecx
    add eax, 0x10000
    mov edx, eax
    mov eax, 12
    jmp Lu_ret
1:  mov rdx, r13
    mov eax, 6
    jmp Lu_ret
2:  mov edx, 8
    cmp eax, 'b'
    je Lu_2
    mov edx, 12
    cmp eax, 'f'
    je Lu_2
    mov edx, 10
    cmp eax, 'n'
    je Lu_2
    mov edx, 13
    cmp eax, 'r'
    je Lu_2
    mov edx, 9
    cmp eax, 't'
    je Lu_2
    mov edx, 11
    cmp eax, 'v'
    je Lu_2
    mov edx, 0
    cmp eax, '0'
    je Lu_2
    mov edx, eax
    cmp eax, C_SQ
    je Lu_2
    cmp eax, C_DQ
    je Lu_2
    cmp eax, '/'
    je Lu_2
    cmp eax, C_BS
    je Lu_2
    cmp eax, 'x'
    jne 3f
    cmp r12, 4
    jb Lu_inv_n
    movzx ecx, byte ptr [rbx + 2]
    HEXVAL r8, rcx
    movzx ecx, byte ptr [rbx + 3]
    HEXVAL r9, rcx
    shl r8d, 4
    or r8d, r9d
    mov edx, r8d
    mov eax, 4
    jmp Lu_ret
3:  cmp eax, 0xe2
    je 4f
    cmp eax, 0x0d
    je 4f
    cmp eax, 0x0a
    jne Lu_inv_2
4:  mov rdi, rbx
    mov rsi, r12
    call Lbytes_to_bypass
    mov r13, rax                    # nSkip
    test r13, r13
    jz Lu_inv_n
    cmp r13, r12
    jne 5f
    xor edx, edx
    mov rax, r12
    jmp Lu_ret
5:  movzx ecx, byte ptr [rbx + r13]
    lea rdi, [rbx + r13]
    mov rsi, r12
    sub rsi, r13
    cmp ecx, C_BS
    jne 6f
    call Lunescape_one
    add rax, r13
    jmp Lu_ret
6:  call Lutf8_read_limited         # rax = cp, rdx = size
    mov rcx, rax
    lea rax, [rdx + r13]
    mov rdx, rcx
    jmp Lu_ret
Lu_2:
    mov eax, 2
    jmp Lu_ret
Lu_inv_2:
    mov edx, JSON_INVALID_CHAR
    mov eax, 2
    jmp Lu_ret
Lu_inv_n:
    mov edx, JSON_INVALID_CHAR
    mov rax, r12
Lu_ret:
    pop r13
    pop r12
    pop rbx
    ret

# v Lhex4(z) — jsonHexToInt4 (leaf; clobbers rcx, rdx, r8)
Lhex4:
    xor eax, eax
    xor r8d, r8d
1:  movzx ecx, byte ptr [rdi + r8]
    HEXVAL rdx, rcx
    shl eax, 4
    or eax, edx
    inc r8
    cmp r8, 4
    jb 1b
    ret

# 0/1 Llabel_compare(zl, nl, rawl, zr, nr, rawr) — jsonLabelCompare
# rbx = zl, r12 = nl, r13 = rawl, r14 = zr, r15 = nr; x24 (rawr) → [rbp + S24],
# x25 (cLeft) → [rbp + S25], x26 (cRight) → [rbp + S26]
Llabel_compare:
    ENTER 40
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    mov qword ptr [rbp + S24], r9
    test r13, r13
    jz 1f
    test r9, r9
    jz 1f
    # both raw: memcmp
    cmp r12, r15
    jne 8f
    xor ecx, ecx
0:  cmp rcx, r12
    jae 7f
    movzx eax, byte ptr [rbx + rcx]
    cmp al, byte ptr [r14 + rcx]
    jne 8f
    inc rcx
    jmp 0b
1:  # jsonLabelCompareEscaped
    test r12, r12
    jnz 11f
    mov qword ptr [rbp + S25], 0
    jmp 2f
11: movzx eax, byte ptr [rbx]
    test r13, r13
    jnz 12f
    cmp eax, C_BS
    je 14f
12: mov qword ptr [rbp + S25], rax
    cmp eax, 0xc0
    jb 13f
    mov rdi, rbx
    mov rsi, r12
    call Lutf8_read_limited
    mov qword ptr [rbp + S25], rax
    add rbx, rdx
    sub r12, rdx
    jmp 2f
13: inc rbx
    dec r12
    jmp 2f
14: mov rdi, rbx
    mov rsi, r12
    call Lunescape_one
    mov qword ptr [rbp + S25], rdx
    add rbx, rax
    sub r12, rax
2:  test r15, r15
    jnz 21f
    mov qword ptr [rbp + S26], 0
    jmp 3f
21: movzx eax, byte ptr [r14]
    cmp qword ptr [rbp + S24], 0
    jne 22f
    cmp eax, C_BS
    je 24f
22: mov qword ptr [rbp + S26], rax
    cmp eax, 0xc0
    jb 23f
    mov rdi, r14
    mov rsi, r15
    call Lutf8_read_limited
    mov qword ptr [rbp + S26], rax
    add r14, rdx
    sub r15, rdx
    jmp 3f
23: inc r14
    dec r15
    jmp 3f
24: mov rdi, r14
    mov rsi, r15
    call Lunescape_one
    mov qword ptr [rbp + S26], rdx
    add r14, rax
    sub r15, rax
3:  mov rax, qword ptr [rbp + S25]
    cmp rax, qword ptr [rbp + S26]
    jne 8f
    test rax, rax
    jnz 1b
7:  mov eax, 1
    LEAVE
8:  xor eax, eax
    LEAVE

# ===========================================================================
#  paths: jsonLookupStep and friends
# ===========================================================================

# rc Lcreate_edit_sub(p, pIns, zTail) — jsonCreateEditSubstructure
Lcreate_edit_sub:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, r12
    call Ljp_zero
    movzx eax, byte ptr [r13]
    test eax, eax
    jnz 1f
    mov rcx, qword ptr [rbx + JP_AINS]
    mov qword ptr [r12 + JP_BLOB], rcx
    mov rcx, qword ptr [rbx + JP_NINS]
    mov qword ptr [r12 + JP_NBLOB], rcx
    xor eax, eax
    LEAVE
1:  mov qword ptr [r12 + JP_NBLOB], 1
    lea rcx, [rip + l_jemptyobj]
    cmp eax, '.'
    jne 11f
    inc rcx
11: mov qword ptr [r12 + JP_BLOB], rcx
    mov rcx, qword ptr [rbx + JP_EEDIT]
    mov qword ptr [r12 + JP_EEDIT], rcx
    mov rcx, qword ptr [rbx + JP_NINS]
    mov qword ptr [r12 + JP_NINS], rcx
    mov rcx, qword ptr [rbx + JP_AINS]
    mov qword ptr [r12 + JP_AINS], rcx
    mov rdi, r12
    xor esi, esi
    mov rdx, r13
    xor ecx, ecx
    call Llookup_step
    mov rcx, qword ptr [r12 + JP_OOM]
    test rcx, rcx
    jz 2f
    mov qword ptr [rbx + JP_OOM], rcx
2:  LEAVE

# frame of Llookup_step (at [rsp], below the ENTER frame)
.equ LS_V,    0                     # JsonParse v
.equ LS_HDR,  JP_SIZE               # label header (5 bytes)
.equ LS_RC,   JP_SIZE + 8
.equ LS_FRAME, JP_SIZE + 16

# u32 Llookup_step(p, iRoot, zPath, iLabel) — jsonLookupStep
# rbx = p, r12 = iRoot, r13 = zPath, r14 = iLabel, r15 = sz / zKey / k (u32);
# .key: x24 (nKey) → [rbp + S24], x25 (rawKey) → [rbp + S25],
# x26 (path chars used) → [rbp + S26], x27 (j) → [rbp + S27],
# x28 (iEnd / header length) → [rbp + S28];
# [N]: x24 (i) → [rbp + S24], j, iEnd as above
Llookup_step:
    ENTER 40
    sub rsp, LS_FRAME
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    movzx eax, byte ptr [r13]
    test eax, eax
    jnz Lls_step
    # end of the path: apply the edit
    cmp qword ptr [rbx + JP_EEDIT], 0
    je 5f
    mov rdi, rbx
    mov rsi, qword ptr [rbx + JP_NINS]
    call Lblob_make_editable
    test rax, rax
    jz 5f
    mov rdi, rbx
    mov rsi, r12
    call Lpayload_size
    lea r15, [rax + rdx]            # sz
    mov rax, qword ptr [rbx + JP_EEDIT]
    cmp rax, JEDIT_DEL
    jne 2f
    test r14, r14
    jz 1f
    mov rcx, r12
    sub rcx, r14
    add r15, rcx
    mov r12, r14
1:  mov rdi, rbx
    mov rsi, r12
    mov rdx, r15
    xor ecx, ecx
    xor r8d, r8d
    call Lblob_edit
    jmp 5f
2:  cmp rax, JEDIT_INS
    je 5f
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r15
    mov rcx, qword ptr [rbx + JP_AINS]
    mov r8, qword ptr [rbx + JP_NINS]
    call Lblob_edit
5:  mov qword ptr [rbx + JP_ILABEL], r14
    mov rax, r12
    LEAVE
Lls_step:
    cmp eax, '.'
    je Lls_dot
    cmp eax, '['
    je Lls_brk
Lls_patherr:
    mov eax, LOOKUP_PATHERROR
    LEAVE
Lls_notfound:
    mov eax, LOOKUP_NOTFOUND
    LEAVE
Lls_error:
    mov eax, LOOKUP_ERROR
    LEAVE

# ---- .key / ."key" ----------------------------------------------------------
Lls_dot:
    mov qword ptr [rbp + S25], 1    # rawKey
    inc r13                         # zPath++
    movzx eax, byte ptr [r13]
    cmp eax, C_DQ
    jne 3f
    lea r15, [r13 + 1]              # zKey
    mov ecx, 1
1:  movzx eax, byte ptr [r13 + rcx]
    test eax, eax
    jz Lls_patherr
    cmp eax, C_DQ
    je 2f
    inc rcx
    jmp 1b
2:  lea rdx, [rcx - 1]
    mov qword ptr [rbp + S24], rdx  # nKey
    inc rcx
    mov qword ptr [rbp + S26], rcx
    xor eax, eax                    # rawKey = no '\\' in the key
21: cmp rax, rdx
    jae 5f
    movzx r8d, byte ptr [r15 + rax]
    inc rax
    cmp r8d, C_BS
    jne 21b
    mov qword ptr [rbp + S25], 0
    jmp 5f
3:  mov r15, r13
    xor ecx, ecx
4:  movzx eax, byte ptr [r13 + rcx]
    test eax, eax
    jz 41f
    cmp eax, '.'
    je 41f
    cmp eax, '['
    je 41f
    inc rcx
    jmp 4b
41: mov qword ptr [rbp + S26], rcx
    mov qword ptr [rbp + S24], rcx
    test rcx, rcx
    jz Lls_patherr
5:  mov rax, qword ptr [rbx + JP_BLOB]
    movzx eax, byte ptr [rax + r12]
    and eax, 0x0f
    cmp eax, JSONB_OBJECT
    jne Lls_notfound
    mov rdi, rbx
    mov rsi, r12
    call Lpayload_size
    lea rcx, [r12 + rax]            # j: a label
    mov qword ptr [rbp + S27], rcx
    add rcx, rdx                    # iEnd
    mov qword ptr [rbp + S28], rcx
6:  mov rsi, qword ptr [rbp + S27]
    cmp rsi, qword ptr [rbp + S28]
    jae 9f
    mov rax, qword ptr [rbx + JP_BLOB]
    movzx eax, byte ptr [rax + rsi]
    and eax, 0x0f
    cmp eax, JSONB_TEXT
    jb Lls_error
    cmp eax, JSONB_TEXTRAW
    ja Lls_error
    mov qword ptr [rsp + LS_RC], rax    # label type
    mov rdi, rbx
    call Lpayload_size
    test rax, rax
    jz Lls_error
    mov rcx, qword ptr [rbp + S27]
    add rcx, rax                    # k
    lea r8, [rcx + rdx]
    cmp r8, qword ptr [rbp + S28]
    jae Lls_error
    mov qword ptr [rsp + LS_V], rcx     # (k, sz) scratch
    mov qword ptr [rsp + LS_V + 8], rdx
    mov rax, qword ptr [rsp + LS_RC]
    xor r9d, r9d                    # rawLabel
    cmp rax, JSONB_TEXT
    je 61f
    cmp rax, JSONB_TEXTRAW
    jne 62f
61: mov r9d, 1
62: add rcx, qword ptr [rbx + JP_BLOB]
    mov r8, rdx
    mov rdi, r15
    mov rsi, qword ptr [rbp + S24]
    mov rdx, qword ptr [rbp + S25]
    call Llabel_compare
    mov rcx, qword ptr [rsp + LS_V]
    add rcx, qword ptr [rsp + LS_V + 8] # v / next j
    test rax, rax
    jz 7f
    # found: rcx = v
    mov rax, qword ptr [rbx + JP_BLOB]
    movzx eax, byte ptr [rax + rcx]
    and eax, 0x0f
    cmp eax, JSONB_OBJECT
    ja Lls_error
    mov qword ptr [rsp + LS_V], rcx
    mov rdi, rbx
    mov rsi, rcx
    call Lpayload_size
    test rax, rax
    jz Lls_error
    mov rsi, qword ptr [rsp + LS_V]
    lea rcx, [rsi + rax]
    add rcx, rdx
    cmp rcx, qword ptr [rbp + S28]
    ja Lls_error
    mov rdi, rbx
    mov rdx, r13
    add rdx, qword ptr [rbp + S26]
    mov rcx, qword ptr [rbp + S27]
    call Llookup_step
    jmp Lls_adjust_ret
7:  mov qword ptr [rbp + S27], rcx
    mov rax, qword ptr [rbx + JP_BLOB]
    movzx eax, byte ptr [rax + rcx]
    and eax, 0x0f
    cmp eax, JSONB_OBJECT
    ja Lls_error
    mov rdi, rbx
    mov rsi, rcx
    call Lpayload_size
    test rax, rax
    jz Lls_error
    add rax, rdx
    add qword ptr [rbp + S27], rax
    jmp 6b
9:  mov rax, qword ptr [rbp + S27]
    cmp rax, qword ptr [rbp + S28]
    ja Lls_error
    cmp qword ptr [rbx + JP_EEDIT], JEDIT_INS
    jb Lls_notfound
    # insert "key": value at j
    lea rdi, [rsp + LS_HDR]
    mov esi, JSONB_TEXTRAW
    mov eax, JSONB_TEXT5
    cmp qword ptr [rbp + S25], 0
    cmove esi, eax
    mov rdx, qword ptr [rbp + S24]
    call Lhdr
    mov qword ptr [rbp + S28], rax  # ix.nBlob
    mov rdi, rbx
    lea rsi, [rsp + LS_V]
    mov rdx, r13
    add rdx, qword ptr [rbp + S26]
    call Lcreate_edit_sub
    mov qword ptr [rsp + LS_RC], rax
    cmp eax, LOOKUP_PATHERROR
    jae 99f
    mov rax, qword ptr [rbp + S28]
    add rax, qword ptr [rbp + S24]
    add rax, qword ptr [rsp + LS_V + JP_NBLOB]
    mov qword ptr [rbp + S26], rax  # nIns
    mov rdi, rbx
    mov rsi, rax
    call Lblob_make_editable
    test rax, rax
    jz 99f
    mov rdi, rbx
    mov rsi, qword ptr [rbp + S27]
    xor edx, edx
    xor ecx, ecx
    mov r8, qword ptr [rbp + S26]
    call Lblob_edit
    cmp qword ptr [rbx + JP_OOM], 0
    jne 99f
    mov rdi, qword ptr [rbx + JP_BLOB]
    add rdi, qword ptr [rbp + S27]
    lea rsi, [rsp + LS_HDR]
    mov rdx, qword ptr [rbp + S28]
    call Lmemcpy
    mov rdi, qword ptr [rbx + JP_BLOB]
    add rdi, qword ptr [rbp + S27]
    add rdi, qword ptr [rbp + S28]
    mov rsi, r15
    mov rdx, qword ptr [rbp + S24]
    call Lmemcpy
    mov rdi, qword ptr [rbx + JP_BLOB]
    add rdi, qword ptr [rbp + S27]
    add rdi, qword ptr [rbp + S28]
    add rdi, qword ptr [rbp + S24]
    mov rsi, qword ptr [rsp + LS_V + JP_BLOB]
    mov rdx, qword ptr [rsp + LS_V + JP_NBLOB]
    call Lmemcpy
    cmp qword ptr [rbx + JP_DELTA], 0
    je 99f
    mov rdi, rbx
    mov rsi, r12
    call Lafter_edit
99: mov rax, qword ptr [rsp + LS_RC]
    LEAVE

# after a recursive step: fix the container's size, return its rc
Lls_adjust_ret:
    mov qword ptr [rsp + LS_RC], rax
    cmp qword ptr [rbx + JP_DELTA], 0
    je 1f
    mov rdi, rbx
    mov rsi, r12
    call Lafter_edit
1:  mov rax, qword ptr [rsp + LS_RC]
    LEAVE

# ---- [N] / [#] / [#-N] ------------------------------------------------------
# r15d = k (u32 arithmetic, as the C)
Lls_brk:
    mov rax, qword ptr [rbx + JP_BLOB]
    movzx eax, byte ptr [rax + r12]
    and eax, 0x0f
    cmp eax, JSONB_ARRAY
    jne Lls_notfound
    mov rdi, rbx
    mov rsi, r12
    call Lpayload_size
    lea rcx, [r12 + rax]
    mov qword ptr [rbp + S27], rcx  # j
    add rcx, rdx
    mov qword ptr [rbp + S28], rcx  # iEnd
    xor r15d, r15d
    mov ecx, 1                      # i
1:  movzx eax, byte ptr [r13 + rcx]
    ISDIGIT eax, edx
    ja 2f
    imul r15d, r15d, 10
    add r15d, edx
    inc rcx
    jmp 1b
2:  mov qword ptr [rbp + S24], rcx
    cmp rcx, 2
    jb 3f
    cmp byte ptr [r13 + rcx], ']'
    je 6f
3:  cmp byte ptr [r13 + 1], '#'
    jne Lls_patherr
    mov rdi, rbx
    mov rsi, r12
    call Larray_count
    mov r15d, eax
    mov qword ptr [rbp + S24], 2
    cmp byte ptr [r13 + 2], '-'
    jne 5f
    movzx eax, byte ptr [r13 + 3]
    ISDIGIT eax, edx
    ja 5f
    xor r8d, r8d                    # nn
    mov ecx, 3
4:  movzx eax, byte ptr [r13 + rcx]
    sub eax, '0'
    imul r8d, r8d, 10
    add r8d, eax
    inc rcx
    movzx eax, byte ptr [r13 + rcx]
    ISDIGIT eax, edx
    jbe 4b
    mov qword ptr [rbp + S24], rcx
    cmp r8d, r15d
    ja Lls_notfound
    sub r15d, r8d
5:  mov rcx, qword ptr [rbp + S24]
    cmp byte ptr [r13 + rcx], ']'
    jne Lls_patherr
6:  mov rsi, qword ptr [rbp + S27]
    cmp rsi, qword ptr [rbp + S28]
    jae 8f
    test r15d, r15d
    jnz 7f
    mov rdi, rbx
    mov rdx, r13
    add rdx, qword ptr [rbp + S24]
    inc rdx
    xor ecx, ecx
    call Llookup_step
    jmp Lls_adjust_ret
7:  dec r15d
    mov rdi, rbx
    call Lpayload_size
    test rax, rax
    jz Lls_error
    add rax, rdx
    add qword ptr [rbp + S27], rax
    jmp 6b
8:  mov rax, qword ptr [rbp + S27]
    cmp rax, qword ptr [rbp + S28]
    ja Lls_error
    test r15d, r15d
    jnz Lls_notfound
    cmp qword ptr [rbx + JP_EEDIT], JEDIT_INS
    jb Lls_notfound
    mov rdi, rbx
    lea rsi, [rsp + LS_V]
    mov rdx, r13
    add rdx, qword ptr [rbp + S24]
    inc rdx
    call Lcreate_edit_sub
    mov qword ptr [rsp + LS_RC], rax
    cmp eax, LOOKUP_PATHERROR
    jae 9f
    mov rdi, rbx
    mov rsi, qword ptr [rsp + LS_V + JP_NBLOB]
    call Lblob_make_editable
    test rax, rax
    jz 9f
    mov rdi, rbx
    mov rsi, qword ptr [rbp + S27]
    xor edx, edx
    mov rcx, qword ptr [rsp + LS_V + JP_BLOB]
    mov r8, qword ptr [rsp + LS_V + JP_NBLOB]
    call Lblob_edit
9:  mov rax, qword ptr [rsp + LS_RC]
    jmp Lls_adjust_ret

# ===========================================================================
#  numbers
# ===========================================================================

# (v, rc) Latoi64(z, len) — sqlite3Atoi64 (UTF-8): rax = v, rdx = rc: -1 no
# digits, 0 ok, 1 trailing text, 2 too big, 3 exactly 9223372036854775808.
# Leaf: rdi = cursor, rsi = zEnd, r8 = neg, r9 = zStart, r10 = u, rcx = i,
# r11 = l_jctype; clobbers rax, rcx, rdx, rsi, rdi, r8-r11
Latoi64:
    add rsi, rdi                    # zEnd
    lea r11, [rip + l_jctype]
1:  cmp rdi, rsi                    # leading spaces
    jae 2f
    movzx eax, byte ptr [rdi]
    test byte ptr [r11 + rax], 1
    jz 2f
    inc rdi
    jmp 1b
2:  xor r8d, r8d                    # neg
    cmp rdi, rsi
    jae 3f
    movzx eax, byte ptr [rdi]
    cmp eax, '-'
    jne 21f
    mov r8d, 1
    inc rdi
    jmp 3f
21: cmp eax, '+'
    jne 3f
    inc rdi
3:  mov r9, rdi                     # zStart
4:  cmp rdi, rsi                    # leading zeros
    jae 5f
    cmp byte ptr [rdi], '0'
    jne 5f
    inc rdi
    jmp 4b
5:  xor r10d, r10d                  # u
    xor ecx, ecx                    # i
6:  lea rax, [rdi + rcx]
    cmp rax, rsi
    jae 7f
    movzx eax, byte ptr [rax]
    sub eax, '0'
    cmp eax, 9
    ja 7f
    imul r10, r10, 10
    add r10, rax
    inc rcx
    jmp 6b
7:  # *pNum
    mov rax, r10
    test r10, r10
    jns 71f
    mov rax, 0x7fffffffffffffff
    test r8, r8
    jz 72f
    mov rax, 0x8000000000000000
    jmp 72f
71: test r8, r8
    jz 72f
    neg rax
72: xor edx, edx                    # rc
    test rcx, rcx
    jnz 8f
    cmp r9, rdi
    jne 8f
    mov rdx, -1
    jmp 9f
8:  lea r9, [rdi + rcx]
    cmp r9, rsi
    jae 9f
81: movzx r10d, byte ptr [r9]
    test byte ptr [r11 + r10], 1
    jnz 82f
    mov edx, 1
    jmp 9f
82: inc r9
    cmp r9, rsi
    jb 81b
9:  cmp rcx, 19
    jb 99f
    ja 92f
    # compare2pow63
    lea r10, [rip + l_jpow63]
    xor r9d, r9d
91: movzx r11d, byte ptr [rdi + r9]
    movzx esi, byte ptr [r10 + r9]
    sub r11d, esi
    jnz 93f
    inc r9
    cmp r9, 18
    jb 91b
    movzx r11d, byte ptr [rdi + 18]
    sub r11d, '8'
    jl 99f
    jg 92f
    # exactly 2^63
    mov rax, 0x7fffffffffffffff
    test r8, r8
    jz 94f
    mov rax, 0x8000000000000000
    jmp 99f
94: mov edx, 3
    jmp 99f
93: jl 99f
92: mov rax, 0x7fffffffffffffff
    test r8, r8
    jz 95f
    mov rax, 0x8000000000000000
95: mov edx, 2
99: ret

# (v, rc) Ldec_or_hex(z) — sqlite3DecOrHexToI64 on a NUL-terminated string
# (leaf; clobbers as Latoi64)
Ldec_or_hex:
    cmp byte ptr [rdi], '0'
    jne 5f
    movzx eax, byte ptr [rdi + 1]
    cmp eax, 'x'
    je 1f
    cmp eax, 'X'
    jne 5f
1:  mov r8d, 2
2:  cmp byte ptr [rdi + r8], '0'
    jne 3f
    inc r8
    jmp 2b
3:  mov rcx, r8                     # k
    xor r9d, r9d                    # u
    lea r11, [rip + l_jctype]
4:  movzx eax, byte ptr [rdi + rcx]
    test byte ptr [r11 + rax], 8
    jz 41f
    HEXVAL r10, rax
    shl r9, 4
    add r9, r10
    inc rcx
    jmp 4b
41: mov edx, 2
    mov r10, rcx
    sub r10, r8
    cmp r10, 16
    ja 42f
    mov edx, 1
    cmp byte ptr [rdi + rcx], 0
    jne 42f
    xor edx, edx
42: mov rax, r9
    ret
5:  # n = strspn(z, "+- \n\t0123456789"); if z[n] n++
    xor ecx, ecx
    lea r8, [rip + l_jspn]
6:  movzx eax, byte ptr [rdi + rcx]
    test eax, eax
    jz 8f
    mov r9, r8
7:  movzx r10d, byte ptr [r9]
    inc r9
    test r10d, r10d
    jz 8f
    cmp r10d, eax
    jne 7b
    inc rcx
    jmp 6b
8:  cmp byte ptr [rdi + rcx], 0
    je 9f
    inc rcx
9:  mov rsi, rcx
    jmp Latoi64

# ===========================================================================
#  results
# ===========================================================================

# (t,a,b) Lreturn_from_blob(p, i, ctx) — jsonReturnFromBlob (text JSON for
# arrays / objects, no subtype: the caller tags)
# rbx = p, r12 = i, r13 = ctx, r14 = n, r15 = sz; x24 (aBlob) → [rbp + S24],
# x25 (bNeg / zOut) → [rbp + S25], x26 (z) → [rbp + S26],
# x27 (iIn) → [rbp + S27], x28 (iOut) → [rbp + S28];
# [rsp] a JsonParse, [rsp + JP_SIZE] a JsonString
Lreturn_from_blob:
    ENTER 40
    sub rsp, (JP_SIZE + JS_SIZE)
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    call Lpayload_size
    mov r14, rax                    # n
    mov r15, rdx                    # sz
    test r14, r14
    jz Lrb_malformed
    mov rax, qword ptr [rbx + JP_BLOB]
    mov qword ptr [rbp + S24], rax
    movzx ecx, byte ptr [rax + r12]
    and ecx, 0x0f
    cmp ecx, JSONB_FALSE
    ja 2f
    test r15, r15
    jnz Lrb_malformed
    cmp ecx, JSONB_NULL
    je Lrb_null
    xor edx, edx
    cmp ecx, JSONB_TRUE
    sete dl
    mov eax, V_INT
    xor ecx, ecx
    LEAVE
2:  cmp ecx, JSONB_INT5
    ja 5f
    # INT / INT5
    test r15, r15
    jz Lrb_malformed
    mov qword ptr [rbp + S25], 0    # bNeg
    lea rdx, [r12 + r14]
    cmp byte ptr [rax + rdx], '-'
    jne 3f
    cmp r15, 2
    jb Lrb_malformed
    inc r14
    dec r15
    mov qword ptr [rbp + S25], 1
3:  mov rdi, qword ptr [rbp + S24]
    add rdi, r12
    add rdi, r14
    mov rsi, r15
    mov rdx, r13
    call Ldup
    test rax, rax
    jz Lrb_null
    mov rdi, rax
    call Ldec_or_hex
    test rdx, rdx
    jnz 4f
    cmp qword ptr [rbp + S25], 0
    je 31f
    neg rax
31: mov rdx, rax
    mov eax, V_INT
    xor ecx, ecx
    LEAVE
4:  cmp rdx, 3
    jne 41f
    cmp qword ptr [rbp + S25], 0
    je 41f
    mov eax, V_INT
    mov rdx, 0x8000000000000000
    xor ecx, ecx
    LEAVE
41: cmp rdx, 1
    je Lrb_malformed
    cmp qword ptr [rbp + S25], 0
    je Lrb_double
    dec r14
    inc r15
    jmp Lrb_double
5:  cmp ecx, JSONB_FLOAT5
    ja 6f
    test r15, r15
    jz Lrb_malformed
Lrb_double:
    mov rdi, qword ptr [rbp + S24]
    add rdi, r12
    add rdi, r14
    mov rsi, r15
    mov rdx, r13
    call Ldup
    test rax, rax
    jz Lrb_null
    mov qword ptr [rbp + S25], rax
    mov rdi, rax
    call Lstrlen
    mov rsi, rax
    mov rdi, qword ptr [rbp + S25]
    call _sqlu_atof
    cmp rdx, 0
    jle Lrb_malformed
    mov rdx, rax
    mov eax, V_FLOAT
    xor ecx, ecx
    LEAVE
6:  cmp ecx, JSONB_TEXT
    je 61f
    cmp ecx, JSONB_TEXTRAW
    jne 7f
61: mov eax, V_STR
    mov rdx, qword ptr [rbp + S24]
    add rdx, r12
    add rdx, r14
    mov rcx, r15
    LEAVE
7:  cmp ecx, JSONB_TEXT5
    ja 8f
    # TEXTJ / TEXT5: unescape
    mov rdi, r15
    mov rsi, r13
    call _sqlu_alloc
    test rax, rax
    jz Lrb_null
    mov qword ptr [rbp + S25], rax  # zOut
    mov rcx, qword ptr [rbp + S24]
    add rcx, r12
    add rcx, r14
    mov qword ptr [rbp + S26], rcx  # z
    mov qword ptr [rbp + S27], 0    # iIn
    mov qword ptr [rbp + S28], 0    # iOut
71: mov rcx, qword ptr [rbp + S27]
    cmp rcx, r15
    jae 79f
    mov rax, qword ptr [rbp + S26]
    movzx eax, byte ptr [rax + rcx]
    cmp eax, C_BS
    je 72f
    mov rdx, qword ptr [rbp + S25]
    mov r8, qword ptr [rbp + S28]
    mov byte ptr [rdx + r8], al
    inc qword ptr [rbp + S28]
    inc qword ptr [rbp + S27]
    jmp 71b
72: mov rdi, qword ptr [rbp + S26]
    add rdi, rcx
    mov rsi, r15
    sub rsi, rcx
    call Lunescape_one
    add qword ptr [rbp + S27], rax  # iIn += szEscape
    mov r8, qword ptr [rbp + S25]
    mov r9, qword ptr [rbp + S28]
    cmp rdx, 0x7f
    ja 73f
    mov byte ptr [r8 + r9], dl
    inc r9
    jmp 78f
73: cmp rdx, 0x7ff
    ja 74f
    mov eax, edx
    shr eax, 6
    or eax, 0xc0
    mov byte ptr [r8 + r9], al
    inc r9
    mov eax, edx
    and eax, 0x3f
    or eax, 0x80
    mov byte ptr [r8 + r9], al
    inc r9
    jmp 78f
74: cmp rdx, 0x10000
    jae 75f
    mov eax, edx
    shr eax, 12
    or eax, 0xe0
    mov byte ptr [r8 + r9], al
    inc r9
    mov eax, edx
    shr eax, 6
    and eax, 0x3f
    or eax, 0x80
    mov byte ptr [r8 + r9], al
    inc r9
    mov eax, edx
    and eax, 0x3f
    or eax, 0x80
    mov byte ptr [r8 + r9], al
    inc r9
    jmp 78f
75: cmp rdx, JSON_INVALID_CHAR
    je 71b
    mov eax, edx
    shr eax, 18
    or eax, 0xf0
    mov byte ptr [r8 + r9], al
    inc r9
    mov eax, edx
    shr eax, 12
    and eax, 0x3f
    or eax, 0x80
    mov byte ptr [r8 + r9], al
    inc r9
    mov eax, edx
    shr eax, 6
    and eax, 0x3f
    or eax, 0x80
    mov byte ptr [r8 + r9], al
    inc r9
    mov eax, edx
    and eax, 0x3f
    or eax, 0x80
    mov byte ptr [r8 + r9], al
    inc r9
78: mov qword ptr [rbp + S28], r9
    jmp 71b
79: mov rdx, qword ptr [rbp + S25]
    mov rcx, qword ptr [rbp + S28]
    mov byte ptr [rdx + rcx], 0
    mov eax, V_STR
    LEAVE
8:  cmp ecx, JSONB_OBJECT
    ja Lrb_malformed
    # ARRAY / OBJECT: jsonReturnTextJsonFromBlob
    mov rdi, rsp
    call Ljp_zero
    mov rax, qword ptr [rbp + S24]
    add rax, r12
    mov qword ptr [rsp + JP_BLOB], rax
    lea rax, [r14 + r15]
    mov qword ptr [rsp + JP_NBLOB], rax
    lea rdi, [rsp + JP_SIZE]
    mov rsi, r13
    call Ljs_init
    mov rdi, rsp
    xor esi, esi
    lea rdx, [rsp + JP_SIZE]
    call Lblob_to_text
    lea rdi, [rsp + JP_SIZE]
    xor esi, esi
    call Ljs_result
    LEAVE
Lrb_malformed:
    mov rdi, r13
    call Lmalformed
Lrb_null:
    xor eax, eax                    # V_NULL
    xor edx, edx
    xor ecx, ecx
    LEAVE

# (t,a,b) Lreturn_parse(ctx, p) — jsonReturnParse (text + JSON subtype)
# [rsp] a JsonString
Lreturn_parse:
    ENTER
    sub rsp, JS_SIZE
    mov rbx, rdi
    mov r12, rsi
    cmp qword ptr [r12 + JP_OOM], 0
    je 1f
    call Lnomem
    xor eax, eax
    xor edx, edx
    xor ecx, ecx
    LEAVE
1:  mov rdi, rsp
    mov rsi, rbx
    call Ljs_init
    mov qword ptr [r12 + JP_DELTA], 0
    mov rdi, r12
    xor esi, esi
    mov rdx, rsp
    call Lblob_to_text
    mov rdi, rsp
    mov esi, 1
    call Ljs_result
    LEAVE

# ===========================================================================
#  arguments
# ===========================================================================

# 0/1 Lfunc_arg_to_blob(ctx, slot*, p) — jsonFunctionArgToBlob (1 = error,
# reported). rbx = ctx, r12 = slot, r13 = p, r14 / r15 = text (ptr, len)
Lfunc_arg_to_blob:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, r13
    call Ljp_zero
    mov rax, qword ptr [r12]
    cmp rax, V_BLOB
    je 2f
    cmp rax, V_STR
    je 31f
    cmp rax, V_JSON
    je 3f
    cmp rax, V_FLOAT
    je 4f
    cmp rax, V_INT
    je 5f
    lea rax, [rip + l_jnullblob]
    mov qword ptr [r13 + JP_BLOB], rax
    mov qword ptr [r13 + JP_NBLOB], 1
    xor eax, eax
    LEAVE
2:  mov rdi, r12
    call Larg_might_be_binary
    test rax, rax
    jz 21f
    mov rax, qword ptr [r12 + 8]
    mov qword ptr [r13 + JP_BLOB], rax
    mov rax, qword ptr [r12 + 16]
    mov qword ptr [r13 + JP_NBLOB], rax
    jmp 8f
21: mov rdi, rbx
    lea rsi, [rip + l_jblobval]
    call _sql_error
    mov eax, 1
    LEAVE
3:  mov r14, qword ptr [r12 + 8]    # JSON subtype: parsed
    mov r15, qword ptr [r12 + 16]
    mov rdi, r14
    mov rsi, r15
    mov rdx, rbx
    call Ldup
    test rax, rax
    jz 9f
    mov qword ptr [r13 + JP_JSON], rax
    mov qword ptr [r13 + JP_NJSON], r15
    mov rdi, r13
    mov rsi, rbx
    call Lconvert_text_to_blob
    test rax, rax
    jz 8f
    mov rdi, rbx
    call Lmalformed
    mov rdi, r13
    call Ljp_zero
    mov eax, 1
    LEAVE
31: mov rdi, r13                    # other TEXT: a string
    mov esi, JSONB_TEXTRAW
    mov rdx, qword ptr [r12 + 16]
    mov rcx, qword ptr [r12 + 8]
    call Lblob_append_node
    jmp 8f
4:  mov rdi, qword ptr [r12]
    mov rsi, qword ptr [r12 + 8]
    mov rdx, qword ptr [r12 + 16]
    call _sql_to_text
    mov r14, rdx                    # z
    mov r15, rcx                    # n
    movzx eax, byte ptr [r14]
    cmp eax, 'I'
    jne 41f
    mov rdi, r13
    mov esi, JSONB_FLOAT
    mov edx, 5
    lea rcx, [rip + l_j9e999]
    call Lblob_append_node
    jmp 8f
41: cmp eax, '-'
    jne 42f
    cmp byte ptr [r14 + 1], 'I'
    jne 42f
    mov rdi, r13
    mov esi, JSONB_FLOAT
    mov edx, 6
    lea rcx, [rip + l_jm9e999]
    call Lblob_append_node
    jmp 8f
42: mov rdi, r13
    mov esi, JSONB_FLOAT
    mov rdx, r15
    mov rcx, r14
    call Lblob_append_node
    jmp 8f
5:  mov rdi, qword ptr [r12]
    mov rsi, qword ptr [r12 + 8]
    mov rdx, qword ptr [r12 + 16]
    call _sql_to_text
    xchg rdx, rcx                   # rdx = len, rcx = ptr
    mov rdi, r13
    mov esi, JSONB_INT
    call Lblob_append_node
8:  cmp qword ptr [r13 + JP_OOM], 0
    jne 9f
    xor eax, eax
    LEAVE
9:  mov rdi, rbx
    call Lnomem
    mov eax, 1
    LEAVE

# p Lparse_func_arg(ctx, slot*, flgs) — jsonParseFuncArg: a JsonParse in
# the arena, or 0 (NULL argument, or an error that has been reported)
# rbx = ctx, r12 = slot, r13 = flgs, r14 = p, r15 = nJson
Lparse_func_arg:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    cmp qword ptr [r12], 0
    je 8f                           # NULL
    mov edi, JP_SIZE
    call _arena_alloc
    test rax, rax
    jz 9f
    mov r14, rax
    mov rdi, rax
    call Ljp_zero
    cmp qword ptr [r12], V_BLOB
    jne 2f
    # jsonArgIsJsonb
    mov rdi, r12
    call Larg_might_be_binary
    test rax, rax
    jz 2f
    mov rax, qword ptr [r12 + 8]
    mov qword ptr [r14 + JP_BLOB], rax
    mov rax, qword ptr [r12 + 16]
    mov qword ptr [r14 + JP_NBLOB], rax
    test r13, 1
    jz 7f
    mov rdi, r14
    xor esi, esi
    call Lblob_make_editable
    test rax, rax
    jz 9f
    jmp 7f
2:  mov rdi, r12
    call _sqlu_text
    mov r15, rdx                    # nJson
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rbx
    call Ldup
    test rax, rax
    jz 8f
    mov qword ptr [r14 + JP_JSON], rax
    mov qword ptr [r14 + JP_NJSON], r15
    test r15, r15
    jz 5f
    mov rdi, r14
    mov rsi, rbx
    test r13, 2
    jz 3f
    xor esi, esi
3:  call Lconvert_text_to_blob
    test rax, rax
    jz 7f
    test r13, 2
    jz 8f
    mov qword ptr [r14 + JP_NERR], 1
    jmp 7f
5:  test r13, 2
    jz 6f
    mov qword ptr [r14 + JP_NERR], 1
    jmp 7f
6:  mov rdi, rbx
    call Lmalformed
    jmp 8f
7:  mov rax, r14
    LEAVE
8:  xor eax, eax
    LEAVE
9:  mov rdi, rbx
    call Lnomem
    xor eax, eax
    LEAVE

# JSON_LOOKUP_ISERROR: flags ae (unsigned >=) when the u32 rc in \r32 is an
# error
.macro LOOKUP_ISERR r32
    cmp \r32, LOOKUP_PATHERROR
.endm

# ===========================================================================
#  scalar SQL functions
#  Every handler: ENTER 40, rbx = argv, r12 = argc, r13 = ctx; the shared
#  exits read zPath from [rbp + S24] (arm x24)
# ===========================================================================

# json(X) / json_remove(X, PATH, ...) — jsonRemoveFunc
# r14 = p, r15 = i
FN _sqlf_json
FN _sqlf_json_remove
    ENTER 40
    mov rbx, rdi                    # argv
    mov r12, rsi                    # argc
    mov r13, rdx                    # ctx
    cmp r12, 1
    jl Lfn_null
    mov rdi, r13
    mov rsi, rbx
    xor edx, edx
    cmp r12, 1
    setg dl                         # JSON_EDITABLE when there are paths
    call Lparse_func_arg
    test rax, rax
    jz Lfn_null
    mov r14, rax                    # p
    mov r15d, 1                     # i
1:  cmp r15, r12
    jge 5f
    lea rdi, [r15 + r15 * 2]
    lea rdi, [rbx + rdi * 8]
    mov rsi, r13
    call Lpath_text
    test rax, rax
    jz Lfn_null
    mov qword ptr [rbp + S24], rax  # zPath
    cmp byte ptr [rax], '$'
    jne Lfn_badpath
    cmp byte ptr [rax + 1], 0
    je Lfn_null
    mov qword ptr [r14 + JP_EEDIT], JEDIT_DEL
    mov qword ptr [r14 + JP_DELTA], 0
    mov rdi, r14
    xor esi, esi
    lea rdx, [rax + 1]
    xor ecx, ecx
    call Llookup_step
    LOOKUP_ISERR eax
    jb 2f
    cmp eax, LOOKUP_NOTFOUND
    je 2f
    cmp eax, LOOKUP_PATHERROR
    je Lfn_badpath
    jmp Lfn_malformed
2:  inc r15
    jmp 1b
5:  mov rdi, r13
    mov rsi, r14
    call Lreturn_parse
    LEAVE

# shared exits of the scalar functions (ENTER 40 frame; r13 = ctx,
# [rbp + S24] = zPath)
Lfn_badpath:
    mov rdi, r13
    mov rsi, qword ptr [rbp + S24]
    call Lbad_path
    jmp Lfn_null
Lfn_malformed:
    mov rdi, r13
    call Lmalformed
Lfn_null:
    xor eax, eax                    # V_NULL
    xor edx, edx
    xor ecx, ecx
    LEAVE

# json_array(...) — jsonArrayFunc; [rsp] a JsonString, r14 = i
FN _sqlf_json_array
    ENTER 40
    sub rsp, JS_SIZE
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, rsp
    mov rsi, r13
    call Ljs_init
    mov rdi, rsp
    mov esi, '['
    call Ljs_char
    xor r14d, r14d
1:  cmp r14, r12
    jge 2f
    mov rdi, rsp
    call Ljs_sep
    lea rsi, [r14 + r14 * 2]
    lea rsi, [rbx + rsi * 8]
    mov rdi, rsp
    call Ljs_sqlvalue
    inc r14
    jmp 1b
2:  mov rdi, rsp
    mov esi, ']'
    call Ljs_char
    mov rdi, rsp
    mov esi, 1
    call Ljs_result
    LEAVE

# json_quote(X) — jsonQuoteFunc; [rsp] a JsonString
FN _sqlf_json_quote
    ENTER 40
    sub rsp, JS_SIZE
    mov rbx, rdi
    mov r13, rdx
    mov rdi, rsp
    mov rsi, r13
    call Ljs_init
    mov rdi, rsp
    mov rsi, rbx
    call Ljs_sqlvalue
    mov rdi, rsp
    mov esi, 1
    call Ljs_result
    LEAVE

# json_object(NAME, VALUE, ...) — jsonObjectFunc; [rsp] a JsonString,
# r14 = i, r15 = &argv[i]
FN _sqlf_json_object
    ENTER 40
    sub rsp, JS_SIZE
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    test r12, 1
    jz 1f
    mov rdi, r13
    lea rsi, [rip + l_jobj_even]
    call _sql_error
    jmp Lfn_null
1:  mov rdi, rsp
    mov rsi, r13
    call Ljs_init
    mov rdi, rsp
    mov esi, '{'
    call Ljs_char
    xor r14d, r14d
2:  cmp r14, r12
    jge 3f
    lea r15, [r14 + r14 * 2]
    lea r15, [rbx + r15 * 8]        # argv[i]
    mov rax, qword ptr [r15]
    cmp rax, V_STR
    je 21f
    cmp rax, V_JSON
    je 21f
    mov rdi, r13
    lea rsi, [rip + l_jobj_text]
    call _sql_error
    jmp Lfn_null
21: mov rdi, rsp
    call Ljs_sep
    mov rsi, qword ptr [r15 + 8]
    mov rdx, qword ptr [r15 + 16]
    test rsi, rsi
    jnz 22f
    lea rsi, [rip + l_jnull]
22: mov rdi, rsp
    call Ljs_string
    mov rdi, rsp
    mov esi, ':'
    call Ljs_char
    mov rdi, rsp
    lea rsi, [r15 + 24]
    call Ljs_sqlvalue
    add r14, 2
    jmp 2b
3:  mov rdi, rsp
    mov esi, '}'
    call Ljs_char
    mov rdi, rsp
    mov esi, 1
    call Ljs_result
    LEAVE

# json_array_length(J [, PATH]) — jsonArrayLengthFunc
# r14 = p, r15 = i; x25 (cnt) → [rbp + S25]
FN _sqlf_json_array_length
    ENTER 40
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, r13
    mov rsi, rbx
    xor edx, edx
    call Lparse_func_arg
    test rax, rax
    jz Lfn_null
    mov r14, rax
    xor r15d, r15d                  # i
    cmp r12, 2
    jne 5f
    lea rdi, [rbx + 24]
    mov rsi, r13
    call Lpath_text
    test rax, rax
    jz Lfn_null
    mov qword ptr [rbp + S24], rax
    lea rdx, [rax + 1]
    cmp byte ptr [rax], '$'
    je 1f
    lea rdx, [rip + l_jat]
1:  mov rdi, r14
    xor esi, esi
    xor ecx, ecx
    call Llookup_step
    mov r15, rax
    LOOKUP_ISERR eax
    jb 5f
    cmp eax, LOOKUP_NOTFOUND
    je Lfn_null
    cmp eax, LOOKUP_PATHERROR
    je Lfn_badpath
    jmp Lfn_malformed
5:  mov qword ptr [rbp + S25], 0    # cnt
    mov rax, qword ptr [r14 + JP_BLOB]
    movzx eax, byte ptr [rax + r15]
    and eax, 0x0f
    cmp eax, JSONB_ARRAY
    jne 6f
    mov rdi, r14
    mov rsi, r15
    call Larray_count
    mov qword ptr [rbp + S25], rax
6:  mov eax, V_INT
    mov rdx, qword ptr [rbp + S25]
    xor ecx, ecx
    LEAVE

# json_error_position(J) — jsonErrorFunc; [rsp] a JsonParse, r14 = nJson
FN _sqlf_json_error_position
    ENTER 40
    sub rsp, JP_SIZE
    mov rbx, rdi
    mov r13, rdx
    mov rdi, rsp
    call Ljp_zero
    mov rdi, rbx
    call Larg_might_be_binary
    test rax, rax
    jz 2f
    mov rax, qword ptr [rbx + 8]
    mov qword ptr [rsp + JP_BLOB], rax
    mov rdx, qword ptr [rbx + 16]
    mov qword ptr [rsp + JP_NBLOB], rdx
    mov rdi, rsp
    xor esi, esi
    mov ecx, 1
    call Lvalidity_check
    mov rdx, rax
    jmp 8f
2:  mov rdi, rbx
    call _sqlu_text
    test rcx, rcx
    jnz Lfn_null
    mov r14, rdx
    mov rdi, rax
    mov rsi, rdx
    mov rdx, r13
    call Ldup
    test rax, rax
    jz Lfn_null
    mov qword ptr [rsp + JP_JSON], rax
    mov qword ptr [rsp + JP_NJSON], r14
    mov rdi, rsp
    xor esi, esi
    call Lconvert_text_to_blob
    xor edx, edx
    test rax, rax
    jz 8f
    cmp qword ptr [rsp + JP_OOM], 0
    je 3f
    mov rdi, r13
    call Lnomem
    jmp Lfn_null
3:  # byte offset iErr → 1-based character position
    mov r10, qword ptr [rsp + JP_JSON]
    mov r11, qword ptr [rsp + JP_IERR]
    xor ecx, ecx
4:  cmp rcx, r11
    jae 5f
    movzx eax, byte ptr [r10 + rcx]
    test eax, eax
    jz 5f
    and eax, 0xc0
    cmp eax, 0x80
    je 41f
    inc rdx
41: inc rcx
    jmp 4b
5:  inc rdx
8:  mov eax, V_INT
    xor ecx, ecx
    LEAVE

# json_type(J [, PATH]) — jsonTypeFunc; r14 = p, r15 = i
FN _sqlf_json_type
    ENTER 40
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, r13
    mov rsi, rbx
    xor edx, edx
    call Lparse_func_arg
    test rax, rax
    jz Lfn_null
    mov r14, rax
    xor r15d, r15d
    cmp r12, 2
    jne 5f
    lea rdi, [rbx + 24]
    mov rsi, r13
    call Lpath_text
    test rax, rax
    jz Lfn_null
    mov qword ptr [rbp + S24], rax
    cmp byte ptr [rax], '$'
    jne Lfn_badpath
    mov rdi, r14
    xor esi, esi
    lea rdx, [rax + 1]
    xor ecx, ecx
    call Llookup_step
    mov r15, rax
    LOOKUP_ISERR eax
    jb 5f
    cmp eax, LOOKUP_NOTFOUND
    je Lfn_null
    cmp eax, LOOKUP_PATHERROR
    je Lfn_badpath
    jmp Lfn_malformed
5:  mov rax, qword ptr [r14 + JP_BLOB]
    movzx edi, byte ptr [rax + r15]
    and edi, 0x0f
    call Ltype_name
    LEAVE

# (V_STR, name, len) Ltype_name(eType) — jsonbType[] (leaf)
Ltype_name:
    lea rdx, [rip + l_jtypes]
    lea rdx, [rdx + rdi * 8]
    xor ecx, ecx
1:  cmp rcx, 8
    jae 2f
    cmp byte ptr [rdx + rcx], 0
    je 2f
    inc rcx
    jmp 1b
2:  mov eax, V_STR
    ret

# json_valid(J [, FLAGS]) — jsonValidFunc; [rsp] a JsonParse,
# r14 = flags, r15 = res
FN _sqlf_json_valid
    ENTER 40
    sub rsp, JP_SIZE
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14d, 1                     # flags
    xor r15d, r15d                  # res
    cmp r12, 2
    jne 1f
    mov rdi, qword ptr [rbx + 24]
    mov rsi, qword ptr [rbx + 32]
    mov rdx, qword ptr [rbx + 40]
    call _sql_int
    lea rcx, [rax - 1]
    cmp rcx, 14
    jbe 11f
    mov rdi, r13
    lea rsi, [rip + l_jvalid_flg]
    call _sql_error
    jmp Lfn_null
11: mov r14, rax
    and r14, 0x0f
1:  mov rax, qword ptr [rbx]
    test rax, rax
    jz Lfn_null
    cmp rax, V_BLOB
    jne 3f
    mov rdi, rbx
    call Larg_might_be_binary
    test rax, rax
    jz 3f
    test r14, 4
    jz 2f
    mov r15d, 1
    jmp 8f
2:  test r14, 8
    jz 8f
    mov rdi, rsp
    call Ljp_zero
    mov rax, qword ptr [rbx + 8]
    mov qword ptr [rsp + JP_BLOB], rax
    mov rdx, qword ptr [rbx + 16]
    mov qword ptr [rsp + JP_NBLOB], rdx
    mov rdi, rsp
    xor esi, esi
    mov ecx, 1
    call Lvalidity_check
    xor r15d, r15d
    test rax, rax
    sete r15b
    jmp 8f
3:  test r14, 3
    jz 8f
    mov rdi, r13
    mov rsi, rbx
    mov edx, JSON_KEEPERROR
    call Lparse_func_arg
    test rax, rax
    jz 8f
    cmp qword ptr [rax + JP_OOM], 0
    jne 8f
    cmp qword ptr [rax + JP_NERR], 0
    jne 8f
    test r14, 2
    jnz 4f
    cmp qword ptr [rax + JP_NONSTD], 0
    jne 8f
4:  mov r15d, 1
8:  mov eax, V_INT
    mov rdx, r15
    xor ecx, ecx
    LEAVE

# json_extract(J, PATH, ...) / J -> PATH / J ->> PATH — jsonExtractFunc
FN _sqlf_json_extract
    xor ecx, ecx
    jmp Lextract
FN _sqlf_json_ptr
    mov ecx, JSON_JSON
    jmp Lextract
FN _sqlf_json_ptr2
    mov ecx, JSON_SQL
    jmp Lextract

# frame: [rsp] jx (the array result), [rsp + JS_SIZE] a scratch JsonString
# r14 = p, r15 = i; x24 (zPath) → [rbp + S24], x25 (nPath) → [rbp + S25],
# x26 (flags) → [rbp + S26], x27 (rc) → [rbp + S27]
Lextract:
    ENTER 40
    sub rsp, (2 * JS_SIZE)
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov qword ptr [rbp + S26], rcx  # flags
    cmp r12, 2
    jl Lfn_null
    mov rdi, r13
    mov rsi, rbx
    xor edx, edx
    call Lparse_func_arg
    test rax, rax
    jz Lfn_null
    mov r14, rax                    # p
    mov rdi, rsp
    mov rsi, r13
    call Ljs_init
    cmp r12, 2
    jle 1f
    mov rdi, rsp
    mov esi, '['
    call Ljs_char
1:  mov r15d, 1                     # i
Lex_loop:
    cmp r15, r12
    jge Lex_done
    lea rdi, [r15 + r15 * 2]
    lea rdi, [rbx + rdi * 8]
    mov rsi, r13
    call Lpath_text
    test rax, rax
    jz Lfn_null
    mov qword ptr [rbp + S24], rax  # zPath
    mov rdi, rax
    call Lstrlen
    mov qword ptr [rbp + S25], rax  # nPath
    mov rax, qword ptr [rbp + S24]
    cmp byte ptr [rax], '$'
    jne 2f
    mov rdi, r14
    xor esi, esi
    lea rdx, [rax + 1]
    xor ecx, ecx
    call Llookup_step
    mov qword ptr [rbp + S27], rax
    jmp Lex_found
2:  test qword ptr [rbp + S26], JSON_ABPATH
    jz Lfn_badpath
    lea rdi, [rsp + JS_SIZE]
    mov rsi, r13
    call Ljs_init
    # all digits?
    mov rax, qword ptr [rbp + S24]
    mov rcx, qword ptr [rbp + S25]
    xor edx, edx
3:  cmp rdx, rcx
    jae 4f
    movzx r8d, byte ptr [rax + rdx]
    ISDIGIT r8d, r9d
    ja 5f
    inc rdx
    jmp 3b
4:  lea rdi, [rsp + JS_SIZE]
    mov esi, '['
    call Ljs_char
    lea rdi, [rsp + JS_SIZE]
    mov rsi, qword ptr [rbp + S24]
    mov rdx, qword ptr [rbp + S25]
    call Ljs_raw
    lea rdi, [rsp + JS_SIZE]
    mov esi, ']'
    call Ljs_char
    jmp 9f
5:  # all alphanumerics / underscores?
    xor edx, edx
    lea r10, [rip + l_jctype]
6:  cmp rdx, rcx
    jae 7f
    movzx r8d, byte ptr [rax + rdx]
    inc rdx
    cmp r8d, '_'
    je 6b
    test byte ptr [r10 + r8], 6
    jnz 6b
    jmp 8f
7:  lea rdi, [rsp + JS_SIZE]
    mov esi, '.'
    call Ljs_char
    lea rdi, [rsp + JS_SIZE]
    mov rsi, qword ptr [rbp + S24]
    mov rdx, qword ptr [rbp + S25]
    call Ljs_raw
    jmp 9f
8:  cmp byte ptr [rax], '['
    jne 81f
    cmp rcx, 3
    jb 81f
    cmp byte ptr [rax + rcx - 1], ']'
    jne 81f
    lea rdi, [rsp + JS_SIZE]
    mov rsi, rax
    mov rdx, rcx
    call Ljs_raw
    jmp 9f
81: lea rdi, [rsp + JS_SIZE]
    lea rsi, [rip + l_jdq_dot]
    mov edx, 2
    call Ljs_raw
    lea rdi, [rsp + JS_SIZE]
    mov rsi, qword ptr [rbp + S24]
    mov rdx, qword ptr [rbp + S25]
    call Ljs_raw
    lea rdi, [rsp + JS_SIZE]
    mov esi, C_DQ
    call Ljs_char
9:  lea rdi, [rsp + JS_SIZE]
    xor esi, esi
    call Ljs_char                   # jsonStringTerminate
    cmp qword ptr [rsp + JS_SIZE + JS_ERR], 0
    jne Lfn_null
    mov rdi, r14
    xor esi, esi
    mov rdx, qword ptr [rsp + JS_SIZE + JS_BUF]
    xor ecx, ecx
    call Llookup_step
    mov qword ptr [rbp + S27], rax
Lex_found:
    mov rax, qword ptr [rbp + S27]
    cmp rax, qword ptr [r14 + JP_NBLOB]
    jae Lex_err
    cmp r12, 2
    jne 3f
    test qword ptr [rbp + S26], JSON_JSON
    jz 2f
    lea rdi, [rsp + JS_SIZE]
    mov rsi, r13
    call Ljs_init
    mov rdi, r14
    mov rsi, qword ptr [rbp + S27]
    lea rdx, [rsp + JS_SIZE]
    call Lblob_to_text
    lea rdi, [rsp + JS_SIZE]
    mov esi, 1
    call Ljs_result
    LEAVE
2:  mov rdi, r14
    mov rsi, qword ptr [rbp + S27]
    mov rdx, r13
    call Lreturn_from_blob
    test qword ptr [rbp + S26], JSON_SQL
    jnz 21f
    cmp rax, V_STR
    jne 21f
    mov r8, qword ptr [r14 + JP_BLOB]
    mov r9, qword ptr [rbp + S27]
    movzx r8d, byte ptr [r8 + r9]
    and r8d, 0x0f
    cmp r8d, JSONB_ARRAY
    jb 21f
    mov eax, V_JSON                 # an array / object: the JSON subtype
21: LEAVE
3:  mov rdi, rsp
    call Ljs_sep
    mov rdi, r14
    mov rsi, qword ptr [rbp + S27]
    mov rdx, rsp
    call Lblob_to_text
    jmp Lex_next
Lex_err:
    cmp eax, LOOKUP_NOTFOUND
    jne 1f
    cmp r12, 2
    je Lfn_null
    mov rdi, rsp
    call Ljs_sep
    mov rdi, rsp
    lea rsi, [rip + l_jnull]
    mov edx, 4
    call Ljs_raw
    jmp Lex_next
1:  cmp eax, LOOKUP_ERROR
    je Lfn_malformed
    jmp Lfn_badpath
Lex_next:
    inc r15
    jmp Lex_loop
Lex_done:
    mov rdi, rsp
    mov esi, ']'
    call Ljs_char
    mov rdi, rsp
    mov esi, 1
    call Ljs_result
    LEAVE

# json_insert / json_replace / json_set (J, PATH, VALUE, ...) —
# jsonSetFunc / jsonReplaceFunc → jsonInsertIntoBlob
FN _sqlf_json_insert
    mov ecx, JEDIT_INS
    lea r8, [rip + l_jodd_ins]
    jmp Linsert
FN _sqlf_json_replace
    mov ecx, JEDIT_REPL
    lea r8, [rip + l_jodd_rep]
    jmp Linsert
FN _sqlf_json_set
    mov ecx, JEDIT_SET
    lea r8, [rip + l_jodd_set]
    jmp Linsert

# frame: [rsp] JsonParse ax; r14 = p, r15 = i; x24 (zPath) → [rbp + S24],
# x25 (eEdit) → [rbp + S25], x26 (rc) → [rbp + S26], x27 (&argv[i]) → [rbp + S27]
Linsert:
    ENTER 40
    sub rsp, JP_SIZE
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov qword ptr [rbp + S25], rcx  # eEdit
    cmp r12, 1
    jl Lfn_null
    test r12, 1
    jnz 1f
    mov rdi, r13
    mov rsi, r8
    call _sql_error
    jmp Lfn_null
1:  mov rdi, r13
    mov rsi, rbx
    xor edx, edx
    cmp r12, 1
    setne dl                        # JSON_EDITABLE
    call Lparse_func_arg
    test rax, rax
    jz Lfn_null
    mov r14, rax                    # p
    mov qword ptr [rbp + S26], 0    # rc
    mov r15d, 1                     # i
2:  lea rax, [r12 - 1]
    cmp r15, rax
    jge 8f
    lea rax, [r15 + r15 * 2]
    lea rax, [rbx + rax * 8]        # argv[i]
    mov qword ptr [rbp + S27], rax
    cmp qword ptr [rax], 0
    je 7f
    mov rdi, rax
    mov rsi, r13
    call Lpath_text
    test rax, rax
    jz 9f
    mov qword ptr [rbp + S24], rax
    cmp byte ptr [rax], '$'
    jne Lins_patherr
    mov rdi, r13
    mov rsi, qword ptr [rbp + S27]
    add rsi, 24
    mov rdx, rsp
    call Lfunc_arg_to_blob
    test rax, rax
    jnz Lfn_null
    mov rax, qword ptr [rbp + S24]
    cmp byte ptr [rax + 1], 0
    jne 3f
    cmp qword ptr [rbp + S25], JEDIT_INS
    je 21f
    mov rdi, r14
    xor esi, esi
    mov rdx, qword ptr [r14 + JP_NBLOB]
    mov rcx, qword ptr [rsp + JP_BLOB]
    mov r8, qword ptr [rsp + JP_NBLOB]
    call Lblob_edit
21: mov qword ptr [rbp + S26], 0
    jmp 4f
3:  mov rcx, qword ptr [rbp + S25]
    mov qword ptr [r14 + JP_EEDIT], rcx
    mov rcx, qword ptr [rsp + JP_NBLOB]
    mov qword ptr [r14 + JP_NINS], rcx
    mov rcx, qword ptr [rsp + JP_BLOB]
    mov qword ptr [r14 + JP_AINS], rcx
    mov qword ptr [r14 + JP_DELTA], 0
    mov rdi, r14
    xor esi, esi
    lea rdx, [rax + 1]
    xor ecx, ecx
    call Llookup_step
    mov qword ptr [rbp + S26], rax
4:  mov rax, qword ptr [rbp + S26]
    cmp eax, LOOKUP_NOTFOUND
    je 7f
    LOOKUP_ISERR eax
    jae Lins_patherr
7:  add r15, 2
    jmp 2b
8:  mov rdi, r13
    mov rsi, r14
    call Lreturn_parse
    LEAVE
9:  mov rdi, r13
    call Lnomem
    jmp Lfn_null
Lins_patherr:
    mov rax, qword ptr [rbp + S26]
    cmp eax, LOOKUP_ERROR
    je Lfn_malformed
    jmp Lfn_badpath

# json_patch(T, P) — jsonPatchFunc; r14 = p
FN _sqlf_json_patch
    ENTER 40
    mov rbx, rdi
    mov r13, rdx
    mov rdi, r13
    mov rsi, rbx
    mov edx, JSON_EDITABLE
    call Lparse_func_arg
    test rax, rax
    jz Lfn_null
    mov r14, rax
    mov rdi, r13
    lea rsi, [rbx + 24]
    xor edx, edx
    call Lparse_func_arg
    test rax, rax
    jz Lfn_null
    mov rdx, rax
    mov rdi, r14
    xor esi, esi
    xor ecx, ecx
    call Lmerge_patch
    test rax, rax
    jz 1f
    cmp rax, JSON_MERGE_OOM
    jne Lfn_malformed
    mov rdi, r13
    call Lnomem
    jmp Lfn_null
1:  mov rdi, r13
    mov rsi, r14
    call Lreturn_parse
    LEAVE

# ===========================================================================
#  json_patch: RFC-7396 MergePatch on two JSONB blobs
# ===========================================================================

# locals of Lmerge_patch (at [rsp])
.equ MP_IPEND,    0
.equ MP_IPLABEL,  8
.equ MP_NPLABEL,  16
.equ MP_SZPLABEL, 24
.equ MP_IPVALUE,  32
.equ MP_NPVALUE,  40
.equ MP_SZPVALUE, 48
.equ MP_ITSTART,  56
.equ MP_ITENDBE,  64
.equ MP_ITEND,    72
.equ MP_ITLABEL,  80
.equ MP_NTLABEL,  88
.equ MP_SZTLABEL, 96
.equ MP_ITVALUE,  104
.equ MP_NTVALUE,  112
.equ MP_SZTVALUE, 120
.equ MP_ETLABEL,  128
.equ MP_EPLABEL,  136
.equ MP_FRAME,    144

# rc Lmerge_patch(pTarget, iTarget, pPatch, iPatch) — jsonMergePatch
# rbx = pTarget, r12 = iTarget, r13 = pPatch, r14 = iPatch,
# r15 = szPatch / iPCursor; x24 (iPValue) → [rbp + S24],
# x25 (iTCursor) → [rbp + S25], x26 (iTValue / szNew) → [rbp + S26],
# x27 (x / saved delta) → [rbp + S27], x28 (saved delta / iTEnd) → [rbp + S28]
Lmerge_patch:
    ENTER 40
    sub rsp, MP_FRAME
    mov rbx, rdi                    # pTarget
    mov r12, rsi                    # iTarget
    mov r13, rdx                    # pPatch
    mov r14, rcx                    # iPatch
    mov rax, qword ptr [r13 + JP_BLOB]
    movzx eax, byte ptr [rax + r14]
    and eax, 0x0f
    cmp eax, JSONB_OBJECT
    je 1f
    # line 02-03: the patch replaces the target
    mov rdi, r13
    mov rsi, r14
    call Lpayload_size
    lea r15, [rax + rdx]            # szPatch
    mov rdi, rbx
    mov rsi, r12
    call Lpayload_size
    lea rdx, [rax + rdx]            # szTarget
    mov rdi, rbx
    mov rsi, r12
    mov rcx, qword ptr [r13 + JP_BLOB]
    add rcx, r14
    mov r8, r15
    call Lblob_edit
    jmp Lmp_ret
1:  mov rax, qword ptr [rbx + JP_BLOB]
    movzx eax, byte ptr [rax + r12]
    and eax, 0x0f
    cmp eax, JSONB_OBJECT
    je 2f
    # line 05-06: Target = {}
    mov rdi, rbx
    mov rsi, r12
    call Lpayload_size
    lea rsi, [r12 + rax]            # rdx = sz
    mov rdi, rbx
    xor ecx, ecx
    xor r8d, r8d
    call Lblob_edit
    mov rax, qword ptr [rbx + JP_BLOB]
    movzx ecx, byte ptr [rax + r12]
    and ecx, 0xf0
    or ecx, JSONB_OBJECT
    mov byte ptr [rax + r12], cl
2:  mov rdi, r13
    mov rsi, r14
    call Lpayload_size
    test rax, rax
    jz Lmp_badpatch
    lea r15, [r14 + rax]            # iPCursor
    lea rcx, [r15 + rdx]
    mov qword ptr [rsp + MP_IPEND], rcx
    mov rdi, rbx
    mov rsi, r12
    call Lpayload_size
    test rax, rax
    jz Lmp_badtarget
    lea rcx, [r12 + rax]
    mov qword ptr [rsp + MP_ITSTART], rcx
    add rcx, rdx
    mov qword ptr [rsp + MP_ITENDBE], rcx
Lmp_loop:                           # line 07
    cmp r15, qword ptr [rsp + MP_IPEND]
    jae Lmp_done
    mov qword ptr [rsp + MP_IPLABEL], r15
    mov rax, qword ptr [r13 + JP_BLOB]
    movzx eax, byte ptr [rax + r15]
    and eax, 0x0f
    cmp eax, JSONB_TEXT
    jb Lmp_badpatch
    cmp eax, JSONB_TEXTRAW
    ja Lmp_badpatch
    mov qword ptr [rsp + MP_EPLABEL], rax
    mov rdi, r13
    mov rsi, r15
    call Lpayload_size
    test rax, rax
    jz Lmp_badpatch
    mov qword ptr [rsp + MP_NPLABEL], rax
    mov qword ptr [rsp + MP_SZPLABEL], rdx
    lea rcx, [r15 + rax]
    add rcx, rdx                    # iPValue
    mov qword ptr [rbp + S24], rcx
    cmp rcx, qword ptr [rsp + MP_IPEND]
    jae Lmp_badpatch
    mov qword ptr [rsp + MP_IPVALUE], rcx
    mov rdi, r13
    mov rsi, rcx
    call Lpayload_size
    test rax, rax
    jz Lmp_badpatch
    mov qword ptr [rsp + MP_NPVALUE], rax
    mov qword ptr [rsp + MP_SZPVALUE], rdx
    mov r15, qword ptr [rbp + S24]
    add r15, rax
    add r15, rdx                    # iPCursor
    cmp r15, qword ptr [rsp + MP_IPEND]
    ja Lmp_badpatch
    mov rcx, qword ptr [rsp + MP_ITSTART]
    mov qword ptr [rbp + S25], rcx  # iTCursor
    mov rax, qword ptr [rsp + MP_ITENDBE]
    add rax, qword ptr [rbx + JP_DELTA]
    mov eax, eax                    # & 0xffffffff
    mov qword ptr [rsp + MP_ITEND], rax
3:  mov rsi, qword ptr [rbp + S25]
    cmp rsi, qword ptr [rsp + MP_ITEND]
    jae 5f
    mov qword ptr [rsp + MP_ITLABEL], rsi
    mov rax, qword ptr [rbx + JP_BLOB]
    movzx eax, byte ptr [rax + rsi]
    and eax, 0x0f
    cmp eax, JSONB_TEXT
    jb Lmp_badtarget
    cmp eax, JSONB_TEXTRAW
    ja Lmp_badtarget
    mov qword ptr [rsp + MP_ETLABEL], rax
    mov rdi, rbx
    call Lpayload_size
    test rax, rax
    jz Lmp_badtarget
    mov qword ptr [rsp + MP_NTLABEL], rax
    mov qword ptr [rsp + MP_SZTLABEL], rdx
    mov rcx, qword ptr [rbp + S25]
    add rcx, rax
    add rcx, rdx                    # iTValue
    mov qword ptr [rbp + S26], rcx
    cmp rcx, qword ptr [rsp + MP_ITEND]
    jae Lmp_badtarget
    mov qword ptr [rsp + MP_ITVALUE], rcx
    mov rdi, rbx
    mov rsi, rcx
    call Lpayload_size
    test rax, rax
    jz Lmp_badtarget
    mov qword ptr [rsp + MP_NTVALUE], rax
    mov qword ptr [rsp + MP_SZTVALUE], rdx
    mov rcx, qword ptr [rbp + S26]
    add rcx, rax
    add rcx, rdx
    cmp rcx, qword ptr [rsp + MP_ITEND]
    ja Lmp_badtarget
    # isEqual = jsonLabelCompare(patch label, target label)
    mov rdi, qword ptr [r13 + JP_BLOB]
    add rdi, qword ptr [rsp + MP_IPLABEL]
    add rdi, qword ptr [rsp + MP_NPLABEL]
    mov rsi, qword ptr [rsp + MP_SZPLABEL]
    mov rax, qword ptr [rsp + MP_EPLABEL]
    xor edx, edx
    cmp rax, JSONB_TEXT
    je 31f
    cmp rax, JSONB_TEXTRAW
    jne 32f
31: mov edx, 1
32: mov rcx, qword ptr [rbx + JP_BLOB]
    add rcx, qword ptr [rbp + S25]
    add rcx, qword ptr [rsp + MP_NTLABEL]
    mov r8, qword ptr [rsp + MP_SZTLABEL]
    mov rax, qword ptr [rsp + MP_ETLABEL]
    xor r9d, r9d
    cmp rax, JSONB_TEXT
    je 33f
    cmp rax, JSONB_TEXTRAW
    jne 34f
33: mov r9d, 1
34: call Llabel_compare
    test rax, rax
    jnz 5f
    mov rcx, qword ptr [rsp + MP_ITVALUE]
    add rcx, qword ptr [rsp + MP_NTVALUE]
    add rcx, qword ptr [rsp + MP_SZTVALUE]
    mov qword ptr [rbp + S25], rcx
    jmp 3b
5:  mov rcx, qword ptr [rsp + MP_IPVALUE]
    mov qword ptr [rbp + S24], rcx
    mov rax, qword ptr [r13 + JP_BLOB]
    movzx eax, byte ptr [rax + rcx]
    and eax, 0x0f                   # x
    mov qword ptr [rbp + S27], rax
    mov rcx, qword ptr [rbp + S25]
    cmp rcx, qword ptr [rsp + MP_ITEND]
    jae 7f
    # line 08: the name exists in the target
    test eax, eax
    jnz 6f
    # line 09-10: remove it
    mov rdi, rbx
    mov rsi, qword ptr [rsp + MP_ITLABEL]
    mov rdx, qword ptr [rsp + MP_NTLABEL]
    add rdx, qword ptr [rsp + MP_SZTLABEL]
    add rdx, qword ptr [rsp + MP_NTVALUE]
    add rdx, qword ptr [rsp + MP_SZTVALUE]
    xor ecx, ecx
    xor r8d, r8d
    call Lblob_edit
    cmp qword ptr [rbx + JP_OOM], 0
    jne Lmp_oom
    jmp Lmp_loop
6:  # line 12: Target[name] = MergePatch(Target[Name], Value)
    mov rax, qword ptr [rbx + JP_DELTA]
    mov qword ptr [rbp + S28], rax
    mov qword ptr [rbx + JP_DELTA], 0
    mov rdi, rbx
    mov rsi, qword ptr [rsp + MP_ITVALUE]
    mov rdx, r13
    mov rcx, qword ptr [rbp + S24]
    call Lmerge_patch
    test rax, rax
    jnz Lmp_rc
    mov rax, qword ptr [rbp + S28]
    add qword ptr [rbx + JP_DELTA], rax
    jmp Lmp_loop
7:  test eax, eax                   # line 13: not found and not null
    jz Lmp_loop
    mov rcx, qword ptr [rsp + MP_NPLABEL]
    add rcx, qword ptr [rsp + MP_SZPLABEL]
    mov qword ptr [rbp + S26], rcx  # szNew
    mov rdx, qword ptr [rsp + MP_ITEND]
    mov qword ptr [rbp + S28], rdx
    cmp eax, JSONB_OBJECT
    je 8f
    # line 15: Target[name] = Value
    mov r8, qword ptr [rsp + MP_NPVALUE]
    add r8, qword ptr [rsp + MP_SZPVALUE]
    add r8, rcx
    mov rdi, rbx
    mov rsi, rdx
    xor edx, edx
    xor ecx, ecx
    call Lblob_edit
    cmp qword ptr [rbx + JP_OOM], 0
    jne Lmp_oom
    mov rdi, qword ptr [rbx + JP_BLOB]
    add rdi, qword ptr [rbp + S28]
    mov rsi, qword ptr [r13 + JP_BLOB]
    add rsi, qword ptr [rsp + MP_IPLABEL]
    mov rdx, qword ptr [rbp + S26]
    call Lmemcpy
    mov rdi, qword ptr [rbx + JP_BLOB]
    add rdi, qword ptr [rbp + S28]
    add rdi, qword ptr [rbp + S26]
    mov rsi, qword ptr [r13 + JP_BLOB]
    add rsi, qword ptr [rbp + S24]
    mov rdx, qword ptr [rsp + MP_NPVALUE]
    add rdx, qword ptr [rsp + MP_SZPVALUE]
    call Lmemcpy
    jmp Lmp_loop
8:  # line 17: Target[name] = MergePatch('{}', value)
    mov rdi, rbx
    mov rsi, qword ptr [rbp + S28]
    xor edx, edx
    xor ecx, ecx
    mov r8, qword ptr [rbp + S26]
    inc r8
    call Lblob_edit
    cmp qword ptr [rbx + JP_OOM], 0
    jne Lmp_oom
    mov rdi, qword ptr [rbx + JP_BLOB]
    add rdi, qword ptr [rbp + S28]
    mov rsi, qword ptr [r13 + JP_BLOB]
    add rsi, qword ptr [rsp + MP_IPLABEL]
    mov rdx, qword ptr [rbp + S26]
    call Lmemcpy
    mov rax, qword ptr [rbx + JP_BLOB]
    add rax, qword ptr [rbp + S28]
    add rax, qword ptr [rbp + S26]
    mov byte ptr [rax], 0
    mov rax, qword ptr [rbx + JP_DELTA]
    mov qword ptr [rbp + S27], rax
    mov qword ptr [rbx + JP_DELTA], 0
    mov rdi, rbx
    mov rsi, qword ptr [rbp + S28]
    add rsi, qword ptr [rbp + S26]
    mov rdx, r13
    mov rcx, qword ptr [rbp + S24]
    call Lmerge_patch
    test rax, rax
    jnz Lmp_rc
    mov rax, qword ptr [rbp + S27]
    add qword ptr [rbx + JP_DELTA], rax
    jmp Lmp_loop
Lmp_done:
    cmp qword ptr [rbx + JP_DELTA], 0
    je Lmp_ret
    mov rdi, rbx
    mov rsi, r12
    call Lafter_edit
Lmp_ret:
    xor eax, eax                    # JSON_MERGE_OK
    cmp qword ptr [rbx + JP_OOM], 0
    je Lmp_rc
Lmp_oom:
    mov eax, JSON_MERGE_OOM
    jmp Lmp_rc
Lmp_badpatch:
    mov eax, JSON_MERGE_BADPATCH
    jmp Lmp_rc
Lmp_badtarget:
    mov eax, JSON_MERGE_BADTARGET
Lmp_rc:
    LEAVE

# ===========================================================================
#  aggregates: json_group_array(V), json_group_object(N, V)
#  state = a JsonString (JS_SIZE bytes)
# ===========================================================================

# rax _sqlf_json_group_array_step(state, argv, argc, ctx) — jsonArrayStep
# rbx = state, r12 = argv, r13 = ctx
FN _sqlf_json_group_array_step
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rcx
    cmp qword ptr [rbx + JS_INIT], 0
    jne 1f
    mov rsi, r13
    call Ljs_init
    mov rdi, rbx
    mov esi, '['
    call Ljs_char
    jmp 2f
1:  cmp qword ptr [rbx + JS_USED], 1
    jbe 2f
    mov rdi, rbx
    mov esi, ','
    call Ljs_char
2:  mov qword ptr [rbx + JS_CTX], r13
    mov rdi, rbx
    mov rsi, r12
    call Ljs_sqlvalue
    xor eax, eax
    LEAVE

# rax _sqlf_json_group_object_step(state, argv, argc, ctx) — jsonObjectStep
# rbx = state, r12 = argv, r13 = ctx, r14 = the label
FN _sqlf_json_group_object_step
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rcx
    cmp qword ptr [rbx + JS_INIT], 0
    jne 1f
    mov rsi, r13
    call Ljs_init
    mov rdi, rbx
    mov esi, '{'
    call Ljs_char
    jmp 2f
1:  cmp qword ptr [rbx + JS_USED], 1
    jbe 2f
    mov rdi, rbx
    mov esi, ','
    call Ljs_char
2:  mov qword ptr [rbx + JS_CTX], r13
    # the label: sqlite3_value_text up to its first NUL (0 for NULL)
    mov rdi, r12
    call _sqlu_text
    xor r14d, r14d
    test rcx, rcx
    jnz 4f
    mov r14, rax
    test r14, r14
    jnz 3f
    lea r14, [rip + l_jnull]
3:  xor ecx, ecx
31: cmp rcx, rdx
    jae 32f
    cmp byte ptr [r14 + rcx], 0
    je 32f
    inc rcx
    jmp 31b
32: mov rdx, rcx
4:  mov rdi, rbx
    mov rsi, r14
    call Ljs_string
    mov rdi, rbx
    mov esi, ':'
    call Ljs_char
    mov rdi, rbx
    lea rsi, [r12 + 24]
    call Ljs_sqlvalue
    xor eax, eax
    LEAVE

# (t,a,b) _sqlf_json_group_array_final(state, ctx) — jsonArrayCompute
FN _sqlf_json_group_array_final
    mov edx, ']'
    lea rcx, [rip + l_jempty_arr]
    jmp Lgroup_final
# (t,a,b) _sqlf_json_group_object_final(state, ctx) — jsonObjectCompute
FN _sqlf_json_group_object_final
    mov edx, '}'
    lea rcx, [rip + l_jempty_obj]
Lgroup_final:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    cmp qword ptr [rbx + JS_INIT], 0
    jne 1f
    # no rows: "[]" / "{}"
    mov eax, V_JSON
    mov rdx, rcx
    mov ecx, 2
    LEAVE
1:  mov qword ptr [rbx + JS_CTX], r12
    mov rsi, rdx
    mov rdi, rbx
    call Ljs_char
    mov rdi, rbx
    mov esi, 1
    call Ljs_result
    LEAVE

# ===========================================================================
#  json_each / json_tree: the cursor is run to the end and its rows are
#  materialized into a ROWSET (columns key, value, type, atom, id, parent,
#  fullkey, path; the hidden json / root columns are not exposed)
# ===========================================================================

# JsonEachCursor
.equ EC_ROWID,   0
.equ EC_I,       8
.equ EC_IEND,    16
.equ EC_NROOT,   24
.equ EC_ETYPE,   32
.equ EC_REC,     40              /* bRecursive: json_tree */
.equ EC_NPARENT, 48
.equ EC_NPALLOC, 56
.equ EC_APARENT, 64
.equ EC_PATH,    72              /* JsonString */
.equ EC_PARSE,   (72 + JS_SIZE)  /* JsonParse */
.equ EC_SIZE,    (72 + JS_SIZE + JP_SIZE)

# JsonParent
.equ PA_IHEAD,  0
.equ PA_IVALUE, 8
.equ PA_IEND,   16
.equ PA_NPATH,  24
.equ PA_IKEY,   32
.equ PA_SIZE,   40

# i Lec_skip_label(c) — jsonSkipLabel (leaf; clobbers rcx, rdx, rsi, r8-r11)
Lec_skip_label:
    cmp qword ptr [rdi + EC_ETYPE], JSONB_OBJECT
    jne 1f
    push rdi
    mov rsi, qword ptr [rdi + EC_I]
    add rdi, EC_PARSE
    call Lpayload_size
    pop rdi
    add rax, rdx
    add rax, qword ptr [rdi + EC_I]
    ret
1:  mov rax, qword ptr [rdi + EC_I]
    ret

# Lec_path_name(c) — jsonAppendPathName
# rbx = c, r12 = &c->path, r13 = z, r14 = sz, r15 = the length up to a NUL;
# [rsp] 32 bytes for "[N]"
Lec_path_name:
    ENTER
    sub rsp, 32
    mov rbx, rdi
    lea r12, [rbx + EC_PATH]
    cmp qword ptr [rbx + EC_ETYPE], JSONB_ARRAY
    jne 2f
    mov rax, qword ptr [rbx + EC_NPARENT]
    dec rax
    imul rax, rax, PA_SIZE
    add rax, qword ptr [rbx + EC_APARENT]
    mov rsi, qword ptr [rax + PA_IKEY]
    mov byte ptr [rsp], '['
    lea rdi, [rsp + 1]
    call Li64_dec
    mov byte ptr [rax], ']'
    inc rax
    mov rdx, rax
    sub rdx, rsp
    mov rsi, rsp
    mov rdi, r12
    call Ljs_raw
    LEAVE
2:  lea rdi, [rbx + EC_PARSE]
    mov rsi, qword ptr [rbx + EC_I]
    call Lpayload_size
    mov rcx, qword ptr [rbx + EC_I]
    add rcx, rax
    mov r13, qword ptr [rbx + EC_PARSE + JP_BLOB]
    add r13, rcx                    # z
    mov r14, rdx                    # sz
    # %.*s stops at a NUL
    xor r15d, r15d
3:  cmp r15, r14
    jae 4f
    cmp byte ptr [r13 + r15], 0
    je 4f
    inc r15
    jmp 3b
4:  mov r8d, 1                      # needQuote
    test r14, r14
    jz 6f
    lea r11, [rip + l_jctype]
    movzx eax, byte ptr [r13]
    test byte ptr [r11 + rax], 2
    jz 6f
    xor ecx, ecx
5:  cmp rcx, r14
    jae 51f
    movzx eax, byte ptr [r13 + rcx]
    test byte ptr [r11 + rax], 6
    jz 6f
    inc rcx
    jmp 5b
51: xor r8d, r8d
6:  test r8d, r8d
    jz 7f
    mov rdi, r12
    lea rsi, [rip + l_jdq_dot]
    mov edx, 2
    call Ljs_raw
    mov rdi, r12
    mov rsi, r13
    mov rdx, r15
    call Ljs_raw
    mov rdi, r12
    mov esi, C_DQ
    call Ljs_char
    LEAVE
7:  mov rdi, r12
    mov esi, '.'
    call Ljs_char
    mov rdi, r12
    mov rsi, r13
    mov rdx, r15
    call Ljs_raw
    LEAVE

# 0/1 Lec_next(c) — jsonEachNext (1 = out of memory)
# rbx = c, r12 = &c->parse, r13 = levelChange, r14 = i, r15 = x;
# x24 (n) → [rbp + S24], x25 (sz) → [rbp + S25], x26 (nNew) → [rbp + S26],
# x27 (the new parent array) → [rbp + S27]
Lec_next:
    ENTER 40
    mov rbx, rdi
    lea r12, [rbx + EC_PARSE]
    cmp qword ptr [rbx + EC_REC], 0
    je 50f
    xor r13d, r13d                  # levelChange
    call Lec_skip_label
    mov r14, rax                    # i
    mov rcx, qword ptr [r12 + JP_BLOB]
    movzx r15d, byte ptr [rcx + r14]
    and r15d, 0x0f                  # x
    mov rdi, r12
    mov rsi, r14
    call Lpayload_size
    mov qword ptr [rbp + S24], rax  # n
    mov qword ptr [rbp + S25], rdx  # sz
    cmp r15d, JSONB_OBJECT
    je 1f
    cmp r15d, JSONB_ARRAY
    jne 4f
1:  mov rax, qword ptr [rbx + EC_NPARENT]
    cmp rax, qword ptr [rbx + EC_NPALLOC]
    jb 2f
    mov rax, qword ptr [rbx + EC_NPALLOC]
    lea rax, [rax * 2 + 3]          # nNew
    mov qword ptr [rbp + S26], rax
    imul rdi, rax, PA_SIZE
    call _arena_alloc
    test rax, rax
    jz 9f
    mov qword ptr [rbp + S27], rax
    mov rsi, qword ptr [rbx + EC_APARENT]
    mov rdx, qword ptr [rbx + EC_NPARENT]
    imul rdx, rdx, PA_SIZE
    test rsi, rsi
    jz 11f
    mov rdi, rax
    call Lmemcpy
11: mov rax, qword ptr [rbp + S27]
    mov qword ptr [rbx + EC_APARENT], rax
    mov rax, qword ptr [rbp + S26]
    mov qword ptr [rbx + EC_NPALLOC], rax
2:  mov r13d, 1
    mov rax, qword ptr [rbx + EC_NPARENT]
    imul rax, rax, PA_SIZE
    add rax, qword ptr [rbx + EC_APARENT]   # pParent
    mov rcx, qword ptr [rbx + EC_I]
    mov qword ptr [rax + PA_IHEAD], rcx
    mov qword ptr [rax + PA_IVALUE], r14
    mov rcx, r14
    add rcx, qword ptr [rbp + S24]
    add rcx, qword ptr [rbp + S25]
    mov qword ptr [rax + PA_IEND], rcx
    mov qword ptr [rax + PA_IKEY], -1
    mov rcx, qword ptr [rbx + EC_PATH + JS_USED]
    mov qword ptr [rax + PA_NPATH], rcx
    cmp qword ptr [rbx + EC_ETYPE], 0
    je 3f
    cmp qword ptr [rbx + EC_NPARENT], 0
    je 3f
    mov rdi, rbx
    call Lec_path_name
3:  inc qword ptr [rbx + EC_NPARENT]
    mov rcx, r14
    add rcx, qword ptr [rbp + S24]
    mov qword ptr [rbx + EC_I], rcx
    jmp 5f
4:  mov rcx, r14
    add rcx, qword ptr [rbp + S24]
    add rcx, qword ptr [rbp + S25]
    mov qword ptr [rbx + EC_I], rcx
5:  mov rcx, qword ptr [rbx + EC_NPARENT]
    test rcx, rcx
    jz 6f
    dec rcx
    imul rax, rcx, PA_SIZE
    add rax, qword ptr [rbx + EC_APARENT]
    mov rdx, qword ptr [rbx + EC_I]
    cmp rdx, qword ptr [rax + PA_IEND]
    jb 6f
    mov qword ptr [rbx + EC_NPARENT], rcx
    mov rdx, qword ptr [rax + PA_NPATH]
    mov qword ptr [rbx + EC_PATH + JS_USED], rdx
    mov r13d, 1
    jmp 5b
6:  test r13, r13
    jz 60f
    mov rcx, qword ptr [rbx + EC_NPARENT]
    xor edx, edx
    test rcx, rcx
    jz 61f
    dec rcx
    imul rax, rcx, PA_SIZE
    add rax, qword ptr [rbx + EC_APARENT]
    mov rax, qword ptr [rax + PA_IVALUE]
    mov rcx, qword ptr [r12 + JP_BLOB]
    movzx edx, byte ptr [rcx + rax]
    and edx, 0x0f
61: mov qword ptr [rbx + EC_ETYPE], rdx
    jmp 60f
50: mov rdi, rbx
    call Lec_skip_label
    mov r14, rax
    mov rdi, r12
    mov rsi, r14
    call Lpayload_size
    lea rcx, [r14 + rax]
    add rcx, rdx
    mov qword ptr [rbx + EC_I], rcx
60: cmp qword ptr [rbx + EC_ETYPE], JSONB_ARRAY
    jne 62f
    mov rcx, qword ptr [rbx + EC_NPARENT]
    test rcx, rcx
    jz 62f
    dec rcx
    imul rax, rcx, PA_SIZE
    add rax, qword ptr [rbx + EC_APARENT]
    inc qword ptr [rax + PA_IKEY]
62: inc qword ptr [rbx + EC_ROWID]
    xor eax, eax
    LEAVE
9:  mov eax, 1
    LEAVE

# n Lec_path_length(c) — jsonEachPathLength
# rbx = c, r12 = n, r13 = z, r14 = the cut character, r15 = the lookup rc
Lec_path_length:
    ENTER
    mov rbx, rdi
    mov r12, qword ptr [rbx + EC_PATH + JS_USED]    # n
    mov r13, qword ptr [rbx + EC_PATH + JS_BUF]     # z
    cmp qword ptr [rbx + EC_ROWID], 0
    jne 9f
    cmp qword ptr [rbx + EC_REC], 0
    je 9f
    cmp r12, 2
    jb 9f
1:  cmp r12, 1
    jbe 9f
    dec r12
    movzx r14d, byte ptr [r13 + r12]
    cmp r14d, '['
    je 2f
    cmp r14d, '.'
    jne 1b
2:  mov byte ptr [r13 + r12], 0
    lea rdi, [rbx + EC_PARSE]
    xor esi, esi
    lea rdx, [r13 + 1]
    xor ecx, ecx
    call Llookup_step
    mov byte ptr [r13 + r12], r14b
    LOOKUP_ISERR eax
    jae 1b
    mov r15, rax
    lea rdi, [rbx + EC_PARSE]
    mov rsi, rax
    call Lpayload_size
    add rax, r15
    cmp rax, qword ptr [rbx + EC_I]
    jne 1b
9:  mov rax, r12
    LEAVE

# (t,a,b) Lcopy_text(ptr, len, ctx) — an arena copy as V_STR (TRANSIENT)
Lcopy_text:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov rdi, rsi
    mov rsi, rdx
    call _sqlu_alloc
    test rax, rax
    jz 8f
    mov r13, rax
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r12
    call Lmemcpy
    mov eax, V_STR
    mov rdx, r13
    mov rcx, r12
    LEAVE
8:  xor eax, eax
    xor edx, edx
    xor ecx, ecx
    LEAVE

# Lec_columns(c, slots*, ctx) — jsonEachColumn for every column of the row
# rbx = c, r12 = slots, r13 = ctx, r14 = &c->parse, r15 = j / i (the value);
# x24 (n / the value's type) → [rbp + S24], x25 (&zBuf[j] / nBase) → [rbp + S25]
Lec_columns:
    ENTER 40
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    lea r14, [rbx + EC_PARSE]
    # --- key
    cmp qword ptr [rbx + EC_NPARENT], 0
    jne 5f
    cmp qword ptr [rbx + EC_NROOT], 1
    je 10f
    mov rdi, rbx
    call Lec_path_length
    mov r15, rax                    # j
    mov rcx, qword ptr [rbx + EC_NROOT]
    sub rcx, r15                    # n
    mov qword ptr [rbp + S24], rcx
    jz 10f
    mov rax, qword ptr [rbx + EC_PATH + JS_BUF]
    add rax, r15                    # &zBuf[j]
    mov qword ptr [rbp + S25], rax
    cmp byte ptr [rax], '['
    jne 2f
    lea rdi, [rax + 1]
    lea rsi, [rcx - 1]
    call Latoi64
    mov rdx, rax
    mov eax, V_INT
    xor ecx, ecx
    jmp 8f
2:  cmp byte ptr [rax + 1], C_DQ
    jne 3f
    lea rdi, [rax + 2]
    lea rsi, [rcx - 3]
    jmp 4f
3:  lea rdi, [rax + 1]
    lea rsi, [rcx - 1]
4:  mov rdx, r13
    call Lcopy_text
    jmp 8f
5:  cmp qword ptr [rbx + EC_ETYPE], JSONB_OBJECT
    jne 6f
    mov rdi, r14
    mov rsi, qword ptr [rbx + EC_I]
    mov rdx, r13
    call Lreturn_from_blob
    jmp 8f
6:  mov rax, qword ptr [rbx + EC_NPARENT]
    dec rax
    imul rax, rax, PA_SIZE
    add rax, qword ptr [rbx + EC_APARENT]
    mov rdx, qword ptr [rax + PA_IKEY]
    mov eax, V_INT
    xor ecx, ecx
8:  mov qword ptr [r12], rax
    mov qword ptr [r12 + 8], rdx
    mov qword ptr [r12 + 16], rcx
10: # --- value
    mov rdi, rbx
    call Lec_skip_label
    mov r15, rax                    # i (the value)
    mov rdi, r14
    mov rsi, r15
    mov rdx, r13
    call Lreturn_from_blob
    mov r8, qword ptr [r14 + JP_BLOB]
    movzx r8d, byte ptr [r8 + r15]
    and r8d, 0x0f                   # its type
    mov qword ptr [rbp + S24], r8
    cmp r8d, JSONB_ARRAY
    jb 11f
    cmp rax, V_STR
    jne 11f
    mov eax, V_JSON                 # an array / object: the JSON subtype
11: mov qword ptr [r12 + 24], rax
    mov qword ptr [r12 + 32], rdx
    mov qword ptr [r12 + 40], rcx
    # --- type
    mov rdi, qword ptr [rbp + S24]
    call Ltype_name
    mov qword ptr [r12 + 48], rax
    mov qword ptr [r12 + 56], rdx
    mov qword ptr [r12 + 64], rcx
    # --- atom
    cmp qword ptr [rbp + S24], JSONB_ARRAY
    jae 12f
    mov rdi, r14
    mov rsi, r15
    mov rdx, r13
    call Lreturn_from_blob
    mov qword ptr [r12 + 72], rax
    mov qword ptr [r12 + 80], rdx
    mov qword ptr [r12 + 88], rcx
12: # --- id
    mov qword ptr [r12 + 96], V_INT
    mov rax, qword ptr [rbx + EC_I]
    mov qword ptr [r12 + 104], rax
    # --- parent
    mov rax, qword ptr [rbx + EC_NPARENT]
    test rax, rax
    jz 13f
    cmp qword ptr [rbx + EC_REC], 0
    je 13f
    dec rax
    imul rax, rax, PA_SIZE
    add rax, qword ptr [rbx + EC_APARENT]
    mov rax, qword ptr [rax + PA_IHEAD]
    mov qword ptr [r12 + 120], V_INT
    mov qword ptr [r12 + 128], rax
13: # --- fullkey
    mov rax, qword ptr [rbx + EC_PATH + JS_USED]    # nBase
    mov qword ptr [rbp + S25], rax
    cmp qword ptr [rbx + EC_NPARENT], 0
    je 14f
    mov rdi, rbx
    call Lec_path_name
14: mov rdi, qword ptr [rbx + EC_PATH + JS_BUF]
    mov rsi, qword ptr [rbx + EC_PATH + JS_USED]
    mov rdx, r13
    call Lcopy_text
    mov qword ptr [r12 + 144], rax
    mov qword ptr [r12 + 152], rdx
    mov qword ptr [r12 + 160], rcx
    mov rax, qword ptr [rbp + S25]
    mov qword ptr [rbx + EC_PATH + JS_USED], rax
    # --- path
    mov rdi, rbx
    call Lec_path_length
    mov rsi, rax
    mov rdi, qword ptr [rbx + EC_PATH + JS_BUF]
    mov rdx, r13
    call Lcopy_text
    mov qword ptr [r12 + 168], rax
    mov qword ptr [r12 + 176], rdx
    mov qword ptr [r12 + 184], rcx
    LEAVE

# ROWSET* _sqltvf_json_each(argv, argc, ctx) / _sqltvf_json_tree —
# jsonEachFilter + the xNext / xColumn loop
# rbx = argv, r12 = argc, r13 = ctx, r14 = bRecursive, r15 = cursor;
# x24 (sParse) → [rbp + S24], x25 (rowset) → [rbp + S25],
# x26 (nJson / zRoot) → [rbp + S26], x27 (i) → [rbp + S27]
FN _sqltvf_json_each
    xor ecx, ecx
    jmp Lec_run
FN _sqltvf_json_tree
    mov ecx, 1
Lec_run:
    ENTER 40
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov edi, EC_SIZE
    call _arena_alloc
    test rax, rax
    jz Lec_oom
    mov r15, rax                    # cursor
    xor ecx, ecx
    xor edx, edx
1:  mov qword ptr [r15 + rcx], rdx
    add rcx, 8
    cmp rcx, EC_SIZE
    jb 1b
    mov qword ptr [r15 + EC_REC], r14
    lea rax, [r15 + EC_PARSE]       # sParse
    mov qword ptr [rbp + S24], rax
    lea rdi, [r15 + EC_PATH]
    mov rsi, r13
    call Ljs_init
    mov edi, 8
    call _rs_new
    mov qword ptr [rbp + S25], rax  # rowset
    # the JSON argument
    mov rdi, rbx
    call Larg_might_be_binary
    test rax, rax
    jz 2f
    mov rcx, qword ptr [rbp + S24]
    mov rax, qword ptr [rbx + 8]
    mov qword ptr [rcx + JP_BLOB], rax
    mov rax, qword ptr [rbx + 16]
    mov qword ptr [rcx + JP_NBLOB], rax
    jmp 3f
2:  mov rdi, rbx
    call _sqlu_text
    test rcx, rcx
    jnz Lec_rows                    # NULL: no rows
    mov qword ptr [rbp + S26], rdx
    mov rdi, rax
    mov rsi, rdx
    mov rdx, r13
    call Ldup
    test rax, rax
    jz Lec_fail
    mov rcx, qword ptr [rbp + S24]
    mov qword ptr [rcx + JP_JSON], rax
    mov rax, qword ptr [rbp + S26]
    mov qword ptr [rcx + JP_NJSON], rax
    mov rdi, rcx
    xor esi, esi
    call Lconvert_text_to_blob
    test rax, rax
    jz 3f
    mov rcx, qword ptr [rbp + S24]
    cmp qword ptr [rcx + JP_OOM], 0
    jne Lec_oom
    mov rdi, r13
    call Lmalformed
    jmp Lec_fail
3:  cmp r12, 2
    jl 6f
    # root path (idxNum 3)
    lea rdi, [rbx + 24]
    mov rsi, r13
    call Lpath_text
    test rax, rax
    jz Lec_rows
    mov qword ptr [rbp + S26], rax  # zRoot
    cmp byte ptr [rax], '$'
    jne Lec_badroot
    mov rdi, rax
    call Lstrlen
    mov qword ptr [r15 + EC_NROOT], rax
    mov rax, qword ptr [rbp + S26]
    cmp byte ptr [rax + 1], 0
    jne 4f
    mov qword ptr [rbp + S27], 0    # i
    mov qword ptr [r15 + EC_I], 0
    mov qword ptr [r15 + EC_ETYPE], 0
    jmp 5f
4:  mov rdi, qword ptr [rbp + S24]
    xor esi, esi
    lea rdx, [rax + 1]
    xor ecx, ecx
    call Llookup_step
    mov qword ptr [rbp + S27], rax
    LOOKUP_ISERR eax
    jb 41f
    cmp eax, LOOKUP_NOTFOUND
    je Lec_rows
    jmp Lec_badroot
41: mov rcx, qword ptr [rbp + S24]
    mov rax, qword ptr [rcx + JP_ILABEL]
    test rax, rax
    jz 42f
    mov qword ptr [r15 + EC_I], rax
    mov qword ptr [r15 + EC_ETYPE], JSONB_OBJECT
    jmp 5f
42: mov rax, qword ptr [rbp + S27]
    mov qword ptr [r15 + EC_I], rax
    mov qword ptr [r15 + EC_ETYPE], JSONB_ARRAY
5:  lea rdi, [r15 + EC_PATH]
    mov rsi, qword ptr [rbp + S26]
    mov rdx, qword ptr [r15 + EC_NROOT]
    call Ljs_raw
    jmp 7f
6:  mov qword ptr [rbp + S27], 0
    mov qword ptr [r15 + EC_I], 0
    mov qword ptr [r15 + EC_ETYPE], 0
    mov qword ptr [r15 + EC_NROOT], 1
    lea rdi, [r15 + EC_PATH]
    lea rsi, [rip + l_jdollar]
    mov edx, 1
    call Ljs_raw
7:  mov qword ptr [r15 + EC_NPARENT], 0
    mov rdi, qword ptr [rbp + S24]
    mov rsi, qword ptr [rbp + S27]
    call Lpayload_size
    mov rcx, qword ptr [rbp + S27]
    lea r8, [rcx + rax]
    add r8, rdx
    mov qword ptr [r15 + EC_IEND], r8
    mov r9, qword ptr [rbp + S24]
    mov r9, qword ptr [r9 + JP_BLOB]
    movzx r10d, byte ptr [r9 + rcx]
    and r10d, 0x0f
    cmp r10d, JSONB_ARRAY
    jb 8f
    test r14, r14
    jnz 8f
    add rcx, rax
    mov qword ptr [r15 + EC_I], rcx
    mov qword ptr [r15 + EC_ETYPE], r10
    mov edi, PA_SIZE
    call _arena_alloc
    test rax, rax
    jz Lec_oom
    mov qword ptr [r15 + EC_APARENT], rax
    mov qword ptr [r15 + EC_NPARENT], 1
    mov qword ptr [r15 + EC_NPALLOC], 1
    mov qword ptr [rax + PA_IKEY], 0
    mov rcx, qword ptr [r15 + EC_IEND]
    mov qword ptr [rax + PA_IEND], rcx
    mov rcx, qword ptr [r15 + EC_I]
    mov qword ptr [rax + PA_IHEAD], rcx
    mov rcx, qword ptr [rbp + S27]
    mov qword ptr [rax + PA_IVALUE], rcx
    mov qword ptr [rax + PA_NPATH], 0
8:  # the scan
    mov rax, qword ptr [r15 + EC_I]
    cmp rax, qword ptr [r15 + EC_IEND]
    jae Lec_rows
    mov rdi, qword ptr [rbp + S25]
    call _rs_push
    mov rsi, rax
    mov rdi, r15
    mov rdx, r13
    call Lec_columns
    cmp qword ptr [r13 + CTX_ERR], 0
    jne Lec_fail
    mov rdi, r15
    call Lec_next
    test rax, rax
    jnz Lec_oom
    jmp 8b
Lec_rows:
    mov rax, qword ptr [rbp + S25]
    LEAVE
Lec_badroot:
    mov rdi, r13
    mov rsi, qword ptr [rbp + S26]
    call Lbad_path
    jmp Lec_fail
Lec_oom:
    mov rdi, r13
    call Lnomem
Lec_fail:
    xor eax, eax
    LEAVE
