-- Test delle correzioni dell'audit di sicurezza (migration 20261217120000).
--
-- Si esegue con supabase/tests/run.sh. Una asserzione fallita interrompe tutto.

\set ON_ERROR_STOP on
\set QUIET 1
\pset pager off
\pset tuples_only on
\pset footer off

begin;
set local timezone = 'UTC';

insert into auth.users (id, email) values
  ('5ec00000-0000-0000-0000-000000000001', 'a@test'),
  ('5ec00000-0000-0000-0000-000000000002', 'b@test');
insert into public.profiles (id) values
  ('5ec00000-0000-0000-0000-000000000001'),
  ('5ec00000-0000-0000-0000-000000000002');

insert into public.user_ai_token_usage (user_id, usage_date, request_count, aux_request_count, last_updated)
values ('5ec00000-0000-0000-0000-000000000001', current_date, 8, 3, now());

insert into public.watch_events (id, user_id, media_type, tmdb_movie_id, watched_at, source)
values ('5ec0e000-0000-0000-0000-000000000001', '5ec00000-0000-0000-0000-000000000001',
        'movie', 550, now(), 'manual');

\echo ''
\echo '=== quota AI: il client non puo azzerarla'

set local role authenticated;
set local request.jwt.claim.sub = '5ec00000-0000-0000-0000-000000000001';

select t.rejects($$select public.reset_ai_token_usage('5ec00000-0000-0000-0000-000000000001')$$,
                 'reset_ai_token_usage non e eseguibile da authenticated');
select t.rejects($$update public.user_ai_token_usage set request_count = 0
                    where user_id = '5ec00000-0000-0000-0000-000000000001'$$,
                 'UPDATE diretto su user_ai_token_usage rifiutato');
select t.rejects($$delete from public.user_ai_token_usage
                    where user_id = '5ec00000-0000-0000-0000-000000000001'$$,
                 'DELETE diretto su user_ai_token_usage rifiutato');
select t.rejects($$select public.refund_ai_request_usage('5ec00000-0000-0000-0000-000000000001', 'chat')$$,
                 'refund_ai_request_usage non e eseguibile da authenticated');
select t.eq((select request_count from public.user_ai_token_usage
              where user_id = '5ec00000-0000-0000-0000-000000000001'), 8,
            'il proprietario legge ancora il suo contatore, invariato');

reset role;
select t.eq(public.refund_ai_request_usage('5ec00000-0000-0000-0000-000000000001', 'chat'), 7,
            'refund lato servizio restituisce una richiesta chat');
select t.eq(public.refund_ai_request_usage('5ec00000-0000-0000-0000-000000000002', 'aux'), 0,
            'refund senza riga di oggi non crea nulla');

\echo ''
\echo '=== apply_mutations: watch_events di un altro utente'

set local role authenticated;
set local request.jwt.claim.sub = '5ec00000-0000-0000-0000-000000000002';

select public.apply_mutations(jsonb_build_array(jsonb_build_object(
  'op', 'UPSERT', 'table', 'watch_events',
  'record', jsonb_build_object(
    'id', '5ec0e000-0000-0000-0000-000000000001',
    'user_id', '5ec00000-0000-0000-0000-000000000002',
    'media_type', 'movie', 'tmdb_movie_id', 550,
    'watched_at', now(), 'deleted_at', now()))));

reset role;
select t.eq((select deleted_at is null from public.watch_events
              where id = '5ec0e000-0000-0000-0000-000000000001'), true,
            'un upsert con l''id di un evento altrui non lo cancella');

set local role authenticated;
set local request.jwt.claim.sub = '5ec00000-0000-0000-0000-000000000001';

select public.apply_mutations(jsonb_build_array(jsonb_build_object(
  'op', 'UPSERT', 'table', 'watch_events',
  'record', jsonb_build_object(
    'id', '5ec0e000-0000-0000-0000-000000000001',
    'user_id', '5ec00000-0000-0000-0000-000000000001',
    'media_type', 'movie', 'tmdb_movie_id', 550,
    'watched_at', now(), 'deleted_at', now()))));

reset role;
select t.eq((select deleted_at is not null from public.watch_events
              where id = '5ec0e000-0000-0000-0000-000000000001'), true,
            'il proprietario puo ancora cancellare il suo evento');

\echo ''
\echo '=== award_xp: XP scelti dal client'

set local role authenticated;
set local request.jwt.claim.sub = '5ec00000-0000-0000-0000-000000000002';

select t.eq((public.award_xp('clip_watched', null, true, 100000)->>'base_xp')::int, 5,
            'p_custom_xp ignorato per le azioni normali');
select t.eq((public.award_xp('daily_challenge_completed', null, false, 100000)->>'base_xp')::int, 40,
            'sfida giornaliera limitata a 40 XP');
select t.eq((public.award_xp('daily_challenge_completed', null, false, 25)->>'base_xp')::int, 25,
            'sfida giornaliera con premio reale passa invariata');
select public.award_xp('daily_challenge_completed', null, false, 20);
select public.award_xp('daily_challenge_completed', null, false, 20);
select public.award_xp('daily_challenge_completed', null, false, 20);
select t.eq(public.award_xp('daily_challenge_completed', null, false, 20)->>'reason', 'daily_cap',
            'massimo 5 sfide al giorno');
select t.eq(public.award_xp('made_up_action', null, false, 500)->>'reason', 'unknown_action',
            'azione sconosciuta non assegna XP');

reset role;

rollback;
