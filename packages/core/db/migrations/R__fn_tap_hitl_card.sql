-- ============================================================
-- agent.fn_tap_hitl_card(p) — Registry-Handler des Callback-Prefix 'hitl' (member_permeable): Tipp auf eine Karte des HITL-Gates
--   callback_data hitl:<token>:<wahl>. Prueft Privatchat, Empfaenger, Stand, Ablauf und ob der Knopf zur Karte gehoert; vermerkt dann
--   atomar die Wahl (nur der erste Tipp). Der Dispatcher hat den Absender schon neu aufgeloest; im Privatchat ist chat_id die Person.
--   Eingabe p: {data, chat_id, chat_type}.
--   Rueckgabe: Entscheidung {ok:true, route:'hitl', action:'decide', choice, stage, resume_url} | Als Text zeigen {ok:true, route:'hitl',
--     action:'text', token} (vermerkt nichts; die Texte liest core.sub_hitl_send aus der Zeile) | {ok:false, reason, toast}; reasons not_private_chat,
--     not_yours, expired (auch unbekanntes Token und abgelaufene Wartegrenze), already_decided, unknown_choice, error (unerwarteter Fehler). Nie RAISE.
--   Die Info an den Owner laeuft nicht ab: sie entscheidet nichts, und der Owner liest sie oft erst spaeter.
--   resume_url ist kein Schutz: geschrieben wird nur mit der hier vermerkten Wahl.
--   Seiteneffekt: UPDATE agent.hitl_cards. SECURITY DEFINER.
--   Tests: tests/db/core/test_fn_hitl_card.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_tap_hitl_card(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_data   text := COALESCE(p->>'data', '');
    v_token  text := split_part(v_data, ':', 2);
    v_choice text := split_part(v_data, ':', 3);
    v_chat   text := COALESCE(p->>'chat_id', '');
    v_lang   text := agent.fn_person_lang(core.fn_chat_person(v_chat)->>'person_id')->>'lang';
    v_row    agent.hitl_cards%ROWTYPE;
    v_reason text;
BEGIN
    IF COALESCE(p->>'chat_type', '') <> 'private' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'not_private_chat',
            'toast', core.fn_ui_text('core.toast.prompt_private_only', v_lang));
    END IF;
    SELECT * INTO v_row FROM agent.hitl_cards WHERE token = v_token FOR UPDATE;
    v_reason := CASE
        WHEN v_row.token IS NULL THEN 'expired'
        WHEN v_chat <> v_row.approver_uid::text THEN 'not_yours'
        WHEN v_row.status IN ('decided', 'closed') THEN 'already_decided'
        WHEN v_row.status <> 'open' OR (v_row.expires_at <= now() AND v_row.stage <> 'info') THEN 'expired'
        WHEN v_data <> 'hitl:' || v_token || ':' || v_choice OR NOT v_choice = ANY (v_row.choices) THEN 'unknown_choice'
    END;
    IF v_reason IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', v_reason, 'toast', core.fn_ui_text(CASE v_reason
            WHEN 'not_yours' THEN 'core.hitl.unauthorized' WHEN 'already_decided' THEN 'core.hitl.tap_done'
            WHEN 'unknown_choice' THEN 'core.toast.prompt_outdated' ELSE 'core.hitl.tap_expired' END, v_lang));
    END IF;
    IF v_choice = 't' THEN
        RETURN jsonb_build_object('ok', true, 'route', 'hitl', 'action', 'text', 'token', v_token);
    END IF;
    UPDATE agent.hitl_cards SET choice = v_choice, status = 'decided', decided_at = now()
     WHERE token = v_token AND status = 'open' AND choice IS NULL;
    RETURN jsonb_build_object('ok', true, 'route', 'hitl', 'action', 'decide', 'choice', v_choice, 'stage', v_row.stage,
        'resume_url', v_row.resume_url);
EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'error', 'toast', core.fn_ui_text('core.toast.prompt_save_failed', v_lang));
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_tap_hitl_card(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_tap_hitl_card(JSONB) FROM context_ro;
    END IF;
END $$;
