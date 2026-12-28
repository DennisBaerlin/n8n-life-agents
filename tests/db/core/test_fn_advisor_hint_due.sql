-- tests/db/core/test_fn_advisor_hint_due.sql
-- Plan-Hinweise in der Morgen-Nachricht: hoechstens eine Auswertung am Tag, eine Sache je Berater mit hoechstens fuenf Punkten, derselbe Punkt
-- fruehestens nach sieben Tagen wieder (auch wenn er zwischendurch weg war), gescheitertes Senden verliert nichts; der Knopf zeigt spaeter
-- genau die Punkte dieses Morgens, soweit sie noch gelten. Werte erfunden.
BEGIN;
DELETE FROM agent.chat_prompts; DELETE FROM agent.advisor_plans; DELETE FROM agent.advisor_accepted_alerts; DELETE FROM agent.ingress_buffer;
DELETE FROM agent.handoff_tasks; DELETE FROM core.proactive_budget; DELETE FROM core.notification_state; DELETE FROM core.advisors;
UPDATE agent.guide_onboarding_state SET status = 'completed', status_changed_at = now() - interval '90 days';
UPDATE core.package_registry SET status = 'inactive' WHERE package <> 'core';
INSERT INTO core.package_registry (package, version, status) VALUES ('core', '0.1.0', 'active') ON CONFLICT (package) DO UPDATE SET status = 'active';
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'x', NULL, 'lazy', 'x', jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
  jsonb_build_object('person_id', 'erika', 'first_name', 'Erika', 'last_name', 'M', 'role', 'owner', 'birth_date', '1980-05-20', 'telegram_user_id', 111, 'language', 'de'),
  jsonb_build_object('person_id', 'hans', 'first_name', 'Hans', 'last_name', 'M', 'role', 'partner', 'birth_date', '1985-06-21', 'telegram_user_id', 222, 'language', 'de')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.config (package, category, key, value) VALUES
  ('core', 'cron_enable', 'drift_check', 'true'), ('core', 'cron_enable', 'plan_rollout', 'false'), ('core', 'advisor', 'accepted_alert_grace_days', '7'),
  ('core', 'general', 'reminders_from', '0'), ('core', 'general', 'reminders_until', '24'), ('core', 'general', 'morning_quiet_minutes', '30'),
  ('core', 'general', 'morning_retry_minutes', '30'), ('core', 'general', 'morning_note_quiet_days', '7'),
  ('core', 'general', 'proactive_daily_max', '2'), ('core', 'general', 'proactive_age_days', '3')
ON CONFLICT (category, key) DO UPDATE SET package = excluded.package, value = excluded.value;
INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled) VALUES ('drift_check', 'core', 'household', FALSE)
ON CONFLICT (cron_key) DO UPDATE SET package = excluded.package, scope = excluded.scope;
INSERT INTO core.callback_handlers (prefix, handler_fn, package, member_permeable, app_allowed) VALUES ('open', 'core.fn_handle_open_cb', 'core', TRUE, TRUE)
ON CONFLICT (prefix) DO UPDATE SET handler_fn = excluded.handler_fn, member_permeable = TRUE, app_allowed = TRUE;
INSERT INTO core.ui_texts (key, lang, text, package) VALUES
  ('core.plan.name', 'de', 'Plan', 'core'), ('core.advisor.drift_title', 'de', 'T:titel', 'core'), ('core.advisor.first_run_intro', 'de', 'T:erstes', 'core'),
  ('core.advisor.drift_cta', 'de', 'T:schluss', 'core'), ('core.advisor.more_one', 'de', 'T:noch einer', 'core'), ('core.advisor.more_count', 'de', 'T:noch {n}', 'core'),
  ('core.advisor.btn_what_now', 'de', 'T:sprechen', 'core'), ('core.advisor.btn_off', 'de', 'T:aus', 'core'), ('core.open.toast_gone', 'de', 'T:gone', 'core'),
  ('core.t_punkt', 'de', 'Punkt {x}', 'core'), ('core.morning.hint', 'de', 'S:{n} Dinge', 'core'), ('core.morning.hint_one', 'de', 'S:ein Ding', 'core'),
  ('core.morning.hint_btn', 'de', 'Hinweise', 'core')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;

CREATE FUNCTION core.fn_t_hint_review(p_domain text, p_person_id text, p_obs jsonb) RETURNS jsonb LANGUAGE sql STABLE AS $f$
  SELECT jsonb_build_object('alerts', COALESCE((SELECT jsonb_agg(jsonb_build_object('metric_key', x, 'msg', jsonb_build_array(NULL, core.fn_ui_tpl('core.t_punkt', jsonb_build_object('x', x)))) ORDER BY o)
    FROM unnest(string_to_array(NULLIF(current_setting('t.' || p_domain, true), ''), ',')) WITH ORDINALITY u(x, o)), '[]'::jsonb), 'digest', '{}'::jsonb); $f$;
INSERT INTO core.advisors (domain, package, plan_context, review_fn, advisor_agent, own_review_cron) VALUES
  ('zz_a', 'core', 'zz_a_planning', 'core.fn_t_hint_review', 'agent.zz_advisor', FALSE),
  ('zz_own', 'core', 'zz_own_overview', 'core.fn_t_hint_review', NULL, TRUE);

CREATE FUNCTION pg_temp.day() RETURNS text LANGUAGE sql AS $f$ SELECT to_char(core.fn_today(), 'YYYYMMDD'); $f$;
-- n Tage spaeter: alles Gemerkte ist um n Tage aelter
CREATE FUNCTION pg_temp.later(p_days int) RETURNS void LANGUAGE sql AS $f$
  UPDATE core.notification_state SET last_fired_at = last_fired_at - make_interval(days => p_days), expires_at = expires_at - make_interval(days => p_days);
  DELETE FROM core.notification_state WHERE key LIKE 'day:%' OR source = 'morning'; $f$;
CREATE FUNCTION pg_temp.done(p_due jsonb, p_sent boolean) RETURNS void LANGUAGE sql AS $f$
  SELECT core.fn_morning_done(jsonb_build_object('sent', p_sent, 'latches', (SELECT jsonb_agg(l) FROM jsonb_array_elements(p_due) d, jsonb_array_elements(d->'latches') l))); $f$;
CREATE FUNCTION pg_temp.item(p_key text, p_reply boolean DEFAULT FALSE, p_pid text DEFAULT 'erika') RETURNS jsonb LANGUAGE sql AS $f$
  SELECT e FROM jsonb_array_elements(core.fn_open_items(p_pid, CASE WHEN p_reply THEN p_key END, ARRAY[p_key])->'items') e WHERE e->>'key' = p_key; $f$;
CREATE FUNCTION pg_temp.tap(p_data text, p_chat text DEFAULT '111') RETURNS jsonb LANGUAGE sql AS $f$
  SELECT core.fn_dispatch_callback(jsonb_build_object('data', p_data, 'chat_id', p_chat, 'chat_type', 'private')); $f$;

DO $$
DECLARE d jsonb; r jsonb; i jsonb; k text := 'hint:zz_a:' || pg_temp.day();
BEGIN
  -- [1] nichts auffaellig: nichts, und bis morgen wird nicht noch einmal gerechnet
  IF core.fn_advisor_hint_due('erika') IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [1]'; END IF;
  PERFORM set_config('t.zz_a', 'a', true);
  IF core.fn_advisor_hint_due('erika') IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [1 zweite Auswertung am selben Tag]'; END IF;
  PERFORM pg_temp.later(1);

  -- [2] nur der Owner; Schalter aus: nichts
  PERFORM set_config('t.zz_own', 'eigen', true);
  IF core.fn_advisor_hint_due('hans') IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [2 Partner]'; END IF;
  UPDATE core.config SET value = 'false' WHERE category = 'cron_enable' AND key = 'drift_check';
  IF core.fn_advisor_hint_due('erika') IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [2 Schalter]'; END IF;
  UPDATE core.config SET value = 'true' WHERE category = 'cron_enable' AND key = 'drift_check';

  -- [3] erster Lauf: drei von vier Punkten, eigener Titel, Rest angekuendigt; die Domaene mit eigenem Schalter fehlt; einzige Sache = der Hinweis selbst
  PERFORM set_config('t.zz_a', 'a,b,c,d', true);
  r := core.fn_morning_claim('{}'::jsonb);
  i := r->'items'->0;
  IF r->'errors' IS DISTINCT FROM '[]'::jsonb OR jsonb_array_length(r->'items') <> 1 OR i->>'key' IS DISTINCT FROM k THEN RAISE EXCEPTION 'FAIL [3]: %', r; END IF;
  IF i->'message'->>'text' NOT LIKE E'T:erstes\n\n• Punkt a\n• Punkt b\n• Punkt c\n\nT:noch einer%' OR i->'message'->>'text' LIKE '%Punkt d%' THEN RAISE EXCEPTION 'FAIL [3 Text]: %', i->'message'->>'text'; END IF;
  IF i->'message'->'buttons' IS DISTINCT FROM '[[{"text": "T:sprechen", "data": "plan:drift:zz_a"}], [{"text": "T:aus", "data": "cron_off:drift_check"}]]'::jsonb THEN RAISE EXCEPTION 'FAIL [3 Knoepfe]: %', i->'message'->'buttons'; END IF;
  IF i->'message'->'note'->>'agent' IS DISTINCT FROM 'agent.zz_advisor' OR jsonb_array_length(i->'message'->'note'->'msg') <> 4 THEN RAISE EXCEPTION 'FAIL [3 Gedaechtnis]: %', i->'message'->'note'; END IF;

  -- [3b] der Lauf bricht vor dem Festschreiben ab: am naechsten Tag alles wieder, nicht erst nach der Ruhe
  PERFORM pg_temp.later(1);
  i := core.fn_morning_claim('{}'::jsonb)->'items'->0;
  IF i->'message'->>'text' NOT LIKE '%Punkt a%Punkt b%Punkt c%' THEN RAISE EXCEPTION 'FAIL [3b]: %', i; END IF;

  -- [4] Senden gescheitert: am naechsten Tag dieselben Punkte, wieder als erste
  PERFORM core.fn_morning_done(jsonb_build_object('latches', i->'latches', 'sent', false));
  PERFORM pg_temp.later(1);
  d := core.fn_advisor_hint_due('erika');
  IF d->0->>'key' IS DISTINCT FROM k OR pg_temp.item(k, true)->'reply'->>'text' NOT LIKE E'T:erstes\n\n• Punkt a\n• Punkt b\n• Punkt c\n%' THEN RAISE EXCEPTION 'FAIL [4]: %', d; END IF;
  IF pg_temp.item(k)->'text' IS DISTINCT FROM core.fn_ui_tpl('core.morning.hint', '{"n": 3}') OR pg_temp.item(k) ? 'reply' THEN RAISE EXCEPTION 'FAIL [4 Zeile]: %', pg_temp.item(k); END IF;
  PERFORM pg_temp.done(d, true);

  -- [5] am Tag darauf nur der angekuendigte Punkt; der Knopf vom Vortag zeigt weiter dessen Punkte
  PERFORM pg_temp.later(1);
  d := core.fn_advisor_hint_due('erika');
  i := pg_temp.item(k, true);
  IF i->'text'->>'value' IS DISTINCT FROM 'core.morning.hint_one' OR i->'reply'->>'text' IS DISTINCT FROM E'T:titel\n\n• Punkt d\n\nT:schluss' THEN RAISE EXCEPTION 'FAIL [5]: %', i; END IF;
  PERFORM pg_temp.done(d, true);
  i := pg_temp.tap('open:m:hint:zz_a:' || to_char(core.fn_today() - 1, 'YYYYMMDD'))->'reply';
  IF i::text NOT LIKE '%Punkt a%' OR i::text LIKE '%Punkt d%' THEN RAISE EXCEPTION 'FAIL [5 Vortag]: %', i; END IF;

  -- [6] Erledigtes faellt aus der Antwort; ist alles erledigt, sagt der Knopf das; Fremde und Partner oeffnen nichts
  PERFORM set_config('t.zz_a', 'b,d', true);
  i := pg_temp.item('hint:zz_a:' || to_char(core.fn_today() - 1, 'YYYYMMDD'), true);
  IF i->'reply'->>'text' IS DISTINCT FROM E'T:erstes\n\n• Punkt b\n\nT:schluss' THEN RAISE EXCEPTION 'FAIL [6]: %', i; END IF;
  IF pg_temp.tap('open:m:' || k, '222')->>'toast' IS DISTINCT FROM 'T:gone' THEN RAISE EXCEPTION 'FAIL [6 Partner]'; END IF;
  PERFORM set_config('t.zz_a', '', true);
  IF pg_temp.tap('open:m:' || k)->>'toast' IS DISTINCT FROM 'T:gone' THEN RAISE EXCEPTION 'FAIL [6 erledigt]'; END IF;

  -- [7] ein Punkt, der verschwindet und wiederkommt: fruehestens sieben Tage nach der letzten Meldung
  PERFORM pg_temp.later(1);
  IF core.fn_advisor_hint_due('erika') IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [7 weg]'; END IF;
  PERFORM set_config('t.zz_a', 'd', true);
  PERFORM pg_temp.later(5);
  IF core.fn_advisor_hint_due('erika') IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [7 nach sechs Tagen]'; END IF;
  PERFORM pg_temp.later(1);
  d := core.fn_advisor_hint_due('erika');
  IF jsonb_array_length(d) <> 1 THEN RAISE EXCEPTION 'FAIL [7 nach sieben Tagen]'; END IF;
  PERFORM pg_temp.done(d, true);
  -- bleibt er bestehen, kommt er nicht noch einmal
  PERFORM pg_temp.later(8);
  IF core.fn_advisor_hint_due('erika') IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [7 unveraendert]'; END IF;

  -- [8] eine Domaene mit eigenem Schalter fragt ihr Paket einzeln ab, auch wenn drift_check aus ist
  UPDATE core.config SET value = 'false' WHERE category = 'cron_enable' AND key = 'drift_check';
  d := core.fn_advisor_hint_due('erika', 'zz_own');
  IF jsonb_array_length(d) <> 1 OR d->0->>'key' IS DISTINCT FROM 'hint:zz_own:' || pg_temp.day() THEN RAISE EXCEPTION 'FAIL [8]: %', d; END IF;
  IF pg_temp.item('hint:zz_own:' || pg_temp.day()) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [8 der Kern zeigt sie nicht selbst]'; END IF;
  UPDATE core.config SET value = 'true' WHERE category = 'cron_enable' AND key = 'drift_check';

  -- [9] App und „Was ist offen?“ nennen die Hinweise nicht; kein eigener Tagesplatz
  IF core.fn_open_items('erika')::text LIKE '%hint:%' THEN RAISE EXCEPTION 'FAIL [9]'; END IF;
  IF EXISTS (SELECT 1 FROM core.proactive_budget WHERE slot <> 'morning') THEN RAISE EXCEPTION 'FAIL [9 Budget]'; END IF;

  -- [10] ein Berater wirft: die anderen kommen trotzdem, der Fehler steht im Ergebnis der Morgen-Nachricht
  CREATE FUNCTION core.fn_t_hint_broken(p_domain text, p_person_id text, p_obs jsonb) RETURNS jsonb LANGUAGE plpgsql STABLE AS $f$ BEGIN RAISE EXCEPTION 'kaputt'; END; $f$;
  INSERT INTO core.advisors (domain, package, plan_context, review_fn, advisor_agent, own_review_cron) VALUES ('zz_0', 'core', 'zz_0_planning', 'core.fn_t_hint_broken', 'agent.zz_advisor', FALSE);
  PERFORM pg_temp.later(30);
  PERFORM set_config('t.zz_a', 'neu', true);
  r := core.fn_morning_claim('{}'::jsonb);
  IF r->'items'->0->>'key' IS DISTINCT FROM k OR r->'errors'->>0 NOT LIKE '%hint:zz_0%kaputt%' THEN RAISE EXCEPTION 'FAIL [10]: %', r; END IF;
  RAISE NOTICE 'PASS test_fn_advisor_hint_due';
END $$;
ROLLBACK;
