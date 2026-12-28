-- tests/db/core/test_fn_plan_share_note.sql
-- Plan teilen: erwachsene Mitglieder ueber einen neuen Haushalts-Plan informieren.
--   core.fn_plan_adult_recipients(domain)          = die eine Empfaenger-Regel (partner, Chat, plan_news erlaubt)
--   core.fn_plan_share_preview(domain, version, chat) = Owner-Karte nach dem Publish (shareable + Namen)
--   core.fn_plan_share_note(p)                     = je Empfaenger eine Notiz fuer die Morgen-Nachricht, einmal je Person und Plan-Version
BEGIN;

DO $$
DECLARE
  v      jsonb;
  v_pid  int;
BEGIN
  -- ---------- Fixtures: Owner erika (111, de), Partnerin lena (222, en), Partner tom (444, de), Kind kim (333) ----------
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family','t',NULL,'lazy','f', jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','erika','first_name','Erika','last_name','M','role','owner','birth_date','1980-05-20','telegram_user_id',111,'language','de'),
    jsonb_build_object('person_id','lena','first_name','Lena','last_name','B','role','partner','birth_date','1985-06-21','telegram_user_id',222,'language','en'),
    jsonb_build_object('person_id','tom','first_name','Tom','last_name','B','role','partner','birth_date','1984-02-11','telegram_user_id',444,'language','de'),
    jsonb_build_object('person_id','kim','first_name','Kim','last_name','B','role','child','birth_date','2014-03-01','telegram_user_id',333)))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;
  INSERT INTO core.package_registry (package, version, status) VALUES ('finance','0.1.0','active'), ('career','0.1.0','active')
  ON CONFLICT (package) DO UPDATE SET status = 'active';
  DELETE FROM core.context_scopes WHERE context_name IN ('financial_planning', 'career_planning');
  INSERT INTO core.context_scopes (context_name, scope, write_permission, package)
  VALUES ('career_planning', 'per_user', 'own_user_only', 'career');
  DELETE FROM core.advisors;
  INSERT INTO core.advisors (domain, plan_context, review_fn, advisor_agent, package, plan_step) VALUES
    ('finance', 'financial_planning', 'finance.fn_advisor_review', 'agent.finance_advisor', 'finance', true),
    ('career',  'career_planning',    'career.fn_advisor_review',  'agent.career_advisor',  'career',  true);
  INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled, mandatory)
  VALUES ('plan_news', 'core', 'person', true, false)
  ON CONFLICT (cron_key) DO UPDATE SET scope = 'person', default_enabled = true;
  INSERT INTO core.config (package, category, key, value, description)
  VALUES ('core', 'cron_enable', 'plan_news', 'true', 't')
  ON CONFLICT (category, key) DO UPDATE SET value = 'true';
  DELETE FROM agent.reminder_prefs WHERE cron_key = 'plan_news';
  DELETE FROM core.notification_state WHERE source = 'plan_news';
  DELETE FROM agent.morning_notes;
  DELETE FROM agent.advisor_plans WHERE domain IN ('finance', 'career');
  INSERT INTO agent.advisor_plans (domain, person_id, plan_name, status, version, interview_state, plan_md, change_summary, change_summary_lang)
  VALUES ('finance', NULL, 'Plan', 'active', 3, '{}', 'p', 'Notgroschen auf 6 Monate erhoeht', 'de') RETURNING id INTO v_pid;

  INSERT INTO core.ui_texts (key, lang, text, package) VALUES ('finance.plan.name','de','Finanzplan','finance'),
    ('core.plan_share.member_title','de','{owner} hat euren {plan} geaendert','core'), ('core.plan_share.member_title.fallback','de','Euer {plan}','core'),
    ('core.plan_share.member_summary','de','Neu: {summary}','core')
  ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;

  -- ---------- (1) Empfaenger: nur Partner mit Chat (kein Owner, kein Kind), mit Sprache ----------
  IF (SELECT array_agg(person_id ORDER BY person_id) FROM core.fn_plan_adult_recipients('finance')) IS DISTINCT FROM ARRAY['lena','tom'] THEN
    RAISE EXCEPTION 'FAIL [1 Empfaenger]: %', (SELECT array_agg(person_id) FROM core.fn_plan_adult_recipients('finance')); END IF;
  IF (SELECT lang FROM core.fn_plan_adult_recipients('finance') WHERE person_id = 'lena') IS DISTINCT FROM 'en' THEN
    RAISE EXCEPTION 'FAIL [1 Sprache]'; END IF;
  -- persoenlicher Plan (career) hat keine Haushalts-Empfaenger
  IF EXISTS (SELECT 1 FROM core.fn_plan_adult_recipients('career')) THEN RAISE EXCEPTION 'FAIL [1 career]'; END IF;

  -- ---------- (2) Preview: Owner + aktuelle Version -> shareable mit Namen; sonst nicht ----------
  v := core.fn_plan_share_preview('finance', 3, '111');
  IF (v->>'shareable')::boolean IS NOT TRUE OR v->'names' <> '["Lena", "Tom"]'::jsonb THEN RAISE EXCEPTION 'FAIL [2 preview]: %', v; END IF;
  IF (core.fn_plan_share_preview('finance', 2, '111')->>'shareable')::boolean THEN RAISE EXCEPTION 'FAIL [2 alte Version]'; END IF;
  IF (core.fn_plan_share_preview('finance', 3, '222')->>'shareable')::boolean THEN RAISE EXCEPTION 'FAIL [2 Mitglied]'; END IF;
  IF (core.fn_plan_share_preview('career', 3, '111')->>'shareable')::boolean THEN RAISE EXCEPTION 'FAIL [2 career]'; END IF;

  -- ---------- (3) Tipp: beide vorgemerkt, Zusammenfassung nur in ihrer Sprache; nichts fuer Owner und Kind; zweiter Tipp aendert nichts ----------
  v := core.fn_plan_share_note('{"domain":"finance","version":3,"chat_id":"111"}');
  IF (v->>'ok')::boolean IS NOT TRUE OR (v->>'sent')::int <> 2 OR (v->>'already')::int <> 0 OR (v->>'failed')::int <> 0 THEN RAISE EXCEPTION 'FAIL [3 erster Tipp]: %', v; END IF;
  IF (SELECT array_agg(person_id ORDER BY person_id) FROM agent.morning_notes) IS DISTINCT FROM ARRAY['lena','tom'] THEN RAISE EXCEPTION 'FAIL [3 Personen]'; END IF;
  IF (SELECT details::text FROM agent.morning_notes WHERE person_id = 'tom') NOT LIKE '%Notgroschen%'
     OR (SELECT details::text FROM agent.morning_notes WHERE person_id = 'lena') LIKE '%Notgroschen%' THEN RAISE EXCEPTION 'FAIL [3 Summary je Sprache]'; END IF;
  v := core.fn_plan_share_note('{"domain":"finance","version":3,"chat_id":"111"}');
  IF (v->>'sent')::int <> 0 OR (v->>'already')::int <> 2 OR (v->>'none')::boolean OR (SELECT max(cnt) FROM agent.morning_notes) <> 1 THEN RAISE EXCEPTION 'FAIL [3 zweiter Tipp]: %', v; END IF;

  -- ---------- (4) am Morgen: genau die drei Knoepfe, Owner-Name im Satz ----------
  IF jsonb_array_length(core.fn_morning_notes_due('tom')) <> 1 THEN RAISE EXCEPTION 'FAIL [4 faellig]'; END IF;
  v := core.fn_morning_note_item('tom', 'note:plan_finance:' || to_char(core.fn_today(), 'YYYYMMDD'), true);
  IF v->'reply'->>'text' NOT LIKE '%Erika%Finanzplan%Notgroschen%' OR jsonb_path_query_array(v, '$.reply.buttons[*][*].data') <> '["plan:explain:finance", "plan:wish:finance", "rem:off:plan_news"]'::jsonb THEN
    RAISE EXCEPTION 'FAIL [4 Nachricht]: %', v; END IF;

  -- ---------- (5) neue Plan-Version (neue plan_id) -> wieder informierbar; Abmeldung (plan_news aus) -> keine Empfaengerin ----------
  INSERT INTO agent.reminder_prefs (person_id, cron_key, enabled) VALUES ('lena', 'plan_news', false)
  ON CONFLICT (person_id, cron_key) DO UPDATE SET enabled = false;
  UPDATE agent.advisor_plans SET status = 'superseded' WHERE id = v_pid;
  INSERT INTO agent.advisor_plans (domain, person_id, plan_name, status, version, interview_state, plan_md, change_summary, change_summary_lang)
  VALUES ('finance', NULL, 'Plan', 'active', 4, '{}', 'p', 'Sparrate angepasst', 'de') RETURNING id INTO v_pid;
  -- die alte Version wird niemandem mehr gezeigt, auch der noch ungelesene Knopf nicht
  IF jsonb_array_length(core.fn_morning_notes_due('lena')) <> 0 OR core.fn_morning_note_item('tom', 'note:plan_finance:' || to_char(core.fn_today(), 'YYYYMMDD'), true) IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [5 ueberholte Version]'; END IF;
  v := core.fn_plan_share_note('{"domain":"finance","version":4,"chat_id":"111"}');
  IF (v->>'sent')::int <> 1 OR NOT EXISTS (SELECT 1 FROM agent.morning_notes WHERE person_id = 'tom' AND plan_id = v_pid) THEN RAISE EXCEPTION 'FAIL [5 neue Version/Abmeldung]: %', v; END IF;

  -- ---------- (6) Ablehnungen: veraltete Version, Mitglied, Notschalter aus -> niemand ----------
  v := core.fn_plan_share_note('{"domain":"finance","version":3,"chat_id":"111"}');
  IF (v->>'ok')::boolean IS NOT FALSE OR v->>'reason' <> 'stale' THEN RAISE EXCEPTION 'FAIL [6 stale]: %', v; END IF;
  v := core.fn_plan_share_note('{"domain":"finance","version":4,"chat_id":"222"}');
  IF (v->>'ok')::boolean IS NOT FALSE OR v->>'reason' <> 'owner_only' THEN RAISE EXCEPTION 'FAIL [6 Mitglied]: %', v; END IF;
  UPDATE core.config SET value = 'false' WHERE category = 'cron_enable' AND key = 'plan_news';
  IF jsonb_array_length(core.fn_morning_notes_due('tom')) <> 0 THEN RAISE EXCEPTION 'FAIL [6 Notschalter am Morgen]'; END IF;
  v := core.fn_plan_share_note('{"domain":"finance","version":4,"chat_id":"111"}');
  IF (v->>'ok')::boolean IS NOT TRUE OR (v->>'sent')::int <> 0 OR (v->>'none')::boolean IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [6 Notschalter]: %', v; END IF;
  RAISE NOTICE 'PASS test_fn_plan_share_note (Partner-Regel, Preview, Notiz einmal je Person, Summary je Sprache, neue Version, Abmeldung, stale, Notschalter)';
END $$;

ROLLBACK;
