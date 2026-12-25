-- ============================================================
-- fn_settle_loan (ATOMIC WRITE) -- vorzeitige Abloesung / Sondertilgung auf Null
--   Bucht die komplette Abloesung in einer Transaktion (2 Beine, gemeinsame group_id):
--   (1) Abbuchung vom Giro (-settlement_amount, category='settlement'),
--   (2) Tilgung der Restschuld auf das Kreditkonto (+remaining_debt, category='settlement') -> Saldo 0.
--   Implizit interest = settlement_amount - remaining_debt (Vorfaelligkeits-/Restzins). Danach
--   loan.status='paid_off' und die Rate-rp wird beendet (status='paused' + valid_to=settlement_date;
--   das valid_to nimmt sie aus dem Cashflow -- payment_status hat keinen eigenen 'ended'-Wert) ueber den
--   gemeinsamen Helfer fn_mark_loan_paid_off. Der Zustand davor (Kredit-Status, Raten-rp/-Status/-Ende) landet in
--   loans.settled_from -> fn_void_transaction stellt ihn exakt her.
--   Korrigierbar (kein RAISE): keine Restschuld (already settled) bzw. settlement_amount < Restschuld
--     (Teilzahlung -> book_loan_payment) -> {ok:false, reason, remaining_debt}; Belastungskonto in anderer Waehrung als
--     das Kreditkonto (fn_loan_debit_currency_reason) oder Depot-/Kreditkonto (fn_bookable_account_reason) ->
--     {ok:false, reason}; Kredit nicht gefunden / mehrdeutig -> {ok:false, code:'not_found'|'ambiguous', candidates};
--     Datum in der Zukunft -> code payoff_in_future; nicht aufloesbares Datum -> code invalid_date; unlesbarer settlement_amount (fn_resolve_numeric_inputs) -> {ok:false, reason}.
--   Eingabe jsonb: loan_name, debit_account_id (n8n-resolved), settlement_date (optional; leer = heute, auch relativ),
--     settlement_amount (optional; default = Restschuld).
--   RUECKGABE: {ok:true, settlement_tx_id, principal_tx_id, remaining_debt, interest, card_lines (Abloesung liegt im bestaetigten
--   Kontostand -> der Stand bleibt, fn_offset_confirmed_trade), effective}.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_settle_loan(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_name     TEXT := p->>'loan_name';
    v_debit    INT  := (p->>'debit_account_id')::int;
    v_date     DATE;
    v_amount   NUMERIC := finance.fn_parse_numeric_or_null(p->>'settlement_amount', false);
    v_resolve  RECORD;
    v_loan     finance.loans%ROWTYPE;
    v_rest     NUMERIC;
    v_interest NUMERIC;
    v_giro_tx  INT;
    v_card     JSONB;
    v_prin_tx  INT;
    v_reason   TEXT;
    v_group    UUID := gen_random_uuid();
    v_dates    JSONB;
    v_nums     JSONB;
BEGIN
    -- unlesbarer Betrag -> {ok:false}; sonst wuerde er still zur vollen Restschuld
    v_nums := finance.fn_resolve_numeric_inputs(p, ARRAY['settlement_amount']);
    IF NOT (v_nums->>'ok')::boolean THEN RETURN v_nums; END IF;
    p := v_nums->'p';
    -- relative Datumsangabe ("yesterday") -> ISO; nicht aufloesbar -> {ok:false, code:'invalid_date'}.
    -- Leer = heute in der Haushalts-Zeitzone (core.fn_today, nicht CURRENT_DATE = Server-Zeitzone).
    v_dates := core.fn_resolve_input_dates(p, ARRAY['settlement_date']);
    IF NOT (v_dates->>'ok')::boolean THEN RETURN v_dates; END IF;
    p := v_dates->'p';
    v_date := COALESCE(NULLIF(p->>'settlement_date', '')::date, core.fn_today());
    SELECT r.loan_id, r.hit_count, r.candidates INTO v_resolve
    FROM finance.fn_resolve_loan(v_name, FALSE) r;

    IF v_resolve.hit_count = 0 THEN
        RETURN jsonb_build_object('ok', false, 'code', 'not_found',
            'reason', 'Loan "' || COALESCE(v_name, '') || '" not found - ask the user for the exact name.', 'candidates', '[]'::jsonb);
    END IF;
    IF v_resolve.hit_count > 1 THEN
        RETURN jsonb_build_object('ok', false, 'code', 'ambiguous',
            'reason', 'Multiple loans match "' || v_name || '" - ask the user which one (candidates).', 'candidates', v_resolve.candidates);
    END IF;

    SELECT * INTO v_loan FROM finance.loans WHERE id = v_resolve.loan_id;
    IF v_date > core.fn_today() THEN
        RETURN jsonb_build_object('ok', false, 'code', 'payoff_in_future',
            'reason', 'The payoff date ' || v_date || ' lies in the future. Nothing was booked, the loan keeps running until then. '
                   || 'Tell the user it is recorded on the day of the payment, and offer a reminder for ' || v_date || '.');
    END IF;

    -- Korrigierbar: die Abloesung zahlt ein Geld-Konto, nie ein Depot oder Kreditkonto.
    v_reason := COALESCE(finance.fn_bookable_account_reason(v_debit),
                         -- die Abloesesumme ist in Kreditwaehrung
                         finance.fn_loan_debit_currency_reason(v_debit, v_loan.loan_account_id));
    IF v_reason IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', v_reason);
    END IF;

    -- FOR UPDATE: Saldo-Zeile sperren (Cron ∥ Chat) -> kein TOCTOU zwischen Restschuld-Lesen und Buchen.
    SELECT GREATEST(-b.balance, 0) INTO v_rest
    FROM finance.account_balances b WHERE b.account_id = v_loan.loan_account_id
    FOR UPDATE OF b;

    -- Korrigierbar: keine Restschuld -> {ok:false}.
    IF COALESCE(v_rest, 0) <= 0 THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Loan has no outstanding debt (already settled / paid off).',
            'remaining_debt', COALESCE(v_rest, 0));
    END IF;

    v_amount := COALESCE(v_amount, v_rest);   -- Default = volle Restschuld (kein Zusatzzins)

    -- Korrigierbar: Betrag deckt die Restschuld nicht -> Teilzahlung, nicht Abloesung.
    IF v_amount < v_rest THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Settlement amount ' || v_amount || ' does not cover the remaining debt ' || v_rest
                   || '. Use book_loan_payment for a partial payment.',
            'remaining_debt', v_rest);
    END IF;

    v_interest := ROUND(v_amount - v_rest, 2);

    -- Geldkonto nach dem Kreditkonto sperren (Reihenfolge wie fn_book_loan_payment), bevor fn_offset_confirmed_trade den Stand liest
    PERFORM 1 FROM finance.account_balances WHERE account_id = v_debit FOR UPDATE;

    -- 1. Abbuchung vom Giro (volle Abloesesumme inkl. evtl. Restzins)
    INSERT INTO finance.transactions
        (account_id, amount, transaction_date, category, loan_id, description, group_id)
    VALUES (v_debit, -v_amount, v_date, 'settlement', v_loan.id,
            'Ablösung ' || v_loan.name || ' (Restschuld ' || v_rest || ' + Zins ' || v_interest || ')', v_group)
    RETURNING id INTO v_giro_tx;

    -- 2. Tilgung der Restschuld auf das Kreditkonto (Saldo -> 0)
    INSERT INTO finance.transactions
        (account_id, amount, transaction_date, category, loan_id, description, group_id)
    VALUES (v_loan.loan_account_id, v_rest, v_date, 'settlement', v_loan.id,
            'Ablösung Tilgung ' || v_loan.name, v_group)
    RETURNING id INTO v_prin_tx;

    -- schon im bestaetigten Kontostand -> der Stand bleibt, die Karte sagt es
    v_card := finance.fn_offset_confirmed_trade(v_giro_tx);

    -- 3. Kredit beendet + Rate beenden ueber den gemeinsamen Helfer (vorheriger Zustand in
    --    settled_from -> Void stellt ihn exakt wieder her, inkl. vorher pausiert und vertraglichem Raten-Ende).
    PERFORM finance.fn_mark_loan_paid_off(v_loan.id, v_date);

    RETURN jsonb_build_object('ok', true,
        'settlement_tx_id', v_giro_tx, 'principal_tx_id', v_prin_tx,
        'remaining_debt', v_rest, 'interest', v_interest, 'card_lines', COALESCE(v_card, '[]'::jsonb),
        'effective', (v_dates->'resolved') || jsonb_build_object('settlement_date', v_date));
END;
$$;
