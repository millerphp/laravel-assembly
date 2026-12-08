# ============================================================================
#  Illuminate\View components — <x-name> tags, slots, the attribute bag,
#  @props and @aware. Called by the renderer (Blade.x86_64.s) whenever a '<'
#  starts a component tag. Contract: framework/View/ENGINE.md (components)
#  x86-64 port of Components.arm64.s.
#
#    <x-alert type="error" :message="$msg" required/>   anonymous component
#    <x-card> ... <x-slot:header class="b">..</x-slot:header> ... </x-card>
#    <x-form.input/>  (components/form/input, or form/input/index)
#    <x-dynamic-component :component="$name" ... />
#    <x-greeting name="Ada"/>   a class component (app/View/components.s)
#
#  Blade compiles a component tag into PHP that resolves the attributes in
#  the parent's scope, buffers the tag's body (the default slot, with named
#  <x-slot>s captured separately), then renders the component's view in an
#  isolated scope. This file does the same, directly.
#
#  Register use: the arm64 x19..x23 live in rbx, r12..r15; x24..x28 live in
#  the frame at [rbp + L24] .. [rbp + L28] (ENTER >= 32); the arm64 "sub sp"
#  scratch is at [rsp + k] above those (ENTER 32 + scratch size).
# ============================================================================
.include "laravel.inc"

# _ctag — the tag found by _comp_tag_at
.equ TG_KIND,  0
.equ TG_NAME,  8                    # after "x-" / "x:"
.equ TG_NLEN,  16
.equ TG_ATTRS, 24                   # the raw attribute text
.equ TG_ALEN,  32
.equ TG_AFTER, 40                   # first byte after the '>'
.equ TG_SIZE,  48

.equ TK_NONE,       0
.equ TK_OPEN,       1               # <x-name ...>
.equ TK_SELF,       2               # <x-name ... />
.equ TK_CLOSE,      3               # </x-name>
.equ TK_SLOT,       4               # <x-slot ...> / <x-slot:name ...>
.equ TK_SLOT_CLOSE, 5               # </x-slot...>

# a parsed attribute (_comp_parse_attrs)
.equ AT_NAME, 0
.equ AT_NLEN, 8
.equ AT_KIND, 16
.equ AT_VAL,  24
.equ AT_VLEN, 32
.equ AT_SIZE, 40
.equ AK_STATIC, 0                   # a="text {{ $echo }}"
.equ AK_BOUND,  1                   # :a="expr", :$a, {{ $attributes }}
.equ AK_BOOL,   2                   # a  (true)
.equ AK_CLASS,  3                   # @class([...])
.equ AK_STYLE,  4                   # @style([...])
.equ AK_SKIP,   5                   # consumed (x-dynamic-component's "component")

# component stack: components whose body is being rendered
.equ CE_DATA,  0                    # the data ARR (camelCase attribute => value)
.equ CE_SLOTS, 8                    # named slots ARR, or 0
.equ CE_SIZE,  16
.equ MAX_COMP, 32

# frame slots standing in for arm64 x24..x28
.equ L24, -48
.equ L25, -56
.equ L26, -64
.equ L27, -72
.equ L28, -80

BSS _comp_stack, MAX_COMP*CE_SIZE, 3
BSS _comp_cur, MAX_COMP*8, 3        # data of the components whose view is rendering

SECTION_DATA
.p2align 3
.globl _comp_top, _comp_cur_top
_comp_top:     .quad 0
_comp_cur_top: .quad 0
_ctag:         .space TG_SIZE

# dst = address of entry idx of an ARR (dst must differ from arr)
.macro ENTRY dst, arr, idx
    imul \dst, \idx, ENT_SIZE
    add \dst, qword ptr [\arr + ARR_ENTRIES]
.endm

# (t, a, b) = a new bag value for the ARR in reg
.macro BAG_RESULT reg
    mov rcx, \reg
    mov eax, V_OBJECT
    mov edx, OBJ_ATTRS
.endm

# ---------------------------------------------------------------------------
#  Character classes (leaf: c in edi, result in eax; clobber only rax)
# ---------------------------------------------------------------------------
SECTION_TEXT
.p2align 4
# bool _cm_is_ws(c) — PCRE \s: space \t \n \v \f \r
_cm_is_ws:
    cmp edi, 32
    je 1f
    lea eax, [rdi - 9]
    cmp eax, 4
    jbe 1f
    xor eax, eax
    ret
1:  mov eax, 1
    ret

# bool _cm_is_word(c) — [A-Za-z0-9_]
_cm_is_word:
    lea eax, [rdi - 48]
    cmp eax, 9
    jbe 1f
    cmp edi, 95
    je 1f
    mov eax, edi
    or eax, 0x20
    sub eax, 97
    cmp eax, 25
    jbe 1f
    xor eax, eax
    ret
1:  mov eax, 1
    ret

# bool _cm_is_namec(c) — a tag name: [\w\-:.]
_cm_is_namec:
    cmp edi, 45
    je 1f
    cmp edi, 58
    je 1f
    cmp edi, 46
    je 1f
    jmp _cm_is_word
1:  mov eax, 1
    ret

# bool _cm_is_attrc(c) — an attribute name: [\w\-:.@%]
_cm_is_attrc:
    cmp edi, 64
    je 1f
    cmp edi, 37
    je 1f
    jmp _cm_is_namec
1:  mov eax, 1
    ret

# ---------------------------------------------------------------------------
#  Tag scanning
# ---------------------------------------------------------------------------
# kind _comp_tag_at(at, end) — the component tag starting at the '<' at `at`
# (TK_*), described in _ctag; TK_NONE if there is none. Follows the regular
# expressions of Illuminate\View\Compilers\ComponentTagCompiler.
#   rbx at, r12 end, r13 cursor, r14 closing?, r15 name,
#   L24 name len, L25 attrs start, L26 kind, L27 attrs end, r8 ws count
FN _comp_tag_at
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    lea r13, [rbx + 1]              # cursor
    xor r14d, r14d                  # closing tag?
1:  cmp r13, r12                    # \s*
    jae 90f
    movzx edi, byte ptr [r13]
    call _cm_is_ws
    test eax, eax
    jz 2f
    inc r13
    jmp 1b
2:  movzx eax, byte ptr [r13]
    cmp eax, 47                     # '/': a closing tag
    jne 4f
    test r14, r14
    jnz 90f
    mov r14d, 1
    inc r13
    jmp 1b
4:  lea rax, [r13 + 1]              # "x-" or "x:"
    cmp rax, r12
    jae 90f
    cmp byte ptr [r13], 120
    jne 90f
    movzx eax, byte ptr [r13 + 1]
    cmp eax, 45
    je 5f
    cmp eax, 58
    jne 90f
5:  add r13, 2
    mov r15, r13                    # name
6:  cmp r13, r12
    jae 7f
    movzx edi, byte ptr [r13]
    call _cm_is_namec
    test eax, eax
    jz 7f
    inc r13
    jmp 6b
7:  mov rax, r13
    sub rax, r15
    mov [rbp + L24], rax
    test r14, r14
    jz 20f
    # --- closing tag ---------------------------------------------------------
    mov rdi, r15
    mov rsi, rax
    LSTR rdx, "slot"
    call _slice_starts_cstr
    test rax, rax
    jz 12f
10: cmp r13, r12                    # </x-slot[^>]*>
    jae 90f
    movzx eax, byte ptr [r13]
    inc r13
    cmp eax, 62
    jne 10b
    mov qword ptr [rbp + L26], TK_SLOT_CLOSE
    mov [rbp + L25], r13
    mov [rbp + L27], r13
    jmp 80f
12: cmp r13, r12                    # </x-name\s*>
    jae 90f
    movzx edi, byte ptr [r13]
    call _cm_is_ws
    test eax, eax
    jz 13f
    inc r13
    jmp 12b
13: cmp byte ptr [r13], 62
    jne 90f
    inc r13
    mov qword ptr [rbp + L26], TK_CLOSE
    mov [rbp + L25], r13
    mov [rbp + L27], r13
    jmp 80f
    # --- opening tag: attributes, then '>' or "/>" --------------------------
20: mov [rbp + L25], r13            # attributes start
21: xor r8d, r8d                    # whitespace before this token
22: cmp r13, r12
    jae 90f
    movzx edi, byte ptr [r13]
    call _cm_is_ws
    test eax, eax
    jz 23f
    inc r13
    inc r8
    jmp 22b
23: movzx r9d, byte ptr [r13]
    cmp r9d, 47                     # "/>"
    jne 24f
    lea r10, [r13 + 1]
    cmp r10, r12
    jae 90f
    cmp byte ptr [r13 + 1], 62
    jne 90f
    mov [rbp + L27], r13            # attributes end
    add r13, 2
    mov qword ptr [rbp + L26], TK_SELF
    jmp 70f
24: cmp r9d, 62                     # '>' — not after '/', '=' or '-'
    jne 26f
    test r8, r8
    jnz 25f
    movzx r10d, byte ptr [r13 - 1]
    cmp r10d, 47
    je 90f
    cmp r10d, 61
    je 90f
    cmp r10d, 45
    je 90f
25: mov [rbp + L27], r13
    inc r13
    mov qword ptr [rbp + L26], TK_OPEN
    jmp 70f
26: test r8, r8                     # attributes are whitespace-separated
    jz 90f
    cmp r9d, 64                     # @class( / @style(
    jne 30f
    mov rdi, r13
    mov rsi, r12
    sub rsi, r13
    LSTR rdx, "@class("
    call _slice_starts_cstr
    test rax, rax
    jnz 27f
    mov rdi, r13
    mov rsi, r12
    sub rsi, r13
    LSTR rdx, "@style("
    call _slice_starts_cstr
    test rax, rax
    jz 40f
27: lea rdi, [r13 + 7]
    mov rsi, r12
    call _find_close_paren
    test rax, rax
    js 90f
    add r13, 8
    add r13, rax
    jmp 21b
30: cmp r9d, 123                    # {{ $attributes }}
    jne 32f
    mov rdi, r13
    mov rsi, r12
    sub rsi, r13
    LSTR rdx, "{{"
    call _slice_starts_cstr
    test rax, rax
    jz 90f
    lea rdi, [r13 + 2]
    mov rsi, r12
    sub rsi, rdi
    LSTR rdx, "}}"
    call _mem_find_cstr
    test rax, rax
    js 90f
    add r13, 4
    add r13, rax
    jmp 21b
32: cmp r9d, 58                     # :$name
    jne 40f
    lea r10, [r13 + 1]
    cmp r10, r12
    jae 40f
    cmp byte ptr [r13 + 1], 36
    jne 40f
    add r13, 2
33: cmp r13, r12
    jae 90f
    movzx edi, byte ptr [r13]
    call _cm_is_word
    test eax, eax
    jz 21b
    inc r13
    jmp 33b
40: mov r9, r13                     # name[=value]
41: cmp r13, r12
    jae 90f
    movzx edi, byte ptr [r13]
    call _cm_is_attrc
    test eax, eax
    jz 42f
    inc r13
    jmp 41b
42: cmp r13, r9
    je 90f
    cmp byte ptr [r13], 61
    jne 21b
    inc r13
    cmp r13, r12
    jae 90f
    movzx r9d, byte ptr [r13]
    cmp r9d, 34
    je 43f
    cmp r9d, 39
    jne 45f
43: inc r13                         # quoted: to the matching quote
44: cmp r13, r12
    jae 90f
    movzx eax, byte ptr [r13]
    inc r13
    cmp eax, r9d
    jne 44b
    jmp 21b
45: mov r9, r13                     # unquoted
46: cmp r13, r12
    jae 47f
    movzx edi, byte ptr [r13]
    cmp edi, 62
    je 47f
    cmp edi, 34
    je 47f
    cmp edi, 39
    je 47f
    cmp edi, 61
    je 47f
    cmp edi, 60
    je 47f
    cmp edi, 47
    jne 48f
    lea r10, [r13 + 1]
    cmp r10, r12
    jae 48f
    cmp byte ptr [r13 + 1], 62
    je 47f
48: call _cm_is_ws
    test eax, eax
    jnz 47f
    inc r13
    jmp 46b
47: cmp r13, r9
    je 90f
    jmp 21b
    # --- slots: "slot" or "slot:name" ----------------------------------------
70: mov rdi, r15
    mov rsi, [rbp + L24]
    LSTR rdx, "slot"
    call _slice_eq_cstr
    test rax, rax
    jnz 71f
    mov rdi, r15
    mov rsi, [rbp + L24]
    LSTR rdx, "slot:"
    call _slice_starts_cstr
    test rax, rax
    jz 80f
71: cmp qword ptr [rbp + L26], TK_SELF
    je 90f
    mov qword ptr [rbp + L26], TK_SLOT
80: LA rcx, _ctag
    mov rax, [rbp + L26]
    mov [rcx + TG_KIND], rax
    mov [rcx + TG_NAME], r15
    mov rdx, [rbp + L24]
    mov [rcx + TG_NLEN], rdx
    mov rdx, [rbp + L25]
    mov [rcx + TG_ATTRS], rdx
    mov rsi, [rbp + L27]
    sub rsi, rdx
    mov [rcx + TG_ALEN], rsi
    mov [rcx + TG_AFTER], r13
    LEAVE
90: LA rcx, _ctag
    mov qword ptr [rcx + TG_KIND], 0
    mov eax, TK_NONE
    LEAVE

# (at, after) _comp_find_close(body, end) — the closing tag matching an
# opening tag whose body starts at `body` (nested tags are paired up), or
# (0, 0)
FN _comp_find_close
    ENTER
    mov rbx, rdi
    mov r12, rsi
    xor r13d, r13d                  # depth
1:  cmp rbx, r12
    jae 9f
    cmp byte ptr [rbx], 60
    je 2f
    inc rbx
    jmp 1b
2:  mov rdi, rbx
    mov rsi, r12
    call _comp_tag_at
    test rax, rax
    jz 3f
    LA rcx, _ctag
    mov r14, [rcx + TG_AFTER]
    cmp rax, TK_OPEN
    je 4f
    cmp rax, TK_SLOT
    je 4f
    cmp rax, TK_SELF
    je 5f
    test r13, r13                   # a closing tag
    jz 8f
    dec r13
    mov rbx, r14
    jmp 1b
3:  inc rbx
    jmp 1b
4:  inc r13
5:  mov rbx, r14
    jmp 1b
8:  mov rax, rbx
    mov rdx, r14
    LEAVE
9:  xor eax, eax
    xor edx, edx
    LEAVE

# (list, count) _comp_parse_attrs(ptr, len) — the attributes of a tag
# (getAttributesFromAttributeString)
#   rbx cursor, r12 end, r13 list, r14 count, r15 entry, L24..L26 scratch
FN _comp_parse_attrs
    ENTER 32
    mov rbx, rdi
    lea r12, [rdi + rsi]
    mov rdi, rsi
    shr rdi, 1
    add rdi, 2
    imul rdi, rdi, AT_SIZE
    call _arena_alloc
    mov r13, rax
    xor r14d, r14d                  # count
    test r13, r13
    jz 99f
1:  cmp rbx, r12                    # skip whitespace
    jae 99f
    movzx edi, byte ptr [rbx]
    call _cm_is_ws
    test eax, eax
    jz 2f
    inc rbx
    jmp 1b
2:  imul r15, r14, AT_SIZE          # the new entry
    add r15, r13
    movzx eax, byte ptr [rbx]
    cmp eax, 64                     # @class(...) / @style(...)
    jne 10f
    mov rdi, rbx
    mov rsi, r12
    sub rsi, rbx
    LSTR rdx, "@class("
    call _slice_starts_cstr
    mov qword ptr [rbp + L24], AK_CLASS
    test rax, rax
    jnz 3f
    mov rdi, rbx
    mov rsi, r12
    sub rsi, rbx
    LSTR rdx, "@style("
    call _slice_starts_cstr
    mov qword ptr [rbp + L24], AK_STYLE
    test rax, rax
    jz 30f
3:  lea rdi, [rbx + 7]
    mov rsi, r12
    call _find_close_paren
    test rax, rax
    js 99f
    lea rcx, [rbx + 7]
    mov [r15 + AT_VAL], rcx
    mov [r15 + AT_VLEN], rax
    add rbx, 8
    add rbx, rax
    mov rcx, [rbp + L24]
    mov [r15 + AT_KIND], rcx
    cmp rcx, AK_CLASS               # name "class" / "style"
    jne 4f
    LSTR rax, "class"
    jmp 5f
4:  LSTR rax, "style"
5:  mov [r15 + AT_NAME], rax
    mov qword ptr [r15 + AT_NLEN], 5
    jmp 90f
10: cmp eax, 123                    # {{ $attributes... }}
    jne 20f
    mov rdi, rbx
    mov rsi, r12
    sub rsi, rbx
    LSTR rdx, "{{"
    call _slice_starts_cstr
    test rax, rax
    jz 30f
    lea rdi, [rbx + 2]
    mov rsi, r12
    sub rsi, rdi
    LSTR rdx, "}}"
    call _mem_find_cstr
    test rax, rax
    js 99f
    lea rcx, [rbx + 2]              # inner
    lea rbx, [rcx + rax + 2]
    mov rdi, rcx
    mov rsi, rax
    call _trim
    mov [r15 + AT_VAL], rax
    mov [r15 + AT_VLEN], rdx
    mov rdi, rax
    mov rsi, rdx
    LSTR rdx, "$attributes"
    call _slice_starts_cstr
    test rax, rax
    jz 1b
    LSTR rax, "attributes"
    mov [r15 + AT_NAME], rax
    mov qword ptr [r15 + AT_NLEN], 10
    mov qword ptr [r15 + AT_KIND], AK_BOUND
    jmp 90f
20: cmp eax, 58                     # :$name
    jne 30f
    lea rcx, [rbx + 1]
    cmp rcx, r12
    jae 30f
    cmp byte ptr [rbx + 1], 36
    jne 30f
    lea rcx, [rbx + 1]              # "$name"
    mov [rbp + L24], rcx
    add rbx, 2
21: cmp rbx, r12
    jae 22f
    movzx edi, byte ptr [rbx]
    call _cm_is_word
    test eax, eax
    jz 22f
    inc rbx
    jmp 21b
22: mov rcx, [rbp + L24]
    mov rax, rbx
    sub rax, rcx
    mov [r15 + AT_VAL], rcx
    mov [r15 + AT_VLEN], rax
    inc rcx
    dec rax
    mov [r15 + AT_NAME], rcx
    mov [r15 + AT_NLEN], rax
    mov qword ptr [r15 + AT_KIND], AK_BOUND
    jmp 90f
30: mov [rbp + L24], rbx            # name
31: cmp rbx, r12
    jae 32f
    movzx edi, byte ptr [rbx]
    call _cm_is_attrc
    test eax, eax
    jz 32f
    inc rbx
    jmp 31b
32: cmp rbx, [rbp + L24]
    jne 33f
    inc rbx                         # not an attribute: skip a byte
    jmp 1b
33: mov rax, rbx
    sub rax, [rbp + L24]
    mov [rbp + L25], rax
    cmp rbx, r12
    jae 40f
    cmp byte ptr [rbx], 61
    jne 40f
    inc rbx                         # =value
    cmp rbx, r12
    jae 40f
    movzx r9d, byte ptr [rbx]
    cmp r9d, 34
    je 34f
    cmp r9d, 39
    jne 36f
34: inc rbx                         # quoted
    mov [rbp + L26], rbx
35: cmp rbx, r12
    jae 38f
    movzx eax, byte ptr [rbx]
    cmp eax, r9d
    je 37f
    inc rbx
    jmp 35b
37: mov rax, rbx
    sub rax, [rbp + L26]
    inc rbx
    jmp 39f
38: mov rax, rbx
    sub rax, [rbp + L26]
    jmp 39f
36: mov [rbp + L26], rbx            # unquoted: [^\s>]+
361: cmp rbx, r12
    jae 362f
    movzx edi, byte ptr [rbx]
    cmp edi, 62
    je 362f
    call _cm_is_ws
    test eax, eax
    jnz 362f
    inc rbx
    jmp 361b
362: mov rax, rbx
    sub rax, [rbp + L26]
39: mov rcx, [rbp + L26]
    mov [r15 + AT_VAL], rcx
    mov [r15 + AT_VLEN], rax
    mov r9d, AK_STATIC
    mov r10, [rbp + L24]            # ":a" bound, "::a" an escaped ":a"
    mov r11, [rbp + L25]
    cmp byte ptr [r10], 58
    jne 391f
    cmp r11, 1
    jbe 391f
    movzx eax, byte ptr [r10 + 1]
    inc r10
    dec r11
    cmp eax, 58
    je 391f
    mov r9d, AK_BOUND
391: mov [r15 + AT_KIND], r9
    mov [r15 + AT_NAME], r10
    mov [r15 + AT_NLEN], r11
    jmp 90f
40: mov qword ptr [r15 + AT_KIND], AK_BOOL  # a bare name: true
    mov qword ptr [r15 + AT_VAL], 0
    mov qword ptr [r15 + AT_VLEN], 0
    mov r10, [rbp + L24]
    mov r11, [rbp + L25]
    cmp r11, 2
    jb 41f
    cmp byte ptr [r10], 58
    jne 41f
    cmp byte ptr [r10 + 1], 58
    jne 41f
    inc r10
    dec r11
41: mov [r15 + AT_NAME], r10
    mov [r15 + AT_NLEN], r11
90: inc r14
    jmp 1b
99: mov rax, r13
    mov rdx, r14
    LEAVE

# ---------------------------------------------------------------------------
#  Strings
# ---------------------------------------------------------------------------
# (ptr, len) _cm_escape(ptr, len) — e() into the arena
FN _cm_escape
    ENTER
    LDG rbx, _res_len
    call _echo_e
    mov rdi, rbx
    call _capture_from
    LEAVE

# (ptr, len) _cm_concat(p1, l1, p2, l2) — p1 . p2 in the arena
FN _cm_concat
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    lea rdi, [rsi + rcx + 1]
    call _arena_alloc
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
    mov byte ptr [rax], 0
    mov rax, r15
    lea rdx, [r12 + r14]
    LEAVE
9:  mov rax, rbx
    mov rdx, r12
    LEAVE

# (ptr, len) _cm_camel(ptr, len) — Str::camel(): "data-x" => "dataX"
FN _cm_camel
    ENTER
    mov rbx, rdi
    mov r12, rsi
    lea rdi, [rsi + 1]
    call _arena_alloc
    test rax, rax
    jz 9f
    mov r13, rax
    xor r14d, r14d                  # out length
    xor r15d, r15d                  # upper-case the next letter
    xor ecx, ecx
1:  cmp rcx, r12
    jae 5f
    movzx eax, byte ptr [rbx + rcx]
    inc rcx
    cmp eax, 45
    je 2f
    cmp eax, 95
    je 2f
    cmp eax, 32
    je 2f
    test r15, r15
    jz 3f
    lea edx, [rax - 97]
    cmp edx, 25
    ja 3f
    sub eax, 32
3:  xor r15d, r15d
    mov [r13 + r14], al
    inc r14
    jmp 1b
2:  mov r15d, 1
    jmp 1b
5:  mov byte ptr [r13 + r14], 0
    test r14, r14
    jz 6f
    movzx eax, byte ptr [r13]       # lcfirst
    lea edx, [rax - 65]
    cmp edx, 25
    ja 6f
    add eax, 32
    mov [r13], al
6:  mov rax, r13
    mov rdx, r14
    LEAVE
9:  mov rax, rbx
    mov rdx, r12
    LEAVE

# (ptr, len) _cm_kebab(ptr, len) — Str::kebab(): "fooBar" => "foo-bar"
FN _cm_kebab
    ENTER
    mov rbx, rdi
    mov r12, rsi
    lea rdi, [rsi + rsi + 1]
    call _arena_alloc
    test rax, rax
    jz 9f
    mov r13, rax
    xor r14d, r14d
    xor ecx, ecx
1:  cmp rcx, r12
    jae 5f
    movzx eax, byte ptr [rbx + rcx]
    lea edx, [rax - 65]
    cmp edx, 25
    ja 3f
    add eax, 32                     # upper case: "-" + lower case
    test r14, r14
    jz 3f
    mov byte ptr [r13 + r14], 45
    inc r14
3:  mov [r13 + r14], al
    inc r14
    inc rcx
    jmp 1b
5:  mov byte ptr [r13 + r14], 0
    mov rax, r13
    mov rdx, r14
    LEAVE
9:  mov rax, rbx
    mov rdx, r12
    LEAVE

# (ptr, len) _cm_static_value(ptr, len) — an attribute value with its
# {{ }} / {!! !!} echoes evaluated (compileAttributeEchos)
#   rbx cursor, r12 end, r13 len, r14 output start, r15 scan; L24/L25 echo
FN _cm_static_value
    ENTER 32
    mov rbx, rdi
    lea r12, [rdi + rsi]
    mov r13, rsi
    mov rdi, rbx                    # no echoes: the text itself
    mov rsi, r13
    LSTR rdx, "{{"
    call _mem_find_cstr
    test rax, rax
    jns 1f
    mov rdi, rbx
    mov rsi, r13
    LSTR rdx, "{!!"
    call _mem_find_cstr
    test rax, rax
    jns 1f
    mov rax, rbx
    mov rdx, r13
    LEAVE
1:  LDG r14, _res_len
2:  cmp rbx, r12
    jae 8f
    mov r15, rbx                    # text up to the next '{'
3:  cmp r15, r12
    jae 4f
    cmp byte ptr [r15], 123
    je 4f
    inc r15
    jmp 3b
4:  cmp r15, rbx
    je 5f
    mov rdi, rbx
    mov rsi, r15
    sub rsi, rbx
    call _echo
    mov rbx, r15
    jmp 2b
5:  mov rdi, rbx
    mov rsi, r12
    sub rsi, rbx
    LSTR rdx, "{!!"
    call _slice_starts_cstr
    test rax, rax
    jnz 6f
    mov rdi, rbx
    mov rsi, r12
    sub rsi, rbx
    LSTR rdx, "{{"
    call _slice_starts_cstr
    test rax, rax
    jnz 7f
    mov rdi, rbx                    # a lone '{'
    mov esi, 1
    call _echo
    inc rbx
    jmp 2b
6:  lea rax, [rbx + 3]              # {!! raw !!}
    mov [rbp + L24], rax
    mov rdi, rax
    mov rsi, r12
    sub rsi, rax
    LSTR rdx, "!!}"
    call _mem_find_cstr
    test rax, rax
    js 61f
    mov [rbp + L25], rax
    mov rdi, [rbp + L24]
    mov rsi, rax
    call _blade_eval
    cmp rax, -1
    je 62f
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    call _val_to_str
    mov rdi, rax
    mov rsi, rdx
    call _echo
62: mov rbx, [rbp + L24]
    add rbx, [rbp + L25]
    add rbx, 3
    jmp 2b
61: mov rdi, rbx
    mov rsi, r12
    sub rsi, rbx
    call _echo
    jmp 8f
7:  lea rax, [rbx + 2]              # {{ escaped }}
    mov [rbp + L24], rax
    mov rdi, rax
    mov rsi, r12
    sub rsi, rax
    LSTR rdx, "}}"
    call _mem_find_cstr
    test rax, rax
    js 61b
    mov [rbp + L25], rax
    mov rdi, [rbp + L24]
    mov rsi, rax
    call _blade_eval
    cmp rax, -1
    je 72f
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    call _echo_value_e
72: mov rbx, [rbp + L24]
    add rbx, [rbp + L25]
    add rbx, 2
    jmp 2b
8:  mov rdi, r14
    call _capture_from
    LEAVE

# ---------------------------------------------------------------------------
#  Values
# ---------------------------------------------------------------------------
# bool _val_is_htmlable(t, a, b) — echoed without escaping: HtmlString,
# attribute bags, slots
FN _val_is_htmlable
    cmp rdi, V_HTML
    je 1f
    cmp rdi, V_OBJECT
    jne 8f
    cmp rsi, OBJ_ATTRS
    je 1f
    cmp rsi, OBJ_SLOT
    je 1f
8:  xor eax, eax
    ret
1:  mov eax, 1
    ret

# (t, a, b) _cm_sanitize(t, a, b) — BladeCompiler::sanitizeComponentAttribute():
# strings are escaped, other Stringable objects become their HTML
FN _cm_sanitize
    ENTER
    cmp rdi, V_STR
    je 1f
    cmp rdi, V_HTML
    je 3f
    cmp rdi, V_OBJECT
    jne 9f
    cmp rsi, OBJ_SLOT
    jne 9f
    mov rax, rdx
    mov rdx, [rax + CSLOT_PTR]
    mov rcx, [rax + CSLOT_LEN]
    jmp 2f
3:  mov rcx, rdx
    mov rdx, rsi
    jmp 2f
1:  mov rdi, rsi
    mov rsi, rdx
    call _cm_escape
    mov rcx, rdx
    mov rdx, rax
2:  mov eax, V_STR
    LEAVE
9:  mov rax, rdi
    mov rcx, rdx
    mov rdx, rsi
    LEAVE

# void _cm_store(slot, t, a, b) — assign a copy (arrays lose their owner)
FN _cm_store
    mov [rdi], rsi
    mov [rdi + 8], rdx
    mov [rdi + 16], rcx
    cmp rsi, V_ARRAY
    jne 1f
    mov qword ptr [rdx + ARR_OWNER], 0
1:  ret

# void _cm_set(ARR, key_ptr, key_len, t, a, b) — $arr['key'] = value
FN _cm_set
    ENTER
    mov rbx, rcx
    mov r12, r8
    mov r13, r9
    mov rcx, rdx
    mov rdx, rsi
    mov esi, V_STR
    call _arr_slot
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r12
    mov rcx, r13
    call _cm_store
    LEAVE

# void _cm_set_entry(ARR, entry) — copy an entry (key and value) of another ARR
FN _cm_set_entry
    ENTER
    mov rbx, rsi
    mov rsi, [rbx + ENT_KEY + SLOT_T]
    mov rdx, [rbx + ENT_KEY + SLOT_A]
    mov rcx, [rbx + ENT_KEY + SLOT_B]
    call _arr_slot
    mov rdi, rax
    mov rsi, [rbx + ENT_VAL + SLOT_T]
    mov rdx, [rbx + ENT_VAL + SLOT_A]
    mov rcx, [rbx + ENT_VAL + SLOT_B]
    call _cm_store
    LEAVE

# slot|0 _cm_find(ARR, key_ptr, key_len)
FN _cm_find
    mov rcx, rdx
    mov rdx, rsi
    mov esi, V_STR
    jmp _arr_find

# bool _cm_key_is(entry, cstr) — the entry's key is that string
FN _cm_key_is
    cmp qword ptr [rdi + ENT_KEY + SLOT_T], V_STR
    jne 8f
    mov rdx, rsi
    mov rsi, [rdi + ENT_KEY + SLOT_B]
    mov rdi, [rdi + ENT_KEY + SLOT_A]
    jmp _slice_eq_cstr
8:  xor eax, eax
    ret

# (ptr, len) _cm_key_str(entry) — the entry's key as a string
FN _cm_key_str
    mov rsi, [rdi + ENT_KEY + SLOT_A]
    mov rdx, [rdi + ENT_KEY + SLOT_B]
    mov rdi, [rdi + ENT_KEY + SLOT_T]
    jmp _val_to_str

# void _cm_bind(name_ptr, name_len, t, a, b) — a variable in the current frame
FN _cm_bind
    ENTER
    mov rbx, rdx
    mov r12, rcx
    mov r13, r8
    call _var_slot
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r12
    mov rcx, r13
    call _cm_store
    LEAVE

# void _cm_bind_arr(ARR) — every entry as a variable (extract())
FN _cm_bind_arr
    ENTER
    mov rbx, rdi
    xor r12d, r12d
    test rbx, rbx
    jz 9f
1:  cmp r12, [rbx + ARR_COUNT]
    jae 9f
    ENTRY r13, rbx, r12
    mov rdi, r13
    call _cm_key_str
    mov rdi, rax
    mov rsi, rdx
    mov rdx, [r13 + ENT_VAL + SLOT_T]
    mov rcx, [r13 + ENT_VAL + SLOT_A]
    mov r8, [r13 + ENT_VAL + SLOT_B]
    call _cm_bind
    inc r12
    jmp 1b
9:  LEAVE

# (t, a, b) _cm_value(attr) — an attribute's value, evaluated in the
# current (parent) scope
FN _cm_value
    ENTER
    mov rbx, rdi
    mov rax, [rbx + AT_KIND]
    mov rdi, [rbx + AT_VAL]
    mov rsi, [rbx + AT_VLEN]
    cmp rax, AK_STATIC
    je 1f
    cmp rax, AK_BOUND
    je 2f
    cmp rax, AK_BOOL
    je 3f
    cmp rax, AK_SKIP
    je 8f
    # @class / @style: evaluate "[args]", take the first argument
    mov r12, rax
    mov r13, rdi
    mov r14, rsi
    lea rdi, [r14 + 2]
    call _arena_alloc
    test rax, rax
    jz 8f
    mov r15, rax
    mov byte ptr [rax], 91
    lea rdi, [rax + 1]
    mov rsi, r13
    mov rdx, r14
    call _mem_copy
    mov byte ptr [rax], 93
    mov rdi, r15
    lea rsi, [r14 + 2]
    call _blade_eval
    cmp rax, V_ARRAY
    jne 8f
    cmp qword ptr [rdx + ARR_COUNT], 0
    je 8f
    mov rax, [rdx + ARR_ENTRIES]
    mov rdi, [rax + ENT_VAL + SLOT_T]
    mov rsi, [rax + ENT_VAL + SLOT_A]
    mov rdx, [rax + ENT_VAL + SLOT_B]
    xor ecx, ecx
    cmp r12, AK_STYLE
    sete cl
    call _cm_css
    mov rcx, rdx
    mov rdx, rax
    mov eax, V_STR
    LEAVE
1:  call _cm_static_value
    mov rcx, rdx
    mov rdx, rax
    mov eax, V_STR
    LEAVE
2:  call _blade_eval
    cmp rax, -1
    jne 9f
8:  mov eax, V_NULL
    xor edx, edx
    xor ecx, ecx
9:  LEAVE
3:  mov eax, V_BOOL
    mov edx, 1
    xor ecx, ecx
    LEAVE

# (ptr, len) _cm_css(t, a, b, style) — Arr::toCssClasses() (style = 0) or
# Arr::toCssStyles() (style = 1) of a list or a single value
#   rbx t, r12 a, r13 b, r14 style, r15 output start,
#   L24 pieces written, L25 index, L26 entry, L27/L28 Lcss_piece's
FN _cm_css
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    LDG r15, _res_len
    mov qword ptr [rbp + L24], 0    # pieces written
    cmp rbx, V_NULL
    je 8f
    cmp rbx, -1
    je 8f
    cmp rbx, V_ARRAY
    je 1f
    mov rdi, rbx                    # Arr::wrap(value)
    mov rsi, r12
    mov rdx, r13
    call _val_to_str
    mov rdi, rax
    mov rsi, rdx
    call Lcss_piece
    jmp 8f
1:  mov qword ptr [rbp + L25], 0
2:  mov rax, [rbp + L25]
    cmp rax, [r12 + ARR_COUNT]
    jae 8f
    ENTRY rcx, r12, rax
    mov [rbp + L26], rcx
    inc qword ptr [rbp + L25]
    cmp qword ptr [rcx + ENT_KEY + SLOT_T], V_INT
    jne 3f
    mov rdi, [rcx + ENT_VAL + SLOT_T]
    mov rsi, [rcx + ENT_VAL + SLOT_A]
    mov rdx, [rcx + ENT_VAL + SLOT_B]
    call _val_to_str
    mov rdi, rax
    mov rsi, rdx
    call Lcss_piece
    jmp 2b
3:  mov rdi, [rcx + ENT_VAL + SLOT_T]
    mov rsi, [rcx + ENT_VAL + SLOT_A]
    mov rdx, [rcx + ENT_VAL + SLOT_B]
    call _val_truthy
    test rax, rax
    jz 2b
    mov rdi, [rbp + L26]
    call _cm_key_str
    mov rdi, rax
    mov rsi, rdx
    call Lcss_piece
    jmp 2b
8:  mov rdi, r15
    call _capture_from
    LEAVE
# write one piece (rdi, rsi): " " between pieces, ';' finished for styles.
# Runs in _cm_css's frame: uses r14 (style), [rbp+L24] (count), L27/L28.
Lcss_piece:
    sub rsp, 8
    mov [rbp + L27], rdi
    mov [rbp + L28], rsi
    cmp qword ptr [rbp + L24], 0
    je 1f
    LSTR rdi, " "
    mov esi, 1
    call _echo
1:  inc qword ptr [rbp + L24]
    mov rdi, [rbp + L27]
    mov rsi, [rbp + L28]
    call _echo
    test r14, r14
    jz 9f
    mov rax, [rbp + L28]
    test rax, rax
    jz 2f
    mov rcx, [rbp + L27]
    cmp byte ptr [rcx + rax - 1], 59
    je 9f
2:  LSTR rdi, ";"
    mov esi, 1
    call _echo
9:  add rsp, 8
    ret

# ---------------------------------------------------------------------------
#  The attribute bag (OBJ_ATTRS) — Illuminate\View\ComponentAttributeBag
# ---------------------------------------------------------------------------
# (ptr, len) _attrs_to_str(ARR) — ' a="v" b="b"' (trimmed): false and null
# are left out, true repeats the name, '"' becomes '\"'
#   rbx ARR, r12 output start, r13 index, r14 entry, r15 value ptr,
#   L24 value len, L25 position
FN _attrs_to_str
    ENTER 32
    mov rbx, rdi
    LDG r12, _res_len
    xor r13d, r13d
    test rbx, rbx
    jz 8f
1:  cmp r13, [rbx + ARR_COUNT]
    jae 8f
    ENTRY r14, rbx, r13
    inc r13
    mov rax, [r14 + ENT_VAL + SLOT_T]
    cmp rax, V_NULL
    je 1b
    cmp rax, -1
    je 1b
    cmp rax, V_BOOL
    jne 3f
    cmp qword ptr [r14 + ENT_VAL + SLOT_A], 0
    je 1b
    mov rdi, r14                    # true: the name, but "" for x-data / wire:*
    call _cm_key_str
    mov r15, rax
    mov [rbp + L24], rdx
    mov rdi, rax
    mov rsi, rdx
    LSTR rdx, "x-data"
    call _slice_eq_cstr
    test rax, rax
    jnz 2f
    mov rdi, r15
    mov rsi, [rbp + L24]
    LSTR rdx, "wire:"
    call _slice_starts_cstr
    test rax, rax
    jz 4f
2:  mov qword ptr [rbp + L24], 0
    jmp 4f
3:  mov rdi, [r14 + ENT_VAL + SLOT_T]
    mov rsi, [r14 + ENT_VAL + SLOT_A]
    mov rdx, [r14 + ENT_VAL + SLOT_B]
    call _val_to_str
    mov rdi, rax
    mov rsi, rdx
    call _trim
    mov r15, rax
    mov [rbp + L24], rdx
4:  LSTR rdi, " "
    mov esi, 1
    call _echo
    mov rdi, r14
    call _cm_key_str
    mov rdi, rax
    mov rsi, rdx
    call _echo
    LSTR rdi, "=\""
    mov esi, 2
    call _echo
    mov qword ptr [rbp + L25], 0    # the value, '"' => '\"'
5:  mov rax, [rbp + L25]
    cmp rax, [rbp + L24]
    jae 7f
    cmp byte ptr [r15 + rax], 34
    jne 6f
    LSTR rdi, "\\\""
    mov esi, 2
    call _echo
    inc qword ptr [rbp + L25]
    jmp 5b
6:  lea rdi, [r15 + rax]
    mov esi, 1
    call _echo
    inc qword ptr [rbp + L25]
    jmp 5b
7:  LSTR rdi, "\""
    mov esi, 1
    call _echo
    jmp 1b
8:  mov rdi, r12
    call _capture_from
    mov rdi, rax
    mov rsi, rdx
    call _trim
    LEAVE

# (ptr, len) _comp_obj_to_str(t, a, b) — string form of the component objects
FN _comp_obj_to_str
    cmp rsi, OBJ_ATTRS
    jne 1f
    mov rdi, rdx
    jmp _attrs_to_str
1:  cmp rsi, OBJ_SLOT
    jne 2f
    mov rax, [rdx + CSLOT_PTR]
    mov rdx, [rdx + CSLOT_LEN]
    ret
2:  cmp rsi, OBJ_APPEND
    jne 3f
    mov rdi, [rdx + SLOT_T]
    mov rsi, [rdx + SLOT_A]
    mov rdx, [rdx + SLOT_B]
    jmp _val_to_str
3:  LSTR rax, ""
    xor edx, edx
    ret

# bool _cm_should_escape(t, a, b, escape) — shouldEscapeAttributeValue()
_cm_should_escape:
    test rcx, rcx
    jz 8f
    cmp rdi, V_NULL
    je 8f
    cmp rdi, -1
    je 8f
    cmp rdi, V_BOOL
    je 8f
    cmp rdi, V_HTML
    je 8f
    cmp rdi, V_OBJECT
    jne 1f
    cmp rsi, OBJ_ATTRS
    je 8f
    cmp rsi, OBJ_SLOT
    je 8f
1:  mov eax, 1
    ret
8:  xor eax, eax
    ret

# (t, a, b) _cm_escape_value(t, a, b, escape) — e($value) when it should be
FN _cm_escape_value
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    call _cm_should_escape
    test rax, rax
    jz 8f
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call _val_to_str
    mov rdi, rax
    mov rsi, rdx
    call _cm_escape
    mov rcx, rdx
    mov rdx, rax
    mov eax, V_STR
    LEAVE
8:  mov rax, rbx
    mov rdx, r12
    mov rcx, r13
    LEAVE

# (t, a, b) _cm_resolve_default(slot, escape) — a merge default: an
# AppendableAttributeValue's inner value, escaped
FN _cm_resolve_default
    ENTER
    mov rbx, rsi
    mov rax, [rdi + SLOT_T]
    mov rdx, [rdi + SLOT_A]
    mov rcx, [rdi + SLOT_B]
    cmp rax, V_OBJECT
    jne 1f
    cmp rdx, OBJ_APPEND
    jne 1f
    mov rdi, [rcx + SLOT_T]         # the boxed value
    mov rsi, [rcx + SLOT_A]
    mov rdx, [rcx + SLOT_B]
    mov rcx, rbx
    call _cm_escape_value
1:  LEAVE

# bool _cm_is_append(slot)
_cm_is_append:
    xor eax, eax
    cmp qword ptr [rdi + SLOT_T], V_OBJECT
    jne 1f
    cmp qword ptr [rdi + SLOT_A], OBJ_APPEND
    sete al
1:  ret

# ARR _attrs_merge(bag, defaults|0, escape) — ComponentAttributeBag::merge():
# "class" and "style" (and prepends() defaults) are joined with the
# defaults, everything else overrides them
#   rbx bag, r12 defaults, r13 escape, r14 escaped defaults, r15 index,
#   L24 entry, L25 style?, L26/L27 default string, L28 default kept?
#   [rsp]: 0 appendables, 8 others, 16..32 value, 40/48 string, 56 kept?
FN _attrs_merge
    ENTER 96
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov edi, 8
    call _arr_new
    mov r14, rax                    # escaped defaults
    mov edi, 8
    call _arr_new
    mov [rsp + 0], rax              # appendable attributes
    mov edi, 8
    call _arr_new
    mov [rsp + 8], rax              # the others
    xor r15d, r15d
    test r12, r12
    jz 5f
1:  cmp r15, [r12 + ARR_COUNT]      # defaults: escape all but Appendables
    jae 5f
    ENTRY rax, r12, r15
    mov [rbp + L24], rax
    inc r15
    lea rdi, [rax + ENT_VAL]
    call _cm_is_append
    test rax, rax
    jnz 2f
    mov rax, [rbp + L24]
    mov rdi, [rax + ENT_VAL + SLOT_T]
    mov rsi, [rax + ENT_VAL + SLOT_A]
    mov rdx, [rax + ENT_VAL + SLOT_B]
    mov rcx, r13
    call _cm_escape_value
    mov [rsp + 16], rax
    mov [rsp + 24], rdx
    mov [rsp + 32], rcx
    mov rax, [rbp + L24]
    mov rdi, r14
    mov rsi, [rax + ENT_KEY + SLOT_T]
    mov rdx, [rax + ENT_KEY + SLOT_A]
    mov rcx, [rax + ENT_KEY + SLOT_B]
    call _arr_slot
    mov rdi, rax
    mov rsi, [rsp + 16]
    mov rdx, [rsp + 24]
    mov rcx, [rsp + 32]
    call _cm_store
    jmp 1b
2:  mov rdi, r14
    mov rsi, [rbp + L24]
    call _cm_set_entry
    jmp 1b
5:  xor r15d, r15d                  # partition the bag
6:  test rbx, rbx
    jz 20f
    cmp r15, [rbx + ARR_COUNT]
    jae 20f
    ENTRY rax, rbx, r15
    mov [rbp + L24], rax
    inc r15
    mov rdi, rax
    LSTR rsi, "class"
    call _cm_key_is
    mov qword ptr [rbp + L25], 0    # style?
    test rax, rax
    jnz 8f
    mov rdi, [rbp + L24]
    LSTR rsi, "style"
    call _cm_key_is
    mov qword ptr [rbp + L25], 1
    test rax, rax
    jnz 8f
    mov qword ptr [rbp + L25], 0
    mov rax, [rbp + L24]
    mov rdi, r14
    mov rsi, [rax + ENT_KEY + SLOT_T]
    mov rdx, [rax + ENT_KEY + SLOT_A]
    mov rcx, [rax + ENT_KEY + SLOT_B]
    call _arr_find
    test rax, rax
    jz 7f
    mov rdi, rax
    call _cm_is_append
    test rax, rax
    jnz 8f
7:  mov rdi, [rsp + 8]              # not appendable
    mov rsi, [rbp + L24]
    call _cm_set_entry
    jmp 6b
8:  # appendable: implode(' ', array_unique(array_filter([default, value])))
    mov rax, [rbp + L24]
    mov rdi, r14
    mov rsi, [rax + ENT_KEY + SLOT_T]
    mov rdx, [rax + ENT_KEY + SLOT_A]
    mov rcx, [rax + ENT_KEY + SLOT_B]
    call _arr_find
    mov qword ptr [rbp + L26], 0    # default (ptr, len) in L26/L27
    mov qword ptr [rbp + L27], 0
    mov qword ptr [rbp + L28], 0    # default kept?
    test rax, rax
    jz 10f
    mov rdi, rax
    mov rsi, r13
    call _cm_resolve_default
    mov [rsp + 16], rax
    mov [rsp + 24], rdx
    mov [rsp + 32], rcx
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    call _val_truthy
    mov [rbp + L28], rax
    mov rdi, [rsp + 16]
    mov rsi, [rsp + 24]
    mov rdx, [rsp + 32]
    call _val_to_str
    mov [rbp + L26], rax
    mov [rbp + L27], rdx
    cmp qword ptr [rsp + 16], V_STR # a string default gets its ';'
    jne 10f
    cmp qword ptr [rbp + L25], 0
    je 10f
    cmp qword ptr [rbp + L27], 0
    je 10f
    mov rdi, [rbp + L26]
    mov rsi, [rbp + L27]
    call Lmerge_finish
    mov [rbp + L26], rax
    mov [rbp + L27], rdx
10: mov rax, [rbp + L24]
    mov rdi, [rax + ENT_VAL + SLOT_T]
    mov rsi, [rax + ENT_VAL + SLOT_A]
    mov rdx, [rax + ENT_VAL + SLOT_B]
    mov [rsp + 16], rdi
    mov [rsp + 24], rsi
    mov [rsp + 32], rdx
    call _val_to_str
    mov [rsp + 40], rax
    mov [rsp + 48], rdx
    cmp qword ptr [rbp + L25], 0
    je 11f
    mov rdi, rax
    mov rsi, rdx
    call Lmerge_finish              # style values always end in ';'
    mov [rsp + 40], rax
    mov [rsp + 48], rdx
    mov qword ptr [rsp + 56], 1     # ... and are then non-empty
    jmp 12f
11: mov rdi, [rsp + 16]
    mov rsi, [rsp + 24]
    mov rdx, [rsp + 32]
    call _val_truthy
    mov [rsp + 56], rax             # value kept?
12: LDG rax, _res_len
    mov [rsp + 16], rax             # build the joined string
    cmp qword ptr [rbp + L28], 0
    je 13f
    mov rdi, [rbp + L26]
    mov rsi, [rbp + L27]
    call _echo
13: cmp qword ptr [rsp + 56], 0
    je 15f
    cmp qword ptr [rbp + L28], 0
    je 14f
    mov rdx, [rsp + 48]             # array_unique
    cmp [rbp + L27], rdx
    jne 131f
    mov rdi, [rbp + L26]
    mov rsi, [rsp + 40]
    call _mem_eq
    test rax, rax
    jnz 15f
131: LSTR rdi, " "
    mov esi, 1
    call _echo
14: mov rdi, [rsp + 40]
    mov rsi, [rsp + 48]
    call _echo
15: mov rdi, [rsp + 16]
    call _capture_from
    mov [rsp + 40], rax
    mov [rsp + 48], rdx
    mov rax, [rbp + L24]
    mov rdi, [rsp + 0]
    mov rsi, [rax + ENT_KEY + SLOT_T]
    mov rdx, [rax + ENT_KEY + SLOT_A]
    mov rcx, [rax + ENT_KEY + SLOT_B]
    call _arr_slot
    mov rdi, rax
    mov esi, V_STR
    mov rdx, [rsp + 40]
    mov rcx, [rsp + 48]
    call _cm_store
    jmp 6b
20: mov edi, 8                      # array_merge(defaults, appendables + others)
    call _arr_new
    mov [rbp + L26], rax
    xor r15d, r15d
21: cmp r15, [r14 + ARR_COUNT]
    jae 23f
    ENTRY rax, r14, r15
    mov [rbp + L24], rax
    inc r15
    lea rdi, [rax + ENT_VAL]
    mov rsi, r13
    call _cm_resolve_default
    mov [rsp + 16], rax
    mov [rsp + 24], rdx
    mov [rsp + 32], rcx
    mov rax, [rbp + L24]
    mov rdi, [rbp + L26]
    mov rsi, [rax + ENT_KEY + SLOT_T]
    mov rdx, [rax + ENT_KEY + SLOT_A]
    mov rcx, [rax + ENT_KEY + SLOT_B]
    call _arr_slot
    mov rdi, rax
    mov rsi, [rsp + 16]
    mov rdx, [rsp + 24]
    mov rcx, [rsp + 32]
    call _cm_store
    jmp 21b
23: mov rdi, [rsp + 0]
    mov rsi, [rbp + L26]
    call Lmerge_into
    mov rdi, [rsp + 8]
    mov rsi, [rbp + L26]
    call Lmerge_into
    mov rax, [rbp + L26]
    LEAVE

# (ptr, len) Str::finish(s, ';')
Lmerge_finish:
    test rsi, rsi
    jz 1f
    cmp byte ptr [rdi + rsi - 1], 59
    jne 1f
    mov rax, rdi
    mov rdx, rsi
    ret
1:  LSTR rdx, ";"
    mov ecx, 1
    jmp _cm_concat

# copy every entry of ARR rdi into ARR rsi
Lmerge_into:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    xor r13d, r13d
1:  cmp r13, [rbx + ARR_COUNT]
    jae 9f
    ENTRY r14, rbx, r13
    inc r13
    mov rdi, r12
    mov rsi, r14
    call _cm_set_entry
    jmp 1b
9:  LEAVE

# ARR _cm_keys_of(argv, argc) — the keys argument: an array's values, or
# the arguments themselves (Arr::wrap / func_get_args)
FN _cm_keys_of
    ENTER
    mov rbx, rdi
    mov r12, rsi
    test r12, r12
    jz 5f
    cmp qword ptr [rbx + SLOT_T], V_ARRAY
    jne 5f
    mov rax, [rbx + SLOT_A]
    LEAVE
5:  mov edi, 8
    call _arr_new
    mov r13, rax
    xor r14d, r14d
6:  cmp r14, r12
    jae 8f
    mov rdi, r13
    call _arr_push
    imul rcx, r14, SLOT_SIZE
    add rcx, rbx
    mov rdi, rax
    mov rsi, [rcx + SLOT_T]
    mov rdx, [rcx + SLOT_A]
    mov rcx, [rcx + SLOT_B]
    call _cm_store
    inc r14
    jmp 6b
8:  mov rax, r13
    LEAVE

# bool _cm_in_values(ARR, entry) — the entry's key equals one of the ARR's
# values (as strings)
FN _cm_in_values
    ENTER
    mov rbx, rdi
    mov rdi, rsi
    call _cm_key_str
    mov r12, rax
    mov r13, rdx
    xor r14d, r14d
1:  cmp r14, [rbx + ARR_COUNT]
    jae 8f
    ENTRY r15, rbx, r14
    inc r14
    mov rdi, [r15 + ENT_VAL + SLOT_T]
    mov rsi, [r15 + ENT_VAL + SLOT_A]
    mov rdx, [r15 + ENT_VAL + SLOT_B]
    call _val_to_str
    cmp rdx, r13
    jne 1b
    mov rdi, rax
    mov rsi, r12
    mov rdx, r13
    call _mem_eq
    test rax, rax
    jz 1b
    mov eax, 1
    LEAVE
8:  xor eax, eax
    LEAVE

# bool _cm_starts_any(ARR needles, entry) — Str::startsWith(key, needles)
FN _cm_starts_any
    ENTER
    mov rbx, rdi
    mov rdi, rsi
    call _cm_key_str
    mov r12, rax
    mov r13, rdx
    xor r14d, r14d
1:  cmp r14, [rbx + ARR_COUNT]
    jae 8f
    ENTRY r15, rbx, r14
    inc r14
    mov rdi, [r15 + ENT_VAL + SLOT_T]
    mov rsi, [r15 + ENT_VAL + SLOT_A]
    mov rdx, [r15 + ENT_VAL + SLOT_B]
    call _val_to_str
    test rdx, rdx                   # "" never matches
    jz 1b
    cmp rdx, r13
    ja 1b
    mov rsi, rax
    mov rdi, r12
    call _mem_eq
    test rax, rax
    jz 1b
    mov eax, 1
    LEAVE
8:  xor eax, eax
    LEAVE

# (t, a, b) _cm_filter(recv, argv, argc, mode) — a new bag with the entries
# that pass: 0 only(keys), 1 except(keys), 2 whereStartsWith, 3 whereDoesntStartWith
FN _cm_filter
    ENTER 32
    mov rbx, [rdi + SLOT_B]         # bag
    mov r12, rcx
    mov rdi, rsi
    mov rsi, rdx
    call _cm_keys_of
    mov r13, rax
    mov edi, 8
    call _arr_new
    mov r14, rax
    xor r15d, r15d
1:  cmp r15, [rbx + ARR_COUNT]
    jae 8f
    ENTRY rax, rbx, r15
    mov [rbp + L24], rax
    inc r15
    mov rdi, r13
    mov rsi, rax
    cmp r12, 2
    jae 2f
    call _cm_in_values
    jmp 3f
2:  call _cm_starts_any
3:  mov rcx, r12                    # modes 1 and 3 negate
    and ecx, 1
    xor rax, rcx
    test rax, rax
    jz 1b
    mov rdi, r14
    mov rsi, [rbp + L24]
    call _cm_set_entry
    jmp 1b
8:  BAG_RESULT r14
    LEAVE

# --- methods: (t, a, b) handler(recv_slot, argv, argc) -----------------------
FN _am_only
    xor ecx, ecx
    jmp _cm_filter
FN _am_except
    mov ecx, 1
    jmp _cm_filter
FN _am_where_starts_with
    mov ecx, 2
    jmp _cm_filter
FN _am_where_doesnt_start_with
    mov ecx, 3
    jmp _cm_filter

# $attributes->merge(array $defaults = [], $escape = true)
FN _am_merge
    ENTER
    mov rbx, [rdi + SLOT_B]
    xor r12d, r12d                  # defaults
    mov r13d, 1                     # escape
    test rdx, rdx
    jz 2f
    cmp qword ptr [rsi + SLOT_T], V_ARRAY
    jne 1f
    mov r12, [rsi + SLOT_A]
1:  cmp rdx, 2
    jb 2f
    mov rdi, [rsi + SLOT_SIZE + SLOT_T]
    mov rdx, [rsi + SLOT_SIZE + SLOT_B]
    mov rsi, [rsi + SLOT_SIZE + SLOT_A]
    call _val_truthy
    mov r13, rax
2:  mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call _attrs_merge
    BAG_RESULT rax
    LEAVE

# $attributes->class($list) / ->style($list): merge([name => css])
FN _am_class
    xor ecx, ecx
    jmp Lam_css
FN _am_style
    mov ecx, 1
Lam_css:
    ENTER
    mov rbx, [rdi + SLOT_B]
    mov r12, rcx
    mov edi, V_NULL
    xor r8d, r8d
    xor r9d, r9d
    test rdx, rdx
    jz 1f
    mov rdi, [rsi + SLOT_T]
    mov r8, [rsi + SLOT_A]
    mov r9, [rsi + SLOT_B]
1:  mov rsi, r8
    mov rdx, r9
    mov rcx, r12
    call _cm_css
    mov r13, rax
    mov r14, rdx
    mov edi, 1
    call _arr_new
    mov r15, rax
    mov rdi, rax
    mov ecx, V_STR
    mov r8, r13
    mov r9, r14
    LSTR rsi, "class"
    test r12, r12
    jz 2f
    LSTR rsi, "style"
2:  mov edx, 5
    call _cm_set
    mov rdi, rbx
    mov rsi, r15
    mov edx, 1
    call _attrs_merge
    BAG_RESULT rax
    LEAVE

# $attributes->has(...$keys) / ->hasAny(...$keys)
FN _am_has
    xor ecx, ecx
    jmp Lam_has
FN _am_has_any
    mov ecx, 1
Lam_has:
    ENTER
    mov rbx, [rdi + SLOT_B]
    mov r12, rcx
    mov rdi, rsi
    mov rsi, rdx
    call _cm_keys_of
    mov r13, rax
    xor r14d, r14d
1:  cmp r14, [r13 + ARR_COUNT]
    jae 7f
    ENTRY r15, r13, r14
    inc r14
    mov rdi, rbx
    mov rsi, [r15 + ENT_VAL + SLOT_T]
    mov rdx, [r15 + ENT_VAL + SLOT_A]
    mov rcx, [r15 + ENT_VAL + SLOT_B]
    call _arr_find
    xor ecx, ecx
    test rax, rax
    setne cl
    mov rax, rcx
    cmp rax, r12                    # has: stop at a miss; hasAny: at a hit
    je 8f
    jmp 1b
7:  mov rax, r12                    # all checked: has => true, hasAny => false
    xor rax, 1
8:  mov rdx, rax
    mov eax, V_BOOL
    xor ecx, ecx
    LEAVE

# $attributes->get($key, $default = null)
FN _am_get
    ENTER
    mov rbx, [rdi + SLOT_B]
    mov r12, rsi
    mov r13, rdx
    test r13, r13
    jz 8f
    mov rdi, rbx
    mov rsi, [r12 + SLOT_T]
    mov rdx, [r12 + SLOT_A]
    mov rcx, [r12 + SLOT_B]
    call _arr_find
    test rax, rax
    jz 7f
    cmp qword ptr [rax + SLOT_T], V_NULL # ?? : null counts as missing
    je 7f
    mov rdx, [rax + SLOT_A]
    mov rcx, [rax + SLOT_B]
    mov rax, [rax + SLOT_T]
    LEAVE
7:  cmp r13, 2
    jb 8f
    mov rax, [r12 + SLOT_SIZE + SLOT_T]
    mov rdx, [r12 + SLOT_SIZE + SLOT_A]
    mov rcx, [r12 + SLOT_SIZE + SLOT_B]
    LEAVE
8:  mov eax, V_NULL
    xor edx, edx
    xor ecx, ecx
    LEAVE

# $attributes->first($default = null)
FN _am_first
    mov rax, [rdi + SLOT_B]
    cmp qword ptr [rax + ARR_COUNT], 0
    je 1f
    mov rax, [rax + ARR_ENTRIES]
    mov rdx, [rax + ENT_VAL + SLOT_A]
    mov rcx, [rax + ENT_VAL + SLOT_B]
    mov rax, [rax + ENT_VAL + SLOT_T]
    ret
1:  test rdx, rdx
    jz 2f
    mov rax, [rsi + SLOT_T]
    mov rdx, [rsi + SLOT_A]
    mov rcx, [rsi + SLOT_B]
    ret
2:  mov eax, V_NULL
    xor edx, edx
    xor ecx, ecx
    ret

# $attributes->prepends($value) — an AppendableAttributeValue
FN _am_prepends
    ENTER
    mov rbx, rsi
    mov r12, rdx
    mov edi, SLOT_SIZE
    call _arena_alloc
    test rax, rax
    jz 8f
    mov r13, rax
    mov qword ptr [rax], 0
    mov qword ptr [rax + 8], 0
    mov qword ptr [rax + 16], 0
    test r12, r12
    jz 1f
    mov rdi, rax
    mov rsi, [rbx + SLOT_T]
    mov rdx, [rbx + SLOT_A]
    mov rcx, [rbx + SLOT_B]
    call _cm_store
1:  mov eax, V_OBJECT
    mov edx, OBJ_APPEND
    mov rcx, r13
    LEAVE
8:  mov eax, V_NULL
    xor edx, edx
    xor ecx, ecx
    LEAVE

# $attributes->isEmpty() / ->isNotEmpty(): trim((string) $this) === ''
FN _am_is_empty
    mov ecx, 1
    jmp Lam_empty
FN _am_is_not_empty
    xor ecx, ecx
Lam_empty:
    ENTER
    mov rbx, rcx
    mov rdi, [rdi + SLOT_B]
    call _attrs_to_str
    xor eax, eax
    test rdx, rdx
    sete al
    xor rax, rbx
    xor rax, 1
    mov rdx, rax
    mov eax, V_BOOL
    xor ecx, ecx
    LEAVE

# $attributes->toHtml() — the string form, as a plain string
FN _am_to_html
    ENTER
    mov rdi, [rdi + SLOT_B]
    call _attrs_to_str
    mov rcx, rdx
    mov rdx, rax
    mov eax, V_STR
    LEAVE

# $attributes->all() / ->getAttributes() — the array
FN _am_all
    ENTER
    mov rdi, [rdi + SLOT_B]
    call _arr_clone
    mov rdx, rax
    mov eax, V_ARRAY
    xor ecx, ecx
    LEAVE

# --- slots (OBJ_SLOT) -----------------------------------------------------------
# $slot->isEmpty() / ->isNotEmpty() / ->toHtml()
FN _sm_is_empty
    mov rax, [rdi + SLOT_B]
    xor edx, edx
    cmp qword ptr [rax + CSLOT_LEN], 0
    sete dl
    jmp 1f
FN _sm_is_not_empty
    mov rax, [rdi + SLOT_B]
    xor edx, edx
    cmp qword ptr [rax + CSLOT_LEN], 0
    setne dl
1:  mov eax, V_BOOL
    xor ecx, ecx
    ret
FN _sm_to_html
    mov rax, [rdi + SLOT_B]
    mov rdx, [rax + CSLOT_PTR]
    mov rcx, [rax + CSLOT_LEN]
    mov eax, V_STR
    ret

# $slot->attributes — property getter (instance = CSLOT*)
FN _sp_attributes
    mov rcx, [rdi + CSLOT_ATTRS]
    mov eax, V_OBJECT
    mov edx, OBJ_ATTRS
    ret

# ---------------------------------------------------------------------------
#  Rendering a component
# ---------------------------------------------------------------------------
# cursor _comp_tag(at, end) — the renderer met a '<': render the component
# or slot tag there and return where to continue, or 0 if it is not one
FN _comp_tag
    ENTER
    mov rbx, rdi
    mov r12, rsi
    call _comp_tag_at
    cmp rax, TK_OPEN
    je 1f
    cmp rax, TK_SELF
    je 1f
    cmp rax, TK_SLOT
    je 2f
    xor eax, eax
    LEAVE
1:  mov rdi, rbx
    mov rsi, r12
    call _comp_component
    LEAVE
2:  mov rdi, rbx
    mov rsi, r12
    call _comp_slot
    LEAVE

# entry|0 _cm_registry(name_ptr, name_len) — a class component
FN _cm_registry
    ENTER
    mov rbx, rdi
    mov r12, rsi
    LA r13, _blade_components
1:  mov rdx, [r13]
    test rdx, rdx
    jz 8f
    mov rdi, rbx
    mov rsi, r12
    call _slice_eq_cstr
    test rax, rax
    jnz 9f
    add r13, 24
    jmp 1b
8:  xor r13d, r13d
9:  mov rax, r13
    LEAVE

# bool _cm_in_list(list_cstr, ptr, len) — ptr..len is one of the
# comma-separated names
FN _cm_in_list
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
1:  movzx eax, byte ptr [rbx]
    test eax, eax
    jz 8f
    mov r14, rbx                    # one name
2:  movzx eax, byte ptr [r14]
    test eax, eax
    jz 3f
    cmp eax, 44
    je 3f
    inc r14
    jmp 2b
3:  mov rax, r14
    sub rax, rbx
    cmp rax, r13
    jne 4f
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call _mem_eq
    test rax, rax
    jnz 9f
4:  movzx eax, byte ptr [r14]
    mov rbx, r14
    test eax, eax
    jz 8f
    inc rbx
    jmp 1b
8:  xor eax, eax
9:  LEAVE

# (ptr, len) _cm_anon_view(name_ptr, name_len) — an anonymous component's
# view: components/<name>, then <name>/index, then <name>/<last segment>
FN _cm_anon_view
    ENTER
    mov rbx, rdi
    mov r12, rsi
    LSTR rdi, "components."
    mov esi, 11
    mov rdx, rbx
    mov rcx, r12
    call _cm_concat
    mov r13, rax
    mov r14, rdx
    mov rdi, rax
    mov rsi, rdx
    call _view_load
    test rax, rax
    jnz 9f
    mov rdi, r13
    mov rsi, r14
    LSTR rdx, ".index"
    mov ecx, 6
    call _cm_concat
    mov rdi, rax
    mov rsi, rdx
    call _view_load
    test rax, rax
    jnz 9f
    mov r15, r12                    # the last '.' segment
1:  test r15, r15
    jz 2f
    cmp byte ptr [rbx + r15 - 1], 46
    je 2f
    dec r15
    jmp 1b
2:  mov rdi, r13
    mov rsi, r14
    LSTR rdx, "."
    mov ecx, 1
    call _cm_concat
    mov rdi, rax
    mov rsi, rdx
    lea rdx, [rbx + r15]
    mov rcx, r12
    sub rcx, r15
    call _cm_concat
    mov rdi, rax
    mov rsi, rdx
    call _view_load
9:  LEAVE

# void _cm_report(msg_cstr, name_ptr, name_len) — "Blade: <msg> [name]." on stderr
FN _cm_report
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov edi, 2
    LSTR rsi, "Blade: "
    mov edx, 7
    call _write_all
    mov rdi, rbx
    call _str_len
    mov rdx, rax
    mov rsi, rbx
    mov edi, 2
    call _write_all
    mov edi, 2
    LSTR rsi, " ["
    mov edx, 2
    call _write_all
    mov edi, 2
    mov rsi, r12
    mov rdx, r13
    call _write_all
    mov edi, 2
    LSTR rsi, "].\n"
    mov edx, 3
    call _write_all
    LEAVE

# (data, bag) _cm_build(list, count, params_cstr|0, all_bound) — evaluate
# a tag's attributes in the current scope. Anonymous components (params 0)
# get every attribute as data (camelCase keys) and in the bag; a class
# component's constructor parameters are data only, the rest bag only.
# Bound values are sanitized in the bag (all of them when all_bound).
#   rbx list, r12 count, r13 params, r14 all_bound, r15 data,
#   L24 bag, L25 index, L26 attr, L27 to data? / our bag, L28 entry
#   [rsp]: 0..16 value, 24/32 camel name
FN _cm_build
    ENTER 80
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov edi, 8
    call _arr_new
    mov r15, rax                    # data
    mov edi, 8
    call _arr_new
    mov [rbp + L24], rax            # bag
    mov qword ptr [rbp + L25], 0
1:  mov rax, [rbp + L25]
    cmp rax, r12
    jae 20f
    imul rcx, rax, AT_SIZE
    add rcx, rbx
    mov [rbp + L26], rcx
    inc qword ptr [rbp + L25]
    cmp qword ptr [rcx + AT_KIND], AK_SKIP
    je 1b
    mov rdi, rcx
    call _cm_value
    mov [rsp + 0], rax
    mov [rsp + 8], rdx
    mov [rsp + 16], rcx
    mov rax, [rbp + L26]
    mov rdi, [rax + AT_NAME]
    mov rsi, [rax + AT_NLEN]
    call _cm_camel
    mov [rsp + 24], rax
    mov [rsp + 32], rdx
    mov qword ptr [rbp + L27], 1    # to data?
    test r13, r13
    jz 2f
    mov rdi, r13
    mov rsi, rax
    call _cm_in_list
    mov [rbp + L27], rax
2:  cmp qword ptr [rbp + L27], 0
    je 3f
    mov rdi, r15
    mov rsi, [rsp + 24]
    mov rdx, [rsp + 32]
    mov rcx, [rsp + 0]
    mov r8, [rsp + 8]
    mov r9, [rsp + 16]
    call _cm_set
    test r13, r13                   # class component: data only
    jnz 1b
3:  mov rdi, [rsp + 0]
    mov rsi, [rsp + 8]
    mov rdx, [rsp + 16]
    test r14, r14
    jnz 4f
    mov rax, [rbp + L26]
    mov rax, [rax + AT_KIND]
    cmp rax, AK_STATIC
    je 5f
    cmp rax, AK_BOOL
    je 5f
4:  call _cm_sanitize
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
5:  mov rcx, rdi
    mov r8, rsi
    mov r9, rdx
    mov rax, [rbp + L26]
    mov rsi, [rax + AT_NAME]
    mov rdx, [rax + AT_NLEN]
    mov rdi, [rbp + L24]
    call _cm_set
    jmp 1b
20: # {{ $attributes }} forwarded: the parent bag merged with ours
    mov rdi, [rbp + L24]
    LSTR rsi, "attributes"
    mov edx, 10
    call _cm_find
    test rax, rax
    jz 29f
    cmp qword ptr [rax + SLOT_T], V_OBJECT
    jne 29f
    cmp qword ptr [rax + SLOT_A], OBJ_ATTRS
    jne 29f
    mov rax, [rax + SLOT_B]         # the parent bag
    mov [rbp + L26], rax
    mov edi, 8
    call _arr_new
    mov [rbp + L27], rax            # ours, without "attributes"
    mov qword ptr [rbp + L25], 0
21: mov rax, [rbp + L25]
    mov rcx, [rbp + L24]
    cmp rax, [rcx + ARR_COUNT]
    jae 22f
    ENTRY rdx, rcx, rax
    mov [rbp + L28], rdx
    inc qword ptr [rbp + L25]
    mov rdi, rdx
    LSTR rsi, "attributes"
    call _cm_key_is
    test rax, rax
    jnz 21b
    mov rdi, [rbp + L27]
    mov rsi, [rbp + L28]
    call _cm_set_entry
    jmp 21b
22: mov rdi, [rbp + L26]
    mov rsi, [rbp + L27]
    xor edx, edx
    call _attrs_merge
    mov [rbp + L24], rax
29: mov rax, r15
    mov rdx, [rbp + L24]
    LEAVE

# CSLOT* _cm_new_slot(ptr, len, attrs ARR|0)
FN _cm_new_slot
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    test r13, r13
    jnz 1f
    mov edi, 1
    call _arr_new
    mov r13, rax
1:  mov edi, CSLOT_SIZE
    call _arena_alloc
    test rax, rax
    jz 9f
    mov [rax + CSLOT_PTR], rbx
    mov [rax + CSLOT_LEN], r12
    mov [rax + CSLOT_ATTRS], r13
9:  LEAVE

# (ptr, len) _cm_render_body(ptr, len) — render a tag's body and take the
# output, trimmed (ob_start() ... trim(ob_get_clean()))
FN _cm_render_body
    ENTER
    LDG rbx, _res_len
    call _render
    mov rdi, rbx
    call _capture_from
    mov rdi, rax
    mov rsi, rdx
    call _trim
    LEAVE

# cursor _comp_component(at, end) — <x-name ...> ... </x-name> or <x-name/>
#   rbx at, r12 end, r13/r14 name, r15 attrs ptr / index / view name,
#   L24 attrs len / attr, L25/L26 body, L27 after, L28 attribute list
#   [rsp]: 0 count, 8 data, 16 bag, 24 registry entry, 32/40 view,
#          48 named slots, 56 default slot, 64/72 saved frame, 80 all bound,
#          96 end of the tag
FN _comp_component
    ENTER 144
    mov rbx, rdi
    mov r12, rsi
    LA rcx, _ctag
    mov r10, [rcx + TG_KIND]
    mov r13, [rcx + TG_NAME]
    mov r14, [rcx + TG_NLEN]
    mov r15, [rcx + TG_ATTRS]
    mov rax, [rcx + TG_ALEN]
    mov [rbp + L24], rax
    mov rax, [rcx + TG_AFTER]
    mov [rbp + L27], rax
    mov qword ptr [rbp + L25], 0    # body
    mov qword ptr [rbp + L26], 0
    mov [rsp + 96], rax             # end of the tag (for _last_tag_end)
    cmp r10, TK_SELF
    je 2f
    mov rdi, rax                    # the matching closing tag
    mov rsi, r12
    call _comp_find_close
    test rax, rax
    jz 90f
    mov rcx, [rbp + L27]
    mov [rbp + L25], rcx
    sub rax, rcx
    mov [rbp + L26], rax
    mov [rbp + L27], rdx
    mov [rsp + 96], rdx
    mov rdi, rcx                    # "?>" eats the newline after the tag
    lea rsi, [rcx + rax]
    call _skip_nl
    mov rcx, [rbp + L25]
    add rcx, [rbp + L26]
    sub rcx, rax
    mov [rbp + L26], rcx
    mov [rbp + L25], rax
2:  mov rdi, r15
    mov rsi, [rbp + L24]
    call _comp_parse_attrs
    mov [rbp + L28], rax
    mov [rsp + 0], rdx              # count
    mov qword ptr [rsp + 80], 0     # all bound (dynamic)
    mov qword ptr [rsp + 24], 0     # registry entry
    mov qword ptr [rsp + 32], 0     # view
    mov qword ptr [rsp + 40], 0
    mov rdi, r13
    mov rsi, r14
    LSTR rdx, "dynamic-component"
    call _slice_eq_cstr
    test rax, rax
    jz 4f
    xor r15d, r15d                  # <x-dynamic-component component="...">
3:  cmp r15, [rsp + 0]
    jae 85f
    imul rax, r15, AT_SIZE
    add rax, [rbp + L28]
    mov [rbp + L24], rax
    inc r15
    mov rdi, [rax + AT_NAME]
    mov rsi, [rax + AT_NLEN]
    LSTR rdx, "component"
    call _slice_eq_cstr
    test rax, rax
    jz 3b
    mov rdi, [rbp + L24]
    call _cm_value
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    call _val_to_str
    mov r13, rax
    mov r14, rdx
    mov rax, [rbp + L24]
    mov qword ptr [rax + AT_KIND], AK_SKIP
    mov qword ptr [rsp + 80], 1
4:  mov rdi, r13                    # a class, or an anonymous view?
    mov rsi, r14
    call _cm_registry
    mov [rsp + 24], rax
    test rax, rax
    jnz 5f
    mov rdi, r13
    mov rsi, r14
    call _cm_anon_view
    mov [rsp + 32], rax
    mov [rsp + 40], rdx
    test rax, rax
    jz 85f
5:  mov rdi, [rbp + L28]            # the attributes, in the parent's scope
    mov rsi, [rsp + 0]
    mov rdx, [rsp + 24]
    test rdx, rdx
    jz 6f
    mov rdx, [rdx + 16]             # constructor parameters
6:  mov rcx, [rsp + 80]
    call _cm_build
    mov [rsp + 8], rax              # data
    mov [rsp + 16], rdx             # bag
    mov rdi, rax
    call _cm_push                   # startComponent()
    xor edi, edi                    # the default slot: the rendered body
    xor esi, esi
    cmp qword ptr [rbp + L25], 0
    je 7f
    mov rdi, [rbp + L25]
    mov rsi, [rbp + L26]
    call _cm_render_body
    mov rdi, rax
    mov rsi, rdx
7:  xor edx, edx
    call _cm_new_slot
    mov [rsp + 56], rax
    call _cm_pop                    # renderComponent()
    mov [rsp + 48], rax             # named slots
    mov rdi, [rsp + 8]
    call _cm_cur_push
    call _view_frame_push_isolated
    mov [rsp + 64], rax
    mov [rsp + 72], rdx
    mov rax, [rsp + 24]
    test rax, rax
    jz 10f
    mov rax, [rax + 8]              # class: the handler binds its properties
    mov rdi, [rsp + 8]              # and names its view
    call rax
    mov r15, rax
    LSTR rdi, "componentName"
    mov esi, 13
    mov edx, V_STR
    mov rcx, r13
    mov r8, r14
    call _cm_bind
    test r15, r15                   # shouldRender() false
    jz 12f
    mov rdi, r15
    call _str_len
    mov rsi, rax
    mov rdi, r15
    call _view_load
    mov [rsp + 32], rax
    mov [rsp + 40], rdx
    test rax, rax
    jnz 12f
    LSTR rdi, "View not found for component"
    mov rsi, r13
    mov rdx, r14
    call _cm_report
    jmp 12f
10: mov rdi, [rsp + 8]              # anonymous: forwarded attributes,
    LSTR rsi, "attributes"          # then the data, as variables
    mov edx, 10
    call _cm_find
    test rax, rax
    jz 11f
    cmp qword ptr [rax + SLOT_T], V_OBJECT
    jne 11f
    cmp qword ptr [rax + SLOT_A], OBJ_ATTRS
    jne 11f
    mov rdi, [rax + SLOT_B]
    call _cm_bind_arr
11: mov rdi, [rsp + 8]
    call _cm_bind_arr
12: LSTR rdi, "attributes"
    mov esi, 10
    mov edx, V_OBJECT
    mov ecx, OBJ_ATTRS
    mov r8, [rsp + 16]
    call _cm_bind
    LSTR rdi, "slot"
    mov esi, 4
    mov edx, V_OBJECT
    mov ecx, OBJ_SLOT
    mov r8, [rsp + 56]
    call _cm_bind
    mov rdi, [rsp + 48]
    call _cm_bind_arr
    mov rdi, [rsp + 32]
    test rdi, rdi
    jz 13f
    mov rsi, [rsp + 40]
    call _render_file
13: mov rdi, [rsp + 64]
    mov rsi, [rsp + 72]
    call _view_frame_pop_isolated
    call _cm_cur_pop
    jmp 80f
85: LSTR rdi, "Unable to locate a class or view for component"
    mov rsi, r13
    mov rdx, r14
    call _cm_report
80: mov rdi, [rsp + 96]
    STG rdi, _last_tag_end
    mov rsi, r12
    call _skip_nl
    LEAVE
90: xor eax, eax
    LEAVE

# cursor _comp_slot(at, end) — <x-slot:name ...> or <x-slot name="..."> in a
# component's body: rendered now, handed to the component
#   rbx at, r12 end, r13/r14 tag name, r15 attrs ptr / index / slot,
#   L24 attrs len / attr / stack entry, L25 after the tag, L26 contents end,
#   L27 after </x-slot>, L28 attribute list
#   [rsp]: 0 count, 8/16 slot name, 24 slot attributes
FN _comp_slot
    ENTER 80
    mov rbx, rdi
    mov r12, rsi
    LA rcx, _ctag
    mov r13, [rcx + TG_NAME]
    mov r14, [rcx + TG_NLEN]
    mov r15, [rcx + TG_ATTRS]
    mov rax, [rcx + TG_ALEN]
    mov [rbp + L24], rax
    mov rax, [rcx + TG_AFTER]
    mov [rbp + L25], rax
    mov rdi, rax
    mov rsi, r12
    call _comp_find_close
    test rax, rax
    jz 90f
    mov [rbp + L26], rax            # contents end
    mov [rbp + L27], rdx            # after </x-slot>
    mov rdi, r15
    mov rsi, [rbp + L24]
    call _comp_parse_attrs
    mov [rbp + L28], rax
    mov [rsp + 0], rdx
    LSTR rax, "slot"                # the slot's name
    mov [rsp + 8], rax
    mov qword ptr [rsp + 16], 4
    cmp r14, 5
    jb 3f
    lea rdi, [r13 + 5]              # <x-slot:name>: kebab-case => camelCase
    lea rsi, [r14 - 5]
    mov [rsp + 8], rdi
    mov [rsp + 16], rsi
    mov edx, 45
    call Lslot_has_dash
    test rax, rax
    jz 5f
    mov rdi, [rsp + 8]
    mov rsi, [rsp + 16]
    call _cm_camel
    mov [rsp + 8], rax
    mov [rsp + 16], rdx
    jmp 5f
3:  xor r15d, r15d                  # name="..." / :name="..."
4:  cmp r15, [rsp + 0]
    jae 5f
    imul rax, r15, AT_SIZE
    add rax, [rbp + L28]
    mov [rbp + L24], rax
    inc r15
    mov rdi, [rax + AT_NAME]
    mov rsi, [rax + AT_NLEN]
    LSTR rdx, "name"
    call _slice_eq_cstr
    test rax, rax
    jz 4b
    mov rax, [rbp + L24]
    cmp qword ptr [rax + AT_KIND], AK_BOOL
    je 4b
    mov rdi, rax
    call _cm_value
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    call _val_to_str
    mov [rsp + 8], rax
    mov [rsp + 16], rdx
    mov rax, [rbp + L24]
    mov qword ptr [rax + AT_KIND], AK_SKIP
5:  mov rdi, [rbp + L28]            # its attributes
    mov rsi, [rsp + 0]
    xor edx, edx
    xor ecx, ecx
    call _cm_build
    mov [rsp + 24], rdx
    LSTR rdi, " "                   # " @slot(...) "
    mov esi, 1
    call _echo
    mov rdi, [rbp + L25]
    mov rsi, [rbp + L26]
    sub rsi, rdi
    call _cm_render_body
    mov rdi, rax
    mov rsi, rdx
    mov rdx, [rsp + 24]
    call _cm_new_slot
    mov r15, rax
    LDG rax, _comp_top              # into the innermost component's slots
    test rax, rax
    jz 8f
    cmp rax, MAX_COMP
    ja 8f
    dec rax
    shl rax, 4
    LA rcx, _comp_stack
    add rax, rcx
    mov [rbp + L24], rax
    mov rdi, [rax + CE_SLOTS]
    test rdi, rdi
    jnz 6f
    mov edi, 4
    call _arr_new
    mov rcx, [rbp + L24]
    mov [rcx + CE_SLOTS], rax
    mov rdi, rax
6:  mov rsi, [rsp + 8]
    mov rdx, [rsp + 16]
    mov ecx, V_OBJECT
    mov r8d, OBJ_SLOT
    mov r9, r15
    call _cm_set
8:  mov rax, [rbp + L27]
    STG rax, _last_tag_end
    mov rdi, rax
    mov rsi, r12
    call _skip_nl
    LEAVE
90: xor eax, eax
    LEAVE

# bool Lslot_has_dash(ptr, len, c)
Lslot_has_dash:
1:  test rsi, rsi
    jz 8f
    movzx eax, byte ptr [rdi]
    inc rdi
    dec rsi
    cmp eax, edx
    jne 1b
    mov eax, 1
    ret
8:  xor eax, eax
    ret

# --- the component stacks ---------------------------------------------------
# void _cm_push(data) — a component whose body renders next
FN _cm_push
    LDG rax, _comp_top
    cmp rax, MAX_COMP
    jae 9f
    mov rcx, rax
    shl rcx, 4
    LA rdx, _comp_stack
    add rcx, rdx
    mov [rcx + CE_DATA], rdi
    mov qword ptr [rcx + CE_SLOTS], 0
9:  inc rax
    STG rax, _comp_top
    ret

# slots|0 _cm_pop()
FN _cm_pop
    LDG rcx, _comp_top
    xor eax, eax
    test rcx, rcx
    jz 9f
    dec rcx
    STG rcx, _comp_top
    cmp rcx, MAX_COMP
    jae 9f
    shl rcx, 4
    LA rdx, _comp_stack
    mov rax, [rdx + rcx + CE_SLOTS]
9:  ret

# void _cm_cur_push(data) / _cm_cur_pop() — components whose view renders
FN _cm_cur_push
    LDG rax, _comp_cur_top
    cmp rax, MAX_COMP
    jae 9f
    LA rcx, _comp_cur
    mov [rcx + rax*8], rdi
9:  inc rax
    STG rax, _comp_cur_top
    ret
FN _cm_cur_pop
    LDG rax, _comp_cur_top
    test rax, rax
    jz 9f
    dec rax
    STG rax, _comp_cur_top
9:  ret

# slot|0 _cm_consume(key_ptr, key_len) — getConsumableComponentData(): the
# rendering components' data (innermost first), then the enclosing
# components that are still collecting their bodies
FN _cm_consume
    ENTER
    mov rbx, rdi
    mov r12, rsi
    LDG r13, _comp_cur_top
    cmp r13, MAX_COMP
    jbe 1f
    mov r13d, MAX_COMP
1:  test r13, r13
    jz 3f
    dec r13
    LA rax, _comp_cur
    mov rdi, [rax + r13*8]
    mov rsi, rbx
    mov rdx, r12
    call _cm_find
    test rax, rax
    jnz 9f
    jmp 1b
3:  LDG r13, _comp_top
    cmp r13, MAX_COMP
    jbe 4f
    mov r13d, MAX_COMP
4:  test r13, r13
    jz 8f
    dec r13
    mov rax, r13
    shl rax, 4
    LA rcx, _comp_stack
    mov rdi, [rcx + rax + CE_DATA]
    mov rsi, rbx
    mov rdx, r12
    call _cm_find
    test rax, rax
    jnz 9f
    jmp 4b
8:  xor eax, eax
9:  LEAVE

# ---------------------------------------------------------------------------
#  @props / @aware (cursor handler(at, end), the directive in _dir_tok)
# ---------------------------------------------------------------------------
# bool _cm_is_unset(slot) — null or undefined
_cm_is_unset:
    mov rax, [rdi + SLOT_T]
    cmp rax, V_NULL
    je 1f
    cmp rax, -1
    je 1f
    xor eax, eax
    ret
1:  mov eax, 1
    ret

# @props(['type' => 'info', 'message']) — declared props become variables
# (attributes first, then the defaults) and leave $attributes; whatever
# stays in $attributes is no longer a variable
#   rbx props, r12 end, r13 bag, r14 prop names, r15 index,
#   L24 entry, L25 remaining attributes, L26 variable slot; [rsp]: 0/8 name
FN _bd_props
    ENTER 64
    mov r12, rsi
    LA rax, _dir_tok
    mov rdi, [rax + DT_ARGS]
    mov rsi, [rax + DT_ALEN]
    test rdi, rdi
    jz 99f
    call _blade_eval
    cmp rax, V_ARRAY
    jne 99f
    mov rbx, rdx                    # the props
    LSTR rdi, "attributes"          # $attributes ??= new ComponentAttributeBag
    mov esi, 10
    call _var_find
    xor r13d, r13d
    test rax, rax
    jz 1f
    cmp qword ptr [rax + SLOT_T], V_OBJECT
    jne 1f
    cmp qword ptr [rax + SLOT_A], OBJ_ATTRS
    jne 1f
    mov r13, [rax + SLOT_B]
1:  test r13, r13
    jnz 2f
    mov edi, 1
    call _arr_new
    mov r13, rax
2:  mov edi, 8                      # the prop names, and their kebab-case
    call _arr_new
    mov r14, rax
    xor r15d, r15d
3:  cmp r15, [rbx + ARR_COUNT]
    jae 5f
    ENTRY rax, rbx, r15
    mov [rbp + L24], rax
    inc r15
    cmp qword ptr [rax + ENT_KEY + SLOT_T], V_INT
    jne 4f
    mov rdi, [rax + ENT_VAL + SLOT_T]
    mov rsi, [rax + ENT_VAL + SLOT_A]
    mov rdx, [rax + ENT_VAL + SLOT_B]
    call _val_to_str
    jmp 41f
4:  mov rdi, rax
    call _cm_key_str
41: mov [rsp + 0], rax
    mov [rsp + 8], rdx
    mov rdi, r14
    call _arr_push
    mov rdi, rax
    mov esi, V_STR
    mov rdx, [rsp + 0]
    mov rcx, [rsp + 8]
    call _cm_store
    mov rdi, [rsp + 0]
    mov rsi, [rsp + 8]
    call _cm_kebab
    mov [rsp + 0], rax
    mov [rsp + 8], rdx
    mov rdi, r14
    call _arr_push
    mov rdi, rax
    mov esi, V_STR
    mov rdx, [rsp + 0]
    mov rcx, [rsp + 8]
    call _cm_store
    jmp 3b
5:  mov edi, 8                      # split the bag
    call _arr_new
    mov [rbp + L25], rax            # the remaining attributes
    xor r15d, r15d
6:  cmp r15, [r13 + ARR_COUNT]
    jae 8f
    ENTRY rax, r13, r15
    mov [rbp + L24], rax
    inc r15
    mov rdi, r14
    mov rsi, rax
    call _cm_in_values
    test rax, rax
    jnz 7f
    mov rdi, [rbp + L25]
    mov rsi, [rbp + L24]
    call _cm_set_entry
    jmp 6b
7:  mov rdi, [rbp + L24]            # $$key = $$key ?? $value
    call _cm_key_str
    mov rdi, rax
    mov rsi, rdx
    call _var_slot
    mov [rbp + L26], rax
    mov rdi, rax
    call _cm_is_unset
    test rax, rax
    jz 6b
    mov rax, [rbp + L24]
    mov rdi, [rbp + L26]
    mov rsi, [rax + ENT_VAL + SLOT_T]
    mov rdx, [rax + ENT_VAL + SLOT_A]
    mov rcx, [rax + ENT_VAL + SLOT_B]
    call _cm_store
    jmp 6b
8:  LSTR rdi, "attributes"
    mov esi, 10
    mov edx, V_OBJECT
    mov ecx, OBJ_ATTRS
    mov r8, [rbp + L25]
    call _cm_bind
    xor r15d, r15d                  # the defaults
9:  cmp r15, [rbx + ARR_COUNT]
    jae 11f
    ENTRY rax, rbx, r15
    mov [rbp + L24], rax
    inc r15
    cmp qword ptr [rax + ENT_KEY + SLOT_T], V_STR
    jne 9b
    mov rdi, rax
    call _cm_key_str
    mov rdi, rax
    mov rsi, rdx
    call _var_slot
    mov [rbp + L26], rax
    mov rdi, rax
    call _cm_is_unset
    test rax, rax
    jz 9b
    mov rax, [rbp + L24]
    mov rdi, [rbp + L26]
    mov rsi, [rax + ENT_VAL + SLOT_T]
    mov rdx, [rax + ENT_VAL + SLOT_A]
    mov rcx, [rax + ENT_VAL + SLOT_B]
    call _cm_store
    jmp 9b
11: xor r15d, r15d                  # attributes are not variables
12: mov rax, [rbp + L25]
    cmp r15, [rax + ARR_COUNT]
    jae 99f
    ENTRY rcx, rax, r15
    inc r15
    mov rdi, rcx
    call _cm_key_str
    mov [rsp + 0], rax
    mov [rsp + 8], rdx
    mov rdi, rax
    mov rsi, rdx
    call _var_find
    test rax, rax
    jz 12b
    mov rdi, [rsp + 0]
    mov rsi, [rsp + 8]
    call _var_slot
    mov qword ptr [rax], V_UNDEF
    mov qword ptr [rax + 8], 0
    mov qword ptr [rax + 16], 0
    jmp 12b
99: mov rdi, r12
    call _tok_next
    LEAVE

# @aware(['color' => 'gray']) — values from the enclosing components
#   rbx the list, r12 end, r13 entry, r15 index; [rsp]: 0/8 name, 16..32 value
FN _bd_aware
    ENTER 48
    mov r12, rsi
    LA rax, _dir_tok
    mov rdi, [rax + DT_ARGS]
    mov rsi, [rax + DT_ALEN]
    test rdi, rdi
    jz 99f
    call _blade_eval
    cmp rax, V_ARRAY
    jne 99f
    mov rbx, rdx
    xor r15d, r15d
1:  cmp r15, [rbx + ARR_COUNT]
    jae 99f
    ENTRY r13, rbx, r15
    inc r15
    cmp qword ptr [r13 + ENT_KEY + SLOT_T], V_STR
    jne 2f
    mov rdi, r13                    # 'name' => default
    call _cm_key_str
    mov [rsp + 0], rax
    mov [rsp + 8], rdx
    mov rax, [r13 + ENT_VAL + SLOT_T]
    mov rdx, [r13 + ENT_VAL + SLOT_A]
    mov rcx, [r13 + ENT_VAL + SLOT_B]
    jmp 3f
2:  mov rdi, [r13 + ENT_VAL + SLOT_T] # 'name' (default null)
    mov rsi, [r13 + ENT_VAL + SLOT_A]
    mov rdx, [r13 + ENT_VAL + SLOT_B]
    call _val_to_str
    mov [rsp + 0], rax
    mov [rsp + 8], rdx
    mov eax, V_NULL
    xor edx, edx
    xor ecx, ecx
3:  mov [rsp + 16], rax
    mov [rsp + 24], rdx
    mov [rsp + 32], rcx
    mov rdi, [rsp + 0]
    mov rsi, [rsp + 8]
    call _cm_consume
    test rax, rax
    jz 4f
    mov rdx, [rax + SLOT_A]
    mov rcx, [rax + SLOT_B]
    mov rax, [rax + SLOT_T]
    mov [rsp + 16], rax
    mov [rsp + 24], rdx
    mov [rsp + 32], rcx
4:  mov rdi, [rsp + 0]
    mov rsi, [rsp + 8]
    mov rdx, [rsp + 16]
    mov rcx, [rsp + 24]
    mov r8, [rsp + 32]
    call _cm_bind
    jmp 1b
99: mov rdi, r12
    call _tok_next
    LEAVE
