-- D2 storage fixture: 1024-byte pages (usable 1024): payloads around the
-- local-size thresholds. Table leaf: X = U-35 = 989, M = 103; index cells:
-- X = 230, M = 103; overflow pages hold U-4 = 1020 bytes.
-- Record of (id INTEGER PRIMARY KEY, b) with an n-byte blob (n >= 58):
-- header 4 bytes (3 when 2n+12 < 128), so payload P = n + 4.
PRAGMA auto_vacuum = NONE;  -- the Android sqlite3 build defaults to FULL
PRAGMA page_size = 1024;
CREATE TABLE ov (id INTEGER PRIMARY KEY, b);
WITH RECURSIVE n(v) AS (SELECT 975 UNION ALL SELECT v + 1 FROM n WHERE v < 1005)
INSERT INTO ov SELECT v, unhex(substr(replace(hex(zeroblob(v)), '00', '00112233445566778899aabbccddeeff'), 1, 2 * v)) FROM n;
WITH RECURSIVE n(v) AS (SELECT 95 UNION ALL SELECT v + 1 FROM n WHERE v < 110)
INSERT INTO ov SELECT v, unhex(substr(replace(hex(zeroblob(v)), '00', '0f1e2d3c4b5a69788796a5b4c3d2e1f0'), 1, 2 * v)) FROM n;
INSERT INTO ov SELECT v, substr(replace(hex(zeroblob(v)), '00', 'The quick brown fox jumps over the lazy dog. '), 1, v)
  FROM (SELECT 2036 AS v UNION ALL SELECT 2037 UNION ALL SELECT 2038 UNION ALL SELECT 3056
        UNION ALL SELECT 3057 UNION ALL SELECT 3058 UNION ALL SELECT 20000);
CREATE TABLE ix (id INTEGER PRIMARY KEY, t TEXT);
WITH RECURSIVE n(v) AS (SELECT 95 UNION ALL SELECT v + 1 FROM n WHERE v < 110)
INSERT INTO ix SELECT v, substr(replace(hex(zeroblob(v)), '00', 'abcdefghijklmnopqrstuvwxyz'), 1, v) FROM n;
WITH RECURSIVE n(v) AS (SELECT 218 UNION ALL SELECT v + 1 FROM n WHERE v < 240)
INSERT INTO ix SELECT v, substr(replace(hex(zeroblob(v)), '00', 'ZYXWVUTSRQPONMLKJIHGFEDCBA'), 1, v) FROM n;
INSERT INTO ix VALUES (5000, substr(replace(hex(zeroblob(3000)), '00', 'overflowing index key '), 1, 3000));
INSERT INTO ix VALUES (5001, substr(replace(hex(zeroblob(3000)), '00', 'overflowing index key '), 1, 2999) || 'X');
CREATE INDEX ix_t ON ix (t);
