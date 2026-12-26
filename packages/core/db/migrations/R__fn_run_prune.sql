-- ============================================================
-- agent.fn_run_prune(p) — Inhalte beendeter Läufe leeren
--   Eingabe p: leer. Rückgabe {ok:true, cleared (Zahl der Läufe)}. Leert task, output, notes, turn und run_steps.content, sobald finished_at länger
--   als runtime.run_content_days her ist. Löscht keine Zeile: Kennungen, Zahlen und Zeitpunkte bleiben dauerhaft. Offene Läufe nie.
--   Seiteneffekt: UPDATE agent.runs (setzt content_cleared_at) und agent.run_steps. Idempotent.
--   Tests: tests/db/core/test_fn_run_recover.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_run_prune(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_ids uuid[];
BEGIN
    WITH cleared AS (
        UPDATE agent.runs SET task = NULL, output = NULL, notes = NULL, turn = NULL, content_cleared_at = now()
         WHERE content_cleared_at IS NULL
           AND finished_at < now() - make_interval(days => core.fn_config_require('core', 'runtime', 'run_content_days')::int)
        RETURNING run_id
    )
    SELECT array_agg(run_id) INTO v_ids FROM cleared;
    UPDATE agent.run_steps SET content = NULL WHERE run_id = ANY (v_ids) AND content IS NOT NULL;
    RETURN jsonb_build_object('ok', true, 'cleared', COALESCE(cardinality(v_ids), 0));
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_run_prune(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_run_prune(jsonb) FROM context_ro;
    END IF;
END $$;
