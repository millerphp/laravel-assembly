// ============================================================================
//  directives.s — the Blade directive table (shared by every target).
//
//  After an '@' the renderer reads the longest identifier, looks it up here
//  (case-insensitively, as PHP method names are) and calls the handler as
//      cursor handler(at_ptr, end)
//  with the parsed directive in _dir_tok. Names not listed are plain text.
//  The flags give the directive's role in block structure (DK_* in view.inc).
//  Contract: framework/View/ENGINE.md
// ============================================================================
.include "laravel.inc"

BLADE_DIRECTIVES_BEGIN
// conditionals
BLADE_DIRECTIVE "if",            _bd_if,          DK_OPEN
BLADE_DIRECTIVE "elseif",        _bd_else,        DK_MID
BLADE_DIRECTIVE "else",          _bd_else,        DK_MID
BLADE_DIRECTIVE "endif",         _bd_end,         DK_CLOSE
BLADE_DIRECTIVE "unless",        _bd_unless,      DK_OPEN
BLADE_DIRECTIVE "endunless",     _bd_end,         DK_CLOSE
BLADE_DIRECTIVE "isset",         _bd_isset,       DK_OPEN
BLADE_DIRECTIVE "endisset",      _bd_end,         DK_CLOSE
BLADE_DIRECTIVE "empty",         _bd_empty,       DK_OPEN|(DK_MID<<DF_ALT_SHIFT)|DF_IF_ARGS
BLADE_DIRECTIVE "endempty",      _bd_end,         DK_CLOSE
BLADE_DIRECTIVE "env",           _bd_env,         DK_OPEN
BLADE_DIRECTIVE "endenv",        _bd_end,         DK_CLOSE
BLADE_DIRECTIVE "production",    _bd_production,  DK_OPEN
BLADE_DIRECTIVE "endproduction", _bd_end,         DK_CLOSE
BLADE_DIRECTIVE "switch",        _bd_switch,      DK_OPEN
BLADE_DIRECTIVE "case",          _bd_case,        DK_MID
BLADE_DIRECTIVE "default",       _bd_case,        DK_MID
BLADE_DIRECTIVE "endswitch",     _bd_endswitch,   DK_CLOSE
// loops
BLADE_DIRECTIVE "foreach",       _bd_foreach,     DK_OPEN
BLADE_DIRECTIVE "endforeach",    _bd_loop_end,    DK_CLOSE
BLADE_DIRECTIVE "forelse",       _bd_forelse,     DK_OPEN
BLADE_DIRECTIVE "endforelse",    _bd_end,         DK_CLOSE
BLADE_DIRECTIVE "for",           _bd_for,         DK_OPEN
BLADE_DIRECTIVE "endfor",        _bd_loop_end,    DK_CLOSE
BLADE_DIRECTIVE "while",         _bd_while,       DK_OPEN
BLADE_DIRECTIVE "endwhile",      _bd_loop_end,    DK_CLOSE
BLADE_DIRECTIVE "break",         _bd_break,       DK_NONE
BLADE_DIRECTIVE "continue",      _bd_continue,    DK_NONE
// attributes and output
BLADE_DIRECTIVE "class",         _bd_class,       DK_NONE
BLADE_DIRECTIVE "style",         _bd_style,       DK_NONE
BLADE_DIRECTIVE "checked",       _bd_attr,        DK_NONE
BLADE_DIRECTIVE "selected",      _bd_attr,        DK_NONE
BLADE_DIRECTIVE "disabled",      _bd_attr,        DK_NONE
BLADE_DIRECTIVE "readonly",      _bd_attr,        DK_NONE
BLADE_DIRECTIVE "required",      _bd_attr,        DK_NONE
BLADE_DIRECTIVE "json",          _bd_json,        DK_NONE
BLADE_DIRECTIVE "once",          _bd_once,        DK_OPEN
BLADE_DIRECTIVE "endonce",       _bd_end,         DK_CLOSE
// raw blocks
BLADE_DIRECTIVE "php",           _bd_php,         DK_RAW|(DK_NONE<<DF_ALT_SHIFT)|DF_IF_NOARGS, "@endphp"
BLADE_DIRECTIVE "verbatim",      _bd_verbatim,    DK_RAW, "@endverbatim"
// layouts and sections
BLADE_DIRECTIVE "extends",       _bd_extends,     DK_NONE
BLADE_DIRECTIVE "section",       _bd_section,     DK_OPEN|(DK_NONE<<DF_ALT_SHIFT)|DF_IF_COMMA
BLADE_DIRECTIVE "endsection",    _bd_endsection,  DK_CLOSE
BLADE_DIRECTIVE "stop",          _bd_endsection,  DK_CLOSE
BLADE_DIRECTIVE "show",          _bd_show,        DK_CLOSE
BLADE_DIRECTIVE "append",        _bd_append,      DK_CLOSE
BLADE_DIRECTIVE "overwrite",     _bd_overwrite,   DK_CLOSE
BLADE_DIRECTIVE "parent",        _bd_parent,      DK_NONE
BLADE_DIRECTIVE "yield",         _bd_yield,       DK_NONE
BLADE_DIRECTIVE "hassection",    _bd_has_section, DK_OPEN
BLADE_DIRECTIVE "sectionmissing", _bd_section_missing, DK_OPEN
BLADE_DIRECTIVE "fragment",      _bd_end,         DK_OPEN
BLADE_DIRECTIVE "endfragment",   _bd_end,         DK_CLOSE
// stacks
BLADE_DIRECTIVE "stack",         _bd_stack,       DK_NONE
BLADE_DIRECTIVE "push",          _bd_push,        DK_OPEN|(DK_NONE<<DF_ALT_SHIFT)|DF_IF_COMMA
BLADE_DIRECTIVE "endpush",       _bd_endpush,     DK_CLOSE
BLADE_DIRECTIVE "prepend",       _bd_prepend,     DK_OPEN|(DK_NONE<<DF_ALT_SHIFT)|DF_IF_COMMA
BLADE_DIRECTIVE "endprepend",    _bd_endprepend,  DK_CLOSE
BLADE_DIRECTIVE "pushonce",      _bd_push_once,   DK_OPEN
BLADE_DIRECTIVE "endpushonce",   _bd_endpush,     DK_CLOSE
BLADE_DIRECTIVE "prependonce",   _bd_push_once,   DK_OPEN
BLADE_DIRECTIVE "endprependonce", _bd_endprepend, DK_CLOSE
BLADE_DIRECTIVE "pushif",        _bd_push_if,     DK_OPEN
BLADE_DIRECTIVE "endpushif",     _bd_endpush,     DK_CLOSE
// includes
BLADE_DIRECTIVE "include",       _bd_include,     DK_NONE
BLADE_DIRECTIVE "includeif",     _bd_include,     DK_NONE
BLADE_DIRECTIVE "includewhen",   _bd_include_when, DK_NONE
BLADE_DIRECTIVE "includeunless", _bd_include_unless, DK_NONE
BLADE_DIRECTIVE "includefirst",  _bd_include_first, DK_NONE
BLADE_DIRECTIVE "each",          _bd_each,        DK_NONE
// forms, sessions, auth (framework/View/Session.<arch>.s, framework/Auth/Guard.<arch>.s)
BLADE_DIRECTIVE "csrf",          _bd_csrf,        DK_NONE
BLADE_DIRECTIVE "method",        _bd_method,      DK_NONE
BLADE_DIRECTIVE "error",         _bd_error,       DK_OPEN
BLADE_DIRECTIVE "enderror",      _bd_enderror,    DK_CLOSE
BLADE_DIRECTIVE "session",       _bd_session,     DK_OPEN
BLADE_DIRECTIVE "endsession",    _bd_endsession,  DK_CLOSE
BLADE_DIRECTIVE "auth",          _bd_auth,        DK_OPEN
BLADE_DIRECTIVE "elseauth",      _bd_else_auth,   DK_MID
BLADE_DIRECTIVE "endauth",       _bd_end,         DK_CLOSE
BLADE_DIRECTIVE "guest",         _bd_guest,       DK_OPEN
BLADE_DIRECTIVE "elseguest",     _bd_else_auth,   DK_MID
BLADE_DIRECTIVE "endguest",      _bd_end,         DK_CLOSE
// translations (framework/Translation/Translator.<arch>.s); @lang without
// arguments or with [replacements] opens a capture that @endlang translates
BLADE_DIRECTIVE "lang",          _bd_lang,        DK_NONE
BLADE_DIRECTIVE "endlang",       _bd_endlang,     DK_NONE
BLADE_DIRECTIVE "choice",        _bd_choice,      DK_NONE
// components (framework/View/Components.<arch>.s)
BLADE_DIRECTIVE "props",         _bd_props,       DK_NONE
BLADE_DIRECTIVE "aware",         _bd_aware,       DK_NONE
BLADE_DIRECTIVES_END
