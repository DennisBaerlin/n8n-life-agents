-- tests/db/finance/test_fn_funding_monthly_gap.sql
-- fn_funding_monthly_gap: Fehlbetrag je Monat aus einem fn_account_funding-Ergebnis (eine Rechnung fuer Fold und Berater):
-- drain = Abfluss - Zufluss + geschaetzter Alltag (nur everyday = estimated), gap = max(drain, 0). Werte erfunden.
BEGIN;
DO $$
DECLARE v JSONB; v_every NUMERIC := round(2 * finance.fn_days_per_month(), 2);
BEGIN
  v := finance.fn_funding_monthly_gap('{"monthly_in": 100, "monthly_out": -150, "everyday": "none"}');
  IF (v->>'monthly_in')::numeric <> 100 OR (v->>'monthly_out')::numeric <> 150 OR (v->>'everyday')::numeric <> 0
     OR (v->>'drain')::numeric <> 50 OR (v->>'gap')::numeric <> 50 THEN
    RAISE EXCEPTION 'FAIL [1 ohne Alltag]: %', v; END IF;
  v := finance.fn_funding_monthly_gap('{"monthly_in": 100, "monthly_out": -150, "everyday": "estimated", "everyday_per_day": -2}');
  IF (v->>'everyday')::numeric <> v_every OR (v->>'drain')::numeric <> 50 + v_every OR (v->>'gap')::numeric <> 50 + v_every THEN
    RAISE EXCEPTION 'FAIL [2 mit Alltag]: %', v; END IF;
  v := finance.fn_funding_monthly_gap('{"monthly_in": 300, "monthly_out": -150, "everyday": "none"}');
  IF (v->>'drain')::numeric <> -150 OR (v->>'gap')::numeric <> 0 THEN
    RAISE EXCEPTION 'FAIL [3 Ueberschuss -> gap 0]: %', v; END IF;
  RAISE NOTICE 'PASS fn_funding_monthly_gap [ohne/mit Alltag, Ueberschuss]';
END $$;
ROLLBACK;
