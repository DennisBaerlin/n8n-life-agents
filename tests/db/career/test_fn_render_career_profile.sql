-- tests/db/career/test_fn_render_career_profile.sql
-- career.fn_render_career_profile: Header-only Render des career_profile-Sidecars (fn(text)->text),
-- Ableitung "letzter Jobwechsel" render-at-fetch. NULL wenn kein facts-Sidecar.
BEGIN;
DO $$
DECLARE v_hdr TEXT;
BEGIN
  -- keine Zeile -> NULL (Engine rendert dann nur Prosa)
  IF career.fn_render_career_profile('career_profile') IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [no row -> NULL]'; END IF;

  -- facts einfuegen (clean -> Core-Denylist passt; Validator nicht registriert -> nur Denylist im Trigger)
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, managed_by, package, metadata)
  VALUES ('career_profile','t',NULL,'lazy','prose','agent','career',
    jsonb_build_object('facts', jsonb_build_object(
      'current_title','Vertriebsleiter','industry','Logistik','career_start_date', to_char(CURRENT_DATE - interval '8 years', 'YYYY-MM'),
      'skills', jsonb_build_array(jsonb_build_object('name','Stakeholder-Mgmt','level','advanced','since','2019')),
      'last_job_change_date','2022-01-15',
      '_meta', jsonb_build_object('last_confirmed_at', to_char(CURRENT_DATE,'YYYY-MM-DD')))));

  v_hdr := career.fn_render_career_profile('career_profile');
  IF v_hdr IS NULL THEN RAISE EXCEPTION 'FAIL [render NULL trotz facts]'; END IF;
  IF v_hdr NOT LIKE '%Vertriebsleiter%' OR v_hdr NOT LIKE '%Logistik%'
     OR v_hdr NOT LIKE '%Berufsstart: % (vor ~8 Jahren)%' OR v_hdr NOT LIKE '%Stakeholder-Mgmt (advanced, seit 2019)%'
     OR v_hdr LIKE '%Berufserfahrung%' THEN
    RAISE EXCEPTION 'FAIL [render content]: %', v_hdr;
  END IF;
  IF v_hdr NOT LIKE '%Letzter Jobwechsel%' THEN
    RAISE EXCEPTION 'FAIL [derived since last change]: %', v_hdr;
  END IF;
  RAISE NOTICE 'PASS test_fn_render_career_profile [no-row NULL + Header + Berufsstart/seit render-at-fetch + Wechsel]';
END $$;
-- Lesen -> ergaenzen -> ganze Liste zurueckschreiben, ueber dieselben fns wie load_context und tool_set_profile_facts:
-- skills wird im Ganzen ersetzt, also muss der Header jede Faehigkeit samt Level und Beginn tragen, sonst geht sie verloren.
DO $$
DECLARE
  v_names  TEXT[] := ARRAY['Bauplanung','CAD','Excel','Englisch','Kalkulation','Vergaberecht','Teamleitung',
                           'Arbeitsschutz','Word, Excel','Holzbau','Vermessung','Terminplanung'];
  v_before JSONB;
  v_seen   JSONB;
  v_after  JSONB;
  v_res    JSONB;
  v_text   TEXT;
BEGIN
  INSERT INTO core.package_registry (package, status) VALUES ('career', 'active')
  ON CONFLICT (package) DO UPDATE SET status = 'active';
  INSERT INTO core.context_validators (context_name, validate_fn, package)
  VALUES ('career_profile', 'career.fn_validate_career_profile', 'career')
  ON CONFLICT (context_name) DO UPDATE SET validate_fn = EXCLUDED.validate_fn;
  INSERT INTO core.context_renderers (context_name, render_fn, package)
  VALUES ('career_profile', 'career.fn_render_career_profile', 'career')
  ON CONFLICT (context_name) DO UPDATE SET render_fn = EXCLUDED.render_fn;
  INSERT INTO core.context_scopes (context_name, scope, write_permission, package)
  VALUES ('career_profile', 'per_user', 'own_user_only', 'career')
  ON CONFLICT (context_name) DO UPDATE SET scope = EXCLUDED.scope, write_permission = EXCLUDED.write_permission;
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family', 'test fixture', NULL, 'lazy', 'prose',
          jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
            jsonb_build_object('person_id','erika','first_name','Erika','last_name','M','role','owner',
                               'birth_date','1980-05-20','telegram_user_id',111)))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;

  SELECT jsonb_agg(jsonb_build_object('name', n, 'level', 'advanced', 'since', (2000 + o)::text) ORDER BY o)
    INTO v_before FROM unnest(v_names) WITH ORDINALITY u(n, o);
  v_res := agent.fn_set_own_context_facts(jsonb_build_object('context_name','career_profile','chat_id','111',
    'facts', jsonb_build_object('current_title','Bauleiter','skills', v_before)));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [12 skills stored]: %', v_res; END IF;

  -- was der Coach sieht, zurueck in die Rohform
  SELECT content INTO v_text FROM core.fn_fetch_context('career_profile', '111');
  SELECT jsonb_agg(jsonb_build_object('name', m[1], 'level', m[2], 'since', m[3]) ORDER BY o) INTO v_seen
    FROM regexp_matches(substring(v_text FROM 'Kompetenzen: ([^\n]*)'), '(?:^|; )([^;(]+) \((\w+), seit (\d{4})\)', 'g')
         WITH ORDINALITY r(m, o);
  IF v_seen IS DISTINCT FROM v_before THEN
    RAISE EXCEPTION 'FAIL [coach sees % of 12 skills]: %', COALESCE(jsonb_array_length(v_seen), 0), v_text;
  END IF;

  -- neue Faehigkeit dazu -> alle bisherigen bleiben
  v_res := agent.fn_set_own_context_facts(jsonb_build_object('context_name','career_profile','chat_id','111',
    'facts', jsonb_build_object('skills', v_seen || '[{"name":"Python","level":"beginner"}]'::jsonb)));
  SELECT metadata#>'{facts,skills}' INTO v_after FROM agent.core_contexts WHERE name = 'career_profile__erika';
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR jsonb_array_length(v_after) <> 13 OR NOT v_after @> v_before THEN
    RAISE EXCEPTION 'FAIL [add keeps the others]: % %', v_res, v_after;
  END IF;

  -- ausdrueckliches Entfernen = Liste ohne den Eintrag
  v_res := agent.fn_set_own_context_facts(jsonb_build_object('context_name','career_profile','chat_id','111',
    'facts', jsonb_build_object('skills', (SELECT jsonb_agg(s) FROM jsonb_array_elements(v_after) s WHERE s->>'name' <> 'CAD'))));
  SELECT content INTO v_text FROM core.fn_fetch_context('career_profile', '111');
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR v_text LIKE '%CAD%'
     OR v_text NOT LIKE '%Terminplanung (advanced, seit 2012); Python (beginner)%' THEN
    RAISE EXCEPTION 'FAIL [explicit removal]: % %', v_res, v_text;
  END IF;
  RAISE NOTICE 'PASS test_fn_render_career_profile [12 Faehigkeiten sichtbar, Ergaenzen behaelt alle, Entfernen geht]';
END $$;
ROLLBACK;
