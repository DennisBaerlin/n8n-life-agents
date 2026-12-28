-- tests/db/core/test_fn_tap_result.sql
-- Antwort auf einen Lauf, den ein Knopf gestartet hat: core.fn_tap_result. Wer getippt hat, bekommt immer eine Antwort; danach darf derselbe
-- Knopf wieder starten. Den ganzen Weg vom Knopf aus prueft tests/db/finance/test_fn_price_gap_morning.sql.
BEGIN;
DELETE FROM core.notification_state WHERE source = 'tap_run';
INSERT INTO agent.persons (person_id, full_name, role) VALUES ('__tr_o__', 'Olli Muster', 'owner') ON CONFLICT (person_id) DO NOTHING;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'tr', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__tr_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7991,'language','de','as_of','2026-01-01')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.config (package, category, key, value) VALUES ('core', 'general', 'morning_retry_minutes', '30') ON CONFLICT (category, key) DO UPDATE SET value = excluded.value;
INSERT INTO core.ui_languages (code, name, locale, date_pattern, ord) VALUES ('de', 'Deutsch', 'de-DE', 'DD.MM.YYYY', 1) ON CONFLICT (code) DO NOTHING;
INSERT INTO core.ui_texts (key, lang, text, package) VALUES ('core.open.run_failed', 'de', 'hat nicht geklappt', 'core'), ('core.zz_a', 'de', 'erste {x}', 'core'), ('core.zz_b', 'de', 'zweite', 'core')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
CREATE FUNCTION pg_temp.say(p_res jsonb, p_want text, p_what text) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE r jsonb := core.fn_tap_result(jsonb_build_object('chat_id', '7991', 'tap', 'zz:1', 'result', p_res));
BEGIN
  IF (r->>'question')::boolean OR jsonb_array_length(r->'messages') <> 1 OR r->'messages'->0->>'text' IS DISTINCT FROM p_want OR r->'messages'->0->>'chat_id' <> '7991' THEN
    RAISE EXCEPTION 'FAIL %: %', p_what, r; END IF;
END; $f$;
DO $$
BEGIN
  PERFORM pg_temp.say(jsonb_build_object('ok', true, 'lines', jsonb_build_array(core.fn_ui_tpl('core.zz_a', '{"x": "Zeile"}'), core.fn_ui_tpl('core.zz_b'))), E'erste Zeile\n\nzweite', '[1] Zeilen');
  PERFORM pg_temp.say('{"ok": false, "error": "kaputt"}', 'hat nicht geklappt', '[2] Fehler');
  PERFORM pg_temp.say(NULL, 'hat nicht geklappt', '[2] keine Antwort');
  PERFORM pg_temp.say('{"ok": true, "lines": []}', 'hat nicht geklappt', '[2] leere Antwort');
  PERFORM pg_temp.say('{"ok": true, "lines": "x"}', 'hat nicht geklappt', '[2] falsche Form');
  PERFORM pg_temp.say('{"ok": true, "prompt_id": 987654321}', 'hat nicht geklappt', '[2] unbekannte Frage');
  PERFORM pg_temp.say('{"ok": true, "prompt_id": "abc"}', 'hat nicht geklappt', '[2] kaputte Frage');
  -- [3] die Reservierung faellt mit der Antwort, die eines anderen Knopfs bleibt
  IF NOT core.fn_morning_reserve('tap_run', '7991:zz:1') OR NOT core.fn_morning_reserve('tap_run', '7991:zz:2') OR core.fn_morning_reserve('tap_run', '7991:zz:1') THEN RAISE EXCEPTION 'FAIL [3 Vorzustand]'; END IF;
  PERFORM pg_temp.say('{"ok": false}', 'hat nicht geklappt', '[3] Antwort');
  IF NOT core.fn_morning_reserve('tap_run', '7991:zz:1') THEN RAISE EXCEPTION 'FAIL [3 nicht freigegeben]'; END IF;
  IF core.fn_morning_reserve('tap_run', '7991:zz:2') THEN RAISE EXCEPTION 'FAIL [3 fremder Knopf freigegeben]'; END IF;
  RAISE NOTICE 'PASS test_fn_tap_result';
END $$;
ROLLBACK;
