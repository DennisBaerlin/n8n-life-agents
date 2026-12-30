-- ============================================================
-- test_fn_statement_link_savings -- welcher frei eingetragene Kauf gilt als Sparplan-Ausfuehrung? Einheit der Suche
--   (fn_statement_link_savings, fn_statement_blocked_dues, fn_statement_plan_fits) und des Loesens (fn_apply_savings_links,
--   fn_release_savings_links). Durchstich mit Karte, Sparziel und Ruecknahme: test_fn_statement_trades_booked. Werte erfunden.
-- ============================================================
BEGIN;
CREATE FUNCTION pg_temp.eintrag(p_tx int[]) RETURNS jsonb LANGUAGE sql AS $$
    SELECT jsonb_agg(jsonb_build_object('kind', 'booked', 'trade', true, 'transaction_id', t.id, 'tx_date', t.transaction_date,
                                        'amount', t.amount) ORDER BY t.id)
    FROM finance.transactions t WHERE t.id = ANY(p_tx);
$$;
DO $$
DECLARE
    T       DATE := core.fn_today();
    v       JSONB;
    v_cash  INT;
    v_depot INT;
    v_rp    INT;
    v_hold  INT;
    v_a     INT;
    v_b     INT;
    v_c     INT;
    v_d     INT;
    v_ids   INT[];
BEGIN
    v_cash := (finance.fn_create_account('{"name":"__ls_cash__","account_type":"cash","currency":"EUR"}')->>'account_id')::int;
    v_depot := (finance.fn_create_account(jsonb_build_object('name', '__ls_depot__', 'account_type', 'stocks_depot', 'currency', 'EUR',
                   'settlement_id', v_cash))->>'account_id')::int;
    v := finance.fn_create_savings_plan(jsonb_build_object('name', '__ls_plan__', 'depot_name', '__ls_depot__', 'isin', 'IE00TESTULM1',
             'symbol', 'ULM', 'security_name', 'Ulmen ETF', 'amount', 100, 'schedule_interval', 1, 'schedule_unit', 'week',
             'depot_execution_days', 'none', 'first_payment_date', T::text));
    IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Sparplan: %', v; END IF;
    v_rp := (v->>'recurring_payment_id')::int;
    INSERT INTO finance.depot_holdings (account_id, isin, symbol, name, currency)
    VALUES (v_depot, 'IE00TESTULM1', 'ULM', 'Ulmen ETF', 'EUR') RETURNING id INTO v_hold;
    -- a passt genau, b passt zum selben Termin schlechter, c ist zu gross, d gehoert zum naechsten Termin (Toleranz 5 %)
    INSERT INTO finance.transactions (account_id, amount, transaction_date, category, holding_id, shares, order_fee)
    VALUES (v_cash, -100, T, 'buy', v_hold, 1, 0) RETURNING id INTO v_a;
    INSERT INTO finance.transactions (account_id, amount, transaction_date, category, holding_id, shares, order_fee)
    VALUES (v_cash, -101, T - 3, 'buy', v_hold, 1, 0) RETURNING id INTO v_b;
    INSERT INTO finance.transactions (account_id, amount, transaction_date, category, holding_id, shares, order_fee)
    VALUES (v_cash, -106, T + 7, 'buy', v_hold, 1, 0) RETURNING id INTO v_c;
    INSERT INTO finance.transactions (account_id, amount, transaction_date, category, holding_id, shares, order_fee)
    VALUES (v_cash, -105, T + 8, 'buy', v_hold, 1, 0) RETURNING id INTO v_d;

    v := finance.fn_statement_link_savings(v_cash, pg_temp.eintrag(ARRAY[v_a, v_b, v_c, v_d]), '[]', T + 8);
    IF (SELECT string_agg((e->>'transaction_id')::int - v_a || '=' || COALESCE(((e->>'due_date')::date - T)::text, '-'), ' ' ORDER BY (e->>'transaction_id')::int)
        FROM jsonb_array_elements(v) e) IS DISTINCT FROM '0=0 1=- 2=- 3=7' THEN
        RAISE EXCEPTION 'FAIL [L1 je Kauf und Termin hoechstens ein Paar]: %', v; END IF;
    IF v->0->>'plan_name' IS DISTINCT FROM '__ls_plan__' OR (v->0->>'recurring_payment_id')::int IS DISTINCT FROM v_rp THEN
        RAISE EXCEPTION 'FAIL [L1 Felder]: %', v->0; END IF;

    -- ein Termin, den eine Zeile der Datei schon belegt, ist vergeben; nichts Erfasstes bleibt nichts
    v := finance.fn_statement_link_savings(v_cash, pg_temp.eintrag(ARRAY[v_a]),
             jsonb_build_array(jsonb_build_object('recurring_payment_id', v_rp, 'due_date', T)), T + 1);
    IF v->0 ? 'link' OR finance.fn_statement_link_savings(v_cash, '[]', '[]', T) <> '[]'::jsonb THEN
        RAISE EXCEPTION 'FAIL [L2 vergebener Termin]: %', v; END IF;

    -- uebernommener Bestand ist keine Ausfuehrung
    UPDATE finance.transactions SET group_id = gen_random_uuid() WHERE id = v_a;
    INSERT INTO finance.transactions (account_id, amount, transaction_date, category, group_id)
    SELECT v_cash, 100, T, 'position_takeover', group_id FROM finance.transactions WHERE id = v_a;
    v := finance.fn_statement_link_savings(v_cash, pg_temp.eintrag(ARRAY[v_a]), '[]', T + 1);
    IF v->0 ? 'link' THEN RAISE EXCEPTION 'FAIL [L3 Uebernahme]: %', v; END IF;
    DELETE FROM finance.transactions WHERE category::text = 'position_takeover' AND account_id = v_cash;
    RAISE NOTICE 'PASS [L1-L3 suchen]';

    -- Sparziel mit Depot in anderer Waehrung: dieselbe Sperre wie beim Kauf
    INSERT INTO finance.savings_goals (name, target_amount, target_date) VALUES ('__ls_goal__', 5000, T + 4000);
    UPDATE finance.savings_plans SET savings_goal_id = (SELECT id FROM finance.savings_goals WHERE name = '__ls_goal__') WHERE recurring_payment_id = v_rp;
    INSERT INTO finance.currencies (code, minor_unit) VALUES ('USD', 2) ON CONFLICT (code) DO NOTHING;
    UPDATE finance.accounts SET currency = 'USD' WHERE id = v_depot;
    v := finance.fn_statement_link_savings(v_cash, pg_temp.eintrag(ARRAY[v_a]), '[]', T + 1);
    IF v->0 ? 'link' THEN RAISE EXCEPTION 'FAIL [L4 fremde Waehrung]: %', v; END IF;
    UPDATE finance.accounts SET currency = 'EUR' WHERE id = v_depot;

    v := finance.fn_statement_link_savings(v_cash, pg_temp.eintrag(ARRAY[v_a]), '[]', T + 1);
    v_ids := finance.fn_apply_savings_links(v);
    IF v_ids IS DISTINCT FROM ARRAY[v_a] OR (SELECT recurring_due_date FROM finance.transactions WHERE id = v_a) IS DISTINCT FROM T
       OR (SELECT sum(delta_native) FROM finance.savings_goal_reserve_entries WHERE source_tx_id = v_a) IS DISTINCT FROM 100 THEN
        RAISE EXCEPTION 'FAIL [L5 verknuepfen]: %', v_ids; END IF;
    v := finance.fn_release_savings_links(v_ids);
    IF v IS NOT NULL OR EXISTS (SELECT 1 FROM finance.transactions WHERE id = v_a AND (recurring_payment_id IS NOT NULL OR recurring_due_date IS NOT NULL))
       OR EXISTS (SELECT 1 FROM finance.savings_goal_reserve_entries WHERE source_tx_id = v_a) THEN
        RAISE EXCEPTION 'FAIL [L6 loesen]: %', v; END IF;
    RAISE NOTICE 'PASS [L4-L6 Waehrung, verknuepfen, loesen]';

    -- gesperrter Kauf aus der Datei: sein Termin gilt nicht als ausgeblieben. Ein gesperrter Verkauf desselben Papiers belegt keinen
    v := jsonb_build_object('blocked', true, 'isin', 'IE00TESTULM1', 'symbol', 'ULM', 'booking_date', T, 'amount', 100);
    IF finance.fn_statement_blocked_dues(v_cash, jsonb_build_array(v || '{"kind":"buy"}'), T)
         IS DISTINCT FROM jsonb_build_array(jsonb_build_object('recurring_payment_id', v_rp, 'due_date', T)) THEN
        RAISE EXCEPTION 'FAIL [L7 gesperrter Kauf]: %', finance.fn_statement_blocked_dues(v_cash, jsonb_build_array(v || '{"kind":"buy"}'), T); END IF;
    IF finance.fn_statement_blocked_dues(v_cash, jsonb_build_array(v || '{"kind":"sell"}'), T) <> '[]'::jsonb THEN
        RAISE EXCEPTION 'FAIL [L7 gesperrter Verkauf]'; END IF;
    RAISE NOTICE 'PASS [L7 gesperrte Zeilen]';
END $$;
-- Grenzen der Zuordnung, von Hand: 5 Tage; 5 % von 100 = 5,00; bei 20 waeren 5 % nur 1,00, dort gelten mindestens 2,00
DO $$
DECLARE
    D   DATE := DATE '2026-10-15';
    v_f RECORD;
BEGIN
    FOR v_f IN SELECT * FROM (VALUES
        ('5 Tage davor',     -5, -100.00, 100, true),  ('6 Tage davor',      -6, -100.00, 100, false),
        ('5 Tage danach',     5, -100.00, 100, true),  ('6 Tage danach',      6, -100.00, 100, false),
        ('5 % mehr',          0, -105.00, 100, true),  ('gut 5 % mehr',       0, -105.01, 100, false),
        ('5 % weniger',       0,  -95.00, 100, true),  ('gut 5 % weniger',    0,  -94.99, 100, false),
        ('klein, 2,00 mehr',  0,  -22.00,  20, true),  ('klein, 2,01 mehr',   0,  -22.01,  20, false)
        ) AS f(fall, tage, betrag, plan, soll)
    LOOP
        IF finance.fn_statement_plan_fits(D + v_f.tage, D, v_f.betrag, v_f.plan) IS DISTINCT FROM v_f.soll THEN
            RAISE EXCEPTION 'FAIL [L8 %]: soll %', v_f.fall, v_f.soll; END IF;
    END LOOP;
    RAISE NOTICE 'PASS [L8 Grenzen fuer Tag und Betrag]';
END $$;
ROLLBACK;
