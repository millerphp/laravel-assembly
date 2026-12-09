#!/bin/bash
# Cross-architecture parity: start the arm64 and x86_64 Linux builds side by
# side, send both the same requests, and require byte-identical responses
# (after masking the architecture name, the uptime/request counters and the
# random session ids / CSRF tokens).
# Also renders every Blade fixture and evaluates every tinker case line
# (tests/db/cases) with both binaries.
#
#   tests/diff.sh                      needs both bin/laravel-linux-* built
#   ARM_RUNNER=qemu-aarch64 tests/diff.sh   on an x86 host (default: qemu-aarch64 if found)
ulimit -c 0   # a crashing binary (esp. under qemu) must not leave core files in the repo
cd "$(dirname "$0")/.." || exit 1

ARM=bin/laravel-linux-arm64
X86=bin/laravel-linux-x86_64
for b in $ARM $X86; do [ -x $b ] || { echo "missing $b (make OS=linux ARCH=...)"; exit 1; }; done
host=$(uname -m)
if [ -z "${ARM_RUNNER+x}" ]; then
    case $host in aarch64|arm64) ARM_RUNNER= ;; *) ARM_RUNNER=$(command -v qemu-aarch64 || command -v qemu-aarch64-static) ;; esac
fi
if [ -z "${X86_RUNNER+x}" ]; then
    case $host in x86_64) X86_RUNNER= ;; *) X86_RUNNER=$(command -v qemu-x86_64 || command -v qemu-x86_64-static) ;; esac
fi

TMP=$(mktemp -d)
pids=()
cleanup() { for p in "${pids[@]}"; do kill "$p" 2>/dev/null; done; rm -rf "$TMP"; }
trap cleanup EXIT INT TERM

capture() {   # capture <outdir> <port>
    local out=$1 port=$2 n=0 B=127.0.0.1:$2
    mkdir -p "$out"
    req() { n=$((n + 1)); curl -s -i --path-as-is --max-time 10 "$@" > "$out/$(printf %03d $n)"; }
    for p in / /about /posts /posts/hello-world /posts/routing-with-macros /posts/blade-without-php \
             /posts/zero-allocations /posts/x /posts/ '/posts/?q=1' /hello/World /hello/%3Cscript%3E \
             /hello/a+b%2Fc /guestbook '/guestbook?signed=1' /api/posts /docs /css/app.css /js/docs.js \
             /favicon.svg /robots.txt /nope /a/b/c '/x?y' /docs/nope /docs/A /docs/../../etc/passwd //evil.com/ \
             $(ls resources/views/docs | sed 's/\.blade\.html$//; s#^#/docs/#'); do
        req "$B$p"
    done
    req -X POST "$B/posts"; req -X DELETE "$B/"; req -I "$B/about"; req -I "$B/css/app.css"
    req --data "name=&message=x" "$B/guestbook"
    req --data "name=$(printf 'n%.0s' {1..41})&message=x" "$B/guestbook"
    req --data "name=Al&message=" "$B/guestbook"
    req --data "name=%3Cb%3EAl&message=hi+there+%26+%22you%22" "$B/guestbook"
    for i in $(seq 55); do curl -s -o /dev/null --data "name=u$i&message=m$i" "$B/guestbook"; done
    req "$B/guestbook"
    printf 'garbage\r\n\r\n' | curl -s --max-time 5 telnet://$B > "$out/raw1" 2>/dev/null
}

serve() {     # serve <port> <runner> <bin>
    APP_PORT=$1 $2 $3 serve >/dev/null 2>&1 & pids+=($!)
    for _ in $(seq 100); do curl -s -o /dev/null 127.0.0.1:$1/ && return 0; sleep 0.1; done
    echo "server on :$1 did not start"; exit 1
}

base=$((19000 + $$ % 500))
serve $base "$ARM_RUNNER" $ARM; serve $((base + 1)) "$X86_RUNNER" $X86
capture "$TMP/arm" $base & c1=$!
capture "$TMP/x86" $((base + 1)) & c2=$!
wait $c1 $c2              # not a bare `wait`: that would also wait for the servers

# Blade fixtures through both binaries
for c in $(ls tests/blade/views/cases | sed 's/\.blade\.html$//'); do
    VIEW_PATH=tests/blade/views APP_NAME="Blade Test" APP_ENV=testing $ARM_RUNNER $ARM view:render cases.$c > "$TMP/arm/blade-$c" 2>&1
    VIEW_PATH=tests/blade/views APP_NAME="Blade Test" APP_ENV=testing $X86_RUNNER $X86 view:render cases.$c > "$TMP/x86/blade-$c" 2>&1
done

# tinker cases (tests/db/cases/*.php) through both binaries, one line per
# expression, each arch on its own fresh copy of the case's fixture DB
tests/db/fixtures/build.sh || exit 1
for f in tests/db/cases/*.php; do
    [ -f "$f" ] || continue
    c=$(basename "$f" .php)
    fx=$(sed -n 's#^[[:space:]]*//[[:space:]]*fixture:[[:space:]]*\([A-Za-z0-9_-]*\).*#\1#p' "$f" | head -1)
    cp "tests/db/fixtures/build/${fx:-blog}.sqlite" "$TMP/arm.sqlite"
    cp "tests/db/fixtures/build/${fx:-blog}.sqlite" "$TMP/x86.sqlite"
    sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e '/^$/d' -e '/^<?php/d' -e '/^\/\//d' -e '/^#/d' -e '/^--/d' "$f" |
    while IFS= read -r line; do
        TEST_NOW="2025-01-15 10:30:00" DB_CONNECTION=sqlite DB_DATABASE="$TMP/arm.sqlite" \
            $ARM_RUNNER $ARM tinker --execute="$line" < /dev/null >> "$TMP/arm/tinker-$c" 2>&1
        TEST_NOW="2025-01-15 10:30:00" DB_CONNECTION=sqlite DB_DATABASE="$TMP/x86.sqlite" \
            $X86_RUNNER $X86 tinker --execute="$line" < /dev/null >> "$TMP/x86/tinker-$c" 2>&1
    done
done

mask='s/arm64/ARCH/g; s/x86_64/ARCH/g; s/Content-Length: [0-9]*/Content-Length: N/; s/"uptime_seconds":[0-9]*/U/; s/"requests":[0-9]*/R/; s/<strong>[0-9]*<\/strong>/N/g; s/laravel_session=[A-Za-z0-9]*/laravel_session=SID/; s/name="_token" value="[A-Za-z0-9]*"/name="_token" value="TOKEN"/g; s/<meta name="csrf-token" content="[A-Za-z0-9]*"/<meta name="csrf-token" content="TOKEN"/g'
diffs=0 total=0
[ "$(ls "$TMP/arm" | wc -l)" -gt 50 ] || { echo "  captured too few responses — did both servers answer?"; exit 1; }
for f in "$TMP"/arm/*; do
    b=$(basename "$f"); total=$((total + 1))
    if ! cmp -s <(sed "$mask" "$f") <(sed "$mask" "$TMP/x86/$b"); then
        diffs=$((diffs + 1))
        echo "  ✗ $b: $(head -1 "$f" | tr -d '\r')"
        diff <(sed "$mask" "$f") <(sed "$mask" "$TMP/x86/$b") | head -6 | sed 's/^/      /'
    fi
done
echo "  arm64 vs x86_64: $((total - diffs))/$total responses identical"
[ $diffs -eq 0 ]
