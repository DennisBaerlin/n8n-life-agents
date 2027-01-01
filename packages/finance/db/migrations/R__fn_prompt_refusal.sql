-- ============================================================
-- fn_prompt_refusal (READ, STABLE) -- Ablehnung einer ANSWER-FN: nichts geschrieben, kurzer Hinweis am Knopf
--   Form nach dem Vertrag der answer_fns (core.fn_answer_chat_prompt): {ok:false, reason, toast}. reason ist der feste Code,
--   toast der Text zum Schluessel p_toast_key in der Sprache des Tippenden. Ob die Frage dabei schliesst, entscheidet der Aufrufer.
--   Tests: tests/db/finance/test_fn_prompt_refusal.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_prompt_refusal(p_reason text, p_toast_key text, p_lang text)
RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT jsonb_build_object('ok', false, 'reason', p_reason, 'toast', core.fn_ui_text(p_toast_key, p_lang));
$$;
REVOKE ALL ON FUNCTION finance.fn_prompt_refusal(text, text, text) FROM public;
