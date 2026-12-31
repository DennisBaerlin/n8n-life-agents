-- tests/db/core/test_chat_memory_no_thinking.sql
-- Gesetz: agent.*_chat_memory traegt keine thinking-/redacted_thinking-Bloecke. Gilt fuer zur Laufzeit angelegte Tabellen,
-- auch unter einer nicht-superuser Rolle wie der des Dienstes; Text und Tool-Bloecke bleiben unveraendert.
BEGIN;
CREATE ROLE zz_memory_writer NOLOGIN;
GRANT USAGE, CREATE ON SCHEMA agent TO zz_memory_writer;

SET LOCAL ROLE zz_memory_writer;
CREATE TABLE IF NOT EXISTS agent.zz_nt_chat_memory (id serial PRIMARY KEY, session_id varchar(255) NOT NULL, message jsonb NOT NULL);
INSERT INTO agent.zz_nt_chat_memory (session_id, message) VALUES
  ('a', '{"type":"ai","content":[{"type":"thinking","thinking":"x","signature":"s"},{"type":"redacted_thinking","data":"d"},{"type":"text","text":"bleibt"},{"type":"tool_use","id":"t1","name":"n","input":{"a":1}}],"tool_calls":[{"id":"t1","name":"n","args":{"a":1}}]}'),
  ('b', '{"type":"ai","content":"nur Text"}'),
  ('c', '{"type":"tool","content":"Ergebnis","tool_call_id":"t1"}'),
  ('d', '{"type":"ai","content":[{"type":"thinking","thinking":"","signature":"s"}]}');
RESET ROLE;

DO $$
DECLARE v JSONB;
BEGIN
  SELECT message INTO v FROM agent.zz_nt_chat_memory WHERE session_id = 'a';
  IF v->'content' <> '[{"type":"text","text":"bleibt"},{"type":"tool_use","id":"t1","name":"n","input":{"a":1}}]'::jsonb THEN
    RAISE EXCEPTION 'FAIL Bloecke nicht gefiltert: %', v;
  END IF;
  IF v->'tool_calls'->0->>'id' <> 't1' THEN RAISE EXCEPTION 'FAIL tool_calls verloren: %', v; END IF;
  IF (SELECT message->>'content' FROM agent.zz_nt_chat_memory WHERE session_id = 'b') <> 'nur Text' THEN RAISE EXCEPTION 'FAIL Text-Zeile'; END IF;
  IF (SELECT message->>'tool_call_id' FROM agent.zz_nt_chat_memory WHERE session_id = 'c') <> 't1' THEN RAISE EXCEPTION 'FAIL Tool-Zeile'; END IF;
  -- Ein leeres Inhalts-Array lehnt die API ab -> leerer Text.
  IF (SELECT message->'content' FROM agent.zz_nt_chat_memory WHERE session_id = 'd') <> '""'::jsonb THEN RAISE EXCEPTION 'FAIL nur-Denkblock-Zeile'; END IF;

  UPDATE agent.zz_nt_chat_memory SET message = '{"type":"ai","content":[{"type":"thinking","thinking":"y","signature":"z"},{"type":"text","text":"neu"}]}' WHERE session_id = 'b';
  IF (SELECT message->'content' FROM agent.zz_nt_chat_memory WHERE session_id = 'b') <> '[{"type":"text","text":"neu"}]'::jsonb THEN RAISE EXCEPTION 'FAIL UPDATE-Weg'; END IF;
END $$;

-- Die Regel selbst, ohne Trigger: ein zweiter Durchlauf aendert nichts mehr.
ALTER TABLE agent.zz_nt_chat_memory DISABLE TRIGGER USER;
INSERT INTO agent.zz_nt_chat_memory (session_id, message) VALUES ('old', '{"type":"ai","content":[{"type":"thinking","thinking":"x","signature":"s"},{"type":"tool_use","id":"t9","name":"n","input":{}}]}');
ALTER TABLE agent.zz_nt_chat_memory ENABLE TRIGGER USER;
DO $$
DECLARE v_first JSONB; v_second JSONB;
BEGIN
  v_first := agent.fn_strip_thinking_blocks((SELECT message FROM agent.zz_nt_chat_memory WHERE session_id = 'old'));
  v_second := agent.fn_strip_thinking_blocks(v_first);
  IF v_first->'content' <> '[{"type":"tool_use","id":"t9","name":"n","input":{}}]'::jsonb OR v_first IS DISTINCT FROM v_second THEN
    RAISE EXCEPTION 'FAIL Reinigung %', v_first;
  END IF;
END $$;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = 'agent.zz_nt_chat_memory'::regclass AND tgname = 'trg_chat_memory_strip_thinking') THEN RAISE EXCEPTION 'FAIL Sperre fehlt'; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_event_trigger WHERE evtname = 'chat_memory_guard_ddl') THEN RAISE EXCEPTION 'FAIL Event-Trigger fehlt'; END IF;
END $$;

-- Fremdkoerper: Tabelle mit passendem Namen, aber ohne message-Spalte, muss anlegbar und beschreibbar bleiben.
CREATE TABLE agent.zz_nomsg_chat_memory (id serial PRIMARY KEY, note text);
INSERT INTO agent.zz_nomsg_chat_memory (note) VALUES ('ok');
ROLLBACK;
