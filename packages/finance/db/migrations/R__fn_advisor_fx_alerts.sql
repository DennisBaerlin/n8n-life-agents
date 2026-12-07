-- ============================================================
-- fn_advisor_fx_alerts (READ, STABLE) -- Berater-Hinweis fx_rate_stale:<waehrung> (Teil von fn_advisor_review)
--   Stand je Waehrung aus fn_fx_rate_status: aelter als finance.fx_stale_days -> Hinweis, weil die Summen mit dem alten
--   Kurs weiterrechnen (sonst still falsch). Ein vom Nutzer genannter Kurs (source = fn_manual_rate_source()) meldet sich
--   erst nach finance.manual_rate_stale_days und mit eigenem Satz (finance.advisor.fx_rate_stale_manual): kein Abruf ist
--   ausgefallen, der Nutzer soll nur pruefen, ob sein Kurs noch stimmt. Ohne jeden Kurs meldet data_quality (dq_null_rate),
--   hier nicht doppelt.
--   Eingabe: keine. Rueckgabe: jsonb-Array von core.fn_staleness_alert-Eintraegen (msg {currency, date, days}).
--   Tests: tests/db/finance/test_fn_advisor_review.sql (fx_rate_stale), tests/db/finance/test_fn_set_manual_fx_rate.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_advisor_fx_alerts()
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_feed   CONSTANT numeric := core.fn_config_require('finance', 'finance', 'fx_stale_days')::numeric;
    v_manual CONSTANT numeric := core.fn_config_require('finance', 'finance', 'manual_rate_stale_days')::numeric;
    v_alerts jsonb := '[]'::jsonb;
    v_is_man boolean;
    r        record;
BEGIN
    FOR r IN
        SELECT s.code, s.last_as_of AS as_of, s.source
        FROM finance.fn_fx_rate_status() s
        WHERE s.status <> 'missing'
        ORDER BY s.code
    LOOP
        v_is_man := r.source = finance.fn_manual_rate_source();
        v_alerts := v_alerts || core.fn_staleness_alert(
            'fx_rate_stale:' || r.code, 'fx_rate_stale', current_date - r.as_of, CASE WHEN v_is_man THEN v_manual ELSE v_feed END,
            jsonb_build_array(core.fn_ui_tpl(
                CASE WHEN v_is_man THEN 'finance.advisor.fx_rate_stale_manual' ELSE 'finance.advisor.fx_rate_stale' END,
                jsonb_build_object('currency', r.code, 'date', core.fn_ui_date(r.as_of),
                                   'days', core.fn_ui_num(current_date - r.as_of)))));
    END LOOP;
    RETURN v_alerts;
END;
$$;
