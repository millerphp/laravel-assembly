# ============================================================================
#  App\Models\GuestbookEntry — in-memory, newest first, capped at 50 rows.
#  Each entry owns a fixed GB_SLOT-byte slot, recycled ring-buffer style.
#  Storage and seed rows: database/tables/guestbook_entries.s
#
#  Threads (phase T): the table is shared; _gb_mutex guards it. A reader gets
#  a snapshot on the request arena (the rows and their strings), so a
#  concurrent create recycling a slot never changes a page being rendered.
# ============================================================================
.include "laravel.inc"
.include "database/schema.inc"

SECTION_DATA
.p2align 3
_gb_mutex: .quad 0

# coll _GuestbookEntry_all() — a snapshot of the table (request arena)
FN _GuestbookEntry_all
    ENTER
    # room for the most rows there can be, taken before locking (an arena
    # failure unwinds through _mem_catch: never with the mutex held)
    mov edi, 32 + GB_MAX_ENTRIES * GB_NFIELDS * 8 + GB_MAX_ENTRIES * GB_SLOT
    call _arena_alloc
    mov rbx, rax                            # [header 32][rows][slots]
    LA rdi, _gb_mutex
    call _mutex_lock
    LA rax, _GuestbookEntry_table
    mov rcx, qword ptr [rax]                # count
    mov qword ptr [rbx], rcx
    mov rdx, qword ptr [rax + 8]            # nfields
    mov qword ptr [rbx + 8], rdx
    mov rdx, qword ptr [rax + 16]           # fields
    mov qword ptr [rbx + 16], rdx
    lea rdx, [rbx + 32]                     # rows
    mov qword ptr [rbx + 24], rdx
    mov r12, rcx                            # rows left
    mov r13, qword ptr [rax + 24]           # source rows
    mov r14, rdx                            # destination rows
    lea r15, [rdx + GB_MAX_ENTRIES * GB_NFIELDS * 8]   # destination slot
1:  test r12, r12
    jz 2f
    mov rsi, qword ptr [r13]                # name
    mov rdi, r15
    mov qword ptr [r14], rdi
    mov ecx, GB_NAME_MAX
    call gb_copy_cstr
    mov rsi, qword ptr [r13 + 8]            # message
    lea rdi, [r15 + GB_OFF_MESSAGE]
    mov qword ptr [r14 + 8], rdi
    mov ecx, GB_MSG_MAX
    call gb_copy_cstr
    mov rsi, qword ptr [r13 + 16]           # number
    lea rdi, [r15 + GB_OFF_NUMBER]
    mov qword ptr [r14 + 16], rdi
    mov ecx, GB_OFF_MESSAGE - GB_OFF_NUMBER - 1
    call gb_copy_cstr
    add r13, GB_NFIELDS * 8
    add r14, GB_NFIELDS * 8
    add r15, GB_SLOT
    dec r12
    jmp 1b
2:  LA rdi, _gb_mutex
    call _mutex_unlock
    mov rax, rbx
    LEAVE

# gb_copy_cstr(dst, cstr, -, max) — leaf
gb_copy_cstr:
    xor edx, edx
1:  cmp byte ptr [rsi + rdx], 0
    je 2f
    inc rdx
    jmp 1b
2:  jmp _gb_copy

# void _GuestbookEntry_boot() — seed rows (like a DatabaseSeeder)
FN _GuestbookEntry_boot
    LA rdi, _gb_rows_dyn
    LA rsi, _gb_seed
    mov edx, GB_NFIELDS * 2 * 8
    jmp _mem_copy

# (dst_end) internal leaf: copy at most rcx bytes of slice (rsi, rdx) to rdi,
# NUL-terminate; returns the NUL's address in rax
_gb_copy:
    cmp rdx, rcx
    cmovae rdx, rcx
1:  test rdx, rdx
    jz 2f
    movzx eax, byte ptr [rsi]
    mov byte ptr [rdi], al
    inc rsi
    inc rdi
    dec rdx
    jmp 1b
2:  mov byte ptr [rdi], 0
    mov rax, rdi
    ret

# void _GuestbookEntry_create(name_ptr, name_len, msg_ptr, msg_len)
FN _GuestbookEntry_create
    ENTER 16                                # [rsp] = msg ptr, [rsp+8] = msg len
    mov rbx, rdi                            # name ptr
    mov r12, rsi                            # name len
    mov qword ptr [rsp], rdx
    mov qword ptr [rsp + 8], rcx
    LA rdi, _gb_mutex
    call _mutex_lock
    # slot = total % MAX
    LDG r13, _gb_total                      # total
    mov rax, r13
    xor edx, edx
    mov ecx, GB_MAX_ENTRIES
    div rcx                                 # rdx = total % MAX
    imul rdx, rdx, GB_SLOT
    LA r14, _gb_slots
    add r14, rdx                            # slot base
    # name @0, number @GB_OFF_NUMBER, message @GB_OFF_MESSAGE
    mov rdi, r14
    mov rsi, rbx
    mov rdx, r12
    mov ecx, GB_NAME_MAX
    call _gb_copy
    lea rdi, [r14 + GB_OFF_NUMBER]
    mov byte ptr [rdi], 35                  # '#'
    inc rdi
    lea rsi, [r13 + 1]
    call _buf_uint
    mov byte ptr [rax], 0
    lea rdi, [r14 + GB_OFF_MESSAGE]
    mov rsi, qword ptr [rsp]
    mov rdx, qword ptr [rsp + 8]
    mov ecx, GB_MSG_MAX
    call _gb_copy
    inc r13
    mov qword ptr [rip + _gb_total], r13
    # shift rows down by one (dropping the oldest when full)
    LA r15, _GuestbookEntry_table
    mov rcx, qword ptr [r15 + COLL_COUNT]
    cmp rcx, GB_MAX_ENTRIES
    jb 1f
    mov ecx, GB_MAX_ENTRIES - 1
1:  LA r8, _gb_rows_dyn
2:  test rcx, rcx
    jz 3f
    imul r9, rcx, GB_NFIELDS * 8            # dst row offset
    lea r10, [r9 - GB_NFIELDS * 8]          # src row offset
    add r9, r8
    add r10, r8
    mov rax, qword ptr [r10]
    mov qword ptr [r9], rax
    mov rax, qword ptr [r10 + 8]
    mov qword ptr [r9 + 8], rax
    mov rax, qword ptr [r10 + 16]
    mov qword ptr [r9 + 16], rax
    dec rcx
    jmp 2b
3:  mov qword ptr [r8], r14                 # name
    lea rax, [r14 + GB_OFF_MESSAGE]
    mov qword ptr [r8 + 8], rax             # message
    lea rax, [r14 + GB_OFF_NUMBER]
    mov qword ptr [r8 + 16], rax            # number
    mov rax, qword ptr [r15 + COLL_COUNT]
    inc rax
    mov ecx, GB_MAX_ENTRIES
    cmp rax, rcx
    cmova rax, rcx
    mov qword ptr [r15 + COLL_COUNT], rax
    LA rdi, _gb_mutex
    call _mutex_unlock
    LEAVE
