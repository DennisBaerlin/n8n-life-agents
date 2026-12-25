-- ============================================================
-- test_prop_corporate_action_vs_replay -- Splits, Kaeufe, Verkaeufe, Stornos, Nachtraege und Kennungswechsel in zufaelliger Reihenfolge
--   Der Test fuehrt selbst Buch (Tabelle ev, pg_temp.book): Stuecke und bezahltes Geld je Vorgang, von vorn gerechnet, ohne eine fn
--   aus finance. Nach jedem Schritt muessen Stuecke und Einstand der Position gleich sein, und ob ein Schritt angenommen oder abgelehnt
--   wird, sagt ebenfalls das eigene Buch: abgelehnt genau dann, wenn eine spaetere Stueck-Aenderung darauf aufbaut (oder ihr Storno
--   einen Verkauf ungedeckt liesse). Abgelehnt heisst: nichts geaendert. Es bleibt immer eine Position, egal welche ihrer ISINs genannt
--   wird. Am Ende ist nach dem Storno von allem alles 0. Fester Startwert; Werte erfunden.
-- ============================================================
BEGIN;
CREATE TEMP TABLE ev (tx int PRIMARY KEY, day date, kind text, shares numeric, cost numeric, r_new numeric, r_old numeric, isin text) ON COMMIT DROP;
-- eigenes Buch: p_skip faellt weg; low = kleinster Bestand unterwegs
CREATE FUNCTION pg_temp.book(p_skip int, OUT shares numeric, OUT cost numeric, OUT low numeric) LANGUAGE plpgsql AS $$
DECLARE e RECORD; v_cut NUMERIC;
BEGIN
    shares := 0; cost := 0; low := 0;
    FOR e IN SELECT * FROM ev WHERE tx IS DISTINCT FROM p_skip ORDER BY day, CASE WHEN kind IN ('split', 'isin') THEN 0 ELSE 1 END, tx LOOP
        IF e.kind = 'buy' THEN
            IF shares = 0 THEN cost := 0; END IF;
            shares := shares + e.shares; cost := cost + e.cost;
        ELSIF e.kind = 'sell' THEN
            v_cut := CASE WHEN shares > 0 THEN cost / shares * e.shares ELSE 0 END;
            shares := shares - e.shares; cost := CASE WHEN shares > 0 THEN cost - v_cut ELSE 0 END;
        ELSIF e.kind = 'split' THEN
            shares := round(shares * e.r_new / e.r_old, 8);
        END IF;
        low := LEAST(low, shares);
    END LOOP;
END $$;
DO $$
DECLARE
    T      DATE := core.fn_today();
    v_set  INT;
    v_dep  INT;
    v_h    INT;
    v_round INT;
    v_i    INT;
    v_op   NUMERIC;
    v_day  DATE;
    v_n    NUMERIC;
    v_p    NUMERIC;
    v_new  INT;
    v_old  INT;
    v_isins TEXT[];
    v_isin TEXT;
    v_id   INT;
    v_e    RECORD;
    v_m    RECORD;
    v_x    RECORD;
    v_r    JSONB;
    v_want BOOLEAN;
    v_done INT := 0;
    v_no   INT := 0;
    v_act  INT := 0;
    v_undo INT := 0;
    v_bal  NUMERIC;
BEGIN
    PERFORM setseed(0.4711);
    v_set := (finance.fn_create_account('{"name":"__t_pc_set__","account_type":"cash","currency":"EUR","bank":"Musterbank"}'::jsonb)->>'account_id')::int;
    v_dep := (finance.fn_create_account(jsonb_build_object('name', '__t_pc_dep__', 'account_type', 'stocks_depot',
                 'currency', 'EUR', 'settlement_id', v_set))->>'account_id')::int;
    v_bal := finance.fn_get_balance(v_set);
    FOR v_round IN 1..25 LOOP
        DELETE FROM ev;
        v_h := NULL;
        FOR v_i IN 1..24 LOOP
            v_op := random();
            v_day := T - (random() * 300)::int;
            v_r := NULL; v_want := NULL;
            v_isins := ARRAY['DE' || lpad((v_round * 100)::text, 10, '0')] || ARRAY(SELECT isin FROM ev WHERE isin IS NOT NULL ORDER BY tx);   -- ohne stornierte
            IF v_op < 0.35 OR v_h IS NULL THEN                                     -- Kauf, mit irgendeiner ihrer ISINs
                v_n := round((random() * 20 + 0.1)::numeric, 3); v_p := round((random() * 90 + 5)::numeric, 2);
                v_want := NOT EXISTS (SELECT 1 FROM ev WHERE kind = 'split' AND day > v_day);
                v_r := finance.fn_book_stock_buy(jsonb_build_object('depot_id', v_dep, 'settlement_id', v_set, 'isin', v_isins[1 + floor(random() * cardinality(v_isins))::int],
                           'symbol', 'PCA' || v_round, 'name', 'Muster ' || v_round, 'shares', v_n::text, 'price_per_share', v_p::text,
                           'price_currency_confirmed', true, 'transaction_date', v_day::text));
                IF (v_r->>'ok')::boolean THEN
                    v_h := COALESCE(v_h, (v_r->>'holding_id')::int);
                    INSERT INTO ev VALUES ((v_r->>'buy_tx_id')::int, v_day, 'buy', v_n, round(v_n * v_p, 2));
                END IF;
            ELSIF v_op < 0.55 THEN                                                  -- Verkauf, nur wenn das eigene Buch ihn deckt
                SELECT * INTO v_m FROM pg_temp.book(NULL);
                CONTINUE WHEN v_m.shares < 0.01;
                v_n := round(v_m.shares * (random() * 0.6 + 0.05)::numeric, 4);
                CONTINUE WHEN v_n <= 0;
                INSERT INTO ev VALUES (2000000000, v_day, 'sell', v_n);
                SELECT * INTO v_m FROM pg_temp.book(NULL);
                DELETE FROM ev WHERE tx = 2000000000;
                CONTINUE WHEN v_m.low < 0;
                v_want := NOT EXISTS (SELECT 1 FROM ev WHERE kind = 'split' AND day > v_day);
                v_r := finance.fn_book_stock_sell(jsonb_build_object('settlement_id', v_set, 'holding_id', v_h, 'shares', v_n::text, 'price_per_share', '1000',
                           'price_currency_confirmed', true, 'transaction_date', v_day::text));
                IF (v_r->>'ok')::boolean THEN INSERT INTO ev VALUES ((v_r->>'sell_tx_id')::int, v_day, 'sell', v_n); END IF;
            ELSIF v_op < 0.8 THEN                                                   -- Split oder Kennungswechsel
                v_new := (ARRAY[10, 2, 3, 1, 1, 7, 1])[1 + floor(random() * 7)::int]; v_old := (ARRAY[1, 1, 2, 4, 1, 3, 10])[1 + floor(random() * 7)::int];
                v_isin := CASE WHEN v_new = v_old OR random() < 0.2 THEN 'DE' || lpad((v_round * 100 + v_i)::text, 10, '0') END;
                -- eigene Regeln: Bestand am Tag davor, keine spaetere Stueck-Aenderung, keine zweite gleicher Art binnen 14 Tagen, spaetere Verkaeufe gedeckt
                CREATE TEMP TABLE ev_keep ON COMMIT DROP AS SELECT * FROM ev WHERE day >= v_day;
                DELETE FROM ev WHERE day >= v_day;
                SELECT * INTO v_m FROM pg_temp.book(NULL);
                INSERT INTO ev SELECT * FROM ev_keep; DROP TABLE ev_keep;
                v_want := v_m.shares > 0 AND round(v_m.shares * v_new / v_old, 8) > 0
                          AND NOT EXISTS (SELECT 1 FROM ev WHERE kind = 'split' AND day > v_day)
                          AND NOT (v_isin IS NOT NULL AND EXISTS (SELECT 1 FROM ev WHERE isin IS NOT NULL AND day > v_day))
                          AND NOT EXISTS (SELECT 1 FROM ev WHERE kind = CASE WHEN v_new = v_old THEN 'isin' ELSE 'split' END AND abs(day - v_day) <= 14);
                INSERT INTO ev VALUES (-1, v_day, CASE WHEN v_new = v_old THEN 'isin' ELSE 'split' END, NULL, NULL, v_new, v_old);
                SELECT * INTO v_m FROM pg_temp.book(NULL);
                v_want := v_want AND v_m.low >= 0;
                DELETE FROM ev WHERE tx = -1;
                v_r := finance.fn_book_corporate_action(jsonb_build_object('holding_id', v_h, 'kind', CASE WHEN v_new = v_old THEN 'isin_change' ELSE 'split' END,
                           'ratio_new', CASE WHEN v_new <> v_old THEN v_new::text END, 'ratio_old', CASE WHEN v_new <> v_old THEN v_old::text END,
                           'new_isin', v_isin, 'action_date', v_day::text));
                IF (v_r->>'ok')::boolean THEN
                    INSERT INTO ev VALUES ((v_r->>'transaction_id')::int, v_day, CASE WHEN v_new = v_old THEN 'isin' ELSE 'split' END, NULL, NULL, v_new, v_old, v_isin);
                    v_act := v_act + 1;
                END IF;
            ELSE                                                                    -- Storno von irgendetwas
                SELECT * INTO v_e FROM ev ORDER BY random() LIMIT 1;
                CONTINUE WHEN NOT FOUND;
                IF v_e.kind IN ('split', 'isin') THEN
                    SELECT * INTO v_m FROM pg_temp.book(v_e.tx);
                    v_want := v_m.low >= 0 AND NOT EXISTS (SELECT 1 FROM ev WHERE kind IN ('split', 'isin') AND (day, tx) > (v_e.day, v_e.tx));
                ELSE
                    v_want := NOT EXISTS (SELECT 1 FROM ev WHERE kind = 'split' AND day > v_e.day);
                    SELECT * INTO v_m FROM pg_temp.book(v_e.tx);
                    CONTINUE WHEN v_want AND v_m.low < 0;                           -- Kauf mitten heraus: Regel des Bestands, nicht dieses Tests
                END IF;
                IF finance.fn_undo_corporate_actions(ARRAY[v_e.tx], true) IS NOT NULL THEN   -- nur pruefen, aendert nichts: hier wird keine ISIN neu vergeben
                    RAISE EXCEPTION 'FAIL [PC Runde % Schritt %]: Kennung nicht wiederherstellbar', v_round, v_i; END IF;
                v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_e.tx));
                IF (v_r->>'ok')::boolean THEN DELETE FROM ev WHERE tx = v_e.tx; v_undo := v_undo + 1; END IF;
            END IF;

            IF (v_r->>'ok')::boolean IS DISTINCT FROM v_want THEN
                RAISE EXCEPTION 'FAIL [PC Runde % Schritt % erwartet %]: % / Buch %', v_round, v_i, v_want, v_r, (SELECT jsonb_agg(ev ORDER BY day, tx) FROM ev);
            END IF;
            IF v_want THEN v_done := v_done + 1; ELSE v_no := v_no + 1; END IF;
            CONTINUE WHEN v_h IS NULL;
            SELECT * INTO v_m FROM pg_temp.book(NULL);
            SELECT h.shares, h.average_purchase_price AS avg INTO v_x FROM finance.depot_holdings h WHERE h.id = v_h;
            IF v_x.shares <> v_m.shares OR (v_m.shares > 0 AND abs(v_x.avg - v_m.cost / v_m.shares) > 0.000001)
               OR (SELECT count(*) FROM finance.depot_holdings h WHERE h.account_id = v_dep AND h.name = 'Muster ' || v_round) <> 1 THEN
                RAISE EXCEPTION 'FAIL [PC Runde % Schritt %]: Position % / Buch % / %', v_round, v_i, v_x, v_m, (SELECT jsonb_agg(ev ORDER BY day, tx) FROM ev);
            END IF;
        END LOOP;
        -- alles zurueck, Juengstes zuerst
        FOR v_id IN SELECT tx FROM ev ORDER BY day DESC, CASE WHEN kind IN ('split', 'isin') THEN 1 ELSE 0 END, CASE WHEN kind = 'sell' THEN 0 ELSE 1 END, tx DESC LOOP
            v_r := finance.fn_void_transaction(jsonb_build_object('transaction_id', v_id));
            IF (v_r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [PC Runde % Rueckweg %]: %', v_round, v_id, v_r; END IF;
        END LOOP;
        SELECT h.shares, h.isin INTO v_x FROM finance.depot_holdings h WHERE h.id = v_h;
        IF v_x.shares <> 0 OR v_x.isin <> 'DE' || lpad((v_round * 100)::text, 10, '0') OR EXISTS (SELECT 1 FROM finance.corporate_actions c WHERE c.holding_id = v_h) THEN
            RAISE EXCEPTION 'FAIL [PC Runde % Ende]: %', v_round, v_x; END IF;
    END LOOP;
    IF finance.fn_get_balance(v_set) <> v_bal THEN RAISE EXCEPTION 'FAIL [PC Konto]: %', finance.fn_get_balance(v_set); END IF;
    IF v_done < 200 OR v_no < 40 OR v_act < 30 OR v_undo < 20 THEN RAISE EXCEPTION 'FAIL [PC zu wenig geprueft]: % % % %', v_done, v_no, v_act, v_undo; END IF;
    RAISE NOTICE 'PASS [PC]: % angenommen, % abgelehnt, % Massnahmen, % Stornos', v_done, v_no, v_act, v_undo;
END $$;
ROLLBACK;
