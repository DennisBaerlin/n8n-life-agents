-- ============================================================
-- fn_owner_tap (HELPER) -- Prueft fuer die fn_handle_*_cb der Finanzen, ob der Owner den Knopf gedrueckt hat
--   p_chat = Chat des Tippenden als Text, auch leer oder keine Zahl. Rueckgabe {lang} beim Owner, sonst
--   {lang, refusal: {ok:false, reason:'not_allowed', toast}}; refusal ist die fertige Antwort des Handlers. lang = Sprache des Tippenden.
--   Tests: tests/db/finance/test_fn_owner_tap.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_owner_tap(p_chat text)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_s    jsonb;
    v_lang text;
BEGIN
    IF core.fn_chat_id_numeric(COALESCE(p_chat, '')) THEN v_s := agent.fn_resolve_sender(p_chat::bigint); END IF;
    v_lang := agent.fn_person_lang(v_s->>'person_id')->>'lang';
    IF v_s->>'role' = 'owner' THEN RETURN jsonb_build_object('lang', v_lang); END IF;
    RETURN jsonb_build_object('lang', v_lang, 'refusal', jsonb_build_object(
        'ok', false, 'reason', 'not_allowed', 'toast', core.fn_ui_text('core.toast.owner_only', v_lang)));
END;
$$;
