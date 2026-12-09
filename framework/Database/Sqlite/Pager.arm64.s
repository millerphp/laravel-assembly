// ============================================================================
//  SQLite pager (AArch64) — the database file, its header, SQLite-compatible
//  POSIX locks and a bounded LRU page cache in the persistent heap.
//  Contract: framework/View/ENGINE.md, "SQLite storage"; layouts: sqlite.inc.
//
//    (pager, err) _pager_open(path, flags)     PGF_READWRITE or 0 (read-only)
//    void         _pager_close(pager)
//    err          _pager_begin_read(pager)     SHARED lock + header check
//    void         _pager_end_read(pager)       back to no lock; cache kept
//    (page, err)  _pager_get(pager, pgno)      page buffer (PG_PSIZE bytes)
//    cstr         _sq_errstr(err)
//
//  A page pointer is valid until the next _pager_get (it may evict the
//  page): copy what must survive. Page 1 includes the 100-byte header.
//  D4: dirty pages (write transactions, Journal.<arch>.s) are pinned: they
//  are off the LRU list and never evicted until commit / rollback.
//  Internal exports for Journal.<arch>.s: _pager_lock, _pager_drop,
//  _pager_lookup, _pager_lru_unlink, _pager_lru_push_head, _pager_hash_remove.
// ============================================================================
.include "laravel.inc"
.include "sqlite.inc"

// BE16 wd, xbase, off / BE32 wd, xbase, off — big-endian loads
.macro BE16 wd, base, off
    ldrh \wd, [\base, \off]
    rev16 \wd, \wd
.endm
.macro BE32 wd, base, off
    ldr \wd, [\base, \off]
    rev \wd, \wd
.endm

SECTION_CSTRING
l_magic: .asciz "SQLite format 3"
l_jsuffix: .asciz "-journal"

SECTION_TEXT

// cstr _sq_errstr(err) — SQLite's message for a result code
FN _sq_errstr
    LSTR x9, "unknown error"
    cmp x0, #SQ_OK
    b.ne 1f
    LSTR x9, "not an error"
1:  cmp x0, #SQ_ERROR
    b.ne 1f
    LSTR x9, "SQL logic error"
1:  cmp x0, #SQ_BUSY
    b.ne 1f
    LSTR x9, "database is locked"
1:  cmp x0, #SQ_NOMEM
    b.ne 1f
    LSTR x9, "out of memory"
1:  cmp x0, #SQ_READONLY
    b.ne 1f
    LSTR x9, "attempt to write a readonly database"
1:  cmp x0, #SQ_IOERR
    b.ne 1f
    LSTR x9, "disk I/O error"
1:  cmp x0, #SQ_CORRUPT
    b.ne 1f
    LSTR x9, "database disk image is malformed"
1:  cmp x0, #SQ_CANTOPEN
    b.ne 1f
    LSTR x9, "unable to open database file"
1:  cmp x0, #SQ_MISUSE
    b.ne 1f
    LSTR x9, "bad parameter or other API misuse"
1:  cmp x0, #SQ_NOTADB
    b.ne 1f
    LSTR x9, "file is not a database"
1:  cmp x0, #SQ_UNSUPPORTED
    b.ne 1f
    LSTR x9, "unsupported file format"
1:  cmp x0, #SQ_UTF16
    b.ne 1f
    LSTR x9, "UTF-16 databases are not supported"
1:  cmp x0, #SQ_FULL
    b.ne 1f
    LSTR x9, "database or disk is full"
1:  cmp x0, #SQ_AUTOVAC
    b.ne 1f
    LSTR x9, "writing auto_vacuum databases is not supported"
1:  mov x0, x9
    ret

// (pager, err) _pager_open(path, flags)
//   Opens the file and validates its header (under a SHARED lock that is
//   released again). An empty or missing-content file is an empty database.
FN _pager_open
    ENTER
    mov x19, x0
    mov x20, x1
    mov x0, #PG_SIZE
    bl _heap_alloc
    cbz x0, 8f
    mov x21, x0
    str x20, [x21, #PG_FLAGS]
    mov x9, #4096
    str x9, [x21, #PG_PSIZE]
    str x9, [x21, #PG_USABLE]
    mov x9, #-1
    str x9, [x21, #PG_JFD]
    mov x0, x19                     // PG_PATH, PG_JPATH = path + "-journal"
    bl _str_len
    mov x22, x0
    add x0, x0, #16
    bl _heap_alloc
    cbz x0, 71f
    str x0, [x21, #PG_PATH]
    mov x1, x19
    mov x2, x22
    bl _sq_copy
    strb wzr, [x0]
    add x0, x22, #16
    bl _heap_alloc
    cbz x0, 71f
    str x0, [x21, #PG_JPATH]
    mov x1, x19
    mov x2, x22
    bl _sq_copy
    LA x1, l_jsuffix
    mov x2, #9                      // "-journal" + NUL
    bl _sq_copy
    mov x0, x19
    mov x1, #O_RDONLY
    tst x20, #PGF_READWRITE
    b.eq 1f
    mov x1, #O_RDWR
    tst x20, #PGF_CREATE
    b.eq 1f
    mov x1, #(O_RDWR | O_CREAT)
1:  mov x2, #0x1a4                  // 0644
    bl _open3
    cmp x0, #0
    b.lt 7f
    str x0, [x21, #PG_FD]
    mov x0, x21                     // phase T: the file's inode lock entry
    bl _os_attach
    cbz x0, 5f
    mov x22, x0
    ldr x0, [x21, #PG_FD]
    bl _close
    b 61f
5:  mov x0, x21
    bl _pager_begin_read
    mov x22, x0
    mov x0, x21
    bl _pager_end_read
    cmp x22, #SQ_BUSY               // phase T: locked by a writer: open
    b.eq 51f                        // anyway, as SQLite (checked at first use)
    cbnz x22, 6f
51: mov x0, x21
    mov x1, #SQ_OK
    LEAVE
6:  mov x0, x21                     // header rejected
    bl _os_detach
61:
    mov x0, x21
    bl pager_drop
    mov x0, x21
    bl pager_free_paths
    mov x0, x21
    bl _heap_free
    mov x0, #0
    mov x1, x22
    LEAVE
7:  mov x0, x21
    bl pager_free_paths
    mov x0, x21
    bl _heap_free
    mov x0, #0
    mov x1, #SQ_CANTOPEN
    LEAVE
71: mov x0, x21
    bl pager_free_paths
    mov x0, x21
    bl _heap_free
8:  mov x0, #0
    mov x1, #SQ_NOMEM
    LEAVE

// void pager_free_paths(pager)
pager_free_paths:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    ldr x0, [x19, #PG_PATH]
    bl _heap_free
    ldr x0, [x19, #PG_JPATH]
    bl _heap_free
    str xzr, [x19, #PG_PATH]
    str xzr, [x19, #PG_JPATH]
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// void _pager_close(pager) — 0 is ignored; an open write transaction is
// rolled back
FN _pager_close
    ENTER
    cbz x0, 9f
    mov x19, x0
    bl _pager_rollback
    mov x0, x19
    bl _pager_end_read
    mov x0, x19
    bl pager_drop
    mov x0, x19                     // closes PG_FD (deferred while locked)
    bl _os_detach
    mov x0, x19
    bl pager_free_paths
    mov x0, x19
    bl _heap_free
9:  LEAVE

// void pager_drop(pager) — frees every cached page and the schema cache
// (only outside a write transaction: dirty pages are not on the LRU list)
    .globl _pager_drop
_pager_drop:
pager_drop:
    ENTER
    mov x19, x0
    bl pager_drop_pages
    ldr x0, [x19, #PG_SCHEMA]
    str xzr, [x19, #PG_SCHEMA]
    cbz x0, 4f
    bl _schema_free
4:  ldr x0, [x19, #PG_SCHEMA_OLD]
    str xzr, [x19, #PG_SCHEMA_OLD]
    cbz x0, 5f
    bl _schema_free
5:  LEAVE

// void pager_drop_pages(pager) — frees every cached page (not the schema)
pager_drop_pages:
    ENTER
    mov x19, x0
    ldr x20, [x19, #PG_LRU_HEAD]
1:  cbz x20, 2f
    ldr x21, [x20, #PCE_NEXT]
    ldr x0, [x20, #PCE_DATA]
    bl _heap_free
    mov x0, x20
    bl _heap_free
    mov x20, x21
    b 1b
2:  str xzr, [x19, #PG_LRU_HEAD]
    str xzr, [x19, #PG_LRU_TAIL]
    str xzr, [x19, #PG_NCACHED]
    add x9, x19, #PG_HASH
    mov x10, #PG_HASH_N
3:  str xzr, [x9], #8
    subs x10, x10, #1
    b.ne 3b
    LEAVE

// err pager_lock(pager, type, start, len) — F_SETLK; busy → SQ_BUSY
    .globl _pager_lock
_pager_lock:
pager_lock:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    ldr x0, [x0, #PG_FD]
    bl _fcntl_lock
    cmp x0, #0
    b.ge 1f
    cmn x0, #EAGAIN
    b.eq 2f
    cmn x0, #EACCES
    b.eq 2f
    mov x0, #SQ_IOERR
    ldp x29, x30, [sp], #16
    ret
1:  mov x0, #SQ_OK
    ldp x29, x30, [sp], #16
    ret
2:  mov x0, #SQ_BUSY
    ldp x29, x30, [sp], #16
    ret

// err _pager_begin_read(pager)
//   Takes SQLite's SHARED lock (read-lock PENDING_BYTE, read-lock the
//   SHARED range, drop PENDING), then reads the header. When bytes 24..39
//   (change counter, size, freelist) differ from the cached copy, the page
//   cache and the schema cache are dropped and the header is re-parsed.
//   Already holding a lock: nothing to do.
//   Phase T: SQ_BUSY is retried with the busy handler (_sq_busy, up to
//   PG_BUSYTO ms), no lock held while waiting.
FN _pager_begin_read
    ENTER
    mov x19, x0
    ldr x9, [x19, #PG_LOCK]
    cbnz x9, 2f
    mov x20, #0                     // retries
1:  mov x0, x19
    bl begin_read_once
    cmp x0, #SQ_BUSY
    b.ne 9f
    mov x0, x19
    mov x1, x20
    add x20, x20, #1
    bl _sq_busy
    cbnz x0, 1b
    mov x0, #SQ_BUSY
9:  LEAVE
2:  mov x0, #SQ_OK
    LEAVE

// err begin_read_once(pager) — one attempt (no lock held on entry; none
// held when it fails)
begin_read_once:
    ENTER
    sub sp, sp, #112
    mov x19, x0
    mov x0, x19                     // a journal next to a read-only pager:
    bl _pager_rw_upgrade            // reopen O_RDWR (no lock held yet)
    mov x0, x19
    mov x1, #LOCK_SHARED            // the inode table + fcntl (Os)
    bl _os_lock
    cbnz x0, 90f
    mov x0, x19                     // a hot journal: roll it back first
    bl _pager_hot_check
    cbnz x0, 89f

    ldr x0, [x19, #PG_FD]
    mov x1, sp
    mov x2, #100
    mov x3, #0
    bl _sys_pread
    mov x20, x0
    tbnz x20, #63, 85f
    ldr x0, [x19, #PG_FD]
    bl _fstat_size
    mov x21, x0
    tbnz x21, #63, 85f
    cbz x20, 70f                    // empty file: an empty database
    cmp x20, #100
    b.lo 86f
    ldr x9, [x19, #PG_HDRVALID]
    cbz x9, 1f
    ldp x9, x10, [sp, #24]
    add x11, x19, #PG_HDR
    ldp x12, x13, [x11, #24]
    cmp x9, x12
    ccmp x10, x13, #0, eq
    b.eq 80f                        // unchanged: the cache stays valid
1:  mov x0, x19                     // pages go; the schema stays when
    bl pager_drop_pages             // the schema cookie (40) is the same,
    ldr x9, [x19, #PG_HDRVALID]     // else it is detached (statements
    cbz x9, 11f                     // prepared on it may still use it)
    BE32 w10, sp, #40
    ldr x11, [x19, #PG_COOKIE]
    cmp x10, x11
    b.eq 12f
11: mov x0, x19
    bl _pager_detach_schema
12: str xzr, [x19, #PG_HDRVALID]
    // --- parse the header ---
    mov x0, sp
    LA x1, l_magic
    mov x2, #16
    bl _mem_eq
    cbz x0, 86f
    BE16 w9, sp, #16                // page size (1 = 65536)
    cmp w9, #1
    b.ne 2f
    mov w9, #0x10000
2:  sub w10, w9, #1
    tst w9, w10
    b.ne 86f
    cmp w9, #512
    b.lo 86f
    cmp w9, #0x10000
    b.hi 86f
    str x9, [x19, #PG_PSIZE]
    ldrb w10, [sp, #19]             // read version: 1 legacy, 2 WAL
    cmp w10, #2
    b.hi 86f
    b.eq 87f
    ldrb w10, [sp, #20]             // reserved bytes per page
    sub x11, x9, x10
    cmp x11, #480
    b.lo 86f
    str x11, [x19, #PG_USABLE]
    ldrb w10, [sp, #21]             // payload fractions 64, 32, 32
    cmp w10, #64
    b.ne 86f
    ldrb w10, [sp, #22]
    cmp w10, #32
    b.ne 86f
    ldrb w10, [sp, #23]
    cmp w10, #32
    b.ne 86f
    // database size: the header's when valid, else from the file size
    udiv x12, x21, x9               // pages in the file
    BE32 w10, sp, #28
    BE32 w11, sp, #24
    str x11, [x19, #PG_CHANGE]
    BE32 w13, sp, #92
    cbz w10, 3f
    cmp w11, w13
    b.ne 3f
    cmp x10, x12
    b.hi 88f                        // claims more pages than the file has
    mov x12, x10
3:  str x12, [x19, #PG_NPAGES]
    BE32 w10, sp, #32
    str x10, [x19, #PG_FREETRUNK]
    BE32 w10, sp, #36
    str x10, [x19, #PG_FREECOUNT]
    BE32 w10, sp, #40
    str x10, [x19, #PG_COOKIE]
    BE32 w10, sp, #44
    str x10, [x19, #PG_SFORMAT]
    cmp w10, #4
    b.hi 87f
    BE32 w10, sp, #52
    str x10, [x19, #PG_AUTOVAC]
    BE32 w10, sp, #56
    str x10, [x19, #PG_ENCODING]
    cmp w10, #1
    b.ls 4f
    cmp w10, #3
    b.hi 86f
    mov x0, #SQ_UTF16
    b 89f
4:  BE32 w10, sp, #60
    str x10, [x19, #PG_USERVER]
    BE32 w10, sp, #64
    str x10, [x19, #PG_INCRVAC]
    BE32 w10, sp, #68
    str x10, [x19, #PG_APPID]
    add x0, x19, #PG_HDR
    mov x1, sp
    mov x2, #100
    bl _sq_copy
    mov x9, #1
    str x9, [x19, #PG_HDRVALID]
    mov x0, x19                     // the cache budget (cache_size / header 48)
    bl _pager_cache_budget
80: mov x0, #SQ_OK
    add sp, sp, #112
    LEAVE

    // an empty file: no pages, nothing cached
70: mov x0, x19
    bl pager_drop
    str xzr, [x19, #PG_HDRVALID]
    str xzr, [x19, #PG_NPAGES]
    str xzr, [x19, #PG_CHANGE]
    str xzr, [x19, #PG_COOKIE]
    str xzr, [x19, #PG_SFORMAT]
    str xzr, [x19, #PG_FREETRUNK]
    str xzr, [x19, #PG_FREECOUNT]
    str xzr, [x19, #PG_AUTOVAC]
    mov x0, x19
    bl _pager_cache_budget
    b 80b

85: mov x0, #SQ_IOERR
    b 89f
86: mov x0, #SQ_NOTADB
    b 89f
87: mov x0, #SQ_UNSUPPORTED
    b 89f
88: mov x0, #SQ_CORRUPT
89: mov x20, x0                     // failed after locking: unlock
    str xzr, [x19, #PG_HDRVALID]
    mov x0, x19
    bl _pager_end_read
    mov x0, x20
90: add sp, sp, #112
    LEAVE

// void _pager_end_read(pager) — releases every SQLite lock byte we hold;
// a no-op inside a write transaction (the write lock outlives statements)
FN _pager_end_read
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    ldr x9, [x19, #PG_TXN]
    cbnz x9, 1f
    ldr x9, [x19, #PG_LOCK]
    cbz x9, 1f
    mov x1, #LOCK_NONE              // the inode table + fcntl (Os)
    bl _os_unlock
1:  ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// void lru_unlink(pager, pce) — leaf
    .globl _pager_lru_unlink
_pager_lru_unlink:
lru_unlink:
    ldr x9, [x1, #PCE_PREV]
    ldr x10, [x1, #PCE_NEXT]
    cbz x9, 1f
    str x10, [x9, #PCE_NEXT]
    b 2f
1:  str x10, [x0, #PG_LRU_HEAD]
2:  cbz x10, 3f
    str x9, [x10, #PCE_PREV]
    b 4f
3:  str x9, [x0, #PG_LRU_TAIL]
4:  str xzr, [x1, #PCE_PREV]
    str xzr, [x1, #PCE_NEXT]
    ret

// void lru_push_head(pager, pce) — leaf
    .globl _pager_lru_push_head
_pager_lru_push_head:
lru_push_head:
    ldr x9, [x0, #PG_LRU_HEAD]
    str xzr, [x1, #PCE_PREV]
    str x9, [x1, #PCE_NEXT]
    cbz x9, 1f
    str x1, [x9, #PCE_PREV]
    b 2f
1:  str x1, [x0, #PG_LRU_TAIL]
2:  str x1, [x0, #PG_LRU_HEAD]
    ret

// void lru_push_tail(pager, pce) — leaf
    .globl _pager_lru_push_tail
_pager_lru_push_tail:
lru_push_tail:
    ldr x9, [x0, #PG_LRU_TAIL]
    str xzr, [x1, #PCE_NEXT]
    str x9, [x1, #PCE_PREV]
    cbz x9, 1f
    str x1, [x9, #PCE_NEXT]
    b 2f
1:  str x1, [x0, #PG_LRU_HEAD]
2:  str x1, [x0, #PG_LRU_TAIL]
    ret

// void hash_remove(pager, pce) — leaf; no-op when it is not hashed
    .globl _pager_hash_remove
_pager_hash_remove:
hash_remove:
    ldr w9, [x1, #PCE_PGNO]
    and x9, x9, #(PG_HASH_N - 1)
    add x9, x0, x9, lsl #3
    add x9, x9, #PG_HASH            // x9 = address of the link
1:  ldr x10, [x9]
    cbz x10, 3f
    cmp x10, x1
    b.eq 2f
    add x9, x10, #PCE_HNEXT
    b 1b
2:  ldr x11, [x1, #PCE_HNEXT]
    str x11, [x9]
    str xzr, [x1, #PCE_HNEXT]
3:  ret

// n _pager_cache_size(pager) — leaf: PRAGMA cache_size as it reads: the
// value set on this connection, else |header offset 48| when nonzero (the
// "suggested cache size"), else DB_CACHE_SIZE (default -2000)
FN _pager_cache_size
    ldr x9, [x0, #PG_CACHESET]
    cbz x9, 1f
    ldr x0, [x0, #PG_CACHESZ]
    ret
1:  ldr x9, [x0, #PG_HDRVALID]
    cbz x9, 2f
    ldr w9, [x0, #(PG_HDR + 48)]
    rev w9, w9
    sxtw x9, w9
    cmp x9, #0
    cneg x9, x9, lt
    cbz x9, 2f
    mov x0, x9
    ret
2:  LDG x0, _mem_cache_size
    ret

// void _pager_cache_budget(pager) — PG_MAXCACHE from the cache size:
// n >= 0 pages, n < 0 -n KiB of page buffers; never below PG_CACHE_MIN
// (the pages one b-tree operation may hold)
FN _pager_cache_budget
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    bl _pager_cache_size
    tbz x0, #63, 1f
    neg x0, x0
    lsl x0, x0, #10
    ldr x9, [x19, #PG_PSIZE]
    udiv x0, x0, x9
1:  cmp x0, #PG_CACHE_MIN
    mov x9, #PG_CACHE_MIN
    csel x0, x9, x0, lo
    str x0, [x19, #PG_MAXCACHE]
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// pce|0 _pager_lookup(pager, pgno) — leaf: the cache entry of a page
FN _pager_lookup
    and x9, x1, #(PG_HASH_N - 1)
    add x9, x0, x9, lsl #3
    ldr x0, [x9, #PG_HASH]
1:  cbz x0, 2f
    ldr x10, [x0, #PCE_PGNO]
    cmp x10, x1
    b.eq 2f
    ldr x0, [x0, #PCE_HNEXT]
    b 1b
2:  ret

// (page, err, pce) _pager_get(pager, pgno) — x2 = the cache entry (internal)
FN _pager_get
    ENTER
    mov x19, x0
    mov x20, x1
    mov x22, #0                     // 1 = may allocate past PG_MAXCACHE
    cbz x20, 90f
    ldr x9, [x19, #PG_NPAGES]
    cmp x20, x9
    b.hi 90f
    and x9, x20, #(PG_HASH_N - 1)
    add x9, x19, x9, lsl #3
    ldr x21, [x9, #PG_HASH]
1:  cbz x21, 10f
    ldr x10, [x21, #PCE_PGNO]
    cmp x10, x20
    b.eq 2f
    ldr x21, [x21, #PCE_HNEXT]
    b 1b
2:  ldr x9, [x19, #PG_HITS]         // hit: most recently used
    add x9, x9, #1
    str x9, [x19, #PG_HITS]
    ldr x9, [x21, #PCE_FLAGS]
    tbnz x9, #0, 3f                 // dirty: pinned, not on the LRU list
    ldr x9, [x19, #PG_LRU_HEAD]
    cmp x9, x21
    b.eq 3f
    mov x0, x19
    mov x1, x21
    bl lru_unlink
    mov x0, x19
    mov x1, x21
    bl lru_push_head
3:  ldr x9, [x19, #PG_EPOCH]         // in use by this operation: not spilled
    str x9, [x21, #PCE_EPOCH]
    ldr x0, [x21, #PCE_DATA]
    mov x1, #SQ_OK
    mov x2, x21
    LEAVE

10: ldr x9, [x19, #PG_MISSES]
    add x9, x9, #1
    str x9, [x19, #PG_MISSES]
    ldr x9, [x19, #PG_NCACHED]
    ldr x10, [x19, #PG_MAXCACHE]
    cmp x9, x10
    b.hs 12f
10: mov x0, #PCE_SIZE               // a new entry
    bl _heap_alloc
    cbz x0, 12f
    mov x21, x0
    ldr x0, [x19, #PG_PSIZE]
    bl _heap_alloc
    cbz x0, 11f
    str x0, [x21, #PCE_DATA]
    ldr x9, [x19, #PG_NCACHED]
    add x9, x9, #1
    str x9, [x19, #PG_NCACHED]
    b 13f
11: mov x0, x21
    bl _heap_free
12: ldr x21, [x19, #PG_LRU_TAIL]    // evict the least recently used
    cbnz x21, 121f
    cbnz x22, 91f
    mov x22, #1                     // every page is dirty: spill the ones
    mov x0, x19                     // earlier operations left (journal
    bl _pager_spill                 // synced, written to the db: clean)
    cbnz x0, 12b
    b 10b                           // nothing to spill: grow the cache
121: mov x0, x19
    mov x1, x21
    bl lru_unlink
    mov x0, x19
    mov x1, x21
    bl hash_remove
13: str xzr, [x21, #PCE_PGNO]
    str xzr, [x21, #PCE_FLAGS]
    str xzr, [x21, #PCE_SPID]
    ldr x0, [x19, #PG_FD]
    ldr x1, [x21, #PCE_DATA]
    ldr x2, [x19, #PG_PSIZE]
    sub x3, x20, #1
    mul x3, x3, x2
    bl _sys_pread
    tbnz x0, #63, 20f
    ldr x2, [x19, #PG_PSIZE]        // a short read reads as zeros
    ldr x1, [x21, #PCE_DATA]
14: cmp x0, x2
    b.hs 15f
    strb wzr, [x1, x0]
    add x0, x0, #1
    b 14b
15: str x20, [x21, #PCE_PGNO]
    ldr x9, [x19, #PG_EPOCH]
    str x9, [x21, #PCE_EPOCH]
    and x9, x20, #(PG_HASH_N - 1)
    add x9, x19, x9, lsl #3
    ldr x10, [x9, #PG_HASH]
    str x10, [x21, #PCE_HNEXT]
    str x21, [x9, #PG_HASH]
    mov x0, x19
    mov x1, x21
    bl lru_push_head
    ldr x0, [x21, #PCE_DATA]
    mov x1, #SQ_OK
    mov x2, x21
    LEAVE
20: mov x0, x19                     // read error: the entry is free again
    mov x1, x21
    bl lru_push_tail
    mov x0, #0
    mov x1, #SQ_IOERR
    LEAVE
90: mov x0, #0
    mov x1, #SQ_CORRUPT
    LEAVE
91: mov x0, #0
    mov x1, #SQ_NOMEM
    LEAVE
