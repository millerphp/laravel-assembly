-- An error fixture (not dumped by the oracle): a UTF-16le database, which
-- the native storage layer rejects with "UTF-16 databases are not supported".
PRAGMA encoding = 'UTF-16le';
CREATE TABLE t (a TEXT);
INSERT INTO t VALUES ('utf-16 text');
