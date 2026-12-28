-- ============================================================
-- agent.fn_save_update_result(p) — das Ergebnis eines Schritts an der Nachricht vermerken, der beim zweiten Mal etwas anderes sagte
--   Eingabe p: {update_id (führende Zeile), result (Objekt)}. Rückgabe {ok:true}. In derselben Transaktion wie der Schritt rufen: RAISE,
--   wenn die Nachricht nicht in Arbeit ist oder schon ein Ergebnis trägt, nimmt den Schritt dann mit zurück.
--   Seiteneffekt: UPDATE agent.tg_updates. Geleert wird es mit agent.fn_finish_update.
--   Tests: tests/db/core/test_fn_tg_updates.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_save_update_result(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
    UPDATE agent.tg_updates SET result = p->'result'
     WHERE update_id = (p->>'update_id')::bigint AND lead_id = update_id AND state = 'working' AND result IS NULL AND p ? 'result';
    IF NOT FOUND THEN
        RAISE EXCEPTION 'fn_save_update_result: update % is not in work, already has a result, or none was given', p->>'update_id';
    END IF;
    RETURN '{"ok":true}';
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_save_update_result(jsonb) FROM public;
