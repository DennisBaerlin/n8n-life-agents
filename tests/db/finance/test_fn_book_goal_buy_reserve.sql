-- ============================================================
-- test_fn_book_goal_buy_reserve -- Reserve-Zeilen eines Sparplan-Kaufs: anlegen (fn_book_goal_buy_reserve) und zuruecknehmen
--   (fn_void_goal_reserve). Buchen und Stornieren als Ganzes: test_fn_book_stock_buy, test_fn_void_transaction. Werte erfunden.
-- ============================================================
BEGIN;
DO $$
DECLARE
    T       DATE := core.fn_today();
    v       JSONB;
    v_cash  INT;
    v_depot INT;
    v_pot   INT;
    v_goal  INT;
    v_rp    INT;
    v_hold  INT;
    v_tx    INT;
    v_n     INT;
    v_list  TEXT;
BEGIN
    v_cash := (finance.fn_create_account('{"name":"__gr_cash__","account_type":"cash","currency":"EUR"}')->>'account_id')::int;
    v_pot := (finance.fn_create_account('{"name":"__gr_pot__","account_type":"cash","currency":"EUR"}')->>'account_id')::int;
    v_depot := (finance.fn_create_account(jsonb_build_object('name', '__gr_depot__', 'account_type', 'stocks_depot', 'currency', 'EUR',
                   'settlement_id', v_cash))->>'account_id')::int;
    v := finance.fn_create_savings_plan(jsonb_build_object('name', '__gr_plan__', 'depot_name', '__gr_depot__', 'isin', 'IE00TESTULM1',
             'symbol', 'ULM', 'security_name', 'Ulmen ETF', 'amount', 100, 'schedule_interval', 1, 'schedule_unit', 'month',
             'first_payment_date', (T + 3)::text));
    IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Sparplan: %', v; END IF;
    v_rp := (v->>'recurring_payment_id')::int;
    INSERT INTO finance.depot_holdings (account_id, isin, symbol, name, currency)
    VALUES (v_depot, 'IE00TESTULM1', 'ULM', 'Ulmen ETF', 'EUR') RETURNING id INTO v_hold;
    INSERT INTO finance.transactions (account_id, amount, transaction_date, category, holding_id, shares, order_fee,
                                      recurring_payment_id, recurring_due_date)
    VALUES (v_cash, -100, T, 'buy', v_hold, 1, 0, v_rp, T + 3) RETURNING id INTO v_tx;

    -- ohne Sparziel: keine Zeile
    PERFORM finance.fn_book_goal_buy_reserve(v_tx);
    SELECT count(*) INTO v_n FROM finance.savings_goal_reserve_entries WHERE source_tx_id = v_tx;
    IF v_n <> 0 THEN RAISE EXCEPTION 'FAIL [G1 ohne Sparziel]: % Zeilen', v_n; END IF;

    -- 30 Euro Ziel-Geld liegen schon auf dem Verrechnungskonto: umgeschichtet, der Rest ist frisch
    v := finance.fn_create_savings_goal(jsonb_build_object('name', '__gr_goal__', 'target_amount', 5000, 'target_date', (T + 4000)::text,
             'reserve_account_id', v_pot, 'account_id', v_cash, 'schedule_day_of_month', 1, 'first_payment_date', (T + 5)::text));
    IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Sparziel: %', v; END IF;
    v_goal := (v->>'goal_id')::int;
    v := finance.fn_set_savings_goal(jsonb_build_object('goal_id', v_goal, 'link_savings_plan_name', '__gr_plan__'));
    IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Verknuepfung: %', v; END IF;
    INSERT INTO finance.transactions (account_id, amount, transaction_date, category, savings_goal_id) VALUES (v_cash, 30, T, 'other', v_goal);
    PERFORM finance.fn_book_goal_buy_reserve(v_tx);
    SELECT string_agg(e.account_id || ' ' || trim_scale(e.delta_native) || ' ' || e.kind, ', ' ORDER BY e.id) INTO v_list
    FROM finance.savings_goal_reserve_entries e WHERE e.source_tx_id = v_tx AND e.value_date = T AND e.savings_goal_id = v_goal;
    IF v_list IS DISTINCT FROM v_depot || ' 100 sparplan_buy, ' || v_cash || ' -30 sparplan_buy' THEN
        RAISE EXCEPTION 'FAIL [G2 Reserve-Zeilen]: %', v_list; END IF;
    RAISE NOTICE 'PASS [G1-G2 anlegen]';

    -- zuruecknehmen: Gegenzeilen, das zweite Mal passiert nichts mehr
    v := finance.fn_void_goal_reserve(ARRAY[v_tx]);
    IF v IS NOT NULL OR finance.fn_void_goal_reserve(ARRAY[v_tx]) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [G3 Rueckgabe]: %', v; END IF;
    SELECT count(*) INTO v_n FROM finance.savings_goal_reserve_entries WHERE savings_goal_id = v_goal AND kind = 'void';
    IF v_n <> 2 OR (SELECT current_amount FROM finance.savings_goal_progress WHERE id = v_goal) IS DISTINCT FROM 30 THEN
        RAISE EXCEPTION 'FAIL [G3 Gegenzeilen]: % Zeilen', v_n; END IF;

    -- schon freigegebene Reserve: abgelehnt, ohne Write
    PERFORM finance.fn_book_goal_buy_reserve(v_tx);
    INSERT INTO finance.savings_goal_reserve_entries (savings_goal_id, account_id, delta_native, currency, value_date, kind)
    VALUES (v_goal, v_depot, -100, 'EUR', T, 'manual');
    v := finance.fn_void_goal_reserve(ARRAY[v_tx]);
    SELECT count(*) INTO v_n FROM finance.savings_goal_reserve_entries WHERE source_tx_id = v_tx;
    IF (v->>'ok')::boolean IS DISTINCT FROM false OR (v->>'savings_goal_id')::int IS DISTINCT FROM v_goal OR v_n <> 2 THEN
        RAISE EXCEPTION 'FAIL [G4 freigegebene Reserve]: % % Zeilen', v, v_n; END IF;
    RAISE NOTICE 'PASS [G3-G4 zuruecknehmen]';
END $$;
ROLLBACK;
