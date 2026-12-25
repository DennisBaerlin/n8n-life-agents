-- ============================================================
-- agent.fn_run_step(p) — Schritt im Protokoll eines Laufs anlegen
--   Eingabe p: {run_id, kind (model|tool|card|resume|write_started|error), name?, ref? (tool_use_id), ok?, code?, ms?, input_tokens?,
--     cache_write_tokens?, cache_read_tokens?, output_tokens?, content?}.
--   Rückgabe {ok:true, seq}. seq zählt je Lauf unter Zeilensperre, zwei gleichzeitige Schritte bekommen nie dieselbe Zahl.
--   RAISE, wenn der Lauf nicht running ist oder kind write_finished heißt: Diesen Schritt legt nur core.fn_run_write_finished in der
--   Transaktion des Schreibvorgangs an. Ein zweiter Schritt card oder write_started zum selben ref scheitert am Index run_steps_one_write.
--   Seiteneffekt: INSERT agent.run_steps, UPDATE agent.runs.last_seq.
--   Tests: tests/db/core/test_fn_run_lifecycle.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_run_step(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_run uuid := (p->>'run_id')::uuid;
    v_seq int;
BEGIN
    IF p->>'kind' = 'write_finished' THEN
        RAISE EXCEPTION 'fn_run_step: write_finished is recorded by core.fn_run_write_finished only';
    END IF;
    UPDATE agent.runs SET last_seq = last_seq + 1 WHERE run_id = v_run AND state = 'running' RETURNING last_seq INTO v_seq;
    IF v_seq IS NULL THEN
        RAISE EXCEPTION 'fn_run_step: run % is not running', v_run;
    END IF;
    INSERT INTO agent.run_steps (run_id, seq, kind, name, ref, ok, code, ms, input_tokens, cache_write_tokens, cache_read_tokens, output_tokens, content)
    VALUES (v_run, v_seq, p->>'kind', p->>'name', p->>'ref', (p->>'ok')::boolean, p->>'code', (p->>'ms')::int,
            (p->>'input_tokens')::int, (p->>'cache_write_tokens')::int, (p->>'cache_read_tokens')::int, (p->>'output_tokens')::int,
            NULLIF(p->'content', 'null'::jsonb));
    RETURN jsonb_build_object('ok', true, 'seq', v_seq);
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_run_step(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_run_step(jsonb) FROM context_ro;
    END IF;
END $$;
