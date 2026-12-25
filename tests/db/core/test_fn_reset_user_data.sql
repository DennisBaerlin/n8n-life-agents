-- tests/db/core/test_fn_reset_user_data.sql
-- core.fn_reset_user_data (Werkszustand, deny-by-default ueber Tabellen-Marker) +
-- core.fn_reset_onboarding_state (generische <pkg>.onboarding_state-Konvention).
--   (i)   Marker-Menge == woertliche Soll-Menge (jede Marker-Aenderung ist ein reviewter Test-Diff)
--   (ii)  jede bei Teststart (= frischer Init-Stand) nicht-leere Paket-Tabelle ist markiert -> eine neue,
--         ungemarkte Stammdaten-Tabelle failt hier, statt beim Reset still geleert zu werden
--   (iii) Zwei-Personen-Haushalt -> Reset: unmarkierte Paket-Tabellen leer, markierte + reset-skip-Paket unveraendert,
--         Identitaeten laufen weiter, nur der Owner bleibt, Plan-/per-user-/Laufzeit-Kontexte weg, Skelette +
--         Instruktionen + Kontexte des reset-skip-Pakets bleiben, Loeschschutz unveraendert, Latches je Quelle.
--         Das reset-skip-Paket ist ein test-lokales Schema zzskip (kein echtes Paket nutzt den Marker;
--         der Core-Mechanismus bleibt Vertrag, docs/package-contract.md Abschnitt 6)
--   (iv)  jeder FK-Referenzierer von agent.persons ist vom Reset abgedeckt
--   (v)   falscher Bestaetigungs-Token -> {ok:false}, nichts geloescht
-- Persona fiktiv (Mustermann). BEGIN...ROLLBACK -> kein Residual-State.
BEGIN;

-- ===== (i) + (ii) Marker =====
DO $$
DECLARE
  v_marked   text[];
  v_expected text[] := ARRAY['career.market_signals', 'estate.directive_types', 'estate.task_templates',
                             'finance.currencies', 'finance.fx_rates', 'finance.market_prices'];
  v_tbl text;
  v_n   bigint;
BEGIN
  SELECT array_agg(n.nspname || '.' || c.relname ORDER BY n.nspname || '.' || c.relname COLLATE "C")
    INTO v_marked
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
   WHERE c.relkind IN ('r', 'p') AND obj_description(c.oid, 'pg_class') LIKE 'lifecycle:reference%';
  IF v_marked IS DISTINCT FROM v_expected THEN
    RAISE EXCEPTION 'FAIL (i) Marker-Menge %, erwartet %', v_marked, v_expected;
  END IF;

  FOR v_tbl IN
    SELECT format('%I.%I', n.nspname, c.relname)
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE n.nspname IN (SELECT package FROM core.schema_version WHERE package <> 'core')
       AND c.relkind IN ('r', 'p') AND NOT c.relispartition
       AND COALESCE(obj_description(c.oid, 'pg_class'), '') NOT LIKE 'lifecycle:reference%'
       AND c.relname <> 'onboarding_state'
       AND NOT EXISTS (SELECT 1 FROM pg_depend d
                        WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid AND d.deptype = 'e')
  LOOP
    EXECUTE format('SELECT count(*) FROM %s', v_tbl) INTO v_n;
    IF v_n > 0 THEN
      RAISE EXCEPTION 'FAIL (ii) % hat nach frischem Init % Zeilen, ist aber nicht lifecycle:reference-markiert (Reset wuerde sie leeren)', v_tbl, v_n;
    END IF;
  END LOOP;
  RAISE NOTICE 'PASS (i)+(ii) Marker-Menge exakt + Vollstaendigkeit';
END $$;

-- ===== (v) Jede Tabelle in agent/core ist fuer den Reset eingeordnet =====
-- Paket-Tabellen leert der Reset deny-by-default; die Host-Tabellen stehen einzeln in der fn. Eine neue Tabelle mit
-- Nutzer-Inhalt fiele dort still durch. Darum: jede Basistabelle in agent/core wird entweder von core.fn_reset_user_data,
-- dem Personen-Abbau oder dem Onboarding-Reset geschrieben (DELETE/UPDATE/INSERT/TRUNCATE auf genau diesen Namen; nur
-- gelesen zaehlt nicht) bzw. heisst *_chat_memory, oder sie steht hier als bewusst behalten, mit Grund. Eine neue
-- Tabelle ohne Einordnung macht den Test rot.
DO $$
DECLARE
  v_src  text := pg_get_functiondef('core.fn_reset_user_data(text)'::regprocedure)
              || pg_get_functiondef('agent.fn_remove_household_person(jsonb)'::regprocedure)
              || pg_get_functiondef('core.fn_reset_onboarding_state()'::regprocedure);
  v_keep text[] := ARRAY[
    -- Stammdaten und Einstellungen aus Manifest/Seed, kein Nutzer-Inhalt
    'agent.ai_models', 'core.advisors', 'core.app_screens', 'core.callback_handlers', 'core.chat_lists', 'core.config', 'core.context_renderers',
    'core.context_scopes', 'core.context_validators',
    'core.cron_labels', 'core.help_catalog', 'core.monitor_acquisition_methods', 'core.package_registry', 'core.prompt_kinds', 'core.rate_providers',
    'core.schema_version', 'core.services', 'core.ui_languages', 'core.ui_personas', 'core.ui_texts',
    -- Schluessel der Installation
    'core.app_secret', 'core.backup_key',
    -- Systemzustand ohne Nutzer-Inhalt (Waechter, KI-Pause, Verbrauchszaehler, Menue-Auftrag)
    'core.heartbeat_observer', 'core.heartbeats', 'core.llm_incidents', 'core.llm_usage', 'core.menu_refresh',
    -- Systemzustand ohne Nutzer-Inhalt: letzter vergebener Termin je Zeitplan
    'core.schedule_state',
    -- fluechtig, Minuten-Frist, raeumt sich selbst (Kopf der jeweiligen Init-Datei)
    'agent.hitl_pending', 'agent.ingress_buffer', 'agent.thinking_lease', 'agent.pairing_state',
    -- Sperrliste: Sicherheits-Entscheidung des Owners, bleibt wie die Knock-Dedup
    'agent.access_blocks',
    -- faellt ueber die Eltern-Zeile (ON DELETE CASCADE der geloeschten user-Trigger)
    'agent.monitor_observations',
    -- faellt ueber die Eltern-Zeile (ON DELETE CASCADE von agent.runs)
    'agent.run_steps',
    -- Read-Model der family-Fakten, folgt dem Personen-Abbau per Trigger
    'agent.persons'];
  v_bad  text;
  v_gone text;
BEGIN
  SELECT string_agg(x.t, ', ' ORDER BY x.t) INTO v_bad
    FROM (SELECT n.nspname || '.' || c.relname AS t, c.relname AS r
            FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
           WHERE n.nspname IN ('agent', 'core') AND c.relkind IN ('r', 'p') AND NOT c.relispartition) x
   WHERE v_src !~ ('(DELETE FROM|UPDATE|INSERT INTO|TRUNCATE TABLE)\s+' || replace(x.t, '.', '\.') || '\M') AND x.r NOT LIKE '%\_chat\_memory' ESCAPE '\' AND NOT x.t = ANY (v_keep);
  IF v_bad IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL (v) Tabelle ohne Reset-Einordnung (in core.fn_reset_user_data leeren oder hier mit Grund behalten): %', v_bad;
  END IF;
  -- die Behalten-Liste schrumpft mit: ein Eintrag ohne Tabelle ist veraltet
  SELECT string_agg(k, ', ') INTO v_gone FROM unnest(v_keep) k WHERE to_regclass(k) IS NULL;
  IF v_gone IS NOT NULL THEN RAISE EXCEPTION 'FAIL (v) Behalten-Liste nennt Tabellen, die es nicht gibt: %', v_gone; END IF;
  RAISE NOTICE 'PASS (v) jede agent/core-Tabelle ist fuer den Reset eingeordnet';
END $$;

-- ===== (iv) FK-Referenzierer von agent.persons =====
DO $$
DECLARE v_bad text;
BEGIN
  -- Abgedeckt sind: Paket-Tabellen (TRUNCATE bzw. onboarding_state-Schritt 2) + agent.advisor_plans + agent.advisor_plan_wishes + agent.handoff_tasks + agent.reminder_prefs + agent.reaction_log
  -- + core.update_requests (Schritt 3; ein offener Auftrag bleibt, FK ON DELETE SET NULL).
  SELECT string_agg(con.conrelid::regclass::text, ', ') INTO v_bad
    FROM pg_constraint con
    JOIN pg_class c ON c.oid = con.conrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace
   WHERE con.contype = 'f' AND con.confrelid = 'agent.persons'::regclass
     AND NOT (n.nspname IN (SELECT package FROM core.schema_version WHERE package <> 'core')
              AND COALESCE(obj_description(c.oid, 'pg_class'), '') NOT LIKE 'lifecycle:reference%')
     AND con.conrelid NOT IN ('agent.advisor_plans'::regclass, 'agent.reminder_prefs'::regclass,
                              'agent.advisor_plan_wishes'::regclass, 'agent.handoff_tasks'::regclass, 'agent.reaction_log'::regclass,
                              'agent.reminder_pause'::regclass, 'core.proactive_budget'::regclass, 'core.proactive_deferred'::regclass,
                              'core.update_requests'::regclass);
  IF v_bad IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL (iv) FK-Referenzierer von agent.persons nicht vom Reset abgedeckt: %', v_bad;
  END IF;
  RAISE NOTICE 'PASS (iv) alle agent.persons-Referenzierer abgedeckt';
END $$;

-- ===== (iii) + (v) Verhalten =====
DO $$
DECLARE
  r         jsonb;
  v_acc     int;
  v_acc2    int;
  v_eur     bigint;
  v_dt      bigint;
  v_skip    bigint;
  v_pc      bigint;
  v_family  jsonb;
BEGIN
  -- Fixture: test-lokales reset-skip-Paket (Schema-Marker, Cache-Tabelle, Kontext, Latch)
  CREATE SCHEMA zzskip;
  COMMENT ON SCHEMA zzskip IS 'lifecycle:reset-skip - Test-Paket (abgeleiteter Cache)';
  CREATE TABLE zzskip.cache (id int PRIMARY KEY);
  INSERT INTO zzskip.cache (id) VALUES (1), (2);
  INSERT INTO core.package_registry (package, status) VALUES ('zzskip', 'active');

  -- Fixture: Haushalt (Owner + Partner) + Skelett + Registries (db_test seedet keine Registries)
  DELETE FROM agent.core_contexts WHERE name IN ('family', 'finance_profile');
  INSERT INTO agent.core_contexts (name, description, load_strategy, content, metadata, managed_by, package)
  VALUES ('finance_profile', 'test', 'lazy', 'Profil-Prosa',
          jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array())), 'agent', 'finance');
  INSERT INTO agent.core_contexts (name, description, load_strategy, content, metadata, managed_by, package)
  VALUES ('family', 'test', 'static', E'Familie\n\n## Gelernt\n\n- Notiz (gelernt am 2026-01-01 aus Chat)',
          jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
            jsonb_build_object('person_id','powner','first_name','Erika','last_name','Mustermann','role','owner','birth_date','1980-01-01','employment','employed','language','ko','persona','butler'),
            jsonb_build_object('person_id','ppartner','first_name','Tom','last_name','Mustermann','role','partner','birth_date','1982-01-01')))),
          'agent', 'core');
  INSERT INTO core.context_validators (context_name, validate_fn, package)
  VALUES ('finance_profile', 'finance.fn_validate_finance_profile', 'finance') ON CONFLICT (context_name) DO NOTHING;
  INSERT INTO core.context_scopes (context_name, scope, write_permission, package)
  VALUES ('career_profile', 'per_user', 'own_user_only', 'career') ON CONFLICT (context_name) DO NOTHING;
  INSERT INTO core.protected_contexts (context_name, package) VALUES
    ('financial_planning', 'finance'), ('career_profile', 'career'), ('family', 'core'), ('zz_instr', 'core')
  ON CONFLICT (context_name) DO NOTHING;

  -- Laufzeit-Kontexte (muessen weg) + Bestand (muss bleiben)
  INSERT INTO agent.core_contexts (name, description, load_strategy, content, managed_by, package) VALUES
    ('financial_planning',      'plan',   'lazy', E'# Plan\n\n## Gelernt\n\n- x', 'agent', 'finance'),
    ('career_profile__powner',  'cp',     'lazy', 'owner career', 'agent', 'career'),
    ('career_profile__ppartner','cp',     'lazy', 'partner career', 'agent', 'career'),
    ('vehicles',                'cars',   'lazy', 'Golf', 'agent', 'core'),
    ('zz_instr',                'instr',  'static', 'instructions', 'seed', 'core'),
    ('zzskip_prompt',           'prompt', 'lazy', 'owner-edited prompt', 'agent', 'zzskip')
  ON CONFLICT (name) DO UPDATE SET content = EXCLUDED.content, managed_by = EXCLUDED.managed_by, package = EXCLUDED.package;

  -- Paket-Nutzerdaten
  INSERT INTO finance.accounts (name, account_type, currency) VALUES ('Giro', 'cash', 'EUR') RETURNING id INTO v_acc;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, description)
  VALUES (v_acc, 100, CURRENT_DATE, 'other', 'tx');
  INSERT INTO estate.contacts (name, role) VALUES ('Notar', 'notary');
  INSERT INTO career.job_matches (person_id, source, external_id, title) VALUES ('ppartner', 'forwarded', NULL, 'Coach');
  INSERT INTO career.onboarding_state (section_key, ord, label, status, person_id) VALUES
    ('zz_sec', 1, 'Z', 'completed', 'powner'), ('zz_sec', 1, 'Z', 'completed', 'ppartner');
  INSERT INTO agent.advisor_plans (domain, person_id, plan_name, status) VALUES ('career', 'ppartner', 'P', 'draft');
  INSERT INTO agent.advisor_plans (domain, plan_name, status) VALUES ('finance', 'F', 'draft');
  INSERT INTO agent.monitor_triggers (domain, label, trigger_type, acquisition_method, due_date, check_interval)
  VALUES ('general', 'zz reset trigger', 'date', 'none', '2027-01-01', INTERVAL '1 day');
  INSERT INTO core.notification_state (source, key) VALUES
    ('finance', 'reserve_breach:1'), ('advisor:finance', 'm'), ('knock', '123'), ('zzskip:pipeline', '5'),
    ('onboarding', 'household_ready'), ('onboarding_nudge', 'x:1'), ('plan_news', 'x:finance:p1'), ('persona_sticker', 'p1'), ('persona_greet', 'powner:2026-01-01');
  INSERT INTO agent.reaction_log (person_id, chat_id, message_id, kind, emoji) VALUES ('powner', 900301, 1, 'seen', U&'\+01F440');
  -- Roh-Nachricht aus einer KI-Pause und eine offene Frage des Chats ohne Plan-Bezug (Nutzer-Inhalt ausserhalb der Plaene)
  WITH i AS (INSERT INTO core.llm_incidents (kind, next_probe_at, closed_at, close_reason)
             VALUES ('outage', now(), now(), 'recovered') RETURNING id)
  INSERT INTO agent.llm_held_messages (update_id, incident_id, chat_id, from_id, message_id, kind, payload, sent_at)
  SELECT 900301001, i.id, 900301, 900301, 7, 'text', '{"message":{"text":"zz reset held"}}', now() FROM i;
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, options, payload)
  VALUES ('900301', 'powner', 'agent.guide', 'choice', 'open', '[{"key":"o1","label":"zz a"},{"key":"o2","label":"zz b"}]', '{"label":"zz a | zz b"}');
  PERFORM agent.fn_open_hitl_card('{"execution_id":"zz-reset","stage":"owner","approver_uid":"900301","origin_chat_id":"900301","card_chat_id":"900301","choices":["a","d"],"ttl_minutes":10,"resume_url":"https://example.com/w","card_parts":["zz reset card"]}'::jsonb);
  CREATE TABLE agent.zz_reset_chat_memory (id serial PRIMARY KEY, session_id text, message jsonb);
  INSERT INTO agent.zz_reset_chat_memory (session_id, message) VALUES ('1', '{"type":"human"}');

  SELECT count(*) INTO v_eur  FROM finance.currencies;
  SELECT count(*) INTO v_dt   FROM estate.directive_types;
  SELECT count(*) INTO v_skip FROM zzskip.cache;
  SELECT count(*) INTO v_pc   FROM core.protected_contexts;

  -- (v) falscher Token -> nichts passiert
  r := core.fn_reset_user_data('reset');
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR NOT EXISTS (SELECT 1 FROM finance.accounts WHERE id = v_acc) THEN
    RAISE EXCEPTION 'FAIL (v) falscher Token: % / Konto weg?', r;
  END IF;
  RAISE NOTICE 'PASS (v) falscher Token -> {ok:false}, nichts geloescht';

  -- (iii)
  r := core.fn_reset_user_data('RESET');
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL (iii) Reset: %', r; END IF;
  IF NOT (r->'skipped') ? 'zzskip' THEN RAISE EXCEPTION 'FAIL (iii) reset-skip-Paket nicht als skipped gemeldet: %', r; END IF;

  IF EXISTS (SELECT 1 FROM finance.accounts) OR EXISTS (SELECT 1 FROM finance.transactions)
     OR EXISTS (SELECT 1 FROM estate.contacts) OR EXISTS (SELECT 1 FROM career.job_matches) THEN
    RAISE EXCEPTION 'FAIL (iii) Paket-Nutzerdaten nicht geleert';
  END IF;
  IF (SELECT count(*) FROM finance.currencies) <> v_eur OR (SELECT count(*) FROM estate.directive_types) <> v_dt
     OR (SELECT count(*) FROM zzskip.cache) <> v_skip THEN
    RAISE EXCEPTION 'FAIL (iii) Referenzdaten/reset-skip-Paket veraendert';
  END IF;
  INSERT INTO finance.accounts (name, account_type, currency) VALUES ('Neu', 'cash', 'EUR') RETURNING id INTO v_acc2;
  IF v_acc2 <= v_acc THEN RAISE EXCEPTION 'FAIL (iii) Identitaet zurueckgesetzt (% <= %) — CONTINUE IDENTITY verletzt', v_acc2, v_acc; END IF;

  IF (SELECT array_agg(person_id ORDER BY person_id) FROM agent.persons) IS DISTINCT FROM ARRAY['powner'] THEN
    RAISE EXCEPTION 'FAIL (iii) agent.persons nicht auf den Owner geschrumpft: %', (SELECT array_agg(person_id) FROM agent.persons);
  END IF;
  SELECT metadata->'facts'->'persons' INTO v_family FROM agent.core_contexts WHERE name = 'family';
  IF v_family->0->>'language' IS DISTINCT FROM 'ko' THEN
    RAISE EXCEPTION 'FAIL (iii) Owner-Sprache beim Reset verloren: %', v_family->0;
  END IF;
  IF v_family->0->>'persona' IS DISTINCT FROM 'butler' THEN
    RAISE EXCEPTION 'FAIL (iii) Owner-Persona beim Reset verloren: %', v_family->0;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM core.ui_languages WHERE code = 'ko') THEN
    RAISE EXCEPTION 'FAIL (iii) core.ui_languages beim Reset geleert';
  END IF;
  IF jsonb_array_length(v_family) <> 1 OR v_family->0 ? 'employment'
     OR position('Gelernt' IN (SELECT content FROM agent.core_contexts WHERE name = 'family')) > 0 THEN
    RAISE EXCEPTION 'FAIL (iii) family nicht auf Owner-Skelett: %', v_family;
  END IF;
  IF EXISTS (SELECT 1 FROM career.onboarding_state WHERE person_id = 'ppartner')
     OR (SELECT status FROM career.onboarding_state WHERE person_id = 'powner' AND section_key = 'zz_sec') <> 'unknown' THEN
    RAISE EXCEPTION 'FAIL (iii) per-Person-Onboarding nicht korrekt zurueckgesetzt';
  END IF;

  IF EXISTS (SELECT 1 FROM agent.core_contexts WHERE name IN
             ('financial_planning', 'career_profile__powner', 'career_profile__ppartner', 'vehicles')) THEN
    RAISE EXCEPTION 'FAIL (iii) Laufzeit-Kontexte nicht geloescht';
  END IF;
  IF (SELECT content FROM agent.core_contexts WHERE name = 'finance_profile') IS DISTINCT FROM '(noch keine Daten erfasst - Onboarding ausstehend)'
     OR NOT EXISTS (SELECT 1 FROM agent.core_contexts WHERE name = 'zz_instr')
     OR (SELECT content FROM agent.core_contexts WHERE name = 'zzskip_prompt') IS DISTINCT FROM 'owner-edited prompt' THEN
    RAISE EXCEPTION 'FAIL (iii) Skelett/Instruktion/reset-skip-Kontext nicht korrekt erhalten';
  END IF;
  IF (SELECT count(*) FROM core.protected_contexts) <> v_pc THEN
    RAISE EXCEPTION 'FAIL (iii) Loeschschutz nicht unveraendert wiederhergestellt';
  END IF;

  IF EXISTS (SELECT 1 FROM agent.advisor_plans) OR EXISTS (SELECT 1 FROM agent.monitor_triggers WHERE label = 'zz reset trigger')
     OR EXISTS (SELECT 1 FROM agent.zz_reset_chat_memory) OR EXISTS (SELECT 1 FROM agent.reaction_log) THEN
    RAISE EXCEPTION 'FAIL (iii) Plaene/user-Trigger/Chat-Memory/Reaktions-Protokoll nicht geleert';
  END IF;
  IF EXISTS (SELECT 1 FROM agent.llm_held_messages) OR EXISTS (SELECT 1 FROM agent.chat_prompts) THEN
    RAISE EXCEPTION 'FAIL (iii) gemerkte Nachrichten der KI-Pause / offene Chat-Fragen nicht geleert';
  END IF;
  IF EXISTS (SELECT 1 FROM agent.hitl_cards) THEN
    RAISE EXCEPTION 'FAIL (iii) Bestaetigungs-Karten (agent.hitl_cards) nicht geleert';
  END IF;
  IF EXISTS (SELECT 1 FROM core.notification_state WHERE source IN ('finance', 'advisor:finance', 'onboarding', 'onboarding_nudge', 'plan_news', 'persona_sticker', 'persona_greet'))
     OR NOT EXISTS (SELECT 1 FROM core.notification_state WHERE source = 'knock')
     OR NOT EXISTS (SELECT 1 FROM core.notification_state WHERE source = 'zzskip:pipeline') THEN
    RAISE EXCEPTION 'FAIL (iii) notification_state nicht je Quelle behandelt';
  END IF;
  RAISE NOTICE 'PASS (iii) Werkszustand-Reset: %', r;
END $$;

DO $$
DECLARE r JSONB;
BEGIN
  INSERT INTO core.notification_state (source, key, state) VALUES ('plan_rollout', 'x', 'fired'), ('plan_verb_day', 'y', 'fired'), ('advisor_resume', 'p:finance:1:1', 'fired') ON CONFLICT DO NOTHING;
  INSERT INTO agent.plan_reminder_declines (domain, package, label) VALUES ('d', 'core', 'x');
  INSERT INTO agent.advisor_accepted_alerts (domain, package, metric_key, note) VALUES ('d', 'core', 'k', 'n');
  r := core.fn_reset_user_data('RESET');
  IF EXISTS (SELECT 1 FROM core.notification_state WHERE source IN ('plan_rollout', 'plan_verb_day', 'advisor_resume')) THEN RAISE EXCEPTION 'FAIL Quellen'; END IF;
  IF EXISTS (SELECT 1 FROM agent.plan_reminder_declines) THEN RAISE EXCEPTION 'FAIL Ablehnungen'; END IF;
  IF EXISTS (SELECT 1 FROM agent.advisor_accepted_alerts) THEN RAISE EXCEPTION 'FAIL bewusst so'; END IF;
END $$;

ROLLBACK;
