-- ============================================================
-- fn_goal_plan_link_check (READ HELPER, STABLE) -- Sparplan mit einem Ziel verknuepfen oder von ihm loesen: erst pruefen
--   Schreibt nichts; fn_set_savings_goal ruft sie vor jedem Write und wendet die gefundenen Plaene danach an.
--   Sparplan-Name -> ID (auch pausierte); kein oder mehrere Treffer sind korrigierbar. Loesen geht nur, wenn der Plan an
--   dieses Ziel gebunden ist (ein fremd-gebundener Plan bleibt unangetastet).
--   Eingabe: p_goal_id, p_link_name (verknuepfen, NULL = nein), p_unlink_name (loesen, NULL = nein).
--   Rueckgabe: {ok:true, link_plan_id, unlink_plan_id} (je NULL ohne Name) | {ok:false, reason[, hit_count]}: nicht gefunden,
--   mehrdeutig, schon an ein anderes Ziel gebunden, nicht an dieses Ziel gebunden.
--   Tests: tests/db/finance/test_fn_set_savings_goal.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_goal_plan_link_check(p_goal_id int, p_link_name text, p_unlink_name text)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_plan_res    RECORD;
    v_link_plan   INT;
    v_unlink_plan INT;
BEGIN
    IF p_link_name IS NOT NULL THEN
        SELECT r.id, r.hit_count INTO v_plan_res FROM finance.fn_resolve_savings_plan(p_link_name, FALSE) r;
        IF v_plan_res.hit_count = 0 THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'No savings plan found matching "' || p_link_name || '" to link to this goal.');
        END IF;
        IF v_plan_res.hit_count > 1 THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'Multiple savings plans match "' || p_link_name || '". Please be more specific.',
                'hit_count', v_plan_res.hit_count);
        END IF;
        -- Ein Sparplan gehoert zu einem Ziel: ein bereits an ein anderes Ziel gebundener Plan wird nicht
        -- stillschweigend umgehaengt (das waere ein ueberraschender Seiteneffekt). Erst loesen, dann neu binden.
        IF EXISTS (SELECT 1 FROM finance.savings_plans
                   WHERE id = v_plan_res.id AND savings_goal_id IS NOT NULL AND savings_goal_id <> p_goal_id) THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'Savings plan "' || p_link_name || '" is already linked to a different goal. Unlink it from that goal first, then link it here.');
        END IF;
        v_link_plan := v_plan_res.id;
    END IF;
    IF p_unlink_name IS NOT NULL THEN
        SELECT r.id, r.hit_count INTO v_plan_res FROM finance.fn_resolve_savings_plan(p_unlink_name, FALSE) r;
        IF v_plan_res.hit_count = 0 THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'No savings plan found matching "' || p_unlink_name || '" to unlink.');
        END IF;
        IF v_plan_res.hit_count > 1 THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'Multiple savings plans match "' || p_unlink_name || '". Please be more specific.',
                'hit_count', v_plan_res.hit_count);
        END IF;
        IF NOT EXISTS (SELECT 1 FROM finance.savings_plans WHERE id = v_plan_res.id AND savings_goal_id = p_goal_id) THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'Savings plan "' || p_unlink_name || '" is not linked to this goal — nothing to unlink.');
        END IF;
        v_unlink_plan := v_plan_res.id;
    END IF;

    RETURN jsonb_build_object('ok', true, 'link_plan_id', v_link_plan, 'unlink_plan_id', v_unlink_plan);
END;
$$;
