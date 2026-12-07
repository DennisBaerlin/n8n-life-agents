-- tests/db/estate/test_prop_case_tasks_register_vs_preview.sql
-- Eigenschafts-Test der Aufgaben-Materialisierung gegen die Vorschau eines frischen Falls.
--   P1 fn_instantiate_case_tasks: die offenen Aufgaben je Phase sind genau die der Vorschau (fn_preview_case) mit
--      denselben Angaben, ein zweiter Lauf aendert nichts
--   P2 fn_delete_special_asset: danach entspricht der laufende Fall wieder der Vorschau ohne den Gegenstand,
--      tasks_closed ist die Zahl der weggefallenen offenen Aufgaben, die Register-Uebersicht nennt ihn nicht mehr
--   P3 war es die letzte offene Aufgabe, schliesst das Loeschen den Fall
-- Jeder Durchlauf im eigenen Savepoint. Personen, Gegenstaende und Daten erfunden.
BEGIN;

CREATE FUNCTION pg_temp.open_counts(p_case bigint) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT COALESCE(jsonb_object_agg(phase, cnt), '{}'::jsonb)
  FROM (SELECT phase, count(*) AS cnt FROM estate.case_tasks WHERE case_id = p_case AND status = 'open' GROUP BY phase) s;
$f$;
CREATE FUNCTION pg_temp.case_sig(p_case bigint) RETURNS text LANGUAGE sql AS $f$
  SELECT string_agg(coalesce(template_key, '-') || '/' || subject_ref || '=' || coalesce(due_date::text, 'null') || ':' || status,
                    ',' ORDER BY template_key, subject_ref)
  FROM estate.case_tasks WHERE case_id = p_case;
$f$;
-- Vorschau ohne offenen Fall der Person: der laufende Fall wird dafuer im Savepoint beiseitegelegt
CREATE FUNCTION pg_temp.preview_counts(p_args jsonb, p_case bigint) RETURNS jsonb LANGUAGE plpgsql AS $f$
DECLARE v_r jsonb;
BEGIN
  BEGIN
    UPDATE estate.cases SET status = 'cancelled', closed_at = now() WHERE id = p_case;
    v_r := estate.fn_preview_case(p_args);
    IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL Vorschau: %', v_r; END IF;
    RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
  EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
  END;
  RETURN v_r->'phase_counts';
END $f$;

DO $$
DECLARE
  v_r JSONB; v_case BIGINT; v_args JSONB; v_sig TEXT; v_type TEXT; v_flags JSONB; v_land TEXT;
  v_before INT; v_after INT; v_asset RECORD; v_text TEXT; v_n INT := 0; v_nd INT := 0; v_closed INT;
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family','fx',NULL,'lazy',E'## P', jsonb_build_object('facts', jsonb_build_object('persons',
    jsonb_build_array(
      jsonb_build_object('person_id','mia','first_name','Mia','last_name','Test','role','owner','birth_date','1980-05-20','telegram_user_id',111),
      jsonb_build_object('person_id','ole','first_name','Ole','last_name','Test','role','partner','birth_date','1979-02-02','telegram_user_id',222)))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;
  DELETE FROM estate.special_assets;
  INSERT INTO estate.special_assets (owner_person_id, asset_type, description) VALUES
    ('ole', 'vehicle', 'Probe-Lastenrad'), ('ole', 'firearm', 'Probe-Flinte'), (NULL, 'pet', 'Probe-Dackel'),
    (NULL, 'business_interest', 'Probe-Teilhabe');

  -- P1: direkt eingefuegter Fall, Aufgaben materialisiert -> Zahlen der Vorschau
  FOREACH v_type IN ARRAY ARRAY['death','incapacity'] LOOP
    FOREACH v_land IN ARRAY ARRAY['bayern','berlin'] LOOP
      FOREACH v_flags IN ARRAY ARRAY['{}','{"tenant":true,"has_will":true}','{"employed":true,"pension_relevant":false}']::jsonb[] LOOP
        v_args := jsonb_build_object('chat_id','111','case_type',v_type,'subject_person_id','ole',
          'event_date',(core.fn_today() - 4)::text,'bundesland',v_land,'flags',v_flags);
        BEGIN
          INSERT INTO estate.cases (case_type, subject_person_id, event_date, knowledge_date, bundesland, flags)
          VALUES (v_type, 'ole', core.fn_today() - 4, core.fn_today() - 4, v_land, v_flags) RETURNING id INTO v_case;
          PERFORM estate.fn_instantiate_case_tasks(v_case);
          IF pg_temp.open_counts(v_case) IS DISTINCT FROM pg_temp.preview_counts(v_args, v_case) THEN
            RAISE EXCEPTION 'FAIL P1 [% % %]: Fall % Vorschau %', v_type, v_land, v_flags,
              pg_temp.open_counts(v_case), pg_temp.preview_counts(v_args, v_case); END IF;
          v_sig := pg_temp.case_sig(v_case);
          PERFORM estate.fn_instantiate_case_tasks(v_case);
          IF pg_temp.case_sig(v_case) IS DISTINCT FROM v_sig THEN
            RAISE EXCEPTION 'FAIL P1 [% % %]: zweiter Lauf aenderte den Fall', v_type, v_land, v_flags; END IF;
          v_n := v_n + 1;

          -- P2: je Gegenstand loeschen
          FOR v_asset IN SELECT id, description, asset_type FROM estate.special_assets ORDER BY id LOOP
            BEGIN
              v_before := (SELECT count(*) FROM estate.case_tasks WHERE case_id = v_case AND status = 'open');
              v_r := estate.fn_delete_special_asset(jsonb_build_object('chat_id','111','description',v_asset.description));
              IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL P2 [%]: %', v_asset.description, v_r; END IF;
              v_after := (SELECT count(*) FROM estate.case_tasks WHERE case_id = v_case AND status = 'open');
              v_closed := (v_r->>'tasks_closed')::int;
              IF v_before - v_after <> v_closed THEN
                RAISE EXCEPTION 'FAIL P2 [% %]: tasks_closed % aber % weniger offen', v_type, v_asset.description, v_closed, v_before - v_after; END IF;
              IF EXISTS (SELECT 1 FROM estate.case_tasks WHERE case_id = v_case AND subject_ref = 'asset:' || v_asset.id AND status = 'open') THEN
                RAISE EXCEPTION 'FAIL P2 [%]: Aufgabe bleibt offen', v_asset.description; END IF;
              IF pg_temp.open_counts(v_case) IS DISTINCT FROM pg_temp.preview_counts(v_args, v_case) THEN
                RAISE EXCEPTION 'FAIL P2 [% %]: Fall % Vorschau %', v_type, v_asset.description,
                  pg_temp.open_counts(v_case), pg_temp.preview_counts(v_args, v_case); END IF;
              v_sig := pg_temp.case_sig(v_case);
              PERFORM estate.fn_instantiate_case_tasks(v_case);
              IF pg_temp.case_sig(v_case) IS DISTINCT FROM v_sig THEN
                RAISE EXCEPTION 'FAIL P2 [%]: Reconcile nach dem Loeschen aenderte den Fall', v_asset.description; END IF;
              v_text := estate.fn_render_estate_overview('estate_overview');
              IF position(v_asset.description IN v_text) > 0 THEN
                RAISE EXCEPTION 'FAIL P2 [%]: steht noch in der Uebersicht', v_asset.description; END IF;
              v_nd := v_nd + 1;
              RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
            EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
            END;
          END LOOP;
          RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
        EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
        END;
      END LOOP;
    END LOOP;
  END LOOP;

  -- P3: nur noch die Gegenstands-Aufgabe offen
  INSERT INTO estate.cases (case_type, subject_person_id, event_date, knowledge_date, bundesland)
  VALUES ('death', 'ole', core.fn_today() - 4, core.fn_today() - 4, 'bayern') RETURNING id INTO v_case;
  PERFORM estate.fn_instantiate_case_tasks(v_case);
  DELETE FROM estate.case_tasks WHERE case_id = v_case AND status = 'open' AND template_key <> 'care_pet';
  IF (SELECT count(*) FROM estate.case_tasks WHERE case_id = v_case AND status = 'open') <> 1 THEN
    RAISE EXCEPTION 'FAIL P3 setup'; END IF;
  v_r := estate.fn_delete_special_asset(jsonb_build_object('chat_id','111','description','Probe-Dackel'));
  IF (v_r->>'tasks_closed')::int <> 1 OR (SELECT status FROM estate.cases WHERE id = v_case) <> 'completed' THEN
    RAISE EXCEPTION 'FAIL P3: % Status %', v_r, (SELECT status FROM estate.cases WHERE id = v_case); END IF;

  RAISE NOTICE 'PASS prop case tasks register vs preview [P1: % Faelle, P2: % Loeschungen]', v_n, v_nd;
END $$;

ROLLBACK;
