-- tests/db/finance/test_fn_loan_end_kind.sql
-- finance.fn_loan_end_kind: Ende-Typ eines Kredits (full / final / NULL) + may_refinance.
--   [1] reine Lagen: Volltilgung (ohne Laufzeitende, vor dem Laufzeitende, Laufzeitende vergangen), Schlussrate (ohne
--       Zinsbindung, Bindung endet vorher, Bindung endet mit/nach der Laufzeit -> may_refinance), pausiert, Rate <= Zins,
--       Schlussrate mit Laufzeitende in der Vergangenheit, IMMUTABLE.
--   [2] Gleichheit mit der Mini-App (fn_app_screen_loans rechnet payoff_ok/final_rate noch selbst; loan_overview rechnet
--       mit current_date): full <-> Aufklapp-Zeile d_payoff, final <-> Schlussrate (Wert d_final_value im Aufklappen
--       bzw. Untertitel rate_line_final, solange beide Bildschirm-Staende im Umlauf sind), sonst keins von beiden.
--       Zeile per Name gesucht: label ist Text oder Konto-Wert {kind:'account', name}.
-- Werte erfunden. Self-contained (BEGIN..ROLLBACK).
BEGIN;
DO $$
DECLARE
  t date := DATE '2026-06-15';
  r record;
BEGIN
  r := finance.fn_loan_end_kind('active', NULL, t + 60, NULL, NULL, t);
  IF r.end_kind IS DISTINCT FROM 'full' OR r.may_refinance THEN RAISE EXCEPTION 'FAIL [1a] ohne Laufzeitende: %', r; END IF;
  r := finance.fn_loan_end_kind('active', t + 400, t + 60, 0, NULL, t);
  IF r.end_kind IS DISTINCT FROM 'full' THEN RAISE EXCEPTION 'FAIL [1b] Tilgung vor Laufzeitende: %', r; END IF;
  r := finance.fn_loan_end_kind('active', t - 10, t + 60, NULL, NULL, t);
  IF r.end_kind IS DISTINCT FROM 'full' THEN RAISE EXCEPTION 'FAIL [1c] Laufzeitende vergangen: %', r; END IF;
  r := finance.fn_loan_end_kind('active', t + 60, NULL, -5000, NULL, t);
  IF r.end_kind IS DISTINCT FROM 'final' OR r.may_refinance IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL [1d] Schlussrate ohne Zinsbindung -> gemeldet: %', r; END IF;
  r := finance.fn_loan_end_kind('active', t + 60, t + 900, -5000, t + 30, t);
  IF r.end_kind IS DISTINCT FROM 'final' OR r.may_refinance IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL [1e] Bindung endet vorher: %', r; END IF;
  r := finance.fn_loan_end_kind('active', t + 60, NULL, -5000, t + 60, t);
  IF r.end_kind IS DISTINCT FROM 'final' OR r.may_refinance IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL [1f] Bindung endet mit der Laufzeit -> may_refinance: %', r; END IF;
  r := finance.fn_loan_end_kind('active', t + 60, NULL, -5000, t + 900, t);
  IF r.may_refinance IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [1g] Bindung nach der Laufzeit: %', r; END IF;
  r := finance.fn_loan_end_kind('paused', t + 60, NULL, -5000, NULL, t);
  IF r.end_kind IS NOT NULL THEN RAISE EXCEPTION 'FAIL [1h] pausiert: %', r; END IF;
  r := finance.fn_loan_end_kind('active', NULL, NULL, NULL, NULL, t);
  IF r.end_kind IS NOT NULL OR r.may_refinance IS NOT NULL THEN RAISE EXCEPTION 'FAIL [1i] Rate <= Zins: %', r; END IF;
  r := finance.fn_loan_end_kind('active', t - 1, NULL, -5000, NULL, t);
  IF r.end_kind IS NOT NULL THEN RAISE EXCEPTION 'FAIL [1j] Schlussrate in der Vergangenheit: %', r; END IF;
  r := finance.fn_loan_end_kind('active', t + 60, NULL, 0, NULL, t);
  IF r.end_kind IS NOT NULL THEN RAISE EXCEPTION 'FAIL [1k] Rest 0 ohne Tilgungsende: %', r; END IF;
  IF (SELECT provolatile FROM pg_proc WHERE proname = 'fn_loan_end_kind' AND pronamespace = 'finance'::regnamespace) <> 'i' THEN
    RAISE EXCEPTION 'FAIL [1l] IMMUTABLE'; END IF;
  RAISE NOTICE 'PASS [1] fn_loan_end_kind Lagen';
END $$;

DO $$
DECLARE
  t date := CURRENT_DATE;
  v_giro int; v_full int; v_final int; v_none int; v_s jsonb; v_it jsonb; v_lo record; v_k text; v_app text;
  v_ids int[]; v_names text[] := ARRAY['__lek_full__', '__lek_final__', '__lek_none__'];
  i int;
BEGIN
  INSERT INTO agent.persons (person_id, full_name, role) VALUES ('lek_owner', 'Owner Beispiel', 'owner');
  v_giro := (finance.fn_create_account('{"name":"__lek_giro__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_full := (finance.fn_create_loan(jsonb_build_object('name', '__lek_full__', 'lender', 'Bank', 'current_balance', 1000,
            'interest_rate', 2, 'monthly_annuity', 100, 'first_payment_date', (t + 5)::text, 'debit_account_id', v_giro,
            'term_end_date', (t + interval '5 years')::date::text))->>'loan_id')::int;
  v_final := (finance.fn_create_loan(jsonb_build_object('name', '__lek_final__', 'lender', 'Bank', 'current_balance', 10000,
            'interest_rate', 2, 'monthly_annuity', 100, 'first_payment_date', (t + 5)::text, 'debit_account_id', v_giro,
            'term_end_date', (t + interval '2 years')::date::text))->>'loan_id')::int;
  -- kein absehbares Ende: pausiert (Rate <= Zins lehnt fn_create_loan schon ab)
  v_none := (finance.fn_create_loan(jsonb_build_object('name', '__lek_none__', 'lender', 'Bank', 'current_balance', 1000,
            'interest_rate', 2, 'monthly_annuity', 100, 'first_payment_date', (t + 5)::text, 'debit_account_id', v_giro))->>'loan_id')::int;
  UPDATE finance.loans SET status = 'paused' WHERE id = v_none;
  v_ids := ARRAY[v_full, v_final, v_none];
  v_s := finance.fn_app_screen_loans(jsonb_build_object('person_id', 'lek_owner'))->'sections'->0;
  FOR i IN 1..3 LOOP
    SELECT * INTO v_lo FROM finance.loan_overview WHERE id = v_ids[i];
    SELECT it INTO v_it FROM jsonb_array_elements(v_s->'items') it
     WHERE COALESCE(it->'label'->>'name', it->>'label') = v_names[i];
    IF v_it IS NULL THEN RAISE EXCEPTION 'FAIL [2] % fehlt in der Mini-App: %', v_names[i], v_s; END IF;
    v_k := (finance.fn_loan_end_kind(v_lo.status, v_lo.term_end_date, v_lo.payoff_date_projected,
              v_lo.balance_at_term_end_projected, v_lo.interest_rate_fixed_until, t)).end_kind;
    v_app := CASE WHEN EXISTS (SELECT 1 FROM jsonb_array_elements(v_it->'details') d
                                WHERE d->'label'->>'value' = 'finance.app.loans.d_payoff') THEN 'full'
                  WHEN v_it->'sub'->>'value' = 'finance.app.loans.rate_line_final'
                    OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_it->'details') d
                                WHERE d->'value'->>'value' = 'finance.app.loans.d_final_value') THEN 'final' END;
    IF v_app IS DISTINCT FROM v_k OR v_k IS DISTINCT FROM (ARRAY['full', 'final', NULL])[i] THEN
      RAISE EXCEPTION 'FAIL [2] % Ende-Typ % passt nicht zur Mini-App % (%)', v_names[i], v_k, v_app, v_it; END IF;
  END LOOP;
  RAISE NOTICE 'PASS [2] Gleichheit mit fn_app_screen_loans';
END $$;
ROLLBACK;
