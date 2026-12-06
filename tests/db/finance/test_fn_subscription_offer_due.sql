-- tests/db/finance/test_fn_subscription_offer_due.sql
-- finance.fn_subscription_offer_due: Owner und Partner je einmal ueberhaupt, Kind nie; erst ab subscriptions_offer_min_count Abos
-- (Gebuehren zaehlen nicht) und wenn die aelteste Abo-Kette subscriptions_offer_min_age_days alt ist (Gebuehren-Kette zaehlt nicht);
-- Erinnerung aus -> nichts; Pause -> nichts gemerkt; busy rollt nur den Block der Person zurueck; Budget-Slot belegt; Slot heute
-- schon belegt -> kein Angebot; Text mit Gebuehren-Wortlaut und Fusszeile. Erfundene Werte, self-contained.
BEGIN;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'sd', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__sd_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7621,'as_of','2026-10-23'),
    jsonb_build_object('person_id','__sd_p__','first_name','Petra','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',7622,'as_of','2026-10-23'),
    jsonb_build_object('person_id','__sd_k__','first_name','Kim','last_name','Muster','role','child','birth_date','2012-01-01','telegram_user_id',7623,'as_of','2026-10-23')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled) VALUES ('offer_subscriptions', 'finance', 'household', TRUE)
ON CONFLICT (cron_key) DO UPDATE SET scope = excluded.scope;
INSERT INTO core.config (package, category, key, value) VALUES ('finance', 'cron_enable', 'offer_subscriptions', 'true')
ON CONFLICT (category, key) DO UPDATE SET value = 'true';
INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply) VALUES
  ('subscription_offer', 'finance.fn_prompt_answer_subscription_offer', 'finance', 'supersede'),
  ('subscription_list', 'finance.fn_prompt_answer_subscription_list', 'finance', 'supersede')
ON CONFLICT (kind) DO NOTHING;

DO $$
DECLARE
  t date := CURRENT_DATE;
  v_acc int; r_a int; r_b int; v_res jsonb; v_q agent.chat_prompts%ROWTYPE;
BEGIN
  INSERT INTO agent.persons (person_id, full_name, role) VALUES ('__sd_o__', 'Olli Muster', 'owner'), ('__sd_p__', 'Petra Muster', 'partner'),
    ('__sd_k__', 'Kim Muster', 'child') ON CONFLICT (person_id) DO NOTHING;
  DELETE FROM agent.chat_prompts WHERE chat_id IN ('7621', '7622', '7623');
  DELETE FROM core.proactive_budget;
  v_acc := (finance.fn_create_account(jsonb_build_object('name', 'Girokonto', 'account_type', 'cash', 'currency', 'EUR',
              'opening_balance', '2000', 'opening_balance_date', to_char(t - 400, 'YYYY-MM-DD')))->>'account_id')::int;
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
    VALUES ('Lesekiste Weide', v_acc, -17.45, 'month', t - 100, t - 100) RETURNING id INTO r_a;
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
    VALUES ('Kontoführung', v_acc, -3.85, 'month', t - 100, t - 100);

  -- (1) ein Abo + eine Gebuehr: zu wenige Abos
  UPDATE finance.recurring_payments SET created_at = now() - interval '40 days' WHERE account_id = v_acc;
  v_res := finance.fn_subscription_offer_due(jsonb_build_object('footer_key', 'core.reminders.card_footer'));
  IF jsonb_array_length(v_res->'items') <> 0 OR EXISTS (SELECT 1 FROM finance.subscription_offers) THEN
    RAISE EXCEPTION 'FAIL [1 zu wenige]: %', v_res; END IF;

  -- (2) zweites Abo, aber alle Ketten juenger als 30 Tage
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
    VALUES ('Filmkiste Linde', v_acc, -8.35, 'month', t - 100, t - 100) RETURNING id INTO r_b;
  UPDATE finance.recurring_payments SET created_at = now() - interval '10 days' WHERE account_id = v_acc;
  v_res := finance.fn_subscription_offer_due(jsonb_build_object('footer_key', 'core.reminders.card_footer'));
  IF jsonb_array_length(v_res->'items') <> 0 THEN RAISE EXCEPTION 'FAIL [2 zu jung]: %', v_res; END IF;
  -- nur die Gebuehren-Kette ist alt: zaehlt nicht fuer das Alter (nur Abo-Ketten)
  UPDATE finance.recurring_payments SET created_at = now() - interval '40 days' WHERE account_id = v_acc AND name = 'Kontoführung';
  v_res := finance.fn_subscription_offer_due(jsonb_build_object('footer_key', 'core.reminders.card_footer'));
  IF jsonb_array_length(v_res->'items') <> 0 THEN RAISE EXCEPTION 'FAIL [2 nur Gebuehr alt]: %', v_res; END IF;
  UPDATE finance.recurring_payments SET created_at = now() - interval '31 days' WHERE id = r_a;

  -- (3) Erinnerung aus -> nichts
  UPDATE core.config SET value = 'false' WHERE category = 'cron_enable' AND key = 'offer_subscriptions';
  v_res := finance.fn_subscription_offer_due(jsonb_build_object('footer_key', 'core.reminders.card_footer'));
  IF jsonb_array_length(v_res->'items') <> 0 THEN RAISE EXCEPTION 'FAIL [3 aus]: %', v_res; END IF;
  UPDATE core.config SET value = 'true' WHERE category = 'cron_enable' AND key = 'offer_subscriptions';

  -- (4) Pause des Owners -> nur Partnerin; busy bei der Partnerin -> ihr Block rollt zurueck
  INSERT INTO agent.reminder_pause (person_id, until_date) VALUES ('__sd_o__', t + 3);
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, options) VALUES ('7622', '__sd_p__', 'agent.finance', 'choice', 'queued', '[]');
  v_res := finance.fn_subscription_offer_due(jsonb_build_object('footer_key', 'core.reminders.card_footer'));
  IF jsonb_array_length(v_res->'items') <> 0 OR EXISTS (SELECT 1 FROM finance.subscription_offers)
     OR EXISTS (SELECT 1 FROM core.proactive_budget WHERE slot = 'subscription_offer') THEN
    RAISE EXCEPTION 'FAIL [4 Pause/busy]: %', v_res; END IF;
  DELETE FROM agent.chat_prompts WHERE chat_id = '7622';
  DELETE FROM agent.reminder_pause WHERE person_id = '__sd_o__';

  -- (5) Owner und Partnerin bekommen je ein Angebot, das Kind nie; Merker, Frage, Budget
  v_res := finance.fn_subscription_offer_due(jsonb_build_object('footer_key', 'core.reminders.card_footer'));
  IF jsonb_array_length(v_res->'items') <> 2
     OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res->'items') i WHERE i->>'chat_id' = '7621')
     OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res->'items') i WHERE i->>'chat_id' = '7622')
     OR EXISTS (SELECT 1 FROM finance.subscription_offers WHERE person_id = '__sd_k__')
     OR (SELECT count(*) FROM finance.subscription_offers WHERE prompt_id IS NOT NULL AND answer IS NULL) <> 2
     OR (SELECT count(*) FROM core.proactive_budget WHERE slot = 'subscription_offer') <> 2 THEN
    RAISE EXCEPTION 'FAIL [5 Angebot]: % / %', v_res, (SELECT jsonb_agg(to_jsonb(o)) FROM finance.subscription_offers o); END IF;
  SELECT * INTO v_q FROM agent.chat_prompts WHERE id = (SELECT prompt_id FROM finance.subscription_offers WHERE person_id = '__sd_o__');
  IF v_q.kind <> 'subscription_offer' OR v_q.status <> 'queued' OR v_q.agent <> 'agent.finance'
     OR v_q.card->'lines'->0->>'key' <> 'finance.subscriptions.offer_fees'
     OR v_q.card->'lines'->1->>'key' <> 'core.reminders.card_footer'
     OR (SELECT array_agg(o->>'key' ORDER BY i) FROM jsonb_array_elements(v_q.options) WITH ORDINALITY x(o, i)) <> ARRAY['yes', 'no']
     OR (v_q.payload->>'offer_id')::int <> (SELECT id FROM finance.subscription_offers WHERE person_id = '__sd_o__')
     OR v_q.payload->>'label' IS NULL THEN
    RAISE EXCEPTION 'FAIL [5 Frage]: %', to_jsonb(v_q); END IF;

  -- (6) einmal ueberhaupt: auch ohne Antwort und an einem neuen Tag kein zweites Angebot
  DELETE FROM agent.chat_prompts WHERE chat_id IN ('7621', '7622');
  DELETE FROM core.proactive_budget;
  UPDATE finance.subscription_offers SET offered_at = offered_at - interval '30 days';
  v_res := finance.fn_subscription_offer_due(jsonb_build_object('footer_key', 'core.reminders.card_footer'));
  IF jsonb_array_length(v_res->'items') <> 0 OR (SELECT count(*) FROM finance.subscription_offers) <> 2 THEN
    RAISE EXCEPTION 'FAIL [6 einmal]: %', v_res; END IF;

  -- (7) ohne Gebuehren: Wortlaut ohne „Gebuehren“; Merker-Gesetz
  DELETE FROM finance.subscription_offers;
  DELETE FROM finance.recurring_payments WHERE name = 'Kontoführung';
  v_res := finance.fn_subscription_offer_due('{}'::jsonb);
  SELECT * INTO v_q FROM agent.chat_prompts WHERE id = (v_res->'items'->0->>'prompt_id')::bigint;
  IF v_q.card->'lines'->0->>'key' <> 'finance.subscriptions.offer' OR jsonb_array_length(v_q.card->'lines') <> 1 THEN
    RAISE EXCEPTION 'FAIL [7 ohne Gebuehren]: %', to_jsonb(v_q); END IF;
  BEGIN
    UPDATE finance.subscription_offers SET answer = 'yes' WHERE person_id = '__sd_o__';
    RAISE EXCEPTION 'FAIL [7 CHECK answer ohne answered_at]';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    UPDATE finance.subscription_offers SET answer = 'no', answered_at = now(), help_at = now() WHERE person_id = '__sd_o__';
    RAISE EXCEPTION 'FAIL [7 CHECK help ohne yes]';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  -- (8) Slot heute schon belegt -> fuer diese Person kein Angebot
  DELETE FROM finance.subscription_offers; DELETE FROM agent.chat_prompts WHERE chat_id IN ('7621', '7622'); DELETE FROM core.proactive_budget;
  INSERT INTO core.proactive_budget (person_id, day, slot, class) VALUES ('__sd_o__', core.fn_today(), 'subscription_offer', 'normal');
  v_res := finance.fn_subscription_offer_due('{}'::jsonb);
  IF EXISTS (SELECT 1 FROM finance.subscription_offers WHERE person_id = '__sd_o__')
     OR NOT EXISTS (SELECT 1 FROM finance.subscription_offers WHERE person_id = '__sd_p__') THEN
    RAISE EXCEPTION 'FAIL [8 Slot belegt]: %', v_res; END IF;
  RAISE NOTICE 'PASS fn_subscription_offer_due [zu wenige, zu jung, aus, Pause, busy, Owner+Partner, Kind nie, einmal, Wortlaut, CHECK, Slot]';
END $$;
ROLLBACK;
