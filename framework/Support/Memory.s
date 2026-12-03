// ============================================================================
//  Illuminate\Support\Memory + Filesystem
//  A per-request bump arena (reset after each request), file loading, stdout.
// ============================================================================
.include "laravel.inc"

.equ ARENA_SIZE, 0x800000           // 8 MiB per request

.zerofill __DATA,__bss,_arena_mem,ARENA_SIZE,4

.section __DATA,__data
.p2align 3
_arena_used: .quad 0

// void _arena_reset()
FN _arena_reset
    LA x9, _arena_used
    str xzr, [x9]
    ret

// ptr _arena_alloc(size) -> 0 when exhausted
FN _arena_alloc
    add x0, x0, #15
    and x0, x0, #0xfffffffffffffff0
    LA x9, _arena_used
    ldr x10, [x9]
    add x11, x10, x0
    mov x12, #ARENA_SIZE
    cmp x11, x12
    b.hi 1f
    str x11, [x9]
    LA x12, _arena_mem
    add x0, x12, x10
    ret
1:  mov x0, #0
    ret

// (ptr, len) _arena_dup(ptr, len) — copy a slice into the arena, NUL-terminated
FN _arena_dup
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov x19, x0
    mov x20, x1
    add x0, x1, #1
    bl _arena_alloc
    cbz x0, 1f
    mov x1, x19
    mov x2, x20
    mov x19, x0
    bl _mem_copy
    strb wzr, [x0]
    mov x0, x19
    mov x1, x20
1:  ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// (ptr, len) _file_read(path_cstr) — whole file into the arena, ptr=0 on failure
FN _file_read
    ENTER
    mov x1, #0                      // O_RDONLY
    bl _open
    sxtw x19, w0
    tbnz x19, #63, 8f
    mov x0, x19
    mov x1, #0
    mov x2, #2                      // SEEK_END
    bl _lseek
    mov x20, x0
    tbnz x20, #63, 7f
    mov x0, x19
    mov x1, #0
    mov x2, #0                      // SEEK_SET
    bl _lseek
    add x0, x20, #1
    bl _arena_alloc
    cbz x0, 7f
    mov x21, x0
    mov x22, #0
1:  cmp x22, x20
    b.hs 2f
    mov x0, x19
    add x1, x21, x22
    sub x2, x20, x22
    bl _read
    cmp x0, #0
    b.lt 7f
    b.eq 2f
    add x22, x22, x0
    b 1b
2:  strb wzr, [x21, x22]
    mov x0, x19
    bl _close
    mov x0, x21
    mov x1, x22
    LEAVE
7:  mov x0, x19
    bl _close
8:  mov x0, #0
    mov x1, #0
    LEAVE

// bool _file_exists(path_cstr)
FN _file_exists
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x1, #0                      // F_OK
    bl _access
    cmp w0, #0
    cset x0, eq
    ldp x29, x30, [sp], #16
    ret

// void _write_all(fd, ptr, len)
FN _write_all
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
1:  cbz x21, 2f
    mov x0, x19
    mov x1, x20
    mov x2, x21
    bl _write
    cmp x0, #0
    b.le 2f
    add x20, x20, x0
    sub x21, x21, x0
    b 1b
2:  LEAVE

// void _print(ptr, len) / _print_cstr(cstr) — to stdout
FN _print
    mov x2, x1
    mov x1, x0
    mov x0, #1
    b _write_all

FN _print_cstr
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    bl _str_len
    mov x1, x0
    mov x0, x19
    bl _print
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// void _print_uint(n)
FN _print_uint
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    add x1, sp, #16
    bl _uint_to_str
    mov x1, x0
    add x0, sp, #16
    bl _print
    ldp x29, x30, [sp], #48
    ret
