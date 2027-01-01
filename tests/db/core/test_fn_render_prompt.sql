-- tests/db/core/test_fn_render_prompt.sql
-- core.fn_render_prompt: text_only an einem Zusatz-Knopf (card.extra_buttons). Der Dienst laesst so markierte Knoepfe am Bild weg
-- (provisioning/kern/src/ingress/due_prompt.ts, Test in ingress_deliver.test.ts). Alles andere an der fn: test_chat_prompts.sql.
-- Werte erfunden. BEGIN..ROLLBACK -> kein Residual-State.
BEGIN;
DO $$
DECLARE
  r      jsonb;
  v_id   bigint;
  v_off  jsonb;
  v_card jsonb := jsonb_build_object('lines', jsonb_build_array(jsonb_build_object('kind', 'text', 'text', 'Ersatz-Text')),
      'extra_buttons', jsonb_build_array(
          jsonb_build_object('label_key', 'core.reminders.btn_off', 'data', 'cron_off:t_day', 'text_only', true),
          jsonb_build_object('label_key', 'core.reminders.btn_off', 'data', 'plan:t_day')),
      'picture', jsonb_build_object('template', 'notice', 'data', jsonb_build_object('title', 'Abbuchungstag'),
                                    'caption', jsonb_build_object('key', 'core.reminders.btn_off')));
  v_opts jsonb := '[{"key":"yes","label":"Ja, merken"},{"key":"no","label":"Nein, Tag bleibt"}]';
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family','t',NULL,'lazy','f', jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','erika','first_name','Erika','last_name','M','role','owner','birth_date','1980-05-20','telegram_user_id',111,'language','de'),
    jsonb_build_object('person_id','lena','first_name','Lena','last_name','B','role','partner','birth_date','1985-06-21','telegram_user_id',222,'language','en')))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;
  INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply) VALUES ('t_day', 'core.fn_prompt_answer_choice', 'finance', 'supersede')
  ON CONFLICT (kind) DO NOTHING;
  DELETE FROM agent.chat_prompts;
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options)
  VALUES ('111', 'erika', 'agent.finance', 't_day', 'queued', v_card, v_opts) RETURNING id INTO v_id;

  -- markiert: true steht nur am markierten Knopf, Reihenfolge und Text bleiben
  r := core.fn_render_prompt(v_id);
  IF (SELECT array_agg(b->>'data' || COALESCE('|' || (b->>'text_only'), '') ORDER BY i, j)
        FROM jsonb_array_elements(r->'buttons') WITH ORDINALITY w(x, i), jsonb_array_elements(x) WITH ORDINALITY y(b, j))
     IS DISTINCT FROM ARRAY[format('q:%s:yes', v_id), format('q:%s:no', v_id), 'cron_off:t_day|true', 'plan:t_day'] THEN
    RAISE EXCEPTION 'FAIL [1 text_only markiert]: %', r->'buttons'; END IF;
  IF r->'picture'->>'template' IS DISTINCT FROM 'notice' OR r->'picture'->'buttons_extra'->0->0->>'data' IS DISTINCT FROM format('q:%s:text', v_id)
     OR (r->'picture')::text LIKE '%cron_off%' THEN RAISE EXCEPTION 'FAIL [1 Bild]: %', r->'picture'; END IF;
  RAISE NOTICE 'PASS [1 text_only steht am Knopf, das Bild behaelt Als Text zeigen]';

  -- Als Text zeigen: derselbe Weg ohne Bild traegt den Knopf
  UPDATE agent.chat_prompts SET status = 'open', message_id = 900, sent_at = now() WHERE id = v_id;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id', '111', 'text_only', true));
  IF r ? 'picture' OR NOT (r->'buttons') @> '[[{"data":"cron_off:t_day"}]]' THEN RAISE EXCEPTION 'FAIL [2 Text-Fassung]: %', r; END IF;
  RAISE NOTICE 'PASS [2 die Text-Fassung traegt den Knopf]';

  -- ohne das Feld, mit false oder einem Text statt boolean: kein neues Feld am Knopf
  FOREACH v_off IN ARRAY ARRAY['{}'::jsonb, '{"text_only":false}', '{"text_only":null}', '{"text_only":"true"}'] LOOP
    UPDATE agent.chat_prompts SET card = jsonb_set(v_card, '{extra_buttons}', jsonb_build_array(
        jsonb_build_object('label_key', 'core.reminders.btn_off', 'data', 'cron_off:t_day') || v_off)) WHERE id = v_id;
    r := core.fn_render_prompt(v_id);
    IF (r->'buttons')::text LIKE '%text_only%' OR NOT (r->'buttons') @> '[[{"data":"cron_off:t_day"}]]' THEN
      RAISE EXCEPTION 'FAIL [3 % aendert die Knoepfe]: %', v_off, r->'buttons'; END IF;
  END LOOP;
  RAISE NOTICE 'PASS [3 ohne text_only:true bleibt alles wie bisher]';

  -- text_only hebt keine Sperre auf: Abschalten bleibt beim Owner
  UPDATE agent.chat_prompts SET chat_id = '222', person_id = 'lena', card = v_card WHERE id = v_id;
  r := core.fn_render_prompt(v_id);
  IF (r->'buttons')::text LIKE '%cron_off%' THEN RAISE EXCEPTION 'FAIL [4 Mitglied sieht Abschalten]: %', r->'buttons'; END IF;
  RAISE NOTICE 'PASS [4 Mitglied ohne Abschalten]';

  -- beside_text: am Bild steht die dritte Antwort neben "Als Text zeigen", am Text in einer eigenen Reihe
  UPDATE agent.chat_prompts SET chat_id = '111', person_id = 'erika', card = v_card - 'extra_buttons',
         options = '[{"key":"yes","label":"Ja, beide"},{"key":"no","label":"Nein, keine"},{"key":"each","label":"Einzeln","beside_text":true}]' WHERE id = v_id;
  r := core.fn_render_prompt(v_id);
  IF r->'buttons' IS DISTINCT FROM format('[[{"text":"Ja, beide","data":"q:%1$s:yes"},{"text":"Nein, keine","data":"q:%1$s:no"}],[{"text":"Einzeln","data":"q:%1$s:each","text_only":true}]]', v_id)::jsonb
     OR (SELECT array_agg(b->>'data') FROM jsonb_array_elements(r->'picture'->'buttons_extra') x, jsonb_array_elements(x) b) IS DISTINCT FROM ARRAY[format('q:%s:each', v_id), format('q:%s:text', v_id)]
     OR jsonb_array_length(r->'picture'->'buttons_extra') <> 1 THEN RAISE EXCEPTION 'FAIL [5 beside_text]: %', r; END IF;
  -- ohne Bild bleibt nichts am Bild zu verstecken: kein text_only
  UPDATE agent.chat_prompts SET card = v_card - 'extra_buttons' - 'picture' WHERE id = v_id;
  r := core.fn_render_prompt(v_id);
  IF jsonb_array_length(r->'buttons') <> 2 OR r ? 'picture' THEN RAISE EXCEPTION 'FAIL [5 ohne Bild]: %', r; END IF;
  RAISE NOTICE 'PASS [5 dritte Antwort neben Als Text zeigen]';
END $$;
ROLLBACK;
