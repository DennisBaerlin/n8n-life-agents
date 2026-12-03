-- ============================================================
-- agent.fn_set_hitl_card_message(p) — Telegram-Nachrichten einer Karte merken (nach dem Senden)
--   Haengt sie an agent.hitl_cards.messages an: Bild und spaetere Text-Fassung verlieren so nach dem Tipp beide ihre Knoepfe.
--   Eingabe p: {token, messages: [{id, kind (photo|text), text (Bildunterschrift bzw. letzter Teil)}]}, nur Nachrichten mit Knoepfen. Rueckgabe {ok:true, updated (false bei unbekannter oder geschlossener Karte)}.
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
       SET messages = messages || COALESCE(p->'messages', '[]'::jsonb)
     WHERE token = p->>'token' AND status IN ('open', 'decided');
    RETURN jsonb_build_object('ok', true, 'updated', FOUND);
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_set_hitl_card_message(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_set_hitl_card_message(JSONB) FROM context_ro;
    END IF;
END $$;
