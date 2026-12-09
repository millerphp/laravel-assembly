-- fixture: sqlblog
-- Views (with and without column lists, joined, filtered, aggregated, in subqueries) — read through the planner.
SELECT * FROM published_posts;
SELECT * FROM published_posts WHERE views > 100 ORDER BY views DESC;
SELECT * FROM user_stats ORDER BY uid;
SELECT u.name, s.posts FROM users u JOIN user_stats s ON s.uid = u.id WHERE s.posts > 1;
SELECT title FROM published_posts p WHERE p.user_id IN (SELECT uid FROM user_stats WHERE total_views > 400);
SELECT count(*), sum(views) FROM published_posts;
SELECT v.title, u.name FROM published_posts v LEFT JOIN users u ON u.id = v.user_id ORDER BY v.id;
SELECT uid FROM user_stats WHERE posts = 0;
SELECT * FROM published_posts AS a, published_posts AS b WHERE a.id = b.id AND a.id < 3;
SELECT posts FROM user_stats GROUP BY posts ORDER BY posts;
SELECT nosuch FROM published_posts;
SELECT published_posts.title FROM published_posts ORDER BY 1 LIMIT 2;
