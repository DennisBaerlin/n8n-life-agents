-- ============================================================
-- fn_recurring_open_occurrence (READ, STABLE)
--   Das gemeinte offene Vorkommen einer Zahlung im 90-Tage-Fenster von fn_recurring_due_open, ueber alle Glieder ihrer
--   Kette: Nach einem Betragswechsel loest der Name auf das neue Glied auf, offen ist oft noch ein Termin des alten.
--   Eingabe: id irgendeines Glieds, Stichtag, p_day (optional: der vom Nutzer genannte Faelligkeitstag, Formen wie core.fn_resolve_date).
--   Rueckgabe: TABLE(recurring_payment_id, due_date, candidates), hoechstens eine Zeile, keine = nichts offen.
--   Eindeutig (ein offener Termin ohne p_day, oder p_day trifft einen): recurring_payment_id = das Glied, dem der Termin gehoert (auf
--   diese id wird gebucht, sein Betrag ist der geplante), candidates NULL. Sonst nur candidates [{due_date, amount (positiv)}], die
--   offenen Termine nach Datum: Der aelteste waere geraten, "diesen Monat 62" landete auf dem vergessenen Vormonat.
--   Leser: tool_book_recurring_occurrence. Tests: tests/db/finance/test_fn_recurring_open_occurrence.sql
-- ============================================================
DROP FUNCTION IF EXISTS finance.fn_recurring_open_occurrence(int, date);   -- mit dem dritten Parameter waere der Aufruf mehrdeutig
CREATE OR REPLACE FUNCTION finance.fn_recurring_open_occurrence(p_rp_id int, p_until date, p_day text DEFAULT NULL)
RETURNS TABLE(recurring_payment_id int, due_date date, candidates jsonb)
LANGUAGE sql STABLE AS $$
    WITH o AS (
        SELECT d.recurring_payment_id AS rp_id, d.due_date AS due, abs(r.amount) AS amount
        FROM finance.fn_recurring_due_open(p_until) d
        JOIN finance.recurring_payments r ON r.id = d.recurring_payment_id
        WHERE d.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(p_rp_id))
    ), a AS (
        SELECT count(*) AS n, jsonb_agg(jsonb_build_object('due_date', o.due, 'amount', o.amount) ORDER BY o.due) AS list FROM o
    ), pick AS (
        SELECT o.rp_id, o.due FROM o, a
        WHERE CASE WHEN btrim(COALESCE(p_day, '')) = '' THEN a.n = 1 ELSE o.due = core.fn_resolve_date(p_day) END
        LIMIT 1
    )
    SELECT p.rp_id, p.due, CASE WHEN p.due IS NULL THEN a.list END
    FROM a LEFT JOIN pick p ON true
    WHERE a.n > 0;
$$;
