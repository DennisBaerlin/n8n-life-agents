-- ============================================================
-- fn_savings_rate_schedule (READ-ONLY HELPER, STABLE)
--   Berechnet die fehlende Groesse eines Sparziels deterministisch, damit das LLM nicht rechnet. Zwei Richtungen:
--     - Ziel-getrieben: target_amount + target_date gegeben -> monthly_rate = Ziel / Anzahl Abbuchungstermine bis einschliesslich
--       Zieldatum (kein Termin -> {ok:false}); months = diese Anzahl.
--     - Raten-getrieben: target_amount + monthly_savings_rate gegeben -> target_date = Tag der n-ten (letzten) Rate im Raster,
--       n = ceil(Ziel/Rate); bei n = 1 erste Rate + 1 Tag. months = n. Gegenprobe: die Zaehlung der Ziel-getriebenen Richtung
--       liefert fuer dieses Datum wieder n.
--   Die Rate wird auf den Cent aufgerundet: 1000 / 3 = 333.34, damit die Raten das Ziel
--   erreichen (gerundet 333.33 -> 999.99, "erreicht" feuerte nie). Sparziele sind EUR -> Cent.
--   Anker der Monatszaehlung ist first_payment_date. Einziger Aufrufer: fn_savings_goal_funding (fuer
--   fn_create_savings_goal und die Import-Karte fn_import_card_rows) -> eine Quelle, kein Drift.
--   Test: tests/db/finance/test_fn_savings_rate_schedule.sql
--   Erste Rate: first_payment_date leer = der naechste Termin des
--   Abbuchungstags ab heute (schedule_day_of_month; ohne Tag: heute) -- dasselbe Raster wie der Scheduler
--   (fn_schedule_occurrences). Deshalb STABLE (heute), nicht IMMUTABLE.
--   Rest statt Gesamt: already_saved (opt, EUR, z. B. ein Startbestand, der schon
--   auf dem Topf liegt) wird vom Ziel abgezogen; gerechnet wird auf dem Rest. Rest <= 0 -> das Ziel ist gedeckt:
--   {ok:true, monthly_rate:0, months:0}; dann ist target_date Pflicht und muss in der Zukunft liegen (ein Ziel ohne
--   Datum gibt es nicht, eine Rate gibt es nicht mehr abzuleiten).
--   Nur Termine, die wirklich kommen: count_from (opt, Datum) = ab wann gezaehlt wird, wenn die erste Rate davor liegt
--   (Kontostand vom Stichtag enthaelt die Raten davor schon; fn_savings_goal_funding). Raster und zurueckgegebene
--   first_payment_date bleiben die erste Rate. Leer = ab der ersten Rate.
--   Eingabe jsonb: target_amount (Pflicht, > 0), already_saved (opt), first_payment_date (opt), schedule_day_of_month
--   (opt), count_from (opt), plus genau eines von {target_date, monthly_savings_rate}; relative Datumsangaben loest
--   core.fn_resolve_input_dates auf.
--   Rueckgabe: {ok:true, monthly_rate, target_date, months, first_payment_date (wirksam)} oder {ok:false, reason}:
--   Ziel <= 0, Zieldatum fehlt bei gedecktem Ziel, Zieldatum nicht in der Zukunft bzw. nicht nach dem ersten Termin,
--   kein Termin im Zeitraum, Raten-getrieben ohne n-ten Rasterpunkt ab dem ersten Termin, Rate <= 0, Rate so klein, dass das Ziel erst nach mehr als 1200 Raten (100 Jahren) erreicht
--   wuerde, weder Datum noch Rate; nicht aufloesbares Datum -> code:'invalid_date'.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_savings_rate_schedule(p jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_target NUMERIC := NULLIF(p->>'target_amount', '')::numeric;
    v_saved  NUMERIC := COALESCE(NULLIF(p->>'already_saved', '')::numeric, 0);
    v_rest   NUMERIC;
    v_date   DATE;
    v_rate   NUMERIC := NULLIF(p->>'monthly_savings_rate', '')::numeric;
    v_first  DATE;
    v_from   DATE;      -- ab hier zaehlen Termine (nie vor der ersten Rate)
    v_months INT;
    v_dates  JSONB;
BEGIN
    -- relative Datumsangaben ("in 2 years") -> ISO; nicht aufloesbar -> {ok:false, code:'invalid_date'}. Die Karte
    -- (tool_create_savings_goal) liest die Termine aus dieser fn, fn_create_savings_goal ebenfalls -> Karte = Write.
    v_dates := core.fn_resolve_input_dates(p, ARRAY['target_date', 'first_payment_date', 'count_from']);
    IF NOT (v_dates->>'ok')::boolean THEN RETURN v_dates; END IF;
    p := v_dates->'p';
    v_date  := NULLIF(p->>'target_date', '')::date;
    v_first := NULLIF(p->>'first_payment_date', '')::date;
    IF v_target IS NULL OR v_target <= 0 THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Target amount must be a positive number, got ' || COALESCE(v_target::text, 'null') || '.');
    END IF;
    IF v_first IS NULL THEN
        SELECT min(d) INTO v_first
        FROM finance.fn_schedule_occurrences(core.fn_today(), 1, 'month', NULLIF(p->>'schedule_day_of_month', '')::smallint,
                                             NULL, core.fn_today(), core.fn_today() + 62) d;
    END IF;
    v_from := GREATEST(v_first, NULLIF(p->>'count_from', '')::date);
    v_rest := v_target - v_saved;

    -- Gedeckt: keine Rate mehr ableitbar -> Rate 0; das Zieldatum ist Pflicht und muss in der Zukunft liegen.
    IF v_rest <= 0 THEN
        IF v_date IS NULL THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'The goal is already covered by the money that is already saved, so no monthly rate is needed - '
                       || 'ask the user for the target date (when the money will be used).');
        END IF;
        IF v_date <= core.fn_today() THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'Target date (' || v_date || ') must be in the future.');
        END IF;
        RETURN jsonb_build_object('ok', true, 'monthly_rate', 0, 'target_date', v_date, 'months', 0,
            'first_payment_date', v_first);
    END IF;

    IF v_date IS NOT NULL THEN
        -- Ziel-getrieben: Rate aus Rest / echte Abbuchungstermine bis einschliesslich Zieldatum (Raster des Schedulers).
        IF v_date <= v_first THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'Target date must be after the first payment date (' || v_first || ').');
        END IF;
        SELECT count(*) INTO v_months
        FROM finance.fn_schedule_occurrences(v_first, 1, 'month', NULLIF(p->>'schedule_day_of_month', '')::smallint, NULL, v_from, v_date) d;
        IF v_months = 0 THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'No payment falls between ' || CASE WHEN v_from > v_first THEN v_from::text ELSE 'the first payment date (' || v_first || ')' END
                       || ' and the target date (' || v_date || ') - ask the user for a later target date.');
        END IF;
        RETURN jsonb_build_object('ok', true,
            'monthly_rate', CEIL(v_rest / v_months * 100) / 100, 'target_date', v_date, 'months', v_months,
            'first_payment_date', v_first);
    ELSIF v_rate IS NOT NULL THEN
        -- Raten-getrieben: Zieldatum aus Ziel / Rate.
        IF v_rate <= 0 THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'Monthly savings rate must be a positive number, got ' || v_rate || '.');
        END IF;
        -- Obergrenze: die Terminliste wird bis zur n-ten Rate aufgezaehlt; eine Rate, die erst nach 100 Jahren reicht, ist ein
        -- Eingabefehler (Rate/Ziel verwechselt), keine Vorschau
        IF v_rest / v_rate > 1200 THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'The monthly savings rate (' || v_rate || ') is too small to reach the target within 100 years - '
                       || 'ask the user to check the target amount and the rate.');
        END IF;
        v_months := CEIL(v_rest / v_rate)::int;
        -- Zieldatum = Tag der letzten (n-ten) Rate im Raster; dieselbe Zaehlung wie oben (Ziel-getrieben), daher bleibt die
        -- Rate beim spaeteren Aendern (fn_set_savings_goal) stabil. n = 1: erste Rate + 1 Tag (das Datum muss nach der ersten
        -- Rate liegen; die zweite Rate liegt einen Monat spaeter, die Zahl der Raten bis dahin bleibt 1).
        SELECT d INTO v_date
        FROM finance.fn_schedule_occurrences(v_first, 1, 'month', NULLIF(p->>'schedule_day_of_month', '')::smallint, NULL,
                                             v_from, (v_from + make_interval(months => v_months + 1))::date) d
        ORDER BY d OFFSET v_months - 1 LIMIT 1;
        IF v_date IS NULL THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'No payment dates could be derived for the first payment date (' || v_first || ') - ask the user for a different first payment date.');
        END IF;
        IF v_months = 1 THEN v_date := v_date + 1; END IF;
        RETURN jsonb_build_object('ok', true,
            'monthly_rate', v_rate,
            'target_date', v_date,
            'months', v_months,
            'first_payment_date', v_first);
    ELSE
        RETURN jsonb_build_object('ok', false,
            'reason', 'Provide either a target_date (then the monthly rate is computed) or a monthly_savings_rate (then the target date is computed).');
    END IF;
END;
$$;
