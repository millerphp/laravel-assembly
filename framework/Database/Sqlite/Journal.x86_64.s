# ============================================================================
#  SQLite write transactions (x86-64 port of Journal.arm64.s) — the rollback
#  journal (DELETE mode, byte-compatible with SQLite's), RESERVED / EXCLUSIVE
#  locks, dirty pages, the free list, savepoints and hot-journal recovery.
#  Contract: framework/View/ENGINE.md, "SQLite storage — write API (D4)";
#  layouts: sqlite.inc (PG_*, PCE_*, SP_*, FAULT_*).
#
#    err          _pager_begin_write(pager)
#    (page, err)  _pager_write(pager, pgno)        journal + pin before modifying
#    (pgno, page, err) _pager_alloc_page(pager)
#    err          _pager_free_page(pager, pgno)
#    err          _pager_commit(pager)
#    err          _pager_rollback(pager)
#    (level, err) _pager_savepoint_open(pager)
#    err          _pager_savepoint_release(pager, level)
#    err          _pager_savepoint_rollback(pager, level)
#    err          _pager_bump_schema_cookie(pager)
#    err          _pager_set_meta(pager, off, value)
#    err          _pager_set_page_size(pager, size)
#    internal (Pager.<arch>.s): _pager_rw_upgrade(pager), _pager_hot_check(pager) → err
#
#  The journal (sqlite3 pager.c): a 28-byte header padded to one sector
#  (we write 512) — magic d9 d5 05 f9 20 a1 63 d7, nRec, checksum nonce,
#  original page count, sector size, page size — then records [pgno, page,
#  checksum] where checksum = nonce + page[psize-200] + page[psize-400] + …
#  nRec stays 0 until commit syncs the records, writes nRec and syncs again:
#  a crash before that leaves a journal with nothing to roll back (the
#  database file is not touched before then). The file is written only at
#  commit, under EXCLUSIVE; dirty pages stay pinned in the cache until then.
#
#  Register mapping: arm x19..x23 → rbx, r12, r13, r14, r15; the arm
#  callee-saved registers beyond those (x24..x28) live in ENTER locals, as
#  noted per function.
# ============================================================================
.include "laravel.inc"
.include "sqlite.inc"

# BE32 reg32, mem — big-endian load (zero-extended)
.macro BE32 r32, mem
    mov \r32, dword ptr \mem
    bswap \r32
.endm
# PUT32 mem, reg32 — big-endian store (clobbers r11d)
.macro PUT32 mem, r32
    mov r11d, \r32
    bswap r11d
    mov dword ptr \mem, r11d
.endm

.equ JHDR_SECTOR, 512
.equ SQLITE_VERSION_NUMBER, 3045002     # what the oracle's SQLite (3.45.2) writes at 96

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
l_faults: .quad l_f1, l_f2, l_f3, l_f4, l_f5, l_f6 # FAULT_* order

SECTION_TEXT

# ---------------------------------------------------------------------------
#  small helpers
# ---------------------------------------------------------------------------

# void jzero(ptr, len) — leaf; len a multiple of 8
jzero:
    test rsi, rsi
    jz 2f
1:  mov qword ptr [rdi], 0
    add rdi, 8
    sub rsi, 8
    ja 1b
2:  ret

# u32 jcksum(data, psize, nonce) — leaf; SQLite's pager_cksum
#   (clobbers rax, rcx, r8)
jcksum:
    mov eax, edx
    lea rcx, [rsi - 200]
1:  test rcx, rcx
    jle 2f
    movzx r8d, byte ptr [rdi + rcx]
    add eax, r8d
    sub rcx, 200
    jmp 1b
2:  ret

# u32 lockpage(psize) — leaf; the page holding PENDING_BYTE (never used)
#   (clobbers rax, rdx)
lockpage:
    mov eax, SQ_PENDING_BYTE
    xor edx, edx
    div rdi
    inc rax
    ret

# err pwrite_full(fd, buf, len, off)
#   rbx fd, r12 buf, r13 len, r14 off
pwrite_full:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
1:  test r13, r13
    jz 8f
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    mov rcx, r14
    call _sys_pwrite
    test rax, rax
    jle 9f
    add r12, rax
    add r14, rax
    sub r13, rax
    jmp 1b
8:  mov eax, SQ_OK
    LEAVE
9:  mov eax, SQ_IOERR
    LEAVE

# n pread_full(fd, buf, len, off) — bytes read (short at end of file), -1 on error
#   rbx fd, r12 buf, r13 len, r14 off, r15 done
pread_full:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    xor r15d, r15d
1:  cmp r15, r13
    jae 8f
    mov rdi, rbx
    lea rsi, [r12 + r15]
    mov rdx, r13
    sub rdx, r15
    lea rcx, [r14 + r15]
    call _sys_pread
    test rax, rax
    js 9f
    jz 8f
    add r15, rax
    jmp 1b
8:  mov rax, r15
    LEAVE
9:  mov rax, -1
    LEAVE

# void jfault(pager, point) — DB_FAULT: _exit(77) at that point
jfault:
    cmp qword ptr [rdi + PG_FAULT], rsi
    je 1f
    ret
1:  mov edi, 77
    jmp _sys_exit

# FAULT_* parse_fault() — the DB_FAULT environment variable
#   rbx value, r12 result, r13 table cursor, r14 FAULT_* candidate
parse_fault:
    ENTER
    LA rdi, l_fault_env
    call _getenv
    mov rbx, rax
    xor r12d, r12d
    test rbx, rbx
    jz 9f
    LA r13, l_faults
    mov r14d, 1
1:  mov rdi, rbx
    mov rsi, qword ptr [r13]
    add r13, 8
    call _str_cmp_eq
    test rax, rax
    jnz 8f
    inc r14
    cmp r14, FAULT_AFTER_SPILL
    jbe 1b
    jmp 9f
8:  mov r12, r14
9:  mov rax, r12
    LEAVE

# void detach_schema(pager) — the cached schema is stale: keep it alive as
# PG_SCHEMA_OLD (callers may still hold it), free the previous old one
    .globl _pager_detach_schema
_pager_detach_schema:
detach_schema:
    push rbx
    mov rbx, rdi
    mov rdi, qword ptr [rbx + PG_SCHEMA_OLD]
    test rdi, rdi
    jz 1f
    call _schema_free
1:  mov rax, qword ptr [rbx + PG_SCHEMA]
    mov qword ptr [rbx + PG_SCHEMA_OLD], rax
    mov qword ptr [rbx + PG_SCHEMA], 0
    pop rbx
    ret

# void fields_from(pager, hdr) — leaf; the live header fields from a
# 100-byte header (page count excluded); hdr 0 = an empty database
fields_from:
    test rsi, rsi
    jz 5f
    BE32 eax, [rsi+24]
    mov qword ptr [rdi + PG_CHANGE], rax
    BE32 eax, [rsi+32]
    mov qword ptr [rdi + PG_FREETRUNK], rax
    BE32 eax, [rsi+36]
    mov qword ptr [rdi + PG_FREECOUNT], rax
    BE32 eax, [rsi+40]
    mov qword ptr [rdi + PG_COOKIE], rax
    BE32 eax, [rsi+44]
    mov qword ptr [rdi + PG_SFORMAT], rax
    BE32 eax, [rsi+52]
    mov qword ptr [rdi + PG_AUTOVAC], rax
    BE32 eax, [rsi+56]
    mov qword ptr [rdi + PG_ENCODING], rax
    BE32 eax, [rsi+60]
    mov qword ptr [rdi + PG_USERVER], rax
    BE32 eax, [rsi+64]
    mov qword ptr [rdi + PG_INCRVAC], rax
    BE32 eax, [rsi+68]
    mov qword ptr [rdi + PG_APPID], rax
    ret
5:  xor eax, eax
    mov qword ptr [rdi + PG_CHANGE], rax
    mov qword ptr [rdi + PG_FREETRUNK], rax
    mov qword ptr [rdi + PG_FREECOUNT], rax
    mov qword ptr [rdi + PG_COOKIE], rax
    mov qword ptr [rdi + PG_SFORMAT], rax
    mov qword ptr [rdi + PG_AUTOVAC], rax
    mov qword ptr [rdi + PG_ENCODING], rax
    mov qword ptr [rdi + PG_USERVER], rax
    mov qword ptr [rdi + PG_INCRVAC], rax
    mov qword ptr [rdi + PG_APPID], rax
    ret

# err lock_exclusive(pager) — RESERVED → EXCLUSIVE through the inode table
# (Os): PENDING, then the SHARED range for writing. Busy: SQ_BUSY with the
# connection left at PENDING (no new readers) — retry, or _os_unlock.
lock_exclusive:
    mov esi, LOCK_EXCLUSIVE
    jmp _os_lock

# void lock_downgrade_shared(pager) — EXCLUSIVE (+ RESERVED) → SHARED
lock_downgrade_shared:
    mov esi, LOCK_SHARED
    jmp _os_unlock

# ---------------------------------------------------------------------------
#  hot journals
# ---------------------------------------------------------------------------

# void _pager_rw_upgrade(pager) — called by _pager_begin_read with no lock
# held: a read-only pager next to a journal reopens the file O_RDWR so a
# hot journal can be rolled back (closing the old descriptor drops POSIX
# locks, which is why this happens before locking)
#   rbx pager, r12 new fd
FN _pager_rw_upgrade
    ENTER
    mov rbx, rdi
    test qword ptr [rbx + PG_FLAGS], PGF_READWRITE
    jnz 9f
    cmp qword ptr [rbx + PG_RWFD], 0
    jne 9f
    mov rdi, qword ptr [rbx + PG_JPATH]
    test rdi, rdi
    jz 9f
    xor esi, esi                    # F_OK
    call _access
    test rax, rax
    js 9f
    mov rdi, qword ptr [rbx + PG_PATH]
    mov esi, O_RDWR
    xor edx, edx
    call _open3
    test rax, rax
    js 9f
    mov r12, rax
    mov rsi, qword ptr [rbx + PG_FD]    # (deferred while another connection
    mov rdi, rbx                        # of this process holds a lock)
    call _os_close_fd
    mov qword ptr [rbx + PG_FD], r12
    mov qword ptr [rbx + PG_RWFD], 1
9:  LEAVE

# err _pager_hot_check(pager) — under SHARED: a journal that exists, is not
# empty, starts with a nonzero byte and whose writer is gone (we can take
# RESERVED) is hot: take EXCLUSIVE, play it back, delete it, back to SHARED
#   rbx pager, r12 journal fd, r13 journal size, r14 err (arm x24);
#   [rsp] the first journal byte
FN _pager_hot_check
    ENTER 16
    mov rbx, rdi
    mov r14d, SQ_OK
    mov rdi, qword ptr [rbx + PG_JPATH]
    test rdi, rdi
    jz 90f
    xor esi, esi
    call _access
    test rax, rax
    js 90f
    mov rdi, qword ptr [rbx + PG_JPATH]
    mov esi, O_RDONLY
    xor edx, edx
    call _open3
    test rax, rax
    js 90f
    mov r12, rax                    # journal fd
    mov rdi, rax
    call _fstat_size
    mov r13, rax                    # journal size
    test r13, r13
    jle 80f
    mov byte ptr [rsp], 0
    mov rdi, r12
    mov rsi, rsp
    mov edx, 1
    xor ecx, ecx
    call _sys_pread
    cmp byte ptr [rsp], 0
    je 80f                          # zeroed header: not hot
    mov rdi, rbx                    # a live writer holds RESERVED (another
    call _os_reserved               # thread or process): not hot
    test rax, rax
    jnz 80f
    mov rdi, qword ptr [rbx + PG_FD]
    call _fstat_size
    test rax, rax
    jg 1f
    mov rdi, rbx                    # an empty database: just delete it
    mov esi, LOCK_RESERVED          # (under RESERVED, as SQLite)
    call _os_lock
    test rax, rax
    jnz 80f
    mov rdi, qword ptr [rbx + PG_JPATH]
    call _sys_unlink
    jmp 70f
1:  test qword ptr [rbx + PG_FLAGS], PGF_READWRITE
    jnz 2f
    cmp qword ptr [rbx + PG_RWFD], 0
    jne 2f
    mov r14d, SQ_READONLY
    jmp 70f
2:  mov rdi, rbx                    # SHARED → EXCLUSIVE (via PENDING, as
    call lock_exclusive             # pagerSharedLock): busy = other readers,
    mov r14, rax                    # the caller retries
    test rax, rax
    jnz 70f
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call pager_playback
    mov r14, rax
    test rax, rax
    jnz 3f
    mov rdi, qword ptr [rbx + PG_JPATH]
    call _sys_unlink
3:  mov rdi, rbx
    call _pager_drop
    mov qword ptr [rbx + PG_HDRVALID], 0
    mov rdi, rbx
    call lock_downgrade_shared
    jmp 80f
70: mov rdi, rbx                    # give RESERVED / PENDING back
    mov esi, LOCK_SHARED
    call _os_unlock
80: mov rdi, r12
    call _close
90: mov rax, r14
    LEAVE

# err pager_playback(pager, jfd, jsize) — SQLite's pager_playback for a hot
# journal: every header segment, records with a valid checksum and
# pgno <= the original size are written back; the file is truncated to the
# original size; the database is synced. Stops quietly at the first bad
# header / record (as SQLite).
#   rbx pager (x19), r12 jfd (x20), r13 jsize (x21), r14 journal offset
#   (x22), r15 page size (x23; 0: first header not read yet);
#   [rsp] header (28 bytes), [rsp+32] checksum nonce, [rsp+40] pgno,
#   [rsp+48] sector size (x24), [rsp+56] original page count (x25),
#   [rsp+64] nRec (x26), [rsp+72] record index (x27), [rsp+80] record
#   buffer (x28)
pager_playback:
    ENTER 96
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    xor r14d, r14d
    xor r15d, r15d
    xor eax, eax
    mov qword ptr [rsp + 48], rax
    mov qword ptr [rsp + 56], rax
    mov qword ptr [rsp + 80], rax
1:  lea rax, [r14 + 28]
    cmp rax, r13
    ja 80f
    mov rdi, r12
    mov rsi, rsp
    mov edx, 28
    mov rcx, r14
    call pread_full
    cmp rax, 28
    jne 80f
    mov rax, qword ptr [rsp]
    LA rcx, l_jmagic
    cmp rax, qword ptr [rcx]
    jne 80f
    test r15, r15
    jnz 3f
    BE32 eax, [rsp+20]              # first header: sector and page size
    mov qword ptr [rsp + 48], rax
    BE32 r15d, [rsp+24]
    test r15d, r15d
    jnz 2f
    mov r15, qword ptr [rbx + PG_PSIZE]
2:  cmp r15, 512
    jb 80f
    cmp r15, 0x10000
    ja 80f
    lea rax, [r15 - 1]
    test rax, r15
    jnz 80f
    mov rcx, qword ptr [rsp + 48]
    cmp rcx, 32
    jb 80f
    cmp rcx, 0x10000
    ja 80f
    lea rax, [rcx - 1]
    test rax, rcx
    jnz 80f
    lea rax, [r14 + rcx]
    cmp rax, r13
    ja 80f
    BE32 eax, [rsp+16]
    mov qword ptr [rsp + 56], rax
    mov rdi, qword ptr [rbx + PG_FD] # truncate to the original size
    mov rsi, rax
    imul rsi, r15
    call _sys_ftruncate
    test rax, rax
    js 90f
    lea rdi, [r15 + 8]
    call _heap_alloc
    test rax, rax
    jz 91f
    mov qword ptr [rsp + 80], rax
    jmp 4f
3:  mov rax, r14
    add rax, qword ptr [rsp + 48]
    cmp rax, r13
    ja 80f
4:  BE32 eax, [rsp+8]               # nRec
    cmp eax, -1
    jne 5f
    mov rax, r13                    # 0xffffffff: up to the end of the file
    sub rax, r14
    sub rax, qword ptr [rsp + 48]
    lea rcx, [r15 + 8]
    xor edx, edx
    div rcx
5:  mov qword ptr [rsp + 64], rax
    BE32 eax, [rsp+12]
    mov qword ptr [rsp + 32], rax   # checksum nonce
    add r14, qword ptr [rsp + 48]   # first record
    mov qword ptr [rsp + 72], 0
6:  mov rax, qword ptr [rsp + 72]
    cmp rax, qword ptr [rsp + 64]
    jae 7f
    mov rdi, r12
    mov rsi, qword ptr [rsp + 80]
    lea rdx, [r15 + 8]
    mov rcx, r14
    call pread_full
    lea rcx, [r15 + 8]
    cmp rax, rcx
    jne 80f
    mov rsi, qword ptr [rsp + 80]
    BE32 eax, [rsi]                 # pgno
    test eax, eax
    jz 80f
    mov qword ptr [rsp + 40], rax
    mov rdi, r15
    call lockpage
    cmp qword ptr [rsp + 40], rax
    je 80f
    mov rdi, qword ptr [rsp + 80]
    add rdi, 4
    mov rsi, r15
    mov rdx, qword ptr [rsp + 32]
    call jcksum
    mov rcx, qword ptr [rsp + 80]
    BE32 ecx, [rcx+r15+4]
    cmp eax, ecx
    jne 80f
    mov rax, qword ptr [rsp + 40]
    cmp rax, qword ptr [rsp + 56]
    ja 61f
    mov rdi, qword ptr [rbx + PG_FD]
    mov rsi, qword ptr [rsp + 80]
    add rsi, 4
    mov rdx, r15
    lea rcx, [rax - 1]
    imul rcx, r15
    call pwrite_full
    test rax, rax
    jnz 90f
61: lea r14, [r14 + r15 + 8]
    inc qword ptr [rsp + 72]
    jmp 6b
7:  mov rcx, qword ptr [rsp + 48]   # next header: the next sector boundary
    lea rax, [r14 + rcx - 1]
    xor edx, edx
    div rcx
    imul rax, rcx
    mov r14, rax
    jmp 1b
80: test r15, r15                   # done: sync what was written
    jz 81f
    mov rdi, qword ptr [rbx + PG_FD]
    call _sys_fsync
81: mov rdi, qword ptr [rsp + 80]
    call _heap_free
    mov eax, SQ_OK
    LEAVE
90: mov rdi, qword ptr [rsp + 80]
    call _heap_free
    mov eax, SQ_IOERR
    LEAVE
91: mov eax, SQ_NOMEM
    LEAVE

# ---------------------------------------------------------------------------
#  transactions
# ---------------------------------------------------------------------------

# err _pager_begin_write(pager)
#   rbx pager, r12 1 = we took SHARED here, r13 err / page 1,
#   r14 busy retries
FN _pager_begin_write
    ENTER
    mov rbx, rdi
    cmp qword ptr [rbx + PG_TXN], 0
    jne 80f
    test qword ptr [rbx + PG_FLAGS], PGF_READWRITE
    jz 92f
    xor r12d, r12d                  # 1 = we took SHARED here
    xor r14d, r14d                  # busy retries
    cmp qword ptr [rbx + PG_LOCK], 0
    jne 1f
0:  mov rdi, rbx
    call _pager_begin_read
    test rax, rax
    jnz 90f
    mov r12d, 1
1:  mov r13d, SQ_AUTOVAC
    cmp qword ptr [rbx + PG_AUTOVAC], 0
    jne 70f
    mov rdi, rbx                    # RESERVED (inode table + fcntl)
    mov esi, LOCK_RESERVED
    call _os_lock
    mov r13, rax
    test rax, rax
    jz 2f
    cmp rax, SQ_BUSY                # busy: as sqlite3BtreeBeginTrans,
    jne 70f                         # wait with no lock held, then again
    mov rdi, rbx                    # from SHARED (statements hold only
    call _pager_end_read            # their own SHARED: nothing read yet)
    xor r12d, r12d
    mov rdi, rbx
    mov rsi, r14
    inc r14
    call _sq_busy
    test rax, rax
    jnz 0b
    jmp 70f
2:  mov qword ptr [rbx + PG_TXN], 1
    mov rax, qword ptr [rbx + PG_NPAGES]
    mov qword ptr [rbx + PG_ORIGNP], rax
    xor eax, eax
    mov qword ptr [rbx + PG_JNREC], rax
    mov qword ptr [rbx + PG_JOFF], rax
    mov qword ptr [rbx + PG_DIRTY], rax
    mov qword ptr [rbx + PG_NDIRTY], rax
    mov qword ptr [rbx + PG_NSAVE], rax
    mov qword ptr [rbx + PG_SPILLED], rax
    call parse_fault
    mov qword ptr [rbx + PG_FAULT], rax
    cmp qword ptr [rbx + PG_NPAGES], 0
    jne 80f
    # an empty database: page 1 as SQLite's newDatabase() writes it
    mov rdi, rbx
    call _pager_cache_budget
    mov qword ptr [rbx + PG_NPAGES], 1
    mov rdi, rbx
    mov esi, 1
    call _pager_write
    test rdx, rdx
    jnz 60f
    mov r13, rax
    mov rdi, rax
    mov rsi, qword ptr [rbx + PG_PSIZE]
    call jzero
    LA rsi, l_magic16
    movdqu xmm0, xmmword ptr [rsi]
    movdqu xmmword ptr [r13], xmm0
    mov rax, qword ptr [rbx + PG_PSIZE]
    mov rcx, rax
    shr rcx, 8
    mov byte ptr [r13 + 16], cl
    mov rcx, rax
    shr rcx, 16
    mov byte ptr [r13 + 17], cl
    mov byte ptr [r13 + 18], 1
    mov byte ptr [r13 + 19], 1
    mov rcx, rax
    sub rcx, qword ptr [rbx + PG_USABLE]
    mov byte ptr [r13 + 20], cl
    mov byte ptr [r13 + 21], 64
    mov byte ptr [r13 + 22], 32
    mov byte ptr [r13 + 23], 32
    mov byte ptr [r13 + 31], 1      # page count 1
    mov byte ptr [r13 + 100], BTP_LEAF_TABLE
    mov rax, qword ptr [rbx + PG_USABLE]    # content area starts at the end
    mov byte ptr [r13 + 106], al
    shr rax, 8
    mov byte ptr [r13 + 105], al
    mov rdi, rbx
    xor esi, esi
    call fields_from
80: mov eax, SQ_OK
    LEAVE
60: mov r13, rdx
    mov rdi, rbx
    call _pager_rollback
    mov rax, r13
    LEAVE
70: test r12, r12                   # undo our SHARED lock
    jz 71f
    mov rdi, rbx
    call _pager_end_read
71: mov rax, r13
90: LEAVE
92: mov eax, SQ_READONLY
    LEAVE

SECTION_CONST
l_magic16: .ascii "SQLite format 3\0"
SECTION_TEXT

# err open_journal(pager) — create <db>-journal with its header
#   rbx pager, r12 bitmap bytes; [rsp] the header sector
open_journal:
    ENTER JHDR_SECTOR
    mov rbx, rdi
    mov rdi, qword ptr [rbx + PG_PSIZE]
    add rdi, 8
    call _heap_alloc
    test rax, rax
    jz 91f
    mov qword ptr [rbx + PG_JBUF], rax
    mov r12, qword ptr [rbx + PG_ORIGNP]    # the journaled-page bitmap (one
    shr r12, 6                      # bit per original page)
    add r12, 2
    shl r12, 3
    mov rdi, r12
    call _heap_alloc
    test rax, rax
    jz 91f
    mov qword ptr [rbx + PG_JBITS], rax
    mov rdi, rax
    mov rsi, r12
    call jzero
    mov rdi, qword ptr [rbx + PG_JPATH]
    mov esi, (O_RDWR | O_CREAT | O_TRUNC)
    mov edx, 0x1a4
    call _open3
    test rax, rax
    js 92f
    mov qword ptr [rbx + PG_JFD], rax
    mov rdi, rsp
    mov esi, JHDR_SECTOR
    call jzero
    lea rdi, [rsp + 12]             # nonce
    mov esi, 4
    call _random_bytes
    LA rax, l_jmagic
    mov rax, qword ptr [rax]
    mov qword ptr [rsp], rax
    mov rax, qword ptr [rbx + PG_ORIGNP]
    PUT32 [rsp+16], eax
    mov eax, JHDR_SECTOR
    PUT32 [rsp+20], eax
    mov rax, qword ptr [rbx + PG_PSIZE]
    PUT32 [rsp+24], eax
    BE32 eax, [rsp+12]
    mov qword ptr [rbx + PG_NONCE], rax
    mov rdi, qword ptr [rbx + PG_JFD]
    mov rsi, rsp
    mov edx, JHDR_SECTOR
    xor ecx, ecx
    call pwrite_full
    test rax, rax
    jnz 90f
    mov qword ptr [rbx + PG_JOFF], JHDR_SECTOR
    mov qword ptr [rbx + PG_JNREC], 0
    mov eax, SQ_OK
90: LEAVE
91: mov eax, SQ_NOMEM
    jmp 90b
92: mov eax, SQ_CANTOPEN
    jmp 90b

# err journal_append(pager, pgno, data) — one record
#   rbx pager, r12 pgno, r13 data, r14 record buffer, r15 page size
journal_append:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, qword ptr [rbx + PG_JBUF]
    mov r15, qword ptr [rbx + PG_PSIZE]
    PUT32 [r14], r12d
    lea rdi, [r14 + 4]
    mov rsi, r13
    mov rdx, r15
    call _sq_copy
    mov rdi, r13
    mov rsi, r15
    mov rdx, qword ptr [rbx + PG_NONCE]
    call jcksum
    PUT32 [r14+r15+4], eax
    mov rdi, qword ptr [rbx + PG_JFD]
    mov rsi, r14
    lea rdx, [r15 + 8]
    mov rcx, qword ptr [rbx + PG_JOFF]
    call pwrite_full
    test rax, rax
    jnz 9f
    lea rcx, [r15 + 8]
    add qword ptr [rbx + PG_JOFF], rcx
    inc qword ptr [rbx + PG_JNREC]
9:  LEAVE

# err sp_add(pager, sp, pgno, copy) — append a record to a savepoint
#   rbx pager, r12 sp, r13 pgno, r14 copy, r15 new capacity; [rsp] new array (x24)
sp_add:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    mov rax, qword ptr [r12 + SP_NREC]
    mov rcx, qword ptr [r12 + SP_CAP]
    cmp rax, rcx
    jb 2f
    lea r15, [rcx + rcx]            # grow: double (16 at first)
    mov eax, 16
    cmp r15, 16
    cmovb r15, rax
    mov rdi, r15
    shl rdi, 4
    call _heap_alloc
    test rax, rax
    jz 91f
    mov qword ptr [rsp], rax
    mov rdi, rax
    mov rsi, qword ptr [r12 + SP_RECS]
    mov rdx, qword ptr [r12 + SP_NREC]
    shl rdx, 4
    call _sq_copy
    mov rdi, qword ptr [r12 + SP_RECS]
    call _heap_free
    mov rax, qword ptr [rsp]
    mov qword ptr [r12 + SP_RECS], rax
    mov qword ptr [r12 + SP_CAP], r15
2:  mov rax, qword ptr [r12 + SP_NREC]
    mov rcx, rax
    shl rcx, 4
    add rcx, qword ptr [r12 + SP_RECS]
    mov qword ptr [rcx], r13
    mov qword ptr [rcx + 8], r14
    inc rax
    mov qword ptr [r12 + SP_NREC], rax
    mov eax, SQ_OK
    LEAVE
91: mov eax, SQ_NOMEM
    LEAVE

# void sp_free_copies(sp) — frees every page copy; nrec = 0
#   rbx sp, r12 record cursor, r13 records left
sp_free_copies:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, qword ptr [rbx + SP_RECS]
    mov r13, qword ptr [rbx + SP_NREC]
1:  test r13, r13
    jz 2f
    mov rdi, qword ptr [r12 + 8]
    call _heap_free
    add r12, 16
    dec r13
    jmp 1b
2:  mov qword ptr [rbx + SP_NREC], 0
    pop r13
    pop r12
    pop rbx
    ret

# (page, err) _pager_write(pager, pgno)
#   rbx pager, r12 pgno, r13 data, r14 pce, r15 flags;
#   [rsp] newest savepoint (x24), [rsp+8] page copy (x25)
FN _pager_write
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    cmp qword ptr [rbx + PG_TXN], 0
    je 92f
    call _pager_get                 # rdi, rsi still (pager, pgno)
    test rdx, rdx
    jnz 91f
    mov r13, rax                    # data
    mov r14, rcx                    # pce
    mov r15, qword ptr [r14 + PCE_FLAGS]
    test r15, PCEF_DIRTY
    jnz 5f                          # already dirty
    cmp qword ptr [rbx + PG_JFD], 0
    jge 1f
    mov rdi, rbx
    call open_journal
    test rax, rax
    jnz 90f
1:  cmp r12, qword ptr [rbx + PG_ORIGNP]
    ja 2f
    mov rax, qword ptr [rbx + PG_JBITS] # once per page and transaction (a
    bt qword ptr [rax], r12         # spilled page may come back clean)
    jc 2f
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call journal_append
    test rax, rax
    jnz 90f
    mov rax, qword ptr [rbx + PG_JBITS]
    bts qword ptr [rax], r12
    or r15, PCEF_JOURNALED
2:  or r15, PCEF_DIRTY
    mov qword ptr [r14 + PCE_FLAGS], r15
    mov rdi, rbx                    # pinned: off the LRU list, on the dirty list
    mov rsi, r14
    call _pager_lru_unlink
    mov rax, qword ptr [rbx + PG_DIRTY]
    mov qword ptr [r14 + PCE_DNEXT], rax
    mov qword ptr [rbx + PG_DIRTY], r14
    inc qword ptr [rbx + PG_NDIRTY]
5:  mov rax, qword ptr [rbx + PG_NSAVE] # the newest savepoint keeps a copy
    test rax, rax
    jz 8f
    dec rax
    imul rax, rax, SP_SIZE
    add rax, qword ptr [rbx + PG_SAVES]
    mov qword ptr [rsp], rax
    mov rcx, qword ptr [rax + SP_ID]
    cmp rcx, qword ptr [r14 + PCE_SPID]
    je 8f
    cmp r12, qword ptr [rax + SP_NPAGES]
    ja 8f
    mov rdi, qword ptr [rbx + PG_PSIZE]
    call _heap_alloc
    test rax, rax
    jz 93f
    mov qword ptr [rsp + 8], rax
    mov rdi, rax
    mov rsi, r13
    mov rdx, qword ptr [rbx + PG_PSIZE]
    call _sq_copy
    mov rdi, rbx
    mov rsi, qword ptr [rsp]
    mov rdx, r12
    mov rcx, qword ptr [rsp + 8]
    call sp_add
    test rax, rax
    jnz 94f
    mov rax, qword ptr [rsp]
    mov rax, qword ptr [rax + SP_ID]
    mov qword ptr [r14 + PCE_SPID], rax
8:  mov rax, r13
    mov edx, SQ_OK
    LEAVE
94: mov r15, rax
    mov rdi, qword ptr [rsp + 8]
    call _heap_free
    mov rax, r15
    jmp 90f
93: mov eax, SQ_NOMEM
90: mov rdx, rax
    xor eax, eax
    LEAVE
91: xor eax, eax                    # rdx = the error already
    LEAVE
92: xor eax, eax
    mov edx, SQ_MISUSE
    LEAVE

# err put_hdr32(pager, off, value) — page 1 header field (journaled)
#   rbx pager, r12 off, r13 value
put_hdr32:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov esi, 1
    call _pager_write
    test rdx, rdx
    jnz 9f
    PUT32 [rax+r12], r13d
    mov eax, SQ_OK
    LEAVE
9:  mov rax, rdx
    LEAVE

# (pgno, page, err) _pager_alloc_page(pager)
#   rbx pager, r12 trunk pgno, r13 trunk page, r14 leaves on it then the
#   new page (x22 / x24), r15 the new pgno (x23)
FN _pager_alloc_page
    ENTER
    mov rbx, rdi
    cmp qword ptr [rbx + PG_TXN], 0
    je 92f
    cmp qword ptr [rbx + PG_FREECOUNT], 0
    je 20f
    mov r12, qword ptr [rbx + PG_FREETRUNK]
    test r12, r12
    jz 20f
    cmp r12, 2
    jb 93f
    cmp r12, qword ptr [rbx + PG_NPAGES]
    ja 93f
    mov rdi, rbx
    mov rsi, r12
    call _pager_write
    test rdx, rdx
    jnz 91f
    mov r13, rax                    # trunk page
    BE32 r14d, [r13+4]              # leaves on it
    mov rax, qword ptr [rbx + PG_USABLE]
    shr rax, 2
    sub rax, 2
    cmp r14, rax
    ja 93f
    test r14, r14
    jz 10f
    lea rax, [r14 - 1]              # take the last leaf
    BE32 r15d, [r13+rax*4+8]
    cmp r15, 2
    jb 93f
    cmp r15, qword ptr [rbx + PG_NPAGES]
    ja 93f
    PUT32 [r13+4], eax
    mov rdi, rbx
    mov rsi, r15
    call _pager_write
    test rdx, rdx
    jnz 91f
    mov r14, rax
    jmp 12f
10: BE32 eax, [r13]                 # no leaves: the trunk itself
    mov qword ptr [rbx + PG_FREETRUNK], rax
    mov r15, r12
    mov r14, r13
12: dec qword ptr [rbx + PG_FREECOUNT]
    mov rdi, rbx
    mov esi, 1
    call _pager_write
    test rdx, rdx
    jnz 91f
    mov rcx, qword ptr [rbx + PG_FREETRUNK]
    PUT32 [rax+32], ecx
    mov rcx, qword ptr [rbx + PG_FREECOUNT]
    PUT32 [rax+36], ecx
    jmp 30f
20: mov r15, qword ptr [rbx + PG_NPAGES]    # grow the file
    inc r15
    mov rdi, qword ptr [rbx + PG_PSIZE]
    call lockpage
    cmp r15, rax
    jne 21f
    inc r15
21: mov rax, r15
    shr rax, 31
    jnz 94f
    mov qword ptr [rbx + PG_NPAGES], r15
    mov rdi, rbx
    mov rsi, r15
    call _pager_write
    test rdx, rdx
    jnz 91f
    mov r14, rax
30: mov rdi, r14
    mov rsi, qword ptr [rbx + PG_PSIZE]
    call jzero
    mov rax, r15
    mov rdx, r14
    mov ecx, SQ_OK
    LEAVE
91: mov rcx, rdx
    jmp 99f
92: mov ecx, SQ_MISUSE
    jmp 99f
93: mov ecx, SQ_CORRUPT
    jmp 99f
94: mov ecx, SQ_FULL
99: xor eax, eax
    xor edx, edx
    LEAVE

# err _pager_free_page(pager, pgno)
#   rbx pager, r12 pgno, r13 first trunk, r14 its page, r15 leaves on it
FN _pager_free_page
    ENTER
    mov rbx, rdi
    mov r12, rsi
    cmp qword ptr [rbx + PG_TXN], 0
    je 92f
    cmp r12, 2
    jb 93f
    cmp r12, qword ptr [rbx + PG_NPAGES]
    ja 93f
    mov r13, qword ptr [rbx + PG_FREETRUNK]
    test r13, r13
    jz 10f
    mov rdi, rbx
    mov rsi, r13
    call _pager_write
    test rdx, rdx
    jnz 91f
    mov r14, rax
    BE32 r15d, [r14+4]
    mov rax, qword ptr [rbx + PG_USABLE]
    shr rax, 2
    sub rax, 8
    cmp r15, rax
    jae 10f
    PUT32 [r14+r15*4+8], r12d       # a leaf of the first trunk
    inc r15
    PUT32 [r14+4], r15d
    jmp 20f
10: mov rdi, rbx                    # a new trunk in front
    mov rsi, r12
    call _pager_write
    test rdx, rdx
    jnz 91f
    PUT32 [rax], r13d
    mov dword ptr [rax + 4], 0
    mov qword ptr [rbx + PG_FREETRUNK], r12
20: inc qword ptr [rbx + PG_FREECOUNT]
    mov rdi, rbx
    mov esi, 1
    call _pager_write
    test rdx, rdx
    jnz 91f
    mov rcx, qword ptr [rbx + PG_FREETRUNK]
    PUT32 [rax+32], ecx
    mov rcx, qword ptr [rbx + PG_FREECOUNT]
    PUT32 [rax+36], ecx
    mov eax, SQ_OK
    LEAVE
91: mov rax, rdx
    LEAVE
92: mov eax, SQ_MISUSE
    LEAVE
93: mov eax, SQ_CORRUPT
    LEAVE

# void drop_dirty_above(pager, npages) — dirty pages past npages leave the
# cache (a savepoint rollback / rollback shrinks the database again);
# npages 0 drops every dirty page
#   rbx pager, r12 npages, r13 address of the link, r14 pce
drop_dirty_above:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    lea r13, [rbx + PG_DIRTY]
1:  mov r14, qword ptr [r13]
    test r14, r14
    jz 9f
    cmp qword ptr [r14 + PCE_PGNO], r12
    ja 2f
    lea r13, [r14 + PCE_DNEXT]
    jmp 1b
2:  mov rax, qword ptr [r14 + PCE_DNEXT]
    mov qword ptr [r13], rax
    dec qword ptr [rbx + PG_NDIRTY]
    mov rdi, rbx
    mov rsi, r14
    call _pager_hash_remove
    mov rdi, qword ptr [r14 + PCE_DATA]
    call _heap_free
    mov rdi, r14
    call _heap_free
    dec qword ptr [rbx + PG_NCACHED]
    jmp 1b
9:  LEAVE

# void txn_cleanup(pager) — end of a transaction: savepoints and the
# journal buffer freed, the journal closed and deleted, no lock held
#   rbx pager, r12 savepoint cursor, r13 savepoints left
txn_cleanup:
    ENTER
    mov rbx, rdi
    mov r12, qword ptr [rbx + PG_SAVES]
    mov r13, qword ptr [rbx + PG_SPCAP]
1:  test r13, r13
    jz 2f
    mov rdi, r12
    call sp_free_copies
    mov rdi, qword ptr [r12 + SP_RECS]
    call _heap_free
    add r12, SP_SIZE
    dec r13
    jmp 1b
2:  mov rdi, qword ptr [rbx + PG_SAVES]
    call _heap_free
    xor eax, eax
    mov qword ptr [rbx + PG_SAVES], rax
    mov qword ptr [rbx + PG_SPCAP], rax
    mov qword ptr [rbx + PG_NSAVE], rax
    mov rdi, qword ptr [rbx + PG_JBUF]
    call _heap_free
    mov qword ptr [rbx + PG_JBUF], 0
    mov rdi, qword ptr [rbx + PG_JBITS]
    call _heap_free
    xor eax, eax
    mov qword ptr [rbx + PG_JBITS], rax
    mov qword ptr [rbx + PG_SPILLED], rax
    mov rdi, qword ptr [rbx + PG_JFD]
    test rdi, rdi
    js 3f
    call _close
    mov qword ptr [rbx + PG_JFD], -1
    mov rdi, qword ptr [rbx + PG_JPATH]
    call _sys_unlink
3:  mov qword ptr [rbx + PG_TXN], 0
    mov qword ptr [rbx + PG_FAULT], 0
    mov rdi, rbx
    call _pager_end_read
    LEAVE

# bool _pager_spill(pager) — the cache is full of dirty pages (_pager_get):
# SQLite's cache spill. Dirty pages the current b-tree operation has not
# used (PCE_EPOCH != PG_EPOCH; page 1 stays) are written to the database
# file and become clean cache pages, evicted first. Before that: EXCLUSIVE
# (readers left: no spill, the cache grows), the journal synced, nRec
# (every record so far) written at offset 8 and synced again — a crash
# from here on leaves a hot journal that restores the original pages, a
# rollback plays it back (_pager_rollback, EXCLUSIVE path), commit
# truncates to the final size. A page journaled once is not journaled
# again (PG_JBITS). 1 when pages were moved to the LRU list.
#   rbx pager, r12 epoch, r13 candidates / address of the link, r14 pce,
#   r15 pages spilled; [rsp] nRec (big-endian)
FN _pager_spill
    ENTER 16
    mov rbx, rdi
    xor r15d, r15d
    cmp qword ptr [rbx + PG_TXN], 0
    je 80f
    mov r12, qword ptr [rbx + PG_EPOCH]
    mov r14, qword ptr [rbx + PG_DIRTY] # any candidate?
    xor r13d, r13d
1:  test r14, r14
    jz 2f
    mov rax, qword ptr [r14 + PCE_PGNO]
    mov rcx, qword ptr [r14 + PCE_EPOCH]
    mov r14, qword ptr [r14 + PCE_DNEXT]
    cmp rax, 1
    je 1b
    cmp rcx, r12
    je 1b
    inc r13
    jmp 1b
2:  test r13, r13
    jz 80f
    cmp qword ptr [rbx + PG_JFD], 0
    jge 3f
    mov rdi, rbx
    call open_journal
    test rax, rax
    jnz 80f
3:  cmp qword ptr [rbx + PG_LOCK], LOCK_EXCLUSIVE
    je 4f
    mov rdi, rbx
    call lock_exclusive
    test rax, rax
    jz 4f
    mov rdi, rbx                    # readers: no spill, back to RESERVED
    mov esi, LOCK_RESERVED          # (the cache grows instead)
    call _os_unlock
    jmp 80f
4:  mov rdi, qword ptr [rbx + PG_JFD]
    call _sys_fsync
    test rax, rax
    js 80f
    mov rax, qword ptr [rbx + PG_JNREC]
    PUT32 [rsp], eax
    mov rdi, qword ptr [rbx + PG_JFD]
    mov rsi, rsp
    mov edx, 4
    mov ecx, 8
    call pwrite_full
    test rax, rax
    jnz 80f
    mov rdi, qword ptr [rbx + PG_JFD]
    call _sys_fsync
    test rax, rax
    js 80f
    mov qword ptr [rbx + PG_SPILLED], 1
    lea r13, [rbx + PG_DIRTY]       # address of the link
5:  mov r14, qword ptr [r13]
    test r14, r14
    jz 7f
    mov rcx, qword ptr [r14 + PCE_PGNO]
    cmp rcx, 1
    je 6f
    mov rax, qword ptr [r14 + PCE_EPOCH]
    cmp rax, r12
    je 6f
    mov rdi, qword ptr [rbx + PG_FD]
    mov rsi, qword ptr [r14 + PCE_DATA]
    mov rdx, qword ptr [rbx + PG_PSIZE]
    dec rcx
    imul rcx, rdx
    call pwrite_full
    test rax, rax
    jnz 7f
    mov rax, qword ptr [r14 + PCE_DNEXT]    # off the dirty list: clean,
    mov qword ptr [r13], rax                # evicted first
    xor eax, eax
    mov qword ptr [r14 + PCE_DNEXT], rax
    mov qword ptr [r14 + PCE_FLAGS], rax
    dec qword ptr [rbx + PG_NDIRTY]
    mov rdi, rbx
    mov rsi, r14
    call _pager_lru_push_tail
    inc r15
    jmp 5b
6:  lea r13, [r14 + PCE_DNEXT]
    jmp 5b
7:  add qword ptr [rbx + PG_NSPILL], r15
    mov rdi, rbx
    mov esi, FAULT_AFTER_SPILL
    call jfault
80: xor eax, eax
    test r15, r15
    setnz al
    LEAVE

# err _pager_commit(pager)
#   rbx pager, r12 page 1, r13 pages left before the mid-write fault point,
#   r14 pce, r15 next pce; [rsp] nRec (big-endian)
FN _pager_commit
    ENTER 16
    mov rbx, rdi
    cmp qword ptr [rbx + PG_TXN], 0
    je 80f
    mov rax, qword ptr [rbx + PG_NDIRTY]
    or rax, qword ptr [rbx + PG_SPILLED]
    jz 60f
    mov rdi, rbx                    # change counter, version, page count
    mov esi, 1
    call _pager_write
    test rdx, rdx
    jnz 91f
    mov r12, rax
    BE32 eax, [r12+24]
    inc eax
    mov qword ptr [rbx + PG_CHANGE], rax
    PUT32 [r12+24], eax
    PUT32 [r12+92], eax
    mov eax, SQLITE_VERSION_NUMBER
    PUT32 [r12+96], eax
    mov rax, qword ptr [rbx + PG_NPAGES]
    PUT32 [r12+28], eax
    xor r13d, r13d                  # busy retries (pager_wait_on_lock):
12: mov rdi, rbx                    # PENDING keeps new readers out
    call lock_exclusive
    test rax, rax
    jz 13f
    cmp rax, SQ_BUSY
    jne 90f
    mov rdi, rbx
    mov rsi, r13
    inc r13
    call _sq_busy
    test rax, rax
    jnz 12b
    mov eax, SQ_BUSY
    jmp 90f
13: mov rdi, rbx
    mov esi, FAULT_JOURNAL_WRITE
    call jfault
    mov rdi, qword ptr [rbx + PG_JFD]   # sync the records, then nRec, sync again
    call _sys_fsync
    test rax, rax
    js 92f
    mov rax, qword ptr [rbx + PG_JNREC]
    PUT32 [rsp], eax
    mov rdi, qword ptr [rbx + PG_JFD]
    mov rsi, rsp
    mov edx, 4
    mov ecx, 8
    call pwrite_full
    test rax, rax
    jnz 90f
    mov rdi, qword ptr [rbx + PG_JFD]
    call _sys_fsync
    test rax, rax
    js 92f
    mov rdi, rbx
    mov esi, FAULT_JOURNAL_SYNC
    call jfault
    mov r13, qword ptr [rbx + PG_NDIRTY]    # the pages
    inc r13
    shr r13, 1                      # fault point: after this many
    mov r14, qword ptr [rbx + PG_DIRTY]
1:  test r14, r14
    jz 2f
    mov rdi, qword ptr [rbx + PG_FD]
    mov rsi, qword ptr [r14 + PCE_DATA]
    mov rdx, qword ptr [rbx + PG_PSIZE]
    mov rcx, qword ptr [r14 + PCE_PGNO]
    dec rcx
    imul rcx, rdx
    call pwrite_full
    test rax, rax
    jnz 90f
    dec r13
    jnz 11f
    mov rdi, rbx
    mov esi, FAULT_MID_DB_WRITE
    call jfault
11: mov r14, qword ptr [r14 + PCE_DNEXT]
    jmp 1b
2:  cmp qword ptr [rbx + PG_SPILLED], 0  # spilled pages past the final size
    je 21f                          # (a savepoint rolled them back)
    mov rdi, qword ptr [rbx + PG_FD]
    mov rsi, qword ptr [rbx + PG_NPAGES]
    imul rsi, qword ptr [rbx + PG_PSIZE]
    call _sys_ftruncate
    test rax, rax
    js 92f
21: mov rdi, qword ptr [rbx + PG_FD]
    call _sys_fsync
    test rax, rax
    js 92f
    mov rdi, rbx
    mov esi, FAULT_BEFORE_JDELETE
    call jfault
    mov rdi, qword ptr [rbx + PG_JFD]   # the commit point: the journal goes
    call _close
    mov qword ptr [rbx + PG_JFD], -1
    mov rdi, qword ptr [rbx + PG_JPATH]
    call _sys_unlink
    mov rdi, rbx
    mov esi, FAULT_AFTER_COMMIT
    call jfault
    lea rdi, [rbx + PG_HDR]         # the cached header is the file's now
    mov rsi, r12
    mov edx, 100
    call _sq_copy
    mov qword ptr [rbx + PG_HDRVALID], 1
60: # dirty pages become clean cache pages (LRU), the cache trimmed
    mov r14, qword ptr [rbx + PG_DIRTY]
3:  test r14, r14
    jz 4f
    mov r15, qword ptr [r14 + PCE_DNEXT]
    xor eax, eax
    mov qword ptr [r14 + PCE_FLAGS], rax
    mov qword ptr [r14 + PCE_SPID], rax
    mov qword ptr [r14 + PCE_DNEXT], rax
    mov rdi, rbx
    mov rsi, r14
    call _pager_lru_push_head
    mov r14, r15
    jmp 3b
4:  mov qword ptr [rbx + PG_DIRTY], 0
    mov qword ptr [rbx + PG_NDIRTY], 0
5:  mov rax, qword ptr [rbx + PG_NCACHED]
    cmp rax, qword ptr [rbx + PG_MAXCACHE]
    jbe 6f
    mov r14, qword ptr [rbx + PG_LRU_TAIL]
    test r14, r14
    jz 6f
    mov rdi, rbx
    mov rsi, r14
    call _pager_lru_unlink
    mov rdi, rbx
    mov rsi, r14
    call _pager_hash_remove
    mov rdi, qword ptr [r14 + PCE_DATA]
    call _heap_free
    mov rdi, r14
    call _heap_free
    dec qword ptr [rbx + PG_NCACHED]
    jmp 5b
6:  mov rdi, qword ptr [rbx + PG_SCHEMA_OLD]
    mov qword ptr [rbx + PG_SCHEMA_OLD], 0
    test rdi, rdi
    jz 7f
    call _schema_free
7:  mov rdi, rbx
    call txn_cleanup
80: mov eax, SQ_OK
    LEAVE
92: mov eax, SQ_IOERR
90: LEAVE                           # the transaction stays open
91: mov rax, rdx
    LEAVE

# err _pager_rollback(pager)
#   rbx pager, r12 the schema cookie before
FN _pager_rollback
    ENTER
    mov rbx, rdi
    cmp qword ptr [rbx + PG_TXN], 0
    je 80f
    mov r12, qword ptr [rbx + PG_COOKIE]
    cmp qword ptr [rbx + PG_LOCK], LOCK_EXCLUSIVE   # a commit that failed half
    jne 1f                          # way: the file was touched, play it back
    mov rdi, qword ptr [rbx + PG_JFD]
    test rdi, rdi
    js 1f
    call _fstat_size
    mov rdx, rax
    mov rdi, rbx
    mov rsi, qword ptr [rbx + PG_JFD]
    call pager_playback
    mov rdi, rbx
    xor esi, esi
    call drop_dirty_above
    mov rdi, rbx
    call _pager_drop
    mov qword ptr [rbx + PG_HDRVALID], 0
    jmp 2f
1:  mov rdi, rbx
    xor esi, esi
    call drop_dirty_above
2:  mov rax, qword ptr [rbx + PG_ORIGNP]
    mov qword ptr [rbx + PG_NPAGES], rax
    xor esi, esi
    test rax, rax
    jz 4f                           # was empty: no header
    lea rsi, [rbx + PG_HDR]
    cmp qword ptr [rbx + PG_HDRVALID], 0
    jne 4f
    mov rdi, rbx                    # the file's own page 1
    mov esi, 1
    call _pager_get
    test rdx, rdx
    jz 3f
    xor eax, eax
3:  mov rsi, rax
4:  mov rdi, rbx
    call fields_from
    cmp qword ptr [rbx + PG_COOKIE], r12
    je 5f
    mov rdi, rbx
    call detach_schema
5:  mov rdi, rbx
    call txn_cleanup
80: mov eax, SQ_OK
    LEAVE

# ---------------------------------------------------------------------------
#  savepoints
# ---------------------------------------------------------------------------

# (level, err) _pager_savepoint_open(pager)
#   rbx pager, r12 level, r13 new capacity, r14 new array
FN _pager_savepoint_open
    ENTER
    mov rbx, rdi
    cmp qword ptr [rbx + PG_TXN], 0
    je 92f
    mov r12, qword ptr [rbx + PG_NSAVE]
    mov rax, qword ptr [rbx + PG_SPCAP]
    cmp r12, rax
    jb 2f
    lea r13, [rax + rax]            # grow the array (8 at first)
    mov ecx, 8
    cmp r13, 8
    cmovb r13, rcx
    imul rdi, r13, SP_SIZE
    call _heap_alloc
    test rax, rax
    jz 91f
    mov r14, rax
    mov rdi, rax
    mov rsi, qword ptr [rbx + PG_SAVES]
    imul rdx, qword ptr [rbx + PG_SPCAP], SP_SIZE
    call _sq_copy
    mov rdi, qword ptr [rbx + PG_SAVES]
    call _heap_free
    mov qword ptr [rbx + PG_SAVES], r14
    mov qword ptr [rbx + PG_SPCAP], r13
2:  imul rcx, r12, SP_SIZE
    add rcx, qword ptr [rbx + PG_SAVES]
    mov rax, qword ptr [rbx + PG_SPSEQ]
    inc rax
    mov qword ptr [rbx + PG_SPSEQ], rax
    mov qword ptr [rcx + SP_ID], rax
    mov rax, qword ptr [rbx + PG_NPAGES]
    mov qword ptr [rcx + SP_NPAGES], rax
    mov qword ptr [rcx + SP_NREC], 0
    lea rax, [r12 + 1]
    mov qword ptr [rbx + PG_NSAVE], rax
    mov rax, r12
    mov edx, SQ_OK
    LEAVE
91: xor eax, eax
    mov edx, SQ_NOMEM
    LEAVE
92: xor eax, eax
    mov edx, SQ_MISUSE
    LEAVE

# err sp_merge(pager, src, dst) — src's records move into dst (pages dst
# does not hold yet and that existed when dst was opened)
#   rbx pager, r12 src, r13 dst, r14 record index, r15 pgno; [rsp] copy (x24)
sp_merge:
    ENTER 16
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    xor r14d, r14d
1:  cmp r14, qword ptr [r12 + SP_NREC]
    jae 8f
    mov rax, r14
    shl rax, 4
    add rax, qword ptr [r12 + SP_RECS]
    mov r15, qword ptr [rax]        # pgno, copy
    mov rcx, qword ptr [rax + 8]
    mov qword ptr [rsp], rcx
    inc r14
    cmp r15, qword ptr [r13 + SP_NPAGES]
    ja 5f
    mov rax, qword ptr [r13 + SP_RECS]  # does dst hold it?
    mov rcx, qword ptr [r13 + SP_NREC]
2:  test rcx, rcx
    jz 3f
    cmp qword ptr [rax], r15
    je 5f
    add rax, 16
    dec rcx
    jmp 2b
3:  mov rdi, rbx
    mov rsi, r13
    mov rdx, r15
    mov rcx, qword ptr [rsp]
    call sp_add
    test rax, rax
    jnz 9f
    mov rdi, rbx
    mov rsi, r15
    call _pager_lookup
    test rax, rax
    jz 1b
    mov rcx, qword ptr [r13 + SP_ID]
    mov qword ptr [rax + PCE_SPID], rcx
    jmp 1b
5:  mov rdi, qword ptr [rsp]        # not needed: free the copy
    call _heap_free
    mov rdi, rbx
    mov rsi, r15
    call _pager_lookup
    test rax, rax
    jz 1b
    mov rcx, qword ptr [rax + PCE_SPID] # pages dst holds: dst is the newest now
    cmp rcx, qword ptr [r12 + SP_ID]
    jne 1b
    mov rcx, qword ptr [r13 + SP_ID]
    mov qword ptr [rax + PCE_SPID], rcx
    jmp 1b
8:  mov qword ptr [r12 + SP_NREC], 0
    mov eax, SQ_OK
9:  LEAVE

# err _pager_savepoint_release(pager, level)
#   rbx pager, r12 level, r13 index, r14 newest, r15 the older one
FN _pager_savepoint_release
    ENTER
    mov rbx, rdi
    mov r12, rsi
    cmp qword ptr [rbx + PG_TXN], 0
    je 92f
    cmp r12, qword ptr [rbx + PG_NSAVE]
    jae 92f
1:  mov r13, qword ptr [rbx + PG_NSAVE]
    cmp r13, r12
    jbe 8f
    dec r13                         # the newest
    imul r14, r13, SP_SIZE
    add r14, qword ptr [rbx + PG_SAVES]
    test r13, r13
    jz 2f
    lea r15, [r14 - SP_SIZE]        # an older one remains: merge into it
    mov rdi, rbx
    mov rsi, r14
    mov rdx, r15
    call sp_merge
    test rax, rax
    jnz 9f
    jmp 3f
2:  mov rdi, r14
    call sp_free_copies
3:  mov qword ptr [rbx + PG_NSAVE], r13
    jmp 1b
8:  mov eax, SQ_OK
9:  LEAVE
92: mov eax, SQ_MISUSE
    LEAVE

# err _pager_savepoint_rollback(pager, level)
#   rbx pager, r12 level, r13 index (signed), r14 savepoint, r15 record
#   cursor; [rsp] records left (x24), [rsp+8] the schema cookie before (x26),
#   [rsp+16] PG_NSAVE while a page is made dirty again (x25)
FN _pager_savepoint_rollback
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    cmp qword ptr [rbx + PG_TXN], 0
    je 92f
    mov rax, qword ptr [rbx + PG_NSAVE]
    cmp r12, rax
    jae 92f
    mov rcx, qword ptr [rbx + PG_COOKIE]
    mov qword ptr [rsp + 8], rcx
    lea r13, [rax - 1]              # newest first: older copies win
1:  cmp r13, r12
    jl 5f
    imul r14, r13, SP_SIZE
    add r14, qword ptr [rbx + PG_SAVES]
    mov r15, qword ptr [r14 + SP_RECS]  # last record first: a page can be
    mov rax, qword ptr [r14 + SP_NREC]  # recorded twice (after an inner
    mov qword ptr [rsp], rax            # rollback), the first copy must win
    shl rax, 4
    add r15, rax
2:  cmp qword ptr [rsp], 0
    je 4f
    sub r15, 16
    mov rax, qword ptr [rbx + PG_NSAVE] # the page dirty again (a spill may
    mov qword ptr [rsp + 16], rax   # have written and evicted it), no new
    mov qword ptr [rbx + PG_NSAVE], 0   # savepoint copy
    mov rdi, rbx
    mov rsi, qword ptr [r15]
    call _pager_write
    mov rcx, qword ptr [rsp + 16]
    mov qword ptr [rbx + PG_NSAVE], rcx
    test rdx, rdx
    jnz 9f
    mov rdi, rax
    mov rsi, qword ptr [r15 + 8]
    mov rdx, qword ptr [rbx + PG_PSIZE]
    call _sq_copy
3:  dec qword ptr [rsp]
    jmp 2b
4:  mov rdi, r14
    call sp_free_copies
    dec r13
    jmp 1b
5:  lea rax, [r12 + 1]
    mov qword ptr [rbx + PG_NSAVE], rax
    imul r14, r12, SP_SIZE
    add r14, qword ptr [rbx + PG_SAVES]
    mov rax, qword ptr [rbx + PG_SPSEQ] # a fresh id: every page is copied again
    inc rax
    mov qword ptr [rbx + PG_SPSEQ], rax
    mov qword ptr [r14 + SP_ID], rax
    mov r13, qword ptr [r14 + SP_NPAGES]
    mov qword ptr [rbx + PG_NPAGES], r13
    mov rdi, rbx
    mov rsi, r13
    test r13, r13
    jz 6f
    call drop_dirty_above
    mov rdi, rbx
    mov esi, 1
    call _pager_get
    test rdx, rdx
    jnz 9f
    mov rsi, rax
    mov rdi, rbx
    call fields_from
    jmp 7f
6:  call drop_dirty_above           # npages 0: every dirty page goes
    mov rdi, rbx
    xor esi, esi
    call fields_from
7:  mov rax, qword ptr [rbx + PG_COOKIE]
    cmp rax, qword ptr [rsp + 8]
    je 8f
    mov rdi, rbx
    call detach_schema
8:  mov eax, SQ_OK
    LEAVE
9:  mov rax, rdx
    LEAVE
92: mov eax, SQ_MISUSE
    LEAVE

# ---------------------------------------------------------------------------
#  header fields
# ---------------------------------------------------------------------------

# err _pager_bump_schema_cookie(pager)
#   rbx pager, r12 page 1
FN _pager_bump_schema_cookie
    ENTER
    mov rbx, rdi
    cmp qword ptr [rbx + PG_TXN], 0
    je 92f
    mov esi, 1
    call _pager_write
    test rdx, rdx
    jnz 91f
    mov r12, rax
    BE32 eax, [r12+40]
    inc eax
    mov qword ptr [rbx + PG_COOKIE], rax
    PUT32 [r12+40], eax
    BE32 eax, [r12+44]
    test eax, eax
    jnz 1f
    mov eax, 4
    mov qword ptr [rbx + PG_SFORMAT], rax
    PUT32 [r12+44], eax
1:  BE32 eax, [r12+56]
    test eax, eax
    jnz 2f
    mov eax, 1
    mov qword ptr [rbx + PG_ENCODING], rax
    PUT32 [r12+56], eax
2:  mov rdi, rbx
    call detach_schema
    mov eax, SQ_OK
    LEAVE
91: mov rax, rdx
    LEAVE
92: mov eax, SQ_MISUSE
    LEAVE

# err _pager_set_meta(pager, off, value) — 60 user_version, 68 application_id
#   rbx pager, r12 off, r13 value
FN _pager_set_meta
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    cmp qword ptr [rbx + PG_TXN], 0
    je 92f
    cmp r12, 60
    je 1f
    cmp r12, 68
    jne 92f
1:  mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call put_hdr32
    test rax, rax
    jnz 9f
    mov ecx, r13d
    cmp r12, 60
    jne 2f
    mov qword ptr [rbx + PG_USERVER], rcx
    jmp 9f
2:  mov qword ptr [rbx + PG_APPID], rcx
9:  LEAVE
92: mov eax, SQ_MISUSE
    LEAVE

# err _pager_set_page_size(pager, size) — only for an empty database outside
# a transaction; anything else is ignored (as SQLite)
FN _pager_set_page_size
    cmp qword ptr [rdi + PG_TXN], 0
    jne 9f
    cmp qword ptr [rdi + PG_NPAGES], 0
    jne 9f
    cmp rsi, 512
    jb 9f
    cmp rsi, 0x10000
    ja 9f
    lea rax, [rsi - 1]
    test rax, rsi
    jnz 9f
    mov qword ptr [rdi + PG_PSIZE], rsi
    mov qword ptr [rdi + PG_USABLE], rsi
9:  mov eax, SQ_OK
    ret
