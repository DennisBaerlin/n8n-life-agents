-- ============================================================
-- finance.fn_period_per(p_unit, p_interval, p_days) (READ, IMMUTABLE) — Takt-Schluessel einer regelmaessigen Zahlung fuer
--   „mehr im Monat / im Quartal / im Jahr / in der Woche / je Abbuchung“ (finance.fn_price_up_per_key macht daraus den Text).
--   Eine Adresse fuer die Preis-Meldung (finance.fn_price_increases) und die Vorschlags-Liste (finance.fn_queue_recurring_group).
--   p_unit/p_interval = schedule_unit/schedule_interval, p_days = schedule_days_of_month (feste Monatstage -> kein Monatswert).
--   RUECKGABE: month | quarter | year | week | term.
--   Tests: tests/db/finance/test_fn_queue_recurring_group.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_period_per(p_unit text, p_interval int, p_days int[] DEFAULT NULL)
RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT CASE WHEN p_unit = 'month' AND COALESCE(p_interval, 1) = 1 AND p_days IS NULL THEN 'month'
                WHEN p_unit = 'month' AND p_interval = 3 THEN 'quarter'
                WHEN p_unit = 'year' AND COALESCE(p_interval, 1) = 1 THEN 'year'
                WHEN p_unit = 'week' AND COALESCE(p_interval, 1) = 1 THEN 'week'
                ELSE 'term' END;
$$;
REVOKE ALL ON FUNCTION finance.fn_period_per(text, int, int[]) FROM public;
