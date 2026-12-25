-- tests/db/core/test_fn_run_write.sql
-- Ein Ja, ein Schreibvorgang: core.fn_run_write_finished / agent.fn_run_settle_write / agent.fn_run_saved / agent.fn_run_get.
-- Invarianten:
--   * write_finished braucht write_started zum selben ref und einen laufenden Lauf; ein zweites scheitert
--   * settle nach einem festgehaltenen Schreibvorgang liefert dessen Rückgabe; ohne ihn gibt es den Vorgang auf, danach scheitert write_finished
--   * settle ist wiederholbar und liest auf einem beendeten Lauf nur noch
--   * saved zählt über die ganze Kette nur Schreibvorgänge mit Karte: none, all, partly
-- Das Warten auf ein noch laufendes COMMIT braucht zwei Sitzungen: provisioning/kern/test/db.test.ts.
-- BEGIN...ROLLBACK -> kein Residual-State.
BEGIN;

DO $$
DECLARE
  r jsonb; v_root uuid; v_child uuid; v_n int;
BEGIN
  v_root := (agent.fn_run_start('{"kind":"agent","name":"demo_router","chat_id":"test_write"}')->>'run_id')::uuid;
  v_child := (agent.fn_run_start(jsonb_build_object('kind', 'agent', 'name', 'demo_agent', 'chat_id', 'test_write', 'parent_run_id', v_root))->>'run_id')::uuid;

  -- ---------- write_finished ----------
  BEGIN PERFORM core.fn_run_write_finished(jsonb_build_object('run_id', v_child, 'ref', 'toolu_1', 'ok', true));
    RAISE EXCEPTION 'FAIL write_finished [ohne write_started]'; EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;
  PERFORM agent.fn_run_step(jsonb_build_object('run_id', v_child, 'kind', 'card', 'name', 'career:record_job_match', 'ref', 'toolu_1'));
  PERFORM agent.fn_run_step(jsonb_build_object('run_id', v_child, 'kind', 'write_started', 'name', 'career:record_job_match', 'ref', 'toolu_1'));
  r := agent.fn_run_get(jsonb_build_object('run_id', v_child));
  IF r->'writes' IS DISTINCT FROM '[{"ref":"toolu_1","name":"career:record_job_match","finished":false,"ok":null,"content":null}]'::jsonb THEN RAISE EXCEPTION 'FAIL get [begonnen: %]', r; END IF;
  BEGIN PERFORM core.fn_run_write_finished(jsonb_build_object('run_id', v_child, 'ref', 'toolu_1'));
    RAISE EXCEPTION 'FAIL write_finished [ohne Ergebnis]'; EXCEPTION WHEN check_violation THEN NULL; END;
  r := core.fn_run_write_finished(jsonb_build_object('run_id', v_child, 'ref', 'toolu_1', 'ok', true, 'ms', 5, 'content', '{"ok":true,"job_match_id":7}'::jsonb));
  IF r IS DISTINCT FROM '{"ok":true,"seq":3}'::jsonb THEN RAISE EXCEPTION 'FAIL write_finished [%]', r; END IF;
  IF (SELECT name || ':' || ms FROM agent.run_steps WHERE run_id = v_child AND seq = 3) IS DISTINCT FROM 'career:record_job_match:5' THEN RAISE EXCEPTION 'FAIL write_finished [Name aus write_started]'; END IF;
  BEGIN PERFORM core.fn_run_write_finished(jsonb_build_object('run_id', v_child, 'ref', 'toolu_1', 'ok', true));
    RAISE EXCEPTION 'FAIL write_finished [zweimal]'; EXCEPTION WHEN unique_violation THEN NULL; END;
  RAISE NOTICE 'PASS write_finished [nur nach write_started, genau einmal, mit Ergebnis]';

  -- ---------- settle ----------
  r := agent.fn_run_settle_write(jsonb_build_object('run_id', v_child, 'ref', 'toolu_1'));
  IF r IS DISTINCT FROM '{"ok":true,"finished":true,"result_ok":true,"content":{"ok":true,"job_match_id":7}}'::jsonb THEN RAISE EXCEPTION 'FAIL settle [gespeichert: %]', r; END IF;
  PERFORM agent.fn_run_step(jsonb_build_object('run_id', v_child, 'kind', 'card', 'name', 'career:record_job_match', 'ref', 'toolu_2'));
  PERFORM agent.fn_run_step(jsonb_build_object('run_id', v_child, 'kind', 'write_started', 'name', 'career:record_job_match', 'ref', 'toolu_2'));
  FOR i IN 1..2 LOOP
    r := agent.fn_run_settle_write(jsonb_build_object('run_id', v_child, 'ref', 'toolu_2'));
    IF r IS DISTINCT FROM '{"ok":true,"finished":false}'::jsonb THEN RAISE EXCEPTION 'FAIL settle [Durchgang %: %]', i, r; END IF;
  END LOOP;
  SELECT count(*) INTO v_n FROM agent.run_steps WHERE run_id = v_child AND ref = 'toolu_2' AND kind = 'error' AND code = 'write_void';
  IF v_n <> 1 THEN RAISE EXCEPTION 'FAIL settle [% Aufgabe-Schritte statt 1]', v_n; END IF;
  BEGIN PERFORM core.fn_run_write_finished(jsonb_build_object('run_id', v_child, 'ref', 'toolu_2', 'ok', true));
    RAISE EXCEPTION 'FAIL settle [aufgegebener Schreibvorgang speichert noch]'; EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;
  BEGIN PERFORM agent.fn_run_settle_write(jsonb_build_object('run_id', gen_random_uuid(), 'ref', 'toolu_2'));
    RAISE EXCEPTION 'FAIL settle [unbekannter Lauf]'; EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;
  BEGIN PERFORM agent.fn_run_settle_write(jsonb_build_object('run_id', v_child));
    RAISE EXCEPTION 'FAIL settle [ohne ref]'; EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;
  RAISE NOTICE 'PASS settle [Rückgabe, Aufgabe einmal, danach kein write_finished]';

  -- ---------- saved über die Kette (Zeitpunkte gesetzt, now() steht in der Test-Transaktion still) ----------
  UPDATE agent.run_steps SET created_at = now() - interval '5 minutes' WHERE run_id = v_child AND ref = 'toolu_1';
  UPDATE agent.run_steps SET created_at = now() - interval '4 minutes' WHERE run_id = v_child AND ref = 'toolu_2';
  IF agent.fn_run_saved(jsonb_build_object('run_id', v_root)) IS DISTINCT FROM '{"ok":true,"saved":"partly"}'::jsonb
     OR agent.fn_run_saved(jsonb_build_object('run_id', v_child))->>'saved' IS DISTINCT FROM 'partly' THEN RAISE EXCEPTION 'FAIL saved [partly, von beiden Ebenen gleich]'; END IF;
  PERFORM agent.fn_run_step(jsonb_build_object('run_id', v_root, 'kind', 'card', 'name', 'career:record_job_match', 'ref', 'toolu_3'));
  PERFORM agent.fn_run_step(jsonb_build_object('run_id', v_root, 'kind', 'write_started', 'name', 'career:record_job_match', 'ref', 'toolu_3'));
  PERFORM core.fn_run_write_finished(jsonb_build_object('run_id', v_root, 'ref', 'toolu_3', 'ok', true));
  IF agent.fn_run_saved(jsonb_build_object('run_id', v_child))->>'saved' IS DISTINCT FROM 'all' THEN RAISE EXCEPTION 'FAIL saved [all: letzte Karte der Kette gespeichert]'; END IF;
  -- Abgelehnt von der fn (ok:false) ist nicht gespeichert; ein Schreibvorgang ohne Karte zählt nicht.
  UPDATE agent.run_steps SET ok = false WHERE kind = 'write_finished' AND run_id IN (v_root, v_child);
  PERFORM agent.fn_run_step(jsonb_build_object('run_id', v_child, 'kind', 'write_started', 'name', 'core:defer_hint', 'ref', 'toolu_4'));
  PERFORM core.fn_run_write_finished(jsonb_build_object('run_id', v_child, 'ref', 'toolu_4', 'ok', true));
  IF agent.fn_run_saved(jsonb_build_object('run_id', v_root))->>'saved' IS DISTINCT FROM 'none' THEN RAISE EXCEPTION 'FAIL saved [none]'; END IF;
  BEGIN PERFORM agent.fn_run_saved(jsonb_build_object('run_id', gen_random_uuid()));
    RAISE EXCEPTION 'FAIL saved [unbekannter Lauf]'; EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;
  RAISE NOTICE 'PASS saved [none, partly, all über beide Ebenen; ohne Karte zählt nicht]';

  -- ---------- beendeter Lauf: nur lesen ----------
  PERFORM agent.fn_run_step(jsonb_build_object('run_id', v_child, 'kind', 'write_started', 'name', 'career:record_job_match', 'ref', 'toolu_5'));
  PERFORM agent.fn_run_finish(jsonb_build_object('run_id', v_child, 'state', 'failed', 'error_code', 'write_failed'));
  SELECT count(*) INTO v_n FROM agent.run_steps WHERE run_id = v_child;
  IF agent.fn_run_settle_write(jsonb_build_object('run_id', v_child, 'ref', 'toolu_5')) IS DISTINCT FROM '{"ok":true,"finished":false}'::jsonb
     OR (SELECT count(*) FROM agent.run_steps WHERE run_id = v_child) <> v_n THEN RAISE EXCEPTION 'FAIL settle [schreibt auf einem beendeten Lauf]'; END IF;
  BEGIN PERFORM core.fn_run_write_finished(jsonb_build_object('run_id', v_child, 'ref', 'toolu_5', 'ok', true));
    RAISE EXCEPTION 'FAIL write_finished [beendeter Lauf]'; EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;

  -- ---------- get ----------
  r := agent.fn_run_get(jsonb_build_object('run_id', v_child));
  IF r->'run'->>'state' IS DISTINCT FROM 'failed' OR r->'run'->>'error_code' IS DISTINCT FROM 'write_failed' OR r->'run'->>'name' IS DISTINCT FROM 'demo_agent'
     OR r->'run'->>'finished_at' IS NULL OR r->'run' ? 'task' OR jsonb_array_length(r->'writes') <> 4
     OR r->'writes'->0 IS DISTINCT FROM '{"ref":"toolu_1","name":"career:record_job_match","finished":true,"ok":false,"content":{"ok":true,"job_match_id":7}}'::jsonb THEN RAISE EXCEPTION 'FAIL get [%]', r; END IF;
  IF agent.fn_run_get(jsonb_build_object('run_id', gen_random_uuid())) IS DISTINCT FROM '{"ok":false,"reason":"not_found"}'::jsonb
     OR agent.fn_run_get('{"run_id":"../etc"}') IS DISTINCT FROM '{"ok":false,"reason":"not_found"}'::jsonb OR agent.fn_run_get('{}')->>'reason' IS DISTINCT FROM 'not_found' THEN RAISE EXCEPTION 'FAIL get [unbekannt]'; END IF;
  RAISE NOTICE 'PASS get [Stand, Schreibvorgänge, unbekannte Kennung]';
END $$;

ROLLBACK;
