-- ============================================================
-- core.fn_handle_open_cb(p) (CALLBACK HANDLER) — Registry-Handler des Prefix 'open': eine wartende Sache in den Chat holen
--   open:<key> aus der Chat-Liste (core.fn_open_items_message) und aus der App (core.fn_app_action, app_allowed): Die Liste wird neu
--   gelesen; ein Eintrag mit prompt_id kommt als genau diese Frage samt Antwort-Knoepfen neu (core.fn_chat_prompt_recall_id, then
--   'next'), jeder andere als Nachricht (reply). open:more:<n> zeigt die naechsten Eintraege.
--   Bucht nie etwas und nennt nur, was auf die tippende Person selbst wartet; darum fuer Mitglieder und aus der App erlaubt.
--   p: {data, chat_id (from.id), chat_type (Pflicht private)}.
--   RUECKGABE: {ok:true, toast, then:'next'} | {ok:true, toast, reply:{text, buttons, parts?}} |
--     {ok:true, reason:'soon', toast} (eben erst getippt, die Frage ist unterwegs) |
--     {ok:false, reason: not_private_chat | gone (erledigt oder abgeschaltet) | failed (eine Quelle war nicht lesbar), toast}.
--   Nie RAISE (Dispatcher-Vertrag). INVOKER (Host-Cred des Dispatchers), search_path gepinnt.
--   Tests: tests/db/core/test_fn_open_items.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_handle_open_cb(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_key  text := substring(COALESCE(p->>'data', '') FROM '^open:(.+)$');
    v_chat text := COALESCE(p->>'chat_id', '');
    v_pid  text := core.fn_chat_person(v_chat)->>'person_id';
    v_lang text := agent.fn_person_lang(v_pid)->>'lang';
    v_all  jsonb;
    v_item jsonb;
    v_how  text;
BEGIN
    IF COALESCE(p->>'chat_type', '') <> 'private' OR v_pid IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'not_private_chat', 'toast', core.fn_ui_text('core.list.unavailable', v_lang));
    END IF;
    IF v_key ~ '^more:[0-9]{1,3}$' THEN
        RETURN jsonb_build_object('ok', true, 'toast', core.fn_ui_text('core.open.toast_coming', v_lang),
            'reply', core.fn_open_items_message(v_chat, split_part(v_key, ':', 2)::int) - 'chat_id');
    END IF;
    v_all := core.fn_open_items(v_pid, v_key);
    SELECT e INTO v_item FROM jsonb_array_elements(v_all->'items') e WHERE e->>'key' = v_key;
    IF v_item IS NULL THEN
        RETURN CASE WHEN (v_all->>'failed')::boolean
            THEN jsonb_build_object('ok', false, 'reason', 'failed', 'toast', core.fn_ui_text('core.open.toast_failed', v_lang))
            ELSE jsonb_build_object('ok', false, 'reason', 'gone', 'toast', core.fn_ui_text('core.open.toast_gone', v_lang)) END;
    END IF;
    IF v_item ? 'prompt_id' THEN
        v_how := core.fn_chat_prompt_recall_id((v_item->>'prompt_id')::bigint);
        IF v_how = 'due' THEN
            RETURN jsonb_build_object('ok', true, 'then', 'next', 'toast', core.fn_ui_text('core.open.toast_coming', v_lang));
        ELSIF v_how = 'soon' THEN
            RETURN jsonb_build_object('ok', true, 'reason', 'soon', 'toast', core.fn_ui_text('core.open.toast_coming', v_lang));
        END IF;
        RETURN jsonb_build_object('ok', false, 'reason', 'gone', 'toast', core.fn_ui_text('core.open.toast_gone', v_lang));
    END IF;
    IF COALESCE(v_item->'reply'->>'text', '') = '' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'failed', 'toast', core.fn_ui_text('core.open.toast_failed', v_lang));
    END IF;
    RETURN jsonb_build_object('ok', true, 'toast', core.fn_ui_text('core.open.toast_coming', v_lang), 'reply', v_item->'reply');
EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'failed', 'toast', core.fn_ui_text('core.open.toast_failed', v_lang));
END;
$$;
REVOKE ALL ON FUNCTION core.fn_handle_open_cb(jsonb) FROM public;
