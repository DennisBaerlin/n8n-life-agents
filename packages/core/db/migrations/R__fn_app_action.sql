-- ============================================================
-- core.fn_app_action(p_chat, p_person_id, p_action) (WRITE ueber die Registry) — Ein-Tipp-Aktion der Mini-App
--   Aufruf nur aus core.fn_app_screen, nachdem dort initData (engeres Alter app.action_max_age_s), Person und Schalter
--   geprueft sind; p_chat/p_person_id kommen allein aus der Verifikation, nie aus dem Body. Dann: Aktion
--   „<prefix>:…“ (sonst malformed), core.fn_app_can_act (Prefix app_allowed und Rolle; sonst not_allowed, ohne den
--   Handler zu rufen), danach derselbe Weg wie ein Chat-Knopf: core.fn_dispatch_callback (Member-Gate) -> Registry-
--   Handler. Idempotent wie der Knopf (der letzte Tipp gilt), darum kein Idempotenz-Schluessel.
--   Nur der Toast des Handlers geht zurueck; owner_notice/choice_card/message verwirft der App-Weg.
--   Nie RAISE (Notnetz -> core.fn_app_refusal('error')).
--   RUECKGABE: {ok, toast} (toast = Text in der Sprache des Tippenden; ok:false = Handler-Ablehnung) |
--              core.fn_app_refusal(malformed | not_allowed | unavailable = Ablehnung ohne Toast | error = ok ohne Toast)
--   Tests: tests/db/finance/test_fn_app_action.sql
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
    IF jsonb_typeof(v_res->'toast') = 'string' THEN
        RETURN jsonb_build_object('ok', COALESCE(v_res->>'ok' = 'true', false), 'toast', v_res->>'toast');
    END IF;
    RETURN core.fn_app_refusal(CASE WHEN (v_res->>'ok') = 'true' THEN 'error' ELSE 'unavailable' END, p_chat);
EXCEPTION WHEN OTHERS THEN
    RETURN core.fn_app_refusal('error', p_chat);
END;
$$;

REVOKE ALL ON FUNCTION core.fn_app_action(text, text, text) FROM public;
