-- ============================================================
-- core.fn_schedule_finish(p) — Ergebnis eines beanspruchten Termins festhalten
--   Eingabe p: {key, due_at, ok, error_code? (nur bei ok:false)}. Rückgabe {ok:true, updated}. updated:false, wenn inzwischen ein späterer
--   Termin beansprucht wurde (sein Ergebnis bleibt unberührt) oder der Termin nie beansprucht war.
--   Seiteneffekt: UPDATE core.schedule_state. Tests: tests/db/core/test_fn_schedule_state.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_schedule_finish(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
    UPDATE core.schedule_state
       SET finished_at = now(), ok = (p->>'ok')::boolean, error_code = p->>'error_code'
     WHERE key = p->>'key' AND last_due_at = (p->>'due_at')::timestamptz AND claimed_at IS NOT NULL;
    RETURN jsonb_build_object('ok', true, 'updated', FOUND);
END;
$$;

REVOKE ALL ON FUNCTION core.fn_schedule_finish(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION core.fn_schedule_finish(jsonb) FROM context_ro;
    END IF;
END $$;
