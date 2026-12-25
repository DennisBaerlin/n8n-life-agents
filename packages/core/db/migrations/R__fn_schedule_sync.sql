-- ============================================================
-- core.fn_schedule_sync(p) — neue Zeitpläne des Dienstes provisioning/kern anmelden
--   Eingabe p: {keys: [<pkg>.<cron>, …]}. Rückgabe {ok:true, added (Zahl der neuen)}. Ein neuer Zeitplan bekommt last_due_at = now(): Er
--   beginnt jetzt und holt nichts nach. Bekannte bleiben unverändert, keiner wird gelöscht (ein abgeschalteter behält seinen Stand).
--   Seiteneffekt: INSERT core.schedule_state. Tests: tests/db/core/test_fn_schedule_state.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_schedule_sync(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_n int;
BEGIN
    IF jsonb_typeof(p->'keys') IS DISTINCT FROM 'array' THEN
        RAISE EXCEPTION 'fn_schedule_sync: keys must be an array';
    END IF;
    INSERT INTO core.schedule_state (key, last_due_at)
    SELECT DISTINCT k, now() FROM jsonb_array_elements_text(p->'keys') k
    ON CONFLICT (key) DO NOTHING;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    RETURN jsonb_build_object('ok', true, 'added', v_n);
END;
$$;

REVOKE ALL ON FUNCTION core.fn_schedule_sync(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION core.fn_schedule_sync(jsonb) FROM context_ro;
    END IF;
END $$;
