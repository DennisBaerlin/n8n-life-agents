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
