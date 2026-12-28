-- ============================================================
-- core.fn_run_write_finished(p) — hält fest, dass ein Schreibvorgang ausgeführt wurde; läuft in dessen Transaktion
--   Aufruf direkt nach der Schreib-fn, unter derselben Rolle: Schritt und Änderung werden zusammen gespeichert oder gar nicht.
--   Eingabe p: {run_id, ref (tool_use_id), ok (Ergebnis der Schreib-fn), ms?, content? (ihre Rückgabe)}. Rückgabe {ok:true, seq}.
--   Sperrt zuerst die Lauf-Zeile. RAISE (nimmt damit den Schreibvorgang zurück), wenn der Lauf nicht running ist, write_started zu ref
--   fehlt oder der Vorgang schon aufgegeben wurde (agent.fn_run_settle_write). Ein zweiter Aufruf scheitert am Index run_steps_one_write:
--   ein Ja, ein Schreibvorgang. name übernimmt sie aus write_started.
--   Seiteneffekt: agent.fn_run_step_add. SECURITY DEFINER in core: Paket-Rollen haben kein USAGE auf agent.
--   EXECUTE für <pkg>_rw: core.fn_provision_package_roles, bei jeder Installation und jedem Update.
--   Tests: tests/db/core/test_fn_run_write.sql, tests/db/cross/test_role_permissions.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_run_write_finished(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_run  uuid := (p->>'run_id')::uuid;
    v_ref  text := p->>'ref';
    v_name text;
BEGIN
    PERFORM 1 FROM agent.runs WHERE run_id = v_run FOR UPDATE;
    -- Eigene Anweisung nach der Sperre: sieht auch, was ein anderer inzwischen festgeschrieben hat.
    SELECT name INTO v_name FROM agent.run_steps WHERE run_id = v_run AND kind = 'write_started' AND ref = v_ref;
    IF v_name IS NULL THEN
        RAISE EXCEPTION 'fn_run_write_finished: run % has no write_started for this ref', v_run;
    END IF;
    IF EXISTS (SELECT 1 FROM agent.run_steps WHERE run_id = v_run AND kind = 'error' AND ref = v_ref AND code = 'write_void') THEN
        RAISE EXCEPTION 'fn_run_write_finished: this write of run % was given up', v_run;
    END IF;
    RETURN agent.fn_run_step_add(jsonb_build_object('run_id', v_run, 'kind', 'write_finished', 'name', v_name, 'ref', v_ref,
        'ok', p->'ok', 'ms', p->'ms', 'content', p->'content'));
END;
$$;

REVOKE ALL ON FUNCTION core.fn_run_write_finished(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION core.fn_run_write_finished(jsonb) FROM context_ro;
    END IF;
END $$;
