-- ============================================================
-- fn_advisor_funding_alerts (READ, STABLE) -- Berater-Punkt savings_funding:<konto> (Teil von fn_advisor_review)
--   „Reicht das Geld fuer meine Sparplaene?" auch ohne Schreibvorgang: je Deckungs-Konto (finance.fn_funding_accounts)
--   im Zustand alert laut finance.fn_account_funding ein Punkt. warn bleibt still (nur Karten-Hinweis beim Anlegen).
--   Der Satz folgt derselben Lage wie der Karten-Hinweis (fn_savings_funding_fold): Fehlbetrag je Monat > 0 ->
--   savings_funding (Betrag aus fn_funding_monthly_gap); sonst ein frueherer Eingangstag behebt es (timing_fixable) ->
--   savings_funding_timing; sonst ein Zubringer endet (inflow_ends) -> savings_funding_inflow_ends mit dem Namen des
--   endenden Eingangs (Glied wie in fn_account_funding: fn_account_flows, ohne Besitzer-Entitaet); ohne Namen und sonst
--   savings_funding_low. Immer dahinter der Weg savings_funding_ask.
--   latch_keys = [runs_out_on]: dieselbe Lage meldet sich einmal, jede neue Lage (anderes Datum) wieder.
--   own_message: bald leer meldet finance.fn_account_short_due mit eigenem Schalter; told_keys: hat sie gewarnt, schweigt der
--   Waechter, bis ihr Merker auslaeuft (finance.account_short_quiet_days nach dem letzten dringenden Tag).
--   Ebenso, wenn heute schon die Frage zum Dauerauftrag dieses Kontos kam (finance.fn_balance_order_told): Sie behebt dieselbe Luecke.
--   picture_values {account_id, account_label, currency, min, min_date, runs_out_on} fuer das Bild
--   (fn_advisor_alert_prompt -> fn_account_short_picture('savings_funding', ...)); min = tiefster freier Stand.
--   Eingabe: keine. Rueckgabe: jsonb-Array der Punkte (metric_key, kind, label, value, latch_keys, own_message, told_keys, picture_values, msg).
--   Tests: tests/db/finance/test_fn_advisor_review.sql (Block SF)
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_advisor_funding_alerts()
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_alerts jsonb := '[]'::jsonb;
    v_f      jsonb;
    v_gap    numeric;
    v_date   date;
    v_ends   date;
    v_label  text;
    v_src    text;
    v_first  jsonb;
    v_id     int;
    v_told   text;
BEGIN
    FOR v_id IN SELECT DISTINCT fa.account_id FROM finance.fn_funding_accounts() fa ORDER BY 1 LOOP
        v_f := finance.fn_account_funding(v_id);
        CONTINUE WHEN (v_f->>'ok')::boolean IS DISTINCT FROM true OR v_f->>'state' IS DISTINCT FROM 'alert';
        v_gap  := (finance.fn_funding_monthly_gap(v_f)->>'gap')::numeric;
        v_date := (v_f->>'runs_out_on')::date;
        v_ends := (v_f->>'inflow_ends')::date;
        v_label := finance.fn_account_label_of(v_id, NULL);
        v_told := finance.fn_balance_order_told(v_id);
        -- Name des endenden Eingangs: dieselbe Regel wie fn_account_funding (massgebliches Glied aus fn_account_flows,
        -- Uebertrag auf dieses Konto ohne Besitzer-Entitaet, letzter Termin = inflow_ends); ohne Treffer kein Ursachen-Satz
        v_src := NULL;
        IF v_ends IS NOT NULL THEN
            SELECT string_agg(DISTINCT r.name, ', ' ORDER BY r.name) INTO v_src
              FROM finance.fn_account_flows(v_id) f
              JOIN finance.recurring_payments r ON r.id = f.rp_id
             WHERE f.side = 'in' AND r.target_account_id = v_id AND finance.fn_recurring_owner(r.id) IS NULL
               AND finance.fn_recurring_last_due(r.id) = v_ends;
        END IF;
        IF v_gap > 0 THEN
            v_first := core.fn_ui_tpl('finance.advisor.savings_funding', jsonb_build_object('account', v_label,
                           'date', core.fn_ui_date(v_date), 'gap', core.fn_ui_money(v_gap, v_f->>'currency')));
        ELSIF COALESCE((v_f->>'timing_fixable')::boolean, false) THEN
            v_first := core.fn_ui_tpl('finance.advisor.savings_funding_timing', jsonb_build_object('account', v_label,
                           'date', core.fn_ui_date(v_date)));
        ELSIF v_src IS NOT NULL THEN
            v_first := core.fn_ui_tpl('finance.advisor.savings_funding_inflow_ends', jsonb_build_object('account', v_label,
                           'end', core.fn_ui_date(v_ends), 'source', v_src, 'date', core.fn_ui_date(v_date)));
        ELSE
            v_first := core.fn_ui_tpl('finance.advisor.savings_funding_low', jsonb_build_object('account', v_label,
                           'date', core.fn_ui_date(v_date)));
        END IF;
        v_alerts := v_alerts || jsonb_build_object(
            'metric_key', 'savings_funding:' || v_id,
            'kind',       'savings_funding',
            'label',      'savings_funding',
            -- dieselbe Grenze wie in fn_advisor_hints: ab dann meldet die eigene Warnung
            'own_message', finance.fn_warning_due_soon(LEAST(v_date, (v_f->>'min_date')::date)),
            'value',      v_gap,
            'latch_keys', jsonb_build_array(v_date::text),
            'told_keys',  jsonb_build_array(jsonb_build_object('source', 'finance:account_short', 'key', 'savings_funding:' || v_id))
                            || CASE WHEN v_told IS NULL THEN '[]'::jsonb ELSE jsonb_build_array(jsonb_build_object('source', 'finance:balance_order', 'key', v_told)) END,
            'picture_values', jsonb_build_object('account_id', v_id, 'account_label', v_label, 'currency', v_f->>'currency',
                'min', COALESCE((v_f->>'min_free')::numeric, (v_f->>'min_projected')::numeric),
                'min_date', COALESCE((v_f->>'min_free_date')::date, (v_f->>'min_date')::date), 'runs_out_on', v_date),
            'msg', jsonb_build_array(v_first,
                core.fn_ui_tpl('finance.advisor.savings_funding_ask', jsonb_build_object('account', v_label))));
    END LOOP;
    RETURN v_alerts;
END;
$$;
