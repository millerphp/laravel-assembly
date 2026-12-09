// ============================================================================
//  Illuminate\Translation\Translator, JSON files only — __(), trans(),
//  trans_choice(), @lang/@endlang, @choice, app()->getLocale().
//  Contract: framework/View/ENGINE.md ("Translations").
//
//  Lines come from <LANG_PATH>/<locale>.json (LANG_PATH defaults to "lang"),
//  read once per request and cached by locale. The locale is APP_LOCALE
//  ("en" when unset); APP_FALLBACK_LOCALE (unset: none) only matters for
//  choice(), as in Laravel (group files, where it also applies, don't exist
//  here). Semantics follow Translator::get/choice/makeReplacements and
//  MessageSelector::choose (tests/blade/oracle/vendor/illuminate/translation).
// ============================================================================
.include "laravel.inc"

.equ LC_MAX,  4                     // cached locales per request
.equ LC_SIZE, 24                    // locale ptr, locale len, ARR* (0: no lines)
.equ PATH_MAX_LEN, 1024
.equ LOCALE_MAX, 64
.equ TR_SIZE, 32                    // replacement: pattern ptr/len (after ':'), value ptr/len


SECTION_CSTRING
l_en:        .asciz "en"
l_count:     .asciz "count"
l_lang:      .asciz "lang"
l_translator: .asciz "translator"
l_badjson:   .asciz "Translation file contains an invalid JSON structure"

// ---------------------------------------------------------------------------
//  locales and files
// ---------------------------------------------------------------------------
// void _lang_reset() — per request (from _view_reset); leaf
FN _lang_reset
    TLA x9, T_lang_state
    stp xzr, xzr, [x9]
    ret

// (ptr, len) _lang_locale() — APP_LOCALE, "en" when unset or empty
FN _lang_locale
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    LSTR x0, "APP_LOCALE"
    bl _env
    cbz x0, 1f
    cbnz x1, 2f
1:  LA x0, l_en
    mov x1, #2
2:  ldp x29, x30, [sp], #16
    ret

// (ptr, len) _lang_fallback() — APP_FALLBACK_LOCALE; ptr 0 when unset or empty
FN _lang_fallback
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    LSTR x0, "APP_FALLBACK_LOCALE"
    bl _env
    cbnz x1, 1f
    mov x0, #0
1:  ldp x29, x30, [sp], #16
    ret

// ARR* _lang_table(loc_ptr, loc_len) — the locale's JSON lines, 0 if none.
// A locale with '/', '\', ".." or NUL (Laravel refuses those) has no file.
FN _lang_table
    ENTER
    mov x19, x0
    mov x20, x1
    cbz x19, 80f
    TLA x21, T_lang_cache
    TLDG x22, T_lang_state            // cached count
    mov x23, #0
1:  cmp x23, x22
    b.hs 10f
    ldp x0, x1, [x21]
    cmp x1, x20
    b.ne 2f
    mov x1, x19
    mov x2, x20
    bl _mem_eq
    cbz x0, 2f
    ldr x0, [x21, #16]
    LEAVE
2:  add x21, x21, #LC_SIZE
    add x23, x23, #1
    b 1b
    // not cached: x21 = the next free entry (if x22 < LC_MAX)
10: mov x24, #0                     // ARR*
    cbz x20, 30f
    cmp x20, #LOCALE_MAX
    b.hi 30f
    mov x9, #0
11: ldrb w10, [x19, x9]
    cbz w10, 30f
    cmp w10, #47                    // '/'
    b.eq 30f
    cmp w10, #92                    // '\'
    b.eq 30f
    cmp w10, #46                    // ".."
    b.ne 12f
    add x11, x9, #1
    cmp x11, x20
    b.hs 12f
    ldrb w11, [x19, x11]
    cmp w11, #46
    b.eq 30f
12: add x9, x9, #1
    cmp x9, x20
    b.lo 11b
    // <LANG_PATH>/<locale>.json
    LSTR x0, "LANG_PATH"
    bl _env
    cbz x1, 13f
    mov x25, x0
    mov x26, x1
    b 14f
13: LA x25, l_lang
    mov x26, #4
14: add x9, x26, x20
    cmp x9, #PATH_MAX_LEN - 8
    b.hs 30f
    TLA x0, T_lang_path
    mov x1, x25
    mov x2, x26
    bl _mem_copy
    mov w9, #47
    strb w9, [x0], #1
    mov x1, x19
    mov x2, x20
    bl _mem_copy
    LSTR x1, ".json"
    bl _buf_cstr
    strb wzr, [x0]
    TLA x0, T_lang_path
    bl _file_read
    cbz x0, 30f
    mov x2, #1
    bl _json_decode
    cmp x0, #V_ARRAY
    b.ne 20f
    mov x24, x1
    b 30f
20: TLA x0, T_lang_path               // Laravel throws; here: no lines
    bl _str_len
    mov x2, x0
    TLA x1, T_lang_path
    LA x0, l_badjson
    bl _cm_report
30: cmp x22, #LC_MAX
    b.hs 31f
    stp x19, x20, [x21]
    str x24, [x21, #16]
    add x22, x22, #1
    TSTG x22, T_lang_state, x9
31: mov x0, x24
    LEAVE
80: mov x0, #0
    LEAVE

// (t,a,b) _lang_line(key_ptr, key_len, loc_ptr, loc_len) — the locale's line
// for the key; V_UNDEF when there is none (or it is null)
FN _lang_line
    ENTER
    mov x19, x0
    mov x20, x1
    mov x0, x2
    mov x1, x3
    bl _lang_table
    cbz x0, 8f
    mov x1, #V_STR
    mov x2, x19
    mov x3, x20
    bl _arr_find
    cbz x0, 8f
    ldp x9, x1, [x0]
    ldr x2, [x0, #16]
    cmp x9, #V_NULL
    b.le 8f
    mov x0, x9
    LEAVE
8:  mov x0, #V_UNDEF
    mov x1, #0
    mov x2, #0
    LEAVE

// ---------------------------------------------------------------------------
//  Translator::get, makeReplacements
// ---------------------------------------------------------------------------
// (ptr, len) _trans_get(key_ptr, key_len, replace_ARR, loc_ptr, loc_len) —
// loc_ptr 0: the current locale. Missing (or falsy) lines give the key.
FN _trans_get
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    cbnz x22, 1f
    bl _lang_locale
    mov x22, x0
    mov x23, x1
1:  mov x0, x19
    mov x1, x20
    mov x2, x22
    mov x3, x23
    bl _lang_line
    cmn x0, #1
    b.eq 3f
    mov x24, x0
    mov x25, x1
    mov x26, x2
    bl _val_truthy                  // $line ?: $key
    cbz x0, 3f
    mov x0, x24
    mov x1, x25
    mov x2, x26
    bl _val_to_str
    b 4f
3:  mov x0, x19
    mov x1, x20
4:  mov x2, x21
    bl _trans_replace
    LEAVE

// (ptr, len) _tr_case(ptr, len, upper) — Str::upper (upper = 1) or
// Str::ucfirst (0) into the arena, ASCII letters only
_tr_case:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    cbz x20, 9f
    mov x0, x20
    bl _arena_alloc
    cbz x0, 9f
    mov x22, x0
    mov x9, #0
1:  ldrb w10, [x19, x9]
    cbnz x21, 2f
    cbnz x9, 3f                     // ucfirst: only the first byte
2:  sub w11, w10, #97
    cmp w11, #26
    b.hs 3f
    sub w10, w10, #32
3:  strb w10, [x22, x9]
    add x9, x9, #1
    cmp x9, x20
    b.lo 1b
    mov x19, x22
9:  mov x0, x19
    mov x1, x20
    LEAVE

// (ptr, len) _trans_replace(line_ptr, line_len, replace_ARR) —
// makeReplacements(): strtr(line, [':Key' => Ucfirst(v), ':KEY' => UPPER(v),
// ':key' => v, ...]); longest pattern first, later duplicates win
FN _trans_replace
    ENTER
    mov x19, x0
    mov x20, x1
    cbz x2, 90f
    ldr x21, [x2, #ARR_COUNT]
    cbz x21, 90f
    ldr x22, [x2, #ARR_ENTRIES]
    mov x9, #3 * TR_SIZE
    mul x0, x21, x9
    bl _arena_alloc
    cbz x0, 90f
    mov x23, x0                     // records
    mov x24, x0                     // cursor
    mov x25, #0
1:  cmp x25, x21
    b.hs 20f
    mov x9, #ENT_SIZE
    madd x26, x25, x9, x22          // entry
    ldp x0, x1, [x26, #ENT_KEY]
    ldr x2, [x26, #ENT_KEY + 16]
    bl _val_to_str
    stp x0, x1, [x24, #2 * TR_SIZE] // ':key'
    ldp x0, x1, [x26, #ENT_VAL]
    ldr x2, [x26, #ENT_VAL + 16]
    bl _val_to_str
    stp x0, x1, [x24, #2 * TR_SIZE + 16]
    ldp x0, x1, [x24, #2 * TR_SIZE]
    mov x2, #0
    bl _tr_case
    stp x0, x1, [x24]               // ':Key'
    ldp x0, x1, [x24, #2 * TR_SIZE + 16]
    mov x2, #0
    bl _tr_case
    stp x0, x1, [x24, #16]
    ldp x0, x1, [x24, #2 * TR_SIZE]
    mov x2, #1
    bl _tr_case
    stp x0, x1, [x24, #TR_SIZE]     // ':KEY'
    ldp x0, x1, [x24, #2 * TR_SIZE + 16]
    mov x2, #1
    bl _tr_case
    stp x0, x1, [x24, #TR_SIZE + 16]
    add x24, x24, #3 * TR_SIZE
    add x25, x25, #1
    b 1b
20: mov x0, x19                     // measure, then write
    mov x1, x20
    mov x2, x23
    mov x3, x24
    mov x4, #0
    bl _tr_strtr
    mov x25, x0
    add x0, x0, #1
    bl _arena_alloc
    cbz x0, 90f
    mov x26, x0
    mov x4, x0
    mov x0, x19
    mov x1, x20
    mov x2, x23
    mov x3, x24
    bl _tr_strtr
    mov x0, x26
    mov x1, x25
    LEAVE
90: mov x0, x19
    mov x1, x20
    LEAVE

// len _tr_strtr(line, line_len, recs, recs_end, out | 0) — the replaced line
// (written to out unless 0)
_tr_strtr:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    mov x24, #0                     // i
    mov x25, #0                     // output length
1:  cmp x24, x20
    b.hs 9f
    ldrb w9, [x19, x24]
    cmp w9, #58                     // ':'
    b.ne 6f
    mov x26, #0                     // best record
    mov x27, #0                     // its pattern length
    sub x28, x20, x24
    sub x28, x28, #1                // bytes after the ':'
    mov x10, x21
2:  cmp x10, x22
    b.hs 5f
    ldp x11, x12, [x10]
    cmp x12, x28
    b.hi 4f
    cbz x26, 3f
    cmp x12, x27
    b.lo 4f
3:  stp x10, x11, [sp, #-16]!
    str x12, [sp, #-16]!
    add x0, x19, x24
    add x0, x0, #1
    mov x1, x11
    mov x2, x12
    bl _mem_eq
    ldr x12, [sp], #16
    ldp x10, x11, [sp], #16
    cbz x0, 4f
    mov x26, x10
    mov x27, x12
4:  add x10, x10, #TR_SIZE
    b 2b
5:  cbz x26, 6f
    ldp x1, x2, [x26, #16]
    cbz x23, 51f
    add x0, x23, x25
    bl _mem_copy
    ldr x2, [x26, #24]
51: add x25, x25, x2
    add x24, x24, x27
    add x24, x24, #1
    b 1b
6:  cbz x23, 7f
    ldrb w9, [x19, x24]
    strb w9, [x23, x25]
7:  add x25, x25, #1
    add x24, x24, #1
    b 1b
9:  mov x0, x25
    LEAVE

// ---------------------------------------------------------------------------
//  MessageSelector
// ---------------------------------------------------------------------------
// (cond_ptr, cond_len, value_off) _tr_cond(seg, len) — the leading
// "{cond}" / "[cond]" of a segment: /^\s*[\{\[]\s*([-?\d|*,\.*]*)\s*[\}\]]/;
// value_off = -1 when there is none (leaf)
_tr_cond:
    mov x9, #0
1:  cmp x9, x1                      // \s*
    b.hs 8f
    ldrb w10, [x0, x9]
    cmp w10, #32
    b.eq 2f
    sub w11, w10, #9
    cmp w11, #5                     // \t \n \v \f \r
    b.hs 3f
2:  add x9, x9, #1
    b 1b
3:  cmp w10, #123                   // { or [
    b.eq 4f
    cmp w10, #91
    b.ne 8f
4:  add x9, x9, #1
5:  cmp x9, x1                      // \s*
    b.hs 8f
    ldrb w10, [x0, x9]
    cmp w10, #32
    b.eq 51f
    sub w11, w10, #9
    cmp w11, #5
    b.hs 52f
51: add x9, x9, #1
    b 5b
52: mov x12, x9                     // condition start
6:  cmp x9, x1
    b.hs 8f
    ldrb w10, [x0, x9]
    sub w11, w10, #48
    cmp w11, #10
    b.lo 61f
    cmp w10, #45                    // -
    b.eq 61f
    cmp w10, #63                    // ?
    b.eq 61f
    cmp w10, #124                   // |
    b.eq 61f
    cmp w10, #42                    // *
    b.eq 61f
    cmp w10, #44                    // ,
    b.eq 61f
    cmp w10, #46                    // .
    b.ne 62f
61: add x9, x9, #1
    b 6b
62: mov x13, x9                     // condition end
7:  cmp x9, x1                      // \s*
    b.hs 8f
    ldrb w10, [x0, x9]
    cmp w10, #32
    b.eq 71f
    sub w11, w10, #9
    cmp w11, #5
    b.hs 72f
71: add x9, x9, #1
    b 7b
72: cmp w10, #125                   // } or ]
    b.eq 73f
    cmp w10, #93
    b.ne 8f
73: add x2, x9, #1
    add x0, x0, x12
    sub x1, x13, x12
    ret
8:  mov x2, #-1
    ret

// bool _tr_holds(cond_ptr, cond_len, num_slot) — extractFromString's test
FN _tr_holds
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov w2, #44
    bl _mem_chr
    tbnz x0, #63, 50f
    mov x22, x0                     // from = cond[0, comma)
    add x23, x19, x0
    add x23, x23, #1                // to
    sub x24, x20, x0
    sub x24, x24, #1
    // $to === '*' && $number >= $from
    cmp x24, #1
    b.ne 10f
    ldrb w9, [x23]
    cmp w9, #42
    b.ne 10f
    mov x0, x19
    mov x1, x22
    bl _tr_cmp
    cmp x0, #0
    b.ge 90f
    // $from === '*' && $number <= $to
10: cmp x22, #1
    b.ne 20f
    ldrb w9, [x19]
    cmp w9, #42
    b.ne 20f
    mov x0, x23
    mov x1, x24
    bl _tr_cmp
    cmp x0, #0
    b.le 90f
    // $number >= $from && $number <= $to
20: mov x0, x19
    mov x1, x22
    bl _tr_cmp
    cmp x0, #0
    b.lt 50f
    mov x0, x23
    mov x1, x24
    bl _tr_cmp
    cmp x0, #0
    b.le 90f
    // $condition == $number
50: mov x0, x19
    mov x1, x20
    bl _tr_cmp
    cmp x0, #0
    cset x0, eq
    LEAVE
90: mov x0, #1
    LEAVE

// -1/0/1 _tr_cmp(str_ptr, str_len) — $number <=> 'str' for the number in
// x21 (a slot; caller's register, read only)
_tr_cmp:
    mov x5, x1
    mov x4, x0
    mov x3, #V_STR
    ldp x0, x1, [x21]
    ldr x2, [x21, #16]
    b _val_compare

// idx _plural_index(loc_ptr, loc_len, num_slot) — getPluralIndex()
FN _plural_index
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    cbz x19, 80f
    cmp x20, #LOCALE_MAX
    b.hi 80f
    TLA x22, T_lang_key               // " <locale> "
    mov w9, #32
    strb w9, [x22]
    add x0, x22, #1
    mov x1, x19
    mov x2, x20
    bl _mem_copy
    mov w9, #32
    strb w9, [x0], #1
    strb wzr, [x0]
    mov x23, #1                     // rule
    LA x0, _plural_rule1
    bl _str_len
    mov x1, x0
    LA x0, _plural_rule1
    mov x2, x22
    bl _mem_find_cstr
    tbz x0, #63, 10f
    mov x23, #2
    LA x0, _plural_rule2
    bl _str_len
    mov x1, x0
    LA x0, _plural_rule2
    mov x2, x22
    bl _mem_find_cstr
    tbnz x0, #63, 80f
    // is_numeric($number) → abs($number)
10: ldp x24, x25, [x21]
    ldr x26, [x21, #16]
    cmp x24, #V_INT
    b.eq 12f
    cmp x24, #V_FLOAT
    b.eq 13f
    cmp x24, #V_STR
    b.eq 11f
    cmp x24, #V_HTML
    b.ne 20f
11: mov x0, x25
    mov x1, x26
    bl _val_is_numeric
    cbz x0, 20f
    mov x24, x0                     // V_INT or V_FLOAT
    mov x25, x1
    mov x26, #0
    cmp x24, #V_FLOAT
    b.eq 13f
12: cmp x25, #0
    cneg x25, x25, lt
    tbz x25, #63, 20f               // abs(PHP_INT_MIN) is a float
    mov x24, #V_FLOAT
    movz x25, #0x43e0, lsl #48
    b 20f
13: and x25, x25, #0x7fffffffffffffff
    // rule 1: $number == 1 ? 0 : 1;  rule 2: ($number == 0 || $number == 1) ? 0 : 1
20: mov x0, x24
    mov x1, x25
    mov x2, x26
    mov x3, #V_INT
    mov x4, #1
    mov x5, #0
    bl _val_loose_eq
    cbnz x0, 80f
    cmp x23, #2
    b.ne 81f
    mov x0, x24
    mov x1, x25
    mov x2, x26
    mov x3, #V_INT
    mov x4, #0
    mov x5, #0
    bl _val_loose_eq
    cbnz x0, 80f
81: mov x0, #1
    LEAVE
80: mov x0, #0
    LEAVE

// (ptr, len) _tr_trim(ptr, len) — PHP trim() (leaf)
_tr_trim:
1:  cbz x1, 9f
    ldrb w9, [x0]
    cmp w9, #32
    b.eq 2f
    cmp w9, #0
    b.eq 2f
    sub w10, w9, #9
    cmp w10, #3                     // \t \n \v
    b.lo 2f
    cmp w9, #13
    b.ne 3f
2:  add x0, x0, #1
    sub x1, x1, #1
    b 1b
3:  sub x11, x1, #1
    ldrb w9, [x0, x11]
    cmp w9, #32
    b.eq 4f
    cmp w9, #0
    b.eq 4f
    sub w10, w9, #9
    cmp w10, #3
    b.lo 4f
    cmp w9, #13
    b.ne 9f
4:  sub x1, x1, #1
    cbnz x1, 3b
9:  ret

// (ptr, len) _trans_select(line, line_len, num_slot, loc_ptr, loc_len) —
// MessageSelector::choose(); loc_ptr 0 = no locale (plural index 0)
FN _trans_select
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    // 1. the first segment whose condition holds, trimmed
    mov x24, #0                     // segment start
1:  add x0, x19, x24
    sub x1, x20, x24
    mov w2, #124
    bl _mem_chr
    sub x9, x20, x24
    cmp x0, #0
    csel x25, x0, x9, ge            // segment length
    add x0, x19, x24
    mov x1, x25
    bl _tr_cond
    tbnz x2, #63, 3f
    mov x26, x2
    mov x2, x21
    bl _tr_holds
    cbz x0, 3f
    add x0, x19, x24
    add x0, x0, x26
    sub x1, x25, x26
    bl _tr_trim
    LEAVE
3:  add x24, x24, x25
    add x24, x24, #1
    cmp x24, x20
    b.ls 1b
    // 2. the plural form, conditions stripped
    mov x0, x22
    mov x1, x23
    mov x2, x21
    bl _plural_index
    mov x26, x0
    mov x24, #0                     // segment start
    mov x27, #0                     // segment index
4:  add x0, x19, x24
    sub x1, x20, x24
    mov w2, #124
    bl _mem_chr
    sub x9, x20, x24
    cmp x0, #0
    csel x25, x0, x9, ge
    cmp x27, x26
    b.eq 6f
    tbnz x0, #63, 5f                // the last segment: there is no such form
    add x24, x24, x25
    add x24, x24, #1
    add x27, x27, #1
    b 4b
5:  mov x26, #0                     // fall back to the first segment
    mov x24, #0
    mov x27, #0
    b 4b
6:  add x0, x19, x24
    mov x1, x25
    bl _tr_cond
    tbnz x2, #63, 7f
    add x0, x19, x24
    add x0, x0, x2
    sub x1, x25, x2
    LEAVE
7:  add x0, x19, x24
    mov x1, x25
    LEAVE

// ---------------------------------------------------------------------------
//  functions (functions.s): (t,a,b) handler(argv, argc)
// ---------------------------------------------------------------------------
// (ptr, len) _tr_arg_locale(argv, argc, i) — argument i as a locale, or the
// current locale when it is absent or falsy ($locale ?: $this->locale)
_tr_arg_locale:
    ENTER
    cmp x2, x1
    b.hs 8f
    mov x9, #SLOT_SIZE
    madd x19, x2, x9, x0
    ldp x0, x1, [x19]
    ldr x2, [x19, #16]
    bl _val_truthy
    cbz x0, 8f
    ldp x0, x1, [x19]
    ldr x2, [x19, #16]
    bl _val_to_str
    LEAVE
8:  bl _lang_locale
    LEAVE

// ARR* _tr_arg_arr(argv, argc, i) — argument i if it is an array, else 0 (leaf)
_tr_arg_arr:
    cmp x2, x1
    b.hs 8f
    mov x9, #SLOT_SIZE
    madd x9, x2, x9, x0
    ldr x10, [x9]
    cmp x10, #V_ARRAY
    b.ne 8f
    ldr x0, [x9, #8]
    ret
8:  mov x0, #0
    ret

// Translator::get(key, replace = [], locale = null) — also trans(key, ...)
FN _tr_get_argv
    ENTER
    mov x19, x0
    mov x20, x1
    ldp x0, x1, [x19]
    ldr x2, [x19, #16]
    bl _val_to_str
    mov x21, x0
    mov x22, x1
    mov x0, x19
    mov x1, x20
    mov x2, #1
    bl _tr_arg_arr
    mov x23, x0
    mov x0, x19
    mov x1, x20
    mov x2, #2
    bl _tr_arg_locale
    mov x3, x0
    mov x4, x1
    mov x0, x21
    mov x1, x22
    mov x2, x23
    bl _trans_get
    mov x2, x1
    mov x1, x0
    mov x0, #V_STR
    LEAVE

// bool _tr_key_null(argv, argc) — no first argument, or null (leaf)
_tr_key_null:
    mov x9, x0
    mov x0, #1
    cbz x1, 1f
    ldr x10, [x9]
    cmp x10, #V_NULL
    cset x0, le
1:  ret

// __(key = null, replace = [], locale = null) — null for a null key
FN _fn___
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x0, x1, [sp, #16]
    bl _tr_key_null
    mov x9, x0
    ldp x0, x1, [sp, #16]
    ldp x29, x30, [sp], #32
    cbz x9, _tr_get_argv
    mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
    ret

// trans(key = null, replace = [], locale = null) — the translator for a null key
FN _fn_trans
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x0, x1, [sp, #16]
    bl _tr_key_null
    mov x9, x0
    ldp x0, x1, [sp, #16]
    ldp x29, x30, [sp], #32
    cbz x9, _tr_get_argv
    mov x0, #V_OBJECT
    mov x1, #OBJ_TRANSLATOR
    mov x2, #0
    ret

// trans_choice(key, number, replace = [], locale = null) — Translator::choice
FN _fn_trans_choice
    ENTER
    mov x19, x0
    mov x20, x1
    cmp x20, #2
    b.lo 90f
    ldp x0, x1, [x19]
    ldr x2, [x19, #16]
    bl _val_to_str
    mov x21, x0                     // key
    mov x22, x1
    // the number; countables are counted
    TLA x23, T_tr_num
    ldp x0, x1, [x19, #SLOT_SIZE]
    ldr x2, [x19, #SLOT_SIZE + 16]
    cmn x0, #1
    b.ne 1f
    mov x0, #V_NULL
1:  stp x0, x1, [x23]
    str x2, [x23, #16]
    cmp x0, #V_ARRAY
    b.eq 2f
    cmp x0, #V_TABLE
    b.ne 3f
2:  bl _val_count
    mov x1, x0
    mov x0, #V_INT
    stp x0, x1, [x23]
    str xzr, [x23, #16]
    // localeForChoice: the given/current locale if it has the key, else the
    // fallback (if it has it, or not: it may be none)
3:  mov x0, x19
    mov x1, x20
    mov x2, #3
    bl _tr_arg_locale
    mov x24, x0
    mov x25, x1
    mov x0, x21
    mov x1, x22
    mov x2, x24
    mov x3, x25
    bl _lang_line
    cmn x0, #1
    b.ne 5f
    bl _lang_fallback
    mov x24, x0
    mov x25, x1
    // $line = get($key, [], $locale)
5:  mov x0, x21
    mov x1, x22
    mov x2, #0
    mov x3, x24
    mov x4, x25
    bl _trans_get
    // choose($line, $number, $locale)
    mov x2, x23
    mov x3, x24
    mov x4, x25
    bl _trans_select
    mov x24, x0
    mov x25, x1
    // $replace['count'] ??= $number
    mov x0, x19
    mov x1, x20
    mov x2, #2
    bl _tr_arg_arr
    mov x26, x0
    cbz x26, 6f
    mov x1, #V_STR
    LA x2, l_count
    mov x3, #5
    bl _arr_find
    cbz x0, 7f
    ldr x9, [x0]
    cmp x9, #V_NULL
    b.gt 8f
7:  mov x0, x26
    bl _arr_clone
    b 61f
6:  mov x0, #1
    bl _arr_new
61: mov x26, x0
    mov x1, #V_STR
    LA x2, l_count
    mov x3, #5
    bl _arr_slot
    ldp x9, x10, [x23]
    ldr x11, [x23, #16]
    stp x9, x10, [x0]
    str x11, [x0, #16]
8:  mov x0, x24
    mov x1, x25
    mov x2, x26
    bl _trans_replace
    mov x2, x1
    mov x1, x0
    mov x0, #V_STR
    LEAVE
90: LSTR x0, "trans_choice() expects at least 2 arguments"
    bl _val_set_error
    mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
    LEAVE

// app() — the application; app('translator') — the translator
FN _fn_app
    ENTER
    mov x19, x0
    mov x20, x1
    bl _tr_key_null
    cbnz x0, 1f
    ldp x0, x1, [x19]
    ldr x2, [x19, #16]
    bl _val_to_str
    LA x2, l_translator
    bl _slice_eq_cstr
    cbz x0, 8f
    mov x0, #V_OBJECT
    mov x1, #OBJ_TRANSLATOR
    mov x2, #0
    LEAVE
1:  mov x0, #V_OBJECT
    mov x1, #OBJ_APP
    mov x2, #0
    LEAVE
8:  LSTR x0, "app(): unknown binding (only app() and app('translator') exist)"
    bl _val_set_error
    mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
    LEAVE

// ---------------------------------------------------------------------------
//  methods (Helpers' h_methods): (t,a,b) handler(recv_slot, argv, argc)
// ---------------------------------------------------------------------------
// app()->getLocale() / currentLocale(), translator->getLocale()
FN _apm_get_locale
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _lang_locale
    mov x2, x1
    mov x1, x0
    mov x0, #V_STR
    ldp x29, x30, [sp], #16
    ret

// app()->isLocale(locale)
FN _apm_is_locale
    ENTER
    mov x19, x1
    mov x20, x2
    bl _lang_locale
    mov x21, x0
    mov x22, x1
    mov x0, #0
    cbz x20, 9f
    ldp x0, x1, [x19]
    ldr x2, [x19, #16]
    bl _val_to_str
    cmp x1, x22
    b.ne 8f
    mov x1, x21
    mov x2, x22
    bl _mem_eq
    b 9f
8:  mov x0, #0
9:  mov x1, x0
    mov x0, #V_BOOL
    mov x2, #0
    LEAVE

// translator->get(key, replace, locale) / ->choice(key, number, replace, locale)
FN _tm_get
    mov x0, x1
    mov x1, x2
    cbz x1, 1f
    b _tr_get_argv
1:  mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
    ret
FN _tm_choice
    mov x0, x1
    mov x1, x2
    b _fn_trans_choice

// translator->has(key, locale = null) — a non-null JSON line exists
FN _tm_has
    ENTER
    mov x19, x1
    mov x20, x2
    mov x0, #0
    cbz x20, 9f
    ldp x0, x1, [x19]
    ldr x2, [x19, #16]
    bl _val_to_str
    mov x21, x0
    mov x22, x1
    mov x0, x19
    mov x1, x20
    mov x2, #1
    bl _tr_arg_locale
    mov x2, x0
    mov x3, x1
    mov x0, x21
    mov x1, x22
    bl _lang_line
    cmn x0, #1
    cset x0, ne
9:  mov x1, x0
    mov x0, #V_BOOL
    mov x2, #0
    LEAVE

// ---------------------------------------------------------------------------
//  directives (directives.s): cursor handler(at, end), _dir_tok parsed
// ---------------------------------------------------------------------------
// (argv, argc) _tr_dir_argv() — the directive's arguments as value slots
_tr_dir_argv:
    ENTER
    bl _dir_args
    cbz x0, 8f
    mov x19, x0
    ldr x20, [x19, #ARR_COUNT]
    cbz x20, 8f
    mov x9, #SLOT_SIZE
    mul x0, x20, x9
    bl _arena_alloc
    cbz x0, 8f
    ldr x9, [x19, #ARR_ENTRIES]
    add x9, x9, #ENT_VAL
    mov x10, x0
    mov x11, x20
1:  ldp x12, x13, [x9]
    ldr x14, [x9, #16]
    stp x12, x13, [x10]
    str x14, [x10, #16]
    add x9, x9, #ENT_SIZE
    add x10, x10, #SLOT_SIZE
    subs x11, x11, #1
    b.ne 1b
    mov x1, x20
    LEAVE
8:  mov x0, #0
    mov x1, #0
    LEAVE

// void _tr_echo_str(t, a, b) — echo a V_STR result unescaped (leaf tail)
_tr_echo_str:
    cmp x0, #V_STR
    b.ne 1f
    mov x0, x1
    mov x1, x2
    b _echo
1:  ret

// @lang(key, replace, locale) — echo app('translator')->get(...), unescaped.
// @lang / @lang([replacements]) ... @endlang — translate the block's trimmed
// output (startTranslation / renderTranslation).
FN _bd_lang
    ENTER
    mov x20, x1
    TLA x9, T_dir_tok
    ldr x19, [x9, #DT_ARGS]
    ldr x21, [x9, #DT_ALEN]
    mov x22, #0                     // block replacements
    cbz x19, 5f
    cbz x21, 1f
    ldrb w9, [x19]
    cmp w9, #91                     // '[': a block with replacements
    b.ne 1f
    bl _dir_args
    mov x1, #0
    bl _arg_arr
    mov x22, x0
    b 5f
1:  bl _tr_dir_argv
    cbz x1, 9f
    bl _fn___
    bl _tr_echo_str
    b 9f
5:  TLA x9, T_lang_state
    str x22, [x9, #8]
    LA x0, l_lang
    mov x1, #4
    bl _cap_begin
9:  mov x0, x20
    bl _tok_next
    LEAVE

// @endlang — echo get(trim(captured), replacements)
FN _bd_endlang
    ENTER
    mov x20, x1
    bl _cap_end
    cbz x0, 9f
    mov x0, x2
    mov x1, x3
    bl _tr_trim
    TLA x9, T_lang_state
    ldr x2, [x9, #8]
    mov x3, #0
    mov x4, #0
    bl _trans_get
    bl _echo
9:  mov x0, x20
    bl _tok_next
    LEAVE

// @choice(key, number, replace, locale) — echo app('translator')->choice(...)
FN _bd_choice
    ENTER
    mov x20, x1
    bl _tr_dir_argv
    bl _fn_trans_choice
    bl _tr_echo_str
    mov x0, x20
    bl _tok_next
    LEAVE
