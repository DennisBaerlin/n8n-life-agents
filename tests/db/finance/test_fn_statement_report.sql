-- ============================================================
-- test_fn_statement_report -- fertige Antwort nach dem Buchen: hoechstens zwei Saetze, das Dringendste zuerst
--   R1 alles gut; R2 aelterer Auszug nennt seinen letzten Tag; R3 Alltag unbekannt: keine Zusage; R4 offen; R5 knapp mit Umbuchung geht vor;
--   R6 Minus ohne Umbuchung; R7 kein Ausblick (kein Geld-Konto); R8 Buchungen von heute fehlen noch: der Satz nennt Stand und Grund;
--   R9 die Warnung nennt die eingerechneten Alltagsausgaben, mit Weg zum Aendern, weiter in zwei Saetzen;
--   Verglichen werden Text-Schluessel und Werte (nach Platzhalter-Namen geordnet); die Saetze selbst stehen im Katalog (locale_lint).
-- ============================================================
BEGIN;
CREATE FUNCTION pg_temp.eq(p_t text, p_is text, p_soll text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_is IS DISTINCT FROM p_soll THEN RAISE EXCEPTION E'FAIL [%]:\n  ist  %\n  soll %', p_t, p_is, p_soll; END IF; END $$;
CREATE FUNCTION pg_temp.say(p_r jsonb) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(replace(e->>'key', 'finance.note.statement_', '') || '[' || (SELECT string_agg(COALESCE(v->>'value', v#>>'{}', '-'), ',' ORDER BY k) FROM jsonb_each(e->'params') y(k, v) WHERE k <> 'everyday') || ']', ' ' ORDER BY i)
    FROM jsonb_array_elements(p_r) WITH ORDINALITY x(e, i) $$;
DO $$
DECLARE
    v_case record;
    v_r    jsonb;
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
    -- R9: geschaetzt, festgelegt, noch unbekannt, laut Auszuegen keine; der Satz dazu ist ein Text im Satz, kein dritter Eintrag
    INSERT INTO core.ui_texts (key, lang, text, package) VALUES
        ('finance.note.statement_tight_move', 'en', 'move by {by}{everyday}.', 'finance'), ('finance.note.statement_tight', 'en', 'tight{everyday}.', 'finance'),
        ('finance.note.statement_everyday_estimate', 'en', ' (about {amount})', 'finance')
        ON CONFLICT (key, lang) DO UPDATE SET text = EXCLUDED.text;
    v_r := finance.fn_statement_report('Girokonto', 'EUR', '2026-12-11', 0, v_low || '{"everyday_source":"estimate","everyday_per_month":-900}', v_day);
    PERFORM pg_temp.eq('R9 geschaetzt', core.fn_ui_text(v_r->1->>'key', 'en', v_r->1->'params'),
        'move by ' || core.fn_fmt_date('2026-12-18', 'en') || ' (about ' || core.fn_fmt_money(900, 'EUR', 'en') || ').');
    FOR v_case IN SELECT * FROM (VALUES
        ('R9 festgelegt', '{"everyday_source":"account","everyday_per_month":-900}'::jsonb, 'finance.note.statement_everyday_account', 900),
        ('R9 fehlt', '{"everyday_known":false,"everyday_source":"collecting","everyday_per_month":0}', 'finance.note.statement_everyday_missing', NULL),
        ('R9 keine', '{"everyday_known":true,"everyday_source":"collecting","everyday_per_month":0}', '', NULL)) c(name, o, soll, amount)
    LOOP
        v_r := finance.fn_statement_report('Girokonto', 'EUR', '2026-12-11', 0, (v_low - 'suggestion') || v_case.o, v_day);
        PERFORM pg_temp.eq(v_case.name || ' zwei Saetze', jsonb_array_length(v_r)::text, '2');
        PERFORM pg_temp.eq(v_case.name, COALESCE(v_r->1->'params'->'everyday'->>'value', v_r->1->'params'->>'everyday'), v_case.soll);
        PERFORM pg_temp.eq(v_case.name || ' Betrag', v_r->1->'params'->'everyday'->'params'->'amount'->>'value', CASE WHEN v_case.amount IS NOT NULL THEN '900.00' END);
    END LOOP;
    PERFORM pg_temp.eq('R9 keine, Satz', core.fn_ui_text(v_r->1->>'key', 'en', v_r->1->'params'), 'tight.');
    RAISE NOTICE 'PASS [R1-R9 Antwort nach dem Buchen]';
END $$;
ROLLBACK;
