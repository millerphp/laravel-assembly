// ============================================================================
//  laravel __mt <db> <threads> <script> — hidden concurrency test hook for
//  the SQL engine (AArch64, phase T; tests/db/run.sh mt:*). Starts <threads>
//  real threads; each opens its own connection to <db> (an existing file;
//  0 bytes = an empty database) and runs a SQL workload. Script sections
//  (one statement per line, '#' comments, blank lines ignored):
//
//    @setup          run once on the main thread before the threads start
//    @conn           run by every thread right after it opens its connection
//    @role <loops>   a workload: thread i runs role (i mod roles) <loops> times
//
//  In statements $T is the thread number (0 ..) and $I the iteration.
//  A statement that fails ends the iteration (ROLLBACK when a transaction
//  is open: the iteration is "aborted"); one prefixed with '?' may fail
//  (its error is counted, the iteration goes on). "!reopen" closes the
//  thread's connection and opens a new one (running @conn again). Errors other than
//  SQLITE_BUSY are echoed to stderr when MT_VERBOSE is set (=2: all).
//  Output (stdout), for run.sh to check against the database afterwards:
//
//    ok <iterations that completed>
//    aborted <iterations ended by an error>
//    err <code> <count>        one line per SQLite result code seen
//    role <r> <completed iterations of role r>
//
//  Threads are created here directly on the Platform layer
//  (_thread_start / _thread_gone), each with its own context region
//  (thread.inc): the hook does not depend on the server's pool.
// ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"

.equ MAXROLES, 16
.equ MAXTHREADS, 64
// mt_cfg (written by the main thread before any worker starts)
.equ MT_DB, 0
.equ MT_N, 8
.equ MT_NROLES, 16
.equ MT_CONN_S, 24
.equ MT_CONN_E, 32
.equ MT_SETUP_S, 40
.equ MT_SETUP_E, 48
.equ MT_VERBOSE, 56
.equ MT_ROLES, 64                   // MAXROLES x [start, end, loops]
.equ MT_SIZE, (64 + MAXROLES * 24)

BSS mt_cfg, MT_SIZE, 3
BSS mt_ok, 8, 3                     // counters: _atomic_add from the workers
BSS mt_abort, 8, 3
BSS mt_err, (32 * 8), 3
BSS mt_rok, (MAXROLES * 8), 3
BSS mt_ctxs, (MAXTHREADS * 8), 3
BSS mt_dbs, ((MAXTHREADS + 1) * 8), 3   // each thread's DB* (the last: @setup's)

.globl _mt_name
SECTION_CSTRING
_mt_name: .asciz "__mt"
l_rollback: .asciz "ROLLBACK"

SECTION_TEXT

// int _mt_command(argc, argv)
FN _mt_command
    ENTER
    cmp x0, #5
    b.lt 97f
    mov x19, x1
    LA x20, mt_cfg
    ldr x9, [x19, #16]
    str x9, [x20, #MT_DB]
    ldr x0, [x19, #24]              // threads
    bl _str_len
    mov x1, x0
    ldr x0, [x19, #24]
    bl _parse_uint
    cbz x1, 97f
    cbz x0, 97f
    cmp x0, #MAXTHREADS
    b.hi 97f
    str x0, [x20, #MT_N]
    LSTR x0, "MT_VERBOSE"
    bl _getenv
    str x0, [x20, #MT_VERBOSE]
    ldr x0, [x19, #32]
    bl _file_read_heap
    cbz x0, 97f
    bl mt_parse
    ldr x9, [x20, #MT_NROLES]
    cbz x9, 97f
    // @setup on the main thread
    ldr x9, [x20, #MT_SETUP_S]
    cbz x9, 2f
    ldr x0, [x20, #MT_DB]
    bl _sql_open
    cbnz x1, 96f
    LA x21, mt_dbs
    add x21, x21, #(MAXTHREADS * 8)
    str x0, [x21]
    mov x0, x21
    ldr x1, [x20, #MT_SETUP_S]
    ldr x2, [x20, #MT_SETUP_E]
    mov x3, #0
    mov x4, #0
    bl mt_lines
    mov x22, x0
    ldr x0, [x21]
    bl _sql_close
    cbnz x22, 95f
    LA x9, mt_err                   // setup errors are not the workload's
    mov x10, #0
1:  str xzr, [x9, x10, lsl #3]
    add x10, x10, #1
    cmp x10, #32
    b.lo 1b
2:  // the threads
    mov x21, #0
3:  ldr x9, [x20, #MT_N]
    cmp x21, x9
    b.hs 4f
    mov x0, x21
    bl mt_spawn
    cbz x0, 94f
    LA x9, mt_ctxs
    str x0, [x9, x21, lsl #3]
    add x21, x21, #1
    b 3b
4:  mov x21, #0                     // join
5:  ldr x9, [x20, #MT_N]
    cmp x21, x9
    b.hs 7f
    LA x9, mt_ctxs
    ldr x22, [x9, x21, lsl #3]
6:  mov x0, x22
    bl _thread_gone
    cbnz x0, 61f
    mov x0, #2000
    bl _sleep_us
    b 6b
61: mov x0, x22
    mov x1, #TSTACK_REGION
    bl _sys_munmap
    add x21, x21, #1
    b 5b
7:  // the report
    LSTR x0, "ok "
    bl _print_cstr
    LDG x0, mt_ok
    bl mt_print_num_nl
    LSTR x0, "aborted "
    bl _print_cstr
    LDG x0, mt_abort
    bl mt_print_num_nl
    mov x21, #0
8:  LA x9, mt_err
    ldr x22, [x9, x21, lsl #3]
    cbz x22, 81f
    LSTR x0, "err "
    bl _print_cstr
    mov x0, x21
    bl _print_uint
    LSTR x0, " "
    bl _print_cstr
    mov x0, x22
    bl mt_print_num_nl
81: add x21, x21, #1
    cmp x21, #32
    b.lo 8b
    mov x21, #0
9:  ldr x9, [x20, #MT_NROLES]
    cmp x21, x9
    b.hs 91f
    LSTR x0, "role "
    bl _print_cstr
    mov x0, x21
    bl _print_uint
    LSTR x0, " "
    bl _print_cstr
    LA x9, mt_rok
    ldr x0, [x9, x21, lsl #3]
    bl mt_print_num_nl
    add x21, x21, #1
    b 9b
91: mov x0, #0
    LEAVE
94: LSTR x0, "__mt: cannot start a thread\n"
    bl _eprint_cstr
    mov x0, #1
    LEAVE
95: LSTR x0, "__mt: @setup failed\n"
    bl _eprint_cstr
    mov x0, #1
    LEAVE
96: mov x0, x1
    bl _sq_errstr
    bl _eprint_cstr
    LSTR x0, "\n"
    bl _eprint_cstr
    mov x0, #1
    LEAVE
97: LSTR x0, "usage: laravel __mt <db> <threads 1..64> <script>\n"
    bl _eprint_cstr
    mov x0, #1
    LEAVE

// void mt_print_num_nl(n)
mt_print_num_nl:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl _print_uint
    LSTR x0, "\n"
    bl _print_cstr
    ldp x29, x30, [sp], #16
    ret

// void mt_parse(ptr, len) — the sections into mt_cfg
mt_parse:
    ENTER
    mov x19, x0
    add x20, x0, x1
    mov x21, #0                     // the current section's end slot
    LA x24, mt_cfg
1:  cmp x19, x20
    b.hs 9f
    mov x22, x19                    // line [x22, x23)
2:  cmp x19, x20
    b.hs 3f
    ldrb w9, [x19]
    cmp w9, #10
    b.eq 3f
    add x19, x19, #1
    b 2b
3:  mov x23, x19
    cmp x19, x20
    b.hs 31f
    add x19, x19, #1                // next line
31: cmp x23, x22
    b.ls 1b
    ldrb w9, [x22]
    cmp w9, #'@'
    b.ne 1b
    cbz x21, 4f
    str x22, [x21]                  // the previous section ends here
4:  sub x25, x23, x22
    mov x0, x22
    mov x1, x25
    LSTR x2, "@setup"
    bl _slice_starts_cstr
    cbz x0, 5f
    str x19, [x24, #MT_SETUP_S]
    add x21, x24, #MT_SETUP_E
    b 1b
5:  mov x0, x22
    mov x1, x25
    LSTR x2, "@conn"
    bl _slice_starts_cstr
    cbz x0, 6f
    str x19, [x24, #MT_CONN_S]
    add x21, x24, #MT_CONN_E
    b 1b
6:  mov x0, x22
    mov x1, x25
    LSTR x2, "@role"
    bl _slice_starts_cstr
    mov x21, #0
    cbz x0, 1b
    ldr x9, [x24, #MT_NROLES]
    cmp x9, #MAXROLES
    b.hs 1b
    add x10, x9, #1
    str x10, [x24, #MT_NROLES]
    mov x10, #24
    madd x26, x9, x10, x24
    add x26, x26, #MT_ROLES
    str x19, [x26]                  // start
    add x0, x22, #5
    sub x1, x25, #5
    bl _parse_uint
    str x0, [x26, #16]              // loops
    add x21, x26, #8
    b 1b
9:  cbz x21, 10f
    str x20, [x21]
10: LEAVE

// ctx mt_spawn(i) — a context region (thread.inc: aligned to TSTACK_REGION,
// as Darwin's TCTX needs) and a thread running mt_worker on it; 0 = failed
mt_spawn:
    ENTER
    mov x19, x0
    mov x0, #0
    mov x1, #(2 * TSTACK_REGION)
    mov x2, #(PROT_READ | PROT_WRITE)
    mov x3, #(MAP_PRIVATE | MAP_ANON)
    bl _sys_mmap
    tbnz x0, #63, 8f
    mov x20, x0
    add x21, x0, #(TSTACK_REGION - 1) & 0xfff
    add x21, x21, #((TSTACK_REGION - 1) >> 12), lsl #12
    and x21, x21, #~(TSTACK_REGION - 1)
    subs x1, x21, x20               // trim the head
    b.eq 1f
    mov x0, x20
    bl _sys_munmap
1:  add x0, x21, #(TSTACK_REGION >> 12), lsl #12
    mov x9, #(2 * TSTACK_REGION)
    add x9, x20, x9
    subs x1, x9, x0                 // and the tail
    b.eq 2f
    bl _sys_munmap
2:  str x21, [x21, #TC_SELF]
    str x21, [x21, #TC_REGION]
    mov x9, #TSTACK_REGION
    str x9, [x21, #TC_RSIZE]
    add x9, x19, #1
    str x9, [x21, #TC_ID]
    mov x0, x21
    LA x1, mt_worker
    bl _thread_start
    tbnz x0, #63, 7f
    mov x0, x21
    LEAVE
7:  mov x0, x21
    mov x1, #TSTACK_REGION
    bl _sys_munmap
8:  mov x0, #0
    LEAVE

// void mt_worker(ctx) — one thread: its own connection, its role's loops
mt_worker:
    ENTER
    mov x19, x0
    ldr x20, [x19, #TC_ID]
    sub x20, x20, #1                // $T
    LA x24, mt_cfg
    bl _sqlt_get
    ldr x0, [x24, #MT_DB]
    bl _sql_open
    cbz x1, 1f
    mov x0, x1
    bl mt_count_err
    LA x0, mt_abort
    mov x1, #1
    bl _atomic_add
    b 9f
1:  LA x21, mt_dbs                  // &db
    add x21, x21, x20, lsl #3
    str x0, [x21]
    mov x0, x21
    ldr x1, [x24, #MT_CONN_S]
    cbz x1, 2f
    ldr x2, [x24, #MT_CONN_E]
    mov x3, #0
    mov x4, x20
    bl mt_lines
2:  ldr x9, [x24, #MT_NROLES]
    udiv x10, x20, x9
    msub x22, x10, x9, x20          // role
    mov x9, #24
    madd x23, x22, x9, x24
    add x23, x23, #MT_ROLES
    mov x25, #0                     // $I
3:  ldr x9, [x23, #16]
    cmp x25, x9
    b.hs 8f
    bl _arena_reset
    mov x0, x21
    ldp x1, x2, [x23]
    mov x3, x25
    mov x4, x20
    bl mt_lines
    cbnz x0, 4f
    LA x0, mt_ok
    mov x1, #1
    bl _atomic_add
    LA x0, mt_rok
    add x0, x0, x22, lsl #3
    mov x1, #1
    bl _atomic_add
    b 5f
4:  LA x0, mt_abort
    mov x1, #1
    bl _atomic_add
5:  add x25, x25, #1
    b 3b
8:  ldr x0, [x21]
    bl _sql_close
9:  bl _arena_reset
    mov x0, x19                     // what the pool's exit path does
    bl _sqlt_exit_hook
    bl _arena_release
    LEAVE

// void mt_count_err(code)
mt_count_err:
    cmp x0, #31
    mov x9, #31
    csel x0, x9, x0, hi
    LA x9, mt_err
    add x0, x9, x0, lsl #3
    mov x1, #1
    b _atomic_add

// bool mt_lines(dbp, start, end, it, tnum) — runs the statements of a
// section on *dbp; 1 when one failed (the iteration is over, rolled back).
// A line "!reopen" closes the connection and opens a new one (+ @conn).
mt_lines:
    ENTER
    mov x19, x0
    ldr x9, [x19]
    cbz x9, 79f                     // a failed reopen
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
1:  cmp x20, x21
    b.hs 80f
2:  cmp x20, x21                    // leading blanks
    b.hs 80f
    ldrb w9, [x20]
    cmp w9, #' '
    b.eq 21f
    cmp w9, #9
    b.ne 3f
21: add x20, x20, #1
    b 2b
3:  mov x24, x20                    // the line [x24, x20)
4:  cmp x20, x21
    b.hs 5f
    ldrb w9, [x20]
    cmp w9, #10
    b.eq 5f
    add x20, x20, #1
    b 4b
5:  sub x25, x20, x24
    cmp x20, x21
    b.hs 51f
    add x20, x20, #1
51: cbz x25, 1b
    ldrb w9, [x24]
    cmp w9, #'#'
    b.eq 1b
    cmp w9, #'!'
    b.eq 60f
    mov x26, #0                     // '?': may fail
    cmp w9, #'?'
    b.ne 6f
    mov x26, #1
    add x24, x24, #1
    sub x25, x25, #1
6:  ldr x0, [x19]
    mov x1, x24
    mov x2, x25
    mov x3, x22
    mov x4, x23
    bl mt_exec
    cbz x0, 1b
    mov x27, x0
    bl mt_count_err
    cbnz x26, 1b
    LA x9, mt_cfg
    ldr x9, [x9, #MT_VERBOSE]
    cbz x9, 7f
    ldrb w9, [x9]                   // MT_VERBOSE=2: SQLITE_BUSY too
    cmp w9, #'2'
    b.eq 71f
    cmp x27, #SQ_BUSY
    b.eq 7f
71:
    ldr x0, [x19]
    bl _sql_errmsg
    bl _eprint_cstr
    LSTR x0, " <- "
    bl _eprint_cstr
    mov x0, #2
    mov x1, x24
    mov x2, x25
    bl _write_all
    LSTR x0, "\n"
    bl _eprint_cstr
7:  ldr x11, [x19]
    ldr x9, [x11, #DB_INTXN]        // a transaction is open: roll it back
    ldr x10, [x11, #DB_PAGER]
    ldr x10, [x10, #PG_TXN]
    orr x9, x9, x10
    cbz x9, 79f
    mov x0, x11
    LA x1, l_rollback
    mov x2, #8
    mov x3, #0
    mov x4, #0
    bl mt_exec
79: mov x0, #1
    LEAVE
80: mov x0, #0
    LEAVE
60: ldr x0, [x19]                   // !reopen: a new connection (the old
    bl _sql_close                   // fd's close is deferred while this
    str xzr, [x19]                  // process holds locks on the file)
    LA x9, mt_cfg
    ldr x0, [x9, #MT_DB]
    bl _sql_open
    cbz x1, 61f
    mov x0, x1
    bl mt_count_err
    b 79b
61: str x0, [x19]
    LA x9, mt_cfg
    ldr x1, [x9, #MT_CONN_S]
    cbz x1, 1b
    ldr x2, [x9, #MT_CONN_E]
    mov x0, x19
    mov x3, #0
    mov x4, x23
    bl mt_lines
    cbnz x0, 79b
    b 1b

// code mt_exec(db, ptr, len, it, tnum) — one statement ($T, $I replaced),
// stepped to the end; 0 or the SQLite result code
mt_exec:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    mov x9, #11                     // "$I" (2 bytes) → at most 20 digits
    mul x0, x21, x9
    add x0, x0, #64
    bl _arena_alloc
    cbz x0, 90f
    mov x24, x0
    mov x25, x0                     // dst
    mov x26, #0
1:  cmp x26, x21
    b.hs 5f
    ldrb w9, [x20, x26]
    add x26, x26, #1
    cmp w9, #'$'
    b.ne 4f
    cmp x26, x21
    b.hs 4f
    ldrb w10, [x20, x26]
    cmp w10, #'T'
    b.ne 2f
    add x26, x26, #1
    mov x0, x25
    mov x1, x23
    bl _buf_uint
    mov x25, x0
    b 1b
2:  cmp w10, #'I'
    b.ne 4f
    add x26, x26, #1
    mov x0, x25
    mov x1, x22
    bl _buf_uint
    mov x25, x0
    b 1b
4:  strb w9, [x25], #1
    b 1b
5:  strb wzr, [x25]
    mov x0, x19
    mov x1, x24
    sub x2, x25, x24
    bl _sql_prepare                 // (stmt, err)
    cbnz x1, 91f
    cbz x0, 80f
    mov x26, x0
6:  mov x0, x26
    bl _sql_step
    cmp x0, #SQ_ROW
    b.eq 6b
    mov x27, x0
    mov x0, x26
    bl _sql_finalize
    cmp x27, #SQ_DONE
    b.eq 80f
    mov x0, x27
    LEAVE
80: mov x0, #0
    LEAVE
90: mov x0, #SQ_NOMEM
    LEAVE
91: mov x0, x1
    LEAVE
