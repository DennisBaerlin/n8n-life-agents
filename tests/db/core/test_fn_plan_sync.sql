-- tests/db/core/test_fn_plan_sync.sql
-- core.fn_plan_sync: Erinnerungen eines Plans in einer Transaktion abgleichen (Regel-Tabelle a bis h, retire, declined,
-- Ablehnungen als Daten, Rollback bei Teil-Write, effective-Datum, deadline aus Config, kein Versionswechsel).
BEGIN;
INSERT INTO core.config (package, category, key, value) VALUES ('core', 'advisor', 'reminder_deadline_warn_days', '7')
ON CONFLICT (category, key) DO UPDATE SET value = excluded.value;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'sync fixture', NULL, 'lazy', E'## fam', jsonb_build_object('managed_by','agent','protected', TRUE,
  'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','erika','first_name','Erika','last_name','Mustermann','role','owner','birth_date','1980-05-20','telegram_user_id',111,'as_of','2026-06-11'),
    jsonb_build_object('person_id','lena','first_name','Lena','last_name','Beispiel','role','partner','birth_date','1985-06-21','telegram_user_id',222,'as_of','2026-06-11')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;

DO $$
DECLARE
  d CONSTANT TEXT := '__test_sync__';
  v JSONB;
  v_plan INT;
  v_cnt INT;
  r agent.monitor_triggers%ROWTYPE;
  v_t1 DATE := core.fn_today() + 30;
  v_t2 DATE := core.fn_today() + 60;
BEGIN
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'reminders', '[]'));
  IF v->>'code' <> 'no_active_plan' THEN RAISE EXCEPTION 'FAIL no_active_plan %', v; END IF;

  INSERT INTO agent.advisor_plans (domain, plan_name, status, version) VALUES (d, 'p', 'active', 4) RETURNING id INTO v_plan;

  -- h: anlegen; deadline setzt warn aus Config, ein Modell-Wert wird ignoriert; kein Echo
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'reminders', jsonb_build_array(
    jsonb_build_object('label', 'Rente pruefen', 'remind_on', v_t1, 'action_note', 'n'),
    jsonb_build_object('label', 'Frist Bauspar', 'remind_on', v_t1, 'deadline', true, 'warn_days_before', 99))));
  IF (v->>'ok')::boolean IS NOT TRUE OR jsonb_array_length(v->'created') <> 2 OR (v->>'changes')::int <> 2 THEN RAISE EXCEPTION 'FAIL create %', v; END IF;
  IF (v->>'plan_id')::int <> v_plan OR v->>'synced_at' IS NULL THEN RAISE EXCEPTION 'FAIL handles %', v; END IF;
  IF jsonb_array_length(v->'card_lines') <> 2 THEN RAISE EXCEPTION 'FAIL card_lines %', v; END IF;
  IF (v->'created'->0->>'trigger_id') IS NULL OR (v->'created'->0->>'due_date')::date <> v_t1 THEN RAISE EXCEPTION 'FAIL created row %', v; END IF;
  SELECT * INTO r FROM agent.monitor_triggers WHERE domain = d AND label = 'Rente pruefen';
  IF r.due_date <> v_t1 OR r.warn_days_before <> 0 OR r.check_interval <> interval '1 day' OR r.acquisition_method <> 'none' THEN RAISE EXCEPTION 'FAIL row %', r; END IF;
  SELECT * INTO r FROM agent.monitor_triggers WHERE domain = d AND label = 'Frist Bauspar';
  IF r.warn_days_before <> 7 THEN RAISE EXCEPTION 'FAIL deadline warn %', r.warn_days_before; END IF;

  -- Sync aendert die Version nicht, stempelt synced_at
  IF (SELECT version FROM agent.advisor_plans WHERE id = v_plan) <> 4 OR (SELECT synced_at FROM agent.advisor_plans WHERE id = v_plan) IS NULL
    THEN RAISE EXCEPTION 'FAIL version/synced_at'; END IF;

  -- a: gleiches Datum entfaellt, auch Name anders geschrieben
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'reminders', jsonb_build_array(jsonb_build_object('label', ' rente PRUEFEN ', 'remind_on', v_t1))));
  IF v->'skipped'->0->>'reason' <> 'existing' OR (v->>'changes')::int <> 0 OR jsonb_array_length(v->'card_lines') <> 0 THEN RAISE EXCEPTION 'FAIL a %', v; END IF;

  -- a: fired mit vergangenem gleichem Datum entfaellt ohne invalid_date
  INSERT INTO agent.monitor_triggers (domain, label, trigger_type, due_date, check_interval, status, fired_at)
  VALUES (d, 'Alt gefeuert', 'date', core.fn_today() - 5, interval '1 day', 'fired', now());
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'reminders', jsonb_build_array(jsonb_build_object('label', 'Alt gefeuert', 'remind_on', core.fn_today() - 5))));
  IF v->'skipped'->0->>'reason' <> 'existing' THEN RAISE EXCEPTION 'FAIL a fired past %', v; END IF;

  -- b: anderes Datum verschiebt, fired wird scharf, deadline zieht warn mit
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'reminders', jsonb_build_array(jsonb_build_object('label', 'Alt gefeuert', 'remind_on', v_t2, 'deadline', true))));
  IF jsonb_array_length(v->'moved') <> 1 OR (v->>'changes')::int <> 1 THEN RAISE EXCEPTION 'FAIL b %', v; END IF;
  SELECT * INTO r FROM agent.monitor_triggers WHERE domain = d AND label = 'Alt gefeuert';
  IF r.status <> 'armed' OR r.due_date <> v_t2 OR r.fired_at IS NOT NULL OR r.warn_days_before <> 7 THEN RAISE EXCEPTION 'FAIL b row %', r; END IF;

  -- nur deadline geaendert zaehlt nicht als Aenderung
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'reminders', jsonb_build_array(jsonb_build_object('label', 'Alt gefeuert', 'remind_on', v_t2))));
  IF (v->>'changes')::int <> 0 THEN RAISE EXCEPTION 'FAIL deadline only %', v; END IF;

  -- c: vom Nutzer abgeschaltet entfaellt; c2: vom Plan weggeraeumt wird wieder scharf; Nutzer-Aenderung loescht Stempel
  PERFORM agent.fn_set_monitor_trigger(jsonb_build_object('label','Rente pruefen','domain',d,'status','disabled'));
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'reminders', jsonb_build_array(jsonb_build_object('label', 'Rente pruefen', 'remind_on', v_t2))));
  IF v->'skipped'->0->>'reason' <> 'disabled' THEN RAISE EXCEPTION 'FAIL c %', v; END IF;
  PERFORM agent.fn_set_monitor_trigger(jsonb_build_object('label','Rente pruefen','domain',d,'status','armed'));

  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'retire', jsonb_build_array(jsonb_build_object('label', 'Rente pruefen'))));
  IF jsonb_array_length(v->'retired') <> 1 OR (v->>'changes')::int <> 1 OR jsonb_array_length(v->'card_lines') <> 1 THEN RAISE EXCEPTION 'FAIL retire %', v; END IF;
  SELECT * INTO r FROM agent.monitor_triggers WHERE domain = d AND label = 'Rente pruefen';
  IF r.status <> 'disabled' OR r.retired_by_plan_at IS NULL THEN RAISE EXCEPTION 'FAIL retire row %', r; END IF;
  -- schon disabled: No-op
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'retire', jsonb_build_array(jsonb_build_object('label', 'Rente pruefen'))));
  IF (v->>'changes')::int <> 0 THEN RAISE EXCEPTION 'FAIL retire noop %', v; END IF;
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'reminders', jsonb_build_array(jsonb_build_object('label', 'Rente pruefen', 'remind_on', v_t2))));
  IF jsonb_array_length(v->'moved') <> 1 THEN RAISE EXCEPTION 'FAIL c2 %', v; END IF;
  SELECT * INTO r FROM agent.monitor_triggers WHERE domain = d AND label = 'Rente pruefen';
  IF r.status <> 'armed' OR r.due_date <> v_t2 OR r.retired_by_plan_at IS NOT NULL THEN RAISE EXCEPTION 'FAIL c2 row %', r; END IF;

  -- d: andere Art; e: general
  INSERT INTO agent.monitor_triggers (domain, label, trigger_type, acquisition_method, acquisition_spec, comparator, threshold_value, expected_unit, check_interval)
  VALUES (d, 'Andere Art', 'threshold', 'sql', '{"query":"SELECT 1"}', 'gte', 1, 'x', interval '1 day');
  INSERT INTO agent.monitor_triggers (domain, label, trigger_type, due_date, check_interval) VALUES ('general', 'Allgemein da', 'date', v_t1, interval '1 day');
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'reminders', jsonb_build_array(
    jsonb_build_object('label', 'Andere Art', 'remind_on', v_t1), jsonb_build_object('label', 'Allgemein da', 'remind_on', v_t1))));
  IF v->'skipped'->0->>'reason' <> 'other_type' OR v->'skipped'->1->>'reason' <> 'exists_general' THEN RAISE EXCEPTION 'FAIL d/e %', v; END IF;

  -- declined: neu zaehlt und steht auf der Karte, bekannt nicht; f entfaellt; g force legt an
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'declined', jsonb_build_array(jsonb_build_object('label', 'Nein danke', 'remind_on', v_t1))));
  IF (v->>'changes')::int <> 1 OR jsonb_array_length(v->'card_lines') <> 1 THEN RAISE EXCEPTION 'FAIL declined neu %', v; END IF;
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'declined', jsonb_build_array(jsonb_build_object('label', 'NEIN danke'))));
  IF (v->>'changes')::int <> 0 THEN RAISE EXCEPTION 'FAIL declined bekannt %', v; END IF;
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'reminders', jsonb_build_array(jsonb_build_object('label', 'Nein danke', 'remind_on', v_t1))));
  IF v->'skipped'->0->>'reason' <> 'declined' THEN RAISE EXCEPTION 'FAIL f %', v; END IF;
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'reminders', jsonb_build_array(jsonb_build_object('label', 'Nein danke', 'remind_on', v_t1, 'force', true))));
  IF jsonb_array_length(v->'created') <> 1 OR EXISTS (SELECT 1 FROM agent.plan_reminder_declines WHERE domain = d) THEN RAISE EXCEPTION 'FAIL g %', v; END IF;

  -- retire: Schutz und Unbekanntes
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'retire', jsonb_build_array(jsonb_build_object('label', 'Gibt es nicht'))));
  IF v->>'code' <> 'retire_unknown' THEN RAISE EXCEPTION 'FAIL retire_unknown %', v; END IF;
  INSERT INTO agent.monitor_triggers (domain, label, trigger_type, due_date, check_interval, origin) VALUES (d, 'Kern', 'date', v_t1, interval '1 day', 'core');
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'retire', jsonb_build_array(jsonb_build_object('label', 'Kern'))));
  IF v->>'code' <> 'retire_protected' THEN RAISE EXCEPTION 'FAIL retire_protected %', v; END IF;

  -- Ablehnungen als Daten, Nummer in reason, kein Write
  SELECT count(*) INTO v_cnt FROM agent.monitor_triggers WHERE domain = d;
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'reminders', jsonb_build_array(jsonb_build_object('label','x','remind_on',v_t1), jsonb_build_object('label','X ','remind_on',v_t1))));
  IF v->>'code' <> 'duplicate_reminder' THEN RAISE EXCEPTION 'FAIL duplicate %', v; END IF;
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'reminders', jsonb_build_array(jsonb_build_object('label','x','remind_on',v_t1)), 'retire', jsonb_build_array(jsonb_build_object('label','X'))));
  IF v->>'code' <> 'sync_conflict' THEN RAISE EXCEPTION 'FAIL conflict retire %', v; END IF;
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'reminders', jsonb_build_array(jsonb_build_object('label','x','remind_on',v_t1)), 'declined', jsonb_build_array(jsonb_build_object('label','X'))));
  IF v->>'code' <> 'sync_conflict' THEN RAISE EXCEPTION 'FAIL conflict declined %', v; END IF;
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'reminders', (SELECT jsonb_agg(jsonb_build_object('label','l'||g,'remind_on',v_t1)) FROM generate_series(1,31) g)));
  IF v->>'code' <> 'too_many_reminders' THEN RAISE EXCEPTION 'FAIL too_many %', v; END IF;
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'reminders', jsonb_build_array(jsonb_build_object('label','','remind_on',v_t1))));
  IF v->>'code' <> 'invalid_reminders' OR v->>'reason' NOT LIKE '%#1%' THEN RAISE EXCEPTION 'FAIL invalid %', v; END IF;
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'reminders', jsonb_build_array(jsonb_build_object('label','a','remind_on',v_t1), jsonb_build_object('label','b','remind_on','naechstes Jahr'))));
  IF v->>'code' <> 'invalid_date' OR v->>'reason' NOT LIKE '%#2%' THEN RAISE EXCEPTION 'FAIL unlesbar %', v; END IF;
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'reminders', jsonb_build_array(jsonb_build_object('label','neu vergangen','remind_on',core.fn_today()-1))));
  IF v->>'code' <> 'invalid_date' THEN RAISE EXCEPTION 'FAIL Vergangenheit %', v; END IF;
  IF (SELECT count(*) FROM agent.monitor_triggers WHERE domain = d) <> v_cnt THEN RAISE EXCEPTION 'FAIL Ablehnung schrieb'; END IF;

  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'declined', jsonb_build_array(jsonb_build_object('label', 'Falsches Datum', 'remind_on', '2027-13-45'))));
  IF v->>'code' IS DISTINCT FROM 'invalid_date' THEN RAISE EXCEPTION 'FAIL declined Datum %', v; END IF;

  -- JSON-String und leerer String
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'reminders', '', 'watch_candidates', '["Oelpreis"]'));
  IF (v->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL string %', v; END IF;
  IF (SELECT watch_candidates FROM agent.advisor_plans WHERE id = v_plan) <> '["Oelpreis"]'::jsonb THEN RAISE EXCEPTION 'FAIL watch gespeichert'; END IF;
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'watch_candidates', (SELECT jsonb_agg('w'||g) FROM generate_series(1,11) g)));
  IF v->>'code' <> 'invalid_reminders' THEN RAISE EXCEPTION 'FAIL watch Grenze %', v; END IF;
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'watch_candidates', jsonb_build_array(repeat('x',121))));
  IF v->>'code' <> 'invalid_reminders' THEN RAISE EXCEPTION 'FAIL watch Laenge %', v; END IF;

  -- effective: Probelauf gestern, Write heute legt mit heutigem Datum an
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'reminders_checked_on', core.fn_today() - 1, 'reminders', jsonb_build_array(jsonb_build_object('label','Ueber Mitternacht','remind_on',core.fn_today() - 1))));
  IF (v->>'ok')::boolean IS NOT TRUE OR (v->'created'->0->>'due_date')::date <> core.fn_today() THEN RAISE EXCEPTION 'FAIL effective %', v; END IF;
  IF (v->'effective'->>'reminders_checked_on')::date <> core.fn_today() - 1 THEN RAISE EXCEPTION 'FAIL effective Feld %', v; END IF;
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'reminders', '[]'));
  IF (v->'effective'->>'reminders_checked_on')::date <> core.fn_today() THEN RAISE EXCEPTION 'FAIL effective Default %', v; END IF;

  -- Probelauf hinterlaesst nichts
  v := core.fn_dry_run('core.fn_plan_sync(jsonb)'::regprocedure, jsonb_build_object('domain', d, 'reminders', jsonb_build_array(jsonb_build_object('label','Nur Probe','remind_on',v_t1))));
  IF (v->>'changes')::int <> 1 OR EXISTS (SELECT 1 FROM agent.monitor_triggers WHERE domain = d AND label = 'Nur Probe') THEN RAISE EXCEPTION 'FAIL dry run %', v; END IF;

  -- Mitglied: abgelehnt
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'chat_id', '222', 'reminders', '[]'));
  IF (v->>'ok')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL member %', v; END IF;

  -- Teil-Write: zweiter Eintrag scheitert im Write -> nichts bleibt, sync_stale
  CREATE FUNCTION pg_temp.boom() RETURNS trigger LANGUAGE plpgsql AS $f$ BEGIN
    IF NEW.label = 'Spaet belegt' THEN RAISE unique_violation; END IF; RETURN NEW; END $f$;
  CREATE TRIGGER zz_boom BEFORE INSERT ON agent.monitor_triggers FOR EACH ROW EXECUTE FUNCTION pg_temp.boom();
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'reminders', jsonb_build_array(
    jsonb_build_object('label','Erster bleibt nicht','remind_on',v_t1), jsonb_build_object('label','Spaet belegt','remind_on',v_t1))));
  DROP TRIGGER zz_boom ON agent.monitor_triggers;
  IF v->>'code' <> 'sync_stale' OR EXISTS (SELECT 1 FROM agent.monitor_triggers WHERE domain = d AND label = 'Erster bleibt nicht')
    THEN RAISE EXCEPTION 'FAIL sync_stale %', v; END IF;
END $$;

-- accepted / unaccept: bewusst so entschiedene Empfehlungen (agent.advisor_accepted_alerts) auf derselben Karte
CREATE OR REPLACE FUNCTION finance.fn__test_sync_review(p_domain text, p_person_id text, p_obs jsonb)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object('alerts', COALESCE(NULLIF(current_setting('test.alerts', true), ''), '[]')::jsonb, 'digest', '{}'::jsonb);
$$;
INSERT INTO core.advisors (domain, plan_context, review_fn, package) VALUES ('tacc', 'tacc_planning', 'finance.fn__test_sync_review', 'tacc');
INSERT INTO core.advisors (domain, plan_context, review_fn, package) VALUES ('tpu', 'tpu_profile', 'finance.fn__test_sync_review', 'tpu');
INSERT INTO core.context_scopes (context_name, scope, write_permission, package) VALUES ('tpu_profile', 'per_user', 'own_user_only', 'tpu');
DO $$
DECLARE
  d CONSTANT TEXT := 'tacc';
  v JSONB; v_id INT;
  al CONSTANT TEXT := '[{"metric_key":"mr:1","acceptable":true,"msg":[{"kind":"tpl","value":"finance.advisor.maintenance_reserve_missing_data","params":{"property":"Haus A"}}]},'
    || '{"metric_key":"low:1","acceptable":true,"latch_keys":["b1:1"],"msg":[{"kind":"tpl","value":"x.y","params":{}}]},'
    || '{"metric_key":"cash","msg":[]}]';
BEGIN
  INSERT INTO agent.advisor_plans (domain, plan_name, status, version) VALUES (d, 'p', 'active', 1), ('__e2e_tacc__', 'p', 'active', 1);
  PERFORM set_config('test.alerts', al, true);

  -- gueltig: Eintrag mit Stufe aus dem Satz, Karten-Zeile, Post-State, changes
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'accepted', '[{"metric_key":"mr:1","note":"  anderer hat das Nutzungsrecht "},{"metric_key":"low:1","note":"reicht so"}]'));
  IF (v->>'ok')::boolean IS NOT TRUE OR (v->>'changes')::int <> 2 OR jsonb_array_length(v->'accepted') <> 2 THEN RAISE EXCEPTION 'FAIL acc %', v; END IF;
  IF (v->'accepted'->0->>'id') IS NULL OR v->'accepted'->0->>'metric_key' <> 'mr:1' OR v->'accepted'->0->>'accepted_at' IS NULL THEN RAISE EXCEPTION 'FAIL acc post-state %', v; END IF;
  IF v->'card_lines'->0->>'label' <> 'core.hitl.plan_sync_accepted' OR v->'card_lines'->0->>'value' <> 'core.tpl.plan_sync_accepted'
     OR v->'card_lines'->0->'params'->>'note' <> 'anderer hat das Nutzungsrecht'
     OR v->'card_lines'->0->'params'->'hint'->>'value' <> 'finance.advisor.maintenance_reserve_missing_data' THEN RAISE EXCEPTION 'FAIL acc card %', v; END IF;
  IF v->'effective'->'accepted_latch' <> '{"mr:1": null, "low:1": ["b1:1"]}'::jsonb THEN RAISE EXCEPTION 'FAIL acc effective %', v; END IF;
  IF (SELECT latch_keys FROM agent.advisor_accepted_alerts WHERE domain = d AND metric_key = 'low:1') <> '["b1:1"]'::jsonb
     OR (SELECT note FROM agent.advisor_accepted_alerts WHERE domain = d AND metric_key = 'mr:1') <> 'anderer hat das Nutzungsrecht'
     OR (SELECT package FROM agent.advisor_accepted_alerts WHERE domain = d AND metric_key = 'mr:1') <> 'tacc' THEN RAISE EXCEPTION 'FAIL acc row'; END IF;
  SELECT id INTO v_id FROM agent.advisor_accepted_alerts WHERE domain = d AND metric_key = 'mr:1';

  -- erneut mit neuem Grund: Upsert (Plan-Durchlauf liest den vollen Satz, auch Angenommenes)
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'accepted', jsonb_build_array(jsonb_build_object('metric_key', 'mr:1', 'note', 'neuer Grund'))));
  IF (v->>'ok')::boolean IS NOT TRUE OR (v->'accepted'->0->>'id')::int <> v_id
     OR (SELECT note FROM agent.advisor_accepted_alerts WHERE id = v_id) <> 'neuer Grund' THEN RAISE EXCEPTION 'FAIL upsert %', v; END IF;
  -- unveraendert erneut (gleiche Listen wie beim Publish): keine Aenderung, keine Karte
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'accepted', jsonb_build_array(jsonb_build_object('metric_key', 'mr:1', 'note', 'neuer Grund'))));
  IF (v->>'changes')::int <> 0 OR v->'skipped'->0->>'reason' <> 'existing' OR jsonb_array_length(v->'card_lines') <> 0 THEN RAISE EXCEPTION 'FAIL unveraendert %', v; END IF;

  -- Ablehnungen als Daten
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'accepted', '[{"metric_key":"gibt_es_nicht","note":"x"}]'));
  IF v->>'code' <> 'accept_unknown' OR v->'candidates' <> '["mr:1", "low:1"]'::jsonb THEN RAISE EXCEPTION 'FAIL unknown %', v; END IF;
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'accepted', '[{"metric_key":"cash","note":"x"}]'));
  IF v->>'code' <> 'accept_not_allowed' THEN RAISE EXCEPTION 'FAIL not allowed %', v; END IF;
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'accepted', '[{"metric_key":"mr:1","note":"   "}]'));
  IF v->>'code' <> 'invalid_reminders' THEN RAISE EXCEPTION 'FAIL empty note %', v; END IF;
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'accepted', jsonb_build_array(jsonb_build_object('metric_key', 'mr:1', 'note', repeat('x', 201)))));
  IF v->>'code' <> 'invalid_reminders' THEN RAISE EXCEPTION 'FAIL long note %', v; END IF;
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'accepted', '[{"metric_key":"mr:1","note":"a"}]', 'unaccept', '[{"metric_key":"mr:1"}]'));
  IF v->>'code' <> 'sync_conflict' THEN RAISE EXCEPTION 'FAIL conflict %', v; END IF;
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'unaccept', '[{"metric_key":"nie_angenommen"}]'));
  IF v->>'code' <> 'accept_unknown' OR NOT (v->'candidates' ? 'mr:1') THEN RAISE EXCEPTION 'FAIL unaccept unknown %', v; END IF;
  -- Mitglied
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'chat_id', '222', 'accepted', '[{"metric_key":"mr:1","note":"x"}]'));
  IF (v->>'ok')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL member %', v; END IF;

  -- Rennen Karte/Tipp: Punkt inzwischen weg -> skipped resolved, Rest geschrieben; Stufe abweichend -> sync_stale
  PERFORM set_config('test.alerts', '[{"metric_key":"low:1","acceptable":true,"latch_keys":["b2:1"]}]', true);
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'accepted', '[{"metric_key":"mr:1","note":"x"}]', 'accepted_latch', '{"mr:1":null}'::jsonb,
    'reminders', jsonb_build_array(jsonb_build_object('label', 'Nach Rennen', 'remind_on', core.fn_today() + 9))));
  IF (v->>'ok')::boolean IS NOT TRUE OR v->'skipped'->0->>'reason' <> 'resolved' OR v->'skipped'->0->>'label' <> 'mr:1' OR jsonb_array_length(v->'created') <> 1
    THEN RAISE EXCEPTION 'FAIL resolved %', v; END IF;
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'accepted', '[{"metric_key":"low:1","note":"x"}]', 'accepted_latch', '{"low:1":["b1:1"]}'::jsonb));
  IF v->>'code' <> 'sync_stale' THEN RAISE EXCEPTION 'FAIL stage stale %', v; END IF;

  -- unaccept loescht, Karten-Zeile
  PERFORM set_config('test.alerts', al, true);
  v := core.fn_plan_sync(jsonb_build_object('domain', d, 'unaccept', '[{"metric_key":"mr:1"}]'));
  IF (v->>'ok')::boolean IS NOT TRUE OR v->'unaccepted'->0->>'metric_key' <> 'mr:1' OR (v->>'changes')::int <> 1
     OR v->'card_lines'->0->>'label' <> 'core.hitl.plan_sync_unaccepted'
     OR EXISTS (SELECT 1 FROM agent.advisor_accepted_alerts WHERE domain = d AND metric_key = 'mr:1') THEN RAISE EXCEPTION 'FAIL unaccept %', v; END IF;

  -- Pflege im Durchlauf: alter Eintrag ohne Anlass (8 Tage) faellt weg, passender frischt auf
  INSERT INTO agent.advisor_accepted_alerts (domain, package, metric_key, note, last_seen_at) VALUES (d, 'tacc', 'alt:9', 'weg', now() - interval '8 days');
  UPDATE agent.advisor_accepted_alerts SET last_seen_at = now() - interval '8 days' WHERE domain = d AND metric_key = 'low:1';
  PERFORM set_config('test.alerts', '[{"metric_key":"low:1","acceptable":true,"latch_keys":["b1:1"]}]', true);
  v := core.fn_plan_sync(jsonb_build_object('domain', d));
  IF EXISTS (SELECT 1 FROM agent.advisor_accepted_alerts WHERE domain = d AND metric_key = 'alt:9')
     OR NOT EXISTS (SELECT 1 FROM agent.advisor_accepted_alerts WHERE domain = d AND metric_key = 'low:1' AND last_seen_at > now() - interval '1 minute')
    THEN RAISE EXCEPTION 'FAIL Pflege %', v; END IF;

  -- E2E-Sentinel: Pruefung der echten Domain, gespeichert unter der Sentinel-Domain
  PERFORM set_config('test.alerts', al, true);
  v := core.fn_plan_sync(jsonb_build_object('domain', '__e2e_tacc__', 'accepted', '[{"metric_key":"mr:1","note":"__E2E__ Grund"}]'));
  IF (v->>'ok')::boolean IS NOT TRUE OR NOT EXISTS (SELECT 1 FROM agent.advisor_accepted_alerts WHERE domain = '__e2e_tacc__' AND metric_key = 'mr:1' AND package = 'tacc')
    THEN RAISE EXCEPTION 'FAIL e2e %', v; END IF;

  -- per-user: person_id aus dem Absender
  INSERT INTO agent.advisor_plans (domain, person_id, plan_name, status, version) VALUES ('tpu', 'lena', 'p', 'active', 1);
  v := core.fn_plan_sync(jsonb_build_object('domain', 'tpu', 'chat_id', '222', 'accepted', '[{"metric_key":"mr:1","note":"eigene"}]'));
  IF (v->>'ok')::boolean IS NOT TRUE OR NOT EXISTS (SELECT 1 FROM agent.advisor_accepted_alerts WHERE domain = 'tpu' AND person_id = 'lena')
    THEN RAISE EXCEPTION 'FAIL per-user %', v; END IF;

  -- Probelauf schreibt nichts
  DELETE FROM agent.advisor_accepted_alerts WHERE domain = d;
  v := core.fn_dry_run('core.fn_plan_sync(jsonb)'::regprocedure, jsonb_build_object('domain', d, 'accepted', '[{"metric_key":"mr:1","note":"x"}]'));
  IF (v->>'changes')::int <> 1 OR EXISTS (SELECT 1 FROM agent.advisor_accepted_alerts WHERE domain = d) THEN RAISE EXCEPTION 'FAIL acc dry run %', v; END IF;
  RAISE NOTICE 'PASS fn_plan_sync accepted';
END $$;
ROLLBACK;
