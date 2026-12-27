-- tests/db/finance/test_fn_owner_tap.sql
-- Wer darf einen Owner-Knopf druecken, und in welcher Sprache antwortet der Bot; nie RAISE.
BEGIN;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'tap', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__tap_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7701,'as_of','2026-10-23'),
    jsonb_build_object('person_id','__tap_p__','first_name','Petra','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',7702,'as_of','2026-10-23')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
DO $$
DECLARE r jsonb; v_chat text;
BEGIN
  r := finance.fn_owner_tap('7701');
  IF r IS DISTINCT FROM jsonb_build_object('lang', agent.fn_person_lang('__tap_o__')->>'lang') THEN RAISE EXCEPTION 'FAIL [Owner]: %', r; END IF;

  FOREACH v_chat IN ARRAY ARRAY['7702', '7799', 'x', '', NULL] LOOP
    r := finance.fn_owner_tap(v_chat);
    IF r->'refusal' IS DISTINCT FROM jsonb_build_object('ok', false, 'reason', 'not_allowed', 'toast', core.fn_ui_text('core.toast.owner_only', r->>'lang'))
       OR COALESCE(r #>> '{refusal,toast}', '') = '' THEN RAISE EXCEPTION 'FAIL [fremder Absender %]: %', v_chat, r; END IF;
  END LOOP;
END $$;
ROLLBACK;
