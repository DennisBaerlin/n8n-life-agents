-- tests/db/core/test_fn_run_collect.sql
-- Antwort eines poll-Laufs: agent.fn_run_collect (der Aufrufer holt ab) und agent.fn_run_take_uncollected (der Kern sendet selbst).
-- Invarianten:
--   * genau einer spricht: abgeholt oder im eingestellten Fenster (90 s bis 60 min) selbst gesendet, auch bei zwei Sitzungen zugleich
--   * der Text folgt dem gespeicherten Stand (nichts, ein Teil, alles); eine Ablehnung trägt ihren Code
--   * nach lost spricht der Kern nur bei einer Neuigkeit: fertige Antwort oder danach Gespeichertes
--   * nie an einen Chat, der inzwischen jemand anderem gehört
-- Teil 1 braucht festgeschriebene Zeilen in zwei Sitzungen (dblink auf diese Datenbank) und löscht sie wieder. Teil 2: BEGIN...ROLLBACK.
BEGIN;
CREATE EXTENSION dblink SCHEMA public;
SET LOCAL search_path = pg_catalog, agent, core, public;
CREATE FUNCTION pg_temp.ask(p_conn text, p_sql text) RETURNS jsonb LANGUAGE sql AS $$ SELECT r FROM dblink(p_conn, p_sql) AS t(r jsonb) $$;
-- Schickt die Anweisung über b und wartet, bis b an einer Sperre steht.
CREATE FUNCTION pg_temp.blocked(p_sql text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_pid int := (SELECT pid FROM dblink('b', 'SELECT pg_backend_pid()') AS t(pid int));
BEGIN
  PERFORM dblink_send_query('b', p_sql);
  FOR i IN 1..500 LOOP
    IF EXISTS (SELECT 1 FROM pg_locks WHERE pid = v_pid AND NOT granted) THEN RETURN; END IF;
    PERFORM pg_sleep(0.01);
  END LOOP;
  RAISE EXCEPTION 'FAIL zwei Sitzungen [b wartet nicht: %]', p_sql;
END $$;
CREATE FUNCTION pg_temp.answer() RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r jsonb;
BEGIN
  SELECT t.r INTO r FROM dblink_get_result('b') AS t(r jsonb);
  PERFORM * FROM dblink_get_result('b') AS t(r jsonb);   -- das leere Ende, sonst nimmt b nichts Neues an
  RETURN r;
END $$;
CREATE FUNCTION pg_temp.clean(p_conn text, p_ids uuid[]) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM dblink_disconnect(c) FROM unnest(dblink_get_connections()) c;
  PERFORM dblink_exec(p_conn, format('DELETE FROM agent.runs WHERE run_id = ANY (%L)', p_ids));
END $$;

DO $$
DECLARE
  v_conn text := format('dbname=%L user=%L options=%L', current_database(), current_user, '-c lock_timeout=10s');   -- ein Fehler wartet nicht ewig
  v_ids uuid[] := ARRAY[gen_random_uuid(), gen_random_uuid(), gen_random_uuid()];
  r jsonb;
  v_start text := format('SELECT agent.fn_run_start(%L)', jsonb_build_object('run_id', v_ids[1], 'kind', 'agent', 'name', 'demo_agent', 'chat_id', '900511', 'task', 'Auftrag'));
BEGIN
  PERFORM dblink_connect('a', v_conn), dblink_connect('b', v_conn);
  -- ---------- derselbe Start zweimal zugleich ----------
  PERFORM dblink_exec('a', 'BEGIN');
  r := pg_temp.ask('a', v_start);
  IF r->>'existing' IS DISTINCT FROM 'false' THEN RAISE EXCEPTION 'FAIL zwei Sitzungen [erster Start: %]', r; END IF;
  PERFORM pg_temp.blocked(v_start);
  PERFORM dblink_exec('a', 'COMMIT');
  r := pg_temp.answer();
  IF r->>'ok' IS DISTINCT FROM 'true' OR r->>'existing' IS DISTINCT FROM 'true' OR r->>'run_id' IS DISTINCT FROM v_ids[1]::text THEN RAISE EXCEPTION 'FAIL zwei Sitzungen [zweiter Start: %]', r; END IF;

  -- ---------- der Lauf endet, während abgeholt wird ----------
  PERFORM dblink_exec('a', 'BEGIN');
  PERFORM pg_temp.ask('a', format('SELECT agent.fn_run_finish(%L)', jsonb_build_object('run_id', v_ids[1], 'state', 'done', 'output', 'Antwort')));
  IF pg_temp.ask('b', format('SELECT agent.fn_run_collect(%L)', jsonb_build_object('run_id', v_ids[1]))) IS DISTINCT FROM '{"ok":true,"final":false,"state":"running"}'::jsonb THEN
    RAISE EXCEPTION 'FAIL zwei Sitzungen [Ende noch nicht festgeschrieben]'; END IF;
  PERFORM pg_temp.blocked(format('SELECT agent.fn_run_collect(%L)', jsonb_build_object('run_id', v_ids[1], 'lost', true)));
  PERFORM dblink_exec('a', 'COMMIT');
  r := pg_temp.answer();
  IF r IS DISTINCT FROM '{"ok":true,"final":true,"state":"done","output":"Antwort","error":null,"events":[]}'::jsonb
     OR (SELECT collected_by FROM agent.runs WHERE run_id = v_ids[1]) IS DISTINCT FROM 'caller' THEN RAISE EXCEPTION 'FAIL zwei Sitzungen [Ende beim Aufgeben: %]', r; END IF;

  -- ---------- Abholen und Selbst-Senden zugleich, in beiden Reihenfolgen ----------
  PERFORM dblink_exec('a', format('INSERT INTO agent.runs (run_id, kind, name, chat_id, state, output, started_at, finished_at)
    SELECT i, ''agent'', ''demo_agent'', ''900511'', ''done'', ''Antwort'', now() - interval ''3 minutes'', now() - interval ''2 minutes'' FROM unnest(%L::uuid[]) i', v_ids[2:2]));
  PERFORM dblink_exec('a', 'BEGIN');
  r := pg_temp.ask('a', 'SELECT agent.fn_run_take_uncollected(''{}'')');
  IF NOT r->'runs' @> jsonb_build_array(jsonb_build_object('run_id', v_ids[2], 'output', 'Antwort')) THEN RAISE EXCEPTION 'FAIL zwei Sitzungen [selbst senden: %]', r; END IF;
  PERFORM pg_temp.blocked(format('SELECT agent.fn_run_collect(%L)', jsonb_build_object('run_id', v_ids[2])));
  PERFORM dblink_exec('a', 'COMMIT');
  r := pg_temp.answer();
  IF r->>'output' IS DISTINCT FROM 'NO_REPLY' THEN RAISE EXCEPTION 'FAIL zwei Sitzungen [beide sprechen: %]', r; END IF;

  PERFORM dblink_exec('a', format('INSERT INTO agent.runs (run_id, kind, name, chat_id, state, output, started_at, finished_at)
    SELECT i, ''agent'', ''demo_agent'', ''900511'', ''done'', ''Antwort'', now() - interval ''3 minutes'', now() - interval ''2 minutes'' FROM unnest(%L::uuid[]) i', v_ids[3:3]));
  PERFORM dblink_exec('a', 'BEGIN');
  r := pg_temp.ask('a', format('SELECT agent.fn_run_collect(%L)', jsonb_build_object('run_id', v_ids[3])));
  IF r->>'output' IS DISTINCT FROM 'Antwort' THEN RAISE EXCEPTION 'FAIL zwei Sitzungen [abholen: %]', r; END IF;
  FOR i IN 1..2 LOOP
    r := pg_temp.ask('b', 'SELECT agent.fn_run_take_uncollected(''{}'')');
    IF r->'runs' @> jsonb_build_array(jsonb_build_object('run_id', v_ids[3])) THEN RAISE EXCEPTION 'FAIL zwei Sitzungen [abgeholt und selbst gesendet, Durchgang %: %]', i, r; END IF;
    IF i = 1 THEN PERFORM dblink_exec('a', 'COMMIT'); END IF;
  END LOOP;
  PERFORM pg_temp.clean(v_conn, v_ids);
  RAISE NOTICE 'PASS zwei Sitzungen [ein Lauf je Kennung; Ende während des Abholens; genau einer bekommt den Text]';
EXCEPTION WHEN OTHERS THEN
  PERFORM pg_temp.clean(v_conn, v_ids);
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
  ('core.run.interrupted', 'de', 'de nichts', 'core'), ('core.run.interrupted_saved', 'de', 'de alles', 'core'), ('core.run.interrupted_partly', 'de', 'de teil', 'core'),
  ('core.run.interrupted_unclear', 'de', 'de unklar', 'core'), ('core.run.card_open', 'de', 'de karte', 'core'),
  ('core.dispatch.no_answer', 'de', 'de stumm', 'core'), ('core.dispatch.no_answer', 'en', 'en silent', 'core'), ('core.run.interrupted_saved', 'en', 'en all', 'core')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
INSERT INTO core.config (package, category, key, value) VALUES ('core', 'runtime', 'uncollected_after_s', '90'), ('core', 'runtime', 'uncollected_until_s', '3600')
ON CONFLICT (category, key) DO UPDATE SET value = excluded.value;

CREATE FUNCTION pg_temp.run(p_chat text, p_parent uuid DEFAULT NULL, p_deliver text DEFAULT 'poll') RETURNS uuid LANGUAGE sql AS $$
  SELECT (agent.fn_run_start(jsonb_strip_nulls(jsonb_build_object('kind', 'agent', 'name', 'demo_agent', 'chat_id', p_chat, 'task', 'Auftrag', 'parent_run_id', p_parent, 'deliver', p_deliver)))->>'run_id')::uuid $$;
CREATE FUNCTION pg_temp.collect(p_run uuid, p_lost boolean DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $$
  SELECT agent.fn_run_collect(jsonb_strip_nulls(jsonb_build_object('run_id', p_run, 'lost', p_lost))) $$;
-- Schreibvorgang mit Karte vor p_min Minuten; p_content = Rückgabe der Schreib-fn, NULL = nicht festgehalten.
CREATE FUNCTION pg_temp.write(p_run uuid, p_ref text, p_min int, p_content jsonb DEFAULT '{"ok":true}', p_ok boolean DEFAULT TRUE) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM agent.fn_run_step(jsonb_build_object('run_id', p_run, 'kind', k, 'name', 'estate:set_onboarding_section', 'ref', p_ref)) FROM unnest(ARRAY['card', 'write_started']) k;
  IF p_content IS NOT NULL THEN PERFORM core.fn_run_write_finished(jsonb_build_object('run_id', p_run, 'ref', p_ref, 'ok', p_ok, 'content', p_content)); END IF;
  UPDATE agent.run_steps SET created_at = now() - make_interval(mins => p_min) WHERE run_id = p_run AND ref = p_ref;
END $$;
CREATE FUNCTION pg_temp.finish(p_run uuid, p_state text, p_value text, p_age interval DEFAULT '0') RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM agent.fn_run_finish(jsonb_strip_nulls(jsonb_build_object('run_id', p_run, 'state', p_state, CASE p_state WHEN 'failed' THEN 'error_code' ELSE 'output' END, p_value)));
  UPDATE agent.runs SET finished_at = now() - p_age WHERE run_id = p_run;
END $$;

DO $$
DECLARE
  r jsonb; c record; v_run uuid; v_child uuid; v_tok text; v_ids uuid[]; v_late uuid; v_race uuid; v_failed uuid; v_done uuid; v_rejected uuid;
BEGIN
  DELETE FROM agent.runs;
  -- ---------- nichts zum Abholen ----------
  v_run := pg_temp.run('900501');
  v_child := pg_temp.run('900501', v_run);
  FOR c IN SELECT * FROM (VALUES ('ohne Kennung', '{}'::jsonb), ('keine UUID', '{"run_id":"../etc"}'), ('unbekannt', jsonb_build_object('run_id', gen_random_uuid())),
      ('Unter-Lauf', jsonb_build_object('run_id', v_child)), ('sendet selbst', jsonb_build_object('run_id', pg_temp.run('900501', NULL, 'telegram'), 'lost', true)),
      ('Zeitplan', jsonb_build_object('run_id', agent.fn_run_start('{"kind":"cron","name":"core.demo"}')->>'run_id'))) t(what, p) LOOP
    IF agent.fn_run_collect(c.p) IS DISTINCT FROM '{"ok":false,"reason":"not_found"}'::jsonb THEN RAISE EXCEPTION 'FAIL collect [%: %]', c.what, agent.fn_run_collect(c.p); END IF;
  END LOOP;

  -- ---------- offen und wartend; lost vermerkt nur den rechnenden Lauf ----------
  IF pg_temp.collect(v_run) IS DISTINCT FROM '{"ok":true,"final":false,"state":"running"}'::jsonb THEN RAISE EXCEPTION 'FAIL collect [offen: %]', pg_temp.collect(v_run); END IF;
  v_tok := agent.fn_open_hitl_card('{"execution_id":"cw","stage":"owner","approver_uid":"900501","origin_chat_id":"900501","card_chat_id":"900501","choices":["a","d"],"ttl_minutes":10,"resume_url":"http://127.0.0.1:1/hitl/wake?run=x"}')->>'token';
  PERFORM agent.fn_run_park(jsonb_build_object('token', v_tok, 'frames', jsonb_build_array(
    jsonb_build_object('run_id', v_run, 'snapshot', '{}'::jsonb, 'history', '[]'::jsonb, 'pending', '{"kind":"agent","tool_use_id":"toolu_1"}'::jsonb),
    jsonb_build_object('run_id', v_child, 'snapshot', '{}'::jsonb, 'history', '[]'::jsonb, 'pending', '{"kind":"write","tool_use_id":"toolu_2"}'::jsonb))));
  r := pg_temp.collect(v_run, true);
  IF pg_temp.collect(v_run) IS DISTINCT FROM '{"ok":true,"final":false,"state":"waiting"}'::jsonb
     OR r IS DISTINCT FROM '{"ok":true,"final":true,"state":"waiting","output":"de karte","error":"kern_unreachable","events":[]}'::jsonb
     OR EXISTS (SELECT 1 FROM agent.runs WHERE run_id = v_run AND collected_at IS NOT NULL) THEN RAISE EXCEPTION 'FAIL collect [wartend: %]', r; END IF;
  v_run := pg_temp.run('900501');
  PERFORM pg_temp.write(v_run, 'toolu_1', 5);
  r := pg_temp.collect(v_run, true);
  IF r IS DISTINCT FROM '{"ok":true,"final":true,"state":"running","output":"de alles","error":"kern_unreachable","events":[]}'::jsonb
     OR (SELECT collected_by FROM agent.runs WHERE run_id = v_run) IS DISTINCT FROM 'lost' THEN RAISE EXCEPTION 'FAIL collect [aufgegeben: %]', r; END IF;
  RAISE NOTICE 'PASS collect [nicht gefunden, offen, wartend, aufgegeben]';

  -- ---------- Ende: Text und Code; saved: s = gespeichert, f = nicht festgehalten, o = gespeichert ohne Karte ----------
  FOR c IN SELECT * FROM (VALUES
      ('done', 'Antwort', '', 'Antwort', NULL), ('done', NULL, '', '', NULL),
      ('failed', 'max_iterations', '', 'de stumm', 'max_iterations'), ('failed', 'max_iterations', 's', 'de alles', 'max_iterations'),
      ('failed', 'max_iterations', 'sf', 'de teil', 'max_iterations'), ('failed', 'interrupted', '', 'de nichts', 'interrupted'),
      ('failed', 'max_iterations', 'o', 'de unklar', 'max_iterations'),
      ('failed', 'interrupted', 's', 'de alles', 'interrupted'), ('expired', NULL, '', 'de stumm', 'expired'),
      ('failed', 'sender_unlinked', 's', 'NO_REPLY', 'sender_unlinked')) t(state, value, saved, output, error) LOOP
    v_run := pg_temp.run('900501');
    PERFORM pg_temp.write(v_run, 'toolu_' || i, 5 - i, CASE WHEN substr(c.saved, i, 1) <> 'f' THEN '{"ok":true}'::jsonb END) FROM generate_series(1, length(c.saved)) i;
    IF c.saved = 'o' THEN DELETE FROM agent.run_steps WHERE run_id = v_run AND kind = 'card'; END IF;
    PERFORM pg_temp.finish(v_run, c.state, c.value);
    FOR i IN 1..2 LOOP
      r := pg_temp.collect(v_run);
      IF r IS DISTINCT FROM jsonb_build_object('ok', true, 'final', true, 'state', c.state, 'output', c.output, 'error', c.error, 'events', '[]'::jsonb) THEN
        RAISE EXCEPTION 'FAIL collect [%, Durchgang %: %]', c, i, r; END IF;
    END LOOP;
    IF NOT EXISTS (SELECT 1 FROM agent.runs WHERE run_id = v_run AND collected_by = 'caller' AND collected_at = now()) THEN RAISE EXCEPTION 'FAIL collect [% nicht vermerkt]', c; END IF;
  END LOOP;
  v_run := pg_temp.run('900501');
  PERFORM agent.fn_run_step(jsonb_build_object('run_id', v_run, 'kind', 'error', 'name', n, 'code', o)) FROM (VALUES ('refused', 'household_only'), ('model', 'overloaded')) s(n, o);
  PERFORM pg_temp.finish(v_run, 'done', 'Geht nicht.');
  IF pg_temp.collect(v_run)->>'error' IS DISTINCT FROM 'household_only' OR pg_temp.collect(v_run)->>'output' IS DISTINCT FROM 'Geht nicht.' THEN RAISE EXCEPTION 'FAIL collect [abgelehnt: %]', pg_temp.collect(v_run); END IF;

  -- ---------- Ereignisse der ganzen Kette ----------
  v_run := pg_temp.run('900501');
  v_child := pg_temp.run('900501', v_run);
  PERFORM pg_temp.write(v_child, 'toolu_1', 5, '{"ok":true,"area_completed_now":true,"area_all_skipped":true}');
  PERFORM pg_temp.write(v_child, 'toolu_2', 4, '{"ok":true,"area_completed_now":false}');
  PERFORM pg_temp.write(v_child, 'toolu_3', 3, '{"ok":false,"area_completed_now":true}', false);
  PERFORM pg_temp.write(v_child, 'toolu_4', 2, '{"ok":true,"area_completed_now":true}');
  PERFORM pg_temp.finish(v_child, 'done', 'x');
  PERFORM pg_temp.finish(v_run, 'done', 'Fertig.');
  IF pg_temp.collect(v_run)->'events' IS DISTINCT FROM '[{"package":"estate","area_all_skipped":true},{"package":"estate","area_all_skipped":false}]'::jsonb THEN
    RAISE EXCEPTION 'FAIL collect [Ereignisse: %]', pg_temp.collect(v_run); END IF;
  RAISE NOTICE 'PASS collect [Text nach Stand, Code, Ereignisse, wiederholt gleich]';

  -- ---------- selbst senden: Fenster, Empfänger ----------
  DELETE FROM agent.runs;
  FOR c IN SELECT * FROM (VALUES ('900501', '89 seconds'), ('900501', '61 minutes'), ('test_take', '2 minutes')) t(chat, age) LOOP
    PERFORM pg_temp.finish(pg_temp.run(c.chat), 'done', 'zu früh, zu spät, Test', c.age::interval);
  END LOOP;
  PERFORM pg_temp.finish(pg_temp.run('900501', NULL, 'telegram'), 'done', 'sendet selbst', '2 minutes');
  PERFORM pg_temp.finish(pg_temp.run('900501'), 'failed', 'sender_unlinked', '2 minutes');
  v_run := pg_temp.run('900501');
  UPDATE agent.runs SET person_id = 'run_partner' WHERE run_id = v_run;
  PERFORM pg_temp.finish(v_run, 'done', 'gehört inzwischen jemand anderem', '2 minutes');
  -- Fertiger Unter-Lauf, seine Wurzel rechnet noch: Die Antwort ist nur für die Wurzel.
  PERFORM pg_temp.finish(pg_temp.run('900501', pg_temp.run('900501')), 'done', 'Zwischenergebnis', '2 minutes');
  r := agent.fn_run_take_uncollected('{}');
  IF r IS DISTINCT FROM '{"ok":true,"runs":[]}'::jsonb THEN RAISE EXCEPTION 'FAIL take [Fenster, Empfänger: %]', r; END IF;
  v_run := pg_temp.run('900501');
  PERFORM pg_temp.finish(v_run, 'done', 'Antwort', '91 seconds');
  v_failed := pg_temp.run('900502');
  PERFORM pg_temp.write(v_failed, 'toolu_1', 5);
  PERFORM pg_temp.finish(v_failed, 'failed', 'run_timeout', '59 minutes');
  UPDATE core.config SET value = CASE key WHEN 'uncollected_after_s' THEN '92' ELSE '3500' END WHERE category = 'runtime' AND key IN ('uncollected_after_s', 'uncollected_until_s');
  IF agent.fn_run_take_uncollected('{}')->'runs' IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL take [Fenster nicht aus der Einstellung]'; END IF;
  UPDATE core.config SET value = CASE key WHEN 'uncollected_after_s' THEN '90' ELSE '3600' END WHERE category = 'runtime' AND key IN ('uncollected_after_s', 'uncollected_until_s');
  r := agent.fn_run_take_uncollected('{}');
  IF r IS DISTINCT FROM jsonb_build_object('ok', true, 'runs', jsonb_build_array(
       jsonb_build_object('run_id', v_failed, 'chat_id', '900502', 'lang', 'en', 'output', 'en all', 'failed', true),
       jsonb_build_object('run_id', v_run, 'chat_id', '900501', 'lang', 'de', 'output', 'Antwort', 'failed', false))) THEN RAISE EXCEPTION 'FAIL take [%]', r; END IF;
  IF agent.fn_run_take_uncollected('{}')->'runs' IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL take [zweimal gesendet]'; END IF;
  IF pg_temp.collect(v_run) IS DISTINCT FROM '{"ok":true,"final":true,"state":"done","output":"NO_REPLY","error":null,"events":[]}'::jsonb
     OR pg_temp.collect(v_failed)->>'error' IS DISTINCT FROM 'run_timeout' OR (SELECT collected_by FROM agent.runs WHERE run_id = v_run) <> 'kern' THEN
    RAISE EXCEPTION 'FAIL collect [der Kern hat schon gesendet: %]', pg_temp.collect(v_run); END IF;

  -- ---------- nach lost nur eine Neuigkeit ----------
  v_done := pg_temp.run('900501'); v_failed := pg_temp.run('900501'); v_late := pg_temp.run('900501'); v_race := pg_temp.run('900501'); v_rejected := pg_temp.run('900501');
  v_ids := ARRAY[v_done, v_failed, v_late, v_race, v_rejected];
  -- v_failed hat vor dem Aufgeben fertig gespeichert: Das stand schon im Text für den Aufrufer.
  PERFORM pg_temp.write(v_failed, 'toolu_1', 9);
  UPDATE agent.run_steps SET created_at = created_at + interval '1 minute' WHERE run_id = v_failed AND kind = 'write_finished';
  PERFORM pg_temp.write(v_late, 'toolu_1', 9);
  -- Beim Aufgeben schreibt der Unter-Lauf von v_race gerade: begonnen vor 5 Minuten, noch nicht festgeschrieben. Ein früherer Vorgang ist fertig.
  v_child := pg_temp.run('900501', v_race);
  PERFORM pg_temp.write(v_child, 'toolu_0', 9);
  PERFORM pg_temp.write(v_child, 'toolu_1', 5, NULL);
  PERFORM pg_temp.collect(i, true) FROM unnest(v_ids) i;
  UPDATE agent.runs SET collected_at = now() - interval '3 minutes' WHERE run_id IN (v_done, v_late, v_rejected);
  PERFORM core.fn_run_write_finished(jsonb_build_object('run_id', v_child, 'ref', 'toolu_1', 'ok', true));
  UPDATE agent.run_steps SET created_at = now() - interval '4 minutes' WHERE run_id = v_child AND kind = 'write_finished';
  PERFORM pg_temp.finish(v_child, 'done', 'x');
  v_child := pg_temp.run('900501', v_late);
  PERFORM pg_temp.write(v_child, 'toolu_2', 2);
  PERFORM pg_temp.finish(v_child, 'done', 'x');
  PERFORM pg_temp.write(v_rejected, 'toolu_1', 2, '{"ok":false}', false);
  PERFORM pg_temp.finish(v_done, 'done', 'Doch noch.', '100 seconds');
  PERFORM pg_temp.finish(i, 'failed', 'interrupted', '95 seconds') FROM unnest(v_ids[2:]) i;
  r := agent.fn_run_take_uncollected('{}');
  -- Nicht dabei: v_failed und v_rejected.
  IF jsonb_array_length(r->'runs') <> 3 OR NOT r->'runs' @> jsonb_build_array(jsonb_build_object('run_id', v_done, 'output', 'Doch noch.'),
       jsonb_build_object('run_id', v_late, 'output', 'de alles'), jsonb_build_object('run_id', v_race, 'output', 'de alles')) THEN RAISE EXCEPTION 'FAIL take [nach lost: %]', r; END IF;
  -- Holt der Aufrufer nach dem Aufgeben doch noch ab, gilt es als abgeholt.
  r := pg_temp.collect(v_failed);
  IF r->>'output' IS DISTINCT FROM 'de alles' OR (SELECT collected_by FROM agent.runs WHERE run_id = v_failed) <> 'caller' THEN RAISE EXCEPTION 'FAIL collect [nach lost]'; END IF;
  RAISE NOTICE 'PASS take [89 s, 91 s, 59 und 61 min, Fenster aus der Einstellung, Empfänger, einmal, nach lost nur Neues]';
END $$;

ROLLBACK;
