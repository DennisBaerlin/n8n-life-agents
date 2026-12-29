-- tests/db/core/test_fn_run_overview.sql
-- agent.fn_run_overview: Läufe für `lifeagents runs`. Inhalte nur auf Wunsch, Zahl begrenzt, nichts wird geändert.
-- BEGIN...ROLLBACK -> kein Residual-State.
BEGIN;

DO $$
DECLARE r jsonb; v_root uuid; v_child uuid; v_open uuid; v_quiet uuid; v_bad uuid;
BEGIN
  DELETE FROM agent.runs;
  v_root := (agent.fn_run_start('{"kind":"agent","name":"demo_router","chat_id":"900501","task":"Auftrag"}')->>'run_id')::uuid;
  v_child := (agent.fn_run_start(jsonb_build_object('kind', 'agent', 'name', 'demo_agent', 'chat_id', '900501', 'parent_run_id', v_root))->>'run_id')::uuid;
  PERFORM agent.fn_run_step(jsonb_build_object('run_id', v_child, 'kind', 'model', 'ms', 12, 'input_tokens', 100, 'output_tokens', 7));
  PERFORM agent.fn_run_step(jsonb_build_object('run_id', v_child, 'kind', 'tool', 'name', 'demo:read', 'ok', false, 'code', 'db_42501', 'content', '{"a":1}'::jsonb));
  PERFORM agent.fn_run_finish(jsonb_build_object('run_id', v_child, 'state', 'failed', 'error_code', 'max_iterations'));
  PERFORM agent.fn_run_finish(jsonb_build_object('run_id', v_root, 'state', 'done', 'output', 'Antwort'));
  v_open := (agent.fn_run_start('{"kind":"cron","name":"core.demo"}')->>'run_id')::uuid;
  UPDATE agent.runs SET started_at = now() - CASE run_id WHEN v_root THEN interval '3 minutes' WHEN v_child THEN interval '2 minutes' ELSE interval '1 minute' END;
  UPDATE agent.runs SET finished_at = started_at + interval '1500 milliseconds' WHERE run_id = v_child;

  r := agent.fn_run_overview('{}');
  IF jsonb_path_query_array(r, '$.runs[*].run_id') IS DISTINCT FROM to_jsonb(ARRAY[v_open, v_child, v_root]) OR r->'runs'->1 IS DISTINCT FROM (
       SELECT jsonb_build_object('run_id', v_child, 'kind', 'agent', 'name', 'demo_agent', 'state', 'failed', 'error_code', 'max_iterations', 'started_at', x.started_at, 'finished_at', x.finished_at,
                                 'ms', 1500, 'steps', 2, 'parent_run_id', v_root) FROM agent.runs x WHERE x.run_id = v_child) THEN RAISE EXCEPTION 'FAIL overview [Liste: %]', r; END IF;
  IF r->'runs'->0->'ms' IS DISTINCT FROM 'null'::jsonb THEN RAISE EXCEPTION 'FAIL overview [Dauer eines offenen Laufs]'; END IF;
  IF jsonb_path_query_array(agent.fn_run_overview('{"errors":true}'), '$.runs[*].run_id') IS DISTINCT FROM to_jsonb(ARRAY[v_child]) THEN RAISE EXCEPTION 'FAIL overview [nur gescheiterte]'; END IF;

  r := agent.fn_run_overview(jsonb_build_object('run_id', v_child));
  IF r->'run' IS DISTINCT FROM agent.fn_run_overview('{}')->'runs'->1 OR r->'steps' IS DISTINCT FROM
     '[{"seq":1,"kind":"model","name":null,"ok":null,"code":null,"ms":12,"input_tokens":100,"output_tokens":7},
       {"seq":2,"kind":"tool","name":"demo:read","ok":false,"code":"db_42501","ms":null,"input_tokens":null,"output_tokens":null}]'::jsonb THEN RAISE EXCEPTION 'FAIL overview [ein Lauf: %]', r; END IF;
  r := agent.fn_run_overview(jsonb_build_object('run_id', v_root, 'content', true));
  IF r->'run'->>'task' IS DISTINCT FROM 'Auftrag' OR r->'run'->>'output' IS DISTINCT FROM 'Antwort' OR r->'steps' IS DISTINCT FROM '[]'::jsonb
     OR agent.fn_run_overview(jsonb_build_object('run_id', v_child, 'content', true))->'steps'->1->'content' IS DISTINCT FROM '{"a":1}'::jsonb THEN RAISE EXCEPTION 'FAIL overview [mit Inhalt: %]', r; END IF;
  IF agent.fn_run_overview(jsonb_build_object('run_id', gen_random_uuid())) IS DISTINCT FROM '{"ok":false,"error":"unknown_run"}'::jsonb
     OR agent.fn_run_overview('{"run_id":"abc"}') IS DISTINCT FROM '{"ok":false,"error":"unknown_run"}'::jsonb THEN RAISE EXCEPTION 'FAIL overview [unbekannt]'; END IF;

  -- Ein fertiger Zeitplan-Lauf nimmt keinen Platz weg: Er ist hier der neueste, limit 1 nennt trotzdem den davor.
  v_quiet := (agent.fn_run_start('{"kind":"cron","name":"core.demo"}')->>'run_id')::uuid;
  v_bad := (agent.fn_run_start('{"kind":"cron","name":"core.demo"}')->>'run_id')::uuid;
  PERFORM agent.fn_run_finish(jsonb_build_object('run_id', v_quiet, 'state', 'done'));
  PERFORM agent.fn_run_finish(jsonb_build_object('run_id', v_bad, 'state', 'failed', 'error_code', 'db_42501'));
  UPDATE agent.runs SET started_at = now() - interval '30 seconds' WHERE run_id = v_bad;
  IF jsonb_path_query_array(agent.fn_run_overview('{}'), '$.runs[*].run_id') IS DISTINCT FROM to_jsonb(ARRAY[v_bad, v_open, v_child, v_root])
     OR jsonb_path_query_array(agent.fn_run_overview('{"limit":1}'), '$.runs[*].run_id') IS DISTINCT FROM to_jsonb(ARRAY[v_bad])
     OR jsonb_path_query_array(agent.fn_run_overview('{"errors":true}'), '$.runs[*].run_id') IS DISTINCT FROM to_jsonb(ARRAY[v_bad, v_child])
     OR agent.fn_run_overview(jsonb_build_object('run_id', v_quiet))->'run'->>'state' IS DISTINCT FROM 'done' THEN RAISE EXCEPTION 'FAIL overview [Zeitpläne]'; END IF;

  INSERT INTO agent.runs (kind, name) SELECT 'cron', 'core.demo' FROM generate_series(1, 250);
  IF (SELECT array_agg(jsonb_array_length(agent.fn_run_overview(q)->'runs') ORDER BY o) FROM unnest(ARRAY['{}', '{"limit":0}', '{"limit":50}', '{"limit":999}']::jsonb[]) WITH ORDINALITY t(q, o))
     IS DISTINCT FROM ARRAY[20, 1, 50, 200] THEN RAISE EXCEPTION 'FAIL overview [Zahl]'; END IF;
  RAISE NOTICE 'PASS overview [Liste, gescheiterte, ein Lauf ohne und mit Inhalt, unbekannt, fertige Zeitpläne nur mit Kennung, Zahl 1 bis 200]';
END $$;

ROLLBACK;
