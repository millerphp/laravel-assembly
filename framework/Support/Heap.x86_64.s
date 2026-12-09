# ============================================================================
#  Persistent heap — memory that outlives a request (x86-64 port of
#  Heap.arm64.s; the design notes are there and in framework/View/ENGINE.md).
#
#    ptr  _heap_alloc(size)   16-byte aligned, zeroed; 0 when the pool
#                             refuses (MEMORY_LIMIT) or size is above
#                             MEMORY_ITEM_MAX. Never a fatal error.
#    void _heap_free(ptr)     0 is ignored; a pointer that is not a live block
#                             of this heap (double free, foreign) is ignored
#                             and counted in _heap_bad_frees
#    (live_bytes, reserved_bytes, live_blocks) _heap_stats()   rax, rdx, rcx
#
#  Blocks: a 16-byte header [cap, tag] + cap payload bytes; tag = "HEAP" << 32
#  | kind. Small (<= 64 KiB, 13 power-of-two classes) are carved from 1 MiB
#  chunk runs, LIFO per class, never returned; large get a chunk run of their
#  own, returned to the pool by _heap_free.
#
#  Threads: the class lists, the bump pointer and the counters are guarded by
#  _heap_lock (lock cmpxchg acquire, plain store release — x86 stores are
#  release-ordered). Lock order heap → pool.
# ============================================================================
.include "laravel.inc"
.include "mem.inc"

.equ HEAP_CLASSES, 13               # 16 << 0 .. 16 << 12 (64 KiB)
.equ HEAP_SMALL,   0x10000
.equ HEAP_RUN,     0x100000         # small blocks are carved from 1 MiB runs
.equ HP_USED,      0x55             # tag kinds
.equ HP_FREE,      0xF0
.equ HP_LARGE,     0x5A

# HTAG reg, kind — the 64-bit tag "HEAP" << 32 | kind
.macro HTAG reg, kind
    movabs \reg, 0x4845415000000000 + \kind
.endm

BSS _heap_bins, (HEAP_CLASSES*8), 3

SECTION_DATA
.p2align 3
.globl _heap_live, _heap_count, _heap_bad_frees, _heap_reserved
_heap_lock:      .quad 0            # u32 lock word (+ padding)
_heap_cur:       .quad 0            # bump pointer in the current small run
_heap_cend:      .quad 0            # its end
_heap_live:      .quad 0            # payload bytes in live blocks
_heap_count:     .quad 0            # live blocks
_heap_bad_frees: .quad 0
_heap_reserved:  .quad 0            # bytes of chunk runs the heap holds

SECTION_TEXT
.p2align 4

# void hp_lock() / hp_unlock() — leaf; hp_lock clobbers eax, ecx, rdx,
# hp_unlock rdx
hp_lock:
    lea rdx, [rip + _heap_lock]
1:  xor eax, eax
    mov ecx, 1
    lock cmpxchg dword ptr [rdx], ecx
    jnz 2f
    ret
2:  mov ecx, 64
3:  pause
    cmp dword ptr [rdx], 0
    je 1b
    dec ecx
    jnz 3b
    call _spin_pause                # still held: give the CPU away
    jmp 2b

hp_unlock:
    lea rdx, [rip + _heap_lock]
    mov dword ptr [rdx], 0
    ret

# ptr _heap_alloc(size)
#   rbx class, r12 cap, r13 block / total, r14 large run size
FN _heap_alloc
    ENTER
    test rdi, rdi
    jnz 0f
    mov edi, 1                              # size 0 → 1
0:  cmp rdi, HEAP_SMALL
    ja Lh_large
    # class k = max(0, ceil(log2 size) - 4)
    xor ebx, ebx
    cmp rdi, 16
    jbe 1f
    lea rax, [rdi - 1]
    bsr rbx, rax
    sub rbx, 3
1:  mov r12d, 16
    mov ecx, ebx
    shl r12, cl                             # cap
    call hp_lock
    lea rcx, [rip + _heap_bins]
    mov rax, qword ptr [rcx + rbx * 8]
    test rax, rax
    jz 2f
    mov rdx, qword ptr [rax + 16]           # next free block of the class
    mov qword ptr [rcx + rbx * 8], rdx
    jmp Lh_take
2:  lea r13, [r12 + 16]                     # carve from the current run
    mov rax, qword ptr [rip + _heap_cur]
    mov rcx, qword ptr [rip + _heap_cend]
    sub rcx, rax
    cmp r13, rcx
    jbe 3f
    mov edi, HEAP_RUN                       # a new run (the old one's tail is left)
    call _chunk_alloc
    test rax, rax
    jz Lh_fail_locked
    lea rcx, [rax + HEAP_RUN]
    mov qword ptr [rip + _heap_cend], rcx
    add qword ptr [rip + _heap_reserved], HEAP_RUN
3:  lea rcx, [rax + r13]
    mov qword ptr [rip + _heap_cur], rcx

# rax = block, r12 = cap, lock held: tag it, count it, unlock, zero it
Lh_take:
    mov qword ptr [rax], r12
    HTAG rcx, HP_USED
    mov qword ptr [rax + 8], rcx
    add qword ptr [rip + _heap_live], r12
    inc qword ptr [rip + _heap_count]
    mov r13, rax
    call hp_unlock
    lea rax, [r13 + 16]
    mov rcx, r12
    jmp Lh_zero
Lh_fail_locked:
    call hp_unlock
    xor eax, eax
    LEAVE

    # a run of its own
Lh_large:
    cmp rdi, qword ptr [rip + _mem_item_max]
    ja Lh_fail
    lea r14, [rdi + 16 + MEM_CHUNK_MASK]
    and r14, ~MEM_CHUNK_MASK                # run size
    mov rdi, r14
    call _chunk_alloc
    test rax, rax
    jz Lh_fail
    mov r13, rax
    lea r12, [r14 - 16]                     # cap
    mov qword ptr [r13], r12
    HTAG rcx, HP_LARGE
    mov qword ptr [r13 + 8], rcx
    call hp_lock
    add qword ptr [rip + _heap_live], r12
    inc qword ptr [rip + _heap_count]
    add qword ptr [rip + _heap_reserved], r14
    call hp_unlock
    lea rax, [r13 + 16]                     # zero the payload (a warm run is dirty)
    mov rcx, r12

# rax = payload, rcx = cap (a multiple of 16, > 0): zero it, return rax
Lh_zero:
    mov rdx, rax
    pxor xmm0, xmm0
5:  movdqa xmmword ptr [rdx], xmm0
    add rdx, 16
    sub rcx, 16
    jnz 5b
    LEAVE
Lh_fail:
    xor eax, eax
    LEAVE

# void _heap_free(ptr)
#   rbx block, r12 cap
FN _heap_free
    test rdi, rdi
    jz 99f
    push rbx
    push r12
    push r13                                # rsp 16-aligned
    test rdi, 15
    jnz 8f
    lea rbx, [rdi - 16]                     # block
    mov r12, qword ptr [rbx]                # cap
    mov rdx, qword ptr [rbx + 8]            # tag
    HTAG rcx, HP_USED
    cmp rdx, rcx
    je 1f
    HTAG rcx, HP_LARGE
    cmp rdx, rcx
    je 5f
    jmp 8f
    # small: the cap must be a class size
1:  cmp r12, 16
    jb 8f
    cmp r12, HEAP_SMALL
    ja 8f
    lea rcx, [r12 - 1]
    test rcx, r12
    jnz 8f
    call hp_lock
    HTAG rcx, HP_USED                       # re-check under the lock (a racing free)
    cmp qword ptr [rbx + 8], rcx
    jne 7f
    HTAG rcx, HP_FREE
    mov qword ptr [rbx + 8], rcx
    sub qword ptr [rip + _heap_live], r12
    dec qword ptr [rip + _heap_count]
    bsr rcx, r12                            # class = log2(cap) - 4
    sub rcx, 4
    lea rdx, [rip + _heap_bins]
    mov rax, qword ptr [rdx + rcx * 8]
    mov qword ptr [rbx + 16], rax
    mov qword ptr [rdx + rcx * 8], rbx
    call hp_unlock
    jmp 9f
    # large: back to the pool
5:  lea rcx, [r12 + 16]
    test ecx, MEM_CHUNK_MASK
    jnz 8f
    call hp_lock
    HTAG rcx, HP_LARGE
    cmp qword ptr [rbx + 8], rcx
    jne 7f
    mov qword ptr [rbx + 8], 0
    sub qword ptr [rip + _heap_live], r12
    dec qword ptr [rip + _heap_count]
    lea rcx, [r12 + 16]
    sub qword ptr [rip + _heap_reserved], rcx
    call hp_unlock
    mov rdi, rbx
    lea rsi, [r12 + 16]
    call _chunk_free
    jmp 9f
7:  call hp_unlock
8:  lock inc qword ptr [rip + _heap_bad_frees]
9:  pop r13
    pop r12
    pop rbx
99: ret

# (live_bytes, reserved_bytes, live_blocks) _heap_stats() → rax, rdx, rcx
FN _heap_stats
    mov rax, qword ptr [rip + _heap_live]
    mov rdx, qword ptr [rip + _heap_reserved]
    mov rcx, qword ptr [rip + _heap_count]
    ret
