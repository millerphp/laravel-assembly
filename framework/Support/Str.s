// ============================================================================
//  Illuminate\Support\Str — byte-string primitives (all leaf functions)
// ============================================================================
.include "laravel.inc"

// size_t _str_len(cstr)
FN _str_len
    mov x1, x0
1:  ldrb w2, [x1], #1
    cbnz w2, 1b
    sub x0, x1, x0
    sub x0, x0, #1
    ret

// dst_end _mem_copy(dst, src, len)
FN _mem_copy
    cbz x2, 2f
1:  ldrb w3, [x1], #1
    strb w3, [x0], #1
    subs x2, x2, #1
    b.ne 1b
2:  ret

// dst_end _buf_cstr(dst, cstr)   — copies without the NUL
FN _buf_cstr
1:  ldrb w3, [x1], #1
    cbz w3, 2f
    strb w3, [x0], #1
    b 1b
2:  ret

// bool _mem_eq(a, b, len)
FN _mem_eq
    cbz x2, 2f
1:  ldrb w3, [x0], #1
    ldrb w4, [x1], #1
    cmp w3, w4
    b.ne 3f
    subs x2, x2, #1
    b.ne 1b
2:  mov x0, #1
    ret
3:  mov x0, #0
    ret

// bool _slice_eq_cstr(ptr, len, cstr)
FN _slice_eq_cstr
1:  cbz x1, 2f
    ldrb w3, [x0], #1
    ldrb w4, [x2], #1
    cbz w4, 3f
    cmp w3, w4
    b.ne 3f
    sub x1, x1, #1
    b 1b
2:  ldrb w4, [x2]
    cmp w4, #0
    cset x0, eq
    ret
3:  mov x0, #0
    ret

// bool _slice_starts_cstr(ptr, len, cstr)
FN _slice_starts_cstr
1:  ldrb w4, [x2], #1
    cbz w4, 2f
    cbz x1, 3f
    ldrb w3, [x0], #1
    cmp w3, w4
    b.ne 3f
    sub x1, x1, #1
    b 1b
2:  mov x0, #1
    ret
3:  mov x0, #0
    ret

// bool _slice_ends_cstr(ptr, len, cstr)
FN _slice_ends_cstr
    mov x3, #0
1:  ldrb w4, [x2, x3]
    cbz w4, 2f
    add x3, x3, #1
    b 1b
2:  cmp x3, x1
    b.hi 4f
    sub x5, x1, x3
    add x0, x0, x5
3:  cbz x3, 5f
    ldrb w4, [x0], #1
    ldrb w6, [x2], #1
    cmp w4, w6
    b.ne 4f
    sub x3, x3, #1
    b 3b
4:  mov x0, #0
    ret
5:  mov x0, #1
    ret

// index _mem_find(hay, haylen, needle, needlelen)  -> -1 if absent
FN _mem_find
    cbz x3, 9f
    cmp x3, x1
    b.hi 8f
    sub x5, x1, x3
    mov x4, #0
    ldrb w10, [x2]
1:  cmp x4, x5
    b.hi 8f
    ldrb w9, [x0, x4]
    cmp w9, w10
    b.ne 3f
    mov x6, #1
2:  cmp x6, x3
    b.hs 7f
    add x7, x4, x6
    ldrb w9, [x0, x7]
    ldrb w11, [x2, x6]
    cmp w9, w11
    b.ne 3f
    add x6, x6, #1
    b 2b
3:  add x4, x4, #1
    b 1b
7:  mov x0, x4
    ret
8:  mov x0, #-1
    ret
9:  mov x0, #0
    ret

// index _mem_find_cstr(hay, haylen, cstr)
FN _mem_find_cstr
    mov x3, #0
1:  ldrb w9, [x2, x3]
    cbz w9, 2f
    add x3, x3, #1
    b 1b
2:  b _mem_find

// index _mem_find_ci(hay, haylen, lowercase_cstr) — ASCII case-insensitive
FN _mem_find_ci
    mov x3, #0
0:  ldrb w9, [x2, x3]
    cbz w9, 1f
    add x3, x3, #1
    b 0b
1:  cbz x3, 9f
    cmp x3, x1
    b.hi 8f
    sub x5, x1, x3
    mov x4, #0
2:  cmp x4, x5
    b.hi 8f
    mov x6, #0
3:  cmp x6, x3
    b.hs 7f
    add x7, x4, x6
    ldrb w9, [x0, x7]
    sub w12, w9, #65
    cmp w12, #25
    b.hi 4f
    add w9, w9, #32
4:  ldrb w11, [x2, x6]
    cmp w9, w11
    b.ne 5f
    add x6, x6, #1
    b 3b
5:  add x4, x4, #1
    b 2b
7:  mov x0, x4
    ret
8:  mov x0, #-1
    ret
9:  mov x0, #0
    ret

// index _mem_chr(ptr, len, byte) -> -1 if absent
FN _mem_chr
    mov x3, #0
1:  cmp x3, x1
    b.hs 2f
    ldrb w4, [x0, x3]
    cmp w4, w2
    b.eq 3f
    add x3, x3, #1
    b 1b
2:  mov x0, #-1
    ret
3:  mov x0, x3
    ret

// (value, ok) _parse_uint(ptr, len) — skips leading spaces, stops at non-digit
FN _parse_uint
    mov x2, #0
    mov x3, #0
    mov x5, #10
1:  cbz x1, 3f
    ldrb w4, [x0]
    cmp w4, #32
    b.ne 2f
    add x0, x0, #1
    sub x1, x1, #1
    b 1b
2:  cbz x1, 3f
    ldrb w4, [x0], #1
    sub w4, w4, #48
    cmp w4, #9
    b.hi 3f
    madd x2, x2, x5, x4
    add x3, x3, #1
    sub x1, x1, #1
    b 2b
3:  mov x0, x2
    cmp x3, #0
    cset x1, ne
    ret

// len _uint_to_str(n, buf)
FN _uint_to_str
    sub sp, sp, #32
    mov x2, sp
    mov x3, #0
    mov x5, #10
1:  udiv x4, x0, x5
    msub x6, x4, x5, x0
    add w6, w6, #48
    strb w6, [x2, x3]
    add x3, x3, #1
    mov x0, x4
    cbnz x0, 1b
    mov x0, x3
2:  sub x3, x3, #1
    ldrb w6, [x2, x3]
    strb w6, [x1], #1
    cbnz x3, 2b
    add sp, sp, #32
    ret

// dst_end _buf_uint(dst, n)
FN _buf_uint
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    mov x0, x1
    mov x1, x19
    bl _uint_to_str
    add x0, x19, x0
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// dst_end _buf_uint2(dst, n) — zero-padded to two digits
FN _buf_uint2
    mov x9, #10
    udiv x10, x1, x9
    msub x11, x10, x9, x1
    add w10, w10, #48
    add w11, w11, #48
    strb w10, [x0], #1
    strb w11, [x0], #1
    ret

// (ptr, len) _trim(ptr, len)  — strips bytes <= ' ' from both ends
FN _trim
1:  cbz x1, 9f
    ldrb w2, [x0]
    cmp w2, #32
    b.hi 3f
    add x0, x0, #1
    sub x1, x1, #1
    b 1b
3:  sub x3, x1, #1
    ldrb w2, [x0, x3]
    cmp w2, #32
    b.hi 9f
    sub x1, x1, #1
    cbnz x1, 3b
9:  ret

// (ptr, len) _url_decode(ptr, len) — form decoding ('+' and %XX) into the arena
// (ptr, len) _url_decode_path(ptr, len) — path decoding (%XX only)
FN _url_decode_path
    mov x15, #0
    b 0f
FN _url_decode
    mov x15, #1
0:  stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    str x21, [sp, #32]
    mov x19, x0
    mov x20, x1
    add x0, x1, #1
    bl _arena_alloc
    cbz x0, 8f
    mov x21, x0                 // dst base
    mov x2, x0                  // dst cursor
    mov x3, x19                 // src
    add x4, x19, x20            // src end
1:  cmp x3, x4
    b.hs 7f
    ldrb w5, [x3], #1
    cmp w5, #43                 // '+'
    b.ne 2f
    mov w5, #32
    b 6f
2:  cmp w5, #37                 // '%'
    b.ne 6f
    add x6, x3, #2
    cmp x6, x4
    b.hi 6f
    ldrb w7, [x3]
    ldrb w8, [x3, #1]
    // decode hex nibble w7 -> w9
    mov w10, w7
    bl 50f
    tbnz w10, #31, 6f
    mov w9, w10
    mov w10, w8
    bl 50f
    tbnz w10, #31, 6f
    orr w5, w10, w9, lsl #4
    add x3, x3, #2
6:  strb w5, [x2], #1
    b 1b
7:  strb wzr, [x2]
    mov x0, x21
    sub x1, x2, x21
    b 9f
8:  mov x0, x19
    mov x1, x20
9:  ldp x19, x20, [sp, #16]
    ldr x21, [sp, #32]
    ldp x29, x30, [sp], #48
    ret
    // hex nibble helper: w10 = char in, w10 = value or -1 out (uses x30 as link only)
50: sub w11, w10, #48
    cmp w11, #9
    b.ls 51f
    orr w10, w10, #0x20
    sub w11, w10, #97
    cmp w11, #5
    b.hi 52f
    add w11, w11, #10
51: mov w10, w11
    ret
52: mov w10, #-1
    ret
