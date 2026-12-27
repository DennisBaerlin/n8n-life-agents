-- ============================================================
-- fn_statement_report (rein, IMMUTABLE) -- was nach dem Buchen eines Kontoauszugs gesagt wird: hoechstens zwei Saetze als Text-Schluessel
--   Fertig in der Sprache des Empfaengers rendert sie core.fn_person_ui_text. Aus den Einzelwerten baute das Modell sonst eine zweite Karte
--   aus Text. Satz 2 ist das Dringendste: Geld wird knapp, sonst Ungeklaertes, sonst reicht es bis zum naechsten Geldeingang. Sind die
--   Alltagsausgaben unbekannt, gibt es keine Zusage, dass das Geld reicht. Die Warnung nennt immer,
--   welche Alltagsausgaben eingerechnet sind und dass man sie aendern kann (nichts, wenn die Auszuege keine zeigen).
--   Eingabe: p_label (Konto), p_currency, p_until (letzter bestaetigter Tag), p_open (open_difference der Prepare), p_outlook
--   (fn_account_outlook), p_as_of; p_after (Summe der Datei-Zeilen von heute, die erst die naechste Datei
--   bringt): ohne sie im Satz erklaert sich das Modell den Unterschied zur App selbst.
--   Rueckgabe: jsonb [{key, params}]. Tests: tests/db/finance/test_fn_statement_report.sql
-- ============================================================
DROP FUNCTION IF EXISTS finance.fn_statement_report(text, text, date, numeric, jsonb, date);
DROP FUNCTION IF EXISTS finance.fn_statement_report(text, text, date, numeric, jsonb, date, numeric);
CREATE FUNCTION finance.fn_statement_report(p_label text, p_currency text, p_until date, p_open numeric, p_outlook jsonb, p_as_of date,
                                            p_after numeric DEFAULT 0)
RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT jsonb_build_array(jsonb_build_object(
               'key', CASE WHEN p_after <> 0 THEN 'finance.note.statement_done_today' WHEN p_until >= p_as_of - 1 THEN 'finance.note.statement_done'
                           ELSE 'finance.note.statement_done_until' END,
               'params', jsonb_build_object('account', p_label, 'date', core.fn_ui_date(p_until), 'amount', core.fn_ui_money(p_after, p_currency))))
        || CASE
           WHEN (o->>'shortfall')::numeric > 0 AND (o->'suggestion'->>'amount') IS NOT NULL THEN jsonb_build_array(jsonb_build_object(
               'key', 'finance.note.statement_tight_move', 'params', jsonb_build_object('date', core.fn_ui_date((o->>'short_date')::date),
                   'amount', core.fn_ui_money((o->'suggestion'->>'amount')::numeric, p_currency), 'from', o->'suggestion'->>'from_account_label',
                   'by', core.fn_ui_date((o->'suggestion'->>'by_date')::date), 'everyday', everyday)))
           WHEN (o->>'shortfall')::numeric > 0 THEN jsonb_build_array(jsonb_build_object(
               'key', CASE WHEN o->>'negative_date' IS NULL THEN 'finance.note.statement_tight' ELSE 'finance.note.statement_below_zero' END,
               'params', jsonb_build_object('date', core.fn_ui_date(COALESCE(o->>'negative_date', o->>'short_date')::date),
                   'low', core.fn_ui_money((o->>'min_projected')::numeric, p_currency), 'everyday', everyday)))
           WHEN p_open <> 0 THEN jsonb_build_array(jsonb_build_object(
               'key', CASE WHEN p_open > 0 THEN 'finance.note.statement_unexplained_in' ELSE 'finance.note.statement_unexplained_out' END,
               'params', jsonb_build_object('amount', core.fn_ui_money(abs(p_open), p_currency))))
           WHEN (o->>'everyday_known')::boolean AND o->>'next_income_date' IS NOT NULL THEN jsonb_build_array(jsonb_build_object(
               'key', 'finance.note.statement_lasts', 'params', jsonb_build_object('name', o->>'next_income_name',
                   'date', core.fn_ui_date((o->>'next_income_date')::date))))
           ELSE '[]'::jsonb END
    FROM (SELECT p_outlook AS o,
                 CASE WHEN p_outlook->>'everyday_source' IN ('estimate', 'account')
                      THEN core.fn_ui_tpl(CASE p_outlook->>'everyday_source' WHEN 'estimate' THEN 'finance.note.statement_everyday_estimate' ELSE 'finance.note.statement_everyday_account' END,
                               jsonb_build_object('amount', core.fn_ui_money(abs((p_outlook->>'everyday_per_month')::numeric), p_currency, false, p_outlook->>'everyday_source' = 'estimate')))
                      WHEN p_outlook->>'everyday_source' IN ('collecting', 'none') AND NOT (p_outlook->>'everyday_known')::boolean
                      THEN core.fn_ui_tpl('finance.note.statement_everyday_missing')
                      ELSE to_jsonb(''::text) END AS everyday) x;
$$;
