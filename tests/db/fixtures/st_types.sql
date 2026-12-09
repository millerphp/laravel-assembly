-- D2 storage fixture: every record serial type (0-9, 12+, 13+), signed/large
-- integers, floats (incl. -0.0 and +/-inf via 9e999), text incl. UTF-8, blobs.
-- Untyped columns (BLOB affinity) keep values exactly as written.
PRAGMA auto_vacuum = NONE;  -- the Android sqlite3 build defaults to FULL
PRAGMA page_size = 4096;
CREATE TABLE vals (k, v);
INSERT INTO vals VALUES
  ('null', NULL), ('zero', 0), ('one', 1), ('i8', 127), ('i8n', -128),
  ('i16', 32767), ('i16n', -32768), ('i24', 8388607), ('i24n', -8388608),
  ('i32', 2147483647), ('i32n', -2147483648), ('i48', 140737488355327),
  ('i48n', -140737488355328), ('i64', 9223372036854775807),
  ('i64n', -9223372036854775808), ('two', 2), ('minus1', -1),
  ('i16b', 128), ('i24b', 32768), ('i32b', 8388608), ('i48b', 2147483648),
  ('i64b', 140737488355328),
  ('half', 0.5), ('negzero', -0.0), ('inf', 9e999), ('ninf', -9e999),
  ('big', 1e300), ('tiny', 5e-324), ('tenth', 0.1), ('pi', 3.141592653589793),
  ('onef', 1.0), ('e25', 1e25), ('neg', -2.5e-7), ('e15', 1e15), ('e16', 123456789012345680.0),
  ('empty', ''), ('text', 'abc'), ('utf8', 'h' || char(233) || 'llo ' || char(9731) || ' ' || char(128512)),
  ('quotes', 'a"b\c/d' || char(10) || char(9) || char(1)),
  ('blob0', x''), ('blob', x'00ff10'), ('blobtext', CAST('xyz' AS BLOB));
CREATE TABLE typed (id INTEGER PRIMARY KEY, i INTEGER, r REAL, t TEXT, n NUMERIC, b BLOB);
INSERT INTO typed VALUES (1, 42, 1.5, 'x', 7, x'01'), (7, -3, -0.25, '', 2.5, NULL),
  (9223372036854775807, NULL, NULL, NULL, '12', 'text-in-blob'), (-5, 0, 1e-5, 'neg rowid', '1e3', x'');
CREATE TABLE norowalias (a INTEGER, b TEXT, PRIMARY KEY (a DESC));
INSERT INTO norowalias VALUES (3, 'c'), (1, 'a'), (2, 'b');
