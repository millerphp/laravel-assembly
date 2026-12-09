# ============================================================================
#  SQLite record format (x86-64 port of Record.arm64.s) — varints, serial
#  types, record decoding, SQLite's value ordering and the built-in
#  collations. Contract: framework/View/ENGINE.md, "SQLite storage";
#  layouts: sqlite.inc.
#
#    (value, nbytes)  _sq_varint(ptr, avail)           nbytes 0 = truncated
#    (ncols, err)     _rec_decode(ptr, len, out, max, copy)
#    (cmp, err)       _rec_compare(ptr, len, key, nkey, keyinfo)
#    -1/0/1           _sq_value_cmp(slot1*, slot2*, coll)
#    -1/0/1           _coll_binary / _coll_nocase / _coll_rtrim (p1,l1,p2,l2)
#    dst_end          _sq_copy(dst, src, len)
#  D4 (writes):
#    n                _sq_varint_len(value)            1..9
#    n                _sq_put_varint(ptr, value)       bytes written
#    (ptr, len)       _rec_encode(slots, n, flags)     record in the arena; REC_FMT4
# ============================================================================
.include "laravel.inc"
.include "sqlite.inc"

SECTION_CONST
# bytes of data for serial types 0..11 (10, 11 are reserved: 0xff)
l_serial_size:
    .byte 0, 1, 2, 3, 4, 6, 8, 8, 0, 0, 0xff, 0xff
SECTION_CSTRING
l_empty: .asciz ""

SECTION_TEXT

# dst_end _sq_copy(dst, src, len) — leaf; 16 bytes at a time
FN _sq_copy
    mov rax, rdi
    cmp rdx, 16
    jb 2f
1:  movdqu xmm0, xmmword ptr [rsi]
    movdqu xmmword ptr [rax], xmm0
    add rsi, 16
    add rax, 16
    sub rdx, 16
    cmp rdx, 16
    jae 1b
2:  test rdx, rdx
    jz 4f
3:  movzx ecx, byte ptr [rsi]
    mov byte ptr [rax], cl
    inc rsi
    inc rax
    dec rdx
    jnz 3b
4:  ret

# (value, nbytes) _sq_varint(ptr, avail) — leaf. SQLite's 1..9 byte
# big-endian varint: 7 bits per byte while the high bit is set; a 9th byte
# contributes all 8 bits. nbytes = 0 when it does not fit in avail.
FN _sq_varint
    xor eax, eax
    xor edx, edx
1:  cmp rdx, 8
    je 3f
    cmp rdx, rsi
    jae 8f
    movzx ecx, byte ptr [rdi + rdx]
    inc rdx
    shl rax, 7
    mov r8d, ecx
    and r8d, 0x7f
    or rax, r8
    test ecx, 0x80
    jnz 1b
    ret                             # rdx = nbytes
3:  cmp rsi, 9
    jb 8f
    movzx ecx, byte ptr [rdi + 8]
    shl rax, 8
    or rax, rcx
    mov edx, 9
    ret
8:  xor eax, eax
    xor edx, edx
    ret

# (t, a, b) sq_value(st, data, size) — leaf; one field, pointing into data
sq_value:
    test rdi, rdi
    jz 7f
    cmp rdi, 12
    jae 5f
    cmp rdi, 8
    je 6f
    cmp rdi, 9
    je 61f
    # 1..7: big-endian, `size` bytes
    xor eax, eax
    mov rcx, rdx
    mov r8, rsi
1:  shl rax, 8
    movzx r9d, byte ptr [r8]
    or rax, r9
    inc r8
    dec rcx
    jnz 1b
    cmp rdi, 7
    je 4f
    lea rcx, [rdx * 8]
    neg rcx
    add rcx, 64                     # sign-extend from size*8 bits
    shl rax, cl
    sar rax, cl
    mov rdx, rax
    mov eax, V_INT
    xor ecx, ecx
    ret
4:  mov rdx, rax
    mov eax, V_FLOAT
    xor ecx, ecx
    ret
5:  mov rcx, rdx                    # >= 12: blob (even), text (odd)
    mov rdx, rsi                    # a = data, b = size
    mov eax, V_BLOB
    mov r8d, V_STR
    test edi, 1
    cmovnz eax, r8d
    ret
6:  xor edx, edx
    jmp 62f
61: mov edx, 1
62: mov eax, V_INT
    xor ecx, ecx
    ret
7:  mov eax, V_NULL
    xor edx, edx
    xor ecx, ecx
    ret

# (ncols, err) _rec_decode(ptr, len, out, max, copy)
#   Decodes the record's header and its first `max` fields into `out`
#   (24-byte slots); ncols counts every field of the record. With copy != 0
#   TEXT / BLOB bytes are copied into the request arena, otherwise they point
#   into ptr. Every size is checked against len: a record that does not fit
#   is SQ_CORRUPT.
#   rbx column, r12 out, r13 header cursor, r14 header end, r15 data cursor
#   [rsp] field size, [8] type, [16] src, [24] dst, [32] max, [40] copy,
#   [48] data end, [56] ptr
.equ RD_SIZE, 0
.equ RD_TYPE, 8
.equ RD_SRC,  16
.equ RD_DST,  24
.equ RD_MAX,  32
.equ RD_COPY, 40
.equ RD_END,  48
.equ RD_PTR,  56
FN _rec_decode
    ENTER 64
    mov qword ptr [rsp + RD_PTR], rdi
    mov r12, rdx
    mov qword ptr [rsp + RD_MAX], rcx
    mov qword ptr [rsp + RD_COPY], r8
    lea rax, [rdi + rsi]
    mov qword ptr [rsp + RD_END], rax  # data end
    mov rbx, rsi                    # len (until the loop)
    call _sq_varint                 # header size
    test rdx, rdx
    jz 90f
    cmp rax, rdx
    jb 90f
    cmp rax, rbx
    ja 90f
    mov rcx, qword ptr [rsp + RD_PTR]
    lea r13, [rcx + rdx]            # header cursor
    lea r14, [rcx + rax]            # header end
    mov r15, r14                    # data cursor
    xor ebx, ebx                    # column
1:  cmp r13, r14
    jae 9f
    mov rdi, r13
    mov rsi, r14
    sub rsi, r13
    call _sq_varint
    test rdx, rdx
    jz 90f
    add r13, rdx
    mov rdi, rax                    # serial type
    cmp rdi, 12
    jae 2f
    LA rcx, l_serial_size
    movzx edx, byte ptr [rcx + rdi]
    cmp edx, 0xff
    je 90f
    jmp 3f
2:  lea rdx, [rdi - 12]
    shr rdx, 1
3:  mov rcx, qword ptr [rsp + RD_END]
    sub rcx, r15
    cmp rdx, rcx
    ja 90f
    mov qword ptr [rsp + RD_SIZE], rdx
    cmp rbx, qword ptr [rsp + RD_MAX]
    jae 6f
    mov rsi, r15
    call sq_value                   # (t, a, b) = rax, rdx, rcx
    cmp qword ptr [rsp + RD_COPY], 0
    je 5f
    cmp rax, V_STR
    je 4f
    cmp rax, V_BLOB
    jne 5f
4:  test rcx, rcx
    jnz 41f
    LA rdx, l_empty
    jmp 5f
41: mov qword ptr [rsp + RD_TYPE], rax
    mov qword ptr [rsp + RD_SRC], rdx
    mov rdi, rcx
    call _arena_alloc
    test rax, rax
    jz 91f
    mov qword ptr [rsp + RD_DST], rax
    mov rdi, rax
    mov rsi, qword ptr [rsp + RD_SRC]
    mov rdx, qword ptr [rsp + RD_SIZE]
    call _sq_copy
    mov rax, qword ptr [rsp + RD_TYPE]
    mov rdx, qword ptr [rsp + RD_DST]
    mov rcx, qword ptr [rsp + RD_SIZE]
5:  mov qword ptr [r12 + SLOT_T], rax
    mov qword ptr [r12 + SLOT_A], rdx
    mov qword ptr [r12 + SLOT_B], rcx
    add r12, SLOT_SIZE
6:  add r15, qword ptr [rsp + RD_SIZE]
    inc rbx
    jmp 1b
9:  mov rax, rbx
    mov edx, SQ_OK
    LEAVE
90: xor eax, eax
    mov edx, SQ_CORRUPT
    LEAVE
91: xor eax, eax
    mov edx, SQ_NOMEM
    LEAVE

# (cmp, err) _rec_compare(ptr, len, key, nkey, keyinfo)
#   Compares the record's first nkey fields with the key slots, SQLite's
#   way (_sq_value_cmp, the KEYINFO collation and DESC flag per column).
#   cmp < 0: the record sorts before the key. A record with fewer fields
#   than nkey compares equal on the fields it has (a key prefix).
#   rbx key, r12 nkey, r13 keyinfo, r14 field slots, r15 fields to compare
#   [rsp] column, [8] flags, [16] ptr, [24] len, [32..] 16 decoded fields
FN _rec_compare
    ENTER (32 + 16 * SLOT_SIZE)
    mov rbx, rdx
    mov r12, rcx
    mov r13, r8
    lea r14, [rsp + 32]
    mov qword ptr [rsp + 16], rdi
    mov qword ptr [rsp + 24], rsi
    cmp r12, 16
    jbe 1f
    imul rdi, r12, SLOT_SIZE
    call _arena_alloc
    test rax, rax
    jz 91f
    mov r14, rax
1:  mov rdi, qword ptr [rsp + 16]
    mov rsi, qword ptr [rsp + 24]
    mov rdx, r14
    mov rcx, r12
    xor r8d, r8d
    call _rec_decode
    test rdx, rdx
    jnz 92f
    mov r15, r12
    cmp rax, r12
    cmovb r15, rax                  # fields to compare
    mov qword ptr [rsp], 0          # column
2:  mov rcx, qword ptr [rsp]
    cmp rcx, r15
    jae 8f
    xor edx, edx                    # collation
    mov qword ptr [rsp + 8], 0      # flags
    test r13, r13
    jz 3f
    cmp rcx, qword ptr [r13 + KI_N]
    jae 3f
    mov rax, rcx
    shl rax, 4
    add rax, r13
    mov rdx, qword ptr [rax + KI_COLS + KIC_COLL]
    mov r8, qword ptr [rax + KI_COLS + KIC_FLAGS]
    mov qword ptr [rsp + 8], r8
3:  imul rcx, rcx, SLOT_SIZE
    lea rdi, [r14 + rcx]
    lea rsi, [rbx + rcx]
    call _sq_value_cmp
    test rax, rax
    jnz 4f
    inc qword ptr [rsp]
    jmp 2b
4:  test qword ptr [rsp + 8], KIF_DESC
    jz 5f
    neg rax
5:  mov edx, SQ_OK
    LEAVE
8:  xor eax, eax
    mov edx, SQ_OK
    LEAVE
91: xor eax, eax
    mov edx, SQ_NOMEM
    LEAVE
92: xor eax, eax                    # rdx = the decode error
    LEAVE

# int sq_class(t) — leaf (touches rax only): SQLite's sort classes
# NULL 0 < numeric 1 < text 2 < blob 3
sq_class:
    cmp rdi, V_INT
    je 1f
    cmp rdi, V_FLOAT
    je 1f
    cmp rdi, V_BOOL
    je 1f
    cmp rdi, V_STR
    je 2f
    cmp rdi, V_HTML
    je 2f
    cmp rdi, V_BLOB
    je 3f
    xor eax, eax
    ret
1:  mov eax, 1
    ret
2:  mov eax, 2
    ret
3:  mov eax, 3
    ret

# -1/0/1 sq_int_float_cmp(i, r_bits) — leaf; exact, as sqlite3IntFloatCompare
#   (a NaN r compares as 0.0 against i, and never as less / greater after)
sq_int_float_cmp:
    movq xmm1, rsi
    mov rax, 0xC3E0000000000000     # -2^63
    movq xmm2, rax
    ucomisd xmm1, xmm2
    jp 5f
    jb 1f                           # r < -2^63: i is larger
    mov rax, 0x43E0000000000000     # 2^63
    movq xmm2, rax
    ucomisd xmm1, xmm2
    jae 2f                          # r >= 2^63: i is smaller
    cvttsd2si rcx, xmm1
    cmp rdi, rcx
    jl 2f
    jg 1f
    cvtsi2sd xmm3, rdi
    ucomisd xmm3, xmm1
    jb 2f
    ja 1f
    xor eax, eax
    ret
1:  mov eax, 1
    ret
2:  mov rax, -1
    ret
5:  test rdi, rdi                   # NaN: as the arm fcvtzs (0)
    jl 2b
    jg 1b
    xor eax, eax
    ret

# -1/0/1 _sq_value_cmp(slot1*, slot2*, coll) — SQLite's ordering:
#   NULL < INTEGER/REAL (compared numerically, exactly) < TEXT (by the
#   collation, 0 = BINARY) < BLOB (memcmp, then length). V_BOOL counts as
#   an integer, V_UNDEF as NULL.
#   rbx t1, r12 a1, r13 b1, r14 t2, r15 a2; [rsp] b2, [rsp + 8] coll
FN _sq_value_cmp
    ENTER 16
    mov qword ptr [rsp + 8], rdx
    mov r14, qword ptr [rsi + SLOT_T]
    mov r15, qword ptr [rsi + SLOT_A]
    mov rax, qword ptr [rsi + SLOT_B]
    mov qword ptr [rsp], rax
    mov rbx, qword ptr [rdi + SLOT_T]
    mov r12, qword ptr [rdi + SLOT_A]
    mov r13, qword ptr [rdi + SLOT_B]
    mov rdi, rbx
    call sq_class
    mov r8, rax
    mov rdi, r14
    call sq_class
    cmp r8, rax
    jb 80f
    ja 81f
    cmp r8, 1
    jb 82f
    je 10f
    mov rdi, r12                    # text / blob
    mov rsi, r13
    mov rdx, r15
    mov rcx, qword ptr [rsp]
    cmp r8, 2
    jne 21f                         # blob: BINARY
    mov rax, qword ptr [rsp + 8]
    test rax, rax
    jz 21f
    call rax
    jmp 90f
21: call _coll_binary
    jmp 90f
10: cmp rbx, V_FLOAT                # numbers
    je 12f
    cmp r14, V_FLOAT
    je 11f
    cmp r12, r15                    # int, int
    jl 80f
    jg 81f
    jmp 82f
11: mov rdi, r12                    # int, float
    mov rsi, r15
    call sq_int_float_cmp
    jmp 90f
12: cmp r14, V_FLOAT
    je 13f
    mov rdi, r15                    # float, int
    mov rsi, r12
    call sq_int_float_cmp
    neg rax
    jmp 90f
13: movq xmm0, r12                  # float, float
    movq xmm1, r15
    ucomisd xmm0, xmm1
    jp 82f
    jb 80f
    ja 81f
82: xor eax, eax
    jmp 90f
80: mov rax, -1
    jmp 90f
81: mov eax, 1
90: LEAVE

# -1/0/1 _coll_binary(p1, l1, p2, l2) — leaf; memcmp, then the shorter first
FN _coll_binary
    mov r8, rsi
    cmp rcx, rsi
    cmovb r8, rcx
    test r8, r8
    jz 2f
1:  movzx eax, byte ptr [rdi]
    movzx r9d, byte ptr [rdx]
    inc rdi
    inc rdx
    cmp eax, r9d
    jb 8f
    ja 9f
    dec r8
    jnz 1b
2:  cmp rsi, rcx
    jb 8f
    ja 9f
    xor eax, eax
    ret
8:  mov rax, -1
    ret
9:  mov eax, 1
    ret

# -1/0/1 _coll_nocase(p1, l1, p2, l2) — leaf; ASCII A-Z fold to a-z only
FN _coll_nocase
    mov r8, rsi
    cmp rcx, rsi
    cmovb r8, rcx
    test r8, r8
    jz 2f
1:  movzx eax, byte ptr [rdi]
    movzx r9d, byte ptr [rdx]
    inc rdi
    inc rdx
    lea r10d, [rax - 65]
    cmp r10d, 26
    jae 3f
    add eax, 32
3:  lea r10d, [r9 - 65]
    cmp r10d, 26
    jae 4f
    add r9d, 32
4:  cmp eax, r9d
    jb 8f
    ja 9f
    dec r8
    jnz 1b
2:  cmp rsi, rcx
    jb 8f
    ja 9f
    xor eax, eax
    ret
8:  mov rax, -1
    ret
9:  mov eax, 1
    ret

# -1/0/1 _coll_rtrim(p1, l1, p2, l2) — trailing spaces ignored, then BINARY
FN _coll_rtrim
1:  test rsi, rsi
    jz 2f
    cmp byte ptr [rdi + rsi - 1], 32
    jne 2f
    dec rsi
    jmp 1b
2:  test rcx, rcx
    jz 3f
    cmp byte ptr [rdx + rcx - 1], 32
    jne 3f
    dec rcx
    jmp 2b
3:  jmp _coll_binary

# ---------------------------------------------------------------------------
#  D4: record encoding
# ---------------------------------------------------------------------------

# n _sq_varint_len(value) — leaf: bytes of SQLite's varint (clobbers rax, rcx)
FN _sq_varint_len
    mov rcx, rdi
    shr rcx, 56
    jnz 2f                          # more than 56 bits: 9 bytes
    mov eax, 1
    mov rcx, rdi
1:  shr rcx, 7
    jz 3f
    inc rax
    jmp 1b
2:  mov eax, 9
3:  ret

# n _sq_put_varint(ptr, value) — leaf; writes the varint, returns its size
#   (clobbers rax, rcx, rdx, r8)
FN _sq_put_varint
    mov rax, rsi
    shr rax, 56
    jnz 5f
    mov eax, 1                      # count the 7-bit groups
    mov rcx, rsi
1:  shr rcx, 7
    jz 2f
    inc rax
    jmp 1b
2:  lea rcx, [rax - 1]              # last byte: low 7 bits, no high bit
    mov edx, esi
    and edx, 0x7f
    mov byte ptr [rdi + rcx], dl
    mov r8, rsi
3:  test rcx, rcx
    jz 4f
    dec rcx
    shr r8, 7
    mov edx, r8d
    and edx, 0x7f
    or edx, 0x80
    mov byte ptr [rdi + rcx], dl
    jmp 3b
4:  ret
5:  mov byte ptr [rdi + 8], sil     # 9 bytes: the last carries 8 bits
    mov r8, rsi
    shr r8, 8
    mov ecx, 8
6:  dec rcx
    mov edx, r8d
    and edx, 0x7f
    or edx, 0x80
    mov byte ptr [rdi + rcx], dl
    shr r8, 7
    test rcx, rcx
    jnz 6b
    mov eax, 9
    ret

# (serial, size) rec_serial(t, a, b, flags) — leaf: a value's serial type
# and data size (rax, rdx; clobbers nothing else)
rec_serial:
    movzx eax, dil                  # V_JSON etc. → the base type
    cmp eax, V_INT
    je 10f
    cmp eax, V_BOOL
    je 10f
    cmp eax, V_FLOAT
    je 20f
    cmp eax, V_STR
    je 30f
    cmp eax, V_HTML
    je 30f
    cmp eax, V_BLOB
    je 40f
    xor eax, eax                    # NULL (and anything else)
    xor edx, edx
    ret
10: test rcx, REC_FMT4
    jz 11f
    cmp rsi, 1
    ja 11f                          # unsigned: only 0 and 1
    lea rax, [rsi + 8]
    xor edx, edx
    ret
11: cmp rsi, 127                    # smallest two's-complement width
    jg 12f
    cmp rsi, -128
    jl 12f
    mov eax, 1
    mov edx, 1
    ret
12: cmp rsi, 32767
    jg 13f
    cmp rsi, -32768
    jl 13f
    mov eax, 2
    mov edx, 2
    ret
13: cmp rsi, 0x7fffff
    jg 14f
    cmp rsi, -0x800000
    jl 14f
    mov eax, 3
    mov edx, 3
    ret
14: cmp rsi, 0x7fffffff
    jg 15f
    cmp rsi, -0x80000000
    jl 15f
    mov eax, 4
    mov edx, 4
    ret
15: mov rax, 0x7fffffffffff
    cmp rsi, rax
    jg 16f
    mov rax, -0x800000000000
    cmp rsi, rax
    jl 16f
    mov eax, 5
    mov edx, 6
    ret
16: mov eax, 6
    mov edx, 8
    ret
20: mov eax, 7
    mov edx, 8
    ret
30: lea rax, [rdx * 2 + 13]         # text: 2n + 13
    ret                             # (size = rdx = n already)
40: lea rax, [rdx * 2 + 12]         # blob: 2n + 12
    ret

# (ptr, len) _rec_encode(slots, n, flags)
#   SQLite's record format: a varint header size, one serial-type varint
#   per value, then the values (big-endian integers in the fewest bytes,
#   8-byte IEEE REALs, raw TEXT / BLOB). The record lives in the request
#   arena; ptr 0 when it is full.
#   arm x19..x28 → rbx slots, r12 n, r13 flags, r14 header bytes,
#   r15 data bytes; [rsp] i (x24), [rsp+8] record (x25), [rsp+16] header
#   cursor (x26), [rsp+24] data cursor (x27), [rsp+32] slot* (x28)
FN _rec_encode
    ENTER 48
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    xor r14d, r14d                  # header bytes (serial types)
    xor r15d, r15d                  # data bytes
    mov qword ptr [rsp], 0
1:  mov rax, qword ptr [rsp]        # pass 1: sizes
    cmp rax, r12
    jae 2f
    imul rax, rax, SLOT_SIZE
    add rax, rbx
    mov rdi, qword ptr [rax + SLOT_T]
    mov rsi, qword ptr [rax + SLOT_A]
    mov rdx, qword ptr [rax + SLOT_B]
    mov rcx, r13
    call rec_serial
    add r15, rdx
    mov rdi, rax
    call _sq_varint_len
    add r14, rax
    inc qword ptr [rsp]
    jmp 1b
2:  cmp r14, 126                    # the header size counts itself
    ja 3f
    inc r14
    jmp 4f
3:  mov rdi, r14
    call _sq_varint_len
    mov qword ptr [rsp + 8], rax
    add r14, rax
    mov rdi, r14
    call _sq_varint_len
    cmp qword ptr [rsp + 8], rax
    jae 4f
    inc r14
4:  lea rdi, [r14 + r15]
    call _arena_alloc
    test rax, rax
    jz 90f
    mov qword ptr [rsp + 8], rax    # record
    mov rdi, rax
    mov rsi, r14
    call _sq_put_varint
    add rax, qword ptr [rsp + 8]
    mov qword ptr [rsp + 16], rax   # header cursor
    mov rax, qword ptr [rsp + 8]
    add rax, r14
    mov qword ptr [rsp + 24], rax   # data cursor
    mov qword ptr [rsp], 0
5:  mov rax, qword ptr [rsp]        # pass 2: write
    cmp rax, r12
    jae 8f
    imul rax, rax, SLOT_SIZE
    add rax, rbx
    mov qword ptr [rsp + 32], rax
    mov rdi, qword ptr [rax + SLOT_T]
    mov rsi, qword ptr [rax + SLOT_A]
    mov rdx, qword ptr [rax + SLOT_B]
    mov rcx, r13
    call rec_serial
    mov qword ptr [rsp + 40], rdx   # data size
    mov rdi, qword ptr [rsp + 16]
    mov rsi, rax
    mov r9, rax                     # serial (put_varint keeps r9)
    call _sq_put_varint
    add qword ptr [rsp + 16], rax
    mov rdx, qword ptr [rsp + 40]
    test rdx, rdx
    jz 7f
    mov rdi, qword ptr [rsp + 24]
    mov rax, qword ptr [rsp + 32]
    mov rsi, qword ptr [rax + SLOT_A]
    cmp r9, 12
    jae 6f
    lea rcx, [rdx - 1]              # numbers: big-endian, rdx bytes
51: mov byte ptr [rdi + rcx], sil
    shr rsi, 8
    dec rcx
    jns 51b
    add qword ptr [rsp + 24], rdx
    jmp 7f
6:  call _sq_copy                   # text / blob
    mov qword ptr [rsp + 24], rax
7:  inc qword ptr [rsp]
    jmp 5b
8:  mov rax, qword ptr [rsp + 8]
    lea rdx, [r14 + r15]
    LEAVE
90: xor eax, eax
    xor edx, edx
    LEAVE
