-- D2 storage fixture: 512-byte pages, enough rows for 3+ level table and
-- index b-trees (interior pages, interior index cells), multi-column, DESC
-- and NOCASE indexes, duplicate keys.
PRAGMA auto_vacuum = NONE;  -- the Android sqlite3 build defaults to FULL
PRAGMA page_size = 512;
CREATE TABLE people (id INTEGER PRIMARY KEY, name TEXT, grp INTEGER, score);
WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 1200)
INSERT INTO people SELECT x * 3,
  CASE x % 4 WHEN 0 THEN 'Name-' WHEN 1 THEN 'name-' WHEN 2 THEN 'NAME-' ELSE 'nAmE-' END || printf('%04d', (x * 7919) % 700),
  x % 17,
  CASE x % 5 WHEN 0 THEN NULL WHEN 1 THEN x * 1.25 WHEN 2 THEN -x WHEN 3 THEN 'str' || (x % 9) ELSE x END
FROM c;
CREATE INDEX people_name_nocase ON people (name COLLATE NOCASE);
CREATE INDEX people_grp_score ON people (grp DESC, score);
CREATE INDEX people_score_desc ON people (score DESC);
DELETE FROM people WHERE id % 7 = 0;
-- a rowid table three levels deep: wide rows, sparse 5-byte rowids
CREATE TABLE deep (id INTEGER PRIMARY KEY, t TEXT);
WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 700)
INSERT INTO deep SELECT x * 1000003, printf('%050d', x * 7) FROM c;
