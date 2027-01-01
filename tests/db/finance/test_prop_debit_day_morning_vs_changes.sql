-- tests/db/finance/test_prop_debit_day_morning_vs_changes.sql
-- Eigenschafts-Test: Fragen zum neuen Abbuchungstag (fn_debit_day_morning) gegen die Liste (fn_debit_day_changes).
--   P1 je Empfaenger genau seine Zeilen in der Reihenfolge der Liste; Merker und Frage tragen deren Tage
--   P2 danach steht keine davon mehr in der Liste
--   P3 am selben Tag kommt nichts Zweites
-- Werte erfunden.
BEGIN;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'dd', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__pdm_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7861,'as_of','2026-10-23'),
    jsonb_build_object('person_id','__pdm_p__','first_name','Petra','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',7862,'as_of','2026-10-23')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled) VALUES ('remind_debit_day', 'finance', 'household', TRUE)
ON CONFLICT (cron_key) DO UPDATE SET scope = excluded.scope;
INSERT INTO core.config (package, category, key, value) VALUES ('finance', 'cron_enable', 'remind_debit_day', 'true')
ON CONFLICT (category, key) DO UPDATE SET value = 'true';
INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply) VALUES ('debit_day', 'finance.fn_prompt_answer_debit_day', 'finance', 'supersede')
ON CONFLICT (kind) DO NOTHING;
-- die Belege liegen im Vorjahr; die Altersgrenze prueft test_fn_debit_day_changes.sql
UPDATE core.config SET value = '800' WHERE category = 'finance' AND key = 'spending_price_max_age_days';

DO $$
DECLARE
  y int := extract(year FROM CURRENT_DATE)::int - 1;
  v_acc int[]; v_stmt int; v_rp int; r record; v_res jsonb; v_pre jsonb; v_asked int := 0;
BEGIN
  INSERT INTO agent.persons (person_id, full_name, role) VALUES ('__pdm_o__', 'Olli Muster', 'owner'), ('__pdm_p__', 'Petra Muster', 'partner')
  ON CONFLICT (person_id) DO NOTHING;
  DELETE FROM agent.chat_prompts WHERE chat_id IN ('7861', '7862');
  v_acc := ARRAY[(finance.fn_create_account('{"name": "__pdm_giro__", "account_type": "cash", "currency": "EUR"}')->>'account_id')::int,
                 (finance.fn_create_account('{"name": "__pdm_petra__", "account_type": "cash", "currency": "EUR", "owner_person_id": "__pdm_p__"}')->>'account_id')::int];
  FOR r IN SELECT * FROM (VALUES ('Chor', 1, 13, 1, 1), ('Kegeln', 2, 2, 20, 1), ('Zeitung', 1, 20, 28, 3), ('Kursraum', 2, 15, 5, 2), ('Garten', 1, 27, 9, 1)) x(name, acct, plan, paid, every) LOOP
    v_rp := finance.fn_add_recurring_payment(v_acc[r.acct], -12.50, r.name, r.every::smallint, 'month', r.plan::smallint, make_date(y, 3, r.plan), make_date(y, 3, r.plan), NULL, NULL, NULL);
    INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count, unmatched_out, unmatched_in)
    VALUES (v_acc[r.acct], make_date(y, 3, 1), make_date(y, 6, 30), 0, 0, 'EUR', 2, 2, 0, 0) ON CONFLICT (account_id, period_end) DO UPDATE SET line_count = 2 RETURNING id INTO v_stmt;
    INSERT INTO finance.transactions (account_id, amount, transaction_date, category, recurring_payment_id, recurring_due_date, bank_statement_id)
    SELECT v_acc[r.acct], -12.50, make_date(y, mo, r.paid), 'other', v_rp, make_date(y, mo, r.plan), v_stmt FROM unnest(ARRAY[3, 3 + r.every]) mo;
  END LOOP;
  v_pre := finance.fn_debit_day_changes('{}'::jsonb)->'items';
  IF jsonb_array_length(v_pre) <> 5 THEN RAISE EXCEPTION 'FAIL setup: %', v_pre; END IF;

  FOR r IN SELECT * FROM (VALUES ('__pdm_o__', '7861', 'owner'), ('__pdm_p__', '7862', 'partner')) x(pid, chat, role) LOOP
    v_res := finance.fn_debit_day_morning(jsonb_build_object('person_id', r.pid, 'chat_id', r.chat, 'role', r.role));
    -- P1
    IF (SELECT jsonb_agg(x.i ORDER BY x.o) FROM (SELECT c.payload->'item' AS i, k.o FROM jsonb_array_elements(v_res) WITH ORDINALITY k(e, o)
          JOIN finance.debit_day_notices n ON 'debit_day:' || n.id = k.e->>'key' JOIN agent.chat_prompts c ON c.payload->>'subject' = n.id::text AND c.chat_id = r.chat
         WHERE n.person_id = r.pid AND n.root_id = (c.payload->'item'->>'root_id')::int AND n.due_date = (c.payload->'item'->>'due_date')::date
           AND n.old_day = (c.payload->'item'->>'old_day')::int AND n.new_day = (c.payload->'item'->>'new_day')::int) x)
       IS DISTINCT FROM (SELECT jsonb_agg(e ORDER BY o) FROM jsonb_array_elements(v_pre) WITH ORDINALITY y(e, o) WHERE e->>'recipient_person_id' = r.pid) THEN
      RAISE EXCEPTION 'FAIL P1 %: % statt %', r.pid, v_res, v_pre; END IF;
    v_asked := v_asked + jsonb_array_length(v_res);
    -- P2
    IF EXISTS (SELECT 1 FROM jsonb_array_elements(finance.fn_debit_day_changes('{}'::jsonb)->'items') e WHERE e->>'recipient_person_id' = r.pid) THEN
      RAISE EXCEPTION 'FAIL P2 %: steht noch in der Liste', r.pid; END IF;
    -- P3
    IF finance.fn_debit_day_morning(jsonb_build_object('person_id', r.pid, 'chat_id', r.chat, 'role', r.role)) <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL P3 %', r.pid; END IF;
  END LOOP;
  IF v_asked <> 5 THEN RAISE EXCEPTION 'FAIL: % Fragen fuer 5 Zeilen', v_asked; END IF;
  RAISE NOTICE 'PASS prop debit day morning vs changes [5 Zahlungen, P1-P3]';
END $$;
ROLLBACK;
