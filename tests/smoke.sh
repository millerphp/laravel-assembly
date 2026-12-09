#!/bin/sh
# Black-box HTTP test for a built binary. Starts the server, exercises every
# route and middleware, then stops it.
#
#   tests/smoke.sh                           the native build
#   OS=linux ARCH=arm64 RUNNER=qemu-aarch64 tests/smoke.sh
#   tests/smoke.sh bin/laravel-linux-x86_64 a specific binary
ulimit -c 0   # a crashing binary (esp. under qemu) must not leave core files in the repo
cd "$(dirname "$0")/.." || exit 1

BIN=${1:-$(make -s bin-path)}
PORT=${PORT:-18$(( $$ % 900 + 100 ))}
BASE="http://127.0.0.1:$PORT"
[ -x "$BIN" ] || { echo "no binary at $BIN (run make first)"; exit 1; }

pass=0 fail=0
ok()  { pass=$((pass + 1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  \033[31m✗\033[0m %s\n      %s\n' "$1" "$2"; }

LOG=$(mktemp)
APP_PORT=$PORT $RUNNER "$BIN" serve >"$LOG" 2>&1 &
PID=$!
cleanup() { kill "$PID" 2>/dev/null; wait "$PID" 2>/dev/null; rm -f storage/framework/down "$LOG"; }
trap cleanup EXIT INT TERM

i=0
until curl -s -o /dev/null "$BASE/api/status"; do
    i=$((i + 1)); [ $i -gt 50 ] && { echo "server did not start:"; cat "$LOG"; exit 1; }
    sleep 0.1
done

# expect <description> <status> <grep-pattern|-> <curl args...>
expect() {
    desc=$1 want=$2 pat=$3; shift 3
    out=$(curl -s -i --max-time 5 "$@")
    got=$(printf '%s' "$out" | head -1 | cut -d' ' -f2)
    if [ "$got" != "$want" ]; then bad "$desc" "status $got, wanted $want"; return; fi
    if [ "$pat" != "-" ] && ! printf '%s' "$out" | grep -q -- "$pat"; then
        bad "$desc" "response lacks: $pat"; return
    fi
    ok "$desc"
}
# expect_not <description> <status> <grep-pattern> <curl args...> — pattern absent
expect_not() {
    desc=$1 want=$2 pat=$3; shift 3
    out=$(curl -s -i --max-time 5 "$@")
    got=$(printf '%s' "$out" | head -1 | cut -d' ' -f2)
    if [ "$got" != "$want" ]; then bad "$desc" "status $got, wanted $want"; return; fi
    if printf '%s' "$out" | grep -q -- "$pat"; then bad "$desc" "response has: $pat"; return; fi
    ok "$desc"
}

echo "Smoke-testing $BIN on :$PORT"
expect "GET /"                         200 "Welcome"                     "$BASE/"
expect "layout shows the platform"     200 "served by a native"          "$BASE/"
expect "GET /about"                    200 "<h1"                         "$BASE/about"
expect "route param is escaped"        200 "Hello, &lt;b&gt;x&lt;/b&gt;" "$BASE/hello/%3Cb%3Ex%3C%2Fb%3E"
expect "GET /posts"                    200 "Routing with Assembler Macros" "$BASE/posts"
expect "GET /posts/{slug}"             200 "Zero mallocs per Request"    "$BASE/posts/zero-allocations"
expect "model data not re-rendered"    200 "{{ \$view }}"                "$BASE/posts/hello-world"
expect "unknown slug -> 404 view"      404 "Not Found"                   "$BASE/posts/nope"
expect "unknown route -> 404"          404 "-"                           "$BASE/nope"
expect "wrong method -> 405"           405 "-"                           -X POST "$BASE/posts"
expect "trailing slash -> 301"         301 "Location: /posts?a=1"        "$BASE/posts/?a=1"
expect "GET /docs redirects"           302 "Location: /docs/installation" "$BASE/docs"
expect "GET /docs/{page}"              200 "language-blade"              "$BASE/docs/blade"
expect "docs slug is whitelisted"      404 "-"                           "$BASE/docs/..%2Fwelcome"
expect "GET /blade showcase"            200 "Lots of posts"               "$BASE/blade"
expect "/blade: @push into the layout" 200 '<meta name="description" content="The Blade showcase">' "$BASE/blade"
expect "/blade: components + slots"    200 '<strong>Heads up:</strong>'  "$BASE/blade"
expect "/blade: lang/fr.json plurals"  200 "Beaucoup d&#039;articles"    "$BASE/blade"
expect "/blade: :Name replacement"     200 "Welcome, Ada! / Bienvenue, Ada !" "$BASE/blade"
expect "GET /api/posts"                200 '"count":4'                   "$BASE/api/posts"
expect "api content type"              200 "Content-Type: application/json" "$BASE/api/posts"
expect "GET /api/status"               200 '"os":'                       "$BASE/api/status"
expect "static file + mime"            200 "Content-Type: text/css"      "$BASE/css/app.css"
expect "static '..' is refused"        404 "-"                           --path-as-is "$BASE/css/../../.env.example"
expect "HEAD /"                        200 "Content-Length"              -I "$BASE/"

# --- sessions, CSRF, validation, auth (a curl cookie jar is the browser) ----
JAR=$(mktemp)
J="-b $JAR -c $JAR"
token() {   # the CSRF token from a page's @csrf field
    curl -s $J "$BASE$1" | sed -n 's/.*name="_token" value="\([A-Za-z0-9]*\)".*/\1/p' | head -1
}
long=$(printf 'x%.0s' $(seq 1 401))

expect     "POST without a session -> 419"   419 "Page Expired"                --data "name=a&message=b" "$BASE/guestbook"
expect_not "plain pages start no session"    200 "Set-Cookie"                  $J "$BASE/"
expect     "a form starts the session"       200 "Set-Cookie: laravel_session=[A-Za-z0-9]\{40\}; path=/; httponly; samesite=lax" $J "$BASE/guestbook"
expect_not "known session: no new cookie"    200 "Set-Cookie"                  $J "$BASE/guestbook"
T=$(token /guestbook)
[ ${#T} -eq 40 ] && ok "@csrf renders a 40-char token" || bad "@csrf renders a 40-char token" "got '$T'"
expect     "wrong CSRF token -> 419"         419 "Page Expired"                $J --data "_token=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&name=a&message=b" "$BASE/guestbook"
expect     "invalid post -> 303 back"        303 "Location: /guestbook"        $J -e "$BASE/guestbook" --data "_token=$T&name=+&message=$long&extra=%3Cold%3E" "$BASE/guestbook"
page=$(curl -s $J "$BASE/guestbook")
has()  { if printf '%s' "$page" | grep -q -- "$2"; then ok "$1"; else bad "$1" "page lacks: $2"; fi; }
hasnt(){ if printf '%s' "$page" | grep -q -- "$2"; then bad "$1" "page has: $2"; else ok "$1"; fi; }
has   "@error shows the required message"  '<p class="field-error">The name field is required.</p>'
has   "@error shows the max message"       "The message field must not be greater than 400 characters."
has   "old() refills the textarea"         ">$long</textarea>"
page=$(curl -s $J "$BASE/guestbook")
hasnt "errors are flashed for one request" "field is required"
expect     "X-CSRF-TOKEN header is accepted" 303 "Location: /guestbook"        $J -H "X-CSRF-TOKEN: $T" -e "http://evil.example/x" --data "name=%3Cb%3EBold%3C%2Fb%3E&message=" "$BASE/guestbook"
page=$(curl -s $J "$BASE/guestbook")
has   "foreign Referer -> back to the form, old input escaped" 'value="&lt;b&gt;Bold&lt;/b&gt;"'
expect     "valid post -> 303 (PRG)"         303 "Location: /guestbook"        $J --data "_token=$T&name=Smoke+Test&message=a%26b%3Cc%3E" "$BASE/guestbook"
page=$(curl -s $J "$BASE/guestbook")
has   "guestbook shows the entry escaped"  "a&amp;b&lt;c&gt;"
has   "flash 'status' is shown"            "Thanks for signing"
page=$(curl -s $J "$BASE/guestbook")
hasnt "flash is shown only once"           "Thanks for signing"

expect     "/blade form: invalid -> 303 back" 303 "Location: /blade"           $J -e "$BASE/blade" --data "_token=$T&name=Ada&email=nope&plan=enterprise" "$BASE/blade"
page=$(curl -s $J "$BASE/blade")
has   "/blade form: in: rule message"      "The selected plan is invalid."
has   "/blade form: email rule message"    "The email field must be a valid email address."
has   "/blade form: old() + @selected"     '<option value="enterprise" selected>'
expect     "/blade form: valid -> 303"       303 "Location: /blade#forms"      $J --data "_token=$T&name=Ada&email=ada%40example.com&plan=team" "$BASE/blade"
page=$(curl -s $J "$BASE/blade")
has   "/blade form: flashed status"        "Validation passed"

expect     "POST _method=PUT -> PUT route"   200 "Method: PUT"                 $J --data "_token=$T&_method=PUT" "$BASE/spoof"
expect     "_method=delete -> DELETE route"  200 "Method: DELETE"              $J --data "_token=$T&_method=delete" "$BASE/spoof"
expect     "spoofed PATCH still needs CSRF"  419 "-"                           $J --data "_method=PATCH" "$BASE/spoof"
expect     "POST without _method -> 405"     405 "-"                           $J --data "_token=$T" "$BASE/spoof"

expect     "GET /login"                      200 "demo@example.com"            $J "$BASE/login"
expect     "bad password -> 303 back"        303 "Location: /login"            $J -e "$BASE/login" --data "_token=$T&email=demo%40example.com&password=nope" "$BASE/login"
page=$(curl -s $J "$BASE/login")
has   "failed login error"                 "These credentials do not match our records."
has   "failed login keeps the email"       'value="demo@example.com"'
expect     "invalid email -> 303 back"       303 "Location: /login"            $J -e "$BASE/login" --data "_token=$T&email=not-an-email&password=" "$BASE/login"
page=$(curl -s $J "$BASE/login")
has   "email rule message"                 "The email field must be a valid email address."
has   "password required message"          "The password field is required."
hasnt "password is never flashed"          'name="password" value'
old_id=$(awk '$6 == "laravel_session" {print $7}' "$JAR")
expect     "login -> 303 + new session id"   303 "Set-Cookie: laravel_session=" $J --data "_token=$T&email=demo%40example.com&password=password" "$BASE/login"
new_id=$(awk '$6 == "laravel_session" {print $7}' "$JAR")
[ -n "$new_id" ] && [ "$new_id" != "$old_id" ] && ok "session id regenerated on login" || bad "session id regenerated on login" "$old_id -> $new_id"
expect     "@auth shows the user"            200 "Demo User"                   $J "$BASE/"
expect     "/login when signed in -> /"      302 "Location: /"                 $J "$BASE/login"
expect     "old session id is dead"          200 "Log in"                      -H "Cookie: laravel_session=$old_id" "$BASE/"
expect     "old CSRF token is dead"          419 "-"                           $J --data "_token=$T" "$BASE/logout"
T=$(token /)
expect     "logout -> 303"                   303 "Location: /"                 $J --data "_token=$T" "$BASE/logout"
expect     "@guest after logout"             200 'href="/login"'               $J "$BASE/"
expect_not "no user after logout"            200 "Demo User"                   $J "$BASE/"
rm -f "$JAR"

# A request line that is not HTTP at all
resp=$(printf 'garbage\r\n\r\n' | curl -s --max-time 5 telnet://127.0.0.1:$PORT 2>/dev/null | head -1)
case $resp in *" 400 "*) ok "malformed request -> 400" ;; *) bad "malformed request -> 400" "got: $resp" ;; esac

mkdir -p storage/framework && touch storage/framework/down
expect "maintenance mode -> 503"       503 "Service Unavailable"         "$BASE/"
rm -f storage/framework/down

if grep -q 'GET /posts' "$LOG"; then ok "request log written"; else bad "request log written" "$(tail -3 "$LOG")"; fi

echo
echo "  $pass passed, $fail failed"
[ "$fail" -eq 0 ]
