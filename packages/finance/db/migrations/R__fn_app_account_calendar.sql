-- ============================================================
-- finance.fn_app_account_calendar(p_account_id, p_ls, p_hh, p_person) — Kalender „Zahlungen je Konto“ der Mini-App
--   (READ, STABLE). Gerufen von finance.fn_app_screen_accounts an der aufgeklappten Zahlungs-Liste eines Kontos, mit
--   dessen Urteil p_ls = finance.fn_account_low_state (nicht neu gerechnet) und der Sicht (p_hh, p_person).
--   Zeitraum: Konto mit Vorschau aus dem Auszug (source outlook, verdict nicht stale) ab dem Tag nach dem letzten Auszug
--   (offene, ueberfaellige Zahlungen stehen an ihrem Faelligkeitstag), jedes andere ab heute; bis zum Ende des Monats
--   finance.app_calendar_months (laufender Monat mitgezaehlt).
--   Vorkommen allein aus finance.fn_app_payment_occurrences (dieselben Zeilen und Namen wie die Liste darueber, Betraege
--   in Kontowaehrung). Je Tag mit Zahlungen: Summe rein und raus getrennt, ganze Einheiten (fehlt ein Betrag, ist die
--   Summe dieser Richtung null), dazu die Zahlungen mit Cent. Kein laufender Kontostand (die Rechnung enthielte die
--   geschaetzten Alltagsausgaben, die hier bewusst fehlen).
--   Markierung nur bei source outlook, verdict buffer, state warn/alert und low_date im Zeitraum: ein Tag, Legende
--   „Tiefster Stand am {date}“ (finance.app.accounts.low_result).
--   RUECKGABE: {open, back, note, hint, empty_day, prev, next (tpl), mark_text: tpl|null,
--     months: [{month: fn_ui_month lang, offset: Leerfelder vor dem 1. (Woche ab Montag), length, today: Tag|null,
--               mark: {day, state}|null, days: [{day, date, in, out (fn_ui_num mit Vorzeichen)|null,
--               rows: [{label, value: money mit Vorzeichen}]}]}]}
--   plpgsql (ruft das alphabetisch spaetere fn_app_payment_occurrences, liest Config zur Laufzeit), INVOKER: nur der DEFINER-Handler ruft sie.
--   Tests: tests/db/finance/test_fn_app_account_calendar.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_app_account_calendar(p_account_id int, p_ls jsonb, p_hh boolean, p_person text)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_today date := core.fn_today();
    v_from  date := v_today;
    v_until date := (date_trunc('month', core.fn_today())
                     + make_interval(months => core.fn_config_require('finance', 'finance', 'app_calendar_months')::int)
                     - interval '1 day')::date;
    v_low   date;
    v_occ   jsonb;
    v_months jsonb;
BEGIN
    IF p_ls->>'source' = 'outlook' AND p_ls->>'verdict' IS DISTINCT FROM 'stale' THEN
        SELECT LEAST(a.last_reconciled_at + 1, v_today) INTO v_from
          FROM finance.accounts a WHERE a.id = p_account_id AND a.last_reconciled_at IS NOT NULL;
        v_from := COALESCE(v_from, v_today);
    END IF;
    IF p_ls->>'source' = 'outlook' AND p_ls->>'verdict' = 'buffer' AND p_ls->>'state' IN ('warn', 'alert')
       AND (p_ls->>'low_date')::date BETWEEN v_from AND v_until THEN
        v_low := (p_ls->>'low_date')::date;
    END IF;

    v_occ := finance.fn_app_payment_occurrences(p_account_id, v_from, v_until, p_hh, p_person);

    WITH o AS (
        SELECT (x->>'date')::date AS d, (x->>'amount')::numeric AS amt, x->>'cur' AS cur, x->'label' AS label, n
          FROM jsonb_array_elements(v_occ->'rows') WITH ORDINALITY AS t(x, n)
    ), dd AS (
        SELECT d,
               -- NULL in einer Richtung macht deren Summe unbekannt (sum ueberginge es still)
               CASE WHEN bool_or(amt IS NULL) THEN NULL ELSE sum(amt) FILTER (WHERE amt > 0) END AS s_in,
               CASE WHEN bool_or(amt IS NULL) THEN NULL ELSE sum(amt) FILTER (WHERE amt < 0) END AS s_out,
               jsonb_agg(jsonb_build_object('label', label, 'value', core.fn_ui_money(amt, cur, true)) ORDER BY n) AS rows
          FROM o GROUP BY d
    ), m AS (
        SELECT gs::date AS m0 FROM generate_series(date_trunc('month', v_from), date_trunc('month', v_until), interval '1 month') gs
    )
    SELECT jsonb_agg(jsonb_build_object(
               'month', core.fn_ui_month(m.m0, true),
               'offset', extract(isodow FROM m.m0)::int - 1,
               'length', extract(day FROM (m.m0 + interval '1 month - 1 day'))::int,
               'today', CASE WHEN date_trunc('month', v_today) = m.m0 THEN extract(day FROM v_today)::int END,
               'mark', CASE WHEN v_low IS NOT NULL AND date_trunc('month', v_low) = m.m0
                            THEN jsonb_build_object('day', extract(day FROM v_low)::int, 'state', p_ls->>'state') END,
               'days', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                                     'day', extract(day FROM dd.d)::int, 'date', core.fn_ui_date(dd.d),
                                     'in', CASE WHEN dd.s_in IS NOT NULL THEN core.fn_ui_num(round(dd.s_in), 0, true) END,
                                     'out', CASE WHEN dd.s_out IS NOT NULL THEN core.fn_ui_num(round(dd.s_out), 0, true) END,
                                     'rows', dd.rows) ORDER BY dd.d)
                                   FROM dd WHERE date_trunc('month', dd.d) = m.m0), '[]'::jsonb))
           ORDER BY m.m0)
      INTO v_months FROM m;

    RETURN jsonb_build_object(
        'open', core.fn_ui_tpl('finance.app.accounts.cal_open'),
        'back', core.fn_ui_tpl('finance.app.accounts.cal_back'),
        'note', core.fn_ui_tpl('finance.app.accounts.cal_note'),
        'hint', core.fn_ui_tpl('finance.app.accounts.cal_hint'),
        'empty_day', core.fn_ui_tpl('finance.app.accounts.cal_empty_day'),
        'prev', core.fn_ui_tpl('finance.app.accounts.cal_prev'),
        'next', core.fn_ui_tpl('finance.app.accounts.cal_next'),
        'mark_text', CASE WHEN v_low IS NOT NULL
                          THEN core.fn_ui_tpl('finance.app.accounts.low_result', jsonb_build_object('date', core.fn_ui_date(v_low))) END,
        'months', v_months);
END $$;
