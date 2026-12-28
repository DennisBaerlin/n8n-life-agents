-- tests/db/core/test_fn_kern_status.sql
-- core.fn_kern_status: Zeitpläne und Läufe des Dienstes provisioning/kern für `doctor`. Eine Anfrage zählt einmal, auch mit Unter-Lauf.
-- Der Schalter eines Zeitplans heißt nicht immer wie der Zeitplan (core.review hängt an plan_review).
-- BEGIN...ROLLBACK -> kein Residual-State.
BEGIN;

DO $$
DECLARE r jsonb; v_root uuid;
BEGIN
  DELETE FROM agent.runs;
  DELETE FROM core.schedule_state;
  INSERT INTO core.package_registry (package, status) VALUES ('zz', 'inactive'), ('core', 'active') ON CONFLICT (package) DO UPDATE SET status = excluded.status;
  INSERT INTO core.config (package, category, key, value) VALUES ('core', 'cron_enable', 'zz_on', 'true'), ('zz', 'cron_enable', 'zz_off', 'false');
  INSERT INTO core.config (package, category, key, value) VALUES ('core', 'runtime', 'failed_window_s', '86400') ON CONFLICT (category, key) DO UPDATE SET value = excluded.value;
  INSERT INTO core.schedule_state (key, last_due_at, claimed_at, finished_at, ok, error_code) VALUES ('core.zz_job', '2026-06-01 05:00+00', '2026-06-01 05:00+00', '2026-06-01 05:01+00', false, 'http_timeout');
  INSERT INTO agent.runs (kind, name, state, error_code, started_at, finished_at) VALUES
    ('cron', 'core.demo', 'failed', 'x_y', now() - interval '2 days', now() - interval '23 hours'), ('cron', 'core.demo', 'failed', 'x_y', now() - interval '2 days', now() - interval '25 hours');
  INSERT INTO agent.runs (kind, name, state, started_at, finished_at) VALUES ('cron', 'core.demo', 'done', now() - interval '5 minutes', now());
  INSERT INTO agent.runs (kind, name, started_at) VALUES ('cron', 'core.demo', now() - interval '61 minutes'), ('cron', 'core.demo', now() - interval '59 minutes');
  INSERT INTO agent.runs (kind, name, chat_id, state, pending, snapshot, history, parked_at) VALUES ('agent', 'demo_router', '900501', 'waiting', '{"kind":"agent","tool_use_id":"t"}', '{}', '[]', now()) RETURNING run_id INTO v_root;
  INSERT INTO agent.runs (kind, name, chat_id, parent_run_id, depth, state, pending, snapshot, history, parked_at) VALUES ('agent', 'demo_agent', '900501', v_root, 1, 'waiting', '{"kind":"write","tool_use_id":"t"}', '{}', '[]', now());

  r := core.fn_kern_status('{"keys":[{"key":"zz.zz_job","enable_key":"zz_off"},{"key":"core.zz_job","enable_key":"zz_on"},{"key":"core.zz_on","enable_key":null},{"key":"core.zz_late","enable_key":"zz_unset"}]}');
  IF r IS DISTINCT FROM jsonb_build_object('ok', true, 'failed_window_h', 24, 'failed_recent', 1, 'running_over_1h', 1, 'waiting', 1, 'crons', jsonb_build_array(
       '{"key":"zz.zz_job","last_due_at":null,"finished_at":null,"ok":null,"error_code":null,"enabled":false,"package_active":false}'::jsonb,
       jsonb_build_object('key', 'core.zz_job', 'last_due_at', '2026-06-01 05:00+00'::timestamptz, 'finished_at', '2026-06-01 05:01+00'::timestamptz, 'ok', false, 'error_code', 'http_timeout', 'enabled', true, 'package_active', true),
       '{"key":"core.zz_on","last_due_at":null,"finished_at":null,"ok":null,"error_code":null,"enabled":null,"package_active":true}'::jsonb,
       '{"key":"core.zz_late","last_due_at":null,"finished_at":null,"ok":null,"error_code":null,"enabled":false,"package_active":true}'::jsonb)) THEN RAISE EXCEPTION 'FAIL status [%]', r; END IF;
  UPDATE core.config SET value = '93600' WHERE category = 'runtime' AND key = 'failed_window_s';
  r := core.fn_kern_status('{"keys":[]}');
  IF r->'crons' IS DISTINCT FROM '[]'::jsonb OR r->>'failed_recent' IS DISTINCT FROM '2' OR r->>'failed_window_h' IS DISTINCT FROM '26' THEN RAISE EXCEPTION 'FAIL status [leer, Zeitraum aus der Einstellung: %]', r; END IF;
  BEGIN PERFORM core.fn_kern_status('{}'); RAISE EXCEPTION 'FAIL status [ohne keys]'; EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;
  BEGIN PERFORM core.fn_kern_status('{"keys":["core.zz_job"]}'); RAISE EXCEPTION 'FAIL status [Zeitplan ohne Angabe des Schalters]'; EXCEPTION WHEN invalid_parameter_value THEN NULL; END;
  RAISE NOTICE 'PASS status [Schalter mit eigenem Namen, ohne Schalter, Einstellung fehlt = aus, Paket aus, Zahlen je Anfrage, Zeitraum]';
END $$;

ROLLBACK;
