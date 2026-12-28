-- ============================================================
-- agent.fn_record_update(p) — ein Telegram-Update in den Eingang legen (agent.tg_updates)
--   Eingabe p: {update (Nachricht oder Knopf-Tipp aus einem Einzel-Chat)}. Rückgabe {ok:true, stored, kind (message|callback), chat_id};
--   stored false = die Kennung liegt schon vor, die Zeile bleibt, wie sie ist. RAISE, wenn Kennung, Chat, Absender oder Nachricht fehlen.
--   Ein Aufruf je Update, nie ein ganzer Abruf in einer Transaktion: Ein unlesbares Update darf die anderen nicht mitreißen.
--   Seiteneffekt: INSERT agent.tg_updates.
--   Tests: tests/db/core/test_fn_tg_updates.sql
-- agent.fn_update_row(p_update) (READ-ONLY) — die Felder einer Zeile aus dem rohen Update
--   burst: file = Foto oder Dokument, text = Text ohne führendes /, solo = alles andere (Befehl, Sprache, Tipp).
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_update_row(p_update jsonb)
RETURNS agent.tg_updates LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_tap jsonb := p_update->'callback_query';
    v_msg jsonb := COALESCE(v_tap->'message', p_update->'message');
    v_row agent.tg_updates%ROWTYPE;
BEGIN
    v_row.update_id := (p_update->>'update_id')::bigint;
    v_row.kind := CASE WHEN v_tap IS NULL THEN 'message' ELSE 'callback' END;
    v_row.chat_id := v_msg->'chat'->>'id';
    v_row.from_id := COALESCE(v_tap, v_msg)->'from'->>'id';
    v_row.message_id := (v_msg->>'message_id')::bigint;
    IF v_row.update_id IS NULL OR v_row.chat_id IS NULL OR v_row.from_id IS NULL OR v_row.message_id IS NULL THEN
        RAISE EXCEPTION 'fn_update_row: update_id, chat, sender and message_id are required';
    END IF;
    v_row.burst := CASE
        WHEN v_tap IS NOT NULL THEN 'solo'
        WHEN v_msg ? 'photo' OR v_msg ? 'document' THEN 'file'
        WHEN v_msg->>'text' !~ '^\s*/' THEN 'text'
        ELSE 'solo' END;
    v_row.sent_at := to_timestamp((v_msg->>'date')::bigint);
    v_row.payload := p_update;
    RETURN v_row;
END;
$$;

CREATE OR REPLACE FUNCTION agent.fn_record_update(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_row agent.tg_updates%ROWTYPE := agent.fn_update_row(p->'update');
BEGIN
    INSERT INTO agent.tg_updates (update_id, kind, burst, chat_id, from_id, message_id, sent_at, payload)
    VALUES (v_row.update_id, v_row.kind, v_row.burst, v_row.chat_id, v_row.from_id, v_row.message_id, v_row.sent_at, v_row.payload)
    ON CONFLICT (update_id) DO NOTHING;
    RETURN jsonb_build_object('ok', true, 'stored', FOUND, 'kind', v_row.kind, 'chat_id', v_row.chat_id);
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_update_row(jsonb) FROM public;
REVOKE ALL ON FUNCTION agent.fn_record_update(jsonb) FROM public;
