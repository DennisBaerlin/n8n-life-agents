-- ============================================================
-- agent.fn_run_step_add(p) — nummeriert einen Schritt und schreibt ihn ins Protokoll eines Laufs
--   Gemeinsamer Teil von agent.fn_run_step und core.fn_run_write_finished; nur diese beiden rufen sie auf, denn sie prüft kind nicht.
--   Eingabe p: {run_id, kind, name?, ref?, ok?, code?, ms?, input_tokens?, cache_write_tokens?, cache_read_tokens?, output_tokens?,
--     content?}, Bedeutung wie in agent.fn_run_step. Rückgabe {ok:true, seq}. Sperrt die Lauf-Zeile bis zum Ende der Transaktion: Zwei
--   gleichzeitige Schritte bekommen nie dieselbe Zahl. RAISE, wenn der Lauf fehlt oder nicht running ist.
--   Seiteneffekt: INSERT agent.run_steps, UPDATE agent.runs.last_seq.
--   Tests: tests/db/core/test_fn_run_lifecycle.sql, tests/db/core/test_fn_run_write.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_run_step_add(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_run uuid := (p->>'run_id')::uuid;
    v_seq int;
BEGIN
    UPDATE agent.runs SET last_seq = last_seq + 1 WHERE run_id = v_run AND state = 'running' RETURNING last_seq INTO v_seq;
    IF v_seq IS NULL THEN
        RAISE EXCEPTION 'fn_run_step_add: run % is not running', v_run;
    END IF;
    INSERT INTO agent.run_steps (run_id, seq, kind, name, ref, ok, code, ms, input_tokens, cache_write_tokens, cache_read_tokens, output_tokens, content)
    VALUES (v_run, v_seq, p->>'kind', p->>'name', p->>'ref', (p->>'ok')::boolean, p->>'code', (p->>'ms')::int,
            (p->>'input_tokens')::int, (p->>'cache_write_tokens')::int, (p->>'cache_read_tokens')::int, (p->>'output_tokens')::int,
            NULLIF(p->'content', 'null'::jsonb));
    RETURN jsonb_build_object('ok', true, 'seq', v_seq);
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_run_step_add(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_run_step_add(jsonb) FROM context_ro;
    END IF;
END $$;
