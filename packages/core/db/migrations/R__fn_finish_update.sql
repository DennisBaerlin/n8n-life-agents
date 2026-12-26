-- ============================================================
-- agent.fn_finish_update(p) — eine Nachricht samt ihrem Bündel abschließen
--   Eingabe p: {update_id (führende Zeile), code? (fester Kurzname, wenn sie nicht normal endete)}. Rückgabe {ok:true}.
--   Leert Inhalt und Ergebnis. Wiederholbar: Was nicht in Arbeit ist, bleibt unverändert.
--   Seiteneffekt: UPDATE agent.tg_updates.
--   Tests: tests/db/core/test_fn_tg_updates.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_finish_update(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
    UPDATE agent.tg_updates SET state = 'done', code = p->>'code', payload = NULL, result = NULL, finished_at = now()
     WHERE lead_id = (p->>'update_id')::bigint AND state = 'working';
    RETURN '{"ok":true}';
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_finish_update(jsonb) FROM public;
