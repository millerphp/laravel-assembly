-- The "blog" fixture: a small schema shaped like a Laravel app's.
-- Built into fixtures/build/blog.sqlite by fixtures/build.sh (real sqlite3).
PRAGMA auto_vacuum = NONE;
PRAGMA page_size = 4096;
CREATE TABLE "users" (
  "id" integer primary key autoincrement not null,
  "name" varchar not null,
  "email" varchar not null,
  "created_at" datetime,
  "updated_at" datetime
);
CREATE UNIQUE INDEX "users_email_unique" on "users" ("email");
CREATE TABLE "posts" (
  "id" integer primary key autoincrement not null,
  "user_id" integer not null,
  "title" varchar not null,
  "slug" varchar not null,
  "body" text not null,
  "views" integer not null default '0',
  "published_at" datetime,
  "created_at" datetime,
  "updated_at" datetime,
  foreign key("user_id") references "users"("id") on delete cascade
);
CREATE INDEX "posts_user_id_index" on "posts" ("user_id");
INSERT INTO users (name, email, created_at, updated_at) VALUES
  ('Ada Lovelace', 'ada@example.com', '2024-01-01 09:00:00', '2024-01-01 09:00:00'),
  ('Alan Turing', 'alan@example.com', '2024-02-01 10:00:00', '2024-02-01 10:00:00'),
  ('Grace Hopper', 'grace@example.com', '2024-03-01 11:00:00', '2024-03-05 12:00:00');
INSERT INTO posts (user_id, title, slug, body, views, published_at, created_at, updated_at) VALUES
  (1, 'Hello World', 'hello-world', 'The first post.', 120, '2024-01-02 08:00:00', '2024-01-02 08:00:00', '2024-01-02 08:00:00'),
  (1, 'Notes on the Engine', 'notes-on-the-engine', 'Bernoulli numbers.', 42, '2024-01-10 08:00:00', '2024-01-10 08:00:00', '2024-01-11 08:00:00'),
  (2, 'Computable Numbers', 'computable-numbers', 'On computable numbers…', 7, NULL, '2024-02-02 08:00:00', '2024-02-02 08:00:00'),
  (3, 'Debugging', 'debugging', 'A moth in relay 70.', 300, '2024-03-02 08:00:00', '2024-03-02 08:00:00', '2024-03-02 08:00:00');
