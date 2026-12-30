-- ============================================================
-- fn_change_planned_savings_plan (INTERNAL HELPER — not tool-facing) -- meint ein neuer Sparbetrag eine schon geplante Aenderung?
--   Plan 150, geplant 200 ab einem Tag: "doch 180" ohne Tag oder mit diesem Tag korrigiert die geplante Aenderung, "doch 150" nimmt sie
--   zurueck. Der Vergleich mit dem heute laufenden Betrag saehe "doch 150" als "schon 150". Regel und Schreiben wie bei Kredit,
--   Versicherung und Vorsorge (fn_recurring_change_target, fn_change_owned_terms); nur der Betrag, der Rhythmus haengt am Depot-Kalender.
--   Eingabe: p_plan_id, p_eff (genannter Tag, NULL = keiner), p_amount (positiv).
--   Rueckgabe: NULL = keine geplante Aenderung gemeint, kein Write (fn_set_savings_plan macht normal weiter)
--   | {ok:true, recurring_payment_id (Kopf), planned_from (ihr Tag), previous_amount, earlier_planned?, later_planned?, card_lines}
--   | {ok:false, code:'no_change', planned_from, ...} derselbe Betrag ist schon geplant
--   | {ok:false, code:'planned_change', ...} mehrere geplant oder ein Tag davor: der Nutzer waehlt | andere Ablehnungen der Helfer.
--   Gerufen von fn_set_savings_plan. Tests: tests/db/finance/test_fn_set_savings_plan_reactivate.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_change_planned_savings_plan(p_plan_id int, p_eff date, p_amount numeric)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_plan finance.savings_plans%ROWTYPE;
    v_cur  finance.recurring_payments%ROWTYPE;
    v_tgt  JSONB;
    v_res  JSONB;
BEGIN
    SELECT * INTO v_plan FROM finance.savings_plans WHERE id = p_plan_id;
    v_tgt := finance.fn_recurring_change_target(v_plan.recurring_payment_id, p_eff);
    IF NOT (v_tgt->>'ok')::boolean THEN
        -- die Helfer nennen das Feld ihrer Werkzeuge; beim Sparplan heisst es valid_from
        RETURN v_tgt || jsonb_build_object('reason', replace(v_tgt->>'reason', 'effective_from', 'valid_from'));
    END IF;
    IF v_tgt->>'eff' IS NULL OR p_amount <= 0 THEN
        RETURN NULL;
    END IF;
    SELECT * INTO v_cur FROM finance.recurring_payments WHERE id = (v_tgt->>'id')::int;
    IF p_amount = abs(v_cur.amount) THEN
        RETURN jsonb_build_object('ok', false, 'code', 'no_change', 'planned_from', v_tgt->'eff', 'amount_per_execution', abs(v_cur.amount),
            'reason', 'Nothing to change: from ' || (v_tgt->>'eff') || ' savings plan "' || v_plan.name || '" is already planned with '
                   || to_char(abs(v_cur.amount), 'FM999999990D00') || ' per execution. Tell the user so; do not offer a change.');
    END IF;
    v_res := finance.fn_change_owned_terms(v_plan.recurring_payment_id, p_eff, sign(v_cur.amount) * p_amount, NULL, NULL, NULL);
    RETURN finance.fn_plan_correction_answer(v_res, (v_tgt->>'eff')::date, abs(v_cur.amount));
END;
$$;

-- ============================================================
-- fn_plan_correction_answer (READ HELPER, IMMUTABLE) -- Rueckgabe einer an Ort und Stelle korrigierten Sparplan-Rate
--   Eingabe: p_res (Rueckgabe von fn_change_owned_terms oder fn_change_owned_recurring), p_planned_from (ab wann die Korrektur gilt),
--   p_previous (Betrag davor, positiv). Rueckgabe: {ok:true, recurring_payment_id, planned_from, previous_amount, earlier_planned?,
--   later_planned?, card_lines?}; eine Ablehnung unveraendert, nur mit dem Feldnamen des Sparplan-Werkzeugs (valid_from) im Grund.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_plan_correction_answer(p_res jsonb, p_planned_from date, p_previous numeric)
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
    IF (p_res->>'ok')::boolean IS DISTINCT FROM true THEN
        RETURN p_res || jsonb_build_object('reason', replace(p_res->>'reason', 'effective_from', 'valid_from'));
    END IF;
    RETURN jsonb_strip_nulls(jsonb_build_object('ok', true, 'recurring_payment_id', p_res->'recurring_payment_id', 'planned_from', p_planned_from,
        'previous_amount', p_previous, 'earlier_planned', p_res->'earlier_planned', 'later_planned', p_res->'later_planned', 'card_lines', p_res->'card_lines'));
END;
$$;
