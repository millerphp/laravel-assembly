-- D2 storage fixture: auto_vacuum = FULL (pointer-map pages; the header's
-- largest-root-page field is set), with deletes that shrink the file.
PRAGMA page_size = 1024;
PRAGMA auto_vacuum = FULL;
CREATE TABLE a (id INTEGER PRIMARY KEY, v TEXT, w);
WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 1500)
INSERT INTO a SELECT x, printf('auto-%05d', (x * 37) % 1500), CASE WHEN x % 50 = 0 THEN substr(replace(hex(zeroblob(x % 1200)), '00', 'pq'), 1, x % 1200) ELSE x END FROM c;
CREATE INDEX a_v ON a (v);
CREATE TABLE b (k TEXT PRIMARY KEY, n) WITHOUT ROWID;
INSERT INTO b SELECT v, id FROM a WHERE id % 5 = 0;
DELETE FROM a WHERE id % 4 = 1;
