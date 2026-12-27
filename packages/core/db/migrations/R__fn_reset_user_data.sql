-- ============================================================
-- fn_reset_user_data (Owner-Ops — Werkszustand-Reset; destruktiv, kein Agent-Tool)
--   Danach steht die Datenbank wie direkt nach der Installation: Geleert wird jede Tabelle, es bleibt nur, was die Installation selbst
--   hineinschreibt. Vorher Backup ziehen: `lifeagents backup export`.
--   Aufruf: SELECT core.fn_reset_user_data('RESET');  (Wrapper packages/core/db/util/util_reset_user_data.sql)
--   Eingabe: p_confirm text, muss 'RESET' sein; falscher/fehlender Token -> {ok:false}, nichts passiert.
--
--   Eine neue Tabelle in agent, core oder einem Paket-Schema (core.fn_package_schemas) wird ohne Zutun geleert. Ausnahmen stehen als
--   Kommentar am Objekt (docs/package-contract.md §6; Muster PG pg_extension_config_dump):
--   * Tabelle 'lifecycle:reference - <Grund>': bleibt (Stammdaten, Register, Zwischenspeicher, Schlüssel).
--   * Tabelle 'lifecycle:own-rule - <Grund>', nur agent/core: gemischter Inhalt, die Zeilen-Regel steht unten in der fn.
--   * Schema 'lifecycle:reset-skip - <Grund>': das Paket bleibt ganz unberührt, samt Kontexten, Merkern und Einstellungen.
--   Dazu <pkg>.onboarding_state: Die Abschnitte bleiben, ihr Stand geht zurück (core.fn_reset_onboarding_state).
--   Ein TRUNCATE ... CONTINUE IDENTITY, nie CASCADE: Ein FK aus einer behaltenen Tabelle scheitert laut, und ein alter Telegram-Knopf trifft
--   nie eine neue Zeile mit derselben Nummer.
--   Einstellungen gehen auf ihren Standard zurück; eine ohne Standard hat der Installer erfragt, sie bleibt. Kontexte mit managed_by='agent'
--   sind Laufzeit-Daten und werden gelöscht, außer family und den Gerüsten der Pakete; ein Weg, der eine Anweisung übernimmt, darf sie darum
--   nie auf 'agent' umschreiben. Vom Haushalt bleibt die Hauptperson der Installation samt Telegram-Verbindung.
--   Kommt von außen zurück oder folgt später: Der Verbrauch steht auch in der Datei des Gateways (62 Tage), der nächste Import holt ihn
--   wieder. n8n liest einen Zeitplan nur beim Einspielen: War einer geändert, danach `lifeagents update`.
--   Bekannte Lücken: Diese Paket-Tabellen sind als reference markiert, füllen sich aber im Betrieb aus Daten des Haushalts und bleiben
--   stehen: career.market_signals (gesuchter Beruf und Ort), finance.market_prices (jedes gehaltene Wertpapier), finance.fx_rates (auch von
--   Hand eingetragene Kurse), finance.currencies (benutzte Währungen). Der Hinweistext (action_note) der eingebauten Erinnerung bleibt nur,
--   solange ihre Zeile unverändert ist; nach einer Änderung oder der ersten jährlichen Prüfung wird er leer, denn sein Wortlaut steht nur
--   in agent.monitor_init.sql.
--   Rückgabe: {ok:true, packages, skipped, truncated_tables, advisor_plans, monitor_triggers, onboarding} | {ok:false, reason}
--   Tests: tests/db/core/test_fn_reset_user_data.sql, tests/db/core/test_core_only.sql, tests/db/core/test_prop_wipe_vs_read_side.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_reset_user_data(p_confirm text)
RETURNS jsonb LANGUAGE plpgsql
SET search_path = pg_catalog
AS $$
DECLARE
    v_pkgs    text[];
    v_skipped text[];
    v_tables  text[];
    v_owner   text := agent.fn_owner_person_id();
    v_pkg     text;
    v_pc      jsonb;
    v_ap      int := (SELECT count(*) FROM agent.advisor_plans);
    v_mt      int;
BEGIN
    IF p_confirm IS DISTINCT FROM 'RESET' THEN
        RETURN jsonb_build_object('ok', false, 'reason',
            'destructive reset needs the confirmation token: SELECT core.fn_reset_user_data(''RESET'');');
    END IF;

    SELECT COALESCE(array_agg(x.pkg ORDER BY x.pkg) FILTER (WHERE NOT x.skip), ARRAY[]::text[]),
           COALESCE(array_agg(x.pkg ORDER BY x.pkg) FILTER (WHERE x.skip), ARRAY[]::text[])
      INTO v_pkgs, v_skipped
      FROM (SELECT s.pkg,
                   COALESCE(obj_description(to_regnamespace(s.pkg)::oid, 'pg_namespace'), '')
                       LIKE 'lifecycle:reset-skip%' AS skip
              FROM core.fn_package_schemas() AS s(pkg)) x;

    SELECT array_agg(format('%I.%I', x.nspname, x.relname) ORDER BY x.nspname, x.relname)
      INTO v_tables
      FROM (SELECT n.nspname, c.relname, n.nspname IN ('agent', 'core') AS host, COALESCE(obj_description(c.oid, 'pg_class'), '') AS marker
              FROM pg_class c
              JOIN pg_namespace n ON n.oid = c.relnamespace
             WHERE n.nspname = ANY (v_pkgs || ARRAY['agent', 'core'])
               AND c.relkind IN ('r', 'p') AND NOT c.relispartition
               AND NOT EXISTS (SELECT 1 FROM pg_depend d
                                WHERE d.classid = 'pg_class'::regclass AND d.objid = c.oid AND d.deptype = 'e')) x
     WHERE x.marker NOT LIKE 'lifecycle:reference%'
       AND NOT (x.host AND x.marker LIKE 'lifecycle:own-rule%')
       AND (x.host OR x.relname <> 'onboarding_state');
    EXECUTE 'TRUNCATE TABLE ' || array_to_string(v_tables, ', ') || ' CONTINUE IDENTITY';

    -- Zeilen-Regeln. TRUNCATE sperrt auf den ersten beiden Tabellen ein Trigger.
    -- Die eingebaute Erinnerung bekommt die Werte aus agent.monitor_init.sql. War sie umbenannt, hat das Init sie beim nächsten Update ein
    -- zweites Mal angelegt: Es bleibt die unveränderte, origin='user' hebt den Löschschutz der anderen.
    UPDATE agent.monitor_triggers SET origin = 'user'
     WHERE origin = 'core'
       AND id <> (SELECT m.id FROM agent.monitor_triggers m WHERE m.origin = 'core' ORDER BY m.updated_at <> m.created_at, m.id LIMIT 1);
    DELETE FROM agent.monitor_triggers WHERE origin = 'user';
    GET DIAGNOSTICS v_mt = ROW_COUNT;
    -- Unverändert heißt updated_at = created_at (trg_monitor_triggers_touch). Sonst kann action_note eine private Notiz sein. created_at = now()
    -- lässt die Zeile auch beim nächsten Reset als unverändert gelten.
    UPDATE agent.monitor_triggers
       SET label = 'household_facts_freshness', acquisition_spec = '{"query": "SELECT core.fn_stale_facts_count()"}', expected_unit = 'stale facts',
           check_interval = interval '1 year', next_check_at = now() + interval '1 year', anchor_day = NULL, warn_days_before = 0,
           min_plausible = NULL, max_plausible = NULL, max_jump_pct = NULL,
           action_note = CASE WHEN updated_at = created_at THEN action_note END, created_at = now(),
           status = 'armed', fired_at = NULL, last_checked_at = NULL, last_value = NULL, last_value_as_of = NULL, reference_value = NULL,
           fail_streak = 0, problem_pending_at = NULL, retired_by_plan_at = NULL;

    -- Löschschutz kurz heben und unverändert zurückschreiben (gleiche Transaktion).
    SELECT COALESCE(jsonb_agg(to_jsonb(pc)), '[]'::jsonb) INTO v_pc FROM core.protected_contexts pc;
    DELETE FROM core.protected_contexts;
    DELETE FROM agent.core_contexts c
     WHERE c.managed_by = 'agent'
       AND c.name <> 'family'
       AND COALESCE(c.package, '') <> ALL (v_skipped)
       AND NOT EXISTS (SELECT 1
                         FROM core.context_validators v
                         LEFT JOIN core.context_scopes s ON s.context_name = v.context_name
                        WHERE v.context_name = c.name AND COALESCE(s.scope, 'household') = 'household');
    INSERT INTO core.protected_contexts
    SELECT * FROM jsonb_populate_recordset(NULL::core.protected_contexts, v_pc);

    -- Erst was auf Personen zeigt, dann der Haushalt: trg_validate_household_facts lässt keine Profil-Person verwaisen, die FKs der
    -- Onboarding-Tabellen keine Zeile. family.persons darf nie leer sein.
    UPDATE agent.core_contexts c
       SET content  = core.fn_context_placeholder(c.name),
           metadata = jsonb_set(COALESCE(c.metadata, '{}'::jsonb), '{facts}',
                                CASE WHEN c.metadata->'facts' ? 'persons' THEN '{"persons": []}'::jsonb ELSE '{}'::jsonb END)
      FROM core.context_validators v
      LEFT JOIN core.context_scopes s ON s.context_name = v.context_name
     WHERE c.name = v.context_name
       AND v.context_name <> 'family'
       AND COALESCE(s.scope, 'household') = 'household';
    FOREACH v_pkg IN ARRAY v_pkgs LOOP
        IF EXISTS (SELECT 1 FROM pg_attribute a
                    WHERE a.attrelid = to_regclass(format('%I.onboarding_state', v_pkg))
                      AND a.attname = 'person_id' AND NOT a.attisdropped) THEN
            EXECUTE format('DELETE FROM %I.onboarding_state WHERE person_id IS DISTINCT FROM $1', v_pkg) USING v_owner;
        END IF;
    END LOOP;
    -- wie util_seed_owner_skeleton.sql
    UPDATE agent.core_contexts
       SET content  = core.fn_context_placeholder(name),
           metadata = jsonb_set(COALESCE(metadata, '{}'::jsonb), '{facts}', jsonb_build_object(
               '_meta', jsonb_build_object('last_confirmed_at', to_char(CURRENT_DATE, 'YYYY-MM-DD')),
               'persons', COALESCE(
                   (SELECT jsonb_build_array(jsonb_object_agg(f.key, f.value) || jsonb_build_object('as_of', to_char(CURRENT_DATE, 'YYYY-MM-DD')))
                      FROM jsonb_array_elements(metadata->'facts'->'persons') p, jsonb_each(p) f
                     WHERE p->>'person_id' = v_owner AND f.value <> 'null'::jsonb
                       AND f.key IN ('person_id', 'first_name', 'last_name', 'role', 'birth_date', 'language', 'persona', 'telegram_user_id')
                    HAVING count(*) > 0),
                   metadata->'facts'->'persons')))
     WHERE name = 'family';

    UPDATE core.config SET value = default_value
     WHERE managed_by = 'owner' AND default_value <> '' AND value <> default_value AND package <> ALL (v_skipped);
    -- Ohne den Merker des Installers hielte das nächste Update den Bot für einen alten und brächte den Knopf der Übersicht zurück.
    DELETE FROM core.notification_state
     WHERE split_part(source, ':', 1) <> ALL (v_skipped) AND NOT (source = 'app_intro' AND key = 'legacy_checked');
    DELETE FROM core.update_requests WHERE finished_at IS NOT NULL;
    UPDATE core.schedule_state
       SET last_due_at = greatest(last_due_at, now()), claimed_at = NULL, finished_at = NULL, ok = NULL, error_code = NULL;

    RETURN jsonb_build_object(
        'ok', true, 'packages', to_jsonb(v_pkgs), 'skipped', to_jsonb(v_skipped), 'truncated_tables', cardinality(v_tables),
        'advisor_plans', v_ap, 'monitor_triggers', v_mt, 'onboarding', core.fn_reset_onboarding_state());
END;
$$;

-- core.fn_context_placeholder(p_context text) -> text: Platzhalter-Text eines leeren Fakten-Kontexts (family bzw. jedes andere
--   Geruest). Schreiber: core.fn_reset_user_data, core.fn_backup_restore_filtered; core.fn_backup_has_own_rows erkennt daran ein
--   unberuehrtes Geruest. Derselbe Wortlaut steht in util_seed_owner_skeleton.sql und in den Manifesten (context_skeletons).
CREATE OR REPLACE FUNCTION core.fn_context_placeholder(p_context text)
RETURNS text LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog
AS $$
    SELECT CASE WHEN p_context = 'family'
                THEN '(Inhaber bei der Installation angelegt; weitere Personen folgen im Onboarding)'
                ELSE '(noch keine Daten erfasst - Onboarding ausstehend)' END;
$$;

REVOKE ALL ON FUNCTION core.fn_reset_user_data(text) FROM public;
REVOKE ALL ON FUNCTION core.fn_context_placeholder(text) FROM public;
