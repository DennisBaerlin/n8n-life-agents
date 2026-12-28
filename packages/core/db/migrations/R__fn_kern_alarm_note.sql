-- ============================================================
-- core.fn_kern_alarm_note(p) — Meldung an den Owner, wenn n8n den Dienst provisioning/kern nicht erreicht
--   Eingabe p: {code (z. B. kern_unreachable, unknown_agent), chat_id (Chat der Anfrage; test_*: keine Meldung)}.
--   Rückgabe {ok:true, messages:[{chat_id, text, buttons:[]}]} für core.sub_send_messages; leer, wenn derselbe Code in den letzten
--   runtime.alarm_repeat_s Sekunden schon gemeldet wurde (core.fn_should_notify) oder der Owner keinen Chat hat. Ein code, der kein Code ist, heißt unknown.
--   Aufbau wie src/error_notify.ts des Dienstes, in Owner-Sprache; Uhrzeit in der Sitzungs-Zeitzone.
--   Seiteneffekt: core.notification_state (source kern). Tests: tests/db/core/test_fn_kern_alarm_note.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_kern_alarm_note(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_code  text := CASE WHEN p->>'code' ~ '^[a-z][a-z0-9_]{1,63}$' THEN p->>'code' ELSE 'unknown' END;
    v_owner text := agent.fn_owner_person_id();
    v_chat  bigint := agent.fn_person_chat_id(v_owner);
    v_lang  text := agent.fn_person_lang(v_owner)->>'lang';
BEGIN
    IF p->>'chat_id' LIKE 'test\_%' OR v_chat IS NULL
       OR NOT core.fn_should_notify('kern', v_code, make_interval(secs => core.fn_config_require('core', 'runtime', 'alarm_repeat_s')::int)) THEN
        RETURN jsonb_build_object('ok', true, 'messages', '[]'::jsonb);
    END IF;
    RETURN jsonb_build_object('ok', true, 'messages', jsonb_build_array(jsonb_build_object(
        'chat_id', v_chat::text, 'buttons', '[]'::jsonb,
        'text', concat_ws(E'\n',
            '⚠️ ' || core.fn_ui_text('core.error.title', v_lang), '',
            core.fn_ui_text('core.error.workflow', v_lang) || ': kern',
            core.fn_ui_text('core.error.error', v_lang) || ': ' || v_code,
            core.fn_ui_text('core.error.time', v_lang) || ': ' || core.fn_fmt_date(now()::date, v_lang) || ' ' || to_char(now(), 'HH24:MI')))));
END;
$$;

REVOKE ALL ON FUNCTION core.fn_kern_alarm_note(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION core.fn_kern_alarm_note(jsonb) FROM context_ro;
    END IF;
END $$;
