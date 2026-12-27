-- ============================================================
-- test_fn_statement_report -- fertige Antwort nach dem Buchen: hoechstens zwei Saetze, das Dringendste zuerst
--   R1 alles gut; R2 aelterer Auszug nennt seinen letzten Tag; R3 Alltag unbekannt: keine Zusage; R4 offen; R5 knapp mit Umbuchung geht vor;
--   R6 Minus ohne Umbuchung; R7 kein Ausblick (kein Geld-Konto); R8 Buchungen von heute fehlen noch: der Satz nennt Stand und Grund;
--   Verglichen werden Text-Schluessel und Werte (nach Platzhalter-Namen geordnet); die Saetze selbst stehen im Katalog (locale_lint).
-- ============================================================
BEGIN;
CREATE FUNCTION pg_temp.eq(p_t text, p_is text, p_soll text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_is IS DISTINCT FROM p_soll THEN RAISE EXCEPTION E'FAIL [%]:\n  ist  %\n  soll %', p_t, p_is, p_soll; END IF; END $$;
CREATE FUNCTION pg_temp.say(p_r jsonb) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(replace(e->>'key', 'finance.note.statement_', '') || '[' || (SELECT string_agg(COALESCE(v->>'value', v#>>'{}', '-'), ',' ORDER BY k) FROM jsonb_each(e->'params') y(k, v)) || ']', ' ' ORDER BY i)
    FROM jsonb_array_elements(p_r) WITH ORDINALITY x(e, i) $$;
DO $$
DECLARE
    v_day  date := '2026-12-12';
    v_ok   jsonb := '{"ok":true,"everyday_known":true,"shortfall":0,"next_income_date":"2026-12-31","next_income_name":"Gehalt"}';
    v_low  jsonb := '{"ok":true,"everyday_known":true,"shortfall":80,"buffer":250,"short_date":"2026-12-20","min_projected":170,"next_income_date":"2026-12-31",
                      "suggestion":{"amount":100,"by_date":"2026-12-18","from_account_label":"Tagesgeld"}}';
BEGIN
    PERFORM pg_temp.eq('R1', pg_temp.say(finance.fn_statement_report('Girokonto', 'EUR', '2026-12-11', 0, v_ok, v_day)),
        'done[Girokonto,0.00,2026-12-11] lasts[2026-12-31,Gehalt]');
    PERFORM pg_temp.eq('R2', pg_temp.say(finance.fn_statement_report('Girokonto', 'EUR', '2026-11-30', 0, v_ok, v_day)),
        'done_until[Girokonto,0.00,2026-11-30] lasts[2026-12-31,Gehalt]');
    PERFORM pg_temp.eq('R3', pg_temp.say(finance.fn_statement_report('Girokonto', 'EUR', '2026-12-11', 0, v_ok || '{"everyday_known":false}', v_day)),
        'done[Girokonto,0.00,2026-12-11]');
    PERFORM pg_temp.eq('R4 mehr', pg_temp.say(finance.fn_statement_report('Girokonto', 'EUR', '2026-12-11', 38.5, v_ok, v_day)),
        'done[Girokonto,0.00,2026-12-11] unexplained_in[38.50]');
    PERFORM pg_temp.eq('R4 weniger', pg_temp.say(finance.fn_statement_report('Girokonto', 'EUR', '2026-12-11', -38.5, v_ok, v_day)),
        'done[Girokonto,0.00,2026-12-11] unexplained_out[38.50]');
    PERFORM pg_temp.eq('R5', pg_temp.say(finance.fn_statement_report('Girokonto', 'EUR', '2026-12-11', 38.5, v_low, v_day)),
        'done[Girokonto,0.00,2026-12-11] tight_move[100.00,2026-12-18,2026-12-20,Tagesgeld]');
    PERFORM pg_temp.eq('R6', pg_temp.say(finance.fn_statement_report('Girokonto', 'EUR', '2026-12-11', 0,
        (v_low - 'suggestion') || '{"min_projected":-40,"negative_date":"2026-12-22"}', v_day)),
        'done[Girokonto,0.00,2026-12-11] below_zero[2026-12-22,-40.00]');
    PERFORM pg_temp.eq('R6b', pg_temp.say(finance.fn_statement_report('Girokonto', 'EUR', '2026-12-11', 0, v_low - 'suggestion', v_day)),
        'done[Girokonto,0.00,2026-12-11] tight[2026-12-20,170.00]');
    PERFORM pg_temp.eq('R7', pg_temp.say(finance.fn_statement_report('Go&Grow', 'EUR', '2026-12-11', NULL, '{"ok":false}', v_day)), 'done[Go&Grow,0.00,2026-12-11]');
    PERFORM pg_temp.eq('R8', pg_temp.say(finance.fn_statement_report('Girokonto', 'EUR', '2026-12-11', 0, v_ok || '{"everyday_known":false}', v_day, -10)),
        'done_today[Girokonto,-10.00,2026-12-11]');
    PERFORM pg_temp.eq('R8b', pg_temp.say(finance.fn_statement_report('Girokonto', 'EUR', '2026-12-11', 0, v_ok, v_day, 0)),
        'done[Girokonto,0.00,2026-12-11] lasts[2026-12-31,Gehalt]');
    RAISE NOTICE 'PASS [R1-R8 Antwort nach dem Buchen]';
END $$;
ROLLBACK;
