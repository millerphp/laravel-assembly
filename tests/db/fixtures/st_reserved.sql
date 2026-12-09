-- D2 storage fixture: 8 reserved bytes at the end of every page (usable size
-- U = 1016; the CLI sets it with .filectrl reserve_bytes before the first write).
.filectrl reserve_bytes 8
PRAGMA auto_vacuum = NONE;  -- the Android sqlite3 build defaults to FULL
PRAGMA page_size = 1024;
CREATE TABLE r (id INTEGER PRIMARY KEY, t TEXT, b);
WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 400)
INSERT INTO r SELECT x, printf('reserved-%d', x), substr(replace(hex(zeroblob(x % 23 * 9)), '00', 'rs'), 1, x % 23 * 9) FROM c;
CREATE INDEX r_t ON r (t);
