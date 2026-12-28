-- ============================================================
-- estate.fn_morning_due(p) (WRITE) -- was aus der Vorsorge heute in die Morgen-Nachricht dieser Person gehoert (core.fn_morning_claim)
--   Nur der Owner, Schalter review_register: Luecken und lange nicht Bestaetigtes aus estate.fn_advisor_review, gemeldet ueber
--   core.fn_advisor_hint_due (jeder Punkt einmal, solange er besteht).
--   p: {person_id, chat_id, role}. RUECKGABE: [{key 'care:<JJJJMMTT>', latches}]; Text und Knopf liefert estate.fn_open_items.
--   INVOKER unter der Host-Credential. Tests: tests/db/estate/test_fn_morning_due.sql
-- ============================================================
CREATE OR REPLACE FUNCTION estate.fn_morning_due(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF p->>'role' IS DISTINCT FROM 'owner' OR NOT core.fn_reminder_allowed('review_register', p->>'person_id') THEN
        RETURN '[]'::jsonb;
    END IF;
    RETURN COALESCE((SELECT jsonb_agg(CASE WHEN d ? 'error' THEN d ELSE d || jsonb_build_object('key', 'care:' || split_part(d->>'key', ':', 3)) END)
                       FROM jsonb_array_elements(core.fn_advisor_hint_due(p->>'person_id', 'estate')) d), '[]'::jsonb);
END;
$$;
REVOKE ALL ON FUNCTION estate.fn_morning_due(jsonb) FROM public;
