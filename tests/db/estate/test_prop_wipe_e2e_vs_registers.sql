-- tests/db/estate/test_prop_wipe_e2e_vs_registers.sql
-- Eigenschafts-Test des Nachlass-Aufraeumens nach Testlaeufen gegen Register-Uebersicht und Luecken-Bericht.
--   W1 Testeintraege dazu, aufraeumen = Ausgangsstand beider Lese-Seiten
--   W2 Mit Lauf-Kennung bleibt der andere Lauf stehen
--   W3 Ereignisfaelle tragen keinen Marker und gehen immer ganz
-- Namen erfunden.
BEGIN;

INSERT INTO agent.core_contexts (name, description, load_strategy, content, metadata)
VALUES ('family', 'Eigenschaft', 'lazy', E'## Haushalt', jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
  jsonb_build_object('person_id','mia','first_name','Mia','last_name','Test','role','owner','birth_date','1980-05-20','telegram_user_id',111),
  jsonb_build_object('person_id','ole','first_name','Ole','last_name','Test','role','partner','birth_date','1979-02-02','telegram_user_id',222)))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;

CREATE FUNCTION pg_temp.sicht() RETURNS text LANGUAGE sql AS $f$
  SELECT estate.fn_render_estate_overview('estate_overview') || E'\n' || estate.fn_gap_report()::text;
$f$;

CREATE FUNCTION pg_temp.eintraege(p_mark text, p_doc text) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE v_place bigint;
BEGIN
  INSERT INTO estate.storage_places (name, kind) VALUES (p_mark || ' Ordner', 'folder') RETURNING id INTO v_place;
  INSERT INTO estate.directives (doc_type, doc_status, storage_place_id) VALUES (p_doc, 'exists', v_place);
  INSERT INTO estate.contacts (role, name) VALUES ('notary', p_mark || ' Kanzlei');
  INSERT INTO estate.provider_contracts (category, provider) VALUES ('telecom', p_mark || ' Funknetz');
  INSERT INTO estate.digital_accounts (category, provider) VALUES ('email', p_mark || ' Postfach');
  INSERT INTO estate.special_assets (asset_type, description) VALUES ('pet', p_mark || ' Kater');
END $f$;

DO $$
DECLARE v_base text; v_one text; v_r jsonb;
BEGIN
  PERFORM pg_temp.eintraege('Beispiel', 'testament');
  v_base := pg_temp.sicht();

  -- W1/W2
  PERFORM pg_temp.eintraege('__E2E_laufa__', 'vorsorgevollmacht');
  v_one := pg_temp.sicht();
  IF v_one = v_base THEN RAISE EXCEPTION 'FAIL W1: Testeintraege sind auf der Lese-Seite unsichtbar'; END IF;
  PERFORM pg_temp.eintraege('__E2E_laufb__', 'patientenverfuegung');
  v_r := estate.fn_clear_e2e_data('laufb');
  IF (v_r->>'estate_rows')::int <> 6 OR pg_temp.sicht() <> v_one THEN
    RAISE EXCEPTION E'FAIL W2 %:\n%\nstatt\n%', v_r, pg_temp.sicht(), v_one; END IF;
  v_r := estate.fn_clear_e2e_data();
  IF (v_r->>'estate_rows')::int <> 6 OR pg_temp.sicht() <> v_base THEN
    RAISE EXCEPTION E'FAIL W1 %:\n%\nstatt\n%', v_r, pg_temp.sicht(), v_base; END IF;

  -- W3
  v_r := estate.fn_create_case(jsonb_build_object('chat_id', '111', 'case_type', 'death', 'subject_person_id', 'ole',
          'event_date', core.fn_today() - 3, 'bundesland', 'berlin'));
  IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL W3 setup: %', v_r; END IF;
  v_r := estate.fn_clear_e2e_data('laufb');
  IF (SELECT count(*) FROM estate.cases) <> 0 OR (SELECT count(*) FROM estate.case_tasks) <> 0 THEN
    RAISE EXCEPTION 'FAIL W3: Fall blieb stehen (%)', v_r; END IF;
  IF pg_temp.sicht() <> v_base THEN
    RAISE EXCEPTION E'FAIL W3 Register veraendert:\n%\nstatt\n%', pg_temp.sicht(), v_base; END IF;

  RAISE NOTICE 'PASS prop wipe e2e vs registers';
END $$;

ROLLBACK;
