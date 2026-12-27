-- tests/db/core/test_fn_replace_memory_reply.sql
-- agent.fn_replace_memory_reply: die gesendete Fassung ersetzt die verworfene in der juengsten passenden ai-Zeile des Chats (auch leer),
-- nur in Gedaechtnis-Tabellen; fremder Text, fremder Chat, fremde oder fehlende Tabelle bleiben unberuehrt.
BEGIN;
CREATE TABLE IF NOT EXISTS agent.t_reply_chat_memory (id serial PRIMARY KEY, session_id varchar(255) NOT NULL, message jsonb NOT NULL);
INSERT INTO agent.t_reply_chat_memory (session_id, message) VALUES
  ('__t_rmr_1', '{"type":"ai","content":"Vorbereitet."}'),
  ('__t_rmr_1', '{"type":"human","content":"Vorbereitet."}'),
  ('__t_rmr_1', '{"type":"ai","content":"Vorbereitet."}'),
  ('__t_rmr_2', '{"type":"ai","content":"Vorbereitet."}');
DO $$
DECLARE
  v jsonb;
  v_base jsonb := '{"table":"agent.t_reply_chat_memory","chat_id":"__t_rmr_1","raw":"Vorbereitet.","content":"Gesendet."}';
BEGIN
  v := agent.fn_replace_memory_reply(v_base);
  IF (v->>'updated')::boolean IS DISTINCT FROM true
     OR (SELECT string_agg((message->>'type') || ':' || (message->>'content'), ',' ORDER BY id) FROM agent.t_reply_chat_memory WHERE session_id = '__t_rmr_1')
        <> 'ai:Vorbereitet.,human:Vorbereitet.,ai:Gesendet.'
     OR (SELECT message->>'content' FROM agent.t_reply_chat_memory WHERE session_id = '__t_rmr_2') <> 'Vorbereitet.' THEN
    RAISE EXCEPTION 'FAIL [juengste ai-Zeile]: %', v; END IF;
  v := agent.fn_replace_memory_reply(v_base || '{"raw":"anderer Text"}');
  IF (v->>'updated')::boolean THEN RAISE EXCEPTION 'FAIL [fremder Text]: %', v; END IF;
  v := agent.fn_replace_memory_reply(v_base - 'content');
  IF (v->>'updated')::boolean THEN RAISE EXCEPTION 'FAIL [content fehlt]: %', v; END IF;
  v := agent.fn_replace_memory_reply(v_base || '{"table":"agent.gibt_es_nicht_chat_memory"}');
  IF (v->>'ok')::boolean IS DISTINCT FROM true OR (v->>'updated')::boolean THEN RAISE EXCEPTION 'FAIL [Tabelle fehlt]: %', v; END IF;
  v := agent.fn_replace_memory_reply(v_base || '{"table":"agent.core_contexts"}');
  IF (v->>'updated')::boolean THEN RAISE EXCEPTION 'FAIL [keine Gedaechtnis-Tabelle]: %', v; END IF;
  v := agent.fn_replace_memory_reply(v_base || '{"chat_id":"__t_rmr_2","content":""}');
  IF (v->>'updated')::boolean IS DISTINCT FROM true
     OR (SELECT message->>'content' FROM agent.t_reply_chat_memory WHERE session_id = '__t_rmr_2') <> '' THEN
    RAISE EXCEPTION 'FAIL [nur die Karte: leer]: %', v; END IF;
  RAISE NOTICE 'PASS [fn_replace_memory_reply]';
END $$;
ROLLBACK;
