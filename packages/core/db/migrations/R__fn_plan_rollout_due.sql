-- ============================================================
-- core.fn_plan_rollout_due(p_pid) (WRITE) — der naechste Schritt nach einem Plan als Sache der Morgen-Nachricht
--   Je Berater-Domaene mit plan_step hoechstens eine Sache, reserviert mit core.fn_morning_reserve (Merker 'plan_rollout_row',
--   '<person>:<domain>:<schritt>'). Derselbe Schritt kommt fruehestens nach general.morning_note_quiet_days wieder, ein anderer am naechsten Tag.
--   Schalter plan_rollout. RUECKGABE: [{key 'rollout:<domain>', latches}].
--   Familie:
--     fn_plan_rollout_peek(p_chat, p_domain): welcher Schritt jetzt dran ist, ohne ihn zu beanspruchen -> {step ('0'..'5', 'fix', 'check'), n} | NULL.
--       Fragt core.fn_plan_rollout_claim selbst und nimmt dessen Merker zurueck: eine zweite, nur lesende Fassung der Reihenfolge liefe auseinander.
--     fn_plan_rollout_item(p_pid, p_key): der Eintrag fuer core.fn_open_items | NULL (nichts mehr dran). rollout {domain, agent}: der Schritt selbst
--       kommt erst beim Senden (provisioning/kern/src/ingress/menus/rollout.ts; Tipp ueber core.fn_handle_open_cb, einzige Sache des Tages ueber den Zeitplan core.morning).
--   INVOKER unter der Host-Rolle. Tests: tests/db/core/test_fn_plan_rollout_due.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_plan_rollout_peek(p_chat text, p_domain text)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_res jsonb;
BEGIN
    BEGIN
        v_res := core.fn_plan_rollout_claim(jsonb_build_object('chat_id', p_chat,
                     'agent', (SELECT a.advisor_agent FROM core.advisors a WHERE a.domain = p_domain)));
        RAISE EXCEPTION USING ERRCODE = 'ZZ001';
    EXCEPTION WHEN SQLSTATE 'ZZ001' THEN
        NULL;   -- v_res bleibt, die Merker des Blocks sind zurueckgenommen
    END;
    IF jsonb_array_length(v_res->'messages') = 0 OR v_res->>'domain' IS DISTINCT FROM p_domain THEN
        RETURN NULL;
    END IF;
    RETURN jsonb_build_object('step', v_res->>'step', 'n', CASE v_res->>'step'
        WHEN '1' THEN (SELECT count(*) FROM agent.handoff_tasks t
                        WHERE t.domain = p_domain AND t.person_id = core.fn_chat_person(p_chat)->>'person_id'
                          AND core.fn_handoff_status_now(t.status, t.claimed_at) = 'open')
        ELSE COALESCE((v_res->'messages'->0->'msg'->0->'params'->>'n')::int, 1) END);
END;
$$;
REVOKE ALL ON FUNCTION core.fn_plan_rollout_peek(text, text) FROM public;

CREATE OR REPLACE FUNCTION core.fn_plan_rollout_due(p_pid text)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_out  jsonb := '[]'::jsonb;
    v_chat text  := core.fn_person_chat_id(p_pid)::text;
    v_dom  text;
    v_step text;
    v_key  text;
BEGIN
    IF v_chat IS NULL OR NOT core.fn_reminder_allowed('plan_rollout', p_pid) THEN
        RETURN v_out;
    END IF;
    PERFORM core.fn_notify_forget_before('plan_rollout_row',
        (core.fn_today() - core.fn_config_require('core', 'general', 'morning_note_quiet_days')::int + 1)::timestamptz);
    FOR v_dom IN SELECT a.domain FROM core.advisors a WHERE a.plan_step AND a.advisor_agent IS NOT NULL AND core.fn_package_active(a.package) ORDER BY a.domain LOOP
        v_step := core.fn_plan_rollout_peek(v_chat, v_dom)->>'step';
        v_key := concat_ws(':', p_pid, v_dom, v_step);
        IF v_step IS NOT NULL AND core.fn_morning_reserve('plan_rollout_row', v_key) THEN
            v_out := v_out || jsonb_build_array(jsonb_build_object('key', 'rollout:' || v_dom,
                'latches', jsonb_build_array(jsonb_build_object('source', 'plan_rollout_row', 'key', v_key))));
        END IF;
    END LOOP;
    RETURN v_out;
END;
$$;
REVOKE ALL ON FUNCTION core.fn_plan_rollout_due(text) FROM public;

CREATE OR REPLACE FUNCTION core.fn_plan_rollout_item(p_pid text, p_key text)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_adv core.advisors%ROWTYPE;
    v     jsonb;
    n     int;
BEGIN
    SELECT * INTO v_adv FROM core.advisors a WHERE a.domain = substr(p_key, 9) AND a.plan_step AND a.advisor_agent IS NOT NULL;
    IF NOT FOUND THEN RETURN NULL; END IF;
    v := core.fn_plan_rollout_peek(core.fn_person_chat_id(p_pid)::text, v_adv.domain);
    IF v IS NULL THEN RETURN NULL; END IF;
    n := (v->>'n')::int;
    RETURN jsonb_build_object('emoji', '🧭', 'name', core.fn_ui_tpl(v_adv.package || '.plan.name'),
        'text', CASE
            WHEN v->>'step' = '0' THEN core.fn_ui_tpl('core.morning.rollout_scan')
            WHEN v->>'step' = '1' AND n = 1 THEN core.fn_ui_tpl('core.morning.rollout_tasks_one')
            WHEN v->>'step' = '1' THEN core.fn_ui_tpl('core.morning.rollout_tasks', jsonb_build_object('n', n))
            WHEN v->>'step' = 'fix' AND n = 1 THEN core.fn_ui_tpl('core.morning.rollout_fix_one')
            WHEN v->>'step' = 'fix' THEN core.fn_ui_tpl('core.morning.rollout_fix', jsonb_build_object('n', n))
            WHEN v->>'step' = 'check' AND n = 1 THEN core.fn_ui_tpl('core.morning.rollout_check_one')
            WHEN v->>'step' = 'check' THEN core.fn_ui_tpl('core.morning.rollout_check', jsonb_build_object('n', n))
            WHEN v->>'step' = '4' THEN core.fn_ui_tpl('core.morning.rollout_values')
            WHEN v->>'step' = '5' THEN core.fn_ui_tpl('core.morning.rollout_finish')
            ELSE core.fn_ui_tpl('core.morning.rollout_other') END,
        'button', core.fn_ui_tpl('core.morning.rollout_btn'),
        'package', v_adv.package, 'rollout', jsonb_build_object('domain', v_adv.domain, 'agent', v_adv.advisor_agent));
END;
$$;
REVOKE ALL ON FUNCTION core.fn_plan_rollout_item(text, text) FROM public;
