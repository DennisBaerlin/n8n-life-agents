-- ============================================================
-- fn_loan_origin_refusal (READ HELPER, STABLE) -- duerfen Ursprungsbetrag und Auszahlungstag eines Kredits so geaendert werden?
--   Nur bei einem zum Stichtag eroeffneten Kredit ohne eigenes Auszahlungskonto: Sonst stecken beide in seiner Auszahlungsbuchung. Der Tag liegt
--   nicht in der Zukunft und nicht nach dem Stichtag, der Betrag nicht unter der Restschuld, mit der er eroeffnet wurde.
--   Eingabe: p_loan_id, p_amount, p_disb (NULL = unveraendert). Rueckgabe: NULL oder {ok:false, reason, opening_balance_date | opening_remaining_debt}.
--   Gerufen von fn_set_loan. Tests: tests/db/finance/test_fn_set_loan.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_loan_origin_refusal(p_loan_id int, p_amount numeric, p_disb date)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_loan      finance.loans%ROWTYPE;
    v_acc       finance.accounts%ROWTYPE;
    v_open_debt NUMERIC;
BEGIN
    SELECT * INTO v_loan FROM finance.loans WHERE id = p_loan_id;
    SELECT * INTO v_acc FROM finance.accounts WHERE id = v_loan.loan_account_id;
    IF p_amount IS NOT NULL OR p_disb IS NOT NULL THEN
        IF v_acc.opening_balance_date IS NULL OR v_loan.disbursement_account_id IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'The loan amount and payout date of this loan are part of its payout booking and cannot be changed here. '
                       || 'If they are wrong, delete the loan and record it again.');
        END IF;
        IF p_amount IS NOT NULL AND p_amount <= 0 THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'Loan amount (original_amount) must be a positive number, got ' || p_amount || '.');
        END IF;
        IF p_disb > core.fn_today() OR p_disb > v_acc.opening_balance_date THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'The payout date ' || p_disb || ' must not be after ' || LEAST(core.fn_today(), v_acc.opening_balance_date)
                       || ' (the loan was recorded with its remaining debt as of that day).',
                'opening_balance_date', v_acc.opening_balance_date);
        END IF;
        SELECT -t.amount INTO v_open_debt FROM finance.transactions t
         WHERE t.loan_id = p_loan_id AND t.account_id = v_loan.loan_account_id AND t.category = 'disbursement'
         ORDER BY t.id LIMIT 1;
        IF p_amount IS NOT NULL AND p_amount < v_open_debt THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'The loan amount ' || p_amount || ' is below the remaining debt ' || v_open_debt
                       || ' the loan was recorded with - check the amount.',
                'opening_remaining_debt', v_open_debt);
        END IF;
    END IF;
    RETURN NULL;
END;
$$;
