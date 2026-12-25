-- tests/db/estate/test_prop_case_tasks_write_vs_reminder.sql
-- Eigenschafts-Test der Aufgaben-Schreiber eines Ereignisfalls gegen die lesende Seite (Erinnerung, Titel, Fall-Status).
--   A1 fn_create_case_task: die Phase zaehlt genau eine offene Aufgabe mehr, die Erinnerung nennt sie genau dann, wenn
--      sie faellig oder bald faellig ist, der Titel liest sich wie angelegt, ein Reconcile fasst sie nicht an
--   A2 fn_set_case_task: je Aufgabe und Status passen offene Zahl, Erinnerung, Fall-Status und Rueckgabe zusammen
--      und der Status ueberlebt einen Reconcile
--   A3 fn_note_case_contact: dieselben Aufgaben werden erinnert, nur der Empfaenger wechselt, und nur zum Fragenden; der Hinweis
--      steht genau dann in der Antwort, wenn er wechselt
-- Faelligkeiten liegen weit genug neben der Vorlauf-Grenze der Erinnerung. Jeder Durchlauf im eigenen Savepoint.
BEGIN;

-- Praedikat der Erinnerung (estate.fn_case_tasks_due)
CREATE FUNCTION pg_temp.due_ids(p_case bigint) RETURNS bigint[] LANGUAGE sql AS $f$
  SELECT COALESCE(array_agg(ct.id ORDER BY ct.id), '{}')
  FROM estate.case_tasks ct JOIN estate.cases c ON c.id = ct.case_id AND c.status = 'open'
  WHERE ct.case_id = p_case AND ct.status = 'open' AND ct.due_date IS NOT NULL AND ct.due_date <= CURRENT_DATE + 3;
$f$;
CREATE FUNCTION pg_temp.open_by_phase(p_case bigint, p_phase text) RETURNS int LANGUAGE sql AS $f$
  SELECT count(*)::int FROM estate.case_tasks WHERE case_id = p_case AND phase = p_phase AND status = 'open';
$f$;
CREATE FUNCTION pg_temp.task_sig(p_task bigint) RETURNS text LANGUAGE sql AS $f$
  SELECT concat_ws('|', status, status_source, due_date, title, phase, done_at IS NOT NULL) FROM estate.case_tasks WHERE id = p_task;
$f$;

DO $$
DECLARE
  v_r JSONB; v_case BIGINT; v_task BIGINT; v_before INT; v_due DATE; v_due_new DATE; v_phase TEXT; v_k INT;
  v_ids BIGINT[]; v_sig TEXT; v_status TEXT; v_open INT; v_t RECORD; v_cnt_a1 INT := 0; v_cnt_a2 INT := 0;
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family','fx',NULL,'lazy',E'## P', jsonb_build_object('facts', jsonb_build_object('persons',
    jsonb_build_array(
      jsonb_build_object('person_id','mia','first_name','Mia','last_name','Test','role','owner','birth_date','1980-05-20','telegram_user_id',111),
      jsonb_build_object('person_id','ole','first_name','Ole','last_name','Test','role','partner','birth_date','1979-02-02','telegram_user_id',222)))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;

  v_r := estate.fn_create_case(jsonb_build_object('chat_id','111','case_type','death','subject_person_id','ole',
    'event_date',(core.fn_today() - 2)::text,'bundesland','bayern'));
  IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL setup: %', v_r; END IF;
  v_case := (v_r->>'case_id')::bigint;

  -- A1: Phasen x Faelligkeiten (NULL = ohne Datum)
  FOREACH v_phase IN ARRAY ARRAY['immediate','first_week','first_month','later'] LOOP
    FOREACH v_k IN ARRAY ARRAY[NULL, -5, -1, 1, 6, 20]::int[] LOOP
      BEGIN
        v_before := pg_temp.open_by_phase(v_case, v_phase);
        v_ids := pg_temp.due_ids(v_case);
        v_due := core.fn_today() + v_k;
        v_r := estate.fn_create_case_task(jsonb_build_object('chat_id','111','case_id',v_case,
          'title','Probe-Schritt ' || v_phase,'phase',v_phase,'due_date',v_due::text));
        IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL A1 [% %]: %', v_phase, v_k, v_r; END IF;
        v_task := (v_r->>'case_task_id')::bigint;
        IF (v_r->>'due_date')::date IS DISTINCT FROM v_due
           OR v_due IS DISTINCT FROM (SELECT due_date FROM estate.case_tasks WHERE id = v_task) THEN
          RAISE EXCEPTION 'FAIL A1 [% %]: Rueckgabe-Datum % passt nicht zur Zeile', v_phase, v_k, v_r->>'due_date'; END IF;
        IF pg_temp.open_by_phase(v_case, v_phase) <> v_before + 1 THEN
          RAISE EXCEPTION 'FAIL A1 [% %]: Phase zaehlt % statt %', v_phase, v_k, pg_temp.open_by_phase(v_case, v_phase), v_before + 1; END IF;
        IF (v_task = ANY (pg_temp.due_ids(v_case))) IS DISTINCT FROM COALESCE(v_k <= 3, false)
           OR array_remove(pg_temp.due_ids(v_case), v_task) IS DISTINCT FROM v_ids THEN
          RAISE EXCEPTION 'FAIL A1 [% %]: Erinnerung % (vorher %)', v_phase, v_k, pg_temp.due_ids(v_case), v_ids; END IF;
        IF estate.fn_case_task_title(v_task, 'de') IS DISTINCT FROM 'Probe-Schritt ' || v_phase THEN
          RAISE EXCEPTION 'FAIL A1 [% %]: Titel %', v_phase, v_k, estate.fn_case_task_title(v_task, 'de'); END IF;
        v_sig := pg_temp.task_sig(v_task);
        PERFORM estate.fn_instantiate_case_tasks(v_case);
        IF pg_temp.task_sig(v_task) IS DISTINCT FROM v_sig THEN
          RAISE EXCEPTION 'FAIL A1 [% %]: Reconcile aenderte % -> %', v_phase, v_k, v_sig, pg_temp.task_sig(v_task); END IF;
        v_cnt_a1 := v_cnt_a1 + 1;
        RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
      EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
      END;
    END LOOP;
  END LOOP;

  -- A1: relative Angabe rechnet die DB, die Zeile traegt denselben Tag
  v_r := estate.fn_create_case_task(jsonb_build_object('chat_id','111','case_id',v_case,'title','Relativ','due_date','in 1 days'));
  IF NOT (v_r->>'ok')::boolean OR (v_r->>'due_date')::date <> core.fn_today() + 1
     OR (SELECT due_date FROM estate.case_tasks WHERE id = (v_r->>'case_task_id')::bigint) <> core.fn_today() + 1 THEN
    RAISE EXCEPTION 'FAIL A1 [relativ]: %', v_r; END IF;

  -- A2: eine Aufgabe je Status-Folge, dazu die frisch angelegte; Soll-Zahlen aus dem Vorzustand abgeleitet
  v_due_new := core.fn_today() - 1;
  v_r := estate.fn_create_case_task(jsonb_build_object('chat_id','111','case_id',v_case,'title','Eigene Faellig','due_date',v_due_new::text));
  FOR v_t IN
    SELECT id, phase, due_date FROM estate.case_tasks WHERE case_id = v_case AND status = 'open' ORDER BY id LIMIT 5
  LOOP
    FOREACH v_status IN ARRAY ARRAY['done','open','not_applicable','not_applicable','open'] LOOP
      v_open := (SELECT count(*) FROM estate.case_tasks WHERE case_id = v_case AND status = 'open' AND id <> v_t.id);
      v_r := estate.fn_set_case_task(jsonb_build_object('chat_id','111','case_task_id',v_t.id,'status',v_status));
      IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL A2 [% %]: %', v_t.id, v_status, v_r; END IF;
      IF (SELECT count(*) FROM estate.case_tasks WHERE case_id = v_case AND status = 'open')
         <> v_open + (v_status = 'open')::int THEN
        RAISE EXCEPTION 'FAIL A2 [% %]: offene Zahl passt nicht', v_t.id, v_status; END IF;
      IF (v_t.id = ANY (pg_temp.due_ids(v_case))) IS DISTINCT FROM
         COALESCE(v_status = 'open' AND v_t.due_date <= CURRENT_DATE + 3, false) THEN
        RAISE EXCEPTION 'FAIL A2 [% %]: Erinnerung passt nicht (faellig %)', v_t.id, v_status, v_t.due_date; END IF;
      IF v_r->>'case_status' IS DISTINCT FROM (SELECT status FROM estate.cases WHERE id = v_case)
         OR (v_r->>'case_completed')::boolean IS DISTINCT FROM (v_r->>'case_status' = 'completed') THEN
        RAISE EXCEPTION 'FAIL A2 [% %]: Fall-Status der Rueckgabe %', v_t.id, v_status, v_r; END IF;
      v_sig := pg_temp.task_sig(v_t.id);
      PERFORM estate.fn_instantiate_case_tasks(v_case);
      IF pg_temp.task_sig(v_t.id) IS DISTINCT FROM v_sig THEN
        RAISE EXCEPTION 'FAIL A2 [% %]: Reconcile aenderte % -> %', v_t.id, v_status, v_sig, pg_temp.task_sig(v_t.id); END IF;
      -- der Knopf an der Erinnerung sieht den vom Nutzer gesetzten Status
      IF v_status <> 'open' THEN
        v_r := estate.fn_handle_case_task_callback(jsonb_build_object('chat_id','111','data','est:done:' || v_t.id));
        IF v_r->>'reason' IS DISTINCT FROM 'already set' OR pg_temp.task_sig(v_t.id) IS DISTINCT FROM v_sig THEN
          RAISE EXCEPTION 'FAIL A2 [% %]: Knopf %', v_t.id, v_status, v_r; END IF;
      END IF;
      v_cnt_a2 := v_cnt_a2 + 1;
    END LOOP;
  END LOOP;

  -- A2: die letzte offene Aufgabe schliesst den Fall, dann nennt die Erinnerung nichts mehr
  FOR v_t IN SELECT id FROM estate.case_tasks WHERE case_id = v_case AND status = 'open' ORDER BY id LOOP
    v_r := estate.fn_set_case_task(jsonb_build_object('chat_id','111','case_task_id',v_t.id,'status','done'));
    IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL A2 [abarbeiten]: %', v_r; END IF;
  END LOOP;
  IF NOT (v_r->>'case_completed')::boolean OR (SELECT status FROM estate.cases WHERE id = v_case) <> 'completed'
     OR cardinality(pg_temp.due_ids(v_case)) <> 0 THEN
    RAISE EXCEPTION 'FAIL A2 [Abschluss]: % %', v_r, pg_temp.due_ids(v_case); END IF;

  RAISE NOTICE 'PASS prop case tasks write vs reminder [A1: % Anlagen, A2: % Statuswechsel]', v_cnt_a1, v_cnt_a2;
END $$;

DO $$
DECLARE
  v_subject TEXT; v_chat TEXT; v_prev TEXT; v_r JSONB; v_a JSONB; v_b JSONB; v_n INT := 0; v_moved INT := 0;
BEGIN
  UPDATE agent.core_contexts SET metadata = jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
      jsonb_build_object('person_id','mia','first_name','Mia','last_name','Test','role','owner','birth_date','1980-05-20','telegram_user_id',111),
      jsonb_build_object('person_id','ole','first_name','Ole','last_name','Test','role','partner','birth_date','1979-02-02','telegram_user_id',222),
      jsonb_build_object('person_id','ute','first_name','Ute','last_name','Test','role','partner','birth_date','1955-02-02','telegram_user_id',444),
      jsonb_build_object('person_id','kai','first_name','Kai','last_name','Test','role','child','birth_date','2012-02-02','telegram_user_id',333))))
   WHERE name = 'family';
  FOREACH v_subject IN ARRAY ARRAY['mia', 'ole', 'kai'] LOOP
    FOREACH v_prev IN ARRAY ARRAY['111', '222', '444', ''] LOOP
      FOREACH v_chat IN ARRAY ARRAY['111', '222', '333', '444', '999'] LOOP
        DELETE FROM estate.cases;
        v_r := estate.fn_create_case(jsonb_build_object('chat_id', '444', 'case_type', 'death', 'subject_person_id', v_subject,
          'event_date', (core.fn_today() - 20)::text, 'bundesland', 'bayern'));
        IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL A3 setup: %', v_r; END IF;
        PERFORM estate.fn_note_case_contact(jsonb_build_object('chat_id', v_prev));
        DELETE FROM core.notification_state WHERE source = 'estate';
        v_a := estate.fn_case_tasks_claim(interval '30 minutes');
        v_r := estate.fn_note_case_contact(jsonb_build_object('chat_id', v_chat));
        DELETE FROM core.notification_state WHERE source = 'estate';
        v_b := estate.fn_case_tasks_claim(interval '30 minutes');
        IF jsonb_array_length(v_a) <> 1 OR v_b->0->'tasks' IS DISTINCT FROM v_a->0->'tasks' OR jsonb_array_length(v_b) <> 1 THEN
          RAISE EXCEPTION 'FAIL A3 [% % %]: Aufgaben % statt %', v_subject, v_prev, v_chat, v_b, v_a; END IF;
        IF (v_r->>'notice' <> '') IS DISTINCT FROM (v_a->0->>'chat_id' <> v_b->0->>'chat_id')
           OR (v_a->0->>'chat_id' <> v_b->0->>'chat_id' AND v_b->0->>'chat_id' <> v_chat) OR v_b->0->>'chat_id' = '333' THEN
          RAISE EXCEPTION 'FAIL A3 [% % %]: Empfaenger % -> %, %', v_subject, v_prev, v_chat, v_a->0->>'chat_id', v_b->0->>'chat_id', v_r; END IF;
        v_n := v_n + 1; v_moved := v_moved + (v_r->>'notice' <> '')::int;
      END LOOP;
    END LOOP;
  END LOOP;
  IF v_n <> 60 OR v_moved = 0 THEN RAISE EXCEPTION 'FAIL A3 [Abdeckung]: % Lagen, % Wechsel', v_n, v_moved; END IF;
  RAISE NOTICE 'PASS A3 [% Lagen, % Wechsel]', v_n, v_moved;
END $$;

ROLLBACK;
