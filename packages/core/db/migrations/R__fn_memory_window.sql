-- ============================================================
-- agent.fn_memory_window(p) (READ-ONLY) — die letzten Zeilen eines Agenten-Gedächtnisses als Nachrichten für das Modell
--   Liest die letzten 2 * turns Zeilen einer Sitzung aus agent.<memory>_chat_memory (Format des n8n-Knotens; Werkzeug-Runden zählen mit,
--   wie dort). Eingabe p: {memory (^[a-z][a-z0-9_]{1,40}$), session, turns (> 0)}. Rückgabe {ok:true, messages:[{role, content}]},
--   content immer eine Liste von Blöcken (text, tool_use, tool_result). Ein Aufruf steht in der Zeile in tool_calls oder, so schreibt n8n nach
--   einem Denkblock, als tool_use-Block in content; steht er in beiden, gilt tool_calls. Tabelle fehlt: leere Liste. Ungültige Angaben: RAISE.
--   Die Liste erfüllt die Regeln der Schnittstelle: Sie beginnt mit einer user-Nachricht ohne tool_result, gleiche Rollen hintereinander sind
--   eine Nachricht, zu jedem tool_use steht das Ergebnis direkt danach und vorn. Aufrufe ohne Ergebnis (Rand des Fensters), mit doppelter
--   oder ungültiger Kennung fallen samt Ergebnis weg, der Text dazu bleibt; ein Ergebnis ohne Aufruf und leere Texte fallen weg.
--   Tests: tests/db/core/test_fn_memory.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_memory_window(p jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_memory  text := COALESCE(p->>'memory', '');
    v_turns   int := (p->>'turns')::int;
    v_rows    jsonb[];
    v_row     jsonb;
    v_calls   jsonb;
    v_call    jsonb;
    v_results jsonb;
    v_text    text;
    v_seen    text[] := '{}';
    v_uses    jsonb;
    v_answers jsonb;
    v_blocks  jsonb;
    v_role    text;
    v_add     jsonb;
    v_out     jsonb[] := '{}';
    i         int := 1;
BEGIN
    IF v_memory !~ '^[a-z][a-z0-9_]{1,40}$' OR COALESCE(p->>'session', '') = '' OR COALESCE(v_turns, 0) <= 0 THEN
        RAISE EXCEPTION 'fn_memory_window: a valid memory name, session and positive turns are required';
    END IF;
    IF to_regclass(format('agent.%I', v_memory || '_chat_memory')) IS NULL THEN
        RETURN jsonb_build_object('ok', true, 'messages', '[]'::jsonb);
    END IF;
    EXECUTE format('SELECT array_agg(w.message ORDER BY w.id) FROM (SELECT id, message FROM agent.%I WHERE session_id = $1 ORDER BY id DESC LIMIT $2) w',
                   v_memory || '_chat_memory') INTO v_rows USING p->>'session', 2 * v_turns;

    WHILE i <= COALESCE(cardinality(v_rows), 0) LOOP
        v_row := v_rows[i];
        i := i + 1;
        v_text := CASE jsonb_typeof(v_row->'content')
            WHEN 'string' THEN v_row->>'content'
            WHEN 'array' THEN (SELECT string_agg(b->>'text', '' ORDER BY ord)
                                 FROM jsonb_array_elements(v_row->'content') WITH ORDINALITY AS x(b, ord) WHERE b->>'type' = 'text')
        END;
        v_blocks := CASE WHEN v_text ~ '\S' THEN jsonb_build_array(jsonb_build_object('type', 'text', 'text', v_text)) ELSE '[]'::jsonb END;
        v_uses := '[]'::jsonb;
        v_answers := '[]'::jsonb;
        IF v_row->>'type' = 'ai' THEN
            v_calls := CASE jsonb_typeof(v_row->'tool_calls') WHEN 'array' THEN v_row->'tool_calls' ELSE '[]'::jsonb END
                || CASE jsonb_typeof(v_row->'content') WHEN 'array' THEN COALESCE(
                       (SELECT jsonb_agg(jsonb_build_object('id', b->'id', 'name', b->'name', 'args', b->'input') ORDER BY ord)
                          FROM jsonb_array_elements(v_row->'content') WITH ORDINALITY AS x(b, ord) WHERE b->>'type' = 'tool_use'), '[]'::jsonb) ELSE '[]'::jsonb END;
            -- Ergebnisse sind die tool-Zeilen direkt danach.
            v_results := '{}'::jsonb;
            WHILE i <= cardinality(v_rows) AND v_rows[i]->>'type' = 'tool' LOOP
                v_results := jsonb_build_object(COALESCE(v_rows[i]->>'tool_call_id', ''),
                    CASE jsonb_typeof(v_rows[i]->'content') WHEN 'string' THEN v_rows[i]->>'content' ELSE COALESCE((v_rows[i]->'content')::text, '') END) || v_results;
                i := i + 1;
            END LOOP;
            FOR v_call IN SELECT c FROM jsonb_array_elements(v_calls) WITH ORDINALITY AS x(c, ord) ORDER BY ord LOOP
                CONTINUE WHEN COALESCE(v_call->>'id', '') !~ '^[A-Za-z0-9_-]+$' OR COALESCE(v_call->>'name', '') !~ '^[A-Za-z0-9_-]{1,64}$'
                    OR NOT v_results ? (v_call->>'id') OR v_call->>'id' = ANY (v_seen);
                v_seen := v_seen || (v_call->>'id');
                v_uses := v_uses || jsonb_build_object('type', 'tool_use', 'id', v_call->'id', 'name', v_call->'name',
                    'input', CASE WHEN jsonb_typeof(v_call->'args') = 'object' THEN v_call->'args' ELSE '{}'::jsonb END);
                v_answers := v_answers || jsonb_build_object('type', 'tool_result', 'tool_use_id', v_call->'id', 'content', v_results->(v_call->>'id'));
            END LOOP;
        END IF;
        CONTINUE WHEN COALESCE(v_row->>'type', '') NOT IN ('human', 'ai')
            OR (cardinality(v_out) = 0 AND (v_row->>'type' <> 'human' OR v_blocks = '[]'::jsonb));   -- Beginn = erste Frage

        FOR v_role, v_add IN VALUES (CASE v_row->>'type' WHEN 'human' THEN 'user' ELSE 'assistant' END, v_blocks || v_uses), ('user', v_answers) LOOP
            CONTINUE WHEN v_add = '[]'::jsonb;
            IF v_out[cardinality(v_out)]->>'role' = v_role THEN
                v_out[cardinality(v_out)] := jsonb_set(v_out[cardinality(v_out)], '{content}', (v_out[cardinality(v_out)]->'content') || v_add);
            ELSE
                v_out := v_out || jsonb_build_object('role', v_role, 'content', v_add);
            END IF;
        END LOOP;
    END LOOP;
    RETURN jsonb_build_object('ok', true, 'messages', to_jsonb(v_out));
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_memory_window(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_memory_window(jsonb) FROM context_ro;
    END IF;
END $$;
