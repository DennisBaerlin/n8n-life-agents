-- ============================================================
-- agent.fn_run_step(p) — Schritt im Protokoll eines Laufs anlegen
--   Eingabe p: {run_id, kind (model|tool|card|resume|write_started|error), name?, ref? (tool_use_id), ok?, code?, ms?, input_tokens?,
--     cache_write_tokens?, cache_read_tokens?, output_tokens?, content?}.
--   Rückgabe {ok:true, seq}. seq zählt je Lauf unter Zeilensperre, zwei gleichzeitige Schritte bekommen nie dieselbe Zahl.
--   RAISE, wenn der Lauf nicht running ist oder kind write_finished heißt: Diesen Schritt legt nur core.fn_run_write_finished in der
--   Transaktion des Schreibvorgangs an. Ein zweiter Schritt card oder write_started zum selben ref scheitert am Index run_steps_one_write.
--   Seiteneffekt: agent.fn_run_step_add.
--   Tests: tests/db/core/test_fn_run_lifecycle.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_run_step(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
    IF p->>'kind' = 'write_finished' THEN
        RAISE EXCEPTION 'fn_run_step: write_finished is recorded by core.fn_run_write_finished only';
    END IF;
    RETURN agent.fn_run_step_add(p);
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_run_step(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_run_step(jsonb) FROM context_ro;
    END IF;
END $$;
