-- tests/db/estate/test_fn_case_template_rows.sql
-- Der Soll-Task-Satz — Condition-Matrix (adult_subject/finance_absent/minor_children/flags),
--   fan_out je special_asset, event- vs knowledge-Anker, Snapshot-Titel. Self-contained.
BEGIN;

-- Helper: Status eines Templates aus dem Soll-Satz holen.
DO $$
DECLARE
  v_st TEXT;
  v_cnt INT;
  v_ref TEXT;
  v_due DATE;
  v_asset BIGINT;
BEGIN
  -- Fixture: Haushalt mit Partner (hans, Subjekt), Kind (kid) + Waffe von hans.
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family','fx',NULL,'lazy',E'## P', jsonb_build_object('facts', jsonb_build_object('persons',
    jsonb_build_array(
      jsonb_build_object('person_id','erika','first_name','Erika','last_name','M','role','owner','birth_date','1980-05-20','telegram_user_id',111),
      jsonb_build_object('person_id','hans','first_name','Hans','last_name','M','role','partner','birth_date','1979-02-02','telegram_user_id',222),
      jsonb_build_object('person_id','kid','first_name','Kim','last_name','M','role','child','birth_date','2012-03-10','telegram_user_id',333)))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;
  INSERT INTO estate.special_assets (owner_person_id, asset_type, description) VALUES ('hans','firearm','Jagdgewehr Merkel')
  RETURNING id INTO v_asset;

  -- ---- unconditional immediate task -> open (death) ----
  SELECT status INTO v_st FROM estate.fn_case_template_rows('death','hans','{}'::jsonb,'2024-05-10','2024-05-10','bayern')
    WHERE template_key = 'death_certificate';
  IF v_st <> 'open' THEN RAISE EXCEPTION 'FAIL [unconditional death_certificate <> open: %]', v_st; END IF;

  -- ---- finance_absent: finance nicht registriert -> open ----
  DELETE FROM core.package_registry WHERE package = 'finance';
  SELECT status INTO v_st FROM estate.fn_case_template_rows('death','hans','{}'::jsonb,'2024-05-10','2024-05-10','bayern')
    WHERE template_key = 'finance_absent_death';
  IF v_st <> 'open' THEN RAISE EXCEPTION 'FAIL [finance absent -> finance_absent_death open, got %]', v_st; END IF;
  -- finance aktiv -> not_applicable
  INSERT INTO core.package_registry (package, version, status) VALUES ('finance','0.1.0','active')
    ON CONFLICT (package) DO UPDATE SET status = 'active';
  SELECT status INTO v_st FROM estate.fn_case_template_rows('death','hans','{}'::jsonb,'2024-05-10','2024-05-10','bayern')
    WHERE template_key = 'finance_absent_death';
  IF v_st <> 'not_applicable' THEN RAISE EXCEPTION 'FAIL [finance active -> finance_absent_death n.a., got %]', v_st; END IF;
  RAISE NOTICE 'PASS [Condition finance_absent (beide Zweige)]';

  -- ---- minor_children: Haushalt hat ein Kind -> minor_children_custody open ----
  SELECT status INTO v_st FROM estate.fn_case_template_rows('death','hans','{}'::jsonb,'2024-05-10','2024-05-10','bayern')
    WHERE template_key = 'minor_children_custody';
  IF v_st <> 'open' THEN RAISE EXCEPTION 'FAIL [minor_children -> open, got %]', v_st; END IF;

  --      das einzige Kind ist selbst betroffen -> n.a. (Tod und Vorsorgefall), mit Geschwister -> open
  SELECT status INTO v_st FROM estate.fn_case_template_rows('death','kid','{}'::jsonb,'2024-05-10','2024-05-10','bayern')
    WHERE template_key = 'minor_children_custody';
  IF v_st <> 'not_applicable' THEN RAISE EXCEPTION 'FAIL [einziges Kind betroffen -> custody n.a., got %]', v_st; END IF;
  SELECT status INTO v_st FROM estate.fn_case_template_rows('incapacity','kid','{}'::jsonb,'2024-05-10','2024-05-10','bayern')
    WHERE template_key = 'minor_children_incap';
  IF v_st <> 'not_applicable' THEN RAISE EXCEPTION 'FAIL [einziges Kind betroffen -> incap n.a., got %]', v_st; END IF;
  UPDATE agent.core_contexts SET metadata = jsonb_set(metadata, '{facts,persons}', metadata->'facts'->'persons'
      || jsonb_build_array(jsonb_build_object('person_id','sib','first_name','Nora','last_name','M','role','child','birth_date','2014-04-04')))
   WHERE name = 'family';
  SELECT status INTO v_st FROM estate.fn_case_template_rows('death','kid','{}'::jsonb,'2024-05-10','2024-05-10','bayern')
    WHERE template_key = 'minor_children_custody';
  IF v_st <> 'open' THEN RAISE EXCEPTION 'FAIL [Geschwister vorhanden -> custody open, got %]', v_st; END IF;

  -- ---- adult_subject: Subjekt=Partner -> final_tax_return open; Subjekt=Kind -> n.a. ----
  SELECT status INTO v_st FROM estate.fn_case_template_rows('death','hans','{}'::jsonb,'2024-05-10','2024-05-10','bayern')
    WHERE template_key = 'final_tax_return';
  IF v_st <> 'open' THEN RAISE EXCEPTION 'FAIL [adult subject -> final_tax_return open, got %]', v_st; END IF;
  SELECT status INTO v_st FROM estate.fn_case_template_rows('death','kid','{}'::jsonb,'2024-05-10','2024-05-10','bayern')
    WHERE template_key = 'final_tax_return';
  IF v_st <> 'not_applicable' THEN RAISE EXCEPTION 'FAIL [child subject -> final_tax_return n.a., got %]', v_st; END IF;
  RAISE NOTICE 'PASS [Condition adult_subject + minor_children]';

  -- ---- flag-Condition tenant: gesetzt -> open, fehlend -> n.a. (sichtbar) ----
  SELECT status INTO v_st FROM estate.fn_case_template_rows('death','hans','{}'::jsonb,'2024-05-10','2024-05-10','bayern')
    WHERE template_key = 'tenancy';
  IF v_st <> 'not_applicable' THEN RAISE EXCEPTION 'FAIL [tenant absent -> tenancy n.a., got %]', v_st; END IF;
  SELECT status INTO v_st FROM estate.fn_case_template_rows('death','hans','{"tenant":true}'::jsonb,'2024-05-10','2024-05-10','bayern')
    WHERE template_key = 'tenancy';
  IF v_st <> 'open' THEN RAISE EXCEPTION 'FAIL [tenant flag -> tenancy open, got %]', v_st; END IF;
  RAISE NOTICE 'PASS [Condition flag tenant (n.a. sichtbar + open)]';

  -- ---- fan_out firearm: eine Task je Waffe, subject_ref='asset:<id>', Titel ergaenzt ----
  SELECT count(*), min(subject_ref) INTO v_cnt, v_ref FROM estate.fn_case_template_rows('death','hans','{}'::jsonb,'2024-05-10','2024-05-10','bayern')
    WHERE template_key = 'secure_firearms';
  IF v_cnt <> 1 OR v_ref <> ('asset:'||v_asset) THEN RAISE EXCEPTION 'FAIL [fan_out firearm: cnt=% ref=%]', v_cnt, v_ref; END IF;
  IF NOT EXISTS (SELECT 1 FROM estate.fn_case_template_rows('death','hans','{}'::jsonb,'2024-05-10','2024-05-10','bayern')
                 WHERE template_key='secure_firearms' AND title LIKE '%Jagdgewehr Merkel%') THEN
    RAISE EXCEPTION 'FAIL [fan_out Titel nicht um Beschreibung ergaenzt]'; END IF;
  -- Kein Waffen-Stub -> keine Task (nicht n.a.).
  DELETE FROM estate.special_assets WHERE id = v_asset;
  SELECT count(*) INTO v_cnt FROM estate.fn_case_template_rows('death','hans','{}'::jsonb,'2024-05-10','2024-05-10','bayern')
    WHERE template_key = 'secure_firearms';
  IF v_cnt <> 0 THEN RAISE EXCEPTION 'FAIL [fan_out ohne Stub -> keine Task, got %]', v_cnt; END IF;
  RAISE NOTICE 'PASS [fan_out je special_asset + 0-Stub-Fall]';

  -- ---- knowledge-Anker: inheritance_refusal = knowledge + 6 Wochen (nicht event) ----
  SELECT due_date INTO v_due FROM estate.fn_case_template_rows('death','hans','{}'::jsonb,'2024-01-15','2024-02-01','bayern')
    WHERE template_key = 'inheritance_refusal';
  IF v_due <> ('2024-02-01'::date + 42) THEN RAISE EXCEPTION 'FAIL [§1944 Anker=knowledge: % statt %]', v_due, ('2024-02-01'::date + 42); END IF;
  -- event-Anker: sterbefallanzeige = event + 3 Werktage (nicht knowledge).
  SELECT due_date INTO v_due FROM estate.fn_case_template_rows('death','hans','{}'::jsonb,'2024-01-15','2024-02-01','berlin')
    WHERE template_key = 'sterbefallanzeige';
  IF v_due <> estate.fn_add_business_days('2024-01-15'::date, 3, 'berlin') THEN
    RAISE EXCEPTION 'FAIL [PStG Anker=event: %]', v_due; END IF;
  RAISE NOTICE 'PASS [event- vs knowledge-Anker]';

  -- ---- Extra-Stubs (7. Parameter, nur die Preview): noch nicht angelegte Sonderfaelle zaehlen als offene Aufgabe mit
  --      Platzhalter-Ref 'new:<n>' (nie ein 'asset:'-Ref -> kann nicht versehentlich materialisiert werden). ----
  SELECT count(*) INTO v_cnt FROM estate.fn_case_template_rows('death','hans','{}'::jsonb,'2024-05-10','2024-05-10','bayern',
    '[{"asset_type":"firearm","description":"Beispiel-Waffe"},{"asset_type":"pet","description":"Beispiel-Hund"}]'::jsonb)
    WHERE status = 'open' AND subject_ref LIKE 'new:%';
  IF v_cnt <> 2 THEN RAISE EXCEPTION 'FAIL [Extra-Stubs -> zwei new:-Aufgaben, got %]', v_cnt; END IF;
  IF NOT EXISTS (SELECT 1 FROM estate.fn_case_template_rows('death','hans','{}'::jsonb,'2024-05-10','2024-05-10','bayern',
        '[{"asset_type":"firearm","description":"Beispiel-Waffe"}]'::jsonb)
      WHERE template_key = 'secure_firearms' AND subject_ref = 'new:1' AND title LIKE '%Beispiel-Waffe%') THEN
    RAISE EXCEPTION 'FAIL [Extra-Stub: Ref new:1 + Titel um Beschreibung ergaenzt]'; END IF;
  -- Ohne Extras (NULL oder 6 Argumente) wie ohne den 7. Parameter; Extras eines Typs ohne Vorlage im Falltyp liefern nichts.
  IF (SELECT count(*) FROM estate.fn_case_template_rows('death','hans','{}'::jsonb,'2024-05-10','2024-05-10','bayern', NULL))
     <> (SELECT count(*) FROM estate.fn_case_template_rows('death','hans','{}'::jsonb,'2024-05-10','2024-05-10','bayern')) THEN
    RAISE EXCEPTION 'FAIL [NULL-Extras = 6-Argument-Aufruf]'; END IF;
  IF EXISTS (SELECT 1 FROM estate.fn_case_template_rows('incapacity','hans','{}'::jsonb,'2024-05-10','2024-05-10','bayern',
        '[{"asset_type":"firearm","description":"Beispiel-Waffe"}]'::jsonb) WHERE subject_ref LIKE 'new:%') THEN
    RAISE EXCEPTION 'FAIL [Extra-Typ ohne Vorlage im Falltyp -> keine Aufgabe]'; END IF;
  RAISE NOTICE 'PASS [Extra-Stubs der Preview]';
END $$;

-- Aufgaben-Texte kommen aus dem Textkatalog in der Haushalts-Sprache (Owner), nicht als deutsches Literal aus der
-- Vorlage: Titel und Erklaerung je Sprache, fan_out-Titel mit der Beschreibung, ohne Erklaer-Key -> detail NULL.
DO $$
DECLARE v_title text; v_detail text;
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family','fx',NULL,'lazy',E'## P', jsonb_build_object('facts', jsonb_build_object('persons',
    jsonb_build_array(
      jsonb_build_object('person_id','erika','first_name','Erika','last_name','M','role','owner','birth_date','1980-05-20','telegram_user_id',111,'language','en'),
      jsonb_build_object('person_id','hans','first_name','Hans','last_name','M','role','partner','birth_date','1979-02-02','telegram_user_id',222)))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;
  INSERT INTO core.ui_texts (key, lang, text, package) VALUES
    ('estate.task.death_certificate.title',  'en', 'T-EN death certificate', 'estate'),
    ('estate.task.death_certificate.title',  'de', 'T-DE Totenschein', 'estate'),
    ('estate.task.death_certificate.detail', 'en', 'D-EN doctor', 'estate'),
    ('estate.task.secure_firearms.title',    'en', 'T-EN firearm', 'estate'),
    ('estate.task.care_pet.title',           'en', 'T-EN pet', 'estate')
  ON CONFLICT (key, lang) DO UPDATE SET text = EXCLUDED.text;
  DELETE FROM core.ui_texts WHERE key = 'estate.task.care_pet.detail';
  INSERT INTO estate.special_assets (owner_person_id, asset_type, description) VALUES ('hans','firearm','Beispiel-Flinte');
  INSERT INTO estate.special_assets (owner_person_id, asset_type, description) VALUES ('hans','pet','Beispiel-Katze');

  SELECT title, detail INTO v_title, v_detail FROM estate.fn_case_template_rows('death','hans','{}'::jsonb,'2024-05-10','2024-05-10','bayern')
   WHERE template_key = 'death_certificate';
  IF v_title IS DISTINCT FROM 'T-EN death certificate' OR v_detail IS DISTINCT FROM 'D-EN doctor' THEN
    RAISE EXCEPTION 'FAIL [Katalog-Text in Owner-Sprache en: title=%, detail=%]', v_title, v_detail; END IF;
  IF NOT EXISTS (SELECT 1 FROM estate.fn_case_template_rows('death','hans','{}'::jsonb,'2024-05-10','2024-05-10','bayern')
                  WHERE template_key = 'secure_firearms' AND title = 'T-EN firearm — Beispiel-Flinte') THEN
    RAISE EXCEPTION 'FAIL [fan_out-Titel = Katalog-Text + Beschreibung]'; END IF;
  SELECT detail INTO v_detail FROM estate.fn_case_template_rows('death','hans','{}'::jsonb,'2024-05-10','2024-05-10','bayern')
   WHERE template_key = 'care_pet' LIMIT 1;
  IF v_detail IS NOT NULL THEN RAISE EXCEPTION 'FAIL [ohne Erklaer-Key detail NULL, got %]', v_detail; END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns
              WHERE table_schema = 'estate' AND table_name = 'task_templates' AND column_name IN ('title', 'detail')) THEN
    RAISE EXCEPTION 'FAIL [task_templates traegt noch feste Texte (title/detail)]'; END IF;
  RAISE NOTICE 'PASS [Aufgaben-Texte aus dem Katalog in der Haushalts-Sprache]';
END $$;

ROLLBACK;
