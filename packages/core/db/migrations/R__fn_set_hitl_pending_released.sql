-- ============================================================
-- fn_set_hitl_pending_released (ATOMIC WRITE — Karte-offen-Sperre freigeben)
--   Der Dienst kern (park.ts) ruft sie nach jeder Karte (Tipp oder Ablauf): released_at = now() und
--   expires_at auf hoechstens now() + grace. Die Sperre bleibt also noch kurz bestehen — die geparkte Kette
--   dahinter antwortet erst noch und schreibt ihr Chat-Gedaechtnis; nach der
--   Antwort faellt die Zeile weg (fn_delete_hitl_pending). Mit grace 0 (sofort frei), wenn die Karte nicht ankam oder
--   der Lauf scheiterte (agent.fn_run_finish). Betrifft nur Zeilen dieser execution_id. Leere execution_id
--   = no-op; fehlende grace_minutes = Bau-Fehler -> RAISE.
--   p: { execution_id, grace_minutes }
--   Rueckgabe: {ok:true, released}  (released = es war eine Zeile dieser execution_id da)
--   Tests: tests/db/core/test_fn_hitl_pending.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_set_hitl_pending_released(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_exec  text := NULLIF(trim(p->>'execution_id'), '');
    v_grace int  := NULLIF(p->>'grace_minutes', '')::int;
    v_n     int;
BEGIN
    IF v_grace IS NULL OR v_grace < 0 THEN
        RAISE EXCEPTION 'fn_set_hitl_pending_released: grace_minutes must be a non-negative integer';
    END IF;
    IF v_exec IS NULL THEN
        RETURN jsonb_build_object('ok', true, 'released', false);
    END IF;

    UPDATE agent.hitl_pending
       SET released_at = now(),
           expires_at  = GREATEST(opened_at + interval '1 microsecond',
                                  LEAST(expires_at, now() + make_interval(mins => v_grace)))
     WHERE execution_id = v_exec;
    GET DIAGNOSTICS v_n = ROW_COUNT;

    RETURN jsonb_build_object('ok', true, 'released', v_n > 0);
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_set_hitl_pending_released(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_set_hitl_pending_released(JSONB) FROM context_ro;
    END IF;
END $$;
