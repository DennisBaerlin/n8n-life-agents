-- ============================================================
-- V049 (core) — die Plan-Hinweise ziehen in die Morgen-Nachricht um (core.fn_advisor_hint_due)
--   Entfernt nur die Uhrzeit des alten Tageslaufs. Die Merker advisor:* bleiben: schon Gemeldetes kommt nicht noch einmal.
--   Re-run-sicher.
-- ============================================================
DELETE FROM core.config WHERE package = 'core' AND category = 'schedule' AND key = 'drift_check';
