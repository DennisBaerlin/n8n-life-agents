-- ============================================================
-- test_fn_statement_returned -- Ruecklastschrift im Monats-Check: fn_statement_returned, fn_statement_retried, fn_recurring_kept_open
--   ueber die echten Wege (fn_statement_prepare, fn_apply_bank_statement, fn_void_*). Eine Kreditrate geht ab, kommt zurueck und wird
--   spaeter oder nie nachgeholt; geprueft werden Kontostand, Restschuld, offene Termine und Kartenhinweis.
--   Mehrere Auszuege brauchen verschiedene "heute": core.fn_today liest hier einen Wert der Transaktion. Werte erfunden.
-- ============================================================
BEGIN;
CREATE OR REPLACE FUNCTION core.fn_today(p_at timestamptz DEFAULT pg_catalog.now()) RETURNS date LANGUAGE sql STABLE AS $$
    SELECT COALESCE(NULLIF(current_setting('t_sr.today', true), '')::date,
                    (p_at AT TIME ZONE pg_catalog.current_setting('TimeZone'))::date) $$;

CREATE FUNCTION pg_temp.heute(d text) RETURNS void LANGUAGE sql AS $$ SELECT set_config('t_sr.today', d, true) $$;
CREATE FUNCTION pg_temp.konto() RETURNS int LANGUAGE sql AS $$ SELECT id FROM finance.accounts WHERE name = 'Haushalt' $$;
CREATE FUNCTION pg_temp.rate() RETURNS int LANGUAGE sql AS $$ SELECT id FROM finance.recurring_payments WHERE account_id = pg_temp.konto() $$;
CREATE FUNCTION pg_temp.aufbau() RETURNS void LANGUAGE plpgsql AS $$
DECLARE r jsonb;
BEGIN
    PERFORM pg_temp.heute('2026-10-01');
    r := finance.fn_create_account('{"name":"Haushalt","account_type":"cash","currency":"EUR","account_number":"DE89370400440532013000","opening_balance":"3000","opening_balance_date":"2026-09-30"}');
    IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Konto: %', r; END IF;
    r := finance.fn_create_loan(jsonb_build_object('name', 'Kuechenkredit', 'lender', 'Musterbank', 'current_balance', '4800', 'interest_rate', '6',
             'monthly_annuity', '250', 'first_payment_date', '2026-10-10', 'schedule_day_of_month', '10', 'debit_account_id', pg_temp.konto()));
    IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Kredit: %', r; END IF;
END $$;
-- eine Zeile der Bank
CREATE FUNCTION pg_temp.z(d text, a numeric, purp text, cp text DEFAULT 'Musterbank', iban text DEFAULT 'DE79000000000000000002') RETURNS jsonb LANGUAGE sql AS $$
    SELECT jsonb_build_object('date', d, 'amount', a, 'counterparty', cp, 'counterparty_iban', iban, 'purpose', purp) $$;
CREATE FUNCTION pg_temp.auszug(ps text, pe text, op numeric, VARIADIC l jsonb[]) RETURNS jsonb LANGUAGE sql AS $$
    SELECT jsonb_build_object('account_name', 'Haushalt', 'currency', 'EUR', 'period_start', ps, 'period_end', pe, 'opening_balance', op,
        'closing_balance', op + (SELECT COALESCE(sum((x->>'amount')::numeric), 0) FROM unnest(l) x), 'lines', to_jsonb(l)) $$;
CREATE FUNCTION pg_temp.buchen(st jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE p jsonb := finance.fn_statement_prepare(st); r jsonb;
BEGIN
    IF (p->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL Vorschau: %', p; END IF;
    r := finance.fn_apply_bank_statement(st || jsonb_build_object('fingerprint', p->>'fingerprint'));
    IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL Buchen: %', r; END IF;
    RETURN p;
END $$;
-- Hinweise zur Rueckgabe auf der Karte, z. B. 'open Kreditrate Kuechenkredit'
CREATE FUNCTION pg_temp.hinweise(p jsonb) RETURNS text LANGUAGE sql AS $$
    SELECT string_agg(replace(e->>'value', 'finance.note.statement_returned_', '') || ' ' || COALESCE(e->'params'->>'name', e->'params'->>'names'), ', ')
    FROM jsonb_array_elements(p->'card_lines') e WHERE starts_with(e->>'value', 'finance.note.statement_returned_') $$;
-- 'Kontostand / gebuchte Raten / offene Termine bis heute / uebersprungene'
CREATE FUNCTION pg_temp.stand() RETURNS text LANGUAGE sql AS $$
    SELECT finance.fn_get_balance(pg_temp.konto())::numeric(12,2) || ' / '
        || (SELECT count(*) FROM finance.transactions WHERE account_id = pg_temp.konto() AND recurring_payment_id IS NOT NULL) || ' / '
        || COALESCE((SELECT string_agg(due_date::text, ',' ORDER BY due_date) FROM finance.fn_recurring_due_open('2026-10-01', core.fn_today())), '-') || ' / '
        || COALESCE((SELECT string_agg(due_date::text, ',' ORDER BY due_date) FROM finance.recurring_payment_skips WHERE recurring_payment_id = pg_temp.rate()), '-') $$;
CREATE FUNCTION pg_temp.soll(tag text, ist text, soll text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF ist IS DISTINCT FROM soll THEN RAISE EXCEPTION 'FAIL [%]: % statt %', tag, ist, soll; END IF; END $$;
CREATE FUNCTION pg_temp.storno_rate() RETURNS void LANGUAGE plpgsql AS $$
DECLARE r jsonb := finance.fn_void_transaction(jsonb_build_object('transaction_id',
                       (SELECT id FROM finance.transactions WHERE account_id = pg_temp.konto() AND recurring_payment_id IS NOT NULL)));
BEGIN IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL Storno: %', r; END IF; END $$;
CREATE FUNCTION pg_temp.zurueck() RETURNS void LANGUAGE plpgsql AS $$
DECLARE r jsonb := finance.fn_void_bank_statement(jsonb_build_object('account_id', pg_temp.konto()));
BEGIN IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL Ruecknahme: %', r; END IF; END $$;

-- R1: ab und zurueck -> nichts gebucht, Termin offen; Nachholung im naechsten Monat neben der regulaeren Rate; beides ruecknehmbar
DO $$
DECLARE p jsonb;
BEGIN
    BEGIN
        PERFORM pg_temp.aufbau(); PERFORM pg_temp.heute('2026-11-03');
        p := pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-31', 3000, pg_temp.z('2026-10-10', -250, 'Rate Kuechenkredit'), pg_temp.z('2026-10-13', 250, 'RUECKLASTSCHRIFT Rate Kuechenkredit')));
        PERFORM pg_temp.soll('R1 Hinweis', pg_temp.hinweise(p), 'open Kreditrate Kuechenkredit');
        PERFORM pg_temp.soll('R1 kein Rest, kein Alltag', concat_ws('/', p->>'lump', p->>'unmatched_in', p->>'unmatched_out', jsonb_array_length(p->'missing')), '0.00/0/0/0');
        PERFORM pg_temp.soll('R1 Oktober', pg_temp.stand(), '3000.00 / 0 / 2026-10-10 / -');
        PERFORM pg_temp.heute('2026-12-02');
        p := pg_temp.buchen(pg_temp.auszug('2026-11-01', '2026-11-30', 3000, pg_temp.z('2026-11-08', -250, 'Nachholung Rate Kuechenkredit'), pg_temp.z('2026-11-10', -250, 'Rate Kuechenkredit')));
        PERFORM pg_temp.soll('R1 November', pg_temp.stand(), '2500.00 / 2 / - / -');
        PERFORM pg_temp.soll('R1 Tage', (SELECT string_agg(recurring_due_date || '>' || transaction_date, ',' ORDER BY recurring_due_date) FROM finance.transactions
                                         WHERE account_id = pg_temp.konto() AND recurring_payment_id IS NOT NULL), '2026-10-10>2026-11-08,2026-11-10>2026-11-10');
        PERFORM pg_temp.zurueck();
        PERFORM pg_temp.soll('R1 November zurueck', pg_temp.stand(), '3000.00 / 0 / 2026-10-10,2026-11-10 / -');
        PERFORM pg_temp.zurueck();
        PERFORM pg_temp.soll('R1 Oktober zurueck', (SELECT count(*)::text FROM finance.bank_statements WHERE account_id = pg_temp.konto()), '0');
        IF finance.fn_recurring_kept_open(pg_temp.rate(), '2026-10-10', '2026-10-31') THEN RAISE EXCEPTION 'FAIL [R1 nach der Ruecknahme noch gemerkt]'; END IF;
        RAISE EXCEPTION USING ERRCODE = 'ZZ001';
    EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
    -- statt der Nachholung bucht der Nutzer den offenen Termin selbst, und die Bank zeigt die Zahlung danach
    BEGIN
        PERFORM pg_temp.aufbau(); PERFORM pg_temp.heute('2026-11-03');
        PERFORM pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-31', 3000, pg_temp.z('2026-10-10', -250, 'Rate Kuechenkredit'), pg_temp.z('2026-10-13', 250, 'RUECKLASTSCHRIFT Rate Kuechenkredit')));
        p := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', pg_temp.rate(), 'due_date', '2026-10-10', 'transaction_date', '2026-11-03'));
        PERFORM pg_temp.soll('R1 selbst gebucht', p->>'ok', 'true');
        PERFORM pg_temp.heute('2026-12-02');
        PERFORM pg_temp.buchen(pg_temp.auszug('2026-11-01', '2026-11-30', 3000, pg_temp.z('2026-11-04', -250, 'Ueberweisung Rate Oktober'), pg_temp.z('2026-11-10', -250, 'Rate Kuechenkredit')));
        PERFORM pg_temp.soll('R1 selbst gebucht, November', pg_temp.stand(), '2500.00 / 2 / - / -');
        RAISE EXCEPTION USING ERRCODE = 'ZZ001';
    EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
    RAISE NOTICE 'PASS [R1]';
END $$;

-- R2: zweiter Versuch im selben Auszug, nah am Termin (R2a) bzw. erst nach dem Fenster der Zuordnung (R2b)
DO $$
DECLARE p jsonb; d text;
BEGIN
    FOREACH d IN ARRAY ARRAY['2026-10-17', '2026-10-27'] LOOP
        BEGIN
            PERFORM pg_temp.aufbau(); PERFORM pg_temp.heute('2026-11-03');
            p := pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-31', 3000, pg_temp.z('2026-10-10', -250, 'Rate Kuechenkredit'), pg_temp.z('2026-10-13', 250, 'RUECKLASTSCHRIFT'),
                     pg_temp.z(d, -250, 'Rate Kuechenkredit 2. Versuch')));
            PERFORM pg_temp.soll('R2 Hinweis ' || d, pg_temp.hinweise(p), 'paid Kreditrate Kuechenkredit');
            PERFORM pg_temp.soll('R2 genau eine Rate ' || d, pg_temp.stand(), '2750.00 / 1 / - / -');
            PERFORM pg_temp.soll('R2 Tag ' || d, (SELECT recurring_due_date || '>' || transaction_date FROM finance.transactions
                                                  WHERE account_id = pg_temp.konto() AND recurring_payment_id IS NOT NULL), '2026-10-10>' || d);
            PERFORM pg_temp.soll('R2 nichts gemerkt ' || d, (SELECT returned::text FROM finance.bank_statements WHERE account_id = pg_temp.konto()), '[]');
            RAISE EXCEPTION USING ERRCODE = 'ZZ001';
        EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
    END LOOP;
    RAISE NOTICE 'PASS [R2]';
END $$;

-- R3: die Rate steht schon im vorigen, bestaetigten Auszug. Der Hinweis nennt die Reihenfolge; beide Wege enden richtig, auch die
-- Nachholung im naechsten Auszug.
DO $$
DECLARE p jsonb; st jsonb; weg text;
BEGIN
    FOREACH weg IN ARRAY ARRAY['erst stornieren', 'erst bestaetigt'] LOOP
        BEGIN
            PERFORM pg_temp.aufbau(); PERFORM pg_temp.heute('2026-10-12');
            PERFORM pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-11', 3000, pg_temp.z('2026-10-10', -250, 'Rate Kuechenkredit')));
            PERFORM pg_temp.heute('2026-11-03');
            st := pg_temp.auszug('2026-10-12', '2026-10-31', 2750, pg_temp.z('2026-10-13', 250, 'RUECKLASTSCHRIFT Rate Kuechenkredit'));
            p := finance.fn_statement_prepare(st);
            PERFORM pg_temp.soll('R3 Hinweis', pg_temp.hinweise(p), 'earlier Kreditrate Kuechenkredit');
            PERFORM pg_temp.soll('R3 Tage im Hinweis', (SELECT concat_ws(' ', e->'params'->'paid', e->'params'->'back') FROM jsonb_array_elements(p->'card_lines') e
                        WHERE e->>'value' = 'finance.note.statement_returned_earlier'), concat_ws(' ', core.fn_ui_date('2026-10-10'), core.fn_ui_date('2026-10-13')));
            IF weg = 'erst bestaetigt' THEN
                PERFORM pg_temp.buchen(st);
                PERFORM pg_temp.zurueck();
            END IF;
            PERFORM pg_temp.storno_rate();
            p := pg_temp.buchen(st);
            PERFORM pg_temp.soll('R3 danach offen, ' || weg, pg_temp.hinweise(p), 'reopened Kreditrate Kuechenkredit');
            PERFORM pg_temp.soll('R3 kein Alltag, ' || weg, concat_ws('/', p->>'unmatched_in', p->>'unmatched_out', p->>'rest_unexplained'), '0/0/0.00');
            PERFORM pg_temp.soll('R3 Stand, ' || weg, pg_temp.stand(), '3000.00 / 0 / 2026-10-10 / -');
            PERFORM pg_temp.soll('R3 Restschuld, ' || weg, (SELECT finance.fn_get_balance(loan_account_id)::numeric(12,2)::text FROM finance.loans
                                                            ORDER BY loan_account_id DESC LIMIT 1), '-4800.00');
            PERFORM pg_temp.heute('2026-12-02');
            p := pg_temp.buchen(pg_temp.auszug('2026-11-01', '2026-11-30', 3000, pg_temp.z('2026-11-08', -250, 'Nachholung Rate Kuechenkredit'), pg_temp.z('2026-11-10', -250, 'Rate Kuechenkredit')));
            PERFORM pg_temp.soll('R3 Nachholung, ' || weg, pg_temp.stand() || ' / ' || (p->>'unmatched_out'), '2500.00 / 2 / - / - / 0');
            RAISE EXCEPTION USING ERRCODE = 'ZZ001';
        EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
    END LOOP;
    RAISE NOTICE 'PASS [R3]';
END $$;

-- R4: per Knopf gebucht, dann Zeile und Rueckgabe im selben Auszug -> die Buchung bleibt, nur der Hinweis; auch hier fuehren beide Wege
-- daraus (vor bzw. nach dem Bestaetigen stornieren) zum offenen Termin
DO $$
DECLARE p jsonb; r jsonb; st jsonb; weg text;
BEGIN
    FOREACH weg IN ARRAY ARRAY['erst stornieren', 'erst bestaetigt'] LOOP BEGIN
        PERFORM pg_temp.aufbau(); PERFORM pg_temp.heute('2026-10-10');
        r := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', pg_temp.rate(), 'due_date', '2026-10-10', 'transaction_date', '2026-10-10'));
        IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Knopf: %', r; END IF;
        PERFORM pg_temp.heute('2026-11-03');
        st := pg_temp.auszug('2026-10-01', '2026-10-31', 3000, pg_temp.z('2026-10-10', -250, 'Rate Kuechenkredit'), pg_temp.z('2026-10-13', 250, 'RUECKLASTSCHRIFT'));
        PERFORM pg_temp.soll('R4 Hinweis', pg_temp.hinweise(finance.fn_statement_prepare(st)), 'earlier Kreditrate Kuechenkredit');
        IF weg = 'erst bestaetigt' THEN
            PERFORM pg_temp.buchen(st);
            PERFORM pg_temp.soll('R4 Stand', pg_temp.stand(), '3000.00 / 1 / - / -');
            PERFORM pg_temp.zurueck();
        END IF;
        PERFORM pg_temp.storno_rate();
        p := pg_temp.buchen(st);
        PERFORM pg_temp.soll('R4 danach, ' || weg, pg_temp.hinweise(p) || ' / ' || pg_temp.stand(), 'open Kreditrate Kuechenkredit / 3000.00 / 0 / 2026-10-10 / -');
        RAISE EXCEPTION USING ERRCODE = 'ZZ001';
    EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END; END LOOP;
    RAISE NOTICE 'PASS [R4]';
END $$;

-- R5: ohne Nachholung bleibt der Termin nur die Frist lang offen (60 Tage ab der Rueckgabe), dann ueberspringt ihn der naechste Abgleich
DO $$
BEGIN
    BEGIN
        PERFORM pg_temp.aufbau(); PERFORM pg_temp.heute('2026-11-03');
        PERFORM pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-31', 3000, pg_temp.z('2026-10-10', -250, 'Rate Kuechenkredit'), pg_temp.z('2026-10-13', 250, 'RUECKLASTSCHRIFT')));
        PERFORM pg_temp.heute('2026-12-02');
        PERFORM pg_temp.buchen(pg_temp.auszug('2026-11-01', '2026-11-30', 3000, pg_temp.z('2026-11-10', -250, 'Rate Kuechenkredit')));
        PERFORM pg_temp.soll('R5 nach 48 Tagen', pg_temp.stand(), '2750.00 / 1 / 2026-10-10 / -');
        PERFORM pg_temp.soll('R5 Grenze', finance.fn_recurring_kept_open(pg_temp.rate(), '2026-10-10', '2026-12-12') || ' '
                                       || finance.fn_recurring_kept_open(pg_temp.rate(), '2026-10-10', '2026-12-13'), 'true false');
        PERFORM pg_temp.heute('2027-01-02');
        PERFORM pg_temp.buchen(pg_temp.auszug('2026-12-01', '2026-12-31', 2750, pg_temp.z('2026-12-10', -250, 'Rate Kuechenkredit')));
        PERFORM pg_temp.soll('R5 nach 79 Tagen', pg_temp.stand(), '2500.00 / 2 / - / 2026-10-10');
        RAISE EXCEPTION USING ERRCODE = 'ZZ001';
    EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
    RAISE NOTICE 'PASS [R5]';
END $$;

-- R6: was ein Paar ist und was nicht (Name nur im Text; fremder Eingang; zu spaet; eigenes Konto)
DO $$
DECLARE p jsonb; x record;
BEGIN
    BEGIN
        PERFORM pg_temp.aufbau();
        PERFORM finance.fn_create_account('{"name":"Polster","account_type":"cash","currency":"EUR","account_number":"DE09000000000000000001","opening_balance":"4000","opening_balance_date":"2026-09-30"}');
        PERFORM pg_temp.heute('2026-11-03');
        FOR x IN SELECT * FROM (VALUES
            ('Name nur im Text', pg_temp.z('2026-10-13', 250, 'Retoure Lastschrift Musterbank vom 10.10.', 'Hausbank', NULL), 'open Kreditrate Kuechenkredit'),
            ('fremder Eingang', pg_temp.z('2026-10-13', 250, 'Danke fuers Auslegen', 'Tante Erna', 'DE52000000000000000003'), NULL),
            ('nur ein Wortteil', pg_temp.z('2026-10-13', 250, 'Auszahlung', 'Musterbankett', NULL), NULL),
            ('nach 15 Tagen', pg_temp.z('2026-10-25', 250, 'Bonus'), NULL),
            ('vom eigenen Konto', pg_temp.z('2026-10-13', 250, 'Musterbank Ausgleich', 'Eigen', 'DE09000000000000000001'), NULL)) AS t(name, zeile, soll) LOOP
            p := finance.fn_statement_prepare(pg_temp.auszug('2026-10-01', '2026-10-31', 3000, pg_temp.z('2026-10-10', -250, 'Rate Kuechenkredit'), x.zeile));
            PERFORM pg_temp.soll('R6 ' || x.name, pg_temp.hinweise(p), x.soll);
            PERFORM pg_temp.soll('R6 Rate gebucht, ' || x.name, (SELECT count(*)::text FROM jsonb_array_elements(p->'matched') m WHERE m->>'recurring_payment_id' = pg_temp.rate()::text),
                                 CASE WHEN x.soll IS NULL THEN '1' ELSE '0' END);
        END LOOP;
        -- hin und zurueck zwischen eigenen Konten: zwei Uebertraege, nie ein Paar
        p := pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-31', 3000, pg_temp.z('2026-10-05', -300, 'Umzug', 'Eigen', 'DE09000000000000000001'),
                 pg_temp.z('2026-10-08', 300, 'Umzug', 'Eigen', 'DE09000000000000000001'), pg_temp.z('2026-10-10', -250, 'Rate Kuechenkredit')));
        PERFORM pg_temp.soll('R6 Uebertragsbeine', (SELECT count(*)::text FROM finance.transactions WHERE category = 'transfer' AND account_id IN
                                 (SELECT id FROM finance.accounts WHERE name IN ('Haushalt', 'Polster'))), '4');
        RAISE EXCEPTION USING ERRCODE = 'ZZ001';
    EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
    RAISE NOTICE 'PASS [R6]';
END $$;

-- R7: dasselbe aus dem Umsatz-Export der Bank-App (Zeilen tragen dort eine Art)
DO $$
DECLARE p jsonb; st jsonb;
BEGIN
    BEGIN
        PERFORM pg_temp.aufbau(); PERFORM pg_temp.heute('2026-11-03');
        st := jsonb_build_object('source', 'file', 'account_name', 'Haushalt', 'closing_balance', '2960', 'table', jsonb_build_object('rows', jsonb_build_array(
            '["datetime","date","account_type","category","type","asset_class","name","symbol","shares","price","amount","fee","tax","currency","original_amount","original_currency","fx_rate","description","transaction_id","counterparty_name","counterparty_iban","payment_reference","mcc_code"]'::jsonb,
            '["2026-10-10T10:00:00Z","2026-10-10","DEFAULT","CASH","TRANSFER_OUTBOUND","","","","","","-250","","","EUR","","","","Rate Kuechenkredit","sr-1","Musterbank","DE79000000000000000002","",""]'::jsonb,
            '["2026-10-13T10:00:00Z","2026-10-13","DEFAULT","CASH","TRANSFER_INBOUND","","","","","","250","","","EUR","","","","Ruecklastschrift","sr-2","Musterbank","DE79000000000000000002","",""]'::jsonb,
            '["2026-10-20T10:00:00Z","2026-10-20","DEFAULT","CASH","CARD_TRANSACTION","","","","","","-40","","","EUR","","","","Markt","sr-3","Markt","","",""]'::jsonb)));
        p := pg_temp.buchen(st);
        PERFORM pg_temp.soll('R7 Hinweis', pg_temp.hinweise(p), 'open Kreditrate Kuechenkredit');
        PERFORM pg_temp.soll('R7 Rest nur der Markt', concat_ws('/', p->>'lump', p->>'unmatched_in', p->>'unmatched_out'), '-40.00/0/-40.00');
        PERFORM pg_temp.soll('R7 Stand', pg_temp.stand(), '2960.00 / 0 / 2026-10-10 / -');
        RAISE EXCEPTION USING ERRCODE = 'ZZ001';
    EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
    RAISE NOTICE 'PASS [R7]';
END $$;
-- R8: zwei gleich hohe Abschlaege an dasselbe Stadtwerk; welcher kam zurueck? Das Mandat entscheidet, dann der Name im Text, nie der Tag.
-- Bleibt es offen, wird nichts zugeordnet. Einmal in einem Auszug, einmal stehen beide schon im vorigen.
CREATE FUNCTION pg_temp.abschlag(tag text, was text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE r jsonb := finance.fn_create_recurring_payment(jsonb_build_object('name', was, 'account_id', pg_temp.konto(), 'direction', 'expense', 'amount', '80',
                       'schedule_unit', 'month', 'schedule_day_of_month', ltrim(right(tag, 2), '0'), 'first_payment_date', tag,
                       'counterparty_iban', 'DE52000000000000000003', 'creditor_id', 'DE98ZZZ09999999999', 'mandate_ref', left(was, 5)));
BEGIN IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Abschlag: %', r; END IF; END $$;
CREATE FUNCTION pg_temp.sw(d text, a numeric, purp text, mandat text DEFAULT NULL) RETURNS jsonb LANGUAGE sql AS $$
    SELECT pg_temp.z(d, a, purp, 'Stadtwerke Musterstadt', 'DE52000000000000000003')
        || CASE WHEN mandat IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('creditor_id', 'DE98ZZZ09999999999', 'mandate_ref', mandat) END $$;
DO $$
DECLARE p jsonb; x record; v_vorher boolean; v_ab jsonb[] := ARRAY[pg_temp.sw('2026-10-05', -80, 'Abschlag', 'Strom'), pg_temp.sw('2026-10-08', -80, 'Abschlag', 'Wasse')];
BEGIN
    FOREACH v_vorher IN ARRAY ARRAY[false, true] LOOP
        FOR x IN SELECT * FROM (VALUES
            ('Mandat des ersten', pg_temp.sw('2026-10-12', 80, 'Rueckgabe', 'Strom'), 'Strom Musterstadt'),
            ('Mandat des zweiten', pg_temp.sw('2026-10-12', 80, 'Rueckgabe', 'Wasse'), 'Wasser Musterstadt'),
            ('Mandat vor Name', pg_temp.sw('2026-10-12', 80, 'Rueckgabe Wasser', 'Strom'), 'Strom Musterstadt'),
            ('Name des ersten', pg_temp.sw('2026-10-12', 80, 'Rueckgabe Strom'), 'Strom Musterstadt'),
            ('nichts davon', pg_temp.sw('2026-10-12', 80, 'Rueckgabe Lastschrift'), NULL)) AS t(name, zeile, soll) LOOP
            BEGIN
                PERFORM pg_temp.aufbau();
                PERFORM pg_temp.abschlag('2026-10-05', 'Strom Musterstadt'); PERFORM pg_temp.abschlag('2026-10-08', 'Wasser Musterstadt');
                IF v_vorher THEN
                    PERFORM pg_temp.heute('2026-10-10');
                    PERFORM pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-09', 3000, VARIADIC v_ab));
                    PERFORM pg_temp.heute('2026-10-15');
                    p := pg_temp.buchen(pg_temp.auszug('2026-10-10', '2026-10-14', 2840, x.zeile));
                ELSE
                    PERFORM pg_temp.heute('2026-10-15');
                    p := pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-14', 3000, VARIADIC v_ab || x.zeile));
                END IF;
                PERFORM pg_temp.soll('R8 ' || x.name || ' vorher ' || v_vorher, pg_temp.hinweise(p),
                    CASE WHEN x.soll IS NULL THEN 'unclear Strom Musterstadt, Wasser Musterstadt' ELSE CASE WHEN v_vorher THEN 'earlier ' ELSE 'open ' END || x.soll END);
                PERFORM pg_temp.soll('R8 gebucht, ' || x.name || ' vorher ' || v_vorher,
                    (SELECT string_agg(rp.name, ', ' ORDER BY rp.name) FROM finance.transactions t JOIN finance.recurring_payments rp ON rp.id = t.recurring_payment_id),
                    CASE WHEN x.soll IS NULL OR v_vorher THEN 'Strom Musterstadt, Wasser Musterstadt'
                         WHEN x.soll LIKE 'Strom%' THEN 'Wasser Musterstadt' ELSE 'Strom Musterstadt' END);
                PERFORM pg_temp.soll('R8 Kontostand, ' || x.name || ' vorher ' || v_vorher, finance.fn_get_balance(pg_temp.konto())::numeric(12,2)::text, '2920.00');
                RAISE EXCEPTION USING ERRCODE = 'ZZ001';
            EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
        END LOOP;
    END LOOP;
    RAISE NOTICE 'PASS [R8]';
END $$;

-- R9: der offene Termin ohne Abbuchung auf dem Auszug: nur wenn sie vor dem Schnitt liegen konnte; der zweite Versuch im selben Auszug traegt ihn
DO $$
DECLARE p jsonb;
BEGIN
    BEGIN
        PERFORM pg_temp.aufbau(); PERFORM pg_temp.heute('2026-10-12');
        PERFORM pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-11', 3000, pg_temp.z('2026-10-10', -250, 'Rate Kuechenkredit')));
        PERFORM pg_temp.storno_rate(); PERFORM pg_temp.heute('2026-11-03');
        p := pg_temp.buchen(pg_temp.auszug('2026-10-12', '2026-10-31', 2750, pg_temp.z('2026-10-13', 250, 'RUECKLASTSCHRIFT Rate Kuechenkredit'), pg_temp.z('2026-10-27', -250, 'Rate 2. Versuch')));
        PERFORM pg_temp.soll('R9 zweiter Versuch', pg_temp.hinweise(p), 'paid Kreditrate Kuechenkredit');
        PERFORM pg_temp.soll('R9 Stand', pg_temp.stand(), '2750.00 / 1 / - / -');
        RAISE EXCEPTION USING ERRCODE = 'ZZ001';
    EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
    BEGIN
        PERFORM pg_temp.aufbau(); PERFORM pg_temp.heute('2026-11-03');
        p := finance.fn_statement_prepare(pg_temp.auszug('2026-10-01', '2026-10-31', 3000, pg_temp.z('2026-10-13', 250, 'Bonus Kuechenkredit')));
        PERFORM pg_temp.soll('R9 nie abgebucht', pg_temp.hinweise(p), NULL);
        PERFORM pg_temp.soll('R9 bleibt ein Eingang', p->>'unmatched_in', '250.00');
        RAISE EXCEPTION USING ERRCODE = 'ZZ001';
    EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
    RAISE NOTICE 'PASS [R9]';
END $$;
ROLLBACK;
