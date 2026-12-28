-- tests/db/core/test_fn_morning_note.sql
-- Ablage der Morgen-Nachricht fuer Ereignisse, die sonst nur im Lauf existieren: core.fn_morning_note (merken), core.fn_morning_notes_due
-- (reservieren, Teil von core.fn_morning_claim) und der Eintrag note:<gruppe>:<tag> in core.fn_open_items. Werte erfunden, BEGIN..ROLLBACK.
BEGIN;

DELETE FROM agent.chat_prompts; DELETE FROM agent.handoff_tasks; DELETE FROM agent.advisor_plans; DELETE FROM agent.ingress_buffer;
DELETE FROM agent.thinking_lease; DELETE FROM agent.hitl_pending; DELETE FROM core.proactive_budget; DELETE FROM core.notification_state;
DELETE FROM core.advisors; DELETE FROM agent.morning_notes;
UPDATE agent.guide_onboarding_state SET status = 'completed', status_changed_at = now() - interval '90 days';
UPDATE core.package_registry SET status = 'inactive' WHERE package <> 'core';
INSERT INTO core.package_registry (package, version, status) VALUES ('core', '0.1.0', 'active') ON CONFLICT (package) DO UPDATE SET status = 'active';
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'note', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','owner','first_name','Erika','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',111,'language','de'),
    jsonb_build_object('person_id','partner','first_name','Hans','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',222,'language','de')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.config (package, category, key, value) VALUES
  ('core', 'general', 'reminders_from', '0'), ('core', 'general', 'reminders_until', '24'), ('core', 'general', 'morning_quiet_minutes', '30'),
  ('core', 'general', 'morning_retry_minutes', '30'), ('core', 'general', 'morning_note_quiet_days', '7'),
  ('core', 'general', 'proactive_daily_max', '2'), ('core', 'general', 'proactive_age_days', '3')
ON CONFLICT (category, key) DO UPDATE SET value = excluded.value;
INSERT INTO core.callback_handlers (prefix, handler_fn, package, member_permeable, app_allowed) VALUES ('open', 'core.fn_handle_open_cb', 'core', TRUE, TRUE)
ON CONFLICT (prefix) DO UPDATE SET handler_fn = excluded.handler_fn, member_permeable = TRUE, app_allowed = TRUE;
INSERT INTO core.ui_texts (key, lang, text, package) VALUES
  ('core.morning.head_two','de','M2','core'), ('core.morning.footer','de','FUSS','core'), ('core.open.ask','de','Womit?','core'),
  ('core.open.toast_gone','de','T:gone','core'), ('core.open.line','de','{name}: {text}','core'),
  ('core.note.today','de','Heute','core'), ('core.note.yesterday','de','Gestern','core'), ('core.note.on_day','de','Am {date}','core'),
  ('core.note.error_many','de','{when} {n}-mal','core'), ('core.note.member_many','de','{n} Aenderungen','core'),
  ('core.zz.err','de','{when} einmal','core'), ('core.zz.mem','de','{who} aendert','core'), ('core.zz.b','de','Zeigen','core'), ('core.zz.d','de','Punkt {x}','core'), ('core.zz.h','de','Kopf','core')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;

CREATE FUNCTION pg_temp.err(p_wf text, p_x text DEFAULT 'a', p_pid text DEFAULT 'owner') RETURNS jsonb LANGUAGE sql AS $f$
  SELECT core.fn_morning_note(jsonb_build_object('person_id', p_pid, 'grp', 'error', 'key', 'error:' || p_wf, 'quiet', true, 'emoji', '🔧', 'name', 'Technik',
    'text', core.fn_ui_tpl('core.zz.err'), 'button', core.fn_ui_tpl('core.zz.b'), 'head', core.fn_ui_tpl('core.zz.h'), 'detail', core.fn_ui_tpl('core.zz.d', jsonb_build_object('x', p_x)))); $f$;
CREATE FUNCTION pg_temp.mem(p_who text) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT core.fn_morning_note(jsonb_build_object('person_id', 'owner', 'grp', 'member', 'key', 'member:' || p_who, 'emoji', '👥', 'name', 'Haushalt',
    'text', core.fn_ui_tpl('core.zz.mem', jsonb_build_object('who', p_who)), 'button', core.fn_ui_tpl('core.zz.b'), 'detail', core.fn_ui_tpl('core.zz.d', jsonb_build_object('x', p_who)))); $f$;
CREATE FUNCTION pg_temp.claim() RETURNS jsonb LANGUAGE sql AS $f$ SELECT core.fn_morning_claim('{}'::jsonb)->'items'; $f$;
CREATE FUNCTION pg_temp.done(p jsonb, p_sent boolean) RETURNS void LANGUAGE sql AS $f$ SELECT core.fn_morning_done(jsonb_build_object('latches', p->'latches', 'sent', p_sent)); $f$;
CREATE FUNCTION pg_temp.tap(p_data text, p_chat text DEFAULT '111') RETURNS jsonb LANGUAGE sql AS $f$
  SELECT core.fn_dispatch_callback(jsonb_build_object('data', p_data, 'chat_id', p_chat, 'chat_type', 'private')); $f$;
-- n Tage vergehen: alles Bisherige wird aelter
CREATE FUNCTION pg_temp.days(n int) RETURNS void LANGUAGE sql AS $f$
  UPDATE agent.morning_notes SET created_at = created_at - make_interval(days => n), last_at = last_at - make_interval(days => n), batch_day = batch_day - n;
  UPDATE core.notification_state SET last_fired_at = last_fired_at - make_interval(days => n), updated_at = updated_at - make_interval(days => n), expires_at = expires_at - make_interval(days => n);
  DELETE FROM core.notification_state WHERE source = 'morning'; DELETE FROM core.proactive_budget; $f$;

DO $t$
DECLARE v jsonb; r jsonb; d text := to_char(core.fn_today(), 'YYYYMMDD'); n int;
BEGIN
  -- [1] leer -> nichts
  v := pg_temp.claim();
  IF jsonb_array_length(v) <> 0 THEN RAISE EXCEPTION 'FAIL [1] %', v; END IF;

  -- [1b] ohne Chat holt sie niemand ab -> nicht gespeichert, der Aufrufer meldet sofort
  r := pg_temp.err('kurse', 'eins', 'gibt_es_nicht');
  IF (r->>'ok')::boolean OR r->>'reason' <> 'no_chat' THEN RAISE EXCEPTION 'FAIL [1b] %', r; END IF;

  -- [2] eine Stoerung gestern -> am Morgen direkt die Sache, nur beim Owner
  r := pg_temp.err('kurse', 'eins');
  IF NOT (r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL [2a] %', r; END IF;
  PERFORM pg_temp.days(1);
  v := pg_temp.claim();
  IF jsonb_array_length(v) <> 1 OR v->0->>'person_id' <> 'owner' OR v->0->>'key' <> 'note:error:' || d
     OR v->0->'message'->>'text' NOT LIKE 'Kopf%Punkt eins%FUSS' THEN RAISE EXCEPTION 'FAIL [2b] %', v; END IF;

  -- [3] Senden scheitert: nichts verloren, heute kein zweiter Versuch, morgen wieder; inzwischen zweimal mehr -> eine Zeile, gezaehlt
  PERFORM pg_temp.done(v->0, false);
  IF jsonb_array_length(pg_temp.claim()) <> 0 THEN RAISE EXCEPTION 'FAIL [3a] zweiter Versuch am selben Tag'; END IF;
  PERFORM pg_temp.err('kurse', 'zwei'); PERFORM pg_temp.err('sicherung', 'drei');
  PERFORM pg_temp.days(1);
  PERFORM pg_temp.mem('Max');
  v := pg_temp.claim();
  IF jsonb_array_length(v) <> 1 OR v->0->'message'->>'text' NOT LIKE '%Technik: Gestern 3-mal%' OR v->0->'message'->>'text' NOT LIKE '%Haushalt: Max aendert%'
     OR jsonb_array_length(v->0->'message'->'buttons') <> 2 THEN RAISE EXCEPTION 'FAIL [3b] %', v; END IF;

  -- [4] waehrend des Sendens kommt eine neue Stoerung: sie geht nicht mit dem Festschreiben unter
  PERFORM pg_temp.err('druck', 'vier');
  PERFORM pg_temp.done(v->0, true);
  r := pg_temp.tap('open:m:note:error:' || d);
  IF r->'reply'->>'text' NOT LIKE '%eins%zwei%drei%' OR r->'reply'->>'text' LIKE '%vier%' THEN RAISE EXCEPTION 'FAIL [4a] %', r; END IF;
  -- fremde Person, fremder Tag, Unfug: nichts zu sehen
  IF pg_temp.tap('open:m:note:error:' || d, '222')->>'ok' <> 'false' OR pg_temp.tap('open:m:note:error:20200101')->>'ok' <> 'false' THEN RAISE EXCEPTION 'FAIL [4b] fremde Notiz sichtbar'; END IF;
  -- ohne Nachfrage steht sie weder in der App noch unter „Was ist offen?“
  IF jsonb_array_length(core.fn_open_items('owner')->'items') <> 0 THEN RAISE EXCEPTION 'FAIL [4c]'; END IF;
  PERFORM pg_temp.days(1);
  v := pg_temp.claim();
  IF jsonb_array_length(v) <> 1 OR v->0->'message'->>'text' NOT LIKE '%vier%' OR v->0->'message'->>'text' LIKE '%eins%' THEN RAISE EXCEPTION 'FAIL [4d] %', v; END IF;
  PERFORM pg_temp.done(v->0, true);

  -- [5] dieselbe Stoerung am naechsten Tag: Ruhe; ein Mitglied aendert wieder etwas: kommt sofort am naechsten Morgen
  PERFORM pg_temp.err('druck', 'fuenf'); PERFORM pg_temp.mem('Max');
  PERFORM pg_temp.days(1);
  v := pg_temp.claim();
  IF jsonb_array_length(v) <> 1 OR v->0->>'key' NOT LIKE 'note:member:%' THEN RAISE EXCEPTION 'FAIL [5a] %', v; END IF;
  PERFORM pg_temp.done(v->0, true);
  -- nach 7 Tagen Ruhe kommt sie, mit dem Tag ihres letzten Auftretens
  PERFORM pg_temp.days(5);
  IF jsonb_array_length(pg_temp.claim()) <> 0 THEN RAISE EXCEPTION 'FAIL [5b] nach 6 Tagen schon wieder'; END IF;
  PERFORM pg_temp.days(1);
  PERFORM pg_temp.mem('Moritz'); PERFORM pg_temp.mem('Max');
  v := pg_temp.claim();
  IF v->0->'message'->>'text' NOT LIKE '%Technik: Am %einmal%' OR v->0->'message'->>'text' NOT LIKE '%Haushalt: 2 Aenderungen%' THEN RAISE EXCEPTION 'FAIL [5c] %', v; END IF;
  -- der Lauf stirbt nach dem Einsammeln: nach der Frist wieder faellig
  PERFORM pg_temp.days(1);
  v := pg_temp.claim();
  IF jsonb_array_length(v) <> 1 THEN RAISE EXCEPTION 'FAIL [5d] nach gestorbenem Lauf verloren'; END IF;
  PERFORM pg_temp.done(v->0, true);

  -- [6] Pause von 20 Tagen: nichts verfaellt
  PERFORM pg_temp.mem('Paul');
  INSERT INTO agent.reminder_pause (person_id, until_date) VALUES ('owner', core.fn_today() + 1);
  PERFORM pg_temp.days(20);
  IF jsonb_array_length(pg_temp.claim()) <> 0 THEN RAISE EXCEPTION 'FAIL [6a] trotz Pause'; END IF;
  DELETE FROM agent.reminder_pause;
  v := pg_temp.claim();
  IF v->0->'message'->>'text' NOT LIKE '%Paul%' THEN RAISE EXCEPTION 'FAIL [6b] %', v; END IF;
  PERFORM pg_temp.done(v->0, true);

  -- [7] Gesendetes ist nach 30 Tagen weg, samt Merker
  PERFORM pg_temp.days(31);
  PERFORM pg_temp.claim();
  SELECT count(*) INTO n FROM agent.morning_notes;
  IF n <> 0 OR EXISTS (SELECT 1 FROM core.notification_state WHERE source = 'morning_note') THEN RAISE EXCEPTION 'FAIL [7] % uebrig', n; END IF;

  -- [8] nie ein Wurf und nie ein falsches ok: ohne Person, unbekannte Person, ohne Text
  IF core.fn_morning_note('{}'::jsonb)->>'ok' <> 'false' OR pg_temp.err('x', 'y', 'niemand')->>'ok' <> 'false'
     OR core.fn_morning_note(jsonb_build_object('person_id', 'owner', 'grp', 'error', 'key', 'error:x'))->>'ok' <> 'false'
     OR core.fn_morning_note(NULL)->>'ok' <> 'false' THEN RAISE EXCEPTION 'FAIL [8]'; END IF;
  -- person 'owner' ueber die Rolle, wenn der Aufrufer sie nicht kennt
  r := core.fn_morning_note(jsonb_build_object('role', 'owner', 'grp', 'voice', 'key', 'voice', 'emoji', '🎙️', 'name', 'x', 'text', core.fn_ui_tpl('core.zz.err'),
    'button', core.fn_ui_tpl('core.zz.b'), 'detail', core.fn_ui_tpl('core.zz.h')));
  IF r->>'ok' <> 'true' THEN RAISE EXCEPTION 'FAIL [8b] %', r; END IF;
  IF NOT EXISTS (SELECT 1 FROM agent.morning_notes WHERE person_id = 'owner' AND grp = 'voice') THEN RAISE EXCEPTION 'FAIL [8c]'; END IF;

  -- [9] viele Einzelheiten: hoechstens zehn stehen drin, gezaehlt werden alle
  DELETE FROM agent.morning_notes;
  FOR i IN 1..14 LOOP PERFORM pg_temp.err('viel', 'P' || i); END LOOP;
  v := pg_temp.claim();
  SELECT count(*) INTO n FROM regexp_matches(v->0->'message'->>'text', 'Punkt', 'g');
  IF n <> 10 OR (SELECT cnt FROM agent.morning_notes) <> 14 THEN RAISE EXCEPTION 'FAIL [9] % %', n, v; END IF;

  -- [10] Rechte
  IF has_table_privilege('public', 'agent.morning_notes', 'SELECT') OR has_function_privilege('public', 'core.fn_morning_note(jsonb)', 'EXECUTE') THEN RAISE EXCEPTION 'FAIL [10] PUBLIC'; END IF;
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'core_ro') AND has_table_privilege('core_ro', 'agent.morning_notes', 'SELECT') THEN RAISE EXCEPTION 'FAIL [10] core_ro'; END IF;
  RAISE NOTICE 'PASS test_fn_morning_note';
END $t$;

ROLLBACK;
