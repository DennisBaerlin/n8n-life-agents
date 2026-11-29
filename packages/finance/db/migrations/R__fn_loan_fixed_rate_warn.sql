-- ============================================================
-- finance.fn_loan_fixed_rate_warn(p_fixed_until date) (READ, STABLE) — endet die Zinsbindung bald?
--   true, wenn p_fixed_until in [heute, heute + finance.fixed_rate_warn_months) liegt (Config); sonst und bei
--   NULL false. Eine Regel fuer die Mini-App (finance.fn_app_screen_loans) und die Liste im Chat (finance.fn_list_card_loans).
--   RUECKGABE: boolean
--   Tests: tests/db/finance/test_fn_list_card_loans.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_loan_fixed_rate_warn(p_fixed_until date)
RETURNS boolean LANGUAGE plpgsql STABLE AS $$
BEGIN
    IF p_fixed_until IS NULL THEN
        RETURN false;
    END IF;
    RETURN p_fixed_until >= CURRENT_DATE
       AND p_fixed_until < (CURRENT_DATE + make_interval(months =>
               core.fn_config_require('finance', 'finance', 'fixed_rate_warn_months')::int))::date;
END;
$$;
