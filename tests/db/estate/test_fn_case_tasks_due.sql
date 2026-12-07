-- tests/db/estate/test_fn_case_tasks_due.sql
-- estate.fn_case_tasks_due(p_date): welche Fall-Aufgaben der Fristen-Reminder nennt. Faellig = offene Aufgabe eines
-- offenen Falls mit Frist bis p_date + 3 Tage (auch ueberfaellig); erledigte, fristlose, spaetere und Aufgaben eines
-- abgesagten Falls fehlen. Werte erfunden. BEGIN..ROLLBACK -> kein Residual-State.
BEGIN;

DO $$
DECLARE
  v_open BIGINT; v_gone BIGINT;
  v_ids  TEXT;
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family','fx',NULL,'lazy',E'## P', jsonb_build_object('facts', jsonb_build_object('persons',
    jsonb_build_array(
      jsonb_build_object('person_id','mia','first_name','Mia','last_name','Test','role','owner','birth_date','1980-05-20','telegram_user_id',111),
      jsonb_build_object('person_id','ole','first_name','Ole','last_name','Test','role','partner','birth_date','1979-02-02','telegram_user_id',222)))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;

  INSERT INTO estate.cases (case_type, subject_person_id, event_date, knowledge_date, bundesland)
  VALUES ('incapacity', 'mia', CURRENT_DATE - 5, CURRENT_DATE - 5, 'berlin') RETURNING id INTO v_open;
  INSERT INTO estate.cases (case_type, subject_person_id, event_date, knowledge_date, bundesland, status, closed_at)
  VALUES ('incapacity', 'ole', CURRENT_DATE - 5, CURRENT_DATE - 5, 'berlin', 'cancelled', now()) RETURNING id INTO v_gone;

  INSERT INTO estate.case_tasks (case_id, title, phase, due_date, status, hardness, done_at) VALUES
    (v_open, 'D1 ueberfaellig',     'immediate', CURRENT_DATE - 2, 'open', 'critical', NULL),
    (v_open, 'D2 heute',            'immediate', CURRENT_DATE,     'open', 'recommended', NULL),
    (v_open, 'D3 in drei Tagen',    'immediate', CURRENT_DATE + 3, 'open', 'optional', NULL),
    (v_open, 'X1 in vier Tagen',    'immediate', CURRENT_DATE + 4, 'open', 'recommended', NULL),
    (v_open, 'X2 ohne Frist',       'immediate', NULL,             'open', 'recommended', NULL),
    (v_open, 'X3 erledigt',         'immediate', CURRENT_DATE,     'done', 'recommended', now()),
    (v_gone, 'X4 Fall abgesagt',    'immediate', CURRENT_DATE,     'open', 'critical', NULL);

  SELECT string_agg(left(d.title, 2), ',' ORDER BY d.title) INTO v_ids
  FROM estate.fn_case_tasks_due(CURRENT_DATE) d WHERE d.case_id IN (v_open, v_gone);
  IF v_ids IS DISTINCT FROM 'D1,D2,D3' THEN
    RAISE EXCEPTION 'FAIL fn_case_tasks_due [Auswahl]: got % want D1,D2,D3', v_ids;
  END IF;
  RAISE NOTICE 'PASS fn_case_tasks_due [ueberfaellig, heute, +3 Tage; nicht: +4, ohne Frist, erledigt, abgesagter Fall]';

  -- Felder, die der Reminder braucht: Person des Falls, Frist, Haerte
  IF NOT EXISTS (SELECT 1 FROM estate.fn_case_tasks_due(CURRENT_DATE) d
                 WHERE d.title = 'D1 ueberfaellig' AND d.subject_person_id = 'mia'
                   AND d.due_date = CURRENT_DATE - 2 AND d.hardness = 'critical' AND d.case_id = v_open) THEN
    RAISE EXCEPTION 'FAIL fn_case_tasks_due [Felder]';
  END IF;
  RAISE NOTICE 'PASS fn_case_tasks_due [Felder]';

  -- Stichtag verschiebt das Fenster; ohne Argument gilt heute
  IF (SELECT count(*) FROM estate.fn_case_tasks_due(CURRENT_DATE + 1) d WHERE d.case_id = v_open) <> 4
     OR (SELECT count(*) FROM estate.fn_case_tasks_due(CURRENT_DATE - 6) d WHERE d.case_id = v_open) <> 0
     OR (SELECT count(*) FROM estate.fn_case_tasks_due() d WHERE d.case_id = v_open) <> 3 THEN
    RAISE EXCEPTION 'FAIL fn_case_tasks_due [Stichtag]';
  END IF;
  RAISE NOTICE 'PASS fn_case_tasks_due [Stichtag, Standard heute]';

  -- Rollen-Perspektive: der Fristen-Reminder liest die Auswahl unter estate_rw
  SET LOCAL ROLE estate_rw;
  IF (SELECT count(*) FROM estate.fn_case_tasks_due() d WHERE d.case_id = v_open) <> 3 THEN
    RAISE EXCEPTION 'FAIL fn_case_tasks_due [estate_rw]';
  END IF;
  RESET ROLE;
  RAISE NOTICE 'PASS fn_case_tasks_due [unter estate_rw lesbar]';
END $$;

ROLLBACK;
