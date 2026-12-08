-- tests/db/finance/test_fn_reconciled_reason_callers.sql
-- Abgleich-Sperre (finance.fn_reconciled_reason) in den Aufrufern ohne eigenen Sperr-Test:
-- Buchungsdatum bis accounts.last_reconciled_at eines Bein-Kontos -> {ok:false}, keine neue Buchung.
--   [R1] fn_book_transfer: Quelle oder Ziel abgeglichen -> ok:false ohne Write
--   [R2] fn_book_loan_payment: Belastungskonto abgeglichen -> code reconciled ohne Write
--   [R3] fn_book_stock_buy Sparplan-Pfad: Verrechnungskonto abgeglichen -> code reconciled ohne Write, ohne Position
--   [R4] fn_book_recurring_transfer: Quelle bzw. Ziel abgeglichen -> code reconciled ohne Write
--   [R5] fn_void_transaction / fn_void_bank_statement: Bein im bestaetigten Stand eines anderen Kontos
--        -> code partner_reconciled, nichts geloescht, Abgleichsstand unveraendert
--   [R6] fn_book_transfer traegt code reconciled wie alle anderen Aufrufer (Kopf fn_reconciled_reason,
--        packages/finance/CLAUDE.md).
-- Der normale Kauf (fn_book_stock_buy ohne recurring_payment_id) prueft die Sperre laut Kopf nicht und ist hier
-- bewusst nicht festgeschrieben. fn_statement_match filtert nur (keine eigene Ablehnung).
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
  v_hold   INT;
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
    'first_payment_date', (T - 4)::text, 'debit_account_id', v_a));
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
  SELECT count(*) INTO v_cnt FROM finance.transactions;
  SELECT count(*) INTO v_hold FROM finance.depot_holdings WHERE account_id = v_depot AND shares > 0;
  v_res := finance.fn_book_stock_buy(jsonb_build_object('depot_id', v_depot, 'settlement_id', v_a,
    'isin', 'IE00B3RBWM25', 'symbol', 'VWCE', 'shares', 1, 'price_per_share', 100, 'order_fee', 0,
    'recurring_payment_id', v_rp, 'due_date', (T - 4)::text, 'transaction_date', (T - 4)::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM false OR v_res->>'code' IS DISTINCT FROM 'reconciled' THEN
    RAISE EXCEPTION 'FAIL [R3 Verrechnungskonto abgeglichen]: erwartet ok=false code=reconciled, got %', v_res; END IF;
  IF (SELECT count(*) FROM finance.transactions) <> v_cnt
     OR (SELECT count(*) FROM finance.depot_holdings WHERE account_id = v_depot AND shares > 0) <> v_hold THEN
    RAISE EXCEPTION 'FAIL [R3]: trotz ok:false gebucht'; END IF;
  -- dieselbe Faelligkeit, abgebucht nach dem Stichtag -> buchbar
  v_res := finance.fn_book_stock_buy(jsonb_build_object('depot_id', v_depot, 'settlement_id', v_a,
    'isin', 'IE00B3RBWM25', 'symbol', 'VWCE', 'shares', 1, 'price_per_share', 100, 'order_fee', 0,
    'recurring_payment_id', v_rp, 'due_date', (T - 4)::text, 'transaction_date', (T - 2)::text));
  IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'total_shares')::numeric IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'FAIL [R3 nach dem Abgleich]: %', v_res; END IF;
  RAISE NOTICE 'PASS [R3 fn_book_stock_buy Sparplan: Verrechnungskonto abgeglichen -> code reconciled ohne Write]';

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
  v_a := (finance.fn_create_account('{"name":"__test_rrc_va__","account_type":"cash","currency":"EUR","account_number":"DE11520513735120710131"}'::jsonb)->>'account_id')::int;
  v_b := (finance.fn_create_account('{"name":"__test_rrc_vb__","account_type":"cash","currency":"EUR","account_number":"DE81520513735120710132"}'::jsonb)->>'account_id')::int;
  -- Auszug von A: Umbuchung 100 an B (Gegen-IBAN = eigenes Konto) -> Transfer, beide Beine tragen den Auszug
  v_st := jsonb_build_object('account_name', '__test_rrc_va__', 'currency', 'EUR', 'period_start', ps, 'period_end', pe,
    'opening_balance', 0, 'closing_balance', -100,
    'lines', jsonb_build_array(jsonb_build_object('date', ps + 5, 'amount', -100, 'counterparty', 'Ich',
      'counterparty_iban', 'DE81520513735120710132', 'purpose', 'Umbuchung')));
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

ROLLBACK;
