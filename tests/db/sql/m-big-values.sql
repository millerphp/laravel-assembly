-- fixture: fresh
-- Phase M: values past the old 8 MiB arena work as in SQLite; one value above
-- MEMORY_ITEM_MAX (16M by default; SQLite's own limit is 1e9) is SQLITE_TOOBIG
SELECT length(printf('%5000000c', 'x'));
SELECT length(zeroblob(10000000)), typeof(zeroblob(10000000));
SELECT length(zeroblob(2000000000));
SELECT length(randomblob(2000000000));
SELECT length(printf('%.*c', 2000000000, 'x'));
SELECT length(replace(printf('%2000000c', 'x'), ' ', 'abcdefgh'));
SELECT length(hex(zeroblob(3000000)));
SELECT length(substr(printf('%9000000c', 'x'), 2));
SELECT length(group_concat(printf('%1000c', 'x'))) FROM (WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM c WHERE i < 12000) SELECT i FROM c);
SELECT length(json_group_array(printf('%1000c', 'x'))) FROM (WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM c WHERE i < 12000) SELECT i FROM c);
CREATE TABLE big(id INTEGER PRIMARY KEY, b BLOB, t TEXT);
INSERT INTO big VALUES (1, zeroblob(9000000), printf('%3000000c', 'z'));
INSERT INTO big SELECT 2, b, t || t FROM big;
SELECT id, length(b), length(t), substr(t, -3) FROM big ORDER BY id;
UPDATE big SET t = t || 'abc' WHERE id = 2;
SELECT id, length(t) FROM big ORDER BY id;
DELETE FROM big WHERE id = 1;
SELECT count(*), sum(length(b)), sum(length(t)), max(substr(t, -4)) FROM big;
