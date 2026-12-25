-- ============================================================
-- core.fn_run_write_finished(p) — hält fest, dass ein Schreibvorgang ausgeführt wurde; läuft in dessen Transaktion
--   Aufruf direkt nach der Schreib-fn, unter derselben Rolle: Schritt und Änderung werden zusammen gespeichert oder gar nicht.
--   Eingabe p: {run_id, ref (tool_use_id), ok (Ergebnis der Schreib-fn), ms?, content? (ihre Rückgabe)}. Rückgabe {ok:true, seq}.
--   Sperrt zuerst die Lauf-Zeile. RAISE (nimmt damit den Schreibvorgang zurück), wenn der Lauf nicht running ist, write_started zu ref
--   fehlt oder der Vorgang schon aufgegeben wurde (agent.fn_run_settle_write). Ein zweiter Aufruf scheitert am Index run_steps_one_write:
--   ein Ja, ein Schreibvorgang. name übernimmt sie aus write_started.
--   Seiteneffekt: INSERT agent.run_steps, UPDATE agent.runs.last_seq. SECURITY DEFINER in core: Paket-Rollen haben kein USAGE auf agent.
--   EXECUTE für die <pkg>_rw-Rollen vorhandener Pakete (Block am Ende); später installierte brauchen es aus core.fn_provision_package_roles.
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
    v_seq  int;
    v_name text;
BEGIN
    UPDATE agent.runs SET last_seq = last_seq + 1 WHERE run_id = v_run AND state = 'running' RETURNING last_seq INTO v_seq;
    IF v_seq IS NULL THEN
        RAISE EXCEPTION 'fn_run_write_finished: run % is not running', v_run;
    END IF;
    -- Eigene Anweisung nach der Sperre: sieht auch, was ein anderer inzwischen festgeschrieben hat.
    SELECT name INTO v_name FROM agent.run_steps WHERE run_id = v_run AND kind = 'write_started' AND ref = v_ref;
    IF v_name IS NULL THEN
        RAISE EXCEPTION 'fn_run_write_finished: run % has no write_started for this ref', v_run;
    END IF;
    IF EXISTS (SELECT 1 FROM agent.run_steps WHERE run_id = v_run AND kind = 'error' AND ref = v_ref AND code = 'write_void') THEN
        RAISE EXCEPTION 'fn_run_write_finished: this write of run % was given up', v_run;
    END IF;
    INSERT INTO agent.run_steps (run_id, seq, kind, name, ref, ok, ms, content)
    VALUES (v_run, v_seq, 'write_finished', v_name, v_ref, (p->>'ok')::boolean, (p->>'ms')::int, NULLIF(p->'content', 'null'::jsonb));
    RETURN jsonb_build_object('ok', true, 'seq', v_seq);
END;
$$;

REVOKE ALL ON FUNCTION core.fn_run_write_finished(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION core.fn_run_write_finished(jsonb) FROM context_ro;
    END IF;
END $$;
-- Paket-Rolle = <schema>_rw mit vorhandenem Schema.
DO $$
DECLARE v_role name;
BEGIN
    FOR v_role IN
        SELECT r.rolname FROM pg_roles r JOIN pg_namespace n ON r.rolname = n.nspname || '_rw'
    LOOP
        EXECUTE format('GRANT EXECUTE ON FUNCTION core.fn_run_write_finished(jsonb) TO %I', v_role);
    END LOOP;
END $$;
