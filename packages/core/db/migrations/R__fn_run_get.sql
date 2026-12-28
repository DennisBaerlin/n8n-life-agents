-- ============================================================
-- agent.fn_run_get(p) (READ-ONLY) — Stand eines Laufs für den Aufrufer, der die Antwort abholt
--   Eingabe p: {run_id}. Rückgabe {ok:true, run:{run_id, name, state, output, error_code, started_at, finished_at},
--     writes:[{ref, name, finished, ok, content (Rückgabe der Schreib-fn)}] (je write_started, in Reihenfolge)}
--     | {ok:false, reason:'not_found'} (auch bei einer Kennung, die keine UUID ist).
--   finished:false heißt nur „noch nicht festgehalten“; endgültig klärt es agent.fn_run_settle_write.
--   Tests: tests/db/core/test_fn_run_write.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_run_get(p jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_run agent.runs%ROWTYPE;
BEGIN
    IF pg_input_is_valid(COALESCE(p->>'run_id', ''), 'uuid') THEN
        SELECT * INTO v_run FROM agent.runs WHERE run_id = (p->>'run_id')::uuid;
    END IF;
    IF v_run.run_id IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'not_found');
    END IF;
    RETURN jsonb_build_object('ok', true,
        'run', jsonb_build_object('run_id', v_run.run_id, 'name', v_run.name, 'state', v_run.state, 'output', v_run.output,
                                  'error_code', v_run.error_code, 'started_at', v_run.started_at, 'finished_at', v_run.finished_at),
        'writes', (SELECT COALESCE(jsonb_agg(jsonb_build_object('ref', s.ref, 'name', s.name, 'finished', w.seq IS NOT NULL,
                                                                'ok', w.ok, 'content', w.content) ORDER BY s.seq), '[]'::jsonb)
                     FROM agent.run_steps s
                     LEFT JOIN agent.run_steps w ON w.run_id = s.run_id AND w.ref = s.ref AND w.kind = 'write_finished'
                    WHERE s.run_id = v_run.run_id AND s.kind = 'write_started'));
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_run_get(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_run_get(jsonb) FROM context_ro;
    END IF;
END $$;
