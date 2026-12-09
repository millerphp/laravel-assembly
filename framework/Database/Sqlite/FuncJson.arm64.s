// ============================================================================
//  SQL function library — JSON1 (AArch64): SQLite 3.45.2's json.c, ported
//  routine by routine (comments name the C function mirrored). 3.45 is the
//  JSONB-based design: text is parsed into the internal JSONB blob
//  (jsonTranslateTextToBlob, JSON5 accepted), lookups / edits work on the
//  blob (jsonLookupStep, jsonBlobEdit, jsonMergePatch), output is rendered by
//  jsonTranslateBlobToText / jsonReturnFromBlob. The jsonb_* functions, the
//  parse cache (results are the same without it) and json_parse (debug) are
//  not ported. A BLOB argument that looks like JSONB is used as JSONB, as in
//  the C (jsonFuncArgMightBeBinary / jsonArgIsJsonb); other BLOBs are read as
//  text (json_*) or rejected ("JSON cannot hold BLOB values") where the C
//  does so.
//
//  Contract: framework/View/ENGINE.md, "SQL engine" → "Function library".
//    scalars    (t,a,b) _sqlf_json_*(argv, argc, ctx)
//    aggregates x0 step(state, argv, argc, ctx) / (t,a,b) final(state, ctx),
//               state = a JsonString (JS_SIZE zeroed bytes)
//    TVFs       ROWSET* _sqltvf_json_each / _sqltvf_json_tree(argv, argc, ctx)
//
//  JSON SUBTYPE (sqlite3_result_subtype 'J'): a JSON text result is V_JSON
//  (V_STR | VF_JSON, sqlite.inc) instead of V_STR. The SFF_SUBTYPE functions
//  (json_array, json_object, json_quote, json_insert / replace / set,
//  json_group_array / object) may get V_JSON arguments — read as TEXT
//  everywhere, and as JSON (not quoted) where the C checks the subtype:
//  jsonAppendSqlValue (Ljs_sqlvalue) and jsonFunctionArgToBlob. Every other
//  function gets plain V_STR arguments (the engine strips the subtype).
// ============================================================================
.include "laravel.inc"
.include "mem.inc"
.include "sqlite.inc"

// a 64-bit constant in four moves
.macro MOV64 reg, val
    movz \reg, #((\val) & 0xffff)
    movk \reg, #(((\val) >> 16) & 0xffff), lsl #16
    movk \reg, #(((\val) >> 32) & 0xffff), lsl #32
    movk \reg, #(((\val) >> 48) & 0xffff), lsl #48
.endm

// leave a function entered with ENTER, whatever sp is now
.macro JRET
    mov sp, x29
    LEAVE
.endm

// JSONB element types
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

// jsonLookupStep errors (u32): ISERROR(x) = x >= PATHERROR
.equ LOOKUP_ERROR,     0xffffffff
.equ LOOKUP_NOTFOUND,  0xfffffffe
.equ LOOKUP_PATHERROR, 0xfffffffd

.equ JEDIT_DEL,  1
.equ JEDIT_REPL, 2
.equ JEDIT_INS,  3
.equ JEDIT_SET,  4

// function flags (sqlite3_user_data)
.equ JSON_JSON,   1
.equ JSON_SQL,    2
.equ JSON_ABPATH, 3

// jsonParseFuncArg flags
.equ JSON_EDITABLE,  1
.equ JSON_KEEPERROR, 2

// jsonMergePatch results
.equ JSON_MERGE_OK,        0
.equ JSON_MERGE_BADTARGET, 1
.equ JSON_MERGE_BADPATCH,  2
.equ JSON_MERGE_OOM,       3

// characters awkward to write as literals
.equ C_DQ, 0x22
.equ C_SQ, 0x27
.equ C_BS, 0x5c

// JsonParse (64-bit fields; the C's u32 offsets fit)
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

// JsonString: zBuf has 16 bytes of room in front (for the JSON tag)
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
// sqlite3CtypeMap: 0x01 space, 0x02 alpha, 0x04 digit, 0x08 xdigit,
// 0x20 lower, 0x40 $ _ and >= 0x80, 0x80 quote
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
// jsonbType[] names, 8 bytes each (NUL padded)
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
// jsonAppendString's aSpecial[]
l_jspecial:
    .byte 0, 0, 0, 0, 0, 0, 0, 0, 0x62, 0x74, 0x6e, 0, 0x66, 0x72, 0, 0
    .byte 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
l_jnullblob:  .byte JSONB_NULL                    // jsonFunctionArgToBlob aNull[]
l_jemptyobj:  .byte JSONB_ARRAY, JSONB_OBJECT     // jsonCreateEditSubstructure
l_jesc_dq:    .byte C_BS, C_DQ                    // \"
l_jesc_u0009: .byte C_BS
              .ascii "u0009"
l_jesc_u0000: .byte C_BS
              .ascii "u0000"
l_jesc_u00:   .byte C_BS
              .ascii "u00"
l_jdq_dot:    .byte 0x2e, C_DQ                    // ."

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

// ===========================================================================
//  small leaf helpers (clobber x9-x15 only)
// ===========================================================================

// Lmemcpy(dst, src, n) — forward byte copy (also fine when dst < src)
Lmemcpy:
    mov x9, #0
1:  cmp x9, x2
    b.hs 2f
    ldrb w10, [x1, x9]
    strb w10, [x0, x9]
    add x9, x9, #1
    b 1b
2:  ret

// Lmemmove(dst, src, n)
Lmemmove:
    cmp x0, x1
    b.ls Lmemcpy
    mov x9, x2
1:  cbz x9, 2f
    sub x9, x9, #1
    ldrb w10, [x1, x9]
    strb w10, [x0, x9]
    b 1b
2:  ret

// len Lstrlen(z)
Lstrlen:
    mov x9, x0
1:  ldrb w10, [x9], #1
    cbnz w10, 1b
    sub x0, x9, x0
    sub x0, x0, #1
    ret

// 1/0 Lstrneq(z, lit, n) — strncmp(z, lit, n)==0 (lit has no NUL in n)
Lstrneq:
    mov x9, #0
1:  cmp x9, x2
    b.hs 2f
    ldrb w10, [x0, x9]
    ldrb w11, [x1, x9]
    cmp w10, w11
    b.ne 3f
    add x9, x9, #1
    b 1b
2:  mov x0, #1
    ret
3:  mov x0, #0
    ret

// 1/0 Lstrnieq(z, lit, n) — sqlite3StrNICmp(z, lit, n)==0, lit lower-case
Lstrnieq:
    mov x9, #0
1:  cmp x9, x2
    b.hs 2f
    ldrb w10, [x0, x9]
    sub w12, w10, #'A'
    cmp w12, #25
    b.hi 11f
    add w10, w10, #32
11: ldrb w11, [x1, x9]
    cmp w10, w11
    b.ne 3f
    add x9, x9, #1
    b 1b
2:  mov x0, #1
    ret
3:  mov x0, #0
    ret

// n Lspn(z) — strspn(z, " \t\n\r")
Lspn:
    mov x9, #0
1:  ldrb w10, [x0, x9]
    cmp w10, #0x20
    b.eq 2f
    cmp w10, #0x09
    b.eq 2f
    cmp w10, #0x0a
    b.eq 2f
    cmp w10, #0x0d
    b.ne 3f
2:  add x9, x9, #1
    b 1b
3:  mov x0, x9
    ret

// flags: eq when w-reg is a jsonIsspace() byte (\t \n \r space)
.macro JISSPACE wc
    cmp \wc, #0x20
    ccmp \wc, #0x09, #4, ne
    ccmp \wc, #0x0a, #4, ne
    ccmp \wc, #0x0d, #4, ne
.endm

// flags: ls when the byte is an ASCII digit
.macro ISDIGIT wc, wt
    sub \wt, \wc, #'0'
    cmp \wt, #9
.endm

// wt = sqlite3CtypeMap[xc] (xc a byte value in an x register); clobbers x15
.macro CTYPE wt, xc
    LA x15, l_jctype
    ldrb \wt, [x15, \xc]
.endm

// 1/0 Lis2hex(z) — jsonIs2Hex
Lis2hex:
    LA x15, l_jctype
    ldrb w9, [x0]
    ldrb w9, [x15, x9]
    tbz w9, #3, 1f
    ldrb w9, [x0, #1]
    ldrb w9, [x15, x9]
    tbz w9, #3, 1f
    mov x0, #1
    ret
1:  mov x0, #0
    ret

// 1/0 Lis4hex(z) — jsonIs4Hex
Lis4hex:
    LA x15, l_jctype
    mov x10, #0
1:  ldrb w9, [x0, x10]
    ldrb w9, [x15, x9]
    tbz w9, #3, 2f
    add x10, x10, #1
    cmp x10, #4
    b.lo 1b
    mov x0, #1
    ret
2:  mov x0, #0
    ret

// 1/0 Lis4hexB(z) — jsonIs4HexB: z[0]=='u' and 4 hex digits follow
Lis4hexB:
    ldrb w9, [x0]
    cmp w9, #'u'
    b.ne 1f
    add x0, x0, #1
    b Lis4hex
1:  mov x0, #0
    ret

// v Lhexval(c) — jsonHexToInt (valid hex digit assumed)
.macro HEXVAL wd, ws
    lsr \wd, \ws, #6
    and \wd, \wd, #1
    add \wd, \wd, \wd, lsl #3
    add \wd, \wd, \ws
    and \wd, \wd, #0xf
.endm

// (cp, size) Lutf8_read_limited(z, n) — sqlite3Utf8ReadLimited (n > 0)
Lutf8_read_limited:
    ldrb w9, [x0]
    mov x11, #1
    cmp w9, #0xc0
    b.lo 9f
    // sqlite3Utf8Trans1[c-0xc0]
    cmp w9, #0xe0
    b.hs 1f
    and w9, w9, #0x1f
    b 4f
1:  cmp w9, #0xf0
    b.hs 2f
    and w9, w9, #0x0f
    b 4f
2:  cmp w9, #0xf8
    b.hs 3f
    and w9, w9, #0x07
    b 4f
3:  cmp w9, #0xfc
    b.hs 31f
    and w9, w9, #0x03
    b 4f
31: cmp w9, #0xfe
    b.hs 32f
    and w9, w9, #0x01
    b 4f
32: mov w9, #0
4:  cmp x1, #4
    mov x12, #4
    csel x1, x12, x1, gt
5:  cmp x11, x1
    b.ge 9f
    ldrb w10, [x0, x11]
    and w12, w10, #0xc0
    cmp w12, #0x80
    b.ne 9f
    and w10, w10, #0x3f
    add w9, w10, w9, lsl #6
    add x11, x11, #1
    b 5b
9:  mov w0, w9
    mov x1, x11
    ret

// end Lu64_dec(dst, u) — unsigned decimal ("%llu"), returns the end
Lu64_dec:
    sub sp, sp, #32
    add x11, sp, #32
    mov x12, #10
1:  udiv x13, x1, x12
    msub x14, x13, x12, x1
    add w14, w14, #'0'
    strb w14, [x11, #-1]!
    mov x1, x13
    cbnz x1, 1b
    add x12, sp, #32
2:  cmp x11, x12
    b.hs 3f
    ldrb w13, [x11], #1
    strb w13, [x0], #1
    b 2b
3:  add sp, sp, #32
    ret

// end Li64_dec(dst, i) — signed decimal ("%lld")
Li64_dec:
    tbz x1, #63, Lu64_dec
    mov w9, #'-'
    strb w9, [x0], #1
    neg x1, x1
    b Lu64_dec

// ===========================================================================
//  memory, errors, the JSON subtype
// ===========================================================================

// Lnomem(ctx) — sqlite3_result_error_nomem
Lnomem:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov x19, x0
    bl _arena_error                 // past MEMORY_ITEM_MAX: "string or blob too big"
    LA x20, l_jnomem
    cmp x0, #MEM_E_ITEM
    b.ne 2f
    LA x20, l_jtoobig
2:  mov x0, x19
    mov x1, x20
    bl _sql_error
    cbz x19, 1f
    ldr x9, [x19, #CTX_ERR]
    cmp x9, x20
    b.ne 1f
    mov x9, #SQ_NOMEM
    LA x10, l_jnomem
    cmp x20, x10
    b.eq 3f
    mov x9, #SQ_TOOBIG
3:  str x9, [x19, #CTX_ERRCODE]
1:  ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// Lmalformed(ctx) — sqlite3_result_error(ctx, "malformed JSON")
Lmalformed:
    LA x1, l_jmalformed
    b _sql_error

// cstr Ldup(ptr, len, ctx) — NUL-terminated arena copy with 8 zero bytes of
// padding (the C parsers read a few bytes past a NUL); 0 + error on OOM
Ldup:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    add x0, x20, #8
    bl _arena_alloc
    cbz x0, 8f
    mov x22, x0
    mov x1, x19
    mov x2, x20
    bl Lmemcpy
    add x9, x22, x20
    stp xzr, xzr, [x9]
    mov x0, x22
    JRET
8:  mov x0, x21
    bl Lnomem
    mov x0, #0
    JRET

// cstr Lpath_text(slot*, ctx) — sqlite3_value_text as a C string; 0 for NULL
// (or out of memory)
Lpath_text:
    ENTER
    mov x19, x1
    bl _sqlu_text
    cbnz x2, 8f
    mov x2, x19
    bl Ldup
    JRET
8:  mov x0, #0
    JRET

// Lbad_path(ctx, zPath) — jsonBadPathError: "bad JSON path: %Q"
Lbad_path:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x0, x1
    bl Lstrlen
    mov x21, x0
    lsl x0, x21, #1
    add x0, x0, #24
    bl _arena_alloc
    cbz x0, 8f
    mov x22, x0
    LA x1, l_jbadpath
    mov x2, #15
    bl Lmemcpy
    add x9, x22, #15
    mov w10, #C_SQ
    strb w10, [x9], #1
    mov x11, #0
1:  cmp x11, x21
    b.hs 2f
    ldrb w12, [x20, x11]
    strb w12, [x9], #1
    cmp w12, #C_SQ
    b.ne 11f
    strb w12, [x9], #1
11: add x11, x11, #1
    b 1b
2:  strb w10, [x9], #1
    strb wzr, [x9]
    mov x0, x19
    mov x1, x22
    bl _sql_error
    JRET
8:  mov x0, x19
    bl Lnomem
    JRET

// ===========================================================================
//  JsonString
// ===========================================================================

// Ljs_init(js, ctx) — jsonStringInit (leaf)
Ljs_init:
    stp xzr, xzr, [x0, #JS_BUF]
    stp xzr, xzr, [x0, #JS_ALLOC]
    mov x9, #1
    stp x1, x9, [x0, #JS_CTX]
    ret

// 0/1 Ljs_grow(js, N) — jsonStringGrow (1 = failed)
Ljs_grow:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    str x21, [sp, #32]
    mov x19, x0
    ldr x9, [x19, #JS_ERR]
    cbnz x9, 8f
    ldr x10, [x19, #JS_ALLOC]
    mov x20, x1
    cmp x1, x10
    b.hs 1f
    mov x0, x10                     // 2 alloc, kept under MEMORY_ITEM_MAX
    add x1, x10, x1
    bl _mem_grow
    mov x20, x0
    b 2f
1:  add x20, x10, x20
    add x20, x20, #10
2:  cmp x20, #100
    b.hs 3f
    mov x20, #100
3:  add x0, x20, #1
    bl _arena_alloc
    cbz x0, 7f
    mov x21, x0
    ldr x1, [x19, #JS_BUF]
    ldr x2, [x19, #JS_USED]
    cbz x1, 4f
    bl Lmemcpy
4:  str x21, [x19, #JS_BUF]
    str x20, [x19, #JS_ALLOC]
    mov x0, #0
    b 9f
7:  ldr x9, [x19, #JS_ERR]
    orr x9, x9, #JSTRING_OOM
    str x9, [x19, #JS_ERR]
    ldr x0, [x19, #JS_CTX]
    cbz x0, 71f
    bl Lnomem
71: stp xzr, xzr, [x19, #JS_BUF]
    str xzr, [x19, #JS_ALLOC]
8:  mov x0, #1
9:  ldp x19, x20, [sp, #16]
    ldr x21, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// Ljs_raw(js, ptr, n) — jsonAppendRaw
Ljs_raw:
    cbz x2, 9f
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    str x21, [sp, #32]
    mov x19, x0
    mov x20, x1
    mov x21, x2
    ldr x10, [x19, #JS_USED]
    ldr x11, [x19, #JS_ALLOC]
    add x12, x10, x21
    cmp x12, x11
    b.lo 1f
    mov x1, x21
    bl Ljs_grow
    cbnz x0, 8f
1:  ldp x9, x10, [x19]
    add x0, x9, x10
    mov x1, x20
    mov x2, x21
    bl Lmemcpy
    ldr x10, [x19, #JS_USED]
    add x10, x10, x21
    str x10, [x19, #JS_USED]
8:  ldp x19, x20, [sp, #16]
    ldr x21, [sp, #32]
    ldp x29, x30, [sp], #48
9:  ret

// Ljs_cstr(js, cstr) — append a C string
Ljs_cstr:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x0, x1, [sp, #16]
    mov x0, x1
    bl Lstrlen
    mov x2, x0
    ldp x0, x1, [sp, #16]
    ldp x29, x30, [sp], #32
    b Ljs_raw

// Ljs_char(js, c) — jsonAppendChar
Ljs_char:
    ldp x9, x10, [x0]
    ldr x11, [x0, #JS_ALLOC]
    cmp x10, x11
    b.hs 1f
    strb w1, [x9, x10]
    add x10, x10, #1
    str x10, [x0, #JS_USED]
    ret
1:  stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov x19, x0
    mov x20, x1
    mov x1, #1
    bl Ljs_grow
    cbnz x0, 2f
    ldp x9, x10, [x19]
    strb w20, [x9, x10]
    add x10, x10, #1
    str x10, [x19, #JS_USED]
2:  ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// Ljs_trim1(js) — jsonStringTrimOneChar (leaf)
Ljs_trim1:
    ldr x9, [x0, #JS_ERR]
    cbnz x9, 1f
    ldr x9, [x0, #JS_USED]
    sub x9, x9, #1
    str x9, [x0, #JS_USED]
1:  ret

// Ljs_sep(js) — jsonAppendSeparator
Ljs_sep:
    ldp x9, x10, [x0]
    cbz x10, 1f
    sub x10, x10, #1
    ldrb w11, [x9, x10]
    cmp w11, #'['
    b.eq 1f
    cmp w11, #'{'
    b.eq 1f
    mov x1, #','
    b Ljs_char
1:  ret

// Ljs_string(js, z, N) — jsonAppendString: "..." with JSON escapes; z==0
// appends nothing
Ljs_string:
    cbz x1, 9f
    ENTER
    mov x19, x0
    mov x20, x1                     // z
    mov x21, x2                     // N (remaining)
    ldr x9, [x19, #JS_USED]
    ldr x10, [x19, #JS_ALLOC]
    add x11, x9, x21
    add x11, x11, #2
    cmp x11, x10
    b.lo 1f
    add x1, x21, #2
    bl Ljs_grow
    cbnz x0, 99f
1:  ldp x9, x10, [x19]
    mov w11, #C_DQ
    strb w11, [x9, x10]
    add x10, x10, #1
    str x10, [x19, #JS_USED]
    LA x22, l_jisok
2:  mov x23, #0                     // k: run of characters needing no escape
3:  cmp x23, x21
    b.hs 4f
    ldrb w9, [x20, x23]
    ldrb w9, [x22, x9]
    cbz w9, 4f
    add x23, x23, #1
    b 3b
4:  cbz x23, 5f
    ldp x9, x10, [x19]
    add x0, x9, x10
    mov x1, x20
    mov x2, x23
    bl Lmemcpy
    ldr x10, [x19, #JS_USED]
    add x10, x10, x23
    str x10, [x19, #JS_USED]
    add x20, x20, x23
    sub x21, x21, x23
5:  cbz x21, 50f
    ldrb w24, [x20]
    cmp w24, #C_DQ
    b.eq 6f
    cmp w24, #C_BS
    b.eq 6f
    cmp w24, #C_SQ
    b.ne 7f
    ldp x9, x10, [x19]
    strb w24, [x9, x10]
    add x10, x10, #1
    str x10, [x19, #JS_USED]
    b 8f
6:  ldr x10, [x19, #JS_USED]
    ldr x11, [x19, #JS_ALLOC]
    add x12, x10, x21
    add x12, x12, #3
    cmp x12, x11
    b.ls 61f
    mov x0, x19
    add x1, x21, #3
    bl Ljs_grow
    cbnz x0, 99f
61: ldp x9, x10, [x19]
    mov w11, #C_BS
    strb w11, [x9, x10]
    add x10, x10, #1
    strb w24, [x9, x10]
    add x10, x10, #1
    str x10, [x19, #JS_USED]
    b 8f
7:  LA x9, l_jspecial
    ldrb w9, [x9, x24]
    cbz w9, 71f
    mov w24, w9
    b 6b
71: ldr x10, [x19, #JS_USED]
    ldr x11, [x19, #JS_ALLOC]
    add x12, x10, x21
    add x12, x12, #7
    cmp x12, x11
    b.ls 72f
    mov x0, x19
    add x1, x21, #7
    bl Ljs_grow
    cbnz x0, 99f
72: ldp x9, x10, [x19]
    add x9, x9, x10
    mov w11, #C_BS
    strb w11, [x9]
    mov w11, #'u'
    strb w11, [x9, #1]
    mov w11, #'0'
    strb w11, [x9, #2]
    strb w11, [x9, #3]
    LA x12, l_jhex
    lsr w11, w24, #4
    ldrb w11, [x12, x11]
    strb w11, [x9, #4]
    and w11, w24, #15
    ldrb w11, [x12, x11]
    strb w11, [x9, #5]
    add x10, x10, #6
    str x10, [x19, #JS_USED]
8:  add x20, x20, #1
    sub x21, x21, #1
    b 2b
50: ldp x9, x10, [x19]
    mov w11, #C_DQ
    strb w11, [x9, x10]
    add x10, x10, #1
    str x10, [x19, #JS_USED]
99: JRET
9:  ret

// (t,a,b) Ljs_result(js, subtype) — jsonReturnString: V_JSON with the
// JSON subtype, else V_STR
Ljs_result:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov x19, x0
    mov x20, x1
    ldr x9, [x19, #JS_ERR]
    cbnz x9, 5f
    ldp x10, x11, [x19]
    cbnz x10, 2f
    LA x10, l_jempty_arr            // nothing was ever appended: ""
    add x10, x10, #2
2:  mov x0, #V_STR
    cbz x20, 3f
    mov x0, #V_JSON
3:  mov x1, x10
    mov x2, x11
    b 9f
5:  tbz x9, #0, 6f
    ldr x0, [x19, #JS_CTX]
    bl Lnomem
    b 8f
6:  tbz x9, #1, 8f
    ldr x0, [x19, #JS_CTX]
    bl Lmalformed
8:  mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
9:  ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// Ljs_sqlvalue(js, slot*) — jsonAppendSqlValue
Ljs_sqlvalue:
    ENTER
    sub sp, sp, #JP_SIZE
    mov x19, x0
    mov x20, x1
    ldr x9, [x20]
    cmp x9, #V_FLOAT
    b.eq 2f
    cmp x9, #V_INT
    b.eq 3f
    cmp x9, #V_STR
    b.eq 4f
    cmp x9, #V_JSON
    b.eq 40f
    cmp x9, #V_BLOB
    b.eq 5f
    // NULL
    mov x0, x19
    LA x1, l_jnull
    mov x2, #4
    bl Ljs_raw
    JRET
2:  ldr x0, [x20, #8]               // "%!0.15g"
    mov x1, #15
    MOV64 x2, (3 | ('g' << 24))
    mov x3, #0
    bl _sqlu_flt_fmt
    cbz x0, 21f
    mov x2, x1
    mov x1, x0
    mov x0, x19
    bl Ljs_raw
    JRET
21: ldr x0, [x19, #JS_CTX]
    bl Lnomem
    ldr x9, [x19, #JS_ERR]
    orr x9, x9, #JSTRING_OOM
    str x9, [x19, #JS_ERR]
    JRET
3:  ldp x0, x1, [x20]
    ldr x2, [x20, #16]
    bl _sql_to_text
    mov x0, x19
    bl Ljs_raw
    JRET
40: ldp x1, x2, [x20, #8]           // JSON subtype: as is
    mov x0, x19
    bl Ljs_raw
    JRET
4:  ldp x1, x2, [x20, #8]
    cbnz x1, 42f
    LA x1, l_jnull                  // an empty string still gets its quotes
42: mov x0, x19
    bl Ljs_string
    JRET
5:  mov x0, x20
    bl Larg_might_be_binary
    cbz x0, 51f
    mov x0, sp
    bl Ljp_zero
    ldp x9, x10, [x20, #8]
    str x9, [sp, #JP_BLOB]
    str x10, [sp, #JP_NBLOB]
    mov x0, sp
    mov x1, #0
    mov x2, x19
    bl Lblob_to_text
    JRET
51: ldr x9, [x19, #JS_ERR]
    cbnz x9, 52f
    ldr x0, [x19, #JS_CTX]
    LA x1, l_jblobval
    bl _sql_error
    mov x9, #JSTRING_ERR
    str x9, [x19, #JS_ERR]
    str xzr, [x19, #JS_USED]
52: JRET

// Ljp_zero(p) — memset(p, 0, sizeof(JsonParse)) (leaf)
Ljp_zero:
    add x9, x0, #JP_SIZE
    mov x10, x0
1:  stp xzr, xzr, [x10], #16
    cmp x10, x9
    b.lo 1b
    ret

// ===========================================================================
//  JSONB blob primitives
// ===========================================================================

// (n, sz) Lpayload_size(p, i) — jsonbPayloadSize (leaf): n = header bytes
// (0 on error), sz = payload bytes
Lpayload_size:
    ldr x9, [x0, #JP_NBLOB]
    cmp x1, x9
    b.hi 90f
    ldr x10, [x0, #JP_BLOB]
    add x10, x10, x1
    ldrb w11, [x10]
    lsr w11, w11, #4
    cmp w11, #11
    b.hi 1f
    mov x12, x11
    mov x13, #1
    b 5f
1:  cmp w11, #12
    b.ne 2f
    add x14, x1, #1
    cmp x14, x9
    b.hs 90f
    ldrb w12, [x10, #1]
    mov x13, #2
    b 5f
2:  cmp w11, #13
    b.ne 3f
    add x14, x1, #2
    cmp x14, x9
    b.hs 90f
    ldrb w12, [x10, #1]
    ldrb w14, [x10, #2]
    orr w12, w14, w12, lsl #8
    mov x13, #3
    b 5f
3:  cmp w11, #14
    b.ne 4f
    add x14, x1, #4
    cmp x14, x9
    b.hs 90f
    ldrb w12, [x10, #1]
    ldrb w14, [x10, #2]
    orr w12, w14, w12, lsl #8
    ldrb w14, [x10, #3]
    orr w12, w14, w12, lsl #8
    ldrb w14, [x10, #4]
    orr w12, w14, w12, lsl #8
    mov x13, #5
    b 5f
4:  add x14, x1, #8
    cmp x14, x9
    b.hs 90f
    ldrb w14, [x10, #1]
    cbnz w14, 90f
    ldrb w14, [x10, #2]
    cbnz w14, 90f
    ldrb w14, [x10, #3]
    cbnz w14, 90f
    ldrb w14, [x10, #4]
    cbnz w14, 90f
    ldrb w12, [x10, #5]
    ldrb w14, [x10, #6]
    orr w12, w14, w12, lsl #8
    ldrb w14, [x10, #7]
    orr w12, w14, w12, lsl #8
    ldrb w14, [x10, #8]
    orr w12, w14, w12, lsl #8
    mov x13, #9
5:  add x14, x1, x12
    add x14, x14, x13
    cmp x14, x9
    b.ls 6f
    ldr x15, [x0, #JP_DELTA]
    sub x15, x9, x15
    and x15, x15, #0xffffffff
    cmp x14, x15
    b.hi 90f
6:  mov x0, x13
    mov x1, x12
    ret
90: mov x0, #0
    mov x1, #0
    ret

// len Lhdr(dst, eType, sz) — write a node header (leaf, uses x9-x10)
Lhdr:
    cmp x2, #11
    b.hi 1f
    orr w9, w1, w2, lsl #4
    strb w9, [x0]
    mov x0, #1
    ret
1:  cmp x2, #0xff
    b.hi 2f
    orr w9, w1, #0xc0
    strb w9, [x0]
    strb w2, [x0, #1]
    mov x0, #2
    ret
2:  mov x9, #0xffff
    cmp x2, x9
    b.hi 3f
    mov w10, #0xd0
    orr w9, w1, w10
    strb w9, [x0]
    lsr w9, w2, #8
    strb w9, [x0, #1]
    strb w2, [x0, #2]
    mov x0, #3
    ret
3:  orr w9, w1, #0xe0
    strb w9, [x0]
    lsr w9, w2, #24
    strb w9, [x0, #1]
    lsr w9, w2, #16
    strb w9, [x0, #2]
    lsr w9, w2, #8
    strb w9, [x0, #3]
    strb w2, [x0, #4]
    mov x0, #5
    ret

// 0/1 Lblob_expand(p, N) — jsonBlobExpand (1 = out of memory)
Lblob_expand:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x9, [x19, #JP_NALLOC]
    mov x21, #100
    cbz x9, 1f
    mov x0, x9
    mov x1, x20
    bl _mem_grow
    mov x21, x0
1:  cmp x21, x20
    b.hs 2f
    add x21, x20, #100
2:  add x0, x21, #16
    bl _arena_alloc
    cbz x0, 8f
    mov x22, x0
    ldr x1, [x19, #JP_BLOB]
    ldr x2, [x19, #JP_NALLOC]
    cbnz x2, 3f
    ldr x2, [x19, #JP_NBLOB]
3:  cbz x1, 4f
    bl Lmemcpy
4:  str x22, [x19, #JP_BLOB]
    str x21, [x19, #JP_NALLOC]
    mov x0, #0
    JRET
8:  mov x9, #1
    str x9, [x19, #JP_OOM]
    mov x0, #1
    JRET

// 1/0 Lblob_make_editable(p, nExtra) — jsonBlobMakeEditable
Lblob_make_editable:
    ENTER
    mov x19, x0
    ldr x9, [x19, #JP_OOM]
    cbnz x9, 8f
    ldr x9, [x19, #JP_NALLOC]
    cbnz x9, 7f
    ldr x20, [x19, #JP_BLOB]
    ldr x21, [x19, #JP_NBLOB]
    str xzr, [x19, #JP_BLOB]
    add x1, x21, x1
    bl Lblob_expand
    cbnz x0, 8f
    ldr x0, [x19, #JP_BLOB]
    mov x1, x20
    mov x2, x21
    bl Lmemcpy
7:  mov x0, #1
    JRET
8:  mov x0, #0
    JRET

// Lblob_append_byte(p, c) — jsonBlobAppendOneByte
Lblob_append_byte:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x9, [x19, #JP_NBLOB]
    ldr x10, [x19, #JP_NALLOC]
    cmp x9, x10
    b.lo 1f
    add x1, x9, #1
    bl Lblob_expand
    ldr x9, [x19, #JP_OOM]
    cbnz x9, 9f
1:  ldr x9, [x19, #JP_NBLOB]
    ldr x10, [x19, #JP_BLOB]
    strb w20, [x10, x9]
    add x9, x9, #1
    str x9, [x19, #JP_NBLOB]
9:  JRET

// Lblob_append_node(p, eType, sz, payload|0) — jsonBlobAppendNode
Lblob_append_node:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    ldr x9, [x19, #JP_NBLOB]
    ldr x10, [x19, #JP_NALLOC]
    add x11, x9, x21
    add x11, x11, #9
    cmp x11, x10
    b.ls 1f
    mov x1, x11
    bl Lblob_expand
    cbnz x0, 9f
1:  ldr x9, [x19, #JP_NBLOB]
    ldr x10, [x19, #JP_BLOB]
    add x0, x10, x9
    mov x1, x20
    mov x2, x21
    bl Lhdr
    ldr x9, [x19, #JP_NBLOB]
    add x9, x9, x0
    str x9, [x19, #JP_NBLOB]
    cbz x22, 9f
    ldr x10, [x19, #JP_BLOB]
    add x0, x10, x9
    add x9, x9, x21
    str x9, [x19, #JP_NBLOB]
    mov x1, x22
    mov x2, x21
    bl Lmemcpy
9:  JRET

// delta Lblob_chsize(p, i, szPayload) — jsonBlobChangePayloadSize
Lblob_chsize:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    ldr x9, [x19, #JP_OOM]
    cbnz x9, 90f
    ldr x9, [x19, #JP_BLOB]
    ldrb w10, [x9, x20]
    lsr w10, w10, #4
    mov x22, #0                     // nExtra
    cmp w10, #11
    b.ls 1f
    mov x22, #1
    cmp w10, #12
    b.eq 1f
    mov x22, #2
    cmp w10, #13
    b.eq 1f
    mov x22, #4
1:  mov x23, #0                     // nNeeded
    cmp x21, #11
    b.ls 2f
    mov x23, #1
    cmp x21, #0xff
    b.ls 2f
    mov x23, #2
    mov x9, #0xffff
    cmp x21, x9
    b.ls 2f
    mov x23, #4
2:  subs x24, x23, x22              // delta
    b.eq 5f
    ldr x25, [x19, #JP_NBLOB]
    add x26, x25, x24               // newSize
    tbnz x24, #63, 3f
    ldr x9, [x19, #JP_NALLOC]
    cmp x26, x9
    b.ls 21f
    mov x0, x19
    mov x1, x26
    bl Lblob_expand
    cbnz x0, 90f
21: ldr x9, [x19, #JP_BLOB]
    add x9, x9, x20
    add x1, x9, #1
    add x0, x1, x24
    sub x2, x25, x20
    sub x2, x2, #1
    bl Lmemmove
    b 4f
3:  ldr x9, [x19, #JP_BLOB]
    add x9, x9, x20
    add x0, x9, #1
    sub x1, x0, x24
    sub x2, x25, x20
    sub x2, x2, #1
    add x2, x2, x24
    bl Lmemmove
4:  str x26, [x19, #JP_NBLOB]
5:  ldr x9, [x19, #JP_BLOB]
    add x0, x9, x20
    ldrb w1, [x0]
    and w1, w1, #0x0f
    mov x2, x21
    bl Lhdr
    mov x0, x24
    JRET
90: mov x0, #0
    JRET

// Ljp_reset(p) — jsonParseReset (the blob only)
Ljp_reset:
    ldr x9, [x0, #JP_NALLOC]
    cbz x9, 1f
    str xzr, [x0, #JP_BLOB]
    str xzr, [x0, #JP_NBLOB]
    str xzr, [x0, #JP_NALLOC]
1:  ret

// u32 Lvalidity_check(p, i, iEnd, depth) — jsonbValidityCheck: 0, or the
// 1-based offset of the first problem
Lvalidity_check:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    cmp x22, #JSON_MAX_DEPTH
    b.hi Lvc_i1
    mov x0, x19
    mov x1, x20
    bl Lpayload_size
    mov x23, x0                     // n
    mov x24, x1                     // sz
    cbz x23, Lvc_i1
    add x9, x20, x23
    add x9, x9, x24
    cmp x9, x21
    b.ne Lvc_i1
    ldr x25, [x19, #JP_BLOB]        // z
    ldrb w26, [x25, x20]
    and w26, w26, #0x0f             // x
    cmp w26, #JSONB_FALSE
    b.hi 10f
    add x9, x23, x24
    cmp x9, #1
    b.ne Lvc_i1
    b Lvc_ok
10: cmp w26, #JSONB_INT
    b.ne 20f
    cbz x24, Lvc_i1
    add x27, x20, x23               // j
    ldrb w9, [x25, x27]
    cmp w9, #'-'
    b.ne 11f
    add x27, x27, #1
    cmp x24, #2
    b.lo Lvc_i1
11: add x28, x20, x23
    add x28, x28, x24               // k
12: cmp x27, x28
    b.hs Lvc_ok
    ldrb w9, [x25, x27]
    ISDIGIT w9, w10
    b.hi Lvc_j1
    add x27, x27, #1
    b 12b
20: cmp w26, #JSONB_INT5
    b.ne 30f
    cmp x24, #3
    b.lo Lvc_i1
    add x27, x20, x23
    ldrb w9, [x25, x27]
    cmp w9, #'-'
    b.ne 21f
    cmp x24, #4
    b.lo Lvc_i1
    add x27, x27, #1
21: ldrb w9, [x25, x27]
    cmp w9, #'0'
    b.ne Lvc_i1
    add x9, x27, #1
    ldrb w9, [x25, x9]
    cmp w9, #'x'
    b.eq 22f
    cmp w9, #'X'
    b.eq 22f
    add x0, x27, #2
    JRET
22: add x27, x27, #2
    add x28, x20, x23
    add x28, x28, x24
23: cmp x27, x28
    b.hs Lvc_ok
    ldrb w9, [x25, x27]
    CTYPE w10, x9
    tbz w10, #3, Lvc_j1
    add x27, x27, #1
    b 23b
30: cmp w26, #JSONB_FLOAT5
    b.hi 40f
    // FLOAT / FLOAT5; x21 reused as "seen" (iEnd no longer needed)
    mov x21, #0
    cmp x24, #2
    b.lo Lvc_i1
    add x27, x20, x23               // j
    add x28, x27, x24               // k
    ldrb w9, [x25, x27]
    cmp w9, #'-'
    b.ne 31f
    add x27, x27, #1
    cmp x24, #3
    b.lo Lvc_i1
31: ldrb w9, [x25, x27]
    cmp w9, #'.'
    b.ne 32f
    cmp w26, #JSONB_FLOAT
    b.eq Lvc_j1
    add x10, x27, #1
    ldrb w10, [x25, x10]
    ISDIGIT w10, w11
    b.hi Lvc_j1
    add x27, x27, #2
    mov x21, #1
    b 34f
32: cmp w9, #'0'
    b.ne 34f
    cmp w26, #JSONB_FLOAT
    b.ne 34f
    add x10, x27, #3
    cmp x10, x28
    b.hi Lvc_j1
    add x10, x27, #1
    ldrb w10, [x25, x10]
    cmp w10, #'.'
    b.eq 33f
    cmp w10, #'e'
    b.eq 33f
    cmp w10, #'E'
    b.ne Lvc_j1
33: add x27, x27, #1
34: cmp x27, x28
    b.hs 39f
    ldrb w9, [x25, x27]
    ISDIGIT w9, w10
    b.ls 38f
    cmp w9, #'.'
    b.ne 35f
    cbnz x21, Lvc_j1
    cmp w26, #JSONB_FLOAT
    b.ne 341f
    sub x10, x28, #1
    cmp x27, x10
    b.eq Lvc_j1
    add x10, x27, #1
    ldrb w10, [x25, x10]
    ISDIGIT w10, w11
    b.hi Lvc_j1
341: mov x21, #1
    b 38f
35: cmp w9, #'e'
    b.eq 36f
    cmp w9, #'E'
    b.ne Lvc_j1
36: cmp x21, #2
    b.eq Lvc_j1
    sub x10, x28, #1
    cmp x27, x10
    b.eq Lvc_j1
    add x11, x27, #1
    ldrb w11, [x25, x11]
    cmp w11, #'+'
    b.eq 37f
    cmp w11, #'-'
    b.ne 371f
37: add x27, x27, #1
    cmp x27, x10
    b.eq Lvc_j1
371: mov x21, #2
38: add x27, x27, #1
    b 34b
39: cbz x21, Lvc_i1
    b Lvc_ok
40: cmp w26, #JSONB_TEXT
    b.ne 50f
    add x27, x20, x23
    add x28, x27, x24
    LA x14, l_jisok
41: cmp x27, x28
    b.hs Lvc_ok
    ldrb w9, [x25, x27]
    ldrb w10, [x14, x9]
    cbnz w10, 42f
    cmp w9, #C_SQ
    b.ne Lvc_j1
42: add x27, x27, #1
    b 41b
50: cmp w26, #JSONB_TEXT5
    b.hi 60f
    // TEXTJ / TEXT5
    add x27, x20, x23
    add x28, x27, x24
51: cmp x27, x28
    b.hs Lvc_ok
    ldrb w9, [x25, x27]
    LA x14, l_jisok
    ldrb w10, [x14, x9]
    cbnz w10, 59f
    cmp w9, #C_SQ
    b.eq 59f
    cmp w9, #C_DQ
    b.ne 52f
    cmp w26, #JSONB_TEXTJ
    b.eq Lvc_j1
    b 59f
52: cmp w9, #C_BS
    b.ne Lvc_j1
    add x10, x27, #1
    cmp x10, x28
    b.hs Lvc_j1
    ldrb w11, [x25, x10]
    // strchr("\"\\/bfnrt", c) — also true for c == 0 (the terminator)
    cbz w11, 53f
    LA x12, l_jesc_set
54: ldrb w13, [x12], #1
    cbz w13, 55f
    cmp w13, w11
    b.ne 54b
53: add x27, x27, #1
    b 59f
55: cmp w11, #'u'
    b.ne 56f
    add x10, x27, #5
    cmp x10, x28
    b.hs Lvc_j1
    add x0, x25, x27
    add x0, x0, #2
    bl Lis4hex
    cbz x0, Lvc_j1
    add x27, x27, #1
    b 59f
56: cmp w26, #JSONB_TEXT5
    b.ne Lvc_j1
    add x0, x25, x27
    sub x1, x28, x27
    bl Lunescape_one
    MOV64 x9, JSON_INVALID_CHAR
    cmp x1, x9
    b.eq Lvc_j1
    add x27, x27, x0
    sub x27, x27, #1
59: add x27, x27, #1
    b 51b
60: cmp w26, #JSONB_TEXTRAW
    b.eq Lvc_ok
    cmp w26, #JSONB_OBJECT
    b.hi Lvc_i1
    // ARRAY / OBJECT: x21 = cnt
    mov x21, #0
    add x27, x20, x23
    add x28, x27, x24
61: cmp x27, x28
    b.hs 69f
    mov x0, x19
    mov x1, x27
    bl Lpayload_size
    cbz x0, Lvc_j1
    add x24, x27, x0
    add x24, x24, x1                // end of the child
    cmp x24, x28
    b.hi Lvc_j1
    cmp w26, #JSONB_OBJECT
    b.ne 62f
    tbnz x21, #0, 62f
    ldrb w9, [x25, x27]
    and w9, w9, #0x0f
    cmp w9, #JSONB_TEXT
    b.lo Lvc_j1
    cmp w9, #JSONB_TEXTRAW
    b.hi Lvc_j1
62: mov x0, x19
    mov x1, x27
    mov x2, x24
    add x3, x22, #1
    bl Lvalidity_check
    cbnz x0, Lvc_ret
    add x21, x21, #1
    mov x27, x24
    b 61b
69: cmp w26, #JSONB_OBJECT
    b.ne Lvc_ok
    tbnz x21, #0, Lvc_j1
Lvc_ok:
    mov x0, #0
Lvc_ret:
    JRET
Lvc_i1:
    add x0, x20, #1
    JRET
Lvc_j1:
    add x0, x27, #1
    JRET

// ===========================================================================
//  text → JSONB
// ===========================================================================

// n Lws5(z) — json5Whitespace (leaf)
Lws5:
    mov x9, #0
Lws5_loop:
    ldrb w10, [x0, x9]
    cmp w10, #0x09
    b.lo Lws5_done
    cmp w10, #0x0d
    b.ls Lws5_1
    cmp w10, #0x20
    b.eq Lws5_1
    cmp w10, #'/'
    b.eq Lws5_slash
    cmp w10, #0xc2
    b.eq Lws5_c2
    cmp w10, #0xe1
    b.eq Lws5_e1
    cmp w10, #0xe2
    b.eq Lws5_e2
    cmp w10, #0xe3
    b.eq Lws5_e3
    cmp w10, #0xef
    b.eq Lws5_ef
Lws5_done:
    mov x0, x9
    ret
Lws5_1:
    add x9, x9, #1
    b Lws5_loop
Lws5_slash:
    add x11, x9, #1
    ldrb w12, [x0, x11]
    cmp w12, #'*'
    b.ne 5f
    add x11, x9, #2
    ldrb w13, [x0, x11]
    cbz w13, 5f
    add x11, x9, #3                 // block comment: j
1:  ldrb w13, [x0, x11]
    cmp w13, #'/'
    b.ne 2f
    sub x14, x11, #1
    ldrb w14, [x0, x14]
    cmp w14, #'*'
    b.eq 3f
2:  cbz w13, Lws5_done
    add x11, x11, #1
    b 1b
3:  add x9, x11, #1
    b Lws5_loop
5:  cmp w12, #'/'
    b.ne Lws5_done
    add x11, x9, #2                 // line comment
6:  ldrb w13, [x0, x11]
    cbz w13, 8f
    cmp w13, #0x0a
    b.eq 8f
    cmp w13, #0x0d
    b.eq 8f
    cmp w13, #0xe2
    b.ne 7f
    add x14, x11, #1
    ldrb w14, [x0, x14]
    cmp w14, #0x80
    b.ne 7f
    add x14, x11, #2
    ldrb w14, [x0, x14]
    cmp w14, #0xa8
    b.eq 61f
    cmp w14, #0xa9
    b.ne 7f
61: add x11, x11, #2
    b 8f
7:  add x11, x11, #1
    b 6b
8:  mov x9, x11
    ldrb w13, [x0, x9]
    cbz w13, Lws5_loop
    add x9, x9, #1
    b Lws5_loop
Lws5_c2:
    add x11, x9, #1
    ldrb w12, [x0, x11]
    cmp w12, #0xa0
    b.ne Lws5_done
    add x9, x9, #2
    b Lws5_loop
Lws5_e1:
    add x11, x9, #1
    ldrb w12, [x0, x11]
    cmp w12, #0x9a
    b.ne Lws5_done
    add x11, x9, #2
    ldrb w12, [x0, x11]
    cmp w12, #0x80
    b.ne Lws5_done
    add x9, x9, #3
    b Lws5_loop
Lws5_e2:
    add x11, x9, #1
    ldrb w12, [x0, x11]
    add x11, x9, #2
    ldrb w13, [x0, x11]
    cmp w12, #0x80
    b.ne 2f
    cmp w13, #0x80
    b.lo Lws5_done
    cmp w13, #0x8a
    b.ls 1f
    cmp w13, #0xa8
    b.eq 1f
    cmp w13, #0xa9
    b.eq 1f
    cmp w13, #0xaf
    b.ne Lws5_done
1:  add x9, x9, #3
    b Lws5_loop
2:  cmp w12, #0x81
    b.ne Lws5_done
    cmp w13, #0x9f
    b.ne Lws5_done
    add x9, x9, #3
    b Lws5_loop
Lws5_e3:
    add x11, x9, #1
    ldrb w12, [x0, x11]
    cmp w12, #0x80
    b.ne Lws5_done
    add x11, x9, #2
    ldrb w12, [x0, x11]
    cmp w12, #0x80
    b.ne Lws5_done
    add x9, x9, #3
    b Lws5_loop
Lws5_ef:
    add x11, x9, #1
    ldrb w12, [x0, x11]
    cmp w12, #0xbb
    b.ne Lws5_done
    add x11, x9, #2
    ldrb w12, [x0, x11]
    cmp w12, #0xbf
    b.ne Lws5_done
    add x9, x9, #3
    b Lws5_loop

// Lnonstd(p) — pParse->hasNonstd = 1 (leaf)
.macro NONSTD
    mov x9, #1
    str x9, [x19, #JP_NONSTD]
.endm

// int Ltext_to_blob(p, i) — jsonTranslateTextToBlob: the index past the
// element, 0 at end of input, -1 error, -2 '}', -3 ']', -4 ',', -5 ':'
// (iErr = the index of the seen character / the error)
Ltext_to_blob:
    ENTER
    mov x19, x0
    mov x21, x1                     // i
    ldr x20, [x19, #JP_JSON]        // z
Ltb_restart:
    ldrb w9, [x20, x21]
    cmp w9, #'{'
    b.eq Ltb_obj
    cmp w9, #'['
    b.eq Ltb_arr
    cmp w9, #C_SQ
    b.eq Ltb_sq
    cmp w9, #C_DQ
    b.eq Ltb_dq
    cmp w9, #'t'
    b.eq Ltb_true
    cmp w9, #'f'
    b.eq Ltb_false
    cmp w9, #'+'
    b.eq Ltb_plus
    cmp w9, #'.'
    b.eq Ltb_dot
    cmp w9, #'-'
    b.eq Ltb_num
    ISDIGIT w9, w10
    b.ls Ltb_num
    cmp w9, #'}'
    b.eq Ltb_rbrace
    cmp w9, #']'
    b.eq Ltb_rbrack
    cmp w9, #','
    b.eq Ltb_comma
    cmp w9, #':'
    b.eq Ltb_colon
    cbz w9, Ltb_eof
    JISSPACE w9
    b.eq Ltb_sp
    cmp w9, #0x0b
    b.eq Ltb_ws5
    cmp w9, #0x0c
    b.eq Ltb_ws5
    cmp w9, #'/'
    b.eq Ltb_ws5
    cmp w9, #0xc2
    b.eq Ltb_ws5
    cmp w9, #0xe1
    b.eq Ltb_ws5
    cmp w9, #0xe2
    b.eq Ltb_ws5
    cmp w9, #0xe3
    b.eq Ltb_ws5
    cmp w9, #0xef
    b.eq Ltb_ws5
    cmp w9, #'n'
    b.eq Ltb_null
    b Ltb_default

Ltb_m1:
    mov x0, #-1
    JRET
Ltb_err_i:
    str x21, [x19, #JP_IERR]
    mov x0, #-1
    JRET
Ltb_err_j:
    str x22, [x19, #JP_IERR]
    mov x0, #-1
    JRET
Ltb_rbrace:
    str x21, [x19, #JP_IERR]
    mov x0, #-2
    JRET
Ltb_rbrack:
    str x21, [x19, #JP_IERR]
    mov x0, #-3
    JRET
Ltb_comma:
    str x21, [x19, #JP_IERR]
    mov x0, #-4
    JRET
Ltb_colon:
    str x21, [x19, #JP_IERR]
    mov x0, #-5
    JRET
Ltb_eof:
    mov x0, #0
    JRET
Ltb_sp:
    add x0, x20, x21
    add x0, x0, #1
    bl Lspn
    add x21, x21, x0
    add x21, x21, #1
    b Ltb_restart
Ltb_ws5:
    add x0, x20, x21
    bl Lws5
    cbz x0, Ltb_err_i
    add x21, x21, x0
    NONSTD
    b Ltb_restart

// ---- object -----------------------------------------------------------------
Ltb_obj:
    ldr x23, [x19, #JP_NBLOB]       // iThis
    mov x0, x19
    mov x1, #JSONB_OBJECT
    ldr x2, [x19, #JP_NJSON]
    sub x2, x2, x21
    mov x3, #0
    bl Lblob_append_node
    ldr x9, [x19, #JP_DEPTH]
    add x9, x9, #1
    str x9, [x19, #JP_DEPTH]
    cmp x9, #JSON_MAX_DEPTH
    b.hi Ltb_err_i
    ldr x24, [x19, #JP_NBLOB]       // iStart
    add x22, x21, #1                // j
Ltb_o_loop:
    ldr x27, [x19, #JP_NBLOB]       // iBlob
    mov x0, x19
    mov x1, x22
    bl Ltext_to_blob
    mov x25, x0
    cmp x25, #0
    b.gt Ltb_o_label
    cmn x25, #2
    b.ne 1f
    ldr x22, [x19, #JP_IERR]
    ldr x9, [x19, #JP_NBLOB]
    cmp x9, x24
    b.eq Ltb_o_done
    NONSTD
    b Ltb_o_done
1:  add x0, x20, x22
    bl Lws5
    add x22, x22, x0
    mov x26, #JSONB_TEXT            // op
    ldrb w9, [x20, x22]
    CTYPE w10, x9
    mov w11, #0x42                  // sqlite3JsonId1
    tst w10, w11
    b.ne 2f
    cmp w9, #C_BS
    b.ne 4f
    add x0, x20, x22
    add x0, x0, #1
    bl Lis4hexB
    cbz x0, 4f
    mov x26, #JSONB_TEXTJ
2:  add x28, x22, #1                // k
3:  ldrb w9, [x20, x28]
    CTYPE w10, x9
    mov w11, #0x46                  // sqlite3JsonId2
    tst w10, w11
    b.eq 31f
    add x0, x20, x28
    bl Lws5
    cbnz x0, 31f
    add x28, x28, #1
    b 3b
31: ldrb w9, [x20, x28]
    cmp w9, #C_BS
    b.ne 32f
    add x0, x20, x28
    add x0, x0, #1
    bl Lis4hexB
    cbz x0, 32f
    mov x26, #JSONB_TEXTJ
    add x28, x28, #1
    b 3b
32: mov x0, x19
    mov x1, x26
    sub x2, x28, x22
    add x3, x20, x22
    bl Lblob_append_node
    NONSTD
    mov x25, x28
    b Ltb_o_label
4:  cmn x25, #1
    b.eq Ltb_m1
    b Ltb_err_j
Ltb_o_label:
    ldr x9, [x19, #JP_OOM]
    cbnz x9, Ltb_m1
    ldr x9, [x19, #JP_BLOB]
    ldrb w9, [x9, x27]
    and w9, w9, #0x0f
    cmp w9, #JSONB_TEXT
    b.lo Ltb_err_j
    cmp w9, #JSONB_TEXTRAW
    b.hi Ltb_err_j
    mov x22, x25
    ldrb w9, [x20, x22]
    cmp w9, #':'
    b.ne 1f
    add x22, x22, #1
    b Ltb_o_value
1:  JISSPACE w9
    b.ne 3f
2:  add x22, x22, #1
    ldrb w9, [x20, x22]
    JISSPACE w9
    b.eq 2b
    cmp w9, #':'
    b.ne 3f
    add x22, x22, #1
    b Ltb_o_value
3:  mov x0, x19
    mov x1, x22
    bl Ltext_to_blob
    cmn x0, #5
    b.eq 4f
    cmn x0, #1
    b.eq Ltb_m1
    b Ltb_err_j
4:  ldr x22, [x19, #JP_IERR]
    add x22, x22, #1
Ltb_o_value:
    mov x0, x19
    mov x1, x22
    bl Ltext_to_blob
    cmp x0, #0
    b.gt 1f
    cmn x0, #1
    b.eq Ltb_m1
    b Ltb_err_j
1:  mov x22, x0
    ldrb w9, [x20, x22]
    cmp w9, #','
    b.eq Ltb_o_cont
    cmp w9, #'}'
    b.eq Ltb_o_done
    JISSPACE w9
    b.ne 2f
    add x0, x20, x22
    add x0, x0, #1
    bl Lspn
    add x22, x22, x0
    add x22, x22, #1
    ldrb w9, [x20, x22]
    cmp w9, #','
    b.eq Ltb_o_cont
    cmp w9, #'}'
    b.eq Ltb_o_done
2:  mov x0, x19
    mov x1, x22
    bl Ltext_to_blob
    cmn x0, #4
    b.ne 3f
    ldr x22, [x19, #JP_IERR]
    b Ltb_o_cont
3:  cmn x0, #2
    b.ne Ltb_err_j
    ldr x22, [x19, #JP_IERR]
    b Ltb_o_done
Ltb_o_cont:
    add x22, x22, #1
    b Ltb_o_loop
Ltb_o_done:
Ltb_c_done:
    mov x0, x19
    mov x1, x23
    ldr x2, [x19, #JP_NBLOB]
    sub x2, x2, x24
    bl Lblob_chsize
    ldr x9, [x19, #JP_DEPTH]
    sub x9, x9, #1
    str x9, [x19, #JP_DEPTH]
    add x0, x22, #1
    JRET

// ---- array ------------------------------------------------------------------
Ltb_arr:
    ldr x23, [x19, #JP_NBLOB]
    mov x0, x19
    mov x1, #JSONB_ARRAY
    ldr x2, [x19, #JP_NJSON]
    sub x2, x2, x21
    mov x3, #0
    bl Lblob_append_node
    ldr x24, [x19, #JP_NBLOB]
    ldr x9, [x19, #JP_OOM]
    cbnz x9, Ltb_m1
    ldr x9, [x19, #JP_DEPTH]
    add x9, x9, #1
    str x9, [x19, #JP_DEPTH]
    cmp x9, #JSON_MAX_DEPTH
    b.hi Ltb_err_i
    add x22, x21, #1
Ltb_a_loop:
    mov x0, x19
    mov x1, x22
    bl Ltext_to_blob
    cmp x0, #0
    b.gt 2f
    cmn x0, #3
    b.ne 1f
    ldr x22, [x19, #JP_IERR]
    ldr x9, [x19, #JP_NBLOB]
    cmp x9, x24
    b.eq Ltb_c_done
    NONSTD
    b Ltb_c_done
1:  cmn x0, #1
    b.eq Ltb_m1
    b Ltb_err_j
2:  mov x22, x0
    ldrb w9, [x20, x22]
    cmp w9, #','
    b.eq Ltb_a_cont
    cmp w9, #']'
    b.eq Ltb_c_done
    JISSPACE w9
    b.ne 3f
    add x0, x20, x22
    add x0, x0, #1
    bl Lspn
    add x22, x22, x0
    add x22, x22, #1
    ldrb w9, [x20, x22]
    cmp w9, #','
    b.eq Ltb_a_cont
    cmp w9, #']'
    b.eq Ltb_c_done
3:  mov x0, x19
    mov x1, x22
    bl Ltext_to_blob
    cmn x0, #4
    b.ne 4f
    ldr x22, [x19, #JP_IERR]
    b Ltb_a_cont
4:  cmn x0, #3
    b.ne Ltb_err_j
    ldr x22, [x19, #JP_IERR]
    b Ltb_c_done
Ltb_a_cont:
    add x22, x22, #1
    b Ltb_a_loop

// ---- strings ----------------------------------------------------------------
Ltb_sq:
    NONSTD
Ltb_dq:
    mov x26, #JSONB_TEXT            // opcode
    ldrb w28, [x20, x21]            // cDelim
    add x22, x21, #1
    LA x27, l_jisok
1:  ldrb w9, [x20, x22]
    ldrb w10, [x27, x9]
    cbz w10, 2f
    add x22, x22, #1
    b 1b
2:  cmp w9, w28
    b.eq 9f
    cmp w9, #C_BS
    b.ne 6f
    add x22, x22, #1
    ldrb w9, [x20, x22]
    cmp w9, #C_DQ
    b.eq 3f
    cmp w9, #C_BS
    b.eq 3f
    cmp w9, #'/'
    b.eq 3f
    cmp w9, #'b'
    b.eq 3f
    cmp w9, #'f'
    b.eq 3f
    cmp w9, #'n'
    b.eq 3f
    cmp w9, #'r'
    b.eq 3f
    cmp w9, #'t'
    b.eq 3f
    cmp w9, #'u'
    b.ne 4f
    add x0, x20, x22
    add x0, x0, #1
    bl Lis4hex
    cbz x0, 41f
3:  cmp x26, #JSONB_TEXT
    b.ne 8f
    mov x26, #JSONB_TEXTJ
    b 8f
41: ldrb w9, [x20, x22]
4:  cmp w9, #C_SQ
    b.eq 5f
    cmp w9, #'0'
    b.eq 5f
    cmp w9, #'v'
    b.eq 5f
    cmp w9, #0x0a
    b.eq 5f
    cmp w9, #0xe2
    b.ne 42f
    add x10, x22, #1
    ldrb w10, [x20, x10]
    cmp w10, #0x80
    b.ne Ltb_err_j
    add x10, x22, #2
    ldrb w10, [x20, x10]
    cmp w10, #0xa8
    b.eq 5f
    cmp w10, #0xa9
    b.eq 5f
    b Ltb_err_j
42: cmp w9, #'x'
    b.ne 43f
    add x0, x20, x22
    add x0, x0, #1
    bl Lis2hex
    cbnz x0, 5f
    b Ltb_err_j
43: cmp w9, #0x0d
    b.ne Ltb_err_j
    add x10, x22, #1
    ldrb w10, [x20, x10]
    cmp w10, #0x0a
    b.ne 5f
    add x22, x22, #1
5:  mov x26, #JSONB_TEXT5
    NONSTD
    b 8f
6:  cmp w9, #0x1f
    b.ls Ltb_err_j
    cmp w9, #C_DQ
    b.ne 8f
    mov x26, #JSONB_TEXT5
8:  add x22, x22, #1
    b 1b
9:  mov x0, x19
    mov x1, x26
    sub x2, x22, x21
    sub x2, x2, #1
    add x3, x20, x21
    add x3, x3, #1
    bl Lblob_append_node
    add x0, x22, #1
    JRET

// ---- literals ---------------------------------------------------------------
Ltb_true:
    add x0, x20, x21
    LA x1, l_jtrue
    mov x2, #4
    bl Lstrneq
    cbz x0, Ltb_err_i
    add x9, x21, #4
    ldrb w9, [x20, x9]
    CTYPE w10, x9
    tst w10, #6
    b.ne Ltb_err_i
    mov x0, x19
    mov x1, #JSONB_TRUE
    bl Lblob_append_byte
    add x0, x21, #4
    JRET
Ltb_false:
    add x0, x20, x21
    LA x1, l_jfalse
    mov x2, #5
    bl Lstrneq
    cbz x0, Ltb_err_i
    add x9, x21, #5
    ldrb w9, [x20, x9]
    CTYPE w10, x9
    tst w10, #6
    b.ne Ltb_err_i
    mov x0, x19
    mov x1, #JSONB_FALSE
    bl Lblob_append_byte
    add x0, x21, #5
    JRET
Ltb_null:
    add x0, x20, x21
    LA x1, l_jnull
    mov x2, #4
    bl Lstrneq
    cbz x0, Ltb_default
    add x9, x21, #4
    ldrb w9, [x20, x9]
    CTYPE w10, x9
    tst w10, #6
    b.ne Ltb_default
    mov x0, x19
    mov x1, #JSONB_NULL
    bl Lblob_append_byte
    add x0, x21, #4
    JRET

// NaN / Inf spellings (aNanInfName[]): x22 = length, x23 = 1 FLOAT / 0 NULL
.macro TB_NAME lit, n, isfloat, next
    add x0, x20, x21
    LA x1, \lit
    mov x2, #\n
    bl Lstrnieq
    cbz x0, \next
    add x9, x21, #\n
    ldrb w9, [x20, x9]
    CTYPE w10, x9
    tst w10, #6
    b.ne \next
    mov x22, #\n
    mov x23, #\isfloat
    b Ltb_name_hit
.endm
Ltb_default:
    ldrb w9, [x20, x21]
    orr w9, w9, #0x20
    cmp w9, #'i'
    b.eq Ltb_d_i
    cmp w9, #'n'
    b.eq Ltb_d_n
    cmp w9, #'q'
    b.eq Ltb_d_q
    cmp w9, #'s'
    b.eq Ltb_d_s
    b Ltb_err_i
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
    mov x0, x19
    cbz x23, 1f
    mov x1, #JSONB_FLOAT
    mov x2, #5
    LA x3, l_j9e999
    bl Lblob_append_node
    b 2f
1:  mov x1, #JSONB_NULL
    bl Lblob_append_byte
2:  NONSTD
    add x0, x21, x22
    JRET

// ---- numbers: x26 = t (bit 0 JSON5, bit 1 FLOAT), x27 = seenE --------------
Ltb_plus:
    NONSTD
    mov x26, #0
    b Ltb_pn
Ltb_dot:
    add x9, x21, #1
    ldrb w9, [x20, x9]
    ISDIGIT w9, w10
    b.hi Ltb_err_i
    NONSTD
    mov x26, #3
    mov x27, #0
    b Ltb_pn2
Ltb_num:
    mov x26, #0
Ltb_pn:
    mov x27, #0
    ldrb w9, [x20, x21]
    cmp w9, #'0'
    b.hi Ltb_pn2
    b.ne Ltb_pn_sign
    // '0'
    add x10, x21, #1
    ldrb w10, [x20, x10]
    cmp w10, #'x'
    b.eq 1f
    cmp w10, #'X'
    b.ne 2f
1:  add x11, x21, #2
    ldrb w11, [x20, x11]
    CTYPE w12, x11
    tbz w12, #3, 2f
    NONSTD
    mov x26, #1
    add x22, x21, #3
    b Ltb_hexrun
2:  ISDIGIT w10, w11
    b.hi Ltb_pn2
    add x9, x21, #1
    str x9, [x19, #JP_IERR]
    b Ltb_m1
Ltb_pn_sign:
    add x10, x21, #1
    ldrb w10, [x20, x10]
    ISDIGIT w10, w11
    b.ls 5f
    cmp w10, #'I'
    b.eq 1f
    cmp w10, #'i'
    b.ne 3f
1:  add x0, x20, x21
    add x0, x0, #1
    LA x1, l_jinf
    mov x2, #3
    bl Lstrnieq
    cbz x0, 3f
    NONSTD
    mov x0, x19
    mov x1, #JSONB_FLOAT
    ldrb w9, [x20, x21]
    cmp w9, #'-'
    b.ne 2f
    mov x2, #6
    LA x3, l_jm9e999
    bl Lblob_append_node
    b 21f
2:  mov x2, #5
    LA x3, l_j9e999
    bl Lblob_append_node
21: add x0, x20, x21
    add x0, x0, #4
    LA x1, l_jinity
    mov x2, #5
    bl Lstrnieq
    mov x9, #4
    mov x10, #9
    cmp x0, #0
    csel x9, x10, x9, ne
    add x0, x21, x9
    JRET
3:  add x10, x21, #1
    ldrb w10, [x20, x10]            // z[i+1] (Lstrnieq clobbered w10)
    cmp w10, #'.'
    b.ne Ltb_err_i
    NONSTD
    orr x26, x26, #1
    b Ltb_pn2
5:  cmp w10, #'0'
    b.ne Ltb_pn2
    add x11, x21, #2
    ldrb w11, [x20, x11]
    ISDIGIT w11, w12
    b.hi 6f
    add x9, x21, #1
    str x9, [x19, #JP_IERR]
    b Ltb_m1
6:  cmp w11, #'x'
    b.eq 7f
    cmp w11, #'X'
    b.ne Ltb_pn2
7:  add x12, x21, #3
    ldrb w12, [x20, x12]
    CTYPE w13, x12
    tbz w13, #3, Ltb_pn2
    NONSTD
    orr x26, x26, #1
    add x22, x21, #4
Ltb_hexrun:
    ldrb w9, [x20, x22]
    CTYPE w10, x9
    tbz w10, #3, Ltb_pfin
    add x22, x22, #1
    b Ltb_hexrun
Ltb_pn2:
    add x22, x21, #1
1:  ldrb w9, [x20, x22]
    ISDIGIT w9, w10
    b.ls 8f
    cmp w9, #'.'
    b.ne 2f
    tbnz x26, #1, Ltb_err_j
    orr x26, x26, #2
    b 8f
2:  cmp w9, #'e'
    b.eq 3f
    cmp w9, #'E'
    b.ne 9f
3:  sub x10, x22, #1
    ldrb w10, [x20, x10]
    cmp w10, #'0'
    b.hs 4f
    cmp w10, #'.'
    b.ne Ltb_err_j
    sub x11, x22, #2
    cmp x11, x21
    b.lo Ltb_err_j
    ldrb w11, [x20, x11]
    ISDIGIT w11, w12
    b.hi Ltb_err_j
    NONSTD
    orr x26, x26, #1
4:  cbnz x27, Ltb_err_j
    orr x26, x26, #2
    mov x27, #1
    add x10, x22, #1
    ldrb w9, [x20, x10]
    cmp w9, #'+'
    b.eq 5f
    cmp w9, #'-'
    b.ne 6f
5:  add x22, x22, #1
    add x10, x22, #1
    ldrb w9, [x20, x10]
6:  ISDIGIT w9, w10
    b.hi Ltb_err_j
8:  add x22, x22, #1
    b 1b
9:  sub x10, x22, #1
    ldrb w10, [x20, x10]
    cmp w10, #'0'
    b.hs Ltb_pfin
    cmp w10, #'.'
    b.ne Ltb_err_j
    sub x11, x22, #2
    cmp x11, x21
    b.lo Ltb_err_j
    ldrb w11, [x20, x11]
    ISDIGIT w11, w12
    b.hi Ltb_err_j
    NONSTD
    orr x26, x26, #1
Ltb_pfin:
    ldrb w9, [x20, x21]
    cmp w9, #'+'
    b.ne 1f
    add x21, x21, #1
1:  mov x0, x19
    add x1, x26, #JSONB_INT
    sub x2, x22, x21
    add x3, x20, x21
    bl Lblob_append_node
    mov x0, x22
    JRET

// 0/1 Lconvert_text_to_blob(p, ctx|0) — jsonConvertTextToBlob (1 = error;
// with ctx the error is reported)
Lconvert_text_to_blob:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x1, #0
    bl Ltext_to_blob
    mov x21, x0
    ldr x9, [x19, #JP_OOM]
    cbz x9, 1f
    mov x21, #-1
1:  cmp x21, #0
    b.le 5f
    ldr x22, [x19, #JP_JSON]
2:  ldrb w9, [x22, x21]
    JISSPACE w9
    b.ne 3f
    add x21, x21, #1
    b 2b
3:  cbz w9, 9f
    add x0, x22, x21
    bl Lws5
    add x21, x21, x0
    ldrb w9, [x22, x21]
    cbz w9, 4f
    cbz x20, 31f
    mov x0, x20
    bl Lmalformed
31: mov x0, x19
    bl Ljp_reset
    mov x0, #1
    JRET
4:  mov x9, #1
    str x9, [x19, #JP_NONSTD]
    b 9f
5:  cbz x20, 6f
    ldr x9, [x19, #JP_OOM]
    mov x0, x20
    cbz x9, 51f
    bl Lnomem
    b 6f
51: bl Lmalformed
6:  mov x0, x19
    bl Ljp_reset
    mov x0, #1
    JRET
9:  mov x0, #0
    JRET

// ===========================================================================
//  JSONB → text
// ===========================================================================

// next Lblob_to_text(p, i, js) — jsonTranslateBlobToText
Lblob_to_text:
    ENTER
    sub sp, sp, #32
    mov x19, x0
    mov x20, x1
    mov x21, x2
    bl Lpayload_size
    mov x22, x0                     // n
    mov x23, x1                     // sz
    cbnz x22, 1f
    ldr x9, [x21, #JS_ERR]
    orr x9, x9, #JSTRING_MALFORMED
    str x9, [x21, #JS_ERR]
    ldr x0, [x19, #JP_NBLOB]
    add x0, x0, #1
    JRET
1:  ldr x24, [x19, #JP_BLOB]
    ldrb w9, [x24, x20]
    and w9, w9, #0x0f
    add x25, x24, x20
    add x25, x25, x22               // zIn = payload
    cmp w9, #JSONB_NULL
    b.ne 2f
    LA x1, l_jnull
    mov x2, #4
    b 3f
2:  cmp w9, #JSONB_TRUE
    b.ne 21f
    LA x1, l_jtrue
    mov x2, #4
    b 3f
21: cmp w9, #JSONB_FALSE
    b.ne 4f
    LA x1, l_jfalse
    mov x2, #5
3:  mov x0, x21
    bl Ljs_raw
    add x0, x20, #1
    JRET
4:  cmp w9, #JSONB_INT
    b.eq 41f
    cmp w9, #JSONB_FLOAT
    b.ne 5f
41: cbz x23, Lbt_malformed
    mov x0, x21
    mov x1, x25
    mov x2, x23
    bl Ljs_raw
    b Lbt_end
5:  cmp w9, #JSONB_INT5
    b.ne 6f
    cbz x23, Lbt_malformed
    mov x26, #2                     // k
    mov x27, #0                     // u
    mov x28, #0                     // bOverflow
    ldrb w9, [x25]
    cmp w9, #'-'
    b.ne 51f
    mov x0, x21
    mov x1, #'-'
    bl Ljs_char
    add x26, x26, #1
    b 52f
51: cmp w9, #'+'
    b.ne 52f
    add x26, x26, #1
52: cmp x26, x23
    b.hs 55f
    ldrb w9, [x25, x26]
    CTYPE w10, x9
    tbnz w10, #3, 53f
    ldr x9, [x21, #JS_ERR]
    orr x9, x9, #JSTRING_MALFORMED
    str x9, [x21, #JS_ERR]
    b 55f
53: lsr x10, x27, #60
    cbz x10, 54f
    mov x28, #1
    b 541f
54: HEXVAL w10, w9
    add x27, x10, x27, lsl #4
541: add x26, x26, #1
    b 52b
55: cbz x28, 56f
    mov x0, x21
    LA x1, l_j90e999
    mov x2, #7
    bl Ljs_raw
    b Lbt_end
56: mov x0, sp
    mov x1, x27
    bl Lu64_dec
    mov x2, x0
    mov x1, sp
    sub x2, x2, x1
    mov x0, x21
    bl Ljs_raw
    b Lbt_end
6:  cmp w9, #JSONB_FLOAT5
    b.ne 7f
    cbz x23, Lbt_malformed
    mov x26, #0
    ldrb w9, [x25]
    cmp w9, #'-'
    b.ne 61f
    mov x0, x21
    mov x1, #'-'
    bl Ljs_char
    add x26, x26, #1
61: ldrb w9, [x25, x26]
    cmp w9, #'.'
    b.ne 62f
    mov x0, x21
    mov x1, #'0'
    bl Ljs_char
62: cmp x26, x23
    b.hs Lbt_end
    ldrb w1, [x25, x26]
    mov x0, x21
    bl Ljs_char
    ldrb w9, [x25, x26]
    cmp w9, #'.'
    b.ne 64f
    add x10, x26, #1
    cmp x10, x23
    b.eq 63f
    ldrb w10, [x25, x10]
    ISDIGIT w10, w11
    b.ls 64f
63: mov x0, x21
    mov x1, #'0'
    bl Ljs_char
64: add x26, x26, #1
    b 62b
7:  cmp w9, #JSONB_TEXTJ
    b.hi 8f
    // TEXT / TEXTJ
    mov x0, x21
    mov x1, #C_DQ
    bl Ljs_char
    mov x0, x21
    mov x1, x25
    mov x2, x23
    bl Ljs_raw
    mov x0, x21
    mov x1, #C_DQ
    bl Ljs_char
    b Lbt_end
8:  cmp w9, #JSONB_TEXT5
    b.ne 9f
    mov x0, x21
    mov x1, #C_DQ
    bl Ljs_char
    mov x26, x25                    // zIn
    mov x27, x23                    // sz2
80: cbz x27, 89f
    mov x28, #0                     // k
81: cmp x28, x27
    b.hs 82f
    ldrb w9, [x26, x28]
    cmp w9, #C_BS
    b.eq 82f
    cmp w9, #C_DQ
    b.eq 82f
    add x28, x28, #1
    b 81b
82: cbz x28, 83f
    mov x0, x21
    mov x1, x26
    mov x2, x28
    bl Ljs_raw
    cmp x28, x27
    b.hs 89f
    add x26, x26, x28
    sub x27, x27, x28
83: ldrb w9, [x26]
    cmp w9, #C_DQ
    b.ne 84f
    mov x0, x21
    LA x1, l_jesc_dq
    mov x2, #2
    bl Ljs_raw
    add x26, x26, #1
    sub x27, x27, #1
    b 80b
84: cmp x27, #2
    b.hs 85f
    ldr x9, [x21, #JS_ERR]
    orr x9, x9, #JSTRING_MALFORMED
    str x9, [x21, #JS_ERR]
    b 89f
85: ldrb w9, [x26, #1]
    cmp w9, #C_SQ
    b.ne 851f
    mov x0, x21
    mov x1, #C_SQ
    bl Ljs_char
    b 88f
851: cmp w9, #'v'
    b.ne 852f
    mov x0, x21
    LA x1, l_jesc_u0009
    mov x2, #6
    bl Ljs_raw
    b 88f
852: cmp w9, #'x'
    b.ne 853f
    cmp x27, #4
    b.hs 8521f
    ldr x9, [x21, #JS_ERR]
    orr x9, x9, #JSTRING_MALFORMED
    str x9, [x21, #JS_ERR]
    mov x27, #2
    b 88f
8521: mov x0, x21
    LA x1, l_jesc_u00
    mov x2, #4
    bl Ljs_raw
    mov x0, x21
    add x1, x26, #2
    mov x2, #2
    bl Ljs_raw
    add x26, x26, #2
    sub x27, x27, #2
    b 88f
853: cmp w9, #'0'
    b.ne 854f
    mov x0, x21
    LA x1, l_jesc_u0000
    mov x2, #6
    bl Ljs_raw
    b 88f
854: cmp w9, #0x0d
    b.ne 855f
    cmp x27, #2
    b.ls 88f
    ldrb w10, [x26, #2]
    cmp w10, #0x0a
    b.ne 88f
    add x26, x26, #1
    sub x27, x27, #1
    b 88f
855: cmp w9, #0x0a
    b.eq 88f
    cmp w9, #0xe2
    b.ne 857f
    cmp x27, #4
    b.lo 856f
    ldrb w10, [x26, #2]
    cmp w10, #0x80
    b.ne 856f
    ldrb w10, [x26, #3]
    cmp w10, #0xa8
    b.eq 8551f
    cmp w10, #0xa9
    b.ne 856f
8551: add x26, x26, #2
    sub x27, x27, #2
    b 88f
856: ldr x9, [x21, #JS_ERR]
    orr x9, x9, #JSTRING_MALFORMED
    str x9, [x21, #JS_ERR]
    mov x27, #2
    b 88f
857: mov x0, x21
    mov x1, x26
    mov x2, #2
    bl Ljs_raw
88: add x26, x26, #2
    sub x27, x27, #2
    b 80b
89: mov x0, x21
    mov x1, #C_DQ
    bl Ljs_char
    b Lbt_end
9:  cmp w9, #JSONB_TEXTRAW
    b.ne 10f
    mov x0, x21
    mov x1, x25
    mov x2, x23
    bl Ljs_string
    b Lbt_end
10: cmp w9, #JSONB_ARRAY
    b.ne 11f
    mov x0, x21
    mov x1, #'['
    bl Ljs_char
    add x26, x20, x22               // j
    add x27, x26, x23               // iEnd
101: cmp x26, x27
    b.hs 102f
    ldr x9, [x21, #JS_ERR]
    cbnz x9, 102f
    mov x0, x19
    mov x1, x26
    mov x2, x21
    bl Lblob_to_text
    mov x26, x0
    mov x0, x21
    mov x1, #','
    bl Ljs_char
    b 101b
102: cmp x26, x27
    b.ls 103f
    ldr x9, [x21, #JS_ERR]
    orr x9, x9, #JSTRING_MALFORMED
    str x9, [x21, #JS_ERR]
103: cbz x23, 104f
    mov x0, x21
    bl Ljs_trim1
104: mov x0, x21
    mov x1, #']'
    bl Ljs_char
    b Lbt_end
11: cmp w9, #JSONB_OBJECT
    b.ne Lbt_malformed
    mov x28, #0                     // x
    mov x0, x21
    mov x1, #'{'
    bl Ljs_char
    add x26, x20, x22
    add x27, x26, x23
111: cmp x26, x27
    b.hs 112f
    ldr x9, [x21, #JS_ERR]
    cbnz x9, 112f
    mov x0, x19
    mov x1, x26
    mov x2, x21
    bl Lblob_to_text
    mov x26, x0
    mov x1, #':'
    tst x28, #1
    mov x9, #','
    csel x1, x9, x1, ne
    add x28, x28, #1
    mov x0, x21
    bl Ljs_char
    b 111b
112: tbnz x28, #0, 113f
    cmp x26, x27
    b.ls 114f
113: ldr x9, [x21, #JS_ERR]
    orr x9, x9, #JSTRING_MALFORMED
    str x9, [x21, #JS_ERR]
114: cbz x23, 115f
    mov x0, x21
    bl Ljs_trim1
115: mov x0, x21
    mov x1, #'}'
    bl Ljs_char
    b Lbt_end
Lbt_malformed:
    ldr x9, [x21, #JS_ERR]
    orr x9, x9, #JSTRING_MALFORMED
    str x9, [x21, #JS_ERR]
Lbt_end:
    add x0, x20, x22
    add x0, x0, x23
    JRET

// 0/1 Larg_might_be_binary(slot*) — jsonFuncArgMightBeBinary
Larg_might_be_binary:
    ENTER
    sub sp, sp, #JP_SIZE
    ldr x9, [x0]
    cmp x9, #V_BLOB
    b.ne 8f
    ldp x19, x20, [x0, #8]          // ptr, len
    cmp x20, #1
    b.lt 8f
    ldrb w21, [x19]
    and w21, w21, #0x0f
    cmp w21, #JSONB_OBJECT
    b.hi 8f
    mov x0, sp
    bl Ljp_zero
    str x19, [sp, #JP_BLOB]
    str x20, [sp, #JP_NBLOB]
    mov x0, sp
    mov x1, #0
    bl Lpayload_size
    cbz x0, 8f
    add x9, x0, x1
    cmp x9, x20
    b.ne 8f
    cmp w21, #JSONB_FALSE
    b.hi 7f
    cbnz x1, 8f
7:  mov x0, #1
    JRET
8:  mov x0, #0
    JRET

// k Larray_count(p, iRoot) — jsonbArrayCount
Larray_count:
    ENTER
    mov x19, x0
    mov x20, x1
    bl Lpayload_size
    mov x21, x0                     // n
    add x22, x20, x0
    add x22, x22, x1                // iEnd
    add x23, x20, x0                // i
    mov x24, #0                     // k
1:  cbz x21, 2f
    cmp x23, x22
    b.hs 2f
    mov x0, x19
    mov x1, x23
    bl Lpayload_size
    mov x21, x0
    add x23, x23, x0
    add x23, x23, x1
    add x24, x24, #1
    b 1b
2:  mov x0, x24
    JRET

// Lafter_edit(p, iRoot) — jsonAfterEditSizeAdjust
Lafter_edit:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x19, #JP_NBLOB]
    ldr x9, [x19, #JP_NALLOC]
    str x9, [x19, #JP_NBLOB]
    bl Lpayload_size
    str x21, [x19, #JP_NBLOB]
    ldr x9, [x19, #JP_DELTA]
    add x2, x1, x9
    and x2, x2, #0xffffffff
    mov x0, x19
    mov x1, x20
    bl Lblob_chsize
    ldr x9, [x19, #JP_DELTA]
    add x9, x9, x0
    str x9, [x19, #JP_DELTA]
    JRET

// Lblob_edit(p, iDel, nDel, aIns|0, nIns) — jsonBlobEdit
Lblob_edit:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    subs x24, x23, x21              // d
    b.eq 5f
    ldr x9, [x19, #JP_NBLOB]
    ldr x10, [x19, #JP_NALLOC]
    add x11, x9, x24
    cmp x11, x10
    b.le 1f
    mov x0, x19
    mov x1, x11
    bl Lblob_expand
    ldr x9, [x19, #JP_OOM]
    cbnz x9, 9f
1:  ldr x9, [x19, #JP_BLOB]
    add x0, x9, x20
    add x0, x0, x23
    add x1, x9, x20
    add x1, x1, x21
    ldr x2, [x19, #JP_NBLOB]
    sub x2, x2, x20
    sub x2, x2, x21
    bl Lmemmove
    ldr x9, [x19, #JP_NBLOB]
    add x9, x9, x24
    str x9, [x19, #JP_NBLOB]
    ldr x9, [x19, #JP_DELTA]
    add x9, x9, x24
    str x9, [x19, #JP_DELTA]
5:  cbz x23, 9f
    cbz x22, 9f
    ldr x9, [x19, #JP_BLOB]
    add x0, x9, x20
    mov x1, x22
    mov x2, x23
    bl Lmemcpy
9:  JRET

// n Lbytes_to_bypass(z, n) — jsonBytesToBypass (leaf)
Lbytes_to_bypass:
    mov x9, #0
1:  add x10, x9, #1
    cmp x10, x1
    b.hs 9f
    ldrb w11, [x0, x9]
    cmp w11, #C_BS
    b.ne 9f
    ldrb w11, [x0, x10]
    cmp w11, #0x0a
    b.ne 2f
    add x9, x9, #2
    b 1b
2:  cmp w11, #0x0d
    b.ne 3f
    add x12, x9, #2
    cmp x12, x1
    b.hs 21f
    ldrb w13, [x0, x12]
    cmp w13, #0x0a
    b.ne 21f
    add x9, x9, #3
    b 1b
21: add x9, x9, #2
    b 1b
3:  cmp w11, #0xe2
    b.ne 9f
    add x12, x9, #3
    cmp x12, x1
    b.hs 9f
    add x12, x9, #2
    ldrb w13, [x0, x12]
    cmp w13, #0x80
    b.ne 9f
    add x12, x9, #3
    ldrb w13, [x0, x12]
    cmp w13, #0xa8
    b.eq 4f
    cmp w13, #0xa9
    b.ne 9f
4:  add x9, x9, #4
    b 1b
9:  mov x0, x9
    ret

// (size, cp) Lunescape_one(z, n) — jsonUnescapeOneChar (z[0] == '\\')
Lunescape_one:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    mov x19, x0
    mov x20, x1
    cmp x20, #2
    b.lo Lu_inv_n
    ldrb w9, [x19, #1]
    cmp w9, #'u'
    b.ne 2f
    cmp x20, #6
    b.lo Lu_inv_n
    add x0, x19, #2
    bl Lhex4
    mov x21, x0                     // v
    and w9, w21, #0xfc00
    mov w10, #0xd800
    cmp w9, w10
    b.ne 1f
    cmp x20, #12
    b.lo 1f
    ldrb w9, [x19, #6]
    cmp w9, #C_BS
    b.ne 1f
    ldrb w9, [x19, #7]
    cmp w9, #'u'
    b.ne 1f
    add x0, x19, #8
    bl Lhex4
    and w9, w0, #0xfc00
    mov w10, #0xdc00
    cmp w9, w10
    b.ne 1f
    and w10, w21, #0x3ff
    and w11, w0, #0x3ff
    add w1, w11, w10, lsl #10
    add w1, w1, #0x10, lsl #12
    mov x0, #12
    b Lu_ret
1:  mov x1, x21
    mov x0, #6
    b Lu_ret
2:  mov x1, #8
    cmp w9, #'b'
    b.eq Lu_2
    mov x1, #12
    cmp w9, #'f'
    b.eq Lu_2
    mov x1, #10
    cmp w9, #'n'
    b.eq Lu_2
    mov x1, #13
    cmp w9, #'r'
    b.eq Lu_2
    mov x1, #9
    cmp w9, #'t'
    b.eq Lu_2
    mov x1, #11
    cmp w9, #'v'
    b.eq Lu_2
    mov x1, #0
    cmp w9, #'0'
    b.eq Lu_2
    mov x1, x9
    cmp w9, #C_SQ
    b.eq Lu_2
    cmp w9, #C_DQ
    b.eq Lu_2
    cmp w9, #'/'
    b.eq Lu_2
    cmp w9, #C_BS
    b.eq Lu_2
    cmp w9, #'x'
    b.ne 3f
    cmp x20, #4
    b.lo Lu_inv_n
    ldrb w10, [x19, #2]
    HEXVAL w11, w10
    ldrb w10, [x19, #3]
    HEXVAL w12, w10
    orr w1, w12, w11, lsl #4
    mov x0, #4
    b Lu_ret
3:  cmp w9, #0xe2
    b.eq 4f
    cmp w9, #0x0d
    b.eq 4f
    cmp w9, #0x0a
    b.ne Lu_inv_2
4:  mov x0, x19
    mov x1, x20
    bl Lbytes_to_bypass
    mov x21, x0                     // nSkip
    cbz x21, Lu_inv_n
    cmp x21, x20
    b.ne 5f
    mov x1, #0
    mov x0, x20
    b Lu_ret
5:  ldrb w9, [x19, x21]
    add x0, x19, x21
    sub x1, x20, x21
    cmp w9, #C_BS
    b.ne 6f
    bl Lunescape_one
    add x0, x0, x21
    b Lu_ret
6:  bl Lutf8_read_limited
    mov x9, x0
    add x0, x1, x21
    mov x1, x9
    b Lu_ret
Lu_2:
    mov x0, #2
    b Lu_ret
Lu_inv_2:
    MOV64 x1, JSON_INVALID_CHAR
    mov x0, #2
    b Lu_ret
Lu_inv_n:
    MOV64 x1, JSON_INVALID_CHAR
    mov x0, x20
Lu_ret:
    ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// v Lhex4(z) — jsonHexToInt4 (leaf)
Lhex4:
    mov w11, #0
    mov x12, #0
1:  ldrb w9, [x0, x12]
    HEXVAL w10, w9
    orr w11, w10, w11, lsl #4
    add x12, x12, #1
    cmp x12, #4
    b.lo 1b
    mov w0, w11
    ret

// 0/1 Llabel_compare(zl, nl, rawl, zr, nr, rawr) — jsonLabelCompare
Llabel_compare:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    mov x24, x5
    cbz x21, 1f
    cbz x24, 1f
    // both raw: memcmp
    cmp x20, x23
    b.ne 8f
    mov x9, #0
0:  cmp x9, x20
    b.hs 7f
    ldrb w10, [x19, x9]
    ldrb w11, [x22, x9]
    cmp w10, w11
    b.ne 8f
    add x9, x9, #1
    b 0b
1:  // jsonLabelCompareEscaped: x25 = cLeft, x26 = cRight
    cbnz x20, 11f
    mov x25, #0
    b 2f
11: ldrb w9, [x19]
    cbnz x21, 12f
    cmp w9, #C_BS
    b.eq 14f
12: mov x25, x9
    cmp w9, #0xc0
    b.lo 13f
    mov x0, x19
    mov x1, x20
    bl Lutf8_read_limited
    mov x25, x0
    add x19, x19, x1
    sub x20, x20, x1
    b 2f
13: add x19, x19, #1
    sub x20, x20, #1
    b 2f
14: mov x0, x19
    mov x1, x20
    bl Lunescape_one
    mov x25, x1
    add x19, x19, x0
    sub x20, x20, x0
2:  cbnz x23, 21f
    mov x26, #0
    b 3f
21: ldrb w9, [x22]
    cbnz x24, 22f
    cmp w9, #C_BS
    b.eq 24f
22: mov x26, x9
    cmp w9, #0xc0
    b.lo 23f
    mov x0, x22
    mov x1, x23
    bl Lutf8_read_limited
    mov x26, x0
    add x22, x22, x1
    sub x23, x23, x1
    b 3f
23: add x22, x22, #1
    sub x23, x23, #1
    b 3f
24: mov x0, x22
    mov x1, x23
    bl Lunescape_one
    mov x26, x1
    add x22, x22, x0
    sub x23, x23, x0
3:  cmp x25, x26
    b.ne 8f
    cbnz x25, 1b
7:  mov x0, #1
    JRET
8:  mov x0, #0
    JRET

// ===========================================================================
//  paths: jsonLookupStep and friends
// ===========================================================================

// rc Lcreate_edit_sub(p, pIns, zTail) — jsonCreateEditSubstructure
Lcreate_edit_sub:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x0, x20
    bl Ljp_zero
    ldrb w9, [x21]
    cbnz w9, 1f
    ldr x9, [x19, #JP_AINS]
    str x9, [x20, #JP_BLOB]
    ldr x9, [x19, #JP_NINS]
    str x9, [x20, #JP_NBLOB]
    mov x0, #0
    JRET
1:  mov x10, #1
    str x10, [x20, #JP_NBLOB]
    LA x10, l_jemptyobj
    cmp w9, #'.'
    cinc x10, x10, eq
    str x10, [x20, #JP_BLOB]
    ldr x9, [x19, #JP_EEDIT]
    str x9, [x20, #JP_EEDIT]
    ldr x9, [x19, #JP_NINS]
    str x9, [x20, #JP_NINS]
    ldr x9, [x19, #JP_AINS]
    str x9, [x20, #JP_AINS]
    mov x0, x20
    mov x1, #0
    mov x2, x21
    mov x3, #0
    bl Llookup_step
    ldr x9, [x20, #JP_OOM]
    cbz x9, 2f
    str x9, [x19, #JP_OOM]
2:  JRET

// frame of Llookup_step (below the ENTER frame)
.equ LS_V,    0                     // JsonParse v
.equ LS_HDR,  JP_SIZE               // label header (5 bytes)
.equ LS_RC,   JP_SIZE + 8
.equ LS_FRAME, JP_SIZE + 16

// u32 Llookup_step(p, iRoot, zPath, iLabel) — jsonLookupStep
Llookup_step:
    ENTER
    sub sp, sp, #LS_FRAME
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    ldrb w9, [x21]
    cbnz w9, Lls_step
    // end of the path: apply the edit
    ldr x9, [x19, #JP_EEDIT]
    cbz x9, 5f
    mov x0, x19
    ldr x1, [x19, #JP_NINS]
    bl Lblob_make_editable
    cbz x0, 5f
    mov x0, x19
    mov x1, x20
    bl Lpayload_size
    add x23, x1, x0                 // sz
    ldr x9, [x19, #JP_EEDIT]
    cmp x9, #JEDIT_DEL
    b.ne 2f
    cbz x22, 1f
    sub x9, x20, x22
    add x23, x23, x9
    mov x20, x22
1:  mov x0, x19
    mov x1, x20
    mov x2, x23
    mov x3, #0
    mov x4, #0
    bl Lblob_edit
    b 5f
2:  cmp x9, #JEDIT_INS
    b.eq 5f
    mov x0, x19
    mov x1, x20
    mov x2, x23
    ldr x3, [x19, #JP_AINS]
    ldr x4, [x19, #JP_NINS]
    bl Lblob_edit
5:  str x22, [x19, #JP_ILABEL]
    mov x0, x20
    JRET
Lls_step:
    cmp w9, #'.'
    b.eq Lls_dot
    cmp w9, #'['
    b.eq Lls_brk
Lls_patherr:
    mov w0, #LOOKUP_PATHERROR
    JRET
Lls_notfound:
    mov w0, #LOOKUP_NOTFOUND
    JRET
Lls_error:
    mov w0, #LOOKUP_ERROR
    JRET

// ---- .key / ."key" ----------------------------------------------------------
// x23 = zKey, x24 = nKey, x25 = rawKey, x26 = i (path chars used), x27 = j,
// x28 = iEnd
Lls_dot:
    mov x25, #1
    add x21, x21, #1                // zPath++
    ldrb w9, [x21]
    cmp w9, #C_DQ
    b.ne 3f
    add x23, x21, #1
    mov x26, #1
1:  ldrb w9, [x21, x26]
    cbz w9, Lls_patherr
    cmp w9, #C_DQ
    b.eq 2f
    add x26, x26, #1
    b 1b
2:  sub x24, x26, #1
    add x26, x26, #1
    mov x9, #0                      // rawKey = no '\\' in the key
21: cmp x9, x24
    b.hs 5f
    ldrb w10, [x23, x9]
    add x9, x9, #1
    cmp w10, #C_BS
    b.ne 21b
    mov x25, #0
    b 5f
3:  mov x23, x21
    mov x26, #0
4:  ldrb w9, [x21, x26]
    cbz w9, 41f
    cmp w9, #'.'
    b.eq 41f
    cmp w9, #'['
    b.eq 41f
    add x26, x26, #1
    b 4b
41: mov x24, x26
    cbz x24, Lls_patherr
5:  ldr x9, [x19, #JP_BLOB]
    ldrb w9, [x9, x20]
    and w9, w9, #0x0f
    cmp w9, #JSONB_OBJECT
    b.ne Lls_notfound
    mov x0, x19
    mov x1, x20
    bl Lpayload_size
    add x27, x20, x0                // j: a label
    add x28, x27, x1                // iEnd
6:  cmp x27, x28
    b.hs 9f
    ldr x9, [x19, #JP_BLOB]
    ldrb w9, [x9, x27]
    and w9, w9, #0x0f
    cmp w9, #JSONB_TEXT
    b.lo Lls_error
    cmp w9, #JSONB_TEXTRAW
    b.hi Lls_error
    str x9, [sp, #LS_RC]            // label type
    mov x0, x19
    mov x1, x27
    bl Lpayload_size
    cbz x0, Lls_error
    add x9, x27, x0                 // k
    add x10, x9, x1
    cmp x10, x28
    b.hs Lls_error
    stp x9, x1, [sp, #LS_V]         // (k, sz) scratch
    ldr x10, [sp, #LS_RC]
    cmp x10, #JSONB_TEXT
    mov x11, #JSONB_TEXTRAW
    ccmp x10, x11, #4, ne
    cset x5, eq                     // rawLabel
    ldr x12, [x19, #JP_BLOB]
    add x3, x12, x9
    mov x4, x1
    mov x0, x23
    mov x1, x24
    mov x2, x25
    bl Llabel_compare
    ldp x9, x10, [sp, #LS_V]        // k, sz
    add x11, x9, x10                // v / next j
    cbz x0, 7f
    // found: x11 = v
    ldr x12, [x19, #JP_BLOB]
    ldrb w12, [x12, x11]
    and w12, w12, #0x0f
    cmp w12, #JSONB_OBJECT
    b.hi Lls_error
    str x11, [sp, #LS_V]
    mov x0, x19
    mov x1, x11
    bl Lpayload_size
    cbz x0, Lls_error
    ldr x11, [sp, #LS_V]
    add x9, x11, x0
    add x9, x9, x1
    cmp x9, x28
    b.hi Lls_error
    mov x0, x19
    mov x1, x11
    add x2, x21, x26
    mov x3, x27
    bl Llookup_step
    b Lls_adjust_ret
7:  mov x27, x11
    ldr x12, [x19, #JP_BLOB]
    ldrb w12, [x12, x27]
    and w12, w12, #0x0f
    cmp w12, #JSONB_OBJECT
    b.hi Lls_error
    mov x0, x19
    mov x1, x27
    bl Lpayload_size
    cbz x0, Lls_error
    add x27, x27, x0
    add x27, x27, x1
    b 6b
9:  cmp x27, x28
    b.hi Lls_error
    ldr x9, [x19, #JP_EEDIT]
    cmp x9, #JEDIT_INS
    b.lo Lls_notfound
    // insert "key": value at j
    add x0, sp, #LS_HDR
    mov x1, #JSONB_TEXTRAW
    mov x9, #JSONB_TEXT5
    cmp x25, #0
    csel x1, x9, x1, eq
    mov x2, x24
    bl Lhdr
    mov x28, x0                     // ix.nBlob
    mov x0, x19
    add x1, sp, #LS_V
    add x2, x21, x26
    bl Lcreate_edit_sub
    str x0, [sp, #LS_RC]
    mov w9, #LOOKUP_PATHERROR
    cmp x0, x9
    b.hs 99f
    ldr x9, [sp, #LS_V + JP_NBLOB]
    add x26, x28, x24
    add x26, x26, x9                // nIns
    mov x0, x19
    mov x1, x26
    bl Lblob_make_editable
    cbz x0, 99f
    mov x0, x19
    mov x1, x27
    mov x2, #0
    mov x3, #0
    mov x4, x26
    bl Lblob_edit
    ldr x9, [x19, #JP_OOM]
    cbnz x9, 99f
    ldr x9, [x19, #JP_BLOB]
    add x0, x9, x27
    add x1, sp, #LS_HDR
    mov x2, x28
    bl Lmemcpy
    ldr x9, [x19, #JP_BLOB]
    add x0, x9, x27
    add x0, x0, x28
    mov x1, x23
    mov x2, x24
    bl Lmemcpy
    ldr x9, [x19, #JP_BLOB]
    add x0, x9, x27
    add x0, x0, x28
    add x0, x0, x24
    ldr x1, [sp, #LS_V + JP_BLOB]
    ldr x2, [sp, #LS_V + JP_NBLOB]
    bl Lmemcpy
    ldr x9, [x19, #JP_DELTA]
    cbz x9, 99f
    mov x0, x19
    mov x1, x20
    bl Lafter_edit
99: ldr x0, [sp, #LS_RC]
    JRET

// after a recursive step: fix the container's size, return its rc
Lls_adjust_ret:
    str x0, [sp, #LS_RC]
    ldr x9, [x19, #JP_DELTA]
    cbz x9, 1f
    mov x0, x19
    mov x1, x20
    bl Lafter_edit
1:  ldr x0, [sp, #LS_RC]
    JRET

// ---- [N] / [#] / [#-N] ------------------------------------------------------
// x23 = k, x24 = i, x27 = j, x28 = iEnd
Lls_brk:
    ldr x9, [x19, #JP_BLOB]
    ldrb w9, [x9, x20]
    and w9, w9, #0x0f
    cmp w9, #JSONB_ARRAY
    b.ne Lls_notfound
    mov x0, x19
    mov x1, x20
    bl Lpayload_size
    add x27, x20, x0
    add x28, x27, x1
    mov w23, #0
    mov x24, #1
    mov w10, #10
1:  ldrb w9, [x21, x24]
    ISDIGIT w9, w11
    b.hi 2f
    sub w9, w9, #'0'
    madd w23, w23, w10, w9          // u32 arithmetic, as the C
    add x24, x24, #1
    b 1b
2:  cmp x24, #2
    b.lo 3f
    ldrb w9, [x21, x24]
    cmp w9, #']'
    b.eq 6f
3:  ldrb w9, [x21, #1]
    cmp w9, #'#'
    b.ne Lls_patherr
    mov x0, x19
    mov x1, x20
    bl Larray_count
    mov w23, w0
    mov x24, #2
    ldrb w9, [x21, #2]
    cmp w9, #'-'
    b.ne 5f
    ldrb w9, [x21, #3]
    ISDIGIT w9, w11
    b.hi 5f
    mov w12, #0                     // nn
    mov x24, #3
    mov w10, #10
4:  ldrb w9, [x21, x24]
    sub w9, w9, #'0'
    madd w12, w12, w10, w9
    add x24, x24, #1
    ldrb w9, [x21, x24]
    ISDIGIT w9, w11
    b.ls 4b
    cmp w12, w23
    b.hi Lls_notfound
    sub w23, w23, w12
5:  ldrb w9, [x21, x24]
    cmp w9, #']'
    b.ne Lls_patherr
6:  cmp x27, x28
    b.hs 8f
    cbnz w23, 7f
    mov x0, x19
    mov x1, x27
    add x2, x21, x24
    add x2, x2, #1
    mov x3, #0
    bl Llookup_step
    b Lls_adjust_ret
7:  sub w23, w23, #1
    mov x0, x19
    mov x1, x27
    bl Lpayload_size
    cbz x0, Lls_error
    add x27, x27, x0
    add x27, x27, x1
    b 6b
8:  cmp x27, x28
    b.hi Lls_error
    cbnz w23, Lls_notfound
    ldr x9, [x19, #JP_EEDIT]
    cmp x9, #JEDIT_INS
    b.lo Lls_notfound
    mov x0, x19
    add x1, sp, #LS_V
    add x2, x21, x24
    add x2, x2, #1
    bl Lcreate_edit_sub
    str x0, [sp, #LS_RC]
    mov w9, #LOOKUP_PATHERROR
    cmp x0, x9
    b.hs 9f
    mov x0, x19
    ldr x1, [sp, #LS_V + JP_NBLOB]
    bl Lblob_make_editable
    cbz x0, 9f
    mov x0, x19
    mov x1, x27
    mov x2, #0
    ldr x3, [sp, #LS_V + JP_BLOB]
    ldr x4, [sp, #LS_V + JP_NBLOB]
    bl Lblob_edit
9:  ldr x0, [sp, #LS_RC]
    b Lls_adjust_ret

// ===========================================================================
//  numbers
// ===========================================================================

// (v, rc) Latoi64(z, len) — sqlite3Atoi64 (UTF-8): rc -1 no digits, 0 ok,
// 1 trailing text, 2 too big, 3 exactly 9223372036854775808
Latoi64:
    stp x29, x30, [sp, #-64]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    stp x23, x24, [sp, #48]
    add x20, x0, x1                 // zEnd
    mov x19, x0
    LA x15, l_jctype
1:  cmp x19, x20                    // leading spaces
    b.hs 2f
    ldrb w9, [x19]
    ldrb w9, [x15, x9]
    tbz w9, #0, 2f
    add x19, x19, #1
    b 1b
2:  mov x21, #0                     // neg
    cmp x19, x20
    b.hs 3f
    ldrb w9, [x19]
    cmp w9, #'-'
    b.ne 21f
    mov x21, #1
    add x19, x19, #1
    b 3f
21: cmp w9, #'+'
    b.ne 3f
    add x19, x19, #1
3:  mov x22, x19                    // zStart
4:  cmp x19, x20                    // leading zeros
    b.hs 5f
    ldrb w9, [x19]
    cmp w9, #'0'
    b.ne 5f
    add x19, x19, #1
    b 4b
5:  mov x23, #0                     // u
    mov x24, #0                     // i
    mov x11, #10
6:  add x9, x19, x24
    cmp x9, x20
    b.hs 7f
    ldrb w9, [x9]
    ISDIGIT w9, w10
    b.hi 7f
    sub w9, w9, #'0'
    madd x23, x23, x11, x9
    add x24, x24, #1
    b 6b
7:  // *pNum
    mov x0, x23
    tbz x23, #63, 71f
    MOV64 x0, 0x7fffffffffffffff
    cbz x21, 72f
    MOV64 x0, 0x8000000000000000
    b 72f
71: cbz x21, 72f
    neg x0, x23
72: mov x1, #0                      // rc
    cbnz x24, 8f
    cmp x22, x19
    b.ne 8f
    mov x1, #-1
    b 9f
8:  add x9, x19, x24
    cmp x9, x20
    b.hs 9f
81: ldrb w10, [x9]
    ldrb w10, [x15, x10]
    tbnz w10, #0, 82f
    mov x1, #1
    b 9f
82: add x9, x9, #1
    cmp x9, x20
    b.lo 81b
9:  cmp x24, #19
    b.lo 99f
    b.hi 92f
    // compare2pow63
    LA x12, l_jpow63
    mov x13, #0
91: ldrb w9, [x19, x13]
    ldrb w10, [x12, x13]
    subs w9, w9, w10
    b.ne 93f
    add x13, x13, #1
    cmp x13, #18
    b.lo 91b
    ldrb w9, [x19, #18]
    subs w9, w9, #'8'
    b.lt 99f
    b.gt 92f
    // exactly 2^63
    MOV64 x0, 0x7fffffffffffffff
    cbz x21, 94f
    MOV64 x0, 0x8000000000000000
    b 99f
94: mov x1, #3
    b 99f
93: b.lt 99f
92: MOV64 x0, 0x7fffffffffffffff
    cbz x21, 95f
    MOV64 x0, 0x8000000000000000
95: mov x1, #2
99: ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x23, x24, [sp, #48]
    ldp x29, x30, [sp], #64
    ret

// (v, rc) Ldec_or_hex(z) — sqlite3DecOrHexToI64 on a NUL-terminated string
Ldec_or_hex:
    ldrb w9, [x0]
    cmp w9, #'0'
    b.ne 5f
    ldrb w9, [x0, #1]
    cmp w9, #'x'
    b.eq 1f
    cmp w9, #'X'
    b.ne 5f
1:  mov x10, #2
2:  ldrb w9, [x0, x10]
    cmp w9, #'0'
    b.ne 3f
    add x10, x10, #1
    b 2b
3:  mov x11, x10                    // k
    mov x12, #0                     // u
    LA x15, l_jctype
4:  ldrb w9, [x0, x11]
    ldrb w13, [x15, x9]
    tbz w13, #3, 41f
    HEXVAL w13, w9
    add x12, x13, x12, lsl #4
    add x11, x11, #1
    b 4b
41: mov x1, #2
    sub x13, x11, x10
    cmp x13, #16
    b.hi 42f
    mov x1, #1
    ldrb w9, [x0, x11]
    cbnz w9, 42f
    mov x1, #0
42: mov x0, x12
    ret
5:  // n = strspn(z, "+- \n\t0123456789"); if z[n] n++
    mov x10, #0
    LA x12, l_jspn
6:  ldrb w9, [x0, x10]
    cbz w9, 8f
    mov x13, x12
7:  ldrb w11, [x13], #1
    cbz w11, 8f
    cmp w11, w9
    b.ne 7b
    add x10, x10, #1
    b 6b
8:  ldrb w9, [x0, x10]
    cbz w9, 9f
    add x10, x10, #1
9:  mov x1, x10
    b Latoi64

// ===========================================================================
//  results
// ===========================================================================

// (t,a,b) Lreturn_from_blob(p, i, ctx) — jsonReturnFromBlob (text JSON for
// arrays / objects, no subtype: the caller tags)
Lreturn_from_blob:
    ENTER
    sub sp, sp, #(JP_SIZE + JS_SIZE)
    mov x19, x0
    mov x20, x1
    mov x21, x2
    bl Lpayload_size
    mov x22, x0                     // n
    mov x23, x1                     // sz
    cbz x22, Lrb_malformed
    ldr x24, [x19, #JP_BLOB]
    ldrb w9, [x24, x20]
    and w9, w9, #0x0f
    cmp w9, #JSONB_FALSE
    b.hi 2f
    cbnz x23, Lrb_malformed
    cmp w9, #JSONB_NULL
    b.eq Lrb_null
    mov x0, #V_INT
    cmp w9, #JSONB_TRUE
    cset x1, eq
    mov x2, #0
    JRET
2:  cmp w9, #JSONB_INT5
    b.hi 5f
    // INT / INT5
    cbz x23, Lrb_malformed
    mov x25, #0                     // bNeg
    add x9, x20, x22
    ldrb w9, [x24, x9]
    cmp w9, #'-'
    b.ne 3f
    cmp x23, #2
    b.lo Lrb_malformed
    add x22, x22, #1
    sub x23, x23, #1
    mov x25, #1
3:  add x0, x24, x20
    add x0, x0, x22
    mov x1, x23
    mov x2, x21
    bl Ldup
    cbz x0, Lrb_null
    bl Ldec_or_hex
    cbnz x1, 4f
    cbz x25, 31f
    neg x0, x0
31: mov x1, x0
    mov x0, #V_INT
    mov x2, #0
    JRET
4:  cmp x1, #3
    b.ne 41f
    cbz x25, 41f
    mov x0, #V_INT
    MOV64 x1, 0x8000000000000000
    mov x2, #0
    JRET
41: cmp x1, #1
    b.eq Lrb_malformed
    cbz x25, Lrb_double
    sub x22, x22, #1
    add x23, x23, #1
    b Lrb_double
5:  cmp w9, #JSONB_FLOAT5
    b.hi 6f
    cbz x23, Lrb_malformed
Lrb_double:
    add x0, x24, x20
    add x0, x0, x22
    mov x1, x23
    mov x2, x21
    bl Ldup
    cbz x0, Lrb_null
    mov x25, x0
    bl Lstrlen
    mov x1, x0
    mov x0, x25
    bl _sqlu_atof
    cmp x1, #0
    b.le Lrb_malformed
    mov x1, x0
    mov x0, #V_FLOAT
    mov x2, #0
    JRET
6:  cmp w9, #JSONB_TEXT
    b.eq 61f
    cmp w9, #JSONB_TEXTRAW
    b.ne 7f
61: mov x0, #V_STR
    add x1, x24, x20
    add x1, x1, x22
    mov x2, x23
    JRET
7:  cmp w9, #JSONB_TEXT5
    b.hi 8f
    // TEXTJ / TEXT5: unescape
    mov x0, x23
    mov x1, x21
    bl _sqlu_alloc
    cbz x0, Lrb_null
    mov x25, x0                     // zOut
    add x26, x24, x20
    add x26, x26, x22               // z
    mov x27, #0                     // iIn
    mov x28, #0                     // iOut
71: cmp x27, x23
    b.hs 79f
    ldrb w9, [x26, x27]
    cmp w9, #C_BS
    b.eq 72f
    strb w9, [x25, x28]
    add x28, x28, #1
    add x27, x27, #1
    b 71b
72: add x0, x26, x27
    sub x1, x23, x27
    bl Lunescape_one
    add x27, x27, x0                // iIn += szEscape
    cmp x1, #0x7f
    b.hi 73f
    strb w1, [x25, x28]
    add x28, x28, #1
    b 71b
73: cmp x1, #0x7ff
    b.hi 74f
    lsr w9, w1, #6
    orr w9, w9, #0xc0
    strb w9, [x25, x28]
    add x28, x28, #1
    and w9, w1, #0x3f
    orr w9, w9, #0x80
    strb w9, [x25, x28]
    add x28, x28, #1
    b 71b
74: mov x9, #0x10000
    cmp x1, x9
    b.hs 75f
    lsr w9, w1, #12
    orr w9, w9, #0xe0
    strb w9, [x25, x28]
    add x28, x28, #1
    lsr w9, w1, #6
    and w9, w9, #0x3f
    orr w9, w9, #0x80
    strb w9, [x25, x28]
    add x28, x28, #1
    and w9, w1, #0x3f
    orr w9, w9, #0x80
    strb w9, [x25, x28]
    add x28, x28, #1
    b 71b
75: MOV64 x9, JSON_INVALID_CHAR
    cmp x1, x9
    b.eq 71b
    lsr w9, w1, #18
    orr w9, w9, #0xf0
    strb w9, [x25, x28]
    add x28, x28, #1
    lsr w9, w1, #12
    and w9, w9, #0x3f
    orr w9, w9, #0x80
    strb w9, [x25, x28]
    add x28, x28, #1
    lsr w9, w1, #6
    and w9, w9, #0x3f
    orr w9, w9, #0x80
    strb w9, [x25, x28]
    add x28, x28, #1
    and w9, w1, #0x3f
    orr w9, w9, #0x80
    strb w9, [x25, x28]
    add x28, x28, #1
    b 71b
79: strb wzr, [x25, x28]
    mov x0, #V_STR
    mov x1, x25
    mov x2, x28
    JRET
8:  cmp w9, #JSONB_OBJECT
    b.hi Lrb_malformed
    // ARRAY / OBJECT: jsonReturnTextJsonFromBlob
    mov x0, sp
    bl Ljp_zero
    add x9, x24, x20
    str x9, [sp, #JP_BLOB]
    add x9, x22, x23
    str x9, [sp, #JP_NBLOB]
    add x0, sp, #JP_SIZE
    mov x1, x21
    bl Ljs_init
    mov x0, sp
    mov x1, #0
    add x2, sp, #JP_SIZE
    bl Lblob_to_text
    add x0, sp, #JP_SIZE
    mov x1, #0
    bl Ljs_result
    JRET
Lrb_malformed:
    mov x0, x21
    bl Lmalformed
Lrb_null:
    mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
    JRET

// (t,a,b) Lreturn_parse(ctx, p) — jsonReturnParse (text + JSON subtype)
Lreturn_parse:
    ENTER
    sub sp, sp, #JS_SIZE
    mov x19, x0
    mov x20, x1
    ldr x9, [x20, #JP_OOM]
    cbz x9, 1f
    bl Lnomem
    mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
    JRET
1:  mov x0, sp
    mov x1, x19
    bl Ljs_init
    str xzr, [x20, #JP_DELTA]
    mov x0, x20
    mov x1, #0
    mov x2, sp
    bl Lblob_to_text
    mov x0, sp
    mov x1, #1
    bl Ljs_result
    JRET

// ===========================================================================
//  arguments
// ===========================================================================

// 0/1 Lfunc_arg_to_blob(ctx, slot*, p) — jsonFunctionArgToBlob (1 = error,
// reported)
Lfunc_arg_to_blob:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x0, x21
    bl Ljp_zero
    ldr x9, [x20]
    cmp x9, #V_BLOB
    b.eq 2f
    cmp x9, #V_STR
    b.eq 31f
    cmp x9, #V_JSON
    b.eq 3f
    cmp x9, #V_FLOAT
    b.eq 4f
    cmp x9, #V_INT
    b.eq 5f
    LA x9, l_jnullblob
    str x9, [x21, #JP_BLOB]
    mov x9, #1
    str x9, [x21, #JP_NBLOB]
    mov x0, #0
    JRET
2:  mov x0, x20
    bl Larg_might_be_binary
    cbz x0, 21f
    ldp x9, x10, [x20, #8]
    str x9, [x21, #JP_BLOB]
    str x10, [x21, #JP_NBLOB]
    b 8f
21: mov x0, x19
    LA x1, l_jblobval
    bl _sql_error
    mov x0, #1
    JRET
3:  ldp x22, x23, [x20, #8]         // JSON subtype: parsed
    mov x0, x22
    mov x1, x23
    mov x2, x19
    bl Ldup
    cbz x0, 9f
    str x0, [x21, #JP_JSON]
    str x23, [x21, #JP_NJSON]
    mov x0, x21
    mov x1, x19
    bl Lconvert_text_to_blob
    cbz x0, 8f
    mov x0, x19
    bl Lmalformed
    mov x0, x21
    bl Ljp_zero
    mov x0, #1
    JRET
31: ldp x22, x23, [x20, #8]         // other TEXT: a string
    mov x0, x21
    mov x1, #JSONB_TEXTRAW
    mov x2, x23
    mov x3, x22
    bl Lblob_append_node
    b 8f
4:  ldp x0, x1, [x20]
    ldr x2, [x20, #16]
    bl _sql_to_text
    mov x22, x1                     // z
    mov x23, x2                     // n
    ldrb w9, [x22]
    cmp w9, #'I'
    b.ne 41f
    mov x0, x21
    mov x1, #JSONB_FLOAT
    mov x2, #5
    LA x3, l_j9e999
    bl Lblob_append_node
    b 8f
41: cmp w9, #'-'
    b.ne 42f
    ldrb w9, [x22, #1]
    cmp w9, #'I'
    b.ne 42f
    mov x0, x21
    mov x1, #JSONB_FLOAT
    mov x2, #6
    LA x3, l_jm9e999
    bl Lblob_append_node
    b 8f
42: mov x0, x21
    mov x1, #JSONB_FLOAT
    mov x2, x23
    mov x3, x22
    bl Lblob_append_node
    b 8f
5:  ldp x0, x1, [x20]
    ldr x2, [x20, #16]
    bl _sql_to_text
    mov x3, x1
    mov x0, x21
    mov x1, #JSONB_INT
    bl Lblob_append_node
8:  ldr x9, [x21, #JP_OOM]
    cbnz x9, 9f
    mov x0, #0
    JRET
9:  mov x0, x19
    bl Lnomem
    mov x0, #1
    JRET

// p Lparse_func_arg(ctx, slot*, flgs) — jsonParseFuncArg: a JsonParse in
// the arena, or 0 (NULL argument, or an error that has been reported)
Lparse_func_arg:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    ldr x9, [x20]
    cbz x9, 8f                      // NULL
    mov x0, #JP_SIZE
    bl _arena_alloc
    cbz x0, 9f
    mov x22, x0
    bl Ljp_zero
    ldr x9, [x20]
    cmp x9, #V_BLOB
    b.ne 2f
    // jsonArgIsJsonb
    mov x0, x20
    bl Larg_might_be_binary
    cbz x0, 2f
    ldp x9, x10, [x20, #8]
    str x9, [x22, #JP_BLOB]
    str x10, [x22, #JP_NBLOB]
    tbz x21, #0, 7f
    mov x0, x22
    mov x1, #0
    bl Lblob_make_editable
    cbz x0, 9f
    b 7f
2:  mov x0, x20
    bl _sqlu_text
    mov x23, x1                     // nJson
    mov x2, x19
    bl Ldup
    cbz x0, 8f
    str x0, [x22, #JP_JSON]
    str x23, [x22, #JP_NJSON]
    cbz x23, 5f
    mov x0, x22
    mov x1, x19
    tbz x21, #1, 3f
    mov x1, #0
3:  bl Lconvert_text_to_blob
    cbz x0, 7f
    tbz x21, #1, 8f
    mov x9, #1
    str x9, [x22, #JP_NERR]
    b 7f
5:  tbz x21, #1, 6f
    mov x9, #1
    str x9, [x22, #JP_NERR]
    b 7f
6:  mov x0, x19
    bl Lmalformed
    b 8f
7:  mov x0, x22
    JRET
8:  mov x0, #0
    JRET
9:  mov x0, x19
    bl Lnomem
    mov x0, #0
    JRET

// 1/0 Lis_lookup_error(rc) — JSON_LOOKUP_ISERROR (leaf, flags hs = error)
.macro LOOKUP_ISERR reg, tmp
    mov w\tmp, #LOOKUP_PATHERROR
    cmp \reg, x\tmp
.endm

// ===========================================================================
//  scalar SQL functions
// ===========================================================================

// json(X) / json_remove(X, PATH, ...) — jsonRemoveFunc
FN _sqlf_json
FN _sqlf_json_remove
    ENTER
    mov x19, x0                     // argv
    mov x20, x1                     // argc
    mov x21, x2                     // ctx
    cmp x20, #1
    b.lt Lfn_null
    mov x0, x21
    mov x1, x19
    cmp x20, #1
    cset x2, gt                     // JSON_EDITABLE when there are paths
    bl Lparse_func_arg
    cbz x0, Lfn_null
    mov x22, x0                     // p
    mov x23, #1                     // i
1:  cmp x23, x20
    b.ge 5f
    mov x9, #24
    madd x0, x23, x9, x19
    mov x1, x21
    bl Lpath_text
    cbz x0, Lfn_null
    mov x24, x0                     // zPath
    ldrb w9, [x24]
    cmp w9, #'$'
    b.ne Lfn_badpath
    ldrb w9, [x24, #1]
    cbz w9, Lfn_null
    mov x9, #JEDIT_DEL
    str x9, [x22, #JP_EEDIT]
    str xzr, [x22, #JP_DELTA]
    mov x0, x22
    mov x1, #0
    add x2, x24, #1
    mov x3, #0
    bl Llookup_step
    LOOKUP_ISERR x0, 9
    b.lo 2f
    mov w9, #LOOKUP_NOTFOUND
    cmp x0, x9
    b.eq 2f
    mov w9, #LOOKUP_PATHERROR
    cmp x0, x9
    b.eq Lfn_badpath
    b Lfn_malformed
2:  add x23, x23, #1
    b 1b
5:  mov x0, x21
    mov x1, x22
    bl Lreturn_parse
    JRET

// shared exits of the scalar functions (ENTER frame; x21 = ctx, x24 = zPath)
Lfn_badpath:
    mov x0, x21
    mov x1, x24
    bl Lbad_path
    b Lfn_null
Lfn_malformed:
    mov x0, x21
    bl Lmalformed
Lfn_null:
    mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
    JRET

// json_array(...) — jsonArrayFunc
FN _sqlf_json_array
    ENTER
    sub sp, sp, #JS_SIZE
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x0, sp
    mov x1, x21
    bl Ljs_init
    mov x0, sp
    mov x1, #'['
    bl Ljs_char
    mov x22, #0
1:  cmp x22, x20
    b.ge 2f
    mov x0, sp
    bl Ljs_sep
    mov x9, #24
    madd x1, x22, x9, x19
    mov x0, sp
    bl Ljs_sqlvalue
    add x22, x22, #1
    b 1b
2:  mov x0, sp
    mov x1, #']'
    bl Ljs_char
    mov x0, sp
    mov x1, #1
    bl Ljs_result
    JRET

// json_quote(X) — jsonQuoteFunc
FN _sqlf_json_quote
    ENTER
    sub sp, sp, #JS_SIZE
    mov x19, x0
    mov x0, sp
    mov x1, x2
    bl Ljs_init
    mov x0, sp
    mov x1, x19
    bl Ljs_sqlvalue
    mov x0, sp
    mov x1, #1
    bl Ljs_result
    JRET

// json_object(NAME, VALUE, ...) — jsonObjectFunc
FN _sqlf_json_object
    ENTER
    sub sp, sp, #JS_SIZE
    mov x19, x0
    mov x20, x1
    mov x21, x2
    tbz x20, #0, 1f
    mov x0, x21
    LA x1, l_jobj_even
    bl _sql_error
    b Lfn_null
1:  mov x0, sp
    mov x1, x21
    bl Ljs_init
    mov x0, sp
    mov x1, #'{'
    bl Ljs_char
    mov x22, #0
2:  cmp x22, x20
    b.ge 3f
    mov x9, #24
    madd x23, x22, x9, x19          // argv[i]
    ldr x9, [x23]
    cmp x9, #V_STR
    b.eq 21f
    cmp x9, #V_JSON
    b.eq 21f
    mov x0, x21
    LA x1, l_jobj_text
    bl _sql_error
    b Lfn_null
21: mov x0, sp
    bl Ljs_sep
    ldp x1, x2, [x23, #8]
    cbnz x1, 22f
    LA x1, l_jnull
22: mov x0, sp
    bl Ljs_string
    mov x0, sp
    mov x1, #':'
    bl Ljs_char
    mov x0, sp
    add x1, x23, #24
    bl Ljs_sqlvalue
    add x22, x22, #2
    b 2b
3:  mov x0, sp
    mov x1, #'}'
    bl Ljs_char
    mov x0, sp
    mov x1, #1
    bl Ljs_result
    JRET

// json_array_length(J [, PATH]) — jsonArrayLengthFunc
FN _sqlf_json_array_length
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x0, x21
    mov x1, x19
    mov x2, #0
    bl Lparse_func_arg
    cbz x0, Lfn_null
    mov x22, x0
    mov x23, #0                     // i
    cmp x20, #2
    b.ne 5f
    add x0, x19, #24
    mov x1, x21
    bl Lpath_text
    cbz x0, Lfn_null
    mov x24, x0
    add x2, x24, #1
    ldrb w9, [x24]
    cmp w9, #'$'
    b.eq 1f
    LA x2, l_jat
1:  mov x0, x22
    mov x1, #0
    mov x3, #0
    bl Llookup_step
    mov x23, x0
    LOOKUP_ISERR x23, 9
    b.lo 5f
    mov w9, #LOOKUP_NOTFOUND
    cmp x23, x9
    b.eq Lfn_null
    mov w9, #LOOKUP_PATHERROR
    cmp x23, x9
    b.eq Lfn_badpath
    b Lfn_malformed
5:  mov x25, #0                     // cnt
    ldr x9, [x22, #JP_BLOB]
    ldrb w9, [x9, x23]
    and w9, w9, #0x0f
    cmp w9, #JSONB_ARRAY
    b.ne 6f
    mov x0, x22
    mov x1, x23
    bl Larray_count
    mov x25, x0
6:  mov x0, #V_INT
    mov x1, x25
    mov x2, #0
    JRET

// json_error_position(J) — jsonErrorFunc
FN _sqlf_json_error_position
    ENTER
    sub sp, sp, #JP_SIZE
    mov x19, x0
    mov x21, x2
    mov x0, sp
    bl Ljp_zero
    mov x0, x19
    bl Larg_might_be_binary
    cbz x0, 2f
    ldp x9, x10, [x19, #8]
    str x9, [sp, #JP_BLOB]
    str x10, [sp, #JP_NBLOB]
    mov x0, sp
    mov x1, #0
    mov x2, x10
    mov x3, #1
    bl Lvalidity_check
    mov x1, x0
    b 8f
2:  mov x0, x19
    bl _sqlu_text
    cbnz x2, Lfn_null
    mov x22, x1
    mov x2, x21
    bl Ldup
    cbz x0, Lfn_null
    str x0, [sp, #JP_JSON]
    str x22, [sp, #JP_NJSON]
    mov x0, sp
    mov x1, #0
    bl Lconvert_text_to_blob
    mov x1, #0
    cbz x0, 8f
    ldr x9, [sp, #JP_OOM]
    cbz x9, 3f
    mov x0, x21
    bl Lnomem
    b Lfn_null
3:  // byte offset iErr → 1-based character position
    ldr x10, [sp, #JP_JSON]
    ldr x11, [sp, #JP_IERR]
    mov x12, #0
4:  cmp x12, x11
    b.hs 5f
    ldrb w9, [x10, x12]
    cbz w9, 5f
    and w9, w9, #0xc0
    cmp w9, #0x80
    cinc x1, x1, ne
    add x12, x12, #1
    b 4b
5:  add x1, x1, #1
8:  mov x0, #V_INT
    mov x2, #0
    JRET

// json_type(J [, PATH]) — jsonTypeFunc
FN _sqlf_json_type
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x0, x21
    mov x1, x19
    mov x2, #0
    bl Lparse_func_arg
    cbz x0, Lfn_null
    mov x22, x0
    mov x23, #0
    cmp x20, #2
    b.ne 5f
    add x0, x19, #24
    mov x1, x21
    bl Lpath_text
    cbz x0, Lfn_null
    mov x24, x0
    ldrb w9, [x24]
    cmp w9, #'$'
    b.ne Lfn_badpath
    mov x0, x22
    mov x1, #0
    add x2, x24, #1
    mov x3, #0
    bl Llookup_step
    mov x23, x0
    LOOKUP_ISERR x23, 9
    b.lo 5f
    mov w9, #LOOKUP_NOTFOUND
    cmp x23, x9
    b.eq Lfn_null
    mov w9, #LOOKUP_PATHERROR
    cmp x23, x9
    b.eq Lfn_badpath
    b Lfn_malformed
5:  ldr x9, [x22, #JP_BLOB]
    ldrb w0, [x9, x23]
    and w0, w0, #0x0f
    bl Ltype_name
    JRET

// (V_STR, name, len) Ltype_name(eType) — jsonbType[] (leaf-ish)
Ltype_name:
    LA x9, l_jtypes
    add x1, x9, x0, lsl #3
    mov x2, #0
1:  cmp x2, #8
    b.hs 2f
    ldrb w9, [x1, x2]
    cbz w9, 2f
    add x2, x2, #1
    b 1b
2:  mov x0, #V_STR
    ret

// json_valid(J [, FLAGS]) — jsonValidFunc
FN _sqlf_json_valid
    ENTER
    sub sp, sp, #JP_SIZE
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, #1                     // flags
    mov x23, #0                     // res
    cmp x20, #2
    b.ne 1f
    ldp x0, x1, [x19, #24]
    ldr x2, [x19, #40]
    bl _sql_int
    sub x9, x0, #1
    cmp x9, #14
    b.ls 11f
    mov x0, x21
    LA x1, l_jvalid_flg
    bl _sql_error
    b Lfn_null
11: and x22, x0, #0x0f
1:  ldr x9, [x19]
    cbz x9, Lfn_null
    cmp x9, #V_BLOB
    b.ne 3f
    mov x0, x19
    bl Larg_might_be_binary
    cbz x0, 3f
    tbz x22, #2, 2f
    mov x23, #1
    b 8f
2:  tbz x22, #3, 8f
    mov x0, sp
    bl Ljp_zero
    ldp x9, x10, [x19, #8]
    str x9, [sp, #JP_BLOB]
    str x10, [sp, #JP_NBLOB]
    mov x0, sp
    mov x1, #0
    mov x2, x10
    mov x3, #1
    bl Lvalidity_check
    cmp x0, #0
    cset x23, eq
    b 8f
3:  tst x22, #3
    b.eq 8f
    mov x0, x21
    mov x1, x19
    mov x2, #JSON_KEEPERROR
    bl Lparse_func_arg
    cbz x0, 8f
    ldr x9, [x0, #JP_OOM]
    cbnz x9, 8f
    ldr x9, [x0, #JP_NERR]
    cbnz x9, 8f
    tbnz x22, #1, 4f
    ldr x9, [x0, #JP_NONSTD]
    cbnz x9, 8f
4:  mov x23, #1
8:  mov x0, #V_INT
    mov x1, x23
    mov x2, #0
    JRET

// json_extract(J, PATH, ...) / J -> PATH / J ->> PATH — jsonExtractFunc
FN _sqlf_json_extract
    mov x3, #0
    b Lextract
FN _sqlf_json_ptr
    mov x3, #JSON_JSON
    b Lextract
FN _sqlf_json_ptr2
    mov x3, #JSON_SQL
    b Lextract

// frame: [sp] jx (the array result), [sp+JS_SIZE] a scratch JsonString
Lextract:
    ENTER
    sub sp, sp, #(2 * JS_SIZE)
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x26, x3                     // flags
    cmp x20, #2
    b.lt Lfn_null
    mov x0, x21
    mov x1, x19
    mov x2, #0
    bl Lparse_func_arg
    cbz x0, Lfn_null
    mov x22, x0                     // p
    mov x0, sp
    mov x1, x21
    bl Ljs_init
    cmp x20, #2
    b.le 1f
    mov x0, sp
    mov x1, #'['
    bl Ljs_char
1:  mov x23, #1                     // i
Lex_loop:
    cmp x23, x20
    b.ge Lex_done
    mov x9, #24
    madd x0, x23, x9, x19
    mov x1, x21
    bl Lpath_text
    cbz x0, Lfn_null
    mov x24, x0                     // zPath
    bl Lstrlen
    mov x25, x0                     // nPath
    ldrb w9, [x24]
    cmp w9, #'$'
    b.ne 2f
    mov x0, x22
    mov x1, #0
    add x2, x24, #1
    mov x3, #0
    bl Llookup_step
    mov x27, x0
    b Lex_found
2:  tst x26, #JSON_ABPATH
    b.eq Lfn_badpath
    add x0, sp, #JS_SIZE
    mov x1, x21
    bl Ljs_init
    // all digits?
    mov x9, #0
3:  cmp x9, x25
    b.hs 4f
    ldrb w10, [x24, x9]
    ISDIGIT w10, w11
    b.hi 5f
    add x9, x9, #1
    b 3b
4:  add x0, sp, #JS_SIZE
    mov x1, #'['
    bl Ljs_char
    add x0, sp, #JS_SIZE
    mov x1, x24
    mov x2, x25
    bl Ljs_raw
    add x0, sp, #JS_SIZE
    mov x1, #']'
    bl Ljs_char
    b 9f
5:  // all alphanumerics / underscores?
    mov x9, #0
    LA x15, l_jctype
6:  cmp x9, x25
    b.hs 7f
    ldrb w10, [x24, x9]
    add x9, x9, #1
    cmp w10, #'_'
    b.eq 6b
    ldrb w11, [x15, x10]
    tst w11, #6
    b.ne 6b
    b 8f
7:  add x0, sp, #JS_SIZE
    mov x1, #'.'
    bl Ljs_char
    add x0, sp, #JS_SIZE
    mov x1, x24
    mov x2, x25
    bl Ljs_raw
    b 9f
8:  ldrb w9, [x24]
    cmp w9, #'['
    b.ne 81f
    cmp x25, #3
    b.lo 81f
    sub x9, x25, #1
    ldrb w9, [x24, x9]
    cmp w9, #']'
    b.ne 81f
    add x0, sp, #JS_SIZE
    mov x1, x24
    mov x2, x25
    bl Ljs_raw
    b 9f
81: add x0, sp, #JS_SIZE
    LA x1, l_jdq_dot
    mov x2, #2
    bl Ljs_raw
    add x0, sp, #JS_SIZE
    mov x1, x24
    mov x2, x25
    bl Ljs_raw
    add x0, sp, #JS_SIZE
    mov x1, #C_DQ
    bl Ljs_char
9:  add x0, sp, #JS_SIZE
    mov x1, #0
    bl Ljs_char                     // jsonStringTerminate
    ldr x9, [sp, #JS_SIZE + JS_ERR]
    cbnz x9, Lfn_null
    mov x0, x22
    mov x1, #0
    ldr x2, [sp, #JS_SIZE + JS_BUF]
    mov x3, #0
    bl Llookup_step
    mov x27, x0
Lex_found:
    ldr x9, [x22, #JP_NBLOB]
    cmp x27, x9
    b.hs Lex_err
    cmp x20, #2
    b.ne 3f
    tst x26, #JSON_JSON
    b.eq 2f
    add x0, sp, #JS_SIZE
    mov x1, x21
    bl Ljs_init
    mov x0, x22
    mov x1, x27
    add x2, sp, #JS_SIZE
    bl Lblob_to_text
    add x0, sp, #JS_SIZE
    mov x1, #1
    bl Ljs_result
    JRET
2:  mov x0, x22
    mov x1, x27
    mov x2, x21
    bl Lreturn_from_blob
    tst x26, #JSON_SQL
    b.ne 21f
    cmp x0, #V_STR
    b.ne 21f
    ldr x9, [x22, #JP_BLOB]
    ldrb w9, [x9, x27]
    and w9, w9, #0x0f
    cmp w9, #JSONB_ARRAY
    b.lo 21f
    mov x0, #V_JSON                 // an array / object: the JSON subtype
21: JRET
3:  mov x0, sp
    bl Ljs_sep
    mov x0, x22
    mov x1, x27
    mov x2, sp
    bl Lblob_to_text
    b Lex_next
Lex_err:
    mov w9, #LOOKUP_NOTFOUND
    cmp x27, x9
    b.ne 1f
    cmp x20, #2
    b.eq Lfn_null
    mov x0, sp
    bl Ljs_sep
    mov x0, sp
    LA x1, l_jnull
    mov x2, #4
    bl Ljs_raw
    b Lex_next
1:  mov w9, #LOOKUP_ERROR
    cmp x27, x9
    b.eq Lfn_malformed
    b Lfn_badpath
Lex_next:
    add x23, x23, #1
    b Lex_loop
Lex_done:
    mov x0, sp
    mov x1, #']'
    bl Ljs_char
    mov x0, sp
    mov x1, #1
    bl Ljs_result
    JRET

// json_insert / json_replace / json_set (J, PATH, VALUE, ...) —
// jsonSetFunc / jsonReplaceFunc → jsonInsertIntoBlob
FN _sqlf_json_insert
    mov x3, #JEDIT_INS
    LA x4, l_jodd_ins
    b Linsert
FN _sqlf_json_replace
    mov x3, #JEDIT_REPL
    LA x4, l_jodd_rep
    b Linsert
FN _sqlf_json_set
    mov x3, #JEDIT_SET
    LA x4, l_jodd_set
    b Linsert

// frame: [sp] JsonParse ax
Linsert:
    ENTER
    sub sp, sp, #JP_SIZE
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x25, x3                     // eEdit
    cmp x20, #1
    b.lt Lfn_null
    tbnz x20, #0, 1f
    mov x0, x21
    mov x1, x4
    bl _sql_error
    b Lfn_null
1:  mov x0, x21
    mov x1, x19
    cmp x20, #1
    cset x2, ne                     // JSON_EDITABLE
    bl Lparse_func_arg
    cbz x0, Lfn_null
    mov x22, x0                     // p
    mov x26, #0                     // rc
    mov x23, #1                     // i
2:  sub x9, x20, #1
    cmp x23, x9
    b.ge 8f
    mov x9, #24
    madd x27, x23, x9, x19          // argv[i]
    ldr x9, [x27]
    cbz x9, 7f
    mov x0, x27
    mov x1, x21
    bl Lpath_text
    cbz x0, 9f
    mov x24, x0
    ldrb w9, [x24]
    cmp w9, #'$'
    b.ne Lins_patherr
    mov x0, x21
    add x1, x27, #24
    mov x2, sp
    bl Lfunc_arg_to_blob
    cbnz x0, Lfn_null
    ldrb w9, [x24, #1]
    cbnz w9, 3f
    cmp x25, #JEDIT_INS
    b.eq 21f
    mov x0, x22
    mov x1, #0
    ldr x2, [x22, #JP_NBLOB]
    ldr x3, [sp, #JP_BLOB]
    ldr x4, [sp, #JP_NBLOB]
    bl Lblob_edit
21: mov x26, #0
    b 4f
3:  str x25, [x22, #JP_EEDIT]
    ldr x9, [sp, #JP_NBLOB]
    str x9, [x22, #JP_NINS]
    ldr x9, [sp, #JP_BLOB]
    str x9, [x22, #JP_AINS]
    str xzr, [x22, #JP_DELTA]
    mov x0, x22
    mov x1, #0
    add x2, x24, #1
    mov x3, #0
    bl Llookup_step
    mov x26, x0
4:  mov w9, #LOOKUP_NOTFOUND
    cmp x26, x9
    b.eq 7f
    LOOKUP_ISERR x26, 9
    b.hs Lins_patherr
7:  add x23, x23, #2
    b 2b
8:  mov x0, x21
    mov x1, x22
    bl Lreturn_parse
    JRET
9:  mov x0, x21
    bl Lnomem
    b Lfn_null
Lins_patherr:
    mov w9, #LOOKUP_ERROR
    cmp x26, x9
    b.eq Lfn_malformed
    b Lfn_badpath

// json_patch(T, P) — jsonPatchFunc
FN _sqlf_json_patch
    ENTER
    mov x19, x0
    mov x21, x2
    mov x0, x21
    mov x1, x19
    mov x2, #JSON_EDITABLE
    bl Lparse_func_arg
    cbz x0, Lfn_null
    mov x22, x0
    mov x0, x21
    add x1, x19, #24
    mov x2, #0
    bl Lparse_func_arg
    cbz x0, Lfn_null
    mov x2, x0
    mov x0, x22
    mov x1, #0
    mov x3, #0
    bl Lmerge_patch
    cbz x0, 1f
    cmp x0, #JSON_MERGE_OOM
    b.ne Lfn_malformed
    mov x0, x21
    bl Lnomem
    b Lfn_null
1:  mov x0, x21
    mov x1, x22
    bl Lreturn_parse
    JRET

// ===========================================================================
//  json_patch: RFC-7396 MergePatch on two JSONB blobs
// ===========================================================================

// locals of Lmerge_patch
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

// rc Lmerge_patch(pTarget, iTarget, pPatch, iPatch) — jsonMergePatch
Lmerge_patch:
    ENTER
    sub sp, sp, #MP_FRAME
    mov x19, x0                     // pTarget
    mov x20, x1                     // iTarget
    mov x21, x2                     // pPatch
    mov x22, x3                     // iPatch
    ldr x9, [x21, #JP_BLOB]
    ldrb w9, [x9, x22]
    and w9, w9, #0x0f
    cmp w9, #JSONB_OBJECT
    b.eq 1f
    // line 02-03: the patch replaces the target
    mov x0, x21
    mov x1, x22
    bl Lpayload_size
    add x23, x0, x1                 // szPatch
    mov x0, x19
    mov x1, x20
    bl Lpayload_size
    add x2, x0, x1                  // szTarget
    mov x0, x19
    mov x1, x20
    ldr x3, [x21, #JP_BLOB]
    add x3, x3, x22
    mov x4, x23
    bl Lblob_edit
    b Lmp_ret
1:  ldr x9, [x19, #JP_BLOB]
    ldrb w9, [x9, x20]
    and w9, w9, #0x0f
    cmp w9, #JSONB_OBJECT
    b.eq 2f
    // line 05-06: Target = {}
    mov x0, x19
    mov x1, x20
    bl Lpayload_size
    mov x2, x1
    add x1, x20, x0
    mov x0, x19
    mov x3, #0
    mov x4, #0
    bl Lblob_edit
    ldr x9, [x19, #JP_BLOB]
    ldrb w10, [x9, x20]
    and w10, w10, #0xf0
    orr w10, w10, #JSONB_OBJECT
    strb w10, [x9, x20]
2:  mov x0, x21
    mov x1, x22
    bl Lpayload_size
    cbz x0, Lmp_badpatch
    add x23, x22, x0                // iPCursor
    add x9, x23, x1
    str x9, [sp, #MP_IPEND]
    mov x0, x19
    mov x1, x20
    bl Lpayload_size
    cbz x0, Lmp_badtarget
    add x9, x20, x0
    str x9, [sp, #MP_ITSTART]
    add x9, x9, x1
    str x9, [sp, #MP_ITENDBE]
Lmp_loop:                           // line 07
    ldr x9, [sp, #MP_IPEND]
    cmp x23, x9
    b.hs Lmp_done
    str x23, [sp, #MP_IPLABEL]
    ldr x9, [x21, #JP_BLOB]
    ldrb w9, [x9, x23]
    and w9, w9, #0x0f
    cmp w9, #JSONB_TEXT
    b.lo Lmp_badpatch
    cmp w9, #JSONB_TEXTRAW
    b.hi Lmp_badpatch
    str x9, [sp, #MP_EPLABEL]
    mov x0, x21
    mov x1, x23
    bl Lpayload_size
    cbz x0, Lmp_badpatch
    stp x0, x1, [sp, #MP_NPLABEL]
    add x24, x23, x0
    add x24, x24, x1                // iPValue
    ldr x9, [sp, #MP_IPEND]
    cmp x24, x9
    b.hs Lmp_badpatch
    str x24, [sp, #MP_IPVALUE]
    mov x0, x21
    mov x1, x24
    bl Lpayload_size
    cbz x0, Lmp_badpatch
    stp x0, x1, [sp, #MP_NPVALUE]
    add x23, x24, x0
    add x23, x23, x1                // iPCursor
    ldr x9, [sp, #MP_IPEND]
    cmp x23, x9
    b.hi Lmp_badpatch
    ldr x25, [sp, #MP_ITSTART]      // iTCursor
    ldr x9, [sp, #MP_ITENDBE]
    ldr x10, [x19, #JP_DELTA]
    add x9, x9, x10
    and x9, x9, #0xffffffff
    str x9, [sp, #MP_ITEND]
3:  ldr x9, [sp, #MP_ITEND]
    cmp x25, x9
    b.hs 5f
    str x25, [sp, #MP_ITLABEL]
    ldr x9, [x19, #JP_BLOB]
    ldrb w9, [x9, x25]
    and w9, w9, #0x0f
    cmp w9, #JSONB_TEXT
    b.lo Lmp_badtarget
    cmp w9, #JSONB_TEXTRAW
    b.hi Lmp_badtarget
    str x9, [sp, #MP_ETLABEL]
    mov x0, x19
    mov x1, x25
    bl Lpayload_size
    cbz x0, Lmp_badtarget
    stp x0, x1, [sp, #MP_NTLABEL]
    add x26, x25, x0
    add x26, x26, x1                // iTValue
    ldr x9, [sp, #MP_ITEND]
    cmp x26, x9
    b.hs Lmp_badtarget
    str x26, [sp, #MP_ITVALUE]
    mov x0, x19
    mov x1, x26
    bl Lpayload_size
    cbz x0, Lmp_badtarget
    stp x0, x1, [sp, #MP_NTVALUE]
    add x9, x26, x0
    add x9, x9, x1
    ldr x10, [sp, #MP_ITEND]
    cmp x9, x10
    b.hi Lmp_badtarget
    // isEqual = jsonLabelCompare(patch label, target label)
    ldr x9, [x21, #JP_BLOB]
    ldr x10, [sp, #MP_IPLABEL]
    ldp x11, x1, [sp, #MP_NPLABEL]
    add x0, x9, x10
    add x0, x0, x11
    ldr x12, [sp, #MP_EPLABEL]
    cmp x12, #JSONB_TEXT
    mov x13, #JSONB_TEXTRAW
    ccmp x12, x13, #4, ne
    cset x2, eq
    ldr x9, [x19, #JP_BLOB]
    ldp x11, x4, [sp, #MP_NTLABEL]
    add x3, x9, x25
    add x3, x3, x11
    ldr x12, [sp, #MP_ETLABEL]
    cmp x12, #JSONB_TEXT
    ccmp x12, x13, #4, ne
    cset x5, eq
    bl Llabel_compare
    cbnz x0, 5f
    ldp x9, x10, [sp, #MP_NTVALUE]
    ldr x25, [sp, #MP_ITVALUE]
    add x25, x25, x9
    add x25, x25, x10
    b 3b
5:  ldr x24, [sp, #MP_IPVALUE]
    ldr x9, [x21, #JP_BLOB]
    ldrb w27, [x9, x24]
    and w27, w27, #0x0f             // x
    ldr x9, [sp, #MP_ITEND]
    cmp x25, x9
    b.hs 7f
    // line 08: the name exists in the target
    cbnz w27, 6f
    // line 09-10: remove it
    mov x0, x19
    ldr x1, [sp, #MP_ITLABEL]
    ldp x9, x10, [sp, #MP_NTLABEL]
    add x2, x9, x10
    ldp x9, x10, [sp, #MP_NTVALUE]
    add x2, x2, x9
    add x2, x2, x10
    mov x3, #0
    mov x4, #0
    bl Lblob_edit
    ldr x9, [x19, #JP_OOM]
    cbnz x9, Lmp_oom
    b Lmp_loop
6:  // line 12: Target[name] = MergePatch(Target[Name], Value)
    ldr x28, [x19, #JP_DELTA]
    str xzr, [x19, #JP_DELTA]
    mov x0, x19
    ldr x1, [sp, #MP_ITVALUE]
    mov x2, x21
    mov x3, x24
    bl Lmerge_patch
    cbnz x0, Lmp_rc
    ldr x9, [x19, #JP_DELTA]
    add x9, x9, x28
    str x9, [x19, #JP_DELTA]
    b Lmp_loop
7:  cbz w27, Lmp_loop               // line 13: not found and not null
    ldp x9, x10, [sp, #MP_NPLABEL]
    add x26, x9, x10                // szNew
    ldr x28, [sp, #MP_ITEND]
    cmp w27, #JSONB_OBJECT
    b.eq 8f
    // line 15: Target[name] = Value
    ldp x9, x10, [sp, #MP_NPVALUE]
    add x4, x9, x10
    add x4, x4, x26
    mov x0, x19
    mov x1, x28
    mov x2, #0
    mov x3, #0
    bl Lblob_edit
    ldr x9, [x19, #JP_OOM]
    cbnz x9, Lmp_oom
    ldr x9, [x19, #JP_BLOB]
    add x0, x9, x28
    ldr x9, [x21, #JP_BLOB]
    ldr x10, [sp, #MP_IPLABEL]
    add x1, x9, x10
    mov x2, x26
    bl Lmemcpy
    ldr x9, [x19, #JP_BLOB]
    add x0, x9, x28
    add x0, x0, x26
    ldr x9, [x21, #JP_BLOB]
    add x1, x9, x24
    ldp x9, x10, [sp, #MP_NPVALUE]
    add x2, x9, x10
    bl Lmemcpy
    b Lmp_loop
8:  // line 17: Target[name] = MergePatch('{}', value)
    mov x0, x19
    mov x1, x28
    mov x2, #0
    mov x3, #0
    add x4, x26, #1
    bl Lblob_edit
    ldr x9, [x19, #JP_OOM]
    cbnz x9, Lmp_oom
    ldr x9, [x19, #JP_BLOB]
    add x0, x9, x28
    ldr x9, [x21, #JP_BLOB]
    ldr x10, [sp, #MP_IPLABEL]
    add x1, x9, x10
    mov x2, x26
    bl Lmemcpy
    ldr x9, [x19, #JP_BLOB]
    add x10, x28, x26
    strb wzr, [x9, x10]
    ldr x27, [x19, #JP_DELTA]
    str xzr, [x19, #JP_DELTA]
    mov x0, x19
    add x1, x28, x26
    mov x2, x21
    mov x3, x24
    bl Lmerge_patch
    cbnz x0, Lmp_rc
    ldr x9, [x19, #JP_DELTA]
    add x9, x9, x27
    str x9, [x19, #JP_DELTA]
    b Lmp_loop
Lmp_done:
    ldr x9, [x19, #JP_DELTA]
    cbz x9, Lmp_ret
    mov x0, x19
    mov x1, x20
    bl Lafter_edit
Lmp_ret:
    ldr x9, [x19, #JP_OOM]
    mov x0, #JSON_MERGE_OK
    cbz x9, Lmp_rc
Lmp_oom:
    mov x0, #JSON_MERGE_OOM
    b Lmp_rc
Lmp_badpatch:
    mov x0, #JSON_MERGE_BADPATCH
    b Lmp_rc
Lmp_badtarget:
    mov x0, #JSON_MERGE_BADTARGET
Lmp_rc:
    JRET

// ===========================================================================
//  aggregates: json_group_array(V), json_group_object(N, V)
//  state = a JsonString (JS_SIZE bytes)
// ===========================================================================

// x0 _sqlf_json_group_array_step(state, argv, argc, ctx) — jsonArrayStep
FN _sqlf_json_group_array_step
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x3
    ldr x9, [x19, #JS_INIT]
    cbnz x9, 1f
    mov x1, x21
    bl Ljs_init
    mov x0, x19
    mov x1, #'['
    bl Ljs_char
    b 2f
1:  ldr x9, [x19, #JS_USED]
    cmp x9, #1
    b.ls 2f
    mov x0, x19
    mov x1, #','
    bl Ljs_char
2:  str x21, [x19, #JS_CTX]
    mov x0, x19
    mov x1, x20
    bl Ljs_sqlvalue
    mov x0, #0
    JRET

// x0 _sqlf_json_group_object_step(state, argv, argc, ctx) — jsonObjectStep
FN _sqlf_json_group_object_step
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x3
    ldr x9, [x19, #JS_INIT]
    cbnz x9, 1f
    mov x1, x21
    bl Ljs_init
    mov x0, x19
    mov x1, #'{'
    bl Ljs_char
    b 2f
1:  ldr x9, [x19, #JS_USED]
    cmp x9, #1
    b.ls 2f
    mov x0, x19
    mov x1, #','
    bl Ljs_char
2:  str x21, [x19, #JS_CTX]
    // the label: sqlite3_value_text up to its first NUL (0 for NULL)
    mov x0, x20
    bl _sqlu_text
    mov x22, #0
    cbnz x2, 4f
    mov x22, x0
    cbnz x22, 3f
    LA x22, l_jnull
3:  mov x9, #0
31: cmp x9, x1
    b.hs 32f
    ldrb w10, [x22, x9]
    cbz w10, 32f
    add x9, x9, #1
    b 31b
32: mov x2, x9
4:  mov x0, x19
    mov x1, x22
    bl Ljs_string
    mov x0, x19
    mov x1, #':'
    bl Ljs_char
    mov x0, x19
    add x1, x20, #24
    bl Ljs_sqlvalue
    mov x0, #0
    JRET

// (t,a,b) _sqlf_json_group_array_final(state, ctx) — jsonArrayCompute
FN _sqlf_json_group_array_final
    mov x2, #']'
    LA x3, l_jempty_arr
    b Lgroup_final
// (t,a,b) _sqlf_json_group_object_final(state, ctx) — jsonObjectCompute
FN _sqlf_json_group_object_final
    mov x2, #'}'
    LA x3, l_jempty_obj
Lgroup_final:
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x9, [x19, #JS_INIT]
    cbnz x9, 1f
    // no rows: "[]" / "{}"
    mov x1, x3
    mov x0, #V_JSON
    mov x2, #2
    JRET
1:  str x20, [x19, #JS_CTX]
    mov x1, x2
    mov x0, x19
    bl Ljs_char
    mov x0, x19
    mov x1, #1
    bl Ljs_result
    JRET
9:  mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
    JRET

// ===========================================================================
//  json_each / json_tree: the cursor is run to the end and its rows are
//  materialized into a ROWSET (columns key, value, type, atom, id, parent,
//  fullkey, path; the hidden json / root columns are not exposed)
// ===========================================================================

// JsonEachCursor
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

// JsonParent
.equ PA_IHEAD,  0
.equ PA_IVALUE, 8
.equ PA_IEND,   16
.equ PA_NPATH,  24
.equ PA_IKEY,   32
.equ PA_SIZE,   40

// i Lec_skip_label(c) — jsonSkipLabel
Lec_skip_label:
    ldr x9, [x0, #EC_ETYPE]
    cmp x9, #JSONB_OBJECT
    b.ne 1f
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x0, [sp, #16]
    ldr x1, [x0, #EC_I]
    add x0, x0, #EC_PARSE
    bl Lpayload_size
    ldr x9, [sp, #16]
    ldr x9, [x9, #EC_I]
    add x0, x0, x1
    add x0, x0, x9
    ldp x29, x30, [sp], #32
    ret
1:  ldr x0, [x0, #EC_I]
    ret

// Lec_path_name(c) — jsonAppendPathName
Lec_path_name:
    ENTER
    sub sp, sp, #32
    mov x19, x0
    add x20, x19, #EC_PATH
    ldr x9, [x19, #EC_ETYPE]
    cmp x9, #JSONB_ARRAY
    b.ne 2f
    ldr x9, [x19, #EC_NPARENT]
    sub x9, x9, #1
    mov x10, #PA_SIZE
    ldr x11, [x19, #EC_APARENT]
    madd x9, x9, x10, x11
    ldr x1, [x9, #PA_IKEY]
    mov w10, #'['
    strb w10, [sp]
    add x0, sp, #1
    bl Li64_dec
    mov w10, #']'
    strb w10, [x0], #1
    mov x2, x0
    mov x1, sp
    sub x2, x2, x1
    mov x0, x20
    bl Ljs_raw
    JRET
2:  add x0, x19, #EC_PARSE
    ldr x1, [x19, #EC_I]
    bl Lpayload_size
    ldr x9, [x19, #EC_I]
    add x9, x9, x0
    ldr x10, [x19, #EC_PARSE + JP_BLOB]
    add x21, x10, x9                // z
    mov x22, x1                     // sz
    // %.*s stops at a NUL
    mov x23, #0
3:  cmp x23, x22
    b.hs 4f
    ldrb w9, [x21, x23]
    cbz w9, 4f
    add x23, x23, #1
    b 3b
4:  mov x24, #1                     // needQuote
    cbz x22, 6f
    LA x15, l_jctype
    ldrb w9, [x21]
    ldrb w9, [x15, x9]
    tbz w9, #1, 6f
    mov x9, #0
5:  cmp x9, x22
    b.hs 51f
    ldrb w10, [x21, x9]
    ldrb w10, [x15, x10]
    tst w10, #6
    b.eq 6f
    add x9, x9, #1
    b 5b
51: mov x24, #0
6:  cbz x24, 7f
    mov x0, x20
    LA x1, l_jdq_dot
    mov x2, #2
    bl Ljs_raw
    mov x0, x20
    mov x1, x21
    mov x2, x23
    bl Ljs_raw
    mov x0, x20
    mov x1, #C_DQ
    bl Ljs_char
    JRET
7:  mov x0, x20
    mov x1, #'.'
    bl Ljs_char
    mov x0, x20
    mov x1, x21
    mov x2, x23
    bl Ljs_raw
    JRET

// 0/1 Lec_next(c) — jsonEachNext (1 = out of memory)
Lec_next:
    ENTER
    mov x19, x0
    add x20, x19, #EC_PARSE
    ldr x9, [x19, #EC_REC]
    cbz x9, 50f
    mov x21, #0                     // levelChange
    bl Lec_skip_label
    mov x22, x0                     // i
    ldr x9, [x20, #JP_BLOB]
    ldrb w23, [x9, x22]
    and w23, w23, #0x0f             // x
    mov x0, x20
    mov x1, x22
    bl Lpayload_size
    mov x24, x0                     // n
    mov x25, x1                     // sz
    cmp w23, #JSONB_OBJECT
    b.eq 1f
    cmp w23, #JSONB_ARRAY
    b.ne 4f
1:  ldr x9, [x19, #EC_NPARENT]
    ldr x10, [x19, #EC_NPALLOC]
    cmp x9, x10
    b.lo 2f
    lsl x26, x10, #1
    add x26, x26, #3                // nNew
    mov x9, #PA_SIZE
    mul x0, x26, x9
    bl _arena_alloc
    cbz x0, 9f
    mov x27, x0
    ldr x1, [x19, #EC_APARENT]
    ldr x2, [x19, #EC_NPARENT]
    mov x9, #PA_SIZE
    mul x2, x2, x9
    cbz x1, 11f
    bl Lmemcpy
11: str x27, [x19, #EC_APARENT]
    str x26, [x19, #EC_NPALLOC]
2:  mov x21, #1
    ldr x9, [x19, #EC_NPARENT]
    mov x10, #PA_SIZE
    ldr x11, [x19, #EC_APARENT]
    madd x26, x9, x10, x11          // pParent
    ldr x9, [x19, #EC_I]
    str x9, [x26, #PA_IHEAD]
    str x22, [x26, #PA_IVALUE]
    add x9, x22, x24
    add x9, x9, x25
    str x9, [x26, #PA_IEND]
    mov x9, #-1
    str x9, [x26, #PA_IKEY]
    ldr x9, [x19, #EC_PATH + JS_USED]
    str x9, [x26, #PA_NPATH]
    ldr x9, [x19, #EC_ETYPE]
    cbz x9, 3f
    ldr x9, [x19, #EC_NPARENT]
    cbz x9, 3f
    mov x0, x19
    bl Lec_path_name
3:  ldr x9, [x19, #EC_NPARENT]
    add x9, x9, #1
    str x9, [x19, #EC_NPARENT]
    add x9, x22, x24
    str x9, [x19, #EC_I]
    b 5f
4:  add x9, x22, x24
    add x9, x9, x25
    str x9, [x19, #EC_I]
5:  ldr x9, [x19, #EC_NPARENT]
    cbz x9, 6f
    sub x9, x9, #1
    mov x10, #PA_SIZE
    ldr x11, [x19, #EC_APARENT]
    madd x12, x9, x10, x11
    ldr x13, [x12, #PA_IEND]
    ldr x14, [x19, #EC_I]
    cmp x14, x13
    b.lo 6f
    str x9, [x19, #EC_NPARENT]
    ldr x13, [x12, #PA_NPATH]
    str x13, [x19, #EC_PATH + JS_USED]
    mov x21, #1
    b 5b
6:  cbz x21, 60f
    ldr x9, [x19, #EC_NPARENT]
    mov x10, #0
    cbz x9, 61f
    sub x9, x9, #1
    mov x11, #PA_SIZE
    ldr x12, [x19, #EC_APARENT]
    madd x12, x9, x11, x12
    ldr x13, [x12, #PA_IVALUE]
    ldr x14, [x20, #JP_BLOB]
    ldrb w10, [x14, x13]
    and w10, w10, #0x0f
61: str x10, [x19, #EC_ETYPE]
    b 60f
50: mov x0, x19
    bl Lec_skip_label
    mov x22, x0
    mov x0, x20
    mov x1, x22
    bl Lpayload_size
    add x9, x22, x0
    add x9, x9, x1
    str x9, [x19, #EC_I]
60: ldr x9, [x19, #EC_ETYPE]
    cmp x9, #JSONB_ARRAY
    b.ne 62f
    ldr x9, [x19, #EC_NPARENT]
    cbz x9, 62f
    sub x9, x9, #1
    mov x10, #PA_SIZE
    ldr x11, [x19, #EC_APARENT]
    madd x12, x9, x10, x11
    ldr x13, [x12, #PA_IKEY]
    add x13, x13, #1
    str x13, [x12, #PA_IKEY]
62: ldr x9, [x19, #EC_ROWID]
    add x9, x9, #1
    str x9, [x19, #EC_ROWID]
    mov x0, #0
    JRET
9:  mov x0, #1
    JRET

// n Lec_path_length(c) — jsonEachPathLength
Lec_path_length:
    ENTER
    mov x19, x0
    ldr x20, [x19, #EC_PATH + JS_USED]      // n
    ldr x21, [x19, #EC_PATH + JS_BUF]       // z
    ldr x9, [x19, #EC_ROWID]
    cbnz x9, 9f
    ldr x9, [x19, #EC_REC]
    cbz x9, 9f
    cmp x20, #2
    b.lo 9f
1:  cmp x20, #1
    b.ls 9f
    sub x20, x20, #1
    ldrb w22, [x21, x20]
    cmp w22, #'['
    b.eq 2f
    cmp w22, #'.'
    b.ne 1b
2:  strb wzr, [x21, x20]
    add x0, x19, #EC_PARSE
    mov x1, #0
    add x2, x21, #1
    mov x3, #0
    bl Llookup_step
    strb w22, [x21, x20]
    LOOKUP_ISERR x0, 9
    b.hs 1b
    mov x23, x0
    mov x1, x0
    add x0, x19, #EC_PARSE
    bl Lpayload_size
    add x0, x0, x23
    ldr x9, [x19, #EC_I]
    cmp x0, x9
    b.ne 1b
9:  mov x0, x20
    JRET

// (t,a,b) Lcopy_text(ptr, len, ctx) — an arena copy as V_STR (TRANSIENT)
Lcopy_text:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x0, x1
    mov x1, x2
    bl _sqlu_alloc
    cbz x0, 8f
    mov x21, x0
    mov x1, x19
    mov x2, x20
    bl Lmemcpy
    mov x0, #V_STR
    mov x1, x21
    mov x2, x20
    JRET
8:  mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
    JRET

// Lec_columns(c, slots*, ctx) — jsonEachColumn for every column of the row
Lec_columns:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    add x22, x19, #EC_PARSE
    // --- key
    ldr x9, [x19, #EC_NPARENT]
    cbnz x9, 5f
    ldr x9, [x19, #EC_NROOT]
    cmp x9, #1
    b.eq 10f
    mov x0, x19
    bl Lec_path_length
    mov x23, x0                     // j
    ldr x9, [x19, #EC_NROOT]
    subs x24, x9, x23               // n
    b.eq 10f
    ldr x25, [x19, #EC_PATH + JS_BUF]
    add x25, x25, x23               // &zBuf[j]
    ldrb w9, [x25]
    cmp w9, #'['
    b.ne 2f
    add x0, x25, #1
    sub x1, x24, #1
    bl Latoi64
    mov x1, x0
    mov x0, #V_INT
    b 8f
2:  ldrb w9, [x25, #1]
    cmp w9, #C_DQ
    b.ne 3f
    add x0, x25, #2
    sub x1, x24, #3
    b 4f
3:  add x0, x25, #1
    sub x1, x24, #1
4:  mov x2, x21
    bl Lcopy_text
    b 8f
5:  ldr x9, [x19, #EC_ETYPE]
    cmp x9, #JSONB_OBJECT
    b.ne 6f
    mov x0, x22
    ldr x1, [x19, #EC_I]
    mov x2, x21
    bl Lreturn_from_blob
    b 8f
6:  ldr x9, [x19, #EC_NPARENT]
    sub x9, x9, #1
    mov x10, #PA_SIZE
    ldr x11, [x19, #EC_APARENT]
    madd x9, x9, x10, x11
    ldr x1, [x9, #PA_IKEY]
    mov x0, #V_INT
8:  stp x0, x1, [x20]
    str x2, [x20, #16]
10: // --- value
    mov x0, x19
    bl Lec_skip_label
    mov x23, x0                     // i (the value)
    mov x0, x22
    mov x1, x23
    mov x2, x21
    bl Lreturn_from_blob
    ldr x9, [x22, #JP_BLOB]
    ldrb w24, [x9, x23]
    and w24, w24, #0x0f             // its type
    cmp w24, #JSONB_ARRAY
    b.lo 11f
    cmp x0, #V_STR
    b.ne 11f
    mov x0, #V_JSON                 // an array / object: the JSON subtype
11: stp x0, x1, [x20, #24]
    str x2, [x20, #40]
    // --- type
    mov x0, x24
    bl Ltype_name
    stp x0, x1, [x20, #48]
    str x2, [x20, #64]
    // --- atom
    cmp w24, #JSONB_ARRAY
    b.hs 12f
    mov x0, x22
    mov x1, x23
    mov x2, x21
    bl Lreturn_from_blob
    stp x0, x1, [x20, #72]
    str x2, [x20, #88]
12: // --- id
    mov x9, #V_INT
    ldr x10, [x19, #EC_I]
    stp x9, x10, [x20, #96]
    // --- parent
    ldr x9, [x19, #EC_NPARENT]
    cbz x9, 13f
    ldr x10, [x19, #EC_REC]
    cbz x10, 13f
    sub x9, x9, #1
    mov x10, #PA_SIZE
    ldr x11, [x19, #EC_APARENT]
    madd x9, x9, x10, x11
    ldr x10, [x9, #PA_IHEAD]
    mov x9, #V_INT
    stp x9, x10, [x20, #120]
13: // --- fullkey
    ldr x25, [x19, #EC_PATH + JS_USED]      // nBase
    ldr x9, [x19, #EC_NPARENT]
    cbz x9, 14f
    mov x0, x19
    bl Lec_path_name
14: ldr x0, [x19, #EC_PATH + JS_BUF]
    ldr x1, [x19, #EC_PATH + JS_USED]
    mov x2, x21
    bl Lcopy_text
    stp x0, x1, [x20, #144]
    str x2, [x20, #160]
    str x25, [x19, #EC_PATH + JS_USED]
    // --- path
    mov x0, x19
    bl Lec_path_length
    mov x1, x0
    ldr x0, [x19, #EC_PATH + JS_BUF]
    mov x2, x21
    bl Lcopy_text
    stp x0, x1, [x20, #168]
    str x2, [x20, #184]
    JRET

// ROWSET* _sqltvf_json_each(argv, argc, ctx) / _sqltvf_json_tree —
// jsonEachFilter + the xNext / xColumn loop
FN _sqltvf_json_each
    mov x3, #0
    b Lec_run
FN _sqltvf_json_tree
    mov x3, #1
Lec_run:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x0, #EC_SIZE
    bl _arena_alloc
    cbz x0, Lec_oom
    mov x23, x0                     // cursor
    mov x9, #0
1:  str xzr, [x23, x9]
    add x9, x9, #8
    cmp x9, #EC_SIZE
    b.lo 1b
    str x22, [x23, #EC_REC]
    add x24, x23, #EC_PARSE         // sParse
    add x0, x23, #EC_PATH
    mov x1, x21
    bl Ljs_init
    mov x0, #8
    bl _rs_new
    mov x25, x0                     // rowset
    // the JSON argument
    mov x0, x19
    bl Larg_might_be_binary
    cbz x0, 2f
    ldp x9, x10, [x19, #8]
    str x9, [x24, #JP_BLOB]
    str x10, [x24, #JP_NBLOB]
    b 3f
2:  mov x0, x19
    bl _sqlu_text
    cbnz x2, Lec_rows               // NULL: no rows
    mov x26, x1
    mov x2, x21
    bl Ldup
    cbz x0, Lec_fail
    str x0, [x24, #JP_JSON]
    str x26, [x24, #JP_NJSON]
    mov x0, x24
    mov x1, #0
    bl Lconvert_text_to_blob
    cbz x0, 3f
    ldr x9, [x24, #JP_OOM]
    cbnz x9, Lec_oom
    mov x0, x21
    bl Lmalformed
    b Lec_fail
3:  cmp x20, #2
    b.lt 6f
    // root path (idxNum 3)
    add x0, x19, #24
    mov x1, x21
    bl Lpath_text
    cbz x0, Lec_rows
    mov x26, x0                     // zRoot
    ldrb w9, [x26]
    cmp w9, #'$'
    b.ne Lec_badroot
    bl Lstrlen
    str x0, [x23, #EC_NROOT]
    ldrb w9, [x26, #1]
    cbnz w9, 4f
    mov x27, #0                     // i
    str xzr, [x23, #EC_I]
    str xzr, [x23, #EC_ETYPE]
    b 5f
4:  mov x0, x24
    mov x1, #0
    add x2, x26, #1
    mov x3, #0
    bl Llookup_step
    mov x27, x0
    LOOKUP_ISERR x27, 9
    b.lo 41f
    mov w9, #LOOKUP_NOTFOUND
    cmp x27, x9
    b.eq Lec_rows
    b Lec_badroot
41: ldr x9, [x24, #JP_ILABEL]
    cbz x9, 42f
    str x9, [x23, #EC_I]
    mov x9, #JSONB_OBJECT
    str x9, [x23, #EC_ETYPE]
    b 5f
42: str x27, [x23, #EC_I]
    mov x9, #JSONB_ARRAY
    str x9, [x23, #EC_ETYPE]
5:  add x0, x23, #EC_PATH
    mov x1, x26
    ldr x2, [x23, #EC_NROOT]
    bl Ljs_raw
    b 7f
6:  mov x27, #0
    str xzr, [x23, #EC_I]
    str xzr, [x23, #EC_ETYPE]
    mov x9, #1
    str x9, [x23, #EC_NROOT]
    add x0, x23, #EC_PATH
    LA x1, l_jdollar
    mov x2, #1
    bl Ljs_raw
7:  str xzr, [x23, #EC_NPARENT]
    mov x0, x24
    mov x1, x27
    bl Lpayload_size
    add x9, x27, x0
    add x9, x9, x1
    str x9, [x23, #EC_IEND]
    ldr x10, [x24, #JP_BLOB]
    ldrb w10, [x10, x27]
    and w10, w10, #0x0f
    cmp w10, #JSONB_ARRAY
    b.lo 8f
    cbnz x22, 8f
    add x11, x27, x0
    str x11, [x23, #EC_I]
    str x10, [x23, #EC_ETYPE]
    mov x0, #PA_SIZE
    bl _arena_alloc
    cbz x0, Lec_oom
    str x0, [x23, #EC_APARENT]
    mov x9, #1
    str x9, [x23, #EC_NPARENT]
    str x9, [x23, #EC_NPALLOC]
    str xzr, [x0, #PA_IKEY]
    ldr x9, [x23, #EC_IEND]
    str x9, [x0, #PA_IEND]
    ldr x9, [x23, #EC_I]
    str x9, [x0, #PA_IHEAD]
    str x27, [x0, #PA_IVALUE]
    str xzr, [x0, #PA_NPATH]
8:  // the scan
    ldr x9, [x23, #EC_I]
    ldr x10, [x23, #EC_IEND]
    cmp x9, x10
    b.hs Lec_rows
    mov x0, x25
    bl _rs_push
    mov x1, x0
    mov x0, x23
    mov x2, x21
    bl Lec_columns
    ldr x9, [x21, #CTX_ERR]
    cbnz x9, Lec_fail
    mov x0, x23
    bl Lec_next
    cbnz x0, Lec_oom
    b 8b
Lec_rows:
    mov x0, x25
    JRET
Lec_badroot:
    mov x0, x21
    mov x1, x26
    bl Lbad_path
    b Lec_fail
Lec_oom:
    mov x0, x21
    bl Lnomem
Lec_fail:
    mov x0, #0
    JRET
