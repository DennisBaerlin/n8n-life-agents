-- tests/db/core/test_fn_schedule_state.sql
-- Termine der Zeitpläne: core.fn_schedule_sync / fn_schedule_claim / fn_schedule_finish und das Gesetz „last_due_at geht nie zurück“.
-- Invarianten:
--   * ein neuer Zeitplan beginnt jetzt; bekannte behalten ihren Stand
--   * eine Übernahme von einem anderen Ausführer (takeover) beginnt jetzt, auch bei bekanntem Stand, und holt nichts nach
--   * ein Termin wird höchstens einmal vergeben; zu früh, zu spät und unbekannt haben je einen eigenen Grund; Frist aus der Einstellung
--   * das Ergebnis gehört zum beanspruchten Termin; ein überholter Lauf überschreibt nichts
-- BEGIN...ROLLBACK -> kein Residual-State.
BEGIN;

INSERT INTO core.config (package, category, key, value, description) VALUES ('core', 'runtime', 'schedule_valid_s', '120', 'x')
ON CONFLICT (category, key) DO UPDATE SET value = excluded.value;

DO $$
DECLARE
  r jsonb; v_row core.schedule_state%ROWTYPE;
  v_due timestamptz := now() - interval '60 seconds';
  k CONSTANT text := 'zz.demo';
BEGIN
  -- ---------- sync ----------
  r := core.fn_schedule_sync('{"keys":["zz.demo","zz.other","zz.demo"]}');
  IF r IS DISTINCT FROM '{"ok":true,"added":2}'::jsonb OR (SELECT last_due_at FROM core.schedule_state WHERE key = k) IS DISTINCT FROM now() THEN RAISE EXCEPTION 'FAIL sync [neu: %]', r; END IF;
  -- Ausgangslage für das Folgende: gestern zuletzt gelaufen (Zeile neu, weil last_due_at nie zurückgeht).
  DELETE FROM core.schedule_state WHERE key = k;
  INSERT INTO core.schedule_state (key, last_due_at) VALUES (k, now() - interval '1 day');
  r := core.fn_schedule_sync('{"keys":["zz.demo","zz.other","zz.third"]}');
  IF (r->>'added')::int IS DISTINCT FROM 1 OR (SELECT last_due_at FROM core.schedule_state WHERE key = k) IS DISTINCT FROM now() - interval '1 day' THEN RAISE EXCEPTION 'FAIL sync [bekannter Stand verändert: %]', r; END IF;
  IF core.fn_schedule_sync('{"keys":[]}')->>'added' IS DISTINCT FROM '0' THEN RAISE EXCEPTION 'FAIL sync [leer]'; END IF;
  BEGIN PERFORM core.fn_schedule_sync('{}'); RAISE EXCEPTION 'FAIL sync [ohne keys]'; EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;
  BEGIN PERFORM core.fn_schedule_sync('{"keys":["ohne_paket"]}'); RAISE EXCEPTION 'FAIL sync [Schlüssel ohne Paket]'; EXCEPTION WHEN check_violation THEN NULL; END;
  RAISE NOTICE 'PASS sync [neu beginnt jetzt, bekannt bleibt]';

  -- ---------- takeover ----------
  INSERT INTO core.schedule_state (key, last_due_at, claimed_at, finished_at, ok) VALUES
    ('zz.old', now() - interval '1 day', now() - interval '1 day', now() - interval '1 day', true), ('zz.later', now() + interval '1 hour', NULL, NULL, NULL);
  r := core.fn_schedule_sync('{"keys":["zz.new","zz.old","zz.later","zz.new"],"takeover":true}');
  IF r IS DISTINCT FROM '{"ok":true,"taken":3}'::jsonb OR (SELECT jsonb_object_agg(key, last_due_at) FROM core.schedule_state WHERE key IN ('zz.new', 'zz.old', 'zz.later'))
     IS DISTINCT FROM jsonb_build_object('zz.new', now(), 'zz.old', now(), 'zz.later', now() + interval '1 hour') THEN RAISE EXCEPTION 'FAIL takeover [%]', r; END IF;
  IF NOT EXISTS (SELECT 1 FROM core.schedule_state WHERE key = 'zz.old' AND ok AND finished_at = now() - interval '1 day') THEN RAISE EXCEPTION 'FAIL takeover [letztes Ergebnis verloren]'; END IF;
  IF core.fn_schedule_claim(jsonb_build_object('key', 'zz.old', 'due_at', v_due))->>'reason' IS DISTINCT FROM 'already' THEN RAISE EXCEPTION 'FAIL takeover [Termin davor läuft noch einmal]'; END IF;
  RAISE NOTICE 'PASS takeover [neu und bekannt beginnen jetzt, spätere Zeit bleibt, nichts wird nachgeholt]';

  -- ---------- claim: Gründe ----------
  IF core.fn_schedule_claim(jsonb_build_object('key', 'zz.fremd', 'due_at', v_due)) IS DISTINCT FROM '{"ok":true,"claimed":false,"reason":"unknown_key"}'::jsonb THEN RAISE EXCEPTION 'FAIL claim [unknown_key]'; END IF;
  IF core.fn_schedule_claim(jsonb_build_object('key', k, 'due_at', now() + interval '1 second'))->>'reason' IS DISTINCT FROM 'future' THEN RAISE EXCEPTION 'FAIL claim [future]'; END IF;
  IF core.fn_schedule_claim(jsonb_build_object('key', k, 'due_at', now() - interval '121 seconds'))->>'reason' IS DISTINCT FROM 'stale' THEN RAISE EXCEPTION 'FAIL claim [stale]'; END IF;
  IF core.fn_schedule_claim(jsonb_build_object('key', k, 'due_at', now() - interval '2 days'))->>'reason' IS DISTINCT FROM 'already' THEN RAISE EXCEPTION 'FAIL claim [vor dem letzten]'; END IF;
  IF (SELECT claimed_at FROM core.schedule_state WHERE key = k) IS NOT NULL THEN RAISE EXCEPTION 'FAIL claim [abgelehnt, aber beansprucht]'; END IF;
  BEGIN PERFORM core.fn_schedule_claim(jsonb_build_object('key', k)); RAISE EXCEPTION 'FAIL claim [ohne Termin]'; EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;

  -- ---------- claim: genau einmal, dann das Ergebnis ----------
  IF core.fn_schedule_finish(jsonb_build_object('key', k, 'due_at', now() - interval '1 day', 'ok', true))->>'updated' IS DISTINCT FROM 'false' THEN RAISE EXCEPTION 'FAIL finish [nie beansprucht]'; END IF;
  IF core.fn_schedule_claim(jsonb_build_object('key', k, 'due_at', v_due)) IS DISTINCT FROM '{"ok":true,"claimed":true}'::jsonb THEN RAISE EXCEPTION 'FAIL claim [fällig]'; END IF;
  IF core.fn_schedule_claim(jsonb_build_object('key', k, 'due_at', v_due))->>'reason' IS DISTINCT FROM 'already' THEN RAISE EXCEPTION 'FAIL claim [zweimal]'; END IF;
  BEGIN PERFORM core.fn_schedule_finish(jsonb_build_object('key', k, 'due_at', v_due, 'ok', true, 'error_code', 'http_timeout')); RAISE EXCEPTION 'FAIL finish [Erfolg mit Fehler-Code]'; EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN PERFORM core.fn_schedule_finish(jsonb_build_object('key', k, 'due_at', v_due)); RAISE EXCEPTION 'FAIL finish [ohne Ergebnis]'; EXCEPTION WHEN check_violation THEN NULL; END;
  IF core.fn_schedule_finish(jsonb_build_object('key', k, 'due_at', v_due, 'ok', false, 'error_code', 'http_timeout')) IS DISTINCT FROM '{"ok":true,"updated":true}'::jsonb THEN RAISE EXCEPTION 'FAIL finish'; END IF;
  SELECT * INTO v_row FROM core.schedule_state WHERE key = k;
  IF v_row.ok IS DISTINCT FROM false OR v_row.error_code IS DISTINCT FROM 'http_timeout' OR v_row.finished_at IS NULL OR v_row.last_due_at IS DISTINCT FROM v_due THEN RAISE EXCEPTION 'FAIL finish [Zeile: %]', to_jsonb(v_row); END IF;

  -- ---------- nächster Termin leert das alte Ergebnis; der überholte Lauf schreibt nichts mehr ----------
  IF core.fn_schedule_claim(jsonb_build_object('key', k, 'due_at', v_due + interval '30 seconds'))->>'claimed' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'FAIL claim [nächster]'; END IF;
  IF core.fn_schedule_finish(jsonb_build_object('key', k, 'due_at', v_due, 'ok', true))->>'updated' IS DISTINCT FROM 'false' THEN RAISE EXCEPTION 'FAIL finish [überholter Termin]'; END IF;
  SELECT * INTO v_row FROM core.schedule_state WHERE key = k;
  IF v_row.ok IS NOT NULL OR v_row.finished_at IS NOT NULL OR v_row.error_code IS NOT NULL THEN RAISE EXCEPTION 'FAIL claim [altes Ergebnis bleibt: %]', to_jsonb(v_row); END IF;
  UPDATE core.config SET value = '20' WHERE package = 'core' AND category = 'runtime' AND key = 'schedule_valid_s';
  IF core.fn_schedule_claim(jsonb_build_object('key', k, 'due_at', now() - interval '25 seconds'))->>'reason' IS DISTINCT FROM 'stale' THEN RAISE EXCEPTION 'FAIL claim [Frist nicht aus der Einstellung]'; END IF;
  RAISE NOTICE 'PASS claim [Gründe, genau einmal, Ergebnis je Termin, Frist aus der Einstellung]';

  -- ---------- Gesetz ----------
  BEGIN UPDATE core.schedule_state SET last_due_at = v_due - interval '1 minute' WHERE key = k; RAISE EXCEPTION 'FAIL Gesetz [last_due_at zurückgesetzt]'; EXCEPTION WHEN check_violation THEN NULL; END;
  RAISE NOTICE 'PASS Gesetz [last_due_at geht nie zurück]';
END $$;

ROLLBACK;
