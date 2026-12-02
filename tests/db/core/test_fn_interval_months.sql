-- tests/db/core/test_fn_interval_months.sql
-- agent.fn_interval_months(interval): Anzahl Monate eines Rhythmus aus reinen Monaten (1 month, 3 months, 1 year = 12),
-- sonst NULL (Tage, Stunden, Mischformen, nicht positiv, NULL). Grundlage des Anker-Tags in agent.fn_next_check.
BEGIN;

DO $$
BEGIN
  IF agent.fn_interval_months(interval '1 month') IS DISTINCT FROM 1 THEN RAISE EXCEPTION 'FAIL [1 month]'; END IF;
  IF agent.fn_interval_months(interval '3 months') IS DISTINCT FROM 3 THEN RAISE EXCEPTION 'FAIL [3 months]'; END IF;
  IF agent.fn_interval_months(interval '1 year') IS DISTINCT FROM 12 THEN RAISE EXCEPTION 'FAIL [1 year]'; END IF;
  IF agent.fn_interval_months(interval '1 year 6 months') IS DISTINCT FROM 18 THEN RAISE EXCEPTION 'FAIL [1 year 6 months]'; END IF;
  IF agent.fn_interval_months(interval '7 days') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [7 days]'; END IF;
  IF agent.fn_interval_months(interval '30 days') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [30 days sind keine Monate]'; END IF;
  IF agent.fn_interval_months(interval '12 hours') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [12 hours]'; END IF;
  IF agent.fn_interval_months(interval '1 month 5 days') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [Monat + Tage]'; END IF;
  IF agent.fn_interval_months(interval '1 month 12 hours') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [Monat + Stunden]'; END IF;
  IF agent.fn_interval_months(interval '0') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [0]'; END IF;
  IF agent.fn_interval_months(interval '-1 month') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [negativ]'; END IF;
  IF agent.fn_interval_months(NULL) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [NULL]'; END IF;
  RAISE NOTICE 'PASS fn_interval_months [reine Monate -> Anzahl, alles andere NULL]';
END $$;

ROLLBACK;
