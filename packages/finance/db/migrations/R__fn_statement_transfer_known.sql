-- ============================================================
-- fn_statement_transfer_known (READ, STABLE) -- ist der Uebertrag einer Auszugszeile auf einem der beiden Konten schon erfasst?
--   Der Monats-Check fragt das vor jeder neuen Uebertrags-Buchung (frei oder Dauerauftrag, fn_statement_prepare): Beide Konten
--   zeigen dasselbe Geld auf eigenen Auszuegen, in beliebiger Reihenfolge. Im Zweifel nicht buchen: der Betrag bleibt dann im Rest.
--   Eingabe: p_account (Konto des Auszugs), p_other (Gegenkonto), p_cut (bestaetigt bis), p_line_date, p_leg (Bein auf dem Gegenkonto,
--   signiert), p_matched (Treffer dieses Auszugs, fn_statement_match), p_days (Abstand in Tagen, in dem es dieselbe Zahlung sein kann),
--   p_scheduled (die Zeile traegt einen Dauerauftrag: ein offener Uebertrag mit anderem Betrag ist dann eine andere Zahlung).
--   Rueckgabe:
--     pending_pair  Uebertrag zwischen beiden Konten ohne Zeile in diesem Auszug; bis zum Schnitt nur mit gleichem Betrag und nur,
--                   wenn kein Auszug dieses Kontos ihn gebucht oder abgehakt hat (sonst hatte er seine Zeile schon). Oder ein
--                   Einzelbein auf dem Gegenkonto (das Gegenbein lag im Startbetrag dieses Kontos).
--     hand_booked   als einfache Buchung gleicher Hoehe von Hand eingetragen, hier oder auf dem Gegenkonto.
--     NULL          nichts bekannt.
--   Tests: tests/db/finance/test_bank_statement_transfer_orders.sql
-- ============================================================
DROP FUNCTION IF EXISTS finance.fn_statement_transfer_known(int, int, date, date, numeric, jsonb, int);
CREATE OR REPLACE FUNCTION finance.fn_statement_transfer_known(p_account int, p_other int, p_cut date, p_line_date date, p_leg numeric,
                                                               p_matched jsonb, p_days int, p_scheduled boolean DEFAULT FALSE)
RETURNS text LANGUAGE plpgsql STABLE AS $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM finance.transactions t
        WHERE t.account_id = p_account AND t.group_id IS NOT NULL AND t.category::text = 'transfer'
          AND abs(t.transaction_date - p_line_date) <= p_days
          AND EXISTS (SELECT 1 FROM finance.transactions o WHERE o.group_id = t.group_id AND o.account_id = p_other)
          AND CASE WHEN t.transaction_date > p_cut
                   -- ein Dauerauftrag mit anderem Betrag ist eine andere Zahlung
                   THEN ((t.recurring_payment_id IS NULL AND NOT p_scheduled) OR t.amount = -p_leg)
                        AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_matched) b
                                        WHERE (b->>'group_id')::uuid = t.group_id OR (b->>'transaction_id')::int = t.id)
                   ELSE t.amount = -p_leg
                        AND NOT EXISTS (SELECT 1 FROM finance.bank_statements s WHERE s.account_id = p_account
                                        AND (s.id = t.bank_statement_id OR t.id = ANY(s.checked_tx_ids))) END)
       OR EXISTS (
        SELECT 1 FROM finance.transactions t
        WHERE t.account_id = p_other AND t.group_id IS NOT NULL AND t.category::text = 'transfer'
          AND t.recurring_payment_id IS NULL AND t.amount = p_leg AND abs(t.transaction_date - p_line_date) <= p_days
          AND NOT EXISTS (SELECT 1 FROM finance.transactions o
                          WHERE o.group_id = t.group_id AND o.id <> t.id AND o.category::text = 'transfer'))
    THEN RETURN 'pending_pair'; END IF;
    IF EXISTS (
        SELECT 1 FROM finance.transactions t
        WHERE t.group_id IS NULL AND t.recurring_payment_id IS NULL AND t.holding_id IS NULL AND t.interest_period_end IS NULL
          AND t.category::text = 'other' AND t.bank_statement_id IS NULL AND abs(t.transaction_date - p_line_date) <= p_days
          AND ((t.account_id = p_other AND t.amount = p_leg)
               OR (t.account_id = p_account AND t.amount = -p_leg AND t.transaction_date > p_cut
                   AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_matched) b WHERE (b->>'transaction_id')::int = t.id))))
    THEN RETURN 'hand_booked'; END IF;
    RETURN NULL;
END;
$$;
