-- ============================================================
-- agent.fn_claim_hitl_unchanged(p) — kaeme nach Anpassen noch einmal dieselbe Karte? Das HITL-Gate fragt vor jeder Karte.
--   Verglichen wird mit der juengsten gleichen Karte dieses Chats (agent.fn_hitl_adjust_keys), hoechstens cards.confirm_keep_days alt.
--   Nur wenn dort Anpassen getippt wurde, greift etwas, und nie bleibt der Nutzer ohne Karte haengen:
--     unchanged = keine Karte, das Modell bekommt einen zweiten Versuch (die genannte Aenderung fehlt im Aufruf). Genau einmal je Karte, nur
--                 bei einem Summary mit adjust_key und nur, wenn es die letzte Karte des Chats war.
--     hint      = die Karte kommt, mit dem sichtbaren Hinweis core.hitl.note_unchanged.
--   Hat der Nutzer danach eine Karte zum selben Gegenstand bestaetigt (summary_subject: Titel, Konto, Texte), ist die Anpassung erledigt und der Aufruf ein neuer Vorgang.
--   Bei uns anders als agent.fn_get_hitl_repeat_blocked: jene gilt fuer den laufenden Vorgang und faellt mit der Antwort weg; die Aenderung
--   nach Anpassen kommt aber erst mit der naechsten Nachricht.
--   Eingabe p: {chat_id, summary}. Rueckgabe {unchanged, hint}, hoechstens eines wahr.
--   Seiteneffekt: agent.hitl_cards.unchanged_at. SECURITY DEFINER. plpgsql, weil agent.fn_hitl_adjust_keys alphabetisch spaeter kommt.
--   Tests: tests/db/core/test_fn_hitl_card.sql; Gate-Rolle tests/db/cross/test_role_permissions.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_claim_hitl_unchanged(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_keys  text[] := agent.fn_hitl_adjust_keys(p->'summary');
    v_c     agent.hitl_cards;
    v_again boolean := false;
BEGIN
    SELECT c.* INTO v_c FROM agent.hitl_cards c
     WHERE c.origin_chat_id = p->>'chat_id' AND c.summary_keys && v_keys
       AND c.expires_at >= now() - make_interval(days => core.fn_config_require('core', 'cards', 'confirm_keep_days')::int)
     ORDER BY c.created_at DESC LIMIT 1;
    IF v_c.choice IS DISTINCT FROM 'e' OR EXISTS (
           SELECT 1 FROM agent.hitl_cards n WHERE n.origin_chat_id = v_c.origin_chat_id AND n.created_at > v_c.created_at
              AND n.choice = 'a' AND n.summary_subject = v_c.summary_subject) THEN
        RETURN jsonb_build_object('unchanged', false, 'hint', false);
    END IF;
    IF NULLIF(btrim(p->'summary'->>'adjust_key'), '') IS NOT NULL THEN
        UPDATE agent.hitl_cards c SET unchanged_at = now()
         WHERE c.token = v_c.token AND c.unchanged_at IS NULL
           AND NOT EXISTS (SELECT 1 FROM agent.hitl_cards n WHERE n.origin_chat_id = c.origin_chat_id AND n.created_at > c.created_at);
        v_again := FOUND;
    END IF;
    RETURN jsonb_build_object('unchanged', v_again, 'hint', NOT v_again);
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_claim_hitl_unchanged(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_claim_hitl_unchanged(JSONB) FROM context_ro;
    END IF;
END $$;
