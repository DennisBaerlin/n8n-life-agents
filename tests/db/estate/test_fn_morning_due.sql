-- tests/db/estate/test_fn_morning_due.sql
-- estate.fn_morning_due ueber core.fn_morning_claim: fehlende Vorsorge-Dokumente stehen einmal in der Morgen-Nachricht des Owners, mit ihrer Zahl;
-- der Knopf nennt sie je Person, solange sie fehlen; lange nicht Bestaetigtes hat den allgemeinen Satz. Werte erfunden.
BEGIN;
DELETE FROM agent.chat_prompts; DELETE FROM agent.ingress_buffer; DELETE FROM agent.advisor_plans; DELETE FROM agent.advisor_accepted_alerts;
DELETE FROM core.notification_state; DELETE FROM core.proactive_budget; DELETE FROM core.advisors; DELETE FROM estate.cases;
UPDATE agent.guide_onboarding_state SET status = 'completed', status_changed_at = now() - interval '90 days';
INSERT INTO core.package_registry (package, status) VALUES ('core', 'active'), ('estate', 'active') ON CONFLICT (package) DO UPDATE SET status = 'active';
UPDATE core.package_registry SET status = 'inactive' WHERE package NOT IN ('core', 'estate');
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'x', NULL, 'lazy', 'x', jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','erika','first_name','Erika','last_name','Muster','role','owner','birth_date','1980-05-20','telegram_user_id',111,'language','de'),
    jsonb_build_object('person_id','hans','first_name','Hans','last_name','Muster','role','partner','birth_date','1980-05-20','telegram_user_id',222,'language','de')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.config (package, category, key, value) VALUES
  ('estate', 'cron_enable', 'review_register', 'true'), ('core', 'cron_enable', 'plan_rollout', 'false'), ('core', 'cron_enable', 'drift_check', 'false'),
  ('estate', 'advisor', 'estate_review_days', '365'), ('core', 'advisor', 'accepted_alert_grace_days', '7'),
  ('core', 'general', 'reminders_from', '0'), ('core', 'general', 'reminders_until', '24'), ('core', 'general', 'morning_quiet_minutes', '30'),
  ('core', 'general', 'morning_retry_minutes', '30'), ('core', 'general', 'morning_note_quiet_days', '7'),
  ('core', 'general', 'proactive_daily_max', '2'), ('core', 'general', 'proactive_age_days', '3')
ON CONFLICT (category, key) DO UPDATE SET package = excluded.package, value = excluded.value;
INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled) VALUES ('review_register', 'estate', 'household', TRUE)
ON CONFLICT (cron_key) DO UPDATE SET package = excluded.package, scope = excluded.scope;
INSERT INTO core.advisors (domain, plan_context, review_fn, advisor_agent, package, own_review_cron)
VALUES ('estate', 'estate_overview', 'estate.fn_advisor_review', 'agent.estate_advisor', 'estate', TRUE);
INSERT INTO core.ui_texts (key, lang, text, package) VALUES
  ('estate.advisor.review_intro', 'de', 'T:kopf', 'estate'), ('estate.advisor.directive_gaps', 'de', '{name}: {count}', 'estate'),
  ('estate.advisor.directive_gaps_essential', 'de', '{name}: {count}', 'estate'), ('estate.advisor.review_stale', 'de', 'Alt {name}', 'estate'),
  ('core.reminders.btn_off', 'de', 'T:aus', 'core')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
DELETE FROM estate.onboarding_state;
INSERT INTO estate.onboarding_state (section_key, ord, label, status) VALUES ('documents', 1, 'Dokumente', 'completed');

CREATE FUNCTION pg_temp.item(p_key text, p_pid text DEFAULT 'erika') RETURNS jsonb LANGUAGE sql AS $f$
  SELECT e FROM jsonb_array_elements(core.fn_open_items(p_pid, p_key, ARRAY[p_key])->'items') e WHERE e->>'key' = p_key; $f$;

DO $$
DECLARE r jsonb; i jsonb; n int; k text := 'care:' || to_char(core.fn_today(), 'YYYYMMDD');
BEGIN
  n := (SELECT count(*) FROM estate.v_directive_gaps);
  IF n < 2 THEN RAISE EXCEPTION 'FAIL [Ausgangslage]: % Luecken', n; END IF;
  -- [1] Partner nie; der Owner bekommt eine Sache mit der Zahl der Dokumente, als einzige direkt
  IF estate.fn_morning_due('{"person_id": "hans", "chat_id": "222", "role": "partner"}') IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [1 Partner]'; END IF;
  r := core.fn_morning_claim('{}'::jsonb);
  i := r->'items'->0;
  IF r->'errors' IS DISTINCT FROM '[]'::jsonb OR jsonb_array_length(r->'items') <> 1 OR i->>'key' IS DISTINCT FROM k OR i->>'person_id' <> 'erika'
     OR i->'message'->>'text' NOT LIKE E'T:kopf\n\n%Erika%' OR i->'message'->>'text' NOT LIKE '%Hans%'
     OR i->'message'->'buttons' IS DISTINCT FROM '[[{"text": "T:aus", "data": "cron_off:review_register"}]]'::jsonb THEN RAISE EXCEPTION 'FAIL [1]: %', r; END IF;
  IF pg_temp.item(k)->'text' IS DISTINCT FROM core.fn_ui_tpl('estate.open.care_docs', jsonb_build_object('n', n)) THEN RAISE EXCEPTION 'FAIL [1 Zahl]: %', pg_temp.item(k); END IF;
  IF pg_temp.item(k, 'hans') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [1 fremder Knopf]'; END IF;
  PERFORM core.fn_morning_done(jsonb_build_object('latches', i->'latches', 'sent', true));

  -- [2] am naechsten Tag nichts Neues; dann ein lange nicht bestaetigtes Register: allgemeiner Satz
  UPDATE core.notification_state SET last_fired_at = last_fired_at - interval '1 day';
  DELETE FROM core.notification_state WHERE key LIKE 'day:%' OR source = 'morning';
  IF core.fn_morning_claim('{}'::jsonb)->'items' IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [2 noch einmal]'; END IF;
  DELETE FROM core.notification_state WHERE key LIKE 'day:%' OR source = 'morning';
  INSERT INTO estate.person_records (person_id, last_reviewed_at) VALUES ('erika', now() - interval '400 days')
  ON CONFLICT (person_id) DO UPDATE SET last_reviewed_at = excluded.last_reviewed_at;
  r := core.fn_morning_claim('{}'::jsonb);
  IF r->'items'->0->'message'->>'text' NOT LIKE '%Alt Erika%' OR r->'items'->0->'message'->>'text' LIKE '%Hans%'
     OR pg_temp.item(k)->'text'->>'value' IS DISTINCT FROM 'estate.open.care_other' THEN RAISE EXCEPTION 'FAIL [2]: %', r; END IF;

  -- [3] Schalter aus
  DELETE FROM core.notification_state;
  UPDATE core.config SET value = 'false' WHERE category = 'cron_enable' AND key = 'review_register';
  IF estate.fn_morning_due('{"person_id": "erika", "chat_id": "111", "role": "owner"}') IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [3]'; END IF;
  RAISE NOTICE 'PASS test_fn_morning_due (estate)';
END $$;
ROLLBACK;
