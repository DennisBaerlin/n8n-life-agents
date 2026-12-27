-- ============================================================
-- finance.fn_prompt_answer_account_short(p) — answer_fn der Arten account_short und plan_point (ohne Optionen) (READ)
--   Eingabe p (Vertrag core.prompt_kinds.answer_fn): key (Option), prompt (die Frage samt payload.account_id), lang.
--   key everyday (Knopf Alltagsausgaben aendern oder eintragen; append = <label_key>_done) -> continue beim Buchhalter mit demselben Satz wie der Verweis der Uebersicht
--   (finance.app.accounts.ask_everyday): er nennt, was heute gilt, und fragt, wie es weitergeht. Lösungen zeigen (plan:ask) und Abschalten
--   (cron_off) laufen ueber ihre eigenen Wege. Konto weg oder jeder andere Schluessel -> {ok:false, reason:'unknown_option'}.
--   Tests: tests/db/finance/test_fn_account_short_due.sql, tests/db/finance/test_fn_advisor_alert_prompt.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_prompt_answer_account_short(p jsonb)
RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT COALESCE((SELECT jsonb_build_object('ok', true, 'then', 'continue',
               'append', core.fn_ui_text((SELECT o->>'label_key' FROM jsonb_array_elements(p->'prompt'->'options') o WHERE o->>'key' = 'everyday') || '_done', p->>'lang'),
               'continue', jsonb_build_object('agent', 'agent.finance', 'as', 'message',
                   'text', core.fn_ui_text('finance.app.accounts.ask_everyday', p->>'lang', jsonb_build_object('account', finance.fn_account_label_of(a.id, NULL)))))
          FROM finance.accounts a WHERE p->>'key' = 'everyday' AND a.id = (p->'prompt'->'payload'->>'account_id')::int),
        jsonb_build_object('ok', false, 'reason', 'unknown_option'));
$$;
REVOKE ALL ON FUNCTION finance.fn_prompt_answer_account_short(jsonb) FROM public;
