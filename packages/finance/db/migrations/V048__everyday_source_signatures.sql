-- ============================================================
-- V048 (finance) — alte Signaturen der Alltags-Schaetzung entfernen
--   fn_account_everyday_per_day und fn_household_everyday_month liefern mehr Felder (Herkunft des Alltags); ein neuer
--   Rueckgabetyp geht nicht per CREATE OR REPLACE. CASCADE nimmt die View account_everyday_spending mit. Alle drei
--   legen ihre R__-Dateien im selben Apply neu an. Frische DB = no-op. Re-run-sicher.
-- ============================================================
DROP FUNCTION IF EXISTS finance.fn_account_everyday_per_day(int) CASCADE;
DROP FUNCTION IF EXISTS finance.fn_household_everyday_month();
