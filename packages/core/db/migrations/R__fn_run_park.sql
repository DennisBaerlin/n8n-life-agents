-- ============================================================
-- agent.fn_run_park(p) — eine Kette von Läufen auf die Antwort einer Karte warten lassen
--   Eingabe p: {token (Karte aus agent.fn_open_hitl_card), frames: [{run_id, snapshot, history, notes?, pending}] (oberste Ebene zuerst)}.
--   Rückgabe {ok:true, run_id} (unterste Ebene). Alle Ebenen gehen in einer Anweisung auf waiting: Ein Absturz lässt nie eine halbe
--   Kette zurück. card_token steht nur an der untersten Ebene. Andere Felder eines Rahmens (agent, depth, task) werden nicht geschrieben.
--   RAISE, wenn die Ebenen nicht genau die Kette Wurzel bis Blatt sind, eine nicht running ist, die unterste nicht pending.kind write
--   und alle anderen nicht agent haben oder die Karte nicht open oder decided ist.
--   Seiteneffekt: UPDATE agent.runs; Sperren Eltern vor Kind.
--   Tests: tests/db/core/test_fn_run_park.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_run_park(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_frames jsonb := COALESCE(p->'frames', '[]'::jsonb);
    v_n      int := jsonb_array_length(v_frames);
    v_frame  jsonb;
    v_row    agent.runs%ROWTYPE;
    v_prev   uuid;
BEGIN
    IF v_n = 0 THEN
        RAISE EXCEPTION 'fn_run_park: frames are required';
    END IF;
    FOR i IN 0 .. v_n - 1 LOOP
        v_frame := v_frames->i;
        SELECT * INTO v_row FROM agent.runs WHERE run_id = (v_frame->>'run_id')::uuid FOR UPDATE;
        IF NOT FOUND OR v_row.parent_run_id IS DISTINCT FROM v_prev THEN
            RAISE EXCEPTION 'fn_run_park: frames must be the chain from the root run to its open child';
        END IF;
        IF v_row.state <> 'running' THEN
            RAISE EXCEPTION 'fn_run_park: run % is not running', v_row.run_id;
        END IF;
        IF v_frame->'pending'->>'kind' IS DISTINCT FROM (CASE WHEN i = v_n - 1 THEN 'write' ELSE 'agent' END) THEN
            RAISE EXCEPTION 'fn_run_park: the last frame waits for a write, every other frame for its agent';
        END IF;
        v_prev := v_row.run_id;
    END LOOP;
    IF EXISTS (SELECT 1 FROM agent.runs WHERE parent_run_id = v_prev AND state IN ('running', 'waiting')) THEN
        RAISE EXCEPTION 'fn_run_park: run % still has an open child', v_prev;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM agent.hitl_cards WHERE token = p->>'token' AND status IN ('open', 'decided')) THEN
        RAISE EXCEPTION 'fn_run_park: the card is not open';
    END IF;

    UPDATE agent.runs r
       SET state = 'waiting', parked_at = now(), snapshot = f.frame->'snapshot', history = f.frame->'history',
           notes = NULLIF(f.frame->'notes', 'null'::jsonb), pending = f.frame->'pending',
           card_token = CASE WHEN f.ord = v_n THEN p->>'token' END
      FROM jsonb_array_elements(v_frames) WITH ORDINALITY AS f(frame, ord)
     WHERE r.run_id = (f.frame->>'run_id')::uuid;
    RETURN jsonb_build_object('ok', true, 'run_id', v_prev);
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_run_park(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_run_park(jsonb) FROM context_ro;
    END IF;
END $$;
