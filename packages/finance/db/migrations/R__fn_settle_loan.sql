-- ============================================================
-- fn_loan_closed_by (READ HELPER, STABLE) -- womit ist ein Kredit ohne Restschuld zu Ende gegangen?
--   Eingabe: p_loan_id. Rueckgabe: englischer Halbsatz mit der Buchung, die zuerst zu stornieren ist ('refinanced into "X" (transaction
--   id 7)' | 'paid off (transaction id 7)'); NULL, solange er Restschuld hat oder keine Tilgung traegt. Fuer den reason von
--   fn_settle_loan und fn_void_transaction.
--   Tests: tests/db/finance/test_fn_settle_loan.sql (U7, U8)
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_loan_closed_by(p_loan_id int)
RETURNS text LANGUAGE sql STABLE AS $$
    SELECT COALESCE('refinanced into "' || n.name || '"', 'paid off') || ' (transaction id ' || t.id || ')'
      FROM finance.loans l
      JOIN finance.account_balances b ON b.account_id = l.loan_account_id AND b.balance >= 0
      LEFT JOIN finance.loans n ON n.id = l.replaced_by_loan_id
     CROSS JOIN LATERAL (SELECT max(x.id) AS id FROM finance.transactions x
                          WHERE x.account_id = l.loan_account_id AND x.amount > 0 AND x.category IN ('principal', 'settlement')) t
     WHERE l.id = p_loan_id AND t.id IS NOT NULL;
$$;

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
--   UMSCHULDUNG (new_loan_name): Ein schon angelegter neuer Kredit uebernimmt die Schuld. Gebucht wird nur Bein (2), kein Geldkonto
--   (ein genanntes debit_account_id zaehlt nicht); der alte Kredit wird 'refinanced' + replaced_by_loan_id. Ein genannter Name faellt
--   nie in die normale Abloesung: nicht gefunden oder derselbe Kredit -> code new_loan_missing; selbst schon abgeloest oder umgeschuldet ->
--   new_loan_closed (mit der Buchung, die zuerst zu stornieren ist); mehrdeutig -> ambiguous; Betrag ueber der Restschuld ->
--   fee_separately, darunter -> rest_separately; neuer Kredit aufs eigene Konto ausgezahlt -> payout_on_account.
--   Korrigierbar (kein RAISE): keine Restschuld (already settled) bzw. settlement_amount < Restschuld
--     (Teilzahlung -> book_loan_payment) -> {ok:false, reason, remaining_debt}; Belastungskonto in anderer Waehrung als
--     das Kreditkonto (fn_loan_debit_currency_reason) oder Depot-/Kreditkonto (fn_bookable_account_reason) ->
--     {ok:false, reason}; Kredit nicht gefunden / mehrdeutig -> {ok:false, code:'not_found'|'ambiguous', candidates};
--     Datum in der Zukunft -> code payoff_in_future; nicht aufloesbares Datum -> code invalid_date; unlesbarer settlement_amount (fn_resolve_numeric_inputs) -> {ok:false, reason}.
--   Eingabe jsonb: loan_name, debit_account_id (vom Werkzeug aufgeloest), settlement_date (optional; leer = heute, auch relativ),
--     settlement_amount (optional; default = Restschuld), new_loan_name (nur Umschuldung).
--   RUECKGABE: {ok:true, settlement_tx_id (Umschuldung: null), principal_tx_id, remaining_debt, interest, card_lines (Abloesung liegt im bestaetigten
--   Kontostand -> der Stand bleibt, fn_offset_confirmed_trade; Umschuldung: neuer Kredit, seine Restschuld, Differenz + Hinweis, wenn er
--   kleiner ist -- beides nicht, wenn er schon einen anderen Kredit ersetzt), effective}.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_settle_loan(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_name     TEXT := p->>'loan_name';
    v_debit    INT  := (p->>'debit_account_id')::int;
    v_date     DATE;
    v_amount   NUMERIC := finance.fn_parse_numeric_or_null(p, 'settlement_amount', true);
    v_resolve  RECORD;
    v_loan     finance.loans%ROWTYPE;
    v_new_name TEXT := NULLIF(btrim(p->>'new_loan_name'), '');
    v_new      finance.loans%ROWTYPE;
    v_new_rest NUMERIC;
    v_cur      TEXT;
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

    IF v_new_name IS NOT NULL THEN
        SELECT r.loan_id, r.hit_count, r.candidates INTO v_resolve FROM finance.fn_resolve_loan(v_new_name, FALSE) r;
        IF v_resolve.hit_count > 1 THEN
            RETURN jsonb_build_object('ok', false, 'code', 'ambiguous',
                'reason', 'Multiple loans match the new loan "' || v_new_name || '" - ask the user which one (candidates).', 'candidates', v_resolve.candidates);
        END IF;
        SELECT * INTO v_new FROM finance.loans WHERE id = v_resolve.loan_id;
        SELECT GREATEST(-b.balance, 0) INTO v_new_rest FROM finance.account_balances b WHERE b.account_id = v_new.loan_account_id;
        v_reason := CASE WHEN v_new.id <> v_loan.id THEN finance.fn_loan_closed_by(v_new.id) END;
        IF v_reason IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false, 'code', 'new_loan_closed',
                'reason', 'The loan "' || v_new.name || '" has no open debt any more, it was itself ' || v_reason || '. Ask the user which loan carries the debt '
                       || 'now. If it is "' || v_new.name || '", void that booking first, then call this again. If it is another loan, call this with that '
                       || 'one as new_loan_name. Never pay off the old loan from an account instead - the debt would be counted wrong.');
        END IF;
        IF v_new.id IS NULL OR v_new.id = v_loan.id OR COALESCE(v_new_rest, 0) <= 0 OR v_new.status NOT IN ('active', 'paused') THEN
            RETURN jsonb_build_object('ok', false, 'code', 'new_loan_missing', 'candidates', '[]'::jsonb,
                'reason', 'No other loan with an open debt is named "' || v_new_name || '". Record the new loan first (tool_create_loan), then call this '
                       || 'again with its exact name as new_loan_name. Never pay off the old loan from an account instead - the debt would be counted wrong.');
        END IF;
        IF v_new.disbursement_account_id IS NOT NULL THEN
            v_reason := (SELECT finance.fn_account_label(a.emoji, a.account_type, a.name) FROM finance.accounts a WHERE a.id = v_new.disbursement_account_id);
            RETURN jsonb_build_object('ok', false, 'code', 'payout_on_account',
                'reason', 'The new loan "' || v_new.name || '" was paid out to the account "' || v_reason || '", so the old loan was paid off from there. '
                       || 'Call this again with that account as debit_account_name and without new_loan_name.');
        END IF;
        v_debit := NULL;   -- vom Geldkonto geht nichts ab
    END IF;

    -- Korrigierbar: die Abloesung zahlt ein Geld-Konto, nie ein Depot oder Kreditkonto.
    v_reason := CASE WHEN v_new.id IS NULL THEN COALESCE(finance.fn_bookable_account_reason(v_debit),
                         -- die Abloesesumme ist in Kreditwaehrung
                         finance.fn_loan_debit_currency_reason(v_debit, v_loan.loan_account_id)) END;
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
    IF v_amount < v_rest AND v_new.id IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'rest_separately', 'remaining_debt', v_rest,
            'reason', 'The remaining debt is ' || v_rest || '. A refinancing always closes the whole old loan: call this again without settlement_amount. Only if the '
                   || 'user paid the rest from their own account, book just that rest first with tool_book_loan_payment - never the part the new loan covers.');
    END IF;
    IF v_amount < v_rest THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Settlement amount ' || v_amount || ' does not cover the remaining debt ' || v_rest
                   || '. Use book_loan_payment for a partial payment.',
            'remaining_debt', v_rest);
    END IF;

    v_interest := ROUND(v_amount - v_rest, 2);

    IF v_new.id IS NOT NULL THEN
        IF v_interest > 0 THEN
            RETURN jsonb_build_object('ok', false, 'code', 'fee_separately', 'remaining_debt', v_rest,
                'reason', 'The remaining debt is ' || v_rest || ', the amount given is ' || v_interest || ' higher. A refinancing moves only the debt: call this '
                       || 'again without settlement_amount. If a fee was paid from an account, book it as an expense of its own.');
        END IF;
        SELECT a.currency INTO v_cur FROM finance.accounts a WHERE a.id = v_loan.loan_account_id;
        v_card := jsonb_build_array(
            jsonb_build_object('label', 'finance.label.new_loan', 'kind', 'text', 'value', v_new.name),
            jsonb_build_object('label', 'finance.label.new_loan_debt') || core.fn_ui_money(v_new_rest, (SELECT a.currency FROM finance.accounts a WHERE a.id = v_new.loan_account_id)));
        -- Traegt der neue Kredit schon die Schuld eines anderen, sagt ein Vergleich mit diesem allein nichts.
        IF NOT EXISTS (SELECT 1 FROM finance.loans l WHERE l.replaced_by_loan_id = v_new.id)
           AND finance.fn_loan_debit_currency_reason(v_new.loan_account_id, v_loan.loan_account_id) IS NULL THEN
            v_card := v_card || jsonb_build_array(jsonb_build_object('label', 'finance.label.refinance_difference') || core.fn_ui_money(v_new_rest - v_rest, v_cur, true))
                   || CASE WHEN v_new_rest < v_rest THEN '[{"kind": "note", "value": "finance.note.refinance_smaller"}]' ELSE '[]' END::jsonb;
        END IF;
        v_card := v_card || '[{"kind": "note", "value": "finance.note.refinance_action"}]'::jsonb;
    ELSE
        -- Geldkonto nach dem Kreditkonto sperren (Reihenfolge wie fn_book_loan_payment), bevor fn_offset_confirmed_trade den Stand liest
        PERFORM 1 FROM finance.account_balances WHERE account_id = v_debit FOR UPDATE;

        -- 1. Abbuchung vom Giro (volle Abloesesumme inkl. evtl. Restzins)
        INSERT INTO finance.transactions
            (account_id, amount, transaction_date, category, loan_id, description, group_id)
        VALUES (v_debit, -v_amount, v_date, 'settlement', v_loan.id,
                'Ablösung ' || v_loan.name || ' (Restschuld ' || v_rest || ' + Zins ' || v_interest || ')', v_group)
        RETURNING id INTO v_giro_tx;
    END IF;

    -- 2. Tilgung der Restschuld auf das Kreditkonto (Saldo -> 0)
    INSERT INTO finance.transactions
        (account_id, amount, transaction_date, category, loan_id, description, group_id)
    VALUES (v_loan.loan_account_id, v_rest, v_date, 'settlement', v_loan.id,
            CASE WHEN v_new.id IS NULL THEN 'Ablösung Tilgung ' || v_loan.name
                 ELSE left('Umschuldung ' || v_loan.name || ' → ' || v_new.name, 255) END, v_group)
    RETURNING id INTO v_prin_tx;

    -- schon im bestaetigten Kontostand -> der Stand bleibt, die Karte sagt es
    IF v_giro_tx IS NOT NULL THEN v_card := finance.fn_offset_confirmed_trade(v_giro_tx); END IF;

    -- 3. Kredit beendet + Rate beenden ueber den gemeinsamen Helfer (vorheriger Zustand in
    --    settled_from -> Void stellt ihn exakt wieder her, inkl. vorher pausiert und vertraglichem Raten-Ende).
    PERFORM finance.fn_mark_loan_paid_off(v_loan.id, v_date, v_new.id);

    RETURN jsonb_build_object('ok', true,
        'settlement_tx_id', v_giro_tx, 'principal_tx_id', v_prin_tx,
        'remaining_debt', v_rest, 'interest', v_interest, 'card_lines', COALESCE(v_card, '[]'::jsonb),
        'effective', (v_nums->'resolved') || (v_dates->'resolved') || jsonb_build_object('settlement_date', v_date));
END;
$$;
