# ============================================================================
#  Illuminate\Support\Str — byte-string primitives (all leaf functions)
#  x86-64 port of Str.arm64.s. Results: rax (then rdx for a second value).
# ============================================================================
.include "laravel.inc"

# size_t _str_len(cstr)
FN _str_len
    mov rax, rdi
1:  cmp byte ptr [rax], 0
    je 2f
    inc rax
    jmp 1b
2:  sub rax, rdi
    ret

# dst_end _mem_copy(dst, src, len)
FN _mem_copy
    mov rcx, rdx
    rep movsb
    mov rax, rdi
    ret

# dst_end _buf_cstr(dst, cstr)   — copies without the NUL
FN _buf_cstr
1:  movzx eax, byte ptr [rsi]
    test eax, eax
    jz 2f
    mov byte ptr [rdi], al
    inc rsi
    inc rdi
    jmp 1b
2:  mov rax, rdi
    ret

# bool _mem_eq(a, b, len)
FN _mem_eq
    test rdx, rdx
    jz 2f
1:  movzx eax, byte ptr [rdi]
    movzx ecx, byte ptr [rsi]
    inc rdi
    inc rsi
    cmp eax, ecx
    jne 3f
    dec rdx
    jnz 1b
2:  mov eax, 1
    ret
3:  xor eax, eax
    ret

# bool _slice_eq_cstr(ptr, len, cstr)
FN _slice_eq_cstr
1:  test rsi, rsi
    jz 2f
    movzx eax, byte ptr [rdi]
    movzx ecx, byte ptr [rdx]
    inc rdi
    inc rdx
    test ecx, ecx
    jz 3f
    cmp eax, ecx
    jne 3f
    dec rsi
    jmp 1b
2:  xor eax, eax
    cmp byte ptr [rdx], 0
    sete al
    ret
3:  xor eax, eax
    ret

# bool _slice_starts_cstr(ptr, len, cstr)
FN _slice_starts_cstr
1:  movzx ecx, byte ptr [rdx]
    inc rdx
    test ecx, ecx
    jz 2f
    test rsi, rsi
    jz 3f
    movzx eax, byte ptr [rdi]
    inc rdi
    cmp eax, ecx
    jne 3f
    dec rsi
    jmp 1b
2:  mov eax, 1
    ret
3:  xor eax, eax
    ret

# bool _slice_ends_cstr(ptr, len, cstr)
FN _slice_ends_cstr
    xor ecx, ecx
1:  cmp byte ptr [rdx + rcx], 0
    je 2f
    inc rcx
    jmp 1b
2:  cmp rcx, rsi
    ja 4f
    add rdi, rsi
    sub rdi, rcx
3:  test rcx, rcx
    jz 5f
    movzx eax, byte ptr [rdi]
    movzx r8d, byte ptr [rdx]
    inc rdi
    inc rdx
    cmp eax, r8d
    jne 4f
    dec rcx
    jmp 3b
4:  xor eax, eax
    ret
5:  mov eax, 1
    ret

# index _mem_find(hay, haylen, needle, needlelen)  -> -1 if absent
FN _mem_find
    test rcx, rcx
    jz 9f
    cmp rcx, rsi
    ja 8f
    mov r9, rsi
    sub r9, rcx                     # last start offset
    xor r8d, r8d                    # i
    movzx r10d, byte ptr [rdx]
1:  cmp r8, r9
    ja 8f
    movzx eax, byte ptr [rdi + r8]
    cmp eax, r10d
    jne 3f
    mov r11d, 1
2:  cmp r11, rcx
    jae 7f
    lea rax, [r8 + r11]
    movzx eax, byte ptr [rdi + rax]
    movzx esi, byte ptr [rdx + r11]
    cmp eax, esi
    jne 3f
    inc r11
    jmp 2b
3:  inc r8
    jmp 1b
7:  mov rax, r8
    ret
8:  mov rax, -1
    ret
9:  xor eax, eax
    ret

# index _mem_find_cstr(hay, haylen, cstr)
FN _mem_find_cstr
    xor ecx, ecx
1:  cmp byte ptr [rdx + rcx], 0
    je 2f
    inc rcx
    jmp 1b
2:  jmp _mem_find

# index _mem_find_ci(hay, haylen, lowercase_cstr) — ASCII case-insensitive
FN _mem_find_ci
    xor ecx, ecx
0:  cmp byte ptr [rdx + rcx], 0
    je 1f
    inc rcx
    jmp 0b
1:  test rcx, rcx
    jz 9f
    cmp rcx, rsi
    ja 8f
    mov r9, rsi
    sub r9, rcx
    xor r8d, r8d
2:  cmp r8, r9
    ja 8f
    xor r11d, r11d
3:  cmp r11, rcx
    jae 7f
    lea rax, [r8 + r11]
    movzx eax, byte ptr [rdi + rax]
    lea r10d, [rax - 65]
    cmp r10d, 25
    ja 4f
    add eax, 32
4:  movzx r10d, byte ptr [rdx + r11]
    cmp eax, r10d
    jne 5f
    inc r11
    jmp 3b
5:  inc r8
    jmp 2b
7:  mov rax, r8
    ret
8:  mov rax, -1
    ret
9:  xor eax, eax
    ret

# index _mem_chr(ptr, len, byte) -> -1 if absent
FN _mem_chr
    xor eax, eax
1:  cmp rax, rsi
    jae 2f
    cmp byte ptr [rdi + rax], dl
    je 3f
    inc rax
    jmp 1b
2:  mov rax, -1
3:  ret

# (value, ok) _parse_uint(ptr, len) — skips leading spaces, stops at non-digit
FN _parse_uint
    xor eax, eax
    xor ecx, ecx                    # digits seen
1:  test rsi, rsi
    jz 3f
    cmp byte ptr [rdi], 32
    jne 2f
    inc rdi
    dec rsi
    jmp 1b
2:  test rsi, rsi
    jz 3f
    movzx edx, byte ptr [rdi]
    inc rdi
    sub edx, 48
    cmp edx, 9
    ja 3f
    imul rax, rax, 10
    add rax, rdx
    inc rcx
    dec rsi
    jmp 2b
3:  xor edx, edx
    test rcx, rcx
    setne dl
    ret

# len _uint_to_str(n, buf)
FN _uint_to_str
    sub rsp, 32
    mov rax, rdi
    xor ecx, ecx
    mov r8d, 10
1:  xor edx, edx
    div r8
    add dl, 48
    mov byte ptr [rsp + rcx], dl
    inc rcx
    test rax, rax
    jnz 1b
    mov rax, rcx
2:  dec rcx
    movzx edx, byte ptr [rsp + rcx]
    mov byte ptr [rsi], dl
    inc rsi
    test rcx, rcx
    jnz 2b
    add rsp, 32
    ret

# dst_end _buf_uint(dst, n)
FN _buf_uint
    push rbx
    mov rbx, rdi
    mov rdi, rsi
    mov rsi, rbx
    call _uint_to_str
    add rax, rbx
    pop rbx
    ret

# dst_end _buf_uint2(dst, n) — zero-padded to two digits
FN _buf_uint2
    mov rax, rsi
    xor edx, edx
    mov ecx, 10
    div rcx
    add al, 48
    add dl, 48
    mov byte ptr [rdi], al
    mov byte ptr [rdi + 1], dl
    lea rax, [rdi + 2]
    ret

# (ptr, len) _trim(ptr, len)  — strips bytes <= ' ' from both ends
FN _trim
1:  test rsi, rsi
    jz 9f
    cmp byte ptr [rdi], 32
    ja 3f
    inc rdi
    dec rsi
    jmp 1b
3:  cmp byte ptr [rdi + rsi - 1], 32
    ja 9f
    dec rsi
    jnz 3b
9:  mov rax, rdi
    mov rdx, rsi
    ret

# (ptr, len) _url_decode(ptr, len) — form decoding ('+' and %XX) into the arena
# (ptr, len) _url_decode_path(ptr, len) — path decoding (%XX only)
# Note: as in the arm64 original, the mode flag is set but not consulted, so
# the path variant also turns '+' into a space.
FN _url_decode_path
    jmp 0f
FN _url_decode
0:  push rbx
    push r12
    push r13                        # rsp is now 16-aligned
    mov rbx, rdi
    mov r12, rsi
    lea rdi, [rsi + 1]
    call _arena_alloc
    test rax, rax
    jz 8f
    mov r13, rax                    # dst base
    mov rdi, rax                    # dst cursor
    mov rsi, rbx                    # src
    lea r8, [rbx + r12]             # src end
1:  cmp rsi, r8
    jae 7f
    movzx eax, byte ptr [rsi]
    inc rsi
    cmp eax, 43                     # '+'
    jne 2f
    mov eax, 32
    jmp 6f
2:  cmp eax, 37                     # '%'
    jne 6f
    lea rcx, [rsi + 2]
    cmp rcx, r8
    ja 6f
    # first hex nibble -> r9d
    movzx ecx, byte ptr [rsi]
    lea r9d, [rcx - 48]
    cmp r9d, 9
    jbe 3f
    or ecx, 0x20
    lea r9d, [rcx - 97]
    cmp r9d, 5
    ja 6f
    add r9d, 10
    # second hex nibble -> r10d
3:  movzx ecx, byte ptr [rsi + 1]
    lea r10d, [rcx - 48]
    cmp r10d, 9
    jbe 4f
    or ecx, 0x20
    lea r10d, [rcx - 97]
    cmp r10d, 5
    ja 6f
    add r10d, 10
4:  mov eax, r9d
    shl eax, 4
    or eax, r10d
    add rsi, 2
6:  mov byte ptr [rdi], al
    inc rdi
    jmp 1b
7:  mov byte ptr [rdi], 0
    mov rax, r13
    mov rdx, rdi
    sub rdx, r13
    jmp 9f
8:  mov rax, rbx
    mov rdx, r12
9:  pop r13
    pop r12
    pop rbx
    ret
