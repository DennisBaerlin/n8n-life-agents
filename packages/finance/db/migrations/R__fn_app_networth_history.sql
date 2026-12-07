-- ============================================================
-- finance.fn_app_networth_history(p_pid, p_hh, p_total, p_gap) — Zeile des Abschnitts „Verlauf“ der Mini-App-Startseite (READ, STABLE)
--   Gerufen von finance.fn_app_screen_overview mit dessen Sicht (p_hh = core.fn_app_sees_household) und dem Kopf-Wert
--   (p_total, p_gap); den Abschnitt mit Titel baut der Handler. Quelle finance.networth_snapshots; Sicht wie der Kopf: Haushalt = Zeilen ohne Besitzer oder einer
--   heutigen Person, die kein Kind ist; sonst nur owner_person_id = p_pid. Zeilen einer entfernten Person zaehlen nie
--   (snapshots haben keinen FK; im Kopf kann es sie nicht mehr geben).
--   Tagesstand je bucket round(sum, 2), dann Summe (genau wie der Kopf). Tage mit einer Kurs-Luecke sind keine Punkte.
--   Fenster: Tage im Bereich [heute - finance.app_history_days, heute); der heutige Tagesstand ist kein Punkt, der
--   letzte Punkt ist der Live-Wert p_total (sonst zwei Zahlen fuer „heute“).
--   Punkte: x = Prozent der Tage seit dem ersten Punkt, y = Prozent zwischen Tief und Hoch einschliesslich p_total
--   (50 bei gleichem Stand), beide auf eine Nachkommastelle; die Seite rechnet nur Prozent in Pixel um.
--   NULL (kein Abschnitt): p_gap, p_total NULL, keine Tagesstaende oder erster Punkt juenger als
--   finance.app_history_min_days.
--   RUECKGABE: Zeile {label „Vermoegen seit {date}“, sub:null, value: Veraenderung p_total - erster Punkt (money,
--     sign), gap:false, pill:null, progress:null, target:null, details:[], chart:{points:[{x,y}], from:{label date,
--     value money}, to:{label „heute“, value money}}} | NULL
--   plpgsql (liest Config zur Laufzeit), INVOKER: nur der DEFINER-Handler fn_app_screen_overview ruft sie.
--   Tests: tests/db/finance/test_fn_app_networth_history.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_app_networth_history(p_pid text, p_hh boolean, p_total numeric, p_gap boolean)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_today date := core.fn_today();
    v_days  int  := core.fn_config_require('finance', 'finance', 'app_history_days')::int;
    v_min   int  := core.fn_config_require('finance', 'finance', 'app_history_min_days')::int;
    v_first date;
    v_fval  numeric;
    v_pts   jsonb;
BEGIN
    IF p_gap OR p_total IS NULL THEN
        RETURN NULL;
    END IF;

    WITH b AS (
        SELECT s.snapshot_date AS d, s.bucket, round(sum(s.value_eur), 2) AS val, bool_or(s.has_fx_gap) AS gap
          FROM finance.networth_snapshots s
          LEFT JOIN core.fn_household_persons() hp ON hp.person_id = s.owner_person_id
         WHERE s.snapshot_date >= v_today - v_days AND s.snapshot_date < v_today
           AND CASE WHEN p_hh THEN s.owner_person_id IS NULL OR (hp.person_id IS NOT NULL AND hp.role IS DISTINCT FROM 'child')
                    ELSE s.owner_person_id = p_pid END
         GROUP BY s.snapshot_date, s.bucket
    ), day AS (
        SELECT d, sum(val) AS v FROM b GROUP BY d HAVING NOT bool_or(gap OR val IS NULL)
        UNION ALL
        SELECT v_today, p_total
    ), rng AS (
        SELECT min(d) AS first, min(v) AS lo, max(v) AS hi FROM day
    )
    SELECT r.first, (SELECT v FROM day WHERE d = r.first),
           jsonb_agg(jsonb_build_object(
               'x', CASE WHEN dy.d = v_today THEN 100 ELSE round(100.0 * (dy.d - r.first) / NULLIF(v_today - r.first, 0), 1) END,
               'y', CASE WHEN r.hi = r.lo THEN 50 ELSE round(100 * (dy.v - r.lo) / (r.hi - r.lo), 1) END) ORDER BY dy.d)
      INTO v_first, v_fval, v_pts
      FROM day dy CROSS JOIN rng r
     GROUP BY r.first;

    IF v_first IS NULL OR v_today - v_first < v_min THEN
        RETURN NULL;
    END IF;

    RETURN jsonb_build_object(
        'label', core.fn_ui_tpl('finance.app.overview.history_since', jsonb_build_object('date', core.fn_ui_date(v_first))),
        'sub', NULL,
        'value', core.fn_ui_money(p_total - v_fval, 'EUR', true),
        'gap', false, 'pill', NULL, 'progress', NULL, 'target', NULL,
        'details', '[]'::jsonb,
        'chart', jsonb_build_object(
            'points', v_pts,
            'from', jsonb_build_object('label', core.fn_ui_date(v_first), 'value', core.fn_ui_money(v_fval, 'EUR')),
            'to', jsonb_build_object('label', core.fn_ui_tpl('finance.app.overview.history_today'),
                                     'value', core.fn_ui_money(p_total, 'EUR'))));
END $$;
