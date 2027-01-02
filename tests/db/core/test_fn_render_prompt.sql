-- tests/db/core/test_fn_render_prompt.sql
-- core.fn_render_prompt: feste Reihen (row an der Option), Texte fuer mehrere Bilder, text_only an einem Zusatz-Knopf (card.extra_buttons). Der Dienst laesst so markierte Knoepfe am Bild weg
-- (provisioning/kern/src/ingress/due_prompt.ts, Test in ingress_deliver.test.ts). Alles andere an der fn: test_chat_prompts.sql.
-- Werte erfunden. BEGIN..ROLLBACK -> kein Residual-State.
BEGIN;
-- Reihen als Text: Knoepfe mit Leerzeichen, Reihen mit |
CREATE FUNCTION pg_temp.datas(p jsonb) RETURNS text LANGUAGE sql AS $f$
  SELECT string_agg((SELECT string_agg(b->>'data', ' ' ORDER BY j) FROM jsonb_array_elements(x) WITH ORDINALITY y(b, j)), '|' ORDER BY i) FROM jsonb_array_elements(p) WITH ORDINALITY w(x, i)
$f$;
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

  -- row: feste Reihen. Am Bild steht "Als Text zeigen" in der letzten Reihe ab Reihe 2, am Text fehlt er; ohne Angabe Reihe 1
  UPDATE agent.chat_prompts SET chat_id = '111', person_id = 'erika', card = v_card - 'extra_buttons',
         options = '[{"key":"yes","label":"Ja, beide"},{"key":"no","label":"Nein, keine"},{"key":"each","label":"Einzeln","row":2}]' WHERE id = v_id;
  r := core.fn_render_prompt(v_id);
  IF r->'buttons' IS DISTINCT FROM format('[[{"text":"Ja, beide","data":"q:%1$s:yes"},{"text":"Nein, keine","data":"q:%1$s:no"}],[{"text":"Einzeln","data":"q:%1$s:each"}]]', v_id)::jsonb
     OR pg_temp.datas(r->'picture'->'rows') IS DISTINCT FROM format('q:%1$s:yes q:%1$s:no|q:%1$s:each q:%1$s:text', v_id)
     OR r->'fixed_rows' IS DISTINCT FROM 'true'::jsonb OR r->'picture' ? 'buttons_extra' THEN RAISE EXCEPTION 'FAIL [5 row]: %', r; END IF;
  -- ohne Bild dieselben Reihen
  UPDATE agent.chat_prompts SET card = v_card - 'extra_buttons' - 'picture' WHERE id = v_id;
  r := core.fn_render_prompt(v_id);
  IF jsonb_array_length(r->'buttons') <> 2 OR r ? 'picture' OR NOT r ? 'fixed_rows' THEN RAISE EXCEPTION 'FAIL [5 ohne Bild]: %', r; END IF;
  RAISE NOTICE 'PASS [5 dritte Antwort neben Als Text zeigen]';

  -- Zusatz-Knoepfe: je eine eigene Reihe am Ende, text_only nur am Text
  UPDATE agent.chat_prompts SET card = v_card, options = '[{"key":"yes","label":"Ja, mache ich","row":1},{"key":"no","label":"Nein, keinen","row":1},
         {"key":"other","label":"Anderes Konto","row":2},{"key":"calc","label":"So gerechnet","row":2}]' WHERE id = v_id;
  r := core.fn_render_prompt(v_id);
  IF pg_temp.datas(r->'buttons') IS DISTINCT FROM format('q:%1$s:yes q:%1$s:no|q:%1$s:other q:%1$s:calc|cron_off:t_day|plan:t_day', v_id)
     OR pg_temp.datas(r->'picture'->'rows') IS DISTINCT FROM format('q:%1$s:yes q:%1$s:no|q:%1$s:other q:%1$s:calc q:%1$s:text|plan:t_day', v_id) THEN
    RAISE EXCEPTION 'FAIL [6 Zusatz-Knoepfe]: %', r; END IF;
  -- nur eine Reihe: "Als Text zeigen" steht darunter allein, neben den zwei Antworten laese er sich wie eine dritte
  UPDATE agent.chat_prompts SET card = v_card - 'extra_buttons', options = '[{"key":"yes","label":"Ja","row":1},{"key":"no","label":"Nein","row":1}]' WHERE id = v_id;
  r := core.fn_render_prompt(v_id);
  IF pg_temp.datas(r->'picture'->'rows') IS DISTINCT FROM format('q:%1$s:yes q:%1$s:no|q:%1$s:text', v_id) THEN RAISE EXCEPTION 'FAIL [6 eine Reihe]: %', r; END IF;
  -- sieben Antworten (Kontowahl), in der Liste durcheinander: die Nummer ordnet, in der Reihe die Liste
  UPDATE agent.chat_prompts SET card = jsonb_set(v_card, '{extra_buttons}', jsonb_build_array(v_card->'extra_buttons'->0)),
         options = '[{"key":"no","label":"Nein, keinen","row":4},{"key":"src_1","label":"Girokonto","row":1},{"key":"src_2","label":"Gehaltskonto","row":1},{"key":"src_3","label":"Zweitkonto","row":2},
         {"key":"src_4","label":"Reisekasse","row":2},{"key":"src_5","label":"Konto E","row":3},{"key":"src_6","label":"Konto F","row":3}]' WHERE id = v_id;
  r := core.fn_render_prompt(v_id);
  IF pg_temp.datas(r->'picture'->'rows') IS DISTINCT FROM format('q:%1$s:src_1 q:%1$s:src_2|q:%1$s:src_3 q:%1$s:src_4|q:%1$s:src_5 q:%1$s:src_6|q:%1$s:no q:%1$s:text', v_id)
     OR pg_temp.datas(r->'buttons') IS DISTINCT FROM format('q:%1$s:src_1 q:%1$s:src_2|q:%1$s:src_3 q:%1$s:src_4|q:%1$s:src_5 q:%1$s:src_6|q:%1$s:no|cron_off:t_day', v_id) THEN
    RAISE EXCEPTION 'FAIL [6 Kontowahl]: %', r; END IF;
  RAISE NOTICE 'PASS [6 feste Reihen mit Zusatz-Knoepfen, einer Reihe und sieben Antworten]';

  -- der Dienst liest beides ueber core.fn_next_chat_prompt, auch fuer die Text-Fassung
  UPDATE agent.chat_prompts SET status = 'open', message_id = 901, sent_at = now(), payload = '{}' WHERE id = v_id;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id', '111', 'text_only', true));
  IF r->'fixed_rows' IS DISTINCT FROM 'true'::jsonb OR r ? 'picture' OR jsonb_array_length(r->'buttons') <> 5 THEN RAISE EXCEPTION 'FAIL [7 weitergereicht]: %', r; END IF;
  -- ohne Zahl bleibt alles wie ohne das Feld
  FOREACH v_off IN ARRAY ARRAY['{}'::jsonb, '{"row":"2"}', '{"row":null}'] LOOP
    UPDATE agent.chat_prompts SET card = v_card - 'extra_buttons', options = jsonb_build_array('{"key":"yes","label":"Ja"}'::jsonb, '{"key":"no","label":"Nein"}'::jsonb || v_off) WHERE id = v_id;
    r := core.fn_render_prompt(v_id);
    IF r ? 'fixed_rows' OR r->'picture' ? 'rows' OR pg_temp.datas(r->'picture'->'buttons_extra') IS DISTINCT FROM format('q:%s:text', v_id)
       OR pg_temp.datas(r->'buttons') IS DISTINCT FROM format('q:%1$s:yes q:%1$s:no', v_id) THEN RAISE EXCEPTION 'FAIL [7 % ohne feste Reihen]: %', v_off, r; END IF;
  END LOOP;
  IF core.fn_next_chat_prompt(jsonb_build_object('chat_id', '111', 'text_only', true)) ? 'fixed_rows' THEN RAISE EXCEPTION 'FAIL [7 ohne row weitergereicht]'; END IF;
  RAISE NOTICE 'PASS [7 fixed_rows kommt beim Dienst an, ohne row nicht]';

  -- eine zu hohe Karte teilt der Dienst: die zwei Texte dafuer gehen mit, {i} und {n} setzt er ein; nur bei notice
  INSERT INTO core.ui_texts (key, lang, text, package) VALUES ('core.list.picture_of', 'de', 'Bild {i} von {n}', 'core'), ('core.hitl.caption_part', 'de', 'Geht weiter.', 'core')
  ON CONFLICT (key, lang) DO UPDATE SET text = EXCLUDED.text;
  r := core.fn_render_prompt(v_id);
  IF r->'picture'->'part' IS DISTINCT FROM '{"tag":"Bild {i} von {n}","caption":"Geht weiter."}'::jsonb THEN RAISE EXCEPTION 'FAIL [8 Teil-Texte]: %', r->'picture'; END IF;
  UPDATE agent.chat_prompts SET card = jsonb_set(v_card, '{picture,template}', '"progress"') WHERE id = v_id;
  IF core.fn_render_prompt(v_id)->'picture' ? 'part' THEN RAISE EXCEPTION 'FAIL [8 andere Vorlage]'; END IF;
  RAISE NOTICE 'PASS [8 Texte fuer mehrere Bilder nur bei notice]';
END $$;
ROLLBACK;
