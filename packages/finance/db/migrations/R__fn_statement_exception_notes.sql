-- ============================================================
-- fn_statement_exception_notes (READ, STABLE, RAISE-frei) -- Karten-Hinweise des Monats-Checks zu Zeilen, die er bewusst nicht bucht
--   Eingabe p: {blocked (aus fn_statement_prepare)}, p_currency.
--   hand_booked: der Uebertrag steht schon als einfache Buchung da; ein zweiter Eintrag waere doppelt.
--   Rueckgabe: Kartenzeilen als Array, [] ohne Anlass.
--   Tests: tests/db/finance/test_bank_statement_transfer_orders.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_exception_notes(p jsonb, p_currency text)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', 'note', 'value', 'finance.note.statement_hand_booked',
               'params', jsonb_build_object('name', COALESCE(b->>'other_account_label', b->>'label', b->>'name'),
                                            'amount', core.fn_ui_money(abs((b->>'amount')::numeric), p_currency),
                                            'date', core.fn_ui_date((b->>'line_date')::date))) ORDER BY (b->>'line_idx')::int)
           FROM jsonb_array_elements(p->'blocked') b WHERE b->>'reason' = 'hand_booked'), '[]'::jsonb);
$$;
