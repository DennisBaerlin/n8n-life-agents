-- tests/db/finance/test_fn_price_up_morning.sql
-- finance.fn_price_up_morning: alle Erhoehungen einer Person an einem Morgen, groesste zuerst, je mit offener Frage; fn_price_up_card: Text und
-- Bild aus denselben Werten. Zaehler, Nachfrage, gescheitertes Senden und Schalter: tests/db/finance/test_fn_morning_due.sql.
-- Erfundene Werte, self-contained.
BEGIN;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'pu', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__pu_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7601,'as_of','2026-10-23'),
    jsonb_build_object('person_id','__pu_p__','first_name','Petra','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',7602,'as_of','2026-10-23')))))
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
  v_acc int; v_acc2 int; v_stmt int; r_a int; r_b int; r_c int; v_res jsonb; v_q agent.chat_prompts%ROWTYPE;
BEGIN
  IF (SELECT person_id FROM agent.persons WHERE person_id = '__pu_o__') IS NULL THEN
    INSERT INTO agent.persons (person_id, full_name, role) VALUES ('__pu_o__', 'Olli Muster', 'owner'), ('__pu_p__', 'Petra Muster', 'partner')
    ON CONFLICT (person_id) DO NOTHING;
  END IF;
  DELETE FROM agent.chat_prompts WHERE chat_id IN ('7601', '7602');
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

  -- (1) beide Erhoehungen des Owners an einem Morgen, die groessere (Fitness, 60 EUR im Jahr) zuerst; die von Petras Konto gehoert Petra
  v_res := finance.fn_price_up_morning('{"person_id": "__pu_o__", "chat_id": "7601", "role": "owner"}');
  IF (SELECT array_agg(n.root_id ORDER BY o) FROM jsonb_array_elements(v_res) WITH ORDINALITY x(e, o)
        JOIN finance.price_up_notices n ON 'price_up:' || n.id = e->>'key') IS DISTINCT FROM ARRAY[r_a, r_b]
     OR EXISTS (SELECT 1 FROM finance.price_up_notices WHERE root_id = r_c) THEN RAISE EXCEPTION 'FAIL [1]: %', v_res; END IF;
  SELECT * INTO v_q FROM agent.chat_prompts WHERE chat_id = '7601' AND (payload->'item'->>'root_id')::int = r_a;
  IF v_q.kind <> 'price_up' OR v_q.status <> 'queued' OR v_q.agent <> 'agent.finance' OR jsonb_array_length(v_q.options) <> 2
     -- Owner: Abschalten als Knopf, keine Fusszeile
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_q.card->'lines') l WHERE l->>'key' = 'core.reminders.card_footer')
     OR v_q.card->'extra_buttons' IS DISTINCT FROM jsonb_build_array(jsonb_build_object('label_key', 'core.reminders.btn_off', 'data', 'cron_off:remind_price_up')) THEN
    RAISE EXCEPTION 'FAIL [1 Frage]: %', to_jsonb(v_q); END IF;
  -- (2) das Mitglied bekommt seine eigene, mit Fusszeile statt Knopf
  v_res := finance.fn_price_up_morning('{"person_id": "__pu_p__", "chat_id": "7602", "role": "partner"}');
  IF jsonb_array_length(v_res) <> 1 OR NOT EXISTS (SELECT 1 FROM agent.chat_prompts c, jsonb_array_elements(c.card->'lines') l
       WHERE c.chat_id = '7602' AND (c.payload->'item'->>'root_id')::int = r_c AND l->>'key' = 'core.reminders.card_footer') THEN
    RAISE EXCEPTION 'FAIL [2 Mitglied]: %', v_res; END IF;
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
  RAISE NOTICE 'PASS fn_price_up_morning [groesste zuerst, Mitglied, Karte, Bild = Text-Werte]';
END $$;
ROLLBACK;
