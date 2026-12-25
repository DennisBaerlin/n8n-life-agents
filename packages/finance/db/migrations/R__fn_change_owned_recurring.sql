-- ============================================================
-- fn_change_owned_recurring (INTERNAL HELPER — not tool-facing)
--   Die eine Aenderung von Betrag/Rhythmus/Abbuchungstag einer entitaets-besessenen Raten-Kette (Kredit, Versicherung, Vorsorge;
--   gerufen von fn_change_owned_terms (Kredit, Versicherung, Vorsorge) und fn_set_savings_goal). Ein In-place-Ueberschreiben verloere die Historie, und ein neuer
--   Abbuchungstag verschoebe das Raster schon gebuchter Termine (alte Termine erschienen wieder offen).
--   * Korrektur (in place, keine Historie zu bewahren): der Kopf hat noch keinen gebuchten/uebersprungenen Termin, vor
--     heute war noch keiner faellig, und kein spaeterer Stichtag ist genannt (p_eff_from leer oder <= valid_from).
--     Gleiches gilt fuer einen Kopf, der selbst noch unberuehrt ist, waehrend fruehere Glieder Historie tragen (geplante
--     Aenderung, frisch reaktivierte Zahlung): leer oder genau sein Start -> der Kopf wird ersetzt, die Glieder davor
--     bleiben; ein Split am eigenen Start waere unmoeglich. Ein Stichtag vor seinem Start geht in den Split-Guard.
--     Ist p_eff_from der Start einer frueheren geplanten Aenderung, wird diese korrigiert, die spaetere bleibt. Dort geht nur der
--     Betrag: Tag und Rhythmus gehoeren der ganzen Kette -> code has_successor.
--   * Sonst Split ueber fn_split_recurring_payment (Historie, Kopf-Repoint, Guards dort) zum Stichtag p_eff_from, Default
--     = naechster noch nicht erledigter Termin ab heute (fn_recurring_next_due).
--   Positionale Args: p_amount signed (NULL = unveraendert), p_interval/p_unit/p_dom (NULL = unveraendert; ein neuer
--     Einzeltag ersetzt feste Monatstage).
--   Neuer Rhythmus: der Anker beginnt in place wie im Split neu am Stichtag; bei gleichem Rhythmus bleibt er.
--     Ohne neuen Tag bleibt der bisherige Abbuchungstag, auch wenn er nur in first_payment_date steht: Ein Stichtag am Monatsersten
--     ("ab Maerz") meint den Monat und rueckt auf diesen Tag, ein genannter anderer Tag ist im Split die erste Abbuchung und der neue
--     Tag (29/30 statt eines festen Tags gehen nicht: {ok:false}). In place ist er der Beginn der geplanten Aenderung, der Tag bleibt.
--     Tag 31 wird als -1 gespeichert, sonst bliebe er nach einem kurzen Monat am 28.; beginnt der neue Rhythmus mit Tag 29 oder 30 im
--     Februar, bleibt er am 28. (Grenze). Nicht im Split selbst: Dort ist der Stichtag eines Sparplans ohne Kalender seine erste Ausfuehrung.
--   Neuer Abbuchungstag bei gleicher Kadenz: jeder Monat behaelt genau einen Termin (in place fn_recurring_reanchor_day, im Split
--     fn_recurring_day_shift); effective_from ist der gespeicherte Start der Zeile mit den neuen Bedingungen.
--   Rueckgabe: {ok:true, recurring_payment_id (Kopf danach), split, previous_id (nur Split), effective_from}
--   | {ok:false, reason, ...} aus den Split-Guards, ohne kommenden Termin, has_successor (oben) oder bei neuem Tag ohne Monats-Rhythmus (code
--   day_not_monthly; mit neuem Rhythmus geht er durch). RAISE bei unbekannter rp-id.
--   Familie: fn_adjust_recurring_amount(p_rp_id, p_eff_from, p_amount) = neuer Betrag ab Stichtag fuer jede Kette (Konsumenten
--   fn_apply_bank_statement Plan-Anpassung, fn_prompt_answer_price_up): Kette einer Versicherung/Vorsorge -> fn_change_owned_recurring,
--   sonst fn_split_recurring_payment; p_amount signed; Rueckgabe der gerufenen fn.
--   Tests: tests/db/finance/test_fn_adjust_recurring_amount.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_change_owned_recurring(
    p_rp_id    int,
    p_eff_from date,
    p_amount   numeric,
    p_interval smallint,
    p_unit     finance.schedule_unit,
    p_dom      smallint
) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_head  finance.recurring_payments%ROWTYPE;
    v_today DATE := core.fn_today();
    v_eff   DATE;
    v_res   JSONB;
    v_done  DATE;
    v_next  DATE;
    v_first DATE;   -- neuer Anker, nur bei einem neuen Rhythmus in place
    v_day   INT;    -- bisheriger Abbuchungstag, nur bei neuem Rhythmus ohne neuen Tag
    v_month DATE;   -- dieser Tag im Monat des Stichtags, wenn der Stichtag der Monatserste ist
BEGIN
    SELECT * INTO v_head FROM finance.recurring_payments
     WHERE id = COALESCE((SELECT r.id FROM finance.recurring_payments r
                           WHERE r.id IN (SELECT finance.fn_recurring_lineage(p_rp_id)) AND r.predecessor_id IS NOT NULL
                             AND r.valid_from = p_eff_from AND r.valid_from > v_today AND (r.valid_to IS NULL OR r.valid_to > r.valid_from)),
                         finance.fn_recurring_lineage_head(p_rp_id)) FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Recurring payment % not found.', p_rp_id;
    END IF;
    IF COALESCE(p_unit, v_head.schedule_unit) = v_head.schedule_unit AND COALESCE(p_interval, v_head.schedule_interval) = v_head.schedule_interval THEN
        v_res := finance.fn_recurring_day_reject(v_head.id, p_dom);
        IF v_res IS NOT NULL THEN
            RETURN v_res;
        END IF;
    ELSIF p_dom IS NULL AND v_head.schedule_unit IN ('month', 'year') AND COALESCE(p_unit, v_head.schedule_unit) IN ('month', 'year')
          AND v_head.schedule_days_of_month IS NULL THEN
        v_day := COALESCE(v_head.schedule_day_of_month, extract(day FROM v_head.first_payment_date)::int);
        v_day := CASE v_day WHEN 31 THEN -1 ELSE v_day END;
        IF extract(day FROM p_eff_from) = 1 THEN
            v_month := CASE WHEN v_day < 0 THEN (p_eff_from + interval '1 month')::date + v_day
                            ELSE LEAST(p_eff_from + v_day - 1, (p_eff_from + interval '1 month')::date - 1) END;
        END IF;
    END IF;

    SELECT s.valid_from INTO v_next FROM finance.recurring_payments s WHERE s.predecessor_id = v_head.id;
    IF v_next IS NOT NULL AND (p_dom IS NOT NULL OR COALESCE(p_unit, v_head.schedule_unit) <> v_head.schedule_unit
                               OR COALESCE(p_interval, v_head.schedule_interval) <> v_head.schedule_interval) THEN
        RETURN jsonb_build_object('ok', false, 'code', 'has_successor', 'successor_valid_from', v_next,
            'reason', 'Another change is planned from ' || v_next || ', so only the amount can change from ' || v_head.valid_from
                   || '. Nothing was changed. Change the debit day or rhythm with effective_from ' || v_next || '.');
    END IF;

    v_done := finance.fn_recurring_last_done(v_head.id);
    IF ((v_done IS NULL AND (p_eff_from IS NULL OR p_eff_from <= v_head.valid_from))
        OR (v_done < v_head.valid_from AND (p_eff_from IS NULL OR p_eff_from = v_head.valid_from)))
       AND NOT EXISTS (SELECT 1 FROM finance.fn_schedule_occurrences(
               v_head.first_payment_date, v_head.schedule_interval, v_head.schedule_unit, v_head.schedule_day_of_month,
               v_head.schedule_days_of_month, v_head.valid_from, v_today - 1)) THEN
        -- Nur ein neuer Tag (gleiche Kadenz): Start und Anker ziehen auf den neuen Tag im Startmonat mit, sonst fiele der
        -- erste Termin weg (fn_recurring_reanchor_day)
        IF COALESCE(p_unit, v_head.schedule_unit) = v_head.schedule_unit
           AND COALESCE(p_interval, v_head.schedule_interval) = v_head.schedule_interval THEN
            PERFORM finance.fn_recurring_reanchor_day(v_head.id, p_dom);
        ELSE
            -- Anderer Rhythmus: Anker wie im Split am Beginn dieses Glieds, wenn er genannt ist, sonst an seinem ersten Termin. Das Raster
            -- des Vorgaengers legte den ersten Termin Monate zu spaet. Nie vor der ersten Zahlung einer frisch angelegten Zeile.
            v_first := GREATEST(v_head.valid_from, v_head.first_payment_date);
            IF v_day = -1 THEN
                p_dom := -1;
            END IF;
            IF v_month >= v_first THEN
                v_first := v_month;
            ELSIF v_day IS NOT NULL AND finance.fn_schedule_dom_reason(v_day) IS NULL THEN
                v_first := finance.fn_schedule_first_occurrence(v_first, 1, 'month', v_day::smallint, NULL);
            ELSIF p_eff_from IS DISTINCT FROM v_head.valid_from THEN
                v_first := COALESCE((SELECT min(o.d) FROM finance.fn_recurring_link_dates(v_head.id, v_first) o(d)), v_first);
            END IF;
            v_first := finance.fn_schedule_first_occurrence(v_first, COALESCE(p_interval, v_head.schedule_interval),
                           COALESCE(p_unit, v_head.schedule_unit), COALESCE(p_dom, v_head.schedule_day_of_month),
                           CASE WHEN p_dom IS NULL AND COALESCE(p_unit, v_head.schedule_unit) = 'month' THEN v_head.schedule_days_of_month END);
        END IF;
        UPDATE finance.recurring_payments SET
            amount                 = COALESCE(p_amount, amount),
            first_payment_date     = COALESCE(v_first, first_payment_date),
            schedule_interval      = COALESCE(p_interval, schedule_interval),
            schedule_unit          = COALESCE(p_unit, schedule_unit),
            schedule_day_of_month  = COALESCE(p_dom, schedule_day_of_month),
            schedule_days_of_month = CASE WHEN p_dom IS NOT NULL OR COALESCE(p_unit, schedule_unit) <> 'month'
                                          THEN NULL ELSE schedule_days_of_month END
        WHERE id = v_head.id;
        RETURN jsonb_build_object('ok', true, 'recurring_payment_id', finance.fn_recurring_lineage_head(v_head.id), 'split', false,
                                  'effective_from', (SELECT r.valid_from FROM finance.recurring_payments r WHERE r.id = v_head.id));
    END IF;

    IF v_day IS NOT NULL THEN
        IF p_eff_from IS NULL OR v_month IS NOT NULL
           OR p_eff_from = (CASE WHEN v_day < 0 THEN (date_trunc('month', p_eff_from) + interval '1 month')::date + v_day
                                 ELSE date_trunc('month', p_eff_from)::date + v_day - 1 END) THEN
            p_dom := CASE v_day WHEN -1 THEN -1 END;
        ELSIF v_head.schedule_day_of_month IS NOT NULL OR extract(day FROM p_eff_from) = 31 THEN
            p_dom := CASE extract(day FROM p_eff_from) WHEN 31 THEN -1 ELSE extract(day FROM p_eff_from) END;
            IF finance.fn_schedule_dom_reason(p_dom) IS NOT NULL THEN
                RETURN jsonb_build_object('ok', false, 'reason', finance.fn_schedule_dom_reason(p_dom));
            END IF;
        END IF;
    END IF;

    v_eff := COALESCE(v_month, p_eff_from, finance.fn_recurring_next_due(v_head.id, v_today));
    IF v_eff IS NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'No upcoming due date was found for this payment - give the date of the first payment with the new terms (effective_from).');
    END IF;
    v_res := finance.fn_split_recurring_payment(v_head.id, v_eff, p_amount, p_interval, p_unit, p_dom, NULL, NULL, NULL);
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN
        RETURN v_res;
    END IF;
    RETURN jsonb_build_object('ok', true, 'recurring_payment_id', (v_res->>'recurring_payment_id')::int, 'split', true,
                              'previous_id', v_head.id,
                              -- der echte Stichtag: ein neuer Tag kann ihn verschieben (fn_recurring_day_shift im Split)
                              'effective_from', (SELECT r.valid_from FROM finance.recurring_payments r
                                                  WHERE r.id = (v_res->>'recurring_payment_id')::int));
END;
$$;

-- Versicherung/Vorsorge ueber den Besitzer-Weg, damit dessen Korrektur in place gilt (ein Split am Kopf-Start waere unmoeglich).
CREATE OR REPLACE FUNCTION finance.fn_adjust_recurring_amount(p_rp_id int, p_eff_from date, p_amount numeric)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_head int := COALESCE(finance.fn_recurring_lineage_head(p_rp_id), p_rp_id);
BEGIN
    IF EXISTS (SELECT 1 FROM finance.insurances i WHERE i.recurring_payment_id = v_head)
       OR EXISTS (SELECT 1 FROM finance.pension pe WHERE pe.recurring_payment_id = v_head) THEN
        RETURN finance.fn_change_owned_recurring(p_rp_id, p_eff_from, p_amount, NULL, NULL, NULL);
    END IF;
    RETURN finance.fn_split_recurring_payment(p_rp_id, p_eff_from, p_amount, NULL, NULL, NULL, NULL, NULL, NULL);
END;
$$;
