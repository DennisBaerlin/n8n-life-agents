-- tests/db/finance/test_prop_booking_settle_vs_loan.sql
-- Eigenschafts-Test: fn_settle_loan gegen Kredit-Sicht, Salden, offene Termine und Deckung.
--   S1 vor der Abloesung gemessene Restschuld (loan_overview) = zurueckgegebene Restschuld = Betrag der Tilgung
--   S2 danach: Restschuld 0, Status paid_off, das Belastungskonto ist um die Abloesesumme (inkl. Zins) kleiner
--   S3 ab dem Abloesedatum ist keine Rate mehr offen; fn_account_funding kennt die Rate nicht mehr (monthly_out, Abgang negativ)
-- Werte erfunden.
BEGIN;

DO $$
DECLARE
  v_giro INT; v_res JSONB; v_loan INT; v_rp INT; v_la INT; r RECORD; v_debt NUMERIC; v_b0 NUMERIC; v_amt NUMERIC;
  v_out0 NUMERIC; v_out NUMERIC; v_status TEXT; v_after NUMERIC; v_n INT := 0; v_paid NUMERIC; v_open INT; o RECORD;
BEGIN
  v_giro := (finance.fn_create_account('{"name":"__prop_settle_giro__","account_type":"cash","opening_balance":50000}'::jsonb)->>'account_id')::int;

  FOR r IN SELECT * FROM (VALUES
      (8300.00, 5.20, 245.00, NULL::numeric, 0), (1200.00, 0.00, 100.00, 0.00, 2), (6150.75, 3.85, 410.10, 61.40, 1)
    ) x(bal, rate, ann, extra, booked) LOOP
    v_n := v_n + 1;
    v_res := finance.fn_create_loan(jsonb_build_object('name','__prop_settle_loan'||v_n||'__','lender','Testbank','current_balance',r.bal,
      'interest_rate',r.rate,'monthly_annuity',r.ann,'schedule_day_of_month',11,'first_payment_date',current_date + 3,'debit_account_id',v_giro));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL S setup %: %', v_n, v_res; END IF;
    v_loan := (v_res->>'loan_id')::int; v_rp := (v_res->>'recurring_payment_id')::int; v_la := (v_res->>'loan_account_id')::int;
    FOR o IN SELECT d.due_date FROM finance.fn_recurring_due_open(current_date, current_date + 400) d
             WHERE d.recurring_payment_id = v_rp ORDER BY d.due_date LIMIT r.booked LOOP
      v_res := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', v_rp, 'due_date', o.due_date, 'transaction_date', current_date));
      IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL S setup Rate: %', v_res; END IF;
    END LOOP;

    SELECT -current_remaining_debt INTO v_debt FROM finance.loan_overview WHERE id = v_loan;
    v_b0 := finance.fn_get_balance(v_giro);
    v_out0 := (finance.fn_account_funding(v_giro)->>'monthly_out')::numeric;
    v_amt := v_debt + r.extra;   -- NULL = Default (volle Restschuld)
    v_res := finance.fn_settle_loan(jsonb_build_object('loan_name','__prop_settle_loan'||v_n||'__','debit_account_id',v_giro,
      'settlement_amount',v_amt));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL S settle %: %', v_n, v_res; END IF;
    v_paid := coalesce(v_amt, v_debt);
    IF (v_res->>'remaining_debt')::numeric <> v_debt OR (v_res->>'interest')::numeric <> v_paid - v_debt THEN
      RAISE EXCEPTION 'FAIL S1 %: Restschuld vorher %, Rueckgabe %', v_n, v_debt, v_res; END IF;
    IF (SELECT amount FROM finance.transactions WHERE id = (v_res->>'principal_tx_id')::int) <> v_debt THEN
      RAISE EXCEPTION 'FAIL S1 Tilgung %', v_n; END IF;

    SELECT current_remaining_debt, status::text INTO v_after, v_status FROM finance.loan_overview WHERE id = v_loan;
    IF v_after <> 0 OR finance.fn_get_balance(v_la) <> 0 OR v_status <> 'paid_off' THEN
      RAISE EXCEPTION 'FAIL S2 %: Restschuld %, Status %', v_n, v_after, v_status; END IF;
    IF v_b0 - finance.fn_get_balance(v_giro) <> v_paid THEN
      RAISE EXCEPTION 'FAIL S2 % Giro: % statt %', v_n, v_b0 - finance.fn_get_balance(v_giro), v_paid; END IF;

    SELECT count(*) INTO v_open FROM finance.fn_recurring_due_open(current_date, current_date + 800) d
      WHERE d.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_rp));
    IF v_open <> 0 THEN RAISE EXCEPTION 'FAIL S3 %: noch % offene Raten', v_n, v_open; END IF;
    v_out := (finance.fn_account_funding(v_giro)->>'monthly_out')::numeric;
    IF v_out - v_out0 <> r.ann THEN RAISE EXCEPTION 'FAIL S3 %: monthly_out % -> %, Rate %', v_n, v_out0, v_out, r.ann; END IF;
  END LOOP;

  RAISE NOTICE 'PASS prop booking settle vs loan [% Abloesungen]', v_n;
END $$;

ROLLBACK;
