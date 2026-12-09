# ============================================================================
#  sqlthread.inc (x86-64) — access to the SQL engine's per-thread block
#  (phase T; layout SQT_* in sql.inc, contract ENGINE.md "SQL engine —
#  threads"). The block must exist: every engine entry point calls
#  _sqlt_get first (Database/Sqlite/Os.<arch>.s). Macros only.
#
#  The thread context is fs-based on x86-64 (thread.inc: fs:[0] = TC_SELF),
#  so the block is one load away: fs:[TC_SQL].
#
#    SQLT reg            reg = this thread's SQL block
#    LDQ  reg, FIELD     reg = block->FIELD
#    STQ  src, FIELD, tmp block->FIELD = src (clobbers tmp; tmp != src)
#    LAQ  reg, FIELD     reg = &block->FIELD
#  All clobber only the named registers (never the flags). 64-bit registers.
# ============================================================================

.macro SQLT reg
    mov \reg, qword ptr fs:[TC_SQL]
.endm

.macro LDQ reg, field
    mov \reg, qword ptr fs:[TC_SQL]
    mov \reg, qword ptr [\reg + \field]
.endm

.macro STQ reg, field, tmp
    mov \tmp, qword ptr fs:[TC_SQL]
    mov qword ptr [\tmp + \field], \reg
.endm

.macro LAQ reg, field
    mov \reg, qword ptr fs:[TC_SQL]
    lea \reg, [\reg + \field]
.endm
