-- ============================================================
-- fn_book_transaction (ATOMIC WRITE)
--   Bucht eine einzelne Transaktion auf eines meiner Konten gegen eine externe, nicht
--   getrackte Gegenseite (Ausgabe oder Einnahme) -- kein Transfer (nur ein Bein, kein
--   Gegenkonto). Verwendung: Versicherungs-Abbuchung, Miete, Gehalt, Erstattung, externe Gebuehr.
--   Eingabe jsonb: account_id (vom Werkzeug aufgeloest), amount (immer positiv), direction ('inflow'|'outflow')
--   (Pflicht); category (optional, Default 'other'; erlaubt nur other|fee|interest -- Kauf/Verkauf/Kredit/Abgleich/
--   transfer brauchen ihr eigenes Tool, sonst CHECK-RAISE mit Owner-Alarm bzw. ein einbeiniger "transfer"),
--   interest_correction (optional, nur intern: erlaubt interest als outflow fuer die Zinskorrektur des Kontoauszugs),
--   chat_id (optional: Empfaenger des Merkers reserve_breach, core.fn_should_notify/fn_mark_told bei Outflow),
--   description (optional, sonst Auto), transaction_date (ISO oder relativ, core.fn_resolve_input_dates; leer =
--   heute). Die Richtung bestimmt das Vorzeichen (outflow = -, inflow = +); der Saldo wird danach per
--   trg_finance_balance_update gepflegt. Der Betrag wird vor dem Buchen auf die Waehrungseinheit des Kontos
--   gerundet (fn_round_money), damit die Rueckgabe dem gespeicherten Wert entspricht.
--   Rueckgabe: ok:true -> {ok:true, tx_id (= transaction_id), amount (signiert, gerundet wie gespeichert),
--   account_balance (neuer Saldo, nach dem Trigger gelesen), effective, card_lines (moegliche Doppelbuchung)}; bei
--   Outflow zusaetzlich reserve_breach, wenn die Belastung den Saldo unter die fuer Sparziele reservierte Summe drueckt.
--   ok:false ohne Write und ohne RAISE: {reason} bei ungueltiger direction, Kategorie ausserhalb der Allowlist,
--   amount <= 0 oder unlesbar (Text ueber fn_parse_numeric_or_null), fee als inflow, interest als outflow (Strafzins = fee) oder Depot-/Kreditkonto
--   (finance.fn_bookable_account_reason; Backstop trg_finance_reject_account_type_txn); {code:'before_opening', reason}
--   bei Buchungsdatum im Startbetrag des Kontos (fn_opening_balance_reason) und {code:'reconciled', reason} bei
--   Buchungsdatum <= letzter Saldo-Abgleich (fn_reconciled_reason), beide gegen Doppelzaehlung, reason nennt den
--   naechsten Schritt; {code:'future_date', reason} bei einem Tag nach heute, ausser
--   in_transit = 'true' (INTERN, nie vom Modell: der Kontoauszug legt ein Bein unterwegs auf den Tag nach dem Abgleich); {code:'invalid_date'}.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_book_transaction(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_account INT     := (p->>'account_id')::int;
    -- Geld: Text mit Punkt vor drei Ziffern ist ein Tausenderpunkt ("10.005" = 10005), eine JSON-Zahl behaelt ihren Wert; unlesbar -> {ok:false}
    v_amount  NUMERIC := finance.fn_parse_numeric_or_null(p, 'amount', true);
    v_dir     TEXT    := p->>'direction';
    v_cat_raw TEXT    := COALESCE(NULLIF(p->>'category',''), 'other');
    v_cat     finance.transaction_category;
    v_reason  TEXT;
    v_refusal  JSONB;
    v_date    DATE;
    v_desc    TEXT    := NULLIF(p->>'description','');
    v_signed  NUMERIC;
    v_tx      INT;
    v_bal     NUMERIC;
    v_breach  JSONB;
    v_card    JSONB;
    v_dates   JSONB;
BEGIN
    v_dates := finance.fn_resolve_inputs(core.fn_resolve_input_dates(p, ARRAY['transaction_date']), ARRAY['amount']);
    IF NOT (v_dates->>'ok')::boolean THEN RETURN v_dates; END IF;
    p := v_dates->'p';
    v_date := COALESCE(NULLIF(p->>'transaction_date', '')::date, core.fn_today());   -- leer = heute (DB-Default)

    IF v_dir IS NULL OR v_dir NOT IN ('inflow','outflow') THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Direction must be inflow or outflow, got ' || COALESCE(v_dir, 'null') || '.');
    END IF;
    -- Kategorie-Allowlist: strukturelle Kategorien haben eigene Tools (sonst CHECK-RAISE mit Owner-Alarm bzw.
    -- ein einbeiniger Transfer ohne Gegenbein).
    IF v_cat_raw NOT IN ('other', 'fee', 'interest') THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Category ' || v_cat_raw || ' cannot be booked as a single transaction. Use the matching tool: '
                   || 'transfers -> book_transfer, buy/sell/dividend -> the depot tools, loan movements -> the loan '
                   || 'tools, balance corrections -> reconcile_account. Allowed here: other, fee, interest.');
    END IF;
    v_cat := v_cat_raw::finance.transaction_category;

    -- Kontotyp: Depot-/Kreditkonten tragen keine freien Geld-Buchungen.
    v_reason := finance.fn_bookable_account_reason(v_account);
    IF v_reason IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', v_reason);
    END IF;

    -- Rundung auf die Waehrungseinheit des Kontos vor dem Buchen -> Rueckgabe = gespeicherter Wert.
    v_amount := finance.fn_round_money(v_amount, (SELECT a.currency FROM finance.accounts a WHERE a.id = v_account));
    IF v_amount IS NULL OR v_amount <= 0 THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Amount must be a positive number, got ' || COALESCE((p->>'amount'), 'null') || '.');
    END IF;

    v_signed := CASE v_dir WHEN 'outflow' THEN -v_amount ELSE v_amount END;

    -- 'fee' ist outflow-only (freundlicher als der Tabellen-CHECK).
    IF v_cat = 'fee' AND v_signed > 0 THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Category fee requires an outflow (an expense), but the direction is inflow.');
    END IF;
    -- Strafzins/Verwahrentgelt ist fee (Zins-Pfad bleibt habensaldo-only). Ausnahme: die negative Zinskorrektur des
    -- Kontoauszug-Abgleichs (fn_apply_bank_statement setzt interest_correction; das Tool reicht den Key nicht durch).
    IF v_cat = 'interest' AND v_signed < 0 AND NOT COALESCE((p->>'interest_correction')::boolean, false) THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Interest can only be booked as an inflow. Negative interest or a custody charge is a fee: book it with category fee.');
    END IF;

    v_refusal := finance.fn_future_date_refusal(p, v_date);
    IF v_refusal IS NOT NULL THEN RETURN v_refusal; END IF;
    -- Reihenfolge wie fn_book_transfer: greifen beide, gewinnt der Startbetrag. Der naechste Schritt steht bei beiden
    -- dabei, sonst bucht das Modell mit anderem Datum erneut.
    v_reason := finance.fn_opening_balance_reason(v_account, v_date);
    IF v_reason IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'before_opening', 'reason', v_reason
            || ' Nothing was booked. If the money really moved on a later day, book it with that day; otherwise it is'
            || ' already counted in the starting balance. Never pick another date just to get it through.');
    END IF;
    v_reason := finance.fn_reconciled_reason(v_account, v_date);
    IF v_reason IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'reconciled', 'reason', v_reason
            || ' Nothing was booked. If the money really moved on a later day, book it with that day; if it moved later'
            || ' on the reconciliation day itself, reconcile the account with the current balance instead. Never pick'
            || ' another date just to get it through.');
    END IF;

    v_desc := COALESCE(v_desc, CASE v_dir WHEN 'outflow' THEN 'Ausgabe' ELSE 'Einnahme' END);

    -- Karten-Hinweis vor dem Insert (sonst faende die Pruefung die eigene Zeile): moegliche Doppelbuchung
    v_card := finance.fn_possible_duplicate_note(v_account, v_signed, v_date);

    INSERT INTO finance.transactions
        (account_id, amount, transaction_date, category, description)
    VALUES (v_account, v_signed, v_date, v_cat, v_desc)
    RETURNING id INTO v_tx;

    SELECT balance INTO v_bal
    FROM finance.account_balances WHERE account_id = v_account;

    -- Reserve-Waechter nur bei Outflow: eine Gutschrift kann keinen Breach erzeugen (sonst falsche „du hast
    -- eingegriffen"-Meldung). Bei Breach faltet die fn das Objekt als Post-State-Kategorie 3 ein; der Agent
    -- spricht den Owner proaktiv an (kein Block, der Spend war legitim).
    -- Ueber die geteilte Dedup-Schicht gaten: die Note nur beim Uebergang nicht-breached->breached falten (Latch
    -- kippt). Bleibt das Konto breached (zweiter un-getaggter Spend), unterdrueckt fn_should_notify die
    -- Wiederholung; der Re-Arm laeuft im Saldo-Trigger (Saldo wieder >= reserved).
    IF v_signed < 0 THEN
        v_breach := finance.fn_reserve_breach(v_account);
        IF v_breach IS NOT NULL AND NOT core.fn_should_notify('finance', 'reserve_breach:' || v_account) THEN
            v_breach := NULL;   -- bereits gemeldet (Latch fired) -> Note unterdruecken
        ELSIF v_breach IS NOT NULL THEN
            PERFORM core.fn_mark_told('finance', p->>'chat_id', 'reserve_breach:' || v_account);
        END IF;
    END IF;

    RETURN jsonb_build_object('ok', true, 'tx_id', v_tx, 'amount', v_signed, 'account_balance', v_bal,
        'effective', (v_dates->'resolved') || jsonb_build_object('transaction_date', v_date),
        'card_lines', v_card)
        || CASE WHEN v_breach IS NOT NULL THEN jsonb_build_object('reserve_breach', v_breach) ELSE '{}'::jsonb END;
END;
$$;
