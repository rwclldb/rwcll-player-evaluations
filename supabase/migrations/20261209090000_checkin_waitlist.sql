-- Check-in shows the waitlist badge (2026-12-09): checkin_list also returns is_waitlisted. Waitlisted players are
-- checked in and scored like everyone else, so nothing else about the list changes. The return type changes, so the
-- function is dropped and created again with the same grants.

DROP FUNCTION public.checkin_list(bigint, date);

CREATE FUNCTION public.checkin_list(p_season_id bigint, p_date date)
 RETURNS TABLE(player_season_id bigint, first_name text, last_name text, league_age integer, evaluation_number integer, is_coach_kid boolean, event_id bigint, event_type text, start_time time without time zone, end_time time without time zone, location text, checked_in_at timestamp with time zone, exempt_scope text, is_waitlisted boolean)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public'
AS $function$
  WITH day_events AS (
    SELECT DISTINCT ON (es.id) es.id AS session_id, es.league_age, e.id AS event_id, e.event_type, e.start_time, e.end_time, e.location
    FROM public.evaluation_session_events e
    JOIN public.evaluation_sessions es ON es.id = e.evaluation_session_id
    WHERE es.season_id = p_season_id AND es.league_age IS NOT NULL AND e.event_date = p_date
    ORDER BY es.id, (e.event_type = 'primary') DESC, e.start_time
  )
  SELECT ps.id, p.first_name, p.last_name, ps.league_age, ps.evaluation_number, ps.is_coach_kid,
         d.event_id, d.event_type, d.start_time, d.end_time, d.location, c.checked_in_at, x.scope, ps.is_waitlisted
  FROM day_events d
  JOIN public.player_seasons ps ON ps.season_id = p_season_id AND ps.league_age = d.league_age
  JOIN public.players p ON p.id = ps.player_id
  LEFT JOIN public.player_checkins c ON c.player_season_id = ps.id AND c.event_id = d.event_id
  LEFT JOIN public.player_exemptions x ON x.player_season_id = ps.id AND x.revoked_at IS NULL
  WHERE public.can_register(p_season_id)
    AND (d.event_type = 'primary' OR c.id IS NOT NULL OR (
      COALESCE(x.scope, '') NOT IN ('attendance', 'both')
      AND NOT EXISTS (SELECT 1 FROM public.player_calls pc2
                      JOIN public.evaluation_session_events e2 ON e2.id = pc2.event_id
                      WHERE pc2.player_season_id = ps.id AND e2.evaluation_session_id = d.session_id AND e2.event_date < p_date)
      AND NOT EXISTS (SELECT 1 FROM public.evaluations ev
                      WHERE ev.player_season_id = ps.id AND ev.evaluation_session_id = d.session_id AND ev.status = 'submitted')))
  ORDER BY ps.league_age, p.last_name, p.first_name;
$function$;

REVOKE ALL ON FUNCTION public.checkin_list(bigint, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.checkin_list(bigint, date) TO authenticated, service_role;
