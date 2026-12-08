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
expect "GET /api/posts"                200 '"count":4'                   "$BASE/api/posts"
expect "api content type"              200 "Content-Type: application/json" "$BASE/api/posts"
expect "GET /api/status"               200 '"os":'                       "$BASE/api/status"
expect "static file + mime"            200 "Content-Type: text/css"      "$BASE/css/app.css"
expect "static '..' is refused"        404 "-"                           --path-as-is "$BASE/css/../../.env.example"
expect "HEAD /"                        200 "Content-Length"              -I "$BASE/"
expect "guestbook validation -> 422"   422 "The name field is required." --data "name=&message=hi" "$BASE/guestbook"
expect "guestbook store -> 303"        303 "Location: /guestbook?signed=1" --data "name=Smoke+Test&message=a%26b%3Cc%3E" "$BASE/guestbook"
expect "guestbook shows entry"         200 "a&amp;b&lt;c&gt;"            "$BASE/guestbook?signed=1"
expect "guestbook flash"               200 "Thanks for signing"          "$BASE/guestbook?signed=1"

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
