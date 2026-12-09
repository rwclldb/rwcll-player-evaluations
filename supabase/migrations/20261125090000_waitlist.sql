-- Waitlist: a per-season flag on a registration (player_seasons.is_waitlisted).
--
-- The league registers some players onto a waitlist. They come to evaluations and are scored as usual, but they
-- can't be drafted or placed on a team until they're taken off the waitlist (decided 2026-12-09).
-- * Import: an optional "Waitlist" column (true/false, yes/no) in the Sports Connect file. The league downloads the
--   registered and waitlist reports separately and merges them with this column. Stored on the staged row
--   (sports_connect_import_rows.waitlist) and applied when a new player is committed.
-- * Re-import: a different waitlist value for a player already registered waits for a tick on the batch page, like a
--   name change (it is never applied automatically, so whoever imports sees each status change).
-- * By hand: admin_set_waitlist(registration, on/off, reason) for admins and registrars; audited waitlist_changed.
--   A player on a team can't be put on the waitlist (move them off the team first).
-- * Draft: waitlisted players are left out of every division's pool (private.division_pool), so drafts, automatic
--   picks, sibling queues and Make teams never take them. admin_place_players refuses them. Moving a waitlisted
--   player onto a team (Move player, note required) takes them off the waitlist, audited with that note.
-- * player_brief carries "waitlisted", so draft setup, rosters and families screens can label them. draft_setup
--   lists the division's waitlisted players and leaves them out of the players that can be added to the pool.

ALTER TABLE public.player_seasons ADD COLUMN is_waitlisted boolean NOT NULL DEFAULT false;
ALTER TABLE public.sports_connect_import_rows ADD COLUMN waitlist boolean;
-- Staged rows have column-level grants (birthdate protection): the new column needs its own.
GRANT SELECT (waitlist) ON public.sports_connect_import_rows TO authenticated;

-- Staging keeps the file's Waitlist value.
CREATE OR REPLACE FUNCTION public.stage_sports_connect_import(p_season_id bigint, p_source_file_name text, p_rows jsonb)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  v_batch_id bigint;
  v_row jsonb;
  v_row_number integer;
  v_rows_received integer;
  v_rows_with_errors integer := 0;
  v_season_closed boolean;
  v_actor uuid := auth.uid();
BEGIN
  IF v_actor IS NULL OR NOT public.can_register(p_season_id) THEN
    RAISE EXCEPTION 'Administrator access required' USING ERRCODE = '42501';
  END IF;
  IF p_season_id IS NULL THEN
    RAISE EXCEPTION 'Choose an existing season';
  END IF;
  SELECT s.is_closed INTO v_season_closed
  FROM public.seasons AS s WHERE s.id = p_season_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Selected season does not exist';
  END IF;
  IF v_season_closed THEN
    RAISE EXCEPTION 'Cannot stage an import for a closed season';
  END IF;
  IF jsonb_typeof(p_rows) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'Rows must be a JSON array';
  END IF;
  v_rows_received := jsonb_array_length(p_rows);
  IF v_rows_received < 1 OR v_rows_received > 5000 THEN
    RAISE EXCEPTION 'Import staging requires between 1 and 5000 rows';
  END IF;
  IF length(coalesce(p_source_file_name, '')) < 1 OR length(p_source_file_name) > 255 THEN
    RAISE EXCEPTION 'Invalid source filename';
  END IF;

  INSERT INTO public.import_batches (
    import_type, source_file_name, status, rows_received, rows_processed,
    rows_with_errors, created_by, season_id
  ) VALUES (
    'players', left(p_source_file_name, 255), 'pending', v_rows_received, 0, 0, v_actor, p_season_id
  ) RETURNING id INTO v_batch_id;

  FOR v_row IN SELECT value FROM jsonb_array_elements(p_rows)
  LOOP
    IF jsonb_typeof(v_row) IS DISTINCT FROM 'object' THEN
      RAISE EXCEPTION 'Each staged row must be an object';
    END IF;
    v_row_number := nullif(v_row->>'line', '')::integer;
    IF v_row_number IS NULL OR v_row_number < 2 THEN
      RAISE EXCEPTION 'Invalid source row number';
    END IF;
    IF jsonb_typeof(coalesce(v_row->'issues', '[]'::jsonb)) IS DISTINCT FROM 'array' THEN
      RAISE EXCEPTION 'Row review flags must be an array';
    END IF;
    IF jsonb_array_length(coalesce(v_row->'issues', '[]'::jsonb)) > 0 THEN
      v_rows_with_errors := v_rows_with_errors + 1;
    END IF;

    INSERT INTO public.sports_connect_import_rows (
      import_batch_id, source_row_number, external_player_id, first_name, last_name,
      birth_date_text, birth_date, source_program, source_division,
      registration_number, payment_status, league_age, review_flags, coach_kid, waitlist
    ) VALUES (
      v_batch_id,
      v_row_number,
      nullif(left(coalesce(v_row->>'playerId', ''), 200), ''),
      left(coalesce(v_row->>'firstName', ''), 200),
      left(coalesce(v_row->>'lastName', ''), 200),
      left(coalesce(v_row->>'birthDate', ''), 40),
      public.try_parse_iso_date(v_row->>'birthDate'),
      left(coalesce(v_row->>'program', ''), 300),
      left(coalesce(v_row->>'division', ''), 200),
      nullif(left(coalesce(v_row->>'registrationNumber', ''), 200), ''),
      left(coalesce(v_row->>'paymentStatus', ''), 100),
      CASE WHEN coalesce(v_row->>'leagueAge', '') ~ '^\d{1,2}$'
           THEN (v_row->>'leagueAge')::integer ELSE NULL END,
      coalesce(v_row->'issues', '[]'::jsonb),
      CASE WHEN jsonb_typeof(v_row->'coachKid') = 'boolean' THEN (v_row->>'coachKid')::boolean END,
      CASE WHEN jsonb_typeof(v_row->'waitlist') = 'boolean' THEN (v_row->>'waitlist')::boolean END
    );
  END LOOP;

  -- Rows for players already registered this season are compared with their registration.
  PERFORM private.sync_import_batch(v_batch_id, v_actor);

  UPDATE public.import_batches SET rows_with_errors = v_rows_with_errors WHERE id = v_batch_id;
  INSERT INTO public.audit_log (actor_user_id, action, target_table, target_id, reason, after_data)
  VALUES (
    v_actor, 'sports_connect_import_staged', 'import_batches', v_batch_id::text,
    'Validated CSV saved to staging; player and registration records were not changed',
    jsonb_build_object('season_id', p_season_id, 'rows_received', v_rows_received,
                       'rows_with_review_flags', v_rows_with_errors,
                       'source_file_name', left(p_source_file_name, 255))
  );
  RETURN v_batch_id;
END;
$function$;

-- Committing a row sets the waitlist flag (a walk-up linked to the row keeps its own when the file says nothing).
CREATE OR REPLACE FUNCTION public.commit_sports_connect_import_row(p_row_id bigint, p_reason text)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  v_actor uuid := auth.uid();
  v_row record;
  v_player_id bigint;
  v_player_season_id bigint;
  v_existing record;
  v_linked_on_site boolean := false;
  v_before jsonb;
  v_after jsonb;
  v_season_is_closed boolean;
  v_reg_number text;
  v_bib integer;
  v_bib_note text;
BEGIN
  IF v_actor IS NULL OR NOT public.can_register(private.import_row_season(p_row_id)) THEN
    RAISE EXCEPTION 'Administrator access required'
      USING ERRCODE = '42501';
  END IF;

  IF length(btrim(coalesce(p_reason, ''))) < 5
     OR length(p_reason) > 1000 THEN
    RAISE EXCEPTION
      'Provide a commit reason between 5 and 1000 characters';
  END IF;

  SELECT r.*,
         b.season_id AS batch_season_id,
         b.import_type AS batch_import_type
    INTO v_row
  FROM public.sports_connect_import_rows AS r
  JOIN public.import_batches AS b
    ON b.id = r.import_batch_id
  WHERE r.id = p_row_id
  FOR UPDATE OF r;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Staged import row or its batch was not found';
  END IF;

  IF v_row.review_state = 'committed' THEN
    IF v_row.committed_player_season_id IS NULL THEN
      RAISE EXCEPTION
        'Row is marked committed but has no committed registration id';
    END IF;
    RETURN v_row.committed_player_season_id;
  END IF;

  IF v_row.review_state NOT IN ('approved_new', 'approved_match') THEN
    RAISE EXCEPTION
      'Only approved_new or approved_match rows can be committed';
  END IF;

  IF v_row.batch_import_type <> 'players' THEN
    RAISE EXCEPTION
      'Only player import batches can be committed by this function';
  END IF;

  IF v_row.batch_season_id IS NULL THEN
    RAISE EXCEPTION
      'The import batch must be associated with a season';
  END IF;

  SELECT s.is_closed
    INTO v_season_is_closed
  FROM public.seasons AS s
  WHERE s.id = v_row.batch_season_id
  FOR SHARE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'The import batch season does not exist';
  END IF;

  IF v_season_is_closed THEN
    RAISE EXCEPTION 'Cannot commit registrations into a closed season';
  END IF;

  IF length(btrim(coalesce(v_row.first_name, ''))) = 0
     OR length(btrim(coalesce(v_row.last_name, ''))) = 0 THEN
    RAISE EXCEPTION
      'First and last name are required before committing a row';
  END IF;

  v_before := to_jsonb(v_row);

  -- The league keeps the bib in Sports Connect's Registration Number. Use it when it is a whole number;
  -- otherwise leave the bib blank (set it later by bib upload or on the Players page).
  v_reg_number := nullif(btrim(v_row.registration_number), '');
  IF v_reg_number ~ '^[0-9]{1,9}$' AND v_reg_number::integer > 0 THEN
    v_bib := v_reg_number::integer;
  ELSIF v_reg_number IS NOT NULL THEN
    v_bib_note := format('Registration Number %s is not a whole number, so no bib was set.', v_reg_number);
  END IF;

  IF v_row.review_state = 'approved_match' THEN
    IF v_row.matched_player_id IS NULL THEN
      RAISE EXCEPTION
        'An approved match must identify an existing player';
    END IF;

    PERFORM 1
    FROM public.players AS p
    WHERE p.id = v_row.matched_player_id
    FOR SHARE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'The selected player no longer exists';
    END IF;

    v_player_id := v_row.matched_player_id;

    SELECT ps.id, ps.registration_source, ps.external_player_id
      INTO v_existing
    FROM public.player_seasons AS ps
    WHERE ps.player_id = v_player_id
      AND ps.season_id = v_row.batch_season_id
    FOR UPDATE;

    IF FOUND THEN
      IF v_existing.registration_source = 'on_site' AND v_existing.external_player_id IS NULL THEN
        -- Keep a bib given on site; otherwise use the Registration Number if no one else has it.
        IF v_bib IS NOT NULL AND EXISTS (
          SELECT 1 FROM public.player_seasons ps
          WHERE ps.season_id = v_row.batch_season_id AND ps.evaluation_number = v_bib AND ps.id <> v_existing.id
        ) THEN
          v_bib_note := format('Bib %s is already used by another player, so no bib was set from the Registration Number.', v_bib);
          v_bib := NULL;
        END IF;
        UPDATE public.player_seasons
        SET evaluation_number = COALESCE(evaluation_number, v_bib),
            is_coach_kid = COALESCE(v_row.coach_kid, is_coach_kid),
            is_waitlisted = COALESCE(v_row.waitlist, is_waitlisted),
            external_registration_id = nullif(btrim(v_row.registration_number), ''),
            external_player_id = nullif(btrim(v_row.external_player_id), ''),
            registration_payment_status = COALESCE(NULLIF(BTRIM(v_row.payment_status), ''), 'UNKNOWN'),
            registration_source = 'sports_connect'
        WHERE id = v_existing.id;
        v_player_season_id := v_existing.id;
        v_linked_on_site := true;
      ELSE
        RAISE EXCEPTION
          'The selected player already has a registration for this season. Review the existing registration and resolve the conflicting import identifiers before committing.';
      END IF;
    END IF;

  ELSE
    INSERT INTO public.players (
      first_name,
      last_name,
      date_of_birth
    )
    VALUES (
      btrim(v_row.first_name),
      btrim(v_row.last_name),
      v_row.birth_date
    )
    RETURNING id INTO v_player_id;
  END IF;

  IF NOT v_linked_on_site THEN
    -- One registration per Sports Connect Player Id per season: say who already has it.
    IF nullif(btrim(v_row.external_player_id), '') IS NOT NULL AND EXISTS (
      SELECT 1 FROM public.player_seasons ps
      WHERE ps.season_id = v_row.batch_season_id AND ps.external_player_id = btrim(v_row.external_player_id)
    ) THEN
      RAISE EXCEPTION 'Player Id % is already registered this season to %. Fix the Player Id in Sports Connect and import this row again.',
        btrim(v_row.external_player_id),
        (SELECT p.first_name || ' ' || p.last_name FROM public.player_seasons ps JOIN public.players p ON p.id = ps.player_id
         WHERE ps.season_id = v_row.batch_season_id AND ps.external_player_id = btrim(v_row.external_player_id) LIMIT 1);
    END IF;

    IF v_bib IS NOT NULL AND EXISTS (
      SELECT 1 FROM public.player_seasons ps
      WHERE ps.season_id = v_row.batch_season_id AND ps.evaluation_number = v_bib
    ) THEN
      v_bib_note := format('Bib %s is already used by another player, so no bib was set from the Registration Number.', v_bib);
      v_bib := NULL;
    END IF;

    INSERT INTO public.player_seasons (
      player_id,
      season_id,
      season_division_id,
      external_registration_id,
      external_player_id,
      league_age,
      evaluation_number,
      team_id,
      registration_payment_status,
      is_coach_kid,
      is_waitlisted
    )
    VALUES (
      v_player_id,
      v_row.batch_season_id,
      NULL,
      nullif(btrim(v_row.registration_number), ''),
      nullif(btrim(v_row.external_player_id), ''),
      v_row.league_age,
      v_bib,
      NULL,
      COALESCE(NULLIF(BTRIM(v_row.payment_status), ''), 'UNKNOWN'),
      COALESCE(v_row.coach_kid, false),
      COALESCE(v_row.waitlist, false)
    )
    RETURNING id INTO v_player_season_id;
  END IF;

  UPDATE public.sports_connect_import_rows
  SET review_state = 'committed',
      matched_player_id = v_player_id,
      committed_player_season_id = v_player_season_id
  WHERE id = p_row_id;

  SELECT to_jsonb(r)
    INTO v_after
  FROM public.sports_connect_import_rows AS r
  WHERE r.id = p_row_id;

  UPDATE public.import_batches
  SET rows_processed = rows_processed + 1
  WHERE id = v_row.import_batch_id;

  INSERT INTO public.audit_log (
    actor_user_id, action, target_table, target_id, reason, before_data, after_data
  )
  VALUES (
    v_actor,
    'sports_connect_import_row_committed',
    'sports_connect_import_rows',
    p_row_id::text,
    btrim(p_reason),
    v_before,
    jsonb_build_object(
      'staged_row', v_after,
      'player_id', v_player_id,
      'player_season_id', v_player_season_id,
      'season_id', v_row.batch_season_id,
      'linked_on_site_registration', v_linked_on_site,
      'evaluation_number', (SELECT evaluation_number FROM public.player_seasons WHERE id = v_player_season_id),
      'bib_note', v_bib_note
    )
  );

  RETURN v_player_season_id;
END;
$function$;

CREATE OR REPLACE FUNCTION private.import_sync_snapshot(p_player_season_id bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public'
AS $function$
  SELECT jsonb_build_object(
    'name', p.first_name || ' ' || p.last_name,
    'birth_date', COALESCE(p.date_of_birth::text, ''),
    'league_age', COALESCE(ps.league_age::text, ''),
    'bib', COALESCE(ps.evaluation_number::text, ''),
    'coach_kid', CASE WHEN ps.is_coach_kid THEN 'Yes' ELSE 'No' END,
    'waitlist', CASE WHEN ps.is_waitlisted THEN 'On the waitlist' ELSE 'Not on the waitlist' END)
  FROM public.player_seasons ps JOIN public.players p ON p.id = ps.player_id
  WHERE ps.id = p_player_season_id;
$function$;

CREATE OR REPLACE FUNCTION private.sync_import_batch(p_batch_id bigint, p_actor uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  v_season bigint;
  v_row record;
  v_reg record;
  v_snap jsonb;
  v_changes jsonb;
  v_auto jsonb;
  v_set_bib integer;
  v_reg_number text;
  v_payment text;
  v_has_evals boolean;
  v_owner text;
  v_name_differs boolean;
  v_birth_differs boolean;
  v_ignored integer;
BEGIN
  SELECT season_id INTO v_season FROM public.import_batches WHERE id = p_batch_id;

  -- A Player Id the admin ignored in an earlier batch this season, with the same division (an out-of-scope
  -- program, usually), is ignored again. It can be reopened from the Ignored tab like any ignored row.
  UPDATE public.sports_connect_import_rows r
  SET review_state = 'ignored'
  WHERE r.import_batch_id = p_batch_id AND r.review_state = 'needs_review'
    AND NULLIF(btrim(COALESCE(r.external_player_id, '')), '') IS NOT NULL
    AND NOT EXISTS (SELECT 1 FROM public.player_seasons ps WHERE ps.season_id = v_season AND ps.external_player_id = btrim(r.external_player_id))
    AND EXISTS (SELECT 1 FROM public.sports_connect_import_rows o JOIN public.import_batches ob ON ob.id = o.import_batch_id
                WHERE ob.season_id = v_season AND o.import_batch_id <> p_batch_id AND o.review_state = 'ignored'
                  AND btrim(o.external_player_id) = btrim(r.external_player_id)
                  AND upper(btrim(o.source_division)) = upper(btrim(r.source_division)));
  GET DIAGNOSTICS v_ignored = ROW_COUNT;
  IF v_ignored > 0 THEN
    INSERT INTO public.audit_log (actor_user_id, action, target_table, target_id, reason, after_data)
    VALUES (p_actor, 'sports_connect_import_rows_auto_ignored', 'import_batches', p_batch_id::text,
            'Same Player Id and division were ignored in an earlier import this season',
            jsonb_build_object('rows_ignored', v_ignored));
  END IF;

  FOR v_row IN
    SELECT r.* FROM public.sports_connect_import_rows r
    WHERE r.import_batch_id = p_batch_id AND r.review_state = 'needs_review'
      AND NULLIF(btrim(COALESCE(r.external_player_id, '')), '') IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM public.sports_connect_import_rows o
                      WHERE o.import_batch_id = r.import_batch_id AND o.id <> r.id
                        AND btrim(o.external_player_id) = btrim(r.external_player_id))
    ORDER BY r.source_row_number
  LOOP
    SELECT ps.id, ps.player_id, ps.league_age, ps.league_age_source, ps.evaluation_number, ps.is_coach_kid, ps.is_waitlisted, ps.team_id,
           ps.registration_payment_status, ps.external_registration_id, p.first_name, p.last_name, p.date_of_birth
      INTO v_reg
    FROM public.player_seasons ps JOIN public.players p ON p.id = ps.player_id
    WHERE ps.season_id = v_season AND ps.external_player_id = btrim(v_row.external_player_id)
    FOR UPDATE OF ps;
    CONTINUE WHEN NOT FOUND;

    v_name_differs := btrim(v_row.first_name) IS DISTINCT FROM v_reg.first_name OR btrim(v_row.last_name) IS DISTINCT FROM v_reg.last_name;
    v_birth_differs := v_row.birth_date IS NOT NULL AND v_row.birth_date IS DISTINCT FROM v_reg.date_of_birth;

    IF v_name_differs AND v_birth_differs THEN
      -- Probably a different child carrying the same Player Id. Leave it for row review.
      UPDATE public.sports_connect_import_rows
      SET existing_player_season_id = v_reg.id,
          review_flags = review_flags || jsonb_build_array(format(
            'Player Id already registered to %s %s (born %s); name and birthdate both differ',
            v_reg.first_name, v_reg.last_name, COALESCE(v_reg.date_of_birth::text, 'unknown')))
      WHERE id = v_row.id;
      CONTINUE;
    END IF;

    v_snap := private.import_sync_snapshot(v_reg.id);
    v_has_evals := EXISTS (SELECT 1 FROM public.evaluations e WHERE e.player_season_id = v_reg.id);
    v_changes := '[]'::jsonb;
    v_auto := '[]'::jsonb;
    v_set_bib := NULL;

    IF v_name_differs THEN
      v_changes := v_changes || jsonb_build_object('field', 'name', 'label', 'Name', 'current', v_snap->>'name',
        'incoming', btrim(v_row.first_name) || ' ' || btrim(v_row.last_name));
    END IF;
    IF v_birth_differs THEN
      -- No dates stored: a fingerprint of the app's value notices later edits (birthdate protection).
      v_changes := v_changes || jsonb_build_object('field', 'birth_date', 'label', 'Birthdate', 'current', NULL,
        'incoming', NULL, 'check', md5(COALESCE(v_snap->>'birth_date', '')));
    END IF;
    IF v_row.league_age IS NOT NULL AND v_row.league_age IS DISTINCT FROM v_reg.league_age THEN
      v_changes := v_changes || jsonb_build_object('field', 'league_age', 'label', 'Age group', 'current', v_snap->>'league_age',
        'incoming', v_row.league_age::text,
        'note', CASE WHEN v_reg.league_age_source = 'admin' THEN 'The current age group was set by hand on the Players page.' END,
        'blocked', CASE WHEN v_has_evals THEN 'This player already has scores in age group ' || v_reg.league_age || ', so the age group can''t change.' END);
    END IF;

    v_reg_number := NULLIF(btrim(COALESCE(v_row.registration_number, '')), '');
    IF v_reg_number ~ '^[0-9]{1,9}$' AND v_reg_number::integer > 0 AND v_reg_number::integer IS DISTINCT FROM v_reg.evaluation_number THEN
      v_owner := private.bib_owner_label(v_season, v_reg_number::integer, v_reg.id);
      IF v_reg.evaluation_number IS NULL AND v_owner IS NULL THEN
        v_set_bib := v_reg_number::integer;
        v_auto := v_auto || jsonb_build_object('field', 'bib', 'label', 'Bib', 'current', '', 'incoming', v_reg_number);
      ELSE
        v_changes := v_changes || jsonb_build_object('field', 'bib', 'label', 'Bib (from Registration Number)',
          'current', v_snap->>'bib', 'incoming', v_reg_number,
          'blocked', CASE WHEN v_owner IS NOT NULL THEN 'Bib ' || v_reg_number || ' is already used by ' || v_owner || '.' END);
      END IF;
    END IF;

    IF v_row.coach_kid IS NOT NULL AND v_row.coach_kid IS DISTINCT FROM v_reg.is_coach_kid THEN
      v_changes := v_changes || jsonb_build_object('field', 'coach_kid', 'label', 'Coach''s kid', 'current', v_snap->>'coach_kid',
        'incoming', CASE WHEN v_row.coach_kid THEN 'Yes' ELSE 'No' END);
    END IF;

    -- Waitlist changes always wait for a tick, so whoever imports sees each one.
    IF v_row.waitlist IS NOT NULL AND v_row.waitlist IS DISTINCT FROM v_reg.is_waitlisted THEN
      v_changes := v_changes || jsonb_build_object('field', 'waitlist', 'label', 'Waitlist', 'current', v_snap->>'waitlist',
        'incoming', CASE WHEN v_row.waitlist THEN 'On the waitlist' ELSE 'Not on the waitlist' END,
        'blocked', CASE WHEN v_row.waitlist AND v_reg.team_id IS NOT NULL THEN
          'This player is already on ' || (SELECT name FROM public.teams WHERE id = v_reg.team_id) || '. Move them off the team first.' END);
    END IF;

    v_payment := COALESCE(NULLIF(btrim(v_row.payment_status), ''), 'UNKNOWN');
    IF v_payment IS DISTINCT FROM v_reg.registration_payment_status THEN
      v_auto := v_auto || jsonb_build_object('field', 'payment_status', 'label', 'Payment status',
        'current', v_reg.registration_payment_status, 'incoming', v_payment);
    END IF;
    -- Registration Numbers are unique per season; leave it alone when another registration has it.
    IF v_reg_number IS DISTINCT FROM v_reg.external_registration_id AND NOT EXISTS (
      SELECT 1 FROM public.player_seasons o WHERE o.season_id = v_season AND o.id <> v_reg.id AND o.external_registration_id = v_reg_number
    ) THEN
      v_auto := v_auto || jsonb_build_object('field', 'registration_number', 'label', 'Registration Number',
        'current', COALESCE(v_reg.external_registration_id, ''), 'incoming', COALESCE(v_reg_number, ''));
    END IF;

    IF jsonb_array_length(v_auto) > 0 THEN
      UPDATE public.player_seasons
      SET registration_payment_status = v_payment,
          external_registration_id = CASE WHEN v_auto @> '[{"field": "registration_number"}]' THEN v_reg_number ELSE external_registration_id END,
          evaluation_number = COALESCE(v_set_bib, evaluation_number)
      WHERE id = v_reg.id;
      INSERT INTO public.audit_log (actor_user_id, action, target_table, target_id, reason, before_data, after_data)
      VALUES (p_actor, 'registration_synced_from_import', 'player_seasons', v_reg.id::text,
              format('Updated automatically from Sports Connect import batch %s, line %s', p_batch_id, v_row.source_row_number),
              (SELECT jsonb_object_agg(c->>'field', c->'current') FROM jsonb_array_elements(v_auto) c),
              (SELECT jsonb_object_agg(c->>'field', c->'incoming') FROM jsonb_array_elements(v_auto) c));
    END IF;

    UPDATE public.sports_connect_import_rows
    SET existing_player_season_id = v_reg.id,
        sync_changes = (SELECT COALESCE(jsonb_agg(c || jsonb_build_object('auto', true, 'applied', true)), '[]'::jsonb) FROM jsonb_array_elements(v_auto) c)
                       || (SELECT COALESCE(jsonb_agg(c || jsonb_build_object('auto', false)), '[]'::jsonb) FROM jsonb_array_elements(v_changes) c),
        review_state = CASE WHEN jsonb_array_length(v_changes) > 0 THEN 'has_changes' ELSE 'up_to_date' END,
        matched_player_id = v_reg.player_id
    WHERE id = v_row.id;
  END LOOP;
END;
$function$;

-- A ticked waitlist change is applied like the other fields.
CREATE OR REPLACE FUNCTION public.apply_import_row_changes(p_row_id bigint, p_fields text[], p_reason text)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  v_actor uuid := auth.uid();
  v_row record;
  v_snap jsonb;
  v_change jsonb;
  v_field text;
  v_fields text[] := COALESCE(p_fields, '{}');
  v_new jsonb := '[]'::jsonb;
  v_before jsonb := '{}'::jsonb;
  v_after jsonb := '{}'::jsonb;
  v_applied integer := 0;
  v_owner text;
BEGIN
  IF v_actor IS NULL OR NOT public.can_register(private.import_row_season(p_row_id)) THEN
    RAISE EXCEPTION 'Administrator access required' USING ERRCODE = '42501';
  END IF;
  IF length(btrim(COALESCE(p_reason, ''))) < 5 OR length(p_reason) > 1000 THEN
    RAISE EXCEPTION 'Give a reason between 5 and 1000 characters.';
  END IF;

  SELECT r.*, b.season_id, s.is_closed, ps.player_id AS reg_player_id
    INTO v_row
  FROM public.sports_connect_import_rows r
  JOIN public.import_batches b ON b.id = r.import_batch_id
  JOIN public.seasons s ON s.id = b.season_id
  LEFT JOIN public.player_seasons ps ON ps.id = r.existing_player_season_id
  WHERE r.id = p_row_id
  FOR UPDATE OF r;
  IF NOT FOUND THEN RAISE EXCEPTION 'Staged import row not found'; END IF;
  IF v_row.review_state <> 'has_changes' THEN RAISE EXCEPTION 'This row has no changes waiting.'; END IF;
  IF v_row.is_closed THEN RAISE EXCEPTION 'This season is closed.'; END IF;
  IF v_row.reg_player_id IS NULL THEN RAISE EXCEPTION 'The existing registration no longer exists. Stage the file again.'; END IF;

  FOREACH v_field IN ARRAY v_fields LOOP
    IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_row.sync_changes) c WHERE c->>'field' = v_field AND NOT (c->>'auto')::boolean) THEN
      RAISE EXCEPTION 'No waiting change for %.', v_field;
    END IF;
  END LOOP;

  PERFORM 1 FROM public.player_seasons WHERE id = v_row.existing_player_season_id FOR UPDATE;
  v_snap := private.import_sync_snapshot(v_row.existing_player_season_id);

  FOR v_change IN SELECT value FROM jsonb_array_elements(v_row.sync_changes) LOOP
    IF (v_change->>'auto')::boolean OR NOT (v_change->>'field' = ANY (v_fields)) THEN
      v_new := v_new || CASE WHEN (v_change->>'auto')::boolean THEN v_change ELSE v_change || '{"applied": false}'::jsonb END;
      CONTINUE;
    END IF;
    v_field := v_change->>'field';
    IF v_change->>'blocked' IS NOT NULL THEN
      RAISE EXCEPTION '%', v_change->>'blocked';
    END IF;
    IF (v_field = 'birth_date' AND md5(COALESCE(v_snap->>v_field, '')) IS DISTINCT FROM v_change->>'check')
       OR (v_field <> 'birth_date' AND v_snap->>v_field IS DISTINCT FROM v_change->>'current') THEN
      RAISE EXCEPTION '% was changed in the app after this file was staged. Stage the file again to compare.', v_change->>'label';
    END IF;

    IF v_field = 'name' THEN
      UPDATE public.players SET first_name = btrim(v_row.first_name), last_name = btrim(v_row.last_name), updated_at = now()
      WHERE id = v_row.reg_player_id;
    ELSIF v_field = 'birth_date' THEN
      UPDATE public.players SET date_of_birth = v_row.birth_date, updated_at = now() WHERE id = v_row.reg_player_id;
    ELSIF v_field = 'league_age' THEN
      IF EXISTS (SELECT 1 FROM public.evaluations e WHERE e.player_season_id = v_row.existing_player_season_id) THEN
        RAISE EXCEPTION 'This player already has scores, so the age group can''t change.';
      END IF;
      UPDATE public.player_seasons SET league_age = v_row.league_age, league_age_source = 'import'
      WHERE id = v_row.existing_player_season_id;
    ELSIF v_field = 'bib' THEN
      v_owner := private.bib_owner_label(v_row.season_id, (v_change->>'incoming')::integer, v_row.existing_player_season_id);
      IF v_owner IS NOT NULL THEN
        RAISE EXCEPTION 'Bib % is already used by %.', v_change->>'incoming', v_owner;
      END IF;
      UPDATE public.player_seasons SET evaluation_number = (v_change->>'incoming')::integer
      WHERE id = v_row.existing_player_season_id;
    ELSIF v_field = 'coach_kid' THEN
      UPDATE public.player_seasons SET is_coach_kid = (v_change->>'incoming' = 'Yes')
      WHERE id = v_row.existing_player_season_id;
    ELSIF v_field = 'waitlist' THEN
      IF v_change->>'incoming' = 'On the waitlist'
         AND EXISTS (SELECT 1 FROM public.player_seasons WHERE id = v_row.existing_player_season_id AND team_id IS NOT NULL) THEN
        RAISE EXCEPTION '% % is on a team now, so they can''t go on the waitlist. Move them off the team first.', v_row.first_name, v_row.last_name;
      END IF;
      UPDATE public.player_seasons SET is_waitlisted = (v_change->>'incoming' = 'On the waitlist')
      WHERE id = v_row.existing_player_season_id;
    END IF;

    v_before := v_before || jsonb_build_object(v_field, v_change->'current');
    v_after := v_after || jsonb_build_object(v_field, v_change->'incoming');
    v_new := v_new || (v_change || '{"applied": true}'::jsonb);
    v_applied := v_applied + 1;
  END LOOP;

  UPDATE public.sports_connect_import_rows SET sync_changes = v_new, review_state = 'changes_reviewed' WHERE id = p_row_id;

  INSERT INTO public.audit_log (actor_user_id, action, target_table, target_id, reason, before_data, after_data)
  VALUES (v_actor, 'registration_synced_from_import', 'player_seasons', v_row.existing_player_season_id::text,
          btrim(p_reason),
          jsonb_build_object('import_row_id', p_row_id, 'values', v_before),
          jsonb_build_object('import_row_id', p_row_id, 'values', v_after,
                             'kept', (SELECT COALESCE(jsonb_agg(c->>'field'), '[]'::jsonb) FROM jsonb_array_elements(v_new) c
                                      WHERE NOT (c->>'auto')::boolean AND NOT (c->>'applied')::boolean)));
  RETURN v_applied;
END;
$function$;

-- Put a player on the waitlist or take them off, with a reason (admins and registrars of the season).
CREATE FUNCTION public.admin_set_waitlist(p_player_season_id bigint, p_value boolean, p_reason text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'public'
AS $$
DECLARE
  v_ps public.player_seasons;
  v_reason text := btrim(COALESCE(p_reason, ''));
BEGIN
  SELECT * INTO v_ps FROM public.player_seasons WHERE id = p_player_season_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Player not found.'; END IF;
  IF auth.uid() IS NULL OR NOT public.can_register(v_ps.season_id) THEN
    RAISE EXCEPTION 'Administrator access required' USING ERRCODE = '42501';
  END IF;
  IF (SELECT is_closed FROM public.seasons WHERE id = v_ps.season_id) THEN RAISE EXCEPTION 'This season is closed.'; END IF;
  IF p_value IS NULL THEN RAISE EXCEPTION 'Say whether the player is on the waitlist.'; END IF;
  IF length(v_reason) < 5 OR length(v_reason) > 1000 THEN RAISE EXCEPTION 'Give a reason between 5 and 1000 characters.'; END IF;
  IF v_ps.is_waitlisted = p_value THEN
    RAISE EXCEPTION '%', CASE WHEN p_value THEN 'This player is already on the waitlist.' ELSE 'This player isn''t on the waitlist.' END;
  END IF;
  IF p_value AND v_ps.team_id IS NOT NULL THEN
    RAISE EXCEPTION 'This player is on %. Move them off the team (Team rosters) before putting them on the waitlist.',
      (SELECT name FROM public.teams WHERE id = v_ps.team_id);
  END IF;
  UPDATE public.player_seasons SET is_waitlisted = p_value WHERE id = v_ps.id;
  INSERT INTO public.audit_log (actor_user_id, action, target_table, target_id, reason, before_data, after_data)
  VALUES (auth.uid(), 'waitlist_changed', 'player_seasons', v_ps.id::text, v_reason,
          jsonb_build_object('is_waitlisted', v_ps.is_waitlisted), jsonb_build_object('is_waitlisted', p_value));
  -- Draft rooms refresh their pools.
  UPDATE public.drafts d SET updated_at = now() WHERE d.season_id = v_ps.season_id AND d.status IN ('live', 'paused');
END;
$$;
REVOKE ALL ON FUNCTION public.admin_set_waitlist(bigint, boolean, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_set_waitlist(bigint, boolean, text) TO authenticated;

-- Waitlisted players are in no division's pool.
CREATE OR REPLACE FUNCTION private.division_pool(p_season_division_id bigint)
 RETURNS TABLE(player_season_id bigint, reason text, must_draft boolean, requested text, from_division text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public'
AS $function$
  WITH sd AS (
    SELECT sd.id, sd.season_id, sd.min_age, sd.max_age FROM public.season_divisions sd WHERE sd.id = p_season_division_id
  ),
  dr AS (SELECT d.* FROM public.drafts d WHERE d.season_division_id = p_season_division_id),
  must AS (
    SELECT COALESCE((SELECT must_draft_ages FROM dr), private.default_must_draft_ages(p_season_division_id)) AS ages,
           COALESCE((SELECT pool_by_age_only FROM dr), false) AS by_age
  ),
  staff AS (
    SELECT a.coach_user_id FROM public.team_coach_assignments a JOIN public.teams t ON t.id = a.team_id
    WHERE t.season_division_id = p_season_division_id AND a.assignment_role IN ('manager', 'coach')
  ),
  kids AS (SELECT DISTINCT l.player_season_id FROM public.coach_kid_links l WHERE l.parent_user_id IN (SELECT coach_user_id FROM staff)),
  req AS (SELECT * FROM private.season_requested_divisions((SELECT season_id FROM sd))),
  leftover AS (
    SELECT lo.player_season_id, min(dv.name) AS division
    FROM public.draft_leftovers lo JOIN public.drafts d ON d.id = lo.draft_id
    JOIN public.season_divisions s2 ON s2.id = d.season_division_id JOIN public.divisions dv ON dv.id = s2.division_id
    WHERE d.status = 'done' AND d.season_division_id <> p_season_division_id
    GROUP BY lo.player_season_id
  ),
  scored AS (
    SELECT ps.id, ps.league_age, req.source_division,
      (SELECT o.mode FROM public.division_pool_overrides o WHERE o.player_season_id = ps.id AND o.season_division_id = p_season_division_id) AS here,
      EXISTS (SELECT 1 FROM public.division_pool_overrides o WHERE o.player_season_id = ps.id AND o.season_division_id <> p_season_division_id AND o.mode = 'in') AS elsewhere,
      ps.id IN (SELECT player_season_id FROM kids) AS kid,
      req.season_division_id = p_season_division_id AS requested_here,
      lo.division AS from_div
    FROM public.player_seasons ps
    CROSS JOIN sd
    LEFT JOIN req ON req.player_season_id = ps.id
    LEFT JOIN leftover lo ON lo.player_season_id = ps.id
    WHERE ps.season_id = sd.season_id AND ps.team_id IS NULL AND NOT ps.is_waitlisted
  ),
  decided AS (
    SELECT s.*, CASE
      WHEN s.here = 'out' THEN NULL
      WHEN s.here = 'in' THEN 'override_in'
      WHEN s.elsewhere THEN NULL
      WHEN s.league_age IS NULL OR s.league_age < (SELECT min_age FROM sd) OR s.league_age > (SELECT max_age FROM sd) THEN NULL
      WHEN s.kid THEN 'coach_kid'
      WHEN s.league_age = ANY (m.ages) THEN 'must_draft_age'
      WHEN m.by_age THEN 'by_age'
      WHEN s.requested_here THEN 'requested'
      WHEN s.from_div IS NOT NULL THEN 'from_above'
    END AS reason, m.ages
    FROM scored s CROSS JOIN must m
  )
  SELECT d.id, d.reason, d.kid OR COALESCE(d.league_age = ANY (d.ages), false), d.source_division, d.from_div
  FROM decided d WHERE d.reason IS NOT NULL;
$function$;

-- Move player onto a team takes a waitlisted player off the waitlist (the note says why).
CREATE OR REPLACE FUNCTION public.admin_move_player(p_player_season_id bigint, p_to_team_id bigint, p_note text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  v_ps public.player_seasons;
  v_to public.teams;
  v_from_name text;
  v_note text := btrim(COALESCE(p_note, ''));
  v_pick record;
  v_removed boolean := false;
BEGIN
  SELECT * INTO v_ps FROM public.player_seasons WHERE id = p_player_season_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Player not found.'; END IF;
  PERFORM private.assert_team_editor(v_ps.season_id);
  IF length(v_note) < 3 THEN RAISE EXCEPTION 'Add a short note saying why.'; END IF;
  SELECT name INTO v_from_name FROM public.teams WHERE id = v_ps.team_id;

  IF p_to_team_id IS NULL THEN
    IF v_ps.team_id IS NULL THEN RAISE EXCEPTION 'This player isn''t on a team.'; END IF;
    UPDATE public.player_seasons SET team_id = NULL, season_division_id = NULL WHERE id = v_ps.id;
    -- A pick in a draft still running is removed: that slot opens again and comes up next.
    FOR v_pick IN SELECT dp.* FROM public.draft_picks dp JOIN public.drafts d ON d.id = dp.draft_id
                  WHERE dp.player_season_id = v_ps.id AND d.status IN ('live', 'paused') LOOP
      DELETE FROM public.draft_picks WHERE id = v_pick.id;
      UPDATE public.drafts SET clock_started_at = now(), updated_at = now() WHERE id = v_pick.draft_id;
      v_removed := true;
      INSERT INTO public.audit_log (actor_user_id, action, target_table, target_id, reason, before_data)
      VALUES (auth.uid(), 'draft_pick_removed', 'player_seasons', v_ps.id::text, v_note, to_jsonb(v_pick));
      PERFORM private.draft_advance(v_pick.draft_id);
    END LOOP;
  ELSE
    SELECT * INTO v_to FROM public.teams WHERE id = p_to_team_id;
    IF NOT FOUND OR v_to.season_id <> v_ps.season_id THEN RAISE EXCEPTION 'Team not found in this season.'; END IF;
    IF v_ps.team_id = v_to.id THEN RAISE EXCEPTION 'This player is already on %.', v_to.name; END IF;
    UPDATE public.player_seasons SET team_id = v_to.id, season_division_id = v_to.season_division_id, is_waitlisted = false WHERE id = v_ps.id;
    -- Placing a waitlisted player on a team takes them off the waitlist.
    IF v_ps.is_waitlisted THEN
      INSERT INTO public.audit_log (actor_user_id, action, target_table, target_id, reason, before_data, after_data)
      VALUES (auth.uid(), 'waitlist_changed', 'player_seasons', v_ps.id::text, 'Placed on ' || v_to.name || ': ' || v_note,
              jsonb_build_object('is_waitlisted', true), jsonb_build_object('is_waitlisted', false));
    END IF;
    DELETE FROM public.draft_sibling_queue WHERE player_season_id = v_ps.id;
    DELETE FROM public.draft_sibling_asks WHERE player_season_id = v_ps.id;
    UPDATE public.drafts d SET updated_at = now() WHERE d.status IN ('live', 'paused')
      AND (d.season_division_id = v_to.season_division_id OR EXISTS (SELECT 1 FROM public.draft_picks dp WHERE dp.draft_id = d.id AND dp.player_season_id = v_ps.id));
  END IF;

  INSERT INTO public.roster_moves (season_id, player_season_id, from_team_id, to_team_id, from_team_name, to_team_name, pick_removed, note, moved_by)
  VALUES (v_ps.season_id, v_ps.id, v_ps.team_id, p_to_team_id, v_from_name, v_to.name, v_removed, v_note, auth.uid());
  INSERT INTO public.audit_log (actor_user_id, action, target_table, target_id, reason, before_data, after_data)
  VALUES (auth.uid(), 'roster_move', 'player_seasons', v_ps.id::text, v_note,
          jsonb_build_object('team_id', v_ps.team_id, 'team', v_from_name),
          jsonb_build_object('team_id', p_to_team_id, 'team', v_to.name, 'pick_removed', v_removed));
END $function$;

CREATE OR REPLACE FUNCTION public.admin_place_players(p_season_division_id bigint, p_assignments jsonb, p_settings jsonb)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  v_sd public.season_divisions;
  v_row record;
  v_ps public.player_seasons;
  v_team public.teams;
  v_n integer := 0;
BEGIN
  SELECT * INTO v_sd FROM public.season_divisions WHERE id = p_season_division_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Division not found.'; END IF;
  PERFORM private.assert_team_editor(v_sd.season_id);
  IF EXISTS (SELECT 1 FROM public.drafts WHERE season_division_id = p_season_division_id AND status IN ('live', 'paused')) THEN
    RAISE EXCEPTION 'This division''s draft is running. Finish it first.';
  END IF;
  IF jsonb_typeof(p_assignments) <> 'array' OR jsonb_array_length(p_assignments) = 0 THEN RAISE EXCEPTION 'Nothing to place.'; END IF;
  FOR v_row IN SELECT * FROM jsonb_to_recordset(p_assignments) AS x(player_season_id bigint, team_id bigint) LOOP
    SELECT * INTO v_ps FROM public.player_seasons WHERE id = v_row.player_season_id FOR UPDATE;
    SELECT * INTO v_team FROM public.teams WHERE id = v_row.team_id;
    IF v_ps.id IS NULL OR v_ps.season_id <> v_sd.season_id THEN RAISE EXCEPTION 'Player % not found in this season.', v_row.player_season_id; END IF;
    IF v_team.id IS NULL OR v_team.season_division_id <> p_season_division_id THEN RAISE EXCEPTION 'A team isn''t in this division.'; END IF;
    IF v_ps.is_waitlisted THEN
      RAISE EXCEPTION '% % is on the waitlist. Take them off it first, or use Move player on Team rosters.', (SELECT first_name FROM public.players WHERE id = v_ps.player_id), (SELECT last_name FROM public.players WHERE id = v_ps.player_id);
    END IF;
    IF v_ps.team_id IS NOT NULL THEN
      RAISE EXCEPTION '% % is already on a team. Load the team maker again.', (SELECT first_name FROM public.players WHERE id = v_ps.player_id), (SELECT last_name FROM public.players WHERE id = v_ps.player_id);
    END IF;
    UPDATE public.player_seasons SET team_id = v_team.id, season_division_id = p_season_division_id WHERE id = v_ps.id;
    INSERT INTO public.roster_moves (season_id, player_season_id, from_team_id, to_team_id, to_team_name, note, moved_by, kind)
    VALUES (v_sd.season_id, v_ps.id, NULL, v_team.id, v_team.name, 'Team maker', auth.uid(), 'team_maker');
    v_n := v_n + 1;
  END LOOP;
  INSERT INTO public.audit_log (actor_user_id, action, target_table, target_id, after_data)
  VALUES (auth.uid(), 'teams_generated', 'season_divisions', p_season_division_id::text,
          jsonb_build_object('placed', v_n, 'settings', COALESCE(p_settings, '{}'::jsonb)));
  RETURN v_n;
END $function$;

CREATE OR REPLACE FUNCTION private.player_brief(p_player_season_id bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public'
AS $function$
  SELECT jsonb_build_object('player_season_id', ps.id, 'first_name', p.first_name, 'last_name', p.last_name,
    'league_age', ps.league_age, 'bib', ps.evaluation_number, 'is_coach_kid', ps.is_coach_kid,
    'waitlisted', ps.is_waitlisted)
  FROM public.player_seasons ps JOIN public.players p ON p.id = ps.player_id WHERE ps.id = p_player_season_id;
$function$;

CREATE OR REPLACE FUNCTION public.draft_setup(p_season_division_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE
  v_sd public.season_divisions;
  v_name text;
  v_draft public.drafts;
  v_teams integer;
BEGIN
  SELECT * INTO v_sd FROM public.season_divisions WHERE id = p_season_division_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Division not found.'; END IF;
  PERFORM private.assert_draft_viewer(v_sd.season_id);
  SELECT d.name INTO v_name FROM public.divisions d WHERE d.id = v_sd.division_id;
  SELECT * INTO v_draft FROM public.drafts WHERE season_division_id = p_season_division_id;
  SELECT count(*) INTO v_teams FROM public.teams WHERE season_division_id = p_season_division_id;

  RETURN (
  WITH setup_pool AS (SELECT * FROM private.division_pool(p_season_division_id)),
  -- Overall ratings for ranking: the same numbers as the draft report.
  setup_ratings AS (
    SELECT s.player_season_id, s.evaluator_overall, s.coach_overall, s.prior_overall, s.coach_evaluations + s.evaluator_evaluations AS evaluations
    FROM public.evaluation_sessions es
    CROSS JOIN LATERAL private.session_player_summary(es.id, auth.uid()) s
    WHERE es.season_id = v_sd.season_id AND es.league_age IN (
      SELECT ps.league_age FROM public.player_seasons ps WHERE ps.id IN (SELECT player_season_id FROM setup_pool))
  ),
  setup_rank AS (
    SELECT p.player_season_id, row_number() OVER (ORDER BY r.evaluator_overall DESC NULLS LAST, r.coach_overall DESC NULLS LAST, p.player_season_id) AS rank
    FROM setup_pool p LEFT JOIN setup_ratings r ON r.player_season_id = p.player_season_id
  ),
  -- Players who are also in another division's pool (for example an 11-year-old who asked for Majors is also
  -- must-draft in AAA, and drops there if Majors doesn't take them).
  other_pools AS (
    SELECT op.player_season_id, array_agg(d2.name ORDER BY d2.sort_order) AS names
    FROM public.season_divisions s2 JOIN public.divisions d2 ON d2.id = s2.division_id
    CROSS JOIN LATERAL private.division_pool(s2.id) op
    WHERE s2.season_id = v_sd.season_id AND s2.id <> p_season_division_id
    GROUP BY op.player_season_id
  ),
  kid_rows AS (
    SELECT l.player_season_id, l.parent_user_id, t.id AS team_id, t.name AS team, a.assignment_role,
      row_number() OVER (PARTITION BY t.id ORDER BY CASE a.assignment_role WHEN 'manager' THEN 1 ELSE 2 END, l.player_season_id) AS kid_order
    FROM public.coach_kid_links l
    JOIN public.team_coach_assignments a ON a.coach_user_id = l.parent_user_id AND a.assignment_role IN ('manager', 'coach')
    JOIN public.teams t ON t.id = a.team_id AND t.season_division_id = p_season_division_id
    WHERE l.season_id = v_sd.season_id
  )
  SELECT jsonb_build_object(
    'division', jsonb_build_object('season_division_id', v_sd.id, 'name', v_name, 'min_age', v_sd.min_age, 'max_age', v_sd.max_age,
                                   'season_id', v_sd.season_id, 'season', (SELECT name FROM public.seasons WHERE id = v_sd.season_id),
                                   'season_closed', (SELECT is_closed FROM public.seasons WHERE id = v_sd.season_id)),
    'draft', CASE WHEN v_draft.id IS NULL THEN NULL ELSE to_jsonb(v_draft) || jsonb_build_object(
               'copied_from', (SELECT s.name FROM public.drafts p JOIN public.seasons s ON s.id = p.season_id WHERE p.id = v_draft.copied_from_draft_id)) END,
    'previous', (SELECT jsonb_build_object('season', s.name) FROM public.seasons s WHERE s.id = (private.previous_draft(p_season_division_id)).season_id),
    'teams', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object('team_id', t.id, 'name', t.name, 'position', x.position, 'roster_size', x.roster_size,
        'manager', (SELECT private.person_name(a.coach_user_id) FROM public.team_coach_assignments a WHERE a.team_id = t.id AND a.assignment_role = 'manager'),
        'coach', (SELECT private.person_name(a.coach_user_id) FROM public.team_coach_assignments a WHERE a.team_id = t.id AND a.assignment_role = 'coach'))
        ORDER BY x.position NULLS LAST, t.name), '[]')
      FROM public.teams t LEFT JOIN public.draft_teams x ON x.team_id = t.id AND x.draft_id = v_draft.id
      WHERE t.season_division_id = p_season_division_id),
    'pool', (
      SELECT COALESCE(jsonb_agg(private.player_brief(p.player_season_id) || jsonb_build_object(
        'reason', p.reason, 'must_draft', p.must_draft, 'requested', p.requested, 'from_division', p.from_division,
        'evaluator_overall', r.evaluator_overall, 'coach_overall', r.coach_overall, 'prior_overall', r.prior_overall,
        'evaluations', COALESCE(r.evaluations, 0), 'rank', k.rank,
        'also_in', (SELECT to_jsonb(x.names) FROM other_pools x WHERE x.player_season_id = p.player_season_id),
        'sibling_group', (SELECT m.group_id FROM public.sibling_group_members m WHERE m.player_season_id = p.player_season_id),
        'note', (SELECT o.note FROM public.division_pool_overrides o WHERE o.season_division_id = p_season_division_id AND o.player_season_id = p.player_season_id))
        ORDER BY k.rank), '[]')
      FROM setup_pool p LEFT JOIN setup_ratings r ON r.player_season_id = p.player_season_id
      LEFT JOIN setup_rank k ON k.player_season_id = p.player_season_id),
    'kids', (
      SELECT COALESCE(jsonb_agg(private.player_brief(q.player_season_id) || jsonb_build_object(
        'team_id', q.team_id, 'team', q.team, 'parent', private.person_name(q.parent_user_id), 'parent_role', q.assignment_role,
        'in_pool', EXISTS (SELECT 1 FROM setup_pool p WHERE p.player_season_id = q.player_season_id),
        'round', (SELECT kr.round FROM public.draft_kid_rounds kr WHERE kr.draft_id = v_draft.id AND kr.player_season_id = q.player_season_id),
        'suggested_round', (SELECT CEIL(k.rank::numeric / GREATEST(v_teams, 1))::integer FROM setup_rank k WHERE k.player_season_id = q.player_season_id),
        'kid_order', q.kid_order)
        ORDER BY q.team, q.kid_order), '[]')
      FROM kid_rows q),
    'overrides', (
      SELECT COALESCE(jsonb_agg(private.player_brief(o.player_season_id) || jsonb_build_object('mode', o.mode, 'note', o.note,
        'by', private.person_name(o.created_by), 'at', o.created_at) ORDER BY o.created_at DESC), '[]')
      FROM public.division_pool_overrides o WHERE o.season_division_id = p_season_division_id),
    'ages', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object('league_age', es.league_age, 'status', es.status, 'released', es.published_at IS NOT NULL)
        ORDER BY es.league_age), '[]')
      FROM public.evaluation_sessions es WHERE es.season_id = v_sd.season_id AND es.league_age BETWEEN v_sd.min_age AND v_sd.max_age),
    'other_divisions', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object('season_division_id', s2.id, 'name', d2.name) ORDER BY d2.sort_order), '[]')
      FROM public.season_divisions s2 JOIN public.divisions d2 ON d2.id = s2.division_id
      WHERE s2.season_id = v_sd.season_id AND s2.id <> p_season_division_id),
    'players', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object('player_season_id', ps.id, 'first_name', pl.first_name, 'last_name', pl.last_name,
        'league_age', ps.league_age, 'bib', ps.evaluation_number) ORDER BY pl.last_name, pl.first_name), '[]')
      FROM public.player_seasons ps JOIN public.players pl ON pl.id = ps.player_id
      WHERE ps.season_id = v_sd.season_id AND ps.team_id IS NULL AND NOT ps.is_waitlisted
        AND ps.id NOT IN (SELECT player_season_id FROM setup_pool)),
    -- Waitlisted players of this division's ages: not in the pool until they're taken off the waitlist.
    'waitlisted', (
      SELECT COALESCE(jsonb_agg(private.player_brief(ps.id) ORDER BY ps.league_age DESC, pl.last_name, pl.first_name), '[]')
      FROM public.player_seasons ps JOIN public.players pl ON pl.id = ps.player_id
      WHERE ps.season_id = v_sd.season_id AND ps.team_id IS NULL AND ps.is_waitlisted
        AND ps.league_age BETWEEN v_sd.min_age AND v_sd.max_age)
  ));
END $function$;

