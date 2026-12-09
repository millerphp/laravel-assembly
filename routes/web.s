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

Route_get  "/login",          AuthController,      create,  "login"
Route_post "/login",          AuthController,      store,   "login.store"
Route_post "/logout",         AuthController,      destroy, "logout"

Route_put    "/spoof",        PageController,      spoof,  "spoof.put"
Route_patch  "/spoof",        PageController,      spoof,  "spoof.patch"
Route_delete "/spoof",        PageController,      spoof,  "spoof.delete"

Route_get  "/blade",          PageController,      blade,     "blade"
Route_post "/blade",          PageController,      bladeForm, "blade.form"

Route_get  "/docs",           DocsController,      index,  "docs"
Route_get  "/docs/{page}",    DocsController,      show,   "docs.show"

Route_get  "/api/posts",      ApiController,       posts,  "api.posts"
Route_get  "/api/status",     ApiController,       status, "api.status"

ROUTES_END
