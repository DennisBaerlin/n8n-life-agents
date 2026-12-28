-- ============================================================
-- V005 (estate) — die Vorsorge-Hinweise ziehen in die Morgen-Nachricht um (estate.fn_morning_due)
--   Entfernt nur die Uhrzeit des alten Laufs. Die Merker advisor:estate bleiben: schon Gemeldetes kommt nicht noch einmal.
--   Re-run-sicher.
-- ============================================================
DELETE FROM core.config WHERE package = 'estate' AND category = 'schedule' AND key = 'review_register';
