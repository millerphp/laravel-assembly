# Database layer (Eloquent + native SQLite) — progress

Plan: `/home/ccmiller/.claude/plans/reactive-dancing-rose.md` (phases D0–D10). The user does all commits.
Method: arm64 first → oracle-checked → frozen snapshot in `.wip/` → x86-64 port → `tests/diff.sh` identical.

## Status

| Phase | Scope | arm64 | x86-64 |
|---|---|---|---|
| D0 | file syscalls, persistent heap, console commands, `tests/db/` oracles | done | done (diff.sh 90/90) |
| D1 | floats (`V_FLOAT`, PHP-exact formatting/parsing; musl libm) | done (Blade 36/36; PHP harness 100% incl. `**`; Libm bit-exact vs PHP, ≥500k cases/function) | done (Blade 36/36 incl. d1-math, smoke 72/72; float harness 100% incl. `**`; `Libm.x86_64.s` bit-exact vs PHP and the musl oracle, ≥500k cases/function; NaN bits identical to arm64 and PHP) |
| D2 | SQLite storage, read side | done (dump oracle 11/11, robust 13/13) | done (db 28/28 + 4 pending; diff.sh 92/92 at D1+D2) |
| D3 | SQL engine, read side | done: part A (engine) — sql oracle 21/21 cases + 2 pending (write statements: `basic`, `fn-core`), Blade 36/36, smoke 72/72, dump/robust green, darwin assembles + links; part B (function library) see below | done (db 54/54 + 2 pending, Blade 36/36, smoke 72/72; diff.sh 93/93 identical) |
| D4 | writes, journal, DDL, constraints | in progress — part A (storage writes: pager transactions, rollback journal, savepoints, hot-journal recovery, b-tree insert/delete/balance, create/drop/clear, `_rec_encode`) done: btw 5/5 + crash 6/6 oracle cases, ~2.5k random multi-round scripts at page sizes 512–65536 interleaved with real-sqlite3 writes (integrity_check, content, file size, `db:dump --check` all clean), 600 random fault-injected crashes recovered by sqlite3 / by us, sqlite3-left hot journals rolled back by us, lock interplay with a live sqlite3; db 73/73, Blade 36/36, smoke 72/72, darwin assembles. Part B (SQL writes) done: INSERT/UPDATE/DELETE (all conflict modes, upsert, RETURNING, UPDATE FROM, AUTOINCREMENT), constraints, indexes (partial / expression), foreign keys, triggers, CREATE/DROP/ALTER, transactions + savepoints, write PRAGMAs; db 76/76 (new sql cases `ddl-create`, `ddl-alter`, `dml-insert`, `dml-update`, `txn`, `triggers`, `fkeys` with `-- check: state` dumps + integrity_check; `basic`, `fn-core` no longer pending), Blade 36/36, smoke 72/72, darwin llvm-mc assembles every touched file | done (db 76/76, Blade 36/36, smoke 72/72; btw/crash fuzz green; diff.sh 93/93 identical) |
| M | memory manager (user-approved 2026-12-09): reserve-once/commit-on-growth chunk allocator; arena + heap + page cache on it with budgets; `MEMORY_LIMIT` (default 512M, total), `MEMORY_ITEM_MAX` (default 16M, one allocation), `DB_CACHE_SIZE` (page-cache budget, = `PRAGMA cache_size`); PHP-exact "Allowed memory size …" fatal / SQLite "string or blob too big" / "out of memory"; dirty-page spill (from D11) | done: chunk pool (reserve once, 64 KiB runs, warm/cold lists, madvise on free, spinlock + atomics), growable arena (1 MiB first block kept, chained blocks, same fast path), heap on chunks (large blocks = own runs), budgets from `.env` with K/M/G, PHP-exact fatal in HTTP / view:render / tinker, SQLite TOOBIG (18) / NOMEM (7), `PRAGMA cache_size` (per connection), dirty-page spill (journal sync + nRec, written early, rollback / savepoint / commit-truncate exact, `after-spill` fault point), fixed caps converted (list below); db 84/84 (new `sql:m-big-values`, `sql:m-spill`, `robust:memory`, `crash:spill-*` ×5), Blade 39/39 (new `m-limit-item`, `m-limit-total` vs PHP's real `memory_limit`, `m-big-page` 8.6 MB page), smoke 72/72, `__selftest` ok; whole db suite green with `DB_CACHE_SIZE=10` (except `m-spill`'s default read-back); crash fuzz `--spill` 137/140 (the 3 failures fail identically without spill: no-op transactions), btw fuzz `--spill --interop` 64/64; darwin: all 79 arm64 files assemble, ld64.lld links (only libSystem undefined) | done (db 84/84, Blade 39/39, smoke 72/72; spill fuzz green; diff.sh 96/96 identical) |
| T | real threads (user, 2026-12-09): thread pool with `MIN_THREADS` / `TARGET_THREADS` / `MAX_THREADS` (burstable); per-thread context for all request/engine state; thread-safe heap + page cache; in-process SQLite lock table (fcntl locks are per process); `busy_timeout` waits | done — T1 (runtime) done: thread context (`thread.inc`, TPIDR_EL0 on Linux, sp-masked stack region on Darwin), `Support/Sync` (futex / os_unfair_lock mutex, atomics, `_tc_exit_hook`), raw-clone / pthread workers with guard pages, burstable pool + supervisor + graceful SIGINT/SIGTERM (`Foundation/Threads`), every request-path global moved per thread or locked (audit below); smoke 72/72 (default pool and `THREADS=1`), Blade 39/39, db 84/84, new `tests/threads.sh` 15/15 under qemu (2000 concurrent GETs byte-identical to a single-threaded run, 40 concurrent session users, burst to MAX and shrink to TARGET/MIN, graceful shutdown; `ab`: `GET /` 4.0k → 19.4k req/s, `/blade` 0.66k → 3.6k req/s, 1 thread vs 18), darwin assembles + links; T2 (database) done: every SQL-engine global in a per-thread block (`TC_SQL`, audit below), one connection per thread, in-process inode lock table with deferred close (`Database/Sqlite/Os`), hot-journal detection through it, busy handler (SQLite's schedule, `busy_timeout` default 60000 as PDO), transaction-control statements without a statement lock; db 89/89 (new `sql:busy` vs PDO, `mt:bank` 8 threads, `mt:nowait` BUSY expected, `mt:interop` with a concurrent sqlite3 writer, `mt:locks` deferred close keeps the CLI out), darwin: all arm64 files assemble, ld64.lld links (only libSystem undefined) | done (2026-12-09): fs-based context (`arch_prctl`/`CLONE_SETTLS`), futex `Sync`, `Threads` pool, `Os` inode lock table; native: db 89/89, Blade 39/39, smoke 72/72 (pool + THREADS=1), threads.sh 15/15; diff.sh 96/96 identical. Native `ab -c 64` on 18 CPUs: GET /blade 5.4k → 26k req/s (4.8×); GET / 24k → ~40k (ab-client bound) |
| D5 | Connection + driver vtable, `DB::` (must include SQLite-style automatic re-prepare when the schema changed under a prepared statement — after T a statement prepared before two schema changes can reference freed schema memory) | — | — |
| D6 | closures, Query Builder, SQLiteGrammar, Collection | — | — |
| D7 | Schema builder, migrations, seeders (needs `PRAGMA foreign_key_list` / `pragma_foreign_key_list()` — Laravel reads FKs through it; missing after D4) | — | — |
| D8 | Eloquent core, casts, Carbon subset | — | — |
| D9 | relations, eager loading, pagination, route model binding | — | — |
| D10 | demo site on `database/database.sqlite`, docs | — | — |
| D11 | follow-ups (user, 2026-12-09: "we should get to it, but not urgent"): auto_vacuum writes (ptrmap pages, FULL/INCREMENTAL, `PRAGMA incremental_vacuum`), `VACUUM`, INSTEAD OF triggers on views, `PRAGMA foreign_key_check` (cache spill moved to M) | — | — |

## Conventions later phases must know

- **Platform file API** (`framework/Platform/*`, all targets, every call returns `-errno` on failure):
  `_open3(path,flags,mode)`, `_sys_pread(fd,buf,len,off)`, `_sys_pwrite(fd,buf,len,off)` (single call:
  may be short, no EINTR retry), `_sys_fsync(fd)`, `_sys_ftruncate(fd,len)`, `_sys_unlink(path)`,
  `_fstat_size(fd)`, `_fcntl_lock(fd,type,start,len)` (F_SETLK, never blocks), `_now_us()`.
  The `_sys_` prefix exists because `_pread`/`_pwrite`/`_fsync`/`_ftruncate`/`_unlink` are libSystem's own
  symbols on Darwin. `O_*`, `F_*`, `SEEK_SET` and errno constants live in `framework/include/os/*/os.inc`.
- **Persistent heap** (`framework/Support/Heap.*.s`): `_heap_alloc(size)`, `_heap_free(ptr)`,
  `_heap_stats()`; on the chunk pool (phase M: grows to MEMORY_LIMIT; 0 above MEMORY_ITEM_MAX); survives
  requests (the arena does not).
- **Memory manager** (phase M; ENGINE.md "Memory"): `Chunks.<arch>.s` (`_mem_boot`, `_chunk_alloc/free`,
  `_mem_stats`, `_mem_parse_size`, `_mem_debug_line`), `Memory.<arch>.s` (arena on chunks; `_mem_catch` /
  `_mem_uncatch` / `_mem_fail` / `_mem_nothrow_begin/_end` / `_mem_fatal_message` / `_mem_fatal_log`,
  `_mem_grow`, `_fd_read_heap`, `_file_read_heap`), `mem.inc`; Platform adds `_sys_mmap(addr,len,prot,flags)`,
  `_sys_munmap(addr,len)`, `_sys_madvise(addr,len,advice)` (+ `PROT_*`, `MAP_*`, `MADV_RELEASE`, `ENOMEM` in
  os.inc). `.env`: `MEMORY_LIMIT` (512M), `MEMORY_ITEM_MAX` (16M), `DB_CACHE_SIZE` (-2000), `MEMORY_DEBUG`.
  Nothing may assume two arena allocations are adjacent. Locking (for T): pool spinlock `MP_LOCK` (never
  held across a syscall), heap spinlock, order heap → pool; the arena is per-thread (`ARENA_CTX`).
- **Fixed caps after M.** Converted to growable: request buffer (was 64 KiB + body in BSS), response body
  (`_res_buf`, chunk run), arena (was 8 MiB BSS), heap (was 16 MiB BSS), `.env` buffer (mmap'd to size),
  `db:sql` stdin (1 MiB), `__btw` / `__sqlfn` inputs (4 MiB each), `str_repeat` (4 MiB), file reads.
  Still fixed: response headers 8 KiB / extra headers 2 KiB, `_log_buf` 2 KiB, request header block 64 KiB
  (PHP's server has a similar limit), Dump's 64 KiB line buffer, Value's 64 KiB scratch (`_val_trash`),
  Float formatting buffers, Blade tables (`MAX_VARS`, `MAX_CTL`, `MAX_FILES`, `MAX_ONCE`, `MAX_CAP`),
  Components' stack, Session / Translator tables, the 512-byte selftest tables, `range()` 1M elements
  (PHP's own), page-cache hash 256 buckets.
- **Console** (`framework/Foundation/Console.*.s`): `tinker --execute=<expr>`, `db:sql <file|->`,
  `migrate*`, `db:seed`, hidden `__selftest`. Stubs print "not implemented yet" (exit 2), which
  `tests/db/run.sh` reports as *pending*.
- **x86 GNU as:** parenthesise BSS size expressions with spaces (`BSS x, (A*B), 8`).
- **SQLite storage** (`framework/Database/Sqlite/*`, `framework/include/sqlite.inc`; API in ENGINE.md
  "SQLite storage"): `_pager_open/close/begin_read/end_read/get`, `_bt_cursor_init/first/next/seek_rowid/
  seek_index/payload`, `_rec_decode/_rec_compare/_sq_value_cmp/_sq_varint`, `_coll_binary/nocase/rtrim`,
  `_schema_get/load/free/find`, `_sq_errstr`. Calls return `SQ_*` codes (SQLite's numbers). Page pointers
  are valid only until the next `_pager_get`; cursors hold page numbers. Cache, schema and pager live in the
  persistent heap; overflow payloads and copied TEXT/BLOB in the request arena. Locks use SQLite's lock
  bytes (`sqlite3` and we interoperate; verified against a live `BEGIN EXCLUSIVE`).
- **Storage writes** (D4-A; ENGINE.md "SQLite storage — write API (D4)"; `Journal.<arch>.s`,
  `BtreeWrite.<arch>.s`): `_pager_begin_write/write/alloc_page/free_page/commit/rollback`,
  `_pager_savepoint_open/release/rollback` (statement rollback = a savepoint), `_pager_bump_schema_cookie`,
  `_pager_set_meta`, `_pager_set_page_size`; `_bt_insert/_bt_insert_index/_bt_delete/_bt_last/_bt_new_rowid/
  _bt_create_table/_bt_drop_table/_bt_clear_table`; `_rec_encode(slots,n,flags)`. Rollback journal in
  SQLite's DELETE mode, byte-compatible both ways (a journal we leave is rolled back by `sqlite3` and vice
  versa). Dirty pages are pinned in the cache until commit (no spill): one transaction is bounded by the
  16 MiB heap. `_pager_open(path, PGF_READWRITE|PGF_CREATE)` creates a file; page 1 is laid out as
  SQLite's `newDatabase` at the first write. `DB_FAULT=<after-journal-write|after-journal-sync|
  mid-db-write|before-journal-delete|after-commit>` makes the commit `_sys_exit(77)` there (new Platform
  call `_sys_exit(code)`, all targets). Hidden test hook `laravel __btw <db> <script|->`
  (`Database/Sqlite/WriteTest.<arch>.s`, script language in its header).
- **SQL writes** (D4-B; ENGINE.md "SQL engine — writes"): `Dml`, `Txn`, `Ddl`, `Alter`, `Trigger`, `Fkey`
  `.<arch>.s`. Api adds `_sql_changes(db)`, `_sql_last_insert_rowid(db)`, `_sql_total_changes(db)`; `_sql_open`
  opens read-write (read-only fallback). Write statements run at the first `_sql_step` inside a statement
  savepoint; autocommit commits at once. `tests/db/sql/*.sql` may say `-- check: state`: both sides then append
  `--- state` and the sqlite3 CLI's `.dump`, `PRAGMA user_version`, `PRAGMA integrity_check` of the final file.
  Fixture `fresh` = an empty database.
- **`V_BLOB` (16)** in `view.inc`: database-layer only; becomes `V_STR` at the PHP boundary.
- **Fixtures:** the Android `sqlite3` build defaults to `auto_vacuum = FULL`; fixtures that want a plain
  file say `PRAGMA auto_vacuum = NONE` first. `bad_*` fixtures are error cases (not dumped).

- **SQL engine** (D3-A; ENGINE.md "SQL engine"): Lexer → Parser → Resolve → Plan → Exec/Window/Eval,
  driver API in `Api.<arch>.s` (`_sql_open/prepare/bind/step/column*/reset/finalize/errmsg/errcode/readonly`,
  `_sql_sqlstate(code)` for PDO's message prefix). Rows come out in **SQLite's order**: `Plan.<arch>.s` is
  SQLite's planner (LogEst costs, N-best path solver, ORDER BY satisfaction, reverse scans) without ANALYZE,
  so D6+ output (eager loading `whereIn`, unordered `get()`) matches real SQLite. A plan only picks which rows
  are visited and in what order — WHERE is always re-checked. `tests/db/sql/*.sql` say their fixture in a
  `-- fixture: <name>` header (`sqlblog`, `sqlmix` were made for the engine; `sqlmix` has no dump: case
  because the dump oracle cannot order its expression index).
- **SQL function library** (D3-B, `framework/Database/Sqlite/Func*.<arch>.s` + `functions.s`; ENGINE.md
  "The function library"): core scalars, printf/format/quote, aggregates, date/time, math, JSON1. Checked
  with the hidden `laravel __sqlfn <file>` hook against PDO (scratch harness, ~30k generated cases) and the
  `tests/db/sql/fn-*.sql` oracle cases (run by `tests/db/run.sh` once `db:sql` runs SELECT). Math goes through
  Support/Libm's `_m_*` (musl). `_sqlu_atof` / `_sqlu_flt_text` are SQLite's long-double-exact AtoF / `%!.15g`.

## Oracles (`tests/db/`)

- `php tests/db/oracle/run.php [sql|tinker] [case]` — real PDO sqlite / real `illuminate/database`
  (Capsule) over a fresh copy of a fixture; with no case it rewrites `tests/db/expected/`.
- Fixtures: `tests/db/fixtures/*.sql` → `build/*.sqlite` via the real `sqlite3` CLI (`build.sh`).
- `tests/db/run.sh` (honours `RUNNER`, `VERBOSE`); `make test` / `make golden` include it.
- `dump` mode (D2): `php tests/db/oracle/run.php dump [fixture]` ↔ `laravel db:dump --all --check`, one
  JSON line per b-tree entry (rules in run.php's header). `robust:<fixture>` fuzzes 41 corrupted/truncated
  copies (exit must be 0/1), `robust:errors` checks the UTF-16 / not-a-database / missing-file messages,
  `robust:reread` checks page-cache invalidation against a concurrent `sqlite3` write.
- `btw:<case>` (D4-A): `tests/db/btw/<case>.btw` run by `laravel __btw` on a new file ↔ the same script
  translated to SQL through PDO (`php tests/db/oracle/btw.php [case]`, writes `expected/btw-*.txt`; not
  part of run.php); both sides end with `tests/db/btw/state.sh` (sqlite3 CLI: schema rows without rootpage,
  counts, cksum of `.dump --preserve-rowids`, header pragmas, integrity_check). `crash:<point>` (no golden):
  a `DB_FAULT` crash recovered by sqlite3 and, on a second copy, by us must equal a crash-free reference;
  `crash:hot`: a sqlite3 CLI killed mid-transaction (spilled cache) is rolled back by our `db:dump`;
  `crash:spill-<point>` (M): the same with `DB_CACHE_SIZE=10` so our transaction spills first
  (`spill-after-spill`: killed right after the first spill). `robust:memory` (M): `db:sql` under
  `MEMORY_LIMIT=16M` gives "out of memory" / "string or blob too big" and goes on.
- Oracle quirks to reproduce: after DDL, `{"changes":N}` is PDO's `rowCount()` carried over from the last
  DML; errors use PDO's text, e.g. `SQLSTATE[HY000]: General error: 1 no such table: missing_table`.

## Threads (T1): global-state audit

Every mutable global (BSS and writable `__data`) of the arm64 files outside `framework/Database/Sqlite`
(those are T2's), classified: **(a)** immutable after boot, **(b)** per request / per thread → moved into
the thread context (`thread.inc` `TVAR`, accessed with `TLA`/`TLDG`/`TSTG`), **(c)** genuinely shared →
lock / atomics. ENGINE.md "Threads (phase T)" has the API.

| File | Symbol(s) | Class | Action |
|---|---|---|---|
| Http/Request | `_req_buf _req_total _req_hdr_end _req_method(_len) _req_path(_len) _req_query(_len) _req_body(_len) _req_is_head` | b | context (`T_req_*`) |
| Http/Response | `_res_status _res_len _res_buf _res_cap _res_ctype _res_loc(_len) _res_extra_len`, `_res_hdr` (8 KiB), `_res_extra` (2 KiB) | b | context; `_res_buf` (a chunk run kept ≤ 2 MiB between requests) is freed by `_response_release` when a worker exits |
| Support/Memory | `_arena` (ARN_*), `l_fatal_tried`, `l_fatal_msg` | b | context (`TC_ARENA`, `T_l_fatal_*`): `_mem_catch` / fatal message per thread; `_arena_release` frees all blocks at worker exit |
| Session/Store | `_sess_cur _sess_cookie_due` | b | context; new `T_sess_work` (the request's copy of its record, 4 KiB) + `T_sess_orig` |
| Session/Store | `_sessions` (256 × 4 KiB), `_sess_clock` | c | `_sess_mutex`; copy-in at StartSession, write-back at `_session_finish` (Laravel's load/save; last writer wins) |
| Routing/Router | `_route_param_count _current_route _route_params` | b | context |
| Routing (routes/web.s) | `_routes` | a | — |
| View/Blade | `_view_vars` (80 KiB) `_ctl_stack _view_files _once_keys _cap_stack _view_var_count _view_frame_base _current_loop _view_depth _sections_arr _pushes_arr _prepends_arr _cap_top _render_count _pending_ext _last_tag_end _view_shared_count _view_iso_base _view_path_buf _view_root(_len) _var_overflow _dir_tok _ctl_top _ctl_base _view_file_count _once_count` | b | context (`_view_root` is resolved lazily per thread) |
| View/Components | `_comp_stack _comp_cur _comp_top _comp_cur_top _ctag` | b | context |
| View/Expression | `_expr_skip _expr_depth` | b | context |
| View/Expression | `l_x_consts` | a | constant table (in `__data` only for its relocations) |
| View/Helpers | `_h_numbuf _h_spec _h_sb` | b | context |
| Support/Value | `_val_error _val_trash` (64 KiB) `_val_jstate` | b | context |
| Support/Json | `_jd_st` | b | context |
| Support/Float | `_fl_b0.._fl_b4 _fl_dH _fl_dV _fl_dL _fl_dT _fl_dig _fl_sdig _fl_pad _fl_out` | b | context (the SQL engine's float formatting is thread-safe with it) |
| Translation/Translator | `_lang_cache _lang_state _lang_path _lang_key _tr_num` | b | context (the cache is per request already: arena data) |
| Foundation/Kernel | `_log_buf` | b | context; the write is under `_log_mutex` |
| Foundation/Kernel | `_requests_served` | c | `_atomic_add` |
| Foundation/Kernel | `_boot_time _listen_port _one` | a | — (`_recv_timeout` moved to Threads as a constant) |
| Foundation/Threads (new) | `_thr_min _thr_target _thr_max _thr_idle_us _thr_region _thr_debug _thr_listen` | a | — |
| Foundation/Threads (new) | `_thr_live _thr_busy` / `_thr_stop` / `_thr_slots _thr_nslots` / `_log_mutex` | c | atomics / signal flag / supervisor-only / the log mutex |
| Foundation/Console | `_st_fails _st_ptrs _st_sizes` | a* | `laravel __selftest` only (main thread, no server) |
| Support/Sync (new) | `_tc_exit_hook` | a | set once at boot by the SQL engine |
| Support/Env | `_env_buf _env_len` | a | — |
| Platform/Linux | `_environ` | a | — |
| Support/Chunks | `_mem_pool` (MP_*), `ck_nodes ck_nnext ck_nfree` | c | MP_LOCK spinlock (verified: every list/accounting path; counters outside it are ldxr/stxr); waiters now `sched_yield` after 64 spins |
| Support/Chunks | `_mem_debug _mem_limit _mem_item_max _mem_cache_size` | a | set by `_mem_boot` |
| Support/Heap | `_heap_bins _heap_cur _heap_cend _heap_live _heap_count _heap_bad_frees _heap_reserved` | c | `_heap_lock` (verified: alloc small/large, free small/large, bad-free all update under it; `_heap_stats` reads without it — a statistic); waiters `sched_yield` after 64 spins |
| app/Models/GuestbookEntry + database/tables/guestbook_entries.s | `_gb_slots _gb_rows_dyn _gb_total _GuestbookEntry_table` (count) | c | `_gb_mutex`: create under it; `_GuestbookEntry_all` returns a snapshot (rows + strings) on the arena, space taken before locking |
| database/tables/posts.s, users.s, app/View/components.s, View/directives.s, View/functions.s, Translation/plurals.s, Support/libm_data.s | tables | a | read-only |

## Threads (T2): SQL engine state audit

Every mutable global (BSS, writable `__data`, `STG` targets) of `framework/Database/Sqlite/*.arm64.s`,
classified like T1's table: **(a)** immutable, **(b)** per thread → the SQL block, **(c)** shared → mutex,
**(t)** test-hook only (hidden console commands, main thread, never in the server). The per-thread SQL
block (`SQT_*` in `sql.inc`, 576 bytes) hangs off `TC_SQL`; `_sqlt_get` (Os) allocates it at the first
entry point a thread calls (`_sql_prepare`, `_sql_step`, `_sql_cli`, `__sqlfn`, `__mt` workers) and
`_tc_exit_hook` = `_sqlt_exit_hook` frees it. Engine code reaches it with `LDQ`/`STQ`/`LAQ`
(`framework/include/arch/arm64/sqlthread.inc`: `TCTX` + one load — one instruction more than the old
`LDG`/`STG`). ENGINE.md "SQL engine — threads".

| File | Symbol(s) | Class | Action |
|---|---|---|---|
| Mem | `_sql_ctx` (CTX* errors go to), `_sql_jmp` (catch point sp/fp/pc), `l_ctx_fallback` (CTX) | b | `SQT_CTX`, `SQT_JMP`, `SQT_FALLBACK` |
| Api | `ap_db ap_st ap_sql ap_len` (prepare/step scratch), `_sql_gen` (subquery-cache generation) | b | `SQT_AP_*`, `SQT_GEN` |
| Eval | `_sql_stmt` | b | `SQT_STMT` |
| Resolve | `_sql_db` (current DB*), `_rv_tables _rv_scope _rv_inagg _rv_master` | b | `SQT_DB`, `SQT_RV_*` |
| Parser / ParseW | `_ps_tok _ps_prev _ps_nparam _ps_pnames _ps_pragma_arg _ps_pragma_schema _ps_pragma_eq _ps_trigger` | b | `SQT_PS_*` |
| Plan | `pl_sel pl_n pl_srcs pl_terms pl_ob pl_nob pl_wctrl pl_fixed pl_all pl_nrowest pl_ncol pl_distinct pl_obgrp` | b | `SQT_PL_*` |
| Dml / Ddl / Fkey | `_dw_wts _dw_oe _dw_fkimm _dw_depth _dw_ret _dw_rsel _dw_nchg _dw_rows_done _dw_tchg _dw_outer` | b | `SQT_DW_*` |
| Trigger | `_dw_setcols _dw_curoe tg_active tg_ignore` | b | `SQT_DW_SETCOLS`, `SQT_DW_CUROE`, `SQT_TG_*` |
| Txn | `tx_sp` (initially −1: `_sqlt_get` sets it), `tx_auto tx_ddl` | b | `SQT_TX_*` |
| FuncPrintf | `fpd_buf` (32 B digit buffer), `fpd_z fpd_n fpd_idp fpd_sign fpd_spec` | b | `SQT_FPD_*` |
| Exec | the runaway guard counter | — | already per statement (`CTX_STEPS`) |
| FuncJson / FuncDate / FuncCore / FuncAgg / FuncMath / Window / Record / Btree / BtreeWrite / Schema / Pragma / Alter | — | — | no mutable globals (state on the stack, in the thread's arena or in the connection) |
| Pager / Journal | page cache, schema cache, journal, savepoints (`PG_*`) | b | per connection (heap): one connection per thread, like one PDO per PHP-FPM worker |
| Os (new) | `_sq_inodes` list + `_sq_inodes_mtx`; each INODE's lock state under its `IN_MUTEX` | c | the in-process lock table (SQLite's unixInodeInfo) |
| functions.s, Lexer `l_kw_table`, the Plan / FuncPrintf / FuncDate constant tables, `_sql_functions`, `_sql_tvfs` | | a | read-only |
| Lexer | `_lx_kwnames` | a | never referenced (dead BSS) |
| Journal | `DB_FAULT` | a | `_getenv` at `_pager_begin_write` (the environment is immutable) |
| Dump | `_dump_buf` (64 KiB) `_dump_used _dump_flags _dump_pager _dump_schema _dump_fails _dump_prev* _dump_master _dump_byte` | t | `db:dump` only |
| WriteTest | `wt_cur1..3 wt_slots wt_old wt_ki wt_drop wt_pager wt_line wt_args` | t | `__btw` only |
| FuncTest | `fnt_args fnt_nargs fnt_ctx fnt_out fnt_jctx` | t | `__sqlfn` only |
| ThreadTest (new) | `mt_cfg mt_ctxs mt_dbs` (written by the main thread before the workers start), `mt_ok mt_abort mt_err mt_rok` | t | counters by `_atomic_add` |
| used by the engine, outside Sqlite | `_mem_item_max _mem_cache_size` (read), heap, arena, Float buffers, `_random_bytes`, `_now_us` | a / T1 | T1's table (heap: `_heap_lock`; arena and Float: per thread) |

**Connections and locks (T2).** Each thread opens its own connection(s); nothing of a connection is shared.
Same-file connections coordinate as separate processes would: `Os.<arch>.s` keeps one INODE per
(st_dev, st_ino) with the process-wide lock level and SHARED / lock-holder counts; fcntl is called only on
the transitions (`_os_lock` / `_os_unlock` = os_unix.c `unixLock` / `posixUnlock`), so a thread's RESERVED
keeps another thread out exactly as it keeps `sqlite3` out, and the CLI still sees one SQLite process.
Closing a descriptor while any connection of the process holds a lock on the file is deferred
(`IN_UNUSED`, closed when the last lock goes): `_pager_close`, `_pager_rw_upgrade` and a rejected
`_pager_open` go through it. Hot-journal detection asks the table first (`_os_reserved`: another thread's
RESERVED, else the RESERVED byte) and rolls back from SHARED → EXCLUSIVE like `pagerSharedLock`. Busy
handler: SQLite's default schedule (1, 2, 5, 10, 15, 20, 25, 25, 25, 50, 50, 100 ms …) up to the
connection's `busy_timeout` (`PG_BUSYTO`; `_sql_open` sets PDO's 60000; `PRAGMA busy_timeout` sets it) on
SHARED, on RESERVED (the statement's own SHARED dropped while waiting, as sqlite3BtreeBeginTrans) and on
the commit's EXCLUSIVE (PENDING kept, as pager_wait_on_lock); then "database is locked" (5, PDO's
`SQLSTATE[HY000]: General error: 5 database is locked`).

## Deviations from Laravel / SQLite

- Storage (D2): WAL-mode files (header read version 2) → "unsupported file format"; UTF-16 databases →
  "UTF-16 databases are not supported" (SQLite reads both).
- Floats (D1): none for the math functions. The oracle PHP is a static musl build, so PHP's `pow()` / `**`,
  `exp`, `log*`, trig and hyperbolic functions (and SQLite's math functions, linked into the same binary) are
  musl libm. `framework/Support/Libm.arm64.s` + `libm_data.s` port musl 1.2.6's double functions exactly
  (same tables and operation order, no FMA, x86 NaN rules), `Libm.x86_64.s` the same op sequence in scalar
  SSE2 — both bit-for-bit equal to PHP on ≥500k generated cases per function (ENGINE.md "Libm"). NaN bits:
  arm64's float `+ - * /`, `fdiv` and `fmod` give PHP's x86 default NaN `0xfff8…`, not arm's `0x7ff8…`.
- SQL functions (D3-B): `localtime` / `utc` treat local time as UTC (no tz database; PHP's SQLite uses the
  host zone — the oracle cases stick to dates where the user's zone is UTC+0). `jsonb_*` functions are not
  provided. `likelihood()`'s "must be a constant" is checked on the value at run time, not on the literal at
  prepare time. JSON: the subtype is a type-word flag (`V_JSON`, ENGINE.md "JSON subtype") following SQLite's
  propagation rules, except that `AS MATERIALIZED` CTEs keep it on bare columns and an index-satisfied
  ORDER BY in a scalar subquery drops it; json_each/json_tree are materialized, without hidden
  `json`/`root` columns. One value above MEMORY_ITEM_MAX (16M) is "string or blob too big" (SQLite's own
  limit is 1e9 bytes); MEMORY_LIMIT exhaustion is "out of memory" — SQLite would usually succeed.
- SQL engine (D3-A):
  - EXPLAIN / EXPLAIN QUERY PLAN are not supported (treated as a write statement, pending).
  - Planner: no OR-clause multi-index plans, no skip-scan, no partial or expression index use (both stay
    unused), no subquery / view flattening or push-down (they are materialized and scanned), no LIMIT in
    the cost model, WITHOUT ROWID tables only as full scans. An `IN` seek and an automatic index are costed
    as SQLite's but executed as scans in the same order (same rows, same order; slower on big tables).
  - An unknown collation (`COLLATE nosuch`) fails when the statement is resolved, even where SQLite would
    not need it; `match(x, y)` fails at prepare time, not when first called (SQLite: at run time).
  - `(a, b) = (SELECT x, y …)` works only as an UPDATE SET target (D4-B); elsewhere it gives "row value
    misused"; SQLite supports it. Row values in BETWEEN / IN lists are not supported either.
  - VIRTUAL generated columns are computed per row with the column's affinity; using one does not
    count its dependencies for covering-index decisions.
  - INDEXED BY a partial index is not supported.
- Storage writes (D4-A):
  - `auto_vacuum` / `incremental_vacuum` databases are refused for writing (`SQ_AUTOVAC`, "writing
    auto_vacuum databases is not supported"); reads still work. New files are created without it.
  - Cache spill (M): pages the current b-tree operation uses are never spilled (one huge row grows the
    cache instead); spill skips page 1; the journal keeps one header whose nRec is rewritten at each
    sync (SQLite starts a new header segment per sync — both are valid journals for both readers);
    savepoint page copies stay in memory (no sub-journal file); the budget is −n KiB / page size
    (SQLite also counts per-page overhead) and never below 16 pages.
  - No VACUUM; rollback-journal DELETE mode only (no WAL / TRUNCATE / PERSIST / MEMORY journal modes).
- Threads (T2):
  - A statement holds SHARED only while it runs; a deferred `BEGIN` that only reads does not keep SHARED
    between statements (no snapshot across statements, as before T). So waiting for RESERVED cannot
    deadlock and the busy handler is always used there (SQLite skips it for a connection already in a
    read transaction).
  - A cache spill that cannot get EXCLUSIVE does not wait: the cache grows (SQLite's pagerStress waits).
  - `_pager_open` accepts a database on which a writer holds PENDING / EXCLUSIVE (the header is checked at
    the first statement): SQLite's open takes no lock at all.
  - INODE entries are keyed by (st_dev, st_ino) only (SQLite also notices a file unlinked and recreated);
    deferred descriptors are closed, never reused by a later open.
  - The journal header claims a 512-byte sector (SQLite uses the device's, normally 4096 — both readers
    accept either); no fsync of the directory after creating / deleting the journal.
  - The header's SQLITE_VERSION_NUMBER (offset 96) is written as 3045002 (the oracle PHP's SQLite).
  - B-tree shapes differ from SQLite's (our balancing packs cells differently, no freeblocks are kept: a
    rewritten page is always defragmented), so page numbers, `page_count` and `freelist_count` after the
    same operations can differ; contents, integrity_check and the free list's consistency are identical.
  - Fresh files: page 1 is written at the first `_pager_begin_write`, not at open.
- SQL writes (D4-B):
  - INSTEAD OF triggers (on views) are not supported: writing a view gives "cannot modify v because it is
    a view" even when such a trigger exists. Statement-level triggers do not exist in SQLite either.
  - `PRAGMA foreign_key_check` / `foreign_key_list` / `integrity_check` (as SQL) are not provided.
  - Triggers are re-parsed on every firing (slow for bulk writes, same results).
  - ALTER TABLE rewrites identifiers token by token: a column of *another* table with the renamed name
    inside a view / trigger body is renamed too (SQLite resolves the names first). `legacy_alter_table`
    is stored but does not change the behaviour.
  - Foreign-key parents/children are found by scanning (no index seek); results and action order match.
  - journal_mode: only DELETE; asking for WAL / MEMORY / … reports `delete`.
  - `PRAGMA x = v` for settings not listed in ENGINE.md is a no-op (SQLite has many more).
- Memory (M): the arena frees only at request end (PHP frees refcounted temporaries early), so a
  request that builds many large temporaries reaches MEMORY_LIMIT sooner than PHP; PHP's ~2 MiB base
  usage is not counted (ours is ~2 MiB too, but different). The fatal is reported for the first
  allocation over the limit with PHP's size rounding; the message is exact. MEMORY_LIMIT also bounds
  the SQL engine (PHP's memory_limit does not count SQLite's own memory).
- Floats (D1): PHP 8.5 deprecation/warning notices (lossy float→int, float array keys, NAN→string,
  `(double)`) are not emitted.
- Threads (T1): `MEMORY_LIMIT` is one budget for the whole process, shared by every server thread; since 2026-12-09 `MEMORY_REQUEST_LIMIT` (default 128M) is PHP's per-request `memory_limit` (arena blocks, request granularity 64 KiB–1 MiB rather than PHP's exact byte count; the response buffer and SQLite's memory are not counted — the latter as in PHP). Two concurrent
  requests of one session: each works on its own copy, the last to finish wins (Laravel's file / database
  drivers behave the same). Darwin worker stacks are a fixed 8 MiB region (`THREAD_STACK` is Linux-only:
  Darwin finds the context by masking sp).
