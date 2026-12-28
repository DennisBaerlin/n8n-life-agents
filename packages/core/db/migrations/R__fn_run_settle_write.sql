-- ============================================================
-- agent.fn_run_settle_write(p) — klärt endgültig, ob ein Schreibvorgang gespeichert ist
--   Für den Fall, dass die Verbindung während der Schreib-Transaktion abriss. Eingabe p: {run_id, ref (tool_use_id)}.
--   Rückgabe {ok:true, finished:true, result_ok, content (Rückgabe der Schreib-fn)} | {ok:true, finished:false}.
--   Sperrt die Lauf-Zeile und wartet damit auf ein noch laufendes COMMIT. Fehlt write_finished, legt sie den Schritt error mit code
--   write_void an: Eine liegen gebliebene Transaktion scheitert danach in core.fn_run_write_finished, es kommt also nichts mehr nach.
--   Wiederholbar mit gleichem Ergebnis. Lauf nicht mehr running: nur lesen. Unbekannter Lauf: RAISE.
--   Seiteneffekt: höchstens ein INSERT agent.run_steps je ref.
--   Tests: tests/db/core/test_fn_run_write.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_run_settle_write(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_run   uuid := (p->>'run_id')::uuid;
    v_ref   text := NULLIF(p->>'ref', '');
    v_state text;
    v_done  agent.run_steps%ROWTYPE;
BEGIN
    IF v_ref IS NULL THEN
        RAISE EXCEPTION 'fn_run_settle_write: ref is required';
    END IF;
    SELECT state INTO v_state FROM agent.runs WHERE run_id = v_run FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'fn_run_settle_write: unknown run %', v_run;
    END IF;
    -- Eigene Anweisung nach der Sperre: ein COMMIT, auf das sie gewartet hat, zählt mit.
    SELECT * INTO v_done FROM agent.run_steps WHERE run_id = v_run AND kind = 'write_finished' AND ref = v_ref;
    IF FOUND THEN
        RETURN jsonb_build_object('ok', true, 'finished', true, 'result_ok', v_done.ok, 'content', v_done.content);
    END IF;
    IF v_state = 'running'
       AND NOT EXISTS (SELECT 1 FROM agent.run_steps WHERE run_id = v_run AND kind = 'error' AND ref = v_ref AND code = 'write_void') THEN
        PERFORM agent.fn_run_step(jsonb_build_object('run_id', v_run, 'kind', 'error', 'ref', v_ref, 'ok', false, 'code', 'write_void',
            'name', (SELECT name FROM agent.run_steps WHERE run_id = v_run AND kind = 'write_started' AND ref = v_ref)));
    END IF;
    RETURN jsonb_build_object('ok', true, 'finished', false);
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_run_settle_write(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_run_settle_write(jsonb) FROM context_ro;
    END IF;
END $$;
