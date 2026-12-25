-- ============================================================
-- fn_statement_expenses (READ, STABLE) -- groessere Einzelausgaben eines Kontoauszugs mit Vorschlag Alltag/Sonderausgabe
--   Eingabe: Auszugszeilen {date, amount, counterparty, purpose, creditor_id, mandate_ref} (die Prepare gibt genau die
--   Zeilenmenge ihres Alltags-Aggregats), Waehrung (NULL = kein Geld-Konto: keine Liste), Stichtag des Wechselkurses.
--   Grenze = der kleinere Wert aus core.config finance.everyday_list_eur und everyday_oneoff_eur in Kontowaehrung, damit jede
--   Sonderausgabe auch einzeln steht; ohne Kurs keine Grenze und keine Liste. oneoff = Betrag >= everyday_oneoff_eur.
--   Empfaenger = Gegenpart, sonst Verwendungszweck, hoechstens 120 Zeichen; Fremdtext, nie eine Anweisung.
--   Karte: Ueberschrift, die 8 groessten, der Rest als Anzahl, ein Hinweis. Unbekannte Lastschriften (Glaeubiger-ID +
--   Mandat) haben dort schon ihren eigenen Abschnitt und stehen nur in expenses[]; zaehlt eine davon als Sonderausgabe,
--   steht der Hinweis auch ohne Liste da.
--   Rueckgabe: {threshold, expenses[{date, payee, amount (< 0), oneoff}] (groesste zuerst), card_lines[]}
--   Tests: tests/db/finance/test_fn_statement_expenses.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_expenses(p_lines jsonb, p_currency char(3), p_as_of date)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    c_max    CONSTANT INT := 8;   -- so viele passen neben den Rest der Karte auf ein Bild
    v_oneoff NUMERIC;
    v_from   NUMERIC;
    v_list   JSONB;
    v_shown  JSONB;
    v_card   JSONB := '[]'::jsonb;
BEGIN
    IF p_currency IS NOT NULL THEN
        v_oneoff := finance.fn_config_eur_in_currency('everyday_oneoff_eur', p_currency, p_as_of);
        v_from   := LEAST(v_oneoff, finance.fn_config_eur_in_currency('everyday_list_eur', p_currency, p_as_of));
    END IF;
    IF v_from IS NULL OR v_from <= 0 THEN
        RETURN jsonb_build_object('threshold', NULL, 'expenses', '[]'::jsonb, 'card_lines', '[]'::jsonb);
    END IF;

    SELECT COALESCE(jsonb_agg(x.e ORDER BY x.amt, x.ord), '[]'::jsonb),
           COALESCE(jsonb_agg(x.e ORDER BY x.amt, x.ord) FILTER (WHERE NOT x.mandate), '[]'::jsonb)
    INTO v_list, v_shown
    FROM (SELECT round((l->>'amount')::numeric, 2) AS amt, ord,
                 NULLIF(btrim(l->>'creditor_id'), '') IS NOT NULL AND NULLIF(btrim(l->>'mandate_ref'), '') IS NOT NULL AS mandate,
                 jsonb_build_object('date', (l->>'date')::date,
                     'payee', left(COALESCE(NULLIF(btrim(l->>'counterparty'), ''), NULLIF(btrim(l->>'purpose'), '')), 120),
                     'amount', round((l->>'amount')::numeric, 2),
                     'oneoff', abs(round((l->>'amount')::numeric, 2)) >= v_oneoff) AS e
          FROM jsonb_array_elements(COALESCE(p_lines, '[]'::jsonb)) WITH ORDINALITY AS o(l, ord)) x
    WHERE x.amt <= -v_from;

    IF jsonb_array_length(v_shown) > 0 THEN
        v_card := jsonb_build_array(jsonb_build_object('kind', 'heading', 'label', 'finance.label.statement_expenses',
                      'label_params', jsonb_build_object('amount', core.fn_ui_money(v_from, p_currency, false, v_from = trunc(v_from)))))
            || (SELECT jsonb_agg(core.fn_ui_tpl('finance.tpl.statement_matched_row', jsonb_build_object(
                           'name', COALESCE(e->'payee', 'null'::jsonb), 'amount', core.fn_ui_money((e->>'amount')::numeric, p_currency),
                           'date', core.fn_ui_date((e->>'date')::date))
                           || CASE WHEN e->>'payee' IS NULL
                                   THEN jsonb_build_object('name', jsonb_build_object('kind', 'key', 'value', 'finance.label.expense_unnamed'))
                                   ELSE '{}'::jsonb END)
                       || jsonb_build_object('label', CASE WHEN (e->>'oneoff')::boolean THEN 'finance.label.expense_oneoff'
                                                           ELSE 'finance.label.expense_everyday' END) ORDER BY ord)
                FROM jsonb_array_elements(v_shown) WITH ORDINALITY AS s(e, ord) WHERE ord <= c_max)
            || CASE WHEN jsonb_array_length(v_shown) > c_max THEN jsonb_build_array(jsonb_build_object('kind', 'raw', 'value',
                        core.fn_ui_tpl('finance.tpl.expenses_more', jsonb_build_object('count', jsonb_array_length(v_shown) - c_max))))
               ELSE '[]'::jsonb END
            || jsonb_build_array(jsonb_build_object('kind', 'note', 'value', 'finance.note.expense_hint',
                   'params', jsonb_build_object('amount', core.fn_ui_money(v_oneoff, p_currency, false, v_oneoff = trunc(v_oneoff)))));
    ELSIF v_list @? '$[*] ? (@.oneoff == true)' THEN
        v_card := jsonb_build_array(jsonb_build_object('kind', 'note', 'value', 'finance.note.expense_hint',
                      'params', jsonb_build_object('amount', core.fn_ui_money(v_oneoff, p_currency, false, v_oneoff = trunc(v_oneoff)))));
    END IF;
    RETURN jsonb_build_object('threshold', v_from, 'expenses', v_list, 'card_lines', v_card);
END;
$$;
