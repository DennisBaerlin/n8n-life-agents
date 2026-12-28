-- tests/db/core/test_fn_tg_updates.sql
-- Eingang des Dienstes provisioning/kern: Tabelle agent.tg_updates und agent.fn_record_update / fn_claim_update / fn_save_update_result /
-- fn_requeue_update / fn_finish_update / fn_recover_updates / fn_prune_updates / fn_finish_turn.
-- Invarianten:
--   * jede Kennung genau einmal; je Chat ein Bündel in Arbeit, der Reihe nach; von zwei Beanspruchern bekommt es einer
--   * gebündelt wird nur, was dicht beieinander ankam und geschrieben wurde; Befehl und Sprache nie, auch nicht über sie hinweg
--   * nach einem Absturz kommt ohne Lauf dasselbe Bündel samt Ergebnis wieder, mit Lauf nie; je verlorener Antwort eine Meldung
--   * Inhalt nur bis zum Abschluss; enge Rollen lesen nichts
-- Teil 1 braucht festgeschriebene Zeilen in zwei Sitzungen (dblink auf diese Datenbank) und löscht sie wieder. Teil 2: BEGIN...ROLLBACK.
BEGIN;
CREATE EXTENSION dblink SCHEMA public;
SET LOCAL search_path = pg_catalog, agent, core, public;
CREATE FUNCTION pg_temp.ask(p_conn text, p_sql text) RETURNS jsonb LANGUAGE sql AS $$ SELECT r FROM dblink(p_conn, p_sql) AS t(r jsonb) $$;

DO $$
DECLARE
  v_conn text := format('dbname=%L user=%L options=%L', current_database(), current_user, '-c lock_timeout=10s');
  v_pid int; v_sql text; r jsonb; v_waits boolean;
BEGIN
  PERFORM dblink_connect('a', v_conn), dblink_connect('b', v_conn);
  SELECT pid INTO v_pid FROM dblink('b', 'SELECT pg_backend_pid()') AS t(pid int);
  PERFORM pg_temp.ask('a', format('SELECT agent.fn_record_update(%L)', jsonb_build_object('update', u))) FROM (VALUES
    ('{"update_id":990001,"message":{"message_id":1,"chat":{"id":900399},"from":{"id":900399},"text":"/help"}}'::jsonb),
    ('{"update_id":990002,"callback_query":{"id":"q","data":"x:1","from":{"id":900399},"message":{"message_id":1,"chat":{"id":900399}}}}')) v(u);
  FOREACH v_sql IN ARRAY ARRAY['SELECT agent.fn_claim_update(''{"chat_id":"900399"}'')', 'SELECT agent.fn_claim_update(''{"update_id":990002}'')'] LOOP
    PERFORM dblink_exec('a', 'BEGIN');
    r := pg_temp.ask('a', v_sql);
    IF r->>'action' IS DISTINCT FROM 'process' THEN RAISE EXCEPTION 'FAIL zwei Sitzungen [erster: %]', r; END IF;
    PERFORM dblink_send_query('b', v_sql);
    v_waits := false;
    FOR i IN 1..500 LOOP
      v_waits := EXISTS (SELECT 1 FROM pg_locks WHERE pid = v_pid AND NOT granted);
      EXIT WHEN v_waits;
      PERFORM pg_sleep(0.01);
    END LOOP;
    IF NOT v_waits THEN RAISE EXCEPTION 'FAIL zwei Sitzungen [b wartet nicht: %]', v_sql; END IF;
    PERFORM dblink_exec('a', 'COMMIT');
    SELECT t.r INTO r FROM dblink_get_result('b') AS t(r jsonb);
    PERFORM * FROM dblink_get_result('b') AS t(r jsonb);   -- das leere Ende, sonst nimmt b nichts Neues an
    IF r->>'action' IS DISTINCT FROM 'none' THEN RAISE EXCEPTION 'FAIL zwei Sitzungen [zweiter: %]', r; END IF;
  END LOOP;
  PERFORM dblink_disconnect('a'), dblink_disconnect('b');
  PERFORM dblink_exec(v_conn, 'DELETE FROM agent.tg_updates WHERE chat_id = ''900399''');
  RAISE NOTICE 'PASS zwei Sitzungen [Nachricht und Tipp: der zweite wartet und bekommt nichts]';
EXCEPTION WHEN OTHERS THEN
  PERFORM dblink_disconnect(c) FROM unnest(dblink_get_connections()) c;
  PERFORM dblink_exec(v_conn, 'DELETE FROM agent.tg_updates WHERE chat_id = ''900399''');
  RAISE;
END $$;
ROLLBACK;

BEGIN;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'run fixture', NULL, 'lazy', E'## fam', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
  jsonb_build_object('person_id', 'run_owner', 'first_name', 'Erika', 'last_name', 'Muster', 'role', 'owner', 'birth_date', '1980-01-01', 'telegram_user_id', 900501, 'language', 'de', 'as_of', '2026-06-11'),
  jsonb_build_object('person_id', 'run_partner', 'first_name', 'Pia', 'last_name', 'Muster', 'role', 'partner', 'birth_date', '1982-01-01', 'telegram_user_id', 900502, 'language', 'en', 'as_of', '2026-06-11')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata, content = excluded.content;
INSERT INTO core.ui_texts (key, lang, text, package) VALUES
  ('core.run.interrupted', 'de', 'de nichts', 'core'), ('core.run.interrupted', 'en', 'en nothing', 'core'),
  ('core.run.interrupted_saved', 'de', 'de alles', 'core'), ('core.run.interrupted_saved', 'en', 'en all', 'core'),
  ('core.dispatch.no_answer', 'de', 'de keine Antwort', 'core')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
CREATE FUNCTION pg_temp.setting(p_key text, p_value text) RETURNS void LANGUAGE sql AS $$
  INSERT INTO core.config (package, category, key, value, description) VALUES ('core', 'runtime', p_key, p_value, 'x')
  ON CONFLICT (category, key) DO UPDATE SET value = excluded.value $$;
CREATE FUNCTION pg_temp.defaults() RETURNS void LANGUAGE sql AS $$
  SELECT pg_temp.setting(k, v) FROM (VALUES ('burst_gap_ms', '1500'), ('burst_quiet_ms', '1000'), ('burst_max_ms', '5000'), ('burst_sent_gap_s', '3'),
    ('update_attempts', '3'), ('update_keep_days', '2')) x(k, v) $$;

-- p_body: Felder der Nachricht oder {"data": …} für einen Tipp. p_age: vor so vielen Sekunden angekommen.
CREATE FUNCTION pg_temp.upd(p_uid bigint, p_chat bigint, p_msg bigint, p_body jsonb) RETURNS jsonb LANGUAGE sql AS $$
  SELECT CASE WHEN p_body ? 'data'
    THEN jsonb_build_object('update_id', p_uid, 'callback_query', jsonb_build_object('id', 'q', 'from', jsonb_build_object('id', p_chat),
         'message', jsonb_build_object('message_id', p_msg, 'date', 1761200000, 'chat', jsonb_build_object('id', p_chat), 'from', '{"id":1,"is_bot":true}'::jsonb)) || p_body)
    ELSE jsonb_build_object('update_id', p_uid, 'message', jsonb_build_object('message_id', p_msg, 'date', 1761200000, 'chat', jsonb_build_object('id', p_chat, 'type', 'private'),
         'from', jsonb_build_object('id', p_chat)) || p_body) END $$;
CREATE FUNCTION pg_temp.rec(p_u jsonb, p_age numeric DEFAULT 60) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r jsonb := agent.fn_record_update(jsonb_build_object('update', p_u));
BEGIN
  UPDATE agent.tg_updates SET received_at = clock_timestamp() - make_interval(secs => p_age) WHERE update_id = (p_u->>'update_id')::bigint AND (r->>'stored')::boolean;
  RETURN r;
END $$;
CREATE FUNCTION pg_temp.claim(p_chat bigint) RETURNS jsonb LANGUAGE sql AS $$ SELECT agent.fn_claim_update(jsonb_build_object('chat_id', p_chat::text)) $$;
CREATE FUNCTION pg_temp.finish(p_uid bigint, p_code text DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $$
  SELECT agent.fn_finish_update(jsonb_build_object('update_id', p_uid, 'code', p_code)) $$;
CREATE FUNCTION pg_temp.run(p_uid bigint, p_chat text, p_turn jsonb DEFAULT '{"v":1}') RETURNS uuid LANGUAGE sql AS $$
  SELECT (agent.fn_run_start(jsonb_build_object('kind', 'agent', 'name', 'demo_agent', 'chat_id', p_chat, 'task', 'Auftrag', 'deliver', 'telegram',
    'update_id', p_uid, 'turn', p_turn))->>'run_id')::uuid $$;
-- Erwartet, dass die Anweisung scheitert.
CREATE FUNCTION pg_temp.fails(p_name text, p_sql text, p_state text DEFAULT 'P0001') RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN EXECUTE p_sql; EXCEPTION WHEN OTHERS THEN
    IF SQLSTATE = p_state THEN RETURN; END IF;
    RAISE EXCEPTION 'FAIL % [% statt %: %]', p_name, SQLSTATE, p_state, SQLERRM; END;
  RAISE EXCEPTION 'FAIL % [kein Fehler]', p_name;
END $$;

DO $$
DECLARE
  r jsonb; u jsonb; c jsonb; m jsonb; v_i int := 0; v_j int; v_chat bigint; v_base bigint; v_got jsonb; v_id uuid; v_ids jsonb := '{}'; v_tok text;
  v_card jsonb := jsonb_build_object('stage', 'owner', 'approver_uid', '900501', 'origin_chat_id', '900501', 'card_chat_id', '900501',
    'choices', '["a","d"]'::jsonb, 'ttl_minutes', 10, 'resume_url', 'http://127.0.0.1:1/hitl/wake?run=x');
BEGIN
  DELETE FROM agent.tg_updates;
  DELETE FROM agent.runs;
  PERFORM pg_temp.defaults();

  -- ---------- ablegen ----------
  u := pg_temp.upd(11, 900301, 5, '{"text":"Hallo"}');
  r := pg_temp.rec(u, 0);
  IF r IS DISTINCT FROM '{"ok":true,"stored":true,"kind":"message","chat_id":"900301"}'::jsonb THEN RAISE EXCEPTION 'FAIL ablegen [%]', r; END IF;
  IF NOT EXISTS (SELECT 1 FROM agent.tg_updates WHERE update_id = 11 AND burst = 'text' AND state = 'new' AND chat_id = '900301' AND from_id = '900301' AND message_id = 5
     AND sent_at = to_timestamp(1761200000) AND payload = u AND attempts = 0) THEN RAISE EXCEPTION 'FAIL ablegen [Zeile]'; END IF;
  r := pg_temp.rec(pg_temp.upd(11, 900302, 6, '{"text":"anders"}'));
  IF r->>'stored' IS DISTINCT FROM 'false' OR (SELECT payload FROM agent.tg_updates WHERE update_id = 11) IS DISTINCT FROM u THEN RAISE EXCEPTION 'FAIL ablegen [doppelte Kennung: %]', r; END IF;
  r := pg_temp.rec(pg_temp.upd(12, 900301, 5, '{"data":"nav:x"}'));
  IF r IS DISTINCT FROM '{"ok":true,"stored":true,"kind":"callback","chat_id":"900301"}'::jsonb OR (SELECT (burst, from_id) FROM agent.tg_updates WHERE update_id = 12) IS DISTINCT FROM ('solo'::text, '900301'::text) THEN
    RAISE EXCEPTION 'FAIL ablegen [Tipp: %]', r; END IF;
  FOR c IN SELECT * FROM jsonb_array_elements(jsonb_build_array('{"update_id":13}'::jsonb, u - 'update_id', u #- '{message,chat}', u #- '{message,from}', u #- '{message,message_id}', 'null'::jsonb)) LOOP
    PERFORM pg_temp.fails('ablegen ' || c::text, format('SELECT agent.fn_record_update(%L)', jsonb_build_object('update', c)));
  END LOOP;
  PERFORM pg_temp.fails('Gruppenchat', format('SELECT agent.fn_record_update(%L)', jsonb_build_object('update', pg_temp.upd(13, -900301, 5, '{"text":"x"}'))), '23514');
  RAISE NOTICE 'PASS ablegen [Felder, doppelte Kennung, Tipp, fehlende Felder]';

  -- ---------- bündeln: rows = [Felder, vor s angekommen, Sendezeit + s, Absender?, message_id?]; want = Bündel der Reihe nach, eine Zahl = noch warten (ms) ----------
  FOR c IN SELECT * FROM jsonb_array_elements('[
    {"name":"Datei mit Kommentar", "rows":[[{"document":{"file_id":"F1"}},1.8,0],[{"text":"Kommentar"},1.7,0]], "want":[[1,2]], "msg":{"document":{"file_id":"F1"},"caption":"Kommentar"}},
    {"name":"Kommentar zuerst: die Datei führt den Inhalt", "rows":[[{"text":"Erst"},1.8,0],[{"photo":[{"file_id":"klein"},{"file_id":"P2"}],"caption":"Bild"},1.7,0]], "want":[[1,2]], "msg":{"caption":"Erst\n\nBild"}, "inner":2},
    {"name":"Album in der Reihenfolge der Nachrichten", "rows":[[{"photo":[{"file_id":"P1"}]},1.9,0,null,12],[{"photo":[{"file_id":"P2"}]},1.8,0,null,10],[{"photo":[{"file_id":"P3"}]},1.7,0,null,11]], "want":[[2,3,1]],
      "msg":{"photo":[{"file_id":"P2"}],"extra_files":[{"file_id":"P3","type":"photo"},{"file_id":"P1","type":"photo"}]}, "inner":2},
    {"name":"einzeln unverändert", "rows":[[{"text":"fett","entities":[{"type":"bold","offset":0,"length":4}]},1.7,0]], "want":[[1]], "msg":{"text":"fett","entities":[{"type":"bold","offset":0,"length":4}]}},
    {"name":"frisch: warten", "rows":[[{"text":"a"},0.5,0]], "want":[1000]},
    {"name":"jüngste frisch: warten", "rows":[[{"text":"a"},1.6,0],[{"text":"b"},0.4,0]], "want":[600]},
    {"name":"Obergrenze", "rows":[[{"text":"a"},5.5,0],[{"text":"b"},4.3,0],[{"text":"c"},3.1,0],[{"text":"d"},1.9,0],[{"text":"e"},0.8,0],[{"text":"f"},0.2,0]], "want":[[1,2,3,4,5],1300]},
    {"name":"Lücke in der Mitte beendet das Bündel", "rows":[[{"text":"a"},9,0],[{"text":"b"},8,0],[{"text":"c"},6,0],[{"text":"d"},5.8,0]], "want":[[1,2],[3,4]]},
    {"name":"nach einem langen Lauf: 8 s auseinander", "rows":[[{"text":"a"},20,0],[{"text":"b"},12,0]], "want":[[1],[2]]},
    {"name":"nach einem Stillstand: Sendezeit Stunden auseinander", "rows":[[{"text":"a"},9,0],[{"text":"b"},9,7200],[{"document":{"file_id":"F"}},9,7202]], "want":[[1],[2,3]]},
    {"name":"Sendezeit genau an der Grenze", "rows":[[{"text":"a"},9,0],[{"text":"b"},9,3],[{"text":"c"},9,7]], "want":[[1,2],[3]]},
    {"name":"Befehl und Sprache einzeln, nichts über sie hinweg", "rows":[[{"text":"a"},9,0],[{"text":"\n /help"},9,0],[{"text":"b"},9,0],[{"voice":{"file_id":"V"}},9,0],[{"text":"c"},9,0]], "want":[[1],[2],[3],[4],[5]]},
    {"name":"Befehl wartet nicht", "rows":[[{"text":"/help"},0,0]], "want":[[1]]},
    {"name":"anderer Absender", "rows":[[{"text":"a"},9,0],[{"text":"b"},9,0,77]], "want":[[1],[2]]},
    {"name":"Einstellung Abstand", "set":{"burst_gap_ms":"3000"}, "rows":[[{"text":"a"},9,0],[{"text":"b"},6.5,0]], "want":[[1,2]]},
    {"name":"Einstellung Ruhe", "set":{"burst_quiet_ms":"3000"}, "rows":[[{"text":"a"},2,0]], "want":[1000]},
    {"name":"Einstellung Dauer", "set":{"burst_max_ms":"500"}, "rows":[[{"text":"a"},9,0],[{"text":"b"},8,0]], "want":[[1],[2]]},
    {"name":"Einstellung Sendezeit", "set":{"burst_sent_gap_s":"60"}, "rows":[[{"text":"a"},9,0],[{"text":"b"},9,50]], "want":[[1,2]]}
  ]') LOOP
    v_i := v_i + 1; v_chat := 900400 + v_i; v_base := v_i * 100; v_j := 0;
    PERFORM pg_temp.defaults(), (SELECT count(pg_temp.setting(key, value)) FROM jsonb_each_text(COALESCE(c->'set', '{}')));
    FOR m IN SELECT * FROM jsonb_array_elements(c->'rows') LOOP
      v_j := v_j + 1;
      u := pg_temp.upd(v_base + v_j, v_chat, COALESCE((m->>4)::int, v_j), (m->0) || jsonb_build_object('date', 1761200000 + (m->>2)::int));
      PERFORM pg_temp.rec(CASE WHEN m->>3 IS NULL THEN u ELSE jsonb_set(u, '{message,from,id}', m->3) END, (m->>1)::numeric);
    END LOOP;
    v_got := '[]';
    FOR v_j IN 0..jsonb_array_length(c->'want') LOOP
      r := pg_temp.claim(v_chat);
      EXIT WHEN r->>'action' = 'none';
      IF r->>'action' = 'wait' THEN
        -- bis zu 0,3 s Laufzeit seit dem Ablegen
        v_got := v_got || CASE WHEN (r->>'wait_ms')::int BETWEEN (c->'want'->>v_j)::int - 300 AND (c->'want'->>v_j)::int THEN c->'want'->v_j ELSE r END;
        EXIT;
      END IF;
      v_got := v_got || jsonb_build_array((SELECT jsonb_agg(x::bigint - v_base) FROM jsonb_array_elements_text(r->'merged_update_ids') x));
      IF (r->>'update_id')::bigint IS DISTINCT FROM (SELECT min(x::bigint) FROM jsonb_array_elements_text(r->'merged_update_ids') x) OR r->>'attempts' <> '1' OR r ? 'result' THEN
        RAISE EXCEPTION 'FAIL bündeln % [führende Zeile: %]', c->>'name', r; END IF;
      IF v_j = 0 AND c ? 'msg' AND (NOT r->'update'->'message' @> (c->'msg') OR (r->'update'->>'update_id')::bigint <> v_base + COALESCE((c->>'inner')::int, 1)
         OR (jsonb_array_length(r->'merged_update_ids') > 1 AND r->'update'->'message' ? 'text')) THEN RAISE EXCEPTION 'FAIL bündeln % [Inhalt: %]', c->>'name', r->'update'; END IF;
      IF pg_temp.claim(v_chat) IS DISTINCT FROM '{"ok":true,"action":"none","reason":"busy"}'::jsonb THEN RAISE EXCEPTION 'FAIL bündeln % [zweites Bündel in Arbeit]', c->>'name'; END IF;
      PERFORM pg_temp.finish((r->>'update_id')::bigint);
    END LOOP;
    IF v_got IS DISTINCT FROM c->'want' THEN RAISE EXCEPTION 'FAIL bündeln % [% statt %]', c->>'name', v_got, c->'want'; END IF;
  END LOOP;
  PERFORM pg_temp.defaults();
  RAISE NOTICE 'PASS bündeln [% Fälle]', v_i;

  -- ---------- Tipp, Ergebnis, Abschluss ----------
  r := pg_temp.claim(900301);
  IF r->>'action' IS DISTINCT FROM 'wait' THEN RAISE EXCEPTION 'FAIL Tipp [Nachricht des Chats: %]', r; END IF;
  r := agent.fn_claim_update('{"update_id":12}');
  IF r->>'action' IS DISTINCT FROM 'process' OR r->'update'->'callback_query'->>'data' IS DISTINCT FROM 'nav:x' OR r->>'update_id' <> '12' THEN RAISE EXCEPTION 'FAIL Tipp [%]', r; END IF;
  UPDATE agent.tg_updates SET received_at = clock_timestamp() - interval '9 seconds' WHERE update_id = 11;
  IF pg_temp.claim(900301)->>'action' IS DISTINCT FROM 'process' THEN RAISE EXCEPTION 'FAIL Tipp [hält die Nachricht auf]'; END IF;
  PERFORM agent.fn_save_update_result('{"update_id":12,"result":{"agent":null}}');
  PERFORM pg_temp.fails('Ergebnis zweimal', 'SELECT agent.fn_save_update_result(''{"update_id":12,"result":{"agent":"x"}}'')');
  PERFORM pg_temp.fails('Ergebnis ist kein Objekt', 'SELECT agent.fn_save_update_result(''{"update_id":11,"result":"x"}'')', '23514');
  PERFORM pg_temp.fails('Ergebnis fehlt', 'SELECT agent.fn_save_update_result(''{"update_id":11}'')');
  IF pg_temp.finish(12, 'stale_tap') IS DISTINCT FROM '{"ok":true}'::jsonb OR pg_temp.finish(12) IS DISTINCT FROM '{"ok":true}'::jsonb THEN RAISE EXCEPTION 'FAIL Abschluss [Rückgabe]'; END IF;
  IF (SELECT (state, code, payload IS NULL, result IS NULL, finished_at IS NOT NULL) FROM agent.tg_updates WHERE update_id = 12) IS DISTINCT FROM ('done'::text, 'stale_tap'::text, true, true, true) THEN
    RAISE EXCEPTION 'FAIL Abschluss [%]', (SELECT to_jsonb(x) FROM agent.tg_updates x WHERE update_id = 12); END IF;
  PERFORM pg_temp.fails('Ergebnis nach dem Abschluss', 'SELECT agent.fn_save_update_result(''{"update_id":12,"result":{}}'')');
  IF agent.fn_claim_update('{"update_id":12}')->>'action' <> 'none' OR agent.fn_claim_update('{"update_id":11}')->>'action' <> 'none' THEN RAISE EXCEPTION 'FAIL Tipp [erledigt oder keine Knopf-Zeile]'; END IF;
  PERFORM pg_temp.fails('beanspruchen ohne Ziel', 'SELECT agent.fn_claim_update(''{}'')'), pg_temp.fails('beanspruchen mit zwei Zielen', 'SELECT agent.fn_claim_update(''{"update_id":1,"chat_id":"1"}'')');
  IF EXISTS (SELECT 1 FROM agent.tg_updates WHERE state = 'done' AND payload IS NOT NULL) OR (SELECT count(*) FROM agent.tg_updates WHERE lead_id = 701 AND state = 'done') <> 5 THEN RAISE EXCEPTION 'FAIL Abschluss [ganzes Bündel]'; END IF;
  RAISE NOTICE 'PASS Tipp und Abschluss [neben der Nachricht, Ergebnis einmal, Inhalt weg, wiederholbar]';

  -- ---------- keine Antwort auf das Beanspruchen: again gibt dieselbe Arbeit noch einmal heraus ----------
  PERFORM pg_temp.rec(pg_temp.upd(30, 900310, 30, '{"text":"eins"}'), 10), pg_temp.rec(pg_temp.upd(31, 900310, 31, '{"text":"zwei"}'), 9.5), pg_temp.rec(pg_temp.upd(32, 900310, 32, '{"data":"nav:y"}')),
          pg_temp.rec(pg_temp.upd(33, 900310, 33, '{"text":"/danach"}'));
  FOREACH u IN ARRAY ARRAY['{"chat_id":"900310"}', '{"update_id":32}']::jsonb[] LOOP
    r := agent.fn_claim_update(u);
    IF r->>'action' IS DISTINCT FROM 'process' OR agent.fn_claim_update(u)->>'action' <> 'none' OR agent.fn_claim_update(u || '{"again":true}') IS DISTINCT FROM r THEN RAISE EXCEPTION 'FAIL again [% %]', u, r; END IF;
    PERFORM pg_temp.run((r->>'update_id')::bigint, '900310');
    IF agent.fn_claim_update(u || '{"again":true}')->>'action' <> 'none' THEN RAISE EXCEPTION 'FAIL again [mit Lauf: %]', u; END IF;
  END LOOP;
  PERFORM pg_temp.finish(30);
  IF agent.fn_claim_update('{"chat_id":"900310","again":true}')->>'update_id' IS DISTINCT FROM '33' THEN RAISE EXCEPTION 'FAIL again [nichts in Arbeit: die nächste]'; END IF;
  DELETE FROM agent.runs WHERE chat_id = '900310';
  RAISE NOTICE 'PASS again [dasselbe Bündel, derselbe Versuch; nie, sobald ein Lauf begonnen hat]';

  -- ---------- noch einmal: gemerkte Nachricht nach einer KI-Pause ----------
  u := pg_temp.upd(202, 900402, 2, '{"text":"Gemerkt"}');
  IF agent.fn_requeue_update(jsonb_build_object('update', u)) IS DISTINCT FROM '{"ok":true,"chat_id":"900402"}'::jsonb
     OR agent.fn_requeue_update(jsonb_build_object('update', pg_temp.upd(203, 900402, 3, '{"text":"Neu angelegt"}'))) ->> 'ok' <> 'true' THEN RAISE EXCEPTION 'FAIL noch einmal'; END IF;
  r := pg_temp.claim(900402);
  IF r->'update' IS DISTINCT FROM u OR r->>'attempts' <> '1' OR r->'merged_update_ids' <> '[202]' THEN RAISE EXCEPTION 'FAIL noch einmal [einzeln, sofort: %]', r; END IF;
  PERFORM agent.fn_requeue_update(jsonb_build_object('update', pg_temp.upd(x, 900402, 2, '{"text":"anders"}'))) FROM unnest(ARRAY[202, 203]) x;
  IF (SELECT jsonb_agg(jsonb_build_array(state, payload->'message'->>'text') ORDER BY update_id) FROM agent.tg_updates WHERE update_id IN (202, 203)) IS DISTINCT FROM '[["working","Gemerkt"],["new","Neu angelegt"]]'::jsonb THEN
    RAISE EXCEPTION 'FAIL noch einmal [offene Zeile geändert]'; END IF;
  PERFORM pg_temp.run(202, '900402'), pg_temp.finish(202, 'overloaded');
  DELETE FROM agent.tg_updates WHERE update_id = 203;
  PERFORM agent.fn_requeue_update(jsonb_build_object('update', u));
  IF (SELECT (state, run_id IS NULL, code IS NULL, lead_id IS NULL) FROM agent.tg_updates WHERE update_id = 202) IS DISTINCT FROM ('new'::text, true, true, true) THEN
    RAISE EXCEPTION 'FAIL noch einmal [Reste des ersten Laufs: %]', (SELECT to_jsonb(x) FROM agent.tg_updates x WHERE update_id = 202); END IF;
  PERFORM pg_temp.claim(900402);
  -- Wirft, wenn die Zeile noch am ersten Lauf hängt.
  PERFORM pg_temp.run(202, '900402');
  DELETE FROM agent.runs WHERE chat_id = '900402';
  RAISE NOTICE 'PASS noch einmal [erledigt oder unbekannt: neu, einzeln, auch nach einem Lauf; offen: unverändert]';

  -- ---------- Neustart ----------
  DELETE FROM agent.tg_updates;
  -- je Zeile Kennung, Chat, Felder, Lauf ja/nein, Versuche
  FOR c IN SELECT * FROM jsonb_array_elements('[
    [1,900601,{"text":"wartet auf Karte"},true,1], [2,900602,{"text":"beantwortet"},true,1], [3,900502,{"text":"lief gerade"},true,1], [4,900501,{"text":"fertig, nicht gesendet"},true,1],
    [5,900605,{"document":{"file_id":"F"}},false,1], [7,900606,{"text":"dritter Versuch, fremd"},false,3], [8,900501,{"data":"a:b"},false,3], [9,900501,{"data":"c:d"},false,2], [10,900501,{"data":"e:f"},true,1]]') LOOP
    PERFORM pg_temp.rec(pg_temp.upd((c->>0)::bigint, (c->>1)::bigint, (c->>0)::bigint, c->2));
    IF c->>0 = '5' THEN PERFORM pg_temp.rec(pg_temp.upd(6, 900605, 6, '{"text":"gehört dazu"}')); END IF;
    r := agent.fn_claim_update(CASE WHEN c->2 ? 'data' THEN jsonb_build_object('update_id', c->0) ELSE jsonb_build_object('chat_id', c->>1) END);
    IF r->>'action' <> 'process' THEN RAISE EXCEPTION 'FAIL Neustart [Vorbereitung % %]', c, r; END IF;
    UPDATE agent.tg_updates SET attempts = (c->>4)::int WHERE update_id = (c->>0)::bigint;
    IF (c->>3)::boolean THEN v_ids := v_ids || jsonb_build_object(c->>0, pg_temp.run((c->>0)::bigint, c->>1)); END IF;
  END LOOP;
  PERFORM agent.fn_save_update_result('{"update_id":5,"result":{"agent":null}}');
  v_tok := agent.fn_open_hitl_card(v_card || '{"execution_id":"tw"}')->>'token';
  PERFORM agent.fn_run_park(jsonb_build_object('token', v_tok, 'frames', jsonb_build_array(jsonb_build_object('run_id', v_ids->>'1', 'snapshot', '{}'::jsonb, 'history', '[]'::jsonb,
    'notes', '[]'::jsonb, 'pending', '{"kind":"write","tool_use_id":"toolu_1"}'::jsonb))));
  PERFORM agent.fn_run_finish(jsonb_build_object('run_id', v_ids->>k, 'state', 'done', 'output', 'x')) FROM unnest(ARRAY['2', '4']) k;
  PERFORM agent.fn_run_finish(jsonb_build_object('run_id', v_ids->>'10', 'state', 'failed', 'error_code', 'max_iterations'));
  PERFORM agent.fn_finish_turn(jsonb_build_object('run_id', v_ids->>k, 'chat_id', ch)) FROM (VALUES ('2', '900602'), ('10', '900501')) x(k, ch);
  -- Nachricht längst erledigt, Lauf nach der Karte fertig: gespeichert, aber nicht gemeldet. Und ein Chat, der inzwischen niemandem mehr gehört.
  v_id := pg_temp.run(NULL, '900502');
  PERFORM agent.fn_run_step(jsonb_build_object('run_id', v_id, 'kind', k, 'name', 'demo:tool', 'ref', 'toolu_1')) FROM unnest(ARRAY['card', 'write_started']) k;
  PERFORM core.fn_run_write_finished(jsonb_build_object('run_id', v_id, 'ref', 'toolu_1', 'ok', true, 'content', '{"ok":true}'::jsonb));
  PERFORM agent.fn_run_finish(jsonb_build_object('run_id', v_id, 'state', 'done', 'output', 'x'));
  v_id := pg_temp.run(NULL, '900609');
  UPDATE agent.runs SET person_id = 'run_former' WHERE run_id = v_id;
  PERFORM agent.fn_run_finish(jsonb_build_object('run_id', v_id, 'state', 'done', 'output', 'x'));
  UPDATE agent.runs SET started_at = now() - interval '1 minute' WHERE run_id = (v_ids->>'4')::uuid;
  PERFORM agent.fn_create_thinking_lease('{"chat_id":"900501","execution_id":"kern-4","ttl_minutes":15}');

  r := agent.fn_run_recover('{}');
  IF r IS DISTINCT FROM '{"ok":true,"failed":1,"messages":[{"chat_id":"900502","text":"en nothing"}]}'::jsonb THEN RAISE EXCEPTION 'FAIL Neustart [Läufe: %]', r; END IF;
  -- 900501 bekommt keine zweite Nachricht in Arbeit, darum steht der dritte Versuch einer eigenen Nachricht unten.
  r := agent.fn_recover_updates('{}');
  IF r IS DISTINCT FROM '{"ok":true,"chats":["900605"],"taps":[9],"messages":[{"chat_id":"900501","text":"de nichts"},{"chat_id":"900502","text":"en all"}]}'::jsonb THEN RAISE EXCEPTION 'FAIL Neustart [%]', r; END IF;
  SELECT jsonb_object_agg(update_id, concat_ws(' ', state, code)) INTO v_got FROM agent.tg_updates;
  IF v_got IS DISTINCT FROM '{"1":"done","2":"done","3":"done interrupted","4":"done interrupted","5":"new","6":"new","7":"done gave_up","8":"done gave_up","9":"new","10":"done"}'::jsonb THEN
    RAISE EXCEPTION 'FAIL Neustart [Zeilen: %]', v_got; END IF;
  IF (SELECT count(*) FROM agent.runs WHERE turn IS NOT NULL) <> 1 OR (SELECT turn FROM agent.runs WHERE run_id = (v_ids->>'1')::uuid) IS NULL OR EXISTS (SELECT 1 FROM agent.thinking_lease WHERE execution_id = 'kern-4') THEN
    RAISE EXCEPTION 'FAIL Neustart [turn nur am wartenden Lauf, Anzeige beendet]'; END IF;
  -- Dasselbe Bündel mit seinem Ergebnis, ohne Warten; was davor oder danach kam, gehört nicht dazu.
  PERFORM pg_temp.rec(pg_temp.upd(20, 900605, 20, '{"text":"danach"}'), 50), pg_temp.rec(pg_temp.upd(0, 900605, 3, '{"text":"davor"}'));
  IF pg_temp.claim(900605)->'merged_update_ids' IS DISTINCT FROM '[0]'::jsonb THEN RAISE EXCEPTION 'FAIL Neustart [davor]'; END IF;
  PERFORM pg_temp.finish(0);
  r := pg_temp.claim(900605);
  IF r->'merged_update_ids' IS DISTINCT FROM '[5, 6]'::jsonb OR r->'result' IS DISTINCT FROM '{"agent":null}'::jsonb OR r->>'attempts' <> '2' OR r->>'update_id' <> '5' THEN RAISE EXCEPTION 'FAIL Neustart [Bündel: %]', r; END IF;
  PERFORM pg_temp.finish(5);
  IF pg_temp.claim(900605)->'merged_update_ids' IS DISTINCT FROM '[20]'::jsonb THEN RAISE EXCEPTION 'FAIL Neustart [danach]'; END IF;
  PERFORM pg_temp.finish(20);
  PERFORM pg_temp.setting('update_attempts', '1'), pg_temp.rec(pg_temp.upd(21, 900501, 21, '{"text":"aufgegeben"}')), pg_temp.claim(900501);
  r := agent.fn_recover_updates('{}');
  IF r IS DISTINCT FROM '{"ok":true,"chats":[],"taps":[9],"messages":[{"chat_id":"900501","text":"de keine Antwort"}]}'::jsonb OR agent.fn_recover_updates('{}')->'messages' <> '[]' THEN
    RAISE EXCEPTION 'FAIL Neustart [aufgegeben nach der Einstellung, eine Meldung: %]', r; END IF;
  PERFORM pg_temp.rec(pg_temp.upd(22, 900610, 22, '{"text":"läuft noch"}')), pg_temp.claim(900610), pg_temp.run(22, '900610'), agent.fn_recover_updates('{}');
  IF (SELECT state FROM agent.tg_updates WHERE update_id = 22) <> 'working' THEN RAISE EXCEPTION 'FAIL Neustart [laufender Lauf angefasst]'; END IF;
  RAISE NOTICE 'PASS Neustart [ohne Lauf wieder offen, mit Lauf nie, je verlorener Antwort eine Meldung, dritter Versuch aufgegeben]';

  -- ---------- Antwort ist draußen ----------
  v_id := pg_temp.run(NULL, '900501');
  INSERT INTO agent.hitl_pending (chat_id, execution_id, opened_at, expires_at, released_at) VALUES (900501, 'tx', now() - interval '1 minute', now() + interval '9 minutes', now());
  PERFORM agent.fn_create_thinking_lease('{"chat_id":"900501","execution_id":"kern-x","ttl_minutes":15}');
  PERFORM pg_temp.fails('fremder Chat', format('SELECT agent.fn_finish_turn(%L)', jsonb_build_object('run_id', v_id, 'chat_id', '900502')));
  FOR i IN 1..2 LOOP
    r := agent.fn_finish_turn(jsonb_build_object('run_id', v_id, 'chat_id', '900501'));
    IF r IS DISTINCT FROM '{"ok":true}'::jsonb OR (SELECT turn FROM agent.runs WHERE run_id = v_id) IS NOT NULL
       OR EXISTS (SELECT 1 FROM agent.hitl_pending WHERE chat_id = 900501) OR EXISTS (SELECT 1 FROM agent.thinking_lease WHERE chat_id = 900501) THEN RAISE EXCEPTION 'FAIL Antwort draußen'; END IF;
  END LOOP;
  RAISE NOTICE 'PASS Antwort draußen [turn, Sperre und Anzeige weg, wiederholbar]';

  -- ---------- aufräumen ----------
  UPDATE agent.tg_updates SET finished_at = now() - CASE WHEN update_id <= 6 THEN interval '2 days 1 minute' ELSE interval '1 day 23 hours' END WHERE state = 'done';
  UPDATE agent.tg_updates SET received_at = now() - interval '30 days' WHERE state = 'new';
  r := agent.fn_prune_updates('{}');
  IF r IS DISTINCT FROM '{"ok":true,"deleted":7}'::jsonb OR NOT EXISTS (SELECT 1 FROM agent.tg_updates WHERE update_id = 9) THEN RAISE EXCEPTION 'FAIL aufräumen [%]', r; END IF;
  PERFORM pg_temp.setting('update_keep_days', '1');
  IF agent.fn_prune_updates('{}')->>'deleted' IS DISTINCT FROM '5' THEN RAISE EXCEPTION 'FAIL aufräumen [Frist nicht aus der Einstellung]'; END IF;
  RAISE NOTICE 'PASS aufräumen [nur Erledigtes, Frist aus der Einstellung]';

  -- ---------- Gesetze der Tabelle, an fn vorbei ----------
  FOR c IN SELECT * FROM jsonb_array_elements('[
    ["erledigt mit Inhalt", "state, lead_id, payload, finished_at", "''done'', 1, ''{}'', now()", "23514"], ["offen ohne Inhalt", "state", "''new''", "23514"],
    ["erledigt mit Ergebnis", "state, lead_id, result, finished_at", "''done'', 1, ''{}'', now()", "23514"], ["erledigt ohne Zeitpunkt", "state, lead_id", "''done'', 1", "23514"],
    ["in Arbeit ohne führende Zeile", "state, payload", "''working'', ''{}''", "23514"]]') LOOP
    PERFORM pg_temp.fails(c->>0, format('INSERT INTO agent.tg_updates (update_id, kind, burst, chat_id, from_id, %s) VALUES (1, ''message'', ''solo'', ''1'', ''1'', %s)', c->>1, c->>2), c->>3);
  END LOOP;
  PERFORM pg_temp.fails('Tipp im Bündel', 'INSERT INTO agent.tg_updates (update_id, kind, burst, chat_id, from_id, payload) VALUES (1, ''callback'', ''text'', ''1'', ''1'', ''{}'')', '23514');
  PERFORM pg_temp.fails('zwei Bündel in Arbeit', 'INSERT INTO agent.tg_updates (update_id, kind, burst, chat_id, from_id, payload, state, lead_id) SELECT i, ''message'', ''solo'', ''1'', ''1'', ''{}'', ''working'', i FROM generate_series(1, 2) i', '23505');
  RAISE NOTICE 'PASS Gesetz [Inhalt, Ergebnis, Ende, führende Zeile, Reihenfolge je Chat]';

  -- ---------- Rechte ----------
  IF (SELECT count(*) FROM pg_roles WHERE rolname IN ('core_ro', 'context_ro')) <> 2 THEN RAISE EXCEPTION 'FAIL Rechte [Rollen fehlen, Test prüft ins Leere]'; END IF;
  SELECT jsonb_agg(rolname) INTO v_got FROM pg_roles
   WHERE NOT rolsuper AND rolname !~ '^pg_' AND (has_table_privilege(oid, 'agent.tg_updates', 'SELECT, INSERT, UPDATE, DELETE') OR has_function_privilege(oid, 'agent.fn_claim_update(jsonb)', 'EXECUTE'));
  IF v_got IS NOT NULL THEN RAISE EXCEPTION 'FAIL Rechte [%]', v_got; END IF;
  RAISE NOTICE 'PASS Rechte [enge Rollen lesen und beanspruchen nichts]';
END $$;

ROLLBACK;
