-- tests/db/finance/test_prop_price_up_morning_vs_increases.sql
-- Eigenschafts-Test: Meldungen "Preis gestiegen" (fn_price_up_morning) gegen die Liste der Erhoehungen (fn_price_increases).
--   P1 je Empfaenger genau seine Erhoehungen in der Reihenfolge der Liste; Merker und Frage tragen deren Betraege
--   P2 danach steht keine davon mehr in der Liste
--   P3 am selben Tag kommt nichts Zweites
-- Werte erfunden.
BEGIN;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'pu', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__ppd_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7841,'as_of','2026-10-23'),
    jsonb_build_object('person_id','__ppd_p__','first_name','Petra','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',7842,'as_of','2026-10-23')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled) VALUES ('remind_price_up', 'finance', 'household', TRUE)
ON CONFLICT (cron_key) DO UPDATE SET scope = excluded.scope;
INSERT INTO core.config (package, category, key, value) VALUES ('finance', 'cron_enable', 'remind_price_up', 'true')
ON CONFLICT (category, key) DO UPDATE SET value = 'true';
INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply) VALUES ('price_up', 'finance.fn_prompt_answer_price_up', 'finance', 'supersede')
ON CONFLICT (kind) DO NOTHING;

DO $$
DECLARE
  t date := current_date;
  v_o int; v_p int; v_stmt_o int; v_stmt_p int; v_rp int; r record; v_res jsonb; v_pre jsonb;
  v_total int; v_asked int := 0;
BEGIN
  INSERT INTO agent.persons (person_id, full_name, role) VALUES ('__ppd_o__', 'Olli Muster', 'owner'), ('__ppd_p__', 'Petra Muster', 'partner')
  ON CONFLICT (person_id) DO NOTHING;
  DELETE FROM agent.chat_prompts WHERE chat_id IN ('7841', '7842');
  DELETE FROM finance.price_up_notices;
  v_o := (finance.fn_create_account(jsonb_build_object('name', '__ppd_giro__', 'account_type', 'cash', 'currency', 'EUR',
            'opening_balance', '4600', 'opening_balance_date', to_char(t - 380, 'YYYY-MM-DD')))->>'account_id')::int;
  v_p := (finance.fn_create_account(jsonb_build_object('name', '__ppd_petra__', 'account_type', 'cash', 'currency', 'EUR',
            'owner_person_id', '__ppd_p__', 'opening_balance', '730', 'opening_balance_date', to_char(t - 380, 'YYYY-MM-DD')))->>'account_id')::int;
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency,
                                       line_count, matched_count, unmatched_out, unmatched_in)
  VALUES (v_o, t - 40, t - 5, 0, 0, 'EUR', 0, 0, 0, 0) RETURNING id INTO v_stmt_o;
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency,
                                       line_count, matched_count, unmatched_out, unmatched_in)
  VALUES (v_p, t - 40, t - 5, 0, 0, 'EUR', 0, 0, 0, 0) RETURNING id INTO v_stmt_p;
  FOR r IN SELECT * FROM (VALUES ('Beispiel-Chor', v_o, v_stmt_o, 14.20, 17.80), ('Beispiel-Cloud', v_o, v_stmt_o, 6.45, 8.95),
                                 ('Beispiel-Kursraum', v_o, v_stmt_o, 51.00, 59.50), ('Beispiel-Garten', v_p, v_stmt_p, 22.30, 24.90),
                                 ('Beispiel-Magazin', v_p, v_stmt_p, 7.60, 11.10)) x(name, acct, stmt, old, new) LOOP
    INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
    VALUES (r.name, r.acct, -r.old, 'month', t - 150, t - 150) RETURNING id INTO v_rp;
    PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', v_rp, 'due_date', t - 60));
    PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', v_rp, 'due_date', t - 30, 'amount', r.new));
    UPDATE finance.transactions SET bank_statement_id = r.stmt WHERE recurring_payment_id = v_rp;
  END LOOP;
  v_total := jsonb_array_length(finance.fn_price_increases('{}'::jsonb)->'items');
  IF v_total <> 5 THEN RAISE EXCEPTION 'FAIL setup: % Erhoehungen', finance.fn_price_increases('{}'::jsonb); END IF;

  v_pre := finance.fn_price_increases('{}'::jsonb)->'items';
  FOR r IN SELECT * FROM (VALUES ('__ppd_o__', '7841', 'owner'), ('__ppd_p__', '7842', 'partner')) x(pid, chat, role) LOOP
    v_res := finance.fn_price_up_morning(jsonb_build_object('person_id', r.pid, 'chat_id', r.chat, 'role', r.role));
    -- P1
    IF (SELECT jsonb_agg(x.i ORDER BY x.o) FROM (SELECT c.payload->'item' AS i, k.o, n.id, c.chat_id FROM jsonb_array_elements(v_res) WITH ORDINALITY k(e, o)
          JOIN finance.price_up_notices n ON 'price_up:' || n.id = k.e->>'key' JOIN agent.chat_prompts c ON c.payload->>'subject' = n.id::text AND c.chat_id = r.chat
         WHERE n.person_id = r.pid AND n.root_id = (c.payload->'item'->>'root_id')::int AND n.due_date = (c.payload->'item'->>'due_date')::date
           AND n.amount_cents = ((c.payload->'item'->>'amount_new')::numeric * 100)::bigint
           AND n.amount_old_cents = ((c.payload->'item'->>'amount_old')::numeric * 100)::bigint) x)
       IS DISTINCT FROM (SELECT jsonb_agg(e ORDER BY o) FROM jsonb_array_elements(v_pre) WITH ORDINALITY y(e, o) WHERE e->>'recipient_person_id' = r.pid) THEN
      RAISE EXCEPTION 'FAIL P1 %: % statt %', r.pid, v_res, v_pre; END IF;
    v_asked := v_asked + jsonb_array_length(v_res);
    -- P2
    IF EXISTS (SELECT 1 FROM jsonb_array_elements(finance.fn_price_increases('{}'::jsonb)->'items') e WHERE e->>'recipient_person_id' = r.pid) THEN
      RAISE EXCEPTION 'FAIL P2 %: steht noch in der Liste', r.pid; END IF;
    -- P3
    IF finance.fn_price_up_morning(jsonb_build_object('person_id', r.pid, 'chat_id', r.chat, 'role', r.role)) <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL P3 %', r.pid; END IF;
  END LOOP;
  IF v_asked <> v_total OR (SELECT count(*) FROM finance.price_up_notices WHERE ask_count = 1) <> v_total THEN
    RAISE EXCEPTION 'FAIL: % Meldungen fuer % Erhoehungen', v_asked, v_total; END IF;
  RAISE NOTICE 'PASS prop price up morning vs increases [% Erhoehungen, P1-P3]', v_total;
END $$;

ROLLBACK;
