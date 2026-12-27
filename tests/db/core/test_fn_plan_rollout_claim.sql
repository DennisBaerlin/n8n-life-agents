-- tests/db/core/test_fn_plan_rollout_claim.sql
-- core.fn_plan_rollout_claim: Sperren vor dem Schritt (Chat-Form, Schalter, Karte, Entwurf), Zeitbudget; lagging; Handoff-Mark.
BEGIN;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'x', NULL, 'lazy', 'f', jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
  jsonb_build_object('person_id', 'erika', 'first_name', 'Erika', 'last_name', 'M', 'role', 'owner', 'birth_date', '1980-05-20', 'telegram_user_id', 111, 'language', 'de'),
  jsonb_build_object('person_id', 'lena', 'first_name', 'Lena', 'last_name', 'B', 'role', 'partner', 'birth_date', '1985-06-21', 'telegram_user_id', 222)))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.advisors (domain, package, plan_context, review_fn, plan_step, advisor_agent) VALUES ('__rollc__', 'core', '__rollc___planning', 'core.fn_x', TRUE, 'agent.rollc_advisor');
INSERT INTO core.config (package, category, key, value) VALUES ('core', 'advisor', 'plan_sync_required', 'true'), ('core', 'cron_enable', 'plan_rollout', 'true')
ON CONFLICT (category, key) DO UPDATE SET package = excluded.package, value = excluded.value;
INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled) VALUES ('plan_rollout', 'core', 'household', TRUE)
ON CONFLICT (cron_key) DO UPDATE SET package = excluded.package;

INSERT INTO core.package_registry (package, version, status) VALUES ('core', '0.1.0', 'active') ON CONFLICT (package) DO UPDATE SET status = 'active';

DO $$
DECLARE
  v JSONB;
  v_t0 TIMESTAMPTZ;
BEGIN
  -- Bestandsplaene anderer Tests stoeren nicht: nur diese Domain ist aktiv
  UPDATE agent.advisor_plans SET status = 'superseded' WHERE status = 'active';
  DELETE FROM agent.advisor_plans WHERE status = 'draft';
  INSERT INTO agent.advisor_plans (domain, plan_name, status, version) VALUES ('__rollc__', 'p', 'active', 1);

  v := core.fn_plan_rollout_claim('{"chat_id":"abc"}');
  IF jsonb_array_length(v->'messages') <> 0 THEN RAISE EXCEPTION 'FAIL nicht numerisch %', v; END IF;
  v := core.fn_plan_rollout_claim('{"chat_id":"222"}');
  IF jsonb_array_length(v->'messages') <> 0 THEN RAISE EXCEPTION 'FAIL Mitglied %', v; END IF;

  UPDATE core.config SET value = 'false' WHERE category = 'cron_enable' AND key = 'plan_rollout';
  v := core.fn_plan_rollout_claim('{"chat_id":"111"}');
  IF jsonb_array_length(v->'messages') <> 0 THEN RAISE EXCEPTION 'FAIL Schalter %', v; END IF;
  UPDATE core.config SET value = 'true' WHERE category = 'cron_enable' AND key = 'plan_rollout';

  INSERT INTO agent.hitl_pending (chat_id, execution_id, expires_at) VALUES (111, 'e1', now() + interval '5 minutes');
  v := core.fn_plan_rollout_claim('{"chat_id":"111"}');
  IF jsonb_array_length(v->'messages') <> 0 THEN RAISE EXCEPTION 'FAIL Karte offen %', v; END IF;
  UPDATE agent.hitl_pending SET released_at = now() WHERE execution_id = 'e1';

  INSERT INTO agent.advisor_plans (domain, plan_name, status, version) VALUES ('__andere__', 'q', 'draft', 1);
  v := core.fn_plan_rollout_claim('{"chat_id":"111"}');
  IF jsonb_array_length(v->'messages') <> 0 THEN RAISE EXCEPTION 'FAIL Entwurf %', v; END IF;
  DELETE FROM agent.advisor_plans WHERE domain = '__andere__';

  -- Nachzuegler ohne Platz: nichts, Merker frei (der Normalfall darunter meldet noch); ohne budget-Flag gilt kein Budget, mit ihm keine Frage nach dem Agenten
  DELETE FROM core.proactive_budget; DELETE FROM core.proactive_deferred;
  PERFORM core.fn_proactive_claim('erika', 'x1', 'normal'); PERFORM core.fn_proactive_claim('erika', 'x2', 'normal');
  v := core.fn_plan_rollout_claim('{"chat_id":"111","budget":"true"}');
  IF jsonb_array_length(v->'messages') <> 0 THEN RAISE EXCEPTION 'FAIL Budget voll %', v; END IF;
  IF NOT EXISTS (SELECT 1 FROM core.proactive_deferred WHERE person_id = 'erika' AND slot = 'plan_rollout') THEN RAISE EXCEPTION 'FAIL Budget Altern'; END IF;

  -- Unter einer Antwort nur, wenn sie zum Plan gehoert: anderer Agent, keiner, oder ein Lauf, der am Plan nichts tat -> nichts
  ALTER TABLE agent.advisor_plans DISABLE TRIGGER trg_advisor_plans_touch;
  UPDATE agent.advisor_plans SET updated_at = now() - interval '3 days' WHERE domain = '__rollc__';
  FOREACH v IN ARRAY ARRAY['{"chat_id":"111"}', '{"chat_id":"111","agent":"agent.other"}', '{"chat_id":"111","agent":"","run_started_at":""}', '{"chat_id":"111","run_started_at":"kein Datum"}']::jsonb[]
                     || jsonb_build_object('chat_id', '111', 'agent', 'agent.other', 'run_started_at', now() - interval '1 minute') LOOP
    IF jsonb_array_length(core.fn_plan_rollout_claim(v)->'messages') <> 0 THEN RAISE EXCEPTION 'FAIL fremde Antwort %', v; END IF;
  END LOOP;
  -- Der Buchhalter hat in diesem Lauf eine aeltere Aufgabe des Plans zurueckgestellt -> der naechste Schritt gehoert zu seiner Antwort
  INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, kind, text, created_at, updated_at)
  VALUES ('__rollc__', 'core', 'erika', 's', 'other', 'aelter', now() - interval '3 days', now() - interval '3 days');
  IF jsonb_array_length(core.fn_plan_rollout_claim(jsonb_build_object('chat_id', '111', 'agent', 'agent.other', 'run_started_at', now() - interval '1 minute'))->'messages') <> 0 THEN
    RAISE EXCEPTION 'FAIL unberuehrte Aufgabe zaehlt als Eintragen'; END IF;
  UPDATE agent.handoff_tasks SET status = 'deferred', blocked_code = 'end_date_future' WHERE domain = '__rollc__';
  v := core.fn_plan_rollout_claim(jsonb_build_object('chat_id', '111', 'agent', 'agent.other', 'run_started_at', now() - interval '1 minute'));
  IF jsonb_array_length(v->'messages') <> 1 THEN RAISE EXCEPTION 'FAIL Eintragen im selben Lauf %', v; END IF;
  DELETE FROM agent.handoff_tasks WHERE domain = '__rollc__';
  DELETE FROM core.notification_state WHERE source = 'plan_rollout';
  ALTER TABLE agent.advisor_plans ENABLE TRIGGER trg_advisor_plans_touch;

  v_t0 := clock_timestamp();
  v := core.fn_plan_rollout_claim('{"chat_id":"111","agent":"agent.rollc_advisor"}');
  IF clock_timestamp() - v_t0 > interval '200 milliseconds' THEN RAISE EXCEPTION 'FAIL Zeitbudget'; END IF;
  IF jsonb_array_length(v->'messages') <> 1 OR v->'messages'->0->>'chat_id' <> '111' OR v->>'domain' <> '__rollc__' THEN RAISE EXCEPTION 'FAIL Normalfall %', v; END IF;

  -- lagging nennt den Owner-Chat, ohne aktiven Plan nicht
  v := core.fn_plan_rollout_lagging();
  IF NOT (v->'chats') @> '[111]'::jsonb THEN RAISE EXCEPTION 'FAIL lagging %', v; END IF;
  UPDATE agent.advisor_plans SET status = 'superseded' WHERE domain = '__rollc__';
  v := core.fn_plan_rollout_lagging();
  IF (v->'chats') @> '[111]'::jsonb THEN RAISE EXCEPTION 'FAIL lagging ohne Plan %', v; END IF;

  -- Abfolge fertig (durchgesehen, Schluss festgeschrieben, nichts offen): kein Nachzuegler. Ein zurueckgestellter Eintrag
  -- oder erledigter Altbestand ohne Provenienz macht den Haushalt wieder zum Kandidaten (Korrektur- und Pruef-Schritt
  -- haengen nur am taeglichen Lauf); gestrichen mit Grund nicht.
  UPDATE agent.advisor_plans SET status = 'active', synced_at = now() WHERE domain = '__rollc__';
  INSERT INTO core.notification_state (source, key, state, last_fired_at, expires_at)
  VALUES ('plan_rollout', '__rollc__:household:1:5', 'fired', now(), NULL)
  ON CONFLICT (source, key) DO UPDATE SET state = 'fired', expires_at = NULL;
  DELETE FROM agent.handoff_tasks WHERE domain = '__rollc__';
  v := core.fn_plan_rollout_lagging();
  IF (v->'chats') @> '[111]'::jsonb THEN RAISE EXCEPTION 'FAIL lagging fertige Abfolge %', v; END IF;
  INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, kind, text, status, closed_at, close_reason)
  VALUES ('__rollc__', 'core', 'erika', 's', 'other', 'gestrichen', 'cancelled', now(), 'dropped');
  v := core.fn_plan_rollout_lagging();
  IF (v->'chats') @> '[111]'::jsonb THEN RAISE EXCEPTION 'FAIL lagging nur gestrichen %', v; END IF;
  -- wie vereinbart eingetragen (mit Soll): kein Kandidat, sonst bliebe jeder fertige Haushalt fuer immer in der Vorauswahl
  INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, kind, text, status, claimed_at, closed_at, close_reason, wanted, entered_refs)
  VALUES ('__rollc__', 'core', 'erika', 's', 'other', 'eingetragen', 'done', now(), now(), 'entered', '{"tool":"x","input":{}}', '[{"type":"x","id":1}]');
  v := core.fn_plan_rollout_lagging();
  IF (v->'chats') @> '[111]'::jsonb THEN RAISE EXCEPTION 'FAIL lagging nur eingetragen %', v; END IF;
  INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, kind, text, status, blocked_code)
  VALUES ('__rollc__', 'core', 'erika', 's', 'other', 'zurueckgestellt', 'deferred', 'end_date_future');
  v := core.fn_plan_rollout_lagging();
  IF NOT (v->'chats') @> '[111]'::jsonb THEN RAISE EXCEPTION 'FAIL lagging nur zurueckgestellt %', v; END IF;
  DELETE FROM agent.handoff_tasks WHERE domain = '__rollc__' AND status = 'deferred';
  INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, kind, text, status, claimed_at, closed_at)
  VALUES ('__rollc__', 'core', 'erika', 's', 'other', 'erledigter Altbestand', 'done', now(), now());
  v := core.fn_plan_rollout_lagging();
  IF NOT (v->'chats') @> '[111]'::jsonb THEN RAISE EXCEPTION 'FAIL lagging Altbestand %', v; END IF;
END $$;
ROLLBACK;
