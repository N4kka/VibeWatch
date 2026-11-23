-- Notification inbox: projection, like groups, revisions, snapshot reads, settings, privacy.
--
-- Run through supabase/tests/run.sh. A failed assertion stops everything.

\set ON_ERROR_STOP on
\set QUIET 1
\pset pager off
\pset tuples_only on
\pset footer off

begin;
set local timezone = 'UTC';

insert into auth.users (id, email) values
  ('abab0000-0000-0000-0000-000000000001', 'owner@t'),
  ('abab0000-0000-0000-0000-000000000002', 'liker2@t'),
  ('abab0000-0000-0000-0000-000000000003', 'liker3@t'),
  ('abab0000-0000-0000-0000-000000000004', 'private4@t'),
  ('abab0000-0000-0000-0000-000000000006', 'other6@t');

insert into public.profiles (id, email, display_name) values
  ('abab0000-0000-0000-0000-000000000001', 'owner@t', 'Owner'),
  ('abab0000-0000-0000-0000-000000000002', 'liker2@t', 'Liker Two'),
  ('abab0000-0000-0000-0000-000000000003', 'liker3@t', 'Liker Three'),
  ('abab0000-0000-0000-0000-000000000004', 'private4@t', 'Private Four'),
  ('abab0000-0000-0000-0000-000000000006', 'other6@t', 'Other Six');

update public.profiles set username = 'inbox_owner' where id = 'abab0000-0000-0000-0000-000000000001';
update public.profiles set username = 'inbox_liker2' where id = 'abab0000-0000-0000-0000-000000000002';
update public.profiles set username = 'inbox_liker3' where id = 'abab0000-0000-0000-0000-000000000003';
update public.profiles set username = 'inbox_private4', is_profile_public = false
 where id = 'abab0000-0000-0000-0000-000000000004';
update public.profiles set username = 'inbox_other6' where id = 'abab0000-0000-0000-0000-000000000006';
update public.profiles set feed_activated_at = now() where id::text like 'abab0000-%';

insert into public.user_notification_preferences (user_id, continue_watching, streak_reminder, timezone)
values ('abab0000-0000-0000-0000-000000000001', true, false, 'Europe/Rome');

insert into public.user_ratings (user_id, media_type, tmdb_id, rating) values
  ('abab0000-0000-0000-0000-000000000001', 'movie', 4242, 9);

create temp table fx as
  select (select id from public.activities
           where user_id = 'abab0000-0000-0000-0000-000000000001'
             and group_key = 'rated:movie:4242') as post;
grant select on fx to authenticated, anon;

\echo ''
\echo '=== history before activation starts read'

insert into public.notifications (user_id, notification_type, title, body, media_id, media_type,
  template_key, template_params)
values ('abab0000-0000-0000-0000-000000000001', 'new_release', 'New release', 'X is out now.',
  603, 'movie', 'new_release', '{"title":"X"}');

select t.eq((select count(*) from public.notification_inbox
              where user_id = 'abab0000-0000-0000-0000-000000000001' and kind = 'new_release'),
            1::bigint, 'a queue insert is projected even before activation');
select t.is_true((select n.inbox_item_id is not null and n.inbox_revision is not null
                    from public.notifications n
                   where n.user_id = 'abab0000-0000-0000-0000-000000000001'
                     and n.notification_type = 'new_release'),
            'the queue row links the item and the represented revision');

set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000001';
select t.eq((public.notification_inbox_activate('America/New_York') ->> 'unread_count')::int, 0,
            'activation makes earlier history read');
select t.eq((select timezone from public.notification_inbox_accounts
              where user_id = 'abab0000-0000-0000-0000-000000000001'), 'Europe/Rome',
            'grouping timezone is seeded from the server preference first');
select t.eq((select activated_at from public.notification_inbox_accounts
              where user_id = 'abab0000-0000-0000-0000-000000000001') is not null, true,
            'the account is activated');
select t.eq((public.notification_inbox_activate(null) -> 'settings' ->> 'streak_reminder')::boolean, false,
            'reminder choices are seeded from the server preferences (explicit streak opt-in kept)');

\echo ''
\echo '=== comments: one card each, delivery dedup unchanged'

set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000002';
select public.add_activity_comment((select post from fx), 'First!', 'cccc0000-0000-0000-0000-000000000001');
select public.add_activity_comment((select post from fx), 'Second', 'cccc0000-0000-0000-0000-000000000002');
set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000003';
select public.add_activity_comment((select post from fx), 'Third', 'cccc0000-0000-0000-0000-000000000003');

select t.eq((select count(*) from public.notification_inbox
              where user_id = 'abab0000-0000-0000-0000-000000000001' and kind = 'activity_commented'),
            3::bigint, 'every eligible comment has its own inbox card');
select t.eq((select count(*) from public.notifications
              where user_id = 'abab0000-0000-0000-0000-000000000001'
                and notification_type = 'activity_commented'),
            1::bigint, 'push delivery keeps one comment row per post and day');
select t.eq((select count(*) from public.notification_inbox
              where user_id = 'abab0000-0000-0000-0000-000000000001' and kind = 'activity_commented'
                and comment_id = 'cccc0000-0000-0000-0000-000000000003'
                and actor_id = 'abab0000-0000-0000-0000-000000000003'),
            1::bigint, 'the card targets the exact comment and stable actor');

set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000001';
select public.add_activity_comment((select post from fx), 'My own reply', 'cccc0000-0000-0000-0000-000000000004');
select t.eq((select count(*) from public.notification_inbox
              where user_id = 'abab0000-0000-0000-0000-000000000001' and kind = 'activity_commented'),
            3::bigint, 'own comments are not notified');
select t.eq((public.notification_inbox_sync(0, null, 100) ->> 'unread_count')::int, 3,
            'new comments after activation are unread');

\echo ''
\echo '=== likes: one group per post and day, distinct active members'

set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000002';
select public.toggle_activity_like((select post from fx), 'dddd0000-0000-0000-0000-000000000002');
set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000003';
select public.toggle_activity_like((select post from fx), 'dddd0000-0000-0000-0000-000000000003');

create temp table grp as
  select id from public.notification_inbox
   where user_id = 'abab0000-0000-0000-0000-000000000001' and kind = 'activity_liked';
select t.eq((select count(*) from grp), 1::bigint, 'two likes on the same day form one group');
select t.eq((select member_count from public.notification_inbox where id = (select id from grp)), 2,
            'the group counts two distinct people');
select t.eq((select count(*) from public.notifications
              where user_id = 'abab0000-0000-0000-0000-000000000001'
                and notification_type = 'activity_liked'),
            1::bigint, 'like delivery keeps one row per post and day');
select t.eq((select bucket_start from public.notification_inbox where id = (select id from grp)),
            (now() at time zone 'Europe/Rome')::date::timestamp at time zone 'Europe/Rome',
            'the group day starts at the account''s local midnight');
select t.eq((select bucket_end from public.notification_inbox where id = (select id from grp)),
            ((now() at time zone 'Europe/Rome')::date + 1)::timestamp at time zone 'Europe/Rome',
            'and ends at the next one');

-- Read the group, then an unlike and a re-like by the same person: count changes, no attention.
set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000001';
select public.notification_inbox_acknowledge(jsonb_build_array(jsonb_build_object(
  'id', (select id from grp),
  'revision', (select attention_revision from public.notification_inbox where id = (select id from grp)))));
create temp table seen as
  select attention_revision, revision from public.notification_inbox where id = (select id from grp);

set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000003';
select public.toggle_activity_like((select post from fx));
select t.eq((select member_count from public.notification_inbox where id = (select id from grp)), 1,
            'an unlike lowers the count');
select t.eq((select attention_revision from public.notification_inbox where id = (select id from grp)),
            (select attention_revision from seen), 'an unlike is not an attention event');
select t.is_true((select revision > (select revision from seen)
                    from public.notification_inbox where id = (select id from grp)),
            'but it is a state change other devices receive');
select public.toggle_activity_like((select post from fx));
select t.eq((select member_count from public.notification_inbox where id = (select id from grp)), 2,
            're-like restores the membership');
select t.eq((select attention_revision from public.notification_inbox where id = (select id from grp)),
            (select attention_revision from seen), 're-like does not resurface a read group');

set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000004';
select public.toggle_activity_like((select post from fx), 'dddd0000-0000-0000-0000-000000000004');
select t.is_true((select attention_revision > (select attention_revision from seen)
                    from public.notification_inbox where id = (select id from grp)),
            'a new distinct like makes the read group unread again');
select t.eq((select member_count from public.notification_inbox where id = (select id from grp)), 3,
            'and the count is three distinct people');

-- Dismissed group stays hidden for its day, even with new likes.
set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000001';
select public.notification_inbox_dismiss(array[(select id from grp)]);
set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000006';
select public.toggle_activity_like((select post from fx), 'dddd0000-0000-0000-0000-000000000006');
select t.is_true((select dismissed_at is not null from public.notification_inbox where id = (select id from grp)),
            'a dismissed group stays dismissed for that day');
select t.eq((select count(*) from public.notification_inbox
              where user_id = 'abab0000-0000-0000-0000-000000000001' and kind = 'activity_liked'),
            1::bigint, 'no second group appears for the same day');

-- Zero-member groups survive invisible, so a re-like cannot bypass dismissal or read state.
set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000002';
select public.toggle_activity_like((select post from fx));
set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000003';
select public.toggle_activity_like((select post from fx));
set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000004';
select public.toggle_activity_like((select post from fx));
set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000006';
select public.toggle_activity_like((select post from fx));
select t.eq((select member_count from public.notification_inbox where id = (select id from grp)), 0,
            'all unliked: zero members');
select t.eq((select count(*) from public.notification_inbox where id = (select id from grp)), 1::bigint,
            'the zero-member group is kept, not destroyed');

-- A later day opens a new group; the earlier day's membership is not revived.
update public.notification_inbox
   set bucket_start = bucket_start - interval '1 day', bucket_end = now() - interval '1 second'
 where id = (select id from grp);
set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000002';
select public.toggle_activity_like((select post from fx));
select t.eq((select count(*) from public.notification_inbox
              where user_id = 'abab0000-0000-0000-0000-000000000001' and kind = 'activity_liked'),
            2::bigint, 'a re-like on a later day opens a new group');
select t.eq((select member_count from public.notification_inbox where id = (select id from grp)), 0,
            'the earlier group keeps its inactive membership');
select t.is_true((select bucket_start >= (select bucket_end from public.notification_inbox where id = (select id from grp))
                    from public.notification_inbox
                   where user_id = 'abab0000-0000-0000-0000-000000000001' and kind = 'activity_liked'
                     and id <> (select id from grp)),
            'the new interval never reopens the previous one');

\echo ''
\echo '=== revisions: stale reads, snapshot mark-all, dismissal wins'

set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000001';
create temp table snap as
  select (public.notification_inbox_sync(0, null, 100) ->> 'revision')::bigint as rev;

set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000003';
select public.add_activity_comment((select post from fx), 'Late arrival', 'cccc0000-0000-0000-0000-000000000005');

set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000001';
select t.eq((public.notification_inbox_mark_all_read((select rev from snap)) ->> 'unread_count')::int, 1,
            'mark-all covers the observed snapshot; the later comment stays unread');
select t.eq((public.notification_inbox_mark_all_read(999999) ->> 'read_through')::bigint,
            (select revision from public.notification_inbox_accounts
              where user_id = 'abab0000-0000-0000-0000-000000000001'),
            'mark-all never reads beyond the published revision');

-- An old push acknowledges only what it represented.
set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000004';
select public.toggle_activity_like((select post from fx));
create temp table g2 as
  select id, attention_revision from public.notification_inbox
   where user_id = 'abab0000-0000-0000-0000-000000000001' and kind = 'activity_liked'
     and id <> (select id from grp);
set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000001';
select public.notification_inbox_acknowledge(jsonb_build_array(jsonb_build_object(
  'id', (select id from g2), 'revision', (select attention_revision from g2) - 1)));
select t.is_true((select attention_revision > acked_revision from public.notification_inbox
                   where id = (select id from g2)),
            'a stale acknowledgement never consumes a later revision');
select public.notification_inbox_acknowledge(jsonb_build_array(jsonb_build_object(
  'id', (select id from g2), 'revision', (select attention_revision from g2))));
select t.eq((select acked_revision from public.notification_inbox where id = (select id from g2)),
            (select attention_revision from g2), 'the observed revision is acknowledged');
create temp table before_retry as
  select revision from public.notification_inbox where id = (select id from g2);
select public.notification_inbox_acknowledge(jsonb_build_array(jsonb_build_object(
  'id', (select id from g2), 'revision', (select attention_revision from g2))));
select t.eq((select revision from public.notification_inbox where id = (select id from g2)),
            (select revision from before_retry), 'a retried acknowledgement is a no-op');

select public.notification_inbox_dismiss(array[(select id from g2)]);
select public.notification_inbox_acknowledge(jsonb_build_array(jsonb_build_object(
  'id', (select id from g2), 'revision', 999999)));
select t.is_true((select dismissed_at is not null from public.notification_inbox where id = (select id from g2)),
            'dismissal wins over a later cross-device read');

select t.rejects($q$select public.notification_inbox_dismiss(
  (select array_agg(gen_random_uuid()) from generate_series(1, 101)))$q$,
  'dismiss batches are bounded');
select t.rejects($q$select public.notification_inbox_hydrate(
  (select array_agg(gen_random_uuid()) from generate_series(1, 51)))$q$,
  'hydration batches are bounded');

\echo ''
\echo '=== sync: bounded pages, ties on a batch revision, generic metadata only'

select t.eq(jsonb_array_length(public.notification_inbox_sync(0, null, 2) -> 'items'), 2,
            'page size is honoured');
select t.eq(jsonb_array_length(public.notification_inbox_sync(0, null, 1000) -> 'items') <= 100, true,
            'page size is capped');
do $$
declare
  v_cursor_rev bigint := 0;
  v_cursor_id uuid := null;
  v_page jsonb;
  v_seen int := 0;
begin
  loop
    v_page := public.notification_inbox_sync(v_cursor_rev, v_cursor_id, 1);
    exit when jsonb_array_length(v_page -> 'items') = 0;
    v_seen := v_seen + 1;
    v_cursor_rev := (v_page -> 'items' -> 0 ->> 'revision')::bigint;
    v_cursor_id := (v_page -> 'items' -> 0 ->> 'id')::uuid;
  end loop;
  perform t.eq(v_seen::bigint,
    (select count(*) from public.notification_inbox
      where user_id = 'abab0000-0000-0000-0000-000000000001' and expires_at > now()),
    'keyset paging over (revision, id) visits every item exactly once');
end $$;
select t.is_true(not exists (
  select 1 from jsonb_array_elements(public.notification_inbox_sync(0, null, 100) -> 'items') e
   where e ->> 'kind' in ('activity_liked', 'activity_commented', 'new_follower')
     and (e ? 'actor_id' or e -> 'template_params' <> 'null'::jsonb)),
  'social metadata carries no actor identity or text');

\echo ''
\echo '=== hydration: privacy and moderation gates'

create temp table hy as
  select public.notification_inbox_hydrate(array(
    select id from public.notification_inbox
     where user_id = 'abab0000-0000-0000-0000-000000000001'
       and kind in ('activity_commented', 'activity_liked'))) as cards;
select t.is_true(exists (
  select 1 from jsonb_array_elements((select cards from hy)) c
   where c -> 'comment' ->> 'content' = 'Third' and c -> 'actor' ->> 'username' = 'inbox_liker3'),
  'a visible comment is hydrated with its public author');

insert into public.user_blocks (id, user_id, blocked_user_id)
values (gen_random_uuid(), 'abab0000-0000-0000-0000-000000000001', 'abab0000-0000-0000-0000-000000000003');
select t.is_true(not exists (
  select 1 from jsonb_array_elements(public.notification_inbox_hydrate(array(
    select id from public.notification_inbox
     where user_id = 'abab0000-0000-0000-0000-000000000001' and kind = 'activity_commented'))) c
   where c -> 'comment' ->> 'content' in ('Third', 'Late arrival')
      or c -> 'actor' ->> 'username' = 'inbox_liker3'),
  'a blocked author''s comments and identity are withheld');

set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000004';
select public.add_activity_comment((select post from fx), 'Private hello', 'cccc0000-0000-0000-0000-000000000006');
set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000001';
select t.is_true(exists (
  select 1 from jsonb_array_elements(public.notification_inbox_hydrate(array(
    select id from public.notification_inbox where comment_id = 'cccc0000-0000-0000-0000-000000000006'))) c
   where c -> 'actor' = 'null'::jsonb and c -> 'comment' ->> 'content' = 'Private hello'),
  'a private author''s comment is shown without naming them');

set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000002';
select public.delete_activity_comment('cccc0000-0000-0000-0000-000000000001');
set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000001';
select t.eq((select (c ->> 'available')::boolean from jsonb_array_elements(public.notification_inbox_hydrate(array(
    select id from public.notification_inbox where comment_id = 'cccc0000-0000-0000-0000-000000000001'))) c),
            false, 'a removed comment is unavailable');

set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000006';
select t.eq(jsonb_array_length(public.notification_inbox_hydrate(array(
    select id from public.notification_inbox where user_id = 'abab0000-0000-0000-0000-000000000001'))), 0,
            'another account cannot hydrate the owner''s items');
select t.eq((public.notification_inbox_sync(0, null, 100) -> 'items'), '[]'::jsonb,
            'another account syncs only its own inbox');
select public.notification_inbox_dismiss(array(
  select id from public.notification_inbox where user_id = 'abab0000-0000-0000-0000-000000000001'));
select t.eq((select count(*) from public.notification_inbox
              where user_id = 'abab0000-0000-0000-0000-000000000001' and dismissed_at is not null
                and id <> (select id from grp) and id <> (select id from g2)),
            0::bigint, 'another account cannot dismiss the owner''s items');

\echo ''
\echo '=== followers: stable identity, existing re-follow protection'

insert into public.user_follows (follower_id, followee_id)
values ('abab0000-0000-0000-0000-000000000002', 'abab0000-0000-0000-0000-000000000001');
update public.user_follows set deleted_at = now()
 where follower_id = 'abab0000-0000-0000-0000-000000000002';
update public.user_follows set deleted_at = null
 where follower_id = 'abab0000-0000-0000-0000-000000000002';
select t.eq((select count(*) from public.notification_inbox
              where user_id = 'abab0000-0000-0000-0000-000000000001' and kind = 'new_follower'
                and actor_id = 'abab0000-0000-0000-0000-000000000002'),
            1::bigint, 'a quick unfollow/refollow does not repeat the card');

update public.profiles set username = 'inbox_renamed' where id = 'abab0000-0000-0000-0000-000000000002';
set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000001';
select t.eq(public.get_public_profile_by_id('abab0000-0000-0000-0000-000000000002') ->> 'username',
            'inbox_renamed', 'the follower resolves by UUID after a rename');
select t.eq((public.get_public_profile_by_id('abab0000-0000-0000-0000-000000000004') ->> 'found')::boolean,
            false, 'a private profile is not exposed by UUID');
select t.eq((public.get_public_profile_by_id('abab0000-0000-0000-0000-000000000003') ->> 'found')::boolean,
            false, 'nor a blocked one');

\echo ''
\echo '=== comment anchor: bounded, gated'

select t.eq((select count(*) from public.get_activity_comment_anchor(
              (select post from fx), 'cccc0000-0000-0000-0000-000000000006')), 1::bigint,
            'a top-level target returns itself');
set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000006';
select public.add_activity_comment((select post from fx), 'Reply', 'cccc0000-0000-0000-0000-000000000007',
                                   'cccc0000-0000-0000-0000-000000000006');
set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000001';
select t.eq((select array_agg(comment_id order by created_at, comment_id)::text
               from public.get_activity_comment_anchor((select post from fx), 'cccc0000-0000-0000-0000-000000000007')),
            '{cccc0000-0000-0000-0000-000000000006,cccc0000-0000-0000-0000-000000000007}',
            'a reply returns its parent and itself');
select t.eq((select count(*) from public.get_activity_comment_anchor(
              (select post from fx), 'cccc0000-0000-0000-0000-000000000003')), 0::bigint,
            'a blocked author''s comment is not anchored');

\echo ''
\echo '=== non-social projection, reminders and settings'

update public.user_notification_preferences set continue_watching = false, streak_reminder = true
 where user_id = 'abab0000-0000-0000-0000-000000000001';
select t.eq((select continue_watching_enabled::text || streak_reminder_enabled::text
               from public.notification_inbox_accounts
              where user_id = 'abab0000-0000-0000-0000-000000000001'), 'truefalse',
            'a legacy delivery upload does not overwrite inbox settings');

insert into public.notifications (user_id, notification_type, title, body, template_key, template_params, thread_id)
values ('abab0000-0000-0000-0000-000000000001', 'streak_reminder', 'Keep your streak', 'x',
        'streak_reminder', '{"days":3}', 'streak');
select t.eq((select count(*) from public.notification_inbox
              where user_id = 'abab0000-0000-0000-0000-000000000001' and kind = 'streak_reminder'),
            0::bigint, 'a disabled inbox reminder is not projected');
select t.eq((select count(*) from public.notifications
              where user_id = 'abab0000-0000-0000-0000-000000000001' and notification_type = 'streak_reminder'),
            1::bigint, 'the delivery row is untouched');

select public.notification_inbox_update_settings(p_streak_reminder => true);
select t.eq((select streak_reminder::text || continue_watching::text from public.user_notification_preferences
              where user_id = 'abab0000-0000-0000-0000-000000000001'), 'truefalse',
            'an inbox reminder edit mirrors only its own delivery switch');
select t.eq(public.notification_inbox_publish_streak('abab0000-0000-0000-0000-000000000001', 4), true,
            'inbox-only streak reminder is published');
select t.eq(public.notification_inbox_publish_streak('abab0000-0000-0000-0000-000000000001', 4), false,
            'once per local day');
select t.eq((select count(*) from public.notifications
              where user_id = 'abab0000-0000-0000-0000-000000000001' and notification_type = 'streak_reminder'),
            1::bigint, 'inbox-only reminders never create a push or email row');

insert into public.notifications (user_id, notification_type, title, body, template_key, template_params, thread_id)
values ('abab0000-0000-0000-0000-000000000001', 'import_done', 'Import finished', 'x', 'import_done',
        '{"episodes":3,"shows":1,"pending":0,"job_id":"eeee0000-0000-0000-0000-000000000001"}', 'import');
select t.eq((select import_job_id from public.notification_inbox
              where user_id = 'abab0000-0000-0000-0000-000000000001' and kind = 'import_done'),
            'eeee0000-0000-0000-0000-000000000001'::uuid, 'import completion carries its job identity');

\echo ''
\echo '=== mark as unread'

create temp table mu as
  select i.id, i.attention_at,
         (select id from public.notification_inbox
           where user_id = i.user_id and kind = 'import_done') as fresh
    from public.notification_inbox i
   where i.user_id = 'abab0000-0000-0000-0000-000000000001' and i.kind = 'new_release';
create temp view mu_state as
  select i.id, i.attention_revision, i.revision, i.attention_at, i.dismissed_at,
         i.attention_revision > greatest(i.acked_revision, a.read_through) as unread
    from public.notification_inbox i join public.notification_inbox_accounts a using (user_id);
create temp table mu_before as select (public.notification_inbox_sync(0, null, 1) ->> 'unread_count')::int as n;

select t.is_true(not (select unread from mu_state where id = (select id from mu)),
                 'history read through the account watermark starts read');
select t.eq((public.notification_inbox_mark_unread(array[(select id from mu)]) ->> 'unread_count')::int,
            (select n from mu_before) + 1, 'mark unread adds the item to the unread count');
select t.is_true((select unread from mu_state where id = (select id from mu)),
                 'an item read through the watermark becomes unread');
select t.eq((select attention_at from mu_state where id = (select id from mu)), (select attention_at from mu),
            'it stays in its place in the list');

create temp table mu_rev as select revision from mu_state where id = (select fresh from mu);
select public.notification_inbox_mark_unread(array[(select fresh from mu)]);
select t.eq((select revision from mu_state where id = (select fresh from mu)), (select revision from mu_rev),
            'an already unread item is left alone');

select public.notification_inbox_acknowledge(jsonb_build_array(jsonb_build_object(
  'id', (select id from mu), 'revision', (select attention_revision from mu_state where id = (select id from mu)))));
select t.is_true(not (select unread from mu_state where id = (select id from mu)),
                 'a later read clears it again');

set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000006';
select public.notification_inbox_mark_unread(array[(select id from mu)]);
set local request.jwt.claim.sub = 'abab0000-0000-0000-0000-000000000001';
select t.is_true(not (select unread from mu_state where id = (select id from mu)),
                 'another account cannot mark it unread');

select t.is_true(not (select unread from mu_state where id = (select id from g2)), 'a dismissed item is not unread');
select public.notification_inbox_mark_unread(array[(select id from g2)]);
select t.is_true((select dismissed_at is not null and not unread from mu_state where id = (select id from g2)),
                 'dismissal wins over mark unread');
select t.rejects($q$select public.notification_inbox_mark_unread(
  (select array_agg(gen_random_uuid()) from generate_series(1, 101)))$q$, 'mark unread batches are bounded');

\echo ''
\echo '=== retention: 90 days from creation, read or not'

update public.notification_inbox set expires_at = now() - interval '1 second'
 where user_id = 'abab0000-0000-0000-0000-000000000001' and kind = 'new_release';
select t.is_true(not exists (
  select 1 from jsonb_array_elements(public.notification_inbox_sync(0, null, 100) -> 'items') e
   where e ->> 'kind' = 'new_release'), 'expired items are filtered at query time');
select public.notifications_retention_sweep();
select t.eq((select count(*) from public.notification_inbox
              where user_id = 'abab0000-0000-0000-0000-000000000001' and kind = 'new_release'),
            0::bigint, 'the sweep removes expired items');
select t.is_true((select inbox_item_id is null from public.notifications
                   where user_id = 'abab0000-0000-0000-0000-000000000001' and notification_type = 'new_release'),
            'inbox expiry does not delete the delivery row');
select t.is_true((select expires_at = created_at + interval '90 days' from public.notification_inbox
                   where id = (select id from g2)),
            'group activity never extends expiry');

\echo ''
\echo '=== grants: RPC-only for clients'

set local role authenticated;
select t.rejects($q$select 1 from public.notification_inbox limit 1$q$, 'no direct read of inbox rows');
select t.rejects($q$update public.notification_inbox set acked_revision = 0$q$, 'no direct write');
select t.rejects($q$select 1 from public.notification_inbox_like_members limit 1$q$, 'no direct read of members');
select t.rejects($q$select public.notification_inbox_publish_streak('abab0000-0000-0000-0000-000000000001', 1)$q$,
                 'producers are service-only');
select t.is_true((public.notification_inbox_sync(0, null, 1) ? 'revision'), 'authenticated syncs through the RPC');
reset role;

set local role anon;
select t.rejects($q$select public.notification_inbox_sync(0, null, 1)$q$, 'anon cannot sync');
select t.rejects($q$select public.notification_inbox_activate(null)$q$, 'anon cannot activate');
select t.rejects($q$select public.notification_inbox_mark_unread(array[gen_random_uuid()])$q$,
                 'anon cannot mark unread');
reset role;

rollback;
