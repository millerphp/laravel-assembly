# ============================================================================
#  SQLite pager (x86-64 port of Pager.arm64.s) — the database file, its
#  header, SQLite-compatible POSIX locks and a bounded LRU page cache in the
#  persistent heap. Contract: framework/View/ENGINE.md, "SQLite storage";
#  layouts: sqlite.inc.
#
#    (pager, err) _pager_open(path, flags)     PGF_READWRITE or 0 (read-only)
#    void         _pager_close(pager)
#    err          _pager_begin_read(pager)     SHARED lock + header check
#    void         _pager_end_read(pager)       back to no lock; cache kept
#    (page, err, pce) _pager_get(pager, pgno)  page buffer (PG_PSIZE bytes);
#                                              rcx = the cache entry (internal)
#    cstr         _sq_errstr(err)
#
#  A page pointer is valid until the next _pager_get (it may evict the
#  page): copy what must survive. Page 1 includes the 100-byte header.
#  D4: dirty pages (write transactions, Journal.<arch>.s) are pinned: they
#  are off the LRU list and never evicted until commit / rollback.
#  Internal exports for Journal.<arch>.s: _pager_lock, _pager_drop,
#  _pager_lookup, _pager_lru_unlink, _pager_lru_push_head, _pager_hash_remove.
# ============================================================================
.include "laravel.inc"
.include "sqlite.inc"

# BE16 reg32, mem / BE32 reg32, mem — big-endian loads (zero-extended)
.macro BE16 r32, mem
    movzx \r32, word ptr \mem
    bswap \r32
    shr \r32, 16
.endm
.macro BE32 r32, mem
    mov \r32, dword ptr \mem
    bswap \r32
.endm

SECTION_CSTRING
l_magic: .asciz "SQLite format 3"
l_jsuffix: .asciz "-journal"

SECTION_TEXT

# cstr _sq_errstr(err) — SQLite's message for a result code
FN _sq_errstr
    LSTR rax, "unknown error"
    cmp rdi, SQ_OK
    jne 1f
    LSTR rax, "not an error"
1:  cmp rdi, SQ_ERROR
    jne 1f
    LSTR rax, "SQL logic error"
1:  cmp rdi, SQ_BUSY
    jne 1f
    LSTR rax, "database is locked"
1:  cmp rdi, SQ_NOMEM
    jne 1f
    LSTR rax, "out of memory"
1:  cmp rdi, SQ_READONLY
    jne 1f
    LSTR rax, "attempt to write a readonly database"
1:  cmp rdi, SQ_IOERR
    jne 1f
    LSTR rax, "disk I/O error"
1:  cmp rdi, SQ_CORRUPT
    jne 1f
    LSTR rax, "database disk image is malformed"
1:  cmp rdi, SQ_CANTOPEN
    jne 1f
    LSTR rax, "unable to open database file"
1:  cmp rdi, SQ_MISUSE
    jne 1f
    LSTR rax, "bad parameter or other API misuse"
1:  cmp rdi, SQ_NOTADB
    jne 1f
    LSTR rax, "file is not a database"
1:  cmp rdi, SQ_UNSUPPORTED
    jne 1f
    LSTR rax, "unsupported file format"
1:  cmp rdi, SQ_UTF16
    jne 1f
    LSTR rax, "UTF-16 databases are not supported"
1:  cmp rdi, SQ_FULL
    jne 1f
    LSTR rax, "database or disk is full"
1:  cmp rdi, SQ_AUTOVAC
    jne 1f
    LSTR rax, "writing auto_vacuum databases is not supported"
1:  ret

# (pager, err) _pager_open(path, flags)
#   Opens the file and validates its header (under a SHARED lock that is
#   released again). An empty or missing-content file is an empty database.
#   rbx path, r12 flags, r13 pager, r14 err, r15 strlen(path)
FN _pager_open
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov edi, PG_SIZE
    call _heap_alloc
    test rax, rax
    jz 8f
    mov r13, rax
    mov qword ptr [r13 + PG_FLAGS], r12
    mov qword ptr [r13 + PG_PSIZE], 4096
    mov qword ptr [r13 + PG_USABLE], 4096
    mov qword ptr [r13 + PG_JFD], -1
    mov rdi, rbx                    # PG_PATH, PG_JPATH = path + "-journal"
    call _str_len
    mov r15, rax
    lea rdi, [rax + 16]
    call _heap_alloc
    test rax, rax
    jz 71f
    mov qword ptr [r13 + PG_PATH], rax
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r15
    call _sq_copy
    mov byte ptr [rax], 0
    lea rdi, [r15 + 16]
    call _heap_alloc
    test rax, rax
    jz 71f
    mov qword ptr [r13 + PG_JPATH], rax
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r15
    call _sq_copy
    mov rdi, rax
    LA rsi, l_jsuffix
    mov edx, 9                      # "-journal" + NUL
    call _sq_copy
    mov rdi, rbx
    mov esi, O_RDONLY
    test r12, PGF_READWRITE
    jz 1f
    mov esi, O_RDWR
    test r12, PGF_CREATE
    jz 1f
    mov esi, (O_RDWR | O_CREAT)
1:  mov edx, 0x1a4                  # 0644
    call _open3
    test rax, rax
    js 7f
    mov qword ptr [r13 + PG_FD], rax
    mov rdi, r13                    # phase T: the file's inode lock entry
    call _os_attach
    test rax, rax
    jz 5f
    mov r14, rax
    mov rdi, qword ptr [r13 + PG_FD]
    call _close
    jmp 61f
5:  mov rdi, r13
    call _pager_begin_read
    mov r14, rax
    mov rdi, r13
    call _pager_end_read
    cmp r14, SQ_BUSY                # phase T: locked by a writer: open
    je 51f                          # anyway, as SQLite (checked at first use)
    test r14, r14
    jnz 6f
51: mov rax, r13
    mov edx, SQ_OK
    LEAVE
6:  mov rdi, r13                    # header rejected
    call _os_detach
61: mov rdi, r13
    call pager_drop
    mov rdi, r13
    call pager_free_paths
    mov rdi, r13
    call _heap_free
    xor eax, eax
    mov rdx, r14
    LEAVE
7:  mov rdi, r13
    call pager_free_paths
    mov rdi, r13
    call _heap_free
    xor eax, eax
    mov edx, SQ_CANTOPEN
    LEAVE
71: mov rdi, r13
    call pager_free_paths
    mov rdi, r13
    call _heap_free
8:  xor eax, eax
    mov edx, SQ_NOMEM
    LEAVE

# void pager_free_paths(pager)
pager_free_paths:
    push rbx
    mov rbx, rdi
    mov rdi, qword ptr [rbx + PG_PATH]
    call _heap_free
    mov rdi, qword ptr [rbx + PG_JPATH]
    call _heap_free
    mov qword ptr [rbx + PG_PATH], 0
    mov qword ptr [rbx + PG_JPATH], 0
    pop rbx
    ret

# void _pager_close(pager) — 0 is ignored; an open write transaction is
# rolled back
FN _pager_close
    ENTER
    test rdi, rdi
    jz 9f
    mov rbx, rdi
    call _pager_rollback
    mov rdi, rbx
    call _pager_end_read
    mov rdi, rbx
    call pager_drop
    mov rdi, rbx                    # closes PG_FD (deferred while locked)
    call _os_detach
    mov rdi, rbx
    call pager_free_paths
    mov rdi, rbx
    call _heap_free
9:  LEAVE

# void pager_drop(pager) — frees every cached page and the schema cache
# (only outside a write transaction: dirty pages are not on the LRU list)
    .globl _pager_drop
_pager_drop:
pager_drop:
    ENTER
    mov rbx, rdi
    call pager_drop_pages
    mov rdi, qword ptr [rbx + PG_SCHEMA]
    mov qword ptr [rbx + PG_SCHEMA], 0
    test rdi, rdi
    jz 4f
    call _schema_free
4:  mov rdi, qword ptr [rbx + PG_SCHEMA_OLD]
    mov qword ptr [rbx + PG_SCHEMA_OLD], 0
    test rdi, rdi
    jz 5f
    call _schema_free
5:  LEAVE

# void pager_drop_pages(pager) — frees every cached page (not the schema)
#   rbx pager, r12 entry, r13 next
pager_drop_pages:
    ENTER
    mov rbx, rdi
    mov r12, qword ptr [rbx + PG_LRU_HEAD]
1:  test r12, r12
    jz 2f
    mov r13, qword ptr [r12 + PCE_NEXT]
    mov rdi, qword ptr [r12 + PCE_DATA]
    call _heap_free
    mov rdi, r12
    call _heap_free
    mov r12, r13
    jmp 1b
2:  xor eax, eax
    mov qword ptr [rbx + PG_LRU_HEAD], rax
    mov qword ptr [rbx + PG_LRU_TAIL], rax
    mov qword ptr [rbx + PG_NCACHED], rax
    lea rdi, [rbx + PG_HASH]
    mov ecx, PG_HASH_N
3:  mov qword ptr [rdi], rax
    add rdi, 8
    dec rcx
    jnz 3b
    LEAVE

# err pager_lock(pager, type, start, len) — F_SETLK; busy → SQ_BUSY
    .globl _pager_lock
_pager_lock:
pager_lock:
    sub rsp, 8
    mov rdi, qword ptr [rdi + PG_FD]
    call _fcntl_lock
    add rsp, 8
    test rax, rax
    jns 1f
    cmp rax, -EAGAIN
    je 2f
    cmp rax, -EACCES
    je 2f
    mov eax, SQ_IOERR
    ret
1:  mov eax, SQ_OK
    ret
2:  mov eax, SQ_BUSY
    ret

# err _pager_begin_read(pager)
#   Takes SQLite's SHARED lock (read-lock PENDING_BYTE, read-lock the
#   SHARED range, drop PENDING), then reads the header. When bytes 24..39
#   (change counter, size, freelist) differ from the cached copy, the page
#   cache and the schema cache are dropped and the header is re-parsed.
#   Already holding a lock: nothing to do.
#   Phase T: SQ_BUSY is retried with the busy handler (_sq_busy, up to
#   PG_BUSYTO ms), no lock held while waiting.
#   rbx pager, r12 retries
FN _pager_begin_read
    ENTER
    mov rbx, rdi
    cmp qword ptr [rbx + PG_LOCK], 0
    jne 2f
    xor r12d, r12d                  # retries
1:  mov rdi, rbx
    call begin_read_once
    cmp rax, SQ_BUSY
    jne 9f
    mov rdi, rbx
    mov rsi, r12
    inc r12
    call _sq_busy
    test rax, rax
    jnz 1b
    mov eax, SQ_BUSY
9:  LEAVE
2:  mov eax, SQ_OK
    LEAVE

# err begin_read_once(pager) — one attempt (no lock held on entry; none
# held when it fails)
#   rbx pager, r12 bytes read / err, r13 file size; header at [rsp]
begin_read_once:
    ENTER 112
    mov rbx, rdi
    mov rdi, rbx                    # a journal next to a read-only pager:
    call _pager_rw_upgrade          # reopen O_RDWR (no lock held yet)
    mov rdi, rbx
    mov esi, LOCK_SHARED            # the inode table + fcntl (Os)
    call _os_lock
    test rax, rax
    jnz 90f
    mov rdi, rbx                    # a hot journal: roll it back first
    call _pager_hot_check
    test rax, rax
    jnz 89f

    mov rdi, qword ptr [rbx + PG_FD]
    mov rsi, rsp
    mov edx, 100
    xor ecx, ecx
    call _sys_pread
    mov r12, rax
    test r12, r12
    js 85f
    mov rdi, qword ptr [rbx + PG_FD]
    call _fstat_size
    mov r13, rax
    test r13, r13
    js 85f
    test r12, r12
    jz 70f                          # empty file: an empty database
    cmp r12, 100
    jb 86f
    cmp qword ptr [rbx + PG_HDRVALID], 0
    je 1f
    mov rax, qword ptr [rsp + 24]
    cmp rax, qword ptr [rbx + PG_HDR + 24]
    jne 1f
    mov rax, qword ptr [rsp + 32]
    cmp rax, qword ptr [rbx + PG_HDR + 32]
    je 80f                          # unchanged: the cache stays valid
1:  mov rdi, rbx                    # pages go; the schema stays when
    call pager_drop_pages           # the schema cookie (40) is the same,
    cmp qword ptr [rbx + PG_HDRVALID], 0    # else it is detached (statements
    je 11f                          # prepared on it may still use it)
    BE32 ecx, [rsp + 40]
    cmp rcx, qword ptr [rbx + PG_COOKIE]
    je 12f
11: mov rdi, rbx
    call _pager_detach_schema
12: mov qword ptr [rbx + PG_HDRVALID], 0
    # --- parse the header ---
    mov rdi, rsp
    LA rsi, l_magic
    mov edx, 16
    call _mem_eq
    test rax, rax
    jz 86f
    BE16 r8d, [rsp + 16]            # page size (1 = 65536); r8 kept below
    cmp r8d, 1
    jne 2f
    mov r8d, 0x10000
2:  lea eax, [r8 - 1]
    test eax, r8d
    jnz 86f
    cmp r8d, 512
    jb 86f
    cmp r8d, 0x10000
    ja 86f
    mov qword ptr [rbx + PG_PSIZE], r8
    movzx eax, byte ptr [rsp + 19]  # read version: 1 legacy, 2 WAL
    cmp eax, 2
    ja 86f
    je 87f
    movzx eax, byte ptr [rsp + 20]  # reserved bytes per page
    mov rcx, r8
    sub rcx, rax
    cmp rcx, 480
    jb 86f
    mov qword ptr [rbx + PG_USABLE], rcx
    cmp byte ptr [rsp + 21], 64     # payload fractions 64, 32, 32
    jne 86f
    cmp byte ptr [rsp + 22], 32
    jne 86f
    cmp byte ptr [rsp + 23], 32
    jne 86f
    # database size: the header's when valid, else from the file size
    mov rax, r13
    xor edx, edx
    div r8                          # rax = pages in the file
    BE32 ecx, [rsp + 28]
    BE32 edx, [rsp + 24]
    mov qword ptr [rbx + PG_CHANGE], rdx
    BE32 esi, [rsp + 92]
    test ecx, ecx
    jz 3f
    cmp edx, esi
    jne 3f
    cmp rcx, rax
    ja 88f                          # claims more pages than the file has
    mov rax, rcx
3:  mov qword ptr [rbx + PG_NPAGES], rax
    BE32 eax, [rsp + 32]
    mov qword ptr [rbx + PG_FREETRUNK], rax
    BE32 eax, [rsp + 36]
    mov qword ptr [rbx + PG_FREECOUNT], rax
    BE32 eax, [rsp + 40]
    mov qword ptr [rbx + PG_COOKIE], rax
    BE32 eax, [rsp + 44]
    mov qword ptr [rbx + PG_SFORMAT], rax
    cmp eax, 4
    ja 87f
    BE32 eax, [rsp + 52]
    mov qword ptr [rbx + PG_AUTOVAC], rax
    BE32 eax, [rsp + 56]
    mov qword ptr [rbx + PG_ENCODING], rax
    cmp eax, 1
    jbe 4f
    cmp eax, 3
    ja 86f
    mov eax, SQ_UTF16
    jmp 89f
4:  BE32 eax, [rsp + 60]
    mov qword ptr [rbx + PG_USERVER], rax
    BE32 eax, [rsp + 64]
    mov qword ptr [rbx + PG_INCRVAC], rax
    BE32 eax, [rsp + 68]
    mov qword ptr [rbx + PG_APPID], rax
    lea rdi, [rbx + PG_HDR]
    mov rsi, rsp
    mov edx, 100
    call _sq_copy
    mov qword ptr [rbx + PG_HDRVALID], 1
    mov rdi, rbx                    # the cache budget (cache_size / header 48)
    call _pager_cache_budget
80: mov eax, SQ_OK
    LEAVE

    # an empty file: no pages, nothing cached
70: mov rdi, rbx
    call pager_drop
    xor eax, eax
    mov qword ptr [rbx + PG_HDRVALID], rax
    mov qword ptr [rbx + PG_NPAGES], rax
    mov qword ptr [rbx + PG_CHANGE], rax
    mov qword ptr [rbx + PG_COOKIE], rax
    mov qword ptr [rbx + PG_SFORMAT], rax
    mov qword ptr [rbx + PG_FREETRUNK], rax
    mov qword ptr [rbx + PG_FREECOUNT], rax
    mov qword ptr [rbx + PG_AUTOVAC], rax
    mov rdi, rbx
    call _pager_cache_budget
    jmp 80b

85: mov eax, SQ_IOERR
    jmp 89f
86: mov eax, SQ_NOTADB
    jmp 89f
87: mov eax, SQ_UNSUPPORTED
    jmp 89f
88: mov eax, SQ_CORRUPT
89: mov r12, rax                    # failed after locking: unlock
    mov qword ptr [rbx + PG_HDRVALID], 0
    mov rdi, rbx
    call _pager_end_read
    mov rax, r12
90: LEAVE

# void _pager_end_read(pager) — releases every SQLite lock byte we hold;
# a no-op inside a write transaction (the write lock outlives statements)
FN _pager_end_read
    push rbx
    mov rbx, rdi
    cmp qword ptr [rbx + PG_TXN], 0
    jne 1f
    cmp qword ptr [rbx + PG_LOCK], 0
    je 1f
    mov esi, LOCK_NONE              # the inode table + fcntl (Os)
    call _os_unlock
1:  pop rbx
    ret

# void lru_unlink(pager, pce) — leaf
    .globl _pager_lru_unlink
_pager_lru_unlink:
lru_unlink:
    mov rax, qword ptr [rsi + PCE_PREV]
    mov rcx, qword ptr [rsi + PCE_NEXT]
    test rax, rax
    jz 1f
    mov qword ptr [rax + PCE_NEXT], rcx
    jmp 2f
1:  mov qword ptr [rdi + PG_LRU_HEAD], rcx
2:  test rcx, rcx
    jz 3f
    mov qword ptr [rcx + PCE_PREV], rax
    jmp 4f
3:  mov qword ptr [rdi + PG_LRU_TAIL], rax
4:  mov qword ptr [rsi + PCE_PREV], 0
    mov qword ptr [rsi + PCE_NEXT], 0
    ret

# void lru_push_head(pager, pce) — leaf
    .globl _pager_lru_push_head
_pager_lru_push_head:
lru_push_head:
    mov rax, qword ptr [rdi + PG_LRU_HEAD]
    mov qword ptr [rsi + PCE_PREV], 0
    mov qword ptr [rsi + PCE_NEXT], rax
    test rax, rax
    jz 1f
    mov qword ptr [rax + PCE_PREV], rsi
    jmp 2f
1:  mov qword ptr [rdi + PG_LRU_TAIL], rsi
2:  mov qword ptr [rdi + PG_LRU_HEAD], rsi
    ret

# void lru_push_tail(pager, pce) — leaf
    .globl _pager_lru_push_tail
_pager_lru_push_tail:
lru_push_tail:
    mov rax, qword ptr [rdi + PG_LRU_TAIL]
    mov qword ptr [rsi + PCE_NEXT], 0
    mov qword ptr [rsi + PCE_PREV], rax
    test rax, rax
    jz 1f
    mov qword ptr [rax + PCE_NEXT], rsi
    jmp 2f
1:  mov qword ptr [rdi + PG_LRU_HEAD], rsi
2:  mov qword ptr [rdi + PG_LRU_TAIL], rsi
    ret

# void hash_remove(pager, pce) — leaf; no-op when it is not hashed
    .globl _pager_hash_remove
_pager_hash_remove:
hash_remove:
    mov eax, dword ptr [rsi + PCE_PGNO]
    and eax, (PG_HASH_N - 1)
    lea rax, [rdi + rax * 8 + PG_HASH]  # rax = address of the link
1:  mov rcx, qword ptr [rax]
    test rcx, rcx
    jz 3f
    cmp rcx, rsi
    je 2f
    lea rax, [rcx + PCE_HNEXT]
    jmp 1b
2:  mov rdx, qword ptr [rsi + PCE_HNEXT]
    mov qword ptr [rax], rdx
    mov qword ptr [rsi + PCE_HNEXT], 0
3:  ret

# n _pager_cache_size(pager) — leaf: PRAGMA cache_size as it reads: the
# value set on this connection, else |header offset 48| when nonzero (the
# "suggested cache size"), else DB_CACHE_SIZE (default -2000)
FN _pager_cache_size
    cmp qword ptr [rdi + PG_CACHESET], 0
    je 1f
    mov rax, qword ptr [rdi + PG_CACHESZ]
    ret
1:  cmp qword ptr [rdi + PG_HDRVALID], 0
    je 2f
    BE32 eax, [rdi + PG_HDR + 48]
    movsxd rax, eax
    mov rcx, rax
    neg rcx
    cmovns rax, rcx                 # |n|
    test rax, rax
    jz 2f
    ret
2:  LDG rax, _mem_cache_size
    ret

# void _pager_cache_budget(pager) — PG_MAXCACHE from the cache size:
# n >= 0 pages, n < 0 -n KiB of page buffers; never below PG_CACHE_MIN
# (the pages one b-tree operation may hold)
FN _pager_cache_budget
    push rbx
    mov rbx, rdi
    call _pager_cache_size
    test rax, rax
    jns 1f
    neg rax
    shl rax, 10
    xor edx, edx
    div qword ptr [rbx + PG_PSIZE]
1:  mov ecx, PG_CACHE_MIN
    cmp rax, rcx
    cmovb rax, rcx
    mov qword ptr [rbx + PG_MAXCACHE], rax
    pop rbx
    ret

# pce|0 _pager_lookup(pager, pgno) — leaf: the cache entry of a page
FN _pager_lookup
    mov eax, esi
    and eax, (PG_HASH_N - 1)
    mov rax, qword ptr [rdi + rax * 8 + PG_HASH]
1:  test rax, rax
    jz 2f
    cmp qword ptr [rax + PCE_PGNO], rsi
    je 2f
    mov rax, qword ptr [rax + PCE_HNEXT]
    jmp 1b
2:  ret

# (page, err, pce) _pager_get(pager, pgno) — rcx = the cache entry (internal)
#   rbx pager, r12 pgno, r13 entry, r14 1 = may allocate past PG_MAXCACHE
FN _pager_get
    ENTER
    mov rbx, rdi
    mov r12, rsi
    xor r14d, r14d
    test r12, r12
    jz 90f
    cmp r12, qword ptr [rbx + PG_NPAGES]
    ja 90f
    mov eax, r12d
    and eax, (PG_HASH_N - 1)
    mov r13, qword ptr [rbx + rax * 8 + PG_HASH]
1:  test r13, r13
    jz 10f
    cmp qword ptr [r13 + PCE_PGNO], r12
    je 2f
    mov r13, qword ptr [r13 + PCE_HNEXT]
    jmp 1b
2:  inc qword ptr [rbx + PG_HITS]   # hit: most recently used
    test byte ptr [r13 + PCE_FLAGS], 1
    jnz 3f                          # dirty: pinned, not on the LRU list
    cmp qword ptr [rbx + PG_LRU_HEAD], r13
    je 3f
    mov rdi, rbx
    mov rsi, r13
    call lru_unlink
    mov rdi, rbx
    mov rsi, r13
    call lru_push_head
3:  mov rax, qword ptr [rbx + PG_EPOCH]  # in use by this operation: not spilled
    mov qword ptr [r13 + PCE_EPOCH], rax
    mov rax, qword ptr [r13 + PCE_DATA]
    mov edx, SQ_OK
    mov rcx, r13
    LEAVE

10: inc qword ptr [rbx + PG_MISSES]
    mov rax, qword ptr [rbx + PG_NCACHED]
    cmp rax, qword ptr [rbx + PG_MAXCACHE]
    jae 12f
10: mov edi, PCE_SIZE               # a new entry
    call _heap_alloc
    test rax, rax
    jz 12f
    mov r13, rax
    mov rdi, qword ptr [rbx + PG_PSIZE]
    call _heap_alloc
    test rax, rax
    jz 11f
    mov qword ptr [r13 + PCE_DATA], rax
    inc qword ptr [rbx + PG_NCACHED]
    jmp 13f
11: mov rdi, r13
    call _heap_free
12: mov r13, qword ptr [rbx + PG_LRU_TAIL]  # evict the least recently used
    test r13, r13
    jnz 121f
    test r14, r14
    jnz 91f
    mov r14d, 1                     # every page is dirty: spill the ones
    mov rdi, rbx                    # earlier operations left (journal
    call _pager_spill               # synced, written to the db: clean)
    test rax, rax
    jnz 12b
    jmp 10b                         # nothing to spill: grow the cache
121: mov rdi, rbx
    mov rsi, r13
    call lru_unlink
    mov rdi, rbx
    mov rsi, r13
    call hash_remove
13: mov qword ptr [r13 + PCE_PGNO], 0
    mov qword ptr [r13 + PCE_FLAGS], 0
    mov qword ptr [r13 + PCE_SPID], 0
    mov rdi, qword ptr [rbx + PG_FD]
    mov rsi, qword ptr [r13 + PCE_DATA]
    mov rdx, qword ptr [rbx + PG_PSIZE]
    lea rcx, [r12 - 1]
    imul rcx, rdx
    call _sys_pread
    test rax, rax
    js 20f
    mov rdx, qword ptr [rbx + PG_PSIZE] # a short read reads as zeros
    mov rsi, qword ptr [r13 + PCE_DATA]
14: cmp rax, rdx
    jae 15f
    mov byte ptr [rsi + rax], 0
    inc rax
    jmp 14b
15: mov qword ptr [r13 + PCE_PGNO], r12
    mov rax, qword ptr [rbx + PG_EPOCH]
    mov qword ptr [r13 + PCE_EPOCH], rax
    mov eax, r12d
    and eax, (PG_HASH_N - 1)
    lea rax, [rbx + rax * 8 + PG_HASH]
    mov rcx, qword ptr [rax]
    mov qword ptr [r13 + PCE_HNEXT], rcx
    mov qword ptr [rax], r13
    mov rdi, rbx
    mov rsi, r13
    call lru_push_head
    mov rax, qword ptr [r13 + PCE_DATA]
    mov edx, SQ_OK
    mov rcx, r13
    LEAVE
20: mov rdi, rbx                    # read error: the entry is free again
    mov rsi, r13
    call lru_push_tail
    xor eax, eax
    mov edx, SQ_IOERR
    LEAVE
90: xor eax, eax
    mov edx, SQ_CORRUPT
    LEAVE
91: xor eax, eax
    mov edx, SQ_NOMEM
    LEAVE
