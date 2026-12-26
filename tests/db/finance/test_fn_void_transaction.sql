-- tests/db/finance/test_fn_void_transaction.sql
-- Testet fn_void_transaction: einfache Tx, Depot-Buy (Holding bleibt, shares 0), Oversell-Guard,
-- Kredit-Paar (beide Beine), not-found
BEGIN;
-- Fixture: ein Sparziel braucht ein Sparkonto (Topf) fuer fn_create_savings_goal.
INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__sg_fixture_pot__','cash','EUR','active');

DO $$
DECLARE
  v_res JSONB; v_cash INT; v_settle INT; v_depot INT; v_hid INT;
  v_txid INT; v_bal NUMERIC; v_shares NUMERIC; v_exists BOOLEAN;
  v_giro INT; v_loan INT; v_loanacc INT; v_loantx INT; v_remaining INT;
BEGIN
  -- ===== TEST 1: einfache Cash-Buchung voiden -> Saldo zurueck auf 0 =====
  SELECT finance.fn_create_account('{"name":"__test_void_cash__","account_type":"cash"}'::jsonb) INTO v_res;
  v_cash := (v_res->>'account_id')::int;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, description)
  VALUES (v_cash, 1000, CURRENT_DATE, 'other', 'Testeinlage') RETURNING id INTO v_txid;
  SELECT finance.fn_get_balance(v_cash) INTO v_bal;
  IF v_bal IS DISTINCT FROM 1000 THEN RAISE EXCEPTION 'FAIL void [setup]: balance % (erwartet 1000)', v_bal; END IF;

  SELECT finance.fn_void_transaction(jsonb_build_object('transaction_id', v_txid)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'deleted_count')::int IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'FAIL void [cash]: %', v_res; END IF;
  SELECT finance.fn_get_balance(v_cash) INTO v_bal;
  IF v_bal IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'FAIL void [cash balance]: % (erwartet 0)', v_bal; END IF;
  -- Void-Audit: geloeschtes Payload muss festgehalten sein.
  IF NOT EXISTS (
    SELECT 1 FROM finance.transaction_audit
    WHERE transaction_id = v_txid AND (payload->>'amount')::numeric = 1000
  ) THEN RAISE EXCEPTION 'FAIL void [audit]: kein Audit-Eintrag fuer gevoidete Tx %', v_txid; END IF;
  RAISE NOTICE 'PASS void [Cash-Buchung geloescht, Saldo 0, Audit-Eintrag vorhanden]';

  -- ===== TEST 2: Depot-Kauf voiden -> Holding bleibt (shares 0), ISIN nicht geloescht =====
  SELECT finance.fn_create_account('{"name":"__test_void_settle__","account_type":"cash"}'::jsonb) INTO v_res;
  v_settle := (v_res->>'account_id')::int;
  SELECT finance.fn_create_account(jsonb_build_object('name','__test_void_depot__','account_type','stocks_depot','settlement_id',v_settle)) INTO v_res;
  v_depot := (v_res->>'account_id')::int;
  INSERT INTO finance.depot_holdings (account_id, isin, symbol, name)
  VALUES (v_depot, 'IE00BK5BQT80', 'VWCE', 'Vanguard') RETURNING id INTO v_hid;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, holding_id, shares, order_fee, description)
  VALUES (v_settle, -1101, CURRENT_DATE, 'buy', v_hid, 10, 1, 'Kauf VWCE') RETURNING id INTO v_txid;
  SELECT shares INTO v_shares FROM finance.depot_holdings WHERE id = v_hid;
  IF v_shares IS DISTINCT FROM 10 THEN RAISE EXCEPTION 'FAIL void [setup buy]: shares % (erwartet 10)', v_shares; END IF;

  SELECT finance.fn_void_transaction(jsonb_build_object('transaction_id', v_txid)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL void [buy]: %', v_res; END IF;
  SELECT EXISTS(SELECT 1 FROM finance.depot_holdings WHERE id = v_hid), shares
    INTO v_exists, v_shares FROM finance.depot_holdings WHERE id = v_hid;
  IF v_exists IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL void [holding geloescht!]: Holding-Zeile darf NICHT verschwinden'; END IF;
  IF v_shares IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'FAIL void [shares]: % (erwartet 0)', v_shares; END IF;
  RAISE NOTICE 'PASS void [Depot-Kauf geloescht, Holding bleibt mit shares=0 (ISIN erhalten)]';

  -- ===== TEST 3: Oversell-Guard -- Kauf voiden, auf den ein spaeterer Verkauf aufbaut =====
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, holding_id, shares, order_fee, description)
  VALUES (v_settle, -1101, CURRENT_DATE, 'buy', v_hid, 10, 1, 'Kauf VWCE 2') RETURNING id INTO v_txid;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, holding_id, shares, order_fee, description)
  VALUES (v_settle, 573, CURRENT_DATE, 'sell', v_hid, -5, 2, 'Verkauf VWCE');
  -- shares jetzt 5; den Kauf (10) voiden -> 5 - 10 = -5 -> {ok:false}
  SELECT finance.fn_void_transaction(jsonb_build_object('transaction_id', v_txid)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL void [oversell-guard]: erwartet ok=false, got %', v_res; END IF;
  RAISE NOTICE 'PASS void [Oversell-Guard: Kauf mit abhaengigem Verkauf -> ok:false]';

  -- ===== TEST 4: Kredit-Event paarweise -> beide Beine geloescht =====
  SELECT finance.fn_create_account('{"name":"__test_void_giro__","account_type":"cash"}'::jsonb) INTO v_res;
  v_giro := (v_res->>'account_id')::int;
  SELECT finance.fn_create_loan(jsonb_build_object(
    'name','__test_void_loan__','lender','Buchenbank','original_amount',100000,
    'disbursement_date',CURRENT_DATE::text,'interest_rate',3.0,'monthly_annuity',1200,
    'schedule_day_of_month',1,'first_payment_date',(CURRENT_DATE + 30)::text,   -- Rate => erstes Ratendatum Pflicht
    'debit_account_id',v_giro,'disbursement_account_id',v_giro
  )) INTO v_res;
  v_loan := (v_res->>'loan_id')::int;
  v_loanacc := (v_res->>'loan_account_id')::int;
  -- Eroeffnung: beide Beine tragen die Restschuld -> nie einzeln loeschbar, der Weg ist tool_delete_loan
  SELECT count(*)::int INTO v_remaining FROM finance.transactions WHERE loan_id = v_loan;
  IF v_remaining < 2 THEN RAISE EXCEPTION 'FAIL void [setup loan]: erwartet >=2 Beine, got %', v_remaining; END IF;
  FOR v_loantx IN SELECT id FROM finance.transactions WHERE loan_id = v_loan ORDER BY id LOOP
    v_res := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_loantx));
    IF v_res->>'code' IS DISTINCT FROM 'loan_opening' OR position('tool_delete_loan' IN v_res->>'reason') = 0
       OR finance.fn_get_balance(v_loanacc) IS DISTINCT FROM -100000 THEN
      RAISE EXCEPTION 'FAIL void [Kredit-Eroeffnung]: %', v_res; END IF;
  END LOOP;
  -- Rate: beide Beine zusammen geloescht, die Eroeffnung bleibt
  v_res := finance.fn_book_loan_payment(jsonb_build_object('loan_id', v_loan, 'loan_account_id', v_loanacc, 'debit_account_id', v_giro,
             'payment_amount', 1200, 'payment_date', CURRENT_DATE::text));
  v_loantx := (v_res->>'loan_payment_tx_id')::int;
  IF finance.fn_void_transaction(jsonb_build_object('transaction_id',
       (SELECT id FROM finance.transactions WHERE loan_id = v_loan AND category = 'disbursement' ORDER BY id LIMIT 1)))->>'reason' NOT LIKE '%void%first%' THEN
    RAISE EXCEPTION 'FAIL void [Kredit-Eroeffnung mit Rate]: Weg nennt die Raten nicht'; END IF;
  -- Altbestand ohne group_id, Rate am Tag der Eroeffnung: nur die Rate geht
  UPDATE finance.transactions SET group_id = NULL WHERE loan_id = v_loan;
  SELECT finance.fn_void_transaction(jsonb_build_object('transaction_id', v_loantx)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'deleted_count')::int IS DISTINCT FROM 2
     OR finance.fn_get_balance(v_loanacc) IS DISTINCT FROM -100000 THEN RAISE EXCEPTION 'FAIL void [loan]: %', v_res; END IF;
  SELECT count(*)::int INTO v_remaining FROM finance.transactions WHERE loan_id = v_loan;
  IF v_remaining IS DISTINCT FROM 2 THEN
    RAISE EXCEPTION 'FAIL void [loan-paar]: nach Void noch % Kredit-Beine (erwartet 2 -> nur die Eroeffnung)', v_remaining; END IF;
  RAISE NOTICE 'PASS void [Kredit: Eroeffnung bleibt, Rate mit beiden Beinen geloescht, auch im Altbestand]';

  -- ===== TEST 4b: Transfer -> beide Beine via group_id zusammen geloescht =====
  DECLARE
    v_ta INT; v_tb INT; v_debit_tx INT; v_grp_remaining INT; v_bala NUMERIC; v_balb NUMERIC;
  BEGIN
    SELECT finance.fn_create_account('{"name":"__test_void_ta__","account_type":"cash"}'::jsonb) INTO v_res;
    v_ta := (v_res->>'account_id')::int;
    SELECT finance.fn_create_account('{"name":"__test_void_tb__","account_type":"cash"}'::jsonb) INTO v_res;
    v_tb := (v_res->>'account_id')::int;
    SELECT finance.fn_book_transfer(jsonb_build_object(
      'from_account_id', v_ta, 'to_account_id', v_tb, 'amount', 50, 'transaction_date', CURRENT_DATE::text,
      'from_account_name', '__test_void_ta__', 'to_account_name', '__test_void_tb__')) INTO v_res;
    v_debit_tx := (v_res->>'debit_tx_id')::int;
    -- Beide Beine teilen eine group_id -> Void EINES Beins entfernt BEIDE.
    SELECT finance.fn_void_transaction(jsonb_build_object('transaction_id', v_debit_tx)) INTO v_res;
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'deleted_count')::int IS DISTINCT FROM 2 THEN
      RAISE EXCEPTION 'FAIL void [transfer-group]: erwartet ok=true deleted_count=2, got %', v_res; END IF;
    SELECT count(*)::int INTO v_grp_remaining FROM finance.transactions WHERE account_id IN (v_ta, v_tb);
    SELECT finance.fn_get_balance(v_ta), finance.fn_get_balance(v_tb) INTO v_bala, v_balb;
    IF v_grp_remaining IS DISTINCT FROM 0 OR v_bala IS DISTINCT FROM 0 OR v_balb IS DISTINCT FROM 0 THEN
      RAISE EXCEPTION 'FAIL void [transfer-group]: remaining=% balA=% balB=% (erwartet 0/0/0)', v_grp_remaining, v_bala, v_balb; END IF;
    RAISE NOTICE 'PASS void [Transfer: beide Beine via group_id geloescht, Salden 0]';
  END;

  -- ===== TEST 5: not-found -> RAISE =====
  BEGIN
    SELECT finance.fn_void_transaction(jsonb_build_object('transaction_id', 99999999)) INTO v_res;
    RAISE EXCEPTION 'FAIL void [not_found]: haette RAISE werfen muessen';
  EXCEPTION WHEN others THEN
    IF SQLERRM LIKE '%not found%' THEN RAISE NOTICE 'PASS void [not_found]';
    ELSE RAISE EXCEPTION 'FAIL void [not_found]: falscher Fehler: %', SQLERRM; END IF;
  END;
END $$;

-- TEST 6-9: Void raeumt abgeleiteten Zustand mit auf.
DO $$
DECLARE
  v_res     JSONB;
  v_settle  INT;
  v_depot   INT;
  v_goal    INT;
  v_plan_rp INT;
  v_buy     INT;
  v_cur     NUMERIC;
  v_cnt     INT;
  v_delta   NUMERIC;
  v_giro    INT;
  v_loan    INT;
  v_loan_rp INT;
  v_tx      INT;
  v_status  TEXT;
  v_rp_st   TEXT;
  v_rp_to   DATE;
  v_re      INT;
BEGIN
  -- Setup Sparziel + goal-verknuepfter Sparplan (Muster test_fn_book_stock_buy TEST 10)
  SELECT finance.fn_create_account('{"name":"__test_vd_settle__","account_type":"cash","currency":"EUR"}'::jsonb) INTO v_res;
  v_settle := (v_res->>'account_id')::int;
  SELECT finance.fn_create_account(jsonb_build_object('name','__test_vd_depot__','account_type','stocks_depot',
    'currency','EUR','settlement_id',v_settle)) INTO v_res;
  v_depot := (v_res->>'account_id')::int;
  SELECT finance.fn_create_savings_goal(jsonb_build_object('name','__test_vd_goal__','target_amount',5000,
    'target_date',(CURRENT_DATE + 365)::text,'reserve_account_id',(SELECT max(id) FROM finance.accounts WHERE name='__sg_fixture_pot__'),'account_id',v_settle,'schedule_day_of_month',1,
    'first_payment_date',(CURRENT_DATE + 5)::text)) INTO v_res;
  v_goal := (v_res->>'goal_id')::int;
  SELECT finance.fn_create_savings_plan(jsonb_build_object('name','__test_vd_plan__','depot_name','__test_vd_depot__',
    'isin','IE00B4L5Y983','symbol','IUSQ','security_name','iShares MSCI World','amount',50,'schedule_interval',1,
    'schedule_unit','month','first_payment_date',CURRENT_DATE::text)) INTO v_res;
  v_plan_rp := (v_res->>'recurring_payment_id')::int;
  PERFORM finance.fn_set_savings_goal(jsonb_build_object('goal_id',v_goal,'link_savings_plan_name','__test_vd_plan__'));
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, savings_goal_id)
  VALUES (v_settle, 200, CURRENT_DATE, 'other', v_goal);

  -- ===== TEST 6: Void eines goal-verknuepften Sparplan-Kaufs -> Sparziel bleibt 200 (vorher 250) =====
  SELECT finance.fn_book_stock_buy(jsonb_build_object('price_currency_confirmed',true,'depot_id',v_depot,'settlement_id',v_settle,
    'isin','IE00B4L5Y983','symbol','IUSQ','name','iShares MSCI World','shares',0.5,'price_per_share',100,
    'order_fee',0,'transaction_date',CURRENT_DATE::text,'recurring_payment_id',v_plan_rp)) INTO v_res;
  v_buy := (v_res->>'buy_tx_id')::int;
  SELECT finance.fn_void_transaction(jsonb_build_object('transaction_id', v_buy)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL void [goal-buy]: %', v_res; END IF;
  SELECT current_amount INTO v_cur FROM finance.savings_goal_progress WHERE id = v_goal;
  IF v_cur IS DISTINCT FROM 200 THEN
    RAISE EXCEPTION 'FAIL void [goal-buy]: Sparziel erwartet 200, got % (Journal-Zeile ueberlebt?)', v_cur; END IF;
  -- append-only: die beiden Kauf-Zeilen (Depot +50, Verrechnungskonto -50) bleiben, je eine Gegenzeile
  -- kind=void kommt dazu (Depot -50, Verrechnungskonto +50)
  SELECT count(*), sum(delta_native) FILTER (WHERE kind = 'void' AND account_id = v_depot) INTO v_cnt, v_delta
  FROM finance.savings_goal_reserve_entries WHERE savings_goal_id = v_goal;
  IF v_cnt IS DISTINCT FROM 4 OR v_delta IS DISTINCT FROM -50 THEN
    RAISE EXCEPTION 'FAIL void [goal-buy journal]: erwartet 4 Zeilen inkl. Depot-void -50, got count=% void=%', v_cnt, v_delta; END IF;
  RAISE NOTICE 'PASS void [goal-buy: Sparziel 200, Journal-Gegenzeilen fuer Depot und Verrechnungskonto]';

  -- ===== TEST 6b: Reserve schon freigegeben -> Void wuerde Ziel-Reserve negativ machen -> ok:false =====
  SELECT finance.fn_book_stock_buy(jsonb_build_object('price_currency_confirmed',true,'depot_id',v_depot,'settlement_id',v_settle,
    'isin','IE00B4L5Y983','symbol','IUSQ','name','iShares MSCI World','shares',0.5,'price_per_share',100,
    'order_fee',0,'transaction_date',CURRENT_DATE::text,'due_date',(CURRENT_DATE + 1)::text,'recurring_payment_id',v_plan_rp)) INTO v_res;
  v_buy := (v_res->>'buy_tx_id')::int;
  -- Freigabe simulieren: Depot-Reserve des Ziels auf 0 (manual -50)
  INSERT INTO finance.savings_goal_reserve_entries (savings_goal_id, account_id, delta_native, currency, kind)
  VALUES (v_goal, v_depot, -50, 'EUR', 'manual');
  SELECT finance.fn_void_transaction(jsonb_build_object('transaction_id', v_buy)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL void [goal-buy freigegeben]: erwartet ok=false, got %', v_res; END IF;
  IF NOT EXISTS (SELECT 1 FROM finance.transactions WHERE id = v_buy) THEN
    RAISE EXCEPTION 'FAIL void [goal-buy freigegeben]: Kauf trotz ok:false geloescht'; END IF;
  RAISE NOTICE 'PASS void [goal-buy mit freigegebener Reserve -> ok:false, nichts geloescht]';

  -- ===== TEST 7: Void einer Abloesung -> Kredit wieder active, Rate laeuft wieder =====
  SELECT finance.fn_create_account('{"name":"__test_vd_giro__","account_type":"cash"}'::jsonb) INTO v_res;
  v_giro := (v_res->>'account_id')::int;
  SELECT finance.fn_create_loan(jsonb_build_object('name','__test_vd_kredit__','lender','B','original_amount',10000,'current_balance',10000,'disbursement_date',(CURRENT_DATE - 40)::text,'interest_rate',2,
    'monthly_annuity',500,'first_payment_date',(CURRENT_DATE + 5)::text,'debit_account_id',v_giro)) INTO v_res;
  v_loan := (v_res->>'loan_id')::int;
  SELECT recurring_payment_id INTO v_loan_rp FROM finance.loans WHERE id = v_loan;
  PERFORM finance.fn_settle_loan(jsonb_build_object('loan_name','__test_vd_kredit__','debit_account_id',v_giro,
    'settlement_date',CURRENT_DATE::text));
  SELECT id INTO v_tx FROM finance.transactions WHERE loan_id = v_loan AND category = 'settlement' LIMIT 1;
  SELECT finance.fn_void_transaction(jsonb_build_object('transaction_id', v_tx)) INTO v_res;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL void [settle]: %', v_res; END IF;
  IF (v_res->'reverted_loans'->0->>'loan_id')::int IS DISTINCT FROM v_loan
     OR v_res->'reverted_loans'->0->>'status' IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'FAIL void [settle return]: reverted_loans erwartet [{loan_id:%,status:active}], got %', v_loan, v_res->'reverted_loans'; END IF;
  SELECT status::text INTO v_status FROM finance.loans WHERE id = v_loan;
  SELECT status::text, valid_to INTO v_rp_st, v_rp_to FROM finance.recurring_payments WHERE id = v_loan_rp;
  IF v_status IS DISTINCT FROM 'active' OR v_rp_st IS DISTINCT FROM 'active' OR v_rp_to IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL void [settle]: Kredit=% Rate=%/% (erwartet active/active/NULL)', v_status, v_rp_st, v_rp_to; END IF;
  RAISE NOTICE 'PASS void [Abloesung rueckgaengig -> Kredit active, Rate laeuft wieder]';

  -- ===== TEST 8: Void der Abloesung eines Kredits ohne Rate -> paused (CHECK active_needs_annuity), kein Fehler =====
  SELECT finance.fn_create_loan(jsonb_build_object('name','__test_vd_family__','lender','Oma','original_amount',5000,'current_balance',5000,'disbursement_date',(CURRENT_DATE - 40)::text,'interest_rate',0,
    'debit_account_id',v_giro)) INTO v_res;
  v_loan := (v_res->>'loan_id')::int;
  PERFORM finance.fn_settle_loan(jsonb_build_object('loan_name','__test_vd_family__','debit_account_id',v_giro,
    'settlement_date',CURRENT_DATE::text));
  SELECT id INTO v_tx FROM finance.transactions WHERE loan_id = v_loan AND category = 'settlement' LIMIT 1;
  SELECT finance.fn_void_transaction(jsonb_build_object('transaction_id', v_tx)) INTO v_res;
  SELECT status::text INTO v_status FROM finance.loans WHERE id = v_loan;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR v_status IS DISTINCT FROM 'paused' THEN
    RAISE EXCEPTION 'FAIL void [settle ohne Rate]: ok=% status=% (erwartet true/paused)', v_res->>'ok', v_status; END IF;
  RAISE NOTICE 'PASS void [Abloesung eines Kredits ohne Rate -> paused]';

  -- ===== TEST 8b: Void stellt den Zustand vor der Abloesung exakt wieder her: ein vorher pausierter
  --   Kredit bleibt pausiert, ein vertragliches Raten-Ende (valid_to) bleibt erhalten =====
  SELECT finance.fn_create_loan(jsonb_build_object('name','__test_vd_kredit3__','lender','B','original_amount',8000,'current_balance',8000,'disbursement_date',(CURRENT_DATE - 40)::text,'interest_rate',2,
    'monthly_annuity',400,'first_payment_date',(CURRENT_DATE + 5)::text,'debit_account_id',v_giro)) INTO v_res;
  v_loan := (v_res->>'loan_id')::int;
  SELECT recurring_payment_id INTO v_loan_rp FROM finance.loans WHERE id = v_loan;
  UPDATE finance.loans SET status = 'paused' WHERE id = v_loan;
  UPDATE finance.recurring_payments SET status = 'paused', valid_to = '2030-06-01' WHERE id = v_loan_rp;
  PERFORM finance.fn_settle_loan(jsonb_build_object('loan_name','__test_vd_kredit3__','debit_account_id',v_giro,
    'settlement_date',CURRENT_DATE::text));
  SELECT id INTO v_tx FROM finance.transactions WHERE loan_id = v_loan AND category = 'settlement' LIMIT 1;
  PERFORM finance.fn_void_transaction(jsonb_build_object('transaction_id', v_tx));
  SELECT status::text INTO v_status FROM finance.loans WHERE id = v_loan;
  SELECT status::text, valid_to INTO v_rp_st, v_rp_to FROM finance.recurring_payments WHERE id = v_loan_rp;
  IF v_status IS DISTINCT FROM 'paused' OR v_rp_st IS DISTINCT FROM 'paused' OR v_rp_to IS DISTINCT FROM DATE '2030-06-01' THEN
    RAISE EXCEPTION 'FAIL void [settle exakt]: Kredit=% Rate=%/% (erwartet paused/paused/2030-06-01)', v_status, v_rp_st, v_rp_to; END IF;
  RAISE NOTICE 'PASS void [Abloesung rueckgaengig stellt pausiert + Raten-Ende exakt wieder her]';

  -- ===== TEST 9: Void des Verkaufserloeses -> Immobilie wieder active =====
  SELECT (finance.fn_create_real_estate('{"name":"__test_vd_haus__","current_value":300000,"owner":"T"}'::jsonb)->>'real_estate_id')::int INTO v_re;
  SELECT finance.fn_sell_real_estate(jsonb_build_object('real_estate_name','__test_vd_haus__',
    'proceeds_account_id',v_giro,'sale_date',CURRENT_DATE::text,'sale_price','320000')) INTO v_res;
  v_tx := (v_res->>'proceeds_tx_id')::int;
  SELECT finance.fn_void_transaction(jsonb_build_object('transaction_id', v_tx)) INTO v_res;
  SELECT status::text INTO v_status FROM finance.real_estate WHERE id = v_re;
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR v_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'FAIL void [Verkauf]: ok=% status=% (erwartet true/active)', v_res->>'ok', v_status; END IF;
  IF (v_res->'reverted_real_estate'->>0)::int IS DISTINCT FROM v_re THEN
    RAISE EXCEPTION 'FAIL void [Verkauf return]: reverted_real_estate erwartet [%], got %', v_re, v_res->'reverted_real_estate'; END IF;
  RAISE NOTICE 'PASS void [Immobilienverkauf rueckgaengig -> active]';
END $$;

-- Void bei Sparziel-Zweckbindung:
--  (V1) zwei goal-verknuepfte Kaeufe aus Ziel-Geld, den zweiten stornieren -> ok (der Guard rechnet mit dem vollen
--       Anteil auf dem Verrechnungskonto, nicht nur mit den Journal-Zeilen), Ziel unveraendert
--  (V2) Verkauf mit Sparziel stornieren -> die derisk-Zeilen bekommen Gegenzeilen, Anteile wie vorher
DO $$
DECLARE v_settle int; v_depot int; v_goal int; v_rp int; v_b1 int; v_b2 int; v_r jsonb; v_cur numeric; v_hold int; v_sell int;
        v_dep_share numeric; v_set_share numeric;
BEGIN
  v_settle := (finance.fn_create_account('{"name":"__vd2_settle__","account_type":"cash","opening_balance":5000}'::jsonb)->>'account_id')::int;
  v_depot  := (finance.fn_create_account(jsonb_build_object('name','__vd2_depot__','account_type','stocks_depot','settlement_id',v_settle))->>'account_id')::int;
  INSERT INTO finance.savings_goals (name, target_amount, target_date, status) VALUES ('__vd2 Ziel__', 9000, current_date + 900, 'active') RETURNING id INTO v_goal;
  PERFORM finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_goal, 'account_id', v_settle, 'amount', 1000));
  v_r := finance.fn_create_savings_plan(jsonb_build_object('name','__vd2_plan__','depot_name','__vd2_depot__',
           'isin','IE00B4L5Y983','symbol','IUSQ','security_name','iShares MSCI World','amount',100,'schedule_interval',1,
           'schedule_unit','month','first_payment_date',CURRENT_DATE::text));
  v_rp := (v_r->>'recurring_payment_id')::int;
  PERFORM finance.fn_set_savings_goal(jsonb_build_object('goal_id', v_goal, 'link_savings_plan_name', '__vd2_plan__'));
  v_b1 := (finance.fn_book_stock_buy(jsonb_build_object('price_currency_confirmed',true,'depot_id',v_depot,'settlement_id',v_settle,'isin','IE00B4L5Y983','symbol','IUSQ',
           'name','iShares MSCI World','shares',1,'price_per_share',100,'order_fee',0,'transaction_date',(CURRENT_DATE - 1)::text,
           'recurring_payment_id',v_rp))->>'buy_tx_id')::int;
  v_b2 := (finance.fn_book_stock_buy(jsonb_build_object('price_currency_confirmed',true,'depot_id',v_depot,'settlement_id',v_settle,'isin','IE00B4L5Y983','symbol','IUSQ',
           'name','iShares MSCI World','shares',1,'price_per_share',100,'order_fee',0,'transaction_date',CURRENT_DATE::text,
           'recurring_payment_id',v_rp))->>'buy_tx_id')::int;
  -- (V1)
  v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_b2));
  SELECT current_amount INTO v_cur FROM finance.savings_goal_progress WHERE id = v_goal;
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR v_cur IS DISTINCT FROM 1000 THEN
    RAISE EXCEPTION 'FAIL void [V1 zweiten Kauf stornieren]: % / current %', v_r, v_cur; END IF;
  RAISE NOTICE 'PASS void [V1: zweiter goal-Kauf stornierbar, Ziel 1000]';

  -- (V2) 1 Stueck zu 150 verkaufen, Erloes dem Ziel zuordnen (Depot-Anteil 100 -> 100 umschichten), dann stornieren
  SELECT id INTO v_hold FROM finance.depot_holdings WHERE account_id = v_depot;
  v_r := finance.fn_book_stock_sell(jsonb_build_object('price_currency_confirmed',true,'settlement_id',v_settle,'holding_id',v_hold,'shares',1,'price_per_share',150,
           'order_fee',0,'symbol','IUSQ','savings_goal_name','__vd2 Ziel__'));
  v_sell := (v_r->>'sell_tx_id')::int;
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL void [V2 setup]: %', v_r; END IF;
  v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_sell));
  SELECT share_eur INTO v_dep_share FROM finance.savings_goal_account_share WHERE goal_id = v_goal AND account_id = v_depot;
  SELECT share_eur INTO v_set_share FROM finance.savings_goal_account_share WHERE goal_id = v_goal AND account_id = v_settle;
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR v_dep_share IS DISTINCT FROM 100 OR v_set_share IS DISTINCT FROM 900 THEN
    RAISE EXCEPTION 'FAIL void [V2 Verkauf stornieren]: % / depot % settle %', v_r, v_dep_share, v_set_share; END IF;
  RAISE NOTICE 'PASS void [V2: goal-Verkauf storniert, Anteile Depot 100 / Verrechnungskonto 900 wie vorher]';
END $$;

-- Eine Einzahlung ins Sparziel stornieren, deren Geld schon weiter ist: nichts wird geloescht, der Anteil nie negativ.
--  (V3) senkte eine Buchung den Anteil (Entnahme), nennt der Grund sie; in dieser Reihenfolge storniert, gehen beide
--  (V4) senkte eine reine Zuordnung ohne Buchung ihn, bleibt der Weg "erst die Reserve wiederherstellen"
DO $$
DECLARE v_giro int; v_pot int; v_goal int; v_in int; v_out int; v_r jsonb; v_n bigint; v_case text;
BEGIN
  FOREACH v_case IN ARRAY ARRAY['V3', 'V4'] LOOP
    v_giro := (finance.fn_create_account(jsonb_build_object('name', '__' || v_case || '_giro__', 'account_type', 'cash', 'opening_balance', 5000))->>'account_id')::int;
    v_pot  := (finance.fn_create_account(jsonb_build_object('name', '__' || v_case || '_pot__', 'account_type', 'cash'))->>'account_id')::int;
    INSERT INTO finance.savings_goals (name, target_amount, target_date, status)
      VALUES ('__' || v_case || ' Ziel__', 9000, core.fn_today() + 900, 'active') RETURNING id INTO v_goal;
    INSERT INTO finance.transactions (account_id, amount, transaction_date, category, savings_goal_id)
      VALUES (v_pot, 300, core.fn_today() - 5, 'other', v_goal) RETURNING id INTO v_in;
    IF v_case = 'V3' THEN
      INSERT INTO finance.transactions (account_id, amount, transaction_date, category, savings_goal_id)
        VALUES (v_pot, -120, core.fn_today() - 2, 'other', v_goal) RETURNING id INTO v_out;
    ELSE
      v_r := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_goal, 'account_id', v_pot, 'amount', 180));
      IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP void [V4]: %', v_r; END IF;
    END IF;
    IF (SELECT share_native FROM finance.savings_goal_account_share WHERE goal_id = v_goal AND account_id = v_pot) IS DISTINCT FROM 180 THEN
      RAISE EXCEPTION 'SETUP void [% Anteil]: %', v_case, (SELECT share_native FROM finance.savings_goal_account_share WHERE goal_id = v_goal AND account_id = v_pot); END IF;
    SELECT count(*) INTO v_n FROM finance.savings_goal_reserve_entries;
    v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_in));
    IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR NOT EXISTS (SELECT 1 FROM finance.transactions WHERE id = v_in)
       OR (SELECT count(*) FROM finance.savings_goal_reserve_entries) <> v_n OR (v_r->>'resulting_reserve')::numeric IS DISTINCT FROM -120 THEN
      RAISE EXCEPTION 'FAIL void [% Einzahlung, deren Geld weiter ist]: %', v_case, v_r; END IF;
    IF v_case = 'V3' THEN
      IF (v_r->>'later_transaction_id')::int IS DISTINCT FROM v_out OR v_r->>'reason' NOT LIKE '%already left savings goal "__V3 Ziel__"%120.00 EUR%' THEN
        RAISE EXCEPTION 'FAIL void [V3 nennt die spaetere Buchung]: %', v_r; END IF;
      v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_out));
      IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL void [V3 erst die Entnahme]: %', v_r; END IF;
    ELSE
      IF v_r ? 'later_transaction_id' OR v_r->>'reason' NOT LIKE '%Restore the reserve of "__V4 Ziel__"% to 300.00 EUR%' THEN
        RAISE EXCEPTION 'FAIL void [V4 reine Zuordnung]: %', v_r; END IF;
      v_r := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_goal, 'account_id', v_pot, 'amount', 300));
      IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL void [V4 Reserve wiederherstellen]: %', v_r; END IF;
    END IF;
    v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_in));
    IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR (SELECT current_amount FROM finance.savings_goal_progress WHERE id = v_goal) IS DISTINCT FROM 0 THEN
      RAISE EXCEPTION 'FAIL void [% danach die Einzahlung]: %', v_case, v_r; END IF;
  END LOOP;
  RAISE NOTICE 'PASS void [V3/V4: Einzahlung, deren Sparziel-Geld weiter ist, nennt den Weg]';
END $$;

--  (V5) erst eine Entnahme, danach eine reine Zuordnung: auf dem Konto ist zu wenig frei, um die Reserve wiederherzustellen -> der
--       Grund nennt die Entnahme; nach ihrem Storno die Reserve, danach geht das Storno der Einzahlung
--  (V6) das Ziel ist erfuellt und ein anderes haelt einen Teil: zuerst wieder oeffnen, dann das andere senken, dann die Reserve
DO $$
DECLARE v_pot int; v_goal int; v_other int; v_in int; v_out int; v_r jsonb;
BEGIN
  v_pot := (finance.fn_create_account('{"name":"__V5_pot__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  INSERT INTO finance.savings_goals (name, target_amount, target_date, status) VALUES ('__V5 Ziel__', 9000, core.fn_today() + 900, 'active') RETURNING id INTO v_goal;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, savings_goal_id) VALUES (v_pot, 100, core.fn_today() - 5, 'other', v_goal) RETURNING id INTO v_in;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, savings_goal_id) VALUES (v_pot, -50, core.fn_today() - 3, 'other', v_goal) RETURNING id INTO v_out;
  v_r := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_goal, 'account_id', v_pot, 'amount', 0));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP void [V5]: %', v_r; END IF;
  v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_in));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR (v_r->>'later_transaction_id')::int IS DISTINCT FROM v_out THEN
    RAISE EXCEPTION 'FAIL void [V5 Entnahme, danach Zuordnung: nennt die Entnahme]: %', v_r; END IF;
  v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_out));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL void [V5 erst die Entnahme]: %', v_r; END IF;
  v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_in));
  IF v_r ? 'later_transaction_id' OR v_r->>'reason' NOT LIKE '%Restore the reserve of "__V5 Ziel__"% to 100.00 EUR%' THEN
    RAISE EXCEPTION 'FAIL void [V5 dann die Zuordnung]: %', v_r; END IF;
  v_r := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_goal, 'account_id', v_pot, 'amount', 100));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL void [V5 Reserve wiederherstellen]: %', v_r; END IF;
  v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_in));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR finance.fn_get_balance(v_pot) IS DISTINCT FROM 0
     OR (SELECT current_amount FROM finance.savings_goal_progress WHERE id = v_goal) IS DISTINCT FROM 0 THEN
    RAISE EXCEPTION 'FAIL void [V5 danach die Einzahlung]: %', v_r; END IF;

  v_pot := (finance.fn_create_account('{"name":"__V6_pot__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  INSERT INTO finance.savings_goals (name, target_amount, target_date, status) VALUES ('__V6 Ziel__', 9000, core.fn_today() + 900, 'active') RETURNING id INTO v_goal;
  INSERT INTO finance.savings_goals (name, target_amount, target_date, status) VALUES ('__V6 Anderes__', 9000, core.fn_today() + 900, 'active') RETURNING id INTO v_other;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, savings_goal_id) VALUES (v_pot, 100, core.fn_today() - 5, 'other', v_goal) RETURNING id INTO v_in;
  v_r := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_goal, 'account_id', v_pot, 'amount', 0));
  v_r := finance.fn_close_savings_goal('{"savings_goal_name":"__V6 Ziel__","outcome":"completed"}'::jsonb);
  IF (SELECT status::text FROM finance.savings_goals WHERE id = v_goal) IS DISTINCT FROM 'completed' THEN RAISE EXCEPTION 'SETUP void [V6 erfuellt]: %', v_r; END IF;
  v_r := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_other, 'account_id', v_pot, 'amount', 60));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP void [V6 anderes Ziel]: %', v_r; END IF;
  v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_in));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false
     OR v_r->>'reason' NOT LIKE '%re-open%"__V6 Ziel__"%lower the earmark of "__V6 Anderes__" there to 0.00 EUR%restore the reserve of "__V6 Ziel__"% to 100.00 EUR%then void%' THEN
    RAISE EXCEPTION 'FAIL void [V6 erfuelltes Ziel: erst wieder oeffnen]: %', v_r; END IF;
  v_r := finance.fn_set_savings_goal(jsonb_build_object('goal_id', v_goal, 'status', 'active'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL void [V6 wieder oeffnen]: %', v_r; END IF;
  v_r := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_other, 'account_id', v_pot, 'amount', 0));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL void [V6 anderes Ziel senken]: %', v_r; END IF;
  v_r := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_goal, 'account_id', v_pot, 'amount', 100));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL void [V6 Reserve wiederherstellen]: %', v_r; END IF;
  v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_in));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR finance.fn_get_balance(v_pot) IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'FAIL void [V6 danach die Einzahlung]: %', v_r; END IF;
  RAISE NOTICE 'PASS void [V5/V6: der genannte Weg fuehrt jeweils bis zum Storno]';
END $$;

-- Geld eines Sparziels ist ausgegeben: der Weg geht nur ueber andere Ziele, wenn sie zusammen genug halten; jeder genannte Schritt wird gegangen.
--  (V7) 500 eingezahlt, 200 haelt jetzt ein anderes Ziel, 300 sind ausgegeben: abbrechen, stornieren, wieder oeffnen; das andere Ziel bleibt
--  (V8) wie V7, das Ziel ist erfuellt: danach auch wieder erfuellt melden
--  (V9) zwei andere Ziele halten es zusammen: beide mit fertigem Betrag in einem Satz
--  (V10) das Konto ist schon ueberplant: der Betrag des anderen Ziels deckt auch das Fehlende
--  (V11) die eigene Entnahme erklaert nur einen Teil, der Rest ist ausgegeben: sie bleibt stehen
--  (V12, V13) eine aeltere, richtige Entnahme (V13: vom selben Tag, vorher eingetragen) hat mit der Fehlbuchung nichts zu tun: wie V7
DO $$
DECLARE v_pot int; v_goal int; v_z2 int; v_z3 int; v_in int; v_r jsonb; k text; v_want text; v_done boolean;
BEGIN
  FOREACH k IN ARRAY ARRAY['V7', 'V8', 'V9', 'V10', 'V11', 'V12', 'V13'] LOOP
    v_done := k = 'V8';
    v_pot := (finance.fn_create_account(jsonb_build_object('name', '__' || k || '_pot__', 'account_type', 'cash'))->>'account_id')::int;
    INSERT INTO finance.savings_goals (name, target_amount, target_date, status) VALUES ('__' || k || ' Ziel__', 9000, core.fn_today() + 900, 'active') RETURNING id INTO v_goal;
    INSERT INTO finance.savings_goals (name, target_amount, target_date, status) VALUES ('__' || k || ' Zwei__', 9000, core.fn_today() + 900, 'active') RETURNING id INTO v_z2;
    INSERT INTO finance.savings_goals (name, target_amount, target_date, status) VALUES ('__' || k || ' Drei__', 9000, core.fn_today() + 900, 'active') RETURNING id INTO v_z3;
    IF k IN ('V12', 'V13') THEN
      INSERT INTO finance.transactions (account_id, amount, transaction_date, category, savings_goal_id)
      VALUES (v_pot, 800, core.fn_today() - 20, 'other', v_goal), (v_pot, -600, core.fn_today() - CASE k WHEN 'V13' THEN 9 ELSE 15 END, 'other', v_goal);
    END IF;
    INSERT INTO finance.transactions (account_id, amount, transaction_date, category, savings_goal_id) VALUES (v_pot, 500, core.fn_today() - 9, 'other', v_goal) RETURNING id INTO v_in;
    IF k = 'V11' THEN INSERT INTO finance.transactions (account_id, amount, transaction_date, category, savings_goal_id) VALUES (v_pot, -50, core.fn_today() - 8, 'other', v_goal); END IF;
    v_r := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_goal, 'account_id', v_pot, 'amount', 0));
    IF v_done THEN v_r := finance.fn_close_savings_goal(jsonb_build_object('savings_goal_name', '__V8 Ziel__', 'outcome', 'completed')); END IF;
    v_r := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_z2, 'account_id', v_pot, 'amount', CASE k WHEN 'V9' THEN 300 WHEN 'V10' THEN 500 ELSE 200 END));
    IF k = 'V9' THEN v_r := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_z3, 'account_id', v_pot, 'amount', 200)); END IF;
    IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP void [%]: %', k, v_r; END IF;
    IF k = 'V10' THEN   -- 440 da, 480 zugeordnet: 40 zu wenig; dann legt das Ziel selbst 100 nach
      INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_pot, 100, core.fn_today() - 2, 'other'), (v_pot, -160, core.fn_today() - 1, 'other');
      v_r := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_z2, 'account_id', v_pot, 'amount', 480));
      INSERT INTO finance.transactions (account_id, amount, transaction_date, category, savings_goal_id) VALUES (v_pot, 100, core.fn_today(), 'other', v_goal);
    ELSIF k <> 'V9' THEN
      INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_pot, CASE WHEN k = 'V11' THEN -250 WHEN k IN ('V12', 'V13') THEN -500 ELSE -300 END, core.fn_today() - 1, 'other');
    END IF;

    v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_in));
    v_want := CASE k WHEN 'V9' THEN '%lower the earmark of "__V9 Zwei__" there to 0.00 EUR and of "__V9 Drei__" there to 0.00 EUR, then restore the reserve of "__V9 Ziel__"% to 500.00 EUR%'
                     WHEN 'V10' THEN '%lower the earmark of "__V10 Zwei__" there to 40.00 EUR, then restore the reserve of "__V10 Ziel__"% to 500.00 EUR%'
                     ELSE '%cancel savings goal "__' || k || ' Ziel__"%void this booking%re-open%rate starts again%savings plans%' END;
    IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'reason' NOT LIKE v_want OR v_r ? 'later_transaction_id'
       OR (k NOT IN ('V9', 'V10') AND v_r->>'reason' LIKE '%lower the earmark%') OR (v_r->>'reason' LIKE '%complete it again%') IS DISTINCT FROM v_done THEN
      RAISE EXCEPTION 'FAIL void [% nennt den Weg]: %', k, v_r; END IF;

    IF k IN ('V9', 'V10') THEN
      v_r := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_z2, 'account_id', v_pot, 'amount', CASE k WHEN 'V10' THEN 40 ELSE 0 END));
      IF k = 'V9' THEN v_r := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_z3, 'account_id', v_pot, 'amount', 0)); END IF;
      v_r := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_goal, 'account_id', v_pot, 'amount', 500));
      IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL void [% Reserve wiederherstellen]: %', k, v_r; END IF;
      v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_in));
    ELSE
      v_r := finance.fn_close_savings_goal(jsonb_build_object('savings_goal_name', '__' || k || ' Ziel__', 'outcome', 'cancelled'));
      IF v_r->>'action' IS DISTINCT FROM 'closed' THEN RAISE EXCEPTION 'FAIL void [% abbrechen]: %', k, v_r; END IF;
      v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_in));
      IF (v_r->>'ok')::boolean THEN v_r := finance.fn_set_savings_goal(jsonb_build_object('goal_id', v_goal, 'status', 'active')); END IF;
      IF v_done AND (v_r->>'ok')::boolean THEN v_r := finance.fn_close_savings_goal('{"savings_goal_name":"__V8 Ziel__","outcome":"completed"}'::jsonb); END IF;
    END IF;
    IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR EXISTS (SELECT 1 FROM finance.transactions WHERE id = v_in)
       OR (SELECT status::text FROM finance.savings_goals WHERE id = v_goal) IS DISTINCT FROM (CASE WHEN v_done THEN 'completed' ELSE 'active' END)
       OR (SELECT current_amount FROM finance.savings_goal_progress WHERE id = v_goal) <> 0
       OR (k NOT IN ('V9', 'V10') AND (SELECT current_amount FROM finance.savings_goal_progress WHERE id = v_z2) IS DISTINCT FROM 200) THEN
      RAISE EXCEPTION 'FAIL void [% der Weg fuehrt zum Storno]: %', k, v_r; END IF;
  END LOOP;
  RAISE NOTICE 'PASS void [V7-V13: ausgegebenes, verteiltes und ueberplantes Geld]';
END $$;

-- TEST 10 (Post-State-Vertrag): der Void meldet je beruehrtem Konto den neuen Saldo und die
-- Netto-Aenderung (DB-Delta) und je Position Stueck/Einstand -- das Modell erfindet sonst eine "Gutschrift".
DO $$
DECLARE
  v_res JSONB; v_cash INT; v_settle INT; v_depot INT; v_txid INT; v_hid INT; v_acc JSONB; v_hold JSONB;
BEGIN
  -- (a) Cash-Buchung: change = -Betrag, balance = 0
  v_cash := (finance.fn_create_account('{"name":"__vps_cash__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, description)
  VALUES (v_cash, 420.50, CURRENT_DATE, 'other', 'Einlage') RETURNING id INTO v_txid;
  v_res := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_txid));
  v_acc := v_res->'accounts'->0;
  IF jsonb_array_length(v_res->'accounts') <> 1 OR (v_acc->>'account_id')::int <> v_cash
     OR (v_acc->>'balance')::numeric <> 0 OR (v_acc->>'change')::numeric <> -420.50 THEN
    RAISE EXCEPTION 'FAIL void [10a post-state cash]: %', v_res; END IF;
  IF jsonb_array_length(v_res->'holdings') <> 0 THEN
    RAISE EXCEPTION 'FAIL void [10a ohne Position]: holdings leer erwartet, got %', v_res->'holdings'; END IF;
  RAISE NOTICE 'PASS void [10a Cash: balance 0, change -420.50, keine Position]';

  -- (b) Bestandsuebernahme (Kauf + position_takeover, eine group_id): Verrechnungskonto netto 0, Position 0 Stueck
  v_settle := (finance.fn_create_account('{"name":"__vps_settle__","account_type":"cash","opening_balance":5000.50}'::jsonb)->>'account_id')::int;
  v_depot  := (finance.fn_create_account(jsonb_build_object('name','__vps_depot__','account_type','stocks_depot','settlement_id',v_settle))->>'account_id')::int;
  v_res := finance.fn_book_stock_buy(jsonb_build_object('price_currency_confirmed',true,'depot_id',v_depot,'settlement_id',v_settle,'isin','IE00B5BMR087',
           'symbol','SXR8','shares',100,'price_per_share',13.31,'existing_position',true));
  v_txid := (v_res->>'buy_tx_id')::int; v_hid := (v_res->>'holding_id')::int;
  v_res := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_txid));
  v_acc := v_res->'accounts'->0; v_hold := v_res->'holdings'->0;
  IF (v_res->>'deleted_count')::int <> 2 OR jsonb_array_length(v_res->'accounts') <> 1
     OR (v_acc->>'account_id')::int <> v_settle OR (v_acc->>'balance')::numeric <> 5000.50
     OR (v_acc->>'change')::numeric <> 0 OR v_acc->>'name' <> '__vps_settle__' THEN
    RAISE EXCEPTION 'FAIL void [10b Uebernahme netto 0]: %', v_res; END IF;
  IF (v_hold->>'holding_id')::int <> v_hid OR (v_hold->>'shares')::numeric <> 0 OR v_hold->>'symbol' <> 'SXR8' THEN
    RAISE EXCEPTION 'FAIL void [10b Position]: %', v_hold; END IF;
  -- Karte: je Konto eine Wirkungs-Zeile aus der fn (Netto 0 sichtbar, nicht vom Modell hergeleitet)
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res->'card_lines') l
                 WHERE l->>'value' = 'finance.tpl.void_balance_effect'
                   AND (l->'params'->'change'->>'value')::numeric = 0
                   AND (l->'params'->'balance'->>'value')::numeric = 5000.50) THEN
    RAISE EXCEPTION 'FAIL void [10b card_lines]: %', v_res->'card_lines'; END IF;
  RAISE NOTICE 'PASS void [10b Uebernahme-Paar: Verrechnungskonto change 0, balance unveraendert, Position 0, Karte]';

  -- (c) echter Kauf: Verrechnungskonto +Kaufbetrag zurueck, Position Stueck/Einstand nach dem Void
  v_res := finance.fn_book_stock_buy(jsonb_build_object('price_currency_confirmed',true,'depot_id',v_depot,'settlement_id',v_settle,'isin','IE00B5BMR087',
           'symbol','SXR8','shares',10,'price_per_share',14,'order_fee',1));
  PERFORM finance.fn_book_stock_buy(jsonb_build_object('price_currency_confirmed',true,'depot_id',v_depot,'settlement_id',v_settle,'isin','IE00B5BMR087',
           'symbol','SXR8','shares',10,'price_per_share',16,'order_fee',1));
  v_res := finance.fn_void_transaction(jsonb_build_object('transaction_id', (v_res->>'buy_tx_id')::int));
  v_acc := v_res->'accounts'->0; v_hold := v_res->'holdings'->0;
  IF (v_acc->>'change')::numeric <> 141 OR (v_acc->>'balance')::numeric <> 5000.50 - 161
     OR (v_hold->>'shares')::numeric <> 10 OR (v_hold->>'avg_purchase_price')::numeric <> 16.1 THEN
    RAISE EXCEPTION 'FAIL void [10c echter Kauf]: %', v_res; END IF;
  RAISE NOTICE 'PASS void [10c echter Kauf: change +141, Position 10 Stueck zu 16.10]';
END $$;

-- Ein Storno einer fremden Buchung laesst einen abgeloesten Altbestand-Kredit (ohne settled_from) unberuehrt:
-- nur die Abloese-Buchung DIESES Kredits stellt ihn wieder her.
DO $$
DECLARE v_giro INT; v_res JSONB; v_loan INT; v_lacc INT; v_rp INT; v_tx INT;
BEGIN
  v_giro := (finance.fn_create_account('{"name":"__test_void_alt_giro__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_res := finance.fn_create_loan(jsonb_build_object('name','__test_void_alt_kredit__','lender','B','current_balance',500,'interest_rate',2,'monthly_annuity',100,
             'first_payment_date',(CURRENT_DATE + 10)::text,'debit_account_id',v_giro));
  v_loan := (v_res->>'loan_id')::int; v_lacc := (v_res->>'loan_account_id')::int; v_rp := (v_res->>'recurring_payment_id')::int;
  -- Altbestand-Abloesung nachstellen: Kredit paid_off ohne settled_from, Rate pausiert bis zum Abloesetag
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, loan_id)
    VALUES (v_lacc, 500, CURRENT_DATE - 2, 'settlement', v_loan);
  UPDATE finance.recurring_payments SET status = 'paused', valid_to = CURRENT_DATE - 2 WHERE id = v_rp;
  UPDATE finance.loans SET status = 'paid_off', settled_from = NULL WHERE id = v_loan;

  INSERT INTO finance.transactions (account_id, amount, transaction_date, category)
    VALUES (v_giro, -12, CURRENT_DATE - 1, 'other') RETURNING id INTO v_tx;
  v_res := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_tx));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP void: %', v_res; END IF;
  IF (SELECT status::text FROM finance.loans WHERE id = v_loan) IS DISTINCT FROM 'paid_off'
     OR NOT EXISTS (SELECT 1 FROM finance.recurring_payments WHERE id = v_rp AND status = 'paused') THEN
    RAISE EXCEPTION 'FAIL [fremder Storno reaktiviert Altbestand-Kredit]: loan %, rp %',
      (SELECT status FROM finance.loans WHERE id = v_loan), (SELECT to_jsonb(r) FROM finance.recurring_payments r WHERE id = v_rp); END IF;
  RAISE NOTICE 'PASS void [fremder Storno laesst abgeloesten Altbestand-Kredit stehen]';
END $$;

-- Korrekturbuchung eines Abgleichs: nie einzeln geloescht (code reconciliation_booking, Grund nennt den Rueckweg),
-- nichts geaendert. Ruecknahme und weitere Varianten: test_reconcile_undo.sql.
DO $$
DECLARE v_a INT; v_r JSONB; v_res JSONB; v_n BIGINT;
BEGIN
  v_a := (finance.fn_create_account('{"name":"__test_void_rec__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES (v_a, 80, core.fn_today() - 6, 'other');
  v_r := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 75));
  SELECT count(*) INTO v_n FROM finance.transaction_audit;
  v_res := finance.fn_void_transaction(jsonb_build_object('transaction_id', (v_r->>'reconciliation_tx_id')::int));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'code' IS DISTINCT FROM 'reconciliation_booking'
     OR (v_res->>'latest')::boolean IS DISTINCT FROM true OR (v_res->>'undoable')::boolean IS DISTINCT FROM true
     OR (v_res->>'reconciled_at')::date IS DISTINCT FROM core.fn_today()
     OR position('tool_void_bank_statement' in v_res->>'reason') = 0
     OR finance.fn_get_balance(v_a) IS DISTINCT FROM 75.00
     OR (SELECT count(*) FROM finance.transaction_audit) <> v_n THEN
    RAISE EXCEPTION 'FAIL void [Korrekturbuchung]: %', v_res; END IF;
  RAISE NOTICE 'PASS void [Korrekturbuchung eines Abgleichs -> reconciliation_booking, nichts geaendert]';
END $$;

ROLLBACK;
