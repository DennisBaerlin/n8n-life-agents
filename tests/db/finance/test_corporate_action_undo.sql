-- ============================================================
-- test_corporate_action_undo -- Storno einer Kapitalmassnahme und die Sperre davor (fn_corporate_action_guard)
--   Kauf, Verkauf, Ertrag, Lots-Tausch und Storno vor einem Split werden abgelehnt, der Grund nennt den ganzen Rueckweg; wer ihn geht,
--   kommt ans Ziel. Werte erfunden.
-- ============================================================
BEGIN;
DO $$
DECLARE
    T      DATE := core.fn_today();
    v_set  INT;
    v_dep  INT;
    v_h    INT;
    v_buy  INT;
    v_split INT;
    v_split2 INT;
    v_sell INT;
    v_small INT;
    v_id   INT;
    v_r    JSONB;
    v_x    RECORD;
    v_b    JSONB;
BEGIN
    v_set := (finance.fn_create_account('{"name":"__t_cu_set__","account_type":"cash","currency":"EUR","bank":"Musterbank"}'::jsonb)->>'account_id')::int;
    v_dep := (finance.fn_create_account(jsonb_build_object('name', '__t_cu_dep__', 'account_type', 'stocks_depot',
                 'currency', 'EUR', 'settlement_id', v_set))->>'account_id')::int;
    v_b := jsonb_build_object('depot_id', v_dep, 'settlement_id', v_set, 'isin', 'DE000TESTAA1', 'symbol', 'MUSA', 'name', 'Muster AG', 'price_currency_confirmed', true);
    v_r := finance.fn_book_stock_buy(v_b || jsonb_build_object('shares', '10', 'price_per_share', '100', 'transaction_date', (T - 60)::text));
    v_h := (v_r->>'holding_id')::int; v_buy := (v_r->>'buy_tx_id')::int;
    v_split := (finance.fn_book_corporate_action(jsonb_build_object('holding_id', v_h, 'kind', 'split', 'ratio_new', '10', 'ratio_old', '1', 'action_date', (T - 40)::text))->>'transaction_id')::int;
    v_small := (finance.fn_book_stock_sell(jsonb_build_object('settlement_id', v_set, 'holding_id', v_h, 'shares', '5', 'price_per_share', '12',
                 'price_currency_confirmed', true, 'transaction_date', (T - 30)::text))->>'sell_tx_id')::int;
    v_sell := (finance.fn_book_stock_sell(jsonb_build_object('settlement_id', v_set, 'holding_id', v_h, 'shares', '50', 'price_per_share', '12',
                 'price_currency_confirmed', true, 'transaction_date', (T - 20)::text))->>'sell_tx_id')::int;
    v_split2 := (finance.fn_book_corporate_action(jsonb_build_object('holding_id', v_h, 'kind', 'split', 'ratio_new', '2', 'ratio_old', '1', 'action_date', (T - 10)::text))->>'transaction_id')::int;

    -- CU1 Kauf davor: Kette = Split 2, der grosse Verkauf (ohne Splits nicht gedeckt), Split 1; der kleine Verkauf bleibt
    v_r := finance.fn_book_stock_buy(v_b || jsonb_build_object('shares', '1', 'price_per_share', '100', 'transaction_date', (T - 50)::text));
    IF v_r->>'code' IS DISTINCT FROM 'corporate_action_after' OR v_r->'transaction_ids' <> jsonb_build_array(v_split2, v_sell, v_split)
       OR v_r->>'reason' NOT LIKE '%' || v_split2 || '%' || v_sell || '%' || v_split || '%' THEN
        RAISE EXCEPTION 'FAIL [CU1 Kauf davor]: % (% % % %)', v_r, v_split2, v_sell, v_split, v_small; END IF;
    -- CU2 Verkauf, Ertrag und Storno davor ebenso; am Tag selbst und danach frei
    v_r := finance.fn_book_stock_sell(jsonb_build_object('settlement_id', v_set, 'holding_id', v_h, 'shares', '1', 'price_per_share', '100',
               'price_currency_confirmed', true, 'transaction_date', (T - 50)::text));
    IF v_r->>'code' IS DISTINCT FROM 'corporate_action_after' THEN RAISE EXCEPTION 'FAIL [CU2 Verkauf davor]: %', v_r; END IF;
    v_r := finance.fn_book_reward(v_dep, v_set, 'DE000TESTAA1', 'MUSA', 'Muster AG', 1, T - 50);
    IF v_r->>'code' IS DISTINCT FROM 'corporate_action_after' THEN RAISE EXCEPTION 'FAIL [CU2 Ertrag davor]: %', v_r; END IF;
    v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_buy));
    IF v_r->>'code' IS DISTINCT FROM 'corporate_action_after' THEN RAISE EXCEPTION 'FAIL [CU2 Storno davor]: %', v_r; END IF;
    v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_split));
    IF v_r->>'code' IS DISTINCT FROM 'corporate_action_after' OR v_r->'transaction_ids'->0 <> to_jsonb(v_split2) THEN
        RAISE EXCEPTION 'FAIL [CU2 Storno Split 1 vor Split 2]: %', v_r; END IF;
    SELECT shares INTO v_x FROM finance.depot_holdings WHERE id = v_h;
    IF v_x.shares <> 90 THEN RAISE EXCEPTION 'FAIL [CU2 Bestand unveraendert]: %', v_x; END IF;

    -- CU3 der genannte Rueckweg geht auf: jede Id der Reihe nach, dann der Kauf, dann der Split neu
    FOR v_id IN SELECT (x)::int FROM jsonb_array_elements_text(finance.fn_corporate_action_guard(v_h, T - 50)->'transaction_ids') x LOOP
        v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_id));
        IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [CU3 Rueckweg %]: %', v_id, v_r; END IF;
    END LOOP;
    v_r := finance.fn_book_stock_buy(v_b || jsonb_build_object('shares', '1', 'price_per_share', '100', 'transaction_date', (T - 50)::text));
    IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [CU3 Kauf]: %', v_r; END IF;
    v_r := finance.fn_book_corporate_action(jsonb_build_object('holding_id', v_h, 'kind', 'split', 'ratio_new', '10', 'ratio_old', '1', 'action_date', (T - 40)::text));
    IF (v_r->>'shares_after')::numeric <> 105 THEN RAISE EXCEPTION 'FAIL [CU3 Split neu]: %', v_r; END IF;

    -- CU4 Dividende (ohne Stuecke) vor dem Split ist frei
    v_r := finance.fn_book_dividend(jsonb_build_object('account_id', v_set, 'holding_id', v_h, 'amount', 5, 'transaction_date', (T - 50)::text, 'description', 'Dividende'));
    IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [CU4 Dividende]: %', v_r; END IF;
    v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', (SELECT max(id) FROM finance.transactions WHERE holding_id = v_h AND category::text = 'dividend')));
    IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [CU4 Dividende Storno]: %', v_r; END IF;

    -- CU5 Uebernahme vor dem Split nicht mehr tauschen
    v_r := finance.fn_book_stock_buy(jsonb_build_object('depot_id', v_dep, 'settlement_id', v_set, 'isin', 'DE000TESTBB9', 'symbol', 'MUSB', 'name', 'Muster Bau AG',
               'price_currency_confirmed', true, 'shares', '4', 'price_per_share', '50', 'existing_position', true, 'transaction_date', (T - 30)::text));
    PERFORM finance.fn_book_corporate_action(jsonb_build_object('holding_id', (v_r->>'holding_id')::int, 'kind', 'split', 'ratio_new', '2', 'ratio_old', '1', 'action_date', (T - 5)::text));
    v_r := finance.fn_replace_holding_lots(jsonb_build_object('depot_name', '__t_cu_dep__', 'position', 'MUSB',
               'lots', jsonb_build_array(jsonb_build_object('date', (T - 35)::text, 'shares', 4, 'price_per_share', 40))));
    IF v_r->>'code' IS DISTINCT FROM 'corporate_action_after' THEN RAISE EXCEPTION 'FAIL [CU5 Lots]: %', v_r; END IF;
    RAISE NOTICE 'PASS [CU1-CU5]';
END $$;
ROLLBACK;
