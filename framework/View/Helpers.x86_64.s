# ============================================================================
#  Blade helpers — the PHP functions a template may call, and the builtin
#  objects ($loop). The name → handler table is framework/View/functions.s;
#  the contract is framework/View/ENGINE.md. x86-64 port of Helpers.arm64.s.
#
#  A function handler is   (t,a,b) handler(argv, argc)
#  argv points to argc consecutive 24-byte value slots. New strings live in
#  the per-request arena; a result may also be a slice of an argument (string
#  bytes are immutable). Bad arguments set the error and return null.
# ============================================================================
.include "laravel.inc"

# ---------------------------------------------------------------------------
#  Handler conventions: HANDLER does ENTER HLOCALS and keeps rbx = argv,
#  r12 = argc. r13-r15 hold the arm64 port's x21-x23; x24-x28 live in the
#  stack slots V24..V28 (plus VTMP). Handlers finish through the shared tails
#  (Lh_null, Lh_bool, Lh_int, Lh_str, Lh_arr, Lh_sb, Lh_value), which LEAVE.
# ---------------------------------------------------------------------------
.equ V24, 0
.equ V25, 8
.equ V26, 16
.equ V27, 24
.equ V28, 32
.equ VTMP, 40
.equ HLOCALS, 48

.macro HANDLER name
FN \name
    ENTER HLOCALS
    mov rbx, rdi
    mov r12, rsi
.endm

# raw value of argument i -> rdi, rsi, rdx (ready to pass on)
.macro ARG i
    mov rdi, qword ptr [rbx + (\i * 24)]
    mov rsi, qword ptr [rbx + (\i * 24 + 8)]
    mov rdx, qword ptr [rbx + (\i * 24 + 16)]
.endm

# argument i as a string -> rax ptr, rdx len ("" when absent)
.macro SARG i
    mov rdi, rbx
    mov rsi, r12
    mov edx, \i
    call _h_sarg
.endm

# argument i as an int -> rax (dflt when absent or null)
.macro IARG i, dflt
    mov rdi, rbx
    mov rsi, r12
    mov edx, \i
    mov rcx, \dflt
    call _h_iarg
.endm

# argument i as int|float (Z_PARAM_NUMBER) -> rax type (V_INT / V_FLOAT), rdx
.macro NARG i
    ARG \i
    call _h_num
    test rax, rax
    jz Lh_err_args
.endm

# argument i as a float (Z_PARAM_DOUBLE) -> rax bits
.macro DARG i
    NARG \i
    mov rdi, rax
    mov rsi, rdx
    call _h_as_dbl
.endm

# at least n arguments
.macro NEED n
    cmp r12, \n
    jb Lh_err_args
.endm

# argument i present and not null, else jump to \none
.macro HAS i, none
    cmp r12, (\i + 1)
    jb \none
    cmp qword ptr [rbx + (\i * 24)], V_NULL
    jle \none
.endm

# argument i must be an array: ARR* -> reg
.macro ARR_ARG i, reg
    cmp qword ptr [rbx + (\i * 24)], V_ARRAY
    jne Lh_err_args
    mov \reg, qword ptr [rbx + (\i * 24 + 8)]
.endm

# ASCII case mapping of a zero-extended byte in a 64-bit register (\t scratch)
.macro TOUPPER w, t
    lea \t, [\w - 97]
    cmp \t, 26
    lea \t, [\w - 32]
    cmovb \w, \t
.endm
.macro TOLOWER w, t
    lea \t, [\w - 65]
    cmp \t, 26
    lea \t, [\w + 32]
    cmovb \w, \t
.endm

# rdi, rsi = a string literal of length len (ready for _sb_put)
.macro SLIT text, len
    LSTR rdi, "\text"
    mov esi, \len
.endm


.equ SP_LEFT,  0
.equ SP_PLUS,  8
.equ SP_PAD,   16
.equ SP_WIDTH, 24
.equ SP_PREC,  32
.equ SP_ARGN,  40

SECTION_CONST
h_ws:      .byte 32, 9, 10, 13, 0, 11      # trim(): " \t\n\r\0\x0B"
h_wdelims: .byte 32, 9, 13, 10, 12, 11     # ucwords(): " \t\r\n\f\v"
h_empty:   .byte 0
h_dot:     .ascii "."
h_comma:   .ascii ","
h_space:   .ascii " "
h_dash:    .ascii "-"
h_minus:   .ascii "-"
h_plus:    .ascii "+"
h_dots:    .ascii "..."
.p2align 3
h_pow10:   .quad 1, 10, 100, 1000, 10000, 100000, 1000000, 10000000
           .quad 100000000, 1000000000, 10000000000, 100000000000
           .quad 1000000000000, 10000000000000, 100000000000000
           .quad 1000000000000000, 10000000000000000, 100000000000000000
           .quad 1000000000000000000, 0x8AC7230489E80000
h_at:      .ascii "@"
h_sp_at:   .ascii " at "
hs_ies:    .ascii "ies"
hs_es:     .ascii "es"

# ===========================================================================
#  Shared tails (reached with `jmp` from a handler that did ENTER)
# ===========================================================================
SECTION_TEXT
Lh_err_args:
    LSTR rdi, "Invalid arguments"
    call _val_set_error
    jmp Lh_null
Lh_oom:
    LSTR rdi, "Out of memory"
    call _val_set_error
Lh_null:
    xor eax, eax
    xor edx, edx
    xor ecx, ecx
    LEAVE
Lh_true:
    mov eax, 1
    jmp Lh_bool
Lh_false:
    xor eax, eax
Lh_bool:                            # rax = 0 / nonzero
    xor edx, edx
    test rax, rax
    setne dl
    mov eax, V_BOOL
    xor ecx, ecx
    LEAVE
Lh_int:                             # rax = n
    mov rdx, rax
    mov eax, V_INT
    xor ecx, ecx
    LEAVE
Lh_float:                           # rax = bits
    mov rdx, rax
    mov eax, V_FLOAT
    xor ecx, ecx
    LEAVE
Lh_sb:                              # the string builder's contents
    call _sb_done
Lh_str:                             # rax = ptr, rdx = len
    mov rcx, rdx
    mov rdx, rax
    mov eax, V_STR
    LEAVE
Lh_arr:                             # rax = ARR*
    mov rdx, rax
    mov eax, V_ARRAY
    xor ecx, ecx
    LEAVE
Lh_value:                           # rax, rdx, rcx already set
    LEAVE

# ===========================================================================
#  Dispatch
# ===========================================================================
# (t,a,b) _call_function(name_ptr, name_len, argv, argc)
FN _call_function
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    LA r15, _blade_functions
1:  mov rdx, qword ptr [r15]
    test rdx, rdx
    jz 8f
    mov rdi, rbx
    mov rsi, r12
    call _h_ieq
    test rax, rax
    jnz 2f
    add r15, 16
    jmp 1b
2:  mov rdi, r13
    mov rsi, r14
    call qword ptr [r15 + 8]
    LEAVE
8:  LSTR rdi, "Call to undefined function"
    call _val_set_error
    jmp Lh_null

# (t,a,b) _call_method(recv_slot, name_ptr, name_len, argv, argc)
# Methods are (class, name, handler) rows in h_methods; a method handler is
# (t,a,b) handler(recv_slot, argv, argc).
FN _call_method
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov qword ptr [rsp], rcx
    mov qword ptr [rsp + 8], r8
    cmp qword ptr [rbx], V_OBJECT
    jne 8f
    mov r14, qword ptr [rbx + 8]    # class id
    LA r15, h_methods
1:  mov rax, qword ptr [r15]
    test rax, rax
    jz 8f
    cmp rax, r14
    jne 3f
    mov rdi, r12
    mov rsi, r13
    mov rdx, qword ptr [r15 + 8]
    call _h_ieq
    test rax, rax
    jnz 2f
3:  add r15, 24
    jmp 1b
2:  mov rdi, rbx
    mov rsi, qword ptr [rsp]
    mov rdx, qword ptr [rsp + 8]
    call qword ptr [r15 + 16]
    LEAVE
8:  LSTR rdi, "Call to undefined method"
    call _val_set_error
    jmp Lh_null

# (t,a,b) _obj_prop(t,a,b, name_ptr, name_len) — V_UNDEF when unknown
# Properties are (class, name, getter) rows in h_props; a getter is
# (t,a,b) getter(instance).
FN _obj_prop
    ENTER
    mov rbx, rsi                    # class
    mov r12, rdx                    # instance
    mov r13, rcx
    mov r14, r8
    cmp rdi, V_OBJECT
    jne 8f
    LA r15, h_props
1:  mov rax, qword ptr [r15]
    test rax, rax
    jz 8f
    cmp rax, rbx
    jne 3f
    mov rdi, r13
    mov rsi, r14
    mov rdx, qword ptr [r15 + 8]
    call _h_ieq
    test rax, rax
    jnz 2f
3:  add r15, 24
    jmp 1b
2:  mov rdi, r12
    call qword ptr [r15 + 16]
    LEAVE
8:  mov rax, V_UNDEF
    xor edx, edx
    xor ecx, ecx
    LEAVE

# (ptr, len) _obj_to_str(t,a,b) — builtin objects have no string form
# (ptr, len) _obj_to_str(t,a,b) — $loop has no string form; the component
# objects (attribute bags, slots) are rendered by Components.x86_64.s
FN _obj_to_str
    cmp rsi, OBJ_LOOP
    jne 1f
    lea rax, [rip + h_empty]
    xor edx, edx
    ret
1:  jmp _comp_obj_to_str

# ---------------------------------------------------------------------------
#  $loop  (OBJ_LOOP, instance = LOOP*) — leaf getters, rdi = LOOP*
# ---------------------------------------------------------------------------
_lp_index:
    mov rdx, qword ptr [rdi + LOOP_INDEX]
    jmp 9f
_lp_iteration:
    mov rdx, qword ptr [rdi + LOOP_INDEX]
    inc rdx
    jmp 9f
_lp_remaining:
    mov rax, qword ptr [rdi + LOOP_COUNT]
    test rax, rax
    js 8f
    sub rax, qword ptr [rdi + LOOP_INDEX]
    lea rdx, [rax - 1]
    jmp 9f
_lp_count:
    mov rdx, qword ptr [rdi + LOOP_COUNT]
    test rdx, rdx
    js 8f
    jmp 9f
_lp_depth:
    mov rdx, qword ptr [rdi + LOOP_DEPTH]
    jmp 9f
_lp_first:
    xor edx, edx
    cmp qword ptr [rdi + LOOP_INDEX], 0
    sete dl
    jmp 7f
_lp_last:
    mov rax, qword ptr [rdi + LOOP_INDEX]
    inc rax
    xor edx, edx
    cmp qword ptr [rdi + LOOP_COUNT], rax
    sete dl
    jmp 7f
_lp_even:                           # iteration (index + 1) is even
    mov rdx, qword ptr [rdi + LOOP_INDEX]
    and edx, 1
    jmp 7f
_lp_odd:
    mov rdx, qword ptr [rdi + LOOP_INDEX]
    and edx, 1
    xor edx, 1
    jmp 7f
_lp_parent:
    mov rcx, qword ptr [rdi + LOOP_PARENT]
    test rcx, rcx
    jz 8f
    mov eax, V_OBJECT
    mov edx, OBJ_LOOP
    ret
7:  mov eax, V_BOOL
    xor ecx, ecx
    ret
8:  xor eax, eax
    xor edx, edx
    xor ecx, ecx
    ret
9:  mov eax, V_INT
    xor ecx, ecx
    ret

SECTION_CSTRING
hp_index:     .asciz "index"
hp_iteration: .asciz "iteration"
hp_remaining: .asciz "remaining"
hp_count:     .asciz "count"
hp_first:     .asciz "first"
hp_last:      .asciz "last"
hp_even:      .asciz "even"
hp_odd:       .asciz "odd"
hp_depth:     .asciz "depth"
hp_parent:    .asciz "parent"

SECTION_CONST
.p2align 3
# class, name, getter
h_props:
    .quad OBJ_LOOP, hp_index, _lp_index
    .quad OBJ_LOOP, hp_iteration, _lp_iteration
    .quad OBJ_LOOP, hp_remaining, _lp_remaining
    .quad OBJ_LOOP, hp_count, _lp_count
    .quad OBJ_LOOP, hp_first, _lp_first
    .quad OBJ_LOOP, hp_last, _lp_last
    .quad OBJ_LOOP, hp_even, _lp_even
    .quad OBJ_LOOP, hp_odd, _lp_odd
    .quad OBJ_LOOP, hp_depth, _lp_depth
    .quad OBJ_LOOP, hp_parent, _lp_parent
    .quad OBJ_SLOT, hp_attributes, _sp_attributes
    .quad 0, 0, 0
# class, name, handler — handlers in Components.x86_64.s
h_methods:
    .quad OBJ_ATTRS, hm_merge, _am_merge
    .quad OBJ_ATTRS, hm_class, _am_class
    .quad OBJ_ATTRS, hm_style, _am_style
    .quad OBJ_ATTRS, hm_only, _am_only
    .quad OBJ_ATTRS, hm_except, _am_except
    .quad OBJ_ATTRS, hm_has, _am_has
    .quad OBJ_ATTRS, hm_has_any, _am_has_any
    .quad OBJ_ATTRS, hm_get, _am_get
    .quad OBJ_ATTRS, hm_first, _am_first
    .quad OBJ_ATTRS, hm_where_starts, _am_where_starts_with
    .quad OBJ_ATTRS, hm_that_starts, _am_where_starts_with
    .quad OBJ_ATTRS, hm_where_not_starts, _am_where_doesnt_start_with
    .quad OBJ_ATTRS, hm_prepends, _am_prepends
    .quad OBJ_ATTRS, hm_is_empty, _am_is_empty
    .quad OBJ_ATTRS, hm_is_not_empty, _am_is_not_empty
    .quad OBJ_ATTRS, hm_to_html, _am_to_html
    .quad OBJ_ATTRS, hm_all, _am_all
    .quad OBJ_ATTRS, hm_get_attributes, _am_all
    .quad OBJ_SLOT, hm_is_empty, _sm_is_empty
    .quad OBJ_SLOT, hm_is_not_empty, _sm_is_not_empty
    .quad OBJ_SLOT, hm_to_html, _sm_to_html
    # $errors (ViewErrorBag) — handlers in Session.x86_64.s
    .quad OBJ_ERRORS, hm_has, _em_has
    .quad OBJ_ERRORS, hm_any, _em_any
    .quad OBJ_ERRORS, hm_first, _em_first
    .quad OBJ_ERRORS, hm_get, _em_get
    .quad OBJ_ERRORS, hm_all, _em_all
    .quad OBJ_ERRORS, hm_count, _em_count
    .quad OBJ_ERRORS, hm_is_empty, _em_is_empty
    .quad OBJ_ERRORS, hm_is_not_empty, _em_is_not_empty
    .quad OBJ_ERRORS, hm_get_bag, _em_get_bag
    # session() — Session.x86_64.s
    .quad OBJ_SESSION, hm_get, _ssm_get
    .quad OBJ_SESSION, hm_has, _ssm_has
    .quad OBJ_SESSION, hm_token, _ssm_token
    # auth() — Auth/Guard.x86_64.s
    .quad OBJ_AUTH, hm_check, _aum_check
    .quad OBJ_AUTH, hm_guest, _aum_guest
    .quad OBJ_AUTH, hm_id, _aum_id
    .quad OBJ_AUTH, hm_user, _aum_user
    .quad OBJ_AUTH, hm_guard, _aum_guard
    # app(), app('translator') — Translation/Translator.x86_64.s
    .quad OBJ_APP, hm_get_locale, _apm_get_locale
    .quad OBJ_APP, hm_current_locale, _apm_get_locale
    .quad OBJ_APP, hm_is_locale, _apm_is_locale
    .quad OBJ_TRANSLATOR, hm_get, _tm_get
    .quad OBJ_TRANSLATOR, hm_choice, _tm_choice
    .quad OBJ_TRANSLATOR, hm_has, _tm_has
    .quad OBJ_TRANSLATOR, hm_get_locale, _apm_get_locale
    .quad 0, 0, 0

SECTION_CSTRING
hp_attributes:       .asciz "attributes"
hm_merge:             .asciz "merge"
hm_any:               .asciz "any"
hm_count:             .asciz "count"
hm_get_bag:           .asciz "getbag"
hm_token:             .asciz "token"
hm_check:             .asciz "check"
hm_guest:             .asciz "guest"
hm_id:                .asciz "id"
hm_user:              .asciz "user"
hm_guard:             .asciz "guard"
hm_get_locale:        .asciz "getlocale"
hm_current_locale:    .asciz "currentlocale"
hm_is_locale:         .asciz "islocale"
hm_choice:            .asciz "choice"
hm_class:             .asciz "class"
hm_style:             .asciz "style"
hm_only:              .asciz "only"
hm_except:            .asciz "except"
hm_has:               .asciz "has"
hm_has_any:           .asciz "hasany"
hm_get:               .asciz "get"
hm_first:             .asciz "first"
hm_where_starts:      .asciz "wherestartswith"
hm_that_starts:       .asciz "thatstartwith"
hm_where_not_starts:  .asciz "wheredoesntstartwith"
hm_prepends:          .asciz "prepends"
hm_is_empty:          .asciz "isempty"
hm_is_not_empty:      .asciz "isnotempty"
hm_to_html:           .asciz "tohtml"
hm_all:               .asciz "all"
hm_get_attributes:    .asciz "getattributes"

# Str::plural word lists (a subset of doctrine/inflector)
SECTION_CSTRING
hu_0:  .asciz "audio"
hu_1:  .asciz "bison"
hu_2:  .asciz "cattle"
hu_3:  .asciz "chassis"
hu_4:  .asciz "data"
hu_5:  .asciz "deer"
hu_6:  .asciz "education"
hu_7:  .asciz "equipment"
hu_8:  .asciz "evidence"
hu_9:  .asciz "feedback"
hu_10: .asciz "fish"
hu_11: .asciz "furniture"
hu_12: .asciz "information"
hu_13: .asciz "knowledge"
hu_14: .asciz "metadata"
hu_15: .asciz "money"
hu_16: .asciz "moose"
hu_17: .asciz "news"
hu_18: .asciz "police"
hu_19: .asciz "rice"
hu_20: .asciz "series"
hu_21: .asciz "sheep"
hu_22: .asciz "species"
hu_23: .asciz "staff"
hu_24: .asciz "traffic"
hu_25: .asciz "recommended"
hu_26: .asciz "related"
hi_0s: .asciz "person"
hi_0p: .asciz "people"
hi_1s: .asciz "man"
hi_1p: .asciz "men"
hi_2s: .asciz "woman"
hi_2p: .asciz "women"
hi_3s: .asciz "child"
hi_3p: .asciz "children"
hi_4s: .asciz "tooth"
hi_4p: .asciz "teeth"
hi_5s: .asciz "foot"
hi_5p: .asciz "feet"
hi_6s: .asciz "mouse"
hi_6p: .asciz "mice"
hi_7s: .asciz "goose"
hi_7p: .asciz "geese"
hi_8s: .asciz "ox"
hi_8p: .asciz "oxen"
SECTION_CONST
.p2align 3
h_uncount:
    .quad hu_0, hu_1, hu_2, hu_3, hu_4, hu_5, hu_6, hu_7, hu_8, hu_9
    .quad hu_10, hu_11, hu_12, hu_13, hu_14, hu_15, hu_16, hu_17, hu_18
    .quad hu_19, hu_20, hu_21, hu_22, hu_23, hu_24, hu_25, hu_26, 0
h_irregular:                        # singular, plural
    .quad hi_0s, hi_0p, hi_1s, hi_1p, hi_2s, hi_2p, hi_3s, hi_3p
    .quad hi_4s, hi_4p, hi_5s, hi_5p, hi_6s, hi_6p, hi_7s, hi_7p
    .quad hi_8s, hi_8p, 0, 0
SECTION_TEXT

# ===========================================================================
#  Internal helpers
# ===========================================================================
# bool _h_ieq(ptr, len, cstr) — ASCII case-insensitive slice == cstr (leaf)
.p2align 4
_h_ieq:
1:  movzx r8d, byte ptr [rdx]
    inc rdx
    test rsi, rsi
    jz 3f
    test r8d, r8d
    jz 4f
    movzx eax, byte ptr [rdi]
    inc rdi
    dec rsi
    TOLOWER rax, r9
    TOLOWER r8, r9
    cmp eax, r8d
    jne 4f
    jmp 1b
3:  xor eax, eax
    test r8d, r8d
    sete al
    ret
4:  xor eax, eax
    ret

# (ptr, len) _h_sarg(argv, argc, i) — argument as a string, "" if absent
_h_sarg:
    cmp rdx, rsi
    jae 1f
    lea rax, [rdx + rdx * 2]
    lea rax, [rdi + rax * 8]
    mov rdi, qword ptr [rax]
    mov rsi, qword ptr [rax + 8]
    mov rdx, qword ptr [rax + 16]
    jmp _val_to_str
1:  lea rax, [rip + h_empty]
    xor edx, edx
    ret

# int _h_iarg(argv, argc, i, dflt) — argument as an int, dflt if absent/null
_h_iarg:
    cmp rdx, rsi
    jae 1f
    lea rax, [rdx + rdx * 2]
    lea rax, [rdi + rax * 8]
    cmp qword ptr [rax], V_NULL
    jle 1f
    mov rdi, qword ptr [rax]
    mov rsi, qword ptr [rax + 8]
    mov rdx, qword ptr [rax + 16]
    jmp _val_to_int
1:  mov rax, rcx
    ret

# (type, value) _h_num(t, a, b) — Z_PARAM_NUMBER: ints and floats as they
# are, bool/null as ints, numeric strings (no trailing data); type 0 for
# anything else
_h_num:
    cmp rdi, V_INT
    je 1f
    cmp rdi, V_FLOAT
    je 1f
    cmp rdi, V_BOOL
    je 2f
    cmp rdi, V_NULL
    je 3f
    cmp rdi, V_UNDEF
    je 3f
    cmp rdi, V_STR
    je 4f
    xor eax, eax
    ret
1:  mov rax, rdi
    mov rdx, rsi
    ret
2:  mov eax, V_INT
    mov rdx, rsi
    ret
3:  mov eax, V_INT
    xor edx, edx
    ret
4:  mov rdi, rsi
    mov rsi, rdx
    xor edx, edx
    jmp _num_scan

# bits _h_as_dbl(type, value) — leaf; an _h_num result as a double
_h_as_dbl:
    cmp rdi, V_INT
    jne 1f
    cvtsi2sd xmm0, rsi
    movq rax, xmm0
    ret
1:  mov rax, rsi
    ret

# (exact, bits) _h_exact(n) — leaf; (double)n, and whether it converts back
_h_exact:
    cvtsi2sd xmm0, rdi
    movq rdx, xmm0
    mov rax, 0x43e0000000000000     # 2^63
    movq xmm1, rax
    xor eax, eax
    ucomisd xmm0, xmm1
    jae 1f
    cvttsd2si rcx, xmm0
    cmp rcx, rdi
    sete al
1:  ret

# ptr _h_alloc(n) — arena memory; 0 (and the error set) when exhausted
_h_alloc:
    sub rsp, 8
    call _arena_alloc
    test rax, rax
    jnz 1f
    LSTR rdi, "Out of memory"
    call _val_set_error
    xor eax, eax
1:  add rsp, 8
    ret

# void _h_store3(dst_slot, t, a, b) — copy a value into a slot; a copied
# array loses its owner (copy-on-write)
_h_store3:
    test rdi, rdi
    jz 1f
    mov qword ptr [rdi], rsi
    mov qword ptr [rdi + 8], rdx
    mov qword ptr [rdi + 16], rcx
    cmp rsi, V_ARRAY
    jne 1f
    mov qword ptr [rdx + ARR_OWNER], 0
1:  ret

# void _h_push_value(arr, t, a, b)
_h_push_value:
    ENTER
    mov rbx, rsi
    mov r12, rdx
    mov r13, rcx
    call _arr_push
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r12
    mov rcx, r13
    call _h_store3
    LEAVE

# void _h_push_entry(dst_arr, entry, keep_int_keys) — copy one entry: string
# keys (and int keys if keep_int_keys) are kept, other int keys renumbered
_h_push_entry:
    ENTER
    mov rbx, rsi
    cmp qword ptr [rbx + ENT_KEY], V_INT
    jne 1f
    test rdx, rdx
    jnz 1f
    call _arr_push
    jmp 2f
1:  mov rsi, qword ptr [rbx + ENT_KEY]
    mov rdx, qword ptr [rbx + ENT_KEY + 8]
    mov rcx, qword ptr [rbx + ENT_KEY + 16]
    call _arr_slot
2:  mov rdi, rax
    mov rsi, qword ptr [rbx + ENT_VAL]
    mov rdx, qword ptr [rbx + ENT_VAL + 8]
    mov rcx, qword ptr [rbx + ENT_VAL + 16]
    call _h_store3
    LEAVE

# (ptr, len) _h_case(ptr, len, upper) — ASCII case-mapped copy (ptr 0 = OOM)
_h_case:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, rsi
    call _h_alloc
    test rax, rax
    jz 9f
    mov r14, rax
    xor ecx, ecx
1:  cmp rcx, r12
    jae 8f
    movzx eax, byte ptr [rbx + rcx]
    test r13, r13
    jz 2f
    TOUPPER rax, r9
    jmp 3f
2:  TOLOWER rax, r9
3:  mov byte ptr [r14 + rcx], al
    inc rcx
    jmp 1b
8:  mov rax, r14
    mov rdx, r12
9:  LEAVE

# (ptr, len) _h_ucfirst_copy(ptr, len) — copy, first byte upper-cased (ptr 0 = OOM)
_h_ucfirst_copy:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov rdi, rsi
    call _h_alloc
    test rax, rax
    jz 9f
    mov r13, rax
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r12
    call _mem_copy
    test r12, r12
    jz 1f
    movzx eax, byte ptr [r13]
    TOUPPER rax, r9
    mov byte ptr [r13], al
1:  mov rax, r13
    mov rdx, r12
9:  LEAVE

# (ptr, len) _h_concat(p1, l1, p2, l2) (ptr 0 = OOM)
_h_concat:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    lea rdi, [rsi + rcx]
    call _h_alloc
    test rax, rax
    jz 9f
    mov r15, rax
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r12
    call _mem_copy
    mov rdi, rax
    mov rsi, r13
    mov rdx, r14
    call _mem_copy
    mov rax, r15
    lea rdx, [r12 + r14]
9:  LEAVE

# n _h_cp_count(ptr, len) — UTF-8 code points (leaf)
_h_cp_count:
    xor eax, eax
1:  test rsi, rsi
    jz 2f
    movzx ecx, byte ptr [rdi]
    inc rdi
    dec rsi
    and ecx, 0xc0
    cmp ecx, 0x80
    je 1b
    inc rax
    jmp 1b
2:  ret

# off _h_cp_offset(ptr, len, k) — byte offset after k code points (leaf)
_h_cp_offset:
    xor ecx, ecx
1:  cmp rcx, rsi
    jae 3f
    movzx eax, byte ptr [rdi + rcx]
    and eax, 0xc0
    cmp eax, 0x80
    je 2f                           # continuation byte
    test rdx, rdx
    jz 3f                           # a new code point starts: stop at k
    dec rdx
2:  inc rcx
    jmp 1b
3:  mov rax, rcx
    ret

# (ptr, len) _h_trim(ptr, len, chars_ptr, chars_len, mode) — 1 left, 2 right, 3 both
_h_trim:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    test r15, 1
    jz 2f
1:  test r12, r12
    jz 2f
    mov rdi, r13
    mov rsi, r14
    movzx edx, byte ptr [rbx]
    call _mem_chr
    test rax, rax
    js 2f
    inc rbx
    dec r12
    jmp 1b
2:  test r15, 2
    jz 4f
3:  test r12, r12
    jz 4f
    mov rdi, r13
    mov rsi, r14
    movzx edx, byte ptr [rbx + r12 - 1]
    call _mem_chr
    test rax, rax
    js 4f
    dec r12
    jmp 3b
4:  mov rax, rbx
    mov rdx, r12
    LEAVE

# len _h_utoa(n, base, upper, buf) — unsigned digits, most significant first (leaf)
_h_utoa:
    mov r8, rdx
    mov r9, rcx
    mov rax, rdi
    xor r10d, r10d
1:  xor edx, edx
    div rsi
    cmp rdx, 10
    jb 2f
    add rdx, 87                     # 'a' - 10
    test r8, r8
    jz 3f
    sub rdx, 32
    jmp 3f
2:  add rdx, 48
3:  mov byte ptr [r9 + r10], dl
    inc r10
    test rax, rax
    jnz 1b
    xor ecx, ecx
    lea rdi, [r10 - 1]
4:  cmp rcx, rdi
    jae 5f
    movzx eax, byte ptr [r9 + rcx]
    movzx edx, byte ptr [r9 + rdi]
    mov byte ptr [r9 + rcx], dl
    mov byte ptr [r9 + rdi], al
    inc rcx
    dec rdi
    jmp 4b
5:  mov rax, r10
    ret

# (value, pos) _h_digits(base, pos, len) — decimal digits at base[pos..] (leaf)
_h_digits:
    xor eax, eax
1:  cmp rsi, rdx
    jae 2f
    movzx ecx, byte ptr [rdi + rsi]
    sub ecx, 48
    cmp ecx, 9
    ja 2f
    imul rax, rax, 10
    add rax, rcx
    inc rsi
    jmp 1b
2:  mov rdx, rsi
    ret

# ---------------------------------------------------------------------------
#  String builder (one at a time; arena-backed, grows by doubling)
# ---------------------------------------------------------------------------
# void _sb_start(capacity_hint)
_sb_start:
    push rbx
    mov ebx, 16
    cmp rdi, rbx
    cmovae rbx, rdi
    mov rdi, rbx
    call _h_alloc
    TLA rcx, T_h_sb
    mov qword ptr [rcx], rax
    mov qword ptr [rcx + 8], 0
    test rax, rax
    jnz 1f
    xor ebx, ebx
1:  mov qword ptr [rcx + 16], rbx
    pop rbx
    ret

# (ptr, len) _sb_done()
_sb_done:
    TLA rcx, T_h_sb
    mov rax, qword ptr [rcx]
    mov rdx, qword ptr [rcx + 8]
    test rax, rax
    jnz 1f
    lea rax, [rip + h_empty]
    xor edx, edx
1:  ret

# void _sb_put(ptr, len)
_sb_put:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    TLA r13, T_h_sb
    mov rax, qword ptr [r13 + 8]    # len
    add rax, r12                    # needed
    mov rcx, qword ptr [r13 + 16]   # cap
    cmp rax, rcx
    jbe 2f
    lea r14, [rcx + rcx]            # grow: max(2 * cap, needed)
    cmp r14, rax
    cmovb r14, rax
    mov rdi, r14
    call _h_alloc
    test rax, rax
    jz 9f
    mov rsi, qword ptr [r13]
    mov rdx, qword ptr [r13 + 8]
    mov qword ptr [r13], rax
    mov qword ptr [r13 + 16], r14
    mov rdi, rax
    call _mem_copy
2:  mov rdi, qword ptr [r13]
    add rdi, qword ptr [r13 + 8]
    mov rsi, rbx
    mov rdx, r12
    call _mem_copy
    add qword ptr [r13 + 8], r12
9:  LEAVE

# void _sb_byte(c)
_sb_byte:
    ENTER 16
    mov byte ptr [rsp], dil
    mov rdi, rsp
    mov esi, 1
    call _sb_put
    LEAVE

# void _sb_cycle(pad, pad_len, n) — n bytes of pad, repeated
_sb_cycle:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    test r12, r12
    jz 9f
1:  cmp r13, r12
    jb 2f
    mov rdi, rbx
    mov rsi, r12
    call _sb_put
    sub r13, r12
    jmp 1b
2:  mov rdi, rbx
    mov rsi, r13
    call _sb_put
9:  LEAVE

# void _sb_fill(c, n)
_sb_fill:
    ENTER 16
    movzx eax, dil
    mov rcx, 0x0101010101010101
    imul rax, rcx
    mov qword ptr [rsp], rax
    mov qword ptr [rsp + 8], rax
    mov rdx, rsi
    mov rdi, rsp
    mov esi, 16
    call _sb_cycle
    LEAVE

# (ptr, len) _h_replace(subj, subj_len, search, search_len, repl, repl_len)
_h_replace:
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov qword ptr [rsp], r8
    mov qword ptr [rsp + 8], r9
    test r14, r14
    jz 9f
    mov rdi, r12
    call _sb_start
    xor r15d, r15d
1:  lea rdi, [rbx + r15]
    mov rsi, r12
    sub rsi, r15
    mov rdx, r13
    mov rcx, r14
    call _mem_find
    test rax, rax
    js 2f
    mov qword ptr [rsp + 16], rax
    lea rdi, [rbx + r15]
    mov rsi, rax
    call _sb_put
    mov rdi, qword ptr [rsp]
    mov rsi, qword ptr [rsp + 8]
    call _sb_put
    add r15, qword ptr [rsp + 16]
    add r15, r14
    jmp 1b
2:  lea rdi, [rbx + r15]
    mov rsi, r12
    sub rsi, r15
    call _sb_put
    call _sb_done
    LEAVE
9:  mov rax, rbx
    mov rdx, r12
    LEAVE

# (ptr, len) _h_escape(ptr, len) — htmlspecialchars(ENT_QUOTES)
_h_escape:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    lea rdi, [rsi + 16]
    call _sb_start
    xor r13d, r13d                  # i
    xor r14d, r14d                  # start of the pending run
1:  cmp r13, r12
    jae 8f
    movzx r15d, byte ptr [rbx + r13]
    cmp r15d, 38
    je 2f
    cmp r15d, 60
    je 2f
    cmp r15d, 62
    je 2f
    cmp r15d, 34
    je 2f
    cmp r15d, 39
    je 2f
    inc r13
    jmp 1b
2:  lea rdi, [rbx + r14]
    mov rsi, r13
    sub rsi, r14
    call _sb_put
    cmp r15d, 38
    jne 3f
    SLIT "&amp;", 5
    jmp 7f
3:  cmp r15d, 60
    jne 4f
    SLIT "&lt;", 4
    jmp 7f
4:  cmp r15d, 62
    jne 5f
    SLIT "&gt;", 4
    jmp 7f
5:  cmp r15d, 34
    jne 6f
    SLIT "&quot;", 6
    jmp 7f
6:  SLIT "&#039;", 6
7:  call _sb_put
    inc r13
    mov r14, r13
    jmp 1b
8:  lea rdi, [rbx + r14]
    mov rsi, r12
    sub rsi, r14
    call _sb_put
    call _sb_done
    LEAVE

# void _h_sp_emit(prefix, prefix_len, body, body_len) — one sprintf
# conversion, padded per _h_spec
_h_sp_emit:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    TLA rax, T_h_spec
    mov r15, qword ptr [rax + SP_WIDTH]
    sub r15, r12
    sub r15, r14
    jge 1f
    xor r15d, r15d                  # pad count
1:  mov rcx, qword ptr [rax + SP_PAD]
    mov qword ptr [rsp], rcx
    cmp qword ptr [rax + SP_LEFT], 0
    jne 5f
    cmp rcx, 48
    jne 2f
    mov rdi, rbx                    # zero padding goes after the sign
    mov rsi, r12
    call _sb_put
    mov rdi, qword ptr [rsp]
    mov rsi, r15
    call _sb_fill
    jmp 6f
2:  mov rdi, qword ptr [rsp]
    mov rsi, r15
    call _sb_fill
    mov rdi, rbx
    mov rsi, r12
    call _sb_put
6:  mov rdi, r13
    mov rsi, r14
    call _sb_put
    LEAVE
5:  mov rdi, rbx
    mov rsi, r12
    call _sb_put
    mov rdi, r13
    mov rsi, r14
    call _sb_put
    mov rdi, qword ptr [rsp]
    mov rsi, r15
    call _sb_fill
    LEAVE

# ===========================================================================
#  Types
# ===========================================================================
HANDLER _bf_count
    NEED 1
    ARG 0
    call _val_count
    jmp Lh_int

HANDLER _bf_is_null
    NEED 1
    xor eax, eax
    cmp qword ptr [rbx], V_NULL
    setle al
    jmp Lh_bool

HANDLER _bf_is_array
    NEED 1
    cmp qword ptr [rbx], V_ARRAY
    jne Lh_false
    mov rax, qword ptr [rbx + 8]
    mov rcx, qword ptr [rax + ARR_FLAGS]
    xor eax, eax
    test rcx, ARRF_OBJECT
    sete al
    jmp Lh_bool

HANDLER _bf_is_string
    NEED 1
    xor eax, eax
    cmp qword ptr [rbx], V_STR
    sete al
    jmp Lh_bool

HANDLER _bf_is_int
    NEED 1
    xor eax, eax
    cmp qword ptr [rbx], V_INT
    sete al
    jmp Lh_bool

HANDLER _bf_is_bool
    NEED 1
    xor eax, eax
    cmp qword ptr [rbx], V_BOOL
    sete al
    jmp Lh_bool

HANDLER _bf_is_numeric
    NEED 1
    mov rax, qword ptr [rbx]
    cmp rax, V_INT
    je Lh_true
    cmp rax, V_FLOAT
    je Lh_true
    cmp rax, V_STR
    jne Lh_false
    mov rdi, qword ptr [rbx + 8]
    mov rsi, qword ptr [rbx + 16]
    call _val_is_numeric
    jmp Lh_bool

HANDLER _bf_intval
    NEED 1
    ARG 0
    call _val_to_int
    jmp Lh_int

HANDLER _bf_strval
    NEED 1
    SARG 0
    jmp Lh_str

HANDLER _bf_boolval
    NEED 1
    ARG 0
    call _val_truthy
    jmp Lh_bool

# ===========================================================================
#  Arrays
# ===========================================================================
# in_array(needle, array, strict = false)
HANDLER _bf_in_array
    NEED 2
    ARR_ARG 1, r13
    xor r14d, r14d
    cmp r12, 3
    jb 1f
    ARG 2
    call _val_truthy
    mov r14, rax
1:  mov r15, qword ptr [r13 + ARR_COUNT]
    mov rax, qword ptr [r13 + ARR_ENTRIES]
    mov qword ptr [rsp + V24], rax
2:  test r15, r15
    jz Lh_false
    mov rdi, qword ptr [rbx]
    mov rsi, qword ptr [rbx + 8]
    mov rdx, qword ptr [rbx + 16]
    mov rax, qword ptr [rsp + V24]
    mov rcx, qword ptr [rax + ENT_VAL]
    mov r8, qword ptr [rax + ENT_VAL + 8]
    mov r9, qword ptr [rax + ENT_VAL + 16]
    test r14, r14
    jz 3f
    call _val_strict_eq
    jmp 4f
3:  call _val_loose_eq
4:  test rax, rax
    jnz Lh_true
    add qword ptr [rsp + V24], ENT_SIZE
    dec r15
    jmp 2b

# array_key_exists(key, array)
HANDLER _bf_array_key_exists
    NEED 2
    ARR_ARG 1, rdi
    mov rsi, qword ptr [rbx]
    mov rdx, qword ptr [rbx + 8]
    mov rcx, qword ptr [rbx + 16]
    call _arr_find
    jmp Lh_bool

# array_keys(array) / array_values(array)
HANDLER _bf_array_keys
    mov qword ptr [rsp + V25], ENT_KEY
    jmp Lh_keys_values
HANDLER _bf_array_values
    mov qword ptr [rsp + V25], ENT_VAL
Lh_keys_values:
    NEED 1
    ARR_ARG 0, r13
    mov rdi, qword ptr [r13 + ARR_COUNT]
    inc rdi
    call _arr_new
    test rax, rax
    jz Lh_oom
    mov r14, rax
    mov r15, qword ptr [r13 + ARR_COUNT]
    mov rax, qword ptr [r13 + ARR_ENTRIES]
    add rax, qword ptr [rsp + V25]
    mov qword ptr [rsp + V24], rax
1:  test r15, r15
    jz 2f
    mov rax, qword ptr [rsp + V24]
    mov rdi, r14
    mov rsi, qword ptr [rax]
    mov rdx, qword ptr [rax + 8]
    mov rcx, qword ptr [rax + 16]
    call _h_push_value
    add qword ptr [rsp + V24], ENT_SIZE
    dec r15
    jmp 1b
2:  mov rax, r14
    jmp Lh_arr

# array_merge(...arrays)
HANDLER _bf_array_merge
    mov edi, 8
    call _arr_new
    test rax, rax
    jz Lh_oom
    mov r14, rax
    xor r13d, r13d
1:  cmp r13, r12
    jae 9f
    lea rax, [r13 + r13 * 2]
    lea rax, [rbx + rax * 8]
    cmp qword ptr [rax], V_ARRAY
    jne Lh_err_args
    mov rcx, qword ptr [rax + 8]
    mov r15, qword ptr [rcx + ARR_COUNT]
    mov rcx, qword ptr [rcx + ARR_ENTRIES]
    mov qword ptr [rsp + V24], rcx
2:  test r15, r15
    jz 3f
    mov rdi, r14
    mov rsi, qword ptr [rsp + V24]
    xor edx, edx
    call _h_push_entry
    add qword ptr [rsp + V24], ENT_SIZE
    dec r15
    jmp 2b
3:  inc r13
    jmp 1b
9:  mov rax, r14
    jmp Lh_arr

# array_slice(array, offset, length = null, preserve_keys = false)
HANDLER _bf_array_slice
    NEED 2
    ARR_ARG 0, r13
    mov r14, qword ptr [r13 + ARR_COUNT]
    IARG 1, 0
    mov r15, rax
    test r15, r15
    jge 1f
    add r15, r14
    test r15, r15
    jge 1f
    xor r15d, r15d
1:  cmp r15, r14
    jle 11f
    mov r15, r14                    # offset clamped to [0, n]
11: mov rax, r14
    sub rax, r15
    mov qword ptr [rsp + V24], rax  # length: the rest
    HAS 2, 3f
    IARG 2, 0
    test rax, rax
    jge 2f
    add rax, r14                    # negative: stop that many from the end
    sub rax, r15
    test rax, rax
    jge 12f
    xor eax, eax
12: mov qword ptr [rsp + V24], rax
    jmp 3f
2:  cmp rax, qword ptr [rsp + V24]
    jge 3f
    mov qword ptr [rsp + V24], rax
3:  mov qword ptr [rsp + V25], 0
    cmp r12, 4
    jb 4f
    ARG 3
    call _val_truthy
    mov qword ptr [rsp + V25], rax
4:  mov rdi, qword ptr [rsp + V24]
    inc rdi
    call _arr_new
    test rax, rax
    jz Lh_oom
    mov qword ptr [rsp + V26], rax
    imul rax, r15, ENT_SIZE
    add rax, qword ptr [r13 + ARR_ENTRIES]
    mov qword ptr [rsp + V27], rax
5:  cmp qword ptr [rsp + V24], 0
    je 6f
    mov rdi, qword ptr [rsp + V26]
    mov rsi, qword ptr [rsp + V27]
    mov rdx, qword ptr [rsp + V25]
    call _h_push_entry
    add qword ptr [rsp + V27], ENT_SIZE
    dec qword ptr [rsp + V24]
    jmp 5b
6:  mov rax, qword ptr [rsp + V26]
    jmp Lh_arr

# array_reverse(array, preserve_keys = false)
HANDLER _bf_array_reverse
    NEED 1
    ARR_ARG 0, r13
    xor r14d, r14d
    cmp r12, 2
    jb 1f
    ARG 1
    call _val_truthy
    mov r14, rax
1:  mov r15, qword ptr [r13 + ARR_COUNT]
    lea rdi, [r15 + 1]
    call _arr_new
    test rax, rax
    jz Lh_oom
    mov qword ptr [rsp + V24], rax
    imul rax, r15, ENT_SIZE
    add rax, qword ptr [r13 + ARR_ENTRIES]
    mov qword ptr [rsp + V25], rax
2:  test r15, r15
    jz 3f
    sub qword ptr [rsp + V25], ENT_SIZE
    mov rdi, qword ptr [rsp + V24]
    mov rsi, qword ptr [rsp + V25]
    mov rdx, r14
    call _h_push_entry
    dec r15
    jmp 2b
3:  mov rax, qword ptr [rsp + V24]
    jmp Lh_arr

# array_filter(array) — no callback: keeps truthy values, keys preserved
HANDLER _bf_array_filter
    cmp r12, 1
    jne Lh_err_args
    ARR_ARG 0, r13
    mov r15, qword ptr [r13 + ARR_COUNT]
    mov r14, qword ptr [r13 + ARR_ENTRIES]
    lea rdi, [r15 + 1]
    call _arr_new
    test rax, rax
    jz Lh_oom
    mov qword ptr [rsp + V24], rax
1:  test r15, r15
    jz 3f
    mov rdi, qword ptr [r14 + ENT_VAL]
    mov rsi, qword ptr [r14 + ENT_VAL + 8]
    mov rdx, qword ptr [r14 + ENT_VAL + 16]
    call _val_truthy
    test rax, rax
    jz 2f
    mov rdi, qword ptr [rsp + V24]
    mov rsi, r14
    mov edx, 1
    call _h_push_entry
2:  add r14, ENT_SIZE
    dec r15
    jmp 1b
3:  mov rax, qword ptr [rsp + V24]
    jmp Lh_arr

# array_key_first(array) / array_key_last(array)
HANDLER _bf_array_key_first
    NEED 1
    ARR_ARG 0, r13
    mov rax, qword ptr [r13 + ARR_COUNT]
    test rax, rax
    jz Lh_null
    mov r8, qword ptr [r13 + ARR_ENTRIES]
    jmp Lh_key_at
HANDLER _bf_array_key_last
    NEED 1
    ARR_ARG 0, r13
    mov rax, qword ptr [r13 + ARR_COUNT]
    test rax, rax
    jz Lh_null
    dec rax
    imul rax, rax, ENT_SIZE
    mov r8, qword ptr [r13 + ARR_ENTRIES]
    add r8, rax
Lh_key_at:
    mov rax, qword ptr [r8 + ENT_KEY]
    mov rdx, qword ptr [r8 + ENT_KEY + 8]
    mov rcx, qword ptr [r8 + ENT_KEY + 16]
    jmp Lh_value

# array_sum(array)
HANDLER _bf_array_sum
    NEED 1
    ARR_ARG 0, rax
    mov rcx, qword ptr [rax + ARR_COUNT]
    mov qword ptr [rsp + V25], rcx
    mov rcx, qword ptr [rax + ARR_ENTRIES]
    mov qword ptr [rsp + V26], rcx
    mov r13d, V_INT
    xor r14d, r14d
    xor r15d, r15d
1:  cmp qword ptr [rsp + V25], 0
    je 2f
    mov rax, qword ptr [rsp + V26]
    mov rdi, r13
    mov rsi, r14
    mov rdx, r15
    mov rcx, qword ptr [rax + ENT_VAL]
    mov r8, qword ptr [rax + ENT_VAL + 8]
    mov r9, qword ptr [rax + ENT_VAL + 16]
    call _val_add
    mov r13, rax
    mov r14, rdx
    mov r15, rcx
    add qword ptr [rsp + V26], ENT_SIZE
    dec qword ptr [rsp + V25]
    jmp 1b
2:  mov rax, r13
    mov rdx, r14
    mov rcx, r15
    jmp Lh_value

# range(start, end, step = 1) — PHP 8.3+: ints, or floats when an end is a
# float or the step is not integral (size = round((hi - lo) / step + 1),
# element i = start +- i * step). Non-numeric strings count as 0.
#   r15 step magnitude (int), V24 step as a double, V25 step not integral,
#   V26 step negative; then r13/rbx start (int / bits), r14/r12 end
HANDLER _bf_range
    NEED 2
    mov r15d, 1
    mov rax, 0x3ff0000000000000
    mov qword ptr [rsp + V24], rax
    mov qword ptr [rsp + V25], 0
    mov qword ptr [rsp + V26], 0
    cmp r12, 3
    jb 5f
    NARG 2
    cmp rax, V_FLOAT
    jne 3f
    mov rcx, rdx
    shr rcx, 52
    and ecx, 0x7ff
    cmp ecx, 0x7ff
    je 97f
    mov rcx, rdx
    shr rcx, 63
    mov qword ptr [rsp + V26], rcx
    btr rdx, 63
    mov qword ptr [rsp + V24], rdx
    mov rdi, rdx
    call _flt_to_int
    mov r15, rax
    cvtsi2sd xmm0, r15
    movq xmm1, qword ptr [rsp + V24]
    xor ecx, ecx
    ucomisd xmm0, xmm1
    setne cl
    mov qword ptr [rsp + V25], rcx
    jmp 4f
3:  mov r15, rdx
    test r15, r15
    jns 31f
    neg r15
    js 97f                          # PHP_INT_MIN
    mov qword ptr [rsp + V26], 1
31: cvtsi2sd xmm0, r15
    movq qword ptr [rsp + V24], xmm0
4:  mov rax, qword ptr [rsp + V24]
    add rax, rax
    jz 97f                          # 0
5:  ARG 0
    call _h_range_in
    test rax, rax
    jz 97f
    mov qword ptr [rsp + V27], rax
    mov r13, rdx                    # start: int, bits
    mov r14, rcx
    ARG 1
    call _h_range_in
    test rax, rax
    jz 97f
    mov qword ptr [rsp + V28], rax
    mov rbx, r14
    mov r14, rdx                    # end: int, bits
    mov r12, rcx
    cmp qword ptr [rsp + V27], V_FLOAT
    je 20f
    cmp qword ptr [rsp + V28], V_FLOAT
    je 20f
    cmp qword ptr [rsp + V25], 0
    jne 20f
# ints
    cmp r13, r14
    jg 11f
    jl 12f
    mov qword ptr [rsp + V24], 1    # one element
    jmp 13f
11: mov rax, r13                    # decreasing
    sub rax, r14
    cmp rax, r15
    jb 98f
    neg r15
    jmp 14f
12: cmp qword ptr [rsp + V26], 0
    jne 99f
    mov rax, r14
    sub rax, r13
    cmp rax, r15
    jb 98f
14: mov rcx, r15
    test rcx, rcx
    jns 141f
    neg rcx
141: xor edx, edx
    div rcx
    inc rax
    mov qword ptr [rsp + V24], rax
13: cmp qword ptr [rsp + V24], 0x100000
    ja 96f
    mov rdi, qword ptr [rsp + V24]
    inc rdi
    call _arr_new
    test rax, rax
    jz Lh_oom
    mov qword ptr [rsp + V25], rax
15: cmp qword ptr [rsp + V24], 0
    je 16f
    mov rdi, qword ptr [rsp + V25]
    mov esi, V_INT
    mov rdx, r13
    xor ecx, ecx
    call _h_push_value
    add r13, r15
    dec qword ptr [rsp + V24]
    jmp 15b
16: mov rax, qword ptr [rsp + V25]
    jmp Lh_arr
# floats: rbx start, r12 end (bits), V24 step; V27 direction, V28 size,
# V26 i
20: movq xmm0, rbx
    movq xmm1, r12
    mov qword ptr [rsp + V27], 1
    ucomisd xmm0, xmm1
    ja 21f
    jb 22f
    mov edi, 2
    call _arr_new
    test rax, rax
    jz Lh_oom
    mov qword ptr [rsp + V25], rax
    mov rdi, rax
    mov esi, V_FLOAT
    mov rdx, rbx
    xor ecx, ecx
    call _h_push_value
    jmp 16b
21: mov qword ptr [rsp + V27], -1   # decreasing
    subsd xmm0, xmm1
    jmp 23f
22: cmp qword ptr [rsp + V26], 0
    jne 99f
    subsd xmm1, xmm0
    movapd xmm0, xmm1
23: movq xmm2, qword ptr [rsp + V24]
    ucomisd xmm0, xmm2
    jp 231f
    jb 98f
231: divsd xmm0, xmm2               # size = round((hi - lo) / step + 1)
    mov rax, 0x3ff0000000000000
    movq xmm4, rax
    addsd xmm0, xmm4
    mov rax, 0x4130000000000000     # 2^20
    movq xmm4, rax
    ucomisd xmm0, xmm4
    jae 96f
    movq rdi, xmm0
    xor esi, esi
    mov edx, 1
    call _flt_round
    movq xmm0, rax
    cvttsd2si rax, xmm0
    mov qword ptr [rsp + V28], rax
    lea rdi, [rax + 1]
    call _arr_new
    test rax, rax
    jz Lh_oom
    mov qword ptr [rsp + V25], rax
    mov qword ptr [rsp + V26], 0    # i
24: mov rax, qword ptr [rsp + V26]
    cmp rax, qword ptr [rsp + V28]
    jae 16b
    movq xmm0, rbx                  # element 0 = start
    test rax, rax
    jz 26f
    cvtsi2sd xmm0, rax              # element i = start +- i * step
    movq xmm2, qword ptr [rsp + V24]
    mulsd xmm0, xmm2
    movq xmm1, rbx
    cmp qword ptr [rsp + V27], 0
    jl 25f
    addsd xmm1, xmm0
    movapd xmm0, xmm1
    movq xmm1, r12
    ucomisd xmm0, xmm1
    ja 16b
    jmp 26f
25: subsd xmm1, xmm0
    movapd xmm0, xmm1
    movq xmm1, r12
    ucomisd xmm0, xmm1
    jp 26f
    jb 16b
26: mov rdi, qword ptr [rsp + V25]
    mov esi, V_FLOAT
    movq rdx, xmm0
    xor ecx, ecx
    call _h_push_value
    inc qword ptr [rsp + V26]
    jmp 24b
96: LSTR rdi, "range(): The supplied range exceeds the maximum array size"
    call _val_set_error
    jmp Lh_null
97: LSTR rdi, "range(): Argument must be a finite, non-zero number"
    call _val_set_error
    jmp Lh_null
98: LSTR rdi, "range(): Argument #3 ($step) must be less than the range spanned by argument #1 ($start) and argument #2 ($end)"
    call _val_set_error
    jmp Lh_null
99: LSTR rdi, "range(): Argument #3 ($step) must be greater than 0 for increasing ranges"
    call _val_set_error
    jmp Lh_null

# (type, int, bits) _h_range_in(t, a, b) — a range() end: V_INT or V_FLOAT
# (finite), 0 when invalid
_h_range_in:
    sub rsp, 8
    cmp rdi, V_STR
    jne 1f
    test rdx, rdx
    jz 3f                           # "" is 0
    mov rdi, rsi
    mov rsi, rdx
    xor edx, edx
    call _num_scan
    test rax, rax
    jnz 2f
3:  mov eax, V_INT                  # non-numeric strings: 0
    xor edx, edx
    jmp 2f
1:  call _h_num
    test rax, rax
    jz 9f
2:  cmp rax, V_FLOAT
    je 4f
    cvtsi2sd xmm0, rdx
    movq rcx, xmm0
    jmp 9f
4:  mov rcx, rdx
    mov r8, rdx
    shr r8, 52
    and r8d, 0x7ff
    cmp r8d, 0x7ff
    jne 9f
    xor eax, eax
9:  add rsp, 8
    ret

# implode(separator, array) / implode(array) / join
HANDLER _bf_implode
    NEED 1
    cmp qword ptr [rbx], V_ARRAY
    jne 1f
    mov r13, qword ptr [rbx + 8]    # implode(array [, separator])
    SARG 1
    mov r14, rax
    mov r15, rdx
    jmp 3f
1:  NEED 2
    ARR_ARG 1, r13
    SARG 0
    mov r14, rax
    mov r15, rdx
3:  mov edi, 64
    call _sb_start
    mov rax, qword ptr [r13 + ARR_COUNT]
    mov qword ptr [rsp + V24], rax
    mov rax, qword ptr [r13 + ARR_ENTRIES]
    mov qword ptr [rsp + V25], rax
    mov qword ptr [rsp + V26], 0
4:  mov rax, qword ptr [rsp + V26]
    cmp rax, qword ptr [rsp + V24]
    jae Lh_sb
    test rax, rax
    jz 5f
    mov rdi, r14
    mov rsi, r15
    call _sb_put
5:  mov rax, qword ptr [rsp + V25]
    mov rdi, qword ptr [rax + ENT_VAL]
    mov rsi, qword ptr [rax + ENT_VAL + 8]
    mov rdx, qword ptr [rax + ENT_VAL + 16]
    call _val_to_str
    mov rdi, rax
    mov rsi, rdx
    call _sb_put
    add qword ptr [rsp + V25], ENT_SIZE
    inc qword ptr [rsp + V26]
    jmp 4b

# explode(separator, string, limit = PHP_INT_MAX)
HANDLER _bf_explode
    NEED 2
    SARG 0
    mov r13, rax
    mov r14, rdx
    test r14, r14
    jz Lh_err_args
    SARG 1
    mov r15, rax
    mov qword ptr [rsp + V24], rdx
    mov rax, 0x7fffffffffffffff
    mov qword ptr [rsp + V25], rax
    HAS 2, 1f
    IARG 2, 0
    mov ecx, 1
    test rax, rax
    cmovz rax, rcx                  # limit 0 means 1
    mov qword ptr [rsp + V25], rax
1:  mov edi, 4
    call _arr_new
    test rax, rax
    jz Lh_oom
    mov qword ptr [rsp + V26], rax
    mov qword ptr [rsp + V27], 0    # position in the string
2:  mov rcx, qword ptr [rsp + V25]
    test rcx, rcx
    jle 3f
    mov rax, qword ptr [rsp + V26]
    mov rax, qword ptr [rax + ARR_COUNT]
    dec rcx
    cmp rax, rcx
    jae 4f                          # limit reached: the rest is the last piece
3:  mov rax, qword ptr [rsp + V27]
    lea rdi, [r15 + rax]
    mov rsi, qword ptr [rsp + V24]
    sub rsi, rax
    mov rdx, r13
    mov rcx, r14
    call _mem_find
    test rax, rax
    js 4f
    mov qword ptr [rsp + V28], rax
    mov rdi, qword ptr [rsp + V26]
    mov esi, V_STR
    mov rdx, qword ptr [rsp + V27]
    add rdx, r15
    mov rcx, rax
    call _h_push_value
    mov rax, qword ptr [rsp + V27]
    add rax, qword ptr [rsp + V28]
    add rax, r14
    mov qword ptr [rsp + V27], rax
    jmp 2b
4:  mov rdi, qword ptr [rsp + V26]
    mov esi, V_STR
    mov rdx, qword ptr [rsp + V27]
    mov rcx, qword ptr [rsp + V24]
    sub rcx, rdx
    add rdx, r15
    call _h_push_value
    mov rax, qword ptr [rsp + V25]
    test rax, rax
    jge 5f
    mov rcx, qword ptr [rsp + V26]  # negative limit: drop that many from the end
    mov rdx, qword ptr [rcx + ARR_COUNT]
    add rdx, rax
    jge 41f
    xor edx, edx
41: mov qword ptr [rcx + ARR_COUNT], rdx
    mov qword ptr [rcx + ARR_NEXT], rdx
5:  mov rax, qword ptr [rsp + V26]
    jmp Lh_arr

# ===========================================================================
#  Strings
# ===========================================================================
HANDLER _bf_strtoupper
    mov r13d, 1
    jmp Lh_case
HANDLER _bf_strtolower
    xor r13d, r13d
Lh_case:
    NEED 1
    SARG 0
    mov rdi, rax
    mov rsi, rdx
    mov rdx, r13
    call _h_case
    test rax, rax
    jz Lh_null
    jmp Lh_str

HANDLER _bf_ucfirst
    mov r13d, 1
    jmp Lh_first
HANDLER _bf_lcfirst
    xor r13d, r13d
Lh_first:
    NEED 1
    SARG 0
    test rdx, rdx
    jz Lh_str
    mov r14, rax
    mov r15, rdx
    mov rdi, rdx
    call _h_alloc
    test rax, rax
    jz Lh_null
    mov qword ptr [rsp + V24], rax
    mov rdi, rax
    mov rsi, r14
    mov rdx, r15
    call _mem_copy
    mov rcx, qword ptr [rsp + V24]
    movzx eax, byte ptr [rcx]
    test r13, r13
    jz 1f
    TOUPPER rax, r9
    jmp 2f
1:  TOLOWER rax, r9
2:  mov byte ptr [rcx], al
    mov rax, rcx
    mov rdx, r15
    jmp Lh_str

# ucwords(string, delimiters = " \t\r\n\f\v")
HANDLER _bf_ucwords
    NEED 1
    SARG 0
    mov r13, rax
    mov r14, rdx
    LA r15, h_wdelims
    mov qword ptr [rsp + V24], 6
    cmp r12, 2
    jb 1f
    SARG 1
    mov r15, rax
    mov qword ptr [rsp + V24], rdx
1:  mov rdi, r14
    call _h_alloc
    test rax, rax
    jz Lh_null
    mov qword ptr [rsp + V25], rax
    mov rdi, rax
    mov rsi, r13
    mov rdx, r14
    call _mem_copy
    mov qword ptr [rsp + V26], 0
2:  mov rax, qword ptr [rsp + V26]
    cmp rax, r14
    jae 4f
    test rax, rax
    jz 3f
    movzx edx, byte ptr [r13 + rax - 1]
    mov rdi, r15
    mov rsi, qword ptr [rsp + V24]
    call _mem_chr
    test rax, rax
    js 5f
3:  mov rcx, qword ptr [rsp + V25]
    add rcx, qword ptr [rsp + V26]
    movzx eax, byte ptr [rcx]
    TOUPPER rax, r9
    mov byte ptr [rcx], al
5:  inc qword ptr [rsp + V26]
    jmp 2b
4:  mov rax, qword ptr [rsp + V25]
    mov rdx, r14
    jmp Lh_str

# trim / ltrim / rtrim (string, characters = " \t\n\r\0\x0B")
HANDLER _bf_trim
    mov r13d, 3
    jmp Lh_trim
HANDLER _bf_ltrim
    mov r13d, 1
    jmp Lh_trim
HANDLER _bf_rtrim
    mov r13d, 2
Lh_trim:
    NEED 1
    SARG 0
    mov r14, rax
    mov r15, rdx
    lea rax, [rip + h_ws]
    mov qword ptr [rsp + V24], rax
    mov qword ptr [rsp + V25], 6
    cmp r12, 2
    jb 1f
    SARG 1
    mov qword ptr [rsp + V24], rax
    mov qword ptr [rsp + V25], rdx
1:  mov rdi, r14
    mov rsi, r15
    mov rdx, qword ptr [rsp + V24]
    mov rcx, qword ptr [rsp + V25]
    mov r8, r13
    call _h_trim
    jmp Lh_str

# str_repeat(string, times)
HANDLER _bf_str_repeat
    NEED 2
    SARG 0
    mov r13, rax
    mov r14, rdx
    IARG 1, 0
    mov r15, rax
    test r15, r15
    js Lh_err_args
    test r14, r14                           # str_repeat('', n) is '' at once (PHP)
    jnz 4f
    xor r15d, r15d
4:  mov rax, r14                            # no cap but the memory manager's
    mul r15                                 # rdx = the high half
    mov qword ptr [rsp + V24], rax
    mov rdi, -1                             # overflow: certainly too big
    test rdx, rdx
    jnz 3f
    lea rdi, [rax + 1]
3:  call _h_alloc
    test rax, rax
    jz Lh_null
    mov qword ptr [rsp + V25], rax
    mov qword ptr [rsp + V26], rax
1:  test r15, r15
    jz 2f
    mov rdi, qword ptr [rsp + V26]
    mov rsi, r13
    mov rdx, r14
    call _mem_copy
    mov qword ptr [rsp + V26], rax
    dec r15
    jmp 1b
2:  mov rax, qword ptr [rsp + V25]
    mov rdx, qword ptr [rsp + V24]
    jmp Lh_str

HANDLER _bf_strlen
    NEED 1
    SARG 0
    mov rax, rdx
    jmp Lh_int

# substr(string, offset, length = null)
HANDLER _bf_substr
    NEED 2
    SARG 0
    mov r13, rax
    mov r14, rdx
    IARG 1, 0
    mov r15, rax
    test r15, r15
    jge 1f
    add r15, r14
    test r15, r15
    jge 1f
    xor r15d, r15d
1:  cmp r15, r14
    jle 11f
    mov r15, r14
11: mov rax, r14
    sub rax, r15
    mov qword ptr [rsp + V24], rax
    HAS 2, 3f
    IARG 2, 0
    test rax, rax
    jge 2f
    add rax, r14
    sub rax, r15
    test rax, rax
    jge 12f
    xor eax, eax
12: mov qword ptr [rsp + V24], rax
    jmp 3f
2:  cmp rax, qword ptr [rsp + V24]
    jge 3f
    mov qword ptr [rsp + V24], rax
3:  lea rax, [r13 + r15]
    mov rdx, qword ptr [rsp + V24]
    jmp Lh_str

# str_contains / str_starts_with / str_ends_with (haystack, needle)
HANDLER _bf_str_contains
    mov qword ptr [rsp + V25], 0
    jmp Lh_strpos
HANDLER _bf_str_starts_with
    mov qword ptr [rsp + V25], 1
    jmp Lh_strpos
HANDLER _bf_str_ends_with
    mov qword ptr [rsp + V25], 2
Lh_strpos:
    NEED 2
    SARG 0
    mov r13, rax
    mov r14, rdx
    SARG 1
    mov r15, rax
    mov qword ptr [rsp + V24], rdx
    cmp rdx, r14
    ja Lh_false
    cmp qword ptr [rsp + V25], 0
    jne 1f
    mov rdi, r13
    mov rsi, r14
    mov rdx, r15
    mov rcx, qword ptr [rsp + V24]
    call _mem_find
    xor ecx, ecx
    test rax, rax
    setge cl
    mov rax, rcx
    jmp Lh_bool
1:  mov rdi, r13
    cmp qword ptr [rsp + V25], 2
    jne 2f
    add rdi, r14
    sub rdi, qword ptr [rsp + V24]
2:  mov rsi, r15
    mov rdx, qword ptr [rsp + V24]
    call _mem_eq
    jmp Lh_bool

# str_replace(search, replace, subject) — search may be an array; replace
# then may be an array too (missing replacements are "")
HANDLER _bf_str_replace
    NEED 3
    SARG 2
    mov r13, rax
    mov r14, rdx
    cmp qword ptr [rbx], V_ARRAY
    je 5f
    SARG 0
    mov r15, rax
    mov qword ptr [rsp + V24], rdx
    SARG 1
    mov r8, rax
    mov r9, rdx
    mov rdi, r13
    mov rsi, r14
    mov rdx, r15
    mov rcx, qword ptr [rsp + V24]
    call _h_replace
    jmp Lh_str
5:  mov r15, qword ptr [rbx + 8]
    mov rax, qword ptr [r15 + ARR_COUNT]
    mov qword ptr [rsp + V24], rax
    mov rax, qword ptr [r15 + ARR_ENTRIES]
    mov qword ptr [rsp + V25], rax
    mov qword ptr [rsp + V26], 0
    mov qword ptr [rsp + V27], 0
    cmp qword ptr [rbx + 24], V_ARRAY
    jne 6f
    mov rax, qword ptr [rbx + 32]
    mov qword ptr [rsp + V27], rax
6:  mov rax, qword ptr [rsp + V26]
    cmp rax, qword ptr [rsp + V24]
    jae 9f
    mov rax, qword ptr [rsp + V25]
    mov rdi, qword ptr [rax + ENT_VAL]
    mov rsi, qword ptr [rax + ENT_VAL + 8]
    mov rdx, qword ptr [rax + ENT_VAL + 16]
    call _val_to_str
    mov qword ptr [rsp + V28], rax
    mov qword ptr [rsp + VTMP], rdx
    mov rcx, qword ptr [rsp + V27]
    test rcx, rcx
    jz 7f
    mov rax, qword ptr [rsp + V26]
    cmp rax, qword ptr [rcx + ARR_COUNT]
    jae 71f
    imul rax, rax, ENT_SIZE
    add rax, qword ptr [rcx + ARR_ENTRIES]
    mov rdi, qword ptr [rax + ENT_VAL]
    mov rsi, qword ptr [rax + ENT_VAL + 8]
    mov rdx, qword ptr [rax + ENT_VAL + 16]
    call _val_to_str
    jmp 8f
71: lea rax, [rip + h_empty]
    xor edx, edx
    jmp 8f
7:  SARG 1
8:  mov r8, rax
    mov r9, rdx
    mov rdx, qword ptr [rsp + V28]
    mov rcx, qword ptr [rsp + VTMP]
    mov rdi, r13
    mov rsi, r14
    call _h_replace
    mov r13, rax
    mov r14, rdx
    add qword ptr [rsp + V25], ENT_SIZE
    inc qword ptr [rsp + V26]
    jmp 6b
9:  mov rax, r13
    mov rdx, r14
    jmp Lh_str

# nl2br(string) — "<br />" before every \r\n, \n\r, \n, \r
HANDLER _bf_nl2br
    NEED 1
    SARG 0
    mov r13, rax
    mov r14, rdx
    lea rdi, [rdx + 16]
    call _sb_start
    xor r15d, r15d                  # i
    mov qword ptr [rsp + V24], 0    # start of the pending run
1:  cmp r15, r14
    jae 8f
    movzx eax, byte ptr [r13 + r15]
    cmp eax, 10
    je 2f
    cmp eax, 13
    je 2f
    inc r15
    jmp 1b
2:  mov rax, qword ptr [rsp + V24]
    lea rdi, [r13 + rax]
    mov rsi, r15
    sub rsi, rax
    call _sb_put
    SLIT "<br />", 6
    call _sb_put
    movzx ecx, byte ptr [r13 + r15]
    lea rax, [r15 + 1]
    cmp rax, r14
    jae 3f
    movzx edx, byte ptr [r13 + rax]
    cmp edx, 10
    je 4f
    cmp edx, 13
    jne 3f
4:  cmp edx, ecx
    je 3f
    inc rax
3:  mov qword ptr [rsp + V24], r15  # the newline bytes start the next run
    mov r15, rax
    jmp 1b
8:  mov rax, qword ptr [rsp + V24]
    lea rdi, [r13 + rax]
    mov rsi, r14
    sub rsi, rax
    call _sb_put
    jmp Lh_sb

# e(value) — Htmlable values come back as they are
HANDLER _bf_e
    NEED 1
    cmp qword ptr [rbx], V_HTML
    jne Lh_escape
    mov rax, qword ptr [rbx + 8]
    mov rdx, qword ptr [rbx + 16]
    jmp Lh_str
HANDLER _bf_htmlspecialchars
Lh_escape:
    NEED 1
    SARG 0
    mov rdi, rax
    mov rsi, rdx
    call _h_escape
    jmp Lh_str

HANDLER _bf_json_encode
    NEED 1
    ARG 0
    call _val_json
    test rdx, rdx
    jz Lh_false                     # INF / NAN / bad UTF-8: false
    jmp Lh_str

# number_format(num, decimals = 0, decimal_separator = ".", thousands_separator = ",")
# PHP's two paths: ints (and floats >= 2^52 that fit) are formatted exactly,
# rounding half up for negative decimals; other floats are rounded with
# round() and printed with "%.*F" (php_conv_fp: at most 318 digits, then
# zeros)
#   r13 decimals, r14 negative, r15/V24 decimal separator, V25/V26
#   thousands separator, V27/V28 scratch; rbx/r12 fraction digits
HANDLER _bf_number_format
    NEED 1
    NARG 0
    mov qword ptr [rsp + V27], rax
    mov qword ptr [rsp + V28], rdx
    IARG 1, 0
    mov r13, rax                    # decimals
    cmp r13, 65536                  # keep the output in reason
    jg Lh_err_args
    LA r15, h_dot
    mov qword ptr [rsp + V24], 1
    HAS 2, 1f
    SARG 2
    mov r15, rax
    mov qword ptr [rsp + V24], rdx
1:  lea rax, [rip + h_comma]
    mov qword ptr [rsp + V25], rax
    mov qword ptr [rsp + V26], 1
    HAS 3, 2f
    SARG 3
    mov qword ptr [rsp + V25], rax
    mov qword ptr [rsp + V26], rdx
2:  cmp qword ptr [rsp + V27], V_INT
    je 10f
    movq xmm0, qword ptr [rsp + V28] # a float >= 2^52 that fits: the int path
    mov rax, qword ptr [rsp + V28]
    btr rax, 63
    movq xmm1, rax
    mov rax, 0x4330000000000000     # 2^52
    movq xmm2, rax
    ucomisd xmm1, xmm2
    jp 20f                          # NAN
    jb 20f
    mov rax, 0x43e0000000000000     # 2^63
    movq xmm2, rax
    ucomisd xmm0, xmm2
    jae 20f
    mov rax, 0xc3e0000000000000     # -2^63
    movq xmm2, rax
    ucomisd xmm0, xmm2
    jb 20f
    cvttsd2si rax, xmm0
    mov qword ptr [rsp + V28], rax
# ints: V28 = n
10: mov rax, qword ptr [rsp + V28]
    mov r14, rax
    shr r14, 63                     # negative
    mov rcx, rax
    neg rcx
    test rax, rax
    cmovl rax, rcx                  # |n| as unsigned (INT64_MIN stays 2^63)
    mov qword ptr [rsp + V27], rax
    test r13, r13
    jns 13f
    cmp r13, -19                    # round to tens, hundreds, ...
    jge 11f
    mov qword ptr [rsp + V27], 0
    jmp 12f
11: mov rcx, r13
    neg rcx
    LA r8, h_pow10
    mov r8, qword ptr [r8 + rcx * 8] # power
    mov r9, r8
    shr r9, 1                       # half
    xor edx, edx
    div r8                          # rdx = rest
    imul rax, r8
    cmp rdx, r9
    jb 111f
    add rax, r8                     # (wraps like PHP's unsigned math)
111: mov qword ptr [rsp + V27], rax
12: cmp qword ptr [rsp + V27], 0
    jne 13f
    xor r14d, r14d
13: mov rdi, qword ptr [rsp + V27]
    mov esi, 10
    xor edx, edx
    TLA rcx, T_h_numbuf
    call _h_utoa
    mov rsi, rax                    # integral digits
    TLA rdi, T_h_numbuf
    xor edx, edx                    # no fraction digits
    xor ecx, ecx
    jmp 40f
# floats: V28 = bits
20: mov rax, qword ptr [rsp + V28]
    mov rcx, rax
    btr rcx, 63
    mov rdx, rax
    shr rdx, 52                     # nan / inf (no sign)
    and edx, 0x7ff
    cmp edx, 0x7ff
    jne 21f
    mov rdx, 0x000fffffffffffff
    test rax, rdx
    jnz 212f
    LSTR rax, "inf"
    jmp 211f
212: LSTR rax, "nan"
211: mov edx, 3
    jmp Lh_str
21: mov r14, rax
    shr r14, 63                     # negative (0 and -0 are not)
    test rcx, rcx
    jnz 22f
    xor r14d, r14d
22: mov rdi, rcx                    # round(|d|, decimals)
    mov rsi, r13
    mov edx, 1
    call _flt_round
    mov rcx, rax
    add rcx, rcx
    jnz 221f
    xor r14d, r14d
221: mov qword ptr [rsp + V27], rax
    mov edi, 720
    call _h_alloc
    test rax, rax
    jz Lh_null
    mov qword ptr [rsp + V28], rax
    test r13, r13
    jns 222f
    xor r13d, r13d
222: mov rdi, qword ptr [rsp + V27]
    mov esi, 70                     # 'F'
    mov rdx, r13
    mov rcx, qword ptr [rsp + V28]
    call _flt_conv_fp
    mov r8, rax                     # length
    mov rsi, rax
    xor edx, edx
    xor ecx, ecx
    test r13, r13
    jz 24f
    mov r10, qword ptr [rsp + V28]
    xor r9d, r9d                    # the point
23: cmp byte ptr [r10 + r9], 46
    je 231f
    inc r9
    jmp 23b
231: mov rsi, r9
    lea rdx, [r10 + r9 + 1]
    mov rcx, r8
    sub rcx, r9
    dec rcx
24: mov rdi, qword ptr [rsp + V28]
# emit: rdi/rsi integral digits, rdx/rcx fraction digits, r13 decimals, r14 sign
40: mov qword ptr [rsp + V27], rdi
    mov qword ptr [rsp + V28], rsi
    mov rbx, rdx
    mov r12, rcx
    xor eax, eax
    test r13, r13
    cmovg rax, r13
    lea rdi, [rsi + rsi]
    add rdi, rax
    add rdi, 16
    call _sb_start
    test r14, r14
    jz 41f
    mov edi, 45
    call _sb_byte
41: mov rax, qword ptr [rsp + V28]  # first group: 1-3 digits
    xor edx, edx
    mov ecx, 3
    div rcx
    test rdx, rdx
    jnz 42f
    mov edx, 3
42: mov rdi, qword ptr [rsp + V27]
    mov rsi, rdx
    add qword ptr [rsp + V27], rdx
    sub qword ptr [rsp + V28], rdx
    call _sb_put
43: cmp qword ptr [rsp + V28], 0
    je 44f
    mov rdi, qword ptr [rsp + V25]
    mov rsi, qword ptr [rsp + V26]
    call _sb_put
    mov rdi, qword ptr [rsp + V27]
    mov esi, 3
    call _sb_put
    add qword ptr [rsp + V27], 3
    sub qword ptr [rsp + V28], 3
    jmp 43b
44: test r13, r13
    jle Lh_sb
    mov rdi, r15
    mov rsi, qword ptr [rsp + V24]
    call _sb_put
    mov rdi, rbx
    mov rsi, r12
    call _sb_put
    mov edi, 48
    mov rsi, r13
    sub rsi, r12
    call _sb_fill
    jmp Lh_sb

# max(...) / min(...) — one array (zend_hash_minmax), two values (PHP's
# frameless max/min: ints and floats compared as numbers when exact), or
# more (the int / float / generic loop of PHP_FUNCTION(max))
#   r13 = direction (1 max, -1 min); V25 = best slot
HANDLER _bf_max
    mov r13, 1
    jmp Lh_extreme
HANDLER _bf_min
    mov r13, -1
Lh_extreme:
    NEED 1
    cmp r12, 2
    je 20f
    ja 30f
    ARR_ARG 0, rax                  # one array
    mov rcx, qword ptr [rax + ARR_COUNT]
    mov r14, qword ptr [rax + ARR_ENTRIES]
    add r14, ENT_VAL
    test rcx, rcx
    jz Lh_err_args
    mov qword ptr [rsp + V25], r14
    lea rax, [r14 + ENT_SIZE]
    mov qword ptr [rsp + V26], rax
    dec rcx
    mov qword ptr [rsp + V27], rcx
1:  cmp qword ptr [rsp + V27], 0
    je 90f
    mov rax, qword ptr [rsp + V25]  # compare(best, candidate) * -dir > 0
    mov rdi, qword ptr [rax]
    mov rsi, qword ptr [rax + 8]
    mov rdx, qword ptr [rax + 16]
    mov rax, qword ptr [rsp + V26]
    mov rcx, qword ptr [rax]
    mov r8, qword ptr [rax + 8]
    mov r9, qword ptr [rax + 16]
    call _val_compare
    mov rcx, r13
    neg rcx
    imul rax, rcx
    test rax, rax
    jle 2f
    mov rax, qword ptr [rsp + V26]
    mov qword ptr [rsp + V25], rax
2:  add qword ptr [rsp + V26], ENT_SIZE
    dec qword ptr [rsp + V27]
    jmp 1b
# two values: lhs wins when (max) lhs >= rhs / (min) lhs < rhs
20: lea rax, [rbx + 24]
    mov qword ptr [rsp + V26], rax
    mov r8, qword ptr [rbx]
    mov r14, qword ptr [rbx + 8]
    mov r9, qword ptr [rbx + 24]
    mov r15, qword ptr [rbx + 32]
    cmp r8, V_INT
    jne 23f
    cmp r9, V_INT
    jne 21f
    xor eax, eax
    xor edx, edx
    cmp r14, r15
    setge al
    setl dl
    jmp 28f
21: cmp r9, V_FLOAT
    jne 27f
    mov rdi, r14
    call _h_exact
    test rax, rax
    jz 27f
    movq xmm0, rdx
    movq xmm1, r15
    jmp 26f
23: cmp r8, V_FLOAT
    jne 27f
    movq xmm0, r14
    cmp r9, V_FLOAT
    jne 24f
    movq xmm1, r15
    jmp 26f
24: cmp r9, V_INT
    jne 27f
    mov rdi, r15
    call _h_exact
    test rax, rax
    jz 27f
    movq xmm0, r14
    movq xmm1, rdx
26: xor eax, eax                    # NAN: neither
    xor edx, edx
    ucomisd xmm0, xmm1
    jp 28f
    setae al
    setb dl
    jmp 28f
27: mov rdi, qword ptr [rbx]        # generic: compare(lhs, rhs)
    mov rsi, qword ptr [rbx + 8]
    mov rdx, qword ptr [rbx + 16]
    mov rcx, qword ptr [rbx + 24]
    mov r8, qword ptr [rbx + 32]
    mov r9, qword ptr [rbx + 40]
    call _val_compare
    xor ecx, ecx
    xor edx, edx
    cmp rax, 0
    setl dl
    setge cl
    mov rax, rcx
28: test r13, r13                   # rax: max picks lhs, rdx: min picks lhs
    cmovle rax, rdx
    mov rcx, qword ptr [rsp + V26]
    test rax, rax
    cmovnz rcx, rbx
    mov qword ptr [rsp + V25], rcx
    jmp 90f
# three or more: V27 mode 0 int (V28 = best int), 1 float (V28 = bits),
# 2 generic; V26 = i, r14 = args[i], r15 = its value
30: mov qword ptr [rsp + V25], rbx
    mov qword ptr [rsp + V26], 1
    mov r8, qword ptr [rbx]
    mov rax, qword ptr [rbx + 8]
    mov qword ptr [rsp + V28], rax
    mov qword ptr [rsp + V27], 2
    cmp r8, V_INT
    jne 31f
    mov qword ptr [rsp + V27], 0
    jmp 32f
31: cmp r8, V_FLOAT
    jne 32f
    mov qword ptr [rsp + V27], 1
32: mov rax, qword ptr [rsp + V26]
    cmp rax, r12
    jae 90f
    lea r14, [rax + rax * 2]
    lea r14, [rbx + r14 * 8]        # args[i]
    mov r8, qword ptr [r14]
    mov r15, qword ptr [r14 + 8]
    mov rax, qword ptr [rsp + V27]
    cmp rax, 1
    jb 33f
    je 35f
    jmp 38f
33: cmp r8, V_INT                   # int mode
    jne 34f
    mov rax, qword ptr [rsp + V28]
    test r13, r13
    jl 331f
    cmp rax, r15
    jge 39f
    jmp 332f
331: cmp rax, r15
    jle 39f
332: mov qword ptr [rsp + V28], r15
    mov qword ptr [rsp + V25], r14
    jmp 39f
34: cmp r8, V_FLOAT
    jne 37f
    mov rdi, qword ptr [rsp + V28]
    call _h_exact
    test rax, rax
    jz 37f
    mov qword ptr [rsp + V28], rdx
    mov qword ptr [rsp + V27], 1
    mov r8, qword ptr [r14]
    mov r15, qword ptr [r14 + 8]
35: cmp r8, V_FLOAT                 # float mode
    jne 36f
    movq xmm1, r15
    jmp 351f
36: cmp r8, V_INT
    jne 37f
    mov rdi, r15
    call _h_exact
    test rax, rax
    jz 37f
    movq xmm1, rdx
351: movq xmm0, qword ptr [rsp + V28] # max: cur < x, min: cur > x
    test r13, r13
    jl 352f
    ucomisd xmm0, xmm1
    jp 39f
    jb 353f
    jmp 39f
352: ucomisd xmm1, xmm0
    jp 39f
    jb 353f
    jmp 39f
353: movq qword ptr [rsp + V28], xmm1
    mov qword ptr [rsp + V25], r14
    jmp 39f
37: mov qword ptr [rsp + V27], 2    # generic: compare(args[i], best) * dir > 0
38: mov rdi, qword ptr [r14]
    mov rsi, qword ptr [r14 + 8]
    mov rdx, qword ptr [r14 + 16]
    mov rax, qword ptr [rsp + V25]
    mov r8, qword ptr [rax + 8]
    mov r9, qword ptr [rax + 16]
    mov rcx, qword ptr [rax]
    call _val_compare
    imul rax, r13
    test rax, rax
    jle 39f
    mov qword ptr [rsp + V25], r14
39: inc qword ptr [rsp + V26]
    jmp 32b
90: mov rax, qword ptr [rsp + V25]
    mov rdx, qword ptr [rax + 8]
    mov rcx, qword ptr [rax + 16]
    mov rax, qword ptr [rax]
    jmp Lh_value

# floatval / doubleval: the (float) cast
HANDLER _bf_floatval
    NEED 1
    ARG 0
    call _val_to_float
    jmp Lh_float

HANDLER _bf_is_float
    NEED 1
    xor eax, eax
    cmp qword ptr [rbx], V_FLOAT
    sete al
    jmp Lh_bool

HANDLER _bf_pi
    mov rax, 0x400921fb54442d18
    jmp Lh_float

HANDLER _bf_sqrt
    NEED 1
    DARG 0
    mov rdi, rax
    call _m_sqrt
    jmp Lh_float

HANDLER _bf_is_finite
    NEED 1
    DARG 0
    shr rax, 52
    and eax, 0x7ff
    cmp eax, 0x7ff
    setne al
    movzx eax, al
    jmp Lh_bool

HANDLER _bf_is_infinite
    NEED 1
    DARG 0
    add rax, rax
    mov rcx, 0xffe0000000000000
    cmp rax, rcx
    sete al
    movzx eax, al
    jmp Lh_bool

HANDLER _bf_is_nan
    NEED 1
    DARG 0
    add rax, rax
    mov rcx, 0xffe0000000000000
    cmp rax, rcx
    seta al
    movzx eax, al
    jmp Lh_bool

# fdiv: IEEE division (no error for 0)
HANDLER _bf_fdiv
    NEED 2
    DARG 0
    mov r13, rax
    DARG 1
    movq xmm0, r13
    movq xmm1, rax
    divsd xmm0, xmm1
    movq rax, xmm0
    jmp Lh_float

HANDLER _bf_fmod
    NEED 2
    DARG 0
    mov r13, rax
    DARG 1
    mov rsi, rax
    mov rdi, r13
    call _flt_fmod
    jmp Lh_float

# pow(base, exp): the ** operator
HANDLER _bf_pow
    NEED 2
    mov rcx, qword ptr [rbx + 24]
    mov r8, qword ptr [rbx + 32]
    mov r9, qword ptr [rbx + 40]
    ARG 0
    call _val_pow
    jmp Lh_value

# The C math functions PHP calls: musl's, bit for bit (Libm.x86_64.s)
.macro LIBM1 name, fn
HANDLER \name
    NEED 1
    DARG 0
    mov rdi, rax
    call \fn
    jmp Lh_float
.endm
.macro LIBM2 name, fn
HANDLER \name
    NEED 2
    DARG 0
    mov r13, rax
    DARG 1
    mov rsi, rax
    mov rdi, r13
    call \fn
    jmp Lh_float
.endm
LIBM1 _bf_exp, _m_exp
LIBM1 _bf_expm1, _m_expm1
LIBM1 _bf_log10, _m_log10
LIBM1 _bf_log1p, _m_log1p
LIBM1 _bf_sin, _m_sin
LIBM1 _bf_cos, _m_cos
LIBM1 _bf_tan, _m_tan
LIBM1 _bf_asin, _m_asin
LIBM1 _bf_acos, _m_acos
LIBM1 _bf_atan, _m_atan
LIBM1 _bf_sinh, _m_sinh
LIBM1 _bf_cosh, _m_cosh
LIBM1 _bf_tanh, _m_tanh
LIBM1 _bf_asinh, _m_asinh
LIBM1 _bf_acosh, _m_acosh
LIBM1 _bf_atanh, _m_atanh
LIBM2 _bf_atan2, _m_atan2
LIBM2 _bf_hypot, _m_hypot

# log(num, base = M_E): base 2 → log2, 10 → log10, 1 → NAN, <= 0 → error,
# else log(num) / log(base) (divsd: inf/inf is the default NaN 0xfff8...)
HANDLER _bf_log
    NEED 1
    DARG 0
    mov r13, rax
    cmp r12, 2
    jae 1f
    mov rdi, r13
    call _m_log
    jmp Lh_float
1:  DARG 1
    mov r14, rax
    mov rcx, 0x4000000000000000     # 2.0
    cmp r14, rcx
    jne 2f
    mov rdi, r13
    call _m_log2
    jmp Lh_float
2:  mov rcx, 0x4024000000000000     # 10.0
    cmp r14, rcx
    jne 3f
    mov rdi, r13
    call _m_log10
    jmp Lh_float
3:  mov rcx, 0x3ff0000000000000     # 1.0
    cmp r14, rcx
    jne 4f
    mov rax, 0x7ff8000000000000     # ZEND_NAN
    jmp Lh_float
4:  movq xmm0, r14
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    ja 5f                           # > 0
    jp 5f                           # NAN
    LSTR rdi, "log(): Argument #2 ($base) must be greater than 0"
    call _val_set_error
    jmp Lh_null
5:  mov rdi, r13
    call _m_log
    mov r13, rax
    mov rdi, r14
    call _m_log
    movq xmm0, r13
    movq xmm1, rax
    divsd xmm0, xmm1
    movq rax, xmm0
    jmp Lh_float

# deg2rad: (num / 180.0) * M_PI; rad2deg: (num / M_PI) * 180.0
HANDLER _bf_deg2rad
    NEED 1
    DARG 0
    movq xmm0, rax
    mov rcx, 0x4066800000000000     # 180.0
    movq xmm1, rcx
    divsd xmm0, xmm1
    mov rcx, 0x400921fb54442d18     # M_PI
    movq xmm1, rcx
    mulsd xmm0, xmm1
    movq rax, xmm0
    jmp Lh_float

HANDLER _bf_rad2deg
    NEED 1
    DARG 0
    movq xmm0, rax
    mov rcx, 0x400921fb54442d18     # M_PI
    movq xmm1, rcx
    divsd xmm0, xmm1
    mov rcx, 0x4066800000000000     # 180.0
    movq xmm1, rcx
    mulsd xmm0, xmm1
    movq rax, xmm0
    jmp Lh_float

# floor / ceil: always a float
HANDLER _bf_floor
    NEED 1
    NARG 0
    mov rdi, rax
    mov rsi, rdx
    call _h_as_dbl
    mov rdi, rax
    xor esi, esi
    call _h_frint
    jmp Lh_float

HANDLER _bf_ceil
    NEED 1
    NARG 0
    mov rdi, rax
    mov rsi, rdx
    call _h_as_dbl
    mov rdi, rax
    mov esi, 1
    call _h_frint
    jmp Lh_float

# bits _h_frint(bits, up) — leaf; floor (up = 0) / ceil (up = 1), like
# frintm / frintp (no SSE4.1 roundsd): a zero result keeps the sign of x
_h_frint:
    mov rax, rdi
    mov rcx, rdi
    btr rcx, 63
    mov rdx, 0x4330000000000000     # |x| >= 2^52, INF, NAN: already integral
    cmp rcx, rdx
    jae 9f
    movq xmm0, rdi
    cvttsd2si rcx, xmm0             # |x| < 2^52: fits
    cvtsi2sd xmm1, rcx
    mov rdx, 0x3ff0000000000000
    movq xmm2, rdx
    test esi, esi
    jnz 2f
    ucomisd xmm1, xmm0              # floor: trunc > x -> trunc - 1
    jbe 3f
    subsd xmm1, xmm2
    jmp 3f
2:  ucomisd xmm0, xmm1              # ceil: x > trunc -> trunc + 1
    jbe 3f
    addsd xmm1, xmm2
3:  movq rax, xmm1
    mov rcx, rax
    add rcx, rcx
    jnz 9f
    mov rax, rdi                    # +-0 with the sign of x
    shr rax, 63
    shl rax, 63
9:  ret

# round(num, precision = 0, mode = PHP_ROUND_HALF_UP): always a float
HANDLER _bf_round
    NEED 1
    NARG 0
    mov r13, rax
    mov r14, rdx
    IARG 1, 0
    mov rcx, 0x7fffffff             # as a C int
    cmp rax, rcx
    cmovg rax, rcx
    mov rcx, -0x80000000
    cmp rax, rcx
    cmovl rax, rcx
    mov r15, rax
    IARG 2, 1
    mov qword ptr [rsp + V24], rax
    lea rcx, [rax - 1]
    cmp rcx, 3
    ja 2f
    mov rdi, r13
    mov rsi, r14
    call _h_as_dbl
    cmp r13, V_INT                  # an int with precision >= 0 is exact
    jne 1f
    test r15, r15
    jns Lh_float
1:  mov rdi, rax
    mov rsi, r15
    mov rdx, qword ptr [rsp + V24]
    call _flt_round
    jmp Lh_float
2:  LSTR rdi, "round(): Argument #3 ($mode) must be a valid rounding mode (RoundingMode::*)"
    call _val_set_error
    jmp Lh_null

# intdiv(int, int)
HANDLER _bf_intdiv
    NEED 2
    ARG 0
    call _h_long
    test rdx, rdx
    jz Lh_err_args
    mov r13, rax
    ARG 1
    call _h_long
    test rdx, rdx
    jz Lh_err_args
    test rax, rax
    jz 1f
    cmp rax, -1
    jne 3f
    mov rcx, 0x8000000000000000
    cmp r13, rcx
    je 2f
3:  mov rcx, rax
    mov rax, r13
    cqo
    idiv rcx
    jmp Lh_int
1:  LSTR rdi, "Division by zero"
    call _val_set_error
    jmp Lh_null
2:  LSTR rdi, "Division of PHP_INT_MIN by -1 is not an integer"
    call _val_set_error
    jmp Lh_null

# (int, ok) _h_long(t, a, b) — Z_PARAM_LONG: floats must be finite and in
# range (then truncated)
_h_long:
    sub rsp, 8
    call _h_num
    test rax, rax
    jz 8f
    cmp rax, V_INT
    je 7f
    movq xmm0, rdx                  # -2^63 <= d < 2^63 (false for NAN)
    mov rax, 0x43e0000000000000
    movq xmm1, rax
    ucomisd xmm0, xmm1
    jp 8f
    jae 8f
    mov rax, 0xc3e0000000000000
    movq xmm1, rax
    ucomisd xmm0, xmm1
    jb 8f
    cvttsd2si rdx, xmm0
7:  mov rax, rdx
    mov edx, 1
    add rsp, 8
    ret
8:  xor eax, eax
    xor edx, edx
    add rsp, 8
    ret

# abs(int|float): abs(PHP_INT_MIN) is a float
HANDLER _bf_abs
    NEED 1
    NARG 0
    cmp rax, V_FLOAT
    je 1f
    mov rax, rdx
    neg rax
    cmovs rax, rdx
    test rax, rax
    jns Lh_int
    mov rax, 0x43e0000000000000     # 2^63
    jmp Lh_float
1:  mov rax, rdx
    btr rax, 63
    jmp Lh_float

# str_pad(string, length, pad_string = " ", pad_type = STR_PAD_RIGHT)
HANDLER _bf_str_pad
    NEED 2
    SARG 0
    mov r13, rax
    mov r14, rdx
    IARG 1, 0
    mov r15, rax
    lea rax, [rip + h_space]
    mov qword ptr [rsp + V24], rax
    mov qword ptr [rsp + V25], 1
    cmp r12, 3
    jb 1f
    SARG 2
    mov qword ptr [rsp + V24], rax
    mov qword ptr [rsp + V25], rdx
    test rdx, rdx
    jz Lh_err_args
1:  IARG 3, 1
    mov qword ptr [rsp + V26], rax
    mov rcx, r15
    sub rcx, r14                    # padding needed
    jle 5f
    mov qword ptr [rsp + V27], rcx
    mov qword ptr [rsp + V28], rcx  # STR_PAD_LEFT (0): all on the left
    test rax, rax
    jz 2f
    mov qword ptr [rsp + V28], 0    # STR_PAD_RIGHT (1)
    cmp rax, 2
    jne 2f
    shr rcx, 1                      # STR_PAD_BOTH (2)
    mov qword ptr [rsp + V28], rcx
2:  mov rdi, r15
    call _sb_start
    mov rdi, qword ptr [rsp + V24]
    mov rsi, qword ptr [rsp + V25]
    mov rdx, qword ptr [rsp + V28]
    call _sb_cycle
    mov rdi, r13
    mov rsi, r14
    call _sb_put
    mov rdi, qword ptr [rsp + V24]
    mov rsi, qword ptr [rsp + V25]
    mov rdx, qword ptr [rsp + V27]
    sub rdx, qword ptr [rsp + V28]
    call _sb_cycle
    jmp Lh_sb
5:  mov rax, r13
    mov rdx, r14
    jmp Lh_str

HANDLER _bf_strrev
    NEED 1
    SARG 0
    mov r13, rax
    mov r14, rdx
    mov rdi, rdx
    call _h_alloc
    test rax, rax
    jz Lh_null
    xor ecx, ecx
1:  cmp rcx, r14
    jae 2f
    mov rdx, r14
    sub rdx, rcx
    movzx r8d, byte ptr [r13 + rdx - 1]
    mov byte ptr [rax + rcx], r8b
    inc rcx
    jmp 1b
2:  mov rdx, r14
    jmp Lh_str

# sprintf(format, ...values) — %[argnum$][flags][width][.precision]spec,
# flags - + 0 space 'c; specs s d u c x X o b, and e E f F g G on integers
HANDLER _bf_sprintf
    NEED 1
    SARG 0
    mov r13, rax                    # format
    mov r14, rdx
    lea rdi, [rdx + 32]
    call _sb_start
    xor r15d, r15d                  # position in the format
    mov qword ptr [rsp + V24], 1    # next sequential argument
1:  lea rdi, [r13 + r15]
    mov rsi, r14
    sub rsi, r15
    mov edx, 37
    call _mem_chr
    test rax, rax
    js 90f
    mov qword ptr [rsp + V25], rax
    lea rdi, [r13 + r15]
    mov rsi, rax
    call _sb_put
    add r15, qword ptr [rsp + V25]
    inc r15                         # past the '%'
    cmp r15, r14
    jae 98f
    cmp byte ptr [r13 + r15], 37
    jne 2f
    mov edi, 37
    call _sb_byte
    inc r15
    jmp 1b
2:  mov qword ptr fs:[T_h_spec + SP_LEFT], 0
    mov qword ptr fs:[T_h_spec + SP_PLUS], 0
    mov qword ptr fs:[T_h_spec + SP_PAD], 32
    mov qword ptr fs:[T_h_spec + SP_WIDTH], 0
    mov qword ptr fs:[T_h_spec + SP_PREC], -1
    mov qword ptr fs:[T_h_spec + SP_ARGN], 0
    mov rdi, r13                    # argnum$
    mov rsi, r15
    mov rdx, r14
    call _h_digits
    cmp rdx, r15
    je 3f
    cmp rdx, r14
    jae 3f
    cmp byte ptr [r13 + rdx], 36
    jne 3f
    test rax, rax
    jz 98f
    mov qword ptr fs:[T_h_spec + SP_ARGN], rax
    lea r15, [rdx + 1]
3:  cmp r15, r14                    # flags
    jae 98f
    movzx eax, byte ptr [r13 + r15]
    cmp eax, 45
    jne 31f
    mov qword ptr fs:[T_h_spec + SP_LEFT], 1
    jmp 39f
31: cmp eax, 43
    jne 32f
    mov qword ptr fs:[T_h_spec + SP_PLUS], 1
    jmp 39f
32: cmp eax, 48
    je 33f
    cmp eax, 32
    jne 34f
33: mov qword ptr fs:[T_h_spec + SP_PAD], rax
    jmp 39f
34: cmp eax, 39
    jne 4f
    inc r15
    cmp r15, r14
    jae 98f
    movzx eax, byte ptr [r13 + r15]
    mov qword ptr fs:[T_h_spec + SP_PAD], rax
39: inc r15
    jmp 3b
4:  mov rdi, r13                    # width
    mov rsi, r15
    mov rdx, r14
    call _h_digits
    mov qword ptr fs:[T_h_spec + SP_WIDTH], rax
    mov r15, rdx
    cmp r15, r14
    jae 98f
    cmp byte ptr [r13 + r15], 46
    jne 5f
    mov rdi, r13                    # .precision
    lea rsi, [r15 + 1]
    mov rdx, r14
    call _h_digits
    mov qword ptr fs:[T_h_spec + SP_PREC], rax
    mov r15, rdx
5:  cmp r15, r14
    jae 98f
    movzx eax, byte ptr [r13 + r15] # the conversion
    inc r15
    mov rcx, qword ptr fs:[T_h_spec + SP_ARGN]
    test rcx, rcx
    jnz 51f
    mov rcx, qword ptr [rsp + V24]
    inc qword ptr [rsp + V24]
51: cmp rcx, r12
    jae 97f
    lea rcx, [rcx + rcx * 2]
    lea rcx, [rbx + rcx * 8]
    mov qword ptr [rsp + V28], rcx  # its argument
    cmp eax, 115
    je 60f
    cmp eax, 100
    je 61f
    cmp eax, 117
    je 62f
    cmp eax, 120
    je 63f
    cmp eax, 88
    je 64f
    cmp eax, 111
    je 65f
    cmp eax, 98
    je 66f
    cmp eax, 99
    je 67f
    cmp eax, 102
    je 70f
    cmp eax, 70
    je 70f
    cmp eax, 101
    je 70f
    cmp eax, 69
    je 70f
    cmp eax, 103
    je 70f
    cmp eax, 71
    je 70f
    jmp 98f
60: mov rcx, qword ptr [rsp + V28]  # %s
    mov rdi, qword ptr [rcx]
    mov rsi, qword ptr [rcx + 8]
    mov rdx, qword ptr [rcx + 16]
    call _val_to_str
    mov rcx, qword ptr fs:[T_h_spec + SP_PREC]
    test rcx, rcx
    js 601f
    cmp rdx, rcx
    jbe 601f
    mov rdx, rcx
601: mov rcx, rdx
    mov rdx, rax
    xor edi, edi
    xor esi, esi
    call _h_sp_emit
    jmp 1b
61: mov rcx, qword ptr [rsp + V28]  # %d
    mov rdi, qword ptr [rcx]
    mov rsi, qword ptr [rcx + 8]
    mov rdx, qword ptr [rcx + 16]
    call _val_to_int
    mov qword ptr [rsp + V27], rax
    mov rdi, rax
    test rdi, rdi
    jns 6101f
    neg rdi
6101: mov esi, 10
    xor edx, edx
    TLA rcx, T_h_numbuf
    call _h_utoa
    mov rcx, rax
    TLA rdx, T_h_numbuf
    cmp qword ptr [rsp + V27], 0
    jge 611f
    LA rdi, h_minus
    mov esi, 1
    jmp 613f
611: cmp qword ptr fs:[T_h_spec + SP_PLUS], 0
    je 612f
    LA rdi, h_plus
    mov esi, 1
    jmp 613f
612: xor edi, edi
    xor esi, esi
613: call _h_sp_emit
    jmp 1b
62: mov qword ptr [rsp + V25], 10   # %u
    mov qword ptr [rsp + V27], 0
    jmp 69f
63: mov qword ptr [rsp + V25], 16   # %x
    mov qword ptr [rsp + V27], 0
    jmp 69f
64: mov qword ptr [rsp + V25], 16   # %X
    mov qword ptr [rsp + V27], 1
    jmp 69f
65: mov qword ptr [rsp + V25], 8    # %o
    mov qword ptr [rsp + V27], 0
    jmp 69f
66: mov qword ptr [rsp + V25], 2    # %b
    mov qword ptr [rsp + V27], 0
69: mov rcx, qword ptr [rsp + V28]
    mov rdi, qword ptr [rcx]
    mov rsi, qword ptr [rcx + 8]
    mov rdx, qword ptr [rcx + 16]
    call _val_to_int
    mov rdi, rax
    mov rsi, qword ptr [rsp + V25]
    mov rdx, qword ptr [rsp + V27]
    TLA rcx, T_h_numbuf
    call _h_utoa
    mov rcx, rax
    TLA rdx, T_h_numbuf
    xor edi, edi
    xor esi, esi
    call _h_sp_emit
    jmp 1b
# %e %E %f %F %g %G: php_sprintf_appenddouble
#   V27 the conversion, V25 the bits, V26 precision, VTMP buffer
70: mov qword ptr [rsp + V27], rax
    mov rcx, qword ptr [rsp + V28]
    mov rdi, qword ptr [rcx]
    mov rsi, qword ptr [rcx + 8]
    mov rdx, qword ptr [rcx + 16]
    call _val_to_float
    mov qword ptr [rsp + V25], rax
    mov rcx, qword ptr fs:[T_h_spec + SP_PREC] # 6 by default, at most 53
    test rcx, rcx
    jns 71f
    mov ecx, 6
71: cmp rcx, 53
    jle 711f
    mov ecx, 53
711: mov qword ptr [rsp + V26], rcx
    mov rcx, rax
    shr rcx, 52
    and ecx, 0x7ff
    cmp ecx, 0x7ff
    je 78f
    mov edi, 400
    call _h_alloc
    test rax, rax
    jz Lh_null
    mov qword ptr [rsp + VTMP], rax
    mov rcx, qword ptr [rsp + V27]
    or ecx, 0x20
    cmp ecx, 103
    je 72f
    mov rdi, qword ptr [rsp + V25]  # e E f F
    mov rsi, qword ptr [rsp + V27]
    cmp rsi, 102
    jne 712f
    mov esi, 70
712: mov rdx, qword ptr [rsp + V26]
    mov rcx, qword ptr [rsp + VTMP]
    call _flt_conv_fp
    mov rcx, rax
    mov r8, rdx
    mov rdx, qword ptr [rsp + VTMP]
    test r8, r8
    jz 74f
    jmp 73f
72: mov rsi, qword ptr [rsp + V26]  # g G: zend_gcvt, precision 0 means 1
    test rsi, rsi
    jnz 721f
    mov esi, 1
721: mov edx, 101
    cmp qword ptr [rsp + V27], 71
    jne 722f
    mov edx, 69
722: mov rdi, qword ptr [rsp + V25]
    mov rcx, qword ptr [rsp + VTMP]
    call _flt_gcvt
    mov rcx, rax
    mov rdx, qword ptr [rsp + VTMP]
    cmp byte ptr [rdx], 45
    jne 74f
    inc rdx
    dec rcx
73: LA rdi, h_minus
    mov esi, 1
    jmp 76f
74: cmp qword ptr fs:[T_h_spec + SP_PLUS], 0
    je 75f
    LA rdi, h_plus
    mov esi, 1
    jmp 76f
75: xor edi, edi
    xor esi, esi
76: call _h_sp_emit
    jmp 1b
# NaN / INF / -INF: never padded to the width; with '0' padding and a sign
# the sign replaces the first character
78: mov rax, qword ptr [rsp + V25]
    mov rcx, 0x000fffffffffffff
    test rax, rcx
    jz 781f
    LSTR rdi, "NaN"
    mov esi, 3
    xor edx, edx                    # not negative
    jmp 782f
781: LSTR rdi, "-INF"
    mov esi, 4
    mov edx, 1
    test rax, rax
    js 782f
    inc rdi
    mov esi, 3
    xor edx, edx
782: mov rcx, qword ptr fs:[T_h_spec + SP_PLUS]
    or rcx, rdx
    jz 783f
    cmp qword ptr fs:[T_h_spec + SP_LEFT], 0
    jne 783f
    cmp qword ptr fs:[T_h_spec + SP_PAD], 48
    jne 783f
    mov qword ptr [rsp + V25], rdi
    mov qword ptr [rsp + V26], rsi
    mov edi, 45
    test rdx, rdx
    jnz 784f
    mov edi, 43
784: call _sb_byte
    mov rdi, qword ptr [rsp + V25]
    inc rdi
    mov rsi, qword ptr [rsp + V26]
    dec rsi
783: call _sb_put
    jmp 1b
67: mov rcx, qword ptr [rsp + V28]  # %c
    mov rdi, qword ptr [rcx]
    mov rsi, qword ptr [rcx + 8]
    mov rdx, qword ptr [rcx + 16]
    call _val_to_int
    mov rdi, rax
    call _sb_byte
    jmp 1b
90: lea rdi, [r13 + r15]
    mov rsi, r14
    sub rsi, r15
    call _sb_put
    jmp Lh_sb
97: LSTR rdi, "sprintf(): too few arguments"
    call _val_set_error
    jmp Lh_null
98: LSTR rdi, "sprintf(): invalid format"
    call _val_set_error
    jmp Lh_null

# ===========================================================================
#  Str::
# ===========================================================================
HANDLER _bf_str_length
    NEED 1
    SARG 0
    mov rdi, rax
    mov rsi, rdx
    call _h_cp_count
    jmp Lh_int

# Str::limit(value, limit = 100, end = '...', preserveWords = false)
HANDLER _bf_str_limit
    NEED 1
    SARG 0
    mov r13, rax
    mov r14, rdx
    IARG 1, 100
    xor ecx, ecx
    test rax, rax
    cmovl rax, rcx
    mov r15, rax
    lea rax, [rip + h_dots]
    mov qword ptr [rsp + V24], rax
    mov qword ptr [rsp + V25], 3
    cmp r12, 3
    jb 1f
    SARG 2
    mov qword ptr [rsp + V24], rax
    mov qword ptr [rsp + V25], rdx
1:  mov qword ptr [rsp + V26], 0
    cmp r12, 4
    jb 2f
    ARG 3
    call _val_truthy
    mov qword ptr [rsp + V26], rax
2:  mov rdi, r13
    mov rsi, r14
    call _h_cp_count
    cmp rax, r15
    jg 3f
    mov rax, r13
    mov rdx, r14
    jmp Lh_str
3:  mov rdi, r13
    mov rsi, r14
    mov rdx, r15
    call _h_cp_offset
    mov qword ptr [rsp + V27], rax  # cut position
    mov rdi, r13
    mov rsi, rax
    LA rdx, h_ws
    mov ecx, 6
    mov r8d, 2
    call _h_trim
    cmp qword ptr [rsp + V26], 0
    je 5f
    mov rcx, qword ptr [rsp + V27]  # preserveWords: a cut inside a word
    cmp byte ptr [r13 + rcx], 32    # backs up to the last whitespace
    je 5f
    mov rcx, rdx
4:  test rcx, rcx
    jz 5f
    dec rcx
    movzx r8d, byte ptr [rax + rcx]
    cmp r8d, 32
    je 41f
    lea r9d, [r8 - 9]
    cmp r9d, 4
    ja 4b
41: mov rdx, rcx
5:  mov rdi, rax
    mov rsi, rdx
    mov rdx, qword ptr [rsp + V24]
    mov rcx, qword ptr [rsp + V25]
    call _h_concat
    test rax, rax
    jz Lh_null
    jmp Lh_str

# Str::title(value) — mb_convert_case(MB_CASE_TITLE), ASCII letters
HANDLER _bf_str_title
    NEED 1
    SARG 0
    mov r13, rax
    mov r14, rdx
    mov rdi, rdx
    call _h_alloc
    test rax, rax
    jz Lh_null
    mov r15, rax
    xor ecx, ecx                    # i
    xor r8d, r8d                    # inside a word
1:  cmp rcx, r14
    jae 8f
    movzx eax, byte ptr [r13 + rcx]
    mov edx, eax
    or edx, 32
    sub edx, 97
    cmp edx, 26
    jae 3f
    test r8, r8
    jz 2f
    TOLOWER rax, r9
    jmp 7f
2:  TOUPPER rax, r9
    mov r8d, 1
    jmp 7f
3:  cmp eax, 39                     # case-ignorable: ' . : ^ `
    je 7f
    cmp eax, 46
    je 7f
    cmp eax, 58
    je 7f
    cmp eax, 94
    je 7f
    cmp eax, 96
    je 7f
    xor r8d, r8d
    cmp eax, 0x80                   # UTF-8 bytes count as letters
    setae r8b
7:  mov byte ptr [r15 + rcx], al
    inc rcx
    jmp 1b
8:  mov rax, r15
    mov rdx, r14
    jmp Lh_str

# Str::slug(title, separator = '-') — ASCII; other bytes are dropped
HANDLER _bf_str_slug
    NEED 1
    SARG 0
    mov r13, rax
    mov r14, rdx
    LA r15, h_dash
    mov qword ptr [rsp + V24], 1
    cmp r12, 2
    jb 1f
    SARG 1
    mov r15, rax
    mov qword ptr [rsp + V24], rdx
1:  mov qword ptr [rsp + V25], 45   # the "flip" separator becomes a boundary
    cmp qword ptr [rsp + V24], 1
    jne 2f
    cmp byte ptr [r15], 45
    jne 2f
    mov qword ptr [rsp + V25], 95
2:  mov rdi, r13                    # '@' → separator "at" separator
    mov rsi, r14
    LA rdx, h_at
    mov ecx, 1
    LA r8, h_sp_at
    mov r9d, 4
    call _h_replace
    mov r13, rax
    mov r14, rdx
    lea rdi, [rdx + 8]
    call _sb_start
    mov qword ptr [rsp + V26], 0    # i
    mov qword ptr [rsp + V27], 0    # a boundary is pending
    mov qword ptr [rsp + V28], 0    # output is non-empty
3:  mov rax, qword ptr [rsp + V26]
    cmp rax, r14
    jae Lh_sb
    movzx ebx, byte ptr [r13 + rax]
    inc qword ptr [rsp + V26]
    lea eax, [rbx - 48]
    cmp eax, 10
    jb 5f
    mov eax, ebx
    or eax, 32
    sub eax, 97
    cmp eax, 26
    jb 5f
    cmp ebx, 32
    je 4f
    lea eax, [rbx - 9]
    cmp eax, 5
    jb 4f
    cmp rbx, qword ptr [rsp + V25]
    je 4f
    mov rdi, r15
    mov rsi, qword ptr [rsp + V24]
    mov rdx, rbx
    call _mem_chr
    test rax, rax
    js 3b                           # punctuation: dropped
4:  mov qword ptr [rsp + V27], 1
    jmp 3b
5:  TOLOWER rbx, rax
    cmp qword ptr [rsp + V27], 0
    je 6f
    cmp qword ptr [rsp + V28], 0
    je 6f
    mov rdi, r15
    mov rsi, qword ptr [rsp + V24]
    call _sb_put
6:  mov qword ptr [rsp + V27], 0
    mov qword ptr [rsp + V28], 1
    mov rdi, rbx
    call _sb_byte
    jmp 3b

# Str::plural(value, count = 2) — English subset: irregulars, uncountables,
# -y → -ies, -s/-x/-z/-ch/-sh → -es, else -s; an all-caps word stays all caps
HANDLER _bf_str_plural
    NEED 1
    SARG 0
    mov r13, rax
    mov r14, rdx
    cmp r12, 2
    jb 1f
    cmp qword ptr [rbx + 24], V_ARRAY
    jne 12f
    ARG 1
    call _val_count
    jmp 13f
12: IARG 1, 2
13: mov rcx, rax
    neg rcx
    cmovns rax, rcx
    cmp rax, 1
    je 99f
1:  test r14, r14
    jz 99f
    movzx r15d, byte ptr [r13 + r14 - 1]
    mov eax, r15d
    or eax, 32                      # last byte, lower case
    mov qword ptr [rsp + V24], rax
    lea ecx, [r15 - 48]
    cmp ecx, 10
    jb 11f
    sub eax, 97
    cmp eax, 26
    jae 99f                         # must end in a letter or digit
11: lea rax, [rip + h_uncount]
    mov qword ptr [rsp + V25], rax
2:  mov rax, qword ptr [rsp + V25]
    mov rdx, qword ptr [rax]
    test rdx, rdx
    jz 3f
    mov rdi, r13
    mov rsi, r14
    call _h_ieq
    test rax, rax
    jnz 99f
    add qword ptr [rsp + V25], 8
    jmp 2b
3:  mov qword ptr [rsp + V26], 1    # all caps (no lower-case letter)?
    xor ecx, ecx
31: cmp rcx, r14
    jae 32f
    movzx eax, byte ptr [r13 + rcx]
    inc rcx
    sub eax, 97
    cmp eax, 26
    jae 31b
    mov qword ptr [rsp + V26], 0
32: lea rax, [rip + h_irregular]
    mov qword ptr [rsp + V25], rax
33: mov rax, qword ptr [rsp + V25]
    mov rdx, qword ptr [rax]
    test rdx, rdx
    jz 4f
    mov rdi, r13
    mov rsi, r14
    call _h_ieq
    test rax, rax
    jnz 34f
    add qword ptr [rsp + V25], 16
    jmp 33b
34: mov rax, qword ptr [rsp + V25]  # irregular plural, in the word's case
    mov r15, qword ptr [rax + 8]
    mov rdi, r15
    call _str_len
    mov rsi, rax
    mov rdi, r15
    cmp qword ptr [rsp + V26], 0
    jne 36f
    movzx eax, byte ptr [r13]
    sub eax, 65
    cmp eax, 26
    jae 341f
    call _h_ucfirst_copy
    test rax, rax
    jz Lh_null
    jmp Lh_str
341: mov rax, rdi
    mov rdx, rsi
    jmp Lh_str
36: mov edx, 1
    call _h_case
    test rax, rax
    jz Lh_null
    jmp Lh_str
4:  mov qword ptr [rsp + V27], r14  # base length
    mov rax, qword ptr [rsp + V24]
    cmp eax, 121                    # -y after a consonant → -ies
    jne 5f
    cmp r14, 2
    jb 5f
    movzx ecx, byte ptr [r13 + r14 - 2]
    or ecx, 32
    cmp ecx, 97
    je 5f
    cmp ecx, 101
    je 5f
    cmp ecx, 105
    je 5f
    cmp ecx, 111
    je 5f
    cmp ecx, 117
    je 5f
    lea rax, [r14 - 1]
    mov qword ptr [rsp + V27], rax
    lea rax, [rip + hs_ies]
    mov qword ptr [rsp + V28], rax
    mov r15d, 3
    jmp 7f
5:  mov rax, qword ptr [rsp + V24]
    cmp eax, 115
    je 6f
    cmp eax, 120
    je 6f
    cmp eax, 122
    je 6f
    cmp eax, 104
    jne 51f
    cmp r14, 2
    jb 51f
    movzx ecx, byte ptr [r13 + r14 - 2]
    or ecx, 32
    cmp ecx, 99
    je 6f
    cmp ecx, 115
    je 6f
51: lea rax, [rip + hs_es + 1]      # "s" is the second byte of "es"
    mov qword ptr [rsp + V28], rax
    mov r15d, 1
    jmp 7f
6:  lea rax, [rip + hs_es]
    mov qword ptr [rsp + V28], rax
    mov r15d, 2
7:  mov rdi, r13
    mov rsi, qword ptr [rsp + V27]
    mov rdx, qword ptr [rsp + V28]
    mov rcx, r15
    call _h_concat
    test rax, rax
    jz Lh_null
    cmp qword ptr [rsp + V26], 0
    je Lh_str
    mov rdi, rax
    mov rsi, rdx
    mov edx, 1
    call _h_case
    test rax, rax
    jz Lh_null
    jmp Lh_str
99: mov rax, r13
    mov rdx, r14
    jmp Lh_str

# Str::contains / Str::startsWith / Str::endsWith (haystack, needles) —
# needles: a string or an array of strings; empty needles never match.
# Str::contains takes a third ignoreCase argument.
HANDLER _bf_str_s_contains
    mov qword ptr [rsp + V27], 0
    jmp Lh_needles
HANDLER _bf_str_s_starts_with
    mov qword ptr [rsp + V27], 1
    jmp Lh_needles
HANDLER _bf_str_s_ends_with
    mov qword ptr [rsp + V27], 2
Lh_needles:
    NEED 2
    SARG 0
    mov r13, rax
    mov r14, rdx
    mov qword ptr [rsp + V28], 0
    cmp qword ptr [rsp + V27], 0
    jne 1f
    cmp r12, 3
    jb 1f
    ARG 2
    call _val_truthy
    mov qword ptr [rsp + V28], rax
    test rax, rax
    jz 1f
    mov rdi, r13
    mov rsi, r14
    xor edx, edx
    call _h_case
    test rax, rax
    jz Lh_null
    mov r13, rax
    mov r14, rdx
1:  cmp qword ptr [rbx + 24], V_ARRAY
    je 2f
    lea r15, [rbx + 24]
    mov qword ptr [rsp + V24], 24
    mov qword ptr [rsp + V25], 1
    jmp 3f
2:  mov rax, qword ptr [rbx + 32]
    mov rcx, qword ptr [rax + ARR_COUNT]
    mov qword ptr [rsp + V25], rcx
    mov r15, qword ptr [rax + ARR_ENTRIES]
    add r15, ENT_VAL
    mov qword ptr [rsp + V24], ENT_SIZE
3:  cmp qword ptr [rsp + V25], 0
    je Lh_false
    mov rdi, qword ptr [r15]
    mov rsi, qword ptr [r15 + 8]
    mov rdx, qword ptr [r15 + 16]
    call _val_to_str
    test rdx, rdx
    jz 6f
    mov rbx, rax
    mov r12, rdx
    cmp qword ptr [rsp + V28], 0
    je 4f
    mov rdi, rax
    mov rsi, rdx
    xor edx, edx
    call _h_case
    test rax, rax
    jz Lh_null
    mov rbx, rax
    mov r12, rdx
4:  cmp r12, r14
    ja 6f
    cmp qword ptr [rsp + V27], 0
    jne 41f
    mov rdi, r13
    mov rsi, r14
    mov rdx, rbx
    mov rcx, r12
    call _mem_find
    test rax, rax
    jge Lh_true
    jmp 6f
41: mov rdi, r13
    cmp qword ptr [rsp + V27], 2
    jne 42f
    add rdi, r14
    sub rdi, r12
42: mov rsi, rbx
    mov rdx, r12
    call _mem_eq
    test rax, rax
    jnz Lh_true
6:  add r15, qword ptr [rsp + V24]
    dec qword ptr [rsp + V25]
    jmp 3b
