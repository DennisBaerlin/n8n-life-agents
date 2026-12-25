-- tests/db/finance/test_fn_create_recurring_payment_anchor.sql
-- finance.fn_create_recurring_payment: passt first_payment_date nicht zum festen Monatstag (schedule_day_of_month), verankert
-- die fn auf den ersten Termin >= first_payment_date mit diesem Tag (dasselbe Raster wie finance.fn_schedule_occurrences);
-- valid_from ohne eigene Angabe folgt dem verankerten Termin. Probelauf (effective) und Write zeigen dasselbe Datum.
--   1) vor / gleich / nach dem Monatstag, -1 (Monatsletzter), -2 (vorletzter Tag), ohne Monatstag (Anker bleibt)
--   2) explizites valid_from bleibt unveraendert
--   3) effective meldet first_payment_date und valid_from so, wie sie gespeichert werden
-- Self-contained (BEGIN..ROLLBACK).
BEGIN;
DO $$
DECLARE
  v_acct int;
  v_res  jsonb;
  v_case record;
  v_rp   record;
BEGIN
  INSERT INTO finance.accounts (name, account_type) VALUES ('__t_anchor_giro', 'cash') RETURNING id INTO v_acct;

  FOR v_case IN SELECT * FROM (VALUES
      ('nach dem Tag',    '2026-11-12', '1',  '2026-12-01'),
      ('gleich dem Tag',  '2026-11-01', '1',  '2026-11-01'),
      ('vor dem Tag',     '2026-11-12', '15', '2026-11-15'),
      ('Monatsletzter',   '2026-11-12', '-1', '2026-11-30'),
      ('am Monatsletzten','2026-11-30', '-1', '2026-11-30'),
      ('vorletzter Tag',  '2026-11-30', '-2', '2026-12-30'),
      ('ohne Monatstag',  '2026-11-12', '',   '2026-11-12')
    ) AS t(label, first_in, dom, expected)
  LOOP
    v_res := finance.fn_create_recurring_payment(jsonb_build_object(
      'name', '__t_anchor ' || v_case.label, 'account_id', v_acct, 'direction', 'income', 'amount', 100,
      'schedule_unit', 'month', 'schedule_day_of_month', v_case.dom, 'first_payment_date', v_case.first_in));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN
      RAISE EXCEPTION 'FAIL [1 %] Write abgelehnt: %', v_case.label, v_res; END IF;
    SELECT first_payment_date, valid_from INTO v_rp FROM finance.recurring_payments
     WHERE id = (v_res->>'recurring_payment_id')::int;
    IF v_rp.first_payment_date IS DISTINCT FROM v_case.expected::date THEN
      RAISE EXCEPTION 'FAIL [1 %] first_payment_date % statt %', v_case.label, v_rp.first_payment_date, v_case.expected; END IF;
    IF v_rp.valid_from IS DISTINCT FROM v_case.expected::date THEN
      RAISE EXCEPTION 'FAIL [1 %] valid_from % statt % (folgt dem verankerten Termin)', v_case.label, v_rp.valid_from, v_case.expected; END IF;
    IF v_res->'effective'->>'first_payment_date' IS DISTINCT FROM v_case.expected
       OR v_res->'effective'->>'valid_from' IS DISTINCT FROM v_case.expected THEN
      RAISE EXCEPTION 'FAIL [3 %] effective % meldet nicht das gespeicherte Datum %', v_case.label, v_res->'effective', v_case.expected; END IF;
  END LOOP;
  RAISE NOTICE 'PASS [1+3] Verankerung auf den Monatstag (vor/gleich/nach, -1, -2, ohne), effective = gespeichert';

  -- (2) explizites valid_from bleibt
  v_res := finance.fn_create_recurring_payment(jsonb_build_object(
    'name', '__t_anchor explizit', 'account_id', v_acct, 'direction', 'income', 'amount', 100,
    'schedule_unit', 'month', 'schedule_day_of_month', 1, 'first_payment_date', '2026-11-12', 'valid_from', '2026-11-20'));
  SELECT first_payment_date, valid_from INTO v_rp FROM finance.recurring_payments WHERE id = (v_res->>'recurring_payment_id')::int;
  IF v_rp.first_payment_date IS DISTINCT FROM '2026-12-01'::date OR v_rp.valid_from IS DISTINCT FROM '2026-11-20'::date THEN
    RAISE EXCEPTION 'FAIL [2] explizites valid_from: first % valid_from %', v_rp.first_payment_date, v_rp.valid_from; END IF;
  RAISE NOTICE 'PASS [2] explizites valid_from bleibt, nur der Anker wandert';
END $$;
ROLLBACK;

-- "ab Ende Februar" und "immer am 1." ohne genanntes Datum: Zahltag und Start gehoeren zusammen, in allen vier Anlege-Werkzeugen
BEGIN;
DO $$
DECLARE
  v_acct int; v_two int; v_dep int; r jsonb; v_rp int; v_1st date := (date_trunc('month', core.fn_today() - 1) + interval '1 month')::date;
  v_feb date := core.fn_resolve_future_date('end of next february');
BEGIN
  INSERT INTO finance.accounts (name, account_type) VALUES ('__t_anchor_g', 'cash') RETURNING id INTO v_acct;
  INSERT INTO finance.accounts (name, account_type) VALUES ('__t_anchor_t', 'cash') RETURNING id INTO v_two;
  INSERT INTO finance.accounts (name, account_type, settlement_account_id) VALUES ('__t_anchor_d', 'crypto_depot', v_acct) RETURNING id INTO v_dep;

  r := finance.fn_create_recurring_payment(jsonb_build_object('name', '__t_anchor feb', 'account_id', v_acct, 'direction', 'expense', 'amount', 50,
         'schedule_unit', 'month', 'first_payment_date', 'end of next february', 'schedule_day_of_month', '-1'));
  v_rp := (r->>'recurring_payment_id')::int;
  IF ARRAY(SELECT o.d FROM finance.recurring_payments x, finance.fn_schedule_occurrences(x.first_payment_date, x.schedule_interval, x.schedule_unit,
             x.schedule_day_of_month, x.schedule_days_of_month, x.valid_from, v_feb + 62) o(d) WHERE x.id = v_rp ORDER BY 1)
     IS DISTINCT FROM ARRAY[v_feb, v_feb + 31, v_feb + 61] THEN
    RAISE EXCEPTION 'FAIL [Ende Februar, dann 31.03. und 30.04.]: %', r; END IF;

  -- nur der Zahltag genannt: today + Tag 1 = der naechste 1.
  r := finance.fn_create_recurring_payment(jsonb_build_object('name', '__t_anchor p', 'account_id', v_acct, 'direction', 'expense', 'amount', 900,
         'schedule_unit', 'month', 'first_payment_date', 'today', 'schedule_day_of_month', '1'));
  IF (r->'effective'->>'first_payment_date')::date IS DISTINCT FROM v_1st THEN RAISE EXCEPTION 'FAIL [Zahlung: %]', r; END IF;
  r := finance.fn_create_recurring_transfer(jsonb_build_object('name', '__t_anchor u', 'from_account_id', v_acct, 'to_account_id', v_two, 'amount', 100,
         'schedule_unit', 'month', 'first_payment_date', 'today', 'schedule_day_of_month', '1'));
  IF (r->'effective'->>'first_payment_date')::date IS DISTINCT FROM v_1st THEN RAISE EXCEPTION 'FAIL [Uebertrag: %]', r; END IF;
  r := finance.fn_create_savings_plan(jsonb_build_object('name', '__t_anchor s', 'depot_name', '__t_anchor_d', 'symbol', 'TSTC', 'security_name', 'Testcoin', 'amount', 100,
         'schedule_unit', 'month', 'first_payment_date', 'today', 'schedule_day_of_month', '1'));
  IF (r->'effective'->>'first_payment_date')::date IS DISTINCT FROM v_1st THEN RAISE EXCEPTION 'FAIL [Sparplan: %]', r; END IF;
  r := finance.fn_create_loan(jsonb_build_object('name', '__t_anchor k', 'lender', 'Testbank', 'original_amount', 10000, 'interest_rate', 3, 'monthly_annuity', 200,
         'debit_account_id', v_acct, 'first_payment_date', 'today', 'schedule_day_of_month', '1'));
  IF (r->'effective'->>'first_payment_date')::date IS DISTINCT FROM v_1st THEN RAISE EXCEPTION 'FAIL [Kredit: %]', r; END IF;

  -- rueckblickend ("Ende Februar gekauft"): nie ein geratenes Jahr buchen
  r := finance.fn_book_transaction(jsonb_build_object('account_id', v_acct, 'account_name', '__t_anchor_g', 'amount', -500, 'transaction_date', 'end of next february', 'description', 'x'));
  IF r->>'code' IS DISTINCT FROM 'invalid_date' THEN RAISE EXCEPTION 'FAIL [Buchung darf kein Jahr raten: %]', r; END IF;
  RAISE NOTICE 'PASS [Zahltag ohne Datum, Monatsende, rueckblickend]';
END $$;
ROLLBACK;
