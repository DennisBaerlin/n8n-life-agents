-- tests/db/finance/test_prop_statement_redate_roundtrip.sql
-- Eigenschafts-Test: Der Monats-Check legt schon gebuchte Zahlungen und Beine, die unterwegs sind, auf ein anderes Datum
-- (fn_statement_redate); die Ruecknahme stellt es zurueck (fn_statement_redate_undo).
--   D1 zuruecknehmen(einlesen(x)) = x: jede Buchung (Konto, Betrag, Datum), beide Kontostaende und bestaetigten Staende
--   D2 dasselbe, wenn beide Konten eingelesen sind, in jeder Reihenfolge der Ruecknahmen
--   D0 fn_statement_redate direkt: die Beine unterwegs zaehlen am Monatsende nicht mehr, sonst aendert sich nichts; der Rueckweg = vorher
--   D3 ein Abgleich nach der Ruecknahme zaehlt das Geld nicht doppelt
--   D4 wanderte dabei ein Bein ueber den Stand, der seither auf einem anderen Konto bestaetigt wurde (Kreditrate), lehnt sie ab
-- Zufaellige Uebertraege und Dauerauftraege um das Monatsende x Tag der Bank je Konto x Reihenfolge. Werte erfunden.
BEGIN;
CREATE OR REPLACE FUNCTION core.fn_today(p_at timestamptz DEFAULT pg_catalog.now()) RETURNS date LANGUAGE sql STABLE AS $$
    SELECT COALESCE(NULLIF(current_setting('t_rd.today', true), '')::date,
                    (p_at AT TIME ZONE pg_catalog.current_setting('TimeZone'))::date) $$;

CREATE FUNCTION pg_temp.k(p_name text) RETURNS int LANGUAGE sql AS $$ SELECT id FROM finance.accounts WHERE name = p_name $$;
CREATE FUNCTION pg_temp.bild() RETURNS jsonb LANGUAGE sql AS $$
    SELECT jsonb_build_object(
        'tx', (SELECT jsonb_agg(jsonb_build_array(t.id, t.account_id, t.amount, t.transaction_date) ORDER BY t.id) FROM finance.transactions t),
        'konten', (SELECT jsonb_agg(jsonb_build_array(a.name, finance.fn_get_balance(a.id), a.last_reconciled_at, a.last_reconciled_balance) ORDER BY a.id) FROM finance.accounts a)) $$;
-- Auszug eines Kontos: p_zeilen [{d, amt}] sind alle Bewegungen der Bank auf diesem Konto
CREATE FUNCTION pg_temp.auszug(p_name text, p_start numeric, ps date, pe date, p_zeilen jsonb) RETURNS void LANGUAGE plpgsql AS $$
DECLARE st jsonb; r jsonb;
BEGIN
    st := jsonb_build_object('account_name', p_name, 'currency', 'EUR', 'period_start', ps, 'period_end', pe,
        'opening_balance', p_start + (SELECT COALESCE(sum((z->>'amt')::numeric), 0) FROM jsonb_array_elements(p_zeilen) z WHERE (z->>'d')::date < ps),
        'closing_balance', p_start + (SELECT COALESCE(sum((z->>'amt')::numeric), 0) FROM jsonb_array_elements(p_zeilen) z WHERE (z->>'d')::date <= pe),
        'lines', (SELECT COALESCE(jsonb_agg(jsonb_build_object('date', z->>'d', 'amount', (z->>'amt')::numeric, 'counterparty', 'Eigen',
                      'counterparty_iban', CASE p_name WHEN 'Haushalt' THEN 'DE09000000000000000001' ELSE 'DE89370400440532013000' END)), '[]')
                  FROM jsonb_array_elements(p_zeilen) z WHERE (z->>'d')::date BETWEEN ps AND pe));
    r := finance.fn_apply_bank_statement(st || jsonb_build_object('fingerprint', finance.fn_statement_prepare(st)->>'fingerprint'));
    IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Auszug %: % / %', p_name, st, r; END IF;
END $$;
CREATE FUNCTION pg_temp.aufbau() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    PERFORM set_config('t_rd.today', '2026-10-01', true);
    PERFORM finance.fn_create_account('{"name":"Haushalt","account_type":"cash","currency":"EUR","account_number":"DE89370400440532013000","opening_balance":"2000","opening_balance_date":"2026-09-30"}');
    PERFORM finance.fn_create_account('{"name":"Polster","account_type":"cash","currency":"EUR","account_number":"DE09000000000000000001","opening_balance":"4000","opening_balance_date":"2026-09-30"}');
END $$;
CREATE FUNCTION pg_temp.chat(p_betrag numeric, p_tag date) RETURNS void LANGUAGE plpgsql AS $$
DECLARE r jsonb := finance.fn_book_transfer(jsonb_build_object('from_account_id', pg_temp.k('Haushalt'), 'to_account_id', pg_temp.k('Polster'),
                       'amount', p_betrag, 'transaction_date', p_tag, 'from_account_name', 'Haushalt', 'to_account_name', 'Polster'));
BEGIN IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Uebertrag: %', r; END IF; END $$;

DO $$
DECLARE
    r jsonb; v_a jsonb; v_b jsonb; v_x0 jsonb; v_x1 jsonb; v_kredit int; v_vor numeric; v_amt numeric; v_tag date; v_namen text[]; v_name text;
    v_versch int := 0; v_doppelt int := 0;
BEGIN
    PERFORM setseed(0.3);
    FOR i IN 1..90 LOOP
        BEGIN
            PERFORM pg_temp.aufbau();
            v_a := '[]'; v_b := '[]';
            PERFORM set_config('t_rd.today', '2026-11-05', true);
            FOR n IN 1..1 + floor(random() * 3)::int LOOP
                v_amt := 100 * n + floor(random() * 90)::int;
                v_tag := DATE '2026-10-29' + floor(random() * 6)::int;
                IF n = 2 THEN
                    v_tag := (ARRAY[DATE '2026-10-28', '2026-10-31', '2026-11-01', '2026-11-02'])[1 + floor(random() * 4)::int];
                    r := finance.fn_create_recurring_transfer(jsonb_build_object('name', 'Umzug Polster', 'from_account_id', pg_temp.k('Haushalt'), 'to_account_id', pg_temp.k('Polster'),
                             'amount', v_amt, 'schedule_interval', '1', 'schedule_unit', 'month', 'schedule_day_of_month', CASE extract(day FROM v_tag)::int WHEN 31 THEN -1 ELSE extract(day FROM v_tag)::int END, 'first_payment_date', v_tag));
                    IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Dauerauftrag: %', r; END IF;
                    r := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r->'recurring_payment_id', 'due_date', v_tag, 'amount', v_amt, 'transaction_date', v_tag));
                    IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Dauerauftrag: %', r; END IF;
                ELSE
                    PERFORM pg_temp.chat(v_amt, v_tag);
                END IF;
                -- die Bank bucht bis zu 2 Tage davor oder danach ab, drueben bis zu 2 Tage spaeter
                v_tag := v_tag - 2 + floor(random() * 5)::int;
                v_a := v_a || jsonb_build_object('d', v_tag, 'amt', -v_amt);
                v_b := v_b || jsonb_build_object('d', v_tag + floor(random() * 3)::int, 'amt', v_amt);
            END LOOP;
            v_x0 := pg_temp.bild();
            SELECT jsonb_build_object('period_end', '2026-10-31', 'already_booked', '[]'::jsonb, 'moved_legs', COALESCE(jsonb_agg(jsonb_build_object('transaction_id', t.id)), '[]')),
                   COALESCE(sum(t.amount), 0) INTO r, v_amt
            FROM finance.transactions t WHERE t.account_id = pg_temp.k('Polster') AND t.category = 'transfer' AND t.transaction_date <= '2026-10-31';
            v_vor := finance.fn_get_balance_as_of(pg_temp.k('Polster'), '2026-10-31');
            r := finance.fn_statement_redate(pg_temp.k('Polster'), r);
            IF finance.fn_get_balance_as_of(pg_temp.k('Polster'), '2026-10-31') <> v_vor - v_amt OR pg_temp.bild()->'konten' IS DISTINCT FROM v_x0->'konten' THEN
                RAISE EXCEPTION 'FAIL D0 %: %', i, r; END IF;
            IF finance.fn_statement_redate_undo(pg_temp.k('Polster'), r, now()) IS NOT NULL OR pg_temp.bild() IS DISTINCT FROM v_x0 THEN RAISE EXCEPTION 'FAIL D0 % Rueckweg: %', i, r; END IF;
            -- ein oder beide Konten einlesen
            v_namen := CASE i % 4 WHEN 0 THEN ARRAY['Haushalt'] WHEN 1 THEN ARRAY['Polster'] WHEN 2 THEN ARRAY['Haushalt', 'Polster'] ELSE ARRAY['Polster', 'Haushalt'] END;
            FOREACH v_name IN ARRAY v_namen LOOP
                PERFORM pg_temp.auszug(v_name, CASE v_name WHEN 'Haushalt' THEN 2000 ELSE 4000 END, '2026-10-01', '2026-10-31', CASE v_name WHEN 'Haushalt' THEN v_a ELSE v_b END);
            END LOOP;
            v_x1 := pg_temp.bild();
            v_versch := v_versch + (SELECT count(*) FROM finance.bank_statements s, jsonb_array_elements(s.redated))::int;
            FOREACH v_name IN ARRAY CASE WHEN random() < 0.5 THEN v_namen ELSE ARRAY(SELECT x FROM unnest(v_namen) WITH ORDINALITY u(x, o) ORDER BY o DESC) END LOOP
                r := finance.fn_void_bank_statement(jsonb_build_object('account_id', pg_temp.k(v_name)));
                IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL D2 %: % in Reihe % abgelehnt: %', i, v_name, v_namen, r; END IF;
            END LOOP;
            IF pg_temp.bild() IS DISTINCT FROM v_x0 THEN
                RAISE EXCEPTION 'FAIL D1 % (eingelesen %, A % B %): % statt %, dazwischen %', i, v_namen, v_a, v_b, pg_temp.bild(), v_x0, v_x1; END IF;
            RAISE EXCEPTION USING ERRCODE = 'RS001', MESSAGE = 'rollback';
        EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
    END LOOP;
    IF v_versch < 60 THEN RAISE EXCEPTION 'FAIL zu wenig Faelle: % verschoben', v_versch; END IF;
    RAISE NOTICE 'PASS D1-D2 (% verschoben)', v_versch;

    -- D3: am 02.11. im Chat gebucht, die Bank bucht am 31.10. ab; und umgekehrt am 31.10. gebucht, die Bank erst am 02.11.
    FOREACH v_tag IN ARRAY ARRAY[DATE '2026-11-02', DATE '2026-10-31'] LOOP
        BEGIN
            PERFORM pg_temp.aufbau(); PERFORM set_config('t_rd.today', '2026-11-05', true);
            PERFORM pg_temp.chat(300, v_tag);
            v_a := jsonb_build_array(jsonb_build_object('d', CASE v_tag WHEN '2026-11-02' THEN '2026-10-31' ELSE '2026-11-02' END, 'amt', -300));
            PERFORM pg_temp.auszug('Haushalt', 2000, '2026-10-01', '2026-10-31', v_a);
            r := finance.fn_void_bank_statement(jsonb_build_object('account_id', pg_temp.k('Haushalt')));
            IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL D3 Ruecknahme: %', r; END IF;
            IF EXISTS (SELECT 1 FROM finance.transactions WHERE category = 'transfer' AND transaction_date <> v_tag) THEN RAISE EXCEPTION 'FAIL D3 altes Datum %', v_tag; END IF;
            PERFORM pg_temp.auszug('Haushalt', 2000, '2026-10-01', '2026-10-31', v_a);
            PERFORM set_config('t_rd.today', '2026-12-01', true);
            PERFORM pg_temp.auszug('Haushalt', 2000, '2026-11-01', '2026-11-30', v_a);
            IF finance.fn_get_balance(pg_temp.k('Haushalt')) <> 1700 OR finance.fn_get_balance(pg_temp.k('Polster')) <> 4300 THEN
                RAISE EXCEPTION 'FAIL D3 %: % / %', v_tag, finance.fn_get_balance(pg_temp.k('Haushalt')), finance.fn_get_balance(pg_temp.k('Polster')); END IF;
            v_doppelt := v_doppelt + 1;
            RAISE EXCEPTION USING ERRCODE = 'RS001', MESSAGE = 'rollback';
        EXCEPTION WHEN SQLSTATE 'RS001' THEN NULL; END;
    END LOOP;
    RAISE NOTICE 'PASS D3 (%)', v_doppelt;

    -- D4
    PERFORM pg_temp.aufbau();
    r := finance.fn_create_loan(jsonb_build_object('name', 'Kuechenkredit', 'lender', 'Musterbank', 'current_balance', '4800', 'interest_rate', '6',
             'monthly_annuity', '250', 'first_payment_date', '2026-11-02', 'schedule_day_of_month', '2', 'debit_account_id', pg_temp.k('Haushalt')));
    IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Kredit: %', r; END IF;
    PERFORM set_config('t_rd.today', '2026-11-05', true);
    r := finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', (SELECT id FROM finance.recurring_payments), 'due_date', '2026-11-02', 'transaction_date', '2026-11-02'));
    IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Rate: %', r; END IF;
    PERFORM pg_temp.auszug('Haushalt', 2000, '2026-10-01', '2026-10-31', '[{"d":"2026-10-31","amt":-250}]');
    SELECT loan_account_id INTO v_kredit FROM finance.loans;
    IF (SELECT array_agg(DISTINCT transaction_date) FROM finance.transactions WHERE recurring_payment_id IS NOT NULL OR account_id = v_kredit AND category <> 'disbursement') <> ARRAY[DATE '2026-10-31'] THEN
        RAISE EXCEPTION 'FAIL D4 Rate nicht verschoben: %', pg_temp.bild(); END IF;
    UPDATE finance.accounts SET last_reconciled_at = '2026-10-31', last_reconciled_balance = finance.fn_get_balance_as_of(id, '2026-10-31') WHERE id = v_kredit;
    v_x0 := pg_temp.bild();
    r := finance.fn_void_bank_statement(jsonb_build_object('account_id', pg_temp.k('Haushalt')));
    IF (r->>'ok')::boolean IS DISTINCT FROM false OR r->>'reason' NOT LIKE '%Kuechenkredit%' OR pg_temp.bild() IS DISTINCT FROM v_x0 THEN RAISE EXCEPTION 'FAIL D4 nicht abgelehnt: %', r; END IF;
    UPDATE finance.accounts SET last_reconciled_at = NULL, last_reconciled_balance = NULL WHERE id = v_kredit;
    r := finance.fn_void_bank_statement(jsonb_build_object('account_id', pg_temp.k('Haushalt')));
    IF (r->>'ok')::boolean IS DISTINCT FROM true OR EXISTS (SELECT 1 FROM finance.transactions WHERE transaction_date = '2026-10-31') THEN RAISE EXCEPTION 'FAIL D4 Ruecknahme: %', r; END IF;
    RAISE NOTICE 'PASS D4';
END $$;
ROLLBACK;
