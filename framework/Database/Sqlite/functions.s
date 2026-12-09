// ============================================================================
//  The SQL function table (shared data): name, arity (-1 = any), flags,
//  scalar handler, aggregate step / final, aggregate state bytes.
//  Contract: framework/View/ENGINE.md, "SQL engine" → "Function library";
//  macros and SF_* / SFF_* in sqlite.inc. Several entries may share a name
//  with different arities; an exact arity wins over -1. Names are lower-case.
//  Handlers live in framework/Database/Sqlite/Func*.<arch>.s (like/glob in
//  Mem.<arch>.s). Functions whose minimum arity is above what -1 says check
//  it themselves (_sqlu_wrong_args).
// ============================================================================
.include "laravel.inc"
.include "sqlite.inc"

SQL_FUNCTIONS_BEGIN
// --- core scalars (FuncCore) -------------------------------------------------
SQL_FUNCTION "abs", 1, SFF_DET, _sqlf_abs
SQL_FUNCTION "char", -1, SFF_DET, _sqlf_char
SQL_FUNCTION "coalesce", -1, SFF_DET|SFF_PASS, _sqlf_coalesce
SQL_FUNCTION "concat", -1, SFF_DET, _sqlf_concat
SQL_FUNCTION "concat_ws", -1, SFF_DET, _sqlf_concat_ws
SQL_FUNCTION "format", -1, SFF_DET, _sqlf_printf
SQL_FUNCTION "glob", 2, SFF_DET, _sqlf_glob
SQL_FUNCTION "hex", 1, SFF_DET, _sqlf_hex
SQL_FUNCTION "ifnull", 2, SFF_DET|SFF_PASS, _sqlf_coalesce
SQL_FUNCTION "iif", 3, SFF_DET|SFF_PASS, _sqlf_iif
SQL_FUNCTION "instr", 2, SFF_DET, _sqlf_instr
SQL_FUNCTION "length", 1, SFF_DET, _sqlf_length
SQL_FUNCTION "like", 2, SFF_DET, _sqlf_like
SQL_FUNCTION "like", 3, SFF_DET, _sqlf_like
SQL_FUNCTION "likelihood", 2, SFF_DET|SFF_PASS, _sqlf_likelihood
SQL_FUNCTION "likely", 1, SFF_DET|SFF_PASS, _sqlf_likely
SQL_FUNCTION "lower", 1, SFF_DET, _sqlf_lower
SQL_FUNCTION "ltrim", 1, SFF_DET, _sqlf_ltrim
SQL_FUNCTION "ltrim", 2, SFF_DET, _sqlf_ltrim
SQL_FUNCTION "max", -1, SFF_DET|SFF_COLL|SFF_PASS, _sqlf_max_scalar
SQL_FUNCTION "min", -1, SFF_DET|SFF_COLL|SFF_PASS, _sqlf_min_scalar
SQL_FUNCTION "nullif", 2, SFF_DET|SFF_COLL|SFF_PASS, _sqlf_nullif
SQL_FUNCTION "octet_length", 1, SFF_DET, _sqlf_octet_length
SQL_FUNCTION "printf", -1, SFF_DET, _sqlf_printf
SQL_FUNCTION "quote", 1, SFF_DET, _sqlf_quote
SQL_FUNCTION "random", 0, 0, _sqlf_random
SQL_FUNCTION "randomblob", 1, 0, _sqlf_randomblob
SQL_FUNCTION "replace", 3, SFF_DET, _sqlf_replace
SQL_FUNCTION "round", 1, SFF_DET, _sqlf_round
SQL_FUNCTION "round", 2, SFF_DET, _sqlf_round
SQL_FUNCTION "rtrim", 1, SFF_DET, _sqlf_rtrim
SQL_FUNCTION "rtrim", 2, SFF_DET, _sqlf_rtrim
SQL_FUNCTION "sign", 1, SFF_DET, _sqlf_sign
SQL_FUNCTION "sqlite_version", 0, SFF_DET, _sqlf_sqlite_version
SQL_FUNCTION "substr", 2, SFF_DET, _sqlf_substr
SQL_FUNCTION "substr", 3, SFF_DET, _sqlf_substr
SQL_FUNCTION "substring", 2, SFF_DET, _sqlf_substr
SQL_FUNCTION "substring", 3, SFF_DET, _sqlf_substr
SQL_FUNCTION "trim", 1, SFF_DET, _sqlf_trim
SQL_FUNCTION "trim", 2, SFF_DET, _sqlf_trim
SQL_FUNCTION "typeof", 1, SFF_DET, _sqlf_typeof
SQL_FUNCTION "unhex", 1, SFF_DET, _sqlf_unhex
SQL_FUNCTION "unhex", 2, SFF_DET, _sqlf_unhex
SQL_FUNCTION "unicode", 1, SFF_DET, _sqlf_unicode
SQL_FUNCTION "unlikely", 1, SFF_DET|SFF_PASS, _sqlf_likely
SQL_FUNCTION "upper", 1, SFF_DET, _sqlf_upper
SQL_FUNCTION "zeroblob", 1, SFF_DET, _sqlf_zeroblob
SQL_FUNCTION "changes", 0, 0, _sqlf_changes
SQL_FUNCTION "total_changes", 0, 0, _sqlf_total_changes
SQL_FUNCTION "last_insert_rowid", 0, 0, _sqlf_last_insert_rowid
// --- math (FuncMath; the transcendental ones call Support/Libm's _m_*) ------
SQL_FUNCTION "ceil", 1, SFF_DET, _sqlf_ceil
SQL_FUNCTION "ceiling", 1, SFF_DET, _sqlf_ceil
SQL_FUNCTION "floor", 1, SFF_DET, _sqlf_floor
SQL_FUNCTION "trunc", 1, SFF_DET, _sqlf_trunc
SQL_FUNCTION "ln", 1, SFF_DET, _sqlf_ln
SQL_FUNCTION "log", 1, SFF_DET, _sqlf_log10
SQL_FUNCTION "log10", 1, SFF_DET, _sqlf_log10
SQL_FUNCTION "log2", 1, SFF_DET, _sqlf_log2
SQL_FUNCTION "log", 2, SFF_DET, _sqlf_ln
SQL_FUNCTION "exp", 1, SFF_DET, _sqlf_exp
SQL_FUNCTION "pow", 2, SFF_DET, _sqlf_pow
SQL_FUNCTION "power", 2, SFF_DET, _sqlf_pow
SQL_FUNCTION "mod", 2, SFF_DET, _sqlf_mod
SQL_FUNCTION "acos", 1, SFF_DET, _sqlf_acos
SQL_FUNCTION "asin", 1, SFF_DET, _sqlf_asin
SQL_FUNCTION "atan", 1, SFF_DET, _sqlf_atan
SQL_FUNCTION "atan2", 2, SFF_DET, _sqlf_atan2
SQL_FUNCTION "cos", 1, SFF_DET, _sqlf_cos
SQL_FUNCTION "sin", 1, SFF_DET, _sqlf_sin
SQL_FUNCTION "tan", 1, SFF_DET, _sqlf_tan
SQL_FUNCTION "cosh", 1, SFF_DET, _sqlf_cosh
SQL_FUNCTION "sinh", 1, SFF_DET, _sqlf_sinh
SQL_FUNCTION "tanh", 1, SFF_DET, _sqlf_tanh
SQL_FUNCTION "acosh", 1, SFF_DET, _sqlf_acosh
SQL_FUNCTION "asinh", 1, SFF_DET, _sqlf_asinh
SQL_FUNCTION "atanh", 1, SFF_DET, _sqlf_atanh
SQL_FUNCTION "sqrt", 1, SFF_DET, _sqlf_sqrt
SQL_FUNCTION "radians", 1, SFF_DET, _sqlf_radians
SQL_FUNCTION "degrees", 1, SFF_DET, _sqlf_degrees
SQL_FUNCTION "pi", 0, SFF_DET, _sqlf_pi

// --- date and time (FuncDate); not SFF_DET: 'now' reads the statement clock -
SQL_FUNCTION "julianday", -1, 0, _sqlf_julianday
SQL_FUNCTION "unixepoch", -1, 0, _sqlf_unixepoch
SQL_FUNCTION "date", -1, 0, _sqlf_date
SQL_FUNCTION "time", -1, 0, _sqlf_time
SQL_FUNCTION "datetime", -1, 0, _sqlf_datetime
SQL_FUNCTION "strftime", -1, 0, _sqlf_strftime
SQL_FUNCTION "timediff", 2, 0, _sqlf_timediff
SQL_FUNCTION "current_date", 0, 0, _sqlf_current_date
SQL_FUNCTION "current_time", 0, 0, _sqlf_current_time
SQL_FUNCTION "current_timestamp", 0, 0, _sqlf_current_timestamp

// --- JSON (FuncJson): SQLite 3.45.2's json.c (JSON1) ----------------------
SQL_FUNCTION "json", 1, SFF_DET, _sqlf_json
SQL_FUNCTION "json_array", -1, SFF_DET|SFF_SUBTYPE, _sqlf_json_array
SQL_FUNCTION "json_array_length", 1, SFF_DET, _sqlf_json_array_length
SQL_FUNCTION "json_array_length", 2, SFF_DET, _sqlf_json_array_length
SQL_FUNCTION "json_error_position", 1, SFF_DET, _sqlf_json_error_position
SQL_FUNCTION "json_extract", -1, SFF_DET, _sqlf_json_extract
SQL_FUNCTION "->", 2, SFF_DET, _sqlf_json_ptr
SQL_FUNCTION "->>", 2, SFF_DET, _sqlf_json_ptr2
SQL_FUNCTION "json_insert", -1, SFF_DET|SFF_SUBTYPE, _sqlf_json_insert
SQL_FUNCTION "json_object", -1, SFF_DET|SFF_SUBTYPE, _sqlf_json_object
SQL_FUNCTION "json_patch", 2, SFF_DET, _sqlf_json_patch
SQL_FUNCTION "json_quote", 1, SFF_DET|SFF_SUBTYPE, _sqlf_json_quote
SQL_FUNCTION "json_remove", -1, SFF_DET, _sqlf_json_remove
SQL_FUNCTION "json_replace", -1, SFF_DET|SFF_SUBTYPE, _sqlf_json_replace
SQL_FUNCTION "json_set", -1, SFF_DET|SFF_SUBTYPE, _sqlf_json_set
SQL_FUNCTION "json_type", 1, SFF_DET, _sqlf_json_type
SQL_FUNCTION "json_type", 2, SFF_DET, _sqlf_json_type
SQL_FUNCTION "json_valid", 1, SFF_DET, _sqlf_json_valid
SQL_FUNCTION "json_valid", 2, SFF_DET, _sqlf_json_valid
SQL_FUNCTION "json_group_array", 1, SFF_DET|SFF_AGG|SFF_WINDOW|SFF_SUBTYPE, 0, _sqlf_json_group_array_step, _sqlf_json_group_array_final, 48
SQL_FUNCTION "json_group_object", 2, SFF_DET|SFF_AGG|SFF_WINDOW|SFF_SUBTYPE, 0, _sqlf_json_group_object_step, _sqlf_json_group_object_final, 48

// --- aggregates (FuncAgg) ---------------------------------------------------
SQL_FUNCTION "avg", 1, SFF_DET|SFF_AGG|SFF_WINDOW, 0, _sqlf_sum_step, _sqlf_avg_final, 48
SQL_FUNCTION "count", 0, SFF_DET|SFF_AGG|SFF_WINDOW, 0, _sqlf_count_step, _sqlf_count_final, 8
SQL_FUNCTION "count", 1, SFF_DET|SFF_AGG|SFF_WINDOW, 0, _sqlf_count_step, _sqlf_count_final, 8
SQL_FUNCTION "group_concat", 1, SFF_DET|SFF_AGG|SFF_WINDOW, 0, _sqlf_group_concat_step, _sqlf_group_concat_final, 32
SQL_FUNCTION "group_concat", 2, SFF_DET|SFF_AGG|SFF_WINDOW, 0, _sqlf_group_concat_step, _sqlf_group_concat_final, 32
SQL_FUNCTION "max", 1, SFF_DET|SFF_AGG|SFF_WINDOW|SFF_COLL|SFF_PASS, 0, _sqlf_max_step, _sqlf_minmax_final, 32
SQL_FUNCTION "min", 1, SFF_DET|SFF_AGG|SFF_WINDOW|SFF_COLL|SFF_PASS, 0, _sqlf_min_step, _sqlf_minmax_final, 32
SQL_FUNCTION "string_agg", 2, SFF_DET|SFF_AGG|SFF_WINDOW, 0, _sqlf_group_concat_step, _sqlf_group_concat_final, 32
SQL_FUNCTION "sum", 1, SFF_DET|SFF_AGG|SFF_WINDOW, 0, _sqlf_sum_step, _sqlf_sum_final, 48
SQL_FUNCTION "total", 1, SFF_DET|SFF_AGG|SFF_WINDOW, 0, _sqlf_sum_step, _sqlf_total_final, 48
SQL_FUNCTIONS_END

SQL_TVFS_BEGIN
SQL_TVF "json_each", 1, 2, _sqltvf_json_each, "key,value,type,atom,id,parent,fullkey,path"
SQL_TVF "json_tree", 1, 2, _sqltvf_json_tree, "key,value,type,atom,id,parent,fullkey,path"
SQL_TVFS_END
