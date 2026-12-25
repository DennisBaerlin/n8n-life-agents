-- ============================================================
-- fn_offset_confirmed_trade (ATOMIC WRITE, Hilfs-fn von fn_book_stock_buy/fn_book_stock_sell) -- Kauf/Verkauf, der schon im Kontostand steckt
--   Liegt die eben gebuchte Kauf-/Verkaufs-Zeile laut fn_reconciled_reason oder fn_opening_balance_reason im bestaetigten
--   Stand oder Startbetrag ihres Kontos, kommt eine Gegenbuchung category 'balance_offset' dazu (gleiche Hoehe umgekehrt,
--   gleiches Datum, gemeinsame group_id): Stuecke, Einstand und Rendite entstehen wie immer, der Kontostand bleibt, ein Void
--   entfernt beide. Nicht 'position_takeover': Rendite und Monats-Check hielten den Kauf sonst fuer eine Bestandsuebernahme.
--   Der Aufrufer sperrt vorher finance.account_balances des Kontos (sonst uebersieht die Pruefung einen gleichzeitigen
--   Abgleich) und liest den neuen Saldo danach. Form: CHECK finance_transactions_balance_offset_shape.
--   Eingabe: p_tx_id (Zeile ohne group_id).
--   Rueckgabe: NULL = Buchung zaehlt normal, sonst card_lines mit dem Hinweis {date, balance}; date = Tag des Standes, bei
--   Abgleich und Startbetrag zugleich der spaetere.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_offset_confirmed_trade(p_tx_id int)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_tx    finance.transactions%ROWTYPE;
    v_acct  finance.accounts%ROWTYPE;
    v_day   DATE;
    v_group UUID := gen_random_uuid();
BEGIN
    SELECT * INTO STRICT v_tx FROM finance.transactions WHERE id = p_tx_id;
    SELECT * INTO STRICT v_acct FROM finance.accounts WHERE id = v_tx.account_id;
    v_day := GREATEST(
        CASE WHEN finance.fn_reconciled_reason(v_acct.id, v_tx.transaction_date) IS NOT NULL THEN v_acct.last_reconciled_at END,
        CASE WHEN finance.fn_opening_balance_reason(v_acct.id, v_tx.transaction_date) IS NOT NULL THEN v_acct.opening_balance_date END);
    IF v_day IS NULL THEN
        RETURN NULL;
    END IF;
    UPDATE finance.transactions SET group_id = v_group WHERE id = p_tx_id;
    INSERT INTO finance.transactions (account_id, amount, transaction_date, category, description, group_id)
    VALUES (v_acct.id, -v_tx.amount, v_tx.transaction_date, 'balance_offset', left('Gegenbuchung ' || COALESCE(v_tx.description, ''), 255), v_group);
    RETURN jsonb_build_array(jsonb_build_object('kind', 'note', 'value', 'finance.note.trade_in_confirmed_balance',
        'params', jsonb_build_object('date', core.fn_ui_date(v_day),
                                     'balance', core.fn_ui_money(finance.fn_get_balance(v_acct.id), v_acct.currency))));
END;
$$;

-- ============================================================
-- fn_release_trade_offsets (ATOMIC WRITE, Hilfs-fn von fn_void_bank_statement) -- Kaeufe/Verkaeufe nach der Ruecknahme wieder zaehlen
--   Loescht (mit Zeile in finance.transaction_audit) die 'balance_offset'-Gegenbuchungen des Kontos, die kein bestaetigter
--   Stand und kein Startbetrag mehr deckt; der Kauf/Verkauf bleibt ohne group_id stehen und aendert den Kontostand wieder.
--   Der Aufrufer hat accounts.last_reconciled_* vorher zurueckgesetzt.
--   Eingabe: p_account_id. Rueckgabe: card_lines, je Buchung eine Zeile {symbol, date, amount} ('[]' = nichts freigegeben).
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

    WITH u AS (
        UPDATE finance.transactions SET group_id = NULL WHERE group_id = ANY(v_groups)
        RETURNING id, holding_id, account_id, category::text AS category, transaction_date, amount
    )
    SELECT COALESCE(jsonb_agg(jsonb_build_object('kind', 'note', 'value',
               CASE u.category WHEN 'buy' THEN 'finance.note.trade_counts_again_buy' ELSE 'finance.note.trade_counts_again_sell' END,
               'params', jsonb_build_object('symbol', COALESCE(h.symbol, h.name, h.isin), 'date', core.fn_ui_date(u.transaction_date),
                                            'amount', core.fn_ui_money(u.amount, a.currency, true)))
               ORDER BY u.transaction_date, u.id), '[]'::jsonb)
    INTO v_lines
    FROM u JOIN finance.depot_holdings h ON h.id = u.holding_id JOIN finance.accounts a ON a.id = u.account_id;
    RETURN v_lines;
END;
$$;
