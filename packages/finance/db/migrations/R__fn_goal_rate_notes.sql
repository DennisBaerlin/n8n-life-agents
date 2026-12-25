-- ============================================================
-- fn_goal_rate_notes (READ HELPER, STABLE) -- Kartenzeilen rund um Rate und Stand eines geaenderten Ziels
--   Liest den Stand nach dem Write (Probelauf = Write) fuer fn_set_savings_goal:
--     goal_reopen_reduced      wieder geoeffnet, aber nur ein Teil des frueheren Geldes ist noch frei (p_cut)
--     goal_rate_stopped        es laeuft keine Rate; genannt wird die noetige (p_dormant)
--     goal_rate_short          Rate unveraendert, nach der Kuerzung zu klein fuer das Zieldatum
--     goal_rate_plan_from_pot  aktiver Sparplan des Ziels, der vom Topf der Rate abgeht: dasselbe Geld
--     goal_rate_plan_extra     aktiver Sparplan ueber ein anderes Konto: kommt zur Rate dazu. Die Rate rechnet Plaene nie ein.
--   Eingabe: p_goal, p_cut (fn_goal_reopen_cut, NULL = nicht geoeffnet), p_need (noetige Rate, NULL = nicht gerechnet),
--   p_rate_set (eine Rate wurde gesetzt), p_dormant (die Rate des Ziels ist gestoppt). Monatsbetrag der Plaene wie
--   fn_savings_goal_sources; fehlt ein Wechselkurs, entfaellt die Zeile. Rueckgabe: jsonb-Array (leer = kein Hinweis).
--   Tests: tests/db/finance/test_fn_set_savings_goal.sql, tests/db/finance/test_savings_goal_reopen.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_goal_rate_notes(p_goal int, p_cut jsonb, p_need numeric, p_rate_set boolean, p_dormant boolean)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_lines   JSONB   := '[]'::jsonb;
    v_reduced BOOLEAN := COALESCE((p_cut->>'after_eur')::numeric < (p_cut->>'before_eur')::numeric, false);
    v_rate    NUMERIC;
    v_pot     INT;
BEGIN
    SELECT abs(r.monthly_equivalent), r.target_account_id INTO v_rate, v_pot
    FROM finance.savings_goals g JOIN finance.recurring_payments r ON r.id = g.recurring_payment_id WHERE g.id = p_goal;
    IF v_reduced THEN
        v_lines := v_lines || jsonb_build_object('kind', 'note', 'value', 'finance.note.goal_reopen_reduced', 'params',
            jsonb_build_object('before', core.fn_ui_money((p_cut->>'before_eur')::numeric), 'amount', core.fn_ui_money((p_cut->>'after_eur')::numeric)));
    END IF;
    IF p_dormant AND p_need IS NOT NULL THEN
        v_lines := v_lines || jsonb_build_object('kind', 'note', 'value', 'finance.note.goal_rate_stopped',
            'params', jsonb_build_object('needed', core.fn_ui_money(p_need)));
    ELSIF v_reduced AND NOT p_rate_set AND p_need > v_rate THEN
        v_lines := v_lines || jsonb_build_object('kind', 'note', 'value', 'finance.note.goal_rate_short',
            'params', jsonb_build_object('monthly', core.fn_ui_money(v_rate), 'needed', core.fn_ui_money(p_need)));
    END IF;
    IF p_rate_set THEN
        SELECT v_lines || COALESCE(jsonb_agg(jsonb_build_object('kind', 'note',
                   'value', CASE WHEN x.from_pot THEN 'finance.note.goal_rate_plan_from_pot' ELSE 'finance.note.goal_rate_plan_extra' END,
                   'params', jsonb_build_object('plan', x.names, 'monthly', core.fn_ui_money(x.monthly))) ORDER BY x.from_pot DESC), '[]'::jsonb)
          INTO v_lines
          FROM (SELECT c.account_id IS NOT DISTINCT FROM v_pot AS from_pot, string_agg(sp.name, ', ' ORDER BY sp.id) AS names,
                       round(sum(finance.fn_to_eur(abs(c.monthly_equivalent), a.currency)), 2) AS monthly
                  FROM finance.savings_plans sp
                  JOIN finance.recurring_payments c ON c.id = finance.fn_recurring_current(sp.recurring_payment_id, current_date)
                  JOIN finance.accounts a ON a.id = c.account_id
                 WHERE sp.savings_goal_id = p_goal AND sp.status = 'active'
                 GROUP BY 1
                HAVING bool_and(finance.fn_to_eur(abs(c.monthly_equivalent), a.currency) IS NOT NULL)) x;
    END IF;
    RETURN v_lines;
END;
$$;
