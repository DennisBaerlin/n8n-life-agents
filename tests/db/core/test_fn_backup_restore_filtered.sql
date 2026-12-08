-- tests/db/core/test_fn_backup_restore_filtered.sql
-- core.fn_backup_restore_filtered stellt die zwei zeilen-gefilterten geteilten
-- agent-Tabellen wieder her, die pg_restore (Bulk) nicht zeilengenau behandeln kann:
--   * agent.core_contexts (managed_by='agent' = PII: family/finance_profile/financial_planning)
--     -> UPDATE-statt-DELETE (Protect-Trigger blockt DELETE), family vor den persons[]-Kontexten
--        (bidirektionaler Validator), Phase 0 (deren Live-persons leeren nur fuer Kontexte, die das
--        Bundle mitbringt — generisch, TEST 4).
--   * agent.monitor_triggers (origin='user') -> DELETE origin='user' (observations CASCADE)
--     + Fresh-id-Insert (kein UNIQUE(domain,lower(label))-Bruch gegen bestehende user-Zeilen).
-- Atomar via die aufrufende TX (SECURITY INVOKER, RAISE -> Rollback). Getestet in BEGIN..ROLLBACK.
BEGIN;

DO $$
DECLARE
  v_payload   JSONB;
  v_result    JSONB;
  v_cc        JSONB;
  v_mt        JSONB;
  v_old_trig  INT;
  v_blocked   BOOLEAN := false;
BEGIN
  -- ============================================================
  -- Fixtures: Live-DB-Vorzustand (wie nach einem frischen Install: family-Skelett +
  -- ein vorhandener user-Trigger mit demselben (domain,label) wie im "Bundle" = UNIQUE-Falle).
  -- db_test hat kein seed_data -> Registry-Zeilen + family selbst seeden.
  -- ============================================================
  -- family (managed+protected) LIVE, mit Erika + Lisa
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, managed_by, package, metadata)
  VALUES ('family', 'live fixture', NULL, 'lazy', E'## Family\nLive body.', 'agent', 'core',
          jsonb_build_object('render_fn','fn_household_context',
            'facts', jsonb_build_object(
              'persons', jsonb_build_array(
                jsonb_build_object('person_id','erika','first_name','Erika','last_name','Mustermann',
                                   'role','owner','birth_date','1980-05-20','as_of','2026-06-11')),
              'household', jsonb_build_object('shared_finances', true))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata, managed_by = EXCLUDED.managed_by, package = EXCLUDED.package;
  INSERT INTO core.protected_contexts (context_name, package) VALUES ('family', 'core') ON CONFLICT DO NOTHING;
  -- finance_profile LIVE mit einer Person, die das Bundle (s.u.) nicht mehr kennt -> ohne Phase-0
  -- wuerde der family-Restore (nur erika) den Validator gegen die Live-finance_profile-Referenz brechen.
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, managed_by, package, metadata)
  VALUES ('finance_profile', 'live fixture', NULL, 'lazy', 'Live finance profile.', 'agent', 'finance',
          jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
            jsonb_build_object('person_id','erika','steuerklasse',1)))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata, managed_by = EXCLUDED.managed_by, package = EXCLUDED.package;
  INSERT INTO core.protected_contexts (context_name, package) VALUES ('finance_profile', 'finance') ON CONFLICT DO NOTHING;
  -- ein vorhandener user-Trigger mit (domain='general', label='__rt watch') -> Bundle traegt denselben
  INSERT INTO agent.monitor_triggers (domain, label, trigger_type, acquisition_method, check_interval, origin)
  VALUES ('general', '__rt watch', 'recurring_info', 'none', interval '30 days', 'user')
  RETURNING id INTO v_old_trig;
  -- ein core-Trigger (origin='core') muss den Restore ueberleben (nur user-Zeilen werden gewipt)
  INSERT INTO agent.monitor_triggers (domain, label, trigger_type, acquisition_method, check_interval, origin)
  VALUES ('general', '__rt core seed', 'recurring_info', 'none', interval '30 days', 'core')
  ON CONFLICT DO NOTHING;

  -- ============================================================
  -- "Bundle"-Payload: gefilterte Zeilen wie der CLI-Export sie liefert
  --   core_contexts: family (nur erika) + finance_profile (nur erika) + ein neuer managed Context
  --   monitor_triggers: ein user-Trigger mit demselben (domain,label) wie der Live-Trigger
  -- ============================================================
  v_cc := jsonb_build_array(
    jsonb_build_object('name','family','description','restored','agent_name',NULL,'load_strategy','lazy',
      'content',E'## Family\nRestored body.','managed_by','agent','package','core',
      'metadata', jsonb_build_object('render_fn','fn_household_context',
        'facts', jsonb_build_object(
          'persons', jsonb_build_array(
            jsonb_build_object('person_id','erika','first_name','Erika','last_name','Mustermann',
                               'role','owner','birth_date','1980-05-20','as_of','2026-06-11')),
          'household', jsonb_build_object('shared_finances', true)))),
    jsonb_build_object('name','finance_profile','description','restored','agent_name',NULL,'load_strategy','lazy',
      'content','Restored finance profile.','managed_by','agent','package','finance',
      'metadata', jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
        jsonb_build_object('person_id','erika','steuerklasse',3)))))
  );
  -- monitor-Payload realistisch wie der CLI-Export: volle Zeile(n) via to_jsonb (alle Spalten inkl.
  -- NOT-NULL-Defaults wie warn_days_before — jsonb_populate_recordset wendet keine Spalten-Defaults an,
  -- daher muss das Bundle vollstaendig sein; pg_dump/\copy liefert das so). Selber (domain,label) wie der
  -- Live-Trigger -> testet die UNIQUE-Kollisions-Vermeidung (Wipe origin='user' vor Fresh-id-Insert).
  SELECT jsonb_agg(to_jsonb(t)) INTO v_mt FROM agent.monitor_triggers t WHERE t.origin = 'user';
  v_payload := jsonb_build_object('agent.core_contexts', v_cc, 'agent.monitor_triggers', v_mt);

  -- ============================================================
  -- TEST 1: Restore laeuft sauber durch (Protect-Trigger blockt NICHT, Validator-Order haelt)
  -- ============================================================
  v_result := core.fn_backup_restore_filtered(v_payload);
  IF (v_result->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL restore_filtered [ok]: %', v_result;
  END IF;

  -- family ueberlebt (per UPDATE ersetzt, nie geloescht) + neuer Content drin
  IF (SELECT content FROM agent.core_contexts WHERE name = 'family') NOT LIKE '%Restored body.%' THEN
    RAISE EXCEPTION 'FAIL restore_filtered [family nicht per UPDATE ersetzt]';
  END IF;
  IF (SELECT content FROM agent.core_contexts WHERE name = 'finance_profile') NOT LIKE '%Restored finance profile.%' THEN
    RAISE EXCEPTION 'FAIL restore_filtered [finance_profile nicht ersetzt]';
  END IF;
  -- direkter DELETE auf family bleibt geblockt (Protect-Trigger intakt)
  BEGIN
    DELETE FROM agent.core_contexts WHERE name = 'family';
  EXCEPTION WHEN OTHERS THEN v_blocked := true;  -- erwartet: Trigger blockt
  END;
  IF NOT v_blocked THEN
    RAISE EXCEPTION 'FAIL restore_filtered [DELETE-Protection: family loeschbar trotz Registry]';
  END IF;

  -- genau ein user-Trigger '__rt watch' (alter gewipt, neuer fresh-id) -> kein UNIQUE-Bruch
  IF (SELECT COUNT(*) FROM agent.monitor_triggers WHERE origin='user' AND label='__rt watch') <> 1 THEN
    RAISE EXCEPTION 'FAIL restore_filtered [monitor user-Trigger count != 1]: %',
      (SELECT COUNT(*) FROM agent.monitor_triggers WHERE origin='user' AND label='__rt watch');
  END IF;
  -- Fresh-id: der wiederhergestellte Trigger traegt eine NEUE id (alter gewipt)
  IF EXISTS (SELECT 1 FROM agent.monitor_triggers WHERE id = v_old_trig) THEN
    RAISE EXCEPTION 'FAIL restore_filtered [monitor: alte user-id % nicht gewipt]', v_old_trig;
  END IF;
  -- core-Trigger ueberlebt (nur user gewipt)
  IF NOT EXISTS (SELECT 1 FROM agent.monitor_triggers WHERE origin='core' AND label='__rt core seed') THEN
    RAISE EXCEPTION 'FAIL restore_filtered [core-Trigger faelschlich gewipt]';
  END IF;
  RAISE NOTICE 'PASS fn_backup_restore_filtered [M1 family UPDATE+Protect, M2 Order/Phase-0, M3 monitor fresh-id/UNIQUE]';

  -- ============================================================
  -- TEST 2: Counts in der Rueckgabe
  -- ============================================================
  IF (v_result->>'core_contexts')::int <> 2 OR (v_result->>'monitor_triggers')::int <> 1 THEN
    RAISE EXCEPTION 'FAIL restore_filtered [counts]: %', v_result;
  END IF;
  RAISE NOTICE 'PASS fn_backup_restore_filtered [Counts: core_contexts=2, monitor_triggers=1]';

  -- ============================================================
  -- TEST 3: leeres/teilweises Payload ist tolerant (kein Key -> kein Wipe/Insert)
  -- ============================================================
  v_result := core.fn_backup_restore_filtered('{}'::jsonb);
  IF (v_result->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL restore_filtered [empty payload]: %', v_result;
  END IF;
  -- family unangetastet, user-Trigger nicht gewipt (kein monitor-Key im Payload)
  IF (SELECT COUNT(*) FROM agent.monitor_triggers WHERE origin='user' AND label='__rt watch') <> 1 THEN
    RAISE EXCEPTION 'FAIL restore_filtered [empty payload hat monitor-Zeilen veraendert]';
  END IF;
  RAISE NOTICE 'PASS fn_backup_restore_filtered [leeres Payload: kein Wipe ohne Key]';
END $$;

-- ============================================================
-- TEST 4: Phase 0 generisch fuer jeden persons[]-Kontext (nicht nur finance_profile)
--   Live: family {erika, tom} + ein 2. persons-Kontext, der tom referenziert. Bundle: family nur {erika} +
--   eine aeltere Fassung des 2. Kontexts ohne persons. Ohne generisches Phase 0 blockte die Live-Referenz auf
--   tom den family-Restore (Waisen-Pruefung); die Bedingung haengt an der Live-Zeile, nicht an der Bundle-Zeile.
-- ============================================================
DO $$
DECLARE
  v_result JSONB;
BEGIN
  UPDATE agent.core_contexts SET metadata = jsonb_set(metadata, '{facts,persons}', jsonb_build_array(
      jsonb_build_object('person_id','erika','first_name','Erika','last_name','Mustermann','role','owner','birth_date','1980-05-20'),
      jsonb_build_object('person_id','tom','first_name','Tom','last_name','Mustermann','role','child','birth_date','2015-01-01')))
  WHERE name = 'family';
  INSERT INTO agent.core_contexts (name, description, load_strategy, content, managed_by, package, metadata)
  VALUES ('__test_persons_ctx__', 'live', 'lazy', 'live body', 'agent', 'core',
          jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
            jsonb_build_object('person_id','tom','note','x')))));

  v_result := core.fn_backup_restore_filtered(jsonb_build_object('agent.core_contexts', jsonb_build_array(
    jsonb_build_object('name','family','description','restored','agent_name',NULL,'load_strategy','lazy',
      'content','## Family','managed_by','agent','package','core',
      'metadata', jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
        jsonb_build_object('person_id','erika','first_name','Erika','last_name','Mustermann','role','owner','birth_date','1980-05-20'))))),
    jsonb_build_object('name','__test_persons_ctx__','description','restored','agent_name',NULL,'load_strategy','lazy',
      'content','old body','managed_by','agent','package','core','metadata','{}'::jsonb))));
  IF (v_result->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL restore_filtered [generic phase 0]: %', v_result;
  END IF;
  IF (SELECT content FROM agent.core_contexts WHERE name = '__test_persons_ctx__') IS DISTINCT FROM 'old body' THEN
    RAISE EXCEPTION 'FAIL restore_filtered [generic phase 0]: 2. Kontext nicht ersetzt';
  END IF;
  RAISE NOTICE 'PASS fn_backup_restore_filtered [Phase 0 generisch: Live-Referenz eines 2. persons-Kontexts blockt den Restore nicht]';
END $$;

-- ============================================================
-- TEST 5: Backup aus der Zeit vor der Sprach-Normierung (core:V027) — family traegt Freitext-Sprachen
--   ('Deutsch', 'English', 'fr'). Der Restore normalisiert sie (agent.fn_normalize_person_languages) statt am
--   Validator (language nur aus core.ui_languages) zu scheitern: Owner -> de, Mitglied en, Unbekanntes faellt weg.
-- ============================================================
DO $$
DECLARE
  v_result JSONB;
  v_p      JSONB;
BEGIN
  v_result := core.fn_backup_restore_filtered(jsonb_build_object('agent.core_contexts', jsonb_build_array(
    jsonb_build_object('name','family','description','restored','agent_name',NULL,'load_strategy','lazy',
      'content','## Family','managed_by','agent','package','core',
      'metadata', jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
        jsonb_build_object('person_id','erika','first_name','Erika','last_name','Mustermann','role','owner',
                           'birth_date','1980-05-20','language','Deutsch'),
        jsonb_build_object('person_id','nora','first_name','Nora','last_name','Mustermann','role','child',
                           'birth_date','2010-01-01','language','English'),
        jsonb_build_object('person_id','tom','first_name','Tom','last_name','Mustermann','role','child',
                           'birth_date','2015-01-01','language','fr'))))))));
  IF (v_result->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL restore_filtered [Alt-Sprachen]: %', v_result;
  END IF;
  SELECT metadata->'facts'->'persons' INTO v_p FROM agent.core_contexts WHERE name = 'family';
  IF v_p->0->>'language' IS DISTINCT FROM 'de' OR v_p->1->>'language' IS DISTINCT FROM 'en'
     OR (v_p->2) ? 'language' THEN
    RAISE EXCEPTION 'FAIL restore_filtered [Alt-Sprachen nicht normalisiert]: %', v_p;
  END IF;
  RAISE NOTICE 'PASS fn_backup_restore_filtered [Alt-Backup mit Freitext-Sprachen wird normalisiert]';
END $$;

-- ============================================================
-- TEST 6: Bundle mit unbekannter Persona ('pirate', z. B. aus einer neueren Version) bzw. 'neutral' — der
--   Restore verwirft nur diesen Key, bekannte Personas bleiben, der family-Restore scheitert nicht am Validator.
-- ============================================================
DO $$
DECLARE
  v_result JSONB;
  v_p      JSONB;
BEGIN
  v_result := core.fn_backup_restore_filtered(jsonb_build_object('agent.core_contexts', jsonb_build_array(
    jsonb_build_object('name','family','description','restored','agent_name',NULL,'load_strategy','lazy',
      'content','## Family','managed_by','agent','package','core',
      'metadata', jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
        jsonb_build_object('person_id','erika','first_name','Erika','last_name','Mustermann','role','owner',
                           'birth_date','1980-05-20','language','de','persona','butler'),
        jsonb_build_object('person_id','nora','first_name','Nora','last_name','Mustermann','role','partner',
                           'birth_date','1985-01-01','language','en','persona','pirate'),
        jsonb_build_object('person_id','tom','first_name','Tom','last_name','Mustermann','role','child',
                           'birth_date','2015-01-01','persona','neutral'))))))));
  IF (v_result->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL restore_filtered [unbekannte Persona]: %', v_result;
  END IF;
  SELECT metadata->'facts'->'persons' INTO v_p FROM agent.core_contexts WHERE name = 'family';
  IF v_p->0->>'persona' IS DISTINCT FROM 'butler' OR (v_p->1) ? 'persona' OR (v_p->2) ? 'persona'
     OR v_p->1->>'language' IS DISTINCT FROM 'en' THEN
    RAISE EXCEPTION 'FAIL restore_filtered [Persona nicht bereinigt]: %', v_p;
  END IF;
  RAISE NOTICE 'PASS fn_backup_restore_filtered [unbekannte/neutral-Persona verworfen, bekannte bleibt]';
END $$;

-- Kostenverlauf und Hinweis-Merker (core.llm_usage, core.notification_state).
DO $$
DECLARE v_result jsonb; v_n int;
BEGIN
  DELETE FROM core.llm_usage; DELETE FROM core.notification_state;
  -- Ziel: eine eigene Kosten-Zeile, ein Installations-Merker dieses Bots, ein Nutzer-Merker, der nach der Sicherung kam.
  INSERT INTO core.llm_usage (id, ts, model, input_tokens) VALUES ('1763000000000-aaaaaa-000001', now(), 'm', 7);
  INSERT INTO core.notification_state (source, key, state) VALUES ('app_button', 'ready', 'fired'), ('app_intro', 'legacy_checked', 'fired'),
                                                                  ('plan_news', 'spaeter', 'fired');
  IF NOT core.fn_notify_installation_source('app_button', 'ready') OR NOT core.fn_notify_installation_source('app_intro', 'legacy_checked')
     OR core.fn_notify_installation_source('app_intro', '4711') OR core.fn_notify_installation_source('plan_news', 'x') THEN
    RAISE EXCEPTION 'FAIL notify-Quellen [Zuordnung Installation/Nutzer]'; END IF;

  -- Alte Sicherung ohne die Teile: beide Tabellen bleiben unberuehrt.
  v_result := core.fn_backup_restore_filtered('{}'::jsonb);
  IF (SELECT count(*) FROM core.llm_usage) <> 1 OR (SELECT count(*) FROM core.notification_state) <> 3 THEN
    RAISE EXCEPTION 'FAIL restore_filtered [alte Sicherung leert neue Tabellen]'; END IF;
  RAISE NOTICE 'PASS fn_backup_restore_filtered [alte Sicherung: llm_usage/notification_state unberuehrt]';

  v_result := core.fn_backup_restore_filtered(jsonb_build_object(
    'core.llm_usage', jsonb_build_array(
       jsonb_build_object('id', '1762000000000-bbbbbb-000001', 'ts', '2026-11-01T10:00:00Z', 'wf', NULL, 'model', 'm', 'keepalive', false, 'status', 200,
         'input_tokens', 3, 'cache_creation_input_tokens', 0, 'ephemeral_1h_input_tokens', 0, 'cache_read_input_tokens', 0, 'output_tokens', 1,
         'web_search_requests', 0, 'imported_at', '2026-11-01T11:00:00Z'),
       jsonb_build_object('id', '1763000000000-aaaaaa-000001', 'ts', '2026-11-02T10:00:00Z', 'wf', NULL, 'model', 'm', 'keepalive', false, 'status', 200,
         'input_tokens', 99, 'cache_creation_input_tokens', 0, 'ephemeral_1h_input_tokens', 0, 'cache_read_input_tokens', 0, 'output_tokens', 1,
         'web_search_requests', 0, 'imported_at', '2026-11-02T11:00:00Z')),
    'core.notification_state', jsonb_build_array(
       jsonb_build_object('source', 'app_intro', 'key', '4711', 'state', 'fired', 'last_fired_at', NULL, 'expires_at', NULL, 'updated_at', '2026-11-01T10:00:00Z'),
       jsonb_build_object('source', 'plan_news', 'key', 'alt', 'state', 'fired', 'last_fired_at', NULL, 'expires_at', NULL, 'updated_at', '2026-11-01T10:00:00Z'))));
  IF (v_result->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL restore_filtered [neue Teile ok] %', v_result; END IF;
  IF (SELECT count(*) FROM core.llm_usage) <> 2 OR (SELECT input_tokens FROM core.llm_usage WHERE id = '1763000000000-aaaaaa-000001') <> 7 THEN
    RAISE EXCEPTION 'FAIL restore_filtered [llm_usage nicht zusammengefuehrt]'; END IF;
  RAISE NOTICE 'PASS fn_backup_restore_filtered [llm_usage zusammengefuehrt, vorhandene Zeile bleibt]';
  SELECT count(*) INTO v_n FROM core.notification_state;
  IF v_n <> 4 OR NOT EXISTS (SELECT 1 FROM core.notification_state WHERE source = 'app_button' AND key = 'ready')
     OR NOT EXISTS (SELECT 1 FROM core.notification_state WHERE source = 'app_intro' AND key = '4711')
     OR EXISTS (SELECT 1 FROM core.notification_state WHERE source = 'plan_news' AND key = 'spaeter') THEN
    RAISE EXCEPTION 'FAIL restore_filtered [notification_state: Installation bleibt, Nutzer = Sicherung] n=%', v_n; END IF;
  RAISE NOTICE 'PASS fn_backup_restore_filtered [notification_state ohne Installations-Merker ersetzt]';
END $$;

-- Sicherung von vor core:V041: ein Absturz-Waechter mit Sprung-Grenze kommt ohne Grenze zurueck (Regel
-- monitor_triggers_drawdown_no_jump), statt den ganzen Restore per check_violation zurueckzurollen.
DO $$
DECLARE v_result jsonb; v_row jsonb;
BEGIN
  -- Bundle-Zeile wie fn_backup_export sie schreibt (alle Spalten), dann mit der vor V041 moeglichen Sprung-Grenze
  INSERT INTO agent.monitor_triggers (domain, label, trigger_type, acquisition_method, acquisition_spec, drawdown_pct,
                                      expected_unit, check_interval, origin)
  VALUES ('__rt', '__rt dd alt', 'drawdown', 'web_search', '{"prompt":"Beispiel-Index Schlusskurs in EUR"}'::jsonb, 20,
          'EUR', interval '1 day', 'user');
  SELECT to_jsonb(t) || jsonb_build_object('max_jump_pct', 5) INTO v_row FROM agent.monitor_triggers t WHERE t.label = '__rt dd alt';
  BEGIN
    v_result := core.fn_backup_restore_filtered(jsonb_build_object('agent.monitor_triggers', jsonb_build_array(v_row)));
  EXCEPTION WHEN check_violation THEN
    RAISE EXCEPTION 'FAIL fn_backup_restore_filtered [Alt-Bundle drawdown+max_jump_pct -> check_violation: %]', SQLERRM;
  END;
  IF (SELECT max_jump_pct FROM agent.monitor_triggers WHERE label = '__rt dd alt') IS NOT NULL
     OR (SELECT count(*) FROM agent.monitor_triggers WHERE label = '__rt dd alt') <> 1 THEN
    RAISE EXCEPTION 'FAIL fn_backup_restore_filtered [Alt-Bundle drawdown: Zeile fehlt oder traegt noch max_jump_pct]'; END IF;
  RAISE NOTICE 'PASS fn_backup_restore_filtered [Alt-Bundle: Absturz-Waechter ohne Sprung-Grenze uebernommen]';
END $$;

-- Eine spaeter ergaenzte Spalte an core_contexts reist mit der Sicherung: der Wert kommt beim Ueberschreiben und beim Anlegen
-- zurueck. Fehlt der Schluessel (aeltere Sicherung), bleibt der Wert des Ziels bzw. greift der Spalten-Standard.
ALTER TABLE agent.core_contexts ADD COLUMN __rt_extra text NOT NULL DEFAULT 'standard';
DO $$
DECLARE v_created timestamptz; v_got text;
  v_row jsonb := jsonb_build_object('description','restored','agent_name',NULL,'load_strategy','lazy','content','body',
                                    'managed_by','agent','package','core','metadata','{}'::jsonb,
                                    'created_at','2000-01-01T00:00:00Z','updated_at','2000-01-01T00:00:00Z');
BEGIN
  INSERT INTO agent.core_contexts (name, description, content, managed_by, __rt_extra) VALUES
    ('__rt_upd', 'live', 'live', 'agent', 'alt'), ('__rt_keep', 'live', 'live', 'agent', 'bleibt');
  SELECT created_at INTO v_created FROM agent.core_contexts WHERE name = '__rt_upd';

  PERFORM core.fn_backup_restore_filtered(jsonb_build_object('agent.core_contexts', jsonb_build_array(
    v_row || '{"name":"__rt_upd","__rt_extra":"gesichert"}',
    v_row || '{"name":"__rt_keep"}',
    v_row || '{"name":"__rt_new","__rt_extra":"gesichert neu"}',
    v_row || '{"name":"__rt_new_old"}')));

  SELECT string_agg(name || '=' || __rt_extra, ', ' ORDER BY name COLLATE "C") INTO v_got
    FROM agent.core_contexts WHERE name LIKE '\_\_rt\_%';
  IF v_got IS DISTINCT FROM '__rt_keep=bleibt, __rt_new=gesichert neu, __rt_new_old=standard, __rt_upd=gesichert' THEN
    RAISE EXCEPTION 'FAIL fn_backup_restore_filtered [neue Spalte an core_contexts]: %', v_got; END IF;
  -- Zeitstempel kommen nicht aus der Sicherung.
  IF (SELECT created_at FROM agent.core_contexts WHERE name = '__rt_upd') IS DISTINCT FROM v_created
     OR EXISTS (SELECT 1 FROM agent.core_contexts WHERE name LIKE '\_\_rt\_%' AND created_at < '2001-01-01') THEN
    RAISE EXCEPTION 'FAIL fn_backup_restore_filtered [created_at aus der Sicherung uebernommen]'; END IF;
  RAISE NOTICE 'PASS fn_backup_restore_filtered [neue Spalte an core_contexts wird eingespielt]';
END $$;

ROLLBACK;
