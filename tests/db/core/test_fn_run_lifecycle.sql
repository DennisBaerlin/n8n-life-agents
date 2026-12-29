-- tests/db/core/test_fn_run_lifecycle.sql
-- Läufe des Dienstes provisioning/kern: agent.fn_run_start / fn_run_step / fn_run_finish und die Gesetze der Tabellen agent.runs, agent.run_steps.
-- Invarianten:
--   * Absender aus agent.fn_resolve_sender; Fremder und Test-Sentinel ohne Person, in der Sprache des Owners; Zeitplan ohne Absender
--   * eigene Kennung: derselbe Auftrag legt keine zweite Zeile an, ein anderer wird abgelehnt (zwei Starts zugleich: test_fn_run_collect.sql)
--   * die Nachricht aus dem Eingang hängt genau am ersten Lauf, in derselben Transaktion; turn nur an einer Wurzel, die selbst sendet
--   * Tiefe höchstens 1; Eltern-Lauf muss laufen und denselben Chat haben; ein offener Unter-Lauf zur Zeit
--   * Schritte zählen lückenlos; write_finished geht hier nie; auf einem beendeten Lauf kein Schritt
--   * Beenden leert den Zwischenstand; failed schließt offene Karten und löst die Sperre, done nicht; offener Unter-Lauf hält auf
-- BEGIN...ROLLBACK -> kein Residual-State.
BEGIN;

INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'run fixture', NULL, 'lazy', E'## fam', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
  jsonb_build_object('person_id', 'run_owner', 'first_name', 'Erika', 'last_name', 'Muster', 'role', 'owner', 'birth_date', '1980-01-01', 'telegram_user_id', 900501, 'language', 'de', 'as_of', '2026-06-11'),
  jsonb_build_object('person_id', 'run_partner', 'first_name', 'Pia', 'last_name', 'Muster', 'role', 'partner', 'birth_date', '1982-01-01', 'telegram_user_id', 900502, 'language', 'en', 'as_of', '2026-06-11')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata, content = excluded.content;

DO $$
DECLARE
  r jsonb; v_root uuid; v_child uuid; v_id uuid; v_token text; v_row agent.runs%ROWTYPE; v_other jsonb;
  v_own CONSTANT jsonb := '{"kind":"agent","name":"demo_agent","chat_id":"900501","task":"Eigene Kennung"}';
  v_card jsonb := jsonb_build_object('stage', 'owner', 'approver_uid', '900501', 'origin_chat_id', '900501', 'card_chat_id', '900501',
    'choices', '["a","e","d"]'::jsonb, 'ttl_minutes', 10, 'resume_url', 'http://127.0.0.1:1/hitl/wake?run=x');
BEGIN
  -- ---------- start: Absender, Vorgaben ----------
  r := agent.fn_run_start('{"kind":"agent","name":"demo_router","chat_id":"900502","task":"Hallo","deliver":"telegram"}');
  v_root := (r->>'run_id')::uuid;
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR (r->>'depth')::int IS DISTINCT FROM 0
     OR r->'sender' IS DISTINCT FROM '{"chat_id":"900502","person_id":"run_partner","role":"partner","is_owner":false,"lang":"en"}'::jsonb THEN
    RAISE EXCEPTION 'FAIL start [Absender: %]', r; END IF;
  SELECT * INTO v_row FROM agent.runs WHERE run_id = v_root;
  IF v_row.state <> 'running' OR v_row.task IS DISTINCT FROM 'Hallo' OR v_row.person_id IS DISTINCT FROM 'run_partner' OR v_row.deliver <> 'telegram' THEN
    RAISE EXCEPTION 'FAIL start [Zeile: %]', to_jsonb(v_row); END IF;
  r := agent.fn_run_start('{"kind":"agent","name":"demo_agent","chat_id":"900501"}');
  IF r->'sender' IS DISTINCT FROM '{"chat_id":"900501","person_id":"run_owner","role":"owner","is_owner":true,"lang":"de"}'::jsonb
     OR (SELECT deliver FROM agent.runs WHERE run_id = (r->>'run_id')::uuid) <> 'poll' THEN RAISE EXCEPTION 'FAIL start [Owner, Standard poll: %]', r; END IF;
  r := agent.fn_run_start('{"kind":"agent","name":"demo_agent","chat_id":"900599"}');
  IF r->'sender' IS DISTINCT FROM '{"chat_id":"900599","person_id":null,"role":null,"is_owner":false,"lang":"de"}'::jsonb THEN RAISE EXCEPTION 'FAIL start [Fremder: %]', r; END IF;
  r := agent.fn_run_start('{"kind":"agent","name":"demo_agent","chat_id":"test_e2e"}');
  IF r->'sender' IS DISTINCT FROM '{"chat_id":"test_e2e","person_id":null,"role":null,"is_owner":false,"lang":"de"}'::jsonb THEN RAISE EXCEPTION 'FAIL start [Sentinel: %]', r; END IF;
  r := agent.fn_run_start('{"kind":"cron","name":"career.refresh_market_signals"}');
  IF r->'sender' IS DISTINCT FROM 'null'::jsonb OR (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL start [Zeitplan: %]', r; END IF;
  RAISE NOTICE 'PASS start [Owner, Mitglied, Fremder, Sentinel, Zeitplan]';

  -- ---------- start: eigene Kennung ----------
  IF r->>'existing' IS DISTINCT FROM 'false' OR r->>'fresh' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'FAIL Kennung [ohne eigene: %]', r; END IF;
  v_id := gen_random_uuid();
  r := agent.fn_run_start(v_own || jsonb_build_object('run_id', v_id));
  IF r IS DISTINCT FROM jsonb_build_object('ok', true, 'existing', false, 'fresh', true, 'run_id', v_id, 'depth', 0, 'sender', agent.fn_run_sender('900501')) THEN RAISE EXCEPTION 'FAIL Kennung [neu: %]', r; END IF;
  r := agent.fn_run_start(v_own || jsonb_build_object('run_id', v_id, 'deliver', 'poll'));
  IF r IS DISTINCT FROM jsonb_build_object('ok', true, 'existing', true, 'fresh', true, 'run_id', v_id, 'depth', 0, 'sender', agent.fn_run_sender('900501')) THEN RAISE EXCEPTION 'FAIL Kennung [wiederholt: %]', r; END IF;
  FOR v_other IN SELECT * FROM jsonb_array_elements(jsonb_build_array('{"task":"anders"}'::jsonb, '{"chat_id":"900502"}'::jsonb, '{"name":"demo_router"}'::jsonb, '{"deliver":"telegram"}'::jsonb,
      jsonb_build_object('chat_id', '900502', 'parent_run_id', v_root))) LOOP
    r := agent.fn_run_start(v_own || jsonb_build_object('run_id', v_id) || v_other);
    IF r IS DISTINCT FROM '{"ok":false,"reason":"run_id_conflict"}'::jsonb THEN RAISE EXCEPTION 'FAIL Kennung [%: %]', v_other, r; END IF;
  END LOOP;
  PERFORM agent.fn_run_step(jsonb_build_object('run_id', v_id, 'kind', 'model'));
  IF agent.fn_run_start(v_own || jsonb_build_object('run_id', v_id))->>'fresh' IS DISTINCT FROM 'false' THEN RAISE EXCEPTION 'FAIL Kennung [frisch trotz Schritt]'; END IF;
  UPDATE agent.runs SET last_seq = 0, state = 'done', finished_at = now() WHERE run_id = v_id;
  r := agent.fn_run_start(v_own || jsonb_build_object('run_id', v_id));
  IF r->>'fresh' IS DISTINCT FROM 'false' OR r->>'existing' IS DISTINCT FROM 'true' OR (SELECT count(*) FROM agent.runs WHERE task = v_own->>'task') <> 1 THEN RAISE EXCEPTION 'FAIL Kennung [beendet: %]', r; END IF;
  RAISE NOTICE 'PASS Kennung [neu, wiederholt, frisch nur ohne Schritt und laufend, anderer Auftrag abgelehnt]';

  -- ---------- start: Nachricht aus dem Eingang ----------
  INSERT INTO agent.tg_updates (update_id, kind, burst, chat_id, from_id, payload, state, lead_id)
    SELECT i, 'message', 'text', '900501', '900501', '{}', 'working', 990101 FROM generate_series(990101, 990102) i;
  INSERT INTO agent.tg_updates (update_id, kind, burst, chat_id, from_id, payload) VALUES (990103, 'message', 'text', '900501', '900501', '{}');
  v_id := gen_random_uuid();
  v_other := v_own || jsonb_build_object('run_id', v_id, 'deliver', 'telegram', 'update_id', 990101, 'turn', '{"v":1}'::jsonb);
  FOR i IN 1..2 LOOP
    r := agent.fn_run_start(v_other);
    IF r->>'existing' IS DISTINCT FROM (i = 2)::text OR (SELECT run_id FROM agent.tg_updates WHERE update_id = 990101) IS DISTINCT FROM v_id
       OR (SELECT turn FROM agent.runs WHERE run_id = v_id) IS DISTINCT FROM '{"v":1}'::jsonb THEN RAISE EXCEPTION 'FAIL Eingang [Versuch %: %]', i, r; END IF;
  END LOOP;
  -- schon verknüpft, nicht in Arbeit, nicht die führende Zeile, unbekannt, am Unter-Lauf: gar kein Lauf
  FOR v_other IN SELECT v_own || '{"deliver":"telegram"}' || x FROM jsonb_array_elements(jsonb_build_array('{"update_id":990101}'::jsonb, '{"update_id":990103}'::jsonb, '{"update_id":990102}'::jsonb, '{"update_id":990199}'::jsonb,
      jsonb_build_object('update_id', 990101, 'deliver', 'poll', 'chat_id', '900502', 'parent_run_id', v_root))) x LOOP
    BEGIN PERFORM agent.fn_run_start(v_other);
      RAISE EXCEPTION 'FAIL Eingang [angenommen: %]', v_other; EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;
  END LOOP;
  FOR v_other IN SELECT v_own || x FROM jsonb_array_elements(jsonb_build_array('{"turn":{"v":1}}'::jsonb, '{"turn":"x","deliver":"telegram"}'::jsonb, jsonb_build_object('turn', '{"v":1}'::jsonb, 'chat_id', '900502', 'parent_run_id', v_root))) x LOOP
    BEGIN PERFORM agent.fn_run_start(v_other);
      RAISE EXCEPTION 'FAIL Eingang [turn angenommen: %]', v_other; EXCEPTION WHEN check_violation THEN NULL; END;
  END LOOP;
  r := agent.fn_run_start(v_own || '{"deliver":"telegram","turn":{"v":1},"task":"Folge-Lauf"}');
  IF (r->>'ok')::boolean IS NOT TRUE OR (SELECT count(*) FROM agent.tg_updates WHERE run_id IS NOT NULL) <> 1 THEN RAISE EXCEPTION 'FAIL Eingang [Folge-Lauf ohne Nachricht: %]', r; END IF;
  RAISE NOTICE 'PASS Eingang [genau ein Lauf je Nachricht, wiederholbar mit eigener Kennung, turn nur an der sendenden Wurzel]';

  -- ---------- start: Unter-Lauf und Tiefe ----------
  r := agent.fn_run_start(jsonb_build_object('kind', 'agent', 'name', 'demo_agent', 'chat_id', '900502', 'parent_run_id', v_root));
  v_child := (r->>'run_id')::uuid;
  IF (r->>'depth')::int IS DISTINCT FROM 1 THEN RAISE EXCEPTION 'FAIL Tiefe [%]', r; END IF;
  r := agent.fn_run_start(jsonb_build_object('kind', 'agent', 'name', 'demo_agent', 'chat_id', '900502', 'parent_run_id', v_child));
  IF r IS DISTINCT FROM '{"ok":false,"reason":"max_call_depth"}'::jsonb THEN RAISE EXCEPTION 'FAIL Tiefe [dritte Ebene: %]', r; END IF;
  BEGIN PERFORM agent.fn_run_start(jsonb_build_object('kind', 'agent', 'name', 'demo_agent', 'chat_id', '900502', 'parent_run_id', v_root));
    RAISE EXCEPTION 'FAIL Tiefe [zweiter offener Unter-Lauf]'; EXCEPTION WHEN unique_violation THEN NULL; END;
  BEGIN PERFORM agent.fn_run_start(jsonb_build_object('kind', 'agent', 'name', 'demo_agent', 'chat_id', '900501', 'parent_run_id', v_root));
    RAISE EXCEPTION 'FAIL Tiefe [Unter-Lauf in fremdem Chat]'; EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;
  BEGIN PERFORM agent.fn_run_start('{"kind":"agent","name":"demo_agent"}');
    RAISE EXCEPTION 'FAIL start [Agent ohne Chat]'; EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN PERFORM agent.fn_run_start(jsonb_build_object('kind', 'agent', 'name', 'demo_agent', 'chat_id', '900502', 'parent_run_id', v_root, 'deliver', 'telegram'));
    RAISE EXCEPTION 'FAIL start [Unter-Lauf sendet selbst]'; EXCEPTION WHEN check_violation OR unique_violation THEN NULL; END;
  RAISE NOTICE 'PASS Tiefe [Unter-Lauf 1, dritte Ebene abgelehnt, ein offener Unter-Lauf, gleicher Chat]';

  -- ---------- step ----------
  r := agent.fn_run_step(jsonb_build_object('run_id', v_child, 'kind', 'model', 'ms', 12, 'input_tokens', 100, 'cache_write_tokens', 20, 'cache_read_tokens', 300, 'output_tokens', 7));
  IF r IS DISTINCT FROM '{"ok":true,"seq":1}'::jsonb THEN RAISE EXCEPTION 'FAIL step [erster: %]', r; END IF;
  r := agent.fn_run_step(jsonb_build_object('run_id', v_child, 'kind', 'tool', 'name', 'career:read_job_matches', 'ref', 'toolu_1', 'ok', false, 'code', 'db_42501', 'content', '{"a":1}'::jsonb));
  IF (r->>'seq')::int IS DISTINCT FROM 2 THEN RAISE EXCEPTION 'FAIL step [zweiter: %]', r; END IF;
  IF NOT EXISTS (SELECT 1 FROM agent.run_steps WHERE run_id = v_child AND seq = 1 AND ms = 12 AND input_tokens = 100 AND cache_write_tokens = 20 AND cache_read_tokens = 300 AND output_tokens = 7 AND content IS NULL)
     OR NOT EXISTS (SELECT 1 FROM agent.run_steps WHERE run_id = v_child AND seq = 2 AND name = 'career:read_job_matches' AND ref = 'toolu_1' AND NOT ok AND code = 'db_42501' AND content = '{"a":1}') THEN
    RAISE EXCEPTION 'FAIL step [Felder]'; END IF;
  BEGIN PERFORM agent.fn_run_step(jsonb_build_object('run_id', v_child, 'kind', 'write_finished', 'name', 'x', 'ref', 'toolu_1', 'ok', true));
    RAISE EXCEPTION 'FAIL step [write_finished angelegt]'; EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;
  BEGIN PERFORM agent.fn_run_step(jsonb_build_object('run_id', v_child, 'kind', 'tool', 'name', 'x', 'input_tokens', 1));
    RAISE EXCEPTION 'FAIL step [Token an einem Werkzeug]'; EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN PERFORM agent.fn_run_step(jsonb_build_object('run_id', v_child, 'kind', 'write_started', 'name', 'x'));
    RAISE EXCEPTION 'FAIL step [Schreibvorgang ohne ref]'; EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN PERFORM agent.fn_run_step(jsonb_build_object('run_id', gen_random_uuid(), 'kind', 'model'));
    RAISE EXCEPTION 'FAIL step [unbekannter Lauf]'; EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;
  r := agent.fn_run_step(jsonb_build_object('run_id', v_child, 'kind', 'card', 'name', 'career:record_job_match', 'ref', 'toolu_2'));
  IF (r->>'seq')::int IS DISTINCT FROM 3 THEN RAISE EXCEPTION 'FAIL step [abgewiesene Schritte verbrauchen eine Zahl: %]', r; END IF;
  BEGIN PERFORM agent.fn_run_step(jsonb_build_object('run_id', v_child, 'kind', 'card', 'name', 'career:record_job_match', 'ref', 'toolu_2'));
    RAISE EXCEPTION 'FAIL step [zweite Karte zum selben Aufruf]'; EXCEPTION WHEN unique_violation THEN NULL; END;
  RAISE NOTICE 'PASS step [Zahlen, Felder, verbotene Formen]';

  -- ---------- finish: offener Unter-Lauf, Fehler räumt Karte und Sperre ----------
  BEGIN PERFORM agent.fn_run_finish(jsonb_build_object('run_id', v_root, 'state', 'done'));
    RAISE EXCEPTION 'FAIL finish [offener Unter-Lauf]'; EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;
  v_token := agent.fn_open_hitl_card(v_card || jsonb_build_object('execution_id', 'kern-' || v_child || '-3'))->>'token';
  PERFORM agent.fn_create_hitl_pending(jsonb_build_object('chat_id', '900502', 'execution_id', 'kern-' || v_child || '-3', 'ttl_minutes', 16));
  UPDATE agent.hitl_pending SET opened_at = now() - interval '1 minute' WHERE chat_id = 900502;
  PERFORM agent.fn_tap_hitl_card(jsonb_build_object('data', 'hitl:' || v_token || ':a', 'chat_id', '900501', 'chat_type', 'private'));
  r := agent.fn_run_finish(jsonb_build_object('run_id', v_child, 'state', 'failed', 'error_code', 'db_unreachable'));
  IF r IS DISTINCT FROM '{"ok":true}'::jsonb THEN RAISE EXCEPTION 'FAIL finish [%]', r; END IF;
  SELECT * INTO v_row FROM agent.runs WHERE run_id = v_child;
  IF v_row.state <> 'failed' OR v_row.error_code IS DISTINCT FROM 'db_unreachable' OR v_row.finished_at IS NULL THEN RAISE EXCEPTION 'FAIL finish [Zeile: %]', to_jsonb(v_row); END IF;
  IF (SELECT status FROM agent.hitl_cards WHERE token = v_token) IS DISTINCT FROM 'closed' OR agent.fn_get_hitl_pending_state(900502) IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL finish [Karte oder Sperre bleibt nach einem Fehler]'; END IF;
  IF agent.fn_close_hitl_card(jsonb_build_object('token', v_token))->>'outcome' IS DISTINCT FROM 'expired' THEN RAISE EXCEPTION 'FAIL finish [Karte gibt nach dem Fehler noch frei]'; END IF;
  r := agent.fn_run_finish(jsonb_build_object('run_id', v_child, 'state', 'done', 'output', 'zu spät'));
  IF r IS DISTINCT FROM '{"ok":false,"reason":"not_running"}'::jsonb OR (SELECT output FROM agent.runs WHERE run_id = v_child) IS NOT NULL THEN RAISE EXCEPTION 'FAIL finish [zweites Ende: %]', r; END IF;
  BEGIN PERFORM agent.fn_run_step(jsonb_build_object('run_id', v_child, 'kind', 'model'));
    RAISE EXCEPTION 'FAIL step [nach dem Ende]'; EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;
  BEGIN PERFORM agent.fn_run_start(jsonb_build_object('kind', 'agent', 'name', 'demo_agent', 'chat_id', '900502', 'parent_run_id', v_child));
    RAISE EXCEPTION 'FAIL start [Unter-Lauf eines beendeten Laufs]'; EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;

  -- ---------- finish: done lässt die Karte eines früheren Aufrufs in Ruhe, prüft die Formen ----------
  r := agent.fn_run_step(jsonb_build_object('run_id', v_root, 'kind', 'card', 'name', 'career:record_job_match', 'ref', 'toolu_9'));
  v_token := agent.fn_open_hitl_card(v_card || jsonb_build_object('execution_id', 'kern-' || v_root || '-' || (r->>'seq')))->>'token';
  UPDATE agent.runs SET snapshot = '{}', history = '[]', notes = '[{"id":"toolu_0"}]' WHERE run_id = v_root;
  BEGIN PERFORM agent.fn_run_finish(jsonb_build_object('run_id', v_root, 'state', 'failed'));
    RAISE EXCEPTION 'FAIL finish [Fehler ohne Code]'; EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN PERFORM agent.fn_run_finish(jsonb_build_object('run_id', v_root, 'state', 'waiting'));
    RAISE EXCEPTION 'FAIL finish [kein Endzustand]'; EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;
  PERFORM agent.fn_run_finish(jsonb_build_object('run_id', v_root, 'state', 'done', 'output', 'Fertig.'));
  SELECT * INTO v_row FROM agent.runs WHERE run_id = v_root;
  IF v_row.state <> 'done' OR v_row.output IS DISTINCT FROM 'Fertig.' OR v_row.snapshot IS NOT NULL OR v_row.history IS NOT NULL OR v_row.notes IS NOT NULL THEN RAISE EXCEPTION 'FAIL finish [done: %]', to_jsonb(v_row); END IF;
  IF (SELECT status FROM agent.hitl_cards WHERE token = v_token) IS DISTINCT FROM 'open' THEN RAISE EXCEPTION 'FAIL finish [done schließt Karten]'; END IF;
  RAISE NOTICE 'PASS finish [offener Unter-Lauf, Fehler räumt Karte und Sperre, zweites Ende ohne Wirkung, Zwischenstand geleert]';

  -- ---------- Gesetze der Tabelle, an fn vorbei ----------
  BEGIN INSERT INTO agent.runs (kind, name, chat_id, depth) VALUES ('agent', 'x_y', '1', 1); RAISE EXCEPTION 'FAIL Gesetz [Tiefe 1 ohne Eltern-Lauf]'; EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN INSERT INTO agent.runs (kind, name, state, pending, snapshot, history, parked_at) VALUES ('cron', 'a.b', 'waiting', '{"kind":"write","tool_use_id":"t"}', '{}', '[]', now());
    RAISE EXCEPTION 'FAIL Gesetz [wartender Zeitplan]'; EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN INSERT INTO agent.runs (kind, name, chat_id, state, snapshot, history, parked_at) VALUES ('agent', 'x_y', '1', 'waiting', '{}', '[]', now());
    RAISE EXCEPTION 'FAIL Gesetz [wartend ohne pending]'; EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN INSERT INTO agent.runs (kind, name, chat_id, state, pending, parked_at) VALUES ('agent', 'x_y', '1', 'waiting', '{"kind":"write","tool_use_id":"t"}', now());
    RAISE EXCEPTION 'FAIL Gesetz [wartend ohne Verlauf]'; EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN INSERT INTO agent.runs (kind, name, chat_id) VALUES ('agent', 'x_y', '-100123'); RAISE EXCEPTION 'FAIL Gesetz [Gruppenchat]'; EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN INSERT INTO agent.runs (kind, name, chat_id, state) VALUES ('agent', 'x_y', '1', 'done'); RAISE EXCEPTION 'FAIL Gesetz [beendet ohne Zeitpunkt]'; EXCEPTION WHEN check_violation THEN NULL; END;
  RAISE NOTICE 'PASS Gesetz [Tiefe, Warten, Chat, Ende]';
END $$;

ROLLBACK;
