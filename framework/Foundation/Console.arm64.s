// ============================================================================
//  Illuminate\Foundation\Console — the artisan commands that run outside the
//  HTTP server (the Console Kernel's command table; _main asks it first).
//
//    laravel tinker --execute=<expr>   evaluate one expression, print its
//                                      json_encode + "\n" (the DB test entry)
//    laravel db:sql <file|->           run raw SQL               (not yet: exit 2)
//    laravel migrate[:fresh|:rollback|:status], db:seed          (not yet: exit 2)
//    laravel __selftest [path]         file syscalls + heap self test (hidden)
//    laravel db:dump [--all] [--check] [--reread] <file>  every b-tree as JSON lines (hidden;
//                                      the D2 storage oracle, Database/Sqlite/Dump)
//
//  int _console_command(argc, argv) → exit status, or -1 when argv[1] is not
//  one of these commands.
// ============================================================================
.include "laravel.inc"
.include "mem.inc"

SECTION_CONST
.p2align 3
l_console_table:
    .quad c_tinker,   Lc_tinker
    .quad c_dbsql,    Lc_dbsql
    .quad c_migrate,  Lc_pending
    .quad c_mfresh,   Lc_pending
    .quad c_mrollb,   Lc_pending
    .quad c_mstatus,  Lc_pending
    .quad c_dbseed,   Lc_pending
    .quad c_selftest, Lc_selftest
    .quad c_dbdump,   _db_dump_command
    .quad _sqlfn_name, _sqlfn_command   // hidden: SQL function library test hook (Database/Sqlite/FuncTest)
    .quad _btw_name, _btw_command       // hidden: storage write-layer test hook (Database/Sqlite/WriteTest)
    .quad _mt_name, _mt_command         // hidden: SQL engine thread test hook (Database/Sqlite/ThreadTest)
    .quad 0, 0

SECTION_CSTRING
c_tinker:   .asciz "tinker"
c_dbsql:    .asciz "db:sql"
c_migrate:  .asciz "migrate"
c_mfresh:   .asciz "migrate:fresh"
c_mrollb:   .asciz "migrate:rollback"
c_mstatus:  .asciz "migrate:status"
c_dbseed:   .asciz "db:seed"
c_selftest: .asciz "__selftest"
c_dbdump:   .asciz "db:dump"


FN _console_command
    ENTER
    mov x19, x0                     // argc
    mov x20, x1                     // argv
    mov x0, #-1
    cmp x19, #2
    b.lt 9f
    LA x21, l_console_table
1:  ldp x22, x23, [x21], #16
    mov x0, #-1
    cbz x22, 9f
    ldr x0, [x20, #8]
    mov x1, x22
    bl _str_cmp_eq
    cbz x0, 1b
    mov x0, x19
    mov x1, x20
    blr x23
9:  LEAVE

// void _eprint_cstr(cstr) — to stderr
FN _eprint_cstr
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    bl _str_len
    mov x2, x0
    mov x1, x19
    mov x0, #2
    bl _write_all
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// migrate, migrate:fresh, migrate:rollback, migrate:status, db:seed
Lc_pending:
    ENTER
    ldr x0, [x1, #8]
    bl _eprint_cstr
    LSTR x0, ": not implemented yet\n"
    bl _eprint_cstr
    mov x0, #2
    LEAVE

// ---------------------------------------------------------------------------
//  db:sql <file|-> — reads the SQL text (stdin for "-"); the engine comes
//  in a later phase.
// ---------------------------------------------------------------------------
Lc_dbsql:
    ENTER
    cmp x0, #3
    b.lt 8f
    ldr x19, [x1, #16]
    bl _arena_reset
    mov x0, x19
    LSTR x1, "-"
    bl _str_cmp_eq
    cbz x0, 1f
    mov x0, #0                      // stdin, any size (phase M: was 1 MiB)
    bl _fd_read_heap
    cbz x0, 7f
    mov x20, x0
    mov x21, x1
    b 3f
1:  mov x0, x19                     // (was _file_read: the arena)
    bl _file_read_heap
    cbz x0, 7f
    mov x20, x0
    mov x21, x1
3:  LSTR x0, "DB_DATABASE"           // the database: $DB_DATABASE
    bl _getenv
    cbnz x0, 4f
    LSTR x0, "database/database.sqlite"
4:  mov x1, x20
    mov x2, x21
    bl _sql_cli                     // Database/Sqlite/Api
    LEAVE
7:  LSTR x0, "db:sql: cannot read "
    bl _eprint_cstr
    mov x0, x19
    bl _eprint_cstr
    LSTR x0, "\n"
    bl _eprint_cstr
    mov x0, #1
    LEAVE
8:  LSTR x0, "Usage: laravel db:sql <file|->\n"
    bl _eprint_cstr
    mov x0, #1
    LEAVE

// ---------------------------------------------------------------------------
//  tinker --execute=<expr> (or --execute <expr>): evaluate one expression
//  with the Blade expression engine, print json_encode(result) and "\n".
//  Trailing `;` are allowed. An engine error goes to stderr, exit 1.
// ---------------------------------------------------------------------------
Lc_tinker:
    ENTER
    mov x19, x0                     // argc
    mov x20, x1                     // argv
    mov x21, #2                     // arg index
1:  cmp x21, x19
    b.ge 8f
    ldr x22, [x20, x21, lsl #3]
    add x21, x21, #1
    mov x0, x22
    LSTR x1, "--execute"
    bl _str_cmp_eq
    cbz x0, 2f
    cmp x21, x19                    // --execute <expr>
    b.ge 8f
    ldr x22, [x20, x21, lsl #3]
    b 3f
2:  mov x0, x22
    bl _str_len
    mov x1, x0
    mov x0, x22
    LSTR x2, "--execute="
    bl _slice_starts_cstr
    cbz x0, 1b
    add x22, x22, #10
3:  mov x0, x22
    bl _str_len
    mov x1, x0
    mov x0, x22
4:  bl _trim                        // strip trailing ';' (and spaces)
    cbz x1, 5f
    sub x9, x1, #1
    ldrb w10, [x0, x9]
    cmp w10, #59
    b.ne 5f
    mov x1, x9
    b 4b
5:  mov x22, x0
    mov x23, x1
    bl _arena_reset
    bl _response_reset
    bl _view_reset
    bl _session_reset
    TSTG xzr, T_val_error, x9
    sub sp, sp, #MEMJMP_SIZE        // PHP's fatal "Allowed memory size …":
    mov x0, sp                      // logged on stderr, exit status 255
    bl _mem_catch
    cbnz x0, 9f
    mov x0, x22
    mov x1, x23
    bl _expr_eval
    TLDG x9, T_val_error
    cbnz x9, 61f
    bl _val_json
    bl _print
    LSTR x0, "\n"
    bl _print_cstr
    bl _mem_uncatch
    add sp, sp, #MEMJMP_SIZE
    mov x0, #0
    LEAVE
9:  bl _mem_fatal_log
    add sp, sp, #MEMJMP_SIZE
    mov x0, #255
    LEAVE
61: bl _mem_uncatch
    add sp, sp, #MEMJMP_SIZE
6:  LSTR x0, "tinker: "
    bl _eprint_cstr
    TLDG x0, T_val_error
    bl _eprint_cstr
    LSTR x0, "\n"
    bl _eprint_cstr
    mov x0, #1
    LEAVE
8:  LSTR x0, "Usage: laravel tinker --execute=<expression>\n"
    bl _eprint_cstr
    mov x0, #1
    LEAVE

// ---------------------------------------------------------------------------
//  __selftest [path] — exercises the database file layer and the persistent
//  heap; prints one line per check, exit 0 when all pass.
//    x19 path   x20 fd   x21 scratch buffer (64 B on the stack)
// ---------------------------------------------------------------------------
BSS _st_fails, 8, 3
BSS _st_ptrs, 512, 3
BSS _st_sizes, 512, 3

// st_check(ok, name) — prints "  ok name" / "  FAIL name", counts failures
st_check:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov x19, x0
    mov x20, x1
    LSTR x0, "  ok   "
    cbnz x19, 1f
    LA x9, _st_fails
    ldr x10, [x9]
    add x10, x10, #1
    str x10, [x9]
    LSTR x0, "  FAIL "
1:  bl _print_cstr
    mov x0, x20
    bl _print_cstr
    LSTR x0, "\n"
    bl _print_cstr
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// MOV32 reg, imm — any 32-bit constant
.macro MOV32 reg, imm
    movz \reg, #((\imm) & 0xffff)
    movk \reg, #(((\imm) >> 16) & 0xffff), lsl #16
.endm

// CHECK cond, "name" — after a cmp
.macro CHECK cond, name
    cset x0, \cond
    LSTR x1, "\name"
    bl st_check
.endm

Lc_selftest:
    ENTER
    sub sp, sp, #64
    mov x21, sp
    LSTR x19, "/tmp/laravel-assembly-selftest.db"
    cmp x0, #3
    b.lt 1f
    ldr x19, [x1, #16]
1:  STG xzr, _st_fails, x9
    mov x0, x19
    bl _sys_unlink                  // leftovers from an earlier run

    // --- files ----------------------------------------------------------
    mov x0, x19
    mov x1, #(O_RDWR | O_CREAT | O_EXCL)
    mov x2, #0x1a4                  // 0644
    bl _open3
    mov x20, x0
    cmp x20, #0
    CHECK ge, "open3 O_CREAT|O_EXCL creates the file"
    mov x0, x19
    mov x1, #(O_RDWR | O_CREAT | O_EXCL)
    mov x2, #0x1a4
    bl _open3
    cmn x0, #EEXIST
    CHECK eq, "open3 O_EXCL on an existing file = -EEXIST"
    mov x0, x20
    LSTR x1, "hello"
    mov x2, #5
    mov x3, #0
    bl _sys_pwrite
    cmp x0, #5
    CHECK eq, "pwrite 5 bytes at 0"
    mov x0, x20
    LSTR x1, "world"
    mov x2, #5
    mov x3, #4096
    bl _sys_pwrite
    cmp x0, #5
    CHECK eq, "pwrite 5 bytes at 4096"
    mov x0, x20
    bl _fstat_size
    mov x9, #4101
    cmp x0, x9
    CHECK eq, "fstat_size = 4101"
    mov x0, x20
    mov x1, x21
    mov x2, #5
    mov x3, #4096
    bl _sys_pread
    cmp x0, #5
    CHECK eq, "pread 5 bytes at 4096"
    mov x0, x21
    mov x1, #5
    LSTR x2, "world"
    bl _slice_eq_cstr
    cmp x0, #1
    CHECK eq, "pread data = world"
    mov x0, x20
    mov x1, x21
    mov x2, #4
    mov x3, #1
    bl _sys_pread
    mov x0, x21
    mov x1, #4
    LSTR x2, "ello"
    bl _slice_eq_cstr
    cmp x0, #1
    CHECK eq, "pread 4 bytes at 1 = ello"
    mov x9, #-1
    stp x9, x9, [x21]
    mov x0, x20
    mov x1, x21
    mov x2, #16
    mov x3, #100
    bl _sys_pread
    ldp x9, x10, [x21]
    orr x9, x9, x10
    cmp x0, #16
    ccmp x9, #0, #0, eq
    CHECK eq, "pread inside the hole reads zeros"
    mov x0, x20
    mov x1, x21
    mov x2, #16
    mov x3, #8192
    bl _sys_pread
    cmp x0, #0
    CHECK eq, "pread past EOF = 0"
    mov x0, x20
    bl _sys_fsync
    cmp x0, #0
    CHECK eq, "fsync"
    mov x0, x20
    mov x1, #3
    bl _sys_ftruncate
    cmp x0, #0
    CHECK eq, "ftruncate to 3"
    mov x0, x20
    bl _fstat_size
    cmp x0, #3
    CHECK eq, "fstat_size after ftruncate = 3"
    mov x0, x20
    mov x1, #F_WRLCK
    mov x2, #0
    mov x3, #1
    bl _fcntl_lock
    cmp x0, #0
    CHECK eq, "fcntl_lock F_WRLCK [0,1)"
    mov x0, x20
    mov x1, #F_RDLCK
    mov x2, #1
    mov x3, #510
    bl _fcntl_lock
    cmp x0, #0
    CHECK eq, "fcntl_lock F_RDLCK [1,511)"
    mov x0, x20
    mov x1, #F_UNLCK
    mov x2, #0
    mov x3, #0
    bl _fcntl_lock
    cmp x0, #0
    CHECK eq, "fcntl_lock F_UNLCK whole file"
    mov x0, #-1
    mov x1, #F_WRLCK
    mov x2, #0
    mov x3, #1
    bl _fcntl_lock
    cmn x0, #EBADF
    CHECK eq, "fcntl_lock on a bad fd = -EBADF"
    mov x0, #-1
    mov x1, x21
    mov x2, #1
    mov x3, #0
    bl _sys_pread
    cmn x0, #EBADF
    CHECK eq, "pread on a bad fd = -EBADF"
    mov x0, #-1
    bl _fstat_size
    cmn x0, #EBADF
    CHECK eq, "fstat_size on a bad fd = -EBADF"
    mov x0, x20
    bl _close
    mov x0, x19
    mov x1, #O_RDONLY
    mov x2, #0
    bl _open3
    mov x20, x0
    mov x1, x21
    mov x2, #16
    mov x3, #0
    bl _sys_pread
    cmp x0, #3
    CHECK eq, "reopen O_RDONLY, pread = 3 bytes"
    mov x0, x21
    mov x1, #3
    LSTR x2, "hel"
    bl _slice_eq_cstr
    cmp x0, #1
    CHECK eq, "data survives = hel"
    mov x0, x20
    LSTR x1, "x"
    mov x2, #1
    mov x3, #0
    bl _sys_pwrite
    cmp x0, #0
    CHECK lt, "pwrite on an O_RDONLY fd fails"
    mov x0, x20
    bl _close
    mov x0, x19
    bl _sys_unlink
    cmp x0, #0
    CHECK eq, "unlink"
    mov x0, x19
    bl _sys_unlink
    cmn x0, #ENOENT
    CHECK eq, "unlink again = -ENOENT"
    mov x0, x19
    mov x1, #O_RDONLY
    mov x2, #0
    bl _open3
    cmn x0, #ENOENT
    CHECK eq, "open3 a missing file = -ENOENT"
    mov x0, x19
    mov x1, #O_RDONLY
    bl _open
    cmp x0, #0
    CHECK lt, "two-argument _open still works (missing file fails)"

    // --- clock ----------------------------------------------------------
    bl _now_us
    mov x22, x0
    mov x0, #0
    bl _time
    mov x23, x0
    bl _now_us
    cmp x0, x22
    CHECK hs, "now_us is monotone across two calls"
    mov x9, #0x4240
    movk x9, #0xf, lsl #16
    udiv x10, x22, x9               // seconds
    sub x10, x23, x10
    add x10, x10, #2
    cmp x10, #4
    CHECK lo, "now_us / 1e6 is within 2 s of time()"

    // --- heap -----------------------------------------------------------
    mov x0, #1
    bl _heap_alloc
    mov x23, x0
    tst x0, #15
    ccmp x0, #0, #4, eq
    CHECK ne, "heap_alloc(1) is non-null and 16-aligned"
    bl _heap_stats
    cmp x0, #16
    ccmp x2, #1, #0, eq
    CHECK eq, "heap_stats counts the block"
    mov x0, x23
    bl _heap_free
    mov x0, #1
    bl _heap_alloc
    mov x24, x0
    cmp x0, x23
    CHECK eq, "a freed small block is reused"
    mov x0, x24
    bl _heap_free
    LDG x24, _heap_bad_frees
    mov x0, x23
    bl _heap_free                   // double free
    mov x0, x21
    bl _heap_free                   // not a heap pointer
    LDG x9, _heap_bad_frees
    sub x9, x9, x24
    cmp x9, #2
    CHECK eq, "double / foreign frees are ignored and counted"
    mov x0, #0x2000000
    bl _heap_alloc
    cmp x0, #0
    CHECK eq, "heap_alloc(32 MiB) = 0"
    // large blocks: a run of their own, back to the chunk pool when freed
    bl _mem_stats
    mov x27, x0                     // live chunk bytes before
    MOV32 x0, 0x19000               // 100 KiB → a 128 KiB run
    bl _heap_alloc
    mov x25, x0
    bl _mem_stats
    sub x9, x0, x27
    cmp x9, #0x20000
    CHECK eq, "a large block takes a 128 KiB run from the chunk pool"
    mov x0, x25
    bl _heap_free
    bl _mem_stats
    cmp x0, x27
    CHECK eq, "freeing it returns the run to the pool"
    MOV32 x0, 0x19000
    bl _heap_alloc
    mov x26, x0
    cmp x0, x25
    CHECK eq, "the freed run is reused (warm list)"
    mov x0, x26
    bl _heap_free
    MOV32 x0, 0x1000001             // above MEMORY_ITEM_MAX (16 MiB)
    bl _heap_alloc
    cmp x0, #0
    CHECK eq, "heap_alloc above MEMORY_ITEM_MAX = 0"
    // the arena: a 3 MiB allocation and 4 MiB of 1 KiB ones grow it past
    // its first block; a reset gives everything but the first block back
    mov x0, #16
    bl _arena_alloc
    bl _arena_reset
    bl _mem_stats
    mov x27, x0
    mov x0, #0x300000
    bl _arena_alloc
    mov x25, x0
    mov x26, #0
1:  mov x0, #0x400
    bl _arena_alloc
    cbz x0, 11f
    add x26, x26, #1
    cmp x26, #0x1000
    b.lo 1b
11: mov x9, #0x1000
    cmp x25, #0
    ccmp x26, x9, #0, ne
    CHECK eq, "the arena grows past its first block (3 MiB + 4096 x 1 KiB)"
    bl _arena_reset
    bl _mem_stats
    cmp x0, x27
    CHECK eq, "arena_reset returns every block but the first"
    // churn: 64 slots, 20000 steps of an LCG. Each block gets its tag
    // (slot + 1) at offsets 0, size/2 and size-1; those must read 0 right
    // after heap_alloc and the tag right before heap_free.
    mov x25, #0x1234                // LCG state
    mov x26, #0                     // step
    mov x28, #0                     // failures seen
    LA x23, _st_ptrs
    LA x24, _st_sizes
2:  mov x9, #20000
    cmp x26, x9
    b.hs 6f
    add x26, x26, #1
    mov x9, #0x4e6d
    movk x9, #0x41c6, lsl #16       // 1103515245
    mov x10, #12345
    madd x25, x25, x9, x10
    lsr x22, x25, #24               // r
    and x27, x22, #63               // slot
    ldr x0, [x23, x27, lsl #3]
    cbz x0, 3f
    ldr x1, [x24, x27, lsl #3]      // size
    add w9, w27, #1                 // tag
    ldrb w10, [x0]
    cmp w10, w9
    cinc x28, x28, ne
    lsr x11, x1, #1
    ldrb w10, [x0, x11]
    cmp w10, w9
    cinc x28, x28, ne
    sub x11, x1, #1
    ldrb w10, [x0, x11]
    cmp w10, w9
    cinc x28, x28, ne
    bl _heap_free
    str xzr, [x23, x27, lsl #3]
    b 2b
3:  ubfx x9, x22, #6, #4            // 1/16 large, 3/16 up to 64 KiB, else small
    lsr x10, x22, #10
    and x1, x10, #0xff
    cmp x9, #4
    b.hs 4f
    and x1, x10, #0xffff
    cbnz x9, 4f
    and x1, x10, #0x1ffff
    add x1, x1, #0x10000
4:  add x1, x1, #1                  // size
    str x1, [x24, x27, lsl #3]
    mov x0, x1
    bl _heap_alloc
    cbz x0, 5f
    str x0, [x23, x27, lsl #3]
    ldr x1, [x24, x27, lsl #3]
    tst x0, #15
    cinc x28, x28, ne
    add w9, w27, #1
    lsr x11, x1, #1
    sub x12, x1, #1
    ldrb w10, [x0]
    ldrb w13, [x0, x11]
    orr w10, w10, w13
    ldrb w13, [x0, x12]
    orr w10, w10, w13
    cmp w10, #0
    cinc x28, x28, ne
    strb w9, [x0]
    strb w9, [x0, x11]
    strb w9, [x0, x12]
    b 2b
5:  add x28, x28, #1                // out of memory: a failure here
    b 2b
6:  cmp x28, #0
    CHECK eq, "heap churn: 20000 alloc/free steps, zeroed blocks, contents intact"
    mov x27, #0
7:  ldr x0, [x23, x27, lsl #3]
    str xzr, [x23, x27, lsl #3]
    bl _heap_free                   // 0 is a no-op
    add x27, x27, #1
    cmp x27, #64
    b.lo 7b
    bl _heap_stats
    cmp x0, #0
    ccmp x2, #0, #0, eq
    CHECK eq, "heap_stats: nothing live after freeing everything"

    LDG x9, _st_fails
    cmp x9, #0
    cset x0, ne
    add sp, sp, #64
    LEAVE
