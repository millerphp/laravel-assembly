// ============================================================================
//  laravel __sqlfn <file> — hidden test hook for the SQL function library
//  (AArch64): calls table entries directly, without the SQL engine.
//  One call per line, fields separated by TAB:
//      name  arg  arg ...            scalar call
//      @name arg ... | arg ... | ... aggregate: one step per row, then final
//      %name arg ...                 table-valued function: all its rows
//  Arguments: n (NULL), i:<int>, r:<decimal> (parsed like an SQL literal),
//  t:<hex bytes> (TEXT), x:<hex bytes> (BLOB), j:<hex bytes> (the value of
//  json(TEXT), so it carries the JSON subtype: V_JSON). As in the engine,
//  only SFF_SUBTYPE functions (and SFF_PASS aggregates) get V_JSON
//  arguments; the others, and TVFs, get the plain V_STR.
//  Output, one line per call: "<type>\t<value>" — integer decimal, real
//  as its 16 hex digits of IEEE bits, text/blob as hex — or "ERR\t<message>".
//  A TVF prints "rows\t<n>" then, per row and column, "\t<type>:<value>"
//  (text/blob values cut at 3000 bytes). The arena is reset before each
//  line (the file is first copied out of it).
//  The PHP side of the comparison lives in tests/db/oracle (fnharness.php).
// ============================================================================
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

BSS fnt_args, (MAXARGS * MAXROWS * 24), 3
BSS fnt_nargs, (MAXROWS * 8), 3
BSS fnt_ctx, 128, 3
BSS fnt_out, 65536, 3
BSS fnt_jctx, 128, 3

SECTION_TEXT

// int _sqlfn_command(argc, argv)
FN _sqlfn_command
    ENTER
    cmp x0, #3
    b.lt 9f
    mov x19, x1
    bl _sqlt_get                    // phase T: the SQL block (_sql_error(0, …))
    cbz x0, 9f
    ldr x0, [x19, #16]
    bl _file_read_heap              // the heap: the arena is reset for every
    cbz x0, 9f                      // line (phase M: any size, was 4 MiB BSS)
    mov x19, x0                     // cursor
    add x20, x0, x1                 // end
1:  cmp x19, x20
    b.hs 8f
    mov x21, x19                    // line start
2:  cmp x19, x20
    b.hs 3f
    ldrb w9, [x19]
    cmp w9, #10
    b.eq 3f
    add x19, x19, #1
    b 2b
3:  mov x0, x21
    sub x1, x19, x21
    add x19, x19, #1
    cbz x1, 1b
    stp x0, x1, [sp, #-16]!
    bl _arena_reset
    ldp x0, x1, [sp], #16
    bl Lfnt_line
    b 1b
8:  mov x0, #0
    LEAVE
9:  mov x0, #1
    LEAVE

// Lfnt_line(ptr, len)
Lfnt_line:
    ENTER
    sub sp, sp, #64
    mov x19, x0
    add x20, x0, x1
    // name: up to the first TAB
    mov x21, x19
1:  cmp x21, x20
    b.hs 2f
    ldrb w9, [x21]
    cmp w9, #9
    b.eq 2f
    add x21, x21, #1
    b 1b
2:  mov x22, x19                    // name
    sub x23, x21, x19               // name len
    mov x24, #0                     // aggregate?
    ldrb w9, [x22]
    cmp w9, #'@'
    b.ne 31f
    mov x24, #1
    add x22, x22, #1
    sub x23, x23, #1
31: cmp w9, #'%'
    b.ne 3f
    mov x24, #2
    add x22, x22, #1
    sub x23, x23, #1
3:  // parse rows of arguments
    mov x25, #0                     // row
    mov x26, #0                     // arg in row
    LA x27, fnt_args
    LA x28, fnt_nargs
    str xzr, [x28]
4:  cmp x21, x20
    b.hs 6f
    add x21, x21, #1                // skip TAB
    mov x9, x21
5:  cmp x21, x20
    b.hs 51f
    ldrb w10, [x21]
    cmp w10, #9
    b.eq 51f
    add x21, x21, #1
    b 5b
51: // field [x9, x21)
    sub x10, x21, x9
    ldrb w11, [x9]
    cmp x10, #1
    b.ne 52f
    cmp w11, #'|'
    b.ne 52f
    str x26, [x28, x25, lsl #3]
    add x25, x25, #1
    mov x26, #0
    b 4b
52: mov x12, #MAXARGS
    madd x12, x25, x12, x26
    mov x13, #24
    madd x0, x12, x13, x27          // slot
    mov x1, x9
    mov x2, x10
    bl Lfnt_parse_arg
    add x26, x26, #1
    b 4b
6:  cmp x24, #1
    b.eq 61f
    str x26, [x28, x25, lsl #3]
    add x25, x25, #1                // scalar: one row
    cmp x24, #2
    b.ne 61f
    mov x0, x22
    mov x1, x23
    mov x2, x26
    bl Lfnt_tvf
    add sp, sp, #64
    LEAVE
61: str x25, [sp]                   // rows (aggregate: the "|" count)
    // look the function up: exact arity wins over -1
    ldr x2, [x28]                   // arity = args of the first row
    cbnz x25, 62f
    mov x2, #-2                     // no rows: any aggregate arity
62: mov x0, x22
    mov x1, x23
    mov x3, x24
    bl Lfnt_find
    cbz x0, Lfnt_noent
    mov x26, x0                     // entry
    LA x9, fnt_ctx
    mov x10, #0
7:  str xzr, [x9, x10]
    add x10, x10, #8
    cmp x10, #128
    b.lt 7b
    str x26, [x9, #CTX_FUNC]
    // the subtypes the engine would pass on
    ldr x9, [x26, #SF_FLAGS]
    mov x0, #1
    cbz x24, 70f
    ldr x0, [sp]                    // aggregate: every row
    tst x9, #SFF_PASS
    b.ne 71f
70: tst x9, #SFF_SUBTYPE
    b.ne 71f
    bl Lfnt_strip
71: cbnz x24, 20f
    LA x0, fnt_args
    ldr x1, [x28]
    LA x2, fnt_ctx
    ldr x9, [x26, #SF_FUNC]
    cbz x9, Lfnt_noent
    blr x9
    b 30f
20: ldr x0, [x26, #SF_STATE]
    add x0, x0, #16
    bl _arena_alloc
    mov x21, x0
    ldr x9, [x26, #SF_STATE]
    mov x10, #0
21: cmp x10, x9
    b.ge 22f
    strb wzr, [x21, x10]
    add x10, x10, #1
    b 21b
22: mov x25, #0
23: ldr x9, [sp]
    cmp x25, x9
    b.ge 25f
    ldr x2, [x28, x25, lsl #3]
    mov x0, x21
    mov x9, #(MAXARGS * 24)
    LA x1, fnt_args
    madd x1, x25, x9, x1
    LA x3, fnt_ctx
    ldr x9, [x26, #SF_STEP]
    blr x9
    add x25, x25, #1
    b 23b
25: mov x0, x21
    LA x1, fnt_ctx
    ldr x9, [x26, #SF_FINAL]
    blr x9
30: // print the result (or the error)
    LA x9, fnt_ctx
    ldr x10, [x9, #CTX_ERR]
    cbnz x10, 40f
    cmp x0, #V_JSON                 // (the subtype is not shown)
    mov x9, #V_STR
    csel x0, x9, x0, eq
    mov x19, x0
    mov x20, x1
    mov x21, x2
    LA x22, fnt_out
    mov x23, x22
    LA x1, l_null
    cmp x19, #V_INT
    b.ne 31f
    LA x1, l_int
31: cmp x19, #V_FLOAT
    b.ne 32f
    LA x1, l_real
32: cmp x19, #V_STR
    b.ne 33f
    LA x1, l_text
33: cmp x19, #V_BLOB
    b.ne 34f
    LA x1, l_blob
34: mov x0, x23
    bl _buf_cstr
    mov x23, x0
    mov w9, #9
    strb w9, [x23], #1
    cmp x19, #V_INT
    b.ne 35f
    mov x0, x23
    mov x1, x20
    bl Lfnt_int
    mov x23, x0
    b 39f
35: cmp x19, #V_FLOAT
    b.ne 36f
    sub sp, sp, #16
    rev x9, x20
    str x9, [sp]
    mov x0, x23
    mov x1, sp
    mov x2, #8
    bl Lfnt_hex
    mov x23, x0
    add sp, sp, #16
    b 39f
36: cmp x19, #V_STR
    b.eq 37f
    cmp x19, #V_BLOB
    b.ne 39f
37: mov x0, x23
    mov x1, x20
    mov x2, x21
    mov x9, #30000
    cmp x2, x9
    csel x2, x9, x2, hi
    bl Lfnt_hex
    mov x23, x0
39: mov w9, #10
    strb w9, [x23], #1
    mov x0, #1
    mov x1, x22
    sub x2, x23, x22
    bl _write_all
    add sp, sp, #64
    LEAVE
40: LA x0, l_err
    bl _print_cstr
    LA x9, fnt_ctx
    ldr x0, [x9, #CTX_ERR]
    bl _print_cstr
    LA x0, l_nl
    bl _print_cstr
    add sp, sp, #64
    LEAVE
Lfnt_noent:
    LA x0, l_err
    bl _print_cstr
    LA x0, l_noent
    bl _print_cstr
    LA x0, l_nl
    bl _print_cstr
    add sp, sp, #64
    LEAVE

SECTION_CSTRING
l_nl: .asciz "\n"
SECTION_TEXT

// entry Lfnt_find(name, len, argc, aggregate) — argc -2: any arity
Lfnt_find:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x25, x3
    mov x22, #0                     // -1 candidate
    LA x23, _sql_functions
1:  ldr x24, [x23, #SF_NAME]
    cbz x24, 5f
    cbz x25, 11f
    ldr x9, [x23, #SF_STEP]
    cbz x9, 4f
11:
    mov x0, x24
    bl _str_len
    cmp x0, x20
    b.ne 4f
    mov x0, x24
    mov x1, x19
    mov x2, x20
    bl _mem_eq
    cbz x0, 4f
    cmn x21, #2
    b.eq 6f
    ldr x9, [x23, #SF_NARGS]
    cmp x9, x21
    b.eq 6f
    cmn x9, #1
    b.ne 4f
    mov x22, x23
4:  add x23, x23, #SF_SIZE
    b 1b
5:  mov x0, x22
    LEAVE
6:  mov x0, x23
    LEAVE

// Lfnt_parse_arg(slot, ptr, len)
Lfnt_parse_arg:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    stp xzr, xzr, [x19]
    str xzr, [x19, #16]
    ldrb w9, [x20]
    mov x26, x9                     // the kind
    cmp w9, #'n'
    b.eq 9f
    add x20, x20, #2
    sub x21, x21, #2
    cmp w9, #'i'
    b.ne 2f
    // signed decimal
    mov x10, #0
    mov x11, #0
    ldrb w12, [x20]
    cmp w12, #'-'
    b.ne 1f
    mov x11, #1
    add x20, x20, #1
    sub x21, x21, #1
1:  cbz x21, 11f
    ldrb w12, [x20], #1
    sub w12, w12, #'0'
    mov x13, #10
    mul x10, x10, x13
    add x10, x10, x12
    sub x21, x21, #1
    b 1b
11: cbz x11, 12f
    neg x10, x10
12: mov x9, #V_INT
    stp x9, x10, [x19]
    b 9f
2:  cmp w9, #'r'
    b.ne 3f
    mov x0, x20
    mov x1, x21
    bl _sqlu_atof
    mov x9, #V_FLOAT
    stp x9, x0, [x19]
    b 9f
3:  // t: / x: hex bytes
    mov x22, #V_STR
    cmp w9, #'x'
    b.ne 4f
    mov x22, #V_BLOB
4:  lsr x0, x21, #1
    add x0, x0, #1
    bl _arena_alloc
    mov x23, x0
    mov x24, #0
5:  cmp x24, x21
    b.ge 6f
    ldrb w0, [x20, x24]
    bl Lfnt_nib
    mov x25, x0
    add x9, x24, #1
    ldrb w0, [x20, x9]
    bl Lfnt_nib
    orr x0, x0, x25, lsl #4
    lsr x9, x24, #1
    strb w0, [x23, x9]
    add x24, x24, #2
    b 5b
6:  lsr x9, x21, #1
    stp x22, x23, [x19]
    str x9, [x19, #16]
    cmp x26, #'j'
    b.ne 9f
    // j: the value of json(text)
    LA x9, fnt_jctx
    mov x10, #0
7:  str xzr, [x9, x10]
    add x10, x10, #8
    cmp x10, #128
    b.lt 7b
    mov x0, x19
    mov x1, #1
    LA x2, fnt_jctx
    bl _sqlf_json
    stp x0, x1, [x19]
    str x2, [x19, #16]
9:  LEAVE

// Lfnt_strip(rows) — leaf: V_JSON → V_STR in the first rows of fnt_args
Lfnt_strip:
    LA x9, fnt_args
    mov x10, #MAXARGS
    mul x10, x10, x0
    mov x11, #V_STR
1:  cbz x10, 2f
    ldr x12, [x9]
    cmp x12, #V_JSON
    b.ne 11f
    str x11, [x9]
11: add x9, x9, #24
    sub x10, x10, #1
    b 1b
2:  ret

Lfnt_nib:
    sub w0, w0, #'0'
    cmp w0, #9
    b.ls 1f
    sub w0, w0, #('a' - '0' - 10)
1:  and x0, x0, #15
    ret

// end Lfnt_hex(dst, src, n)
Lfnt_hex:
    LA x9, l_hex
1:  cbz x2, 2f
    ldrb w10, [x1], #1
    lsr w11, w10, #4
    ldrb w11, [x9, x11]
    strb w11, [x0], #1
    and w11, w10, #15
    ldrb w11, [x9, x11]
    strb w11, [x0], #1
    sub x2, x2, #1
    b 1b
2:  ret

// end Lfnt_int(dst, int)
Lfnt_int:
    sub sp, sp, #32
    mov x9, x1
    tbz x9, #63, 1f
    mov w10, #'-'
    strb w10, [x0], #1
    neg x9, x9
1:  add x11, sp, #32
    mov x12, #10
2:  udiv x13, x9, x12
    msub x14, x13, x12, x9
    add w14, w14, #'0'
    strb w14, [x11, #-1]!
    mov x9, x13
    cbnz x9, 2b
3:  add x12, sp, #32
    cmp x11, x12
    b.hs 4f
    ldrb w13, [x11], #1
    strb w13, [x0], #1
    b 3b
4:  add sp, sp, #32
    ret

// Lfnt_tvf(name, len, argc) — run a table-valued function on fnt_args and
// print its rows
Lfnt_tvf:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    LA x22, _sql_tvfs
1:  ldr x23, [x22, #TVF_NAME]
    cbz x23, 8f
    mov x0, x23
    bl _str_len
    cmp x0, x20
    b.ne 2f
    mov x0, x23
    mov x1, x19
    mov x2, x20
    bl _mem_eq
    cbnz x0, 3f
2:  add x22, x22, #TVF_SIZE
    b 1b
3:  ldr x9, [x22, #TVF_MIN]
    cmp x21, x9
    b.lt 8f
    ldr x9, [x22, #TVF_MAX]
    cmp x21, x9
    b.gt 8f
    LA x9, fnt_ctx
    mov x10, #0
4:  str xzr, [x9, x10]
    add x10, x10, #8
    cmp x10, #128
    b.lt 4b
    mov x0, #1
    bl Lfnt_strip
    LA x0, fnt_args
    mov x1, x21
    LA x2, fnt_ctx
    ldr x9, [x22, #TVF_FUNC]
    blr x9
    mov x24, x0                     // rowset
    LA x9, fnt_ctx
    ldr x10, [x9, #CTX_ERR]
    cbnz x10, 7f
    cbz x24, 8f
    // "rows\t<n>"
    LA x25, fnt_out
    mov x0, x25
    LA x1, l_rows
    bl _buf_cstr
    ldr x1, [x24, #RS_N]
    bl Lfnt_int
    mov x26, #0                     // row
5:  ldr x9, [x24, #RS_N]
    cmp x26, x9
    b.ge 6f
    ldr x9, [x24, #RS_ROWS]
    ldr x27, [x9, x26, lsl #3]      // slots
    mov x28, #0                     // column
51: ldr x9, [x24, #RS_NCOL]
    cmp x28, x9
    b.ge 52f
    mov w9, #9
    strb w9, [x0], #1
    mov x9, #24
    madd x1, x28, x9, x27
    bl Lfnt_fmt
    add x28, x28, #1
    b 51b
52: // flush
    mov x2, x0
    mov x0, #1
    mov x1, x25
    sub x2, x2, x25
    bl _write_all
    mov x0, x25
    add x26, x26, #1
    b 5b
6:  mov w9, #10
    strb w9, [x0], #1
    mov x2, x0
    mov x0, #1
    mov x1, x25
    sub x2, x2, x25
    bl _write_all
    LEAVE
7:  LA x0, l_err
    bl _print_cstr
    LA x9, fnt_ctx
    ldr x0, [x9, #CTX_ERR]
    bl _print_cstr
    LA x0, l_nl
    bl _print_cstr
    LEAVE
8:  LA x0, l_err
    bl _print_cstr
    LA x0, l_noent
    bl _print_cstr
    LA x0, l_nl
    bl _print_cstr
    LEAVE

// end Lfnt_fmt(dst, slot*) — "<type>:<value>"
Lfnt_fmt:
    ENTER
    sub sp, sp, #16
    mov x19, x0
    mov x20, x1
    ldp x21, x22, [x20]
    ldr x23, [x20, #16]
    cmp x21, #V_JSON                // (the subtype is not shown)
    mov x9, #V_STR
    csel x21, x9, x21, eq
    LA x1, l_null
    cmp x21, #V_INT
    b.ne 1f
    LA x1, l_int
1:  cmp x21, #V_FLOAT
    b.ne 2f
    LA x1, l_real
2:  cmp x21, #V_STR
    b.ne 3f
    LA x1, l_text
3:  cmp x21, #V_BLOB
    b.ne 4f
    LA x1, l_blob
4:  mov x0, x19
    bl _buf_cstr
    mov w9, #':'
    strb w9, [x0], #1
    cmp x21, #V_INT
    b.ne 5f
    mov x1, x22
    bl Lfnt_int
    b 9f
5:  cmp x21, #V_FLOAT
    b.ne 6f
    rev x9, x22
    str x9, [sp]
    mov x1, sp
    mov x2, #8
    bl Lfnt_hex
    b 9f
6:  cmp x21, #V_STR
    b.eq 7f
    cmp x21, #V_BLOB
    b.ne 9f
7:  mov x1, x22
    mov x2, x23
    mov x9, #3000
    cmp x2, x9
    csel x2, x9, x2, hi
    bl Lfnt_hex
9:  add sp, sp, #16
    LEAVE

SECTION_CSTRING
l_rows: .asciz "rows\t"
