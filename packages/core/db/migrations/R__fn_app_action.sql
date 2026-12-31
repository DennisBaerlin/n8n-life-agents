-- ============================================================
-- core.fn_app_action(p_chat, p_person_id, p_action) (WRITE ueber die Registry) — Ein-Tipp-Aktion der Mini-App
--   Aufruf nur aus core.fn_app_screen, nachdem dort initData (engeres Alter app.action_max_age_s), Person und Schalter
--   geprueft sind; p_chat/p_person_id kommen allein aus der Verifikation, nie aus dem Body. Dann: Aktion
--   „<prefix>:…“ (sonst malformed), core.fn_app_can_act (Prefix app_allowed und Rolle; sonst not_allowed, ohne den
--   Handler zu rufen), danach derselbe Weg wie ein Chat-Knopf: core.fn_dispatch_callback (Member-Gate) -> Registry-
--   Handler. Idempotent wie der Knopf (der letzte Tipp gilt), darum kein Idempotenz-Schluessel.
--   Nur der Toast des Handlers geht zurueck; owner_notice/choice_card/message verwirft der App-Weg.
--   Ausnahme Prefix open (core.fn_handle_open_cb): Der Tipp holt eine wartende Sache in den eigenen Chat. Senden kann nur der Dienst,
--   darum steht in send, was er (src/app.ts) verschickt, bevor er antwortet: {kind:'prompt', chat_id} (die eben zurueckgeholte
--   Frage) oder {kind:'message', messages:[…]} (Form ReadyMessage, provisioning/kern/src/types.ts), dazu failed_toast fuer einen gescheiterten Versand. send geht
--   nie an die Seite. close:true = die Seite schliesst sich, der Chat dahinter zeigt die Sache.
--   Nie RAISE (Notnetz -> core.fn_app_refusal('error')).
--   RUECKGABE: {ok, toast, close?, send?} (toast = Text in der Sprache des Tippenden; ok:false = Handler-Ablehnung) |
--              core.fn_app_refusal(malformed | not_allowed | unavailable = Ablehnung ohne Toast | error = ok ohne Toast)
--   Tests: tests/db/finance/test_fn_app_action.sql, tests/db/core/test_fn_open_items.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_app_action(p_chat text, p_person_id text, p_action text)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog
AS $$
DECLARE
    v_prefix text := substring(COALESCE(p_action, '') FROM '^([a-z][a-z0-9_]*):');
    v_res    jsonb;
BEGIN
    IF v_prefix IS NULL THEN
        RETURN core.fn_app_refusal('malformed', p_chat);
    END IF;
    IF NOT core.fn_app_can_act(p_person_id, v_prefix) THEN
        RETURN core.fn_app_refusal('not_allowed', p_chat);
    END IF;
    v_res := core.fn_dispatch_callback(jsonb_build_object('data', p_action, 'chat_id', p_chat, 'chat_type', 'private'));
    IF v_prefix = 'open' AND (v_res->>'ok') = 'true' THEN
        RETURN jsonb_strip_nulls(jsonb_build_object('ok', true, 'toast', core.fn_ui_text('core.open.toast_coming', agent.fn_person_lang(p_person_id)->>'lang'), 'close', true, 'send',
            CASE WHEN v_res->>'then' = 'next' THEN jsonb_build_object('kind', 'prompt', 'chat_id', p_chat)
                 WHEN v_res ? 'reply' THEN jsonb_build_object('kind', 'message',
                      'messages', (SELECT jsonb_agg(m.e || jsonb_build_object('chat_id', p_chat) ORDER BY m.o)
                                     FROM jsonb_array_elements(CASE jsonb_typeof(v_res->'reply') WHEN 'array' THEN v_res->'reply' ELSE jsonb_build_array(v_res->'reply') END) WITH ORDINALITY m(e, o))) END
            || jsonb_build_object('failed_toast', core.fn_ui_text('core.open.toast_failed', agent.fn_person_lang(p_person_id)->>'lang'))));
    END IF;
    IF jsonb_typeof(v_res->'toast') = 'string' THEN
        RETURN jsonb_build_object('ok', COALESCE(v_res->>'ok' = 'true', false), 'toast', v_res->>'toast');
    END IF;
    RETURN core.fn_app_refusal(CASE WHEN (v_res->>'ok') = 'true' THEN 'error' ELSE 'unavailable' END, p_chat);
EXCEPTION WHEN OTHERS THEN
    RETURN core.fn_app_refusal('error', p_chat);
END;
$$;

REVOKE ALL ON FUNCTION core.fn_app_action(text, text, text) FROM public;
