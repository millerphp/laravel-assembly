-- The "sqlblog" fixture (SQL engine cases): a Laravel-shaped blog with
-- users, posts, comments, tags and a pivot table, plus secondary indexes.
-- Built into fixtures/build/sqlblog.sqlite by fixtures/build.sh (real sqlite3).
PRAGMA page_size = 4096;
CREATE TABLE "users" (
  "id" integer primary key autoincrement not null,
  "name" varchar not null,
  "email" varchar not null,
  "age" integer,
  "score" real,
  "role" varchar not null default 'member',
  "active" tinyint(1) not null default '1',
  "created_at" datetime,
  "updated_at" datetime
);
CREATE UNIQUE INDEX "users_email_unique" on "users" ("email");
CREATE INDEX "users_role_age_index" on "users" ("role", "age");
CREATE TABLE "posts" (
  "id" integer primary key autoincrement not null,
  "user_id" integer not null,
  "title" varchar not null,
  "slug" varchar not null,
  "body" text,
  "views" integer not null default '0',
  "rating" numeric,
  "published_at" datetime,
  "created_at" datetime,
  "updated_at" datetime,
  foreign key("user_id") references "users"("id") on delete cascade
);
CREATE INDEX "posts_user_id_index" on "posts" ("user_id");
CREATE UNIQUE INDEX "posts_slug_unique" on "posts" ("slug");
CREATE INDEX "posts_published_at_index" on "posts" ("published_at");
CREATE TABLE "comments" (
  "id" integer primary key autoincrement not null,
  "post_id" integer not null,
  "user_id" integer,
  "body" text not null,
  "likes" integer default 0,
  "created_at" datetime,
  foreign key("post_id") references "posts"("id") on delete cascade,
  foreign key("user_id") references "users"("id") on delete set null
);
CREATE INDEX "comments_post_id_index" on "comments" ("post_id");
CREATE TABLE "tags" (
  "id" integer primary key autoincrement not null,
  "name" varchar not null collate nocase,
  unique ("name")
);
CREATE TABLE "post_tag" (
  "post_id" integer not null,
  "tag_id" integer not null,
  primary key ("post_id", "tag_id")
);
CREATE VIEW "published_posts" AS
  SELECT id, user_id, title, views FROM posts WHERE published_at IS NOT NULL;
CREATE VIEW "user_stats" (uid, posts, total_views) AS
  SELECT u.id, count(p.id), coalesce(sum(p.views), 0)
  FROM users u LEFT JOIN posts p ON p.user_id = u.id GROUP BY u.id;
INSERT INTO users (name, email, age, score, role, active, created_at, updated_at) VALUES
  ('Ada Lovelace', 'ada@example.com', 36, 91.5, 'admin', 1, '2024-01-01 09:00:00', '2024-01-01 09:00:00'),
  ('Alan Turing', 'alan@example.com', 41, 88.25, 'member', 1, '2024-02-01 10:00:00', '2024-02-01 10:00:00'),
  ('Grace Hopper', 'grace@example.com', 85, 95, 'admin', 1, '2024-03-01 11:00:00', '2024-03-05 12:00:00'),
  ('Edsger Dijkstra', 'edsger@example.com', 72, 79.75, 'member', 0, '2024-03-10 08:30:00', NULL),
  ('Barbara Liskov', 'barbara@example.com', NULL, NULL, 'member', 1, '2024-04-02 14:00:00', '2024-04-02 14:00:00'),
  ('Donald Knuth', 'don@example.com', 86, 99.9, 'editor', 1, '2024-04-15 16:45:00', '2024-05-01 10:00:00'),
  ('Linus Torvalds', 'linus@example.com', 54, 70, 'member', 0, '2024-05-20 07:15:00', NULL),
  ('Margaret Hamilton', 'margaret@example.com', 88, 97.5, 'editor', 1, '2024-06-01 12:00:00', '2024-06-01 12:00:00'),
  ('ken', 'ken@example.com', 81, 85, 'member', 1, '2024-06-11 09:00:00', NULL),
  ('Zed', 'zed@example.com', 30, NULL, 'guest', 1, NULL, NULL);
INSERT INTO posts (user_id, title, slug, body, views, rating, published_at, created_at, updated_at) VALUES
  (1, 'Hello World', 'hello-world', 'The first post.', 120, 4.5, '2024-01-02 08:00:00', '2024-01-02 08:00:00', '2024-01-02 08:00:00'),
  (1, 'Notes on the Engine', 'notes-on-the-engine', 'Bernoulli numbers.', 42, 5, '2024-01-10 08:00:00', '2024-01-10 08:00:00', '2024-01-11 08:00:00'),
  (2, 'Computable Numbers', 'computable-numbers', 'On computable numbers.', 7, '3.5', NULL, '2024-02-02 08:00:00', '2024-02-02 08:00:00'),
  (3, 'Debugging', 'debugging', 'A moth in relay 70.', 300, 4, '2024-03-02 08:00:00', '2024-03-02 08:00:00', '2024-03-02 08:00:00'),
  (3, 'COBOL', 'cobol', NULL, 55, NULL, '2024-03-20 09:00:00', '2024-03-20 09:00:00', NULL),
  (4, 'Goto Considered Harmful', 'goto', 'Letters to the editor.', 300, 4.8, '2024-03-11 10:00:00', '2024-03-11 10:00:00', NULL),
  (4, 'Shortest Paths', 'shortest-paths', 'A note on two problems.', 150, 'n/a', NULL, '2024-03-12 10:00:00', NULL),
  (6, 'TAOCP', 'taocp', 'Volume 1.', 999, 5, '2024-04-16 11:00:00', '2024-04-16 11:00:00', '2024-04-17 11:00:00'),
  (6, 'Literate Programming', 'literate', 'WEB.', 0, 3, '2024-04-20 11:00:00', '2024-04-20 11:00:00', NULL),
  (7, 'Linux', 'linux', 'Just a hobby.', 1000, 4.9, '2024-05-21 07:00:00', '2024-05-21 07:00:00', NULL),
  (8, 'Apollo', 'apollo', 'Priority displays.', 420, 5, '2024-06-02 12:00:00', '2024-06-02 12:00:00', NULL),
  (1, 'Analytical Engine', 'analytical-engine', 'Punched cards.', 42, 4.2, '2024-06-05 09:00:00', '2024-06-05 09:00:00', NULL);
INSERT INTO comments (post_id, user_id, body, likes, created_at) VALUES
  (1, 2, 'Nice!', 3, '2024-01-03 10:00:00'),
  (1, 3, 'Welcome.', 5, '2024-01-03 11:00:00'),
  (1, NULL, 'anonymous', 0, '2024-01-04 09:00:00'),
  (2, 6, 'Fascinating.', 10, '2024-01-11 09:00:00'),
  (4, 1, 'Ha.', 2, '2024-03-03 08:00:00'),
  (4, 2, 'Moths!', 7, '2024-03-03 09:00:00'),
  (4, 8, 'Classic.', NULL, '2024-03-04 09:00:00'),
  (6, 5, 'Disagree.', 1, '2024-03-12 08:00:00'),
  (6, 2, 'Agree.', 4, '2024-03-12 09:00:00'),
  (8, 3, 'Required reading.', 12, '2024-04-17 08:00:00'),
  (8, 8, 'Indeed.', 6, '2024-04-17 09:00:00'),
  (10, 6, 'Nice kernel.', 8, '2024-05-22 07:00:00'),
  (11, 1, 'Wow.', 9, '2024-06-03 12:00:00'),
  (11, NULL, 'first', 0, '2024-06-03 13:00:00');
INSERT INTO tags (name) VALUES ('math'), ('history'), ('Software'), ('hardware'), ('essay'), ('unused');
INSERT INTO post_tag (post_id, tag_id) VALUES
  (1, 3), (2, 1), (2, 2), (3, 1), (4, 4), (4, 2), (5, 3), (6, 5), (6, 3),
  (7, 1), (8, 1), (8, 3), (9, 3), (9, 5), (10, 3), (11, 4), (11, 2), (12, 2);
