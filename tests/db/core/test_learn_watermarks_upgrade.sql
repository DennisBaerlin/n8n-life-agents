-- tests/db/core/test_learn_watermarks_upgrade.sql
-- V045: Lesemarken des Lern-Zeitplans auf den heutigen Stand. Bis dahin fand core.fn_collect_chat_since nie eine Nachricht (falscher
-- JSON-Pfad); ohne die Umstellung ginge beim ersten Lauf danach die ganze alte Historie ans Lern-Modell.
--   * jede agent.*_chat_memory ausser orchestrator: Marke = max(id), auch ohne bisherige Marke; eine hoehere bleibt; leere Tabelle ok
--   * danach sammelt die fn nichts Altes, aber die naechste Nachricht; ein zweiter Lauf aendert nichts
-- Self-seedend, BEGIN..ROLLBACK.
BEGIN;

CREATE TABLE IF NOT EXISTS agent.finance_chat_memory (id serial PRIMARY KEY, session_id text NOT NULL, message jsonb NOT NULL);
CREATE TABLE IF NOT EXISTS agent.orchestrator_chat_memory (id serial PRIMARY KEY, session_id text NOT NULL, message jsonb NOT NULL);
CREATE TABLE IF NOT EXISTS agent.zz_new_chat_memory (id serial PRIMARY KEY, session_id text NOT NULL, message jsonb NOT NULL);
CREATE TABLE IF NOT EXISTS agent.zz_ahead_chat_memory (id serial PRIMARY KEY, session_id text NOT NULL, message jsonb NOT NULL);
CREATE TABLE IF NOT EXISTS agent.zz_empty_chat_memory (id serial PRIMARY KEY, session_id text NOT NULL, message jsonb NOT NULL);

DELETE FROM agent.guide_learn_watermark;
DELETE FROM agent.core_contexts WHERE name = 'family';
INSERT INTO agent.core_contexts (name, description, load_strategy, content, metadata, managed_by, package)
VALUES ('family', 'test', 'static', 'prose', '{"facts":{"persons":[{"person_id":"powner","first_name":"Erika","last_name":"Mustermann","role":"owner","birth_date":"1980-01-01","telegram_user_id":123456789}]}}', 'agent', 'core');
INSERT INTO agent.finance_chat_memory (id, session_id, message)
SELECT n, '123456789', jsonb_build_object('type', 'human', 'content', 'alte Nachricht ' || n) FROM generate_series(900001, 900003) n;
INSERT INTO agent.zz_new_chat_memory (id, session_id, message) VALUES (900007, '123456789', '{"type":"human","content":"alte Nachricht"}');
INSERT INTO agent.zz_ahead_chat_memory (id, session_id, message) VALUES (900002, '123456789', '{"type":"human","content":"alte Nachricht"}');
INSERT INTO agent.orchestrator_chat_memory (id, session_id, message) SELECT 900008 + ord, '123456789', jsonb_build_object('type', 'human', 'content', c)
  FROM unnest(ARRAY['alte Nachricht', 'alte Nachricht 900001', 'alte Nachricht 900002', 'alte Nachricht 900003', 'neu eins', 'neu zwei']) WITH ORDINALITY t(c, ord);
INSERT INTO agent.guide_learn_watermark (agent_name, last_seen_id) VALUES ('finance', 900001), ('zz_ahead', 900050);

DO $$
BEGIN
  IF (SELECT count(*) FROM core.fn_collect_chat_since()) = 0 THEN
    RAISE EXCEPTION 'FAIL [Vorbedingung]: ohne V045 muesste die alte Historie sammelbar sein'; END IF;
END $$;

\ir ../../../packages/core/db/migrations/V045__learn_watermarks_to_now.sql
\ir ../../../packages/core/db/migrations/V045__learn_watermarks_to_now.sql

DO $$
DECLARE v jsonb; v_got text[];
BEGIN
  SELECT jsonb_object_agg(agent_name, last_seen_id) INTO v FROM agent.guide_learn_watermark
   WHERE agent_name IN ('finance', 'zz_new', 'zz_ahead', 'zz_empty', 'orchestrator');
  IF v IS DISTINCT FROM '{"finance":900003,"zz_new":900007,"zz_ahead":900050,"zz_empty":0}'::jsonb THEN
    RAISE EXCEPTION 'FAIL [Marken]: %', v; END IF;
  IF EXISTS (SELECT 1 FROM core.fn_collect_chat_since()) THEN RAISE EXCEPTION 'FAIL [alte Historie wird gesammelt]'; END IF;

  INSERT INTO agent.finance_chat_memory (id, session_id, message) VALUES (900004, '123456789', '{"type":"human","content":"neu eins"}');
  INSERT INTO agent.zz_empty_chat_memory (id, session_id, message) VALUES (1, '123456789', '{"type":"human","content":"neu zwei"}');
  SELECT array_agg(agent_name || ':' || content ORDER BY agent_name) INTO v_got FROM core.fn_collect_chat_since();
  IF v_got IS DISTINCT FROM ARRAY['finance:neu eins', 'zz_empty:neu zwei'] THEN RAISE EXCEPTION 'FAIL [neue Nachrichten]: %', v_got; END IF;
  RAISE NOTICE 'PASS [V045: Marken auf heute, nur Neues wird gesammelt, zweiter Lauf folgenlos]';
END $$;

ROLLBACK;
