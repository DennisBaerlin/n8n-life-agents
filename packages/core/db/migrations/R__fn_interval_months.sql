-- ============================================================
-- fn_interval_months (IMMUTABLE HELPER) — Monate eines Rhythmus aus reinen Monaten
--   Eingabe: p_interval (check_interval eines Monitor-Triggers).
--   Rueckgabe: Anzahl Monate (1 month = 1, 3 months = 3, 1 year = 12), wenn der Rhythmus nur aus Jahren/Monaten besteht und
--   positiv ist; sonst NULL (Tage, Stunden, Mischformen wie '1 month 5 days', 0, negativ, NULL). Die eine Adresse fuer "ist das ein
--   Monats-Rhythmus": agent.fn_next_check (Anker-Tag) und die Anker-Vergabe in agent.fn_create_monitor_trigger /
--   agent.fn_set_monitor_trigger.
--   Tests: tests/db/core/test_fn_interval_months.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_interval_months(p_interval interval)
RETURNS int LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE
        WHEN m > 0 AND p_interval - make_interval(months => m) = interval '0' THEN m
    END
    FROM (SELECT extract(year FROM p_interval)::int * 12 + extract(month FROM p_interval)::int AS m) t;
$$;
