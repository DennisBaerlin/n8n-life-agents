-- ============================================================
-- fn_account_fee_fields (READ, STABLE, RAISE-frei) -- Gebuehr-Rohwerte beim Konto-Anlegen pruefen und lesen
--   Eine Adresse fuer fn_create_account (vor dem ersten Write) und die Karte (Probelauf). Rhythmus und Tag werden nie
--   angenommen (Regel "immer schedule_day_of_month erfassen"): Tag Pflicht bei month/year, bei day/week ohne Tag.
--   Eingabe: p jsonb mit fee_amount (positiv, hoechstens 2 Nachkommastellen; Zahl oder Text wie genannt, "4,90"),
--   fee_unit, fee_interval (optional -> 1), fee_day_of_month, fee_first_date (nur fuer den Gebuehr-Schalter).
--   Rueckgabe: {ok:true, fee:false} ohne Gebuehr-Felder | {ok:true, fee:true, amount, unit, interval, dom} |
--   {ok:false, reason, code?} (code missing_required: Betrag, Rhythmus oder Tag fehlt).
--   Tests: tests/db/finance/test_fn_create_account.sql (14)
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_account_fee_fields(p jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_fee        NUMERIC;
    v_fee_unit   finance.schedule_unit;
    v_fee_int    INT;
    v_fee_dom    INT;
    v_reason     TEXT;
BEGIN
    IF COALESCE(NULLIF(btrim(p->>'fee_amount'), ''), NULLIF(btrim(p->>'fee_unit'), ''), NULLIF(btrim(p->>'fee_interval'), ''),
                NULLIF(btrim(p->>'fee_day_of_month'), ''), NULLIF(btrim(p->>'fee_first_date'), '')) IS NULL THEN
        RETURN jsonb_build_object('ok', true, 'fee', false);
    END IF;
    BEGIN
        v_fee := CASE WHEN jsonb_typeof(p->'fee_amount') = 'number' THEN (p->>'fee_amount')::numeric
                      ELSE NULLIF(finance.fn_parse_de_numeric(p->>'fee_amount', true), '')::numeric END;
    EXCEPTION WHEN invalid_text_representation THEN
        v_fee := -1;
    END;
    IF v_fee IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'missing_required',
            'reason', 'Fee details were given without the fee amount (fee_amount) - ask the user how much the fee is per debit.');
    END IF;
    IF v_fee <= 0 OR round(v_fee, 2) <> v_fee THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'The fee "' || (p->>'fee_amount') || '" is not a positive amount with at most two decimals - give it as e.g. 4.90.');
    END IF;
    IF NULLIF(btrim(p->>'fee_unit'), '') IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'missing_required',
            'reason', 'The fee needs its rhythm (fee_unit: month, year, week or day) - ask the user how often it is debited.');
    END IF;
    v_reason := finance.fn_enum_reason('finance.schedule_unit'::regtype, p->>'fee_unit', 'fee_unit');
    IF v_reason IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', v_reason);
    END IF;
    v_fee_unit := (p->>'fee_unit')::finance.schedule_unit;
    v_fee_int := COALESCE(finance.fn_parse_small_int(NULLIF(btrim(p->>'fee_interval'), '')), 1);
    v_fee_dom := finance.fn_parse_small_int(NULLIF(btrim(p->>'fee_day_of_month'), ''));
    IF v_fee_int < 1 OR (NULLIF(btrim(p->>'fee_interval'), '') IS NOT NULL AND finance.fn_parse_small_int(p->>'fee_interval') IS NULL)
       OR (NULLIF(btrim(p->>'fee_day_of_month'), '') IS NOT NULL AND v_fee_dom IS NULL) THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Not a whole number: fee_interval or fee_day_of_month - give e.g. 1 (interval), -1 or 1-28 (day).');
    END IF;
    IF v_fee_unit IN ('month', 'year') AND v_fee_dom IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'missing_required',
            'reason', 'The fee needs its debit day (fee_day_of_month: 1-28, or -1 for the last day of the month) - ask the user on which day it is debited.');
    END IF;
    IF v_fee_unit IN ('day', 'week') THEN
        v_fee_dom := NULL;
    END IF;
    v_reason := finance.fn_schedule_dom_reason(v_fee_dom);
    IF v_reason IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', v_reason);
    END IF;
    RETURN jsonb_build_object('ok', true, 'fee', true, 'amount', v_fee, 'unit', v_fee_unit, 'interval', v_fee_int, 'dom', v_fee_dom);
END;
$$;
