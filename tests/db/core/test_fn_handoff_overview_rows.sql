-- tests/db/core/test_fn_handoff_overview_rows.sql
-- core.fn_handoff_overview: rows = die offenen Aufgaben als Zeilen der Listen-Karte v1 (je Aufgabe die Registry-fn
-- core.advisors.handoff_item_fn). Ohne fn, ohne offene Aufgabe oder wenn die fn fuer irgendeine Aufgabe wirft: rows NULL
-- (nie ein halbes Bild), msg bleibt die Text-Fassung. Reihenfolge wie items. Werte erfunden.
BEGIN;

CREATE OR REPLACE FUNCTION finance.fn_hov_boom(p jsonb) RETURNS jsonb LANGUAGE plpgsql AS $f$
BEGIN
  IF p->>'text' = 'bumm' THEN RAISE EXCEPTION 'boom'; END IF;
  RETURN jsonb_build_object('name', p->>'text');
END $f$;

DO $$
DECLARE
  r jsonb;
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family','t',NULL,'lazy','f', jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','erika','first_name','Erika','last_name','M','role','owner','birth_date','1980-05-20','telegram_user_id',111,'language','de')))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;
  INSERT INTO core.package_registry (package, version, status) VALUES ('finance','0.1.0','active')
  ON CONFLICT (package) DO UPDATE SET status = 'active';
  DELETE FROM core.context_scopes WHERE context_name = 'financial_planning';
  DELETE FROM core.advisors;
  INSERT INTO core.advisors (domain, plan_context, review_fn, advisor_agent, package, plan_step) VALUES
    ('finance', 'financial_planning', 'finance.fn_advisor_review', 'agent.finance_advisor', 'finance', true);
  DELETE FROM agent.handoff_tasks;

  -- 0) keine offene Aufgabe: rows NULL
  UPDATE core.advisors SET handoff_item_fn = 'finance.fn_handoff_item' WHERE domain = 'finance';
  r := core.fn_handoff_overview('{"domain":"finance","chat_id":"111"}');
  IF r->'rows' IS NOT NULL AND r->'rows' <> 'null'::jsonb THEN RAISE EXCEPTION 'FAIL [0 leer]: %', r; END IF;

  INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, kind, payload, text, wanted) VALUES
    ('finance', 'finance', 'erika', 'goals_triggers', 'recurring_payment', '{}', 'Streaming eintragen',
       '{"tool":"create_recurring_payment","input":{"name":"__hov_stream__","account_name":"__hov_none__","amount":12.5,"schedule_unit":"month"}}'),
    ('finance', 'finance', 'erika', 'goals_triggers', 'other', '{}', 'Ruecklage planen', NULL);

  -- 1) ohne Registry-fn: rows NULL, Text-Fassung bleibt
  UPDATE core.advisors SET handoff_item_fn = NULL WHERE domain = 'finance';
  r := core.fn_handoff_overview('{"domain":"finance","chat_id":"111"}');
  IF (r->>'count')::int <> 2 OR r->'msg' IS NULL THEN RAISE EXCEPTION 'FAIL [1 Text]: %', r; END IF;
  IF r->'rows' IS NOT NULL AND r->'rows' <> 'null'::jsonb THEN RAISE EXCEPTION 'FAIL [1 rows ohne fn]: %', r; END IF;

  -- 2) mit fn: je offener Aufgabe eine Zeile, Reihenfolge wie items, Name nur aus wanted bzw. Aufgaben-Text
  UPDATE core.advisors SET handoff_item_fn = 'finance.fn_handoff_item' WHERE domain = 'finance';
  r := core.fn_handoff_overview('{"domain":"finance","chat_id":"111"}');
  IF jsonb_array_length(r->'rows') <> 2 THEN RAISE EXCEPTION 'FAIL [2 Anzahl]: %', r; END IF;
  IF r->'rows'->0->>'name' <> '__hov_stream__' OR r->'rows'->1->>'name' <> 'Ruecklage planen' THEN RAISE EXCEPTION 'FAIL [2 Namen/Reihenfolge]: %', r; END IF;
  IF r->'msg' IS NULL THEN RAISE EXCEPTION 'FAIL [2 msg bleibt]: %', r; END IF;

  -- 3) fn wirft fuer eine Aufgabe: rows NULL (nie ein halbes Bild)
  UPDATE core.advisors SET handoff_item_fn = 'finance.fn_hov_boom' WHERE domain = 'finance';
  UPDATE agent.handoff_tasks SET text = 'bumm' WHERE kind = 'other';
  r := core.fn_handoff_overview('{"domain":"finance","chat_id":"111"}');
  IF r->'rows' IS NOT NULL AND r->'rows' <> 'null'::jsonb THEN RAISE EXCEPTION 'FAIL [3 wirft]: %', r; END IF;
  IF (r->>'count')::int <> 2 THEN RAISE EXCEPTION 'FAIL [3 count bleibt]: %', r; END IF;

  -- 4) Registry zeigt auf eine fn, die es nicht gibt: wie ohne fn
  UPDATE core.advisors SET handoff_item_fn = 'finance.fn_gibt_es_nicht' WHERE domain = 'finance';
  r := core.fn_handoff_overview('{"domain":"finance","chat_id":"111"}');
  IF r->'rows' IS NOT NULL AND r->'rows' <> 'null'::jsonb THEN RAISE EXCEPTION 'FAIL [4 unbekannte fn]: %', r; END IF;

  RAISE NOTICE 'PASS [handoff_overview_rows]';
END $$;

ROLLBACK;
