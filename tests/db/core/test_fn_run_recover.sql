-- tests/db/core/test_fn_run_recover.sql
-- Nach einem Abbruch und beim Aufräumen: agent.fn_run_recover / fn_run_prune.
-- Invarianten:
--   * jeder laufende Lauf wird failed (interrupted), wartende bleiben; Karten und Sperren fallen
--   * je Wurzel, die selbst sendet, eine Meldung mit dem wahren Stand (nichts, alles, ein Teil gespeichert) in der Sprache des Empfängers;
--     Test-Chat, Zeitplan und poll-Wurzel (dort spricht, wer abholt): keine
--   * mit run_id nur diese Kette; wiederholt keine zweite Meldung; mit claim_id nur, wenn genau diese Übernahme die Kette hält
--   * eine gemeldete Wurzel verliert ihr turn, sonst meldete agent.fn_recover_updates sie noch einmal; eine wartende behält es
--   * mehrere Läufe eines Tipps (turn.earlier): eine Meldung nach dem Stand aller, auch über agent.fn_recover_updates
--   * prune leert Inhalte erst nach der eingestellten Frist, nie bei offenen Läufen; Zeilen löscht es nur von fertigen Zeitplänen
-- BEGIN...ROLLBACK -> kein Residual-State.
BEGIN;

INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'run fixture', NULL, 'lazy', E'## fam', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
  jsonb_build_object('person_id', 'run_owner', 'first_name', 'Erika', 'last_name', 'Muster', 'role', 'owner', 'birth_date', '1980-01-01', 'telegram_user_id', 900501, 'language', 'de', 'as_of', '2026-06-11'),
  jsonb_build_object('person_id', 'run_partner', 'first_name', 'Pia', 'last_name', 'Muster', 'role', 'partner', 'birth_date', '1982-01-01', 'telegram_user_id', 900502, 'language', 'en', 'as_of', '2026-06-11')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata, content = excluded.content;
INSERT INTO core.ui_texts (key, lang, text, package) VALUES
  ('core.run.interrupted', 'de', 'de nichts', 'core'), ('core.run.interrupted', 'en', 'en nothing', 'core'),
  ('core.run.interrupted_saved', 'de', 'de alles', 'core'), ('core.run.interrupted_saved', 'en', 'en all', 'core'),
  ('core.run.interrupted_partly', 'de', 'de teil', 'core'), ('core.run.interrupted_partly', 'en', 'en part', 'core')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
INSERT INTO core.config (package, category, key, value, description) VALUES ('core', 'runtime', 'run_content_days', '14', 'x')
ON CONFLICT (category, key) DO UPDATE SET value = excluded.value;

CREATE FUNCTION pg_temp.run(p_chat text, p_parent uuid DEFAULT NULL) RETURNS uuid LANGUAGE sql AS $$
  SELECT (agent.fn_run_start(jsonb_strip_nulls(jsonb_build_object('kind', 'agent', 'name', 'demo_agent', 'chat_id', p_chat, 'task', 'Auftrag', 'parent_run_id', p_parent,
    'deliver', CASE WHEN p_parent IS NULL THEN 'telegram' END)))->>'run_id')::uuid $$;
-- Schreibvorgang mit Karte vor p_min Minuten; p_done = festgehalten.
CREATE FUNCTION pg_temp.write(p_run uuid, p_ref text, p_min int, p_done boolean) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM agent.fn_run_step(jsonb_build_object('run_id', p_run, 'kind', k, 'name', 'career:record_job_match', 'ref', p_ref)) FROM unnest(ARRAY['card', 'write_started']) k;
  IF p_done THEN PERFORM core.fn_run_write_finished(jsonb_build_object('run_id', p_run, 'ref', p_ref, 'ok', true, 'content', '{"ok":true}'::jsonb)); END IF;
  UPDATE agent.run_steps SET created_at = now() - make_interval(mins => p_min) WHERE run_id = p_run AND ref = p_ref;
END $$;

DO $$
DECLARE
  r jsonb; v_none uuid; v_root uuid; v_child uuid; v_part uuid; v_test uuid; v_cron uuid; v_wait uuid; v_only uuid; v_tok text; v_case text; v_n int; v_claim uuid := gen_random_uuid();
  v_card jsonb := jsonb_build_object('stage', 'owner', 'approver_uid', '900501', 'origin_chat_id', '900501', 'card_chat_id', '900501',
    'choices', '["a","d"]'::jsonb, 'ttl_minutes', 10, 'resume_url', 'http://127.0.0.1:1/hitl/wake?run=x');
BEGIN
  DELETE FROM agent.runs;
  -- ---------- nur eine Kette ----------
  v_only := pg_temp.run('900501');
  v_none := pg_temp.run('900501');
  UPDATE agent.runs SET turn = '{"v":1}' WHERE run_id IN (v_only, v_none);
  r := agent.fn_run_recover(jsonb_build_object('run_id', v_only));
  IF r IS DISTINCT FROM '{"ok":true,"failed":1,"messages":[{"chat_id":"900501","text":"de nichts"}]}'::jsonb OR (SELECT state FROM agent.runs WHERE run_id = v_none) <> 'running'
     OR (SELECT jsonb_agg(turn IS NULL ORDER BY run_id = v_none) FROM agent.runs WHERE run_id IN (v_only, v_none)) <> '[true, false]' THEN
    RAISE EXCEPTION 'FAIL recover [eine Kette: %]', r; END IF;
  IF agent.fn_run_recover(jsonb_build_object('run_id', v_only)) IS DISTINCT FROM '{"ok":true,"failed":0,"messages":[]}'::jsonb
     OR agent.fn_run_recover(jsonb_build_object('run_id', gen_random_uuid()))->>'failed' IS DISTINCT FROM '0' THEN RAISE EXCEPTION 'FAIL recover [wiederholt oder unbekannt]'; END IF;
  v_only := (agent.fn_run_start('{"kind":"agent","name":"demo_agent","chat_id":"900501","deliver":"poll"}')->>'run_id')::uuid;
  r := agent.fn_run_recover(jsonb_build_object('run_id', v_only));
  IF r IS DISTINCT FROM '{"ok":true,"failed":1,"messages":[]}'::jsonb THEN RAISE EXCEPTION 'FAIL recover [poll-Wurzel meldet selbst: %]', r; END IF;
  RAISE NOTICE 'PASS recover [nur die genannte Kette, wiederholt und bei poll ohne Meldung]';

  -- ---------- verlorene Übernahme: nur die eigene ----------
  v_root := pg_temp.run('900502');
  v_child := pg_temp.run('900502', v_root);
  v_tok := agent.fn_open_hitl_card(v_card || '{"execution_id":"rc"}')->>'token';
  PERFORM agent.fn_run_park(jsonb_build_object('token', v_tok, 'frames', jsonb_build_array(
    jsonb_build_object('run_id', v_root, 'snapshot', '{}'::jsonb, 'history', '[]'::jsonb, 'notes', '[]'::jsonb, 'pending', '{"kind":"agent","tool_use_id":"toolu_1"}'::jsonb),
    jsonb_build_object('run_id', v_child, 'snapshot', '{}'::jsonb, 'history', '[]'::jsonb, 'notes', '[]'::jsonb, 'pending', '{"kind":"write","tool_use_id":"toolu_2"}'::jsonb))));
  IF agent.fn_run_recover(jsonb_build_object('run_id', v_child, 'claim_id', v_claim))->>'failed' IS DISTINCT FROM '0' THEN RAISE EXCEPTION 'FAIL recover [wartende Kette beendet]'; END IF;
  IF (agent.fn_run_claim_resume(jsonb_build_object('run_id', v_child, 'abort', true, 'claim_id', v_claim))->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL claim [mit Kennung]'; END IF;
  IF agent.fn_run_recover(jsonb_build_object('run_id', v_child, 'claim_id', gen_random_uuid())) IS DISTINCT FROM '{"ok":true,"failed":0,"messages":[]}'::jsonb
     OR (SELECT count(*) FROM agent.runs WHERE run_id IN (v_root, v_child) AND state = 'running') <> 2 THEN RAISE EXCEPTION 'FAIL recover [fremde Übernahme beendet]'; END IF;
  r := agent.fn_run_recover(jsonb_build_object('run_id', v_child, 'claim_id', v_claim));
  IF r IS DISTINCT FROM '{"ok":true,"failed":2,"messages":[{"chat_id":"900502","text":"en nothing"}]}'::jsonb THEN RAISE EXCEPTION 'FAIL recover [eigene Übernahme: %]', r; END IF;
  RAISE NOTICE 'PASS recover [verlorene Übernahme: nur die eigene, die ganze Kette, eine Meldung]';

  -- ---------- alle: Zwei-Ebenen-Lauf gespeichert, Teil gespeichert, Test-Chat, Zeitplan, wartend ----------
  v_root := pg_temp.run('900502');
  v_child := pg_temp.run('900502', v_root);
  PERFORM pg_temp.write(v_child, 'toolu_1', 5, true);
  v_part := pg_temp.run('900501');
  PERFORM pg_temp.write(v_part, 'toolu_1', 5, true);
  PERFORM pg_temp.write(v_part, 'toolu_2', 4, false);
  v_test := pg_temp.run('test_recover');
  v_cron := (agent.fn_run_start('{"kind":"cron","name":"core.demo"}')->>'run_id')::uuid;
  v_wait := pg_temp.run('900501');
  UPDATE agent.runs SET turn = '{"v":1}' WHERE run_id = v_wait;
  v_tok := agent.fn_open_hitl_card(v_card || '{"execution_id":"rw"}')->>'token';
  PERFORM agent.fn_run_park(jsonb_build_object('token', v_tok, 'frames', jsonb_build_array(jsonb_build_object('run_id', v_wait, 'snapshot', '{}'::jsonb, 'history', '[]'::jsonb,
    'notes', '[]'::jsonb, 'pending', '{"kind":"write","tool_use_id":"toolu_1"}'::jsonb))));
  -- Die Karte des zweiten Schreibvorgangs (seq 4) ist beim Absturz noch offen.
  PERFORM agent.fn_open_hitl_card(v_card || jsonb_build_object('execution_id', 'kern-' || v_part || '-4'));
  PERFORM agent.fn_create_hitl_pending(jsonb_build_object('chat_id', '900501', 'execution_id', 'kern-' || v_part || '-4', 'ttl_minutes', 16));
  UPDATE agent.hitl_pending SET opened_at = now() - interval '1 minute' WHERE execution_id LIKE 'kern-%';
  UPDATE agent.runs SET started_at = now() - make_interval(mins => CASE run_id WHEN v_none THEN 9 WHEN v_root THEN 8 ELSE 7 END) WHERE parent_run_id IS NULL;

  r := agent.fn_run_recover('{}');
  IF (r->>'failed')::int IS DISTINCT FROM 6 OR r->'messages' IS DISTINCT FROM
     '[{"chat_id":"900501","text":"de nichts"},{"chat_id":"900502","text":"en all"},{"chat_id":"900501","text":"de teil"}]'::jsonb THEN RAISE EXCEPTION 'FAIL recover [alle: %]', r; END IF;
  SELECT count(*) INTO v_n FROM agent.runs WHERE run_id IN (v_none, v_root, v_child, v_part, v_test, v_cron) AND state = 'failed' AND error_code = 'interrupted' AND finished_at IS NOT NULL;
  IF v_n <> 6 OR (SELECT state FROM agent.runs WHERE run_id = v_wait) <> 'waiting'
     OR (SELECT array_agg(run_id) FROM agent.runs WHERE turn IS NOT NULL) IS DISTINCT FROM ARRAY[v_wait] THEN RAISE EXCEPTION 'FAIL recover [Zeilen: %]', v_n; END IF;
  IF (SELECT status FROM agent.hitl_cards WHERE execution_id = 'kern-' || v_part || '-4') IS DISTINCT FROM 'expired' OR agent.fn_get_hitl_pending_state(900501) IS NOT NULL
     OR (SELECT status FROM agent.hitl_cards WHERE token = v_tok) <> 'open' THEN RAISE EXCEPTION 'FAIL recover [Karten und Sperren]'; END IF;
  IF agent.fn_run_recover('{}') IS DISTINCT FROM '{"ok":true,"failed":0,"messages":[]}'::jsonb THEN RAISE EXCEPTION 'FAIL recover [zweite Meldung]'; END IF;
  RAISE NOTICE 'PASS recover [Stand je Wurzel, Sprache, Test-Chat und Zeitplan still, wartende bleiben]';

  -- ---------- ein Tipp, zwei Einträge: Der erste ist gespeichert, seine Wurzel noch nicht abgeschlossen ----------
  FOREACH v_case IN ARRAY ARRAY['rechnet', 'bestaetigt', 'fertig', 'beantwortet', 'wartet'] LOOP
    v_none := pg_temp.run('900501');
    PERFORM pg_temp.write(v_none, 'toolu_1', 5, true);
    PERFORM agent.fn_run_finish(jsonb_build_object('run_id', v_none, 'state', 'done', 'output', 'x'));
    v_only := pg_temp.run('900501');
    UPDATE agent.runs SET turn = CASE run_id WHEN v_none THEN '{"v":1}'::jsonb ELSE jsonb_build_object('v', 1, 'earlier', jsonb_build_array(v_none)) END WHERE run_id IN (v_none, v_only);
    IF v_case = 'bestaetigt' THEN PERFORM pg_temp.write(v_only, 'toolu_1', 4, false); END IF;
    IF v_case IN ('fertig', 'beantwortet') THEN PERFORM agent.fn_run_finish(jsonb_build_object('run_id', v_only, 'state', 'done', 'output', 'x')); END IF;
    IF v_case = 'beantwortet' THEN PERFORM agent.fn_finish_turn(jsonb_build_object('run_id', v_only, 'chat_id', '900501')); END IF;
    IF v_case = 'wartet' THEN UPDATE agent.runs SET state = 'waiting', snapshot = '{}', history = '[]', pending = '{"kind":"write","tool_use_id":"toolu_1"}', parked_at = now() WHERE run_id = v_only; END IF;
    r := (agent.fn_run_recover('{}')->'messages') || (agent.fn_recover_updates('{}')->'messages') || (agent.fn_run_recover('{}')->'messages') || (agent.fn_recover_updates('{}')->'messages');
    IF r IS DISTINCT FROM (CASE WHEN v_case IN ('wartet', 'beantwortet') THEN '[]' WHEN v_case = 'bestaetigt' THEN '[{"chat_id":"900501","text":"de teil"}]' ELSE '[{"chat_id":"900501","text":"de alles"}]' END)::jsonb
       OR (SELECT count(*) FROM agent.runs WHERE run_id IN (v_none, v_only) AND turn IS NOT NULL) <> (v_case = 'wartet')::int THEN RAISE EXCEPTION 'FAIL recover [zwei Einträge, zweiter %: %]', v_case, r; END IF;
    DELETE FROM agent.runs WHERE run_id IN (v_none, v_only);
  END LOOP;
  RAISE NOTICE 'PASS recover [ein Tipp, zwei Läufe: höchstens eine Meldung, sie zählt das Gespeicherte beider]';

  -- ---------- prune ----------
  UPDATE agent.runs SET output = 'Antwort', notes = '[]', turn = '{"v":1}' WHERE run_id = v_part;
  UPDATE agent.runs SET started_at = now() - interval '40 days', finished_at = now() - interval '14 days 1 minute' WHERE run_id = v_part;
  UPDATE agent.runs SET finished_at = now() - interval '13 days 23 hours' WHERE run_id = v_child;
  UPDATE agent.runs SET started_at = now() - interval '40 days', parked_at = now() - interval '40 days' WHERE run_id = v_wait;
  -- Schon geleert, damit nur der Lauf oben zählt.
  INSERT INTO agent.runs (kind, name, state, error_code, started_at, finished_at, content_cleared_at)
  SELECT 'cron', 'demo.' || x.name, x.state, CASE x.state WHEN 'failed' THEN 'tg_400' END, now() - interval '40 days', now() - x.age, now()
    FROM (VALUES ('alt_fertig', 'done', interval '14 days 1 minute'), ('alt_gescheitert', 'failed', interval '14 days 1 minute'), ('jung_fertig', 'done', interval '13 days 23 hours')) AS x (name, state, age);
  INSERT INTO agent.runs (kind, name, chat_id, state, started_at, finished_at, content_cleared_at)
  VALUES ('agent', 'demo.altes_gespraech', '900501', 'done', now() - interval '40 days', now() - interval '14 days 1 minute', now());
  SELECT count(*) INTO v_n FROM agent.run_steps;
  INSERT INTO agent.run_steps (run_id, seq, kind) SELECT run_id, 1, 'error' FROM agent.runs WHERE name = 'demo.alt_fertig';
  IF agent.fn_run_prune('{}') IS DISTINCT FROM '{"ok":true,"cleared":1}'::jsonb THEN RAISE EXCEPTION 'FAIL prune [Zahl]'; END IF;
  IF NOT EXISTS (SELECT 1 FROM agent.runs WHERE run_id = v_part AND task IS NULL AND output IS NULL AND notes IS NULL AND turn IS NULL AND content_cleared_at IS NOT NULL AND name = 'demo_agent')
     OR EXISTS (SELECT 1 FROM agent.run_steps WHERE run_id = v_part AND content IS NOT NULL) OR (SELECT count(*) FROM agent.run_steps) <> v_n THEN RAISE EXCEPTION 'FAIL prune [Inhalte oder Zeilen]'; END IF;
  IF (SELECT task FROM agent.runs WHERE run_id = v_wait) IS DISTINCT FROM 'Auftrag' OR (SELECT task FROM agent.runs WHERE run_id = v_child) IS DISTINCT FROM 'Auftrag'
     OR NOT EXISTS (SELECT 1 FROM agent.run_steps WHERE run_id = v_child AND content IS NOT NULL) THEN RAISE EXCEPTION 'FAIL prune [offener oder junger Lauf geleert]'; END IF;
  IF (SELECT array_agg(name ORDER BY name) FROM agent.runs WHERE name LIKE 'demo.%') IS DISTINCT FROM ARRAY['demo.alt_gescheitert', 'demo.altes_gespraech', 'demo.jung_fertig'] THEN RAISE EXCEPTION 'FAIL prune [Zeilen der Zeitpläne und Gespräche]'; END IF;
  IF agent.fn_run_prune('{}')->>'cleared' IS DISTINCT FROM '0' THEN RAISE EXCEPTION 'FAIL prune [zweimal gezählt]'; END IF;
  UPDATE core.config SET value = '13' WHERE package = 'core' AND category = 'runtime' AND key = 'run_content_days';
  IF agent.fn_run_prune('{}')->>'cleared' IS DISTINCT FROM '1' THEN RAISE EXCEPTION 'FAIL prune [Frist nicht aus der Einstellung]'; END IF;
  RAISE NOTICE 'PASS prune [Frist aus der Einstellung, nur alte fertige Zeitpläne verlieren ihre Zeile, offene Läufe unberührt]';
END $$;

ROLLBACK;
