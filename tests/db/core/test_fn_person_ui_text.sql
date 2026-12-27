-- tests/db/core/test_fn_person_ui_text.sql
-- core.fn_person_ui_text(chat_id, parts): Saetze in der Sprache der Person hinter chat_id (unbekannt -> Owner), in Reihenfolge verbunden;
--   kein Array oder leer -> NULL; DEFINER, PUBLIC entzogen. Paket-Rollen-Perspektive: tests/db/cross/test_role_permissions.sql
BEGIN;
DO $$
DECLARE
  v_parts jsonb := '[{"key":"core.zz.b","params":{"n":"Alpha"}},{"key":"core.zz.a"}]';
  v_def boolean; v_pub boolean;
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family', 'person_ui_text fixture', NULL, 'lazy', E'## fam',
          jsonb_build_object('managed_by','agent',
            'facts', jsonb_build_object('persons', jsonb_build_array(
              jsonb_build_object('person_id','powner','first_name','Owner','last_name','P','role','owner',
                                 'birth_date','1980-01-01','language','ko','telegram_user_id',111),
              jsonb_build_object('person_id','padult','first_name','Zwei','last_name','P','role','partner',
                                 'birth_date','1981-01-01','language','de','telegram_user_id',222)))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata, content = EXCLUDED.content;
  DELETE FROM core.ui_texts WHERE key LIKE 'core.zz.%';
  INSERT INTO core.ui_texts (key, lang, text, package) VALUES
    ('core.zz.a', 'de', 'DE eins.', 'core'), ('core.zz.a', 'en', 'EN one.', 'core'), ('core.zz.a', 'ko', 'KO il.', 'core'),
    ('core.zz.b', 'de', 'DE {n}.', 'core'), ('core.zz.b', 'en', 'EN {n}.', 'core'), ('core.zz.b', 'ko', 'KO {n}.', 'core');
  IF core.fn_person_ui_text('222', v_parts) IS DISTINCT FROM 'DE Alpha. DE eins.' THEN
    RAISE EXCEPTION 'FAIL [Sprache der Person]: %', core.fn_person_ui_text('222', v_parts); END IF;
  IF core.fn_person_ui_text('999', v_parts) IS DISTINCT FROM 'KO Alpha. KO il.' OR core.fn_person_ui_text('test_x', v_parts) IS DISTINCT FROM 'KO Alpha. KO il.' THEN
    RAISE EXCEPTION 'FAIL [unbekannt -> Owner]: %', core.fn_person_ui_text('999', v_parts); END IF;
  IF core.fn_person_ui_text('222', v_parts, 'EN') IS DISTINCT FROM 'EN Alpha. EN one.' OR core.fn_person_ui_text('222', v_parts, 'none') IS DISTINCT FROM 'DE Alpha. DE eins.'
     OR core.fn_person_ui_text('222', v_parts, 'fr') IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [Sprache der Nachricht, none -> Person, nicht gepflegt -> NULL]: %', core.fn_person_ui_text('222', v_parts, 'EN'); END IF;
  IF core.fn_person_ui_text('222', '[]') IS NOT NULL OR core.fn_person_ui_text('222', NULL) IS NOT NULL OR core.fn_person_ui_text('222', '{}') IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [leer -> NULL]'; END IF;
  SELECT p.prosecdef, has_function_privilege('public', p.oid, 'EXECUTE') INTO v_def, v_pub
    FROM pg_proc p WHERE p.oid = 'core.fn_person_ui_text(text, jsonb, text)'::regprocedure;
  IF NOT v_def OR v_pub THEN RAISE EXCEPTION 'FAIL [haertung]: definer=% public=%', v_def, v_pub; END IF;
  RAISE NOTICE 'PASS [core.fn_person_ui_text]';
END $$;
ROLLBACK;
