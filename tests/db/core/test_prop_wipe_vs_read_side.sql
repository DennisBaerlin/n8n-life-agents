-- tests/db/core/test_prop_wipe_vs_read_side.sql
-- Eigenschafts-Test der Alles-Loescher des Hosts: nach dem Lauf zeigen die Lese-Seiten den Stand von vor dem Befuellen.
--   W1 agent.fn_clear_e2e_data: Testdaten dazu, aufraeumen = Ausgangsstand; mit Lauf-Kennung bleibt der andere Lauf stehen
--   W2 core.fn_reset_user_data: Nutzerdaten dazu, Reset = Stand nach dem ersten Reset; Stammdaten und Einstellungen bleiben
--   W3 core.fn_backup_restore_filtered: Sicherung, aendern, einspielen = Stand der Sicherung; leere Listen raeumen nur
--      Nutzer-Zeilen
--   W4 core.fn_pkg_purge_data: Paket-Zeilen dazu, entfernen = Ausgangsstand
-- Namen und Werte erfunden. Jeder Block rollt sich selbst zurueck.
BEGIN;

INSERT INTO core.config (package, category, key, value) VALUES
  ('core', 'general', 'reminders_from', '0'), ('core', 'general', 'reminders_until', '24')
ON CONFLICT (category, key) DO UPDATE SET value = excluded.value;
INSERT INTO agent.core_contexts (name, description, load_strategy, content, managed_by, package, metadata)
VALUES ('family', 'Eigenschaft', 'lazy', E'## Haushalt', 'agent', 'core', jsonb_build_object('facts', jsonb_build_object('persons',
  jsonb_build_array(jsonb_build_object('person_id','mia','first_name','Mia','last_name','Test','role','owner','birth_date','1980-05-20','language','en')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata, managed_by = excluded.managed_by, content = excluded.content;

-- Was die Lese-Seiten des Hosts zeigen, ohne laufende Nummern und Zeitstempel.
CREATE FUNCTION pg_temp.sicht() RETURNS text LANGUAGE sql AS $f$
  SELECT concat_ws(E'\n',
    'trigger: ' || COALESCE((SELECT string_agg(x.dom || ' ' || s.armed || '/' || s.fired || ' ' || l.label || ':' || l.status || ':' || l.spec_summary,
                                               '; ' ORDER BY x.dom, l.label, l.status)
                               FROM (SELECT domain AS dom FROM agent.monitor_triggers
                                     UNION SELECT domain FROM agent.plan_reminder_declines) x
                               CROSS JOIN LATERAL core.fn_monitor_trigger_summary(x.dom) s
                               CROSS JOIN LATERAL core.fn_list_monitor_triggers(x.dom) l), '-'),
    'plaene: ' || COALESCE((SELECT string_agg(x.dom || '=' || (SELECT count(*) FROM core.fn_advisor_read_plan(x.dom)), '; ' ORDER BY x.dom)
                              FROM (VALUES ('__keep__'), ('zzprop'), ('__e2e_zz__')) x(dom)), '-'),
    'plan-zeilen: ' || (SELECT count(*) FROM agent.advisor_plans),
    'kontexte: ' || COALESCE((SELECT string_agg(c.name || ':' || md5(c.content || c.metadata::text), '; ' ORDER BY c.name) FROM agent.core_contexts c), '-'),
    'merker: ' || COALESCE((SELECT string_agg(n.source || '/' || n.key, '; ' ORDER BY n.source, n.key) FROM core.notification_state n), '-'),
    'einstellungen: ' || (SELECT md5(string_agg(c.category || '.' || c.key || '=' || c.value, ';' ORDER BY c.category, c.key)) FROM core.config c),
    'stammdaten: ' || (SELECT count(*) FROM core.ui_texts) || '/' || (SELECT count(*) FROM finance.currencies) || '/'
                   || (SELECT count(*) FROM estate.task_templates),
    'konten: ' || COALESCE((SELECT string_agg(to_jsonb(a)::text, '; ' ORDER BY a.name) FROM finance.account_overview a), '-'),
    'nachlass: ' || estate.fn_render_estate_overview('estate_overview'));
$f$;

CREATE FUNCTION pg_temp.waechter(p_domain text, p_label text, p_package text) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE v jsonb;
BEGIN
  v := agent.fn_create_monitor_trigger(jsonb_build_object('domain', p_domain, 'label', p_label, 'package', p_package,
        'trigger_type', 'date', 'due_date', (core.fn_today() + 40)::text, 'check_interval', '1 week'));
  IF NOT (v->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL W setup: %', v; END IF;
END $f$;

CREATE FUNCTION pg_temp.testlauf(p_mark text) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  PERFORM pg_temp.waechter('__e2e_monitor__', p_mark || ' Frist', 'core');
  PERFORM pg_temp.waechter('__keep__', p_mark || ' im echten Bereich', 'core');
  INSERT INTO agent.advisor_plans (domain, plan_name, status, version) VALUES (lower(p_mark) || 'zz', p_mark || ' Plan', 'active', 1);
  INSERT INTO agent.core_contexts (name, description, load_strategy, content, managed_by, package)
  VALUES (p_mark || ' Dokument', 'x', 'lazy', 'x', 'agent', 'core');
  UPDATE agent.core_contexts SET content = content || E'\n- ' || p_mark || ' gelernt' WHERE name = 'keep_notiz';
  INSERT INTO finance.accounts (name, account_type, currency) VALUES (p_mark || ' Konto', 'cash', 'EUR');
  INSERT INTO estate.contacts (role, name) VALUES ('notary', p_mark || ' Kanzlei');
END $f$;

-- W1
DO $$
DECLARE v_base text; v_one text;
BEGIN
  BEGIN
    PERFORM pg_temp.waechter('__keep__', 'Bleibt', 'core');
    INSERT INTO agent.core_contexts (name, description, load_strategy, content, managed_by, package)
    VALUES ('keep_notiz', 'x', 'lazy', E'## Notiz\n- bleibt', 'agent', 'core');
    INSERT INTO finance.accounts (name, account_type, currency) VALUES ('Haushaltskasse', 'cash', 'EUR');
    v_base := pg_temp.sicht();

    PERFORM pg_temp.testlauf('__E2E_laufa__');
    v_one := pg_temp.sicht();
    IF v_one = v_base THEN RAISE EXCEPTION 'FAIL W1: Testdaten sind auf der Lese-Seite unsichtbar'; END IF;
    PERFORM pg_temp.testlauf('__E2E_laufb__');
    PERFORM agent.fn_clear_e2e_data('laufb');
    IF pg_temp.sicht() <> v_one THEN
      RAISE EXCEPTION E'FAIL W1 Lauf-Kennung:\n%\nstatt\n%', pg_temp.sicht(), v_one; END IF;
    PERFORM agent.fn_clear_e2e_data();
    IF pg_temp.sicht() <> v_base THEN
      RAISE EXCEPTION E'FAIL W1:\n%\nstatt\n%', pg_temp.sicht(), v_base; END IF;
    RAISE NOTICE 'PASS prop wipe [W1 Testdaten aufraeumen]';
    RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
  EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
  END;
END $$;
-- W2
DO $$
DECLARE v_base text; v_r jsonb;
BEGIN
  BEGIN
    v_r := core.fn_reset_user_data('RESET');
    IF NOT (v_r->>'ok')::boolean THEN RAISE EXCEPTION 'FAIL W2 erster Reset: %', v_r; END IF;
    v_base := pg_temp.sicht();

    PERFORM pg_temp.waechter('__keep__', 'Eigene Frist', 'core');
    INSERT INTO agent.advisor_plans (domain, plan_name, status, version) VALUES ('__keep__', 'Eigener Plan', 'active', 1);
    INSERT INTO agent.core_contexts (name, description, load_strategy, content, managed_by, package)
    VALUES ('eigene_notiz', 'x', 'lazy', 'x', 'agent', 'core');
    INSERT INTO finance.accounts (name, account_type, currency) VALUES ('Haushaltskasse', 'cash', 'EUR');
    INSERT INTO estate.contacts (role, name) VALUES ('notary', 'Kanzlei Beispiel');
    IF pg_temp.sicht() = v_base THEN RAISE EXCEPTION 'FAIL W2: Nutzerdaten sind auf der Lese-Seite unsichtbar'; END IF;

    v_r := core.fn_reset_user_data('nein');
    IF (v_r->>'ok')::boolean OR pg_temp.sicht() = v_base THEN RAISE EXCEPTION 'FAIL W2 ohne Bestaetigung geloescht: %', v_r; END IF;
    v_r := core.fn_reset_user_data('RESET');
    IF NOT (v_r->>'ok')::boolean OR (v_r->>'advisor_plans')::int <> 1 OR (v_r->>'monitor_triggers')::int <> 1 THEN
      RAISE EXCEPTION 'FAIL W2 Reset: %', v_r; END IF;
    IF pg_temp.sicht() <> v_base THEN
      RAISE EXCEPTION E'FAIL W2:\n%\nstatt\n%', pg_temp.sicht(), v_base; END IF;
    RAISE NOTICE 'PASS prop wipe [W2 Werkszustand]';
    RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
  EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
  END;
END $$;
-- W3
DO $$
DECLARE v_base text; v_bundle jsonb; v_r jsonb;
BEGIN
  BEGIN
    PERFORM pg_temp.waechter('__keep__', 'Erste Frist', 'core');
    PERFORM pg_temp.waechter('__keep__', 'Zweite Frist', 'core');
    INSERT INTO agent.core_contexts (name, description, load_strategy, content, managed_by, package)
    VALUES ('eigene_notiz', 'x', 'lazy', 'Stand der Sicherung', 'agent', 'core');
    INSERT INTO core.notification_state (source, key) VALUES ('zzprop', 'gezeigt'), ('heartbeat', 'dieses_geraet');
    v_base := pg_temp.sicht();
    -- Auswahl der Zeilen wie im core-Manifest backup.filtered_tables
    v_bundle := jsonb_build_object(
      'agent.core_contexts',     (SELECT jsonb_agg(to_jsonb(c)) FROM agent.core_contexts c WHERE c.managed_by = 'agent'),
      'agent.monitor_triggers',  (SELECT jsonb_agg(to_jsonb(t)) FROM agent.monitor_triggers t WHERE t.origin = 'user'),
      'core.notification_state', (SELECT jsonb_agg(to_jsonb(n)) FROM core.notification_state n
                                   WHERE NOT core.fn_notify_installation_source(n.source, n.key)));

    v_r := agent.fn_set_monitor_trigger(jsonb_build_object('domain', '__keep__', 'label', 'Erste Frist', 'status', 'disabled'));
    v_r := agent.fn_delete_monitor_trigger(jsonb_build_object('domain', '__keep__', 'label', 'Zweite Frist'));
    PERFORM pg_temp.waechter('__keep__', 'Nach der Sicherung', 'core');
    UPDATE agent.core_contexts SET content = 'spaeter geaendert' WHERE name = 'eigene_notiz';
    DELETE FROM core.notification_state WHERE source = 'zzprop';
    INSERT INTO core.notification_state (source, key) VALUES ('zzprop', 'spaeter');
    IF pg_temp.sicht() = v_base THEN RAISE EXCEPTION 'FAIL W3: Aenderungen sind auf der Lese-Seite unsichtbar'; END IF;

    v_r := core.fn_backup_restore_filtered(v_bundle);
    IF NOT (v_r->>'ok')::boolean OR (v_r->>'monitor_triggers')::int <> jsonb_array_length(v_bundle->'agent.monitor_triggers') THEN
      RAISE EXCEPTION 'FAIL W3 restore: %', v_r; END IF;
    IF pg_temp.sicht() <> v_base THEN
      RAISE EXCEPTION E'FAIL W3:\n%\nstatt\n%', pg_temp.sicht(), v_base; END IF;

    v_r := core.fn_backup_restore_filtered(jsonb_build_object('agent.monitor_triggers', '[]'::jsonb, 'core.notification_state', '[]'::jsonb));
    IF (SELECT s.armed + s.fired FROM core.fn_monitor_trigger_summary('__keep__') s) <> 0
       OR (SELECT count(*) FROM core.notification_state WHERE source = 'zzprop') <> 0
       OR (SELECT count(*) FROM core.notification_state WHERE source = 'heartbeat' AND key = 'dieses_geraet') <> 1 THEN
      RAISE EXCEPTION E'FAIL W3 leere Listen:\n%', pg_temp.sicht(); END IF;
    RAISE NOTICE 'PASS prop wipe [W3 Sicherung einspielen]';
    RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
  EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
  END;
END $$;
-- W4
DO $$
DECLARE v_base text; v_r jsonb;
BEGIN
  BEGIN
    PERFORM pg_temp.waechter('__keep__', 'Bleibt', 'core');
    INSERT INTO agent.advisor_plans (domain, plan_name, status, version) VALUES ('__keep__', 'Bleibt', 'active', 1);
    INSERT INTO core.notification_state (source, key) VALUES ('__keep__', 'x');
    v_base := pg_temp.sicht();

    INSERT INTO core.advisors (domain, plan_context, review_fn, package) VALUES ('zzprop', 'zzprop_planning', 'zzprop.fn_review', 'zzprop');
    INSERT INTO agent.advisor_plans (domain, plan_name, status, version) VALUES ('zzprop', 'Paketplan', 'active', 1);
    PERFORM pg_temp.waechter('zzprop', 'Paketfrist', 'zzprop');
    PERFORM pg_temp.waechter('__keep__', 'Paketfrist im fremden Bereich', 'zzprop');
    INSERT INTO agent.plan_reminder_declines (domain, package, label) VALUES ('zzprop', 'zzprop', 'Abgelehnt');
    INSERT INTO agent.core_contexts (name, description, load_strategy, content, managed_by, package)
    VALUES ('zzprop_planning', 'x', 'lazy', 'x', 'agent', 'zzprop');
    INSERT INTO core.protected_contexts (context_name, package) VALUES ('zzprop_planning', 'zzprop');
    INSERT INTO core.config (package, category, key, value) VALUES ('zzprop', 'zzprop', 'wert', '1');
    INSERT INTO core.notification_state (source, key) VALUES ('zzprop', 'a'), ('zzprop:sub', 'b'), ('advisor:zzprop', 'c'), ('plan_rollout', 'zzprop:d');
    IF pg_temp.sicht() = v_base THEN RAISE EXCEPTION 'FAIL W4: Paket-Zeilen sind auf der Lese-Seite unsichtbar'; END IF;

    v_r := core.fn_pkg_purge_data(jsonb_build_object('package', 'zzprop'));
    IF NOT (v_r->>'ok')::boolean OR (v_r->>'monitor_triggers')::int <> 2 OR (v_r->>'advisor_plans')::int <> 1 THEN
      RAISE EXCEPTION 'FAIL W4 purge: %', v_r; END IF;
    IF pg_temp.sicht() <> v_base THEN
      RAISE EXCEPTION E'FAIL W4:\n%\nstatt\n%', pg_temp.sicht(), v_base; END IF;
    RAISE NOTICE 'PASS prop wipe [W4 Paket entfernen]';
    RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
  EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
  END;
END $$;
ROLLBACK;
