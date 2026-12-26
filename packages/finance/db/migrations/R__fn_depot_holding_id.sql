-- ============================================================
-- fn_depot_holding_id (WRITE-Baustein) -- Position eines Depots suchen und auf Wunsch anlegen
--   Gesucht wird per ISIN, Krypto ohne ISIN per Symbol. Gross-/Kleinschreibung ist egal, sonst legte ein Kauf "btc" neben "BTC" eine
--   zweite Position an; Gespeichertes bleibt, und wo beide Schreibweisen schon stehen, geht der genaue Treffer vor.
--   Die eine Adresse fuer Kauf (fn_book_stock_buy), Staking-Ertrag (fn_book_reward) und fn_savings_plan_next_execution.
--   Eine fruehere ISIN fuehrt zur heutigen Position (fn_current_isin).
--   p_create (NULL = nur suchen): {name, currency (Default EUR), asset_class?, provider_symbol?, quote_currency?}; nur beim Anlegen
--   gesetzt, eine bestehende Position behaelt ihre Werte. Rueckgabe: holding_id | NULL (nicht gefunden, p_create NULL).
--   Tests: tests/db/finance/test_fn_book_stock_buy.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_depot_holding_id(p_depot int, p_isin text, p_symbol text, p_create jsonb DEFAULT NULL)
RETURNS int LANGUAGE plpgsql AS $$
DECLARE
    v_id INT;
BEGIN
    p_isin := finance.fn_current_isin(p_depot, p_isin);
    SELECT id INTO v_id FROM finance.depot_holdings
    WHERE account_id = p_depot
      AND ((p_isin IS NOT NULL AND upper(isin) = upper(btrim(p_isin)))
           OR (p_isin IS NULL AND isin IS NULL AND upper(symbol) = upper(btrim(p_symbol))))
    ORDER BY (COALESCE(isin, symbol) = COALESCE(p_isin, p_symbol)) DESC, id LIMIT 1;
    IF v_id IS NULL AND p_create IS NOT NULL THEN
        INSERT INTO finance.depot_holdings
            (account_id, isin, symbol, name, shares, average_purchase_price, currency, asset_class, provider_symbol, quote_currency)
        VALUES (p_depot, p_isin, p_symbol, COALESCE(NULLIF(p_create->>'name', ''), p_symbol), 0, NULL,
                COALESCE(NULLIF(p_create->>'currency', ''), 'EUR'), NULLIF(p_create->>'asset_class', ''),
                NULLIF(p_create->>'provider_symbol', ''), NULLIF(p_create->>'quote_currency', ''))
        RETURNING id INTO v_id;
    END IF;
    RETURN v_id;
END;
$$;
