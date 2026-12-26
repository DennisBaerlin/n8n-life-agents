-- tests/db/finance/test_fn_reconciled_reason_callers.sql
-- Abgleich-Sperre (finance.fn_reconciled_reason) in den Aufrufern ohne eigenen Sperr-Test:
-- Buchungsdatum bis accounts.last_reconciled_at eines Bein-Kontos -> {ok:false}, keine neue Buchung.
--   [R1] fn_book_transfer: Quelle oder Ziel abgeglichen -> ok:false ohne Write
--   [R2] fn_book_loan_payment: Belastungskonto abgeglichen -> code reconciled ohne Write
--   [R3] fn_book_stock_buy Sparplan-Pfad: Verrechnungskonto abgeglichen -> Stuecke gebucht, Kontostand unveraendert
--   [R4] fn_book_recurring_transfer: Quelle bzw. Ziel abgeglichen -> code reconciled ohne Write
--   [R5] fn_void_transaction / fn_void_bank_statement: Bein im bestaetigten Stand eines anderen Kontos
--        -> code partner_reconciled, nichts geloescht, Abgleichsstand unveraendert
--   [R6] fn_book_transfer traegt code reconciled wie alle anderen Aufrufer (Kopf fn_reconciled_reason,
--        packages/finance/CLAUDE.md).
--   [R7] fn_book_stock_buy / fn_book_stock_sell vor dem Abgleich und am Stichtag: Stuecke gebucht, Kontostand
--        unveraendert; am Tag danach bucht der Kauf normal (Einzelheiten: test_fn_offset_confirmed_trade).
--   [R8] fn_settle_loan, fn_create_loan (Auszahlung), fn_sell_real_estate im bestaetigten Stand: gebucht, Kontostand unveraendert, Satz auf
--        der Karte; Storno aendert das Konto nicht; am Tag danach normal. Startbetrag von heute zaehlt wie ein Abgleich.
-- fn_statement_match filtert nur (keine eigene Ablehnung).
-- Werte erfunden. BEGIN..ROLLBACK -> kein Residual-State.
BEGIN;

DO $$
DECLARE
  T        DATE := core.fn_today();
  v_a      INT;   -- abgeglichen bis T-3
  v_b      INT;   -- nie abgeglichen
  v_c      INT;   -- nie abgeglichen (Quelle fuer [R4] Ziel-Fall)
  v_depot  INT;
  v_loan   INT;
  v_lacc   INT;
  v_rp     INT;
  v_res    JSONB;
  v_cnt    INT;
  v_bal    NUMERIC;
BEGIN
  v_a := (finance.fn_create_account('{"name":"__test_rrc_a__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_b := (finance.fn_create_account('{"name":"__test_rrc_b__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_c := (finance.fn_create_account('{"name":"__test_rrc_c__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  PERFORM finance.fn_book_transaction(jsonb_build_object('account_id', v_a, 'amount', '1000', 'direction', 'inflow',
    'transaction_date', (T - 10)::text));
  v_res := finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 1000,
    'reconciliation_date', (T - 3)::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP reconcile: %', v_res; END IF;

  -- ---------- [R1] fn_book_transfer ----------
  SELECT count(*) INTO v_cnt FROM finance.transactions;
  v_res := finance.fn_book_transfer(jsonb_build_object('from_account_id', v_a, 'to_account_id', v_b, 'amount', '100',
    'transaction_date', (T - 4)::text, 'from_account_name', '__test_rrc_a__', 'to_account_name', '__test_rrc_b__'));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL [R1 Quelle abgeglichen]: erwartet ok=false, got %', v_res; END IF;
  v_res := finance.fn_book_transfer(jsonb_build_object('from_account_id', v_b, 'to_account_id', v_a, 'amount', '100',
    'transaction_date', (T - 3)::text, 'from_account_name', '__test_rrc_b__', 'to_account_name', '__test_rrc_a__'));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL [R1 Ziel abgeglichen, Stichtag]: erwartet ok=false, got %', v_res; END IF;
  IF (SELECT count(*) FROM finance.transactions) <> v_cnt THEN
    RAISE EXCEPTION 'FAIL [R1]: trotz ok:false gebucht'; END IF;
  -- nach dem Stichtag frei
  v_res := finance.fn_book_transfer(jsonb_build_object('from_account_id', v_b, 'to_account_id', v_a, 'amount', '100',
    'transaction_date', (T - 2)::text, 'from_account_name', '__test_rrc_b__', 'to_account_name', '__test_rrc_a__'));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'to_balance')::numeric IS DISTINCT FROM 1100 THEN
    RAISE EXCEPTION 'FAIL [R1 nach dem Abgleich]: %', v_res; END IF;
  RAISE NOTICE 'PASS [R1 fn_book_transfer: Quelle/Ziel abgeglichen -> ok:false ohne Write, danach frei]';

  -- ---------- [R2] fn_book_loan_payment ----------
  v_res := finance.fn_create_loan(jsonb_build_object('name', '__test_rrc_kredit__', 'lender', 'B', 'original_amount', 50000,
    'current_balance', 50000, 'disbursement_date', (T - 60)::text, 'interest_rate', 2.4, 'monthly_annuity', 500,
    'first_payment_date', (T - 4)::text, 'debit_account_id', v_b));   -- gezahlt wird unten vom abgeglichenen Konto
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP loan: %', v_res; END IF;
  v_loan := (v_res->>'loan_id')::int;
  v_lacc := (v_res->>'loan_account_id')::int;
  SELECT count(*) INTO v_cnt FROM finance.transactions;
  v_res := finance.fn_book_loan_payment(jsonb_build_object('loan_id', v_loan, 'loan_account_id', v_lacc,
    'debit_account_id', v_a, 'payment_date', (T - 4)::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'code' IS DISTINCT FROM 'reconciled' THEN
    RAISE EXCEPTION 'FAIL [R2 Belastungskonto abgeglichen]: erwartet ok=false code=reconciled, got %', v_res; END IF;
  -- Ist-Datum laut Kontoauszug im abgeglichenen Zeitraum, Faelligkeit danach: das Buchungsdatum zaehlt
  v_res := finance.fn_book_loan_payment(jsonb_build_object('loan_id', v_loan, 'loan_account_id', v_lacc,
    'debit_account_id', v_a, 'payment_date', (T - 2)::text, 'transaction_date', (T - 3)::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'code' IS DISTINCT FROM 'reconciled' THEN
    RAISE EXCEPTION 'FAIL [R2 Ist-Datum am Stichtag]: erwartet ok=false code=reconciled, got %', v_res; END IF;
  IF (SELECT count(*) FROM finance.transactions) <> v_cnt
     OR (SELECT balance FROM finance.account_balances WHERE account_id = v_lacc) IS DISTINCT FROM -50000 THEN
    RAISE EXCEPTION 'FAIL [R2]: trotz ok:false gebucht'; END IF;
  RAISE NOTICE 'PASS [R2 fn_book_loan_payment: Belastungskonto abgeglichen -> code reconciled ohne Write]';

  -- ---------- [R3] fn_book_stock_buy, Sparplan-Pfad ----------
  v_depot := (finance.fn_create_account(jsonb_build_object('name', '__test_rrc_depot__', 'account_type', 'stocks_depot',
    'currency', 'EUR', 'settlement_id', v_a))->>'account_id')::int;
  v_res := finance.fn_create_savings_plan(jsonb_build_object('name', '__test_rrc_plan__', 'depot_name', '__test_rrc_depot__',
    'isin', 'IE00B3RBWM25', 'symbol', 'VWCE', 'security_name', 'All-World', 'amount', 100, 'schedule_interval', 1,
    'schedule_unit', 'month', 'first_payment_date', (T - 4)::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP savings plan: %', v_res; END IF;
  SELECT recurring_payment_id INTO v_rp FROM finance.savings_plans WHERE name = '__test_rrc_plan__';
  v_bal := finance.fn_get_balance(v_a);
  v_res := finance.fn_book_stock_buy(jsonb_build_object('depot_id', v_depot, 'settlement_id', v_a,
    'isin', 'IE00B3RBWM25', 'symbol', 'VWCE', 'shares', 1, 'price_per_share', 100, 'order_fee', 0,
    'recurring_payment_id', v_rp, 'due_date', (T - 4)::text, 'transaction_date', (T - 4)::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'settlement_change')::numeric IS DISTINCT FROM 0
     OR finance.fn_get_balance(v_a) <> v_bal OR (v_res->>'total_shares')::numeric IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'FAIL [R3 Verrechnungskonto abgeglichen]: erwartet Stueck 1, Kontostand unveraendert, got %', v_res; END IF;
  IF NOT EXISTS (SELECT 1 FROM finance.transactions WHERE id = (v_res->>'buy_tx_id')::int AND recurring_payment_id = v_rp
                   AND recurring_due_date = T - 4 AND transaction_date = T - 4 AND amount = -100) THEN
    RAISE EXCEPTION 'FAIL [R3]: Kauf erledigt die Faelligkeit nicht'; END IF;
  -- dieselbe Faelligkeit ein zweites Mal
  v_res := finance.fn_book_stock_buy(jsonb_build_object('depot_id', v_depot, 'settlement_id', v_a,
    'isin', 'IE00B3RBWM25', 'symbol', 'VWCE', 'shares', 1, 'price_per_share', 100, 'order_fee', 0,
    'recurring_payment_id', v_rp, 'due_date', (T - 4)::text, 'transaction_date', (T - 2)::text));
  IF v_res->>'code' IS DISTINCT FROM 'already_booked' THEN RAISE EXCEPTION 'FAIL [R3 doppelt]: %', v_res; END IF;
  -- abgebucht nach dem Stichtag -> normaler Geldfluss
  v_res := finance.fn_book_stock_buy(jsonb_build_object('depot_id', v_depot, 'settlement_id', v_a,
    'isin', 'IE00B3RBWM25', 'symbol', 'VWCE', 'shares', 1, 'price_per_share', 100, 'order_fee', 0,
    'recurring_payment_id', v_rp, 'due_date', (T - 3)::text, 'transaction_date', (T - 2)::text));
  IF (v_res->>'settlement_change')::numeric IS DISTINCT FROM -100 OR v_res ? 'card_lines' THEN
    RAISE EXCEPTION 'FAIL [R3 nach dem Abgleich]: %', v_res; END IF;
  RAISE NOTICE 'PASS [R3 fn_book_stock_buy Sparplan: Verrechnungskonto abgeglichen -> Kontostand unveraendert]';

  -- ---------- [R4] fn_book_recurring_transfer ----------
  v_rp := finance.fn_add_recurring_payment(v_a, -100, '__test_rrc_spar_a__', 1::smallint, 'month'::finance.schedule_unit, NULL,
                                           T - 4, T - 4, NULL, NULL, NULL);
  UPDATE finance.recurring_payments SET target_account_id = v_b WHERE id = v_rp;
  SELECT count(*) INTO v_cnt FROM finance.transactions;
  v_res := finance.fn_book_recurring_transfer(jsonb_build_object('recurring_payment_id', v_rp, 'due_date', (T - 4)::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'code' IS DISTINCT FROM 'reconciled' THEN
    RAISE EXCEPTION 'FAIL [R4 Quelle abgeglichen]: erwartet ok=false code=reconciled, got %', v_res; END IF;
  v_rp := finance.fn_add_recurring_payment(v_c, -100, '__test_rrc_spar_c__', 1::smallint, 'month'::finance.schedule_unit, NULL,
                                           T - 4, T - 4, NULL, NULL, NULL);
  UPDATE finance.recurring_payments SET target_account_id = v_a WHERE id = v_rp;
  v_res := finance.fn_book_recurring_transfer(jsonb_build_object('recurring_payment_id', v_rp, 'due_date', (T - 4)::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'code' IS DISTINCT FROM 'reconciled' THEN
    RAISE EXCEPTION 'FAIL [R4 Ziel abgeglichen]: erwartet ok=false code=reconciled, got %', v_res; END IF;
  IF (SELECT count(*) FROM finance.transactions) <> v_cnt THEN
    RAISE EXCEPTION 'FAIL [R4]: trotz ok:false gebucht'; END IF;
  -- Ist-Datum nach dem Stichtag -> zwei Beine
  v_res := finance.fn_book_recurring_transfer(jsonb_build_object('recurring_payment_id', v_rp, 'due_date', (T - 4)::text,
    'transaction_date', (T - 2)::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (SELECT count(*) FROM finance.transactions) <> v_cnt + 2 THEN
    RAISE EXCEPTION 'FAIL [R4 nach dem Abgleich]: %', v_res; END IF;
  RAISE NOTICE 'PASS [R4 fn_book_recurring_transfer: Quelle/Ziel abgeglichen -> code reconciled ohne Write]';
END $$;

-- ---------- [R5] Void-Partner-Schutz ----------
DO $$
DECLARE
  T      DATE := core.fn_today();
  ps     DATE := core.fn_today() - 60;
  pe     DATE := core.fn_today() - 31;
  v_a    INT;
  v_b    INT;
  v_st   JSONB;
  v_prep JSONB;
  v_res  JSONB;
  v_leg  INT;
  v_cnt  INT;
  v_last DATE;
BEGIN
  v_a := (finance.fn_create_account('{"name":"__test_rrc_va__","account_type":"cash","currency":"EUR","account_number":"DE88000000000000000034"}'::jsonb)->>'account_id')::int;
  v_b := (finance.fn_create_account('{"name":"__test_rrc_vb__","account_type":"cash","currency":"EUR","account_number":"DE61000000000000000035"}'::jsonb)->>'account_id')::int;
  -- Auszug von A: Umbuchung 100 an B (Gegen-IBAN = eigenes Konto) -> Transfer, beide Beine tragen den Auszug
  v_st := jsonb_build_object('account_name', '__test_rrc_va__', 'currency', 'EUR', 'period_start', ps, 'period_end', pe,
    'opening_balance', 0, 'closing_balance', -100,
    'lines', jsonb_build_array(jsonb_build_object('date', ps + 5, 'amount', -100, 'counterparty', 'Ich',
      'counterparty_iban', 'DE61000000000000000035', 'purpose', 'Umbuchung')));
  v_prep := finance.fn_statement_prepare(v_st);
  IF (v_prep->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP prepare: %', v_prep; END IF;
  v_res := finance.fn_apply_bank_statement(v_st || jsonb_build_object('fingerprint', v_prep->>'fingerprint'));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP apply: %', v_res; END IF;
  SELECT id INTO v_leg FROM finance.transactions WHERE account_id = v_a AND category = 'transfer' AND amount = -100;
  IF v_leg IS NULL OR NOT EXISTS (SELECT 1 FROM finance.transactions WHERE account_id = v_b AND category = 'transfer'
                                    AND amount = 100 AND bank_statement_id IS NOT NULL) THEN
    RAISE EXCEPTION 'SETUP Transfer-Beine aus dem Auszug fehlen'; END IF;
  -- B wird danach bestaetigt: sein Bein steckt in Bs bestaetigtem Stand
  v_res := finance.fn_reconcile_account(jsonb_build_object('account_id', v_b, 'confirmed_balance', 100,
    'reconciliation_date', pe::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP reconcile B: %', v_res; END IF;
  SELECT count(*) INTO v_cnt FROM finance.transactions WHERE account_id IN (v_a, v_b);
  SELECT last_reconciled_at INTO v_last FROM finance.accounts WHERE id = v_a;

  v_res := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_leg));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'code' IS DISTINCT FROM 'partner_reconciled' THEN
    RAISE EXCEPTION 'FAIL [R5 fn_void_transaction]: erwartet ok=false code=partner_reconciled, got %', v_res; END IF;
  v_res := finance.fn_void_bank_statement(jsonb_build_object('account_id', v_a));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'code' IS DISTINCT FROM 'partner_reconciled' THEN
    RAISE EXCEPTION 'FAIL [R5 fn_void_bank_statement]: erwartet ok=false code=partner_reconciled, got %', v_res; END IF;
  IF (SELECT count(*) FROM finance.transactions WHERE account_id IN (v_a, v_b)) <> v_cnt
     OR NOT EXISTS (SELECT 1 FROM finance.bank_statements WHERE account_id = v_a)
     OR (SELECT last_reconciled_at FROM finance.accounts WHERE id = v_a) IS DISTINCT FROM v_last THEN
    RAISE EXCEPTION 'FAIL [R5]: trotz ok:false geloescht oder Abgleichsstand veraendert'; END IF;
  RAISE NOTICE 'PASS [R5 fn_void_transaction/fn_void_bank_statement: Partner abgeglichen -> partner_reconciled, nichts geloescht]';
END $$;

-- ---------- [R6] fn_book_transfer: code reconciled ----------
DO $$
DECLARE
  T     DATE := core.fn_today();
  v_a   INT;
  v_b   INT;
  v_res JSONB;
BEGIN
  v_a := (finance.fn_create_account('{"name":"__test_rrc_ta__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_b := (finance.fn_create_account('{"name":"__test_rrc_tb__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  PERFORM finance.fn_book_transaction(jsonb_build_object('account_id', v_a, 'amount', '1000', 'direction', 'inflow',
    'transaction_date', (T - 10)::text));
  PERFORM finance.fn_reconcile_account(jsonb_build_object('account_id', v_a, 'confirmed_balance', 1000,
    'reconciliation_date', (T - 3)::text));
  v_res := finance.fn_book_transfer(jsonb_build_object('from_account_id', v_a, 'to_account_id', v_b, 'amount', '100',
    'transaction_date', (T - 4)::text, 'from_account_name', '__test_rrc_ta__', 'to_account_name', '__test_rrc_tb__'));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'code' IS DISTINCT FROM 'reconciled' THEN
    RAISE EXCEPTION 'FAIL [R6 fn_book_transfer code]: erwartet ok=false code=reconciled wie die anderen Aufrufer, got %', v_res; END IF;
  RAISE NOTICE 'PASS [R6 fn_book_transfer: code reconciled]';
END $$;

-- ---------- [R7] Kauf und Verkauf im bestaetigten Stand ----------
DO $$
DECLARE
  T       DATE := core.fn_today();
  v_k     INT;
  v_depot INT;
  v_res   JSONB;
  v_day   INT;
BEGIN
  v_k := (finance.fn_create_account('{"name":"__test_rrc_tk__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;
  v_depot := (finance.fn_create_account(jsonb_build_object('name', '__test_rrc_td__', 'account_type', 'stocks_depot',
    'currency', 'EUR', 'settlement_id', v_k))->>'account_id')::int;
  PERFORM finance.fn_book_transaction(jsonb_build_object('account_id', v_k, 'amount', '3000', 'direction', 'inflow',
    'transaction_date', (T - 10)::text));
  PERFORM finance.fn_reconcile_account(jsonb_build_object('account_id', v_k, 'confirmed_balance', 3000,
    'reconciliation_date', (T - 3)::text));
  FOREACH v_day IN ARRAY ARRAY[5, 3] LOOP
    v_res := finance.fn_book_stock_buy(jsonb_build_object('depot_id', v_depot, 'settlement_id', v_k, 'isin', 'IE00B3RBWM25',
      'symbol', 'VWCE', 'shares', 4, 'price_per_share', 90, 'order_fee', '2,50', 'quote_currency', 'EUR', 'transaction_date', (T - v_day)::text));
    IF (v_res->>'settlement_balance')::numeric IS DISTINCT FROM 3000 OR (v_res->>'settlement_change')::numeric IS DISTINCT FROM 0 THEN
      RAISE EXCEPTION 'FAIL [R7 Kauf T-%]: erwartet 3000, got %', v_day, v_res; END IF;
    v_res := finance.fn_book_stock_sell(jsonb_build_object('settlement_id', v_k, 'holding_id', v_res->>'holding_id', 'shares', 1,
      'price_per_share', 95, 'order_fee', 1, 'quote_currency', 'EUR', 'transaction_date', (T - v_day)::text));
    IF (v_res->>'settlement_balance')::numeric IS DISTINCT FROM 3000 OR (v_res->>'settlement_change')::numeric IS DISTINCT FROM 0 THEN
      RAISE EXCEPTION 'FAIL [R7 Verkauf T-%]: erwartet 3000, got %', v_day, v_res; END IF;
  END LOOP;
  IF (v_res->>'remaining_shares')::numeric IS DISTINCT FROM 6 THEN RAISE EXCEPTION 'FAIL [R7 Stuecke]: %', v_res; END IF;
  v_res := finance.fn_book_stock_buy(jsonb_build_object('depot_id', v_depot, 'settlement_id', v_k, 'isin', 'IE00B3RBWM25',
    'symbol', 'VWCE', 'shares', 4, 'price_per_share', 90, 'order_fee', '2,50', 'quote_currency', 'EUR', 'transaction_date', (T - 2)::text));
  IF (v_res->>'settlement_balance')::numeric IS DISTINCT FROM 2637.50 OR (v_res->>'settlement_change')::numeric IS DISTINCT FROM -362.50 THEN
    RAISE EXCEPTION 'FAIL [R7 Tag danach]: %', v_res; END IF;
  RAISE NOTICE 'PASS [R7 Kauf/Verkauf im bestaetigten Stand: Kontostand unveraendert, danach normal]';
END $$;

-- ---------- [R8] Abloesung, Auszahlung und Immobilienverkauf im bestaetigten Stand ----------
DO $$
DECLARE
  T DATE := core.fn_today();
  v_k INT; v_la INT; v_l INT; v_res JSONB; v_tag INT; v_i INT := 0; v_soll NUMERIC; v_note TEXT := 'finance.note.booking_in_confirmed_balance'; v_mode TEXT;
BEGIN
  -- T-3 = im Stand, T-1 = am Stichtag, 0 = danach
  FOREACH v_tag IN ARRAY ARRAY[3, 1, 0] LOOP
    v_i := v_i + 1;
    -- Abloesung 4.000 von 16.000
    v_k := (finance.fn_create_account(jsonb_build_object('name', '__t_rrc8_k' || v_i, 'account_type', 'cash', 'currency', 'EUR'))->>'account_id')::int;
    v_res := finance.fn_create_loan(jsonb_build_object('name', '__t_rrc8_kredit' || v_i, 'lender', 'B', 'original_amount', 4000, 'interest_rate', 3,
      'disbursement_date', (T - 20)::text, 'monthly_annuity', 200, 'first_payment_date', (T + 9)::text, 'debit_account_id', v_k));
    v_l := (v_res->>'loan_id')::int; v_la := (v_res->>'loan_account_id')::int;
    PERFORM finance.fn_reconcile_account(jsonb_build_object('account_id', v_k, 'confirmed_balance', 16000, 'reconciliation_date', (T - 1)::text));
    v_res := finance.fn_settle_loan(jsonb_build_object('loan_name', '__t_rrc8_kredit' || v_i, 'debit_account_id', v_k, 'settlement_date', (T - v_tag)::text));
    v_soll := CASE WHEN v_tag = 0 THEN 12000 ELSE 16000 END;
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR finance.fn_get_balance(v_k) IS DISTINCT FROM v_soll OR finance.fn_get_balance(v_la) IS DISTINCT FROM 0
       OR (SELECT status::text FROM finance.loans WHERE id = v_l) IS DISTINCT FROM 'paid_off'
       OR (v_tag = 0) IS DISTINCT FROM (COALESCE(v_res->'card_lines', '[]') = '[]'::jsonb)
       OR (v_tag > 0 AND (v_res->'card_lines'->0->>'value' IS DISTINCT FROM v_note
             OR v_res->'card_lines'->0->'params'->'balance' IS DISTINCT FROM core.fn_ui_money(16000, 'EUR'))) THEN
      RAISE EXCEPTION 'FAIL [R8 Abloesung T-%]: % / %', v_tag, finance.fn_get_balance(v_k), v_res; END IF;
    v_res := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_res->'settlement_tx_id'));
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR finance.fn_get_balance(v_k) IS DISTINCT FROM 16000 OR finance.fn_get_balance(v_la) IS DISTINCT FROM -4000
       OR (SELECT status::text FROM finance.loans WHERE id = v_l) IS DISTINCT FROM 'active' THEN
      RAISE EXCEPTION 'FAIL [R8 Storno der Abloesung T-%]: % / %', v_tag, finance.fn_get_balance(v_k), v_res; END IF;

    -- Auszahlung 8.000 auf ein Konto mit 9.000; einmal abgeglichen, einmal heute mit Startbetrag angelegt
    FOREACH v_mode IN ARRAY ARRAY['abgleich', 'start'] LOOP
      v_k := (finance.fn_create_account(jsonb_build_object('name', '__t_rrc8_a' || v_i || v_mode, 'account_type', 'cash', 'currency', 'EUR')
               || CASE WHEN v_mode = 'start' THEN '{"opening_balance":9000}'::jsonb ELSE '{}'::jsonb END)->>'account_id')::int;
      IF v_mode = 'abgleich' THEN
        PERFORM finance.fn_reconcile_account(jsonb_build_object('account_id', v_k, 'confirmed_balance', 9000, 'reconciliation_date', (T - 1)::text));
      END IF;
      v_res := finance.fn_create_loan(jsonb_build_object('name', '__t_rrc8_ausz' || v_i || v_mode, 'lender', 'B', 'original_amount', 8000, 'interest_rate', 3,
        'disbursement_date', (T - v_tag)::text, 'monthly_annuity', 200, 'first_payment_date', (T + 9)::text, 'debit_account_id', v_k, 'disbursement_account_id', v_k));
      v_soll := CASE WHEN v_tag = 0 THEN 17000 ELSE 9000 END;
      IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'disbursement_balance')::numeric IS DISTINCT FROM v_soll
         OR finance.fn_get_balance(v_k) IS DISTINCT FROM v_soll OR (v_res->>'remaining_debt')::numeric IS DISTINCT FROM 8000
         OR (v_tag > 0) IS DISTINCT FROM EXISTS (SELECT 1 FROM jsonb_array_elements(v_res->'card_lines') l WHERE l->>'value' = v_note) THEN
        RAISE EXCEPTION 'FAIL [R8 Auszahlung % T-%]: % / %', v_mode, v_tag, finance.fn_get_balance(v_k), v_res; END IF;
      -- eine Fehlanlage nimmt auch die Gegenbuchung mit
      v_res := finance.fn_delete_loan(jsonb_build_object('loan_name', '__t_rrc8_ausz' || v_i || v_mode));
      IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR finance.fn_get_balance(v_k) IS DISTINCT FROM 9000 THEN
        RAISE EXCEPTION 'FAIL [R8 Kredit loeschen % T-%]: % / %', v_mode, v_tag, finance.fn_get_balance(v_k), v_res; END IF;
    END LOOP;

    -- Verkauf 30.000 auf ein Konto mit 31.000
    v_k := (finance.fn_create_account(jsonb_build_object('name', '__t_rrc8_v' || v_i, 'account_type', 'cash', 'currency', 'EUR'))->>'account_id')::int;
    PERFORM finance.fn_reconcile_account(jsonb_build_object('account_id', v_k, 'confirmed_balance', 31000, 'reconciliation_date', (T - 1)::text));
    INSERT INTO finance.real_estate (name, current_value, status) VALUES ('__t_rrc8_haus' || v_i, 25000, 'active');
    v_res := finance.fn_sell_real_estate(jsonb_build_object('real_estate_name', '__t_rrc8_haus' || v_i, 'proceeds_account_id', v_k,
      'sale_price', 30000, 'sale_date', (T - v_tag)::text));
    v_soll := CASE WHEN v_tag = 0 THEN 61000 ELSE 31000 END;
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR finance.fn_get_balance(v_k) IS DISTINCT FROM v_soll
       OR (v_tag > 0) IS DISTINCT FROM (COALESCE(v_res->'card_lines'->0->>'value', '') = v_note) THEN
      RAISE EXCEPTION 'FAIL [R8 Verkauf T-%]: % / %', v_tag, finance.fn_get_balance(v_k), v_res; END IF;
    v_res := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_res->'proceeds_tx_id'));
    IF finance.fn_get_balance(v_k) IS DISTINCT FROM 31000 OR (SELECT status::text FROM finance.real_estate WHERE name = '__t_rrc8_haus' || v_i) IS DISTINCT FROM 'active' THEN
      RAISE EXCEPTION 'FAIL [R8 Storno des Verkaufs T-%]: % / %', v_tag, finance.fn_get_balance(v_k), v_res; END IF;
  END LOOP;
  RAISE NOTICE 'PASS [R8 Abloesung/Auszahlung/Verkauf im bestaetigten Stand: gebucht, Kontostand bleibt, Satz auf der Karte]';
END $$;

ROLLBACK;
