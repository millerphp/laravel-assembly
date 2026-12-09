# ============================================================================
#  Illuminate\Translation\Translator, JSON files only — __(), trans(),
#  trans_choice(), @lang/@endlang, @choice, app()->getLocale().
#  Contract: framework/View/ENGINE.md ("Translations").
#  x86-64 port of Translator.arm64.s.
#
#  Lines come from <LANG_PATH>/<locale>.json (LANG_PATH defaults to "lang"),
#  read once per request and cached by locale. The locale is APP_LOCALE
#  ("en" when unset); APP_FALLBACK_LOCALE (unset: none) only matters for
#  choice(), as in Laravel (group files, where it also applies, don't exist
#  here). Semantics follow Translator::get/choice/makeReplacements and
#  MessageSelector::choose (tests/blade/oracle/vendor/illuminate/translation).
#
#  Unlike arm64 (where _tr_cmp reads the caller's x21), _tr_cmp takes the
#  number slot as an explicit third argument.
# ============================================================================
.include "laravel.inc"

.equ LC_MAX,  4                     # cached locales per request
.equ LC_SIZE, 24                    # locale ptr, locale len, ARR* (0: no lines)
.equ PATH_MAX_LEN, 1024
.equ LOCALE_MAX, 64
.equ TR_SIZE, 32                    # replacement: pattern ptr/len (after ':'), value ptr/len


SECTION_CSTRING
l_en:        .asciz "en"
l_count:     .asciz "count"
l_lang:      .asciz "lang"
l_translator: .asciz "translator"
l_badjson:   .asciz "Translation file contains an invalid JSON structure"

# ---------------------------------------------------------------------------
#  locales and files
# ---------------------------------------------------------------------------
# void _lang_reset() — per request (from _view_reset); leaf
FN _lang_reset
    mov qword ptr fs:[T_lang_state], 0
    mov qword ptr fs:[T_lang_state + 8], 0
    ret

# (ptr, len) _lang_locale() — APP_LOCALE, "en" when unset or empty
FN _lang_locale
    push rbp
    mov rbp, rsp
    LSTR rdi, "APP_LOCALE"
    call _env
    test rax, rax
    jz 1f
    test rdx, rdx
    jnz 2f
1:  LA rax, l_en
    mov edx, 2
2:  pop rbp
    ret

# (ptr, len) _lang_fallback() — APP_FALLBACK_LOCALE; ptr 0 when unset or empty
FN _lang_fallback
    push rbp
    mov rbp, rsp
    LSTR rdi, "APP_FALLBACK_LOCALE"
    call _env
    test rdx, rdx
    jnz 1f
    xor eax, eax
1:  pop rbp
    ret

# ARR* _lang_table(loc_ptr, loc_len) — the locale's JSON lines, 0 if none.
# A locale with '/', '\', ".." or NUL (Laravel refuses those) has no file.
#   rbx locale, r12 its length, r13 cache entry, r14 cached count, r15 ARR*,
#   [rsp] cache index, [rsp + 8] / [rsp + 16] LANG_PATH ptr / len
FN _lang_table
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    test rbx, rbx
    jz 80f
    TLA r13, T_lang_cache
    TLDG r14, T_lang_state            # cached count
    mov qword ptr [rsp], 0
1:  cmp qword ptr [rsp], r14
    jae 10f
    cmp qword ptr [r13 + 8], r12
    jne 2f
    mov rdi, qword ptr [r13]
    mov rsi, rbx
    mov rdx, r12
    call _mem_eq
    test rax, rax
    jz 2f
    mov rax, qword ptr [r13 + 16]
    LEAVE
2:  add r13, LC_SIZE
    inc qword ptr [rsp]
    jmp 1b
    # not cached: r13 = the next free entry (if r14 < LC_MAX)
10: xor r15d, r15d                  # ARR*
    test r12, r12
    jz 30f
    cmp r12, LOCALE_MAX
    ja 30f
    xor ecx, ecx
11: movzx eax, byte ptr [rbx + rcx]
    test eax, eax
    jz 30f
    cmp eax, 47                     # '/'
    je 30f
    cmp eax, 92                     # '\'
    je 30f
    cmp eax, 46                     # ".."
    jne 12f
    lea rdx, [rcx + 1]
    cmp rdx, r12
    jae 12f
    cmp byte ptr [rbx + rdx], 46
    je 30f
12: inc rcx
    cmp rcx, r12
    jb 11b
    # <LANG_PATH>/<locale>.json
    LSTR rdi, "LANG_PATH"
    call _env
    test rdx, rdx
    jz 13f
    mov qword ptr [rsp + 8], rax
    mov qword ptr [rsp + 16], rdx
    jmp 14f
13: LA rax, l_lang
    mov qword ptr [rsp + 8], rax
    mov qword ptr [rsp + 16], 4
14: mov rax, qword ptr [rsp + 16]
    add rax, r12
    cmp rax, PATH_MAX_LEN - 8
    jae 30f
    TLA rdi, T_lang_path
    mov rsi, qword ptr [rsp + 8]
    mov rdx, qword ptr [rsp + 16]
    call _mem_copy
    mov byte ptr [rax], 47
    lea rdi, [rax + 1]
    mov rsi, rbx
    mov rdx, r12
    call _mem_copy
    mov rdi, rax
    LSTR rsi, ".json"
    call _buf_cstr
    mov byte ptr [rax], 0
    TLA rdi, T_lang_path
    call _file_read
    test rax, rax
    jz 30f
    mov rdi, rax
    mov rsi, rdx
    mov edx, 1
    call _json_decode
    cmp rax, V_ARRAY
    jne 20f
    mov r15, rdx
    jmp 30f
20: TLA rdi, T_lang_path              # Laravel throws; here: no lines
    call _str_len
    mov rdx, rax
    TLA rsi, T_lang_path
    LA rdi, l_badjson
    call _cm_report
30: cmp r14, LC_MAX
    jae 31f
    mov qword ptr [r13], rbx
    mov qword ptr [r13 + 8], r12
    mov qword ptr [r13 + 16], r15
    inc r14
    TSTG r14, T_lang_state
31: mov rax, r15
    LEAVE
80: xor eax, eax
    LEAVE

# (t,a,b) _lang_line(key_ptr, key_len, loc_ptr, loc_len) — the locale's line
# for the key; V_UNDEF when there is none (or it is null)
FN _lang_line
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov rdi, rdx
    mov rsi, rcx
    call _lang_table
    test rax, rax
    jz 8f
    mov rdi, rax
    mov esi, V_STR
    mov rdx, rbx
    mov rcx, r12
    call _arr_find
    test rax, rax
    jz 8f
    mov rdx, qword ptr [rax + 8]
    mov rcx, qword ptr [rax + 16]
    mov rax, qword ptr [rax]
    cmp rax, V_NULL
    jle 8f
    LEAVE
8:  mov rax, V_UNDEF
    xor edx, edx
    xor ecx, ecx
    LEAVE

# ---------------------------------------------------------------------------
#  Translator::get, makeReplacements
# ---------------------------------------------------------------------------
# (ptr, len) _trans_get(key_ptr, key_len, replace_ARR, loc_ptr, loc_len) —
# loc_ptr 0: the current locale. Missing (or falsy) lines give the key.
#   rbx/r12 key, r13 replace, r14/r15 locale, [rsp] .. [rsp + 16] the line
FN _trans_get
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    test r14, r14
    jnz 1f
    call _lang_locale
    mov r14, rax
    mov r15, rdx
1:  mov rdi, rbx
    mov rsi, r12
    mov rdx, r14
    mov rcx, r15
    call _lang_line
    cmp rax, V_UNDEF
    je 3f
    mov qword ptr [rsp], rax
    mov qword ptr [rsp + 8], rdx
    mov qword ptr [rsp + 16], rcx
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    call _val_truthy                # $line ?: $key
    test rax, rax
    jz 3f
    mov rdi, qword ptr [rsp]
    mov rsi, qword ptr [rsp + 8]
    mov rdx, qword ptr [rsp + 16]
    call _val_to_str
    jmp 4f
3:  mov rax, rbx
    mov rdx, r12
4:  mov rdi, rax
    mov rsi, rdx
    mov rdx, r13
    call _trans_replace
    LEAVE

# (ptr, len) _tr_case(ptr, len, upper) — Str::upper (upper = 1) or
# Str::ucfirst (0) into the arena, ASCII letters only
_tr_case:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    test r12, r12
    jz 9f
    mov rdi, r12
    call _arena_alloc
    test rax, rax
    jz 9f
    mov r14, rax
    xor ecx, ecx
1:  movzx eax, byte ptr [rbx + rcx]
    test r13, r13
    jnz 2f
    test rcx, rcx
    jnz 3f                          # ucfirst: only the first byte
2:  lea edx, [eax - 97]
    cmp edx, 26
    jae 3f
    sub eax, 32
3:  mov byte ptr [r14 + rcx], al
    inc rcx
    cmp rcx, r12
    jb 1b
    mov rbx, r14
9:  mov rax, rbx
    mov rdx, r12
    LEAVE

# (ptr, len) _trans_replace(line_ptr, line_len, replace_ARR) —
# makeReplacements(): strtr(line, [':Key' => Ucfirst(v), ':KEY' => UPPER(v),
# ':key' => v, ...]); longest pattern first, later duplicates win
#   rbx/r12 line, r13 record cursor, r14 entry, r15 records,
#   [rsp] entries end, [rsp + 8] output buffer
FN _trans_replace
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    test rdx, rdx
    jz 90f
    mov rax, qword ptr [rdx + ARR_COUNT]
    test rax, rax
    jz 90f
    mov r14, qword ptr [rdx + ARR_ENTRIES]
    imul rcx, rax, ENT_SIZE
    add rcx, r14
    mov qword ptr [rsp], rcx
    imul rdi, rax, 3 * TR_SIZE
    call _arena_alloc
    test rax, rax
    jz 90f
    mov r15, rax                    # records
    mov r13, rax                    # cursor
1:  cmp r14, qword ptr [rsp]
    jae 20f
    mov rdi, qword ptr [r14 + ENT_KEY]
    mov rsi, qword ptr [r14 + ENT_KEY + 8]
    mov rdx, qword ptr [r14 + ENT_KEY + 16]
    call _val_to_str
    mov qword ptr [r13 + 2 * TR_SIZE], rax       # ':key'
    mov qword ptr [r13 + 2 * TR_SIZE + 8], rdx
    mov rdi, qword ptr [r14 + ENT_VAL]
    mov rsi, qword ptr [r14 + ENT_VAL + 8]
    mov rdx, qword ptr [r14 + ENT_VAL + 16]
    call _val_to_str
    mov qword ptr [r13 + 2 * TR_SIZE + 16], rax
    mov qword ptr [r13 + 2 * TR_SIZE + 24], rdx
    mov rdi, qword ptr [r13 + 2 * TR_SIZE]
    mov rsi, qword ptr [r13 + 2 * TR_SIZE + 8]
    xor edx, edx
    call _tr_case
    mov qword ptr [r13], rax                     # ':Key'
    mov qword ptr [r13 + 8], rdx
    mov rdi, qword ptr [r13 + 2 * TR_SIZE + 16]
    mov rsi, qword ptr [r13 + 2 * TR_SIZE + 24]
    xor edx, edx
    call _tr_case
    mov qword ptr [r13 + 16], rax
    mov qword ptr [r13 + 24], rdx
    mov rdi, qword ptr [r13 + 2 * TR_SIZE]
    mov rsi, qword ptr [r13 + 2 * TR_SIZE + 8]
    mov edx, 1
    call _tr_case
    mov qword ptr [r13 + TR_SIZE], rax           # ':KEY'
    mov qword ptr [r13 + TR_SIZE + 8], rdx
    mov rdi, qword ptr [r13 + 2 * TR_SIZE + 16]
    mov rsi, qword ptr [r13 + 2 * TR_SIZE + 24]
    mov edx, 1
    call _tr_case
    mov qword ptr [r13 + TR_SIZE + 16], rax
    mov qword ptr [r13 + TR_SIZE + 24], rdx
    add r13, 3 * TR_SIZE
    add r14, ENT_SIZE
    jmp 1b
20: mov rdi, rbx                    # measure, then write
    mov rsi, r12
    mov rdx, r15
    mov rcx, r13
    xor r8d, r8d
    call _tr_strtr
    mov r14, rax
    lea rdi, [rax + 1]
    call _arena_alloc
    test rax, rax
    jz 90f
    mov qword ptr [rsp + 8], rax
    mov r8, rax
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r15
    mov rcx, r13
    call _tr_strtr
    mov rax, qword ptr [rsp + 8]
    mov rdx, r14
    LEAVE
90: mov rax, rbx
    mov rdx, r12
    LEAVE

# len _tr_strtr(line, line_len, recs, recs_end, out | 0) — the replaced line
# (written to out unless 0)
#   rbx/r12 line, r13/r14 records, r15 out, [rsp] i, [rsp + 8] output length,
#   [rsp + 16] best record, [rsp + 24] its pattern length,
#   [rsp + 32] bytes after the ':', [rsp + 40] record cursor
_tr_strtr:
    ENTER 48
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    mov qword ptr [rsp], 0
    mov qword ptr [rsp + 8], 0
1:  mov rax, qword ptr [rsp]
    cmp rax, r12
    jae 9f
    cmp byte ptr [rbx + rax], 58    # ':'
    jne 6f
    mov qword ptr [rsp + 16], 0
    mov qword ptr [rsp + 24], 0
    mov rcx, r12
    sub rcx, rax
    dec rcx
    mov qword ptr [rsp + 32], rcx
    mov qword ptr [rsp + 40], r13
2:  mov r10, qword ptr [rsp + 40]
    cmp r10, r14
    jae 5f
    mov rdx, qword ptr [r10 + 8]
    cmp rdx, qword ptr [rsp + 32]
    ja 4f
    cmp qword ptr [rsp + 16], 0
    je 3f
    cmp rdx, qword ptr [rsp + 24]
    jb 4f
3:  mov rsi, qword ptr [r10]
    mov rdi, qword ptr [rsp]
    lea rdi, [rbx + rdi + 1]
    call _mem_eq
    test rax, rax
    jz 4f
    mov r10, qword ptr [rsp + 40]
    mov qword ptr [rsp + 16], r10
    mov rax, qword ptr [r10 + 8]
    mov qword ptr [rsp + 24], rax
4:  add qword ptr [rsp + 40], TR_SIZE
    jmp 2b
5:  mov r10, qword ptr [rsp + 16]
    test r10, r10
    jz 6f
    mov rdx, qword ptr [r10 + 24]
    test r15, r15
    jz 51f
    mov rdi, r15
    add rdi, qword ptr [rsp + 8]
    mov rsi, qword ptr [r10 + 16]
    call _mem_copy
    mov r10, qword ptr [rsp + 16]
    mov rdx, qword ptr [r10 + 24]
51: add qword ptr [rsp + 8], rdx
    mov rax, qword ptr [rsp + 24]
    inc rax
    add qword ptr [rsp], rax
    jmp 1b
6:  mov rax, qword ptr [rsp]
    test r15, r15
    jz 7f
    movzx ecx, byte ptr [rbx + rax]
    mov rdx, qword ptr [rsp + 8]
    mov byte ptr [r15 + rdx], cl
7:  inc qword ptr [rsp + 8]
    inc qword ptr [rsp]
    jmp 1b
9:  mov rax, qword ptr [rsp + 8]
    LEAVE

# ---------------------------------------------------------------------------
#  MessageSelector
# ---------------------------------------------------------------------------
# (cond_ptr, cond_len, value_off) _tr_cond(seg, len) — the leading
# "{cond}" / "[cond]" of a segment: /^\s*[\{\[]\s*([-?\d|*,\.*]*)\s*[\}\]]/;
# value_off = -1 when there is none (leaf; returns rax, rdx, rcx)
_tr_cond:
    xor r9d, r9d
1:  cmp r9, rsi                     # \s*
    jae 8f
    movzx eax, byte ptr [rdi + r9]
    cmp eax, 32
    je 2f
    lea r10d, [eax - 9]
    cmp r10d, 5                     # \t \n \v \f \r
    jae 3f
2:  inc r9
    jmp 1b
3:  cmp eax, 123                    # { or [
    je 4f
    cmp eax, 91
    jne 8f
4:  inc r9
5:  cmp r9, rsi                     # \s*
    jae 8f
    movzx eax, byte ptr [rdi + r9]
    cmp eax, 32
    je 51f
    lea r10d, [eax - 9]
    cmp r10d, 5
    jae 52f
51: inc r9
    jmp 5b
52: mov r11, r9                     # condition start
6:  cmp r9, rsi
    jae 8f
    movzx eax, byte ptr [rdi + r9]
    lea r10d, [eax - 48]
    cmp r10d, 10
    jb 61f
    cmp eax, 45                     # -
    je 61f
    cmp eax, 63                     # ?
    je 61f
    cmp eax, 124                    # |
    je 61f
    cmp eax, 42                     # *
    je 61f
    cmp eax, 44                     # ,
    je 61f
    cmp eax, 46                     # .
    jne 62f
61: inc r9
    jmp 6b
62: mov r8, r9                      # condition end
7:  cmp r9, rsi                     # \s*
    jae 8f
    movzx eax, byte ptr [rdi + r9]
    cmp eax, 32
    je 71f
    lea r10d, [eax - 9]
    cmp r10d, 5
    jae 72f
71: inc r9
    jmp 7b
72: cmp eax, 125                    # } or ]
    je 73f
    cmp eax, 93
    jne 8f
73: lea rcx, [r9 + 1]
    lea rax, [rdi + r11]
    mov rdx, r8
    sub rdx, r11
    ret
8:  mov rcx, -1
    ret

# bool _tr_holds(cond_ptr, cond_len, num_slot) — extractFromString's test
#   rbx/r12 condition, r13 number slot, r14 from length, r15 to, [rsp] to length
FN _tr_holds
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov edx, 44
    call _mem_chr
    test rax, rax
    js 50f
    mov r14, rax                    # from = cond[0, comma)
    lea r15, [rbx + rax + 1]        # to
    mov rcx, r12
    sub rcx, rax
    dec rcx
    mov qword ptr [rsp], rcx
    # $to === '*' && $number >= $from
    cmp rcx, 1
    jne 10f
    cmp byte ptr [r15], 42
    jne 10f
    mov rdi, rbx
    mov rsi, r14
    mov rdx, r13
    call _tr_cmp
    cmp rax, 0
    jge 90f
    # $from === '*' && $number <= $to
10: cmp r14, 1
    jne 20f
    cmp byte ptr [rbx], 42
    jne 20f
    mov rdi, r15
    mov rsi, qword ptr [rsp]
    mov rdx, r13
    call _tr_cmp
    cmp rax, 0
    jle 90f
    # $number >= $from && $number <= $to
20: mov rdi, rbx
    mov rsi, r14
    mov rdx, r13
    call _tr_cmp
    cmp rax, 0
    jl 50f
    mov rdi, r15
    mov rsi, qword ptr [rsp]
    mov rdx, r13
    call _tr_cmp
    cmp rax, 0
    jle 90f
    # $condition == $number
50: mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call _tr_cmp
    test rax, rax
    sete al
    movzx eax, al
    LEAVE
90: mov eax, 1
    LEAVE

# -1/0/1 _tr_cmp(str_ptr, str_len, num_slot) — $number <=> 'str' (tail call)
_tr_cmp:
    mov r9, rsi
    mov r8, rdi
    mov ecx, V_STR
    mov rdi, qword ptr [rdx]
    mov rsi, qword ptr [rdx + 8]
    mov rdx, qword ptr [rdx + 16]
    jmp _val_compare

# idx _plural_index(loc_ptr, loc_len, num_slot) — getPluralIndex()
#   rbx/r12 locale, r13 number slot, r14 _lang_key, r15 rule,
#   [rsp] .. [rsp + 16] the number
FN _plural_index
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    test rbx, rbx
    jz 80f
    cmp r12, LOCALE_MAX
    ja 80f
    TLA r14, T_lang_key               # " <locale> "
    mov byte ptr [r14], 32
    lea rdi, [r14 + 1]
    mov rsi, rbx
    mov rdx, r12
    call _mem_copy
    mov byte ptr [rax], 32
    mov byte ptr [rax + 1], 0
    mov r15d, 1                     # rule
    LA rdi, _plural_rule1
    call _str_len
    mov rsi, rax
    LA rdi, _plural_rule1
    mov rdx, r14
    call _mem_find_cstr
    test rax, rax
    jns 10f
    mov r15d, 2
    LA rdi, _plural_rule2
    call _str_len
    mov rsi, rax
    LA rdi, _plural_rule2
    mov rdx, r14
    call _mem_find_cstr
    test rax, rax
    js 80f
    # is_numeric($number) → abs($number)
10: mov rax, qword ptr [r13]
    mov qword ptr [rsp], rax
    mov rcx, qword ptr [r13 + 8]
    mov qword ptr [rsp + 8], rcx
    mov rcx, qword ptr [r13 + 16]
    mov qword ptr [rsp + 16], rcx
    cmp rax, V_INT
    je 12f
    cmp rax, V_FLOAT
    je 13f
    cmp rax, V_STR
    je 11f
    cmp rax, V_HTML
    jne 20f
11: mov rdi, qword ptr [rsp + 8]
    mov rsi, qword ptr [rsp + 16]
    call _val_is_numeric
    test rax, rax
    jz 20f
    mov qword ptr [rsp], rax        # V_INT or V_FLOAT
    mov qword ptr [rsp + 8], rdx
    mov qword ptr [rsp + 16], 0
    cmp rax, V_FLOAT
    je 13f
12: mov rax, qword ptr [rsp + 8]
    test rax, rax
    jns 20f
    neg rax
    mov qword ptr [rsp + 8], rax
    test rax, rax
    jns 20f                         # abs(PHP_INT_MIN) is a float
    mov qword ptr [rsp], V_FLOAT
    mov rax, 0x43e0000000000000
    mov qword ptr [rsp + 8], rax
    jmp 20f
13: btr qword ptr [rsp + 8], 63
    # rule 1: $number == 1 ? 0 : 1;  rule 2: ($number == 0 || $number == 1) ? 0 : 1
20: mov rdi, qword ptr [rsp]
    mov rsi, qword ptr [rsp + 8]
    mov rdx, qword ptr [rsp + 16]
    mov ecx, V_INT
    mov r8d, 1
    xor r9d, r9d
    call _val_loose_eq
    test rax, rax
    jnz 80f
    cmp r15, 2
    jne 81f
    mov rdi, qword ptr [rsp]
    mov rsi, qword ptr [rsp + 8]
    mov rdx, qword ptr [rsp + 16]
    mov ecx, V_INT
    xor r8d, r8d
    xor r9d, r9d
    call _val_loose_eq
    test rax, rax
    jnz 80f
81: mov eax, 1
    LEAVE
80: xor eax, eax
    LEAVE

# (ptr, len) _tr_trim(ptr, len) — PHP trim() (leaf)
_tr_trim:
    mov rax, rdi
    mov rdx, rsi
1:  test rdx, rdx
    jz 9f
    movzx ecx, byte ptr [rax]
    cmp ecx, 32
    je 2f
    test ecx, ecx
    jz 2f
    lea r8d, [ecx - 9]
    cmp r8d, 3                      # \t \n \v
    jb 2f
    cmp ecx, 13
    jne 3f
2:  inc rax
    dec rdx
    jmp 1b
3:  movzx ecx, byte ptr [rax + rdx - 1]
    cmp ecx, 32
    je 4f
    test ecx, ecx
    jz 4f
    lea r8d, [ecx - 9]
    cmp r8d, 3
    jb 4f
    cmp ecx, 13
    jne 9f
4:  dec rdx
    jnz 3b
9:  ret

# (ptr, len) _trans_select(line, line_len, num_slot, loc_ptr, loc_len) —
# MessageSelector::choose(); loc_ptr 0 = no locale (plural index 0)
#   rbx/r12 line, r13 number slot, r14/r15 locale, [rsp] segment start,
#   [rsp + 8] segment length, [rsp + 16] value offset / plural index,
#   [rsp + 24] segment index
FN _trans_select
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    # 1. the first segment whose condition holds, trimmed
    mov qword ptr [rsp], 0
1:  mov rax, qword ptr [rsp]
    lea rdi, [rbx + rax]
    mov rsi, r12
    sub rsi, rax
    mov edx, 124
    call _mem_chr
    mov rcx, r12
    sub rcx, qword ptr [rsp]
    test rax, rax
    cmovs rax, rcx                  # segment length
    mov qword ptr [rsp + 8], rax
    mov rdi, qword ptr [rsp]
    add rdi, rbx
    mov rsi, rax
    call _tr_cond
    test rcx, rcx
    js 3f
    mov qword ptr [rsp + 16], rcx
    mov rdi, rax
    mov rsi, rdx
    mov rdx, r13
    call _tr_holds
    test rax, rax
    jz 3f
    mov rdi, rbx
    add rdi, qword ptr [rsp]
    add rdi, qword ptr [rsp + 16]
    mov rsi, qword ptr [rsp + 8]
    sub rsi, qword ptr [rsp + 16]
    call _tr_trim
    LEAVE
3:  mov rax, qword ptr [rsp]
    add rax, qword ptr [rsp + 8]
    inc rax
    mov qword ptr [rsp], rax
    cmp rax, r12
    jbe 1b
    # 2. the plural form, conditions stripped
    mov rdi, r14
    mov rsi, r15
    mov rdx, r13
    call _plural_index
    mov qword ptr [rsp + 16], rax
    mov qword ptr [rsp], 0          # segment start
    mov qword ptr [rsp + 24], 0     # segment index
4:  mov rax, qword ptr [rsp]
    lea rdi, [rbx + rax]
    mov rsi, r12
    sub rsi, rax
    mov edx, 124
    call _mem_chr
    mov rcx, r12
    sub rcx, qword ptr [rsp]
    mov rdx, rax
    test rax, rax
    cmovs rax, rcx
    mov qword ptr [rsp + 8], rax
    mov rcx, qword ptr [rsp + 24]
    cmp rcx, qword ptr [rsp + 16]
    je 6f
    test rdx, rdx
    js 5f                           # the last segment: there is no such form
    mov rcx, qword ptr [rsp]
    add rcx, rax
    inc rcx
    mov qword ptr [rsp], rcx
    inc qword ptr [rsp + 24]
    jmp 4b
5:  mov qword ptr [rsp + 16], 0     # fall back to the first segment
    mov qword ptr [rsp], 0
    mov qword ptr [rsp + 24], 0
    jmp 4b
6:  mov rdi, qword ptr [rsp]
    add rdi, rbx
    mov rsi, qword ptr [rsp + 8]
    call _tr_cond
    test rcx, rcx
    js 7f
    mov rax, qword ptr [rsp]
    add rax, rbx
    add rax, rcx
    mov rdx, qword ptr [rsp + 8]
    sub rdx, rcx
    LEAVE
7:  mov rax, qword ptr [rsp]
    add rax, rbx
    mov rdx, qword ptr [rsp + 8]
    LEAVE

# ---------------------------------------------------------------------------
#  functions (functions.s): (t,a,b) handler(argv, argc)
# ---------------------------------------------------------------------------
# (ptr, len) _tr_arg_locale(argv, argc, i) — argument i as a locale, or the
# current locale when it is absent or falsy ($locale ?: $this->locale)
_tr_arg_locale:
    ENTER
    cmp rdx, rsi
    jae 8f
    imul rbx, rdx, SLOT_SIZE
    add rbx, rdi
    mov rdi, qword ptr [rbx]
    mov rsi, qword ptr [rbx + 8]
    mov rdx, qword ptr [rbx + 16]
    call _val_truthy
    test rax, rax
    jz 8f
    mov rdi, qword ptr [rbx]
    mov rsi, qword ptr [rbx + 8]
    mov rdx, qword ptr [rbx + 16]
    call _val_to_str
    LEAVE
8:  call _lang_locale
    LEAVE

# ARR* _tr_arg_arr(argv, argc, i) — argument i if it is an array, else 0 (leaf)
_tr_arg_arr:
    cmp rdx, rsi
    jae 8f
    imul rdx, rdx, SLOT_SIZE
    add rdx, rdi
    cmp qword ptr [rdx], V_ARRAY
    jne 8f
    mov rax, qword ptr [rdx + 8]
    ret
8:  xor eax, eax
    ret

# Translator::get(key, replace = [], locale = null) — also trans(key, ...)
#   rbx argv, r12 argc, r13/r14 key, r15 replace
FN _tr_get_argv
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov rdi, qword ptr [rbx]
    mov rsi, qword ptr [rbx + 8]
    mov rdx, qword ptr [rbx + 16]
    call _val_to_str
    mov r13, rax
    mov r14, rdx
    mov rdi, rbx
    mov rsi, r12
    mov edx, 1
    call _tr_arg_arr
    mov r15, rax
    mov rdi, rbx
    mov rsi, r12
    mov edx, 2
    call _tr_arg_locale
    mov rcx, rax
    mov r8, rdx
    mov rdi, r13
    mov rsi, r14
    mov rdx, r15
    call _trans_get
    mov rcx, rdx
    mov rdx, rax
    mov eax, V_STR
    LEAVE

# bool _tr_key_null(argv, argc) — no first argument, or null (leaf; keeps
# rdi and rsi)
_tr_key_null:
    mov eax, 1
    test rsi, rsi
    jz 1f
    xor eax, eax
    cmp qword ptr [rdi], V_NULL
    setle al
1:  ret

# __(key = null, replace = [], locale = null) — null for a null key
FN _fn___
    call _tr_key_null                # leaf: stack alignment does not matter
    test rax, rax
    jz _tr_get_argv
    xor eax, eax                    # V_NULL
    xor edx, edx
    xor ecx, ecx
    ret

# trans(key = null, replace = [], locale = null) — the translator for a null key
FN _fn_trans
    call _tr_key_null                # leaf: stack alignment does not matter
    test rax, rax
    jz _tr_get_argv
    mov eax, V_OBJECT
    mov edx, OBJ_TRANSLATOR
    xor ecx, ecx
    ret

# trans_choice(key, number, replace = [], locale = null) — Translator::choice
#   rbx argv, r12 argc, r13/r14 key, r15 _tr_num,
#   [rsp] / [rsp + 8] the locale, later the chosen line; [rsp + 16] replace
FN _fn_trans_choice
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    cmp r12, 2
    jb 90f
    mov rdi, qword ptr [rbx]
    mov rsi, qword ptr [rbx + 8]
    mov rdx, qword ptr [rbx + 16]
    call _val_to_str
    mov r13, rax                    # key
    mov r14, rdx
    # the number; countables are counted
    TLA r15, T_tr_num
    mov rdi, qword ptr [rbx + SLOT_SIZE]
    mov rsi, qword ptr [rbx + SLOT_SIZE + 8]
    mov rdx, qword ptr [rbx + SLOT_SIZE + 16]
    cmp rdi, V_UNDEF
    jne 1f
    mov edi, V_NULL
1:  mov qword ptr [r15], rdi
    mov qword ptr [r15 + 8], rsi
    mov qword ptr [r15 + 16], rdx
    cmp rdi, V_ARRAY
    je 2f
    cmp rdi, V_TABLE
    jne 3f
2:  call _val_count
    mov qword ptr [r15], V_INT
    mov qword ptr [r15 + 8], rax
    mov qword ptr [r15 + 16], 0
    # localeForChoice: the given/current locale if it has the key, else the
    # fallback (if it has it, or not: it may be none)
3:  mov rdi, rbx
    mov rsi, r12
    mov edx, 3
    call _tr_arg_locale
    mov qword ptr [rsp], rax
    mov qword ptr [rsp + 8], rdx
    mov rdi, r13
    mov rsi, r14
    mov rcx, rdx
    mov rdx, rax
    call _lang_line
    cmp rax, V_UNDEF
    jne 5f
    call _lang_fallback
    mov qword ptr [rsp], rax
    mov qword ptr [rsp + 8], rdx
    # $line = get($key, [], $locale)
5:  mov rdi, r13
    mov rsi, r14
    xor edx, edx
    mov rcx, qword ptr [rsp]
    mov r8, qword ptr [rsp + 8]
    call _trans_get
    # choose($line, $number, $locale)
    mov rdi, rax
    mov rsi, rdx
    mov rdx, r15
    mov rcx, qword ptr [rsp]
    mov r8, qword ptr [rsp + 8]
    call _trans_select
    mov qword ptr [rsp], rax
    mov qword ptr [rsp + 8], rdx
    # $replace['count'] ??= $number
    mov rdi, rbx
    mov rsi, r12
    mov edx, 2
    call _tr_arg_arr
    mov qword ptr [rsp + 16], rax
    test rax, rax
    jz 6f
    mov rdi, rax
    mov esi, V_STR
    LA rdx, l_count
    mov ecx, 5
    call _arr_find
    test rax, rax
    jz 7f
    cmp qword ptr [rax], V_NULL
    jg 8f
7:  mov rdi, qword ptr [rsp + 16]
    call _arr_clone
    jmp 61f
6:  mov edi, 1
    call _arr_new
61: mov qword ptr [rsp + 16], rax
    mov rdi, rax
    mov esi, V_STR
    LA rdx, l_count
    mov ecx, 5
    call _arr_slot
    mov rcx, qword ptr [r15]
    mov qword ptr [rax], rcx
    mov rcx, qword ptr [r15 + 8]
    mov qword ptr [rax + 8], rcx
    mov rcx, qword ptr [r15 + 16]
    mov qword ptr [rax + 16], rcx
8:  mov rdi, qword ptr [rsp]
    mov rsi, qword ptr [rsp + 8]
    mov rdx, qword ptr [rsp + 16]
    call _trans_replace
    mov rcx, rdx
    mov rdx, rax
    mov eax, V_STR
    LEAVE
90: LSTR rdi, "trans_choice() expects at least 2 arguments"
    call _val_set_error
    xor eax, eax                    # V_NULL
    xor edx, edx
    xor ecx, ecx
    LEAVE

# app() — the application; app('translator') — the translator
FN _fn_app
    ENTER
    mov rbx, rdi
    mov r12, rsi
    call _tr_key_null
    test rax, rax
    jnz 1f
    mov rdi, qword ptr [rbx]
    mov rsi, qword ptr [rbx + 8]
    mov rdx, qword ptr [rbx + 16]
    call _val_to_str
    mov rdi, rax
    mov rsi, rdx
    LA rdx, l_translator
    call _slice_eq_cstr
    test rax, rax
    jz 8f
    mov eax, V_OBJECT
    mov edx, OBJ_TRANSLATOR
    xor ecx, ecx
    LEAVE
1:  mov eax, V_OBJECT
    mov edx, OBJ_APP
    xor ecx, ecx
    LEAVE
8:  LSTR rdi, "app(): unknown binding (only app() and app('translator') exist)"
    call _val_set_error
    xor eax, eax                    # V_NULL
    xor edx, edx
    xor ecx, ecx
    LEAVE

# ---------------------------------------------------------------------------
#  methods (Helpers' h_methods): (t,a,b) handler(recv_slot, argv, argc)
# ---------------------------------------------------------------------------
# app()->getLocale() / currentLocale(), translator->getLocale()
FN _apm_get_locale
    push rbp
    mov rbp, rsp
    call _lang_locale
    mov rcx, rdx
    mov rdx, rax
    mov eax, V_STR
    pop rbp
    ret

# app()->isLocale(locale)
#   rbx argv, r12 argc, r13/r14 the current locale
FN _apm_is_locale
    ENTER
    mov rbx, rsi
    mov r12, rdx
    call _lang_locale
    mov r13, rax
    mov r14, rdx
    xor eax, eax
    test r12, r12
    jz 9f
    mov rdi, qword ptr [rbx]
    mov rsi, qword ptr [rbx + 8]
    mov rdx, qword ptr [rbx + 16]
    call _val_to_str
    cmp rdx, r14
    jne 8f
    mov rdi, rax
    mov rsi, r13
    mov rdx, r14
    call _mem_eq
    jmp 9f
8:  xor eax, eax
9:  mov rdx, rax
    mov eax, V_BOOL
    xor ecx, ecx
    LEAVE

# translator->get(key, replace, locale) / ->choice(key, number, replace, locale)
FN _tm_get
    mov rdi, rsi
    mov rsi, rdx
    test rsi, rsi
    jnz _tr_get_argv
    xor eax, eax                    # V_NULL
    xor edx, edx
    xor ecx, ecx
    ret
FN _tm_choice
    mov rdi, rsi
    mov rsi, rdx
    jmp _fn_trans_choice

# translator->has(key, locale = null) — a non-null JSON line exists
#   rbx argv, r12 argc, r13/r14 key
FN _tm_has
    ENTER
    mov rbx, rsi
    mov r12, rdx
    xor eax, eax
    test r12, r12
    jz 9f
    mov rdi, qword ptr [rbx]
    mov rsi, qword ptr [rbx + 8]
    mov rdx, qword ptr [rbx + 16]
    call _val_to_str
    mov r13, rax
    mov r14, rdx
    mov rdi, rbx
    mov rsi, r12
    mov edx, 1
    call _tr_arg_locale
    mov rcx, rdx
    mov rdx, rax
    mov rdi, r13
    mov rsi, r14
    call _lang_line
    cmp rax, V_UNDEF
    setne al
    movzx eax, al
9:  mov rdx, rax
    mov eax, V_BOOL
    xor ecx, ecx
    LEAVE

# ---------------------------------------------------------------------------
#  directives (directives.s): cursor handler(at, end), _dir_tok parsed
# ---------------------------------------------------------------------------
# (argv, argc) _tr_dir_argv() — the directive's arguments as value slots
#   rbx ARR*, r12 count
_tr_dir_argv:
    ENTER
    call _dir_args
    test rax, rax
    jz 8f
    mov rbx, rax
    mov r12, qword ptr [rbx + ARR_COUNT]
    test r12, r12
    jz 8f
    imul rdi, r12, SLOT_SIZE
    call _arena_alloc
    test rax, rax
    jz 8f
    mov r9, qword ptr [rbx + ARR_ENTRIES]
    add r9, ENT_VAL
    mov r10, rax
    mov r11, r12
1:  mov rcx, qword ptr [r9]
    mov qword ptr [r10], rcx
    mov rcx, qword ptr [r9 + 8]
    mov qword ptr [r10 + 8], rcx
    mov rcx, qword ptr [r9 + 16]
    mov qword ptr [r10 + 16], rcx
    add r9, ENT_SIZE
    add r10, SLOT_SIZE
    dec r11
    jnz 1b
    mov rdx, r12
    LEAVE
8:  xor eax, eax
    xor edx, edx
    LEAVE

# void _tr_echo_str(t, a, b) — echo a V_STR result unescaped (leaf tail)
_tr_echo_str:
    cmp rdi, V_STR
    jne 1f
    mov rdi, rsi
    mov rsi, rdx
    jmp _echo
1:  ret

# @lang(key, replace, locale) — echo app('translator')->get(...), unescaped.
# @lang / @lang([replacements]) ... @endlang — translate the block's trimmed
# output (startTranslation / renderTranslation).
#   rbx args, r12 end, r13 args length, r14 block replacements
FN _bd_lang
    ENTER
    mov r12, rsi
    TLA rax, T_dir_tok
    mov rbx, qword ptr [rax + DT_ARGS]
    mov r13, qword ptr [rax + DT_ALEN]
    xor r14d, r14d                  # block replacements
    test rbx, rbx
    jz 5f
    test r13, r13
    jz 1f
    cmp byte ptr [rbx], 91          # '[': a block with replacements
    jne 1f
    call _dir_args
    mov rdi, rax
    xor esi, esi
    call _arg_arr
    mov r14, rax
    jmp 5f
1:  call _tr_dir_argv
    test rdx, rdx
    jz 9f
    mov rdi, rax
    mov rsi, rdx
    call _fn___
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    call _tr_echo_str
    jmp 9f
5:  mov qword ptr fs:[T_lang_state + 8], r14
    LA rdi, l_lang
    mov esi, 4
    call _cap_begin
9:  mov rdi, r12
    call _tok_next
    LEAVE

# @endlang — echo get(trim(captured), replacements)
FN _bd_endlang
    ENTER
    mov r12, rsi
    call _cap_end
    test rax, rax
    jz 9f
    mov rdi, rcx
    mov rsi, r8
    call _tr_trim
    mov rdi, rax
    mov rsi, rdx
    mov rdx, qword ptr fs:[T_lang_state + 8]
    xor ecx, ecx
    xor r8d, r8d
    call _trans_get
    mov rdi, rax
    mov rsi, rdx
    call _echo
9:  mov rdi, r12
    call _tok_next
    LEAVE

# @choice(key, number, replace, locale) — echo app('translator')->choice(...)
FN _bd_choice
    ENTER
    mov r12, rsi
    call _tr_dir_argv
    mov rdi, rax
    mov rsi, rdx
    call _fn_trans_choice
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    call _tr_echo_str
    mov rdi, r12
    call _tok_next
    LEAVE
