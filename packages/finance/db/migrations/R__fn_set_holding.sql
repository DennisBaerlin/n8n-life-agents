-- ============================================================
-- fn_set_holding (ATOMIC WRITE)
--   Aendert nur die Metadaten einer bestehenden Depot-Position
--   (name/symbol/isin/currency/asset_class/provider_symbol/quote_currency).
--   shares + average_purchase_price sind Trigger-gepflegt (aus finance_transactions) und werden
--   hier nie geschrieben -> eine falsche Stueckzahl/avg korrigiert man ueber die Transaktionen,
--   nicht hier. ISIN ist der stabile Identifier (Ticker aendert sich bei Corporate Actions).
--   asset_class = Allokations-Block-key (lowercase snake; Korrektur des Auto-Tags aus fn_book_stock_buy);
--   Format-Verstoss -> {ok:false} (spiegelt den finance_depot_holdings_asset_class_fmt-CHECK).
--   provider_symbol: Markt-Daten-Feed-Symbol-Override (z. B. VWCE.DE); quote_currency:
--   native Quote-Waehrung, via fn_ensure_currency validiert -> {ok:false} bei ungueltigem Code.
--   Partielles Update. Eingabe jsonb: holding_id (vom Werkzeug via finance_depot_holdings_overview ermittelt),
--   name, symbol, isin, currency, asset_class, provider_symbol, quote_currency.
--   Kurs von Hand: price (+ price_date) -> fn_set_manual_price; fx_rate + fx_rate_unit (+ fx_rate_date) ->
--   fn_set_manual_fx_rate fuer die Kurswaehrung (neue quote_currency, sonst die des juengsten Kurses, sonst
--   quote_currency der Position, sonst ihre neue bzw. bestehende currency). Beide pruefen vorab (check_only), ihr {ok:false} kommt ohne Write zurueck.
--   Relative Daten (price_date, fx_rate_date) loest core.fn_resolve_input_dates auf.
--   RUECKGABE: {ok:true, holding_id, effective, card_lines, price_manual?, fx_manual? (Rueckgaben der beiden fns ohne
--   ok/card_lines)}. Korrigierbar (ungueltiges asset_class-Format, ungueltige Waehrung,
--   Dubletten-Identitaet ISIN/Symbol im Depot) -> {ok:false, reason}. RAISE nur bei unbekannter holding_id.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_set_holding(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_id              INT  := (p->>'holding_id')::int;
    -- Roh-Input normalisieren ('usd' -> 'USD'); STRICT-Helper gibt NULL bei NULL zurueck (partielles Update).
    v_new_currency    TEXT := finance.fn_normalize_currency(NULLIF(p->>'currency', ''));
    v_asset_cls       TEXT := NULLIF(p->>'asset_class', '');  -- Allokations-Block-key (Korrektur des Auto-Tags)
    v_quote_ccy       TEXT := finance.fn_normalize_currency(NULLIF(p->>'quote_currency', '')); -- native Quote-Waehrung (roh normalisiert)
    v_currency_result JSONB;
    v_dates           JSONB;
    v_fx_in           JSONB;
    v_price_in        JSONB;
    v_fx              JSONB;
    v_price           JSONB;
BEGIN
    v_dates := core.fn_resolve_input_dates(p, ARRAY['price_date', 'fx_rate_date']);
    IF NOT (v_dates->>'ok')::boolean THEN RETURN v_dates; END IF;
    p := v_dates->'p';
    IF NOT EXISTS (SELECT 1 FROM finance.depot_holdings WHERE id = v_id) THEN
        RAISE EXCEPTION 'Holding % not found.', v_id;
    END IF;

    -- Korrigierbar: das Anlageklasse-Etikett muss das Block-key-Format treffen (lowercase snake) -> {ok:false}
    -- statt hartem CHECK-RAISE (spiegelt fn_book_stock_buy + den finance_depot_holdings_asset_class_fmt-CHECK).
    IF v_asset_cls IS NOT NULL AND v_asset_cls !~ '^[a-z0-9_]+$' THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'asset_class tag must be lowercase letters/digits/underscore (e.g. sp500), got: ' || v_asset_cls);
    END IF;

    IF v_new_currency IS NOT NULL AND v_new_currency <> 'EUR' THEN
        v_currency_result := finance.fn_ensure_currency(v_new_currency);
        IF NOT (v_currency_result->>'ok')::boolean THEN
            RETURN v_currency_result;
        END IF;
    END IF;

    -- optionale Quote-Waehrung (falls gesetzt) registrieren/validieren -> {ok:false} bei ungueltigem
    -- ISO-Code (kein FK-RAISE/Owner-Alert; mirror des currency-Pfads oben). Der FK depot_holdings.quote_currency
    -- ist Backstop; dieser Pfad ist der primaere.
    IF v_quote_ccy IS NOT NULL THEN
        v_currency_result := finance.fn_ensure_currency(v_quote_ccy);
        IF NOT (v_currency_result->>'ok')::boolean THEN
            RETURN v_currency_result;
        END IF;
    END IF;

    -- Hand-Kurse vorab pruefen: der eigentliche Write kommt nach dem UPDATE, ein {ok:false} dort liesse es halb geschrieben.
    IF NULLIF(btrim(COALESCE(p->>'price', '')), '') IS NOT NULL THEN
        v_price_in := jsonb_build_object('holding_id', v_id, 'price', p->'price', 'price_date', p->>'price_date');
        v_price := finance.fn_set_manual_price(v_price_in || '{"check_only":"true"}');
        IF (v_price->>'ok')::boolean IS DISTINCT FROM true THEN RETURN v_price; END IF;
    END IF;
    IF COALESCE(NULLIF(btrim(p->>'fx_rate'), ''), NULLIF(btrim(p->>'fx_rate_unit'), '')) IS NOT NULL THEN
        v_fx_in := jsonb_build_object('currency', COALESCE(v_quote_ccy,
                        (SELECT mp.currency FROM finance.market_prices mp JOIN finance.depot_holdings h ON h.symbol = mp.symbol
                          WHERE h.id = v_id ORDER BY mp.as_of DESC LIMIT 1),
                        (SELECT COALESCE(h.quote_currency, v_new_currency, h.currency) FROM finance.depot_holdings h WHERE h.id = v_id)),
                    'fx_rate', p->'fx_rate', 'fx_rate_unit', p->>'fx_rate_unit', 'fx_rate_date', p->>'fx_rate_date');
        v_fx := finance.fn_set_manual_fx_rate(v_fx_in || '{"check_only":"true"}');
        IF (v_fx->>'ok')::boolean IS DISTINCT FROM true THEN RETURN v_fx; END IF;
    END IF;

    -- Eine ISIN-/Symbol-Aenderung kann die partiellen UNIQUE-Indizes (account_id,isin) /
    -- (account_id,symbol) verletzen -> korrigierbar abfangen statt harter RAISE/Owner-Alert.
    BEGIN
        UPDATE finance.depot_holdings SET
            name            = COALESCE(NULLIF(p->>'name', ''), name),
            symbol          = COALESCE(NULLIF(p->>'symbol', ''), symbol),
            isin            = COALESCE(NULLIF(p->>'isin', ''), isin),
            currency        = COALESCE(v_new_currency, currency),   -- normalisiert (nicht Roh-p) -> 'usd' landet als 'USD'
            asset_class     = COALESCE(v_asset_cls, asset_class),
            provider_symbol = COALESCE(NULLIF(p->>'provider_symbol', ''), provider_symbol),
            quote_currency  = COALESCE(v_quote_ccy, quote_currency),
            updated_at      = NOW()
        WHERE id = v_id;
    EXCEPTION WHEN unique_violation THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Another holding with this ISIN/symbol already exists in this depot. Cannot create a duplicate identity.');
    END;

    v_price := CASE WHEN v_price_in IS NOT NULL THEN finance.fn_set_manual_price(v_price_in) END;
    v_fx := CASE WHEN v_fx_in IS NOT NULL THEN finance.fn_set_manual_fx_rate(v_fx_in) END;
    RETURN jsonb_build_object('ok', true, 'holding_id', v_id, 'effective', v_dates->'resolved',
               'card_lines', COALESCE(v_price->'card_lines', '[]'::jsonb) || COALESCE(v_fx->'card_lines', '[]'::jsonb))
        || CASE WHEN v_price IS NOT NULL THEN jsonb_build_object('price_manual', v_price - 'ok' - 'card_lines') ELSE '{}'::jsonb END
        || CASE WHEN v_fx IS NOT NULL THEN jsonb_build_object('fx_manual', v_fx - 'ok' - 'card_lines') ELSE '{}'::jsonb END;
END;
$$;
