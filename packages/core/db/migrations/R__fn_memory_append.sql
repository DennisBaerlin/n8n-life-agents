-- ============================================================
-- agent.fn_memory_append(p) — eine Gesprächsrunde ins Gedächtnis eines Agenten schreiben
--   Schreibt agent.<memory>_chat_memory im Format des n8n-Knotens Postgres Chat Memory, damit der Agent jederzeit wieder unter n8n
--   laufen kann. Alle Zeilen in einer Anweisung: die Frage (user), je Werkzeug-Runde (steps) ein Aufruf und sein Ergebnis, die Antwort
--   (assistant, nur wenn nicht leer). Form wie agent.fn_set_router_button_turn. Fehlt die Tabelle, legt sie sie an wie der Knoten; den
--   Schutz gegen Denkblöcke hängt der DDL-Wächter an (agent.chat_memory_guard_init.sql).
--   Eingabe p: {memory (^[a-z][a-z0-9_]{1,40}$), session, user, assistant?, steps?: [{id, tool, input, result, ok}]}. Rückgabe {ok:true}.
--   Fehlende oder ungültige Angaben: RAISE. INVOKER, weil sie einen Tabellennamen aus der Eingabe bildet.
--   Tests: tests/db/core/test_fn_memory.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_memory_append(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_memory  text := COALESCE(p->>'memory', '');
    v_table   text := v_memory || '_chat_memory';
    v_session text := NULLIF(p->>'session', '');
    v_meta    CONSTANT jsonb := '{"additional_kwargs":{},"response_metadata":{}}';
    v_rows    jsonb[];
BEGIN
    IF v_memory !~ '^[a-z][a-z0-9_]{1,40}$' OR v_session IS NULL OR p->>'user' IS NULL THEN
        RAISE EXCEPTION 'fn_memory_append: a valid memory name, session and user are required';
    END IF;
    IF to_regclass(format('agent.%I', v_table)) IS NULL THEN
        -- Zwei erste Runden zugleich: der zweite wartet, sonst scheiterte sein CREATE am schon vergebenen Namen.
        PERFORM pg_advisory_xact_lock(hashtext('agent.' || v_table));
        EXECUTE format('CREATE TABLE IF NOT EXISTS agent.%I (id SERIAL PRIMARY KEY, session_id VARCHAR(255) NOT NULL, message JSONB NOT NULL)', v_table);
    END IF;

    v_rows := ARRAY[v_meta || jsonb_build_object('type', 'human', 'content', p->>'user')]
        || ARRAY(SELECT v_meta || x.row
                   FROM jsonb_array_elements(COALESCE(NULLIF(p->'steps', 'null'::jsonb), '[]'::jsonb)) WITH ORDINALITY AS s(step, ord),
                        LATERAL (VALUES
                            (1, jsonb_build_object('type', 'ai', 'content', '[]'::jsonb, 'invalid_tool_calls', '[]'::jsonb, 'tool_calls',
                                jsonb_build_array(jsonb_build_object('id', s.step->'id', 'name', s.step->'tool', 'type', 'tool_call',
                                                                     'args', s.step->'input')))),
                            (2, jsonb_build_object('type', 'tool', 'name', s.step->'tool', 'tool_call_id', s.step->'id',
                                'content', COALESCE(s.step->'result', 'null'::jsonb)::text))) AS x(part, row)
                  ORDER BY s.ord, x.part);
    IF COALESCE(p->>'assistant', '') ~ '\S' THEN
        v_rows := v_rows || (v_meta || jsonb_build_object('type', 'ai', 'content', p->>'assistant',
                                                          'invalid_tool_calls', '[]'::jsonb, 'tool_calls', '[]'::jsonb));
    END IF;
    EXECUTE format('INSERT INTO agent.%I (session_id, message) SELECT $1, m FROM unnest($2) WITH ORDINALITY AS t(m, ord) ORDER BY ord', v_table)
        USING v_session, v_rows;
    RETURN jsonb_build_object('ok', true);
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_memory_append(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_memory_append(jsonb) FROM context_ro;
    END IF;
END $$;
