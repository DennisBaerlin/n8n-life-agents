-- tests/db/core/test_fn_notify_commit.sql
-- core.fn_notify_commit: Frist weg nur bei state='fired'; mit p_ttl eine neue Frist; nach dem Einspielen ueber die alte
--   zweistellige fn gibt es genau eine (sonst waere jeder Aufruf mit zwei Parametern mehrdeutig).
BEGIN;
DO $$
BEGIN
  PERFORM core.fn_should_notify('t_commit', 'a', interval '30 minutes');
  PERFORM core.fn_notify_commit('t_commit', 'a');
  IF (SELECT expires_at FROM core.notification_state WHERE source = 't_commit' AND key = 'a') IS NOT NULL THEN RAISE EXCEPTION 'FAIL Frist'; END IF;
  IF core.fn_should_notify('t_commit', 'a', interval '30 minutes') THEN RAISE EXCEPTION 'FAIL bleibt fest'; END IF;
  INSERT INTO core.notification_state (source, key, state, expires_at) VALUES ('t_commit', 'b', 'ok', now());
  PERFORM core.fn_notify_commit('t_commit', 'b');
  IF (SELECT expires_at FROM core.notification_state WHERE source = 't_commit' AND key = 'b') IS NULL THEN RAISE EXCEPTION 'FAIL nur fired'; END IF;

  -- mit Frist: bis dahin still, danach wieder
  PERFORM core.fn_should_notify('t_commit', 'c', interval '30 minutes');
  PERFORM core.fn_notify_commit('t_commit', 'c', interval '2 days');
  IF (SELECT expires_at FROM core.notification_state WHERE source = 't_commit' AND key = 'c') IS DISTINCT FROM now() + interval '2 days' THEN RAISE EXCEPTION 'FAIL neue Frist'; END IF;
  IF core.fn_should_notify('t_commit', 'c') THEN RAISE EXCEPTION 'FAIL in der Frist gemeldet'; END IF;
  UPDATE core.notification_state SET expires_at = now() WHERE source = 't_commit' AND key = 'c';
  IF NOT core.fn_should_notify('t_commit', 'c') THEN RAISE EXCEPTION 'FAIL nach der Frist still'; END IF;
END $$;

-- Bestand: die alte Fassung liegt noch in der Datenbank, dann kommt die neue Datei
DROP FUNCTION core.fn_notify_commit(text, text, interval);
CREATE FUNCTION core.fn_notify_commit(p_source text, p_key text) RETURNS void LANGUAGE sql AS $f$ SELECT NULL::void $f$;
\ir ../../../packages/core/db/migrations/R__fn_notify_commit.sql
DO $$
BEGIN
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'core'::regnamespace AND proname = 'fn_notify_commit') <> 1 THEN RAISE EXCEPTION 'FAIL zwei Ueberladungen'; END IF;
  PERFORM core.fn_should_notify('t_commit', 'd', interval '30 minutes');
  PERFORM core.fn_notify_commit('t_commit', 'd');
  IF (SELECT expires_at FROM core.notification_state WHERE source = 't_commit' AND key = 'd') IS NOT NULL THEN RAISE EXCEPTION 'FAIL alter Aufruf nach dem Einspielen'; END IF;
END $$;
ROLLBACK;
