-- fixture: blog
-- Starter SQL case: reads, a write, an error. Pending until the SQL engine (D3/D4).
SELECT 1;
SELECT 1 + 2 AS three, 'a' || 'b' AS ab, NULL AS n;
SELECT id, name, email FROM users ORDER BY id;
SELECT u.name, count(p.id) AS posts, sum(p.views) AS views
  FROM users u LEFT JOIN posts p ON p.user_id = u.id
  GROUP BY u.id ORDER BY views DESC;
SELECT title FROM posts WHERE published_at IS NULL;
INSERT INTO users (name, email) VALUES ('Edsger Dijkstra', 'edsger@example.com');
UPDATE posts SET views = views + 1 WHERE user_id = 1;
SELECT count(*) AS n FROM users;
SELECT * FROM missing_table;
INSERT INTO users (name, email) VALUES ('Dup', 'ada@example.com');
