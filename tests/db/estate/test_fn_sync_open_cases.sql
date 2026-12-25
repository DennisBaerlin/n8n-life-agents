-- tests/db/estate/test_fn_sync_open_cases.sql
-- Offener Todesfall + spaeterer Register-Eintrag: die Checkliste zieht sofort nach, ueber jeden Schreibweg, der ein Merkmal
--   oder einen Sonderfall traegt (Person des Falls oder Haushalt). Fremde Person, vom Nutzer gesetzter Status, abgesagter
--   Fall: unveraendert. Unter estate_rw wie im Werkzeug. Erfundene Persona.
BEGIN;

DO $$
DECLARE
  v_case BIGINT; v_kid BIGINT; v_r JSONB; v_id BIGINT; v_n INT;
  c RECORD;
  v_fail TEXT[] := '{}';
  v_now TEXT;
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family','fx',NULL,'lazy',E'## P', jsonb_build_object('facts', jsonb_build_object('persons',
    jsonb_build_array(
      jsonb_build_object('person_id','erika','first_name','Erika','last_name','M','role','owner','birth_date','1980-05-20','telegram_user_id',111),
      jsonb_build_object('person_id','hans','first_name','Hans','last_name','M','role','partner','birth_date','1979-02-02','telegram_user_id',222),
      jsonb_build_object('person_id','lena','first_name','Lena','last_name','M','role','partner','birth_date','1950-02-02')))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;
  v_r := estate.fn_create_case('{"chat_id":"111","case_type":"death","subject_person_id":"hans","event_date":"2024-01-15","bundesland":"bayern"}');
  v_case := (v_r->>'case_id')::bigint;
  v_r := estate.fn_create_case('{"chat_id":"111","case_type":"death","subject_person_id":"lena","event_date":"2024-01-15","bundesland":"bayern"}');
  v_kid := (v_r->>'case_id')::bigint;

  -- je Zeile: Schreibweg, Aufgabe, Zahl der offenen Aufgaben danach bei Hans / Lena
  FOR c IN SELECT * FROM (VALUES
      ('fremde Person',        'fn_create_special_asset', '{"asset_type":"firearm","description":"Fremdes","owner_person_id":"erika"}'::jsonb, 'secure_firearms', 0, 0),
      ('Waffe von Hans',       'fn_create_special_asset', '{"asset_type":"firearm","description":"Jagdgewehr","owner_person_id":"hans"}',     'secure_firearms', 1, 0),
      ('Waffe des Haushalts',  'fn_create_special_asset', '{"asset_type":"firearm","description":"Luftgewehr"}',                              'secure_firearms', 2, 1),
      ('Waffe geloescht',      'fn_delete_special_asset', '{"description":"Luftgewehr"}',                                                     'secure_firearms', 1, 0),
      ('Vermieter Haushalt',   'fn_create_contact',       '{"role":"landlord","name":"Hausverwaltung Muster"}',                               'tenancy',         1, 1),
      ('Vermieter geloescht',  'fn_delete_contact',       '{"name":"Hausverwaltung Muster"}',                                                 'tenancy',         0, 0),
      ('Kontakt ohne Merkmal', 'fn_create_contact',       '{"role":"lawyer","name":"Kanzlei Muster","owner_person_id":"hans"}',               'tenancy',         0, 0),
      ('Rolle wird Vermieter', 'fn_set_contact',          '{"new_role":"landlord"}',                                                          'tenancy',         1, 0),
      ('Rolle wird Anwalt',    'fn_set_contact',          '{"new_role":"lawyer"}',                                                            'tenancy',         0, 0),
      ('Testament von Hans',   'fn_record_directive',     '{"doc_type":"testament","doc_status":"exists","owner_person_id":"hans"}',          'deliver_will',    1, 0),
      ('Arbeitgeber von Hans', 'fn_set_person_record',    '{"person_id":"hans","employer":"Muster GmbH"}',                                    'notify_employer', 1, 0)
    ) AS x(name, fn, p, task, want, want_lena) LOOP
    IF c.fn = 'fn_set_contact' THEN
      SELECT id INTO v_id FROM estate.contacts WHERE name = 'Kanzlei Muster';
      c.p := c.p || jsonb_build_object('contact_id', v_id);
    END IF;
    SET LOCAL ROLE estate_rw;
    EXECUTE format('SELECT estate.%I($1)', c.fn) INTO v_r USING c.p || '{"chat_id":"111"}'::jsonb;
    RESET ROLE;
    IF NOT (v_r->>'ok')::boolean THEN v_fail := v_fail || format('%s: %s', c.name, v_r); END IF;
    SELECT count(*) FILTER (WHERE case_id = v_case) || '/' || count(*) FILTER (WHERE case_id = v_kid) INTO v_now
      FROM estate.case_tasks WHERE template_key = c.task AND status = 'open';
    IF v_now IS DISTINCT FROM c.want || '/' || c.want_lena THEN
      v_fail := v_fail || format('%s (%s): offen %s statt %s/%s', c.name, c.task, v_now, c.want, c.want_lena); END IF;
  END LOOP;
  IF cardinality(v_fail) > 0 THEN RAISE EXCEPTION 'FAIL [Register -> Checkliste]: %', array_to_string(v_fail, ' ||| '); END IF;
  RAISE NOTICE 'PASS [elf Schreibwege ziehen die Checkliste nach, Haushalt = alle offenen Faelle]';

  -- vom Nutzer Gesetztes und Abgesagtes bleibt
  UPDATE estate.case_tasks SET status = 'not_applicable', status_source = 'user' WHERE case_id = v_case AND template_key = 'notify_employer';
  UPDATE estate.cases SET status = 'cancelled', closed_at = now() WHERE id = v_kid;
  SELECT count(*) INTO v_n FROM estate.case_tasks WHERE case_id = v_kid;
  PERFORM estate.fn_create_special_asset('{"chat_id":"111","asset_type":"pet","description":"Kater Mio"}');
  IF (SELECT status FROM estate.case_tasks WHERE case_id = v_case AND template_key = 'notify_employer') <> 'not_applicable' THEN
    RAISE EXCEPTION 'FAIL [Nutzer-Status ueberschrieben]'; END IF;
  IF (SELECT count(*) FROM estate.case_tasks WHERE case_id = v_kid) <> v_n THEN RAISE EXCEPTION 'FAIL [abgesagter Fall geaendert]'; END IF;
  RAISE NOTICE 'PASS [Nutzer-Status und abgesagter Fall unveraendert]';
END $$;

ROLLBACK;
