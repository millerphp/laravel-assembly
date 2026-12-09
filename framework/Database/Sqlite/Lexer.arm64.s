// ============================================================================
//  SQL tokenizer (AArch64) — SQLite's tokenize.c: identifiers ("x" [x] `x`
//  and bare words, keywords flagged), strings ('' escapes), blobs X'..',
//  numbers (1, 1.5, .5, 1e5, 0x1F), parameters (? ?N :a @a $a), operators,
//  comments (-- and /* */). Stops after the first ';' at the top level.
//  Contract: framework/View/ENGINE.md, "SQL engine"; layouts: sql.inc.
//
//    (toks, ntok, consumed) _sql_lex(ptr, len)   ends with a T_EOF token;
//                                                 throws "unrecognized token: ..."
//    flags  _sql_kw_flags(id)                     1 = reserved, 2 = join keyword
//    cstr   _sql_kw_name(id)                      upper-case keyword (static)
// ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"

SECTION_CONST
// keywords in K_* order: length byte, flags byte, upper-case text
l_kw_table:
    .byte 5, 0
    .ascii "ABORT"
    .byte 6, 0
    .ascii "ACTION"
    .byte 3, 1
    .ascii "ADD"
    .byte 5, 0
    .ascii "AFTER"
    .byte 3, 1
    .ascii "ALL"
    .byte 5, 1
    .ascii "ALTER"
    .byte 6, 0
    .ascii "ALWAYS"
    .byte 7, 0
    .ascii "ANALYZE"
    .byte 3, 1
    .ascii "AND"
    .byte 2, 1
    .ascii "AS"
    .byte 3, 0
    .ascii "ASC"
    .byte 6, 0
    .ascii "ATTACH"
    .byte 13, 1
    .ascii "AUTOINCREMENT"
    .byte 6, 0
    .ascii "BEFORE"
    .byte 5, 0
    .ascii "BEGIN"
    .byte 7, 1
    .ascii "BETWEEN"
    .byte 2, 0
    .ascii "BY"
    .byte 7, 0
    .ascii "CASCADE"
    .byte 4, 1
    .ascii "CASE"
    .byte 4, 0
    .ascii "CAST"
    .byte 5, 1
    .ascii "CHECK"
    .byte 7, 1
    .ascii "COLLATE"
    .byte 6, 0
    .ascii "COLUMN"
    .byte 6, 1
    .ascii "COMMIT"
    .byte 8, 0
    .ascii "CONFLICT"
    .byte 10, 1
    .ascii "CONSTRAINT"
    .byte 6, 1
    .ascii "CREATE"
    .byte 5, 2
    .ascii "CROSS"
    .byte 7, 0
    .ascii "CURRENT"
    .byte 12, 0
    .ascii "CURRENT_DATE"
    .byte 12, 0
    .ascii "CURRENT_TIME"
    .byte 17, 0
    .ascii "CURRENT_TIMESTAMP"
    .byte 8, 0
    .ascii "DATABASE"
    .byte 7, 1
    .ascii "DEFAULT"
    .byte 10, 1
    .ascii "DEFERRABLE"
    .byte 8, 0
    .ascii "DEFERRED"
    .byte 6, 1
    .ascii "DELETE"
    .byte 4, 0
    .ascii "DESC"
    .byte 6, 0
    .ascii "DETACH"
    .byte 8, 1
    .ascii "DISTINCT"
    .byte 2, 0
    .ascii "DO"
    .byte 4, 1
    .ascii "DROP"
    .byte 4, 0
    .ascii "EACH"
    .byte 4, 1
    .ascii "ELSE"
    .byte 3, 0
    .ascii "END"
    .byte 6, 1
    .ascii "ESCAPE"
    .byte 6, 1
    .ascii "EXCEPT"
    .byte 7, 0
    .ascii "EXCLUDE"
    .byte 9, 0
    .ascii "EXCLUSIVE"
    .byte 6, 1
    .ascii "EXISTS"
    .byte 7, 0
    .ascii "EXPLAIN"
    .byte 4, 0
    .ascii "FAIL"
    .byte 6, 0
    .ascii "FILTER"
    .byte 5, 0
    .ascii "FIRST"
    .byte 9, 0
    .ascii "FOLLOWING"
    .byte 3, 0
    .ascii "FOR"
    .byte 7, 1
    .ascii "FOREIGN"
    .byte 4, 1
    .ascii "FROM"
    .byte 4, 2
    .ascii "FULL"
    .byte 9, 0
    .ascii "GENERATED"
    .byte 4, 0
    .ascii "GLOB"
    .byte 5, 1
    .ascii "GROUP"
    .byte 6, 0
    .ascii "GROUPS"
    .byte 6, 1
    .ascii "HAVING"
    .byte 2, 0
    .ascii "IF"
    .byte 6, 0
    .ascii "IGNORE"
    .byte 9, 0
    .ascii "IMMEDIATE"
    .byte 2, 1
    .ascii "IN"
    .byte 5, 1
    .ascii "INDEX"
    .byte 7, 1
    .ascii "INDEXED"
    .byte 9, 0
    .ascii "INITIALLY"
    .byte 5, 2
    .ascii "INNER"
    .byte 6, 1
    .ascii "INSERT"
    .byte 7, 0
    .ascii "INSTEAD"
    .byte 9, 1
    .ascii "INTERSECT"
    .byte 4, 1
    .ascii "INTO"
    .byte 2, 1
    .ascii "IS"
    .byte 6, 1
    .ascii "ISNULL"
    .byte 4, 1
    .ascii "JOIN"
    .byte 3, 0
    .ascii "KEY"
    .byte 4, 0
    .ascii "LAST"
    .byte 4, 2
    .ascii "LEFT"
    .byte 4, 0
    .ascii "LIKE"
    .byte 5, 1
    .ascii "LIMIT"
    .byte 5, 0
    .ascii "MATCH"
    .byte 12, 0
    .ascii "MATERIALIZED"
    .byte 7, 2
    .ascii "NATURAL"
    .byte 2, 0
    .ascii "NO"
    .byte 3, 1
    .ascii "NOT"
    .byte 7, 1
    .ascii "NOTHING"
    .byte 7, 1
    .ascii "NOTNULL"
    .byte 4, 1
    .ascii "NULL"
    .byte 5, 0
    .ascii "NULLS"
    .byte 2, 0
    .ascii "OF"
    .byte 6, 0
    .ascii "OFFSET"
    .byte 2, 1
    .ascii "ON"
    .byte 2, 1
    .ascii "OR"
    .byte 5, 1
    .ascii "ORDER"
    .byte 6, 0
    .ascii "OTHERS"
    .byte 5, 2
    .ascii "OUTER"
    .byte 4, 0
    .ascii "OVER"
    .byte 9, 0
    .ascii "PARTITION"
    .byte 4, 0
    .ascii "PLAN"
    .byte 6, 0
    .ascii "PRAGMA"
    .byte 9, 0
    .ascii "PRECEDING"
    .byte 7, 1
    .ascii "PRIMARY"
    .byte 5, 0
    .ascii "QUERY"
    .byte 5, 0
    .ascii "RAISE"
    .byte 5, 0
    .ascii "RANGE"
    .byte 9, 0
    .ascii "RECURSIVE"
    .byte 10, 1
    .ascii "REFERENCES"
    .byte 6, 0
    .ascii "REGEXP"
    .byte 7, 0
    .ascii "REINDEX"
    .byte 7, 0
    .ascii "RELEASE"
    .byte 6, 0
    .ascii "RENAME"
    .byte 7, 0
    .ascii "REPLACE"
    .byte 8, 0
    .ascii "RESTRICT"
    .byte 9, 1
    .ascii "RETURNING"
    .byte 5, 2
    .ascii "RIGHT"
    .byte 8, 0
    .ascii "ROLLBACK"
    .byte 3, 0
    .ascii "ROW"
    .byte 4, 0
    .ascii "ROWS"
    .byte 9, 0
    .ascii "SAVEPOINT"
    .byte 6, 1
    .ascii "SELECT"
    .byte 3, 1
    .ascii "SET"
    .byte 5, 1
    .ascii "TABLE"
    .byte 4, 0
    .ascii "TEMP"
    .byte 9, 0
    .ascii "TEMPORARY"
    .byte 4, 1
    .ascii "THEN"
    .byte 4, 0
    .ascii "TIES"
    .byte 2, 1
    .ascii "TO"
    .byte 11, 1
    .ascii "TRANSACTION"
    .byte 7, 0
    .ascii "TRIGGER"
    .byte 9, 0
    .ascii "UNBOUNDED"
    .byte 5, 1
    .ascii "UNION"
    .byte 6, 1
    .ascii "UNIQUE"
    .byte 6, 1
    .ascii "UPDATE"
    .byte 5, 1
    .ascii "USING"
    .byte 6, 0
    .ascii "VACUUM"
    .byte 6, 1
    .ascii "VALUES"
    .byte 4, 0
    .ascii "VIEW"
    .byte 7, 0
    .ascii "VIRTUAL"
    .byte 4, 1
    .ascii "WHEN"
    .byte 5, 1
    .ascii "WHERE"
    .byte 6, 0
    .ascii "WINDOW"
    .byte 4, 0
    .ascii "WITH"
    .byte 7, 0
    .ascii "WITHOUT"
    .byte 0, 0

SECTION_CSTRING
l_unrec:   .asciz "unrecognized token: \""
l_q:       .asciz "\""
l_hexbig:  .asciz "hex literal too big: "
l_varnum:  .asciz "variable number must be between ?1 and ?32766"

BSS _lx_kwnames, (K_COUNT + 1) * 24, 3

SECTION_TEXT

// (kw_entry*, id) lx_kw_walk(id) — leaf; the table entry of keyword id
lx_kw_walk:
    LA x9, l_kw_table
    mov x10, #1
1:  cmp x10, x0
    b.eq 2f
    ldrb w11, [x9]
    cbz w11, 3f
    add x9, x9, x11
    add x9, x9, #2
    add x10, x10, #1
    b 1b
2:  mov x0, x9
    ret
3:  mov x0, #0
    ret

// flags _sql_kw_flags(id)
FN _sql_kw_flags
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    cbz x0, 9f
    bl lx_kw_walk
    cbz x0, 9f
    ldrb w0, [x0, #1]
9:  ldp x29, x30, [sp], #16
    ret

// (ptr, len) _sql_kw_text(id) — the keyword's upper-case text
FN _sql_kw_text
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl lx_kw_walk
    ldrb w1, [x0]
    add x0, x0, #2
    ldp x29, x30, [sp], #16
    ret

// id lx_keyword(ptr, len) — leaf; 0 when the word is not a keyword
// (_sql_kw_lookup: D4b, identifier quoting)
    .globl _sql_kw_lookup
_sql_kw_lookup:
lx_keyword:
    LA x9, l_kw_table
    mov x10, #1                     // id
1:  ldrb w11, [x9]
    cbz w11, 8f
    cmp x11, x1
    b.ne 5f
    add x12, x9, #2
    mov x13, #0
2:  cmp x13, x1
    b.hs 9f
    ldrb w14, [x0, x13]
    sub w15, w14, #97
    cmp w15, #25
    b.hi 3f
    sub w14, w14, #32
3:  ldrb w15, [x12, x13]
    cmp w14, w15
    b.ne 5f
    add x13, x13, #1
    b 2b
5:  add x9, x9, x11
    add x9, x9, #2
    add x10, x10, #1
    b 1b
8:  mov x0, #0
    ret
9:  mov x0, x10
    ret

// eq flag when w9 is an identifier character (alnum _ $ or >= 0x80)
// clobbers w10
.macro IDCHAR
    cmp w9, #0x80
    b.hs 7781f
    cmp w9, #95
    b.eq 7781f
    cmp w9, #36
    b.eq 7781f
    sub w10, w9, #48
    cmp w10, #9
    b.ls 7781f
    orr w10, w9, #0x20
    sub w10, w10, #97
    cmp w10, #25
    b.ls 7781f
    cmp w9, #0x7ff                  // ne
    b 7782f
7781: cmp w9, w9                    // eq
7782:
.endm

// (toks, ntok, consumed) _sql_lex(ptr, len)
//   x19 text  x20 len  x21 i  x22 tokens  x23 n  x24 cap  x25 token start
FN _sql_lex
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, #0
    mov x23, #0
    mov x24, #64
    mov x0, #(64 * TK_SIZE)
    bl _sql_alloc
    mov x22, x0
10: // skip white space and comments
    cmp x21, x20
    b.hs 90f
    ldrb w9, [x19, x21]
    cmp w9, #32
    b.eq 11f
    sub w10, w9, #9
    cmp w10, #4
    b.ls 11f
    cmp w9, #45                     // --
    b.ne 12f
    add x10, x21, #1
    cmp x10, x20
    b.hs 20f
    ldrb w11, [x19, x10]
    cmp w11, #45
    b.ne 20f
13: add x21, x21, #1
    cmp x21, x20
    b.hs 90f
    ldrb w9, [x19, x21]
    cmp w9, #10
    b.ne 13b
11: add x21, x21, #1
    b 10b
12: cmp w9, #47                     // /*
    b.ne 20f
    add x10, x21, #1
    cmp x10, x20
    b.hs 20f
    ldrb w11, [x19, x10]
    cmp w11, #42
    b.ne 20f
    add x21, x21, #2
14: add x10, x21, #1
    cmp x10, x20
    b.hs 15f
    ldrb w9, [x19, x21]
    ldrb w11, [x19, x10]
    cmp w9, #42
    b.ne 141f
    cmp w11, #47
    b.eq 16f
141:
    add x21, x21, #1
    b 14b
15: mov x21, x20                    // unterminated: to the end
    b 10b
16: add x21, x21, #2
    b 10b

20: // a token starts at x21
    mov x25, x21
    bl lx_new                       // x0 = token (TK_SRC set later)
    mov x26, x0
    ldrb w9, [x19, x21]
    // identifiers / keywords / X'blob'
    orr w10, w9, #0x20
    cmp w10, #120                   // x'..'
    b.ne 21f
    add x10, x21, #1
    cmp x10, x20
    b.hs 21f
    ldrb w11, [x19, x10]
    cmp w11, #39
    b.eq 60f
21: IDCHAR
    b.ne 30f
    sub w10, w9, #48
    cmp w10, #9
    b.ls 40f                        // digits: a number
    cmp w9, #36
    b.eq 70f                        // $name
22: add x21, x21, #1
    cmp x21, x20
    b.hs 23f
    ldrb w9, [x19, x21]
    IDCHAR
    b.eq 22b
23: add x0, x19, x25
    sub x1, x21, x25
    stp x0, x1, [x26, #TK_PTR]
    bl lx_keyword
    str x0, [x26, #TK_AUX]
    mov x9, #T_ID
    str x9, [x26, #TK_TYPE]
    b 80f

30: // punctuation, quotes, '.5', parameters
    cmp w9, #39
    b.eq 50f
    cmp w9, #34
    b.eq 50f
    cmp w9, #96
    b.eq 50f
    cmp w9, #91
    b.eq 55f
    cmp w9, #46
    b.ne 31f
    add x10, x21, #1                // ".5"
    cmp x10, x20
    b.hs 31f
    ldrb w11, [x19, x10]
    sub w11, w11, #48
    cmp w11, #9
    b.ls 40f
31: cmp w9, #63
    b.eq 75f
    cmp w9, #58
    b.eq 70f
    cmp w9, #64
    b.eq 70f
    // operators
    add x10, x21, #1
    mov w11, #0                     // next char (0 at the end)
    cmp x10, x20
    b.hs 32f
    ldrb w11, [x19, x10]
32: mov x12, #1                     // length
    mov x13, #0                     // operator
    cmp w9, #40
    mov x14, #O_LP
    csel x13, x14, x13, eq
    cmp w9, #41
    mov x14, #O_RP
    csel x13, x14, x13, eq
    cmp w9, #44
    mov x14, #O_COMMA
    csel x13, x14, x13, eq
    cmp w9, #46
    mov x14, #O_DOT
    csel x13, x14, x13, eq
    cmp w9, #43
    mov x14, #O_PLUS
    csel x13, x14, x13, eq
    cmp w9, #42
    mov x14, #O_STAR
    csel x13, x14, x13, eq
    cmp w9, #47
    mov x14, #O_SLASH
    csel x13, x14, x13, eq
    cmp w9, #37
    mov x14, #O_REM
    csel x13, x14, x13, eq
    cmp w9, #38
    mov x14, #O_BITAND
    csel x13, x14, x13, eq
    cmp w9, #126
    mov x14, #O_BITNOT
    csel x13, x14, x13, eq
    cmp w9, #59
    b.eq 85f                        // ';' ends the statement
    cmp w9, #45                     // - -> ->>
    b.ne 33f
    mov x13, #O_MINUS
    cmp w11, #62
    b.ne 39f
    mov x13, #O_PTR
    mov x12, #2
    add x10, x21, #2
    cmp x10, x20
    b.hs 39f
    ldrb w14, [x19, x10]
    cmp w14, #62
    b.ne 39f
    mov x13, #O_PTR2
    mov x12, #3
    b 39f
33: cmp w9, #61                     // = ==
    b.ne 34f
    mov x13, #O_EQ
    cmp w11, #61
    b.ne 39f
    mov x12, #2
    b 39f
34: cmp w9, #60                     // < <= <> <<
    b.ne 35f
    mov x13, #O_LT
    mov x12, #2
    mov x14, #O_LE
    cmp w11, #61
    b.eq 341f
    mov x14, #O_NE
    cmp w11, #62
    b.eq 341f
    mov x14, #O_LSHIFT
    cmp w11, #60
    b.eq 341f
    mov x12, #1
    b 39f
341: mov x13, x14
    b 39f
35: cmp w9, #62                     // > >= >>
    b.ne 36f
    mov x13, #O_GT
    mov x12, #2
    mov x14, #O_GE
    cmp w11, #61
    b.eq 341b
    mov x14, #O_RSHIFT
    cmp w11, #62
    b.eq 341b
    mov x12, #1
    b 39f
36: cmp w9, #33                     // !=
    b.ne 37f
    cmp w11, #61
    b.ne 95f
    mov x13, #O_NE
    mov x12, #2
    b 39f
37: cmp w9, #124                    // | ||
    b.ne 39f
    mov x13, #O_BITOR
    cmp w11, #124
    b.ne 39f
    mov x13, #O_CONCAT
    mov x12, #2
39: cbz x13, 95f
    add x21, x21, x12
    mov x9, #T_OP
    str x9, [x26, #TK_TYPE]
    str x13, [x26, #TK_AUX]
    add x0, x19, x25
    stp x0, x12, [x26, #TK_PTR]
    b 80f

40: // numbers
    ldrb w9, [x19, x21]
    cmp w9, #48
    b.ne 41f
    add x10, x21, #1
    cmp x10, x20
    b.hs 41f
    ldrb w11, [x19, x10]
    orr w11, w11, #0x20
    cmp w11, #120
    b.ne 41f
    add x10, x21, #2
    cmp x10, x20
    b.hs 41f
    ldrb w9, [x19, x10]
    bl lx_hexval
    cmp w9, #16
    b.lo 48f                        // 0x<hex>
41: mov x27, #0                     // 1 = real syntax
42: cmp x21, x20                    // digits
    b.hs 45f
    ldrb w9, [x19, x21]
    sub w10, w9, #48
    cmp w10, #9
    b.hi 43f
    add x21, x21, #1
    b 42b
43: cmp w9, #46
    b.ne 44f
    cbnz x27, 45f
    mov x27, #1
    add x21, x21, #1
    b 42b
44: orr w10, w9, #0x20              // exponent
    cmp w10, #101
    b.ne 45f
    add x10, x21, #1
    cmp x10, x20
    b.hs 45f
    ldrb w11, [x19, x10]
    cmp w11, #43
    b.eq 441f
    cmp w11, #45
    b.ne 442f
441: add x10, x10, #1
    cmp x10, x20
    b.hs 45f
    ldrb w11, [x19, x10]
442: sub w11, w11, #48
    cmp w11, #9
    b.hi 45f
    mov x27, #1
    mov x21, x10
443: cmp x21, x20
    b.hs 45f
    ldrb w9, [x19, x21]
    sub w9, w9, #48
    cmp w9, #9
    b.hi 45f
    add x21, x21, #1
    b 443b
45: cmp x21, x20                    // an identifier character right after
    b.hs 46f
    ldrb w9, [x19, x21]
    IDCHAR
    b.ne 46f
451: add x21, x21, #1
    cmp x21, x20
    b.hs 96f
    ldrb w9, [x19, x21]
    IDCHAR
    b.eq 451b
    b 96f
46: add x0, x19, x25
    sub x1, x21, x25
    stp x0, x1, [x26, #TK_PTR]
    cbnz x27, 47f
    bl lx_decimal                   // (value, overflow)
    cbnz x1, 47f
    str x0, [x26, #TK_AUX]
    mov x9, #T_INT
    str x9, [x26, #TK_TYPE]
    b 80f
47: ldp x0, x1, [x26, #TK_PTR]
    bl _flt_strtod
    str x0, [x26, #TK_AUX]
    mov x9, #T_FLOAT
    str x9, [x26, #TK_TYPE]
    b 80f
48: add x21, x21, #2                // hex
    mov x27, #0                     // value
    mov x28, #0                     // significant digits
481: cmp x21, x20
    b.hs 482f
    ldrb w9, [x19, x21]
    bl lx_hexval
    cmp w9, #16
    b.hs 482f
    add x21, x21, #1
    orr x10, x27, x28
    cbnz x10, 4811f
    cbz w9, 481b                    // leading zeros do not count
4811: add x28, x28, #1
    lsl x27, x27, #4
    orr x27, x27, x9
    b 481b
482: add x0, x19, x25
    sub x1, x21, x25
    stp x0, x1, [x26, #TK_PTR]
    cmp x28, #16
    b.hi 97f
    str x27, [x26, #TK_AUX]
    mov x9, #T_INT
    str x9, [x26, #TK_TYPE]
    b 80f

50: // quoted: ' " `  (doubled quote = one)
    mov w27, w9                     // the quote
    mov x28, #0                     // doubled quotes seen
    add x21, x21, #1
51: cmp x21, x20
    b.hs 98f
    ldrb w9, [x19, x21]
    add x21, x21, #1
    cmp w9, w27
    b.ne 51b
    cmp x21, x20
    b.hs 52f
    ldrb w9, [x19, x21]
    cmp w9, w27
    b.ne 52f
    add x21, x21, #1
    mov x28, #1
    b 51b
52: add x0, x19, x25
    add x0, x0, #1
    sub x1, x21, x25
    sub x1, x1, #2
    cbz x28, 53f
    mov w2, w27
    bl lx_undouble
53: stp x0, x1, [x26, #TK_PTR]
    mov x9, #T_STR
    cmp w27, #39
    b.eq 54f
    mov x9, #T_QID
54: str x9, [x26, #TK_TYPE]
    b 80f
55: add x21, x21, #1                // [identifier]
56: cmp x21, x20
    b.hs 98f
    ldrb w9, [x19, x21]
    add x21, x21, #1
    cmp w9, #93
    b.ne 56b
    add x0, x19, x25
    add x0, x0, #1
    sub x1, x21, x25
    sub x1, x1, #2
    stp x0, x1, [x26, #TK_PTR]
    mov x9, #T_QID
    str x9, [x26, #TK_TYPE]
    b 80f

60: // X'hex'
    add x21, x21, #2
    mov x27, #0                     // bad digit seen
61: cmp x21, x20
    b.hs 98f
    ldrb w9, [x19, x21]
    add x21, x21, #1
    cmp w9, #39
    b.eq 62f
    bl lx_hexval
    cmp w9, #16
    b.lo 61b
    mov x27, #1
    b 61b
62: sub x9, x21, x25
    sub x9, x9, #3                  // hex digits
    tst x9, #1
    b.ne 96f
    cbnz x27, 96f
    lsr x0, x9, #1
    str x0, [x26, #TK_LEN]
    add x0, x0, #1
    bl _sql_alloc
    str x0, [x26, #TK_PTR]
    add x10, x19, x25
    add x10, x10, #2                // first digit
    mov x11, x0
    ldr x12, [x26, #TK_LEN]
63: cbz x12, 64f
    ldrb w9, [x10], #1
    bl lx_hexval
    mov w13, w9
    ldrb w9, [x10], #1
    bl lx_hexval
    orr w9, w9, w13, lsl #4
    strb w9, [x11], #1
    sub x12, x12, #1
    b 63b
64: mov x9, #T_BLOB
    str x9, [x26, #TK_TYPE]
    b 80f

70: // :name @name $name
    add x21, x21, #1
71: cmp x21, x20
    b.hs 72f
    ldrb w9, [x19, x21]
    IDCHAR
    b.ne 72f
    add x21, x21, #1
    b 71b
72: sub x1, x21, x25
    cmp x1, #2
    b.lo 96f
    add x0, x19, x25
    stp x0, x1, [x26, #TK_PTR]
    mov x9, #T_VAR
    str x9, [x26, #TK_TYPE]
    str xzr, [x26, #TK_AUX]
    b 80f
75: add x21, x21, #1                // ?NNN
    mov x27, #0
    mov x28, #0                     // digits
76: cmp x21, x20
    b.hs 77f
    ldrb w9, [x19, x21]
    sub w9, w9, #48
    cmp w9, #9
    b.hi 77f
    add x21, x21, #1
    add x28, x28, #1
    mov x10, #10
    mul x27, x27, x10
    add x27, x27, x9
    lsr x10, x27, #20
    cbz x10, 76b
    mov x27, #0x100000              // clamp: too big anyway
    b 76b
77: add x0, x19, x25
    sub x1, x21, x25
    stp x0, x1, [x26, #TK_PTR]
    mov x9, #T_VAR
    str x9, [x26, #TK_TYPE]
    str x27, [x26, #TK_AUX]
    cbz x28, 80f
    cbz x27, 99f
    mov x10, #32766
    cmp x27, x10
    b.hi 99f

80: // token done: raw source span
    add x0, x19, x25
    sub x1, x21, x25
    stp x0, x1, [x26, #TK_SRC]
    b 10b

85: // ';' — the statement ends after it, except inside CREATE TRIGGER
    // ... BEGIN ... END (as sqlite3_complete: a ';' not right after END)
    mov x0, x22
    sub x1, x23, #1                 // tokens before this one
    bl lx_in_trigger
    cbz x0, 851f
    add x21, x21, #1
    mov x9, #T_SEMI
    str x9, [x26, #TK_TYPE]
    add x0, x19, x25
    mov x1, #1
    stp x0, x1, [x26, #TK_PTR]
    b 80b
851: add x21, x21, #1
    mov x9, #T_EOF
    str x9, [x26, #TK_TYPE]
    add x0, x19, x25
    stp x0, xzr, [x26, #TK_PTR]
    stp x0, xzr, [x26, #TK_SRC]
    b 91f
90: bl lx_new                       // end of input
    mov x9, #T_EOF
    str x9, [x0, #TK_TYPE]
    add x9, x19, x20
    stp x9, xzr, [x0, #TK_PTR]
    stp x9, xzr, [x0, #TK_SRC]
91: mov x0, x22
    mov x1, x23
    mov x2, x21
    LEAVE
95: add x21, x21, #1                // one bad character
96: LA x0, l_unrec                  // unrecognized token: "<text>"
    add x1, x19, x25
    sub x2, x21, x25
    LA x3, l_q
    bl _sql_msg
    bl _sql_throw
97: LA x0, l_hexbig
    add x1, x19, x25
    sub x2, x21, x25
    mov x3, #0
    bl _sql_msg
    bl _sql_throw
98: mov x21, x20                    // unterminated quote: to the end
    b 96b
99: LA x0, l_varnum
    bl _sql_throw

// token* lx_new() — append a zeroed token (x22 array, x23 n, x24 cap)
// bool lx_in_trigger(toks, n) — leaf: the n tokens start CREATE [TEMP]
// TRIGGER and the last one is not END
lx_in_trigger:
    cmp x1, #3
    b.lo 8f
    ldr x9, [x0, #TK_TYPE]
    cmp x9, #T_ID
    b.ne 8f
    ldr x9, [x0, #TK_AUX]
    cmp x9, #K_CREATE
    b.ne 8f
    add x10, x0, #TK_SIZE
    ldr x9, [x10, #TK_TYPE]
    cmp x9, #T_ID
    b.ne 8f
    ldr x9, [x10, #TK_AUX]
    cmp x9, #K_TRIGGER
    b.eq 2f
    cmp x9, #K_TEMP
    b.eq 1f
    cmp x9, #K_TEMPORARY
    b.ne 8f
1:  add x10, x10, #TK_SIZE
    ldr x9, [x10, #TK_TYPE]
    cmp x9, #T_ID
    b.ne 8f
    ldr x9, [x10, #TK_AUX]
    cmp x9, #K_TRIGGER
    b.ne 8f
2:  sub x1, x1, #1                  // the last token
    mov x9, #TK_SIZE
    madd x10, x1, x9, x0
    ldr x9, [x10, #TK_TYPE]
    cmp x9, #T_ID
    b.ne 9f
    ldr x9, [x10, #TK_AUX]
    cmp x9, #K_END
    b.eq 8f
9:  mov x0, #1
    ret
8:  mov x0, #0
    ret

lx_new:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    cmp x23, x24
    b.lo 1f
    lsl x24, x24, #1
    mov x9, #TK_SIZE
    mul x0, x24, x9
    bl _sql_alloc
    mov x19, x0
    mov x1, x22
    mov x9, #TK_SIZE
    mul x2, x23, x9
    bl _mem_copy
    mov x22, x19
1:  mov x9, #TK_SIZE
    madd x0, x23, x9, x22
    stp xzr, xzr, [x0]
    stp xzr, xzr, [x0, #16]
    stp xzr, xzr, [x0, #32]
    add x23, x23, #1
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// w9 = hex value of w9, or >= 16 — leaf (clobbers w15)
lx_hexval:
    sub w15, w9, #48
    cmp w15, #9
    b.ls 1f
    orr w15, w9, #0x20
    sub w15, w15, #97
    cmp w15, #5
    b.hi 2f
    add w15, w15, #10
1:  mov w9, w15
    ret
2:  mov w9, #16
    ret

// (value, overflow) lx_decimal(ptr, len) — leaf; digits only
lx_decimal:
    mov x2, #0
    mov x3, #10
    mov x4, #0
1:  cbz x1, 2f
    ldrb w5, [x0], #1
    sub w5, w5, #48
    sub x1, x1, #1
    umulh x6, x2, x3
    cbnz x6, 3f
    mul x2, x2, x3
    adds x2, x2, x5
    b.cs 3f
    b 1b
2:  lsr x6, x2, #63                 // >= 2^63 does not fit
    orr x4, x4, x6
    mov x0, x2
    mov x1, x4
    ret
3:  mov x4, #1
    b 1b

// (ptr, len) lx_undouble(ptr, len, quote) — copy with doubled quotes made single
lx_undouble:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    mov x19, x0
    mov x20, x1
    mov w21, w2
    add x0, x1, #1
    bl _sql_alloc
    mov x22, x0
    mov x9, #0                      // in
    mov x10, #0                     // out
1:  cmp x9, x20
    b.hs 2f
    ldrb w11, [x19, x9]
    strb w11, [x22, x10]
    add x9, x9, #1
    add x10, x10, #1
    cmp w11, w21
    b.ne 1b
    add x9, x9, #1                  // skip the second quote
    b 1b
2:  mov x0, x22
    mov x1, x10
    ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x29, x30, [sp], #48
    ret
