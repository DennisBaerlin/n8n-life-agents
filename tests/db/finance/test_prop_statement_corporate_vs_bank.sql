-- ============================================================
-- test_prop_statement_corporate_vs_bank -- jede Bank-Datei mit einer Kapitalmassnahme: Vorschau -> Buchen -> Zuruecknehmen
--   Kreuzt Massnahme (auch zwei je Datei, auch mit Barausgleich) x Zeile davor (auch spaet gemeldet, auch Sparplan) x Dateien x Storno
--   und Neubuchung der Bank x Eintrag im Chat x Verkauf danach x leere zweite Position und verlangt je Datei:
--     E1 Vorschau und Buchen gelingen immer; ein Zweifel wird genannt und haelt nie den ganzen Auszug auf.
--     E2 Der Bestand danach ist der von davor plus das, was die Vorschau eintraegt.
--     E3 Nennt die Karte keinen Vorbehalt, stehen je ISIN die Stuecke im Depot, die die Bank fuehrt (eigene, einfache Buchfuehrung:
--        Summe der Zeilen, ohne die geprueften fn).
--     Mindestens ein Viertel der Faelle geht ohne Vorbehalt durch, und jede Massnahme wird in einer Mindestzahl von Faellen gebucht.
--     E4 Die Ruecknahme stellt Bestand, ISIN, Einstand und Datum her.
--     E5 Die Karte raet nie, etwas zurueckzunehmen, wenn das Depot schon fuehrt, was die Bank fuehrt.
--     E6 Ein aus der Datei gebuchtes Verhaeltnis ist das wahre.
--     E7 Kein Termin eines Sparplans, den die Bank ausgefuehrt hat, gilt als uebersprungen.
--     E8 Der gesperrte Termin draengt sich beim naechsten Kauf ohne Tag nicht vor.
--   Storno 'teil': Die zweite Datei beginnt nach der Massnahme und enthaelt eine Fehlbuchung samt Storno.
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
CREATE FUNCTION pg_temp.leeres_depot(k text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v jsonb;
BEGIN
    PERFORM pg_temp.ok(finance.fn_create_account(jsonb_build_object('name', '__pc_' || k || '_Leer__', 'account_type', 'stocks_depot', 'currency', 'EUR', 'settlement_id', pg_temp.konto(k, 'Cash'))));
    v := pg_temp.ok(finance.fn_book_stock_buy(jsonb_build_object('depot_id', pg_temp.konto(k, 'Leer'), 'settlement_id', pg_temp.konto(k, 'Cash'), 'quote_currency', 'EUR',
        'isin', 'XS00TESTAAA1', 'name', 'Muster AG', 'shares', '2', 'price_per_share', 100, 'transaction_date', '2026-09-05')));
    PERFORM pg_temp.ok(finance.fn_book_stock_sell(jsonb_build_object('settlement_id', pg_temp.konto(k, 'Cash'), 'holding_id', v->'holding_id', 'quote_currency', 'EUR',
        'shares', '2', 'price_per_share', 100, 'transaction_date', '2026-09-07')));
END $$;
-- Konto 2000, davon 10 Stueck AAA1 zu 100 gekauft; p_leer: ein zweites Depot, in dem dasselbe Papier schon verkauft ist
CREATE FUNCTION pg_temp.start(k text, p_leer text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pg_temp.uhr('2026-10-01');
    PERFORM pg_temp.ok(finance.fn_create_account(jsonb_build_object('name', '__pc_' || k || '_Cash__', 'account_type', 'cash', 'currency', 'EUR', 'bank', 'Trade Republic',
        'opening_balance', 2000, 'opening_balance_date', '2026-09-01')));
    IF p_leer = 'davor' THEN PERFORM pg_temp.leeres_depot(k); END IF;
    PERFORM pg_temp.ok(finance.fn_create_account(jsonb_build_object('name', '__pc_' || k || '_Depot__', 'account_type', 'stocks_depot', 'currency', 'EUR', 'settlement_id', pg_temp.konto(k, 'Cash'))));
    PERFORM pg_temp.ok(finance.fn_create_account(jsonb_build_object('name', '__pc_' || k || '_Krypto__', 'account_type', 'crypto_depot', 'currency', 'EUR', 'settlement_id', pg_temp.konto(k, 'Cash'))));
    PERFORM pg_temp.ok(finance.fn_book_stock_buy(jsonb_build_object('depot_id', pg_temp.konto(k, 'Depot'), 'settlement_id', pg_temp.konto(k, 'Cash'), 'quote_currency', 'EUR',
        'isin', 'XS00TESTAAA1', 'name', 'Muster AG', 'shares', '10', 'price_per_share', 100, 'transaction_date', '2026-09-10')));
    IF p_leer = 'danach' THEN PERFORM pg_temp.leeres_depot(k); END IF;
    PERFORM pg_temp.ok(finance.fn_reconcile_account(jsonb_build_object('account_id', pg_temp.konto(k, 'Cash'), 'confirmed_balance', 1000, 'reconciliation_date', '2026-10-01')));
    PERFORM pg_temp.uhr('2026-10-31');
END $$;
CREATE FUNCTION pg_temp.z(k text, p_d text, p_typ text, p_stk numeric, p_betrag numeric, p_isin text, p_gemeldet text DEFAULT NULL) RETURNS void LANGUAGE sql AS $$
    INSERT INTO t_z (k, d, isin, stk, betrag, r)
    SELECT k, COALESCE(p_gemeldet, p_d)::date, p_isin, COALESCE(p_stk, 0), COALESCE(p_betrag, 0), jsonb_build_array(COALESCE(p_gemeldet, p_d) || 'T10:00:00Z', p_d, 'DEFAULT',
        CASE WHEN p_typ LIKE 'BUY%' OR p_typ LIKE 'SELL%' THEN 'TRADING' WHEN p_typ = 'CARD_TRANSACTION' THEN 'CASH' ELSE 'CORPORATE_ACTION' END, p_typ, CASE WHEN p_isin = 'MUC' THEN 'CRYPTO' ELSE 'STOCK' END,
        'Papier ' || COALESCE(p_isin, 'keins'), COALESCE(p_isin, ''), COALESCE(trim_scale(p_stk)::text, ''), '', COALESCE(p_betrag::text, ''), '', '', 'EUR', '', '', '', '', 'pc-' || k || '-' || (SELECT count(*) FROM t_z), '', '', '', '') $$;
CREATE FUNCTION pg_temp.bestand(k text) RETURNS text LANGUAGE sql AS $$
    SELECT COALESCE(string_agg(COALESCE(h.isin, h.symbol) || ' ' || trim_scale(h.shares) || ' zu ' || trim_scale(round(h.average_purchase_price, 4))
               || (SELECT COALESCE(string_agg(' ' || t.transaction_date || '/' || trim_scale(t.shares), '' ORDER BY t.id), '') FROM finance.transactions t WHERE t.holding_id = h.id), ', ' ORDER BY h.id), 'leer')
    FROM finance.depot_holdings h WHERE h.account_id IN (pg_temp.konto(k, 'Depot'), pg_temp.konto(k, 'Krypto')) AND h.shares <> 0 $$;
CREATE FUNCTION pg_temp.stuecke(k text) RETURNS numeric LANGUAGE sql AS $$
    SELECT sum(h.shares) FROM finance.depot_holdings h WHERE h.account_id IN (pg_temp.konto(k, 'Depot'), pg_temp.konto(k, 'Krypto')) $$;
-- je ISIN die Stuecke der Bank gegen die im Depot; NULL = gleich
CREATE FUNCTION pg_temp.anders_als_bank(k text, p_start numeric) RETURNS text LANGUAGE sql AS $$
    SELECT string_agg(b.isin || ' Bank ' || trim_scale(b.stk) || ', Depot ' || trim_scale(COALESCE(h.stk, 0)), ' ' ORDER BY b.isin)
    FROM (SELECT isin, sum(stk) AS stk FROM (SELECT 'XS00TESTAAA1' AS isin, p_start AS stk UNION ALL SELECT z.isin, z.stk FROM t_z z
                                             WHERE z.k = anders_als_bank.k AND z.d < core.fn_today() AND z.isin IS NOT NULL) x GROUP BY isin) b
    LEFT JOIN (SELECT COALESCE(isin, symbol) AS isin, sum(shares) AS stk FROM finance.depot_holdings
               WHERE account_id IN (pg_temp.konto(k, 'Depot'), pg_temp.konto(k, 'Krypto')) GROUP BY 1) h USING (isin)
    WHERE round(b.stk - COALESCE(h.stk, 0), 5) <> 0 $$;
-- eine Datei mit den bis p_d gemeldeten Zeilen; p_glatt: die Dateien davor gingen ohne Vorbehalt. Rueckgabe: ging es ohne Vorbehalt?
CREATE FUNCTION pg_temp.datei(k text, p_d text, p_start numeric, p_glatt boolean, p_ab date DEFAULT '-infinity') RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE v_p jsonb; v jsonb; v_a jsonb; v_vor numeric := pg_temp.stuecke(k); v_soll numeric; v_was text;
BEGIN
    PERFORM pg_temp.uhr(p_d);
    SELECT jsonb_build_object('source', 'file', 'account_name', '__pc_' || datei.k || '_Cash__', 'closing_balance', (SELECT round(1000 + sum(x.betrag), 2)::text FROM t_z x WHERE x.k = datei.k AND x.d <= p_d::date), 'table', jsonb_build_object('rows',
        jsonb_build_array('["datetime","date","account_type","category","type","asset_class","name","symbol","shares","price","amount","fee","tax","currency","original_amount","original_currency","fx_rate","description","transaction_id","counterparty_name","counterparty_iban","payment_reference","mcc_code"]'::jsonb)
        || jsonb_agg(z.r ORDER BY z.n))) INTO v_p FROM t_z z WHERE z.k = datei.k AND z.d <= p_d::date AND z.d > p_ab;
    v := finance.fn_statement_prepare(v_p);
    IF (v->>'ok')::boolean IS DISTINCT FROM true THEN
        INSERT INTO t_fail VALUES (k, 'E1 Vorschau ' || left(COALESCE(v->>'reason', v::text), 160)); RETURN NULL; END IF;
    BEGIN
        v_a := finance.fn_apply_bank_statement(v_p || jsonb_build_object('fingerprint', v->>'fingerprint'));
    EXCEPTION WHEN raise_exception THEN v_a := jsonb_build_object('reason', 'AUSNAHME ' || SQLERRM); END;
    IF (v_a->>'ok')::boolean IS DISTINCT FROM true THEN
        INSERT INTO t_fail VALUES (k, 'E1 Buchen ' || left(v_a->>'reason', 160)); RETURN NULL; END IF;
    v_soll := v_vor + (SELECT COALESCE(sum((e->>'shares')::numeric * CASE WHEN e->>'kind' = 'sell' THEN -1 ELSE 1 END), 0) FROM jsonb_array_elements((v->'trades') || (v->'corporate') || (v->'matched')) e);
    IF round(pg_temp.stuecke(k) - v_soll, 6) <> 0 THEN INSERT INTO t_fail VALUES (k, 'E2 Karte ' || v_soll || ', Bestand ' || pg_temp.stuecke(k)); END IF;
    SELECT string_agg(c->'value'->'params'->'why'->>'value', ' ') INTO v_was FROM jsonb_array_elements(v->'card_lines') c
    WHERE c->'value'->>'value' = 'finance.tpl.statement_corporate_named' AND c->'value'->'params'->'why'->>'value' <> 'finance.value.corporate_why_already';
    IF v_was LIKE '%corporate_why_undo%' AND pg_temp.anders_als_bank(k, p_start) IS NULL THEN INSERT INTO t_fail VALUES (k, 'E5 zuruecknehmen, obwohl alles stimmt'); END IF;
    IF v_was IS NULL AND jsonb_array_length(v->'trades_blocked') = 0 AND jsonb_array_length(v->'export_unknown') = 0 THEN
        INSERT INTO t_fail SELECT datei.k, 'E3 ' || x FROM pg_temp.anders_als_bank(k, p_start) x WHERE x IS NOT NULL AND p_glatt
            AND NOT EXISTS (SELECT 1 FROM t_z z WHERE z.k = datei.k AND z.d >= p_d::date);   -- erst, wenn die Bank alles gemeldet hat
        RETURN p_glatt;
    END IF;
    RETURN false;
END $$;
-- ein Fall; legt Verstoesse in t_fail ab
CREATE FUNCTION pg_temp.fall(k text, m text, p text, f int, s text, h text, n boolean, leer text) RETURNS int LANGUAGE plpgsql AS $$
DECLARE u numeric := 10; v_new numeric; v_s0 text; v_s1 text; v_ok boolean; v jsonb; v_t2 text := CASE f WHEN 1 THEN '2026-10-24' ELSE '2026-11-03' END;
    -- eine Zusammenlegung bucht die Datei erst, wenn sie auch einen Barausgleich zeigen muesste
    v_d text := CASE WHEN m = 'merge_bar' AND f = 2 THEN '2026-10-25' WHEN m LIKE 'merge%' OR (m LIKE '%\_dann\_%' AND f = 1) THEN '2026-10-12' ELSE '2026-10-20' END;
    v_d2 text := CASE f WHEN 1 THEN '2026-10-20' ELSE '2026-11-02' END;
    v_da date := v_d::date; v_start numeric := CASE m WHEN 'write_off' THEN 0 ELSE 10 END; v_rep text := NULL; v_n int; a text := 'XS00TESTAAA1'; b text := 'XS00TESTBBB2'; v_isin text;
BEGIN
    v_isin := CASE WHEN m LIKE '%isin%' THEN b ELSE a END;   -- die ISIN danach
    PERFORM pg_temp.start(k, leer);
    IF p = 'sparplan' THEN
        PERFORM pg_temp.ok(finance.fn_create_savings_plan(jsonb_build_object('name', '__pc_Plan__', 'depot_name', '__pc_' || k || '_Depot__', 'isin', a, 'security_name', 'Muster AG',
            'amount', 120, 'schedule_interval', 1, 'schedule_unit', 'month', 'schedule_day_of_month', 5, 'first_payment_date', '2026-10-05')));
    END IF;
    IF h <> '-' THEN   -- der Chat kennt nur die 10 Stueck und nennt einen Tag spaeter
        PERFORM pg_temp.ok(finance.fn_book_corporate_action(CASE m
            WHEN 'split' THEN jsonb_build_object('kind', 'split', 'ratio_new', CASE h WHEN 'gleich' THEN 10 ELSE 5 END, 'ratio_old', 1)
            WHEN 'merge' THEN jsonb_build_object('kind', 'split', 'ratio_new', 1, 'ratio_old', CASE h WHEN 'gleich' THEN 10 ELSE 5 END)
            WHEN 'isin' THEN '{"kind":"isin_change","new_isin":"XS00TESTBBB2"}'
            WHEN 'isin_split' THEN '{"kind":"split","ratio_new":10,"ratio_old":1,"new_isin":"XS00TESTBBB2"}'
            WHEN 'split_dann_isin' THEN '{"kind":"split","ratio_new":10,"ratio_old":1}'
            WHEN 'spin_off' THEN '{"kind":"spin_off","new_shares":"2.5","new_isin":"XS00TESTCCC3","new_name":"Tochter"}'
            ELSE '{"kind":"write_off"}' END::jsonb
            || jsonb_build_object('holding_id', (SELECT min(id) FROM finance.depot_holdings WHERE account_id = pg_temp.konto(k, 'Depot')), 'action_date', (v_da + 1)::text)));
    END IF;
    IF h <> '-' AND p = 'ohne_isin' THEN   -- auch die Muenze ohne ISIN hat schon einen Split: der Kauf davor ist gesperrt
        PERFORM pg_temp.ok(finance.fn_book_stock_buy(jsonb_build_object('depot_id', pg_temp.konto(k, 'Krypto'), 'settlement_id', pg_temp.konto(k, 'Cash'), 'quote_currency', 'EUR',
            'symbol', 'MUC', 'name', 'Papier MUC', 'shares', '3', 'price_per_share', 1, 'transaction_date', '2026-10-02')));
        PERFORM pg_temp.ok(finance.fn_book_corporate_action(jsonb_build_object('kind', 'split', 'ratio_new', 100, 'ratio_old', 1, 'action_date', '2026-10-21',
            'holding_id', (SELECT id FROM finance.depot_holdings WHERE account_id = pg_temp.konto(k, 'Krypto')))));
    END IF;
    CASE p
        WHEN 'buy'       THEN PERFORM pg_temp.z(k, '2026-10-05', 'BUY', 1, -120, a); u := 11;
        WHEN 'sparplan'  THEN PERFORM pg_temp.z(k, '2026-10-05', 'BUY', 1, -120, a); u := 11;
        WHEN 'spaet'     THEN PERFORM pg_temp.z(k, '2026-10-05', 'BUY', 1, -120, a, '2026-11-05'); u := 11;   -- die Bank schreibt ihn erst nach der ersten Datei
        WHEN 'beide_spaet' THEN PERFORM pg_temp.z(k, '2026-10-05', 'BUY', 1, -120, a, '2026-11-05'); u := 11; v_rep := '2026-11-05';
        WHEN 'sell'      THEN PERFORM pg_temp.z(k, '2026-10-05', 'SELL', -2, 260, a); u := 8;
        WHEN 'unbuchbar' THEN PERFORM pg_temp.z(k, '2026-10-05', 'BUY', 10, -0.001, a); u := 20;
        WHEN 'unbekannt' THEN PERFORM pg_temp.z(k, '2026-10-05', 'SELL', -1, 50, 'XS00TESTZZZ9');
        WHEN 'neue_isin' THEN PERFORM pg_temp.z(k, (v_da - 2)::text, 'BUY', 2, -200, b);
        WHEN 'ohne_isin' THEN PERFORM pg_temp.z(k, '2026-10-05', 'BUY', 1, -50, 'MUC');
        ELSE NULL;
    END CASE;
    v_new := u;
    IF m = 'split' THEN v_new := u * 10; PERFORM pg_temp.z(k, v_d, 'SPLIT', u * 9, NULL, a, v_rep);
    ELSIF m = 'merge' THEN v_new := u / 10; PERFORM pg_temp.z(k, v_d, 'SPLIT', u / 10 - u, NULL, a, v_rep);
    ELSIF m = 'merge_bar' THEN   -- 1:4: aus 10 werden 2,5, das halbe Stueck kommt als Geld (Datei 2: erst nach der ersten Datei)
        v_new := 2; PERFORM pg_temp.z(k, v_d, 'SPLIT', -8, NULL, a), pg_temp.z(k, CASE f WHEN 1 THEN '2026-10-16' ELSE '2026-11-04' END, 'CASH_COMPENSATION', NULL, 25, a);
    ELSIF m = 'isin' THEN PERFORM pg_temp.z(k, v_d, 'ISIN_CHANGE', -u, NULL, a, v_rep), pg_temp.z(k, v_d, 'ISIN_CHANGE', u, NULL, b, v_rep);
    ELSIF m = 'isin_split' THEN v_new := u * 10; PERFORM pg_temp.z(k, v_d, 'SPLIT', -u, NULL, a, v_rep), pg_temp.z(k, v_d, 'SPLIT', u * 10, NULL, b, v_rep);
    ELSIF m = 'split_dann_isin' THEN v_new := u * 10;
        PERFORM pg_temp.z(k, v_d, 'SPLIT', u * 9, NULL, a), pg_temp.z(k, v_d2, 'ISIN_CHANGE', -v_new, NULL, a), pg_temp.z(k, v_d2, 'ISIN_CHANGE', v_new, NULL, b);
    ELSIF m = 'isin_dann_split' THEN v_new := u * 10;
        PERFORM pg_temp.z(k, v_d, 'ISIN_CHANGE', -u, NULL, a), pg_temp.z(k, v_d, 'ISIN_CHANGE', u, NULL, b), pg_temp.z(k, v_d2, 'SPLIT', u * 9, NULL, b);
    ELSIF m = 'spin_off' THEN PERFORM pg_temp.z(k, v_d, 'SPIN_OFF', 2.5, NULL, 'XS00TESTCCC3');
    ELSE v_new := 0; END IF;
    IF s = 'teil' THEN
        PERFORM pg_temp.z(k, '2026-11-03', 'SPLIT', v_new, NULL, v_isin), pg_temp.z(k, '2026-11-03', 'SPLIT_CANCELLED', -v_new, NULL, v_isin, '2026-11-04');
    ELSIF s <> '-' THEN
        PERFORM pg_temp.z(k, v_d, 'SPLIT_CANCELLED', u - v_new, NULL, a, v_t2);
        v_new := CASE WHEN s = 'storno' THEN u WHEN s <> 'neu' THEN v_new WHEN m = 'split' THEN u * 5 ELSE u / 5 END;
        IF s <> 'storno' THEN PERFORM pg_temp.z(k, CASE s WHEN 'anderer_tag' THEN (v_da + 3)::text ELSE v_d END, 'SPLIT', v_new - u, NULL, a, v_t2); END IF;
    END IF;
    IF p = 'sparplan' THEN PERFORM pg_temp.z(k, '2026-11-05', 'BUY', 1, -120, v_isin); v_new := v_new + 1; END IF;
    IF n AND v_new > 0 THEN
        PERFORM pg_temp.z(k, CASE WHEN f = 1 AND p <> 'sparplan' THEN '2026-10-28' ELSE '2026-11-10' END, 'SELL', -v_new / 2, 300, v_isin);
    END IF;
    PERFORM pg_temp.z(k, '2026-10-30', 'CARD_TRANSACTION', NULL, -5, NULL);

    v_s0 := pg_temp.bestand(k);
    v_ok := pg_temp.datei(k, '2026-11-02', v_start, true);
    IF v_ok IS NULL THEN RETURN 0; END IF;
    IF EXISTS (SELECT 1 FROM t_z WHERE d >= '2026-11-02') THEN
        v_s1 := pg_temp.bestand(k);
        v_ok := pg_temp.datei(k, '2026-12-02', v_start, v_ok, CASE s WHEN 'teil' THEN '2026-11-02'::date ELSE '-infinity' END);
        IF v_ok IS NULL THEN RETURN 0; END IF;
    END IF;
    SELECT count(*) INTO v_n FROM finance.corporate_actions c JOIN finance.transactions t ON t.id = c.transaction_id WHERE t.bank_statement_id IS NOT NULL;
    INSERT INTO t_fail SELECT fall.k, 'E6 Verhaeltnis ' || trim_scale(c.ratio_new) || ':' || trim_scale(c.ratio_old)
    FROM finance.corporate_actions c JOIN finance.transactions t ON t.id = c.transaction_id
    WHERE t.bank_statement_id IS NOT NULL AND c.kind = 'split' AND c.ratio_new / c.ratio_old <> CASE WHEN m = 'merge_bar' THEN 0.25 WHEN m = 'merge' THEN CASE WHEN s = 'neu' AND f = 1 THEN 0.2 ELSE 0.1 END
                                                                                                 WHEN s = 'neu' AND f = 1 THEN 5 ELSE 10 END;
    IF p = 'sparplan' AND EXISTS (SELECT 1 FROM finance.recurring_payment_skips x JOIN finance.savings_plans y ON y.recurring_payment_id = x.recurring_payment_id WHERE y.name = '__pc_Plan__') THEN
        INSERT INTO t_fail VALUES (k, 'E7 Termin uebersprungen'); END IF;
    IF p = 'sparplan' AND finance.fn_savings_plan_next_execution('{"savings_plan_name":"__pc_Plan__"}')->>'due_date' = '2026-10-05' THEN
        INSERT INTO t_fail VALUES (k, 'E8 der gesperrte Termin zuerst'); END IF;
    IF v_s1 IS NOT NULL THEN
        v := finance.fn_void_bank_statement(jsonb_build_object('account_id', pg_temp.konto(k, 'Cash')));
        IF pg_temp.bestand(k) <> v_s1 THEN INSERT INTO t_fail VALUES (k, 'E4 Datei 2: ' || v_s1 || ' -> ' || pg_temp.bestand(k) || ' ' || COALESCE(v->>'reason', '')); RETURN v_n; END IF;
    END IF;
    IF v_ok THEN INSERT INTO t_glatt VALUES (k); END IF;
    v := finance.fn_void_bank_statement(jsonb_build_object('account_id', pg_temp.konto(k, 'Cash')));
    IF pg_temp.bestand(k) <> v_s0 THEN INSERT INTO t_fail VALUES (k, 'E4: ' || v_s0 || ' -> ' || pg_temp.bestand(k) || ' ' || COALESCE(v->>'reason', '')); END IF;
    RETURN v_n;
END $$;

DO $$
DECLARE c RECORD; v_nr int := 0; v_glatt int := 0; v_n int; v_was text; v_fail text[] := '{}'; v_zahl jsonb := '{}'; v_wenig text;
BEGIN
    FOR c IN
        -- jede Massnahme mit jeder Zeile davor und jedem Chat-Eintrag, das Storno mit den vier Zeilen davor, die den Bestand unterschiedlich zaehlen; eine oder zwei Dateien und der Verkauf danach wechseln sich ab
        SELECT m, p, s, h, 1 + (o % 2)::int AS f, (o / 2) % 2 = 0 AS n, '-' AS leer FROM (
                 SELECT m, p, s, h, row_number() OVER (ORDER BY m, s, h, p) + dense_rank() OVER (ORDER BY m, s, h) AS o
                 FROM unnest(ARRAY['split', 'merge', 'isin', 'isin_split', 'spin_off', 'write_off']) AS m(m)
                 CROSS JOIN unnest(ARRAY['-', 'buy', 'sell', 'unbuchbar', 'unbekannt', 'neue_isin', 'ohne_isin']) AS p(p)
                 CROSS JOIN unnest(ARRAY['-', 'storno', 'neu']) AS s(s)
                 CROSS JOIN unnest(ARRAY['-', 'gleich', 'anders']) AS h(h)
                 WHERE (s = '-' OR m IN ('split', 'merge') AND p IN ('-', 'buy', 'unbekannt', 'ohne_isin')) AND (m <> 'write_off' OR (h = 'gleich' AND p <> '-')) AND (h <> 'anders' OR m IN ('split', 'merge'))) x
        -- dieselbe Massnahme storniert und neu gebucht, am selben oder an einem anderen Tag
        UNION ALL SELECT m, '-', s, h, f, f = 1, '-' FROM unnest(ARRAY['split', 'merge']) m, unnest(ARRAY['anderer_tag', 'gleicher_tag']) s,
                                                        unnest(ARRAY['-', 'gleich', 'anders']) h, generate_series(1, 2) f
        -- zwei Massnahmen kurz nacheinander, in einer Datei oder in zweien
        UNION ALL SELECT m, p, '-', h, f, p <> 'buy', '-' FROM unnest(ARRAY['split_dann_isin', 'isin_dann_split']) m, unnest(ARRAY['-', 'buy', 'sell', 'ohne_isin']) p,
                                                        unnest(ARRAY['-', 'gleich']) h, generate_series(1, 2) f WHERE h = '-' OR m = 'split_dann_isin'
        UNION ALL SELECT m, p, 'teil', '-', 2, p = 'buy', '-' FROM unnest(ARRAY['split', 'isin_split']) m, unnest(ARRAY['-', 'buy', 'sell']) p
        UNION ALL SELECT 'merge_bar', p, '-', '-', f, p = '-', '-' FROM unnest(ARRAY['-', 'unbekannt']) p, generate_series(1, 2) f
        UNION ALL SELECT m, 'buy', '-', h, 1, h = '-', leer FROM unnest(ARRAY['split', 'merge', 'isin', 'isin_split', 'spin_off']) m,
                                                        unnest(ARRAY['-', 'gleich']) h, unnest(ARRAY['davor', 'danach']) leer
        UNION ALL SELECT m, p, '-', h, 2, h = '-', '-' FROM unnest(ARRAY['split', 'merge', 'isin', 'isin_split']) m, unnest(ARRAY['spaet', 'beide_spaet']) p, unnest(ARRAY['-', 'gleich']) h
        UNION ALL SELECT m, 'sparplan', '-', h, 1, true, '-' FROM unnest(ARRAY['split', 'merge', 'isin', 'isin_split', 'spin_off']) m, unnest(ARRAY['-', 'gleich']) h
    LOOP
        v_nr := v_nr + 1;
        BEGIN
            v_n := pg_temp.fall('t', c.m, c.p, c.f, c.s, c.h, c.n, c.leer);
            RAISE EXCEPTION USING ERRCODE = 'PC001', MESSAGE = COALESCE((SELECT string_agg(was, ' // ') FROM t_fail), (SELECT 'glatt' FROM t_glatt), '');
        EXCEPTION WHEN SQLSTATE 'PC001' THEN
            v_was := NULLIF(SQLERRM, '');
        END;
        -- gebucht zaehlt, was ganz gebucht ist: bei zwei Massnahmen beide
        IF v_n >= (CASE WHEN c.m LIKE '%\_dann\_%' AND c.h = '-' THEN 2 ELSE 1 END) THEN v_zahl := v_zahl || jsonb_build_object(c.m, COALESCE((v_zahl->>c.m)::int, 0) + 1); END IF;
        IF v_was = 'glatt' THEN v_glatt := v_glatt + 1; CONTINUE; END IF;
        IF v_was IS NOT NULL THEN
            v_fail := v_fail || (concat_ws(' ', c.m, 'davor:' || c.p, 'Dateien:' || c.f, 'Storno:' || c.s, 'Chat:' || c.h, 'Verkauf:' || c.n, 'leer:' || c.leer) || ' => ' || v_was);
        END IF;
    END LOOP;
    -- sonst bestuende auch eine Regel, die alles oder eine Massnahme immer nur nennt
    SELECT string_agg(m || ' nur ' || COALESCE(v_zahl->>m, '0') || ' mal gebucht', ', ') INTO v_wenig
    FROM unnest(ARRAY['split', 'merge', 'isin', 'isin_split', 'spin_off', 'split_dann_isin', 'isin_dann_split']) m WHERE COALESCE((v_zahl->>m)::int, 0) < 5;
    IF v_wenig IS NOT NULL THEN v_fail := v_fail || v_wenig; END IF;
    IF v_glatt < v_nr / 4 THEN v_fail := v_fail || ('nur ' || v_glatt || ' Faelle ohne Vorbehalt'); END IF;
    IF cardinality(v_fail) > 0 THEN
        RAISE EXCEPTION 'FAIL [% von % Faellen]: %', cardinality(v_fail), v_nr, array_to_string(v_fail, E' \u00a6 ');
    END IF;
    RAISE NOTICE 'PASS [% Faelle, % ohne Vorbehalt, gebucht %]', v_nr, v_glatt, v_zahl;
END $$;
ROLLBACK;
