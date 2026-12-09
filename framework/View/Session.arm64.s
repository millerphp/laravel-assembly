// ============================================================================
//  The view side of sessions: csrf_token(), csrf_field(), method_field(),
//  old(), session(), the $errors bag (ViewErrorBag, OBJ_ERRORS) and the
//  @csrf @method @error/@enderror @session/@endsession directives.
//  Storage: framework/Session/Store.arm64.s. Contract: ENGINE.md.
//
//  @error and @session keep their bookkeeping in view variables, exactly as
//  the PHP Blade compiles them to: $message / $__messageOriginal and
//  $value / $__sessionPrevious.
// ============================================================================
.include "laravel.inc"
.include "session.inc"

SECTION_CSTRING
l_message:    .asciz "message"
l_empty:      .asciz ""
l_msg_orig:   .asciz "__messageOriginal"
l_value:      .asciz "value"
l_sess_prev:  .asciz "__sessionPrevious"
l_csrf_a:     .asciz "<input type=\"hidden\" name=\"_token\" value=\""
l_csrf_b:     .asciz "\" autocomplete=\"off\">"
l_meth_a:     .asciz "<input type=\"hidden\" name=\"_method\" value=\""
l_meth_b:     .asciz "\">"

// ---------------------------------------------------------------------------
//  small helpers
// ---------------------------------------------------------------------------
// (ptr, len, present) _vs_arg_str(argv, argc, i) — argument i as a string
FN _vs_arg_str
    cmp x2, x1
    b.hs 8f
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x9, #SLOT_SIZE
    madd x9, x2, x9, x0
    ldr x0, [x9, #SLOT_T]
    ldr x1, [x9, #SLOT_A]
    ldr x2, [x9, #SLOT_B]
    bl _val_to_str
    mov x2, #1
    ldp x29, x30, [sp], #16
    ret
8:  mov x0, #0
    mov x1, #0
    mov x2, #0
    ret

// (t, a, b) _vs_arg(argv, argc, i) — argument i, V_NULL when missing
FN _vs_arg
    cmp x2, x1
    b.hs 8f
    mov x9, #SLOT_SIZE
    madd x9, x2, x9, x0
    ldr x0, [x9, #SLOT_T]
    ldr x1, [x9, #SLOT_A]
    ldr x2, [x9, #SLOT_B]
    cmn x0, #1                      // V_UNDEF reads as null
    b.ne 9f
8:  mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
9:  ret

// (V_STR, ptr, len) _vs_str_dup(ptr, len) — a request-lifetime copy (session
// data moves when the session is written to)
FN _vs_str_dup
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _arena_dup
    mov x2, x1
    mov x1, x0
    mov x0, #V_STR
    cbnz x1, 1f
    mov x2, #0                      // arena exhausted: ""
    LA x1, l_empty
1:  ldp x29, x30, [sp], #16
    ret

// (V_HTML, ptr, len) _vs_wrap(a_cstr, mid_ptr, mid_len, b_cstr) — a . mid . b
FN _vs_wrap
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    bl _str_len
    mov x23, x0
    mov x0, x22
    bl _str_len
    add x0, x0, x23
    add x0, x0, x21
    add x0, x0, #1
    bl _arena_alloc
    cbz x0, 8f
    mov x24, x0
    mov x1, x19
    bl _buf_cstr
    mov x1, x20
    mov x2, x21
    bl _mem_copy
    mov x1, x22
    bl _buf_cstr
    sub x2, x0, x24
    mov x1, x24
    mov x0, #V_HTML
    LEAVE
8:  mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
    LEAVE

// ---------------------------------------------------------------------------
//  functions (framework/View/functions.s): (t,a,b) handler(argv, argc)
// ---------------------------------------------------------------------------
// csrf_token() — starts a session when there is none
FN _fn_csrf_token
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _session_token
    mov x2, x1
    mov x1, x0
    mov x0, #V_STR
    cbnz x1, 1f
    mov x0, #V_NULL
1:  ldp x29, x30, [sp], #16
    ret

// csrf_field() — an HtmlString
FN _fn_csrf_field
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _session_token
    mov x2, x1
    mov x1, x0
    LA x0, l_csrf_a
    LA x3, l_csrf_b
    bl _vs_wrap
    ldp x29, x30, [sp], #16
    ret

// method_field($method) — an HtmlString; the method is not escaped (Laravel)
FN _fn_method_field
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x2, #0
    bl _vs_arg_str
    mov x2, x1
    mov x1, x0
    LA x0, l_meth_a
    LA x3, l_meth_b
    bl _vs_wrap
    ldp x29, x30, [sp], #16
    ret

// (t, a, b) _vs_lookup(kind, argv, argc) — the session value for the key in
// argv[0], else argv[1] (the default, null when absent)
FN _vs_lookup
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x0, x20
    mov x1, x21
    mov x2, #0
    bl _vs_arg_str
    cbz x2, 8f
    mov x2, x1
    mov x1, x0
    mov x0, x19
    mov x3, #0
    bl _session_find
    tbnz x2, #63, 8f
    bl _vs_str_dup
    LEAVE
8:  mov x0, x20
    mov x1, x21
    mov x2, #1
    bl _vs_arg
    LEAVE

// old($key, $default = null) — flashed input of the previous request;
// old() — all of it, as an array
FN _fn_old
    cbz x1, 1f
    mov x2, x1
    mov x1, x0
    mov x0, #SK_OLD
    b _vs_lookup
1:  ENTER
    mov x0, #4
    bl _arr_new
    mov x19, x0
    TLDG x20, T_sess_cur
    cbz x20, 8f
    add x21, x20, #S_DATA           // cursor
    ldr x9, [x20, #S_DLEN]
    add x22, x21, x9                // end
2:  cmp x21, x22
    b.hs 8f
    ldrh w23, [x21, #R_KLEN]
    ldrh w24, [x21, #R_VLEN]
    add x25, x21, #R_HDR            // key
    ldrb w9, [x21, #R_KIND]
    add x21, x25, x23
    add x21, x21, x24               // next record
    cmp w9, #SK_OLD
    b.ne 2b
    mov x0, x25
    mov x1, x23
    bl _vs_str_dup
    mov x26, x0
    mov x27, x1
    mov x28, x2
    mov x0, x19
    mov x1, x26
    mov x2, x27
    mov x3, x28
    bl _arr_slot
    mov x26, x0                     // value slot
    add x0, x25, x23
    mov x1, x24
    bl _vs_str_dup
    str x0, [x26, #SLOT_T]
    stp x1, x2, [x26, #SLOT_A]
    b 2b
8:  mov x0, #V_ARRAY
    mov x1, x19
    mov x2, #0
    LEAVE

// session() — the store; session($key, $default = null) — a value
FN _fn_session
    cbz x1, 1f
    mov x2, x1
    mov x1, x0
    mov x0, #SK_ANY
    b _vs_lookup
1:  mov x0, #V_OBJECT
    mov x1, #OBJ_SESSION
    mov x2, #0
    ret

// ---------------------------------------------------------------------------
//  session()->get($key, $default), ->has($key), ->token()
//  methods: (t, a, b) handler(recv_slot, argv, argc)
// ---------------------------------------------------------------------------
FN _ssm_get
    mov x0, #SK_ANY
    b _vs_lookup

FN _ssm_has
    ENTER
    mov x0, x1
    mov x1, x2
    mov x2, #0
    bl _vs_arg_str
    mov x19, #0
    cbz x2, 9f
    mov x2, x1
    mov x1, x0
    mov x0, #SK_ANY
    mov x3, #0
    bl _session_find
    mvn x9, x2
    lsr x19, x9, #63                // found <=> next >= 0
9:  mov x0, #V_BOOL
    mov x1, x19
    mov x2, #0
    LEAVE

FN _ssm_token
    b _fn_csrf_token

// ---------------------------------------------------------------------------
//  $errors — a ViewErrorBag whose default bag is the session's SK_ERROR
//  records (field => messages, in the order they were added). Methods are
//  forwarded to the default MessageBag, as in Laravel.
// ---------------------------------------------------------------------------
// (kptr, klen) _em_key(argv, argc) — argument 0 as a string, or (0, 0)
// when it is missing or null
_em_key:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    cbz x1, 2f
    ldr x9, [x0, #SLOT_T]
    cmp x9, #V_NULL
    b.le 2f                         // V_NULL, V_UNDEF
    mov x2, #0
    bl _vs_arg_str
    cbnz x2, 1f
2:  mov x0, #0
    mov x1, #0
1:  ldp x29, x30, [sp], #16
    ret

// int _em_count_key(kptr, klen) — messages for that key (kptr = 0: all)
FN _em_count_key
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, #0                     // count
    mov x22, #0                     // offset
1:  mov x0, #SK_ERROR
    mov x1, x19
    mov x2, x20
    mov x3, x22
    bl _session_find
    tbnz x2, #63, 9f
    mov x22, x2
    add x21, x21, #1
    b 1b
9:  mov x0, x21
    LEAVE

// ->has($key = null) — with no key: ->any()
FN _em_has
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x0, x1
    mov x1, x2
    bl _em_key
    bl _em_count_key
    cmp x0, #0
    cset x1, ne
    mov x0, #V_BOOL
    mov x2, #0
    ldp x29, x30, [sp], #16
    ret

FN _em_any
    mov x2, #0
    b _em_has

// ->isEmpty() / ->isNotEmpty()
FN _em_is_empty
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x2, #0
    bl _em_has
    eor x1, x1, #1
    ldp x29, x30, [sp], #16
    ret

FN _em_is_not_empty
    b _em_any

// ->count()
FN _em_count
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x0, #0
    mov x1, #0
    bl _em_count_key
    mov x1, x0
    mov x0, #V_INT
    mov x2, #0
    ldp x29, x30, [sp], #16
    ret

// ->first($key = null) — '' when there is none
FN _em_first
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x0, x1
    mov x1, x2
    bl _em_key
    bl _em_first_of
    ldp x29, x30, [sp], #16
    ret

// (t, a, b) _em_first_of(kptr, klen) — the first message ('' if none)
FN _em_first_of
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x2, x1
    mov x1, x0
    mov x0, #SK_ERROR
    mov x3, #0
    bl _session_find
    tbnz x2, #63, 8f
    bl _vs_str_dup
    ldp x29, x30, [sp], #16
    ret
8:  mov x0, #V_STR
    LA x1, l_empty
    mov x2, #0
    ldp x29, x30, [sp], #16
    ret

// ->get($key) — that field's messages; ->all() — every message (lists)
FN _em_get
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x0, x1
    mov x1, x2
    bl _em_key
    cbnz x0, 1f
    mov x1, #-1                     // no key: nothing matches
1:  bl _em_list
    ldp x29, x30, [sp], #16
    ret

FN _em_all
    mov x0, #0
    mov x1, #0
    b _em_list

// ->getBag($name) — there is only the default bag
FN _em_get_bag
    ldp x1, x2, [x0, #SLOT_A]
    ldr x0, [x0, #SLOT_T]
    ret

// (V_ARRAY, ARR*, 0) _em_list(kptr, klen) — kptr = 0: every message;
// klen = -1: none
FN _em_list
    ENTER
    mov x19, x0
    mov x20, x1
    mov x0, #4
    bl _arr_new
    mov x21, x0
    tbnz x20, #63, 8f
    mov x22, #0
1:  mov x0, #SK_ERROR
    mov x1, x19
    mov x2, x20
    mov x3, x22
    bl _session_find
    tbnz x2, #63, 8f
    mov x22, x2
    bl _vs_str_dup
    mov x23, x0
    mov x24, x1
    mov x25, x2
    mov x0, x21
    bl _arr_push
    cbz x0, 8f
    str x23, [x0, #SLOT_T]
    stp x24, x25, [x0, #SLOT_A]
    b 1b
8:  mov x0, #V_ARRAY
    mov x1, x21
    mov x2, #0
    LEAVE

// ---------------------------------------------------------------------------
//  view variables for @error ($message) and @session ($value)
// ---------------------------------------------------------------------------
// slot _vs_find(name_cstr) — the visible binding, or 0
FN _vs_find
    ENTER
    mov x19, x0
    bl _str_len
    mov x1, x0
    mov x0, x19
    bl _var_find
    LEAVE

// bool _vs_isset(name_cstr) — isset($name)
FN _vs_isset
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _vs_find
    cbz x0, 1f
    ldr x9, [x0, #SLOT_T]
    cmp x9, #V_NULL
    cset x0, gt                     // not V_UNDEF (-1), not V_NULL (0)
1:  ldp x29, x30, [sp], #16
    ret

// slot _vs_slot(name_cstr) — the binding in the current frame (created)
FN _vs_slot
    ENTER
    mov x19, x0
    bl _str_len
    mov x1, x0
    mov x0, x19
    bl _var_slot
    LEAVE

// void _vs_set(name_cstr, t, a, b) — $name = value (arrays stored as copies)
FN _vs_set
    ENTER
    mov x20, x1
    mov x21, x2
    mov x22, x3
    bl _vs_slot
    str x20, [x0, #SLOT_T]
    stp x21, x22, [x0, #SLOT_A]
    cmp x20, #V_ARRAY
    b.ne 9f
    str xzr, [x21, #ARR_OWNER]
9:  LEAVE

// void _vs_unset(name_cstr)
FN _vs_unset
    mov x1, #V_UNDEF
    mov x2, #0
    mov x3, #0
    b _vs_set

// ---------------------------------------------------------------------------
//  directives: cursor handler(at, end), the parsed directive in _dir_tok
// ---------------------------------------------------------------------------
// @csrf — echo csrf_field()
FN _bd_csrf
    ENTER
    mov x20, x1
    mov x0, #0
    mov x1, #0
    bl _fn_csrf_field
    cmp x0, #V_HTML
    b.ne 1f
    mov x0, x1
    mov x1, x2
    bl _echo
1:  mov x0, x20
    bl _tok_next
    LEAVE

// @method('PUT') — echo method_field('PUT')
FN _bd_method
    ENTER
    mov x20, x1
    bl _dir_args
    mov x1, #0
    bl _arg_str
    mov x2, x1
    mov x1, x0
    LA x0, l_meth_a
    LA x3, l_meth_b
    bl _vs_wrap
    cmp x0, #V_HTML
    b.ne 1f
    mov x0, x1
    mov x1, x2
    bl _echo
1:  mov x0, x20
    bl _tok_next
    LEAVE

// @error('field') ... @enderror — compiled Blade:
//   if ($errors->has(field)) : if (isset($message)) { $__messageOriginal =
//   $message; } $message = $errors->first(field);
FN _bd_error
    ENTER
    mov x20, x1
    bl _dir_args
    mov x1, #0
    bl _arg_str
    mov x21, x0
    mov x22, x1
    mov x2, x1
    mov x1, x0
    mov x0, #SK_ERROR
    mov x3, #0
    bl _session_find
    mov x19, #0                     // condition
    tbnz x2, #63, 7f
    LA x0, l_message
    bl _vs_isset
    cbz x0, 1f
    LA x0, l_message
    bl _vs_find
    ldp x1, x2, [x0, #SLOT_A]
    ldr x0, [x0, #SLOT_T]
    mov x3, x2
    mov x2, x1
    mov x1, x0
    LA x0, l_msg_orig
    bl _vs_set
1:  mov x0, x21
    mov x1, x22
    bl _em_first_of
    mov x3, x2
    mov x2, x1
    mov x1, x0
    LA x0, l_message
    bl _vs_set
    mov x19, #1
7:  mov x0, x19
    mov x1, x20
    bl _if_tail
    LEAVE

// @enderror — unset($message); if (isset($__messageOriginal)) { $message =
// $__messageOriginal; } endif;   ($__messageOriginal is never unset)
FN _bd_enderror
    ENTER
    mov x20, x1
    LA x0, l_message
    bl _vs_unset
    LA x0, l_msg_orig
    bl _vs_isset
    cbz x0, 1f
    LA x0, l_msg_orig
    bl _vs_find
    ldp x1, x2, [x0, #SLOT_A]
    ldr x0, [x0, #SLOT_T]
    mov x3, x2
    mov x2, x1
    mov x1, x0
    LA x0, l_message
    bl _vs_set
1:  mov x0, x20
    bl _tok_next
    LEAVE

// @session('key') ... @endsession — compiled Blade:
//   if (session()->has(key)) : if (isset($value)) { $__sessionPrevious[] =
//   $value; } $value = session()->get(key);
FN _bd_session
    ENTER
    mov x20, x1
    bl _dir_args
    mov x1, #0
    bl _arg_str
    mov x2, x1
    mov x1, x0
    mov x0, #SK_ANY
    mov x3, #0
    bl _session_find
    mov x19, #0
    tbnz x2, #63, 7f
    bl _vs_str_dup
    mov x23, x0
    mov x24, x1
    mov x25, x2
    LA x0, l_value
    bl _vs_isset
    cbz x0, 1f
    LA x0, l_sess_prev              // $__sessionPrevious[] = $value
    bl _vs_slot
    mov x21, x0
    ldr x9, [x21, #SLOT_T]
    cmp x9, #V_ARRAY
    b.eq 2f
    mov x0, #4
    bl _arr_new
    str x21, [x0, #ARR_OWNER]
    mov x9, #V_ARRAY
    str x9, [x21, #SLOT_T]
    stp x0, xzr, [x21, #SLOT_A]
2:  mov x0, x21
    bl _arr_cow
    bl _arr_push
    mov x22, x0
    LA x0, l_value
    bl _vs_find
    ldp x9, x10, [x0]
    ldr x11, [x0, #16]
    stp x9, x10, [x22]
    str x11, [x22, #16]
1:  LA x0, l_value
    mov x1, x23
    mov x2, x24
    mov x3, x25
    bl _vs_set
    mov x19, #1
7:  mov x0, x19
    mov x1, x20
    bl _if_tail
    LEAVE

// @endsession — unset($value); $value = array_pop($__sessionPrevious) when
// it is not empty; unset($__sessionPrevious) once it is
FN _bd_endsession
    ENTER
    mov x20, x1
    LA x0, l_value
    bl _vs_unset
    LA x0, l_sess_prev
    bl _vs_find
    cbz x0, 9f
    ldr x9, [x0, #SLOT_T]
    cmp x9, #V_ARRAY
    b.ne 9f
    LA x0, l_sess_prev
    bl _vs_slot
    mov x21, x0
    bl _arr_cow
    mov x22, x0
    ldr x9, [x22, #ARR_COUNT]
    cbz x9, 5f
    sub x9, x9, #1                  // array_pop
    str x9, [x22, #ARR_COUNT]
    str x9, [x22, #ARR_NEXT]
    ldr x10, [x22, #ARR_ENTRIES]
    mov x11, #ENT_SIZE
    madd x10, x9, x11, x10
    ldr x1, [x10, #ENT_VAL + SLOT_T]
    ldr x2, [x10, #ENT_VAL + SLOT_A]
    ldr x3, [x10, #ENT_VAL + SLOT_B]
    LA x0, l_value
    bl _vs_set
    ldr x9, [x22, #ARR_COUNT]
    cbnz x9, 9f
5:  LA x0, l_sess_prev
    bl _vs_unset
9:  mov x0, x20
    bl _tok_next
    LEAVE
