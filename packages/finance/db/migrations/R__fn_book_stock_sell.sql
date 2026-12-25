-- ============================================================
-- fn_book_stock_sell (ATOMIC WRITE)
--   Eine Verkaufs-Transaktion auf das Verrechnungskonto. Order-Gebuehr
--   wird in amount gefaltet (mindert den Erloes) und separat in order_fee
--   gespeichert; shares-Delta ist negativ (-verkaufte Stuecke). Die Sell-Gebuehr geht nie in
--   average_purchase_price ein (gleitender Durchschnitt, fn_holding_avg_cost).
--   Eingabe jsonb: settlement_id, holding_id, shares (positiver Eingabewert), price_per_share (Pflicht, es sei denn
--   total_credited), order_fee, transaction_date (ISO oder relativ, leer = heute), symbol (fuer description);
--   optional quote_currency (Waehrung des genannten Kurses), total_credited (statt Kurs: Gutschrift nach Gebuehr in
--   Kontowaehrung = Buchungsbetrag, Kurs rechnet die fn), price_currency_confirmed (bool, Kurs belegt in
--   Kontowaehrung: Kontoauszug/Broker-Datei), savings_goal_name (siehe Umschichten).
--   Kurswaehrung (genannt, sonst gespeicherte Notierung der Position) != Verrechnungskonto ohne Gutschrift ->
--   {ok:false, code:'price_currency_mismatch', price_currency, settlement_currency}; keine bekannt -> {ok:false, code:'price_currency_missing'}.
--   Rueckgabe: ok:true -> {ok:true, sell_tx_id, settlement_balance (neuer Saldo des Verrechnungskontos), settlement_change
--   (DB-Delta; 0 mit Hinweis in card_lines, wenn der Verkauf schon im bestaetigten Stand oder Startbetrag steckt:
--   fn_offset_confirmed_trade), proceeds (gebuchter Netto-Erloes), remaining_shares (Trigger-gepflegt), effective, card_lines?}. ok:false ohne Write und ohne RAISE
--   ({reason, ...}; das Tool reicht reason an den Agenten): oversell (mit available, requested), nicht-positive
--   oder unlesbare shares/Kurs, unlesbare (fn_resolve_numeric_inputs) oder negative Gebuehr, > 8 Stueck-Stellen oder Erloes <= 0 Cent via fn_trade_amount_reason, Kurswaehrung
--   (s. o.), total_credited und Kurs widersprechen sich, {code:'invalid_date'}, {code:'corporate_action_after'} (fn_corporate_action_guard).
--   RAISE nur fuer echte Ausnahmen (Holding-not-found = Tool faengt es vor dem Gate ab).
--   Umschichten fuer ein Sparziel (Hilfe vor dem Zieldatum): optional savings_goal_name (aktives Ziel,
--   fn_resolve_savings_goal). Dann haengt die fn zwei Journal-Zeilen kind='derisk'
--   an (source_tx_id = Verkauf, value_date = Verkaufsdatum, Waehrung des Verrechnungskontos = Depot-Waehrung): Depot -m,
--   Verrechnungskonto +m, m = min(Depot-Anteil des Ziels, Erloes) -> das Geld liegt danach als Ziel-Geld auf dem
--   Konto, der Fortschritt bleibt gleich; ein Void storniert beide (fn_void_transaction). ok:false ohne Verkauf:
--   Ziel nicht eindeutig, kein Geld des Ziels in diesem Depot, Waehrung Verrechnungskonto != Depot, fehlender
--   FX-Kurs. Rueckgabe dann zusaetzlich derisk_amount (m) und current_amount (Ziel-Stand EUR).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_book_stock_sell(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_settle  INT     := (p->>'settlement_id')::int;
    v_holding INT     := (p->>'holding_id')::int;
    v_shares  NUMERIC := finance.fn_parse_numeric_or_null(p->>'shares', false);   -- positiver Eingabewert; unlesbar -> NULL
    -- 0 = nicht genannt (Tool-Default bei total_credited; ein Kurs 0 ist ohnehin ungueltig)
    v_price   NUMERIC := NULLIF(finance.fn_parse_numeric_or_null(p->>'price_per_share', false), 0);
    v_quote   TEXT    := finance.fn_normalize_currency(NULLIF(p->>'quote_currency', ''));
    v_confirmed BOOLEAN := COALESCE(NULLIF(p->>'price_currency_confirmed', '')::boolean, false);
    v_total   NUMERIC;   -- total_credited, geparst
    v_derived NUMERIC;
    v_pccy    TEXT;
    v_fee     NUMERIC := COALESCE(finance.fn_parse_numeric_or_null(p->>'order_fee', false), 0);
    v_date    DATE;
    v_avail   NUMERIC;
    v_sell    INT;
    v_bal     NUMERIC;
    v_remain  NUMERIC;
    v_reason  TEXT;
    v_proceeds NUMERIC;
    v_dates   JSONB;
    v_goal_name TEXT := NULLIF(btrim(p->>'savings_goal_name'), '');
    v_goal_res RECORD;
    v_goal    INT;
    v_depot   INT;
    v_dccy    TEXT;
    v_sccy    TEXT;
    v_dshare  NUMERIC;   -- Depot-Anteil des Ziels in EUR
    v_rate    NUMERIC;   -- Depot-Waehrung je EUR am Verkaufsdatum (Erloes / Erloes in EUR)
    v_m       NUMERIC;   -- umgeschichteter Betrag (Depot-/Settlement-Waehrung)
    v_cur     NUMERIC;
    v_bal_before NUMERIC;
    v_card    JSONB;     -- Hinweis, wenn der Verkauf schon im Kontostand steckt
BEGIN
    v_dates := finance.fn_resolve_inputs(core.fn_resolve_input_dates(p, ARRAY['transaction_date']), ARRAY['order_fee']);
    IF NOT (v_dates->>'ok')::boolean THEN RETURN v_dates; END IF;
    p := v_dates->'p';
    v_date := COALESCE(NULLIF(p->>'transaction_date', '')::date, core.fn_today());   -- leer = heute (DB-Default)
    -- Gebuehr auf Cent (order_fee numeric(12,2)): Betrag und order_fee entstehen aus demselben Wert.
    v_fee := round(v_fee, 2);
    IF v_fee < 0 THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'Order fee must not be negative, got ' || v_fee || '.');
    END IF;
    IF v_shares IS NULL OR v_shares <= 0 THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Share count must be a positive number, got ' || COALESCE(p->>'shares', 'null') || '.');
    END IF;
    -- unlesbarer Kurs: ablehnen, auch neben total_credited (sonst still aus dem Gesamtbetrag abgeleitet)
    IF NULLIF(btrim(p->>'price_per_share'), '') IS NOT NULL
       AND finance.fn_parse_numeric_or_null(p->>'price_per_share', false) IS NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Price per share must be a positive number, got ' || (p->>'price_per_share') || '.');
    END IF;
    IF NULLIF(p->>'total_credited', '') IS NOT NULL THEN
        v_total := finance.fn_parse_numeric_or_null(p->>'total_credited', true);
        IF v_total IS NULL OR v_total <= 0 THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'total_credited (the amount credited after fees) must be a positive number, got ' || (p->>'total_credited') || '.');
        END IF;
        v_derived := finance.fn_unit_price_from_total(v_total + v_fee, v_shares);
        IF v_price IS NOT NULL AND round(v_price, 8) IS DISTINCT FROM v_derived THEN
            RETURN jsonb_build_object('ok', false, 'reason', 'Give either price_per_share or total_credited, they do not match.');
        END IF;
        v_price := v_derived;
    END IF;
    IF v_price IS NULL OR v_price <= 0 THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Price per share must be a positive number, got ' || COALESCE(v_price::text, 'null') || '.');
    END IF;
    -- > 8 Stueck-Stellen / Erloes nach Gebuehr <= 0 Cent -> {ok:false} (sonst CHECK-RAISE sell amount>0 mit
    -- Owner-Alert); eine Adresse mit fn_book_stock_buy.
    v_reason := finance.fn_trade_amount_reason(v_shares, v_shares * v_price - v_fee);
    IF v_reason IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', v_reason);
    END IF;

    -- Konto vor Position sperren (Grund: fn_book_stock_buy)
    PERFORM 1 FROM finance.account_balances WHERE account_id = v_settle FOR UPDATE;
    SELECT balance INTO v_bal_before FROM finance.account_balances WHERE account_id = v_settle;
    -- Holding-not-found bleibt RAISE-Backstop (Tool faengt es vor dem Gate ab).
    -- FOR UPDATE: Holding-Zeile sperren (Cron und Chat) -> kein TOCTOU zwischen Oversell-Pruefung und Insert.
    SELECT shares INTO v_avail FROM finance.depot_holdings WHERE id = v_holding FOR UPDATE;
    IF v_avail IS NULL THEN
        RAISE EXCEPTION 'Holding % not found.', v_holding;
    END IF;

    v_card := finance.fn_corporate_action_guard(v_holding, v_date);
    IF v_card IS NOT NULL THEN RETURN v_card; END IF;

    -- Kurs in anderer oder unbekannter Waehrung als das Gutschrift-Konto: nie 1:1 gutschreiben, nie schaetzen (Regel wie fn_book_stock_buy).
    IF v_total IS NULL AND NOT v_confirmed THEN
        SELECT currency INTO v_sccy FROM finance.accounts WHERE id = v_settle;
        v_pccy := COALESCE(v_quote, (SELECT h.quote_currency FROM finance.depot_holdings h WHERE h.id = v_holding));
        IF v_pccy IS NULL THEN
            RETURN jsonb_build_object('ok', false, 'code', 'price_currency_missing',
                'reason', 'The currency of the sale price is unknown. Pass the currency the user named as quote_currency; '
                       || 'if the user named none, ask which currency the price is in, or how much ' || v_sccy || ' was actually credited after fees (then call again with total_credited).');
        END IF;
        IF v_pccy IS DISTINCT FROM v_sccy THEN
            RETURN jsonb_build_object('ok', false, 'code', 'price_currency_mismatch',
                'reason', 'The sale price is in ' || v_pccy || ' but the settlement account is in ' || v_sccy
                       || '. Do not convert or estimate. Ask the user how much ' || v_sccy || ' was actually credited after fees, '
                       || 'and call again with that amount as total_credited and price_per_share empty.',
                'price_currency', v_pccy, 'settlement_currency', v_sccy);
        END IF;
    END IF;

    -- Oversell: der Agent fragt nach, wie viele verkauft werden sollen.
    IF v_shares > v_avail THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Cannot sell ' || v_shares || ' shares: only ' || v_avail
                   || ' available in this holding. Ask the user how many to sell (max ' || v_avail || ').',
            'available', v_avail,
            'requested', v_shares);
    END IF;

    -- Umschichten fuer ein Sparziel: alles vor dem Write pruefen (Ziel, Ziel-Geld im Depot, Waehrung, Kurs).
    IF v_goal_name IS NOT NULL THEN
        SELECT r.id, r.hit_count INTO v_goal_res FROM finance.fn_resolve_savings_goal(v_goal_name, TRUE) r;
        IF v_goal_res.hit_count IS DISTINCT FROM 1 THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'Savings goal "' || v_goal_name || '" resolves to ' || COALESCE(v_goal_res.hit_count, 0)
                       || ' active goals - ask the user which goal the sale belongs to.');
        END IF;
        v_goal := v_goal_res.id;
        SELECT h.account_id, a.currency INTO v_depot, v_dccy
        FROM finance.depot_holdings h JOIN finance.accounts a ON a.id = h.account_id WHERE h.id = v_holding;
        SELECT currency INTO v_sccy FROM finance.accounts WHERE id = v_settle;
        IF v_sccy IS DISTINCT FROM v_dccy THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'Cross-currency goal-linked sale not supported: the settlement account is ' || COALESCE(v_sccy, '?')
                       || ' but the depot is ' || COALESCE(v_dccy, '?') || '. Book the sale without the savings goal.');
        END IF;
        SELECT share_eur INTO v_dshare FROM finance.savings_goal_account_share WHERE goal_id = v_goal AND account_id = v_depot;
        IF COALESCE(v_dshare, 0) <= 0 THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'Savings goal "' || v_goal_name || '" has no money in this depot - book the sale without the goal, '
                       || 'or earmark the money first (tool_book_savings_reservation).');
        END IF;
        v_proceeds := COALESCE(v_total, round(v_shares * v_price - v_fee, 2));
        v_rate := v_proceeds / NULLIF(finance.fn_to_eur(v_proceeds, v_sccy, v_date), 0);
        IF v_rate IS NULL THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'No exchange rate for ' || v_sccy || ' on ' || v_date || ' - the goal share cannot be moved.');
        END IF;
        v_m := round(LEAST(v_dshare * v_rate, v_proceeds), 2);
    END IF;

    -- amount positiv (credit zum Settlement-Konto); shares negativ (Anteile gehen weg).
    INSERT INTO finance.transactions
        (account_id, amount, transaction_date, category, holding_id, shares, order_fee, description)
    VALUES (
        v_settle,
        COALESCE(v_total, (v_shares * v_price) - v_fee),
        v_date,
        'sell',
        v_holding,
        -v_shares,
        v_fee,
        'Verkauf ' || (p->>'shares') || ' ' || COALESCE(NULLIF(p->>'symbol', ''), 'Papier') ||
        ' @ ' || CASE WHEN v_total IS NOT NULL THEN trim_scale(v_price)::text ELSE p->>'price_per_share' END || ' (Gebühr ' || COALESCE(p->>'order_fee', '0') || ')'
    )
    RETURNING id, amount INTO v_sell, v_proceeds;   -- proceeds = der gebuchte Cent-Betrag

    -- Umschichten: Depot -m, Verrechnungskonto +m (derisk, append-only, stornierbar ueber source_tx_id).
    IF v_goal IS NOT NULL AND v_m > 0 THEN
        INSERT INTO finance.savings_goal_reserve_entries
            (savings_goal_id, account_id, delta_native, currency, value_date, source_tx_id, kind)
        VALUES (v_goal, v_depot, -v_m, v_sccy, v_date, v_sell, 'derisk'),
               (v_goal, v_settle, v_m, v_sccy, v_date, v_sell, 'derisk');
        SELECT current_amount INTO v_cur FROM finance.savings_goal_progress WHERE id = v_goal;
    END IF;

    v_card := finance.fn_offset_confirmed_trade(v_sell);
    -- Post-State nach den Triggern: Verrechnungskonto-Saldo + Rest-Stuecke.
    SELECT balance INTO v_bal
    FROM finance.account_balances WHERE account_id = v_settle;
    SELECT shares INTO v_remain
    FROM finance.depot_holdings WHERE id = v_holding;

    RETURN jsonb_build_object('ok', true, 'sell_tx_id', v_sell,
        'settlement_balance', v_bal,
        'settlement_change', v_bal - COALESCE(v_bal_before, 0),
        'proceeds', v_proceeds,
        'remaining_shares', v_remain,
        'effective', (v_dates->'resolved') || jsonb_build_object('transaction_date', v_date, 'order_fee', v_fee)
                      || CASE WHEN v_total IS NOT NULL THEN jsonb_build_object('price_per_share', v_price) ELSE '{}'::jsonb END)
        || CASE WHEN v_card IS NOT NULL THEN jsonb_build_object('card_lines', v_card) ELSE '{}'::jsonb END
        || CASE WHEN v_goal IS NOT NULL
                THEN jsonb_build_object('derisk_amount', v_m, 'current_amount', round(COALESCE(v_cur, 0), 2))
                ELSE '{}'::jsonb END;
END;
$$;
