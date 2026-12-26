-- tests/db/finance/test_fn_settle_loan.sql
-- Testet fn_settle_loan: Abloesung (Restschuld -> 0, status=paid_off, Rate beendet),
-- Umschuldung (new_loan_name), Abloesung mit Zinsanteil, Guards (Betrag < Restschuld / keine Restschuld / Datum in der Zukunft), 2-Bein group_id.
BEGIN;

DO $$
DECLARE
  v_res     JSONB;
  v_debit   INT;
  v_loan    INT;
  v_loanacc INT;
  v_rp      INT;
  v_loan2   INT; v_lacc2 INT;
  v_loan3   INT; v_lacc3 INT;
  v_giro    NUMERIC;
  v_lbal    NUMERIC;
  v_status  TEXT;
  v_rpstat  TEXT;
  v_rpvalid DATE;
  v_grp     UUID;
BEGIN
  SELECT (finance.fn_create_account('{"name":"__test_sl_debit__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int INTO v_debit;

  -- Kredit 1: Restschuld 10000
  SELECT finance.fn_create_loan(jsonb_build_object(
    'name','__test_sl_full__','lender','TB','original_amount','10000','current_balance','10000',
    'disbursement_date',CURRENT_DATE::text,'interest_rate','3','monthly_annuity','500',
    'schedule_day_of_month','1','first_payment_date',CURRENT_DATE::text,'debit_account_id',v_debit)) INTO v_res;
  v_loan := (v_res->>'loan_id')::int; v_loanacc := (v_res->>'loan_account_id')::int; v_rp := (v_res->>'recurring_payment_id')::int;

  -- TEST 1: Abloesung mit Default-Betrag (= Restschuld) -> Loan-Saldo 0, paid_off, Rate beendet
  SELECT finance.fn_settle_loan(jsonb_build_object(
    'loan_name','__test_sl_full__','debit_account_id',v_debit,'settlement_date',CURRENT_DATE::text)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL settle_loan [full]: erwartet ok=true, got %', v_res; END IF;
  IF (v_res->>'remaining_debt')::numeric IS DISTINCT FROM 10000 THEN
    RAISE EXCEPTION 'FAIL settle_loan [remaining_debt]: erwartet 10000, got %', v_res->>'remaining_debt'; END IF;
  SELECT finance.fn_get_balance(v_loanacc) INTO v_lbal;
  IF v_lbal IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'FAIL settle_loan [loan-bal]: erwartet 0, got %', v_lbal; END IF;
  SELECT finance.fn_get_balance(v_debit) INTO v_giro;
  IF v_giro IS DISTINCT FROM -10000 THEN RAISE EXCEPTION 'FAIL settle_loan [giro-bal]: erwartet -10000, got %', v_giro; END IF;
  SELECT status::text INTO v_status FROM finance.loans WHERE id = v_loan;
  IF v_status IS DISTINCT FROM 'paid_off' THEN RAISE EXCEPTION 'FAIL settle_loan [status]: erwartet paid_off, got %', v_status; END IF;
  SELECT status::text, valid_to INTO v_rpstat, v_rpvalid FROM finance.recurring_payments WHERE id = v_rp;
  IF v_rpstat IS DISTINCT FROM 'paused' OR v_rpvalid IS DISTINCT FROM CURRENT_DATE THEN
    RAISE EXCEPTION 'FAIL settle_loan [rate-beendet]: erwartet paused + valid_to=heute, got %/%', v_rpstat, v_rpvalid; END IF;
  -- beide Beine teilen eine group_id
  SELECT group_id INTO v_grp FROM finance.transactions WHERE id = (v_res->>'settlement_tx_id')::int;
  SELECT COUNT(*) INTO v_status FROM finance.transactions WHERE group_id = v_grp;
  IF v_status::int <> 2 THEN RAISE EXCEPTION 'FAIL settle_loan [group_id]: erwartet 2 Beine, got %', v_status; END IF;
  RAISE NOTICE 'PASS settle_loan [full: Saldo 0, paid_off, Rate beendet, group_id]';

  -- TEST 2: Abloesung mit Zinsanteil (Betrag > Restschuld)
  SELECT finance.fn_create_loan(jsonb_build_object(
    'name','__test_sl_interest__','lender','TB','original_amount','10000','current_balance','10000',
    'disbursement_date',CURRENT_DATE::text,'interest_rate','3','monthly_annuity','500',
    'schedule_day_of_month','1','first_payment_date',CURRENT_DATE::text,'debit_account_id',v_debit)) INTO v_res;
  v_loan2 := (v_res->>'loan_id')::int; v_lacc2 := (v_res->>'loan_account_id')::int;
  SELECT finance.fn_settle_loan(jsonb_build_object(
    'loan_name','__test_sl_interest__','debit_account_id',v_debit,'settlement_amount','10100','settlement_date',CURRENT_DATE::text)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'interest')::numeric IS DISTINCT FROM 100 THEN
    RAISE EXCEPTION 'FAIL settle_loan [interest]: erwartet ok=true interest=100, got %', v_res; END IF;
  SELECT finance.fn_get_balance(v_lacc2) INTO v_lbal;
  IF v_lbal IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'FAIL settle_loan [interest loan-bal]: erwartet 0, got %', v_lbal; END IF;
  RAISE NOTICE 'PASS settle_loan [interest: interest=100, Saldo 0]';

  -- TEST 3: Betrag < Restschuld -> {ok:false}
  SELECT finance.fn_create_loan(jsonb_build_object(
    'name','__test_sl_under__','lender','TB','original_amount','10000','current_balance','10000',
    'disbursement_date',CURRENT_DATE::text,'interest_rate','3','monthly_annuity','500',
    'schedule_day_of_month','1','first_payment_date',CURRENT_DATE::text,'debit_account_id',v_debit)) INTO v_res;
  v_loan3 := (v_res->>'loan_id')::int; v_lacc3 := (v_res->>'loan_account_id')::int;
  SELECT finance.fn_settle_loan(jsonb_build_object(
    'loan_name','__test_sl_under__','debit_account_id',v_debit,'settlement_amount','5000','settlement_date',CURRENT_DATE::text)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL settle_loan [under]: erwartet ok=false, got %', v_res; END IF;
  SELECT finance.fn_get_balance(v_lacc3) INTO v_lbal;
  IF v_lbal IS DISTINCT FROM -10000 THEN RAISE EXCEPTION 'FAIL settle_loan [under: Saldo veraendert]'; END IF;
  RAISE NOTICE 'PASS settle_loan [under: ok=false, nichts gebucht]';

  -- TEST 4: keine Restschuld (manuell auf 0 getilgt) -> {ok:false}
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, loan_id)
  VALUES (v_lacc3, 10000, CURRENT_DATE, 'principal', v_loan3);  -- Saldo -> 0, Kredit bleibt aktiv
  SELECT finance.fn_settle_loan(jsonb_build_object(
    'loan_name','__test_sl_under__','debit_account_id',v_debit,'settlement_date',CURRENT_DATE::text)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL settle_loan [no-debt]: erwartet ok=false, got %', v_res; END IF;
  RAISE NOTICE 'PASS settle_loan [no-debt: ok=false]';

  -- TEST 5: not-found -> {ok:false, reason, candidates} als Daten (Probelauf vor der Karte)
  SELECT finance.fn_settle_loan(jsonb_build_object('loan_name','__test_sl_missing__','debit_account_id',v_debit,'settlement_date',CURRENT_DATE::text)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'reason' NOT LIKE '%not found%' OR NOT (v_res ? 'candidates') THEN
    RAISE EXCEPTION 'FAIL settle_loan [not-found -> ok:false]: %', v_res; END IF;
  RAISE NOTICE 'PASS settle_loan [not-found -> ok:false]';
  -- TEST: Abloesung in der Zukunft -> nichts gebucht, Kredit laeuft weiter; heute geht
  SELECT finance.fn_create_loan(jsonb_build_object(
    'name','__test_sl_future__','lender','TB','original_amount','6000','disbursement_date',CURRENT_DATE::text,'interest_rate','3',
    'monthly_annuity','500','first_payment_date',(CURRENT_DATE + 5)::text,'debit_account_id',v_debit)) INTO v_res;
  v_loan := (v_res->>'loan_id')::int; v_loanacc := (v_res->>'loan_account_id')::int;
  SELECT finance.fn_get_balance(v_debit) INTO v_giro;
  SELECT finance.fn_settle_loan(jsonb_build_object(
    'loan_name','__test_sl_future__','debit_account_id',v_debit,'settlement_date',(CURRENT_DATE + 1)::text)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'code' IS DISTINCT FROM 'payoff_in_future'
     OR finance.fn_get_balance(v_loanacc) IS DISTINCT FROM -6000 OR finance.fn_get_balance(v_debit) IS DISTINCT FROM v_giro
     OR (SELECT status::text FROM finance.loans WHERE id = v_loan) IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'FAIL settle_loan [Zukunft]: %', v_res; END IF;
  SELECT finance.fn_settle_loan(jsonb_build_object(
    'loan_name','__test_sl_future__','debit_account_id',v_debit,'settlement_date',CURRENT_DATE::text)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL settle_loan [heute]: %', v_res; END IF;
  RAISE NOTICE 'PASS settle_loan [Abloesung in der Zukunft -> payoff_in_future, nichts gebucht]';
END $$;

-- Belastungskonto in fremder Waehrung -> {ok:false}, nichts gebucht
-- (die Abloesesumme ist in Kreditwaehrung; ein USD-Konto wuerde sie still als USD abbuchen).
DO $$
DECLARE v_res JSONB; v_eur INT; v_usd INT; v_lacc INT;
BEGIN
  SELECT (finance.fn_create_account('{"name":"__test_sl_cur_eur__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int INTO v_eur;
  SELECT (finance.fn_create_account('{"name":"__test_sl_cur_usd__","account_type":"cash","currency":"USD"}'::jsonb)->>'account_id')::int INTO v_usd;
  v_res := finance.fn_create_loan(jsonb_build_object('name','__test_sl_cur__','lender','TB','original_amount','5000',
    'current_balance','5000','disbursement_date',CURRENT_DATE::text,'interest_rate','3','monthly_annuity','300',
    'schedule_day_of_month','1','first_payment_date',CURRENT_DATE::text,'debit_account_id',v_eur));
  v_lacc := (v_res->>'loan_account_id')::int;
  v_res := finance.fn_settle_loan(jsonb_build_object('loan_name','__test_sl_cur__','debit_account_id',v_usd,
    'settlement_date',CURRENT_DATE::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'reason' NOT LIKE '%currency%' THEN
    RAISE EXCEPTION 'FAIL settle_loan [USD-Belastungskonto]: erwartet ok=false mit currency-Grund, got %', v_res; END IF;
  IF EXISTS (SELECT 1 FROM finance.transactions WHERE account_id IN (v_usd, v_lacc) AND category = 'settlement') THEN
    RAISE EXCEPTION 'FAIL settle_loan [USD-Belastungskonto]: trotzdem gebucht'; END IF;
  RAISE NOTICE 'PASS settle_loan [Belastungskonto in fremder Waehrung -> ok:false, nichts gebucht]';
END $$;

-- Umschuldung: Ein neuer Kredit loest den alten ab, vom Girokonto geht nichts ab. Jede Schuld zaehlt genau einmal.
DO $$
DECLARE
  v_res JSONB; v_giro INT; v_a INT; v_aacc INT; v_b INT; v_bacc INT; v_c INT; v_cacc INT; v_d INT; v_rate INT; v_refi INT; v_refi2 INT; v_rp INT;
  v_worth NUMERIC; v_x JSONB; v_t DATE := core.fn_today();
BEGIN
  SELECT (finance.fn_create_account('{"name":"__t_ref_giro__","account_type":"cash"}'::jsonb)->>'account_id')::int INTO v_giro;
  v_res := finance.fn_create_loan(jsonb_build_object('name','__t_ref_alt__','lender','Buchenbank','original_amount',80700,
    'disbursement_date',(v_t - 40)::text,'interest_rate',0,'monthly_annuity',700,'first_payment_date',(v_t - 10)::text,'debit_account_id',v_giro));
  v_a := (v_res->>'loan_id')::int; v_aacc := (v_res->>'loan_account_id')::int; v_rp := (v_res->>'recurring_payment_id')::int;
  IF v_a IS NULL THEN RAISE EXCEPTION 'SETUP FAIL alt: %', v_res; END IF;
  v_res := finance.fn_book_loan_payment(jsonb_build_object('loan_id',v_a,'loan_account_id',v_aacc,'debit_account_id',v_giro,'due_date',(v_t - 10)::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL rate: %', v_res; END IF;
  SELECT id INTO v_rate FROM finance.transactions WHERE loan_id = v_a AND account_id = v_giro;
  SELECT sum(balance) INTO v_worth FROM finance.account_balances;      -- Stand vor der Umschuldung: alt -80.000

  -- U1: "umgeschuldet" ohne neuen Kredit -> kein Statuswechsel, sondern der Weg
  v_res := finance.fn_set_loan(jsonb_build_object('loan_id', v_a, 'status', 'refinanced'));
  IF v_res->>'code' IS DISTINCT FROM 'use_replacement' OR v_res->>'reason' NOT LIKE '%new_loan_name%'
     OR (SELECT status::text FROM finance.loans WHERE id = v_a) <> 'active' THEN
    RAISE EXCEPTION 'FAIL U1 [refinanced mit Restschuld]: %', v_res; END IF;

  -- U2: Ablehnungen, nichts gebucht
  v_res := finance.fn_settle_loan('{"loan_name":"__t_ref_alt__","new_loan_name":"__t_ref_neu__"}');
  IF v_res->>'code' IS DISTINCT FROM 'new_loan_missing' THEN RAISE EXCEPTION 'FAIL U2 [neuer Kredit fehlt]: %', v_res; END IF;
  v_res := finance.fn_settle_loan(jsonb_build_object('loan_name','__t_ref_alt__','new_loan_name','__t_ref_neu__','debit_account_id',v_giro));
  IF v_res->>'code' IS DISTINCT FROM 'new_loan_missing' THEN RAISE EXCEPTION 'FAIL U2 [mit Konto trotzdem keine normale Abloesung]: %', v_res; END IF;
  v_res := finance.fn_settle_loan('{"loan_name":"__t_ref_alt__","new_loan_name":"__t_ref_alt__"}');
  IF v_res->>'code' IS DISTINCT FROM 'new_loan_missing' THEN RAISE EXCEPTION 'FAIL U2 [derselbe Kredit]: %', v_res; END IF;
  v_res := finance.fn_create_loan(jsonb_build_object('name','__t_ref_konto__','lender','Lindenbank','original_amount',80000,'disbursement_date',v_t::text,
    'interest_rate',0,'monthly_annuity',500,'first_payment_date',(v_t + 20)::text,'debit_account_id',v_giro,'disbursement_account_id',v_giro));
  v_c := (v_res->>'loan_id')::int;
  v_res := finance.fn_settle_loan('{"loan_name":"__t_ref_alt__","new_loan_name":"__t_ref_konto__"}');
  IF v_res->>'code' IS DISTINCT FROM 'payout_on_account' OR v_res->>'reason' NOT LIKE '%__t_ref_giro__%' THEN
    RAISE EXCEPTION 'FAIL U2 [Geld kam aufs Konto]: %', v_res; END IF;
  v_res := finance.fn_delete_loan('{"loan_name":"__t_ref_konto__"}');
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL delete: %', v_res; END IF;

  v_res := finance.fn_create_loan(jsonb_build_object('name','__t_ref_neu__','lender','Lindenbank','original_amount',80000,'disbursement_date',v_t::text,
    'interest_rate',0,'monthly_annuity',500,'first_payment_date',(v_t + 20)::text,'debit_account_id',v_giro));
  v_b := (v_res->>'loan_id')::int; v_bacc := (v_res->>'loan_account_id')::int;
  v_res := finance.fn_settle_loan('{"loan_name":"__t_ref_alt__","new_loan_name":"__t_ref_neu__","settlement_amount":"80500"}');
  IF v_res->>'code' IS DISTINCT FROM 'fee_separately' THEN RAISE EXCEPTION 'FAIL U2 [Gebuehr einzeln]: %', v_res; END IF;
  v_res := finance.fn_settle_loan('{"loan_name":"__t_ref_alt__","new_loan_name":"__t_ref_neu__","settlement_amount":"60000"}');
  IF v_res->>'code' IS DISTINCT FROM 'rest_separately' THEN RAISE EXCEPTION 'FAIL U2 [Teilbetrag]: %', v_res; END IF;
  IF finance.fn_get_balance(v_aacc) IS DISTINCT FROM -80000 OR finance.fn_get_balance(v_giro) IS DISTINCT FROM -700 THEN
    RAISE EXCEPTION 'FAIL U2 [trotzdem gebucht]: alt %, giro %', finance.fn_get_balance(v_aacc), finance.fn_get_balance(v_giro); END IF;
  RAISE NOTICE 'PASS refinance [U1 use_replacement, U2 Ablehnungen]';

  -- U3: 80.000 -> 80.000: Schuld einmal, Giro und Vermoegen wie vorher, Rate des alten beendet
  v_res := finance.fn_settle_loan('{"loan_name":"__t_ref_alt__","new_loan_name":"__t_ref_neu__"}');
  v_refi := (v_res->>'principal_tx_id')::int;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR v_res->>'settlement_tx_id' IS NOT NULL
     OR finance.fn_get_balance(v_aacc) IS DISTINCT FROM 0 OR finance.fn_get_balance(v_bacc) IS DISTINCT FROM -80000
     OR finance.fn_get_balance(v_giro) IS DISTINCT FROM -700 OR (SELECT sum(balance) FROM finance.account_balances) IS DISTINCT FROM v_worth
     OR (SELECT status || ' ' || replaced_by_loan_id FROM finance.loans WHERE id = v_a) IS DISTINCT FROM 'refinanced ' || v_b
     OR (SELECT status || ' ' || valid_to FROM finance.recurring_payments WHERE id = v_rp) IS DISTINCT FROM 'paused ' || v_t THEN
    RAISE EXCEPTION 'FAIL U3 [80000 -> 80000]: % | %', v_res, (SELECT to_jsonb(l) FROM finance.loans l WHERE id = v_a); END IF;
  v_x := v_res->'card_lines';
  IF jsonb_path_exists(v_x, '$[*] ? (@.value == "finance.note.refinance_smaller")')
     OR NOT jsonb_path_exists(v_x, '$[*] ? (@.label == "finance.label.new_loan" && @.value == "__t_ref_neu__")')
     OR NOT jsonb_path_exists(v_x, '$[*] ? (@.label == "finance.label.refinance_difference" && @.value == 0)') THEN
    RAISE EXCEPTION 'FAIL U3 [Karte]: %', v_x; END IF;

  -- U4: danach sind andere Buchungen, der Status und der neue Kredit gesperrt, jeweils mit dem Weg
  v_res := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_rate));
  IF v_res->>'code' IS DISTINCT FROM 'loan_replaced' OR v_res->>'reason' NOT LIKE '%' || v_refi || '%' THEN
    RAISE EXCEPTION 'FAIL U4 [Storno einer frueheren Rate]: %', v_res; END IF;
  FOR v_x IN SELECT to_jsonb(s) FROM unnest(ARRAY['active', 'paused', 'paid_off']) s LOOP
    v_res := finance.fn_set_loan(jsonb_build_object('loan_id', v_a, 'status', v_x));
    IF v_res->>'code' IS DISTINCT FROM 'loan_replaced' THEN RAISE EXCEPTION 'FAIL U4 [Status %]: %', v_x, v_res; END IF;
  END LOOP;
  v_res := finance.fn_delete_loan('{"loan_name":"__t_ref_neu__"}');
  IF v_res->>'code' IS DISTINCT FROM 'replaces_loan' OR NOT EXISTS (SELECT 1 FROM finance.loans WHERE id = v_b) THEN
    RAISE EXCEPTION 'FAIL U4 [neuen Kredit loeschen]: %', v_res; END IF;
  RAISE NOTICE 'PASS refinance [U3 Schuld einmal, Giro unveraendert; U4 Sperren mit Weg]';

  -- U5: Storno der Umschuldung stellt beides her; danach gehen Raten-Storno und Loeschen wieder
  v_res := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_refi));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR finance.fn_get_balance(v_aacc) IS DISTINCT FROM -80000
     OR finance.fn_get_balance(v_giro) IS DISTINCT FROM -700
     OR (SELECT status::text FROM finance.loans WHERE id = v_a AND replaced_by_loan_id IS NULL AND settled_from IS NULL) IS DISTINCT FROM 'active'
     OR (SELECT status::text FROM finance.recurring_payments WHERE id = v_rp AND valid_to IS NULL) IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'FAIL U5 [Storno]: % | %', v_res, (SELECT to_jsonb(l) FROM finance.loans l WHERE id = v_a); END IF;
  v_res := finance.fn_delete_loan('{"loan_name":"__t_ref_neu__"}');
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (SELECT sum(balance) FROM finance.account_balances) IS DISTINCT FROM v_worth THEN
    RAISE EXCEPTION 'FAIL U5 [neuen Kredit loeschen]: %', v_res; END IF;
  v_res := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_rate));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR finance.fn_get_balance(v_aacc) IS DISTINCT FROM -80700 THEN
    RAISE EXCEPTION 'FAIL U5 [Rate stornieren]: %', v_res; END IF;
  RAISE NOTICE 'PASS refinance [U5 Storno stellt beide Kredite her]';

  -- U6: kleinerer neuer Kredit -> Hinweis; ein zweiter alter Kredit in denselben neuen -> weder Differenz noch Hinweis
  v_res := finance.fn_create_loan(jsonb_build_object('name','__t_ref_klein__','lender','Lindenbank','original_amount',75000,'disbursement_date',v_t::text,
    'interest_rate',0,'monthly_annuity',500,'first_payment_date',(v_t + 20)::text,'debit_account_id',v_giro));
  v_c := (v_res->>'loan_id')::int; v_cacc := (v_res->>'loan_account_id')::int;
  v_res := finance.fn_settle_loan('{"loan_name":"__t_ref_alt__","new_loan_name":"__t_ref_klein__"}');
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR NOT jsonb_path_exists(v_res, '$.card_lines[*] ? (@.value == "finance.note.refinance_smaller")')
     OR NOT jsonb_path_exists(v_res, '$.card_lines[*] ? (@.label == "finance.label.refinance_difference" && @.value == -5700)') THEN
    RAISE EXCEPTION 'FAIL U6 [75000 statt 80700]: %', v_res; END IF;
  v_res := finance.fn_create_loan(jsonb_build_object('name','__t_ref_alt2__','lender','Buchenbank','original_amount',4000,'disbursement_date',v_t::text,
    'interest_rate',0,'monthly_annuity',100,'first_payment_date',(v_t + 20)::text,'debit_account_id',v_giro));
  v_d := (v_res->>'loan_id')::int;
  -- Altbestand: schon "umgeschuldet" mit stehender Schuld -> derselbe Weg; nach einem Storno ruht er, statt ungefragt Raten zu fordern
  UPDATE finance.loans SET status = 'refinanced' WHERE id = v_d;
  v_res := finance.fn_set_loan(jsonb_build_object('loan_id', v_d, 'status', 'refinanced'));
  IF v_res->>'code' IS DISTINCT FROM 'use_replacement' THEN RAISE EXCEPTION 'FAIL U6 [Altbestand]: %', v_res; END IF;
  v_res := finance.fn_settle_loan('{"loan_name":"__t_ref_alt2__","new_loan_name":"__t_ref_klein__"}');
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true
     OR jsonb_path_exists(v_res, '$.card_lines[*] ? (@.value == "finance.note.refinance_smaller" || @.label == "finance.label.refinance_difference")')
     OR finance.fn_get_balance(v_cacc) IS DISTINCT FROM -75000 THEN
    RAISE EXCEPTION 'FAIL U6 [zwei alte in einen neuen]: %', v_res; END IF;
  v_res := finance.fn_void_transaction(jsonb_build_object('transaction_id', (v_res->>'principal_tx_id')::int));
  IF (SELECT status::text FROM finance.loans WHERE id = v_d) IS DISTINCT FROM 'paused'
     OR (SELECT status::text FROM finance.loans WHERE id = v_a) IS DISTINCT FROM 'refinanced' THEN
    RAISE EXCEPTION 'FAIL U6 [Storno Altbestand]: %', v_res; END IF;
  RAISE NOTICE 'PASS refinance [U6 kleinerer Kredit, zwei in einen, Altbestand]';

  -- U7: Der neue Kredit ist selbst schon abgeloest -> kein Ziel mehr
  v_res := finance.fn_settle_loan(jsonb_build_object('loan_name','__t_ref_klein__','debit_account_id',v_giro));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP FAIL U7: %', v_res; END IF;
  v_res := finance.fn_settle_loan('{"loan_name":"__t_ref_alt2__","new_loan_name":"__t_ref_klein__"}');
  IF v_res->>'code' IS DISTINCT FROM 'new_loan_closed' OR v_res->>'reason' NOT LIKE '%paid off%transaction id %' THEN
    RAISE EXCEPTION 'FAIL U7 [neuer Kredit ohne Schuld]: %', v_res; END IF;
  RAISE NOTICE 'PASS refinance [U7 neuer Kredit ohne Schuld]';

  -- U8: Kette A -> B -> C zurueck: Jeder Schritt nennt die Buchung, die zuerst weg muss, und der genannte Weg geht bis zum Ende
  FOR v_x IN SELECT to_jsonb(n) FROM unnest(ARRAY['a', 'b', 'c']) n LOOP
    v_res := finance.fn_create_loan(jsonb_build_object('name','__t_ref_kette_' || (v_x#>>'{}') || '__','lender','Buchenbank','original_amount',9000,
      'disbursement_date',v_t::text,'interest_rate',0,'monthly_annuity',300,'first_payment_date',(v_t + 20)::text,'debit_account_id',v_giro));
    IF v_x = '"a"' THEN
      v_a := (v_res->>'loan_id')::int; v_aacc := (v_res->>'loan_account_id')::int;
      v_res := finance.fn_book_loan_payment(jsonb_build_object('loan_id',v_a,'loan_account_id',v_aacc,'debit_account_id',v_giro,'payment_amount',50,'payment_date',v_t::text));
      v_rate := (v_res->>'loan_payment_tx_id')::int;
    END IF;
  END LOOP;
  v_worth := (SELECT sum(balance) FROM finance.account_balances);
  v_refi := (finance.fn_settle_loan('{"loan_name":"__t_ref_kette_a__","new_loan_name":"__t_ref_kette_b__"}')->>'principal_tx_id')::int;
  v_refi2 := (finance.fn_settle_loan('{"loan_name":"__t_ref_kette_b__","new_loan_name":"__t_ref_kette_c__"}')->>'principal_tx_id')::int;
  v_res := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_rate));
  IF v_res->>'code' IS DISTINCT FROM 'loan_replaced' OR v_res->>'reason' NOT LIKE '%transaction id ' || v_refi2 || ')%transaction id ' || v_refi || ')%then record the voided bookings again, first the refinancing of "__t_ref_kette_a__" (tool_settle_loan with new_loan_name "__t_ref_kette_b__"%' THEN
    RAISE EXCEPTION 'FAIL U8 [Storno an A nennt beide Buchungen, B zuerst]: %', v_res; END IF;
  -- nur die Umschuldung von A zurueckgenommen, dann neu: B hat keine Schuld, der Grund nennt dessen Buchung statt „neu anlegen“
  v_res := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_refi));
  v_res := finance.fn_settle_loan('{"loan_name":"__t_ref_kette_a__","new_loan_name":"__t_ref_kette_b__"}');
  IF v_res->>'code' IS DISTINCT FROM 'new_loan_closed' OR v_res->>'reason' NOT LIKE '%__t_ref_kette_c__%transaction id ' || v_refi2 || ')%' THEN
    RAISE EXCEPTION 'FAIL U8 [B selbst umgeschuldet]: %', v_res; END IF;
  v_res := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_refi2));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL U8 [B zurueck]: %', v_res; END IF;
  v_res := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_rate));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL U8 [Buchung an A]: %', v_res; END IF;
  -- und wieder vor: A -> B -> C, jede Schuld einmal
  v_res := finance.fn_settle_loan('{"loan_name":"__t_ref_kette_a__","new_loan_name":"__t_ref_kette_b__"}');
  IF (v_res->>'ok')::boolean THEN v_res := finance.fn_settle_loan('{"loan_name":"__t_ref_kette_b__","new_loan_name":"__t_ref_kette_c__"}'); END IF;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (SELECT sum(balance) FROM finance.account_balances) IS DISTINCT FROM v_worth + 18000 THEN
    RAISE EXCEPTION 'FAIL U8 [wieder vor]: % / % / %', v_res, v_worth, (SELECT sum(balance) FROM finance.account_balances); END IF;
  RAISE NOTICE 'PASS refinance [U8 Kette A -> B -> C zurueck und wieder vor]';
END $$;

ROLLBACK;
