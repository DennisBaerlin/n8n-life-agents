-- tests/db/core/test_fn_expire_n8n_cards.sql
-- agent.fn_expire_n8n_cards: beim Umzug laufen die offenen n8n-Karten ab. Karten des Dienstes kern, erledigte und Info-Karten bleiben.
-- Eine Meldung je Chat mit einer Karte ohne Wahl; danach gibt keine n8n-Karte mehr etwas frei; der zweite Aufruf ändert nichts.
-- BEGIN...ROLLBACK -> kein Residual-State.
BEGIN;

INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'card fixture', NULL, 'lazy', E'## fam', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
  jsonb_build_object('person_id', 'exp_owner', 'first_name', 'Erika', 'last_name', 'Muster', 'role', 'owner', 'birth_date', '1980-01-01', 'telegram_user_id', 900501, 'language', 'de', 'as_of', '2026-06-11'),
  jsonb_build_object('person_id', 'exp_partner', 'first_name', 'Pia', 'last_name', 'Muster', 'role', 'partner', 'birth_date', '1982-01-01', 'telegram_user_id', 900502, 'language', 'en', 'as_of', '2026-06-11')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata, content = excluded.content;
INSERT INTO core.ui_texts (key, lang, text, package) VALUES ('core.hitl.tap_expired', 'de', 'de abgelaufen', 'core'), ('core.hitl.tap_expired', 'en', 'en expired', 'core')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;

DO $$
DECLARE
  r jsonb; c record; v_before jsonb;
  v_seen CONSTANT text := 'SELECT jsonb_object_agg(execution_id, to_jsonb(h)) FROM agent.hitl_cards h WHERE execution_id IN (''kern-r-1'', ''n8n-shut'', ''n8n-info'')';
BEGIN
  DELETE FROM agent.hitl_cards;
  DELETE FROM agent.hitl_pending;
  FOR c IN SELECT * FROM (VALUES ('n8n-1', '900502', 'owner', ''), ('n8n-2', '900502', 'self', ''), ('n8n-tapped', '900501', 'self', 'a'), ('n8n-test', 'test_e2e', 'owner', ''),
      ('n8n-shut', '900501', 'self', 'shut'), ('n8n-info', '900501', 'info', ''), ('kern-r-1', '900501', 'self', '')) t(exec, chat, stage, tap) LOOP
    r := agent.fn_open_hitl_card(jsonb_build_object('execution_id', c.exec, 'stage', c.stage, 'approver_uid', '900501', 'origin_chat_id', c.chat, 'card_chat_id', '900501', 'ttl_minutes', 10,
      'card_parts', '["Karte"]'::jsonb, 'choices', CASE c.stage WHEN 'info' THEN '["t"]'::jsonb ELSE '["a","d"]'::jsonb END)
      || CASE c.stage WHEN 'info' THEN '{}'::jsonb ELSE '{"resume_url":"http://127.0.0.1:1/wait"}'::jsonb END);
    IF c.tap = 'a' THEN PERFORM agent.fn_tap_hitl_card(jsonb_build_object('data', 'hitl:' || (r->>'token') || ':a', 'chat_id', '900501', 'chat_type', 'private')); END IF;
    IF c.tap = 'shut' THEN PERFORM agent.fn_close_hitl_card(jsonb_build_object('token', r->>'token')); END IF;
    IF c.exec IN ('n8n-1', 'n8n-tapped', 'kern-r-1') THEN PERFORM agent.fn_create_hitl_pending(jsonb_build_object('chat_id', c.chat, 'execution_id', c.exec, 'ttl_minutes', 16)); END IF;
  END LOOP;
  EXECUTE v_seen INTO v_before;

  r := agent.fn_expire_n8n_cards('{}');
  IF r IS DISTINCT FROM '{"ok":true,"expired":4,"released":2,"messages":[{"chat_id":"900502","text":"en expired"}]}'::jsonb THEN RAISE EXCEPTION 'FAIL expire [%]', r; END IF;
  IF (SELECT jsonb_object_agg(execution_id, status || cardinality(card_parts)) FROM agent.hitl_cards WHERE execution_id IN ('n8n-1', 'n8n-2', 'n8n-tapped', 'n8n-test'))
     IS DISTINCT FROM '{"n8n-1":"expired0","n8n-2":"expired0","n8n-tapped":"closed0","n8n-test":"expired0"}'::jsonb THEN RAISE EXCEPTION 'FAIL expire [Stand oder Inhalt der n8n-Karten]'; END IF;
  EXECUTE v_seen INTO r;
  IF r IS DISTINCT FROM v_before THEN RAISE EXCEPTION 'FAIL expire [Karte des Kerns, erledigte oder Info-Karte verändert: %]', r; END IF;
  IF (SELECT array_agg(execution_id) FROM agent.hitl_pending) IS DISTINCT FROM ARRAY['kern-r-1'] THEN RAISE EXCEPTION 'FAIL expire [Sperren]'; END IF;
  -- Der wartende n8n-Lauf wacht doch noch auf: Auch das vermerkte Ja speichert nichts mehr.
  IF agent.fn_close_hitl_card(jsonb_build_object('token', (SELECT token FROM agent.hitl_cards WHERE execution_id = 'n8n-tapped')))->>'outcome' IS DISTINCT FROM 'expired' THEN RAISE EXCEPTION 'FAIL expire [Karte gibt noch frei]'; END IF;
  r := agent.fn_expire_n8n_cards('{}');
  IF r IS DISTINCT FROM '{"ok":true,"expired":0,"released":0,"messages":[]}'::jsonb THEN RAISE EXCEPTION 'FAIL expire [zweiter Aufruf: %]', r; END IF;
  RAISE NOTICE 'PASS expire [nur n8n-Karten, eine Meldung je Chat, Sperren, wiederholt nichts]';
END $$;

ROLLBACK;
