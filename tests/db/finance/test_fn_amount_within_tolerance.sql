-- tests/db/finance/test_fn_amount_within_tolerance.sql
-- fn_amount_within_tolerance: Betragsband +- finance.recurring_amount_tolerance_pct um den Bezugsbetrag, Vorzeichen egal,
-- Grenze inklusive; NULL -> false.
BEGIN;
DO $$
DECLARE v_pct NUMERIC := core.fn_config_require('finance', 'finance', 'recurring_amount_tolerance_pct')::numeric;
BEGIN
  IF NOT finance.fn_amount_within_tolerance(100, 100)
     OR NOT finance.fn_amount_within_tolerance(100 + v_pct, 100)
     OR NOT finance.fn_amount_within_tolerance(-(100 - v_pct), 100)
     OR finance.fn_amount_within_tolerance(100 + v_pct + 0.01, 100)
     OR finance.fn_amount_within_tolerance(100 - v_pct - 0.01, -100)
     OR finance.fn_amount_within_tolerance(NULL, 100) IS DISTINCT FROM false
     OR finance.fn_amount_within_tolerance(100, NULL) IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL [Band % Prozent]', v_pct; END IF;
  RAISE NOTICE 'PASS fn_amount_within_tolerance [Band inklusive, Vorzeichen egal, NULL false]';
END $$;
ROLLBACK;
