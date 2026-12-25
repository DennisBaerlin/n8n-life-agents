-- ============================================================
-- fn_recurring_link_dates (READ HELPER, STABLE) -- die naechsten Termine eines einzelnen Glieds ab einem Tag
--   Rasterpunkte (fn_schedule_occurrences) mit max(p_from, valid_from) <= d < valid_to im Suchfenster (zwei Perioden + ein Monat ab
--   diesem Tag); ob sie gebucht sind oder das Glied laeuft, entscheidet der Aufrufer. Ein weiter entfernter Anker zaehlt nur, wenn
--   der Aufrufer ihn in p_from einrechnet.
--   Eingabe: p_rp_id (genau diese Zeile), p_from. Rueckgabe: SETOF date. Gerufen von fn_recurring_next_due, fn_recurring_first_due,
--   fn_recurring_next_open.
--   Tests: tests/db/finance/test_fn_resume_recurring_chain.sql (R13)
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_recurring_link_dates(p_rp_id int, p_from date)
RETURNS SETOF date LANGUAGE sql STABLE AS $$
    SELECT o.d
    FROM finance.recurring_payments r
    CROSS JOIN LATERAL (SELECT GREATEST(p_from, r.valid_from) AS s) f
    CROSS JOIN LATERAL finance.fn_schedule_occurrences(
        r.first_payment_date, r.schedule_interval, r.schedule_unit, r.schedule_day_of_month, r.schedule_days_of_month,
        f.s, f.s + (ceil(finance.fn_period_months(r.schedule_interval, r.schedule_unit) * 2 * 31)::int + 31)) AS o(d)
    WHERE r.id = p_rp_id AND (r.valid_to IS NULL OR o.d < r.valid_to);
$$;

-- ============================================================
-- fn_recurring_next_due (READ HELPER, STABLE)
--   Der naechste noch nicht erledigte Termin des Kopf-Glieds einer Raten-Kette ab p_on: der erste Rasterpunkt
--   (fn_schedule_occurrences, Rhythmus des Kopfs) mit d >= max(p_on, juengster erledigter Termin + 1, valid_from).
--   Ueberfaellige, noch nicht gebuchte Termine vor p_on bleiben damit beim alten Betrag (sie wurden fast sicher
--   noch zum alten Betrag abgebucht). Default-Stichtag einer Raten-/Beitragsaenderung (fn_change_owned_recurring:
--   fn_set_loan, fn_set_insurance). NULL, wenn im Suchfenster (zwei Perioden + ein Monat) kein Termin liegt.
--   Eingabe: p_rp_id (beliebiges Glied der Kette), p_on. Rueckgabe: date.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_recurring_next_due(p_rp_id int, p_on date)
RETURNS date LANGUAGE sql STABLE AS $$
    SELECT min(d) FROM finance.fn_recurring_link_dates(finance.fn_recurring_lineage_head(p_rp_id),
                                                       GREATEST(p_on, finance.fn_recurring_last_done(p_rp_id) + 1)) d;
$$;
