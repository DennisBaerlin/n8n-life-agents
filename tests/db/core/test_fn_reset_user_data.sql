-- tests/db/core/test_fn_reset_user_data.sql
-- core.fn_reset_user_data (Werkszustand) + core.fn_reset_onboarding_state (<pkg>.onboarding_state-Konvention).
--   (i)   Marker: die Soll-Menge wörtlich; keine Stammdaten-Tabelle zeigt auf eine Person oder einen Chat
--   (ii)  der Vergleich, der die Regel beweist: Stand direkt nach der Installation merken, jede Tabelle mit einer Nutzer-Zeile füllen,
--         zurücksetzen, Tabelle für Tabelle gegen den gemerkten Stand halten. Gefüllt wird aus dem Katalog heraus: Eine neue Tabelle
--         ist ohne Zutun dabei (zz_neu_* spielt sie vor). Eine Tabelle mit eigener Zeilen-Regel ändert der Test von Hand; vergisst er
--         eine, wird er rot. Register, die nur der Installer füllt, bekommen vorher je eine Zeile, die bleiben muss.
--         finance.currencies füllt die Installation und der Alltag: Nach dem Leeren schreibt das Paket seine Zeilen neu.
--         Eingebaute Erinnerung: eigener Fall am Ende, ein Update lässt eine geänderte in Ruhe, das Zurücksetzen nicht.
--         Mit --keep-data abgebautes Paket: eigener Fall am Ende, sein Init läuft nie mehr, alte Marker gelten darum nicht.
--   (iii) falscher Bestätigungs-Token -> {ok:false}, nichts gelöscht; Nummern laufen nach dem Zurücksetzen weiter
-- Alles erfunden. BEGIN...ROLLBACK -> kein Residual-State.
BEGIN;

-- ===== (i) Marker =====
DO $$
DECLARE
  v_marked   text[];
  v_expected text[] := ARRAY[
    'own-rule agent.core_contexts', 'own-rule agent.guide_onboarding_state', 'own-rule agent.monitor_triggers', 'own-rule agent.persons',
    'own-rule core.config', 'own-rule core.menu_refresh', 'own-rule core.notification_state', 'own-rule core.schedule_state',
    'own-rule core.update_requests',
    'reference agent.ai_models', 'reference core.advisors', 'reference core.app_screens',
    'reference core.app_secret', 'reference core.backup_key', 'reference core.callback_handlers', 'reference core.chat_lists',
    'reference core.context_renderers', 'reference core.context_scopes', 'reference core.context_validators', 'reference core.cron_labels',
    'reference core.help_catalog', 'reference core.monitor_acquisition_methods', 'reference core.package_registry',
    'reference core.prompt_kinds', 'reference core.protected_contexts', 'reference core.rate_providers', 'reference core.schema_version',
    'reference core.services', 'reference core.ui_languages', 'reference core.ui_personas', 'reference core.ui_texts',
    'reference estate.directive_types', 'reference estate.task_templates'];
  v_bad text;
BEGIN
  SELECT array_agg(x.m ORDER BY x.m COLLATE "C") INTO v_marked
    FROM (SELECT substring(obj_description(c.oid, 'pg_class') FROM '^lifecycle:(\S+)') || ' ' || n.nspname || '.' || c.relname AS m
            FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relkind IN ('r', 'p')) x
   WHERE x.m IS NOT NULL;
  IF v_marked IS DISTINCT FROM v_expected THEN
    RAISE EXCEPTION 'FAIL (i) Marker-Menge: zu viel %, es fehlt %',
      ARRAY(SELECT unnest(v_marked) EXCEPT SELECT unnest(v_expected)), ARRAY(SELECT unnest(v_expected) EXCEPT SELECT unnest(v_marked));
  END IF;
  SELECT string_agg(DISTINCT a.attrelid::regclass::text, ', ') INTO v_bad
    FROM pg_attribute a
   WHERE a.attnum > 0 AND a.attname IN ('person_id', 'chat_id', 'telegram_user_id')
     AND obj_description(a.attrelid, 'pg_class') LIKE 'lifecycle:reference%';
  IF v_bad IS NOT NULL THEN RAISE EXCEPTION 'FAIL (i) als Stammdaten markiert, trägt aber Personen oder Chats: %', v_bad; END IF;
  RAISE NOTICE 'PASS (i) Marker';
END $$;

-- ===== Helfer =====
-- Jede Basistabelle, die der Reset kennt.
CREATE FUNCTION pg_temp.tabellen() RETURNS TABLE (oid oid, schema text, name text, marker text) LANGUAGE sql AS $$
  SELECT c.oid, n.nspname::text, c.relname::text, COALESCE(obj_description(c.oid, 'pg_class'), '')
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
   WHERE (n.nspname IN ('agent', 'core') OR n.nspname IN (SELECT core.fn_package_schemas()))
     AND c.relkind IN ('r', 'p') AND NOT c.relispartition
$$;
-- Inhalt je Tabelle. Von einem Zeitstempel zählt nur leer, vergangen oder künftig. Die Nummer der eingebauten Erinnerung zählt nicht:
-- Das Zurücksetzen legt sie neu an, und Nummern laufen weiter.
CREATE FUNCTION pg_temp.stand() RETURNS TABLE (tbl text, zeilen jsonb) LANGUAGE plpgsql AS $$
DECLARE t record;
BEGIN
  FOR t IN SELECT * FROM pg_temp.tabellen() LOOP
    tbl := t.schema || '.' || t.name;
    EXECUTE format($q$
      SELECT COALESCE(jsonb_agg(z.j ORDER BY z.j::text), '[]'::jsonb)
        FROM (SELECT (to_jsonb(x) || COALESCE((
                       SELECT jsonb_object_agg(a.attname, CASE WHEN to_jsonb(x)->>a.attname IS NULL THEN 'leer'
                                                               WHEN (to_jsonb(x)->>a.attname)::timestamptz > now() THEN 'künftig' ELSE 'vergangen' END)
                         FROM pg_attribute a
                        WHERE a.attrelid = %s AND a.attnum > 0 AND NOT a.attisdropped AND a.atttypid = 'timestamptz'::regtype), '{}'::jsonb))
                     - CASE WHEN %s = 'agent.monitor_triggers'::regclass THEN 'id' ELSE '' END AS j
                FROM %I.%I x) z $q$, t.oid, t.oid, t.schema, t.name) INTO zeilen;
    RETURN NEXT;
  END LOOP;
END $$;
-- Eine Zeile mit irgendeinem passenden Wert je Pflichtspalte.
CREATE FUNCTION pg_temp.fuelle(p_oid oid) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_cols text; v_vals text; v_con text;
BEGIN
  FOR v_con IN SELECT conname FROM pg_constraint WHERE conrelid = p_oid AND contype = 'c' LOOP
    EXECUTE format('ALTER TABLE %s DROP CONSTRAINT %I', p_oid::regclass, v_con);
  END LOOP;
  SELECT string_agg(quote_ident(a.attname), ', '), string_agg(format('%L::%s', CASE
           WHEN t.typcategory = 'N' THEN '1' WHEN t.typcategory = 'B' THEN 'true' WHEN t.typcategory = 'D' THEN 'now'
           WHEN t.typcategory = 'T' THEN '1 day' WHEN t.typcategory = 'A' THEN '{}'
           WHEN t.typcategory = 'E' THEN (SELECT e.enumlabel FROM pg_enum e WHERE e.enumtypid = t.oid ORDER BY e.enumsortorder LIMIT 1)
           WHEN t.typname = 'jsonb' THEN '{}' WHEN t.typname = 'uuid' THEN gen_random_uuid()::text ELSE 'zz' END,
           format_type(a.atttypid, a.atttypmod)), ', ')
    INTO v_cols, v_vals
    FROM pg_attribute a JOIN pg_type t ON t.oid = a.atttypid
   WHERE a.attrelid = p_oid AND a.attnum > 0 AND NOT a.attisdropped AND a.attnotnull AND NOT a.atthasdef AND a.attidentity = '';
  EXECUTE format('INSERT INTO %s ', p_oid::regclass) || COALESCE('(' || v_cols || ') VALUES (' || v_vals || ')', 'DEFAULT VALUES');
END $$;

-- ===== (ii) + (iii) =====
DO $$
DECLARE
  r       jsonb;
  t       record;
  v_bad   text;
  v_acc   int;
  v_acc2  int;
  v_due   timestamptz;
  v_gen   bigint;
  v_note  text := (SELECT action_note FROM agent.monitor_triggers WHERE origin = 'core');
  v_owner jsonb := jsonb_build_object('person_id', 'powner', 'first_name', 'Erika', 'last_name', 'Mustermann', 'role', 'owner',
                                      'birth_date', '1980-01-01', 'language', 'ko', 'persona', 'butler', 'telegram_user_id', 900301,
                                      'as_of', to_char(CURRENT_DATE, 'YYYY-MM-DD'));
  v_meta  jsonb := jsonb_build_object('last_confirmed_at', to_char(CURRENT_DATE, 'YYYY-MM-DD'));
BEGIN
  -- Stand der Installation: Haushalt wie util_seed_owner_skeleton.sql, danach verbunden; Register (db_test seedet sie nicht).
  DELETE FROM agent.core_contexts WHERE name IN ('family', 'finance_profile');
  INSERT INTO agent.core_contexts (name, description, load_strategy, content, managed_by, package, metadata) VALUES
    ('family', 'x', 'lazy', core.fn_context_placeholder('family'), 'agent', 'core',
      jsonb_build_object('facts', jsonb_build_object('_meta', v_meta, 'persons', jsonb_build_array(v_owner)))),
    ('finance_profile', 'x', 'lazy', core.fn_context_placeholder('finance_profile'), 'agent', 'finance', '{"facts":{"persons":[]}}'),
    ('zz_instr', 'x', 'static', 'instructions', 'seed', 'core', '{}');
  INSERT INTO core.context_validators (context_name, validate_fn, package)
  VALUES ('finance_profile', 'finance.fn_validate_finance_profile', 'finance') ON CONFLICT (context_name) DO NOTHING;
  INSERT INTO core.context_scopes (context_name, scope, write_permission, package)
  VALUES ('career_profile', 'per_user', 'own_user_only', 'career') ON CONFLICT (context_name) DO NOTHING;
  INSERT INTO core.protected_contexts (context_name, package) VALUES
    ('financial_planning', 'finance'), ('career_profile', 'career'), ('family', 'core'), ('zz_instr', 'core')
  ON CONFLICT (context_name) DO NOTHING;
  INSERT INTO career.onboarding_state (section_key, ord, label, person_id) VALUES ('zz_sec', 1, 'Z', 'powner');
  INSERT INTO estate.onboarding_state (section_key, ord, label) VALUES ('zz_sec', 1, 'Z');
  INSERT INTO finance.onboarding_state (section_key, ord, label) VALUES ('zz_sec', 1, 'Z');
  INSERT INTO core.notification_state (source, key) VALUES ('app_intro', 'legacy_checked');
  INSERT INTO core.schedule_state (key, last_due_at) VALUES ('core.zz_reset', now() - interval '1 day') RETURNING last_due_at INTO v_due;
  -- Antwort auf eine Frage des Installers: Die Einstellung hat keinen Standard
  UPDATE core.config SET value = 'bayern' WHERE default_value = '';
  UPDATE core.config SET value = 'zz_bot' WHERE category = 'telegram' AND key = 'bot_username';   -- schreibt der Installer
  -- laufender Update-Auftrag: bleibt, sonst kann der Runner ihn nicht abschließen
  INSERT INTO core.update_requests (tag, requested_by, claimed_at) VALUES ('v9.9.1', 'powner', now());
  -- ein Paket, das nur fremde Daten spiegelt (Schema-Marker): bleibt ganz unberührt
  CREATE SCHEMA zzskip;
  COMMENT ON SCHEMA zzskip IS 'lifecycle:reset-skip - Test-Paket (abgeleiteter Cache)';
  CREATE TABLE zzskip.cache (id int PRIMARY KEY);
  INSERT INTO zzskip.cache (id) VALUES (1), (2);
  INSERT INTO core.package_registry (package, status) VALUES ('zzskip', 'active'), ('career', 'active'), ('estate', 'active'),
    ('finance', 'active'), ('paperless', 'active') ON CONFLICT (package) DO NOTHING;
  INSERT INTO agent.core_contexts (name, description, load_strategy, content, managed_by, package)
  VALUES ('zzskip_prompt', 'x', 'lazy', 'owner-edited prompt', 'agent', 'zzskip');
  INSERT INTO core.notification_state (source, key) VALUES ('zzskip:pipeline', '5');
  INSERT INTO core.config (category, key, value, default_value, package) VALUES ('zz_reset', 'skip', 'a', 'b', 'zzskip');
  -- neue Tabellen, die niemand eingeordnet hat
  CREATE TABLE agent.zz_neu_chat_memory (id serial PRIMARY KEY, session_id text NOT NULL, message jsonb NOT NULL);
  CREATE TABLE core.zz_neu (id serial PRIMARY KEY, person_id text NOT NULL REFERENCES agent.persons (person_id));
  CREATE TABLE finance.zz_neu (id serial PRIMARY KEY, notiz text NOT NULL);
  SET LOCAL session_replication_role = replica;
  FOR t IN SELECT p.* FROM pg_temp.tabellen() p JOIN pg_temp.stand() s ON s.tbl = p.schema || '.' || p.name
            WHERE p.marker LIKE 'lifecycle:reference%' AND s.zeilen = '[]' LOOP
    PERFORM pg_temp.fuelle(t.oid);
  END LOOP;
  SET LOCAL session_replication_role = origin;
  CREATE TEMP TABLE vorher ON COMMIT DROP AS SELECT * FROM pg_temp.stand();

  -- Nutzer-Daten: Tabellen mit eigener Zeilen-Regel von Hand, über die Trigger des Alltags
  UPDATE agent.core_contexts SET content = E'Familie\n\n## Gelernt\n\n- Notiz', metadata = jsonb_build_object('facts', jsonb_build_object(
      '_meta', v_meta, 'household', '{"shared_finances":true}'::jsonb, 'persons', jsonb_build_array(v_owner || '{"employment":"employed"}',
        '{"person_id":"ppartner","first_name":"Tom","last_name":"Mustermann","role":"owner","birth_date":"1982-01-01"}'::jsonb,
        '{"person_id":"pkind","first_name":"Lea","last_name":"Mustermann","role":"child","birth_date":"2015-01-01"}'::jsonb)))
   WHERE name = 'family';
  UPDATE agent.core_contexts SET content = 'Profil', metadata = '{"facts":{"persons":[{"person_id":"ppartner"}]}}' WHERE name = 'finance_profile';
  INSERT INTO agent.core_contexts (name, description, load_strategy, content, managed_by, package) VALUES
    ('financial_planning', 'x', 'lazy', '# Plan', 'agent', 'finance'), ('career_profile__powner', 'x', 'lazy', 'x', 'agent', 'career'),
    ('career_profile__ppartner', 'x', 'lazy', 'x', 'agent', 'career'), ('vehicles', 'x', 'lazy', 'Golf', 'agent', 'core');
  r := agent.fn_set_monitor_trigger('{"label":"household_facts_freshness","new_label":"Muster","check_interval":"1 month","acquisition_sql":"SELECT 7",
    "warn_days_before":"3","expected_unit":"zz","min_plausible":"1","max_plausible":"9","max_jump_pct":"5","action_note":"private Notiz"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL (ii) eingebaute Erinnerung nicht änderbar: %', r; END IF;
  UPDATE agent.monitor_triggers SET status = 'fired', fired_at = now(), last_checked_at = now(), last_value = 3, last_value_as_of = 'x',
         reference_value = 3, fail_streak = 2, problem_pending_at = now(), retired_by_plan_at = now(), next_check_at = now() WHERE origin = 'core';
  INSERT INTO agent.monitor_triggers (domain, label, trigger_type, acquisition_method, due_date, check_interval)
  VALUES ('general', 'zz', 'date', 'none', '2027-01-01', interval '1 day');
  INSERT INTO career.onboarding_state (section_key, ord, label, person_id) VALUES ('zz_sec', 1, 'Z', 'ppartner');
  FOR t IN SELECT * FROM pg_temp.tabellen() WHERE name IN ('onboarding_state', 'guide_onboarding_state') LOOP
    EXECUTE format('UPDATE %I.%I SET status = %L', t.schema, t.name, 'completed');
  END LOOP;
  UPDATE core.config SET value = CASE value_type WHEN 'boolean' THEN CASE value WHEN 'true' THEN 'false' ELSE 'true' END ELSE 'owner' END
   WHERE category = 'app' AND key IN ('enabled', 'audience');
  INSERT INTO core.notification_state (source, key) VALUES ('knock', '123'), ('finance', 'x'), ('advisor:finance', 'x'), ('release_update', 'v9.9.0'),
    ('app_intro', 'powner'), ('app_button', 'ready'), ('zz_neue_quelle', 'x');
  INSERT INTO core.update_requests (tag, requested_by, claimed_at, finished_at, outcome) VALUES ('v9.9.0', 'powner', now(), now(), 'succeeded');
  UPDATE core.schedule_state SET claimed_at = now(), finished_at = now(), ok = false, error_code = 'zz_failed' WHERE key = 'core.zz_reset';
  INSERT INTO finance.accounts (name, account_type, currency) VALUES ('Giro', 'cash', 'EUR') RETURNING id INTO v_acc;

  -- (iii) falscher Token -> nichts passiert
  r := core.fn_reset_user_data('reset');
  IF (r->>'ok')::boolean IS DISTINCT FROM false OR NOT EXISTS (SELECT 1 FROM finance.accounts WHERE id = v_acc) THEN
    RAISE EXCEPTION 'FAIL (iii) falscher Token: % / Konto weg?', r;
  END IF;

  -- alle übrigen: eine Zeile je Tabelle, ohne Trigger und FKs
  SET LOCAL session_replication_role = replica;
  FOR t IN SELECT p.* FROM pg_temp.tabellen() p JOIN vorher v ON v.tbl = p.schema || '.' || p.name JOIN pg_temp.stand() s ON s.tbl = v.tbl
            WHERE p.marker NOT LIKE 'lifecycle:reference%' AND p.schema <> 'zzskip' AND s.zeilen = v.zeilen LOOP
    PERFORM pg_temp.fuelle(t.oid);
  END LOOP;
  SET LOCAL session_replication_role = origin;
  SELECT string_agg(v.tbl, ', ' ORDER BY v.tbl) INTO v_bad
    FROM vorher v JOIN pg_temp.stand() s ON s.tbl = v.tbl JOIN pg_temp.tabellen() p ON p.schema || '.' || p.name = v.tbl
   WHERE p.marker NOT LIKE 'lifecycle:reference%' AND p.schema <> 'zzskip' AND s.zeilen = v.zeilen;
  IF v_bad IS NOT NULL THEN RAISE EXCEPTION 'FAIL (ii) der Test hat keine Nutzer-Zeile in: %', v_bad; END IF;

  SELECT requested_gen INTO v_gen FROM core.menu_refresh;
  r := core.fn_reset_user_data('RESET');
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR r->'skipped' <> '["zzskip"]' THEN RAISE EXCEPTION 'FAIL (ii) Reset: %', r; END IF;
  SELECT string_agg(v.tbl, ', ' ORDER BY v.tbl) || E'\n' || string_agg(format(E'%s\n  vorher  %s\n  nachher %s', v.tbl, left(v.zeilen::text, 900), left(s.zeilen::text, 900)), E'\n')
    INTO v_bad
    FROM vorher v FULL JOIN pg_temp.stand() s ON s.tbl = v.tbl
   WHERE s.zeilen IS DISTINCT FROM v.zeilen AND v.tbl <> 'core.menu_refresh';
  IF v_bad IS NOT NULL THEN RAISE EXCEPTION 'FAIL (ii) nach dem Zurücksetzen nicht wie nach der Installation: %', v_bad; END IF;
  IF EXISTS (SELECT 1 FROM agent.monitor_triggers WHERE next_check_at <> now() + check_interval) THEN
    RAISE EXCEPTION 'FAIL (ii) eingebaute Erinnerung: nächste Prüfung nicht einen Rhythmus nach dem Zurücksetzen'; END IF;
  IF NOT EXISTS (SELECT 1 FROM core.menu_refresh WHERE requested_gen > greatest(v_gen, done_gen)) THEN
    RAISE EXCEPTION 'FAIL (ii) kein Auftrag für das Menü oder Nummer zurückgesprungen'; END IF;
  IF (SELECT last_due_at FROM core.schedule_state WHERE key = 'core.zz_reset') <= v_due THEN
    RAISE EXCEPTION 'FAIL (ii) der Zeitplan holt nach dem Zurücksetzen alte Termine nach'; END IF;
  RAISE NOTICE 'PASS (ii) % Tabellen wie nach der Installation: %', (SELECT count(*) FROM vorher), r;

  -- Bestand mit zwei eingebauten Erinnerungen (umbenannt und durch ein Update noch einmal angelegt): Es bleibt eine.
  UPDATE agent.monitor_triggers SET label = 'Muster', action_note = 'private Notiz';
  INSERT INTO agent.monitor_triggers (domain, label, trigger_type, acquisition_method, acquisition_spec, check_interval, action_note, origin)
  VALUES ('general', 'household_facts_freshness', 'recurring_info', 'sql', '{"query":"SELECT 1"}', interval '1 year', 'zz', 'core');
  PERFORM core.fn_reset_user_data('RESET');
  SELECT string_agg(label || ': ' || COALESCE(action_note, 'leer'), ', ') INTO v_bad FROM agent.monitor_triggers;
  IF v_bad IS DISTINCT FROM 'household_facts_freshness: ' || v_note THEN RAISE EXCEPTION 'FAIL (ii) eingebaute Erinnerung doppelt: %', v_bad; END IF;

  INSERT INTO finance.accounts (name, account_type, currency) VALUES ('Neu', 'cash', 'EUR') RETURNING id INTO v_acc2;
  IF v_acc2 <= v_acc THEN RAISE EXCEPTION 'FAIL (iii) Nummern beginnen von vorn (% <= %): CONTINUE IDENTITY verletzt', v_acc2, v_acc; END IF;
  RAISE NOTICE 'PASS (iii) falscher Token, laufende Nummern';
END $$;

ROLLBACK;

-- ===== (ii) eingebaute Erinnerung: Ein Update (agent.monitor_init.sql ruft dieselbe fn) lässt sie, wie der Nutzer sie will =====
BEGIN;
DO $$
DECLARE
  v_inst jsonb;
  v_user jsonb;
  v_now  jsonb;
  r      jsonb;
BEGIN
  SELECT to_jsonb(m) - 'id' INTO v_inst FROM agent.monitor_triggers m WHERE m.origin = 'core';
  IF v_inst->>'action_note' IS NULL THEN RAISE EXCEPTION 'FAIL (ii) Voraussetzung: die Installation schreibt keinen Hinweistext'; END IF;
  PERFORM agent.fn_seed_monitor_triggers();
  r := agent.fn_set_monitor_trigger('{"label":"household_facts_freshness","new_label":"Muster","action_note":"private Notiz","status":"disabled"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL (ii) eingebaute Erinnerung nicht änderbar: %', r; END IF;
  SELECT jsonb_agg(to_jsonb(m)) INTO v_user FROM agent.monitor_triggers m;
  PERFORM agent.fn_seed_monitor_triggers();
  SELECT jsonb_agg(to_jsonb(m)) INTO v_now FROM agent.monitor_triggers m;
  IF v_now IS DISTINCT FROM v_user OR jsonb_array_length(v_now) <> 1 OR v_now->0->>'label' <> 'Muster' THEN
    RAISE EXCEPTION 'FAIL (ii) ein Update ändert oder verdoppelt die Erinnerung des Nutzers: %', v_now; END IF;
  FOR i IN 1..2 LOOP
    PERFORM core.fn_reset_user_data('RESET');
    SELECT jsonb_agg(to_jsonb(m) - 'id') INTO v_now FROM agent.monitor_triggers m;
    IF v_now IS DISTINCT FROM jsonb_build_array(v_inst || jsonb_build_object('created_at', now(), 'updated_at', now(),
         'next_check_at', now() + interval '1 year')) THEN
      RAISE EXCEPTION 'FAIL (ii) Erinnerung nach Reset % nicht wie nach der Installation: % statt %', i, v_now, v_inst; END IF;
  END LOOP;
  RAISE NOTICE 'PASS (ii) eingebaute Erinnerung: Update lässt sie, Reset stellt sie her';
END $$;
ROLLBACK;

-- ===== (ii) finance.currencies: Ein Update lässt die benutzten Währungen stehen, nach dem Reset sind es die der Installation =====
BEGIN;
DO $$
DECLARE
  v_inst jsonb := (SELECT jsonb_agg(to_jsonb(c) ORDER BY c.code) FROM finance.currencies c);
  v_now  jsonb;
BEGIN
  PERFORM finance.fn_upsert_fx_rates('{"rates": {"CHF": 0.95}}');
  PERFORM finance.fn_ensure_currency('SEK');
  PERFORM finance.fn_seed_reference_data();
  IF NOT EXISTS (SELECT 1 FROM finance.currencies WHERE code = 'CHF') THEN RAISE EXCEPTION 'FAIL (ii) ein Update entfernt benutzte Währungen'; END IF;
  PERFORM core.fn_reset_user_data('RESET');
  SELECT jsonb_agg(to_jsonb(c) ORDER BY c.code) INTO v_now FROM finance.currencies c;
  IF v_now IS DISTINCT FROM v_inst THEN RAISE EXCEPTION 'FAIL (ii) Währungen nach dem Reset % statt %', v_now, v_inst; END IF;
  -- wie auf einer frischen Installation: Der nächste Abruf ist fällig und schreibt wieder.
  PERFORM finance.fn_upsert_fx_rates('{"rates": {"CHF": 0.95}}');
  IF (SELECT count(*) FROM finance.fx_rates) <> 1 THEN RAISE EXCEPTION 'FAIL (ii) kein Kurs-Abruf nach dem Reset möglich'; END IF;
  RAISE NOTICE 'PASS (ii) Währungen wie nach der Installation, Kurs-Abruf läuft weiter';
END $$;
ROLLBACK;

-- ===== (ii) mit --keep-data abgebautes Paket: Marker eines alten Standes halten nichts zurück =====
BEGIN;
DO $$
DECLARE
  r     jsonb;
  v_bad text;
BEGIN
  DELETE FROM core.package_registry WHERE package IN ('finance', 'paperless');
  COMMENT ON TABLE finance.currencies IS 'lifecycle:reference - alter Stand';
  COMMENT ON TABLE finance.fx_rates   IS 'lifecycle:reference - alter Stand';
  COMMENT ON SCHEMA paperless IS 'lifecycle:reset-skip - alter Stand';
  PERFORM finance.fn_upsert_fx_rates('{"rates": {"CHF": 0.95}}');
  IF NOT EXISTS (SELECT 1 FROM finance.fx_rates) THEN RAISE EXCEPTION 'FAIL (ii) Voraussetzung: kein Kurs geschrieben'; END IF;
  r := core.fn_reset_user_data('RESET');
  SELECT string_agg(x.was, ', ') INTO v_bad
    FROM (SELECT 'Kurs ' || f.quote_currency AS was FROM finance.fx_rates f
          UNION ALL SELECT 'Währung ' || c.code FROM finance.currencies c WHERE c.code = 'CHF'
          UNION ALL SELECT 'ausgelassen ' || s FROM jsonb_array_elements_text(r->'skipped') s) x;
  IF v_bad IS NOT NULL THEN RAISE EXCEPTION 'FAIL (ii) abgebautes Paket behält: %', v_bad; END IF;
  RAISE NOTICE 'PASS (ii) abgebautes Paket: alte Marker gelten nicht';
END $$;
ROLLBACK;
