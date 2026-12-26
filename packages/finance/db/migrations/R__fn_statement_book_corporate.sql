-- ============================================================
-- fn_statement_book_corporate (ATOMIC WRITE, Hilfs-fn von fn_apply_bank_statement) -- eine Massnahme aus fn_statement_corporate buchen
--   Eingabe: p_account, p_e (Eintrag aus actions). Rueckgabe: wie fn_book_corporate_action; weicht die gebuchte Stueck-Aenderung von der
--   Karte ab, {ok:false, reason} (der Aufrufer rollt zurueck).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_book_corporate(p_account int, p_e jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_r JSONB;
BEGIN
    v_r := finance.fn_book_corporate_action(jsonb_strip_nulls(jsonb_build_object('kind', p_e->'action', 'action_date', p_e->'date',
        'holding_id', CASE WHEN p_e->>'action' <> 'spin_off' THEN COALESCE((p_e->>'holding_id')::int, finance.fn_statement_holding(p_account, p_e->>'isin', NULL)) END,
        'depot_id', p_e->'depot_id', 'ratio_new', p_e->'ratio_new', 'ratio_old', p_e->'ratio_old', 'new_isin', p_e->'new_isin', 'new_name', p_e->'new_name',
        'new_shares', CASE WHEN p_e->>'action' = 'spin_off' THEN p_e->'after' END)));
    IF (v_r->>'ok')::boolean AND round((SELECT t.shares FROM finance.transactions t WHERE t.id = (v_r->>'transaction_id')::int) - (p_e->>'shares')::numeric, 6) <> 0 THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'the number of units before ' || (p_e->>'date') || ' is not the one on the card');
    END IF;
    RETURN v_r;
END;
$$;
