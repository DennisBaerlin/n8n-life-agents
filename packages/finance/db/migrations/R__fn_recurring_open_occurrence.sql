-- ============================================================
-- fn_recurring_open_occurrence (READ, STABLE)
--   Das frueheste offene Vorkommen einer Zahlung im 90-Tage-Fenster von fn_recurring_due_open, ueber alle Glieder ihrer
--   Kette: Nach einem Betragswechsel loest der Name auf das neue Glied auf, offen ist oft noch ein Termin des alten.
--   Eingabe: id irgendeines Glieds, Stichtag. Rueckgabe: TABLE(recurring_payment_id, due_date), hoechstens eine Zeile;
--   recurring_payment_id = das Glied, dem der Termin gehoert (auf diese id wird gebucht, sein Betrag ist der geplante).
--   Leser: tool_book_recurring_occurrence.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_recurring_open_occurrence(p_rp_id int, p_until date)
RETURNS TABLE(recurring_payment_id int, due_date date)
LANGUAGE sql STABLE AS $$
    SELECT o.recurring_payment_id, o.due_date
    FROM finance.fn_recurring_due_open(p_until) o
    WHERE o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(p_rp_id))
    ORDER BY o.due_date
    LIMIT 1;
$$;
