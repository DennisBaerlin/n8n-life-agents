-- tests/db/estate/test_fn_case_tasks_claim.sql
-- estate.fn_case_tasks_claim + fn_case_recipient: wer die Fristen bekommt (Matrix), Reservieren/Festschreiben/Freigeben,
--   Ruhezeit bis zum dritten Tag. Erfundene Persona. BEGIN..ROLLBACK.
BEGIN;

CREATE FUNCTION pg_temp.family(p jsonb) RETURNS void LANGUAGE sql AS $f$
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family','fx',NULL,'lazy',E'## P', jsonb_build_object('facts', jsonb_build_object('persons', p)))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;
$f$;
CREATE FUNCTION pg_temp.person(p_id text, p_role text, p_tg bigint) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_strip_nulls(jsonb_build_object('person_id', p_id, 'first_name', initcap(p_id), 'last_name', 'Muster', 'role', p_role,
    'birth_date', CASE p_role WHEN 'child' THEN '2012-03-10' ELSE '1980-05-20' END, 'telegram_user_id', p_tg));
$f$;
CREATE FUNCTION pg_temp.new_case(p_subject text, p_type text, p_status text, p_contact text) RETURNS bigint LANGUAGE sql AS $f$
  INSERT INTO estate.cases (case_type, subject_person_id, event_date, knowledge_date, bundesland, status, closed_at, contact_person_id)
  VALUES (p_type, p_subject, '2024-01-15', '2024-01-15', 'bayern', p_status, CASE WHEN p_status <> 'open' THEN now() END, p_contact) RETURNING id;
$f$;

-- (1) Empfaenger-Matrix: Fall der Person s; weitere Faelle; wer ist verknuepft -> chat_id der Nachricht ('' = Chat des Inhabers)
DO $$
DECLARE
  c RECORD; e JSONB; v_case BIGINT; v_r JSONB; v_got TEXT; v_fail TEXT[] := '{}';
BEGIN
  FOR c IN SELECT * FROM (VALUES
      ('Inhaberin gesund, Partner betroffen',               'hans',  'death',      NULL,   '[]'::jsonb,                                                   111, 222, 444, '111'),
      ('Inhaberin gesund, Kontakt ist jemand anders',       'hans',  'death',      'oma',  '[]',                                                          111, 222, 444, '111'),
      ('Inhaberin gesund, aber ohne Kopplung: wie bisher',  'hans',  'death',      'oma',  '[]',                                                          NULL, 222, 444, ''),
      ('Inhaberin verstorben, Kontakt verknuepft',          'erika', 'death',      'oma',  '[]',                                                          111, 222, 444, '444'),
      ('Inhaberin verstorben, ohne Kontakt -> Partner',     'erika', 'death',      NULL,   '[]',                                                          111, 222, NULL, '222'),
      ('Inhaberin verstorben, Kontakt ohne Kopplung',       'erika', 'death',      'oma',  '[]',                                                          111, 222, NULL, '222'),
      ('Inhaberin verstorben, Kontakt ist das Kind',        'erika', 'death',      'kim',  '[]',                                                          111, 222, NULL, '222'),
      ('Inhaberin verstorben, niemand verknuepft',          'erika', 'death',      NULL,   '[]',                                                          111, NULL, NULL, '111-owner'),
      ('Inhaberin im Vorsorgefall',                         'erika', 'incapacity', 'hans', '[]',                                                          111, 222, 444, '222'),
      ('zweiter Fall nach dem Tod der Inhaberin',           'hans',  'incapacity', NULL,   '[["erika","death","completed"]]',                             111, 222, 444, '444'),
      ('zweiter Fall, Todesfall der Inhaberin noch offen',  'hans',  'death',      NULL,   '[["erika","death","open"]]',                                  111, 222, 444, '444'),
      ('Vorsorgefall der Inhaberin vorbei',                 'hans',  'death',      'oma',  '[["erika","incapacity","completed"]]',                        111, 222, 444, '111'),
      ('Todesfall der Inhaberin abgesagt',                  'hans',  'death',      'oma',  '[["erika","death","cancelled"]]',                             111, 222, 444, '111'),
      ('Kontakt selbst verstorben -> naechster Erwachsener', 'erika', 'death',     'hans', '[["hans","death","completed"]]',                              111, 222, 444, '444'),
      ('Kontakt selbst im Vorsorgefall',                    'erika', 'death',      'oma',  '[["oma","incapacity","open"]]',                               111, 222, 444, '222')
    ) AS x(name, subject, typ, contact, more, tg_erika, tg_hans, tg_oma, want) LOOP
    DELETE FROM estate.cases; DELETE FROM core.notification_state WHERE source = 'estate';
    PERFORM pg_temp.family(jsonb_build_array(pg_temp.person('erika','owner',c.tg_erika), pg_temp.person('hans','partner',c.tg_hans),
      pg_temp.person('oma','partner',c.tg_oma), pg_temp.person('kim','child',333)));
    FOR e IN SELECT * FROM jsonb_array_elements(c.more) LOOP PERFORM pg_temp.new_case(e->>0, e->>1, e->>2, NULL); END LOOP;
    v_case := pg_temp.new_case(c.subject, c.typ, 'open', c.contact);
    INSERT INTO estate.case_tasks (case_id, title, phase, due_date) VALUES (v_case, 'Schritt', 'immediate', current_date);
    SET LOCAL ROLE estate_rw;
    v_r := estate.fn_case_tasks_claim(interval '30 minutes');
    RESET ROLE;
    SELECT string_agg(m->>'chat_id', ',') INTO v_got FROM jsonb_array_elements(v_r) m;
    -- niemand uebrig: leer, nie die chat_id des Kindes; der Cron setzt den Chat des Inhabers ein
    IF jsonb_array_length(v_r) <> 1 OR v_got IS DISTINCT FROM replace(c.want, '111-owner', '') THEN
      v_fail := v_fail || format('%s: "%s" statt "%s"', c.name, v_got, c.want); END IF;
  END LOOP;
  IF cardinality(v_fail) > 0 THEN RAISE EXCEPTION 'FAIL [Empfaenger]: %', array_to_string(v_fail, ' ||| '); END IF;
  RAISE NOTICE 'PASS [Empfaenger: 15 Lagen, je genau eine Nachricht]';
END $$;

-- (2) Reservieren, Fehler, Festschreiben, Ruhezeit; Inhalt und Reihenfolge; zwei Empfaenger = zwei Nachrichten
DO $$
DECLARE
  v_a BIGINT; v_b BIGINT; v_r JSONB; v_t1 BIGINT; v_t2 BIGINT; v_t3 BIGINT;
BEGIN
  DELETE FROM estate.cases; DELETE FROM core.notification_state WHERE source = 'estate';
  PERFORM pg_temp.family(jsonb_build_array(pg_temp.person('erika','owner',111), pg_temp.person('hans','partner',222), pg_temp.person('oma','partner',444)));
  IF estate.fn_case_tasks_claim(interval '30 minutes') <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [ohne Fall nicht leer]'; END IF;
  v_a := pg_temp.new_case('erika', 'incapacity', 'open', 'hans');
  v_b := pg_temp.new_case('oma', 'incapacity', 'cancelled', NULL);
  INSERT INTO estate.case_tasks (case_id, title, phase, due_date, hardness) VALUES (v_a, 'normal', 'immediate', current_date - 1, 'recommended') RETURNING id INTO v_t1;
  INSERT INTO estate.case_tasks (case_id, title, phase, due_date, hardness) VALUES (v_a, 'dringend', 'immediate', current_date + 3, 'critical') RETURNING id INTO v_t2;
  INSERT INTO estate.case_tasks (case_id, title, phase, due_date) VALUES (v_a, 'spaeter', 'later', current_date + 4), (v_b, 'abgesagt', 'immediate', current_date);

  v_r := estate.fn_case_tasks_claim(interval '30 minutes');
  IF jsonb_array_length(v_r) <> 1 OR v_r->0->>'chat_id' <> '222' OR v_r->0->'ids' <> jsonb_build_array(v_t2, v_t1)
     OR v_r->0->'tasks'->0->>'title' <> 'dringend' OR (v_r->0->'tasks'->0->>'overdue')::boolean OR NOT (v_r->0->'tasks'->1->>'overdue')::boolean
     OR v_r->0->'tasks'->0->>'subject' <> 'Erika Muster' OR (v_r->0->'tasks'->0->>'due_date')::date <> current_date + 3 THEN
    RAISE EXCEPTION 'FAIL [Inhalt/Reihenfolge]: %', v_r; END IF;
  IF estate.fn_case_tasks_claim(interval '30 minutes') <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [doppelt beansprucht]'; END IF;

  -- Sendefehler -> freigegeben -> der naechste Lauf meldet sie wieder
  PERFORM core.fn_notify_resolve('estate', 'case_task:' || x) FROM jsonb_array_elements_text(v_r->0->'ids') x;
  IF jsonb_array_length(estate.fn_case_tasks_claim(interval '30 minutes')) <> 1 THEN RAISE EXCEPTION 'FAIL [nach Sendefehler verloren]'; END IF;
  -- Lauf stirbt nach dem Beanspruchen -> die Reservierung laeuft aus
  UPDATE core.notification_state SET expires_at = expires_at - interval '31 minutes' WHERE source = 'estate';
  IF jsonb_array_length(estate.fn_case_tasks_claim(interval '30 minutes')) <> 1 THEN RAISE EXCEPTION 'FAIL [Reservierung laeuft nicht aus]'; END IF;

  -- gesendet: Ruhe an Tag 1 und 2, am dritten Tag wieder, auch wenn der Lauf etwas frueher startet
  PERFORM core.fn_notify_commit('estate', 'case_task:' || x, interval '2 days 12 hours') FROM jsonb_array_elements_text(v_r->0->'ids') x;
  UPDATE core.notification_state SET expires_at = expires_at - interval '2 days' WHERE source = 'estate';
  IF estate.fn_case_tasks_claim(interval '30 minutes') <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [Ruhezeit: Tag 2 meldet]'; END IF;
  UPDATE core.notification_state SET expires_at = expires_at - interval '23 hours 59 minutes' WHERE source = 'estate';
  IF jsonb_array_length(estate.fn_case_tasks_claim(interval '30 minutes')) <> 1 THEN RAISE EXCEPTION 'FAIL [dritter Tag meldet nicht]'; END IF;

  -- zwei Faelle mit verschiedenen Empfaengern: je Empfaenger eine Nachricht mit nur seinen Aufgaben
  DELETE FROM core.notification_state WHERE source = 'estate';
  PERFORM pg_temp.family(jsonb_build_array(pg_temp.person('erika','owner',111), pg_temp.person('hans','partner',222), pg_temp.person('oma','partner',444), pg_temp.person('kim','child',333)));
  v_b := pg_temp.new_case('kim', 'incapacity', 'open', 'oma');
  INSERT INTO estate.case_tasks (case_id, title, phase, due_date) VALUES (v_b, 'fuer Kim', 'immediate', current_date) RETURNING id INTO v_t3;
  v_r := estate.fn_case_tasks_claim(interval '30 minutes');
  IF jsonb_array_length(v_r) <> 2
     OR NOT v_r @> jsonb_build_array(jsonb_build_object('chat_id', '222', 'ids', jsonb_build_array(v_t2, v_t1)))
     OR NOT v_r @> jsonb_build_array(jsonb_build_object('chat_id', '444', 'ids', jsonb_build_array(v_t3))) THEN
    RAISE EXCEPTION 'FAIL [zwei Empfaenger]: %', v_r; END IF;
  RAISE NOTICE 'PASS [Reservieren, Freigeben, Auslaufen, Ruhezeit, Inhalt, zwei Empfaenger]';
END $$;

ROLLBACK;
