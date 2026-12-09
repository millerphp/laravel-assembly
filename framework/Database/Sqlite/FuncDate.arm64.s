// ============================================================================
//  SQL function library — date and time (AArch64): date, time, datetime,
//  julianday, unixepoch, strftime, timediff, current_date/time/timestamp.
//  SQLite 3.45.2's date.c, routine by routine (comments name the C
//  function). Contract: framework/View/ENGINE.md, "SQL engine".
//
//  Deviation: there is no timezone database, so 'localtime' and 'utc' treat
//  local time as UTC (the oracle runs with TZ=UTC, where they agree).
//  'now' is the statement time (_sql_now): the real clock, as PDO's SQLite.
// ============================================================================
.include "laravel.inc"
.include "sqlite.inc"

.macro MOV64 reg, val
    movz \reg, #((\val) & 0xffff)
    movk \reg, #(((\val) >> 16) & 0xffff), lsl #16
    movk \reg, #(((\val) >> 32) & 0xffff), lsl #32
    movk \reg, #(((\val) >> 48) & 0xffff), lsl #48
.endm

// load a double constant (given as its bits) into \dreg via x16
.macro FCONST dreg, bits
    MOV64 x16, \bits
    fmov \dreg, x16
.endm

// struct DateTime
.equ DT_IJD,    0
.equ DT_Y,      8
.equ DT_M,      16
.equ DT_D,      24
.equ DT_H,      32
.equ DT_MI,     40
.equ DT_TZ,     48
.equ DT_S,      56          // double
.equ DT_VJD,    64
.equ DT_RAWS,   65
.equ DT_VYMD,   66
.equ DT_VHMS,   67
.equ DT_VTZ,    68
.equ DT_TZSET,  69
.equ DT_ERR,    70
.equ DT_SUBSEC, 71
.equ DT_SIZE,   80

.equ JD_EPOCH_MS, 210866760000000     // 1970-01-01 as julian day * 86400000
.equ JD_MAX,      464269060799999     // 9999-12-31 23:59:59.999

.equ FF_ZERO, 2

SECTION_CONST
.p2align 3
// aXformType: nName, name (8 bytes), rLimit (as double), rXform
l_xform:
    .quad 6
    .ascii "second\0\0"
    .quad 0x42fa640480000000, 0x3ff0000000000000
    .quad 6
    .ascii "minute\0\0"
    .quad 0x429c267b20000000, 0x404e000000000000
    .quad 4
    .ascii "hour\0\0\0\0"
    .quad 0x423e073600000000, 0x40ac200000000000
    .quad 3
    .ascii "day\0\0\0\0\0"
    .quad 0x41547f8b40000000, 0x40f5180000000000
    .quad 5
    .ascii "month\0\0\0"
    .quad 0x41058d1000000000, 0x4143c68000000000
    .quad 4
    .ascii "year\0\0\0\0"
    .quad 0x40ccbc8000000000, 0x417e133800000000
    .quad 0

SECTION_CSTRING
s_now:       .asciz "now"
s_subsec:    .asciz "subsec"
s_subsecond: .asciz "subsecond"
s_auto:      .asciz "auto"
s_julianday: .asciz "julianday"
s_localtime: .asciz "localtime"
s_unixepoch: .asciz "unixepoch"
s_utc:       .asciz "utc"
s_weekday:   .asciz "weekday "
s_startof:   .asciz "start of "
s_month:     .asciz "month"
s_year:      .asciz "year"
s_day:       .asciz "day"
s_AM:        .asciz "AMPMampm"

SECTION_TEXT

// ---------------------------------------------------------------------------
//  small helpers
// ---------------------------------------------------------------------------

// 0/1 Lisdigit(w0) — leaf
Lisdigit:
    sub w9, w0, #'0'
    cmp w9, #9
    cset x0, ls
    ret

// 0/1 Lisspace(w0) — leaf; sqlite3Isspace
Lisspace:
    cmp w0, #' '
    b.eq 1f
    sub w9, w0, #9
    cmp w9, #4
    b.ls 1f
    mov x0, #0
    ret
1:  mov x0, #1
    ret

// (val, ok) Lgetdig(z, n, min, max, nextc) — leaf; one getDigits() item:
// exactly n digits in [min, max], followed by nextc (0: anything)
Lgetdig:
    mov x9, #0
    mov x10, #0
1:  cmp x10, x1
    b.ge 2f
    ldrb w11, [x0, x10]
    sub w11, w11, #'0'
    cmp w11, #9
    b.hi 8f
    mov x12, #10
    madd x9, x9, x12, x11
    add x10, x10, #1
    b 1b
2:  cmp x9, x2
    b.lt 8f
    cmp x9, x3
    b.gt 8f
    cbz x4, 3f
    ldrb w11, [x0, x1]
    cmp w11, w4
    b.ne 8f
3:  mov x0, x9
    mov x1, #1
    ret
8:  mov x1, #0
    ret

// eq Lstricmp(z, cstr) — leaf; sqlite3_stricmp: ASCII case-insensitive equal
Lstricmp:
1:  ldrb w9, [x0], #1
    ldrb w10, [x1], #1
    sub w11, w9, #'A'
    cmp w11, #25
    b.hi 2f
    add w9, w9, #32
2:  sub w11, w10, #'A'
    cmp w11, #25
    b.hi 3f
    add w10, w10, #32
3:  cmp w9, w10
    b.ne 8f
    cbnz w9, 1b
    mov x0, #1
    ret
8:  mov x0, #0
    ret

// eq Lstrnicmp(z, cstr, n) — leaf; first n bytes case-insensitively equal
Lstrnicmp:
1:  cbz x2, 9f
    ldrb w9, [x0], #1
    ldrb w10, [x1], #1
    sub w11, w9, #'A'
    cmp w11, #25
    b.hi 2f
    add w9, w9, #32
2:  sub w11, w10, #'A'
    cmp w11, #25
    b.hi 3f
    add w10, w10, #32
3:  cmp w9, w10
    b.ne 8f
    cbz w9, 9f
    sub x2, x2, #1
    b 1b
9:  mov x0, #1
    ret
8:  mov x0, #0
    ret

// len Lstrlen(z) — leaf
Lstrlen:
    mov x9, x0
1:  ldrb w10, [x9], #1
    cbnz w10, 1b
    sub x0, x9, x0
    sub x0, x0, #1
    ret

// datetimeError(p)
Ldt_error:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x9, #0
1:  str xzr, [x0, x9]
    add x9, x9, #8
    cmp x9, #DT_SIZE
    b.lt 1b
    mov w9, #1
    strb w9, [x0, #DT_ERR]
    ldp x29, x30, [sp], #16
    ret

// cstr Ltext_z(slot*) — the value's text, NUL-terminated in the arena; 0 for NULL
Ltext_z:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    bl _sqlu_text
    cbnz x2, 8f
    mov x19, x0
    mov x20, x1
    add x0, x1, #1
    bl _arena_alloc
    cbz x0, 8f
    str x0, [sp, #32]
    mov x1, x19
    mov x2, x20
    bl _mem_copy
    strb wzr, [x0]
    ldr x0, [sp, #32]
    b 9f
8:  mov x0, #0
9:  ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #48
    ret

// ---------------------------------------------------------------------------
//  parseTimezone(z, p) → 0 ok / 1 error
// ---------------------------------------------------------------------------
Lparse_tz:
    ENTER
    mov x19, x0
    mov x20, x1
1:  ldrb w0, [x19]
    bl Lisspace
    cbz x0, 2f
    add x19, x19, #1
    b 1b
2:  str xzr, [x20, #DT_TZ]
    ldrb w9, [x19]
    mov x21, #-1
    cmp w9, #'-'
    b.eq 3f
    mov x21, #1
    cmp w9, #'+'
    b.eq 3f
    orr w10, w9, #0x20
    cmp w10, #'z'
    b.eq 5f
    cmp w9, #0
    cset x0, ne
    LEAVE
3:  add x19, x19, #1
    mov x0, x19
    mov x1, #2
    mov x2, #0
    mov x3, #14
    mov x4, #':'
    bl Lgetdig
    cbz x1, 8f
    mov x22, x0
    add x0, x19, #3
    mov x1, #2
    mov x2, #0
    mov x3, #59
    mov x4, #0
    bl Lgetdig
    cbz x1, 8f
    mov x9, #60
    madd x0, x22, x9, x0
    mul x0, x0, x21
    str x0, [x20, #DT_TZ]
    add x19, x19, #5
    b 6f
5:  add x19, x19, #1
6:  ldrb w0, [x19]
    bl Lisspace
    cbz x0, 7f
    add x19, x19, #1
    b 6b
7:  mov w9, #1
    strb w9, [x20, #DT_TZSET]
    ldrb w9, [x19]
    cmp w9, #0
    cset x0, ne
    LEAVE
8:  mov x0, #1
    LEAVE

// ---------------------------------------------------------------------------
//  parseHhMmSs(z, p) → 0 ok / 1 error
// ---------------------------------------------------------------------------
Lparse_hms:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x1, #2
    mov x2, #0
    mov x3, #24
    mov x4, #':'
    bl Lgetdig
    cbz x1, 8f
    mov x21, x0                     // h
    add x0, x19, #3
    mov x1, #2
    mov x2, #0
    mov x3, #59
    mov x4, #0
    bl Lgetdig
    cbz x1, 8f
    mov x22, x0                     // m
    add x19, x19, #5
    mov x23, #0                     // s
    mov x24, #0                     // ms bits
    ldrb w9, [x19]
    cmp w9, #':'
    b.ne 5f
    add x19, x19, #1
    mov x0, x19
    mov x1, #2
    mov x2, #0
    mov x3, #59
    mov x4, #0
    bl Lgetdig
    cbz x1, 8f
    mov x23, x0
    add x19, x19, #2
    ldrb w9, [x19]
    cmp w9, #'.'
    b.ne 5f
    ldrb w0, [x19, #1]
    bl Lisdigit
    cbz x0, 5f
    add x19, x19, #1
    fmov d0, xzr                    // ms
    fmov d1, #1.0                   // rScale
    fmov d2, #10.0
1:  ldrb w9, [x19]
    sub w9, w9, #'0'
    cmp w9, #9
    b.hi 2f
    fmul d0, d0, d2                 // ms*10.0 + *zDate - '0', as C groups it
    add w9, w9, #'0'
    ucvtf d3, w9
    fadd d0, d0, d3
    fmov d3, #24.0
    fadd d3, d3, d3
    fsub d0, d0, d3
    fmul d1, d1, d2
    add x19, x19, #1
    b 1b
2:  fdiv d0, d0, d1
    fmov x24, d0
5:  strb wzr, [x20, #DT_VJD]
    strb wzr, [x20, #DT_RAWS]
    mov w9, #1
    strb w9, [x20, #DT_VHMS]
    str x21, [x20, #DT_H]
    str x22, [x20, #DT_MI]
    scvtf d0, x23
    fmov d1, x24
    fadd d0, d0, d1
    str d0, [x20, #DT_S]
    mov x0, x19
    mov x1, x20
    bl Lparse_tz
    cbnz x0, 8f
    ldr x9, [x20, #DT_TZ]
    cmp x9, #0
    cset w9, ne
    strb w9, [x20, #DT_VTZ]
    mov x0, #0
    LEAVE
8:  mov x0, #1
    LEAVE

// ---------------------------------------------------------------------------
//  computeJD(p)
// ---------------------------------------------------------------------------
Lcompute_jd:
    ldrb w9, [x0, #DT_VJD]
    cbz w9, 1f
    ret
1:  mov x10, #2000
    mov x11, #1
    mov x12, #1
    ldrb w9, [x0, #DT_VYMD]
    cbz w9, 2f
    ldr x10, [x0, #DT_Y]
    ldr x11, [x0, #DT_M]
    ldr x12, [x0, #DT_D]
2:  mov x9, #-4713
    cmp x10, x9
    b.lt Ldt_error
    mov x9, #9999
    cmp x10, x9
    b.gt Ldt_error
    ldrb w9, [x0, #DT_RAWS]
    cbnz w9, Ldt_error
    cmp x11, #2
    b.gt 3f
    sub x10, x10, #1
    add x11, x11, #12
3:  mov x13, #100
    sdiv x14, x10, x13              // A
    mov x15, #4
    sdiv x15, x14, x15
    mov x9, #2
    sub x9, x9, x14
    add x9, x9, x15                 // B
    mov x15, #4716
    add x14, x10, x15
    mov x15, #36525
    mul x14, x14, x15
    sdiv x14, x14, x13              // X1
    add x15, x11, #1
    MOV64 x16, 306001
    mul x15, x15, x16
    mov x16, #10000
    sdiv x15, x15, x16              // X2
    add x14, x14, x15
    add x14, x14, x12
    add x14, x14, x9
    scvtf d0, x14
    FCONST d1, 0x4097d20000000000   // 1524.5
    fsub d0, d0, d1
    FCONST d1, 0x4194997000000000   // 86400000.0
    fmul d0, d0, d1
    fcvtzs x14, d0
    mov w9, #1
    strb w9, [x0, #DT_VJD]
    ldrb w9, [x0, #DT_VHMS]
    cbz w9, 9f
    ldr x9, [x0, #DT_H]
    MOV64 x10, 3600000
    mul x9, x9, x10
    ldr x10, [x0, #DT_MI]
    mov x11, #60000
    madd x9, x10, x11, x9
    add x14, x14, x9
    ldr d0, [x0, #DT_S]
    FCONST d1, 0x408f400000000000   // 1000.0
    fmul d0, d0, d1
    fmov d1, #0.5
    fadd d0, d0, d1
    fcvtzs x9, d0
    add x14, x14, x9
    ldrb w9, [x0, #DT_VTZ]
    cbz w9, 9f
    ldr x9, [x0, #DT_TZ]
    mov x10, #60000
    msub x14, x9, x10, x14
    strb wzr, [x0, #DT_VYMD]
    strb wzr, [x0, #DT_VHMS]
    strb wzr, [x0, #DT_VTZ]
9:  str x14, [x0, #DT_IJD]
    ret

// ---------------------------------------------------------------------------
//  parseYyyyMmDd(z, p) → 0 / 1
// ---------------------------------------------------------------------------
Lparse_ymd:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, #0                     // neg
    ldrb w9, [x19]
    cmp w9, #'-'
    b.ne 1f
    add x19, x19, #1
    mov x21, #1
1:  mov x0, x19
    mov x1, #4
    mov x2, #0
    mov x3, #14712
    mov x4, #'-'
    bl Lgetdig
    cbz x1, 8f
    mov x22, x0
    add x0, x19, #5
    mov x1, #2
    mov x2, #1
    mov x3, #12
    mov x4, #'-'
    bl Lgetdig
    cbz x1, 8f
    mov x23, x0
    add x0, x19, #8
    mov x1, #2
    mov x2, #1
    mov x3, #31
    mov x4, #0
    bl Lgetdig
    cbz x1, 8f
    mov x24, x0
    add x19, x19, #10
2:  ldrb w0, [x19]
    cmp w0, #'T'
    b.eq 3f
    bl Lisspace
    cbz x0, 4f
3:  add x19, x19, #1
    b 2b
4:  mov x0, x19
    mov x1, x20
    bl Lparse_hms
    cbz x0, 5f
    ldrb w9, [x19]
    cbnz w9, 8f
    strb wzr, [x20, #DT_VHMS]
5:  strb wzr, [x20, #DT_VJD]
    mov w9, #1
    strb w9, [x20, #DT_VYMD]
    cbz x21, 6f
    neg x22, x22
6:  str x22, [x20, #DT_Y]
    str x23, [x20, #DT_M]
    str x24, [x20, #DT_D]
    ldrb w9, [x20, #DT_VTZ]
    cbz w9, 7f
    mov x0, x20
    bl Lcompute_jd
7:  mov x0, #0
    LEAVE
8:  mov x0, #1
    LEAVE

// setDateTimeToCurrent(ctx, p) → 0
Lset_now:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x1
    bl _sql_now
    mov x9, #1000
    sdiv x0, x0, x9
    MOV64 x9, JD_EPOCH_MS
    add x0, x0, x9
    str x0, [x19, #DT_IJD]
    mov w9, #1
    strb w9, [x19, #DT_VJD]
    mov x0, #0
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// setRawDateNumber(p, d0)
Lset_raw:
    str d0, [x0, #DT_S]
    mov w9, #1
    strb w9, [x0, #DT_RAWS]
    fcmp d0, #0.0
    b.lt 1f
    FCONST d1, 0x41547f8b20000000   // 5373484.5
    fcmp d0, d1
    b.ge 1f
    FCONST d1, 0x4194997000000000
    fmul d0, d0, d1
    fmov d1, #0.5
    fadd d0, d0, d1
    fcvtzs x9, d0
    str x9, [x0, #DT_IJD]
    mov w9, #1
    strb w9, [x0, #DT_VJD]
1:  ret

// parseDateOrTime(ctx, z, p) → 0 / 1
Lparse_dt:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x0, x20
    mov x1, x21
    bl Lparse_ymd
    cbz x0, 7f
    mov x0, x20
    mov x1, x21
    bl Lparse_hms
    cbz x0, 7f
    mov x0, x20
    LA x1, s_now
    bl Lstricmp
    cbz x0, 1f
    mov x0, x19
    mov x1, x21
    bl Lset_now
    LEAVE
1:  mov x0, x20
    bl Lstrlen
    mov x1, x0
    mov x0, x20
    bl _sqlu_atof
    cmp x1, #0
    b.le 2f
    fmov d0, x0
    mov x0, x21
    bl Lset_raw
    b 7f
2:  mov x0, x20
    LA x1, s_subsec
    bl Lstricmp
    cbnz x0, 3f
    mov x0, x20
    LA x1, s_subsecond
    bl Lstricmp
    cbz x0, 8f
3:  mov w9, #1
    strb w9, [x21, #DT_SUBSEC]
    mov x0, x19
    mov x1, x21
    bl Lset_now
    LEAVE
7:  mov x0, #0
    LEAVE
8:  mov x0, #1
    LEAVE

// 0/1 Lvalid_jd(iJD) — leaf
Lvalid_jd:
    MOV64 x9, JD_MAX
    cmp x0, #0
    b.lt 8f
    cmp x0, x9
    b.gt 8f
    mov x0, #1
    ret
8:  mov x0, #0
    ret

// computeYMD(p)
Lcompute_ymd:
    ldrb w9, [x0, #DT_VYMD]
    cbz w9, 1f
    ret
1:  ldrb w9, [x0, #DT_VJD]
    cbnz w9, 2f
    mov x9, #2000
    str x9, [x0, #DT_Y]
    mov x9, #1
    str x9, [x0, #DT_M]
    str x9, [x0, #DT_D]
    b 9f
2:  ldr x10, [x0, #DT_IJD]
    MOV64 x9, JD_MAX
    cmp x10, #0
    b.lt Ldt_error
    cmp x10, x9
    b.gt Ldt_error
    MOV64 x9, 43200000
    add x10, x10, x9
    MOV64 x9, 86400000
    sdiv x10, x10, x9               // Z
    scvtf d0, x10
    FCONST d1, 0x413c7dd040000000   // 1867216.25
    fsub d0, d0, d1
    FCONST d1, 0x40e1d58800000000   // 36524.25
    fdiv d0, d0, d1
    fcvtzs x11, d0                  // A
    mov x9, #4
    sdiv x12, x11, x9
    add x11, x10, x11
    add x11, x11, #1
    sub x11, x11, x12               // A = Z + 1 + A - A/4
    add x11, x11, #1524             // B
    scvtf d0, x11
    FCONST d1, 0x405e866666666666   // 122.1
    fsub d0, d0, d1
    FCONST d1, 0x4076d40000000000   // 365.25
    fdiv d0, d0, d1
    fcvtzs x12, d0                  // C
    and x13, x12, #32767
    mov x9, #36525
    mul x13, x13, x9
    mov x9, #100
    sdiv x13, x13, x9               // D
    sub x14, x11, x13
    scvtf d0, x14
    FCONST d1, 0x403e99a027525461   // 30.6001
    fdiv d0, d0, d1
    fcvtzs x14, d0                  // E
    scvtf d0, x14
    fmul d0, d1, d0
    fcvtzs x15, d0                  // X1
    sub x9, x11, x13
    sub x9, x9, x15
    str x9, [x0, #DT_D]
    sub x9, x14, #1
    sub x10, x14, #13
    cmp x14, #14
    csel x9, x9, x10, lt
    str x9, [x0, #DT_M]
    mov x10, #4716
    sub x11, x12, x10
    sub x10, x10, #1
    sub x10, x12, x10
    // x11 = C-4716, x10 = C-4715
    cmp x9, #2
    csel x10, x11, x10, gt
    str x10, [x0, #DT_Y]
9:  mov w9, #1
    strb w9, [x0, #DT_VYMD]
    ret

// computeHMS(p)
Lcompute_hms:
    ldrb w9, [x0, #DT_VHMS]
    cbz w9, 1f
    ret
1:  stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    bl Lcompute_jd
    mov x0, x19
    ldr x10, [x0, #DT_IJD]
    MOV64 x9, 43200000
    add x10, x10, x9
    MOV64 x9, 86400000
    sdiv x11, x10, x9
    msub x10, x11, x9, x10          // day_ms (C %)
    mov x9, #60000
    sdiv x11, x10, x9
    msub x12, x11, x9, x10          // day_ms % 60000
    scvtf d0, x12
    FCONST d1, 0x408f400000000000
    fdiv d0, d0, d1
    str d0, [x0, #DT_S]
    mov x9, #60
    sdiv x12, x11, x9
    msub x13, x12, x9, x11
    str x13, [x0, #DT_MI]
    str x12, [x0, #DT_H]
    strb wzr, [x0, #DT_RAWS]
    mov w9, #1
    strb w9, [x0, #DT_VHMS]
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

Lcompute_ymd_hms:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    bl Lcompute_ymd
    mov x0, x19
    bl Lcompute_hms
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// clearYMD_HMS_TZ(p) — leaf
Lclear_ymd_hms_tz:
    strb wzr, [x0, #DT_VYMD]
    strb wzr, [x0, #DT_VHMS]
    strb wzr, [x0, #DT_VTZ]
    ret

// toLocaltime(p) — local time is UTC here: Y M D h m from iJD, s = whole
// seconds + (iJD % 1000) * 0.001
Lto_local:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov x19, x0
    bl Lcompute_jd
    ldr x20, [x19, #DT_IJD]
    // a fresh UTC decomposition of iJD truncated to whole seconds
    mov x9, #1000
    sdiv x10, x20, x9
    mul x10, x10, x9
    str x10, [x19, #DT_IJD]
    strb wzr, [x19, #DT_VYMD]
    strb wzr, [x19, #DT_VHMS]
    mov x0, x19
    bl Lcompute_ymd_hms
    ldr d0, [x19, #DT_S]
    fcvtzs x9, d0
    scvtf d0, x9
    mov x10, #1000
    sdiv x11, x20, x10
    msub x11, x11, x10, x20
    scvtf d1, x11
    FCONST d2, 0x3f50624dd2f1a9fc   // 0.001
    fmul d1, d1, d2
    fadd d0, d0, d1
    str d0, [x19, #DT_S]
    str x20, [x19, #DT_IJD]
    mov w9, #1
    strb w9, [x19, #DT_VYMD]
    strb w9, [x19, #DT_VHMS]
    strb wzr, [x19, #DT_VJD]
    strb wzr, [x19, #DT_RAWS]
    strb wzr, [x19, #DT_VTZ]
    strb wzr, [x19, #DT_ERR]
    mov x0, #0
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// autoAdjustDate(p)
Lauto_adjust:
    ldrb w9, [x0, #DT_RAWS]
    cbz w9, 1f
    ldrb w9, [x0, #DT_VJD]
    cbz w9, 2f
1:  strb wzr, [x0, #DT_RAWS]
    ret
2:  ldr d0, [x0, #DT_S]
    MOV64 x9, -210866760000
    scvtf d1, x9
    fcmp d0, d1
    b.lt 9f
    MOV64 x9, 253402300799
    scvtf d1, x9
    fcmp d0, d1
    b.gt 9f
    FCONST d1, 0x408f400000000000
    fmul d0, d0, d1
    FCONST d1, 0x42e7f907ca644000   // 210866760000000.0
    fadd d0, d0, d1
    strb wzr, [x0, #DT_VYMD]
    strb wzr, [x0, #DT_VHMS]
    strb wzr, [x0, #DT_VTZ]
    fmov d1, #0.5
    fadd d0, d0, d1
    fcvtzs x9, d0
    str x9, [x0, #DT_IJD]
    mov w9, #1
    strb w9, [x0, #DT_VJD]
    strb wzr, [x0, #DT_RAWS]
9:  ret

// ---------------------------------------------------------------------------
//  parseModifier(ctx, z, n, p, idx) → 0 ok / 1 error
// ---------------------------------------------------------------------------
.equ PM_R,   0              // double r
.equ PM_TX,  16             // DateTime tx (80)
.equ PM_FRAME, 112

Lparse_mod:
    ENTER
    sub sp, sp, #PM_FRAME
    mov x19, x0                     // ctx
    mov x20, x1                     // z
    mov x21, x2                     // n
    mov x22, x3                     // p
    mov x23, x4                     // idx
    ldrb w9, [x20]
    orr w10, w9, #0x20
    sub w11, w10, #'a'
    cmp w11, #25
    b.hi Lpm_num                    // not a letter
    cmp w10, #'a'
    b.eq Lpm_a
    cmp w10, #'j'
    b.eq Lpm_j
    cmp w10, #'l'
    b.eq Lpm_l
    cmp w10, #'u'
    b.eq Lpm_u
    cmp w10, #'w'
    b.eq Lpm_w
    cmp w10, #'s'
    b.eq Lpm_s
    b Lpm_fail
Lpm_a:
    mov x0, x20
    LA x1, s_auto
    bl Lstricmp
    cbz x0, Lpm_fail
    cmp x23, #1
    b.gt Lpm_fail
    mov x0, x22
    bl Lauto_adjust
    b Lpm_ok
Lpm_j:
    mov x0, x20
    LA x1, s_julianday
    bl Lstricmp
    cbz x0, Lpm_fail
    cmp x23, #1
    b.gt Lpm_fail
    ldrb w9, [x22, #DT_VJD]
    cbz w9, Lpm_fail
    ldrb w9, [x22, #DT_RAWS]
    cbz w9, Lpm_fail
    strb wzr, [x22, #DT_RAWS]
    b Lpm_ok
Lpm_l:
    mov x0, x20
    LA x1, s_localtime
    bl Lstricmp
    cbz x0, Lpm_fail
    mov x0, x22
    bl Lto_local
    b Lpm_ok
Lpm_u:
    mov x0, x20
    LA x1, s_unixepoch
    bl Lstricmp
    cbz x0, 3f
    ldrb w9, [x22, #DT_RAWS]
    cbz w9, 3f
    cmp x23, #1
    b.gt Lpm_fail
    ldr d0, [x22, #DT_S]
    FCONST d1, 0x408f400000000000
    fmul d0, d0, d1
    FCONST d1, 0x42e7f907ca644000
    fadd d0, d0, d1
    fcmp d0, #0.0
    b.lt Lpm_fail
    FCONST d1, 0x42fa6401072fe000   // 464269060800000.0
    fcmp d0, d1
    b.ge Lpm_fail
    mov x0, x22
    bl Lclear_ymd_hms_tz
    fmov d1, #0.5
    fadd d0, d0, d1
    fcvtzs x9, d0
    str x9, [x22, #DT_IJD]
    mov w9, #1
    strb w9, [x22, #DT_VJD]
    strb wzr, [x22, #DT_RAWS]
    b Lpm_ok
3:  mov x0, x20
    LA x1, s_utc
    bl Lstricmp
    cbz x0, Lpm_fail
    ldrb w9, [x22, #DT_TZSET]
    cbnz w9, Lpm_ok
    mov x0, x22
    bl Lcompute_jd
    ldr x24, [x22, #DT_IJD]         // iOrigJD
    mov x25, x24                    // iGuess
    mov x26, #0                     // iErr
    mov x27, #0                     // cnt
4:  sub x25, x25, x26
    add x0, sp, #PM_TX
    bl Ldt_zero2
    add x0, sp, #PM_TX
    str x25, [x0, #DT_IJD]
    mov w9, #1
    strb w9, [x0, #DT_VJD]
    bl Lto_local
    add x0, sp, #PM_TX
    bl Lcompute_jd
    ldr x9, [sp, #(PM_TX + DT_IJD)]
    sub x26, x9, x24
    cbz x26, 5f
    cmp x27, #3
    add x27, x27, #1
    b.lt 4b
5:  mov x0, x22
    bl Ldt_zero2
    str x25, [x22, #DT_IJD]
    mov w9, #1
    strb w9, [x22, #DT_VJD]
    strb w9, [x22, #DT_TZSET]
    b Lpm_ok
Lpm_w:
    mov x0, x20
    LA x1, s_weekday
    mov x2, #8
    bl Lstrnicmp
    cbz x0, Lpm_fail
    add x0, x20, #8
    bl Lstrlen
    mov x1, x0
    add x0, x20, #8
    bl _sqlu_atof
    cmp x1, #0
    b.le Lpm_fail
    fmov d0, x0
    fcmp d0, #0.0
    b.lt Lpm_fail
    fmov d1, #7.0
    fcmp d0, d1
    b.ge Lpm_fail
    fcvtzs x24, d0                  // n
    scvtf d1, x24
    fcmp d0, d1
    b.ne Lpm_fail
    mov x0, x22
    bl Lcompute_ymd_hms
    strb wzr, [x22, #DT_VTZ]
    strb wzr, [x22, #DT_VJD]
    mov x0, x22
    bl Lcompute_jd
    ldr x10, [x22, #DT_IJD]
    MOV64 x9, 129600000
    add x11, x10, x9
    MOV64 x9, 86400000
    sdiv x11, x11, x9
    mov x12, #7
    sdiv x13, x11, x12
    msub x11, x13, x12, x11         // Z
    cmp x11, x24
    b.le 1f
    sub x11, x11, #7
1:  sub x12, x24, x11
    madd x10, x12, x9, x10
    str x10, [x22, #DT_IJD]
    mov x0, x22
    bl Lclear_ymd_hms_tz
    b Lpm_ok
Lpm_s:
    mov x0, x20
    LA x1, s_startof
    mov x2, #9
    bl Lstrnicmp
    cbnz x0, 2f
    mov x0, x20
    LA x1, s_subsec
    bl Lstricmp
    cbnz x0, 1f
    mov x0, x20
    LA x1, s_subsecond
    bl Lstricmp
    cbz x0, Lpm_fail
1:  mov w9, #1
    strb w9, [x22, #DT_SUBSEC]
    b Lpm_ok
2:  ldrb w9, [x22, #DT_VJD]
    ldrb w10, [x22, #DT_VYMD]
    orr w9, w9, w10
    ldrb w10, [x22, #DT_VHMS]
    orr w9, w9, w10
    cbz w9, Lpm_fail
    add x20, x20, #9
    mov x0, x22
    bl Lcompute_ymd
    mov w9, #1
    strb w9, [x22, #DT_VHMS]
    str xzr, [x22, #DT_H]
    str xzr, [x22, #DT_MI]
    str xzr, [x22, #DT_S]
    strb wzr, [x22, #DT_RAWS]
    strb wzr, [x22, #DT_VTZ]
    strb wzr, [x22, #DT_VJD]
    mov x0, x20
    LA x1, s_month
    bl Lstricmp
    cbz x0, 3f
    mov x9, #1
    str x9, [x22, #DT_D]
    b Lpm_ok
3:  mov x0, x20
    LA x1, s_year
    bl Lstricmp
    cbz x0, 4f
    mov x9, #1
    str x9, [x22, #DT_M]
    str x9, [x22, #DT_D]
    b Lpm_ok
4:  mov x0, x20
    LA x1, s_day
    bl Lstricmp
    cbz x0, Lpm_fail
    b Lpm_ok

// --- "+NNN units", "+HH:MM[:SS.FFF]", "+YYYY-MM-DD[ HH:MM]" -------------------
Lpm_num:
    cmp w9, #'+'
    b.eq 1f
    cmp w9, #'-'
    b.eq 1f
    sub w10, w9, #'0'
    cmp w10, #9
    b.hi Lpm_fail
1:  mov x26, x20                    // z2
    mov w27, w9                     // z0
    mov x21, #1                     // n
2:  ldrb w9, [x20, x21]
    cbz w9, 5f
    cmp w9, #':'
    b.eq 5f
    mov w0, w9
    bl Lisspace
    cbnz x0, 5f
    ldrb w9, [x20, x21]
    cmp w9, #'-'
    b.ne 4f
    cmp x21, #5
    b.ne 3f
    add x0, x20, #1
    mov x1, #4
    mov x2, #0
    mov x3, #14712
    mov x4, #0
    bl Lgetdig
    cbnz x1, 5f
    b 4f
3:  cmp x21, #6
    b.ne 4f
    add x0, x20, #1
    mov x1, #5
    mov x2, #0
    mov x3, #14712
    mov x4, #0
    bl Lgetdig
    cbnz x1, 5f
4:  add x21, x21, #1
    b 2b
5:  mov x0, x20
    mov x1, x21
    bl _sqlu_atof
    cmp x1, #0
    b.le Lpm_fail
    str x0, [sp, #PM_R]
    ldrb w9, [x20, x21]
    cmp w9, #'-'
    b.ne Lpm_colon
    // (+|-)YYYY-MM-DD
    cmp w27, #'+'
    b.eq 6f
    cmp w27, #'-'
    b.ne Lpm_fail
6:  add x28, x20, #1                // digits
    mov x9, #4
    cmp x21, #5
    b.eq 7f
    mov x9, #5
7:  str x9, [sp, #8]
    mov x0, x28
    mov x1, x9
    mov x2, #0
    mov x3, #14712
    mov x4, #'-'
    bl Lgetdig
    cbz x1, Lpm_fail
    mov x24, x0                     // Y
    ldr x9, [sp, #8]
    add x28, x28, x9
    add x28, x28, #1
    mov x0, x28
    mov x1, #2
    mov x2, #0
    mov x3, #12
    mov x4, #'-'
    bl Lgetdig
    cbz x1, Lpm_fail
    mov x25, x0                     // M
    add x0, x28, #3
    mov x1, #2
    mov x2, #0
    mov x3, #31
    mov x4, #0
    bl Lgetdig
    cbz x1, Lpm_fail
    mov x23, x0                     // D (idx no longer needed)
    cmp x21, #6
    b.ne 8f
    add x20, x20, #1                // z++
8:  cmp x25, #12
    b.ge Lpm_fail
    cmp x23, #31
    b.ge Lpm_fail
    mov x0, x22
    bl Lcompute_ymd_hms
    strb wzr, [x22, #DT_VJD]
    ldr x9, [x22, #DT_Y]
    ldr x10, [x22, #DT_M]
    cmp w27, #'-'
    b.ne 9f
    sub x9, x9, x24
    sub x10, x10, x25
    neg x23, x23
    b 10f
9:  add x9, x9, x24
    add x10, x10, x25
10: bl Lnorm_month               // (x9 Y, x10 M) normalised
    str x9, [x22, #DT_Y]
    str x10, [x22, #DT_M]
    mov x0, x22
    bl Lcompute_jd
    strb wzr, [x22, #DT_VHMS]
    strb wzr, [x22, #DT_VYMD]
    ldr x9, [x22, #DT_IJD]
    MOV64 x10, 86400000
    madd x9, x23, x10, x9
    str x9, [x22, #DT_IJD]
    ldrb w9, [x20, #11]
    cbz w9, Lpm_ok
    ldrb w0, [x20, #11]
    bl Lisspace
    cbz x0, Lpm_fail
    add x0, x20, #12
    mov x1, #2
    mov x2, #0
    mov x3, #24
    mov x4, #':'
    bl Lgetdig
    cbz x1, Lpm_fail
    add x0, x20, #15
    mov x1, #2
    mov x2, #0
    mov x3, #59
    mov x4, #0
    bl Lgetdig
    cbz x1, Lpm_fail
    add x26, x20, #12
    mov x21, #2
Lpm_colon:
    ldrb w9, [x26, x21]
    cmp w9, #':'
    b.ne Lpm_units
    ldrb w0, [x26]
    bl Lisdigit
    cbnz x0, 1f
    add x26, x26, #1
1:  add x0, sp, #PM_TX
    bl Ldt_zero2
    mov x0, x26
    add x1, sp, #PM_TX
    bl Lparse_hms
    cbnz x0, Lpm_fail
    add x0, sp, #PM_TX
    bl Lcompute_jd
    ldr x9, [sp, #(PM_TX + DT_IJD)]
    MOV64 x10, 43200000
    sub x9, x9, x10
    MOV64 x10, 86400000
    sdiv x11, x9, x10
    msub x9, x11, x10, x9
    cmp w27, #'-'
    b.ne 2f
    neg x9, x9
2:  mov x24, x9
    mov x0, x22
    bl Lcompute_jd
    mov x0, x22
    bl Lclear_ymd_hms_tz
    ldr x9, [x22, #DT_IJD]
    add x9, x9, x24
    str x9, [x22, #DT_IJD]
    b Lpm_ok
Lpm_units:
    add x20, x20, x21
1:  ldrb w0, [x20]
    bl Lisspace
    cbz x0, 2f
    add x20, x20, #1
    b 1b
2:  mov x0, x20
    bl Lstrlen
    mov x21, x0
    cmp x21, #10
    b.gt Lpm_fail
    cmp x21, #3
    b.lt Lpm_fail
    sub x9, x21, #1
    ldrb w9, [x20, x9]
    orr w9, w9, #0x20
    cmp w9, #'s'
    b.ne 3f
    sub x21, x21, #1
3:  mov x0, x22
    bl Lcompute_jd
    ldr x9, [sp, #PM_R]             // keep the original r: it picks the rounder
    str x9, [sp, #8]
    LA x24, l_xform
    mov x25, #0                     // i
4:  ldr x9, [x24]
    cbz x9, Lpm_units_fail
    cmp x9, x21
    b.ne 6f
    add x1, x24, #8
    mov x0, x20
    mov x2, x21
    bl Lstrnicmp
    cbz x0, 6f
    ldr d0, [sp, #PM_R]
    ldr d1, [x24, #16]
    fneg d2, d1
    fcmp d0, d2
    b.le 6f
    fcmp d0, d1
    b.ge 6f
    cmp x25, #4
    b.ne 5f
    // months
    mov x0, x22
    bl Lcompute_ymd_hms
    ldr d0, [sp, #PM_R]
    fcvtzs x11, d0
    ldr x9, [x22, #DT_Y]
    ldr x10, [x22, #DT_M]
    add x10, x10, x11
    bl Lnorm_month
    str x9, [x22, #DT_Y]
    str x10, [x22, #DT_M]
    strb wzr, [x22, #DT_VJD]
    b 51f
5:  cmp x25, #5
    b.ne 52f
    mov x0, x22
    bl Lcompute_ymd_hms
    ldr d0, [sp, #PM_R]
    fcvtzs x11, d0
    ldr x9, [x22, #DT_Y]
    add x9, x9, x11
    str x9, [x22, #DT_Y]
    strb wzr, [x22, #DT_VJD]
51: ldr d0, [sp, #PM_R]             // r -= (int)r
    fcvtzs x11, d0
    scvtf d1, x11
    fsub d0, d0, d1
    str d0, [sp, #PM_R]
52: mov x0, x22
    bl Lcompute_jd
    ldr d0, [sp, #PM_R]
    FCONST d1, 0x408f400000000000
    fmul d0, d0, d1
    ldr d1, [x24, #24]
    fmul d0, d0, d1
    ldr d1, [sp, #8]                // the original r decides the rounder
    fmov d2, #0.5
    fcmp d1, #0.0
    b.pl 53f
    fneg d2, d2
53: fadd d0, d0, d2
    fcvtzs x9, d0
    ldr x10, [x22, #DT_IJD]
    add x10, x10, x9
    str x10, [x22, #DT_IJD]
    mov x0, x22
    bl Lclear_ymd_hms_tz
    b Lpm_ok
6:  add x24, x24, #32
    add x25, x25, #1
    b 4b
Lpm_units_fail:
    mov x0, x22
    bl Lclear_ymd_hms_tz
Lpm_fail:
    mov x0, #1
    add sp, sp, #PM_FRAME
    LEAVE
Lpm_ok:
    mov x0, #0
    add sp, sp, #PM_FRAME
    LEAVE

// (Y, M) Lnorm_month — leaf on x9 = Y, x10 = M: x = M>0 ? (M-1)/12 : (M-12)/12
Lnorm_month:
    mov x12, #12
    cmp x10, #0
    b.le 1f
    sub x11, x10, #1
    b 2f
1:  sub x11, x10, #12
2:  sdiv x11, x11, x12
    add x9, x9, x11
    msub x10, x11, x12, x10
    ret

// Ldt_zero2(p) — leaf; memset(p, 0, DT_SIZE)
Ldt_zero2:
    mov x9, #0
1:  str xzr, [x0, x9]
    add x9, x9, #8
    cmp x9, #DT_SIZE
    b.lt 1b
    ret

// ---------------------------------------------------------------------------
//  isDate(ctx, argc, argv, p) → 0 ok / 1 error
// ---------------------------------------------------------------------------
Lis_date:
    ENTER
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x0, x22
    bl Ldt_zero2
    cbnz x20, 1f
    mov x0, x19
    mov x1, x22
    bl Lset_now
    LEAVE
1:  ldr x9, [x21]
    cmp x9, #V_INT
    b.eq 2f
    cmp x9, #V_FLOAT
    b.ne 3f
2:  ldr x2, [x21, #16]
    ldp x0, x1, [x21]
    bl _sql_real
    fmov d0, x0
    mov x0, x22
    bl Lset_raw
    b 4f
3:  mov x0, x21
    bl Ltext_z
    cbz x0, 8f
    mov x1, x0
    mov x0, x19
    mov x2, x22
    bl Lparse_dt
    cbnz x0, 8f
4:  mov x23, #1
5:  cmp x23, x20
    b.ge 6f
    mov x9, #24
    madd x0, x23, x9, x21
    bl Ltext_z
    cbz x0, 8f
    mov x24, x0
    bl Lstrlen
    mov x2, x0
    mov x1, x24
    mov x0, x19
    mov x3, x22
    mov x4, x23
    bl Lparse_mod
    cbnz x0, 8f
    add x23, x23, #1
    b 5b
6:  mov x0, x22
    bl Lcompute_jd
    ldrb w9, [x22, #DT_ERR]
    cbnz w9, 8f
    ldr x0, [x22, #DT_IJD]
    bl Lvalid_jd
    cbz x0, 8f
    cmp x20, #1
    b.ne 7f
    ldrb w9, [x22, #DT_VYMD]
    cbz w9, 7f
    ldr x9, [x22, #DT_D]
    cmp x9, #28
    b.le 7f
    strb wzr, [x22, #DT_VYMD]
7:  mov x0, #0
    LEAVE
8:  mov x0, #1
    LEAVE

// ---------------------------------------------------------------------------
//  output helpers: write into the buffer at x0, return the new end
// ---------------------------------------------------------------------------

// end Lput_num(dst, value, width, zeropad) — leaf; %0<width>d / %<width>d
Lput_num:
    sub sp, sp, #32
    mov x9, x1
    mov x15, #0                     // negative
    tbz x9, #63, 1f
    neg x9, x9
    mov x15, #1
1:  add x10, sp, #32                // digits backward
    mov x11, #10
2:  udiv x12, x9, x11
    msub x13, x12, x11, x9
    add w13, w13, #'0'
    strb w13, [x10, #-1]!
    mov x9, x12
    cbnz x9, 2b
    add x12, sp, #32
    sub x12, x12, x10               // digit count
    cbz x3, 5f
    // zero pad: '-' then digits padded to width - neg
    cbz x15, 3f
    mov w13, #'-'
    strb w13, [x0], #1
3:  sub x14, x2, x15
4:  cmp x12, x14
    b.ge 7f
    mov w13, #'0'
    strb w13, [x0], #1
    sub x14, x14, #1
    b 4b
5:  add x14, x12, x15               // space pad to width
6:  cmp x14, x2
    b.ge 61f
    mov w13, #' '
    strb w13, [x0], #1
    add x14, x14, #1
    b 6b
61: cbz x15, 7f
    mov w13, #'-'
    strb w13, [x0], #1
7:  add x12, sp, #32
8:  cmp x10, x12
    b.hs 9f
    ldrb w13, [x10], #1
    strb w13, [x0], #1
    b 8b
9:  add sp, sp, #32
    ret

// end Lput_2(dst, value) — leaf; '0'+(v/10)%10, '0'+v%10 (datetimeFunc's digits)
Lput_2:
    mov x9, #10
    udiv x10, x1, x9
    msub x11, x10, x9, x1
    udiv x12, x10, x9
    msub x10, x12, x9, x10
    add w10, w10, #'0'
    add w11, w11, #'0'
    strb w10, [x0], #1
    strb w11, [x0], #1
    ret

// end Lput_02d(dst, value) — "%02d"
Lput_02d:
    mov x2, #2
    mov x3, #1
    b Lput_num

// end Lput_flt(dst, bits, prec, flags_conv, width) — one SQLite printf float
Lput_flt:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x0
    mov x0, x1
    mov x1, x2
    mov x2, x3
    mov x3, x4
    bl _sqlu_flt_fmt
    mov x2, x1
    mov x1, x0
    mov x0, x19
    bl _mem_copy
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// end Lput_seconds(dst, p) — the "SS" or (subsec) "SS.SSS" of datetime()/time()
Lput_seconds:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    ldr d0, [x1, #DT_S]
    ldrb w9, [x1, #DT_SUBSEC]
    cbz w9, 1f
    FCONST d1, 0x408f400000000000
    fmul d0, d0, d1
    fmov d1, #0.5
    fadd d0, d0, d1
    fcvtzs x9, d0                   // s in ms
    mov x10, #1000
    sdiv x11, x9, x10
    msub x12, x11, x10, x9
    str x12, [sp, #-16]!
    mov x1, x11
    bl Lput_2                       // (s/10000)%10, (s/1000)%10
    mov w9, #'.'
    strb w9, [x0], #1
    ldr x1, [sp], #16
    mov x2, #3
    mov x3, #1
    bl Lput_num
    ldp x29, x30, [sp], #16
    ret
1:  fcvtzs x1, d0
    mov x9, #100
    udiv x10, x1, x9
    msub x1, x10, x9, x1
    bl Lput_2
    ldp x29, x30, [sp], #16
    ret

// end Lput_date(dst, p) — "YYYY-MM-DD" ("-YYYY-MM-DD" before year 0)
Lput_date:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x1
    ldr x1, [x19, #DT_Y]
    tbz x1, #63, 1f
    mov w9, #'-'
    strb w9, [x0], #1
    neg x1, x1
1:  mov x9, #10000
    udiv x10, x1, x9
    msub x1, x10, x9, x1
    mov x2, #4
    mov x3, #1
    bl Lput_num
    mov w9, #'-'
    strb w9, [x0], #1
    ldr x1, [x19, #DT_M]
    bl Lput_2
    mov w9, #'-'
    strb w9, [x0], #1
    ldr x1, [x19, #DT_D]
    bl Lput_2
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// end Lput_time(dst, p) — "HH:MM:SS[.SSS]"
Lput_time:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    str x19, [sp, #16]
    mov x19, x1
    ldr x1, [x19, #DT_H]
    bl Lput_2
    mov w9, #':'
    strb w9, [x0], #1
    ldr x1, [x19, #DT_MI]
    bl Lput_2
    mov w9, #':'
    strb w9, [x0], #1
    mov x1, x19
    bl Lput_seconds
    ldr x19, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// ---------------------------------------------------------------------------
//  the SQL functions
// ---------------------------------------------------------------------------
.equ FD_DT,    0
.equ FD_DT2,   80
.equ FD_FRAME, 160

// julianday(...)
FN _sqlf_julianday
    ENTER
    sub sp, sp, #FD_FRAME
    mov x3, sp
    mov x9, x0
    mov x0, x2
    mov x2, x9
    bl Lis_date
    cbnz x0, Lfd_null
    mov x0, sp
    bl Lcompute_jd
    ldr x9, [sp, #DT_IJD]
    scvtf d0, x9
    FCONST d1, 0x4194997000000000
    fdiv d0, d0, d1
    fmov x1, d0
    mov x0, #V_FLOAT
    b Lfd_ret
Lfd_null:
    mov x0, #V_NULL
Lfd_ret:
    add sp, sp, #FD_FRAME
    LEAVE

// unixepoch(...)
FN _sqlf_unixepoch
    ENTER
    sub sp, sp, #FD_FRAME
    mov x3, sp
    mov x9, x0
    mov x0, x2
    mov x2, x9
    bl Lis_date
    cbnz x0, Lfd_null
    mov x0, sp
    bl Lcompute_jd
    ldr x9, [sp, #DT_IJD]
    MOV64 x10, JD_EPOCH_MS
    ldrb w11, [sp, #DT_SUBSEC]
    cbz w11, 1f
    sub x9, x9, x10
    scvtf d0, x9
    FCONST d1, 0x408f400000000000
    fdiv d0, d0, d1
    fmov x1, d0
    mov x0, #V_FLOAT
    b Lfd_ret
1:  mov x11, #1000
    sdiv x9, x9, x11
    sdiv x10, x10, x11
    sub x1, x9, x10
    mov x0, #V_INT
    b Lfd_ret

// datetime(...), time(...), date(...)
FN _sqlf_datetime
    mov x4, #3
    b Lfd_fmt
FN _sqlf_time
    mov x4, #2
    b Lfd_fmt
FN _sqlf_date
    mov x4, #1
Lfd_fmt:
    ENTER
    sub sp, sp, #FD_FRAME
    mov x19, x4
    mov x3, sp
    mov x9, x0
    mov x0, x2
    mov x2, x9
    bl Lis_date
    cbnz x0, Lfd_null
    mov x0, sp
    bl Lcompute_ymd_hms
    mov x0, #40
    bl _arena_alloc
    cbz x0, Lfd_null
    mov x20, x0
    tbz x19, #0, 1f
    mov x1, sp
    bl Lput_date
    cmp x19, #3
    b.ne 2f
    mov w9, #' '
    strb w9, [x0], #1
1:  mov x1, sp
    bl Lput_time
2:  mov x1, x20
    sub x2, x0, x20
    mov x0, #V_STR
    b Lfd_ret

// current_date() / current_time() / current_timestamp()
FN _sqlf_current_date
    mov x1, #0
    b _sqlf_date
FN _sqlf_current_time
    mov x1, #0
    b _sqlf_time
FN _sqlf_current_timestamp
    mov x1, #0
    b _sqlf_datetime

// ---------------------------------------------------------------------------
//  strftime(FORMAT, ...) — strftimeFunc
// ---------------------------------------------------------------------------
FN _sqlf_strftime
    ENTER
    sub sp, sp, #FD_FRAME
    mov x19, x0
    mov x20, x1
    mov x21, x2
    cbz x20, Lfd_null
    bl Ltext_z
    cbz x0, Lfd_null
    mov x22, x0                     // zFmt
    mov x0, x21
    sub x1, x20, #1
    add x2, x19, #24
    mov x3, sp
    bl Lis_date
    cbnz x0, Lfd_null
    mov x0, sp
    bl Lcompute_jd
    mov x0, sp
    bl Lcompute_ymd_hms
    mov x0, x22
    bl Lstrlen
    mov x9, #40
    mul x0, x0, x9
    add x0, x0, #16
    bl _arena_alloc
    cbz x0, Lfd_null
    mov x23, x0                     // out start
    mov x24, x0                     // out
1:  ldrb w9, [x22], #1
    cbz w9, 90f
    cmp w9, #'%'
    b.eq 2f
    strb w9, [x24], #1
    b 1b
2:  ldrb w25, [x22], #1
    mov x0, x24
    cmp w25, #'d'
    b.ne 3f
    ldr x1, [sp, #DT_D]
    bl Lput_02d
    b 80f
3:  cmp w25, #'e'
    b.ne 4f
    ldr x1, [sp, #DT_D]
    mov x2, #2
    mov x3, #0
    bl Lput_num
    b 80f
4:  cmp w25, #'f'
    b.ne 5f
    ldr d0, [sp, #DT_S]
    FCONST d1, 0x404dffdf3b645a1d   // 59.999
    fcmp d0, d1
    b.le 41f
    fmov d0, d1
41: fmov x1, d0
    mov x2, #3
    MOV64 x3, (FF_ZERO | ('f' << 24))
    mov x4, #6
    bl Lput_flt
    b 80f
5:  cmp w25, #'F'
    b.ne 6f
    ldr x1, [sp, #DT_Y]
    mov x2, #4
    mov x3, #1
    bl Lput_num
    mov w9, #'-'
    strb w9, [x0], #1
    ldr x1, [sp, #DT_M]
    bl Lput_02d
    mov w9, #'-'
    strb w9, [x0], #1
    ldr x1, [sp, #DT_D]
    bl Lput_02d
    b 80f
6:  cmp w25, #'H'
    b.ne 7f
    ldr x1, [sp, #DT_H]
    bl Lput_02d
    b 80f
7:  cmp w25, #'k'
    b.ne 8f
    ldr x1, [sp, #DT_H]
    mov x2, #2
    mov x3, #0
    bl Lput_num
    b 80f
8:  cmp w25, #'I'
    b.eq 81f
    cmp w25, #'l'
    b.ne 9f
81: ldr x1, [sp, #DT_H]
    cmp x1, #12
    b.le 82f
    sub x1, x1, #12
82: cbnz x1, 83f
    mov x1, #12
83: mov x2, #2
    cmp w25, #'I'
    cset x3, eq
    bl Lput_num
    b 80f
9:  cmp w25, #'W'
    b.eq 91f
    cmp w25, #'j'
    b.ne 10f
91: // nDay: days since Jan 1 (y = x with M = D = 1)
    add x0, sp, #FD_DT2
    mov x9, #0
92: ldr x10, [sp, x9]
    str x10, [x0, x9]
    add x9, x9, #8
    cmp x9, #DT_SIZE
    b.lt 92b
    strb wzr, [x0, #DT_VJD]
    mov x9, #1
    str x9, [x0, #DT_M]
    str x9, [x0, #DT_D]
    bl Lcompute_jd
    ldr x9, [sp, #DT_IJD]
    ldr x10, [sp, #(FD_DT2 + DT_IJD)]
    sub x9, x9, x10
    MOV64 x11, 43200000
    add x9, x9, x11
    MOV64 x12, 86400000
    sdiv x9, x9, x12                // nDay
    mov x0, x24
    cmp w25, #'W'
    b.ne 93f
    ldr x10, [sp, #DT_IJD]
    add x10, x10, x11
    sdiv x10, x10, x12
    mov x13, #7
    sdiv x14, x10, x13
    msub x10, x14, x13, x10         // wd
    add x1, x9, #7
    sub x1, x1, x10
    sdiv x1, x1, x13
    bl Lput_02d
    b 80f
93: add x1, x9, #1
    mov x2, #3
    mov x3, #1
    bl Lput_num
    b 80f
10: cmp w25, #'J'
    b.ne 11f
    ldr x9, [sp, #DT_IJD]
    scvtf d0, x9
    FCONST d1, 0x4194997000000000
    fdiv d0, d0, d1
    fmov x1, d0
    mov x2, #16
    MOV64 x3, ('g' << 24)
    mov x4, #0
    bl Lput_flt
    b 80f
11: cmp w25, #'m'
    b.ne 12f
    ldr x1, [sp, #DT_M]
    bl Lput_02d
    b 80f
12: cmp w25, #'M'
    b.ne 13f
    ldr x1, [sp, #DT_MI]
    bl Lput_02d
    b 80f
13: cmp w25, #'p'
    b.eq 131f
    cmp w25, #'P'
    b.ne 14f
131:LA x9, s_AM
    ldr x10, [sp, #DT_H]
    cmp x10, #12
    b.lt 132f
    add x9, x9, #2
132:cmp w25, #'P'
    b.ne 133f
    add x9, x9, #4
133:ldrh w10, [x9]
    strh w10, [x0], #2
    b 80f
14: cmp w25, #'R'
    b.ne 15f
    ldr x1, [sp, #DT_H]
    bl Lput_02d
    mov w9, #':'
    strb w9, [x0], #1
    ldr x1, [sp, #DT_MI]
    bl Lput_02d
    b 80f
15: cmp w25, #'s'
    b.ne 16f
    ldr x9, [sp, #DT_IJD]
    MOV64 x10, JD_EPOCH_MS
    ldrb w11, [sp, #DT_SUBSEC]
    cbz w11, 151f
    sub x9, x9, x10
    scvtf d0, x9
    FCONST d1, 0x408f400000000000
    fdiv d0, d0, d1
    fmov x1, d0
    mov x2, #3
    MOV64 x3, ('f' << 24)
    mov x4, #0
    bl Lput_flt
    b 80f
151:mov x11, #1000
    sdiv x9, x9, x11
    sdiv x10, x10, x11
    sub x1, x9, x10
    mov x2, #0
    mov x3, #0
    bl Lput_num
    b 80f
16: cmp w25, #'S'
    b.ne 17f
    ldr d0, [sp, #DT_S]
    fcvtzs x1, d0
    bl Lput_02d
    b 80f
17: cmp w25, #'T'
    b.ne 18f
    ldr x1, [sp, #DT_H]
    bl Lput_02d
    mov w9, #':'
    strb w9, [x0], #1
    ldr x1, [sp, #DT_MI]
    bl Lput_02d
    mov w9, #':'
    strb w9, [x0], #1
    ldr d0, [sp, #DT_S]
    fcvtzs x1, d0
    bl Lput_02d
    b 80f
18: cmp w25, #'u'
    b.eq 181f
    cmp w25, #'w'
    b.ne 19f
181:ldr x9, [sp, #DT_IJD]
    MOV64 x10, 129600000
    add x9, x9, x10
    MOV64 x10, 86400000
    sdiv x9, x9, x10
    mov x10, #7
    sdiv x11, x9, x10
    msub x9, x11, x10, x9
    cmp w25, #'u'
    b.ne 182f
    cbnz x9, 182f
    mov x9, #7
182:add w9, w9, #'0'
    strb w9, [x0], #1
    b 80f
19: cmp w25, #'Y'
    b.ne 20f
    ldr x1, [sp, #DT_Y]
    mov x2, #4
    mov x3, #1
    bl Lput_num
    b 80f
20: cmp w25, #'%'
    b.ne Lfd_null                   // unknown conversion (or a trailing %): NULL
    mov w9, #'%'
    strb w9, [x0], #1
80: mov x24, x0
    b 1b
90: mov x0, #V_STR
    mov x1, x23
    sub x2, x24, x23
    b Lfd_ret

// ---------------------------------------------------------------------------
//  timediff(A, B) — timediffFunc
// ---------------------------------------------------------------------------
FN _sqlf_timediff
    ENTER
    sub sp, sp, #FD_FRAME
    mov x19, x0
    mov x20, x2
    mov x0, x20
    mov x1, #1
    mov x2, x19
    mov x3, sp
    bl Lis_date
    cbnz x0, Lfd_null
    mov x0, x20
    mov x1, #1
    add x2, x19, #24
    add x3, sp, #FD_DT2
    bl Lis_date
    cbnz x0, Lfd_null
    mov x0, sp
    bl Lcompute_ymd_hms
    add x0, sp, #FD_DT2
    bl Lcompute_ymd_hms
    add x28, sp, #FD_DT2            // d2
    ldr x9, [sp, #DT_IJD]
    ldr x10, [x28, #DT_IJD]
    cmp x9, x10
    b.lt 50f
    mov x21, #'+'
    ldr x9, [sp, #DT_Y]
    ldr x10, [x28, #DT_Y]
    sub x22, x9, x10                // Y
    cbz x22, 1f
    str x9, [x28, #DT_Y]
    strb wzr, [x28, #DT_VJD]
    mov x0, x28
    bl Lcompute_jd
1:  ldr x9, [sp, #DT_M]
    ldr x10, [x28, #DT_M]
    sub x23, x9, x10                // M
    tbz x23, #63, 2f
    sub x22, x22, #1
    add x23, x23, #12
2:  cbz x23, 3f
    str x9, [x28, #DT_M]
    strb wzr, [x28, #DT_VJD]
    mov x0, x28
    bl Lcompute_jd
3:  ldr x9, [sp, #DT_IJD]
    ldr x10, [x28, #DT_IJD]
    cmp x9, x10
    b.ge 4f
    subs x23, x23, #1
    b.pl 31f
    mov x23, #11
    sub x22, x22, #1
31: ldr x9, [x28, #DT_M]
    subs x9, x9, #1
    b.gt 32f
    mov x9, #12
    ldr x10, [x28, #DT_Y]
    sub x10, x10, #1
    str x10, [x28, #DT_Y]
32: str x9, [x28, #DT_M]
    strb wzr, [x28, #DT_VJD]
    mov x0, x28
    bl Lcompute_jd
    b 3b
4:  ldr x9, [sp, #DT_IJD]
    ldr x10, [x28, #DT_IJD]
    sub x9, x9, x10
    b 60f
50: mov x21, #'-'
    ldr x9, [x28, #DT_Y]
    ldr x10, [sp, #DT_Y]
    sub x22, x9, x10
    cbz x22, 51f
    str x10, [x28, #DT_Y]
    strb wzr, [x28, #DT_VJD]
    mov x0, x28
    bl Lcompute_jd
51: ldr x9, [x28, #DT_M]
    ldr x10, [sp, #DT_M]
    sub x23, x9, x10
    tbz x23, #63, 52f
    sub x22, x22, #1
    add x23, x23, #12
52: cbz x23, 53f
    str x10, [x28, #DT_M]
    strb wzr, [x28, #DT_VJD]
    mov x0, x28
    bl Lcompute_jd
53: ldr x9, [sp, #DT_IJD]
    ldr x10, [x28, #DT_IJD]
    cmp x9, x10
    b.le 54f
    subs x23, x23, #1
    b.pl 531f
    mov x23, #11
    sub x22, x22, #1
531:ldr x9, [x28, #DT_M]
    add x9, x9, #1
    cmp x9, #12
    b.le 532f
    mov x9, #1
    ldr x10, [x28, #DT_Y]
    add x10, x10, #1
    str x10, [x28, #DT_Y]
532:str x9, [x28, #DT_M]
    strb wzr, [x28, #DT_VJD]
    mov x0, x28
    bl Lcompute_jd
    b 53b
54: ldr x9, [x28, #DT_IJD]
    ldr x10, [sp, #DT_IJD]
    sub x9, x9, x10
60: MOV64 x10, 148699540800000
    add x9, x9, x10
    str x9, [sp, #DT_IJD]
    strb wzr, [sp, #DT_VYMD]
    strb wzr, [sp, #DT_VHMS]
    strb wzr, [sp, #DT_VTZ]
    mov x0, sp
    bl Lcompute_ymd_hms
    mov x0, #48
    bl _arena_alloc
    cbz x0, Lfd_null
    mov x24, x0
    strb w21, [x0], #1
    mov x1, x22
    mov x2, #4
    mov x3, #1
    bl Lput_num
    mov w9, #'-'
    strb w9, [x0], #1
    mov x1, x23
    bl Lput_02d
    mov w9, #'-'
    strb w9, [x0], #1
    ldr x1, [sp, #DT_D]
    sub x1, x1, #1
    bl Lput_02d
    mov w9, #' '
    strb w9, [x0], #1
    ldr x1, [sp, #DT_H]
    bl Lput_02d
    mov w9, #':'
    strb w9, [x0], #1
    ldr x1, [sp, #DT_MI]
    bl Lput_02d
    mov w9, #':'
    strb w9, [x0], #1
    ldr x1, [sp, #DT_S]
    mov x2, #3
    MOV64 x3, (FF_ZERO | ('f' << 24))
    mov x4, #6
    bl Lput_flt
    mov x1, x24
    sub x2, x0, x24
    mov x0, #V_STR
    b Lfd_ret
