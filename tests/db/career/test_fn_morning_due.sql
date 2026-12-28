-- tests/db/career/test_fn_morning_due.sql
-- Stellen in der Morgen-Nachricht: career.fn_morning_due (reservieren), career.fn_open_items (Zeile und Liste jobs:<tag>) und die Knoepfe
-- job:up|down:<id>:<tag>:<ab>, job:more. Werte erfunden, BEGIN..ROLLBACK.
BEGIN;
DELETE FROM core.notification_state; DELETE FROM career.job_matches; DELETE FROM agent.reminder_prefs;
UPDATE core.package_registry SET status = 'inactive' WHERE package NOT IN ('core', 'career');
INSERT INTO core.package_registry (package, version, status) VALUES ('career', '0.1.0', 'active') ON CONFLICT (package) DO UPDATE SET status = 'active';
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'note', NULL, 'lazy', 'x', jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','owner','first_name','Erika','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',111,'language','de'),
    jsonb_build_object('person_id','partner','first_name','Hans','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',222,'language','de')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.config (package, category, key, value) VALUES ('career','cron_enable','score_jobs','true'), ('career','career','job_offer_days','14'), ('core','general','morning_retry_minutes','30')
ON CONFLICT (category, key) DO UPDATE SET value = excluded.value;
INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled, mandatory) VALUES ('score_jobs','career','person',FALSE,FALSE)
ON CONFLICT (cron_key) DO UPDATE SET scope = 'person', default_enabled = FALSE;
INSERT INTO agent.reminder_prefs (person_id, cron_key, enabled) VALUES ('owner','score_jobs',TRUE);
INSERT INTO core.callback_handlers (prefix, handler_fn, package, member_permeable) VALUES ('job','career.fn_handle_job_feedback','career',TRUE)
ON CONFLICT (prefix) DO UPDATE SET handler_fn = excluded.handler_fn, member_permeable = TRUE;
INSERT INTO core.ui_texts (key, lang, text, package) VALUES
  ('career.jobs.head','de','{n} neue Stellen','career'), ('career.jobs.head_one','de','Eine neue Stelle','career'), ('career.jobs.link','de','Zur Anzeige','career'), ('career.jobs.stretch','de','Passt nicht ganz','career'),
  ('career.jobs.hint','de','HINT','career'), ('career.jobs.btn_up','de','Nr. {nr} hoch','career'), ('career.jobs.btn_down','de','Nr. {nr} runter','career'),
  ('career.jobs.btn_more','de','{n} weitere','career'), ('career.jobcard.btn_off','de','AUS','career')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;

CREATE FUNCTION pg_temp.job(p_title text, p_score int, p_offer boolean DEFAULT TRUE, p_seren boolean DEFAULT FALSE, p_pid text DEFAULT 'owner') RETURNS bigint LANGUAGE sql AS $f$
  SELECT (career.fn_record_job_match(jsonb_build_object('person_id', p_pid, 'source', 'adzuna', 'external_id', p_title, 'title', p_title, 'employer', 'Beispiel GmbH', 'location', 'Musterstadt',
    'url', 'https://example.org/' || p_title, 'score', p_score, 'score_reasoning', 'Grund ' || p_title || '.', 'is_serendipity', p_seren, 'to_offer', p_offer))->>'job_match_id')::bigint; $f$;
CREATE FUNCTION pg_temp.due(p_pid text) RETURNS jsonb LANGUAGE sql AS $f$ SELECT career.fn_morning_due(jsonb_build_object('person_id', p_pid, 'role', p_pid)); $f$;
CREATE FUNCTION pg_temp.item(p_pid text, p_key text) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT career.fn_open_items(jsonb_build_object('person_id', p_pid, 'role', p_pid, 'news', jsonb_build_array(p_key), 'reply_for', p_key))->0; $f$;
CREATE FUNCTION pg_temp.tap(p_data text, p_chat text DEFAULT '111') RETURNS jsonb LANGUAGE sql AS $f$
  SELECT core.fn_dispatch_callback(jsonb_build_object('data', p_data, 'chat_id', p_chat, 'chat_type', 'private')); $f$;

DO $t$
DECLARE v jsonb; r jsonb; d text := to_char(core.fn_today(), 'YYYYMMDD'); a bigint; b bigint; c bigint; e bigint; ids text; s bigint[];
BEGIN
  -- [1] nur vorgesehene Treffer, nur fuer die Person, die es eingeschaltet hat
  a := pg_temp.job('Alpha', 4); b := pg_temp.job('Beta', 3); c := pg_temp.job('Gamma', 2, true, true); e := pg_temp.job('Delta', 1, false);
  PERFORM pg_temp.job('Fremd', 4, true, false, 'partner');
  IF pg_temp.due('partner') <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [1a] ohne Einschalten'; END IF;
  v := pg_temp.due('owner');
  IF jsonb_array_length(v) <> 1 OR v->0->>'key' <> 'jobs:' || d OR jsonb_array_length(v->0->'latches') <> 3 THEN RAISE EXCEPTION 'FAIL [1b] %', v; END IF;
  IF pg_temp.due('owner') <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [1c] zweimal'; END IF;

  -- [2] die Zeile nennt drei, die Liste steht nach Eignung, der Ausreisser zuletzt; fremder Tag und fremde Person sehen nichts
  v := pg_temp.item('owner', 'jobs:' || d);
  IF (v->'text'->'params'->>'n')::int <> 3 OR COALESCE(v->'reply'->>'text', '') NOT LIKE '%1. Alpha, Beispiel GmbH, Musterstadt%Grund Alpha.%2. Beta%3. Gamma%Passt nicht ganz%HINT' OR v->'reply'->>'text' LIKE '%Delta%' THEN
    RAISE EXCEPTION 'FAIL [2a] %', v; END IF;
  ids := d || ':0';
  IF jsonb_path_query_array(v, '$.reply.buttons[*][*].data') <> jsonb_build_array('job:up:' || a || ':' || ids, 'job:down:' || a || ':' || ids, 'job:up:' || b || ':' || ids, 'job:down:' || b || ':' || ids,
      'job:up:' || c || ':' || ids, 'job:down:' || c || ':' || ids, 'rem:off:score_jobs') THEN RAISE EXCEPTION 'FAIL [2b] %', v->'reply'->'buttons'; END IF;
  IF NOT v->'reply'->'parts' @> '[{"t": "Zur Anzeige", "u": "https://example.org/Alpha"}]'::jsonb THEN RAISE EXCEPTION 'FAIL [2c] %', v->'reply'->'parts'; END IF;
  IF pg_temp.item('partner', 'jobs:' || d) IS NOT NULL OR pg_temp.item('owner', 'jobs:20200101') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [2d]'; END IF;

  -- [3] ein Tipp nimmt nur seine Reihe weg, die Nummern bleiben; danach die naechste; erneuter Tipp auf eine erledigte Reihe stellt den Stand her
  r := pg_temp.tap('job:up:' || b || ':' || ids);
  IF (r->>'ok')::boolean IS NOT TRUE OR r->'edit'->>'mode' <> 'rows' OR jsonb_path_query_array(r, '$.edit.buttons[*][*].text') <> '["Nr. 1 hoch", "Nr. 1 runter", "Nr. 3 hoch", "Nr. 3 runter", "AUS"]'::jsonb
     OR (SELECT status FROM career.job_matches WHERE id = b) <> 'interested' THEN RAISE EXCEPTION 'FAIL [3a] %', r; END IF;
  r := pg_temp.tap('job:down:' || a || ':' || ids); r := pg_temp.tap('job:down:' || c || ':' || ids);
  IF jsonb_path_query_array(r, '$.edit.buttons[*][*].data') <> '["rem:off:score_jobs"]'::jsonb THEN RAISE EXCEPTION 'FAIL [3b] %', r; END IF;
  -- fremder Tipp aendert nichts; der alte Knopf der Einzel-Karte geht weiter
  r := pg_temp.tap('job:up:' || a || ':' || ids, '222');
  IF (r->>'ok')::boolean IS NOT FALSE OR r ? 'edit' OR (SELECT status FROM career.job_matches WHERE id = a) <> 'dismissed' THEN RAISE EXCEPTION 'FAIL [3c] %', r; END IF;
  r := pg_temp.tap('job:up:' || a);
  IF (r->>'ok')::boolean IS NOT TRUE OR r ? 'edit' THEN RAISE EXCEPTION 'FAIL [3d] %', r; END IF;

  -- [4] scheitert das Senden, kommen sie am naechsten Tag wieder; zu alte Anzeigen nie
  PERFORM pg_temp.job('Neu', 3); a := pg_temp.job('Alt', 4);
  UPDATE career.job_matches SET created_at = now() - interval '15 days' WHERE id = a;
  v := pg_temp.due('owner');
  IF jsonb_array_length(v->0->'latches') <> 1 THEN RAISE EXCEPTION 'FAIL [4a] %', v; END IF;
  PERFORM core.fn_morning_done(jsonb_build_object('latches', v->0->'latches', 'sent', false));
  IF jsonb_array_length(pg_temp.due('owner')->0->'latches') <> 1 THEN RAISE EXCEPTION 'FAIL [4b] verloren'; END IF;

  -- [5] sieben auf einmal: drei, dann „4 weitere“, dann „1 weitere“, dann die letzte
  DELETE FROM career.job_matches; DELETE FROM core.notification_state;
  FOR i IN 1..7 LOOP PERFORM pg_temp.job('S' || i, 3); END LOOP;
  PERFORM pg_temp.due('owner');
  v := pg_temp.item('owner', 'jobs:' || d)->'reply';
  IF v->'buttons'->3->0->>'text' <> '4 weitere' OR v->'buttons'->3->0->>'data' <> 'job:more:' || d || ':3' OR jsonb_array_length(v->'buttons') <> 5 THEN RAISE EXCEPTION 'FAIL [5a] %', v->'buttons'; END IF;
  r := pg_temp.tap('job:more:' || d || ':3');
  IF r->'edit'->>'mode' <> 'keep' OR COALESCE(r->'reply'->>'text', '') NOT LIKE '%1. S4%3. S6%' OR r->'reply'->'buttons'->3->0->>'text' <> '1 weitere' THEN RAISE EXCEPTION 'FAIL [5b] %', r; END IF;
  r := pg_temp.tap('job:more:' || d || ':6');
  IF COALESCE(r->'reply'->>'text', '') NOT LIKE '%1. S7%' OR jsonb_array_length(r->'reply'->'buttons') <> 2 THEN RAISE EXCEPTION 'FAIL [5c] %', r; END IF;
  IF (pg_temp.tap('job:more:' || d || ':9')->>'ok')::boolean OR (pg_temp.tap('job:more:x:9')->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL [5d]'; END IF;
  -- ein Tipp auf der ersten Seite laesst „weitere“ stehen; ist die Seite ganz bewertet, oeffnet die Morgen-Nachricht die naechste
  SELECT array_agg(id ORDER BY id) INTO s FROM career.job_matches;
  r := pg_temp.tap('job:up:' || s[1] || ':' || d || ':0');
  IF jsonb_path_query_array(r, '$.edit.buttons[*][*].text') <> '["Nr. 2 hoch", "Nr. 2 runter", "Nr. 3 hoch", "Nr. 3 runter", "4 weitere", "AUS"]'::jsonb THEN RAISE EXCEPTION 'FAIL [5e] %', r; END IF;
  PERFORM pg_temp.tap('job:up:' || s[2] || ':' || d || ':0'), pg_temp.tap('job:up:' || s[3] || ':' || d || ':0');
  v := pg_temp.item('owner', 'jobs:' || d);
  IF (v->'text'->'params'->>'n')::int <> 4 OR COALESCE(v->'reply'->>'text', '') NOT LIKE '4 neue%1. S4%' OR v->'reply'->'buttons'->0->0->>'data' <> 'job:up:' || s[4] || ':' || d || ':3' THEN RAISE EXCEPTION 'FAIL [5f] %', v; END IF;

  -- [6] abgeschaltet: auch der spaete Tipp auf die Morgen-Nachricht zeigt nichts mehr
  UPDATE agent.reminder_prefs SET enabled = false;
  IF pg_temp.due('owner') <> '[]'::jsonb OR pg_temp.item('owner', 'jobs:' || d) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [6]'; END IF;
  RAISE NOTICE 'PASS test_fn_morning_due (career)';
END $t$;
ROLLBACK;
