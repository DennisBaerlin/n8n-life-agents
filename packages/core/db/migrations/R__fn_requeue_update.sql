-- ============================================================
-- agent.fn_requeue_update(p) — eine schon erledigte Nachricht noch einmal in den Eingang legen (gemerkt während einer KI-Pause)
--   Eingabe p: {update (wie gemerkt, auch ein zusammengeführtes)}. Rückgabe {ok:true, chat_id}. Die Zeile wird neu angelegt oder, wenn sie
--   erledigt ist, zurückgesetzt: einzeln (solo), ohne Lauf und Ergebnis, Ankunft jetzt. Eine offene Zeile bleibt unverändert.
--   In derselben Transaktion wie das Löschen der gemerkten Nachricht rufen (core.fn_handle_llm_cb), sonst ginge sie bei einem Absturz verloren.
--   Seiteneffekt: UPSERT agent.tg_updates.
--   Tests: tests/db/core/test_fn_tg_updates.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_requeue_update(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_row agent.tg_updates%ROWTYPE := agent.fn_update_row(p->'update');
BEGIN
    INSERT INTO agent.tg_updates AS u (update_id, kind, burst, chat_id, from_id, message_id, sent_at, payload)
    VALUES (v_row.update_id, v_row.kind, 'solo', v_row.chat_id, v_row.from_id, v_row.message_id, v_row.sent_at, v_row.payload)
    ON CONFLICT (update_id) DO UPDATE
       SET state = 'new', burst = 'solo', payload = excluded.payload, lead_id = NULL, attempts = 0, run_id = NULL, code = NULL,
           received_at = clock_timestamp(), claimed_at = NULL, finished_at = NULL
     WHERE u.state = 'done';
    RETURN jsonb_build_object('ok', true, 'chat_id', v_row.chat_id);
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_requeue_update(jsonb) FROM public;
