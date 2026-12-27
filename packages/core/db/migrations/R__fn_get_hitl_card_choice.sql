-- ============================================================
-- agent.fn_get_hitl_card_choice(p) — vermerkte Wahl einer Karte lesen (READ, schliesst nichts)
--   Das Gate fragt sie nach dem Senden und vor dem Wait-Knoten: Wer schon getippt hat, soll nicht bis zur Wartegrenze warten.
--   Geschrieben wird nie auf diese Antwort hin, nur nach agent.fn_close_hitl_card.
--   Eingabe p: {token}. Rueckgabe {status, choice} (beide null bei unbekanntem Token).
--   STABLE, SECURITY DEFINER.
--   Tests: tests/db/core/test_fn_hitl_card.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_get_hitl_card_choice(p jsonb)
RETURNS jsonb
LANGUAGE sql STABLE
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT jsonb_build_object('status', max(status), 'choice', max(choice)) FROM agent.hitl_cards WHERE token = p->>'token';
$$;

REVOKE ALL ON FUNCTION agent.fn_get_hitl_card_choice(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_get_hitl_card_choice(JSONB) FROM context_ro;
    END IF;
END $$;

-- ============================================================
-- agent.fn_get_hitl_card_message(p) — Sende-Daten einer offenen Karte (READ), fuer core.sub_hitl_send
--   Empfaenger, Text-Fassung, Knoepfe und Bild stehen nur in der Zeile, die das Gate angelegt hat; der Sende-Workflow bekommt allein das
--   Token und kann so weder Ziel noch Inhalt vorgeben. Die Weck-Adresse gehoert nicht dazu.
--   Eingabe p: {token}. Rueckgabe {token, stage, card_chat_id, for_asker, lang, caption, picture, card_parts, buttons};
--   for_asker = der Empfaenger hat selbst gefragt (dann klingelt die Karte auch nachts, sie ist seine Antwort).
--   Unbekannte oder geschlossene Karte -> RAISE (Bau-Fehler oder verspaeteter Aufruf: nichts senden).
--   STABLE, SECURITY DEFINER.
--   Tests: tests/db/core/test_fn_hitl_card.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_get_hitl_card_message(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    r agent.hitl_cards%ROWTYPE;
BEGIN
    SELECT * INTO r FROM agent.hitl_cards WHERE token = p->>'token' AND status IN ('open', 'decided');
    IF NOT FOUND THEN
        RAISE EXCEPTION 'fn_get_hitl_card_message: no open card for this token';
    END IF;
    RETURN jsonb_build_object('token', r.token, 'stage', r.stage, 'card_chat_id', r.card_chat_id::text, 'lang', r.lang, 'caption', r.caption,
        'for_asker', r.card_chat_id::text = r.origin_chat_id, 'picture', r.picture, 'card_parts', to_jsonb(r.card_parts), 'buttons', r.buttons);
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_get_hitl_card_message(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_get_hitl_card_message(JSONB) FROM context_ro;
    END IF;
END $$;
