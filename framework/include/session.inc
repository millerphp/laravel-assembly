// ============================================================================
//  session.inc — layout of the in-memory session store (shared by every
//  target). framework/Session/Store.<arch>.s owns the table; the contract is
//  framework/View/ENGINE.md, "Sessions, CSRF, validation, auth".
//
//  The table is shared by every server thread (phase T): Store guards it with
//  a mutex and each request works on its own copy of its record. Session data must outlive the request, so it never points into the
//  per-request arena: every key and value is copied into the session's own
//  fixed-size data area (S_DATA), which is its bounded storage pool. A write
//  that does not fit is refused (the value is simply not stored).
// ============================================================================

.equ SESS_MAX,     256    /* sessions kept; the least recently used is evicted */
.equ SESS_ID_LEN,  40     /* id and CSRF token: 40 random [A-Za-z0-9] */

//  session record, SESS_SIZE bytes
.equ S_ID,        0       /* 40-byte id */
.equ S_TOKEN,     48      /* 40-byte CSRF token */
.equ S_USED,      96      /* LRU clock value of the last request, 0 = free slot */
.equ S_USER,      104     /* authenticated user id, 0 = guest */
.equ S_DLEN,      112     /* bytes used in S_DATA */
.equ S_DATA,      128     /* data records, see below */
.equ SESS_SIZE,   4096
.equ S_DATA_CAP,  SESS_SIZE - S_DATA

//  data record: 6-byte header, then the key bytes, then the value bytes
.equ R_KIND,  0           /* byte: SK_* */
.equ R_AGE,   1           /* byte: flash age; 0 = flashed by this request, 1 = by the previous one */
.equ R_KLEN,  2           /* u16 */
.equ R_VLEN,  4           /* u16 */
.equ R_HDR,   6
.equ R_KEY_MAX, 255
.equ R_VAL_MAX, 2048

.equ SK_ANY,   0          /* lookups only: SK_PUT or SK_FLASH */
.equ SK_PUT,   1          /* session()->put(): kept until forgotten */
.equ SK_FLASH, 2          /* session()->flash(): this request and the next */
.equ SK_ERROR, 3          /* flashed validation error: key = field, value = message (several per field) */
.equ SK_OLD,   4          /* flashed old input: key = field */
