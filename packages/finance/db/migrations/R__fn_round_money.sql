-- ============================================================
-- fn_round_money (READ HELPER) -- Betrag auf die Nachkommastellen seiner Waehrung runden
--   Die eine Adresse fuer jeden Betrag, der in Kontowaehrung gespeichert oder zurueckgegeben wird (EUR 2 Stellen,
--   JPY 0, KWD 3): fn_book_transaction, fn_reconcile_account, fn_reconcile_accounts_preview, fn_import_balance_targets.
--   Kurse, Prozente und EUR-Auswertungen runden weiter selbst.
--   Eingabe: p_amount, p_currency (Code aus finance.currencies). Rueckgabe: numeric; unbekannte oder fehlende
--   Waehrung -> 2 Stellen, p_amount NULL -> NULL.
-- Tests: tests/db/finance/test_fn_round_money.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_round_money(p_amount numeric, p_currency text)
RETURNS numeric LANGUAGE sql STABLE AS $$
    SELECT round(p_amount, COALESCE((SELECT c.minor_unit FROM finance.currencies c WHERE c.code = p_currency), 2));
$$;
