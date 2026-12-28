-- tests/db/core/test_fn_morning_claim.sql
-- Morgen-Nachricht: core.fn_morning_claim (eine je Person und Tag, nur bei Ruhe, Fenster und ohne Pause), core.fn_morning_done (festschreiben
-- oder zuruecknehmen), core.fn_morning_message und die Knoepfe open:m:<key> / open:m:more. Ein erfundenes Paket zz_mor liefert Eintraege und
-- Faelligkeiten; die Finanz-Quellen testet tests/db/finance/test_fn_morning_due.sql. Werte erfunden, BEGIN..ROLLBACK.
BEGIN;

DELETE FROM agent.chat_prompts; DELETE FROM agent.handoff_tasks; DELETE FROM agent.advisor_plans; DELETE FROM agent.ingress_buffer;
DELETE FROM agent.thinking_lease; DELETE FROM agent.hitl_pending; DELETE FROM core.proactive_budget; DELETE FROM core.notification_state;
DELETE FROM core.app_screens; DELETE FROM core.advisors;
UPDATE agent.guide_onboarding_state SET status = 'completed', status_changed_at = now() - interval '90 days';
UPDATE core.package_registry SET status = 'inactive' WHERE package <> 'core';
INSERT INTO core.package_registry (package, version, status) VALUES ('core', '0.1.0', 'active'), ('zz_mor', '0.1.0', 'active')
ON CONFLICT (package) DO UPDATE SET status = 'active';
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'mor', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','owner','first_name','Erika','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',111,'language','de'),
    jsonb_build_object('person_id','partner','first_name','Hans','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',222,'language','en')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.config (package, category, key, value) VALUES
  ('core', 'general', 'reminders_from', '0'), ('core', 'general', 'reminders_until', '24'), ('core', 'general', 'morning_quiet_minutes', '30'), ('core', 'general', 'morning_retry_minutes', '30'),
  ('core', 'general', 'proactive_daily_max', '2'), ('core', 'general', 'proactive_age_days', '3'), ('core', 'runtime', 'update_keep_days', '2')
ON CONFLICT (category, key) DO UPDATE SET value = excluded.value;
INSERT INTO core.callback_handlers (prefix, handler_fn, package, member_permeable, app_allowed) VALUES ('open', 'core.fn_handle_open_cb', 'core', TRUE, TRUE)
ON CONFLICT (prefix) DO UPDATE SET handler_fn = excluded.handler_fn, member_permeable = TRUE, app_allowed = TRUE;
INSERT INTO core.ui_texts (key, lang, text, package) VALUES
  ('core.morning.head_one','de','M1','core'), ('core.morning.head_two','de','M2','core'), ('core.morning.head_two','en','M2-en','core'),
  ('core.morning.head_three','de','M3','core'), ('core.morning.head_many','de','M{n}','core'), ('core.open.head_more','de','Mehr','core'),
  ('core.morning.footer','de','FUSS','core'), ('core.morning.footer','en','FOOT','core'), ('core.open.ask','de','Womit?','core'), ('core.open.ask','en','What?','core'),
  ('core.open.btn_more_one','de','1 weitere','core'), ('core.open.btn_more','de','{n} weitere','core'), ('core.open.toast_gone','de','T:gone','core'),
  ('zz_mor.t','de','Text {n}','zz_mor'), ('zz_mor.t','en','Text {n}','zz_mor'), ('zz_mor.b','de','Knopf {n}','zz_mor'), ('zz_mor.b','en','Button {n}','zz_mor')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;

CREATE SCHEMA zz_mor;
DO $$ BEGIN EXECUTE format('ALTER SCHEMA zz_mor OWNER TO %I', (SELECT nspowner::regrole::text FROM pg_namespace WHERE nspname = 'core')); END $$;
-- due = heute dran; news = steht nur auf Nachfrage in der Liste; shown = der Eintrag existiert (false: gerade erledigt)
CREATE TABLE zz_mor.src (person_id text, key text, news boolean DEFAULT FALSE, due boolean DEFAULT TRUE, shown boolean DEFAULT TRUE, many boolean DEFAULT FALSE, ord serial);
CREATE FUNCTION zz_mor.fn_open_items(p jsonb) RETURNS jsonb LANGUAGE sql STABLE AS $f$
  SELECT COALESCE(jsonb_agg(jsonb_build_object('key', key, 'state', 'warn', 'icon', 'info', 'emoji', '🧪', 'name', 'N-' || key,
           'text', core.fn_ui_tpl('zz_mor.t', jsonb_build_object('n', key)), 'button', core.fn_ui_tpl('zz_mor.b', jsonb_build_object('n', key)))
         || CASE WHEN news THEN '{"news": true}'::jsonb ELSE '{}'::jsonb END
         || CASE WHEN key = p->>'reply_for' THEN jsonb_build_object('reply', CASE WHEN many
                THEN '[{"text":"eins","buttons":[]},{"text":"zwei","buttons":[]}]'::jsonb
                WHEN key LIKE 'aus%' THEN jsonb_build_object('text', 'Antwort ' || key, 'picture', '{"template": "list"}'::jsonb,
                       'buttons', jsonb_build_array(jsonb_build_array(jsonb_build_object('text', 'Aus', 'data', CASE key WHEN 'aus_alle' THEN 'cron_off:x' ELSE 'rem:off:x' END))))
                ELSE jsonb_build_object('text', 'Antwort ' || key, 'buttons', '[]'::jsonb) END) ELSE '{}'::jsonb END ORDER BY ord), '[]'::jsonb)
    FROM zz_mor.src WHERE person_id = p->>'person_id' AND shown AND key <> 'halb' AND (NOT news OR p->'news' ? key)
     AND CASE WHEN key = 'text_wirft' THEN 1 / (ord - ord) = 0 ELSE TRUE END;
$f$;
CREATE FUNCTION zz_mor.fn_morning_due(p jsonb) RETURNS jsonb LANGUAGE plpgsql AS $f$
DECLARE r record; v jsonb := '[]';
BEGIN
  FOR r IN SELECT * FROM zz_mor.src WHERE person_id = p->>'person_id' AND due ORDER BY ord LOOP
    IF r.key = 'wirft' THEN RAISE EXCEPTION 'kaputt'; END IF;
    IF r.key = 'halb' THEN v := v || '[{"source": "halb", "error": "Teil kaputt"}]'::jsonb; CONTINUE; END IF;
    IF core.fn_should_notify('zz_mor', r.person_id || ':' || r.key, interval '30 minutes') THEN
      v := v || jsonb_build_array(jsonb_build_object('key', r.key, 'latches', jsonb_build_array(jsonb_build_object('source', 'zz_mor', 'key', r.person_id || ':' || r.key))));
    END IF;
  END LOOP;
  RETURN v;
END; $f$;
CREATE FUNCTION pg_temp.fresh(VARIADIC p_keys text[]) RETURNS void LANGUAGE sql AS $f$
  DELETE FROM zz_mor.src; DELETE FROM core.notification_state; DELETE FROM core.proactive_budget; DELETE FROM agent.reminder_pause;
  DELETE FROM agent.ingress_buffer; DELETE FROM agent.thinking_lease; DELETE FROM agent.hitl_pending;
  INSERT INTO zz_mor.src (person_id, key) SELECT 'owner', k FROM unnest(p_keys) k WHERE k <> '';
$f$;
CREATE FUNCTION pg_temp.claim() RETURNS jsonb LANGUAGE sql AS $f$ SELECT core.fn_morning_claim('{}'::jsonb)->'items'; $f$;
CREATE FUNCTION pg_temp.done(p jsonb, p_sent boolean) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT core.fn_morning_done(jsonb_build_object('latches', p->'latches', 'sent', p_sent)); $f$;
CREATE FUNCTION pg_temp.tap(p_data text, p_chat text DEFAULT '111') RETURNS jsonb LANGUAGE sql AS $f$
  SELECT core.fn_dispatch_callback(jsonb_build_object('data', p_data, 'chat_id', p_chat, 'chat_type', 'private')); $f$;
CREATE FUNCTION pg_temp.traces() RETURNS bigint LANGUAGE sql AS $f$
  SELECT (SELECT count(*) FROM core.notification_state WHERE state = 'fired') + (SELECT count(*) FROM core.proactive_budget); $f$;

DO $$
DECLARE r jsonb; i jsonb; m jsonb; v_day text := to_char(core.fn_today(), 'YYYYMMDD');
BEGIN
  -- [1] leerer Tag: keine Nachricht, keine Spur
  PERFORM pg_temp.fresh('');
  IF pg_temp.claim() IS DISTINCT FROM '[]'::jsonb OR pg_temp.traces() <> 0 THEN RAISE EXCEPTION 'FAIL [1]: % / %', pg_temp.claim(), pg_temp.traces(); END IF;

  -- [2] eine Sache: direkt sie, mit Fusszeile; ein Budget-Platz
  PERFORM pg_temp.fresh('a');
  r := pg_temp.claim();
  IF jsonb_array_length(r) IS DISTINCT FROM 1 OR r->0->>'chat_id' IS DISTINCT FROM '111' OR r->0->'message'->>'text' IS DISTINCT FROM E'Antwort a\n\nFUSS' THEN RAISE EXCEPTION 'FAIL [2]: %', r; END IF;
  IF (SELECT count(*) FROM core.proactive_budget WHERE person_id = 'owner') <> 1 THEN RAISE EXCEPTION 'FAIL [2 Budget]'; END IF;
  -- zweiter Lauf waehrend des Sendens und nach dem Festschreiben: nichts, auch nicht fuer eine neue Sache am selben Tag
  IF pg_temp.claim() IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [2 zweiter Lauf]'; END IF;
  PERFORM pg_temp.done(r->0, true);
  INSERT INTO zz_mor.src (person_id, key) VALUES ('owner', 'spaeter');
  IF pg_temp.claim() IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [2 zweite Nachricht am Tag]'; END IF;

  -- [2b] traegt sie selbst einen Abschalt-Knopf (Haushalt oder Person), entfaellt die Fusszeile; das Bild geht mit
  FOR m IN SELECT to_jsonb(k) FROM unnest(ARRAY['aus_alle', 'aus_ich']) k LOOP
    PERFORM pg_temp.fresh(m #>> '{}');
    r := pg_temp.claim();
    IF r->0->'message'->>'text' IS DISTINCT FROM 'Antwort ' || (m #>> '{}') OR r->0->'message'->'picture'->>'template' IS DISTINCT FROM 'list' THEN RAISE EXCEPTION 'FAIL [2b]: %', r; END IF;
  END LOOP;

  -- [3] zwei Sachen: gemeinsame Nachricht, Knoepfe open:m:, Fusszeile; Dringendes und nicht Faelliges fehlt
  PERFORM pg_temp.fresh('a', 'b', 'nicht_dran');
  UPDATE zz_mor.src SET due = false WHERE key = 'nicht_dran';
  i := pg_temp.claim()->0;
  IF i->'message'->>'text' IS DISTINCT FROM E'M2\n\n🧪 N-a: Text a\n\n🧪 N-b: Text b\n\nWomit?\n\nFUSS' OR i->'message'->'parts'->0->>'b' IS DISTINCT FROM 'true'
     OR i->'message'->'buttons' IS DISTINCT FROM '[[{"text":"Knopf a","data":"open:m:a"}],[{"text":"Knopf b","data":"open:m:b"}]]'::jsonb THEN RAISE EXCEPTION 'FAIL [3]: %', i; END IF;

  -- [4] Senden gescheitert: heute kein zweiter Versuch (kam sie trotz Zeitlimit an, wiederholte sie sich sonst alle 15 Minuten); am naechsten Tag alles wieder
  PERFORM pg_temp.done(i, false);
  IF pg_temp.claim() IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [4 am selben Tag]'; END IF;
  IF (SELECT count(*) FROM core.notification_state WHERE state = 'fired') <> 1 THEN RAISE EXCEPTION 'FAIL [4 Merker]: %', (SELECT jsonb_agg(source || ' ' || key) FROM core.notification_state WHERE state = 'fired'); END IF;
  DELETE FROM core.notification_state WHERE source = 'morning';
  IF pg_temp.claim()->0->'message' IS DISTINCT FROM i->'message' THEN RAISE EXCEPTION 'FAIL [4]'; END IF;
  -- [5] Lauf gestorben: nach der Frist wieder, vorher nicht
  IF pg_temp.claim() IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [5 vor der Frist]'; END IF;
  UPDATE core.notification_state SET expires_at = now() - interval '1 second' WHERE state = 'fired';
  IF pg_temp.claim()->0->'message' IS DISTINCT FROM i->'message' THEN RAISE EXCEPTION 'FAIL [5 nach der Frist]'; END IF;

  -- [6] Pause, Fenster
  PERFORM pg_temp.fresh('a');
  INSERT INTO agent.reminder_pause (person_id, until_date) VALUES ('owner', core.fn_today());
  IF pg_temp.claim() IS DISTINCT FROM '[]'::jsonb OR pg_temp.traces() <> 0 THEN RAISE EXCEPTION 'FAIL [6 Pause]'; END IF;
  DELETE FROM agent.reminder_pause;
  UPDATE core.config SET value = CASE WHEN extract(hour FROM now()) < 12 THEN '22' ELSE '0' END WHERE category = 'general' AND key = 'reminders_from';
  UPDATE core.config SET value = CASE WHEN extract(hour FROM now()) < 12 THEN '23' ELSE '1' END WHERE category = 'general' AND key = 'reminders_until';
  IF pg_temp.claim() IS DISTINCT FROM '[]'::jsonb OR pg_temp.traces() <> 0 THEN RAISE EXCEPTION 'FAIL [6 Fenster]'; END IF;
  UPDATE core.config SET value = CASE key WHEN 'reminders_from' THEN '0' ELSE '24' END WHERE category = 'general' AND key IN ('reminders_from', 'reminders_until');

  -- [7] Ruhe: Nachricht vor 29 Minuten haelt sie auf, vor 31 nicht; ein Knopf-Tipp zaehlt wie eine Nachricht
  PERFORM agent.fn_record_ingress_message('{"exec_id":"x1","update":{"update_id":910001,"message":{"message_id":1,"chat":{"id":111},"from":{"id":111},"text":"/open"}}}');
  UPDATE agent.ingress_buffer SET registered_at = now() - interval '29 minutes';
  IF pg_temp.claim() IS DISTINCT FROM '[]'::jsonb OR pg_temp.traces() <> 0 THEN RAISE EXCEPTION 'FAIL [7 29 Minuten]'; END IF;
  UPDATE agent.ingress_buffer SET registered_at = now() - interval '31 minutes';
  PERFORM agent.fn_record_ingress_message('{"exec_id":"x2","update":{"update_id":910002,"callback_query":{"id":"9","data":"open:a","from":{"id":111},"message":{"message_id":7,"chat":{"id":111}}}}}');
  IF NOT EXISTS (SELECT 1 FROM agent.ingress_buffer WHERE update_id = 910001) THEN RAISE EXCEPTION 'FAIL [7] die Zeile von vor 31 Minuten ist weg'; END IF;
  IF pg_temp.claim() IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [7 Tipp]'; END IF;
  UPDATE agent.ingress_buffer SET registered_at = now() - interval '31 minutes';
  INSERT INTO agent.thinking_lease (execution_id, chat_id, opened_at, expires_at) VALUES ('zz', 111, now() - interval '40 minutes', now() + interval '5 minutes');
  IF pg_temp.claim() IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [7 laufende Antwort]'; END IF;
  DELETE FROM agent.thinking_lease;
  -- dasselbe im Eingang des Kerns: eine frische Zeile und eine alte, die noch wartet, halten auf; eine liegen gebliebene und eine alte erledigte nicht
  PERFORM agent.fn_record_update('{"update":{"update_id":910003,"callback_query":{"id":"9","data":"open:a","from":{"id":111},"message":{"message_id":8,"chat":{"id":111,"type":"private"}}}}}');
  UPDATE agent.tg_updates SET state = 'done', payload = NULL, lead_id = update_id, finished_at = now();
  IF pg_temp.claim() IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [7 Kern, Tipp]'; END IF;
  UPDATE agent.tg_updates SET received_at = now() - interval '31 minutes', state = 'new', payload = '{}', finished_at = NULL;
  IF pg_temp.claim() IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [7 Kern, wartet noch]'; END IF;
  UPDATE agent.tg_updates SET received_at = now() - interval '3 days';
  IF NOT core.fn_chat_quiet(111) THEN RAISE EXCEPTION 'FAIL [7 Kern, liegen geblieben]'; END IF;
  UPDATE agent.tg_updates SET state = 'done', payload = NULL, finished_at = now();
  INSERT INTO agent.hitl_pending (chat_id, execution_id, opened_at, expires_at) VALUES (111, 'zz', now() - interval '40 minutes', now() + interval '5 minutes');
  IF pg_temp.claim() IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [7 offene Karte]'; END IF;
  DELETE FROM agent.hitl_pending;
  IF jsonb_array_length(pg_temp.claim()) IS DISTINCT FROM 1 THEN RAISE EXCEPTION 'FAIL [7 31 Minuten]'; END IF;

  -- [8] vier Sachen, die vierte eine Neuigkeit: Blaettern erreicht sie; jeder Knopf oeffnet seine Sache, die Knoepfe bleiben
  PERFORM pg_temp.fresh('a', 'b', 'c', 'd');
  UPDATE zz_mor.src SET news = true WHERE key IN ('b', 'd');
  i := pg_temp.claim()->0;
  IF i->'message'->>'text' NOT LIKE E'M4\n%' OR i->'message'->'buttons'->3->0->>'data' IS DISTINCT FROM 'open:m:more:' || v_day || ':3'
     OR i->'message'->'buttons'->3->0->>'text' IS DISTINCT FROM '1 weitere' THEN RAISE EXCEPTION 'FAIL [8]: %', i; END IF;
  PERFORM pg_temp.done(i, true);
  IF jsonb_array_length(core.fn_open_items('owner')->'items') IS DISTINCT FROM 2 THEN RAISE EXCEPTION 'FAIL [8] Neuigkeit in der Liste Offen: %', core.fn_open_items('owner'); END IF;
  m := pg_temp.tap('open:m:more:' || v_day || ':3');
  IF m->'reply'->>'text' NOT LIKE E'Mehr\n\n🧪 N-d: Text d%' OR m->'reply'->'buttons'->0->0->>'data' IS DISTINCT FROM 'open:m:d' OR m->'edit'->>'mode' IS DISTINCT FROM 'keep' THEN RAISE EXCEPTION 'FAIL [8 weitere]: %', m; END IF;
  FOR i IN SELECT to_jsonb(k) FROM unnest(ARRAY['b', 'a', 'd', 'c']) k LOOP
    m := pg_temp.tap('open:m:' || (i #>> '{}'));
    IF m->'reply'->>'text' IS DISTINCT FROM 'Antwort ' || (i #>> '{}') OR m->'edit'->>'mode' IS DISTINCT FROM 'keep' THEN RAISE EXCEPTION 'FAIL [8 Tipp %]: %', i, m; END IF;
  END LOOP;
  UPDATE zz_mor.src SET shown = false WHERE key = 'a';
  IF pg_temp.tap('open:m:a')->>'toast' IS DISTINCT FROM 'T:gone' THEN RAISE EXCEPTION 'FAIL [8 erledigt]'; END IF;

  -- [9] faellig, aber ohne Eintrag: weder gesagt noch gemerkt
  PERFORM pg_temp.fresh('a');
  UPDATE zz_mor.src SET shown = false;
  IF pg_temp.claim() IS DISTINCT FROM '[]'::jsonb OR pg_temp.traces() <> 0 THEN RAISE EXCEPTION 'FAIL [9]: %', pg_temp.traces(); END IF;

  -- [10] eine Sache mit mehreren Nachrichten: die Zeile mit Knopf, nicht alle auf einmal
  PERFORM pg_temp.fresh('a');
  UPDATE zz_mor.src SET many = true;
  i := pg_temp.claim()->0;
  IF i->'message'->>'text' IS DISTINCT FROM E'M1\n\n🧪 N-a: Text a\n\nFUSS' OR i->'message'->'buttons'->0->0->>'data' IS DISTINCT FROM 'open:m:a' THEN RAISE EXCEPTION 'FAIL [10]: %', i; END IF;

  -- [11] zwei Personen, zwei Sprachen, jede nur ihres
  PERFORM pg_temp.fresh('a', 'b');
  INSERT INTO zz_mor.src (person_id, key) VALUES ('partner', 'p1'), ('partner', 'p2');
  r := pg_temp.claim();
  IF jsonb_array_length(r) IS DISTINCT FROM 2 OR r->0->'message'->>'text' NOT LIKE 'M2%N-a%N-b%FUSS' OR r->1->>'chat_id' IS DISTINCT FROM '222'
     OR r->1->'message'->>'text' NOT LIKE 'M2-en%N-p1%N-p2%FOOT' THEN RAISE EXCEPTION 'FAIL [11]: %', r; END IF;

  -- [12] eine Quelle wirft: die uebrigen Sachen gehen raus, die Stoerung steht nur im ersten Lauf des Tages (sonst Alarm alle 15 Minuten)
  PERFORM pg_temp.fresh('');
  INSERT INTO zz_mor.src (person_id, key) VALUES ('owner', 'wirft'), ('partner', 'p1');
  r := core.fn_morning_claim('{}'::jsonb);
  IF jsonb_array_length(r->'items') IS DISTINCT FROM 1 OR r->'errors' IS DISTINCT FROM '["zz_mor.fn_morning_due: kaputt"]'::jsonb THEN RAISE EXCEPTION 'FAIL [12]: %', r; END IF;
  IF core.fn_morning_claim('{}'::jsonb)->'errors' IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [12 zweiter Lauf]'; END IF;
  -- [12b] eine Quelle nennt eine Teil-Stoerung: ihre uebrigen Sachen gehen raus, die Stoerung steht einmal da
  PERFORM pg_temp.fresh('a', 'halb');
  r := core.fn_morning_claim('{}'::jsonb);
  IF r->'items'->0->'message'->>'text' IS DISTINCT FROM E'Antwort a\n\nFUSS' OR r->'errors' IS DISTINCT FROM '["zz_mor.fn_morning_due (halb): Teil kaputt"]'::jsonb THEN RAISE EXCEPTION 'FAIL [12b]: %', r; END IF;
  -- [13] die Quelle der Texte wirft: nichts geht still verloren
  PERFORM pg_temp.fresh('a', 'text_wirft');
  r := core.fn_morning_claim('{}'::jsonb);
  IF r->'items' IS DISTINCT FROM '[]'::jsonb OR r->'errors' IS DISTINCT FROM '["core.fn_open_items: incomplete"]'::jsonb THEN RAISE EXCEPTION 'FAIL [13]: %', r; END IF;
  IF core.fn_morning_claim('{}'::jsonb)->'errors' IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [13 zweiter Lauf]'; END IF;

  -- [14] die Beratung wirft (Einstellung unmoeglich): die Einrichtung kommt trotzdem und behaelt ihren Merker
  PERFORM pg_temp.fresh('');
  INSERT INTO agent.guide_onboarding_state (section_key, ord, label, status, status_changed_at) VALUES ('household', 1, 'Haushalt', 'unknown', now() - interval '5 days')
  ON CONFLICT (section_key) DO UPDATE SET status = 'unknown', status_changed_at = excluded.status_changed_at;
  INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled) VALUES ('onboarding_nudge', 'core', 'person', TRUE), ('advisor_resume', 'core', 'person', TRUE)
  ON CONFLICT (cron_key) DO UPDATE SET scope = 'person', default_enabled = TRUE;
  INSERT INTO core.config (package, category, key, value) VALUES ('core', 'cron_enable', 'onboarding_nudge', 'true'), ('core', 'cron_enable', 'advisor_resume', 'true')
  ON CONFLICT (category, key) DO UPDATE SET value = 'true';
  INSERT INTO core.config (package, category, key, value) VALUES ('core', 'advisor', 'resume_first_days', '14'), ('core', 'advisor', 'resume_last_days', '4')
  ON CONFLICT (category, key) DO UPDATE SET value = excluded.value;
  r := core.fn_morning_claim('{"order": ["core:household"]}'::jsonb);
  IF COALESCE(r->'items'->0->>'key', '') NOT LIKE 'setup:core:%' OR r->'errors'->>0 NOT LIKE '%config_invalid%' THEN RAISE EXCEPTION 'FAIL [14]: %', r; END IF;
  IF NOT EXISTS (SELECT 1 FROM core.notification_state WHERE source = 'onboarding_nudge' AND state = 'fired') THEN RAISE EXCEPTION 'FAIL [14] Merker der Einrichtung fehlt: % %', r, (SELECT jsonb_agg(to_jsonb(n)) FROM core.notification_state n); END IF;

  -- [15] ein nachgebauter Knopf zeigt niemandem ausser dem Owner den angefangenen Plan des Haushalts
  UPDATE agent.guide_onboarding_state SET status = 'completed';
  INSERT INTO core.advisors (domain, plan_context, review_fn, package) VALUES ('zzplan', 'zz_plan_ctx', 'zz_mor.fn_x', 'zz_mor');
  INSERT INTO agent.advisor_plans (domain, plan_name, status, interview_state) VALUES ('zzplan', 'Entwurf', 'draft', '{}');
  IF jsonb_array_length(core.fn_open_items('owner', 'plan:zzplan', ARRAY['plan:zzplan'])->'items') IS DISTINCT FROM 1 THEN RAISE EXCEPTION 'FAIL [15 Owner]: %', core.fn_open_items('owner', 'plan:zzplan', ARRAY['plan:zzplan']); END IF;
  IF pg_temp.tap('open:m:plan:zzplan', '222')->'reply' IS NOT NULL OR core.fn_open_items('partner', 'plan:zzplan', ARRAY['plan:zzplan'])->'items' IS DISTINCT FROM '[]'::jsonb THEN
    RAISE EXCEPTION 'FAIL [15 Mitglied]'; END IF;
  RAISE NOTICE 'PASS test_fn_morning_claim';
END $$;
ROLLBACK;
