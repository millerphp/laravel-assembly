# The Blade engine — internals

This is the contract between the files that make up the view layer. Every file
exists once per CPU (`.arm64.s`, `.x86_64.s`); both must implement exactly the
interfaces below. Registers are written in arm64 terms. x86-64 uses the
mapping in `framework/include/arch/x86_64/arch.inc`: args `x0..x5` → `rdi, rsi,
rdx, rcx, r8, r9`; results `x0, x1, x2` → `rax, rdx, rcx`.

Conformance is measured against real Blade: `tests/blade/run.sh` renders
`tests/blade/views/cases/*` and compares byte for byte with
`tests/blade/expected/*`, which `illuminate/view` produced (`make golden`).

| File | Role |
|---|---|
| `framework/include/view.inc` | shared constants: value types, slot/array/loop/var layouts |
| `framework/Support/Value.<arch>.s` | PHP value semantics: conversion, comparison, arithmetic, arrays, access, JSON |
| `framework/View/Expression.<arch>.s` | parses + evaluates PHP expressions and `@php` statements |
| `framework/View/Helpers.<arch>.s` | the whitelisted PHP functions, builtin objects (`$loop`) |
| `framework/View/functions.s` | shared data: function name → handler table |
| `framework/View/directives.s` | shared data: directive name → handler, block role |
| `framework/View/Blade.<arch>.s` | template renderer, directives, view-variable scope stack |
| `framework/View/Components.<arch>.s` | `<x-…>` component and slot tags, the attribute bag, `@props`, `@aware` |
| `framework/View/Session.<arch>.s` | `csrf_token()` `csrf_field()` `method_field()` `old()` `session()`, `$errors`, `@csrf` `@method` `@error` `@session` |
| `framework/Auth/Guard.<arch>.s` | `auth()`, `@auth` `@guest` `@elseauth` `@elseguest` (and the login itself) |
| `framework/Session/Store.<arch>.s`, `framework/include/session.inc` | the session store the two above read (see "Sessions, CSRF, validation, auth") |
| `framework/Translation/Translator.<arch>.s` | `__()` `trans()` `trans_choice()` `app()`, `@lang` `@endlang` `@choice` (see "Translations") |
| `framework/Translation/plurals.s` | shared data: the locale lists of the plural rules |
| `framework/Support/Json.<arch>.s` | `json_decode` (the translator's file reader, and the `json_decode()` helper) |
| `app/View/components.s` | shared data: class components (tag name → asm handler) |

## Values

A value is three words `(type, a, b)`, returned in `x0, x1, x2` and stored in
memory as a 24-byte **slot** `[type, a, b]`. Types (`view.inc`):

| type | a | b | PHP equivalent |
|---|---|---|---|
| `V_UNDEF` (-1) | | | undefined variable / missing key; behaves as null and is never stored |
| `V_NULL` | | | `null` |
| `V_BOOL` | 0/1 | | `bool` |
| `V_INT` | int64 | | `int` (there are no floats) |
| `V_STR` | ptr | len | `string`; bytes are immutable once created |
| `V_HTML` | ptr | len | `Illuminate\Support\HtmlString`: `{{ }}` does not escape it |
| `V_ARRAY` | ARR* | | `array`; with `ARRF_OBJECT` it is a `stdClass` |
| `V_TABLE` | collection | | a static model table (`COLL_*` in `laravel.inc`), iterable, countable |
| `V_ROW` | collection | row | one row of a table; `->field` / `['field']` read a column as `V_STR` |
| `V_OBJECT` | class id | instance | builtin objects: `OBJ_LOOP` (`$loop`, b = LOOP*), `OBJ_ATTRS` (`$attributes`, b = ARR*), `OBJ_SLOT` (`$slot`, b = CSLOT*), `OBJ_APPEND` (`prepends()`, b = slot*), `OBJ_ERRORS` (`$errors`), `OBJ_SESSION` (`session()`), `OBJ_AUTH` (`auth()`), `OBJ_APP` (`app()`), `OBJ_TRANSLATOR` (`app('translator')`, `trans()`); the last five have no instance (b = 0) and read global state |

All memory for values comes from the per-request arena (`_arena_alloc`).

### Arrays

Header (`ARR_*`, 48 bytes) + contiguous entries (`ENT_*`, 48 bytes: key slot,
value slot) in insertion order. Keys are `V_INT` or `V_STR`, normalised the
PHP way: decimal-integer strings (`"7"`, not `"07"`) become ints, bools become
0/1, null becomes `""`. Lookup is a linear scan. `ARR_NEXT` is the next key for
`$a[] = ...` (max int key + 1, at least 0).

**Copy-on-write.** PHP arrays are values. `ARR_OWNER` holds the address of the
one slot allowed to mutate the array in place. A write through slot `S` calls
`_arr_cow(S)`: if the array's owner is not `S`, the array is cloned, the clone's
owner becomes `S`, and the clone is stored into `S`. Whenever an array value is
*copied* (assigned to a variable, stored into another array, bound as a foreach
variable), the engine stores it with its owner cleared, so the next write from
either holder clones.

## Value.<arch>.s

| Function | Signature | Notes |
|---|---|---|
| `_val_to_str` | `(t,a,b) → (ptr,len)` | PHP string conversion: null/false → "", true → "1", ints decimal, arrays → "Array", ROW/TABLE → "", objects via `_obj_to_str` |
| `_val_truthy` | `(t,a,b) → bool` | "", "0", 0, null, false, empty array → false; objects and stdClass always true; TABLE by count |
| `_val_to_int` | `(t,a,b) → int` | `(int)` cast: leading-integer prefix of strings (`"42abc"` → 42, `" 7"` → 7), arrays → 0/1 |
| `_val_is_numeric` | `(ptr,len) → (ok, int)` | PHP numeric string, integers only: `[ws][+-]digits[ws]` |
| `_val_loose_eq` | `(t1,a1,b1,t2,a2,b2) → bool` | PHP 8 `==` |
| `_val_strict_eq` | `(t1,a1,b1,t2,a2,b2) → bool` | `===` (arrays: same pairs, same order, strict values) |
| `_val_compare` | `(t1,a1,b1,t2,a2,b2) → -1/0/1` | PHP 8 `<=>`; also drives `< <= > >=` |
| `_val_count` | `(t,a,b) → int` | arrays, tables; strings → byte length (an extension; PHP throws) |
| `_val_add` `_val_sub` `_val_mul` `_val_div` `_val_mod` `_val_pow` | `(t1,a1,b1,t2,a2,b2) → (t,a,b)` | ints; operands converted like PHP (numeric/leading-numeric strings, bools, null); `array + array` is a union; inexact `/`, `% 0`, `/ 0` set the error |
| `_val_concat` | `(t1,a1,b1,t2,a2,b2) → (V_STR,ptr,len)` | `.` |
| `_val_index` | `(t,a,b, kt,ka,kb) → (t,a,b)` | `$x[k]`: arrays; strings with int key → 1-byte string; TABLE + int → V_ROW; ROW + string → column; else `V_UNDEF` |
| `_val_prop` | `(t,a,b, name_ptr,name_len) → (t,a,b)` | `$x->name`: arrays/stdClass by string key; ROW → column; V_OBJECT → `_obj_prop`; else `V_UNDEF` |
| `_val_json` | `(t,a,b) → (ptr,len)` | `json_encode` with default flags: `/` → `\/`, non-ASCII → `\uXXXX` (surrogate pairs), control chars `\b \f \n \r \t \u00XX`; list arrays `[...]`, others and stdClass `{...}` (empty stdClass `{}`); ROW → object of its columns; TABLE → list of rows |
| `_arr_new` | `(cap) → ARR*` | |
| `_arr_norm_key` | `(t,a,b) → (t,a,b)` | |
| `_arr_find` | `(ARR*, kt,ka,kb) → slot* \| 0` | normalises the key |
| `_arr_slot` | `(ARR*, kt,ka,kb) → slot*` | find or append (value `V_NULL`); keeps `ARR_NEXT` |
| `_arr_push` | `(ARR*) → slot*` | append at `ARR_NEXT` |
| `_arr_clone` | `(ARR*) → ARR*` | shallow copy, owner 0 |
| `_arr_cow` | `(slot*) → ARR*` | see copy-on-write |
| `_val_set_error` | `(msg_cstr)` | sets `_val_error` (quad, nonzero = message cstr) if not already set |

`_val_error` (global quad) is cleared by Blade before each expression and
checked after it.

## Expression.<arch>.s

| Function | Signature | Notes |
|---|---|---|
| `_expr_eval` | `(ptr,len) → (t,a,b)` | one full expression (assignment and `and`/`or`/`xor` included). Never returns `V_UNDEF` (→ `V_NULL`). Trailing input is an error |
| `_expr_exec` | `(ptr,len)` | `@php` block: statements separated by `;` (empty ones allowed) |
| `_expr_assign` | `(lv_ptr,lv_len, t,a,b)` | store a value through an lvalue written in source form (`$v`, `$a['k']`, `$a[]`); used for `@foreach` targets |

Grammar (PHP 8 precedence, loosest first): `or` · `xor` · `and` ·
assignment `= += -= *= /= .= %= **= ??=` (right-assoc; lvalue = `$var` followed by
any `[expr]`, `[]`, `->name`) · `? :` and `?:` · `??` (right) · `||` · `&&` ·
`== != === !== <> <=>` · `< <= > >=` · `.` · `+ -` · `* / %` · unary `! - +`, prefix `++ --`
and casts `(int) (integer) (string) (bool) (boolean) (array) (object)` · `**`
(right) · postfix `[expr]`, `->name`, `?->name`, `->name(args)`, `++ --` on an
lvalue (prefix yields the new value, postfix the old; null++ is 1, null-- stays
null, bools are unchanged, numeric strings become ints) · primary:
`$var`, integer literal, `'…'` (escapes `\'` `\\`), `"…"` (escapes `\n \t \r \v
\e \f \0 \\ \$ \"`, interpolation of `$var`, `$var[…]`, `$var->name`, `{$expr}`),
`true false null` (any case), `[…]` and `array(…)` literals with `key => value`
and trailing comma, `( expr )`, `name(args)` and `Class::name(args)` calls,
constants `PHP_EOL PHP_INT_MAX STR_PAD_LEFT STR_PAD_RIGHT STR_PAD_BOTH`,
and the special forms `isset(a, …)` (true if every arg is neither undefined nor
null; never errors) and `empty(x)`.

Short-circuiting (`&& || and or ?? ?: ? :`) parses the untaken side with the
global skip flag `_expr_skip` raised: nothing is called, assigned or allocated,
results are `V_NULL`. Reading an undefined variable or key is `V_UNDEF`, not an
error (Laravel would throw; fixtures avoid it). Errors (syntax, unknown function,
inexact division, ...) set `_val_error` via `_val_set_error`; evaluation then
returns `V_NULL` as soon as practical.

Assignment copies: a stored `V_ARRAY` gets its owner cleared (copy-on-write).
`$x[] = v` and `$x['k'] = v` autovivify missing/null variables and keys into
empty arrays.

Variables are reached only through Blade's scope stack (`_var_find`,
`_var_slot`). Function calls go to `_call_function`, method calls to
`_call_method`, property reads to `_val_prop`.

## Helpers.<arch>.s + functions.s

| Function | Signature | Notes |
|---|---|---|
| `_call_function` | `(name_ptr,name_len, argv,argc) → (t,a,b)` | looks the name up case-insensitively in `_blade_functions` (functions.s). `argv` → `argc` consecutive slots. Unknown → error |
| `_call_method` | `(recv_slot*, name_ptr,name_len, argv,argc) → (t,a,b)` | methods on builtin objects |
| `_obj_prop` | `(t,a,b, name_ptr,name_len) → (t,a,b)` | properties of builtin objects |
| `_obj_to_str` | `(t,a,b) → (ptr,len)` | string conversion of builtin objects |

`functions.s` is shared data, one line per function, built with the
`BLADE_FUNCTION "name", handler` macro (laravel.inc); `Str::limit` is just the
name `"Str::limit"`. A handler is `(t,a,b) handler(argv, argc)`.

`$loop` (`OBJ_LOOP`, b = LOOP*): `index iteration remaining count first last
even odd depth parent` (parent → the enclosing loop object, or null).

Session-backed objects (methods in `h_methods`, handlers in `Session` /
`Guard`; their string form is `""`, they are always truthy):
- `$errors` (`OBJ_ERRORS`, a `ViewErrorBag` forwarding to its default bag):
  `has(key = null)` (null → `any()`), `any`, `first(key = null)` (`""` if none),
  `get(key)` and `all()` (lists), `count`, `isEmpty`, `isNotEmpty`,
  `getBag(name)` (the one bag). Shared into every view as `errors`.
- `session()` (`OBJ_SESSION`): `get(key, default)`, `has(key)`, `token()`.
- `auth()` / `auth(guard)` (`OBJ_AUTH`): `check`, `guest`, `id` (int or null),
  `user` (a `V_ROW` of `_User_table`: `->id ->name ->email`, or null),
  `guard(name)` (itself; there is one guard).

- `app()` (`OBJ_APP`): `getLocale`, `currentLocale`, `isLocale(l)`.
- `app('translator')` / `trans()` (`OBJ_TRANSLATOR`): `get(key, replace,
  locale)`, `choice(key, number, replace, locale)`, `has(key, locale)`,
  `getLocale`. Handlers in `Translation/Translator`.

Functions (functions.s): `csrf_token()` (`V_STR`; starts a session if needed),
`csrf_field()` / `method_field(m)` (`V_HTML`, Laravel's markup, `m` not
escaped), `old(key, default)` (`old()` → array of all old input),
`session(key, default)` / `session()`, `auth()`. Session values are strings,
copied into the arena when read.

## Blade.<arch>.s — scope

`_view_vars` is a stack of `VAR_SIZE` entries (name ptr, name len, value slot)
with `_view_var_count` and `_view_frame_base` (first entry of the current frame).

| Function | Signature | Notes |
|---|---|---|
| `_var_find` | `(name_ptr,len) → slot* \| 0` | newest binding of that name, any frame |
| `_var_slot` | `(name_ptr,len) → slot*` | binding in the *current* frame, created (`V_NULL`) if absent; assignments go here, so includes can't clobber their parent's variables |
| `_view_frame_push` | `() → saved` | starts a frame (include, component) |
| `_view_frame_pop` | `(saved)` | drops it |
| `_view_frame_push_isolated` | `() → (saved, saved_iso)` | a frame that sees only shared variables below it (`@each` items, components) |
| `_view_frame_pop_isolated` | `(saved, saved_iso)` | |
| `_view_share_mark` | `()` | the variables bound so far are `View::share()`d (visible in isolated frames); call after binding shared data |
| `_view_with` `_view_with_cstr` `_view_with_uint` `_view_with_collection` `_view_with_row` | unchanged | bind `V_STR`, `V_STR`, `V_INT`, `V_TABLE`, `V_ROW` |
| `_view_with_int` `_view_with_bool` | `(name_cstr, n)` | |
| `_view_with_value` | `(name_cstr, t,a,b)` | |

Rendering rules that match compiled Blade:
- each rendered view's output is `ltrim`med (`_response_ltrim_from`);
- a statement directive eats one newline after it (`_skip_nl`);
- `{{ e }}` escapes `_val_to_str(e)` unless it is `V_HTML`; `{!! e !!}` doesn't;
- `@foreach` keeps a LOOP chain (`_current_loop`), assigns targets with
  `_expr_assign`, binds `$loop` per iteration and restores the parent loop
  (or null) afterwards. Loop variables stay defined after the loop, as in PHP.

## Blade.<arch>.s — directives

`directives.s` lists every directive with `BLADE_DIRECTIVE "name", handler,
flags[, "raw-end"]` (laravel.inc). An entry is `DIR_SIZE` (32) bytes:
name cstr (lower case), handler, flags, raw-end cstr or 0. Flags are the
directive's *kind* in block structure, optionally conditional on arguments:

| kind | meaning | examples |
|---|---|---|
| `DK_OPEN` | opens a block | `@if @unless @isset @env @switch @foreach @forelse @for @while @once`, `@empty(x)` |
| `DK_CLOSE` | closes the innermost block | `@endif @endforeach @endswitch ...` |
| `DK_MID` | divides a block | `@else @elseif @case @default`, bare `@empty` |
| `DK_RAW` | contents are not Blade; skip to the raw-end string | `@verbatim`, `@php` without `(...)` |
| `DK_NONE` | statement | `@break @continue @class @json @include ...` |

`DF_IF_ARGS` / `DF_IF_NOARGS` make the kind apply only with / without `(...)`;
otherwise the alternative kind `(flags >> DF_ALT_SHIFT) & 7` applies
(`@empty(x)` opens, bare `@empty` is a MID; `@php(x)` is a statement).

**Parsing** (`_dir_parse(at, end) → entry | 0`, result in `_dir_tok`, `DT_*`):
Blade's rule — the `@` must not follow a word character (`a@b` is text; the
start of a view file counts as a boundary, found via `_view_file_of`), then the
longest `[A-Za-z0-9_]+` name, matched case-insensitively against the table.
Then `[ \t]*` and a balanced, quote-aware `(...)` are the arguments; without
parentheses the whitespace is left as text. Unknown names are text.
`DT_AFTER` is the first byte after the directive.

**Handlers** are `cursor handler(at, end)` with the directive in `_dir_tok`;
they return where rendering continues. A statement directive compiles to
`<?php ... ?>`, which swallows one newline: `_tok_next(end)` = `_skip_nl(DT_AFTER)`.
`@class`/`@style` compile to `attr="<?php ... ?>"` and don't. `@verbatim`
doesn't either.

**Block structure.** `_dir_find_end(ptr, end)` walks forward counting
OPEN/CLOSE depth (skipping `{{-- --}}`, `@@`, and RAW contents) and stops at
the next depth-0 MID or CLOSE; `_dir_skip_block` stops only at the CLOSE.

**Conditionals** keep no state: `_if_tail(cond, end)` either continues into
the body or scans for the first `@elseif` that holds / `@else` / the CLOSE.
An `@else`/`@elseif` reached while executing means the branch before it ran:
skip to the CLOSE. CLOSE directives of conditionals do nothing (`_bd_end`).

**Loops and `@switch`** live on the control stack `_ctl_stack` (`CT_*`
entries, `_ctl_top`). Each `_render` call owns the entries from `_ctl_base`
up (saved/restored around it, unwound at its end), so `@break` can't escape an
`@include`. An entry records the body start, `CT_CLOSE` (the directive that
ends one pass: `@endforeach`/`@endfor`/`@endwhile`, the bare `@empty` of a
`@forelse`, `@endswitch`) and `CT_AFTER` (where execution resumes after the
construct, newline already skipped).
- reaching an entry's `CT_CLOSE` (or `@continue`) calls `_ctl_advance`: next
  foreach element / for step + condition / while condition → jump back to
  `CT_BODY`, or `_ctl_pop_exit` → `CT_AFTER`.
- `@break` = `_ctl_pop_exit` of the innermost entry (loop or switch);
  `@continue` inside a switch acts as `@break` (PHP semantics).
- popping a foreach entry also pops its `$loop` (parent or null).
- `@forelse` with nothing to iterate jumps to after its `@empty` (`CT_EMPTY`);
  finishing normally jumps past `@endforelse`.
- `@switch` scans its depth-0 `@case`s in order (loose `==`), falling back to
  `@default`; text before the first `@case` never prints. A `@case`/`@default`
  reached while executing is a fallthrough (`_bd_case` does nothing).

**`@once`** is keyed by (FNV hash of the view path, offset in the file).
View files are cached per request in `_view_files` (`_view_load`), so an
included view keeps one address.

**`@json(x)`** mirrors Blade's naive `explode(',')`: without a comma it is
`json_encode(x)` + `JSON_HEX_TAG|APOS|AMP|QUOT` (`_json_hex`); with commas the
parts are re-joined into `json_encode(p0, p1, p2|512)` and evaluated.

`DF_IF_COMMA`: the directive has its first kind with a single argument and
the alternative kind when the arguments contain a top-level comma —
`@section('a')` opens a block, `@section('a', 'text')` is a statement (same
for `@push`, `@prepend`).

## Blade.<arch>.s — views, layouts, sections, stacks

**Rendering a view** (`_render_file(ptr, len)`, Blade's `View::render()`):
`_render_count++` (Factory::$renderCount), render the file, then — if the
file ran `@extends(expr)` — render the layout (Blade's compiled footer), then
`ltrim` everything this view produced; `_render_count--`. `_view(name)` is
the top level: it flushes sections, stacks and `@once` keys first.

- `@extends(expr)` compiles to nothing, so it does *not* eat its newline; it
  only stores its arguments in `_pending_ext` (saved/restored per view).
  Text outside sections in a child view is output, before the layout.
- The footer is `"\n" + render(layout)`. The `"\n"` disappears when the view
  ends in `?>` — when its last directive or echo ends exactly at the end of
  the file. `_render` records the end of the last tag it handled in
  `_last_tag_end` (`@extends` excluded).
- The layout is evaluated and rendered after the child, in a new frame (it
  sees the child's variables, including ones the child assigned).

**Output capture** (ob_start/ob_get_clean): `_cap_begin(name)` records
`_res_len`; `_cap_end()` cuts the bytes written since into an arena string and
truncates the body → `(name_ptr, name_len, content_ptr, content_len)` — four
results (x86: rax, rdx, rcx, r8).

**Sections** (`_sections_arr`, a PHP array name → string):
- `@section('n')` … `@endsection`/`@stop`: `extendSection`: if the section
  exists, the new content replaces the parent placeholder inside the existing
  content; else it is stored. So the child (rendered first) wins and its
  `@parent` gets the layout's content.
- `@section('n', expr)`: `extendSection(n, e(expr))` (Htmlable unescaped).
- `@show`: end + `yieldContent`. `@overwrite`: replace. `@append`: concatenate.
- `@parent`: echoes the placeholder `##parent-placeholder-<name>##` of the
  innermost open capture.
- `yieldContent`: the content with `@@parent` → `@parent` and its own
  placeholder removed. `@yield(n, default)`: the section, else `e(default)`.
- `@hasSection(n)` / `@sectionMissing(n)`: `!empty(trim(yieldContent(n)))`,
  an if-block closed by `@endif`.

**Stacks** (`_pushes_arr`, `_prepends_arr`: name → array(render count → string)):
pushes append to the entry for the current `_render_count`, prepends put new
content first. `@stack(n, default)` prints the prepend entries newest-first,
then the push entries in order; `default` (raw) if neither exists.
`@pushOnce`/`@prependOnce` use the `@once` keys (view file hash + offset of the
occurrence, or an explicit second-argument id); the *closing* directive
decides push vs prepend. `@pushIf(cond, n)` … `@endPushIf`.

**Includes**: arguments are evaluated as one PHP array literal (`_dir_args`
builds `"[" args "]"`). `@include(view, data)` / `@includeIf`: new frame,
the data array's string keys bound in it (`_include`). `@includeWhen(c, …)`,
`@includeUnless(c, …)`, `@includeFirst([views], data)`. `@each(view, items,
var, empty)`: an *isolated* frame per item with `$key` and `$var`; no items →
the `empty` view (isolated) or `"raw|text"`. A missing view renders nothing.
`@fragment` / `@endfragment` render in place.

## Components.<arch>.s — `<x-…>` tags

Blade compiles component tags *before* everything else; here `_render` stops
at every `<` and calls `_comp_tag(at, end) → cursor | 0` (0: not a tag, the
`<` is text). The rules mirror `ComponentTagCompiler`, `ManagesComponents`,
`ComponentAttributeBag` and `AnonymousComponent` (all in
`tests/blade/oracle/vendor/illuminate/view`).

**Scanning.** `_comp_tag_at(at, end) → TK_*` fills `_ctag` (kind, name after
`x-`/`x:`, raw attribute text, first byte after `>`). Opening tag: `<\s*x[-:]`
name `[\w\-:.]*`, then whitespace-separated attributes — `@class(…)`,
`@style(…)`, `{{ $attributes… }}`, `:$var`, `name[=value]` with `"…"`, `'…'`
or bare values — then `>` (`TK_OPEN`, not right after `/ = -`) or `/>`
(`TK_SELF`). `x-slot` / `x-slot:name` opening tags are `TK_SLOT` (a
self-closing slot is not a tag). `</x-slot…>` is `TK_SLOT_CLOSE`,
`</x-name>` `TK_CLOSE`. `_comp_find_close(body, end)` pairs nested tags by
depth (opening and slot tags +1, closing tags −1).

**Attributes.** `_comp_parse_attrs(ptr, len) → (list, count)` of `AT_*`
records: `AK_STATIC` (`a="…"`; `::a` is the static attribute `:a`),
`AK_BOUND` (`:a="expr"`, `:$a`, `{{ $attributes }}` → `attributes`),
`AK_BOOL` (bare `a` → `true`), `AK_CLASS`/`AK_STYLE` (`@class([…])` →
`Arr::toCssClasses`). Static values have their `{{ }}` (escaped) and
`{!! !!}` echoes evaluated. `_cm_build(list, count, params, all_bound)`
evaluates them **in the parent's scope** into two ARRs:
- *data*: camelCase keys (`data-x` → `dataX`), raw values;
- *bag*: original keys; bound values pass through
  `sanitizeComponentAttribute` (strings `e()`d, slots/HtmlString → their HTML).
  A bound `attributes` bag (`{{ $attributes }}` forwarding) is merged under
  ours: `parent->merge(ours, escape: false)`.

Anonymous components put every attribute in both. A class component's
constructor parameters (the registry's list) go to data only, the rest to the
bag only. `x-dynamic-component` takes its `component` attribute as the name
and sanitizes every remaining attribute (they become bound in Blade).

**Rendering** (`_comp_component`), in Blade's order:
1. resolve: `_blade_components` (class), else the anonymous view
   `components.<name>`, `components.<name>.index`, `components.<name>.<last>`;
   neither → `Blade: Unable to locate a class or view for component [name].`
   on stderr, nothing rendered;
2. build data and bag (parent scope);
3. push `{data, slots}` on `_comp_stack` (`startComponent`), render the body
   with `_render` and capture it: the trimmed output is the default slot
   (`CSLOT` record: contents, attribute ARR). `<x-slot>` tags met while doing
   so (`_comp_slot`) echo one `" "` into the body (from Blade's
   `" @slot(…) "`), render and capture their own contents (trimmed), and
   store an `OBJ_SLOT` in the innermost component's slots ARR. The slot name
   is `slot:<name>` (kebab → camel), else a `name` / `:name` attribute, else
   `slot`; its other attributes form the slot's bag;
4. pop the entry (`renderComponent`), push the data on `_comp_cur`, open an
   isolated frame (`_view_frame_push_isolated`: only shared variables show)
   and bind: anonymous → forwarded parent attributes, then every data entry;
   class → call `view_cstr handler(data ARR)` (it binds its public
   properties; 0 = don't render) and bind `componentName`; then always
   `attributes` (bag), `slot` (default), and each named slot;
5. `_render_file` the view (ltrimmed, may `@extends`), pop frame and
   `_comp_cur`.

The newline after an opening tag (start of the body), after `/>` and after a
closing `</x-…>` or `</x-slot>` is eaten (they compile to statements ending
in `?>`). `_last_tag_end` is set to the end of the tag.

**`@props([...])`** (`_bd_props`): prop names are the int-keyed values and
string keys, plus their kebab-case. For each bag entry: a prop sets
`$name ??= value` (in the current frame); others stay in the new bag, bound as
`$attributes`. Then string-keyed defaults: `$key ??= default`. Finally any
variable named like a remaining attribute becomes undefined (`V_UNDEF`).

**`@aware([...])`** (`_bd_aware`): `name => default` or `name`; the value
is `_cm_consume(name)`: the data of the components whose views are rendering
(`_comp_cur`, innermost first), then of those still collecting their bodies
(`_comp_stack`, innermost first), else the default.

**The bag** (`OBJ_ATTRS`, methods in `Helpers`' `h_methods`, handlers here):
`merge(defaults, escape = true)` — defaults are `e()`d (not null/bool/
Htmlable/`prepends()`), `class`, `style` and keys whose default is a
`prepends()` value are joined `implode(' ', array_unique(array_filter([default,
value])))` (styles `;`-finished), others override; result order is
`array_merge(defaults, joined + others)`. `class(list)`/`style(list)` =
`merge([class => toCssClasses(list)])`. `only`, `except`, `whereStartsWith`
(`thatStartWith`), `whereDoesntStartWith`, `has(...)`, `hasAny(...)`,
`get(key, default)`, `first`, `prepends`, `isEmpty`, `isNotEmpty`, `toHtml`,
`all`/`getAttributes`, `$attributes['key']` (`_val_index`). String form
(`_attrs_to_str`): ` key="value"` for each entry, value `trim`med with `"` →
`\"`; `false`/null skipped; `true` → the key (`""` for `x-data` and
`wire:*`); the whole trimmed. Bags and slots are Htmlable: `{{ }}` and
`_echo_value_e` don't escape them (`_val_is_htmlable`).

**Slots** (`OBJ_SLOT`): `->attributes` (bag), `isEmpty()`, `isNotEmpty()`,
`toHtml()` (a plain string, so `{{ $slot->toHtml() }}` escapes); string form
= contents.

**Class components** (`app/View/components.s`, `BLADE_COMPONENT "tag",
handler, "param1,param2"` in `laravel.inc`) — e.g.
`app/View/Components/Greeting.<arch>.s`; its PHP twin lives in
`tests/blade/oracle/components.php` so the oracle renders the same thing.

## Session.<arch>.s, Guard.<arch>.s — directives

They compile like Blade, and keep their bookkeeping in view variables
(`_var_find` / `_var_slot`), exactly as the PHP Blade generates:

- `@csrf` → `echo csrf_field()`; `@method(m)` → `echo method_field(m)`
  (statements: they eat a newline).
- `@error(field)` (`DK_OPEN`, `_bd_error`): if `$errors->has(field)`:
  `if (isset($message)) $__messageOriginal = $message; $message =
  $errors->first(field);` then `_if_tail`. `@enderror` (`DK_CLOSE`) runs only
  when reached by executing: `unset($message)` (stores `V_UNDEF`), then `$message
  = $__messageOriginal` if that is set — it is never unset, as in Blade. With
  `@else`, a taken `@error` branch skips the `@enderror` code (Blade compiles
  it inside the `else`).
- `@session(key)` / `@endsession`: the same with `$value` and the array
  `$__sessionPrevious` (push; `array_pop` on end, unset when empty).
- `@auth` / `@guest` (`DK_OPEN`, an optional guard name is ignored), closed by
  `@endauth` / `@endguest` (`_bd_end`). `@elseauth` / `@elseguest` are `DK_MID`
  entries with the handler `_bd_else_auth`; `_if_tail` recognises that handler
  and asks `_else_auth_cond()` (it reads the name in `_dir_tok`) whether the
  branch holds.

## Translations

`framework/Translation/Translator.<arch>.s` is `Illuminate\Translation\Translator`
with the JSON loader only. Lines are `<LANG_PATH>/<locale>.json` (`LANG_PATH`
defaults to `lang`; `tests/blade/run.sh` sets `tests/blade/lang`, like the
oracle), decoded with `_json_decode(…, assoc = 1)` into a PHP array and cached
per request (up to 4 locales; `_view_reset` tail-calls `_lang_reset`). The
locale is `APP_LOCALE` (`"en"` when unset or empty); `APP_FALLBACK_LOCALE`
(unset = none, as in the oracle) only matters to `choice()`. A locale
containing `/`, `\`, `..` or NUL has no file; invalid JSON is reported on
stderr (`_cm_report`) and treated as an empty file (Laravel throws).

| Function | Signature | Notes |
|---|---|---|
| `_lang_reset` | `()` | leaf; per request |
| `_lang_locale` | `() → (ptr, len)` | the current locale |
| `_lang_fallback` | `() → (ptr, len)` | ptr 0 when none |
| `_lang_table` | `(loc_ptr, loc_len) → ARR* \| 0` | the locale's decoded file (cached) |
| `_lang_line` | `(key_ptr, key_len, loc_ptr, loc_len) → (t,a,b)` | the line, `V_UNDEF` when missing or null |
| `_trans_get` | `(key_ptr, key_len, replace_ARR \| 0, loc_ptr \| 0, loc_len) → (ptr, len)` | `Translator::get`: a missing or falsy line gives the key (`$line ?: $key`), then `_trans_replace` |
| `_trans_replace` | `(ptr, len, replace_ARR \| 0) → (ptr, len)` | `makeReplacements`: for each `key => value` the patterns `:` + `Str::ucfirst(key)` → `ucfirst(value)`, `:` + `Str::upper(key)` → `upper(value)`, `:key` → value, later duplicates winning; then `strtr` — at each `:` the longest pattern, no rescanning. Case mapping is ASCII |
| `_trans_select` | `(ptr, len, num_slot*, loc_ptr \| 0, loc_len) → (ptr, len)` | `MessageSelector::choose`: the first `\|`-segment whose `{n}`/`[a,b]` condition (`/^\s*[\{\[]\s*([-?\d\|*,\.*]*)\s*[\}\]]/`) holds, trimmed; else the plural form (conditions stripped, *not* trimmed), the first segment when that form doesn't exist. Comparisons are PHP 8's (`_val_compare` against the condition strings), `*` is open-ended |
| `_plural_index` | `(loc_ptr \| 0, loc_len, num_slot*) → idx` | `getPluralIndex`: `abs()` of numeric values; locales in `_plural_rule1` → `n == 1 ? 0 : 1`, `_plural_rule2` → `n == 0 \|\| n == 1 ? 0 : 1`, anything else (incl. no locale) → 0 |

`trans_choice(key, number, replace, locale)` (`_fn_trans_choice`): countable
numbers are counted; the locale is `localeForChoice` — the given/current one if
its file has the key, else the fallback (possibly none, giving plural index 0:
that is why `trans_choice('Missing|Missings', 2)` is `"Missing"`); the line is
`get(key, [], locale)`; `replace['count'] ??= number` (on a copy). `__(null)`
is null, `trans(null)` the translator. `@lang(args)` / `@choice(args)` echo
`get(...)` / `choice(...)` **unescaped**; `@lang` without arguments or with a
first argument starting `[` is Blade's `startTranslation`: `_cap_begin`, and
`@endlang` echoes `get(trim(captured), replacements)`. All three are
statements (`_tok_next`), `DK_NONE` in the table.

**`_json_decode(ptr, len, assoc) → (t,a,b)`** (`Support/Json`): PHP's
`json_decode`: objects → arrays (assoc) or `ARRF_OBJECT` arrays; `null` on any
syntax error (control characters in strings, unpaired surrogates, trailing
input, depth > 512); `\uXXXX` → UTF-8. Integers only: a fraction, exponent or
an out-of-range integer sets the engine error and gives null. UTF-8 is not
validated. Its state is global (`_jd_st`); it is not reentrant.

## Sessions, CSRF, validation, auth

Not part of the view layer, but what it reads. `framework/include/session.inc`
has the layout.

**Store** (`framework/Session/Store.<arch>.s`): `_sessions` is `SESS_MAX`
(256) records of `SESS_SIZE` (4096) bytes: id, CSRF token (40 random
`[A-Za-z0-9]` each, from `_random_bytes`, rejection-sampled), LRU clock, user
id, and a data area of records `[kind u8, age u8, klen u16, vlen u16, key,
value]` (`SK_PUT`, `SK_FLASH`, `SK_ERROR`, `SK_OLD`). Session data never
points into the arena; a write that does not fit (key > 255, value > 2048, or
a full area) is refused. `_sess_cur` is the request's session or 0.

| Function | Signature | Notes |
|---|---|---|
| `_session_reset` | `()` | per request / `view:render` |
| `_StartSession` | `() → 0` | the `laravel_session` cookie's session, if it is in the table: age its flash data (records with age 1 are dropped, the rest get age 1), touch it |
| `_session_ensure` | `() → slot \| 0` | create the session if there is none (cookie queued) |
| `_session_finish` | `()` | `Set-Cookie` if the session is new or its id changed |
| `_session_token` | `() → (ptr, len)` | csrf token (ensures a session) |
| `_session_find` | `(kind, kptr, klen, from) → (vptr, vlen, next)` | first record at or after data offset `from` with that kind (`SK_ANY` = put or flash) and key (kptr 0 = any); `next` = offset after it, or -1. The value points into the session |
| `_session_put` | `(kind, kptr, klen, vptr, vlen) → ok` | copies; put/flash replace the key's put/flash value, old replaces, errors append |
| `_session_forget` | `(kind, kptr, klen)` | kptr 0 = every key of that kind |
| `_session_flash_cstr` | `(key_cstr, value_cstr) → ok` | |
| `_session_regenerate` / `_session_invalidate` | `()` | new id + token (keeping / dropping the data and user) |
| `_web_middleware` | `() → handled` | `_StartSession` + `_VerifyCsrfToken`, skipped for `/api`; the kernel runs it after a route matched |
| `_VerifyCsrfToken` | `() → handled` | non-reading methods need `_token` input or `X-CSRF-TOKEN` = the token (`_ct_eq`), else `_abort(419)` |
| `_ct_eq` | `(a, b, len) → bool` | constant time |
| `_ct_eq_slice` | `(secret, slen, given, glen) → bool` | time depends on `slen` only |
| `_session_fake` | `()` | `view:render`: a session whose id and token are the oracle's `TEST_CSRF_TOKEN`, seeded from `$BLADE_STATE` |

**Validator** (`framework/Validation/Validator.<arch>.s`): `_validate(rules)
→ ok` with `rules` = `.quad field_cstr, rules_cstr, …, 0`; on failure it has
already forgotten the previous errors and old input, flashed the new ones
(`_vd_flash_input`: every query/body field but the password ones) and
answered `303` via `_redirect_back` (same-origin `Referer` path, else the
current path; only `"/"` + printable ASCII, never `//` or `/\`).
`_validation_error(field, msg)` does the same for one message.

**Guard** (`framework/Auth/Guard.<arch>.s`): `_auth_attempt(email, len, pw,
len) → id | 0`, `_auth_login(id)` (regenerates), `_auth_logout()`
(invalidates), `_auth_id() → id | 0`, `_auth_user_row() → row | 0`.

**Fixture state.** `tests/blade/state/<case>.tsv` (optional) seeds both the
oracle (`tests/blade/oracle/session.php`) and `view:render` (`run.sh` sets
`BLADE_STATE`): lines `kind<TAB>key[<TAB>value]`, kind `error`, `old`,
`session`, `flash` or `user` (key = user id).

