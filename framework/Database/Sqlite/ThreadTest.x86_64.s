# ============================================================================
#  laravel __mt <db> <threads> <script> — hidden concurrency test hook for
#  the SQL engine (x86-64 port of ThreadTest.arm64.s, phase T;
#  tests/db/run.sh mt:*). Starts <threads> real threads; each opens its own
#  connection to <db> (an existing file; 0 bytes = an empty database) and
#  runs a SQL workload. Script sections (one statement per line, '#'
#  comments, blank lines ignored):
#
#    @setup          run once on the main thread before the threads start
#    @conn           run by every thread right after it opens its connection
#    @role <loops>   a workload: thread i runs role (i mod roles) <loops> times
#
#  In statements $T is the thread number (0 ..) and $I the iteration.
#  A statement that fails ends the iteration (ROLLBACK when a transaction
#  is open: the iteration is "aborted"); one prefixed with '?' may fail
#  (its error is counted, the iteration goes on). "!reopen" closes the
#  thread's connection and opens a new one (running @conn again). Errors other than
#  SQLITE_BUSY are echoed to stderr when MT_VERBOSE is set (=2: all).
#  Output (stdout), for run.sh to check against the database afterwards:
#
#    ok <iterations that completed>
#    aborted <iterations ended by an error>
#    err <code> <count>        one line per SQLite result code seen
#    role <r> <completed iterations of role r>
#
#  Threads are created here directly on the Platform layer
#  (_thread_start / _thread_gone), each with its own context region
#  (thread.inc): the hook does not depend on the server's pool.
#  Character constants are hex: '#' starts a comment in x86 GNU as.
# ============================================================================
.include "laravel.inc"
.include "sqlite.inc"
.include "sql.inc"

.equ MAXROLES, 16
.equ MAXTHREADS, 64
# mt_cfg (written by the main thread before any worker starts)
.equ MT_DB, 0
.equ MT_N, 8
.equ MT_NROLES, 16
.equ MT_CONN_S, 24
.equ MT_CONN_E, 32
.equ MT_SETUP_S, 40
.equ MT_SETUP_E, 48
.equ MT_VERBOSE, 56
.equ MT_ROLES, 64                   # MAXROLES x [start, end, loops]
.equ MT_SIZE, (64 + MAXROLES * 24)

BSS mt_cfg, MT_SIZE, 3
BSS mt_ok, 8, 3                     # counters: _atomic_add from the workers
BSS mt_abort, 8, 3
BSS mt_err, (32 * 8), 3
BSS mt_rok, (MAXROLES * 8), 3
BSS mt_ctxs, (MAXTHREADS * 8), 3
BSS mt_dbs, ((MAXTHREADS + 1) * 8), 3   # each thread's DB* (the last: @setup's)

.globl _mt_name
SECTION_CSTRING
_mt_name: .asciz "__mt"
l_rollback: .asciz "ROLLBACK"

SECTION_TEXT

# int _mt_command(argc, argv)
#   rbx argv, r12 mt_cfg, r13 index / &db, r14 scratch
FN _mt_command
    ENTER
    cmp rdi, 5
    jl 97f
    mov rbx, rsi
    LA r12, mt_cfg
    mov rax, qword ptr [rbx + 16]
    mov qword ptr [r12 + MT_DB], rax
    mov rdi, qword ptr [rbx + 24]   # threads
    call _str_len
    mov rsi, rax
    mov rdi, qword ptr [rbx + 24]
    call _parse_uint                # (value, ok)
    test rdx, rdx
    jz 97f
    test rax, rax
    jz 97f
    cmp rax, MAXTHREADS
    ja 97f
    mov qword ptr [r12 + MT_N], rax
    LSTR rdi, "MT_VERBOSE"
    call _getenv
    mov qword ptr [r12 + MT_VERBOSE], rax
    mov rdi, qword ptr [rbx + 32]
    call _file_read_heap            # (ptr, len)
    test rax, rax
    jz 97f
    mov rdi, rax
    mov rsi, rdx
    call mt_parse
    cmp qword ptr [r12 + MT_NROLES], 0
    je 97f
    # @setup on the main thread
    cmp qword ptr [r12 + MT_SETUP_S], 0
    je 2f
    mov rdi, qword ptr [r12 + MT_DB]
    call _sql_open                  # (db, err)
    test rdx, rdx
    jnz 96f
    LA r13, mt_dbs
    add r13, (MAXTHREADS * 8)
    mov qword ptr [r13], rax
    mov rdi, r13
    mov rsi, qword ptr [r12 + MT_SETUP_S]
    mov rdx, qword ptr [r12 + MT_SETUP_E]
    xor ecx, ecx
    xor r8d, r8d
    call mt_lines
    mov r14, rax
    mov rdi, qword ptr [r13]
    call _sql_close
    test r14, r14
    jnz 95f
    LA rax, mt_err                  # setup errors are not the workload's
    xor ecx, ecx
1:  mov qword ptr [rax + rcx * 8], 0
    inc rcx
    cmp rcx, 32
    jb 1b
2:  # the threads
    xor r13d, r13d
3:  cmp r13, qword ptr [r12 + MT_N]
    jae 4f
    mov rdi, r13
    call mt_spawn
    test rax, rax
    jz 94f
    LA rcx, mt_ctxs
    mov qword ptr [rcx + r13 * 8], rax
    inc r13
    jmp 3b
4:  xor r13d, r13d                  # join
5:  cmp r13, qword ptr [r12 + MT_N]
    jae 7f
    LA rcx, mt_ctxs
    mov r14, qword ptr [rcx + r13 * 8]
6:  mov rdi, r14
    call _thread_gone
    test rax, rax
    jnz 61f
    mov edi, 2000
    call _sleep_us
    jmp 6b
61: mov rdi, r14
    mov esi, TSTACK_REGION
    call _sys_munmap
    inc r13
    jmp 5b
7:  # the report
    LSTR rdi, "ok "
    call _print_cstr
    LDG rdi, mt_ok
    call mt_print_num_nl
    LSTR rdi, "aborted "
    call _print_cstr
    LDG rdi, mt_abort
    call mt_print_num_nl
    xor r13d, r13d
8:  LA rax, mt_err
    mov r14, qword ptr [rax + r13 * 8]
    test r14, r14
    jz 81f
    LSTR rdi, "err "
    call _print_cstr
    mov rdi, r13
    call _print_uint
    LSTR rdi, " "
    call _print_cstr
    mov rdi, r14
    call mt_print_num_nl
81: inc r13
    cmp r13, 32
    jb 8b
    xor r13d, r13d
9:  cmp r13, qword ptr [r12 + MT_NROLES]
    jae 91f
    LSTR rdi, "role "
    call _print_cstr
    mov rdi, r13
    call _print_uint
    LSTR rdi, " "
    call _print_cstr
    LA rax, mt_rok
    mov rdi, qword ptr [rax + r13 * 8]
    call mt_print_num_nl
    inc r13
    jmp 9b
91: xor eax, eax
    LEAVE
94: LSTR rdi, "__mt: cannot start a thread\n"
    call _eprint_cstr
    mov eax, 1
    LEAVE
95: LSTR rdi, "__mt: @setup failed\n"
    call _eprint_cstr
    mov eax, 1
    LEAVE
96: mov rdi, rdx
    call _sq_errstr
    mov rdi, rax
    call _eprint_cstr
    LSTR rdi, "\n"
    call _eprint_cstr
    mov eax, 1
    LEAVE
97: LSTR rdi, "usage: laravel __mt <db> <threads 1..64> <script>\n"
    call _eprint_cstr
    mov eax, 1
    LEAVE

# void mt_print_num_nl(n)
mt_print_num_nl:
    sub rsp, 8
    call _print_uint
    LSTR rdi, "\n"
    call _print_cstr
    add rsp, 8
    ret

# void mt_parse(ptr, len) — the sections into mt_cfg
#   rbx cursor, r12 end, r13 the current section's end slot, r14 line start,
#   r15 mt_cfg; [rsp] line length, [rsp+8] role record
mt_parse:
    ENTER 16
    mov rbx, rdi
    lea r12, [rdi + rsi]
    xor r13d, r13d
    LA r15, mt_cfg
1:  cmp rbx, r12
    jae 9f
    mov r14, rbx                    # line [r14, rax)
2:  cmp rbx, r12
    jae 3f
    cmp byte ptr [rbx], 10
    je 3f
    inc rbx
    jmp 2b
3:  mov rax, rbx
    cmp rbx, r12
    jae 31f
    inc rbx                         # next line
31: cmp rax, r14
    jbe 1b
    cmp byte ptr [r14], 0x40        # '@'
    jne 1b
    test r13, r13
    jz 4f
    mov qword ptr [r13], r14        # the previous section ends here
4:  sub rax, r14
    mov qword ptr [rsp], rax
    mov rdi, r14
    mov rsi, rax
    LSTR rdx, "@setup"
    call _slice_starts_cstr
    test rax, rax
    jz 5f
    mov qword ptr [r15 + MT_SETUP_S], rbx
    lea r13, [r15 + MT_SETUP_E]
    jmp 1b
5:  mov rdi, r14
    mov rsi, qword ptr [rsp]
    LSTR rdx, "@conn"
    call _slice_starts_cstr
    test rax, rax
    jz 6f
    mov qword ptr [r15 + MT_CONN_S], rbx
    lea r13, [r15 + MT_CONN_E]
    jmp 1b
6:  mov rdi, r14
    mov rsi, qword ptr [rsp]
    LSTR rdx, "@role"
    call _slice_starts_cstr
    xor r13d, r13d
    test rax, rax
    jz 1b
    mov rax, qword ptr [r15 + MT_NROLES]
    cmp rax, MAXROLES
    jae 1b
    lea rcx, [rax + 1]
    mov qword ptr [r15 + MT_NROLES], rcx
    imul rax, rax, 24
    lea rax, [r15 + rax + MT_ROLES]
    mov qword ptr [rsp + 8], rax
    mov qword ptr [rax], rbx        # start
    lea rdi, [r14 + 5]
    mov rsi, qword ptr [rsp]
    sub rsi, 5
    call _parse_uint
    mov rcx, qword ptr [rsp + 8]
    mov qword ptr [rcx + 16], rax   # loops
    lea r13, [rcx + 8]
    jmp 1b
9:  test r13, r13
    jz 10f
    mov qword ptr [r13], r12
10: LEAVE

# ctx mt_spawn(i) — a context region (thread.inc: aligned to TSTACK_REGION,
# as on arm64) and a thread running mt_worker on it; 0 = failed
#   rbx i, r12 the mapping, r13 the region
mt_spawn:
    ENTER
    mov rbx, rdi
    xor edi, edi
    mov esi, (2 * TSTACK_REGION)
    mov edx, (PROT_READ | PROT_WRITE)
    mov ecx, (MAP_PRIVATE | MAP_ANON)
    call _sys_mmap
    test rax, rax
    js 8f
    mov r12, rax
    lea r13, [rax + (TSTACK_REGION - 1)]
    and r13, -TSTACK_REGION
    mov rsi, r13                    # trim the head
    sub rsi, r12
    jz 1f
    mov rdi, r12
    call _sys_munmap
1:  lea rdi, [r13 + TSTACK_REGION]
    lea rsi, [r12 + (2 * TSTACK_REGION)]
    sub rsi, rdi                    # and the tail
    jz 2f
    call _sys_munmap
2:  mov qword ptr [r13 + TC_SELF], r13
    mov qword ptr [r13 + TC_REGION], r13
    mov qword ptr [r13 + TC_RSIZE], TSTACK_REGION
    lea rax, [rbx + 1]
    mov qword ptr [r13 + TC_ID], rax
    mov rdi, r13
    LA rsi, mt_worker
    call _thread_start
    test rax, rax
    js 7f
    mov rax, r13
    LEAVE
7:  mov rdi, r13
    mov esi, TSTACK_REGION
    call _sys_munmap
8:  xor eax, eax
    LEAVE

# void mt_worker(ctx) — one thread: its own connection, its role's loops
#   rbx ctx, r12 $T, r13 &db, r14 role record, r15 $I; [rsp] role
mt_worker:
    ENTER 16
    mov rbx, rdi
    mov r12, qword ptr [rbx + TC_ID]
    dec r12                         # $T
    call _sqlt_get
    LA rax, mt_cfg
    mov rdi, qword ptr [rax + MT_DB]
    call _sql_open                  # (db, err)
    test rdx, rdx
    jz 1f
    mov rdi, rdx
    call mt_count_err
    LA rdi, mt_abort
    mov esi, 1
    call _atomic_add
    jmp 9f
1:  LA r13, mt_dbs                  # &db
    lea r13, [r13 + r12 * 8]
    mov qword ptr [r13], rax
    LA rax, mt_cfg
    mov rsi, qword ptr [rax + MT_CONN_S]
    test rsi, rsi
    jz 2f
    mov rdx, qword ptr [rax + MT_CONN_E]
    mov rdi, r13
    xor ecx, ecx
    mov r8, r12
    call mt_lines
2:  LA rcx, mt_cfg
    mov rax, r12
    xor edx, edx
    div qword ptr [rcx + MT_NROLES]
    mov qword ptr [rsp], rdx        # role
    imul rax, rdx, 24
    lea r14, [rcx + rax + MT_ROLES]
    xor r15d, r15d                  # $I
3:  cmp r15, qword ptr [r14 + 16]
    jae 8f
    call _arena_reset
    mov rdi, r13
    mov rsi, qword ptr [r14]
    mov rdx, qword ptr [r14 + 8]
    mov rcx, r15
    mov r8, r12
    call mt_lines
    test rax, rax
    jnz 4f
    LA rdi, mt_ok
    mov esi, 1
    call _atomic_add
    LA rdi, mt_rok
    mov rax, qword ptr [rsp]
    lea rdi, [rdi + rax * 8]
    mov esi, 1
    call _atomic_add
    jmp 5f
4:  LA rdi, mt_abort
    mov esi, 1
    call _atomic_add
5:  inc r15
    jmp 3b
8:  mov rdi, qword ptr [r13]
    call _sql_close
9:  call _arena_reset
    mov rdi, rbx                    # what the pool's exit path does
    call _sqlt_exit_hook
    call _arena_release
    LEAVE

# void mt_count_err(code)
mt_count_err:
    cmp rdi, 31
    jbe 1f
    mov edi, 31
1:  LA rax, mt_err
    lea rdi, [rax + rdi * 8]
    mov esi, 1
    jmp _atomic_add

# bool mt_lines(dbp, start, end, it, tnum) — runs the statements of a
# section on *dbp; 1 when one failed (the iteration is over, rolled back).
# A line "!reopen" closes the connection and opens a new one (+ @conn).
#   rbx dbp, r12 cursor, r13 end, r14 line start, r15 line length;
#   [rsp] it, [rsp+8] tnum, [rsp+16] may fail, [rsp+24] error code
mt_lines:
    ENTER 32
    mov rbx, rdi
    cmp qword ptr [rbx], 0
    je 79f                          # a failed reopen
    mov r12, rsi
    mov r13, rdx
    mov qword ptr [rsp], rcx
    mov qword ptr [rsp + 8], r8
1:  cmp r12, r13
    jae 80f
2:  cmp r12, r13                    # leading blanks
    jae 80f
    movzx eax, byte ptr [r12]
    cmp eax, 0x20
    je 21f
    cmp eax, 9
    jne 3f
21: inc r12
    jmp 2b
3:  mov r14, r12                    # the line [r14, r12)
4:  cmp r12, r13
    jae 5f
    cmp byte ptr [r12], 10
    je 5f
    inc r12
    jmp 4b
5:  mov r15, r12
    sub r15, r14
    cmp r12, r13
    jae 51f
    inc r12
51: test r15, r15
    jz 1b
    movzx eax, byte ptr [r14]
    cmp eax, 0x23                   # '#'
    je 1b
    cmp eax, 0x21                   # '!'
    je 60f
    mov qword ptr [rsp + 16], 0     # '?': may fail
    cmp eax, 0x3f
    jne 6f
    mov qword ptr [rsp + 16], 1
    inc r14
    dec r15
6:  mov rdi, qword ptr [rbx]
    mov rsi, r14
    mov rdx, r15
    mov rcx, qword ptr [rsp]
    mov r8, qword ptr [rsp + 8]
    call mt_exec
    test rax, rax
    jz 1b
    mov qword ptr [rsp + 24], rax
    mov rdi, rax
    call mt_count_err
    cmp qword ptr [rsp + 16], 0
    jne 1b
    LA rax, mt_cfg
    mov rax, qword ptr [rax + MT_VERBOSE]
    test rax, rax
    jz 7f
    cmp byte ptr [rax], 0x32        # MT_VERBOSE=2: SQLITE_BUSY too
    je 71f
    cmp qword ptr [rsp + 24], SQ_BUSY
    je 7f
71: mov rdi, qword ptr [rbx]
    call _sql_errmsg
    mov rdi, rax
    call _eprint_cstr
    LSTR rdi, " <- "
    call _eprint_cstr
    mov edi, 2
    mov rsi, r14
    mov rdx, r15
    call _write_all
    LSTR rdi, "\n"
    call _eprint_cstr
7:  mov rdi, qword ptr [rbx]
    mov rax, qword ptr [rdi + DB_INTXN] # a transaction is open: roll it back
    mov rcx, qword ptr [rdi + DB_PAGER]
    or rax, qword ptr [rcx + PG_TXN]
    jz 79f
    LA rsi, l_rollback
    mov edx, 8
    xor ecx, ecx
    xor r8d, r8d
    call mt_exec
79: mov eax, 1
    LEAVE
80: xor eax, eax
    LEAVE
60: mov rdi, qword ptr [rbx]        # !reopen: a new connection (the old
    call _sql_close                 # fd's close is deferred while this
    mov qword ptr [rbx], 0          # process holds locks on the file)
    LA rax, mt_cfg
    mov rdi, qword ptr [rax + MT_DB]
    call _sql_open                  # (db, err)
    test rdx, rdx
    jz 61f
    mov rdi, rdx
    call mt_count_err
    jmp 79b
61: mov qword ptr [rbx], rax
    LA rax, mt_cfg
    mov rsi, qword ptr [rax + MT_CONN_S]
    test rsi, rsi
    jz 1b
    mov rdx, qword ptr [rax + MT_CONN_E]
    mov rdi, rbx
    xor ecx, ecx
    mov r8, qword ptr [rsp + 8]
    call mt_lines
    test rax, rax
    jnz 79b
    jmp 1b

# code mt_exec(db, ptr, len, it, tnum) — one statement ($T, $I replaced),
# stepped to the end; 0 or the SQLite result code
#   rbx db, r12 ptr (then the result code), r13 len, r14 dst, r15 index
#   (then the statement); [rsp] it, [rsp+8] tnum, [rsp+16] buffer
mt_exec:
    ENTER 32
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov qword ptr [rsp], rcx
    mov qword ptr [rsp + 8], r8
    imul rdi, r13, 11               # "$I" (2 bytes) → at most 20 digits
    add rdi, 64
    call _arena_alloc
    test rax, rax
    jz 90f
    mov qword ptr [rsp + 16], rax
    mov r14, rax                    # dst
    xor r15d, r15d
1:  cmp r15, r13
    jae 5f
    movzx eax, byte ptr [r12 + r15]
    inc r15
    cmp eax, 0x24                   # '$'
    jne 4f
    cmp r15, r13
    jae 4f
    movzx ecx, byte ptr [r12 + r15]
    cmp ecx, 0x54                   # 'T'
    jne 2f
    inc r15
    mov rdi, r14
    mov rsi, qword ptr [rsp + 8]
    call _buf_uint
    mov r14, rax
    jmp 1b
2:  cmp ecx, 0x49                   # 'I'
    jne 4f
    inc r15
    mov rdi, r14
    mov rsi, qword ptr [rsp]
    call _buf_uint
    mov r14, rax
    jmp 1b
4:  mov byte ptr [r14], al
    inc r14
    jmp 1b
5:  mov byte ptr [r14], 0
    mov rdi, rbx
    mov rsi, qword ptr [rsp + 16]
    mov rdx, r14
    sub rdx, rsi
    call _sql_prepare               # (stmt, err)
    test rdx, rdx
    jnz 91f
    test rax, rax
    jz 80f
    mov r15, rax
6:  mov rdi, r15
    call _sql_step
    cmp rax, SQ_ROW
    je 6b
    mov r12, rax
    mov rdi, r15
    call _sql_finalize
    cmp r12, SQ_DONE
    je 80f
    mov rax, r12
    LEAVE
80: xor eax, eax
    LEAVE
90: mov eax, SQ_NOMEM
    LEAVE
91: mov rax, rdx
    LEAVE
