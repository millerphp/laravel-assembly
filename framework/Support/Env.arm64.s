// ============================================================================
//  Illuminate\Support\Env — a tiny phpdotenv: reads .env at boot.
//  Real environment variables win over .env (like Laravel's immutable repo).
// ============================================================================
.include "laravel.inc"

SECTION_DATA
.p2align 3
_env_buf: .quad 0                   // the .env text (its own mapping), or 0
_env_len: .quad 0

// void _env_load() — the whole .env into a private mapping of its own size
// (no cap; it runs before the memory manager is configured, which reads
// MEMORY_LIMIT from here, so it cannot use the arena or the heap)
FN _env_load
    ENTER
    LSTR x0, ".env"
    mov x1, #0                      // O_RDONLY
    bl _open
    sxtw x19, w0
    tbnz x19, #63, 9f
    mov x0, x19
    bl _fstat_size
    mov x20, x0
    cmp x20, #0
    b.le 8f
    mov x0, #0
    add x1, x20, #1
    mov x2, #(PROT_READ | PROT_WRITE)
    mov x3, #(MAP_PRIVATE | MAP_ANON)
    bl _sys_mmap
    tbnz x0, #63, 8f
    mov x21, x0
    mov x22, #0
1:  cmp x22, x20
    b.hs 2f
    mov x0, x19
    add x1, x21, x22
    sub x2, x20, x22
    bl _read
    cmp x0, #0
    b.le 2f
    add x22, x22, x0
    b 1b
2:  strb wzr, [x21, x22]
    STG x21, _env_buf, x9
    STG x22, _env_len, x9
8:  mov x0, x19
    bl _close
9:  LEAVE

// (ptr, len) _env(key_cstr) — ptr = 0 when undefined
FN _env
    ENTER
    mov x19, x0
    bl _getenv
    cbz x0, 1f
    mov x20, x0
    bl _str_len
    mov x1, x0
    mov x0, x20
    LEAVE
1:  LDG x20, _env_buf               // cursor
    LDG x21, _env_len
    add x21, x20, x21               // end
2:  cmp x20, x21
    b.hs 8f
    // find end of line
    mov x0, x20
    sub x1, x21, x20
    mov w2, #10
    bl _mem_chr
    sub x22, x21, x20
    cmp x0, #0
    csel x22, x0, x22, ge           // line length
    add x23, x20, x22               // line end
    mov x0, x20
    mov x1, x22
    bl _trim
    mov x24, x0
    mov x25, x1
    cbz x25, 7f
    ldrb w9, [x24]
    cmp w9, #35                     // '#'
    b.eq 7f
    mov x0, x24
    mov x1, x25
    mov w2, #61                     // '='
    bl _mem_chr
    tbnz x0, #63, 7f
    mov x26, x0
    mov x0, x24
    mov x1, x26
    bl _trim
    mov x2, x19
    bl _slice_eq_cstr
    cbz x0, 7f
    add x0, x24, x26
    add x0, x0, #1
    sub x1, x25, x26
    sub x1, x1, #1
    bl _trim
    // strip surrounding double quotes
    cmp x1, #2
    b.lo 6f
    ldrb w9, [x0]
    cmp w9, #34
    b.ne 6f
    sub x10, x1, #1
    ldrb w9, [x0, x10]
    cmp w9, #34
    b.ne 6f
    add x0, x0, #1
    sub x1, x1, #2
6:  LEAVE
7:  add x20, x23, #1
    b 2b
8:  mov x0, #0
    mov x1, #0
    LEAVE

// (ptr, len) _env_or(key_cstr, default_cstr)
FN _env_or
    ENTER
    mov x19, x1
    bl _env
    cbnz x0, 1f
    mov x0, x19
    bl _str_len
    mov x1, x0
    mov x0, x19
1:  LEAVE
