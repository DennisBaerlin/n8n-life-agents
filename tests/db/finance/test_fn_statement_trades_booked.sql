-- ============================================================
-- test_fn_statement_trades_booked -- jede Buchung deckt hoechstens eine Wertpapier-Zeile des Bank-Exports
--   Durchstich je Fall: Export -> fn_replace_takeover_with_lots -> fn_statement_prepare -> fn_apply_bank_statement; geprueft
--   werden Bestand, gebuchte und schon erfasste Wertpapier-Zeilen, fehlende Zahlungen und der Rest.
--   Zwei Monats-Checks hintereinander brauchen zwei verschiedene "heute": core.fn_today liest hier einen Wert der
--   Transaktion (der ROLLBACK nimmt das zurueck). Alle Tage liegen in der echten Vergangenheit. Werte erfunden.
-- ============================================================
BEGIN;
CREATE OR REPLACE FUNCTION core.fn_today(p_at timestamptz DEFAULT pg_catalog.now()) RETURNS date LANGUAGE sql STABLE AS $$
    SELECT COALESCE(NULLIF(current_setting('t_tb.today', true), '')::date,
                    (p_at AT TIME ZONE pg_catalog.current_setting('TimeZone'))::date);
$$;
CREATE TEMP TABLE t_zeile (n serial, k text, d date, r jsonb) ON COMMIT DROP;

CREATE FUNCTION pg_temp.uhr(p_d text) RETURNS void LANGUAGE sql AS $$ SELECT set_config('t_tb.today', p_d, true) $$;
CREATE FUNCTION pg_temp.konto(k text, was text DEFAULT 'Cash') RETURNS int LANGUAGE sql AS $$
    SELECT id FROM finance.accounts WHERE name = '__tb_' || k || '_' || was || '__' $$;
CREATE FUNCTION pg_temp.start(k text, p_d text, p_saldo numeric) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v jsonb;
BEGIN
    PERFORM pg_temp.uhr(p_d);
    v := finance.fn_create_account(jsonb_build_object('name', '__tb_' || k || '_Cash__', 'account_type', 'cash', 'currency', 'EUR',
             'bank', 'Trade Republic', 'opening_balance', p_saldo, 'opening_balance_date', p_d));
    IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Konto %: %', k, v; END IF;
    v := finance.fn_create_account(jsonb_build_object('name', '__tb_' || k || '_Depot__', 'account_type', 'stocks_depot',
             'currency', 'EUR', 'settlement_id', pg_temp.konto(k)));
    IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Depot %: %', k, v; END IF;
END $$;
-- Kauf von Hand an diesem Tag; p_mehr: weitere oder andere Eingaben (existing_position, depot_id)
CREATE FUNCTION pg_temp.hand(k text, p_d text, p_stk text, p_kurs numeric, p_mehr jsonb DEFAULT '{}') RETURNS int LANGUAGE plpgsql AS $$
DECLARE v jsonb;
BEGIN
    PERFORM pg_temp.uhr(p_d);
    v := finance.fn_book_stock_buy(jsonb_build_object('depot_id', pg_temp.konto(k, 'Depot'), 'settlement_id', pg_temp.konto(k),
             'quote_currency', 'EUR', 'isin', 'IE00TESTULM1', 'name', 'Ulmen ETF', 'shares', p_stk, 'price_per_share', p_kurs) || p_mehr);
    IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Kauf %: %', k, v; END IF;
    RETURN (v->>'buy_tx_id')::int;
END $$;
CREATE FUNCTION pg_temp.bestaetigt(k text, p_d text, p_saldo numeric) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v jsonb;
BEGIN
    v := finance.fn_reconcile_account(jsonb_build_object('account_id', pg_temp.konto(k), 'confirmed_balance', p_saldo,
             'reconciliation_date', p_d));
    IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Abgleich %: %', k, v; END IF;
END $$;
CREATE FUNCTION pg_temp.zeile(k text, p_d text, p_typ text, p_stk text, p_betrag text, p_gebuehr text DEFAULT '') RETURNS void LANGUAGE sql AS $$
    INSERT INTO t_zeile (k, d, r)
    SELECT k, p_d::date, jsonb_build_array(p_d || 'T10:00:00Z', p_d, 'DEFAULT', CASE WHEN p_typ = 'DIVIDEND' THEN 'CASH' ELSE 'TRADING' END,
               p_typ, 'FUND', 'Ulmen ETF', 'IE00TESTULM1', p_stk, '', p_betrag, p_gebuehr, '', 'EUR', '', '', '', '',
               'tb-' || k || '-' || (SELECT count(*) FROM t_zeile), '', '', '', '') $$;
-- Monats-Check an diesem Tag mit einer Datei ab p_ab. Rueckgabe: Vorschau + eingabe + app (Ergebnis des Buchens)
CREATE FUNCTION pg_temp.monat(k text, p_d text, p_saldo numeric, p_ab text DEFAULT '2000-01-01', p_buchen boolean DEFAULT TRUE)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_tab jsonb; v_p jsonb; v jsonb; v_app jsonb;
BEGIN
    PERFORM pg_temp.uhr(p_d);
    SELECT jsonb_build_object('rows', jsonb_build_array('["datetime","date","account_type","category","type","asset_class","name","symbol","shares","price","amount","fee","tax","currency","original_amount","original_currency","fx_rate","description","transaction_id","counterparty_name","counterparty_iban","payment_reference","mcc_code"]'::jsonb)
                                          || jsonb_agg(z.r ORDER BY z.n))
    INTO v_tab FROM t_zeile z WHERE z.k = monat.k AND z.d BETWEEN p_ab::date AND p_d::date;
    v_p := jsonb_build_object('source', 'file', 'account_name', '__tb_' || k || '_Cash__', 'closing_balance', p_saldo::text, 'table', v_tab);
    IF p_buchen THEN
        v := finance.fn_replace_takeover_with_lots(v_p - 'closing_balance' - 'source');
        IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [% ersetzen]: %', k, v; END IF;
    END IF;
    v := finance.fn_statement_prepare(v_p);
    IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [% Vorschau]: %', k, v; END IF;
    v := v || jsonb_build_object('eingabe', v_p);
    IF NOT p_buchen THEN RETURN v; END IF;
    v_app := finance.fn_apply_bank_statement(v_p || jsonb_build_object('fingerprint', v->>'fingerprint'));
    IF (v_app->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [% buchen]: %', k, v_app; END IF;
    RETURN v || jsonb_build_object('app', v_app);
END $$;
-- Soll je Fall: Bestand ueber alle Depots des Kontos, gebuchte / schon erfasste Wertpapier-Zeilen, fehlende Zahlungen, Rest
CREATE FUNCTION pg_temp.soll(k text, p_was text, v jsonb, p_stk numeric, p_neu int, p_schon int, p_fehlt int DEFAULT 0, p_rest numeric DEFAULT 0)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_ist text; v_soll text;
BEGIN
    SELECT concat_ws(' ', 'Bestand', trim_scale(COALESCE((SELECT sum(h.shares) FROM finance.depot_holdings h JOIN finance.accounts d ON d.id = h.account_id
                                             WHERE d.settlement_account_id = pg_temp.konto(k)), 0)),
                     'neu', jsonb_array_length(v->'trades') + jsonb_array_length(v->'matched'),
                     'schon', (SELECT count(*) FROM jsonb_array_elements(v->'already_booked') b),
                     'fehlt', jsonb_array_length(v->'missing'), 'Rest', trim_scale((v->>'lump')::numeric)) INTO v_ist;
    v_soll := concat_ws(' ', 'Bestand', trim_scale(p_stk), 'neu', p_neu, 'schon', p_schon, 'fehlt', p_fehlt, 'Rest', trim_scale(p_rest));
    IF v_ist IS DISTINCT FROM v_soll THEN RAISE EXCEPTION 'FAIL [%]: soll %, ist %', p_was, v_soll, v_ist; END IF;
    RAISE NOTICE 'PASS [%]', p_was;
END $$;
CREATE FUNCTION pg_temp.sparplan(k text, p_d text, p_mehr jsonb DEFAULT '{}') RETURNS int LANGUAGE plpgsql AS $$
DECLARE v jsonb;
BEGIN
    v := finance.fn_create_savings_plan(jsonb_build_object('name', '__tb_' || k || '_Plan__', 'depot_name', '__tb_' || k || '_Depot__',
             'isin', 'IE00TESTULM1', 'symbol', 'ULM', 'security_name', 'Ulmen ETF', 'amount', 100, 'schedule_interval', 1,
             'schedule_unit', 'month', 'schedule_day_of_month', extract(day FROM p_d::date)::int, 'first_payment_date', p_d) || p_mehr);
    IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Sparplan %: %', k, v; END IF;
    RETURN (v->>'recurring_payment_id')::int;
END $$;
-- Hinweise "gilt als dein Eintrag" der Karte: "Tag des Eintrags: Tage der Zeilen", je Hinweis eines, sonst nein
CREATE FUNCTION pg_temp.hinweis(v jsonb) RETURNS text LANGUAGE sql AS $$
    SELECT COALESCE(string_agg(CASE WHEN c->'params'->>'name' = 'Ulmen ETF' THEN '' ELSE c->'params'->>'name' || ' ' END
               || (c->'params'->'booked'->>'value') || ': '
               || CASE c->>'value' WHEN 'finance.note.statement_trade_before_file' THEN c->'params'->'date'->>'value'
                       ELSE (SELECT string_agg(d->>'value', ' ' ORDER BY o) FROM jsonb_array_elements(c->'params'->'dates'->'value') WITH ORDINALITY x(d, o)) END, ' | '), 'nein')
    FROM jsonb_array_elements(v->'card_lines') c
    WHERE c->>'value' IN ('finance.note.statement_trade_before_file', 'finance.note.statement_trades_before_file') $$;
CREATE FUNCTION pg_temp.hinweis_soll(p_was text, v jsonb, p_soll text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    IF pg_temp.hinweis(v) IS DISTINCT FROM p_soll THEN RAISE EXCEPTION 'FAIL [%]: soll %, ist %', p_was, p_soll, pg_temp.hinweis(v); END IF;
END $$;
-- Ueberschrift "Schon erfasst": wie oft, und steht der Hinweis direkt darunter?
CREATE FUNCTION pg_temp.ueber_hinweis(v jsonb) RETURNS text LANGUAGE sql AS $$
    SELECT count(*) || ' Ueberschrift' || CASE WHEN bool_or(v->'card_lines'->o::int->>'value' LIKE 'finance.note.statement_trade%_before_file')
                                               THEN ', direkt davor' ELSE '' END
    FROM jsonb_array_elements(v->'card_lines') WITH ORDINALITY x(c, o) WHERE c->>'label' = 'finance.label.statement_booked' $$;
-- Deckt jede dieser Buchungen eine eigene dieser Zeilen (Tage, hoechstens 5 auseinander)? Durchprobieren
CREATE FUNCTION pg_temp.passt(p_buch int[], p_zeil int[]) RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
    IF cardinality(p_buch) = 0 THEN RETURN true; END IF;
    FOR i IN 1..cardinality(p_zeil) LOOP
        IF abs(p_buch[1] - p_zeil[i]) <= 5 AND pg_temp.passt(p_buch[2:], p_zeil[:i-1] || p_zeil[i+1:]) THEN RETURN true; END IF;
    END LOOP;
    RETURN false;
END $$;

-- ---------- 1. Zwei gleich grosse Kaeufe wenige Tage auseinander ----------
DO $$
DECLARE v jsonb; v_tx int;
BEGIN
    PERFORM pg_temp.start('a1', '2026-10-01', 1000);
    PERFORM pg_temp.zeile('a1', '2026-10-29', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('a1', '2026-11-02', 'BUY', '1', '-100');
    PERFORM pg_temp.soll('a1', '1a erster Import', pg_temp.monat('a1', '2026-11-01', 900), 1, 1, 0);
    PERFORM pg_temp.soll('a1', '1a zweiter Import, ganze Datei', pg_temp.monat('a1', '2026-12-01', 800), 2, 1, 0);

    PERFORM pg_temp.start('a2', '2026-10-01', 1000);
    PERFORM pg_temp.zeile('a2', '2026-10-29', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('a2', '2026-11-02', 'BUY', '1', '-100');
    PERFORM pg_temp.monat('a2', '2026-11-01', 900);
    PERFORM pg_temp.soll('a2', '1b zweite Datei beginnt am 01.11.', pg_temp.monat('a2', '2026-12-01', 800, '2026-11-01'), 2, 1, 0);

    PERFORM pg_temp.start('a3', '2026-10-01', 1000);
    PERFORM pg_temp.hand('a3', '2026-10-29', '1', 100);
    PERFORM pg_temp.zeile('a3', '2026-10-29', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('a3', '2026-11-02', 'BUY', '1', '-100');
    PERFORM pg_temp.soll('a3', '1c von Hand, im ersten Import abgehakt', pg_temp.monat('a3', '2026-11-01', 900), 1, 0, 1);
    PERFORM pg_temp.soll('a3', '1c zweiter Kauf, zweite Datei ab 01.11.', pg_temp.monat('a3', '2026-12-01', 800, '2026-11-01'), 2, 1, 0);

    PERFORM pg_temp.start('a4', '2026-10-01', 1000);
    PERFORM pg_temp.hand('a4', '2026-10-29', '1', 100);
    PERFORM pg_temp.uhr('2026-11-01');
    PERFORM pg_temp.bestaetigt('a4', '2026-10-31', 900);
    PERFORM pg_temp.zeile('a4', '2026-10-29', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('a4', '2026-11-02', 'BUY', '1', '-100');
    PERFORM pg_temp.soll('a4', '1d von Hand, nie abgehakt, Datei enthaelt beide', pg_temp.monat('a4', '2026-12-01', 800), 2, 1, 0);

    -- der Handeintrag traegt den spaeteren Tag, gehoert aber zur Zeile vom 30.10.
    PERFORM pg_temp.start('a5', '2026-10-01', 1000);
    PERFORM pg_temp.hand('a5', '2026-11-02', '1', 100);
    PERFORM pg_temp.zeile('a5', '2026-10-30', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('a5', '2026-11-04', 'BUY', '1', '-103');
    PERFORM pg_temp.soll('a5', '1e Handeintrag deckt die Zeile davor', pg_temp.monat('a5', '2026-11-01', 900), 1, 0, 1);
    PERFORM pg_temp.soll('a5', '1e neuer Kauf danach', pg_temp.monat('a5', '2026-12-01', 797, '2026-11-01'), 2, 1, 0);

    PERFORM pg_temp.start('a6', '2026-10-01', 1000);
    PERFORM pg_temp.hand('a6', '2026-10-29', '1', 100);
    PERFORM pg_temp.zeile('a6', '2026-10-29', 'BUY', '1', '-100');
    PERFORM pg_temp.monat('a6', '2026-11-01', 900);
    v := finance.fn_void_bank_statement(jsonb_build_object('account_id', pg_temp.konto('a6')));
    IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [1f Ruecknahme]: %', v; END IF;
    PERFORM pg_temp.soll('a6', '1f zurueckgenommen, dieselbe Datei noch einmal', pg_temp.monat('a6', '2026-11-01', 900), 1, 0, 1);

    PERFORM pg_temp.start('a7', '2026-10-01', 1000);
    PERFORM pg_temp.hand('a7', '2026-10-31', '1', 100);
    PERFORM pg_temp.uhr('2026-11-01');
    PERFORM pg_temp.bestaetigt('a7', '2026-10-31', 900);
    PERFORM pg_temp.zeile('a7', '2026-11-02', 'BUY', '1', '-100');
    PERFORM pg_temp.soll('a7', '1g Handkauf 31.10., Bankzeile 02.11.', pg_temp.monat('a7', '2026-12-01', 900), 1, 0, 1);

    PERFORM pg_temp.start('a8', '2026-10-01', 1000);
    PERFORM pg_temp.hand('a8', '2026-10-05', '5', 100);
    PERFORM pg_temp.zeile('a8', '2026-10-05', 'BUY', '5', '-500');
    PERFORM pg_temp.zeile('a8', '2026-10-29', 'SELL', '-1', '110');
    PERFORM pg_temp.zeile('a8', '2026-11-02', 'SELL', '-1', '110');
    PERFORM pg_temp.monat('a8', '2026-11-01', 610);
    PERFORM pg_temp.soll('a8', '1h zwei gleich grosse Verkaeufe', pg_temp.monat('a8', '2026-12-01', 720), 3, 1, 0);

    -- storniert: die alte Zeile darf den neuen Eintrag nur nehmen, wenn er im bestaetigten Zeitraum liegt
    PERFORM pg_temp.start('a9', '2026-10-01', 1000);
    v_tx := pg_temp.hand('a9', '2026-10-29', '1', 100);
    PERFORM finance.fn_void_transaction(jsonb_build_object('transaction_id', v_tx));
    PERFORM pg_temp.uhr('2026-11-01');
    PERFORM pg_temp.bestaetigt('a9', '2026-10-31', 1000);
    PERFORM pg_temp.hand('a9', '2026-11-02', '1', 100);
    PERFORM pg_temp.zeile('a9', '2026-10-29', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('a9', '2026-11-02', 'BUY', '1', '-100', '-1');
    PERFORM pg_temp.soll('a9', '1i storniert, spaeter von Hand', pg_temp.monat('a9', '2026-12-01', 899), 1, 0, 1, 0, -1);

    PERFORM pg_temp.start('a10', '2026-10-01', 1000);
    v_tx := pg_temp.hand('a10', '2026-10-29', '1', 100);
    PERFORM finance.fn_void_transaction(jsonb_build_object('transaction_id', v_tx));
    PERFORM pg_temp.hand('a10', '2026-10-30', '1', 100);
    PERFORM pg_temp.uhr('2026-11-01');
    PERFORM pg_temp.bestaetigt('a10', '2026-10-31', 900);
    PERFORM pg_temp.zeile('a10', '2026-10-29', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('a10', '2026-11-02', 'BUY', '1', '-100');
    PERFORM pg_temp.soll('a10', '1j storniert und mit 30.10. neu eingetragen', pg_temp.monat('a10', '2026-12-01', 800), 2, 1, 0);

    PERFORM pg_temp.start('a11', '2026-10-01', 1000);
    PERFORM pg_temp.hand('a11', '2026-10-05', '1', 100);
    PERFORM pg_temp.hand('a11', '2026-10-05', '1', 100);
    PERFORM pg_temp.zeile('a11', '2026-10-05', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('a11', '2026-10-05', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('a11', '2026-10-05', 'BUY', '1', '-100');
    PERFORM pg_temp.soll('a11', '1k zwei Handkaeufe, drei Zeilen am selben Tag', pg_temp.monat('a11', '2026-11-01', 700), 3, 1, 2);

    PERFORM pg_temp.start('a12', '2026-10-01', 1000);
    PERFORM pg_temp.hand('a12', '2026-10-05', '2', 100);
    PERFORM pg_temp.zeile('a12', '2026-10-05', 'BUY', '2', '-200');
    PERFORM pg_temp.zeile('a12', '2026-10-29', 'DIVIDEND', '', '5');
    PERFORM pg_temp.zeile('a12', '2026-11-02', 'DIVIDEND', '', '5');
    PERFORM pg_temp.monat('a12', '2026-11-01', 805);
    PERFORM pg_temp.soll('a12', '1l zwei gleich hohe Dividenden', pg_temp.monat('a12', '2026-12-01', 810), 2, 1, 0);

    -- dieselbe ISIN in zwei Depots eines Verrechnungskontos
    PERFORM pg_temp.start('a13', '2026-10-01', 1000);
    PERFORM finance.fn_create_account(jsonb_build_object('name', '__tb_a13_Zweit__', 'account_type', 'stocks_depot', 'currency', 'EUR',
                'settlement_id', pg_temp.konto('a13')));
    PERFORM pg_temp.hand('a13', '2026-10-03', '2', 100);
    PERFORM pg_temp.hand('a13', '2026-10-05', '1', 100, jsonb_build_object('depot_id', pg_temp.konto('a13', 'Zweit')));
    PERFORM pg_temp.zeile('a13', '2026-10-03', 'BUY', '2', '-200');
    PERFORM pg_temp.zeile('a13', '2026-10-05', 'BUY', '1', '-100');
    PERFORM pg_temp.soll('a13', '1m gleiche ISIN in zwei Depots', pg_temp.monat('a13', '2026-11-01', 700), 3, 0, 2);

    -- der selbe Tag gewinnt, darf der anderen Zeile aber nicht den einzigen moeglichen Eintrag nehmen
    PERFORM pg_temp.start('a14', '2026-11-01', 1000);
    PERFORM pg_temp.hand('a14', '2026-11-05', '1', 100);
    PERFORM pg_temp.hand('a14', '2026-11-09', '1', 100);
    PERFORM pg_temp.zeile('a14', '2026-11-03', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('a14', '2026-11-05', 'BUY', '1', '-100');
    PERFORM pg_temp.soll('a14', '1n beide Eintraege nach ihrer Bankzeile', pg_temp.monat('a14', '2026-12-01', 800), 2, 0, 2);

    PERFORM pg_temp.start('a15', '2026-10-01', 1000);
    PERFORM pg_temp.hand('a15', '2026-10-30', '1', 100);
    PERFORM pg_temp.hand('a15', '2026-11-02', '1', 100);
    PERFORM pg_temp.zeile('a15', '2026-11-02', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('a15', '2026-11-05', 'BUY', '1', '-100');
    PERFORM pg_temp.soll('a15', '1o beide Eintraege vor ihrer Bankzeile', pg_temp.monat('a15', '2026-12-01', 800), 2, 0, 2);

    PERFORM pg_temp.start('a16', '2026-11-01', 1000);
    PERFORM pg_temp.hand('a16', '2026-11-05', '1', 100);
    PERFORM pg_temp.hand('a16', '2026-11-09', '1', 100);
    PERFORM pg_temp.hand('a16', '2026-11-13', '1', 100);
    PERFORM pg_temp.zeile('a16', '2026-11-03', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('a16', '2026-11-05', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('a16', '2026-11-09', 'BUY', '1', '-100');
    PERFORM pg_temp.soll('a16', '1p drei Eintraege, der Tausch geht ueber zwei Zeilen', pg_temp.monat('a16', '2026-12-01', 700), 3, 0, 3);

    -- eine Zeile bis zum Schnitt loest keinen Tausch aus: der Eintrag vom 05.11. wartet noch auf seine Bankzeile vom 08.11.
    PERFORM pg_temp.start('a17', '2026-10-01', 1000);
    PERFORM pg_temp.hand('a17', '2026-10-31', '1', 100);
    PERFORM pg_temp.uhr('2026-11-01');
    PERFORM pg_temp.bestaetigt('a17', '2026-10-31', 900);
    PERFORM pg_temp.hand('a17', '2026-11-05', '1', 100);
    PERFORM pg_temp.zeile('a17', '2026-10-27', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('a17', '2026-11-02', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('a17', '2026-11-08', 'BUY', '1', '-100');
    PERFORM pg_temp.soll('a17', '1q alte Zeile loest keinen Tausch aus', pg_temp.monat('a17', '2026-11-07', 900), 2, 0, 1, 0, 100);
    PERFORM pg_temp.soll('a17', '1q spaete Bankzeile findet ihren Eintrag', pg_temp.monat('a17', '2026-12-01', 800), 2, 0, 1, 0, -100);
END $$;

-- ---------- 2. Uebernommener Bestand ----------
DO $$
DECLARE v jsonb; v_grund text;
BEGIN
    PERFORM pg_temp.start('b1', '2026-10-01', 1000);
    PERFORM pg_temp.hand('b1', '2026-10-30', '10', 80, '{"existing_position":true}');
    PERFORM pg_temp.zeile('b1', '2026-10-28', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('b1', '2026-11-02', 'BUY', '1', '-100', '-1');
    PERFORM pg_temp.monat('b1', '2026-11-01', 1000);
    PERFORM pg_temp.hand('b1', '2026-11-02', '1', 100);
    PERFORM pg_temp.soll('b1', '2a Kauf in der Uebernahme nimmt dem Kauf danach nicht den Eintrag',
                         pg_temp.monat('b1', '2026-12-01', 899), 11, 0, 1, 0, -1);

    PERFORM pg_temp.start('b2', '2026-10-01', 1000);
    PERFORM pg_temp.hand('b2', '2026-10-20', '1', 80, '{"existing_position":true}');
    PERFORM pg_temp.zeile('b2', '2026-10-23', 'BUY', '1', '-100');
    PERFORM pg_temp.soll('b2', '2b Kauf drei Tage nach einer gleich grossen Uebernahme', pg_temp.monat('b2', '2026-11-01', 900), 2, 1, 0);

    PERFORM pg_temp.start('b3', '2026-10-01', 1000);
    PERFORM pg_temp.hand('b3', '2026-10-20', '2', 80, '{"existing_position":true}');
    PERFORM pg_temp.hand('b3', '2026-10-22', '1', 103);
    PERFORM pg_temp.zeile('b3', '2026-10-10', 'BUY', '1', '-90');
    PERFORM pg_temp.zeile('b3', '2026-10-19', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('b3', '2026-10-22', 'BUY', '1', '-103');
    v := pg_temp.monat('b3', '2026-11-01', 707);
    PERFORM pg_temp.soll('b3', '2c Uebernahme ersetzt, Handkauf danach', v, 3, 0, 3);

    PERFORM pg_temp.start('b4', '2026-10-01', 1000);
    PERFORM pg_temp.hand('b4', '2026-10-20', '10', 80, '{"existing_position":true}');
    PERFORM pg_temp.zeile('b4', '2026-10-05', 'BUY', '15', '-1200');
    PERFORM pg_temp.zeile('b4', '2026-10-10', 'SELL', '-5', '500');
    v := pg_temp.monat('b4', '2026-11-01', 300);
    IF (SELECT sum(h.shares) FROM finance.depot_holdings h WHERE h.account_id = pg_temp.konto('b4', 'Depot')) <> 10
       OR jsonb_array_length(v->'trades') <> 0 THEN
        RAISE EXCEPTION 'FAIL [2d Verkauf vor der Uebernahme]: %', v - 'card_lines' - 'eingabe';
    END IF;
    RAISE NOTICE 'PASS [2d Kauf 15, Verkauf 5, Uebernahme 10 bleibt 10]';

    PERFORM pg_temp.start('b5', '2026-10-01', 1000);
    PERFORM pg_temp.hand('b5', '2026-10-20', '10', 80, '{"existing_position":true}');
    PERFORM pg_temp.zeile('b5', '2026-10-10', 'SELL', '-5', '500');
    v := pg_temp.monat('b5', '2026-11-01', 1500);
    PERFORM pg_temp.soll('b5', '2e Verkauf vor der Uebernahme', v, 10, 0, 0, 0, 500);
    v_grund := v->'trades_blocked'->0->>'reason';
    IF v_grund IS DISTINCT FROM 'before_takeover' OR v::text NOT LIKE '%finance.tpl.statement_trade_before_takeover%' THEN
        RAISE EXCEPTION 'FAIL [2e Grund]: %', v->'trades_blocked'; END IF;

    PERFORM pg_temp.start('b6', '2026-10-01', 1000);
    PERFORM pg_temp.hand('b6', '2026-10-20', '10', 80, '{"existing_position":true}');
    PERFORM pg_temp.zeile('b6', '2026-10-20', 'SELL', '-5', '500');
    v := pg_temp.monat('b6', '2026-11-01', 1500);
    PERFORM pg_temp.soll('b6', '2f Verkauf am Tag der Uebernahme', v, 10, 0, 0, 0, 500);
    v_grund := v->'trades_blocked'->0->>'reason';
    IF v_grund IS DISTINCT FROM 'takeover_day_unclear' OR v::text NOT LIKE '%finance.tpl.statement_trade_takeover_day_unclear%' THEN
        RAISE EXCEPTION 'FAIL [2f Grund]: %', v->'trades_blocked'; END IF;

    -- eine Dividende vor der Uebernahme ist echtes Geld: sie steckt nicht im Bestand
    PERFORM pg_temp.start('b7', '2026-10-01', 1000);
    PERFORM pg_temp.hand('b7', '2026-10-20', '10', 80, '{"existing_position":true}');
    PERFORM pg_temp.zeile('b7', '2026-10-10', 'DIVIDEND', '', '5');
    PERFORM pg_temp.soll('b7', '2g Dividende vor der Uebernahme', pg_temp.monat('b7', '2026-11-01', 1005), 10, 1, 0);

    -- ohne bestaetigten Stand gibt es keinen Schnitt: nur das Ersetzen laeuft
    PERFORM pg_temp.start('b8', '2026-10-01', 1000);
    UPDATE finance.accounts SET opening_balance_date = NULL WHERE id = pg_temp.konto('b8');
    PERFORM pg_temp.hand('b8', '2026-10-20', '2', 80, '{"existing_position":true}');
    PERFORM pg_temp.hand('b8', '2026-10-22', '1', 103);
    PERFORM pg_temp.zeile('b8', '2026-10-10', 'BUY', '1', '-90');
    PERFORM pg_temp.zeile('b8', '2026-10-19', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('b8', '2026-10-22', 'BUY', '1', '-103');
    PERFORM pg_temp.uhr('2026-11-01');
    v := finance.fn_replace_takeover_with_lots(jsonb_build_object('account_name', '__tb_b8_Cash__', 'table', jsonb_build_object('rows',
             jsonb_build_array('["datetime","date","account_type","category","type","asset_class","name","symbol","shares","price","amount","fee","tax","currency","original_amount","original_currency","fx_rate","description","transaction_id","counterparty_name","counterparty_iban","payment_reference","mcc_code"]'::jsonb)
             || (SELECT jsonb_agg(z.r ORDER BY z.n) FROM t_zeile z WHERE z.k = 'b8'))));
    IF jsonb_array_length(v->'replaced') IS DISTINCT FROM 1
       OR (SELECT sum(h.shares) FROM finance.depot_holdings h WHERE h.account_id = pg_temp.konto('b8', 'Depot')) <> 3 THEN
        RAISE EXCEPTION 'FAIL [2h Ersetzen ohne bestaetigten Stand]: %', v; END IF;
    RAISE NOTICE 'PASS [2h Ersetzen ohne bestaetigten Stand]';
END $$;

-- ---------- 3. Sparplan-Kaeufe ----------
DO $$
DECLARE v jsonb; v_neu jsonb; v_rp int; v_tx int; v_ziel int; v_n int; v_stand numeric; v_topf int;
BEGIN
    -- frei eingetragen, einmal ohne und einmal mit 1 Euro Gebuehr in der Bankzeile; danach meldet die Bestaetigung "schon gebucht"
    FOR v_n IN 0..1 LOOP
        PERFORM pg_temp.start('c' || v_n, '2026-11-01', 1000);
        v_rp := pg_temp.sparplan('c' || v_n, '2026-11-05');
        PERFORM pg_temp.hand('c' || v_n, '2026-11-05', '1', 100);
        PERFORM pg_temp.zeile('c' || v_n, '2026-11-05', 'BUY', '1', '-100', CASE v_n WHEN 1 THEN '-1' ELSE '' END);
        PERFORM pg_temp.soll('c' || v_n, '3a Sparplan frei eingetragen, Gebuehr ' || v_n,
                             pg_temp.monat('c' || v_n, '2026-12-01', 900 - v_n), 1, 0, 1, 0, -v_n);
        v := finance.fn_book_savings_plan_execution(jsonb_build_object('recurring_payment_id', v_rp, 'due_date', '2026-11-05',
                 'transaction_date', '2026-11-05', 'shares', '1', 'price_per_share', '100'));
        IF v->>'code' IS DISTINCT FROM 'already_booked' THEN RAISE EXCEPTION 'FAIL [3a spaetere Bestaetigung]: %', v; END IF;
    END LOOP;

    -- woechentlich, am 31.10. bestaetigt, die Bank bucht am 02.11.
    PERFORM pg_temp.start('c2', '2026-10-01', 1000);
    v_rp := pg_temp.sparplan('c2', '2026-10-31', '{"schedule_unit":"week","schedule_day_of_month":null,"depot_execution_days":"none"}');
    PERFORM pg_temp.uhr('2026-10-31');
    v := finance.fn_book_savings_plan_execution(jsonb_build_object('recurring_payment_id', v_rp, 'due_date', '2026-10-31',
             'transaction_date', '2026-10-31', 'shares', '1', 'price_per_share', '100'));
    IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP c2: %', v; END IF;
    PERFORM pg_temp.uhr('2026-11-01');
    PERFORM pg_temp.bestaetigt('c2', '2026-10-31', 900);
    PERFORM pg_temp.zeile('c2', '2026-11-02', 'BUY', '1', '-100');
    PERFORM pg_temp.soll('c2', '3b woechentlich, Bankzeile zwei Tage spaeter', pg_temp.monat('c2', '2026-11-05', 900), 1, 0, 1);

    -- Sparplan-Zeile plus gleich grosser Einzelkauf, nur der Einzelkauf steht schon da: der Termin gehoert zur Zeile seines Tages
    PERFORM pg_temp.start('c3', '2026-11-01', 1000);
    v_rp := pg_temp.sparplan('c3', '2026-11-05');
    PERFORM pg_temp.hand('c3', '2026-11-08', '1', 100);
    PERFORM pg_temp.zeile('c3', '2026-11-05', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('c3', '2026-11-08', 'BUY', '1', '-100');
    PERFORM pg_temp.soll('c3', '3c Sparplan und gleich grosser Einzelkauf', pg_temp.monat('c3', '2026-12-01', 800), 2, 1, 1);
    IF (SELECT t.transaction_date FROM finance.transactions t WHERE t.recurring_payment_id = v_rp) IS DISTINCT FROM DATE '2026-11-05' THEN
        RAISE EXCEPTION 'FAIL [3c der Termin haengt am falschen Kauf]'; END IF;

    -- Sparplan mit Sparziel: verknuepft = Reserve steigt wie bei der bestaetigten Ausfuehrung, die Karte sagt es
    PERFORM pg_temp.start('c4', '2026-11-01', 1000);
    v_rp := pg_temp.sparplan('c4', '2026-11-05');
    v_topf := (finance.fn_create_account(jsonb_build_object('name', '__tb_c4_Topf__', 'account_type', 'cash', 'currency', 'EUR'))->>'account_id')::int;
    v := finance.fn_create_savings_goal(jsonb_build_object('name', '__tb_c4_Ziel__', 'target_amount', 5000, 'target_date', '2036-11-01',
             'reserve_account_id', v_topf, 'account_id', pg_temp.konto('c4'), 'schedule_day_of_month', 28, 'first_payment_date', '2027-10-28'));
    IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP c4 Ziel: %', v; END IF;
    v_ziel := (v->>'goal_id')::int;
    v := finance.fn_set_savings_goal(jsonb_build_object('goal_id', v_ziel, 'link_savings_plan_name', '__tb_c4_Plan__'));
    IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP c4 Verknuepfung: %', v; END IF;
    v_tx := pg_temp.hand('c4', '2026-11-05', '1', 100);
    PERFORM pg_temp.zeile('c4', '2026-11-05', 'BUY', '1', '-100');
    v := pg_temp.monat('c4', '2026-12-01', 900, p_buchen => false);
    IF v->'already_booked'->0->>'recurring_payment_id' IS DISTINCT FROM v_rp::text OR v->'already_booked'->0->>'due_date' IS DISTINCT FROM '2026-11-05'
       OR (SELECT count(*) FROM jsonb_array_elements(v->'card_lines') c WHERE c->'value'->>'value' = 'finance.tpl.statement_booked_as_plan_row'
             AND c->'value'->'params'->>'plan' = '__tb_c4_Plan__') <> 1 THEN
        RAISE EXCEPTION 'FAIL [3d Karte nennt den Sparplan]: % %', v->'already_booked', v->'card_lines'; END IF;
    -- der Termin faellt zwischen Karte und Tipp weg (uebersprungen): die Karte stimmt nicht mehr
    INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date) VALUES (v_rp, '2026-11-05');
    v_neu := finance.fn_apply_bank_statement(v->'eingabe' || jsonb_build_object('fingerprint', v->>'fingerprint'));
    IF v_neu->>'code' IS DISTINCT FROM 'stale_preview' THEN RAISE EXCEPTION 'FAIL [3d Fingerabdruck]: %', v_neu; END IF;
    DELETE FROM finance.recurring_payment_skips WHERE recurring_payment_id = v_rp;
    PERFORM pg_temp.soll('c4', '3d Sparplan mit Sparziel', pg_temp.monat('c4', '2026-12-01', 900), 1, 0, 1);
    SELECT current_amount INTO v_stand FROM finance.savings_goal_progress WHERE id = v_ziel;
    IF v_stand IS DISTINCT FROM 100 THEN RAISE EXCEPTION 'FAIL [3d Sparziel]: soll 100, ist %', v_stand; END IF;

    -- Ruecknahme: der Handeintrag bleibt, Termin und Reserve sind wieder wie vorher; ein zweiter Durchlauf zaehlt nicht doppelt
    v := finance.fn_void_bank_statement(jsonb_build_object('account_id', pg_temp.konto('c4')));
    SELECT current_amount INTO v_stand FROM finance.savings_goal_progress WHERE id = v_ziel;
    IF (v->>'ok')::boolean IS DISTINCT FROM true OR v_stand IS DISTINCT FROM 0
       OR NOT EXISTS (SELECT 1 FROM finance.transactions t WHERE t.id = v_tx AND t.recurring_payment_id IS NULL AND t.recurring_due_date IS NULL)
       OR NOT EXISTS (SELECT 1 FROM finance.fn_recurring_due_open(DATE '2026-11-01', DATE '2026-11-10') o WHERE o.recurring_payment_id = v_rp) THEN
        RAISE EXCEPTION 'FAIL [3e Ruecknahme]: % Ziel %', v, v_stand; END IF;
    PERFORM pg_temp.soll('c4', '3e dieselbe Datei nach der Ruecknahme', pg_temp.monat('c4', '2026-12-01', 900), 1, 0, 1);
    v := finance.fn_void_bank_statement(jsonb_build_object('account_id', pg_temp.konto('c4')));
    PERFORM finance.fn_void_transaction(jsonb_build_object('transaction_id', v_tx));
    SELECT current_amount INTO v_stand FROM finance.savings_goal_progress WHERE id = v_ziel;
    IF v_stand IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'FAIL [3e Storno nach der Ruecknahme zaehlt die Reserve doppelt]: %', v_stand; END IF;
    RAISE NOTICE 'PASS [3e Ruecknahme samt Reserve]';
END $$;

-- der Auszug bucht die Einzahlung ins Sparziel (Dauerauftrag) und verknuepft danach den schon eingetragenen Kauf, der sie verbraucht:
-- die Ruecknahme loest erst die Verknuepfung, sonst fehlte dem Ziel beim Loeschen der Einzahlung das Geld des Kaufs
DO $$
DECLARE v jsonb; v_giro int; v_ziel int; v_rp int; v_tx int; v_ist text;
BEGIN
    PERFORM pg_temp.start('c6', '2026-11-01', 0);
    v_giro := (finance.fn_create_account(jsonb_build_object('name', '__tb_c6_Giro__', 'account_type', 'cash', 'currency', 'EUR',
                  'opening_balance', 5000, 'opening_balance_date', '2026-11-01'))->>'account_id')::int;
    v_rp := pg_temp.sparplan('c6', '2026-11-05');
    v := finance.fn_create_savings_goal(jsonb_build_object('name', '__tb_c6_Ziel__', 'target_amount', 5000, 'monthly_savings_rate', 100,
             'reserve_account_id', pg_temp.konto('c6'), 'account_id', v_giro, 'schedule_day_of_month', 3, 'first_payment_date', '2026-11-03'));
    IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP c6 Ziel: %', v; END IF;
    v_ziel := (v->>'goal_id')::int;
    v := finance.fn_set_savings_goal(jsonb_build_object('goal_id', v_ziel, 'link_savings_plan_name', '__tb_c6_Plan__'));
    IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP c6 Verknuepfung: %', v; END IF;
    v_tx := pg_temp.hand('c6', '2026-11-05', '1', 100);
    INSERT INTO t_zeile (k, d, r) VALUES ('c6', '2026-11-03', jsonb_build_array('2026-11-03T10:00:00Z', '2026-11-03', 'DEFAULT', 'CASH', 'CUSTOMER_INBOUND',
        '', '', '', '', '', '100', '', '', 'EUR', '', '', '', 'Sparrate', 'tb-c6-ein', '', '', '', ''));
    PERFORM pg_temp.zeile('c6', '2026-11-05', 'BUY', '1', '-100');
    v := pg_temp.monat('c6', '2026-12-01', 0);
    SELECT string_agg(a.name || ' ' || trim_scale(s.share_eur), ', ' ORDER BY a.name) INTO v_ist
      FROM finance.savings_goal_account_share s JOIN finance.accounts a ON a.id = s.account_id WHERE s.goal_id = v_ziel AND s.share_eur <> 0;
    IF v_ist IS DISTINCT FROM '__tb_c6_Depot__ 100'
       OR (SELECT recurring_payment_id FROM finance.transactions WHERE id = v_tx) IS DISTINCT FROM v_rp
       OR NOT EXISTS (SELECT 1 FROM finance.transactions t WHERE t.savings_goal_id = v_ziel AND t.amount = 100 AND t.bank_statement_id IS NOT NULL) THEN
        RAISE EXCEPTION 'FAIL [3g Auszug bucht die Einzahlung und verknuepft den Kauf]: Anteile % %', v_ist, v->'app'; END IF;
    v := finance.fn_void_bank_statement(jsonb_build_object('account_id', pg_temp.konto('c6')));
    IF (v->>'ok')::boolean IS DISTINCT FROM true
       OR (SELECT current_amount FROM finance.savings_goal_progress WHERE id = v_ziel) IS DISTINCT FROM 0
       OR EXISTS (SELECT 1 FROM finance.transactions t WHERE t.savings_goal_id = v_ziel)
       OR NOT EXISTS (SELECT 1 FROM finance.transactions t WHERE t.id = v_tx AND t.recurring_payment_id IS NULL) THEN
        RAISE EXCEPTION 'FAIL [3g Ruecknahme]: % Ziel %', v, (SELECT current_amount FROM finance.savings_goal_progress WHERE id = v_ziel); END IF;
    PERFORM pg_temp.monat('c6', '2026-12-01', 0);
    RAISE NOTICE 'PASS [3g Einzahlung und verknuepfter Kauf im selben Auszug, Ruecknahme und dieselbe Datei noch einmal]';
END $$;

-- zwei gebuchte Ausfuehrungen, jede vier Tage vor ihrer Bankzeile: die naechste Buchung (13.11. fuer den 10.11.) waere die falsche
DO $$
DECLARE v jsonb; v_rp int; v_ist text;
BEGIN
    PERFORM pg_temp.start('c5', '2026-11-01', 1000);
    v_rp := pg_temp.sparplan('c5', '2026-11-06', '{"schedule_unit":"week","schedule_day_of_month":null,"depot_execution_days":"none"}');
    PERFORM pg_temp.hand('c5', '2026-11-06', '1', 100, jsonb_build_object('recurring_payment_id', v_rp, 'due_date', '2026-11-06'));
    PERFORM pg_temp.hand('c5', '2026-11-13', '1', 100, jsonb_build_object('recurring_payment_id', v_rp, 'due_date', '2026-11-13'));
    PERFORM pg_temp.zeile('c5', '2026-11-10', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('c5', '2026-11-17', 'BUY', '1', '-100');
    v := pg_temp.monat('c5', '2026-11-19', 800);
    PERFORM pg_temp.soll('c5', '3f zwei gebuchte Ausfuehrungen, Bank bucht je vier Tage spaeter', v, 2, 0, 2);
    SELECT string_agg(concat_ws(' ', b->>'line_date', b->>'tx_date', b->>'due_date', b->>'name', (b->>'recurring_payment_id')::int = v_rp), ', ' ORDER BY b->>'line_date')
    INTO v_ist FROM jsonb_array_elements(v->'already_booked') b;
    IF v_ist IS DISTINCT FROM '2026-11-10 2026-11-06 2026-11-06 Sparplan __tb_c5_Plan__ t, 2026-11-17 2026-11-13 2026-11-13 Sparplan __tb_c5_Plan__ t' THEN
        RAISE EXCEPTION 'FAIL [3f Karte nennt weiter den Sparplan]: %', v_ist; END IF;
END $$;

-- ---------- 4. Eintrag von Hand vor dem Dateibeginn, gleich grosse Zeile kurz danach: nicht buchen, auf der Karte nennen ----------
DO $$
DECLARE v jsonb;
BEGIN
    PERFORM pg_temp.start('d1', '2026-10-01', 1000);
    PERFORM pg_temp.hand('d1', '2026-10-29', '1', 100);
    PERFORM pg_temp.uhr('2026-11-01');
    PERFORM pg_temp.bestaetigt('d1', '2026-10-31', 900);
    PERFORM pg_temp.zeile('d1', '2026-10-29', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('d1', '2026-11-02', 'BUY', '1', '-100');
    v := pg_temp.monat('d1', '2026-12-01', 800, '2026-11-01', false);
    IF jsonb_array_length(v->'trades') <> 0 OR pg_temp.hinweis(v) <> '2026-10-29: 2026-11-02' THEN
        RAISE EXCEPTION 'FAIL [4a Hinweis]: % %', v->'trades', pg_temp.hinweis(v); END IF;
    -- der Weg aus dem Hinweis: nicht bestaetigen, sondern eine Datei schicken, die frueher beginnt
    v := pg_temp.monat('d1', '2026-12-01', 800);
    IF pg_temp.hinweis(v) <> 'nein' THEN RAISE EXCEPTION 'FAIL [4a fruehere Datei ohne Hinweis]: %', v->'card_lines'; END IF;
    PERFORM pg_temp.soll('d1', '4a fruehere Datei bucht den zweiten Kauf', v, 2, 1, 0);

    -- die erste Datei endete am 27.11., geschickt am 01.12.: sie hat den Handeintrag vom 29.11. nie gesehen
    PERFORM pg_temp.start('d2', '2026-10-01', 1000);
    PERFORM pg_temp.hand('d2', '2026-11-29', '1', 100);
    PERFORM pg_temp.zeile('d2', '2026-11-27', 'BUY', '3', '-300');
    PERFORM pg_temp.soll('d2', '4b erste Datei', pg_temp.monat('d2', '2026-12-01', 600), 4, 1, 0);
    PERFORM pg_temp.zeile('d2', '2026-12-02', 'BUY', '1', '-100');
    v := pg_temp.monat('d2', '2026-12-10', 600, '2026-12-01');
    IF pg_temp.hinweis(v) <> '2026-11-29: 2026-12-02' THEN RAISE EXCEPTION 'FAIL [4b Hinweis]: %', pg_temp.hinweis(v); END IF;
    PERFORM pg_temp.soll('d2', '4b zweite Datei bucht ihn nicht noch einmal', v, 4, 0, 1);

    -- derselbe Kauf, die Bank bucht am Monatsanfang: genau einmal, mit Hinweis; nach dem Abhaken ist er erledigt
    PERFORM pg_temp.start('d3', '2026-10-01', 1000);
    PERFORM pg_temp.hand('d3', '2026-10-31', '1', 100);
    PERFORM pg_temp.uhr('2026-11-01');
    PERFORM pg_temp.bestaetigt('d3', '2026-10-31', 900);
    PERFORM pg_temp.zeile('d3', '2026-11-02', 'BUY', '1', '-100');
    v := pg_temp.monat('d3', '2026-12-01', 900, '2026-11-01');
    IF pg_temp.hinweis(v) <> '2026-10-31: 2026-11-02' THEN RAISE EXCEPTION 'FAIL [4c Hinweis]: %', pg_temp.hinweis(v); END IF;
    PERFORM pg_temp.soll('d3', '4c Bank bucht im neuen Monat', v, 1, 0, 1);

    -- erster Eintrag der Datei ein Tag nach dem Handeintrag, davor keine Datei: seine Bankzeile kann vor dem 05.11. liegen
    PERFORM pg_temp.start('d4', '2026-10-01', 1000);
    PERFORM pg_temp.hand('d4', '2026-11-04', '1', 100);
    PERFORM pg_temp.zeile('d4', '2026-11-05', 'BUY', '1', '-100');
    v := pg_temp.monat('d4', '2026-12-01', 900, p_buchen => false);
    IF jsonb_array_length(v->'already_booked') <> 1 OR pg_temp.hinweis(v) <> '2026-11-04: 2026-11-05' THEN
        RAISE EXCEPTION 'FAIL [4d Hinweis auch nach dem Schnitt]: % %', pg_temp.hinweis(v), v->'already_booked'; END IF;

    -- ist der Eintrag vom 29.10. ein anderer Kauf, kann jede der beiden Zeilen der neue sein: die Karte nennt beide
    PERFORM pg_temp.start('d5', '2026-10-01', 1000);
    PERFORM pg_temp.hand('d5', '2026-10-29', '1', 100);
    PERFORM pg_temp.uhr('2026-11-01');
    PERFORM pg_temp.bestaetigt('d5', '2026-10-31', 900);
    PERFORM pg_temp.hand('d5', '2026-11-02', '1', 100);
    PERFORM pg_temp.zeile('d5', '2026-11-02', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('d5', '2026-11-05', 'BUY', '1', '-100');
    v := pg_temp.monat('d5', '2026-12-01', 800, '2026-11-02');
    IF pg_temp.hinweis(v) <> '2026-10-29: 2026-11-02 2026-11-05' THEN RAISE EXCEPTION 'FAIL [4e Hinweis nach dem Umhaengen]: %', pg_temp.hinweis(v); END IF;
    PERFORM pg_temp.soll('d5', '4e umgehaengt, nichts neu', v, 2, 0, 2);

    -- dasselbe, die umgehaengte Zeile vom 29.10. liegt schon im bestaetigten Zeitraum
    PERFORM pg_temp.start('d6', '2026-10-01', 1000);
    PERFORM pg_temp.hand('d6', '2026-10-27', '1', 100);
    PERFORM pg_temp.hand('d6', '2026-10-28', '1', 100);
    PERFORM pg_temp.uhr('2026-11-01');
    PERFORM pg_temp.bestaetigt('d6', '2026-10-31', 800);
    PERFORM pg_temp.zeile('d6', '2026-10-29', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('d6', '2026-11-02', 'BUY', '1', '-100');
    v := pg_temp.monat('d6', '2026-12-01', 800, '2026-10-29');
    IF pg_temp.hinweis(v) <> '2026-10-27: 2026-10-29 2026-11-02' THEN RAISE EXCEPTION 'FAIL [4f Hinweis, alte Zeile umgehaengt]: %', pg_temp.hinweis(v); END IF;
    PERFORM pg_temp.soll('d6', '4f alte Zeile umgehaengt, nichts neu', v, 2, 0, 1);
    RAISE NOTICE 'PASS [4a-4f Hinweis auf der Karte]';

    -- erster Import, der Schnitt ist der Kontobeginn: die Datei faengt erst nach dem Eintrag an
    PERFORM pg_temp.start('d7', '2026-09-30', 1000);
    PERFORM pg_temp.hand('d7', '2026-10-29', '1', 100);
    PERFORM pg_temp.zeile('d7', '2026-11-02', 'BUY', '1', '-100');
    PERFORM pg_temp.hinweis_soll('4g erster Import', pg_temp.monat('d7', '2026-12-01', 900, p_buchen => false), '2026-10-29: 2026-11-02');

    -- der Eintrag traegt den spaeteren Tag, seine Bankzeile vom 28.10. liegt vor der Datei
    PERFORM pg_temp.start('d8', '2026-10-01', 1000);
    PERFORM pg_temp.hand('d8', '2026-10-30', '1', 100);
    PERFORM pg_temp.uhr('2026-11-01');
    PERFORM pg_temp.bestaetigt('d8', '2026-10-31', 900);
    PERFORM pg_temp.zeile('d8', '2026-10-29', 'BUY', '7', '-1');
    PERFORM pg_temp.zeile('d8', '2026-11-02', 'BUY', '1', '-100');
    PERFORM pg_temp.hinweis_soll('4h Bankzeile vor der Datei', pg_temp.monat('d8', '2026-12-01', 900, p_buchen => false), '2026-10-30: 2026-11-02');

    -- der erste Auszug begann fuer das Konto am 02.10., seine Datei erst am 01.11.; ein fehlender Kauf und eine fehlende
    -- Gutschrift heben sich auf, die Luecke ist 0: der Haken beweist trotzdem nichts
    PERFORM pg_temp.start('d9', '2026-10-01', 1000);
    PERFORM pg_temp.uhr('2026-10-02');
    PERFORM pg_temp.bestaetigt('d9', '2026-10-01', 1000);
    PERFORM pg_temp.hand('d9', '2026-10-29', '1', 100);
    PERFORM pg_temp.hand('d9', '2026-11-02', '1', 100);
    PERFORM pg_temp.zeile('d9', '2026-11-02', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('d9', '2026-11-06', 'BUY', '1', '-100');
    v := pg_temp.monat('d9', '2026-11-06', 800, '2026-11-01');
    IF v->>'export_gap' IS DISTINCT FROM '0' AND (v->>'export_gap')::numeric <> 0 THEN RAISE EXCEPTION 'FAIL [4i Aufbau]: Luecke %', v->'export_gap'; END IF;
    PERFORM pg_temp.hinweis_soll('4i abgehakt, Luecke hebt sich auf', pg_temp.monat('d9', '2026-12-01', 800, '2026-11-01', false), '2026-10-29: 2026-11-02 2026-11-06');

    -- ohne Luecke zwischen zwei Dateien ist ein Eintrag am Monatsanfang nicht zweifelhaft, am selben Tag wie seine Zeile nie
    PERFORM pg_temp.start('d10', '2026-10-01', 1000);
    PERFORM pg_temp.zeile('d10', '2026-10-05', 'BUY', '3', '-300');
    PERFORM pg_temp.monat('d10', '2026-11-01', 700);
    PERFORM pg_temp.hand('d10', '2026-11-01', '1', 100);
    PERFORM pg_temp.hand('d10', '2026-11-20', '2', 100);
    PERFORM pg_temp.zeile('d10', '2026-11-01', 'BUY', '9', '-1');
    PERFORM pg_temp.zeile('d10', '2026-11-03', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('d10', '2026-11-20', 'BUY', '2', '-200');
    PERFORM pg_temp.hinweis_soll('4j Dateien schliessen aneinander an', pg_temp.monat('d10', '2026-12-01', 399, '2026-11-01', false), 'nein');
    PERFORM pg_temp.start('d11', '2026-11-01', 1000);
    PERFORM pg_temp.hand('d11', '2026-11-05', '1', 100);
    PERFORM pg_temp.zeile('d11', '2026-11-05', 'BUY', '1', '-100');
    PERFORM pg_temp.hinweis_soll('4j Zeile am Tag des Eintrags', pg_temp.monat('d11', '2026-12-01', 900, p_buchen => false), 'nein');
    RAISE NOTICE 'PASS [4g-4j Zweifel nach dem ersten Tag der Datei]';
END $$;

-- ---------- 5. Die Karte nennt jeden Kauf der Datei, der neu sein kann ----------
DO $$
DECLARE v jsonb; k text;
BEGIN
    -- die Zeile von heute bucht dieser Check noch nicht, sie haengt aber schon um
    PERFORM pg_temp.start('e2', '2026-10-01', 1000);
    PERFORM pg_temp.hand('e2', '2026-10-29', '1', 100);
    PERFORM pg_temp.uhr('2026-11-01');
    PERFORM pg_temp.bestaetigt('e2', '2026-10-31', 900);
    PERFORM pg_temp.hand('e2', '2026-11-02', '1', 100);
    PERFORM pg_temp.zeile('e2', '2026-11-02', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('e2', '2026-11-06', 'BUY', '1', '-100');
    v := pg_temp.monat('e2', '2026-11-06', 800, '2026-11-01');
    PERFORM pg_temp.hinweis_soll('5b Tausch durch die Zeile von heute', v, '2026-10-29: 2026-11-02 2026-11-06');
    v := pg_temp.monat('e2', '2026-12-01', 800, '2026-11-01');
    IF jsonb_array_length(v->'trades') <> 0 THEN RAISE EXCEPTION 'FAIL [5b Folgemonat bucht]: %', v->'trades'; END IF;
    PERFORM pg_temp.hinweis_soll('5b Folgemonat nennt den 06.11. wieder', v, '2026-10-29: 2026-11-02 2026-11-06');

    PERFORM pg_temp.start('e3', '2026-10-01', 1000);
    PERFORM pg_temp.hand('e3', '2026-10-31', '1', 100);
    PERFORM pg_temp.uhr('2026-11-01');
    PERFORM pg_temp.bestaetigt('e3', '2026-10-31', 900);
    PERFORM pg_temp.hand('e3', '2026-11-07', '1', 100);
    PERFORM pg_temp.zeile('e3', '2026-11-01', 'BUY', '1', '-101');
    PERFORM pg_temp.zeile('e3', '2026-11-03', 'BUY', '1', '-100');
    v := pg_temp.monat('e3', '2026-12-01', 799, '2026-11-01');
    PERFORM pg_temp.hinweis_soll('5c nur der 01.11. kann neu sein', v, '2026-10-31: 2026-11-01');

    PERFORM pg_temp.start('e4', '2026-10-01', 1000);
    PERFORM pg_temp.hand('e4', '2026-10-31', '1', 100);
    PERFORM pg_temp.uhr('2026-11-01');
    PERFORM pg_temp.bestaetigt('e4', '2026-10-31', 900);
    PERFORM pg_temp.hand('e4', '2026-11-05', '1', 100);
    PERFORM pg_temp.zeile('e4', '2026-11-02', 'BUY', '1', '-100');
    v := pg_temp.monat('e4', '2026-11-07', 900, '2026-11-01');
    PERFORM pg_temp.hinweis_soll('5d ein freier Eintrag beweist nichts', v, '2026-10-31: 2026-11-02');

    PERFORM pg_temp.start('e5', '2026-10-01', 1000);
    PERFORM pg_temp.hand('e5', '2026-10-30', '1', 100);
    PERFORM pg_temp.hand('e5', '2026-10-31', '1', 100);
    PERFORM pg_temp.uhr('2026-11-01');
    PERFORM pg_temp.bestaetigt('e5', '2026-10-31', 800);
    PERFORM pg_temp.hand('e5', '2026-11-06', '1', 100);
    PERFORM pg_temp.zeile('e5', '2026-11-01', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('e5', '2026-11-02', 'BUY', '1', '-100');
    v := pg_temp.monat('e5', '2026-12-01', 800, '2026-11-01');
    PERFORM pg_temp.hinweis_soll('5e zwei alte Eintraege, ein Hinweis', v, '2026-10-30: 2026-11-01 2026-11-02');

    PERFORM pg_temp.start('e6', '2026-10-01', 1000);
    PERFORM pg_temp.hand('e6', '2026-10-31', '1', 100);
    PERFORM pg_temp.uhr('2026-11-01');
    PERFORM pg_temp.bestaetigt('e6', '2026-10-31', 900);
    PERFORM pg_temp.hand('e6', '2026-11-04', '1', 100);
    PERFORM pg_temp.zeile('e6', '2026-11-02', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('e6', '2026-11-06', 'BUY', '1', '-100');
    v := pg_temp.monat('e6', '2026-11-06', 800, '2026-11-01');
    PERFORM pg_temp.hinweis_soll('5f auch der Kauf von heute kann der neue sein', v, '2026-10-31: 2026-11-02 2026-11-06');

    -- der 29.10. hatte seine Bankzeile schon in einer Datei, die ihn enthielt: abgehakt (e7) oder daraus gebucht (e9)
    FOREACH k IN ARRAY ARRAY['e7', 'e9'] LOOP
        PERFORM pg_temp.start(k, '2026-10-01', 1000);
        IF k = 'e7' THEN PERFORM pg_temp.hand(k, '2026-10-29', '1', 100); END IF;
        PERFORM pg_temp.zeile(k, '2026-10-29', 'BUY', '1', '-100');
        PERFORM pg_temp.soll(k, '5g vollstaendige Datei ' || k, pg_temp.monat(k, '2026-10-30', 900), 1, (k = 'e9')::int, (k = 'e7')::int);
        PERFORM pg_temp.hand(k, '2026-10-31', '1', 100);
        PERFORM pg_temp.uhr('2026-11-01');
        PERFORM pg_temp.bestaetigt(k, '2026-10-31', 800);
        PERFORM pg_temp.zeile(k, '2026-10-30', 'BUY', '1', '-100');
        PERFORM pg_temp.zeile(k, '2026-11-02', 'BUY', '1', '-100');
        PERFORM pg_temp.hinweis_soll('5g Bankzeile schon gesehen ' || k, pg_temp.monat(k, '2026-12-01', 800, '2026-10-30', FALSE), 'nein');
    END LOOP;
    -- ein zweiter Haken aus einem spaeter beginnenden Auszug nimmt dem ersten nichts (printed: als Datei-Auszug machte er die
    -- Zeile vom 30.10. zu einer spaeten, und die Zeilen verteilten sich anders)
    INSERT INTO finance.bank_statements
    SELECT (jsonb_populate_record(s, jsonb_build_object('id', nextval('finance.bank_statements_id_seq'),
                                                        'period_start', '2026-10-30', 'period_end', '2026-10-31', 'balance_source', 'printed', 'export_gap', NULL))).*
    FROM finance.bank_statements s WHERE s.account_id = pg_temp.konto('e7');
    IF (SELECT count(*) FROM finance.bank_statements s JOIN finance.transactions t ON t.id = ANY(s.checked_tx_ids)
        WHERE t.account_id = pg_temp.konto('e7') AND t.transaction_date = '2026-10-29') <> 2 THEN RAISE EXCEPTION 'FAIL [5g Aufbau]: nicht zweimal abgehakt'; END IF;
    PERFORM pg_temp.hinweis_soll('5g zweimal abgehakt', pg_temp.monat('e7', '2026-12-01', 800, '2026-10-30', FALSE), 'nein');

    PERFORM pg_temp.start('e8', '2026-10-01', 1000);
    PERFORM pg_temp.hand('e8', '2026-10-30', '1', 100);
    PERFORM pg_temp.hand('e8', '2026-10-31', '1', 100);
    PERFORM pg_temp.uhr('2026-11-01');
    PERFORM pg_temp.bestaetigt('e8', '2026-10-31', 800);
    PERFORM pg_temp.zeile('e8', '2026-11-02', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('e8', '2026-11-02', 'BUY', '1', '-100');
    v := pg_temp.monat('e8', '2026-12-01', 800, '2026-11-01');
    PERFORM pg_temp.hinweis_soll('5h zwei Kaeufe am selben Tag', v, '2026-10-30: 2026-11-02');

    -- der erste Auszug beginnt am 02.10., seine Datei erst am 01.11.: dass eine Bankzeile fehlt, zeigt nur seine offene Luecke
    PERFORM pg_temp.start('f1', '2026-10-01', 1000);
    PERFORM pg_temp.uhr('2026-10-02');
    PERFORM pg_temp.bestaetigt('f1', '2026-10-01', 1000);
    PERFORM pg_temp.hand('f1', '2026-10-29', '1', 100);
    PERFORM pg_temp.hand('f1', '2026-11-02', '1', 100);
    PERFORM pg_temp.zeile('f1', '2026-10-29', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('f1', '2026-11-02', 'BUY', '1', '-100');
    PERFORM pg_temp.zeile('f1', '2026-11-06', 'BUY', '1', '-100');
    v := pg_temp.monat('f1', '2026-11-06', 700, '2026-11-01');
    IF (SELECT (s.period_start, s.export_gap) IS DISTINCT FROM (DATE '2026-10-02', -100.00) FROM finance.bank_statements s
        WHERE s.account_id = pg_temp.konto('f1')) THEN RAISE EXCEPTION 'FAIL [5j Aufbau]: Luecke %', v->'export_gap'; END IF;
    v := pg_temp.monat('f1', '2026-12-01', 700, '2026-11-01');
    IF jsonb_array_length(v->'trades') <> 0 THEN RAISE EXCEPTION 'FAIL [5j bucht]: %', v->'trades'; END IF;
    PERFORM pg_temp.hinweis_soll('5j abgehakt mit offener Luecke', v, '2026-10-29: 2026-11-02 2026-11-06');

    -- einzige Zeile von heute: der Check hakt nichts ab, sagt es aber unter derselben Ueberschrift
    PERFORM pg_temp.start('f2', '2026-10-01', 1000);
    PERFORM pg_temp.hand('f2', '2026-10-31', '1', 100);
    PERFORM pg_temp.uhr('2026-11-01');
    PERFORM pg_temp.bestaetigt('f2', '2026-10-31', 900);
    PERFORM pg_temp.zeile('f2', '2026-11-02', 'BUY', '1', '-100');
    v := pg_temp.monat('f2', '2026-11-02', 900, '2026-11-01');
    IF jsonb_array_length(v->'already_booked') <> 0 THEN RAISE EXCEPTION 'FAIL [5k Aufbau]: %', v->'already_booked'; END IF;
    PERFORM pg_temp.hinweis_soll('5k nichts abgehakt', v, '2026-10-31: 2026-11-02');
    IF pg_temp.ueber_hinweis(v) <> '1 Ueberschrift, direkt davor' THEN RAISE EXCEPTION 'FAIL [5k Ueberschrift]: %', pg_temp.ueber_hinweis(v); END IF;
    -- ohne Hinweis und ohne Abgehaktes keine Ueberschrift, mit Abgehaktem keine zweite
    PERFORM pg_temp.start('f3', '2026-10-01', 1000);
    PERFORM pg_temp.uhr('2026-11-01');
    PERFORM pg_temp.bestaetigt('f3', '2026-10-31', 1000);
    PERFORM pg_temp.zeile('f3', '2026-11-02', 'BUY', '1', '-100');
    v := pg_temp.monat('f3', '2026-11-02', 900, '2026-11-01', FALSE);
    IF pg_temp.ueber_hinweis(v) <> '0 Ueberschrift' THEN RAISE EXCEPTION 'FAIL [5k leer]: %', pg_temp.ueber_hinweis(v); END IF;
    v := pg_temp.monat('e6', '2026-12-01', 800, '2026-11-01', FALSE);
    IF pg_temp.ueber_hinweis(v) NOT LIKE '1 Ueberschrift%' THEN RAISE EXCEPTION 'FAIL [5k doppelt]: %', pg_temp.ueber_hinweis(v); END IF;
    RAISE NOTICE 'PASS [5b-5k jeder moegliche Kauf]';
END $$;

-- Zufall gegen Durchprobieren: genannt ist genau, was frei bleiben kann, wenn der Eintrag wegfaellt und die uebrigen gebuchten
-- Eintraege weiter je eine der gedeckten Zeilen haben. Ohne Schnitt (Ersetzen einer Uebernahme) ist nichts zweifelhaft.
DO $$
DECLARE v jsonb; v_z int[]; v_r jsonb; v_h int; v_b jsonb; v_ist int[]; v_soll int[]; v_pz int[]; v_pb int[]; v_n int := 0; v_mehr int := 0;
        v_tag DATE := DATE '2026-10-31';
BEGIN
    PERFORM setseed(0.25);
    PERFORM pg_temp.start('z1', '2026-10-01', 1000);
    PERFORM pg_temp.hand('z1', '2026-10-02', '5', 1);
    SELECT h.id INTO v_h FROM finance.depot_holdings h WHERE h.account_id = pg_temp.konto('z1', 'Depot');
    FOR i IN 1..400 LOOP
        DELETE FROM finance.transactions WHERE holding_id = v_h AND shares = 1;
        INSERT INTO finance.transactions (account_id, amount, transaction_date, category, holding_id, shares, order_fee)
        SELECT pg_temp.konto('z1'), -100, v_tag + (random() * 12 - 5)::int, 'buy', v_h, 1, 0 FROM generate_series(1, 1 + (random() * 3)::int);
        SELECT array_agg(1 + (random() * 9)::int) INTO v_z FROM generate_series(1, 1 + (random() * 3)::int);
        SELECT jsonb_agg(jsonb_build_object('row_no', o, 'date', v_tag + x, 'kind', 'buy', 'isin', 'IE00TESTULM1', 'shares', 1, 'gross', 100) ORDER BY o)
        INTO v_r FROM unnest(v_z) WITH ORDINALITY u(x, o);
        IF EXISTS (SELECT 1 FROM jsonb_array_elements(finance.fn_statement_trades_booked(pg_temp.konto('z1'), v_r, NULL, NULL)) e
                   WHERE e->>'doubt_rows' IS NOT NULL) THEN RAISE EXCEPTION 'FAIL [5i ohne Schnitt]: %', v_r; END IF;
        v := finance.fn_statement_trades_booked(pg_temp.konto('z1'), v_r, NULL, v_tag);
        SELECT array_agg((e->>'row_no')::int), array_agg((e->>'tx_date')::date - v_tag) INTO v_pz, v_pb FROM jsonb_array_elements(v) e;
        FOR v_b IN SELECT e FROM jsonb_array_elements(v) e LOOP
            SELECT array_agg(x::int ORDER BY x::int) INTO v_ist FROM jsonb_array_elements_text(NULLIF(v_b->'doubt_rows', 'null')) x;
            v_soll := NULL;
            -- zweifelhaft: die Bankzeile kann vor der ersten Zeile liegen, und nicht jeder gleiche Eintrag des Tages hat dort seine Zeile
            IF (SELECT min(x) FROM unnest(v_z) x) > (v_b->>'tx_date')::date - v_tag - 5
               AND (SELECT count(*) FROM unnest(v_z) x WHERE x = (v_b->>'tx_date')::date - v_tag)
                   < (SELECT count(*) FROM finance.transactions t WHERE t.holding_id = v_h AND t.shares = 1 AND t.transaction_date = (v_b->>'tx_date')::date) THEN
                SELECT array_agg(z ORDER BY z) INTO v_soll FROM unnest(v_pz) z
                WHERE pg_temp.passt((SELECT COALESCE(array_agg((e->>'tx_date')::date - v_tag), '{}') FROM jsonb_array_elements(v) e WHERE e->'transaction_id' <> v_b->'transaction_id'),
                                    ARRAY(SELECT v_z[y] FROM unnest(v_pz) y WHERE y <> z));
                v_n := v_n + 1;
                v_mehr := v_mehr + (cardinality(v_soll) > 1)::int;
            END IF;
            IF v_ist IS DISTINCT FROM v_soll THEN RAISE EXCEPTION 'FAIL [5i Zufall %]: Zeilen % Eintraege % Eintrag %: soll %, ist %', i, v_z, v_pb, v_b, v_soll, v_ist; END IF;
        END LOOP;
    END LOOP;
    IF v_n < 100 OR v_mehr < 40 THEN RAISE EXCEPTION 'FAIL [5i zu wenig Faelle]: %, davon mit mehreren Zeilen %', v_n, v_mehr; END IF;
    RAISE NOTICE 'PASS [5i Zufall: % zweifelhafte Eintraege, % mit mehreren Zeilen]', v_n, v_mehr;
END $$;
-- ---------- 9. Genaue Stueckzahl der Bank ----------
-- Bestand und je Kauf/Verkauf Stueck, * = geschaetzt
CREATE FUNCTION pg_temp.stueck(k text) RETURNS text LANGUAGE sql AS $$
    SELECT trim_scale(h.shares) || ' aus ' || (SELECT string_agg(trim_scale(t.shares) || CASE WHEN t.shares_estimated THEN '*' ELSE '' END, ' ' ORDER BY t.id)
                                               FROM finance.transactions t WHERE t.holding_id = h.id)
    FROM finance.depot_holdings h WHERE h.account_id = pg_temp.konto(k, 'Depot') $$;
-- Hinweis 'replaced alt neu' bzw. 'kept alt neu' und neu gebuchte Wertpapier-Zeilen
CREATE FUNCTION pg_temp.ersetzt(v jsonb) RETURNS text LANGUAGE sql AS $$
    SELECT COALESCE((SELECT string_agg(replace(c->>'value', 'finance.note.statement_shares_', '') || ' ' || trim_scale((c->'params'->'old'->>'value')::numeric) || ' ' || trim_scale((c->'params'->'new'->>'value')::numeric), ', ')
                     FROM jsonb_array_elements(v->'card_lines') c WHERE starts_with(c->>'value', 'finance.note.statement_shares_')), 'nichts')
        || ' / neu ' || COALESCE((SELECT string_agg(x->>'kind', ' ') FROM jsonb_array_elements(v->'trades') x), '-') $$;
CREATE FUNCTION pg_temp.gleich(p_was text, ist text, soll text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    IF ist IS DISTINCT FROM soll THEN RAISE EXCEPTION 'FAIL [%]: soll %, ist %', p_was, soll, ist; END IF;
    RAISE NOTICE 'PASS [%]', p_was;
END $$;
CREATE FUNCTION pg_temp.verkauf(k text, p_d text, p_stk text, p_kurs numeric) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v jsonb;
BEGIN
    PERFORM pg_temp.uhr(p_d);
    v := finance.fn_book_stock_sell(jsonb_build_object('settlement_id', pg_temp.konto(k), 'quote_currency', 'EUR', 'shares', p_stk, 'price_per_share', p_kurs,
             'transaction_date', p_d, 'holding_id', (SELECT id FROM finance.depot_holdings WHERE account_id = pg_temp.konto(k, 'Depot'))));
    IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Verkauf %: %', k, v; END IF;
END $$;
DO $$
DECLARE v jsonb; v_rp int;
BEGIN
    -- 9a: gerundet eingetragen -> die Zahl der Bank; die Ruecknahme stellt den Eintrag wieder her
    PERFORM pg_temp.start('i1', '2026-10-01', 1000); PERFORM pg_temp.hand('i1', '2026-10-10', '0.5', 102);
    PERFORM pg_temp.zeile('i1', '2026-10-10', 'BUY', '0.498753', '-50', '-1');
    v := pg_temp.monat('i1', '2026-11-02', 949);
    PERFORM pg_temp.gleich('9a Karte', pg_temp.ersetzt(v), 'replaced 0.5 0.498753 / neu -');
    PERFORM pg_temp.gleich('9a Bestand', pg_temp.stueck('i1'), '0.498753 aus 0.498753');
    v := finance.fn_void_bank_statement(jsonb_build_object('account_id', pg_temp.konto('i1')));
    PERFORM pg_temp.gleich('9a Ruecknahme', (v->>'ok') || ' ' || pg_temp.stueck('i1'), 'true 0.5 aus 0.5');

    -- 9b: auch der Verkauf ist gerundet eingetragen. Bei genug Bestand kein zweiter Verkauf ...
    PERFORM pg_temp.start('i2', '2026-10-01', 1000); PERFORM pg_temp.hand('i2', '2026-10-02', '5', 100); PERFORM pg_temp.verkauf('i2', '2026-10-12', '0.5', 104);
    PERFORM pg_temp.zeile('i2', '2026-10-02', 'BUY', '5', '-500'); PERFORM pg_temp.zeile('i2', '2026-10-12', 'SELL', '-0.498753', '52');
    v := pg_temp.monat('i2', '2026-11-02', 552);
    PERFORM pg_temp.gleich('9b Verkauf einmal', pg_temp.ersetzt(v) || ' / ' || pg_temp.stueck('i2'), 'nichts / neu - / 4.5 aus 5 -0.5');
    -- ... und ist alles verkauft, bleibt kein Rest: gerundet wie abgeschnitten
    PERFORM pg_temp.start('i3', '2026-10-01', 1000); PERFORM pg_temp.hand('i3', '2026-10-10', '0.5', 102); PERFORM pg_temp.verkauf('i3', '2026-10-12', '0.5', 104);
    PERFORM pg_temp.zeile('i3', '2026-10-10', 'BUY', '0.498753', '-50', '-1'); PERFORM pg_temp.zeile('i3', '2026-10-12', 'SELL', '-0.498753', '52');
    v := pg_temp.monat('i3', '2026-11-02', 1001);
    PERFORM pg_temp.gleich('9b gerundet', pg_temp.ersetzt(v) || ' / ' || pg_temp.stueck('i3'), 'kept 0.5 0.498753 / neu - / 0 aus 0.5 -0.5');
    PERFORM pg_temp.start('i4', '2026-10-01', 1000); PERFORM pg_temp.hand('i4', '2026-10-10', '0.49', 100); PERFORM pg_temp.verkauf('i4', '2026-10-12', '0.49', 100);
    PERFORM pg_temp.zeile('i4', '2026-10-10', 'BUY', '0.498753', '-49'); PERFORM pg_temp.zeile('i4', '2026-10-12', 'SELL', '-0.498753', '49');
    v := pg_temp.monat('i4', '2026-11-02', 1000);
    PERFORM pg_temp.gleich('9b abgeschnitten', pg_temp.ersetzt(v) || ' / ' || pg_temp.stueck('i4'), 'kept 0.49 0.498753 / neu - / 0 aus 0.49 -0.49');

    -- 9c: der Verkauf der Datei braucht die genaue Zahl des Kaufs; die Ruecknahme loest beides
    PERFORM pg_temp.start('i5', '2026-10-01', 1000); PERFORM pg_temp.hand('i5', '2026-10-10', '0.49', 100);
    PERFORM pg_temp.zeile('i5', '2026-10-10', 'BUY', '0.498753', '-49'); PERFORM pg_temp.zeile('i5', '2026-10-12', 'SELL', '-0.498753', '52');
    v := pg_temp.monat('i5', '2026-11-02', 1003);
    PERFORM pg_temp.gleich('9c Verkauf der Datei', pg_temp.ersetzt(v) || ' / ' || pg_temp.stueck('i5'), 'replaced 0.49 0.498753 / neu sell / 0 aus 0.498753 -0.498753');
    v := finance.fn_void_bank_statement(jsonb_build_object('account_id', pg_temp.konto('i5')));
    PERFORM pg_temp.gleich('9c Ruecknahme', (v->>'ok') || ' ' || pg_temp.stueck('i5'), 'true 0.49 aus 0.49');

    -- 9d: danach verkauft -> die Ruecknahme lehnt ab, statt den Bestand unter null zu setzen
    PERFORM pg_temp.start('i6', '2026-10-01', 1000); PERFORM pg_temp.hand('i6', '2026-10-10', '0.49', 100);
    PERFORM pg_temp.zeile('i6', '2026-10-10', 'BUY', '0.498753', '-49');
    PERFORM pg_temp.monat('i6', '2026-11-02', 951); PERFORM pg_temp.verkauf('i6', '2026-11-03', '0.498753', 104);
    v := finance.fn_void_bank_statement(jsonb_build_object('account_id', pg_temp.konto('i6')));
    PERFORM pg_temp.gleich('9d Ruecknahme abgelehnt', (v->>'ok') || ' ' || starts_with(v->>'reason', 'The share count of "Ulmen ETF"') || ' ' || pg_temp.stueck('i6'),
                           'false true 0 aus 0.498753 -0.498753');
    v := finance.fn_void_transaction(jsonb_build_object('transaction_id', (SELECT max(t.id) FROM finance.transactions t JOIN finance.depot_holdings h ON h.id = t.holding_id
                                     WHERE h.account_id = pg_temp.konto('i6', 'Depot') AND t.category = 'sell')));
    v := finance.fn_void_bank_statement(jsonb_build_object('account_id', pg_temp.konto('i6')));
    PERFORM pg_temp.gleich('9d erst den Verkauf stornieren, dann geht sie', (v->>'ok') || ' ' || pg_temp.stueck('i6'), 'true 0.49 aus 0.49');

    -- 9e: Bestandsuebernahme bleibt, wie sie ist; ein anderer Kauf mit gleichem Betrag ist ein eigener
    PERFORM pg_temp.start('i7', '2026-10-01', 1000); PERFORM pg_temp.hand('i7', '2026-10-10', '0.5', 100, '{"existing_position":true}');
    PERFORM pg_temp.zeile('i7', '2026-10-10', 'BUY', '0.498753', '-50');
    PERFORM pg_temp.gleich('9e Uebernahme', pg_temp.ersetzt(pg_temp.monat('i7', '2026-11-02', 950, p_buchen => FALSE)), 'nichts / neu -');
    PERFORM pg_temp.start('i8', '2026-10-01', 1000); PERFORM pg_temp.hand('i8', '2026-10-10', '0.5', 100);
    PERFORM pg_temp.zeile('i8', '2026-10-10', 'BUY', '0.43', '-50');
    PERFORM pg_temp.gleich('9e anderer Kauf', pg_temp.ersetzt(pg_temp.monat('i8', '2026-11-02', 900)) || ' / ' || pg_temp.stueck('i8'), 'nichts / neu buy / 0.93 aus 0.5 0.43');

    -- 9f: Sparplan am Sonntag per Knopf, die Bank am Montag, und das ist die erste Zeile der Datei
    PERFORM pg_temp.start('i9', '2026-10-15', 1000); v_rp := pg_temp.sparplan('i9', '2026-11-01');
    PERFORM pg_temp.uhr('2026-11-01');
    v := finance.fn_book_savings_plan_execution(jsonb_build_object('recurring_payment_id', v_rp, 'due_date', '2026-11-01', 'transaction_date', '2026-11-01',
             'shares', '1.25', 'price_per_share', '80'));
    IF (v->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Ausfuehrung: %', v; END IF;
    PERFORM pg_temp.zeile('i9', '2026-11-02', 'BUY', '1.243902', '-100');
    v := pg_temp.monat('i9', '2026-11-20', 900);
    PERFORM pg_temp.gleich('9f Sparplan', pg_temp.ersetzt(v) || ' / ' || pg_temp.stueck('i9') || ' / ' || pg_temp.hinweis(v), 'replaced 1.25 1.243902 / neu - / 1.243902 aus 1.243902 / nein');

    -- 9g: die Bank rundet jeden Kauf auf acht Stellen, der Verkauf der ganzen Position liegt eine letzte Stelle darueber
    PERFORM pg_temp.start('i10', '2026-10-01', 1000); PERFORM pg_temp.hand('i10', '2026-10-10', '0.3334', 100); PERFORM pg_temp.hand('i10', '2026-10-11', '0.3334', 100);
    PERFORM pg_temp.zeile('i10', '2026-10-10', 'BUY', '0.33336667', '-33.34'); PERFORM pg_temp.zeile('i10', '2026-10-11', 'BUY', '0.33336667', '-33.34');
    PERFORM pg_temp.zeile('i10', '2026-10-12', 'SELL', '-0.66673335', '70');
    v := pg_temp.monat('i10', '2026-11-02', 1003.32);
    PERFORM pg_temp.gleich('9g letzte Stelle', pg_temp.ersetzt(v) || ' / ' || pg_temp.stueck('i10'),
                           'replaced 0.3334 0.33336667, replaced 0.3334 0.33336667 / neu sell / 0 aus 0.33336667 0.33336667 -0.66673334');
END $$;
ROLLBACK;
