-- tests/db/core/test_fn_jsonb_list.sql
-- core.fn_jsonb_list und die Aufrufer, die seinen Wurf als korrigierbare Ablehnung zurueckgeben:
--   [J1] Array unveraendert; JSON-String eines Arrays geparst; '' / JSON-null / SQL-NULL -> []
--   [J2] Nicht-Array (Objekt, Zahl, String eines Objekts) -> RAISE
--   [J3] agent.fn_advisor_save_section: open_points bzw. resolves kein Array -> {ok:false}, kein Entwurf angelegt
--   [J4] agent.fn_advisor_record_check_findings: findings kein Array -> code invalid_finding, keine Zeile
--   [J5] core.fn_create_choice_prompt: options kein Array -> code invalid_choices, keine Zeile
-- Werte erfunden. BEGIN..ROLLBACK -> kein Residual-State.
BEGIN;

DO $$
DECLARE
  r      jsonb;
  v_bad  jsonb;
  v_hit  boolean;
  v_plan int;
  v_st   jsonb;
BEGIN
  -- ---------- [J1] ----------
  IF core.fn_jsonb_list('["a","b"]'::jsonb) IS DISTINCT FROM '["a","b"]'::jsonb
     OR core.fn_jsonb_list(to_jsonb('["a","b"]'::text)) IS DISTINCT FROM '["a","b"]'::jsonb
     OR core.fn_jsonb_list(to_jsonb(''::text)) IS DISTINCT FROM '[]'::jsonb
     OR core.fn_jsonb_list(to_jsonb('  '::text)) IS DISTINCT FROM '[]'::jsonb
     OR core.fn_jsonb_list('null'::jsonb) IS DISTINCT FROM '[]'::jsonb
     OR core.fn_jsonb_list(NULL) IS DISTINCT FROM '[]'::jsonb THEN
    RAISE EXCEPTION 'FAIL [J1]: Array/String/leer/null falsch normalisiert';
  END IF;
  RAISE NOTICE 'PASS [J1 Array, JSON-String, leer, null]';

  -- ---------- [J2] ----------
  FOR v_bad IN SELECT e FROM jsonb_array_elements('[{"a":1}, 5, "{\"a\":1}", true]'::jsonb) e LOOP
    v_hit := false;
    BEGIN
      PERFORM core.fn_jsonb_list(v_bad);
    EXCEPTION WHEN OTHERS THEN
      v_hit := true;
    END;
    IF NOT v_hit THEN RAISE EXCEPTION 'FAIL [J2 %]: erwartet RAISE', v_bad; END IF;
  END LOOP;
  RAISE NOTICE 'PASS [J2 Nicht-Array -> RAISE]';

  -- ---------- Vorbereitung Berater-Entwurf ----------
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family','t',NULL,'lazy','f', jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','erika','first_name','Erika','last_name','M','role','owner','birth_date','1980-05-20','telegram_user_id',111,'language','de')))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;
  DELETE FROM core.advisors WHERE domain = '__jl__';
  INSERT INTO core.advisors (domain, plan_context, review_fn, advisor_agent, package, stages) VALUES
    ('__jl__', '__jl___planning', 'finance.fn_advisor_review', 'agent.jl_advisor', 'core',
     '[{"key":"all","sections":["debts_loans","emergency_reserve","goals_triggers"]}]');
  DELETE FROM agent.advisor_plans WHERE domain = '__jl__';
  DELETE FROM agent.chat_prompts;

  -- ---------- [J3] fn_advisor_save_section ----------
  r := agent.fn_advisor_save_section(jsonb_build_object('domain','__jl__','chat_id','111','section_key','emergency_reserve',
         'topic','Notgroschen','section_content','Drei Monatsausgaben auf Tagesgeld.','open_points', jsonb_build_object('a', 1)));
  IF (r->>'ok')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [J3 open_points Objekt]: %', r; END IF;
  r := agent.fn_advisor_save_section(jsonb_build_object('domain','__jl__','chat_id','111','section_key','emergency_reserve',
         'topic','Notgroschen','section_content','Drei Monatsausgaben auf Tagesgeld.','resolves', '{"a":1}'));
  IF (r->>'ok')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [J3 resolves String eines Objekts]: %', r; END IF;
  IF EXISTS (SELECT 1 FROM agent.advisor_plans WHERE domain = '__jl__') THEN
    RAISE EXCEPTION 'FAIL [J3]: trotz ok:false Entwurf angelegt'; END IF;
  -- Gegenstueck: Listen als JSON-String werden angenommen
  r := agent.fn_advisor_save_section(jsonb_build_object('domain','__jl__','chat_id','111','section_key','emergency_reserve',
         'topic','Notgroschen','section_content','Drei Monatsausgaben auf Tagesgeld.','open_points', '["Konto waehlen"]'));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [J3 JSON-String]: %', r; END IF;
  v_plan := (r->>'plan_id')::int;
  SELECT interview_state INTO v_st FROM agent.advisor_plans WHERE id = v_plan;
  RAISE NOTICE 'PASS [J3 fn_advisor_save_section: Nicht-Array -> ok:false ohne Entwurf, JSON-String ok]';

  -- ---------- [J4] fn_advisor_record_check_findings ----------
  r := agent.fn_advisor_record_check_findings(jsonb_build_object('domain','__jl__','chat_id','111',
         'findings', jsonb_build_object('category','missing')));
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'code' IS DISTINCT FROM 'invalid_finding' THEN
    RAISE EXCEPTION 'FAIL [J4 findings Objekt]: erwartet code=invalid_finding, got %', r; END IF;
  r := agent.fn_advisor_record_check_findings(jsonb_build_object('domain','__jl__','chat_id','111','findings', 'kein json'));
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'code' IS DISTINCT FROM 'invalid_finding' THEN
    RAISE EXCEPTION 'FAIL [J4 findings unlesbar]: erwartet code=invalid_finding, got %', r; END IF;
  IF EXISTS (SELECT 1 FROM agent.chat_prompts)
     OR (SELECT interview_state FROM agent.advisor_plans WHERE id = v_plan) IS DISTINCT FROM v_st THEN
    RAISE EXCEPTION 'FAIL [J4]: trotz ok:false Zeile angelegt oder Entwurf veraendert'; END IF;
  RAISE NOTICE 'PASS [J4 fn_advisor_record_check_findings: Nicht-Array -> invalid_finding ohne Zeile]';

  -- ---------- [J5] fn_create_choice_prompt ----------
  r := core.fn_create_choice_prompt(jsonb_build_object('chat_id','111','agent','agent.finance_advisor',
         'options', jsonb_build_object('a','ja','b','nein')));
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'code' IS DISTINCT FROM 'invalid_choices' THEN
    RAISE EXCEPTION 'FAIL [J5 options Objekt]: erwartet code=invalid_choices, got %', r; END IF;
  r := core.fn_create_choice_prompt(jsonb_build_object('chat_id','111','agent','agent.finance_advisor','options', 'ja, nein'));
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'code' IS DISTINCT FROM 'invalid_choices' THEN
    RAISE EXCEPTION 'FAIL [J5 options Klartext]: erwartet code=invalid_choices, got %', r; END IF;
  IF EXISTS (SELECT 1 FROM agent.chat_prompts) THEN RAISE EXCEPTION 'FAIL [J5]: trotz ok:false Zeile angelegt'; END IF;
  RAISE NOTICE 'PASS [J5 fn_create_choice_prompt: Nicht-Array -> invalid_choices ohne Zeile]';
END $$;

ROLLBACK;
