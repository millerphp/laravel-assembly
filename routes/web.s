// ============================================================================
//  routes/web.s — Web Routes
//
//  Here is where you can register web routes for your application.
//  Route parameters are handed to the controller action as (ptr, len) pairs.
// ============================================================================
.include "laravel.inc"

ROUTES_BEGIN

Route_get  "/",               HomeController,      index,  "home"
Route_get  "/about",          PageController,      about,  "about"
Route_get  "/hello/{name}",   PageController,      hello,  "hello"

Route_get  "/posts",          PostController,      index,  "posts.index"
Route_get  "/posts/{slug}",   PostController,      show,   "posts.show"

Route_get  "/guestbook",      GuestbookController, index,  "guestbook.index"
Route_post "/guestbook",      GuestbookController, store,  "guestbook.store"

Route_get  "/docs",           DocsController,      index,  "docs"
Route_get  "/docs/{page}",    DocsController,      show,   "docs.show"

Route_get  "/api/posts",      ApiController,       posts,  "api.posts"
Route_get  "/api/status",     ApiController,       status, "api.status"

ROUTES_END
