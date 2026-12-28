-- ============================================================
-- V009 (career) — der Stellen-Scan heisst im Zeitplan jetzt job_scan
--   Er sendet nichts mehr, seine Treffer kommen mit der Morgen-Nachricht (career.fn_morning_due); /reminders nennte sonst weiter die
--   Uhrzeit des Scans. Re-run-sicher.
-- ============================================================
DELETE FROM core.config WHERE package = 'career' AND category = 'schedule' AND key = 'score_jobs';
