-- ============================================================
-- test_corporate_action_isin -- Kennungswechsel: Position, Sparplan, fruehere ISIN wiederfinden, Storno
--   Werte erfunden.
-- ============================================================
BEGIN;
DO $$
DECLARE
    T      DATE := core.fn_today();
    v_set  INT;
    v_dep  INT;
    v_h    INT;
    v_h2   INT;
    v_plan INT;
    v_c    INT;
    v_r    JSONB;
    v_x    RECORD;
    v_b    JSONB;
BEGIN
    v_set := (finance.fn_create_account('{"name":"__t_ci_set__","account_type":"cash","currency":"EUR","bank":"Musterbank"}'::jsonb)->>'account_id')::int;
    v_dep := (finance.fn_create_account(jsonb_build_object('name', '__t_ci_dep__', 'account_type', 'stocks_depot',
                 'currency', 'EUR', 'settlement_id', v_set))->>'account_id')::int;
    v_b := jsonb_build_object('depot_id', v_dep, 'settlement_id', v_set, 'isin', 'DE000TESTAA1', 'symbol', 'MUSA', 'name', 'Muster AG',
               'provider_symbol', 'MUSA.DE', 'price_currency_confirmed', true, 'shares', '10', 'price_per_share', '100');
    v_h := (finance.fn_book_stock_buy(v_b || jsonb_build_object('transaction_date', (T - 60)::text))->>'holding_id')::int;
    WITH rp AS (
        INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
        VALUES ('__t_ci_rp__', v_set, -50, 'month', 5, T - 90, T - 90) RETURNING id)
    INSERT INTO finance.savings_plans (name, depot_id, isin, symbol, security_name, recurring_payment_id)
    SELECT '__t_ci_plan__', v_dep, 'DE000TESTAA1', 'MUSA', 'Muster AG', id FROM rp RETURNING id INTO v_plan;

    -- CI1 neue ISIN, neuer Name und Ticker; symbol, Stuecke, Einstand bleiben; Sparplan wechselt mit
    v_r := finance.fn_book_corporate_action(jsonb_build_object('holding_id', v_h, 'kind', 'isin_change', 'new_isin', 'de000testdd5', 'new_name', 'Neue Muster SE',
               'new_symbol', 'NMUS.DE', 'action_date', (T - 20)::text));
    v_c := (v_r->>'transaction_id')::int;
    SELECT * INTO v_x FROM finance.depot_holdings WHERE id = v_h;
    IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR v_x.isin <> 'DE000TESTDD5' OR v_x.name <> 'Neue Muster SE' OR v_x.provider_symbol <> 'NMUS.DE'
       OR v_x.symbol <> 'MUSA' OR v_x.shares <> 10 OR v_x.average_purchase_price <> 100
       OR (SELECT isin FROM finance.savings_plans WHERE id = v_plan) <> 'DE000TESTDD5'
       OR (SELECT shares FROM finance.transactions WHERE id = v_c) <> 0 THEN
        RAISE EXCEPTION 'FAIL [CI1 Kennungswechsel]: % %', v_r, v_x; END IF;

    -- CI2 die alte ISIN fuehrt zur selben Position: Suche und Kauf (auch vor dem Wechsel: Stuecke unberuehrt, keine Sperre)
    v_r := finance.fn_find_holding(jsonb_build_object('depot_name', '__t_ci_dep__', 'position', 'DE000TESTAA1'));
    IF (v_r->>'holding_id')::int IS DISTINCT FROM v_h THEN RAISE EXCEPTION 'FAIL [CI2 Suche]: %', v_r; END IF;
    v_r := finance.fn_book_stock_buy(v_b || jsonb_build_object('isin', 'de000testaa1', 'transaction_date', (T - 30)::text));
    IF (v_r->>'holding_id')::int IS DISTINCT FROM v_h OR (v_r->>'total_shares')::numeric <> 20
       OR finance.fn_current_isin(v_dep, 'DE000TESTZZ0') <> 'DE000TESTZZ0' OR finance.fn_current_isin(v_dep, NULL) IS NOT NULL THEN
        RAISE EXCEPTION 'FAIL [CI2 Kauf mit alter ISIN]: %', v_r; END IF;

    -- CI3 neue ISIN schon im Depot -> abgelehnt
    v_h2 := (finance.fn_book_stock_buy(v_b || jsonb_build_object('isin', 'DE000TESTBB9', 'symbol', 'MUSB', 'transaction_date', (T - 30)::text))->>'holding_id')::int;
    v_r := finance.fn_book_corporate_action(jsonb_build_object('holding_id', v_h2, 'kind', 'isin_change', 'new_isin', 'DE000TESTDD5', 'action_date', (T - 1)::text));
    IF v_r->>'code' IS DISTINCT FROM 'isin_taken' THEN RAISE EXCEPTION 'FAIL [CI3 vergeben]: %', v_r; END IF;

    -- CI4 zweiter Wechsel mit Split; der erste laesst sich erst nach ihm stornieren; die erste ISIN fuehrt weiter zur Position
    v_r := finance.fn_book_corporate_action(jsonb_build_object('holding_id', v_h, 'kind', 'split', 'ratio_new', '3', 'ratio_old', '1', 'new_isin', 'DE000TESTEE3', 'action_date', (T - 3)::text));
    IF (v_r->>'shares_after')::numeric <> 60 OR finance.fn_current_isin(v_dep, 'DE000TESTAA1') <> 'DE000TESTEE3' THEN
        RAISE EXCEPTION 'FAIL [CI4 Split mit ISIN]: %', v_r; END IF;
    v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_c));
    IF v_r->>'code' IS DISTINCT FROM 'corporate_action_after' THEN RAISE EXCEPTION 'FAIL [CI4 Reihenfolge]: %', v_r; END IF;
    PERFORM finance.fn_void_transaction(jsonb_build_object('transaction_id', (v_r->'transaction_ids'->>0)::int));

    -- CI5 Storno: alles wie vorher; ein von Hand geaenderter Name bleibt
    UPDATE finance.depot_holdings SET name = 'Von Hand' WHERE id = v_h;
    v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_c));
    SELECT * INTO v_x FROM finance.depot_holdings WHERE id = v_h;
    IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR v_x.isin <> 'DE000TESTAA1' OR v_x.provider_symbol <> 'MUSA.DE' OR v_x.name <> 'Von Hand' OR v_x.shares <> 20
       OR (SELECT isin FROM finance.savings_plans WHERE id = v_plan) <> 'DE000TESTAA1'
       OR NOT EXISTS (SELECT 1 FROM finance.transaction_audit a WHERE a.transaction_id = v_c AND a.payload->'corporate_action'->>'isin_new' = 'DE000TESTDD5') THEN
        RAISE EXCEPTION 'FAIL [CI5 Storno]: % %', v_r, v_x; END IF;

    -- CI6 alte ISIN inzwischen vergeben -> Storno abgelehnt, nichts geaendert
    v_c := (finance.fn_book_corporate_action(jsonb_build_object('holding_id', v_h, 'kind', 'isin_change', 'new_isin', 'DE000TESTDD5', 'action_date', (T - 1)::text))->>'transaction_id')::int;
    UPDATE finance.depot_holdings SET isin = 'DE000TESTAA1' WHERE id = v_h2;
    v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_c));
    IF v_r->>'code' IS DISTINCT FROM 'isin_taken' OR (SELECT isin FROM finance.depot_holdings WHERE id = v_h) <> 'DE000TESTDD5' THEN
        RAISE EXCEPTION 'FAIL [CI6 alte ISIN vergeben]: %', v_r; END IF;
    RAISE NOTICE 'PASS [CI1-CI6]';
END $$;

-- ---------- Umtausch ohne neues Kuerzel: das alte Papier liefert keinen Kurs mehr fuer das neue ----------
DO $$
DECLARE T date := core.fn_today(); v_set int; v_dep int; v_h int; v jsonb; v_r text;
BEGIN
    v_set := (finance.fn_create_account('{"name":"__t_ks_set__","account_type":"cash","currency":"EUR","bank":"Musterbank"}'::jsonb)->>'account_id')::int;
    v_dep := (finance.fn_create_account(jsonb_build_object('name', '__t_ks_dep__', 'account_type', 'stocks_depot', 'currency', 'EUR', 'settlement_id', v_set))->>'account_id')::int;
    v_h := (finance.fn_book_stock_buy(jsonb_build_object('depot_id', v_dep, 'settlement_id', v_set, 'isin', 'DE000TESTAA1', 'symbol', 'TKSA', 'provider_symbol', 'TKSA.DE', 'name', 'Muster AG',
               'shares', '10', 'price_per_share', '100', 'price_currency_confirmed', true, 'transaction_date', (T - 40)::text))->>'holding_id')::int;
    v := finance.fn_book_corporate_action(jsonb_build_object('holding_id', v_h, 'kind', 'isin_change', 'ratio_new', 2, 'ratio_old', 1, 'new_isin', 'DE000TESTBB9', 'action_date', (T - 5)::text));
    SELECT finance.fn_feed_symbol(isin, symbol, provider_symbol) INTO v_r FROM finance.depot_holdings WHERE id = v_h;
    IF v_r IS DISTINCT FROM 'DE000TESTBB9' THEN RAISE EXCEPTION 'FAIL [altes Kuerzel nach dem Umtausch]: % %', v_r, v; END IF;
    PERFORM finance.fn_void_transaction(jsonb_build_object('transaction_id', (v->>'transaction_id')::int));
    SELECT finance.fn_feed_symbol(isin, symbol, provider_symbol) INTO v_r FROM finance.depot_holdings WHERE id = v_h;
    IF v_r IS DISTINCT FROM 'TKSA.DE' THEN RAISE EXCEPTION 'FAIL [Kuerzel nach der Ruecknahme]: %', v_r; END IF;
    -- ein Split mit neuer ISIN ist dasselbe Unternehmen: das Kuerzel bleibt
    PERFORM finance.fn_book_corporate_action(jsonb_build_object('holding_id', v_h, 'kind', 'split', 'ratio_new', 10, 'ratio_old', 1, 'new_isin', 'DE000TESTBB9', 'action_date', (T - 5)::text));
    SELECT finance.fn_feed_symbol(isin, symbol, provider_symbol) INTO v_r FROM finance.depot_holdings WHERE id = v_h;
    IF v_r IS DISTINCT FROM 'TKSA.DE' THEN RAISE EXCEPTION 'FAIL [Kuerzel beim Split]: %', v_r; END IF;
    -- die Kurs-Erinnerung setzt danach ein anderes Kuerzel; die Ruecknahme stellt trotzdem das alte her
    UPDATE finance.depot_holdings SET provider_symbol = 'TKSB.DE' WHERE id = v_h;
    PERFORM finance.fn_void_transaction(jsonb_build_object('transaction_id', (SELECT transaction_id FROM finance.corporate_actions WHERE holding_id = v_h)));
    SELECT concat_ws(' ', isin, provider_symbol) INTO v_r FROM finance.depot_holdings WHERE id = v_h;
    IF v_r IS DISTINCT FROM 'DE000TESTAA1 TKSA.DE' THEN RAISE EXCEPTION 'FAIL [Kuerzel der Erinnerung nach der Ruecknahme, Split]: %', v_r; END IF;
    v := finance.fn_book_corporate_action(jsonb_build_object('holding_id', v_h, 'kind', 'isin_change', 'new_isin', 'DE000TESTBB9', 'action_date', (T - 5)::text));
    UPDATE finance.depot_holdings SET provider_symbol = 'TKSB.DE' WHERE id = v_h;
    PERFORM finance.fn_void_transaction(jsonb_build_object('transaction_id', (v->>'transaction_id')::int));
    SELECT concat_ws(' ', isin, provider_symbol) INTO v_r FROM finance.depot_holdings WHERE id = v_h;
    IF v_r IS DISTINCT FROM 'DE000TESTAA1 TKSA.DE' THEN RAISE EXCEPTION 'FAIL [Kuerzel der Erinnerung nach der Ruecknahme, neue ISIN]: %', v_r; END IF;
    RAISE NOTICE 'PASS [Kurs-Kuerzel nach dem Umtausch]';
END $$;
ROLLBACK;
