# Laravel/Assembly

A port of Laravel's request lifecycle to **hand-written AArch64 assembly** for
macOS on Apple Silicon, with a demo site built on it, including Laravel-style docs at `/docs`. It uses no PHP, no C and no
`malloc`. The only dependency is `libSystem`, for kernel calls (`socket`, `read`,
`open`, …), which macOS requires instead of raw syscalls.

```sh
./artisan serve            # http://127.0.0.1:8000  (--port=8080 --host=0.0.0.0)
./artisan route:list       # printed by the asm binary itself
./artisan down / up        # maintenance mode (503 via middleware)
./artisan about
```

Requirements: an Apple Silicon Mac with the Xcode Command Line Tools (`clang`, `make`).

## Layout (mirrors a Laravel app)

```
framework/                     "Illuminate", in assembly
  include/laravel.inc          macros: Route_get/Route_post, VIEW, WITH_LIT, FN/ENTER/LEAVE
  Foundation/Kernel.s          main(), socket server, middleware pipeline, static files, request log
  Http/Request.s               request line, headers, Content-Length body, input()
  Http/Response.s              status/headers, echo + htmlspecialchars, JSON, redirect(), abort()
  Http/Middleware.s            PreventRequestsDuringMaintenance, RedirectTrailingSlash
  Routing/Router.s             {param} matching, 404/405, HEAD→GET, route:list
  View/Blade.s                 Blade template engine
  Support/{Str,Memory,Env}.s   strings, per-request bump arena, file I/O, .env loader
app/
  Http/Kernel.s                global middleware stack
  Http/Controllers/*.s         Home, Page, Post, Guestbook, Api
  Models/Post.s                static "table" with Post::all() / where('slug')
  Models/GuestbookEntry.s      in-memory ring buffer (50 rows)
  Providers/AppServiceProvider.s
routes/web.s                   the routes
resources/views/**.blade.html  templates (re-read every request, so no rebuild needed)
public/                        static assets
```

## Routes

```asm
Route_get  "/posts/{slug}",   PostController,      show,   "posts.show"
Route_post "/guestbook",      GuestbookController, store,  "guestbook.store"
```

Each macro emits a 40-byte record (method, uri, handler, action, name) at assembly
time. Route parameters reach the action as `(ptr, len)` register pairs:
`show($slug)` gets the slug in `x0`/`x1`.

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

Helpers: `_view_with`, `_view_with_cstr`, `_view_with_uint`, `_view_with_collection`,
`_view_with_row`, `_request_input`, `_route_param`, `_redirect`, `_abort`,
`_response_status`, `_response_json`, `_echo*`.

## Blade support

`{{ }}` (escaped), `{!! !!}`, `{{-- --}}`, `@{{`, `@@`, `@extends`, `@section`
(block and inline), `@yield` (with default), `@include`, nested `@foreach` with
`$loop->iteration` / `$loop->index`, nested `@if` / `@else` / `@endif` with `!`,
`$model->field`, `count($x)`, `'literals'` and `@verbatim`. Dotted view names map to
directories (`posts.show` → `resources/views/posts/show.blade.html`). Error pages
come from `resources/views/errors/<code>.blade.html`.

## Not implemented

The server is single-threaded and serves one connection at a time, with a 5 s
read timeout and `Connection: close`. There is no database, sessions or CSRF. The
guestbook lives in memory and resets on restart. Requests are capped at 64 KiB
and responses at 2 MiB.
