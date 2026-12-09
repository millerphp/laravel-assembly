-- fixture: blog
-- Aggregate functions (lang_aggfunc.html): count sum total avg min max group_concat string_agg.
SELECT count(*) AS a, count(published_at) AS b, count(DISTINCT user_id) AS c, sum(views) AS d, total(views) AS e, avg(views) AS f, min(views) AS g, max(views) AS h FROM posts;
SELECT typeof(sum(views)) AS a, typeof(total(views)) AS b, typeof(avg(views)) AS c, sum(views * 1.5) AS d, avg(views * 1.0) AS e, sum(DISTINCT user_id) AS f, avg(DISTINCT user_id) AS g FROM posts;
SELECT count(*) AS a, sum(views) AS b, total(views) AS c, avg(views) AS d, min(views) AS e, max(views) AS f, group_concat(title) AS g, count(views) AS h FROM posts WHERE 0;
SELECT user_id, count(*) AS n, sum(views) AS s, avg(views) AS a, min(title) AS lo, max(title) AS hi FROM posts GROUP BY user_id ORDER BY user_id;
SELECT group_concat(title) AS a, group_concat(title, ' | ') AS b, group_concat(DISTINCT user_id) AS c, string_agg(slug, ';') AS d, group_concat(published_at) AS e, group_concat(views, NULL) AS f, group_concat(id, '') AS g FROM posts;
SELECT group_concat(title ORDER BY views DESC) AS a, string_agg(slug, ',' ORDER BY slug) AS b, group_concat(id, '-' ORDER BY id DESC) AS c FROM posts;
SELECT min(published_at) AS a, max(published_at) AS b, min(name) AS c, max(email) AS d, min(NULL) AS e, max(1, 2) AS f, min('b', 'a', 'c') AS g FROM users, posts WHERE users.id = posts.user_id;
SELECT title, max(views) AS v FROM posts;
SELECT title, min(views) AS v FROM posts;
SELECT count(*) FILTER (WHERE views > 50) AS a, sum(views) FILTER (WHERE user_id = 1) AS b, group_concat(id) FILTER (WHERE published_at IS NULL) AS c FROM posts;
SELECT sum(x) AS a, total(x) AS b, avg(x) AS c FROM (SELECT 9223372036854775807 AS x UNION ALL SELECT -1 UNION ALL SELECT 1);
SELECT total(x) AS a, avg(x) AS b, typeof(sum(x)) AS c FROM (SELECT 9223372036854775807 AS x UNION ALL SELECT 1);
SELECT sum(x) AS a FROM (SELECT 0.1 AS x UNION ALL SELECT 0.2 UNION ALL SELECT 0.3 UNION ALL SELECT 1e16 UNION ALL SELECT -1e16);
SELECT sum(x) AS a, total(x) AS b, avg(x) AS c, count(x) AS d FROM (SELECT '12' AS x UNION ALL SELECT '3.5' UNION ALL SELECT 'abc' UNION ALL SELECT NULL UNION ALL SELECT x'31');
SELECT sum(x) AS a, typeof(sum(x)) AS b FROM (SELECT '3.0' AS x UNION ALL SELECT '4');
SELECT max(x) AS a, min(x) AS b, typeof(max(x)) AS c, typeof(min(x)) AS d FROM (SELECT 1 AS x UNION ALL SELECT 'a' UNION ALL SELECT x'00' UNION ALL SELECT 2.5 UNION ALL SELECT NULL);
SELECT max(x COLLATE NOCASE) AS a, min(x COLLATE NOCASE) AS b, max(x) AS c, min(x) AS d FROM (SELECT 'b' AS x UNION ALL SELECT 'B' UNION ALL SELECT 'a' UNION ALL SELECT 'A');
SELECT group_concat(x) AS a, length(group_concat(x, '')) AS b FROM (SELECT '' AS x UNION ALL SELECT NULL UNION ALL SELECT '' UNION ALL SELECT 'z');
SELECT group_concat(x, s) AS a FROM (SELECT 1 AS x, '+' AS s UNION ALL SELECT 2, '-' UNION ALL SELECT 3, NULL UNION ALL SELECT 4, 5);
SELECT count() AS a, count(*) AS b FROM users;
SELECT user_id, group_concat(title, '; ') AS t FROM posts GROUP BY user_id HAVING count(*) > 1;
SELECT avg(views) > 100 AS a, round(avg(views), 2) AS b, sum(views) / count(*) AS c FROM posts;
SELECT id, sum(views) OVER (ORDER BY id) AS run, count(*) OVER () AS n, avg(views) OVER (PARTITION BY user_id) AS pa FROM posts ORDER BY id;
