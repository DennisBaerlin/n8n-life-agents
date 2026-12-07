-- ============================================================
-- fn_set_manual_fx_rate (ATOMIC WRITE) -- Wechselkurs von Hand, wenn der Kurs-Feed eine Waehrung nicht liefert
--   Schreibt finance.fx_rates (EUR -> Waehrung, Quelle fn_manual_rate_source()); eine Zeile desselben Tags aus einer
--   anderen Quelle ersetzt er, weil der Nutzer diesen Kurs ausdruecklich nennt (ein spaeterer Feed-Kurs desselben Tags
--   ersetzt umgekehrt den Hand-Kurs, fn_upsert_fx_rates). Gerufen von fn_set_account
--   (Kontowaehrung) und fn_set_holding (Kurswaehrung).
--   Eingabe jsonb: currency (Pflicht), fx_rate (Pflicht, Rohwert wie gesagt, auch "3,95"), fx_rate_unit (Pflicht:
--   units_per_eur = "1 Euro sind x" | eur_per_unit = "1 <Waehrung> sind x Euro"; den Kehrwert rechnet die fn),
--   fx_rate_date (optional, auch relativ, Default heute, nicht in der Zukunft), check_only (optional, 'true' = nur pruefen: {ok:true}
--   ohne Write in fx_rates, eine neue gueltige Waehrung wird dabei registriert, damit der Aufrufer vor seinem eigenen Write ablehnen kann).
--   Rueckgabe: {ok:true, currency, rate (Einheiten je 1 EUR, gespeichert), eur_per_unit, as_of, card_lines,
--     previous_rate/previous_as_of (juengster frueherer Kurs), far_pct/far_direction (nur ueber manual_rate_far_pct)}.
--   {ok:false, reason, code?} ohne Write: code missing_required (Kurs oder Schreibweise fehlt), code fx_not_needed (nur EUR);
--     ohne code: Edelmetall oder ungueltiger Code (fn_ensure_currency), Kurs nicht positiv/unlesbar, unbekannte Schreibweise, Datum in der Zukunft,
--     code invalid_date (fn_resolve_input_dates).
--   Seiteneffekt: fn_ensure_currency traegt einen fehlenden gueltigen Code ein.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_set_manual_fx_rate(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_code  TEXT := COALESCE(finance.fn_normalize_currency(NULLIF(p->>'currency', '')), '');
    v_unit  TEXT := lower(btrim(COALESCE(p->>'fx_rate_unit', '')));
    v_raw   NUMERIC;
    v_rate  NUMERIC;
    v_date  DATE;
    v_ccy   JSONB;
    v_prev  RECORD;
    v_far   JSONB;
    v_dates JSONB;
BEGIN
    v_dates := core.fn_resolve_input_dates(p, ARRAY['fx_rate_date']);
    IF NOT (v_dates->>'ok')::boolean THEN RETURN v_dates; END IF;
    p := v_dates->'p';
    IF v_code = 'EUR' THEN
        RETURN jsonb_build_object('ok', false, 'code', 'fx_not_needed',
            'reason', 'Amounts in EUR need no exchange rate.');
    END IF;
    IF NULLIF(btrim(COALESCE(p->>'fx_rate', '')), '') IS NULL OR v_unit = '' THEN
        RETURN jsonb_build_object('ok', false, 'code', 'missing_required',
            'reason', 'An exchange rate needs the number and how it was said (fx_rate_unit: units_per_eur for "1 euro is x '
                   || v_code || '", eur_per_unit for "1 ' || v_code || ' is x euro") - ask the user.');
    END IF;
    v_raw := CASE WHEN jsonb_typeof(p->'fx_rate') = 'number' THEN (p->>'fx_rate')::numeric
                  ELSE finance.fn_parse_numeric_or_null(p->>'fx_rate', false) END;
    IF v_raw IS NULL OR v_raw <= 0 THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'The exchange rate "' || (p->>'fx_rate') || '" is not a positive number - give it as e.g. 3.95.');
    END IF;
    IF v_unit NOT IN ('units_per_eur', 'eur_per_unit') THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'fx_rate_unit must be units_per_eur or eur_per_unit, not "' || (p->>'fx_rate_unit') || '".');
    END IF;
    v_date := COALESCE(NULLIF(p->>'fx_rate_date', '')::date, current_date);
    IF v_date > current_date THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'The rate date "' || (p->>'fx_rate_date') || '" is not a valid date up to today.');
    END IF;
    v_ccy := finance.fn_ensure_currency(v_code);
    IF (v_ccy->>'ok')::boolean IS DISTINCT FROM true THEN
        RETURN jsonb_build_object('ok', false, 'reason', v_ccy->>'reason');
    END IF;

    v_rate := round(CASE WHEN v_unit = 'units_per_eur' THEN v_raw ELSE 1 / v_raw END, 10);
    IF v_rate <= 0 OR NOT pg_input_is_valid(v_rate::text, 'numeric(20,10)') THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'The exchange rate "' || (p->>'fx_rate') || '" cannot be stored - check the number.');
    END IF;
    IF lower(COALESCE(p->>'check_only', '')) = 'true' THEN
        RETURN jsonb_build_object('ok', true);
    END IF;

    SELECT fx.rate, fx.as_of INTO v_prev
      FROM finance.fx_rates fx
     WHERE fx.base_currency = 'EUR' AND fx.quote_currency = v_code AND fx.as_of < v_date
     ORDER BY fx.as_of DESC LIMIT 1;
    -- Richtung wie auf der Karte ("1 Euro = x <Waehrung>"): groesseres x ist "up", sonst widerspraeche der Hinweis der Kartenzeile.
    v_far := finance.fn_manual_rate_far(v_rate, v_prev.rate, v_code, v_prev.as_of);

    INSERT INTO finance.fx_rates (base_currency, quote_currency, rate, as_of, source)
    VALUES ('EUR', v_code, v_rate, v_date, finance.fn_manual_rate_source())
    ON CONFLICT (base_currency, quote_currency, as_of)
    DO UPDATE SET rate = EXCLUDED.rate, source = EXCLUDED.source, updated_at = now();

    RETURN jsonb_build_object('ok', true, 'currency', v_code, 'rate', v_rate,
               'eur_per_unit', round(1 / v_rate, 10), 'as_of', v_date)
        || jsonb_strip_nulls(jsonb_build_object('previous_rate', v_prev.rate, 'previous_as_of', v_prev.as_of))
        || v_far;
END;
$$;

-- ============================================================
-- fn_manual_rate_far (READ, STABLE) -- Plausi-Hinweis fuer einen vom Nutzer genannten Kurs
--   Vergleicht den neuen Wert (Einheiten je 1 EUR bzw. Wertpapierkurs) mit dem juengsten frueheren Wert; liegt der Abstand
--   ueber finance.manual_rate_far_pct, entsteht eine Karten-Notiz (kein Block: ein grosser Sprung kann echt sein).
--   Eingabe: p_new, p_previous (numeric; NULL = kein frueherer Wert), p_name (Waehrung bzw. Position), p_previous_as_of.
--   Rueckgabe: {far_pct, far_direction up|down, card_lines:[note finance.note.manual_rate_far_<richtung> {name, pct, date}]} oder
--   {card_lines:[]} ohne Hinweis. Gerufen von fn_set_manual_fx_rate und fn_set_manual_price.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_manual_rate_far(p_new numeric, p_previous numeric, p_name text, p_previous_as_of date)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_pct NUMERIC;
    v_dir TEXT;
BEGIN
    IF p_previous IS NULL OR p_previous <= 0 THEN
        RETURN jsonb_build_object('card_lines', '[]'::jsonb);
    END IF;
    v_pct := round(abs(p_new / p_previous - 1) * 100, 1);
    IF v_pct <= core.fn_config_require('finance', 'finance', 'manual_rate_far_pct')::numeric THEN
        RETURN jsonb_build_object('card_lines', '[]'::jsonb);
    END IF;
    v_dir := CASE WHEN p_new > p_previous THEN 'up' ELSE 'down' END;
    RETURN jsonb_build_object('far_pct', v_pct, 'far_direction', v_dir,
        'card_lines', jsonb_build_array(jsonb_build_object('kind', 'note', 'value',
                                                           CASE v_dir WHEN 'up' THEN 'finance.note.manual_rate_far_up' ELSE 'finance.note.manual_rate_far_down' END,
                                                           'params', jsonb_build_object('name', p_name, 'pct', core.fn_ui_num(v_pct, 0),
                                                                         'date', core.fn_ui_date(p_previous_as_of)))));
END;
$$;
