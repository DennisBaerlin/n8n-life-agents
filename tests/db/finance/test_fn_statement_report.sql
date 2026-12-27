-- ============================================================
-- test_fn_statement_report -- fertige Antwort nach dem Buchen: hoechstens zwei Saetze, das Dringendste zuerst
--   R1 alles gut; R2 aelterer Auszug nennt seinen letzten Tag; R3 Alltag unbekannt: keine Zusage; R4 offen; R5 knapp mit Umbuchung geht vor;
--   R6 Minus ohne Umbuchung; R7 kein Ausblick (kein Geld-Konto); R8 Buchungen von heute fehlen noch: der Satz nennt Stand und Grund;
--   R9 die Warnung nennt die eingerechneten Alltagsausgaben
-- ============================================================
BEGIN;
CREATE FUNCTION pg_temp.eq(p_t text, p_is text, p_soll text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_is IS DISTINCT FROM p_soll THEN RAISE EXCEPTION E'FAIL [%]:\n  ist  %\n  soll %', p_t, p_is, p_soll; END IF; END $$;
DO $$
DECLARE
    v_day  date := '2026-12-12';
    v_ok   jsonb := '{"ok":true,"everyday_known":true,"shortfall":0,"next_income_date":"2026-12-31","next_income_name":"Gehalt"}';
    v_low  jsonb := '{"ok":true,"everyday_known":true,"shortfall":80,"buffer":250,"short_date":"2026-12-20","min_projected":170,"next_income_date":"2026-12-31",
                      "suggestion":{"amount":100,"by_date":"2026-12-18","from_account_label":"Tagesgeld"}}';
BEGIN
    PERFORM pg_temp.eq('R1', finance.fn_statement_report('Girokonto', 'EUR', '2026-12-11', 0, v_ok, v_day),
        'Girokonto is up to date. The money will probably last until Gehalt arrives on 2026-12-31.');
    PERFORM pg_temp.eq('R2', finance.fn_statement_report('Girokonto', 'EUR', '2026-11-30', 0, v_ok, v_day),
        'Girokonto is correct up to 2026-11-30. The money will probably last until Gehalt arrives on 2026-12-31.');
    PERFORM pg_temp.eq('R3', finance.fn_statement_report('Girokonto', 'EUR', '2026-12-11', 0, v_ok || '{"everyday_known":false}', v_day),
        'Girokonto is up to date.');
    PERFORM pg_temp.eq('R4 mehr', finance.fn_statement_report('Girokonto', 'EUR', '2026-12-11', 38.5, v_ok, v_day),
        'Girokonto is up to date. There is 38.50 EUR more on the account than the bookings explain; if the user knows where it came from, they can just write it.');
    PERFORM pg_temp.eq('R4 weniger', finance.fn_statement_report('Girokonto', 'EUR', '2026-12-11', -38.5, v_ok, v_day),
        'Girokonto is up to date. There is 38.50 EUR less on the account than the bookings explain; if the user knows what it was for, they can just write it.');
    PERFORM pg_temp.eq('R5', finance.fn_statement_report('Girokonto', 'EUR', '2026-12-11', 38.5, v_low, v_day),
        'Girokonto is up to date. It will probably get tight from 2026-12-20: moving 100.00 EUR from Tagesgeld by 2026-12-18 would be enough.');
    PERFORM pg_temp.eq('R6', finance.fn_statement_report('Girokonto', 'EUR', '2026-12-11', 0,
        (v_low - 'suggestion') || '{"min_projected":-40,"negative_date":"2026-12-22"}', v_day),
        'Girokonto is up to date. It will probably drop below zero from 2026-12-22, down to -40.00 EUR.');
    PERFORM pg_temp.eq('R6b', finance.fn_statement_report('Girokonto', 'EUR', '2026-12-11', 0, v_low - 'suggestion', v_day),
        'Girokonto is up to date. It will probably get tight from 2026-12-20, down to 170.00 EUR.');
    PERFORM pg_temp.eq('R7', finance.fn_statement_report('Go&Grow', 'EUR', '2026-12-11', NULL, '{"ok":false}', v_day), 'Go&Grow is up to date.');
    PERFORM pg_temp.eq('R8', finance.fn_statement_report('Girokonto', 'EUR', '2026-12-11', 0, v_ok || '{"everyday_known":false}', v_day, -10),
        'Girokonto is up to date except for the bookings of today (-10.00 EUR), which come with the next file.');
    PERFORM pg_temp.eq('R8b', finance.fn_statement_report('Girokonto', 'EUR', '2026-12-11', 0, v_ok, v_day, 0),
        'Girokonto is up to date. The money will probably last until Gehalt arrives on 2026-12-31.');
    -- R9: die Warnung sagt, welche Alltagsausgaben eingerechnet sind (geschaetzt, festgelegt oder noch keine), weiter in zwei Saetzen
    PERFORM pg_temp.eq('R9 geschaetzt', finance.fn_statement_report('Girokonto', 'EUR', '2026-12-11', 0, v_low || '{"everyday_source":"estimate","everyday_per_month":-900}', v_day),
        'Girokonto is up to date. It will probably get tight from 2026-12-20 (counting an estimated 900.00 EUR of everyday spending a month; the user can change it by just writing the amount): moving 100.00 EUR from Tagesgeld by 2026-12-18 would be enough.');
    PERFORM pg_temp.eq('R9 festgelegt', finance.fn_statement_report('Girokonto', 'EUR', '2026-12-11', 0, (v_low - 'suggestion') || '{"everyday_source":"account","everyday_per_month":-900}', v_day),
        'Girokonto is up to date. It will probably get tight from 2026-12-20 (counting the 900.00 EUR of everyday spending a month the user set; just writing a new amount changes it), down to 170.00 EUR.');
    PERFORM pg_temp.eq('R9 fehlt', finance.fn_statement_report('Girokonto', 'EUR', '2026-12-11', 0, (v_low - 'suggestion') || '{"everyday_known":false,"everyday_source":"collecting","everyday_per_month":0}', v_day),
        'Girokonto is up to date. It will probably get tight from 2026-12-20 (everyday spending is not counted yet; the user can add it by just writing the amount), down to 170.00 EUR.');
    PERFORM pg_temp.eq('R9 keine', finance.fn_statement_report('Girokonto', 'EUR', '2026-12-11', 0, (v_low - 'suggestion') || '{"everyday_known":true,"everyday_source":"collecting","everyday_per_month":0}', v_day),
        'Girokonto is up to date. It will probably get tight from 2026-12-20, down to 170.00 EUR.');
    RAISE NOTICE 'PASS [R1-R9 Antwort nach dem Buchen]';
END $$;
ROLLBACK;
