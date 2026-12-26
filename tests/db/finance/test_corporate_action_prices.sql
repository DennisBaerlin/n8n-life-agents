-- ============================================================
-- test_corporate_action_prices -- Kurs nach einem Split (fn_holding_prices) in allen Lesern
--   Der Kurs von davor zaehlt nicht mehr fuer die Position ("Kurs folgt"), die Summen tragen den letzten Wert weiter; ein Kurs vom
--   Split-Tag zaehlt nicht, einer vom Tag danach schon; nach finance.split_price_wait_days fehlt der Kurs.
--   Um den Split-Tag entscheidet die Hoehe des Kurses, nicht der Tag allein (CP7); ein zweites Depot mit derselben Aktie, in dem der
--   Split fehlt, zeigt keinen Kurs der neuen Stuecke (CP8); ein Depot, das er nicht trifft, bleibt unberuehrt, und aus "Kurs folgt" fuehrt
--   in jedem Depot ein Weg heraus (CP9). Werte erfunden.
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
    v_tx := (finance.fn_book_corporate_action(jsonb_build_object('holding_id', v_h, 'kind', 'split', 'ratio_new', '10', 'ratio_old', '1', 'action_date', (T - 8)::text))->>'transaction_id')::int;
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

-- ein Depot mit 10 Stueck zu 100, Kurse und Split 10:1 (oder p_neu : p_alt) am Tag p_split; Ergebnis: Status und Wert fuer Summen
CREATE FUNCTION pg_temp.lage(p_split date, p_kurse jsonb, p_neu text DEFAULT '10', p_alt text DEFAULT '1', p_am date DEFAULT core.fn_today()) RETURNS text LANGUAGE plpgsql AS $$
DECLARE T date := core.fn_today(); v_set int; v_dep int; v_h int; v_r text; k jsonb;
BEGIN
    v_set := (finance.fn_create_account('{"name":"__t_lg_set__","account_type":"cash","currency":"EUR","bank":"Musterbank"}'::jsonb)->>'account_id')::int;
    v_dep := (finance.fn_create_account(jsonb_build_object('name', '__t_lg_dep__', 'account_type', 'stocks_depot', 'currency', 'EUR', 'settlement_id', v_set))->>'account_id')::int;
    v_h := (finance.fn_book_stock_buy(jsonb_build_object('depot_id', v_dep, 'settlement_id', v_set, 'isin', 'DE000TESTAA1', 'symbol', 'TLGA', 'name', 'Muster AG',
               'shares', '10', 'price_per_share', '100', 'price_currency_confirmed', true, 'transaction_date', (T - 100)::text))->>'holding_id')::int;
    FOR k IN SELECT e FROM jsonb_array_elements(p_kurse) e LOOP   -- [Tage vor heute, Kurs, gehandelt vor so vielen Tagen]
        INSERT INTO finance.market_prices (symbol, price, currency, as_of, source, traded_on)
        VALUES ('TLGA', (k->>1)::numeric, 'EUR', T - (k->>0)::int, 'yahoo', T - (k->>2)::int);
    END LOOP;
    PERFORM finance.fn_book_corporate_action(jsonb_build_object('holding_id', v_h, 'kind', 'split', 'ratio_new', p_neu, 'ratio_old', p_alt, 'action_date', p_split::text));
    SELECT x.status || ' ' || COALESCE(trim_scale(x.price)::text, '-') || ' ' || COALESCE(trim_scale(x.sum_price)::text, '-') INTO v_r
    FROM finance.fn_holding_prices(p_am) x WHERE x.holding_id = v_h;
    RAISE EXCEPTION USING ERRCODE = 'LG001', MESSAGE = v_r;
EXCEPTION WHEN SQLSTATE 'LG001' THEN RETURN SQLERRM;
END $$;
DO $$
DECLARE T date := core.fn_today(); c record;
BEGIN
    FOR c IN SELECT * FROM (VALUES
        ('a Tag Freitag, Handel ab Montag, Abruf Samstag: noch der alte Kurs', pg_temp.lage(T - 1, '[[20,100,20],[0,100,2]]'), 'pending - 10'),
        ('a ohne Handelstag: die Hoehe entscheidet', pg_temp.lage(T - 1, '[[20,100,null],[0,100,null]]'), 'pending - 10'),
        ('b die Bank bucht zwei Tage nach dem ersten Handel', pg_temp.lage(T - 1, '[[20,121,20],[2,12.1,2]]'), 'ok 12.1 12.1'),
        ('b ohne Kurs von lange davor: der Sprung zeigt es', pg_temp.lage(T - 1, '[[4,121,4],[2,12.1,2]]'), 'ok 12.1 12.1'),
        ('c 21:20 ist vom Kurs her nicht zu sehen', pg_temp.lage(T - 2, '[[20,100,20],[0,96,0]]', '21', '20'), 'pending - 95.23809524'),
        ('c nach der Frist zaehlt der Tag', pg_temp.lage(T - 8, '[[20,100,20],[5,96,5]]', '21', '20'), 'ok 96 96'),
        ('d kein Vorkurs: nie ok, die Summe nach dem Einstand', pg_temp.lage(T - 2, '[[0,12.1,0]]'), 'pending - 12.1'),
        ('d kein Vorkurs, alter Kurs', pg_temp.lage(T - 2, '[[0,121,0]]'), 'pending - 12.1'),
        ('d nach der Frist', pg_temp.lage(T - 8, '[[0,12.1,0]]'), 'ok 12.1 12.1'),
        ('e eingefrorener Kurs: taeglich geholt, vor dem Split gehandelt', pg_temp.lage(T - 20, '[[25,100,25],[0,100,22]]'), 'missing - 10'),
        ('e2 3:2, der alte Kurs faellt kurz davor um 30 %: offen', pg_temp.lage(T - 1, '[[20,100,20],[2,70,2]]', '3', '2'), 'pending - 70'),
        ('e2 3:2, ein eindeutig neuer Kurs', pg_temp.lage(T - 1, '[[20,100,20],[0,66.5,0]]', '3', '2'), 'ok 66.5 66.5'),
        ('f Zusammenlegung', pg_temp.lage(T - 1, '[[20,2,20],[0,2,2]]', '1', '10'), 'pending - 20'),
        ('g Stichtag vor dem Split: alte Stuecke, alter Kurs', pg_temp.lage(T - 1, '[[20,100,20],[2,100,2],[0,10,0]]', '10', '1', T - 2), 'ok 100 100')) AS x(was, ist, soll)
    LOOP
        IF c.ist IS DISTINCT FROM c.soll THEN RAISE EXCEPTION 'FAIL [CP7 %]: soll %, ist %', c.was, c.soll, c.ist; END IF;
    END LOOP;
    RAISE NOTICE 'PASS [CP7]';
END $$;

-- ---------- CP8 dieselbe Aktie in zwei Depots, der Split nur in einem ----------
DO $$
DECLARE T date := core.fn_today(); v_set int; v_a int; v_b int; v_ha int; v_hb int; v jsonb; v_r text;
BEGIN
    v_set := (finance.fn_create_account('{"name":"__t_zd_set__","account_type":"cash","currency":"EUR","bank":"Musterbank"}'::jsonb)->>'account_id')::int;
    v_a := (finance.fn_create_account(jsonb_build_object('name', '__t_zd_a__', 'account_type', 'stocks_depot', 'currency', 'EUR', 'settlement_id', v_set))->>'account_id')::int;
    v_b := (finance.fn_create_account(jsonb_build_object('name', '__t_zd_b__', 'account_type', 'stocks_depot', 'currency', 'EUR', 'settlement_id', v_set))->>'account_id')::int;
    v_ha := (finance.fn_book_stock_buy(jsonb_build_object('depot_id', v_a, 'settlement_id', v_set, 'isin', 'DE000TESTAA1', 'symbol', 'TZDA', 'name', 'Muster AG', 'shares', '10',
                'price_per_share', '100', 'price_currency_confirmed', true, 'transaction_date', (T - 100)::text))->>'holding_id')::int;
    v_hb := (finance.fn_book_stock_buy(jsonb_build_object('depot_id', v_b, 'settlement_id', v_set, 'isin', 'DE000TESTAA1', 'symbol', 'TZDA', 'name', 'Muster AG', 'shares', '10',
                'price_per_share', '100', 'price_currency_confirmed', true, 'transaction_date', (T - 100)::text))->>'holding_id')::int;
    UPDATE finance.transactions SET created_at = now() - interval '90 days' WHERE holding_id IN (v_ha, v_hb);
    INSERT INTO finance.market_prices (symbol, price, currency, as_of, source) VALUES ('TZDA', 121, 'EUR', T - 20, 'yahoo'), ('TZDA', 12.1, 'EUR', T, 'yahoo');
    v := finance.fn_book_corporate_action(jsonb_build_object('holding_id', v_ha, 'kind', 'split', 'ratio_new', '10', 'ratio_old', '1', 'action_date', (T - 2)::text));
    IF v->'other_depots'->0->>'holding_id' <> v_hb::text OR NOT v->'card_lines' @> '[{"value":"finance.note.corporate_other_depots"}]' THEN
        RAISE EXCEPTION 'FAIL [CP8 Karte]: %', v; END IF;
    SELECT string_agg(x.status || ' ' || COALESCE(trim_scale(x.price)::text, '-') || ' ' || trim_scale(x.sum_price), ', ' ORDER BY x.holding_id) INTO v_r
    FROM finance.fn_holding_prices() x WHERE x.holding_id IN (v_ha, v_hb);
    IF v_r IS DISTINCT FROM 'ok 12.1 12.1, pending - 121' THEN RAISE EXCEPTION 'FAIL [CP8 nur eines gebucht]: %', v_r; END IF;
    v := finance.fn_book_corporate_action(jsonb_build_object('holding_id', v_hb, 'kind', 'split', 'ratio_new', '10', 'ratio_old', '1', 'action_date', (T - 1)::text));
    IF jsonb_array_length(v->'other_depots') <> 0 THEN RAISE EXCEPTION 'FAIL [CP8 zweites Depot nennt das erste]: %', v; END IF;
    SELECT string_agg(x.status || ' ' || trim_scale(x.price), ', ' ORDER BY x.holding_id) INTO v_r FROM finance.fn_holding_prices() x WHERE x.holding_id IN (v_ha, v_hb);
    IF v_r IS DISTINCT FROM 'ok 12.1, ok 12.1' THEN RAISE EXCEPTION 'FAIL [CP8 beide gebucht]: %', v_r; END IF;
    RAISE NOTICE 'PASS [CP8]';
END $$;

-- ---------- CP9 wen der Split eines anderen Depots trifft, und der Weg heraus ----------
CREATE FUNCTION pg_temp.depot(p_name text) RETURNS int LANGUAGE plpgsql AS $$
DECLARE v_set int := (SELECT id FROM finance.accounts WHERE name = '__t_z9_set__');
BEGIN
    IF v_set IS NULL THEN v_set := (finance.fn_create_account('{"name":"__t_z9_set__","account_type":"cash","currency":"EUR","bank":"Musterbank"}'::jsonb)->>'account_id')::int; END IF;
    RETURN (finance.fn_create_account(jsonb_build_object('name', '__t_z9_' || p_name || '__', 'account_type', 'stocks_depot', 'currency', 'EUR', 'settlement_id', v_set))->>'account_id')::int;
END $$;
-- Kauf (Stueck > 0) oder Verkauf vor p_vor Tagen, am selben Tag eingetragen
CREATE FUNCTION pg_temp.handel(p_dep int, p_vor int, p_stk numeric, p_kurs numeric, p_isin text, p_symbol text) RETURNS int LANGUAGE plpgsql AS $$
DECLARE v jsonb; v_h int := (SELECT id FROM finance.depot_holdings WHERE account_id = p_dep AND isin = p_isin);
BEGIN
    v := jsonb_build_object('settlement_id', (SELECT settlement_account_id FROM finance.accounts WHERE id = p_dep), 'symbol', p_symbol, 'shares', abs(p_stk)::text, 'price_per_share', p_kurs::text,
             'price_currency_confirmed', true, 'transaction_date', (core.fn_today() - p_vor)::text);
    v := CASE WHEN p_stk > 0 THEN finance.fn_book_stock_buy(v || jsonb_build_object('depot_id', p_dep, 'isin', p_isin, 'name', 'Muster AG')) ELSE finance.fn_book_stock_sell(v || jsonb_build_object('holding_id', v_h)) END;
    IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP [CP9]: %', v; END IF;
    v_h := (SELECT id FROM finance.depot_holdings WHERE account_id = p_dep AND isin = p_isin);
    UPDATE finance.transactions SET created_at = transaction_date + time '12:00' WHERE holding_id = v_h AND category::text <> 'corporate_action';
    RETURN v_h;
END $$;
CREATE FUNCTION pg_temp.massnahme(p_h int, p_vor int, p jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v jsonb := finance.fn_book_corporate_action(p || jsonb_build_object('holding_id', p_h, 'action_date', (core.fn_today() - p_vor)::text));
BEGIN
    IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP [CP9]: %', v; END IF;
    RETURN v;
END $$;
CREATE FUNCTION pg_temp.kurs(p_h int, p_was text, p_soll text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v text := (SELECT x.status || ' ' || COALESCE(trim_scale(x.price)::text, '-') || ' ' || COALESCE(trim_scale(x.sum_price * h.shares)::text, '-')
                   FROM finance.fn_holding_prices() x JOIN finance.depot_holdings h ON h.id = x.holding_id WHERE h.id = p_h);
BEGIN
    IF v IS DISTINCT FROM p_soll THEN RAISE EXCEPTION 'FAIL [CP9 %]: soll %, ist %', p_was, p_soll, v; END IF;
END $$;
DO $$
DECLARE T date := core.fn_today(); a int; b int; c int; d int; e int; v jsonb; g jsonb; v_10 jsonb := '{"kind":"split","ratio_new":"10","ratio_old":"1"}';
BEGIN
    INSERT INTO finance.market_prices (symbol, price, currency, as_of, source) VALUES ('TZ9O', 121, 'EUR', T - 70, 'yahoo'), ('TZ9O', 12, 'EUR', T, 'yahoo'), ('TZ9N', 12, 'EUR', T, 'yahoo');
    a := pg_temp.handel(pg_temp.depot('a'), 200, 10, 100, 'DE000TESTCC1', 'TZ9O');
    -- b: vor dem Split leer, danach neu gekauft; c: danach alles verkauft und neu gekauft; d: mit Stuecken von davor; e: haelt schon das neue Papier
    b := pg_temp.handel(pg_temp.depot('b'), 200, 10, 100, 'DE000TESTCC1', 'TZ9O'); PERFORM pg_temp.handel((SELECT account_id FROM finance.depot_holdings WHERE id = b), 150, -10, 100, 'DE000TESTCC1', 'TZ9O');
    PERFORM pg_temp.handel((SELECT account_id FROM finance.depot_holdings WHERE id = b), 30, 20, 12, 'DE000TESTCC1', 'TZ9O');
    c := pg_temp.handel(pg_temp.depot('c'), 200, 10, 100, 'DE000TESTCC1', 'TZ9O'); PERFORM pg_temp.handel((SELECT account_id FROM finance.depot_holdings WHERE id = c), 40, -10, 100, 'DE000TESTCC1', 'TZ9O');
    PERFORM pg_temp.handel((SELECT account_id FROM finance.depot_holdings WHERE id = c), 30, 20, 12, 'DE000TESTCC1', 'TZ9O');
    d := pg_temp.handel(pg_temp.depot('d'), 200, 10, 100, 'DE000TESTCC1', 'TZ9O');
    e := pg_temp.handel(pg_temp.depot('e'), 200, 20, 12, 'DE000TESTCC2', 'TZ9N');
    v := pg_temp.massnahme(a, 60, v_10);
    IF (SELECT string_agg(x->>'holding_id', ' ') FROM jsonb_array_elements(v->'other_depots') x) IS DISTINCT FROM d::text THEN RAISE EXCEPTION 'FAIL [CP9 Karte]: soll %, ist %', d, v->'other_depots'; END IF;
    PERFORM pg_temp.kurs(a, 'a gebucht', 'ok 12 1200'); PERFORM pg_temp.kurs(b, 'b davor leer', 'ok 12 240'); PERFORM pg_temp.kurs(c, 'c danach neu gekauft', 'ok 12 240');
    PERFORM pg_temp.kurs(d, 'd nach der Frist', 'missing - 1210');

    -- d: gemeldet mit dem wahren Grund; ein Kurs von Hand hilft nicht und wird abgelehnt; der genannte Weg fuehrt heraus
    g := (SELECT x FROM jsonb_array_elements(finance.fn_price_gaps()->'gaps') x WHERE (x->>'holding_id')::int = d);
    IF (g->'split_missing'->>'date')::date IS DISTINCT FROM T - 60 OR g->'split_missing'->>'depot' NOT LIKE '%__t_z9_a__' THEN RAISE EXCEPTION 'FAIL [CP9 Luecke]: %', g; END IF;
    v := finance.fn_set_holding(jsonb_build_object('holding_id', d, 'price', '12.2'));
    IF v->>'code' IS DISTINCT FROM 'split_missing' OR v->>'reason' NOT LIKE '%__t_z9_a__%' THEN RAISE EXCEPTION 'FAIL [CP9 Hand-Kurs]: %', v; END IF;

    -- danach bekommt a eine neue ISIN: e haelt das Papier schon und ist nicht betroffen, d findet den Split weiter
    v := pg_temp.massnahme(a, 5, '{"kind":"isin_change","new_isin":"DE000TESTCC2","new_symbol":"TZ9N"}');
    IF (SELECT string_agg(x->>'holding_id', ' ') FROM jsonb_array_elements(v->'other_depots') x) IS DISTINCT FROM concat_ws(' ', b, c, d) THEN RAISE EXCEPTION 'FAIL [CP9 Kennung]: %', v->'other_depots'; END IF;
    PERFORM pg_temp.kurs(e, 'e neues Papier schon da', 'ok 12 240'); PERFORM pg_temp.kurs(d, 'd nach dem Kennungswechsel', 'missing - 1210');
    PERFORM pg_temp.massnahme(d, 60, v_10);
    PERFORM pg_temp.kurs(d, 'd am Ziel', 'ok 12 1200');
    IF EXISTS (SELECT 1 FROM jsonb_array_elements(finance.fn_price_gaps()->'gaps') x WHERE (x->>'holding_id')::int IN (a, b, c, d, e)) THEN RAISE EXCEPTION 'FAIL [CP9 Luecke zu]'; END IF;
    RAISE NOTICE 'PASS [CP9]';
END $$;

-- Umtausch 2 : 1 in ein Papier, das ein zweites Depot schon haelt
DO $$
DECLARE T date := core.fn_today(); a int; b int; v jsonb;
BEGIN
    INSERT INTO finance.market_prices (symbol, price, currency, as_of, source) VALUES ('TZ8N', 60, 'EUR', T, 'yahoo');
    a := pg_temp.handel(pg_temp.depot('f'), 100, 10, 100, 'DE000TESTDD1', 'TZ8O'); b := pg_temp.handel(pg_temp.depot('g'), 100, 4, 55, 'DE000TESTDD2', 'TZ8N');
    v := pg_temp.massnahme(a, 3, '{"kind":"isin_change","ratio_new":"2","ratio_old":"1","new_isin":"DE000TESTDD2"}');
    PERFORM pg_temp.kurs(b, 'Umtausch, neues Papier schon da', 'ok 60 240');
    IF v->'other_depots' @> jsonb_build_array(jsonb_build_object('holding_id', b)) THEN RAISE EXCEPTION 'FAIL [CP9 Umtausch-Karte]: %', v->'other_depots'; END IF;
    RAISE NOTICE 'PASS [CP9 Umtausch]';
END $$;
ROLLBACK;
