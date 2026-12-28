-- ============================================================
-- core.fn_handle_open_cb(p) (CALLBACK HANDLER) — Registry-Handler des Prefix 'open': eine wartende Sache in den Chat holen
--   open:<key> aus der Chat-Liste (core.fn_open_items_message) und aus der App (core.fn_app_action, app_allowed): Die Liste wird neu
--   gelesen; ein Eintrag mit prompt_id kommt als genau diese Frage samt Antwort-Knoepfen neu (core.fn_chat_prompt_recall_id, then
--   'next'), jeder andere als Nachricht (reply). open:more:<n>:<kurzzeichen> zeigt die naechsten Eintraege, hat sich die Liste davor
--   geaendert, die ganze (core.fn_open_items_seen). edit.append verweist auf /open, solange noch anderes wartet.
--   open:m:<key> und open:m:more:<tag>:<nr> stehen an der Morgen-Nachricht (core.fn_morning_claim): dieselbe Sache bzw. die naechsten
--     dieses Tages; edit.mode 'keep' laesst Text und Knoepfe dort stehen, denn dies ist ihr einziger Platz fuer Neuigkeiten.
--   Traegt der Eintrag run {service, args}, startet der Tipp diesen Dienst im Hintergrund (Orchestrator, core.sub_run_tapped); reply sagt es an.
--   Traegt er rollout, sendet der Orchestrator danach den naechsten Schritt dieses Plans (Run plan rollout, core.sub_plan_rollout_next).
--   Bucht nie etwas und nennt nur, was auf die tippende Person selbst wartet; darum fuer Mitglieder und aus der App erlaubt.
--   p: {data, chat_id (from.id), chat_type (Pflicht private)}.
--   RUECKGABE: {ok:true, edit, then:'next'} | {ok:true, edit, reply:{text, buttons, parts?} oder ein Array davon, run? {service, args, tap}} |
--     {ok:true, edit, rollout:true, domain} |
--     {ok:true, reason:'soon', toast, edit} (eben erst getippt, die Frage ist unterwegs) |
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
    v_done jsonb;
    v_mor  boolean := false;
BEGIN
    IF COALESCE(p->>'chat_type', '') <> 'private' OR v_pid IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'not_private_chat', 'toast', core.fn_ui_text('core.list.unavailable', v_lang));
    END IF;
    IF v_key ~ '^more:[0-9]{1,3}(:[0-9a-f]{8})?$' THEN
        RETURN jsonb_build_object('ok', true, 'edit', jsonb_build_object('append', core.fn_ui_text('core.open.more_done', v_lang) || E'\n' || core.fn_ui_text('core.open.rest', v_lang)),
            'reply', core.fn_open_items_message(v_chat, split_part(v_key, ':', 2)::int, NULLIF(split_part(v_key, ':', 3), '')) - 'chat_id');
    END IF;
    IF v_key ~ '^m:more:[0-9]{8}:[0-9]{1,3}$' THEN
        v_all := core.fn_morning_more(v_pid, split_part(v_key, ':', 3), split_part(v_key, ':', 4)::int);
        RETURN CASE WHEN v_all IS NULL THEN jsonb_build_object('ok', false, 'reason', 'gone', 'toast', core.fn_ui_text('core.open.toast_gone', v_lang))
                    ELSE jsonb_build_object('ok', true, 'edit', '{"mode": "keep"}'::jsonb, 'reply', v_all) END;
    ELSIF v_key LIKE 'm:%' THEN
        v_mor := true;
        v_key := substr(v_key, 3);
    END IF;
    v_all := core.fn_open_items(v_pid, v_key, CASE WHEN v_mor THEN ARRAY[v_key] END);
    SELECT e INTO v_item FROM jsonb_array_elements(v_all->'items') e WHERE e->>'key' = v_key;
    IF v_item IS NULL THEN
        RETURN CASE WHEN (v_all->>'failed')::boolean
            THEN jsonb_build_object('ok', false, 'reason', 'failed', 'toast', core.fn_ui_text('core.open.toast_failed', v_lang))
            ELSE jsonb_build_object('ok', false, 'reason', 'gone', 'toast', core.fn_ui_text('core.open.toast_gone', v_lang)) END;
    END IF;
    -- die Zeile unter der Liste: Vergangenheitsform des Knopfs; warten noch andere, der Weg zurueck (ihre Knoepfe sind jetzt weg)
    v_done := CASE WHEN v_mor THEN '{"mode": "keep"}'::jsonb ELSE jsonb_build_object('append', (core.fn_ui_render_values(jsonb_set(v_item->'button', '{value}', to_jsonb((v_item->'button'->>'value') || '_done')), v_lang) #>> '{}')
        || CASE WHEN jsonb_array_length(v_all->'items') > 1 THEN E'\n' || core.fn_ui_text('core.open.rest', v_lang) ELSE '' END) END;
    IF v_item ? 'prompt_id' THEN
        v_how := core.fn_chat_prompt_recall_id((v_item->>'prompt_id')::bigint);
        IF v_how = 'due' THEN
            RETURN jsonb_build_object('ok', true, 'then', 'next', 'edit', v_done);
        ELSIF v_how = 'soon' THEN
            RETURN jsonb_build_object('ok', true, 'reason', 'soon', 'toast', core.fn_ui_text('core.open.toast_coming', v_lang), 'edit', v_done);
        END IF;
        RETURN jsonb_build_object('ok', false, 'reason', 'gone', 'toast', core.fn_ui_text('core.open.toast_gone', v_lang));
    END IF;
    IF v_item ? 'rollout' THEN
        RETURN jsonb_build_object('ok', true, 'edit', v_done, 'rollout', true, 'domain', v_item->'rollout'->>'domain');
    END IF;
    IF COALESCE(v_item->'reply'->>'text', v_item->'reply'->0->>'text', '') = '' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'failed', 'toast', core.fn_ui_text('core.open.toast_failed', v_lang));
    END IF;
    -- run startet einen Dienst (core.sub_run_tapped), dessen Antwort spaeter kommt; bis dahin zaehlt ein zweiter Tipp nicht
    IF v_item ? 'run' AND NOT core.fn_morning_reserve('tap_run', v_chat || ':' || v_key) THEN
        RETURN jsonb_build_object('ok', true, 'reason', 'soon', 'toast', core.fn_ui_text('core.open.toast_coming', v_lang), 'edit', v_done);
    END IF;
    -- eine gezeigte Uebergabe-Liste schickt die Abfolge nach dem Plan nicht noch einmal; vor dem Senden gemerkt, denn scheitert es,
    -- steht sie weiter unter „Was ist offen?“
    IF v_item ? 'overview' THEN
        PERFORM core.fn_handoff_overview_mark((v_item->'overview') || jsonb_build_object('chat_id', v_chat));
    END IF;
    RETURN jsonb_build_object('ok', true, 'edit', v_done, 'reply', v_item->'reply')
        || CASE WHEN v_item ? 'run' THEN jsonb_build_object('run', (v_item->'run') || jsonb_build_object('tap', v_key)) ELSE '{}'::jsonb END;
EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'failed', 'toast', core.fn_ui_text('core.open.toast_failed', v_lang));
END;
$$;
REVOKE ALL ON FUNCTION core.fn_handle_open_cb(jsonb) FROM public;
