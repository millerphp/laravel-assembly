// ============================================================================
//  sql.inc — the SQL engine's internal layouts (D3): tokens, AST, sources,
//  tables, indexes, sort keys. framework/Database/Sqlite/{Lexer,Parser,
//  Resolve,Exec,Eval,Pragma,Api}.<arch>.s. Contract: framework/View/ENGINE.md,
//  "SQL engine". Pure data: no instructions, line-start // comments only.
//  Everything here lives in the request arena.
// ============================================================================

// --- tokens (Lexer) ------------------------------------------------------------
.equ TK_TYPE, 0
.equ TK_PTR,  8             /* source text (quoted ids / strings: the dequoted text) */
.equ TK_LEN,  16
.equ TK_AUX,  24            /* T_ID: keyword id (0 = none); T_OP: operator; T_INT: value; T_FLOAT: bits */
.equ TK_SRC,  32            /* raw source pointer (for spans and error messages) */
.equ TK_SLEN, 40            /* raw source length */
.equ TK_SIZE, 48

.equ T_EOF,   0
.equ T_ID,    1             /* bare word (maybe a keyword) */
.equ T_QID,   2             /* "x" [x] `x` */
.equ T_STR,   3             /* 'x' */
.equ T_INT,   4
.equ T_FLOAT, 5
.equ T_BLOB,  6             /* X'..': TK_PTR/LEN = the bytes */
.equ T_VAR,   7             /* ? ?N :a @a $a — TK_AUX = number for ?N, else 0 */
.equ T_OP,    8             /* TK_AUX = O_* */
.equ T_SEMI,  9

// operators (T_OP)
.equ O_LP, 1
.equ O_RP, 2
.equ O_COMMA, 3
.equ O_DOT, 4
.equ O_PLUS, 5
.equ O_MINUS, 6
.equ O_STAR, 7
.equ O_SLASH, 8
.equ O_REM, 9
.equ O_EQ, 10               /* = and == */
.equ O_NE, 11               /* != and <> */
.equ O_LT, 12
.equ O_LE, 13
.equ O_GT, 14
.equ O_GE, 15
.equ O_CONCAT, 16
.equ O_BITAND, 17
.equ O_BITOR, 18
.equ O_LSHIFT, 19
.equ O_RSHIFT, 20
.equ O_BITNOT, 21
.equ O_PTR, 22              /* -> */
.equ O_PTR2, 23             /* ->> */

// --- expression nodes (EX) ---------------------------------------------------------
.equ E_OP,    0
.equ E_FLAGS, 8
.equ E_L,     16
.equ E_R,     24
.equ E_X,     32
.equ E_LIST,  40            /* LIST* (args, IN list, CASE when/then pairs) */
.equ E_NAME,  48            /* identifier / function name */
.equ E_NLEN,  56
.equ E_TBL,   64            /* qualifier of t.col */
.equ E_TLEN,  72
.equ E_V,     80            /* slot: literal; OP_COL: [SRC*, column]; OP_AGG/OP_WIN: current value */
.equ E_AUX,   104           /* SF* / affinity / coll fn / param index / SEL* / WDEF* */
.equ E_AUX2,  112           /* aggregate state offset / window index / ... */
.equ E_AFF,   120           /* comparisons: affinity for the left (low byte) / right (byte 1) operand */
.equ E_COLL,  128           /* comparisons, ORDER BY, ...: collation fn, 0 = BINARY */
.equ E_SPAN,  136           /* source text of the expression (result column names) */
.equ E_SLEN,  144
.equ E_SIZE,  152

// E_FLAGS
.equ EF_NOT,      1         /* NOT LIKE / NOT IN / NOT BETWEEN / IS NOT */
.equ EF_GLOB,     2         /* GLOB (else LIKE) */
.equ EF_DISTINCT, 4         /* f(DISTINCT x) */
.equ EF_STAR,     8         /* count(*) */
.equ EF_EXPLCOLL, 16        /* COLLATE written explicitly (in the subtree) */
.equ EF_DQS,      32        /* a "quoted" identifier that may fall back to a string */
.equ EF_ROWID,    64        /* OP_COL reads the rowid */
.equ EF_CONST,    128       /* constant subtree (no columns, no params) */
.equ EF_OUTER,    256       /* OP_COL of an enclosing query (correlated) */
.equ EF_MATCH,    512       /* MATCH / REGEXP operator (E_AUX = function name) */
.equ EF_ALIAS,    1024      /* OP_COL replaced by a result-column alias */

.equ OP_LIT, 1
.equ OP_ID, 2               /* unresolved name (E_NAME, E_TBL) */
.equ OP_COL, 3              /* E_V+0 = SRC*, E_V+8 = column (-1 = rowid) */
.equ OP_PARAM, 4            /* E_AUX = index (1-based) */
.equ OP_NEG, 5
.equ OP_BITNOT, 6
.equ OP_NOT, 7
.equ OP_ADD, 8
.equ OP_SUB, 9
.equ OP_MUL, 10
.equ OP_DIV, 11
.equ OP_MOD, 12
.equ OP_CONCAT, 13
.equ OP_BITAND, 14
.equ OP_BITOR, 15
.equ OP_SHL, 16
.equ OP_SHR, 17
.equ OP_EQ, 18
.equ OP_NE, 19
.equ OP_LT, 20
.equ OP_LE, 21
.equ OP_GT, 22
.equ OP_GE, 23
.equ OP_IS, 24              /* EF_NOT: IS NOT */
.equ OP_AND, 25
.equ OP_OR, 26
.equ OP_LIKE, 27            /* L LIKE R [ESCAPE X]; EF_GLOB, EF_NOT */
.equ OP_BETWEEN, 28         /* L BETWEEN R AND X */
.equ OP_INLIST, 29          /* L IN (LIST) */
.equ OP_INSEL, 30           /* L IN (SELECT E_AUX) */
.equ OP_ISNULL, 31          /* EF_NOT: NOTNULL */
.equ OP_CASE, 32            /* L = base | 0, LIST = when, then, ..., X = else | 0 */
.equ OP_CAST, 33            /* E_AUX = AFF_* */
.equ OP_COLLATE, 34         /* E_COLL = fn */
.equ OP_FUNC, 35            /* E_AUX = SF*, LIST = args */
.equ OP_AGG, 36             /* aggregate call: E_AUX = SF*, E_AUX2 = AGG* */
.equ OP_WIN, 37             /* window call: E_AUX2 = WIN* */
.equ OP_EXISTS, 38          /* E_AUX = SEL* */
.equ OP_SUBQ, 39            /* scalar subquery: E_AUX = SEL* */
.equ OP_VECTOR, 40          /* (a, b, ...): LIST */
.equ OP_STAR, 41            /* * or t.* in a result list (E_TBL) */
.equ OP_MATCH, 42           /* L MATCH/REGEXP R → function call (E_NAME) */
.equ OP_BOUNDCOL, 43        /* compound / alias reference: E_AUX2 = result column of the row in E_AUX */
.equ OP_RAISE, 44           /* trigger RAISE(kind, msg): E_AUX = OE_*, E_L = message expr | 0 */

// --- LIST: growable pointer array ---------------------------------------------------
.equ L_N,    0
.equ L_CAP,  8
.equ L_DATA, 16
.equ L_SIZE, 24

// --- SELECT (SL) --------------------------------------------------------------------
.equ SL_FLAGS,   0
.equ SL_COLS,    8          /* LIST of RCOL* */
.equ SL_FROM,    16         /* LIST of SRC* */
.equ SL_WHERE,   24
.equ SL_GROUP,   32         /* LIST of expr */
.equ SL_HAVING,  40
.equ SL_WINDOWS, 48         /* LIST of WDEF* (WINDOW clause) */
.equ SL_ORDER,   56         /* LIST of OT* */
.equ SL_LIMIT,   64
.equ SL_OFFSET,  72
.equ SL_OP,      80         /* compound operator joining SL_PRIOR to this core */
.equ SL_PRIOR,   88
.equ SL_WITH,    96         /* LIST of CTE* */
.equ SL_OUTER,   104        /* enclosing SEL (name resolution) */
.equ SL_VALUES,  112        /* VALUES: LIST of LIST of expr */
.equ SL_AGGS,    120        /* LIST of OP_AGG nodes */
.equ SL_WINS,    128        /* LIST of OP_WIN nodes */
.equ SL_NCOL,    136        /* result columns after * expansion */
.equ SL_RESULT,  144        /* cached ROWSET* (uncorrelated subqueries) */
.equ SL_NKEY,    152        /* hidden sort-key columns appended to result rows */
.equ SL_SORT,    160        /* KS* for ORDER BY over the result row */
.equ SL_WSTAGE,  168        /* ROWSET* of window stage rows (aggregate + window queries) */
.equ SL_CTX,     176        /* CTE* scope chain for name lookup */
.equ SL_NSNAP,   184        /* slots in one snapshot of this core's sources */
.equ SL_GKS,     192        /* KS* group-by key spec */
.equ SL_STOP,    200        /* streaming limit reached */
.equ SL_LIMV,    208        /* evaluated limit (-1 = none) */
.equ SL_OFFV,    216        /* evaluated offset */
.equ SL_OUT,     224        /* output ROWSET* while running */
.equ SL_GEN,     232        /* _sql_gen of the cached SL_RESULT */
.equ SL_MINMAX,  240        /* the lone min()/max() aggregate, or 0 */
.equ SL_RECCTE,  248        /* this core is the recursive part of CTE* */
.equ SL_NAMES,   256        /* array of (ptr,len): result column names */
.equ SL_STAGE,   264        /* ROWSET* of stage rows (GROUP BY / windows) */
.equ SL_LAST,    272        /* slots*: last row snapshot (aggregate without GROUP BY) */
.equ SL_NGK,     280        /* GROUP BY keys in a stage row */
.equ SL_NAGG,    288
.equ SL_NWIN,    296
.equ SL_NROWS,   304        /* rows seen (aggregate without GROUP BY) */
.equ SL_RCOLL,   312        /* array: collation fn per result column (compound / DISTINCT) */
.equ SL_SIZE,    320

.equ SLF_DISTINCT, 1
.equ SLF_AGG,      2        /* aggregate query (aggregates or GROUP BY) */
.equ SLF_WINDOW,   4
.equ SLF_VALUES,   8
.equ SLF_RESOLVED, 16
.equ SLF_CORREL,   32       /* refers to an enclosing query */
.equ SLF_COMPOUND_ORDER, 64
.equ SLF_RUNNING,  128
.equ SLF_PLANNED,  256      /* join order and access paths chosen (Plan) */
.equ SLF_ST_ALL,   512      /* scalar subquery: result values keep their subtype (V_JSON) */
.equ SLF_ST_COL,   1024     /* FROM subquery / view / CTE: bare-column results keep it */

.equ CO_UNION, 1
.equ CO_UNIONALL, 2
.equ CO_INTERSECT, 3
.equ CO_EXCEPT, 4

// result column (RC)
.equ RC_EXPR, 0
.equ RC_ALIAS, 8            /* ptr, 0 = none */
.equ RC_ALEN, 16
.equ RC_SIZE, 24

// ORDER BY term (OT)
.equ OT_EXPR, 0
.equ OT_FLAGS, 8            /* OTF_* */
.equ OT_COL, 16             /* result column it refers to, -1 = its own key */
.equ OT_SIZE, 24
.equ OTF_DESC, 1
.equ OTF_NULLSFIRST, 2
.equ OTF_NULLSLAST, 4

// CTE
.equ CT_NAME, 0
.equ CT_NLEN, 8
.equ CT_COLS, 16            /* LIST of name tokens (TK*) or 0 */
.equ CT_SEL, 24
.equ CT_RS, 32              /* materialized ROWSET* */
.equ CT_REC, 40             /* 1 = recursive (refers to itself) */
.equ CT_NCOL, 48
.equ CT_NAMES, 56           /* array of (ptr,len) */
.equ CT_CUR, 64             /* recursive: the current row (slots*) */
.equ CT_BUSY, 72            /* being resolved (self reference detection) */
.equ CT_RECSEL, 80          /* recursive: the recursive SEL (compound right side) */
.equ CT_INITSEL, 88         /* recursive: the initial SEL */
.equ CT_GEN, 96              /* _sql_gen of CT_RS */
.equ CT_MAT, 104            /* AS MATERIALIZED: bare columns drop the JSON subtype */
.equ CT_SIZE, 112

// window definition (WD)
.equ WD_NAME, 0             /* WINDOW name AS (...) */
.equ WD_NLEN, 8
.equ WD_BASE, 16            /* base window name */
.equ WD_BLEN, 24
.equ WD_PART, 32            /* LIST of expr */
.equ WD_ORDER, 40           /* LIST of OT* */
.equ WD_FTYPE, 48           /* 0 = default, FR_ROWS/FR_RANGE/FR_GROUPS */
.equ WD_STYPE, 56           /* start bound: FB_* */
.equ WD_SEXPR, 64
.equ WD_ETYPE, 72
.equ WD_EEXPR, 80
.equ WD_EXCL, 88            /* FX_* */
.equ WD_SIZE, 96

.equ FR_ROWS, 1
.equ FR_RANGE, 2
.equ FR_GROUPS, 3
.equ FB_UNB_PREC, 1
.equ FB_PREC, 2
.equ FB_CURRENT, 3
.equ FB_FOLL, 4
.equ FB_UNB_FOLL, 5
.equ FX_NONE, 0
.equ FX_CURRENT, 1
.equ FX_GROUP, 2
.equ FX_TIES, 3

// --- FROM item / source (SR) -------------------------------------------------------
.equ SR_KIND,   0           /* SK_* */
.equ SR_JOIN,   8           /* JT_* of the join that brings this item in */
.equ SR_NAME,   16
.equ SR_NLEN,   24
.equ SR_ALIAS,  32          /* the name to qualify columns with */
.equ SR_ALEN,   40
.equ SR_ON,     48
.equ SR_USING,  56          /* LIST of TK* */
.equ SR_SUB,    64          /* SEL* (subquery, view) */
.equ SR_ARGS,   72          /* LIST of expr (table-valued function) */
.equ SR_TAB,    80          /* TB* */
.equ SR_NCOL,   88
.equ SR_COLS,   96          /* array of CO */
.equ SR_ROW,    104         /* slots*: the current row, SR_NCOL + 1 slots (last = rowid) */
.equ SR_BUF,    112         /* decode buffer */
.equ SR_CUR,    120         /* table cursor (CUR_SIZE) */
.equ SR_RS,     128         /* ROWSET* (materialized sources) */
.equ SR_POS,    136
.equ SR_PLAN,   144         /* PL_* */
.equ SR_IDX,    152         /* IX* */
.equ SR_PEQ,    160         /* LIST of expr: index equality prefix / rowid value */
.equ SR_PLO,    168         /* range lower bound expr */
.equ SR_PHI,    176         /* range upper bound expr */
.equ SR_PFLAGS, 184         /* PF_* */
.equ SR_MATCH,  192         /* RIGHT/FULL: matched flags (bytes per rowset row) */
.equ SR_NULLROW, 200        /* all-NULL row */
.equ SR_CTE,    208         /* CTE* */
.equ SR_ICUR,   216         /* index cursor (CUR_SIZE) */
.equ SR_KEY,    224         /* key slots for seeks */
.equ SR_SEL,    232         /* owning SEL */
.equ SR_LEVEL,  240
.equ SR_TVF,    248         /* TVF entry / pragma id */
.equ SR_EOF,    256
.equ SR_HIDE,   264         /* byte per column: 1 = hidden from * and unqualified lookup (USING) */
.equ SR_SNAP,   272         /* offset (slots) of this source in the core's snapshot */
.equ SR_RQ,     280         /* recursive CTE queue ROWSET* */
.equ SR_RQPOS,  288
.equ SR_MATCHED, 296        /* matched flag for LEFT join at this level */
.equ SR_COPY,   304         /* decode with copy (the file does not fit the page cache) */
.equ SR_TMP,    312         /* table record decode buffer */
.equ SR_IBUF,   320         /* index record decode buffer */
.equ SR_MODE,   328         /* SM_* */
.equ SR_LIMLEFT, 336        /* recursive CTE: rows still to output (-1 = no limit) */
.equ SR_OFFLEFT, 344        /* recursive CTE: rows still to skip */
.equ SR_USED,   352         /* bytes per column (+ rowid): referenced by the query */
.equ SR_NEQ,    360         /* PL_INDEX: equality terms used */
.equ SR_REV,    368         /* visit the plan's rows in reverse order (ORDER BY ... DESC) */
.equ SR_RBUF,   376         /* reverse: LIST of the rowids, in plan order */
.equ SR_RN,     384         /* reverse: rowids still to visit */
.equ SR_HINT,   392         /* INDEXED BY: name ptr (parser) → IX* (resolver) */
.equ SR_HINTL,  400         /* INDEXED BY: name length; -1 = NOT INDEXED */
.equ SR_GENX,   408         /* quad array: resolved expr per VIRTUAL generated column | 0 */
.equ SR_PSEUDO, 416         /* D4b: a row bound by the writer (excluded / new / old): hidden from
                               unqualified names and `*`; SR_ROW is filled by the caller */
.equ SR_SIZE,   424

.equ SM_CURSOR, 0           /* rows from b-tree cursors */
.equ SM_RS,     1           /* rows from SR_RS (materialized) */

.equ SK_TABLE, 1
.equ SK_SUBQ,  2            /* subquery / view / CTE (materialized into SR_RS) */
.equ SK_TVF,   3
.equ SK_RCTE,  4            /* a recursive CTE used from outside (lazy queue) */
.equ SK_RSELF, 5            /* the recursive CTE inside its own recursive part (one row) */
.equ SK_PRAGMA, 6           /* pragma_xxx table-valued function */
.equ SK_NONE,  7            /* SELECT without FROM: one empty row */

.equ JT_INNER,   1
.equ JT_LEFT,    2
.equ JT_RIGHT,   4
.equ JT_CROSS,   8
.equ JT_NATURAL, 16
.equ JT_OUTER,   32

.equ PL_SCAN, 0
.equ PL_ROWID_EQ, 1
.equ PL_ROWID_RANGE, 2
.equ PL_INDEX, 3            /* index: SR_PEQ prefix + optional range on the next column */
.equ PL_INDEX_SCAN, 4       /* full scan of a covering index */

.equ PF_LO_INCL, 1
.equ PF_HI_INCL, 2
.equ PF_DESC,    4

// --- table / column / index (schema info) ------------------------------------------
.equ TB_NAME, 0
.equ TB_NLEN, 8
.equ TB_ROOT, 16
.equ TB_FLAGS, 24           /* TBF_* */
.equ TB_NCOL, 32
.equ TB_COLS, 40            /* array of CO */
.equ TB_IPK, 48             /* rowid alias column, -1 */
.equ TB_IDX, 56             /* LIST of IX* */
.equ TB_PK, 64              /* WITHOUT ROWID: IX* of the primary key */
.equ TB_SEL, 72             /* view: SEL* */
.equ TB_SE, 80              /* schema entry */
.equ TB_RECPOS, 88          /* WITHOUT ROWID: record field of each column (quad array) */
.equ TB_FKS, 96             /* LIST of FK* */
.equ TB_NPK, 104            /* columns in the primary key */
.equ TB_PKLIST, 112         /* LIST of TK* naming the PRIMARY KEY columns (table constraint) */
.equ TB_UNIQ, 120           /* LIST of [origin cstr, column list, OE_* conflict], autoindex order */
.equ TB_CHECKS, 128         /* D4b: LIST of CK* (CHECK constraints, in declaration order) */
.equ TB_PKOE, 136           /* D4b: ON CONFLICT of the PRIMARY KEY (OE_*, 0 = default) */
.equ TB_TRIGS, 144          /* D4b: LIST of TR* on this table (sqlite_schema order) */
.equ TB_REFBY, 152          /* D4b: LIST of [TB* child, FK*] referencing this table (foreign_keys) */
.equ TB_OPTEND, 160         /* D4b: the parse ended after table options (WITHOUT ROWID / STRICT) */
.equ TB_SIZE, 168

.equ TBF_WITHOUT_ROWID, 1
.equ TBF_VIEW, 2
.equ TBF_AUTOINC, 4
.equ TBF_STRICT, 8          /* D4b: STRICT table */

.equ CO_NAME, 0
.equ CO_NLEN, 8
.equ CO_TYPE, 16
.equ CO_TLEN, 24
.equ CO_AFF, 32
.equ CO_COLL, 40            /* fn, 0 = BINARY */
.equ CO_FLAGS, 48           /* COF_* */
.equ CO_DFLT, 56            /* default expr | 0 */
.equ CO_DSPAN, 64           /* default text as written */
.equ CO_DSLEN, 72
.equ CO_PK, 80              /* 1-based position in the primary key, 0 */
.equ CO_CNAME, 88           /* collation name (PRAGMA index_xinfo) */
.equ CO_CNLEN, 96
.equ CO_NNOE, 104           /* D4b: NOT NULL ON CONFLICT (OE_*, 0 = default) */
.equ CO_SPAN, 112           /* D4b: the column definition as written (ALTER TABLE DROP COLUMN) */
.equ CO_SLEN, 120
.equ CO_SIZE, 128

.equ COF_NOTNULL, 1
.equ COF_HIDDEN, 2          /* generated (virtual) column */
.equ COF_GEN, 4
.equ COF_STORED, 8
.equ COF_PKDESC, 16

.equ IX_NAME, 0
.equ IX_NLEN, 8
.equ IX_ROOT, 16
.equ IX_NKEY, 24            /* key columns as declared */
.equ IX_COLS, 32            /* quad array: table column (-1 rowid, -2 expression) of each record field */
.equ IX_COLLS, 40           /* quad array: collation fn per field */
.equ IX_DESC, 48            /* quad array: 1 = DESC per field */
.equ IX_UNIQUE, 56
.equ IX_WHERE, 64           /* partial index condition | 0 */
.equ IX_ORIGIN, 72          /* 'c' 'u' 'pk' (cstr) */
.equ IX_NFIELD, 80          /* fields in a record (key + rowid / pk columns) */
.equ IX_KI, 88              /* KEYINFO* */
.equ IX_TAB, 96
.equ IX_CNAMES, 104         /* array of (ptr,len): collation names per field */
.equ IX_EXPRS, 112          /* quad array of expr per field (expression indexes) */
.equ IX_OE, 120             /* D4b: ON CONFLICT of the UNIQUE / PRIMARY KEY constraint (OE_*, 0) */
.equ IX_SIZE, 128

.equ FK_TABLE, 0            /* (ptr,len) */
.equ FK_TLEN, 8
.equ FK_FROM, 16            /* LIST of TK* */
.equ FK_TO, 24              /* LIST of TK* | 0 */
.equ FK_ONDEL, 32           /* cstr */
.equ FK_ONUPD, 40
.equ FK_MATCH, 48
.equ FK_DEFER, 56           /* D4b: DEFERRABLE INITIALLY DEFERRED */
.equ FK_TB, 64              /* D4b: the child table (TB*) */
.equ FK_SIZE, 72

// CHECK constraint (CK), D4b
.equ CK_NAME, 0             /* CONSTRAINT name (ptr, len) | 0: the message uses the expression text */
.equ CK_NLEN, 8
.equ CK_EXPR, 16
.equ CK_SPAN, 24            /* the expression as written */
.equ CK_SLEN, 32
.equ CK_SIZE, 40

// conflict resolution (SQLite's OE_*)
.equ OE_NONE, 0
.equ OE_ROLLBACK, 1
.equ OE_ABORT, 2
.equ OE_FAIL, 3
.equ OE_IGNORE, 4
.equ OE_REPLACE, 5

// --- aggregate / window call info ---------------------------------------------------
.equ AG_NODE, 0             /* the OP_AGG / OP_WIN node */
.equ AG_STATE, 8            /* state block of the current group */
.equ AG_SEEN, 16            /* DISTINCT: ROWSET of values seen in the group */
.equ AG_SF, 24              /* function table entry */
.equ AG_ARGC, 32
.equ AG_ORDER, 40           /* LIST of OT* (ORDER BY inside the call) | 0 */
.equ AG_VAL, 48             /* slot: the finished value of the current group / row */
.equ AG_IDX, 72             /* index of the value in a stage row */
.equ AG_BUF, 80             /* ORDER BY inside the call: ROWSET of [args..., keys...] */
.equ AG_KS, 88              /* KS* for AG_BUF */
.equ AG_COLL, 96            /* collation of the first argument (CTX_COLL) */
.equ AG_SIZE, 104

// window call (WN), E_AUX2 of an OP_WIN node
.equ WN_KIND, 0             /* 0 = aggregate (WN_AG), else WK_* */
.equ WN_DEF, 8              /* WD* (resolved: base merged) */
.equ WN_AG, 16              /* AG* for aggregate window functions */
.equ WN_VAL, 24             /* slot */
.equ WN_IDX, 48             /* index of the value in a stage row */
.equ WN_NODE, 56
.equ WN_SIZE, 64

.equ WK_ROW_NUMBER, 1
.equ WK_RANK, 2
.equ WK_DENSE_RANK, 3
.equ WK_PERCENT_RANK, 4
.equ WK_CUME_DIST, 5
.equ WK_NTILE, 6
.equ WK_LAG, 7
.equ WK_LEAD, 8
.equ WK_FIRST_VALUE, 9
.equ WK_LAST_VALUE, 10
.equ WK_NTH_VALUE, 11

// --- sort key spec (KS) ---------------------------------------------------------------
//  quad n, then n entries [column, coll fn, flags (OTF_*)]
.equ KS_N, 0
.equ KS_E, 8
.equ KSE_COL, 0
.equ KSE_COLL, 8
.equ KSE_FLAGS, 16
.equ KSE_SIZE, 24

// --- statement (ST) ---------------------------------------------------------------------
.equ ST_DB, 0
.equ ST_SEL, 8              /* SEL* (queries) */
.equ ST_KIND, 16            /* STK_* */
.equ ST_NPARAM, 24
.equ ST_PARAMS, 32          /* slots, 1-based (slot 0 unused) */
.equ ST_PNAMES, 40          /* array of (ptr,len) per parameter */
.equ ST_RS, 48              /* result ROWSET* */
.equ ST_POS, 56             /* next row to return */
.equ ST_NCOL, 64
.equ ST_NAMES, 72           /* array of (ptr,len) */
.equ ST_STATE, 80           /* 0 = fresh, 1 = ran, 2 = done */
.equ ST_CTX, 88             /* CTX (CTX_SIZE bytes) */
.equ ST_PRAGMA, 152         /* PRAGMA statement: name token */
.equ ST_PARG, 160           /* PRAGMA argument token */
.equ ST_PSCHEMA, 168
.equ ST_ROW, 176            /* the current row */
.equ ST_SQL, 184
.equ ST_SQLLEN, 192
.equ ST_NOLOCK, 200          /* phase T: BEGIN / COMMIT / ROLLBACK / SAVEPOINT / RELEASE: no statement SHARED lock */
.equ ST_SIZE, 208

.equ STK_SELECT, 1
.equ STK_PRAGMA, 2
.equ STK_WRITE, 3           /* anything that writes (D4) */
.equ STK_EMPTY, 4

// --- write statements (D4 part B): ST_SEL of an STK_WRITE statement is a WS* -----
.equ WS_KIND, 0             /* WSK_* */
.equ WS_OR, 8               /* OE_* of INSERT / UPDATE OR ..., REPLACE INTO = OE_REPLACE; 0 = none */
.equ WS_NAME, 16            /* target / object name */
.equ WS_NLEN, 24
.equ WS_ALIAS, 32           /* INSERT INTO t AS a / UPDATE t AS a / DELETE FROM t AS a */
.equ WS_ALEN, 40
.equ WS_COLS, 48            /* INSERT: LIST of TK* | 0; UPDATE / upsert: LIST of US* */
.equ WS_SEL, 56             /* INSERT: SEL* | 0 (DEFAULT VALUES); CREATE TABLE AS / VIEW: SEL* */
.equ WS_WHERE, 64
.equ WS_FROM, 72            /* UPDATE ... FROM: LIST of SRC* */
.equ WS_UPSERT, 80          /* LIST of UP* */
.equ WS_RET, 88             /* RETURNING: LIST of RC* */
.equ WS_WITH, 96            /* LIST of CTE* */
.equ WS_FLAGS, 104          /* WSF_* */
.equ WS_AUX, 112            /* TB* / IX* / TR* / BEGIN kind (K_DEFERRED...) / PRAGMA value token */
.equ WS_SPAN, 120           /* CREATE: the stored text from the name token on */
.equ WS_SLEN, 128
.equ WS_NAME2, 136          /* ALTER RENAME: new name; RENAME COLUMN: old; savepoint names */
.equ WS_N2LEN, 144
.equ WS_NAME3, 152          /* ALTER RENAME COLUMN: new name */
.equ WS_N3LEN, 160
.equ WS_DEF, 168            /* ALTER ADD COLUMN: the column definition text */
.equ WS_DEFLEN, 176
.equ WS_VCOLS, 184          /* CREATE VIEW name(cols): LIST of TK* */
.equ WS_PLAN, 192           /* executor's prepared state (Dml) */
.equ WS_NTOK, 200           /* PRAGMA: name token */
.equ WS_SIZE, 208

.equ WSF_IFEXISTS, 1        /* DROP ... IF EXISTS / CREATE ... IF NOT EXISTS */
.equ WSF_UNIQUE, 2
.equ WSF_TEMP, 4
.equ WSF_DEFAULTV, 8        /* INSERT ... DEFAULT VALUES */

.equ WSK_INSERT, 1
.equ WSK_UPDATE, 2
.equ WSK_DELETE, 3
.equ WSK_SELECT, 4          /* a SELECT inside a trigger body (WS_SEL) */
.equ WSK_CTABLE, 10
.equ WSK_CINDEX, 11
.equ WSK_CVIEW, 12
.equ WSK_CTRIGGER, 13
.equ WSK_DTABLE, 20
.equ WSK_DINDEX, 21
.equ WSK_DVIEW, 22
.equ WSK_DTRIGGER, 23
.equ WSK_RENAME, 30         /* ALTER TABLE t RENAME TO n */
.equ WSK_RENCOL, 31
.equ WSK_ADDCOL, 32
.equ WSK_DROPCOL, 33
.equ WSK_BEGIN, 40
.equ WSK_COMMIT, 41
.equ WSK_ROLLBACK, 42
.equ WSK_SAVEPOINT, 43
.equ WSK_RELEASE, 44
.equ WSK_ROLLBACKTO, 45
.equ WSK_PRAGMA, 50         /* PRAGMA x = v / PRAGMA x(v) as a setting */
.equ WSK_NOOP, 51           /* ANALYZE, REINDEX: accepted, nothing to do */

// SET item (US): UPDATE / DO UPDATE SET col = expr
.equ US_NAME, 0             /* column name */
.equ US_NLEN, 8
.equ US_EXPR, 16
.equ US_COL, 24             /* resolved column (-1 = rowid) */
.equ US_SIZE, 32

// upsert clause (UP)
.equ UP_TARGET, 0           /* LIST of expr (indexed terms) | 0 */
.equ UP_TWHERE, 8
.equ UP_SET, 16             /* LIST of US* | 0 = DO NOTHING */
.equ UP_WHERE, 24
.equ UP_IX, 32              /* resolved: IX* of the target, -1 = the rowid, 0 = no target */
.equ UP_SEL, 40             /* resolved: SEL (FROM target, excluded) the expressions see */
.equ UP_SIZE, 48

// write target (WT), Dml: one per table a statement writes
.equ WT_TB, 0
.equ WT_SEL, 8              /* pseudo SEL: FROM [the table]: binds table-level expressions */
.equ WT_SRC, 16             /* its SRC; SR_ROW = the row being checked */
.equ WT_NCOL, 24
.equ WT_CHECKS, 32          /* quad array (TB_CHECKS order): bound CHECK expressions */
.equ WT_GEN, 40             /* quad array per column: bound generated-column expression | 0 */
.equ WT_DFLT, 48            /* quad array per column: bound DEFAULT | 0 */
.equ WT_NIX, 56
.equ WT_IXS, 64             /* WT_NIX WIX records: newest index first, REPLACE ones last */
.equ WT_CUR, 72             /* table cursor */
.equ WT_ICUR, 80            /* index cursor */
.equ WT_TRIGS, 88           /* LIST of TR* on the table (Trigger), loaded once */
.equ WT_TLOADED, 96
.equ WT_FKS, 104            /* child side: LIST of FKI (Fkey) */
.equ WT_REFBY, 112          /* parent side: LIST of FKI */
.equ WT_FKLOADED, 120
.equ WT_TMP, 128            /* decode / record buffer: ncol + 2 slots */
.equ WT_NFLD, 136           /* fields in a table record */
.equ WT_SEQ, 144            /* AUTOINCREMENT: the register (largest rowid allocated / seen) */
.equ WT_SEQROW, 152         /* its row's rowid in sqlite_sequence (0 = none yet) */
.equ WT_SEQ0, 160           /* the value read from sqlite_sequence */
.equ WT_SEQLD, 168          /* 1 once read */
.equ WT_SIZE, 176

// per-index write info (WIX)
.equ WX_IX, 0
.equ WX_EXPRS, 8            /* quad array per field: bound expression (cid -2) | 0 */
.equ WX_WHERE, 16           /* bound partial-index WHERE | 0 */
.equ WX_KEY, 24             /* key slots (IX_NFIELD) */
.equ WX_TMP, 32             /* decode buffer */
.equ WX_SIZE, 40

// trigger (TR)
.equ TR_NAME, 0
.equ TR_NLEN, 8
.equ TR_TABLE, 16
.equ TR_TLEN, 24
.equ TR_TIME, 32            /* K_BEFORE / K_AFTER / K_INSTEAD */
.equ TR_EVENT, 40           /* K_INSERT / K_UPDATE / K_DELETE */
.equ TR_OF, 48              /* UPDATE OF: LIST of TK* | 0 */
.equ TR_WHEN, 56
.equ TR_BODY, 64            /* LIST of WS* */
.equ TR_SIZE, 72

// --- DB ---------------------------------------------------------------------------------
.equ DB_PAGER, 0
.equ DB_ERRMSG, 8
.equ DB_ERRCODE, 16
.equ DB_FKON, 24            /* PRAGMA foreign_keys */
.equ DB_CHANGES, 32         /* D4b: sqlite3_changes() */
.equ DB_TOTAL, 40           /* total_changes() */
.equ DB_LASTID, 48          /* last_insert_rowid() */
.equ DB_INTXN, 56           /* an explicit transaction (BEGIN / SAVEPOINT) is open */
.equ DB_SAVEPTS, 64         /* savepoint stack: heap block of DB_NSP names (ptr, len, kind) */
.equ DB_NSP, 72
.equ DB_RECTRIG, 80         /* PRAGMA recursive_triggers */
.equ DB_DEFERFK, 88         /* deferred foreign key violations (checked at COMMIT) */
.equ DB_LEGACY, 96          /* PRAGMA legacy_alter_table */
.equ DB_BUSYTO, 104         /* PRAGMA busy_timeout (ms) */
.equ DB_SYNC, 112           /* PRAGMA synchronous */
.equ DB_RW, 120             /* opened read-write */
.equ DB_JMODE, 128          /* PRAGMA journal_mode: 0 delete, 1 truncate, 2 persist, 3 memory, 5 off */
.equ DB_SIZE, 136
.equ DB_DEFAULT_BUSYTO, 60000 /* phase T: PDO calls sqlite3_busy_timeout(db, 60000) (PDO::ATTR_TIMEOUT 60 s) */

// --- keywords (TK_AUX of a T_ID; Lexer's table is in the same order) ----------
.equ K_ABORT, 1
.equ K_ACTION, 2
.equ K_ADD, 3
.equ K_AFTER, 4
.equ K_ALL, 5
.equ K_ALTER, 6
.equ K_ALWAYS, 7
.equ K_ANALYZE, 8
.equ K_AND, 9
.equ K_AS, 10
.equ K_ASC, 11
.equ K_ATTACH, 12
.equ K_AUTOINCREMENT, 13
.equ K_BEFORE, 14
.equ K_BEGIN, 15
.equ K_BETWEEN, 16
.equ K_BY, 17
.equ K_CASCADE, 18
.equ K_CASE, 19
.equ K_CAST, 20
.equ K_CHECK, 21
.equ K_COLLATE, 22
.equ K_COLUMN, 23
.equ K_COMMIT, 24
.equ K_CONFLICT, 25
.equ K_CONSTRAINT, 26
.equ K_CREATE, 27
.equ K_CROSS, 28
.equ K_CURRENT, 29
.equ K_CURRENT_DATE, 30
.equ K_CURRENT_TIME, 31
.equ K_CURRENT_TIMESTAMP, 32
.equ K_DATABASE, 33
.equ K_DEFAULT, 34
.equ K_DEFERRABLE, 35
.equ K_DEFERRED, 36
.equ K_DELETE, 37
.equ K_DESC, 38
.equ K_DETACH, 39
.equ K_DISTINCT, 40
.equ K_DO, 41
.equ K_DROP, 42
.equ K_EACH, 43
.equ K_ELSE, 44
.equ K_END, 45
.equ K_ESCAPE, 46
.equ K_EXCEPT, 47
.equ K_EXCLUDE, 48
.equ K_EXCLUSIVE, 49
.equ K_EXISTS, 50
.equ K_EXPLAIN, 51
.equ K_FAIL, 52
.equ K_FILTER, 53
.equ K_FIRST, 54
.equ K_FOLLOWING, 55
.equ K_FOR, 56
.equ K_FOREIGN, 57
.equ K_FROM, 58
.equ K_FULL, 59
.equ K_GENERATED, 60
.equ K_GLOB, 61
.equ K_GROUP, 62
.equ K_GROUPS, 63
.equ K_HAVING, 64
.equ K_IF, 65
.equ K_IGNORE, 66
.equ K_IMMEDIATE, 67
.equ K_IN, 68
.equ K_INDEX, 69
.equ K_INDEXED, 70
.equ K_INITIALLY, 71
.equ K_INNER, 72
.equ K_INSERT, 73
.equ K_INSTEAD, 74
.equ K_INTERSECT, 75
.equ K_INTO, 76
.equ K_IS, 77
.equ K_ISNULL, 78
.equ K_JOIN, 79
.equ K_KEY, 80
.equ K_LAST, 81
.equ K_LEFT, 82
.equ K_LIKE, 83
.equ K_LIMIT, 84
.equ K_MATCH, 85
.equ K_MATERIALIZED, 86
.equ K_NATURAL, 87
.equ K_NO, 88
.equ K_NOT, 89
.equ K_NOTHING, 90
.equ K_NOTNULL, 91
.equ K_NULL, 92
.equ K_NULLS, 93
.equ K_OF, 94
.equ K_OFFSET, 95
.equ K_ON, 96
.equ K_OR, 97
.equ K_ORDER, 98
.equ K_OTHERS, 99
.equ K_OUTER, 100
.equ K_OVER, 101
.equ K_PARTITION, 102
.equ K_PLAN, 103
.equ K_PRAGMA, 104
.equ K_PRECEDING, 105
.equ K_PRIMARY, 106
.equ K_QUERY, 107
.equ K_RAISE, 108
.equ K_RANGE, 109
.equ K_RECURSIVE, 110
.equ K_REFERENCES, 111
.equ K_REGEXP, 112
.equ K_REINDEX, 113
.equ K_RELEASE, 114
.equ K_RENAME, 115
.equ K_REPLACE, 116
.equ K_RESTRICT, 117
.equ K_RETURNING, 118
.equ K_RIGHT, 119
.equ K_ROLLBACK, 120
.equ K_ROW, 121
.equ K_ROWS, 122
.equ K_SAVEPOINT, 123
.equ K_SELECT, 124
.equ K_SET, 125
.equ K_TABLE, 126
.equ K_TEMP, 127
.equ K_TEMPORARY, 128
.equ K_THEN, 129
.equ K_TIES, 130
.equ K_TO, 131
.equ K_TRANSACTION, 132
.equ K_TRIGGER, 133
.equ K_UNBOUNDED, 134
.equ K_UNION, 135
.equ K_UNIQUE, 136
.equ K_UPDATE, 137
.equ K_USING, 138
.equ K_VACUUM, 139
.equ K_VALUES, 140
.equ K_VIEW, 141
.equ K_VIRTUAL, 142
.equ K_WHEN, 143
.equ K_WHERE, 144
.equ K_WINDOW, 145
.equ K_WITH, 146
.equ K_WITHOUT, 147
.equ K_COUNT, 147

// --- per-thread SQL state (phase T) ---------------------------------------------
// One block per thread, reached through the thread context's TC_SQL slot
// (thread.inc): allocated from the heap by _sqlt_get (Os.<arch>.s) at the
// first engine entry point the thread calls (_sql_prepare, _sql_step,
// _sql_cli, the test hooks) and freed by _tc_exit_hook when the thread
// exits. Engine code reaches the fields with the SQLT / LDQ / STQ / LAQ
// macros (framework/include/arch/<arch>/sqlthread.inc). Every field was a
// global before phase T; the old symbol is in the comment.
.equ SQT_CTX,          0     /* _sql_ctx: CTX* errors go to */
.equ SQT_JMP,          8     /* _sql_jmp: sp, fp, pc of the catch point (24 bytes) */
.equ SQT_FALLBACK,     32    /* l_ctx_fallback: CTX_SIZE bytes (errors with no statement) */
.equ SQT_AP_DB,        96    /* Api: ap_db */
.equ SQT_AP_ST,        104   /* Api: ap_st */
.equ SQT_AP_SQL,       112   /* Api: ap_sql */
.equ SQT_AP_LEN,       120   /* Api: ap_len */
.equ SQT_GEN,          128   /* _sql_gen: run generation (subquery caches) */
.equ SQT_STMT,         136   /* _sql_stmt: the statement being run (Eval) */
.equ SQT_DB,           144   /* _sql_db: the current DB* */
.equ SQT_RV_TABLES,    152   /* Resolve: _rv_tables */
.equ SQT_RV_SCOPE,     160   /* Resolve: _rv_scope */
.equ SQT_RV_INAGG,     168   /* Resolve: _rv_inagg */
.equ SQT_RV_MASTER,    176   /* Resolve: _rv_master */
.equ SQT_PS_TOK,       184   /* Parser: _ps_tok (current token) */
.equ SQT_PS_PREV,      192   /* Parser: _ps_prev */
.equ SQT_PS_NPARAM,    200   /* Parser: _ps_nparam */
.equ SQT_PS_PNAMES,    208   /* Parser: _ps_pnames */
.equ SQT_PS_PRAGMA_ARG, 216  /* Parser: _ps_pragma_arg */
.equ SQT_PS_PRAGMA_SCHEMA, 224 /* Parser: _ps_pragma_schema */
.equ SQT_PS_PRAGMA_EQ, 232   /* Parser: _ps_pragma_eq */
.equ SQT_PS_TRIGGER,   240   /* Parser: _ps_trigger */
.equ SQT_PL_SEL,       248   /* Plan: pl_sel */
.equ SQT_PL_N,         256   /* Plan: pl_n */
.equ SQT_PL_SRCS,      264   /* Plan: pl_srcs */
.equ SQT_PL_TERMS,     272   /* Plan: pl_terms */
.equ SQT_PL_OB,        280   /* Plan: pl_ob */
.equ SQT_PL_NOB,       288   /* Plan: pl_nob */
.equ SQT_PL_WCTRL,     296   /* Plan: pl_wctrl */
.equ SQT_PL_FIXED,     304   /* Plan: pl_fixed */
.equ SQT_PL_ALL,       312   /* Plan: pl_all */
.equ SQT_PL_NROWEST,   320   /* Plan: pl_nrowest */
.equ SQT_PL_NCOL,      328   /* Plan: pl_ncol */
.equ SQT_PL_DISTINCT,  336   /* Plan: pl_distinct */
.equ SQT_PL_OBGRP,     344   /* Plan: pl_obgrp */
.equ SQT_DW_WTS,       352   /* Dml: _dw_wts */
.equ SQT_DW_OE,        360   /* Dml: _dw_oe */
.equ SQT_DW_FKIMM,     368   /* Dml: _dw_fkimm */
.equ SQT_DW_DEPTH,     376   /* Dml: _dw_depth */
.equ SQT_DW_RET,       384   /* Dml: _dw_ret */
.equ SQT_DW_RSEL,      392   /* Dml: _dw_rsel */
.equ SQT_DW_NCHG,      400   /* Dml: _dw_nchg */
.equ SQT_DW_ROWS_DONE, 408   /* Dml: _dw_rows_done */
.equ SQT_DW_TCHG,      416   /* Dml: _dw_tchg */
.equ SQT_DW_OUTER,     424   /* Dml: _dw_outer */
.equ SQT_DW_SETCOLS,   432   /* Trigger: _dw_setcols */
.equ SQT_DW_CUROE,     440   /* Trigger: _dw_curoe */
.equ SQT_TG_ACTIVE,    448   /* Trigger: tg_active */
.equ SQT_TG_IGNORE,    456   /* Trigger: tg_ignore */
.equ SQT_TX_SP,        464   /* Txn: tx_sp (initially -1) */
.equ SQT_TX_AUTO,      472   /* Txn: tx_auto */
.equ SQT_TX_DDL,       480   /* Txn: tx_ddl */
.equ SQT_FPD_BUF,      488   /* FuncPrintf: fpd_buf (32 bytes) */
.equ SQT_FPD_Z,        520   /* FuncPrintf: fpd_z */
.equ SQT_FPD_N,        528   /* FuncPrintf: fpd_n */
.equ SQT_FPD_IDP,      536   /* FuncPrintf: fpd_idp */
.equ SQT_FPD_SIGN,     544   /* FuncPrintf: fpd_sign */
.equ SQT_FPD_SPEC,     552   /* FuncPrintf: fpd_spec */
.equ SQT_SIZE,         576
