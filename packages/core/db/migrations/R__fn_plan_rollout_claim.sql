-- ============================================================
-- fn_plan_rollout_claim (ATOMIC WRITE) — Eingang der gefuehrten Abfolge je Chat (Laufende, Morgen-Nachricht)
--   Eingabe p: {chat_id (Pflicht, numerisch), agent (wer die Antwort dieses Laufs gab, oder der Berater des Plans, dessen Schritt gewuenscht ist:
--     Tipp in der Morgen-Nachricht, core.fn_plan_rollout_peek), run_started_at (Laufbeginn in DB-Zeit)}.
--   Unter einer Antwort kommt ein Schritt nur, wenn sie zum Plan gehoert (docs/reference/ui.md Regel 23): Der Berater der Domain hat
--   geantwortet, oder dieser Lauf hat den Plan oder eine seiner Aufgaben veraendert. Sonst nennt ihn die Morgen-Nachricht (core.fn_plan_rollout_due).
--   Guenstige Pruefungen zuerst: Chat numerisch, Schalter cron_enable.plan_rollout (core.fn_reminder_allowed), Sender aufgeloest, keine
--   offene Karte (released_at IS NULL, expires_at in der Zukunft), kein frischer Entwurf (core.fn_advisor_hot_since, wie der Interview-Pin des Orchestrators).
--   Dann je Domain mit plan_step die erste nicht leere Antwort von core.fn_plan_rollout_next; ein Verlierer des Claims stoppt.
--   Nie core.fn_advisor_plan_status (ruft teure gaps_fn). Nie RAISE: jeder Fehler und jede Absage -> {messages:[]}.
--   Rueckgabe {messages:[...mit chat_id], step, domain}. INVOKER, search_path gepinnt. Tests: tests/db/core/test_fn_plan_rollout_claim.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_plan_rollout_claim(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_empty  CONSTANT jsonb := '{"messages":[]}'::jsonb;
    v_chat   text := COALESCE(p->>'chat_id', '');
    v_sender jsonb;
    v_pid    text;
    v_dom    text;
    v_res    jsonb;
    v_since  timestamptz;
BEGIN
    v_since := NULLIF(p->>'run_started_at', '')::timestamptz;   -- hier statt in DECLARE: nur so faengt EXCEPTION einen unlesbaren Wert
    IF NOT core.fn_chat_id_numeric(v_chat) THEN RETURN v_empty; END IF;
    v_sender := agent.fn_resolve_sender(v_chat::bigint);
    v_pid := v_sender->>'person_id';
    IF v_pid IS NULL THEN RETURN v_empty; END IF;
    IF NOT core.fn_reminder_allowed('plan_rollout', v_pid) THEN RETURN v_empty; END IF;
    IF EXISTS (SELECT 1 FROM agent.hitl_pending h WHERE h.chat_id = v_chat::bigint AND h.released_at IS NULL AND h.expires_at > now()) THEN RETURN v_empty; END IF;
    IF EXISTS (SELECT 1 FROM agent.advisor_plans d WHERE d.status = 'draft' AND d.updated_at > core.fn_advisor_hot_since()) THEN RETURN v_empty; END IF;

    FOR v_dom IN SELECT a.domain FROM core.advisors a
                  WHERE a.plan_step AND core.fn_package_active(a.package)
                    AND EXISTS (SELECT 1 FROM agent.advisor_plans x WHERE x.domain = a.domain AND x.status = 'active')
                    AND (a.advisor_agent = p->>'agent'
                         OR EXISTS (SELECT 1 FROM agent.advisor_plans x WHERE x.domain = a.domain AND x.status = 'active' AND x.updated_at >= v_since)
                         OR EXISTS (SELECT 1 FROM agent.handoff_tasks t WHERE t.domain = a.domain AND t.updated_at >= v_since))
                  ORDER BY a.domain LOOP
        v_res := core.fn_plan_rollout_next(v_dom, v_pid);
        IF (v_res->>'loser')::boolean IS TRUE THEN RETURN v_empty; END IF;
        IF jsonb_array_length(v_res->'messages') > 0 THEN
            RETURN jsonb_build_object('step', v_res->'step', 'domain', v_dom,
                'messages', (SELECT jsonb_agg(m || jsonb_build_object('chat_id', v_chat)) FROM jsonb_array_elements(v_res->'messages') m));
        END IF;
    END LOOP;
    RETURN v_empty;
EXCEPTION WHEN OTHERS THEN
    RETURN v_empty;
END;
$$;
