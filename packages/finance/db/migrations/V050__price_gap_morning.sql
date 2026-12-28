-- ============================================================
-- V050 (finance) — Kurs-Luecken ziehen in die Morgen-Nachricht um (finance.fn_price_gap_morning)
--   Entfernt die Auswahl-fns und die Uhrzeit des alten Zeitplans. Die Merker finance:prices und finance:fx bleiben: was in den letzten
--   Tagen schon gemeldet wurde, kommt nicht sofort noch einmal. Re-run-sicher.
-- ============================================================
DROP FUNCTION IF EXISTS finance.fn_price_gap_claim(text);
DROP FUNCTION IF EXISTS finance.fn_feed_down_claim(text);
DELETE FROM core.config WHERE package = 'finance' AND category = 'schedule' AND key = 'remind_missing_prices';
