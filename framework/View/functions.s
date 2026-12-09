// ============================================================================
//  The PHP functions Blade templates may call: name → handler.
//  Shared by every target; the handlers are in Helpers.<arch>.s.
//  Lookup is case-insensitive (PHP function names are).
// ============================================================================
.include "laravel.inc"

BLADE_FUNCTIONS_BEGIN
    // types
    BLADE_FUNCTION "count", _bf_count
    BLADE_FUNCTION "sizeof", _bf_count
    BLADE_FUNCTION "is_null", _bf_is_null
    BLADE_FUNCTION "is_array", _bf_is_array
    BLADE_FUNCTION "is_string", _bf_is_string
    BLADE_FUNCTION "is_int", _bf_is_int
    BLADE_FUNCTION "is_integer", _bf_is_int
    BLADE_FUNCTION "is_bool", _bf_is_bool
    BLADE_FUNCTION "is_numeric", _bf_is_numeric
    BLADE_FUNCTION "intval", _bf_intval
    BLADE_FUNCTION "strval", _bf_strval
    BLADE_FUNCTION "boolval", _bf_boolval

    // arrays
    BLADE_FUNCTION "in_array", _bf_in_array
    BLADE_FUNCTION "array_key_exists", _bf_array_key_exists
    BLADE_FUNCTION "array_keys", _bf_array_keys
    BLADE_FUNCTION "array_values", _bf_array_values
    BLADE_FUNCTION "array_merge", _bf_array_merge
    BLADE_FUNCTION "array_slice", _bf_array_slice
    BLADE_FUNCTION "array_reverse", _bf_array_reverse
    BLADE_FUNCTION "array_filter", _bf_array_filter
    BLADE_FUNCTION "array_key_first", _bf_array_key_first
    BLADE_FUNCTION "array_key_last", _bf_array_key_last
    BLADE_FUNCTION "array_sum", _bf_array_sum
    BLADE_FUNCTION "range", _bf_range
    BLADE_FUNCTION "implode", _bf_implode
    BLADE_FUNCTION "join", _bf_implode
    BLADE_FUNCTION "explode", _bf_explode

    // strings
    BLADE_FUNCTION "strtoupper", _bf_strtoupper
    BLADE_FUNCTION "strtolower", _bf_strtolower
    BLADE_FUNCTION "ucfirst", _bf_ucfirst
    BLADE_FUNCTION "lcfirst", _bf_lcfirst
    BLADE_FUNCTION "ucwords", _bf_ucwords
    BLADE_FUNCTION "trim", _bf_trim
    BLADE_FUNCTION "ltrim", _bf_ltrim
    BLADE_FUNCTION "rtrim", _bf_rtrim
    BLADE_FUNCTION "str_repeat", _bf_str_repeat
    BLADE_FUNCTION "strlen", _bf_strlen
    BLADE_FUNCTION "substr", _bf_substr
    BLADE_FUNCTION "str_contains", _bf_str_contains
    BLADE_FUNCTION "str_starts_with", _bf_str_starts_with
    BLADE_FUNCTION "str_ends_with", _bf_str_ends_with
    BLADE_FUNCTION "str_replace", _bf_str_replace
    BLADE_FUNCTION "nl2br", _bf_nl2br
    BLADE_FUNCTION "e", _bf_e
    BLADE_FUNCTION "htmlspecialchars", _bf_htmlspecialchars
    BLADE_FUNCTION "json_encode", _bf_json_encode
    BLADE_FUNCTION "number_format", _bf_number_format
    BLADE_FUNCTION "max", _bf_max
    BLADE_FUNCTION "min", _bf_min
    BLADE_FUNCTION "abs", _bf_abs
    BLADE_FUNCTION "sprintf", _bf_sprintf
    BLADE_FUNCTION "str_pad", _bf_str_pad
    BLADE_FUNCTION "strrev", _bf_strrev

    // Illuminate\Support\Str
    BLADE_FUNCTION "Str::limit", _bf_str_limit
    BLADE_FUNCTION "Str::upper", _bf_strtoupper
    BLADE_FUNCTION "Str::lower", _bf_strtolower
    BLADE_FUNCTION "Str::title", _bf_str_title
    BLADE_FUNCTION "Str::slug", _bf_str_slug
    BLADE_FUNCTION "Str::plural", _bf_str_plural
    BLADE_FUNCTION "Str::length", _bf_str_length
    BLADE_FUNCTION "Str::contains", _bf_str_s_contains
    BLADE_FUNCTION "Str::startsWith", _bf_str_s_starts_with
    BLADE_FUNCTION "Str::endsWith", _bf_str_s_ends_with
    BLADE_FUNCTION "Str::ucfirst", _bf_ucfirst

    // sessions, forms, auth (framework/View/Session.<arch>.s, framework/Auth/Guard.<arch>.s)
    BLADE_FUNCTION "csrf_token", _fn_csrf_token
    BLADE_FUNCTION "csrf_field", _fn_csrf_field
    BLADE_FUNCTION "method_field", _fn_method_field
    BLADE_FUNCTION "old", _fn_old
    BLADE_FUNCTION "session", _fn_session
    BLADE_FUNCTION "auth", _fn_auth

    // translations, the application (framework/Translation/Translator.<arch>.s)
    BLADE_FUNCTION "__", _fn___
    BLADE_FUNCTION "trans", _fn_trans
    BLADE_FUNCTION "trans_choice", _fn_trans_choice
    BLADE_FUNCTION "app", _fn_app

    // framework/Support/Json.<arch>.s
    BLADE_FUNCTION "json_decode", _fn_json_decode
BLADE_FUNCTIONS_END
