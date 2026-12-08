-- tests/db/core/test_fn_advisor_defer_hint.sql
-- Ablehnungs-Zweige der Hinweis-Familie (packages/core/db/migrations/R__fn_advisor_hint_prompt.sql):
--   [D1] agent.fn_advisor_defer_hint: domain fehlt / leer bzw. chat_id unbrauchbar -> code invalid_input, kein Merker
--   [D2] agent.fn_advisor_defer_hint: Mitglied ohne Schreibrecht am Plan (owner_only) -> code no_permission, kein Merker;
--        derselbe Aufruf des Owners kommt an der Rechte-Pruefung vorbei (unknown_hint)
--   [D3] core.fn_prompt_answer_hint: unbekannte Option und fehlender Schluessel -> {ok:false, reason:'unknown_option'},
--        kein Merker; Gegenstueck later -> Merker gesetzt
-- Werte erfunden. BEGIN..ROLLBACK -> kein Residual-State.
BEGIN;

DO $$
DECLARE
  r      jsonb;
  v_p    jsonb;
  v_case jsonb;
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family','t',NULL,'lazy','f', jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','erika','first_name','Erika','last_name','M','role','owner','birth_date','1980-05-20','telegram_user_id',111,'language','de'),
    jsonb_build_object('person_id','lena','first_name','Lena','last_name','B','role','partner','birth_date','1985-06-21','telegram_user_id',222,'language','en')))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;
  DELETE FROM core.advisors WHERE domain = '__dh__';
  INSERT INTO core.advisors (domain, plan_context, review_fn, advisor_agent, package)
  VALUES ('__dh__', '__dh___planning', 'finance.fn_advisor_review', 'agent.dh_advisor', 'core');
  DELETE FROM core.notification_state WHERE source = 'advisor_hint';

  -- ---------- [D1] invalid_input ----------
  FOR v_case IN SELECT e FROM jsonb_array_elements(jsonb_build_array(
      jsonb_build_object('chat_id','111','key','k1'),
      jsonb_build_object('domain','  ','chat_id','111','key','k1'),
      jsonb_build_object('domain','__dh__','key','k1'),
      jsonb_build_object('domain','__dh__','chat_id','kein chat','key','k1'))) AS x(e) LOOP
    r := agent.fn_advisor_defer_hint(v_case);
    IF (r->>'ok')::boolean IS NOT FALSE OR r->>'code' IS DISTINCT FROM 'invalid_input' THEN
      RAISE EXCEPTION 'FAIL [D1 %]: erwartet code=invalid_input, got %', v_case, r; END IF;
  END LOOP;
  IF EXISTS (SELECT 1 FROM core.notification_state WHERE source = 'advisor_hint') THEN
    RAISE EXCEPTION 'FAIL [D1]: trotz ok:false Merker gesetzt'; END IF;
  RAISE NOTICE 'PASS [D1 fn_advisor_defer_hint: invalid_input ohne Merker]';

  -- ---------- [D2] no_permission ----------
  r := agent.fn_advisor_defer_hint(jsonb_build_object('domain','__dh__','chat_id','222','key','k1'));
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'code' IS DISTINCT FROM 'no_permission' THEN
    RAISE EXCEPTION 'FAIL [D2 Mitglied]: erwartet code=no_permission, got %', r; END IF;
  IF EXISTS (SELECT 1 FROM core.notification_state WHERE source = 'advisor_hint') THEN
    RAISE EXCEPTION 'FAIL [D2]: trotz ok:false Merker gesetzt'; END IF;
  r := agent.fn_advisor_defer_hint(jsonb_build_object('domain','__dh__','chat_id','111','key','k1'));
  IF r->>'code' IS DISTINCT FROM 'unknown_hint' THEN
    RAISE EXCEPTION 'FAIL [D2 Owner]: erwartet die Rechte-Pruefung bestanden (unknown_hint), got %', r; END IF;
  RAISE NOTICE 'PASS [D2 fn_advisor_defer_hint: Mitglied -> no_permission ohne Merker, Owner kommt durch]';

  -- ---------- [D3] fn_prompt_answer_hint ----------
  v_p := jsonb_build_object('id', 1, 'agent', 'agent.dh_advisor', 'payload',
           jsonb_build_object('domain', '__dh__', 'key', 'k1', 'summary', 'x'));
  r := core.fn_prompt_answer_hint(jsonb_build_object('prompt', v_p, 'key', 'bogus', 'chat_id', '111', 'lang', 'de'));
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'reason' IS DISTINCT FROM 'unknown_option' THEN
    RAISE EXCEPTION 'FAIL [D3 unbekannte Option]: %', r; END IF;
  r := core.fn_prompt_answer_hint(jsonb_build_object('prompt', v_p, 'chat_id', '111', 'lang', 'de'));
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'reason' IS DISTINCT FROM 'unknown_option' THEN
    RAISE EXCEPTION 'FAIL [D3 Schluessel fehlt]: %', r; END IF;
  IF EXISTS (SELECT 1 FROM core.notification_state WHERE source = 'advisor_hint') THEN
    RAISE EXCEPTION 'FAIL [D3]: trotz ok:false Merker gesetzt'; END IF;
  r := core.fn_prompt_answer_hint(jsonb_build_object('prompt', v_p, 'key', 'later', 'chat_id', '111', 'lang', 'de'));
  IF (r->>'ok')::boolean IS NOT TRUE
     OR NOT EXISTS (SELECT 1 FROM core.notification_state WHERE source = 'advisor_hint' AND key = '__dh__:k1') THEN
    RAISE EXCEPTION 'FAIL [D3 later]: erwartet ok=true mit Merker, got %', r; END IF;
  RAISE NOTICE 'PASS [D3 fn_prompt_answer_hint: unknown_option ohne Merker, later setzt ihn]';
END $$;

ROLLBACK;
