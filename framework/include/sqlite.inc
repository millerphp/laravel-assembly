// ============================================================================
//  sqlite.inc — the native SQLite storage layer's shared layouts and codes
//  (framework/Database/Sqlite/*). Contract: framework/View/ENGINE.md,
//  "SQLite storage". Pure data: no instructions, line-start // comments only.
// ============================================================================

// --- result codes (SQLite's primary result codes, plus our own >= 0x100) ----
.equ SQ_OK,          0
.equ SQ_ERROR,       1
.equ SQ_BUSY,        5      /* "database is locked" */
.equ SQ_NOMEM,       7
.equ SQ_READONLY,    8
.equ SQ_IOERR,       10     /* "disk I/O error" */
.equ SQ_CORRUPT,     11     /* "database disk image is malformed" */
.equ SQ_CANTOPEN,    14     /* "unable to open database file" */
.equ SQ_MISUSE,      21
.equ SQ_NOTADB,      26     /* "file is not a database" */
.equ SQ_UNSUPPORTED, 0x101  /* "unsupported file format" (schema format > 4, WAL, ...) */
.equ SQ_UTF16,       0x102  /* "UTF-16 databases are not supported" */
.equ SQ_FULL,        13     /* "database or disk is full" (D4: no free rowid / page) */
.equ SQ_TOOBIG,      18     /* M: "string or blob too big" (one value above MEMORY_ITEM_MAX) */
.equ SQ_AUTOVAC,     0x103  /* D4: "writing auto_vacuum databases is not supported" */

// --- SQLite's POSIX lock bytes (os_unix.c), shared with the real sqlite3 ----
.equ SQ_PENDING_BYTE,  0x40000000
.equ SQ_RESERVED_BYTE, 0x40000001
.equ SQ_SHARED_FIRST,  0x40000002
.equ SQ_SHARED_SIZE,   510

// lock levels (PG_LOCK)
.equ LOCK_NONE,      0
.equ LOCK_SHARED,    1
.equ LOCK_RESERVED,  2      /* D4 */
.equ LOCK_PENDING,   3      /* D4 */
.equ LOCK_EXCLUSIVE, 4      /* D4 */

// --- PAGER (persistent heap) --------------------------------------------------
.equ PG_FD,        0
.equ PG_PSIZE,     8        /* page size in bytes (512 .. 65536) */
.equ PG_USABLE,    16       /* page size - reserved bytes per page */
.equ PG_NPAGES,    24       /* database size in pages */
.equ PG_LOCK,      32       /* LOCK_* */
.equ PG_FLAGS,     40       /* PGF_* */
.equ PG_CHANGE,    48       /* file change counter (header offset 24) */
.equ PG_COOKIE,    56       /* schema cookie (40) */
.equ PG_SFORMAT,   64       /* schema format number (44): 0 .. 4 */
.equ PG_ENCODING,  72       /* text encoding (56): 0 (empty db) or 1 = UTF-8 */
.equ PG_FREETRUNK, 80       /* first freelist trunk page (32) */
.equ PG_FREECOUNT, 88       /* freelist pages (36) */
.equ PG_AUTOVAC,   96       /* largest root b-tree page (52); nonzero = auto_vacuum, ptrmap pages exist */
.equ PG_INCRVAC,   104      /* incremental-vacuum flag (64) */
.equ PG_USERVER,   112      /* user_version (60) */
.equ PG_APPID,     120      /* application_id (68) */
.equ PG_SCHEMA,    128      /* cached SCHEMA*, or 0 */
.equ PG_NCACHED,   136      /* cache entries allocated */
.equ PG_MAXCACHE,  144      /* cache entries allowed */
.equ PG_LRU_HEAD,  152      /* most recently used PCE */
.equ PG_LRU_TAIL,  160      /* least recently used PCE (evicted first) */
.equ PG_HITS,      168
.equ PG_MISSES,    176
.equ PG_HDR,       184      /* the 100-byte database header of the cached state */
.equ PG_HDRVALID,  288      /* 1 when PG_HDR / the cache match the file */
.equ PG_HASH,      296      /* PG_HASH_N bucket heads (PCE*) */
.equ PG_HASH_N,    256
// --- D4: write transactions (ENGINE.md "SQLite storage — write API (D4)") ---
.equ PG_PATH,      2344     /* heap cstr: the database path */
.equ PG_JPATH,     2352     /* heap cstr: path + "-journal" */
.equ PG_JFD,       2360     /* journal fd, -1 = not open */
.equ PG_TXN,       2368     /* 1 inside a write transaction (_pager_begin_write .. commit/rollback) */
.equ PG_ORIGNP,    2376     /* database size in pages when the transaction began */
.equ PG_JNREC,     2384     /* page records in the journal */
.equ PG_JOFF,      2392     /* journal offset of the next record */
.equ PG_NONCE,     2400     /* journal checksum initializer */
.equ PG_DIRTY,     2408     /* dirty PCE list (PCE_DNEXT); dirty pages are never evicted */
.equ PG_NDIRTY,    2416
.equ PG_NSAVE,     2424     /* open savepoints */
.equ PG_SAVES,     2432     /* heap array of SP_SIZE savepoint records */
.equ PG_SPCAP,     2440     /* its capacity (records) */
.equ PG_SPSEQ,     2448     /* savepoint id counter */
.equ PG_FAULT,     2456     /* DB_FAULT point (FAULT_*), 0 = none */
.equ PG_SCHEMA_OLD, 2464    /* the schema replaced by the last _pager_bump_schema_cookie (freed later) */
.equ PG_RWFD,      2472     /* 1: a read-only pager reopened O_RDWR to roll back a hot journal */
.equ PG_JBUF,      2480     /* heap: one journal record (4 + page + 4) */
/* phase M: the cache budget (PRAGMA cache_size) and dirty-page spill */
.equ PG_CACHESZ,   2488     /* PRAGMA cache_size as set on this connection */
.equ PG_CACHESET,  2496     /* 1 once PRAGMA cache_size was set (else DB_CACHE_SIZE / header 48) */
.equ PG_EPOCH,     2504     /* bumped by every b-tree write operation (PCE_EPOCH: last use) */
.equ PG_JBITS,     2512     /* heap bitmap: pages <= PG_ORIGNP already in the journal */
.equ PG_SPILLED,   2520     /* 1 after a spill in this transaction (EXCLUSIVE, db written) */
.equ PG_NSPILL,    2528     /* pages spilled (statistics, MEMORY_DEBUG) */
/* phase T: threads (Os.<arch>.s; ENGINE.md "SQL engine — threads") */
.equ PG_INODE,     2536     /* INODE* shared by every pager of this file in the process */
.equ PG_BUSYTO,    2544     /* busy timeout in ms (0 = SQ_BUSY at once; _sql_open: 60000 as PDO) */
.equ PG_SIZE,      2552

// INODE (persistent heap, one per (st_dev, st_ino), list _sq_inodes): SQLite's
// unixInodeInfo. IN_MUTEX guards the rest; the list itself _sq_inodes_mtx.
.equ IN_MUTEX,     0        /* _mutex_lock word */
.equ IN_DEV,       8
.equ IN_INO,       16
.equ IN_NREF,      24       /* pagers attached */
.equ IN_NSHARED,   32       /* pagers of this process holding SHARED or more */
.equ IN_LEVEL,     40       /* the process-wide LOCK_* (what the fcntl locks say) */
.equ IN_NLOCK,     48       /* pagers holding any lock (fds are closed only at 0) */
.equ IN_UNUSED,    56       /* heap list [next, fd] of descriptors whose close is deferred */
.equ IN_NEXT,      64
.equ IN_SIZE,      72

.equ PGF_READWRITE, 1       /* open O_RDWR (D4); default read-only */
.equ PGF_CREATE,    2       /* with PGF_READWRITE: create the file when missing (O_CREAT, 0644) */

// savepoint record (PG_SAVES[i])
.equ SP_ID,     0           /* unique id (PG_SPSEQ) */
.equ SP_NPAGES, 8           /* PG_NPAGES when it was opened */
.equ SP_RECS,   16          /* heap array of [pgno, page copy*] (16 bytes each) */
.equ SP_NREC,   24
.equ SP_CAP,    32
.equ SP_SIZE,   40

// DB_FAULT points (crash oracle): the process _exits with 77 there
.equ FAULT_NONE,            0
.equ FAULT_JOURNAL_WRITE,   1   /* "after-journal-write": records written, not synced (nRec 0) */
.equ FAULT_JOURNAL_SYNC,    2   /* "after-journal-sync": journal complete and synced, db untouched */
.equ FAULT_MID_DB_WRITE,    3   /* "mid-db-write": about half the pages written to the db */
.equ FAULT_BEFORE_JDELETE,  4   /* "before-journal-delete": db written + synced, journal still there */
.equ FAULT_AFTER_COMMIT,    5   /* "after-commit": journal deleted (committed), locks still held */
.equ FAULT_AFTER_SPILL,     6   /* "after-spill": a cache spill wrote dirty pages to the db mid-transaction */

.equ PG_CACHE_BYTES, 0x400000  /* (pre-M x86 only) page cache budget: 4 MiB of page buffers */
.equ PG_CACHE_MIN,   16        /* the smallest cache, whatever cache_size says */
.equ PG_CACHE_MAX,   1024      /* (pre-M x86 only) */

// cache entry (PCE), persistent heap
.equ PCE_PGNO,  0
.equ PCE_DATA,  8           /* page buffer, PG_PSIZE bytes */
.equ PCE_PREV,  16          /* towards the LRU head */
.equ PCE_NEXT,  24          /* towards the LRU tail */
.equ PCE_HNEXT, 32          /* hash chain */
.equ PCE_FLAGS, 40          /* PCEF_* */
.equ PCE_DNEXT, 48          /* D4: next on the pager's dirty list */
.equ PCE_SPID,  56          /* D4: id of the newest savepoint holding a copy of this page */
.equ PCE_EPOCH, 64          /* M: PG_EPOCH when last used (spill skips the current one) */
.equ PCE_SIZE,  72

.equ PCEF_DIRTY,     1      /* modified in this transaction: pinned (not on the LRU list) */
.equ PCEF_JOURNALED, 2      /* original content is in the journal (M: PG_JBITS decides) */

// --- b-tree pages --------------------------------------------------------------
.equ BTP_INTERIOR_INDEX, 2
.equ BTP_INTERIOR_TABLE, 5
.equ BTP_LEAF_INDEX,     10
.equ BTP_LEAF_TABLE,     13

.equ BT_ANY,   0            /* cursor kinds (CUR_KIND) */
.equ BT_TABLE, 1            /* rowid table: int64 keys, data in the leaves */
.equ BT_INDEX, 2            /* index / WITHOUT ROWID table: record keys */

.equ BT_MAX_DEPTH, 20       /* as SQLite's BTCURSOR_MAX_DEPTH */

// --- CURSOR (caller memory, CUR_SIZE bytes) -----------------------------------
.equ CUR_PAGER,  0
.equ CUR_ROOT,   8
.equ CUR_KIND,   16         /* BT_TABLE | BT_INDEX (BT_ANY: taken from the root page) */
.equ CUR_STATE,  24         /* 1 = on an entry, 0 = invalid / at eof */
.equ CUR_DEPTH,  32         /* current level (index into CUR_STACK), -1 = none */
.equ CUR_ROWID,  40         /* table cursors: the current rowid */
.equ CUR_PLEN,   48         /* payload size of the current entry */
.equ CUR_PLOCAL, 56         /* bytes of it stored on the b-tree page */
.equ CUR_POFF,   64         /* offset of the local payload in the page */
.equ CUR_POVFL,  72         /* first overflow page, 0 = none */
.equ CUR_CELLPG, 80         /* page holding the current cell */
.equ CUR_STACK,  88         /* BT_MAX_DEPTH levels of CL_SIZE */
.equ CUR_SIZE,   (88 + 20 * 16)

// one level of the cursor stack
.equ CL_PGNO,  0            /* u32 */
.equ CL_IDX,   4            /* u32: cell index (leaf), child index (interior) */
.equ CL_N,     8            /* u32: cells on the page */
.equ CL_TYPE,  12           /* u32: BTP_* */
.equ CL_SIZE,  16

// --- KEYINFO (caller memory): how index keys compare ----------------------------
//  quad n, then n columns of [collation fn | 0 = BINARY, flags]; columns past
//  n compare BINARY ascending (the trailing rowid of an index on a rowid table).
//  A collation is  int fn(p1, l1, p2, l2) -> -1 / 0 / 1.
.equ KI_N,     0
.equ KI_COLS,  8
.equ KIC_COLL, 0
.equ KIC_FLAGS, 8
.equ KIC_SIZE, 16
.equ KIF_DESC, 1

// --- SCHEMA (persistent heap) ------------------------------------------------------
.equ SCH_COUNT,   0
.equ SCH_ENTRIES, 8         /* SE_SIZE entries, sqlite_schema (rowid) order */
.equ SCH_CAP,     16
.equ SCH_COOKIE,  24
.equ SCH_SIZE,    32

// one sqlite_schema row; the strings live in the persistent heap (SE_MEM)
.equ SE_TYPE,    0          /* "table" | "index" | "view" | "trigger" */
.equ SE_TYPELEN, 8
.equ SE_NAME,    16
.equ SE_NAMELEN, 24
.equ SE_TBL,     32         /* tbl_name */
.equ SE_TBLLEN,  40
.equ SE_ROOT,    48         /* rootpage, 0 for views / triggers */
.equ SE_SQL,     56         /* 0 when sql IS NULL (automatic indexes) */
.equ SE_SQLLEN,  64
.equ SE_ROWID,   72         /* rowid of the row in sqlite_schema */
.equ SE_KIND,    80         /* SEK_* */
.equ SE_FLAGS,   88         /* SEF_* */
.equ SE_MEM,     96         /* heap block holding the strings */
.equ SE_SIZE,    104

.equ SEK_OTHER,   0
.equ SEK_TABLE,   1
.equ SEK_INDEX,   2
.equ SEK_VIEW,    3
.equ SEK_TRIGGER, 4

.equ SEF_WITHOUT_ROWID, 1   /* a table whose root page is an index b-tree */

// --- D4: record encoding flags (_rec_encode) -------------------------------------
.equ REC_FMT4, 1            /* integers 0 / 1 as serial types 8 / 9 (schema format >= 4) */

// =============================================================================
//  SQL engine (D3) — contract: framework/View/ENGINE.md, "SQL engine"
// =============================================================================
.equ SQ_INTERRUPT, 9        /* "interrupted" (runaway query guard) */
.equ SQ_RANGE,     25       /* bind index out of range */
.equ SQ_ROW,       100
.equ SQ_DONE,      101

// --- column / cast affinities (SQLite's letters) -----------------------------
.equ AFF_NONE,    0x40      /* no affinity: expressions */
.equ AFF_BLOB,    0x41
.equ AFF_TEXT,    0x42
.equ AFF_NUMERIC, 0x43
.equ AFF_INTEGER, 0x44
.equ AFF_REAL,    0x45

// --- function context (one per statement, passed as ctx) ----------------------
.equ CTX_ERR,     0         /* error message cstr, 0 = none */
.equ CTX_ERRCODE, 8         /* SQ_* code of the error (default SQ_ERROR) */
.equ CTX_DB,      16        /* DB* */
.equ CTX_NOW,     24        /* statement time, unix microseconds; 0 = not yet taken (_sql_now) */
.equ CTX_COLL,    32        /* collation fn of the current call, 0 = BINARY */
.equ CTX_FUNC,    40        /* SF entry of the current call */
.equ CTX_STEPS,   48        /* runaway guard counter */
.equ CTX_SIZE,    64

// --- ROWSET: a materialized list of rows (subqueries, CTEs, sorter, TVFs) -----
.equ RS_N,     0            /* rows */
.equ RS_CAP,   8
.equ RS_ROWS,  16           /* slots** : RS_N row pointers, each RS_NCOL slots */
.equ RS_NCOL,  24
.equ RS_SIZE,  32

// --- SQL function table (framework/Database/Sqlite/functions.s) ----------------
.equ SF_NAME,  0            /* lower-case cstr */
.equ SF_NARGS, 8            /* -1 = any */
.equ SF_FLAGS, 16           /* SFF_* */
.equ SF_FUNC,  24           /* (t,a,b) fn(argv, argc, ctx) */
.equ SF_STEP,  32           /* x0 step(state, argv, argc, ctx): 1 = row selected (min/max) */
.equ SF_FINAL, 40           /* (t,a,b) final(state, ctx) */
.equ SF_STATE, 48           /* aggregate state bytes (zeroed per group / frame) */
.equ SF_SIZE,  56

.equ SFF_DET,    1          /* deterministic */
.equ SFF_AGG,    2          /* aggregate */
.equ SFF_WINDOW, 4          /* aggregate usable with OVER */
.equ SFF_COLL,   8          /* uses the call's collation (CTX_COLL) */
.equ SFF_SUBTYPE, 16        /* reads its arguments' subtypes (SQLITE_SUBTYPE): gets V_JSON
                               arguments, also as a window function */
.equ SFF_PASS,   32         /* may return an argument as is (sqlite3_result_value): scalar —
                               the result keeps that argument's subtype; aggregate (min/max)
                               — gets V_JSON arguments outside windows, returns its pick */

// --- value subtypes (SQL engine only; never seen outside it) -------------------
// SQLite's sqlite3_result_subtype 'J' rides in the type word: a V_STR with
// the JSON subtype is V_JSON. Only _sql_eval_st, the argv of SFF_SUBTYPE /
// SFF_PASS calls and the rows / values listed in ENGINE.md ("JSON subtype")
// carry it; _sql_eval and _sql_column always give a plain V_STR.
.equ VF_JSON, 0x100
.equ V_JSON,  (V_STR | VF_JSON)

// table-valued functions: name cstr, min args, max args, handler, columns cstr
.equ TVF_NAME, 0
.equ TVF_MIN,  8
.equ TVF_MAX,  16
.equ TVF_FUNC, 24           /* ROWSET* fn(argv, argc, ctx) */
.equ TVF_COLS, 32           /* "a,b,c" */
.equ TVF_SIZE, 40

.macro SQL_FUNCTIONS_BEGIN
    SECTION_CONST
    .p2align 3
    .globl _sql_functions
_sql_functions:
    SECTION_TEXT
.endm

.macro SQL_FUNCTION name, nargs, flags, handler, step=0, final=0, state=0
    SECTION_CSTRING
l_sqf_\@: .asciz "\name"
    SECTION_CONST
    .quad l_sqf_\@, \nargs, \flags, \handler, \step, \final, \state
    SECTION_TEXT
.endm

.macro SQL_FUNCTIONS_END
    SECTION_CONST
    .quad 0, 0, 0, 0, 0, 0, 0
    SECTION_TEXT
.endm

.macro SQL_TVFS_BEGIN
    SECTION_CONST
    .p2align 3
    .globl _sql_tvfs
_sql_tvfs:
    SECTION_TEXT
.endm

.macro SQL_TVF name, minargs, maxargs, handler, cols
    SECTION_CSTRING
l_sqt_\@: .asciz "\name"
l_sqc_\@: .asciz "\cols"
    SECTION_CONST
    .quad l_sqt_\@, \minargs, \maxargs, \handler, l_sqc_\@
    SECTION_TEXT
.endm

.macro SQL_TVFS_END
    SECTION_CONST
    .quad 0, 0, 0, 0, 0
    SECTION_TEXT
.endm
