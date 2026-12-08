-- tests/db/finance/test_prop_wipe_e2e_vs_overviews.sql
-- Eigenschafts-Test des Finanz-Aufraeumens nach Testlaeufen gegen die Uebersichts-Sichten.
--   W1 Testdaten (Konten, Depot, Sparplan, Kredit, Versicherung, Immobilie, Rente) dazu, aufraeumen = Ausgangsstand
--   W2 Mit Lauf-Kennung bleibt der andere Lauf stehen
-- Namen und Betraege erfunden.
BEGIN;

CREATE FUNCTION pg_temp.sicht() RETURNS text LANGUAGE plpgsql AS $f$
DECLARE v_view text; v_rows text; v_out text := '';
BEGIN
  FOREACH v_view IN ARRAY ARRAY['account_overview', 'active_recurring_payments', 'monthly_cashflow_summary', 'loan_overview',
                                'loan_summary', 'networth_items', 'networth_by_asset_class', 'depot_holdings_overview',
                                'active_insurances', 'real_estate_overview', 'pension_overview', 'savings_goal_progress'] LOOP
    EXECUTE format('SELECT string_agg(to_jsonb(v)::text, '';'' ORDER BY to_jsonb(v)::text) FROM finance.%I v', v_view) INTO v_rows;
    v_out := v_out || v_view || ': ' || COALESCE(v_rows, '-') || E'\n';
  END LOOP;
  RETURN v_out;
END $f$;

CREATE FUNCTION pg_temp.welt(p_mark text) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE v_cash int; v_depot int; v_rp int; v_r jsonb;
BEGIN
  INSERT INTO finance.accounts (name, account_type, currency) VALUES (p_mark || ' Konto', 'cash', 'EUR') RETURNING id INTO v_cash;
  INSERT INTO finance.accounts (name, account_type, currency, settlement_account_id)
  VALUES (p_mark || ' Depot', 'stocks_depot', 'EUR', v_cash) RETURNING id INTO v_depot;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, description)
  VALUES (v_cash, 730, CURRENT_DATE, 'other', p_mark || ' Buchung');
  INSERT INTO finance.recurring_payments (account_id, name, amount, schedule_unit, first_payment_date, valid_from)
  VALUES (v_cash, p_mark || ' Sparrate', -35, 'month', CURRENT_DATE, CURRENT_DATE) RETURNING id INTO v_rp;
  INSERT INTO finance.savings_plans (name, depot_id, symbol, security_name, recurring_payment_id, status)
  VALUES (p_mark || ' Sparplan', v_depot, 'ZZZ', 'Beispielfonds', v_rp, 'active');
  INSERT INTO finance.pension (name, pension_type, status) VALUES (p_mark || ' Rente', 'ruerup', 'active');
  v_r := finance.fn_create_loan(jsonb_build_object('name', p_mark || ' Kredit', 'lender', 'Beispielbank', 'original_amount', '2600',
    'current_balance', '2600', 'disbursement_date', CURRENT_DATE::text, 'interest_rate', '7', 'monthly_annuity', '120',
    'schedule_day_of_month', '1', 'first_payment_date', CURRENT_DATE::text, 'debit_account_id', v_cash));
  IF NOT COALESCE((v_r->>'ok')::boolean, true) THEN RAISE EXCEPTION 'FAIL W setup Kredit: %', v_r; END IF;
  v_r := finance.fn_create_insurance(jsonb_build_object('name', p_mark || ' Haftpflicht', 'insurance_company', 'Beispiel AG',
    'annual_premium', '84', 'schedule_unit', 'year', 'schedule_day_of_month', '1', 'valid_from', CURRENT_DATE::text,
    'first_payment_date', CURRENT_DATE::text, 'debit_account_id', v_cash, 'recurring_amount', '-84'));
  IF NOT COALESCE((v_r->>'ok')::boolean, true) THEN RAISE EXCEPTION 'FAIL W setup Versicherung: %', v_r; END IF;
  v_r := finance.fn_create_real_estate(jsonb_build_object('name', p_mark || ' Garage', 'current_value', '9100'));
  IF NOT COALESCE((v_r->>'ok')::boolean, true) THEN RAISE EXCEPTION 'FAIL W setup Immobilie: %', v_r; END IF;
END $f$;

DO $$
DECLARE v_base text; v_one text; v_r jsonb;
BEGIN
  PERFORM pg_temp.welt('Beispiel');
  v_base := pg_temp.sicht();

  PERFORM pg_temp.welt('__E2E_laufa__');
  v_one := pg_temp.sicht();
  IF v_one = v_base THEN RAISE EXCEPTION 'FAIL W1: Testdaten sind auf der Lese-Seite unsichtbar'; END IF;
  PERFORM pg_temp.welt('__E2E_laufb__');

  -- W2
  v_r := finance.fn_clear_e2e_data('laufb');
  IF (v_r->>'loans')::int <> 1 OR (v_r->>'insurances')::int <> 1 OR pg_temp.sicht() <> v_one THEN
    RAISE EXCEPTION E'FAIL W2 %:\n%\nstatt\n%', v_r, pg_temp.sicht(), v_one; END IF;
  -- W1
  v_r := finance.fn_clear_e2e_data();
  IF (v_r->>'real_estate')::int <> 1 OR (v_r->>'pension')::int <> 1 OR pg_temp.sicht() <> v_base THEN
    RAISE EXCEPTION E'FAIL W1 %:\n%\nstatt\n%', v_r, pg_temp.sicht(), v_base; END IF;

  RAISE NOTICE 'PASS prop wipe e2e vs overviews';
END $$;

ROLLBACK;
