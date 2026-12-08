# Laravel/Assembly

A port of Laravel's request lifecycle to **hand-written assembly**, AArch64 and
x86-64, with a demo site built on it, including Laravel-style docs at `/docs`. It
uses no PHP, no C and no `malloc`.

| Target         | Binary                     | Kernel access                                  |
|----------------|----------------------------|------------------------------------------------|
| `darwin-arm64` | Mach-O, links `libSystem`  | libSystem (macOS requires it instead of raw syscalls) |
| `linux-arm64`  | static ELF, no libc        | raw `svc #0` syscalls                          |
| `linux-x86_64` | static ELF, no libc        | raw `syscall`                                  |

```sh
./artisan serve            # http://127.0.0.1:8000  (--port=8080 --host=0.0.0.0)
./artisan route:list       # printed by the asm binary itself
./artisan down / up        # maintenance mode (503 via middleware)
./artisan about
./artisan test             # build, then run tests/smoke.sh against the binary
bin/laravel-<os>-<arch> view:render welcome   # render one view to stdout (no server)
```

## Building

`make` builds for the machine you're on. Pass `OS` and `ARCH` to pick a target
(`artisan` reads the same variables):

```sh
make                          # native: bin/laravel-<os>-<arch>
make OS=linux ARCH=arm64      # cross: uses aarch64-linux-gnu-as / -ld
make OS=linux ARCH=x86_64     # cross: uses x86_64-linux-gnu-as / -ld
make OS=darwin ARCH=arm64     # on a Mac: clang
OS=linux ARCH=arm64 RUNNER=qemu-aarch64 ./artisan test   # run arm64 on an x86 box
```

Override tools with `CROSS=`, `AS=` or `LD=`. Requirements: on macOS, the Xcode
Command Line Tools; on Linux, GNU binutils and `make` (no C compiler, no libc).
On Linux the request log shows UTC, since there is no tz database without libc.

## Layout (mirrors a Laravel app)

Files with instructions come in pairs, `Name.arm64.s` and `Name.x86_64.s`. Pure
data files (`Name.s`) are shared by every target.

```
framework/                     "Illuminate", in assembly
  include/laravel.inc          shared macros: Route_get/Route_post, ROUTES_BEGIN, COLL_*
  include/arch/<arch>/arch.inc FN/ENTER/LEAVE, LA/LDG/STG, LSTR, VIEW, WITH_LIT + calling convention
  include/os/<os>/os.inc       SECTION_* and BSS macros, socket constants
  Platform/<Os>.<arch>.s       the OS layer: Darwin names itself; Linux adds _start + raw syscalls
  Foundation/Kernel.*.s        main(), socket server, middleware pipeline, static files, request log
  Http/Request.*.s             request line, headers, Content-Length body, input()
  Http/Response.*.s            status/headers, echo + htmlspecialchars, JSON, redirect(), abort()
  Http/Middleware.*.s          PreventRequestsDuringMaintenance, RedirectTrailingSlash
  Routing/Router.*.s           {param} matching, 404/405, HEAD→GET, route:list
  View/Blade.*.s               Blade renderer: directives, layouts/sections/stacks, includes, scope
  View/Expression.*.s          PHP expression parser + evaluator ({{ }}, @if, @php, ...)
  View/Helpers.*.s             whitelisted PHP functions + Str:: helpers, $loop/$attributes/$slot methods
  View/Components.*.s          <x-...> components: tags, attribute bag, slots, @props/@aware
  View/directives.s            directive name -> handler table (shared)
  View/functions.s             PHP function name -> handler table (shared)
  View/ENGINE.md               internals: value model, ABI, the contract between these files
  include/view.inc             value types and memory layouts (shared)
  Support/Value.*.s            PHP values: arrays (ordered maps), ==/===/<=>, casts, json_encode
  Support/{Str,Memory,Env}.*.s strings, per-request bump arena, file I/O, .env loader
app/
  Http/Kernel.s                global middleware stack (shared)
  Http/Controllers/*.*.s       Home, Page, Post, Guestbook, Api, Docs
  Models/Post.*.s              Post::all() / where('slug')
  Models/GuestbookEntry.*.s    in-memory ring buffer (50 rows)
  Providers/AppServiceProvider.*.s
  View/components.s            class components: tag name -> asm handler (shared)
  View/Components/*.*.s        the handlers (Greeting)
database/
  schema.inc                   table shapes shared by models and data
  tables/{posts,guestbook_entries}.s   the "database": static rows + seed data (shared)
routes/web.s                   the routes (shared)
tests/smoke.sh                 black-box HTTP tests for any built binary
tests/diff.sh                  arm64 vs x86_64: same requests, byte-identical responses
tests/blade/                   Blade conformance: cases/, expected/ (from real Blade), oracle/, run.sh
resources/views/**.blade.html  templates (re-read every request, so no rebuild needed)
public/                        static assets
```

The views get `$platform_os`, `$platform_arch` and `$platform_format` shared
automatically, next to `$app_name`.

## Routes

```asm
Route_get  "/posts/{slug}",   PostController,      show,   "posts.show"
Route_post "/guestbook",      GuestbookController, store,  "guestbook.store"
```

Each macro emits a 40-byte record (method, uri, handler, action, name) at assembly
time. Route parameters reach the action as `(ptr, len)` register pairs:
`show($slug)` gets the slug in `x0`/`x1` on arm64, `rdi`/`rsi` on x86-64.

## Controllers

```asm
FN _PostController_show
    ENTER
    bl _Post_where_slug          // Post::where('slug', $slug)->first()
    cbnz x0, 1f
    mov x0, #404
    bl _abort                    // ->firstOrFail()
    LEAVE
1:  mov x2, x0
    bl _Post_all
    mov x1, x0
    LSTR x0, "post"
    bl _view_with_row            // ->with('post', $post)
    VIEW "posts.show"            // return view('posts.show')
    LEAVE
```

Helpers: `_view_with`, `_view_with_cstr`, `_view_with_uint`, `_view_with_int`,
`_view_with_bool`, `_view_with_value`, `_view_with_collection`, `_view_with_row`,
`_request_input`, `_route_param`, `_redirect`, `_abort`, `_response_status`,
`_response_json`, `_echo*`.

## Blade support

The goal is a feature-for-feature Blade replica, checked byte for byte against
real Blade (`illuminate/view`): every template in `tests/blade/views/cases/` is
rendered by both, and `tests/blade/run.sh` diffs the results.

- **Echoes:** `{{ }}` (escaped), `{!! !!}`, `{{-- --}}`, `@{{`, `@@`, `@verbatim`.
- **Expressions:** a PHP subset: variables, `->` / `?->` / `[]`, string (with
  interpolation), int, bool, null and array literals, `(object)` and other casts,
  every operator with PHP 8 precedence (`??`, `?:`, `<=>`, `**`, `++`/`--`, …),
  assignment, `isset`/`empty`, and about 65 whitelisted functions (`count`,
  `implode`, `json_encode`, `number_format`, `sprintf`, `Str::limit`, `Str::slug`, …).
  Integers only: there are no floats.
- **Control flow:** `@if/@elseif/@else`, `@unless`, `@isset`, `@empty`, `@switch/@case`,
  `@for`, `@foreach` (with keys and `$loop`, including `parent`), `@forelse`,
  `@while`, `@break`/`@continue` (with conditions), `@php`/`@endphp`, `@php(...)`,
  `@env`, `@production`, `@once`.
- **Attributes:** `@class`, `@style`, `@checked`, `@selected`, `@disabled`,
  `@readonly`, `@required`, `@json`.
- **Layouts:** `@extends` (nested), `@section`/`@endsection`/`@show`/`@stop`/`@append`/`@overwrite`,
  `@parent`, `@yield` (with default), `@hasSection`, `@sectionMissing`, `@push`/`@prepend`/`@stack`,
  `@pushOnce`/`@prependOnce`/`@pushIf`, `@fragment`.
- **Includes:** `@include`, `@includeIf`, `@includeWhen`, `@includeUnless`,
  `@includeFirst` (with data arrays), and `@each`.
- **Components:** anonymous components from `resources/views/components/`
  (`<x-alert>`, `<x-form.input>`, `name/index`), `<x-dynamic-component>`, static,
  bound (`:attr`), boolean and escaped (`::attr`) attributes, `$attributes`
  (`merge`, `class`, `only`, `except`, `has`, `get`, `whereStartsWith`, …), default and
  named slots (`<x-slot:name>`), `@props`, `@aware`. Class components are asm
  functions registered in `app/View/components.s`.

Dotted view names map to directories (`posts.show` →
`resources/views/posts/show.blade.html`). Error pages come from
`resources/views/errors/<code>.blade.html`. Known differences from Blade:
`$attributes->filter()` (it needs closures), and a missing view or component
renders nothing and logs to stderr instead of throwing.

## Testing

```sh
make test                          # tests/smoke.sh + tests/blade/run.sh for this target
tests/diff.sh                      # arm64 and x86_64 must answer identically
make golden                        # re-render tests/blade/expected with real Blade (needs PHP)
```

On an x86 machine, run arm64 builds with qemu: `RUNNER=qemu-aarch64-static` for
`smoke.sh` and `run.sh`, `ARM_RUNNER=...` for `diff.sh`.

## Not implemented

The server is single-threaded and serves one connection at a time, with a 5 s
read timeout and `Connection: close`. There is no database, sessions or CSRF. The
guestbook lives in memory and resets on restart. Requests are capped at 64 KiB
and responses at 2 MiB.
