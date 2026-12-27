-- ============================================================
-- fn_replace_memory_reply (ATOMIC WRITE — die gesendete statt der verworfenen Fassung ins Agenten-Gedaechtnis)
--   memoryPostgresChat speichert den Modell-Text; sendet das System etwas anderes, ahmen Folge-Turns die verworfene Fassung
--   nach oder deuten ein "ja" als Antwort auf eine Frage, die nie ankam. Nur die juengste ai-Zeile des Chats, deren Text
--   exakt raw ist (keine fremde Zeile bei parallelen Laeufen).
--   p: { table (Pflicht, agent.<name>_chat_memory), chat_id, raw (Modell-Text), content (gesendet) }
--   Rueckgabe: {ok:true, updated}; Tabelle fehlt oder heisst anders, raw/chat_id leer, content fehlt = no-op.
--   content leer ist erlaubt (nur die Karte): n8n laesst eine Runde mit leerer Antwort beim Laden selbst weg. Idempotent.
--   Tests: tests/db/core/test_fn_replace_memory_reply.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_replace_memory_reply(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_n     int;
    v_table text := substring(p->>'table' FROM '^agent\.([a-z_]+_chat_memory)$');
BEGIN
    IF v_table IS NULL OR to_regclass(format('agent.%I', v_table)) IS NULL OR p->>'content' IS NULL
       OR COALESCE(p->>'raw', '') = '' OR COALESCE(p->>'chat_id', '') = '' THEN
        RETURN jsonb_build_object('ok', true, 'updated', false);
    END IF;
    EXECUTE format($q$
        UPDATE agent.%1$I m
           SET message = jsonb_set(m.message, '{content}', to_jsonb($3::text))
         WHERE m.id = (SELECT x.id FROM agent.%1$I x
                        WHERE x.session_id = $1 AND x.message->>'type' = 'ai'
                          AND jsonb_typeof(x.message->'content') = 'string' AND x.message->>'content' = $2
                        ORDER BY x.id DESC LIMIT 1)
           AND m.message->>'content' <> $3
    $q$, v_table) USING p->>'chat_id', p->>'raw', p->>'content';
    GET DIAGNOSTICS v_n = ROW_COUNT;
    RETURN jsonb_build_object('ok', true, 'updated', v_n > 0);
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_replace_memory_reply(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_replace_memory_reply(jsonb) FROM context_ro;
    END IF;
END $$;
