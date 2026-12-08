# ============================================================================
#  Illuminate\Support\Memory + Filesystem
#  A per-request bump arena (reset after each request), file loading, stdout.
#  x86-64 port of Memory.arm64.s.
# ============================================================================
.include "laravel.inc"

.equ ARENA_SIZE, 0x800000           # 8 MiB per request

BSS _arena_mem, ARENA_SIZE, 4

SECTION_DATA
.p2align 3
_arena_used: .quad 0

# void _arena_reset()
FN _arena_reset
    mov qword ptr [rip + _arena_used], 0
    ret

# ptr _arena_alloc(size) -> 0 when exhausted
FN _arena_alloc
    lea rax, [rdi + 15]
    and rax, -16
    mov rcx, qword ptr [rip + _arena_used]
    lea rdx, [rcx + rax]
    cmp rdx, ARENA_SIZE
    ja 1f
    mov qword ptr [rip + _arena_used], rdx
    lea rax, [rip + _arena_mem]
    add rax, rcx
    ret
1:  xor eax, eax
    ret

# (ptr, len) _arena_dup(ptr, len) — copy a slice into the arena, NUL-terminated
FN _arena_dup
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov r12, rsi
    lea rdi, [rsi + 1]
    call _arena_alloc
    test rax, rax
    jz 1f
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r12
    mov rbx, rax
    call _mem_copy
    mov byte ptr [rax], 0
    mov rax, rbx
1:  mov rdx, r12
    add rsp, 8
    pop r12
    pop rbx
    ret

# (ptr, len) _file_read(path_cstr) — whole file into the arena, ptr=0 on failure
FN _file_read
    ENTER
    xor esi, esi                    # O_RDONLY
    call _open
    movsxd rbx, eax                 # fd
    test rbx, rbx
    js 8f
    mov rdi, rbx
    xor esi, esi
    mov edx, 2                      # SEEK_END
    call _lseek
    mov r12, rax                    # size
    test r12, r12
    js 7f
    mov rdi, rbx
    xor esi, esi
    xor edx, edx                    # SEEK_SET
    call _lseek
    lea rdi, [r12 + 1]
    call _arena_alloc
    test rax, rax
    jz 7f
    mov r13, rax                    # buffer
    xor r14d, r14d                  # bytes read
1:  cmp r14, r12
    jae 2f
    mov rdi, rbx
    lea rsi, [r13 + r14]
    mov rdx, r12
    sub rdx, r14
    call _read
    test rax, rax
    js 7f
    jz 2f
    add r14, rax
    jmp 1b
2:  mov byte ptr [r13 + r14], 0
    mov rdi, rbx
    call _close
    mov rax, r13
    mov rdx, r14
    LEAVE
7:  mov rdi, rbx
    call _close
8:  xor eax, eax
    xor edx, edx
    LEAVE

# bool _file_exists(path_cstr)
FN _file_exists
    sub rsp, 8
    xor esi, esi                    # F_OK
    call _access
    add rsp, 8
    xor ecx, ecx
    test eax, eax
    sete cl
    mov eax, ecx
    ret

# void _write_all(fd, ptr, len)
FN _write_all
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
1:  test r13, r13
    jz 2f
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call _write
    test rax, rax
    jle 2f
    add r12, rax
    sub r13, rax
    jmp 1b
2:  LEAVE

# void _print(ptr, len) / _print_cstr(cstr) — to stdout
FN _print
    mov rdx, rsi
    mov rsi, rdi
    mov edi, 1
    jmp _write_all

FN _print_cstr
    push rbx
    mov rbx, rdi
    call _str_len
    mov rsi, rax
    mov rdi, rbx
    call _print
    pop rbx
    ret

# void _print_uint(n)
FN _print_uint
    sub rsp, 40
    mov rsi, rsp
    call _uint_to_str
    mov rsi, rax
    mov rdi, rsp
    call _print
    add rsp, 40
    ret
