-- fixture: sqlmix
-- Planner on odd indexes: DESC columns, collations, expression and partial
-- indexes, WITHOUT ROWID, ranges.
SELECT n, sq FROM nums WHERE sq > 39000;
SELECT n FROM nums WHERE sq BETWEEN 100 AND 400;
SELECT n, sq FROM nums ORDER BY sq LIMIT 5;
SELECT n, sq FROM nums ORDER BY sq DESC LIMIT 5;
SELECT n, parity, half FROM nums WHERE parity = 'odd' AND half > 95;
SELECT n, half FROM nums WHERE parity = 'even' ORDER BY half DESC LIMIT 3;
SELECT parity, count(*), min(n), max(n) FROM nums GROUP BY parity;
SELECT parity, n FROM nums GROUP BY parity;
SELECT DISTINCT parity FROM nums;
SELECT n FROM nums WHERE n > 195;
SELECT n FROM nums WHERE n BETWEEN 5 AND 7 ORDER BY n DESC;
SELECT name FROM people ORDER BY name;
SELECT name FROM people ORDER BY name COLLATE BINARY;
SELECT id, name FROM people WHERE name = 'ALICE';
SELECT id, name FROM people WHERE name > 'b';
SELECT id, city FROM people WHERE lower(city) = 'paris';
SELECT id FROM people ORDER BY nick;
SELECT k, v FROM kv;
SELECT k, v FROM kv WHERE k > 'b';
SELECT k, v FROM kv ORDER BY v;
SELECT t, id FROM mixed ORDER BY t;
SELECT num, id FROM mixed ORDER BY num;
SELECT id, num FROM mixed WHERE num > 1;
SELECT id, t FROM mixed WHERE t > '1';
SELECT kind, sum(amount) FROM events GROUP BY kind;
SELECT a.id, b.id FROM tree a JOIN tree b ON b.parent = a.id;
SELECT a.name, b.name FROM tree a LEFT JOIN tree b ON b.parent = a.id ORDER BY a.id;
SELECT e.id, n.n FROM events e JOIN nums n ON n.n = e.amount;
SELECT n FROM nums INDEXED BY nums_sq WHERE n < 5;
SELECT n, parity FROM nums INDEXED BY nums_parity WHERE parity = 'odd' AND n < 9;
SELECT n FROM nums NOT INDEXED WHERE sq > 150 ORDER BY sq DESC LIMIT 3;
SELECT name FROM people INDEXED BY people_name ORDER BY name;
