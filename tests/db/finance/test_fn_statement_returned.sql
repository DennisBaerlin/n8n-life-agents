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
-- Der Name zaehlt nur, wenn die Abbuchungen auf demselben Auszug stehen: Den Banktext gebuchter Zahlungen merkt sich niemand.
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
                    CASE WHEN x.soll IS NULL OR (v_vorher AND x.name LIKE 'Name%') THEN CASE WHEN v_vorher THEN 'unclear_booked' ELSE 'unclear' END || ' Strom Musterstadt, Wasser Musterstadt' ELSE CASE WHEN v_vorher THEN 'earlier ' ELSE 'open ' END || x.soll END);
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
-- R10: ein Wort entscheidet nur, wenn es ganz dasteht und keine andere der moeglichen Zahlungen es auch traegt
CREATE FUNCTION pg_temp.gebucht() RETURNS text LANGUAGE sql AS $$
    SELECT string_agg(rp.name, ', ' ORDER BY rp.name) FROM finance.transactions t JOIN finance.recurring_payments rp ON rp.id = t.recurring_payment_id $$;
DO $$
DECLARE p jsonb; x record; v_vorher boolean; v_ab jsonb[];
BEGIN
    FOREACH v_vorher IN ARRAY ARRAY[false, true] LOOP
        FOR x IN SELECT * FROM (VALUES
            ('Name des Empfaengers', 'Stadtwerke Strom', 'Wasser', 'Abschlag', 'Rueckgabe Lastschrift', NULL),
            ('Teil eines Wortes', 'Auto', 'Wasser', 'Abschlag', 'Automatische Rueckgabe', NULL),
            ('eigenes Wort neben dem Empfaenger', 'Stadtwerke Strom', 'Wasser', 'Abschlag', 'Rueckgabe Wasser', 'Wasser')) AS t(name, a, b, ab, zurueck, soll) LOOP
            BEGIN
                PERFORM pg_temp.aufbau();
                PERFORM pg_temp.abschlag('2026-10-05', x.a); PERFORM pg_temp.abschlag('2026-10-08', x.b);
                v_ab := ARRAY[pg_temp.sw('2026-10-05', -80, x.ab, left(x.a, 5)), pg_temp.sw('2026-10-08', -80, x.ab, left(x.b, 5))];
                IF v_vorher THEN
                    PERFORM pg_temp.heute('2026-10-10');
                    PERFORM pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-09', 3000, VARIADIC v_ab));
                    PERFORM pg_temp.heute('2026-10-15');
                    p := pg_temp.buchen(pg_temp.auszug('2026-10-10', '2026-10-14', 2840, pg_temp.sw('2026-10-12', 80, x.zurueck)));
                ELSE
                    PERFORM pg_temp.heute('2026-10-15');
                    p := pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-14', 3000, VARIADIC v_ab || pg_temp.sw('2026-10-12', 80, x.zurueck)));
                END IF;
                PERFORM pg_temp.soll('R10 ' || x.name || ' vorher ' || v_vorher, pg_temp.hinweise(p),
                    CASE WHEN v_vorher THEN 'unclear_booked ' || x.a || ', ' || x.b ELSE COALESCE('open ' || x.soll, 'unclear ' || x.a || ', ' || x.b) END);
                RAISE EXCEPTION USING ERRCODE = 'ZZ001';
            EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
        END LOOP;
    END LOOP;
    -- das Wort steht auch in der Abbuchung der anderen Zahlung
    BEGIN
        PERFORM pg_temp.aufbau(); PERFORM pg_temp.heute('2026-10-15');
        PERFORM pg_temp.abschlag('2026-10-05', 'Strom'); PERFORM pg_temp.abschlag('2026-10-08', 'Wasser');
        p := pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-14', 3000, pg_temp.sw('2026-10-05', -80, 'Abschlag', 'Strom'),
                 pg_temp.sw('2026-10-08', -80, 'Wasser zum Vertrag Strom', 'Wasse'), pg_temp.sw('2026-10-12', 80, 'Rueckgabe Strom')));
        PERFORM pg_temp.soll('R10 Wort in beiden', pg_temp.hinweise(p), 'unclear Strom, Wasser');
        RAISE EXCEPTION USING ERRCODE = 'ZZ001';
    EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
    RAISE NOTICE 'PASS [R10]';
END $$;

-- R11: so viele Rueckgaben wie moegliche Zahlungen: alle kamen zurueck. Klaert eine spaetere Rueckgabe die eine Zahlung, bleibt fuer
-- die unklare davor die andere. Standen beide schon im vorigen Auszug, fuehrt der Rat der Karte (stornieren, neu einlesen) ans Ziel.
DO $$
DECLARE p jsonb; x record; v_vorher boolean; st jsonb; t int; v_ab jsonb[] := ARRAY[pg_temp.sw('2026-10-05', -80, 'Abschlag', 'Strom'), pg_temp.sw('2026-10-08', -80, 'Abschlag', 'Wasse')];
BEGIN
    FOREACH v_vorher IN ARRAY ARRAY[false, true] LOOP
        FOR x IN SELECT * FROM (VALUES
            ('beide ohne Angabe', ARRAY[pg_temp.sw('2026-10-12', 80, 'Rueckgabe'), pg_temp.sw('2026-10-13', 80, 'Rueckgabe')]),
            ('die zweite mit Mandat', ARRAY[pg_temp.sw('2026-10-12', 80, 'Rueckgabe'), pg_temp.sw('2026-10-13', 80, 'Rueckgabe', 'Strom')])) AS t(name, zeilen) LOOP
            BEGIN
                PERFORM pg_temp.aufbau();
                PERFORM pg_temp.abschlag('2026-10-05', 'Strom Musterstadt'); PERFORM pg_temp.abschlag('2026-10-08', 'Wasser Musterstadt');
                IF v_vorher THEN
                    PERFORM pg_temp.heute('2026-10-10');
                    PERFORM pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-09', 3000, VARIADIC v_ab));
                    PERFORM pg_temp.heute('2026-10-15');
                    st := pg_temp.auszug('2026-10-10', '2026-10-14', 2840, VARIADIC x.zeilen);
                    p := finance.fn_statement_prepare(st);
                    PERFORM pg_temp.soll('R11 vorher, ' || x.name, (SELECT string_agg(e->>'name', ', ' ORDER BY e->>'name') FROM jsonb_array_elements(p->'returned_earlier') e),
                        'Strom Musterstadt, Wasser Musterstadt');
                    PERFORM pg_temp.soll('R11 vorher keine unklar, ' || x.name, (pg_temp.hinweise(p) LIKE '%unclear%')::text, 'false');
                    FOR t IN SELECT id FROM finance.transactions WHERE recurring_payment_id IS NOT NULL LOOP
                        p := finance.fn_void_transaction(jsonb_build_object('transaction_id', t));
                        PERFORM pg_temp.soll('R11 Storno', p->>'ok', 'true');
                    END LOOP;
                    p := pg_temp.buchen(st);
                    PERFORM pg_temp.soll('R11 neu eingelesen, ' || x.name, (SELECT count(*)::text FROM jsonb_array_elements(p->'returned') e WHERE (e->>'open')::boolean), '2');
                    PERFORM pg_temp.soll('R11 neu eingelesen, kein Rest, ' || x.name, concat_ws('/', p->>'unmatched_in', p->>'unmatched_out', p->>'rest_unexplained'), '0/0/0.00');
                ELSE
                    PERFORM pg_temp.heute('2026-10-15');
                    p := pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-14', 3000, VARIADIC v_ab || x.zeilen));
                    PERFORM pg_temp.soll('R11 ' || x.name, (SELECT string_agg(e->>'name', ', ' ORDER BY e->>'name') FROM jsonb_array_elements(p->'returned') e
                                                           WHERE (e->>'open')::boolean), 'Strom Musterstadt, Wasser Musterstadt');
                END IF;
                PERFORM pg_temp.soll('R11 nichts gebucht, ' || x.name || ' vorher ' || v_vorher, pg_temp.gebucht(), NULL);
                PERFORM pg_temp.soll('R11 Kontostand, ' || x.name || ' vorher ' || v_vorher, finance.fn_get_balance(pg_temp.konto())::numeric(12,2)::text, '3000.00');
                RAISE EXCEPTION USING ERRCODE = 'ZZ001';
            EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
        END LOOP;
    END LOOP;
    -- zwei Rueckgaben, drei moegliche Zahlungen: bleibt offen
    BEGIN
        PERFORM pg_temp.aufbau(); PERFORM pg_temp.heute('2026-10-15');
        PERFORM pg_temp.abschlag('2026-10-05', 'Strom'); PERFORM pg_temp.abschlag('2026-10-08', 'Wasser'); PERFORM pg_temp.abschlag('2026-10-09', 'Abwasser');
        p := pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-14', 3000, VARIADIC v_ab || pg_temp.sw('2026-10-09', -80, 'Abschlag', 'Abwas')
                 || pg_temp.sw('2026-10-12', 80, 'Rueckgabe') || pg_temp.sw('2026-10-13', 80, 'Rueckgabe')));
        PERFORM pg_temp.soll('R11 zwei von drei', pg_temp.hinweise(p), 'unclear Abwasser, Strom, Wasser, unclear Abwasser, Strom, Wasser');
        RAISE EXCEPTION USING ERRCODE = 'ZZ001';
    EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
    RAISE NOTICE 'PASS [R11]';
END $$;

-- R12: ohne Abbuchung auf dem Auszug zaehlt nur eine stornierte Buchung, mit ihrem Betrag und Tag
DO $$
DECLARE p jsonb; x record; v_guthaben jsonb := pg_temp.sw('2026-10-20', 80, 'Guthaben Strom');
BEGIN
    FOR x IN SELECT * FROM (VALUES
        ('anderer Betrag als geplant', '2026-10-05', 85), ('vor dem Termin abgebucht', '2026-10-04', 80)) AS t(name, ab, betrag) LOOP
        BEGIN
            PERFORM pg_temp.aufbau(); PERFORM pg_temp.abschlag('2026-10-05', 'Strom');
            PERFORM pg_temp.heute(x.ab);
            PERFORM pg_temp.buchen(pg_temp.auszug('2026-10-01', x.ab, 3000, pg_temp.sw(x.ab, -x.betrag, 'Abschlag', 'Strom')));
            PERFORM pg_temp.soll('R12 gebucht, ' || x.name, pg_temp.gebucht(), 'Strom');
            PERFORM pg_temp.storno_rate(); PERFORM pg_temp.heute('2026-10-15');
            p := pg_temp.buchen(pg_temp.auszug((x.ab::date + 1)::text, '2026-10-09', 3000 - x.betrag, pg_temp.sw('2026-10-08', x.betrag, 'Rueckgabe', 'Strom')));
            PERFORM pg_temp.soll('R12 ' || x.name, pg_temp.hinweise(p), 'reopened Strom');
            PERFORM pg_temp.soll('R12 Stand, ' || x.name, pg_temp.stand(), '3000.00 / 0 / 2026-10-05,2026-10-10 / -');
            RAISE EXCEPTION USING ERRCODE = 'ZZ001';
        EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
    END LOOP;
    -- der Termin ist offen, weil die Zahlung schon zurueckkam: ein Guthaben desselben Empfaengers ist keine zweite Rueckgabe
    BEGIN
        PERFORM pg_temp.aufbau(); PERFORM pg_temp.abschlag('2026-10-08', 'Strom'); PERFORM pg_temp.heute('2026-10-15');
        p := pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-14', 3000, pg_temp.sw('2026-10-08', -80, 'Abschlag', 'Strom'), pg_temp.sw('2026-10-12', 80, 'Rueckgabe', 'Strom')));
        PERFORM pg_temp.soll('R12 erste Rueckgabe', pg_temp.hinweise(p), 'open Strom');
        PERFORM pg_temp.heute('2026-10-22');
        p := finance.fn_statement_prepare(pg_temp.auszug('2026-10-15', '2026-10-21', 3000, v_guthaben));
        PERFORM pg_temp.soll('R12 Guthaben, nie storniert', concat_ws('/', COALESCE(pg_temp.hinweise(p), '-'), p->>'unmatched_in'), '-/80.00');
        RAISE EXCEPTION USING ERRCODE = 'ZZ001';
    EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
    -- dasselbe nach dem Storno: die eine stornierte Buchung ist mit der ersten Rueckgabe erledigt
    BEGIN
        PERFORM pg_temp.aufbau(); PERFORM pg_temp.abschlag('2026-10-08', 'Strom'); PERFORM pg_temp.heute('2026-10-09');
        PERFORM pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-08', 3000, pg_temp.sw('2026-10-08', -80, 'Abschlag', 'Strom')));
        PERFORM pg_temp.storno_rate(); PERFORM pg_temp.heute('2026-10-15');
        p := pg_temp.buchen(pg_temp.auszug('2026-10-09', '2026-10-14', 2920, pg_temp.sw('2026-10-12', 80, 'Rueckgabe', 'Strom')));
        PERFORM pg_temp.soll('R12 Rueckgabe nach Storno', pg_temp.hinweise(p), 'reopened Strom');
        PERFORM pg_temp.heute('2026-10-22');
        p := finance.fn_statement_prepare(pg_temp.auszug('2026-10-15', '2026-10-21', 3000, v_guthaben));
        PERFORM pg_temp.soll('R12 Guthaben nach Storno', concat_ws('/', COALESCE(pg_temp.hinweise(p), '-'), p->>'unmatched_in'), '-/80.00');
        RAISE EXCEPTION USING ERRCODE = 'ZZ001';
    EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
    -- ein Guthaben in anderer Hoehe als die stornierte Buchung
    BEGIN
        PERFORM pg_temp.aufbau(); PERFORM pg_temp.abschlag('2026-10-08', 'Strom'); PERFORM pg_temp.heute('2026-10-09');
        PERFORM pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-08', 3000, pg_temp.sw('2026-10-08', -80, 'Abschlag', 'Strom')));
        PERFORM pg_temp.storno_rate(); PERFORM pg_temp.heute('2026-10-15');
        p := finance.fn_statement_prepare(pg_temp.auszug('2026-10-09', '2026-10-14', 2920, pg_temp.sw('2026-10-12', 50, 'Guthaben Strom')));
        PERFORM pg_temp.soll('R12 anderer Betrag', concat_ws('/', COALESCE(pg_temp.hinweise(p), '-'), p->>'unmatched_in'), '-/50.00');
        RAISE EXCEPTION USING ERRCODE = 'ZZ001';
    EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
    -- im Zeitraum dieses Auszugs per Knopf gebucht und storniert: der Auszug zeigt keine Abbuchung, also gab es keine
    BEGIN
        PERFORM pg_temp.aufbau(); PERFORM pg_temp.abschlag('2026-10-08', 'Strom'); PERFORM pg_temp.heute('2026-10-08');
        p := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', (SELECT id FROM finance.recurring_payments WHERE name = 'Strom'),
                 'due_date', '2026-10-08', 'transaction_date', '2026-10-08'));
        PERFORM pg_temp.soll('R12 Knopf', p->>'ok', 'true');
        PERFORM pg_temp.storno_rate(); PERFORM pg_temp.heute('2026-10-15');
        p := finance.fn_statement_prepare(pg_temp.auszug('2026-10-01', '2026-10-14', 3000, pg_temp.sw('2026-10-12', 80, 'Guthaben Strom')));
        PERFORM pg_temp.soll('R12 nie abgebucht', concat_ws('/', COALESCE(pg_temp.hinweise(p), '-'), p->>'unmatched_in'), '-/80.00');
        RAISE EXCEPTION USING ERRCODE = 'ZZ001';
    EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
    RAISE NOTICE 'PASS [R12]';
END $$;

-- R13: zwei Termine desselben Dauerauftrags: der letzte vor der Rueckgabe, nicht unklar
DO $$
DECLARE p jsonb; r jsonb;
BEGIN
    BEGIN
        PERFORM pg_temp.aufbau(); PERFORM pg_temp.heute('2026-10-15');
        r := finance.fn_create_recurring_payment(jsonb_build_object('name', 'Kursgebuehr', 'account_id', pg_temp.konto(), 'direction', 'expense', 'amount', '80',
                 'schedule_unit', 'week', 'first_payment_date', '2026-10-01', 'counterparty_iban', 'DE52000000000000000003'));
        PERFORM pg_temp.soll('R13 SETUP', r->>'ok', 'true');
        p := pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-14', 3000, pg_temp.sw('2026-10-01', -80, 'Kurs'), pg_temp.sw('2026-10-08', -80, 'Kurs'),
                 pg_temp.sw('2026-10-12', 80, 'Rueckgabe')));
        PERFORM pg_temp.soll('R13 Hinweis', pg_temp.hinweise(p), 'open Kursgebuehr');
        PERFORM pg_temp.soll('R13 offen', p->'returned'->0->>'due_date', '2026-10-08');
        RAISE EXCEPTION USING ERRCODE = 'ZZ001';
    EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
    RAISE NOTICE 'PASS [R13]';
END $$;
-- R14: der Rat der Karte, wenn eine zweite gleich hohe Zahlung gebucht bleibt: nach dem Storno gilt die stornierte, nie die andere. Auch
-- ohne Angabe der Bank: das Storno ist dann die Antwort des Nutzers.
DO $$
DECLARE p jsonb; st jsonb; x record;
BEGIN
    FOR x IN SELECT * FROM (VALUES
        ('Mandat', 'Rueckgabe', 'Strom', 'earlier Strom'), ('Name', 'Rueckgabe Strom', NULL, 'unclear_booked Strom, Wasser'), ('nichts', 'Rueckgabe', NULL, 'unclear_booked Strom, Wasser')) AS t(name, purp, mandat, erst) LOOP
        BEGIN
            PERFORM pg_temp.aufbau(); PERFORM pg_temp.abschlag('2026-10-05', 'Strom'); PERFORM pg_temp.abschlag('2026-10-08', 'Wasser');
            PERFORM pg_temp.heute('2026-10-10');
            PERFORM pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-09', 3000, pg_temp.sw('2026-10-05', -80, 'Abschlag', 'Strom'), pg_temp.sw('2026-10-08', -80, 'Abschlag', 'Wasse')));
            PERFORM pg_temp.heute('2026-10-15');
            st := pg_temp.auszug('2026-10-10', '2026-10-14', 2840, pg_temp.sw('2026-10-12', 80, x.purp, x.mandat));
            PERFORM pg_temp.soll('R14 vor dem Storno, ' || x.name, pg_temp.hinweise(finance.fn_statement_prepare(st)), x.erst);
            p := finance.fn_void_transaction(jsonb_build_object('transaction_id', (SELECT t.id FROM finance.transactions t
                     JOIN finance.recurring_payments rp ON rp.id = t.recurring_payment_id WHERE rp.name = 'Strom')));
            PERFORM pg_temp.soll('R14 Storno', p->>'ok', 'true');
            p := pg_temp.buchen(st);
            PERFORM pg_temp.soll('R14 nach dem Storno, ' || x.name, pg_temp.hinweise(p), 'reopened Strom');
            PERFORM pg_temp.soll('R14 Stand, ' || x.name, concat_ws(' / ', pg_temp.gebucht(), finance.fn_get_balance(pg_temp.konto())::numeric(12,2)), 'Wasser / 2920.00');
            RAISE EXCEPTION USING ERRCODE = 'ZZ001';
        EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
    END LOOP;
    RAISE NOTICE 'PASS [R14]';
END $$;
-- R15: zwei gleich hohe Zahlungen an denselben Empfaenger, eine kam zurueck: die andere Abbuchung bleibt bei ihrer Zahlung, auch wenn der
-- Name der zurueckgegebenen den Empfaenger nennt. x.mandat: welche Zahlung ein gespeichertes Mandat hat; geteilt = beide buchen damit ab.
CREATE FUNCTION pg_temp.nur_mandat(namen text[]) RETURNS void LANGUAGE sql AS $$
    DELETE FROM finance.recurring_payment_keys k USING finance.recurring_payments rp
    WHERE rp.id = k.recurring_payment_id AND k.key_type = 'sepa_mandate' AND rp.name <> ALL (namen) $$;
DO $$
DECLARE p jsonb; x record; v_dreh boolean; a jsonb; b jsonb; c jsonb := pg_temp.sw('2026-10-12', 80, 'Rueckgabe Strom');
BEGIN
    FOREACH v_dreh IN ARRAY ARRAY[false, true] LOOP
        FOR x IN SELECT * FROM (VALUES
            ('beide Mandate', ARRAY['Stadtwerke Strom', 'Wasser'], 'Stadt', 'Wasse'), ('kein Mandat', '{}'::text[], NULL, NULL),
            ('nur Strom', ARRAY['Stadtwerke Strom'], 'Stadt', 'Wasse'), ('nur Wasser', ARRAY['Wasser'], 'Stadt', 'Wasse'),
            ('altes Mandat', ARRAY['Stadtwerke Strom'], 'Neu', NULL), ('geteilt', ARRAY['Stadtwerke Strom'], 'Stadt', 'Stadt')) AS t(name, mandat, ma, mb) LOOP
            BEGIN
                PERFORM pg_temp.aufbau(); PERFORM pg_temp.abschlag('2026-10-05', 'Stadtwerke Strom'); PERFORM pg_temp.abschlag('2026-10-08', 'Wasser');
                PERFORM pg_temp.nur_mandat(x.mandat); PERFORM pg_temp.heute('2026-10-21');
                a := pg_temp.sw('2026-10-05', -80, 'Abschlag', x.ma); b := pg_temp.sw('2026-10-08', -80, 'Abschlag', x.mb);
                p := pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-20', 3000, VARIADIC CASE WHEN v_dreh THEN ARRAY[c, b, a] ELSE ARRAY[a, b, c] END));
                PERFORM pg_temp.soll('R15 ' || x.name || ' gedreht ' || v_dreh, concat_ws(' / ', pg_temp.hinweise(p), pg_temp.gebucht()), 'open Stadtwerke Strom / Wasser');
                PERFORM pg_temp.soll('R15 fehlend, ' || x.name || ' gedreht ' || v_dreh, (SELECT string_agg(e->>'name', ', ') FROM jsonb_array_elements(p->'missing') e), 'Kreditrate Kuechenkredit');
                RAISE EXCEPTION USING ERRCODE = 'ZZ001';
            EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
        END LOOP;
    END LOOP;
    RAISE NOTICE 'PASS [R15]';
END $$;

-- R16: eine einzelne Abbuchung, zwei gleich hohe offene Zahlungen (05. und 08.) an denselben Empfaenger. Ein Mandat entscheidet, auch gegen
-- Tag und Name, solange es nur auf eine Zahlung zeigt: nennt die Zeile die andere und kennt diese kein eigenes, ist es wohl geteilt.
DO $$
DECLARE p jsonb; x record;
BEGIN
    FOR x IN SELECT * FROM (VALUES
        ('Mandat gegen Tag', 'Strom', 'Wasser', '{Strom,Wasser}'::text[], '2026-10-08', 'Abschlag', 'Strom', 'Strom'),
        ('Mandat gegen Tag, nur eines gespeichert', 'Strom', 'Wasser', '{Strom}', '2026-10-08', 'Abschlag', 'Strom', 'Strom'),
        ('Mandat gegen Name', 'Strom', 'Abschlag Wasser', '{Strom,Abschlag Wasser}', '2026-10-08', 'Abschlag', 'Strom', 'Strom'),
        ('geteiltes Mandat, Zeile nennt die andere', 'Strom', 'Wasser', '{Strom}', '2026-10-08', 'Abschlag Wasser', 'Strom', 'Wasser'),
        ('geteiltes Mandat, Zeile nennt beide', 'Strom', 'Wasser', '{Strom}', '2026-10-08', 'Strom und Wasser', 'Strom', 'Strom'),
        ('Steuer teilt das Mandat', 'Steuervorauszahlung', 'Steuernachzahlung', '{Steuervorauszahlung}', '2026-10-08', 'Abschlag', 'Steue', 'Steuernachzahlung'),
        ('unbekanntes Mandat', 'Strom', 'Wasser', '{Strom}', '2026-10-05', 'Abschlag', 'Neu', 'Strom'),
        ('Name gegen Tag', 'Strom', 'Wasser', '{}', '2026-10-08', 'Abschlag Strom', NULL, 'Strom'),
        ('Name des Empfaengers', 'Stadtwerke Strom', 'Wasser', '{}', '2026-10-08', 'Abschlag', NULL, 'Wasser')) AS t(name, a, b, mandat, tag, purp, m, soll) LOOP
        BEGIN
            PERFORM pg_temp.aufbau(); PERFORM pg_temp.abschlag('2026-10-05', x.a); PERFORM pg_temp.abschlag('2026-10-08', x.b);
            PERFORM pg_temp.nur_mandat(x.mandat); PERFORM pg_temp.heute('2026-10-13');
            p := pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-12', 3000, pg_temp.sw(x.tag, -80, x.purp, x.m)));
            PERFORM pg_temp.soll('R16 ' || x.name, pg_temp.gebucht(), x.soll);
            RAISE EXCEPTION USING ERRCODE = 'ZZ001';
        EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
    END LOOP;
    RAISE NOTICE 'PASS [R16]';
END $$;

-- R17: beide storniert, aber nur eine kam zurueck: keine ist mehr gebucht, der Hinweis darf sie nicht bezahlt nennen
DO $$
DECLARE p jsonb; t int;
BEGIN
    BEGIN
        PERFORM pg_temp.aufbau(); PERFORM pg_temp.abschlag('2026-10-05', 'Strom'); PERFORM pg_temp.abschlag('2026-10-08', 'Wasser'); PERFORM pg_temp.heute('2026-10-10');
        PERFORM pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-09', 3000, pg_temp.sw('2026-10-05', -80, 'Abschlag', 'Strom'), pg_temp.sw('2026-10-08', -80, 'Abschlag', 'Wasse')));
        FOR t IN SELECT id FROM finance.transactions WHERE recurring_payment_id IS NOT NULL LOOP
            p := finance.fn_void_transaction(jsonb_build_object('transaction_id', t));
            PERFORM pg_temp.soll('R17 Storno', p->>'ok', 'true');
        END LOOP;
        PERFORM pg_temp.heute('2026-10-25');
        p := pg_temp.buchen(pg_temp.auszug('2026-10-10', '2026-10-24', 2840, pg_temp.sw('2026-10-12', 80, 'Rueckgabe')));
        PERFORM pg_temp.soll('R17 Hinweis', pg_temp.hinweise(p), 'unclear_voided Strom, Wasser');
        PERFORM pg_temp.soll('R17 Stand', concat_ws(' / ', pg_temp.gebucht(), finance.fn_get_balance(pg_temp.konto())::numeric(12,2)), '2920.00');
        RAISE EXCEPTION USING ERRCODE = 'ZZ001';
    EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
    RAISE NOTICE 'PASS [R17]';
END $$;
-- R18: ein Mandat wird nur gelernt, wenn es sicher zu dieser Zahlung gehoert. Entscheidet unter gleich guten nur der Tag oder die
-- Reihenfolge der Zeilen, bliebe eine Verwechslung sonst fuer immer.
DO $$
DECLARE p jsonb; x record; v_iban boolean;
BEGIN
    FOREACH v_iban IN ARRAY ARRAY[true, false] LOOP
        FOR x IN SELECT * FROM (VALUES
            ('nur der Tag', 'Strom', 'Abschlag', 'Abschlag', NULL),
            ('Zeile nennt beide', 'Strom', 'Strom und Wasser', 'Strom und Wasser', NULL),
            ('Name des Empfaengers', 'Stadtwerke Strom', 'Abschlag', 'Abschlag', NULL),
            ('Name', 'Strom', 'Abschlag Wasser', 'Abschlag Strom', 'Strom>MS, Wasser>MW')) AS t(name, a, w, s, soll) LOOP
            BEGIN
                PERFORM pg_temp.aufbau(); PERFORM pg_temp.abschlag('2026-10-03', x.a); PERFORM pg_temp.abschlag('2026-10-05', 'Wasser');
                PERFORM pg_temp.nur_mandat('{}');
                IF NOT v_iban THEN DELETE FROM finance.recurring_payment_keys; END IF;
                PERFORM pg_temp.heute('2026-10-10');
                p := pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-09', 3000, pg_temp.sw('2026-10-05', -80, x.w, 'MW'), pg_temp.sw('2026-10-05', -80, x.s, 'MS')));
                PERFORM pg_temp.soll('R18 gebucht, ' || x.name, pg_temp.gebucht(), x.a || ', Wasser');
                PERFORM pg_temp.soll('R18 gelernt, ' || x.name || ' IBAN bekannt ' || v_iban,
                    (SELECT string_agg(rp.name || '>' || split_part(k.key_value, '|', 2), ', ' ORDER BY rp.name) FROM finance.recurring_payment_keys k
                     JOIN finance.recurring_payments rp ON rp.id = k.recurring_payment_id WHERE k.key_type = 'sepa_mandate'), x.soll);
                RAISE EXCEPTION USING ERRCODE = 'ZZ001';
            EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
        END LOOP;
    END LOOP;
    RAISE NOTICE 'PASS [R18]';
END $$;

-- R19: ein Zahlungsdienst zieht fuer verschiedene Empfaenger von derselben IBAN ein: dann unterscheidet der Name des Empfaengers doch
DO $$
DECLARE p jsonb; v_dreh boolean; a jsonb; b jsonb;
BEGIN
    FOREACH v_dreh IN ARRAY ARRAY[false, true] LOOP
        BEGIN
            PERFORM pg_temp.aufbau(); PERFORM pg_temp.abschlag('2026-10-03', 'Musterfilm'); PERFORM pg_temp.abschlag('2026-10-05', 'Mustermusik');
            PERFORM pg_temp.nur_mandat('{}'); PERFORM pg_temp.heute('2026-10-10');
            a := pg_temp.z('2026-10-05', -80, 'Abo', 'Musterfilm', 'DE52000000000000000003'); b := pg_temp.z('2026-10-04', -80, 'Abo', 'Mustermusik', 'DE52000000000000000003');
            p := pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-09', 3000, VARIADIC CASE WHEN v_dreh THEN ARRAY[b, a] ELSE ARRAY[a, b] END));
            PERFORM pg_temp.soll('R19 gedreht ' || v_dreh, (SELECT string_agg(rp.name || ' ' || t.transaction_date, ', ' ORDER BY rp.name) FROM finance.transactions t
                JOIN finance.recurring_payments rp ON rp.id = t.recurring_payment_id), 'Musterfilm 2026-10-05, Mustermusik 2026-10-04');
            RAISE EXCEPTION USING ERRCODE = 'ZZ001';
        EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
    END LOOP;
    RAISE NOTICE 'PASS [R19]';
END $$;
-- R20: gebuchte Zahlungen, deren Banktext niemand mehr kennt: der Name der gemeinsamen Bank oder ein halbes Wort waehlt keine aus
DO $$
DECLARE p jsonb; x record;
BEGIN
    FOR x IN SELECT * FROM (VALUES
        ('gemeinsame Bank', '{Autokredit,Musterbank Kueche}'::text[], pg_temp.z('2026-10-12', 80, 'Ruecklastschrift 4711', 'Musterbank', NULL), 'unclear_booked Autokredit, Musterbank Kueche'),
        ('fremde Gutschrift', '{Auto}', pg_temp.z('2026-10-12', 80, 'Automatische Gutschrift', 'Fremder Laden', NULL), NULL)) AS t(name, namen, zeile, soll) LOOP
        BEGIN
            PERFORM pg_temp.aufbau();
            PERFORM pg_temp.abschlag('2026-10-05', n) FROM unnest(x.namen) n;
            PERFORM pg_temp.heute('2026-10-10');
            PERFORM pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-09', 3000, VARIADIC ARRAY(SELECT pg_temp.sw('2026-10-05', -80, 'Abschlag', left(n, 5)) FROM unnest(x.namen) n)));
            DELETE FROM finance.recurring_payment_keys; PERFORM pg_temp.heute('2026-10-15');
            p := finance.fn_statement_prepare(pg_temp.auszug('2026-10-10', '2026-10-14', 3000 - 80 * cardinality(x.namen), x.zeile));
            PERFORM pg_temp.soll('R20 ' || x.name, pg_temp.hinweise(p), x.soll);
            RAISE EXCEPTION USING ERRCODE = 'ZZ001';
        EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
    END LOOP;
    RAISE NOTICE 'PASS [R20]';
END $$;

-- R21: der Rat der Karte bis zum Ende. Storno und neues Einlesen hilft nur bei Zahlungen, die vor diesem Auszug gebucht sind; genau die nennt
-- die Karte dafuer (moeglich). Ohne Storno bleiben alle bezahlt. einmalig = von Hand gebucht, ohne Dauerauftrag.
DO $$
DECLARE p jsonb; r jsonb; st jsonb; x record;
BEGIN
    FOR x IN SELECT * FROM (VALUES
        ('eine gebucht, eine auf dem Auszug', false, 'Wasser', 'Strom', NULL, 'unclear_booked Strom, Wasser', 'Strom', 'Strom, Wasser'),
        ('die gebuchte war es', false, 'Wasser', 'Strom', 'Strom', 'unclear_booked Strom, Wasser', 'Strom', 'Wasser'),
        ('eine per Knopf gebucht, auf dem Auszug', false, 'Knopf', 'Strom', NULL, 'unclear_booked Strom, Wasser', 'Strom', 'Strom, Wasser'),
        ('beide auf dem Auszug', false, 'beide', NULL, NULL, 'unclear Strom, Wasser', NULL, 'Strom, Wasser'),
        ('einmalig, nicht erkannt', true, NULL, 'Strom', NULL, 'unclear_booked Regal, Strom', 'Regal, Strom', 'Strom'),
        ('der Dauerauftrag war es', true, NULL, 'Strom', 'Strom', 'unclear_booked Regal, Strom', 'Regal, Strom', NULL),
        ('die einmalige war es', true, NULL, 'Strom', 'Regal', 'unclear_booked Regal, Strom', 'Regal, Strom', 'Strom'))
        AS t(name, einmalig, zeile, gebucht, storno, erst, moeglich, danach) LOOP
        BEGIN
            PERFORM pg_temp.aufbau(); PERFORM pg_temp.abschlag('2026-10-05', 'Strom');
            IF NOT x.einmalig THEN PERFORM pg_temp.abschlag('2026-10-08', 'Wasser'); END IF;
            IF x.gebucht IS NOT NULL THEN
                PERFORM pg_temp.heute('2026-10-07');
                IF x.einmalig THEN
                    r := finance.fn_book_transaction(jsonb_build_object('account_id', pg_temp.konto(), 'amount', '80', 'direction', 'outflow', 'category', 'other', 'description', 'Regal', 'transaction_date', '2026-10-04'));
                    PERFORM pg_temp.soll('R21 SETUP', r->>'ok', 'true');
                END IF;
                PERFORM pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-06', 3000, VARIADIC ARRAY[pg_temp.sw('2026-10-05', -80, 'Abschlag', 'Strom')]
                    || CASE WHEN x.einmalig THEN ARRAY[pg_temp.z('2026-10-04', -80, 'Regal', 'Musterladen', NULL)] ELSE '{}' END));
            END IF;
            IF x.zeile = 'Knopf' THEN
                PERFORM pg_temp.heute('2026-10-08');
                r := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', (SELECT id FROM finance.recurring_payments WHERE name = 'Wasser'),
                         'due_date', '2026-10-08', 'transaction_date', '2026-10-08'));
                PERFORM pg_temp.soll('R21 Knopf', r->>'ok', 'true');
            END IF;
            PERFORM pg_temp.heute('2026-10-15');
            st := CASE WHEN x.zeile = 'beide' THEN pg_temp.auszug('2026-10-01', '2026-10-14', 3000, pg_temp.sw('2026-10-05', -80, 'Abschlag', 'Strom'), pg_temp.sw('2026-10-08', -80, 'Abschlag', 'Wasse'), pg_temp.sw('2026-10-12', 80, 'Rueckgabe'))
                       WHEN x.einmalig THEN pg_temp.auszug('2026-10-07', '2026-10-14', 2840, pg_temp.sw('2026-10-12', 80, 'Rueckgabe'))
                       ELSE pg_temp.auszug('2026-10-07', '2026-10-14', 2920, pg_temp.sw('2026-10-08', -80, 'Abschlag', 'Wasse'), pg_temp.sw('2026-10-12', 80, 'Rueckgabe')) END;
            p := finance.fn_statement_prepare(st);
            PERFORM pg_temp.soll('R21 ' || x.name, pg_temp.hinweise(p), x.erst);
            PERFORM pg_temp.soll('R21 moeglich, ' || x.name, (SELECT e->'params'->>'booked' FROM jsonb_array_elements(p->'card_lines') e
                                                              WHERE starts_with(e->>'value', 'finance.note.statement_returned_')), x.moeglich);
            IF x.storno IS NOT NULL THEN
                r := finance.fn_void_transaction(jsonb_build_object('transaction_id', (SELECT t.id FROM finance.transactions t LEFT JOIN finance.recurring_payments rp ON rp.id = t.recurring_payment_id
                         WHERE t.account_id = pg_temp.konto() AND x.storno IN (rp.name, t.description) AND t.amount = -80)));
                PERFORM pg_temp.soll('R21 Storno, ' || x.name, r->>'ok', 'true');
            END IF;
            p := pg_temp.buchen(st);
            PERFORM pg_temp.soll('R21 danach, ' || x.name, pg_temp.hinweise(p), CASE WHEN x.storno IS NULL THEN x.erst WHEN x.storno = 'Strom' THEN 'reopened Strom' END);
            PERFORM pg_temp.soll('R21 gebucht, ' || x.name, pg_temp.gebucht(), x.danach);
            PERFORM pg_temp.soll('R21 Kontostand, ' || x.name, finance.fn_get_balance(pg_temp.konto())::numeric(12,2)::text, (st->>'closing_balance')::numeric(12,2)::text);
            PERFORM pg_temp.soll('R21 kein ungeklaerter Rest, ' || x.name, p->>'rest_unexplained', '0.00');
            RAISE EXCEPTION USING ERRCODE = 'ZZ001';
        EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
    END LOOP;
    RAISE NOTICE 'PASS [R21]';
END $$;

-- R22: die Nachholung kommt spaeter und mit Gebuehr. Von selbst bleibt der Termin offen; ordnet der Nutzer sie ueber "Anpassen" zu, ist er
-- bezahlt, auch wenn alles auf demselben Auszug steht.
DO $$
DECLARE r jsonb; f record; st jsonb;
BEGIN
    FOR f IN SELECT * FROM (VALUES (NULL, '891.50 / -258.50 / 2026-10-10'), ('Hausgeld | 2026-11-08 = 258.50', '891.50 / 0.00 / -'),
                                    ('Hausgeld | 2026-10-27 = 258.50', '1141.50 / 0.00 / -')) AS t(korr, soll) LOOP
        BEGIN
            PERFORM pg_temp.heute('2026-10-01');
            r := finance.fn_create_account('{"name":"Haushalt","account_type":"cash","currency":"EUR","opening_balance":"1400","opening_balance_date":"2026-09-30"}');
            r := finance.fn_create_recurring_payment(jsonb_build_object('name', 'Hausgeld', 'account_id', pg_temp.konto(), 'direction', 'expense', 'amount', '250',
                     'schedule_unit', 'month', 'first_payment_date', '2026-10-10', 'counterparty_iban', 'DE79000000000000000002'));
            IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP: %', r; END IF;
            PERFORM pg_temp.heute('2026-11-03');
            IF f.korr LIKE '%2026-10-27%' THEN
                st := pg_temp.auszug('2026-10-01', '2026-10-31', 1400, pg_temp.z('2026-10-10', -250, 'Hausgeld'), pg_temp.z('2026-10-13', 250, 'RUECKLASTSCHRIFT Hausgeld'),
                          pg_temp.z('2026-10-27', -258.5, 'Hausgeld zzgl. Gebuehr'));
            ELSE
                PERFORM pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-31', 1400, pg_temp.z('2026-10-10', -250, 'Hausgeld'), pg_temp.z('2026-10-13', 250, 'RUECKLASTSCHRIFT Hausgeld')));
                PERFORM pg_temp.heute('2026-12-02');
                st := pg_temp.auszug('2026-11-01', '2026-11-30', 1400, pg_temp.z('2026-11-08', -258.5, 'Hausgeld zzgl. Gebuehr'), pg_temp.z('2026-11-10', -250, 'Hausgeld'));
            END IF;
            r := pg_temp.buchen(jsonb_strip_nulls(st || jsonb_build_object('payment_corrections', f.korr)));
            PERFORM pg_temp.soll('R22 ' || COALESCE(f.korr, 'von selbst'), finance.fn_get_balance(pg_temp.konto())::numeric(12,2) || ' / ' || (r->>'lump') || ' / '
                || COALESCE((SELECT string_agg(due_date::text, ',') FROM finance.fn_recurring_due_open('2026-10-01', core.fn_today())), '-'), f.soll);
            RAISE EXCEPTION USING ERRCODE = 'ZZ001';
        EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
    END LOOP;
    RAISE NOTICE 'PASS [R22]';
END $$;

-- R-Vorschau: die offene, zurueckgekommene Rate liegt vor dem bestaetigten Stand; die Reihe zieht sie heute ab, einmal, solange sie offen ist
CREATE FUNCTION pg_temp.reihe(bis text) RETURNS text LANGUAGE sql AS $$
    SELECT string_agg(p.day || ' ' || p.planned_out::numeric(12,2), ', ' ORDER BY p.day) FILTER (WHERE p.planned_out <> 0) || ' = '
           || (array_agg(p.bal::numeric(12,2) ORDER BY p.day DESC))[1]
    FROM finance.fn_account_projection(pg_temp.konto(), (SELECT last_reconciled_at + 1 FROM finance.accounts WHERE id = pg_temp.konto()), bis::date, 0) p $$;
DO $$
BEGIN
    BEGIN
        PERFORM pg_temp.aufbau(); PERFORM pg_temp.heute('2026-11-03');
        PERFORM pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-31', 3000, pg_temp.z('2026-10-10', -250, 'Rate Kuechenkredit'), pg_temp.z('2026-10-13', 250, 'RUECKLASTSCHRIFT Rate Kuechenkredit')));
        PERFORM pg_temp.soll('Vorschau offen', pg_temp.reihe('2026-11-15'), '2026-11-03 -250.00, 2026-11-10 -250.00 = 2500.00');
        -- Einzelzeilen = Reihe; ein Zeitraum ohne heute nennt sie nicht (der Gehaltstag wird allein abgefragt)
        PERFORM pg_temp.soll('Vorschau Zeilen', (SELECT string_agg(f.due_date || ' ' || f.amount::numeric(12,2), ', ' ORDER BY f.due_date)
                                                  FROM finance.fn_account_planned_flows(pg_temp.konto(), '2026-11-01', '2026-11-15') f), '2026-11-03 -250.00, 2026-11-10 -250.00');
        PERFORM pg_temp.soll('Vorschau nur spaeter', (SELECT string_agg(f.due_date::text, ',') FROM finance.fn_account_planned_flows(pg_temp.konto(), '2026-11-10', '2026-11-10') f), '2026-11-10');
        -- bis heute bestaetigt: der erste Tag der Reihe ist morgen
        PERFORM pg_temp.heute('2026-10-31');
        PERFORM pg_temp.soll('Vorschau ab morgen', pg_temp.reihe('2026-11-15'), '2026-11-01 -250.00, 2026-11-10 -250.00 = 2500.00');
        PERFORM pg_temp.heute('2026-11-03');
        PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', pg_temp.rate(), 'due_date', '2026-10-10', 'transaction_date', '2026-11-03'));
        PERFORM pg_temp.soll('Vorschau nachgeholt', pg_temp.reihe('2026-11-15'), '2026-11-10 -250.00 = 2500.00');
        RAISE EXCEPTION USING ERRCODE = 'ZZ001';
    EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
    BEGIN   -- nach der Frist (60 Tage ab der Rueckgabe) zaehlt sie nicht mehr
        PERFORM pg_temp.aufbau(); PERFORM pg_temp.heute('2026-11-03');
        PERFORM pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-31', 3000, pg_temp.z('2026-10-10', -250, 'Rate Kuechenkredit'), pg_temp.z('2026-10-13', 250, 'RUECKLASTSCHRIFT Rate Kuechenkredit')));
        PERFORM pg_temp.heute('2026-12-13');
        PERFORM pg_temp.soll('Vorschau nach der Frist', pg_temp.reihe('2026-12-15'), '2026-11-10 -250.00, 2026-12-10 -250.00 = 2500.00');
        RAISE EXCEPTION USING ERRCODE = 'ZZ001';
    EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
    BEGIN   -- fast getilgt: die offene Rate mindert die Restschuld auch fuer die spaeteren, zusammen geht nie mehr ab als die Schuld
        PERFORM pg_temp.aufbau(); PERFORM pg_temp.heute('2026-10-01');
        UPDATE finance.loans SET interest_rate = 0;
        PERFORM finance.fn_set_loan(jsonb_build_object('loan_id', (SELECT id FROM finance.loans WHERE name = 'Kuechenkredit'), 'monthly_annuity', '2400'));
        PERFORM pg_temp.heute('2026-11-03');
        PERFORM pg_temp.buchen(pg_temp.auszug('2026-10-01', '2026-10-31', 3000, pg_temp.z('2026-10-10', -2400, 'Rate Kuechenkredit'), pg_temp.z('2026-10-13', 2400, 'RUECKLASTSCHRIFT Rate Kuechenkredit')));
        PERFORM pg_temp.soll('Vorschau fast getilgt', pg_temp.reihe('2027-01-15'), '2026-11-03 -2400.00, 2026-11-10 -2400.00 = -1800.00');
        RAISE EXCEPTION USING ERRCODE = 'ZZ001';
    EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
    RAISE NOTICE 'PASS [Vorschau]';
END $$;

ROLLBACK;
