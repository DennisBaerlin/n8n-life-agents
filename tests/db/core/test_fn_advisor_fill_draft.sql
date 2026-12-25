-- tests/db/core/test_fn_advisor_fill_draft.sql
-- agent.fn_advisor_fill_draft / fn_advisor_fill_state: ein Entwurf wird genau einmal aus dem gueltigen Plan aufgefuellt.
--   * alter Entwurf ohne base_plan_id: Fehlendes kommt dazu, Vorhandenes bleibt, Bloecke nicht doppelt, nur uebernommene
--     Punkt-Nummern wandern; Alt-Text wird Thema, sobald eine Seite Themen hat; seine Vormerkungen werden planned;
--   * auch nur ueber den Publish; ohne gueltigen Plan geschieht nichts; per_user nur die eigene Person.
BEGIN;

CREATE OR REPLACE FUNCTION pg_temp.sv(p_sec text, p_topic text, p_text text, p_more jsonb DEFAULT '{}') RETURNS jsonb LANGUAGE sql AS $f$
  SELECT agent.fn_advisor_save_section(jsonb_strip_nulls(jsonb_build_object('domain','__fd__','chat_id','111','section_key',p_sec,'topic',p_topic,'section_content',p_text)) || p_more) $f$;
CREATE OR REPLACE FUNCTION pg_temp.pub() RETURNS jsonb LANGUAGE sql AS $f$
  SELECT agent.fn_advisor_publish_plan('{"domain":"__fd__","chat_id":"111","check_findings":"[]","check_passes":1,"reminders":"[]"}') $f$;
CREATE OR REPLACE FUNCTION pg_temp.st(p_status text DEFAULT 'draft') RETURNS jsonb LANGUAGE sql AS $f$
  SELECT interview_state FROM agent.advisor_plans WHERE domain='__fd__' AND status=p_status $f$;

DO $$
DECLARE r jsonb; s jsonb; v_d int; v_a int;
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family','t',NULL,'lazy','f', jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','erika','first_name','Erika','last_name','M','role','owner','birth_date','1980-05-20','telegram_user_id',111,'language','de')))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;

  INSERT INTO core.advisors (domain, plan_context, review_fn, advisor_agent, package, plan_step)
  VALUES ('__fd__','__fd___planning','finance.fn_advisor_review','agent.finance_advisor','core',true);
  INSERT INTO agent.advisor_plans (domain, plan_name, status, version, created_at, interview_state) VALUES ('__fd__','p','active',1, now() - interval '9 days',
    '{"a":{"topics":[{"topic":"Rente","content":"alt","data":{"goal":{"x":1}},"open_points":[{"id":1,"text":"P1"}],"carried":true,"was":"Falsch"},{"topic":"Reise","content":"Reise gilt","data":{"plan":{"x":1}},"open_points":[{"id":2,"text":"P2"}]}],"data":{"goal":{"x":1},"plan":{"x":1}}},
      "b":{"content":"Alter Text B","why":"Grund B","data":{"risk":{"x":1}},"open_points":[{"id":3,"text":"P3"}]},
      "c":{"content":"Text C","data":{"keep":{"x":1}}},
      "e":{"topics":[{"topic":"E","content":"e gilt"}]}}') RETURNING id INTO v_a;
  INSERT INTO agent.advisor_plans (domain, plan_name, status, version, created_at, interview_state) VALUES ('__fd__','p','draft',2, now() - interval '5 days',
    '{"a":{"topics":[{"topic":"rente","content":"neu","open_points":[{"id":1,"text":"N1"}]},{"topic":"Mehr","content":"m","data":{"plan":{"x":2}}}],"data":{"plan":{"x":2}}},
      "b":{"topics":[{"topic":"B neu","content":"b"}]},
      "c":{"content":"C neu"},
      "e":{"content":"E als Text"}}') RETURNING id INTO v_d;
  INSERT INTO agent.handoff_tasks (domain,package,person_id,section_key,topic,kind,text,status,claimed_at,blocked_code,created_at) VALUES
    ('__fd__','core','erika','a','Reise','other','gueltig','open',NULL,NULL,now() - interval '8 days'),
    ('__fd__','core','erika','a','rente','other','neu offen','open',NULL,NULL,now() - interval '4 days'),
    ('__fd__','core','erika','a','rente','other','neu zurueck','deferred',NULL,'end_date_future',now() - interval '4 days'),
    ('__fd__','core','erika','a','rente','other','beim Eintragen zurueck','deferred',now(),'end_date_future',now() - interval '4 days'),
    ('__fd__','core','erika','a','rente','other','abgelaufen','working',now() - interval '30 days',NULL,now() - interval '4 days'),
    ('__fd__','core','erika','a','rente','other','laeuft','working',now(),NULL,now() - interval '4 days');

  r := pg_temp.sv('f','F','f');
  IF ((r->>'ok')::boolean IS NOT TRUE OR (r->>'plan_id')::int <> v_d OR (SELECT base_plan_id FROM agent.advisor_plans WHERE id = v_d) IS DISTINCT FROM v_a) IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [1]: %', r; END IF;
  s := pg_temp.st();
  IF (jsonb_path_query_array(s, '$.a.topics[*].topic') <> '["rente","Reise","Mehr"]' OR s->'a'->'topics'->0->>'content' <> 'neu' OR s->'a'->'topics'->0->>'was' <> 'Rente'
     OR s->'a'->'topics'->0 ? 'carried' OR s->'a'->'topics'->1->>'carried' <> 'true' OR s->'a'->'topics'->1->>'was' <> 'Reise') IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [1 Themen]: %', s->'a'; END IF;
  IF (s->'a'->'data' <> '{"goal":{"x":1},"plan":{"x":2}}' OR COALESCE(s->'a'->'topics'->1->'data' ? 'plan', false)) IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [1 Bloecke]: %', s->'a'; END IF;
  -- Punkt-Nummern des Entwurfs bleiben, uebernommene kommen dahinter, keine doppelt
  IF (NOT s->'a'->'topics'->0->'open_points' @> '[{"id":1,"text":"N1"},{"text":"P1"}]' OR (SELECT count(*) <> count(DISTINCT id) OR count(*) <> 4 FROM core.fn_plan_open_points(s))) IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [1 Punkte]: %', s; END IF;
  -- Alt-Text neben Themen: eigenes Thema samt Warum, Zahlen, Punkt
  IF (jsonb_array_length(s->'b'->'topics') <> 2 OR NOT s->'b'->'topics' @> '[{"content":"Alter Text B","why":"Grund B","data":{"risk":{"x":1}},"was":"","carried":true}]' OR s->'b' ? 'content') IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [1 Alt-Text]: %', s->'b'; END IF;
  IF (jsonb_array_length(s->'e'->'topics') <> 2 OR NOT s->'e'->'topics' @> '[{"content":"E als Text"},{"content":"e gilt","carried":true}]') IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [1 Entwurfs-Text]: %', s->'e'; END IF;
  IF (s->'c'->>'content' <> 'C neu' OR s->'c'->'data' <> '{"keep":{"x":1}}') IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [1 Text gegen Text]: %', s->'c'; END IF;
  IF ((SELECT jsonb_object_agg(text, status) FROM agent.handoff_tasks WHERE domain = '__fd__')
     <> '{"gueltig":"open","neu offen":"planned","neu zurueck":"planned","beim Eintragen zurueck":"deferred","abgelaufen":"planned","laeuft":"working"}') IS NOT FALSE THEN
    RAISE EXCEPTION 'FAIL [1 Vormerkungen]: %', (SELECT jsonb_object_agg(text, status) FROM agent.handoff_tasks WHERE domain = '__fd__'); END IF;
  RAISE NOTICE 'PASS [1 alter Entwurf]';
  -- im Entwurf geaenderter Abschnitts-Text wird beim ersten Thema ebenfalls ein Thema statt aus dem Plan zu fallen
  r := pg_temp.sv('c','C Thema','c');
  IF (jsonb_array_length(r->'topics') <> 2 OR NOT pg_temp.st()->'c'->'topics' @> '[{"content":"C neu","was":"","data":{"keep":{"x":1}}}]' OR pg_temp.st()->'c' ? 'legacy_content') IS NOT FALSE THEN
    RAISE EXCEPTION 'FAIL [1b]: %', pg_temp.st()->'c'; END IF;

  -- 2) nur einmal: ein gestrichenes Thema kommt nicht zurueck
  PERFORM pg_temp.sv('a','Reise','weg','{"remove":true}');
  PERFORM agent.fn_advisor_fill_draft(v_d);
  IF (pg_temp.st()->'a'->'topics' @> '[{"topic":"Reise"}]') IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [2]'; END IF;
  r := pg_temp.pub(); IF ((r->>'ok')::boolean IS NOT TRUE) IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [2 publish]: %', r; END IF;
  RAISE NOTICE 'PASS [2 nur einmal]';

  -- 3) nur ueber den Publish: der gespeicherte Text enthaelt die uebernommenen Teile
  DELETE FROM agent.handoff_tasks WHERE domain = '__fd__';
  INSERT INTO agent.advisor_plans (domain, plan_name, status, version, interview_state) VALUES ('__fd__','p','draft',3,'{"f":{"topics":[{"topic":"F","content":"F geaendert"}]}}');
  r := pg_temp.pub();
  IF ((r->>'ok')::boolean IS NOT TRUE OR (SELECT plan_md NOT LIKE '%Alter Text B%' OR plan_md NOT LIKE '%F geaendert%' FROM agent.advisor_plans WHERE domain = '__fd__' AND status = 'active')) IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [3]: %', r; END IF;
  RAISE NOTICE 'PASS [3 nur Publish]';

  -- 4) ohne gueltigen Plan bleibt alles wie es ist
  DELETE FROM agent.advisor_plans WHERE domain = '__fd__';
  INSERT INTO agent.advisor_plans (domain, plan_name, status, version, interview_state) VALUES ('__fd__','p','draft',1,'{"x":{"content":"X"}}') RETURNING id INTO v_d;
  INSERT INTO agent.handoff_tasks (domain,package,person_id,section_key,kind,text) VALUES ('__fd__','core','erika','x','other','t');
  PERFORM agent.fn_advisor_fill_draft(v_d);
  IF (pg_temp.st() <> '{"x":{"content":"X"}}' OR (SELECT status FROM agent.handoff_tasks WHERE domain = '__fd__') <> 'open') IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [4]: %', pg_temp.st(); END IF;
  RAISE NOTICE 'PASS [4 ohne gueltigen Plan]';
END $$;

ROLLBACK;
