-- ============================================================
-- V048 (core) — der naechste Plan-Schritt zieht in die Morgen-Nachricht um (core.fn_plan_rollout_due)
--   Entfernt die Vorauswahl und die Uhrzeit des alten Tageslaufs. Die Merker plan_rollout bleiben: gezeigte Schritte kommen nicht noch einmal.
--   Re-run-sicher.
-- ============================================================
DROP FUNCTION IF EXISTS core.fn_plan_rollout_lagging();
DELETE FROM core.config WHERE package = 'core' AND category = 'schedule' AND key = 'plan_rollout';
