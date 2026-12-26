-- tests/db/core/test_fn_kern_alarm_note.sql
-- core.fn_kern_alarm_note: n8n erreicht den Dienst provisioning/kern nicht -> eine Meldung an den Owner, je Code höchstens einmal im eingestellten Abstand.
-- Test-Chat und fehlender Owner bleiben still und verbrauchen die Meldung nicht; ein fremder Code kommt nie in die Nachricht.
-- BEGIN...ROLLBACK -> kein Residual-State.
BEGIN;

INSERT INTO core.ui_texts (key, lang, text, package) VALUES
  ('core.error.title', 'de', 'Titel', 'core'), ('core.error.workflow', 'de', 'Ablauf', 'core'), ('core.error.error', 'de', 'Fehler', 'core'), ('core.error.time', 'de', 'Zeit', 'core')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
INSERT INTO core.config (package, category, key, value) VALUES ('core', 'runtime', 'alarm_repeat_s', '600') ON CONFLICT (category, key) DO UPDATE SET value = excluded.value;

DO $$
DECLARE
  r jsonb;
  v_family jsonb := '{"managed_by":"agent","facts":{"persons":[{"person_id":"kan_owner","first_name":"Erika","last_name":"Muster","role":"owner","birth_date":"1980-01-01","telegram_user_id":900501,"language":"de","as_of":"2026-06-11"}]}}';
  v_none CONSTANT jsonb := '{"ok":true,"messages":[]}';
  v_ask  CONSTANT jsonb := '{"code":"kern_unreachable","chat_id":"900502"}';
BEGIN
  DELETE FROM core.notification_state WHERE source = 'kern';
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family', 'alarm fixture', NULL, 'lazy', E'## fam', v_family #- '{facts,persons,0,telegram_user_id}')
  ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata, content = excluded.content;
  IF core.fn_kern_alarm_note(v_ask) IS DISTINCT FROM v_none THEN RAISE EXCEPTION 'FAIL alarm [Owner ohne Chat]'; END IF;
  UPDATE agent.core_contexts SET metadata = v_family WHERE name = 'family';
  IF core.fn_kern_alarm_note(v_ask || '{"chat_id":"test_e2e"}') IS DISTINCT FROM v_none THEN RAISE EXCEPTION 'FAIL alarm [Test-Chat]'; END IF;

  r := core.fn_kern_alarm_note(v_ask);
  IF r IS DISTINCT FROM jsonb_build_object('ok', true, 'messages', jsonb_build_array(jsonb_build_object('chat_id', '900501', 'buttons', '[]'::jsonb,
       'text', format(E'⚠️ Titel\n\nAblauf: kern\nFehler: kern_unreachable\nZeit: %s %s', core.fn_fmt_date(now()::date, 'de'), to_char(now(), 'HH24:MI'))))) THEN
    RAISE EXCEPTION 'FAIL alarm [erste Meldung: %]', r; END IF;
  IF core.fn_kern_alarm_note(v_ask) IS DISTINCT FROM v_none THEN RAISE EXCEPTION 'FAIL alarm [zweite in 10 Minuten]'; END IF;
  IF (SELECT expires_at FROM core.notification_state WHERE source = 'kern' AND key = 'kern_unreachable') IS DISTINCT FROM now() + interval '10 minutes' THEN RAISE EXCEPTION 'FAIL alarm [Frist]'; END IF;
  UPDATE core.notification_state SET expires_at = now() WHERE source = 'kern';
  UPDATE core.config SET value = '1200' WHERE category = 'runtime' AND key = 'alarm_repeat_s';
  IF jsonb_array_length(core.fn_kern_alarm_note(v_ask)->'messages') <> 1 THEN RAISE EXCEPTION 'FAIL alarm [nach der Frist]'; END IF;
  IF (SELECT expires_at FROM core.notification_state WHERE source = 'kern' AND key = 'kern_unreachable') IS DISTINCT FROM now() + interval '20 minutes' THEN RAISE EXCEPTION 'FAIL alarm [Frist aus der Einstellung]'; END IF;

  r := core.fn_kern_alarm_note('{"code":"<b>Text</b> von fremd"}');
  IF r->'messages'->0->>'text' NOT LIKE E'%\nFehler: unknown\n%' THEN RAISE EXCEPTION 'FAIL alarm [fremder Code: %]', r; END IF;
  IF core.fn_kern_alarm_note('{}') IS DISTINCT FROM v_none THEN RAISE EXCEPTION 'FAIL alarm [ohne Code gilt als unknown]'; END IF;
  RAISE NOTICE 'PASS alarm [Text, Abstand je Code aus der Einstellung, Test-Chat, Owner ohne Chat, fremder Code]';
END $$;

ROLLBACK;
