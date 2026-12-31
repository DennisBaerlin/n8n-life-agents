-- ============================================================
-- fn_set_dispatch_followup (ATOMIC WRITE) — Folge-Bindung nach einem Knopf-Tipp setzen
--   Ein Knopf startet einen Agenten am Router vorbei (Onboarding-Abschnitt, Haushalt, Plan-Knopf, Plan erklaeren/Wunsch);
--   nach dem erfolgreichen Relay seiner Antwort merkt der Orchestrator sich hier, welcher Agent gefragt hat. Die naechste
--   Text-Nachricht dieses Chats liest den Hinweis einmalig (agent.fn_take_dispatch_followup) und reicht ihn dem Router als
--   followup_agent. Eine Zeile je Chat, last write wins (ein neuer Knopf ueberschreibt). Muster "aktiver Handler je Chat"
--   (Rasa active_loop / PTB ConversationHandler).
--   p: { chat_id (nur Privatchat, numerisch positiv), agent ('agent.<name>', setzt der Dienst, nie das Modell; leer = Bindung des Chats loeschen) }
--   Rueckgabe: {ok:true} | {ok:false, reason} (ungueltig). Nie RAISE (Komfort; ein Fehler darf den Relay nie stoeren).
--   Tests: tests/db/core/test_fn_dispatch_followup.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_set_dispatch_followup(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_chat  text := COALESCE(p->>'chat_id', '');
    v_agent text := COALESCE(p->>'agent', '');
BEGIN
    IF NOT core.fn_chat_id_numeric(v_chat) THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'chat_id must be a private chat id');
    END IF;
    -- Leer = der Lauf bindet niemanden (gesperrt, oder eine Abgabe, die niemand uebernahm): auch eine fruehere Bindung gilt dann nicht mehr.
    IF v_agent = '' THEN
        DELETE FROM agent.dispatch_followup WHERE chat_id = v_chat;
        RETURN jsonb_build_object('ok', true);
    END IF;
    IF v_agent !~ '^agent\.[a-z][a-z0-9_]*$' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'agent must be agent.<name>');
    END IF;
    INSERT INTO agent.dispatch_followup (chat_id, agent, set_at) VALUES (v_chat, v_agent, now())
    ON CONFLICT (chat_id) DO UPDATE SET agent = EXCLUDED.agent, set_at = EXCLUDED.set_at;
    RETURN jsonb_build_object('ok', true);
END;
$$;
