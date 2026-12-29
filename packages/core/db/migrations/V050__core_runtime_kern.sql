-- ============================================================
-- V050 (core) — das Grundpaket läuft im Dienst: zwei Einstellungen ohne Leser
--   runtime.kern_packages: Welches Paket im Dienst läuft, steht im Manifest (runtime).
--   schedule.llm_usage_import: Die KI-Kosten übernimmt der Dienst selbst, ohne Zeitplan.
--   Re-run-sicher.
-- ============================================================
DELETE FROM core.config WHERE package = 'core' AND ((category = 'runtime' AND key = 'kern_packages') OR (category = 'schedule' AND key = 'llm_usage_import'));
-- Prüfte nur die Einstellung, die oben wegfällt.
-- squawk-ignore ban-drop-constraint
ALTER TABLE core.config DROP CONSTRAINT IF EXISTS config_kern_packages_check;
