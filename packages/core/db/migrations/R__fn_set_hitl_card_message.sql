-- ============================================================
-- agent.fn_set_hitl_card_message(p) — Telegram-Nachrichten einer Karte merken (nach dem Senden)
--   Haengt die ids an agent.hitl_cards.message_ids an: Bild und spaetere Text-Fassung verlieren so nach dem Tipp beide ihre Knoepfe.
--   Eingabe p: {token, message_ids (Array)}. Rueckgabe {ok:true, updated (false bei unbekanntem Token)}.
--   Seiteneffekt: UPDATE agent.hitl_cards. SECURITY DEFINER.
--   Tests: tests/db/core/test_fn_hitl_card.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_set_hitl_card_message(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    UPDATE agent.hitl_cards
       SET message_ids = message_ids || ARRAY(SELECT x::bigint FROM jsonb_array_elements_text(COALESCE(p->'message_ids', '[]'::jsonb)) x)
     WHERE token = p->>'token';
    RETURN jsonb_build_object('ok', true, 'updated', FOUND);
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_set_hitl_card_message(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_set_hitl_card_message(JSONB) FROM context_ro;
    END IF;
END $$;
