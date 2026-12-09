-- fixture: sqlblog
-- IN as an index / rowid seek (Eloquent's eager loading, whereIn): the rows come back in index order.
select * from "posts" where "posts"."user_id" in (4, 1, 3);
select * from "posts" where "posts"."user_id" in (7);
select * from "posts" where "posts"."user_id" not in (7, 1) order by id;
select * from "users" where "users"."id" in (5, 2, 9, 2);
select * from "users" where "users"."id" in (5, 2, 9) order by "id" desc;
select * from "comments" where "comments"."post_id" in (3, 1, 2);
select name from users where role in ('member', 'admin') and age > 30;
select name, age from users where role in ('member', 'admin') order by age;
select name from users where role = 'member' and age in (60, 36, 45);
select title from posts where user_id in (select id from users where role = 'admin');
select title from posts where id in (select post_id from comments);
select title from posts where slug in ('a', 'b') or id in (1, 2);
select u.name, p.title from users u join posts p on p.user_id = u.id where u.id in (4, 3);
select count(*) from posts where user_id in (1, 2, 3, 4, 5, 6, 7, 8);
select id from users where id in (1, '2', 3.0, null);
select id from posts where user_id in (?);
select "tags".*, "post_tag"."post_id" as "pivot_post_id", "post_tag"."tag_id" as "pivot_tag_id" from "tags" inner join "post_tag" on "tags"."id" = "post_tag"."tag_id" where "post_tag"."post_id" in (1, 2, 3, 4);
select * from posts where published_at in (select published_at from posts where views > 100) order by published_at desc;
