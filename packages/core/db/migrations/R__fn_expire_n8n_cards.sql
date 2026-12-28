-- ============================================================
-- agent.fn_expire_n8n_cards(p) — beim Umzug zum Dienst provisioning/kern die offenen n8n-Karten ablaufen lassen; nur, solange n8n steht
--   Eingabe p: {}. Betroffen sind alle Karten in open oder decided außer Info-Karten, deren execution_id nicht mit kern- beginnt: Die
--   Tabelle nennt kein Paket, darum trifft es auch Karten anderer Pakete.
--   Rückgabe {ok:true, expired (geschlossene Karten), released (gelöschte Sperren), messages:[{chat_id, text}]}: je Chat mit einer Karte ohne
--   Wahl eine Meldung (core.hitl.tap_expired) in der Sprache des Chats, Test-Chats keine. Senden muss sie der Aufrufer.
--   Danach gibt keine dieser Karten mehr etwas frei, auch keine mit vermerktem Ja. Wiederholt: überall 0.
--   Seiteneffekt: UPDATE agent.hitl_cards (über agent.fn_close_hitl_card), DELETE agent.hitl_pending.
--   Tests: tests/db/core/test_fn_expire_n8n_cards.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_expire_n8n_cards(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_execs    text[];
    v_chats    text[];
    v_expired  int;
    v_released int;
BEGIN
    SELECT array_agg(DISTINCT c.execution_id), array_agg(DISTINCT c.origin_chat_id) FILTER (WHERE c.choice IS NULL AND c.origin_chat_id ~ '^[0-9]+$')
      INTO v_execs, v_chats
      FROM agent.hitl_cards c
     WHERE c.status IN ('open', 'decided') AND c.stage <> 'info' AND c.execution_id NOT LIKE 'kern-%';
    SELECT COALESCE(sum((agent.fn_close_hitl_card(jsonb_build_object('execution_id', e))->>'closed')::int), 0) INTO v_expired FROM unnest(v_execs) e;
    DELETE FROM agent.hitl_pending WHERE execution_id NOT LIKE 'kern-%';
    GET DIAGNOSTICS v_released = ROW_COUNT;
    RETURN jsonb_build_object('ok', true, 'expired', v_expired, 'released', v_released, 'messages', (
        SELECT COALESCE(jsonb_agg(jsonb_build_object('chat_id', c, 'text',
                   core.fn_ui_text('core.hitl.tap_expired', agent.fn_run_sender(c)->>'lang')) ORDER BY c), '[]'::jsonb)
          FROM unnest(v_chats) c));
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_expire_n8n_cards(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_expire_n8n_cards(jsonb) FROM context_ro;
    END IF;
END $$;
