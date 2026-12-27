-- tests/db/core/test_fn_set_router_handover_turn.sql
-- agent.fn_set_router_handover_turn: antwortet das Ziel des Abgabe-Netzes, steht sein Lauf danach im Router-Gedaechtnis, als haette
-- der Router ihn nach dem Abgebenden selbst gerufen (Aufruf + Ergebnis vor der Signal-Zeile). Passt der Anker nicht, bleibt alles stehen.
--   1) Form: human, ai, tool, ai, tool, ai; jedes tool_use mit direkt folgendem Ergebnis; args wie beim vorigen Aufruf; ein Signal am Ende
--      auch wenn der vorige Aufruf als tool_use-Block in content steht
--   2) leere Antwort (Karte vorgeschlagen) wird eingetragen
--   3) zwei Abgaben im selben Zug: Anker ist die letzte; Abgabe-Zeile mit Ziel steht roh in der Werkzeug-Zeile
--   4) kein Eintrag: andere Antwort, anderer Abgebender, juengerer Zug mit gleichem FRAME, fremde juengere Zeile, anderes Signal,
--      zweiter Aufruf, leerer und ungueltiger Agent, Gruppenchat; andere Chats bleiben unberuehrt
--   5) danach ersetzt fn_set_router_memory_signal eine eigene Router-Fassung in der neuen letzten Zeile
--   6) der Router gab selbst ab: Aufruf und Ergebnis nach der Nutzer-Zeile, sein Satz wird NOFRAME; Datei-Netz ohne Eintrag
BEGIN;
DO $$
DECLARE
  v_res JSONB; v_n INT; v_bad INT; k INT;
  v_a   CONSTANT TEXT := E'Wird weitergegeben.\nHANDOVER: monitor';
  v_p   CONSTANT JSONB := jsonb_build_object('chat_id', '778001', 'agent', 'agent.monitor', 'output', 'Wann genau?',
                                            'from_agent', 'agent.finance_advisor', 'from_output', E'Wird weitergegeben.\nHANDOVER: monitor', 'raw', 'FRAME');
BEGIN
  IF to_regclass('agent.orchestrator_chat_memory') IS NULL THEN
    v_res := agent.fn_set_router_handover_turn(v_p);
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true OR (v_res->>'recorded')::boolean IS DISTINCT FROM false THEN
      RAISE EXCEPTION 'FAIL [ohne Tabelle]: %', v_res; END IF;
    CREATE TABLE agent.orchestrator_chat_memory (id SERIAL PRIMARY KEY, session_id VARCHAR(255) NOT NULL, message JSONB NOT NULL);
  END IF;
  -- Zug eines Routers: Nutzer-Zeile, je Spezialist Aufruf und Ergebnis, Signal
  CREATE FUNCTION pg_temp.turn(p_chat text, p_steps jsonb, p_signal text) RETURNS void LANGUAGE plpgsql AS $f$
  DECLARE s jsonb; i int := 0; v_tool text; v_id text;
  BEGIN
    INSERT INTO agent.orchestrator_chat_memory (session_id, message) VALUES (p_chat, '{"type":"human","content":"Frage"}');
    FOR s IN SELECT * FROM jsonb_array_elements(p_steps) LOOP
      i := i + 1; v_tool := 'Call_' || replace(s->>0, '.', '_') || '_'; v_id := 'toolu_t' || i || '_' || (random() * 1e9)::int;
      INSERT INTO agent.orchestrator_chat_memory (session_id, message) VALUES
        (p_chat, jsonb_build_object('type', 'ai', 'content', '[]'::jsonb, 'tool_calls', jsonb_build_array(jsonb_build_object('id', v_id, 'name', v_tool, 'type', 'tool_call', 'args', '{"input":"Frage"}'::jsonb)))),
        (p_chat, jsonb_build_object('type', 'tool', 'name', v_tool, 'tool_call_id', v_id, 'content', jsonb_build_array(jsonb_build_object('output', s->>1))::text));
    END LOOP;
    INSERT INTO agent.orchestrator_chat_memory (session_id, message) VALUES (p_chat, jsonb_build_object('type', 'ai', 'content', p_signal, 'tool_calls', '[]'::jsonb));
  END $f$;
  DELETE FROM agent.orchestrator_chat_memory WHERE session_id LIKE '7780%';
  PERFORM pg_temp.turn('778002', jsonb_build_array(jsonb_build_array('agent.finance_advisor', v_a)), 'FRAME');

  -- (1)
  PERFORM pg_temp.turn('778001', jsonb_build_array(jsonb_build_array('agent.finance_advisor', v_a)), 'FRAME');
  v_res := agent.fn_set_router_handover_turn(v_p);
  IF (v_res->>'recorded')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL [1] recorded: %', v_res; END IF;
  IF (SELECT string_agg(message->>'type', ',' ORDER BY id) FROM agent.orchestrator_chat_memory WHERE session_id = '778001') <> 'human,ai,tool,ai,tool,ai' THEN
    RAISE EXCEPTION 'FAIL [1] Zeilenfolge'; END IF;
  WITH m AS (SELECT message, lead(message) OVER (ORDER BY id) AS nxt FROM agent.orchestrator_chat_memory WHERE session_id = '778001')
  SELECT count(*) INTO v_bad FROM m WHERE jsonb_array_length(COALESCE(message->'tool_calls', '[]'::jsonb)) = 1
     AND (nxt->>'type' IS DISTINCT FROM 'tool' OR nxt->>'tool_call_id' IS DISTINCT FROM message->'tool_calls'->0->>'id' OR nxt->>'name' IS DISTINCT FROM message->'tool_calls'->0->>'name');
  IF v_bad <> 0 THEN RAISE EXCEPTION 'FAIL [1] % Aufruf(e) ohne direkt folgendes Ergebnis', v_bad; END IF;
  IF NOT EXISTS (SELECT 1 FROM agent.orchestrator_chat_memory WHERE session_id = '778001' AND message->'tool_calls'->0->>'name' = 'Call_agent_monitor_'
                  AND message->'tool_calls'->0->'args' = '{"input":"Frage"}'::jsonb AND message->'tool_calls'->0->>'id' ~ '^[a-zA-Z0-9_-]+$') THEN
    RAISE EXCEPTION 'FAIL [1] Aufruf (Name, args wie im vorigen Aufruf, Kennung)'; END IF;
  IF NOT EXISTS (SELECT 1 FROM agent.orchestrator_chat_memory WHERE session_id = '778001' AND message->>'type' = 'tool' AND message->>'name' = 'Call_agent_monitor_'
                  AND ((message->>'content')::jsonb)->0->>'output' = 'Wann genau?') THEN RAISE EXCEPTION 'FAIL [1] Ergebnis'; END IF;
  IF (SELECT count(*) FROM agent.orchestrator_chat_memory WHERE session_id = '778001' AND message->>'content' = 'FRAME') <> 1
     OR (SELECT message->>'content' FROM agent.orchestrator_chat_memory WHERE session_id = '778001' ORDER BY id DESC LIMIT 1) <> 'FRAME' THEN
    RAISE EXCEPTION 'FAIL [1] genau ein Signal am Ende'; END IF;
  PERFORM pg_temp.turn('778009', jsonb_build_array(jsonb_build_array('agent.finance_advisor', v_a)), 'FRAME');
  UPDATE agent.orchestrator_chat_memory SET message = message || jsonb_build_object('tool_calls', '[]'::jsonb, 'content', jsonb_build_array(jsonb_build_object(
      'type', 'tool_use', 'id', message->'tool_calls'->0->'id', 'name', message->'tool_calls'->0->'name', 'input', message->'tool_calls'->0->'args')))
   WHERE session_id = '778009' AND message->'tool_calls'->0 IS NOT NULL;
  PERFORM agent.fn_set_router_handover_turn(v_p || '{"chat_id":"778009"}'::jsonb);
  IF NOT EXISTS (SELECT 1 FROM agent.orchestrator_chat_memory WHERE session_id = '778009' AND message->'tool_calls'->0->>'name' = 'Call_agent_monitor_'
                  AND message->'tool_calls'->0->'args' = '{"input":"Frage"}'::jsonb) THEN RAISE EXCEPTION 'FAIL [1] args aus einem tool_use-Block'; END IF;
  RAISE NOTICE 'PASS [1] Form wie ein Router-Zug mit zwei Aufrufen';

  -- (4) zweiter Aufruf: vor dem Signal steht jetzt die Antwort des Ziels
  v_res := agent.fn_set_router_handover_turn(v_p);
  IF (v_res->>'recorded')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL [4] zweiter Aufruf: %', v_res; END IF;

  -- (2)
  PERFORM pg_temp.turn('778003', jsonb_build_array(jsonb_build_array('agent.career_advisor', v_a)), 'NOFRAME');
  v_res := agent.fn_set_router_handover_turn(v_p || '{"chat_id":"778003","agent":"agent.finance_advisor","from_agent":"agent.career_advisor","output":"","raw":"NOFRAME"}'::jsonb);
  IF (v_res->>'recorded')::boolean IS DISTINCT FROM true
     OR NOT EXISTS (SELECT 1 FROM agent.orchestrator_chat_memory WHERE session_id = '778003' AND message->>'name' = 'Call_agent_finance_advisor_' AND message->>'content' = '[{"output": ""}]') THEN
    RAISE EXCEPTION 'FAIL [2] leere Antwort: %', v_res; END IF;
  RAISE NOTICE 'PASS [2] leere Antwort eingetragen';

  -- (3)
  PERFORM pg_temp.turn('778004', jsonb_build_array(jsonb_build_array('agent.career_advisor', E'Erster Satz.\nHANDOVER: finance_advisor'), jsonb_build_array('agent.finance_advisor', v_a)), 'FRAME');
  v_res := agent.fn_set_router_handover_turn(v_p || '{"chat_id":"778004"}'::jsonb);
  IF (v_res->>'recorded')::boolean IS DISTINCT FROM true
     OR (SELECT string_agg(COALESCE(message->>'name', message->>'type'), ',' ORDER BY id) FROM agent.orchestrator_chat_memory WHERE session_id = '778004' AND message->>'type' = 'tool')
        <> 'Call_agent_career_advisor_,Call_agent_finance_advisor_,Call_agent_monitor_' THEN RAISE EXCEPTION 'FAIL [3] zwei Abgaben: %', v_res; END IF;
  RAISE NOTICE 'PASS [3] zwei Abgaben im selben Zug';

  -- (4) Anker passt nicht
  FOR k IN 1..8 LOOP
    DELETE FROM agent.orchestrator_chat_memory WHERE session_id = '778005';
    PERFORM pg_temp.turn('778005', jsonb_build_array(jsonb_build_array('agent.finance_advisor', v_a)), 'FRAME');
    IF k = 5 THEN PERFORM pg_temp.turn('778005', jsonb_build_array(jsonb_build_array('agent.finance', 'Andere Antwort')), 'FRAME'); END IF;
    IF k = 6 THEN INSERT INTO agent.orchestrator_chat_memory (session_id, message) VALUES ('778005', '{"type":"human","content":"noch was"}'); END IF;
    SELECT count(*) INTO v_n FROM agent.orchestrator_chat_memory WHERE session_id = '778005';
    v_res := agent.fn_set_router_handover_turn(v_p || '{"chat_id":"778005"}'::jsonb || (ARRAY[
      '{"from_output":"Etwas anderes"}', '{"from_agent":"agent.career_advisor"}', '{"raw":"NOFRAME"}', '{"agent":""}', '{}', '{}', '{"chat_id":"-100123"}', '{"agent":"drop table"}'])[k]::jsonb);
    IF (v_res->>'recorded')::boolean IS DISTINCT FROM false OR (SELECT count(*) FROM agent.orchestrator_chat_memory WHERE session_id = '778005') <> v_n THEN
      RAISE EXCEPTION 'FAIL [4.%] schrieb trotz falschem Anker: %', k, v_res; END IF;
  END LOOP;
  IF (SELECT string_agg(message->>'type', ',' ORDER BY id) FROM agent.orchestrator_chat_memory WHERE session_id = '778002') <> 'human,ai,tool,ai' THEN
    RAISE EXCEPTION 'FAIL [4] anderer Chat veraendert'; END IF;
  RAISE NOTICE 'PASS [4] falscher Anker = kein Eintrag';

  -- (5)
  PERFORM pg_temp.turn('778006', jsonb_build_array(jsonb_build_array('agent.finance_advisor', v_a)), 'Ich gebe das weiter.');
  v_res := agent.fn_set_router_handover_turn(v_p || '{"chat_id":"778006","raw":"Ich gebe das weiter."}'::jsonb);
  PERFORM agent.fn_set_router_memory_signal('{"chat_id":"778006","raw":"Ich gebe das weiter.","signal":"NOFRAME"}'::jsonb);
  IF (v_res->>'recorded')::boolean IS DISTINCT FROM true
     OR (SELECT string_agg(CASE WHEN message->>'type' = 'ai' AND message->'tool_calls' = '[]'::jsonb THEN message->>'content' ELSE message->>'type' END, ',' ORDER BY id)
           FROM agent.orchestrator_chat_memory WHERE session_id = '778006') <> 'human,ai,tool,ai,tool,NOFRAME' THEN RAISE EXCEPTION 'FAIL [5] Signal nach dem Eintrag'; END IF;
  RAISE NOTICE 'PASS [5] fn_set_router_memory_signal trifft die neue letzte Zeile';

  -- (6) der Router gab selbst ab (kein Abgebender): Aufruf und Ergebnis, sein Satz wird zum Signal
  PERFORM pg_temp.turn('778007', '[]'::jsonb, E'Ich gebe das weiter.\nHANDOVER: monitor');
  v_res := agent.fn_set_router_handover_turn(v_p || jsonb_build_object('chat_id', '778007', 'from_agent', '', 'from_output', '', 'router_handover', true, 'raw', E'Ich gebe das weiter.\nHANDOVER: monitor'));
  PERFORM agent.fn_set_router_memory_signal(jsonb_build_object('chat_id', '778007', 'raw', E'Ich gebe das weiter.\nHANDOVER: monitor', 'signal', '', 'content', 'Ich gebe das weiter.'));
  IF (v_res->>'recorded')::boolean IS DISTINCT FROM true
     OR (SELECT string_agg(CASE WHEN message->>'type' = 'ai' AND message->'tool_calls' = '[]'::jsonb THEN message->>'content' ELSE message->>'type' END, ',' ORDER BY id)
           FROM agent.orchestrator_chat_memory WHERE session_id = '778007') <> 'human,ai,tool,NOFRAME'
     OR NOT EXISTS (SELECT 1 FROM agent.orchestrator_chat_memory WHERE session_id = '778007' AND message->>'name' = 'Call_agent_monitor_' AND ((message->>'content')::jsonb)->0->>'output' = 'Wann genau?')
     OR NOT EXISTS (SELECT 1 FROM agent.orchestrator_chat_memory WHERE session_id = '778007' AND message->'tool_calls'->0->'args' = '{"input":"Frage"}'::jsonb) THEN
    RAISE EXCEPTION 'FAIL [6] Abgabe des Routers: % | %', v_res, (SELECT jsonb_agg(message ORDER BY id) FROM agent.orchestrator_chat_memory WHERE session_id = '778007'); END IF;
  -- kein Eintrag: ohne die Angabe (Datei-Netz), nach einem Werkzeug-Lauf, juengere Nutzer-Zeile
  FOR k IN 1..3 LOOP
    DELETE FROM agent.orchestrator_chat_memory WHERE session_id = '778008';
    PERFORM pg_temp.turn('778008', CASE WHEN k = 2 THEN jsonb_build_array(jsonb_build_array('agent.finance', 'Antwort')) ELSE '[]'::jsonb END, 'Mein Satz.');
    IF k = 3 THEN INSERT INTO agent.orchestrator_chat_memory (session_id, message) VALUES ('778008', '{"type":"human","content":"noch was"}'); END IF;
    SELECT count(*) INTO v_n FROM agent.orchestrator_chat_memory WHERE session_id = '778008';
    v_res := agent.fn_set_router_handover_turn(v_p || jsonb_build_object('chat_id', '778008', 'from_agent', '', 'from_output', '', 'router_handover', k > 1, 'raw', 'Mein Satz.'));
    IF (v_res->>'recorded')::boolean IS DISTINCT FROM false OR (SELECT count(*) FROM agent.orchestrator_chat_memory WHERE session_id = '778008') <> v_n THEN
      RAISE EXCEPTION 'FAIL [6.%] schrieb trotz falschem Anker: %', k, v_res; END IF;
  END LOOP;
  RAISE NOTICE 'PASS [6] Abgabe des Routers selbst';
END $$;
ROLLBACK;
