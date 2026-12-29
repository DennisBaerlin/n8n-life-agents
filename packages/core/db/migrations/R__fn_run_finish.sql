-- ============================================================
-- agent.fn_run_finish(p) — Lauf beenden
--   Eingabe p: {run_id, state (done|failed|expired), output?, error_code? (Pflicht bei failed, sonst verboten)}.
--   Rückgabe {ok:true} | {ok:false, reason:'not_running'}. Leert snapshot, history, notes und pending. RAISE bei offenem Unter-Lauf
--   oder unbekanntem Lauf.
--   Bei failed räumt sie in derselben Transaktion auf: Jede Karte des Laufs wird geschlossen (gibt nie etwas frei) und die
--   Karte-offen-Sperre des Chats fällt. Die Karten findet sie über die Schritte card: execution_id = kern-<run_id>-<seq>.
--   Seiteneffekt: UPDATE agent.runs; bei failed auch agent.hitl_cards und agent.hitl_pending.
--   Tests: tests/db/core/test_fn_run_lifecycle.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_run_finish(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_run   uuid := (p->>'run_id')::uuid;
    v_state text;
    v_gate  text;
BEGIN
    IF COALESCE(p->>'state', '') NOT IN ('done', 'failed', 'expired') THEN
        RAISE EXCEPTION 'fn_run_finish: state must be done, failed or expired';
    END IF;
    SELECT state INTO v_state FROM agent.runs WHERE run_id = v_run FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'fn_run_finish: unknown run %', v_run;
    END IF;
    IF v_state <> 'running' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'not_running');
    END IF;
    IF EXISTS (SELECT 1 FROM agent.runs WHERE parent_run_id = v_run AND state IN ('running', 'waiting')) THEN
        RAISE EXCEPTION 'fn_run_finish: run % still has an open child', v_run;
    END IF;

    UPDATE agent.runs
       SET state = p->>'state', output = p->>'output', error_code = p->>'error_code', finished_at = now(),
           snapshot = NULL, history = NULL, notes = NULL, pending = NULL
     WHERE run_id = v_run;
    IF p->>'state' = 'failed' THEN
        FOR v_gate IN SELECT 'kern-' || run_id || '-' || seq FROM agent.run_steps WHERE run_id = v_run AND kind = 'card' ORDER BY seq
        LOOP
            PERFORM agent.fn_close_hitl_card(jsonb_build_object('execution_id', v_gate));
            PERFORM agent.fn_set_hitl_pending_released(jsonb_build_object('execution_id', v_gate, 'grace_minutes', 0));
        END LOOP;
    END IF;
    RETURN jsonb_build_object('ok', true);
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_run_finish(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_run_finish(jsonb) FROM context_ro;
    END IF;
END $$;
