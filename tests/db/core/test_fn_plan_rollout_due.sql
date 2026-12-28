-- tests/db/core/test_fn_plan_rollout_due.sql
-- Der naechste Schritt nach einem Plan in der Morgen-Nachricht: der Blick darauf beansprucht nichts, die Zeile kommt nur, wenn wirklich etwas
-- dran ist, derselbe Schritt fruehestens nach sieben Tagen wieder; der Tipp startet die Abfolge genau dieses Plans. Werte erfunden.
BEGIN;
DELETE FROM agent.chat_prompts; DELETE FROM agent.handoff_tasks; DELETE FROM agent.advisor_plans; DELETE FROM agent.ingress_buffer;
DELETE FROM agent.thinking_lease; DELETE FROM agent.hitl_pending; DELETE FROM core.proactive_budget; DELETE FROM core.notification_state;
DELETE FROM core.app_screens; DELETE FROM core.advisors;
UPDATE agent.guide_onboarding_state SET status = 'completed', status_changed_at = now() - interval '90 days';
UPDATE core.package_registry SET status = 'inactive' WHERE package <> 'core';
INSERT INTO core.package_registry (package, version, status) VALUES ('core', '0.1.0', 'active') ON CONFLICT (package) DO UPDATE SET status = 'active';
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'x', NULL, 'lazy', 'x', jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
  jsonb_build_object('person_id', 'erika', 'first_name', 'Erika', 'last_name', 'M', 'role', 'owner', 'birth_date', '1980-05-20', 'telegram_user_id', 111, 'language', 'de'),
  jsonb_build_object('person_id', 'hans', 'first_name', 'Hans', 'last_name', 'M', 'role', 'partner', 'birth_date', '1985-06-21', 'telegram_user_id', 222, 'language', 'de')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.advisors (domain, package, plan_context, review_fn, plan_step, advisor_agent) VALUES ('zz_dom', 'core', 'zz_dom_planning', 'core.fn_x', TRUE, 'agent.zz_advisor');
INSERT INTO core.config (package, category, key, value) VALUES
  ('core', 'advisor', 'plan_sync_required', 'true'), ('core', 'cron_enable', 'plan_rollout', 'true'),
  ('core', 'general', 'reminders_from', '0'), ('core', 'general', 'reminders_until', '24'), ('core', 'general', 'morning_quiet_minutes', '30'),
  ('core', 'general', 'morning_retry_minutes', '30'), ('core', 'general', 'morning_note_quiet_days', '7'),
  ('core', 'general', 'proactive_daily_max', '2'), ('core', 'general', 'proactive_age_days', '3')
ON CONFLICT (category, key) DO UPDATE SET package = excluded.package, value = excluded.value;
INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled) VALUES ('plan_rollout', 'core', 'household', TRUE)
ON CONFLICT (cron_key) DO UPDATE SET package = excluded.package;
INSERT INTO core.callback_handlers (prefix, handler_fn, package, member_permeable, app_allowed) VALUES ('open', 'core.fn_handle_open_cb', 'core', TRUE, TRUE)
ON CONFLICT (prefix) DO UPDATE SET handler_fn = excluded.handler_fn, member_permeable = TRUE, app_allowed = TRUE;
INSERT INTO core.ui_texts (key, lang, text, package) VALUES
  ('core.plan.name', 'de', 'Plan', 'core'), ('core.morning.rollout_scan', 'de', 'S:durchsehen', 'core'), ('core.morning.rollout_tasks', 'de', 'S:{n} Punkte', 'core'),
  ('core.morning.rollout_tasks_one', 'de', 'S:ein Punkt', 'core'), ('core.morning.rollout_btn', 'de', 'Zeigen', 'core'), ('core.open.toast_gone', 'de', 'T:gone', 'core')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;

CREATE FUNCTION pg_temp.tap(p_data text, p_chat text DEFAULT '111') RETURNS jsonb LANGUAGE sql AS $f$
  SELECT core.fn_dispatch_callback(jsonb_build_object('data', p_data, 'chat_id', p_chat, 'chat_type', 'private')); $f$;
CREATE FUNCTION pg_temp.fired(p_source text) RETURNS bigint LANGUAGE sql AS $f$
  SELECT count(*) FROM core.notification_state WHERE source = p_source AND state = 'fired'; $f$;

DO $$
DECLARE r jsonb; i jsonb;
BEGIN
  -- [1] ohne Plan: nichts dran, keine Spur
  IF core.fn_plan_rollout_due('erika') IS DISTINCT FROM '[]'::jsonb OR core.fn_plan_rollout_peek('111', 'zz_dom') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [1]'; END IF;

  -- [2] Plan noch nicht durchgesehen: Schritt 0; der Blick beansprucht nichts, danach bekommt ihn der Sender
  INSERT INTO agent.advisor_plans (domain, plan_name, status, version) VALUES ('zz_dom', 'p', 'active', 1);
  IF core.fn_plan_rollout_peek('111', 'zz_dom') IS DISTINCT FROM '{"step": "0", "n": 1}'::jsonb THEN RAISE EXCEPTION 'FAIL [2]: %', core.fn_plan_rollout_peek('111', 'zz_dom'); END IF;
  IF pg_temp.fired('plan_rollout') <> 0 THEN RAISE EXCEPTION 'FAIL [2] der Blick hat den Schritt beansprucht'; END IF;

  -- [3] nur der Owner bekommt den Haushaltsplan
  IF core.fn_plan_rollout_due('hans') IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [3]'; END IF;

  -- [4] einzige Sache des Tages: der Schritt selbst, an den Berater dieses Plans gebunden
  r := core.fn_morning_claim('{}'::jsonb);
  i := r->'items'->0;
  IF r->'errors' IS DISTINCT FROM '[]'::jsonb OR i->>'key' IS DISTINCT FROM 'rollout:zz_dom' OR i->>'rollout_agent' IS DISTINCT FROM 'agent.zz_advisor'
     OR i ? 'message' OR i ? 'prompt_id' THEN RAISE EXCEPTION 'FAIL [4]: %', r; END IF;
  IF pg_temp.fired('plan_rollout') <> 0 THEN RAISE EXCEPTION 'FAIL [4] vor dem Senden beansprucht'; END IF;
  IF jsonb_array_length(core.fn_plan_rollout_claim(jsonb_build_object('chat_id', '111', 'agent', i->>'rollout_agent'))->'messages') <> 1 THEN RAISE EXCEPTION 'FAIL [4] der Sender bekommt nichts'; END IF;

  -- [5] in der gemeinsamen Nachricht: Satz und Knopf je Schritt, Zahl der offenen Punkte
  DELETE FROM core.notification_state;
  UPDATE agent.advisor_plans SET synced_at = now();
  INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, kind, text)
  SELECT 'zz_dom', 'core', 'erika', 's', 'other', 'Punkt ' || k FROM generate_series(1, 3) k;
  i := core.fn_open_items('erika', NULL, ARRAY['rollout:zz_dom'])->'items';
  SELECT e INTO i FROM jsonb_array_elements(i) e WHERE e->>'key' = 'rollout:zz_dom';
  IF i->'text' IS DISTINCT FROM core.fn_ui_tpl('core.morning.rollout_tasks', '{"n": 3}') OR i->'button'->>'value' IS DISTINCT FROM 'core.morning.rollout_btn' THEN RAISE EXCEPTION 'FAIL [5]: %', i; END IF;
  UPDATE agent.handoff_tasks SET status = 'cancelled', closed_at = now(), close_reason = 'dropped' WHERE text <> 'Punkt 1';
  IF core.fn_plan_rollout_item('erika', 'rollout:zz_dom')->'text'->>'value' IS DISTINCT FROM 'core.morning.rollout_tasks_one' THEN RAISE EXCEPTION 'FAIL [5 ein Punkt]'; END IF;

  -- [6] derselbe Schritt fruehestens nach sieben Tagen wieder, ein anderer Schritt gleich
  IF jsonb_array_length(core.fn_plan_rollout_due('erika')) <> 1 THEN RAISE EXCEPTION 'FAIL [6 erster Tag]'; END IF;
  PERFORM core.fn_notify_commit('plan_rollout_row', 'erika:zz_dom:1');
  IF core.fn_plan_rollout_due('erika') IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [6 gleich wieder]'; END IF;
  UPDATE core.notification_state SET last_fired_at = (core.fn_today() - 6)::timestamptz WHERE source = 'plan_rollout_row';
  IF core.fn_plan_rollout_due('erika') IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [6 vor sieben Tagen]'; END IF;
  UPDATE core.notification_state SET last_fired_at = (core.fn_today() - 7)::timestamptz + interval '23 hours' WHERE source = 'plan_rollout_row';
  IF jsonb_array_length(core.fn_plan_rollout_due('erika')) <> 1 THEN RAISE EXCEPTION 'FAIL [6 nach sieben Tagen]'; END IF;

  -- [7] Tipp: die Abfolge dieses Plans laeuft, die Morgen-Nachricht bleibt stehen; der Tipp selbst beansprucht nichts
  r := pg_temp.tap('open:m:rollout:zz_dom');
  IF NOT COALESCE((r->>'ok')::boolean AND (r->>'rollout')::boolean, false) OR r->>'domain' IS DISTINCT FROM 'zz_dom' OR r->'edit'->>'mode' IS DISTINCT FROM 'keep' OR r ? 'reply'
     OR pg_temp.fired('plan_rollout') <> 0 THEN RAISE EXCEPTION 'FAIL [7]: %', r; END IF;
  -- nichts mehr dran, fremder Chat, Schalter aus: ein Hinweis statt Stille
  IF pg_temp.tap('open:m:rollout:zz_dom', '222')->>'toast' IS DISTINCT FROM 'T:gone' THEN RAISE EXCEPTION 'FAIL [7 Mitglied]'; END IF;
  UPDATE core.config SET value = 'false' WHERE category = 'cron_enable' AND key = 'plan_rollout';
  IF pg_temp.tap('open:m:rollout:zz_dom')->>'toast' IS DISTINCT FROM 'T:gone' OR core.fn_plan_rollout_due('erika') IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [7 Schalter]'; END IF;
  UPDATE core.config SET value = 'true' WHERE category = 'cron_enable' AND key = 'plan_rollout';
  PERFORM core.fn_should_notify('plan_rollout', core.fn_handoff_latch_key('zz_dom', '111', (SELECT max(id) FROM agent.handoff_tasks WHERE status = 'open')), NULL);
  IF pg_temp.tap('open:m:rollout:zz_dom')->>'toast' IS DISTINCT FROM 'T:gone' THEN RAISE EXCEPTION 'FAIL [7 erledigt]: %', pg_temp.tap('open:m:rollout:zz_dom'); END IF;

  -- [8] App und „Was ist offen?“ (ohne p_news) nennen den Schritt nicht
  IF core.fn_open_items('erika')::text LIKE '%rollout:zz_dom%' THEN RAISE EXCEPTION 'FAIL [8]'; END IF;
  RAISE NOTICE 'PASS test_fn_plan_rollout_due';
END $$;
ROLLBACK;
