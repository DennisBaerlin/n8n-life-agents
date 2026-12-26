-- ============================================================
-- fn_book_dividend (ATOMIC WRITE)
--   Bucht eine Dividende aufs Verrechnungskonto (category='dividend', shares=NULL laut CHECK).
--   Eingabe jsonb: account_id, amount (Pflicht, > 0), transaction_date (optional, ISO oder relativ, leer = heute),
--   holding_id, description (optional).
--   Rueckgabe: ok:true -> {ok:true, transaction_id, account_balance (neuer Saldo des Kontos, nach dem Trigger
--   gelesen), effective (aufgeloeste Datumsangaben inkl. transaction_date)}. ok:false ohne Write und ohne RAISE:
--   {reason} bei amount <= 0 oder unlesbar, unlesbarer account_id/holding_id, nicht buchbarem Konto
--   (fn_bookable_account_reason); {code:'before_opening'|'reconciled', reason} wie fn_book_transaction;
--   {code:'invalid_date'} bei nicht aufloesbarem Datum; {code:'future_date'} (fn_future_date_refusal).
--   Aufrufer: Tool book_dividend, fn_apply_bank_statement (Dividende im Kontoauszug; ok:false -> dort RAISE FN001).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_book_dividend(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_amount  NUMERIC := finance.fn_parse_numeric_or_null(p, 'amount', true);
    v_account INT;
    v_holding INT;
    v_date    DATE;
    v_reason  TEXT;
    v_id      INT;
    v_bal     NUMERIC;
    v_dates   JSONB;
BEGIN
    v_dates := finance.fn_resolve_inputs(core.fn_resolve_input_dates(p, ARRAY['transaction_date']), ARRAY['amount']);
    IF NOT (v_dates->>'ok')::boolean THEN RETURN v_dates; END IF;   -- clone-lint: ok Aufruf des gemeinsamen Lesers, die Ablehnung gibt jede fn selbst zurueck
    p := v_dates->'p';
    IF v_amount IS NULL OR v_amount <= 0 THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Dividend amount must be a positive number, got ' || COALESCE(p->>'amount', 'null') || '.');
    END IF;
    -- IDs kommen vom Modell als String: unlesbar ist eine Ablehnung, kein Cast-Fehler.
    IF COALESCE(p->>'account_id', '') !~ '^[0-9]{1,9}$' THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'account_id must be the numeric id of the settlement account, got ' || COALESCE(p->>'account_id', 'null') || '.');
    END IF;
    IF COALESCE(p->>'holding_id', '') !~ '^[0-9]{0,9}$' THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'holding_id must be the numeric id of the position, got ' || (p->>'holding_id') || '.');
    END IF;
    v_account := (p->>'account_id')::int;
    v_holding := NULLIF(p->>'holding_id', '')::int;
    v_date    := COALESCE(NULLIF(p->>'transaction_date', '')::date, core.fn_today());
    IF finance.fn_future_date_refusal(p, v_date) IS NOT NULL THEN RETURN finance.fn_future_date_refusal(p, v_date); END IF;

    v_reason := finance.fn_bookable_account_reason(v_account);
    IF v_reason IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', v_reason);
    END IF;
    -- Reihenfolge und Folgesatz wie fn_book_transaction: greifen beide, gewinnt der Startbetrag.
    v_reason := finance.fn_opening_balance_reason(v_account, v_date);
    IF v_reason IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'before_opening', 'reason', v_reason
            || ' Nothing was booked. If the dividend really arrived on a later day, book it with that day; otherwise it is'
            || ' already counted in the starting balance. Never pick another date just to get it through.');
    END IF;
    v_reason := finance.fn_reconciled_reason(v_account, v_date);
    IF v_reason IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'reconciled', 'reason', v_reason
            || ' Nothing was booked. If the dividend really arrived on a later day, book it with that day; otherwise it is'
            || ' already part of the reconciled balance. Never pick another date just to get it through.');
    END IF;

    INSERT INTO finance.transactions
        (account_id, amount, transaction_date, category, holding_id, shares, description)
    VALUES (v_account, v_amount, v_date, 'dividend', v_holding, NULL, p->>'description')
    RETURNING id INTO v_id;

    SELECT balance INTO v_bal
    FROM finance.account_balances WHERE account_id = v_account;

    RETURN jsonb_build_object('ok', true, 'transaction_id', v_id, 'account_balance', v_bal,
        'effective', (v_dates->'resolved') || jsonb_build_object('transaction_date', v_date));
END;
$$;
