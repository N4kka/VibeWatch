-- Security audit fixes (2026-12-17).
--
-- 1. AI quota: the client could zero its own daily counter, through the reset_ai_token_usage RPC
--    or a plain UPDATE allowed by the owner policy. cerebras-proxy gates on that counter, so any
--    free account had unlimited chat and could drain the global token budget for everyone.
--    Counters are now written only by the service role (cerebras-proxy).
-- 2. apply_mutations, watch_events branch: the upsert's ON CONFLICT (id) DO UPDATE had no owner
--    check, unlike every other branch. Knowing another user's event id was enough to soft-delete
--    or restore it.
-- 3. award_xp: p_custom_xp was taken as is for any action. It is now honoured only for
--    daily_challenge_completed, clamped to the largest real challenge reward, five a day.
-- 4. avatars: the UPDATE policy had no WITH CHECK, so an owner could rename an object to any path.
-- 5. Two notification_inbox helpers had a role-mutable search_path (advisor 0011). The third,
--    notification_inbox_item_visible, is an immutable one-line SQL function that only reads its
--    argument: a SET clause would stop the planner inlining it, for no security gain.

-- 1. AI quota ------------------------------------------------------------------------------------

revoke execute on function public.reset_ai_token_usage(uuid) from public, anon, authenticated;

drop policy if exists "Users can update their own AI token usage" on public.user_ai_token_usage;
revoke insert, update, delete on public.user_ai_token_usage from anon, authenticated;

-- The proxy now reserves a request BEFORE calling upstream (log_ai_request_usage is atomic), so
-- that parallel requests cannot all pass a read-then-check. A request that fails upstream for a
-- reason that is not "out of capacity" gives its unit back through this function.
create or replace function public.refund_ai_request_usage(p_user_id uuid, p_bucket text)
returns integer
language plpgsql
security definer
set search_path to 'public', 'pg_temp'
as $function$
declare
  new_total integer;
begin
  if p_bucket is null or p_bucket not in ('chat', 'aux') then
    raise exception 'refund_ai_request_usage: p_bucket must be ''chat'' or ''aux''';
  end if;

  if p_bucket = 'chat' then
    update public.user_ai_token_usage
       set request_count = greatest(request_count - 1, 0), last_updated = now()
     where user_id = p_user_id and usage_date = current_date
    returning request_count into new_total;
  else
    update public.user_ai_token_usage
       set aux_request_count = greatest(aux_request_count - 1, 0), last_updated = now()
     where user_id = p_user_id and usage_date = current_date
    returning aux_request_count into new_total;
  end if;

  return coalesce(new_total, 0);
end;
$function$;

revoke execute on function public.refund_ai_request_usage(uuid, text) from public, anon, authenticated;
grant execute on function public.refund_ai_request_usage(uuid, text) to service_role;

-- 2. apply_mutations / watch_events --------------------------------------------------------------
-- Spliced onto the live prosrc, never rewritten (same pattern as the earlier splices).
do $splice$
declare
  v_src text;
  v_def text;
  v_old text := '          on conflict (id) do update set
            deleted_at = excluded.deleted_at,
            synced_at  = now();';
  v_new text := '          on conflict (id) do update set
            deleted_at = excluded.deleted_at,
            synced_at  = now()
          where t.user_id = v_uid;';
begin
  select p.prosrc, pg_get_functiondef(p.oid) into v_src, v_def
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'public' and p.proname = 'apply_mutations';

  if position(v_new in v_src) > 0 then
    return; -- already applied
  end if;
  if md5(v_src) <> 'e5992fb2263bf2a758e95087906712d2' then
    raise exception 'apply_mutations changed since this splice was written (md5 %)', md5(v_src);
  end if;
  if (length(v_src) - length(replace(v_src, v_old, ''))) / length(v_old) <> 1 then
    raise exception 'apply_mutations: splice anchor not found exactly once';
  end if;

  execute replace(v_def, v_old, v_new);
end
$splice$;

-- 3. award_xp ------------------------------------------------------------------------------------

create or replace function public.award_xp(
  p_action_type text,
  p_source text default null::text,
  p_is_pro boolean default false,
  p_custom_xp integer default null::integer
)
returns jsonb
language plpgsql
security definer
set search_path to 'public', 'extensions'
as $function$
declare
  v_uid uuid := (select auth.uid());
  v_today date := current_date;
  v_state public.user_gamification%rowtype;
  v_base_xp integer;
  v_multiplier real;
  v_streak_bonus integer;
  v_total_xp integer;
  v_new_streak integer;
  v_is_pro boolean;
begin
  if v_uid is null then
    raise exception 'unauthenticated';
  end if;

  -- is_pro derivato server-side (NON dal parametro client, forgeable) E NON da user_daily_quota,
  -- che e' una cache scrivibile dal client. Fonte: user_entitlements, service_role-only.
  select coalesce(e.is_pro, false) into v_is_pro
  from public.user_entitlements e
  where e.user_id = v_uid;
  v_is_pro := coalesce(v_is_pro, false);

  if p_action_type in ('daily_open', 'first_action_of_day', 'streak_day') then
    if exists (
      select 1
      from public.xp_transactions
      where user_id = v_uid
        and action_type = p_action_type
        and action_day = v_today
    ) then
      return jsonb_build_object('awarded', false, 'reason', 'already_awarded_today');
    end if;
  end if;

  -- Il client sceglie l'XP solo per le sfide giornaliere, che hanno premi diversi: al massimo 40
  -- (la sfida piu' ricca) e al massimo 5 al giorno (le sfide sono 5). Per ogni altra azione l'XP
  -- e' quello della tabella server: un valore dal client non conta.
  if p_action_type = 'daily_challenge_completed' then
    if (select count(*) from public.xp_transactions
         where user_id = v_uid and action_type = 'daily_challenge_completed'
           and action_day = v_today) >= 5 then
      return jsonb_build_object('awarded', false, 'reason', 'daily_cap');
    end if;
    v_base_xp := least(greatest(coalesce(p_custom_xp, 0), 0), 40);
  else
    v_base_xp := public.xp_base_for_action(p_action_type);
  end if;
  if v_base_xp <= 0 then
    return jsonb_build_object('awarded', false, 'reason', 'unknown_action');
  end if;

  select *
  into v_state
  from public.user_gamification
  where user_id = v_uid
  for update;

  v_multiplier := case when v_is_pro then 2.0 else 1.0 end
    * public.streak_multiplier_for_count(coalesce(v_state.current_streak, 0));
  v_streak_bonus := greatest(round(v_base_xp * (public.streak_multiplier_for_count(coalesce(v_state.current_streak, 0)) - 1.0))::integer, 0);
  v_total_xp := round(v_base_xp * v_multiplier)::integer;

  insert into public.xp_transactions(
    user_id, action_type, action_day, base_xp, multiplier, streak_bonus, total_xp, source
  ) values (
    v_uid, p_action_type, v_today, v_base_xp, v_multiplier, v_streak_bonus, v_total_xp, p_source
  )
  on conflict (user_id, action_type, action_day)
  where action_type in ('daily_open', 'first_action_of_day', 'streak_day')
  do nothing;

  if not found then
    return jsonb_build_object('awarded', false, 'reason', 'already_awarded_today');
  end if;

  v_new_streak := public.compute_streak(v_state.last_activity_date, v_today, coalesce(v_state.current_streak, 0));

  insert into public.user_gamification(
    user_id, total_xp, current_level, current_streak, longest_streak,
    last_activity_date, last_daily_open_date, updated_at
  ) values (
    v_uid, v_total_xp, public.level_for_xp(v_total_xp), 1, 1, v_today,
    case when p_action_type = 'daily_open' then v_today else null end, now()
  )
  on conflict (user_id) do update
  set total_xp = public.user_gamification.total_xp + excluded.total_xp,
      current_level = public.level_for_xp(public.user_gamification.total_xp + excluded.total_xp),
      current_streak = v_new_streak,
      longest_streak = greatest(public.user_gamification.longest_streak, v_new_streak),
      last_activity_date = v_today,
      last_daily_open_date = coalesce(excluded.last_daily_open_date, public.user_gamification.last_daily_open_date),
      updated_at = now();

  return jsonb_build_object(
    'awarded', true, 'xp', v_total_xp, 'base_xp', v_base_xp,
    'multiplier', v_multiplier, 'streak_bonus', v_streak_bonus
  );
end $function$;

-- 4. avatars -------------------------------------------------------------------------------------

drop policy if exists "Users can update their own avatars" on storage.objects;
create policy "Users can update their own avatars"
  on storage.objects for update
  to authenticated
  using ((bucket_id = 'avatars') and (owner = (select auth.uid())))
  with check (
    (bucket_id = 'avatars')
    and (owner = (select auth.uid()))
    and ((lower(name) like (lower(((select auth.uid()))::text) || '-%'))
      or (lower(name) like (('avatars/' || lower(((select auth.uid()))::text)) || '-%')))
  );

-- 5. search_path ---------------------------------------------------------------------------------

alter function public.notification_inbox_require_user() set search_path = public, pg_temp;
alter function public.notification_inbox_valid_timezone(text) set search_path = public, pg_temp;
