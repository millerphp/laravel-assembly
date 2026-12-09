# Laravel/Assembly

A port of Laravel's request lifecycle to **hand-written assembly**, AArch64 and
x86-64, with a demo site built on it, including Laravel-style docs at `/docs` and
a live Blade showcase at `/blade`. It uses no PHP, no C and no `malloc`.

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
./artisan tinker --execute="array_sum([1, 2, 3])"   # evaluate one expression, print its JSON
DB_DATABASE=app.sqlite ./artisan db:sql file.sql   # run SQL on an existing .sqlite file (native engine)
./artisan db:dump [--all] [--check] file.sqlite       # print a database's schema and rows
./artisan migrate[:fresh|:rollback|:status] | db:seed # stubs until phase D7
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

## Configuration

`.env` (see `.env.example`) is read once at boot:

| Key | Default | |
|---|---|---|
| `APP_NAME`, `APP_ENV`, `APP_HOST`, `APP_PORT` | | as in Laravel; `serve` flags override host/port |
| `MEMORY_LIMIT` | `512M` | total memory for the process, like PHP's `memory_limit` (`-1` = unlimited); over it a request fails with PHP's "Allowed memory size of N bytes exhausted (tried to allocate M bytes)" (500 page), SQL with "out of memory" |
| `MEMORY_REQUEST_LIMIT` | `128M` | one request's memory, exactly PHP's `memory_limit` (`-1` = unlimited): over it that request fails with "Allowed memory size of N bytes exhausted …" while other threads carry on; SQLite's own memory isn't counted, as in PHP |
| `MEMORY_ITEM_MAX` | `16M` | the largest single allocation (one string, blob or buffer); SQL reports "string or blob too big" |
| `DB_CACHE_SIZE` | `-2000` | SQLite page cache per connection, as `PRAGMA cache_size` (negative = KiB, positive = pages); bigger transactions spill to the file as SQLite does |
| `MEMORY_DEBUG` | off | `1` prints memory statistics to stderr after each request / command |
| `MIN_THREADS` | `1` | `serve` runs a pool of real threads; it never shrinks below this |
| `TARGET_THREADS` | online CPUs | threads started at boot |
| `MAX_THREADS` | 4 × `TARGET_THREADS` | when every thread is busy and connections wait, the pool grows up to this |
| `THREADS` | | shorthand: `MIN = TARGET = MAX`; `THREADS=1` serves on one thread |
| `THREAD_IDLE_TIMEOUT` | `30` | seconds (or `500ms`) a burst thread may idle before it exits; after 10× it the pool shrinks to `MIN_THREADS` |
| `THREAD_DEBUG` | off | `1` logs thread start/exit to stderr |

Sizes take K, M or G suffixes. Memory is reserved once and committed on use;
what a large request used is given back to the OS afterwards. `MEMORY_LIMIT`
is shared by every server thread. SIGINT/SIGTERM stop the server gracefully
(in-flight requests finish).

## Layout (mirrors a Laravel app)

Files with instructions come in pairs, `Name.arm64.s` and `Name.x86_64.s`. Pure
data files (`Name.s`) are shared by every target.

```
framework/                     "Illuminate", in assembly
  include/laravel.inc          shared macros: Route_get/post/put/patch/delete, ROUTES_BEGIN, COLL_*
  include/session.inc          session record layout (shared)
  include/arch/<arch>/arch.inc FN/ENTER/LEAVE, LA/LDG/STG, LSTR, VIEW, WITH_LIT + calling convention
  include/os/<os>/os.inc       SECTION_* and BSS macros, socket constants
  Platform/<Os>.<arch>.s       the OS layer: Darwin names itself; Linux adds _start + raw syscalls;
                               _random_bytes (getrandom / arc4random_buf)
  include/{mem,thread,sql,sqlite}.inc  memory, thread-context and SQLite layouts (shared)
  Foundation/Kernel.*.s        main(), the HTTP request cycle, middleware pipeline, static files, request log
  Foundation/Threads.*.s       the server: burstable thread pool (MIN/TARGET/MAX_THREADS), graceful shutdown
  Foundation/Console.*.s       artisan-style commands (view:render, tinker, db:sql, db:dump, ...)
  Http/Request.*.s             request line, headers, Content-Length body, input(), cookie(), _method
  Http/Response.*.s            status/headers, Set-Cookie, echo + htmlspecialchars, JSON, redirect(), abort()
  Http/Middleware.*.s          PreventRequestsDuringMaintenance, RedirectTrailingSlash
  Routing/Router.*.s           {param} matching, method spoofing, 404/405, HEAD→GET, route:list
  Session/Store.*.s            in-memory sessions (256, LRU), flash data, StartSession, VerifyCsrfToken
  Validation/Validator.*.s     $request->validate(): required, max, min, email, in; redirect back
  Auth/Guard.*.s               the session guard: attempt/login/logout, auth(), @auth/@guest
  Translation/Translator.*.s   lang/<locale>.json: __(), trans(), trans_choice(), @lang, @choice, app()
  Translation/plurals.s        plural-rule locale lists (shared)
  View/Blade.*.s               Blade renderer: directives, layouts/sections/stacks, includes, scope
  View/Expression.*.s          PHP expression parser + evaluator ({{ }}, @if, @php, ...)
  View/Helpers.*.s             whitelisted PHP functions + Str:: helpers, $loop/$attributes/$slot methods
  View/Components.*.s          <x-...> components: tags, attribute bag, slots, @props/@aware
  View/Session.*.s             csrf_token(), old(), session(), $errors, @csrf @method @error @session
  View/directives.s            directive name -> handler table (shared)
  View/functions.s             PHP function name -> handler table (shared)
  View/ENGINE.md               internals: value model, ABI, the contract between these files
  include/view.inc             value types and memory layouts (shared)
  Support/Value.*.s            PHP values: arrays (ordered maps), ==/===/<=>, casts, json_encode
  Support/Json.*.s             json_decode (the translator's file reader)
  Support/{Str,Memory,Env}.*.s strings, per-request arena + memory-limit fatals, file I/O, .env loader
  Support/{Chunks,Heap}.*.s    the memory manager: budgets, 64 KiB chunk pool, persistent heap
  Support/Sync.*.s             mutexes (futex / os_unfair_lock), atomics, sleep, CPU count
  Support/Float.*.s            IEEE doubles with PHP's formatting, parsing and rounding
  Support/Libm.*.s             musl's libm, so float math matches PHP bit for bit
Database/Sqlite/*.*.s          a native SQLite: pager, b-trees, rollback journal, locks, and a SQL
  (under framework/)           engine (parser, planner, executor, functions incl. JSON1 and dates,
                               DDL, constraints, triggers) that reads and writes real .sqlite files
app/
  Http/Kernel.s                global middleware stack (shared)
  Http/Controllers/*.*.s       Home, Page, Post, Guestbook, Auth, Api, Docs
  Models/Post.*.s              Post::all() / where('slug')
  Models/GuestbookEntry.*.s    in-memory ring buffer (50 rows)
  Providers/AppServiceProvider.*.s
  View/components.s            class components: tag name -> asm handler (shared)
  View/Components/*.*.s        the handlers (Greeting)
database/
  schema.inc                   table shapes shared by models and data
  tables/{posts,guestbook_entries,users}.s   the "database": static rows + seed data (shared)
routes/web.s                   the routes (shared)
tests/smoke.sh                 black-box HTTP tests for any built binary
tests/diff.sh                  arm64 vs x86_64: same requests, byte-identical responses
tests/blade/                   Blade conformance: views/cases/, expected/ (from real Blade), state/, oracle/, run.sh
tests/db/                      SQLite conformance against PHP's PDO sqlite and the sqlite3 CLI: SQL,
                               storage, crash recovery, multi-threaded locking (run.sh)
tests/threads.sh               concurrency stress test of the threaded server, plus a benchmark
resources/views/**.blade.html  templates (re-read every request, so no rebuild needed)
lang/<locale>.json             translations (re-read every request)
public/                        static assets
```

The views get `$platform_os`, `$platform_arch` and `$platform_format` shared
automatically, next to `$app_name` and `$errors`.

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
`_request_input`, `_request_cookie`, `_request_header`, `_route_param`,
`_redirect`, `_abort`, `_response_status`, `_response_json`, `_response_header`,
`_echo*`, `_validate`, `_validation_error`, `_session_flash_cstr`,
`_auth_attempt`, `_auth_login`, `_auth_logout`, `_auth_id`.

## Sessions, CSRF, validation, auth

Routed web requests (everything but `/api`) get Laravel's `web` middleware:

- **Sessions** live in memory: 256 of them, the least recently used evicted,
  each with a 4 KiB data area (values longer than 2 KiB, or that don't fit,
  are not stored). The id is 40 random alphanumerics in the `laravel_session`
  cookie (`path=/; httponly; samesite=lax`), sent only when the browser doesn't
  have it yet. A session starts the first time a request needs one
  (`csrf_token()`, a flash, a login). Flash data lives for one more request.
- **CSRF:** `POST`/`PUT`/`PATCH`/`DELETE` need the session's token in the `_token`
  field or the `X-CSRF-TOKEN` header (compared in constant time), else 419.
- **Method spoofing:** a `POST` with `_method=PUT|PATCH|DELETE` is routed as that method.
- **Validation:** `_validate(rules)` checks `required`, `max:N`, `min:N`, `email`
  and `in:a,b` with Laravel's English messages; on failure it flashes the errors
  and the old input and answers `303` back (the `Referer` if it is this site, else
  the current path). Views read them with `$errors`, `@error` and `old()`.
- **Auth (demo):** one user in `database/tables/users.s` —
  `demo@example.com` / `password`, stored **in plain text** for the demo and
  compared in constant time. `GET /login`, `POST /login`, `POST /logout`; logging
  in or out regenerates the session id and CSRF token.

The guestbook uses the whole flow: validate, redirect back with errors and old
input, or store, flash `status` and `303` (Post/Redirect/Get).

## Blade support

The goal is a feature-for-feature Blade replica, checked byte for byte against
real Blade (`illuminate/view`): every template in `tests/blade/views/cases/` is
rendered by both, and `tests/blade/run.sh` diffs the results.

- **Echoes:** `{{ }}` (escaped), `{!! !!}`, `{{-- --}}`, `@{{`, `@@`, `@verbatim`.
- **Expressions:** a PHP subset: variables, `->` / `?->` / `[]`, string (with
  interpolation), int, bool, null and array literals, `(object)` and other casts,
  every operator with PHP 8 precedence (`??`, `?:`, `<=>`, `**`, `++`/`--`, …),
  assignment, `isset`/`empty`, and about 90 whitelisted functions (`count`,
  `implode`, `json_encode`, `number_format`, `sprintf`, `round`, `Str::limit`, `Str::slug`, …).
  Floats are PHP's: `1.5`/`1e3` literals and `(float)`, int overflow and inexact `/`
  give floats, echo uses precision 14 and `json_encode` the shortest round trip,
  comparisons, `round`/`floor`/`ceil`/`fmod`/`intdiv`, `number_format`,
  `sprintf('%.2f')`/`%e`/`%g`, `min`/`max` and `range` behave exactly as in PHP 8.5.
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
- **Forms, sessions, auth:** `@csrf`, `@method`, `@error`/`@enderror` (`$message`),
  `@session`/`@endsession` (`$value`), `@auth`/`@guest` (with `@else`,
  `@elseauth`, `@elseguest`), `csrf_token()`, `csrf_field()`, `method_field()`,
  `old()`, `session()` (`->get`, `->has`, `->token`), `auth()` (`->check`,
  `->guest`, `->id`, `->user`), and `$errors` (`has`, `first`, `get`, `all`, `any`,
  `count`, `isEmpty`, `isNotEmpty`).
- **Translations:** JSON files `lang/<locale>.json` (the directory is `LANG_PATH`,
  the locale `APP_LOCALE`, default `en`; `APP_FALLBACK_LOCALE` is optional):
  `__()`, `trans()`, `trans_choice()`, `@lang` (also the `@lang … @endlang`
  block), `@choice`, `app()->getLocale()`, `app('translator')->get/choice/has`.
  `:name`/`:Name`/`:NAME` replacements and pluralisation (`{0}`, `[2,9]`,
  `[10,*]`, `a|b`) follow `Translator` and `MessageSelector` exactly.
  `json_decode()` comes with it.

Dotted view names map to directories (`posts.show` →
`resources/views/posts/show.blade.html`). Error pages come from
`resources/views/errors/<code>.blade.html`. `/blade` shows most of the above
running, source next to output. Known differences from Blade:
`$attributes->filter()` (it needs closures); a missing view or component
renders nothing and logs to stderr instead of throwing;
translations are JSON-only (no `lang/<locale>/*.php` group files), plural rules
exist for Laravel's one- and two-form locales only (`en`, `de`, `fr`, `ja`, …), and
`:NAME`/`:Name` upper-case ASCII only. The full list is in `BLADE-PROGRESS.md`.

## Testing

```sh
make test                          # tests/smoke.sh + tests/blade/run.sh + tests/db/run.sh for this target
tests/threads.sh                   # thousands of concurrent requests, sessions, pool growth/shrink, shutdown
tests/diff.sh                      # arm64 and x86_64 must answer identically
make golden                        # re-render tests/blade/expected with real Blade and
                                   # tests/db/expected with PDO sqlite + illuminate/database (needs PHP, sqlite3)
```

On an x86 machine, run arm64 builds with qemu: `RUNNER=qemu-aarch64-static` for
`smoke.sh` and `run.sh`, `ARM_RUNNER=...` for `diff.sh`.

## Not implemented

The server answers each connection with `Connection: close` (no keep-alive)
and a 5 s read timeout. The SQLite engine exists, but the app doesn't use it
yet: `DB::`, the query builder, migrations and Eloquent are the next phases
(see `DB-PROGRESS.md`), so the guestbook and the sessions still live in memory
and reset on restart. Cookies are not encrypted (the session id is the cookie
value) and there is no `XSRF-TOKEN` cookie. Request headers are capped at
64 KiB; bodies and responses grow up to the memory limits. The SQLite engine
has no WAL mode, no `VACUUM` and no UTF-16 databases; the full list is in
`DB-PROGRESS.md`.
