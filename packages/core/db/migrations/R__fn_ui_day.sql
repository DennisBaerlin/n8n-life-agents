-- ============================================================
-- core.fn_ui_day(p_value, p_today) / core.fn_ui_month_day(p_day) (READ, STABLE bzw. IMMUTABLE) -- Tage in Worten fuer Karten und ihre Texte
--   fn_ui_day: „1. Februar“ (en „1 February“, ko „2월 1일“), das Jahr nur, wenn es nicht das von p_today ist (Karten-Regel 9 in docs/reference/ui.md).
--   fn_ui_month_day: wiederkehrender Tag im Monat, „am 13.“; -1 und 31 „am Monatsende“, -2 „am vorletzten Tag“.
--   Beide liefern einen tpl-Wert (core.fn_ui_tpl) statt einer neuen Datums-Art: So zeigen ihn Datenbank, Dienst und App ohne eigenen Zweig.
--   Ein deutscher Satz endet nicht auf fn_ui_month_day, sonst stehen zwei Punkte da. NULL -> NULL.
--   plpgsql: core.fn_ui_tpl entsteht in einer alphabetisch spaeteren R__-Datei.
--   Tests: tests/db/core/test_fn_ui_day.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_ui_day(p_value date, p_today date DEFAULT core.fn_today())
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN CASE WHEN p_value IS NOT NULL THEN core.fn_ui_tpl(
        CASE WHEN extract(year FROM p_value) = extract(year FROM p_today) THEN 'core.fmt.day_month' ELSE 'core.fmt.day_month_year' END,
        jsonb_build_object('day', extract(day FROM p_value)::int::text, 'year', extract(year FROM p_value)::int::text,
            'month', core.fn_ui_tpl((ARRAY['core.fmt.month_1', 'core.fmt.month_2', 'core.fmt.month_3', 'core.fmt.month_4', 'core.fmt.month_5', 'core.fmt.month_6', 'core.fmt.month_7',
                'core.fmt.month_8', 'core.fmt.month_9', 'core.fmt.month_10', 'core.fmt.month_11', 'core.fmt.month_12'])[extract(month FROM p_value)::int]))) END;
END;
$$;

CREATE OR REPLACE FUNCTION core.fn_ui_month_day(p_day int)
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
    RETURN CASE WHEN p_day IN (-1, 31) THEN core.fn_ui_tpl('core.fmt.on_last_day')
                WHEN p_day = -2 THEN core.fn_ui_tpl('core.fmt.on_second_last_day')
                WHEN p_day IS NOT NULL THEN core.fn_ui_tpl('core.fmt.on_day', jsonb_build_object('day', p_day::text)) END;
END;
$$;
