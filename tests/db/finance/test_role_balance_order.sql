-- tests/db/finance/test_role_balance_order.sql
-- Rollen-Perspektive des Dauerauftrags zum Ausgleich: Cron und Karte lesen unter finance_rw. Der Aufbau erreicht jeden Lese-Weg (Haushaltspersonen, offener Vorschlag,
--   Rest eines Auszugs, Sparplan, Kredit), das Ergebnis muss dem des Superusers gleichen.
-- Werte erfunden.
BEGIN;
UPDATE finance.accounts SET status = 'closed';
DO $$
DECLARE h int; k int; g int; v_want jsonb; r jsonb; n jsonb; v_id int; t date := CURRENT_DATE;
BEGIN
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__rbo_haus__', 'cash', 'EUR', 'active') RETURNING id INTO h;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__rbo_kueche__', 'cash', 'EUR', 'active') RETURNING id INTO k;
  INSERT INTO finance.accounts (name, account_type, currency, status, everyday_monthly) VALUES ('__rbo_giro__', 'cash', 'EUR', 'active', 0) RETURNING id INTO g;
  PERFORM finance.fn_add_recurring_payment(h, -900, 'Miete', 1::smallint, 'month', 3::smallint, '2020-01-03', '2020-01-01', NULL, NULL, NULL),
          finance.fn_add_recurring_payment(k, -300, 'Kita', 1::smallint, 'month', 3::smallint, '2020-01-03', '2020-01-01', NULL, NULL, NULL),
          finance.fn_add_recurring_payment(g, 5000, 'Gehalt', 1::smallint, 'month', 27::smallint, '2020-01-27', '2020-01-01', NULL, NULL, NULL),
          finance.fn_create_loan(jsonb_build_object('name', '__rbo_kredit__', 'lender', 'Beispielbank', 'current_balance', 9000, 'interest_rate', 0, 'monthly_annuity', 100,
                                                    'first_payment_date', (t + 5)::text, 'debit_account_id', h));
  v_id := finance.fn_add_recurring_payment(g, -500, 'Ausgleich', 1::smallint, 'month', 1::smallint, '2020-01-01', '2020-01-01', NULL, NULL, NULL);
  UPDATE finance.recurring_payments SET target_account_id = h WHERE id = v_id;
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count, unmatched_out, unmatched_in)
  VALUES (k, t - 40, t - 10, 0, 0, 'EUR', 1, 1, 0, 0);
  INSERT INTO finance.import_staging (batch_id, row_no, entity_type, payload, status, origin, chat_id)
  VALUES (gen_random_uuid(), 1, 'recurring_transfer', jsonb_build_object('from_account_id', k, 'to_account_id', h, 'amount', 10), 'staged', 'recurring_suggestion', '7871');
  v_want := finance.fn_balance_order_findings();
  IF jsonb_array_length(v_want->'items') <> 2 THEN RAISE EXCEPTION 'FAIL [Aufbau]: %', v_want; END IF;
  SET LOCAL ROLE finance_rw;
  r := finance.fn_balance_order_findings();
  n := finance.fn_balance_order_need(h, t + 10);
  RESET ROLE;
  IF r IS DISTINCT FROM v_want OR (n->>'outflow')::numeric IS DISTINCT FROM 1000 THEN RAISE EXCEPTION 'FAIL [finance_rw]: % / %', r, n; END IF;
  SET LOCAL ROLE finance_rw;
  INSERT INTO finance.balance_order_notices (account_id, direction, new_amount, source_account_id, person_id) VALUES (h, 'up', 1050, g, '__rbo_o__') RETURNING id INTO v_id;
  UPDATE finance.balance_order_notices SET ask_count = ask_count + 1 WHERE id = v_id;
  -- die Warnung „Geld wird knapp“ laeuft unter finance_rw und liest den Merker nur zu einer Frage von heute
  UPDATE finance.balance_order_notices SET told_on = core.fn_today(), ask_count = 1 WHERE id = v_id;
  IF finance.fn_balance_order_told(h) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [finance_rw ohne Merker]'; END IF;
  PERFORM core.fn_should_notify('finance:balance_order', v_id || ':1', interval '1 day');
  IF finance.fn_balance_order_told(h) IS DISTINCT FROM v_id || ':1' THEN RAISE EXCEPTION 'FAIL [finance_rw Merker]: %', finance.fn_balance_order_told(h); END IF;
  DELETE FROM finance.balance_order_notices WHERE id = v_id;
  RESET ROLE;
  RAISE NOTICE 'PASS [finance_rw]';
END $$;
ROLLBACK;
