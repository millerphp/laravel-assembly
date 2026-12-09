// ============================================================================
//  thread.inc — the per-thread context (phase T). Contract: ENGINE.md,
//  "Threads". Included by laravel.inc after arch.inc. Pure data + macros:
//  no instructions outside macros, line-start // comments only.
//
//  Every thread (the main thread included, from its first instruction) owns
//  one context block. TCTX xN loads its address:
//    Linux  — TPIDR_EL0 holds it (clone(CLONE_SETTLS) for workers, _start
//             sets it for the main thread).
//    Darwin — TPIDR_EL0 belongs to libSystem, so the context lives at the
//             base of the thread's stack region, which is aligned to
//             TSTACK_REGION: ctx = sp & ~(TSTACK_REGION-1). Workers are
//             created by pthread_create on such a region; the main thread
//             switches to one in _main before anything else runs.
//    Linux x86-64 — the fs base is the context (arch_prctl(ARCH_SET_FS) in
//             _start, clone(CLONE_SETTLS) for workers): TCTX = fs:[0].
//  Both clobber only xN. Never use TCTX while sp points outside the
//  thread's own stack (no sigaltstack anywhere; signal handlers run on it).
//
//  Region layout (both OSes):  [ctx: TC_PAGES][guard page][stack ... top)
// ============================================================================

.equ TC_SELF,      0            /* the context's own address */
.equ TC_SQL,       8            /* owned by the SQL engine (T2): 0 at thread start, allocated lazily, freed by _tc_exit_hook */
.equ TC_ID,        16           /* small thread id: main 0, workers 1, 2, ... */
// --- the thread runtime's own fields (Foundation/Threads, Support/Memory) --
.equ TC_TID,       24           /* u32 kernel tid (Linux: CLONE_CHILD_CLEARTID word, 0 once exited) */
.equ TC_STATE,     28           /* u32: TS_* */
.equ TC_REGION,    32           /* base of the mmap'd region (= the context on Darwin/Linux workers) */
.equ TC_RSIZE,     40           /* bytes mapped */
.equ TC_PTHREAD,   48           /* Darwin: pthread_t */
.equ TC_NEXT,      56           /* the pool's list of live workers */
.equ TC_IDLE_US,   64           /* _now_us when the worker last finished a request */
.equ TC_REQS,      72           /* requests served (debug counter) */
.equ TC_ARENA,     128          /* the request arena: ARN_SIZE (≤ 128) bytes, see mem.inc */
.equ TC_V,         256          /* per-thread engine state: the T_* offsets below */
.equ TC_PAGES,     0x40000      /* 256 KiB reserved for the context (touched lazily) */
.equ TSTACK_REGION, 0x800000    /* 8 MiB: Darwin's region size and alignment */
.equ TSTACK_GUARD, 0x4000       /* guard page below the stack (16 KiB: Darwin's page) */

.equ TS_FREE,      0
.equ TS_IDLE,      1
.equ TS_BUSY,      2
.equ TS_EXITING,   3

// Architecture: arch/x86_64/arch.inc defines ARCH_X86_64 (arm64 defines
// nothing), so the AArch64 macros below are the .else branch, unchanged.
.ifdef ARCH_X86_64
// x86-64 (Linux only): the fs base IS the context block (arch_prctl
// ARCH_SET_FS in _start; clone(CLONE_SETTLS) for workers), and TC_SELF = 0
// holds its own address, so one fs-relative load yields the pointer and every
// field is a direct fs:[off] access. None of these touch the flags.
// TCTX reg            reg = context        mov reg, qword ptr fs:[0]
// TLA reg, T_off      reg = &context[off]  TCTX + lea reg, [reg + off]
// TLDG reg, T_off     reg = context[off]   mov reg, qword ptr fs:[off]
// TSTG reg, T_off[, tmp]  context[off] = reg  mov qword ptr fs:[off], reg
//                     (tmp accepted for arm64 parity, never touched)
// All clobber only reg. For other widths use fs:[T_x] directly, e.g.
//   mov eax, dword ptr fs:[TC_STATE]   /  inc qword ptr fs:[TC_REQS]
.macro TCTX reg
    mov  \reg, qword ptr fs:[TC_SELF]
.endm
.macro TLA reg, off
    mov  \reg, qword ptr fs:[TC_SELF]
    lea  \reg, [\reg + (\off)]
.endm
.macro TLDG reg, off
    mov  \reg, qword ptr fs:[\off]
.endm
.macro TSTG reg, off, tmp=
    mov  qword ptr fs:[\off], \reg
.endm
.else
// TCTX xN — xN = the current thread's context (clobbers nothing else).
.macro TCTX reg
.if OS_DARWIN
    mov  \reg, sp
    and  \reg, \reg, #~(TSTACK_REGION - 1)
.else
    mrs  \reg, tpidr_el0
.endif
.endm

// TLA xN, T_off       xN = &context[T_off]           (clobbers only xN)
// TLDG xN, T_off      xN = 64-bit context[T_off]      (clobbers only xN)
// TSTG xM, T_off, xT  context[T_off] = xM             (clobbers xT)
.macro TLA reg, off
    TCTX \reg
.if ((\off) >> 12)
    add  \reg, \reg, #((\off) >> 12), lsl #12
.endif
.if ((\off) & 0xfff)
    add  \reg, \reg, #((\off) & 0xfff)
.endif
.endm
.macro TLDG reg, off
    TCTX \reg
    ldr  \reg, [\reg, #(\off)]
.endm
.macro TSTG reg, off, tmp
    TCTX \tmp
    str  \reg, [\tmp, #(\off)]
.endm
.endif

// ---------------------------------------------------------------------------
//  The per-thread engine state: what were BSS / __data globals, one copy per
//  thread, at context + T_<old symbol name>. Zero at thread start. Scalars
//  first (TLDG/TSTG reach 32 KiB), then the arrays. The owning files check
//  the sizes against their own constants.
// ---------------------------------------------------------------------------
.set TV_POS, TC_V
.macro TVAR name, size, align=8
.set TV_POS, (TV_POS + (\align) - 1) & ~((\align) - 1)
.equ T\name, TV_POS
.set TV_POS, TV_POS + (\size)
.endm
// Http/Request
TVAR _req_buf, 8
TVAR _req_total, 8
TVAR _req_hdr_end, 8
TVAR _req_method, 8
TVAR _req_method_len, 8
TVAR _req_path, 8
TVAR _req_path_len, 8
TVAR _req_query, 8
TVAR _req_query_len, 8
TVAR _req_body, 8
TVAR _req_body_len, 8
TVAR _req_is_head, 8
// Http/Response
TVAR _res_status, 8
TVAR _res_len, 8
TVAR _res_buf, 8
TVAR _res_cap, 8
TVAR _res_ctype, 8
TVAR _res_loc, 8
TVAR _res_loc_len, 8
TVAR _res_extra_len, 8
// Session/Store (the request's session; the table itself is shared)
TVAR _sess_cur, 8
TVAR _sess_cookie_due, 8
// Routing/Router
TVAR _route_param_count, 8
TVAR _current_route, 8
// Support/Value, View/Expression, View/Components
TVAR _val_error, 8
TVAR _expr_skip, 8
TVAR _expr_depth, 8
TVAR _comp_top, 8
TVAR _comp_cur_top, 8
// View/Blade
TVAR _view_var_count, 8
TVAR _view_frame_base, 8
TVAR _current_loop, 8
TVAR _view_depth, 8
TVAR _sections_arr, 8
TVAR _pushes_arr, 8
TVAR _prepends_arr, 8
TVAR _cap_top, 8
TVAR _render_count, 8
TVAR _pending_ext, 16
TVAR _last_tag_end, 8
TVAR _view_shared_count, 8
TVAR _view_iso_base, 8
TVAR _view_root, 8
TVAR _view_root_len, 8
TVAR _ctl_top, 8
TVAR _ctl_base, 8
TVAR _view_file_count, 8
TVAR _once_count, 8
// Support/Memory
TVAR l_fatal_tried, 8
// small arrays
TVAR _jd_st, 32, 16
TVAR _val_jstate, 32, 16
TVAR _lang_state, 16, 16
TVAR _tr_num, 24, 16
TVAR _h_spec, 48, 16
TVAR _h_sb, 24, 16
TVAR _h_numbuf, 96, 16
TVAR _ctag, 48, 16
TVAR _var_overflow, 24, 16
TVAR _dir_tok, 56, 16
TVAR _route_params, 128, 16
TVAR l_fatal_msg, 128, 16
TVAR _fl_out, 64, 16
TVAR _lang_cache, 96, 16
TVAR _lang_key, 72, 16
TVAR _comp_stack, 512, 16
TVAR _comp_cur, 256, 16
TVAR _view_path_buf, 512, 16
TVAR _lang_path, 1024, 16
TVAR _log_buf, 2048, 16
TVAR _res_extra, 2048, 16
TVAR _res_hdr, 8192, 16
// Session/Store: the request's working copy of its session (SESS_SIZE) and
// the id it was loaded under (40 bytes + a "was loaded" quad at +40)
TVAR _sess_work, 4096, 16
TVAR _sess_orig, 48, 16
// Support/Float (BIG_SIZE = 1608, DBUF = 880, MAXD + 16 = 816, PADBUF = 720)
TVAR _fl_b0, 1608, 16
TVAR _fl_b1, 1608, 16
TVAR _fl_b2, 1608, 16
TVAR _fl_b3, 1608, 16
TVAR _fl_b4, 1608, 16
TVAR _fl_dH, 880, 16
TVAR _fl_dV, 880, 16
TVAR _fl_dL, 880, 16
TVAR _fl_dT, 880, 16
TVAR _fl_dig, 880, 16
TVAR _fl_sdig, 816, 16
TVAR _fl_pad, 720, 16
// View/Blade tables (MAX_CAP*24, MAX_ONCE*16, MAX_FILES*VF_SIZE, MAX_CTL*CT_SIZE, MAX_VARS*VAR_SIZE)
TVAR _cap_stack, 1536, 16
TVAR _once_keys, 2048, 16
TVAR _view_files, 3072, 16
TVAR _ctl_stack, 7168, 16
// Support/Value (TRASH_SIZE)
TVAR _val_trash, 0x10000, 16
TVAR _view_vars, 81920, 16
.equ TC_USED, TV_POS
.if TC_USED > TC_PAGES
.error "thread.inc: the per-thread state outgrew TC_PAGES"
.endif
