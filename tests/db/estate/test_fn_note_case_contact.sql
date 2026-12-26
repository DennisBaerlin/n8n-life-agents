-- tests/db/estate/test_fn_note_case_contact.sql
-- estate.fn_note_case_contact: wer nach einem offenen Fall fragt, wird sein Ansprechpartner; Hinweis nur, wenn die Fristen
--   dadurch neu an ihn gehen. Nur Erwachsene, nie der Betroffene. Unter estate_rw wie am Eingang des Beraters. Erfundene Persona.
BEGIN;

DO $$
DECLARE
  c RECORD; v_r JSONB; v_got TEXT; v_fail TEXT[] := '{}'; v_n INT;
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family','fx',NULL,'lazy',E'## P', jsonb_build_object('facts', jsonb_build_object('persons',
    jsonb_build_array(
      jsonb_build_object('person_id','erika','first_name','Erika','last_name','Muster','role','owner','birth_date','1980-05-20','telegram_user_id',111),
      jsonb_build_object('person_id','hans','first_name','Hans','last_name','Muster','role','partner','birth_date','1979-02-02','telegram_user_id',222),
      jsonb_build_object('person_id','oma','first_name','Oma','last_name','Muster','role','partner','birth_date','1950-02-02','telegram_user_id',444),
      jsonb_build_object('person_id','kim','first_name','Kim','last_name','Muster','role','child','birth_date','2012-03-10','telegram_user_id',333)))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;

  -- je Zeile: betroffene Person, Falltyp, Status, Ansprechpartner vorher, Fragender -> Ansprechpartner danach, Hinweis?
  FOR c IN SELECT * FROM (VALUES
      ('Partner fragt, Inhaberin verstorben',            'erika', 'death',      'open',      'hans', '444', 'oma',  true),
      ('derselbe fragt noch einmal',                     'erika', 'death',      'open',      'oma',  '444', 'oma',  false),
      ('Ansprechpartner fehlt, naechster ist es schon',  'erika', 'death',      'open',      NULL,   '222', 'hans', false),
      ('Inhaberin gesund: gemerkt, aber kein Hinweis',   'hans',  'death',      'open',      NULL,   '444', 'oma',  false),
      ('die Betroffene selbst fragt',                    'erika', 'incapacity', 'open',      'hans', '111', 'hans', false),
      ('Kind fragt',                                     'erika', 'death',      'open',      'hans', '333', 'hans', false),
      ('unbekannte chat_id',                             'erika', 'death',      'open',      'hans', '999', 'hans', false),
      ('leere chat_id',                                  'erika', 'death',      'open',      'hans', '',    'hans', false),
      ('keine Zahl',                                     'erika', 'death',      'open',      'hans', 'x',   'hans', false),
      ('Fall abgeschlossen',                             'erika', 'death',      'completed', 'hans', '444', 'hans', false),
      ('Fall abgesagt',                                  'erika', 'death',      'cancelled', 'hans', '444', 'hans', false)
    ) AS x(name, subject, typ, stat, contact, chat, want, notice) LOOP
    DELETE FROM estate.cases;
    INSERT INTO estate.cases (case_type, subject_person_id, event_date, knowledge_date, bundesland, status, closed_at, contact_person_id)
    VALUES (c.typ, c.subject, '2024-01-15', '2024-01-15', 'bayern', c.stat, CASE WHEN c.stat <> 'open' THEN now() END, c.contact);
    SET LOCAL ROLE estate_rw;
    v_r := estate.fn_note_case_contact(jsonb_build_object('chat_id', c.chat));
    RESET ROLE;
    SELECT contact_person_id INTO v_got FROM estate.cases;
    IF v_got IS DISTINCT FROM c.want OR (v_r->>'notice' <> '') IS DISTINCT FROM c.notice OR NOT (v_r->>'ok')::boolean
       OR (v_r->>'changed')::int <> (c.want IS DISTINCT FROM c.contact)::int THEN
      v_fail := v_fail || format('%s: Ansprechpartner %s, %s', c.name, v_got, v_r); END IF;
    IF c.notice AND v_r->>'notice' NOT LIKE '%Erika Muster%' THEN v_fail := v_fail || format('%s: Name fehlt', c.name); END IF;
  END LOOP;
  IF cardinality(v_fail) > 0 THEN RAISE EXCEPTION 'FAIL [Frager wird Ansprechpartner]: %', array_to_string(v_fail, ' ||| '); END IF;
  RAISE NOTICE 'PASS [Frager-Matrix]';

  -- Anlegen: der Meldende ist Ansprechpartner; verlaesst er den Haushalt, wird die Spalte leer
  DELETE FROM estate.cases;
  v_r := estate.fn_create_case('{"chat_id":"444","case_type":"death","subject_person_id":"erika","event_date":"2024-01-15","bundesland":"bayern"}');
  IF NOT (v_r->>'ok')::boolean OR (SELECT contact_person_id FROM estate.cases) IS DISTINCT FROM 'oma' THEN RAISE EXCEPTION 'FAIL [Meldender]: %', v_r; END IF;
  SELECT count(*) INTO v_n FROM pg_constraint k WHERE k.conrelid = 'estate.cases'::regclass AND k.contype = 'f'
     AND k.confdeltype = 'n' AND pg_get_constraintdef(k.oid) LIKE '%(contact_person_id)%';
  IF v_n <> 1 THEN RAISE EXCEPTION 'FAIL [Fremdschluessel nicht SET NULL]'; END IF;
  RAISE NOTICE 'PASS [Meldender wird Ansprechpartner, SET NULL]';
END $$;

ROLLBACK;
