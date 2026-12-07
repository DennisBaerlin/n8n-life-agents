-- ============================================================
-- fn_amount_within_tolerance (READ, STABLE) -- gilt ein Betrag als derselbe wie ein Bezugsbetrag?
--   Band +- finance.recurring_amount_tolerance_pct um p_ref (Vorzeichen egal, Grenze inklusive). Die eine Adresse fuer
--   "gleicher Betrag" beim Wiedererkennen einer Zahlung: fn_recurring_known (geteilte IBAN, Namens-Wort) und der Grabstein
--   abgelehnter Vorschlaege (fn_recurring_dismissed).
--   Eingabe: p_amount, p_ref (numeric). Rueckgabe: boolean; NULL in einem der beiden -> false.
--   Tests: tests/db/finance/test_fn_amount_within_tolerance.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_amount_within_tolerance(p_amount numeric, p_ref numeric)
RETURNS boolean LANGUAGE plpgsql STABLE AS $$
BEGIN
    IF p_amount IS NULL OR p_ref IS NULL THEN
        RETURN false;
    END IF;
    RETURN abs(abs(p_amount) - abs(p_ref))
           <= abs(p_ref) * core.fn_config_require('finance', 'finance', 'recurring_amount_tolerance_pct')::numeric / 100;
END;
$$;
