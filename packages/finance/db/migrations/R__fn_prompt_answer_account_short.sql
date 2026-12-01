-- ============================================================
-- finance.fn_prompt_answer_account_short(p) — answer_fn der Art account_short (Konto knapp als Bild-Frage) (READ)
--   Die Frage hat keine Antwort-Optionen: Als Text zeigen uebernimmt core.fn_answer_chat_prompt, die Knoepfe Was kann ich tun?
--   (plan:ask) und Abschalten (cron_off) laufen ueber ihre eigenen Wege. Jeder andere Schluessel -> {ok:false, reason:'unknown_option'}.
--   Tests: tests/db/finance/test_fn_advisor_alert_prompt.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_prompt_answer_account_short(p jsonb)
RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT jsonb_build_object('ok', false, 'reason', 'unknown_option');
$$;
REVOKE ALL ON FUNCTION finance.fn_prompt_answer_account_short(jsonb) FROM public;
