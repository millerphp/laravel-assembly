-- fixture: blog
-- FLOAT / DOUBLE / DOUBLE PRECISION declared types get REAL affinity (int → real on read and CAST).
SELECT CAST(1 AS FLOAT) AS a, CAST('2' AS DOUBLE) AS b, CAST(3 AS DOUBLE PRECISION) AS c, CAST('4.5' AS float) AS d, typeof(CAST(5 AS double)) AS e;
WITH t(x) AS (VALUES (1)) SELECT CAST(x AS REAL) AS r, CAST(x AS FLOATING POINT) AS f FROM t;
