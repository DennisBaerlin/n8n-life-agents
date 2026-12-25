-- tests/db/estate/test_v_register_gaps.sql
-- Die Personen-Luecken in estate.v_register_gaps pruefen den Inhalt, nicht die Zeilen-Existenz — der Review-
--   Stempel (fn_confirm_review) legt eine leere person_records-Zeile an, die die Luecke sonst still schlosse.
--   Self-contained (BEGIN..ROLLBACK), erfundene Persona.
BEGIN;

DO $$
DECLARE
  v_r JSONB;
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family','fx',NULL,'lazy',E'## P', jsonb_build_object('facts', jsonb_build_object('persons',
    jsonb_build_array(
      jsonb_build_object('person_id','erika','first_name','Erika','last_name','M','role','owner','birth_date','1980-05-20','telegram_user_id',111)))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;

  IF NOT EXISTS (SELECT 1 FROM estate.v_register_gaps WHERE person_id='erika' AND gap_code='person_record_missing')
     OR NOT EXISTS (SELECT 1 FROM estate.v_register_gaps WHERE person_id='erika' AND gap_code='funeral_missing') THEN
    RAISE EXCEPTION 'FAIL [ohne Zeilen: beide Luecken erwartet]'; END IF;

  -- Review-Stempel legt eine leere Stammdaten-Zeile an -> Luecke bleibt
  v_r := estate.fn_confirm_review(jsonb_build_object('chat_id','111','person_id','erika'));
  IF NOT EXISTS (SELECT 1 FROM estate.person_records WHERE person_id='erika') THEN
    RAISE EXCEPTION 'FAIL [Fixture: confirm_review hat keine Zeile angelegt: %]', v_r; END IF;
  IF NOT EXISTS (SELECT 1 FROM estate.v_register_gaps WHERE person_id='erika' AND gap_code='person_record_missing') THEN
    RAISE EXCEPTION 'FAIL [leere Stammdaten-Zeile schliesst die Luecke still]'; END IF;
  INSERT INTO estate.funeral_preferences (person_id) VALUES ('erika');
  IF NOT EXISTS (SELECT 1 FROM estate.v_register_gaps WHERE person_id='erika' AND gap_code='funeral_missing') THEN
    RAISE EXCEPTION 'FAIL [leere Bestattungs-Zeile schliesst die Luecke still]'; END IF;

  -- echter Inhalt schliesst die Luecken
  UPDATE estate.person_records SET certificates_location = 'Ordner Urkunden, Arbeitszimmer' WHERE person_id='erika';
  UPDATE estate.funeral_preferences SET burial_type = 'feuerbestattung' WHERE person_id='erika';
  IF EXISTS (SELECT 1 FROM estate.v_register_gaps WHERE person_id='erika'
              AND gap_code IN ('person_record_missing','funeral_missing')) THEN
    RAISE EXCEPTION 'FAIL [Inhalt schliesst die Luecken nicht]'; END IF;
  RAISE NOTICE 'PASS v_register_gaps [Personen-Luecken nach Inhalt, leere Review-Zeile zaehlt nicht]';
END $$;

-- Verstorbene: keine Personen-Luecken, keine Dokument-Luecken, keine Review-Mahnung mehr (Todesfall open wie completed);
--   Vorsorgefall und abgesagter Todesfall zaehlen nicht als verstorben; offene Vertrags-Aktionen bleiben in jedem Fall.
DO $$
DECLARE
  c RECORD; v_reg INT; v_dir INT; v_rev INT; v_con INT; v_base_dir INT;
  v_fail TEXT[] := '{}';
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family','fx',NULL,'lazy',E'## P', jsonb_build_object('facts', jsonb_build_object('persons',
    jsonb_build_array(
      jsonb_build_object('person_id','erika','first_name','Erika','last_name','M','role','owner','birth_date','1980-05-20','telegram_user_id',111),
      jsonb_build_object('person_id','hans','first_name','Hans','last_name','M','role','partner','birth_date','1979-02-02')))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;
  DELETE FROM estate.person_records; DELETE FROM estate.funeral_preferences;
  INSERT INTO estate.person_records (person_id, last_reviewed_at) VALUES ('hans', now() - interval '400 days');
  INSERT INTO estate.provider_contracts (owner_person_id, provider, category) VALUES ('hans', 'Funkhaus', 'telecom');
  DELETE FROM estate.onboarding_state;
  INSERT INTO estate.onboarding_state (section_key, ord, label, status) VALUES ('documents', 1, 'Dokumente', 'completed');
  SELECT count(*) INTO v_base_dir FROM estate.v_directive_gaps WHERE person_id = 'erika';
  FOR c IN SELECT * FROM (VALUES (NULL, NULL, true), ('incapacity', 'open', true), ('death', 'cancelled', true),
                                 ('death', 'open', false), ('death', 'completed', false)) AS x(typ, stat, want) LOOP
    DELETE FROM estate.cases;
    IF c.typ IS NOT NULL THEN
      INSERT INTO estate.cases (case_type, subject_person_id, event_date, knowledge_date, bundesland, status, closed_at)
      VALUES (c.typ, 'hans', '2024-01-15', '2024-01-15', 'bayern', c.stat, CASE WHEN c.stat <> 'open' THEN now() END);
    END IF;
    SELECT count(*) INTO v_reg FROM estate.v_register_gaps WHERE person_id = 'hans' AND gap_code IN ('person_record_missing', 'funeral_missing');
    SELECT count(*) INTO v_con FROM estate.v_register_gaps WHERE person_id = 'hans' AND gap_code = 'death_action_open';
    SELECT count(*) INTO v_dir FROM estate.v_directive_gaps WHERE person_id = 'hans';
    SELECT count(*) INTO v_rev FROM jsonb_array_elements(estate.fn_advisor_review('estate')->'alerts') a WHERE a->>'metric_key' LIKE '%:hans';
    IF (v_reg, v_dir, v_rev, v_con) IS DISTINCT FROM (CASE WHEN c.want THEN 2 ELSE 0 END, CASE WHEN c.want THEN v_base_dir ELSE 0 END, CASE WHEN c.want THEN 2 ELSE 0 END, 1) THEN
      v_fail := v_fail || format('%s/%s: Stammdaten %s, Dokumente %s, Mahnungen %s, Vertraege %s', c.typ, c.stat, v_reg, v_dir, v_rev, v_con); END IF;
    IF (SELECT count(*) FROM estate.v_directive_gaps WHERE person_id = 'erika') <> v_base_dir THEN v_fail := v_fail || format('%s/%s: Erika veraendert', c.typ, c.stat); END IF;
  END LOOP;
  IF v_base_dir = 0 THEN RAISE EXCEPTION 'FAIL [Fixture ohne Dokument-Luecken]'; END IF;
  IF cardinality(v_fail) > 0 THEN RAISE EXCEPTION 'FAIL [Verstorbene ohne Luecken]: %', array_to_string(v_fail, ' ||| '); END IF;
  RAISE NOTICE 'PASS [Verstorbene: keine Personen-Luecken und Mahnungen, Vertraege bleiben]';
END $$;

ROLLBACK;
