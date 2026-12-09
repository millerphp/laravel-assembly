#!/bin/sh
# Build every tests/db/fixtures/<name>.sql into fixtures/build/<name>.sqlite
# with the real sqlite3 CLI (only when the .sql is newer). Both oracle and
# tests/db/run.sh call this; build/ is git-ignored.
#
#   SQLITE3=/path/to/sqlite3 tests/db/fixtures/build.sh
cd "$(dirname "$0")" || exit 1
if [ -z "$SQLITE3" ]; then
    SQLITE3=$(command -v sqlite3 2>/dev/null)
    [ -n "$SQLITE3" ] || SQLITE3=$HOME/Android/platform-tools/sqlite3
fi
mkdir -p build
for sql in *.sql; do
    db=build/${sql%.sql}.sqlite
    [ -f "$db" ] && [ "$db" -nt "$sql" ] && continue
    [ -x "$SQLITE3" ] || { echo "fixtures: sqlite3 not found (set SQLITE3=)" >&2; exit 1; }
    rm -f "$db"
    "$SQLITE3" -bail "$db" < "$sql" || { rm -f "$db"; echo "fixtures: $sql failed" >&2; exit 1; }
done
