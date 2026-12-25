-- ============================================================
-- agent.fn_hitl_adjust_keys (gleiche Karte nach Anpassen: woran zwei Karten als gleich gelten; ein gemeinsamer Schluessel genuegt)
--   1. Hash des Karteninhalts (agent.fn_hitl_repeat_key ohne repeat_key: Der steht bei den Plan-Werkzeugen fuer die Domain, eine
--      geaenderte Karte gaelte damit als dieselbe).
--   2. adjust_key des Summary, wenn es einen hat (New-HitlSummary -AdjustKey): die Lage aus der Vorschau, wo der Kartentext je Aufruf
--      anders gelesen sein kann (Foto eines Kontoauszugs).
--   Ohne Summary keine Schluessel. plpgsql, weil agent.fn_hitl_repeat_key alphabetisch spaeter kommt.
--   Eingabe: p_summary (jsonb). Rueckgabe: text[] (leer ohne Summary)
--   Tests: tests/db/core/test_fn_hitl_card.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_hitl_adjust_keys(p_summary jsonb)
RETURNS text[] LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
    RETURN array_remove(ARRAY[
        agent.fn_hitl_repeat_key(CASE WHEN jsonb_typeof(p_summary) = 'object' THEN p_summary - 'repeat_key' ELSE p_summary END),
        'adjust:' || NULLIF(btrim(p_summary->>'adjust_key'), '')], NULL);
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_hitl_adjust_keys(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_hitl_adjust_keys(JSONB) FROM context_ro;
    END IF;
END $$;
