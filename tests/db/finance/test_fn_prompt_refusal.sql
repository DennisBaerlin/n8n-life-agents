-- tests/db/finance/test_fn_prompt_refusal.sql
-- finance.fn_prompt_refusal: Ablehnung einer Antwort-fn in der Form {ok:false, reason, toast}, toast in der Sprache des Tippenden. Werte erfunden.
BEGIN;
INSERT INTO core.ui_texts (key, lang, text, package) VALUES ('finance.zz_refusal.toast', 'de', 'Geht nicht mehr', 'finance'), ('finance.zz_refusal.toast', 'en', 'No longer possible', 'finance')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
DO $$
BEGIN
  IF finance.fn_prompt_refusal('gone', 'finance.zz_refusal.toast', 'de') IS DISTINCT FROM '{"ok": false, "reason": "gone", "toast": "Geht nicht mehr"}'::jsonb
     OR finance.fn_prompt_refusal('answered', 'finance.zz_refusal.toast', 'en') IS DISTINCT FROM '{"ok": false, "reason": "answered", "toast": "No longer possible"}'::jsonb THEN
    RAISE EXCEPTION 'FAIL [Form, Sprache]: %', finance.fn_prompt_refusal('gone', 'finance.zz_refusal.toast', 'de'); END IF;
  IF has_function_privilege('public', 'finance.fn_prompt_refusal(text, text, text)', 'EXECUTE') THEN RAISE EXCEPTION 'FAIL [Rechte]'; END IF;
  RAISE NOTICE 'PASS fn_prompt_refusal';
END $$;
ROLLBACK;
