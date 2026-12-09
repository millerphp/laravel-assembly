# ============================================================================
#  SQL tokenizer (x86-64 port of Lexer.arm64.s) — SQLite's tokenize.c:
#  identifiers ("x" [x] `x` and bare words, keywords flagged), strings (''
#  escapes), blobs X'..', numbers (1, 1.5, .5, 1e5, 0x1F), parameters (? ?N
#  :a @a $a), operators, comments (-- and /* */). Stops after the first ';'
#  at the top level (inside CREATE TRIGGER ... BEGIN ... END a ';' is a
#  T_SEMI token instead, as sqlite3_complete).
#  Contract: framework/View/ENGINE.md, "SQL engine"; layouts: sql.inc.
#
#    (toks, ntok, consumed) _sql_lex(ptr, len)   ends with a T_EOF token;
#                                                 throws "unrecognized token: ..."
#    flags  _sql_kw_flags(id)                     1 = reserved, 2 = join keyword
#    (ptr, len) _sql_kw_text(id)                  upper-case keyword (static)
#    id     _sql_kw_lookup(ptr, len)              keyword id, 0 (D4b: quoting)
# ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"

SECTION_CONST
# keywords in K_* order: length byte, flags byte, upper-case text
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

BSS _lx_kwnames, ((K_COUNT + 1) * 24), 3

SECTION_TEXT

# entry* lx_kw_walk(id) — leaf; the table entry of keyword id, 0 past the end
# (clobbers rcx, rdx)
lx_kw_walk:
    LA rax, l_kw_table
    mov edx, 1
1:  cmp rdx, rdi
    je 2f
    movzx ecx, byte ptr [rax]
    test ecx, ecx
    jz 3f
    lea rax, [rax + rcx + 2]
    inc rdx
    jmp 1b
2:  ret
3:  xor eax, eax
    ret

# flags _sql_kw_flags(id)
FN _sql_kw_flags
    xor eax, eax
    test rdi, rdi
    jz 9f
    call lx_kw_walk
    test rax, rax
    jz 9f
    movzx eax, byte ptr [rax + 1]
9:  ret

# (ptr, len) _sql_kw_text(id) — the keyword's upper-case text
FN _sql_kw_text
    call lx_kw_walk
    movzx edx, byte ptr [rax]
    add rax, 2
    ret

# id lx_keyword(ptr, len) — leaf; 0 when the word is not a keyword
# (_sql_kw_lookup: D4b, identifier quoting)
#   r8 entry, rax id, rcx entry length, r9 entry text, rdx index
    .globl _sql_kw_lookup
_sql_kw_lookup:
lx_keyword:
    LA r8, l_kw_table
    mov eax, 1                      # id
1:  movzx ecx, byte ptr [r8]
    test ecx, ecx
    jz 8f
    cmp rcx, rsi
    jne 5f
    lea r9, [r8 + 2]
    xor edx, edx
2:  cmp rdx, rsi
    jae 9f
    movzx r10d, byte ptr [rdi + rdx]
    lea r11d, [r10 - 97]
    cmp r11d, 25
    ja 3f
    sub r10d, 32
3:  movzx r11d, byte ptr [r9 + rdx]
    cmp r10d, r11d
    jne 5f
    inc rdx
    jmp 2b
5:  lea r8, [r8 + rcx + 2]
    inc rax
    jmp 1b
8:  xor eax, eax
9:  ret

# ZF = 1 when ecx is an identifier character (alnum _ $ or >= 0x80)
# clobbers edx
.macro IDCHAR
    cmp ecx, 0x80
    jae 7781f
    cmp ecx, 95
    je 7781f
    cmp ecx, 36
    je 7781f
    lea edx, [rcx - 48]
    cmp edx, 9
    jbe 7781f
    mov edx, ecx
    or edx, 0x20
    sub edx, 97
    cmp edx, 25
    jbe 7781f
    cmp ecx, 0x7ff                  # ne
    jmp 7782f
7781: cmp ecx, ecx                  # eq
7782:
.endm

# (toks, ntok, consumed) _sql_lex(ptr, len)
#   arm x19 text = rbx, x20 len = r12, x21 i = r13, x25 token start = r15,
#   x26 token = r14; x22 tokens / x23 n / x24 cap = [rbp + LX_TOKS/N/CAP]
#   (lx_new reaches them through this frame's rbp); x27 = r8, x28 = r9
#   (only leaf helpers run while they are live). Scratch: w9 = ecx,
#   x10 = rdx, x11 = rsi, x12 = rdi, x13 = r10, x14 = r11.
.equ LX_TOKS, -96
.equ LX_N,    -88
.equ LX_CAP,  -80
FN _sql_lex
    ENTER 48
    mov rbx, rdi
    mov r12, rsi
    xor r13d, r13d
    mov qword ptr [rbp + LX_N], 0
    mov qword ptr [rbp + LX_CAP], 64
    mov edi, (64 * TK_SIZE)
    call _sql_alloc
    mov qword ptr [rbp + LX_TOKS], rax
10: # skip white space and comments
    cmp r13, r12
    jae 90f
    movzx ecx, byte ptr [rbx + r13]
    cmp ecx, 32
    je 11f
    lea edx, [rcx - 9]
    cmp edx, 4
    jbe 11f
    cmp ecx, 45                     # --
    jne 12f
    lea rdx, [r13 + 1]
    cmp rdx, r12
    jae 20f
    movzx esi, byte ptr [rbx + rdx]
    cmp esi, 45
    jne 20f
13: inc r13
    cmp r13, r12
    jae 90f
    movzx ecx, byte ptr [rbx + r13]
    cmp ecx, 10
    jne 13b
11: inc r13
    jmp 10b
12: cmp ecx, 47                     # /*
    jne 20f
    lea rdx, [r13 + 1]
    cmp rdx, r12
    jae 20f
    movzx esi, byte ptr [rbx + rdx]
    cmp esi, 42
    jne 20f
    add r13, 2
14: lea rdx, [r13 + 1]
    cmp rdx, r12
    jae 15f
    movzx ecx, byte ptr [rbx + r13]
    movzx esi, byte ptr [rbx + rdx]
    cmp ecx, 42
    jne 141f
    cmp esi, 47
    je 16f
141:
    inc r13
    jmp 14b
15: mov r13, r12                    # unterminated: to the end
    jmp 10b
16: add r13, 2
    jmp 10b

20: # a token starts at r13
    mov r15, r13
    call lx_new                     # rax = token (TK_SRC set later)
    mov r14, rax
    movzx ecx, byte ptr [rbx + r13]
    # identifiers / keywords / X'blob'
    mov edx, ecx
    or edx, 0x20
    cmp edx, 120                    # x'..'
    jne 21f
    lea rdx, [r13 + 1]
    cmp rdx, r12
    jae 21f
    movzx esi, byte ptr [rbx + rdx]
    cmp esi, 39
    je 60f
21: IDCHAR
    jne 30f
    lea edx, [rcx - 48]
    cmp edx, 9
    jbe 40f                         # digits: a number
    cmp ecx, 36
    je 70f                          # $name
22: inc r13
    cmp r13, r12
    jae 23f
    movzx ecx, byte ptr [rbx + r13]
    IDCHAR
    je 22b
23: lea rdi, [rbx + r15]
    mov rsi, r13
    sub rsi, r15
    mov qword ptr [r14 + TK_PTR], rdi
    mov qword ptr [r14 + TK_LEN], rsi
    call lx_keyword
    mov qword ptr [r14 + TK_AUX], rax
    mov qword ptr [r14 + TK_TYPE], T_ID
    jmp 80f

30: # punctuation, quotes, '.5', parameters
    cmp ecx, 39
    je 50f
    cmp ecx, 34
    je 50f
    cmp ecx, 96
    je 50f
    cmp ecx, 91
    je 55f
    cmp ecx, 46
    jne 31f
    lea rdx, [r13 + 1]              # ".5"
    cmp rdx, r12
    jae 31f
    movzx esi, byte ptr [rbx + rdx]
    sub esi, 48
    cmp esi, 9
    jbe 40f
31: cmp ecx, 63
    je 75f
    cmp ecx, 58
    je 70f
    cmp ecx, 64
    je 70f
    # operators
    lea rdx, [r13 + 1]
    xor esi, esi                    # next char (0 at the end)
    cmp rdx, r12
    jae 32f
    movzx esi, byte ptr [rbx + rdx]
32: mov edi, 1                      # length
    xor r10d, r10d                  # operator
    cmp ecx, 40
    mov r11d, O_LP
    cmove r10d, r11d
    cmp ecx, 41
    mov r11d, O_RP
    cmove r10d, r11d
    cmp ecx, 44
    mov r11d, O_COMMA
    cmove r10d, r11d
    cmp ecx, 46
    mov r11d, O_DOT
    cmove r10d, r11d
    cmp ecx, 43
    mov r11d, O_PLUS
    cmove r10d, r11d
    cmp ecx, 42
    mov r11d, O_STAR
    cmove r10d, r11d
    cmp ecx, 47
    mov r11d, O_SLASH
    cmove r10d, r11d
    cmp ecx, 37
    mov r11d, O_REM
    cmove r10d, r11d
    cmp ecx, 38
    mov r11d, O_BITAND
    cmove r10d, r11d
    cmp ecx, 126
    mov r11d, O_BITNOT
    cmove r10d, r11d
    cmp ecx, 59
    je 85f                          # ';' ends the statement
    cmp ecx, 45                     # - -> ->>
    jne 33f
    mov r10d, O_MINUS
    cmp esi, 62
    jne 39f
    mov r10d, O_PTR
    mov edi, 2
    lea rdx, [r13 + 2]
    cmp rdx, r12
    jae 39f
    movzx r11d, byte ptr [rbx + rdx]
    cmp r11d, 62
    jne 39f
    mov r10d, O_PTR2
    mov edi, 3
    jmp 39f
33: cmp ecx, 61                     # = ==
    jne 34f
    mov r10d, O_EQ
    cmp esi, 61
    jne 39f
    mov edi, 2
    jmp 39f
34: cmp ecx, 60                     # < <= <> <<
    jne 35f
    mov r10d, O_LT
    mov edi, 2
    mov r11d, O_LE
    cmp esi, 61
    je 341f
    mov r11d, O_NE
    cmp esi, 62
    je 341f
    mov r11d, O_LSHIFT
    cmp esi, 60
    je 341f
    mov edi, 1
    jmp 39f
341: mov r10d, r11d
    jmp 39f
35: cmp ecx, 62                     # > >= >>
    jne 36f
    mov r10d, O_GT
    mov edi, 2
    mov r11d, O_GE
    cmp esi, 61
    je 341b
    mov r11d, O_RSHIFT
    cmp esi, 62
    je 341b
    mov edi, 1
    jmp 39f
36: cmp ecx, 33                     # !=
    jne 37f
    cmp esi, 61
    jne 95f
    mov r10d, O_NE
    mov edi, 2
    jmp 39f
37: cmp ecx, 124                    # | ||
    jne 39f
    mov r10d, O_BITOR
    cmp esi, 124
    jne 39f
    mov r10d, O_CONCAT
    mov edi, 2
39: test r10, r10
    jz 95f
    add r13, rdi
    mov qword ptr [r14 + TK_TYPE], T_OP
    mov qword ptr [r14 + TK_AUX], r10
    lea rax, [rbx + r15]
    mov qword ptr [r14 + TK_PTR], rax
    mov qword ptr [r14 + TK_LEN], rdi
    jmp 80f

40: # numbers
    movzx ecx, byte ptr [rbx + r13]
    cmp ecx, 48
    jne 41f
    lea rdx, [r13 + 1]
    cmp rdx, r12
    jae 41f
    movzx esi, byte ptr [rbx + rdx]
    or esi, 0x20
    cmp esi, 120
    jne 41f
    lea rdx, [r13 + 2]
    cmp rdx, r12
    jae 41f
    movzx ecx, byte ptr [rbx + rdx]
    call lx_hexval
    cmp ecx, 16
    jb 48f                          # 0x<hex>
41: xor r8d, r8d                    # 1 = real syntax
42: cmp r13, r12                    # digits
    jae 45f
    movzx ecx, byte ptr [rbx + r13]
    lea edx, [rcx - 48]
    cmp edx, 9
    ja 43f
    inc r13
    jmp 42b
43: cmp ecx, 46
    jne 44f
    test r8, r8
    jnz 45f
    mov r8d, 1
    inc r13
    jmp 42b
44: mov edx, ecx                    # exponent
    or edx, 0x20
    cmp edx, 101
    jne 45f
    lea rdx, [r13 + 1]
    cmp rdx, r12
    jae 45f
    movzx esi, byte ptr [rbx + rdx]
    cmp esi, 43
    je 441f
    cmp esi, 45
    jne 442f
441: inc rdx
    cmp rdx, r12
    jae 45f
    movzx esi, byte ptr [rbx + rdx]
442: sub esi, 48
    cmp esi, 9
    ja 45f
    mov r8d, 1
    mov r13, rdx
443: cmp r13, r12
    jae 45f
    movzx ecx, byte ptr [rbx + r13]
    sub ecx, 48
    cmp ecx, 9
    ja 45f
    inc r13
    jmp 443b
45: cmp r13, r12                    # an identifier character right after
    jae 46f
    movzx ecx, byte ptr [rbx + r13]
    IDCHAR
    jne 46f
451: inc r13
    cmp r13, r12
    jae 96f
    movzx ecx, byte ptr [rbx + r13]
    IDCHAR
    je 451b
    jmp 96f
46: lea rdi, [rbx + r15]
    mov rsi, r13
    sub rsi, r15
    mov qword ptr [r14 + TK_PTR], rdi
    mov qword ptr [r14 + TK_LEN], rsi
    test r8, r8
    jnz 47f
    call lx_decimal                 # (value, overflow)
    test rdx, rdx
    jnz 47f
    mov qword ptr [r14 + TK_AUX], rax
    mov qword ptr [r14 + TK_TYPE], T_INT
    jmp 80f
47: mov rdi, qword ptr [r14 + TK_PTR]
    mov rsi, qword ptr [r14 + TK_LEN]
    call _flt_strtod
    mov qword ptr [r14 + TK_AUX], rax
    mov qword ptr [r14 + TK_TYPE], T_FLOAT
    jmp 80f
48: add r13, 2                      # hex
    xor r8d, r8d                    # value
    xor r9d, r9d                    # significant digits
481: cmp r13, r12
    jae 482f
    movzx ecx, byte ptr [rbx + r13]
    call lx_hexval
    cmp ecx, 16
    jae 482f
    inc r13
    mov rdx, r8
    or rdx, r9
    jnz 4811f
    test ecx, ecx
    jz 481b                         # leading zeros do not count
4811: inc r9
    shl r8, 4
    or r8, rcx
    jmp 481b
482: lea rdi, [rbx + r15]
    mov rsi, r13
    sub rsi, r15
    mov qword ptr [r14 + TK_PTR], rdi
    mov qword ptr [r14 + TK_LEN], rsi
    cmp r9, 16
    ja 97f
    mov qword ptr [r14 + TK_AUX], r8
    mov qword ptr [r14 + TK_TYPE], T_INT
    jmp 80f

50: # quoted: ' " `  (doubled quote = one)
    mov r8d, ecx                    # the quote
    xor r9d, r9d                    # doubled quotes seen
    inc r13
51: cmp r13, r12
    jae 98f
    movzx ecx, byte ptr [rbx + r13]
    inc r13
    cmp ecx, r8d
    jne 51b
    cmp r13, r12
    jae 52f
    movzx ecx, byte ptr [rbx + r13]
    cmp ecx, r8d
    jne 52f
    inc r13
    mov r9d, 1
    jmp 51b
52: lea rdi, [rbx + r15 + 1]
    mov rsi, r13
    sub rsi, r15
    sub rsi, 2
    test r9, r9
    jz 53f
    mov edx, r8d
    call lx_undouble
    mov rdi, rax
    mov rsi, rdx
53: mov qword ptr [r14 + TK_PTR], rdi
    mov qword ptr [r14 + TK_LEN], rsi
    movzx ecx, byte ptr [rbx + r15] # the quote again (r8 does not survive a call)
    mov eax, T_STR
    cmp ecx, 39
    je 54f
    mov eax, T_QID
54: mov qword ptr [r14 + TK_TYPE], rax
    jmp 80f
55: inc r13                         # [identifier]
56: cmp r13, r12
    jae 98f
    movzx ecx, byte ptr [rbx + r13]
    inc r13
    cmp ecx, 93
    jne 56b
    lea rdi, [rbx + r15 + 1]
    mov rsi, r13
    sub rsi, r15
    sub rsi, 2
    mov qword ptr [r14 + TK_PTR], rdi
    mov qword ptr [r14 + TK_LEN], rsi
    mov qword ptr [r14 + TK_TYPE], T_QID
    jmp 80f

60: # X'hex'
    add r13, 2
    xor r8d, r8d                    # bad digit seen
61: cmp r13, r12
    jae 98f
    movzx ecx, byte ptr [rbx + r13]
    inc r13
    cmp ecx, 39
    je 62f
    call lx_hexval
    cmp ecx, 16
    jb 61b
    mov r8d, 1
    jmp 61b
62: mov rcx, r13
    sub rcx, r15
    sub rcx, 3                      # hex digits
    test rcx, 1
    jnz 96f
    test r8, r8
    jnz 96f
    shr rcx, 1
    mov qword ptr [r14 + TK_LEN], rcx
    lea rdi, [rcx + 1]
    call _sql_alloc
    mov qword ptr [r14 + TK_PTR], rax
    lea rdx, [rbx + r15 + 2]        # first digit
    mov rsi, rax
    mov rdi, qword ptr [r14 + TK_LEN]
63: test rdi, rdi
    jz 64f
    movzx ecx, byte ptr [rdx]
    inc rdx
    call lx_hexval
    mov r10d, ecx
    movzx ecx, byte ptr [rdx]
    inc rdx
    call lx_hexval
    shl r10d, 4
    or ecx, r10d
    mov byte ptr [rsi], cl
    inc rsi
    dec rdi
    jmp 63b
64: mov qword ptr [r14 + TK_TYPE], T_BLOB
    jmp 80f

70: # :name @name $name
    inc r13
71: cmp r13, r12
    jae 72f
    movzx ecx, byte ptr [rbx + r13]
    IDCHAR
    jne 72f
    inc r13
    jmp 71b
72: mov rsi, r13
    sub rsi, r15
    cmp rsi, 2
    jb 96f
    lea rdi, [rbx + r15]
    mov qword ptr [r14 + TK_PTR], rdi
    mov qword ptr [r14 + TK_LEN], rsi
    mov qword ptr [r14 + TK_TYPE], T_VAR
    mov qword ptr [r14 + TK_AUX], 0
    jmp 80f
75: inc r13                         # ?NNN
    xor r8d, r8d
    xor r9d, r9d                    # digits
76: cmp r13, r12
    jae 77f
    movzx ecx, byte ptr [rbx + r13]
    sub ecx, 48
    cmp ecx, 9
    ja 77f
    inc r13
    inc r9
    imul r8, r8, 10
    add r8, rcx
    mov rdx, r8
    shr rdx, 20
    jz 76b
    mov r8d, 0x100000               # clamp: too big anyway
    jmp 76b
77: lea rdi, [rbx + r15]
    mov rsi, r13
    sub rsi, r15
    mov qword ptr [r14 + TK_PTR], rdi
    mov qword ptr [r14 + TK_LEN], rsi
    mov qword ptr [r14 + TK_TYPE], T_VAR
    mov qword ptr [r14 + TK_AUX], r8
    test r9, r9
    jz 80f
    test r8, r8
    jz 99f
    cmp r8, 32766
    ja 99f

80: # token done: raw source span
    lea rax, [rbx + r15]
    mov rdx, r13
    sub rdx, r15
    mov qword ptr [r14 + TK_SRC], rax
    mov qword ptr [r14 + TK_SLEN], rdx
    jmp 10b

85: # ';' — the statement ends after it, except inside CREATE TRIGGER
    # ... BEGIN ... END (as sqlite3_complete: a ';' not right after END)
    mov rdi, qword ptr [rbp + LX_TOKS]
    mov rsi, qword ptr [rbp + LX_N]
    dec rsi                         # tokens before this one
    call lx_in_trigger
    test rax, rax
    jz 851f
    inc r13
    mov qword ptr [r14 + TK_TYPE], T_SEMI
    lea rax, [rbx + r15]
    mov qword ptr [r14 + TK_PTR], rax
    mov qword ptr [r14 + TK_LEN], 1
    jmp 80b
851: inc r13
    mov qword ptr [r14 + TK_TYPE], T_EOF
    lea rax, [rbx + r15]
    mov qword ptr [r14 + TK_PTR], rax
    mov qword ptr [r14 + TK_LEN], 0
    mov qword ptr [r14 + TK_SRC], rax
    mov qword ptr [r14 + TK_SLEN], 0
    jmp 91f
90: call lx_new                     # end of input
    mov qword ptr [rax + TK_TYPE], T_EOF
    lea rcx, [rbx + r12]
    mov qword ptr [rax + TK_PTR], rcx
    mov qword ptr [rax + TK_LEN], 0
    mov qword ptr [rax + TK_SRC], rcx
    mov qword ptr [rax + TK_SLEN], 0
91: mov rax, qword ptr [rbp + LX_TOKS]
    mov rdx, qword ptr [rbp + LX_N]
    mov rcx, r13
    LEAVE
95: inc r13                         # one bad character
96: LA rdi, l_unrec                 # unrecognized token: "<text>"
    lea rsi, [rbx + r15]
    mov rdx, r13
    sub rdx, r15
    LA rcx, l_q
    call _sql_msg
    mov rdi, rax
    call _sql_throw
97: LA rdi, l_hexbig
    lea rsi, [rbx + r15]
    mov rdx, r13
    sub rdx, r15
    xor ecx, ecx
    call _sql_msg
    mov rdi, rax
    call _sql_throw
98: mov r13, r12                    # unterminated quote: to the end
    jmp 96b
99: LA rdi, l_varnum
    call _sql_throw

# bool lx_in_trigger(toks, n) — leaf: the n tokens start CREATE [TEMP]
# TRIGGER and the last one is not END (touches rax, rcx, rdx, rsi only)
lx_in_trigger:
    cmp rsi, 3
    jb 8f
    cmp qword ptr [rdi + TK_TYPE], T_ID
    jne 8f
    cmp qword ptr [rdi + TK_AUX], K_CREATE
    jne 8f
    lea rdx, [rdi + TK_SIZE]
    cmp qword ptr [rdx + TK_TYPE], T_ID
    jne 8f
    mov rcx, qword ptr [rdx + TK_AUX]
    cmp rcx, K_TRIGGER
    je 2f
    cmp rcx, K_TEMP
    je 1f
    cmp rcx, K_TEMPORARY
    jne 8f
1:  add rdx, TK_SIZE
    cmp qword ptr [rdx + TK_TYPE], T_ID
    jne 8f
    cmp qword ptr [rdx + TK_AUX], K_TRIGGER
    jne 8f
2:  dec rsi                         # the last token
    imul rdx, rsi, TK_SIZE
    add rdx, rdi
    cmp qword ptr [rdx + TK_TYPE], T_ID
    jne 9f
    cmp qword ptr [rdx + TK_AUX], K_END
    je 8f
9:  mov eax, 1
    ret
8:  xor eax, eax
    ret

# token* lx_new() — append a zeroed token. Called only from _sql_lex: the
# array, count and capacity are that frame's [rbp + LX_TOKS/N/CAP].
lx_new:
    push rbx
    mov rax, qword ptr [rbp + LX_N]
    cmp rax, qword ptr [rbp + LX_CAP]
    jb 1f
    mov rdi, qword ptr [rbp + LX_CAP]
    shl rdi, 1
    mov qword ptr [rbp + LX_CAP], rdi
    imul rdi, rdi, TK_SIZE
    call _sql_alloc
    mov rbx, rax
    mov rdi, rax
    mov rsi, qword ptr [rbp + LX_TOKS]
    mov rdx, qword ptr [rbp + LX_N]
    imul rdx, rdx, TK_SIZE
    call _mem_copy
    mov qword ptr [rbp + LX_TOKS], rbx
1:  mov rax, qword ptr [rbp + LX_N]
    imul rax, rax, TK_SIZE
    add rax, qword ptr [rbp + LX_TOKS]
    xor ecx, ecx
    mov qword ptr [rax], rcx
    mov qword ptr [rax + 8], rcx
    mov qword ptr [rax + 16], rcx
    mov qword ptr [rax + 24], rcx
    mov qword ptr [rax + 32], rcx
    mov qword ptr [rax + 40], rcx
    inc qword ptr [rbp + LX_N]
    pop rbx
    ret

# ecx = hex value of ecx, or 16 — leaf (clobbers eax only)
lx_hexval:
    lea eax, [rcx - 48]
    cmp eax, 9
    jbe 1f
    mov eax, ecx
    or eax, 0x20
    sub eax, 97
    cmp eax, 5
    ja 2f
    add eax, 10
1:  mov ecx, eax
    ret
2:  mov ecx, 16
    ret

# (value, overflow) lx_decimal(ptr, len) — leaf; digits only
#   r8 value, r9 overflow (rdx is mul's high half)
lx_decimal:
    xor r8d, r8d
    xor r9d, r9d
    mov r10d, 10
1:  test rsi, rsi
    jz 2f
    movzx ecx, byte ptr [rdi]
    inc rdi
    sub ecx, 48
    dec rsi
    mov rax, r8
    mul r10
    test rdx, rdx
    jnz 3f
    mov r8, rax
    add r8, rcx
    jc 3f
    jmp 1b
2:  mov rax, r8                     # >= 2^63 does not fit
    shr rax, 63
    or r9, rax
    mov rax, r8
    mov rdx, r9
    ret
3:  mov r9d, 1
    jmp 1b

# (ptr, len) lx_undouble(ptr, len, quote) — copy with doubled quotes made single
lx_undouble:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13d, edx
    lea rdi, [rsi + 1]
    call _sql_alloc
    xor ecx, ecx                    # in
    xor edx, edx                    # out
1:  cmp rcx, r12
    jae 2f
    movzx esi, byte ptr [rbx + rcx]
    mov byte ptr [rax + rdx], sil
    inc rcx
    inc rdx
    cmp esi, r13d
    jne 1b
    inc rcx                         # skip the second quote
    jmp 1b
2:  pop r13
    pop r12
    pop rbx
    ret
