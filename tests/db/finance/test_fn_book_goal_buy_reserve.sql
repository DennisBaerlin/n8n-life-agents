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

    -- Depot in Fremdwaehrung: die Zuordnung dort zaehlt in EUR, also nennt der Grund den EUR-Betrag; damit gelingt die Ruecknahme
    INSERT INTO finance.currencies (code, minor_unit) VALUES ('USD', 2) ON CONFLICT (code) DO NOTHING;
    DELETE FROM finance.fx_rates WHERE quote_currency = 'USD';
    INSERT INTO finance.fx_rates (base_currency, quote_currency, rate, as_of) VALUES ('EUR', 'USD', 1.25, T);
    v_depot := (finance.fn_create_account(jsonb_build_object('name', '__gr_usd__', 'account_type', 'stocks_depot', 'currency', 'USD',
                   'settlement_id', finance.fn_create_account('{"name":"__gr_usd_cash__","account_type":"cash","currency":"USD"}'::jsonb)->'account_id'))->>'account_id')::int;
    INSERT INTO finance.savings_goal_reserve_entries (savings_goal_id, account_id, delta_native, currency, value_date, source_tx_id, kind)
    VALUES (v_goal, v_depot, 100, 'USD', T, v_tx, 'sparplan_buy');
    v := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_goal, 'account_id', v_depot, 'amount', 5));
    IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP [G5]: %', v; END IF;
    UPDATE finance.savings_goal_reserve_entries SET source_tx_id = NULL WHERE source_tx_id = v_tx AND account_id <> v_depot;
    v := finance.fn_void_goal_reserve(ARRAY[v_tx]);
    IF v->>'reason' IS NULL OR v->>'reason' NOT LIKE '%Restore the reserve of "__gr_goal__" on "%__gr_usd__" to 80.00 EUR%' THEN RAISE EXCEPTION 'FAIL [G5 Depot in USD]: %', v; END IF;
    v := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_goal, 'account_id', v_depot, 'amount', 80));
    IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [G5 genannter Betrag]: %', v; END IF;
    v := finance.fn_void_goal_reserve(ARRAY[v_tx]);
    IF v IS NOT NULL OR (SELECT share_eur FROM finance.savings_goal_account_share WHERE goal_id = v_goal AND account_id = v_depot) IS DISTINCT FROM 0 THEN
        RAISE EXCEPTION 'FAIL [G5 mit dem genannten Betrag]: %', v; END IF;
    RAISE NOTICE 'PASS [G5 Depot in Fremdwaehrung]';

    -- Topf in Fremdwaehrung: geprueft und genannt wird in seiner Waehrung. Zwischen Einzahlen, Freigeben und Zuordnen hat sich der Kurs
    -- geaendert, der EUR-Wert der Buchungen geht also nicht auf (G6); in EUR reichte es noch, in USD nicht mehr (G7)
    INSERT INTO finance.fx_rates (base_currency, quote_currency, rate, as_of) VALUES ('EUR', 'USD', 1.0, T - 10), ('EUR', 'USD', 0.8, T - 5);
    FOR v_n IN 6 .. 7 LOOP
        v_cash := (finance.fn_create_account(jsonb_build_object('name', '__gr_usd_pot' || v_n, 'account_type', 'cash', 'currency', 'USD'))->>'account_id')::int;
        INSERT INTO finance.transactions (account_id, amount, transaction_date, category, savings_goal_id)
        VALUES (v_cash, 100, CASE v_n WHEN 6 THEN T - 10 ELSE T END, 'other', v_goal) RETURNING id INTO v_tx;
        IF v_n = 6 THEN
            INSERT INTO finance.savings_goal_reserve_entries (savings_goal_id, account_id, delta_native, currency, value_date, kind) VALUES (v_goal, v_cash, -100, 'USD', T - 5, 'manual');
        ELSE
            INSERT INTO finance.savings_goal_reserve_entries (savings_goal_id, account_id, delta_native, currency, value_date, kind)
            VALUES (v_goal, v_cash, 60, 'USD', T - 5, 'manual'), (v_goal, v_cash, -90, 'USD', T, 'manual');
        END IF;
        v := finance.fn_void_goal_reserve(ARRAY[v_tx]);
        IF v->>'reason' IS NULL OR v->>'reason' NOT LIKE '%Restore the reserve of "__gr_goal__" on "%__gr_usd_pot' || v_n || '" to 100.00 USD%'
           OR v->>'reason' NOT LIKE '%negative (-' || (CASE v_n WHEN 6 THEN 100 ELSE 30 END) || '.00 USD)%' THEN
            RAISE EXCEPTION 'FAIL [G% Topf in USD]: %', v_n, v; END IF;
        v := finance.fn_book_savings_reservation(jsonb_build_object('savings_goal_id', v_goal, 'account_id', v_cash, 'amount', 100));
        IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [G% genannter Betrag]: %', v_n, v; END IF;
        v := finance.fn_void_goal_reserve(ARRAY[v_tx]);
        IF v IS NOT NULL THEN RAISE EXCEPTION 'FAIL [G% mit dem genannten Betrag]: %', v_n, v; END IF;
    END LOOP;
    RAISE NOTICE 'PASS [G6-G7 Topf in Fremdwaehrung]';
END $$;
ROLLBACK;
