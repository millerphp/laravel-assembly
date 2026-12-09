# tests/db/run.sh mt:interop — our writers hold RESERVED / EXCLUSIVE for a
# long time while other threads open and close connections to the same file
# (POSIX: closing any descriptor drops the process's locks — the inode table
# must defer those closes) and a sqlite3 CLI process writes concurrently.
# Every writer, ours or the CLI's, bumps the counter once and logs one row
# in the same transaction: counter = log rows, integrity_check ok.
@conn
PRAGMA busy_timeout = 60000
@setup
CREATE TABLE counter(id INTEGER PRIMARY KEY, n INTEGER NOT NULL)
INSERT INTO counter VALUES (1, 0)
CREATE TABLE log(id INTEGER PRIMARY KEY, who TEXT, k INTEGER)
@role 4
BEGIN IMMEDIATE
UPDATE counter SET n = n + 1
INSERT INTO log(who, k) VALUES ('t$T', $I)
WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 20000) SELECT count(*) FROM c
COMMIT
@role 60
!reopen
SELECT count(*) FROM log
