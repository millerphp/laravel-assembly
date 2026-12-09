-- fixture: blog
-- Errors raised by the function library itself (the resolver's "no such function" /
-- "wrong number of arguments" are covered by the engine's own cases).
SELECT abs(-9223372036854775807 - 1);
SELECT abs(x) FROM (SELECT -9223372036854775807 - 1 AS x);
SELECT sum(x) FROM (SELECT 9223372036854775807 AS x UNION ALL SELECT 1);
SELECT likelihood(1, 1.5);
SELECT likelihood(1, -0.1);
SELECT likelihood(1, 1);
SELECT likelihood(1, NULL);
SELECT char(1114112) = char(65533) AS a, hex(char(-1)) AS b;
SELECT zeroblob(2000000000);
SELECT printf('%.*c', 2000000000, 'x');
SELECT substr('abc', 2, -9223372036854775807 - 1) AS a, substr('abc', -9223372036854775807 - 1) AS b;
SELECT round(1.5, 9223372036854775807) AS a, round(1.5, -9223372036854775807 - 1) AS b;
SELECT date('2024-01-01', 'weekday 8') AS a, datetime('2024-01-01', '+1 eon') AS b, strftime('%Q', 'now') AS c;
SELECT unhex('4g') AS a, unhex('41 42', ' ') AS b, unhex('4142', NULL) AS c;
SELECT mod(1, 0) AS a, sqrt(-4) AS b, ln(0) AS c, log(-1, 8) AS d, acos(2) AS e;
