-- ============================================================
-- fn_set_router_handover_turn (ATOMIC WRITE — Antwort aus dem Abgabe-Netz im Router-Gedaechtnis nachtragen)
--   Gibt ein Spezialist ab und ruft das System (nicht der Router) das Ziel, kennt der Router dessen Antwort nicht; die naechste
--   kurze Nachricht ginge an den Abgebenden. Diese fn stellt Aufruf und Ergebnis des Ziels vor die Signal-Zeile des Zugs: dieselbe
--   Form, als haette der Router beide nacheinander gerufen (args aus dem Aufruf des Abgebenden, ob in tool_calls oder als
--   tool_use-Block in content). Die Signal-Zeile wandert ans Ende (neue Zeile, alte geloescht), so
--   bleiben Aufruf und Ergebnis direkt hintereinander und es folgen nie zwei ai-Textzeilen.
--   Anker: die juengste Zeile des Chats ist die Signal-Zeile mit genau raw, direkt davor steht das Ergebnis von from_agent mit genau
--   from_output. raw allein reicht nicht (fast immer FRAME/NOFRAME): antwortete der Router inzwischen eine zweite Nachricht, traefe
--   es deren Zug. Rief der Router nach der Abgabe noch jemanden, der scheiterte, passt der Anker bewusst nicht (dann traegt nur die
--   Folge-Bindung).
--   Gab der Router selbst ab (router_handover, kein Abgebender): davor steht direkt die Nutzer-Zeile (kein Werkzeug lief). Sie wird das
--   Argument des Aufrufs, und statt seines Satzes, den der Nutzer nie sah, steht am Ende NOFRAME; fn_set_router_memory_signal findet
--   raw danach nicht mehr und aendert nichts.
--   Passt etwas nicht, fehlt eine Pflicht-Angabe, ist die Tabelle noch nicht da, kein Privatchat oder ein Agent
--   ungueltig = no-op. Nie RAISE.
--   p: Pflicht chat_id, agent ('agent.<name>', Ziel), raw (Router-Text dieses Laufs) und entweder from_agent + from_output (letzte
--      Abgabe: unveraenderter Antworttext samt Abgabe-Zeile) oder router_handover true; optional output (Antwort des Ziels, darf leer sein)
--   Rueckgabe: {ok:true, recorded}
--   Tests: tests/db/core/test_fn_set_router_handover_turn.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_set_router_handover_turn(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_chat    text := COALESCE(p->>'chat_id', '');
    v_agent   text := COALESCE(p->>'agent', '');
    v_from    text := COALESCE(p->>'from_agent', '');
    v_own     boolean := COALESCE(p->>'from_agent', '') = '' AND COALESCE(p->>'router_handover', '') = 'true';
    v_ws      CONSTANT text := E' \t\r\n';
    v_meta    CONSTANT jsonb := '{"additional_kwargs":{},"response_metadata":{}}';
    v_no      CONSTANT jsonb := '{"ok":true,"recorded":false}';
    v_tool    text;
    v_call_id text;
    v_sig_id  int;
    v_sig     jsonb;
    v_res     jsonb;
    v_args    jsonb;
    v_text    text;
BEGIN
    IF to_regclass('agent.orchestrator_chat_memory') IS NULL
       OR NOT core.fn_chat_id_numeric(v_chat)
       OR v_agent !~ '^agent\.[a-z][a-z0-9_]*$' OR COALESCE(p->>'raw', '') = ''
       OR (NOT v_own AND (v_from !~ '^agent\.[a-z][a-z0-9_]*$' OR btrim(COALESCE(p->>'from_output', ''), v_ws) = '')) THEN
        RETURN v_no;
    END IF;

    -- Feste Tabelle, Werte nur als Parameter (kein Caller-Input im SQL-Text); EXECUTE, weil die Tabelle beim CREATE der fn noch
    -- fehlen darf.
    EXECUTE 'SELECT id, message FROM agent.orchestrator_chat_memory WHERE session_id = $1 ORDER BY id DESC LIMIT 1 FOR UPDATE'
       INTO v_sig_id, v_sig USING v_chat;
    EXECUTE 'SELECT message FROM agent.orchestrator_chat_memory WHERE session_id = $1 AND id < $2 ORDER BY id DESC LIMIT 1'
       INTO v_res USING v_chat, v_sig_id;
    IF v_sig->>'type' IS DISTINCT FROM 'ai' OR jsonb_typeof(v_sig->'content') IS DISTINCT FROM 'string' OR v_sig->>'content' <> p->>'raw' THEN
        RETURN v_no;
    END IF;
    IF v_own THEN
        IF v_res->>'type' IS DISTINCT FROM 'human' OR jsonb_typeof(v_res->'content') IS DISTINCT FROM 'string' THEN
            RETURN v_no;
        END IF;
        v_args := jsonb_build_object('input', v_res->>'content');
        v_sig  := v_sig || '{"content":"NOFRAME"}'::jsonb;
    ELSE
        IF v_res->>'type' IS DISTINCT FROM 'tool' OR v_res->>'name' IS DISTINCT FROM 'Call_' || replace(v_from, '.', '_') || '_'
           OR NOT pg_input_is_valid(v_res->>'content', 'jsonb') OR jsonb_typeof((v_res->>'content')::jsonb) <> 'array' THEN
            RETURN v_no;
        END IF;
        -- dieselbe Verdichtung wie der Antworttext im Orchestrator (textOf): je Item getrimmt, leere weg, mit Leerzeile verbunden
        SELECT string_agg(btrim(e->>'output', v_ws), E'\n\n' ORDER BY ord) INTO v_text
          FROM jsonb_array_elements((v_res->>'content')::jsonb) WITH ORDINALITY x(e, ord)
         WHERE jsonb_typeof(e) = 'object' AND btrim(COALESCE(e->>'output', ''), v_ws) <> '';
        IF v_text IS DISTINCT FROM btrim(p->>'from_output', v_ws) THEN
            RETURN v_no;
        END IF;

        EXECUTE $q$
            SELECT c.args FROM agent.orchestrator_chat_memory m, LATERAL (
                SELECT 1 AS place, t->>'id' AS id, t->'args' AS args
                  FROM jsonb_array_elements(CASE jsonb_typeof(m.message->'tool_calls') WHEN 'array' THEN m.message->'tool_calls' ELSE '[]'::jsonb END) t
                UNION ALL
                SELECT 2, b->>'id', b->'input'
                  FROM jsonb_array_elements(CASE jsonb_typeof(m.message->'content') WHEN 'array' THEN m.message->'content' ELSE '[]'::jsonb END) b
                 WHERE b->>'type' = 'tool_use') c
             WHERE m.session_id = $1 AND m.id < $2 AND c.id = $3
             ORDER BY m.id DESC, c.place LIMIT 1
        $q$ INTO v_args USING v_chat, v_sig_id, v_res->>'tool_call_id';
    END IF;

    v_tool    := 'Call_' || replace(v_agent, '.', '_') || '_';
    v_call_id := 'toolu_handover_' || replace(gen_random_uuid()::text, '-', '');
    EXECUTE $q$
        INSERT INTO agent.orchestrator_chat_memory (session_id, message)
        SELECT $1, m FROM unnest($2::jsonb[]) WITH ORDINALITY AS t(m, ord) ORDER BY ord
    $q$ USING v_chat, ARRAY[
        v_meta || jsonb_build_object('type', 'ai', 'content', '[]'::jsonb, 'invalid_tool_calls', '[]'::jsonb,
            'tool_calls', jsonb_build_array(jsonb_build_object('id', v_call_id, 'name', v_tool, 'type', 'tool_call',
                                                               'args', COALESCE(v_args, '{}'::jsonb)))),
        v_meta || jsonb_build_object('type', 'tool', 'name', v_tool, 'tool_call_id', v_call_id,
            'content', jsonb_build_array(jsonb_build_object('output', COALESCE(p->>'output', '')))::text),
        v_sig
    ];
    EXECUTE 'DELETE FROM agent.orchestrator_chat_memory WHERE id = $1' USING v_sig_id;

    RETURN jsonb_build_object('ok', true, 'recorded', true);
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_set_router_handover_turn(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_set_router_handover_turn(JSONB) FROM context_ro;
    END IF;
END $$;
