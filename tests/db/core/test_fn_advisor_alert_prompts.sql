-- tests/db/core/test_fn_advisor_alert_prompts.sql
-- core.fn_advisor_alert_prompts: ein Punkt des Waechters als offene Frage statt Zeile der Sammel-Meldung.
--   * erster Punkt mit Bild-Frage der Paket-fn (core.advisors.alert_prompt_fn) wird abgetrennt, weitere bleiben Zeilen;
--   * Erstlauf, offene oder wartende Frage im Chat, busy (fn_queue_package_prompt ok:false) -> nichts abgetrennt;
--   * per-user-Punkt (person_name) bleibt Zeile; Paket-fn NULL oder Fehler -> Zeile;
--   * kein zweiter Tages-Platz: core.proactive_budget bleibt unberuehrt.
-- Werte erfunden. BEGIN..ROLLBACK -> kein Residual-State.
BEGIN;

CREATE FUNCTION core.fn_t_alert_prompt(p_alert jsonb, p_chat text) RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
    IF p_alert->>'metric_key' LIKE 'boom:%' THEN RAISE EXCEPTION 'kaputt'; END IF;
    -- unbekannte Art -> Anlegen wirft (FK auf core.prompt_kinds) statt ok:false
    IF p_alert->>'metric_key' LIKE 'badkind:%' THEN RETURN jsonb_build_object('kind', 'kein_kind', 'card', '{}'::jsonb, 'options', '[]'::jsonb); END IF;
    IF p_alert->>'metric_key' NOT LIKE 'acct:%' THEN RETURN NULL; END IF;
    RETURN jsonb_build_object('kind', 't_alertkind',
        'card', jsonb_build_object('lines', jsonb_build_array(jsonb_build_object('kind', 'warning', 'text', 'Konto knapp'))),
        'options', '[]'::jsonb, 'payload', jsonb_build_object('metric_key', p_alert->>'metric_key'));
END $$;

DO $$
DECLARE
  r jsonb;
  v_alerts jsonb := jsonb_build_array(
      jsonb_build_object('domain', 'tdom', 'metric_key', 'goal:1', 'msg', jsonb_build_array(jsonb_build_object('kind', 'tpl', 'value', 'x.goal'))),
      jsonb_build_object('domain', 'tdom', 'metric_key', 'acct:7', 'msg', jsonb_build_array(jsonb_build_object('kind', 'tpl', 'value', 'x.acct')),
                         '_latched', jsonb_build_array(jsonb_build_object('source', 'advisor:tdom', 'key', 'acct:7'))),
      jsonb_build_object('domain', 'tdom', 'metric_key', 'acct:8', 'msg', '[]'::jsonb));
  v_budget bigint;
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family','t',NULL,'lazy','f', jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','erika','first_name','Erika','last_name','M','role','owner','birth_date','1980-05-20','telegram_user_id',111,'language','de')))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;
  INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply)
  VALUES ('t_alertkind', 'core.fn_prompt_answer_hint', 'core', 'supersede') ON CONFLICT (kind) DO NOTHING;
  INSERT INTO core.advisors (domain, plan_context, review_fn, advisor_agent, package, alert_prompt_fn)
  VALUES ('tdom', 'tdom_planning', 'core.fn_t_review', 'agent.tdom_advisor', 'core', 'core.fn_t_alert_prompt')
  ON CONFLICT (domain) DO UPDATE SET alert_prompt_fn = EXCLUDED.alert_prompt_fn;
  DELETE FROM agent.chat_prompts;
  v_budget := (SELECT count(*) FROM core.proactive_budget);

  -- 1) erster passender Punkt (acct:7) wird Frage, acct:8 und goal:1 bleiben Zeilen; Frage gehoert dem Berater-Agenten
  r := core.fn_advisor_alert_prompts(v_alerts, false);
  IF jsonb_array_length(r->'prompts') <> 1 OR r->'prompts'->0->>'chat_id' <> '111'
     OR jsonb_array_length(r->'alerts') <> 2 OR (r->'alerts')::text LIKE '%acct:7%' OR (r->'alerts')::text NOT LIKE '%acct:8%'
     OR r->'prompts'->0->'note_msg'->0->>'value' <> 'x.acct'
     OR (SELECT agent FROM agent.chat_prompts WHERE id = (r->'prompts'->0->>'prompt_id')::bigint) <> 'agent.tdom_advisor'
     OR (SELECT status FROM agent.chat_prompts WHERE id = (r->'prompts'->0->>'prompt_id')::bigint) <> 'queued' THEN
    RAISE EXCEPTION 'FAIL [1 abtrennen]: %', r; END IF;
  IF (SELECT count(*) FROM core.proactive_budget) <> v_budget THEN RAISE EXCEPTION 'FAIL [1 kein zweiter Tages-Platz]'; END IF;

  -- 2) wartende Frage im Chat -> nichts abgetrennt, keine neue Zeile
  r := core.fn_advisor_alert_prompts(v_alerts, false);
  IF jsonb_array_length(r->'prompts') <> 0 OR jsonb_array_length(r->'alerts') <> 3 OR (SELECT count(*) FROM agent.chat_prompts) <> 1 THEN
    RAISE EXCEPTION 'FAIL [2 wartende Frage]: %', r; END IF;
  -- 3) offene Frage im Chat -> ebenso
  UPDATE agent.chat_prompts SET status = 'open';
  r := core.fn_advisor_alert_prompts(v_alerts, false);
  IF jsonb_array_length(r->'prompts') <> 0 OR jsonb_array_length(r->'alerts') <> 3 THEN RAISE EXCEPTION 'FAIL [3 offene Frage]: %', r; END IF;

  -- 3b) eine Paket-Frage, deren Senden nie bestaetigt wurde, geht zuerst hinaus; alle Punkte bleiben Zeilen
  UPDATE core.prompt_kinds SET package = 'finance' WHERE kind = 't_alertkind';
  UPDATE agent.chat_prompts SET created_at = now() - interval '1 day';
  r := core.fn_advisor_alert_prompts(v_alerts, false);
  IF (r->'prompts'->0->>'prompt_id')::bigint IS DISTINCT FROM (SELECT id FROM agent.chat_prompts) OR jsonb_array_length(r->'alerts') <> 3 THEN
    RAISE EXCEPTION 'FAIL [3b nachholen]: %', r; END IF;
  -- eine Meldung mit eigenem Zeitplan (ohne metric_key) holt der Waechter nicht nach, auch wenn sie demselben Berater gehoert
  UPDATE agent.chat_prompts SET payload = payload - 'metric_key';
  r := core.fn_advisor_alert_prompts('[]'::jsonb, false);
  IF jsonb_array_length(r->'prompts') <> 0 THEN RAISE EXCEPTION 'FAIL [3c fremder Zeitplan]: %', r; END IF;
  UPDATE core.prompt_kinds SET package = 'core' WHERE kind = 't_alertkind';
  DELETE FROM agent.chat_prompts;

  -- 4) Erstlauf -> nichts abgetrennt
  r := core.fn_advisor_alert_prompts(v_alerts, true);
  IF jsonb_array_length(r->'prompts') <> 0 OR jsonb_array_length(r->'alerts') <> 3 THEN RAISE EXCEPTION 'FAIL [4 Erstlauf]: %', r; END IF;

  -- 5) per-user-Punkt (person_name) und Paket-fn-Fehler bleiben Zeilen; der Lauf bricht nicht ab
  r := core.fn_advisor_alert_prompts(jsonb_build_array(
         jsonb_build_object('domain', 'tdom', 'metric_key', 'boom:1', 'msg', '[]'::jsonb),
         jsonb_build_object('domain', 'tdom', 'metric_key', 'acct:9', 'person_name', 'Erika', 'msg', '[]'::jsonb)), false);
  IF jsonb_array_length(r->'prompts') <> 0 OR jsonb_array_length(r->'alerts') <> 2 THEN RAISE EXCEPTION 'FAIL [5 Zeile bleibt]: %', r; END IF;

  -- 5b) Fehler beim Anlegen -> Punkt bleibt Zeile, der Lauf bricht nicht ab
  r := core.fn_advisor_alert_prompts(jsonb_build_array(jsonb_build_object('domain', 'tdom', 'metric_key', 'badkind:1', 'msg', '[]'::jsonb)), false);
  IF jsonb_array_length(r->'prompts') <> 0 OR jsonb_array_length(r->'alerts') <> 1 THEN RAISE EXCEPTION 'FAIL [5b Anlegen wirft]: %', r; END IF;

  -- 6) Domaene ohne Paket-fn -> alle Punkte bleiben Zeilen
  UPDATE core.advisors SET alert_prompt_fn = NULL WHERE domain = 'tdom';
  r := core.fn_advisor_alert_prompts(v_alerts, false);
  IF jsonb_array_length(r->'prompts') <> 0 OR jsonb_array_length(r->'alerts') <> 3 THEN RAISE EXCEPTION 'FAIL [6 ohne Paket-fn]: %', r; END IF;
  RAISE NOTICE 'PASS [fn_advisor_alert_prompts: abtrennen, offene/wartende Frage, Erstlauf, per-user, Fehler, ohne Paket-fn, ein Tages-Platz]';
END $$;

ROLLBACK;
