# ============================================================================
#  Illuminate\Support\Env — a tiny phpdotenv: reads .env at boot.
#  Real environment variables win over .env (like Laravel's immutable repo).
#  x86-64 port of Env.arm64.s.
# ============================================================================
.include "laravel.inc"

SECTION_DATA
.p2align 3
_env_buf: .quad 0                   # the .env text (its own mapping), or 0
_env_len: .quad 0

# void _env_load() — the whole .env into a private mapping of its own size
# (no cap; it runs before the memory manager is configured, which reads
# MEMORY_LIMIT from here, so it cannot use the arena or the heap)
#   rbx fd, r12 size, r13 buffer, r14 bytes read
FN _env_load
    ENTER
    LSTR rdi, ".env"
    xor esi, esi                    # O_RDONLY
    call _open
    movsxd rbx, eax
    test rbx, rbx
    js 9f
    mov rdi, rbx
    call _fstat_size
    mov r12, rax
    test r12, r12
    jle 8f
    xor edi, edi
    lea rsi, [r12 + 1]
    mov edx, PROT_READ | PROT_WRITE
    mov ecx, MAP_PRIVATE | MAP_ANON
    call _sys_mmap
    test rax, rax
    js 8f
    mov r13, rax
    xor r14d, r14d
1:  cmp r14, r12
    jae 2f
    mov rdi, rbx
    lea rsi, [r13 + r14]
    mov rdx, r12
    sub rdx, r14
    call _read
    test rax, rax
    jle 2f
    add r14, rax
    jmp 1b
2:  mov byte ptr [r13 + r14], 0
    mov qword ptr [rip + _env_buf], r13
    mov qword ptr [rip + _env_len], r14
8:  mov rdi, rbx
    call _close
9:  LEAVE

# (ptr, len) _env(key_cstr) — ptr = 0 when undefined
#   rbx key, r12 cursor, r13 end, r14/r15 trimmed line,
#   [rsp] line end, [rsp + 8] index of '='
FN _env
    ENTER 16
    mov rbx, rdi
    call _getenv
    test rax, rax
    jz 1f
    mov r12, rax
    mov rdi, rax
    call _str_len
    mov rdx, rax
    mov rax, r12
    LEAVE
1:  mov r12, qword ptr [rip + _env_buf]
    mov r13, qword ptr [rip + _env_len]
    add r13, r12
2:  cmp r12, r13
    jae 8f
    # find end of line
    mov rdi, r12
    mov rsi, r13
    sub rsi, r12
    mov edx, 10
    call _mem_chr
    mov rcx, r13
    sub rcx, r12
    test rax, rax
    cmovs rax, rcx                  # line length
    lea rcx, [r12 + rax]
    mov qword ptr [rsp], rcx        # line end
    mov rdi, r12
    mov rsi, rax
    call _trim
    mov r14, rax
    mov r15, rdx
    test r15, r15
    jz 7f
    cmp byte ptr [r14], 35          # '#'
    je 7f
    mov rdi, r14
    mov rsi, r15
    mov edx, 61                     # '='
    call _mem_chr
    test rax, rax
    js 7f
    mov qword ptr [rsp + 8], rax
    mov rdi, r14
    mov rsi, rax
    call _trim
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rbx
    call _slice_eq_cstr
    test rax, rax
    jz 7f
    mov rax, qword ptr [rsp + 8]
    lea rdi, [r14 + rax + 1]
    mov rsi, r15
    sub rsi, rax
    dec rsi
    call _trim
    # strip surrounding double quotes
    cmp rdx, 2
    jb 6f
    cmp byte ptr [rax], 34
    jne 6f
    cmp byte ptr [rax + rdx - 1], 34
    jne 6f
    inc rax
    sub rdx, 2
6:  LEAVE
7:  mov r12, qword ptr [rsp]
    inc r12
    jmp 2b
8:  xor eax, eax
    xor edx, edx
    LEAVE

# (ptr, len) _env_or(key_cstr, default_cstr)
FN _env_or
    ENTER
    mov rbx, rsi
    call _env
    test rax, rax
    jnz 1f
    mov rdi, rbx
    call _str_len
    mov rdx, rax
    mov rax, rbx
1:  LEAVE
