# ============================================================================
#  SQLite OS layer for threads (x86-64 port of Os.arm64.s) — phase T: the
#  per-thread SQL block, SQLite's in-process inode lock table (os_unix.c's
#  unixInodeInfo) and the busy handler. Contract: framework/View/ENGINE.md,
#  "SQL engine — threads"; layouts: sqlite.inc (IN_*, PG_INODE, PG_BUSYTO),
#  sql.inc (SQT_*).
#
#    block      _sqlt_get()                 this thread's SQL block (0 = no memory)
#    void       _sqlt_exit_hook(ctx)        _tc_exit_hook: frees ctx's block
#    err        _os_attach(pager)           PG_FD's inode entry → PG_INODE
#    void       _os_detach(pager)           closes PG_FD (deferred while locked)
#    void       _os_close_fd(pager, fd)     close another fd of the same file
#    err        _os_lock(pager, level)      LOCK_SHARED / RESERVED / EXCLUSIVE
#    void       _os_unlock(pager, level)    LOCK_NONE / SHARED / RESERVED (from PENDING)
#    bool       _os_reserved(pager)         another connection or process holds RESERVED+
#    bool       _sq_busy(pager, count)      sleep per SQLite's schedule; 0 = give up
#    (dev, ino) _sq_file_id(fd)             rax:rdx
#
#  POSIX fcntl locks belong to the PROCESS: two threads never conflict, and
#  closing any descriptor of a file drops every lock the process holds on
#  it. So, as SQLite: one INODE per (st_dev, st_ino) shared by every pager
#  on that file, with a mutex, the process-wide level (IN_LEVEL), the
#  number of connections holding SHARED or more (IN_NSHARED, IN_NLOCK), and
#  descriptors whose close waits until no connection holds a lock
#  (IN_UNUSED). The real fcntl lock is taken / released only on the
#  transitions of the process-wide state, so other processes (sqlite3)
#  see exactly what they would see from one SQLite process. Every IN_*
#  field is read and written under IN_MUTEX (the mutex orders memory), so
#  no lock-prefixed instruction is needed here.
# ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"

.globl _sq_inodes, _sq_inodes_mtx
SECTION_DATA
.p2align 3
_sq_inodes:     .quad 0             # INODE list (IN_NEXT), guarded by _sq_inodes_mtx
_sq_inodes_mtx: .quad 0

SECTION_CONST
# sqliteDefaultBusyHandler: delays and their running totals (ms)
l_delays: .byte 1, 2, 5, 10, 15, 20, 25, 25, 25, 50, 50, 100
l_totals: .byte 0, 1, 3, 8, 18, 33, 53, 78, 103, 128, 178, 228
.equ NDELAY, 12

SECTION_TEXT

# ---------------------------------------------------------------------------
#  the per-thread block
# ---------------------------------------------------------------------------

# block _sqlt_get() — this thread's SQL block, allocated (zeroed) on first
# use; 0 when the heap is exhausted. The fast path clobbers only rax and
# the flags.
FN _sqlt_get
    mov rax, qword ptr fs:[TC_SQL]
    test rax, rax
    jz 1f
    ret
1:  sub rsp, 8
    mov edi, SQT_SIZE
    call _heap_alloc
    test rax, rax
    jz 9f
    mov qword ptr [rax + SQT_TX_SP], -1
    mov qword ptr fs:[TC_SQL], rax
    LA rcx, _sqlt_exit_hook         # freed when the thread exits
    STG rcx, _tc_exit_hook
9:  add rsp, 8
    ret

# void _sqlt_exit_hook(ctx) — the thread runtime calls it on an exiting
# worker (ENGINE.md "Threads")
FN _sqlt_exit_hook
    test rdi, rdi
    jz 9f
    mov rax, qword ptr [rdi + TC_SQL]
    mov qword ptr [rdi + TC_SQL], 0
    mov rdi, rax
    test rdi, rdi
    jz 9f
    jmp _heap_free
9:  ret

# ---------------------------------------------------------------------------
#  the inode table
# ---------------------------------------------------------------------------

# (dev, ino) _sq_file_id(fd) — (0, 0) when fstat fails. Linux only (the
# x86-64 port has no Darwin): SYS_fstat 5, struct stat (144 bytes) with
# st_dev u64 @0, st_ino u64 @8.
FN _sq_file_id
    sub rsp, 152
    mov rsi, rsp
    mov eax, 5                      # SYS_fstat (rdi = fd)
    syscall
    test rax, rax
    js 8f
    mov rax, qword ptr [rsp]
    mov rdx, qword ptr [rsp + 8]
    add rsp, 152
    ret
8:  xor eax, eax
    xor edx, edx
    add rsp, 152
    ret

# err _os_attach(pager) — find or create PG_FD's INODE, take a reference
#   rbx pager, r12 dev, r13 ino, r14 entry
FN _os_attach
    ENTER
    mov rbx, rdi
    mov rdi, qword ptr [rbx + PG_FD]
    call _sq_file_id
    mov r12, rax
    mov r13, rdx
    LA rdi, _sq_inodes_mtx
    call _mutex_lock
    LDG r14, _sq_inodes
1:  test r14, r14
    jz 2f
    cmp qword ptr [r14 + IN_DEV], r12
    jne 11f
    cmp qword ptr [r14 + IN_INO], r13
    je 3f
11: mov r14, qword ptr [r14 + IN_NEXT]
    jmp 1b
2:  mov edi, IN_SIZE                # a new entry (zeroed)
    call _heap_alloc
    mov r14, rax
    test r14, r14
    jz 8f
    mov qword ptr [r14 + IN_DEV], r12
    mov qword ptr [r14 + IN_INO], r13
    LDG rax, _sq_inodes
    mov qword ptr [r14 + IN_NEXT], rax
    STG r14, _sq_inodes
3:  inc qword ptr [r14 + IN_NREF]
    mov qword ptr [rbx + PG_INODE], r14
    LA rdi, _sq_inodes_mtx
    call _mutex_unlock
    mov eax, SQ_OK
    LEAVE
8:  LA rdi, _sq_inodes_mtx
    call _mutex_unlock
    mov eax, SQ_NOMEM
    LEAVE

# void close_unused(inode) — closes the deferred descriptors (inode mutex held)
#   rbx inode, r12 node
close_unused:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov r12, qword ptr [rbx + IN_UNUSED]
    mov qword ptr [rbx + IN_UNUSED], 0
1:  test r12, r12
    jz 9f
    mov rdi, qword ptr [r12 + 8]
    call _close
    mov rdi, r12
    mov r12, qword ptr [r12]
    call _heap_free
    jmp 1b
9:  add rsp, 8
    pop r12
    pop rbx
    ret

# void close_or_defer(inode, fd) — inode mutex held: while a connection of
# this process holds a lock, closing would drop it (POSIX): keep the fd
#   rbx inode, r12 fd
close_or_defer:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov r12, rsi
    cmp qword ptr [rbx + IN_NLOCK], 0
    je 5f
    mov edi, 16                     # [next, fd]
    call _heap_alloc
    test rax, rax
    jz 5f                           # no memory: close anyway (as SQLite would fail)
    mov rcx, qword ptr [rbx + IN_UNUSED]
    mov qword ptr [rax], rcx
    mov qword ptr [rax + 8], r12
    mov qword ptr [rbx + IN_UNUSED], rax
    jmp 9f
5:  mov rdi, r12
    call _close
9:  add rsp, 8
    pop r12
    pop rbx
    ret

# void _os_close_fd(pager, fd) — another descriptor of this pager's file
# (the read-only one a hot-journal upgrade replaces)
#   rbx inode, r12 fd
FN _os_close_fd
    push rbx
    push r12
    sub rsp, 8
    mov rbx, qword ptr [rdi + PG_INODE]
    mov r12, rsi
    test rbx, rbx
    jnz 1f
    mov rdi, r12
    call _close
    jmp 9f
1:  mov rdi, rbx
    call _mutex_lock
    mov rdi, rbx
    mov rsi, r12
    call close_or_defer
    mov rdi, rbx
    call _mutex_unlock
9:  add rsp, 8
    pop r12
    pop rbx
    ret

# void _os_detach(pager) — closes PG_FD (deferred while another connection
# holds a lock), drops the reference; the last one frees the entry. The
# pager holds no lock (it unlocked first).
#   rbx pager, r12 inode, r13 fd
FN _os_detach
    ENTER
    mov rbx, rdi
    mov r12, qword ptr [rbx + PG_INODE]
    mov r13, qword ptr [rbx + PG_FD]
    mov qword ptr [rbx + PG_INODE], 0
    test r12, r12
    jnz 1f
    mov rdi, r13
    call _close
    LEAVE
1:  LA rdi, _sq_inodes_mtx
    call _mutex_lock
    mov rdi, r12
    call _mutex_lock
    mov rdi, r12
    mov rsi, r13
    call close_or_defer
    dec qword ptr [r12 + IN_NREF]
    jnz 5f
    mov rdi, r12                    # the last connection: entry goes
    call close_unused
    LA rax, _sq_inodes              # unlink
1:  mov rcx, qword ptr [rax]
    test rcx, rcx
    jz 2f
    cmp rcx, r12
    je 3f
    lea rax, [rcx + IN_NEXT]
    jmp 1b
3:  mov rcx, qword ptr [r12 + IN_NEXT]
    mov qword ptr [rax], rcx
2:  mov rdi, r12
    call _mutex_unlock
    mov rdi, r12
    call _heap_free
    jmp 6f
5:  mov rdi, r12
    call _mutex_unlock
6:  LA rdi, _sq_inodes_mtx
    call _mutex_unlock
    LEAVE

# ---------------------------------------------------------------------------
#  locks (os_unix.c unixLock / posixUnlock)
# ---------------------------------------------------------------------------

# err flock(pager = rbx, type, start, len) — one fcntl F_SETLK
.macro FLOCK type, start, len
    mov rdi, rbx
    mov esi, \type
    mov edx, \start
    mov ecx, \len
    call _pager_lock
.endm

# err _os_lock(pager, level) — raise this connection's lock to level
# (SHARED from NONE; RESERVED from SHARED; EXCLUSIVE from RESERVED or
# PENDING). SQ_BUSY when another connection of this process or another
# process stands in the way; an EXCLUSIVE that fails after PENDING was
# taken leaves the connection at PENDING (new readers are kept out; retry
# or unlock).
#   rbx pager, r12 level, r13 the pager's level, r14 inode, r15 err;
#   rax the process's level (until the first fcntl)
FN _os_lock
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, qword ptr [rbx + PG_LOCK]
    cmp r13, r12
    jae 80f
    mov r14, qword ptr [rbx + PG_INODE]
    mov rdi, r14
    call _mutex_lock
    mov rax, qword ptr [r14 + IN_LEVEL]
    mov r15d, SQ_BUSY
    # another connection here holds a lock that precludes this one
    cmp r13, rax
    je 1f
    cmp rax, LOCK_PENDING
    jae 90f
    cmp r12, LOCK_SHARED
    ja 90f
1:  # SHARED while the process already holds SHARED / RESERVED: count it
    cmp r12, LOCK_SHARED
    jne 2f
    cmp rax, LOCK_SHARED
    je 11f
    cmp rax, LOCK_RESERVED
    jne 2f
11: mov qword ptr [rbx + PG_LOCK], LOCK_SHARED
    inc qword ptr [r14 + IN_NSHARED]
    inc qword ptr [r14 + IN_NLOCK]
    xor r15d, r15d
    jmp 90f
2:  # PENDING first: before SHARED (read) and before EXCLUSIVE (write)
    cmp r12, LOCK_SHARED
    je 21f
    cmp r12, LOCK_EXCLUSIVE
    jne 3f
    cmp r13, LOCK_PENDING
    jae 3f
    FLOCK F_WRLCK, SQ_PENDING_BYTE, 1
    mov r15, rax
    test rax, rax
    jnz 90f
    mov qword ptr [rbx + PG_LOCK], LOCK_PENDING
    mov qword ptr [r14 + IN_LEVEL], LOCK_PENDING
    jmp 3f
21: FLOCK F_RDLCK, SQ_PENDING_BYTE, 1
    mov r15, rax
    test rax, rax
    jnz 90f
3:  cmp r12, LOCK_SHARED
    jne 4f
    FLOCK F_RDLCK, SQ_SHARED_FIRST, SQ_SHARED_SIZE
    mov r15, rax
    FLOCK F_UNLCK, SQ_PENDING_BYTE, 1
    test r15, r15
    jnz 90f
    mov qword ptr [rbx + PG_LOCK], LOCK_SHARED
    mov qword ptr [r14 + IN_LEVEL], LOCK_SHARED
    mov qword ptr [r14 + IN_NSHARED], 1
    inc qword ptr [r14 + IN_NLOCK]
    jmp 90f
4:  cmp r12, LOCK_EXCLUSIVE
    jne 5f
    mov r15d, SQ_BUSY               # another thread still reads
    cmp qword ptr [r14 + IN_NSHARED], 1
    ja 90f
    FLOCK F_WRLCK, SQ_SHARED_FIRST, SQ_SHARED_SIZE
    mov r15, rax
    jmp 6f
5:  FLOCK F_WRLCK, SQ_RESERVED_BYTE, 1
    mov r15, rax
6:  test r15, r15
    jnz 90f
    mov qword ptr [rbx + PG_LOCK], r12
    mov qword ptr [r14 + IN_LEVEL], r12
90: mov rdi, r14
    call _mutex_unlock
    mov rax, r15
    LEAVE
80: mov eax, SQ_OK
    LEAVE

# void _os_unlock(pager, level) — lower this connection's lock to level:
# NONE or SHARED (as posixUnlock), or RESERVED (drops a PENDING that an
# EXCLUSIVE attempt left; the cache-spill path)
#   rbx pager, r12 level, r13 the pager's level, r14 inode
FN _os_unlock
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, qword ptr [rbx + PG_LOCK]
    cmp r13, r12
    jbe 99f
    mov r14, qword ptr [rbx + PG_INODE]
    mov rdi, r14
    call _mutex_lock
    cmp r12, LOCK_RESERVED
    jne 1f
    FLOCK F_UNLCK, SQ_PENDING_BYTE, 1
    mov qword ptr [r14 + IN_LEVEL], r12
    jmp 80f
1:  cmp r13, LOCK_SHARED
    jbe 2f
    cmp r12, LOCK_SHARED            # RESERVED / PENDING / EXCLUSIVE → SHARED
    jne 11f
    FLOCK F_RDLCK, SQ_SHARED_FIRST, SQ_SHARED_SIZE
11: FLOCK F_UNLCK, SQ_PENDING_BYTE, 2   # PENDING + RESERVED
    mov qword ptr [r14 + IN_LEVEL], LOCK_SHARED
2:  test r12, r12                   # → NONE
    jnz 80f
    mov rax, qword ptr [r14 + IN_NSHARED]
    dec rax
    jns 21f
    xor eax, eax
21: mov qword ptr [r14 + IN_NSHARED], rax
    test rax, rax
    jnz 3f
    FLOCK F_UNLCK, SQ_PENDING_BYTE, (2 + SQ_SHARED_SIZE)
    mov qword ptr [r14 + IN_LEVEL], 0
3:  mov rax, qword ptr [r14 + IN_NLOCK]
    dec rax
    jns 31f
    xor eax, eax
31: mov qword ptr [r14 + IN_NLOCK], rax
    test rax, rax
    jnz 80f
    mov rdi, r14
    call close_unused
80: mov qword ptr [rbx + PG_LOCK], r12
    mov rdi, r14
    call _mutex_unlock
99: LEAVE

# bool _os_reserved(pager) — sqlite3OsCheckReservedLock: another
# connection of this process holds RESERVED or more, or another process
# holds the RESERVED byte (probed by taking and releasing it). The caller
# holds SHARED.
#   rbx pager, r14 inode, r15 result
FN _os_reserved
    ENTER
    mov rbx, rdi
    mov r14, qword ptr [rbx + PG_INODE]
    mov rdi, r14
    call _mutex_lock
    mov r15d, 1
    cmp qword ptr [r14 + IN_LEVEL], LOCK_SHARED
    ja 9f
    FLOCK F_WRLCK, SQ_RESERVED_BYTE, 1
    cmp rax, SQ_BUSY
    je 9f
    xor r15d, r15d
    test rax, rax
    jnz 9f
    FLOCK F_UNLCK, SQ_RESERVED_BYTE, 1
9:  mov rdi, r14
    call _mutex_unlock
    mov rax, r15
    LEAVE

# ---------------------------------------------------------------------------
#  the busy handler
# ---------------------------------------------------------------------------

# bool _sq_busy(pager, count) — sqliteDefaultBusyHandler: the count-th
# retry sleeps 1, 2, 5, 10, 15, 20, 25, 25, 25, 50, 50, 100, 100 … ms while
# the total stays within PG_BUSYTO (ms); 0 = give up (SQ_BUSY)
#   r9 timeout, r11 delay, r8 prior total
FN _sq_busy
    mov r9, qword ptr [rdi + PG_BUSYTO]
    test r9, r9
    jle 8f
    cmp rsi, NDELAY
    jae 1f
    LA r10, l_delays
    movzx r11d, byte ptr [r10 + rsi]    # delay
    LA r10, l_totals
    movzx r8d, byte ptr [r10 + rsi]     # prior
    jmp 2f
1:  mov r11d, 100
    lea r8, [rsi - (NDELAY - 1)]
    imul r8, r11
    add r8, 228
2:  lea rax, [r8 + r11]
    cmp rax, r9
    jle 3f
    mov r11, r9
    sub r11, r8
    test r11, r11
    jle 8f
3:  imul rdi, r11, 1000
    sub rsp, 8
    call _sleep_us
    add rsp, 8
    mov eax, 1
    ret
8:  xor eax, eax
    ret
