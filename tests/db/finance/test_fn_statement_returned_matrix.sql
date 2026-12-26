-- ============================================================
-- test_fn_statement_returned_matrix -- Ruecklastschrift bei mehreren gleich hohen Zahlungen: Fallmenge statt Einzelfaelle
--   Je Fall ist bekannt, welche Zahlung zurueckkam (oder keine: fremde Gutschrift). Geprueft wird, dass fn_statement_returned nie eine
--   andere nennt und dass die richtige immer dabei ist, wenn es mehrere nennt. Achsen: zwei oder drei Zahlungen; gebucht, erst auf diesem
--   Auszug oder storniert; Dauerauftrag oder einmalig; IBAN bekannt oder nicht; was die Bank auf der Rueckgabe nennt (IBAN, Empfaenger,
--   Zweck, Mandat). Alle Faelle dauern Stunden, darum laeuft eine feste Auswahl. Werte erfunden.
-- ============================================================
BEGIN;
CREATE OR REPLACE FUNCTION core.fn_today(p_at timestamptz DEFAULT pg_catalog.now()) RETURNS date LANGUAGE sql STABLE AS $$ SELECT date '2026-10-15' $$;
CREATE TEMP TABLE c(id int, name text, cp text, iban text, purp text, rp int);
INSERT INTO c VALUES
    (1, 'Autokredit', 'Musterbank', 'DE79000000000000000002', 'Rate 4711'), (2, 'Musterbank Kueche', 'Musterbank', 'DE79000000000000000002', 'Rate 4712'),
    (3, 'Strom', 'Stadtwerke Musterstadt', 'DE52000000000000000003', 'Abschlag Strom'), (4, 'Stadtwerke Wasser', 'Stadtwerke Musterstadt', 'DE52000000000000000003', 'Abschlag 99'),
    (5, 'Kredit Moped', 'Musterbank', 'DE79000000000000000002', 'Vertrag 4713'), (6, 'Kueche', 'Musterbank', 'DE79000000000000000002', 'Kredit 4714'),
    (7, 'Auto', 'Musterschutz', 'DE09000000000000000001', 'Automatischer Einzug');
CREATE FUNCTION pg_temp.konto() RETURNS int LANGUAGE sql AS $$ SELECT id FROM finance.accounts WHERE name = 'Haushalt' $$;
DO $$
DECLARE x record; r jsonb;
BEGIN
    r := finance.fn_create_account('{"name":"Haushalt","account_type":"cash","currency":"EUR","account_number":"DE89370400440532013000","opening_balance":"3000","opening_balance_date":"2026-09-30"}');
    IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Konto: %', r; END IF;
    FOR x IN SELECT * FROM c LOOP
        r := finance.fn_create_recurring_payment(jsonb_build_object('name', x.name, 'account_id', pg_temp.konto(), 'direction', 'expense', 'amount', '80',
                 'schedule_unit', 'month', 'schedule_day_of_month', '5', 'first_payment_date', '2026-10-05'));
        IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP %: %', x.name, r; END IF;
        UPDATE c SET rp = (SELECT max(id) FROM finance.recurring_payments) WHERE id = x.id;
    END LOOP;
    DELETE FROM finance.recurring_payment_keys;
    UPDATE finance.recurring_payments SET status = 'paused';
    INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count, unmatched_out, unmatched_in)
    VALUES (pg_temp.konto(), '2026-10-01', '2026-10-06', 3000, 3000, 'EUR', 0, 0, 0, 0);
END $$;

-- ids[1] kam zurueck (0 = fremde Gutschrift). Zustand: geb = gebucht, sto = storniert, zeile = erst auf diesem Auszug; '+' = IBAN gespeichert;
-- 'e ' davor = einmalig, dort auch rest = nur als groessere Ausgabe eines frueheren Auszugs gemerkt.
-- mandat: '-' die Bank nennt keins; alle/erste/andere = bei wem es gespeichert ist; geteilt = die ersten beiden buchen mit demselben ab.
CREATE FUNCTION pg_temp.fall(ids int[], st text[], wi boolean, wcp text, wp boolean, mandat text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE a c; k c; s text; m text; l jsonb := '[]'; e jsonb; erg text; i int; z int; n text;
BEGIN
    SELECT * INTO a FROM c WHERE id = ids[1];
    BEGIN
        FOR i IN 1..cardinality(ids) LOOP
            CONTINUE WHEN ids[i] = 0;
            SELECT * INTO k FROM c WHERE id = ids[i];
            s := st[i]; m := 'M' || CASE WHEN mandat = 'geteilt' AND i = 2 THEN ids[1] ELSE k.id END;
            IF s NOT LIKE 'e %' THEN
                UPDATE finance.recurring_payments SET status = 'active' WHERE id = k.rp;
                IF s LIKE '%+' THEN
                    INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source) VALUES (k.rp, 'counterparty_iban', k.iban, 'user');
                END IF;
                IF mandat = 'alle' OR (mandat = 'erste' AND i = 1) OR (mandat = 'andere' AND i > 1) OR (mandat = 'geteilt' AND i = 2) THEN
                    INSERT INTO finance.recurring_payment_keys (recurring_payment_id, key_type, key_value, source) VALUES (k.rp, 'sepa_mandate', 'DE98ZZZ09999999999|' || m, 'user');
                END IF;
            END IF;
            IF s LIKE '%geb%' THEN
                INSERT INTO finance.transactions (account_id, transaction_date, amount, category, description, recurring_payment_id, recurring_due_date)
                VALUES (pg_temp.konto(), '2026-10-05', -80, 'other', k.name, CASE WHEN s NOT LIKE 'e %' THEN k.rp END, CASE WHEN s NOT LIKE 'e %' THEN date '2026-10-05' END);
            ELSIF s LIKE '%sto%' THEN
                INSERT INTO finance.transaction_audit (transaction_id, payload)
                VALUES (i, jsonb_build_object('account_id', pg_temp.konto(), 'amount', -80, 'transaction_date', '2026-10-05', 'description', k.name)
                           || CASE WHEN s LIKE 'e %' THEN '{}' ELSE jsonb_build_object('recurring_payment_id', k.rp, 'recurring_due_date', '2026-10-05') END);
            ELSIF s = 'e rest' THEN
                INSERT INTO finance.statement_expenses (statement_id, expense_date, payee, amount, is_oneoff)
                SELECT max(id), '2026-10-05', k.cp, -80, false FROM finance.bank_statements;
            ELSE
                l := l || (jsonb_build_object('date', '2026-10-08', 'amount', -80, 'counterparty', k.cp, 'counterparty_iban', CASE WHEN wi THEN k.iban END, 'purpose', k.purp)
                           || CASE WHEN mandat = '-' OR s LIKE 'e %' THEN '{}' ELSE jsonb_build_object('creditor_id', 'DE98ZZZ09999999999', 'mandate_ref', m) END);
                IF i = 1 THEN z := jsonb_array_length(l); END IF;
            END IF;
        END LOOP;
        l := l || (jsonb_build_object('date', '2026-10-12', 'amount', 80, 'counterparty', CASE wcp WHEN 'cp' THEN COALESCE(a.cp, 'Fremder Laden') END,
                       'counterparty_iban', CASE WHEN wi THEN COALESCE(a.iban, 'DE89370400440532013000') END,
                       'purpose', concat_ws(' ', 'Ruecklastschrift', CASE WHEN wcp = 'text' THEN COALESCE(a.cp, 'Fremder Laden') END,
                                            CASE WHEN wp THEN COALESCE(a.purp, 'Automatische Gutschrift') END))
                   || CASE WHEN mandat = '-' OR a.id IS NULL OR st[1] LIKE 'e %' THEN '{}' ELSE jsonb_build_object('creditor_id', 'DE98ZZZ09999999999', 'mandate_ref', 'M' || a.id) END);
        e := finance.fn_statement_returned(pg_temp.konto(), '2026-10-06', '2026-10-14', l);
        n := COALESCE(e->'returned'->0->>'name', e->'earlier'->0->>'name');
        erg := CASE WHEN n IS NULL AND e->'unclear' = '[]'::jsonb THEN 'nichts'
                    WHEN n IS NULL AND a.id IS NULL THEN 'unklar'
                    -- so heisst sie auf der Karte: Buchung, Empfaenger oder der Name, den fn_statement_match der Zeile gibt
                    WHEN n IS NULL THEN CASE WHEN string_to_array(e->'unclear'->0->>'names', ', ') && ARRAY[a.name, a.cp, (SELECT q->>'name'
                             FROM jsonb_array_elements(finance.fn_statement_match(pg_temp.konto(), '2026-10-06', '2026-10-14', l)->'matched') q WHERE (q->>'line_idx')::int = z)] THEN 'unklar' ELSE 'unklar ohne die richtige' END
                    -- mehrere Zeilen auf dem Auszug: es zaehlt die richtige Zeile, den Namen vergibt fn_statement_match
                    WHEN e->'returned'->0->>'line_idx' IS NOT NULL AND z IS NOT NULL THEN CASE WHEN (e->'returned'->0->>'line_idx')::int = z THEN 'richtig' ELSE 'FALSCH' END
                    WHEN n = a.name AND st[1] NOT LIKE 'e %' THEN 'richtig' ELSE 'FALSCH' END;
        RAISE EXCEPTION USING ERRCODE = 'ZZ001';
    EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
    RETURN erg;
END $$;

CREATE TEMP TABLE erg AS
SELECT v.*, pg_temp.fall(v.ids, v.st, v.wi, v.wcp, v.wp, v.mandat) AS e
FROM (SELECT CASE WHEN d.id = 0 THEN ARRAY[a.id, b.id] ELSE ARRAY[a.id, b.id, d.id] END AS ids, CASE WHEN d.id = 0 THEN ARRAY[s1, s2] ELSE ARRAY[s1, s2, s3] END AS st, wi, wcp, wp, mandat
      FROM (SELECT id FROM c UNION ALL SELECT 0) a, c b, (SELECT id FROM c UNION ALL SELECT 0) d,
           unnest(ARRAY['geb+', 'geb', 'zeile+', 'sto', 'e geb', 'e zeile', 'e rest', 'e sto']) s1, unnest(ARRAY['geb+', 'geb', 'zeile+', 'e geb', 'e zeile', 'e rest']) s2,
           unnest(ARRAY['geb+', 'geb', 'zeile+', 'e geb']) s3,
           unnest(ARRAY[TRUE, FALSE]) wi, unnest(ARRAY['cp', 'text', '-']) wcp, unnest(ARRAY[TRUE, FALSE]) wp, unnest(ARRAY['-', 'alle', 'erste', 'andere', 'geteilt']) mandat
      WHERE a.id <> b.id AND d.id NOT IN (a.id, b.id) AND (d.id > 0 OR s3 = 'geb') AND (a.id > 0 OR s1 = 'geb') AND NOT (s1 LIKE 'e %' AND s2 LIKE 'e %')
        AND (mandat <> 'geteilt' OR a.id > 0 AND s1 NOT LIKE 'e %' AND s2 NOT LIKE 'e %' AND (a.id IN (3, 4)) = (b.id IN (3, 4)) AND 7 NOT IN (a.id, b.id))) v
WHERE abs(hashtext(concat_ws('|', v.ids, v.st, v.wi, v.wcp, v.wp, v.mandat))) % (CASE WHEN cardinality(v.ids) = 3 THEN 3511 ELSE 89 END) = 0;

DO $$
DECLARE v text;
BEGIN
    SELECT string_agg(concat_ws(' ', e, ids::text, st::text, wi, wcp, wp, mandat), E'\n') INTO v FROM erg WHERE e IS NULL OR e IN ('FALSCH', 'unklar ohne die richtige');
    IF v IS NOT NULL THEN RAISE EXCEPTION 'FAIL [andere Zahlung genannt oder die richtige verschwiegen]: %', v; END IF;
    -- jede Art muss vorkommen, sonst prueft die Menge nichts
    SELECT string_agg(x, ', ') INTO v FROM unnest(ARRAY['richtig', 'unklar', 'nichts']) x WHERE NOT EXISTS (SELECT 1 FROM erg WHERE e = x);
    IF v IS NOT NULL THEN RAISE EXCEPTION 'FAIL [kommt nicht vor]: %', v; END IF;
    RAISE NOTICE 'PASS [% Faelle]', (SELECT count(*) FROM erg);
END $$;
ROLLBACK;
