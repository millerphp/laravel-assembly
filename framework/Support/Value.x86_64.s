# ============================================================================
#  Value — PHP value semantics for the Blade engine (x86-64).
#  x86-64 port of Value.arm64.s; contract: framework/View/ENGINE.md
#  ("Value.<arch>.s"); layouts: view.inc.
#
#  A value is (type, a, b): passed in rdi, rsi, rdx (second value in
#  rcx, r8, r9) and returned in rax, rdx, rcx. A stored value is a 24-byte
#  slot. Everything allocated here comes from the per-request arena.
#
#  Internal helpers (not exported) use their own documented register
#  conventions; leaf helpers only touch caller-saved registers.
# ============================================================================
.include "laravel.inc"

.equ ARRF_HASINT, 2     /* internal: an int key was inserted, ARR_NEXT is live */
.equ TRASH_SIZE, 0x10000

# JSON writer state (_val_jstate)
.equ JS_BUF, 0
.equ JS_LEN, 8
.equ JS_CAP, 16
.equ JS_ERR, 24

SECTION_DATA
.p2align 3


SECTION_CSTRING
l_v_empty:   .asciz ""
l_v_one:     .asciz "1"
l_v_array:   .asciz "Array"
l_v_null:    .asciz "null"
l_v_true:    .asciz "true"
l_v_false:   .asciz "false"
l_v_e_oom:   .asciz "Out of memory (request arena exhausted)"
l_v_e_unsup: .asciz "Unsupported operand types"
l_v_e_div0:  .asciz "Division by zero"
l_v_e_mod0:  .asciz "Modulo by zero"
l_v_e_count: .asciz "count(): Argument #1 ($value) must be of type Countable|array"
l_v_e_obj2s: .asciz "Object of class stdClass could not be converted to string"
l_v_e_objarr:.asciz "Cannot use object of type stdClass as array"
l_v_e_stroff:.asciz "Cannot access offset of type string on string"
l_v_e_key:   .asciz "Illegal offset type"

# ============================================================================
#  Errors and memory
# ============================================================================

# void _val_set_error(msg_cstr) — first error wins (leaf)
FN _val_set_error
    cmp qword ptr fs:[T_val_error], 0
    jne 1f
    mov qword ptr fs:[T_val_error], rdi
1:  ret

# ptr val_alloc(size) — arena allocation; never 0 (sets the error instead)
val_alloc:
    sub rsp, 8
    call _arena_alloc
    test rax, rax
    jnz 1f
    lea rdi, [rip + l_v_e_oom]
    call _val_set_error
    TLA rax, T_val_trash
1:  add rsp, 8
    ret

# ============================================================================
#  Numbers <-> strings
# ============================================================================

# val_canon_int(rdi = ptr, rsi = len) -> rax = ok, rdx = value — leaf
#   A canonical decimal integer as PHP array keys use it: "7", "-7", "0";
#   not "07", "-0", "+7", " 7" or anything out of int64 range.
val_canon_int:
    test rsi, rsi
    jz 9f
    xor r10d, r10d
    movzx r9d, byte ptr [rdi]
    cmp r9d, 45
    jne 1f
    mov r10d, 1
    inc rdi
    dec rsi
    jz 9f
    movzx r9d, byte ptr [rdi]
1:  cmp r9d, 48
    jne 2f
    cmp rsi, 1
    jne 9f
    test r10, r10
    jnz 9f
    mov eax, 1
    xor edx, edx
    ret
2:  xor eax, eax
    xor ecx, ecx
    movabs r11, 0x1999999999999999
3:  cmp rcx, rsi
    jae 4f
    movzx r9d, byte ptr [rdi + rcx]
    sub r9d, 48
    cmp r9d, 9
    ja 9f
    cmp rax, r11
    ja 9f
    lea rax, [rax + rax*4]
    add rax, rax
    add rax, r9
    jc 9f
    inc rcx
    jmp 3b
4:  movabs r11, 0x8000000000000000
    test r10, r10
    jz 5f
    cmp rax, r11
    ja 9f
    neg rax
    mov rdx, rax
    mov eax, 1
    ret
5:  cmp rax, r11
    jae 9f
    mov rdx, rax
    mov eax, 1
    ret
9:  xor eax, eax
    xor edx, edx
    ret

# (rax = ptr, rdx = len) val_int_str(rdi = n) — signed decimal, NUL-terminated
val_int_str:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov edi, 24
    call val_alloc
    mov r12, rax
    mov rsi, rax
    mov rdi, rbx
    test rbx, rbx
    jns 1f
    mov byte ptr [rsi], 45
    inc rsi
    neg rdi                             # INT64_MIN stays 2^63 as unsigned
1:  call _uint_to_str
    mov rdx, rbx
    shr rdx, 63
    add rdx, rax
    mov byte ptr [r12 + rdx], 0
    mov rax, r12
    add rsp, 8
    pop r12
    pop rbx
    ret

# (type, value, info) _val_is_numeric(ptr, len) — a PHP 8 numeric string:
#   type 0 (not numeric), V_INT (value = int) or V_FLOAT (value = bits);
#   info as _num_scan (Float.<arch>.s), trailing data never allowed
FN _val_is_numeric
    xor edx, edx
    jmp _num_scan

# ============================================================================
#  Conversions
# ============================================================================

# int _val_to_int(t, a, b) — the (int) cast
FN _val_to_int
    cmp rdi, V_INT
    je 1f
    cmp rdi, V_FLOAT
    je 6f
    cmp rdi, V_BOOL
    je 1f
    cmp rdi, V_STR
    je 2f
    cmp rdi, V_HTML
    je 2f
    cmp rdi, V_ARRAY
    je 3f
    cmp rdi, V_NULL
    je 4f
    cmp rdi, V_UNDEF
    je 4f
    mov eax, 1                          # objects
    ret
1:  mov rax, rsi
    ret
2:  sub rsp, 8                          # leading-numeric prefix, 0 if none
    mov rdi, rsi
    mov rsi, rdx
    mov edx, 1
    call _num_scan
    cmp rax, V_FLOAT
    jne 7f
    mov rdi, rdx
    call _flt_to_int_cap                # saturating, like strtol
    add rsp, 8
    ret
7:  xor ecx, ecx
    test rax, rax
    cmovz rdx, rcx
    mov rax, rdx
    add rsp, 8
    ret
6:  mov rdi, rsi
    jmp _flt_to_int
3:  test byte ptr [rsi + ARR_FLAGS], ARRF_OBJECT
    jnz 5f
    xor eax, eax
    cmp qword ptr [rsi + ARR_COUNT], 0
    setne al
    ret
4:  xor eax, eax
    ret
5:  mov eax, 1
    ret

# bool _val_truthy(t, a, b)
FN _val_truthy
    cmp rdi, V_BOOL
    je 1f
    cmp rdi, V_FLOAT                    # 0.0 and -0.0 are false, NAN is true
    jne 0f
    xor eax, eax
    mov rcx, rsi
    add rcx, rcx
    setnz al
    ret
0:
    cmp rdi, V_INT
    je 1f
    cmp rdi, V_STR
    je 3f
    cmp rdi, V_ARRAY
    je 4f
    cmp rdi, V_TABLE
    je 5f
    cmp rdi, V_NULL
    je 8f
    cmp rdi, V_UNDEF
    je 8f
9:  mov eax, 1                          # HtmlString, rows, builtin objects
    ret
1:  xor eax, eax
    test rsi, rsi
    setne al
    ret
3:  test rdx, rdx
    jz 8f
    cmp rdx, 1
    jne 9b
    xor eax, eax
    cmp byte ptr [rsi], 48
    setne al
    ret
4:  test byte ptr [rsi + ARR_FLAGS], ARRF_OBJECT
    jnz 9b                              # stdClass
    xor eax, eax
    cmp qword ptr [rsi + ARR_COUNT], 0
    setne al
    ret
5:  xor eax, eax
    cmp qword ptr [rsi + COLL_COUNT], 0
    setne al
    ret
8:  xor eax, eax
    ret

# (ptr, len) _val_to_str(t, a, b)
FN _val_to_str
    cmp rdi, V_STR
    je 1f
    cmp rdi, V_HTML
    je 1f
    cmp rdi, V_INT
    je 2f
    cmp rdi, V_BOOL
    je 3f
    cmp rdi, V_ARRAY
    je 4f
    cmp rdi, V_FLOAT
    je 6f
    cmp rdi, V_OBJECT
    jne 9f
    jmp _obj_to_str
6:  mov rdi, rsi                        # precision 14
    jmp _flt_to_str
9:  lea rax, [rip + l_v_empty]          # null, false, tables, rows
    xor edx, edx
    ret
1:  mov rax, rsi
    ret
2:  mov rdi, rsi
    jmp val_int_str
3:  test rsi, rsi
    jz 9b
    lea rax, [rip + l_v_one]
    mov edx, 1
    ret
4:  test byte ptr [rsi + ARR_FLAGS], ARRF_OBJECT
    jnz 5f
    lea rax, [rip + l_v_array]
    mov edx, 5
    ret
5:  lea rdi, [rip + l_v_e_obj2s]
    call _val_set_error
    jmp 9b

# bits _val_to_float(t, a, b) — the (float) cast, zval_get_double: strings
#   take their leading number (zend_strtod), 0 when there is none
FN _val_to_float
    cmp rdi, V_FLOAT
    je 1f
    cmp rdi, V_STR
    je 2f
    cmp rdi, V_HTML
    je 2f
    cmp rdi, V_ARRAY
    jne 3f
    test byte ptr [rsi + ARR_FLAGS], ARRF_OBJECT   # stdClass -> 1
    jnz 4f
    xor eax, eax                        # arrays -> count != 0
    cmp qword ptr [rsi + ARR_COUNT], 0
    setne al
    mov rsi, rax
    jmp 5f
3:  cmp rdi, V_INT
    je 5f
    cmp rdi, V_BOOL
    je 5f
    lea rax, [rdi - V_TABLE]            # tables, rows, objects -> 1
    cmp rax, V_OBJECT - V_TABLE
    jbe 4f
    xor eax, eax                        # null, undef
    ret
4:  mov esi, 1
5:  cvtsi2sd xmm0, rsi
    movq rax, xmm0
    ret
1:  mov rax, rsi
    ret
2:  mov rdi, rsi
    mov rsi, rdx
    jmp _flt_strtod

# int _val_count(t, a, b)
FN _val_count
    cmp rdi, V_ARRAY
    jne 1f
    test byte ptr [rsi + ARR_FLAGS], ARRF_OBJECT
    jnz 4f                              # stdClass is not Countable
    mov rax, qword ptr [rsi + ARR_COUNT]
    ret
1:  cmp rdi, V_TABLE
    jne 2f
    mov rax, qword ptr [rsi + COLL_COUNT]
    ret
2:  cmp rdi, V_STR
    je 3f
    cmp rdi, V_HTML
    jne 4f
3:  mov rax, rdx
    ret
4:  lea rdi, [rip + l_v_e_count]
    call _val_set_error
    xor eax, eax
    ret

# ============================================================================
#  Comparison
# ============================================================================

# -1/0/1 val_strcmp(p1, l1, p2, l2) — leaf; byte order, then length
val_strcmp:
    mov r8, rsi
    cmp rcx, r8
    cmovb r8, rcx
    xor r9d, r9d
1:  cmp r9, r8
    jae 2f
    movzx eax, byte ptr [rdi + r9]
    movzx r10d, byte ptr [rdx + r9]
    inc r9
    cmp eax, r10d
    je 1b
    jmp 3f
2:  cmp rsi, rcx
3:  mov eax, 0
    seta al
    mov r10, -1
    cmovb rax, r10
    ret

# -1/0/1 _val_compare(t1,a1,b1, t2,a2,b2) — PHP 8 <=>
#   Uncomparable pairs (different array keys, distinct objects) give 1.
#   rbx t1, r12 a1, r13 b1, r14 t2, r15 a2, [rsp] b2,
#   [rsp+8] entry cursor, [rsp+16] remaining / saved int,
#   [rsp+32..56] numeric strings: type 1, value 1, overflow 1, type 2
FN _val_compare
    ENTER 64
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    mov qword ptr [rsp], r9
    cmp rbx, V_UNDEF                    # undef -> null, HtmlString -> string
    jne 101f
    xor ebx, ebx
101: cmp rbx, V_HTML
    jne 102f
    mov ebx, V_STR
102: cmp r14, V_UNDEF
    jne 103f
    xor r14d, r14d
103: cmp r14, V_HTML
    jne 104f
    mov r14d, V_STR
104: test rbx, rbx
    jz 10f
    test r14, r14
    jz 20f
    cmp rbx, V_BOOL
    je 30f
    cmp r14, V_BOOL
    je 30f
    cmp rbx, V_FLOAT
    je 120f
    cmp r14, V_FLOAT
    je 120f
    cmp rbx, V_INT
    jne 1f
    cmp r14, V_INT
    je 40f
    cmp r14, V_STR
    je 50f
    jmp 90f
1:  cmp rbx, V_STR
    jne 2f
    cmp r14, V_INT
    je 60f
    cmp r14, V_STR
    je 70f
    jmp 90f
2:  cmp rbx, V_ARRAY
    jne 90f
    cmp r14, V_ARRAY
    je 80f
    jmp 90f

# null <=> x: strings compare against "", everything else as bool
10: cmp r14, V_STR
    jne 11f
    xor eax, eax
    cmp qword ptr [rsp], 0
    je 99f
    mov rax, -1
    jmp 99f
11: mov rdi, r14
    mov rsi, r15
    mov rdx, qword ptr [rsp]
    call _val_truthy
    neg rax
    jmp 99f
# x <=> null
20: cmp rbx, V_STR
    jne 21f
    xor eax, eax
    test r13, r13
    setne al
    jmp 99f
21: mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call _val_truthy
    jmp 99f
# bool <=> x
30: mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call _val_truthy
    mov qword ptr [rsp + 16], rax
    mov rdi, r14
    mov rsi, r15
    mov rdx, qword ptr [rsp]
    call _val_truthy
    mov rcx, qword ptr [rsp + 16]
    sub rcx, rax
    mov rax, rcx
    jmp 99f
# int <=> int
40: xor eax, eax
    cmp r12, r15
    je 99f
    mov eax, 1
    mov rcx, -1
    cmovl rax, rcx
    jmp 99f
# int <=> string: numeric strings compare as numbers, else as strings
50: mov rdi, r15
    mov rsi, qword ptr [rsp]
    call _val_is_numeric
    test rax, rax
    jz 51f
    cmp rax, V_FLOAT
    je 52f
    mov r15, rdx
    jmp 40b
52: cvtsi2sd xmm0, r12
    movq xmm1, rdx
    jmp 110f
51: mov rdi, r12
    call val_int_str
    mov rdi, rax
    mov rsi, rdx
    mov rdx, r15
    mov rcx, qword ptr [rsp]
    call val_strcmp
    jmp 99f
# string <=> int
60: mov rdi, r12
    mov rsi, r13
    call _val_is_numeric
    test rax, rax
    jz 61f
    cmp rax, V_FLOAT
    je 62f
    mov r12, rdx
    jmp 40b
62: movq xmm0, rdx
    cvtsi2sd xmm1, r15
    jmp 110f
61: mov rdi, r15
    call val_int_str
    mov rcx, rdx
    mov rdx, rax
    mov rdi, r12
    mov rsi, r13
    call val_strcmp
    jmp 99f
# string <=> string
70: mov rdi, r12
    mov rsi, r13
    call _val_is_numeric
    test rax, rax
    jz 71f
    mov qword ptr [rsp + 32], rax       # type, value, overflow (-1/0/1)
    mov qword ptr [rsp + 40], rdx
    mov r8, rcx
    shr r8, 1
    and r8d, 1
    shr rcx, 2
    and ecx, 1
    sub r8, rcx
    mov qword ptr [rsp + 48], r8
    mov rdi, r15
    mov rsi, qword ptr [rsp]
    call _val_is_numeric
    test rax, rax
    jz 71f
    mov qword ptr [rsp + 56], rax
    mov r8, rcx
    shr r8, 1
    and r8d, 1
    shr rcx, 2
    and ecx, 1
    sub r8, rcx                         # overflow 2
    mov r9, qword ptr [rsp + 48]
    test r9, r9                         # both overflowed the same way, and
    jz 72f                              # equal as doubles: compare the digits
    cmp r9, r8
    jne 72f
    movq xmm0, qword ptr [rsp + 40]
    movq xmm1, rdx
    subsd xmm0, xmm1
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jp 72f
    je 71f
72: cmp qword ptr [rsp + 32], V_FLOAT
    je 73f
    cmp qword ptr [rsp + 56], V_FLOAT
    je 74f
    mov r12, qword ptr [rsp + 40]       # two ints
    mov r15, rdx
    jmp 40b
74: test r8, r8                         # int <=> float
    jz 75f
    mov rax, r8
    neg rax
    jmp 99f
75: cvtsi2sd xmm0, qword ptr [rsp + 40]
    movq xmm1, rdx
    jmp 78f
73: movq xmm0, qword ptr [rsp + 40]
    cmp qword ptr [rsp + 56], V_FLOAT
    je 76f
    mov rax, qword ptr [rsp + 48]       # float <=> int
    test rax, rax
    jnz 99f
    cvtsi2sd xmm1, rdx
    jmp 78f
76: movq xmm1, rdx                      # float <=> float
    ucomisd xmm0, xmm1
    jp 78f
    jne 78f
    mov rax, qword ptr [rsp + 40]       # the same infinity: compare the digits
    btr rax, 63
    mov rcx, 0x7ff0000000000000
    cmp rax, rcx
    je 71f
78: subsd xmm0, xmm1                    # ZEND_NORMALIZE_BOOL(d1 - d2)
    xorpd xmm1, xmm1
    xor eax, eax
    ucomisd xmm0, xmm1
    jp 99f                              # NAN -> 0
    seta al
    mov rcx, -1
    cmovb rax, rcx
    jmp 99f
71: mov rdi, r12
    mov rsi, r13
    mov rdx, r15
    mov rcx, qword ptr [rsp]
    call val_strcmp
    jmp 99f
# float <=> int / float / string (and the reverse): as doubles, NAN gives 1
120: cmp rbx, V_FLOAT
    jne 125f
    movq xmm0, r12
    cmp r14, V_FLOAT
    jne 121f
    movq xmm1, r15
    jmp 110f
121: cmp r14, V_INT
    jne 122f
    cvtsi2sd xmm1, r15
    jmp 110f
122: cmp r14, V_STR
    jne 90f
    ucomisd xmm0, xmm0
    jp 111f
    mov rdi, r15
    mov rsi, qword ptr [rsp]
    call _val_is_numeric
    test rax, rax
    jz 124f
    movq xmm1, rdx
    cmp rax, V_FLOAT
    je 123f
    cvtsi2sd xmm1, rdx
123: movq xmm0, r12
    jmp 110f
124: mov rdi, r12                       # non-numeric: as strings
    call _flt_to_str
    mov rdi, rax
    mov rsi, rdx
    mov rdx, r15
    mov rcx, qword ptr [rsp]
    call val_strcmp
    jmp 99f
125: movq xmm1, r15                     # x <=> float
    cmp rbx, V_INT
    jne 126f
    cvtsi2sd xmm0, r12
    jmp 110f
126: cmp rbx, V_STR
    jne 90f
    ucomisd xmm1, xmm1
    jp 111f
    mov rdi, r12
    mov rsi, r13
    call _val_is_numeric
    test rax, rax
    jz 128f
    movq xmm0, rdx
    cmp rax, V_FLOAT
    je 127f
    cvtsi2sd xmm0, rdx
127: movq xmm1, r15
    jmp 110f
128: mov rdi, r15
    call _flt_to_str
    mov rcx, rdx
    mov rdx, rax
    mov rdi, r12
    mov rsi, r13
    call val_strcmp
    jmp 99f
110: ucomisd xmm0, xmm1                 # ZEND_THREEWAY_COMPARE
    mov eax, 1
    jp 99f                              # unordered -> 1
    mov rcx, -1
    cmovb rax, rcx
    mov ecx, 0
    cmove rax, rcx
    jmp 99f
111: mov eax, 1
    jmp 99f
# array <=> array: count first, then op1's keys looked up in op2
80: cmp r12, r15
    je 89f
    mov rax, qword ptr [r12 + ARR_FLAGS]
    mov rcx, qword ptr [r15 + ARR_FLAGS]
    and eax, ARRF_OBJECT
    and ecx, ARRF_OBJECT
    cmp rax, rcx
    je 83f
    test rax, rax                       # array vs stdClass: the object is greater
    mov eax, 1
    jnz 99f
    mov rax, -1
    jmp 99f
83: mov rax, qword ptr [r12 + ARR_COUNT]
    cmp rax, qword ptr [r15 + ARR_COUNT]
    je 81f
    mov eax, 1
    mov rcx, -1
    cmovl rax, rcx
    jmp 99f
81: mov qword ptr [rsp + 16], rax
    mov rax, qword ptr [r12 + ARR_ENTRIES]
    mov qword ptr [rsp + 8], rax
82: cmp qword ptr [rsp + 16], 0
    je 89f
    mov r10, qword ptr [rsp + 8]
    mov rdi, r15
    mov rsi, qword ptr [r10]
    mov rdx, qword ptr [r10 + 8]
    mov rcx, qword ptr [r10 + 16]
    call val_arr_lookup
    test rax, rax
    jz 88f
    mov r10, qword ptr [rsp + 8]
    mov rcx, qword ptr [rax]
    mov r8, qword ptr [rax + 8]
    mov r9, qword ptr [rax + 16]
    mov rdi, qword ptr [r10 + ENT_VAL]
    mov rsi, qword ptr [r10 + ENT_VAL + 8]
    mov rdx, qword ptr [r10 + ENT_VAL + 16]
    call _val_compare
    test rax, rax
    jnz 99f
    add qword ptr [rsp + 8], ENT_SIZE
    dec qword ptr [rsp + 16]
    jmp 82b
88: mov eax, 1
    jmp 99f
89: xor eax, eax
    jmp 99f
# everything else. An object compared with an int is converted to 1.
90: cmp r14, V_FLOAT                    # an object compared with a float is 1.0
    jne 94f
    mov rdi, rbx
    mov rsi, r12
    call val_is_obj
    test rax, rax
    jz 93f
    mov rax, 0x3ff0000000000000
    movq xmm0, rax
    movq xmm1, r15
    jmp 110b
94: cmp rbx, V_FLOAT
    jne 95f
    mov rdi, r14
    mov rsi, r15
    call val_is_obj
    test rax, rax
    jz 93f
    movq xmm0, r12
    mov rax, 0x3ff0000000000000
    movq xmm1, rax
    jmp 110b
95: cmp r14, V_INT
    jne 92f
    mov rdi, rbx
    mov rsi, r12
    call val_is_obj
    test rax, rax
    jz 93f
    mov r12d, 1
    jmp 40b
92: cmp rbx, V_INT
    jne 93f
    mov rdi, r14
    mov rsi, r15
    call val_is_obj
    test rax, rax
    jz 93f
    mov r15d, 1
    jmp 40b
# identical values are equal; arrays beat scalars; the rest is uncomparable
93: cmp rbx, r14
    jne 91f
    cmp r12, r15
    jne 88b
    cmp r13, qword ptr [rsp]
    jne 88b
    jmp 89b
91: cmp r14, V_ARRAY
    jne 88b
    mov rax, -1
99: LEAVE

# bool val_is_obj(t, a) — leaf; stdClass, tables, rows, builtin objects
val_is_obj:
    lea rax, [rdi - V_TABLE]
    cmp rax, V_OBJECT - V_TABLE
    jbe 1f
    cmp rdi, V_ARRAY
    jne 2f
    mov rax, qword ptr [rsi + ARR_FLAGS]
    and eax, ARRF_OBJECT
    ret
1:  mov eax, 1
    ret
2:  xor eax, eax
    ret

# bool _val_loose_eq(t1,a1,b1, t2,a2,b2) — PHP 8 ==
FN _val_loose_eq
    sub rsp, 8
    call _val_compare
    add rsp, 8
    test rax, rax
    sete al
    movzx eax, al
    ret

# bool _val_strict_eq(t1,a1,b1, t2,a2,b2) — ===
#   rbx t1, r12 a1, r13 b1, r14 t2, r15 a2, [rsp+24] b2,
#   [rsp] remaining, [rsp+8] / [rsp+16] entry cursors
FN _val_strict_eq
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    mov qword ptr [rsp + 24], r9
    cmp rbx, V_UNDEF
    jne 101f
    xor ebx, ebx
101: cmp r14, V_UNDEF
    jne 102f
    xor r14d, r14d
102: cmp rbx, r14
    jne 8f
    test rbx, rbx
    jz 9f
    cmp rbx, V_FLOAT                    # NAN !== NAN, 0.0 === -0.0
    jne 2f
    movq xmm0, r12
    movq xmm1, r15
    ucomisd xmm0, xmm1
    jp 8f
    jne 8f
    jmp 9f
2:  cmp rbx, V_STR
    je 3f
    cmp rbx, V_ARRAY
    je 4f
    cmp r12, r15
    jne 8f
    cmp rbx, V_BOOL
    je 9f
    cmp rbx, V_INT
    je 9f
    cmp rbx, V_TABLE
    je 9f
    cmp r13, qword ptr [rsp + 24]       # HtmlString, row, object: same instance
    jne 8f
    jmp 9f
3:  cmp r13, qword ptr [rsp + 24]
    jne 8f
    mov rdi, r12
    mov rsi, r15
    mov rdx, r13
    call _mem_eq
    jmp 99f
4:  cmp r12, r15
    je 9f
    mov rax, qword ptr [r12 + ARR_FLAGS]
    or rax, qword ptr [r15 + ARR_FLAGS]
    test eax, ARRF_OBJECT
    jnz 8f                              # distinct stdClass instances
    mov rax, qword ptr [r12 + ARR_COUNT]
    cmp rax, qword ptr [r15 + ARR_COUNT]
    jne 8f
    mov qword ptr [rsp], rax
    mov rax, qword ptr [r12 + ARR_ENTRIES]
    mov qword ptr [rsp + 8], rax
    mov rax, qword ptr [r15 + ARR_ENTRIES]
    mov qword ptr [rsp + 16], rax
5:  cmp qword ptr [rsp], 0
    je 9f
    mov r10, qword ptr [rsp + 8]        # keys, in order
    mov r11, qword ptr [rsp + 16]
    mov rdi, qword ptr [r10]
    mov rsi, qword ptr [r10 + 8]
    mov rdx, qword ptr [r10 + 16]
    mov rcx, qword ptr [r11]
    mov r8, qword ptr [r11 + 8]
    mov r9, qword ptr [r11 + 16]
    call _val_strict_eq
    test rax, rax
    jz 8f
    mov r10, qword ptr [rsp + 8]
    mov r11, qword ptr [rsp + 16]
    mov rdi, qword ptr [r10 + ENT_VAL]
    mov rsi, qword ptr [r10 + ENT_VAL + 8]
    mov rdx, qword ptr [r10 + ENT_VAL + 16]
    mov rcx, qword ptr [r11 + ENT_VAL]
    mov r8, qword ptr [r11 + ENT_VAL + 8]
    mov r9, qword ptr [r11 + ENT_VAL + 16]
    call _val_strict_eq
    test rax, rax
    jz 8f
    add qword ptr [rsp + 8], ENT_SIZE
    add qword ptr [rsp + 16], ENT_SIZE
    dec qword ptr [rsp]
    jmp 5b
8:  xor eax, eax
    jmp 99f
9:  mov eax, 1
99: LEAVE

# ============================================================================
#  Arithmetic
# ============================================================================

# val_num(t, a, b) -> rax = type, rdx = value, rcx = ok — an arithmetic
#   operand as PHP 8 converts it: V_INT or V_FLOAT; leading-numeric strings
#   ("12abc") count (PHP warns), other strings, arrays and objects do not
val_num:
    cmp rdi, V_INT
    je 1f
    cmp rdi, V_FLOAT
    je 4f
    cmp rdi, V_BOOL
    je 1f
    cmp rdi, V_NULL
    je 2f
    cmp rdi, V_UNDEF
    je 2f
    cmp rdi, V_STR
    je 3f
    cmp rdi, V_HTML
    je 3f
    xor ecx, ecx
    ret
1:  mov eax, V_INT
    mov rdx, rsi
    mov ecx, 1
    ret
2:  mov eax, V_INT
    xor edx, edx
    mov ecx, 1
    ret
4:  mov eax, V_FLOAT
    mov rdx, rsi
    mov ecx, 1
    ret
3:  sub rsp, 8
    mov rdi, rsi
    mov rsi, rdx
    mov edx, 1
    call _num_scan
    xor ecx, ecx
    test rax, rax
    setnz cl
    add rsp, 8
    ret

# val_mod_int(t, a, b) -> rax = int, rdx = ok — a % operand: floats wrap
#   like (int), numeric strings holding a float saturate
val_mod_int:
    cmp rdi, V_FLOAT
    je 1f
    cmp rdi, V_STR
    je 2f
    cmp rdi, V_HTML
    je 2f
    sub rsp, 8
    call val_num
    mov rax, rdx
    mov rdx, rcx
    add rsp, 8
    ret
1:  sub rsp, 8
    mov rdi, rsi
    call _flt_to_int
    mov edx, 1
    add rsp, 8
    ret
2:  sub rsp, 8
    mov rdi, rsi
    mov rsi, rdx
    mov edx, 1
    call _num_scan
    test rax, rax
    jz 3f
    cmp rax, V_FLOAT
    jne 4f
    mov rdi, rdx
    call _flt_to_int_cap
    mov rdx, rax
4:  mov rax, rdx
    mov edx, 1
    add rsp, 8
    ret
3:  xor edx, edx
    add rsp, 8
    ret

FN _val_add
    xor eax, eax
    jmp val_arith
FN _val_sub
    mov eax, 1
    jmp val_arith
FN _val_mul
    mov eax, 2
    jmp val_arith
FN _val_div
    mov eax, 3
    jmp val_arith
FN _val_mod
    mov eax, 4
    jmp val_arith
FN _val_pow
    mov eax, 5
    jmp val_arith

# (t,a,b) val_arith(t1,a1,b1, t2,a2,b2; rax = op) — PHP 8 arithmetic: int op
#   int stays an int unless it overflows (then the double operation), / gives
#   an int only when exact, % works on ints, anything with a float is a float
#   rbx t1, r12 a1, r13 b1, r14 t2, r15 a2, [rsp] b2, [rsp+8] op, [rsp+16] n1
val_arith:
    ENTER 32
    mov qword ptr [rsp + 8], rax
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    mov qword ptr [rsp], r9
    test rax, rax
    jnz 1f
    cmp rbx, V_ARRAY
    jne 1f
    cmp r14, V_ARRAY
    jne 1f
    mov rax, qword ptr [r12 + ARR_FLAGS]
    or rax, qword ptr [r15 + ARR_FLAGS]
    test eax, ARRF_OBJECT
    jnz 80f
    jmp 70f
1:  cmp qword ptr [rsp + 8], 4
    je 40f
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call val_num
    test rcx, rcx
    jz 80f
    mov rbx, rax                        # rbx/r12 = n1 (type, value)
    mov r12, rdx
    mov rdi, r14
    mov rsi, r15
    mov rdx, qword ptr [rsp]
    call val_num
    test rcx, rcx
    jz 80f
    mov r14, rax                        # r14/r15 = n2
    mov r15, rdx
    mov r8, qword ptr [rsp + 8]
    cmp r8, 5
    je 15f
    cmp rbx, V_INT
    jne 60f
    cmp r14, V_INT
    jne 60f
    mov rax, r12
    mov rcx, r15
    cmp r8, 1
    jb 10f
    je 11f
    cmp r8, 3
    jb 12f
    jmp 13f
10: add rax, rcx
    jo 60f
    jmp 90f
11: sub rax, rcx
    jo 60f
    jmp 90f
12: imul rax, rcx
    jo 60f
    jmp 90f
13: test rcx, rcx
    jz 83f
    cmp rcx, -1
    jne 16f
    neg rax                             # INT64_MIN / -1 is a float
    jo 60f
    jmp 90f
16: cqo
    idiv rcx
    test rdx, rdx
    jnz 60f                             # inexact: a float
    jmp 90f
# %: both operands as ints
40: mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call val_mod_int
    test rdx, rdx
    jz 80f
    mov r12, rax
    mov rdi, r14
    mov rsi, r15
    mov rdx, qword ptr [rsp]
    call val_mod_int
    test rdx, rdx
    jz 80f
    mov rcx, rax
    test rcx, rcx
    jz 84f
    cmp rcx, -1                         # x % -1 == 0 (idiv would trap on INT64_MIN)
    je 41f
    mov rax, r12
    cqo
    idiv rcx
    mov rax, rdx                        # sign follows the dividend
    jmp 90f
41: xor eax, eax
    jmp 90f
# **: int ** int (exponent >= 0) by squaring while it fits, like PHP
#   r13 = l1, r12 = l2, r15 = i
15: cmp rbx, V_INT
    jne 50f
    cmp r14, V_INT
    jne 50f
    test r15, r15
    js 50f
    mov eax, 1
    jz 90f
    xor eax, eax
    test r12, r12
    jz 90f
    mov r13d, 1
17: test r15, r15
    jz 19f
    test r15, 1
    jz 18f
    dec r15
    mov rax, r13
    imul rax, r12
    jo 20f
    mov r13, rax
    jmp 17b
18: shr r15, 1
    mov rax, r12
    imul rax, r12
    jo 21f
    mov r12, rax
    jmp 17b
19: mov rax, r13
    jmp 90f
20: cvtsi2sd xmm0, r13                  # overflow: l1 * l2 * pow(l2, i)
    cvtsi2sd xmm1, r12
    mulsd xmm0, xmm1
    movq r13, xmm0
    cvtsi2sd xmm0, r12
    movq rdi, xmm0
    cvtsi2sd xmm1, r15
    movq rsi, xmm1
    call _flt_pow
    movq xmm0, r13
    movq xmm1, rax
    mulsd xmm0, xmm1
    jmp 69f
21: cvtsi2sd xmm0, r12                  # overflow: l1 * pow(l2 * l2, i)
    mulsd xmm0, xmm0
    movq rdi, xmm0
    cvtsi2sd xmm1, r15
    movq rsi, xmm1
    call _flt_pow
    cvtsi2sd xmm0, r13
    movq xmm1, rax
    mulsd xmm0, xmm1
    jmp 69f
50: cmp rbx, V_INT                      # pow(double, double)
    jne 51f
    cvtsi2sd xmm0, r12
    movq r12, xmm0
51: cmp r14, V_INT
    jne 52f
    cvtsi2sd xmm0, r15
    movq r15, xmm0
52: mov rdi, r12
    mov rsi, r15
    call _flt_pow
    movq xmm0, rax
    jmp 69f
# + - * / on doubles
60: movq xmm0, r12
    cmp rbx, V_INT
    jne 61f
    cvtsi2sd xmm0, r12
61: movq xmm1, r15
    cmp r14, V_INT
    jne 62f
    cvtsi2sd xmm1, r15
62: mov r8, qword ptr [rsp + 8]
    cmp r8, 1
    jb 63f
    je 64f
    cmp r8, 3
    jb 65f
    xorpd xmm2, xmm2
    ucomisd xmm1, xmm2
    jp 66f
    je 83f
66: divsd xmm0, xmm1
    jmp 69f
63: addsd xmm0, xmm1
    jmp 69f
64: subsd xmm0, xmm1
    jmp 69f
65: mulsd xmm0, xmm1
69: mov eax, V_FLOAT
    movq rdx, xmm0
    xor ecx, ecx
    jmp 99f
# array + array: union, the left operand's keys win
#   r13 = entry cursor of op2, r14 = remaining, [rsp+16] = result
70: mov rdi, r12
    call _arr_clone
    mov qword ptr [rsp + 16], rax
    mov r13, qword ptr [r15 + ARR_ENTRIES]
    mov r14, qword ptr [r15 + ARR_COUNT]
71: test r14, r14
    jz 79f
    mov rdi, qword ptr [rsp + 16]
    mov rsi, qword ptr [r13]
    mov rdx, qword ptr [r13 + 8]
    mov rcx, qword ptr [r13 + 16]
    call val_arr_lookup
    test rax, rax
    jnz 72f
    mov rdi, qword ptr [rsp + 16]
    mov rsi, qword ptr [r13]
    mov rdx, qword ptr [r13 + 8]
    mov rcx, qword ptr [r13 + 16]
    call val_arr_append
    mov r8, qword ptr [r13 + ENT_VAL]
    mov r9, qword ptr [r13 + ENT_VAL + 8]
    mov r10, qword ptr [r13 + ENT_VAL + 16]
    mov qword ptr [rax], r8
    mov qword ptr [rax + 8], r9
    mov qword ptr [rax + 16], r10
    cmp r8, V_ARRAY                     # the value is now shared: copy-on-write
    jne 72f
    mov qword ptr [r9 + ARR_OWNER], 0
72: add r13, ENT_SIZE
    dec r14
    jmp 71b
79: mov eax, V_ARRAY
    mov rdx, qword ptr [rsp + 16]
    xor ecx, ecx
    jmp 99f
80: lea rdi, [rip + l_v_e_unsup]
    jmp 89f
83: lea rdi, [rip + l_v_e_div0]
    jmp 89f
84: lea rdi, [rip + l_v_e_mod0]
89: call _val_set_error
    xor eax, eax
90: mov rdx, rax
    mov eax, V_INT
    xor ecx, ecx
99: LEAVE

# (V_STR, ptr, len) _val_concat(t1,a1,b1, t2,a2,b2)
#   rbx/r12 = left string, r13/r14 = right string, r15 = buffer
FN _val_concat
    ENTER 16
    mov r14, rcx
    mov r15, r8
    mov qword ptr [rsp], r9
    call _val_to_str
    mov rbx, rax
    mov r12, rdx
    mov rdi, r14
    mov rsi, r15
    mov rdx, qword ptr [rsp]
    call _val_to_str
    mov r13, rax
    mov r14, rdx
    test r14, r14
    jnz 1f
    mov rdx, rbx
    mov rcx, r12
    jmp 9f
1:  test r12, r12
    jnz 2f
    mov rdx, r13
    mov rcx, r14
    jmp 9f
2:  lea rdi, [r12 + r14 + 1]
    call val_alloc
    mov r15, rax
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r12
    call _mem_copy
    mov rdi, rax
    mov rsi, r13
    mov rdx, r14
    call _mem_copy
    mov byte ptr [rax], 0
    mov rdx, r15
    lea rcx, [r12 + r14]
9:  mov eax, V_STR
    LEAVE

# ============================================================================
#  Access
# ============================================================================

# val_key_int(t, a, b) -> rax = n, rdx = ok — an integer offset (strings must
#   be numeric)
val_key_int:
    cmp rdi, V_INT
    je 1f
    cmp rdi, V_FLOAT
    je 3f
    cmp rdi, V_BOOL
    je 1f
    cmp rdi, V_STR
    je 2f
    cmp rdi, V_HTML
    je 2f
    xor eax, eax
    xor edx, edx
    ret
1:  mov rax, rsi
    mov edx, 1
    ret
2:  sub rsp, 8
    mov rdi, rsi
    mov rsi, rdx
    call _val_is_numeric
    xor ecx, ecx
    cmp rax, V_INT                      # integer strings only
    sete cl
    mov rax, rdx
    mov rdx, rcx
    add rsp, 8
    ret
3:  sub rsp, 8
    mov rdi, rsi
    call _flt_to_int
    mov edx, 1
    add rsp, 8
    ret

# (t,a,b) val_row_col(coll, row, name_ptr, name_len) — a column as V_STR
#   rbx fields, r12 row, r13/r14 name, r15 nfields, [rsp] index
val_row_col:
    ENTER 16
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, qword ptr [rdi + COLL_NFIELDS]
    mov rbx, qword ptr [rdi + COLL_FIELDS]
    mov qword ptr [rsp], 0
1:  mov rax, qword ptr [rsp]
    cmp rax, r15
    jae 8f
    mov rdi, r13
    mov rsi, r14
    mov rdx, qword ptr [rbx + rax*8]
    call _slice_eq_cstr
    test rax, rax
    jnz 2f
    inc qword ptr [rsp]
    jmp 1b
2:  mov rax, qword ptr [rsp]
    mov rbx, qword ptr [r12 + rax*8]
    mov rdi, rbx
    call _str_len
    mov rcx, rax
    mov rdx, rbx
    mov eax, V_STR
    jmp 99f
8:  mov rax, V_UNDEF
    xor edx, edx
    xor ecx, ecx
99: LEAVE

# (t,a,b) _val_index(t,a,b, kt,ka,kb) — $x[k]
#   rbx t, r12 a, r13 b, r14 kt, r15 ka, [rsp] kb
FN _val_index
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    mov qword ptr [rsp], r9
    cmp rbx, V_ARRAY
    je 10f
    cmp rbx, V_STR
    je 20f
    cmp rbx, V_HTML
    je 20f
    cmp rbx, V_TABLE
    je 30f
    cmp rbx, V_ROW
    je 40f
    cmp rbx, V_OBJECT                   # $attributes['key'] (ArrayAccess)
    jne 98f
    cmp r12, OBJ_ATTRS
    jne 98f
    mov r12, r13
    jmp 11f
10: test byte ptr [r12 + ARR_FLAGS], ARRF_OBJECT
    jz 11f
    lea rdi, [rip + l_v_e_objarr]
    call _val_set_error
    jmp 98f
11: mov rdi, r12
    mov rsi, r14
    mov rdx, r15
    mov rcx, qword ptr [rsp]
    call _arr_find
    test rax, rax
    jz 98f
    mov rdx, qword ptr [rax + SLOT_A]
    mov rcx, qword ptr [rax + SLOT_B]
    mov rax, qword ptr [rax + SLOT_T]
    jmp 99f
# string offset: one byte; negative offsets count from the end
20: mov rdi, r14
    mov rsi, r15
    mov rdx, qword ptr [rsp]
    call val_key_int
    test rdx, rdx
    jnz 21f
    lea rdi, [rip + l_v_e_stroff]
    call _val_set_error
    jmp 98f
21: test rax, rax
    jns 22f
    add rax, r13
    js 98f
22: cmp rax, r13
    jae 98f
    lea rdx, [r12 + rax]
    mov ecx, 1
    mov eax, V_STR
    jmp 99f
# table[i] -> row
30: mov rdi, r14
    mov rsi, r15
    mov rdx, qword ptr [rsp]
    call val_key_int
    test rdx, rdx
    jz 98f
    cmp rax, qword ptr [r12 + COLL_COUNT]
    jae 98f
    imul rax, qword ptr [r12 + COLL_NFIELDS]
    mov rcx, qword ptr [r12 + COLL_ROWS]
    lea rcx, [rcx + rax*8]
    mov rdx, r12
    mov eax, V_ROW
    jmp 99f
# row['column']
40: cmp r14, V_STR
    je 41f
    cmp r14, V_HTML
    jne 98f
41: mov rdi, r12
    mov rsi, r13
    mov rdx, r15
    mov rcx, qword ptr [rsp]
    call val_row_col
    jmp 99f
98: mov rax, V_UNDEF
    xor edx, edx
    xor ecx, ecx
99: LEAVE

# (t,a,b) _val_prop(t,a,b, name_ptr, name_len) — $x->name
FN _val_prop
    cmp rdi, V_OBJECT
    jne 1f
    jmp _obj_prop
1:  cmp rdi, V_ROW
    jne 2f
    mov rdi, rsi
    mov rsi, rdx
    mov rdx, rcx
    mov rcx, r8
    jmp val_row_col
2:  cmp rdi, V_ARRAY
    jne 9f
    sub rsp, 8
    mov rdi, rsi
    mov esi, V_STR
    mov rdx, rcx
    mov rcx, r8
    call _arr_find
    add rsp, 8
    test rax, rax
    jz 9f
    mov rdx, qword ptr [rax + SLOT_A]
    mov rcx, qword ptr [rax + SLOT_B]
    mov rax, qword ptr [rax + SLOT_T]
    ret
9:  mov rax, V_UNDEF
    xor edx, edx
    xor ecx, ecx
    ret

# ============================================================================
#  Arrays
# ============================================================================

# ARR* _arr_new(cap)
FN _arr_new
    push rbx
    mov rbx, rdi
    cmp rbx, 4
    jae 1f
    mov ebx, 4
1:  imul rdi, rbx, ENT_SIZE
    add rdi, ARR_HDR_SIZE
    call val_alloc
    lea rcx, [rax + ARR_HDR_SIZE]
    mov qword ptr [rax + ARR_COUNT], 0
    mov qword ptr [rax + ARR_CAP], rbx
    mov qword ptr [rax + ARR_NEXT], 0
    mov qword ptr [rax + ARR_ENTRIES], rcx
    mov qword ptr [rax + ARR_FLAGS], 0
    mov qword ptr [rax + ARR_OWNER], 0
    pop rbx
    ret

# (t,a,b) _arr_norm_key(t,a,b) — PHP array-key normalisation
FN _arr_norm_key
    cmp rdi, V_INT
    jne 1f
    mov rax, rdi
    mov rcx, rdx
    mov rdx, rsi
    ret
1:  cmp rdi, V_BOOL
    jne 5f
    mov eax, V_INT
    mov rdx, rsi
    xor ecx, ecx
    ret
5:  cmp rdi, V_FLOAT                    # floats truncate like (int)
    jne 2f
    sub rsp, 8
    mov rdi, rsi
    call _flt_to_int
    mov rdx, rax
    mov eax, V_INT
    xor ecx, ecx
    add rsp, 8
    ret
2:  cmp rdi, V_STR
    je 3f
    cmp rdi, V_HTML
    je 3f
    cmp rdi, V_NULL
    je 8f
    cmp rdi, V_UNDEF
    je 8f
    lea rdi, [rip + l_v_e_key]          # arrays/objects as keys
    call _val_set_error
8:  mov eax, V_STR
    lea rdx, [rip + l_v_empty]
    xor ecx, ecx
    ret
3:  push rsi
    push rdx
    mov rdi, rsi
    mov rsi, rdx
    call val_canon_int
    pop rcx
    pop rsi
    test rax, rax
    jz 4f
    mov eax, V_INT                      # rdx = the integer
    xor ecx, ecx
    ret
4:  mov eax, V_STR
    mov rdx, rsi
    ret

# slot*|0 val_arr_lookup(ARR*, kt,ka,kb) — key already normalised
#   rbx kt, r12 ka, r13 kb, r14 entry cursor, r15 remaining
val_arr_lookup:
    ENTER
    mov rbx, rsi
    mov r12, rdx
    mov r13, rcx
    mov r14, qword ptr [rdi + ARR_ENTRIES]
    mov r15, qword ptr [rdi + ARR_COUNT]
1:  test r15, r15
    jz 8f
    cmp qword ptr [r14 + ENT_KEY + SLOT_T], rbx
    jne 3f
    mov rax, qword ptr [r14 + ENT_KEY + SLOT_A]
    cmp rbx, V_INT
    jne 2f
    cmp rax, r12
    je 9f
    jmp 3f
2:  cmp qword ptr [r14 + ENT_KEY + SLOT_B], r13
    jne 3f
    mov rdi, rax
    mov rsi, r12
    mov rdx, r13
    call _mem_eq
    test rax, rax
    jnz 9f
3:  add r14, ENT_SIZE
    dec r15
    jmp 1b
8:  xor eax, eax
    jmp 99f
9:  lea rax, [r14 + ENT_VAL]
99: LEAVE

# slot* val_arr_append(ARR*, kt,ka,kb) — new entry (value null), no lookup
#   rbx arr, r12 kt, r13 ka, r14 kb, r15 new cap / entry, [rsp] new buffer
val_arr_append:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov rax, qword ptr [rbx + ARR_COUNT]
    cmp rax, qword ptr [rbx + ARR_CAP]
    jb 1f
    mov r15, qword ptr [rbx + ARR_CAP]
    add r15, r15
    cmp r15, 4
    jae 101f
    mov r15d, 4
101: imul rdi, r15, ENT_SIZE
    call val_alloc
    mov qword ptr [rsp], rax
    mov rdi, rax
    mov rsi, qword ptr [rbx + ARR_ENTRIES]
    imul rdx, qword ptr [rbx + ARR_COUNT], ENT_SIZE
    call _mem_copy
    mov rax, qword ptr [rsp]
    mov qword ptr [rbx + ARR_ENTRIES], rax
    mov qword ptr [rbx + ARR_CAP], r15
1:  mov rax, qword ptr [rbx + ARR_COUNT]
    imul r15, rax, ENT_SIZE
    add r15, qword ptr [rbx + ARR_ENTRIES]
    mov qword ptr [r15 + ENT_KEY], r12
    mov qword ptr [r15 + ENT_KEY + SLOT_A], r13
    mov qword ptr [r15 + ENT_KEY + SLOT_B], r14
    mov qword ptr [r15 + ENT_VAL], 0    # V_NULL
    mov qword ptr [r15 + ENT_VAL + SLOT_A], 0
    mov qword ptr [r15 + ENT_VAL + SLOT_B], 0
    inc rax
    mov qword ptr [rbx + ARR_COUNT], rax
    cmp r12, V_INT
    jne 3f
    # PHP >= 8.3: the next key is (largest int key so far) + 1, even if negative
    mov rax, qword ptr [rbx + ARR_FLAGS]
    mov rcx, qword ptr [rbx + ARR_NEXT]
    test eax, ARRF_HASINT
    jz 2f
    cmp r13, rcx
    jl 3f
2:  or rax, ARRF_HASINT
    mov qword ptr [rbx + ARR_FLAGS], rax
    mov rcx, r13
    add rcx, 1
    jo 3f
    mov qword ptr [rbx + ARR_NEXT], rcx
3:  lea rax, [r15 + ENT_VAL]
    LEAVE

# slot*|0 _arr_find(ARR*, kt,ka,kb)
FN _arr_find
    ENTER
    mov rbx, rdi
    mov rdi, rsi
    mov rsi, rdx
    mov rdx, rcx
    call _arr_norm_key
    mov rdi, rbx
    mov rsi, rax                        # rdx, rcx = key a, b
    call val_arr_lookup
    LEAVE

# slot* _arr_slot(ARR*, kt,ka,kb) — find, or append a null entry
FN _arr_slot
    ENTER
    mov rbx, rdi
    mov rdi, rsi
    mov rsi, rdx
    mov rdx, rcx
    call _arr_norm_key
    mov r12, rax
    mov r13, rdx
    mov r14, rcx
    mov rdi, rbx
    mov rsi, rax
    call val_arr_lookup
    test rax, rax
    jnz 1f
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    mov rcx, r14
    call val_arr_append
1:  LEAVE

# slot* _arr_push(ARR*) — $a[] = ...
FN _arr_push
    mov rdx, qword ptr [rdi + ARR_NEXT]
    mov esi, V_INT
    xor ecx, ecx
    jmp val_arr_append

# ARR* _arr_clone(ARR*) — shallow copy, owner 0; nested arrays become shared
FN _arr_clone
    ENTER
    mov rbx, rdi
    mov rdi, qword ptr [rbx + ARR_COUNT]
    call _arr_new
    mov r12, rax
    mov r13, qword ptr [rbx + ARR_COUNT]
    imul rdx, r13, ENT_SIZE
    mov rdi, qword ptr [r12 + ARR_ENTRIES]
    mov rsi, qword ptr [rbx + ARR_ENTRIES]
    call _mem_copy
    mov qword ptr [r12 + ARR_COUNT], r13
    mov rax, qword ptr [rbx + ARR_NEXT]
    mov qword ptr [r12 + ARR_NEXT], rax
    mov rax, qword ptr [rbx + ARR_FLAGS]
    mov qword ptr [r12 + ARR_FLAGS], rax
    mov r14, qword ptr [r12 + ARR_ENTRIES]
1:  test r13, r13
    jz 2f
    cmp qword ptr [r14 + ENT_VAL + SLOT_T], V_ARRAY
    jne 3f
    mov rax, qword ptr [r14 + ENT_VAL + SLOT_A]
    mov qword ptr [rax + ARR_OWNER], 0
3:  add r14, ENT_SIZE
    dec r13
    jmp 1b
2:  mov rax, r12
    LEAVE

# ARR* _arr_cow(slot*) — make the array in a V_ARRAY slot writable through it.
#   stdClass arrays (ARRF_OBJECT) are handles, like PHP objects: never cloned.
FN _arr_cow
    mov rax, qword ptr [rdi + SLOT_A]
    test byte ptr [rax + ARR_FLAGS], ARRF_OBJECT
    jnz 1f
    cmp qword ptr [rax + ARR_OWNER], rdi
    jne 2f
1:  ret
2:  push rbx
    mov rbx, rdi
    mov rdi, rax
    call _arr_clone
    mov qword ptr [rax + ARR_OWNER], rbx
    mov qword ptr [rbx + SLOT_A], rax
    pop rbx
    ret

# ============================================================================
#  JSON (json_encode with default flags)
# ============================================================================

# void val_jreserve(n) — room for n more bytes
val_jreserve:
    push rbx
    push r12
    sub rsp, 8
    mov rax, qword ptr fs:[T_val_jstate + JS_LEN]
    add rax, rdi
    mov rcx, qword ptr fs:[T_val_jstate + JS_CAP]
    cmp rax, rcx
    jbe 1f
    lea rbx, [rcx + rcx]
    cmp rbx, rax
    jae 101f
    mov rbx, rax
101: cmp rbx, 256
    jae 102f
    mov ebx, 256
102: mov rdi, rbx
    call val_alloc
    mov r12, rax
    mov rdi, rax
    mov rsi, qword ptr fs:[T_val_jstate + JS_BUF]
    mov rdx, qword ptr fs:[T_val_jstate + JS_LEN]
    call _mem_copy
    mov qword ptr fs:[T_val_jstate + JS_BUF], r12
    mov qword ptr fs:[T_val_jstate + JS_CAP], rbx
1:  add rsp, 8
    pop r12
    pop rbx
    ret

# void val_jputc(byte)
val_jputc:
    push rbx
    mov rbx, rdi
    mov edi, 1
    call val_jreserve
    mov rax, qword ptr fs:[T_val_jstate + JS_BUF]
    mov rcx, qword ptr fs:[T_val_jstate + JS_LEN]
    mov byte ptr [rax + rcx], bl
    inc rcx
    mov qword ptr fs:[T_val_jstate + JS_LEN], rcx
    pop rbx
    ret

# void val_jputs(ptr, len)
val_jputs:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov r12, rsi
    mov rdi, rsi
    call val_jreserve
    mov rax, qword ptr fs:[T_val_jstate + JS_BUF]
    mov rcx, qword ptr fs:[T_val_jstate + JS_LEN]
    lea rdx, [rcx + r12]
    mov qword ptr fs:[T_val_jstate + JS_LEN], rdx
    lea rdi, [rax + rcx]
    mov rsi, rbx
    mov rdx, r12
    call _mem_copy
    add rsp, 8
    pop r12
    pop rbx
    ret

# void val_jputz(cstr)
val_jputz:
    push rbx
    mov rbx, rdi
    call _str_len
    mov rsi, rax
    mov rdi, rbx
    call val_jputs
    pop rbx
    ret

# void val_jhex4(u16) — \uXXXX, lowercase like PHP
val_jhex4:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov edi, 92
    call val_jputc
    mov edi, 117
    call val_jputc
    mov r12d, 12
1:  mov rdi, rbx
    mov ecx, r12d
    shr rdi, cl
    and edi, 15
    lea eax, [rdi + 48]
    lea edx, [rdi + 87]
    cmp edi, 10
    cmovae eax, edx
    mov edi, eax
    call val_jputc
    sub r12d, 4
    jge 1b
    add rsp, 8
    pop r12
    pop rbx
    ret

# void val_jstr(ptr, len) — a quoted, escaped JSON string; bad UTF-8 sets JS_ERR
#   rbx ptr, r12 len, r13 index, r14 byte, r15 escape / code point,
#   [rsp] continuation bytes, [rsp+8] smallest code point for that length
val_jstr:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    xor r13d, r13d
    mov edi, 34
    call val_jputc
1:  cmp r13, r12
    jae 90f
    movzx r14d, byte ptr [rbx + r13]
    cmp r14d, 0x80
    jae 30f
    inc r13
    cmp r14d, 34                        # "
    je 10f
    cmp r14d, 92                        # backslash
    je 10f
    cmp r14d, 47                        # /
    je 10f
    cmp r14d, 32
    jae 20f
    mov r15d, 98                        # \b
    cmp r14d, 8
    je 11f
    mov r15d, 102                       # \f
    cmp r14d, 12
    je 11f
    mov r15d, 110                       # \n
    cmp r14d, 10
    je 11f
    mov r15d, 114                       # \r
    cmp r14d, 13
    je 11f
    mov r15d, 116                       # \t
    cmp r14d, 9
    je 11f
    mov rdi, r14
    call val_jhex4
    jmp 1b
10: mov r15, r14
11: mov edi, 92
    call val_jputc
    mov rdi, r15
    call val_jputc
    jmp 1b
20: mov rdi, r14
    call val_jputc
    jmp 1b
# multi-byte UTF-8 -> \uXXXX (surrogate pairs above the BMP)
30: cmp r14d, 0xC2
    jb 80f
    cmp r14d, 0xE0
    jae 31f
    mov r15d, r14d
    and r15d, 0x1f
    mov qword ptr [rsp], 1
    mov qword ptr [rsp + 8], 0x80
    jmp 40f
31: cmp r14d, 0xF0
    jae 32f
    mov r15d, r14d
    and r15d, 0x0f
    mov qword ptr [rsp], 2
    mov qword ptr [rsp + 8], 0x800
    jmp 40f
32: cmp r14d, 0xF5
    jae 80f
    mov r15d, r14d
    and r15d, 0x07
    mov qword ptr [rsp], 3
    mov qword ptr [rsp + 8], 0x10000
40: mov rax, r13
    add rax, qword ptr [rsp]
    cmp rax, r12
    jae 80f
    mov r10d, 1
41: lea rax, [r13 + r10]
    movzx r11d, byte ptr [rbx + rax]
    mov eax, r11d
    and eax, 0xC0
    cmp eax, 0x80
    jne 80f
    and r11d, 0x3f
    shl r15, 6
    or r15, r11
    inc r10
    cmp r10, qword ptr [rsp]
    jbe 41b
    cmp r15, qword ptr [rsp + 8]        # overlong
    jb 80f
    cmp r15, 0x10ffff
    ja 80f
    mov rax, r15                        # UTF-16 surrogates are not characters
    shr rax, 11
    cmp rax, 0x1b
    je 80f
    add r13, qword ptr [rsp]
    inc r13
    cmp r15, 0x10000
    jae 50f
    mov rdi, r15
    call val_jhex4
    jmp 1b
50: sub r15, 0x10000
    mov rdi, r15
    shr rdi, 10
    or rdi, 0xD800
    call val_jhex4
    mov rdi, r15
    and edi, 0x3ff
    or edi, 0xDC00
    call val_jhex4
    jmp 1b
80: mov qword ptr fs:[T_val_jstate + JS_ERR], 1
    jmp 99f
90: mov edi, 34
    call val_jputc
99: LEAVE

# void val_jrow(coll, row) — {"field":"value",...}
#   rbx scratch, r12 row, r13 nfields, r14 fields, r15 index
val_jrow:
    ENTER
    mov r12, rsi
    mov r13, qword ptr [rdi + COLL_NFIELDS]
    mov r14, qword ptr [rdi + COLL_FIELDS]
    xor r15d, r15d
    mov edi, 123
    call val_jputc
1:  cmp r15, r13
    jae 2f
    test r15, r15
    jz 3f
    mov edi, 44
    call val_jputc
3:  mov rbx, qword ptr [r14 + r15*8]
    mov rdi, rbx
    call _str_len
    mov rsi, rax
    mov rdi, rbx
    call val_jstr
    mov edi, 58
    call val_jputc
    mov rbx, qword ptr [r12 + r15*8]
    mov rdi, rbx
    call _str_len
    mov rsi, rax
    mov rdi, rbx
    call val_jstr
    inc r15
    jmp 1b
2:  mov edi, 125
    call val_jputc
    LEAVE

# void val_jarr(ARR*) — list -> [...], anything else / stdClass -> {...}
#   rbx arr, r12 count, r13 entries, r14 index, r15 entry
val_jarr:
    ENTER
    mov rbx, rdi
    mov r12, qword ptr [rbx + ARR_COUNT]
    mov r13, qword ptr [rbx + ARR_ENTRIES]
    test byte ptr [rbx + ARR_FLAGS], ARRF_OBJECT
    jnz 20f
    xor eax, eax                        # keys must be 0, 1, 2, ... in order
    mov rcx, r13
1:  cmp rax, r12
    jae 10f
    cmp qword ptr [rcx + ENT_KEY + SLOT_T], V_INT
    jne 20f
    cmp qword ptr [rcx + ENT_KEY + SLOT_A], rax
    jne 20f
    inc rax
    add rcx, ENT_SIZE
    jmp 1b
10: mov edi, 91
    call val_jputc
    xor r14d, r14d
11: cmp r14, r12
    jae 12f
    test r14, r14
    jz 13f
    mov edi, 44
    call val_jputc
13: imul r15, r14, ENT_SIZE
    add r15, r13
    mov rdi, qword ptr [r15 + ENT_VAL]
    mov rsi, qword ptr [r15 + ENT_VAL + SLOT_A]
    mov rdx, qword ptr [r15 + ENT_VAL + SLOT_B]
    call val_jval
    inc r14
    jmp 11b
12: mov edi, 93
    call val_jputc
    jmp 99f
20: mov edi, 123
    call val_jputc
    xor r14d, r14d
21: cmp r14, r12
    jae 22f
    test r14, r14
    jz 23f
    mov edi, 44
    call val_jputc
23: imul r15, r14, ENT_SIZE
    add r15, r13
    mov rdi, qword ptr [r15 + ENT_KEY]
    mov rsi, qword ptr [r15 + ENT_KEY + SLOT_A]
    mov rdx, qword ptr [r15 + ENT_KEY + SLOT_B]
    call _val_to_str                    # int keys become "0", "1", ...
    mov rdi, rax
    mov rsi, rdx
    call val_jstr
    mov edi, 58
    call val_jputc
    mov rdi, qword ptr [r15 + ENT_VAL]
    mov rsi, qword ptr [r15 + ENT_VAL + SLOT_A]
    mov rdx, qword ptr [r15 + ENT_VAL + SLOT_B]
    call val_jval
    inc r14
    jmp 21b
22: mov edi, 125
    call val_jputc
99: LEAVE

# void val_jval(t, a, b)
#   rbx t, r12 a, r13 b; tables: r14 index, r15 count, [rsp] nfields, [rsp+8] rows
val_jval:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    cmp rbx, V_BOOL
    je 10f
    cmp rbx, V_INT
    je 20f
    cmp rbx, V_FLOAT
    je 25f
    cmp rbx, V_STR
    je 30f
    cmp rbx, V_ARRAY
    je 40f
    cmp rbx, V_TABLE
    je 50f
    cmp rbx, V_ROW
    je 60f
    cmp rbx, V_HTML
    je 70f
    cmp rbx, V_OBJECT
    je 70f
    lea rdi, [rip + l_v_null]
    call val_jputz
    jmp 99f
10: lea rdi, [rip + l_v_false]
    lea rax, [rip + l_v_true]
    test r12, r12
    cmovnz rdi, rax
    call val_jputz
    jmp 99f
20: mov rdi, r12
    call val_int_str
    mov rdi, rax
    mov rsi, rdx
    call val_jputs
    jmp 99f
25: mov rax, r12                        # INF and NAN cannot be encoded
    shr rax, 52
    and eax, 0x7ff
    cmp eax, 0x7ff
    jne 26f
    mov qword ptr fs:[T_val_jstate + JS_ERR], 1
    mov edi, 48
    call val_jputc
    jmp 99f
26: mov rdi, r12                        # shortest round trip
    call _flt_json
    mov rdi, rax
    mov rsi, rdx
    call val_jputs
    jmp 99f
30: mov rdi, r12
    mov rsi, r13
    call val_jstr
    jmp 99f
40: mov rdi, r12
    call val_jarr
    jmp 99f
50: mov edi, 91                         # a table is a list of rows
    call val_jputc
    xor r14d, r14d
    mov r15, qword ptr [r12 + COLL_COUNT]
    mov rax, qword ptr [r12 + COLL_NFIELDS]
    mov qword ptr [rsp], rax
    mov rax, qword ptr [r12 + COLL_ROWS]
    mov qword ptr [rsp + 8], rax
51: cmp r14, r15
    jae 52f
    test r14, r14
    jz 53f
    mov edi, 44
    call val_jputc
53: mov rax, r14
    imul rax, qword ptr [rsp]
    mov rsi, qword ptr [rsp + 8]
    lea rsi, [rsi + rax*8]
    mov rdi, r12
    call val_jrow
    inc r14
    jmp 51b
52: mov edi, 93
    call val_jputc
    jmp 99f
60: mov rdi, r12
    mov rsi, r13
    call val_jrow
    jmp 99f
70: mov edi, 123                        # objects without public properties
    call val_jputc
    mov edi, 125
    call val_jputc
99: LEAVE

# (ptr, len) _val_json(t, a, b) — "" when the value has invalid UTF-8
FN _val_json
    ENTER
    mov qword ptr fs:[T_val_jstate + JS_BUF], 0
    mov qword ptr fs:[T_val_jstate + JS_LEN], 0
    mov qword ptr fs:[T_val_jstate + JS_CAP], 0
    mov qword ptr fs:[T_val_jstate + JS_ERR], 0
    call val_jval
    cmp qword ptr fs:[T_val_jstate + JS_ERR], 0
    jne 1f
    mov rax, qword ptr fs:[T_val_jstate + JS_BUF]
    mov rdx, qword ptr fs:[T_val_jstate + JS_LEN]
    jmp 2f
1:  lea rax, [rip + l_v_empty]
    xor edx, edx
2:  LEAVE
