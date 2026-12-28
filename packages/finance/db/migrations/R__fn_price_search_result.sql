-- ============================================================
-- fn_price_search_result (WRITE) -- wie die Kurs-Suche weitergeht: Vorschlag, Websuche oder Antwort (agent.finance.sub_search_price)
--   Eingabe p: {chat_id, holding_id, step 'search' (Boersen-Treffer) | 'web' (Treffer der Websuche) | 'applied' (nach der Uebernahme und dem
--     Kurs-Abruf), candidate {provider_symbol, currency, market_price, adoptable, name, exchange}}.
--   Vorgeschlagen wird nur mit ISIN, adoptable (Plausi-Pruefung, agent.finance.sub_resolve_yahoo_symbol) und einem anderen Symbol als dem heutigen.
--   RUECKGABE {ok:true} mit genau einem von: prompt_id (Frage der Art price_symbol, bereitgelegt), try_web:true, lines [tpl] (Antwort, core.fn_tap_result
--     rendert sie) | {ok:false, reason invalid_input}.
--   Laeuft unter finance_rw. Tests: tests/db/finance/test_fn_price_gap_morning.sql, tests/db/cross/test_role_permissions.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_price_search_result(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_id   int   := CASE WHEN p->>'holding_id' ~ '^[0-9]{1,9}$' THEN (p->>'holding_id')::int END;
    v_step text  := COALESCE(p->>'step', '');
    c      jsonb := COALESCE(p->'candidate', '{}'::jsonb);
    v_sym  text  := upper(btrim(COALESCE(p->'candidate'->>'provider_symbol', '')));
    v_name text;
    v_vals jsonb;
    v_ok   boolean;
    v_res  jsonb;
    g      jsonb;
    st     record;
BEGIN
    IF v_id IS NULL OR v_step NOT IN ('search', 'web', 'applied') THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'invalid_input');
    END IF;
    SELECT h.name INTO v_name FROM finance.depot_holdings h WHERE h.id = v_id;
    v_vals := jsonb_build_object('name', COALESCE(v_name, '-'));
    IF v_step = 'applied' THEN
        SELECT * INTO st FROM finance.fn_holding_price_status(ARRAY[v_id]) x;
        RETURN jsonb_build_object('ok', true, 'lines', jsonb_build_array(CASE WHEN st.status = 'ok'
            THEN core.fn_ui_tpl('finance.price_search.applied', v_vals || jsonb_build_object('price', core.fn_ui_money(st.price, st.price_currency, p_unit => true), 'date', core.fn_ui_date(st.price_as_of)))
            ELSE core.fn_ui_tpl('finance.price_search.applied_noprice', v_vals) END));
    END IF;
    SELECT e INTO g FROM jsonb_array_elements(finance.fn_price_gaps()->'gaps') e WHERE (e->>'holding_id')::int = v_id;
    IF g IS NULL THEN
        RETURN jsonb_build_object('ok', true, 'lines', jsonb_build_array(core.fn_ui_tpl('finance.dialog.price_gap_already', v_vals)));
    END IF;
    v_ok := g->>'isin' IS NOT NULL AND v_sym <> '' AND v_sym IS DISTINCT FROM upper(COALESCE(g->>'feed_symbol', '')) AND COALESCE((c->>'market_price')::numeric, 0) > 0;
    v_vals := v_vals || jsonb_build_object('symbol', v_sym, 'listing', COALESCE(NULLIF(c->>'exchange', ''), NULLIF(c->>'name', ''), v_sym),
        'price', core.fn_ui_money(COALESCE((c->>'market_price')::numeric, 0), COALESCE(NULLIF(c->>'currency', ''), 'EUR'), p_unit => true));
    IF v_ok AND COALESCE((c->>'adoptable')::boolean, false) THEN
        v_res := core.fn_queue_package_prompt(jsonb_build_object('kind', 'price_symbol', 'chat_id', p->>'chat_id', 'agent', 'agent.finance', 'prepared', true,
            'card', jsonb_build_object('lines', jsonb_build_array(jsonb_build_object('kind', 'text', 'key', 'finance.price_search.found', 'params', v_vals))),
            'options', '[{"key": "use", "label_key": "finance.dialog.price_gap_btn_apply"}, {"key": "later", "label_key": "finance.dialog.price_gap_btn_later"}]'::jsonb,
            'payload', jsonb_build_object('subject', 'holding:' || v_id, 'holding_id', v_id, 'expected_feed_symbol', g->>'feed_symbol',
                'provider_symbol', v_sym, 'quote_currency', c->>'currency', 'label', 'price source question: ' || (g->>'name'))));
        IF (v_res->>'ok')::boolean THEN
            RETURN jsonb_build_object('ok', true, 'prompt_id', v_res->'prompt_id');
        END IF;
        RETURN jsonb_build_object('ok', false, 'reason', v_res->>'reason');
    END IF;
    IF v_step = 'search' AND g->>'isin' IS NOT NULL THEN
        RETURN '{"ok": true, "try_web": true}'::jsonb;
    END IF;
    RETURN jsonb_build_object('ok', true, 'lines', jsonb_build_array(
        core.fn_ui_tpl(CASE WHEN v_ok THEN 'finance.price_search.maybe' ELSE 'finance.dialog.price_gap_none' END, v_vals),
        core.fn_ui_tpl('finance.dialog.price_gap_ways', jsonb_build_object('name', v_vals->'name'))));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_price_search_result(jsonb) FROM public;
