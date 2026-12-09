-- D2 storage fixture: empty tables and indexes, a view and a trigger (rootpage 0).
PRAGMA auto_vacuum = NONE;  -- the Android sqlite3 build defaults to FULL
PRAGMA page_size = 1024;
CREATE TABLE e1 (a, b);
CREATE INDEX e1_a ON e1 (a);
CREATE TABLE e2 (x TEXT PRIMARY KEY, y) WITHOUT ROWID;
CREATE VIEW v AS SELECT a FROM e1;
CREATE TRIGGER tr AFTER INSERT ON e1 BEGIN SELECT 1; END;
CREATE TABLE e3 (only_one);
INSERT INTO e3 VALUES ('just one row');
