-- ============================================================
-- core.fn_schedule_claim(p) — einen fälligen Termin beanspruchen, höchstens einmal je Termin
--   Eingabe p: {key (<pkg>.<cron>), due_at}. Rückgabe {ok:true, claimed:true} | {ok:true, claimed:false, reason}: unknown_key (nicht
--   angemeldet), already (dieser oder ein späterer Termin ist schon vergeben), future (noch nicht fällig), stale (Fälligkeit länger als
--   runtime.schedule_valid_s her: verpasste Termine werden nicht nachgeholt). Ohne Angaben RAISE.
--   Seiteneffekt: UPDATE core.schedule_state (last_due_at = due_at, Ergebnis des vorigen Termins geleert).
--   Tests: tests/db/core/test_fn_schedule_state.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_schedule_claim(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_due    timestamptz := (p->>'due_at')::timestamptz;
    v_last   timestamptz;
    v_reason text;
BEGIN
    IF p->>'key' IS NULL OR v_due IS NULL THEN
        RAISE EXCEPTION 'fn_schedule_claim: key and due_at are required';
    END IF;
    SELECT last_due_at INTO v_last FROM core.schedule_state WHERE key = p->>'key' FOR UPDATE;
    v_reason := CASE
        WHEN v_last IS NULL THEN 'unknown_key'
        WHEN v_last >= v_due THEN 'already'
        WHEN v_due > now() THEN 'future'
        WHEN v_due < now() - make_interval(secs => core.fn_config_require('core', 'runtime', 'schedule_valid_s')::int) THEN 'stale'
    END;
    IF v_reason IS NOT NULL THEN
        RETURN jsonb_build_object('ok', true, 'claimed', false, 'reason', v_reason);
    END IF;
    UPDATE core.schedule_state
       SET last_due_at = v_due, claimed_at = now(), finished_at = NULL, ok = NULL, error_code = NULL
     WHERE key = p->>'key';
    RETURN jsonb_build_object('ok', true, 'claimed', true);
END;
$$;

REVOKE ALL ON FUNCTION core.fn_schedule_claim(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION core.fn_schedule_claim(jsonb) FROM context_ro;
    END IF;
END $$;
