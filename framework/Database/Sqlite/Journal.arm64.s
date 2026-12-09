// ============================================================================
//  SQLite write transactions (AArch64) — the rollback journal (DELETE mode,
//  byte-compatible with SQLite's), RESERVED / EXCLUSIVE locks, dirty pages,
//  the free list, savepoints and hot-journal recovery.
//  Contract: framework/View/ENGINE.md, "SQLite storage — write API (D4)";
//  layouts: sqlite.inc (PG_*, PCE_*, SP_*, FAULT_*).
//
//    err          _pager_begin_write(pager)
//    (page, err)  _pager_write(pager, pgno)        journal + pin before modifying
//    (pgno, page, err) _pager_alloc_page(pager)
//    err          _pager_free_page(pager, pgno)
//    err          _pager_commit(pager)
//    err          _pager_rollback(pager)
//    (level, err) _pager_savepoint_open(pager)
//    err          _pager_savepoint_release(pager, level)
//    err          _pager_savepoint_rollback(pager, level)
//    err          _pager_bump_schema_cookie(pager)
//    err          _pager_set_meta(pager, off, value)
//    err          _pager_set_page_size(pager, size)
//    internal (Pager.<arch>.s): _pager_rw_upgrade(pager), _pager_hot_check(pager) → err
//
//  The journal (sqlite3 pager.c): a 28-byte header padded to one sector
//  (we write 512) — magic d9 d5 05 f9 20 a1 63 d7, nRec, checksum nonce,
//  original page count, sector size, page size — then records [pgno, page,
//  checksum] where checksum = nonce + page[psize-200] + page[psize-400] + …
//  nRec stays 0 until commit syncs the records, writes nRec and syncs again:
//  a crash before that leaves a journal with nothing to roll back (the
//  database file is not touched before then). The file is written only at
//  commit, under EXCLUSIVE; dirty pages stay pinned in the cache until then.
// ============================================================================
.include "laravel.inc"
.include "sqlite.inc"

.macro BE32 wd, base, off
    ldr \wd, [\base, \off]
    rev \wd, \wd
.endm
// PUT32 wsrc, xbase, off — big-endian store (clobbers w16)
.macro PUT32 ws, base, off
    rev w16, \ws
    str w16, [\base, \off]
.endm

.equ JHDR_SECTOR, 512
.equ SQLITE_VERSION_NUMBER, 3045002     // what the oracle's SQLite (3.45.2) writes at 96

SECTION_CONST
l_jmagic: .byte 0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7

SECTION_CSTRING
l_fault_env: .asciz "DB_FAULT"
l_f1: .asciz "after-journal-write"
l_f2: .asciz "after-journal-sync"
l_f3: .asciz "mid-db-write"
l_f4: .asciz "before-journal-delete"
l_f5: .asciz "after-commit"
l_f6: .asciz "after-spill"

SECTION_CONST
.p2align 3
l_faults: .quad l_f1, l_f2, l_f3, l_f4, l_f5, l_f6 // FAULT_* order

SECTION_TEXT

// ---------------------------------------------------------------------------
//  small helpers
// ---------------------------------------------------------------------------

// void jzero(ptr, len) — leaf; len a multiple of 8
jzero:
    cbz x1, 2f
1:  str xzr, [x0], #8
    subs x1, x1, #8
    b.hi 1b
2:  ret

// u32 jcksum(data, psize, nonce) — leaf; SQLite's pager_cksum
jcksum:
    mov x9, x2
    sub x10, x1, #200
1:  cmp x10, #0
    b.le 2f
    ldrb w11, [x0, x10]
    add w9, w9, w11
    sub x10, x10, #200
    b 1b
2:  mov w0, w9
    ret

// u32 lockpage(psize) — leaf; the page holding PENDING_BYTE (never used)
lockpage:
    mov x9, #SQ_PENDING_BYTE
    udiv x0, x9, x0
    add x0, x0, #1
    ret

// err pwrite_full(fd, buf, len, off)
pwrite_full:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
1:  cbz x21, 8f
    mov x0, x19
    mov x1, x20
    mov x2, x21
    mov x3, x22
    bl _sys_pwrite
    cmp x0, #0
    b.le 9f
    add x20, x20, x0
    add x22, x22, x0
    sub x21, x21, x0
    b 1b
8:  mov x0, #SQ_OK
    LEAVE
9:  mov x0, #SQ_IOERR
    LEAVE

// n pread_full(fd, buf, len, off) — bytes read (short at end of file), -1 on error
pread_full:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, #0
1:  cmp x23, x21
    b.hs 8f
    mov x0, x19
    add x1, x20, x23
    sub x2, x21, x23
    add x3, x22, x23
    bl _sys_pread
    cmp x0, #0
    b.lt 9f
    b.eq 8f
    add x23, x23, x0
    b 1b
8:  mov x0, x23
    LEAVE
9:  mov x0, #-1
    LEAVE

// void jfault(pager, point) — DB_FAULT: _exit(77) at that point
jfault:
    ldr x9, [x0, #PG_FAULT]
    cmp x9, x1
    b.eq 1f
    ret
1:  mov x0, #77
    b _sys_exit

// FAULT_* parse_fault() — the DB_FAULT environment variable
parse_fault:
    ENTER
    LA x0, l_fault_env
    bl _getenv
    mov x19, x0
    mov x20, #0
    cbz x19, 9f
    LA x21, l_faults
    mov x22, #1
1:  mov x0, x19
    ldr x1, [x21], #8
    bl _str_cmp_eq
    cbnz x0, 8f
    add x22, x22, #1
    cmp x22, #FAULT_AFTER_SPILL
    b.ls 1b
    b 9f
8:  mov x20, x22
9:  mov x0, x20
    LEAVE

// void detach_schema(pager) — the cached schema is stale: keep it alive as
// PG_SCHEMA_OLD (callers may still hold it), free the previous old one
    .globl _pager_detach_schema
_pager_detach_schema:
detach_schema:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    ldr x0, [x19, #PG_SCHEMA_OLD]
    cbz x0, 1f
    bl _schema_free
1:  ldr x9, [x19, #PG_SCHEMA]
    str x9, [x19, #PG_SCHEMA_OLD]
    str xzr, [x19, #PG_SCHEMA]
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// void fields_from(pager, hdr) — leaf; the live header fields from a
// 100-byte header (page count excluded); hdr 0 = an empty database
fields_from:
    cbz x1, 5f
    BE32 w9, x1, #24
    str x9, [x0, #PG_CHANGE]
    BE32 w9, x1, #32
    str x9, [x0, #PG_FREETRUNK]
    BE32 w9, x1, #36
    str x9, [x0, #PG_FREECOUNT]
    BE32 w9, x1, #40
    str x9, [x0, #PG_COOKIE]
    BE32 w9, x1, #44
    str x9, [x0, #PG_SFORMAT]
    BE32 w9, x1, #52
    str x9, [x0, #PG_AUTOVAC]
    BE32 w9, x1, #56
    str x9, [x0, #PG_ENCODING]
    BE32 w9, x1, #60
    str x9, [x0, #PG_USERVER]
    BE32 w9, x1, #64
    str x9, [x0, #PG_INCRVAC]
    BE32 w9, x1, #68
    str x9, [x0, #PG_APPID]
    ret
5:  str xzr, [x0, #PG_CHANGE]
    str xzr, [x0, #PG_FREETRUNK]
    str xzr, [x0, #PG_FREECOUNT]
    str xzr, [x0, #PG_COOKIE]
    str xzr, [x0, #PG_SFORMAT]
    str xzr, [x0, #PG_AUTOVAC]
    str xzr, [x0, #PG_ENCODING]
    str xzr, [x0, #PG_USERVER]
    str xzr, [x0, #PG_INCRVAC]
    str xzr, [x0, #PG_APPID]
    ret

// err lock_exclusive(pager) — RESERVED → EXCLUSIVE through the inode table
// (Os): PENDING, then the SHARED range for writing. Busy: SQ_BUSY with the
// connection left at PENDING (no new readers) — retry, or _os_unlock.
lock_exclusive:
    mov x1, #LOCK_EXCLUSIVE
    b _os_lock

// void lock_downgrade_shared(pager) — EXCLUSIVE (+ RESERVED) → SHARED
lock_downgrade_shared:
    mov x1, #LOCK_SHARED
    b _os_unlock

// ---------------------------------------------------------------------------
//  hot journals
// ---------------------------------------------------------------------------

// void _pager_rw_upgrade(pager) — called by _pager_begin_read with no lock
// held: a read-only pager next to a journal reopens the file O_RDWR so a
// hot journal can be rolled back (closing the old descriptor drops POSIX
// locks, which is why this happens before locking)
FN _pager_rw_upgrade
    ENTER
    mov x19, x0
    ldr x9, [x19, #PG_FLAGS]
    tst x9, #PGF_READWRITE
    b.ne 9f
    ldr x9, [x19, #PG_RWFD]
    cbnz x9, 9f
    ldr x0, [x19, #PG_JPATH]
    cbz x0, 9f
    mov x1, #0                      // F_OK
    bl _access
    cmp x0, #0
    b.lt 9f
    ldr x0, [x19, #PG_PATH]
    mov x1, #O_RDWR
    mov x2, #0
    bl _open3
    cmp x0, #0
    b.lt 9f
    mov x20, x0
    ldr x1, [x19, #PG_FD]           // (deferred while another connection
    mov x0, x19                     // of this process holds a lock)
    bl _os_close_fd
    str x20, [x19, #PG_FD]
    mov x9, #1
    str x9, [x19, #PG_RWFD]
9:  LEAVE

// err _pager_hot_check(pager) — under SHARED: a journal that exists, is not
// empty, starts with a nonzero byte and whose writer is gone (we can take
// RESERVED) is hot: take EXCLUSIVE, play it back, delete it, back to SHARED
FN _pager_hot_check
    ENTER
    sub sp, sp, #16
    mov x19, x0
    mov x24, #SQ_OK
    ldr x0, [x19, #PG_JPATH]
    cbz x0, 90f
    mov x1, #0
    bl _access
    cmp x0, #0
    b.lt 90f
    ldr x0, [x19, #PG_JPATH]
    mov x1, #O_RDONLY
    mov x2, #0
    bl _open3
    cmp x0, #0
    b.lt 90f
    mov x20, x0                     // journal fd
    bl _fstat_size
    mov x21, x0                     // journal size
    cmp x21, #0
    b.le 80f
    strb wzr, [sp]
    mov x0, x20
    mov x1, sp
    mov x2, #1
    mov x3, #0
    bl _sys_pread
    ldrb w9, [sp]
    cbz w9, 80f                     // zeroed header: not hot
    mov x0, x19                     // a live writer holds RESERVED (another
    bl _os_reserved                 // thread or process): not hot
    cbnz x0, 80f
    ldr x0, [x19, #PG_FD]
    bl _fstat_size
    cmp x0, #0
    b.gt 1f
    mov x0, x19                     // an empty database: just delete it
    mov x1, #LOCK_RESERVED          // (under RESERVED, as SQLite)
    bl _os_lock
    cbnz x0, 80f
    ldr x0, [x19, #PG_JPATH]
    bl _sys_unlink
    b 70f
1:  ldr x9, [x19, #PG_FLAGS]
    tst x9, #PGF_READWRITE
    b.ne 2f
    ldr x9, [x19, #PG_RWFD]
    cbnz x9, 2f
    mov x24, #SQ_READONLY
    b 70f
2:  mov x0, x19                     // SHARED → EXCLUSIVE (via PENDING, as
    bl lock_exclusive               // pagerSharedLock): busy = other readers,
    mov x24, x0                     // the caller retries
    cbnz x0, 70f
    mov x0, x19
    mov x1, x20
    mov x2, x21
    bl pager_playback
    mov x24, x0
    cbnz x0, 3f
    ldr x0, [x19, #PG_JPATH]
    bl _sys_unlink
3:  mov x0, x19
    bl _pager_drop
    str xzr, [x19, #PG_HDRVALID]
    mov x0, x19
    bl lock_downgrade_shared
    b 80f
70: mov x0, x19                     // give RESERVED / PENDING back
    mov x1, #LOCK_SHARED
    bl _os_unlock
80: mov x0, x20
    bl _close
90: mov x0, x24
    add sp, sp, #16
    LEAVE

// err pager_playback(pager, jfd, jsize) — SQLite's pager_playback for a hot
// journal: every header segment, records with a valid checksum and
// pgno <= the original size are written back; the file is truncated to the
// original size; the database is synced. Stops quietly at the first bad
// header / record (as SQLite).
pager_playback:
    ENTER
    sub sp, sp, #48                 // [sp] header (28 bytes)
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, #0                     // journal offset
    mov x23, #0                     // page size (0: first header not read yet)
    mov x24, #0                     // sector size
    mov x25, #0                     // original page count
    mov x28, #0                     // record buffer
1:  add x9, x22, #28
    cmp x9, x21
    b.hi 80f
    mov x0, x20
    mov x1, sp
    mov x2, #28
    mov x3, x22
    bl pread_full
    cmp x0, #28
    b.ne 80f
    ldr x9, [sp]
    LA x10, l_jmagic
    ldr x10, [x10]
    cmp x9, x10
    b.ne 80f
    cbnz x23, 3f
    BE32 w24, sp, #20               // first header: sector and page size
    BE32 w23, sp, #24
    cbnz w23, 2f
    ldr x23, [x19, #PG_PSIZE]
2:  cmp x23, #512
    b.lo 80f
    cmp x23, #0x10000
    b.hi 80f
    sub x9, x23, #1
    tst x9, x23
    b.ne 80f
    cmp x24, #32
    b.lo 80f
    cmp x24, #0x10000
    b.hi 80f
    sub x9, x24, #1
    tst x9, x24
    b.ne 80f
    add x9, x22, x24
    cmp x9, x21
    b.hi 80f
    BE32 w25, sp, #16
    ldr x0, [x19, #PG_FD]           // truncate to the original size
    mul x1, x25, x23
    bl _sys_ftruncate
    cmp x0, #0
    b.lt 90f
    add x0, x23, #8
    bl _heap_alloc
    cbz x0, 91f
    mov x28, x0
    b 4f
3:  add x9, x22, x24
    cmp x9, x21
    b.hi 80f
4:  BE32 w26, sp, #8                // nRec
    mov w9, #-1
    cmp w26, w9
    b.ne 5f
    sub x9, x21, x22                // 0xffffffff: up to the end of the file
    sub x9, x9, x24
    add x10, x23, #8
    udiv x26, x9, x10
5:  BE32 w9, sp, #12
    str x9, [sp, #32]               // checksum nonce
    add x22, x22, x24               // first record
    mov x27, #0
6:  cmp x27, x26
    b.hs 7f
    mov x0, x20
    mov x1, x28
    add x2, x23, #8
    mov x3, x22
    bl pread_full
    add x9, x23, #8
    cmp x0, x9
    b.ne 80f
    BE32 w9, x28, #0                // pgno
    cbz w9, 80f
    str x9, [sp, #40]
    mov x0, x23
    bl lockpage
    ldr x9, [sp, #40]
    cmp x9, x0
    b.eq 80f
    add x0, x28, #4
    mov x1, x23
    ldr x2, [sp, #32]
    bl jcksum
    add x9, x28, #4
    ldr w10, [x9, x23]
    rev w10, w10
    cmp w0, w10
    b.ne 80f
    ldr x9, [sp, #40]
    cmp x9, x25
    b.hi 61f
    ldr x0, [x19, #PG_FD]
    add x1, x28, #4
    mov x2, x23
    sub x3, x9, #1
    mul x3, x3, x23
    bl pwrite_full
    cbnz x0, 90f
61: add x22, x22, x23
    add x22, x22, #8
    add x27, x27, #1
    b 6b
7:  sub x9, x24, #1                 // next header: the next sector boundary
    add x22, x22, x9
    udiv x22, x22, x24
    mul x22, x22, x24
    b 1b
80: cbz x23, 81f                    // done: sync what was written
    ldr x0, [x19, #PG_FD]
    bl _sys_fsync
81: mov x0, x28
    bl _heap_free
    mov x0, #SQ_OK
    add sp, sp, #48
    LEAVE
90: mov x0, x28
    bl _heap_free
    mov x0, #SQ_IOERR
    add sp, sp, #48
    LEAVE
91: mov x0, #SQ_NOMEM
    add sp, sp, #48
    LEAVE

// ---------------------------------------------------------------------------
//  transactions
// ---------------------------------------------------------------------------

// err _pager_begin_write(pager)
FN _pager_begin_write
    ENTER
    mov x19, x0
    ldr x9, [x19, #PG_TXN]
    cbnz x9, 80f
    ldr x9, [x19, #PG_FLAGS]
    tst x9, #PGF_READWRITE
    b.eq 92f
    mov x20, #0                     // 1 = we took SHARED here
    mov x22, #0                     // busy retries
    ldr x9, [x19, #PG_LOCK]
    cbnz x9, 1f
0:  mov x0, x19
    bl _pager_begin_read
    cbnz x0, 90f
    mov x20, #1
1:  ldr x9, [x19, #PG_AUTOVAC]
    mov x21, #SQ_AUTOVAC
    cbnz x9, 70f
    mov x0, x19                     // RESERVED (inode table + fcntl)
    mov x1, #LOCK_RESERVED
    bl _os_lock
    mov x21, x0
    cbz x0, 2f
    cmp x0, #SQ_BUSY                // busy: as sqlite3BtreeBeginTrans,
    b.ne 70f                        // wait with no lock held, then again
    mov x0, x19                     // from SHARED (statements hold only
    bl _pager_end_read              // their own SHARED: nothing read yet)
    mov x20, #0
    mov x0, x19
    mov x1, x22
    add x22, x22, #1
    bl _sq_busy
    cbnz x0, 0b
    b 70f
2:  mov x9, #1
    str x9, [x19, #PG_TXN]
    ldr x9, [x19, #PG_NPAGES]
    str x9, [x19, #PG_ORIGNP]
    str xzr, [x19, #PG_JNREC]
    str xzr, [x19, #PG_JOFF]
    str xzr, [x19, #PG_DIRTY]
    str xzr, [x19, #PG_NDIRTY]
    str xzr, [x19, #PG_NSAVE]
    str xzr, [x19, #PG_SPILLED]
    bl parse_fault
    str x0, [x19, #PG_FAULT]
    ldr x9, [x19, #PG_NPAGES]
    cbnz x9, 80f
    // an empty database: page 1 as SQLite's newDatabase() writes it
    mov x0, x19
    bl _pager_cache_budget
    mov x9, #1
    str x9, [x19, #PG_NPAGES]
    mov x0, x19
    mov x1, #1
    bl _pager_write
    cbnz x1, 60f
    mov x21, x0
    ldr x1, [x19, #PG_PSIZE]
    bl jzero
    LA x1, l_magic16
    ldp x9, x10, [x1]
    stp x9, x10, [x21]
    ldr x9, [x19, #PG_PSIZE]
    lsr x10, x9, #8
    strb w10, [x21, #16]
    lsr x10, x9, #16
    strb w10, [x21, #17]
    mov w10, #1
    strb w10, [x21, #18]
    strb w10, [x21, #19]
    ldr x10, [x19, #PG_USABLE]
    sub x10, x9, x10
    strb w10, [x21, #20]
    mov w10, #64
    strb w10, [x21, #21]
    mov w10, #32
    strb w10, [x21, #22]
    strb w10, [x21, #23]
    mov w10, #1
    strb w10, [x21, #31]            // page count 1
    mov w10, #BTP_LEAF_TABLE
    strb w10, [x21, #100]
    ldr x10, [x19, #PG_USABLE]      // content area starts at the end
    lsr x11, x10, #8
    strb w11, [x21, #105]
    strb w10, [x21, #106]
    mov x0, x19
    mov x1, #0
    bl fields_from
80: mov x0, #SQ_OK
    LEAVE
60: mov x21, x1
    mov x0, x19
    bl _pager_rollback
    mov x0, x21
    LEAVE
70: cbz x20, 71f                    // undo our SHARED lock
    mov x0, x19
    bl _pager_end_read
71: mov x0, x21
90: LEAVE
92: mov x0, #SQ_READONLY
    LEAVE

SECTION_CONST
l_magic16: .ascii "SQLite format 3\0"
SECTION_TEXT

// err open_journal(pager) — create <db>-journal with its header
open_journal:
    ENTER
    sub sp, sp, #JHDR_SECTOR
    mov x19, x0
    ldr x0, [x19, #PG_PSIZE]
    add x0, x0, #8
    bl _heap_alloc
    cbz x0, 91f
    str x0, [x19, #PG_JBUF]
    ldr x0, [x19, #PG_ORIGNP]       // the journaled-page bitmap (one bit
    lsr x0, x0, #6                  // per original page)
    add x0, x0, #2
    lsl x20, x0, #3
    mov x0, x20
    bl _heap_alloc
    cbz x0, 91f
    str x0, [x19, #PG_JBITS]
    mov x1, x20
    bl jzero
    ldr x0, [x19, #PG_JPATH]
    mov x1, #(O_RDWR | O_CREAT | O_TRUNC)
    mov x2, #0x1a4
    bl _open3
    cmp x0, #0
    b.lt 92f
    str x0, [x19, #PG_JFD]
    mov x0, sp
    mov x1, #JHDR_SECTOR
    bl jzero
    add x0, sp, #12                 // nonce
    mov x1, #4
    bl _random_bytes
    LA x9, l_jmagic
    ldr x9, [x9]
    str x9, [sp]
    ldr x9, [x19, #PG_ORIGNP]
    PUT32 w9, sp, #16
    mov w9, #JHDR_SECTOR
    PUT32 w9, sp, #20
    ldr x9, [x19, #PG_PSIZE]
    PUT32 w9, sp, #24
    BE32 w9, sp, #12
    str x9, [x19, #PG_NONCE]
    ldr x0, [x19, #PG_JFD]
    mov x1, sp
    mov x2, #JHDR_SECTOR
    mov x3, #0
    bl pwrite_full
    cbnz x0, 90f
    mov x9, #JHDR_SECTOR
    str x9, [x19, #PG_JOFF]
    str xzr, [x19, #PG_JNREC]
    mov x0, #SQ_OK
90: add sp, sp, #JHDR_SECTOR
    LEAVE
91: mov x0, #SQ_NOMEM
    b 90b
92: mov x0, #SQ_CANTOPEN
    b 90b

// err journal_append(pager, pgno, data) — one record
journal_append:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    ldr x22, [x19, #PG_JBUF]
    ldr x23, [x19, #PG_PSIZE]
    PUT32 w20, x22, #0
    add x0, x22, #4
    mov x1, x21
    mov x2, x23
    bl _sq_copy
    mov x0, x21
    mov x1, x23
    ldr x2, [x19, #PG_NONCE]
    bl jcksum
    add x9, x22, #4
    add x9, x9, x23
    PUT32 w0, x9, #0
    ldr x0, [x19, #PG_JFD]
    mov x1, x22
    add x2, x23, #8
    ldr x3, [x19, #PG_JOFF]
    bl pwrite_full
    cbnz x0, 9f
    ldr x9, [x19, #PG_JOFF]
    add x9, x9, x23
    add x9, x9, #8
    str x9, [x19, #PG_JOFF]
    ldr x9, [x19, #PG_JNREC]
    add x9, x9, #1
    str x9, [x19, #PG_JNREC]
9:  LEAVE

// err sp_add(pager, sp, pgno, copy) — append a record to a savepoint
sp_add:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    ldr x9, [x20, #SP_NREC]
    ldr x10, [x20, #SP_CAP]
    cmp x9, x10
    b.lo 2f
    lsl x23, x10, #1                // grow: double (16 at first)
    cmp x23, #16
    mov x9, #16
    csel x23, x9, x23, lo
    lsl x0, x23, #4
    bl _heap_alloc
    cbz x0, 91f
    mov x24, x0
    ldr x1, [x20, #SP_RECS]
    ldr x2, [x20, #SP_NREC]
    lsl x2, x2, #4
    bl _sq_copy
    ldr x0, [x20, #SP_RECS]
    bl _heap_free
    str x24, [x20, #SP_RECS]
    str x23, [x20, #SP_CAP]
2:  ldr x9, [x20, #SP_NREC]
    ldr x10, [x20, #SP_RECS]
    add x10, x10, x9, lsl #4
    stp x21, x22, [x10]
    add x9, x9, #1
    str x9, [x20, #SP_NREC]
    mov x0, #SQ_OK
    LEAVE
91: mov x0, #SQ_NOMEM
    LEAVE

// void sp_free_copies(sp) — frees every page copy; nrec = 0
sp_free_copies:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    str x21, [sp, #32]
    mov x19, x0
    ldr x20, [x19, #SP_RECS]
    ldr x21, [x19, #SP_NREC]
1:  cbz x21, 2f
    ldr x0, [x20, #8]
    bl _heap_free
    add x20, x20, #16
    sub x21, x21, #1
    b 1b
2:  str xzr, [x19, #SP_NREC]
    ldp x19, x20, [sp, #16]
    ldr x21, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// (page, err) _pager_write(pager, pgno)
FN _pager_write
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x9, [x19, #PG_TXN]
    cbz x9, 92f
    bl _pager_get
    cbnz x1, 91f
    mov x21, x0                     // data
    mov x22, x2                     // pce
    ldr x23, [x22, #PCE_FLAGS]
    tbnz x23, #0, 5f                // already dirty
    ldr x9, [x19, #PG_JFD]
    tbz x9, #63, 1f
    mov x0, x19
    bl open_journal
    cbnz x0, 90f
1:  ldr x9, [x19, #PG_ORIGNP]
    cmp x20, x9
    b.hi 2f
    ldr x10, [x19, #PG_JBITS]       // once per page and transaction (a
    lsr x11, x20, #3                // spilled page may come back clean)
    ldrb w12, [x10, x11]
    and x13, x20, #7
    lsr w12, w12, w13
    tbnz w12, #0, 2f
    mov x0, x19
    mov x1, x20
    mov x2, x21
    bl journal_append
    cbnz x0, 90f
    ldr x10, [x19, #PG_JBITS]
    lsr x11, x20, #3
    ldrb w12, [x10, x11]
    and x13, x20, #7
    mov w14, #1
    lsl w14, w14, w13
    orr w12, w12, w14
    strb w12, [x10, x11]
    orr x23, x23, #PCEF_JOURNALED
2:  orr x23, x23, #PCEF_DIRTY
    str x23, [x22, #PCE_FLAGS]
    mov x0, x19                     // pinned: off the LRU list, on the dirty list
    mov x1, x22
    bl _pager_lru_unlink
    ldr x9, [x19, #PG_DIRTY]
    str x9, [x22, #PCE_DNEXT]
    str x22, [x19, #PG_DIRTY]
    ldr x9, [x19, #PG_NDIRTY]
    add x9, x9, #1
    str x9, [x19, #PG_NDIRTY]
5:  ldr x9, [x19, #PG_NSAVE]        // the newest savepoint keeps a copy
    cbz x9, 8f
    sub x9, x9, #1
    mov x10, #SP_SIZE
    ldr x24, [x19, #PG_SAVES]
    madd x24, x9, x10, x24
    ldr x9, [x24, #SP_ID]
    ldr x10, [x22, #PCE_SPID]
    cmp x9, x10
    b.eq 8f
    ldr x10, [x24, #SP_NPAGES]
    cmp x20, x10
    b.hi 8f
    ldr x0, [x19, #PG_PSIZE]
    bl _heap_alloc
    cbz x0, 93f
    mov x25, x0
    mov x1, x21
    ldr x2, [x19, #PG_PSIZE]
    bl _sq_copy
    mov x0, x19
    mov x1, x24
    mov x2, x20
    mov x3, x25
    bl sp_add
    cbnz x0, 94f
    ldr x9, [x24, #SP_ID]
    str x9, [x22, #PCE_SPID]
8:  mov x0, x21
    mov x1, #SQ_OK
    LEAVE
94: mov x9, x0
    mov x0, x25
    mov x25, x9
    bl _heap_free
    mov x0, x25
    b 90f
93: mov x0, #SQ_NOMEM
90: mov x1, x0
    mov x0, #0
    LEAVE
91: mov x0, #0
    LEAVE
92: mov x0, #0
    mov x1, #SQ_MISUSE
    LEAVE

// err put_hdr32(pager, off, value) — page 1 header field (journaled)
put_hdr32:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x1, #1
    bl _pager_write
    cbnz x1, 9f
    PUT32 w21, x0, x20
    mov x0, #SQ_OK
    LEAVE
9:  mov x0, x1
    LEAVE

// (pgno, page, err) _pager_alloc_page(pager)
FN _pager_alloc_page
    ENTER
    mov x19, x0
    ldr x9, [x19, #PG_TXN]
    cbz x9, 92f
    ldr x9, [x19, #PG_FREECOUNT]
    cbz x9, 20f
    ldr x20, [x19, #PG_FREETRUNK]
    cbz x20, 20f
    cmp x20, #2
    b.lo 93f
    ldr x9, [x19, #PG_NPAGES]
    cmp x20, x9
    b.hi 93f
    mov x0, x19
    mov x1, x20
    bl _pager_write
    cbnz x1, 91f
    mov x21, x0                     // trunk page
    BE32 w22, x21, #4               // leaves on it
    ldr x9, [x19, #PG_USABLE]
    lsr x9, x9, #2
    sub x9, x9, #2
    cmp x22, x9
    b.hi 93f
    cbz x22, 10f
    sub x9, x22, #1                 // take the last leaf
    add x10, x21, #8
    ldr w23, [x10, x9, lsl #2]
    rev w23, w23
    cmp x23, #2
    b.lo 93f
    ldr x10, [x19, #PG_NPAGES]
    cmp x23, x10
    b.hi 93f
    PUT32 w9, x21, #4
    mov x0, x19
    mov x1, x23
    bl _pager_write
    cbnz x1, 91f
    mov x24, x0
    b 12f
10: BE32 w9, x21, #0                // no leaves: the trunk itself
    str x9, [x19, #PG_FREETRUNK]
    mov x23, x20
    mov x24, x21
12: ldr x9, [x19, #PG_FREECOUNT]
    sub x9, x9, #1
    str x9, [x19, #PG_FREECOUNT]
    mov x0, x19
    mov x1, #1
    bl _pager_write
    cbnz x1, 91f
    ldr x9, [x19, #PG_FREETRUNK]
    PUT32 w9, x0, #32
    ldr x9, [x19, #PG_FREECOUNT]
    PUT32 w9, x0, #36
    b 30f
20: ldr x23, [x19, #PG_NPAGES]      // grow the file
    add x23, x23, #1
    ldr x0, [x19, #PG_PSIZE]
    bl lockpage
    cmp x23, x0
    b.ne 21f
    add x23, x23, #1
21: lsr x9, x23, #31
    cbnz x9, 94f
    str x23, [x19, #PG_NPAGES]
    mov x0, x19
    mov x1, x23
    bl _pager_write
    cbnz x1, 91f
    mov x24, x0
30: mov x0, x24
    ldr x1, [x19, #PG_PSIZE]
    bl jzero
    mov x0, x23
    mov x1, x24
    mov x2, #SQ_OK
    LEAVE
91: mov x2, x1
    b 99f
92: mov x2, #SQ_MISUSE
    b 99f
93: mov x2, #SQ_CORRUPT
    b 99f
94: mov x2, #SQ_FULL
99: mov x0, #0
    mov x1, #0
    LEAVE

// err _pager_free_page(pager, pgno)
FN _pager_free_page
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x9, [x19, #PG_TXN]
    cbz x9, 92f
    cmp x20, #2
    b.lo 93f
    ldr x9, [x19, #PG_NPAGES]
    cmp x20, x9
    b.hi 93f
    ldr x21, [x19, #PG_FREETRUNK]
    cbz x21, 10f
    mov x0, x19
    mov x1, x21
    bl _pager_write
    cbnz x1, 91f
    mov x22, x0
    BE32 w23, x22, #4
    ldr x9, [x19, #PG_USABLE]
    lsr x9, x9, #2
    sub x9, x9, #8
    cmp x23, x9
    b.hs 10f
    add x9, x22, #8                 // a leaf of the first trunk
    add x9, x9, x23, lsl #2
    PUT32 w20, x9, #0
    add x23, x23, #1
    PUT32 w23, x22, #4
    b 20f
10: mov x0, x19                     // a new trunk in front
    mov x1, x20
    bl _pager_write
    cbnz x1, 91f
    PUT32 w21, x0, #0
    str wzr, [x0, #4]
    str x20, [x19, #PG_FREETRUNK]
20: ldr x9, [x19, #PG_FREECOUNT]
    add x9, x9, #1
    str x9, [x19, #PG_FREECOUNT]
    mov x0, x19
    mov x1, #1
    bl _pager_write
    cbnz x1, 91f
    ldr x9, [x19, #PG_FREETRUNK]
    PUT32 w9, x0, #32
    ldr x9, [x19, #PG_FREECOUNT]
    PUT32 w9, x0, #36
    mov x0, #SQ_OK
    LEAVE
91: mov x0, x1
    LEAVE
92: mov x0, #SQ_MISUSE
    LEAVE
93: mov x0, #SQ_CORRUPT
    LEAVE

// void drop_dirty_above(pager, npages) — dirty pages past npages leave the
// cache (a savepoint rollback / rollback shrinks the database again);
// npages 0 drops every dirty page
drop_dirty_above:
    ENTER
    mov x19, x0
    mov x20, x1
    add x21, x19, #PG_DIRTY         // address of the link
1:  ldr x22, [x21]
    cbz x22, 9f
    ldr x9, [x22, #PCE_PGNO]
    cmp x9, x20
    b.hi 2f
    add x21, x22, #PCE_DNEXT
    b 1b
2:  ldr x9, [x22, #PCE_DNEXT]
    str x9, [x21]
    ldr x9, [x19, #PG_NDIRTY]
    sub x9, x9, #1
    str x9, [x19, #PG_NDIRTY]
    mov x0, x19
    mov x1, x22
    bl _pager_hash_remove
    ldr x0, [x22, #PCE_DATA]
    bl _heap_free
    mov x0, x22
    bl _heap_free
    ldr x9, [x19, #PG_NCACHED]
    sub x9, x9, #1
    str x9, [x19, #PG_NCACHED]
    b 1b
9:  LEAVE

// void txn_cleanup(pager) — end of a transaction: savepoints and the
// journal buffer freed, the journal closed and deleted, no lock held
txn_cleanup:
    ENTER
    mov x19, x0
    ldr x20, [x19, #PG_SAVES]
    ldr x21, [x19, #PG_SPCAP]
1:  cbz x21, 2f
    mov x0, x20
    bl sp_free_copies
    ldr x0, [x20, #SP_RECS]
    bl _heap_free
    add x20, x20, #SP_SIZE
    sub x21, x21, #1
    b 1b
2:  ldr x0, [x19, #PG_SAVES]
    bl _heap_free
    str xzr, [x19, #PG_SAVES]
    str xzr, [x19, #PG_SPCAP]
    str xzr, [x19, #PG_NSAVE]
    ldr x0, [x19, #PG_JBUF]
    bl _heap_free
    str xzr, [x19, #PG_JBUF]
    ldr x0, [x19, #PG_JBITS]
    bl _heap_free
    str xzr, [x19, #PG_JBITS]
    str xzr, [x19, #PG_SPILLED]
    ldr x0, [x19, #PG_JFD]
    tbnz x0, #63, 3f
    bl _close
    mov x9, #-1
    str x9, [x19, #PG_JFD]
    ldr x0, [x19, #PG_JPATH]
    bl _sys_unlink
3:  str xzr, [x19, #PG_TXN]
    str xzr, [x19, #PG_FAULT]
    mov x0, x19
    bl _pager_end_read
    LEAVE

// bool _pager_spill(pager) — the cache is full of dirty pages (_pager_get):
// SQLite's cache spill. Dirty pages the current b-tree operation has not
// used (PCE_EPOCH != PG_EPOCH; page 1 stays) are written to the database
// file and become clean cache pages, evicted first. Before that: EXCLUSIVE
// (readers left: no spill, the cache grows), the journal synced, nRec
// (every record so far) written at offset 8 and synced again — a crash
// from here on leaves a hot journal that restores the original pages, a
// rollback plays it back (_pager_rollback, EXCLUSIVE path), commit
// truncates to the final size. A page journaled once is not journaled
// again (PG_JBITS). 1 when pages were moved to the LRU list.
FN _pager_spill
    ENTER
    mov x19, x0
    mov x23, #0
    ldr x9, [x19, #PG_TXN]
    cbz x9, 80f
    ldr x20, [x19, #PG_EPOCH]
    ldr x22, [x19, #PG_DIRTY]       // any candidate?
    mov x21, #0
1:  cbz x22, 2f
    ldr x9, [x22, #PCE_PGNO]
    ldr x10, [x22, #PCE_EPOCH]
    ldr x22, [x22, #PCE_DNEXT]
    cmp x9, #1
    b.eq 1b
    cmp x10, x20
    cinc x21, x21, ne
    b 1b
2:  cbz x21, 80f
    ldr x9, [x19, #PG_JFD]
    tbz x9, #63, 3f
    mov x0, x19
    bl open_journal
    cbnz x0, 80f
3:  ldr x9, [x19, #PG_LOCK]
    cmp x9, #LOCK_EXCLUSIVE
    b.eq 4f
    mov x0, x19
    bl lock_exclusive
    cbz x0, 4f
    mov x0, x19                     // readers: no spill, back to RESERVED
    mov x1, #LOCK_RESERVED          // (the cache grows instead)
    bl _os_unlock
    b 80f
4:  ldr x0, [x19, #PG_JFD]
    bl _sys_fsync
    tbnz x0, #63, 80f
    sub sp, sp, #16
    ldr x9, [x19, #PG_JNREC]
    PUT32 w9, sp, #0
    ldr x0, [x19, #PG_JFD]
    mov x1, sp
    mov x2, #4
    mov x3, #8
    bl pwrite_full
    add sp, sp, #16
    cbnz x0, 80f
    ldr x0, [x19, #PG_JFD]
    bl _sys_fsync
    tbnz x0, #63, 80f
    mov x9, #1
    str x9, [x19, #PG_SPILLED]
    add x21, x19, #PG_DIRTY         // address of the link
5:  ldr x22, [x21]
    cbz x22, 7f
    ldr x9, [x22, #PCE_PGNO]
    cmp x9, #1
    b.eq 6f
    ldr x10, [x22, #PCE_EPOCH]
    cmp x10, x20
    b.eq 6f
    ldr x0, [x19, #PG_FD]
    ldr x1, [x22, #PCE_DATA]
    ldr x2, [x19, #PG_PSIZE]
    sub x3, x9, #1
    mul x3, x3, x2
    bl pwrite_full
    cbnz x0, 7f
    ldr x9, [x22, #PCE_DNEXT]       // off the dirty list: clean, evicted first
    str x9, [x21]
    str xzr, [x22, #PCE_DNEXT]
    str xzr, [x22, #PCE_FLAGS]
    ldr x9, [x19, #PG_NDIRTY]
    sub x9, x9, #1
    str x9, [x19, #PG_NDIRTY]
    mov x0, x19
    mov x1, x22
    bl _pager_lru_push_tail
    add x23, x23, #1
    b 5b
6:  add x21, x22, #PCE_DNEXT
    b 5b
7:  ldr x9, [x19, #PG_NSPILL]
    add x9, x9, x23
    str x9, [x19, #PG_NSPILL]
    mov x0, x19
    mov x1, #FAULT_AFTER_SPILL
    bl jfault
80: cmp x23, #0
    cset x0, ne
    LEAVE

// err _pager_commit(pager)
FN _pager_commit
    ENTER
    mov x19, x0
    ldr x9, [x19, #PG_TXN]
    cbz x9, 80f
    ldr x9, [x19, #PG_NDIRTY]
    ldr x10, [x19, #PG_SPILLED]
    orr x9, x9, x10
    cbz x9, 60f
    mov x0, x19                     // change counter, version, page count
    mov x1, #1
    bl _pager_write
    cbnz x1, 91f
    mov x20, x0
    BE32 w9, x20, #24
    add w9, w9, #1
    str x9, [x19, #PG_CHANGE]
    PUT32 w9, x20, #24
    PUT32 w9, x20, #92
    movz w9, #(SQLITE_VERSION_NUMBER & 0xffff)
    movk w9, #(SQLITE_VERSION_NUMBER >> 16), lsl #16
    PUT32 w9, x20, #96
    ldr x9, [x19, #PG_NPAGES]
    PUT32 w9, x20, #28
    mov x21, #0                     // busy retries (pager_wait_on_lock):
12: mov x0, x19                     // PENDING keeps new readers out
    bl lock_exclusive
    cbz x0, 13f
    cmp x0, #SQ_BUSY
    b.ne 90f
    mov x0, x19
    mov x1, x21
    add x21, x21, #1
    bl _sq_busy
    cbnz x0, 12b
    mov x0, #SQ_BUSY
    b 90f
13:
    mov x0, x19
    mov x1, #FAULT_JOURNAL_WRITE
    bl jfault
    ldr x0, [x19, #PG_JFD]          // sync the records, then nRec, sync again
    bl _sys_fsync
    cmp x0, #0
    b.lt 92f
    sub sp, sp, #16
    ldr x9, [x19, #PG_JNREC]
    PUT32 w9, sp, #0
    ldr x0, [x19, #PG_JFD]
    mov x1, sp
    mov x2, #4
    mov x3, #8
    bl pwrite_full
    add sp, sp, #16
    cbnz x0, 90f
    ldr x0, [x19, #PG_JFD]
    bl _sys_fsync
    cmp x0, #0
    b.lt 92f
    mov x0, x19
    mov x1, #FAULT_JOURNAL_SYNC
    bl jfault
    ldr x21, [x19, #PG_NDIRTY]      // the pages
    add x21, x21, #1
    lsr x21, x21, #1                // fault point: after this many
    ldr x22, [x19, #PG_DIRTY]
1:  cbz x22, 2f
    ldr x0, [x19, #PG_FD]
    ldr x1, [x22, #PCE_DATA]
    ldr x2, [x19, #PG_PSIZE]
    ldr x3, [x22, #PCE_PGNO]
    sub x3, x3, #1
    mul x3, x3, x2
    bl pwrite_full
    cbnz x0, 90f
    sub x21, x21, #1
    cbnz x21, 11f
    mov x0, x19
    mov x1, #FAULT_MID_DB_WRITE
    bl jfault
11: ldr x22, [x22, #PCE_DNEXT]
    b 1b
2:  ldr x9, [x19, #PG_SPILLED]      // spilled pages past the final size
    cbz x9, 21f                     // (a savepoint rolled them back)
    ldr x0, [x19, #PG_FD]
    ldr x1, [x19, #PG_NPAGES]
    ldr x2, [x19, #PG_PSIZE]
    mul x1, x1, x2
    bl _sys_ftruncate
    cmp x0, #0
    b.lt 92f
21: ldr x0, [x19, #PG_FD]
    bl _sys_fsync
    cmp x0, #0
    b.lt 92f
    mov x0, x19
    mov x1, #FAULT_BEFORE_JDELETE
    bl jfault
    ldr x0, [x19, #PG_JFD]          // the commit point: the journal goes
    bl _close
    mov x9, #-1
    str x9, [x19, #PG_JFD]
    ldr x0, [x19, #PG_JPATH]
    bl _sys_unlink
    mov x0, x19
    mov x1, #FAULT_AFTER_COMMIT
    bl jfault
    add x0, x19, #PG_HDR            // the cached header is the file's now
    mov x1, x20
    mov x2, #100
    bl _sq_copy
    mov x9, #1
    str x9, [x19, #PG_HDRVALID]
60: // dirty pages become clean cache pages (LRU), the cache trimmed
    ldr x22, [x19, #PG_DIRTY]
3:  cbz x22, 4f
    ldr x23, [x22, #PCE_DNEXT]
    str xzr, [x22, #PCE_FLAGS]
    str xzr, [x22, #PCE_SPID]
    str xzr, [x22, #PCE_DNEXT]
    mov x0, x19
    mov x1, x22
    bl _pager_lru_push_head
    mov x22, x23
    b 3b
4:  str xzr, [x19, #PG_DIRTY]
    str xzr, [x19, #PG_NDIRTY]
5:  ldr x9, [x19, #PG_NCACHED]
    ldr x10, [x19, #PG_MAXCACHE]
    cmp x9, x10
    b.ls 6f
    ldr x22, [x19, #PG_LRU_TAIL]
    cbz x22, 6f
    mov x0, x19
    mov x1, x22
    bl _pager_lru_unlink
    mov x0, x19
    mov x1, x22
    bl _pager_hash_remove
    ldr x0, [x22, #PCE_DATA]
    bl _heap_free
    mov x0, x22
    bl _heap_free
    ldr x9, [x19, #PG_NCACHED]
    sub x9, x9, #1
    str x9, [x19, #PG_NCACHED]
    b 5b
6:  ldr x0, [x19, #PG_SCHEMA_OLD]
    str xzr, [x19, #PG_SCHEMA_OLD]
    cbz x0, 7f
    bl _schema_free
7:  mov x0, x19
    bl txn_cleanup
80: mov x0, #SQ_OK
    LEAVE
92: mov x0, #SQ_IOERR
90: LEAVE                           // the transaction stays open
91: mov x0, x1
    LEAVE

// err _pager_rollback(pager)
FN _pager_rollback
    ENTER
    mov x19, x0
    ldr x9, [x19, #PG_TXN]
    cbz x9, 80f
    ldr x20, [x19, #PG_COOKIE]
    ldr x9, [x19, #PG_LOCK]         // a commit that failed half way: the
    cmp x9, #LOCK_EXCLUSIVE         // file was touched, play the journal back
    b.ne 1f
    ldr x0, [x19, #PG_JFD]
    tbnz x0, #63, 1f
    bl _fstat_size
    mov x2, x0
    mov x0, x19
    ldr x1, [x19, #PG_JFD]
    bl pager_playback
    mov x0, x19
    mov x1, #0
    bl drop_dirty_above
    mov x0, x19
    bl _pager_drop
    str xzr, [x19, #PG_HDRVALID]
    b 2f
1:  mov x0, x19
    mov x1, #0
    bl drop_dirty_above
2:  ldr x9, [x19, #PG_ORIGNP]
    str x9, [x19, #PG_NPAGES]
    mov x1, #0
    cbz x9, 4f                      // was empty: no header
    add x1, x19, #PG_HDR
    ldr x9, [x19, #PG_HDRVALID]
    cbnz x9, 4f
    mov x0, x19                     // the file's own page 1
    mov x1, #1
    bl _pager_get
    cbz x1, 3f
    mov x0, #0
3:  mov x1, x0
4:  mov x0, x19
    bl fields_from
    ldr x9, [x19, #PG_COOKIE]
    cmp x9, x20
    b.eq 5f
    mov x0, x19
    bl detach_schema
5:  mov x0, x19
    bl txn_cleanup
80: mov x0, #SQ_OK
    LEAVE

// ---------------------------------------------------------------------------
//  savepoints
// ---------------------------------------------------------------------------

// (level, err) _pager_savepoint_open(pager)
FN _pager_savepoint_open
    ENTER
    mov x19, x0
    ldr x9, [x19, #PG_TXN]
    cbz x9, 92f
    ldr x20, [x19, #PG_NSAVE]
    ldr x9, [x19, #PG_SPCAP]
    cmp x20, x9
    b.lo 2f
    lsl x21, x9, #1                 // grow the array (8 at first)
    cmp x21, #8
    mov x9, #8
    csel x21, x9, x21, lo
    mov x9, #SP_SIZE
    mul x0, x21, x9
    bl _heap_alloc
    cbz x0, 91f
    mov x22, x0
    ldr x1, [x19, #PG_SAVES]
    ldr x2, [x19, #PG_SPCAP]
    mov x9, #SP_SIZE
    mul x2, x2, x9
    bl _sq_copy
    ldr x0, [x19, #PG_SAVES]
    bl _heap_free
    str x22, [x19, #PG_SAVES]
    str x21, [x19, #PG_SPCAP]
2:  ldr x9, [x19, #PG_SAVES]
    mov x10, #SP_SIZE
    madd x9, x20, x10, x9
    ldr x10, [x19, #PG_SPSEQ]
    add x10, x10, #1
    str x10, [x19, #PG_SPSEQ]
    str x10, [x9, #SP_ID]
    ldr x10, [x19, #PG_NPAGES]
    str x10, [x9, #SP_NPAGES]
    str xzr, [x9, #SP_NREC]
    add x9, x20, #1
    str x9, [x19, #PG_NSAVE]
    mov x0, x20
    mov x1, #SQ_OK
    LEAVE
91: mov x0, #0
    mov x1, #SQ_NOMEM
    LEAVE
92: mov x0, #0
    mov x1, #SQ_MISUSE
    LEAVE

// err sp_merge(pager, src, dst) — src's records move into dst (pages dst
// does not hold yet and that existed when dst was opened)
sp_merge:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, #0                     // record index
1:  ldr x9, [x20, #SP_NREC]
    cmp x22, x9
    b.hs 8f
    ldr x9, [x20, #SP_RECS]
    add x9, x9, x22, lsl #4
    ldp x23, x24, [x9]              // pgno, copy
    add x22, x22, #1
    ldr x9, [x21, #SP_NPAGES]
    cmp x23, x9
    b.hi 5f
    ldr x9, [x21, #SP_RECS]         // does dst hold it?
    ldr x10, [x21, #SP_NREC]
2:  cbz x10, 3f
    ldr x11, [x9], #16
    cmp x11, x23
    b.eq 5f
    sub x10, x10, #1
    b 2b
3:  mov x0, x19
    mov x1, x21
    mov x2, x23
    mov x3, x24
    bl sp_add
    cbnz x0, 9f
    mov x0, x19
    mov x1, x23
    bl _pager_lookup
    cbz x0, 1b
    ldr x9, [x21, #SP_ID]
    str x9, [x0, #PCE_SPID]
    b 1b
5:  mov x0, x24                     // not needed: free the copy
    bl _heap_free
    mov x0, x19
    mov x1, x23
    bl _pager_lookup
    cbz x0, 1b
    ldr x9, [x0, #PCE_SPID]         // pages dst holds: dst is the newest now
    ldr x10, [x20, #SP_ID]
    cmp x9, x10
    b.ne 1b
    ldr x9, [x21, #SP_ID]
    str x9, [x0, #PCE_SPID]
    b 1b
8:  str xzr, [x20, #SP_NREC]
    mov x0, #SQ_OK
9:  LEAVE

// err _pager_savepoint_release(pager, level)
FN _pager_savepoint_release
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x9, [x19, #PG_TXN]
    cbz x9, 92f
    ldr x9, [x19, #PG_NSAVE]
    cmp x20, x9
    b.hs 92f
1:  ldr x21, [x19, #PG_NSAVE]
    cmp x21, x20
    b.ls 8f
    sub x21, x21, #1                // the newest
    ldr x9, [x19, #PG_SAVES]
    mov x10, #SP_SIZE
    madd x22, x21, x10, x9
    cbz x21, 2f
    sub x23, x22, #SP_SIZE          // an older one remains: merge into it
    mov x0, x19
    mov x1, x22
    mov x2, x23
    bl sp_merge
    cbnz x0, 9f
    b 3f
2:  mov x0, x22
    bl sp_free_copies
3:  str x21, [x19, #PG_NSAVE]
    b 1b
8:  mov x0, #SQ_OK
9:  LEAVE
92: mov x0, #SQ_MISUSE
    LEAVE

// err _pager_savepoint_rollback(pager, level)
FN _pager_savepoint_rollback
    ENTER
    mov x19, x0
    mov x20, x1
    ldr x9, [x19, #PG_TXN]
    cbz x9, 92f
    ldr x9, [x19, #PG_NSAVE]
    cmp x20, x9
    b.hs 92f
    ldr x26, [x19, #PG_COOKIE]
    sub x21, x9, #1                 // newest first: older copies win
1:  cmp x21, x20
    b.lt 5f
    ldr x9, [x19, #PG_SAVES]
    mov x10, #SP_SIZE
    madd x22, x21, x10, x9
    ldr x23, [x22, #SP_RECS]        // last record first: a page can be
    ldr x24, [x22, #SP_NREC]        // recorded twice (after an inner
    add x23, x23, x24, lsl #4       // rollback), the first copy must win
2:  cbz x24, 4f
    sub x23, x23, #16
    ldr x1, [x23]                   // the page dirty again (a spill may have
    ldr x25, [x19, #PG_NSAVE]       // written and evicted it), no new
    str xzr, [x19, #PG_NSAVE]       // savepoint copy
    mov x0, x19
    bl _pager_write
    str x25, [x19, #PG_NSAVE]
    cbnz x1, 9f
    ldr x1, [x23, #8]
    ldr x2, [x19, #PG_PSIZE]
    bl _sq_copy
3:  sub x24, x24, #1
    b 2b
4:  mov x0, x22
    bl sp_free_copies
    sub x21, x21, #1
    b 1b
5:  add x9, x20, #1
    str x9, [x19, #PG_NSAVE]
    ldr x9, [x19, #PG_SAVES]
    mov x10, #SP_SIZE
    madd x22, x20, x10, x9
    ldr x10, [x19, #PG_SPSEQ]       // a fresh id: every page is copied again
    add x10, x10, #1
    str x10, [x19, #PG_SPSEQ]
    str x10, [x22, #SP_ID]
    ldr x21, [x22, #SP_NPAGES]
    str x21, [x19, #PG_NPAGES]
    mov x0, x19
    mov x1, x21
    cbz x21, 6f
    bl drop_dirty_above
    mov x0, x19
    mov x1, #1
    bl _pager_get
    cbnz x1, 9f
    mov x1, x0
    mov x0, x19
    bl fields_from
    b 7f
6:  bl drop_dirty_above             // npages 0: every dirty page goes
    mov x0, x19
    mov x1, #0
    bl fields_from
7:  ldr x9, [x19, #PG_COOKIE]
    cmp x9, x26
    b.eq 8f
    mov x0, x19
    bl detach_schema
8:  mov x0, #SQ_OK
    LEAVE
9:  mov x0, x1
    LEAVE
92: mov x0, #SQ_MISUSE
    LEAVE

// ---------------------------------------------------------------------------
//  header fields
// ---------------------------------------------------------------------------

// err _pager_bump_schema_cookie(pager)
FN _pager_bump_schema_cookie
    ENTER
    mov x19, x0
    ldr x9, [x19, #PG_TXN]
    cbz x9, 92f
    mov x1, #1
    bl _pager_write
    cbnz x1, 91f
    mov x20, x0
    BE32 w9, x20, #40
    add w9, w9, #1
    str x9, [x19, #PG_COOKIE]
    PUT32 w9, x20, #40
    BE32 w9, x20, #44
    cbnz w9, 1f
    mov w9, #4
    str x9, [x19, #PG_SFORMAT]
    PUT32 w9, x20, #44
1:  BE32 w9, x20, #56
    cbnz w9, 2f
    mov w9, #1
    str x9, [x19, #PG_ENCODING]
    PUT32 w9, x20, #56
2:  mov x0, x19
    bl detach_schema
    mov x0, #SQ_OK
    LEAVE
91: mov x0, x1
    LEAVE
92: mov x0, #SQ_MISUSE
    LEAVE

// err _pager_set_meta(pager, off, value) — 60 user_version, 68 application_id
FN _pager_set_meta
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    ldr x9, [x19, #PG_TXN]
    cbz x9, 92f
    cmp x20, #60
    b.eq 1f
    cmp x20, #68
    b.ne 92f
1:  mov x0, x19
    mov x1, x20
    mov x2, x21
    bl put_hdr32
    cbnz x0, 9f
    mov w9, w21
    cmp x20, #60
    b.ne 2f
    str x9, [x19, #PG_USERVER]
    b 9f
2:  str x9, [x19, #PG_APPID]
9:  LEAVE
92: mov x0, #SQ_MISUSE
    LEAVE

// err _pager_set_page_size(pager, size) — only for an empty database outside
// a transaction; anything else is ignored (as SQLite)
FN _pager_set_page_size
    ldr x9, [x0, #PG_TXN]
    cbnz x9, 9f
    ldr x9, [x0, #PG_NPAGES]
    cbnz x9, 9f
    cmp x1, #512
    b.lo 9f
    cmp x1, #0x10000
    b.hi 9f
    sub x9, x1, #1
    tst x9, x1
    b.ne 9f
    str x1, [x0, #PG_PSIZE]
    str x1, [x0, #PG_USABLE]
9:  mov x0, #SQ_OK
    ret
