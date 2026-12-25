-- update_last_failed.sql -- Abfrage von _doctor_last_update (doctor.sh): ist das letzte Update der letzten 7 Tage nicht glatt gelaufen,
-- seine Hilfe wie im Chat (core.fn_update_report, Befehls-Fassung), sonst leer. psql-Variablen cli, cli_tty (rt_master_cli_hint) und
-- backup (Sicherung eines offenen Updates, leer = die aus dem Auftrag gilt), can_rb (false = `rollback` kann nicht laufen, sonst leer),
-- to (Ziel eines offenen Updates, sonst leer), stand (installierte Version, leer bei offenem Update): Ist sie schon das Ziel oder
-- neuer, ist das Update inzwischen gelungen -> leer. Nach partial, auch bei dessen Wiederholung (from_version = tag), sagt
-- das Ziel selbst nichts, erst eine neuere Version.
-- Ergebnis per \gset in upd_help und per \echo: der Test liest die Variable, doctor die Ausgabe.
-- Test: tests/db/core/test_fn_update_requests.sql, Abschnitt 19 (bindet diese Datei per \ir ein).
SELECT COALESCE((
    SELECT core.fn_update_report(
               jsonb_build_object('request_id', l.id, 'phase', 'result', 'bot_up', true, 'terminal', true, 'cli', :'cli', 'cli_tty', :'cli_tty')
               || CASE WHEN :'backup' <> '' THEN jsonb_build_object('backup', :'backup') ELSE '{}'::jsonb END
               || CASE WHEN :'can_rb' = 'false' THEN jsonb_build_object('can_rb', FALSE) ELSE '{}'::jsonb END
               || CASE WHEN :'to' <> '' THEN jsonb_build_object('to', :'to') ELSE '{}'::jsonb END)->>'text'
      FROM (SELECT id, tag, from_version, outcome FROM core.update_requests
             WHERE finished_at > now() - interval '7 days'
             ORDER BY finished_at DESC, id DESC LIMIT 1) AS l
     WHERE l.outcome IN ('partial', 'held', 'failed', 'interrupted')
       AND COALESCE(core.fn_update_cmp(l.tag, :'stand'), 1) > CASE WHEN l.outcome = 'partial' OR l.from_version = l.tag THEN -1 ELSE 0 END), '') AS upd_help
\gset
\echo :upd_help
