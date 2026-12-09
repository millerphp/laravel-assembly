# tests/db/run.sh mt:locks — thread 0 holds a write transaction (RESERVED)
# for a long time while the other threads keep opening and closing
# connections to the same file. POSIX drops all of a process's locks on a
# file when any of its descriptors is closed: the inode table must defer
# those closes, so a sqlite3 CLI process (busy_timeout 0) trying
# BEGIN IMMEDIATE meanwhile must keep failing with "database is locked".
@setup
CREATE TABLE t(x)
@role 1
BEGIN IMMEDIATE
INSERT INTO t VALUES (1)
WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 2000000) SELECT count(*) FROM c
COMMIT
@role 40
!reopen
SELECT count(*) FROM t
@role 40
!reopen
