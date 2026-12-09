# ============================================================================
#  The view side of sessions: csrf_token(), csrf_field(), method_field(),
#  old(), session(), the $errors bag (ViewErrorBag, OBJ_ERRORS) and the
#  @csrf @method @error/@enderror @session/@endsession directives.
#  Storage: framework/Session/Store.x86_64.s. Contract: ENGINE.md.
#  x86-64 port of Session.arm64.s.
#
#  @error and @session keep their bookkeeping in view variables, exactly as
#  the PHP Blade compiles them to: $message / $__messageOriginal and
#  $value / $__sessionPrevious.
# ============================================================================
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

# ---------------------------------------------------------------------------
#  small helpers
# ---------------------------------------------------------------------------
# (ptr, len, present) _vs_arg_str(argv, argc, i) — argument i as a string
FN _vs_arg_str
    cmp rdx, rsi
    jae 8f
    ENTER
    imul rdx, rdx, SLOT_SIZE
    add rdx, rdi
    mov rdi, qword ptr [rdx + SLOT_T]
    mov rsi, qword ptr [rdx + SLOT_A]
    mov rdx, qword ptr [rdx + SLOT_B]
    call _val_to_str
    mov ecx, 1
    LEAVE
8:  xor eax, eax
    xor edx, edx
    xor ecx, ecx
    ret

# (t, a, b) _vs_arg(argv, argc, i) — argument i, V_NULL when missing
FN _vs_arg
    cmp rdx, rsi
    jae 8f
    imul rdx, rdx, SLOT_SIZE
    add rdi, rdx
    mov rax, qword ptr [rdi + SLOT_T]
    mov rdx, qword ptr [rdi + SLOT_A]
    mov rcx, qword ptr [rdi + SLOT_B]
    cmp rax, V_UNDEF                # V_UNDEF reads as null
    jne 9f
8:  mov eax, V_NULL
    xor edx, edx
    xor ecx, ecx
9:  ret

# (V_STR, ptr, len) _vs_str_dup(ptr, len) — a request-lifetime copy (session
# data moves when the session is written to)
FN _vs_str_dup
    ENTER
    call _arena_dup
    mov rcx, rdx
    mov rdx, rax
    mov eax, V_STR
    test rdx, rdx
    jnz 1f
    xor ecx, ecx                    # arena exhausted: ""
    LA rdx, l_empty
1:  LEAVE

# (V_HTML, ptr, len) _vs_wrap(a_cstr, mid_ptr, mid_len, b_cstr) — a . mid . b
# rbx = a, r12 = mid, r13 = mid length, r14 = b, r15 = len(a); [rsp] buffer
FN _vs_wrap
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    call _str_len
    mov r15, rax
    mov rdi, r14
    call _str_len
    add rax, r15
    add rax, r13
    lea rdi, [rax + 1]
    call _arena_alloc
    test rax, rax
    jz 8f
    mov qword ptr [rsp], rax
    mov rdi, rax
    mov rsi, rbx
    call _buf_cstr
    mov rdi, rax
    mov rsi, r12
    mov rdx, r13
    call _mem_copy
    mov rdi, rax
    mov rsi, r14
    call _buf_cstr
    mov rdx, qword ptr [rsp]
    mov rcx, rax
    sub rcx, rdx
    mov eax, V_HTML
    LEAVE
8:  mov eax, V_NULL
    xor edx, edx
    xor ecx, ecx
    LEAVE

# ---------------------------------------------------------------------------
#  functions (framework/View/functions.s): (t,a,b) handler(argv, argc)
# ---------------------------------------------------------------------------
# csrf_token() — starts a session when there is none
FN _fn_csrf_token
    ENTER
    call _session_token
    mov rcx, rdx
    mov rdx, rax
    mov eax, V_STR
    test rdx, rdx
    jnz 1f
    mov eax, V_NULL
1:  LEAVE

# csrf_field() — an HtmlString
FN _fn_csrf_field
    ENTER
    call _session_token
    mov rsi, rax                    # rdx = len
    LA rdi, l_csrf_a
    LA rcx, l_csrf_b
    call _vs_wrap
    LEAVE

# method_field($method) — an HtmlString; the method is not escaped (Laravel)
FN _fn_method_field
    ENTER
    xor edx, edx
    call _vs_arg_str
    mov rsi, rax                    # rdx = len
    LA rdi, l_meth_a
    LA rcx, l_meth_b
    call _vs_wrap
    LEAVE

# (t, a, b) _vs_lookup(kind, argv, argc) — the session value for the key in
# argv[0], else argv[1] (the default, null when absent)
FN _vs_lookup
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, r12
    mov rsi, r13
    xor edx, edx
    call _vs_arg_str
    test rcx, rcx
    jz 8f
    mov rdi, rbx
    mov rsi, rax                    # rdx = klen
    xor ecx, ecx
    call _session_find
    test rcx, rcx
    js 8f
    mov rdi, rax
    mov rsi, rdx
    call _vs_str_dup
    LEAVE
8:  mov rdi, r12
    mov rsi, r13
    mov edx, 1
    call _vs_arg
    LEAVE

# old($key, $default = null) — flashed input of the previous request;
# old() — all of it, as an array
# rbx = ARR*, r12 = cursor, r13 = end, r14 = key length, r15 = value length;
# [rsp] key, [rsp+8] value slot
FN _fn_old
    test rsi, rsi
    jz 1f
    mov rdx, rsi
    mov rsi, rdi
    mov edi, SK_OLD
    jmp _vs_lookup
1:  ENTER 16
    mov edi, 4
    call _arr_new
    mov rbx, rax
    TLDG rax, T_sess_cur
    test rax, rax
    jz 8f
    lea r12, [rax + S_DATA]         # cursor
    mov r13, qword ptr [rax + S_DLEN]
    add r13, r12                    # end
2:  cmp r12, r13
    jae 8f
    movzx r14d, word ptr [r12 + R_KLEN]
    movzx r15d, word ptr [r12 + R_VLEN]
    lea rcx, [r12 + R_HDR]          # key
    mov qword ptr [rsp], rcx
    movzx eax, byte ptr [r12 + R_KIND]
    lea r12, [rcx + r14]
    add r12, r15                    # next record
    cmp eax, SK_OLD
    jne 2b
    mov rdi, rcx
    mov rsi, r14
    call _vs_str_dup
    mov rdi, rbx
    mov rsi, rax                    # key (t, a, b) = rsi, rdx, rcx
    call _arr_slot
    mov qword ptr [rsp + 8], rax    # value slot
    mov rdi, qword ptr [rsp]
    add rdi, r14
    mov rsi, r15
    call _vs_str_dup
    mov r8, qword ptr [rsp + 8]
    mov qword ptr [r8 + SLOT_T], rax
    mov qword ptr [r8 + SLOT_A], rdx
    mov qword ptr [r8 + SLOT_B], rcx
    jmp 2b
8:  mov eax, V_ARRAY
    mov rdx, rbx
    xor ecx, ecx
    LEAVE

# session() — the store; session($key, $default = null) — a value
FN _fn_session
    test rsi, rsi
    jz 1f
    mov rdx, rsi
    mov rsi, rdi
    mov edi, SK_ANY
    jmp _vs_lookup
1:  mov eax, V_OBJECT
    mov edx, OBJ_SESSION
    xor ecx, ecx
    ret

# ---------------------------------------------------------------------------
#  session()->get($key, $default), ->has($key), ->token()
#  methods: (t, a, b) handler(recv_slot, argv, argc)
# ---------------------------------------------------------------------------
FN _ssm_get
    mov edi, SK_ANY
    jmp _vs_lookup

FN _ssm_has
    ENTER
    mov rdi, rsi
    mov rsi, rdx
    xor edx, edx
    call _vs_arg_str
    xor ebx, ebx
    test rcx, rcx
    jz 9f
    mov rsi, rax                    # rdx = klen
    mov edi, SK_ANY
    xor ecx, ecx
    call _session_find
    mov rbx, rcx
    not rbx
    shr rbx, 63                     # found <=> next >= 0
9:  mov eax, V_BOOL
    mov rdx, rbx
    xor ecx, ecx
    LEAVE

FN _ssm_token
    jmp _fn_csrf_token

# ---------------------------------------------------------------------------
#  $errors — a ViewErrorBag whose default bag is the session's SK_ERROR
#  records (field => messages, in the order they were added). Methods are
#  forwarded to the default MessageBag, as in Laravel.
# ---------------------------------------------------------------------------
# (kptr, klen) _em_key(argv, argc) — argument 0 as a string, or (0, 0)
# when it is missing or null
_em_key:
    ENTER
    test rsi, rsi
    jz 2f
    cmp qword ptr [rdi + SLOT_T], V_NULL
    jle 2f                          # V_NULL, V_UNDEF
    xor edx, edx
    call _vs_arg_str
    test rcx, rcx
    jnz 1f
2:  xor eax, eax
    xor edx, edx
1:  LEAVE

# int _em_count_key(kptr, klen) — messages for that key (kptr = 0: all)
FN _em_count_key
    ENTER
    mov rbx, rdi
    mov r12, rsi
    xor r13d, r13d                  # count
    xor r14d, r14d                  # offset
1:  mov edi, SK_ERROR
    mov rsi, rbx
    mov rdx, r12
    mov rcx, r14
    call _session_find
    test rcx, rcx
    js 9f
    mov r14, rcx
    inc r13
    jmp 1b
9:  mov rax, r13
    LEAVE

# ->has($key = null) — with no key: ->any()
FN _em_has
    ENTER
    mov rdi, rsi
    mov rsi, rdx
    call _em_key
    mov rdi, rax
    mov rsi, rdx
    call _em_count_key
    xor edx, edx
    test rax, rax
    setne dl
    mov eax, V_BOOL
    xor ecx, ecx
    LEAVE

FN _em_any
    xor edx, edx
    jmp _em_has

# ->isEmpty() / ->isNotEmpty()
FN _em_is_empty
    ENTER
    xor edx, edx
    call _em_has
    xor rdx, 1
    LEAVE

FN _em_is_not_empty
    jmp _em_any

# ->count()
FN _em_count
    ENTER
    xor edi, edi
    xor esi, esi
    call _em_count_key
    mov rdx, rax
    mov eax, V_INT
    xor ecx, ecx
    LEAVE

# ->first($key = null) — '' when there is none
FN _em_first
    ENTER
    mov rdi, rsi
    mov rsi, rdx
    call _em_key
    mov rdi, rax
    mov rsi, rdx
    call _em_first_of
    LEAVE

# (t, a, b) _em_first_of(kptr, klen) — the first message ('' if none)
FN _em_first_of
    ENTER
    mov rdx, rsi
    mov rsi, rdi
    mov edi, SK_ERROR
    xor ecx, ecx
    call _session_find
    test rcx, rcx
    js 8f
    mov rdi, rax
    mov rsi, rdx
    call _vs_str_dup
    LEAVE
8:  mov eax, V_STR
    LA rdx, l_empty
    xor ecx, ecx
    LEAVE

# ->get($key) — that field's messages; ->all() — every message (lists)
FN _em_get
    ENTER
    mov rdi, rsi
    mov rsi, rdx
    call _em_key
    test rax, rax
    jnz 1f
    mov rdx, -1                     # no key: nothing matches
1:  mov rdi, rax
    mov rsi, rdx
    call _em_list
    LEAVE

FN _em_all
    xor edi, edi
    xor esi, esi
    jmp _em_list

# ->getBag($name) — there is only the default bag
FN _em_get_bag
    mov rax, qword ptr [rdi + SLOT_T]
    mov rdx, qword ptr [rdi + SLOT_A]
    mov rcx, qword ptr [rdi + SLOT_B]
    ret

# (V_ARRAY, ARR*, 0) _em_list(kptr, klen) — kptr = 0: every message;
# klen = -1: none
# rbx = kptr, r12 = klen, r13 = ARR*, r14 = offset, r15 = message t;
# [rsp] message a, [rsp+8] message b
FN _em_list
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov edi, 4
    call _arr_new
    mov r13, rax
    test r12, r12
    js 8f
    xor r14d, r14d
1:  mov edi, SK_ERROR
    mov rsi, rbx
    mov rdx, r12
    mov rcx, r14
    call _session_find
    test rcx, rcx
    js 8f
    mov r14, rcx
    mov rdi, rax
    mov rsi, rdx
    call _vs_str_dup
    mov r15, rax
    mov qword ptr [rsp], rdx
    mov qword ptr [rsp + 8], rcx
    mov rdi, r13
    call _arr_push
    test rax, rax
    jz 8f
    mov qword ptr [rax + SLOT_T], r15
    mov rcx, qword ptr [rsp]
    mov qword ptr [rax + SLOT_A], rcx
    mov rcx, qword ptr [rsp + 8]
    mov qword ptr [rax + SLOT_B], rcx
    jmp 1b
8:  mov eax, V_ARRAY
    mov rdx, r13
    xor ecx, ecx
    LEAVE

# ---------------------------------------------------------------------------
#  view variables for @error ($message) and @session ($value)
# ---------------------------------------------------------------------------
# slot _vs_find(name_cstr) — the visible binding, or 0
FN _vs_find
    ENTER
    mov rbx, rdi
    call _str_len
    mov rsi, rax
    mov rdi, rbx
    call _var_find
    LEAVE

# bool _vs_isset(name_cstr) — isset($name)
FN _vs_isset
    ENTER
    call _vs_find
    test rax, rax
    jz 1f
    mov rcx, qword ptr [rax + SLOT_T]
    xor eax, eax
    cmp rcx, V_NULL
    setg al                         # not V_UNDEF (-1), not V_NULL (0)
1:  LEAVE

# slot _vs_slot(name_cstr) — the binding in the current frame (created)
FN _vs_slot
    ENTER
    mov rbx, rdi
    call _str_len
    mov rsi, rax
    mov rdi, rbx
    call _var_slot
    LEAVE

# void _vs_set(name_cstr, t, a, b) — $name = value (arrays stored as copies)
FN _vs_set
    ENTER
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    call _vs_slot
    mov qword ptr [rax + SLOT_T], r12
    mov qword ptr [rax + SLOT_A], r13
    mov qword ptr [rax + SLOT_B], r14
    cmp r12, V_ARRAY
    jne 9f
    mov qword ptr [r13 + ARR_OWNER], 0
9:  LEAVE

# void _vs_unset(name_cstr)
FN _vs_unset
    mov rsi, V_UNDEF
    xor edx, edx
    xor ecx, ecx
    jmp _vs_set

# ---------------------------------------------------------------------------
#  directives: cursor handler(at, end), the parsed directive in _dir_tok
# ---------------------------------------------------------------------------
# @csrf — echo csrf_field()
FN _bd_csrf
    ENTER
    mov r12, rsi
    xor edi, edi
    xor esi, esi
    call _fn_csrf_field
    cmp rax, V_HTML
    jne 1f
    mov rdi, rdx
    mov rsi, rcx
    call _echo
1:  mov rdi, r12
    call _tok_next
    LEAVE

# @method('PUT') — echo method_field('PUT')
FN _bd_method
    ENTER
    mov r12, rsi
    call _dir_args
    mov rdi, rax
    xor esi, esi
    call _arg_str
    mov rsi, rax                    # rdx = len
    LA rdi, l_meth_a
    LA rcx, l_meth_b
    call _vs_wrap
    cmp rax, V_HTML
    jne 1f
    mov rdi, rdx
    mov rsi, rcx
    call _echo
1:  mov rdi, r12
    call _tok_next
    LEAVE

# @error('field') ... @enderror — compiled Blade:
#   if ($errors->has(field)) : if (isset($message)) { $__messageOriginal =
#   $message; } $message = $errors->first(field);
# rbx = condition, r12 = end, r13/r14 = field
FN _bd_error
    ENTER
    mov r12, rsi
    call _dir_args
    mov rdi, rax
    xor esi, esi
    call _arg_str
    mov r13, rax
    mov r14, rdx
    mov rsi, rax                    # rdx = klen
    mov edi, SK_ERROR
    xor ecx, ecx
    call _session_find
    xor ebx, ebx                    # condition
    test rcx, rcx
    js 7f
    LA rdi, l_message
    call _vs_isset
    test rax, rax
    jz 1f
    LA rdi, l_message
    call _vs_find
    mov rsi, qword ptr [rax + SLOT_T]
    mov rdx, qword ptr [rax + SLOT_A]
    mov rcx, qword ptr [rax + SLOT_B]
    LA rdi, l_msg_orig
    call _vs_set
1:  mov rdi, r13
    mov rsi, r14
    call _em_first_of
    mov rsi, rax                    # (t, a, b) = rsi, rdx, rcx
    LA rdi, l_message
    call _vs_set
    mov ebx, 1
7:  mov rdi, rbx
    mov rsi, r12
    call _if_tail
    LEAVE

# @enderror — unset($message); if (isset($__messageOriginal)) { $message =
# $__messageOriginal; } endif;   ($__messageOriginal is never unset)
FN _bd_enderror
    ENTER
    mov r12, rsi
    LA rdi, l_message
    call _vs_unset
    LA rdi, l_msg_orig
    call _vs_isset
    test rax, rax
    jz 1f
    LA rdi, l_msg_orig
    call _vs_find
    mov rsi, qword ptr [rax + SLOT_T]
    mov rdx, qword ptr [rax + SLOT_A]
    mov rcx, qword ptr [rax + SLOT_B]
    LA rdi, l_message
    call _vs_set
1:  mov rdi, r12
    call _tok_next
    LEAVE

# @session('key') ... @endsession — compiled Blade:
#   if (session()->has(key)) : if (isset($value)) { $__sessionPrevious[] =
#   $value; } $value = session()->get(key);
# rbx = condition, r12 = end, r13 = $__sessionPrevious slot, r14 = pushed
# slot, r15 = value t; [rsp] value a, [rsp+8] value b
FN _bd_session
    ENTER 16
    mov r12, rsi
    call _dir_args
    mov rdi, rax
    xor esi, esi
    call _arg_str
    mov rsi, rax                    # rdx = klen
    mov edi, SK_ANY
    xor ecx, ecx
    call _session_find
    xor ebx, ebx
    test rcx, rcx
    js 7f
    mov rdi, rax
    mov rsi, rdx
    call _vs_str_dup
    mov r15, rax
    mov qword ptr [rsp], rdx
    mov qword ptr [rsp + 8], rcx
    LA rdi, l_value
    call _vs_isset
    test rax, rax
    jz 1f
    LA rdi, l_sess_prev             # $__sessionPrevious[] = $value
    call _vs_slot
    mov r13, rax
    cmp qword ptr [r13 + SLOT_T], V_ARRAY
    je 2f
    mov edi, 4
    call _arr_new
    mov qword ptr [rax + ARR_OWNER], r13
    mov qword ptr [r13 + SLOT_T], V_ARRAY
    mov qword ptr [r13 + SLOT_A], rax
    mov qword ptr [r13 + SLOT_B], 0
2:  mov rdi, r13
    call _arr_cow
    mov rdi, rax
    call _arr_push
    mov r14, rax
    LA rdi, l_value
    call _vs_find
    mov rcx, qword ptr [rax]
    mov qword ptr [r14], rcx
    mov rcx, qword ptr [rax + 8]
    mov qword ptr [r14 + 8], rcx
    mov rcx, qword ptr [rax + 16]
    mov qword ptr [r14 + 16], rcx
1:  LA rdi, l_value
    mov rsi, r15
    mov rdx, qword ptr [rsp]
    mov rcx, qword ptr [rsp + 8]
    call _vs_set
    mov ebx, 1
7:  mov rdi, rbx
    mov rsi, r12
    call _if_tail
    LEAVE

# @endsession — unset($value); $value = array_pop($__sessionPrevious) when
# it is not empty; unset($__sessionPrevious) once it is
# r12 = end, r13 = slot, r14 = ARR*
FN _bd_endsession
    ENTER
    mov r12, rsi
    LA rdi, l_value
    call _vs_unset
    LA rdi, l_sess_prev
    call _vs_find
    test rax, rax
    jz 9f
    cmp qword ptr [rax + SLOT_T], V_ARRAY
    jne 9f
    LA rdi, l_sess_prev
    call _vs_slot
    mov r13, rax
    mov rdi, rax
    call _arr_cow
    mov r14, rax
    mov rax, qword ptr [r14 + ARR_COUNT]
    test rax, rax
    jz 5f
    dec rax                         # array_pop
    mov qword ptr [r14 + ARR_COUNT], rax
    mov qword ptr [r14 + ARR_NEXT], rax
    imul rax, rax, ENT_SIZE
    add rax, qword ptr [r14 + ARR_ENTRIES]
    mov rsi, qword ptr [rax + ENT_VAL + SLOT_T]
    mov rdx, qword ptr [rax + ENT_VAL + SLOT_A]
    mov rcx, qword ptr [rax + ENT_VAL + SLOT_B]
    LA rdi, l_value
    call _vs_set
    cmp qword ptr [r14 + ARR_COUNT], 0
    jne 9f
5:  LA rdi, l_sess_prev
    call _vs_unset
9:  mov rdi, r12
    call _tok_next
    LEAVE
