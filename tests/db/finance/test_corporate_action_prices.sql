-- ============================================================
-- test_corporate_action_prices -- Kurs nach einem Split (fn_holding_prices) in allen Lesern
--   Der Kurs von davor zaehlt nicht mehr fuer die Position ("Kurs folgt"), die Summen tragen den letzten Wert weiter; ein Kurs vom
--   Split-Tag zaehlt nicht, einer vom Tag danach schon; nach finance.split_price_wait_days fehlt der Kurs. Werte erfunden.
-- ============================================================
BEGIN;
DO $$
DECLARE
    T      DATE := core.fn_today();
    v_set  INT;
    v_dep  INT;
    v_h    INT;
    v_d    INT;
    v_tx   INT;
    v_p    RECORD;
    v_o    RECORD;
    v_r    JSONB;
    v_perf JSONB;
BEGIN
    v_set := (finance.fn_create_account('{"name":"__t_cp_set__","account_type":"cash","currency":"EUR","bank":"Musterbank"}'::jsonb)->>'account_id')::int;
    v_dep := (finance.fn_create_account(jsonb_build_object('name', '__t_cp_dep__', 'account_type', 'stocks_depot',
                 'currency', 'EUR', 'settlement_id', v_set))->>'account_id')::int;
    v_h := (finance.fn_book_stock_buy(jsonb_build_object('depot_id', v_dep, 'settlement_id', v_set, 'isin', 'DE000TESTAA1', 'symbol', 'TCPA', 'name', 'Muster AG',
                 'shares', '10', 'price_per_share', '100', 'price_currency_confirmed', true, 'transaction_date', (T - 100)::text))->>'holding_id')::int;
    INSERT INTO finance.market_prices (symbol, price, currency, as_of, source) VALUES ('TCPA', 118, 'EUR', T - 3, 'yahoo'), ('TCPA', 121, 'EUR', T - 2, 'yahoo');
    v_tx := (finance.fn_book_corporate_action(jsonb_build_object('holding_id', v_h, 'kind', 'split', 'ratio_new', '10', 'ratio_old', '1', 'action_date', (T - 1)::text))->>'transaction_id')::int;

    -- CP1 Position: kein Wert, "Kurs folgt"; Summen: letzter Wert 1.210
    SELECT * INTO v_p FROM finance.fn_holding_prices() x WHERE x.holding_id = v_h;
    IF v_p.price IS NOT NULL OR v_p.status <> 'pending' OR v_p.sum_price <> 12.1 OR v_p.sum_currency <> 'EUR' THEN
        RAISE EXCEPTION 'FAIL [CP1 Helfer]: %', v_p; END IF;
    SELECT * INTO v_o FROM finance.depot_holdings_overview WHERE id = v_h;
    IF v_o.market_value_eur IS NOT NULL OR v_o.unrealized_gain_eur IS NOT NULL OR v_o.latest_price IS NOT NULL OR v_o.price_status <> 'pending' OR v_o.sum_value_eur <> 1210 THEN
        RAISE EXCEPTION 'FAIL [CP1 Uebersicht]: %', v_o; END IF;
    IF (SELECT sum(value_eur) FROM finance.networth_items WHERE bucket = 'depot' AND item_id = v_dep) <> 1210
       OR (SELECT market_value FROM finance.depot_reserve_status WHERE account_id = v_dep) <> 1210 THEN
        RAISE EXCEPTION 'FAIL [CP1 Summen]'; END IF;
    v_perf := (SELECT r FROM jsonb_array_elements(finance.fn_depot_performance('{}'::jsonb)->'rows') r WHERE (r->>'account_id')::int = v_dep);
    IF (v_perf->>'value_eur')::numeric IS DISTINCT FROM 1210 OR (v_perf->>'return_since_start_pct')::numeric IS DISTINCT FROM 21 OR (v_perf->>'price_stale')::boolean THEN
        RAISE EXCEPTION 'FAIL [CP1 Rendite]: %', v_perf; END IF;
    -- Rendite zu einem Stichtag vor dem Split: alte Stuecke, alter Kurs
    v_perf := (SELECT r FROM jsonb_array_elements(finance.fn_depot_performance(jsonb_build_object('as_of', (T - 2)::text))->'rows') r WHERE (r->>'account_id')::int = v_dep);
    IF (v_perf->>'value_eur')::numeric IS DISTINCT FROM 1210 THEN RAISE EXCEPTION 'FAIL [CP1 Rendite davor]: %', v_perf; END IF;
    IF EXISTS (SELECT 1 FROM jsonb_array_elements(finance.fn_price_gaps()->'gaps') g WHERE (g->>'holding_id')::int = v_h) THEN
        RAISE EXCEPTION 'FAIL [CP1 keine Meldung]'; END IF;

    -- CP2 Kurs vom Split-Tag zaehlt nicht (offen, zu welchen Stuecken), der von heute schon
    INSERT INTO finance.market_prices (symbol, price, currency, as_of, source) VALUES ('TCPA', 120, 'EUR', T - 1, 'yahoo');
    SELECT * INTO v_p FROM finance.fn_holding_prices() x WHERE x.holding_id = v_h;
    IF v_p.status <> 'pending' OR v_p.sum_price <> 12.1 THEN RAISE EXCEPTION 'FAIL [CP2 Split-Tag]: %', v_p; END IF;
    INSERT INTO finance.market_prices (symbol, price, currency, as_of, source) VALUES ('TCPA', 12.5, 'EUR', T, 'yahoo');
    SELECT * INTO v_o FROM finance.depot_holdings_overview WHERE id = v_h;
    IF v_o.market_value_eur <> 1250 OR v_o.sum_value_eur <> 1250 OR v_o.price_status <> 'ok' THEN RAISE EXCEPTION 'FAIL [CP2 neuer Kurs]: %', v_o; END IF;
    DELETE FROM finance.market_prices WHERE symbol = 'TCPA' AND as_of = T;

    -- CP3 am Split-Tag von Hand genannter Kurs zaehlt sofort, ohne "weit weg"-Hinweis gegen den alten
    v_r := finance.fn_set_manual_price(jsonb_build_object('holding_id', v_h, 'price', 12.2, 'price_date', (T - 1)::text));
    IF v_r->>'price_status' <> 'ok' OR v_r ? 'previous_price' OR COALESCE(v_r->'card_lines', '[]'::jsonb) <> '[]'::jsonb
       OR (SELECT price FROM finance.fn_holding_prices() x WHERE x.holding_id = v_h) <> 12.2 THEN
        RAISE EXCEPTION 'FAIL [CP3 Hand-Kurs]: %', v_r; END IF;
    DELETE FROM finance.market_prices WHERE symbol = 'TCPA' AND as_of = T - 1;

    -- CP4 Wartezeit vorbei: Kurs fehlt, wird gemeldet; die Summe traegt weiter
    PERFORM finance.fn_void_transaction(jsonb_build_object('transaction_id', v_tx));
    v_tx := (finance.fn_book_corporate_action(jsonb_build_object('holding_id', v_h, 'kind', 'split', 'ratio_new', '10', 'ratio_old', '1', 'action_date', (T - 4)::text))->>'transaction_id')::int;
    UPDATE finance.market_prices SET as_of = as_of - 10 WHERE symbol = 'TCPA';
    SELECT * INTO v_p FROM finance.fn_holding_prices() x WHERE x.holding_id = v_h;
    IF v_p.status <> 'missing' OR v_p.sum_price <> 12.1
       OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(finance.fn_price_gaps()->'gaps') g WHERE (g->>'holding_id')::int = v_h AND g->>'status' = 'missing') THEN
        RAISE EXCEPTION 'FAIL [CP4 fehlt]: %', v_p; END IF;
    UPDATE finance.market_prices SET as_of = as_of + 10 WHERE symbol = 'TCPA';

    -- CP5 Storno: der alte Kurs gilt wieder
    PERFORM finance.fn_void_transaction(jsonb_build_object('transaction_id', v_tx));
    SELECT * INTO v_o FROM finance.depot_holdings_overview WHERE id = v_h;
    IF v_o.market_value_eur <> 1210 OR v_o.price_status <> 'ok' THEN RAISE EXCEPTION 'FAIL [CP5 Storno]: %', v_o; END IF;

    -- CP6 zwei Splits: beide Verhaeltnisse; Kennungswechsel und Abspaltung lassen den Kurs gelten; Tochter mit Einstand 0 ohne Division
    PERFORM finance.fn_book_corporate_action(jsonb_build_object('holding_id', v_h, 'kind', 'split', 'ratio_new', '2', 'ratio_old', '1', 'action_date', (T - 30)::text));
    PERFORM finance.fn_book_corporate_action(jsonb_build_object('holding_id', v_h, 'kind', 'isin_change', 'new_isin', 'DE000TESTDD5', 'action_date', T::text));
    v_d := (finance.fn_book_corporate_action(jsonb_build_object('holding_id', v_h, 'kind', 'spin_off', 'new_shares', '2', 'new_name', 'Muster Tochter AG', 'new_symbol', 'TCPB', 'action_date', T::text))->>'holding_id')::int;
    IF (SELECT status FROM finance.fn_holding_prices() x WHERE x.holding_id = v_h) <> 'ok' THEN RAISE EXCEPTION 'FAIL [CP6 Kennung/Abspaltung]'; END IF;
    PERFORM finance.fn_book_corporate_action(jsonb_build_object('holding_id', v_h, 'kind', 'split', 'ratio_new', '5', 'ratio_old', '1', 'action_date', T::text));
    IF (SELECT sum_price FROM finance.fn_holding_prices() x WHERE x.holding_id = v_h) <> 24.2 THEN
        RAISE EXCEPTION 'FAIL [CP6 zweiter Split]: %', (SELECT x FROM finance.fn_holding_prices() x WHERE x.holding_id = v_h); END IF;
    UPDATE finance.market_prices SET as_of = as_of - 40 WHERE symbol = 'TCPA';
    IF (SELECT sum_price FROM finance.fn_holding_prices() x WHERE x.holding_id = v_h) <> 12.1 THEN
        RAISE EXCEPTION 'FAIL [CP6 beide Verhaeltnisse]: %', (SELECT x FROM finance.fn_holding_prices() x WHERE x.holding_id = v_h); END IF;
    INSERT INTO finance.market_prices (symbol, price, currency, as_of, source) VALUES ('TCPB', 7, 'EUR', T, 'yahoo');
    SELECT * INTO v_o FROM finance.depot_holdings_overview WHERE id = v_d;
    IF v_o.market_value_eur <> 14 OR v_o.unrealized_gain_eur <> 14 THEN RAISE EXCEPTION 'FAIL [CP6 Tochter]: %', v_o; END IF;
    PERFORM finance.fn_depot_performance('{}'::jsonb);
    RAISE NOTICE 'PASS [CP1-CP6]';
END $$;
ROLLBACK;
