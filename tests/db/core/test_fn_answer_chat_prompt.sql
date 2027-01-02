-- tests/db/core/test_fn_answer_chat_prompt.sql
-- core.fn_answer_chat_prompt: Antwort mit neuem Knopf an derselben Nachricht (mode, buttons der answer_fn) und der schnelle zweite Tipp.
-- Alles andere an der fn: test_chat_prompts.sql. Werte erfunden. BEGIN..ROLLBACK -> kein Residual-State.
BEGIN;
CREATE TABLE core.t_answer (ret jsonb, calls int NOT NULL DEFAULT 0);
INSERT INTO core.t_answer VALUES ('{}');
CREATE FUNCTION core.fn_t_answer(p jsonb) RETURNS jsonb LANGUAGE sql AS 'UPDATE core.t_answer SET calls = calls + 1 RETURNING ret';
DO $$
DECLARE
  r      jsonb;
  v_id   bigint;
  v_ret  jsonb;
  v_keep jsonb := '{"keep_text": true}';
  v_btn  jsonb := '[[{"text": "Bei Lindenbank erledigt", "data": "btodo:4:4"}]]';
  v_line text := 'Gut, ich rechne ab 1. Februar mit 1.550,00 €.';
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family','t',NULL,'lazy','f', jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','erika','first_name','Erika','last_name','M','role','owner','birth_date','1980-05-20','telegram_user_id',111,'language','de')))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;
  INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply) VALUES ('t_ans', 'core.fn_t_answer', 'core', 'supersede') ON CONFLICT (kind) DO NOTHING;
  DELETE FROM agent.chat_prompts;
  CREATE FUNCTION pg_temp.ask() RETURNS bigint LANGUAGE sql AS $f$
    INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, message_id, sent_at, options)
    VALUES ('111', 'erika', 'agent.finance', 't_ans', 'open', 700, now(), '[{"key":"yes","label":"Ja, mache ich"},{"key":"no","label":"Nein, so lassen"}]') RETURNING id $f$;
  CREATE FUNCTION pg_temp.tap(p_id bigint, p_key text) RETURNS jsonb LANGUAGE sql AS $f$
    SELECT core.fn_answer_chat_prompt(jsonb_build_object('data', format('q:%s:%s', p_id, p_key), 'chat_id', '111', 'chat_type', 'private')) $f$;

  -- Satz und Knopf gehen zusammen in edit
  UPDATE core.t_answer SET ret = jsonb_build_object('ok', true, 'then', 'none', 'append', v_line, 'mode', 'replace', 'buttons', v_btn);
  v_id := pg_temp.ask();
  r := pg_temp.tap(v_id, 'yes');
  IF r->'edit' IS DISTINCT FROM v_keep || jsonb_build_object('append', v_line, 'mode', 'replace', 'buttons', v_btn) OR (r->>'ok')::boolean IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [1 Satz und Knopf]: %', r; END IF;
  RAISE NOTICE 'PASS [1 die Antwort traegt Satz und neuen Knopf]';

  -- zweiter schneller Tipp, auch auf den anderen Knopf: die Nachricht traegt schon den neuen Knopf, ein edit naehme ihn wieder weg
  FOREACH v_ret IN ARRAY ARRAY['"yes"'::jsonb, '"no"'] LOOP
    r := pg_temp.tap(v_id, v_ret#>>'{}');
    IF (r->>'ok')::boolean IS NOT FALSE OR r->>'reason' <> 'outdated' OR r->>'toast' IS NULL OR r ? 'edit' OR r ? 'then' THEN RAISE EXCEPTION 'FAIL [2 zweiter Tipp %]: %', v_ret, r; END IF;
  END LOOP;
  IF (SELECT calls FROM core.t_answer) <> 1 OR (SELECT answer_key FROM agent.chat_prompts WHERE id = v_id) <> 'yes' THEN RAISE EXCEPTION 'FAIL [2 zweimal gewirkt]'; END IF;
  -- eine ueberholte Frage ohne Antwort verliert ihre Knoepfe weiterhin
  UPDATE agent.chat_prompts SET status = 'superseded', answer_key = NULL WHERE id = v_id;
  r := pg_temp.tap(v_id, 'yes');
  IF r->>'reason' <> 'outdated' OR r->'edit' IS DISTINCT FROM v_keep THEN RAISE EXCEPTION 'FAIL [2 ueberholt]: %', r; END IF;
  RAISE NOTICE 'PASS [2 der zweite Tipp fasst die beantwortete Nachricht nicht an]';

  -- ohne die Felder oder mit Unbrauchbarem bleibt edit wie bisher; rows und keep gehoeren den Listen
  FOREACH v_ret IN ARRAY ARRAY['{}'::jsonb, '{"mode":"rows"}', '{"mode":"keep"}', '{"mode":null,"buttons":null}', '{"buttons":{"text":"x"}}'] LOOP
    UPDATE core.t_answer SET ret = '{"ok": true, "then": "none", "append": "Gut."}'::jsonb || v_ret;
    r := pg_temp.tap(pg_temp.ask(), 'yes');
    IF r->'edit' IS DISTINCT FROM v_keep || '{"append": "Gut."}' THEN RAISE EXCEPTION 'FAIL [3 %]: %', v_ret, r; END IF;
  END LOOP;
  -- eine Ablehnung traegt nie einen neuen Knopf
  UPDATE core.t_answer SET ret = jsonb_build_object('ok', false, 'reason', 'gone', 'toast', 'Zu spät', 'mode', 'replace', 'buttons', v_btn);
  r := pg_temp.tap(pg_temp.ask(), 'yes');
  IF r ? 'edit' OR r->>'reason' <> 'gone' THEN RAISE EXCEPTION 'FAIL [3 Ablehnung]: %', r; END IF;
  RAISE NOTICE 'PASS [3 ohne die Felder wie bisher]';
END $$;
ROLLBACK;
