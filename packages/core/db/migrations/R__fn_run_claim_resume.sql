-- ============================================================
-- agent.fn_run_claim_resume(p) — eine wartende Kette genau einmal zum Weitermachen übernehmen
--   Eingabe p: {run_id (unterste Ebene), abort? (Karte konnte nicht gesendet werden: nicht auf sie warten),
--     claim_id? (eigene uuid des Aufrufers, für agent.fn_run_recover, falls die Bestätigung verloren geht)}.
--   Rückgabe {ok:true, frames (oberste Ebene zuerst: run_id, agent, depth, task, snapshot, history, notes, pending),
--     card:{outcome, choice, messages, stage}, sender (agent.fn_run_sender), deliver und turn (der Wurzel)}
--     | {ok:false, reason:'not_waiting' (jemand anders war schneller) | 'card_open'}.
--   Setzt die ganze Kette auf running und schließt die Karte (agent.fn_close_hitl_card) in derselben Transaktion: Genau ein Aufruf
--   bekommt die Wahl. abort gibt nie frei, es zählt allein die vermerkte Wahl. Karte nicht mehr vorhanden: outcome expired.
--   RAISE, wenn run_id auf einen Unter-Agenten wartet statt auf eine Karte.
--   Seiteneffekt: UPDATE agent.runs (pending geleert) und agent.hitl_cards; Sperren Eltern vor Kind, dann Karte.
--   Tests: tests/db/core/test_fn_run_park.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_run_claim_resume(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_run    uuid := (p->>'run_id')::uuid;
    v_leaf   agent.runs%ROWTYPE;
    v_ids    uuid[];
    v_card   agent.hitl_cards%ROWTYPE;
    v_close  jsonb;
    v_frames jsonb;
    v_deliver text;
    v_turn   jsonb;
BEGIN
    -- Eltern ändern sich nie: die Kette nach oben lässt sich ohne Sperre lesen, dann von oben sperren.
    WITH RECURSIVE up AS (
        SELECT r.run_id, r.parent_run_id FROM agent.runs r WHERE r.run_id = v_run
        UNION ALL
        SELECT r.run_id, r.parent_run_id FROM agent.runs r JOIN up ON r.run_id = up.parent_run_id
    )
    SELECT array_agg(up.run_id) INTO v_ids FROM up;
    PERFORM 1 FROM agent.runs WHERE run_id = ANY (v_ids) ORDER BY depth FOR UPDATE;

    SELECT * INTO v_leaf FROM agent.runs WHERE run_id = v_run;
    IF NOT FOUND OR v_leaf.state <> 'waiting' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'not_waiting');
    END IF;
    IF v_leaf.pending->>'kind' <> 'write' THEN
        RAISE EXCEPTION 'fn_run_claim_resume: run % waits for its agent, resume the innermost run', v_run;
    END IF;

    SELECT * INTO v_card FROM agent.hitl_cards WHERE token = v_leaf.card_token FOR UPDATE;
    IF v_card.status = 'open' AND v_card.expires_at > now() AND NOT COALESCE((p->>'abort')::boolean, false) THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'card_open');
    END IF;
    v_close := CASE WHEN v_card.token IS NULL THEN '{"outcome":"expired","choice":null,"messages":[]}'::jsonb
                    ELSE agent.fn_close_hitl_card(jsonb_build_object('token', v_card.token)) END;

    SELECT jsonb_agg(jsonb_build_object('run_id', r.run_id, 'agent', r.name, 'depth', r.depth, 'task', COALESCE(r.task, ''),
                                        'snapshot', r.snapshot, 'history', r.history, 'notes', COALESCE(r.notes, '[]'::jsonb),
                                        'pending', r.pending) ORDER BY r.depth),
           max(r.deliver) FILTER (WHERE r.parent_run_id IS NULL), (array_agg(r.turn ORDER BY r.depth))[1]
      INTO v_frames, v_deliver, v_turn
      FROM agent.runs r WHERE r.run_id = ANY (v_ids);
    UPDATE agent.runs SET state = 'running', pending = NULL, claim_id = (p->>'claim_id')::uuid WHERE run_id = ANY (v_ids);

    RETURN jsonb_build_object('ok', true, 'frames', v_frames, 'sender', agent.fn_run_sender(v_leaf.chat_id), 'deliver', v_deliver, 'turn', v_turn,
        'card', jsonb_build_object('outcome', v_close->'outcome', 'choice', v_close->'choice', 'messages', v_close->'messages',
                                   'stage', COALESCE(v_card.stage, v_leaf.pending->>'stage')));
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_run_claim_resume(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_run_claim_resume(jsonb) FROM context_ro;
    END IF;
END $$;
