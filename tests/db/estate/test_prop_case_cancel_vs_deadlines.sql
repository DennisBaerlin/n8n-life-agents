-- tests/db/estate/test_prop_case_cancel_vs_deadlines.sql
-- Eigenschafts-Test: Fall absagen (estate.fn_cancel_case) gegen die lesende Fristen-Seite.
--   C1 vor der Absage stehen faellige Aufgaben des Falls in der Erinnerungs-Auswahl, danach keine mehr
--   C2 die case_tasks bleiben als Nachweis stehen, unveraendert (auch abgehakte und eigene Aufgaben)
--   C3 die Aufgaben sind eingefroren: abhaken (fn_set_case_task, est:-Knopf), neue Aufgabe, Fall aendern -> ok:false,
--      der Stand der Aufgaben bleibt
--   C4 fuer dieselbe Person laesst sich ein neuer Fall anlegen; er zeigt dieselben Aufgaben, Fristen und Status wie ein
--      frisch angelegter (Zahl je Phase wie dort, kein Nutzer-Stand der alten Aufgaben, genannter Sonderfall nicht doppelt)
--   C5 die Erinnerungs-Auswahl zeigt danach genau die Aufgaben des neuen Falls, wie beim frisch angelegten
-- Varianten: Falltyp (death mit genanntem Fahrzeug, incapacity) x Abstand des Ereignisses. Jede Variante in eigenen
-- Savepoints (je Person nur ein offener Fall). Personen und Daten erfunden.
BEGIN;

-- Signatur der Aufgaben eines Falls; Sonderfall-Refs ueber Typ + Beschreibung statt id (frisch und neu legen eigene ids an)
CREATE FUNCTION pg_temp.case_sig(p_case bigint) RETURNS text LANGUAGE sql AS $f$
  SELECT string_agg(coalesce(t.template_key, '-') || '/'
                    || coalesce(sa.asset_type || ':' || sa.description, t.subject_ref) || '/' || t.phase
                    || '=' || coalesce(t.due_date::text, 'null') || ':' || t.status || ':' || t.hardness, ','
                    ORDER BY t.template_key, coalesce(sa.asset_type || ':' || sa.description, t.subject_ref), t.title)
  FROM estate.case_tasks t
  LEFT JOIN estate.special_assets sa ON t.subject_ref = 'asset:' || sa.id
  WHERE t.case_id = p_case;
$f$;

-- Erinnerungs-Auswahl: dasselbe Praedikat wie der Knoten "Collect due tasks" in
-- packages/estate/build/workflows/cron.remind_case_tasks.ps1 (offene Aufgabe eines offenen Falls, Frist bis heute + 3).
-- Die Auswahl lebt nur im Workflow, keine fn; aendert sich das Praedikat dort, muss es hier mit.
CREATE FUNCTION pg_temp.due_sig(p_subject text) RETURNS text LANGUAGE sql AS $f$
  SELECT string_agg(coalesce(ct.template_key, '-') || '=' || ct.due_date, ',' ORDER BY ct.template_key, ct.due_date, ct.title)
  FROM estate.case_tasks ct
  JOIN estate.cases c ON c.id = ct.case_id AND c.status = 'open'
  WHERE c.subject_person_id = p_subject
    AND ct.status = 'open' AND ct.due_date IS NOT NULL AND ct.due_date <= CURRENT_DATE + 3;
$f$;

CREATE FUNCTION pg_temp.due_count(p_case bigint) RETURNS int LANGUAGE sql AS $f$
  SELECT count(*)::int FROM estate.case_tasks ct
  JOIN estate.cases c ON c.id = ct.case_id AND c.status = 'open'
  WHERE ct.case_id = p_case AND ct.status = 'open' AND ct.due_date IS NOT NULL AND ct.due_date <= CURRENT_DATE + 3;
$f$;

DO $$
DECLARE
  v_types TEXT[] := ARRAY['death', 'incapacity'];
  v_offs  INT[]  := ARRAY[2, 10, 40];
  v_type TEXT; v_off INT; v_n INT := 0;
  v_in JSONB; v_r JSONB; v_case BIGINT; v_new BIGINT; v_task BIGINT; v_open_task BIGINT;
  v_fresh_sig TEXT; v_fresh_due TEXT; v_fresh_counts JSONB; v_fresh_total INT;
  v_sig TEXT; v_cnt INT;
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family','fx',NULL,'lazy',E'## P', jsonb_build_object('facts', jsonb_build_object('persons',
    jsonb_build_array(
      jsonb_build_object('person_id','mia','first_name','Mia','last_name','Test','role','owner','birth_date','1980-05-20','telegram_user_id',111),
      jsonb_build_object('person_id','ole','first_name','Ole','last_name','Test','role','partner','birth_date','1979-02-02','telegram_user_id',222)))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;

  FOREACH v_type IN ARRAY v_types LOOP
    FOREACH v_off IN ARRAY v_offs LOOP
      v_in := jsonb_build_object('chat_id','111','case_type',v_type,'subject_person_id','ole',
                'event_date', current_date - v_off, 'bundesland', 'bayern');
      IF v_type = 'death' THEN
        v_in := v_in || jsonb_build_object('special_assets', jsonb_build_array(
                  jsonb_build_object('asset_type','vehicle','description','__prop_cc Auto__')));
      END IF;

      -- Soll: frisch angelegt
      BEGIN
        v_r := estate.fn_create_case(v_in);
        IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL C setup frisch [% -%]: %', v_type, v_off, v_r; END IF;
        v_fresh_sig := pg_temp.case_sig((v_r->>'case_id')::bigint);
        v_fresh_due := pg_temp.due_sig('ole');
        v_fresh_counts := v_r->'phase_counts'; v_fresh_total := (v_r->>'total_open')::int;
        RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
      EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
      END;

      -- Ist: anlegen, Nutzer-Stand setzen, absagen, neu anlegen
      BEGIN
        v_r := estate.fn_create_case(v_in);
        IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL C setup [% -%]: %', v_type, v_off, v_r; END IF;
        v_case := (v_r->>'case_id')::bigint;
        SELECT id INTO v_task FROM estate.case_tasks WHERE case_id = v_case AND status = 'open' ORDER BY due_date NULLS LAST, id LIMIT 1;
        v_r := estate.fn_set_case_task(jsonb_build_object('chat_id','111','case_task_id',v_task,'status','done'));
        IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL C setup abhaken: %', v_r; END IF;
        v_r := estate.fn_create_case_task(jsonb_build_object('chat_id','111','case_id',v_case,'title','__prop_cc eigene Aufgabe__',
                 'due_date', current_date + 1));
        IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL C setup eigene Aufgabe: %', v_r; END IF;
        SELECT id INTO v_open_task FROM estate.case_tasks WHERE case_id = v_case AND status = 'open' ORDER BY due_date NULLS LAST, id LIMIT 1;

        -- C1 vorher
        IF pg_temp.due_count(v_case) = 0 THEN RAISE EXCEPTION 'FAIL C1 setup [% -%]: keine faellige Aufgabe vor der Absage', v_type, v_off; END IF;
        v_sig := pg_temp.case_sig(v_case);
        SELECT count(*) INTO v_cnt FROM estate.case_tasks WHERE case_id = v_case;

        v_r := estate.fn_cancel_case(jsonb_build_object('chat_id','111','case_id',v_case));
        IF NOT (v_r->>'ok')::boolean OR (SELECT status FROM estate.cases WHERE id = v_case) <> 'cancelled' THEN
          RAISE EXCEPTION 'FAIL C cancel [% -%]: %', v_type, v_off, v_r; END IF;

        -- C1 nachher
        IF pg_temp.due_count(v_case) <> 0 OR pg_temp.due_sig('ole') IS NOT NULL THEN
          RAISE EXCEPTION 'FAIL C1 [% -%]: nach der Absage noch % faellige Aufgaben', v_type, v_off, pg_temp.due_count(v_case); END IF;
        -- C2
        IF pg_temp.case_sig(v_case) IS DISTINCT FROM v_sig OR (SELECT count(*) FROM estate.case_tasks WHERE case_id = v_case) <> v_cnt THEN
          RAISE EXCEPTION 'FAIL C2 [% -%]: Nachweis veraendert: % statt %', v_type, v_off, pg_temp.case_sig(v_case), v_sig; END IF;
        -- C3
        v_r := estate.fn_set_case_task(jsonb_build_object('chat_id','111','case_task_id',v_open_task,'status','done'));
        IF (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL C3 set_case_task an abgesagtem Fall: %', v_r; END IF;
        v_r := estate.fn_handle_case_task_callback(jsonb_build_object('data','est:done:' || v_open_task, 'chat_id','111'));
        IF COALESCE((v_r->>'ok')::boolean, false) THEN RAISE EXCEPTION 'FAIL C3 est:-Knopf an abgesagtem Fall: %', v_r; END IF;
        v_r := estate.fn_create_case_task(jsonb_build_object('chat_id','111','case_id',v_case,'title','__prop_cc spaet__'));
        IF (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL C3 create_case_task an abgesagtem Fall: %', v_r; END IF;
        v_r := estate.fn_set_case(jsonb_build_object('chat_id','111','case_id',v_case,'knowledge_date',current_date));
        IF (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL C3 set_case an abgesagtem Fall: %', v_r; END IF;
        IF pg_temp.case_sig(v_case) IS DISTINCT FROM v_sig THEN
          RAISE EXCEPTION 'FAIL C3 [% -%]: eingefrorene Aufgaben veraendert', v_type, v_off; END IF;

        -- C4
        v_r := estate.fn_preview_case(v_in);
        IF NOT (v_r->>'ok')::boolean OR v_r->>'supersede_case_id' IS NOT NULL
           OR (v_r->>'total_open')::int IS DISTINCT FROM v_fresh_total THEN
          RAISE EXCEPTION 'FAIL C4 preview [% -%]: % (frisch total %)', v_type, v_off, v_r, v_fresh_total; END IF;
        v_r := estate.fn_create_case(v_in);
        IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL C4 neu [% -%]: %', v_type, v_off, v_r; END IF;
        v_new := (v_r->>'case_id')::bigint;
        IF pg_temp.case_sig(v_new) IS DISTINCT FROM v_fresh_sig THEN
          RAISE EXCEPTION 'FAIL C4 [% -%]: neu % frisch %', v_type, v_off, pg_temp.case_sig(v_new), v_fresh_sig; END IF;
        IF v_r->'phase_counts' IS DISTINCT FROM v_fresh_counts OR (v_r->>'total_open')::int IS DISTINCT FROM v_fresh_total THEN
          RAISE EXCEPTION 'FAIL C4 Zahlen [% -%]: % statt % / %', v_type, v_off, v_r, v_fresh_counts, v_fresh_total; END IF;
        SELECT count(*) INTO v_cnt FROM estate.special_assets WHERE owner_person_id = 'ole' AND description = '__prop_cc Auto__';
        IF v_cnt <> (CASE WHEN v_type = 'death' THEN 1 ELSE 0 END) THEN
          RAISE EXCEPTION 'FAIL C4 Sonderfall [% -%]: % Eintraege', v_type, v_off, v_cnt; END IF;
        IF pg_temp.case_sig(v_case) IS DISTINCT FROM v_sig THEN
          RAISE EXCEPTION 'FAIL C4 [% -%]: alter Nachweis durch den neuen Fall veraendert', v_type, v_off; END IF;
        -- C5
        IF pg_temp.due_sig('ole') IS DISTINCT FROM v_fresh_due OR pg_temp.due_count(v_case) <> 0 THEN
          RAISE EXCEPTION 'FAIL C5 [% -%]: Erinnerung % statt %', v_type, v_off, pg_temp.due_sig('ole'), v_fresh_due; END IF;

        v_n := v_n + 1;
        RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
      EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
      END;
    END LOOP;
  END LOOP;
  IF v_n <> 6 THEN RAISE EXCEPTION 'FAIL C: nur % von 6 Varianten geprueft', v_n; END IF;
  RAISE NOTICE 'PASS [C1-C5] cancel_case gegen Fristen und frischen Fall: % Varianten', v_n;
END $$;

ROLLBACK;
