-- tests/db/finance/test_fn_price_up_due.sql
-- finance.fn_price_up_due: je Empfaenger hoechstens eine Meldung am Tag (groesste zuerst, Rest an den Folgetagen), Merker in
-- price_up_notices, offene Frage ueber core.fn_queue_package_prompt (Art price_up, Fusszeile aus footer_key), Budget;
-- busy (offene Frage) -> nichts angelegt, nichts gemerkt; abgeschaltet -> nichts; Person ohne Chat -> nichts.
-- Erfundene Werte, self-contained.
BEGIN;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'pu', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__pu_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7601,'as_of','2026-10-23'),
    jsonb_build_object('person_id','__pu_p__','first_name','Petra','last_name','Muster','role','partner','birth_date','1982-01-01','as_of','2026-10-23')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled) VALUES ('remind_price_up', 'finance', 'household', TRUE)
ON CONFLICT (cron_key) DO UPDATE SET scope = excluded.scope;
INSERT INTO core.config (package, category, key, value) VALUES ('finance', 'cron_enable', 'remind_price_up', 'true')
ON CONFLICT (category, key) DO UPDATE SET value = 'true';
INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply) VALUES ('price_up', 'finance.fn_prompt_answer_price_up', 'finance', 'supersede')
ON CONFLICT (kind) DO NOTHING;

DO $$
DECLARE
  t date := CURRENT_DATE;
  v_acc int; v_acc2 int; v_stmt int; r_a int; r_b int; r_c int; v_res jsonb; v_cnt int; v_q agent.chat_prompts%ROWTYPE;
BEGIN
  IF (SELECT person_id FROM agent.persons WHERE person_id = '__pu_o__') IS NULL THEN
    INSERT INTO agent.persons (person_id, full_name, role) VALUES ('__pu_o__', 'Olli Muster', 'owner'), ('__pu_p__', 'Petra Muster', 'partner')
    ON CONFLICT (person_id) DO NOTHING;
  END IF;
  DELETE FROM agent.chat_prompts WHERE chat_id = '7601';
  v_acc := (finance.fn_create_account(jsonb_build_object('name', '__t_pud_giro__', 'account_type', 'cash', 'currency', 'EUR',
              'opening_balance', '5000', 'opening_balance_date', to_char(t - 400, 'YYYY-MM-DD')))->>'account_id')::int;
  v_acc2 := (finance.fn_create_account(jsonb_build_object('name', '__t_pud_petra__', 'account_type', 'cash', 'currency', 'EUR',
              'owner_person_id', '__pu_p__',
              'opening_balance', '500', 'opening_balance_date', to_char(t - 400, 'YYYY-MM-DD')))->>'account_id')::int;
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency,
                                       line_count, matched_count, unmatched_out, unmatched_in)
  VALUES (v_acc, t - 40, t - 5, 0, 0, 'EUR', 0, 0, 0, 0) RETURNING id INTO v_stmt;
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
    VALUES ('Beispiel-Fitness', v_acc, -29.90, 'month', t - 150, t - 150) RETURNING id INTO r_a;
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
    VALUES ('Beispiel-Streaming', v_acc, -9.99, 'month', t - 150, t - 150) RETURNING id INTO r_b;
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
    VALUES ('Beispiel-Hobby', v_acc2, -20, 'month', t - 150, t - 150) RETURNING id INTO r_c;
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_a, 'due_date', t - 60));
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_a, 'due_date', t - 30, 'amount', 34.90));
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_b, 'due_date', t - 60));
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_b, 'due_date', t - 30, 'amount', 12.99));
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_c, 'due_date', t - 60));
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_c, 'due_date', t - 30, 'amount', 25));
  UPDATE finance.transactions SET bank_statement_id = v_stmt WHERE recurring_payment_id IN (r_a, r_b, r_c);

  -- (1) busy: wartende Frage (Stapel) im Chat des Owners -> nichts angelegt, nichts gemerkt
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, options) VALUES ('7601', '__pu_o__', 'agent.finance', 'choice', 'queued', '[]');
  v_res := finance.fn_price_up_due(jsonb_build_object('footer_key', 'core.reminders.card_footer'));
  IF jsonb_array_length(v_res->'items') <> 0 OR EXISTS (SELECT 1 FROM finance.price_up_notices WHERE root_id IN (r_a, r_b)) THEN
    RAISE EXCEPTION 'FAIL [1 busy]: %', v_res; END IF;
  DELETE FROM agent.chat_prompts WHERE chat_id = '7601';

  -- (2) abgeschaltet -> nichts
  UPDATE core.config SET value = 'false' WHERE category = 'cron_enable' AND key = 'remind_price_up';
  v_res := finance.fn_price_up_due(jsonb_build_object('footer_key', 'core.reminders.card_footer'));
  IF jsonb_array_length(v_res->'items') <> 0 THEN RAISE EXCEPTION 'FAIL [2 aus]: %', v_res; END IF;
  UPDATE core.config SET value = 'true' WHERE category = 'cron_enable' AND key = 'remind_price_up';

  -- (3) eine Meldung: Fitness (60 EUR/Jahr) vor Streaming (36 EUR/Jahr); Petra ohne Chat -> nichts
  v_res := finance.fn_price_up_due(jsonb_build_object('footer_key', 'core.reminders.card_footer'));
  IF jsonb_array_length(v_res->'items') <> 1 OR v_res->'items'->0->>'chat_id' <> '7601' THEN
    RAISE EXCEPTION 'FAIL [3 eine]: %', v_res; END IF;
  SELECT * INTO v_q FROM agent.chat_prompts WHERE id = (v_res->'items'->0->>'prompt_id')::bigint;
  IF v_q.kind <> 'price_up' OR v_q.status <> 'queued' OR v_q.agent <> 'agent.finance'
     OR (v_q.payload->'item'->>'root_id')::int <> r_a OR jsonb_array_length(v_q.options) <> 2
     -- Owner: Abschalten als Knopf, keine Fusszeile (Mitglieder behalten sie, siehe [7])
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_q.card->'lines') l WHERE l->>'key' = 'core.reminders.card_footer')
     OR v_q.card->'extra_buttons' IS DISTINCT FROM jsonb_build_array(jsonb_build_object('label_key', 'core.reminders.btn_off', 'data', 'cron_off:remind_price_up')) THEN
    RAISE EXCEPTION 'FAIL [3 Frage]: %', to_jsonb(v_q); END IF;
  SELECT count(*) INTO v_cnt FROM finance.price_up_notices WHERE root_id = r_a AND amount_cents = 3490 AND status = 'asked';
  IF v_cnt <> 1 OR EXISTS (SELECT 1 FROM finance.price_up_notices WHERE root_id IN (r_b, r_c)) THEN
    RAISE EXCEPTION 'FAIL [3 Merker]'; END IF;

  -- (3b) Telegram hat das Senden nie bestaetigt: der naechste Lauf holt genau diese Frage nach, ohne zweiten Merker und ohne neue Frage
  UPDATE agent.chat_prompts SET status = 'open', created_at = now() - interval '1 day' WHERE id = v_q.id;
  UPDATE finance.price_up_notices SET asked_at = now() - interval '1 day' WHERE root_id = r_a;
  v_res := finance.fn_price_up_due(jsonb_build_object('footer_key', 'core.reminders.card_footer'));
  IF jsonb_array_length(v_res->'items') <> 1 OR (v_res->'items'->0->>'prompt_id')::bigint IS DISTINCT FROM v_q.id
     OR (SELECT count(*) FROM agent.chat_prompts WHERE chat_id = '7601') <> 1
     OR (SELECT count(*) FROM finance.price_up_notices WHERE root_id IN (r_a, r_b)) <> 1 THEN
    RAISE EXCEPTION 'FAIL [3b nachholen]: %', v_res; END IF;
  IF (core.fn_next_chat_prompt('{"chat_id":"7601","notice":true}')->>'prompt_id')::bigint IS DISTINCT FROM v_q.id THEN
    RAISE EXCEPTION 'FAIL [3b geht nicht hinaus]'; END IF;
  UPDATE finance.price_up_notices SET asked_at = now() WHERE root_id = r_a;

  -- (4) zweiter Lauf am selben Tag (Frage inzwischen beantwortet) -> keine zweite Meldung
  UPDATE agent.chat_prompts SET status = 'answered', answer_key = 'wrong', decided_at = now() WHERE chat_id = '7601';
  v_res := finance.fn_price_up_due(jsonb_build_object('footer_key', 'core.reminders.card_footer'));
  IF jsonb_array_length(v_res->'items') <> 0 THEN RAISE EXCEPTION 'FAIL [4 zweiter Lauf]: %', v_res; END IF;

  -- (5) Folgetag: Streaming kommt dran
  UPDATE finance.price_up_notices SET asked_at = asked_at - interval '1 day' WHERE root_id = r_a;
  DELETE FROM core.proactive_budget;
  v_res := finance.fn_price_up_due(jsonb_build_object('footer_key', 'core.reminders.card_footer'));
  IF jsonb_array_length(v_res->'items') <> 1
     OR NOT EXISTS (SELECT 1 FROM finance.price_up_notices WHERE root_id = r_b AND amount_cents = 1299) THEN
    RAISE EXCEPTION 'FAIL [5 Folgetag]: %', v_res; END IF;
  -- (6) Nachfrage nach spending_price_reask_days: dieselbe Zeile, ask_count 2
  DELETE FROM agent.chat_prompts WHERE chat_id = '7601';
  UPDATE finance.price_up_notices SET asked_at = now() - interval '8 days';
  DELETE FROM core.proactive_budget;
  v_res := finance.fn_price_up_due(jsonb_build_object('footer_key', 'core.reminders.card_footer'));
  IF jsonb_array_length(v_res->'items') <> 1
     OR (SELECT ask_count FROM finance.price_up_notices WHERE root_id = r_a) <> 2 THEN
    RAISE EXCEPTION 'FAIL [6 Nachfrage]: % / %', v_res, (SELECT jsonb_agg(to_jsonb(n)) FROM finance.price_up_notices n); END IF;
  INSERT INTO core.ui_texts (key, lang, text, package) VALUES ('finance.price_up.ask', 'de', 'A {name} B', 'finance'),
    ('finance.price_up.name_on_account', 'de', '{name} vom Konto {account}', 'finance')
  ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
  -- (7) Karte: Jahres-Takt nimmt den Satz ohne Jahreswert (Mehrbetrag = Jahreswert), andere Takte den mit; Name immer
  -- mit Konto (Baustein); Payload traegt label
  IF (finance.fn_price_up_card(jsonb_build_object('per', 'year', 'name', 'x', 'currency', 'EUR', 'amount_new', 2, 'amount_old', 1,
        'diff', 1, 'annual', 1), NULL)->'card'->'lines'->0->>'key') <> 'finance.price_up.ask_year'
     OR (finance.fn_price_up_card(jsonb_build_object('per', 'month', 'name', 'x', 'currency', 'EUR', 'amount_new', 2, 'amount_old', 1,
        'diff', 1, 'annual', 12), NULL)->'card'->'lines'->0->>'key') <> 'finance.price_up.ask'
     OR (finance.fn_price_up_card(jsonb_build_object('per', 'month', 'name', 'x', 'currency', 'EUR', 'amount_new', 2, 'amount_old', 1,
        'diff', 1, 'annual', 12, 'account_label', 'Haushaltskonto'), NULL)->'card'->'lines'->0->'params'->'name')
        IS DISTINCT FROM core.fn_ui_tpl('finance.price_up.name_on_account', jsonb_build_object('name', 'x', 'account', 'Haushaltskonto'))
     OR (finance.fn_price_up_card(jsonb_build_object('per', 'month', 'name', 'x', 'currency', 'EUR', 'amount_new', 2, 'amount_old', 1,
        'diff', 1, 'annual', 12, 'account_label', 'Mein Konto'), NULL)->'card'->'lines'->0->'params'->'name')
        IS DISTINCT FROM core.fn_ui_tpl('finance.price_up.name_on_account', jsonb_build_object('name', 'x', 'account', 'Mein Konto'))
     OR position('Haushaltskonto' IN core.fn_ui_text('finance.price_up.ask', 'de', (finance.fn_price_up_card(jsonb_build_object('per', 'month',
        'name', 'x', 'currency', 'EUR', 'amount_new', 2, 'amount_old', 1, 'diff', 1, 'annual', 12,
        'account_label', 'Haushaltskonto'), NULL)->'card'->'lines'->0->'params'))) = 0
     OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(finance.fn_price_up_card(jsonb_build_object('per', 'month', 'name', 'x', 'currency', 'EUR',
        'amount_new', 2, 'amount_old', 1, 'diff', 1, 'annual', 12), 'core.reminders.card_footer')->'card'->'lines') l
        WHERE l->>'kind' = 'hint' AND l->>'key' = 'core.reminders.card_footer')
     OR (SELECT payload->>'label' FROM agent.chat_prompts WHERE chat_id = '7601' AND kind = 'price_up' ORDER BY id DESC LIMIT 1) IS NULL THEN
    RAISE EXCEPTION 'FAIL [7 Karte]'; END IF;
  -- (8) Bild aus denselben Werten wie der Text (das LLM rechnet nicht): Mehrbetrag, neuer/alter Betrag, Takt, Konto; Abschalt-Knopf
  DECLARE
    c  jsonb := finance.fn_price_up_card(jsonb_build_object('per', 'month', 'name', 'x', 'currency', 'EUR', 'amount_new', 34.90,
                  'amount_old', 29.90, 'diff', 5, 'annual', 60, 'account_label', 'Mein Konto', 'head_id', 0), NULL)->'card';
    tp jsonb;
  BEGIN
    tp := c->'lines'->0->'params';
    -- Abschalten nur als Zusatz-Knopf (Bild und Text gleich); ein off_key am Bild gaebe den Knopf dort doppelt
    IF c->'picture'->>'template' <> 'progress' OR c->'picture' ? 'off_key'
       OR NOT (c->'extra_buttons' @> '[{"data": "cron_off:remind_price_up"}]'::jsonb)
       OR (c->'picture'->'data'->'headline'->>'value')::numeric <> 5 OR (c->'picture'->'data'->'headline'->>'sign')::boolean IS NOT TRUE
       OR c->'picture'->'data'->'rows'->0->'value' IS DISTINCT FROM tp->'new'
       OR c->'picture'->'data'->'rows'->0->'detail'->'params'->'old' IS DISTINCT FROM tp->'old'
       OR c->'picture'->'data'->'headline_note'->'params'->'per' IS DISTINCT FROM tp->'per'
       OR c->'picture'->'data'->'title'->'params'->>'account' <> 'Mein Konto'
       OR c->'picture'->'data'->'rows'->0->>'symbol' <> finance.fn_list_symbol('recurring', 'expense')
       OR c->'picture'->'caption'->'params'->'diff' IS DISTINCT FROM tp->'diff'
       OR c->'picture'->'caption'->'params'->'new' IS DISTINCT FROM tp->'new' THEN
      RAISE EXCEPTION 'FAIL [8 Bild = Text-Werte]: %', c->'picture'; END IF;
  END;
  RAISE NOTICE 'PASS fn_price_up_due [busy, aus, eine je Tag, groesste zuerst, ohne Chat, zweiter Lauf, Folgetag, Nachfrage, Karte, Bild = Text-Werte]';
END $$;
ROLLBACK;
