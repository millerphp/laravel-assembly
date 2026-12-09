// ============================================================================
//  view.inc — the Blade engine's value model (shared by every target).
//  Full description: framework/View/ENGINE.md
//
//  A value is three machine words (type, a, b), passed and returned in
//  registers (x0-x2 / rax,rdx,rcx) and stored in memory as a 24-byte "slot".
// ============================================================================

// --- value types ----------------------------------------------------------
.equ V_UNDEF,  -1     /* "no such variable/key" (reads as null) */
.equ V_NULL,    0
.equ V_BOOL,    1     /* a = 0 | 1 */
.equ V_INT,     2     /* a = int64 */
.equ V_STR,     3     /* a = ptr, b = len (bytes are never modified in place) */
.equ V_HTML,    4     /* like V_STR, but {{ }} does not escape it (Htmlable) */
.equ V_ARRAY,   5     /* a = ARR* (PHP ordered map; also stdClass objects) */
.equ V_TABLE,   6     /* a = static collection (COLL_* layout in laravel.inc) */
.equ V_ROW,     7     /* a = collection, b = row (array of field cstrings) */
.equ V_OBJECT,  8     /* a = builtin class id (OBJ_*), b = instance pointer */
.equ V_FLOAT,   9     /* a = IEEE-754 binary64 bits (PHP float) */
.equ V_BLOB,   16     /* a = ptr, b = len: an SQLite BLOB (database layer only; PHP sees a string) */

.equ SLOT_SIZE, 24    /* [type, a, b] */
.equ SLOT_T, 0
.equ SLOT_A, 8
.equ SLOT_B, 16

// --- arrays (ARR) -----------------------------------------------------------
//  header, 48 bytes, in the per-request arena
.equ ARR_COUNT,   0   /* live entries */
.equ ARR_CAP,     8   /* allocated entries */
.equ ARR_NEXT,    16  /* next integer key for $a[] = ... */
.equ ARR_ENTRIES, 24  /* ENTRY* (contiguous, insertion order) */
.equ ARR_FLAGS,   32  /* ARRF_* */
.equ ARR_OWNER,   40  /* slot that may mutate in place (copy-on-write), or 0 */
.equ ARR_HDR_SIZE, 48
.equ ARRF_OBJECT, 1   /* a stdClass from (object)[...]: -> access, {} in JSON */

//  entry, 48 bytes: key slot (V_INT or V_STR), then value slot
.equ ENT_KEY,  0
.equ ENT_VAL,  24
.equ ENT_SIZE, 48

// --- builtin object classes (V_OBJECT a) -------------------------------------
.equ OBJ_LOOP, 1      /* $loop — b = LOOP* */
.equ OBJ_ATTRS, 2     /* ComponentAttributeBag ($attributes) — b = ARR* (attribute => value) */
.equ OBJ_SLOT,  3     /* ComponentSlot ($slot, named slots) — b = CSLOT* */
.equ OBJ_APPEND, 4    /* AppendableAttributeValue ($attributes->prepends(v)) — b = slot* */
.equ OBJ_ERRORS, 5    /* $errors (ViewErrorBag): the session's flashed validation errors — b unused */
.equ OBJ_SESSION, 6   /* session() with no arguments: the session store — b unused */
.equ OBJ_AUTH, 7      /* auth() / auth()->guard(): the session guard — b unused */
.equ OBJ_APP, 8       /* app(): the application (getLocale ...) — b unused */
.equ OBJ_TRANSLATOR, 9 /* app('translator') / trans(): the translator — b unused */

//  CSLOT record (a rendered slot), 24 bytes
.equ CSLOT_PTR,   0   /* trimmed contents */
.equ CSLOT_LEN,   8
.equ CSLOT_ATTRS, 16  /* ARR* of the slot tag's attributes */
.equ CSLOT_SIZE,  24

//  LOOP record (per @foreach), 48 bytes
.equ LOOP_INDEX,  0   /* 0-based */
.equ LOOP_COUNT,  8   /* total iterations, or -1 if unknown */
.equ LOOP_DEPTH,  16  /* 1 for the outermost loop */
.equ LOOP_PARENT, 24  /* LOOP* of the enclosing loop, or 0 */
.equ LOOP_SIZE,   48

// --- view variables (scope stack) ---------------------------------------------
//  entry, 40 bytes: name ptr, name len, value slot
.equ VAR_NAME,  0
.equ VAR_NLEN,  8
.equ VAR_SLOT,  16
.equ VAR_SIZE,  40
.equ MAX_VARS,  2048

// --- Blade directives (table in framework/View/directives.s) ------------------
//  entry, 32 bytes: name cstr (lower case), handler, flags, raw-end cstr | 0
.equ DIR_NAME,    0
.equ DIR_HANDLER, 8
.equ DIR_FLAGS,   16
.equ DIR_RAWEND,  24
.equ DIR_SIZE,    32

//  structural kind, used to find where blocks end
.equ DK_NONE,  0      /* a statement */
.equ DK_OPEN,  1      /* opens a block: @if @foreach @switch @once ... */
.equ DK_CLOSE, 2      /* closes the innermost block: @endif @endforeach ... */
.equ DK_MID,   3      /* splits a block: @else @elseif @case @default, bare @empty */
.equ DK_RAW,   4      /* contents are not Blade, skip to DIR_RAWEND: @verbatim, @php */

//  flags = kind | (alternative kind << DF_ALT_SHIFT) | DF_*
.equ DF_ALT_SHIFT, 4
.equ DF_IF_ARGS,   0x100  /* the kind needs (args); without them it's the alternative */
.equ DF_IF_NOARGS, 0x200  /* the kind needs no (args); with them it's the alternative */
.equ DF_IF_COMMA,  0x400  /* the kind needs one argument; with a top-level comma it is the alternative */

//  the directive just parsed (_dir_tok in Blade.<arch>.s), for handlers in
//  other files (Components.<arch>.s)
.equ DT_ENTRY, 0      /* table entry (DIR_*) */
.equ DT_NAME,  8      /* name as written, after the '@' */
.equ DT_NLEN,  16
.equ DT_ARGS,  24     /* inside the (...), or 0 without parentheses */
.equ DT_ALEN,  32
.equ DT_AFTER, 40     /* first byte after the directive */
.equ DT_KIND,  48     /* DK_* once the arguments are known */
.equ DT_SIZE,  56
