// ============================================================================
//  SQLite record format (AArch64) — varints, serial types, record decoding,
//  SQLite's value ordering and the built-in collations.
//  Contract: framework/View/ENGINE.md, "SQLite storage"; layouts: sqlite.inc.
//
//    (value, nbytes)  _sq_varint(ptr, avail)           nbytes 0 = truncated
//    (ncols, err)     _rec_decode(ptr, len, out, max, copy)
//    (cmp, err)       _rec_compare(ptr, len, key, nkey, keyinfo)
//    -1/0/1           _sq_value_cmp(slot1*, slot2*, coll)
//    -1/0/1           _coll_binary / _coll_nocase / _coll_rtrim (p1,l1,p2,l2)
//    dst_end          _sq_copy(dst, src, len)
//  D4 (writes):
//    n                _sq_varint_len(value)            1..9
//    n                _sq_put_varint(ptr, value)       bytes written
//    (ptr, len)       _rec_encode(slots, n, flags)     record in the arena; REC_FMT4
// ============================================================================
.include "laravel.inc"
.include "sqlite.inc"

SECTION_CONST
// bytes of data for serial types 0..11 (10, 11 are reserved: 0xff)
l_serial_size:
    .byte 0, 1, 2, 3, 4, 6, 8, 8, 0, 0, 0xff, 0xff
SECTION_CSTRING
l_empty: .asciz ""

SECTION_TEXT

// dst_end _sq_copy(dst, src, len) — leaf; 16 bytes at a time
FN _sq_copy
    cmp x2, #16
    b.lo 2f
1:  ldp x9, x10, [x1], #16
    stp x9, x10, [x0], #16
    sub x2, x2, #16
    cmp x2, #16
    b.hs 1b
2:  cbz x2, 4f
3:  ldrb w9, [x1], #1
    strb w9, [x0], #1
    subs x2, x2, #1
    b.ne 3b
4:  ret

// (value, nbytes) _sq_varint(ptr, avail) — leaf. SQLite's 1..9 byte
// big-endian varint: 7 bits per byte while the high bit is set; a 9th byte
// contributes all 8 bits. nbytes = 0 when it does not fit in avail.
FN _sq_varint
    mov x9, x0
    mov x0, #0
    mov x10, #0
1:  cmp x10, #8
    b.eq 3f
    cmp x10, x1
    b.hs 8f
    ldrb w11, [x9, x10]
    add x10, x10, #1
    and x12, x11, #0x7f
    orr x0, x12, x0, lsl #7
    tbnz w11, #7, 1b
    mov x1, x10
    ret
3:  cmp x1, #9
    b.lo 8f
    ldrb w11, [x9, #8]
    orr x0, x11, x0, lsl #8
    mov x1, #9
    ret
8:  mov x0, #0
    mov x1, #0
    ret

// (t, a, b) sq_value(st, data, size) — leaf; one field, pointing into data
sq_value:
    cbz x0, 7f
    cmp x0, #12
    b.hs 5f
    cmp x0, #8
    b.eq 6f
    cmp x0, #9
    b.eq 61f
    // 1..7: big-endian, `size` bytes
    mov x9, #0
    mov x10, x2
1:  ldrb w11, [x1], #1
    orr x9, x11, x9, lsl #8
    subs x10, x10, #1
    b.ne 1b
    cmp x0, #7
    b.eq 4f
    mov x10, #64
    sub x10, x10, x2, lsl #3        // sign-extend from size*8 bits
    lsl x9, x9, x10
    asr x9, x9, x10
    mov x1, x9
    mov x0, #V_INT
    mov x2, #0
    ret
4:  mov x1, x9
    mov x0, #V_FLOAT
    mov x2, #0
    ret
5:  tst x0, #1                      // >= 12: blob (even), text (odd)
    mov x0, #V_BLOB
    mov x9, #V_STR
    csel x0, x9, x0, ne
    ret                             // x1 = data, x2 = size
6:  mov x1, #0
    b 62f
61: mov x1, #1
62: mov x0, #V_INT
    mov x2, #0
    ret
7:  mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
    ret

// (ncols, err) _rec_decode(ptr, len, out, max, copy)
//   Decodes the record's header and its first `max` fields into `out`
//   (24-byte slots); ncols counts every field of the record. With copy != 0
//   TEXT / BLOB bytes are copied into the request arena, otherwise they point
//   into ptr. Every size is checked against len: a record that does not fit
//   is SQ_CORRUPT.
FN _rec_decode
    ENTER
    sub sp, sp, #32                 // [sp] field size, [8] type, [16] src, [24] dst
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    bl _sq_varint                   // header size
    cbz x1, 90f
    cmp x0, x1
    b.lo 90f
    cmp x0, x20
    b.hi 90f
    add x24, x19, x1                // header cursor
    add x25, x19, x0                // header end
    mov x26, x25                    // data cursor
    add x27, x19, x20               // data end
    mov x28, #0                     // column
1:  cmp x24, x25
    b.hs 9f
    mov x0, x24
    sub x1, x25, x24
    bl _sq_varint
    cbz x1, 90f
    add x24, x24, x1
    mov x9, x0                      // serial type
    cmp x9, #12
    b.hs 2f
    LA x10, l_serial_size
    ldrb w10, [x10, x9]
    cmp x10, #0xff
    b.eq 90f
    b 3f
2:  sub x10, x9, #12
    lsr x10, x10, #1
3:  sub x11, x27, x26
    cmp x10, x11
    b.hi 90f
    str x10, [sp]
    cmp x28, x22
    b.hs 6f
    mov x0, x9
    mov x1, x26
    mov x2, x10
    bl sq_value                     // (t, a, b)
    cbz x23, 5f
    cmp x0, #V_STR
    b.eq 4f
    cmp x0, #V_BLOB
    b.ne 5f
4:  cbnz x2, 41f
    LA x1, l_empty
    b 5f
41: stp x0, x1, [sp, #8]            // type, src
    mov x0, x2
    bl _arena_alloc
    cbz x0, 91f
    str x0, [sp, #24]
    ldr x1, [sp, #16]
    ldr x2, [sp]
    bl _sq_copy
    ldr x0, [sp, #8]
    ldr x1, [sp, #24]
    ldr x2, [sp]
5:  stp x0, x1, [x21]
    str x2, [x21, #SLOT_B]
    add x21, x21, #SLOT_SIZE
6:  ldr x10, [sp]
    add x26, x26, x10
    add x28, x28, #1
    b 1b
9:  mov x0, x28
    mov x1, #SQ_OK
    add sp, sp, #32
    LEAVE
90: mov x0, #0
    mov x1, #SQ_CORRUPT
    add sp, sp, #32
    LEAVE
91: mov x0, #0
    mov x1, #SQ_NOMEM
    add sp, sp, #32
    LEAVE

// (cmp, err) _rec_compare(ptr, len, key, nkey, keyinfo)
//   Compares the record's first nkey fields with the key slots, SQLite's
//   way (_sq_value_cmp, the KEYINFO collation and DESC flag per column).
//   cmp < 0: the record sorts before the key. A record with fewer fields
//   than nkey compares equal on the fields it has (a key prefix).
FN _rec_compare
    ENTER
    sub sp, sp, #400                // up to 16 decoded fields
    mov x19, x2                     // key
    mov x20, x3                     // nkey
    mov x21, x4                     // keyinfo
    mov x22, sp                     // field slots
    mov x23, x0
    mov x24, x1
    cmp x20, #16
    b.ls 1f
    mov x9, #SLOT_SIZE
    mul x0, x20, x9
    bl _arena_alloc
    cbz x0, 91f
    mov x22, x0
1:  mov x0, x23
    mov x1, x24
    mov x2, x22
    mov x3, x20
    mov x4, #0
    bl _rec_decode
    cbnz x1, 92f
    cmp x0, x20
    csel x23, x0, x20, lo           // fields to compare
    mov x24, #0                     // column
2:  cmp x24, x23
    b.hs 8f
    mov x6, #0                      // collation
    mov x25, #0                     // flags
    cbz x21, 3f
    ldr x9, [x21, #KI_N]
    cmp x24, x9
    b.hs 3f
    add x9, x21, #KI_COLS
    add x9, x9, x24, lsl #4
    ldp x6, x25, [x9]
3:  mov x9, #SLOT_SIZE
    mul x10, x24, x9
    add x0, x22, x10
    add x1, x19, x10
    mov x2, x6
    bl _sq_value_cmp
    cbnz x0, 4f
    add x24, x24, #1
    b 2b
4:  tst x25, #KIF_DESC
    cneg x0, x0, ne
    mov x1, #SQ_OK
    add sp, sp, #400
    LEAVE
8:  mov x0, #0
    mov x1, #SQ_OK
    add sp, sp, #400
    LEAVE
91: mov x0, #0
    mov x1, #SQ_NOMEM
    add sp, sp, #400
    LEAVE
92: mov x0, #0                      // x1 = the decode error
    add sp, sp, #400
    LEAVE

// int sq_class(t) — leaf: SQLite's sort classes NULL 0 < numeric 1 < text 2 < blob 3
sq_class:
    cmp x0, #V_INT
    b.eq 1f
    cmp x0, #V_FLOAT
    b.eq 1f
    cmp x0, #V_BOOL
    b.eq 1f
    cmp x0, #V_STR
    b.eq 2f
    cmp x0, #V_HTML
    b.eq 2f
    cmp x0, #V_BLOB
    b.eq 3f
    mov x0, #0
    ret
1:  mov x0, #1
    ret
2:  mov x0, #2
    ret
3:  mov x0, #3
    ret

// -1/0/1 sq_int_float_cmp(i, r_bits) — leaf; exact, as sqlite3IntFloatCompare
sq_int_float_cmp:
    fmov d1, x1
    movz x9, #0xC3E0, lsl #48       // -2^63
    fmov d2, x9
    fcmp d1, d2
    b.mi 1f                         // r < -2^63: i is larger
    movz x9, #0x43E0, lsl #48       // 2^63
    fmov d2, x9
    fcmp d1, d2
    b.ge 2f                         // r >= 2^63: i is smaller
    fcvtzs x10, d1
    cmp x0, x10
    b.lt 2f
    b.gt 1f
    scvtf d3, x0
    fcmp d3, d1
    b.mi 2f
    b.gt 1f
    mov x0, #0
    ret
1:  mov x0, #1
    ret
2:  mov x0, #-1
    ret

// -1/0/1 _sq_value_cmp(slot1*, slot2*, coll) — SQLite's ordering:
//   NULL < INTEGER/REAL (compared numerically, exactly) < TEXT (by the
//   collation, 0 = BINARY) < BLOB (memcmp, then length). V_BOOL counts as
//   an integer, V_UNDEF as NULL.
FN _sq_value_cmp
    stp x29, x30, [sp, #-64]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    stp x23, x24, [sp, #48]
    mov x6, x2
    ldp x22, x23, [x1]
    ldr x24, [x1, #SLOT_B]
    ldp x19, x20, [x0]
    ldr x21, [x0, #SLOT_B]
    mov x0, x19
    bl sq_class
    mov x9, x0
    mov x0, x22
    bl sq_class
    cmp x9, x0
    b.lo 80f
    b.hi 81f
    cmp x9, #1
    b.lo 82f
    b.eq 10f
    cmp x9, #2
    b.ne 20f
    mov x0, x20                     // text
    mov x1, x21
    mov x2, x23
    mov x3, x24
    cbz x6, 21f
    blr x6
    b 90f
20: mov x0, x20                     // blob
    mov x1, x21
    mov x2, x23
    mov x3, x24
21: bl _coll_binary
    b 90f
10: cmp x19, #V_FLOAT               // numbers
    b.eq 12f
    cmp x22, #V_FLOAT
    b.eq 11f
    cmp x20, x23                    // int, int
    b.lt 80f
    b.gt 81f
    b 82f
11: mov x0, x20                     // int, float
    mov x1, x23
    bl sq_int_float_cmp
    b 90f
12: cmp x22, #V_FLOAT
    b.eq 13f
    mov x0, x23                     // float, int
    mov x1, x20
    bl sq_int_float_cmp
    neg x0, x0
    b 90f
13: fmov d0, x20                    // float, float
    fmov d1, x23
    fcmp d0, d1
    b.mi 80f
    b.gt 81f
82: mov x0, #0
    b 90f
80: mov x0, #-1
    b 90f
81: mov x0, #1
90: ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x23, x24, [sp, #48]
    ldp x29, x30, [sp], #64
    ret

// -1/0/1 _coll_binary(p1, l1, p2, l2) — leaf; memcmp, then the shorter first
FN _coll_binary
    cmp x1, x3
    csel x9, x1, x3, lo
    cbz x9, 2f
1:  ldrb w10, [x0], #1
    ldrb w11, [x2], #1
    cmp w10, w11
    b.lo 8f
    b.hi 9f
    subs x9, x9, #1
    b.ne 1b
2:  cmp x1, x3
    b.lo 8f
    b.hi 9f
    mov x0, #0
    ret
8:  mov x0, #-1
    ret
9:  mov x0, #1
    ret

// -1/0/1 _coll_nocase(p1, l1, p2, l2) — leaf; ASCII A-Z fold to a-z only
FN _coll_nocase
    cmp x1, x3
    csel x9, x1, x3, lo
    cbz x9, 2f
1:  ldrb w10, [x0], #1
    ldrb w11, [x2], #1
    sub w12, w10, #65
    cmp w12, #26
    b.hs 3f
    add w10, w10, #32
3:  sub w12, w11, #65
    cmp w12, #26
    b.hs 4f
    add w11, w11, #32
4:  cmp w10, w11
    b.lo 8f
    b.hi 9f
    subs x9, x9, #1
    b.ne 1b
2:  cmp x1, x3
    b.lo 8f
    b.hi 9f
    mov x0, #0
    ret
8:  mov x0, #-1
    ret
9:  mov x0, #1
    ret

// -1/0/1 _coll_rtrim(p1, l1, p2, l2) — trailing spaces ignored, then BINARY
FN _coll_rtrim
1:  cbz x1, 2f
    sub x9, x1, #1
    ldrb w10, [x0, x9]
    cmp w10, #32
    b.ne 2f
    mov x1, x9
    b 1b
2:  cbz x3, 3f
    sub x9, x3, #1
    ldrb w10, [x2, x9]
    cmp w10, #32
    b.ne 3f
    mov x3, x9
    b 2b
3:  b _coll_binary

// ---------------------------------------------------------------------------
//  D4: record encoding
// ---------------------------------------------------------------------------

// n _sq_varint_len(value) — leaf: bytes of SQLite's varint
FN _sq_varint_len
    lsr x9, x0, #56
    cbnz x9, 2f                     // more than 56 bits: 9 bytes
    mov x9, #1
1:  lsr x0, x0, #7
    cbz x0, 3f
    add x9, x9, #1
    b 1b
2:  mov x0, #9
    ret
3:  mov x0, x9
    ret

// n _sq_put_varint(ptr, value) — leaf; writes the varint, returns its size
FN _sq_put_varint
    lsr x9, x1, #56
    cbnz x9, 5f
    mov x9, #1                      // count the 7-bit groups
    mov x10, x1
1:  lsr x10, x10, #7
    cbz x10, 2f
    add x9, x9, #1
    b 1b
2:  sub x10, x9, #1                 // last byte: low 7 bits, no high bit
    and x11, x1, #0x7f
    strb w11, [x0, x10]
    mov x12, x1
3:  cbz x10, 4f
    sub x10, x10, #1
    lsr x12, x12, #7
    and x11, x12, #0x7f
    orr x11, x11, #0x80
    strb w11, [x0, x10]
    b 3b
4:  mov x0, x9
    ret
5:  strb w1, [x0, #8]               // 9 bytes: the last carries 8 bits
    lsr x12, x1, #8
    mov x10, #8
6:  sub x10, x10, #1
    and x11, x12, #0x7f
    orr x11, x11, #0x80
    strb w11, [x0, x10]
    lsr x12, x12, #7
    cbnz x10, 6b
    mov x0, #9
    ret

// (serial, size) rec_serial(t, a, b, flags) — leaf: a value's serial type
// and data size
rec_serial:
    and x0, x0, #0xff               // V_JSON etc. → the base type
    cmp x0, #V_INT
    b.eq 10f
    cmp x0, #V_BOOL
    b.eq 10f
    cmp x0, #V_FLOAT
    b.eq 20f
    cmp x0, #V_STR
    b.eq 30f
    cmp x0, #V_HTML
    b.eq 30f
    cmp x0, #V_BLOB
    b.eq 40f
    mov x0, #0                      // NULL (and anything else)
    mov x1, #0
    ret
10: tst x3, #REC_FMT4
    b.eq 11f
    cmp x1, #1
    b.hi 11f                        // unsigned: only 0 and 1
    add x0, x1, #8
    mov x1, #0
    ret
11: mov x9, #127                    // smallest two's-complement width
    cmp x1, x9
    b.gt 12f
    cmn x1, #128
    b.lt 12f
    mov x0, #1
    mov x1, #1
    ret
12: mov x9, #32767
    cmp x1, x9
    b.gt 13f
    mov x9, #-32768
    cmp x1, x9
    b.lt 13f
    mov x0, #2
    mov x1, #2
    ret
13: mov x9, #0x7fffff
    cmp x1, x9
    b.gt 14f
    mov x9, #-0x800000
    cmp x1, x9
    b.lt 14f
    mov x0, #3
    mov x1, #3
    ret
14: mov x9, #0x7fffffff
    cmp x1, x9
    b.gt 15f
    mov x9, #-0x80000000
    cmp x1, x9
    b.lt 15f
    mov x0, #4
    mov x1, #4
    ret
15: mov x9, #0x7fffffffffff
    cmp x1, x9
    b.gt 16f
    mov x9, #-0x800000000000
    cmp x1, x9
    b.lt 16f
    mov x0, #5
    mov x1, #6
    ret
16: mov x0, #6
    mov x1, #8
    ret
20: mov x0, #7
    mov x1, #8
    ret
30: lsl x0, x2, #1                  // text: 2n + 13
    add x0, x0, #13
    mov x1, x2
    ret
40: lsl x0, x2, #1                  // blob: 2n + 12
    add x0, x0, #12
    mov x1, x2
    ret

// (ptr, len) _rec_encode(slots, n, flags)
//   SQLite's record format: a varint header size, one serial-type varint
//   per value, then the values (big-endian integers in the fewest bytes,
//   8-byte IEEE REALs, raw TEXT / BLOB). The record lives in the request
//   arena; ptr 0 when it is full.
FN _rec_encode
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, #0                     // header bytes (serial types)
    mov x23, #0                     // data bytes
    mov x24, #0
1:  cmp x24, x20                    // pass 1: sizes
    b.hs 2f
    mov x9, #SLOT_SIZE
    madd x9, x24, x9, x19
    ldp x0, x1, [x9]
    ldr x2, [x9, #SLOT_B]
    mov x3, x21
    bl rec_serial
    add x23, x23, x1
    bl _sq_varint_len
    add x22, x22, x0
    add x24, x24, #1
    b 1b
2:  cmp x22, #126                   // the header size counts itself
    b.hi 3f
    add x22, x22, #1
    b 4f
3:  mov x0, x22
    bl _sq_varint_len
    mov x25, x0
    add x22, x22, x0
    mov x0, x22
    bl _sq_varint_len
    cmp x25, x0
    b.hs 4f
    add x22, x22, #1
4:  add x0, x22, x23
    bl _arena_alloc
    cbz x0, 90f
    mov x25, x0                     // record
    mov x26, x0                     // header cursor
    mov x1, x22
    bl _sq_put_varint
    add x26, x26, x0
    add x27, x25, x22               // data cursor
    mov x24, #0
5:  cmp x24, x20                    // pass 2: write
    b.hs 8f
    mov x9, #SLOT_SIZE
    madd x28, x24, x9, x19
    ldp x0, x1, [x28]
    ldr x2, [x28, #SLOT_B]
    mov x3, x21
    bl rec_serial
    mov x9, x0
    mov x10, x1                     // data size
    mov x0, x26
    mov x1, x9
    stp x9, x10, [sp, #-16]!
    bl _sq_put_varint
    ldp x9, x10, [sp], #16
    add x26, x26, x0
    cbz x10, 7f
    cmp x9, #12
    b.hs 6f
    ldr x11, [x28, #SLOT_A]         // numbers: big-endian, x10 bytes
    sub x12, x10, #1
51: strb w11, [x27, x12]
    lsr x11, x11, #8
    subs x12, x12, #1
    b.ge 51b
    add x27, x27, x10
    b 7f
6:  mov x0, x27                     // text / blob
    ldr x1, [x28, #SLOT_A]
    mov x2, x10
    bl _sq_copy
    mov x27, x0
7:  add x24, x24, #1
    b 5b
8:  mov x0, x25
    add x1, x22, x23
    LEAVE
90: mov x0, #0
    mov x1, #0
    LEAVE
