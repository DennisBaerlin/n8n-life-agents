-- ============================================================
-- core.fn_schedule_sync(p) — neue Zeitpläne des Dienstes provisioning/kern anmelden
--   Eingabe p: {keys: [<pkg>.<cron>, …], takeover? (Standard false)}. Rückgabe {ok:true, added (Zahl der neuen)}, mit takeover
--   {ok:true, taken (Zahl aller)}. Ein neuer Zeitplan bekommt last_due_at = now(): Er beginnt jetzt und holt nichts nach. Bekannte bleiben
--   unverändert, keiner wird gelöscht (ein abgeschalteter behält seinen Stand).
--   takeover = der Dienst übernimmt die Zeitpläne von einem anderen Ausführer: Auch ein bekannter rückt auf jetzt vor, sonst wiederholte
--   er, was der andere eben ausgeführt hat; eine spätere Zeit bleibt, das letzte Ergebnis auch.
--   Seiteneffekt: INSERT/UPDATE core.schedule_state. Tests: tests/db/core/test_fn_schedule_state.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_schedule_sync(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_takeover boolean := COALESCE((p->>'takeover')::boolean, false);
    v_n        int;
BEGIN
    IF jsonb_typeof(p->'keys') IS DISTINCT FROM 'array' THEN
        RAISE EXCEPTION 'fn_schedule_sync: keys must be an array';
    END IF;
    INSERT INTO core.schedule_state AS s (key, last_due_at)
    SELECT DISTINCT k, now() FROM jsonb_array_elements_text(p->'keys') k
    ON CONFLICT (key) DO UPDATE SET last_due_at = greatest(s.last_due_at, EXCLUDED.last_due_at) WHERE v_takeover;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    RETURN jsonb_build_object('ok', true, CASE WHEN v_takeover THEN 'taken' ELSE 'added' END, v_n);
END;
$$;

REVOKE ALL ON FUNCTION core.fn_schedule_sync(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION core.fn_schedule_sync(jsonb) FROM context_ro;
    END IF;
END $$;
