-- fixture: sqlmix
-- Common table expressions: plain, chained, column lists, recursive (counting, trees, ORDER BY / LIMIT), used twice.
WITH t AS (SELECT n FROM nums WHERE n < 4) SELECT * FROM t;
WITH t(a, b) AS (SELECT n, sq FROM nums WHERE n < 4) SELECT b, a FROM t ORDER BY a DESC;
WITH a AS (SELECT 1 AS x), b AS (SELECT x + 1 AS y FROM a) SELECT * FROM a, b;
WITH t AS (SELECT n FROM nums WHERE n <= 3) SELECT x.n, y.n FROM t x JOIN t y ON y.n > x.n;
WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < 5) SELECT * FROM c;
WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c) SELECT * FROM c LIMIT 4;
WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c LIMIT 3) SELECT * FROM c;
WITH RECURSIVE c(i) AS (SELECT 1 UNION SELECT i % 3 + 1 FROM c) SELECT * FROM c;
WITH RECURSIVE fib(a, b) AS (SELECT 0, 1 UNION ALL SELECT b, a + b FROM fib WHERE b < 60) SELECT a FROM fib;
WITH RECURSIVE sub(id, name, depth) AS (SELECT id, name, 0 FROM tree WHERE parent IS NULL UNION ALL SELECT t.id, t.name, sub.depth + 1 FROM tree t JOIN sub ON t.parent = sub.id) SELECT * FROM sub;
WITH RECURSIVE sub(id, name, depth) AS (SELECT id, name, 0 FROM tree WHERE parent IS NULL UNION ALL SELECT t.id, t.name, sub.depth + 1 FROM tree t JOIN sub ON t.parent = sub.id ORDER BY 3 DESC) SELECT * FROM sub;
WITH RECURSIVE sub(id, name, depth) AS (SELECT id, name, 0 FROM tree WHERE parent IS NULL UNION ALL SELECT t.id, t.name, sub.depth + 1 FROM tree t JOIN sub ON t.parent = sub.id ORDER BY 3) SELECT * FROM sub;
WITH RECURSIVE path(id, p) AS (SELECT id, name FROM tree WHERE parent IS NULL UNION ALL SELECT t.id, path.p || '/' || t.name FROM tree t, path WHERE t.parent = path.id) SELECT p FROM path ORDER BY p;
WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < 3) SELECT a.i, b.i FROM c a, c b;
WITH RECURSIVE c(i) AS (SELECT 5 UNION ALL SELECT i - 1 FROM c WHERE i > 0 ORDER BY 1 LIMIT 3 OFFSET 1) SELECT * FROM c;
WITH t AS (SELECT 1) SELECT * FROM t, t AS u;
WITH t(a) AS (SELECT 1, 2) SELECT * FROM t;
WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT count(*) FROM c) SELECT * FROM c;
WITH RECURSIVE c(i) AS (SELECT i FROM c) SELECT * FROM c;
WITH t AS (SELECT 1 AS x) SELECT (SELECT x FROM t) + 1;
WITH t AS MATERIALIZED (SELECT n FROM nums LIMIT 2) SELECT * FROM t;
WITH t AS NOT MATERIALIZED (SELECT n FROM nums LIMIT 2) SELECT * FROM t;
SELECT * FROM (WITH t AS (SELECT 7 AS v) SELECT v FROM t);
WITH x AS (SELECT kind, sum(amount) AS s FROM events GROUP BY kind) SELECT kind FROM x WHERE s > 0 ORDER BY s DESC;
