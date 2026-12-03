// ============================================================================
//  Illuminate\Support\Env — a tiny phpdotenv: reads .env at boot.
//  Real environment variables win over .env (like Laravel's immutable repo).
// ============================================================================
.include "laravel.inc"

.equ ENV_CAP, 16384
.zerofill __DATA,__bss,_env_buf,ENV_CAP,4

.section __DATA,__data
.p2align 3
_env_len: .quad 0

// void _env_load()
FN _env_load
    ENTER
    LSTR x0, ".env"
    bl _file_read
    cbz x0, 9f
    mov x2, #ENV_CAP - 1
    cmp x1, x2
    csel x2, x1, x2, lo
    mov x19, x2
    mov x1, x0
    LA x0, _env_buf
    bl _mem_copy
    strb wzr, [x0]
    STG x19, _env_len, x9
9:  bl _arena_reset
    LEAVE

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
1:  LA x20, _env_buf                // cursor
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
