-- ============================================================
-- agent.fn_recover_updates(p) — Eingang nach einem Neustart aufräumen: Was darf noch einmal laufen, was ist verloren?
--   Beim Start des Dienstes, nach agent.fn_run_recover (das die abgebrochenen Läufe beendet und selbst meldet). Eingabe p: {}.
--   Rückgabe {ok:true, chats:[Chats mit offener Nachricht], taps:[update_id offener Tipps], messages:[{chat_id, text}]}. Senden muss sie der
--   Aufrufer. Je Nachricht in Arbeit:
--     mit Lauf: nie wiederholt, also done. Ohne Code, wenn der Lauf auf eine Karte wartet oder seine Antwort draußen ist, sonst interrupted.
--     ohne Lauf: wieder new, dasselbe Bündel mit seinem result; beim runtime.update_attempts-ten Versuch done mit gave_up und, bei einer
--     Nachricht eines Haushaltsmitglieds, core.dispatch.no_answer. Fremde hören nichts.
--   Jeder beendete Lauf mit turn: Die Antwort ist nicht nachgewiesen. Eine Meldung wie agent.fn_run_recover, dann agent.fn_finish_turn; keine
--   Meldung, wenn der Chat inzwischen jemand anderem gehört oder ein Folge-Lauf desselben Tipps für ihn spricht: turn.told, oder der
--   Folge-Lauf steht mit turn.earlier noch aus. Wiederholt: keine zweite Meldung.
--   Seiteneffekt: UPDATE agent.tg_updates, agent.runs; DELETE agent.hitl_pending, agent.thinking_lease.
--   Tests: tests/db/core/test_fn_tg_updates.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_recover_updates(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_attempts int := core.fn_config_require('core', 'runtime', 'update_attempts')::int;
    v_row      record;
    v_sender   jsonb;
    v_code     text;
    v_msgs     jsonb := '[]'::jsonb;
BEGIN
    FOR v_row IN
        SELECT u.update_id, u.kind, u.chat_id, u.attempts, r.state AS run_state, r.error_code, r.turn
          FROM agent.tg_updates u LEFT JOIN agent.runs r ON r.run_id = u.run_id
         WHERE u.state = 'working' AND u.lead_id = u.update_id AND r.state IS DISTINCT FROM 'running'
         ORDER BY u.update_id
    LOOP
        IF v_row.run_state IS NOT NULL THEN
            v_code := CASE WHEN v_row.run_state <> 'waiting' AND (v_row.turn IS NOT NULL OR v_row.error_code = 'interrupted') THEN 'interrupted' END;
        ELSIF v_row.attempts >= v_attempts THEN
            v_code := 'gave_up';
            v_sender := agent.fn_run_sender(v_row.chat_id);
            IF v_row.kind = 'message' AND v_sender->>'person_id' IS NOT NULL THEN
                v_msgs := v_msgs || jsonb_build_object('chat_id', v_row.chat_id, 'text', core.fn_ui_text('core.dispatch.no_answer', v_sender->>'lang'));
            END IF;
        ELSE
            UPDATE agent.tg_updates SET state = 'new', claimed_at = NULL WHERE lead_id = v_row.update_id AND state = 'working';
            CONTINUE;
        END IF;
        PERFORM agent.fn_finish_update(jsonb_build_object('update_id', v_row.update_id, 'code', v_code));
    END LOOP;

    FOR v_row IN SELECT r.run_id, r.chat_id, r.person_id,
                        r.turn ? 'told' OR EXISTS (SELECT 1 FROM agent.runs n WHERE n.turn->'earlier' ? r.run_id::text) AS covered
                   FROM agent.runs r WHERE r.turn IS NOT NULL AND r.finished_at IS NOT NULL ORDER BY r.started_at, r.run_id
    LOOP
        IF NOT v_row.covered AND v_row.person_id IS NOT DISTINCT FROM agent.fn_run_sender(v_row.chat_id)->>'person_id' THEN
            v_msgs := v_msgs || agent.fn_run_lost_message(v_row.run_id, v_row.chat_id);
        END IF;
        PERFORM agent.fn_finish_turn(jsonb_build_object('run_id', v_row.run_id, 'chat_id', v_row.chat_id));
    END LOOP;

    RETURN (SELECT jsonb_build_object('ok', true, 'messages', v_msgs,
                       'chats', COALESCE(jsonb_agg(DISTINCT chat_id) FILTER (WHERE kind = 'message'), '[]'::jsonb),
                       'taps', COALESCE(jsonb_agg(update_id ORDER BY update_id) FILTER (WHERE kind = 'callback'), '[]'::jsonb))
              FROM agent.tg_updates WHERE state = 'new');
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_recover_updates(jsonb) FROM public;
