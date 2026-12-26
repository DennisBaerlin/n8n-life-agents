-- ============================================================
-- agent.fn_ingress_context(p) (READ-ONLY) — was der Eingang über eine Nachricht wissen muss, in einem Aufruf
--   Eingabe p: {telegram_user_id (from.id, nie aus dem Text), text?}. Rückgabe {ok:true,
--     sender:{found, person_id, full_name, first_name, role, persona, chat_id, lang}, owner:{chat_id, person_id, lang},
--     smalltalk (core.fn_smalltalk_kind oder null), user_style (agent.fn_chat_style), daypart (core.fn_daypart), run_at, onboarding_in_progress}.
--   Unbekannter Absender: found false, Namen leer, Sprache des Owners. Owner noch nicht verbunden: owner.chat_id leer.
--   run_at ist die Uhr der Datenbank: Sticker, Reaktion und fällige Karte vergleichen damit, nie mit der Uhr von Telegram.
--   Tests: tests/db/core/test_fn_ingress_context.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_ingress_context(p jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_uid   bigint := (p->>'telegram_user_id')::bigint;
    v_who   jsonb := agent.fn_resolve_sender(v_uid);
    v_owner text := agent.fn_owner_person_id();
BEGIN
    RETURN jsonb_build_object('ok', true,
        'sender', jsonb_build_object('found', v_who->'found', 'person_id', v_who->'person_id', 'full_name', COALESCE(v_who->>'full_name', ''),
            'first_name', COALESCE(v_who->>'first_name', ''), 'role', v_who->'role', 'persona', COALESCE(v_who->>'persona', 'neutral'),
            'chat_id', v_uid::text, 'lang', agent.fn_person_lang(v_who->>'person_id')->'lang'),
        'owner', jsonb_build_object('chat_id', COALESCE(agent.fn_person_chat_id(v_owner)::text, ''), 'person_id', COALESCE(v_owner, ''),
            'lang', agent.fn_person_lang(v_owner)->'lang'),
        'smalltalk', core.fn_smalltalk_kind(p->>'text'), 'user_style', agent.fn_chat_style(v_uid), 'daypart', core.fn_daypart(),
        'run_at', clock_timestamp(),
        'onboarding_in_progress', EXISTS (SELECT 1 FROM agent.guide_onboarding_state WHERE status = 'unknown'));
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_ingress_context(jsonb) FROM public;
