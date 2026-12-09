# ============================================================================
#  Blade expressions — a recursive-descent parser that evaluates a PHP
#  expression subset as it reads it (no AST). Contract: framework/View/ENGINE.md
#  x86-64 port of Expression.arm64.s (same structure, labels and messages).
#
#    (t,a,b) _expr_eval(ptr, len)        one expression, trailing input = error
#    void    _expr_exec(ptr, len)        @php: statements separated by ';'
#    void    _expr_assign(lv_ptr, lv_len, t,a,b)   store through an lvalue
#
#  Local conventions
#    r15 = cursor, r14 = end of input (arm64: x27/x28). They are the parser's
#    "globals": the internal parse functions (PRO/EPI frames) advance r15 and
#    never restore it. Functions that must preserve the cursor (the public
#    entry points, Lx_eval_span, Lx_store_lv) use FULL/FULLEPI, which also
#    save r14/r15.
#    arm64 x19/x20/x21 -> rbx/r12/r13; x22..x26 -> frame slots [rbp+X22..X26].
#    Scratch: r8-r10 (arm64 w9-w11), r11 (PEEK).
#    Values travel in rax, rdx, rcx (results) and rdi, rsi, rdx (arguments).
#
#  Short-circuiting parses the untaken side with _expr_skip raised: nothing
#  is called, stored or allocated, every result is null.
# ============================================================================
.include "laravel.inc"

.equ MAX_DEPTH, 512                 /* ~2 per nesting level of ( ) */
.equ MAX_ARGS,  16

# frame slots (PRO and FULL frames share the layout)
.equ X22, -32
.equ X23, -40
.equ X24, -48
.equ X25, -56
.equ X26, -64

SECTION_DATA
.p2align 3

SECTION_CSTRING
l_x_eol:    .byte 10, 0
l_x_scalar: .asciz "scalar"
l_xc_inf: .asciz "inf"
l_xc_nan: .asciz "nan"
l_xc_m_pi: .asciz "m_pi"
l_xc_m_e: .asciz "m_e"
l_xc_m_sqrt2: .asciz "m_sqrt2"
l_xc_m_pi_2: .asciz "m_pi_2"
l_xc_m_pi_4: .asciz "m_pi_4"
l_xc_m_1_pi: .asciz "m_1_pi"
l_xc_m_2_pi: .asciz "m_2_pi"
l_xc_m_ln2: .asciz "m_ln2"
l_xc_m_ln10: .asciz "m_ln10"
l_xc_m_log2e: .asciz "m_log2e"
l_xc_m_log10e: .asciz "m_log10e"
l_xc_m_sqrt1_2: .asciz "m_sqrt1_2"
l_xc_php_float_epsilon: .asciz "php_float_epsilon"
l_xc_php_float_max: .asciz "php_float_max"
l_xc_php_float_min: .asciz "php_float_min"
l_xc_php_float_dig: .asciz "php_float_dig"
l_xc_php_int_min: .asciz "php_int_min"
l_xc_php_int_size: .asciz "php_int_size"
l_xc_php_round_half_up: .asciz "php_round_half_up"
l_xc_php_round_half_down: .asciz "php_round_half_down"
l_xc_php_round_half_even: .asciz "php_round_half_even"
l_xc_php_round_half_odd: .asciz "php_round_half_odd"

SECTION_DATA
.p2align 3
# float and int constants: name, type, value (names compare case-insensitively)
l_x_consts:
    .quad l_xc_inf, 9, 0x7ff0000000000000
    .quad l_xc_nan, 9, 0x7ff8000000000000
    .quad l_xc_m_pi, 9, 0x400921fb54442d18
    .quad l_xc_m_e, 9, 0x4005bf0a8b145769
    .quad l_xc_m_sqrt2, 9, 0x3ff6a09e667f3bcd
    .quad l_xc_m_pi_2, 9, 0x3ff921fb54442d18
    .quad l_xc_m_pi_4, 9, 0x3fe921fb54442d18
    .quad l_xc_m_1_pi, 9, 0x3fd45f306dc9c883
    .quad l_xc_m_2_pi, 9, 0x3fe45f306dc9c883
    .quad l_xc_m_ln2, 9, 0x3fe62e42fefa39ef
    .quad l_xc_m_ln10, 9, 0x40026bb1bbb55516
    .quad l_xc_m_log2e, 9, 0x3ff71547652b82fe
    .quad l_xc_m_log10e, 9, 0x3fdbcb7b1526e50e
    .quad l_xc_m_sqrt1_2, 9, 0x3fe6a09e667f3bcd
    .quad l_xc_php_float_epsilon, 9, 0x3cb0000000000000
    .quad l_xc_php_float_max, 9, 0x7fefffffffffffff
    .quad l_xc_php_float_min, 9, 0x10000000000000
    .quad l_xc_php_float_dig, 2, 0xf
    .quad l_xc_php_int_min, 2, 0x8000000000000000
    .quad l_xc_php_int_size, 2, 0x8
    .quad l_xc_php_round_half_up, 2, 0x1
    .quad l_xc_php_round_half_down, 2, 0x2
    .quad l_xc_php_round_half_even, 2, 0x3
    .quad l_xc_php_round_half_odd, 2, 0x4
    .quad 0

# ---------------------------------------------------------------------------
#  Macros
# ---------------------------------------------------------------------------
# frame that keeps rbx, r12, r13 + five qword slots (not the cursor r14/r15)
.macro PRO
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    sub rsp, 40
.endm

.macro EPI
    lea rsp, [rbp - 24]
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret
.endm

# PRO + the cursor registers
.macro FULL
    PRO
    push r14
    push r15
.endm

.macro FULLEPI
    lea rsp, [rbp - 80]
    pop r15
    pop r14
    EPI
.endm

# \reg (32-bit) = byte at cursor + \off, or 0 past the end (clobbers r11)
.macro PEEK reg, off
    lea r11, [r15 + \off]
    cmp r11, r14
    jae Lpk0_\@
    movzx \reg, byte ptr [r11]
    jmp Lpk1_\@
Lpk0_\@:
    xor \reg, \reg
Lpk1_\@:
.endm

.macro SKIP_ON
    mov qword ptr fs:[T_expr_skip], 1
.endm

.macro SKIP_OFF
    mov qword ptr fs:[T_expr_skip], 0
.endm

# jump to \label if the skip flag is up (flags only)
.macro IF_SKIP label
    cmp qword ptr fs:[T_expr_skip], 0
    jne \label
.endm

# jump to \label if an error is pending (flags only)
.macro IF_ERR label
    cmp qword ptr fs:[T_val_error], 0
    jne \label
.endm

.macro ERR msg
    LSTR rdi, "\msg"
    call _val_set_error
.endm

.macro NULL3
    mov eax, V_NULL
    xor edx, edx
    xor ecx, ecx
.endm

.macro CLR3                         # rbx..r13 = null
    mov ebx, V_NULL
    xor r12d, r12d
    xor r13d, r13d
.endm

.macro SAVE3                        # rbx, r12, r13 = result
    mov rbx, rax
    mov r12, rdx
    mov r13, rcx
.endm

.macro LOAD3                        # result = rbx, r12, r13
    mov rax, rbx
    mov rdx, r12
    mov rcx, r13
.endm

.macro ARG3                         # first operand (rdi, rsi, rdx) = rbx, r12, r13
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
.endm

.macro RES2ARG                      # first operand = the result just returned
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
.endm

.macro RES2B                        # second operand (rcx, r8, r9) = result
    mov r9, rcx
    mov r8, rdx
    mov rcx, rax
.endm

# rax = (setcc) 0/1 from the last test
.macro BOOLNZ reg8, reg32           # reg = (rax != 0)
    test rax, rax
    setne \reg8
    movzx \reg32, \reg8
.endm

.macro BOOLZ reg8, reg32            # reg = (rax == 0)
    test rax, rax
    sete \reg8
    movzx \reg32, \reg8
.endm

# operator matchers: if the input is at \text, consume \n bytes and return
# the handler \handler (OPM) / return "no operator" (OPX)
.macro OPM text, n, handler
    LSTR rdi, "\text"
    call Lx_at
    test rax, rax
    jz Lom\@
    add r15, \n
    lea rax, [rip + \handler]
    jmp 9f
Lom\@:
.endm

.macro OPX text
    LSTR rdi, "\text"
    call Lx_at
    test rax, rax
    jnz 8f
.endm

# rax = Lx_ieq(r12, r13, "\text")  — the (ptr, len) in r12/r13
.macro IEQ_R12 text
    mov rdi, r12
    mov rsi, r13
    LSTR rdx, "\text"
    call Lx_ieq
.endm

# rax = Lx_ieq(rbx, r12, "\text")
.macro IEQ_RBX text
    mov rdi, rbx
    mov rsi, r12
    LSTR rdx, "\text"
    call Lx_ieq
.endm

# ===========================================================================
#  Public entry points
# ===========================================================================

# (t,a,b) _expr_eval(ptr, len)
FN _expr_eval
    FULL
    mov r15, rdi
    lea r14, [rdi + rsi]
    mov rbx, qword ptr fs:[T_expr_skip]
    SKIP_OFF
    call Lx_or
    mov r12, rax
    mov r13, rdx
    mov qword ptr [rbp + X22], rcx
    call Lx_ws
    cmp r15, r14
    jae 1f
    ERR "syntax error, unexpected input after expression"
1:  mov qword ptr fs:[T_expr_skip], rbx
    IF_ERR 2f
    cmp r12, V_UNDEF
    je 2f
    mov rax, r12
    mov rdx, r13
    mov rcx, qword ptr [rbp + X22]
    FULLEPI
2:  NULL3
    FULLEPI

# void _expr_exec(ptr, len)
FN _expr_exec
    FULL
    mov r15, rdi
    lea r14, [rdi + rsi]
    mov rbx, qword ptr fs:[T_expr_skip]
    SKIP_OFF
1:  call Lx_ws
    cmp r15, r14
    jae 9f
    IF_ERR 9f
    PEEK r8d, 0
    cmp r8d, 59                     # ';'
    jne 2f
    inc r15
    jmp 1b
2:  call Lx_or
    call Lx_ws
    cmp r15, r14
    jae 9f
    PEEK r8d, 0
    cmp r8d, 59
    jne 3f
    inc r15
    jmp 1b
3:  ERR "syntax error, expected ';'"
9:  mov qword ptr fs:[T_expr_skip], rbx
    FULLEPI

# void _expr_assign(lv_ptr, lv_len, t, a, b)
FN _expr_assign
    FULL
    mov rbx, qword ptr fs:[T_expr_skip]
    SKIP_OFF
    add rsi, rdi
    call Lx_store_lv
    mov qword ptr fs:[T_expr_skip], rbx
    FULLEPI

# ===========================================================================
#  Lexical helpers (leaf functions unless noted)
# ===========================================================================

# skip whitespace and comments (// …, # …, /* … */) — clobbers r8-r10
Lx_ws:
1:  cmp r15, r14
    jae 9f
    movzx r8d, byte ptr [r15]
    cmp r8d, 32
    je 2f
    lea r9d, [r8 - 9]               # \t \n \v \f \r
    cmp r9d, 4
    jbe 2f
    cmp r8d, 47                     # '/'
    je 3f
    cmp r8d, 35                     # '#'
    je 5f
9:  ret
2:  inc r15
    jmp 1b
3:  lea r9, [r15 + 1]
    cmp r9, r14
    jae 9b
    movzx r10d, byte ptr [r9]
    cmp r10d, 47
    je 7f
    cmp r10d, 42                    # '*'
    jne 9b
    add r15, 2
4:  cmp r15, r14                    # inside /* */
    jae 9b
    movzx r8d, byte ptr [r15]
    inc r15
    cmp r8d, 42
    jne 4b
    cmp r15, r14
    jae 9b
    movzx r8d, byte ptr [r15]
    cmp r8d, 47
    jne 4b
    inc r15
    jmp 1b
5:  lea r9, [r15 + 1]               # '#[' is an attribute, not a comment
    cmp r9, r14
    jae 7f
    movzx r10d, byte ptr [r9]
    cmp r10d, 91
    je 9b
7:  cmp r15, r14                    # to the end of the line
    jae 9b
    movzx r8d, byte ptr [r15]
    inc r15
    cmp r8d, 10
    jne 7b
    jmp 1b

# bool Lx_at(cstr) — does the input at the cursor start with cstr?
Lx_at:
    mov r9, r15
1:  movzx r8d, byte ptr [rdi]
    inc rdi
    test r8d, r8d
    jz 2f
    cmp r9, r14
    jae 3f
    movzx r10d, byte ptr [r9]
    inc r9
    cmp r8d, r10d
    jne 3f
    jmp 1b
2:  mov eax, 1
    ret
3:  xor eax, eax
    ret

# bool Lx_isid0(ch) — can ch start an identifier?
Lx_isid0:
    mov eax, edi
    or eax, 0x20
    sub eax, 97
    cmp eax, 25
    jbe 1f
    cmp edi, 95
    je 1f
    cmp edi, 128
    jae 1f
    xor eax, eax
    ret
1:  mov eax, 1
    ret

# (ptr, len) Lx_name() / Lx_qname() — identifier at the cursor (len 0 if
# none); Lx_qname also accepts namespace separators '\'. Clobbers r8-r11.
Lx_name:
    xor r11d, r11d
    jmp 0f
Lx_qname:
    mov r11d, 1
0:  mov rax, r15
    mov r9, r15
1:  cmp r9, r14
    jae 8f
    movzx r8d, byte ptr [r9]
    mov r10d, r8d
    or r10d, 0x20
    sub r10d, 97
    cmp r10d, 25
    jbe 2f
    cmp r8d, 95
    je 2f
    cmp r8d, 128
    jae 2f
    cmp r8d, 92
    jne 3f
    test r11, r11
    jz 8f
    jmp 2f
3:  lea r10d, [r8 - 48]
    cmp r10d, 9
    ja 8f
    cmp r9, rax                     # no leading digit
    je 8f
2:  inc r9
    jmp 1b
8:  mov rdx, r9
    sub rdx, rax
    mov r15, r9
    ret

# bool Lx_ieq(ptr, len, lower_cstr) — ASCII case-insensitive equality
Lx_ieq:
1:  movzx r8d, byte ptr [rdx]
    inc rdx
    test r8d, r8d
    jz 3f
    test rsi, rsi
    jz 4f
    movzx r9d, byte ptr [rdi]
    inc rdi
    lea r10d, [r9 - 65]
    cmp r10d, 25
    ja 2f
    add r9d, 32
2:  cmp r9d, r8d
    jne 4f
    dec rsi
    jmp 1b
3:  xor eax, eax
    test rsi, rsi
    sete al
    ret
4:  xor eax, eax
    ret

# bool Lx_kw(lower_cstr) — consume the keyword if it is the next word
Lx_kw:
    PRO
    mov rbx, rdi
    call Lx_ws
    mov r12, r15
    call Lx_name
    test rdx, rdx
    jz 8f
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rbx
    call Lx_ieq
    test rax, rax
    jnz 9f
8:  mov r15, r12
    xor eax, eax
9:  EPI

# bool Lx_expect(ch) — consume ch (after whitespace) or set a syntax error
Lx_expect:
    push rbx
    mov ebx, edi
    call Lx_ws
    PEEK r8d, 0
    cmp r8d, ebx
    jne 1f
    inc r15
    mov eax, 1
    jmp 9f
1:  ERR "syntax error, unexpected token"
    xor eax, eax
9:  pop rbx
    ret

# (t,a,b) Lx_put(slot, t, a, b) — store a copy of a value into a slot:
# undefined becomes null, an array loses its owner (copy-on-write).
Lx_put:
    cmp rsi, V_UNDEF
    jne 1f
    mov esi, V_NULL
    xor edx, edx
    xor ecx, ecx
1:  cmp rsi, V_ARRAY
    jne 2f
    mov qword ptr [rdx + ARR_OWNER], 0
2:  mov qword ptr [rdi], rsi
    mov qword ptr [rdi + 8], rdx
    mov qword ptr [rdi + 16], rcx
    mov rax, rsi
    ret

# (t,a,b) Lx_readvar(name_ptr, name_len)
Lx_readvar:
    push rbp
    call _var_find
    test rax, rax
    jz 1f
    mov rdx, qword ptr [rax + 8]
    mov rcx, qword ptr [rax + 16]
    mov rax, qword ptr [rax]
    jmp 9f
1:  mov rax, V_UNDEF
    xor edx, edx
    xor ecx, ecx
9:  pop rbp
    ret

# ===========================================================================
#  Precedence levels, loosest first
# ===========================================================================

# or — the top level; also guards the recursion depth
Lx_or:
    PRO
    inc qword ptr fs:[T_expr_depth]
    cmp qword ptr fs:[T_expr_depth], MAX_DEPTH
    ja 8f
    lea rdi, [rip + Lx_xor]
    mov esi, 1
    lea rdx, [rip + Lm_or]
    call Lx_sc
    jmp 9f
8:  ERR "expression nested too deeply"
    NULL3
9:  dec qword ptr fs:[T_expr_depth]
    EPI

Lx_xor:
    PRO
    call Lx_andk
    SAVE3
1:  LSTR rdi, "xor"
    call Lx_kw
    test rax, rax
    jz 9f
    call Lx_andk
    IF_SKIP 2f
    mov qword ptr [rbp + X22], rax
    mov qword ptr [rbp + X23], rdx
    mov qword ptr [rbp + X24], rcx
    ARG3
    call _val_truthy
    BOOLNZ al, eax
    mov qword ptr [rbp + X25], rax
    mov rdi, qword ptr [rbp + X22]
    mov rsi, qword ptr [rbp + X23]
    mov rdx, qword ptr [rbp + X24]
    call _val_truthy
    BOOLNZ al, eax
    xor rax, qword ptr [rbp + X25]
    mov r12, rax
    mov ebx, V_BOOL
    xor r13d, r13d
    jmp 1b
2:  CLR3
    jmp 1b
9:  LOAD3
    EPI

Lx_andk:
    lea rdi, [rip + Lx_tern]
    xor esi, esi
    lea rdx, [rip + Lm_andkw]
    jmp Lx_sc

# ternary  c ? x : y   and   c ?: y
# (assignment is handled where its lvalue starts, in Lx_var)
Lx_tern:
    PRO
    call Lx_coal
    SAVE3
1:  call Lx_ws
    PEEK r8d, 0
    cmp r8d, 63                     # '?'
    jne 9f
    PEEK r8d, 1
    cmp r8d, 63
    je 9f
    inc r15
    call Lx_ws
    PEEK r8d, 0
    cmp r8d, 58                     # ':' — the short ternary
    je 5f
    IF_SKIP 4f
    ARG3
    call _val_truthy
    test rax, rax
    jz 3f
    call Lx_or                      # taken: middle
    SAVE3
    mov edi, 58
    call Lx_expect
    SKIP_ON
    call Lx_coal
    SKIP_OFF
    jmp 1b
3:  SKIP_ON                         # not taken: else
    call Lx_or
    SKIP_OFF
    mov edi, 58
    call Lx_expect
    call Lx_coal
    SAVE3
    jmp 1b
4:  call Lx_or                      # skipping both
    mov edi, 58
    call Lx_expect
    call Lx_coal
    jmp 6f
5:  inc r15
    IF_SKIP 7f
    ARG3
    call _val_truthy
    test rax, rax
    jz 51f
    SKIP_ON
    call Lx_coal
    SKIP_OFF
    jmp 1b
51: call Lx_coal
    SAVE3
    jmp 1b
7:  call Lx_coal
6:  CLR3
    jmp 1b
9:  LOAD3
    EPI

# a ?? b  (right-associative)
Lx_coal:
    PRO
    call Lx_lor
    SAVE3
    call Lx_ws
    PEEK r8d, 0
    cmp r8d, 63
    jne 9f
    PEEK r8d, 1
    cmp r8d, 63
    jne 9f
    PEEK r8d, 2
    cmp r8d, 61                     # '??=' is an assignment
    je 9f
    add r15, 2
    IF_SKIP 4f
    cmp rbx, V_NULL
    jle 3f
    SKIP_ON
    call Lx_coal
    SKIP_OFF
    jmp 9f
3:  call Lx_coal
    SAVE3
    jmp 9f
4:  call Lx_coal
    CLR3
9:  LOAD3
    EPI

Lx_lor:
    lea rdi, [rip + Lx_land]
    mov esi, 1
    lea rdx, [rip + Lm_oror]
    jmp Lx_sc

Lx_land:
    lea rdi, [rip + Lx_eq]
    xor esi, esi
    lea rdx, [rip + Lm_andand]
    jmp Lx_sc

Lx_eq:
    lea rdi, [rip + Lx_rel]
    lea rsi, [rip + Lm_eq]
    jmp Lx_bin

Lx_rel:
    lea rdi, [rip + Lx_cat]
    lea rsi, [rip + Lm_rel]
    jmp Lx_bin

Lx_cat:
    lea rdi, [rip + Lx_add]
    lea rsi, [rip + Lm_cat]
    jmp Lx_bin

Lx_add:
    lea rdi, [rip + Lx_mul]
    lea rsi, [rip + Lm_add]
    jmp Lx_bin

Lx_mul:
    lea rdi, [rip + Lx_unary]
    lea rsi, [rip + Lm_mul]
    jmp Lx_bin

# (t,a,b) Lx_sc(next, is_or, matcher) — short-circuit logic, result bool.
# matcher() consumes the operator and returns 1, or returns 0.
Lx_sc:
    PRO
    mov qword ptr [rbp + X23], rdi
    mov qword ptr [rbp + X24], rsi
    mov qword ptr [rbp + X25], rdx
    call qword ptr [rbp + X23]
    SAVE3
1:  call qword ptr [rbp + X25]
    test rax, rax
    jz 9f
    IF_SKIP 5f
    ARG3
    call _val_truthy
    BOOLNZ al, eax
    cmp rax, qword ptr [rbp + X24]  # true for or / false for and decides
    je 4f
    call qword ptr [rbp + X23]
    RES2ARG
    call _val_truthy
    BOOLNZ al, eax
    mov r12, rax
    mov ebx, V_BOOL
    xor r13d, r13d
    jmp 1b
4:  SKIP_ON
    call qword ptr [rbp + X23]
    SKIP_OFF
    mov ebx, V_BOOL
    mov r12, qword ptr [rbp + X24]
    xor r13d, r13d
    jmp 1b
5:  call qword ptr [rbp + X23]
    CLR3
    jmp 1b
9:  LOAD3
    EPI

# (t,a,b) Lx_bin(next, matcher) — left-associative binary operators.
# matcher() consumes the operator and returns its handler
# (t,a,b) handler(t1,a1,b1, t2,a2,b2), or 0.
Lx_bin:
    PRO
    mov qword ptr [rbp + X23], rdi
    mov qword ptr [rbp + X24], rsi
    call qword ptr [rbp + X23]
    SAVE3
1:  call qword ptr [rbp + X24]
    test rax, rax
    jz 9f
    mov qword ptr [rbp + X25], rax
    call qword ptr [rbp + X23]
    IF_SKIP 2f
    RES2B
    ARG3
    call qword ptr [rbp + X25]
    SAVE3
    jmp 1b
2:  CLR3
    jmp 1b
9:  LOAD3
    EPI

# unary ! - + @ and casts; operand binds tighter than * / %, looser than **
Lx_unary:
    PRO
    inc qword ptr fs:[T_expr_depth]
    cmp qword ptr fs:[T_expr_depth], MAX_DEPTH
    ja Lu_deep
    call Lx_ws
    PEEK r8d, 0
    PEEK r9d, 1
    cmp r8d, r9d                    # ++ / -- : prefix inc/dec (a primary)
    jne 1f
    cmp r8d, 45
    je Lu_pow
    cmp r8d, 43
    je Lu_pow
1:  cmp r8d, 33                     # !
    je Lu_not
    cmp r8d, 45                     # -
    je Lu_neg
    cmp r8d, 43                     # +
    je Lu_pos
    cmp r8d, 64                     # @
    je Lu_at
    cmp r8d, 40                     # ( — maybe a cast
    je Lu_paren
Lu_pow:
    call Lx_pow
    jmp Lu_out
Lu_not:
    inc r15
    call Lx_unary
    IF_SKIP Lu_null
    RES2ARG
    call _val_truthy
    BOOLZ dl, edx
    mov eax, V_BOOL
    xor ecx, ecx
    jmp Lu_out
Lu_neg:
    inc r15
    call Lx_unary
    IF_SKIP Lu_null
    RES2ARG
    mov ecx, V_INT                  # PHP compiles -x as x * -1
    mov r8, -1
    xor r9d, r9d
    call _val_mul
    jmp Lu_out
Lu_pos:
    inc r15
    call Lx_unary
    IF_SKIP Lu_null
    RES2ARG
    mov ecx, V_INT                  # and +x as x * 1
    mov r8d, 1
    xor r9d, r9d
    call _val_mul
    jmp Lu_out
Lu_at:
    inc r15
    call Lx_unary
    jmp Lu_out
Lu_paren:
    mov rbx, r15
    inc r15
    call Lx_ws
    call Lx_name
    test rdx, rdx
    jz Lu_restore
    mov r12, rax
    mov r13, rdx
    call Lx_ws
    PEEK r8d, 0
    cmp r8d, 41                     # )
    jne Lu_restore
    mov qword ptr [rbp + X22], 1
    IEQ_R12 "int"
    test rax, rax
    jnz Lu_cast
    IEQ_R12 "integer"
    test rax, rax
    jnz Lu_cast
    mov qword ptr [rbp + X22], 6
    IEQ_R12 "float"
    test rax, rax
    jnz Lu_cast
    IEQ_R12 "double"
    test rax, rax
    jnz Lu_cast
    mov qword ptr [rbp + X22], 2
    IEQ_R12 "string"
    test rax, rax
    jnz Lu_cast
    mov qword ptr [rbp + X22], 3
    IEQ_R12 "bool"
    test rax, rax
    jnz Lu_cast
    IEQ_R12 "boolean"
    test rax, rax
    jnz Lu_cast
    mov qword ptr [rbp + X22], 4
    IEQ_R12 "array"
    test rax, rax
    jnz Lu_cast
    mov qword ptr [rbp + X22], 5
    IEQ_R12 "object"
    test rax, rax
    jnz Lu_cast
Lu_restore:
    mov r15, rbx
    jmp Lu_pow
Lu_cast:
    inc r15                         # )
    call Lx_unary
    IF_SKIP Lu_null
    RES2ARG
    cmp qword ptr [rbp + X22], 1
    jne 6f
    call _val_to_int
    mov rdx, rax
    mov eax, V_INT
    xor ecx, ecx
    jmp Lu_out
6:  cmp qword ptr [rbp + X22], 6
    jne 1f
    call _val_to_float
    mov rdx, rax
    mov eax, V_FLOAT
    xor ecx, ecx
    jmp Lu_out
1:  cmp qword ptr [rbp + X22], 2
    jne 2f
    call _val_to_str
    mov rcx, rdx
    mov rdx, rax
    mov eax, V_STR
    jmp Lu_out
2:  cmp qword ptr [rbp + X22], 3
    jne 3f
    call _val_truthy
    BOOLNZ dl, edx
    mov eax, V_BOOL
    xor ecx, ecx
    jmp Lu_out
3:  cmp qword ptr [rbp + X22], 4
    jne 4f
    call Lx_to_array
    jmp Lu_out
4:  call Lx_to_object
    jmp Lu_out
Lu_deep:
    ERR "expression nested too deeply"
Lu_null:
    NULL3
Lu_out:
    dec qword ptr fs:[T_expr_depth]
    EPI

# a ** b — right-associative, binds tighter than unary minus on its left
Lx_pow:
    PRO
    call Lx_post
    SAVE3
    call Lx_ws
    PEEK r8d, 0
    cmp r8d, 42
    jne 9f
    PEEK r8d, 1
    cmp r8d, 42
    jne 9f
    PEEK r8d, 2
    cmp r8d, 61                     # **=
    je 9f
    add r15, 2
    call Lx_unary
    IF_SKIP 2f
    RES2B
    ARG3
    call _val_pow
    SAVE3
    jmp 9f
2:  CLR3
9:  LOAD3
    EPI

# postfix: [expr]  ->name  ?->name  ->name(args)
#   X22 = 1 if a ?-> raised the skip flag, X23 = this access is ?->,
#   X24..X26 = index value / property name
Lx_post:
    PRO
    call Lx_primary
    SAVE3
    mov qword ptr [rbp + X22], 0
1:  call Lx_ws
    PEEK r8d, 0
    cmp r8d, 91                     # [
    je 2f
    cmp r8d, 45                     # ->
    jne 11f
    PEEK r9d, 1
    cmp r9d, 62
    jne 9f
    add r15, 2
    mov qword ptr [rbp + X23], 0
    jmp 3f
11: cmp r8d, 63                     # ?->
    jne 9f
    PEEK r9d, 1
    cmp r9d, 45
    jne 9f
    PEEK r9d, 2
    cmp r9d, 62
    jne 9f
    add r15, 3
    mov qword ptr [rbp + X23], 1
    jmp 3f
2:  inc r15
    call Lx_or
    mov qword ptr [rbp + X24], rax
    mov qword ptr [rbp + X25], rdx
    mov qword ptr [rbp + X26], rcx
    mov edi, 93                     # ]
    call Lx_expect
    IF_SKIP 21f
    mov rcx, qword ptr [rbp + X24]
    mov r8, qword ptr [rbp + X25]
    mov r9, qword ptr [rbp + X26]
    ARG3
    call _val_index
    SAVE3
    jmp 1b
21: CLR3
    jmp 1b
3:  call Lx_ws
    call Lx_name
    test rdx, rdx
    jz 8f
    mov qword ptr [rbp + X24], rax
    mov qword ptr [rbp + X25], rdx
    cmp qword ptr [rbp + X23], 0
    je 4f
    IF_SKIP 4f
    cmp rbx, V_NULL
    jg 4f
    SKIP_ON                         # null?->… : the rest of the chain is null
    mov qword ptr [rbp + X22], 1
4:  call Lx_ws
    PEEK r8d, 0
    cmp r8d, 40                     # (
    jne 5f
    ARG3
    mov rcx, qword ptr [rbp + X24]
    mov r8, qword ptr [rbp + X25]
    call Lx_mcall
    SAVE3
    jmp 1b
5:  IF_SKIP 21b
    ARG3
    mov rcx, qword ptr [rbp + X24]
    mov r8, qword ptr [rbp + X25]
    call _val_prop
    SAVE3
    jmp 1b
8:  ERR "syntax error, expected a property name"
9:  cmp qword ptr [rbp + X22], 0
    je 91f
    SKIP_OFF
    CLR3
91: LOAD3
    EPI

# ===========================================================================
#  Primary expressions
# ===========================================================================
Lx_primary:
    push rbp
    mov rbp, rsp
    IF_ERR Lp_null
    call Lx_ws
    PEEK r8d, 0
    cmp r8d, 36                     # $
    je Lp_var
    lea r9d, [r8 - 48]
    cmp r9d, 9
    jbe Lp_num
    cmp r8d, 46                     # .5
    jne 1f
    PEEK r9d, 1
    sub r9d, 48
    cmp r9d, 9
    jbe Lp_num
1:  cmp r8d, 39                     # '
    je Lp_sq
    cmp r8d, 34                     # "
    je Lp_dq
    cmp r8d, 91                     # [
    je Lp_arr
    cmp r8d, 40                     # (
    je Lp_paren
    cmp r8d, 43                     # ++$v
    je Lp_inc
    cmp r8d, 45                     # --$v
    je Lp_inc
    cmp r8d, 92                     # \Name
    je Lp_name
    mov edi, r8d
    call Lx_isid0
    test rax, rax
    jnz Lp_name
    ERR "syntax error, unexpected token"
Lp_null:
    NULL3
    jmp Lp_ret
Lp_var:
    call Lx_var
    jmp Lp_ret
Lp_num:
    call Lx_num
    jmp Lp_ret
Lp_sq:
    call Lx_sq
    jmp Lp_ret
Lp_dq:
    call Lx_dq
    jmp Lp_ret
Lp_arr:
    mov edi, 93
    call Lx_arrlit
    jmp Lp_ret
Lp_paren:
    inc r15
    call Lx_or
    push rax
    push rdx
    push rcx
    sub rsp, 8
    mov edi, 41
    call Lx_expect
    add rsp, 8
    pop rcx
    pop rdx
    pop rax
    jmp Lp_ret
Lp_inc:
    PEEK r9d, 1
    cmp r9d, r8d
    jne 1f
    call Lx_preinc
    jmp Lp_ret
1:  ERR "syntax error, unexpected token"
    jmp Lp_null
Lp_name:
    call Lx_namex
Lp_ret:
    pop rbp
    ret

# $var — a read, or an assignment when an assignment operator follows the
# lvalue ($var then any [expr] [] ->name).
#   X22 = lvalue start, X23 = operator, X24 = lvalue end
Lx_var:
    PRO
    mov qword ptr [rbp + X22], r15  # lvalue start ('$')
    inc r15
    call Lx_name
    test rdx, rdx
    jz Lv_syntax
    mov rbx, rax
    mov r12, rdx
    call Lx_probe
    test rax, rax
    jnz Lv_assign
    IF_SKIP Lv_null
    mov rdi, rbx
    mov rsi, r12
    call Lx_readvar
    EPI
Lv_syntax:
    ERR "syntax error, expected a variable name"
Lv_null:
    NULL3
    EPI
Lv_assign:
    mov qword ptr [rbp + X23], rax  # operator
    mov qword ptr [rbp + X24], rdx  # lvalue end
    cmp rax, 10
    jae Lv_postinc
    IF_SKIP Lv_skip
    cmp qword ptr [rbp + X23], 9
    je Lv_coal
    call Lx_tern
    SAVE3
    cmp qword ptr [rbp + X23], 1
    je Lv_store
    mov rdi, qword ptr [rbp + X22]  # compound: current value op rhs
    mov rsi, qword ptr [rbp + X24]
    call Lx_eval_span
    RES2ARG
    mov rcx, rbx
    mov r8, r12
    mov r9, r13
    cmp qword ptr [rbp + X23], 2
    jne 1f
    call _val_add
    jmp 7f
1:  cmp qword ptr [rbp + X23], 3
    jne 2f
    call _val_sub
    jmp 7f
2:  cmp qword ptr [rbp + X23], 4
    jne 3f
    call _val_mul
    jmp 7f
3:  cmp qword ptr [rbp + X23], 5
    jne 4f
    call _val_div
    jmp 7f
4:  cmp qword ptr [rbp + X23], 6
    jne 5f
    call _val_concat
    jmp 7f
5:  cmp qword ptr [rbp + X23], 7
    jne 6f
    call _val_mod
    jmp 7f
6:  call _val_pow
7:  SAVE3
Lv_store:
    IF_ERR Lv_null
    mov rdi, qword ptr [rbp + X22]
    mov rsi, qword ptr [rbp + X24]
    mov rdx, rbx
    mov rcx, r12
    mov r8, r13
    call Lx_store_lv
    cmp rbx, V_UNDEF
    jne 8f
    jmp Lv_null
8:  LOAD3
    EPI
Lv_coal:
    mov rdi, qword ptr [rbp + X22]
    mov rsi, qword ptr [rbp + X24]
    call Lx_eval_span
    cmp rax, V_NULL
    jle 1f
    SAVE3
    SKIP_ON
    call Lx_tern
    SKIP_OFF
    LOAD3
    EPI
1:  call Lx_tern
    SAVE3
    jmp Lv_store
Lv_skip:
    call Lx_tern
    jmp Lv_null
Lv_postinc:                         # $lv++ / $lv-- : store new, yield old
    IF_SKIP Lv_null
    mov rdi, qword ptr [rbp + X22]
    mov rsi, qword ptr [rbp + X24]
    call Lx_eval_span
    SAVE3
    RES2ARG
    mov rcx, qword ptr [rbp + X23]
    call Lx_incdec
    IF_ERR Lv_null
    mov r8, rcx
    mov rcx, rdx
    mov rdx, rax
    mov rdi, qword ptr [rbp + X22]
    mov rsi, qword ptr [rbp + X24]
    call Lx_store_lv
    LOAD3
    EPI

# (t,a,b) Lx_preinc() — at "++" or "--" followed by an lvalue: store the
# new value and yield it.   X22 = lvalue start, X23 = op, X24 = lvalue end
Lx_preinc:
    PRO
    PEEK r8d, 0
    mov qword ptr [rbp + X23], 10
    cmp r8d, 43
    je 1f
    mov qword ptr [rbp + X23], 11
1:  add r15, 2
    call Lx_ws
    PEEK r8d, 0
    cmp r8d, 36
    jne 8f
    mov qword ptr [rbp + X22], r15  # lvalue start
    inc r15
    call Lx_name
    test rdx, rdx
    jz 8f
    call Lx_probe
    test rax, rax
    jnz 8f                          # ++$v = … / ++$v++
    mov qword ptr [rbp + X24], rdx
    mov r15, rdx                    # past the lvalue chain
    IF_SKIP 9f
    mov rdi, qword ptr [rbp + X22]
    mov rsi, qword ptr [rbp + X24]
    call Lx_eval_span
    RES2ARG
    mov rcx, qword ptr [rbp + X23]
    call Lx_incdec
    IF_ERR 9f
    SAVE3
    mov rdi, qword ptr [rbp + X22]
    mov rsi, qword ptr [rbp + X24]
    mov rdx, rbx
    mov rcx, r12
    mov r8, r13
    call Lx_store_lv
    LOAD3
    EPI
8:  ERR "syntax error, ++/-- needs a variable"
9:  NULL3
    EPI

# (t,a,b) Lx_incdec(t,a,b, op) — the value after ++ (op 10) or -- (op 11)
#   X23 = op
Lx_incdec:
    PRO
    mov qword ptr [rbp + X23], rcx
    cmp rdi, V_NULL
    jg 2f
    cmp rcx, 10                     # null++ = 1, null-- = null
    jne 1f
    mov eax, V_INT
    mov edx, 1
    xor ecx, ecx
    EPI
1:  NULL3
    EPI
2:  cmp rdi, V_BOOL                 # bools: no effect
    jne 3f
    mov rax, rdi
    mov rcx, rdx
    mov rdx, rsi
    EPI
3:  cmp rdi, V_INT
    je 5f
    cmp rdi, V_FLOAT
    je 5f
    cmp rdi, V_STR
    jne 7f
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, rsi
    mov rsi, r13
    call _val_is_numeric
    test rax, rax
    jz 6f
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
5:  mov ecx, V_INT
    mov r8d, 1
    xor r9d, r9d
    cmp qword ptr [rbp + X23], 10
    jne 51f
    call _val_add
    EPI
51: call _val_sub
    EPI
6:  ERR "Unsupported: string increment/decrement"
    jmp 8f
7:  ERR "Unsupported operand type for ++/--"
8:  NULL3
    EPI

# (op, lv_end) Lx_probe() — after "$name": scan an lvalue chain (skip mode)
# and an assignment operator. op: 0 none (cursor restored), 1 =, 2 +=, 3 -=,
# 4 *=, 5 /=, 6 .=, 7 %=, 8 **=, 9 ??=, 10 ++, 11 -- (operator consumed).
# With op 0, lv_end is still the end of the chain read.
Lx_probe:
    PRO
    mov rbx, r15
    mov r13, r15                    # lvalue end (until the chain is read)
    mov r12, qword ptr fs:[T_expr_skip]
    SKIP_ON
1:  call Lx_ws
    PEEK r8d, 0
    cmp r8d, 91                     # [
    jne 3f
    inc r15
    call Lx_ws
    PEEK r8d, 0
    cmp r8d, 93
    je 2f
    call Lx_or
    call Lx_ws
    PEEK r8d, 0
    cmp r8d, 93
    jne 8f
2:  inc r15
    jmp 1b
3:  cmp r8d, 45                     # ->name (not a method call)
    jne 4f
    PEEK r9d, 1
    cmp r9d, 62
    jne 4f
    add r15, 2
    call Lx_ws
    call Lx_name
    test rdx, rdx
    jz 8f
    call Lx_ws
    PEEK r8d, 0
    cmp r8d, 40
    je 8f
    jmp 1b
4:  mov r13, r15                    # lvalue end
    PEEK r8d, 0
    PEEK r9d, 1
    PEEK r10d, 2
    mov eax, 1                      # op
    mov ecx, 1                      # operator length
    cmp r8d, 61                     # '=' but not '==' / '=>'
    jne 41f
    cmp r9d, 61
    je 8f
    cmp r9d, 62
    je 8f
    jmp 7f
41: mov ecx, 2
    cmp r9d, 61
    jne 45f
    mov eax, 2
    cmp r8d, 43                     # +=
    je 7f
    mov eax, 3
    cmp r8d, 45                     # -=
    je 7f
    mov eax, 4
    cmp r8d, 42                     # *=
    je 7f
    mov eax, 5
    cmp r8d, 47                     # /=
    je 7f
    mov eax, 6
    cmp r8d, 46                     # .=
    je 7f
    mov eax, 7
    cmp r8d, 37                     # %=
    je 7f
    jmp 8f
45: cmp r8d, r9d                    # ++ / -- (postfix)
    jne 47f
    mov ecx, 2
    mov eax, 10
    cmp r8d, 43
    je 7f
    mov eax, 11
    cmp r8d, 45
    je 7f
47: cmp r10d, 61
    jne 8f
    mov ecx, 3
    mov eax, 8
    cmp r8d, 42                     # **=
    jne 46f
    cmp r9d, 42
    je 7f
46: mov eax, 9
    cmp r8d, 63                     # ??=
    jne 8f
    cmp r9d, 63
    je 7f
    jmp 8f
7:  add r15, rcx
    mov rdx, r13
    jmp 9f
8:  mov r15, rbx
    xor eax, eax
    mov rdx, r13
9:  mov qword ptr fs:[T_expr_skip], r12
    EPI

# (t,a,b) Lx_eval_span(start, end) — evaluate a source range (cursor kept)
Lx_eval_span:
    FULL
    mov r15, rdi
    mov r14, rsi
    call Lx_or
    cmp rax, V_UNDEF
    jne 1f
    NULL3
1:  FULLEPI

# void Lx_store_lv(start, end, t, a, b) — store through the lvalue written
# in [start, end): $v, then any [expr] [] ->name (cursor kept).
#   rbx/r12/r13 = value, X22/X23 = name or key, X24 = visible binding or key b,
#   X25 = slot being written
Lx_store_lv:
    FULL
    mov r15, rdi
    mov r14, rsi
    mov rbx, rdx
    mov r12, rcx
    mov r13, r8
    call Lx_ws
    PEEK r8d, 0
    cmp r8d, 36
    jne Ls_syntax
    inc r15
    call Lx_name
    test rdx, rdx
    jz Ls_syntax
    mov qword ptr [rbp + X22], rax
    mov qword ptr [rbp + X23], rdx
    mov rdi, rax
    mov rsi, rdx
    call _var_find
    mov qword ptr [rbp + X24], rax  # visible binding (maybe a parent frame's)
    mov rdi, qword ptr [rbp + X22]
    mov rsi, qword ptr [rbp + X23]
    call _var_slot
    mov qword ptr [rbp + X25], rax  # binding in the current frame
    test rax, rax
    jz Ls_full
    call Lx_ws
    cmp r15, r14
    jae Ls_final
    # writing into a parent's variable: start from a copy of its value
    mov rax, qword ptr [rbp + X24]
    test rax, rax
    jz Ls_loop
    cmp rax, qword ptr [rbp + X25]
    je Ls_loop
    mov rdi, qword ptr [rbp + X25]
    mov rsi, qword ptr [rax]
    mov rdx, qword ptr [rax + 8]
    mov rcx, qword ptr [rax + 16]
    call Lx_put
Ls_loop:
    call Lx_ws
    cmp r15, r14
    jae Ls_final
    IF_ERR Ls_out
    PEEK r8d, 0
    cmp r8d, 91                     # [
    je Ls_index
    cmp r8d, 45                     # ->
    jne Ls_syntax
    PEEK r9d, 1
    cmp r9d, 62
    jne Ls_syntax
    add r15, 2
    call Lx_ws
    call Lx_name
    test rdx, rdx
    jz Ls_syntax
    mov qword ptr [rbp + X22], rax
    mov qword ptr [rbp + X23], rdx
    mov rax, qword ptr [rbp + X25]
    cmp qword ptr [rax], V_ARRAY
    jne Ls_propbad
    mov rdi, qword ptr [rax + 8]
    test qword ptr [rdi + ARR_FLAGS], 1
    jz Ls_propbad                   # objects are handles: no copy-on-write
    mov esi, V_STR
    mov rdx, qword ptr [rbp + X22]
    mov rcx, qword ptr [rbp + X23]
    call _arr_slot
    mov qword ptr [rbp + X25], rax
    jmp Ls_loop
Ls_index:
    inc r15
    call Lx_ws
    PEEK r8d, 0
    cmp r8d, 93
    jne 2f
    inc r15                         # []
    mov rdi, qword ptr [rbp + X25]
    call Lx_vivify
    test rax, rax
    jz Ls_out
    mov rdi, rax
    call _arr_push
    mov qword ptr [rbp + X25], rax
    jmp Ls_loop
2:  call Lx_or
    mov qword ptr [rbp + X22], rax
    mov qword ptr [rbp + X23], rdx
    mov qword ptr [rbp + X24], rcx
    cmp rax, V_NULL
    jge 3f
    mov qword ptr [rbp + X22], V_NULL
3:  mov edi, 93
    call Lx_expect
    test rax, rax
    jz Ls_out
    mov rdi, qword ptr [rbp + X25]
    call Lx_vivify
    test rax, rax
    jz Ls_out
    mov rdi, rax
    mov rsi, qword ptr [rbp + X22]
    mov rdx, qword ptr [rbp + X23]
    mov rcx, qword ptr [rbp + X24]
    call _arr_slot
    mov qword ptr [rbp + X25], rax
    jmp Ls_loop
Ls_final:
    IF_ERR Ls_out
    mov rdi, qword ptr [rbp + X25]
    mov rsi, rbx
    mov rdx, r12
    mov rcx, r13
    call Lx_put
Ls_out:
    FULLEPI
Ls_syntax:
    ERR "syntax error in assignment target"
    jmp Ls_out
Ls_full:
    ERR "too many view variables"
    jmp Ls_out
Ls_propbad:
    ERR "Attempt to assign property on non-object"
    jmp Ls_out

# ARR* Lx_vivify(slot) — the array in a slot, ready to be written: cloned
# if shared (copy-on-write), created if the slot is null/false. 0 = error.
Lx_vivify:
    push rbx
    mov rbx, rdi
    mov r8, qword ptr [rbx]
    cmp r8, V_ARRAY
    jne 2f
    mov r9, qword ptr [rbx + 8]
    test qword ptr [r9 + ARR_FLAGS], 1
    jnz 6f
    mov rdi, rbx
    call _arr_cow
    jmp 9f
2:  cmp r8, V_NULL
    jle 3f
    cmp r8, V_BOOL
    jne 7f
    cmp qword ptr [rbx + 8], 0
    jne 7f
3:  mov edi, 4
    call _arr_new
    test rax, rax
    jz 9f
    mov qword ptr [rbx], V_ARRAY
    mov qword ptr [rbx + 8], rax
    mov qword ptr [rbx + 16], 0
    mov qword ptr [rax + ARR_OWNER], rbx
    jmp 9f
6:  ERR "Cannot use object of type stdClass as array"
    xor eax, eax
    jmp 9f
7:  ERR "Cannot use a scalar value as an array"
    xor eax, eax
9:  pop rbx
    ret

# number literal: decimal, 0x hex, 0b binary, 0o / leading-0 octal, '_'
# separators; floats 1.5 .5 1. 1e3 1_000.5 1E-3; an integer literal past
# int64 is a float (decimal: strtod; others: accumulated as a double)
#   rbx value, r12 base, r13 start; X22 int64 overflow, X23 the value as a
#   double (bits), X24 leading-0 octal (may still be a float), X25 ... with
#   an 8 or 9 in it
Lx_num:
    PRO
    mov r13, r15
    xor ebx, ebx
    mov r12d, 10
    mov qword ptr [rbp + X22], 0
    mov qword ptr [rbp + X23], 0
    mov qword ptr [rbp + X24], 0
    mov qword ptr [rbp + X25], 0
    PEEK r8d, 0
    cmp r8d, 48
    jne 2f
    PEEK r9d, 1
    mov r10d, r9d
    or r10d, 0x20
    cmp r10d, 120                   # x
    jne 11f
    mov r12d, 16
    add r15, 2
    jmp 2f
11: cmp r10d, 98                    # b
    jne 12f
    mov r12d, 2
    add r15, 2
    jmp 2f
12: cmp r10d, 111                   # o
    jne 13f
    mov r12d, 8
    add r15, 2
    jmp 2f
13: lea r10d, [r9 - 48]
    cmp r10d, 9
    ja 2f
    mov r12d, 8
    mov qword ptr [rbp + X24], 1
2:  PEEK r8d, 0
    cmp r8d, 95                     # _
    jne 3f
    inc r15
    jmp 2b
3:  lea r9d, [r8 - 48]
    cmp r9d, 9
    jbe 4f
    mov r9d, r8d
    or r9d, 0x20
    sub r9d, 87                     # a → 10
    cmp r9d, 10
    jb 5f
    cmp r9d, 35
    ja 5f
4:  cmp r9, r12
    jb 41f
    cmp qword ptr [rbp + X24], 0    # 08 / 09: only valid before . or e
    je 5f
    cmp r9d, 10
    jae 5f
    mov qword ptr [rbp + X25], 1
    inc r15
    jmp 2b
41: mov rax, rbx                    # value * base + digit, unsigned
    mul r12
    add rax, r9
    adc rdx, 0
    test rdx, rdx
    jnz 43f
    test rax, rax
    jns 42f                         # still below 2^63
43: mov qword ptr [rbp + X22], 1
42: mov rbx, rax
    cvtsi2sd xmm1, r12              # double = double * base + digit
    movq xmm0, qword ptr [rbp + X23]
    mulsd xmm0, xmm1
    cvtsi2sd xmm1, r9
    addsd xmm0, xmm1
    movq qword ptr [rbp + X23], xmm0
    inc r15
    jmp 2b
5:  cmp r12, 10                     # . or e: a float (decimal / leading 0)
    je 51f
    cmp qword ptr [rbp + X24], 0
    je 7f
51: PEEK r8d, 0
    cmp r8d, 46                     # .
    jne 54f
    PEEK r9d, 1
    lea r10d, [r9 - 48]
    cmp r10d, 9
    jbe 52f
    cmp r9d, 46                     # "1." — unless a name, string or
    je 7f                           # variable follows (concatenation)
    cmp r9d, 36
    je 7f
    cmp r9d, 39
    je 7f
    cmp r9d, 34
    je 7f
    cmp r9d, 95
    je 7f
    mov r10d, r9d
    or r10d, 0x20
    cmp r10d, 101                   # "1.e3" is a float
    jne 521f
    PEEK eax, 2
    cmp eax, 43
    je 522f
    cmp eax, 45
    jne 523f
522: PEEK eax, 3
523: sub eax, 48
    cmp eax, 9
    jbe 52f
521: sub r10d, 97
    cmp r10d, 25
    jbe 7f
    cmp r9d, 127
    ja 7f
52: inc r15
53: PEEK r8d, 0                     # fraction digits
    cmp r8d, 95
    je 531f
    lea r9d, [r8 - 48]
    cmp r9d, 9
    ja 54f
531: inc r15
    jmp 53b
54: or r8d, 0x20                    # exponent
    cmp r8d, 101
    jne 56f
    PEEK r9d, 1
    mov ecx, 1
    cmp r9d, 43
    je 541f
    cmp r9d, 45
    jne 542f
541: PEEK r9d, 2
    mov ecx, 2
542: sub r9d, 48
    cmp r9d, 9
    ja 56f
    add r15, rcx
55: PEEK r8d, 0
    cmp r8d, 95
    je 551f
    lea r9d, [r8 - 48]
    cmp r9d, 9
    ja 56f
551: inc r15
    jmp 55b
56: mov r10, r13                    # a '.' or 'e' in the token: a float
57: cmp r10, r15
    jae 7f
    movzx eax, byte ptr [r10]
    inc r10
    cmp eax, 46
    je 60f
    or eax, 0x20
    cmp eax, 101
    je 60f
    jmp 57b
60: mov rdi, r15                    # strtod on the digits without '_'
    sub rdi, r13
    inc rdi
    call _arena_alloc
    test rax, rax
    jz 8f
    mov r9, rax
    mov r10, r13
61: cmp r10, r15
    jae 62f
    movzx ecx, byte ptr [r10]
    inc r10
    cmp ecx, 95
    je 61b
    mov byte ptr [r9], cl
    inc r9
    jmp 61b
62: mov rdi, rax
    mov rsi, r9
    sub rsi, rax
    call _flt_strtod
    mov rdx, rax
    mov eax, V_FLOAT
    xor ecx, ecx
    EPI
7:  cmp qword ptr [rbp + X25], 0    # octal with a stray 8 / 9
    je 71f
    ERR "Invalid numeric literal"
    jmp 8f
71: cmp qword ptr [rbp + X22], 0
    je 8f
    cmp r12, 10
    je 60b
    mov eax, V_FLOAT                # past int64 in hex / octal / binary
    mov rdx, qword ptr [rbp + X23]
    xor ecx, ecx
    EPI
8:  mov eax, V_INT
    mov rdx, rbx
    xor ecx, ecx
    EPI

# '…' — escapes \' and \\ only
#   rbx = start, r12 = length, r13 = saw an escape
Lx_sq:
    PRO
    inc r15
    mov rbx, r15
    xor r13d, r13d
1:  cmp r15, r14
    jae 8f
    movzx r8d, byte ptr [r15]
    cmp r8d, 39
    je 3f
    cmp r8d, 92
    jne 2f
    PEEK r9d, 1
    cmp r9d, 39
    je 15f
    cmp r9d, 92
    jne 2f
15: mov r13d, 1
    add r15, 2
    jmp 1b
2:  inc r15
    jmp 1b
3:  mov r12, r15
    sub r12, rbx
    inc r15
    IF_SKIP 9f
    test r13, r13
    jnz 4f
    mov eax, V_STR
    mov rdx, rbx
    mov rcx, r12
    EPI
4:  mov rdi, r12
    call _arena_alloc
    test rax, rax
    jz 7f
    mov r8, rax                     # base
    mov r9, rax                     # write
    mov r10, rbx                    # read
    lea r11, [rbx + r12]            # end
5:  cmp r10, r11
    jae 6f
    movzx edx, byte ptr [r10]
    inc r10
    cmp edx, 92
    jne 55f
    cmp r10, r11
    jae 55f
    movzx ecx, byte ptr [r10]
    cmp ecx, 39
    je 54f
    cmp ecx, 92
    jne 55f
54: mov edx, ecx
    inc r10
55: mov byte ptr [r9], dl
    inc r9
    jmp 5b
6:  mov eax, V_STR
    mov rdx, r8
    mov rcx, r9
    sub rcx, r8
    EPI
7:  ERR "out of memory"
    jmp 9f
8:  ERR "syntax error, unterminated string"
9:  NULL3
    EPI

# "…" — escapes and interpolation. While building, the cursor walks the
# string contents (r14 = closing quote) so {$expr} can use the parser.
#   rbx segment start, r12 write ptr, r13/[X22] result so far,
#   X23 resume, X24 end, X25/X26 temporaries
.macro DQ_APPEND                    # append (rax ptr, rdx len) to r13/[X22]
    test rdx, rdx
    jz Lda1_\@
    cmp qword ptr [rbp + X22], 0
    jne Lda0_\@
    mov r13, rax
    mov qword ptr [rbp + X22], rdx
    jmp Lda1_\@
Lda0_\@:
    mov r8, rax
    mov r9, rdx
    mov ecx, V_STR
    mov edi, V_STR
    mov rsi, r13
    mov rdx, qword ptr [rbp + X22]
    call _val_concat
    mov r13, rdx
    mov qword ptr [rbp + X22], rcx
Lda1_\@:
.endm

.macro DQ_FLUSH
    mov rax, rbx
    mov rdx, r12
    sub rdx, rbx
    mov rbx, r12
    DQ_APPEND
.endm

Lx_dq:
    PRO
    inc r15
    mov rbx, r15
    xor r13d, r13d                  # saw \ or $ ?
1:  cmp r15, r14
    jae Ldq_unterm
    movzx r8d, byte ptr [r15]
    cmp r8d, 34
    je 3f
    cmp r8d, 92
    jne 2f
    mov r13d, 1
    add r15, 2
    jmp 1b
2:  cmp r8d, 36
    jne 21f
    mov r13d, 1
21: inc r15
    jmp 1b
3:  mov r12, r15                    # closing quote
    inc r15
    IF_SKIP Ldq_null
    test r13, r13
    jnz 4f
    mov eax, V_STR
    mov rdx, rbx
    mov rcx, r12
    sub rcx, rbx
    EPI
4:  mov qword ptr [rbp + X23], r15
    mov qword ptr [rbp + X24], r14
    mov r15, rbx
    mov r14, r12
    mov rdi, r12
    sub rdi, rbx
    inc rdi
    call _arena_alloc
    test rax, rax
    jz Ldq_oom
    mov rbx, rax
    mov r12, rax
    mov r13, rax
    mov qword ptr [rbp + X22], 0
Ldq_loop:
    cmp r15, r14
    jae Ldq_done
    movzx r8d, byte ptr [r15]
    cmp r8d, 92
    je Ldq_esc
    cmp r8d, 36
    je Ldq_dollar
    cmp r8d, 123                    # {$
    je Ldq_brace
Ldq_lit:
    mov byte ptr [r12], r8b
    inc r12
    inc r15
    jmp Ldq_loop
Ldq_brace:
    PEEK r9d, 1
    cmp r9d, 36
    jne Ldq_lit
    DQ_FLUSH
    inc r15
    call Lx_or
    RES2ARG
    call _val_to_str
    mov qword ptr [rbp + X25], rax
    mov qword ptr [rbp + X26], rdx
    mov edi, 125                    # }
    call Lx_expect
    mov rax, qword ptr [rbp + X25]
    mov rdx, qword ptr [rbp + X26]
    DQ_APPEND
    jmp Ldq_loop
Ldq_dollar:
    PEEK edi, 1
    call Lx_isid0
    mov r8d, 36
    test rax, rax
    jz Ldq_lit
    DQ_FLUSH
    call Lx_dq_var
    RES2ARG
    call _val_to_str
    DQ_APPEND
    jmp Ldq_loop
# escapes: r9d = char after '\', r10d = byte/codepoint being built,
# edx = digit value, rcx = digit count, rsi = rewind point
Ldq_esc:
    PEEK r9d, 1
    mov r10d, 10
    cmp r9d, 110                    # n
    je 2f
    mov r10d, 9
    cmp r9d, 116                    # t
    je 2f
    mov r10d, 13
    cmp r9d, 114                    # r
    je 2f
    mov r10d, 11
    cmp r9d, 118                    # v
    je 2f
    mov r10d, 27
    cmp r9d, 101                    # e
    je 2f
    mov r10d, 12
    cmp r9d, 102                    # f
    je 2f
    mov r10d, 92
    cmp r9d, 92
    je 2f
    mov r10d, 36
    cmp r9d, 36
    je 2f
    mov r10d, 34
    cmp r9d, 34
    je 2f
    cmp r9d, 120                    # \xHH
    je 4f
    cmp r9d, 117                    # \u{hex}
    je 5f
    lea edx, [r9 - 48]              # \ooo
    cmp edx, 7
    jbe 3f
1:  mov r8d, 92                     # unknown: keep the backslash
    jmp Ldq_lit
2:  mov byte ptr [r12], r10b
    inc r12
    add r15, 2
    jmp Ldq_loop
3:  inc r15
    xor r10d, r10d
    xor ecx, ecx
31: cmp rcx, 3
    jae 32f
    PEEK r9d, 0
    lea edx, [r9 - 48]
    cmp edx, 7
    ja 32f
    shl r10d, 3
    add r10d, edx
    inc r15
    inc rcx
    jmp 31b
32: mov byte ptr [r12], r10b
    inc r12
    jmp Ldq_loop
4:  PEEK r9d, 2
    call Ldq_hexval
    cmp edx, 15
    ja 1b
    add r15, 2
    xor r10d, r10d
    xor ecx, ecx
41: cmp rcx, 2
    jae 42f
    PEEK r9d, 0
    call Ldq_hexval
    cmp edx, 15
    ja 42f
    shl r10d, 4
    add r10d, edx
    inc r15
    inc rcx
    jmp 41b
42: mov byte ptr [r12], r10b
    inc r12
    jmp Ldq_loop
5:  PEEK r9d, 2
    cmp r9d, 123
    jne 1b
    mov rsi, r15                    # to rewind on a malformed escape
    add r15, 3
    xor r10d, r10d
    xor ecx, ecx
51: PEEK r9d, 0
    cmp r9d, 125
    je 52f
    call Ldq_hexval
    cmp edx, 15
    ja 59f
    shl r10d, 4
    add r10d, edx
    inc r15
    inc rcx
    cmp rcx, 6
    ja 59f
    jmp 51b
52: test rcx, rcx
    jz 59f
    inc r15                         # }
    cmp r10d, 0x110000
    jae 59f
    cmp r10d, 0x80                  # UTF-8 encode
    jae 53f
    mov byte ptr [r12], r10b
    inc r12
    jmp Ldq_loop
53: cmp r10d, 0x800
    jae 54f
    mov edx, r10d
    shr edx, 6
    or edx, 0xc0
    mov byte ptr [r12], dl
    inc r12
    jmp 57f
54: cmp r10d, 0x10000
    jae 55f
    mov edx, r10d
    shr edx, 12
    or edx, 0xe0
    mov byte ptr [r12], dl
    inc r12
    jmp 56f
55: mov edx, r10d
    shr edx, 18
    or edx, 0xf0
    mov byte ptr [r12], dl
    inc r12
    mov edx, r10d
    shr edx, 12
    and edx, 0x3f
    or edx, 0x80
    mov byte ptr [r12], dl
    inc r12
56: mov edx, r10d
    shr edx, 6
    and edx, 0x3f
    or edx, 0x80
    mov byte ptr [r12], dl
    inc r12
57: mov edx, r10d
    and edx, 0x3f
    or edx, 0x80
    mov byte ptr [r12], dl
    inc r12
    jmp Ldq_loop
59: mov r15, rsi
    ERR "Invalid UTF-8 codepoint escape sequence"
    jmp Ldq_done
Ldq_done:
    DQ_FLUSH
    mov r15, qword ptr [rbp + X23]
    mov r14, qword ptr [rbp + X24]
    mov eax, V_STR
    mov rdx, r13
    mov rcx, qword ptr [rbp + X22]
    EPI
Ldq_oom:
    mov r15, qword ptr [rbp + X23]
    mov r14, qword ptr [rbp + X24]
    ERR "out of memory"
    jmp Ldq_null
Ldq_unterm:
    ERR "syntax error, unterminated string"
Ldq_null:
    NULL3
    EPI

# edx = hex value of r9d, or > 15 (leaf, clobbers edx only)
Ldq_hexval:
    lea edx, [r9 - 48]
    cmp edx, 9
    jbe 1f
    mov edx, r9d
    or edx, 0x20
    sub edx, 87
    cmp edx, 10
    jae 1f
    mov edx, 99
1:  ret

# (t,a,b) Lx_dq_var() — simple interpolation at '$': $name, $name[key],
# $name->prop. key: digits, -digits, bare word, or $var.
#   X22 = negative flag, then X22..X24 = key value
Lx_dq_var:
    PRO
    inc r15
    call Lx_name
    mov rdi, rax
    mov rsi, rdx
    call Lx_readvar
    SAVE3
    PEEK r8d, 0
    cmp r8d, 91
    je 2f
    cmp r8d, 45
    jne 9f
    PEEK r8d, 1
    cmp r8d, 62
    jne 9f
    PEEK edi, 2
    call Lx_isid0
    test rax, rax
    jz 9f
    add r15, 2
    call Lx_name
    mov rcx, rax
    mov r8, rdx
    ARG3
    call _val_prop
    SAVE3
    jmp 9f
2:  inc r15
    PEEK r8d, 0
    cmp r8d, 36
    jne 3f
    inc r15
    call Lx_name
    mov rdi, rax
    mov rsi, rdx
    call Lx_readvar
    jmp 6f
3:  mov qword ptr [rbp + X22], 0    # negative?
    cmp r8d, 45
    jne 31f
    mov qword ptr [rbp + X22], 1
    inc r15
    PEEK r8d, 0
31: lea r9d, [r8 - 48]
    cmp r9d, 9
    ja 5f
    xor eax, eax
4:  PEEK r8d, 0
    lea r9d, [r8 - 48]
    cmp r9d, 9
    ja 41f
    imul rax, rax, 10
    add rax, r9
    inc r15
    jmp 4b
41: cmp qword ptr [rbp + X22], 0
    je 42f
    neg rax
42: mov rdx, rax
    mov eax, V_INT
    xor ecx, ecx
    jmp 6f
5:  call Lx_name
    test rdx, rdx
    jz 8f
    mov rcx, rdx
    mov rdx, rax
    mov eax, V_STR
6:  mov qword ptr [rbp + X22], rax
    mov qword ptr [rbp + X23], rdx
    mov qword ptr [rbp + X24], rcx
    PEEK r8d, 0
    cmp r8d, 93
    jne 8f
    inc r15
    mov rcx, qword ptr [rbp + X22]
    mov r8, qword ptr [rbp + X23]
    mov r9, qword ptr [rbp + X24]
    ARG3
    call _val_index
    SAVE3
    jmp 9f
8:  ERR "syntax error in string interpolation"
9:  LOAD3
    EPI

# [ … ] or array( … ): cursor at the opening bracket; edi = closing char
#   rbx = closing char, r12 = ARR* (0 while skipping),
#   r13/X22/X23 = key or value, X24..X26 = value after =>
Lx_arrlit:
    PRO
    mov ebx, edi
    inc r15
    xor r12d, r12d
    IF_SKIP 1f
    mov edi, 4
    call _arr_new
    mov r12, rax
1:  call Lx_ws
    PEEK r8d, 0
    cmp r8d, ebx
    je 8f
    call Lx_or
    mov r13, rax
    mov qword ptr [rbp + X22], rdx
    mov qword ptr [rbp + X23], rcx
    call Lx_ws
    PEEK r8d, 0
    cmp r8d, 61                     # =>
    jne 4f
    PEEK r8d, 1
    cmp r8d, 62
    jne 4f
    add r15, 2
    call Lx_or
    mov qword ptr [rbp + X24], rax
    mov qword ptr [rbp + X25], rdx
    mov qword ptr [rbp + X26], rcx
    test r12, r12
    jz 5f
    cmp r13, V_NULL
    jge 3f
    mov r13d, V_NULL
3:  mov rdi, r12
    mov rsi, r13
    mov rdx, qword ptr [rbp + X22]
    mov rcx, qword ptr [rbp + X23]
    call _arr_slot
    mov rdi, rax
    mov rsi, qword ptr [rbp + X24]
    mov rdx, qword ptr [rbp + X25]
    mov rcx, qword ptr [rbp + X26]
    call Lx_put
    jmp 5f
4:  test r12, r12
    jz 5f
    mov rdi, r12
    call _arr_push
    mov rdi, rax
    mov rsi, r13
    mov rdx, qword ptr [rbp + X22]
    mov rcx, qword ptr [rbp + X23]
    call Lx_put
5:  call Lx_ws
    PEEK r8d, 0
    cmp r8d, 44                     # ,
    jne 6f
    inc r15
    jmp 1b
6:  cmp r8d, ebx
    je 8f
    ERR "syntax error in array literal"
    jmp 9f
8:  inc r15
9:  test r12, r12
    jz 91f
    mov eax, V_ARRAY
    mov rdx, r12
    xor ecx, ecx
    EPI
91: NULL3
    EPI

# names: true/false/null, constants, isset/empty/array(…), function calls,
# Class::method(…) (namespace prefixes are dropped: \Illuminate\Support\Str → Str)
#   rbx/r12 = name (ptr, len)
Lx_namex:
    PRO
    call Lx_qname
    lea r8, [rax + rdx]
    mov rbx, rax
1:  cmp rax, r8                     # strip up to the last '\'
    jae 2f
    movzx r9d, byte ptr [rax]
    inc rax
    cmp r9d, 92
    jne 1b
    mov rbx, rax
    jmp 1b
2:  mov r12, r8
    sub r12, rbx
    test r12, r12
    jz Ln_syntax
    PEEK r8d, 0
    cmp r8d, 58                     # Class::method
    jne 3f
    PEEK r8d, 1
    cmp r8d, 58
    jne 3f
    add r15, 2
    call Lx_name
    test rdx, rdx
    jz Ln_syntax
    lea r12, [rax + rdx]
    sub r12, rbx
    call Lx_ws
    PEEK r8d, 0
    cmp r8d, 40
    je Ln_call
    ERR "class constants are not supported"
    jmp Ln_null
3:  call Lx_ws
    PEEK r8d, 0
    cmp r8d, 40
    je Ln_callish
    IEQ_RBX "true"
    test rax, rax
    jz 4f
    mov edx, 1
    jmp Ln_bool
4:  IEQ_RBX "false"
    test rax, rax
    jz 5f
    xor edx, edx
    jmp Ln_bool
5:  IEQ_RBX "null"
    test rax, rax
    jnz Ln_null
    IEQ_RBX "php_eol"
    test rax, rax
    jz 6f
    mov eax, V_STR
    lea rdx, [rip + l_x_eol]
    mov ecx, 1
    EPI
6:  IEQ_RBX "php_int_max"
    test rax, rax
    jz 7f
    mov rdx, 0x7fffffffffffffff
    jmp Ln_int
7:  xor r13d, r13d
    IEQ_RBX "str_pad_left"
    test rax, rax
    jnz 71f
    mov r13d, 1
    IEQ_RBX "str_pad_right"
    test rax, rax
    jnz 71f
    mov r13d, 2
    IEQ_RBX "str_pad_both"
    test rax, rax
    jnz 71f
    LA r13, l_x_consts
72: mov rdx, qword ptr [r13]
    test rdx, rdx
    jz 73f
    mov rdi, rbx
    mov rsi, r12
    call Lx_ieq
    test rax, rax
    jnz 74f
    add r13, 24
    jmp 72b
74: mov rax, qword ptr [r13 + 8]
    mov rdx, qword ptr [r13 + 16]
    xor ecx, ecx
    EPI
73: ERR "Undefined constant"
    jmp Ln_null
71: mov rdx, r13
Ln_int:
    mov eax, V_INT
    xor ecx, ecx
    EPI
Ln_bool:
    mov eax, V_BOOL
    xor ecx, ecx
    EPI
Ln_callish:
    IEQ_RBX "isset"
    test rax, rax
    jz 1f
    call Lx_isset
    EPI
1:  IEQ_RBX "empty"
    test rax, rax
    jz 2f
    call Lx_empty
    EPI
2:  IEQ_RBX "array"
    test rax, rax
    jz Ln_call
    mov edi, 41
    call Lx_arrlit
    EPI
Ln_call:
    mov rdi, rbx
    mov rsi, r12
    call Lx_fcall
    EPI
Ln_syntax:
    ERR "syntax error, unexpected token"
Ln_null:
    NULL3
    EPI

# isset(a, b, …) — true when every argument is set and not null
Lx_isset:
    PRO
    inc r15
    mov ebx, 1
1:  call Lx_or
    cmp rax, V_NULL
    jg 2f
    xor ebx, ebx
2:  call Lx_ws
    PEEK r8d, 0
    cmp r8d, 44
    jne 3f
    inc r15
    call Lx_ws
    PEEK r8d, 0
    cmp r8d, 41
    je 8f
    jmp 1b
3:  cmp r8d, 41
    je 8f
    ERR "syntax error in isset()"
    jmp 9f
8:  inc r15
9:  IF_SKIP 91f
    mov eax, V_BOOL
    mov rdx, rbx
    xor ecx, ecx
    EPI
91: NULL3
    EPI

# empty(x)
Lx_empty:
    PRO
    inc r15
    call Lx_or
    SAVE3
    mov edi, 41
    call Lx_expect
    IF_SKIP 9f
    ARG3
    call _val_truthy
    BOOLZ dl, edx
    mov eax, V_BOOL
    xor ecx, ecx
    EPI
9:  NULL3
    EPI

# argc Lx_args(argv) — parse "( a, b, … )" into consecutive slots
Lx_args:
    PRO
    mov rbx, rdi
    xor r12d, r12d
    inc r15
    call Lx_ws
    PEEK r8d, 0
    cmp r8d, 41
    je 8f
1:  call Lx_or
    IF_SKIP 2f
    cmp r12, MAX_ARGS
    jae 15f
    imul rdi, r12, SLOT_SIZE
    add rdi, rbx
    mov rsi, rax
    call Lx_put
    jmp 2f
15: ERR "too many arguments"
2:  inc r12
    call Lx_ws
    PEEK r8d, 0
    cmp r8d, 44
    jne 3f
    inc r15
    call Lx_ws
    PEEK r8d, 0
    cmp r8d, 41
    je 8f
    jmp 1b
3:  cmp r8d, 41
    je 8f
    ERR "syntax error in argument list"
    jmp 9f
8:  inc r15
9:  mov rax, r12
    cmp rax, MAX_ARGS
    jbe 91f
    mov eax, MAX_ARGS
91: EPI

# (t,a,b) Lx_fcall(name_ptr, name_len) — cursor at '('
Lx_fcall:
    PRO
    sub rsp, MAX_ARGS * SLOT_SIZE
    mov rbx, rdi
    mov r12, rsi
    mov rdi, rsp
    call Lx_args
    mov r13, rax
    IF_SKIP 9f
    IF_ERR 9f
    mov rdi, rbx
    mov rsi, r12
    mov rdx, rsp
    mov rcx, r13
    call _call_function
    jmp 10f
9:  NULL3
10: EPI

# (t,a,b) Lx_mcall(t,a,b receiver, name_ptr, name_len) — cursor at '('
Lx_mcall:
    PRO
    sub rsp, MAX_ARGS * SLOT_SIZE + 32
    mov rbx, rcx
    mov r12, r8
    mov rcx, rdx
    mov rdx, rsi
    mov rsi, rdi
    mov rdi, rsp
    call Lx_put                     # receiver slot at [rsp]
    lea rdi, [rsp + 32]
    call Lx_args
    mov r13, rax
    IF_SKIP 9f
    IF_ERR 9f
    mov rdi, rsp
    mov rsi, rbx
    mov rdx, r12
    lea rcx, [rsp + 32]
    mov r8, r13
    call _call_method
    jmp 10f
9:  NULL3
10: EPI

# (array) cast
Lx_to_array:
    PRO
    cmp rdi, V_ARRAY
    jne 2f
    test qword ptr [rsi + ARR_FLAGS], 1
    jnz 1f
    mov rax, rdi                    # already a plain array
    mov rcx, rdx
    mov rdx, rsi
    EPI
1:  mov rdi, rsi
    call _arr_clone
    and qword ptr [rax + ARR_FLAGS], -2
    mov rdx, rax
    jmp 8f
2:  mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov edi, 1
    call _arr_new
    mov qword ptr [rbp + X22], rax
    cmp rbx, V_NULL
    jle 7f
    mov rdi, rax
    call _arr_push
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r12
    mov rcx, r13
    call Lx_put
7:  mov rdx, qword ptr [rbp + X22]
8:  mov eax, V_ARRAY
    xor ecx, ecx
    EPI

# (object) cast — a stdClass is an array with ARRF_OBJECT
Lx_to_object:
    PRO
    cmp rdi, V_ARRAY
    jne 2f
    test qword ptr [rsi + ARR_FLAGS], 1
    jz 1f
    mov rax, rdi                    # already an object
    mov rcx, rdx
    mov rdx, rsi
    EPI
1:  mov rdi, rsi
    call _arr_clone
    jmp 6f
2:  mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov edi, 1
    call _arr_new
    mov qword ptr [rbp + X22], rax
    cmp rbx, V_NULL
    jle 5f
    mov rdi, rax
    mov esi, V_STR
    lea rdx, [rip + l_x_scalar]
    mov ecx, 6
    call _arr_slot
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r12
    mov rcx, r13
    call Lx_put
5:  mov rax, qword ptr [rbp + X22]
6:  or qword ptr [rax + ARR_FLAGS], ARRF_OBJECT
    mov rdx, rax
    mov eax, V_ARRAY
    xor ecx, ecx
    EPI

# ===========================================================================
#  Operator matchers and handlers
# ===========================================================================
Lm_or:
    LSTR rdi, "or"
    jmp Lx_kw

Lm_andkw:
    LSTR rdi, "and"
    jmp Lx_kw

Lm_oror:
    push rbp
    call Lx_ws
    LSTR rdi, "||"
    call Lx_at
    test rax, rax
    jz 9f
    add r15, 2
9:  pop rbp
    ret

Lm_andand:
    push rbp
    call Lx_ws
    LSTR rdi, "&&"
    call Lx_at
    test rax, rax
    jz 9f
    add r15, 2
9:  pop rbp
    ret

Lm_eq:
    push rbp
    call Lx_ws
    OPM "===", 3, Lo_id
    OPM "!==", 3, Lo_nid
    OPM "==", 2, Lo_eq
    OPM "!=", 2, Lo_ne
    OPM "<=>", 3, Lo_cmp
    OPM "<>", 2, Lo_ne
8:  xor eax, eax
9:  pop rbp
    ret

Lm_rel:
    push rbp
    call Lx_ws
    OPX "<=>"
    OPX "<>"
    OPX "<<"
    OPM "<=", 2, Lo_le
    OPM "<", 1, Lo_lt
    OPX ">>"
    OPM ">=", 2, Lo_ge
    OPM ">", 1, Lo_gt
8:  xor eax, eax
9:  pop rbp
    ret

Lm_cat:
    push rbp
    call Lx_ws
    OPX ".="
    OPX ".."
    OPM ".", 1, Lo_concat
8:  xor eax, eax
9:  pop rbp
    ret

Lm_add:
    push rbp
    call Lx_ws
    OPX "++"
    OPX "+="
    OPM "+", 1, Lo_add
    OPX "--"
    OPX "-="
    OPX "->"
    OPM "-", 1, Lo_sub
8:  xor eax, eax
9:  pop rbp
    ret

Lm_mul:
    push rbp
    call Lx_ws
    OPX "**"
    OPX "*="
    OPM "*", 1, Lo_mul
    OPX "/="
    OPM "/", 1, Lo_div
    OPX "%="
    OPM "%", 1, Lo_mod
8:  xor eax, eax
9:  pop rbp
    ret

Lo_add:    jmp _val_add
Lo_sub:    jmp _val_sub
Lo_mul:    jmp _val_mul
Lo_div:    jmp _val_div
Lo_mod:    jmp _val_mod
Lo_concat: jmp _val_concat

Lo_eq:
    push rbp
    call _val_loose_eq
    jmp Lo_bool
Lo_ne:
    push rbp
    call _val_loose_eq
    BOOLZ al, eax
    jmp Lo_bool
Lo_id:
    push rbp
    call _val_strict_eq
    jmp Lo_bool
Lo_nid:
    push rbp
    call _val_strict_eq
    BOOLZ al, eax
    jmp Lo_bool
Lo_cmp:
    push rbp
    call _val_compare
    movsxd rdx, eax
    mov eax, V_INT
    xor ecx, ecx
    pop rbp
    ret
# leaf: (rdi, rsi, rdx) <-> (rcx, r8, r9)
Lo_swap:
    xchg rdi, rcx
    xchg rsi, r8
    xchg rdx, r9
    ret
Lo_lt:
    push rbp
    call _val_compare
    cmp eax, 0
    setl al
    movzx eax, al
    jmp Lo_bool
Lo_le:
    push rbp
    call _val_compare
    cmp eax, 0
    setle al
    movzx eax, al
    jmp Lo_bool
Lo_gt:                              # a > b is b < a (PHP swaps the operands)
    push rbp
    call Lo_swap
    call _val_compare
    cmp eax, 0
    setl al
    movzx eax, al
    jmp Lo_bool
Lo_ge:
    push rbp
    call Lo_swap
    call _val_compare
    cmp eax, 0
    setle al
    movzx eax, al
Lo_bool:
    test rax, rax
    setne dl
    movzx edx, dl
    mov eax, V_BOOL
    xor ecx, ecx
    pop rbp
    ret
