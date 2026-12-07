-- tests/db/core/test_fn_owner_ui_text.sql
-- core.fn_owner_ui_text(key, params): fester Text in Owner-Sprache mit Platzhaltern (gleiches Ergebnis wie
--   core.fn_ui_text mit agent.fn_person_lang(NULL)); unbekannter Key -> der Key; DEFINER, PUBLIC entzogen.
--   Paket-Rollen-Perspektive: tests/db/cross/test_role_permissions.sql
BEGIN;

DO $$
DECLARE
  v_def boolean;
  v_pub boolean;
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family', 'owner_ui_text fixture', NULL, 'lazy', E'## fam',
          jsonb_build_object('managed_by','agent',
            'facts', jsonb_build_object('persons', jsonb_build_array(
              jsonb_build_object('person_id','powner','first_name','Owner','last_name','P','role','owner',
                                 'birth_date','1980-01-01','language','ko','telegram_user_id',111)))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata, content = EXCLUDED.content;

  DELETE FROM core.ui_texts WHERE key LIKE 'core.zz.%';
  INSERT INTO core.ui_texts (key, lang, text, package) VALUES
    ('core.zz.fee', 'de', 'DE {name}', 'core'),
    ('core.zz.fee', 'en', 'EN {name}', 'core'),
    ('core.zz.fee', 'ko', 'KO {name}', 'core'),
    ('core.zz.en_only', 'en', 'EN only {name}', 'core');

  -- Owner-Sprache (ko), Platzhalter gefuellt
  IF core.fn_owner_ui_text('core.zz.fee', '{"name":"Alpha"}') IS DISTINCT FROM 'KO Alpha' THEN
    RAISE EXCEPTION 'FAIL [owner-lang]: %', core.fn_owner_ui_text('core.zz.fee', '{"name":"Alpha"}'); END IF;
  -- Fallback en, ohne Parameter bleibt der Platzhalter stehen
  IF core.fn_owner_ui_text('core.zz.en_only') IS DISTINCT FROM 'EN only {name}' THEN
    RAISE EXCEPTION 'FAIL [fallback en]: %', core.fn_owner_ui_text('core.zz.en_only'); END IF;
  -- unbekannter Key -> der Key
  IF core.fn_owner_ui_text('core.zz.missing', '{"name":"x"}') IS DISTINCT FROM 'core.zz.missing' THEN
    RAISE EXCEPTION 'FAIL [unknown key]'; END IF;
  -- Owner-Sprache folgt dem Fakt
  UPDATE agent.core_contexts SET metadata = jsonb_set(metadata, '{facts,persons,0,language}', '"de"') WHERE name = 'family';
  IF core.fn_owner_ui_text('core.zz.fee', '{"name":"Beta"}') IS DISTINCT FROM 'DE Beta' THEN
    RAISE EXCEPTION 'FAIL [owner-lang de]: %', core.fn_owner_ui_text('core.zz.fee', '{"name":"Beta"}'); END IF;

  -- Haertung: DEFINER, PUBLIC ohne EXECUTE
  SELECT p.prosecdef, has_function_privilege('public', p.oid, 'EXECUTE') INTO v_def, v_pub
    FROM pg_proc p WHERE p.oid = 'core.fn_owner_ui_text(text, jsonb)'::regprocedure;
  IF NOT v_def OR v_pub THEN RAISE EXCEPTION 'FAIL [haertung]: definer=% public=%', v_def, v_pub; END IF;

  RAISE NOTICE 'PASS [core.fn_owner_ui_text]';
END $$;

ROLLBACK;
