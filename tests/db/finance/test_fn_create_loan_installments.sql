-- tests/db/finance/test_fn_create_loan_installments.sql
-- finance.fn_create_loan mit installment_count (frischer Ratenkauf, Anzahl der Raten roh): die fn setzt das Laufzeitende auf
-- den n-ten Termin des Rasters (finance.fn_schedule_occurrences) und leitet die Rate nur bei 0 % und glatter Teilung des
-- Kreditbetrags ab; sonst eine Ablehnung, die alle fehlenden Rohwerte zusammen nennt.
--   1) 1200 / 12 / 0 %: Rate 100, Laufzeitende = 12. Termin (Monatstag 15, -1, -2)
--   2) 1000 / 3 / 0 % ohne Rate -> rate_needed, kein Write
--   3) Zins 3,9 % ohne Rate -> rate_needed
--   4) Anzahl + Rate -> Rate wie genannt, Laufzeitende abgeleitet; bei 0 % eine Rate, die nicht zur Anzahl passt -> ok:false
--   5) Anzahl + abweichendes Laufzeitende -> ok:false; gleiches -> ok:true
--   6) Anzahl 0, 1000, Text -> ok:false
--   7) laufender Kredit (Restschuld < Kreditbetrag) -> ok:false; Restschuld = Kreditbetrag -> ok:true
--   8) ohne erstes Ratendatum, ohne Abbuchungskonto, nicht teilbar -> EINE Ablehnung mit allen drei Werten
--   9) effective des Probelaufs (Rate, Laufzeitende, Anzahl) erneut in die fn -> ok:true, gleiche Werte
--  10) die abgeleitete Rate laeuft durch die bestehenden Pruefungen (Laufzeitende vor Zinsbindungsende)
--  11) ohne Anzahl kein installment-Feld in effective
--  12) kleinere letzte Rate (Rate laut Vertrag 333,34 bei 1000 / 3): die dritte Buchung zu 333,34 ist eine Ueberzahlung
--      (fn_book_loan_payment lehnt ab); die kleinere letzte Rate 333,32 bucht und tilgt auf 0
--  13) erste Rate in der Vergangenheit: ohne Kaufdatum -> danach fragen; mit Datum ok, solange die Raten seitdem noch buchbar sind;
--      sonst (Kontostand schon bestaetigt oder heute eroeffnet, aelter als das Scheduler-Fenster) -> already_running. Gilt auch ohne Anzahl.
-- Self-contained (BEGIN..ROLLBACK).
BEGIN;
DO $$
DECLARE
  v_giro   int;
  v_res    jsonb;
  v_base   date := date_trunc('month', CURRENT_DATE + 40)::date;
  v_first  date;
  v_end    date;
  v_rp     record;
  v_loan   record;
  v_eff    jsonb;
  v_n      int;
  v_pay    jsonb;
BEGIN
  SELECT (finance.fn_create_account(jsonb_build_object('name', '__t_linst_giro', 'account_type', 'cash',
          'currency', 'EUR', 'opening_balance', 5000))->>'account_id')::int INTO v_giro;

  -- (1) glatte Teilung, drei Monatstage
  FOR v_n IN 1..3 LOOP
    IF v_n = 1 THEN
      v_first := v_base + 14;                                              -- ein 15.
      v_end   := (v_first + interval '11 months')::date;
    ELSIF v_n = 2 THEN
      v_first := (v_base + interval '1 month - 1 day')::date;              -- Monatsletzter
      v_end   := (v_base + interval '12 months - 1 day')::date;
    ELSE
      v_first := (v_base + interval '1 month - 2 days')::date;             -- vorletzter Tag
      v_end   := (v_base + interval '12 months - 2 days')::date;
    END IF;
    v_res := finance.fn_create_loan(jsonb_build_object('name', '__t_linst_tv' || v_n, 'lender', 'Beispielmarkt',
      'original_amount', 1200, 'interest_rate', 0, 'installment_count', 12,
      'schedule_day_of_month', (ARRAY['15', '-1', '-2'])[v_n], 'first_payment_date', v_first::text, 'debit_account_id', v_giro));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [1.%] %', v_n, v_res; END IF;
    SELECT amount INTO v_rp FROM finance.recurring_payments WHERE id = (v_res->>'recurring_payment_id')::int;
    SELECT term_end_date, status INTO v_loan FROM finance.loans WHERE id = (v_res->>'loan_id')::int;
    IF v_rp.amount IS DISTINCT FROM -100.00 OR v_loan.term_end_date IS DISTINCT FROM v_end OR v_loan.status::text <> 'active' THEN
      RAISE EXCEPTION 'FAIL [1.%] Rate %, Laufzeitende % (erwartet -100 / %), Status %', v_n, v_rp.amount, v_loan.term_end_date, v_end, v_loan.status; END IF;
    IF (v_res->'effective'->>'monthly_annuity')::numeric IS DISTINCT FROM 100
       OR v_res->'effective'->>'term_end_date' IS DISTINCT FROM to_char(v_end, 'YYYY-MM-DD')
       OR (v_res->'effective'->>'installment_count')::int IS DISTINCT FROM 12 THEN
      RAISE EXCEPTION 'FAIL [1.%] effective %', v_n, v_res->'effective'; END IF;
  END LOOP;
  RAISE NOTICE 'PASS [1] Rate 100 und Laufzeitende = 12. Termin (Tag 15, -1, -2)';

  -- (2) nicht teilbar
  v_res := finance.fn_create_loan(jsonb_build_object('name', '__t_linst_kamera', 'lender', 'Beispielmarkt',
    'original_amount', 1000, 'interest_rate', 0, 'installment_count', 3,
    'first_payment_date', (v_base + 14)::text, 'debit_account_id', v_giro));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'code' IS DISTINCT FROM 'rate_needed'
     OR NOT (v_res->'missing' ? 'monthly_annuity') OR jsonb_array_length(v_res->'missing') <> 1 THEN
    RAISE EXCEPTION 'FAIL [2] %', v_res; END IF;
  IF EXISTS (SELECT 1 FROM finance.loans WHERE name = '__t_linst_kamera') THEN RAISE EXCEPTION 'FAIL [2] Write trotz Ablehnung'; END IF;
  RAISE NOTICE 'PASS [2] 1000 / 3 -> rate_needed, kein Write';

  -- (3) mit Zins keine Ableitung
  v_res := finance.fn_create_loan(jsonb_build_object('name', '__t_linst_zins', 'lender', 'Beispielmarkt',
    'original_amount', 1200, 'interest_rate', 3.9, 'installment_count', 12,
    'first_payment_date', (v_base + 14)::text, 'debit_account_id', v_giro));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'code' IS DISTINCT FROM 'rate_needed' THEN
    RAISE EXCEPTION 'FAIL [3] %', v_res; END IF;
  RAISE NOTICE 'PASS [3] Zins 3,9 %% ohne Rate -> rate_needed';

  -- (4) Anzahl + genannte Rate
  v_res := finance.fn_create_loan(jsonb_build_object('name', '__t_linst_rate', 'lender', 'Beispielmarkt',
    'original_amount', 1000, 'interest_rate', 0, 'installment_count', 3, 'monthly_annuity', 333.34,
    'schedule_day_of_month', '15', 'first_payment_date', (v_base + 14)::text, 'debit_account_id', v_giro));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true
     OR (SELECT amount FROM finance.recurring_payments WHERE id = (v_res->>'recurring_payment_id')::int) IS DISTINCT FROM -333.34
     OR (SELECT term_end_date FROM finance.loans WHERE id = (v_res->>'loan_id')::int) IS DISTINCT FROM (v_base + 14 + interval '2 months')::date THEN
    RAISE EXCEPTION 'FAIL [4] %', v_res; END IF;
  -- (4b) bei 0 % muss die genannte Rate zur Anzahl passen: Anzahl x Rate deckt den Betrag, die letzte Rate ist hoechstens eine Rate
  v_res := finance.fn_create_loan(jsonb_build_object('name', '__t_linst_rate_klein', 'lender', 'Beispielmarkt',
    'original_amount', 1200, 'interest_rate', 0, 'installment_count', 12, 'monthly_annuity', 50,
    'first_payment_date', (v_base + 14)::text, 'debit_account_id', v_giro));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR position('monthly_annuity' IN v_res->>'reason') = 0 THEN
    RAISE EXCEPTION 'FAIL [4b] 12 x 50 deckt 1200 nicht: %', v_res; END IF;
  v_res := finance.fn_create_loan(jsonb_build_object('name', '__t_linst_rate_gross', 'lender', 'Beispielmarkt',
    'original_amount', 1200, 'interest_rate', 0, 'installment_count', 12, 'monthly_annuity', 200,
    'first_payment_date', (v_base + 14)::text, 'debit_account_id', v_giro));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL [4b] 12 x 200 zahlt nach 6 Raten ab: %', v_res; END IF;
  RAISE NOTICE 'PASS [4] Rate wie genannt, Laufzeitende abgeleitet; unpassende Rate bei 0 %% abgelehnt';

  -- (5) Laufzeitende dazu
  v_res := finance.fn_create_loan(jsonb_build_object('name', '__t_linst_ende_x', 'lender', 'Beispielmarkt',
    'original_amount', 1200, 'interest_rate', 0, 'installment_count', 12, 'term_end_date', (v_base + 14 + interval '12 months')::date::text,
    'schedule_day_of_month', '15', 'first_payment_date', (v_base + 14)::text, 'debit_account_id', v_giro));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL [5a] abweichendes Laufzeitende: %', v_res; END IF;
  v_res := finance.fn_create_loan(jsonb_build_object('name', '__t_linst_ende_ok', 'lender', 'Beispielmarkt',
    'original_amount', 1200, 'interest_rate', 0, 'installment_count', 12, 'term_end_date', (v_base + 14 + interval '11 months')::date::text,
    'schedule_day_of_month', '15', 'first_payment_date', (v_base + 14)::text, 'debit_account_id', v_giro));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [5b] gleiches Laufzeitende: %', v_res; END IF;
  RAISE NOTICE 'PASS [5] abweichendes Laufzeitende abgelehnt, gleiches angenommen';

  -- (6) ungueltige Anzahl
  FOR v_n IN 1..3 LOOP
    v_res := finance.fn_create_loan(jsonb_build_object('name', '__t_linst_anz' || v_n, 'lender', 'Beispielmarkt',
      'original_amount', 1200, 'interest_rate', 0, 'installment_count', (ARRAY['0', '1000', 'zwoelf'])[v_n],
      'first_payment_date', (v_base + 14)::text, 'debit_account_id', v_giro));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL [6.%] %', v_n, v_res; END IF;
  END LOOP;
  RAISE NOTICE 'PASS [6] Anzahl 0, 1000, Text abgelehnt';

  -- (7) laufend vs. frisch mit Restschuld = Kreditbetrag
  v_res := finance.fn_create_loan(jsonb_build_object('name', '__t_linst_laufend', 'lender', 'Beispielmarkt',
    'original_amount', 1200, 'current_balance', 800, 'interest_rate', 0, 'installment_count', 12,
    'first_payment_date', (v_base + 14)::text, 'debit_account_id', v_giro));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR EXISTS (SELECT 1 FROM finance.loans WHERE name = '__t_linst_laufend') THEN
    RAISE EXCEPTION 'FAIL [7a] laufender Kredit: %', v_res; END IF;
  v_res := finance.fn_create_loan(jsonb_build_object('name', '__t_linst_frisch', 'lender', 'Beispielmarkt',
    'original_amount', 1200, 'current_balance', 1200, 'interest_rate', 0, 'installment_count', 12,
    'first_payment_date', (v_base + 14)::text, 'debit_account_id', v_giro));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [7b] frisch: %', v_res; END IF;
  RAISE NOTICE 'PASS [7] laufender Kredit abgelehnt, frischer angenommen';

  -- (8) eine gemeinsame Ablehnung
  v_res := finance.fn_create_loan(jsonb_build_object('name', '__t_linst_fehlt', 'lender', 'Beispielmarkt',
    'original_amount', 1000, 'interest_rate', 0, 'installment_count', 3));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'code' IS DISTINCT FROM 'rate_needed'
     OR NOT (v_res->'missing' ?& ARRAY['first_payment_date', 'debit_account', 'monthly_annuity'])
     OR position('first_payment_date' IN v_res->>'reason') = 0 OR position('debit account' IN v_res->>'reason') = 0
     OR position('monthly_annuity' IN v_res->>'reason') = 0 THEN
    RAISE EXCEPTION 'FAIL [8] %', v_res; END IF;
  v_res := finance.fn_create_loan(jsonb_build_object('name', '__t_linst_fehlt2', 'lender', 'Beispielmarkt',
    'original_amount', 1200, 'interest_rate', 0, 'installment_count', 12, 'first_payment_date', (v_base + 14)::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'code' IS DISTINCT FROM 'installment_inputs_missing'
     OR v_res->'missing' IS DISTINCT FROM '["debit_account"]'::jsonb THEN
    RAISE EXCEPTION 'FAIL [8b] nur Abbuchungskonto fehlt: %', v_res; END IF;
  RAISE NOTICE 'PASS [8] fehlende Rohwerte in einer Ablehnung';

  -- (9) Probelauf-Werte zurueck in die fn
  v_res := finance.fn_create_loan(jsonb_build_object('name', '__t_linst_echo', 'lender', 'Beispielmarkt',
    'original_amount', 600, 'interest_rate', 0, 'installment_count', 6,
    'first_payment_date', (v_base + 3)::text, 'debit_account_id', v_giro));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [9a] %', v_res; END IF;
  v_eff := v_res->'effective';
  v_res := finance.fn_create_loan(jsonb_build_object('name', '__t_linst_echo2', 'lender', 'Beispielmarkt2',
    'original_amount', 600, 'interest_rate', 0, 'installment_count', v_eff->'installment_count',
    'monthly_annuity', v_eff->'monthly_annuity', 'term_end_date', v_eff->>'term_end_date',
    'first_payment_date', v_eff->>'first_payment_date', 'debit_account_id', v_giro));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR v_res->'effective'->'monthly_annuity' IS DISTINCT FROM v_eff->'monthly_annuity'
     OR v_res->'effective'->>'term_end_date' IS DISTINCT FROM v_eff->>'term_end_date' THEN
    RAISE EXCEPTION 'FAIL [9b] % gegen %', v_res->'effective', v_eff; END IF;
  RAISE NOTICE 'PASS [9] Probelauf-Werte erneut angenommen (Rate %, Ende %)', v_eff->>'monthly_annuity', v_eff->>'term_end_date';

  -- (10) bestehende Pruefung: Laufzeitende vor dem Zinsbindungsende
  v_res := finance.fn_create_loan(jsonb_build_object('name', '__t_linst_bindung', 'lender', 'Beispielmarkt',
    'original_amount', 1200, 'interest_rate', 0, 'installment_count', 12,
    'interest_rate_fixed_until', (v_base + interval '5 years')::date::text,
    'first_payment_date', (v_base + 14)::text, 'debit_account_id', v_giro));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR position('term_end_date' IN v_res->>'reason') = 0 THEN
    RAISE EXCEPTION 'FAIL [10] %', v_res; END IF;
  RAISE NOTICE 'PASS [10] abgeleitetes Laufzeitende laeuft durch die Laufzeit-Pruefung';

  -- (11) ohne Anzahl wie bisher
  v_res := finance.fn_create_loan(jsonb_build_object('name', '__t_linst_ohne', 'lender', 'Beispielmarkt',
    'original_amount', 1200, 'interest_rate', 0, 'monthly_annuity', 100,
    'first_payment_date', (v_base + 14)::text, 'debit_account_id', v_giro));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR v_res->'effective' ?| ARRAY['installment_count', 'term_end_date']
     OR (v_res->'effective'->>'monthly_annuity')::numeric IS DISTINCT FROM 100
     OR (SELECT term_end_date FROM finance.loans WHERE id = (v_res->>'loan_id')::int) IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [11] %', v_res; END IF;
  RAISE NOTICE 'PASS [11] ohne Anzahl unveraendert';

  -- (12) kleinere letzte Rate: 1000 in 3 Raten zu 333,34 (Kredit aus Fall 4)
  SELECT id, loan_account_id INTO v_loan FROM finance.loans WHERE name = '__t_linst_rate';
  FOR v_n IN 1..2 LOOP
    v_pay := finance.fn_book_loan_payment(jsonb_build_object('loan_id', v_loan.id, 'loan_account_id', v_loan.loan_account_id, 'payment_amount', 333.34,
      'debit_account_id', v_giro));
    IF (v_pay->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [12.%] Rate: %', v_n, v_pay; END IF;
  END LOOP;
  v_pay := finance.fn_book_loan_payment(jsonb_build_object('loan_id', v_loan.id, 'loan_account_id', v_loan.loan_account_id, 'payment_amount', 333.34,
    'debit_account_id', v_giro));
  IF (v_pay->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL [12c] dritte volle Rate sollte Ueberzahlung sein: %', v_pay; END IF;
  v_pay := finance.fn_book_loan_payment(jsonb_build_object('loan_id', v_loan.id, 'loan_account_id', v_loan.loan_account_id, 'payment_amount', 333.32,
    'debit_account_id', v_giro));
  IF (v_pay->>'ok')::boolean IS DISTINCT FROM true
     OR (SELECT balance FROM finance.account_balances WHERE account_id = v_loan.loan_account_id) IS DISTINCT FROM 0.00 THEN
    RAISE EXCEPTION 'FAIL [12d] kleinere letzte Rate: %', v_pay; END IF;
  RAISE NOTICE 'PASS [12] volle dritte Rate = Ueberzahlung, kleinere letzte Rate tilgt auf 0';

  -- (13) erste Rate vor heute
  v_first := CURRENT_DATE - 20;
  v_res := finance.fn_create_loan(jsonb_build_object('name', '__t_linst_13a', 'lender', 'Beispielmarkt13',
    'original_amount', 900, 'interest_rate', 0, 'installment_count', 9, 'first_payment_date', v_first::text));
  IF v_res->>'code' IS DISTINCT FROM 'installment_inputs_missing' OR v_res->'missing' IS DISTINCT FROM '["debit_account", "disbursement_date"]'::jsonb THEN
    RAISE EXCEPTION 'FAIL [13a] Kaufdatum fehlt: %', v_res; END IF;
  v_res := finance.fn_create_loan(jsonb_build_object('name', '__t_linst_13b', 'lender', 'Beispielmarkt13',
    'original_amount', 900, 'interest_rate', 0, 'monthly_annuity', 100, 'first_payment_date', v_first::text, 'debit_account_id', (
      SELECT (finance.fn_create_account('{"name":"__t_linst_13giro","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int)));
  IF v_res->>'code' IS DISTINCT FROM 'payout_date_missing' OR EXISTS (SELECT 1 FROM finance.loans WHERE name LIKE '\_\_t\_linst\_13%') THEN
    RAISE EXCEPTION 'FAIL [13b] ohne Anzahl: %', v_res; END IF;
  v_giro := (SELECT id FROM finance.accounts WHERE name = '__t_linst_13giro');
  v_res := finance.fn_create_loan(jsonb_build_object('name', '__t_linst_13c', 'lender', 'Beispielmarkt13',
    'original_amount', 900, 'interest_rate', 0, 'installment_count', 9, 'disbursement_date', (v_first - 10)::text,
    'first_payment_date', v_first::text, 'debit_account_id', v_giro));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR NOT EXISTS (SELECT 1 FROM finance.fn_recurring_due_open(CURRENT_DATE) o
      WHERE o.recurring_payment_id = (v_res->>'recurring_payment_id')::int AND o.due_date = v_first) THEN
    RAISE EXCEPTION 'FAIL [13c] mit Kaufdatum bleibt die vergangene Rate offen: %', v_res; END IF;
  -- heute eroeffnetes Konto (Kontostand enthaelt die Raten schon), bestaetigter Stand, aelter als 90 Tage
  FOR v_n IN 1..3 LOOP
    v_giro := (finance.fn_create_account(jsonb_build_object('name', '__t_linst_13d' || v_n, 'account_type', 'cash', 'currency', 'EUR')
                || CASE WHEN v_n = 1 THEN '{"opening_balance":500}'::jsonb ELSE '{}'::jsonb END)->>'account_id')::int;
    IF v_n = 2 THEN
      v_res := finance.fn_reconcile_account(jsonb_build_object('account_id', v_giro, 'confirmed_balance', 500, 'reconciliation_date', (CURRENT_DATE - 3)::text));
      IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP [13d]: %', v_res; END IF;
    END IF;
    v_first := CURRENT_DATE - CASE WHEN v_n = 3 THEN 95 ELSE 20 END;
    v_res := finance.fn_create_loan(jsonb_build_object('name', '__t_linst_13d' || v_n, 'lender', 'Beispielmarkt13',
      'original_amount', 900, 'interest_rate', 0, 'installment_count', 9, 'disbursement_date', (v_first - 10)::text,
      'first_payment_date', v_first::text, 'debit_account_id', v_giro));
    IF v_res->>'code' IS DISTINCT FROM 'already_running' THEN RAISE EXCEPTION 'FAIL [13d.%] %', v_n, v_res; END IF;
    -- der genannte Weg fuehrt zum Ziel: heutige Restschuld, naechste Rate, ohne Anzahl
    v_res := finance.fn_create_loan(jsonb_build_object('name', '__t_linst_13d' || v_n, 'lender', 'Beispielmarkt13',
      'original_amount', 900, 'current_balance', 800, 'interest_rate', 0, 'monthly_annuity', 100,
      'first_payment_date', (CURRENT_DATE + 10)::text, 'debit_account_id', v_giro));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [13e.%] laufend: %', v_n, v_res; END IF;
  END LOOP;
  -- erste Rate heute: wie bisher ohne Datum
  v_res := finance.fn_create_loan(jsonb_build_object('name', '__t_linst_13f', 'lender', 'Beispielmarkt13',
    'original_amount', 900, 'interest_rate', 0, 'installment_count', 9, 'first_payment_date', CURRENT_DATE::text, 'debit_account_id', v_giro));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [13f] erste Rate heute: %', v_res; END IF;
  RAISE NOTICE 'PASS [13] erste Rate vor heute: Kaufdatum noetig, sonst als laufender Kredit';
END $$;
ROLLBACK;
