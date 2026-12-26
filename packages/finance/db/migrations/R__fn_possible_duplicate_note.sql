-- ============================================================
-- fn_possible_duplicate_note (READ, STABLE — Karten-Hinweis "moegliche Doppelbuchung")
--   Deterministische, hohe Schwelle statt Prompt-Suche: innerhalb von +-3 Tagen um p_date gibt es schon eine Buchung mit genau
--   diesem Betrag (mit Vorzeichen) auf p_account. Kauf (p_holding gesetzt): schon ein Kauf derselben Position mit gleichem Betrag
--   oder gleicher Stueckzahl; eines reicht, weil von Hand oft gerundet oder ohne Gebuehr eingetragen wird.
--   Eingabe: p_account, p_signed_amount, p_date, optional p_holding, p_shares. Rueckgabe = card_lines-Array (leer oder eine Note):
--     [{kind:'note', value:'finance.note.possible_duplicate', params:{date, amount}}]
--     [{kind:'note', value:'finance.note.possible_duplicate_buy', params:{date, name, shares, amount}}]
--   Kein Block: legitime Wiederholungen (Tankstelle, Abo) bleiben buchbar, der Nutzer sieht den Hinweis auf der Karte.
--   Konsumenten: fn_book_transaction, fn_book_transfer (Abgangskonto), fn_book_stock_buy.
-- ============================================================
DROP FUNCTION IF EXISTS finance.fn_possible_duplicate_note(int, numeric, date);
CREATE OR REPLACE FUNCTION finance.fn_possible_duplicate_note(p_account int, p_signed_amount numeric, p_date date,
                                                              p_holding int DEFAULT NULL, p_shares numeric DEFAULT NULL)
RETURNS jsonb
LANGUAGE sql
STABLE
AS $$
    SELECT COALESCE((
        SELECT jsonb_build_array(jsonb_build_object('kind', 'note',
                   'value', 'finance.note.possible_duplicate' || CASE WHEN p_holding IS NULL THEN '' ELSE '_buy' END,
                   'params', jsonb_build_object('date', core.fn_ui_date(t.transaction_date),
                                                'amount', core.fn_ui_money(abs(t.amount), a.currency))
                       || CASE WHEN p_holding IS NULL THEN '{}'::jsonb
                               ELSE jsonb_build_object('name', h.name, 'shares', core.fn_ui_num(t.shares, 8)) END))
          FROM finance.transactions t
          JOIN finance.accounts a ON a.id = t.account_id
          LEFT JOIN finance.depot_holdings h ON h.id = p_holding
         WHERE CASE WHEN p_holding IS NULL THEN t.account_id = p_account AND t.amount = p_signed_amount
                    ELSE t.holding_id = p_holding AND t.category::text = 'buy' AND (t.amount = p_signed_amount OR t.shares = p_shares) END
           AND abs(t.transaction_date - p_date) <= 3
         ORDER BY abs(t.transaction_date - p_date), t.id DESC
         LIMIT 1), '[]'::jsonb);
$$;
