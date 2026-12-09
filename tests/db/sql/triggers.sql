-- fixture: fresh
-- check: state
-- D4b: triggers — BEFORE / AFTER, WHEN, UPDATE OF, NEW / OLD, RAISE, order, recursion
CREATE TABLE t(id INTEGER PRIMARY KEY, a, b);
CREATE TABLE log(id INTEGER PRIMARY KEY, msg);
CREATE TRIGGER t_ai AFTER INSERT ON t BEGIN
  INSERT INTO log(msg) VALUES ('ai ' || new.id || ' ' || new.a);
END;
CREATE TRIGGER t_bi BEFORE INSERT ON t WHEN new.a < 0 BEGIN
  SELECT RAISE(ABORT, 'negative a');
END;
CREATE TRIGGER t_bi2 BEFORE INSERT ON t WHEN new.a = 0 BEGIN SELECT RAISE(IGNORE); END;
CREATE TRIGGER t_au AFTER UPDATE OF a ON t BEGIN
  INSERT INTO log(msg) VALUES ('au ' || old.a || '->' || new.a);
  UPDATE t SET b = coalesce(b, 0) + 1 WHERE id = new.id;
END;
CREATE TRIGGER t_bd BEFORE DELETE ON t FOR EACH ROW BEGIN
  INSERT INTO log(msg) VALUES ('bd ' || old.id);
  DELETE FROM log WHERE msg = 'ai ' || old.id || ' ' || old.a;
END;
CREATE TRIGGER t_ai2 AFTER INSERT ON t BEGIN INSERT INTO log(msg) VALUES ('ai2 ' || new.id); END;
INSERT INTO t(a) VALUES (1), (2);
SELECT changes(), total_changes(), last_insert_rowid();
INSERT INTO t(a) VALUES (-1);
INSERT INTO t(a) VALUES (0), (3);
UPDATE t SET a = a * 10 WHERE id = 1;
UPDATE t SET b = 5 WHERE id = 2;
SELECT changes(), total_changes();
DELETE FROM t WHERE id = 2;
SELECT * FROM t ORDER BY id;
SELECT * FROM log ORDER BY id;
SELECT RAISE(ABORT, 'x');
CREATE TABLE r(n);
CREATE TRIGGER r_ai AFTER INSERT ON r WHEN new.n < 5 BEGIN INSERT INTO r VALUES (new.n + 1); END;
INSERT INTO r VALUES (1);
SELECT * FROM r;
PRAGMA recursive_triggers = 1;
INSERT INTO r VALUES (2);
SELECT n, count(*) FROM r GROUP BY n;
CREATE TABLE f(x UNIQUE);
CREATE TRIGGER f_bi BEFORE INSERT ON f BEGIN INSERT INTO log(msg) VALUES ('f ' || new.x); END;
INSERT INTO f VALUES (1);
INSERT INTO f VALUES (1);
INSERT OR IGNORE INTO f VALUES (1);
CREATE TRIGGER f_fail AFTER INSERT ON f WHEN new.x = 9 BEGIN SELECT RAISE(FAIL, 'nine'); END;
INSERT INTO f VALUES (8), (9), (10);
SELECT * FROM f;
SELECT msg FROM log WHERE msg LIKE 'f %';
DROP TRIGGER t_ai2;
DROP TRIGGER t_ai2;
DROP TRIGGER IF EXISTS t_ai2;
DROP TABLE t;
SELECT type, name FROM sqlite_schema ORDER BY rowid;
