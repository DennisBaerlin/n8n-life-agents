-- ============================================================
-- V046 (finance) — zwei Funktionen ohne Aufrufer entfernen
--   fn_skip_recurring_occurrence: kein Tool, kein Cron, kein Callback ruft sie; uebersprungene Dauerauftrags-Vorkommen
--   materialisiert allein fn_reconcile_account (recurring_payment_skips).
--   fn_resolve_holding: die Positionssuche der Tools ist fn_find_holding, die Buchung nutzt fn_depot_holding_id.
--   Die R__-Dateien sind geloescht; ohne diesen DROP blieben die Funktionen in bestehenden Datenbanken stehen.
--   Frische DB = no-op. Re-run-sicher.
-- ============================================================
DROP FUNCTION IF EXISTS finance.fn_skip_recurring_occurrence(jsonb);
DROP FUNCTION IF EXISTS finance.fn_resolve_holding(int, text, text);
DROP FUNCTION IF EXISTS finance.fn_resolve_holding(int, text);
