-- tests/db/finance/test_fn_funding_monthly_gap.sql
-- fn_funding_monthly_gap: Fehlbetrag je Monat aus einem fn_account_funding-Ergebnis (eine Rechnung fuer Fold und Berater):
-- drain = Abfluss - Zufluss + Alltag (everyday estimated oder account, Monatswert fertig aus fn_account_funding), gap = max(drain, 0). Werte erfunden.
BEGIN;
DO $$
DECLARE v JSONB; v_every NUMERIC := 60.88; v_src TEXT;
BEGIN
  v := finance.fn_funding_monthly_gap('{"monthly_in": 100, "monthly_out": -150, "everyday": "none"}');
  IF (v->>'monthly_in')::numeric <> 100 OR (v->>'monthly_out')::numeric <> 150 OR (v->>'everyday')::numeric <> 0
     OR (v->>'drain')::numeric <> 50 OR (v->>'gap')::numeric <> 50 THEN
    RAISE EXCEPTION 'FAIL [1 ohne Alltag]: %', v; END IF;
  FOREACH v_src IN ARRAY ARRAY['estimated', 'account'] LOOP
  v := finance.fn_funding_monthly_gap(jsonb_build_object('monthly_in', 100, 'monthly_out', -150, 'everyday', v_src, 'everyday_per_month', -v_every));
  IF (v->>'everyday')::numeric <> v_every OR (v->>'drain')::numeric <> 50 + v_every OR (v->>'gap')::numeric <> 50 + v_every THEN
    RAISE EXCEPTION 'FAIL [2 mit Alltag %]: %', v_src, v; END IF;
  END LOOP;
  v := finance.fn_funding_monthly_gap('{"monthly_in": 300, "monthly_out": -150, "everyday": "none"}');
  IF (v->>'drain')::numeric <> -150 OR (v->>'gap')::numeric <> 0 THEN
    RAISE EXCEPTION 'FAIL [3 Ueberschuss -> gap 0]: %', v; END IF;
  RAISE NOTICE 'PASS fn_funding_monthly_gap [ohne/mit Alltag, Ueberschuss]';
END $$;
ROLLBACK;
