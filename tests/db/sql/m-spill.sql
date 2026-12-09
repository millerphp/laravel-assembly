-- fixture: fresh
-- check: state
-- Phase M: PRAGMA cache_size and the dirty-page spill (transactions larger
-- than the cache: journal synced, pages written early, rollback / savepoint
-- rollback / commit still exact)
PRAGMA cache_size;
PRAGMA cache_size = 10;
PRAGMA cache_size;
PRAGMA cache_size = -64;
PRAGMA cache_size;
PRAGMA cache_size = 10;
CREATE TABLE t(id INTEGER PRIMARY KEY, a TEXT, b INT);
CREATE INDEX t_a ON t(a);
INSERT INTO t SELECT i, printf('%040d-%d', i * 7919 % 3001, i), i % 13 FROM (WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM c WHERE i < 1500) SELECT i FROM c);
BEGIN;
INSERT INTO t SELECT i, printf('%040d-%d', i * 7919 % 3001, i), i % 13 FROM (WITH RECURSIVE c(i) AS (SELECT 1501 UNION ALL SELECT i+1 FROM c WHERE i < 4000) SELECT i FROM c);
UPDATE t SET b = b + 100 WHERE id % 3 = 0;
SELECT count(*), sum(b), max(a) FROM t;
ROLLBACK;
SELECT count(*), sum(b), max(a) FROM t;
BEGIN;
UPDATE t SET a = a || '-u' WHERE id % 2 = 0;
SAVEPOINT s1;
INSERT INTO t SELECT i, printf('%040d', i), 0 FROM (WITH RECURSIVE c(i) AS (SELECT 5001 UNION ALL SELECT i+1 FROM c WHERE i < 7000) SELECT i FROM c);
DELETE FROM t WHERE id % 5 = 0;
SELECT count(*), sum(b) FROM t;
ROLLBACK TO s1;
SELECT count(*), sum(b), sum(length(a)) FROM t;
SAVEPOINT s2;
DELETE FROM t WHERE id > 1000;
RELEASE s2;
INSERT INTO t SELECT i, printf('%030d', i), 1 FROM (WITH RECURSIVE c(i) AS (SELECT 1001 UNION ALL SELECT i+1 FROM c WHERE i < 1600) SELECT i FROM c);
COMMIT;
SELECT count(*), sum(b), sum(length(a)), min(a), max(a) FROM t;
SELECT count(*) FROM t WHERE a > '0000000000000000000000000000000000001000';
