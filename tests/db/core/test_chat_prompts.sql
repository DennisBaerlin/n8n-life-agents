-- tests/db/core/test_chat_prompts.sql
-- Die offene Frage: agent.chat_prompts + core.prompt_kinds + Knopf-Prefix q.
--   * Gesetz: je Chat hoechstens eine Zeile open (Partial-UNIQUE);
--   * core.fn_create_choice_prompt: 2-3 Optionen je <= 24 Zeichen, keine Links/Dubletten, sonst invalid_choices; ersetzt eine
--     offene choice, eine offene andere Frage geht zurueck in die Schlange;
--   * core.fn_next_chat_prompt: Stapel in Reihenfolge, Zwischenantwort -> die Frage bleibt oben, „weiter“ -> neu senden (resend, alte message_id in
--     stale_message_ids), choice nach Textantwort -> superseded, Sweep erledigter Zeilen nach 30 Tagen, Pause eines Stapels
--     haelt bis zum naechsten Lauf desselben Beraters;
--   * core.fn_chat_prompt_sent, core.fn_open_chat_prompt, core.fn_advisor_pins.open_prompt_agent;
--   * core.fn_answer_chat_prompt (ueber core.fn_dispatch_callback): Privatchat, fremder Chat, veraltet, unbekannte Option,
--     note -> force_reply (Zeile bleibt offen), choice -> continue als Nachricht.
-- Werte erfunden. BEGIN..ROLLBACK -> kein Residual-State.
BEGIN;

DO $$
DECLARE
  r      jsonb;
  v_c1   bigint;
  v_c2   bigint;
  v_t1   bigint;
  v_t2   bigint;
  v_b    uuid := gen_random_uuid();
  v_t0   timestamptz;
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family','t',NULL,'lazy','f', jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','erika','first_name','Erika','last_name','M','role','owner','birth_date','1980-05-20','telegram_user_id',111,'language','de'),
    jsonb_build_object('person_id','lena','first_name','Lena','last_name','B','role','partner','birth_date','1985-06-21','telegram_user_id',222,'language','en')))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;
  INSERT INTO core.callback_handlers (prefix, handler_fn, package, member_permeable)
  VALUES ('q', 'core.fn_answer_chat_prompt', 'core', true)
  ON CONFLICT (prefix) DO UPDATE SET handler_fn = EXCLUDED.handler_fn, member_permeable = true;
  INSERT INTO core.ui_texts (key, lang, text, package)
  SELECT k, l, upper(l) || ':' || k, 'core'
  FROM unnest(ARRAY['core.toast.prompt_outdated','core.toast.prompt_not_yours','core.toast.prompt_private_only',
                    'core.prompt.note_ask','core.prompt.note_placeholder','core.prompt.button.note',
                    'core.prompt.button.accept','core.toast.prompt_card_open','core.toast.prompt_save_failed','core.prompt.facts_head']) k
  CROSS JOIN (VALUES ('de'), ('en'), ('ko')) ls(l)
  ON CONFLICT (key, lang) DO UPDATE SET text = EXCLUDED.text;
  DELETE FROM agent.chat_prompts;
  v_t0 := clock_timestamp() - interval '1 minute';

  -- ---------- 1) choice anlegen ----------
  r := core.fn_create_choice_prompt(jsonb_build_object('chat_id','111','agent','agent.finance_advisor','options',
         jsonb_build_array('nur eine')));
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'code' IS DISTINCT FROM 'invalid_choices' THEN RAISE EXCEPTION 'FAIL [1 eine Option]: %', r; END IF;
  r := core.fn_create_choice_prompt(jsonb_build_object('chat_id','111','agent','agent.finance_advisor','options',
         jsonb_build_array('a','b','c','d')));
  IF r->>'code' IS DISTINCT FROM 'invalid_choices' THEN RAISE EXCEPTION 'FAIL [1 vier Optionen]: %', r; END IF;
  r := core.fn_create_choice_prompt(jsonb_build_object('chat_id','111','agent','agent.finance_advisor','options',
         jsonb_build_array('3 Monate', repeat('x', 25))));
  IF r->>'code' IS DISTINCT FROM 'invalid_choices' THEN RAISE EXCEPTION 'FAIL [1 zu lang]: %', r; END IF;
  r := core.fn_create_choice_prompt(jsonb_build_object('chat_id','111','agent','agent.finance_advisor','options',
         jsonb_build_array('ja', 'https://x.test')));
  IF r->>'code' IS DISTINCT FROM 'invalid_choices' THEN RAISE EXCEPTION 'FAIL [1 Link]: %', r; END IF;
  r := core.fn_create_choice_prompt(jsonb_build_object('chat_id','111','agent','agent.finance_advisor','options',
         jsonb_build_array('Ja', 'ja')));
  IF r->>'code' IS DISTINCT FROM 'invalid_choices' THEN RAISE EXCEPTION 'FAIL [1 Dublette]: %', r; END IF;
  IF EXISTS (SELECT 1 FROM agent.chat_prompts) THEN RAISE EXCEPTION 'FAIL [1 Ablehnung schrieb]'; END IF;
  r := core.fn_create_choice_prompt(jsonb_build_object('chat_id','111','agent','agent.finance_advisor','options',
         '["3 Monate (empfohlen)","6 Monate","Anders"]'));
  IF (r->>'ok')::boolean IS NOT TRUE OR jsonb_array_length(r->'buttons') < 1 THEN RAISE EXCEPTION 'FAIL [1 ok]: %', r; END IF;
  v_c1 := (r->>'prompt_id')::bigint;
  IF r->'buttons'->0->0->>'data' IS DISTINCT FROM format('q:%s:o1', v_c1) OR r->'buttons'->0->0->>'text' <> '3 Monate (empfohlen)' THEN
    RAISE EXCEPTION 'FAIL [1 Knopf-Daten]: %', r; END IF;
  IF (SELECT status FROM agent.chat_prompts WHERE id = v_c1) <> 'open' THEN RAISE EXCEPTION 'FAIL [1 choice ist offen]'; END IF;
  r := core.fn_create_choice_prompt(jsonb_build_object('chat_id','999','agent','agent.finance_advisor','options','["a","b"]'));
  IF (r->>'ok')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [1 unbekannter Chat]: %', r; END IF;
  RAISE NOTICE 'PASS [1 choice anlegen]';

  -- ---------- 2) Gesetz: hoechstens eine offene Zeile je Chat ----------
  BEGIN
    INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, options)
    VALUES ('111', 'erika', 'agent.finance_advisor', 'choice', 'open', '[{"key":"o1","label":"x"}]');
    RAISE EXCEPTION 'FAIL [2 zweite offene Zeile angenommen]';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  RAISE NOTICE 'PASS [2 eine offene Zeile]';

  -- ---------- 3) Senden, offen lassen, Zwischenantwort ----------
  r := core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_c1, 'message_id', 5001));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [3 sent]: %', r; END IF;
  UPDATE agent.chat_prompts SET sent_at = v_t0 - interval '1 minute' WHERE id = v_c1;
  r := core.fn_open_chat_prompt('111');
  IF (r->>'id')::bigint IS DISTINCT FROM v_c1 OR r->>'kind' <> 'choice' OR r->>'agent' <> 'agent.finance_advisor' THEN
    RAISE EXCEPTION 'FAIL [3 fn_open_chat_prompt]: %', r; END IF;
  r := core.fn_advisor_pins(jsonb_build_object('person_id','erika','role','owner','chat_id','111'));
  IF r->>'open_prompt_agent' IS DISTINCT FROM 'agent.finance_advisor' THEN RAISE EXCEPTION 'FAIL [3 pins]: %', r; END IF;
  r := core.fn_advisor_pins(jsonb_build_object('person_id','erika','role','owner'));
  IF NOT (r ? 'open_prompt_agent') OR r->>'open_prompt_agent' IS NOT NULL THEN RAISE EXCEPTION 'FAIL [3 pins ohne chat]: %', r; END IF;
  -- liegengebliebene Frage (aelter als 2 Stunden) kapert das Routing nicht
  UPDATE agent.chat_prompts SET sent_at = now() - interval '3 hours' WHERE id = v_c1;
  r := core.fn_advisor_pins(jsonb_build_object('person_id','erika','role','owner','chat_id','111'));
  IF r->>'open_prompt_agent' IS NOT NULL THEN RAISE EXCEPTION 'FAIL [3 pins alte Frage]: %', r; END IF;
  UPDATE agent.chat_prompts SET sent_at = v_t0 - interval '1 minute' WHERE id = v_c1;
  -- Lauf ohne eigenen Text: offene Frage bleibt, nichts zu senden
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', v_t0,'replied', false));
  IF (r->>'send')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [3 nichts senden]: %', r; END IF;
  -- Text war die Antwort auf die choice -> superseded, Knoepfe der alten Nachricht entfernen
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', v_t0,'replied', true));
  IF (r->>'send')::boolean IS NOT FALSE OR r->'stale_message_ids' <> '[5001]'::jsonb THEN RAISE EXCEPTION 'FAIL [3 choice superseded]: %', r; END IF;
  IF (SELECT status FROM agent.chat_prompts WHERE id = v_c1) <> 'superseded' THEN RAISE EXCEPTION 'FAIL [3 status]'; END IF;
  RAISE NOTICE 'PASS [3 choice nach Textantwort]';

  -- ---------- 4) Stapel in Reihenfolge, Resend nach Zwischenantwort ----------
  v_t0 := clock_timestamp();   -- neuer Lauf: die in 3 ersetzte choice gehoert zu einem frueheren Lauf
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, batch_id, ord, status, card, options, payload)
  VALUES ('111','erika','agent.finance_advisor','hint', v_b, 2, 'queued',
          '{"lines":[{"kind":"text","text":"Zweite"}]}', '[{"key":"now","label":"B"}]', '{"label":"zweite"}'),
         ('111','erika','agent.finance_advisor','hint', v_b, 1, 'queued',
          '{"lines":[{"kind":"head","text":"Kopf"},{"kind":"text","text":"Erste"}]}',
          '[{"key":"now","label":"A"},{"key":"note","label_key":"core.prompt.button.note"}]', '{"label":"erste"}');
  SELECT id INTO v_t1 FROM agent.chat_prompts WHERE batch_id = v_b AND ord = 1;
  SELECT id INTO v_t2 FROM agent.chat_prompts WHERE batch_id = v_b AND ord = 2;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', v_t0,'replied', false));
  IF (r->>'send')::boolean IS NOT TRUE OR (r->>'prompt_id')::bigint <> v_t1 OR (r->>'resend')::boolean IS NOT FALSE
     OR r->>'kind' <> 'hint' OR r->'card'->'lines'->0->>'kind' <> 'head' OR r->'card'->'lines'->1->>'text' <> 'Erste'
     OR r->'buttons'->0->1->>'text' <> 'DE:core.prompt.button.note' OR r->'buttons'->0->1->>'data' <> format('q:%s:note', v_t1) THEN
    RAISE EXCEPTION 'FAIL [4 erste Zeile]: %', r; END IF;
  IF (SELECT status FROM agent.chat_prompts WHERE id = v_t1) <> 'open' OR (SELECT status FROM agent.chat_prompts WHERE id = v_t2) <> 'queued' THEN
    RAISE EXCEPTION 'FAIL [4 Status nach Senden]'; END IF;
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_t1, 'message_id', 5002));
  UPDATE agent.chat_prompts SET sent_at = v_t0 - interval '1 minute' WHERE id = v_t1;
  -- Zwischenantwort des Bots in einem spaeteren Lauf -> nichts Altes darunter; schweigt der Berater ("weiter"), kommt dieselbe Frage neu
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', v_t0,'replied', true,'agent','agent.finance_advisor'));
  IF (r->>'send')::boolean IS NOT FALSE OR r->'stale_message_ids' <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [4 alte Frage unter der Antwort]: %', r; END IF;
  UPDATE agent.chat_prompts SET kind = 'topic' WHERE batch_id = v_b;   -- ein Hinweis kommt so nicht wieder
  UPDATE agent.chat_prompts SET created_at = v_t0 - interval '1 minute' WHERE batch_id = v_b;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', v_t0,'replied', false,'agent','agent.finance_advisor'));
  IF (r->>'send')::boolean IS NOT TRUE OR (r->>'prompt_id')::bigint <> v_t1 OR (r->>'resend')::boolean IS NOT TRUE
     OR r->'stale_message_ids' <> '[5002]'::jsonb OR r->'stale'->0->>'message_id' <> '5002'
     OR r->'stale'->0->'card'->'lines'->1->>'text' <> 'Erste' THEN
    RAISE EXCEPTION 'FAIL [4 resend]: %', r; END IF;
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_t1, 'message_id', 5003));
  UPDATE agent.chat_prompts SET kind = 'hint' WHERE batch_id = v_b;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', v_t0,'replied', true,'agent','agent.finance_advisor'));
  IF (r->>'send')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [4 in diesem Lauf gesendet -> nichts]: %', r; END IF;
  RAISE NOTICE 'PASS [4 Stapel + resend]';

  -- ---------- 5) Tipp ----------
  r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:now', v_t1), 'chat_id','111','chat_type','group'));
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'reason' <> 'not_private_chat' OR r->>'toast' <> 'DE:core.toast.prompt_private_only' THEN
    RAISE EXCEPTION 'FAIL [5 Gruppe]: %', r; END IF;
  r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:now', v_t1), 'chat_id','222','chat_type','private'));
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'reason' <> 'not_yours' OR r->>'toast' <> 'EN:core.toast.prompt_not_yours' THEN
    RAISE EXCEPTION 'FAIL [5 fremder Chat]: %', r; END IF;
  r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:zz', v_t1), 'chat_id','111','chat_type','private'));
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'reason' <> 'unknown_option' THEN RAISE EXCEPTION 'FAIL [5 Option]: %', r; END IF;
  r := core.fn_dispatch_callback(jsonb_build_object('data', 'q:999999999:now', 'chat_id','111','chat_type','private'));
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'reason' <> 'unknown_prompt' OR (r->'edit'->>'keep_text')::boolean IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [5 unbekannt]: %', r; END IF;
  r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:note', v_t1), 'chat_id','111','chat_type','private'));
  IF (r->>'ok')::boolean IS NOT TRUE OR r->'force_reply'->>'text' <> 'DE:core.prompt.note_ask'
     OR r->'force_reply'->>'placeholder' <> 'DE:core.prompt.note_placeholder' OR r->>'then' <> 'none' OR r ? 'edit' THEN
    RAISE EXCEPTION 'FAIL [5 note]: %', r; END IF;
  IF (SELECT status FROM agent.chat_prompts WHERE id = v_t1) <> 'open' THEN RAISE EXCEPTION 'FAIL [5 note laesst offen]'; END IF;
  -- choice verdraengt die offene Frage in die Schlange; ihr Tipp laeuft weiter wie eine Nachricht
  r := core.fn_create_choice_prompt(jsonb_build_object('chat_id','111','agent','agent.finance_advisor','options','["3 Monate","6 Monate"]'));
  v_c2 := (r->>'prompt_id')::bigint;
  IF (SELECT status FROM agent.chat_prompts WHERE id = v_t1) <> 'queued' THEN RAISE EXCEPTION 'FAIL [5 zurueck in die Schlange]'; END IF;
  r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:o2', v_c2), 'chat_id','111','chat_type','private'));
  IF (r->>'ok')::boolean IS NOT TRUE OR r->>'then' <> 'continue' OR r->'continue'->>'agent' <> 'agent.finance_advisor'
     OR r->'continue'->>'text' <> '6 Monate' OR r->'continue'->>'as' <> 'message'
     OR (r->'edit'->>'keep_text')::boolean IS NOT TRUE OR r->'edit'->>'append' IS DISTINCT FROM core.fn_ui_text('core.tap.chosen', agent.fn_person_lang(NULL)->>'lang', '{"label":"6 Monate"}') THEN
    RAISE EXCEPTION 'FAIL [5 choice]: %', r; END IF;
  IF (SELECT status || '/' || answer_key FROM agent.chat_prompts WHERE id = v_c2) <> 'answered/o2'
     OR (SELECT decided_at FROM agent.chat_prompts WHERE id = v_c2) IS NULL THEN RAISE EXCEPTION 'FAIL [5 answered]'; END IF;
  r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:o1', v_c2), 'chat_id','111','chat_type','private'));
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'reason' <> 'outdated' OR r->>'toast' <> 'DE:core.toast.prompt_outdated'
     OR (r->'edit'->>'keep_text')::boolean IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [5 Doppeltipp]: %', r; END IF;
  RAISE NOTICE 'PASS [5 Tipp]';

  -- ---------- 6) Sweep ----------
  UPDATE agent.chat_prompts SET decided_at = now() - interval '31 days' WHERE id = v_c2;
  PERFORM core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', now(),'replied', false));
  IF EXISTS (SELECT 1 FROM agent.chat_prompts WHERE id = v_c2) OR NOT EXISTS (SELECT 1 FROM agent.chat_prompts WHERE id = v_c1) THEN
    RAISE EXCEPTION 'FAIL [6 Sweep nur nach 30 Tagen]'; END IF;
  RAISE NOTICE 'PASS [6 Sweep]';
  -- ---------- 7) Test-Sentinel der Agent-Suiten ('test_…' = Owner), sonst nur Telegram-Zahlen ----------
  r := core.fn_create_choice_prompt(jsonb_build_object('chat_id','test_ac05','agent','agent.finance_advisor','options','["Ja","Nein"]'));
  IF (r->>'ok')::boolean IS NOT TRUE OR (SELECT person_id FROM agent.chat_prompts WHERE id = (r->>'prompt_id')::bigint) <> 'erika' THEN
    RAISE EXCEPTION 'FAIL [7 Test-Sentinel]: %', r; END IF;
  r := core.fn_create_choice_prompt(jsonb_build_object('chat_id','abc','agent','agent.finance_advisor','options','["Ja","Nein"]'));
  IF (r->>'ok')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [7 freie chat_id]: %', r; END IF;
  BEGIN
    INSERT INTO agent.chat_prompts (chat_id, agent, kind) VALUES ('test 1', 'agent.finance_advisor', 'choice');
    RAISE EXCEPTION 'FAIL [7 CHECK chat_id]';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  IF core.fn_chat_person('test_e2e_finance')->>'person_id' <> 'erika' OR (core.fn_chat_person('999')->>'found')::boolean THEN
    RAISE EXCEPTION 'FAIL [7 fn_chat_person]'; END IF;
  RAISE NOTICE 'PASS [7 Test-Sentinel]';

  -- ---------- 8) choice, deren Senden nie bestaetigt wurde, blockiert die Schlange nicht ----------
  DELETE FROM agent.chat_prompts WHERE chat_id = '222';
  r := core.fn_create_choice_prompt(jsonb_build_object('chat_id','222','agent','agent.finance_advisor','options','["Ja","Nein"]'));
  v_c2 := (r->>'prompt_id')::bigint;
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options, payload)
  VALUES ('222','lena','agent.finance_advisor','hint','queued', '{"lines":[{"kind":"text","text":"Wartet"}]}',
          '[{"key":"now","label":"A"}]', '{"label":"wartet"}')
  RETURNING id INTO v_t2;
  -- im Lauf, der sie angelegt hat (Laufbeginn vor dem Anlegen): sie haengt an der Antwort, die gerade gesendet wird
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','222','run_started_at', now() - interval '1 minute','replied', true,'agent','agent.finance_advisor'));
  IF (r->>'send')::boolean IS NOT FALSE OR (SELECT status FROM agent.chat_prompts WHERE id = v_c2) <> 'open' THEN
    RAISE EXCEPTION 'FAIL [8 selber Lauf]: %', r; END IF;
  -- ein Lauf kurz danach (der Send des ersten kann noch haengen): bleibt stehen
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','222','run_started_at', now() + interval '9 minutes','replied', true,'agent','agent.finance_advisor'));
  IF (r->>'send')::boolean IS NOT FALSE OR (SELECT status FROM agent.chat_prompts WHERE id = v_c2) <> 'open' THEN
    RAISE EXCEPTION 'FAIL [8 kurz danach]: %', r; END IF;
  -- ein spaeterer Lauf: die Knoepfe hat niemand gesehen -> ersetzt, die wartende Frage kommt
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','222','run_started_at', now() + interval '11 minutes','replied', false));
  IF (SELECT status FROM agent.chat_prompts WHERE id = v_c2) <> 'superseded'
     OR (r->>'send')::boolean IS NOT TRUE OR (r->>'prompt_id')::bigint IS DISTINCT FROM v_t2 THEN
    RAISE EXCEPTION 'FAIL [8 spaeterer Lauf]: %', r; END IF;
  RAISE NOTICE 'PASS [8 nie gesendete choice]';
END $$;

-- 9) Pause in der Schlussprüfung haelt: ein Stapel, dessen Uebersicht mit pause beantwortet wurde, kommt nicht beim Lauf
--    eines anderen Agenten (oder ohne Angabe), erst nach einem spaeteren Lauf desselben Beraters (agent); ein neuer
--    Pruef-Durchgang (neuer Stapel) geht vor.
DO $$
DECLARE
  r jsonb; v_b uuid := gen_random_uuid(); v_b2 uuid := gen_random_uuid(); v_ov bigint; v_p1 bigint; v_ov2 bigint;
BEGIN
  DELETE FROM agent.chat_prompts WHERE chat_id = '111';
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, batch_id, ord, status, answer_key, decided_at, sent_at, card, options, payload)
  VALUES ('111', 'erika', 'agent.finance_advisor', 'finding', v_b, 0, 'answered', 'pause', clock_timestamp() - interval '5 minutes',
          clock_timestamp() - interval '6 minutes', '{"lines":[{"kind":"text","text":"Uebersicht"}]}',
          '[{"key":"go","label":"Los"},{"key":"pause","label":"Pause"}]', '{"role":"overview","points":1,"label":"check"}')
  RETURNING id INTO v_ov;
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, batch_id, ord, status, card, options, payload)
  VALUES ('111', 'erika', 'agent.finance_advisor', 'finding', v_b, 1, 'queued', '{"lines":[{"kind":"text","text":"Punkt 1"}]}',
          '[{"key":"keep","label":"Passt"}]', '{"label":"punkt 1"}')
  RETURNING id INTO v_p1;

  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', clock_timestamp(),'replied', true));
  IF (r->>'send')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [9 ohne agent gesendet]: %', r; END IF;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', clock_timestamp(),'replied', true,
         'agent', 'agent.finance'));
  IF (r->>'send')::boolean IS NOT FALSE OR (SELECT status FROM agent.chat_prompts WHERE id = v_p1) <> 'queued' THEN
    RAISE EXCEPTION 'FAIL [9 anderer Agent gesendet]: %', r; END IF;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', clock_timestamp(),'replied', true,
         'agent', 'agent.finance_advisor'));
  IF (r->>'send')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [9 Punkt unter einer anderen Antwort]: %', r; END IF;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', clock_timestamp(),'replied', false,
         'agent', 'agent.finance_advisor'));
  IF (r->>'send')::boolean IS NOT TRUE OR (r->>'prompt_id')::bigint IS DISTINCT FROM v_p1 THEN
    RAISE EXCEPTION 'FAIL [9 Berater-Lauf gibt nicht frei]: %', r; END IF;

  -- neuer Durchgang waehrend einer Pause: sein Stapel kommt, der pausierte bleibt liegen
  DELETE FROM agent.chat_prompts WHERE chat_id = '111';
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, batch_id, ord, status, answer_key, decided_at, sent_at, card, options, payload)
  VALUES ('111', 'erika', 'agent.finance_advisor', 'finding', v_b, 0, 'answered', 'pause', clock_timestamp() - interval '5 minutes',
          clock_timestamp() - interval '6 minutes', '{"lines":[{"kind":"text","text":"Uebersicht"}]}',
          '[{"key":"go","label":"Los"}]', '{"role":"overview","points":1,"label":"check"}');
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, batch_id, ord, status, card, options, payload)
  VALUES ('111', 'erika', 'agent.finance_advisor', 'finding', v_b, 1, 'queued', '{"lines":[{"kind":"text","text":"Punkt 1"}]}',
          '[{"key":"keep","label":"Passt"}]', '{"label":"punkt 1"}');
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, batch_id, ord, status, card, options, payload)
  VALUES ('111', 'erika', 'agent.finance_advisor', 'finding', v_b2, 0, 'queued', '{"lines":[{"kind":"text","text":"Neue Uebersicht"}]}',
          '[{"key":"go","label":"Los"}]', '{"role":"overview","points":0,"label":"check 2"}')
  RETURNING id INTO v_ov2;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', clock_timestamp(),'replied', false,'agent','agent.finance_advisor'));
  IF (r->>'prompt_id')::bigint IS DISTINCT FROM v_ov2 THEN RAISE EXCEPTION 'FAIL [9 neuer Durchgang]: %', r; END IF;
  RAISE NOTICE 'PASS [9 Pause haelt bis zum naechsten Lauf des Beraters]';
END $$;

-- (10) Paket-Arten: core.fn_queue_package_prompt legt eine wartende Zeile an (busy bei offener/wartender Frage, unbekannte
--      Art, ungueltiger Chat), on_reply supersede: nach einer Antwort des Bots verliert die gesendete Frage ihre Knoepfe statt
--      erneut gesendet zu werden; owner_notice der answer_fn reicht fn_answer_chat_prompt durch.
DO $$
DECLARE r jsonb; v_id bigint;
BEGIN
  DELETE FROM agent.chat_prompts WHERE chat_id = '222';
  INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply)
  VALUES ('t_pkgkind', 'core.fn_prompt_answer_hint', 'core', 'supersede') ON CONFLICT (kind) DO NOTHING;
  r := core.fn_queue_package_prompt(jsonb_build_object('kind', 'nope', 'chat_id', '222', 'agent', 'agent.finance', 'options', '[]'::jsonb));
  IF r->>'reason' <> 'unknown_kind' THEN RAISE EXCEPTION 'FAIL [10 unbekannte Art]: %', r; END IF;
  r := core.fn_queue_package_prompt(jsonb_build_object('kind', 't_pkgkind', 'chat_id', '999999', 'agent', 'agent.finance', 'options', '[]'::jsonb));
  IF r->>'reason' <> 'invalid_chat' THEN RAISE EXCEPTION 'FAIL [10 Chat ohne Person]: %', r; END IF;
  r := core.fn_queue_package_prompt(jsonb_build_object('kind', 't_pkgkind', 'chat_id', '222', 'agent', 'agent.finance',
         'card', jsonb_build_object('lines', jsonb_build_array(jsonb_build_object('kind', 'text', 'text', 'x'))),
         'options', '[{"key":"ok","label":"Ok"}]'::jsonb, 'payload', '{"a":1}'::jsonb));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [10 anlegen]: %', r; END IF;
  v_id := (r->>'prompt_id')::bigint;
  IF (SELECT status FROM agent.chat_prompts WHERE id = v_id) <> 'queued' OR (SELECT person_id FROM agent.chat_prompts WHERE id = v_id) <> 'lena' THEN
    RAISE EXCEPTION 'FAIL [10 Zeile]'; END IF;
  r := core.fn_queue_package_prompt(jsonb_build_object('kind', 't_pkgkind', 'chat_id', '222', 'agent', 'agent.finance', 'options', '[]'::jsonb));
  IF r->>'reason' <> 'busy' THEN RAISE EXCEPTION 'FAIL [10 busy wartend]: %', r; END IF;
  -- senden (wie der Cron mit ctx.duePrompt), dann antwortet der Bot auf etwas anderes -> superseded (Core-Art)
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id', '222'));
  IF (r->>'prompt_id')::bigint IS DISTINCT FROM v_id THEN RAISE EXCEPTION 'FAIL [10 senden]: %', r; END IF;
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_id, 'message_id', 4711));
  UPDATE agent.chat_prompts SET sent_at = now() - interval '1 minute' WHERE id = v_id;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id', '222', 'replied', true,'agent','agent.finance_advisor', 'run_started_at', now()::text));
  IF (SELECT status FROM agent.chat_prompts WHERE id = v_id) <> 'superseded' OR (r->>'send')::boolean
     OR NOT (r->'stale_message_ids') @> '[4711]'::jsonb THEN
    RAISE EXCEPTION 'FAIL [10 supersede]: % / %', r, (SELECT status FROM agent.chat_prompts WHERE id = v_id); END IF;
  -- eine frische offene Frage ist busy (die Meldung kaeme sonst unter eine Antwort); liegt sie laenger, macht sie Platz
  UPDATE agent.chat_prompts SET status = 'open', decided_at = NULL WHERE id = v_id;
  r := core.fn_queue_package_prompt(jsonb_build_object('kind', 't_pkgkind', 'chat_id', '222', 'agent', 'agent.finance', 'options', '[]'::jsonb));
  IF r->>'reason' IS DISTINCT FROM 'busy' THEN RAISE EXCEPTION 'FAIL [10 busy hinter frischer Frage]: %', r; END IF;
  UPDATE agent.chat_prompts SET sent_at = now() - interval '1 day' WHERE id = v_id;
  r := core.fn_queue_package_prompt(jsonb_build_object('kind', 't_pkgkind', 'chat_id', '222', 'agent', 'agent.finance', 'options', '[]'::jsonb));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [10 alte offene Frage sperrt]: %', r; END IF;
  RAISE NOTICE 'PASS [10 Paket-Art: anlegen, busy bei wartender und frischer offener Frage, unbekannt, ohne Person, supersede nach Antwort]';
END $$;

-- ---------- 11) Frage mit Bild: reservierter Schluessel text, Bild gerendert, Als Text zeigen, Foto-Merker, veraltetes Foto ----------
DO $$
DECLARE
  r jsonb; r2 jsonb; v_id bigint;
BEGIN
  DELETE FROM agent.chat_prompts WHERE chat_id = '222';
  r := core.fn_queue_package_prompt(jsonb_build_object('kind', 't_pkgkind', 'chat_id', '222', 'agent', 'agent.finance',
         'options', '[{"key":"text","label":"x"}]'::jsonb));
  IF r->>'reason' <> 'invalid_input' THEN RAISE EXCEPTION 'FAIL [11 reservierter Schluessel text]: %', r; END IF;
  r := core.fn_queue_package_prompt(jsonb_build_object('kind', 't_pkgkind', 'chat_id', '222', 'agent', 'agent.finance',
         'card', jsonb_build_object('lines', jsonb_build_array(jsonb_build_object('kind', 'text', 'text', 'Ersatz-Text')),
             'picture', jsonb_build_object('template', 'progress',
                 'data', jsonb_build_object('headline', jsonb_build_object('kind', 'money', 'value', 5, 'currency', 'EUR', 'sign', true),
                                            'rows', jsonb_build_array(jsonb_build_object('name', 'Beispiel', 'value', core.fn_ui_money(34.9, 'EUR'))),
                                            'cells', 0),
                 'caption', jsonb_build_object('key', 'core.prompt.button.note'))),
         'options', '[{"key":"ok","label":"Ok"}]'::jsonb));
  v_id := (r->>'prompt_id')::bigint;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id', '222'));
  IF (r->>'prompt_id')::bigint IS DISTINCT FROM v_id OR r->'picture'->>'template' <> 'progress'
     OR left(r->'picture'->'data'->>'headline', 1) <> '+' OR (r->'picture'->'data'->'rows'->0->>'value') !~ '34'
     OR (r->'picture'->'data'->>'cells')::int <> 0 OR r->'picture'->>'caption' <> 'EN:core.prompt.button.note'
     OR r->'picture'->'buttons_extra'->0->0->>'data' <> format('q:%s:text', v_id)
     OR jsonb_array_length(r->'picture'->'buttons_extra') <> 1 OR r->'card'->'lines'->0->>'text' <> 'Ersatz-Text' THEN
    RAISE EXCEPTION 'FAIL [11 Bild gerendert]: %', r; END IF;
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_id, 'message_id', 800, 'photo', true));
  IF (SELECT payload->>'photo' FROM agent.chat_prompts WHERE id = v_id) <> 'true' THEN RAISE EXCEPTION 'FAIL [11 Foto-Merker]'; END IF;
  -- Als Text zeigen: einmal -> then text, Zeile bleibt offen; zweiter Tipp -> veraltet
  r := core.fn_answer_chat_prompt(jsonb_build_object('data', format('q:%s:text', v_id), 'chat_id', '222', 'chat_type', 'private'));
  r2 := core.fn_answer_chat_prompt(jsonb_build_object('data', format('q:%s:text', v_id), 'chat_id', '222', 'chat_type', 'private'));
  -- die Hinweis-Zeile ersetzt die Bildunterschrift samt Frage (mode replace), die Frage steht nur in der Text-Fassung
  IF (r->>'ok')::boolean IS NOT TRUE OR r->>'then' <> 'text' OR r->'edit'->>'append' IS NULL OR r->'edit'->>'mode' IS DISTINCT FROM 'replace'
     OR (SELECT status FROM agent.chat_prompts WHERE id = v_id) <> 'open' OR r2->>'reason' <> 'outdated' THEN
    RAISE EXCEPTION 'FAIL [11 Als Text zeigen]: % / %', r, r2; END IF;
  -- text_only: dieselbe offene Zeile ohne Bild, das Foto nicht als veraltet gemeldet; danach als Text gemerkt
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id', '222', 'text_only', true));
  IF (r->>'prompt_id')::bigint IS DISTINCT FROM v_id OR r ? 'picture' OR jsonb_array_length(r->'stale') <> 0 THEN
    RAISE EXCEPTION 'FAIL [11 text_only]: %', r; END IF;
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_id, 'message_id', 801));
  IF (SELECT payload->>'photo' FROM agent.chat_prompts WHERE id = v_id) <> 'false' THEN RAISE EXCEPTION 'FAIL [11 als Text gemerkt]'; END IF;
  -- Foto, das der Bot mit einer anderen Antwort ueberholt (supersede): stale nennt photo + gerenderte Bildunterschrift
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_id, 'message_id', 802, 'photo', true));
  UPDATE agent.chat_prompts SET sent_at = now() - interval '1 minute' WHERE id = v_id;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id', '222', 'replied', true,'agent','agent.finance_advisor', 'run_started_at', now()::text));
  IF (SELECT status FROM agent.chat_prompts WHERE id = v_id) <> 'superseded' OR (r->'stale'->0->>'photo')::boolean IS NOT TRUE
     OR r->'stale'->0->>'caption' <> 'EN:core.prompt.button.note' OR (r->'stale'->0->>'message_id')::bigint <> 802 THEN
    RAISE EXCEPTION 'FAIL [11 veraltetes Foto]: %', r; END IF;
  -- text auf einer Frage ohne Foto -> veraltet
  r := core.fn_queue_package_prompt(jsonb_build_object('kind', 't_pkgkind', 'chat_id', '222', 'agent', 'agent.finance', 'options', '[{"key":"ok","label":"Ok"}]'::jsonb));
  v_id := (r->>'prompt_id')::bigint;
  PERFORM core.fn_next_chat_prompt(jsonb_build_object('chat_id', '222'));
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_id, 'message_id', 803));
  r := core.fn_answer_chat_prompt(jsonb_build_object('data', format('q:%s:text', v_id), 'chat_id', '222', 'chat_type', 'private'));
  IF r->>'reason' <> 'outdated' THEN RAISE EXCEPTION 'FAIL [11 text ohne Foto]: %', r; END IF;
  RAISE NOTICE 'PASS [11 Frage mit Bild: Schluessel text reserviert, Bild gerendert, Als Text zeigen 1x/2x, text_only, Foto-Merker, veraltetes Foto]';
END $$;

-- ---------- 12) Zusatz-Knoepfe card.extra_buttons: Bild- und Text-Weg, nur plan:ask/cron_off, cron_off nur Owner, Antworten vorn ----------
DO $$
DECLARE
  r jsonb; v_id bigint;
  v_card jsonb := jsonb_build_object('lines', jsonb_build_array(jsonb_build_object('kind', 'text', 'text', 'Ersatz-Text')),
      'extra_buttons', jsonb_build_array(
          jsonb_build_object('label_key', 'core.prompt.button.accept', 'data', 'plan:ask:finance:account_short:7'),
          jsonb_build_object('label_key', 'core.prompt.button.note', 'data', 'cron_off:drift_check'),
          jsonb_build_object('label_key', 'core.prompt.button.note', 'data', 'rsug:ok:1:1')),
      'picture', jsonb_build_object('template', 'progress', 'data', jsonb_build_object('cells', 0),
                                    'caption', jsonb_build_object('key', 'core.prompt.button.note')));
BEGIN
  -- Owner (111): buttons (= Text-Weg und Antwort-Reihe am Bild) tragen beide erlaubten Zusatz-Knoepfe, der fremde Prefix faellt weg;
  -- am Bild bleibt in buttons_extra nur Als Text zeigen (kein off_key)
  DELETE FROM agent.chat_prompts WHERE chat_id IN ('111', '222');
  r := core.fn_queue_package_prompt(jsonb_build_object('kind', 't_pkgkind', 'chat_id', '111', 'agent', 'agent.finance', 'card', v_card, 'options', '[]'::jsonb));
  v_id := (r->>'prompt_id')::bigint;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id', '111'));
  IF (r->>'prompt_id')::bigint IS DISTINCT FROM v_id
     OR (SELECT count(*) FROM jsonb_array_elements(r->'buttons') x, jsonb_array_elements(x) b) <> 2
     OR NOT (r->'buttons') @> '[[{"data":"plan:ask:finance:account_short:7"}]]'::jsonb
     OR NOT (r->'buttons') @> '[[{"data":"cron_off:drift_check"}]]'::jsonb
     OR (r->'buttons')::text LIKE '%rsug:%'
     OR r->'picture'->'buttons_extra'->0->0->>'data' <> format('q:%s:text', v_id) OR jsonb_array_length(r->'picture'->'buttons_extra') <> 1 THEN
    RAISE EXCEPTION 'FAIL [12 Owner]: %', r; END IF;
  -- Text-Weg nach Als Text zeigen (text_only): dieselben Zusatz-Knoepfe
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_id, 'message_id', 900, 'photo', true));
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id', '111', 'text_only', true));
  IF r ? 'picture' OR NOT (r->'buttons') @> '[[{"data":"cron_off:drift_check"}]]'::jsonb THEN
    RAISE EXCEPTION 'FAIL [12 text_only]: %', r; END IF;  -- Mitglied (222): cron_off entfaellt, plan:ask bleibt
  r := core.fn_queue_package_prompt(jsonb_build_object('kind', 't_pkgkind', 'chat_id', '222', 'agent', 'agent.finance', 'card', v_card, 'options', '[]'::jsonb));
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id', '222'));
  IF (r->'buttons')::text LIKE '%cron_off%' OR NOT (r->'buttons') @> '[[{"data":"plan:ask:finance:account_short:7"}]]'::jsonb THEN
    RAISE EXCEPTION 'FAIL [12 Mitglied ohne Abschalten]: %', r; END IF;
  -- Antworten + Zusatz: Antwort-Knoepfe stehen vorn (der Versand kappt auf seine festen Plaetze von hinten)
  DELETE FROM agent.chat_prompts WHERE chat_id = '111';
  r := core.fn_queue_package_prompt(jsonb_build_object('kind', 't_pkgkind', 'chat_id', '111', 'agent', 'agent.finance', 'card', v_card,
         'options', '[{"key":"a","label":"A"},{"key":"b","label":"B"}]'::jsonb));
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id', '111'));
  IF (SELECT b->>'data' FROM jsonb_array_elements(r->'buttons') WITH ORDINALITY x(rw, i), jsonb_array_elements(rw) WITH ORDINALITY y(b, j) ORDER BY i, j LIMIT 1) NOT LIKE '%:a'
     OR (SELECT b->>'data' FROM jsonb_array_elements(r->'buttons') WITH ORDINALITY x(rw, i), jsonb_array_elements(rw) WITH ORDINALITY y(b, j) ORDER BY i, j OFFSET 1 LIMIT 1) NOT LIKE '%:b' THEN
    RAISE EXCEPTION 'FAIL [12 Antworten vorn]: %', r; END IF;
  RAISE NOTICE 'PASS [12 Zusatz-Knoepfe: Text- und Bild-Weg, nur plan:ask/cron_off, cron_off nur Owner, Antworten vorn]';
END $$;

-- ---------- 13) in_run: ein Tool legt im eigenen Lauf eine wartende Frage an; wartende oder offene Frage bleibt busy ----------
DO $$
DECLARE
  r jsonb;
BEGIN
  DELETE FROM agent.chat_prompts WHERE chat_id = '111';
  INSERT INTO agent.thinking_lease (execution_id, chat_id, expires_at) VALUES ('t_inrun', 111, now() + interval '1 minute');
  r := core.fn_queue_package_prompt(jsonb_build_object('kind', 't_pkgkind', 'chat_id', '111', 'agent', 'agent.finance', 'options', '[]'::jsonb));
  IF r->>'reason' IS DISTINCT FROM 'busy' THEN RAISE EXCEPTION 'FAIL [13 ohne in_run busy im Lauf]: %', r; END IF;
  r := core.fn_queue_package_prompt(jsonb_build_object('kind', 't_pkgkind', 'chat_id', '111', 'agent', 'agent.finance', 'options', '[]'::jsonb, 'in_run', true));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [13 in_run im eigenen Lauf]: %', r; END IF;
  -- wartende Frage -> busy, auch mit in_run
  r := core.fn_queue_package_prompt(jsonb_build_object('kind', 't_pkgkind', 'chat_id', '111', 'agent', 'agent.finance', 'options', '[]'::jsonb, 'in_run', true));
  IF r->>'reason' IS DISTINCT FROM 'busy' THEN RAISE EXCEPTION 'FAIL [13 in_run hinter wartender Frage]: %', r; END IF;
  -- offene Frage -> mit in_run busy (ohne in_run wartet die neue dahinter)
  UPDATE agent.chat_prompts SET status = 'open' WHERE chat_id = '111';
  r := core.fn_queue_package_prompt(jsonb_build_object('kind', 't_pkgkind', 'chat_id', '111', 'agent', 'agent.finance', 'options', '[]'::jsonb, 'in_run', true));
  IF r->>'reason' IS DISTINCT FROM 'busy' THEN RAISE EXCEPTION 'FAIL [13 in_run hinter offener Frage]: %', r; END IF;
  DELETE FROM agent.thinking_lease WHERE execution_id = 't_inrun';
  RAISE NOTICE 'PASS [13 in_run: eigener Lauf kein busy, wartende/offene Frage busy]';
END $$;

-- ---------- 13b) in_run: eine gesendete Meldung ohne Knoepfe sperrt die naechste Frage nicht; je Sache ersetzt eine neue Frage nur ihre eigene ----------
DO $$
DECLARE
  r jsonb; v_old bigint; v_a bigint; v_b bigint;
  c record;
  v_q jsonb := jsonb_build_object('kind', 't_pkgkind', 'chat_id', '111', 'agent', 'agent.finance', 'options', '[{"key":"ok","label":"Ok"}]'::jsonb);
BEGIN
  FOR c IN SELECT * FROM (VALUES ('Meldung ohne Knoepfe', '[]'::jsonb, '{}'::jsonb, true, true), ('dieselbe ohne in_run', '[]', '{}', false, false),
      ('mit Antwort', '[{"key":"ok","label":"Ok"}]', '{}', true, false),
      ('mit Zusatz-Knopf', '[]', '{"extra_buttons":[{"label_key":"core.prompt.button.accept","data":"plan:ask:finance:account_short:7"}]}', true, false)) v(what, options, card, in_run, want) LOOP
    DELETE FROM agent.chat_prompts WHERE chat_id = '111';
    INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, sent_at, message_id, card, options)
    VALUES ('111', 'erika', 'agent.finance', 't_pkgkind', 'open', now(), 950, c.card, c.options) RETURNING id INTO v_old;
    r := core.fn_queue_package_prompt(v_q || jsonb_build_object('in_run', c.in_run));
    IF (r->>'ok')::boolean IS DISTINCT FROM c.want THEN RAISE EXCEPTION 'FAIL [13b %]: %', c.what, r; END IF;
  END LOOP;

  DELETE FROM agent.chat_prompts WHERE chat_id = '111';
  v_a := (core.fn_queue_package_prompt(v_q || '{"prepared":true,"payload":{"subject":"1"}}')->>'prompt_id')::bigint;
  v_b := (core.fn_queue_package_prompt(v_q || '{"prepared":true,"payload":{"subject":"2"}}')->>'prompt_id')::bigint;
  PERFORM core.fn_queue_package_prompt(v_q || '{"in_run":true,"payload":{"subject":"1"}}');
  IF (SELECT status FROM agent.chat_prompts WHERE id = v_a) <> 'superseded' OR (SELECT status FROM agent.chat_prompts WHERE id = v_b) <> 'queued' THEN
    RAISE EXCEPTION 'FAIL [13b andere Sache ersetzt]'; END IF;
  DELETE FROM agent.chat_prompts WHERE chat_id = '111';
  RAISE NOTICE 'PASS [13b Meldung ohne Knoepfe, Sachen getrennt]';
END $$;

-- ---------- 14) nie gesendete supersede-Zeile nach 10 Minuten: Paket-Meldung wird nachgesendet, Core-Art verworfen ----------
DO $$
DECLARE
  r jsonb; v_id bigint;
BEGIN
  INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply)
  VALUES ('t_pkgnotice', 'core.fn_prompt_answer_hint', 'finance', 'supersede') ON CONFLICT (kind) DO NOTHING;
  DELETE FROM agent.chat_prompts WHERE chat_id = '111';
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, ord, status, card, options, payload, created_at)
  VALUES ('111', 'erika', 'agent.finance', 't_pkgnotice', 1, 'open', '{"lines":[{"kind":"text","text":"Meldung"}]}', '[]', '{}', now() - interval '20 minutes')
  RETURNING id INTO v_id;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id', '111', 'replied', true,'agent','agent.finance_advisor', 'run_started_at', now()::text));
  IF (r->>'send')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [14 Paket-Meldung unter einer Antwort]: %', r; END IF;
  r := core.fn_queue_package_prompt(jsonb_build_object('kind', 't_pkgnotice', 'chat_id', '111', 'agent', 'agent.finance', 'options', '[]'::jsonb, 'resume', true));
  IF (r->>'prompt_id')::bigint IS DISTINCT FROM v_id THEN RAISE EXCEPTION 'FAIL [14 der Zeitplan findet sie nicht]: %', r; END IF;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id', '111', 'notice', true));
  IF (r->>'prompt_id')::bigint IS DISTINCT FROM v_id OR (r->>'send')::boolean IS NOT TRUE
     OR (SELECT status FROM agent.chat_prompts WHERE id = v_id) <> 'open' THEN
    RAISE EXCEPTION 'FAIL [14 Paket-Meldung nachgesendet]: %', r; END IF;
  -- Core-Art (t_pkgkind, package core) ohne Senden -> superseded wie bisher
  UPDATE agent.chat_prompts SET kind = 't_pkgkind' WHERE id = v_id;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id', '111', 'replied', true,'agent','agent.finance_advisor', 'run_started_at', now()::text));
  IF (SELECT status FROM agent.chat_prompts WHERE id = v_id) <> 'superseded' THEN
    RAISE EXCEPTION 'FAIL [14 Core-Art verworfen]: %', r; END IF;
  RAISE NOTICE 'PASS [14 nie gesendete Paket-Meldung wird nachgesendet, Core-Art verworfen]';
END $$;

-- Szene: Eine Plan-Karte wartet, die Person schickt etwas ganz anderes. Nur die Antwort darauf kommt; die Karte bleibt oben
-- stehen, zieht keine Antwort an sich, haelt keine andere Meldung auf und gilt beim Tipp auch spaeter noch.
DO $$
DECLARE
  r      jsonb;
  v_card bigint;
  v_wait bigint;
  v_pkg  bigint;
  v_t0   timestamptz := clock_timestamp();
BEGIN
  DELETE FROM agent.chat_prompts;
  INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply)
  VALUES ('t_scene_plan', 'core.fn_prompt_answer_choice', 'core', 'resend'), ('t_scene_pkg', 'core.fn_prompt_answer_choice', 'finance', 'supersede'),
         ('t_scene_hour', 'core.fn_prompt_answer_choice', 'finance', 'supersede');
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options, message_id, sent_at)
  VALUES ('111','erika','agent.finance_advisor','t_scene_plan','open','{"lines":[{"kind":"text","text":"Plan-Karte"}]}',
          '[{"key":"o1","label":"Gilt so"}]', 7001, v_t0 - interval '20 minutes') RETURNING id INTO v_card;

  -- ein "Danke" beantwortet der Router selbst: die Karte kommt nicht neu, bleibt aber die Frage, auf die ein kurzer Text antwortet
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', v_t0,'replied', true));
  IF (r->>'send')::boolean IS NOT FALSE OR (SELECT payload ? 'parked_at' FROM agent.chat_prompts WHERE id = v_card) THEN
    RAISE EXCEPTION 'FAIL [S1 Router antwortet selbst]: %', r; END IF;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', v_t0,'replied', true,'agent','agent.finance'));
  IF (r->>'send')::boolean IS NOT FALSE OR r->'stale_message_ids' <> '[]'::jsonb THEN
    RAISE EXCEPTION 'FAIL [S1 Plan-Karte platzt in ein anderes Thema]: %', r; END IF;
  IF core.fn_open_chat_prompt('111') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [S1 gilt weiter als offene Frage]'; END IF;
  RAISE NOTICE 'PASS [S1 nur die Antwort]';

  r := core.fn_advisor_pins(jsonb_build_object('person_id','erika','role','owner','chat_id','111'));
  IF r->>'open_prompt_agent' IS NOT NULL THEN RAISE EXCEPTION 'FAIL [S2 wartende Karte zieht Antworten an sich]: %', r; END IF;
  RAISE NOTICE 'PASS [S2 kurze Antwort bleibt beim anderen Thema]';

  -- eine wartende Karte desselben Beraters kommt ebenso wenig in ein fremdes Thema
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options)
  VALUES ('222','lena','agent.finance_advisor','t_scene_plan','queued','{"lines":[{"kind":"text","text":"Wartet"}]}',
          '[{"key":"o1","label":"Gilt so"}]') RETURNING id INTO v_wait;
  UPDATE agent.chat_prompts SET created_at = v_t0 - interval '1 hour' WHERE id = v_wait;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','222','run_started_at', v_t0,'replied', true,'agent','agent.finance'));
  IF (r->>'send')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [S3 Schlange platzt in ein anderes Thema]: %', r; END IF;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','222','run_started_at', v_t0,'replied', false,'agent','agent.finance_advisor'));
  IF (r->>'send')::boolean IS NOT TRUE OR (r->>'prompt_id')::bigint <> v_wait THEN RAISE EXCEPTION 'FAIL [S3 mit weiter kommt sie]: %', r; END IF;
  RAISE NOTICE 'PASS [S3 Schlange wartet auf ihr Thema]';

  -- eine Meldung des Haushaltsbuchs wird von der liegenden Plan-Karte nicht aufgehalten
  r := core.fn_queue_package_prompt(jsonb_build_object('kind','t_scene_pkg','chat_id','111','agent','agent.finance',
         'card', '{"lines":[{"kind":"text","text":"Preis gestiegen"}]}'::jsonb, 'options', '[{"key":"o1","label":"Passt"}]'::jsonb));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [S4 busy]: %', r; END IF;
  v_pkg := (r->>'prompt_id')::bigint;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','notice', true));
  IF (r->>'send')::boolean IS NOT TRUE OR (r->>'prompt_id')::bigint <> v_pkg THEN RAISE EXCEPTION 'FAIL [S4 Meldung haengt hinter der Plan-Karte]: %', r; END IF;
  IF (SELECT count(*) FROM agent.chat_prompts WHERE chat_id = '111' AND status = 'open') <> 1 THEN RAISE EXCEPTION 'FAIL [S4 eine offene Zeile]'; END IF;
  RAISE NOTICE 'PASS [S4 Meldung kommt durch]';

  -- der spaete Tipp auf die Plan-Karte gilt, die offene Meldung bleibt offen
  r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:o1', v_card), 'chat_id','111','chat_type','private'));
  IF (r->>'ok')::boolean IS NOT TRUE OR (SELECT status FROM agent.chat_prompts WHERE id = v_card) <> 'answered' THEN
    RAISE EXCEPTION 'FAIL [S5 spaeter Tipp]: %', r; END IF;
  IF (SELECT status FROM agent.chat_prompts WHERE id = v_pkg) <> 'open' THEN RAISE EXCEPTION 'FAIL [S5 andere Karte veraendert]'; END IF;
  RAISE NOTICE 'PASS [S5 spaeter Tipp gilt]';

  -- auch beim selben Berater steht unter einer Antwort nur, was zur Frage gehoert; "weiter" (er schweigt) holt die Karte
  UPDATE agent.chat_prompts SET sent_at = v_t0 - interval '5 minutes', message_id = 7100, created_at = v_t0 - interval '5 minutes' WHERE id = v_wait;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','222','run_started_at', v_t0,'replied', true,'agent','agent.finance_advisor'));
  IF (r->>'send')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [S6 alte Karte unter der Antwort]: %', r; END IF;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','222','run_started_at', v_t0,'replied', false,'agent','agent.finance_advisor'));
  IF (r->>'send')::boolean IS NOT TRUE OR (r->>'resend')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [S6 weiter]: %', r; END IF;
  RAISE NOTICE 'PASS [S6 eigenes Thema]';

  -- zurueckgestellte Karte mit Bild: "Als Text zeigen" und die Anmerkung machen sie wieder zur offenen Frage, die andere bleibt tippbar
  DELETE FROM agent.chat_prompts;
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options, message_id, sent_at, payload)
  VALUES ('111','erika','agent.finance_advisor','t_scene_plan','queued','{"lines":[{"kind":"text","text":"Plan-Karte"}]}',
          '[{"key":"o1","label":"Gilt so"},{"key":"note","label":"Anders"}]', 7201, v_t0 - interval '20 minutes',
          jsonb_build_object('parked_at', v_t0, 'photo', true)) RETURNING id INTO v_card;
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options, message_id, sent_at)
  VALUES ('111','erika','agent.finance','t_scene_pkg','open','{"lines":[{"kind":"text","text":"Preis gestiegen"}]}',
          '[{"key":"o1","label":"Passt"}]', 7202, v_t0) RETURNING id INTO v_pkg;
  r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:text', v_card), 'chat_id','111','chat_type','private'));
  IF r->>'then' IS DISTINCT FROM 'text' THEN RAISE EXCEPTION 'FAIL [S7 Als Text zeigen]: %', r; END IF;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','text_only', true));
  IF (r->>'prompt_id')::bigint IS DISTINCT FROM v_card THEN RAISE EXCEPTION 'FAIL [S7 falsche Karte als Text]: %', r; END IF;
  r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:o1', v_pkg), 'chat_id','111','chat_type','private'));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [S7 andere Karte tot]: %', r; END IF;
  UPDATE agent.chat_prompts SET payload = payload || jsonb_build_object('parked_at', v_t0), sent_at = now() WHERE id = v_card;
  r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:note', v_card), 'chat_id','111','chat_type','private'));
  IF NOT r ? 'force_reply' OR core.fn_advisor_pins(jsonb_build_object('person_id','erika','role','owner','chat_id','111'))->>'open_prompt_agent'
       IS DISTINCT FROM 'agent.finance_advisor' THEN RAISE EXCEPTION 'FAIL [S7 Anmerkung geht an den Falschen]: %', r; END IF;
  RAISE NOTICE 'PASS [S7 Bild und Anmerkung an der alten Karte]';

  -- eine eben in diesem Lauf angelegte Karte kommt immer, auch wenn ein anderer Agent den Text schrieb
  DELETE FROM agent.chat_prompts;
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options)
  VALUES ('111','erika','agent.finance_advisor','t_scene_plan','queued','{"lines":[{"kind":"text","text":"Eben vorgeschlagen"}]}',
          '[{"key":"o1","label":"Gilt so"}]') RETURNING id INTO v_card;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', now() - interval '1 minute','replied', true,'agent','agent.finance'));
  IF (r->>'prompt_id')::bigint IS DISTINCT FROM v_card THEN RAISE EXCEPTION 'FAIL [S8 neue Karte bleibt liegen]: %', r; END IF;
  RAISE NOTICE 'PASS [S8 neue Karte kommt]';

  -- Karte des einen Beraters offen, der andere schlaegt eben etwas vor: seine Karte kommt, mit und ohne eigenen Text; die alte bleibt tippbar
  FOR i IN 1..2 LOOP
    DELETE FROM agent.chat_prompts;
    INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options, message_id, sent_at)
    VALUES ('111','erika','agent.finance_advisor','t_scene_plan','open','{"lines":[{"kind":"text","text":"Finanzplan"}]}',
            '[{"key":"o1","label":"Gilt so"}]', 7301, v_t0 - interval '1 minute') RETURNING id INTO v_card;
    INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options, created_at)
    VALUES ('111','erika','agent.career_advisor','t_scene_plan','queued','{"lines":[{"kind":"text","text":"Karriere"}]}',
            '[{"key":"o1","label":"Gilt so"}]', clock_timestamp()) RETURNING id INTO v_wait;
    r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', v_t0,'replied', i = 1,'agent','agent.career_advisor'));
    IF (r->>'prompt_id')::bigint IS DISTINCT FROM v_wait THEN RAISE EXCEPTION 'FAIL [S9.% neue Karte haengt hinter fremder]: %', i, r; END IF;
    r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:o1', v_card), 'chat_id','111','chat_type','private'));
    IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [S9.% alte Karte tot]: %', i, r; END IF;
  END LOOP;
  RAISE NOTICE 'PASS [S9 zwei Berater]';

  -- eine Karte, die Telegram nie annahm, haelt die Meldung eines anderen Themas nicht auf und kommt mit ihrem Berater nach
  DELETE FROM agent.chat_prompts;
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options)
  VALUES ('111','erika','agent.finance_advisor','t_scene_plan','open','{"lines":[{"kind":"text","text":"Nie angekommen"}]}',
          '[{"key":"o1","label":"Gilt so"}]') RETURNING id INTO v_card;
  UPDATE agent.chat_prompts SET created_at = v_t0 - interval '1 hour' WHERE id = v_card;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', v_t0,'replied', true,'agent','agent.finance'));
  IF (r->>'send')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [S10 fremde Karte im Thema]: %', r; END IF;
  r := core.fn_queue_package_prompt(jsonb_build_object('kind','t_scene_pkg','chat_id','111','agent','agent.finance',
         'card', '{"lines":[{"kind":"text","text":"Preis gestiegen"}]}'::jsonb, 'options', '[{"key":"o1","label":"Passt"}]'::jsonb));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [S10 nie gesendete Karte sperrt Meldungen]: %', r; END IF;
  v_pkg := (r->>'prompt_id')::bigint;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','notice', true));
  IF (r->>'prompt_id')::bigint IS DISTINCT FROM v_pkg THEN RAISE EXCEPTION 'FAIL [S10 Meldung haengt hinter nie gesendeter Karte]: %', r; END IF;
  UPDATE agent.chat_prompts SET status = 'answered', answer_key = 'o1', decided_at = clock_timestamp() WHERE id = v_pkg;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', clock_timestamp(),'replied', false,'agent','agent.finance_advisor'));
  IF (r->>'prompt_id')::bigint IS DISTINCT FROM v_card THEN RAISE EXCEPTION 'FAIL [S10 Karte geht verloren]: %', r; END IF;
  -- das Senden war nur langsam: die Karte trat inzwischen zurueck, kommt doch noch an, und ihr Tipp gilt
  UPDATE agent.chat_prompts SET status = 'open', message_id = NULL, sent_at = NULL, payload = payload - 'parked_at' WHERE id = v_card;
  PERFORM core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', clock_timestamp(),'replied', true,'agent','agent.finance'));
  r := core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_card, 'message_id', 7601));
  IF (SELECT message_id FROM agent.chat_prompts WHERE id = v_card) IS DISTINCT FROM 7601 THEN RAISE EXCEPTION 'FAIL [S10 spaet angekommen]: %', r; END IF;
  r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:o1', v_card), 'chat_id','111','chat_type','private'));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [S10 Tipp auf spaet angekommene Karte]: %', r; END IF;
  RAISE NOTICE 'PASS [S10 nie gesendete Karte]';

  -- Szene Bankdatei: die Buchhaltung fragt mit Antwort-Knoepfen zurueck; der spaetere Tipp auf die Plan-Karte gilt trotzdem
  DELETE FROM agent.chat_prompts;
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options, message_id, sent_at)
  VALUES ('111','erika','agent.finance_advisor','t_scene_plan','open','{"lines":[{"kind":"text","text":"Plan-Karte"}]}',
          '[{"key":"o1","label":"Gilt so"},{"key":"note","label":"Anders"}]', 7401, v_t0 - interval '1 minute') RETURNING id INTO v_card;
  r := core.fn_create_choice_prompt('{"chat_id":"111","agent":"agent.finance","options":["Girokonto","Tagesgeld"]}');
  v_pkg := (r->>'prompt_id')::bigint;
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_pkg, 'message_id', 7402));
  r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:note', v_card), 'chat_id','111','chat_type','private'));
  IF NOT r ? 'force_reply' THEN RAISE EXCEPTION 'FAIL [S11 Plan-Karte nach Rueckfrage tot]: %', r; END IF;
  -- die Antwort-Knoepfe traten dafuer zurueck: die naechste Antwort erledigt sie, sie kommen nie als eigene Karte wieder
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', clock_timestamp(),'replied', true,'agent','agent.finance'));
  IF (SELECT status FROM agent.chat_prompts WHERE id = v_pkg) <> 'superseded' OR NOT r->'stale_message_ids' @> '[7402]' THEN
    RAISE EXCEPTION 'FAIL [S11 alte Antwort-Knoepfe]: %', r; END IF;
  RAISE NOTICE 'PASS [S11 Rueckfrage mit Knoepfen]';

  -- eine schon gezeigte Karte, die einer anderen wich, folgt denselben Regeln wie eine offene: nie unter eine Antwort, erst mit "weiter"
  DELETE FROM agent.chat_prompts;
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options, message_id, sent_at, payload)
  VALUES ('111','erika','agent.finance_advisor','t_scene_plan','queued','{"lines":[{"kind":"text","text":"Plan-Karte"}]}',
          '[{"key":"o1","label":"Gilt so"}]', 7501, v_t0 - interval '1 minute', jsonb_build_object('parked_at', v_t0)) RETURNING id INTO v_card;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', v_t0,'replied', true,'agent','agent.finance_advisor'));
  IF (r->>'send')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [S12 alte Karte unter der Antwort]: %', r; END IF;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', v_t0,'replied', false,'agent','agent.finance_advisor'));
  IF (r->>'prompt_id')::bigint IS DISTINCT FROM v_card THEN RAISE EXCEPTION 'FAIL [S12 Karte bleibt weg]: %', r; END IF;

  -- eine Paket-Meldung, die schon im Chat stand, bleibt dort tippbar; eine nie gezeigte kommt nicht unter die Antwort
  DELETE FROM agent.chat_prompts;
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options, message_id, sent_at, payload)
  VALUES ('111','erika','agent.finance','t_scene_pkg','queued','{"lines":[{"kind":"text","text":"Preis gestiegen"}]}',
          '[{"key":"o1","label":"Passt"}]', 7502, v_t0 - interval '1 minute', jsonb_build_object('parked_at', v_t0)) RETURNING id INTO v_card;
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options)
  VALUES ('111','erika','agent.finance','t_scene_pkg','queued','{"lines":[{"kind":"text","text":"Noch nie gezeigt"}]}',
          '[{"key":"o1","label":"Passt"}]') RETURNING id INTO v_pkg;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', v_t0,'replied', true,'agent','agent.career_advisor'));
  IF (r->>'send')::boolean IS NOT FALSE OR r->'stale_message_ids' <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [S12 Meldung unter der Antwort]: %', r; END IF;
  r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:o1', v_card), 'chat_id','111','chat_type','private'));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [S12 gezeigte Meldung tot]: %', r; END IF;
  RAISE NOTICE 'PASS [S12 schon gezeigte Karten]';

  -- Stapel aus zwei Karten: er macht als Ganzes Pause und geht als Ganzes weiter
  CREATE FUNCTION core.fn_prompt_answer_t_stack(p jsonb) RETURNS jsonb LANGUAGE sql AS
    $f$ SELECT CASE WHEN p->>'key' = 'bad' THEN '{"ok":false,"reason":"save_failed"}'::jsonb ELSE '{"ok":true}'::jsonb END $f$;
  INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply) VALUES ('t_scene_stack', 'core.fn_prompt_answer_t_stack', 'core', 'resend');
  DELETE FROM agent.chat_prompts;
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, batch_id, ord, card, options, message_id, sent_at)
  VALUES ('111','erika','agent.finance_advisor','t_scene_stack','open','00000000-0000-4000-8000-000000000001',1,'{"lines":[{"kind":"text","text":"Eins"}]}',
          '[{"key":"o1","label":"Gilt so"},{"key":"bad","label":"Kaputt"}]', 7701, v_t0 - interval '1 minute') RETURNING id INTO v_card;
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, batch_id, ord, card, options)
  VALUES ('111','erika','agent.finance_advisor','t_scene_stack','queued','00000000-0000-4000-8000-000000000001',2,'{"lines":[{"kind":"text","text":"Zwei"}]}',
          '[{"key":"o1","label":"Gilt so"}]') RETURNING id INTO v_wait;
  UPDATE agent.chat_prompts SET created_at = v_t0 - interval '2 minutes';
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', v_t0,'replied', true,'agent','agent.finance'));
  IF (r->>'send')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [S13 Stapel im fremden Thema]: %', r; END IF;
  r := core.fn_queue_package_prompt(jsonb_build_object('kind','t_scene_pkg','chat_id','111','agent','agent.finance',
         'card', '{"lines":[{"kind":"text","text":"Preis gestiegen"}]}'::jsonb, 'options', '[{"key":"o1","label":"Passt"}]'::jsonb));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [S13 Stapel sperrt Meldungen]: %', r; END IF;
  v_pkg := (r->>'prompt_id')::bigint;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','notice', true));
  IF (r->>'prompt_id')::bigint IS DISTINCT FROM v_pkg THEN RAISE EXCEPTION 'FAIL [S13 Meldung kommt nicht]: %', r; END IF;
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_pkg, 'message_id', 7702));
  PERFORM core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:o1', v_pkg), 'chat_id','111','chat_type','private'));
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', clock_timestamp(),'replied', false,'agent',''));
  IF (r->>'send')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [S13 zweite Karte platzt nach fremdem Tipp herein]: %', r; END IF;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', clock_timestamp(),'replied', true,'agent','agent.finance_advisor'));
  IF (r->>'send')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [S13 zweite Karte unter der Rueckfrage]: %', r; END IF;
  -- Tipp auf die alte erste Karte: misslingt er, bleibt sie tippbar; gelingt er, kommt sofort die zweite, auch wenn eine Meldung offen ist
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options, message_id, sent_at)
  VALUES ('111','erika','agent.finance','t_scene_pkg','open','{"lines":[{"kind":"text","text":"Noch eine Meldung"}]}','[{"key":"o1","label":"Passt"}]', 7703, clock_timestamp())
  RETURNING id INTO v_pkg;
  r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:bad', v_card), 'chat_id','111','chat_type','private'));
  IF (r->>'ok')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'SETUP FAIL [S13]: %', r; END IF;
  r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:o1', v_card), 'chat_id','111','chat_type','private'));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [S13 zweiter Versuch nach Fehler]: %', r; END IF;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', clock_timestamp(),'replied', false,'agent',''));
  IF (r->>'prompt_id')::bigint IS DISTINCT FROM v_wait THEN RAISE EXCEPTION 'FAIL [S13 zweite Karte folgt nicht]: %', r; END IF;
  -- die Meldung trat dafuer zurueck: sie steht noch im Chat und kommt nach dem naechsten Tipp nicht noch einmal
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_wait, 'message_id', 7704));
  PERFORM core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:o1', v_wait), 'chat_id','111','chat_type','private'));
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', clock_timestamp(),'replied', false,'agent',''));
  IF (r->>'send')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [S13 Meldung doppelt]: %', r; END IF;
  r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:o1', v_pkg), 'chat_id','111','chat_type','private'));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [S13 Meldung tot]: %', r; END IF;
  RAISE NOTICE 'PASS [S13 Stapel]';

  -- Telegram lehnt ab: die Zeile gilt nicht als gesendet, sperrt nichts und kommt mit ihrem Berater nach
  DELETE FROM agent.chat_prompts;
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options)
  VALUES ('111','erika','agent.finance_advisor','t_scene_plan','open','{"lines":[{"kind":"text","text":"Abgelehnt"}]}','[{"key":"o1","label":"Gilt so"}]') RETURNING id INTO v_card;
  UPDATE agent.chat_prompts SET created_at = v_t0 - interval '1 hour';
  r := core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_card, 'message_id', ''));
  IF (r->>'ok')::boolean IS NOT FALSE OR (SELECT sent_at FROM agent.chat_prompts WHERE id = v_card) IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [S14 abgelehnt gilt als gesendet]: %', r; END IF;
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options, created_at)
  VALUES ('111','erika','agent.career_advisor','t_scene_plan','queued','{"lines":[{"kind":"text","text":"Karriere"}]}','[{"key":"o1","label":"Gilt so"}]', clock_timestamp()) RETURNING id INTO v_wait;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', v_t0,'replied', true,'agent','agent.career_advisor'));
  IF (r->>'prompt_id')::bigint IS DISTINCT FROM v_wait THEN RAISE EXCEPTION 'FAIL [S14 abgelehnte Karte sperrt]: %', r; END IF;
  RAISE NOTICE 'PASS [S14 Telegram lehnt ab]';

  -- eine alte Frage kommt nie unter eine Antwort, auch nicht Tage spaeter und nicht nach einem Abstecher; sie bleibt oben tippbar
  DELETE FROM agent.chat_prompts;
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options)
  VALUES ('111','erika','agent.finance_advisor','t_scene_plan','open','{"lines":[{"kind":"text","text":"Plan-Karte"}]}','[{"key":"o1","label":"Gilt so"}]') RETURNING id INTO v_card;
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, batch_id, ord, card, options)
  SELECT '111','erika','agent.finance_advisor','t_scene_plan','queued', batch_id, 2, '{"lines":[{"kind":"text","text":"Zwei"}]}','[{"key":"o1","label":"Gilt so"}]'
    FROM agent.chat_prompts WHERE id = v_card;
  UPDATE agent.chat_prompts SET created_at = v_t0 - interval '1 hour';
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_card, 'message_id', 7801));
  FOR i IN 1..3 LOOP
    r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', clock_timestamp(),'replied', true,'agent','agent.finance_advisor'));
    IF (r->>'send')::boolean IS NOT FALSE OR r->'stale_message_ids' <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [S15.% unter der Antwort]: %', i, r; END IF;
    IF i = 1 THEN
      IF core.fn_open_chat_prompt('111')->>'id' IS DISTINCT FROM v_card::text THEN RAISE EXCEPTION 'FAIL [S15 zieht kurze Antworten nicht mehr an]'; END IF;
      UPDATE agent.chat_prompts SET sent_at = now() - interval '9 days' WHERE id = v_card;
    ELSE
      PERFORM core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', clock_timestamp(),'replied', true,'agent','agent.finance'));
    END IF;
  END LOOP;
  -- der Berater weiss von ihr, und "weiter" (er schweigt) holt sie; lehnt Telegram ab, geht es noch einmal
  IF core.fn_chat_prompt_waiting('111', 'agent.finance_advisor') IS DISTINCT FROM v_card OR core.fn_chat_prompt_waiting('111', 'agent.finance') IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [S15 wartende Karte]'; END IF;
  FOR i IN 1..2 LOOP
    r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', clock_timestamp(),'replied', false,'agent','agent.finance_advisor'));
    IF (r->>'prompt_id')::bigint IS DISTINCT FROM v_card OR r->'stale'->0->>'own' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'FAIL [S15.% weiter]: %', i, r; END IF;
    PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_card, 'message_id', CASE WHEN i = 1 THEN '' ELSE '7802' END));
  END LOOP;
  -- legte derselbe Lauf eine neue Karte an, spricht die
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options, created_at)
  VALUES ('111','erika','agent.finance_advisor','t_scene_plan','queued','{"lines":[{"kind":"text","text":"Neu"}]}','[{"key":"o1","label":"Gilt so"}]', clock_timestamp()) RETURNING id INTO v_wait;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', clock_timestamp() - interval '1 second','replied', false,'agent','agent.finance_advisor'));
  IF (r->>'prompt_id')::bigint IS DISTINCT FROM v_wait THEN RAISE EXCEPTION 'FAIL [S15 neue Karte zuerst]: %', r; END IF;
  RAISE NOTICE 'PASS [S15 nichts Altes unter einer Antwort]';

  -- eine Frage steht offen, derselbe Berater schlaegt eben etwas Neues vor: das Neue kommt, mit und ohne Begleittext; die alte Frage bleibt tippbar
  FOR i IN 1..2 LOOP
    DELETE FROM agent.chat_prompts;
    INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options, message_id, sent_at, created_at)
    VALUES ('111','erika','agent.finance_advisor','t_scene_plan','open','{"lines":[{"kind":"text","text":"Hinweis"}]}',
            '[{"key":"o1","label":"Klar"},{"key":"note","label":"Anders"}]', 7901, v_t0 - interval '1 minute', v_t0 - interval '1 minute') RETURNING id INTO v_card;
    INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options, created_at)
    VALUES ('111','erika','agent.finance_advisor','t_scene_plan','queued','{"lines":[{"kind":"text","text":"Neues Thema"}]}',
            '[{"key":"o1","label":"Gilt so"}]', clock_timestamp()) RETURNING id INTO v_wait;
    r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', v_t0,'replied', i = 1,'agent', CASE WHEN i = 1 THEN 'agent.finance_advisor' ELSE '' END));
    IF (r->>'prompt_id')::bigint IS DISTINCT FROM v_wait THEN RAISE EXCEPTION 'FAIL [S16.% neue Karte haengt hinter der eigenen]: %', i, r; END IF;
    PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_wait, 'message_id', 7902));
    r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:%s', v_card, CASE WHEN i = 1 THEN 'note' ELSE 'o1' END), 'chat_id','111','chat_type','private'));
    IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [S16.% alte Frage tot]: %', i, r; END IF;
  END LOOP;
  RAISE NOTICE 'PASS [S16 neue Karte desselben Beraters]';

  -- mehrere Stapel eines Beraters: beim Themenwechsel macht das ganze Gespraech Pause, auch wenn gerade keine seiner Karten offen ist
  FOR i IN 1..2 LOOP
    DELETE FROM agent.chat_prompts;
    INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options, message_id, sent_at, created_at)
    VALUES ('111','erika','agent.finance_advisor','t_scene_plan','queued','{"lines":[{"kind":"text","text":"Pruefpunkt"}]}',
            '[{"key":"o1","label":"Klar"}]', 8001, v_t0 - interval '2 minutes', v_t0 - interval '2 minutes') RETURNING id INTO v_card;
    IF i = 1 THEN
      INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options, message_id, sent_at, created_at)
      VALUES ('111','erika','agent.finance_advisor','t_scene_plan','open','{"lines":[{"kind":"text","text":"Thema"}]}',
              '[{"key":"o1","label":"Gilt so"}]', 8002, v_t0 - interval '1 minute', v_t0 - interval '1 minute');
    END IF;
    r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', v_t0,'replied', true,'agent','agent.career_advisor'));
    IF (r->>'send')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [S17.% im fremden Thema]: %', i, r; END IF;
    r := core.fn_queue_package_prompt(jsonb_build_object('kind','t_scene_pkg','chat_id','111','agent','agent.finance',
           'card', '{"lines":[{"kind":"text","text":"Preis gestiegen"}]}'::jsonb, 'options', '[{"key":"o1","label":"Passt"}]'::jsonb));
    IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [S17.% sperrt Meldungen]: %', i, r; END IF;
    v_pkg := (r->>'prompt_id')::bigint;
    r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','notice', true));
    IF (r->>'prompt_id')::bigint IS DISTINCT FROM v_pkg THEN RAISE EXCEPTION 'FAIL [S17.% Meldung]: %', i, r; END IF;
    PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_pkg, 'message_id', 8003));
    PERFORM core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:o1', v_pkg), 'chat_id','111','chat_type','private'));
    r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', clock_timestamp(),'replied', false,'agent',''));
    IF (r->>'send')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [S17.% platzt nach fremdem Tipp herein]: %', i, r; END IF;
    r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:o1', v_card), 'chat_id','111','chat_type','private'));
    IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [S17.% Pruefpunkt tot]: %', i, r; END IF;
  END LOOP;
  RAISE NOTICE 'PASS [S17 ganzes Gespraech in Pause]';

  -- [Pause] auf der Uebersicht: die uebrigen Punkte halten keine Meldung auf und kommen erst mit "weiter"
  FOR i IN 1..2 LOOP
    DELETE FROM agent.chat_prompts;
    INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, batch_id, ord, card, options, message_id, sent_at, created_at, payload)
    VALUES ('111','erika','agent.finance_advisor','t_scene_stack',CASE WHEN i = 1 THEN 'open' ELSE 'queued' END,'00000000-0000-4000-8000-000000000002',0,'{"lines":[{"kind":"text","text":"Uebersicht"}]}',
            '[{"key":"pause","label":"Pause"}]', 8101, v_t0 - interval '1 minute', v_t0 - interval '1 minute',
            '{"role":"overview"}'::jsonb || CASE WHEN i = 1 THEN '{}'::jsonb ELSE '{"parked_at":"x"}'::jsonb END) RETURNING id INTO v_card;
    INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, batch_id, ord, card, options, created_at)
    VALUES ('111','erika','agent.finance_advisor','t_scene_stack','queued','00000000-0000-4000-8000-000000000002',1,'{"lines":[{"kind":"text","text":"Punkt"}]}',
            '[{"key":"o1","label":"Klar"}]', v_t0 - interval '1 minute') RETURNING id INTO v_wait;
    r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:pause', v_card), 'chat_id','111','chat_type','private'));
    IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'SETUP FAIL [S18]: %', r; END IF;
    IF core.fn_queue_package_prompt(jsonb_build_object('kind','t_scene_pkg','chat_id','111','agent','agent.finance',
         'card', '{"lines":[{"kind":"text","text":"Preis gestiegen"}]}'::jsonb, 'options', '[{"key":"o1","label":"Passt"}]'::jsonb))->>'reason' = 'busy' THEN
      RAISE EXCEPTION 'FAIL [S18.% pausierte Pruefung sperrt Meldungen]', i; END IF;
    DELETE FROM agent.chat_prompts WHERE kind = 't_scene_pkg';
    r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', clock_timestamp(),'replied', true,'agent','agent.finance_advisor'));
    IF (r->>'send')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [S18.% Punkt unter einer anderen Antwort]: %', i, r; END IF;
    r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', clock_timestamp(),'replied', false,'agent','agent.finance_advisor'));
    IF (r->>'prompt_id')::bigint IS DISTINCT FROM v_wait THEN RAISE EXCEPTION 'FAIL [S18.% Punkt kommt nicht wieder]: %', i, r; END IF;
  END LOOP;
  RAISE NOTICE 'PASS [S18 Pause der Schlusspruefung]';

  -- nie angekommen: nicht unter eine Rueckfrage; ein abgelehntes Wiederholen nimmt der alten Nachricht nicht die Knoepfe (own)
  DELETE FROM agent.chat_prompts;
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options, created_at)
  VALUES ('111','erika','agent.finance_advisor','t_scene_plan','open','{"lines":[{"kind":"text","text":"Plan-Karte"}]}','[{"key":"o1","label":"Gilt so"}]', v_t0 - interval '1 hour') RETURNING id INTO v_card;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', v_t0,'replied', true,'agent','agent.finance_advisor'));
  IF (r->>'send')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [S19 unter der Rueckfrage]: %', r; END IF;
  UPDATE agent.chat_prompts SET message_id = 8201, sent_at = v_t0 - interval '1 minute' WHERE id = v_card;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', v_t0,'replied', false,'agent','agent.finance_advisor'));
  IF r->'stale'->0->>'own' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'FAIL [S19 eigene alte Nachricht nicht erkennbar]: %', r; END IF;
  RAISE NOTICE 'PASS [S19 Rueckfrage und abgelehntes Wiederholen]';

  -- nur was der Bot neu zeigen kann, gilt fuer den Berater als wartende Karte; eine Rueckfrage mit Antwort-Knoepfen und ein Hinweis nicht
  DELETE FROM agent.chat_prompts;
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options, message_id, sent_at)
  VALUES ('111','erika','agent.finance_advisor','choice','open','{"lines":[]}','[{"key":"o1","label":"Ja"}]', 8301, v_t0) RETURNING id INTO v_card;
  IF core.fn_chat_prompt_waiting('111','agent.finance_advisor') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [S20 Rueckfrage gilt als wartende Karte]'; END IF;
  UPDATE agent.chat_prompts SET kind = 'hint' WHERE id = v_card;
  IF core.fn_chat_prompt_waiting('111','agent.finance_advisor') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [S20 Hinweis gilt als wartende Karte]'; END IF;
  UPDATE agent.chat_prompts SET kind = 't_scene_plan' WHERE id = v_card;
  IF core.fn_chat_prompt_waiting('111','agent.finance_advisor') IS DISTINCT FROM v_card THEN RAISE EXCEPTION 'FAIL [S20 offene Karte fehlt]'; END IF;
  RAISE NOTICE 'PASS [S20 wartende Karte]';

  -- ein Hinweis weckt nicht das pausierte Plan-Gespraech: es hielte sonst Meldungen auf und platzte ins andere Thema
  UPDATE agent.chat_prompts SET status = 'queued', payload = '{"parked_at":"x"}' WHERE id = v_card;
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options, message_id, sent_at, payload)
  VALUES ('111','erika','agent.finance_advisor','hint','queued','{"lines":[]}','[{"key":"o1","label":"Klar"}]', 8302, v_t0, '{"parked_at":"x"}') RETURNING id INTO v_wait;
  PERFORM core.fn_chat_prompt_resume(v_wait);
  IF (SELECT payload ? 'parked_at' FROM agent.chat_prompts WHERE id = v_wait)
     OR NOT (SELECT payload ? 'parked_at' FROM agent.chat_prompts WHERE id = v_card) THEN RAISE EXCEPTION 'FAIL [S21 Hinweis weckt den Plan]'; END IF;
  PERFORM core.fn_chat_prompt_resume(v_card);
  IF (SELECT payload ? 'parked_at' FROM agent.chat_prompts WHERE id = v_card) THEN RAISE EXCEPTION 'FAIL [S21 Plan bleibt in Pause]'; END IF;
  RAISE NOTICE 'PASS [S21 Hinweis bleibt fuer sich]';

  -- geholt, dann kommt eine andere Antwort dazwischen, bevor Telegram bestaetigt: die neue Nachricht wird trotzdem gemerkt
  DELETE FROM agent.chat_prompts WHERE id = v_wait;
  IF NOT core.fn_chat_prompt_recall('111','agent.finance_advisor') THEN RAISE EXCEPTION 'SETUP FAIL [S22]'; END IF;
  PERFORM core.fn_chat_prompt_pause(v_card);
  r := core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_card, 'message_id', 8303));
  IF (SELECT message_id FROM agent.chat_prompts WHERE id = v_card) IS DISTINCT FROM 8303 THEN RAISE EXCEPTION 'FAIL [S22 neue Nachricht nicht gemerkt]: %', r; END IF;
  RAISE NOTICE 'PASS [S22 spaet bestaetigt]';

  -- Szene Preis-Karte um 10, andere Frage um 10:05: nur die Antwort; die Karte verliert ihre Knoepfe nicht, zieht keine kurze Antwort an
  -- sich und haelt die Vorschlaege nicht zurueck, die sie zeigt. Nach zwei weiteren Antworten und einer neuen Berater-Karte sind beide tippbar.
  DELETE FROM agent.chat_prompts;
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options, message_id, sent_at, created_at, payload)
  VALUES ('111','erika','agent.finance','t_scene_pkg','open','{"lines":[{"kind":"text","text":"Preis gestiegen"}]}','[{"key":"o1","label":"Passt"}]',
          8401, clock_timestamp() - interval '5 minutes', clock_timestamp() - interval '5 minutes', '{"items":[{"id":1}]}') RETURNING id INTO v_pkg;
  IF jsonb_array_length(core.fn_chat_prompt_items('111', 't_scene_pkg')) <> 1 THEN RAISE EXCEPTION 'SETUP FAIL [S23]'; END IF;
  FOR i IN 1..3 LOOP
    r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', clock_timestamp(),'replied', true,'agent', CASE WHEN i = 2 THEN '' ELSE 'agent.career_advisor' END));
    IF (r->>'send')::boolean IS NOT FALSE OR r->'stale_message_ids' <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [S23.% Karte verliert ihre Knoepfe]: %', i, r; END IF;
  END LOOP;
  IF core.fn_open_chat_prompt('111') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [S23 zieht Antworten an sich]'; END IF;
  IF jsonb_array_length(core.fn_chat_prompt_items('111', 't_scene_pkg')) <> 0 THEN RAISE EXCEPTION 'FAIL [S23 haelt Vorschlaege zurueck]'; END IF;
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options, created_at)
  VALUES ('111','erika','agent.career_advisor','t_scene_plan','queued','{"lines":[{"kind":"text","text":"Karriere"}]}','[{"key":"o1","label":"Gilt so"}]', clock_timestamp()) RETURNING id INTO v_card;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', clock_timestamp() - interval '1 second','replied', true,'agent','agent.career_advisor'));
  IF (r->>'prompt_id')::bigint IS DISTINCT FROM v_card THEN RAISE EXCEPTION 'FAIL [S23 Berater-Karte]: %', r; END IF;
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_card, 'message_id', 8402));
  FOREACH v_wait IN ARRAY ARRAY[v_pkg, v_card] LOOP
    r := core.fn_dispatch_callback(jsonb_build_object('data', format('q:%s:o1', v_wait), 'chat_id','111','chat_type','private'));
    IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [S23 Karte tot]: %', r; END IF;
  END LOOP;
  RAISE NOTICE 'PASS [S23 gezeigte Meldung bleibt tippbar]';

  -- Szene Plan-Karte offen, Preis-Meldung faellig: heute nicht, am naechsten Tag kommt sie als eigene Nachricht; weder eine Antwort noch
  -- ein Tipp bringt sie, und der Zeitplan bringt keine Plan-Karte
  DELETE FROM agent.chat_prompts;
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options, message_id, sent_at, created_at)
  VALUES ('111','erika','agent.finance_advisor','t_scene_plan','open','{"lines":[{"kind":"text","text":"Plan-Karte"}]}','[{"key":"o1","label":"Gilt so"}]',
          8501, clock_timestamp(), clock_timestamp()) RETURNING id INTO v_card;
  r := core.fn_queue_package_prompt('{"kind":"t_scene_pkg","chat_id":"111","agent":"agent.finance","options":[{"key":"o1","label":"Passt"}]}');
  IF r->>'reason' IS DISTINCT FROM 'busy' THEN RAISE EXCEPTION 'FAIL [S24 frische Plan-Karte]: %', r; END IF;
  UPDATE agent.chat_prompts SET sent_at = now() - interval '1 day' WHERE id = v_card;
  r := core.fn_queue_package_prompt('{"kind":"t_scene_pkg","chat_id":"111","agent":"agent.finance","options":[{"key":"o1","label":"Passt"}],"payload":{"subject":"a"}}');
  v_pkg := (r->>'prompt_id')::bigint;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111'));
  IF (r->>'send')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [S24 Meldung nach einem Tipp]: %', r; END IF;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','notice', true));
  IF v_pkg IS NULL OR (r->>'prompt_id')::bigint IS DISTINCT FROM v_pkg THEN RAISE EXCEPTION 'FAIL [S24 naechster Tag]: %', r; END IF;
  PERFORM core.fn_chat_prompt_sent(jsonb_build_object('prompt_id', v_pkg, 'message_id', 8502));
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','notice', true));
  IF (r->>'send')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [S24 Zeitplan bringt anderes mit]: %', r; END IF;
  -- eine neue Meldung zur selben Sache loest die alte ab, eine zu einer anderen nicht
  UPDATE agent.chat_prompts SET sent_at = now() - interval '1 day' WHERE id = v_pkg;
  PERFORM core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','run_started_at', clock_timestamp(),'replied', true,'agent','agent.finance'));
  PERFORM core.fn_queue_package_prompt('{"kind":"t_scene_pkg","chat_id":"111","agent":"agent.finance","options":[],"payload":{"subject":"b"}}');
  IF (SELECT status FROM agent.chat_prompts WHERE id = v_pkg) <> 'queued' THEN RAISE EXCEPTION 'FAIL [S24 andere Sache loest ab]'; END IF;
  DELETE FROM agent.chat_prompts WHERE payload->>'subject' = 'b';
  PERFORM core.fn_queue_package_prompt('{"kind":"t_scene_pkg","chat_id":"111","agent":"agent.finance","options":[],"payload":{"subject":"a"}}');
  IF (SELECT status FROM agent.chat_prompts WHERE id = v_pkg) <> 'superseded' THEN RAISE EXCEPTION 'FAIL [S24 selbe Sache doppelt tippbar]'; END IF;

  -- Szene Lauf endet vor dem Senden: die wartende Liste kommt unter keine spaetere Antwort und sperrt andere Meldungen nicht
  DELETE FROM agent.chat_prompts;
  r := core.fn_queue_package_prompt('{"kind":"t_scene_pkg","chat_id":"111","agent":"agent.finance","options":[],"in_run":true}');
  v_card := (r->>'prompt_id')::bigint;
  r := core.fn_queue_package_prompt('{"kind":"t_scene_pkg","chat_id":"111","agent":"agent.finance","options":[]}');
  IF r->>'reason' IS DISTINCT FROM 'busy' THEN RAISE EXCEPTION 'FAIL [S25 frisch: der Lauf kann sie noch senden]: %', r; END IF;
  UPDATE agent.chat_prompts SET created_at = now() - interval '1 day' WHERE id = v_card;
  r := core.fn_queue_package_prompt('{"kind":"t_scene_pkg","chat_id":"111","agent":"agent.finance","options":[],"payload":{"subject":"c"}}');
  IF (r->>'ok')::boolean IS NOT TRUE OR NOT (SELECT payload ? 'parked_at' FROM agent.chat_prompts WHERE id = v_card) THEN
    RAISE EXCEPTION 'FAIL [S25 Chat bleibt fuer immer gesperrt]: %', r; END IF;
  -- nur ein stuendlicher Lauf ohne eigene Meldung dazwischen: er raeumt die Liste auf, der naechste Lauf kann seine Frage stellen
  DELETE FROM agent.chat_prompts;
  r := core.fn_queue_package_prompt('{"kind":"t_scene_pkg","chat_id":"111","agent":"agent.finance","options":[],"in_run":true}');
  v_card := (r->>'prompt_id')::bigint;
  UPDATE agent.chat_prompts SET created_at = now() - interval '1 day' WHERE id = v_card;
  PERFORM core.fn_queue_package_prompt('{"kind":"t_scene_hour","chat_id":"111","agent":"agent.finance","options":[],"drop_lost":true}');
  IF NOT (SELECT payload ? 'parked_at' AND status = 'queued' FROM agent.chat_prompts WHERE id = v_card) THEN RAISE EXCEPTION 'FAIL [S25 niemand raeumt auf]'; END IF;
  r := core.fn_queue_package_prompt('{"kind":"t_scene_pkg","chat_id":"111","agent":"agent.finance","options":[],"resume":true}');
  IF (r->>'prompt_id')::bigint IS DISTINCT FROM v_card THEN RAISE EXCEPTION 'FAIL [S25 geparkte Zeile nicht nachgeholt]: %', r; END IF;
  -- eine fremde Meldung, deren Senden scheiterte (offen, nie bestaetigt), draengt sich nicht vor die neue
  DELETE FROM agent.chat_prompts;
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options, created_at)
  VALUES ('111','erika','agent.finance','t_scene_hour','open','{"lines":[{"kind":"text","text":"alt"}]}','[]', now() - interval '1 day') RETURNING id INTO v_card;
  r := core.fn_queue_package_prompt('{"kind":"t_scene_pkg","chat_id":"111","agent":"agent.finance","card":{"lines":[{"kind":"text","text":"neu"}]},"options":[]}');
  v_pkg := (r->>'prompt_id')::bigint;
  r := core.fn_next_chat_prompt(jsonb_build_object('chat_id','111','notice', true));
  IF v_pkg IS NULL OR (r->>'prompt_id')::bigint IS DISTINCT FROM v_pkg THEN RAISE EXCEPTION 'FAIL [S25 gescheiterte Meldung draengt sich vor]: %', r; END IF;
  r := core.fn_queue_package_prompt('{"kind":"t_scene_pkg","chat_id":"111","agent":"agent.finance","options":[],"in_run":true}');
  v_card := (SELECT max(id) FROM agent.chat_prompts);
  -- der Plan-Knopf der Karte Plan-Luecken bleibt beim Rendern stehen, ein unbekannter Weg nicht
  UPDATE agent.chat_prompts SET card = '{"lines":[{"kind":"text","text":"x"}],"extra_buttons":[{"label_key":"core.list.show_text","data":"plan:t_scene"},{"label_key":"core.list.show_text","data":"plan:t_scene:x"}]}' WHERE id = v_card;
  r := core.fn_render_prompt(v_card);
  IF (SELECT array_agg(b->>'data') FROM jsonb_array_elements(r->'buttons') w, jsonb_array_elements(w) b) IS DISTINCT FROM ARRAY['plan:t_scene'] THEN
    RAISE EXCEPTION 'FAIL [S25 Plan-Knopf]: %', r->'buttons'; END IF;
  RAISE NOTICE 'PASS [S24-S25 Meldung nur ueber ihren Zeitplan]';
END $$;

ROLLBACK;
