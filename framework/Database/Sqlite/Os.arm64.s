// ============================================================================
//  SQLite OS layer for threads (AArch64) — phase T: the per-thread SQL
//  block, SQLite's in-process inode lock table (os_unix.c's unixInodeInfo)
//  and the busy handler. Contract: framework/View/ENGINE.md, "SQL engine —
//  threads"; layouts: sqlite.inc (IN_*, PG_INODE, PG_BUSYTO), sql.inc (SQT_*).
//
//    block      _sqlt_get()                 this thread's SQL block (0 = no memory)
//    void       _sqlt_exit_hook(ctx)        _tc_exit_hook: frees ctx's block
//    err        _os_attach(pager)           PG_FD's inode entry → PG_INODE
//    void       _os_detach(pager)           closes PG_FD (deferred while locked)
//    void       _os_close_fd(pager, fd)     close another fd of the same file
//    err        _os_lock(pager, level)      LOCK_SHARED / RESERVED / EXCLUSIVE
//    void       _os_unlock(pager, level)    LOCK_NONE / SHARED / RESERVED (from PENDING)
//    bool       _os_reserved(pager)         another connection or process holds RESERVED+
//    bool       _sq_busy(pager, count)      sleep per SQLite's schedule; 0 = give up
//    (dev, ino) _sq_file_id(fd)
//
//  POSIX fcntl locks belong to the PROCESS: two threads never conflict, and
//  closing any descriptor of a file drops every lock the process holds on
//  it. So, as SQLite: one INODE per (st_dev, st_ino) shared by every pager
//  on that file, with a mutex, the process-wide level (IN_LEVEL), the
//  number of connections holding SHARED or more (IN_NSHARED, IN_NLOCK), and
//  descriptors whose close waits until no connection holds a lock
//  (IN_UNUSED). The real fcntl lock is taken / released only on the
//  transitions of the process-wide state, so other processes (sqlite3)
//  see exactly what they would see from one SQLite process.
// ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"

.globl _sq_inodes, _sq_inodes_mtx
SECTION_DATA
.p2align 3
_sq_inodes:     .quad 0             // INODE list (IN_NEXT), guarded by _sq_inodes_mtx
_sq_inodes_mtx: .quad 0

SECTION_CONST
// sqliteDefaultBusyHandler: delays and their running totals (ms)
l_delays: .byte 1, 2, 5, 10, 15, 20, 25, 25, 25, 50, 50, 100
l_totals: .byte 0, 1, 3, 8, 18, 33, 53, 78, 103, 128, 178, 228
.equ NDELAY, 12

SECTION_TEXT

// ---------------------------------------------------------------------------
//  the per-thread block
// ---------------------------------------------------------------------------

// block _sqlt_get() — this thread's SQL block, allocated (zeroed) on first
// use; 0 when the heap is exhausted. Preserves x1..x7 on the fast path only.
FN _sqlt_get
    TCTX x9
    ldr x0, [x9, #TC_SQL]
    cbz x0, 1f
    ret
1:  stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x9
    mov x0, #SQT_SIZE
    bl _heap_alloc
    cbz x0, 9f
    mov x9, #-1
    str x9, [x0, #SQT_TX_SP]
    str x0, [x19, #TC_SQL]
    LA x9, _sqlt_exit_hook          // freed when the thread exits
    STG x9, _tc_exit_hook, x10
9:  ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// void _sqlt_exit_hook(ctx) — the thread runtime calls it on an exiting
// worker (ENGINE.md "Threads")
FN _sqlt_exit_hook
    cbz x0, 9f
    ldr x9, [x0, #TC_SQL]
    str xzr, [x0, #TC_SQL]
    mov x0, x9
    cbz x0, 9f
    b _heap_free
9:  ret

// ---------------------------------------------------------------------------
//  the inode table
// ---------------------------------------------------------------------------

// (dev, ino) _sq_file_id(fd) — (0, 0) when fstat fails
FN _sq_file_id
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    sub sp, sp, #144
    mov x1, sp
.if OS_DARWIN
    bl _fstat                       // struct stat (64-bit inodes): st_dev i32 @0, st_ino u64 @8
    cbnz w0, 8f
    ldrsw x0, [sp]
    ldr x1, [sp, #8]
.else
    mov x8, #80                     // SYS_fstat: st_dev u64 @0, st_ino u64 @8
    svc #0
    tbnz x0, #63, 8f
    ldp x0, x1, [sp]
.endif
    b 9f
8:  mov x0, #0
    mov x1, #0
9:  add sp, sp, #144
    ldp x29, x30, [sp], #16
    ret

// err _os_attach(pager) — find or create PG_FD's INODE, take a reference
FN _os_attach
    ENTER
    mov x19, x0
    ldr x0, [x19, #PG_FD]
    bl _sq_file_id
    mov x20, x0
    mov x21, x1
    LA x0, _sq_inodes_mtx
    bl _mutex_lock
    LDG x22, _sq_inodes
1:  cbz x22, 2f
    ldp x9, x10, [x22, #IN_DEV]
    cmp x9, x20
    ccmp x10, x21, #0, eq
    b.eq 3f
    ldr x22, [x22, #IN_NEXT]
    b 1b
2:  mov x0, #IN_SIZE                // a new entry (zeroed)
    bl _heap_alloc
    mov x22, x0
    cbz x22, 8f
    stp x20, x21, [x22, #IN_DEV]
    LDG x9, _sq_inodes
    str x9, [x22, #IN_NEXT]
    STG x22, _sq_inodes, x9
3:  ldr x9, [x22, #IN_NREF]
    add x9, x9, #1
    str x9, [x22, #IN_NREF]
    str x22, [x19, #PG_INODE]
    LA x0, _sq_inodes_mtx
    bl _mutex_unlock
    mov x0, #SQ_OK
    LEAVE
8:  LA x0, _sq_inodes_mtx
    bl _mutex_unlock
    mov x0, #SQ_NOMEM
    LEAVE

// void close_unused(inode) — closes the deferred descriptors (inode mutex held)
close_unused:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov x19, x0
    ldr x20, [x19, #IN_UNUSED]
    str xzr, [x19, #IN_UNUSED]
1:  cbz x20, 9f
    ldr x0, [x20, #8]
    bl _close
    mov x0, x20
    ldr x20, [x20]
    bl _heap_free
    b 1b
9:  ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// void close_or_defer(inode, fd) — inode mutex held: while a connection of
// this process holds a lock, closing would drop it (POSIX): keep the fd
close_or_defer:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov x19, x0
    mov x20, x1
    ldr x9, [x19, #IN_NLOCK]
    cbz x9, 5f
    mov x0, #16                     // [next, fd]
    bl _heap_alloc
    cbz x0, 5f                      // no memory: close anyway (as SQLite would fail)
    ldr x9, [x19, #IN_UNUSED]
    stp x9, x20, [x0]
    str x0, [x19, #IN_UNUSED]
    b 9f
5:  mov x0, x20
    bl _close
9:  ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// void _os_close_fd(pager, fd) — another descriptor of this pager's file
// (the read-only one a hot-journal upgrade replaces)
FN _os_close_fd
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    ldr x19, [x0, #PG_INODE]
    mov x20, x1
    cbnz x19, 1f
    mov x0, x20
    bl _close
    b 9f
1:  mov x0, x19
    bl _mutex_lock
    mov x0, x19
    mov x1, x20
    bl close_or_defer
    mov x0, x19
    bl _mutex_unlock
9:  ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// void _os_detach(pager) — closes PG_FD (deferred while another connection
// holds a lock), drops the reference; the last one frees the entry. The
// pager holds no lock (it unlocked first).
FN _os_detach
    ENTER
    mov x19, x0
    ldr x20, [x19, #PG_INODE]
    ldr x21, [x19, #PG_FD]
    str xzr, [x19, #PG_INODE]
    cbnz x20, 1f
    mov x0, x21
    bl _close
    LEAVE
1:  LA x0, _sq_inodes_mtx
    bl _mutex_lock
    mov x0, x20
    bl _mutex_lock
    mov x0, x20
    mov x1, x21
    bl close_or_defer
    ldr x9, [x20, #IN_NREF]
    sub x9, x9, #1
    str x9, [x20, #IN_NREF]
    cbnz x9, 5f
    mov x0, x20                     // the last connection: entry goes
    bl close_unused
    LA x9, _sq_inodes               // unlink
1:  ldr x10, [x9]
    cbz x10, 2f
    cmp x10, x20
    b.eq 3f
    add x9, x10, #IN_NEXT
    b 1b
3:  ldr x10, [x20, #IN_NEXT]
    str x10, [x9]
2:  mov x0, x20
    bl _mutex_unlock
    mov x0, x20
    bl _heap_free
    b 6f
5:  mov x0, x20
    bl _mutex_unlock
6:  LA x0, _sq_inodes_mtx
    bl _mutex_unlock
    LEAVE

// ---------------------------------------------------------------------------
//  locks (os_unix.c unixLock / posixUnlock)
// ---------------------------------------------------------------------------

// err flock(pager, type, start, len) — one fcntl F_SETLK
.macro FLOCK type, start, len
    mov x0, x19
    mov x1, #\type
    movz x2, #((\start) & 0xffff)
    movk x2, #((\start) >> 16), lsl #16
    mov x3, #\len
    bl _pager_lock
.endm

// err _os_lock(pager, level) — raise this connection's lock to level
// (SHARED from NONE; RESERVED from SHARED; EXCLUSIVE from RESERVED or
// PENDING). SQ_BUSY when another connection of this process or another
// process stands in the way; an EXCLUSIVE that fails after PENDING was
// taken leaves the connection at PENDING (new readers are kept out; retry
// or unlock).
FN _os_lock
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x19, #PG_LOCK]
    cmp x21, x20
    b.hs 80f
    ldr x22, [x19, #PG_INODE]
    mov x0, x22
    bl _mutex_lock
    ldr x23, [x22, #IN_LEVEL]
    mov x24, #SQ_BUSY
    // another connection here holds a lock that precludes this one
    cmp x21, x23
    b.eq 1f
    cmp x23, #LOCK_PENDING
    b.hs 90f
    cmp x20, #LOCK_SHARED
    b.hi 90f
1:  // SHARED while the process already holds SHARED / RESERVED: count it
    cmp x20, #LOCK_SHARED
    b.ne 2f
    cmp x23, #LOCK_SHARED
    b.eq 11f
    cmp x23, #LOCK_RESERVED
    b.ne 2f
11: mov x9, #LOCK_SHARED
    str x9, [x19, #PG_LOCK]
    ldr x9, [x22, #IN_NSHARED]
    add x9, x9, #1
    str x9, [x22, #IN_NSHARED]
    ldr x9, [x22, #IN_NLOCK]
    add x9, x9, #1
    str x9, [x22, #IN_NLOCK]
    mov x24, #SQ_OK
    b 90f
2:  // PENDING first: before SHARED (read) and before EXCLUSIVE (write)
    cmp x20, #LOCK_SHARED
    b.eq 21f
    cmp x20, #LOCK_EXCLUSIVE
    b.ne 3f
    cmp x21, #LOCK_PENDING
    b.hs 3f
    FLOCK F_WRLCK, SQ_PENDING_BYTE, 1
    mov x24, x0
    cbnz x24, 90f
    mov x9, #LOCK_PENDING
    str x9, [x19, #PG_LOCK]
    str x9, [x22, #IN_LEVEL]
    b 3f
21: FLOCK F_RDLCK, SQ_PENDING_BYTE, 1
    mov x24, x0
    cbnz x24, 90f
3:  cmp x20, #LOCK_SHARED
    b.ne 4f
    FLOCK F_RDLCK, SQ_SHARED_FIRST, SQ_SHARED_SIZE
    mov x24, x0
    FLOCK F_UNLCK, SQ_PENDING_BYTE, 1
    cbnz x24, 90f
    mov x9, #LOCK_SHARED
    str x9, [x19, #PG_LOCK]
    str x9, [x22, #IN_LEVEL]
    mov x9, #1
    str x9, [x22, #IN_NSHARED]
    ldr x9, [x22, #IN_NLOCK]
    add x9, x9, #1
    str x9, [x22, #IN_NLOCK]
    b 90f
4:  cmp x20, #LOCK_EXCLUSIVE
    b.ne 5f
    ldr x9, [x22, #IN_NSHARED]      // another thread still reads
    mov x24, #SQ_BUSY
    cmp x9, #1
    b.hi 90f
    FLOCK F_WRLCK, SQ_SHARED_FIRST, SQ_SHARED_SIZE
    mov x24, x0
    b 6f
5:  FLOCK F_WRLCK, SQ_RESERVED_BYTE, 1
    mov x24, x0
6:  cbnz x24, 90f
    str x20, [x19, #PG_LOCK]
    str x20, [x22, #IN_LEVEL]
90: mov x0, x22
    bl _mutex_unlock
    mov x0, x24
    LEAVE
80: mov x0, #SQ_OK
    LEAVE

// void _os_unlock(pager, level) — lower this connection's lock to level:
// NONE or SHARED (as posixUnlock), or RESERVED (drops a PENDING that an
// EXCLUSIVE attempt left; the cache-spill path)
FN _os_unlock
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x21, [x19, #PG_LOCK]
    cmp x21, x20
    b.ls 99f
    ldr x22, [x19, #PG_INODE]
    mov x0, x22
    bl _mutex_lock
    cmp x20, #LOCK_RESERVED
    b.ne 1f
    FLOCK F_UNLCK, SQ_PENDING_BYTE, 1
    str x20, [x22, #IN_LEVEL]
    b 80f
1:  cmp x21, #LOCK_SHARED
    b.ls 2f
    cmp x20, #LOCK_SHARED           // RESERVED / PENDING / EXCLUSIVE → SHARED
    b.ne 11f
    FLOCK F_RDLCK, SQ_SHARED_FIRST, SQ_SHARED_SIZE
11: FLOCK F_UNLCK, SQ_PENDING_BYTE, 2   // PENDING + RESERVED
    mov x9, #LOCK_SHARED
    str x9, [x22, #IN_LEVEL]
2:  cbnz x20, 80f                   // → NONE
    ldr x9, [x22, #IN_NSHARED]
    subs x9, x9, #1
    csel x9, xzr, x9, lt
    str x9, [x22, #IN_NSHARED]
    cbnz x9, 3f
    FLOCK F_UNLCK, SQ_PENDING_BYTE, (2 + SQ_SHARED_SIZE)
    str xzr, [x22, #IN_LEVEL]
3:  ldr x9, [x22, #IN_NLOCK]
    subs x9, x9, #1
    csel x9, xzr, x9, lt
    str x9, [x22, #IN_NLOCK]
    cbnz x9, 80f
    mov x0, x22
    bl close_unused
80: str x20, [x19, #PG_LOCK]
    mov x0, x22
    bl _mutex_unlock
99: LEAVE

// bool _os_reserved(pager) — sqlite3OsCheckReservedLock: another
// connection of this process holds RESERVED or more, or another process
// holds the RESERVED byte (probed by taking and releasing it). The caller
// holds SHARED.
FN _os_reserved
    ENTER
    mov x19, x0
    ldr x22, [x19, #PG_INODE]
    mov x0, x22
    bl _mutex_lock
    mov x24, #1
    ldr x9, [x22, #IN_LEVEL]
    cmp x9, #LOCK_SHARED
    b.hi 9f
    FLOCK F_WRLCK, SQ_RESERVED_BYTE, 1
    cmp x0, #SQ_BUSY
    b.eq 9f
    mov x24, #0
    cbnz x0, 9f
    FLOCK F_UNLCK, SQ_RESERVED_BYTE, 1
9:  mov x0, x22
    bl _mutex_unlock
    mov x0, x24
    LEAVE

// ---------------------------------------------------------------------------
//  the busy handler
// ---------------------------------------------------------------------------

// bool _sq_busy(pager, count) — sqliteDefaultBusyHandler: the count-th
// retry sleeps 1, 2, 5, 10, 15, 20, 25, 25, 25, 50, 50, 100, 100 … ms while
// the total stays within PG_BUSYTO (ms); 0 = give up (SQ_BUSY)
FN _sq_busy
    ldr x9, [x0, #PG_BUSYTO]
    cmp x9, #0
    b.le 8f
    cmp x1, #NDELAY
    b.hs 1f
    LA x10, l_delays
    ldrb w11, [x10, x1]             // delay
    LA x10, l_totals
    ldrb w12, [x10, x1]             // prior
    b 2f
1:  mov x11, #100
    sub x12, x1, #(NDELAY - 1)
    mul x12, x12, x11
    add x12, x12, #228
2:  add x13, x12, x11
    cmp x13, x9
    b.le 3f
    sub x11, x9, x12
    cmp x11, #0
    b.le 8f
3:  stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x10, #1000
    mul x0, x11, x10
    bl _sleep_us
    mov x0, #1
    ldp x29, x30, [sp], #16
    ret
8:  mov x0, #0
    ret
