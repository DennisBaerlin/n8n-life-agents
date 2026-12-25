-- ============================================================
-- test_fn_setup_corporate_actions -- Ersteinrichtung aus der Datei: Aktiensplit, Rueckzahlung, unbekannte Stueck-Zeilen
--   Erfundene Zeilen in der Form eines Trade-Republic-Exports. Block 1 = Faelle der Ableitung (fn_setup_positions), Block 2 = ganzer
--   Weg Sitzung -> Konto -> Depot -> Karte -> Buchen -> Fragen -> Abschluss. Sollwerte von Hand gerechnet.
-- ============================================================
BEGIN;
CREATE TEMP TABLE f(n serial, r jsonb) ON COMMIT DROP;
CREATE FUNCTION pg_temp.z(p_ago int, p_cat text, p_typ text, p_cls text, p_name text, p_sym text, p_sh text, p_amt text) RETURNS void LANGUAGE sql AS $$
    INSERT INTO f(r) SELECT jsonb_build_array((core.fn_today() - p_ago)::text || 'T10:00:00Z', (core.fn_today() - p_ago)::text, 'DEFAULT', p_cat, p_typ, p_cls,
        p_name, p_sym, p_sh, '', p_amt, '', '', 'EUR', '', '', '', '', 'tx-' || (SELECT count(*) FROM f), '', '', '', '');
$$;
-- Kauf (Stueck > 0) oder Verkauf der Test-Aktie A, Betrag in Euro ohne Vorzeichen
CREATE FUNCTION pg_temp.t(p_ago int, p_sh text, p_eur text, p_sym text DEFAULT 'DE00TESTAAA1') RETURNS void LANGUAGE sql AS $$
    SELECT pg_temp.z(p_ago, 'TRADING', CASE WHEN p_sh LIKE '-%' THEN 'SELL' ELSE 'BUY' END, 'STOCK', 'Aktie ' || p_sym, p_sym, p_sh,
                     CASE WHEN p_sh LIKE '-%' THEN p_eur ELSE '-' || p_eur END);
$$;
CREATE FUNCTION pg_temp.ca(p_ago int, p_typ text, p_sh text, p_sym text DEFAULT 'DE00TESTAAA1') RETURNS void LANGUAGE sql AS $$
    SELECT pg_temp.z(p_ago, 'CORPORATE_ACTION', p_typ, 'STOCK', 'Aktie ' || p_sym, p_sym, p_sh, '');
$$;
CREATE FUNCTION pg_temp.tab() RETURNS jsonb LANGUAGE sql AS $$
    SELECT jsonb_build_object('rows', jsonb_build_array('["datetime","date","account_type","category","type","asset_class","name","symbol","shares","price","amount","fee","tax","currency","original_amount","original_currency","fx_rate","description","transaction_id","counterparty_name","counterparty_iban","payment_reference","mcc_code"]'::jsonb)
        || COALESCE(jsonb_agg(r ORDER BY n), '[]'::jsonb)) FROM f;
$$;
-- Ergebnis eines Falls als Kurztext "Kennung=Stueck/Einstand[Hinweise] | Frageart:Vorgang | weggelassen", danach leer fuer den naechsten
CREATE FUNCTION pg_temp.run(p_acct int, p_dec jsonb DEFAULT '{}') RETURNS text LANGUAGE plpgsql AS $$
DECLARE v JSONB;
BEGIN
    v := finance.fn_setup_positions(finance.fn_bank_export_normalize(pg_temp.tab())->'rows', p_dec, p_acct, core.fn_today());
    DELETE FROM f;
    RETURN concat_ws(' | ',
        COALESCE((SELECT string_agg(right(x->>'key', 4) || '=' || trim_scale((x->>'shares')::numeric) || '/' || trim_scale((x->>'cost')::numeric)
                                    || CASE WHEN x->'hints' <> '[]'::jsonb THEN (x->>'hints') ELSE '' END, ' ' ORDER BY x->>'key')
                  FROM jsonb_array_elements(v->'positions') x), 'keine'),
        COALESCE((SELECT string_agg((o->>'type') || COALESCE(':' || (o->>'row_type'), ''), ' ' ORDER BY i)
                  FROM jsonb_array_elements(v->'open_items') WITH ORDINALITY y(o, i)), '-'),
        (SELECT 'weg ' || string_agg(COALESCE(n->>'name', '?') || ':' || (n->>'row_type'), ' ' ORDER BY i)
         FROM jsonb_array_elements(v->'notes') WITH ORDINALITY y(n, i) WHERE n->>'type' = 'left_out'));
END $$;
CREATE FUNCTION pg_temp.eq(p_id text, p_is text, p_want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    IF p_is IS DISTINCT FROM p_want THEN RAISE EXCEPTION 'FAIL [%]: ist "%", soll "%"', p_id, p_is, p_want; END IF;
END $$;

DO $$
DECLARE
    a INT;
    d INT;
    v JSONB;
    k TEXT;
BEGIN
    a := (finance.fn_create_account(jsonb_build_object('name', '__t_ca_cash__', 'account_type', 'cash', 'currency', 'EUR', 'bank', 'Trade Republic', 'opening_balance', 500))->>'account_id')::int;
    d := (finance.fn_create_account(jsonb_build_object('name', '__t_ca_depot__', 'account_type', 'stocks_depot', 'currency', 'EUR', 'settlement_id', a))->>'account_id')::int;

    -- ---------- sicherer Split: Stueck mal Verhaeltnis, Einstand bleibt ----------
    PERFORM pg_temp.t(200, '1', '500'), pg_temp.ca(100, 'SPLIT', '9');
    PERFORM pg_temp.eq('A1 10:1', pg_temp.run(a), 'AAA1=10/500["split 10:1"] | -');
    PERFORM pg_temp.t(200, '10', '90'), pg_temp.ca(100, 'SPLIT', '5');
    PERFORM pg_temp.eq('A2 3:2', pg_temp.run(a), 'AAA1=15/90["split 3:2"] | -');
    -- 10 gekauft, 4 verkauft, +6 -> 12 zu 60; ein spaeterer Kauf wird nicht umgerechnet
    PERFORM pg_temp.t(200, '10', '100'), pg_temp.t(150, '-4', '80'), pg_temp.ca(100, 'SPLIT', '6'), pg_temp.t(50, '1', '9');
    PERFORM pg_temp.eq('A3 Verkauf davor, Kauf danach', pg_temp.run(a), 'AAA1=13/69["split 2:1"] | -');
    PERFORM pg_temp.t(200, '1', '60'), pg_temp.ca(150, 'SPLIT', '1'), pg_temp.ca(100, 'SPLIT', '4');
    PERFORM pg_temp.eq('A4 zwei Splits, beide genannt', pg_temp.run(a), 'AAA1=6/60["split 2:1", "split 3:1"] | -');
    PERFORM pg_temp.t(200, '0.0170851234', '60'), pg_temp.t(199, '0.0284812345', '60'), pg_temp.ca(100, 'SPLIT', '0.4100972211');
    PERFORM pg_temp.eq('A5 Bruchstuecke, exakte Dateisumme', pg_temp.run(a), 'AAA1=0.45566358/120["split 10:1"] | -');
    -- gehaltene Stuecke stammen nur aus der Zeit nach dem Split: kein Hinweis
    PERFORM pg_temp.t(200, '1', '60'), pg_temp.ca(150, 'SPLIT', '1'), pg_temp.t(120, '-2', '80'), pg_temp.t(50, '1', '9');
    PERFORM pg_temp.eq('A6 alte Stuecke verkauft', pg_temp.run(a), 'AAA1=1/9 | -');

    -- 5 x 0,1234567849 = 0,6172839245 verkauft, danach 1 neu: der Rundungsfehler je Zeile darf nicht mit dem Verhaeltnis wachsen
    PERFORM pg_temp.t(200 - i, '0.1234567849', '1') FROM generate_series(1, 5) i;
    PERFORM pg_temp.t(150, '-0.6172839245', '9'), pg_temp.t(120, '1', '20'), pg_temp.ca(100, 'SPLIT', '9');
    PERFORM pg_temp.eq('A7 Bruchstuecke vor dem Split ganz verkauft', pg_temp.run(a), 'AAA1=10/20["split 10:1"] | -');

    -- ---------- unsicherer Split: Frage statt Rechnung ----------
    PERFORM pg_temp.t(200, '3', '30'), pg_temp.ca(100, 'SPLIT', '7');
    PERFORM pg_temp.eq('B1 unuebliches Verhaeltnis', pg_temp.run(a), 'keine | shares_unclear:SPLIT');
    PERFORM pg_temp.t(200, '10', '30'), pg_temp.ca(100, 'SPLIT', '-9');
    PERFORM pg_temp.eq('B2 umgekehrt', pg_temp.run(a), 'keine | shares_unclear:SPLIT');
    PERFORM pg_temp.t(200, '1', '30'), pg_temp.t(100, '1', '30'), pg_temp.ca(100, 'SPLIT', '2');
    PERFORM pg_temp.eq('B3 Kauf am Split-Tag', pg_temp.run(a), 'keine | shares_unclear:SPLIT');
    PERFORM pg_temp.ca(100, 'SPLIT', '2');
    PERFORM pg_temp.eq('B4 ohne Bestand', pg_temp.run(a), 'keine | shares_unclear:SPLIT');
    PERFORM pg_temp.t(200, '0.000001', '30'), pg_temp.ca(100, 'SPLIT', '0.000001');
    PERFORM pg_temp.eq('B5 mehrere Verhaeltnisse passen', pg_temp.run(a), 'keine | shares_unclear:SPLIT');
    PERFORM pg_temp.t(200, '1', '30'), pg_temp.ca(100, 'SPLIT', '');
    PERFORM pg_temp.eq('B6 ohne Stueckzahl', pg_temp.run(a), 'keine | shares_unclear:SPLIT');

    PERFORM pg_temp.t(200, '1', '30'), pg_temp.ca(100, 'SPLIT', '0');
    PERFORM pg_temp.eq('B7 Stueckzahl 0 wie leer', pg_temp.run(a), 'keine | shares_unclear:SPLIT');

    -- ---------- Vor-Zeile offen, weggelassen oder beantwortet ----------
    FOREACH k IN ARRAY ARRAY['offen', 'skip', 'amount'] LOOP
        PERFORM pg_temp.t(200, '1', '500'), pg_temp.z(150, 'DELIVERY', 'FREE_RECEIPT', 'STOCK', 'Gratis A', 'DE00TESTAAA1', '1', ''), pg_temp.ca(100, 'SPLIT', '18');
        v := (SELECT jsonb_build_object(md5(r->>18), CASE k WHEN 'skip' THEN '{"skip":true}'::jsonb WHEN 'amount' THEN '{"amount":100}'::jsonb ELSE '{}'::jsonb END)
              FROM f WHERE r->>4 = 'FREE_RECEIPT');
        PERFORM pg_temp.eq('C ' || k, pg_temp.run(a, v), CASE k WHEN 'offen' THEN 'keine | free_receipt'
            WHEN 'skip' THEN 'keine | shares_unclear:SPLIT | weg Gratis A:FREE_RECEIPT'
            ELSE 'AAA1=20/600["split 10:1", "estimated"] | -' END);
    END LOOP;
    -- steht die Position ohnehin als shares_unclear draussen, fragt niemand mehr nach dem Einstand
    PERFORM pg_temp.t(200, '1', '500'), pg_temp.z(150, 'DELIVERY', 'FREE_RECEIPT', 'STOCK', 'Gratis A', 'DE00TESTAAA1', '1', ''), pg_temp.ca(100, 'WRITE_OFF', '-1');
    PERFORM pg_temp.eq('C6 eine Frage statt zwei', pg_temp.run(a), 'keine | shares_unclear:WRITE_OFF');
    PERFORM pg_temp.t(200, '1', '500'), pg_temp.z(100, 'DELIVERY', 'FREE_RECEIPT', 'STOCK', 'Gratis A', 'DE00TESTAAA1', '1', ''), pg_temp.ca(100, 'SPLIT', '9');
    PERFORM pg_temp.eq('C7 Gratis-Aktie am Split-Tag: Antwort hilft nicht', pg_temp.run(a), 'keine | shares_unclear:SPLIT');
    -- Kurse vor einem Split liefert Yahoo umgerechnet: ohne Feld date kein Kursabruf
    PERFORM pg_temp.z(150, 'DELIVERY', 'FREE_RECEIPT', 'STOCK', 'Gratis A', 'DE00TESTAAA1', '1', ''), pg_temp.ca(100, 'SPLIT', '9'),
            pg_temp.z(150, 'DELIVERY', 'FREE_RECEIPT', 'STOCK', 'Gratis B', 'DE00TESTBBB1', '1', '');
    SELECT jsonb_object_agg(o->>'isin', o) INTO v
    FROM jsonb_array_elements(finance.fn_setup_positions(finance.fn_bank_export_normalize(pg_temp.tab())->'rows', '{}', a, core.fn_today())->'open_items') o;
    DELETE FROM f;
    IF v->'DE00TESTAAA1' ? 'date' OR (v->'DE00TESTAAA1'->>'row_date')::date IS DISTINCT FROM core.fn_today() - 150 OR NOT v->'DE00TESTBBB1' ? 'date'
       THEN RAISE EXCEPTION 'FAIL [C8 kein Kurs vor spaeterem Split]: %', v; END IF;
    -- glatt aussehendes Verhaeltnis hilft nicht, wenn eine Zeile fehlt
    PERFORM pg_temp.t(200, '1', '500'), pg_temp.ca(150, 'STOCK_DIVIDEND', '1'), pg_temp.ca(100, 'SPLIT', '2');
    PERFORM pg_temp.eq('C4 unbekannte Vor-Zeile', pg_temp.run(a), 'keine | shares_unclear:STOCK_DIVIDEND');
    PERFORM pg_temp.t(200, '1', '500'), pg_temp.ca(150, 'UNBUNDLING', '1'), pg_temp.ca(150, 'UNBUNDLING', '-1'), pg_temp.ca(100, 'SPLIT', '9');
    PERFORM pg_temp.eq('C5 Tagessumme 0 davor zaehlt als eingerechnet', pg_temp.run(a), 'AAA1=10/500["split 10:1"] | -');

    -- ---------- Rueckzahlung ----------
    PERFORM pg_temp.t(200, '100', '98'), pg_temp.ca(100, 'FINAL_MATURITY', '-100');
    PERFORM pg_temp.eq('D1 faellig', pg_temp.run(a), 'keine | -');
    PERFORM pg_temp.t(200, '100', '98'), pg_temp.ca(100, 'REDEMPTION', '-40');
    PERFORM pg_temp.eq('D2 teils, ohne Hinweis "ohne Betrag"', pg_temp.run(a), 'AAA1=60/58.8 | -');
    PERFORM pg_temp.t(200, '5', '50'), pg_temp.ca(100, 'WARRANT_EXERCISE', '-5');
    PERFORM pg_temp.eq('D3 Schein ausgeuebt', pg_temp.run(a), 'keine | -');
    PERFORM pg_temp.t(200, '10', '98'), pg_temp.ca(100, 'REDEMPTION', '-40');
    PERFORM pg_temp.eq('D4 mehr zurueckgezahlt als gekauft', pg_temp.run(a), 'keine | position_incomplete');
    PERFORM pg_temp.t(200, '100', '98'), pg_temp.ca(100, 'REDEMPTION', '');
    PERFORM pg_temp.eq('D5 ohne Stueckzahl', pg_temp.run(a), 'keine | shares_unclear:REDEMPTION');

    PERFORM pg_temp.t(200, '100', '98'), pg_temp.ca(100, 'FINAL_MATURITY', '0');
    PERFORM pg_temp.eq('D6 Stueckzahl 0 wie leer', pg_temp.run(a), 'keine | shares_unclear:FINAL_MATURITY');

    -- ---------- Auffangregel ----------
    PERFORM pg_temp.t(200, '10', '50'), pg_temp.ca(100, 'WRITE_OFF', '-4'), pg_temp.t(200, '2', '20', 'DE00TESTBBB1');
    PERFORM pg_temp.eq('E1 unbekannte Art, andere Position bleibt', pg_temp.run(a), 'BBB1=2/20 | shares_unclear:WRITE_OFF');
    PERFORM pg_temp.t(200, '10', '50'), pg_temp.z(100, 'TRADING', 'SELL', 'STOCK', 'A', 'DE00TESTAAA1', '-4', '');
    PERFORM pg_temp.eq('E2 Verkauf ohne Betrag', pg_temp.run(a), 'keine | shares_unclear:SELL');
    PERFORM pg_temp.z(200, 'TRADING', 'BUY', 'CRYPTO', 'Muenze', 'XTEST', '2', '-10'), pg_temp.z(100, 'DELIVERY', 'TRANSFER_OUT', 'CRYPTO', 'Muenze', 'XTEST', '-1', '');
    PERFORM pg_temp.eq('E3 Muenze ohne ISIN', pg_temp.run(a), 'keine | shares_unclear:TRANSFER_OUT');
    PERFORM pg_temp.t(200, '10', '50'), pg_temp.ca(100, 'WRITE_OFF', '-1'), pg_temp.ca(90, 'WRITE_OFF', '-1');
    PERFORM pg_temp.eq('E4 eine Frage je Position', pg_temp.run(a), 'keine | shares_unclear:WRITE_OFF');
    PERFORM pg_temp.t(200, '10', '50'), pg_temp.ca(100, 'UNBUNDLING', '-3'), pg_temp.ca(100, 'UNBUNDLING', '3');
    PERFORM pg_temp.eq('E5 Tagessumme 0', pg_temp.run(a), 'AAA1=10/50 | -');
    PERFORM pg_temp.t(200, '10', '50'), pg_temp.ca(100, 'OPTIONAL_DIVIDEND', '');
    PERFORM pg_temp.eq('E6 Kapitalmassnahme ohne Stueck', pg_temp.run(a), 'AAA1=10/50 | -');
    -- ohne Kennung: Frage, alle Positionen bleiben; auch bei einer Fusion ohne Kennung
    PERFORM pg_temp.t(200, '10', '50'), pg_temp.ca(100, 'WRITE_OFF', '-1', '');
    PERFORM pg_temp.eq('E7 Zeile ohne Kennung', pg_temp.run(a), 'AAA1=10/50 | shares_unclear:WRITE_OFF');
    PERFORM pg_temp.t(200, '10', '50'), pg_temp.ca(100, 'MERGER', '-1', '');
    PERFORM pg_temp.eq('E8 Fusion ohne Kennung', pg_temp.run(a), 'AAA1=10/50 | merger_unclear');

    -- ---------- laengst geschlossen: alle Stueck-Zeilen bekannt, Summe 0 -> nur Note ----------
    PERFORM pg_temp.t(200, '100', '98'), pg_temp.ca(100, 'WRITE_OFF', '-100'), pg_temp.z(90, 'CASH', 'DIVIDEND', 'STOCK', 'A', 'DE00TESTAAA1', '100', '2');
    v := finance.fn_setup_positions(finance.fn_bank_export_normalize(pg_temp.tab())->'rows', '{}', a, core.fn_today());
    IF (SELECT count(*) FROM jsonb_array_elements(v->'notes') n WHERE n->>'type' = 'closed' AND n->>'isin' = 'DE00TESTAAA1') <> 1 THEN RAISE EXCEPTION 'FAIL [K0 Note]: %', v; END IF;
    PERFORM pg_temp.eq('K1 ausgebucht', pg_temp.run(a), 'keine | -');
    PERFORM pg_temp.t(200, '1', '30'), pg_temp.ca(100, 'SPLIT', '18'), pg_temp.t(50, '-19', '90');
    PERFORM pg_temp.eq('K2 unsicherer Split, danach alles verkauft', pg_temp.run(a), 'keine | -');
    PERFORM pg_temp.t(200, '10', '50'), pg_temp.z(100, 'TRADING', 'SELL', 'STOCK', 'A', 'DE00TESTAAA1', '-10', '');
    PERFORM pg_temp.eq('K3 Verkauf ohne Betrag', pg_temp.run(a), 'keine | -');
    PERFORM pg_temp.z(200, 'TRADING', 'BUY', 'CRYPTO', 'Muenze', 'XTEST', '2', '-10'), pg_temp.z(100, 'DELIVERY', 'TRANSFER_OUT', 'CRYPTO', 'Muenze', 'XTEST', '-2', '');
    PERFORM pg_temp.eq('K4 Muenze ohne ISIN', pg_temp.run(a), 'keine | -');
    PERFORM pg_temp.t(200, '1', '50'), pg_temp.z(150, 'DELIVERY', 'FREE_RECEIPT', 'STOCK', 'Gratis A', 'DE00TESTAAA1', '1', ''), pg_temp.t(50, '-2', '90');
    PERFORM pg_temp.eq('K5 Gratis-Aktie laengst verkauft: keine Einstands-Frage', pg_temp.run(a), 'keine | -');
    PERFORM pg_temp.t(200 - i, '0.1234567849', '1') FROM generate_series(1, 40) i;
    PERFORM pg_temp.ca(100, 'WRITE_OFF', '-4.938271396');
    PERFORM pg_temp.eq('K6 Bruchstuecke', pg_temp.run(a), 'keine | -');
    PERFORM pg_temp.t(200, '10', '50'), pg_temp.ca(150, 'OPTIONAL_DIVIDEND', ''), pg_temp.ca(100, 'WRITE_OFF', '-10');
    PERFORM pg_temp.eq('K7 Kapitalmassnahme ohne Stueck stoert nicht', pg_temp.run(a), 'keine | -');
    -- nicht geschlossen: Rueckkauf, Stueckzahl fehlt oder 0, Verkauf erst nach dem Stichtag, Fusion
    PERFORM pg_temp.t(200, '10', '50'), pg_temp.ca(100, 'WRITE_OFF', '-10'), pg_temp.t(50, '3', '20');
    PERFORM pg_temp.eq('K8 danach neu gekauft', pg_temp.run(a), 'keine | shares_unclear:WRITE_OFF');
    FOREACH k IN ARRAY ARRAY['', '0'] LOOP
        PERFORM pg_temp.t(200, '10', '50'), pg_temp.ca(150, 'SPLIT', k), pg_temp.t(100, '-10', '60');
        PERFORM pg_temp.eq('K9 Split mit Stueckzahl "' || k || '"', pg_temp.run(a), 'keine | shares_unclear:SPLIT');
    END LOOP;
    PERFORM pg_temp.t(200, '10', '50'), pg_temp.ca(100, 'WRITE_OFF', '-4'), pg_temp.t(-1, '-6', '50');
    PERFORM pg_temp.eq('K10 Verkauf nach dem Stichtag', pg_temp.run(a), 'keine | shares_unclear:WRITE_OFF');
    PERFORM pg_temp.t(200, '2', '100'), pg_temp.ca(150, 'MERGER', '-2'), pg_temp.ca(150, 'MERGER', '4', 'DE00TESTNEW1'), pg_temp.ca(100, 'WRITE_OFF', '-4', 'DE00TESTNEW1');
    PERFORM pg_temp.eq('K11 Fusion unveraendert', pg_temp.run(a), 'keine | shares_unclear:WRITE_OFF');

    -- faellt der Bestand laut Datei unter null, fehlen Zeilen am Anfang: Summe 0 beweist dann nichts
    PERFORM pg_temp.t(200, '-10', '90'), pg_temp.ca(100, 'SPLIT', '10');
    PERFORM pg_temp.eq('K12 Verkauf vor dem ersten Kauf der Datei, dann Split', pg_temp.run(a), 'keine | shares_unclear:SPLIT');
    PERFORM pg_temp.t(200, '-1', '90'), pg_temp.z(100, 'DELIVERY', 'FREE_RECEIPT', 'STOCK', 'Gratis A', 'DE00TESTAAA1', '1', '');
    PERFORM pg_temp.eq('K13 Verkauf, spaeter Gratis-Aktie', pg_temp.run(a), 'keine | free_receipt');
    PERFORM pg_temp.t(200, '5', '50'), pg_temp.t(150, '-8', '90'), pg_temp.t(120, '5', '50'), pg_temp.ca(100, 'WRITE_OFF', '-2');
    PERFORM pg_temp.eq('K14 zwischendurch unter null', pg_temp.run(a), 'keine | shares_unclear:WRITE_OFF');
    -- am selben Tag steht die Reihenfolge nicht in der Datei: nur das Tagesende zaehlt
    PERFORM pg_temp.t(200, '-10', '90'), pg_temp.t(200, '10', '80'), pg_temp.t(150, '5', '50'), pg_temp.ca(100, 'WRITE_OFF', '-5');
    PERFORM pg_temp.eq('K15 Kauf und Verkauf am selben Tag', pg_temp.run(a), 'keine | -');
    -- Abspaltung und Gratis-Aktie bewegen auch ohne Stueckzahl etwas
    PERFORM pg_temp.ca(200, 'SPIN_OFF', ''), pg_temp.t(150, '5', '50'), pg_temp.t(100, '-5', '60');
    PERFORM pg_temp.eq('K16 Abspaltung ohne Stueckzahl', pg_temp.run(a), 'keine | shares_unclear:SPIN_OFF');
    PERFORM pg_temp.z(200, 'DELIVERY', 'FREE_RECEIPT', 'STOCK', 'Gratis A', 'DE00TESTAAA1', '', ''), pg_temp.t(150, '5', '50'), pg_temp.t(100, '-5', '60');
    PERFORM pg_temp.eq('K17 Gratis-Aktie ohne Stueckzahl', pg_temp.run(a), 'keine | shares_unclear:FREE_RECEIPT');

    -- ---------- Abspaltung oder Gratis-Aktie ohne Stueckzahl: nur dieses Papier bleibt draussen, ein Betrag aendert daran nichts ----------
    FOREACH k IN ARRAY ARRAY['SPIN_OFF|', 'SPIN_OFF|0', 'FREE_RECEIPT|', 'FREE_RECEIPT|0'] LOOP
        FOR i IN 1..3 LOOP
            PERFORM pg_temp.t(200, '5', '50'), pg_temp.t(200, '2', '20', 'DE00TESTBBB1'),
                    pg_temp.z(150, CASE WHEN k LIKE 'SPIN%' THEN 'CORPORATE_ACTION' ELSE 'DELIVERY' END, split_part(k, '|', 1), 'STOCK', 'Ohne Zahl', 'DE00TESTAAA1', split_part(k, '|', 2), '');
            v := CASE i WHEN 1 THEN '{}'::jsonb WHEN 2 THEN (SELECT jsonb_build_object(md5(r->>18), '{"amount":20}'::jsonb) FROM f WHERE r->>6 = 'Ohne Zahl')
                 ELSE '{"shares:DE00TESTAAA1":{"skip":true}}'::jsonb END;
            PERFORM pg_temp.eq('L1 ' || k || ' ' || i, pg_temp.run(a, v), CASE WHEN i = 3 THEN 'BBB1=2/20 | - | weg Ohne Zahl:' || split_part(k, '|', 1)
                ELSE 'BBB1=2/20 | shares_unclear:' || split_part(k, '|', 1) END);
        END LOOP;
        -- mit Stueckzahl in der Datei wie bisher: Einstand erfragen, Antwort zaehlt
        PERFORM pg_temp.t(200, '5', '50'), pg_temp.z(150, CASE WHEN k LIKE 'SPIN%' THEN 'CORPORATE_ACTION' ELSE 'DELIVERY' END, split_part(k, '|', 1), 'STOCK', 'Mit Zahl', 'DE00TESTAAA1', '2', '');
        v := (SELECT jsonb_build_object(md5(r->>18), '{"amount":20}'::jsonb) FROM f WHERE r->>6 = 'Mit Zahl');
        PERFORM pg_temp.eq('L2 mit Stueckzahl ' || k, pg_temp.run(a, v), 'AAA1=7/70["estimated"] | -');
    END LOOP;
    -- zwei unklare Papiere zugleich, das dritte bleibt richtig
    PERFORM pg_temp.ca(200, 'SPIN_OFF', ''), pg_temp.z(150, 'DELIVERY', 'FREE_RECEIPT', 'STOCK', 'B', 'DE00TESTBBB1', '', ''), pg_temp.t(100, '3', '33', 'DE00TESTCCC1');
    PERFORM pg_temp.eq('L3 mehrere unklare Papiere', pg_temp.run(a), 'CCC1=3/33 | shares_unclear:SPIN_OFF shares_unclear:FREE_RECEIPT');

    -- ---------- Kauf, Verkauf oder Lieferung ohne Stueckzahl: Frage statt still weg ----------
    FOREACH k IN ARRAY ARRAY['', '0'] LOOP
        PERFORM pg_temp.t(200, '10', '50'), pg_temp.z(100, 'TRADING', 'SELL', 'STOCK', 'A', 'DE00TESTAAA1', k, '30'), pg_temp.t(200, '2', '20', 'DE00TESTBBB1');
        PERFORM pg_temp.eq('N1 Verkauf "' || k || '"', pg_temp.run(a), 'BBB1=2/20 | shares_unclear:SELL');
        PERFORM pg_temp.z(200, 'TRADING', 'BUY', 'STOCK', 'A', 'DE00TESTAAA1', k, '-50');
        PERFORM pg_temp.eq('N2 nur Kauf "' || k || '"', pg_temp.run(a), 'keine | shares_unclear:BUY');
        PERFORM pg_temp.z(200, 'TRADING', 'BUY', 'STOCK', 'A', 'DE00TESTAAA1', k, '');
        PERFORM pg_temp.eq('N3 nur Kauf, auch ohne Betrag "' || k || '"', pg_temp.run(a), 'keine | shares_unclear:BUY');
        PERFORM pg_temp.t(200, '10', '50'), pg_temp.z(100, 'DELIVERY', 'TRANSFER_OUT', 'STOCK', 'A', 'DE00TESTAAA1', k, '');
        PERFORM pg_temp.eq('N4 Auslieferung "' || k || '"', pg_temp.run(a), 'keine | shares_unclear:TRANSFER_OUT');
        PERFORM pg_temp.t(200, '10', '50'), pg_temp.z(150, 'TRADING', 'SELL', 'STOCK', 'A', 'DE00TESTAAA1', k, '30'),
                pg_temp.ca(100, 'MERGER', '-10'), pg_temp.ca(100, 'MERGER', '10', 'DE00TESTNEW1');
        PERFORM pg_temp.eq('N5 Verkauf vor passender Fusion "' || k || '"', pg_temp.run(a), 'NEW1=10/50["merger"] | shares_unclear:SELL');
    END LOOP;
    PERFORM pg_temp.z(200, 'TRADING', 'BUY', 'STOCK', 'Kauf leer', 'DE00TESTAAA1', '', '-50');
    PERFORM pg_temp.eq('N6 weggelassen und genannt', pg_temp.run(a, '{"shares:DE00TESTAAA1":{"skip":true}}'), 'keine | - | weg Kauf leer:BUY');

    -- ---------- andere Kapitalmassnahme ohne Stueckzahl: Papier bleibt draussen und wird genannt, ohne Frage ----------
    FOREACH k IN ARRAY ARRAY['', '0'] LOOP
        PERFORM pg_temp.t(200, '10', '50'), pg_temp.ca(100, 'WRITE_OFF', k), pg_temp.t(200, '2', '20', 'DE00TESTBBB1');
        PERFORM pg_temp.eq('O1 Ausbuchung "' || k || '"', pg_temp.run(a), 'BBB1=2/20 | - | weg Aktie DE00TESTAAA1:WRITE_OFF');
    END LOOP;
    PERFORM pg_temp.t(200, '10', '50'), pg_temp.ca(150, 'WRITE_OFF', ''), pg_temp.ca(100, 'MERGER', '-10'), pg_temp.ca(100, 'MERGER', '10', 'DE00TESTNEW1');
    PERFORM pg_temp.eq('O2 vor passender Fusion: sicherer Teil bleibt', pg_temp.run(a), 'NEW1=10/50["merger"] | - | weg Aktie DE00TESTAAA1:WRITE_OFF');
    PERFORM pg_temp.t(200, '1', '50'), pg_temp.ca(150, 'STOCK_DIVIDEND', ''), pg_temp.ca(100, 'SPLIT', '9');
    PERFORM pg_temp.eq('O3 Split danach ist unsicher, eine Frage', pg_temp.run(a), 'keine | shares_unclear:STOCK_DIVIDEND');
    -- ohne Kennung gibt es kein Papier zu nennen
    PERFORM pg_temp.t(200, '10', '50'), pg_temp.ca(100, 'WRITE_OFF', '', '');
    PERFORM pg_temp.eq('O4 ohne Kennung', pg_temp.run(a), 'AAA1=10/50 | -');

    -- Frage: genug fuer den Nutzer, kein Feld, das den Kursabruf startet
    PERFORM pg_temp.t(200, '10', '50'), pg_temp.ca(100, 'WRITE_OFF', '-4');
    v := finance.fn_setup_positions(finance.fn_bank_export_normalize(pg_temp.tab())->'rows', '{}', a, core.fn_today())->'open_items'->0;
    IF v->>'key' <> 'shares:DE00TESTAAA1' OR v ? 'date' OR v ? 'shares' OR (v->>'row_shares')::numeric IS DISTINCT FROM -4
       OR (v->>'row_date')::date IS DISTINCT FROM core.fn_today() - 100 OR v->>'name' IS NULL THEN RAISE EXCEPTION 'FAIL [F1 Frage]: %', v; END IF;
    PERFORM pg_temp.eq('F2 weggelassen', pg_temp.run(a, '{"shares:DE00TESTAAA1":{"skip":true}}'), 'keine | - | weg Aktie DE00TESTAAA1:WRITE_OFF');

    -- ---------- Fusion und Split ----------
    PERFORM pg_temp.t(200, '2', '100'), pg_temp.ca(150, 'SPLIT', '2'), pg_temp.ca(100, 'MERGER', '-4'), pg_temp.ca(100, 'MERGER', '8', 'DE00TESTNEW1');
    PERFORM pg_temp.eq('G1 Split dann Fusion', pg_temp.run(a), 'NEW1=8/100["merger", "split 2:1"] | -');
    PERFORM pg_temp.t(200, '2', '100'), pg_temp.ca(150, 'MERGER', '-2'), pg_temp.ca(150, 'MERGER', '4', 'DE00TESTNEW1'), pg_temp.ca(100, 'SPLIT', '8', 'DE00TESTNEW1');
    PERFORM pg_temp.eq('G2 Fusion dann Split', pg_temp.run(a), 'NEW1=12/100["merger", "split 3:1"] | -');
    -- 40 Bruchstueck-Kaeufe: 40 x 0,1234567849 = 4,938271396; mal 50 = 246,9135698 (Zusatz 241,975298404); neu 1:1
    PERFORM pg_temp.t(200 - i, '0.1234567849', '1') FROM generate_series(1, 40) i;
    PERFORM pg_temp.ca(100, 'SPLIT', '241.975298404');
    PERFORM pg_temp.ca(50, 'MERGER', '-246.9135698'), pg_temp.ca(50, 'MERGER', '246.9135698', 'DE00TESTNEW1');
    PERFORM pg_temp.eq('G3 viele Bruchstuecke', pg_temp.run(a), 'NEW1=246.9135698/40["merger", "split 50:1"] | -');
    -- passt die Fusion genau zum Bestand, sind unbekannte Zeilen der alten Kennung bis dahin erledigt; spaetere und die der neuen nicht
    PERFORM pg_temp.t(200, '10', '50'), pg_temp.ca(150, 'UNBUNDLING', '-3'), pg_temp.ca(149, 'UNBUNDLING', '3'),
            pg_temp.ca(100, 'MERGER', '-10'), pg_temp.ca(100, 'MERGER', '10', 'DE00TESTNEW1');
    PERFORM pg_temp.eq('G7 alte Kennung erledigt', pg_temp.run(a), 'NEW1=10/50["merger"] | -');
    PERFORM pg_temp.t(200, '10', '50'), pg_temp.ca(100, 'MERGER', '-10'), pg_temp.ca(100, 'MERGER', '10', 'DE00TESTNEW1'), pg_temp.ca(50, 'UNBUNDLING', '3');
    PERFORM pg_temp.eq('G8 Zeile der alten Kennung nach der Fusion', pg_temp.run(a), 'NEW1=10/50["merger"] | shares_unclear:UNBUNDLING');
    PERFORM pg_temp.t(200, '10', '50'), pg_temp.ca(150, 'UNBUNDLING', '3', 'DE00TESTNEW1'), pg_temp.ca(100, 'MERGER', '-10'), pg_temp.ca(100, 'MERGER', '10', 'DE00TESTNEW1');
    PERFORM pg_temp.eq('G9 Zeile der neuen Kennung', pg_temp.run(a), 'keine | shares_unclear:UNBUNDLING');
    -- auch offene Einstands-Fragen der alten Kennung sind erledigt, wenn alle ihre Zeilen zusammen die umgezogene Stueckzahl ergeben
    FOREACH k IN ARRAY ARRAY['FREE_RECEIPT', 'SPIN_OFF', 'BUY'] LOOP
        PERFORM pg_temp.t(200, '10', '50'),
                pg_temp.z(150, CASE k WHEN 'SPIN_OFF' THEN 'CORPORATE_ACTION' WHEN 'BUY' THEN 'TRADING' ELSE 'DELIVERY' END, k, 'STOCK', 'A', 'DE00TESTAAA1', '1', ''),
                pg_temp.ca(140, 'WRITE_OFF', '-1'), pg_temp.ca(100, 'MERGER', '-10'), pg_temp.ca(100, 'MERGER', '10', 'DE00TESTNEW1');
        PERFORM pg_temp.eq('G10 Einstands-Frage erledigt ' || k, pg_temp.run(a), 'NEW1=10/50["merger"] | -');
    END LOOP;
    -- die Gratis-Aktie ist mit umgezogen: Frage bleibt, die Antwort macht die Fusion rechenbar
    FOREACH k IN ARRAY ARRAY['offen', 'amount'] LOOP
        PERFORM pg_temp.t(200, '9', '45'), pg_temp.z(150, 'DELIVERY', 'FREE_RECEIPT', 'STOCK', 'Gratis A', 'DE00TESTAAA1', '1', ''),
                pg_temp.ca(100, 'MERGER', '-10'), pg_temp.ca(100, 'MERGER', '10', 'DE00TESTNEW1');
        v := (SELECT jsonb_build_object(md5(r->>18), CASE k WHEN 'amount' THEN '{"amount":7}'::jsonb ELSE '{}'::jsonb END) FROM f WHERE r->>4 = 'FREE_RECEIPT');
        PERFORM pg_temp.eq('G11 Gratis-Aktie mit umgezogen ' || k, pg_temp.run(a, v), CASE k WHEN 'offen' THEN 'keine | free_receipt merger_unclear'
            ELSE 'NEW1=10/52["merger", "estimated"] | -' END);
    END LOOP;
    -- mehr Stueck in der Datei als umgezogen: der Rest der alten Kennung bleibt eine Frage
    -- (der sichere Teil bleibt stehen, auch neben einem schon genannten Betrag; die Frage kennt nur Weglassen und nennt das neue Papier)
    FOREACH k IN ARRAY ARRAY['offen', 'amount', 'skip', 'frage'] LOOP
        PERFORM pg_temp.t(200, '10', '50'), pg_temp.z(150, 'DELIVERY', 'FREE_RECEIPT', 'STOCK', 'Gratis A', 'DE00TESTAAA1', '1', ''),
                pg_temp.ca(100, 'MERGER', '-10'), pg_temp.ca(100, 'MERGER', '10', 'DE00TESTNEW1');
        IF k = 'frage' THEN
            v := finance.fn_setup_positions(finance.fn_bank_export_normalize(pg_temp.tab())->'rows', '{}', a, core.fn_today())->'open_items'->0;
            DELETE FROM f;
            IF v->>'moved_to' IS DISTINCT FROM 'Aktie DE00TESTNEW1' OR v->>'key' <> 'shares:DE00TESTAAA1' OR v ? 'date' OR (v->>'row_shares')::numeric IS DISTINCT FROM 1
               THEN RAISE EXCEPTION 'FAIL [G12 Rest der Fusion]: %', v; END IF;
            CONTINUE;
        END IF;
        v := CASE k WHEN 'amount' THEN (SELECT jsonb_build_object(md5(r->>18), '{"amount":7}'::jsonb) FROM f WHERE r->>4 = 'FREE_RECEIPT')
                    WHEN 'skip' THEN '{"shares:DE00TESTAAA1":{"skip":true}}'::jsonb ELSE '{}'::jsonb END;
        PERFORM pg_temp.eq('G12 Gratis-Aktie nicht umgezogen ' || k, pg_temp.run(a, v), CASE k WHEN 'skip' THEN 'NEW1=10/50["merger"] | - | weg Gratis A:FREE_RECEIPT'
            ELSE 'NEW1=10/50["merger"] | shares_unclear:FREE_RECEIPT' END);
    END LOOP;
    PERFORM pg_temp.t(200, '10', '50'), pg_temp.ca(150, 'SPIN_OFF', ''), pg_temp.ca(100, 'MERGER', '-10'), pg_temp.ca(100, 'MERGER', '10', 'DE00TESTNEW1');
    PERFORM pg_temp.eq('G15 Abspaltung ohne Stueckzahl vor der Fusion', pg_temp.run(a), 'NEW1=10/50["merger"] | shares_unclear:SPIN_OFF');
    PERFORM pg_temp.t(200, '10', '50'), pg_temp.ca(150, 'STOCK_DIVIDEND', '3'), pg_temp.ca(100, 'MERGER', '-10'), pg_temp.ca(100, 'MERGER', '10', 'DE00TESTNEW1');
    PERFORM pg_temp.eq('G13 unbekannte Stuecke nicht umgezogen', pg_temp.run(a), 'NEW1=10/50["merger"] | shares_unclear:STOCK_DIVIDEND');
    -- eine erledigte Einstands-Frage darf einen spaeteren Split der alten Kennung nicht verschlucken
    PERFORM pg_temp.t(200, '10', '50'), pg_temp.z(150, 'DELIVERY', 'FREE_RECEIPT', 'STOCK', 'Gratis A', 'DE00TESTAAA1', '1', ''), pg_temp.ca(140, 'WRITE_OFF', '-1'),
            pg_temp.ca(100, 'MERGER', '-10'), pg_temp.ca(100, 'MERGER', '10', 'DE00TESTNEW1'), pg_temp.ca(50, 'SPLIT', '4');
    PERFORM pg_temp.eq('G14 Split der alten Kennung nach der Fusion', pg_temp.run(a), 'NEW1=10/50["merger"] | shares_unclear:SPLIT');
    -- zwei Fusionen derselben alten Kennung in dasselbe Papier: jede gleicht nur ihre eigenen Zeilen an
    PERFORM pg_temp.t(200, '10', '50'), pg_temp.ca(150, 'MERGER', '-10'), pg_temp.ca(150, 'MERGER', '10', 'DE00TESTNEW1'),
            pg_temp.t(120, '5', '40'), pg_temp.ca(100, 'MERGER', '-5'), pg_temp.ca(100, 'MERGER', '5', 'DE00TESTNEW1');
    PERFORM pg_temp.eq('G16 zweimal in dasselbe Papier', pg_temp.run(a), 'NEW1=15/90["merger"] | -');
    PERFORM pg_temp.t(200, '10', '50'), pg_temp.ca(150, 'MERGER', '-10'), pg_temp.ca(150, 'MERGER', '20', 'DE00TESTNEW1'),
            pg_temp.t(120, '5', '40'), pg_temp.ca(100, 'MERGER', '-5'), pg_temp.ca(100, 'MERGER', '15', 'DE00TESTNEW1');
    PERFORM pg_temp.eq('G17 mit verschiedenem Verhaeltnis', pg_temp.run(a), 'NEW1=35/90["merger"] | -');
    PERFORM pg_temp.t(200, '15', '90'), pg_temp.ca(100, 'MERGER', '-10'), pg_temp.ca(100, 'MERGER', '10', 'DE00TESTNEW1'),
            pg_temp.ca(100, 'MERGER', '-5'), pg_temp.ca(100, 'MERGER', '5', 'DE00TESTNEW1');
    PERFORM pg_temp.eq('G18 beide am selben Tag: Frage', pg_temp.run(a), 'keine | merger_unclear');
    -- Fusion unklar: genau ihre Frage, auch nach dem Weglassen keine zweite
    k := 'merger:' || (core.fn_today() - 100);
    PERFORM pg_temp.t(200, '2', '100'), pg_temp.ca(100, 'MERGER', '-3'), pg_temp.ca(100, 'MERGER', '8', 'DE00TESTNEW1'),
            pg_temp.ca(50, 'WRITE_OFF', '-1', 'DE00TESTNEW1'), pg_temp.ca(40, 'SPLIT', '7', 'DE00TESTNEW1');
    PERFORM pg_temp.eq('G4 offen', pg_temp.run(a), 'keine | merger_unclear');
    PERFORM pg_temp.t(200, '2', '100'), pg_temp.ca(100, 'MERGER', '-3'), pg_temp.ca(100, 'MERGER', '8', 'DE00TESTNEW1'),
            pg_temp.ca(50, 'WRITE_OFF', '-1', 'DE00TESTNEW1'), pg_temp.ca(40, 'SPLIT', '7', 'DE00TESTNEW1');
    PERFORM pg_temp.eq('G5 weggelassen', pg_temp.run(a, jsonb_build_object(k, '{"skip":true}'::jsonb)), 'keine | - | weg Aktie DE00TESTAAA1, Aktie DE00TESTNEW1:MERGER');
    -- zwei Fusionen am selben Tag: alle vier Namen in Frage und Abschluss; erst wenn beide neuen gehalten sind, faellt der Abschluss weg
    FOREACH k IN ARRAY ARRAY['offen', 'skip'] LOOP
        PERFORM pg_temp.t(200, '2', '100'), pg_temp.t(200, '3', '90', 'DE00TESTBBB1'),
                pg_temp.ca(100, 'MERGER', '-2'), pg_temp.ca(100, 'MERGER', '4', 'DE00TESTNEW1'),
                pg_temp.ca(100, 'MERGER', '-3', 'DE00TESTBBB1'), pg_temp.ca(100, 'MERGER', '6', 'DE00TESTNEW2');
        v := finance.fn_setup_positions(finance.fn_bank_export_normalize(pg_temp.tab())->'rows',
            CASE WHEN k = 'skip' THEN jsonb_build_object('merger:' || (core.fn_today() - 100), '{"skip":true}'::jsonb) ELSE '{}'::jsonb END, a, core.fn_today());
        DELETE FROM f;
        PERFORM pg_temp.eq('G6 zwei Fusionen ' || k, COALESCE(v->'open_items'->0->>'name', (SELECT n->>'name' FROM jsonb_array_elements(v->'notes') n WHERE n->>'type' = 'left_out')),
            'Aktie DE00TESTAAA1, Aktie DE00TESTNEW1, Aktie DE00TESTBBB1, Aktie DE00TESTNEW2');
    END LOOP;

    -- ---------- schon gehalten: held gewinnt vor Frage und left_out ----------
    PERFORM finance.fn_book_stock_buy(jsonb_build_object('depot_id', d, 'settlement_id', a, 'isin', 'DE00TESTHLD1', 'symbol', 'DE00TESTHLD1', 'name', 'Gehalten',
        'shares', 1, 'price_per_share', 10, 'asset_class', 'stock', 'quote_currency', 'EUR'));
    IF NOT EXISTS (SELECT 1 FROM finance.depot_holdings WHERE account_id = d AND isin = 'DE00TESTHLD1' AND shares > 0) THEN RAISE EXCEPTION 'SETUP: Bestand fehlt'; END IF;
    PERFORM pg_temp.t(200, '10', '50', 'DE00TESTHLD1'), pg_temp.ca(100, 'WRITE_OFF', '-9', 'DE00TESTHLD1');
    v := finance.fn_setup_positions(finance.fn_bank_export_normalize(pg_temp.tab())->'rows', '{}', a, core.fn_today());
    IF v->'open_items' <> '[]'::jsonb OR v->'held'->0->>'isin' IS DISTINCT FROM 'DE00TESTHLD1' THEN RAISE EXCEPTION 'FAIL [H1 held statt Frage]: %', v; END IF;
    PERFORM pg_temp.eq('H2 held vor left_out', pg_temp.run(a, '{"shares:DE00TESTHLD1":{"skip":true}}'), 'keine | -');

    -- zwei Fusionen am Tag, nur eine neue Position ist eingetragen: die andere bleibt genannt
    PERFORM pg_temp.ca(100, 'MERGER', '-2'), pg_temp.ca(100, 'MERGER', '4', 'DE00TESTHLD1'), pg_temp.ca(100, 'MERGER', '6', 'DE00TESTNEW2');
    v := finance.fn_setup_positions(finance.fn_bank_export_normalize(pg_temp.tab())->'rows',
        jsonb_build_object('merger:' || (core.fn_today() - 100), '{"skip":true}'::jsonb), a, core.fn_today());
    DELETE FROM f;
    IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v->'notes') n WHERE n->>'type' = 'left_out' AND n->>'name' LIKE '%DE00TESTNEW2%')
       THEN RAISE EXCEPTION 'FAIL [H3 teils eingetragen]: %', v; END IF;

    -- ---------- Schutz (schon vorher gruen) ----------
    PERFORM pg_temp.t(200, '1', '500'), pg_temp.ca(-1, 'SPLIT', '9');
    PERFORM pg_temp.eq('S1 Split nach dem Stichtag', pg_temp.run(a), 'AAA1=1/500 | -');
    PERFORM pg_temp.t(200, '1', '500'), pg_temp.z(100, 'CASH', 'DIVIDEND', 'STOCK', 'A', 'DE00TESTAAA1', '1', '2');
    PERFORM pg_temp.eq('S2 Dividende mit Stueckzahl', pg_temp.run(a), 'AAA1=1/500 | -');
    RAISE NOTICE 'PASS [A-H, S] Ableitung';
END $$;
ROLLBACK;

BEGIN;
CREATE FUNCTION pg_temp.row(p_ago int, p_cat text, p_typ text, p_name text, p_sym text, p_sh text, p_amt text) RETURNS jsonb LANGUAGE sql AS $$
    SELECT jsonb_build_array((core.fn_today() - p_ago)::text || 'T10:00:00Z', (core.fn_today() - p_ago)::text, 'DEFAULT', p_cat, p_typ, 'STOCK', p_name, p_sym,
        p_sh, '', p_amt, '', '', 'EUR', '', '', '', '', 'w-' || p_ago || p_sym || p_cat, '', '', '', '');
$$;
DO $$
DECLARE
    v_chat TEXT := '990000117';
    v_tbl  JSONB;
    v_r    JSONB;
    v_x    JSONB;
    v_acct INT;
BEGIN
    v_tbl := jsonb_build_object('rows', jsonb_build_array(
        '["datetime","date","account_type","category","type","asset_class","name","symbol","shares","price","amount","fee","tax","currency","original_amount","original_currency","fx_rate","description","transaction_id","counterparty_name","counterparty_iban","payment_reference","mcc_code"]'::jsonb,
        pg_temp.row(200, 'TRADING', 'BUY', 'Split AG', 'DE00TESTSPL1', '1', '-500.00'),
        pg_temp.row(100, 'CORPORATE_ACTION', 'SPLIT', 'Split AG', 'DE00TESTSPL1', '9', ''),
        pg_temp.row(199, 'TRADING', 'BUY', 'Faellig', 'DE00TESTBND1', '100', '-98.00'),
        pg_temp.row(90, 'CORPORATE_ACTION', 'FINAL_MATURITY', 'Faellig', 'DE00TESTBND1', '-100', ''),
        pg_temp.row(90, 'CASH', 'FINAL_MATURITY', 'Faellig', 'DE00TESTBND1', '', '100.00'),
        pg_temp.row(150, 'DELIVERY', 'FREE_RECEIPT', 'Gratis AG', 'DE00TESTFRE1', '2', ''),
        pg_temp.row(60, 'CORPORATE_ACTION', 'SPLIT', 'Gratis AG', 'DE00TESTFRE1', '2', ''),
        pg_temp.row(198, 'TRADING', 'BUY', 'Fraglich AG', 'DE00TESTUNK1', '10', '-50.00'),
        pg_temp.row(80, 'CORPORATE_ACTION', 'WRITE_OFF', 'Fraglich AG', 'DE00TESTUNK1', '-4', '')));
    PERFORM finance.fn_setup_begin(jsonb_build_object('chat_id', v_chat, 'file_id', 'fca', 'table', v_tbl));
    v_r := finance.fn_setup_advance(jsonb_build_object('chat_id', v_chat, 'table', v_tbl, 'question_key', 'current_balance', 'answer', '500'));
    v_acct := (finance.fn_create_account(v_r->'card'->'params')->>'account_id')::int;
    PERFORM finance.fn_create_account(jsonb_build_object('name', '__t_ca_dep2__', 'account_type', 'stocks_depot', 'currency', 'EUR', 'settlement_id', v_acct));

    v_r := finance.fn_setup_advance(jsonb_build_object('chat_id', v_chat, 'table', v_tbl));
    IF v_r->>'phase' <> 'positions' OR (v_r->>'positions')::int <> 1 THEN RAISE EXCEPTION 'FAIL [W1 nur die sichere Position]: %', v_r; END IF;
    v_x := finance.fn_import_card_rows((v_r->>'batch_id')::uuid)->0;
    IF (v_x->'p'->>'shares')::numeric <> 10 OR v_x->'p'->'setup_hints' <> '["split 10:1"]'::jsonb THEN RAISE EXCEPTION 'FAIL [W2 Karte]: %', v_x; END IF;
    v_x := finance.fn_import_bundle(jsonb_build_object('batch_id', v_r->>'batch_id'));
    IF (v_x->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [W3 Buchen]: %', v_x; END IF;
    IF (SELECT (h.shares, round(h.shares * h.average_purchase_price, 2)) FROM finance.depot_holdings h JOIN finance.accounts d ON d.id = h.account_id
        WHERE d.settlement_account_id = v_acct AND h.isin = 'DE00TESTSPL1') IS DISTINCT FROM (10::numeric, 500::numeric) THEN RAISE EXCEPTION 'FAIL [W4 Bestand]'; END IF;

    -- Gratis-Aktie vor einem Split: Betrag erfragen, auch ein mitgegebener Kurs wird kein Vorschlag
    v_r := finance.fn_setup_advance(jsonb_build_object('chat_id', v_chat, 'table', v_tbl, 'historic_price', 25));
    IF v_r->'ask'->>'type' IS DISTINCT FROM 'free_receipt' OR v_r->'ask' ? 'suggested_amount' OR v_r->>'say' NOT LIKE '%ask the user for the total cost%'
       THEN RAISE EXCEPTION 'FAIL [W7 kein Kursvorschlag]: %', v_r; END IF;
    IF v_r->>'say' NOT LIKE '%before a later stock split%answer total%' THEN RAISE EXCEPTION 'FAIL [W9 Stand vor dem Split genannt]: %', v_r; END IF;
    v_x := finance.fn_setup_advance(jsonb_build_object('chat_id', v_chat, 'table', v_tbl, 'question_key', v_r->'ask'->>'key', 'answer', 'per_share', 'amount', '5'));
    IF (v_x->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL [W10 Preis je Stueck]: %', v_x; END IF;
    PERFORM finance.fn_setup_advance(jsonb_build_object('chat_id', v_chat, 'table', v_tbl, 'question_key', v_r->'ask'->>'key', 'answer', 'total', 'amount', '40'));
    v_r := finance.fn_setup_advance(jsonb_build_object('chat_id', v_chat, 'table', v_tbl));
    v_x := finance.fn_import_card_rows((v_r->>'batch_id')::uuid)->0;
    IF (v_x->'p'->>'shares')::numeric IS DISTINCT FROM 4 OR v_x->'p'->'setup_hints' <> '["split 2:1", "estimated"]'::jsonb THEN RAISE EXCEPTION 'FAIL [W8 Gratis mit Split]: %', v_r; END IF;
    PERFORM finance.fn_import_bundle(jsonb_build_object('batch_id', v_r->>'batch_id'));

    v_r := finance.fn_setup_advance(jsonb_build_object('chat_id', v_chat, 'table', v_tbl));
    IF v_r->>'phase' <> 'open_items' OR v_r->'ask'->>'type' <> 'shares_unclear' OR v_r->'ask' ? 'suggested_amount'
       OR v_r->>'say' NOT LIKE '%wait for the answer%' OR v_r->>'say' NOT LIKE '%If the user says no%action cancel%' THEN RAISE EXCEPTION 'FAIL [W5 Frage]: %', v_r; END IF;
    v_r := finance.fn_setup_advance(jsonb_build_object('chat_id', v_chat, 'table', v_tbl, 'question_key', v_r->'ask'->>'key', 'answer', 'skip'));
    IF (v_r->>'closed')::boolean IS DISTINCT FROM true OR v_r->>'say' NOT LIKE '%left_out%'
       OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_r->'notes') n WHERE n->>'type' = 'left_out' AND n->>'name' = 'Fraglich AG' AND n->>'row_type' = 'WRITE_OFF')
       THEN RAISE EXCEPTION 'FAIL [W6 Abschluss nennt Weggelassenes]: %', v_r; END IF;
    RAISE NOTICE 'PASS [W1-W10] ganzer Weg';
END $$;
ROLLBACK;

-- Datei nur mit einer laengst geschlossenen Position: kein Depot, keine Frage, nichts zum Nachtragen
BEGIN;
DO $$
DECLARE
    v_chat TEXT := '990000118';
    v_tbl  JSONB;
    v_r    JSONB;
BEGIN
    v_tbl := jsonb_build_object('rows', jsonb_build_array(
        '["datetime","date","account_type","category","type","asset_class","name","symbol","shares","price","amount","fee","tax","currency","original_amount","original_currency","fx_rate","description","transaction_id","counterparty_name","counterparty_iban","payment_reference","mcc_code"]'::jsonb,
        jsonb_build_array((core.fn_today() - 200)::text || 'T10:00:00Z', (core.fn_today() - 200)::text, 'DEFAULT', 'TRADING', 'BUY', 'STOCK', 'Weg AG', 'DE00TESTCLS1', '100', '', '-98.00', '', '', 'EUR', '', '', '', '', 'c1', '', '', '', ''),
        jsonb_build_array((core.fn_today() - 100)::text || 'T10:00:00Z', (core.fn_today() - 100)::text, 'DEFAULT', 'CORPORATE_ACTION', 'WRITE_OFF', 'STOCK', 'Weg AG', 'DE00TESTCLS1', '-100', '', '', '', '', 'EUR', '', '', '', '', 'c2', '', '', '', '')));
    v_r := finance.fn_setup_begin(jsonb_build_object('chat_id', v_chat, 'file_id', 'fcl', 'table', v_tbl));
    v_r := finance.fn_setup_advance(jsonb_build_object('chat_id', v_chat, 'table', v_tbl, 'question_key', 'current_balance', 'answer', '500'));
    PERFORM finance.fn_create_account(v_r->'card'->'params');
    v_r := finance.fn_setup_advance(jsonb_build_object('chat_id', v_chat, 'table', v_tbl));
    IF v_r->>'phase' IS DISTINCT FROM 'done' OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_r->'notes') n WHERE n->>'type' = 'left_out')
       THEN RAISE EXCEPTION 'FAIL [X1 geschlossen: fertig ohne Depot und Frage]: %', v_r; END IF;
    RAISE NOTICE 'PASS [X1] geschlossene Position';
END $$;
ROLLBACK;

-- Was ohne Stueckzahl nicht feststeht, bleibt draussen und wird am Schluss genannt; alles andere wird fertig eingerichtet
BEGIN;
CREATE FUNCTION pg_temp.row(p_ago int, p_cat text, p_typ text, p_name text, p_sym text, p_sh text, p_amt text) RETURNS jsonb LANGUAGE sql AS $$
    SELECT jsonb_build_array((core.fn_today() - p_ago)::text || 'T10:00:00Z', (core.fn_today() - p_ago)::text, 'DEFAULT', p_cat, p_typ, 'STOCK', p_name, p_sym,
        p_sh, '', p_amt, '', '', 'EUR', '', '', '', '', 'y-' || p_ago || p_sym || p_cat, '', '', '', '');
$$;
DO $$
DECLARE
    v_chat TEXT := '990000119';
    v_tbl  JSONB;
    v_r    JSONB;
    v_x    JSONB;
    v_ask  JSONB;
    v_acct INT;
    v_seen TEXT := '';
BEGIN
    v_tbl := jsonb_build_object('rows', jsonb_build_array(
        '["datetime","date","account_type","category","type","asset_class","name","symbol","shares","price","amount","fee","tax","currency","original_amount","original_currency","fx_rate","description","transaction_id","counterparty_name","counterparty_iban","payment_reference","mcc_code"]'::jsonb,
        pg_temp.row(200, 'TRADING', 'BUY', 'Sicher AG', 'DE00TESTSIC1', '5', '-50.00'),
        pg_temp.row(199, 'TRADING', 'BUY', 'Abspalt AG', 'DE00TESTSPO1', '4', '-40.00'),
        pg_temp.row(150, 'CORPORATE_ACTION', 'SPIN_OFF', 'Abspalt AG', 'DE00TESTSPO1', '', ''),
        pg_temp.row(140, 'DELIVERY', 'FREE_RECEIPT', 'Gratis AG', 'DE00TESTFRE1', '', ''),
        pg_temp.row(198, 'TRADING', 'BUY', 'Alt AG', 'DE00TESTOLD1', '10', '-60.00'),
        pg_temp.row(130, 'DELIVERY', 'FREE_RECEIPT', 'Alt AG', 'DE00TESTOLD1', '1', ''),
        pg_temp.row(100, 'CORPORATE_ACTION', 'MERGER', 'Alt AG', 'DE00TESTOLD1', '-10', ''),
        pg_temp.row(100, 'CORPORATE_ACTION', 'MERGER', 'Neu AG', 'DE00TESTNEU1', '10', '')));
    PERFORM finance.fn_setup_begin(jsonb_build_object('chat_id', v_chat, 'file_id', 'fcy', 'table', v_tbl));
    v_r := finance.fn_setup_advance(jsonb_build_object('chat_id', v_chat, 'table', v_tbl, 'question_key', 'current_balance', 'answer', '500'));
    v_acct := (finance.fn_create_account(v_r->'card'->'params')->>'account_id')::int;
    PERFORM finance.fn_create_account(jsonb_build_object('name', '__t_cy_dep__', 'account_type', 'stocks_depot', 'currency', 'EUR', 'settlement_id', v_acct));
    v_r := finance.fn_setup_advance(jsonb_build_object('chat_id', v_chat, 'table', v_tbl));
    IF v_r->>'phase' <> 'positions' OR (v_r->>'positions')::int <> 2 THEN RAISE EXCEPTION 'FAIL [Y1 sichere Positionen zuerst]: %', v_r; END IF;
    v_x := finance.fn_import_bundle(jsonb_build_object('batch_id', v_r->>'batch_id'));
    IF (v_x->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [Y2 Buchen]: %', v_x; END IF;

    FOR i IN 1..3 LOOP
        -- ohne Antwort bleibt dieselbe Frage stehen; Betrag oder Stueckzahl wird nicht uebernommen, der Grund nennt das Weglassen
        v_r := finance.fn_setup_advance(jsonb_build_object('chat_id', v_chat, 'table', v_tbl));
        v_ask := v_r->'ask';
        IF v_r->>'phase' <> 'open_items' OR v_ask->>'type' <> 'shares_unclear' THEN RAISE EXCEPTION 'FAIL [Y3 Frage %]: %', i, v_r; END IF;
        v_seen := concat_ws(' ', v_seen, v_ask->>'name');
        IF v_ask->>'name' = 'Alt AG' AND (v_ask->>'moved_to' IS DISTINCT FROM 'Neu AG' OR v_r->>'say' NOT LIKE '%exchange into ask.moved_to is already counted in%possible rest of the old security%'
            OR v_r->>'say' LIKE '%already taken over and stays%') THEN RAISE EXCEPTION 'FAIL [Y4 Rest der Fusion]: %', v_r; END IF;
        IF finance.fn_setup_advance(jsonb_build_object('chat_id', v_chat, 'table', v_tbl))->'ask' IS DISTINCT FROM v_ask THEN RAISE EXCEPTION 'FAIL [Y5 ohne Antwort]'; END IF;
        v_x := finance.fn_setup_advance(jsonb_build_object('chat_id', v_chat, 'table', v_tbl, 'question_key', v_ask->>'key', 'answer', 'total', 'amount', '20', 'user_message', '20 Euro'));
        IF (v_x->>'ok')::boolean IS DISTINCT FROM false OR v_x->>'reason' NOT LIKE '%number of units%skip%' THEN RAISE EXCEPTION 'FAIL [Y6 Betrag]: %', v_x; END IF;
        v_x := finance.fn_setup_advance(jsonb_build_object('chat_id', v_chat, 'table', v_tbl, 'question_key', v_ask->>'key', 'answer', '3 units', 'user_message', 'das sind 3 Stueck'));
        IF (v_x->>'ok')::boolean IS DISTINCT FROM false OR v_x->>'reason' NOT LIKE '%number of units%skip%' THEN RAISE EXCEPTION 'FAIL [Y7 Stueckzahl]: %', v_x; END IF;
        v_r := finance.fn_setup_advance(jsonb_build_object('chat_id', v_chat, 'table', v_tbl, 'question_key', v_ask->>'key', 'answer', 'skip'));
    END LOOP;
    IF v_seen NOT LIKE '%Abspalt AG%' OR v_seen NOT LIKE '%Gratis AG%' OR v_seen NOT LIKE '%Alt AG%' THEN RAISE EXCEPTION 'FAIL [Y8 jedes Papier einmal]: %', v_seen; END IF;

    -- zu Ende, jedes weggelassene Papier beim Namen, mit Grund und Weg zum Nachtragen
    IF (v_r->>'closed')::boolean IS DISTINCT FROM true OR (SELECT string_agg(n->>'name' || ':' || COALESCE(n->>'missing', '?') || COALESCE('>' || (n->>'moved_to'), ''), ' ' ORDER BY n->>'name')
            FROM jsonb_array_elements(v_r->'notes') n WHERE n->>'type' = 'left_out') IS DISTINCT FROM 'Abspalt AG:units Alt AG:units>Neu AG Gratis AG:units'
       OR v_r->>'say' NOT LIKE '%left_out%number of units%bank app%' THEN RAISE EXCEPTION 'FAIL [Y9 Abschluss]: %', v_r; END IF;
    -- keine Aussage zum Depot: das neue Papier kann danach verkauft oder selbst unklar sein
    IF v_r->>'say' LIKE '%are in the depot%' OR v_r->>'say' NOT LIKE '%exchange into moved_to is counted in%possible rest%' THEN RAISE EXCEPTION 'FAIL [Y12 Umtausch ohne Depot-Aussage]: %', v_r->>'say'; END IF;
    -- das Nachtragen im Aktien-Depot braucht die ISIN: der Bot nennt sie, die Notiz traegt sie
    IF v_r->>'say' NOT LIKE '%together with the name and the ISIN%' OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_r->'notes') n WHERE n->>'type' = 'left_out' AND n->>'isin' IS NULL)
       THEN RAISE EXCEPTION 'FAIL [Y13 ISIN zum Nachtragen]: %', v_r->>'say'; END IF;
    -- Bestand, Einstand und Kontostand der uebrigen
    IF (SELECT string_agg(h.isin || '=' || trim_scale(h.shares) || '/' || trim_scale(round(h.shares * h.average_purchase_price, 2)), ' ' ORDER BY h.isin)
        FROM finance.depot_holdings h JOIN finance.accounts d ON d.id = h.account_id WHERE d.settlement_account_id = v_acct AND h.shares > 0)
       IS DISTINCT FROM 'DE00TESTNEU1=10/60 DE00TESTSIC1=5/50' THEN RAISE EXCEPTION 'FAIL [Y10 Bestand]'; END IF;
    IF (SELECT balance FROM finance.account_overview WHERE id = v_acct) IS DISTINCT FROM 500 THEN RAISE EXCEPTION 'FAIL [Y11 Kontostand]'; END IF;
    RAISE NOTICE 'PASS [Y1-Y13] ohne Stueckzahl weggelassen, Rest eingerichtet';
END $$;
ROLLBACK;

-- Ausbuchung ohne Stueckzahl: ohne Frage bis zum Abschluss, dort beim Namen genannt
BEGIN;
CREATE FUNCTION pg_temp.row(p_ago int, p_cat text, p_typ text, p_name text, p_sym text, p_sh text, p_amt text) RETURNS jsonb LANGUAGE sql AS $$
    SELECT jsonb_build_array((core.fn_today() - p_ago)::text || 'T10:00:00Z', (core.fn_today() - p_ago)::text, 'DEFAULT', p_cat, p_typ, 'STOCK', p_name, p_sym,
        p_sh, '', p_amt, '', '', 'EUR', '', '', '', '', 'v-' || p_ago || p_sym || p_cat, '', '', '', '');
$$;
DO $$
DECLARE
    v_chat TEXT := '990000120';
    v_tbl  JSONB;
    v_r    JSONB;
    v_acct INT;
BEGIN
    v_tbl := jsonb_build_object('rows', jsonb_build_array(
        '["datetime","date","account_type","category","type","asset_class","name","symbol","shares","price","amount","fee","tax","currency","original_amount","original_currency","fx_rate","description","transaction_id","counterparty_name","counterparty_iban","payment_reference","mcc_code"]'::jsonb,
        pg_temp.row(200, 'TRADING', 'BUY', 'Sicher AG', 'DE00TESTSIC1', '5', '-50.00'),
        pg_temp.row(199, 'TRADING', 'BUY', 'Ausgebucht AG', 'DE00TESTWOF1', '4', '-40.00'),
        pg_temp.row(150, 'CORPORATE_ACTION', 'WRITE_OFF', 'Ausgebucht AG', 'DE00TESTWOF1', '', '')));
    PERFORM finance.fn_setup_begin(jsonb_build_object('chat_id', v_chat, 'file_id', 'fcv', 'table', v_tbl));
    v_r := finance.fn_setup_advance(jsonb_build_object('chat_id', v_chat, 'table', v_tbl, 'question_key', 'current_balance', 'answer', '500'));
    v_acct := (finance.fn_create_account(v_r->'card'->'params')->>'account_id')::int;
    PERFORM finance.fn_create_account(jsonb_build_object('name', '__t_cv_dep__', 'account_type', 'stocks_depot', 'currency', 'EUR', 'settlement_id', v_acct));
    v_r := finance.fn_setup_advance(jsonb_build_object('chat_id', v_chat, 'table', v_tbl));
    IF v_r->>'phase' <> 'positions' OR (v_r->>'positions')::int <> 1 THEN RAISE EXCEPTION 'FAIL [V1 nur die sichere Position]: %', v_r; END IF;
    PERFORM finance.fn_import_bundle(jsonb_build_object('batch_id', v_r->>'batch_id'));
    v_r := finance.fn_setup_advance(jsonb_build_object('chat_id', v_chat, 'table', v_tbl));
    IF (v_r->>'closed')::boolean IS DISTINCT FROM true OR (SELECT string_agg(concat_ws('/', n->>'name', n->>'isin', n->>'row_type', n->>'missing'), ' ')
        FROM jsonb_array_elements(v_r->'notes') n WHERE n->>'type' = 'left_out') IS DISTINCT FROM 'Ausgebucht AG/DE00TESTWOF1/WRITE_OFF/units'
       THEN RAISE EXCEPTION 'FAIL [V2 ohne Frage fertig und genannt]: %', v_r; END IF;
    RAISE NOTICE 'PASS [V1-V2] Ausbuchung ohne Stueckzahl';
END $$;
ROLLBACK;

-- Alle Papiere der Datei fallen ohne Frage weg: das Depot kommt trotzdem, sonst liessen sie sich nirgends nachtragen.
-- Eine Stueck-Zeile ohne Stueckzahl und ohne Papier: genannt statt gefragt, eine Frage dazu koennte niemand beantworten.
BEGIN;
DO $$
DECLARE
    v_chat TEXT := '990000121';
    v_hdr  JSONB := '["datetime","date","account_type","category","type","asset_class","name","symbol","shares","price","amount","fee","tax","currency","original_amount","original_currency","fx_rate","description","transaction_id","counterparty_name","counterparty_iban","payment_reference","mcc_code"]';
    v_tbl  JSONB;
    v_r    JSONB;
    v_d    TEXT := (core.fn_today() - 100)::text;
BEGIN
    v_tbl := jsonb_build_object('rows', jsonb_build_array(v_hdr,
        jsonb_build_array(v_d || 'T10:00:00Z', v_d, 'DEFAULT', 'TRADING', 'BUY', 'STOCK', 'Ausgebucht AG', 'DE00TESTWOF1', '4', '', '-40.00', '', '', 'EUR', '', '', '', '', 'w-1', '', '', '', ''),
        jsonb_build_array(v_d || 'T11:00:00Z', v_d, 'DEFAULT', 'CORPORATE_ACTION', 'WRITE_OFF', 'STOCK', 'Ausgebucht AG', 'DE00TESTWOF1', '', '', '', '', '', 'EUR', '', '', '', '', 'w-2', '', '', '', '')));
    PERFORM finance.fn_setup_begin(jsonb_build_object('chat_id', v_chat, 'file_id', 'fcw', 'table', v_tbl));
    v_r := finance.fn_setup_advance(jsonb_build_object('chat_id', v_chat, 'table', v_tbl, 'question_key', 'current_balance', 'answer', '500'));
    PERFORM finance.fn_create_account(v_r->'card'->'params');
    v_r := finance.fn_setup_advance(jsonb_build_object('chat_id', v_chat, 'table', v_tbl));
    IF v_r->>'phase' IS DISTINCT FROM 'depot' THEN RAISE EXCEPTION 'FAIL [W1 Depot auch ohne sichere Position]: %', v_r; END IF;

    v_r := finance.fn_setup_effective_rows(jsonb_build_array(
        jsonb_build_object('row_no', 2, 'date', v_d, 'kind', 'unknown', 'category', 'TRADING', 'type', 'BUY'),
        jsonb_build_object('row_no', 3, 'date', v_d, 'kind', 'unknown', 'category', 'DELIVERY', 'type', 'FREE_RECEIPT', 'name', 'Gratis AG')), '{}', core.fn_today());
    IF (SELECT string_agg(o->>'name', ' ') FROM jsonb_array_elements(v_r->'open_items') o) IS DISTINCT FROM 'Gratis AG'
       OR (SELECT string_agg(n->>'row_type', ' ') FROM jsonb_array_elements(v_r->'notes') n WHERE n->>'type' = 'left_out' AND n->>'name' IS NULL) IS DISTINCT FROM 'BUY' THEN
        RAISE EXCEPTION 'FAIL [W2 Zeile ohne Papier]: %', v_r; END IF;
    RAISE NOTICE 'PASS [W1-W2] nur Weggelassenes';
END $$;
ROLLBACK;
