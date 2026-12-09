// ============================================================================
//  sqlthread.inc (AArch64) — access to the SQL engine's per-thread block
//  (phase T; layout SQT_* in sql.inc, contract ENGINE.md "SQL engine —
//  threads"). The block must exist: every engine entry point calls
//  _sqlt_get first (Database/Sqlite/Os.<arch>.s). Macros only.
//
//    SQLT xN            xN = this thread's SQL block
//    LDQ  xN, FIELD     xN = block->FIELD
//    STQ  xM, FIELD, xT block->FIELD = xM (clobbers xT; xT != xM)
//    LAQ  xN, FIELD     xN = &block->FIELD
//  All clobber only the named registers (never the flags).
// ============================================================================

.macro SQLT reg
    TCTX \reg
    ldr \reg, [\reg, #TC_SQL]
.endm

.macro LDQ reg, field
    SQLT \reg
    ldr \reg, [\reg, #\field]
.endm

.macro STQ reg, field, tmp
    SQLT \tmp
    str \reg, [\tmp, #\field]
.endm

.macro LAQ reg, field
    SQLT \reg
    add \reg, \reg, #\field
.endm
