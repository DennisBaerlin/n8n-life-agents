-- tests/db/estate/test_fn_open_items.sql
-- estate.fn_open_items ueber core.fn_open_items: faellige Fall-Aufgaben stehen beim Empfaenger des Falls als offen, Rot ab ueberfaellig
-- oder kritisch, und verschwinden mit dem Abhaken. Erfundene Persona. BEGIN..ROLLBACK.
BEGIN;
DELETE FROM agent.chat_prompts;
DELETE FROM estate.cases;
INSERT INTO core.package_registry (package, status) VALUES ('core', 'active'), ('estate', 'active') ON CONFLICT (package) DO UPDATE SET status = 'active';
UPDATE core.package_registry SET status = 'inactive' WHERE package NOT IN ('core', 'estate');
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'oe', NULL, 'lazy', 'x', jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','erika','first_name','Erika','last_name','Muster','role','owner','birth_date','1980-05-20','telegram_user_id',111,'language','de'),
    jsonb_build_object('person_id','hans','first_name','Hans','last_name','Muster','role','partner','birth_date','1980-05-20','telegram_user_id',222,'language','de')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.callback_handlers (prefix, handler_fn, package, member_permeable, app_allowed) VALUES ('open', 'core.fn_handle_open_cb', 'core', TRUE, TRUE)
ON CONFLICT (prefix) DO UPDATE SET handler_fn = excluded.handler_fn, member_permeable = TRUE, app_allowed = TRUE;
INSERT INTO core.ui_texts (key, lang, text, package) VALUES
  ('estate.dialog.case_tasks_title','de','Faellig ({count}):','estate'), ('estate.dialog.case_task_overdue','de','seit {date}','estate'),
  ('estate.dialog.case_task_due','de','am {date}','estate'), ('estate.dialog.case_tasks_more','de','Oben zuerst.','estate'),
  ('estate.dialog.btn_done','de','T:done','estate'), ('estate.dialog.btn_not_applicable','de','T:skip','estate')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;

DO $$
DECLARE v_case bigint; v_1 bigint; v_2 bigint; r jsonb;
BEGIN
  IF core.fn_open_items('hans') IS DISTINCT FROM '{"items": [], "failed": false}'::jsonb THEN RAISE EXCEPTION 'FAIL [ohne Fall]: %', core.fn_open_items('hans'); END IF;
  -- Vorsorgefall der Inhaberin, Kontakt ist der Partner: er bekommt die Fristen, sie nicht
  INSERT INTO estate.cases (case_type, subject_person_id, event_date, knowledge_date, bundesland, status, contact_person_id)
    VALUES ('incapacity', 'erika', '2024-01-15', '2024-01-15', 'bayern', 'open', 'hans') RETURNING id INTO v_case;
  INSERT INTO estate.case_tasks (case_id, title, phase, due_date, hardness) VALUES (v_case, 'Bank anrufen', 'immediate', current_date, 'recommended') RETURNING id INTO v_1;
  r := core.fn_open_items('hans');
  IF r->'items'->0->>'key' IS DISTINCT FROM 'case_tasks' OR r->'items'->0->>'state' IS DISTINCT FROM 'warn' OR (r->>'failed')::boolean
     OR r->'items'->0->'text'->>'value' IS DISTINCT FROM 'estate.open.case_task' THEN RAISE EXCEPTION 'FAIL [heute faellig]: %', r; END IF;
  IF jsonb_array_length(core.fn_open_items('erika')->'items') IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'FAIL [andere Person]'; END IF;
  INSERT INTO estate.case_tasks (case_id, title, phase, due_date, hardness) VALUES (v_case, 'Frist wahren', 'immediate', current_date - 1, 'critical') RETURNING id INTO v_2;
  r := core.fn_open_items('hans');
  IF r->'items'->0->>'state' IS DISTINCT FROM 'alert' OR r->'items'->0->'text'->>'value' IS DISTINCT FROM 'estate.open.case_tasks_urgent'
     OR r->'items'->0->'text'->'params'->>'n' IS DISTINCT FROM '2' THEN RAISE EXCEPTION 'FAIL [ueberfaellig]: %', r; END IF;
  -- Tipp: Wortlaut und Knoepfe des Fristen-Reminders, dringendste Aufgabe zuerst
  r := core.fn_dispatch_callback('{"data": "open:case_tasks", "chat_id": "222", "chat_type": "private"}')->'reply';
  IF r->>'text' NOT LIKE E'Faellig (2):\n‼️ Frist wahren (Erika Muster) — seit %\n• Bank anrufen (Erika Muster) — am %\n\nOben zuerst.'
     OR r->'buttons'->0->0->>'data' IS DISTINCT FROM 'est:done:' || v_2 OR r->'buttons'->1->0->>'data' IS DISTINCT FROM 'est:skip:' || v_2 THEN RAISE EXCEPTION 'FAIL [Tipp]: %', r; END IF;
  UPDATE estate.case_tasks SET status = 'done', done_at = now() WHERE id = v_1;
  r := core.fn_open_items('hans')->'items'->0;
  IF r->>'state' IS DISTINCT FROM 'alert' OR r->'text'->>'value' IS DISTINCT FROM 'estate.open.case_task_urgent' THEN RAISE EXCEPTION 'FAIL [eine dringende]: %', r; END IF;
  UPDATE estate.case_tasks SET status = 'done', done_at = now() WHERE id IN (v_1, v_2);
  IF jsonb_array_length(core.fn_open_items('hans')->'items') IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'FAIL [abgehakt]'; END IF;
  RAISE NOTICE 'PASS';
END $$;
ROLLBACK;
