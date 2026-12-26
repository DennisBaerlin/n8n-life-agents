-- ============================================================
-- fn_statement_book_transfer (WRITE) -- bucht einen Uebertrag aus dem Monats-Check (nur fn_apply_bank_statement ruft sie)
--   Ein Dauerauftrag bucht seinen Termin (fn_book_recurring_occurrence), ein freier Uebertrag geht ueber fn_book_transfer. Beide
--   buchen beide Beine auf einen Tag, der auf dem Gegenkonto noch nicht bestaetigt ist; das Bein dieses Kontos legt der Aufrufer
--   danach auf das Zeilendatum.
--   Eingabe: p_match = ein Element aus matched (fn_statement_prepare), p_account und p_account_name = Konto des Auszugs.
--   Rueckgabe: die der Buch-fn, unveraendert ({ok:true, debit_tx_id, credit_tx_id, ...} oder {ok:false, reason}).
--   Tests: tests/db/finance/test_bank_statement_transfer_orders.sql, test_bank_statement_transfer.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_book_transfer(p_match jsonb, p_account int, p_account_name text)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_out   BOOLEAN := (p_match->>'amount')::numeric < 0;
    v_other INT     := (p_match->>'other_account_id')::int;
BEGIN
    IF p_match->>'kind' <> 'transfer' THEN
        RETURN finance.fn_book_recurring_occurrence(jsonb_build_object(
                   'recurring_payment_id', (p_match->>'recurring_payment_id')::int, 'due_date', p_match->>'due_date',
                   'amount', abs((p_match->>'amount')::numeric),
                   'transaction_date', COALESCE(p_match->>'partner_date', p_match->>'book_date')));
    END IF;
    RETURN finance.fn_book_transfer(jsonb_build_object(
               'from_account_id', CASE WHEN v_out THEN p_account ELSE v_other END,
               'to_account_id',   CASE WHEN v_out THEN v_other ELSE p_account END,
               'from_account_name', CASE WHEN v_out THEN p_account_name ELSE p_match->>'name' END,
               'to_account_name',   CASE WHEN v_out THEN p_match->>'name' ELSE p_account_name END,
               'in_transit', 'true',   -- unterwegs: der Tag nach dem Abgleich des Gegenkontos kann morgen sein
               'amount', abs((p_match->>'amount')::numeric) - COALESCE((p_match->>'fee')::numeric, 0),
               'transaction_date', COALESCE(p_match->>'partner_date', p_match->>'book_date', p_match->>'line_date'),
               'purpose', CASE WHEN p_match ? 'partner_lump' THEN 'Monats-Check, aus Sammelbetrag' ELSE 'Monats-Check' END)
               || CASE WHEN p_match ? 'other_in_opening'
                       THEN jsonb_build_object('skip_opening_leg', 'true', 'opening_date', p_match->>'opening_date') ELSE '{}'::jsonb END);
END;
$$;
