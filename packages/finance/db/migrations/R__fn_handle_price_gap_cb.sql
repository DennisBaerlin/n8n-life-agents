-- ============================================================
-- fn_handle_price_gap_cb (CALLBACK HANDLER) -- Registry-Handler des Callback-Prefix 'pgap' (nur Owner)
--   Knoepfe des Notierungs-Vorschlags fuer ein Papier ohne Kurs (cron_remind_missing_prices).
--   pgap:a:<position>:<symbol>:<waehrung>:<bisheriges symbol> -> fn_apply_price_symbol; die prueft, ob die Luecke noch besteht und das
--     Symbol noch das der Frage ist. Zeile price_gap_applied_noprice (der Kurs kommt mit dem naechsten Abruf) | price_gap_already
--     (already_resolved, not_found) | price_gap_failed.
--   pgap:l:<position> -> kein Write (der Latch fragt nach 7 Tagen wieder), Zeile price_gap_later.
--   Das bisherige Symbol steht hinten: es kann von Hand eingetragen sein und einen Doppelpunkt tragen.
--   p: {data, chat_id, chat_type}. Rueckgabe {ok:true, edit:{keep_text, append}} |
--   {ok:false, reason (not_allowed|bad_data|already_resolved|not_saved), toast?, edit?}. Nie RAISE (EXCEPTION WHEN OTHERS).
--   Tests: tests/db/finance/test_fn_handle_price_gap_cb.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_handle_price_gap_cb(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_data  text := COALESCE(p->>'data', '');
    v_a     text[] := regexp_match(v_data, '^pgap:a:([0-9]{1,9}):([^:[:space:]]{1,30}):([A-Za-z]{3}):(.+)$');
    v_id    int  := COALESCE(v_a[1], substring(v_data FROM '^pgap:l:([0-9]{1,9})$'))::int;
    v_tap   jsonb;
    v_lang  text;
    v_name  text;
    v_r     jsonb;
    v_out   text;
BEGIN
    v_tap := finance.fn_owner_tap(p->>'chat_id');
    v_lang := v_tap->>'lang';
    IF v_tap ? 'refusal' THEN RETURN v_tap->'refusal'; END IF;
    SELECT h.name INTO v_name FROM finance.depot_holdings h WHERE h.id = v_id;
    IF v_name IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'bad_data', 'toast', core.fn_ui_text('core.orch.toast_action_unavailable', v_lang));
    END IF;
    IF v_a IS NULL THEN
        RETURN jsonb_build_object('ok', true, 'edit', jsonb_build_object('keep_text', true, 'append',
            core.fn_ui_text('finance.dialog.price_gap_later', v_lang, jsonb_build_object('name', v_name))));
    END IF;

    BEGIN
        v_r := finance.fn_apply_price_symbol(jsonb_build_object(
            'holding_id', v_id, 'provider_symbol', v_a[2], 'quote_currency', v_a[3], 'expected_feed_symbol', v_a[4]));
    EXCEPTION WHEN OTHERS THEN
        v_r := NULL;
    END;
    v_out := CASE WHEN COALESCE((v_r->>'ok')::boolean, false) THEN 'finance.dialog.price_gap_applied_noprice'
                  WHEN v_r->>'code' IN ('already_resolved', 'not_found') THEN 'finance.dialog.price_gap_already'
                  ELSE 'finance.dialog.price_gap_failed' END;
    RETURN jsonb_build_object('ok', v_out = 'finance.dialog.price_gap_applied_noprice', 'edit', jsonb_build_object('keep_text', true, 'append',
            core.fn_ui_text(v_out, v_lang, jsonb_build_object('name', v_name, 'symbol', v_r->>'feed_symbol'))))
        || CASE v_out WHEN 'finance.dialog.price_gap_applied_noprice' THEN '{}'::jsonb
                      WHEN 'finance.dialog.price_gap_already' THEN '{"reason": "already_resolved"}'::jsonb ELSE '{"reason": "not_saved"}'::jsonb END;
EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'bad_data', 'toast', core.fn_ui_text('core.orch.toast_action_unavailable', v_lang));
END;
$$;
