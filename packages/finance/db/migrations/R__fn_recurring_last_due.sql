-- ============================================================
-- fn_recurring_last_due (READ HELPER, STABLE)
--   Der letzte Termin einer endenden Raten-Kette: groesster Rasterpunkt aller Glieder (fn_schedule_occurrences, je Glied
--   sein Rhythmus) in [valid_from, valid_to). NULL, wenn die Kette offen ist (Kopf ohne valid_to) oder vor ihrem
--   Ende kein Termin liegt. Eine kuenftige Betragsaenderung (Split) ist kein Ende: der Kopf laeuft weiter. Alle Glieder,
--   weil ein Ende vor dem Stichtag den Kopf leert: der letzte Termin liegt dann auf dem Glied davor. Laeuft der Kopf, zaehlen nur
--   aktive Glieder: Ein pausierter Vorgaenger („laeuft wieder ab dem Stichtag“) hat keine Ausfuehrung. Ist der Kopf pausiert, zaehlen
--   alle (die Karte beim Beenden nennt den letzten Termin).
--   Eingabe: p_rp_id (beliebiges Glied der Kette). Rueckgabe: date.
--   Die eine Adresse fuer "letzte Ausfuehrung" (nie valid_to - 1: ein vom Nutzer genanntes Ende liegt selten auf
--   einem Termin). Konsumenten: fn_account_funding (drawdown/inflow_ends; darueber fn_transfer_free_end), fn_advisor_review
--   (standing_order_ending).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_recurring_last_due(p_rp_id int)
RETURNS date LANGUAGE sql STABLE AS $$
    SELECT max(o.d)
    FROM finance.recurring_payments h
    JOIN finance.recurring_payments r ON r.id IN (SELECT finance.fn_recurring_lineage(h.id))
    CROSS JOIN LATERAL finance.fn_schedule_occurrences(
        r.first_payment_date, r.schedule_interval, r.schedule_unit, r.schedule_day_of_month, r.schedule_days_of_month,
        r.valid_from, r.valid_to - 1) AS o(d)
    WHERE h.id = finance.fn_recurring_lineage_head(p_rp_id)
      AND h.valid_to IS NOT NULL
      AND (h.status <> 'active' OR r.status = 'active');
$$;

-- ============================================================
-- fn_recurring_last_terms (READ HELPER, STABLE) -- das Glied, dessen Betrag und Rhythmus zur letzten Ausfuehrung gehoeren
--   Endet die Kette, das Glied mit dem letzten Termin (fn_recurring_last_due): Endet eine Zahlung vor oder kurz nach dem Stichtag
--   einer geplanten Aenderung, wird der neue Betrag nie faellig. Offene Kette oder kein Termin: der Kopf.
--   Eingabe: p_rp_id (beliebiges Glied). Rueckgabe: recurring_payments.id; NULL bei unbekannter id.
--   Konsumenten: fn_bank_end_due, fn_bank_todo_item, fn_advisor_review (standing_order_ending).
--   Tests: tests/db/finance/test_fn_bank_end_reminders.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_recurring_last_terms(p_rp_id int)
RETURNS int LANGUAGE sql STABLE AS $$
    SELECT COALESCE(
        (SELECT r.id FROM finance.recurring_payments r
          WHERE r.id IN (SELECT finance.fn_recurring_lineage(p_rp_id))
            AND r.valid_from <= x.d AND (r.valid_to IS NULL OR r.valid_to > x.d)
          ORDER BY r.valid_from DESC LIMIT 1),
        finance.fn_recurring_lineage_head(p_rp_id))
    FROM (SELECT finance.fn_recurring_last_due(p_rp_id) AS d) x;
$$;
