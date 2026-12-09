-- fixture: sqlmix
-- WITHOUT ROWID tables, rowid aliases, generated and default columns, odd names, empty tables.
SELECT * FROM kv;
SELECT * FROM kv WHERE k = 'c';
SELECT * FROM kv WHERE k > 'a' ORDER BY k DESC;
SELECT v, k FROM kv ORDER BY v;
SELECT rowid, oid, _rowid_, n FROM nums WHERE n < 3;
SELECT rowid, * FROM mixed WHERE id = 2;
SELECT * FROM gen;
SELECT a, b FROM gen WHERE b > 2;
SELECT * FROM events ORDER BY id LIMIT 3;
SELECT status, weight, flag FROM events WHERE id = 1;
SELECT * FROM empty;
SELECT count(*), max(a), sum(b) FROM empty;
SELECT * FROM "odd name";
SELECT "weird col" + 1 AS w FROM "odd name";
SELECT rowid FROM kv;
SELECT * FROM nums WHERE rowid IN (3, 1) AND n = rowid;
SELECT max(rowid), min(_rowid_) FROM nums;
SELECT c, upper(c) FROM gen WHERE c LIKE '2%';
SELECT g.c, n.txt FROM gen g JOIN nums n ON n.n = g.a;
SELECT typeof(c), typeof(b) FROM gen;
