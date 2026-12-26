-- ============================================================
-- test_prop_statement_corporate_vs_bank -- jede Bank-Datei mit einer Kapitalmassnahme: Vorschau -> Buchen -> Zuruecknehmen
--   Kreuzt Massnahme x Zeile davor x Dateien x Storno der Bank x Eintrag im Chat x Verkauf danach und verlangt je Datei:
--     E1 Vorschau und Buchen gelingen immer; ein Zweifel wird genannt und haelt nie den ganzen Auszug auf.
--     E2 Der Bestand danach ist der von davor plus das, was die Vorschau eintraegt.
--     E3 Nennt die Karte keinen Vorbehalt, stehen je ISIN die Stuecke im Depot, die die Bank fuehrt (eigene, einfache Buchfuehrung:
--        Summe der Zeilen, ohne die geprueften fn).
--     Mindestens ein Viertel der Faelle geht ohne Vorbehalt durch.
--     E4 Die Ruecknahme stellt Bestand, ISIN, Einstand und Datum her.
--   core.fn_today liest einen Wert der Transaktion (der ROLLBACK nimmt das zurueck). Alle Werte erfunden.
-- ============================================================
BEGIN;
CREATE OR REPLACE FUNCTION core.fn_today(p_at timestamptz DEFAULT pg_catalog.now()) RETURNS date LANGUAGE sql STABLE AS $$
    SELECT COALESCE(NULLIF(current_setting('t_pc.today', true), '')::date, (p_at AT TIME ZONE pg_catalog.current_setting('TimeZone'))::date);
$$;
CREATE TEMP TABLE t_z (n serial, k text, d date, isin text, stk numeric, betrag numeric, r jsonb) ON COMMIT DROP;
CREATE TEMP TABLE t_fail (k text, was text) ON COMMIT DROP;
CREATE TEMP TABLE t_glatt (k text) ON COMMIT DROP;   -- ohne Vorbehalt durchgegangen
CREATE FUNCTION pg_temp.uhr(p_d text) RETURNS void LANGUAGE sql AS $$ SELECT set_config('t_pc.today', p_d, true) $$;
CREATE FUNCTION pg_temp.konto(k text, was text) RETURNS int LANGUAGE sql AS $$ SELECT id FROM finance.accounts WHERE name = '__pc_' || k || '_' || was || '__' $$;
CREATE FUNCTION pg_temp.ok(v jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
    IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP: %', v; END IF;
    RETURN v;
END $$;
-- Konto 2000, davon 10 Stueck AAA1 zu 100 gekauft
CREATE FUNCTION pg_temp.start(k text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pg_temp.uhr('2026-10-01');
    PERFORM pg_temp.ok(finance.fn_create_account(jsonb_build_object('name', '__pc_' || k || '_Cash__', 'account_type', 'cash', 'currency', 'EUR', 'bank', 'Trade Republic',
        'opening_balance', 2000, 'opening_balance_date', '2026-09-01')));
    PERFORM pg_temp.ok(finance.fn_create_account(jsonb_build_object('name', '__pc_' || k || '_Depot__', 'account_type', 'stocks_depot', 'currency', 'EUR', 'settlement_id', pg_temp.konto(k, 'Cash'))));
    PERFORM pg_temp.ok(finance.fn_create_account(jsonb_build_object('name', '__pc_' || k || '_Krypto__', 'account_type', 'crypto_depot', 'currency', 'EUR', 'settlement_id', pg_temp.konto(k, 'Cash'))));
    PERFORM pg_temp.ok(finance.fn_book_stock_buy(jsonb_build_object('depot_id', pg_temp.konto(k, 'Depot'), 'settlement_id', pg_temp.konto(k, 'Cash'), 'quote_currency', 'EUR',
        'isin', 'XS00TESTAAA1', 'name', 'Muster AG', 'shares', '10', 'price_per_share', 100, 'transaction_date', '2026-09-10')));
    PERFORM pg_temp.ok(finance.fn_reconcile_account(jsonb_build_object('account_id', pg_temp.konto(k, 'Cash'), 'confirmed_balance', 1000, 'reconciliation_date', '2026-10-01')));
    PERFORM pg_temp.uhr('2026-10-31');
END $$;
CREATE FUNCTION pg_temp.z(k text, p_d text, p_typ text, p_stk numeric, p_betrag numeric, p_isin text, p_gemeldet text DEFAULT NULL) RETURNS void LANGUAGE sql AS $$
    INSERT INTO t_z (k, d, isin, stk, betrag, r)
    SELECT k, COALESCE(p_gemeldet, p_d)::date, p_isin, p_stk, COALESCE(p_betrag, 0), jsonb_build_array(COALESCE(p_gemeldet, p_d) || 'T10:00:00Z', p_d, 'DEFAULT',
        CASE WHEN p_typ LIKE 'BUY%' OR p_typ LIKE 'SELL%' THEN 'TRADING' ELSE 'CORPORATE_ACTION' END, p_typ, CASE WHEN p_isin = 'MUC' THEN 'CRYPTO' ELSE 'STOCK' END,
        'Papier ' || p_isin, p_isin, trim_scale(p_stk)::text, '', COALESCE(p_betrag::text, ''), '', '', 'EUR', '', '', '', '', 'pc-' || k || '-' || (SELECT count(*) FROM t_z), '', '', '', '') $$;
CREATE FUNCTION pg_temp.bestand(k text) RETURNS text LANGUAGE sql AS $$
    SELECT COALESCE(string_agg(COALESCE(h.isin, h.symbol) || ' ' || trim_scale(h.shares) || ' zu ' || trim_scale(round(h.average_purchase_price, 4))
               || (SELECT COALESCE(string_agg(' ' || t.transaction_date || '/' || trim_scale(t.shares), '' ORDER BY t.id), '') FROM finance.transactions t WHERE t.holding_id = h.id), ', ' ORDER BY h.id), 'leer')
    FROM finance.depot_holdings h WHERE h.account_id IN (pg_temp.konto(k, 'Depot'), pg_temp.konto(k, 'Krypto')) AND h.shares <> 0 $$;
CREATE FUNCTION pg_temp.stuecke(k text) RETURNS numeric LANGUAGE sql AS $$
    SELECT sum(h.shares) FROM finance.depot_holdings h WHERE h.account_id IN (pg_temp.konto(k, 'Depot'), pg_temp.konto(k, 'Krypto')) $$;
-- eine Datei mit den bis p_d gemeldeten Zeilen; Rueckgabe: ging es ohne Vorbehalt?
CREATE FUNCTION pg_temp.datei(k text, p_d text) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE v_p jsonb; v jsonb; v_a jsonb; v_vor numeric := pg_temp.stuecke(k); v_soll numeric; v_was text;
BEGIN
    PERFORM pg_temp.uhr(p_d);
    SELECT jsonb_build_object('source', 'file', 'account_name', '__pc_' || datei.k || '_Cash__', 'closing_balance', round(1000 + sum(z.betrag), 2)::text, 'table', jsonb_build_object('rows',
        jsonb_build_array('["datetime","date","account_type","category","type","asset_class","name","symbol","shares","price","amount","fee","tax","currency","original_amount","original_currency","fx_rate","description","transaction_id","counterparty_name","counterparty_iban","payment_reference","mcc_code"]'::jsonb)
        || jsonb_agg(z.r ORDER BY z.n))) INTO v_p FROM t_z z WHERE z.k = datei.k AND z.d <= p_d::date;
    v := finance.fn_statement_prepare(v_p);
    IF (v->>'ok')::boolean IS DISTINCT FROM true THEN
        INSERT INTO t_fail VALUES (k, 'E1 Vorschau ' || left(COALESCE(v->>'reason', v::text), 160)); RETURN NULL; END IF;
    BEGIN
        v_a := finance.fn_apply_bank_statement(v_p || jsonb_build_object('fingerprint', v->>'fingerprint'));
    EXCEPTION WHEN raise_exception THEN v_a := jsonb_build_object('reason', 'AUSNAHME ' || SQLERRM); END;
    IF (v_a->>'ok')::boolean IS DISTINCT FROM true THEN
        INSERT INTO t_fail VALUES (k, 'E1 Buchen ' || left(v_a->>'reason', 160)); RETURN NULL; END IF;
    v_soll := v_vor + (SELECT COALESCE(sum((e->>'shares')::numeric * CASE WHEN e->>'kind' = 'sell' THEN -1 ELSE 1 END), 0) FROM jsonb_array_elements((v->'trades') || (v->'corporate')) e);
    IF round(pg_temp.stuecke(k) - v_soll, 6) <> 0 THEN INSERT INTO t_fail VALUES (k, 'E2 Karte ' || v_soll || ', Bestand ' || pg_temp.stuecke(k)); END IF;
    SELECT string_agg(c->'value'->'params'->'why'->>'value', ' ') INTO v_was FROM jsonb_array_elements(v->'card_lines') c
    WHERE c->'value'->>'value' = 'finance.tpl.statement_corporate_named' AND c->'value'->'params'->'why'->>'value' <> 'finance.value.corporate_why_already';
    RETURN v_was IS NULL AND jsonb_array_length(v->'trades_blocked') = 0 AND jsonb_array_length(v->'export_unknown') = 0;
END $$;
-- E3: je ISIN dieselben Stuecke wie die Bank
CREATE FUNCTION pg_temp.wie_bank(k text, p_start numeric) RETURNS void LANGUAGE sql AS $$
    INSERT INTO t_fail SELECT k, 'E3 ' || b.isin || ' Bank ' || trim_scale(b.stk) || ', Depot ' || trim_scale(COALESCE(h.stk, 0))
    FROM (SELECT isin, sum(stk) AS stk FROM (SELECT 'XS00TESTAAA1' AS isin, p_start AS stk UNION ALL SELECT z.isin, z.stk FROM t_z z WHERE z.k = wie_bank.k AND z.d <= core.fn_today()) x GROUP BY isin) b
    LEFT JOIN (SELECT COALESCE(isin, symbol) AS isin, sum(shares) AS stk FROM finance.depot_holdings
               WHERE account_id IN (pg_temp.konto(k, 'Depot'), pg_temp.konto(k, 'Krypto')) GROUP BY 1) h USING (isin)
    WHERE round(b.stk - COALESCE(h.stk, 0), 5) <> 0 $$;

-- ein Fall; legt Verstoesse in t_fail ab
CREATE FUNCTION pg_temp.fall(k text, m text, p text, f int, s text, h text, n boolean) RETURNS void LANGUAGE plpgsql AS $$
DECLARE u numeric := 10; v_new numeric; v_s0 text; v_s1 text; v_ok boolean; v jsonb; v_t2 text := CASE f WHEN 1 THEN '2026-10-24' ELSE '2026-11-03' END;
BEGIN
    PERFORM pg_temp.start(k);
    IF h <> '-' THEN   -- der Chat kennt nur die 10 Stueck und nennt einen Tag spaeter
        PERFORM pg_temp.ok(finance.fn_book_corporate_action(CASE m
            WHEN 'split' THEN jsonb_build_object('kind', 'split', 'ratio_new', CASE h WHEN 'gleich' THEN 10 ELSE 5 END, 'ratio_old', 1)
            WHEN 'merge' THEN jsonb_build_object('kind', 'split', 'ratio_new', 1, 'ratio_old', CASE h WHEN 'gleich' THEN 10 ELSE 5 END)
            WHEN 'isin' THEN '{"kind":"isin_change","new_isin":"XS00TESTBBB2"}'
            WHEN 'isin_split' THEN '{"kind":"split","ratio_new":10,"ratio_old":1,"new_isin":"XS00TESTBBB2"}'
            WHEN 'spin_off' THEN '{"kind":"spin_off","new_shares":"2.5","new_isin":"XS00TESTCCC3","new_name":"Tochter"}'
            ELSE '{"kind":"write_off"}' END::jsonb
            || jsonb_build_object('holding_id', (SELECT min(id) FROM finance.depot_holdings WHERE account_id = pg_temp.konto(k, 'Depot')), 'action_date', '2026-10-21')));
    END IF;
    IF h <> '-' AND p = 'ohne_isin' THEN   -- auch die Muenze ohne ISIN hat schon einen Split: der Kauf davor ist gesperrt
        PERFORM pg_temp.ok(finance.fn_book_stock_buy(jsonb_build_object('depot_id', pg_temp.konto(k, 'Krypto'), 'settlement_id', pg_temp.konto(k, 'Cash'), 'quote_currency', 'EUR',
            'symbol', 'MUC', 'name', 'Papier MUC', 'shares', '3', 'price_per_share', 1, 'transaction_date', '2026-10-02')));
        PERFORM pg_temp.ok(finance.fn_book_corporate_action(jsonb_build_object('kind', 'split', 'ratio_new', 100, 'ratio_old', 1, 'action_date', '2026-10-21',
            'holding_id', (SELECT id FROM finance.depot_holdings WHERE account_id = pg_temp.konto(k, 'Krypto')))));
    END IF;
    CASE p
        WHEN 'buy'       THEN PERFORM pg_temp.z(k, '2026-10-05', 'BUY', 1, -120, 'XS00TESTAAA1'); u := 11;
        WHEN 'sell'      THEN PERFORM pg_temp.z(k, '2026-10-05', 'SELL', -2, 260, 'XS00TESTAAA1'); u := 8;
        WHEN 'unbuchbar' THEN PERFORM pg_temp.z(k, '2026-10-05', 'BUY', 10, -0.001, 'XS00TESTAAA1'); u := 20;
        WHEN 'unbekannt' THEN PERFORM pg_temp.z(k, '2026-10-05', 'SELL', -1, 50, 'XS00TESTZZZ9');
        WHEN 'neue_isin' THEN PERFORM pg_temp.z(k, '2026-10-18', 'BUY', 2, -200, 'XS00TESTBBB2');
        WHEN 'ohne_isin' THEN PERFORM pg_temp.z(k, '2026-10-05', 'BUY', 1, -50, 'MUC');
        ELSE NULL;
    END CASE;
    v_new := u;
    IF m = 'split' THEN v_new := u * 10; PERFORM pg_temp.z(k, '2026-10-20', 'SPLIT', u * 9, NULL, 'XS00TESTAAA1');
    ELSIF m = 'merge' THEN v_new := u / 10; PERFORM pg_temp.z(k, '2026-10-20', 'SPLIT', u / 10 - u, NULL, 'XS00TESTAAA1');
    ELSIF m = 'isin' THEN PERFORM pg_temp.z(k, '2026-10-20', 'ISIN_CHANGE', -u, NULL, 'XS00TESTAAA1'), pg_temp.z(k, '2026-10-20', 'ISIN_CHANGE', u, NULL, 'XS00TESTBBB2');
    ELSIF m = 'isin_split' THEN v_new := u * 10; PERFORM pg_temp.z(k, '2026-10-20', 'SPLIT', -u, NULL, 'XS00TESTAAA1'), pg_temp.z(k, '2026-10-20', 'SPLIT', u * 10, NULL, 'XS00TESTBBB2');
    ELSIF m = 'spin_off' THEN PERFORM pg_temp.z(k, '2026-10-20', 'SPIN_OFF', 2.5, NULL, 'XS00TESTCCC3');
    ELSE v_new := 0; END IF;
    IF s <> '-' THEN
        PERFORM pg_temp.z(k, '2026-10-20', 'SPLIT_CANCELLED', u - v_new, NULL, 'XS00TESTAAA1', v_t2);
        v_new := CASE WHEN s = 'storno' THEN u WHEN m = 'split' THEN u * 5 ELSE u / 5 END;
        IF s = 'neu' THEN PERFORM pg_temp.z(k, '2026-10-20', 'SPLIT', v_new - u, NULL, 'XS00TESTAAA1', v_t2); END IF;
    END IF;
    IF n AND v_new > 0 THEN
        PERFORM pg_temp.z(k, CASE f WHEN 1 THEN '2026-10-28' ELSE '2026-11-10' END, 'SELL', -v_new / 2, 300, CASE WHEN m LIKE 'isin%' THEN 'XS00TESTBBB2' ELSE 'XS00TESTAAA1' END);
    END IF;

    v_s0 := pg_temp.bestand(k);
    IF EXISTS (SELECT 1 FROM t_z WHERE d <= '2026-11-02') THEN
        v_ok := pg_temp.datei(k, '2026-11-02');
        IF v_ok IS NULL THEN RETURN; END IF;
        IF v_ok THEN PERFORM pg_temp.wie_bank(k, CASE m WHEN 'write_off' THEN 0 ELSE 10 END); END IF;
    END IF;
    IF EXISTS (SELECT 1 FROM t_z WHERE d > '2026-11-02') THEN
        v_s1 := pg_temp.bestand(k);
        v_ok := pg_temp.datei(k, '2026-12-02') AND COALESCE(v_ok, true);
        IF v_ok IS NULL THEN RETURN; END IF;
        IF v_ok THEN PERFORM pg_temp.wie_bank(k, CASE m WHEN 'write_off' THEN 0 ELSE 10 END); END IF;
        v := finance.fn_void_bank_statement(jsonb_build_object('account_id', pg_temp.konto(k, 'Cash')));
        IF pg_temp.bestand(k) <> v_s1 THEN INSERT INTO t_fail VALUES (k, 'E4 Datei 2: ' || v_s1 || ' -> ' || pg_temp.bestand(k) || ' ' || COALESCE(v->>'reason', '')); RETURN; END IF;
    END IF;
    IF v_ok THEN INSERT INTO t_glatt VALUES (k); END IF;
    v := finance.fn_void_bank_statement(jsonb_build_object('account_id', pg_temp.konto(k, 'Cash')));
    IF pg_temp.bestand(k) <> v_s0 THEN INSERT INTO t_fail VALUES (k, 'E4: ' || v_s0 || ' -> ' || pg_temp.bestand(k) || ' ' || COALESCE(v->>'reason', '')); END IF;
END $$;

DO $$
DECLARE c RECORD; v_nr int := 0; v_glatt int := 0; v_was text; v_fail text[] := '{}';
BEGIN
    -- jede Massnahme mit jeder Zeile davor, jedem Storno und jedem Chat-Eintrag; eine oder zwei Dateien und der Verkauf danach wechseln sich ab
    FOR c IN SELECT x.*, 1 + (o % 2)::int AS f, (o / 2) % 2 = 0 AS n FROM (
                 SELECT m, p, s, h, row_number() OVER (ORDER BY m, s, h, p) + dense_rank() OVER (ORDER BY m, s, h) AS o
                 FROM unnest(ARRAY['split', 'merge', 'isin', 'isin_split', 'spin_off', 'write_off']) AS m(m)
                 CROSS JOIN unnest(ARRAY['-', 'buy', 'sell', 'unbuchbar', 'unbekannt', 'neue_isin', 'ohne_isin']) AS p(p)
                 CROSS JOIN unnest(ARRAY['-', 'storno', 'neu']) AS s(s)
                 CROSS JOIN unnest(ARRAY['-', 'gleich', 'anders']) AS h(h)
                 WHERE (s = '-' OR m IN ('split', 'merge')) AND (m <> 'write_off' OR (h = 'gleich' AND p <> '-')) AND (h <> 'anders' OR m IN ('split', 'merge'))) x
             ORDER BY o LOOP
        v_nr := v_nr + 1;
        BEGIN
            PERFORM pg_temp.fall('t', c.m, c.p, c.f, c.s, c.h, c.n);
            RAISE EXCEPTION USING ERRCODE = 'PC001', MESSAGE = COALESCE((SELECT string_agg(was, ' // ') FROM t_fail), (SELECT 'glatt' FROM t_glatt), '');
        EXCEPTION WHEN SQLSTATE 'PC001' THEN
            v_was := NULLIF(SQLERRM, '');
        END;
        IF v_was = 'glatt' THEN v_glatt := v_glatt + 1; CONTINUE; END IF;
        IF v_was IS NOT NULL THEN
            v_fail := v_fail || (concat_ws(' ', c.m, 'davor:' || c.p, 'Dateien:' || c.f, 'Storno:' || c.s, 'Chat:' || c.h, 'Verkauf:' || c.n) || ' => ' || v_was);
        END IF;
    END LOOP;
    IF cardinality(v_fail) > 0 THEN
        RAISE EXCEPTION 'FAIL [% von % Faellen]: %', cardinality(v_fail), v_nr, array_to_string(v_fail, E' \u00a6 ');
    END IF;
    -- sonst bestuende auch eine Regel, die alles nur nennt
    IF v_glatt < v_nr / 4 THEN RAISE EXCEPTION 'FAIL [nur % von % Faellen ohne Vorbehalt]', v_glatt, v_nr; END IF;
    RAISE NOTICE 'PASS [% Faelle, % ohne Vorbehalt]', v_nr, v_glatt;
END $$;
ROLLBACK;
