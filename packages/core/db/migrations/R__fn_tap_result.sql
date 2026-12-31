-- ============================================================
-- core.fn_tap_result(p) (WRITE) -- was nach einem Lauf, den ein Knopf gestartet hat, in den Chat geht (provisioning/kern/src/tapped.ts)
--   Ein Knopf-Handler darf run {service, args} zurueckgeben (core.fn_handle_open_cb, core.fn_answer_chat_prompt); der Dienst antwortet mit
--   {ok:true, prompt_id} (bereitgelegte Frage dieses Chats) oder {ok:true, lines [tpl]}. Alles andere wird die feste Zeile core.open.run_failed:
--   wer getippt hat, bekommt immer eine Antwort.
--   Gibt die Reservierung 'tap_run' frei, damit derselbe Knopf wieder starten kann.
--   p: {chat_id, tap? (Schluessel des Knopfs), result}. RUECKGABE: {question:true} | {question:false, messages:[{chat_id, text, buttons:[]}]}.
--   INVOKER unter der Host-Rolle. Tests: tests/db/core/test_fn_tap_result.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_tap_result(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_chat text  := COALESCE(p->>'chat_id', '');
    v_lang text  := agent.fn_person_lang(core.fn_chat_person(v_chat)->>'person_id')->>'lang';
    v_res  jsonb := COALESCE(p->'result', '{}'::jsonb);
    v_text text;
    v_id   bigint;
BEGIN
    IF COALESCE(p->>'tap', '') <> '' THEN
        PERFORM core.fn_notify_resolve('tap_run', v_chat || ':' || (p->>'tap'));
    END IF;
    BEGIN
        IF (v_res->>'ok')::boolean AND v_res ? 'prompt_id' THEN
            SELECT c.id INTO v_id FROM agent.chat_prompts c WHERE c.id = (v_res->>'prompt_id')::bigint AND c.chat_id = v_chat;
            IF v_id IS NOT NULL AND core.fn_chat_prompt_recall_id(v_id) IS NOT NULL THEN
                RETURN '{"question": true}'::jsonb;
            END IF;
        ELSIF (v_res->>'ok')::boolean THEN
            SELECT string_agg(core.fn_ui_render_values(l, v_lang) #>> '{}', E'\n\n' ORDER BY o) INTO v_text
              FROM jsonb_array_elements(v_res->'lines') WITH ORDINALITY x(l, o);
        END IF;
    EXCEPTION WHEN OTHERS THEN
        v_text := NULL;
    END;
    RETURN jsonb_build_object('question', false, 'messages', jsonb_build_array(jsonb_build_object('chat_id', v_chat,
        'text', COALESCE(NULLIF(v_text, ''), core.fn_ui_text('core.open.run_failed', v_lang)), 'buttons', '[]'::jsonb)));
END;
$$;
REVOKE ALL ON FUNCTION core.fn_tap_result(jsonb) FROM public;
