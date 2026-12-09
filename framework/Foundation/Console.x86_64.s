# ============================================================================
#  Illuminate\Foundation\Console — x86-64 port of Console.arm64.s.
#
#    laravel tinker --execute=<expr>   evaluate one expression, print its
#                                      json_encode + "\n" (the DB test entry)
#    laravel db:sql <file|->           run raw SQL (Database/Sqlite/Api _sql_cli)
#    laravel migrate[:fresh|:rollback|:status], db:seed          (not yet: exit 2)
#    laravel __selftest [path]         file syscalls + heap self test (hidden)
#    laravel db:dump [--all] [--check] [--reread] <file>  every b-tree as JSON lines (hidden;
#                                      the D2 storage oracle, Database/Sqlite/Dump)
#
#  int _console_command(argc, argv) → exit status, or -1 when argv[1] is not
#  one of these commands.
# ============================================================================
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
    .quad _sqlfn_name, _sqlfn_command   # hidden: SQL function library test hook (Database/Sqlite/FuncTest)
    .quad _btw_name, _btw_command       # hidden: storage write-layer test hook (Database/Sqlite/WriteTest)
    .quad _mt_name, _mt_command         # hidden: SQL engine thread test hook (Database/Sqlite/ThreadTest)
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

#   rbx argc, r12 argv, r13 table cursor, r14 handler
FN _console_command
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov rax, -1
    cmp rbx, 2
    jl 9f
    lea r13, [rip + l_console_table]
1:  mov rsi, qword ptr [r13]
    mov r14, qword ptr [r13 + 8]
    add r13, 16
    mov rax, -1
    test rsi, rsi
    jz 9f
    mov rdi, qword ptr [r12 + 8]
    call _str_cmp_eq
    test rax, rax
    jz 1b
    mov rdi, rbx
    mov rsi, r12
    call r14
9:  LEAVE

# void _eprint_cstr(cstr) — to stderr
FN _eprint_cstr
    push rbx
    mov rbx, rdi
    call _str_len
    mov rdx, rax
    mov rsi, rbx
    mov edi, 2
    call _write_all
    pop rbx
    ret

# migrate, migrate:fresh, migrate:rollback, migrate:status, db:seed
Lc_pending:
    ENTER
    mov rdi, qword ptr [rsi + 8]
    call _eprint_cstr
    LSTR rdi, ": not implemented yet\n"
    call _eprint_cstr
    mov eax, 2
    LEAVE

# ---------------------------------------------------------------------------
#  db:sql <file|-> — reads the SQL text (stdin for "-") and runs it on
#  $DB_DATABASE (default database/database.sqlite) through _sql_cli.
#  rbx path, r12 buffer, r13 bytes read
# ---------------------------------------------------------------------------
Lc_dbsql:
    ENTER
    cmp rdi, 3
    jl 8f
    mov rbx, qword ptr [rsi + 16]
    call _arena_reset
    mov rdi, rbx
    LSTR rsi, "-"
    call _str_cmp_eq
    test rax, rax
    jz 1f
    xor edi, edi                            # stdin, any size (phase M: was 1 MiB)
    call _fd_read_heap
    test rax, rax
    jz 7f
    mov r12, rax
    mov r13, rdx
    jmp 3f
1:  mov rdi, rbx                            # (was _file_read: the arena)
    call _file_read_heap
    test rax, rax
    jz 7f
    mov r12, rax
    mov r13, rdx
3:  LSTR rdi, "DB_DATABASE"            # the database: $DB_DATABASE
    call _getenv
    test rax, rax
    jnz 4f
    LSTR rax, "database/database.sqlite"
4:  mov rdi, rax
    mov rsi, r12
    mov rdx, r13
    call _sql_cli                   # Database/Sqlite/Api
    LEAVE
7:  LSTR rdi, "db:sql: cannot read "
    call _eprint_cstr
    mov rdi, rbx
    call _eprint_cstr
    LSTR rdi, "\n"
    call _eprint_cstr
    mov eax, 1
    LEAVE
8:  LSTR rdi, "Usage: laravel db:sql <file|->\n"
    call _eprint_cstr
    mov eax, 1
    LEAVE

# ---------------------------------------------------------------------------
#  tinker --execute=<expr> (or --execute <expr>): evaluate one expression
#  with the Blade expression engine, print json_encode(result) and "\n".
#  Trailing `;` are allowed. An engine error goes to stderr, exit 1.
#    rbx argc, r12 argv, r13 arg index, r14 expr ptr, r15 expr len
# ---------------------------------------------------------------------------
Lc_tinker:
    ENTER
    mov rbx, rdi
    mov r12, rsi
    mov r13d, 2
1:  cmp r13, rbx
    jge 8f
    mov r14, qword ptr [r12 + r13 * 8]
    inc r13
    mov rdi, r14
    LSTR rsi, "--execute"
    call _str_cmp_eq
    test rax, rax
    jz 2f
    cmp r13, rbx                            # --execute <expr>
    jge 8f
    mov r14, qword ptr [r12 + r13 * 8]
    jmp 3f
2:  mov rdi, r14
    call _str_len
    mov rsi, rax
    mov rdi, r14
    LSTR rdx, "--execute="
    call _slice_starts_cstr
    test rax, rax
    jz 1b
    add r14, 10
3:  mov rdi, r14
    call _str_len
    mov rsi, rax
    mov rdi, r14
4:  call _trim                              # strip trailing ';' (and spaces)
    test rdx, rdx
    jz 5f
    cmp byte ptr [rax + rdx - 1], 59
    jne 5f
    mov rdi, rax
    lea rsi, [rdx - 1]
    jmp 4b
5:  mov r14, rax
    mov r15, rdx
    call _arena_reset
    call _response_reset
    call _view_reset
    call _session_reset
    mov qword ptr fs:[T_val_error], 0
    sub rsp, MEMJMP_SIZE                    # PHP's fatal "Allowed memory size ...":
    mov rdi, rsp                            # logged on stderr, exit status 255
    call _mem_catch
    test rax, rax
    jnz 9f
    mov rdi, r14
    mov rsi, r15
    call _expr_eval
    cmp qword ptr fs:[T_val_error], 0
    jne 61f
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    call _val_json
    mov rdi, rax
    mov rsi, rdx
    call _print
    LSTR rdi, "\n"
    call _print_cstr
    call _mem_uncatch
    xor eax, eax
    LEAVE
9:  call _mem_fatal_log
    mov eax, 255
    LEAVE
61: call _mem_uncatch
6:  LSTR rdi, "tinker: "
    call _eprint_cstr
    mov rdi, qword ptr fs:[T_val_error]
    call _eprint_cstr
    LSTR rdi, "\n"
    call _eprint_cstr
    mov eax, 1
    LEAVE
8:  LSTR rdi, "Usage: laravel tinker --execute=<expression>\n"
    call _eprint_cstr
    mov eax, 1
    LEAVE

# ---------------------------------------------------------------------------
#  __selftest [path] — exercises the database file layer and the persistent
#  heap; prints one line per check, exit 0 when all pass.
#    rbx path   r12 fd   r13 scratch buffer (64 B at [rsp])   r14, r15 temps
# ---------------------------------------------------------------------------
BSS _st_fails, 8, 3
BSS _st_ptrs, 512, 3
BSS _st_sizes, 512, 3

# st_check(ok, name) — prints "  ok name" / "  FAIL name", counts failures
st_check:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov r12, rsi
    LSTR rdi, "  ok   "
    test rbx, rbx
    jnz 1f
    inc qword ptr [rip + _st_fails]
    LSTR rdi, "  FAIL "
1:  call _print_cstr
    mov rdi, r12
    call _print_cstr
    LSTR rdi, "\n"
    call _print_cstr
    add rsp, 8
    pop r12
    pop rbx
    ret

# CHECK cc, "name" — after a cmp (cc: an x86 condition code suffix)
.macro CHECK cc, name
    set\cc al
    movzx edi, al
    LSTR rsi, "\name"
    call st_check
.endm

# CALL4 fn, a, b, c, d — load the four argument registers, call
.macro CALL4 fn, a, b, c, d
    mov rdi, \a
    mov rsi, \b
    mov rdx, \c
    mov rcx, \d
    call \fn
.endm

Lc_selftest:
    ENTER 64
    mov r13, rsp
    LSTR rbx, "/tmp/laravel-assembly-selftest.db"
    cmp rdi, 3
    jl 1f
    mov rbx, qword ptr [rsi + 16]
1:  mov qword ptr [rip + _st_fails], 0
    mov rdi, rbx
    call _sys_unlink                        # leftovers from an earlier run

    # --- files ----------------------------------------------------------
    mov rdi, rbx
    mov esi, O_RDWR | O_CREAT | O_EXCL
    mov edx, 0x1a4                          # 0644
    call _open3
    mov r12, rax
    cmp rax, 0
    CHECK ge, "open3 O_CREAT|O_EXCL creates the file"
    mov rdi, rbx
    mov esi, O_RDWR | O_CREAT | O_EXCL
    mov edx, 0x1a4
    call _open3
    cmp rax, -EEXIST
    CHECK e, "open3 O_EXCL on an existing file = -EEXIST"
    LSTR r14, "hello"
    CALL4 _sys_pwrite, r12, r14, 5, 0
    cmp rax, 5
    CHECK e, "pwrite 5 bytes at 0"
    LSTR r14, "world"
    CALL4 _sys_pwrite, r12, r14, 5, 4096
    cmp rax, 5
    CHECK e, "pwrite 5 bytes at 4096"
    mov rdi, r12
    call _fstat_size
    cmp rax, 4101
    CHECK e, "fstat_size = 4101"
    CALL4 _sys_pread, r12, r13, 5, 4096
    cmp rax, 5
    CHECK e, "pread 5 bytes at 4096"
    mov rdi, r13
    mov esi, 5
    LSTR rdx, "world"
    call _slice_eq_cstr
    cmp rax, 1
    CHECK e, "pread data = world"
    CALL4 _sys_pread, r12, r13, 4, 1
    mov rdi, r13
    mov esi, 4
    LSTR rdx, "ello"
    call _slice_eq_cstr
    cmp rax, 1
    CHECK e, "pread 4 bytes at 1 = ello"
    mov qword ptr [r13], -1
    mov qword ptr [r13 + 8], -1
    CALL4 _sys_pread, r12, r13, 16, 100
    mov rcx, qword ptr [r13]
    or rcx, qword ptr [r13 + 8]
    sub rax, 16
    or rax, rcx
    CHECK z, "pread inside the hole reads zeros"
    CALL4 _sys_pread, r12, r13, 16, 8192
    cmp rax, 0
    CHECK e, "pread past EOF = 0"
    mov rdi, r12
    call _sys_fsync
    cmp rax, 0
    CHECK e, "fsync"
    mov rdi, r12
    mov esi, 3
    call _sys_ftruncate
    cmp rax, 0
    CHECK e, "ftruncate to 3"
    mov rdi, r12
    call _fstat_size
    cmp rax, 3
    CHECK e, "fstat_size after ftruncate = 3"
    CALL4 _fcntl_lock, r12, F_WRLCK, 0, 1
    cmp rax, 0
    CHECK e, "fcntl_lock F_WRLCK [0,1)"
    CALL4 _fcntl_lock, r12, F_RDLCK, 1, 510
    cmp rax, 0
    CHECK e, "fcntl_lock F_RDLCK [1,511)"
    CALL4 _fcntl_lock, r12, F_UNLCK, 0, 0
    cmp rax, 0
    CHECK e, "fcntl_lock F_UNLCK whole file"
    CALL4 _fcntl_lock, -1, F_WRLCK, 0, 1
    cmp rax, -EBADF
    CHECK e, "fcntl_lock on a bad fd = -EBADF"
    CALL4 _sys_pread, -1, r13, 1, 0
    cmp rax, -EBADF
    CHECK e, "pread on a bad fd = -EBADF"
    mov rdi, -1
    call _fstat_size
    cmp rax, -EBADF
    CHECK e, "fstat_size on a bad fd = -EBADF"
    mov rdi, r12
    call _close
    mov rdi, rbx
    mov esi, O_RDONLY
    xor edx, edx
    call _open3
    mov r12, rax
    CALL4 _sys_pread, r12, r13, 16, 0
    cmp rax, 3
    CHECK e, "reopen O_RDONLY, pread = 3 bytes"
    mov rdi, r13
    mov esi, 3
    LSTR rdx, "hel"
    call _slice_eq_cstr
    cmp rax, 1
    CHECK e, "data survives = hel"
    LSTR r14, "x"
    CALL4 _sys_pwrite, r12, r14, 1, 0
    cmp rax, 0
    CHECK l, "pwrite on an O_RDONLY fd fails"
    mov rdi, r12
    call _close
    mov rdi, rbx
    call _sys_unlink
    cmp rax, 0
    CHECK e, "unlink"
    mov rdi, rbx
    call _sys_unlink
    cmp rax, -ENOENT
    CHECK e, "unlink again = -ENOENT"
    mov rdi, rbx
    mov esi, O_RDONLY
    xor edx, edx
    call _open3
    cmp rax, -ENOENT
    CHECK e, "open3 a missing file = -ENOENT"
    mov rdi, rbx
    mov esi, O_RDONLY
    call _open
    cmp eax, 0
    CHECK l, "two-argument _open still works (missing file fails)"

    # --- clock ----------------------------------------------------------
    call _now_us
    mov r14, rax
    xor edi, edi
    call _time
    mov r15, rax
    call _now_us
    cmp rax, r14
    CHECK ae, "now_us is monotone across two calls"
    mov rax, r14
    xor edx, edx
    mov ecx, 1000000
    div rcx                                 # seconds
    sub r15, rax
    add r15, 2
    cmp r15, 4
    CHECK b, "now_us / 1e6 is within 2 s of time()"

    # --- heap -----------------------------------------------------------
    mov edi, 1
    call _heap_alloc
    mov r14, rax
    xor edi, edi
    test rax, rax
    jz 2f
    test al, 15
    setz dil
2:  LSTR rsi, "heap_alloc(1) is non-null and 16-aligned"
    call st_check
    call _heap_stats
    sub rax, 16
    sub rcx, 1
    or rax, rcx
    CHECK z, "heap_stats counts the block"
    mov rdi, r14
    call _heap_free
    mov edi, 1
    call _heap_alloc
    mov r15, rax
    cmp rax, r14
    CHECK e, "a freed small block is reused"
    mov rdi, r15
    call _heap_free
    mov r15, qword ptr [rip + _heap_bad_frees]
    mov rdi, r14
    call _heap_free                         # double free
    mov rdi, r13
    call _heap_free                         # not a heap pointer
    mov rax, qword ptr [rip + _heap_bad_frees]
    sub rax, r15
    cmp rax, 2
    CHECK e, "double / foreign frees are ignored and counted"
    mov edi, 0x2000000
    call _heap_alloc
    cmp rax, 0
    CHECK e, "heap_alloc(32 MiB) = 0"
    # large blocks: a run of their own, back to the chunk pool when freed
    #   [rsp+16] live chunk bytes before  [rsp+24] the block
    call _mem_stats
    mov qword ptr [rsp + 16], rax
    mov edi, 0x19000                        # 100 KiB → a 128 KiB run
    call _heap_alloc
    mov qword ptr [rsp + 24], rax
    call _mem_stats
    sub rax, qword ptr [rsp + 16]
    cmp rax, 0x20000
    CHECK e, "a large block takes a 128 KiB run from the chunk pool"
    mov rdi, qword ptr [rsp + 24]
    call _heap_free
    call _mem_stats
    cmp rax, qword ptr [rsp + 16]
    CHECK e, "freeing it returns the run to the pool"
    mov edi, 0x19000
    call _heap_alloc
    mov r14, rax
    cmp rax, qword ptr [rsp + 24]
    CHECK e, "the freed run is reused (warm list)"
    mov rdi, r14
    call _heap_free
    mov edi, 0x1000001                      # above MEMORY_ITEM_MAX (16 MiB)
    call _heap_alloc
    cmp rax, 0
    CHECK e, "heap_alloc above MEMORY_ITEM_MAX = 0"
    # the arena: a 3 MiB allocation and 4 MiB of 1 KiB ones grow it past
    # its first block; a reset gives everything but the first block back
    mov edi, 16
    call _arena_alloc
    call _arena_reset
    call _mem_stats
    mov qword ptr [rsp + 16], rax
    mov edi, 0x300000
    call _arena_alloc
    mov qword ptr [rsp + 24], rax
    xor r15d, r15d
1:  mov edi, 0x400
    call _arena_alloc
    test rax, rax
    jz 11f
    inc r15
    cmp r15, 0x1000
    jb 1b
11: xor edi, edi
    cmp qword ptr [rsp + 24], 0
    je 12f
    cmp r15, 0x1000
    sete dil
12: LSTR rsi, "the arena grows past its first block (3 MiB + 4096 x 1 KiB)"
    call st_check
    call _arena_reset
    call _mem_stats
    cmp rax, qword ptr [rsp + 16]
    CHECK e, "arena_reset returns every block but the first"
    # churn: 64 slots, 20000 steps of an LCG. Each block gets its tag
    # (slot + 1) at offsets 0, size/2 and size-1; those must read 0 right
    # after heap_alloc and the tag right before heap_free.
    #   rbx LCG state, r12 step, r13 failures, r14 slot, r15 r
    mov ebx, 0x1234
    xor r12d, r12d
    xor r13d, r13d
2:  cmp r12, 20000
    jae 6f
    inc r12
    imul rbx, rbx, 1103515245
    add rbx, 12345
    mov r15, rbx
    shr r15, 24                             # r
    mov r14, r15
    and r14, 63                             # slot
    lea rax, [rip + _st_ptrs]
    mov rdi, qword ptr [rax + r14 * 8]
    test rdi, rdi
    jz 3f
    lea rax, [rip + _st_sizes]
    mov rsi, qword ptr [rax + r14 * 8]      # size
    lea ecx, [r14 + 1]                      # tag
    mov rdx, rsi
    shr rdx, 1
    xor eax, eax
    cmp byte ptr [rdi], cl
    setne al
    add r13, rax
    cmp byte ptr [rdi + rdx], cl
    setne al
    add r13, rax
    cmp byte ptr [rdi + rsi - 1], cl
    setne al
    add r13, rax
    call _heap_free
    lea rax, [rip + _st_ptrs]
    mov qword ptr [rax + r14 * 8], 0
    jmp 2b
3:  mov rax, r15                            # 1/16 large, 3/16 up to 64 KiB, else small
    shr rax, 6
    and eax, 15
    mov rdi, r15
    shr rdi, 10
    mov rdx, rdi
    and edi, 0xff
    cmp eax, 4
    jae 4f
    mov rdi, rdx
    and edi, 0xffff
    test eax, eax
    jnz 4f
    mov rdi, rdx
    and edi, 0x1ffff
    add edi, 0x10000
4:  inc rdi                                 # size
    lea rax, [rip + _st_sizes]
    mov qword ptr [rax + r14 * 8], rdi
    call _heap_alloc
    test rax, rax
    jz 5f
    lea rcx, [rip + _st_ptrs]
    mov qword ptr [rcx + r14 * 8], rax
    lea rcx, [rip + _st_sizes]
    mov rsi, qword ptr [rcx + r14 * 8]
    test al, 15
    setnz cl
    movzx ecx, cl
    add r13, rcx
    mov rdx, rsi
    shr rdx, 1
    movzx ecx, byte ptr [rax]
    or cl, byte ptr [rax + rdx]
    or cl, byte ptr [rax + rsi - 1]
    setnz cl
    movzx ecx, cl
    add r13, rcx
    lea ecx, [r14 + 1]
    mov byte ptr [rax], cl
    mov byte ptr [rax + rdx], cl
    mov byte ptr [rax + rsi - 1], cl
    jmp 2b
5:  inc r13                                 # out of memory: a failure here
    jmp 2b
6:  cmp r13, 0
    CHECK e, "heap churn: 20000 alloc/free steps, zeroed blocks, contents intact"
    xor r14d, r14d
7:  lea rax, [rip + _st_ptrs]
    mov rdi, qword ptr [rax + r14 * 8]
    mov qword ptr [rax + r14 * 8], 0
    call _heap_free                         # 0 is a no-op
    inc r14
    cmp r14, 64
    jb 7b
    call _heap_stats
    or rax, rcx
    CHECK z, "heap_stats: nothing live after freeing everything"

    xor eax, eax
    cmp qword ptr [rip + _st_fails], 0
    setne al
    LEAVE
