// ============================================================================
//  App\Models\Post — an Eloquent-ish model backed by a static table
//
//    Post::all()                    -> _Post_all
//    Post::where('slug', $s)->first() -> _Post_where_slug(ptr, len)
// ============================================================================
.include "laravel.inc"

.equ POST_FIELDS, 7
.equ F_SLUG, 1

FN _Post_all
    LA x0, _Post_table
    ret

// row _Post_where_slug(ptr, len) — 0 when not found
FN _Post_where_slug
    ENTER
    mov x19, x0
    mov x20, x1
    LA x21, _Post_table
    ldr x22, [x21, #COLL_COUNT]
    ldr x23, [x21, #COLL_ROWS]
1:  cbz x22, 8f
    mov x0, x19
    mov x1, x20
    ldr x2, [x23, #F_SLUG * 8]
    bl _slice_eq_cstr
    cbnz x0, 2f
    add x23, x23, #POST_FIELDS * 8
    sub x22, x22, #1
    b 1b
2:  mov x0, x23
    LEAVE
8:  mov x0, #0
    LEAVE

// ---------------------------------------------------------------------------
.section __TEXT,__cstring,cstring_literals
f_id:      .asciz "id"
f_slug:    .asciz "slug"
f_title:   .asciz "title"
f_author:  .asciz "author"
f_date:    .asciz "date"
f_excerpt: .asciz "excerpt"
f_body:    .asciz "body"

p1_id:     .asciz "1"
p1_slug:   .asciz "hello-world"
p1_title:  .asciz "Hello, World — from x0 to {{ $view }}"
p1_author: .asciz "Taylor Assembly"
p1_date:   .asciz "Dec 3, 2026"
p1_excerpt:.asciz "Every request you make to this site is parsed, routed and rendered by hand-written AArch64 assembly."
p1_body:   .asciz "<p>Every request you make to this site is parsed, routed and rendered by hand-written <strong>AArch64 assembly</strong>. There is no PHP interpreter here, no JIT, no runtime — just a Mach-O binary talking to the kernel through <code>libSystem</code>.</p><p>The title of this post even contains raw Blade syntax, <code>{{ $view }}</code>, to prove that model data is echoed as data and never re-compiled as a template.</p><h2>What happens on a request</h2><ol><li><code>accept()</code> hands the kernel a socket.</li><li><code>Request.s</code> reads headers and the body, honouring <code>Content-Length</code>.</li><li>The middleware pipeline runs.</li><li><code>Router.s</code> walks the route table built by the <code>Route_get</code> macro.</li><li>Your controller binds view data and calls <code>view()</code>.</li><li><code>Blade.s</code> resolves <code>@extends</code>, collects sections and renders.</li></ol>"

p2_id:     .asciz "2"
p2_slug:   .asciz "routing-with-macros"
p2_title:  .asciz "Routing with Assembler Macros"
p2_author: .asciz "Abigail Register"
p2_date:   .asciz "Nov 28, 2026"
p2_excerpt:.asciz "Route::get() becomes a macro that emits a 40-byte entry into the __DATA segment at assembly time."
p2_body:   .asciz "<p>In Laravel you write <code>Route::get('/posts/{slug}', [PostController::class, 'show'])</code>. Here you write:</p><pre><code>Route_get \"/posts/{slug}\", PostController, show, \"posts.show\"</code></pre><p>The macro emits the method, URI, handler address, action string and route name as a 40-byte record. The router walks this table, matching literal bytes and capturing <code>{params}</code> up to the next slash.</p><p>Captured parameters are passed straight into the action as <code>(ptr, len)</code> register pairs — <code>show($slug)</code> receives its slug in <code>x0</code> and <code>x1</code>. Dependency injection, the register way.</p><p>Run <code>./artisan route:list</code> to see the table printed by the binary itself.</p>"

p3_id:     .asciz "3"
p3_slug:   .asciz "blade-without-php"
p3_title:  .asciz "Blade, Without PHP"
p3_author: .asciz "Otwell Opcode"
p3_date:   .asciz "Nov 21, 2026"
p3_excerpt:.asciz "A Blade interpreter in under 1,000 lines of assembly: @extends, @section, @yield, @include, @foreach, @if and escaped echoes."
p3_body:   .asciz "<p>Real Blade compiles templates to PHP. With no PHP to compile to, <code>Blade.s</code> interprets templates directly, streaming output into the response buffer.</p><ul><li><code>{{ $x }}</code> is HTML-escaped exactly like <code>htmlspecialchars(ENT_QUOTES)</code>; <code>{!! $x !!}</code> is raw.</li><li><code>@extends</code> chains are resolved first; child <code>@section</code>s are collected, then the layout renders and <code>@yield</code> pulls them in.</li><li><code>@foreach</code> and <code>@if</code> find their closing directive with a nesting-aware scan, so blocks nest.</li><li><code>$loop-&gt;iteration</code> works, because of course it does.</li></ul><p>Templates are read from <code>resources/views</code> on every request, so editing a view needs no rebuild.</p>"

p4_id:     .asciz "4"
p4_slug:   .asciz "zero-allocations"
p4_title:  .asciz "Zero mallocs per Request"
p4_author: .asciz "Jeffrey Stack"
p4_date:   .asciz "Nov 14, 2026"
p4_excerpt:.asciz "A bump arena is reset after every request. The whole framework never calls malloc."
p4_body:   .asciz "<p>Each request gets an 8&nbsp;MiB bump arena that is simply rewound when the response is sent. URL-decoded input, loaded templates and formatted numbers all live there.</p><p>The response body is a 2&nbsp;MiB buffer in <code>__bss</code>. Headers are assembled into their own buffer, then both go out with <code>write()</code>. Every connection gets <code>Connection: close</code>.</p><p>Check the request log in your terminal: response times are measured with <code>clock_gettime_nsec_np</code>, and they are usually measured in microseconds.</p>"

// ---------------------------------------------------------------------------
.section __DATA,__const
.p2align 3
_post_fields:
    .quad f_id, f_slug, f_title, f_author, f_date, f_excerpt, f_body
_post_rows:
    .quad p1_id, p1_slug, p1_title, p1_author, p1_date, p1_excerpt, p1_body
    .quad p2_id, p2_slug, p2_title, p2_author, p2_date, p2_excerpt, p2_body
    .quad p3_id, p3_slug, p3_title, p3_author, p3_date, p3_excerpt, p3_body
    .quad p4_id, p4_slug, p4_title, p4_author, p4_date, p4_excerpt, p4_body

.globl _Post_table
_Post_table:
    .quad 4, POST_FIELDS, _post_fields, _post_rows
