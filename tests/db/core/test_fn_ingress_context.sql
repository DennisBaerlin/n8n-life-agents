-- tests/db/core/test_fn_ingress_context.sql
-- agent.fn_ingress_context: was der Eingang des Dienstes provisioning/kern über eine Nachricht wissen muss, in einem Aufruf.
-- Invarianten:
--   * Absender nur aus der Kennung; unbekannt ist eine gültige Antwort in der Sprache des Owners, nie ein Fehler
--   * Dank, Stil, Tageszeit und offene Einrichtung kommen aus ihren eigenen Funktionen; run_at ist die Uhr der Datenbank
--   * vor dem ersten Verbinden gibt es keinen Owner-Chat
-- BEGIN...ROLLBACK -> kein Residual-State.
BEGIN;

CREATE FUNCTION pg_temp.family(p_chat bigint) RETURNS void LANGUAGE sql AS $$
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family', 'run fixture', NULL, 'lazy', E'## fam', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id', 'run_owner', 'first_name', 'Erika', 'last_name', 'Muster', 'role', 'owner', 'birth_date', '1980-01-01', 'telegram_user_id', p_chat, 'language', 'de', 'as_of', '2026-06-11'),
    jsonb_build_object('person_id', 'run_partner', 'first_name', 'Pia', 'last_name', 'Muster', 'role', 'partner', 'birth_date', '1982-01-01', 'telegram_user_id', 900502, 'language', 'en', 'persona', 'butler', 'as_of', '2026-06-11')))))
  ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata, content = excluded.content $$;

DO $$
DECLARE
  r jsonb; v_before timestamptz;
  v_owner CONSTANT jsonb := '{"chat_id":"900501","person_id":"run_owner","lang":"de"}';
BEGIN
  PERFORM pg_temp.family(900501);
  DELETE FROM agent.guide_onboarding_state;
  v_before := clock_timestamp();
  r := agent.fn_ingress_context('{"telegram_user_id":900502,"text":"Danke!"}');
  IF r->'sender' IS DISTINCT FROM '{"found":true,"person_id":"run_partner","full_name":"Pia Muster","first_name":"Pia","role":"partner","persona":"butler","chat_id":"900502","lang":"en"}'::jsonb
     OR r->'owner' IS DISTINCT FROM v_owner OR r->>'smalltalk' IS DISTINCT FROM 'thanks' OR r->>'daypart' IS DISTINCT FROM core.fn_daypart()
     OR r->>'user_style' IS DISTINCT FROM 'neutral' OR r->'onboarding_in_progress' IS DISTINCT FROM 'false'::jsonb THEN RAISE EXCEPTION 'FAIL Mitglied [%]', r; END IF;
  IF (r->>'run_at')::timestamptz NOT BETWEEN v_before AND clock_timestamp() THEN RAISE EXCEPTION 'FAIL run_at [% ab %]', r->>'run_at', v_before; END IF;

  INSERT INTO agent.guide_onboarding_state (section_key, ord, label) VALUES ('household', 1, 'Haushalt');
  r := agent.fn_ingress_context('{"telegram_user_id":"900599"}');
  IF r->'sender' IS DISTINCT FROM '{"found":false,"person_id":null,"full_name":"","first_name":"","role":null,"persona":"neutral","chat_id":"900599","lang":"de"}'::jsonb
     OR r->'owner' IS DISTINCT FROM v_owner OR r->'smalltalk' IS DISTINCT FROM 'null'::jsonb OR r->'onboarding_in_progress' IS DISTINCT FROM 'true'::jsonb THEN RAISE EXCEPTION 'FAIL Fremder [%]', r; END IF;

  PERFORM pg_temp.family(NULL);
  r := agent.fn_ingress_context('{"telegram_user_id":900501,"text":"/start abc"}');
  IF (r->'sender'->>'found')::boolean OR r->'owner' IS DISTINCT FROM v_owner || '{"chat_id":""}'::jsonb THEN RAISE EXCEPTION 'FAIL vor dem Verbinden [%]', r; END IF;
  RAISE NOTICE 'PASS fn_ingress_context [Mitglied, Fremder, vor dem Verbinden]';
END $$;

ROLLBACK;
