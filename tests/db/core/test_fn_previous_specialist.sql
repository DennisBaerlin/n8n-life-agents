-- tests/db/core/test_fn_previous_specialist.sql
-- agent.fn_previous_specialist: wer im vorigen Zug dieses Chats geantwortet hat, für den Zusammenhang beim Agenten-Wechsel.
-- Invarianten:
--   * die Zeilen von n8n (Ergebnis als Liste, Werkzeugname mit _ am Ende) und des Dienstes (Objekt {output}) liefern dasselbe
--   * Antworten zählen vor Abgaben; gab nur jemand ab, zählt der erste Satz; ein gescheiterter oder abgelehnter Aufruf ist keine Antwort
--   * nur der jüngste Zug dieses Chats; proaktive Züge und Züge ohne Werkzeug liefern nichts; Tabelle fehlt = nichts
-- Die Abgabe-Regel selbst: test_handover_line_rule.sql (erzeugt aus derselben Vorlage).
-- BEGIN...ROLLBACK -> kein Residual-State.
BEGIN;

DO $$
DECLARE c jsonb; s jsonb; r jsonb; v_shape text; v_steps jsonb; v_n int := 0; v_chat text; v_long text := repeat('a', 1600);
BEGIN
  DROP TABLE IF EXISTS agent.orchestrator_chat_memory;
  IF agent.fn_previous_specialist('{"chat_id":"900501"}') IS DISTINCT FROM '{"ok":true,"prev":null}'::jsonb THEN RAISE EXCEPTION 'FAIL ohne Tabelle'; END IF;

  -- steps = [Agent, Ergebnis, Kennung?]; ein Text steht für {"output": Text}. want = [Agent, Agenten, Antwort] oder null.
  FOR c IN SELECT * FROM jsonb_array_elements(jsonb_build_array(
    '{"name":"eine Antwort","steps":[["finance_advisor","Dein Plan steht."]],"want":["agent.finance_advisor",["callagentfinanceadvisor"],"Dein Plan steht."]}'::jsonb,
    '{"name":"zwei Antworten: die jüngste","steps":[["finance","Eins."],["monitor","Zwei."]],"want":["agent.monitor",["callagentfinance","callagentmonitor"],"Zwei."]}'::jsonb,
    '{"name":"Antwort nach einer Abgabe","steps":[["finance_advisor","Das gebe ich weiter.\nHANDOVER: finance"],["finance","Gebucht."]],"want":["agent.finance",["callagentfinance"],"Gebucht."]}'::jsonb,
    '{"name":"nur Abgabe: ihr erster Satz","steps":[["finance_advisor","Das macht der Buchhalter. Er meldet sich.\nHANDOVER: finance"]],"want":["agent.finance_advisor",["callagentfinanceadvisor"],"Das macht der Buchhalter."]}'::jsonb,
    '{"name":"gescheitert nach einer Antwort","steps":[["finance","Gebucht."],["monitor",{"ok":false,"error":"max_iterations","output":"Keine Antwort."}]],"want":["agent.finance",["callagentfinance"],"Gebucht."]}'::jsonb,
    '{"name":"nur gescheitert","steps":[["monitor",{"ok":false,"error":"max_iterations","output":"Keine Antwort."}]],"want":null,"shapes":["kern"]}'::jsonb,
    '{"name":"nur ein Fehler","steps":[["monitor",{"error":"core_onboarding_required","output":"Erst einrichten."}]],"want":null,"shapes":["kern"]}'::jsonb,
    '{"name":"NO_REPLY","steps":[["finance","NO_REPLY"]],"want":null}'::jsonb,
    '{"name":"ohne Werkzeug","steps":[],"want":null}'::jsonb,
    '{"name":"proaktiv","steps":[["finance_advisor","core.plan.reminder","toolu_proactive_1"]],"want":null}'::jsonb,
    jsonb_build_object('name', 'lange Antwort: das Ende', 'steps', jsonb_build_array(jsonb_build_array('finance', 'Anfang ' || v_long)), 'want', jsonb_build_array('agent.finance', '["callagentfinance"]'::jsonb, right(v_long, 1500)))
  )) LOOP
    IF NOT c ? 'steps' THEN RAISE EXCEPTION 'FAIL Fall ohne Schritte: %', c; END IF;
    FOR v_shape IN SELECT jsonb_array_elements_text(COALESCE(c->'shapes', '["kern", "n8n"]')) LOOP
      v_n := v_n + 1; v_chat := (900700 + v_n)::text; v_steps := '[]';
      FOR s IN SELECT * FROM jsonb_array_elements(c->'steps') LOOP
        r := CASE jsonb_typeof(s->1) WHEN 'string' THEN jsonb_build_object('output', s->1) ELSE s->1 END;
        v_steps := v_steps || jsonb_build_object('id', COALESCE(s->>2, 'toolu_' || jsonb_array_length(v_steps)), 'tool', 'Call_agent_' || (s->>0) || CASE v_shape WHEN 'n8n' THEN '_' ELSE '' END, 'input', '{}'::jsonb,
          'result', CASE WHEN v_shape = 'kern' THEN r WHEN r ? 'error' THEN jsonb_build_array(jsonb_build_object('error', r->'error')) ELSE jsonb_build_array(r) END);
      END LOOP;
      -- davor ein älterer Zug und danach einer in einem anderen Chat: beide zählen nicht
      PERFORM agent.fn_memory_append(jsonb_build_object('memory', 'orchestrator', 'session', v_chat, 'user', 'Alt', 'assistant', 'NOFRAME', 'steps', '[{"id":"toolu_a","tool":"Call_agent_guide","input":{},"result":{"output":"Alt."}}]'::jsonb));
      PERFORM agent.fn_memory_append(jsonb_build_object('memory', 'orchestrator', 'session', v_chat, 'user', 'Frage', 'assistant', 'NOFRAME', 'steps', v_steps));
      PERFORM agent.fn_memory_append(jsonb_build_object('memory', 'orchestrator', 'session', v_chat || '1', 'user', 'Frage', 'steps', '[{"id":"toolu_b","tool":"Call_agent_guide","input":{},"result":{"output":"Fremd."}}]'::jsonb));
      r := agent.fn_previous_specialist(jsonb_build_object('chat_id', v_chat));
      IF r IS DISTINCT FROM jsonb_build_object('ok', true, 'prev', CASE WHEN c->'want' <> 'null' THEN jsonb_build_object('agent', c->'want'->0, 'agents', c->'want'->1, 'reply', c->'want'->2) END) THEN
        RAISE EXCEPTION 'FAIL % % [%]', c->>'name', v_shape, r; END IF;
    END LOOP;
  END LOOP;
  RAISE NOTICE 'PASS fn_previous_specialist [% Fälle, n8n- und Kern-Form]', v_n;
END $$;

ROLLBACK;
