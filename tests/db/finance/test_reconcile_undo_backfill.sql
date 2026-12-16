-- tests/db/finance/test_reconcile_undo_backfill.sql
-- V047 (Abgleich-Zeilen fuer den Bestand nachtragen) gegen Altbestand ohne Zeilen:
--   Chat-Korrektur -> Zeile prev_known=false (geschuetzt, nicht ruecknehmbar); Chat-Abgleich ohne Differenz -> keine Zeile;
--   Auszug mit Rest-Korrektur -> Zeile am period_end mit Korrektur; Auszug nur mit Abweichung vor dem Zeitraum -> Zeile der
--   Abweichung, danach die Zeile am period_end ohne Buchung; Reihenfolge der ids = Ruecknahme-Reihenfolge.
--   Zweiter Lauf legt nichts an; Kontostaende, last_reconciled_*, Skips und Buchungen bleiben unveraendert; der juengste
--   Auszug laesst sich danach zuruecknehmen, die Korrekturen sind geschuetzt.
--   V047 wird per \ir eingebunden (dieselbe Datei wie beim Update); Uebergabe an die DO-Bloecke per set_config.
-- Alle Werte erfunden.
BEGIN;

DO $$
DECLARE
  d   DATE := core.fn_today();
  ps1 DATE := date_trunc('month', core.fn_today() - 90)::date;
  pe1 DATE := (date_trunc('month', core.fn_today() - 90) + interval '1 month - 1 day')::date;
  pe2 DATE := (date_trunc('month', core.fn_today() - 90) + interval '2 month - 1 day')::date;
  v_iban TEXT := 'DE29000000000000000029';
  v_a INT; v_b INT; v_res JSONB; v_stmt JSONB;
BEGIN
  -- Konto A: Chat-Abgleich mit Differenz, danach einer ohne Differenz
  v_a := (finance.fn_create_account('{"name":"__t_rub_bar__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_a, 300, d - 30, 'other');
  v_res := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 280, 'reconciliation_date', (d - 20)::text));
  IF v_res->>'reconciliation_tx_id' IS NULL THEN RAISE EXCEPTION 'SETUP A1: %', v_res; END IF;
  v_res := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 280, 'reconciliation_date', (d - 10)::text));
  IF v_res->>'reconciliation_tx_id' IS NOT NULL THEN RAISE EXCEPTION 'SETUP A2: %', v_res; END IF;

  -- Konto B: Auszug 1 mit Rest-Korrektur, Auszug 2 nur mit Abweichung vor dem Zeitraum
  v_b := (finance.fn_create_account(jsonb_build_object('name', '__t_rub_giro__', 'account_type', 'cash',
            'account_number', v_iban, 'opening_balance', '200', 'opening_balance_date', (ps1 - 1)::text))->>'account_id')::int;
  v_stmt := jsonb_build_object('account_number', v_iban, 'currency', 'EUR', 'period_start', ps1, 'period_end', pe1,
              'opening_balance', 200, 'closing_balance', 170,
              'lines', jsonb_build_array(jsonb_build_object('date', ps1 + 3, 'amount', -30, 'counterparty', 'Kiosk Test')));
  v_res := finance.fn_statement_prepare(v_stmt);
  v_res := finance.fn_apply_bank_statement(v_stmt || jsonb_build_object('fingerprint', v_res->>'fingerprint'));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP B1: %', v_res; END IF;
  v_stmt := jsonb_build_object('account_number', v_iban, 'currency', 'EUR', 'period_start', pe1 + 1, 'period_end', pe2,
              'opening_balance', 165, 'closing_balance', 165, 'lines', '[]'::jsonb);
  v_res := finance.fn_statement_prepare(v_stmt);
  IF (v_res->>'drift')::numeric IS DISTINCT FROM -5 OR (v_res->>'lump')::numeric IS DISTINCT FROM 0 THEN
    RAISE EXCEPTION 'SETUP B2 prepare: %', v_res; END IF;
  v_res := finance.fn_apply_bank_statement(v_stmt || jsonb_build_object('fingerprint', v_res->>'fingerprint'));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP B2: %', v_res; END IF;

  -- Altbestand: keine Abgleich-Zeilen
  DELETE FROM finance.reconciliations WHERE account_id IN (v_a, v_b);
  PERFORM set_config('test.rub_a', v_a::text, true);
  PERFORM set_config('test.rub_b', v_b::text, true);
  PERFORM set_config('test.rub_before', (
    SELECT jsonb_build_object(
      'acc', (SELECT jsonb_agg(jsonb_build_array(a.id, a.last_reconciled_at, a.last_reconciled_balance, b.balance) ORDER BY a.id)
              FROM finance.accounts a JOIN finance.account_balances b ON b.account_id = a.id WHERE a.id IN (v_a, v_b)),
      'tx', (SELECT jsonb_agg(jsonb_build_array(t.id, t.amount, t.transaction_date) ORDER BY t.id)
             FROM finance.transactions t WHERE t.account_id IN (v_a, v_b)),
      'skips', (SELECT count(*) FROM finance.recurring_payment_skips) + (SELECT count(*) FROM finance.interest_skips)))::text, true);
END $$;

\ir ../../../packages/finance/db/migrations/V047__reconciliations_backfill.sql

DO $$
DECLARE
  v_a INT := current_setting('test.rub_a')::int;
  v_b INT := current_setting('test.rub_b')::int;
  v_rows JSONB; v_now JSONB; v_s1 INT; v_s2 INT;
BEGIN
  SELECT id INTO v_s1 FROM finance.bank_statements WHERE account_id = v_b ORDER BY period_end LIMIT 1;
  SELECT id INTO v_s2 FROM finance.bank_statements WHERE account_id = v_b ORDER BY period_end DESC LIMIT 1;

  -- Konto A: genau eine Zeile, Altbestand ohne Stand davor, auf die Korrektur
  SELECT jsonb_agg(to_jsonb(r) ORDER BY r.id) INTO v_rows FROM finance.reconciliations r WHERE r.account_id = v_a;
  IF jsonb_array_length(v_rows) <> 1 OR (v_rows->0->>'prev_known')::boolean IS DISTINCT FROM false
     OR v_rows->0->>'reconciliation_tx_id' IS NULL OR v_rows->0->>'bank_statement_id' IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL Konto A: %', v_rows; END IF;

  -- Konto B: Auszug 1 (Rest-Korrektur), Auszug 2 Abweichung, Auszug 2 Schluss ohne Buchung - in dieser Reihenfolge
  SELECT jsonb_agg(jsonb_build_array(r.bank_statement_id, r.reconciliation_tx_id IS NOT NULL, r.confirmed_balance, r.prev_known)
                   ORDER BY r.id) INTO v_rows FROM finance.reconciliations r WHERE r.account_id = v_b;
  IF v_rows IS DISTINCT FROM jsonb_build_array(
       jsonb_build_array(v_s1, true, 170.00, true),
       jsonb_build_array(v_s2, true, NULL, true),
       jsonb_build_array(v_s2, false, 165.00, true)) THEN
    RAISE EXCEPTION 'FAIL Konto B Zeilen/Reihenfolge: %', v_rows; END IF;
  RAISE NOTICE 'PASS V047 legt die Zeilen in Ruecknahme-Reihenfolge an';

  -- nichts sonst geaendert
  SELECT jsonb_build_object(
      'acc', (SELECT jsonb_agg(jsonb_build_array(a.id, a.last_reconciled_at, a.last_reconciled_balance, b.balance) ORDER BY a.id)
              FROM finance.accounts a JOIN finance.account_balances b ON b.account_id = a.id WHERE a.id IN (v_a, v_b)),
      'tx', (SELECT jsonb_agg(jsonb_build_array(t.id, t.amount, t.transaction_date) ORDER BY t.id)
             FROM finance.transactions t WHERE t.account_id IN (v_a, v_b)),
      'skips', (SELECT count(*) FROM finance.recurring_payment_skips) + (SELECT count(*) FROM finance.interest_skips))
  INTO v_now;
  IF v_now IS DISTINCT FROM current_setting('test.rub_before')::jsonb THEN
    RAISE EXCEPTION 'FAIL V047 aendert Bestand: % vs %', v_now, current_setting('test.rub_before'); END IF;
  PERFORM set_config('test.rub_count', (SELECT count(*) FROM finance.reconciliations)::text, true);
  RAISE NOTICE 'PASS V047 aendert keinen Kontostand, keine Buchung, keinen Skip';
END $$;

\ir ../../../packages/finance/db/migrations/V047__reconciliations_backfill.sql

DO $$
DECLARE
  v_a INT := current_setting('test.rub_a')::int;
  v_b INT := current_setting('test.rub_b')::int;
  v_res JSONB; v_tx INT;
BEGIN
  IF (SELECT count(*) FROM finance.reconciliations) <> current_setting('test.rub_count')::bigint THEN
    RAISE EXCEPTION 'FAIL zweiter Lauf legt Zeilen an'; END IF;
  RAISE NOTICE 'PASS zweiter Lauf legt nichts an';

  -- Altbestand Chat: geschuetzt, nicht ruecknehmbar
  SELECT reconciliation_tx_id INTO v_tx FROM finance.reconciliations WHERE account_id = v_a;
  v_res := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_tx));
  IF v_res->>'code' IS DISTINCT FROM 'reconciliation_booking' OR (v_res->>'undoable')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL Konto A void_transaction: %', v_res; END IF;
  v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_a));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'code' IS DISTINCT FROM 'not_undoable' THEN
    RAISE EXCEPTION 'FAIL Konto A Ruecknahme: %', v_res; END IF;

  -- juengster Auszug geht zurueck wie vorher, danach ist Auszug 1 der juengste und seine Korrektur geschuetzt
  v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_b));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR v_res->>'kind' IS DISTINCT FROM 'statement'
     OR finance.fn_get_balance(v_b) IS DISTINCT FROM 170.00
     OR (SELECT count(*) FROM finance.bank_statements WHERE account_id = v_b) <> 1 THEN
    RAISE EXCEPTION 'FAIL Konto B Ruecknahme: %', v_res; END IF;
  SELECT reconciliation_tx_id INTO v_tx FROM finance.reconciliations WHERE account_id = v_b;
  v_res := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_tx));
  IF v_res->>'code' IS DISTINCT FROM 'reconciliation_booking' OR (v_res->>'latest')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL Konto B Korrektur Auszug 1: %', v_res; END IF;
  RAISE NOTICE 'PASS nach V047: Altbestand geschuetzt, juengster Auszug zuruecknehmbar';
END $$;

ROLLBACK;
