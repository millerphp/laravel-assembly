-- D2 storage fixture: a database with freelist trunk and leaf pages (rows
-- deleted, a table and an index dropped; no auto_vacuum, no VACUUM).
PRAGMA auto_vacuum = NONE;  -- the Android sqlite3 build defaults to FULL
PRAGMA page_size = 1024;
CREATE TABLE keep (id INTEGER PRIMARY KEY, v TEXT);
CREATE TABLE gone (id INTEGER PRIMARY KEY, v TEXT);
WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 600)
INSERT INTO keep SELECT x, printf('keep-%d-%s', x, substr('................................................', 1, x % 40)) FROM c;
WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 3000)
INSERT INTO gone SELECT x, printf('gone-%d with a longer body to use more pages', x) FROM c;
CREATE INDEX keep_v ON keep (v);
CREATE INDEX gone_v ON gone (v);
DROP INDEX gone_v;
DROP TABLE gone;
DELETE FROM keep WHERE id % 3 = 0;
