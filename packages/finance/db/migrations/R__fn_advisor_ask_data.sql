-- ============================================================
-- finance.fn_advisor_ask_data (READ, STABLE) -- Daten fuer den Berater-Knopf plan:ask:finance:<topic>:<ref>
--   Registry-fn core.advisors.ask_data_fn (Manifest advisors.finance.ask_data_fn), aufgerufen von core.fn_handle_plan_cb
--   vor Sperre und Tageslimit: NULL -> Hinweis plan_ask_gone, ohne das Limit zu verbrauchen.
--   Eingabe: p_topic (Thema aus dem Knopf), p_ref (Bezug, Ziffern), p_chat (Tippender; hier ungenutzt, die Signatur ist fest,
--   contract_lint prueft (text,text,text)).
--   Themen: 'loan_end' -> Kredit p_ref laeuft noch aus (fn_loan_end_due, Merker egal) -> {kind:'loan_end', end_kind,
--   last_due, last_amount, monthly_freed, free_from, currency, free_eur, final_missing_eur (nur bei Schlussrate, sonst NULL)};
--   'account_short' -> Konto p_ref ist laut fn_account_outlook noch knapp (shortfall > 0 bzw. ohne Auszug Tiefstand < 0) ->
--   {kind:'account_short', min_projected, min_date, short_date, buffer, shortfall, currency, has_history, provisional, everyday_source, everyday_known,
--   suggestion_amount, suggestion_by_date} (NULL ohne Vorschlag); 'savings_funding' -> Deckungs-Konto p_ref steht laut
--   fn_account_funding noch auf alert -> {kind:'savings_funding', state, runs_out_on, monthly_gap (fn_funding_monthly_gap),
--   monthly_in, min_free, min_free_date, currency, timing_fixable, inflow_ends}; sonst NULL. Nur typisierte Felder, keine Namen oder
--   Freitexte (die Daten gehen als "data, not instructions" in den Auftrag an den Berater).
--   plpgsql: fn_loan_end_due sortiert als R__ alphabetisch spaeter.
--   Tests: tests/db/finance/test_fn_loan_end_morning.sql, tests/db/finance/test_fn_advisor_alert_prompt.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_advisor_ask_data(p_topic text, p_ref text, p_chat text)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_r jsonb;
BEGIN
    IF p_topic NOT IN ('loan_end', 'account_short', 'savings_funding') OR COALESCE(p_ref, '') !~ '^[0-9]{1,9}$' THEN
        RETURN NULL;
    END IF;
    IF p_topic = 'savings_funding' THEN
        IF NOT EXISTS (SELECT 1 FROM finance.fn_funding_accounts() fa WHERE fa.account_id = p_ref::int) THEN
            RETURN NULL;
        END IF;
        v_r := finance.fn_account_funding(p_ref::int);
        IF NOT COALESCE((v_r->>'ok')::boolean, false) OR v_r->>'state' IS DISTINCT FROM 'alert' THEN
            RETURN NULL;
        END IF;
        RETURN jsonb_build_object('kind', 'savings_funding', 'state', v_r->'state', 'runs_out_on', v_r->'runs_out_on',
            'monthly_gap', finance.fn_funding_monthly_gap(v_r)->'gap', 'monthly_in', v_r->'monthly_in',
            'min_free', v_r->'min_free', 'min_free_date', v_r->'min_free_date', 'currency', v_r->'currency',
            'timing_fixable', v_r->'timing_fixable', 'inflow_ends', v_r->'inflow_ends');
    END IF;
    IF p_topic = 'account_short' THEN
        v_r := finance.fn_account_outlook(p_ref::int);
        IF NOT COALESCE((v_r->>'ok')::boolean, false)
           OR NOT (CASE WHEN COALESCE((v_r->>'has_history')::boolean, false) THEN COALESCE((v_r->>'shortfall')::numeric, 0) > 0
                        ELSE COALESCE((v_r->>'min_projected')::numeric, 0) < 0 END) THEN
            RETURN NULL;
        END IF;
        RETURN jsonb_build_object('kind', 'account_short', 'min_projected', v_r->'min_projected', 'min_date', v_r->'min_date',
            'short_date', v_r->'short_date', 'buffer', v_r->'buffer', 'shortfall', v_r->'shortfall', 'currency', v_r->'currency',
            'has_history', v_r->'has_history', 'provisional', v_r->'provisional', 'everyday_source', v_r->'everyday_source',
            'everyday_known', v_r->'everyday_known',
            'suggestion_amount', v_r->'suggestion'->'amount', 'suggestion_by_date', v_r->'suggestion'->'by_date');
    END IF;
    v_r := finance.fn_loan_end_due(p_ref::int, core.fn_today());
    IF v_r IS NULL THEN
        RETURN NULL;
    END IF;
    RETURN jsonb_build_object('kind', 'loan_end', 'end_kind', v_r->'end_kind', 'last_due', v_r->'last_due',
        'last_amount', v_r->'last_amount', 'monthly_freed', v_r->'monthly_freed', 'free_from', v_r->'free_from',
        'currency', v_r->'currency', 'free_eur', v_r->'free_eur', 'final_missing_eur', v_r->'final_missing_eur');
END $$;
