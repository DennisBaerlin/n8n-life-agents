-- tests/db/core/test_fn_handle_handoff_text.sql
-- core.fn_handle_handoff_cb, Knopf [Als Text zeigen] unter dem Bild der Eintrags-Liste (handoff:<domain>:<max>:text):
-- lesend, beansprucht nichts (jede Aufgabe steht danach wie vorher), route ist nie 'handoff' (sonst startete der Orchestrator den
-- Buchhalter), ein Mitglied ohne Schreibrecht darf ihn tippen, im Gruppenchat Toast, kaputte Formen und Mischformen werden
-- abgelehnt. Der Knopf [Jetzt eintragen] bleibt fuers Mitglied beim Toast "pflegt der Owner". Werte erfunden.
BEGIN;

DO $$
DECLARE
  r     jsonb;
  v_id  int;
  v_n   int;
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family','t',NULL,'lazy','f', jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','erika','first_name','Erika','last_name','M','role','owner','birth_date','1980-05-20','telegram_user_id',111,'language','de'),
    jsonb_build_object('person_id','lena','first_name','Lena','last_name','B','role','partner','birth_date','1985-06-21','telegram_user_id',222,'language','en')))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;
  INSERT INTO core.package_registry (package, version, status) VALUES ('finance','0.1.0','active')
  ON CONFLICT (package) DO UPDATE SET status = 'active';
  DELETE FROM core.context_scopes WHERE context_name = 'financial_planning';
  DELETE FROM core.advisors;
  INSERT INTO core.advisors (domain, plan_context, review_fn, advisor_agent, package, plan_step, gaps_fn, readiness_fn) VALUES
    ('finance', 'financial_planning', 'finance.fn_advisor_review', 'agent.finance_advisor', 'finance', true, 'finance.fn_plan_gap_count', 'finance.fn_plan_readiness');
  INSERT INTO core.ui_texts (key, lang, text, package)
  SELECT k, l, upper(l) || ':' || k, 'core'
  FROM unnest(ARRAY['core.toast.plan_private_only','core.toast.area_unavailable','core.toast.plan_owner_only',
                    'core.toast.handoff_nothing_open']) k
  CROSS JOIN (VALUES ('de'), ('en'), ('ko')) ls(l)
  ON CONFLICT (key, lang) DO UPDATE SET text = EXCLUDED.text;
  DELETE FROM agent.handoff_tasks;
  INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, kind, payload, text)
  VALUES ('finance', 'finance', 'erika', 'goals_triggers', 'other', '{}', 'Ruecklage planen') RETURNING id INTO v_id;

  -- 1) Owner im Privatchat: route handoff_text, nichts beansprucht
  r := core.fn_handle_handoff_cb(jsonb_build_object('data', 'handoff:finance:' || v_id || ':text', 'chat_id', '111', 'chat_type', 'private'));
  IF (r->>'ok')::boolean IS NOT TRUE OR r->>'route' IS DISTINCT FROM 'handoff_text' OR r->>'domain' IS DISTINCT FROM 'finance'
     OR (r->>'max_task_id')::int IS DISTINCT FROM v_id THEN RAISE EXCEPTION 'FAIL [1 route]: %', r; END IF;
  IF r->>'route' = 'handoff' OR r ? 'tasks' OR r ? 'task_ids' THEN RAISE EXCEPTION 'FAIL [1 nie handoff]: %', r; END IF;
  SELECT count(*) INTO v_n FROM agent.handoff_tasks WHERE status <> 'open';
  IF v_n <> 0 THEN RAISE EXCEPTION 'FAIL [1 beansprucht nichts]: % Aufgaben nicht offen', v_n; END IF;

  -- 2) beliebig oft (kein Claim, kein Doppeltipp-Fehler)
  r := core.fn_handle_handoff_cb(jsonb_build_object('data', 'handoff:finance:' || v_id || ':text', 'chat_id', '111', 'chat_type', 'private'));
  IF r->>'route' IS DISTINCT FROM 'handoff_text' THEN RAISE EXCEPTION 'FAIL [2 zweiter Tipp]: %', r; END IF;

  -- 3) Mitglied ohne Schreibrecht darf lesen; [Jetzt eintragen] bleibt Owner-Sache
  r := core.fn_handle_handoff_cb(jsonb_build_object('data', 'handoff:finance:' || v_id || ':text', 'chat_id', '222', 'chat_type', 'private'));
  IF r->>'route' IS DISTINCT FROM 'handoff_text' THEN RAISE EXCEPTION 'FAIL [3 Mitglied liest]: %', r; END IF;
  r := core.fn_handle_handoff_cb(jsonb_build_object('data', 'handoff:finance:' || v_id, 'chat_id', '222', 'chat_type', 'private'));
  IF r->>'reason' IS DISTINCT FROM 'owner_only' THEN RAISE EXCEPTION 'FAIL [3 Eintragen bleibt Owner]: %', r; END IF;

  -- 4) Gruppenchat: Toast, keine Route
  r := core.fn_handle_handoff_cb(jsonb_build_object('data', 'handoff:finance:' || v_id || ':text', 'chat_id', '111', 'chat_type', 'group'));
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'reason' IS DISTINCT FROM 'not_private_chat' THEN RAISE EXCEPTION 'FAIL [4 Gruppe]: %', r; END IF;

  -- 5) kaputte Formen, Mischformen, unbekannte Domain: abgelehnt
  FOREACH r IN ARRAY ARRAY[
      to_jsonb('handoff:finance:x:text'::text), to_jsonb('handoff:finance::text'::text),
      to_jsonb(('handoff:finance:' || v_id || ':text:fix')::text), to_jsonb(('handoff:finance:' || v_id || ':texts')::text),
      to_jsonb(('handoff:nowhere:' || v_id || ':text')::text)] LOOP
    IF (core.fn_handle_handoff_cb(jsonb_build_object('data', r #>> '{}', 'chat_id', '111', 'chat_type', 'private'))->>'ok')::boolean IS NOT FALSE THEN
      RAISE EXCEPTION 'FAIL [5 abgelehnt]: %', r;
    END IF;
  END LOOP;

  RAISE NOTICE 'PASS [handle_handoff_text]';
END $$;

ROLLBACK;
