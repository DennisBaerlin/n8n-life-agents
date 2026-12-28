-- ============================================================
-- fn_statement_plan_change (READ, STABLE) -- neuer Planbetrag nach einem Kontoauszug: anpassen oder anbieten
--   Fuer fn_statement_prepare: je Kette hoechstens ein Ergebnis, entschieden am spaetesten abweichenden Termin des Auszugs.
--   Eingabe: p_to_book (zu buchende Treffer; Kandidaten tragen adjust_head), p_missing (Termine, die der Abgleich ueberspringt),
--   p_currency (Kontowaehrung). Verglichen wird mit allen Terminen der Kette: schon gebucht und in diesem Auszug.
--   * adjustments: der Termin davor trug denselben neuen Betrag (zweites Mal) -> der Abgleich passt den Plan selbst an.
--     eff_from liegt nach dem letzten erledigten Termin (gebucht, uebersprungen, in diesem Auszug, fehlend): sonst lehnt
--     fn_split_recurring_payment den Stichtag ab und der ganze Auszug waere nicht buchbar.
--   * card_lines: trug der Termin davor denselben Betrag, galt fuer ihn aber noch ein anderer Planbetrag, kam die Aenderung des Nutzers
--     bei der Bank erst spaeter an -> der Plan bleibt, ein Hinweis nennt beide Betraege. Weicht auch der naechste Termin ab, gilt
--     adjustments.
--   * suggestions: eine Einnahme weicht zum ersten Mal ab, die zwei Termine davor trugen beide den Planbetrag, der Unterschied
--     erreicht spending_price_pct und spending_price_abs, kein Besitzer (fn_recurring_owner) -> der Bot bietet nach dem Buchen den
--     neuen Planbetrag an. Teurere Ausgaben fragt schon fn_price_up_morning.
--   Nichts davon, wenn ein spaeterer Termin einen anderen Betrag traegt oder die Kette keinen weiteren Termin hat.
--   RUECKGABE: {adjustments: [{head, recurring_payment_id, name, eff_from, amount, planned}],
--               card_lines: [Notiz], suggestions: [{name, amount, planned, from_date, next_step}]} (from_date = erster Termin, fuer den der neue Betrag
--   gelten kann; next_step = Anweisung an den Agenten, nur mit Angebot statt dauerhaft in der Tool-Beschreibung).
--   Tests: tests/db/finance/test_fn_statement_prepare.sql (PC1-PC13)
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_plan_change(p_to_book jsonb, p_missing jsonb, p_currency text)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_adjust  JSONB := '[]'::jsonb;
    v_suggest JSONB := '[]'::jsonb;
    v_lines   JSONB := '[]'::jsonb;
    v_c       JSONB;
    v_head    INT;
    v_due     DATE;
    v_amt     NUMERIC;
    v_plan    NUMERIC;
    v_prev    NUMERIC[];
    v_moved   BOOLEAN;   -- der Planbetrag wechselte zwischen dem Termin davor und diesem
    v_differs BOOLEAN;
    v_eff     DATE;
    v_next    DATE;
BEGIN
    FOR v_c IN SELECT DISTINCT ON ((e->>'adjust_head')::int) e FROM jsonb_array_elements(p_to_book) e WHERE e ? 'adjust_head'
               ORDER BY (e->>'adjust_head')::int, (e->>'due_date')::date DESC LOOP
        v_head := (v_c->>'adjust_head')::int;
        v_due  := (v_c->>'due_date')::date;
        v_amt  := (v_c->>'amount')::numeric;
        v_plan := (v_c->>'expected')::numeric;
        WITH chain AS MATERIALIZED (SELECT finance.fn_recurring_lineage(v_head) AS id),
        terms AS (
            SELECT t.recurring_due_date AS due, t.amount AS amt, t.recurring_payment_id AS rp FROM finance.transactions t
            WHERE t.recurring_payment_id IN (SELECT id FROM chain) AND t.recurring_due_date IS NOT NULL
            UNION ALL
            SELECT (b->>'due_date')::date, (b->>'amount')::numeric, (b->>'recurring_payment_id')::int FROM jsonb_array_elements(p_to_book) b
            WHERE (b->>'recurring_payment_id')::int IN (SELECT id FROM chain)
        )
        SELECT (SELECT array_agg(x.amt ORDER BY x.due DESC) FROM (SELECT due, amt FROM terms WHERE due < v_due ORDER BY due DESC LIMIT 2) x),
               (SELECT r.amount FROM terms JOIN finance.recurring_payments r ON r.id = terms.rp WHERE due < v_due ORDER BY due DESC LIMIT 1)
                   <> (SELECT r.amount FROM finance.recurring_payments r WHERE r.id = (v_c->>'recurring_payment_id')::int),
               EXISTS (SELECT 1 FROM terms WHERE due > v_due AND amt <> v_amt),
               GREATEST(v_due, (SELECT max(due) FROM terms), finance.fn_recurring_last_done(v_head),
                        (SELECT max((m->>'due_date')::date) FROM jsonb_array_elements(p_missing) m
                         WHERE (m->>'recurring_payment_id')::int IN (SELECT id FROM chain))) + 1
        INTO v_prev, v_moved, v_differs, v_eff;
        CONTINUE WHEN v_differs;
        v_next := finance.fn_recurring_next_due(v_head, v_eff);
        CONTINUE WHEN v_next IS NULL;
        IF v_prev[1] = v_amt AND v_moved THEN
            v_lines := v_lines || jsonb_build_object('kind', 'note',
                'value', 'finance.note.statement_plan_kept' || CASE WHEN v_amt > 0 THEN '_in' ELSE '' END,
                'params', jsonb_build_object('name', v_c->>'name', 'planned', core.fn_ui_money(abs(v_plan), p_currency),
                                             'amount', core.fn_ui_money(abs(v_amt), p_currency)));
        ELSIF v_prev[1] = v_amt THEN
            v_adjust := v_adjust || jsonb_build_object('head', v_head, 'recurring_payment_id', (v_c->>'recurring_payment_id')::int,
                'name', v_c->>'name', 'eff_from', v_eff, 'amount', v_amt, 'planned', v_plan);
        ELSIF v_amt > 0 AND v_prev = ARRAY[v_plan, v_plan] AND finance.fn_recurring_owner(v_head) IS NULL
              AND abs(v_amt - v_plan) >= v_plan * core.fn_config_require('finance', 'finance', 'spending_price_pct')::numeric / 100
              AND abs(v_amt - v_plan) >= finance.fn_config_eur_in_currency('spending_price_abs', p_currency, v_due) THEN
            v_suggest := v_suggest || jsonb_build_object('name', v_c->>'name', 'amount', v_amt, 'planned', v_plan, 'from_date', v_next,
                'next_step', 'Name both amounts and offer once to plan with the new amount from from_date on; on yes call tool_set_recurring_payment with valid_from = from_date.');
        END IF;
    END LOOP;
    RETURN jsonb_build_object('adjustments', v_adjust, 'suggestions', v_suggest, 'card_lines', v_lines);
END;
$$;
