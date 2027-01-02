-- tests/db/finance/test_fn_notice_ask.sql
-- Bausteine der Morgen-Fragen mit Merker-Zeile (fn_notice_items, _prompt, _ask, _due, _next_count, _follow): je Meldung eine lebende Frage, jeder Zaehlerstand
-- einmal gemeldet, zwei Arten mit derselben Nummer kommen sich nicht in die Quere. Werte erfunden.
BEGIN;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'na', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__na_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7631,'language','de','as_of','2026-10-23')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply) VALUES ('price_up', 'finance.fn_prompt_answer_price_up', 'finance', 'supersede'),
  ('debit_day', 'finance.fn_prompt_answer_debit_day', 'finance', 'supersede') ON CONFLICT (kind) DO NOTHING;
DO $$
DECLARE
  q agent.chat_prompts%ROWTYPE; r jsonb; f text;
  card CONSTANT jsonb := '{"card": {"lines": [{"kind": "text", "key": "finance.debit_day.ask"}]}, "options": [{"key": "take", "label_key": "finance.debit_day.btn_take"}]}';
BEGIN
  INSERT INTO agent.persons (person_id, full_name, role) VALUES ('__na_o__', 'Olli Muster', 'owner') ON CONFLICT (person_id) DO NOTHING;
  DELETE FROM agent.chat_prompts WHERE chat_id = '7631';

  -- (1) nur die Meldungen der Person, in der gelieferten Reihenfolge
  IF (SELECT array_agg(e->>'n') FROM finance.fn_notice_items('[{"n": "c", "recipient_person_id": "a"}, {"n": "x", "recipient_person_id": "b"}, {"n": "b", "recipient_person_id": "a"}]', 'a') e)
     IS DISTINCT FROM ARRAY['c', 'b'] OR EXISTS (SELECT 1 FROM finance.fn_notice_items('[]', 'a')) THEN RAISE EXCEPTION 'FAIL [1 Auswahl]'; END IF;

  -- (2) Frage anlegen: vorbereitet, mit Meldung und Protokoll-Name; gefunden wird sie nur unter ihrer Art, Nummer und ihrem Chat
  PERFORM finance.fn_notice_ask('7631', 'debit_day', 990001, '{"name": "Sportverein"}', card, 'debit day question: Sportverein');
  SELECT * INTO q FROM agent.chat_prompts WHERE chat_id = '7631';
  IF q.kind <> 'debit_day' OR q.status <> 'queued' OR q.agent <> 'agent.finance' OR q.card->'lines' IS DISTINCT FROM card->'card'->'lines' OR q.options IS DISTINCT FROM card->'options'
     OR NOT q.payload @> '{"notice_id": 990001, "subject": "990001", "item": {"name": "Sportverein"}, "label": "debit day question: Sportverein"}'::jsonb THEN RAISE EXCEPTION 'FAIL [2 Frage]: %', to_jsonb(q); END IF;
  IF finance.fn_notice_prompt('7631', 'debit_day', 990001) IS DISTINCT FROM q.id OR finance.fn_notice_prompt('7631', 'price_up', 990001) IS NOT NULL
     OR finance.fn_notice_prompt('7631', 'debit_day', 990002) IS NOT NULL OR finance.fn_notice_prompt('7632', 'debit_day', 990001) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [2 finden]'; END IF;

  -- (3) dran ist nur, was eine lebende Frage hat; derselbe Zaehlerstand kein zweites Mal, der naechste wieder
  IF finance.fn_notice_next_count('debit_day', 990001, 1) <> 1 THEN RAISE EXCEPTION 'FAIL [3 nie gemeldet]'; END IF;
  r := finance.fn_notice_due('7631', 'debit_day', '[{"id": 990002, "ask_count": 1}, {"id": 990001, "ask_count": 1}]');
  IF r IS DISTINCT FROM '[{"key": "debit_day:990001", "latches": [{"source": "finance:debit_day", "key": "990001:1"}]}]'::jsonb THEN RAISE EXCEPTION 'FAIL [3 dran]: %', r; END IF;
  IF finance.fn_notice_due('7631', 'debit_day', '[{"id": 990001, "ask_count": 1}]') <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [3 zweimal]'; END IF;
  PERFORM core.fn_morning_done(jsonb_build_object('latches', r->0->'latches', 'sent', true));
  IF finance.fn_notice_due('7631', 'debit_day', NULL) <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [3 leer]'; END IF;
  IF jsonb_array_length(finance.fn_notice_due('7631', 'debit_day', '[{"id": 990001, "ask_count": 2}]')) <> 1 THEN RAISE EXCEPTION 'FAIL [3 Nachfrage]'; END IF;

  -- (4) eine geschlossene Frage ist nicht mehr dran
  UPDATE agent.chat_prompts SET status = 'superseded', decided_at = now() WHERE id = q.id;
  IF finance.fn_notice_due('7631', 'debit_day', '[{"id": 990001, "ask_count": 3}]') <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [4 geschlossen]'; END IF;

  -- (4b) Folgefrage aus einer Antwort: gleiche Art, gleicher Chat, gleiche Meldung; die Marken der getippten Frage erbt sie nicht
  PERFORM finance.fn_notice_follow(jsonb_build_object('chat_id', '7631', 'prompt', to_jsonb(q)), card || '{"options": [{"key": "keep", "label_key": "finance.debit_day.btn_keep"}]}',
                                   q.payload || '{"parked_at": "x", "photo": "true", "text_shown_at": "x", "view": "calc"}');
  IF NOT EXISTS (SELECT 1 FROM agent.chat_prompts c WHERE c.chat_id = '7631' AND c.status = 'queued' AND c.kind = 'debit_day' AND c.person_id IS NOT DISTINCT FROM q.person_id AND c.options->0->>'key' = 'keep'
                   AND c.payload @> jsonb_build_object('notice_id', 990001, 'view', 'calc', 'asked_from', q.id::text, 'recall_due', true) AND NOT c.payload ?| ARRAY['prepared', 'parked_at', 'photo', 'text_shown_at']) THEN
    RAISE EXCEPTION 'FAIL [4b Folgefrage]: %', (SELECT jsonb_agg(to_jsonb(c)) FROM agent.chat_prompts c WHERE c.chat_id = '7631'); END IF;

  -- (5) keine der fns ist fuer alle ausfuehrbar
  FOREACH f IN ARRAY ARRAY['fn_notice_items(jsonb, text)', 'fn_notice_prompt(text, text, int)', 'fn_notice_ask(text, text, int, jsonb, jsonb, text)', 'fn_notice_due(text, text, jsonb)',
                           'fn_notice_next_count(text, int, int)', 'fn_notice_follow(jsonb, jsonb, jsonb)'] LOOP
    IF has_function_privilege('public', 'finance.' || f, 'EXECUTE') THEN RAISE EXCEPTION 'FAIL [5 Rechte]: %', f; END IF;
  END LOOP;
  RAISE NOTICE 'PASS fn_notice_* [Auswahl, Frage, dran, Zaehler, geschlossen, Folgefrage, Rechte]';
END $$;
ROLLBACK;
