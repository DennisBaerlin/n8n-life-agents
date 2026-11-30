-- tests/db/estate/test_fn_case_task_title.sql
-- estate.fn_case_task_title_parts / fn_case_task_title — Vorlagen-Aufgabe -> Katalog-Titel in der Sprache, sonst der
--   gespeicherte Schnappschuss; manuelle Aufgabe -> Schnappschuss; unbekannte Aufgabe -> NULL.
BEGIN;

DO $$
DECLARE v_r JSONB; v_case BIGINT; v_task BIGINT; v_key TEXT; v_manual BIGINT;
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family','fx',NULL,'lazy',E'## P', jsonb_build_object('facts', jsonb_build_object('persons',
    jsonb_build_array(
      jsonb_build_object('person_id','erika','first_name','Erika','last_name','M','role','owner','birth_date','1980-05-20','telegram_user_id',111,'language','de'),
      jsonb_build_object('person_id','hans','first_name','Hans','last_name','M','role','partner','birth_date','1979-02-02','telegram_user_id',222,'language','en')))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;

  v_r := estate.fn_create_case(jsonb_build_object('chat_id','111','case_type','death','subject_person_id','hans','event_date','2024-01-15','bundesland','bayern'));
  v_case := (v_r->>'case_id')::bigint;
  SELECT id, 'estate.task.' || template_key || '.title' INTO v_task, v_key
    FROM estate.case_tasks WHERE case_id = v_case AND template_key = 'order_death_certs';

  v_r := estate.fn_case_task_title_parts(v_task);
  IF v_r->>'title_key' IS DISTINCT FROM v_key OR v_r->>'title' IS NULL THEN RAISE EXCEPTION 'FAIL [parts Vorlage]: %', v_r; END IF;
  -- Rollen-Perspektive: der Cron agent.estate.cron_remind_case_tasks ruft die Bausteine unter estate_rw.
  SET LOCAL ROLE estate_rw;
  v_r := estate.fn_case_task_title_parts(v_task);
  RESET ROLE;
  IF v_r->>'title_key' IS DISTINCT FROM v_key THEN RAISE EXCEPTION 'FAIL [parts unter estate_rw]: %', v_r; END IF;

  -- Katalog kennt den Key -> Text in der Sprache; sonst der Schnappschuss.
  INSERT INTO core.ui_texts (key, lang, text, package) VALUES (v_key, 'en', 'EN title', 'estate')
  ON CONFLICT (key, lang) DO UPDATE SET text = EXCLUDED.text;
  IF estate.fn_case_task_title(v_task, 'en') <> 'EN title' THEN RAISE EXCEPTION 'FAIL [Titel en]: %', estate.fn_case_task_title(v_task, 'en'); END IF;
  DELETE FROM core.ui_texts WHERE key = v_key;
  IF estate.fn_case_task_title(v_task, 'en') IS DISTINCT FROM (SELECT title FROM estate.case_tasks WHERE id = v_task) THEN
    RAISE EXCEPTION 'FAIL [ohne Katalog -> Schnappschuss]: %', estate.fn_case_task_title(v_task, 'en'); END IF;

  -- Manuelle Aufgabe (ohne Vorlage) -> Schnappschuss, kein Key.
  UPDATE estate.case_tasks SET template_key = NULL, title = 'Eigene Aufgabe' WHERE id = v_task RETURNING id INTO v_manual;
  IF estate.fn_case_task_title_parts(v_manual) ? 'title_key' AND estate.fn_case_task_title_parts(v_manual)->>'title_key' IS NOT NULL
     OR estate.fn_case_task_title(v_manual, 'de') <> 'Eigene Aufgabe' THEN
    RAISE EXCEPTION 'FAIL [manuelle Aufgabe]: %', estate.fn_case_task_title_parts(v_manual); END IF;

  IF estate.fn_case_task_title(-1, 'de') IS NOT NULL OR estate.fn_case_task_title_parts(-1) IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [unbekannte Aufgabe]'; END IF;

  RAISE NOTICE 'PASS [fn_case_task_title: Vorlage/Katalog/Schnappschuss/manuell/unbekannt]';
END $$;

ROLLBACK;
