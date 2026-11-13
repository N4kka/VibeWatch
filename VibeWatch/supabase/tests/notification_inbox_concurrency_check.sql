-- Outcome of the two-session inbox checks in run.sh.

\set ON_ERROR_STOP on
\set QUIET 1
\pset tuples_only on

select t.eq((select count(*) from public.notification_inbox
              where user_id = 'acac0000-0000-0000-0000-000000000001' and kind = 'activity_liked'),
            1::bigint, 'concurrent likes join one group');
select t.eq((select member_count from public.notification_inbox
              where user_id = 'acac0000-0000-0000-0000-000000000001' and kind = 'activity_liked'),
            2, 'with both members counted');
select t.eq((select count(*) from public.notifications
              where user_id = 'acac0000-0000-0000-0000-000000000001' and notification_type = 'activity_liked'),
            1::bigint, 'and still a single delivery row');

select t.is_true((select i.attention_revision > a.read_through
                    from public.notification_inbox i
                    join public.notification_inbox_accounts a on a.user_id = i.user_id
                   where i.user_id = 'acac0000-0000-0000-0000-000000000001' and i.kind = 'new_release'),
            'a publication in flight during mark-all stays unread');
select t.is_true((select i.attention_revision <= a.read_through
                    from public.notification_inbox i
                    join public.notification_inbox_accounts a on a.user_id = i.user_id
                   where i.user_id = 'acac0000-0000-0000-0000-000000000001' and i.kind = 'activity_liked'),
            'while everything committed before the snapshot is read');
