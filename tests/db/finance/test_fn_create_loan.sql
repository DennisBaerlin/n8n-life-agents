-- tests/db/finance/test_fn_create_loan.sql
-- Testet fn_create_loan: Loan-Konto + Loan-Row + recurring_payment + Eröffnungs-Txn + Auszahlungs-Txn
BEGIN;

DO $$
DECLARE
  v_result     JSONB;
  v_debit_id          INT;
  v_disbursement_id   INT;
  v_loan_id    INT;
  v_loan_acc   INT;
  v_rp_id      INT;
  v_amount     NUMERIC := 200000;
  v_annuity    NUMERIC := 800;
  v_balance    NUMERIC;
  v_txn_count  INT;
BEGIN

  -- Voraussetzungen: Debit-Konto (Ratenzahlung) + Disbursement-Konto (Kreditauszahlung)
  SELECT finance.fn_create_account(
    '{"name":"__test_loan_debit__","account_type":"cash","currency":"EUR"}'::jsonb
  ) INTO v_result;
  v_debit_id := (v_result->>'account_id')::int;

  SELECT finance.fn_create_account(
    '{"name":"__test_loan_disbursement__","account_type":"cash","currency":"EUR"}'::jsonb
  ) INTO v_result;
  v_disbursement_id := (v_result->>'account_id')::int;

  -- fn_create_loan aufrufen (frischer Kredit, mit Auszahlung auf eigenes Konto)
  SELECT finance.fn_create_loan(
    jsonb_build_object(
      'name',                      '__test_kredit__',
      'lender',                    'TestBank',
      'original_amount',           v_amount,
      'disbursement_date',         (CURRENT_DATE - 30)::text,
      'interest_rate',             '3.0',
      'interest_rate_fixed_until', '2034-01-15',
      'monthly_annuity',           v_annuity,
      'schedule_day_of_month',     '15',
      'first_payment_date',        finance.fn_schedule_first_occurrence(CURRENT_DATE, 1::smallint, 'month', 15::smallint, NULL)::text,
      'disbursement_account_id',   v_disbursement_id,
      'debit_account_id',          v_debit_id
    )
  ) INTO v_result;

  IF NOT (v_result ? 'loan_id') THEN
    RAISE EXCEPTION 'FAIL fn_create_loan: kein loan_id in Result, got %', v_result;
  END IF;
  v_loan_id  := (v_result->>'loan_id')::int;
  v_loan_acc := (v_result->>'loan_account_id')::int;
  v_rp_id    := (v_result->>'recurring_payment_id')::int;

  -- Assert 1: Loan-Konto (account_type=loan) angelegt
  IF NOT EXISTS (
    SELECT 1 FROM finance.accounts
    WHERE id = v_loan_acc AND account_type = 'loan' AND name = 'Kredit __test_kredit__'
  ) THEN
    RAISE EXCEPTION 'FAIL fn_create_loan [1]: Loan-Konto nicht angelegt (id=%)', v_loan_acc;
  END IF;

  -- Assert 1b: der Abbuchungstag steht nur an der Raten-Kette (finance:V026: keine Kopie am Kredit)
  IF NOT EXISTS (
    SELECT 1 FROM finance.recurring_payments WHERE id = v_rp_id AND schedule_day_of_month = 15
  ) OR EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'finance' AND table_name = 'loans'
               AND column_name IN ('schedule_day_of_month', 'monthly_annuity', 'principal_rate')) THEN
    RAISE EXCEPTION 'FAIL fn_create_loan [1b]: Tag nicht an der Raten-Kette bzw. Kopie am Kredit (loan_id=%)', v_loan_id;
  END IF;

  -- Assert 2: Loan-Eröffnungssaldo = -original_amount (disbursement trigger)
  SELECT finance.fn_get_balance(v_loan_acc) INTO v_balance;
  IF v_balance IS DISTINCT FROM -v_amount THEN
    RAISE EXCEPTION 'FAIL fn_create_loan [2]: Loan-Konto-Balance sollte %, got %', -v_amount, v_balance;
  END IF;

  -- Assert 3: recurring_payment für Monatsrate angelegt
  IF v_rp_id IS NULL THEN
    RAISE EXCEPTION 'FAIL fn_create_loan [3]: recurring_payment_id ist NULL (Annuität war gesetzt)';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM finance.recurring_payments
    WHERE id = v_rp_id AND amount = -v_annuity AND account_id = v_debit_id
  ) THEN
    RAISE EXCEPTION 'FAIL fn_create_loan [3]: recurring_payment nicht korrekt (rp_id=%)', v_rp_id;
  END IF;

  -- Assert 4: Auszahlungs-Txn auf Disbursement-Konto (+original_amount)
  SELECT finance.fn_get_balance(v_disbursement_id) INTO v_balance;
  IF v_balance IS DISTINCT FROM v_amount THEN
    RAISE EXCEPTION 'FAIL fn_create_loan [4]: Disbursement-Balance sollte %, got %', v_amount, v_balance;
  END IF;

  -- Assert 5: Beide Transaktionen (Eröffnung + Auszahlung) mit category=disbursement
  SELECT COUNT(*) INTO v_txn_count
  FROM finance.transactions
  WHERE loan_id = v_loan_id AND category = 'disbursement';

  IF v_txn_count <> 2 THEN
    RAISE EXCEPTION 'FAIL fn_create_loan [5]: erwartet 2 disbursement-Txns, got %', v_txn_count;
  END IF;

  RAISE NOTICE 'PASS fn_create_loan: loan_id=%, loan_acc=%, rp_id=%, txns=%',
    v_loan_id, v_loan_acc, v_rp_id, v_txn_count;

  -- Assert 6: der ohne borrower_person_id angelegte Kredit -> NULL = Haushalt.
  IF NOT EXISTS (SELECT 1 FROM finance.loans WHERE id = v_loan_id AND borrower_person_id IS NULL) THEN
    RAISE EXCEPTION 'FAIL fn_create_loan [6]: ohne borrower_person_id muss NULL=Haushalt sein';
  END IF;
  -- Mit typisiertem Kreditnehmer (Slug):
  INSERT INTO agent.persons (person_id, full_name, role)
  VALUES ('__test_loan_borrower', 'Test Kreditnehmer', 'partner') ON CONFLICT (person_id) DO NOTHING;
  SELECT finance.fn_create_loan(jsonb_build_object(
    'name','__test_kredit_b__','lender','TestBank','borrower_person_id','__test_loan_borrower',
    'original_amount',50000,'disbursement_date',(CURRENT_DATE - 30)::text,'interest_rate','3.0',
    'monthly_annuity',300,'schedule_day_of_month','15','first_payment_date',finance.fn_schedule_first_occurrence(CURRENT_DATE, 1::smallint, 'month', 15::smallint, NULL)::text,'debit_account_id',v_debit_id
  )) INTO v_result;
  v_loan_id := (v_result->>'loan_id')::int;
  IF NOT EXISTS (SELECT 1 FROM finance.loans WHERE id = v_loan_id AND borrower_person_id = '__test_loan_borrower') THEN
    RAISE EXCEPTION 'FAIL fn_create_loan [6b]: borrower_person_id nicht gesetzt (id=%)', v_loan_id;
  END IF;
  RAISE NOTICE 'PASS fn_create_loan [6 borrower_person_id Slug gesetzt + NULL=Haushalt]';

END $$;

-- ============================================================
-- Korrigierbare Ablehnungen vor dem Write + Raten-Stichtag
-- ============================================================
DO $$
DECLARE
  v_res   JSONB;
  v_giro  INT;
  v_usd   INT;
  v_open  INT;
  v_base  JSONB;
  r       RECORD;
BEGIN
  SELECT (finance.fn_create_account('{"name":"__test_lg_giro__","account_type":"cash"}'::jsonb)->>'account_id')::int INTO v_giro;
  SELECT (finance.fn_create_account('{"name":"__test_lg_usd__","account_type":"cash","currency":"USD"}'::jsonb)->>'account_id')::int INTO v_usd;
  v_base := jsonb_build_object('lender','Bank','original_amount',20000,'disbursement_date','2020-01-01',
    'interest_rate',4,'schedule_day_of_month',1,'debit_account_id',v_giro);

  FOR r IN SELECT * FROM (VALUES
      ('rate ohne Datum',        jsonb_build_object('monthly_annuity',350)),
      ('Restschuld > Summe',     jsonb_build_object('current_balance',25000)),
      ('Restschuld 0',           jsonb_build_object('current_balance',0)),
      ('Auszahlung bei laufend', jsonb_build_object('current_balance',15000,'disbursement_account_id',v_giro)),
      ('USD-Abbuchungskonto',    jsonb_build_object('debit_account_id',v_usd))
    ) t(label, delta)
  LOOP
    SELECT finance.fn_create_loan(v_base || r.delta || jsonb_build_object('name','__test_lg_' || r.label)) INTO v_res;
    IF (v_res->>'ok')::boolean IS DISTINCT FROM false
       OR EXISTS (SELECT 1 FROM finance.loans WHERE name = '__test_lg_' || r.label) THEN
      RAISE EXCEPTION 'FAIL fn_create_loan [guard %]: ok=false ohne Write erwartet, got %', r.label, v_res;
    END IF;
  END LOOP;
  RAISE NOTICE 'PASS fn_create_loan [Guards: Rate ohne Datum, Restschuld >Summe/0, Auszahlung bei laufendem Kredit, USD-Konto]';

  -- Laufender Kredit auf Konto mit Eroeffnungssaldo: Rate zaehlt ab Stichtag, Anker bleibt
  SELECT (finance.fn_create_account('{"name":"__test_lg_open__","account_type":"cash","opening_balance":1000}'::jsonb)->>'account_id')::int INTO v_open;
  SELECT finance.fn_create_loan(v_base || jsonb_build_object('name','__test_lg_running','current_balance',15000,
    'monthly_annuity',350,'first_payment_date','2020-02-01','debit_account_id',v_open)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true
     OR (SELECT valid_from::text || '|' || first_payment_date FROM finance.recurring_payments
         WHERE id = (v_res->>'recurring_payment_id')::int) IS DISTINCT FROM CURRENT_DATE::text || '|2020-02-01' THEN
    RAISE EXCEPTION 'FAIL fn_create_loan [stichtag]: Rate ab heute + Anker 2020-02-01 erwartet, got %', v_res;
  END IF;
  RAISE NOTICE 'PASS fn_create_loan [laufender Kredit: Rate ab Eroeffnungssaldo-Stichtag]';
END $$;

-- ============================================================
-- Laufender Kredit (erfundene Werte): = Restschuld HEUTE + Zins + Rate + naechste Faelligkeit
--   (A) Eroeffnung zum Stichtag heute (nicht zum Auszahlungsdatum), Kreditkonto mit opening_balance_date;
--   (C) Ursprungswerte optional, Aufteilung der 1. Rate aus der Restschuld, Rate < Monatszins abgelehnt.
-- ============================================================
DO $$
DECLARE
  v_res   JSONB;
  v_giro  INT;
  v_acc   INT;
  v_base  JSONB;
  r       RECORD;
BEGIN
  SELECT (finance.fn_create_account('{"name":"__test_lr_giro__","account_type":"cash"}'::jsonb)->>'account_id')::int INTO v_giro;
  -- laufend: nur Restschuld 70.000 / Zins 1,2 % / Rate 600 / naechste Faelligkeit / Abbuchungskonto
  v_base := jsonb_build_object('lender','Testbank','current_balance',70000,'interest_rate',1.2,
    'monthly_annuity',600,'schedule_day_of_month',-2,'first_payment_date',(core.fn_today() + 20)::text,
    'debit_account_id',v_giro);

  v_res := finance.fn_create_loan(v_base || '{"name":"__test_lr_minimal__"}'::jsonb);
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL [laufend minimal]: ok:true erwartet (Ursprungswerte optional), got %', v_res; END IF;
  v_acc := (v_res->>'loan_account_id')::int;
  -- (A) Eroeffnung heute, nicht vorher
  IF (SELECT transaction_date FROM finance.transactions WHERE account_id = v_acc AND category = 'disbursement')
     IS DISTINCT FROM core.fn_today() THEN
    RAISE EXCEPTION 'FAIL [laufend Stichtag]: Eroeffnung nicht zum Stichtag heute'; END IF;
  IF finance.fn_get_balance_as_of(v_acc, core.fn_today() - 1) IS DISTINCT FROM 0::numeric THEN
    RAISE EXCEPTION 'FAIL [laufend Stichtag]: Saldo gestern % statt 0', finance.fn_get_balance_as_of(v_acc, core.fn_today() - 1); END IF;
  IF (SELECT opening_balance_date FROM finance.accounts WHERE id = v_acc) IS DISTINCT FROM core.fn_today()
     OR (v_res->>'opening_balance_date')::date IS DISTINCT FROM core.fn_today() THEN
    RAISE EXCEPTION 'FAIL [laufend Stichtag]: opening_balance_date nicht heute, got %', v_res; END IF;
  -- Rate zaehlt ab Stichtag; -2 gespeichert
  IF (SELECT valid_from FROM finance.recurring_payments WHERE id = (v_res->>'recurring_payment_id')::int) < core.fn_today()
     OR (SELECT schedule_day_of_month FROM finance.recurring_payments WHERE id = (v_res->>'recurring_payment_id')::int) IS DISTINCT FROM -2 THEN
    RAISE EXCEPTION 'FAIL [laufend rp]: valid_from vor heute oder -2 nicht gespeichert'; END IF;
  -- Post-State: Restschuld + DB-Aufteilung der 1. Rate (70.000 * 1,2 % / 12 = 70,00 Zins, 530,00 Tilgung)
  IF (v_res->>'remaining_debt')::numeric IS DISTINCT FROM 70000
     OR (v_res->>'first_rate_interest')::numeric IS DISTINCT FROM 70.00
     OR (v_res->>'first_rate_principal')::numeric IS DISTINCT FROM 530.00
     OR v_res->'disbursement_balance' IS DISTINCT FROM 'null'::jsonb THEN
    RAISE EXCEPTION 'FAIL [laufend Post-State]: got %', v_res; END IF;
  IF EXISTS (SELECT 1 FROM finance.loans WHERE id = (v_res->>'loan_id')::int
             AND (original_amount IS NOT NULL OR disbursement_date IS NOT NULL)) THEN
    RAISE EXCEPTION 'FAIL [laufend minimal]: Ursprungswerte nicht NULL'; END IF;
  RAISE NOTICE 'PASS [laufend minimal: Eroeffnung heute, opening_balance_date, rp ab heute, -2, Aufteilung 70/530]';

  -- laufend mit Ursprungswerten + Laufzeit: Eroeffnung trotzdem heute, Werte gespeichert; die anfaengliche
  -- Tilgung wird abgeleitet (600 x 12 / 150.000 = 4,8 % - 1,2 % Zins = 3,60 %), nie gespeichert; Restschuld-Vorschau
  -- zum Zinsbindungsende vorhanden und plausibel, ohne Laufzeitende NULL.
  v_res := finance.fn_create_loan(v_base || jsonb_build_object('name','__test_lr_full__','original_amount',150000,
    'disbursement_date','2018-03-01','interest_rate_fixed_until',(core.fn_today() + 730)::text,
    'term_end_date',(core.fn_today() + 7300)::text));
  v_acc := (v_res->>'loan_account_id')::int;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true
     OR (SELECT transaction_date FROM finance.transactions WHERE account_id = v_acc AND category = 'disbursement')
        IS DISTINCT FROM core.fn_today()
     OR NOT EXISTS (SELECT 1 FROM finance.loans WHERE id = (v_res->>'loan_id')::int
                    AND original_amount = 150000 AND disbursement_date = '2018-03-01'
                    AND term_end_date = core.fn_today() + 7300)
     OR (v_res->>'initial_principal_rate')::numeric IS DISTINCT FROM 3.60
     OR NOT ((v_res->>'balance_at_fixed_until')::numeric BETWEEN 50000 AND 70000)
     OR (v_res->>'balance_at_term_end')::numeric IS DISTINCT FROM 0 THEN
    RAISE EXCEPTION 'FAIL [laufend voll]: Eroeffnung heute, Ursprungswerte, 3,60 %%, Vorschau erwartet, got %', v_res; END IF;
  IF (finance.fn_create_loan(v_base || '{"name":"__test_lr_nofix__"}'::jsonb)->>'balance_at_fixed_until') IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [Vorschau ohne Datum]: NULL erwartet'; END IF;
  RAISE NOTICE 'PASS [laufend mit Ursprungswerten + Laufzeit: Werte gespeichert, Tilgung 3,60 abgeleitet, Vorschau]';

  -- frisch ohne Datum (Auszahlung an Dritte): Eroeffnung zum Stichtag heute, Datum spaeter nachtragbar
  v_res := finance.fn_create_loan(v_base || '{"name":"__test_lr_nodate__","current_balance":"","original_amount":50000}'::jsonb);
  v_acc := (v_res->>'loan_account_id')::int;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true
     OR (SELECT opening_balance_date FROM finance.accounts WHERE id = v_acc) IS DISTINCT FROM core.fn_today()
     OR finance.fn_get_balance(v_acc) IS DISTINCT FROM -50000.00 THEN
    RAISE EXCEPTION 'FAIL [frisch ohne Datum]: Eroeffnung heute erwartet, got %', v_res; END IF;
  RAISE NOTICE 'PASS [frisch ohne Datum: Eroeffnung zum Stichtag heute]';

  -- Korrigierbare Ablehnungen ohne Write
  FOR r IN SELECT * FROM (VALUES
      ('frisch ohne Betrag',       '{"current_balance":"","disbursement_date":"2026-01-02"}'::jsonb),
      ('ohne Restschuld',          '{"current_balance":""}'::jsonb),
      ('Auszahlung in Zukunft',    jsonb_build_object('current_balance','','original_amount',50000,'disbursement_date',(core.fn_today() + 5)::text)),
      ('Laufzeit vor Zinsbindung', '{"interest_rate_fixed_until":"2030-01-01","term_end_date":"2029-01-01"}'::jsonb),
      ('Auszahlung ohne Betrag',   jsonb_build_object('disbursement_account_id', v_giro)),
      ('Rate unter Monatszins',    '{"monthly_annuity":60}'::jsonb),
      ('Zinssatz fehlt',           '{"interest_rate":""}'::jsonb)
    ) t(label, delta)
  LOOP
    v_res := finance.fn_create_loan(v_base || r.delta || jsonb_build_object('name','__test_lr_' || r.label));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'reason' IS NULL
       OR EXISTS (SELECT 1 FROM finance.loans WHERE name = '__test_lr_' || r.label) THEN
      RAISE EXCEPTION 'FAIL [guard %]: ok:false ohne Write erwartet, got %', r.label, v_res; END IF;
  END LOOP;
  v_res := finance.fn_create_loan(v_base || '{"name":"__test_lr_low__","monthly_annuity":60}'::jsonb);
  IF (v_res->>'interest')::numeric IS DISTINCT FROM 70.00 THEN
    RAISE EXCEPTION 'FAIL [Rate unter Monatszins]: Zins 70,00 im Ergebnis erwartet, got %', v_res; END IF;
  -- Restschuld > Kreditbetrag nennt genau diesen Grund (nicht "neuer Kredit braucht ...")
  v_res := finance.fn_create_loan(v_base || '{"name":"__test_lr_over__","original_amount":20000,"current_balance":25000}'::jsonb);
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'reason' NOT LIKE '%not above the original amount%' THEN
    RAISE EXCEPTION 'FAIL [Restschuld > Betrag]: falscher Grund, got %', v_res; END IF;
  RAISE NOTICE 'PASS [Guards: frisch ohne Betrag, ohne Restschuld, Auszahlung in Zukunft, Laufzeit vor Zinsbindung, Auszahlungskonto bei laufend, Rate < Monatszins, Zins fehlt, Restschuld > Betrag]';

  -- Frischer Kredit: Eroeffnung bleibt am Auszahlungsdatum; Post-State beider Konten + Aufteilung
  DECLARE v_disb INT;
  BEGIN
    SELECT (finance.fn_create_account('{"name":"__test_lr_payout__","account_type":"cash"}'::jsonb)->>'account_id')::int INTO v_disb;
    v_res := finance.fn_create_loan(jsonb_build_object('name','__test_lr_fresh__','lender','Testbank',
      'original_amount',40000,'disbursement_date',(core.fn_today() - 3)::text,'interest_rate',6,'monthly_annuity',700,
      'first_payment_date',(core.fn_today() + 27)::text,'disbursement_account_id',v_disb,'debit_account_id',v_giro));
    v_acc := (v_res->>'loan_account_id')::int;
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true
       OR (SELECT min(transaction_date) FROM finance.transactions WHERE account_id = v_acc) IS DISTINCT FROM core.fn_today() - 3
       OR (SELECT opening_balance_date FROM finance.accounts WHERE id = v_acc) IS NOT NULL
       OR (v_res->>'remaining_debt')::numeric IS DISTINCT FROM 40000
       OR (v_res->>'disbursement_balance')::numeric IS DISTINCT FROM 40000
       OR (v_res->>'first_rate_interest')::numeric IS DISTINCT FROM 200.00
       OR (v_res->>'first_rate_principal')::numeric IS DISTINCT FROM 500.00 THEN
      RAISE EXCEPTION 'FAIL [frisch]: Eroeffnung am Auszahlungstag + Post-State erwartet, got %', v_res; END IF;
  END;
  RAISE NOTICE 'PASS [frisch: Eroeffnung am Auszahlungsdatum, Post-State 40000/40000, Aufteilung 200/500]';

  -- Spiegelnder CHECK: Auszahlungskonto ohne Kreditbetrag (direktes DML)
  BEGIN
    UPDATE finance.loans SET disbursement_account_id = v_giro WHERE name = '__test_lr_minimal__';
    RAISE EXCEPTION 'FAIL [CHECK]: Auszahlungskonto ohne original_amount akzeptiert';
  EXCEPTION WHEN check_violation THEN NULL; END;
  RAISE NOTICE 'PASS [CHECK finance_loans_disbursement_needs_amount]';
END $$;

-- Grenzen der Guards: Rate 0, Auszahlungskonto ohne Datum, Laufzeitende = Zinsbindungsende/Auszahlung ist gueltig.
DO $$
DECLARE
  v_res  JSONB;
  v_giro INT;
  v_base JSONB;
BEGIN
  SELECT (finance.fn_create_account(jsonb_build_object('name','__test_clg_giro__','account_type','cash',
    'currency','EUR'))->>'account_id')::int INTO v_giro;
  v_base := jsonb_build_object('lender','__test_clg_bank__','original_amount',9000,
    'current_balance',9000,'disbursement_date',(CURRENT_DATE - 10)::text,'interest_rate',4,
    'first_payment_date',(CURRENT_DATE + 20)::text,'debit_account_id',v_giro);

  -- zinslos, damit nicht schon die Mindest-Rate (Monatszins) greift
  v_res := finance.fn_create_loan(v_base || jsonb_build_object('name','__test_clg_r0__','monthly_annuity',0,'interest_rate',0));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL [Rate 0]: erwartet ok=false, got %', v_res; END IF;

  v_res := finance.fn_create_loan((v_base - 'disbursement_date') || jsonb_build_object('name','__test_clg_nodate__',
    'monthly_annuity',200,'disbursement_account_id',v_giro));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL [Auszahlungskonto ohne Datum]: erwartet ok=false, got %', v_res; END IF;

  v_res := finance.fn_create_loan(v_base || jsonb_build_object('name','__test_clg_fixend__','monthly_annuity',200,
    'interest_rate_fixed_until',(CURRENT_DATE + 3650)::text,'term_end_date',(CURRENT_DATE + 3650)::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL [Laufzeitende = Zinsbindungsende]: erwartet ok=true, got %', v_res; END IF;

  v_res := finance.fn_create_loan(v_base || jsonb_build_object('name','__test_clg_disbend__','original_amount',100,
    'current_balance',100,'term_end_date',(CURRENT_DATE - 10)::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL [Laufzeitende = Auszahlungstag]: erwartet ok=true, got %', v_res; END IF;
  RAISE NOTICE 'PASS [Guard-Grenzen: Rate 0 / Konto ohne Datum abgelehnt, gleiche Enddaten gueltig]';
END $$;

-- Dubletten-Hinweis: gleiche Bank + gleiche Rate zaehlt nur, wenn der neue Kredit keinen Betrag nennt.
DO $$
DECLARE
  v_res  JSONB;
  v_giro INT;
BEGIN
  SELECT (finance.fn_create_account(jsonb_build_object('name','__test_cls_giro__','account_type','cash',
    'currency','EUR'))->>'account_id')::int INTO v_giro;
  v_res := finance.fn_create_loan(jsonb_build_object('name','__test_cls_a__','lender','__test_cls_bank__','original_amount',8000,'current_balance',8000,'disbursement_date',(CURRENT_DATE - 10)::text,'interest_rate',3,
    'monthly_annuity',250,'first_payment_date',(CURRENT_DATE + 20)::text,'debit_account_id',v_giro));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [Setup Kredit A]: %', v_res; END IF;

  v_res := finance.fn_create_loan(jsonb_build_object('name','__test_cls_b__','lender','__test_cls_bank__','original_amount',5000,'current_balance',5000,'disbursement_date',(CURRENT_DATE - 10)::text,'interest_rate',3,
    'monthly_annuity',250,'first_payment_date',(CURRENT_DATE + 20)::text,'debit_account_id',v_giro));
  IF jsonb_array_length(v_res->'card_lines') <> 0 THEN
    RAISE EXCEPTION 'FAIL [Hinweis bei anderem Betrag]: erwartet keinen, got %', v_res->'card_lines'; END IF;

  v_res := finance.fn_create_loan(jsonb_build_object('name','__test_cls_c__','lender','__test_cls_bank__','current_balance',4000,'interest_rate',3,
    'monthly_annuity',250,'first_payment_date',(CURRENT_DATE + 20)::text,'debit_account_id',v_giro));
  IF v_res->'card_lines'->0->'params'->>'name' IS DISTINCT FROM '__test_cls_a__' THEN
    RAISE EXCEPTION 'FAIL [Hinweis ohne Betrag, gleiche Rate]: erwartet __test_cls_a__, got %', v_res; END IF;
  RAISE NOTICE 'PASS [Dubletten-Hinweis: Betrag schlaegt Rate, ohne Betrag zaehlt die Rate]';
END $$;

-- Raten-Kette gilt ab dem spaeteren Stichtag beider Konten: Abbuchungskonto mit heute genanntem Saldo.
DO $$
DECLARE
  v_res  JSONB;
  v_giro INT;
  v_from DATE;
BEGIN
  SELECT (finance.fn_create_account(jsonb_build_object('name','__test_clv_giro__','account_type','cash',
    'currency','EUR','opening_balance',500))->>'account_id')::int INTO v_giro;
  v_res := finance.fn_create_loan(jsonb_build_object('name','__test_clv_kredit__','lender','B','original_amount',3000,'current_balance',3000,'disbursement_date',(CURRENT_DATE - 40)::text,'interest_rate',3,
    'monthly_annuity',150,'first_payment_date',(CURRENT_DATE - 10)::text,'debit_account_id',v_giro));
  SELECT valid_from INTO v_from FROM finance.recurring_payments WHERE id = (v_res->>'recurring_payment_id')::int;
  IF v_from IS DISTINCT FROM core.fn_today() THEN
    RAISE EXCEPTION 'FAIL [valid_from]: erwartet heute (Saldo-Stichtag Abbuchungskonto), got % / %', v_from, v_res; END IF;
  RAISE NOTICE 'PASS [Raten-Kette ab dem spaeteren Konto-Stichtag]';
END $$;

-- Finanzierte Immobilie: unbekannte oder unlesbare Nummer -> korrigierbar ohne Write (nicht FK-/Cast-Fehler mit Alarm); Anfuehrungszeichen
-- um eine gueltige Nummer liest die Karte mit, also auch die fn
DO $$
DECLARE
  v_res  JSONB;
  v_giro INT;
  v_re   INT;
  v_n    INT;
  v_raw  TEXT;
BEGIN
  v_giro := (finance.fn_create_account('{"name":"__test_clr_giro__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_re   := (finance.fn_create_real_estate('{"name":"__test_clr_haus__","current_value":300000}'::jsonb)->>'real_estate_id')::int;
  SELECT count(*) INTO v_n FROM finance.accounts;
  FOREACH v_raw IN ARRAY ARRAY['999999999', '99999999999999999999', 'Haus am See', '1.5', '-1'] LOOP
    v_res := finance.fn_create_loan(jsonb_build_object('name','__test_clr_kredit__','lender','B','current_balance',1000,'interest_rate',3,
      'debit_account_id',v_giro,'real_estate_id',v_raw));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'code' IS DISTINCT FROM 'not_found' OR position(v_raw IN v_res->>'reason') = 0 THEN
      RAISE EXCEPTION 'FAIL [Immobilie %]: erwartet not_found mit der Eingabe im Grund, got %', v_raw, v_res; END IF;
  END LOOP;
  IF (SELECT count(*) FROM finance.accounts) <> v_n THEN RAISE EXCEPTION 'FAIL [Immobilie]: Kreditkonto trotz Ablehnung angelegt'; END IF;
  v_res := finance.fn_create_loan(jsonb_build_object('name','__test_clr_kredit__','lender','B','current_balance',1000,'interest_rate',3,
    'debit_account_id',v_giro,'real_estate_id',' "' || v_re || '" '));
  IF (SELECT real_estate_id FROM finance.loans WHERE id = (v_res->>'loan_id')::int) IS DISTINCT FROM v_re THEN
    RAISE EXCEPTION 'FAIL [Immobilie in Anfuehrungszeichen]: erwartet %, got %', v_re, v_res; END IF;
  RAISE NOTICE 'PASS [finanzierte Immobilie: unbekannt -> not_found, Anfuehrungszeichen egal]';
END $$;

ROLLBACK;
