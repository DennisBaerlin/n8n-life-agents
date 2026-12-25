-- ============================================================
-- fn_offset_confirmed_trade (ATOMIC WRITE, Hilfs-fn) -- eine Buchung, die schon im Kontostand steckt
--   Gerufen von fn_book_stock_buy/fn_book_stock_sell, fn_settle_loan, fn_create_loan (Auszahlung) und fn_sell_real_estate.
--   Liegt die eben gebuchte Zeile laut fn_reconciled_reason oder fn_opening_balance_reason im bestaetigten Stand oder Startbetrag
--   ihres Kontos, kommt eine Gegenbuchung category 'balance_offset' dazu (gleiche Hoehe umgekehrt, gleiches Datum, gemeinsame
--   group_id, dieselbe loan_id): Der Vorgang selbst (Stuecke, Restschuld, Verkauf) entsteht wie immer, der Kontostand bleibt, ein
--   Void entfernt alles. Nicht 'position_takeover': Rendite und Monats-Check hielten den Kauf sonst fuer eine Bestandsuebernahme.
--   Der Aufrufer sperrt vorher finance.account_balances des Kontos (sonst uebersieht die Pruefung einen gleichzeitigen
--   Abgleich) und liest den neuen Saldo danach. Form: CHECK finance_transactions_balance_offset_shape.
--   Eingabe: p_tx_id (das Geld-Bein; eine vorhandene group_id bleibt).
--   Rueckgabe: NULL = Buchung zaehlt normal, sonst card_lines mit dem Hinweis {date, balance}; date = Tag des Standes, bei
--   Abgleich und Startbetrag zugleich der spaetere.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_offset_confirmed_trade(p_tx_id int)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_tx    finance.transactions%ROWTYPE;
    v_acct  finance.accounts%ROWTYPE;
    v_day   DATE;
BEGIN
    SELECT * INTO STRICT v_tx FROM finance.transactions WHERE id = p_tx_id;
    SELECT * INTO STRICT v_acct FROM finance.accounts WHERE id = v_tx.account_id;
    v_day := GREATEST(
        CASE WHEN finance.fn_reconciled_reason(v_acct.id, v_tx.transaction_date) IS NOT NULL THEN v_acct.last_reconciled_at END,
        CASE WHEN finance.fn_opening_balance_reason(v_acct.id, v_tx.transaction_date) IS NOT NULL THEN v_acct.opening_balance_date END);
    IF v_day IS NULL THEN
        RETURN NULL;
    END IF;
    IF v_tx.group_id IS NULL THEN
        v_tx.group_id := gen_random_uuid();
        UPDATE finance.transactions SET group_id = v_tx.group_id WHERE id = p_tx_id;
    END IF;
    INSERT INTO finance.transactions (account_id, amount, transaction_date, category, loan_id, description, group_id)
    VALUES (v_acct.id, -v_tx.amount, v_tx.transaction_date, 'balance_offset', v_tx.loan_id,
            left('Gegenbuchung ' || COALESCE(v_tx.description, ''), 255), v_tx.group_id);
    RETURN jsonb_build_array(jsonb_build_object('kind', 'note', 'value',
        CASE WHEN v_tx.holding_id IS NULL THEN 'finance.note.booking_in_confirmed_balance' ELSE 'finance.note.trade_in_confirmed_balance' END,
        'params', jsonb_build_object('date', core.fn_ui_date(v_day),
                                     'balance', core.fn_ui_money(finance.fn_get_balance(v_acct.id), v_acct.currency))));
END;
$$;

-- ============================================================
-- fn_release_trade_offsets (ATOMIC WRITE, Hilfs-fn von fn_void_bank_statement) -- Buchungen nach der Ruecknahme wieder zaehlen
--   Loescht (mit Zeile in finance.transaction_audit) die 'balance_offset'-Gegenbuchungen des Kontos, die kein bestaetigter
--   Stand und kein Startbetrag mehr deckt; die Buchung selbst bleibt und aendert den Kontostand wieder. Ihre group_id faellt nur weg,
--   wenn sie allein uebrig bleibt (Kauf, Verkauf); Abloesung und Auszahlung bleiben mit ihrem Kredit-Bein ein Paar.
--   Der Aufrufer hat accounts.last_reconciled_* vorher zurueckgesetzt.
--   Eingabe: p_account_id. Rueckgabe: card_lines, je Buchung eine Zeile {symbol | name, date, amount} ('[]' = nichts freigegeben).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_release_trade_offsets(p_account_id int)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_groups UUID[];
    v_lines  JSONB;
BEGIN
    WITH d AS (
        DELETE FROM finance.transactions o
        WHERE o.account_id = p_account_id AND o.category::text = 'balance_offset'
          AND finance.fn_reconciled_reason(o.account_id, o.transaction_date) IS NULL
          AND finance.fn_opening_balance_reason(o.account_id, o.transaction_date) IS NULL
        RETURNING o.*
    ), a AS (
        INSERT INTO finance.transaction_audit (transaction_id, payload) SELECT d.id, to_jsonb(d.*) FROM d
    )
    SELECT array_agg(group_id) INTO v_groups FROM d;

    SELECT COALESCE(jsonb_agg(jsonb_build_object('kind', 'note', 'value',
               CASE t.category::text WHEN 'buy' THEN 'finance.note.trade_counts_again_buy' WHEN 'sell' THEN 'finance.note.trade_counts_again_sell'
                    WHEN 'settlement' THEN 'finance.note.payoff_counts_again' WHEN 'disbursement' THEN 'finance.note.payout_counts_again'
                    ELSE 'finance.note.sale_counts_again' END,
               'params', jsonb_strip_nulls(jsonb_build_object('symbol', COALESCE(h.symbol, h.name, h.isin), 'name', COALESCE(l.name, e.name)))
                         || jsonb_build_object('date', core.fn_ui_date(t.transaction_date), 'amount', core.fn_ui_money(t.amount, a.currency, true)))
               ORDER BY t.transaction_date, t.id), '[]'::jsonb)
    INTO v_lines
    FROM finance.transactions t
    JOIN finance.accounts a ON a.id = t.account_id
    LEFT JOIN finance.depot_holdings h ON h.id = t.holding_id
    LEFT JOIN finance.loans l ON l.id = t.loan_id
    LEFT JOIN finance.real_estate e ON e.sale_tx_id = t.id
    WHERE t.group_id = ANY(v_groups) AND t.account_id = p_account_id AND t.category::text <> 'corporate_action';

    UPDATE finance.transactions t SET group_id = NULL
     WHERE t.group_id = ANY(v_groups) AND NOT EXISTS (SELECT 1 FROM finance.transactions x WHERE x.group_id = t.group_id AND x.id <> t.id);
    RETURN v_lines;
END;
$$;
