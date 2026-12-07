-- tests/db/finance/test_fn_set_loan.sql
-- Testet fn_set_loan: Konditionen, Rate-unter-Zins-Guard, Status-Kaskade, active-ohne-Rate-Guard, neg-Zins-Guard und
-- die eine Quelle der Rate: Rate/Abbuchungstag aendern ueber die Raten-Kette mit Historie
-- (Split, Default-Stichtag, Korrektur in place), neue Kette fuer einen Kredit ohne Rate, Namenskopien, nachtragbare
-- Ursprungswerte nur bei zum Stichtag eroeffneten Krediten, Laufzeitende + Restschuld-Vorschau.
BEGIN;

DO $$
DECLARE
  v_res JSONB; v_debit INT; v_loan INT; v_rp INT; v_new INT;
  v_irate NUMERIC; v_eff DATE; v_expect DATE; v_stichtag DATE;
  v_lstatus TEXT;
  v_loan2 INT; v_run INT; v_run_acc INT;
BEGIN
  SELECT finance.fn_create_account('{"name":"__test_sl_giro__","account_type":"cash"}'::jsonb) INTO v_res;
  v_debit := (v_res->>'account_id')::int;

  SELECT finance.fn_create_loan(jsonb_build_object(
    'name','__test_sl_loan__','lender','Buchenbank','original_amount',100000,
    'disbursement_date','2026-01-01','interest_rate',3.0,
    'monthly_annuity',1200,'schedule_day_of_month',1,'first_payment_date','2026-02-01','debit_account_id',v_debit
  )) INTO v_res;
  v_loan := (v_res->>'loan_id')::int;
  v_rp   := (v_res->>'recurring_payment_id')::int;
  IF v_rp IS NULL THEN RAISE EXCEPTION 'FAIL set_loan [setup]: keine Kreditrate-recurring angelegt'; END IF;

  -- TEST 1: Zinssatz 3.0 -> 3.5
  SELECT finance.fn_set_loan(jsonb_build_object('loan_id', v_loan, 'interest_rate', 3.5)) INTO v_res;
  SELECT interest_rate INTO v_irate FROM finance.loans WHERE id = v_loan;
  IF v_irate IS DISTINCT FROM 3.5 OR (v_res->>'recurring_payment_id')::int IS DISTINCT FROM v_rp THEN
    RAISE EXCEPTION 'FAIL set_loan [interest]: interest=% res=%', v_irate, v_res; END IF;
  RAISE NOTICE 'PASS set_loan [interest 3.5]';

  -- TEST 1b: Rate unter dem Monatszins aus der Restschuld -> ok:false ohne Write
  --   (100.000 * 3,5 % / 12 = 291,67)
  SELECT finance.fn_set_loan(jsonb_build_object('loan_id', v_loan, 'monthly_annuity', 200)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR (v_res->>'interest')::numeric IS DISTINCT FROM 291.67
     OR (SELECT monthly_annuity FROM finance.loan_overview WHERE id = v_loan) IS DISTINCT FROM 1200
     OR (SELECT count(*) FROM finance.recurring_payments WHERE id IN (SELECT finance.fn_recurring_lineage(v_rp))) <> 1 THEN
    RAISE EXCEPTION 'FAIL set_loan [rate < zins]: erwartet ok=false + interest 291.67 ohne Write, got %', v_res; END IF;
  SELECT finance.fn_set_loan(jsonb_build_object('loan_id', v_loan, 'interest_rate', 15)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL set_loan [zins > rate]: erwartet ok=false, got %', v_res; END IF;
  -- Quartalsrate traegt drei Monatszinsen (fn_loan_period_months, wie jede Buchung): 500 < 3 x 291,67
  UPDATE finance.recurring_payments SET schedule_interval = 3 WHERE id = v_rp;
  SELECT finance.fn_set_loan(jsonb_build_object('loan_id', v_loan, 'monthly_annuity', 500)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR (v_res->>'interest')::numeric IS DISTINCT FROM 875.00 THEN
    RAISE EXCEPTION 'FAIL set_loan [quartal]: erwartet ok=false + interest 875.00, got %', v_res; END IF;
  UPDATE finance.recurring_payments SET schedule_interval = 1 WHERE id = v_rp;
  RAISE NOTICE 'PASS set_loan [Rate < Monatszins -> ok:false, auch je Quartal]';

  -- TEST 2: neuer Abbuchungstag -2 ohne Stichtag -> Split zum naechsten noch nicht erledigten Termin ab heute;
  --   die Raten seit Februar (faellig, ungebucht) bleiben am alten Tag (Historie), der Kredit zeigt auf den neuen Kopf.
  v_expect := finance.fn_recurring_next_due(v_rp, core.fn_today());
  SELECT finance.fn_set_loan(jsonb_build_object('loan_id', v_loan, 'schedule_day_of_month', -2)) INTO v_res;
  v_new := (v_res->>'recurring_payment_id')::int;
  v_eff := (v_res->>'effective_from')::date;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'split')::boolean IS DISTINCT FROM true
     OR (v_res->>'previous_id')::int IS DISTINCT FROM v_rp OR v_new = v_rp
     OR v_eff IS DISTINCT FROM v_expect OR v_eff < core.fn_today() OR extract(day FROM v_eff) <> 1
     OR (SELECT recurring_payment_id FROM finance.loans WHERE id = v_loan) IS DISTINCT FROM v_new
     OR (SELECT schedule_day_of_month FROM finance.recurring_payments WHERE id = v_new) IS DISTINCT FROM -2
     OR (SELECT schedule_day_of_month::text || '|' || valid_to FROM finance.recurring_payments WHERE id = v_rp)
        IS DISTINCT FROM '1|' || v_eff THEN
    RAISE EXCEPTION 'FAIL set_loan [dom -2 split]: got %', v_res; END IF;
  RAISE NOTICE 'PASS set_loan [Abbuchungstag -2 -> neues Glied ab naechstem Termin, alte Termine bleiben am 1.]';

  -- TEST 3: Rate 1200 -> 1000 ab einem expliziten Stichtag -> neues Glied; heute gilt noch 1.200. Der Stichtag liegt relativ
  --   hinter dem Split aus TEST 2: in der Zukunft und nie auf demselben Tag (sonst Korrektur in place statt neuem Glied).
  v_stichtag := (date_trunc('month', v_eff) + interval '2 months')::date;
  SELECT finance.fn_set_loan(jsonb_build_object('loan_id', v_loan, 'monthly_annuity', 1000, 'effective_from', v_stichtag::text)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'effective_from')::date IS DISTINCT FROM v_stichtag
     OR (SELECT amount::text || '|' || valid_from FROM finance.recurring_payments
         WHERE id = (SELECT recurring_payment_id FROM finance.loans WHERE id = v_loan)) IS DISTINCT FROM '-1000.00|' || v_stichtag
     OR (SELECT monthly_annuity FROM finance.loan_overview WHERE id = v_loan) IS DISTINCT FROM 1200.00
     OR (SELECT count(*) FROM finance.recurring_payments
         WHERE id IN (SELECT finance.fn_recurring_lineage(v_rp))) <> 3 THEN
    RAISE EXCEPTION 'FAIL set_loan [rate split]: got % / overview %', v_res,
      (SELECT monthly_annuity FROM finance.loan_overview WHERE id = v_loan); END IF;
  RAISE NOTICE 'PASS set_loan [Rate 1000 ab % -> Historie, Uebersicht zeigt heute 1.200]', v_stichtag;

  -- TEST 4: Status paused -> Kredit paused + alle noch laufenden Glieder paused (Kaskade ueber die Kette)
  SELECT finance.fn_set_loan(jsonb_build_object('loan_id', v_loan, 'status', 'paused')) INTO v_res;
  SELECT status::text INTO v_lstatus FROM finance.loans WHERE id = v_loan;
  IF v_lstatus IS DISTINCT FROM 'paused' OR EXISTS (
       SELECT 1 FROM finance.recurring_payments WHERE id IN (SELECT finance.fn_recurring_lineage(v_rp))
          AND status = 'active' AND (valid_to IS NULL OR valid_to > core.fn_today())) THEN
    RAISE EXCEPTION 'FAIL set_loan [kaskade]: loan=% chain noch aktiv', v_lstatus; END IF;
  RAISE NOTICE 'PASS set_loan [status paused -> ganze Raten-Kette paused]';

  -- TEST 5: neg Zinssatz -> {ok:false}
  SELECT finance.fn_set_loan(jsonb_build_object('loan_id', v_loan, 'interest_rate', -1)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL set_loan [neg rate]: erwartet ok=false, got %', v_res; END IF;
  RAISE NOTICE 'PASS set_loan [neg rate -> ok:false]';

  -- TEST 6: Umbenennung: die Raten-Glieder bleiben namenlos und zeigen den neuen Kreditnamen; das Kreditkonto 'Kredit <Name>' folgt
  SELECT finance.fn_set_loan(jsonb_build_object('loan_id', v_loan, 'name', '__test_sl_neu__')) INTO v_res;
  IF EXISTS (SELECT 1 FROM finance.recurring_payments WHERE id IN (SELECT finance.fn_recurring_lineage(v_rp))
             AND (name IS NOT NULL OR finance.fn_recurring_label(id)->'params'->>'name' IS DISTINCT FROM '__test_sl_neu__'))
     OR (SELECT a.name FROM finance.accounts a JOIN finance.loans l ON l.loan_account_id = a.id WHERE l.id = v_loan)
        IS DISTINCT FROM 'Kredit __test_sl_neu__' THEN
    RAISE EXCEPTION 'FAIL set_loan [rename]: Anzeige oder Kreditkonto folgt dem neuen Namen nicht'; END IF;
  RAISE NOTICE 'PASS set_loan [Umbenennung -> Anzeige der Raten + Kreditkonto]';

  -- TEST 7: Kredit ohne Rate -> active ohne Rate ok:false; Rate ohne ersten Termin ok:false; mit Termin -> neue Kette, aktiv
  SELECT finance.fn_create_loan(jsonb_build_object(
    'name','__test_sl_paused__','lender','Family','original_amount',5000,
    'disbursement_date','2026-01-01','interest_rate',0.0,'debit_account_id',v_debit
  )) INTO v_res;
  v_loan2 := (v_res->>'loan_id')::int;
  SELECT finance.fn_set_loan(jsonb_build_object('loan_id', v_loan2, 'status', 'active')) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL set_loan [active-no-annuity]: erwartet ok=false, got %', v_res; END IF;
  SELECT finance.fn_set_loan(jsonb_build_object('loan_id', v_loan2, 'monthly_annuity', 200)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL set_loan [rate ohne Termin]: erwartet ok=false, got %', v_res; END IF;
  SELECT finance.fn_set_loan(jsonb_build_object('loan_id', v_loan2, 'monthly_annuity', 200,
    'effective_from', (core.fn_today() + 10)::text)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true
     OR (SELECT status::text FROM finance.loans WHERE id = v_loan2) IS DISTINCT FROM 'active'
     OR (SELECT COALESCE(name, '-') || '|' || amount || '|' || status || '|' || (finance.fn_recurring_label(id)->'params'->>'name')
           FROM finance.recurring_payments WHERE id = (v_res->>'recurring_payment_id')::int)
        IS DISTINCT FROM '-|-200.00|active|__test_sl_paused__' THEN
    RAISE EXCEPTION 'FAIL set_loan [neue Kette]: got %', v_res; END IF;
  RAISE NOTICE 'PASS set_loan [ohne Rate: active -> ok:false, Rate ohne Termin -> ok:false, mit Termin -> Kette + aktiv]';

  -- TEST 8: Ursprungswerte nur bei einem zum Stichtag eroeffneten Kredit
  SELECT finance.fn_set_loan(jsonb_build_object('loan_id', v_loan, 'disbursement_date', '2025-12-01')) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL set_loan [frisch Ursprungswerte]: erwartet ok=false, got %', v_res; END IF;
  SELECT finance.fn_create_loan(jsonb_build_object(
    'name','__test_sl_run__','lender','Bank','current_balance',40000,'interest_rate',2.0,
    'monthly_annuity',400,'first_payment_date',(core.fn_today() + 15)::text,'debit_account_id',v_debit)) INTO v_res;
  v_run := (v_res->>'loan_id')::int;
  v_run_acc := (v_res->>'loan_account_id')::int;
  SELECT finance.fn_set_loan(jsonb_build_object('loan_id', v_run, 'disbursement_date', (core.fn_today() + 1)::text)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL set_loan [Datum Zukunft]: erwartet ok=false, got %', v_res; END IF;
  SELECT finance.fn_set_loan(jsonb_build_object('loan_id', v_run, 'original_amount', 30000)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR (v_res->>'opening_remaining_debt')::numeric IS DISTINCT FROM 40000 THEN
    RAISE EXCEPTION 'FAIL set_loan [Betrag < Eroeffnung]: got %', v_res; END IF;
  SELECT finance.fn_set_loan(jsonb_build_object('loan_id', v_run, 'original_amount', 60000, 'disbursement_date', '2019-03-01')) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true
     OR (SELECT original_amount::text || '|' || disbursement_date FROM finance.loans WHERE id = v_run) IS DISTINCT FROM '60000.00|2019-03-01'
     OR finance.fn_get_balance(v_run_acc) IS DISTINCT FROM -40000.00 THEN
    RAISE EXCEPTION 'FAIL set_loan [Ursprungswerte nachtragen]: got %', v_res; END IF;
  RAISE NOTICE 'PASS set_loan [Ursprungswerte: frisch ok:false, Zukunft/zu klein ok:false, laufend nachgetragen ohne Buchung]';

  -- TEST 9: Laufzeit -- Laufzeitende vor Zinsbindung ok:false; gueltig -> gespeichert + Vorschau im Return
  SELECT finance.fn_set_loan(jsonb_build_object('loan_id', v_run, 'interest_rate_fixed_until', '2031-01-01',
    'term_end_date', '2030-01-01')) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL set_loan [Laufzeit < Zinsbindung]: got %', v_res; END IF;
  SELECT finance.fn_set_loan(jsonb_build_object('loan_id', v_run, 'interest_rate_fixed_until', (core.fn_today() + 365)::text,
    'term_end_date', (core.fn_today() + 3650)::text)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true
     OR NOT ((v_res->>'balance_at_fixed_until')::numeric BETWEEN 35000 AND 40000)
     OR (v_res->>'balance_at_term_end')::numeric IS DISTINCT FROM 0
     OR (SELECT term_end_date FROM finance.loans WHERE id = v_run) IS DISTINCT FROM core.fn_today() + 3650 THEN
    RAISE EXCEPTION 'FAIL set_loan [Laufzeit]: got %', v_res; END IF;
  RAISE NOTICE 'PASS set_loan [Laufzeitende + Restschuld-Vorschau]';

  -- TEST 10: Korrektur direkt nach der Anlage (noch nichts faellig) -> in place, keine Historie
  SELECT finance.fn_set_loan(jsonb_build_object('loan_id', v_run, 'monthly_annuity', 450)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'split')::boolean IS DISTINCT FROM false
     OR (SELECT count(*) FROM finance.recurring_payments
         WHERE id IN (SELECT finance.fn_recurring_lineage((v_res->>'recurring_payment_id')::int))) <> 1
     OR (SELECT monthly_annuity FROM finance.loan_overview WHERE id = v_run) IS DISTINCT FROM 450.00 THEN
    RAISE EXCEPTION 'FAIL set_loan [Korrektur in place]: got %', v_res; END IF;
  RAISE NOTICE 'PASS set_loan [Korrektur ohne faellige Rate -> in place]';

  -- TEST 11: dieselben Werte noch einmal -> ok:false no_change ohne Write (keine zweite Karte);
  --   ein leerer Aufruf ebenso. Ein echter Unterschied in nur einem Feld bleibt ein Write.
  SELECT finance.fn_set_loan(jsonb_build_object('loan_id', v_run, 'interest_rate_fixed_until', (core.fn_today() + 365)::text,
    'term_end_date', (core.fn_today() + 3650)::text, 'disbursement_date', '2019-03-01', 'original_amount', '60000',
    'monthly_annuity', '450', 'name', (SELECT name FROM finance.loans WHERE id = v_run))) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR (v_res->>'no_change')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL set_loan [gleiche Werte]: erwartet ok=false no_change, got %', v_res; END IF;
  SELECT finance.fn_set_loan(jsonb_build_object('loan_id', v_run)) INTO v_res;
  IF (v_res->>'no_change')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL set_loan [leerer Aufruf]: erwartet no_change, got %', v_res; END IF;
  SELECT finance.fn_set_loan(jsonb_build_object('loan_id', v_run, 'term_end_date', (core.fn_today() + 3650)::text,
    'notes', 'Schlussrate 1000')) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true
     OR (SELECT notes FROM finance.loans WHERE id = v_run) IS DISTINCT FROM 'Schlussrate 1000' THEN
    RAISE EXCEPTION 'FAIL set_loan [ein Feld neu]: got %', v_res; END IF;
  RAISE NOTICE 'PASS set_loan [gleiche Werte -> no_change ohne Write, ein neues Feld -> Write]';
END $$;

-- Grenzen der Guards: Zins 0, Auszahlung am Erfassungstag und Kreditbetrag = erfasste Restschuld sind gueltig.
DO $$
DECLARE
  v_res  JSONB;
  v_giro INT;
  v_loan INT;
BEGIN
  SELECT (finance.fn_create_account(jsonb_build_object('name','__test_slg_giro__','account_type','cash',
    'currency','EUR'))->>'account_id')::int INTO v_giro;
  SELECT (finance.fn_create_loan(jsonb_build_object('name','__test_slg_kredit__','lender','B','current_balance',2400,'interest_rate',2,'monthly_annuity',100,
    'first_payment_date',(CURRENT_DATE + 15)::text,'debit_account_id',v_giro))->>'loan_id')::int INTO v_loan;

  v_res := finance.fn_set_loan(jsonb_build_object('loan_id',v_loan,'interest_rate',0));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL set_loan [Zins 0]: erwartet ok=true, got %', v_res; END IF;

  v_res := finance.fn_set_loan(jsonb_build_object('loan_id',v_loan,'original_amount',2400,
    'disbursement_date',core.fn_today()::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL set_loan [Betrag = Restschuld, Auszahlung heute]: erwartet ok=true, got %', v_res; END IF;
  RAISE NOTICE 'PASS set_loan [Zins 0, Betrag = Restschuld, Auszahlung am Erfassungstag gueltig]';
END $$;

-- "Abbezahlt" mit Restschuld nur ueber die Abloesung (tool_settle_loan bucht sie): status=paid_off -> {ok:false}.
DO $$
DECLARE r jsonb; v_debit int; v_loan int;
BEGIN
  v_debit := (finance.fn_create_account('{"name":"__t_sl_po_giro__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  r := finance.fn_create_loan(jsonb_build_object('name','__t_sl_po_kredit__','lender','Beispielbank','original_amount',50000,
         'disbursement_date',(CURRENT_DATE - 60)::text,'interest_rate',3.0,'monthly_annuity',900,'schedule_day_of_month',1,
         'first_payment_date',(CURRENT_DATE + 20)::text,'debit_account_id',v_debit));
  v_loan := (r->>'loan_id')::int;
  r := finance.fn_set_loan(jsonb_build_object('loan_id', v_loan, 'status', 'paid_off'));
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'reason' NOT LIKE '%tool_settle_loan%'
     OR (SELECT status::text FROM finance.loans WHERE id = v_loan) IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'FAIL set_loan [paid_off mit Restschuld -> ok:false]: %', r; END IF;
  RAISE NOTICE 'PASS set_loan [paid_off nur ueber die Abloesung]';
END $$;

-- Kreditgeber-Kopie am Kreditkonto (accounts.bank, Kuerzel der Mini-App-Kachel) zieht mit; eine von Hand gesetzte
-- abweichende Bank bleibt (Muster Namenskopie).
DO $$
DECLARE r jsonb; v_debit int; v_loan int; v_acc int;
BEGIN
  v_debit := (finance.fn_create_account('{"name":"__t_sl_bk_giro__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  r := finance.fn_create_loan(jsonb_build_object('name','__t_sl_bk_kredit__','lender','Buchenbank','current_balance',3000,
         'interest_rate',2.0,'monthly_annuity',100,'first_payment_date',(CURRENT_DATE + 20)::text,'debit_account_id',v_debit));
  v_loan := (r->>'loan_id')::int;
  SELECT loan_account_id INTO v_acc FROM finance.loans WHERE id = v_loan;
  r := finance.fn_set_loan(jsonb_build_object('loan_id', v_loan, 'lender', 'Ahornbank'));
  IF (r->>'ok')::boolean IS NOT TRUE OR (SELECT bank FROM finance.accounts WHERE id = v_acc) IS DISTINCT FROM 'Ahornbank' THEN
    RAISE EXCEPTION 'FAIL set_loan [Kreditgeber -> accounts.bank]: % / %', r, (SELECT bank FROM finance.accounts WHERE id = v_acc); END IF;
  UPDATE finance.accounts SET bank = 'Eigene Angabe' WHERE id = v_acc;
  r := finance.fn_set_loan(jsonb_build_object('loan_id', v_loan, 'lender', 'Eichenbank'));
  IF (SELECT bank FROM finance.accounts WHERE id = v_acc) IS DISTINCT FROM 'Eigene Angabe' THEN
    RAISE EXCEPTION 'FAIL set_loan [abweichende Bank bleibt]'; END IF;
  RAISE NOTICE 'PASS set_loan [Kreditgeber-Kopie am Kreditkonto]';
END $$;

ROLLBACK;
