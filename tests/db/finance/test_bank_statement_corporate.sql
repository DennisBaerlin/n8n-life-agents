-- ============================================================
-- test_bank_statement_corporate -- Stornos und Kapitalmassnahmen einer Bank-Datei im Monats-Check
--   Durchstich je Fall: Vorschau -> Buchen; geprueft werden Bestand mit Einstand, der Rest, was die Karte nennt, und ob die Ruecknahme
--   des Auszugs den Stand davor herstellt. core.fn_today liest einen Wert der Transaktion (der ROLLBACK nimmt das zurueck).
--   Alle Werte erfunden.
-- ============================================================
BEGIN;
CREATE OR REPLACE FUNCTION core.fn_today(p_at timestamptz DEFAULT pg_catalog.now()) RETURNS date LANGUAGE sql STABLE AS $$
    SELECT COALESCE(NULLIF(current_setting('t_bc.today', true), '')::date, (p_at AT TIME ZONE pg_catalog.current_setting('TimeZone'))::date);
$$;
CREATE TEMP TABLE t_z (n serial, k text, d date, r jsonb) ON COMMIT DROP;
CREATE FUNCTION pg_temp.uhr(p_d text) RETURNS void LANGUAGE sql AS $$ SELECT set_config('t_bc.today', p_d, true) $$;
CREATE FUNCTION pg_temp.konto(k text, was text DEFAULT 'Cash') RETURNS int LANGUAGE sql AS $$ SELECT id FROM finance.accounts WHERE name = '__bc_' || k || '_' || was || '__' $$;
CREATE FUNCTION pg_temp.ok(p_was text, v jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
    IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP [%]: %', p_was, v; END IF;
    RETURN v;
END $$;
CREATE FUNCTION pg_temp.kauf(k text, p_d text, p_stk text, p_kurs numeric, p_isin text DEFAULT 'XS00TESTAAA1', p_name text DEFAULT 'Muster AG') RETURNS int LANGUAGE sql AS $$
    SELECT (pg_temp.ok('Kauf ' || k, finance.fn_book_stock_buy(jsonb_build_object('depot_id', pg_temp.konto(k, 'Depot'), 'settlement_id', pg_temp.konto(k), 'quote_currency', 'EUR',
        'isin', p_isin, 'name', p_name, 'shares', p_stk, 'price_per_share', p_kurs, 'transaction_date', p_d)))->>'holding_id')::int $$;
-- Konto 2000, dazu 10 Stueck zu 100 (Kontostand 1000)
CREATE FUNCTION pg_temp.start(k text, p_stk text DEFAULT '10') RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pg_temp.uhr('2026-10-01');
    PERFORM pg_temp.ok('Konto ' || k, finance.fn_create_account(jsonb_build_object('name', '__bc_' || k || '_Cash__', 'account_type', 'cash', 'currency', 'EUR',
        'bank', 'Trade Republic', 'opening_balance', 2000, 'opening_balance_date', '2026-09-01')));
    PERFORM pg_temp.ok('Depot ' || k, finance.fn_create_account(jsonb_build_object('name', '__bc_' || k || '_Depot__', 'account_type', 'stocks_depot', 'currency', 'EUR',
        'settlement_id', pg_temp.konto(k))));
    PERFORM pg_temp.kauf(k, '2026-09-10', p_stk, 1000 / p_stk::numeric);
    PERFORM pg_temp.ok('Abgleich ' || k, finance.fn_reconcile_account(jsonb_build_object('account_id', pg_temp.konto(k), 'confirmed_balance', 1000, 'reconciliation_date', '2026-10-01')));
    PERFORM pg_temp.uhr('2026-10-31');
END $$;
CREATE FUNCTION pg_temp.massnahme(k text, p jsonb) RETURNS jsonb LANGUAGE sql AS $$
    SELECT pg_temp.ok('Massnahme ' || k, finance.fn_book_corporate_action(p || jsonb_build_object('holding_id',
        (SELECT min(id) FROM finance.depot_holdings WHERE account_id = pg_temp.konto(k, 'Depot'))))) $$;
-- Zeile der Datei; p_gemeldet: Tag, an dem die Bank sie schrieb (sonst der Buchungstag)
CREATE FUNCTION pg_temp.z(k text, p_d text, p_typ text, p_stk text, p_betrag text, p_isin text DEFAULT 'XS00TESTAAA1', p_name text DEFAULT 'Muster AG', p_gemeldet text DEFAULT NULL)
RETURNS void LANGUAGE sql AS $$
    INSERT INTO t_z (k, d, r)
    SELECT k, COALESCE(p_gemeldet, p_d)::date, jsonb_build_array(COALESCE(p_gemeldet, p_d) || 'T10:00:00Z', p_d, 'DEFAULT',
        CASE WHEN p_typ LIKE 'BUY%' OR p_typ LIKE 'SELL%' THEN 'TRADING' WHEN p_typ IN ('CARD_TRANSACTION', 'DIVIDEND') THEN 'CASH' ELSE 'CORPORATE_ACTION' END, p_typ,
        CASE WHEN p_typ = 'CARD_TRANSACTION' THEN '' ELSE 'STOCK' END, p_name, CASE WHEN p_typ = 'CARD_TRANSACTION' THEN '' ELSE p_isin END, p_stk, '', p_betrag, '', '', 'EUR',
        '', '', '', '', 'bc-' || k || '-' || (SELECT count(*) FROM t_z), '', '', '', '') $$;
CREATE FUNCTION pg_temp.bestand(k text) RETURNS text LANGUAGE sql AS $$
    SELECT COALESCE(string_agg(right(h.isin, 4) || ' ' || trim_scale(h.shares) || CASE WHEN h.shares > 0 THEN ' zu ' || trim_scale(round(h.average_purchase_price, 4)) ELSE '' END, ', ' ORDER BY h.id), 'leer')
    FROM finance.depot_holdings h WHERE h.account_id = pg_temp.konto(k, 'Depot') $$;
-- Monats-Check mit allen bis p_d gemeldeten Zeilen; der App-Stand passt zur Datei.
-- Ergebnis: Bestand | Rest | neue Kaeufe/Verkaeufe | was die Karte zu Stornos und Massnahmen sagt | gesperrt | unbekannt
CREATE FUNCTION pg_temp.monat(k text, p_d text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE v_p jsonb; v jsonb; v_a jsonb; v_saldo numeric; v_corp text;
BEGIN
    PERFORM pg_temp.uhr(p_d);
    SELECT 1000 + COALESCE(sum(NULLIF(r->>10, '')::numeric), 0) INTO v_saldo FROM t_z WHERE t_z.k = monat.k AND d <= p_d::date;
    SELECT jsonb_build_object('source', 'file', 'account_name', '__bc_' || monat.k || '_Cash__', 'closing_balance', v_saldo::text, 'table', jsonb_build_object('rows',
        jsonb_build_array('["datetime","date","account_type","category","type","asset_class","name","symbol","shares","price","amount","fee","tax","currency","original_amount","original_currency","fx_rate","description","transaction_id","counterparty_name","counterparty_iban","payment_reference","mcc_code"]'::jsonb)
        || jsonb_agg(z.r ORDER BY z.n))) INTO v_p FROM t_z z WHERE z.k = monat.k AND z.d <= p_d::date;
    v := finance.fn_statement_prepare(v_p);
    IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [% Vorschau]: %', k, v; END IF;
    PERFORM set_config('t_bc.karte', (v->'card_lines')::text, true);
    SELECT string_agg(replace(c->'value'->'params'->'what'->>'value', 'finance.value.corporate_', '')
                      || COALESCE(':' || replace(c->'value'->'params'->'why'->>'value', 'finance.value.corporate_why_', ''), ''), ' ')
    INTO v_corp FROM jsonb_array_elements(v->'card_lines') c WHERE c->'value'->>'value' LIKE 'finance.tpl.statement_corporate%';
    IF v->'card_lines' @> '[{"value":"finance.note.statement_booked_over_split"}]' THEN v_corp := concat_ws(' ', v_corp, 'booked_over_split'); END IF;
    v_a := finance.fn_apply_bank_statement(v_p || jsonb_build_object('fingerprint', v->>'fingerprint'));
    IF (v_a->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [% buchen]: %', k, v_a; END IF;
    RETURN pg_temp.bestand(k) || ' | Rest ' || trim_scale((v->>'lump')::numeric)
        || ' | ' || COALESCE((SELECT string_agg(x->>'kind', ' ') FROM jsonb_array_elements((v->'trades') || (v->'matched')) x), '-') || ' | ' || COALESCE(v_corp, '-')
        || ' | ' || COALESCE((SELECT string_agg(x->>'reason', ' ') FROM jsonb_array_elements(v->'trades_blocked') x), '-') || ' | ' || jsonb_array_length(v->'export_unknown');
END $$;
CREATE FUNCTION pg_temp.gleich(p_was text, ist text, soll text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    IF ist IS DISTINCT FROM soll THEN RAISE EXCEPTION 'FAIL [%]: soll %, ist %', p_was, soll, ist; END IF;
    RAISE NOTICE 'PASS [%]', p_was;
END $$;
-- der Auszug zurueck: Bestand wie davor
CREATE FUNCTION pg_temp.zurueck(p_was text, k text, soll text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v jsonb := finance.fn_void_bank_statement(jsonb_build_object('account_id', pg_temp.konto(k)));
BEGIN
    PERFORM pg_temp.gleich(p_was || ' Ruecknahme', (v->>'ok') || ' ' || pg_temp.bestand(k) || COALESCE(' ' || (v->>'reason'), ''), 'true ' || soll);
END $$;

-- ---------- 1. Stornierte Kaeufe und Verkaeufe ----------
DO $$
DECLARE v jsonb;
BEGIN
    PERFORM pg_temp.start('s1');
    PERFORM pg_temp.z('s1', '2026-10-10', 'BUY', '2', '-260'), pg_temp.z('s1', '2026-10-10', 'BUY_CANCELLED', '-2', '260', p_gemeldet => '2026-10-12');
    PERFORM pg_temp.gleich('1a Kauf storniert', pg_temp.monat('s1', '2026-11-02'), 'AAA1 10 zu 100 | Rest 0 | - | - | - | 0');

    PERFORM pg_temp.start('s2');
    PERFORM pg_temp.z('s2', '2026-10-10', 'SELL', '-2', '260'), pg_temp.z('s2', '2026-10-10', 'SELL_CANCELLED', '2', '-260', p_gemeldet => '2026-10-12'),
            pg_temp.z('s2', '2026-10-10', 'SELL', '-2', '262', p_gemeldet => '2026-10-12');
    PERFORM pg_temp.gleich('1b Verkauf neu gebucht', pg_temp.monat('s2', '2026-11-02'), 'AAA1 8 zu 100 | Rest 0 | sell | - | - | 0');
    PERFORM pg_temp.zurueck('1b', 's2', 'AAA1 10 zu 100');

    -- von Hand eingetragen, die Bank hat ihn storniert: bleibt stehen, wird genannt
    PERFORM pg_temp.start('s3'); PERFORM pg_temp.kauf('s3', '2026-10-10', '2', 130);
    PERFORM pg_temp.z('s3', '2026-10-10', 'BUY', '2', '-260'), pg_temp.z('s3', '2026-10-10', 'BUY_CANCELLED', '-2', '260', p_gemeldet => '2026-10-12');
    PERFORM pg_temp.gleich('1c Eintrag von Hand', pg_temp.monat('s3', '2026-11-02'), 'AAA1 12 zu 105 | Rest 260 | - | cancelled:cancelled | - | 0');

    -- von Hand eingetragen und von der Bank gleich neu gebucht: der Eintrag gehoert zur Neubuchung
    PERFORM pg_temp.start('s4');
    v := pg_temp.ok('Verkauf', finance.fn_book_stock_sell(jsonb_build_object('settlement_id', pg_temp.konto('s4'), 'quote_currency', 'EUR', 'shares', '2', 'price_per_share', 130,
             'transaction_date', '2026-10-10', 'holding_id', (SELECT id FROM finance.depot_holdings WHERE account_id = pg_temp.konto('s4', 'Depot')))));
    PERFORM pg_temp.z('s4', '2026-10-10', 'SELL', '-2', '260'), pg_temp.z('s4', '2026-10-10', 'SELL_CANCELLED', '2', '-260', p_gemeldet => '2026-10-12'),
            pg_temp.z('s4', '2026-10-10', 'SELL', '-2', '260', p_gemeldet => '2026-10-12');
    PERFORM pg_temp.gleich('1d Eintrag deckt die Neubuchung', pg_temp.monat('s4', '2026-11-02'), 'AAA1 8 zu 100 | Rest 0 | - | - | - | 0');

    -- das Storno meldet die Bank erst im naechsten Monat, mit dem alten Tag
    PERFORM pg_temp.start('s5');
    PERFORM pg_temp.z('s5', '2026-10-10', 'BUY', '2', '-260');
    PERFORM pg_temp.gleich('1e Monat 1', pg_temp.monat('s5', '2026-11-02'), 'AAA1 12 zu 105 | Rest 0 | buy | - | - | 0');
    PERFORM pg_temp.z('s5', '2026-10-10', 'BUY_CANCELLED', '-2', '260', p_gemeldet => '2026-11-05');
    PERFORM pg_temp.gleich('1e Monat 2', pg_temp.monat('s5', '2026-12-02'), 'AAA1 12 zu 105 | Rest 260 | - | cancelled:cancelled | - | 0');
END $$;

-- ---------- 2. Splits ----------
DO $$
DECLARE v text;
BEGIN
    PERFORM pg_temp.start('k1');
    PERFORM pg_temp.z('k1', '2026-10-10', 'SPLIT', '90', ''), pg_temp.z('k1', '2026-10-15', 'SELL', '-50', '650');
    PERFORM pg_temp.gleich('2a Split und Verkauf', pg_temp.monat('k1', '2026-11-02'), 'AAA1 50 zu 10 | Rest 0 | sell | split | - | 0');
    PERFORM pg_temp.gleich('2a dieselbe Datei spaeter', pg_temp.monat('k1', '2026-12-02'), 'AAA1 50 zu 10 | Rest 0 | - | - | - | 0');
    PERFORM finance.fn_void_bank_statement(jsonb_build_object('account_id', pg_temp.konto('k1')));
    PERFORM pg_temp.zurueck('2a', 'k1', 'AAA1 10 zu 100');

    PERFORM pg_temp.start('k2'); PERFORM pg_temp.massnahme('k2', '{"kind":"split","ratio_new":"10","ratio_old":"1","action_date":"2026-10-13"}');
    PERFORM pg_temp.z('k2', '2026-10-10', 'SPLIT', '90', '');
    PERFORM pg_temp.gleich('2b schon im Chat eingetragen', pg_temp.monat('k2', '2026-11-02'), 'AAA1 100 zu 10 | Rest 0 | - | split:already | - | 0');

    -- 20 Stueck, die Bank legte 10 dazu: 3:2, oder ein 2:1, das schon eingerechnet ist
    PERFORM pg_temp.start('k3', '20');
    PERFORM pg_temp.z('k3', '2026-10-10', 'SPLIT', '10', '');
    PERFORM pg_temp.gleich('2c zwei Deutungen', pg_temp.monat('k3', '2026-11-02'), 'AAA1 20 zu 50 | Rest 0 | - | split:unclear | - | 0');

    PERFORM pg_temp.start('k4');
    PERFORM pg_temp.z('k4', '2026-10-10', 'SPLIT', '90', ''), pg_temp.z('k4', '2026-10-10', 'SPLIT_CANCELLED', '-90', '', p_gemeldet => '2026-10-14'),
            pg_temp.z('k4', '2026-10-10', 'SPLIT', '40', '', p_gemeldet => '2026-10-14');
    PERFORM pg_temp.gleich('2d Storno und Neubuchung', pg_temp.monat('k4', '2026-11-02'), 'AAA1 50 zu 20 | Rest 0 | - | split | - | 0');

    PERFORM pg_temp.start('k5');
    PERFORM pg_temp.z('k5', '2026-10-10', 'SPLIT', '-7.5', '');
    PERFORM pg_temp.gleich('2e Zusammenlegung', pg_temp.monat('k5', '2026-11-02'), 'AAA1 2.5 zu 400 | Rest 0 | - | merge | - | 0');

    -- spaet gemeldet, Tag im schon bestaetigten Zeitraum
    PERFORM pg_temp.start('k6');
    PERFORM pg_temp.z('k6', '2026-10-05', 'CARD_TRANSACTION', '', '-10', p_name => 'Ahornmarkt');
    v := pg_temp.monat('k6', '2026-11-02');
    PERFORM pg_temp.z('k6', '2026-10-20', 'SPLIT', '90', '', p_gemeldet => '2026-11-05');
    PERFORM pg_temp.gleich('2f spaet gemeldet', pg_temp.monat('k6', '2026-12-02'), 'AAA1 100 zu 10 | Rest 0 | - | split | - | 0');
    PERFORM pg_temp.gleich('2f Tag der Massnahme', (SELECT string_agg(c.action_date::text, ' ') FROM finance.corporate_actions c JOIN finance.depot_holdings h ON h.id = c.holding_id
                                                    WHERE h.account_id = pg_temp.konto('k6', 'Depot')), '2026-10-20');
    PERFORM pg_temp.start('k7');
    PERFORM pg_temp.z('k7', '2026-09-20', 'SPLIT', '90', '', p_gemeldet => '2026-10-06');
    PERFORM pg_temp.gleich('2g gemeldet nach dem letzten Abgleich, ohne frueheren Auszug', pg_temp.monat('k7', '2026-11-02'), 'AAA1 100 zu 10 | Rest 0 | - | split | - | 0');

    -- am selben Tag gehandelt: davor oder danach?
    PERFORM pg_temp.start('k8');
    PERFORM pg_temp.z('k8', '2026-10-10', 'SPLIT', '90', ''), pg_temp.z('k8', '2026-10-10', 'BUY', '1', '-13');
    PERFORM pg_temp.gleich('2h Kauf am Split-Tag', pg_temp.monat('k8', '2026-11-02'), 'AAA1 11 zu 92.0909 | Rest 0 | buy | split:unclear | - | 0');

    -- der Verkauf davor zaehlt alte Stuecke, auch wenn danach zusammengelegt wird
    PERFORM pg_temp.start('k9');
    PERFORM pg_temp.z('k9', '2026-10-05', 'SELL', '-6', '780'), pg_temp.z('k9', '2026-10-10', 'SPLIT', '-3', '');
    PERFORM pg_temp.gleich('2i Verkauf vor der Zusammenlegung', pg_temp.monat('k9', '2026-11-02'), 'AAA1 1 zu 400 | Rest 0 | sell | merge | - | 0');

    -- drei Kaeufe, je auf 8 Stellen gerundet: der Split vervielfacht den Rundungsrest, verkauft wird trotzdem alles
    PERFORM pg_temp.start('k10');
    PERFORM pg_temp.z('k10', '2026-10-02', 'BUY', '0.1111111149', '-10', 'XS00TESTCCC3', 'Ulmen AG'), pg_temp.z('k10', '2026-10-03', 'BUY', '0.1111111149', '-10', 'XS00TESTCCC3', 'Ulmen AG'),
            pg_temp.z('k10', '2026-10-04', 'BUY', '0.1111111149', '-10', 'XS00TESTCCC3', 'Ulmen AG'), pg_temp.z('k10', '2026-10-10', 'SPLIT', '9.6666669963', '', 'XS00TESTCCC3', 'Ulmen AG'),
            pg_temp.z('k10', '2026-10-15', 'SELL', '-10.000000341', '40', 'XS00TESTCCC3', 'Ulmen AG');
    PERFORM pg_temp.gleich('2j Rundungsrest', pg_temp.monat('k10', '2026-11-02'), 'AAA1 10 zu 100, CCC3 0 | Rest 0 | buy buy buy sell | split | - | 0');
    -- dasselbe, der Verkauf erst in der naechsten Datei
    PERFORM pg_temp.start('k11');
    PERFORM pg_temp.z('k11', '2026-10-02', 'BUY', '0.1111111149', '-10', 'XS00TESTCCC3', 'Ulmen AG'), pg_temp.z('k11', '2026-10-03', 'BUY', '0.1111111149', '-10', 'XS00TESTCCC3', 'Ulmen AG'),
            pg_temp.z('k11', '2026-10-04', 'BUY', '0.1111111149', '-10', 'XS00TESTCCC3', 'Ulmen AG'), pg_temp.z('k11', '2026-10-10', 'SPLIT', '9.6666669963', '', 'XS00TESTCCC3', 'Ulmen AG');
    v := pg_temp.monat('k11', '2026-11-02');
    PERFORM pg_temp.z('k11', '2026-11-15', 'SELL', '-10.000000341', '40', 'XS00TESTCCC3', 'Ulmen AG');
    PERFORM pg_temp.gleich('2k Rundungsrest, Verkauf spaeter', pg_temp.monat('k11', '2026-12-02'), 'AAA1 10 zu 100, CCC3 0 | Rest 0 | sell | - | - | 0');
END $$;

-- ---------- 3. Neue ISIN ----------
DO $$
BEGIN
    PERFORM pg_temp.start('i1');
    PERFORM pg_temp.z('i1', '2026-10-10', 'SPLIT', '-10', ''), pg_temp.z('i1', '2026-10-10', 'SPLIT', '100', '', 'XS00TESTBBB2', 'Muster AG neu'),
            pg_temp.z('i1', '2026-10-15', 'SELL', '-50', '650', 'XS00TESTBBB2', 'Muster AG neu');
    PERFORM pg_temp.gleich('3a Split mit neuer ISIN', pg_temp.monat('i1', '2026-11-02'), 'BBB2 50 zu 10 | Rest 0 | sell | split | - | 0');
    PERFORM pg_temp.zurueck('3a', 'i1', 'AAA1 10 zu 100');

    PERFORM pg_temp.start('i2');
    PERFORM pg_temp.z('i2', '2026-10-05', 'BUY', '1', '-122'), pg_temp.z('i2', '2026-10-10', 'ISIN_CHANGE', '-11', ''),
            pg_temp.z('i2', '2026-10-10', 'ISIN_CHANGE', '11', '', 'XS00TESTBBB2', 'Muster AG neu'), pg_temp.z('i2', '2026-10-15', 'BUY', '2', '-274', 'XS00TESTBBB2', 'Muster AG neu');
    PERFORM pg_temp.gleich('3b Wechsel zwischen zwei Kaeufen', pg_temp.monat('i2', '2026-11-02'), 'BBB2 13 zu 107.3846 | Rest 0 | buy buy | isin_change | - | 0');
    PERFORM pg_temp.zurueck('3b', 'i2', 'AAA1 10 zu 100');

    -- der Nutzer hat die Kennung selbst geaendert, die Datei nennt noch beide
    PERFORM pg_temp.start('i3');
    PERFORM pg_temp.ok('Kennung', finance.fn_set_holding(jsonb_build_object('holding_id', (SELECT id FROM finance.depot_holdings WHERE account_id = pg_temp.konto('i3', 'Depot')), 'isin', 'XS00TESTBBB2')));
    PERFORM pg_temp.z('i3', '2026-10-05', 'BUY', '1', '-100'), pg_temp.z('i3', '2026-10-10', 'ISIN_CHANGE', '-11', ''), pg_temp.z('i3', '2026-10-10', 'ISIN_CHANGE', '11', '', 'XS00TESTBBB2', 'Muster AG neu');
    PERFORM pg_temp.gleich('3c von Hand geaendert', pg_temp.monat('i3', '2026-11-02'), 'BBB2 11 zu 100 | Rest 0 | buy | isin_change:already | - | 0');

    PERFORM pg_temp.start('i4'); PERFORM pg_temp.massnahme('i4', '{"kind":"isin_change","new_isin":"XS00TESTBBB2","action_date":"2026-10-10"}');
    PERFORM pg_temp.z('i4', '2026-10-10', 'ISIN_CHANGE', '-10', ''), pg_temp.z('i4', '2026-10-10', 'ISIN_CHANGE', '10', '', 'XS00TESTBBB2', 'Muster AG neu'),
            pg_temp.z('i4', '2026-10-15', 'BUY', '2', '-200', 'XS00TESTBBB2', 'Muster AG neu');
    PERFORM pg_temp.gleich('3d im Chat eingetragen', pg_temp.monat('i4', '2026-11-02'), 'BBB2 12 zu 100 | Rest 0 | buy | isin_change:already | - | 0');

    -- die Bank nimmt nicht den ganzen Bestand: nur nennen, der Kauf unter der neuen ISIN bleibt eine eigene Position
    PERFORM pg_temp.start('i5');
    PERFORM pg_temp.z('i5', '2026-10-10', 'ISIN_CHANGE', '-9', ''), pg_temp.z('i5', '2026-10-10', 'ISIN_CHANGE', '9', '', 'XS00TESTBBB2', 'Muster AG neu'),
            pg_temp.z('i5', '2026-10-15', 'BUY', '2', '-200', 'XS00TESTBBB2', 'Muster AG neu');
    PERFORM pg_temp.gleich('3e nur ein Teil', pg_temp.monat('i5', '2026-11-02'), 'AAA1 10 zu 100, BBB2 2 zu 100 | Rest 0 | buy | isin_change:unclear | - | 0');

    -- Kauf, neue ISIN und Verkauf in einer Datei
    PERFORM pg_temp.start('i6');
    PERFORM pg_temp.z('i6', '2026-10-05', 'BUY', '4', '-200', 'XS00TESTCCC3', 'Ulmen AG'), pg_temp.z('i6', '2026-10-10', 'ISIN_CHANGE', '-4', '', 'XS00TESTCCC3', 'Ulmen AG'),
            pg_temp.z('i6', '2026-10-10', 'ISIN_CHANGE', '4', '', 'XS00TESTDDD4', 'Ulmen SE'), pg_temp.z('i6', '2026-10-15', 'SELL', '-1', '60', 'XS00TESTDDD4', 'Ulmen SE');
    PERFORM pg_temp.gleich('3f alles in einer Datei', pg_temp.monat('i6', '2026-11-02'), 'AAA1 10 zu 100, DDD4 3 zu 50 | Rest 0 | buy sell | isin_change | - | 0');
    PERFORM pg_temp.zurueck('3f', 'i6', 'AAA1 10 zu 100, CCC3 0');

    -- zwei Massnahmen nacheinander: erst Split, vier Wochen spaeter die neue ISIN
    PERFORM pg_temp.start('i7');
    PERFORM pg_temp.z('i7', '2026-10-02', 'SPLIT', '10', '', 'XS00TESTCCC3', 'Ulmen AG'), pg_temp.z('i7', '2026-10-02', 'SPLIT', '90', ''),
            pg_temp.z('i7', '2026-10-28', 'MERGER', '-100', ''), pg_temp.z('i7', '2026-10-28', 'MERGER', '50', '', 'XS00TESTBBB2', 'Muster AG neu'),
            pg_temp.z('i7', '2026-10-30', 'SELL', '-10', '200', 'XS00TESTBBB2', 'Muster AG neu');
    PERFORM pg_temp.gleich('3g Split, dann Umtausch', pg_temp.monat('i7', '2026-11-02'), 'BBB2 40 zu 20 | Rest 0 | sell | split isin_change split:unclear | - | 0');
    PERFORM pg_temp.zurueck('3g', 'i7', 'AAA1 10 zu 100');
END $$;

-- ---------- 4. Abspaltung, Unbekanntes ----------
DO $$
BEGIN
    PERFORM pg_temp.start('a1');
    PERFORM pg_temp.z('a1', '2026-10-10', 'UNBUNDLING', '2.5', '', 'XS00TESTCCC3', 'Muster Tochter');
    PERFORM pg_temp.gleich('4a Abspaltung', pg_temp.monat('a1', '2026-11-02'), 'AAA1 10 zu 100, CCC3 2.5 zu 0 | Rest 0 | - | spin_off | - | 0');
    PERFORM pg_temp.start('a2');
    PERFORM pg_temp.z('a2', '2026-10-10', 'UNBUNDLING', '2.5', '', 'XS00TESTCCC3', 'Muster Tochter'), pg_temp.z('a2', '2026-10-15', 'SELL', '-2.5', '50', 'XS00TESTCCC3', 'Muster Tochter');
    PERFORM pg_temp.gleich('4b und verkauft', pg_temp.monat('a2', '2026-11-02'), 'AAA1 10 zu 100, CCC3 0 | Rest 0 | sell | spin_off | - | 0');
    -- dieselbe Aktie bewegt die Bank schon vor der Abspaltung: die Reihenfolge ist unklar, nichts wird eingetragen
    PERFORM pg_temp.start('a4');
    PERFORM pg_temp.z('a4', '2026-10-10', 'ISIN_CHANGE', '-2.5', '', 'XS00TESTCCC3', 'Muster Tochter'), pg_temp.z('a4', '2026-10-12', 'UNBUNDLING', '2.5', '', 'XS00TESTCCC3', 'Muster Tochter');
    PERFORM pg_temp.gleich('4d Abspaltung nach einer Umbuchung', pg_temp.monat('a4', '2026-11-02'), 'AAA1 10 zu 100 | Rest 0 | - | isin_change:unclear spin_off:unclear | - | 0');
    PERFORM pg_temp.start('a3');
    PERFORM pg_temp.z('a3', '2026-10-10', 'CAPITAL_INCR_CASH', '10', '', 'XS00TESTRRR5', 'Muster Bezugsrecht');
    PERFORM pg_temp.gleich('4c Bezugsrecht nur nennen', pg_temp.monat('a3', '2026-11-02'), 'AAA1 10 zu 100 | Rest 0 | - | - | - | 1');
END $$;

-- ---------- 5. Zeilen aus der Zeit vor einer Massnahme, genaue Stueckzahl der Bank ----------
DO $$
DECLARE v jsonb;
BEGIN
    PERFORM pg_temp.start('v1'); PERFORM pg_temp.massnahme('v1', '{"kind":"split","ratio_new":"10","ratio_old":"1","action_date":"2026-10-20"}');
    PERFORM pg_temp.z('v1', '2026-10-10', 'BUY', '1', '-120');
    PERFORM pg_temp.gleich('5a Kauf vor dem Split', pg_temp.monat('v1', '2026-11-02'), 'AAA1 100 zu 10 | Rest -120 | - | - | corporate_action_after | 0');

    PERFORM pg_temp.start('v2');
    PERFORM pg_temp.ok('Sparplan', finance.fn_create_savings_plan(jsonb_build_object('name', '__bc_v2_Plan__', 'depot_name', '__bc_v2_Depot__', 'isin', 'XS00TESTAAA1', 'security_name', 'Muster AG',
        'amount', 120, 'schedule_interval', 1, 'schedule_unit', 'month', 'schedule_day_of_month', 10, 'first_payment_date', '2026-10-10')));
    PERFORM pg_temp.massnahme('v2', '{"kind":"split","ratio_new":"10","ratio_old":"1","action_date":"2026-10-20"}');
    PERFORM pg_temp.z('v2', '2026-10-10', 'BUY', '1', '-120');
    PERFORM pg_temp.gleich('5b Sparplan vor dem Split', pg_temp.monat('v2', '2026-11-02'), 'AAA1 100 zu 10 | Rest -120 | - | - | corporate_action_after | 0');

    -- 5c: von Hand gerundet, die Datei bringt die genaue Zahl und den Split: erst ersetzen, dann rechnen
    PERFORM pg_temp.start('v3'); PERFORM pg_temp.kauf('v3', '2026-10-05', '0.5', 100, 'XS00TESTCCC3', 'Ulmen AG');
    PERFORM pg_temp.z('v3', '2026-10-05', 'BUY', '0.498753', '-50', 'XS00TESTCCC3', 'Ulmen AG'), pg_temp.z('v3', '2026-10-10', 'SPLIT', '4.488777', '', 'XS00TESTCCC3', 'Ulmen AG');
    PERFORM pg_temp.gleich('5c genaue Zahl und Split', pg_temp.monat('v3', '2026-11-02'), 'AAA1 10 zu 100, CCC3 4.98753 zu 10.025 | Rest 0 | - | split | - | 0');
    PERFORM pg_temp.zurueck('5c', 'v3', 'AAA1 10 zu 100, CCC3 0.5 zu 100');

    -- und danach fast alles verkauft: der Verkauf zaehlt neue Stuecke
    PERFORM pg_temp.start('v7'); PERFORM pg_temp.kauf('v7', '2026-10-05', '0.5', 100, 'XS00TESTCCC3', 'Ulmen AG');
    PERFORM pg_temp.z('v7', '2026-10-05', 'BUY', '0.498753', '-50', 'XS00TESTCCC3', 'Ulmen AG'), pg_temp.z('v7', '2026-10-10', 'SPLIT', '4.488777', '', 'XS00TESTCCC3', 'Ulmen AG'),
            pg_temp.z('v7', '2026-10-15', 'SELL', '-4.98753', '60', 'XS00TESTCCC3', 'Ulmen AG');
    PERFORM pg_temp.gleich('5c mit Verkauf', pg_temp.monat('v7', '2026-11-02'), 'AAA1 10 zu 100, CCC3 0 | Rest 0 | sell | split | - | 0');

    -- nur ein Teil verkauft: am Tag nach dem Split reicht der Bestand nur mit den neuen Stuecken
    PERFORM pg_temp.start('v8'); PERFORM pg_temp.kauf('v8', '2026-10-05', '0.5', 100, 'XS00TESTCCC3', 'Ulmen AG');
    PERFORM pg_temp.z('v8', '2026-10-05', 'BUY', '0.498753', '-50', 'XS00TESTCCC3', 'Ulmen AG'), pg_temp.z('v8', '2026-10-10', 'SPLIT', '4.488777', '', 'XS00TESTCCC3', 'Ulmen AG'),
            pg_temp.z('v8', '2026-10-15', 'SELL', '-4.5', '54', 'XS00TESTCCC3', 'Ulmen AG');
    PERFORM pg_temp.gleich('5c Teilverkauf', pg_temp.monat('v8', '2026-11-02'), 'AAA1 10 zu 100, CCC3 0.48753 zu 10.025 | Rest 0 | sell | split | - | 0');
    PERFORM pg_temp.zurueck('5c Teilverkauf', 'v8', 'AAA1 10 zu 100, CCC3 0.5 zu 100');

    -- die Zusammenlegung steht schon im Depot UND in der Datei: sie zaehlt an ihrem Tag nur einmal
    PERFORM pg_temp.start('v9'); PERFORM pg_temp.massnahme('v9', '{"kind":"split","ratio_new":"1","ratio_old":"10","action_date":"2026-10-10"}');
    PERFORM pg_temp.kauf('v9', '2026-10-20', '0.5', 100);
    PERFORM pg_temp.z('v9', '2026-10-10', 'SPLIT', '-9', ''), pg_temp.z('v9', '2026-10-20', 'BUY', '0.498', '-50'), pg_temp.z('v9', '2026-10-25', 'SELL', '-1.2', '130');
    PERFORM pg_temp.gleich('5c schon eingetragen', pg_temp.monat('v9', '2026-11-02'), 'AAA1 0.298 zu 700.9346 | Rest 0 | sell | split:already | - | 0');

    -- 5d: der Split steht schon danach: die Zahl bleibt
    PERFORM pg_temp.start('v4', '0.5');
    PERFORM pg_temp.kauf('v4', '2026-10-05', '0.5', 100, 'XS00TESTCCC3', 'Ulmen AG');
    PERFORM pg_temp.ok('Split', finance.fn_book_corporate_action(jsonb_build_object('holding_id', finance.fn_statement_holding(pg_temp.konto('v4'), 'XS00TESTCCC3', NULL),
        'kind', 'split', 'ratio_new', '10', 'ratio_old', '1', 'action_date', '2026-10-10')));
    PERFORM pg_temp.z('v4', '2026-10-05', 'BUY', '0.498753', '-50', 'XS00TESTCCC3', 'Ulmen AG');
    PERFORM pg_temp.gleich('5d Split danach', pg_temp.monat('v4', '2026-11-02'), 'AAA1 0.5 zu 2000, CCC3 5 zu 10 | Rest 0 | - | - | - | 0');

    -- 5e: Split erst nach dem Auszug eingetragen: die Ruecknahme nennt ihn, statt ihn falsch zu machen
    PERFORM pg_temp.start('v5'); PERFORM pg_temp.kauf('v5', '2026-10-05', '0.5', 100, 'XS00TESTCCC3', 'Ulmen AG');
    PERFORM pg_temp.z('v5', '2026-10-05', 'BUY', '0.498753', '-50', 'XS00TESTCCC3', 'Ulmen AG');
    PERFORM pg_temp.monat('v5', '2026-11-02');
    PERFORM pg_temp.ok('Split', finance.fn_book_corporate_action(jsonb_build_object('holding_id', finance.fn_statement_holding(pg_temp.konto('v5'), 'XS00TESTCCC3', NULL),
        'kind', 'split', 'ratio_new', '10', 'ratio_old', '1', 'action_date', '2026-11-02')));
    v := finance.fn_void_bank_statement(jsonb_build_object('account_id', pg_temp.konto('v5')));
    PERFORM pg_temp.gleich('5e Ruecknahme nennt den Split', (v->>'ok') || ' ' || (v->>'reason' LIKE '%stock split of 2026-11-02%') || ' ' || pg_temp.bestand('v5'), 'false true AAA1 10 zu 100, CCC3 4.98753 zu 10.025');

    -- 5f: gedruckter Auszug, Sparplan ohne Stueckzahl: der Kurs von vor dem Split schaetzt sie nie
    PERFORM pg_temp.start('v6');
    PERFORM pg_temp.ok('Sparplan', finance.fn_create_savings_plan(jsonb_build_object('name', '__bc_v6_Plan__', 'depot_name', '__bc_v6_Depot__', 'isin', 'XS00TESTAAA1', 'security_name', 'Muster AG',
        'amount', 120, 'schedule_interval', 1, 'schedule_unit', 'month', 'schedule_day_of_month', 12, 'first_payment_date', '2026-10-12')));
    PERFORM pg_temp.massnahme('v6', '{"kind":"split","ratio_new":"10","ratio_old":"1","action_date":"2026-10-11"}');
    INSERT INTO finance.market_prices (symbol, as_of, price, currency) SELECT h.symbol, '2026-10-10', 120, 'EUR' FROM finance.depot_holdings h WHERE h.account_id = pg_temp.konto('v6', 'Depot');
    PERFORM pg_temp.uhr('2026-11-02');
    v := jsonb_build_object('account_name', '__bc_v6_Cash__', 'period_start', '2026-10-02', 'period_end', '2026-10-31', 'opening_balance', 1000, 'closing_balance', 880,
             'lines', jsonb_build_array(jsonb_build_object('date', '2026-10-12', 'amount', -120, 'counterparty', 'Muster AG', 'purpose', 'Sparplan __bc_v6_Plan__')));
    PERFORM pg_temp.gleich('5f Kurs von davor', (SELECT concat_ws(' ', x->>'ok', jsonb_array_length(x->'matched'), jsonb_array_length(x->'savings_plan_pending')) FROM finance.fn_statement_prepare(v) x), 'true 0 1');
    INSERT INTO finance.market_prices (symbol, as_of, price, currency) SELECT h.symbol, '2026-10-12', 12, 'EUR' FROM finance.depot_holdings h WHERE h.account_id = pg_temp.konto('v6', 'Depot');
    PERFORM pg_temp.gleich('5f neuer Kurs', (SELECT concat_ws(' ', x->>'ok', trim_scale((x->'matched'->0->>'shares')::numeric), jsonb_array_length(x->'savings_plan_pending')) FROM finance.fn_statement_prepare(v) x), 'true 10 0');
END $$;

-- ---------- 6. Der Auszug verschiebt eine Buchung (von Hand mit dem heutigen Tag eingetragen) ueber den Split-Tag ----------
DO $$
DECLARE v jsonb; v_h int;
BEGIN
    -- Split steht schon da: das Datum wandert, die Stueckzahl bleibt, die Karte sagt es
    PERFORM pg_temp.start('d1'); PERFORM pg_temp.massnahme('d1', '{"kind":"split","ratio_new":"10","ratio_old":"1","action_date":"2026-10-31"}');
    PERFORM pg_temp.uhr('2026-11-02'); PERFORM pg_temp.kauf('d1', '2026-11-02', '1', 120);
    PERFORM pg_temp.z('d1', '2026-10-30', 'BUY', '1', '-120');
    PERFORM pg_temp.gleich('6a Split steht schon da', pg_temp.monat('d1', '2026-11-02'), 'AAA1 101 zu 11.0891 | Rest 0 | - | booked_over_split | - | 0');
    PERFORM pg_temp.zurueck('6a', 'd1', 'AAA1 101 zu 11.0891');

    -- Split in derselben Datei: der Eintrag liegt fuer die Rechnung noch danach, also nur nennen
    PERFORM pg_temp.start('d2'); PERFORM pg_temp.uhr('2026-11-02'); PERFORM pg_temp.kauf('d2', '2026-11-02', '1', 120);
    PERFORM pg_temp.z('d2', '2026-10-30', 'BUY', '1', '-120'), pg_temp.z('d2', '2026-10-31', 'SPLIT', '99', '');
    PERFORM pg_temp.gleich('6b Split in der Datei', pg_temp.monat('d2', '2026-11-02'), 'AAA1 11 zu 101.8182 | Rest 0 | - | split:unclear | - | 0');
    -- danach im Chat gemeldet: der Eintrag liegt jetzt davor
    PERFORM pg_temp.massnahme('d2', '{"kind":"split","ratio_new":"10","ratio_old":"1","action_date":"2026-10-31"}');
    PERFORM pg_temp.gleich('6b danach im Chat', pg_temp.bestand('d2'), 'AAA1 110 zu 10.1818');
    UPDATE finance.corporate_actions SET created_at = now() + interval '1 hour';   -- der Test laeuft in einer Transaktion
    -- die Ruecknahme schoebe den Kauf hinter den Split, der ihn schon umgerechnet hat
    v := finance.fn_void_bank_statement(jsonb_build_object('account_id', pg_temp.konto('d2')));
    PERFORM pg_temp.gleich('6c Ruecknahme nennt den Split', (v->>'ok') || ' ' || (v->>'reason' LIKE '%stock split of 2026-10-31%') || ' ' || pg_temp.bestand('d2'), 'false true AAA1 110 zu 10.1818');
END $$;

-- ---------- 7. Zweifelsfaelle: genannt mit dem wahren Grund, und der genannte Weg fuehrt ans Ziel ----------
DO $$
DECLARE v jsonb; v_n int;
BEGIN
    -- die Bank storniert einen schon eingetragenen Split und bucht ihn neu
    PERFORM pg_temp.start('u1'); PERFORM pg_temp.z('u1', '2026-10-28', 'SPLIT', '90', '');
    PERFORM pg_temp.gleich('7a Monat 1', pg_temp.monat('u1', '2026-11-02'), 'AAA1 100 zu 10 | Rest 0 | - | split | - | 0');
    PERFORM pg_temp.z('u1', '2026-10-28', 'SPLIT_CANCELLED', '-90', '', p_gemeldet => '2026-11-05'), pg_temp.z('u1', '2026-11-05', 'SPLIT', '40', '');
    PERFORM pg_temp.gleich('7a storniert und neu', pg_temp.monat('u1', '2026-12-02'), 'AAA1 100 zu 10 | Rest 0 | - | split:undo split:undo | - | 0');
    v := finance.fn_void_transaction(jsonb_build_object('transaction_id', (SELECT c.transaction_id FROM finance.corporate_actions c JOIN finance.depot_holdings h ON h.id = c.holding_id
                                                                            WHERE h.account_id = pg_temp.konto('u1', 'Depot'))));
    PERFORM pg_temp.gleich('7a zurueckgenommen', (v->>'ok') || ' ' || pg_temp.bestand('u1') || COALESCE(v->>'reason', ''), 'true AAA1 10 zu 100');
    PERFORM pg_temp.massnahme('u1', '{"kind":"split","ratio_new":"5","ratio_old":"1","action_date":"2026-11-05"}');
    PERFORM pg_temp.gleich('7a am Ziel', pg_temp.bestand('u1'), 'AAA1 50 zu 20');

    -- eine andere Massnahme kurz darauf ist nicht dieselbe
    PERFORM pg_temp.start('u2'); PERFORM pg_temp.z('u2', '2026-10-28', 'SPLIT', '90', '');
    PERFORM pg_temp.monat('u2', '2026-11-02');
    PERFORM pg_temp.z('u2', '2026-11-05', 'ISIN_CHANGE', '-100', ''), pg_temp.z('u2', '2026-11-05', 'ISIN_CHANGE', '100', '', 'XS00TESTBBB2', 'Muster SE');
    PERFORM pg_temp.gleich('7b Split, dann neue Kennung', pg_temp.monat('u2', '2026-12-02'), 'BBB2 100 zu 10 | Rest 0 | - | isin_change | - | 0');

    -- 15 zu 1,5: das halbe Stueck kam als Geld. Aus den Stuecken allein waere es 15:1
    PERFORM pg_temp.start('u3', '15');
    PERFORM pg_temp.z('u3', '2026-10-10', 'SPLIT', '-15', ''), pg_temp.z('u3', '2026-10-10', 'SPLIT', '1', '', 'XS00TESTBBB2', 'Muster AG neu'),
            pg_temp.z('u3', '2026-10-14', 'CASH_COMPENSATION', '', '30', 'XS00TESTBBB2', 'Muster AG neu');
    PERFORM pg_temp.gleich('7c Barausgleich', pg_temp.monat('u3', '2026-11-02'), 'AAA1 15 zu 66.6667 | Rest 30 | - | split:unclear | - | 1');
    PERFORM pg_temp.start('u4', '15');
    PERFORM pg_temp.z('u4', '2026-10-10', 'SPLIT', '-15', ''), pg_temp.z('u4', '2026-10-10', 'SPLIT', '4', '', 'XS00TESTBBB2', 'Muster AG neu');
    PERFORM pg_temp.gleich('7c krummes Verhaeltnis', pg_temp.monat('u4', '2026-11-02'), 'AAA1 15 zu 66.6667 | Rest 0 | - | split:unclear | - | 0');

    -- bei einer Abspaltung stehen die neuen Stuecke in der Zeile: ausgezahltes Bruchstueck aendert daran nichts
    PERFORM pg_temp.start('u9');
    PERFORM pg_temp.z('u9', '2026-10-10', 'SPIN_OFF', '2', '', 'XS00TESTCCC3', 'Tochter AG'), pg_temp.z('u9', '2026-10-14', 'CASH_COMPENSATION', '', '30', 'XS00TESTCCC3', 'Tochter AG');
    PERFORM pg_temp.gleich('7c Abspaltung mit Auszahlung', pg_temp.monat('u9', '2026-11-02'), 'AAA1 10 zu 100, CCC3 2 zu 0 | Rest 30 | - | spin_off | - | 1');

    -- Kauf und Split spaet gemeldet, der Split passt nicht: der Kauf darf nicht auf einen "eingetragenen" Split verweisen
    PERFORM pg_temp.start('u5'); PERFORM pg_temp.z('u5', '2026-10-05', 'CARD_TRANSACTION', '', '-5'); PERFORM pg_temp.monat('u5', '2026-11-02');
    PERFORM pg_temp.z('u5', '2026-10-20', 'BUY', '1', '-120', p_gemeldet => '2026-11-05'), pg_temp.z('u5', '2026-10-25', 'SPLIT', '37', '', p_gemeldet => '2026-11-05');
    PERFORM pg_temp.gleich('7d Grund stimmt', pg_temp.monat('u5', '2026-12-02'), 'AAA1 10 zu 100 | Rest -120 | - | split:unclear | corporate_action_named | 0');
    -- 10 Stueck im Depot, 10 davor gekauft und gesperrt: +20 ist 2:1 auf 20, nicht 3:1 auf 10
    PERFORM pg_temp.start('u6'); PERFORM pg_temp.z('u6', '2026-10-05', 'CARD_TRANSACTION', '', '-5'); PERFORM pg_temp.monat('u6', '2026-11-02');
    PERFORM pg_temp.z('u6', '2026-10-20', 'BUY', '10', '-1000', p_gemeldet => '2026-11-05'), pg_temp.z('u6', '2026-10-25', 'SPLIT', '20', '', p_gemeldet => '2026-11-05');
    PERFORM pg_temp.gleich('7d gesperrter Kauf zaehlt fuer die Bank', pg_temp.monat('u6', '2026-12-02'), 'AAA1 10 zu 100 | Rest -1000 | - | split:unclear | corporate_action_named | 0');

    -- eine gesperrte Sparplan-Ausfuehrung ist nicht ausgeblieben: der Termin bleibt offen
    PERFORM pg_temp.start('u7');
    PERFORM pg_temp.ok('Sparplan', finance.fn_create_savings_plan(jsonb_build_object('name', '__bc_u7_Plan__', 'depot_name', '__bc_u7_Depot__', 'isin', 'XS00TESTAAA1', 'security_name', 'Muster AG',
        'amount', 120, 'schedule_interval', 1, 'schedule_unit', 'month', 'schedule_day_of_month', 10, 'first_payment_date', '2026-10-10')));
    PERFORM pg_temp.massnahme('u7', '{"kind":"split","ratio_new":"10","ratio_old":"1","action_date":"2026-10-20"}');
    PERFORM pg_temp.z('u7', '2026-10-10', 'BUY', '1', '-120');
    PERFORM pg_temp.gleich('7e Sparplan gesperrt', pg_temp.monat('u7', '2026-11-02'), 'AAA1 100 zu 10 | Rest -120 | - | - | corporate_action_after | 0');
    SELECT count(*) INTO v_n FROM finance.recurring_payment_skips k JOIN finance.savings_plans p ON p.recurring_payment_id = k.recurring_payment_id WHERE p.name = '__bc_u7_Plan__';
    PERFORM pg_temp.gleich('7e Termin bleibt offen', v_n::text, '0');
    -- auch der naechste Abgleich ueberspringt ihn nicht, meldet ihn nicht als fehlend, und der Weg zum Nachtragen fuehrt ans Ziel
    PERFORM pg_temp.z('u7', '2026-11-10', 'BUY', '9', '-120');
    PERFORM pg_temp.gleich('7e Monat 2', pg_temp.monat('u7', '2026-12-02'), 'AAA1 109 zu 10.2752 | Rest 0 | savings_plan | - | - | 0');
    SELECT count(*) INTO v_n FROM finance.recurring_payment_skips k JOIN finance.savings_plans p ON p.recurring_payment_id = k.recurring_payment_id WHERE p.name = '__bc_u7_Plan__';
    PERFORM pg_temp.gleich('7e Termin nach Monat 2', v_n::text, '0');
    PERFORM pg_temp.gleich('7e Termin noch offen', (SELECT string_agg(d.due_date::text, ' ') FROM finance.fn_recurring_due_open('2026-10-01', '2026-12-01') d
        JOIN finance.savings_plans p ON p.recurring_payment_id = d.recurring_payment_id WHERE p.name = '__bc_u7_Plan__'), '2026-10-10');
    -- nach der Frist (60 Tage nach dem Auszug) gilt er wie jeder andere als erledigt
    PERFORM pg_temp.gleich('7e Frist', (SELECT string_agg(x.d::text || (SELECT count(*) FROM finance.fn_reconcile_open_due(pg_temp.konto('u7'), x.d) o WHERE o.due_date = '2026-10-10'), ' ' ORDER BY x.d)
        FROM (VALUES (date '2026-12-31'), (date '2027-01-01')) AS x(d)), '2026-12-310 2027-01-011');
    v := pg_temp.ok('Split zurueck', finance.fn_void_transaction(jsonb_build_object('transaction_id', (SELECT c.transaction_id FROM finance.corporate_actions c JOIN finance.depot_holdings h ON h.id = c.holding_id
                                                                            WHERE h.account_id = pg_temp.konto('u7', 'Depot')))));
    PERFORM pg_temp.ok('Ausfuehrung', finance.fn_book_savings_plan_execution(jsonb_build_object('savings_plan_name', '__bc_u7_Plan__', 'due_date', '2026-10-10', 'transaction_date', '2026-10-10', 'shares', 1, 'price_per_share', 120)));
    PERFORM pg_temp.massnahme('u7', '{"kind":"split","ratio_new":"10","ratio_old":"1","action_date":"2026-10-20"}');
    PERFORM pg_temp.gleich('7e am Ziel', pg_temp.bestand('u7'), 'AAA1 119 zu 10.4202');

    -- Datum und Stueckzahl geaendert: der Eintrag lag nach dem Split, die Ruecknahme muss ihn dort wiederfinden
    PERFORM pg_temp.start('u8'); PERFORM pg_temp.massnahme('u8', '{"kind":"split","ratio_new":"10","ratio_old":"1","action_date":"2026-10-31"}');
    PERFORM pg_temp.ok('Sparplan', finance.fn_create_savings_plan(jsonb_build_object('name', '__bc_u8_Plan__', 'depot_name', '__bc_u8_Depot__', 'isin', 'XS00TESTAAA1', 'security_name', 'Muster AG',
        'amount', 50, 'schedule_interval', 1, 'schedule_unit', 'month', 'schedule_day_of_month', 2, 'first_payment_date', '2026-11-02')));
    PERFORM pg_temp.uhr('2026-11-02');
    PERFORM pg_temp.ok('Ausfuehrung', finance.fn_book_savings_plan_execution(jsonb_build_object('savings_plan_name', '__bc_u8_Plan__', 'transaction_date', '2026-11-02', 'shares', 0.5, 'price_per_share', 100)));
    PERFORM pg_temp.z('u8', '2026-10-30', 'BUY', '0.498753', '-50');
    PERFORM pg_temp.gleich('7f Datum und Stueckzahl', pg_temp.monat('u8', '2026-11-02'), 'AAA1 100.498753 zu 10.4479 | Rest 0 | - | booked_over_split | - | 0');
    PERFORM pg_temp.zurueck('7f', 'u8', 'AAA1 100.5 zu 10.4478');

    -- die Bank bucht denselben Split nur auf einen anderen Tag um: der Eintrag stimmt schon, zurueckzunehmen ist nichts
    PERFORM pg_temp.start('u10'); PERFORM pg_temp.z('u10', '2026-10-28', 'SPLIT', '90', ''); PERFORM pg_temp.monat('u10', '2026-11-02');
    PERFORM pg_temp.z('u10', '2026-10-28', 'SPLIT_CANCELLED', '-90', '', p_gemeldet => '2026-11-05'), pg_temp.z('u10', '2026-11-05', 'SPLIT', '90', '');
    PERFORM pg_temp.gleich('7g nur der Tag ist neu', pg_temp.monat('u10', '2026-12-02'), 'AAA1 100 zu 10 | Rest 0 | - | split:already | - | 0');
    PERFORM pg_temp.start('u11'); PERFORM pg_temp.z('u11', '2026-10-28', 'SPLIT', '90', ''); PERFORM pg_temp.monat('u11', '2026-11-02');
    PERFORM pg_temp.z('u11', '2026-10-28', 'SPLIT_CANCELLED', '-90', '', p_gemeldet => '2026-11-05'), pg_temp.z('u11', '2026-10-28', 'SPLIT', '90', '', p_gemeldet => '2026-11-05');
    PERFORM pg_temp.gleich('7g am selben Tag neu gebucht', pg_temp.monat('u11', '2026-12-02'), 'AAA1 100 zu 10 | Rest 0 | - | split:already | - | 0');
    -- ein Umtausch, den die Bank storniert, sagt nichts ueber einen Split, den der Nutzer eingetragen hat
    PERFORM pg_temp.start('u12'); PERFORM pg_temp.massnahme('u12', '{"kind":"split","ratio_new":"10","ratio_old":"1","action_date":"2026-10-10"}');
    PERFORM pg_temp.z('u12', '2026-10-10', 'SPLIT', '90', ''), pg_temp.z('u12', '2026-10-15', 'ISIN_CHANGE', '-100', ''), pg_temp.z('u12', '2026-10-15', 'ISIN_CHANGE', '100', '', 'XS00TESTBBB2', 'Muster SE'),
            pg_temp.z('u12', '2026-10-15', 'ISIN_CHANGE_CANCELLED', '100', '', p_gemeldet => '2026-10-20'), pg_temp.z('u12', '2026-10-15', 'ISIN_CHANGE_CANCELLED', '-100', '', 'XS00TESTBBB2', 'Muster SE', '2026-10-20');
    PERFORM pg_temp.gleich('7g fremdes Storno', pg_temp.monat('u12', '2026-11-02'), 'AAA1 100 zu 10 | Rest 0 | - | split:already | - | 0');

    -- die Datei beginnt erst nach dem Split; ihre Fehlbuchung samt Storno sagt nichts ueber den Eintrag aus dem frueheren Auszug
    PERFORM pg_temp.start('u21'); PERFORM pg_temp.z('u21', '2026-10-28', 'SPLIT', '90', ''); PERFORM pg_temp.monat('u21', '2026-11-02'); DELETE FROM t_z WHERE k = 'u21';
    PERFORM pg_temp.z('u21', '2026-11-05', 'SPLIT', '100', ''), pg_temp.z('u21', '2026-11-05', 'SPLIT_CANCELLED', '-100', '', p_gemeldet => '2026-11-06');
    PERFORM pg_temp.gleich('7g Fehlbuchung nach dem Split', pg_temp.monat('u21', '2026-12-02'), 'AAA1 100 zu 10 | Rest 0 | - | - | - | 0');
    PERFORM pg_temp.start('u22'); PERFORM pg_temp.z('u22', '2026-10-28', 'SPLIT', '90', ''); PERFORM pg_temp.monat('u22', '2026-11-02'); DELETE FROM t_z WHERE k = 'u22';
    PERFORM pg_temp.z('u22', '2026-11-05', 'SPLIT', '90', ''), pg_temp.z('u22', '2026-11-05', 'SPLIT_CANCELLED', '-90', '', p_gemeldet => '2026-11-06');
    PERFORM pg_temp.gleich('7g doppelt gebucht und storniert', pg_temp.monat('u22', '2026-12-02'), 'AAA1 100 zu 10 | Rest 0 | - | - | - | 0');

    -- storniert wird ein zweiter Split, eingetragen ist nur der erste: der bleibt, auch wenn er laenger her ist
    PERFORM pg_temp.start('u19'); PERFORM pg_temp.massnahme('u19', '{"kind":"split","ratio_new":"10","ratio_old":"1","action_date":"2026-10-02"}');
    PERFORM pg_temp.z('u19', '2026-10-02', 'SPLIT', '90', ''), pg_temp.z('u19', '2026-10-25', 'SPLIT_CANCELLED', '-100', '');
    PERFORM pg_temp.gleich('7g alter Split bleibt', pg_temp.monat('u19', '2026-11-02'), 'AAA1 100 zu 10 | Rest 0 | - | split:already split:unclear | - | 0');

    -- 15 zu 1: 1:15, oder 1:10 mit Geld fuer das halbe Stueck, das erst die naechste Datei zeigt
    PERFORM pg_temp.start('u13', '15'); PERFORM pg_temp.z('u13', '2026-10-25', 'SPLIT', '-14', '');
    PERFORM pg_temp.gleich('7h Geld kann noch kommen', pg_temp.monat('u13', '2026-11-02'), 'AAA1 15 zu 66.6667 | Rest 0 | - | split:unclear | - | 0');
    PERFORM pg_temp.start('u14', '15'); PERFORM pg_temp.z('u14', '2026-10-10', 'SPLIT', '-14', '');
    PERFORM pg_temp.gleich('7h lange genug her', pg_temp.monat('u14', '2026-11-02'), 'AAA1 1 zu 1000 | Rest 0 | - | merge | - | 0');

    -- Geld aus einem stornierten Kauf oder einer berichtigten Dividende ist kein Barausgleich
    PERFORM pg_temp.start('u15');
    PERFORM pg_temp.z('u15', '2026-10-05', 'DIVIDEND', '', '8'), pg_temp.z('u15', '2026-10-06', 'DIVIDEND', '', '-8'), pg_temp.z('u15', '2026-10-10', 'SPLIT', '90', '');
    PERFORM pg_temp.gleich('7i berichtigte Dividende', pg_temp.monat('u15', '2026-11-02'), 'AAA1 100 zu 10 | Rest 0 | - | split | - | 2');
    PERFORM pg_temp.start('u16');
    PERFORM pg_temp.z('u16', '2026-10-12', 'BUY', '1', '-13'), pg_temp.z('u16', '2026-10-12', 'BUY_CANCELLED', '-1', '13', p_gemeldet => '2026-10-13'), pg_temp.z('u16', '2026-10-10', 'SPLIT', '90', '');
    PERFORM pg_temp.gleich('7i stornierter Kauf', pg_temp.monat('u16', '2026-11-02'), 'AAA1 100 zu 10 | Rest 0 | - | split | - | 0');

    -- die Bank nennt den Kennungswechsel SPLIT: kurz nach einem echten Split ist er keine Wiederholung
    PERFORM pg_temp.start('u20'); PERFORM pg_temp.massnahme('u20', '{"kind":"split","ratio_new":"10","ratio_old":"1","action_date":"2026-10-05"}');
    PERFORM pg_temp.z('u20', '2026-10-05', 'SPLIT', '90', ''), pg_temp.z('u20', '2026-10-12', 'SPLIT', '-100', ''), pg_temp.z('u20', '2026-10-12', 'SPLIT', '100', '', 'XS00TESTBBB2', 'Muster AG neu');
    PERFORM pg_temp.gleich('7j Wechsel nach dem Split', pg_temp.monat('u20', '2026-11-02'), 'BBB2 100 zu 10 | Rest 0 | - | isin_change split:already | - | 0');
    -- im Chat steht er als neue Kennung
    PERFORM pg_temp.start('u17'); PERFORM pg_temp.massnahme('u17', '{"kind":"isin_change","new_isin":"XS00TESTBBB2","action_date":"2026-10-12"}');
    PERFORM pg_temp.z('u17', '2026-10-10', 'SPLIT', '-10', ''), pg_temp.z('u17', '2026-10-10', 'SPLIT', '10', '', 'XS00TESTBBB2', 'Muster AG neu');
    PERFORM pg_temp.gleich('7j SPLIT ohne neue Stueckzahl', pg_temp.monat('u17', '2026-11-02'), 'BBB2 10 zu 100 | Rest 0 | - | split:already | - | 0');
    -- und danach geht ein echter Split kurz nach dem Wechsel durch
    PERFORM pg_temp.start('u18');
    PERFORM pg_temp.z('u18', '2026-10-10', 'SPLIT', '-10', ''), pg_temp.z('u18', '2026-10-10', 'SPLIT', '10', '', 'XS00TESTBBB2', 'Muster AG neu'), pg_temp.z('u18', '2026-10-15', 'SPLIT', '90', '', 'XS00TESTBBB2', 'Muster AG neu');
    PERFORM pg_temp.gleich('7j Wechsel, dann Split', pg_temp.monat('u18', '2026-11-02'), 'BBB2 100 zu 10 | Rest 0 | - | isin_change split | - | 0');
END $$;

-- ---------- 8. Dasselbe Papier liegt auch in einem anderen Depot ----------
CREATE FUNCTION pg_temp.andere() RETURNS text LANGUAGE sql AS $$
    SELECT COALESCE(string_agg((c->'params'->>'name') || ': ' || (c->'params'->>'names'), ' / '), '-') FROM jsonb_array_elements(current_setting('t_bc.karte')::jsonb) c
    WHERE c->>'value' = 'finance.note.statement_corporate_other_depots' $$;
DO $$
DECLARE k text;
BEGIN
    -- q1 bekommt die Datei; q2 haelt dasselbe Papier, q3 kaufte erst danach, q4 haelt schon die neue Kennung
    FOREACH k IN ARRAY ARRAY['q1', 'q2', 'q3', 'q4'] LOOP PERFORM pg_temp.start(k); END LOOP;
    PERFORM pg_temp.kauf('q1', '2026-09-20', '10', 10, 'XS00TESTCCC3', 'Beispiel AG'), pg_temp.kauf('q2', '2026-09-20', '10', 10, 'XS00TESTCCC3', 'Beispiel AG'),
            pg_temp.kauf('q3', '2026-10-28', '10', 10, 'XS00TESTCCC3', 'Beispiel AG'), pg_temp.kauf('q4', '2026-09-20', '10', 10, 'XS00TESTDDD4', 'Beispiel SE');
    PERFORM pg_temp.z('q1', '2026-10-05', 'ISIN_CHANGE', '-10', '', 'XS00TESTCCC3', 'Beispiel AG'), pg_temp.z('q1', '2026-10-05', 'ISIN_CHANGE', '10', '', 'XS00TESTDDD4', 'Beispiel SE');
    PERFORM pg_temp.monat('q1', '2026-11-02');
    PERFORM pg_temp.gleich('8 neue Kennung', pg_temp.andere(), 'Beispiel AG: 📈 __bc_q2_Depot__');
    PERFORM pg_temp.z('q1', '2026-11-20', 'SPLIT', '90', '', 'XS00TESTDDD4', 'Beispiel SE');
    PERFORM pg_temp.monat('q1', '2026-12-02');
    PERFORM pg_temp.gleich('8 Split danach', pg_temp.andere(), 'Beispiel SE: 📈 __bc_q4_Depot__');
    -- beides in einer Datei: fuer ein Papier nur ein Hinweis, mit jedem Depot, das eine der beiden trifft
    FOREACH k IN ARRAY ARRAY['q5', 'q6', 'q7'] LOOP PERFORM pg_temp.start(k); END LOOP;
    PERFORM pg_temp.kauf('q5', '2026-09-20', '10', 10, 'XS00TESTEEE5', 'Probe AG'), pg_temp.kauf('q6', '2026-09-20', '10', 10, 'XS00TESTEEE5', 'Probe AG'),
            pg_temp.kauf('q7', '2026-09-20', '10', 10, 'XS00TESTFFF6', 'Probe SE');
    PERFORM pg_temp.z('q5', '2026-10-05', 'ISIN_CHANGE', '-10', '', 'XS00TESTEEE5', 'Probe AG'), pg_temp.z('q5', '2026-10-05', 'ISIN_CHANGE', '10', '', 'XS00TESTFFF6', 'Probe SE'),
            pg_temp.z('q5', '2026-10-12', 'SPLIT', '90', '', 'XS00TESTFFF6', 'Probe SE');
    PERFORM pg_temp.gleich('8 beides in einer Datei', pg_temp.monat('q5', '2026-11-02') || ' | ' || pg_temp.andere(),
        'AAA1 10 zu 100, FFF6 100 zu 1 | Rest 0 | - | isin_change split | - | 0 | Probe AG: 📈 __bc_q6_Depot__, 📈 __bc_q7_Depot__');
END $$;
ROLLBACK;
