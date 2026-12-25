-- tests/db/finance/test_tax_expected_refund.sql
-- Erwartete Steuererstattung (finance.fn_tax_refund_expected): sie zaehlt in keiner Vorschau, bis das Geld da ist, und der
-- Kontoauszug hakt sie ab, auch wenn sie spaeter kommt als gedacht. Eine Nachzahlung zaehlt dagegen sofort.
-- Self-contained (BEGIN..ROLLBACK), Werte erfunden.
BEGIN;
DO $$
DECLARE
  t DATE := core.fn_today();
  v_a INT; v_rp INT; v_rp2 INT; v_res JSONB; v_low NUMERIC; v_base JSONB; v_p JSONB; f TEXT := '';
BEGIN
  v_a := (finance.fn_create_account(jsonb_build_object('name', '__t_tax_exp__', 'account_type', 'cash', 'currency', 'EUR',
            'account_number', 'DE02100100100006820101', 'opening_balance', 1000, 'opening_balance_date', t - 40))->>'account_id')::int;
  v_low := (SELECT min(x.bal) FROM finance.fn_account_projection(v_a, t, t + 60, 0) x);
  v_p := jsonb_build_object('person', 'joint', 'recipients', jsonb_build_array('Erika Mustermann', 'Max Mustermann'),
           'assessment_date', t - 24, 'account_name', '__t_tax_exp__', 'income_tax', jsonb_build_object('tax_year', 2025,
             'assessed', jsonb_build_object('total', 1000), 'paid', jsonb_build_array(1420), 'refunded', 0,
             'result_amount', 420, 'result_kind', 'refund'));
  v_res := finance.fn_import_tax_assessment(v_p);
  v_rp := (v_res->'payments'->0->>'recurring_payment_id')::int;
  IF v_rp IS NULL THEN RAISE EXCEPTION 'FAIL tax_expected_refund: nicht eingeplant %', v_res; END IF;

  -- 1) Vorschau unveraendert (Hoch- und Tiefststand)
  IF (SELECT max(x.bal) FROM finance.fn_account_projection(v_a, t, t + 60, 0) x) <> 1000
     OR (SELECT min(x.bal) FROM finance.fn_account_projection(v_a, t, t + 60, 0) x) <> v_low THEN
    f := f || E'\n1 Vorschau zaehlt die Erstattung mit'; END IF;

  -- 2) Auszug mit dem Eingang, drei Wochen nach dem Bescheid: abgehakt, kein Rest
  v_base := jsonb_build_object('account_number', 'DE02100100100006820101', 'currency', 'EUR', 'period_start', t - 39, 'period_end', t - 1,
              'opening_balance', 1000, 'closing_balance', 1420, 'lines', jsonb_build_array(
                jsonb_build_object('date', t - 10, 'amount', 420, 'counterparty', 'Finanzamt Musterstadt', 'purpose', 'Erstattung Einkommensteuer 2025')));
  v_res := finance.fn_statement_prepare(v_base);
  v_res := finance.fn_apply_bank_statement(v_base || jsonb_build_object('fingerprint', v_res->>'fingerprint'));
  IF (SELECT count(*) FROM finance.transactions x WHERE x.recurring_payment_id = v_rp AND x.amount = 420 AND x.transaction_date = t - 10) <> 1 THEN
    f := f || E'\n2 Eingang nicht als Erstattung gebucht: ' || left(v_res::text, 700); END IF;
  IF (SELECT b.balance FROM finance.account_balances b WHERE b.account_id = v_a) <> 1420 THEN f := f || E'\n2 Saldo'; END IF;

  -- 3) danach ist nichts mehr offen
  IF EXISTS (SELECT 1 FROM finance.fn_recurring_due_open(t - 90, t + 400) o WHERE o.recurring_payment_id = v_rp) THEN
    f := f || E'\n3 Erstattung noch offen'; END IF;

  -- 4) Gegenprobe: eine Nachzahlung senkt die Vorschau sofort
  v_res := finance.fn_import_tax_assessment(jsonb_set(jsonb_set(jsonb_set(jsonb_set(jsonb_set(v_p, '{income_tax,tax_year}', '2024'),
             '{income_tax,paid}', '[700]'), '{income_tax,result_amount}', '300'), '{income_tax,result_kind}', '"pay"'),
             '{income_tax,due_date}', to_jsonb((t + 9)::text)));
  IF (SELECT min(x.bal) FROM finance.fn_account_projection(v_a, t, t + 60, 0) x) <> 1120 THEN
    f := f || E'\n4 Nachzahlung fehlt in der Vorschau: ' || (SELECT min(x.bal) FROM finance.fn_account_projection(v_a, t, t + 60, 0) x) || left(v_res::text, 300); END IF;

  -- 5) eigenes Konto: zwei Erstattungen kommen fuenf Wochen spaeter in einer Ueberweisung, davor gleich viel fremdes Geld
  v_a := (finance.fn_create_account(jsonb_build_object('name', '__t_tax_exp2__', 'account_type', 'cash', 'currency', 'EUR',
            'account_number', 'DE25000000000000000004', 'opening_balance', 1000, 'opening_balance_date', t - 60))->>'account_id')::int;
  v_p := v_p || jsonb_build_object('account_name', '__t_tax_exp2__', 'assessment_date', t - 50);
  v_rp := (finance.fn_import_tax_assessment(jsonb_set(v_p, '{income_tax,tax_year}', '2023'))->'payments'->0->>'recurring_payment_id')::int;
  v_rp2 := (finance.fn_import_tax_assessment(jsonb_set(jsonb_set(jsonb_set(v_p, '{income_tax,tax_year}', '2022'),
              '{income_tax,paid}', '[1130.25]'), '{income_tax,result_amount}', '130.25'))->'payments'->0->>'recurring_payment_id')::int;
  v_base := jsonb_build_object('account_number', 'DE25000000000000000004', 'currency', 'EUR', 'period_start', t - 59, 'period_end', t - 1,
              'opening_balance', 1000, 'closing_balance', 1970.25, 'lines', jsonb_build_array(
                jsonb_build_object('date', t - 43, 'amount', 420, 'counterparty', 'Flohmarkt Muster', 'purpose', 'Verkauf'),
                jsonb_build_object('date', t - 5, 'amount', 550.25, 'counterparty', 'Finanzamt Musterstadt', 'purpose', 'Erstattung')));
  v_res := finance.fn_statement_prepare(v_base);
  v_res := finance.fn_apply_bank_statement(v_base || jsonb_build_object('fingerprint', v_res->>'fingerprint'));
  IF v_rp IS NULL OR v_rp2 IS NULL
     OR (SELECT array_agg(x.amount ORDER BY x.amount) FROM finance.transactions x WHERE x.recurring_payment_id IN (v_rp, v_rp2) AND x.transaction_date = t - 5)
        IS DISTINCT FROM ARRAY[130.25, 420]::numeric[] THEN f := f || E'\n5 zwei in einer Ueberweisung: ' || left(v_res::text, 700); END IF;
  IF (SELECT b.balance FROM finance.account_balances b WHERE b.account_id = v_a) <> 1970.25 THEN f := f || E'\n5 Saldo'; END IF;
  IF EXISTS (SELECT 1 FROM finance.fn_recurring_due_open(t - 90, t + 400) o WHERE o.recurring_payment_id IN (v_rp, v_rp2)) THEN
    f := f || E'\n5 noch offen'; END IF;

  IF f <> '' THEN RAISE EXCEPTION 'FAIL tax_expected_refund:%', f; END IF;
  RAISE NOTICE 'PASS [tax_expected_refund]';
END $$;
ROLLBACK;
