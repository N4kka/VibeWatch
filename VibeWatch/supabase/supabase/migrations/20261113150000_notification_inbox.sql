-- Notification inbox: an account-scoped projection kept apart from the delivery queue.
--
-- `notifications` stays the delivery queue (caps, digests, cooldowns, retention). The inbox has
-- its own rows, like-group membership and per-account state. Every publication and every
-- account-wide read runs while holding the account row lock and allocates its revision inside
-- that lock, so a committed account revision R implies every item revision <= R is committed.

create table public.notification_inbox_accounts (
  user_id uuid primary key references auth.users(id) on delete cascade,
  revision bigint not null default 0,
  read_through bigint not null default 0,
  activated_at timestamptz,
  timezone text,
  continue_watching_enabled boolean,
  streak_reminder_enabled boolean,
  created_at timestamptz not null default now(),
  constraint notification_inbox_accounts_read_through check (read_through between 0 and revision)
);

create table public.notification_inbox (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  kind text not null,
  source_key text not null,
  activity_id uuid,
  comment_id uuid,
  actor_id uuid,
  media_type text,
  media_id integer,
  import_job_id uuid,
  template_key text,
  template_params jsonb,
  bucket_start timestamptz,
  bucket_end timestamptz,
  member_count integer not null default 0,
  legacy boolean not null default false,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,
  revision bigint not null,
  attention_revision bigint not null,
  attention_at timestamptz not null,
  acked_revision bigint not null default 0,
  dismissed_at timestamptz,
  constraint notification_inbox_source unique (user_id, source_key),
  constraint notification_inbox_kind check (kind = any (array[
    'new_availability', 'new_release', 'episode_aired', 'continue_watching', 'streak_reminder',
    'import_done', 'new_follower', 'activity_liked', 'activity_commented'])),
  constraint notification_inbox_member_count check (member_count >= 0),
  constraint notification_inbox_like_bucket check (
    kind <> 'activity_liked' or legacy or (bucket_start is not null and bucket_end > bucket_start))
);

create index notification_inbox_sync on public.notification_inbox (user_id, revision, id);
create index notification_inbox_unread on public.notification_inbox (user_id, attention_revision)
  where dismissed_at is null;
create index notification_inbox_open_like on public.notification_inbox (user_id, activity_id, bucket_end)
  where kind = 'activity_liked' and not legacy;
create index notification_inbox_expiry on public.notification_inbox (expires_at);

create table public.notification_inbox_like_members (
  item_id uuid not null references public.notification_inbox(id) on delete cascade,
  actor_id uuid not null,
  like_id uuid not null,
  active boolean not null default true,
  liked_at timestamptz not null default now(),
  primary key (item_id, actor_id)
);

create index notification_inbox_like_members_active on public.notification_inbox_like_members (actor_id)
  where active;

alter table public.notification_inbox_accounts enable row level security;
alter table public.notification_inbox enable row level security;
alter table public.notification_inbox_like_members enable row level security;
revoke all on public.notification_inbox_accounts, public.notification_inbox,
  public.notification_inbox_like_members from anon, authenticated;
grant all on public.notification_inbox_accounts, public.notification_inbox,
  public.notification_inbox_like_members to service_role;

alter table public.notifications
  add column inbox_item_id uuid references public.notification_inbox(id) on delete set null,
  add column inbox_revision bigint;

-- Internal helpers -----------------------------------------------------------------------------

create function public.notification_inbox_valid_timezone(p_timezone text)
returns text language plpgsql stable as $$
begin
  if p_timezone is null or btrim(p_timezone) = '' then
    return null;
  end if;
  perform now() at time zone p_timezone;
  return p_timezone;
exception when others then
  return null;
end $$;

create function public.notification_inbox_lock(p_user uuid)
returns public.notification_inbox_accounts
language plpgsql security definer set search_path = public as $$
declare
  v_account public.notification_inbox_accounts;
begin
  insert into public.notification_inbox_accounts (user_id) values (p_user)
  on conflict (user_id) do nothing;
  select * into v_account from public.notification_inbox_accounts
   where user_id = p_user for update;
  return v_account;
end $$;

create function public.notification_inbox_next_revision(p_user uuid)
returns bigint language sql security definer set search_path = public as $$
  update public.notification_inbox_accounts set revision = revision + 1
   where user_id = p_user
  returning revision;
$$;

create function public.notification_inbox_timezone(p_user uuid)
returns text language sql stable security definer set search_path = public as $$
  select coalesce(
    (select a.timezone from public.notification_inbox_accounts a
      where a.user_id = p_user and a.activated_at is not null),
    (select public.notification_inbox_valid_timezone(p.timezone)
       from public.user_notification_preferences p where p.user_id = p_user),
    'UTC');
$$;

-- Before activation the account's delivery switch stands in; afterwards only the inbox setting
-- counts, so a legacy client's full preference upload cannot change inbox generation.
create function public.notification_inbox_reminder_enabled(p_user uuid, p_kind text)
returns boolean language sql stable security definer set search_path = public as $$
  select case
    when a.activated_at is not null then
      case p_kind when 'continue_watching' then a.continue_watching_enabled
                  when 'streak_reminder' then a.streak_reminder_enabled end
    else
      case p_kind when 'continue_watching' then coalesce(p.continue_watching, true)
                  when 'streak_reminder' then coalesce(p.streak_reminder, false) end
  end
  from (select 1) one
  left join public.notification_inbox_accounts a on a.user_id = p_user
  left join public.user_notification_preferences p on p.user_id = p_user;
$$;

-- Publishes one item under the account lock. Returns the item id, or null when the source key
-- was already published.
create function public.notification_inbox_publish(
  p_user uuid, p_kind text, p_source_key text,
  p_activity_id uuid default null, p_comment_id uuid default null, p_actor_id uuid default null,
  p_media_type text default null, p_media_id integer default null, p_import_job_id uuid default null,
  p_template_key text default null, p_template_params jsonb default null,
  p_created_at timestamptz default now())
returns table (item_id uuid, item_revision bigint)
language plpgsql security definer set search_path = public as $$
begin
  perform public.notification_inbox_lock(p_user);
  if exists (select 1 from public.notification_inbox i
              where i.user_id = p_user and i.source_key = p_source_key) then
    return;
  end if;
  item_revision := public.notification_inbox_next_revision(p_user);
  insert into public.notification_inbox as i
    (user_id, kind, source_key, activity_id, comment_id, actor_id, media_type, media_id,
     import_job_id, template_key, template_params, created_at, expires_at,
     revision, attention_revision, attention_at)
  values
    (p_user, p_kind, p_source_key, p_activity_id, p_comment_id, p_actor_id, p_media_type, p_media_id,
     p_import_job_id, p_template_key, p_template_params, p_created_at, p_created_at + interval '90 days',
     item_revision, item_revision, p_created_at)
  returning i.id into item_id;
  return next;
end $$;

create function public.notification_inbox_ensure_active(p_user uuid, p_timezone text default null)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_account public.notification_inbox_accounts;
  v_timezone text := public.notification_inbox_valid_timezone(p_timezone);
begin
  if exists (select 1 from public.notification_inbox_accounts a
              where a.user_id = p_user and a.activated_at is not null
                and (v_timezone is null or a.timezone = v_timezone)) then
    return;
  end if;

  v_account := public.notification_inbox_lock(p_user);
  if v_account.activated_at is null then
    update public.notification_inbox_accounts a set
      activated_at = now(),
      read_through = a.revision,
      continue_watching_enabled = coalesce(p.continue_watching, true),
      streak_reminder_enabled = coalesce(p.streak_reminder, false),
      timezone = coalesce(public.notification_inbox_valid_timezone(p.timezone), v_timezone, 'UTC')
    from (select 1) one
    left join public.user_notification_preferences p on p.user_id = p_user
    where a.user_id = p_user;
  elsif v_timezone is not null then
    update public.notification_inbox_accounts set timezone = v_timezone where user_id = p_user;
  end if;
end $$;

create function public.notification_inbox_item_visible(i public.notification_inbox)
returns boolean language sql immutable as $$
  select i.kind <> 'activity_liked' or i.legacy or i.member_count > 0;
$$;

create function public.notification_inbox_state(p_user uuid)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'revision', a.revision,
    'read_through', a.read_through,
    'activated_at', a.activated_at,
    'server_time', now(),
    'timezone', a.timezone,
    'settings', jsonb_build_object(
      'continue_watching', a.continue_watching_enabled,
      'streak_reminder', a.streak_reminder_enabled),
    'unread_count', (
      select count(*) from public.notification_inbox i
       where i.user_id = p_user
         and i.dismissed_at is null
         and i.expires_at > now()
         and public.notification_inbox_item_visible(i)
         and i.attention_revision > greatest(i.acked_revision, a.read_through)))
  from public.notification_inbox_accounts a
  where a.user_id = p_user;
$$;

create function public.notification_inbox_require_user()
returns uuid language plpgsql stable as $$
declare
  v_uid uuid := (select auth.uid());
begin
  if v_uid is null then
    raise exception 'unauthenticated' using errcode = '28000';
  end if;
  return v_uid;
end $$;

-- Social producers ---------------------------------------------------------------------------

create or replace function public.tg_activity_comments_notify()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_owner  uuid;
  v_title  text;
  v_handle text;
  v_item   uuid;
  v_rev    bigint;
begin
  if new.deleted_at is not null then
    return null;
  end if;

  select a.user_id, a.title into v_owner, v_title
    from public.activities a
   where a.id = new.activity_id and a.deleted_at is null;
  if v_owner is null or v_owner = new.user_id then
    return null;
  end if;

  -- Every eligible comment gets its own card, before the delivery gate below.
  select p.item_id, p.item_revision into v_item, v_rev
    from public.notification_inbox_publish(
      v_owner, 'activity_commented', 'comment:' || new.id,
      p_activity_id => new.activity_id, p_comment_id => new.id, p_actor_id => new.user_id) p;

  if exists (
       select 1 from public.notifications n
        where n.user_id = v_owner
          and n.notification_type = 'activity_commented'
          and n.thread_id = 'social:' || new.activity_id
          and n.created_at >= date_trunc('day', now())
     ) then
    return null;
  end if;

  select coalesce('@' || p.username::text, p.display_name)
    into v_handle
    from public.profiles p
   where p.id = new.user_id
     and p.deleted_at is null
     and p.is_profile_public
     and p.username is not null;

  insert into public.notifications
    (user_id, notification_type, title, body, category, thread_id,
     template_key, template_params, inbox_item_id, inbox_revision)
  values
    (v_owner, 'activity_commented', 'New comment',
     coalesce(v_handle, 'Someone') || ' commented on your activity'
       || coalesce(' about ' || v_title, '') || '.',
     'social', 'social:' || new.activity_id,
     case when v_title is null then 'activity_commented' else 'activity_commented_about' end,
     jsonb_build_object('name', coalesce(v_handle, ''), 'title', coalesce(v_title, '')),
     v_item, v_rev);

  return null;
end $$;

create or replace function public.tg_activity_likes_notify()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_owner    uuid;
  v_title    text;
  v_handle   text;
  v_group    public.notification_inbox;
  v_member   public.notification_inbox_like_members;
  v_rev      bigint;
  v_timezone text;
  v_day      date;
  v_start    timestamptz;
  v_end      timestamptz;
  v_row      public.activity_likes;
  v_unlike   boolean;
begin
  if tg_op = 'DELETE' then
    if old.deleted_at is not null then
      return null;
    end if;
    v_row := old;
    v_unlike := true;
  else
    v_row := new;
    v_unlike := new.deleted_at is not null;
    if v_unlike and (tg_op = 'INSERT' or old.deleted_at is not null) then
      return null;
    end if;
  end if;

  -- Unlike (tombstone or deletion): the active membership leaves its group without attention.
  if v_unlike then
    select a.user_id into v_owner from public.activities a where a.id = v_row.activity_id;
    if v_owner is null
       or not exists (select 1 from public.notification_inbox_accounts where user_id = v_owner) then
      return null;
    end if;
    perform 1 from public.notification_inbox_accounts where user_id = v_owner for update;
    if not exists (
         select 1 from public.notification_inbox i
           join public.notification_inbox_like_members m on m.item_id = i.id
          where i.user_id = v_owner and i.kind = 'activity_liked' and not i.legacy
            and i.activity_id = v_row.activity_id and m.actor_id = v_row.user_id and m.active) then
      return null;
    end if;
    v_rev := public.notification_inbox_next_revision(v_owner);
    with gone as (
      update public.notification_inbox_like_members m set active = false
        from public.notification_inbox i
       where m.item_id = i.id and i.user_id = v_owner and i.kind = 'activity_liked'
         and not i.legacy and i.activity_id = v_row.activity_id
         and m.actor_id = v_row.user_id and m.active
      returning m.item_id)
    update public.notification_inbox i
       set member_count = i.member_count - 1, revision = v_rev
      from gone where i.id = gone.item_id;
    return null;
  end if;

  if tg_op = 'UPDATE' and old.deleted_at is null then
    return null;
  end if;

  select a.user_id, a.title into v_owner, v_title
    from public.activities a
   where a.id = new.activity_id and a.deleted_at is null;
  if v_owner is null or v_owner = new.user_id then
    return null;
  end if;

  perform public.notification_inbox_lock(v_owner);

  -- The open group for this post wins until its frozen end, whatever the account timezone is now.
  select * into v_group from public.notification_inbox i
   where i.user_id = v_owner and i.kind = 'activity_liked' and not i.legacy
     and i.activity_id = new.activity_id
     and i.bucket_start <= now() and i.bucket_end > now()
   order by i.bucket_start desc
   limit 1;

  if v_group.id is null then
    v_timezone := public.notification_inbox_timezone(v_owner);
    v_day := (now() at time zone v_timezone)::date;
    v_start := v_day::timestamp at time zone v_timezone;
    v_end := (v_day + 1)::timestamp at time zone v_timezone;
    -- Never reopen an interval an earlier group already covered.
    select greatest(v_start, coalesce(max(i.bucket_end), v_start)) into v_start
      from public.notification_inbox i
     where i.user_id = v_owner and i.kind = 'activity_liked' and not i.legacy
       and i.activity_id = new.activity_id;
    v_rev := public.notification_inbox_next_revision(v_owner);
    insert into public.notification_inbox
      (user_id, kind, source_key, activity_id, bucket_start, bucket_end, member_count,
       expires_at, revision, attention_revision, attention_at)
    values
      (v_owner, 'activity_liked',
       'like:' || new.activity_id || ':' || (extract(epoch from v_start) * 1000000)::bigint,
       new.activity_id, v_start, v_end, 1,
       now() + interval '90 days', v_rev, v_rev, now())
    returning * into v_group;
    insert into public.notification_inbox_like_members (item_id, actor_id, like_id)
    values (v_group.id, new.user_id, new.id);
  else
    select * into v_member from public.notification_inbox_like_members m
     where m.item_id = v_group.id and m.actor_id = new.user_id;
    if v_member.item_id is null then
      v_rev := public.notification_inbox_next_revision(v_owner);
      insert into public.notification_inbox_like_members (item_id, actor_id, like_id)
      values (v_group.id, new.user_id, new.id);
      update public.notification_inbox
         set member_count = member_count + 1, revision = v_rev,
             attention_revision = v_rev, attention_at = now()
       where id = v_group.id
      returning * into v_group;
    elsif not v_member.active then
      -- Same person, same group day: back in the count, no second attention event.
      v_rev := public.notification_inbox_next_revision(v_owner);
      update public.notification_inbox_like_members set active = true, like_id = new.id
       where item_id = v_group.id and actor_id = new.user_id;
      update public.notification_inbox
         set member_count = member_count + 1, revision = v_rev
       where id = v_group.id
      returning * into v_group;
    end if;
  end if;

  if exists (
       select 1 from public.notifications n
        where n.user_id = v_owner
          and n.notification_type = 'activity_liked'
          and n.thread_id = 'social:' || new.activity_id
          and n.created_at >= date_trunc('day', now())
     ) then
    return null;
  end if;

  select coalesce('@' || p.username::text, p.display_name)
    into v_handle
    from public.profiles p
   where p.id = new.user_id
     and p.deleted_at is null
     and p.is_profile_public
     and p.username is not null;

  insert into public.notifications
    (user_id, notification_type, title, body, category, thread_id,
     template_key, template_params, inbox_item_id, inbox_revision)
  values
    (v_owner, 'activity_liked', 'New like',
     coalesce(v_handle, 'Someone') || ' liked your activity'
       || coalesce(' about ' || v_title, '') || '.',
     'social', 'social:' || new.activity_id,
     case when v_title is null then 'activity_liked' else 'activity_liked_about' end,
     jsonb_build_object('name', coalesce(v_handle, ''), 'title', coalesce(v_title, '')),
     v_group.id, v_group.attention_revision);

  return null;
end $$;

drop trigger activity_likes_notify on public.activity_likes;
create trigger activity_likes_notify after insert or update or delete on public.activity_likes
  for each row execute function public.tg_activity_likes_notify();

create or replace function public.tg_user_follows_notify()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_handle text;
  v_name   text;
  v_item   uuid;
  v_rev    bigint;
begin
  if new.deleted_at is not null then
    return null;
  end if;
  if tg_op = 'UPDATE' then
    if old.deleted_at is null then
      return null;
    end if;
    if old.deleted_at > now() - interval '7 days' then
      return null;
    end if;
  end if;

  select p.item_id, p.item_revision into v_item, v_rev
    from public.notification_inbox_publish(
      new.followee_id, 'new_follower',
      'follow:' || new.follower_id || ':' || (extract(epoch from now()) * 1000000)::bigint,
      p_actor_id => new.follower_id) p;

  select coalesce('@' || p.username::text, p.display_name)
    into v_handle
    from public.profiles p
   where p.id = new.follower_id
     and p.deleted_at is null
     and p.is_profile_public
     and p.username is not null;

  v_name := coalesce(v_handle, '');

  insert into public.notifications
    (user_id, notification_type, title, body, category, thread_id,
     template_key, template_params, inbox_item_id, inbox_revision)
  values
    (new.followee_id, 'new_follower', 'New follower',
     coalesce(v_handle, 'Someone') || ' started following you on VibeWatch.',
     'social', 'social',
     'new_follower', jsonb_build_object('name', v_name),
     v_item, v_rev);

  return null;
end $$;

-- Non-social producers: one projection path for every queue insert ----------------------------

create function public.tg_notifications_inbox_project()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_job uuid;
begin
  if new.inbox_item_id is not null
     or new.notification_type in ('new_follower', 'activity_liked', 'activity_commented') then
    return new;
  end if;
  if new.notification_type in ('continue_watching', 'streak_reminder')
     and not coalesce(public.notification_inbox_reminder_enabled(new.user_id, new.notification_type), false) then
    return new;
  end if;

  if new.template_params ->> 'job_id' ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    v_job := (new.template_params ->> 'job_id')::uuid;
  end if;

  select p.item_id, p.item_revision into new.inbox_item_id, new.inbox_revision
    from public.notification_inbox_publish(
      new.user_id, new.notification_type, 'queue:' || new.id,
      p_media_type => new.media_type, p_media_id => new.media_id, p_import_job_id => v_job,
      p_template_key => new.template_key, p_template_params => new.template_params,
      p_created_at => coalesce(new.created_at, now())) p;
  return new;
end $$;

create trigger notifications_inbox_project before insert on public.notifications
  for each row execute function public.tg_notifications_inbox_project();

-- Inbox-only reminder for accounts whose push delivery is off but whose inbox reminder is on.
create function public.notification_inbox_publish_streak(p_user uuid, p_days integer)
returns boolean language plpgsql security definer set search_path = public as $$
declare
  v_day  date;
  v_item uuid;
begin
  if not coalesce(public.notification_inbox_reminder_enabled(p_user, 'streak_reminder'), false) then
    return false;
  end if;
  v_day := (now() at time zone public.notification_inbox_timezone(p_user))::date;
  select p.item_id into v_item
    from public.notification_inbox_publish(
      p_user, 'streak_reminder', 'streak:' || v_day,
      p_template_key => 'streak_reminder',
      p_template_params => jsonb_build_object('days', p_days)) p;
  return v_item is not null;
end $$;

-- Client RPCs --------------------------------------------------------------------------------

create function public.notification_inbox_activate(p_timezone text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := public.notification_inbox_require_user();
begin
  perform public.notification_inbox_ensure_active(v_uid, p_timezone);
  return public.notification_inbox_state(v_uid);
end $$;

-- Generic metadata only: social identity and previews come from notification_inbox_hydrate.
create function public.notification_inbox_sync(
  p_after_revision bigint default 0, p_after_id uuid default null, p_limit integer default 50)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_uid   uuid := public.notification_inbox_require_user();
  v_limit integer := least(greatest(coalesce(p_limit, 50), 1), 100);
  v_after bigint := greatest(coalesce(p_after_revision, 0), 0);
  v_state jsonb;
  v_items jsonb;
begin
  perform public.notification_inbox_ensure_active(v_uid);
  v_state := public.notification_inbox_state(v_uid);

  select coalesce(jsonb_agg(row_to_json(page) order by page.revision, page.id), '[]'::jsonb)
    into v_items
    from (
      select i.id, i.kind, i.activity_id, i.comment_id, i.media_type, i.media_id, i.import_job_id,
             case when i.kind in ('new_follower', 'activity_liked', 'activity_commented')
                  then null else i.template_key end as template_key,
             case when i.kind in ('new_follower', 'activity_liked', 'activity_commented')
                  then null else i.template_params end as template_params,
             i.legacy, i.created_at, i.expires_at, i.revision, i.attention_revision,
             i.attention_at, i.acked_revision, i.dismissed_at is not null as dismissed,
             public.notification_inbox_item_visible(i) as visible
        from public.notification_inbox i
       where i.user_id = v_uid
         and i.expires_at > now()
         and (i.revision, i.id) > (v_after, coalesce(p_after_id, 'ffffffff-ffff-ffff-ffff-ffffffffffff'::uuid))
       order by i.revision, i.id
       limit v_limit) page;

  return v_state || jsonb_build_object(
    'items', v_items,
    'has_more', jsonb_array_length(v_items) = v_limit,
    'reset', v_after > (v_state ->> 'revision')::bigint);
end $$;

create function public.notification_inbox_acknowledge(p_items jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := public.notification_inbox_require_user();
  v_rev bigint;
begin
  if jsonb_typeof(p_items) is distinct from 'array' or jsonb_array_length(p_items) > 100 then
    raise exception 'invalid_batch' using errcode = '22023';
  end if;
  perform public.notification_inbox_ensure_active(v_uid);
  perform public.notification_inbox_lock(v_uid);

  -- A read acknowledges the observed revision, never a later one the reader has not seen.
  if exists (
       select 1 from public.notification_inbox i
         join jsonb_array_elements(p_items) e on (e ->> 'id')::uuid = i.id
        where i.user_id = v_uid and i.dismissed_at is null
          and i.acked_revision < least((e ->> 'revision')::bigint, i.attention_revision)) then
    v_rev := public.notification_inbox_next_revision(v_uid);
    update public.notification_inbox i
       set acked_revision = least(b.revision, i.attention_revision), revision = v_rev
      from (select (e ->> 'id')::uuid as id, max((e ->> 'revision')::bigint) as revision
              from jsonb_array_elements(p_items) e group by 1) b
     where b.id = i.id and i.user_id = v_uid and i.dismissed_at is null
       and i.acked_revision < least(b.revision, i.attention_revision);
  end if;

  return public.notification_inbox_state(v_uid);
end $$;

create function public.notification_inbox_dismiss(p_ids uuid[])
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := public.notification_inbox_require_user();
  v_rev bigint;
begin
  if p_ids is null or cardinality(p_ids) > 100 then
    raise exception 'invalid_batch' using errcode = '22023';
  end if;
  perform public.notification_inbox_ensure_active(v_uid);
  perform public.notification_inbox_lock(v_uid);

  if exists (select 1 from public.notification_inbox i
              where i.user_id = v_uid and i.id = any (p_ids) and i.dismissed_at is null) then
    v_rev := public.notification_inbox_next_revision(v_uid);
    update public.notification_inbox
       set dismissed_at = now(), revision = v_rev
     where user_id = v_uid and id = any (p_ids) and dismissed_at is null;
  end if;

  return public.notification_inbox_state(v_uid);
end $$;

-- Reads everything published up to the observed revision, loaded or not. Later publications
-- carry higher revisions and stay unread.
create function public.notification_inbox_mark_all_read(p_through_revision bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := public.notification_inbox_require_user();
begin
  perform public.notification_inbox_ensure_active(v_uid);
  perform public.notification_inbox_lock(v_uid);
  update public.notification_inbox_accounts
     set read_through = greatest(read_through, least(coalesce(p_through_revision, 0), revision))
   where user_id = v_uid;
  return public.notification_inbox_state(v_uid);
end $$;

create function public.notification_inbox_update_settings(
  p_continue_watching boolean default null, p_streak_reminder boolean default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := public.notification_inbox_require_user();
begin
  perform public.notification_inbox_ensure_active(v_uid);
  perform public.notification_inbox_lock(v_uid);

  update public.notification_inbox_accounts
     set continue_watching_enabled = coalesce(p_continue_watching, continue_watching_enabled),
         streak_reminder_enabled = coalesce(p_streak_reminder, streak_reminder_enabled)
   where user_id = v_uid;

  insert into public.user_notification_preferences as p (user_id, continue_watching, streak_reminder)
  values (v_uid, coalesce(p_continue_watching, true), coalesce(p_streak_reminder, false))
  on conflict (user_id) do update set
    continue_watching = coalesce(p_continue_watching, p.continue_watching),
    streak_reminder = coalesce(p_streak_reminder, p.streak_reminder),
    updated_at = now();

  return public.notification_inbox_state(v_uid);
end $$;

create function public.notification_inbox_blocked(p_a uuid, p_b uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.user_blocks b
     where b.deleted_at is null
       and ((b.user_id = p_a and b.blocked_user_id = p_b)
         or (b.user_id = p_b and b.blocked_user_id = p_a)));
$$;

-- Online presentation for social cards, through the current visibility gates. Identity follows
-- the push copy rule: only public profiles with a username are named, never blocked ones.
create function public.notification_inbox_hydrate(p_ids uuid[])
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  v_uid uuid := public.notification_inbox_require_user();
begin
  if p_ids is null or cardinality(p_ids) > 50 then
    raise exception 'invalid_batch' using errcode = '22023';
  end if;

  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', i.id,
      'available', case
        when i.kind = 'new_follower' then actor.id is not null
        when a.id is null then false
        when i.kind = 'activity_commented' and i.comment_id is not null then comment.id is not null
        when i.kind = 'activity_liked' and not i.legacy then i.member_count > 0
        else true end,
      'activity', case when a.id is not null then jsonb_build_object(
        'activity_type', a.activity_type, 'media_type', a.media_type, 'tmdb_id', a.tmdb_id,
        'title', a.title, 'poster_path', a.poster_path) end,
      'actor', case when actor.id is not null then jsonb_build_object(
        'id', actor.id, 'username', actor.username, 'display_name', actor.display_name,
        'avatar_url', actor.avatar_url) end,
      'comment', case when comment.id is not null then jsonb_build_object(
        'id', comment.id, 'parent_id', comment.parent_id, 'content', comment.content) end,
      'member_count', case when i.kind = 'activity_liked' and not i.legacy then i.member_count end,
      'members', case when i.kind = 'activity_liked' and not i.legacy then coalesce((
        select jsonb_agg(jsonb_build_object(
                 'id', m.id, 'username', m.username, 'display_name', m.display_name,
                 'avatar_url', m.avatar_url) order by m.liked_at desc)
          from (select pp.id, pp.username::text as username, pp.display_name, pp.avatar_url, lm.liked_at
                  from public.notification_inbox_like_members lm
                  join public.public_profiles pp on pp.id = lm.actor_id
                 where lm.item_id = i.id and lm.active
                   and not public.notification_inbox_blocked(v_uid, lm.actor_id)
                 order by lm.liked_at desc
                 limit 2) m), '[]'::jsonb) end))
    from public.notification_inbox i
    left join public.activities a
      on a.id = i.activity_id and a.user_id = v_uid and a.deleted_at is null and a.hidden_at is null
    left join lateral (
      select pp.id, pp.username::text as username, pp.display_name, pp.avatar_url
        from public.public_profiles pp
       where pp.id = i.actor_id
         and not public.notification_inbox_blocked(v_uid, pp.id)
    ) actor on true
    left join lateral (
      select c.id, c.parent_id, c.content
        from public.activity_comments c
       where c.id = i.comment_id
         and c.activity_id = a.id
         and c.deleted_at is null
         and not public.notification_inbox_blocked(v_uid, c.user_id)
         and (select count(distinct cr.reporter_id) from public.content_reports cr
               where cr.content_type = 'activity_comment' and cr.content_id = c.id) < 3
    ) comment on true
    where i.user_id = v_uid
      and i.id = any (p_ids)
      and i.kind in ('new_follower', 'activity_liked', 'activity_commented')
      and i.expires_at > now()), '[]'::jsonb);
end $$;

-- Stable-identity profile lookup: a renamed or reassigned username never redirects.
create function public.get_public_profile_by_id(p_user_id uuid)
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(
    (select public.get_public_profile(pp.username::text)
       from public.public_profiles pp where pp.id = p_user_id),
    jsonb_build_object('found', false));
$$;

-- Bounded anchor for a targeted comment: the target and its top-level parent, each read through
-- get_activity_comments so the same gates apply. Never scans the preceding pages.
create function public.get_activity_comment_anchor(p_activity_id uuid, p_comment_id uuid)
returns table (comment_id uuid, user_id uuid, username text, display_name text, avatar_url text,
               parent_id uuid, content text, is_deleted boolean, created_at timestamptz,
               like_count integer, liked_by_me boolean)
language plpgsql stable security definer set search_path = public as $$
declare
  v_ids uuid[];
  v_row record;
begin
  perform public.activity_interaction_gate(p_activity_id);

  select array_remove(array[c.parent_id, c.id], null) into v_ids
    from public.activity_comments c
   where c.id = p_comment_id and c.activity_id = p_activity_id;

  for v_row in
    select c.id, c.created_at from public.activity_comments c
     where c.id = any (coalesce(v_ids, '{}')) order by c.created_at, c.id
  loop
    return query
      select g.* from public.get_activity_comments(
        p_activity_id, 50, v_row.created_at - interval '1 microsecond', null) g
       where g.comment_id = v_row.id;
  end loop;
end $$;

-- Retention: the inbox keeps 90 days from creation, read or not.
create or replace function public.notifications_retention_sweep(p_older_than interval default '90 days')
returns table(delivery_log_deleted bigint, notifications_deleted bigint)
language plpgsql security definer set search_path to 'public', 'pg_temp' as $function$
declare
  n_log bigint;
  n_notif bigint;
begin
  delete from public.notification_delivery_log
   where delivered_at < now() - p_older_than;
  get diagnostics n_log = row_count;

  delete from public.notifications
   where is_sent and created_at < now() - p_older_than;
  get diagnostics n_notif = row_count;

  delete from public.notification_inbox where expires_at <= now();

  return query select n_log, n_notif;
end;
$function$;

-- Grants -------------------------------------------------------------------------------------

do $$
declare
  f text;
begin
  foreach f in array array[
    'notification_inbox_valid_timezone(text)',
    'notification_inbox_lock(uuid)',
    'notification_inbox_next_revision(uuid)',
    'notification_inbox_timezone(uuid)',
    'notification_inbox_reminder_enabled(uuid, text)',
    'notification_inbox_publish(uuid, text, text, uuid, uuid, uuid, text, integer, uuid, text, jsonb, timestamptz)',
    'notification_inbox_ensure_active(uuid, text)',
    'notification_inbox_item_visible(public.notification_inbox)',
    'notification_inbox_state(uuid)',
    'notification_inbox_require_user()',
    'notification_inbox_blocked(uuid, uuid)',
    'tg_notifications_inbox_project()',
    'notification_inbox_publish_streak(uuid, integer)',
    'notification_inbox_activate(text)',
    'notification_inbox_sync(bigint, uuid, integer)',
    'notification_inbox_acknowledge(jsonb)',
    'notification_inbox_dismiss(uuid[])',
    'notification_inbox_mark_all_read(bigint)',
    'notification_inbox_update_settings(boolean, boolean)',
    'notification_inbox_hydrate(uuid[])',
    'get_public_profile_by_id(uuid)',
    'get_activity_comment_anchor(uuid, uuid)'
  ] loop
    execute format('revoke all on function public.%s from public, anon, authenticated', f);
    execute format('grant execute on function public.%s to service_role', f);
  end loop;

  foreach f in array array[
    'notification_inbox_activate(text)',
    'notification_inbox_sync(bigint, uuid, integer)',
    'notification_inbox_acknowledge(jsonb)',
    'notification_inbox_dismiss(uuid[])',
    'notification_inbox_mark_all_read(bigint)',
    'notification_inbox_update_settings(boolean, boolean)',
    'notification_inbox_hydrate(uuid[])',
    'get_public_profile_by_id(uuid)',
    'get_activity_comment_anchor(uuid, uuid)'
  ] loop
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;

-- Historical backfill: recoverable queue rows become inbox history with their original dates.
-- Social rows carry no actor identity (the queue never stored one); activation marks it all read.

-- One statement, so the lock covers the whole backfill in any runner.
do $$
begin
  lock table public.notifications in share row exclusive mode;

  insert into public.notification_inbox_accounts (user_id)
  select distinct n.user_id from public.notifications n
   where n.created_at > now() - interval '90 days'
  on conflict (user_id) do nothing;

  with legacy_rows as (
    select n.*, a.revision + row_number() over (partition by n.user_id order by n.created_at, n.id) as rev,
           n.notification_type in ('new_follower', 'activity_liked', 'activity_commented') as social
      from public.notifications n
      join public.notification_inbox_accounts a on a.user_id = n.user_id
     where n.created_at > now() - interval '90 days'
       and not exists (select 1 from public.notification_inbox i
                        where i.user_id = n.user_id and i.source_key = 'queue:' || n.id)
  )
  insert into public.notification_inbox
    (user_id, kind, source_key, activity_id, media_type, media_id, template_key, template_params,
     legacy, created_at, expires_at, revision, attention_revision, attention_at)
  select s.user_id, s.notification_type, 'queue:' || s.id,
         case when s.thread_id ~* '^social:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
              then substr(s.thread_id, 8)::uuid end,
         s.media_type, s.media_id,
         case when s.social then null else s.template_key end,
         case when s.social then null else s.template_params end,
         s.social, s.created_at, s.created_at + interval '90 days', s.rev, s.rev, s.created_at
    from legacy_rows s;

  update public.notification_inbox_accounts a
     set revision = greatest(a.revision, m.max_revision)
    from (select user_id, max(revision) as max_revision from public.notification_inbox group by user_id) m
   where m.user_id = a.user_id;

  update public.notifications n
     set inbox_item_id = i.id, inbox_revision = i.attention_revision
    from public.notification_inbox i
   where i.user_id = n.user_id and i.source_key = 'queue:' || n.id and n.inbox_item_id is null;
end $$;
