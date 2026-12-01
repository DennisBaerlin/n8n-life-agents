-- tests/db/finance/test_fn_loan_runoff.sql
-- finance.fn_loan_runoff: offene Raten, Kaestchen-Reihe, letzte Rate, frei werdender Monatsbetrag (Kredit-Ende-Nachricht).
--   [1] spaet eingetragen, 0 %: Rest 500, Rate 300 -> 2 offen, Reihe 2 Felder / 0 gefuellt, letzte Rate 200 (kleiner),
--       frei = 300, free_from = Monat nach der letzten Rate, Kreditname + Kreditgeber + Waehrung.
--   [2] mit Historie: 6 gebuchte Faelligkeiten der Kette + 2 offene -> 8 Felder, 6 gefuellt; genau gleiche letzte Rate
--       -> last_differs false.
--   [3] mehr als 8 offen -> fields/filled NULL, remaining stimmt.
--   [4] Quartalsrate: frei = Monats-Aequivalent (positiv), last_differs gegen den Betrag je Termin.
--   [5] eine offene Rate mit Zins: letzte Rate = abs(fn_recurring_occurrence_amount) (Karte = Buchung).
--   [6] Schlussrate: end_kind final, last_due = Laufzeitende, last_amount = Restschuld zum Laufzeitende wie loan_overview.
--   [6b-d] Schlussrate: frei = fn_liquidity_snapshot (cash ohne Notgroschen), fehlt = Schlussrate - frei (>= 0); genug frei -> 0;
--       fehlender Wechselkurs -> beide NULL. Volltilgung traegt die Felder nicht.
--   [1/2/3/6 fd] field_dates: Termine der Kaestchen-Reihe (Laenge = fields, aufsteigend, letztes = last_due, gefuellte nicht
--       nach heute; mit Historie beginnt die Reihe bei der aeltesten gezeigten Buchung); ohne Reihe NULL.
--   [7] kein absehbares Ende (pausiert), unbekannter Kredit -> NULL.
-- Werte erfunden. Self-contained (BEGIN..ROLLBACK).
BEGIN;
DO $$
DECLARE
  t date := CURRENT_DATE;
  v_giro int; v_id int; v_rp int; r jsonb; v_due date; i int;
BEGIN
  v_giro := (finance.fn_create_account('{"name":"__lro_giro__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;

  -- [1]
  v_id := (finance.fn_create_loan(jsonb_build_object('name', '__lro_auto__', 'lender', 'Beispielbank', 'current_balance', 500,
            'interest_rate', 0, 'monthly_annuity', 300, 'first_payment_date', (t + 5)::text, 'debit_account_id', v_giro))->>'loan_id')::int;
  r := finance.fn_loan_runoff(v_id, t);
  IF r->>'end_kind' IS DISTINCT FROM 'full' OR (r->>'remaining')::int IS DISTINCT FROM 2 OR (r->>'fields')::int IS DISTINCT FROM 2
     OR (r->>'filled')::int IS DISTINCT FROM 0 OR (r->>'last_amount')::numeric IS DISTINCT FROM 200
     OR (r->>'last_due')::date IS DISTINCT FROM (SELECT payoff_date_projected FROM finance.loan_overview WHERE id = v_id)
     OR (r->>'last_differs')::boolean IS NOT TRUE
     OR (r->>'rate')::numeric IS DISTINCT FROM 300 OR (r->>'monthly_freed')::numeric IS DISTINCT FROM 300
     OR r->>'free_from' IS DISTINCT FROM to_char((r->>'last_due')::date + interval '1 month', 'YYYY-MM')
     OR r->>'currency' IS DISTINCT FROM 'EUR' OR r->>'lender' IS DISTINCT FROM 'Beispielbank'
     OR r->>'name' IS DISTINCT FROM '__lro_auto__' OR r ? 'free_eur'
     -- Kreditkonto mit seinem Zeichen (Owner-Regel Konto immer mit Zeichen)
     OR r->>'account_label' IS DISTINCT FROM (SELECT finance.fn_account_label(a.emoji, a.account_type, a.name) FROM finance.loans lo JOIN finance.accounts a ON a.id = lo.loan_account_id WHERE lo.id = v_id)
     OR left(r->>'account_label', 1) = '_' THEN
    RAISE EXCEPTION 'FAIL [1] spaet eingetragen: %', r; END IF;
  -- Termine der Kaestchen: genau fields Eintraege, aufsteigend, letztes = last_due, die gefuellten nicht nach heute
  IF jsonb_array_length(r->'field_dates') IS DISTINCT FROM (r->>'fields')::int
     OR (r->'field_dates'->>-1)::date IS DISTINCT FROM (r->>'last_due')::date
     OR EXISTS (SELECT 1 FROM jsonb_array_elements_text(r->'field_dates') WITH ORDINALITY x(d, o)
                 WHERE o <= (r->>'filled')::int AND d::date > t)
     OR EXISTS (SELECT 1 FROM jsonb_array_elements_text(r->'field_dates') WITH ORDINALITY a(d, o)
                  JOIN jsonb_array_elements_text(r->'field_dates') WITH ORDINALITY b(d, o) ON b.o = a.o + 1
                 WHERE b.d::date <= a.d::date) THEN
    RAISE EXCEPTION 'FAIL [%] field_dates: %', '1fd', r; END IF;
  RAISE NOTICE 'PASS [1] spaet eingetragen';

  -- [2] Historie: gebuchte Faelligkeiten der Kette (nur das Giro-Bein, die Restschuld bleibt unberuehrt)
  v_id := (finance.fn_create_loan(jsonb_build_object('name', '__lro_hist__', 'lender', 'Beispielbank', 'current_balance', 600,
            'interest_rate', 0, 'monthly_annuity', 300, 'first_payment_date', (t + 5)::text, 'debit_account_id', v_giro))->>'loan_id')::int;
  SELECT recurring_payment_id INTO v_rp FROM finance.loans WHERE id = v_id;
  FOR i IN 1..6 LOOP
    v_due := (t - (i || ' months')::interval)::date;
    INSERT INTO finance.transactions (account_id, amount, category, description, transaction_date, recurring_payment_id, recurring_due_date, loan_id)
    VALUES (v_giro, -300, 'loan_payment', '__lro_hist__', v_due, v_rp, v_due, v_id);
  END LOOP;
  r := finance.fn_loan_runoff(v_id, t);
  IF (r->>'remaining')::int IS DISTINCT FROM 2 OR (r->>'fields')::int IS DISTINCT FROM 8 OR (r->>'filled')::int IS DISTINCT FROM 6
     OR (r->>'last_amount')::numeric IS DISTINCT FROM 300 OR (r->>'last_differs')::boolean IS NOT FALSE THEN
    RAISE EXCEPTION 'FAIL [2] Historie: %', r; END IF;
  -- Termine der Kaestchen: genau fields Eintraege, aufsteigend, letztes = last_due, die gefuellten nicht nach heute
  IF jsonb_array_length(r->'field_dates') IS DISTINCT FROM (r->>'fields')::int
     OR (r->'field_dates'->>-1)::date IS DISTINCT FROM (r->>'last_due')::date
     OR EXISTS (SELECT 1 FROM jsonb_array_elements_text(r->'field_dates') WITH ORDINALITY x(d, o)
                 WHERE o <= (r->>'filled')::int AND d::date > t)
     OR EXISTS (SELECT 1 FROM jsonb_array_elements_text(r->'field_dates') WITH ORDINALITY a(d, o)
                  JOIN jsonb_array_elements_text(r->'field_dates') WITH ORDINALITY b(d, o) ON b.o = a.o + 1
                 WHERE b.d::date <= a.d::date) THEN
    RAISE EXCEPTION 'FAIL [%] field_dates: %', '2fd', r; END IF;
  IF (r->'field_dates'->>0)::date IS DISTINCT FROM (t - interval '6 months')::date THEN
    RAISE EXCEPTION 'FAIL [2fd] erstes Feld = aelteste der 6 gebuchten Faelligkeiten: %', r; END IF;
  RAISE NOTICE 'PASS [2] Historie';

  -- [3]
  v_id := (finance.fn_create_loan(jsonb_build_object('name', '__lro_lang__', 'current_balance', 3000,
            'interest_rate', 0, 'monthly_annuity', 300, 'first_payment_date', (t + 5)::text, 'debit_account_id', v_giro))->>'loan_id')::int;
  r := finance.fn_loan_runoff(v_id, t);
  IF (r->>'remaining')::int IS DISTINCT FROM 10 OR r->'fields' <> 'null'::jsonb OR r->'filled' <> 'null'::jsonb OR r->'lender' <> 'null'::jsonb THEN
    RAISE EXCEPTION 'FAIL [3] mehr als 8 offen: %', r; END IF;
  IF r->'field_dates' <> 'null'::jsonb THEN RAISE EXCEPTION 'FAIL [3fd] ohne Reihe keine Termine: %', r; END IF;
  RAISE NOTICE 'PASS [3] mehr als 8 offen';

  -- [4] Quartalsrate 300: frei 100 im Monat; letzte Rate 280 liegt unter der 10-%-Grenze nicht (270) -> nicht kleiner
  v_id := (finance.fn_create_loan(jsonb_build_object('name', '__lro_quartal__', 'current_balance', 580,
            'interest_rate', 0, 'monthly_annuity', 300, 'first_payment_date', (t + 5)::text, 'debit_account_id', v_giro))->>'loan_id')::int;
  UPDATE finance.recurring_payments SET schedule_interval = 3 WHERE id = (SELECT recurring_payment_id FROM finance.loans WHERE id = v_id);
  r := finance.fn_loan_runoff(v_id, t);
  IF (r->>'monthly_freed')::numeric IS DISTINCT FROM 100 OR (r->>'rate')::numeric IS DISTINCT FROM 300
     OR (r->>'last_amount')::numeric IS DISTINCT FROM 280 OR (r->>'last_differs')::boolean IS NOT FALSE
     OR (r->>'last_due')::date IS DISTINCT FROM (SELECT payoff_date_projected FROM finance.loan_overview WHERE id = v_id) THEN
    RAISE EXCEPTION 'FAIL [4] Quartalsrate: %', r; END IF;
  RAISE NOTICE 'PASS [4] Quartalsrate';

  -- [5] eine offene Rate mit Zins (6 %: 200 -> Zins 1,00)
  v_id := (finance.fn_create_loan(jsonb_build_object('name', '__lro_eins__', 'current_balance', 200,
            'interest_rate', 6, 'monthly_annuity', 300, 'first_payment_date', (t + 5)::text, 'debit_account_id', v_giro))->>'loan_id')::int;
  r := finance.fn_loan_runoff(v_id, t);
  IF (r->>'remaining')::int IS DISTINCT FROM 1 OR (r->>'last_amount')::numeric IS DISTINCT FROM 201.00
     OR (r->>'last_amount')::numeric IS DISTINCT FROM abs(finance.fn_recurring_occurrence_amount(
          (SELECT recurring_payment_id FROM finance.loans WHERE id = v_id), t + 5)) THEN
    RAISE EXCEPTION 'FAIL [5] eine Rate = Abloesebetrag: % / %', r,
      finance.fn_recurring_occurrence_amount((SELECT recurring_payment_id FROM finance.loans WHERE id = v_id), t + 5); END IF;
  RAISE NOTICE 'PASS [5] eine offene Rate';

  -- [6] Schlussrate
  v_id := (finance.fn_create_loan(jsonb_build_object('name', '__lro_schluss__', 'current_balance', 10000,
            'interest_rate', 2, 'monthly_annuity', 100, 'first_payment_date', (t + 5)::text, 'debit_account_id', v_giro,
            'term_end_date', (t + interval '1 month')::date::text))->>'loan_id')::int;
  r := finance.fn_loan_runoff(v_id, t);
  IF r->>'end_kind' IS DISTINCT FROM 'final' OR (r->>'may_refinance')::boolean IS NOT FALSE
     OR (r->>'last_due')::date IS DISTINCT FROM (t + interval '1 month')::date
     OR (r->>'last_amount')::numeric IS DISTINCT FROM (SELECT abs(balance_at_term_end_projected) FROM finance.loan_overview WHERE id = v_id)
     OR (r->>'last_differs')::boolean IS NOT FALSE OR (r->>'remaining')::int IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'FAIL [6] Schlussrate: %', r; END IF;
  -- Termine der Kaestchen: genau fields Eintraege, aufsteigend, letztes = last_due, die gefuellten nicht nach heute
  IF jsonb_array_length(r->'field_dates') IS DISTINCT FROM (r->>'fields')::int
     OR (r->'field_dates'->>-1)::date IS DISTINCT FROM (r->>'last_due')::date
     OR EXISTS (SELECT 1 FROM jsonb_array_elements_text(r->'field_dates') WITH ORDINALITY x(d, o)
                 WHERE o <= (r->>'filled')::int AND d::date > t)
     OR EXISTS (SELECT 1 FROM jsonb_array_elements_text(r->'field_dates') WITH ORDINALITY a(d, o)
                  JOIN jsonb_array_elements_text(r->'field_dates') WITH ORDINALITY b(d, o) ON b.o = a.o + 1
                 WHERE b.d::date <= a.d::date) THEN
    RAISE EXCEPTION 'FAIL [%] field_dates: %', '6fd', r; END IF;
  RAISE NOTICE 'PASS [6] Schlussrate';

  -- [6b] Geld fuer die Schlussrate = freies Geld laut fn_liquidity_snapshot (ohne Sparziel-Verplanung, ohne Notgroschen)
  IF (r->>'free_eur')::numeric IS DISTINCT FROM (SELECT GREATEST((s->>'cash_eur')::numeric - (s->>'emergency_eur')::numeric, 0)
                                                    FROM finance.fn_liquidity_snapshot() s)
     OR (r->>'final_missing_eur')::numeric IS DISTINCT FROM GREATEST((r->>'last_amount')::numeric - (r->>'free_eur')::numeric, 0) THEN
    RAISE EXCEPTION 'FAIL [6b] frei/fehlt gleich fn_liquidity_snapshot: %', r; END IF;
  -- grosszuegig dazulegen: neues Geld deckt zuerst einen offenen Notgroschen (zaehlt nicht als frei)
  PERFORM finance.fn_create_account(jsonb_build_object('name', '__lro_tagesgeld__', 'account_type', 'cash', 'currency', 'EUR',
            'opening_balance', (r->>'final_missing_eur')::numeric + 100000));
  r := finance.fn_loan_runoff(v_id, t);
  IF (r->>'final_missing_eur')::numeric IS DISTINCT FROM 0 OR (r->>'free_eur')::numeric < (r->>'last_amount')::numeric THEN
    RAISE EXCEPTION 'FAIL [6c] genug frei -> fehlt 0: %', r; END IF;
  -- fehlender Wechselkurs bei einem Konto mit Guthaben -> keine Geld-Angabe (lieber nichts als falsch)
  INSERT INTO finance.currencies (code, minor_unit) VALUES ('CHF', 2) ON CONFLICT (code) DO NOTHING;
  DELETE FROM finance.fx_rates WHERE quote_currency = 'CHF' OR base_currency = 'CHF';
  PERFORM finance.fn_create_account('{"name":"__lro_chf__","account_type":"cash","currency":"CHF","opening_balance":500}'::jsonb);
  r := finance.fn_loan_runoff(v_id, t);
  IF r->'free_eur' <> 'null'::jsonb OR r->'final_missing_eur' <> 'null'::jsonb THEN
    RAISE EXCEPTION 'FAIL [6d] Kurs fehlt -> keine Geld-Angabe: %', r; END IF;
  RAISE NOTICE 'PASS [6b-d] Geld fuer die Schlussrate';

  -- [7]
  v_id := (finance.fn_create_loan(jsonb_build_object('name', '__lro_nie__', 'current_balance', 1000,
            'interest_rate', 2, 'monthly_annuity', 100, 'first_payment_date', (t + 5)::text, 'debit_account_id', v_giro))->>'loan_id')::int;
  UPDATE finance.loans SET status = 'paused' WHERE id = v_id;
  IF v_id IS NULL OR finance.fn_loan_runoff(v_id, t) IS NOT NULL OR finance.fn_loan_runoff(-1, t) IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [7] kein Ende / unbekannt'; END IF;
  RAISE NOTICE 'PASS [7] kein absehbares Ende';
END $$;
ROLLBACK;
