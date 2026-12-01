-- ============================================================
-- fn_monthly_start_slips (IMMUTABLE HELPER) — rutscht dieser Monats-Rhythmus ab diesem Starttag auf den 28.?
--   Eingabe: p_interval (check_interval des Triggers), p_start (Tag, an dem der Rhythmus beginnt: first_check, sonst heute).
--   Rueckgabe: true gdw p_interval aus ganzen Monaten besteht (1 month, 3 months, 1 year; kein Tage-/Zeitanteil, also
--   weder '7 days' noch '30 days' noch '1 month 5 days') UND der Tag von p_start nach dem 28. liegt; sonst false (auch NULL).
--   Grund: agent.fn_next_check rechnet vom VORIGEN Lauf aus (p_prev + interval * k). Ein Start am 31.01. wird 28.02.,
--   danach 28.03.: der Monatstag bleibt dauerhaft der 28. Die Create-/Set-fns lehnen so einen Start als {ok:false}
--   ab, bevor eine Karte erscheint (agent.fn_create_monitor_trigger, agent.fn_set_monitor_trigger).
--   Tests: tests/db/core/test_fn_create_monitor_trigger.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_monthly_start_slips(p_interval interval, p_start date)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
    SELECT p_interval IS NOT NULL AND p_start IS NOT NULL
       AND (extract(year FROM p_interval)::int * 12 + extract(month FROM p_interval)::int) > 0
       AND p_interval - make_interval(months => extract(year FROM p_interval)::int * 12 + extract(month FROM p_interval)::int)
           = interval '0'
       -- kuerzester Monat = Februar eines Nicht-Schaltjahres: jeder Tag bis dahin gibt es in jedem Monat
       AND extract(day FROM p_start) > extract(day FROM (date '2001-03-01' - 1));
$$;
