-- ============================================================
-- fn_set_router_memory_signal (ATOMIC WRITE — Router-Gedaechtnis nach woertlichem Weiterreichen)
--   Der Orchestrator reicht Spezialisten-Antworten woertlich weiter (Relay compose); vom Router verlangt er danach nur
--   das Signal FRAME/NOFRAME. Schreibt der Router doch eine eigene Fassung, sieht der Nutzer sie nie -- das
--   memoryPostgresChat-Gedaechtnis (agent.orchestrator_chat_memory) speichert aber genau sie, die Folge-Turns ahmen sie nach
--   (Umformulierung statt Signal, selbstverstaerkend). Diese fn ersetzt sie durch das Signal; die Antwort,
--   die der Nutzer sah, steht direkt davor woertlich als tool-Zeile im Gedaechtnis.
--   Nur die juengste ai-Zeile des Chats, deren Text exakt dem Router-Output entspricht (keine fremde Zeile bei
--   parallelen Laeufen). Tabelle fehlt (frische DB, n8n legt sie beim ersten Gebrauch an) / Signal ungueltig /
--   Text leer = no-op. Idempotent.
--   Ohne Werkzeug gilt dasselbe fuer die Vorschlags-Markerzeile NEXT_STEP: p.content = der bereinigte Text, den der Nutzer sah
--   (sonst haengte der Router den Marker kuenftig auch an Nicht-Gruesse). signal hat Vorrang vor content.
--   p: { chat_id, raw (Router-Output dieses Laufs), signal ('FRAME' | 'NOFRAME') | content (bereinigter Text) }
--   Rueckgabe: {ok:true, updated}
--   Tests: tests/db/core/test_fn_set_router_memory_signal.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_set_router_memory_signal(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_new text := CASE WHEN COALESCE(p->>'signal', '') IN ('FRAME', 'NOFRAME') THEN p->>'signal'
                       WHEN COALESCE(p->>'content', '') <> '' AND p->>'content' <> COALESCE(p->>'raw', '') THEN p->>'content' END;
BEGIN
    IF v_new IS NULL THEN
        RETURN jsonb_build_object('ok', true, 'updated', false);
    END IF;
    RETURN agent.fn_replace_memory_reply(jsonb_build_object('table', 'agent.orchestrator_chat_memory', 'chat_id', p->>'chat_id',
                                                           'raw', p->>'raw', 'content', v_new));
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_set_router_memory_signal(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_set_router_memory_signal(JSONB) FROM context_ro;
    END IF;
END $$;
