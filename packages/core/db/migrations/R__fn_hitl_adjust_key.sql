-- ============================================================
-- agent.fn_hitl_adjust_key (gleiche Karte nach Anpassen: die eine Schluessel-Ableitung)
--   adjust_key des Summary (New-HitlSummary -AdjustKey: Lage aus der Vorschau, wo der Kartentext je Aufruf anders gelesen sein kann),
--   sonst der Hash des ganzen Summary (agent.fn_hitl_repeat_key ohne deren repeat_key: Der steht bei den Plan-Werkzeugen fuer die Domain,
--   eine geaenderte Karte gaelte damit als dieselbe). Ohne Summary kein Schluessel.
--   plpgsql, weil agent.fn_hitl_repeat_key alphabetisch spaeter kommt.
--   Eingabe: p_summary (jsonb). Rueckgabe: text | NULL
--   Tests: tests/db/core/test_fn_hitl_card.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_hitl_adjust_key(p_summary jsonb)
RETURNS text LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
    RETURN COALESCE(NULLIF(btrim(p_summary->>'adjust_key'), ''),
        agent.fn_hitl_repeat_key(CASE WHEN jsonb_typeof(p_summary) = 'object' THEN p_summary - 'repeat_key' ELSE p_summary END));
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_hitl_adjust_key(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_hitl_adjust_key(JSONB) FROM context_ro;
    END IF;
END $$;
