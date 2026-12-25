-- ============================================================
-- fn_end_recurring_chain (INTERNAL HELPER — not tool-facing)
--   Beendet alle noch laufenden Glieder der Vorgaenger-Kette einer recurring_payment zum Tag p_end (status='paused',
--   valid_to = p_end exklusiv; ein Glied, das erst spaeter beginnt, bekommt valid_to = valid_from = leerer Bereich).
--   Bereits frueher beendete Glieder bleiben unberuehrt. Warum die ganze Kette: nach einer Betragsaenderung mit
--   Stichtag in der Zukunft laeuft die alte rp bis zum Stichtag weiter; wer nur den Kopf beendet, laesst sie weiter
--   faellig werden (Erinnerung fuer einen geschlossenen Plan).
--   Eingabe: p_rp_id (ein beliebiges Glied der Kette), p_end (date).
--   Gerufen von fn_close_savings_plan, fn_close_savings_goal, fn_close_insurance, fn_close_pension und fn_close_account (Konto-Gebuehr).
--   Rueckgabe: Anzahl beendeter Glieder.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_end_recurring_chain(p_rp_id int, p_end date)
RETURNS int LANGUAGE plpgsql AS $$
DECLARE
    v_n INT;
BEGIN
    UPDATE finance.recurring_payments
    SET status = 'paused', valid_to = GREATEST(valid_from, p_end)
    WHERE id IN (SELECT finance.fn_recurring_lineage(p_rp_id))
      AND (valid_to IS NULL OR valid_to > p_end);
    GET DIAGNOSTICS v_n = ROW_COUNT;
    RETURN v_n;
END;
$$;

-- ============================================================
-- fn_set_recurring_chain_end (INTERNAL HELPER — not tool-facing)
--   Setzt das Ende einer Zahlung ueber alle Glieder ihrer Kette, ohne den Status anzufassen (anders als fn_end_recurring_chain).
--   Mit einer geplanten Aenderung hat die Zahlung mehrere Glieder: Ein Ende vor dem Stichtag kuerzt das laufende Glied, das
--   spaetere wird leer (valid_to = valid_from) und bleibt stehen; ein spaeter genanntes Ende stellt beide wieder her.
--   Ab dem letzten nicht leeren Glied (alle leer: ab dem ersten) gilt das fruehere von p_to und Beginn des Nachfolgers, nie vor
--   dem eigenen Beginn; Glieder davor werden nur gekuerzt (die Luecke vor einer fortgesetzten Zahlung bleibt).
--   Eingabe: p_rp_id (beliebiges Glied), p_to (exklusives Ende; NULL = ohne Ende). Rueckgabe: void. Gerufen von
--   fn_set_recurring_payment und fn_set_insurance.
--   Tests: tests/db/finance/test_fn_set_recurring_payment.sql (E1-E3), test_fn_set_insurance.sql (R3-R5)
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_set_recurring_chain_end(p_rp_id int, p_to date)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    WITH l AS (
        SELECT r.id, r.valid_from, r.valid_to,
               (SELECT s.valid_from FROM finance.recurring_payments s WHERE s.predecessor_id = r.id) AS next_from
          FROM finance.recurring_payments r
         WHERE r.id IN (SELECT finance.fn_recurring_lineage(p_rp_id))
    ), k AS (
        SELECT COALESCE(max(valid_from) FILTER (WHERE valid_to IS NULL OR valid_to > valid_from), min(valid_from)) AS from_link FROM l
    )
    UPDATE finance.recurring_payments r
       SET valid_to = CASE WHEN p_to IS NULL AND l.next_from IS NULL THEN NULL   -- der Kopf, wieder ohne Ende
                           ELSE GREATEST(l.valid_from, LEAST(p_to, CASE WHEN l.valid_from >= k.from_link THEN l.next_from ELSE l.valid_to END)) END
      FROM l, k
     WHERE r.id = l.id AND (l.valid_from >= k.from_link OR l.valid_to > p_to);
END;
$$;
