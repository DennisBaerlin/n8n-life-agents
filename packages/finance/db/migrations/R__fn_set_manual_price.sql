-- ============================================================
-- fn_set_manual_price (ATOMIC WRITE) -- Wertpapierkurs von Hand, wenn der Kurs-Abruf fuer eine Position nichts liefert
--   Schreibt finance.market_prices unter dem Symbol der Position (Quelle fn_manual_rate_source(); ein Kurs desselben Tags
--   wird ersetzt; umgekehrt ersetzt ein spaeterer Feed-Kurs desselben Tags den Hand-Kurs, fn_upsert_market_prices). Kurswaehrung = die des juengsten Kurses, sonst COALESCE(quote_currency, currency) der Position (wie
--   fn_upsert_market_prices). Ein Hand-Kurs veraltet erst nach finance.manual_rate_stale_days (fn_price_status).
--   Gerufen von fn_set_holding.
--   Eingabe jsonb: holding_id (Pflicht), price (Pflicht, Rohwert je Anteil, auch "12,40"), price_date (optional, auch relativ,
--   Default heute, nicht in der Zukunft), check_only (optional, 'true' = nur pruefen: {ok:true} ohne Write).
--   Rueckgabe: {ok:true, holding_id, symbol, price, currency, as_of, price_status (Status des juengsten Kurses danach),
--     card_lines, previous_price/previous_as_of (juengster frueherer Kurs), far_pct/far_direction (nur ueber
--     manual_rate_far_pct)}.
--   {ok:false, reason, code?} ohne Write: code missing_required (kein Kurs), Kurs nicht positiv/unlesbar, Datum in der
--     Zukunft, code invalid_date (fn_resolve_input_dates), code split_missing (der Kurs zaehlte nicht, fn_split_missing).
--     RAISE: Position nicht gefunden.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_set_manual_price(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_h      RECORD;
    v_price  NUMERIC;
    v_date   DATE;
    v_ccy    TEXT;
    v_prev   RECORD;
    v_last   RECORD;
    v_far    JSONB;
    v_dates  JSONB;
    v_split  JSONB;
BEGIN
    v_dates := core.fn_resolve_input_dates(p, ARRAY['price_date']);
    IF NOT (v_dates->>'ok')::boolean THEN RETURN v_dates; END IF;
    p := v_dates->'p';
    SELECT h.id, h.symbol, h.name, COALESCE(h.quote_currency, h.currency) AS ccy INTO v_h
      FROM finance.depot_holdings h WHERE h.id = NULLIF(p->>'holding_id', '')::int;
    IF v_h.id IS NULL THEN
        RAISE EXCEPTION 'fn_set_manual_price: holding % not found', p->>'holding_id';
    END IF;
    v_split := finance.fn_split_missing(v_h.id);
    IF v_split IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'split_missing',
            'reason', format('No price can be used for this position yet: the %s:%s %s of %s%s is entered in %s but not here, so the units here are probably still the old ones. '
                             || 'Offer to enter the same for this position too (tool_book_corporate_action, kind %s); then the market price counts again. '
                             || 'If the user says the units here already are the new ones: kind split, the same day, ratio_new 1 and ratio_old 1; the units stay as they are.',
                             v_split->>'ratio_new', v_split->>'ratio_old', CASE v_split->>'kind' WHEN 'split' THEN 'split' ELSE 'exchange' END, v_split->>'date',
                             ' into the new ISIN ' || (v_split->>'isin_new'), v_split->>'depot', v_split->>'kind'));
    END IF;
    IF NULLIF(btrim(COALESCE(p->>'price', '')), '') IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'missing_required',
            'reason', 'A manual price needs the price per share (price) - ask the user.');
    END IF;
    v_price := finance.fn_parse_numeric_or_null(p, 'price', false);
    IF finance.fn_price_text_ambiguous(p, 'price') THEN
        RETURN jsonb_build_object('ok', false, 'code', 'price_ambiguous',
            'reason', 'The price "' || (p->>'price') || '" can mean a decimal or a thousands separator. Ask the user which price is meant, then pass it without a thousands separator, e.g. 50000.00.');
    END IF;
    IF v_price IS NULL OR v_price <= 0 OR v_price >= 1e12 OR round(v_price, 8) <> v_price THEN   -- Spalte numeric(20,8)
        RETURN jsonb_build_object('ok', false,
            'reason', 'The price "' || (p->>'price') || '" is not a positive number per share - give it as e.g. 12.40.');
    END IF;
    v_date := COALESCE(NULLIF(p->>'price_date', '')::date, current_date);
    IF v_date > current_date THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'The price date "' || (p->>'price_date') || '" is not a valid date up to today.');
    END IF;

    IF lower(COALESCE(p->>'check_only', '')) = 'true' THEN
        RETURN jsonb_build_object('ok', true);
    END IF;

    SELECT mp.currency INTO v_ccy FROM finance.market_prices mp WHERE mp.symbol = v_h.symbol ORDER BY mp.as_of DESC LIMIT 1;
    v_ccy := COALESCE(v_ccy, v_h.ccy);
    SELECT mp.price, mp.as_of INTO v_prev
      FROM finance.market_prices mp WHERE mp.symbol = v_h.symbol AND mp.as_of < v_date
       AND NOT EXISTS (SELECT 1 FROM finance.corporate_actions c WHERE c.holding_id = v_h.id AND c.kind <> 'spin_off' AND c.ratio_new <> c.ratio_old
                          AND c.action_date BETWEEN mp.as_of AND v_date)   -- vor einem Split nicht vergleichbar
     ORDER BY mp.as_of DESC LIMIT 1;
    v_far := finance.fn_manual_rate_far(v_price, v_prev.price, v_h.name::text, v_prev.as_of);

    INSERT INTO finance.market_prices (symbol, price, currency, as_of, source)
    VALUES (v_h.symbol, v_price, v_ccy, v_date, finance.fn_manual_rate_source())
    ON CONFLICT (symbol, as_of)
    DO UPDATE SET price = EXCLUDED.price, currency = EXCLUDED.currency, source = EXCLUDED.source, traded_on = NULL, updated_at = now();

    SELECT hp.status INTO v_last FROM finance.fn_holding_prices() hp WHERE hp.holding_id = v_h.id;
    RETURN jsonb_build_object('ok', true, 'holding_id', v_h.id, 'symbol', v_h.symbol, 'price', v_price, 'currency', v_ccy,
               'as_of', v_date, 'price_status', v_last.status)
        || jsonb_strip_nulls(jsonb_build_object('previous_price', v_prev.price, 'previous_as_of', v_prev.as_of))
        || v_far;
END;
$$;
