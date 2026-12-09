-- D2 storage fixture: WITHOUT ROWID tables (index-style b-trees whose
-- interior cells hold full records), composite / DESC / NOCASE primary keys,
-- and secondary indexes on them (index columns + primary key columns).
PRAGMA auto_vacuum = NONE;  -- the Android sqlite3 build defaults to FULL
PRAGMA page_size = 512;
CREATE TABLE kv (k TEXT PRIMARY KEY, v) WITHOUT ROWID;
WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 1200)
INSERT INTO kv SELECT printf('key-%05d', (x * 613) % 1200), x * 2 FROM c;
CREATE TABLE comp (a TEXT COLLATE NOCASE, b INTEGER, c, PRIMARY KEY (a, b DESC)) WITHOUT ROWID;
WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 900)
INSERT INTO comp SELECT CASE x % 3 WHEN 0 THEN 'alpha' WHEN 1 THEN 'Beta' ELSE 'gamma' END || (x % 50), x, printf('c%d', x % 7) FROM c;
CREATE INDEX comp_c ON comp (c);
CREATE TABLE wide (id INTEGER PRIMARY KEY, blob) WITHOUT ROWID;
INSERT INTO wide VALUES (1, zeroblob(2000)), (2, 'short'), (3, substr(replace(hex(zeroblob(700)), '00', 'wr'), 1, 700));
