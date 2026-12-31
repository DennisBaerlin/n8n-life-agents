-- ============================================================
-- core.fn_advisor_resume_due(p) — Erinnerung an eine angefangene Beratung (WRITE)
--   Wer einen Plan-Entwurf liegen laesst, bekommt hoechstens zwei Nachrichten (Stufe 1 nach advisor.resume_first_days,
--   Stufe 2 nach advisor.resume_last_days; first >= last -> config_invalid), dann Ruhe. An die Liste noch offener
--   vereinbarter Eintraege nach dem Veroeffentlichen erinnert sie nie: die Liste kommt einmal (core.fn_plan_rollout_next),
--   danach bleibt sie still im Menue sichtbar (handoffs_open). Den Text baut
--   core.fn_advisor_resume_message (auch fuer den Tipp auf die Zeile der Morgen-Nachricht).
--   p: { person_id? (nur diese Person), order:["core:household","<pkg>:<key>",…], plan_order:["<domain>",…] } — aus den Manifesten wie bei core.fn_get_next_step, damit
--      core.fn_get_next_step dieselbe Antwort gibt wie beim Gruss.
--   Ausserhalb core.fn_in_reminder_window() -> leere Liste. Je Person mit Telegram-Verbindung, hoechstens ein Item:
--     * core.fn_reminder_allowed('advisor_resume', person) (Knopf rem:off:advisor_resume, Notschalter
--       cron_enable.advisor_resume) vor jedem Merker.
--     * lebender Denk-Schalter des Chats (agent.thinking_lease) oder offene Freigabe-Karte
--       (agent.fn_get_hitl_pending_state) -> heute nicht (naechster Lauf).
--     * heute schon ein Gruss-Vorschlag (ein next_step_day-Merker aus core.fn_next_step_offer_keys belegt) -> nicht.
--       Nur lesend: der Versand schreibt nichts in die Merker des naechsten Schritts.
--     * core.fn_get_next_step mit p.order/p.plan_order.
--       - kind plan, state draft -> Entwurfs-Erinnerung fuer genau diese Domain (can_write und reif sind dort geprueft;
--         "Angefangenes geht vor" macht das auch bei offenen Einrichtungs-Abschnitten wahr). Stufen ueber
--         core.fn_nudge_stage: source 'advisor_resume', Merker '<pid>:<domain>:<plan_id>:1|2' (ein neuer Entwurf hat
--         neue Merker; core.fn_get_next_step liest den Stufe-2-Merker fuer das Ende des Vorrangs), nur Entwuerfe juenger als advisor.rollout_draft_stale_days (30), Stillstand und Re-Arm ab draft.updated_at, Abstand 7 Tage, Re-Arm-Mindestabstand
--         advisor.resume_rearm_days (14), Quellen-Grenze onboarding_nudge.
--   Thema ({topic}): das zuletzt Gespeicherte im Entwurf (Maximum ueber Abschnitts- und Thema-saved_at, bei Gleichstand
--     das Thema): Thema-Text in Originalsprache, sonst der Katalog-Name <pkg>.plan_section.<key>, sonst ohne Teilsatz.
--   Rueckgabe {ok:true, items:[{person_id, chat_id, kind:'draft', stage, domain, package, plan_id, revision,
--     topic, open_tasks, latch (reservierter Merker), msg:[tpl…], buttons:[{text_key, data}]}]}.
--     draft: msg[0] core.advisor_resume.stage1|stage2 (revision: _revision) mit {plan} = <pkg>.plan.name und
--       {topic_part} = core.advisor_resume.topic_part {topic} oder ''; msg[1] bei offenen Punkten
--       core.advisor_resume.open_tasks {n} bzw. open_task_one; Knopf [Weiter] plan:resume:<domain>:<plan_id>.
--     Den zweiten Knopf [Nicht mehr erinnern] (rem:off:advisor_resume) setzt core.fn_open_items.
--   Aufrufer: core.fn_morning_claim. VOLATILE (reserviert Merker ueber core.fn_nudge_stage). INVOKER unter der Host-Rolle, search_path gepinnt, Body schema-qualifiziert. Kein Write-Tool: nur Merker.
--   Tests: tests/db/core/test_fn_advisor_resume_due.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_advisor_resume_due(p jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_out    jsonb := '[]'::jsonb;
    v_porder jsonb := CASE WHEN jsonb_typeof(p->'plan_order') = 'array' THEN p->'plan_order' ELSE '[]'::jsonb END;
    v_first  int;
    v_last   int;
    v_rearm  int;
    v_stale  int;
    r        record;
    v_chat   bigint;
    v_keys   jsonb;
    v_step   jsonb;
    v_scope  text;
    v_target text;
    v_draft  agent.advisor_plans%ROWTYPE;
    v_stage  int;
BEGIN
    IF NOT core.fn_in_reminder_window() THEN
        RETURN jsonb_build_object('ok', true, 'items', v_out);
    END IF;
    v_first := core.fn_config_require('core', 'advisor', 'resume_first_days')::int;
    v_last  := core.fn_config_require('core', 'advisor', 'resume_last_days')::int;
    IF v_first >= v_last THEN
        RAISE EXCEPTION 'config_invalid: core/advisor/resume_first_days (%) must be smaller than resume_last_days (%)', v_first, v_last
            USING ERRCODE = '22023';
    END IF;
    v_rearm := core.fn_config_require('core', 'advisor', 'resume_rearm_days')::int;
    v_stale := core.fn_config_require('core', 'advisor', 'rollout_draft_stale_days')::int;

    FOR r IN SELECT ap.person_id FROM agent.persons ap WHERE p->>'person_id' IS NULL OR ap.person_id = p->>'person_id' ORDER BY ap.person_id LOOP
        v_chat := agent.fn_person_chat_id(r.person_id);
        CONTINUE WHEN v_chat IS NULL;
        CONTINUE WHEN NOT core.fn_reminder_allowed('advisor_resume', r.person_id);
        CONTINUE WHEN EXISTS (SELECT 1 FROM agent.thinking_lease tl WHERE tl.chat_id = v_chat AND tl.expires_at > now())
                   OR agent.fn_get_hitl_pending_state(v_chat) IS NOT NULL;
        v_keys := core.fn_next_step_offer_keys(r.person_id, '', '', 0);
        CONTINUE WHEN EXISTS (SELECT 1 FROM jsonb_array_elements_text(COALESCE(v_keys->'day', '[]'::jsonb)) k
                               WHERE core.fn_notify_told('next_step_day', k));

        v_step := core.fn_get_next_step(jsonb_build_object('chat_id', v_chat::text, 'order', p->'order', 'plan_order', v_porder));

        IF v_step->>'kind' = 'plan' AND v_step->>'state' = 'draft' THEN
            SELECT COALESCE(cs.scope, 'household') INTO v_scope
              FROM core.advisors a LEFT JOIN core.context_scopes cs ON cs.context_name = a.plan_context
             WHERE a.domain = v_step->>'domain';
            v_target := CASE WHEN v_scope = 'per_user' THEN r.person_id END;
            v_draft := NULL;
            SELECT * INTO v_draft FROM agent.advisor_plans ap
             WHERE ap.domain = v_step->>'domain' AND ap.person_id IS NOT DISTINCT FROM v_target AND ap.status = 'draft';
            CONTINUE WHEN v_draft.id IS NULL OR v_draft.updated_at <= now() - make_interval(days => v_stale);

            v_stage := core.fn_nudge_stage(jsonb_build_object(
                'source', 'advisor_resume', 'key_prefix', r.person_id || ':' || v_draft.domain || ':' || v_draft.id,
                'person_id', r.person_id, 'idle_since', v_draft.updated_at,
                'rearm_since', v_draft.updated_at, 'first_days', v_first, 'last_days', v_last, 'gap_days', 7,
                'rearm_days', v_rearm, 'exclusive_sources', jsonb_build_array('onboarding_nudge')));
            CONTINUE WHEN v_stage IS NULL;

            v_out := v_out || jsonb_build_array(core.fn_advisor_resume_message(r.person_id, v_draft.domain, v_stage) || jsonb_build_object(
                'person_id', r.person_id, 'chat_id', v_chat, 'kind', 'draft', 'stage', v_stage,
                'latch', jsonb_build_object('source', 'advisor_resume', 'key', r.person_id || ':' || v_draft.domain || ':' || v_draft.id || ':' || v_stage)));

        END IF;
    END LOOP;

    RETURN jsonb_build_object('ok', true, 'items', v_out);
END;
$$;

REVOKE ALL ON FUNCTION core.fn_advisor_resume_due(jsonb) FROM public;

-- Die Nachricht zu einem angefangenen Plan (READ): {domain, package, plan_id, revision, topic, open_tasks, msg:[tpl…], buttons:[{text_key, data}]};
-- NULL, wenn die Person gerade keinen Entwurf in dieser Domain hat. p_stage 2 = letzte Erinnerung.
CREATE OR REPLACE FUNCTION core.fn_advisor_resume_message(p_pid text, p_domain text, p_stage int)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_pkg    text;
    v_target text;
    v_stage  int := p_stage;
    v_draft  agent.advisor_plans%ROWTYPE;
    v_rev    boolean;
    v_sec    text;
    v_tname  text;
    v_topic  jsonb;
    v_open   int;
    v_msg    jsonb;
BEGIN
    SELECT a.package, CASE WHEN cs.scope = 'per_user' THEN p_pid END INTO v_pkg, v_target
      FROM core.advisors a LEFT JOIN core.context_scopes cs ON cs.context_name = a.plan_context WHERE a.domain = p_domain;
    SELECT * INTO v_draft FROM agent.advisor_plans ap
     WHERE ap.domain = p_domain AND ap.person_id IS NOT DISTINCT FROM v_target AND ap.status = 'draft';
    IF v_pkg IS NULL OR v_draft.id IS NULL THEN
        RETURN NULL;
    END IF;

    v_rev := EXISTS (SELECT 1 FROM agent.advisor_plans ap WHERE ap.domain = v_draft.domain
                      AND ap.person_id IS NOT DISTINCT FROM v_target AND ap.status = 'active');
    -- zuletzt Gespeichertes: Abschnitte (pri 1) und ihre Themen (pri 0); kaputte Stempel zaehlen nicht
    v_sec := NULL; v_tname := NULL;
    SELECT x.sec, x.topic INTO v_sec, v_tname FROM (
        SELECT s.key AS sec, NULL::text AS topic, s.value->>'saved_at' AS at, 1 AS pri
          FROM jsonb_each(CASE WHEN jsonb_typeof(v_draft.interview_state) = 'object' THEN v_draft.interview_state ELSE '{}'::jsonb END) s
         WHERE jsonb_typeof(s.value) = 'object'
        UNION ALL
        SELECT s.key, t->>'topic', t->>'saved_at', 0
          FROM jsonb_each(CASE WHEN jsonb_typeof(v_draft.interview_state) = 'object' THEN v_draft.interview_state ELSE '{}'::jsonb END) s
         CROSS JOIN LATERAL jsonb_array_elements(CASE WHEN jsonb_typeof(s.value->'topics') = 'array' THEN s.value->'topics' ELSE '[]'::jsonb END) t
         WHERE jsonb_typeof(t) = 'object'
    ) x
     WHERE x.at IS NOT NULL AND pg_input_is_valid(x.at, 'timestamptz')
     ORDER BY x.at::timestamptz DESC, x.pri
     LIMIT 1;
    v_topic := CASE WHEN NULLIF(btrim(v_tname), '') IS NOT NULL THEN to_jsonb(left(btrim(v_tname), 60))
                    WHEN v_sec IS NOT NULL AND EXISTS (SELECT 1 FROM core.ui_texts ut WHERE ut.key = v_pkg || '.plan_section.' || v_sec)
                    THEN core.fn_ui_tpl(v_pkg || '.plan_section.' || v_sec) END;

    SELECT count(*) INTO v_open FROM agent.handoff_tasks t
     WHERE t.domain = v_draft.domain AND t.person_id = p_pid AND t.status IN ('open', 'working');

    v_msg := jsonb_build_array(core.fn_ui_tpl(
        CASE WHEN v_stage = 1 AND NOT v_rev THEN 'core.advisor_resume.stage1'
             WHEN v_stage = 1 THEN 'core.advisor_resume.stage1_revision'
             WHEN NOT v_rev THEN 'core.advisor_resume.stage2'
             ELSE 'core.advisor_resume.stage2_revision' END,
        jsonb_build_object('plan', core.fn_ui_tpl(v_pkg || '.plan.name'),
            'topic_part', CASE WHEN v_topic IS NULL THEN to_jsonb(''::text)
                               ELSE core.fn_ui_tpl('core.advisor_resume.topic_part', jsonb_build_object('topic', v_topic)) END)));
    IF v_open = 1 THEN
        v_msg := v_msg || jsonb_build_array(core.fn_ui_tpl('core.advisor_resume.open_task_one'));
    ELSIF v_open > 1 THEN
        v_msg := v_msg || jsonb_build_array(core.fn_ui_tpl('core.advisor_resume.open_tasks', jsonb_build_object('n', v_open)));
    END IF;
    RETURN jsonb_build_object('domain', v_draft.domain, 'package', v_pkg, 'plan_id', v_draft.id, 'revision', v_rev, 'topic', v_topic,
        'open_tasks', v_open, 'msg', v_msg, 'buttons', jsonb_build_array(jsonb_build_object(
            'text_key', 'core.nudge.btn_continue', 'data', 'plan:resume:' || v_draft.domain || ':' || v_draft.id)));
END;
$$;

REVOKE ALL ON FUNCTION core.fn_advisor_resume_message(text, text, int) FROM public;
