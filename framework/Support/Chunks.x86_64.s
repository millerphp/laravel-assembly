# ============================================================================
#  The chunk pool (x86-64 port of Chunks.arm64.s; the design notes are there
#  and in framework/View/ENGINE.md, "Memory"; layouts: mem.inc).
#
#    void        _mem_boot()                 config from the environment /
#                                            .env, reserve the region (once)
#    (ptr, err)  _chunk_alloc(bytes)         rax, rdx: a run of
#                                            round_up(bytes, 64 KiB) bytes;
#                                            err MEM_E_LIMIT / MEM_E_OS
#    void        _chunk_free(ptr, bytes)     (bytes as passed to _chunk_alloc)
#    (v, ok, suffixed) _mem_parse_size(ptr, len)   rax, rdx, rcx
#    (live, peak, limit, nmadvise, released, warm) _mem_stats()
#                                            rax, rdx, rcx, r8, r9, r10
#    void        _mem_debug_line()
#
#  Threads (phase T): every list and MP_LIVE/MP_PEAK change happens under
#  MP_LOCK, a test-and-test-and-set spinlock on a 32-bit word (lock cmpxchg
#  0 → 1 to acquire, a plain store of 0 to release: x86 stores have release
#  order). 0 free / 1 held (2 = held with sleepers stays reserved). Phase T
#  kept the spinlock (critical sections are a few list operations) but a
#  waiter that spun 64 rounds gives its CPU away (_spin_pause: sched_yield),
#  so an owner preempted under oversubscription runs again. The
#  lock is never held across a system call. Counters touched outside the
#  lock (MP_NMADV, MP_RELEASED, MP_NMAP) use lock inc / lock add.
# ============================================================================
.include "laravel.inc"
.include "mem.inc"

# run descriptor node (the node array, NODES_MAX of them)
.equ ND_ADDR,  0
.equ ND_SIZE,  8
.equ ND_NEXT,  16
.equ ND_SIZEOF, 32
.equ NODES_MAX, 65536              # 2 MiB of address space, committed as used

SECTION_DATA
.p2align 6
.globl _mem_pool, _mem_limit, _mem_item_max, _mem_cache_size, _mem_debug, _mem_req_limit
_mem_pool:       .space MP_SIZE
_mem_debug:      .quad 0            # MEMORY_DEBUG set: _mem_debug_line prints
_mem_limit:      .quad MEM_DEF_LIMIT
_mem_item_max:   .quad MEM_DEF_ITEM
_mem_req_limit:  .quad MEM_DEF_REQ      # MEMORY_REQUEST_LIMIT (per request: PHP's memory_limit)
_mem_cache_size: .quad MEM_DEF_CACHE
ck_nodes:        .quad 0            # the node array
ck_nnext:        .quad 0            # nodes handed out so far
ck_nfree:        .quad 0            # recycled nodes (ND_NEXT chain)

SECTION_TEXT

# ---------------------------------------------------------------------------
#  lock (leaf)
# ---------------------------------------------------------------------------

# void ck_lock(word*) — clobbers eax, ecx
ck_lock:
1:  xor eax, eax
    mov ecx, 1
    lock cmpxchg dword ptr [rdi], ecx
    jnz 2f
    ret
2:  mov ecx, 64
3:  pause
    cmp dword ptr [rdi], 0
    je 1b
    dec ecx
    jnz 3b
    call _spin_pause                # still held (its owner may be preempted):
    jmp 2b                          # give the CPU away (keeps every register)

# void ck_unlock(word*) — clobbers nothing
ck_unlock:
    mov dword ptr [rdi], 0
    ret

# ---------------------------------------------------------------------------
#  run descriptor nodes (called under the lock; leaf)
# ---------------------------------------------------------------------------

# node|0 nd_get() — clobbers rcx, rdx
nd_get:
    mov rax, qword ptr [rip + ck_nfree]
    test rax, rax
    jz 1f
    mov rcx, qword ptr [rax + ND_NEXT]
    mov qword ptr [rip + ck_nfree], rcx
    ret
1:  mov rcx, qword ptr [rip + ck_nodes]
    test rcx, rcx
    jz 2f
    mov rdx, qword ptr [rip + ck_nnext]
    cmp rdx, NODES_MAX
    jae 2f
    lea rax, [rdx + 1]
    mov qword ptr [rip + ck_nnext], rax
    shl rdx, 5
    lea rax, [rcx + rdx]
    ret
2:  xor eax, eax
    ret

# void nd_put(node) — clobbers rcx
nd_put:
    mov rcx, qword ptr [rip + ck_nfree]
    mov qword ptr [rdi + ND_NEXT], rcx
    mov qword ptr [rip + ck_nfree], rdi
    ret

# ---------------------------------------------------------------------------
#  configuration
# ---------------------------------------------------------------------------

# (value, ok, suffixed) _mem_parse_size(ptr, len) → rax, rdx, rcx — leaf.
# Optional surrounding blanks, an optional '-', decimal digits, an optional
# K / M / G (either case: ×1024, ×1024², ×1024³, as PHP's ini sizes). ok = 0
# when malformed; suffixed = 1 when a suffix was given. Values saturate at
# 2^62. Clobbers rsi, rdi, r8-r11.
#   r9 end, r11 negative, r8 value, rsi digits, r10 suffixed
FN _mem_parse_size
    lea r9, [rdi + rsi]             # end
1:  cmp rdi, r9                     # leading blanks
    jae 90f
    movzx eax, byte ptr [rdi]
    cmp eax, 32
    je 2f
    cmp eax, 9
    jne 3f
2:  inc rdi
    jmp 1b
3:  movzx eax, byte ptr [r9 - 1]    # trailing blanks
    cmp eax, 32
    je 4f
    cmp eax, 9
    jne 5f
4:  dec r9
    jmp 3b
5:  xor r11d, r11d                  # negative?
    cmp byte ptr [rdi], 45
    jne 6f
    mov r11d, 1
    inc rdi
6:  xor r8d, r8d                    # value
    xor esi, esi                    # digits seen
7:  cmp rdi, r9
    jae 8f
    movzx ecx, byte ptr [rdi]
    sub ecx, 48
    cmp ecx, 9
    ja 8f
    mov rax, r8
    mov edx, 10
    mul rdx
    jc 71f
    add rax, rcx
    jc 71f
    mov r8, rax
    shr rax, 62                     # saturate at 2^62
    jz 72f
71: movabs r8, 0x4000000000000000
72: inc rsi
    inc rdi
    jmp 7b
8:  test rsi, rsi
    jz 90f
    xor r10d, r10d
    cmp rdi, r9
    je 89f
    movzx eax, byte ptr [rdi]
    inc rdi
    or eax, 0x20                    # lower case
    mov ecx, 10
    cmp eax, 107                    # k
    je 81f
    mov ecx, 20
    cmp eax, 109                    # m
    je 81f
    mov ecx, 30
    cmp eax, 103                    # g
    jne 90f
81: cmp rdi, r9
    jne 90f
    mov r10d, 1
    mov rax, r8                     # saturate
    shr rax, 32
    jnz 82f
    shl r8, cl
    jmp 89f
82: movabs r8, 0x4000000000000000
89: mov rax, r8
    test r11, r11
    jz 891f
    neg rax
891: mov edx, 1
    mov rcx, r10
    ret
90: xor eax, eax
    xor edx, edx
    xor ecx, ecx
    ret

# (value, ok, suffixed) env_size(name_cstr) → rax, rdx, rcx
env_size:
    sub rsp, 8
    call _env
    add rsp, 8
    test rax, rax
    jz 1f
    mov rdi, rax
    mov rsi, rdx
    jmp _mem_parse_size
1:  xor edx, edx
    xor ecx, ecx
    ret

# void _mem_boot() — MEMORY_LIMIT, MEMORY_REQUEST_LIMIT, MEMORY_ITEM_MAX,
# DB_CACHE_SIZE,
# MEMORY_DEBUG from the environment / .env (call after _env_load), then the
# reservation. Runs once; _chunk_alloc calls it if nobody did.
#   rbx the pool, r12 the reservation size
FN _mem_boot
    ENTER
    LA rbx, _mem_pool
    cmp qword ptr [rbx + MP_INIT], 0
    jne 99f
    mov qword ptr [rbx + MP_INIT], 1
    # MEMORY_LIMIT: bytes; -1 = unlimited; at least MEM_MIN_LIMIT
    LSTR rdi, "MEMORY_LIMIT"
    call env_size
    test rdx, rdx
    jz 2f
    cmp rax, -1
    jne 1f
    movabs rax, MEM_UNLIMITED
    jmp 11f
1:  mov ecx, MEM_MIN_LIMIT
    cmp rax, rcx
    cmovl rax, rcx
11: mov qword ptr [rip + _mem_limit], rax
    # MEMORY_REQUEST_LIMIT: one request's arena; -1 = unlimited; at least
    # MEM_MIN_LIMIT
2:  LSTR rdi, "MEMORY_REQUEST_LIMIT"
    call env_size
    test rdx, rdx
    jz 22f
    cmp rax, -1
    jne 12f
    movabs rax, MEM_UNLIMITED
    jmp 13f
12: mov ecx, MEM_MIN_LIMIT
    cmp rax, rcx
    cmovl rax, rcx
13: mov qword ptr [rip + _mem_req_limit], rax
    # MEMORY_ITEM_MAX: bytes; -1 (or 0) = no cap beyond the limit
22: LSTR rdi, "MEMORY_ITEM_MAX"
    call env_size
    test rdx, rdx
    jz 3f
    test rax, rax
    jg 21f
    movabs rax, MEM_UNLIMITED
21: mov qword ptr [rip + _mem_item_max], rax
    # DB_CACHE_SIZE: PRAGMA cache_size semantics (pages, or -KiB); with a
    # K/M/G suffix it is a byte budget: -(bytes / 1024)
3:  LSTR rdi, "DB_CACHE_SIZE"
    call env_size
    test rdx, rdx
    jz 4f
    test rcx, rcx
    jz 31f
    sar rax, 10
    test rax, rax
    jle 31f
    neg rax
31: mov ecx, 0x7fffffff             # an int, as SQLite's
    cmp rax, rcx
    cmovg rax, rcx
    mov rcx, -0x80000000
    cmp rax, rcx
    cmovl rax, rcx
    mov qword ptr [rip + _mem_cache_size], rax
    # MEMORY_DEBUG: anything but empty / 0 / false
4:  LSTR rdi, "MEMORY_DEBUG"
    call _env
    test rax, rax
    jz 41f
    test rdx, rdx
    jz 41f
    cmp rdx, 1
    jne 40f
    cmp byte ptr [rax], 48
    je 41f
40: cmp rdx, 5
    jne 401f
    mov rdi, rax
    mov rsi, rdx
    LSTR rdx, "false"
    call _slice_eq_cstr
    test rax, rax
    jnz 41f
401: mov qword ptr [rip + _mem_debug], 1
    # the node array
41: xor edi, edi
    mov esi, NODES_MAX * ND_SIZEOF
    mov edx, PROT_READ | PROT_WRITE
    mov ecx, MAP_PRIVATE | MAP_ANON | MAP_NORESERVE
    call _sys_mmap
    test rax, rax
    js 5f
    mov qword ptr [rip + ck_nodes], rax
    # the region: MEMORY_LIMIT of address space (≤ 64 GiB), halved on refusal
5:  mov r12, qword ptr [rip + _mem_limit]
    movabs rcx, MEM_RESV_MAX
    cmp r12, rcx
    cmova r12, rcx
    add r12, MEM_CHUNK_MASK
    and r12, ~MEM_CHUNK_MASK
6:  cmp r12, MEM_RESV_MIN
    jb 99f                          # no region: every run is its own mmap
    xor edi, edi
    mov rsi, r12
    mov edx, PROT_READ | PROT_WRITE
    mov ecx, MAP_PRIVATE | MAP_ANON | MAP_NORESERVE
    call _sys_mmap
    test rax, rax
    jns 7f
    shr r12, 1
    and r12, ~MEM_CHUNK_MASK
    jmp 6b
7:  mov qword ptr [rbx + MP_BASE], rax
    mov qword ptr [rbx + MP_BUMP], rax
    lea rcx, [rax + r12]
    mov qword ptr [rbx + MP_END], rcx
    mov qword ptr [rbx + MP_RESV], r12
99: LEAVE

# ---------------------------------------------------------------------------
#  runs
# ---------------------------------------------------------------------------

# (ptr, err) _chunk_alloc(bytes) → rax, rdx
#   rbx run size, r12 the pool, r13 live after, r14 list head address,
#   r15 the list's byte counter (offset in the pool)
FN _chunk_alloc
    ENTER
    mov rbx, rdi
    LA r12, _mem_pool
    cmp qword ptr [r12 + MP_INIT], 0
    jne 1f
    call _mem_boot
1:  movabs rcx, MEM_UNLIMITED       # absurd sizes: over any limit
    cmp rbx, rcx
    jae 92f
    test rbx, rbx
    jnz 11f
    mov ebx, 1
11: add rbx, MEM_CHUNK_MASK
    and rbx, ~MEM_CHUNK_MASK        # rbx = run size
    mov rdi, r12
    call ck_lock
    mov r13, qword ptr [r12 + MP_LIVE]
    add r13, rbx                    # live after
    cmp r13, qword ptr [rip + _mem_limit]
    ja 91f
    # the warm list (LIFO), then the cold list (by address): first fit,
    # a larger run is split from its back
    lea r14, [r12 + MP_WARM]
    mov r15d, MP_WARMB
2:  mov rdi, r14                    # rdi = address of the link
3:  mov rsi, qword ptr [rdi]
    test rsi, rsi
    jz 5f
    mov rdx, qword ptr [rsi + ND_SIZE]
    cmp rdx, rbx
    jae 4f
    lea rdi, [rsi + ND_NEXT]
    jmp 3b
4:  sub qword ptr [r12 + r15], rbx
    mov rax, qword ptr [rsi + ND_ADDR]
    sub rdx, rbx
    jz 41f
    mov qword ptr [rsi + ND_SIZE], rdx  # keep the front, hand out the back
    add rax, rdx
    jmp 8f
41: mov rcx, qword ptr [rsi + ND_NEXT]  # exact: unlink, recycle the node
    mov qword ptr [rdi], rcx
    mov rdi, rsi
    call nd_put
    jmp 8f
5:  cmp r15, MP_COLDB
    je 6f
    lea r14, [r12 + MP_COLD]
    mov r15d, MP_COLDB
    jmp 2b
    # the region's bump pointer
6:  mov rax, qword ptr [r12 + MP_BUMP]
    mov rcx, qword ptr [r12 + MP_END]
    sub rcx, rax
    cmp rcx, rbx
    jb 7f
    lea rcx, [rax + rbx]
    mov qword ptr [r12 + MP_BUMP], rcx
    jmp 8f
    # beyond the region: a mapping of its own (the live bytes are claimed
    # first, so a concurrent caller sees them)
7:  mov qword ptr [r12 + MP_LIVE], r13
    mov rcx, qword ptr [r12 + MP_PEAK]
    cmp r13, rcx
    cmova rcx, r13
    mov qword ptr [r12 + MP_PEAK], rcx
    mov rdi, r12
    call ck_unlock
    xor edi, edi
    mov rsi, rbx
    mov edx, PROT_READ | PROT_WRITE
    mov ecx, MAP_PRIVATE | MAP_ANON
    call _sys_mmap
    test rax, rax
    js 71f
    lock inc qword ptr [r12 + MP_NMAP]
    mov edx, MEM_OK
    LEAVE
71: mov rdi, r12
    call ck_lock
    sub qword ptr [r12 + MP_LIVE], rbx
    mov rdi, r12
    call ck_unlock
    xor eax, eax
    mov edx, MEM_E_OS
    LEAVE
8:  mov qword ptr [r12 + MP_LIVE], r13
    mov rcx, qword ptr [r12 + MP_PEAK]
    cmp r13, rcx
    cmova rcx, r13
    mov qword ptr [r12 + MP_PEAK], rcx
    mov rdi, r12
    call ck_unlock                  # (rax survives: ck_unlock clobbers nothing)
    mov edx, MEM_OK
    LEAVE
91: mov rdi, r12
    call ck_unlock
92: xor eax, eax
    mov edx, MEM_E_LIMIT
    LEAVE

# void _chunk_free(ptr, bytes) — 0 is ignored
#   rbx ptr, r12 run size, r13 the pool, r14 link / warm bytes,
#   r15 previous node (0 = head); under the lock (leaf calls only):
#   rsi next node, r8 the merged node
FN _chunk_free
    ENTER
    test rdi, rdi
    jz 99f
    mov rbx, rdi
    test rsi, rsi
    jnz 1f
    mov esi, 1
1:  lea r12, [rsi + MEM_CHUNK_MASK]
    and r12, ~MEM_CHUNK_MASK        # r12 = run size
    LA r13, _mem_pool
    mov rdi, r13
    call ck_lock
    sub qword ptr [r13 + MP_LIVE], r12
    mov r14, qword ptr [r13 + MP_WARMB] # room on the warm list?
    add r14, r12
    cmp r14, MEM_WARM_MAX
    ja 2f
    call nd_get
    test rax, rax
    jz 2f
    mov qword ptr [r13 + MP_WARMB], r14
    mov qword ptr [rax + ND_ADDR], rbx
    mov qword ptr [rax + ND_SIZE], r12
    mov rcx, qword ptr [r13 + MP_WARM]
    mov qword ptr [rax + ND_NEXT], rcx
    mov qword ptr [r13 + MP_WARM], rax
    mov rdi, r13
    call ck_unlock
    LEAVE
    # cold: give the pages back first (the run is ours alone until listed)
2:  mov rdi, r13
    call ck_unlock
    mov rdi, rbx
    mov rsi, r12
    mov edx, MADV_RELEASE
    call _sys_madvise
    lock inc qword ptr [r13 + MP_NMADV]
    lock add qword ptr [r13 + MP_RELEASED], r12
    mov rdi, r13
    call ck_lock
    add qword ptr [r13 + MP_COLDB], r12
    # insert by address: r14 = link, r15 = previous node (0 = head)
    lea r14, [r13 + MP_COLD]
    xor r15d, r15d
3:  mov rsi, qword ptr [r14]
    test rsi, rsi
    jz 4f
    cmp qword ptr [rsi + ND_ADDR], rbx
    ja 4f
    mov r15, rsi
    lea r14, [rsi + ND_NEXT]
    jmp 3b
    # rsi = next (or 0). Merge into the previous run when adjacent.
4:  test r15, r15
    jz 5f
    mov rax, qword ptr [r15 + ND_ADDR]
    add rax, qword ptr [r15 + ND_SIZE]
    cmp rax, rbx
    jne 5f
    add qword ptr [r15 + ND_SIZE], r12
    mov r8, r15                     # the merged node
    jmp 6f
5:  call nd_get                     # (keeps rsi)
    test rax, rax
    jz 9f                           # no node left: the run's address space is lost
    mov qword ptr [rax + ND_ADDR], rbx
    mov qword ptr [rax + ND_SIZE], r12
    mov qword ptr [rax + ND_NEXT], rsi
    mov qword ptr [r14], rax
    mov r8, rax
    # ... and the next one into it
6:  test rsi, rsi
    jz 9f
    mov rax, qword ptr [r8 + ND_ADDR]
    add rax, qword ptr [r8 + ND_SIZE]
    cmp rax, qword ptr [rsi + ND_ADDR]
    jne 9f
    mov rax, qword ptr [rsi + ND_SIZE]
    add qword ptr [r8 + ND_SIZE], rax
    mov rax, qword ptr [rsi + ND_NEXT]
    mov qword ptr [r8 + ND_NEXT], rax
    mov rdi, rsi
    call nd_put
9:  mov rdi, r13
    call ck_unlock
99: LEAVE

# (live, peak, limit, nmadvise, released, warm) _mem_stats()
#   → rax, rdx, rcx, r8, r9, r10 — leaf
FN _mem_stats
    lea r11, [rip + _mem_pool]
    mov rax, qword ptr [r11 + MP_LIVE]
    mov rdx, qword ptr [r11 + MP_PEAK]
    mov rcx, qword ptr [rip + _mem_limit]
    mov r8, qword ptr [r11 + MP_NMADV]
    mov r9, qword ptr [r11 + MP_RELEASED]
    mov r10, qword ptr [r11 + MP_WARMB]
    ret

# void _mem_debug_line() — with MEMORY_DEBUG set, one line on stderr:
# "memory: live=… peak=… arena=… heap=… warm=… madvise=… released=…"
#   rbx the line (256 bytes at [rsp]), r12 the pool
FN _mem_debug_line
    cmp qword ptr [rip + _mem_debug], 0
    jne 1f
    ret
1:  ENTER 256
    mov rbx, rsp
    LA r12, _mem_pool
    mov rdi, rbx
    LSTR rsi, "memory: live="
    call _buf_cstr
    mov rdi, rax
    mov rsi, qword ptr [r12 + MP_LIVE]
    call _buf_uint
    mov rdi, rax
    LSTR rsi, " peak="
    call _buf_cstr
    mov rdi, rax
    mov rsi, qword ptr [r12 + MP_PEAK]
    call _buf_uint
    mov rdi, rax
    LSTR rsi, " arena="
    call _buf_cstr
    mov rdi, rax
    mov rsi, qword ptr fs:[TC_ARENA + ARN_BYTES]   # this thread's arena
    call _buf_uint
    mov rdi, rax
    LSTR rsi, " heap="
    call _buf_cstr
    mov rdi, rax
    mov rsi, qword ptr [rip + _heap_reserved]
    call _buf_uint
    mov rdi, rax
    LSTR rsi, " warm="
    call _buf_cstr
    mov rdi, rax
    mov rsi, qword ptr [r12 + MP_WARMB]
    call _buf_uint
    mov rdi, rax
    LSTR rsi, " madvise="
    call _buf_cstr
    mov rdi, rax
    mov rsi, qword ptr [r12 + MP_NMADV]
    call _buf_uint
    mov rdi, rax
    LSTR rsi, " released="
    call _buf_cstr
    mov rdi, rax
    mov rsi, qword ptr [r12 + MP_RELEASED]
    call _buf_uint
    mov byte ptr [rax], 10
    lea rdx, [rax + 1]
    sub rdx, rbx
    mov rsi, rbx
    mov edi, 2
    call _write_all
    LEAVE
