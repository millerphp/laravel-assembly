-- D2 storage fixture: 65536-byte pages (stored as 1 in the header), a
-- payload larger than a page, and enough rows for an interior root.
PRAGMA auto_vacuum = NONE;  -- the Android sqlite3 build defaults to FULL
PRAGMA page_size = 65536;
CREATE TABLE big (id INTEGER PRIMARY KEY, payload, tag);
INSERT INTO big VALUES (1, substr(replace(hex(zeroblob(70000)), '00', '0123456789'), 1, 70000), 't-big');
WITH RECURSIVE c(x) AS (SELECT 2 UNION ALL SELECT x + 1 FROM c WHERE x < 1500)
INSERT INTO big SELECT x, printf('row %d with some padding text to fill the page up', x), printf('t%04d', x % 97) FROM c;
CREATE INDEX big_tag ON big (tag);
