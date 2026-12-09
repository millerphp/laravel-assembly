-- The "sqlmix" fixture (SQL engine cases): numbers, NULL-heavy rows, mixed
-- affinities, collations, a WITHOUT ROWID table, a column added later,
-- expression / partial / descending indexes.
PRAGMA page_size = 1024;
CREATE TABLE nums (n INTEGER PRIMARY KEY, sq INTEGER, half REAL, txt TEXT, parity TEXT);
WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 200)
  INSERT INTO nums SELECT x, x * x, x / 2.0, 'n' || x, CASE x % 2 WHEN 0 THEN 'even' ELSE 'odd' END FROM c;
CREATE INDEX nums_sq ON nums (sq DESC);
CREATE INDEX nums_parity ON nums (parity, half);
CREATE TABLE mixed (id INTEGER PRIMARY KEY, t TEXT, num NUMERIC, i INTEGER, r REAL, b BLOB, x);
INSERT INTO mixed (t, num, i, r, b, x) VALUES
  ('10', '10', '10', '10', '10', '10'),
  (10, 10, 10, 10, 10, 10),
  ('1e3', '1e3', '1e3', '1e3', '1e3', '1e3'),
  ('3.0', '3.0', '3.0', '3.0', '3.0', '3.0'),
  (' 7', ' 7', ' 7', ' 7', ' 7', ' 7'),
  ('abc', 'abc', 'abc', 'abc', 'abc', 'abc'),
  (2.5, 2.5, 2.5, 2.5, 2.5, 2.5),
  (NULL, NULL, NULL, NULL, NULL, NULL),
  (x'00ff', x'00ff', x'00ff', x'00ff', x'00ff', x'00ff'),
  ('9223372036854775807', '9223372036854775808', '-9223372036854775808', '1e400', '-0', '0x10');
CREATE INDEX mixed_t ON mixed (t);
CREATE INDEX mixed_num ON mixed (num);
CREATE TABLE people (id INTEGER PRIMARY KEY, name TEXT COLLATE NOCASE, city TEXT, nick TEXT COLLATE RTRIM);
INSERT INTO people (name, city, nick) VALUES
  ('alice', 'Paris', 'al  '), ('Bob', 'paris', 'bob'), ('ALICE', 'Berlin', 'Al'),
  ('carol', NULL, NULL), ('dave', 'Berlin', 'dave '), ('Eve', 'Rome', ''), ('bob', 'Rome', 'Bob');
CREATE INDEX people_name ON people (name);
CREATE INDEX people_city_lower ON people (lower(city));
CREATE INDEX people_nick_partial ON people (nick) WHERE nick IS NOT NULL;
CREATE TABLE kv (k TEXT PRIMARY KEY, v INTEGER, note TEXT) WITHOUT ROWID;
INSERT INTO kv VALUES ('b', 2, 'two'), ('a', 1, 'one'), ('d', NULL, 'four'), ('c', 3, NULL);
CREATE TABLE events (id INTEGER PRIMARY KEY, kind TEXT, amount INTEGER, day TEXT);
INSERT INTO events (kind, amount, day) VALUES
  ('a', 10, '2024-01-01'), ('b', 20, '2024-01-01'), ('a', 5, '2024-01-02'),
  ('c', NULL, '2024-01-02'), ('b', 15, '2024-01-03'), ('a', 10, '2024-01-03'),
  ('c', 7, '2024-01-04'), ('a', NULL, '2024-01-05'), ('b', 20, '2024-01-05'), ('a', 1, '2024-01-06');
ALTER TABLE events ADD COLUMN status TEXT DEFAULT 'new';
ALTER TABLE events ADD COLUMN weight REAL DEFAULT 1.5;
ALTER TABLE events ADD COLUMN flag INTEGER DEFAULT -1;
INSERT INTO events (kind, amount, day, status, weight) VALUES ('d', 3, '2024-01-07', 'done', 2);
CREATE TABLE empty (a INTEGER, b TEXT);
CREATE TABLE "odd name" ("weird col" INTEGER, [bracket col] TEXT, `tick` TEXT);
INSERT INTO "odd name" VALUES (1, 'x', 'y');
CREATE TABLE tree (id INTEGER PRIMARY KEY, parent INTEGER REFERENCES tree(id), name TEXT);
INSERT INTO tree VALUES (1, NULL, 'root'), (2, 1, 'a'), (3, 1, 'b'), (4, 2, 'a1'), (5, 2, 'a2'), (6, 4, 'a1x'), (7, 3, 'b1');
CREATE TABLE gen (a INTEGER, b INTEGER GENERATED ALWAYS AS (a * 2) STORED, c TEXT AS (a || '!'));
INSERT INTO gen (a) VALUES (1), (2), (NULL);
