-- ============================================================
-- V046 (core) — die Uhrzeiten der alten Zeitplaene fuer Einrichtung und Beratung entfernen
--   Beide Erinnerungen kommen jetzt in der Morgen-Nachricht (schedule.morning, core.fn_morning_claim). Bliebe die Zeile stehen, nennte
--   /reminders weiter die alte Uhrzeit und `lifeagents config set` nähme eine an, die nichts bewirkt. Re-run-sicher.
-- ============================================================
DELETE FROM core.config WHERE package = 'core' AND category = 'schedule' AND key IN ('onboarding_nudge', 'advisor_resume');
