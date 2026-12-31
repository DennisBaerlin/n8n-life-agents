-- ============================================================
-- fn_plan_share_note (WRITE, SECURITY DEFINER) — "Erwachsene informieren": der neue Plan kommt mit ihrer Morgen-Nachricht
--   Gerufen vom Dienst (provisioning/kern/src/ingress/menus/share_plan.ts) nach dem Owner-Tipp plan:share:<domain>:<version>. Prueft (auch wenn der
--   Handler schon prueft — alte Karten, Doppel-Tipp): Absender = Owner, p.version = aktive Version des Haushalts-Plans
--   (core.fn_household_plan_active, sonst reason 'stale'). Empfaenger = core.fn_plan_adult_recipients (Rolle partner,
--   Chat, plan_news erlaubt — darin auch der Notschalter cron_enable.plan_news). Je Empfaenger core.fn_morning_note mit plan_id: Am Morgen
--   zaehlen Schalter und aktive Version noch einmal.
--   Einmal je Person und Plan: Merker core.notification_state source 'plan_news', key '<pid>:<domain>:p<plan_id>', gesetzt nur, wenn die Notiz
--   gespeichert ist. Key an der plan_id (nicht der Version): ein Daten-Reset beginnt wieder bei Version 1, die plan_id (serial) nie.
--   Die Zusammenfassung steht nur dabei, wenn die Sprache der Person die der gespeicherten Zusammenfassung ist (change_summary_lang): der
--   Text wird nie uebersetzt; sonst erklaert der Berater die Aenderungen in ihrer Sprache. Auf 1500 Zeichen gekappt.
--   p: { domain, version, chat_id (Tapper aus dem Callback, nie vom Modell) } (alle drei Pflicht)
--   Rueckgabe: {ok:true, sent, failed, already, none} | {ok:false, reason: owner_only|stale|unknown_plan}. Nie RAISE.
--   SECURITY DEFINER, search_path gepinnt; EXECUTE nur die Host-Rolle (REVOKE PUBLIC).
--   Tests: tests/db/core/test_fn_plan_share_note.sql
-- ============================================================
DROP FUNCTION IF EXISTS core.fn_plan_share_targets(jsonb);
DROP FUNCTION IF EXISTS core.fn_plan_share_mark(jsonb);
CREATE OR REPLACE FUNCTION core.fn_plan_share_note(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_domain  text := COALESCE(p->>'domain', '');
    v_chat    text := COALESCE(p->>'chat_id', '');
    v_version int;
    v_plan    record;
    v_key     text;
    v_plan_t  jsonb;
    v_sent    int := 0;
    v_failed  int := 0;
    v_already int := 0;
    r         record;
BEGIN
    BEGIN
        v_version := NULLIF(p->>'version', '')::int;
    EXCEPTION WHEN OTHERS THEN
        v_version := NULL;
    END;
    IF NOT core.fn_chat_id_numeric(v_chat) OR (agent.fn_resolve_sender(v_chat::bigint)->>'role') IS DISTINCT FROM 'owner' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'owner_only');
    END IF;
    SELECT * INTO v_plan FROM core.fn_household_plan_active(v_domain);
    IF NOT FOUND THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'unknown_plan');
    END IF;
    IF v_version IS DISTINCT FROM v_plan.version THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'stale');
    END IF;

    v_plan_t := core.fn_ui_tpl(v_plan.package || '.plan.name');
    FOR r IN SELECT * FROM core.fn_plan_adult_recipients(v_domain) LOOP
        v_key := r.person_id || ':' || v_domain || ':p' || v_plan.plan_id;
        IF core.fn_notify_told('plan_news', v_key) THEN
            v_already := v_already + 1;
        ELSIF core.fn_morning_note(jsonb_build_object('person_id', r.person_id, 'grp', 'plan_' || v_domain, 'key', 'plan:' || v_plan.plan_id,
                'plan_id', v_plan.plan_id, 'reminder', 'plan_news', 'emoji', '📋', 'name', v_plan_t,
                'text', core.fn_ui_tpl('core.plan_share.morning_text'), 'button', core.fn_ui_tpl('core.plan_share.btn_morning'),
                'head', core.fn_ui_tpl('core.plan_share.member_title', jsonb_build_object('plan', v_plan_t)),
                'detail', CASE WHEN v_plan.change_summary IS NOT NULL AND r.lang IS NOT DISTINCT FROM v_plan.change_summary_lang
                               THEN core.fn_ui_tpl('core.plan_share.member_summary', jsonb_build_object('summary', left(v_plan.change_summary, 1500)))
                               ELSE core.fn_ui_tpl('core.plan_share.member_other_lang') END,
                'buttons', jsonb_build_array(
                    jsonb_build_array(jsonb_build_object('text', core.fn_ui_tpl('core.plan_share.btn_explain'), 'data', 'plan:explain:' || v_domain)),
                    jsonb_build_array(jsonb_build_object('text', core.fn_ui_tpl('core.plan_share.btn_wish'), 'data', 'plan:wish:' || v_domain)),
                    jsonb_build_array(jsonb_build_object('text', core.fn_ui_tpl('core.plan_share.btn_stop'), 'data', 'rem:off:plan_news')))))->>'ok' = 'true' THEN
            PERFORM core.fn_should_notify('plan_news', v_key);
            v_sent := v_sent + 1;
        ELSE
            v_failed := v_failed + 1;
        END IF;
    END LOOP;

    RETURN jsonb_build_object('ok', true, 'sent', v_sent, 'failed', v_failed, 'already', v_already, 'none', v_sent + v_failed + v_already = 0);
END;
$$;

REVOKE ALL ON FUNCTION core.fn_plan_share_note(jsonb) FROM public;
