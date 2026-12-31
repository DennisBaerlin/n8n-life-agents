-- ============================================================
-- V051 (finance) — die Huelle fn_loan_balance_at entfernen
--   Sie gab nur balance aus finance.fn_loan_simulate zurueck und hat keinen Aufrufer. Im Init ist sie geloescht; ohne diesen DROP bliebe
--   sie in bestehenden Datenbanken stehen. Frische DB = no-op. Re-run-sicher.
-- ============================================================
DROP FUNCTION IF EXISTS finance.fn_loan_balance_at(numeric, numeric, jsonb, date, date, date);
