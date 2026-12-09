// ============================================================================
//  mem.inc — the memory manager's shared layouts and constants
//  (framework/Support/{Chunks,Memory,Heap}.<arch>.s). Contract:
//  framework/View/ENGINE.md, "Memory". Pure data: no instructions,
//  line-start // comments only.
// ============================================================================

// --- the chunk pool (Support/Chunks) ------------------------------------------
.equ MEM_CHUNK,      0x10000    /* 64 KiB: the granularity of every run */
.equ MEM_CHUNK_MASK, 0xffff
.equ MEM_HDRPAGE,    0x4000     /* a free run keeps its first 16 KiB committed (its header; Darwin's page size) */
.equ MEM_WARM_MAX,   0x400000   /* freed runs kept committed for reuse (no madvise) up to 4 MiB */
.equ MEM_RESV_MAX,   0x1000000000 /* never reserve more than 64 GiB of address space at once */
.equ MEM_RESV_MIN,   0x1000000  /* below 16 MiB: no region, every run is its own mmap */
.equ MEM_UNLIMITED,  0x4000000000000000 /* MEMORY_LIMIT=-1 */
.equ MEM_MIN_LIMIT,  0x200000   /* MEMORY_LIMIT is at least 2 MiB */
.equ MEM_DEF_LIMIT,  0x20000000 /* 512 MiB */
.equ MEM_DEF_ITEM,   0x1000000  /* 16 MiB */
.equ MEM_DEF_REQ,    0x8000000  /* MEMORY_REQUEST_LIMIT: 128 MiB, PHP's default memory_limit */
.equ MEM_DEF_CACHE,  -2000      /* DB_CACHE_SIZE: SQLite's SQLITE_DEFAULT_CACHE_SIZE (KiB when negative) */

// _chunk_alloc failure reasons (x1)
.equ MEM_OK,         0
.equ MEM_E_LIMIT,    1          /* MEMORY_LIMIT would be exceeded */
.equ MEM_E_OS,       2          /* the kernel refused (mmap failed) */
.equ MEM_E_ITEM,     3          /* one allocation larger than MEMORY_ITEM_MAX (arena / heap) */
.equ MEM_E_REQ,      4          /* the request's arena would pass MEMORY_REQUEST_LIMIT */

// _mem_pool (global, shared by every thread; MP_LOCK guards the lists)
.equ MP_LOCK,      0            /* u32 lock word: 0 free, 1 held (2 = held + waiters: phase T's futex) */
.equ MP_BASE,      8            /* the reserved region [base, end) */
.equ MP_END,       16
.equ MP_BUMP,      24           /* next never-used address of the region */
.equ MP_COLD,      32           /* free runs given back with madvise: address-ordered, coalesced */
.equ MP_WARM,      40           /* free runs still committed: LIFO, not coalesced */
.equ MP_WARMB,     48           /* bytes on the warm list */
.equ MP_LIVE,      56           /* bytes in live runs (checked against MEMORY_LIMIT) */
.equ MP_PEAK,      64           /* the most MP_LIVE ever was */
.equ MP_INIT,      72           /* 1 once _mem_boot ran */
.equ MP_RESV,      80           /* bytes of address space reserved for the region */
.equ MP_NMADV,     88           /* madvise calls (atomic counter; tests read it) */
.equ MP_RELEASED,  96           /* bytes given back with madvise (atomic counter) */
.equ MP_NMAP,      104          /* extra mmaps beyond the region (atomic counter) */
.equ MP_COLDB,     112          /* bytes on the cold list */
.equ MP_SIZE,      128

// a free run's header (its first 16 bytes; MEM_HDRPAGE stays committed)
.equ FR_SIZE,      0
.equ FR_NEXT,      8

// --- the request arena (Support/Memory): one per thread in phase T -------------
.equ ARN_PTR,      0            /* bump pointer in the current block */
.equ ARN_END,      8            /* end of the current block */
.equ ARN_CUR,      16           /* the current block */
.equ ARN_FIRST,    24           /* the first block: kept across resets (ARENA_KEEP) */
.equ ARN_JMP,      32           /* MEMJMP* of the active _mem_catch, 0 = none */
.equ ARN_NOTHROW,  40           /* > 0: failures return 0 even under a catch (SQL engine) */
.equ ARN_BYTES,    48           /* bytes in blocks (first included) */
.equ ARN_ERR,      56           /* MEM_E_* of the last failed allocation */
.equ ARN_ENGINE,   64           /* 1 while _sql_alloc allocates: SQLite's own memory, outside MEMORY_REQUEST_LIMIT (as PHP's memory_limit) */
.equ ARN_EBYTES,   72           /* bytes in blocks taken for the engine (not counted against MEMORY_REQUEST_LIMIT; first block excluded) */
.equ ARN_SIZE,     80           /* at most 128: thread.inc's TC_ARENA..TC_V */
.equ ARENA_KEEP,   0x100000     /* the first block: 1 MiB, never returned */
.equ ARENA_BLOCK,  0x100000     /* later blocks: 1 MiB (or one allocation's own run) */
.equ ARENA_BIG,    0x40000      /* an allocation above 256 KiB gets its own run */
.equ ARENA_HDR,    32           /* block header: [next, size, -, -] */

// _mem_catch's buffer: x19..x30, sp, d8..d15
.equ MEMJMP_SIZE,  176
