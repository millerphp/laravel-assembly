# tests/db/run.sh mt:* — a bank: transfers between 10 accounts (the total
# stays 10000), a counter every committed writer iteration bumps once and a
# log row per committed writer iteration (no lost updates: counter = rows
# = completed writer iterations). Roles: 0 BEGIN IMMEDIATE transfer with a
# constraint failure and a rolled-back savepoint, 1 deferred transaction
# that reads then writes, 2 autocommit writer, 3 reader checking the
# invariant inside a transaction (a violation is "integer overflow", code 1).
@setup
CREATE TABLE acct(id INTEGER PRIMARY KEY, bal INTEGER NOT NULL)
WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 10) INSERT INTO acct SELECT x, 1000 FROM c
CREATE TABLE counter(id INTEGER PRIMARY KEY, n INTEGER NOT NULL)
INSERT INTO counter VALUES (1, 0)
CREATE TABLE log(id INTEGER PRIMARY KEY AUTOINCREMENT, t INTEGER, i INTEGER, r INTEGER, UNIQUE (t, i, r))
CREATE INDEX log_t ON log(t)
@role 40
BEGIN IMMEDIATE
UPDATE acct SET bal = bal - 7 WHERE id = ($T + $I) % 10 + 1
UPDATE acct SET bal = bal + 7 WHERE id = ($T * 3 + $I * 7 + 1) % 10 + 1
UPDATE counter SET n = n + 1 WHERE id = 1
INSERT INTO log(t, i, r) VALUES ($T, $I, 0)
?INSERT INTO log(t, i, r) VALUES ($T, $I, 0)
SAVEPOINT s1
INSERT INTO log(t, i, r) VALUES ($T, $I, 1)
UPDATE acct SET bal = bal + 1000000 WHERE id = 1
ROLLBACK TO s1
RELEASE s1
COMMIT
@role 40
BEGIN
SELECT CASE WHEN (SELECT sum(bal) FROM acct) = 10000 THEN 1 ELSE abs(-9223372036854775807 - 1) END
UPDATE counter SET n = n + 1 WHERE id = 1
INSERT INTO log(t, i, r) VALUES ($T, $I, 2)
UPDATE acct SET bal = bal + 3 WHERE id = $I % 10 + 1
UPDATE acct SET bal = bal - 3 WHERE id = ($I + 5) % 10 + 1
COMMIT
@role 40
INSERT INTO log(t, i, r) VALUES ($T, $I, 3)
@role 40
BEGIN
SELECT CASE WHEN (SELECT sum(bal) FROM acct) = 10000 THEN 1 ELSE abs(-9223372036854775807 - 1) END
SELECT CASE WHEN (SELECT n FROM counter) <= (SELECT count(*) FROM log) THEN 1 ELSE abs(-9223372036854775807 - 1) END
COMMIT
SELECT count(*), max(id) FROM log WHERE t = $T
