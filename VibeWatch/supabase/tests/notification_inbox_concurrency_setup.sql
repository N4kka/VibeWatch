-- Committed fixtures for the two-session inbox checks in run.sh.

\set ON_ERROR_STOP on

insert into auth.users (id, email) values
  ('acac0000-0000-0000-0000-000000000001', 'cc-owner@t'),
  ('acac0000-0000-0000-0000-000000000002', 'cc-one@t'),
  ('acac0000-0000-0000-0000-000000000003', 'cc-two@t');

insert into public.profiles (id, email, display_name, username, feed_activated_at) values
  ('acac0000-0000-0000-0000-000000000001', 'cc-owner@t', 'Owner', 'cc_owner', now()),
  ('acac0000-0000-0000-0000-000000000002', 'cc-one@t', 'One', 'cc_one', now()),
  ('acac0000-0000-0000-0000-000000000003', 'cc-two@t', 'Two', 'cc_two', now());

insert into public.user_ratings (user_id, media_type, tmdb_id, rating)
values ('acac0000-0000-0000-0000-000000000001', 'movie', 5150, 8);

set request.jwt.claim.sub = 'acac0000-0000-0000-0000-000000000001';
select public.notification_inbox_activate('UTC');
