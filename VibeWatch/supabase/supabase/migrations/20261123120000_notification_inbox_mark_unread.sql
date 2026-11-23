-- Mark as unread: a read item gets a fresh attention revision under the account lock, so it is
-- unread again on every device and stays where it is in the list (attention_at is unchanged).
-- Reads only move forward, so lowering acked_revision could never beat the account watermark.

create function public.notification_inbox_mark_unread(p_ids uuid[])
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_uid     uuid := public.notification_inbox_require_user();
  v_account public.notification_inbox_accounts;
  v_rev     bigint;
begin
  if p_ids is null or cardinality(p_ids) > 100 then
    raise exception 'invalid_batch' using errcode = '22023';
  end if;
  perform public.notification_inbox_ensure_active(v_uid);
  v_account := public.notification_inbox_lock(v_uid);

  -- Dismissed, expired and already unread items keep their revision.
  if exists (select 1 from public.notification_inbox i
              where i.user_id = v_uid and i.id = any (p_ids)
                and i.dismissed_at is null and i.expires_at > now()
                and i.attention_revision <= greatest(i.acked_revision, v_account.read_through)) then
    v_rev := public.notification_inbox_next_revision(v_uid);
    update public.notification_inbox i
       set attention_revision = v_rev, revision = v_rev
     where i.user_id = v_uid and i.id = any (p_ids)
       and i.dismissed_at is null and i.expires_at > now()
       and i.attention_revision <= greatest(i.acked_revision, v_account.read_through);
  end if;

  return public.notification_inbox_state(v_uid);
end $$;

revoke all on function public.notification_inbox_mark_unread(uuid[]) from public, anon, authenticated;
grant execute on function public.notification_inbox_mark_unread(uuid[]) to authenticated, service_role;
