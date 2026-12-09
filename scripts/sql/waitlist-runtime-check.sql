-- Runtime check: the waitlist flag (import, re-import ticks, by hand, draft pools, Move player, Make teams). Rolled back.
\set ON_ERROR_STOP 1
BEGIN;

INSERT INTO auth.users (id, email, aud, role) VALUES
  ('00000000-0000-4000-8000-0000000a1a01', 'wl-admin@example.test', 'authenticated', 'authenticated'),
  ('00000000-0000-4000-8000-0000000a1c01', 'wl-coach@example.test', 'authenticated', 'authenticated');
INSERT INTO public.seasons (name, start_date, end_date) VALUES ('Waitlist check season', '2098-01-01', '2098-06-30');
CREATE TEMP TABLE ctx ON COMMIT DROP AS SELECT
  (SELECT id FROM public.seasons WHERE name = 'Waitlist check season') AS season_id,
  (SELECT sd.id FROM public.season_divisions sd JOIN public.divisions d ON d.id = sd.division_id
   WHERE sd.season_id = (SELECT id FROM public.seasons WHERE name = 'Waitlist check season') AND d.name = 'AA') AS aa;
GRANT SELECT ON ctx TO authenticated;
INSERT INTO public.user_roles (user_id, role_name, season_id) VALUES
  ('00000000-0000-4000-8000-0000000a1a01', 'administrator', NULL),
  ('00000000-0000-4000-8000-0000000a1c01', 'coach', (SELECT season_id FROM ctx));

CREATE FUNCTION pg_temp.check(p_ok boolean, p_label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_ok IS NOT TRUE THEN RAISE EXCEPTION 'FAIL: %', p_label; END IF;
  RAISE NOTICE 'PASS: %', p_label;
END $$;
GRANT EXECUTE ON FUNCTION pg_temp.check(boolean, text) TO authenticated;
CREATE FUNCTION pg_temp.as_user(p_id text) RETURNS void LANGUAGE sql AS $$
  SELECT set_config('request.jwt.claims', format('{"sub":"%s","role":"authenticated"}', p_id), true);
$$;
GRANT EXECUTE ON FUNCTION pg_temp.as_user(text) TO authenticated;
CREATE FUNCTION pg_temp.expect_error(p_sql text, p_fragment text, p_label text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN EXECUTE p_sql;
  EXCEPTION WHEN OTHERS THEN
    IF position(p_fragment IN SQLERRM) > 0 THEN RAISE NOTICE 'PASS: %', p_label; RETURN; END IF;
    RAISE EXCEPTION 'FAIL: % (wrong error: %)', p_label, SQLERRM;
  END;
  RAISE EXCEPTION 'FAIL: % (no error raised)', p_label;
END $$;
GRANT EXECUTE ON FUNCTION pg_temp.expect_error(text, text, text) TO authenticated;
-- One staged row; p_wl: 'true', 'false' or NULL (no Waitlist value).
CREATE FUNCTION pg_temp.r(p_first text, p_pid text, p_line int, p_wl text) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object('line', p_line, 'playerId', p_pid, 'firstName', p_first, 'lastName', 'Wltest', 'birthDate', '2018-0' || p_line || '-01',
    'program', 'Baseball', 'division', 'AA', 'registrationNumber', '', 'paymentStatus', 'Paid', 'leagueAge', 9, 'issues', '[]'::jsonb)
    || CASE WHEN p_wl IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('waitlist', p_wl = 'true') END;
$$;
CREATE FUNCTION pg_temp.reg(p_pid text) RETURNS bigint LANGUAGE sql AS $$
  SELECT id FROM public.player_seasons WHERE season_id = (SELECT season_id FROM ctx) AND external_player_id = p_pid;
$$;
GRANT EXECUTE ON FUNCTION pg_temp.reg(text) TO authenticated;
CREATE FUNCTION pg_temp.in_pool(p_pid text) RETURNS boolean LANGUAGE sql AS $$
  SELECT EXISTS (SELECT 1 FROM private.division_pool((SELECT aa FROM ctx)) p WHERE p.player_season_id = pg_temp.reg(p_pid));
$$;
CREATE FUNCTION pg_temp.wl(p_pid text) RETURNS boolean LANGUAGE sql AS $$
  SELECT is_waitlisted FROM public.player_seasons WHERE id = pg_temp.reg(p_pid);
$$;

-- ---------- first export: Ann registered, Ben waitlisted, Cal with no Waitlist value ----------
SET LOCAL ROLE authenticated;
SELECT pg_temp.as_user('00000000-0000-4000-8000-0000000a1a01');
SELECT public.stage_sports_connect_import((SELECT season_id FROM ctx), 'merged.csv', jsonb_build_array(
  pg_temp.r('Ann', 'W1', 2, 'false'), pg_temp.r('Ben', 'W2', 3, 'true'), pg_temp.r('Cal', 'W3', 4, NULL))) AS b1 \gset
RESET ROLE;
SELECT pg_temp.check((SELECT array_agg(waitlist ORDER BY source_row_number)::text FROM public.sports_connect_import_rows WHERE import_batch_id = :b1) = '{f,t,NULL}',
  'staging keeps the file''s Waitlist value (blank stays blank)');
UPDATE public.sports_connect_import_rows SET review_state = 'approved_new' WHERE import_batch_id = :b1;
SET LOCAL ROLE authenticated;
SELECT pg_temp.as_user('00000000-0000-4000-8000-0000000a1a01');
SELECT public.commit_sports_connect_import_row(id, 'Waitlist check') FROM public.sports_connect_import_rows WHERE import_batch_id = :b1;
RESET ROLE;
SELECT pg_temp.reg('W1') AS w1, pg_temp.reg('W2') AS w2, pg_temp.reg('W3') AS w3 \gset
SELECT pg_temp.check(NOT pg_temp.wl('W1') AND pg_temp.wl('W2') AND NOT pg_temp.wl('W3'), 'committing sets the waitlist flag from the file (blank = not waitlisted)');
SELECT pg_temp.check(pg_temp.in_pool('W1') AND NOT pg_temp.in_pool('W2') AND pg_temp.in_pool('W3'), 'a waitlisted player is not in the division''s draft pool');
SELECT pg_temp.check((SELECT (private.player_brief(pg_temp.reg('W2'))->>'waitlisted')::boolean), 'player details carry "waitlisted"');

SET LOCAL ROLE authenticated;
SELECT pg_temp.as_user('00000000-0000-4000-8000-0000000a1a01');
CREATE TEMP TABLE setup ON COMMIT DROP AS SELECT public.draft_setup((SELECT aa FROM ctx)) AS j;
RESET ROLE;
SELECT pg_temp.check((SELECT EXISTS (SELECT 1 FROM jsonb_array_elements(j->'waitlisted') w WHERE (w->>'player_season_id')::bigint = pg_temp.reg('W2'))
  AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(j->'players') w WHERE (w->>'player_season_id')::bigint = pg_temp.reg('W2')) FROM setup),
  'draft setup lists the waitlisted player and doesn''t offer them for Add');

-- ---------- check-in ----------
INSERT INTO public.evaluation_sessions (season_id, league_age, status) SELECT season_id, 9, 'setup' FROM ctx;
INSERT INTO public.evaluation_session_events (evaluation_session_id, event_type, event_date, start_time, end_time, location)
  SELECT id, 'primary', '2098-01-10', '09:00', '10:00', 'Field 1' FROM public.evaluation_sessions WHERE season_id = (SELECT season_id FROM ctx);
SET LOCAL ROLE authenticated;
SELECT pg_temp.as_user('00000000-0000-4000-8000-0000000a1a01');
SELECT pg_temp.check((SELECT string_agg(first_name || '=' || is_waitlisted, ',' ORDER BY first_name) FROM public.checkin_list((SELECT season_id FROM ctx), '2098-01-10'))
  = 'Ann=false,Ben=true,Cal=false', 'the check-in list lists waitlisted players and marks them');
RESET ROLE;

-- ---------- by hand ----------
SET LOCAL ROLE authenticated;
SELECT pg_temp.as_user('00000000-0000-4000-8000-0000000a1c01');
SELECT pg_temp.expect_error(format('SELECT public.admin_set_waitlist(%s, true, %L)', :w3, 'Coach tries'), 'Administrator access required',
  'a coach can''t change the waitlist');
SELECT pg_temp.as_user('00000000-0000-4000-8000-0000000a1a01');
SELECT pg_temp.expect_error(format('SELECT public.admin_set_waitlist(%s, true, %L)', :w3, 'no'), 'Give a reason', 'a reason is required');
SELECT public.admin_set_waitlist(:w3, true, 'Registered after the cutoff');
SELECT pg_temp.expect_error(format('SELECT public.admin_set_waitlist(%s, true, %L)', :w3, 'Again please'), 'already on the waitlist',
  'putting a waitlisted player on the waitlist again is refused');
RESET ROLE;
SELECT pg_temp.check(pg_temp.wl('W3') AND NOT pg_temp.in_pool('W3'), 'putting a player on the waitlist takes them out of the pool');
SELECT pg_temp.check((SELECT count(*) = 1 FROM public.audit_log WHERE action = 'waitlist_changed' AND target_id = pg_temp.reg('W3')::text
  AND reason = 'Registered after the cutoff' AND after_data->>'is_waitlisted' = 'true'), 'the change is audited with the reason');

-- ---------- second export: Ann now waitlisted, Ben off the waitlist, Cal blank ----------
SET LOCAL ROLE authenticated;
SELECT pg_temp.as_user('00000000-0000-4000-8000-0000000a1a01');
SELECT public.stage_sports_connect_import((SELECT season_id FROM ctx), 'merged-2.csv', jsonb_build_array(
  pg_temp.r('Ann', 'W1', 2, 'true'), pg_temp.r('Ben', 'W2', 3, 'false'), pg_temp.r('Cal', 'W3', 4, NULL))) AS b2 \gset
RESET ROLE;
SELECT pg_temp.check((SELECT review_state = 'has_changes' AND sync_changes @> '[{"field": "waitlist", "incoming": "On the waitlist", "auto": false}]'
  FROM public.sports_connect_import_rows WHERE import_batch_id = :b2 AND external_player_id = 'W1'), 're-import: a new waitlist value waits for a tick');
SELECT pg_temp.check((SELECT review_state = 'up_to_date' FROM public.sports_connect_import_rows WHERE import_batch_id = :b2 AND external_player_id = 'W3'),
  're-import: a blank Waitlist cell changes nothing');
SELECT pg_temp.check(NOT pg_temp.wl('W1') AND pg_temp.wl('W2'), 're-import: waitlist changes are not applied automatically');
SET LOCAL ROLE authenticated;
SELECT pg_temp.as_user('00000000-0000-4000-8000-0000000a1a01');
SELECT public.apply_import_row_changes(id, ARRAY['waitlist'], 'Latest Sports Connect reports') FROM public.sports_connect_import_rows
  WHERE import_batch_id = :b2 AND external_player_id IN ('W1', 'W2');
RESET ROLE;
SELECT pg_temp.check(pg_temp.wl('W1') AND NOT pg_temp.wl('W2') AND pg_temp.in_pool('W2') AND NOT pg_temp.in_pool('W1'),
  'ticked waitlist changes apply: Ben joins the pool, Ann leaves it');

-- ---------- teams ----------
INSERT INTO public.teams (season_id, season_division_id, name) VALUES ((SELECT season_id FROM ctx), (SELECT aa FROM ctx), 'Waitlist Wombats');
SELECT id AS team FROM public.teams WHERE name = 'Waitlist Wombats' \gset
SET LOCAL ROLE authenticated;
SELECT pg_temp.as_user('00000000-0000-4000-8000-0000000a1a01');
SELECT pg_temp.expect_error(format('SELECT public.admin_place_players(%s, %L::jsonb, %L::jsonb)', (SELECT aa FROM ctx),
  jsonb_build_array(jsonb_build_object('player_season_id', :w3, 'team_id', :team)), '{}'), 'is on the waitlist',
  'Make teams refuses a waitlisted player');
SELECT public.admin_move_player(:w1, :team, 'Spot opened, board approved');
RESET ROLE;
SELECT pg_temp.check(NOT pg_temp.wl('W1') AND (SELECT team_id FROM public.player_seasons WHERE id = pg_temp.reg('W1')) = :team,
  'Move player onto a team takes a waitlisted player off the waitlist');
SELECT pg_temp.check((SELECT count(*) = 1 FROM public.audit_log WHERE action = 'waitlist_changed' AND target_id = pg_temp.reg('W1')::text
  AND reason = 'Placed on Waitlist Wombats: Spot opened, board approved'), 'that is audited with the move''s note');
SET LOCAL ROLE authenticated;
SELECT pg_temp.as_user('00000000-0000-4000-8000-0000000a1a01');
SELECT pg_temp.expect_error(format('SELECT public.admin_set_waitlist(%s, true, %L)', :w1, 'Back on the list'), 'Move them off the team',
  'a player on a team can''t be put on the waitlist');
SELECT public.stage_sports_connect_import((SELECT season_id FROM ctx), 'merged-3.csv', jsonb_build_array(pg_temp.r('Ann', 'W1', 2, 'true'))) AS b3 \gset
RESET ROLE;
SELECT pg_temp.check((SELECT sync_changes @> '[{"field": "waitlist"}]' AND (SELECT c->>'blocked' FROM jsonb_array_elements(sync_changes) c WHERE c->>'field' = 'waitlist') LIKE '%already on Waitlist Wombats%'
  FROM public.sports_connect_import_rows WHERE import_batch_id = :b3), 're-import: a player on a team can''t be ticked back onto the waitlist');

ROLLBACK;
