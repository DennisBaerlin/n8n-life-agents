-- tests/db/core/test_fn_memory.sql
-- Gedächtnis eines Agenten im Format des n8n-Knotens Postgres Chat Memory: agent.fn_memory_append / fn_memory_window.
-- Invarianten:
--   * append legt die Tabelle samt Schutz-Trigger an und schreibt Frage, Werkzeug-Paare und Antwort in Reihenfolge und Zeilenform des Knotens
--   * window liefert Nachrichten, die die Schnittstelle annimmt: Beginn mit user, Rollen im Wechsel, jeder tool_use mit Ergebnis direkt danach
--   * ein Aufruf steht in tool_calls oder als tool_use-Block in content; beide Formen ergeben dieselbe Nachricht, in beiden genannt zählt er einmal
--   * am Rand des Fensters abgeschnittene, doppelte oder ungültige Aufrufe fallen samt Ergebnis weg, Text bleibt
--   * Fenster = letzte 2 * turns Zeilen dieser Sitzung; fehlende Tabelle = leer; Tabellenname nur nach strenger Prüfung
-- BEGIN...ROLLBACK -> kein Residual-State.
BEGIN;

CREATE FUNCTION pg_temp.win(p_session text, p_turns int) RETURNS jsonb LANGUAGE sql AS $$
  SELECT agent.fn_memory_window(jsonb_build_object('memory', 'zz_kern', 'session', p_session, 'turns', p_turns))->'messages' $$;
CREATE FUNCTION pg_temp.put(p_session text, VARIADIC p_rows jsonb[]) RETURNS void LANGUAGE plpgsql AS $$
BEGIN INSERT INTO agent.zz_kern_chat_memory (session_id, message) SELECT p_session, m FROM unnest(p_rows) WITH ORDINALITY AS t(m, ord) ORDER BY ord; END $$;

DO $$
DECLARE r jsonb; v_rows jsonb;
BEGIN
  IF pg_temp.win('s1', 5) IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL window [ohne Tabelle]'; END IF;

  -- ---------- append: Zeilenform ----------
  r := agent.fn_memory_append('{"memory":"zz_kern","session":"s1","user":"Merk dir die Stelle","assistant":"Gemerkt.","steps":[
    {"id":"toolu_1","tool":"tool_record_job_match","input":{"title":"Köchin"},"result":{"ok":true,"job_match_id":7},"ok":true},
    {"id":"toolu_2","tool":"tool_read","input":{},"result":"leer","ok":true}]}');
  IF r IS DISTINCT FROM '{"ok":true}'::jsonb THEN RAISE EXCEPTION 'FAIL append [%]', r; END IF;
  SELECT jsonb_agg(message - 'additional_kwargs' - 'response_metadata' ORDER BY id) INTO v_rows FROM agent.zz_kern_chat_memory
   WHERE session_id = 's1' AND message->'additional_kwargs' = '{}' AND message->'response_metadata' = '{}';
  IF v_rows IS DISTINCT FROM '[
    {"type":"human","content":"Merk dir die Stelle"},
    {"type":"ai","content":[],"invalid_tool_calls":[],"tool_calls":[{"id":"toolu_1","name":"tool_record_job_match","type":"tool_call","args":{"title":"Köchin"}}]},
    {"type":"tool","name":"tool_record_job_match","tool_call_id":"toolu_1","content":"{\"ok\": true, \"job_match_id\": 7}"},
    {"type":"ai","content":[],"invalid_tool_calls":[],"tool_calls":[{"id":"toolu_2","name":"tool_read","type":"tool_call","args":{}}]},
    {"type":"tool","name":"tool_read","tool_call_id":"toolu_2","content":"\"leer\""},
    {"type":"ai","content":"Gemerkt.","invalid_tool_calls":[],"tool_calls":[]}]'::jsonb THEN RAISE EXCEPTION 'FAIL append [Zeilen: %]', v_rows; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = 'agent.zz_kern_chat_memory'::regclass AND tgname = 'trg_chat_memory_strip_thinking') THEN RAISE EXCEPTION 'FAIL append [Schutz-Trigger fehlt]'; END IF;
  RAISE NOTICE 'PASS append [Tabelle mit Schutz, Zeilenform des Knotens]';

  -- ---------- window: ganze Runde ----------
  IF pg_temp.win('s1', 5) IS DISTINCT FROM '[
    {"role":"user","content":[{"type":"text","text":"Merk dir die Stelle"}]},
    {"role":"assistant","content":[{"type":"tool_use","id":"toolu_1","name":"tool_record_job_match","input":{"title":"Köchin"}}]},
    {"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"{\"ok\": true, \"job_match_id\": 7}"}]},
    {"role":"assistant","content":[{"type":"tool_use","id":"toolu_2","name":"tool_read","input":{}}]},
    {"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_2","content":"\"leer\""}]},
    {"role":"assistant","content":[{"type":"text","text":"Gemerkt."}]}]'::jsonb THEN RAISE EXCEPTION 'FAIL window [Runde: %]', pg_temp.win('s1', 5); END IF;
  IF pg_temp.win('s2', 5) IS DISTINCT FROM '[]'::jsonb THEN RAISE EXCEPTION 'FAIL window [fremde Sitzung]'; END IF;

  -- ---------- Antwort leer: kein leerer Eintrag; endet mit user, gleiche Rollen werden eine Nachricht ----------
  PERFORM agent.fn_memory_append('{"memory":"zz_kern","session":"s2","user":"Frage","assistant":" \n","steps":[{"id":"toolu_1","tool":"t","input":{},"result":1,"ok":true}]}');
  IF (SELECT count(*) FROM agent.zz_kern_chat_memory WHERE session_id = 's2') <> 3 THEN RAISE EXCEPTION 'FAIL append [leere Antwort geschrieben]'; END IF;
  PERFORM agent.fn_memory_append('{"memory":"zz_kern","session":"s2","user":"Noch da?"}');
  IF pg_temp.win('s2', 5) IS DISTINCT FROM '[{"role":"user","content":[{"type":"text","text":"Frage"}]},{"role":"assistant","content":[{"type":"tool_use","id":"toolu_1","name":"t","input":{}}]},
    {"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"1"},{"type":"text","text":"Noch da?"}]}]'::jsonb THEN RAISE EXCEPTION 'FAIL window [Ende mit user: %]', pg_temp.win('s2', 5); END IF;
  RAISE NOTICE 'PASS window [ganze Runde, Sitzung, leere Antwort, Zusammenfassen]';

  -- ---------- Rand des Fensters: Ergebnis ohne Aufruf, Beginn mit der ersten Frage ----------
  PERFORM agent.fn_memory_append('{"memory":"zz_kern","session":"s1","user":"Danke"}');
  IF pg_temp.win('s1', 2) IS DISTINCT FROM '[{"role":"user","content":[{"type":"text","text":"Danke"}]}]'::jsonb THEN RAISE EXCEPTION 'FAIL window [Rand: %]', pg_temp.win('s1', 2); END IF;

  -- ---------- Zeilen des n8n-Knotens: Text neben Aufruf, zwei Aufrufe, fehlendes Ergebnis, ungültige und doppelte Kennung ----------
  PERFORM pg_temp.put('s3',
    '{"type":"human","content":[{"type":"text","text":"Bild "},{"type":"image_url","image_url":"x"},{"type":"text","text":"dazu"}]}',
    '{"type":"ai","content":[{"type":"text","text":"Ich sehe nach."},{"type":"tool_use","id":"a1","name":"t1","input":{}}],"tool_calls":[{"id":"a1","name":"t1","args":{"x":1}},{"id":"a2","name":"t2","args":"kaputt"},{"id":"a3","name":"t3","args":{}}]}',
    '{"type":"tool","tool_call_id":"a2","name":"t2","content":[{"response":"zwei"}]}',
    '{"type":"tool","tool_call_id":"a1","name":"t1","content":"eins"}',
    '{"type":"tool","tool_call_id":"fremd","name":"t1","content":"ohne Aufruf"}',
    '{"type":"ai","content":"Nur Text.","tool_calls":[{"id":"b 1","name":"t1","args":{}},{"id":"b2","name":"t.1","args":{}},{"id":"a1","name":"t1","args":{}}]}',
    '{"type":"tool","tool_call_id":"b 1","content":"x"}', '{"type":"tool","tool_call_id":"b2","content":"x"}', '{"type":"tool","tool_call_id":"a1","content":"x"}',
    '{"type":"ai","content":[],"tool_calls":[{"id":"c1","name":"t1","args":{}}]}',
    '{"type":"system","content":"unbekannt"}',
    '{"type":"ai","content":"Fertig."}');
  IF pg_temp.win('s3', 9) IS DISTINCT FROM '[
    {"role":"user","content":[{"type":"text","text":"Bild dazu"}]},
    {"role":"assistant","content":[{"type":"text","text":"Ich sehe nach."},{"type":"tool_use","id":"a1","name":"t1","input":{"x":1}},{"type":"tool_use","id":"a2","name":"t2","input":{}}]},
    {"role":"user","content":[{"type":"tool_result","tool_use_id":"a1","content":"eins"},{"type":"tool_result","tool_use_id":"a2","content":"[{\"response\": \"zwei\"}]"}]},
    {"role":"assistant","content":[{"type":"text","text":"Nur Text."},{"type":"text","text":"Fertig."}]}]'::jsonb THEN RAISE EXCEPTION 'FAIL window [n8n-Zeilen: %]', pg_temp.win('s3', 9); END IF;
  RAISE NOTICE 'PASS window [Rand, mehrere Aufrufe, fehlende, ungültige und doppelte Kennungen]';

  -- ---------- Aufrufe als Blöcke in content, wie n8n sie nach einem Denkblock schreibt ----------
  PERFORM pg_temp.put('s4', '{"type":"human","content":"Merk dir die Stelle"}',
    '{"type":"ai","content":[{"type":"tool_use","id":"d1","name":"t1","input":{"title":"Köchin"}}],"tool_calls":[]}', '{"type":"tool","tool_call_id":"d1","name":"t1","content":"eins"}',
    '{"type":"ai","content":[{"type":"text","text":"Und weiter."},{"type":"tool_use","id":"d2","name":"t2","input":{}},{"type":"tool_use","id":"d3","name":"t3","input":"kaputt"},{"type":"tool_use","id":"d4","name":"t4","input":{}}],"tool_calls":[{"id":"d3","name":"t3","args":{"x":1}}]}',
    '{"type":"tool","tool_call_id":"d2","name":"t2","content":"zwei"}', '{"type":"tool","tool_call_id":"d3","name":"t3","content":"drei"}',
    '{"type":"ai","content":[{"type":"tool_use","id":"d5","name":"t5","input":{}}]}', '{"type":"tool","tool_call_id":"d5","name":"t5","content":"fünf"}', '{"type":"ai","content":"Fertig.","tool_calls":[]}');
  IF pg_temp.win('s4', 9) IS DISTINCT FROM '[
    {"role":"user","content":[{"type":"text","text":"Merk dir die Stelle"}]},
    {"role":"assistant","content":[{"type":"tool_use","id":"d1","name":"t1","input":{"title":"Köchin"}}]},
    {"role":"user","content":[{"type":"tool_result","tool_use_id":"d1","content":"eins"}]},
    {"role":"assistant","content":[{"type":"text","text":"Und weiter."},{"type":"tool_use","id":"d3","name":"t3","input":{"x":1}},{"type":"tool_use","id":"d2","name":"t2","input":{}}]},
    {"role":"user","content":[{"type":"tool_result","tool_use_id":"d3","content":"drei"},{"type":"tool_result","tool_use_id":"d2","content":"zwei"}]},
    {"role":"assistant","content":[{"type":"tool_use","id":"d5","name":"t5","input":{}}]},
    {"role":"user","content":[{"type":"tool_result","tool_use_id":"d5","content":"fünf"}]},
    {"role":"assistant","content":[{"type":"text","text":"Fertig."}]}]'::jsonb THEN RAISE EXCEPTION 'FAIL window [Aufrufe in content: %]', pg_temp.win('s4', 9); END IF;
  RAISE NOTICE 'PASS window [Aufrufe in content, in beiden Formen einmal]';

  -- ---------- Eingabe ----------
  FOREACH r IN ARRAY ARRAY['{"memory":"Zz","session":"s","turns":1}', '{"memory":"x; drop","session":"s","turns":1}', '{"memory":"zz_kern","session":"","turns":1}', '{"memory":"zz_kern","session":"s","turns":0}', '{"memory":"zz_kern","session":"s"}']::jsonb[] LOOP
    BEGIN PERFORM agent.fn_memory_window(r); RAISE EXCEPTION 'FAIL window [angenommen: %]', r; EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;
  END LOOP;
  FOREACH r IN ARRAY ARRAY['{"memory":"core_contexts; --","session":"s","user":"x"}', '{"memory":"zz_kern","session":"s"}', '{"memory":"zz_kern","user":"x"}']::jsonb[] LOOP
    BEGIN PERFORM agent.fn_memory_append(r); RAISE EXCEPTION 'FAIL append [angenommen: %]', r; EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;
  END LOOP;
  RAISE NOTICE 'PASS Eingabe [ungültige Namen und fehlende Angaben abgewiesen]';
END $$;

ROLLBACK;
