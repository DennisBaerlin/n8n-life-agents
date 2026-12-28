-- ============================================================
-- fn_prompt_answer_price_symbol (ANSWER-FN der Frage-Art price_symbol, WRITE) -- Tipp auf den gefundenen Kurs
--   Gerufen von core.fn_answer_chat_prompt (Prefix q). Nur Owner.
--     use   -> finance.fn_apply_price_symbol mit den Werten der Frage (prueft, ob die Luecke noch besteht), dann run: agent.finance.sub_search_price
--              holt den Kurs sofort und nennt ihn.
--     later -> nichts geaendert; die Morgen-Nachricht nennt die Luecke wieder (finance.fn_price_gap_morning).
--   Eingabe p: {prompt (Zeile agent.chat_prompts), key, chat_id, lang}.
--   Rueckgabe {ok:true, append, then:'none', run?} | {ok:false, reason, toast}; reasons not_allowed, unknown_option, gone (inzwischen gibt es
--   einen Kurs, eine andere Quelle oder die Position nicht mehr; die Frage schliesst selbst), set_failed.
--   INVOKER unter der Host-Cred des Dispatchers. Tests: tests/db/finance/test_fn_price_gap_morning.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_prompt_answer_price_symbol(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_pl   jsonb := COALESCE(p->'prompt'->'payload', '{}'::jsonb);
    v_lang text  := COALESCE(p->>'lang', 'de');
    v_name jsonb := jsonb_build_object('name', COALESCE((SELECT h.name FROM finance.depot_holdings h WHERE h.id = (v_pl->>'holding_id')::int), '-'));
    v_res  jsonb;
BEGIN
    IF core.fn_chat_person(p->>'chat_id')->>'role' IS DISTINCT FROM 'owner' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'not_allowed', 'toast', core.fn_ui_text('core.toast.owner_only', v_lang));
    END IF;
    IF p->>'key' = 'later' THEN
        RETURN jsonb_build_object('ok', true, 'then', 'none', 'append', core.fn_ui_text('finance.dialog.price_gap_later', v_lang, v_name));
    ELSIF p->>'key' IS DISTINCT FROM 'use' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'unknown_option', 'toast', core.fn_ui_text('core.toast.prompt_outdated', v_lang));
    END IF;
    v_res := finance.fn_apply_price_symbol(v_pl);
    IF (v_res->>'ok')::boolean THEN
        RETURN jsonb_build_object('ok', true, 'then', 'none', 'append', core.fn_ui_text('finance.price_search.use_done', v_lang),
            'run', jsonb_build_object('service', 'finance:search_price', 'args', jsonb_build_object('holding_id', v_pl->>'holding_id', 'step', 'applied')));
    ELSIF v_res->>'code' IN ('already_resolved', 'not_found') THEN
        UPDATE agent.chat_prompts SET status = 'superseded', decided_at = clock_timestamp() WHERE id = (p->'prompt'->>'id')::bigint AND status IN ('open', 'queued');
        RETURN jsonb_build_object('ok', false, 'reason', 'gone', 'toast', core.fn_ui_text('finance.price_search.toast_gone', v_lang));
    END IF;
    RETURN jsonb_build_object('ok', false, 'reason', 'set_failed', 'toast', core.fn_ui_text('core.toast.prompt_save_failed', v_lang));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_prompt_answer_price_symbol(jsonb) FROM public;
