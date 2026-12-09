#!/bin/sh
# The state of a database file as the real sqlite3 CLI sees it, for the btw:
# cases (tests/db/run.sh, our side; tests/db/oracle/btw.php, PDO's side):
# the schema rows (rootpage left out: b-tree shapes may differ), the row count
# of every table, a cksum of `.dump --preserve-rowids` (the contents, kept
# out of the golden because overflow values make it large), the header
# fields and integrity_check.
sq=${SQLITE3:-$(command -v sqlite3 2>/dev/null)}
[ -n "$sq" ] || sq=$HOME/Android/platform-tools/sqlite3
db=$1
"$sq" -batch "$db" "SELECT type || ' ' || name || ' ' || tbl_name || ' ' || sql FROM sqlite_schema ORDER BY rowid" 2>&1
for t in $("$sq" -batch "$db" "SELECT name FROM sqlite_schema WHERE type = 'table' ORDER BY name" 2>/dev/null); do
    printf 'count %s: ' "$t"
    "$sq" -batch "$db" "SELECT count(*) FROM \"$t\"" 2>&1
done
printf 'dump: '
"$sq" -batch "$db" '.dump --preserve-rowids' 2>&1 | cksum
for p in user_version application_id page_size integrity_check; do
    printf '%s: ' "$p"
    "$sq" -batch "$db" "PRAGMA $p" 2>&1
done
