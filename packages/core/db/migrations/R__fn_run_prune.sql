-- ============================================================
-- agent.fn_run_prune(p) — Inhalte beendeter Läufe leeren, Zeilen fertiger Zeitpläne löschen
--   Eingabe p: leer. Rückgabe {ok:true, cleared (Zahl der Läufe)}. Leert task, output, notes, turn und run_steps.content, sobald finished_at länger
--   als runtime.run_content_days her ist. Zeilen löscht sie nur von fertigen Zeitplan-Läufen (rund 300.000 im Jahr): Kennungen, Zahlen und
--   Zeitpunkte aller Gespräche und der gescheiterten Läufe bleiben dauerhaft. Offene Läufe nie.
--   Seiteneffekt: DELETE agent.runs samt Schritten, UPDATE agent.runs (setzt content_cleared_at) und agent.run_steps. Idempotent.
--   Tests: tests/db/core/test_fn_run_recover.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_run_prune(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_before timestamptz := now() - make_interval(days => core.fn_config_require('core', 'runtime', 'run_content_days')::int);
    v_ids    uuid[];
BEGIN
    -- Zuerst, damit cleared nur Läufe zählt, die bleiben.
    DELETE FROM agent.runs WHERE kind = 'cron' AND state = 'done' AND finished_at < v_before;
    WITH cleared AS (
        UPDATE agent.runs SET task = NULL, output = NULL, notes = NULL, turn = NULL, content_cleared_at = now()
         WHERE content_cleared_at IS NULL
           AND finished_at < v_before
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
