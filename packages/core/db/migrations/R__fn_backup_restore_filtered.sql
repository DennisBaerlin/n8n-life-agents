-- ============================================================
-- core.fn_backup_restore_filtered (Restore-Helfer der zeilen-gefilterten geteilten Tabellen)
--   Kein Backup, kein ganzer Restore: der Bulk (finance.* + advisor_plans + guide_onboarding_state)
--   laeuft via pg_restore in der CLI; diese fn macht nur die vier zeilen-gefilterten Tabellen,
--   die pg_restore nicht zeilengenau behandeln kann (Code+Nutzerdaten bzw. Ziel-eigene Zeilen in einer Tabelle):
--     * agent.core_contexts (managed_by='agent' = PII: family + Paket-Fakten-/Plan-Kontexte):
--       UPDATE-statt-DELETE (trg_core_contexts_protect blockt DELETE protected Zeilen), family vor den
--       Kontexten, die family-Personen referenzieren (bidirektionaler trg_validate_household_facts), Phase 0
--       (deren Live-persons[] leeren, nur fuer Kontexte, die das Bundle mitbringt; sonst verloere ein Bundle
--       ohne sie die Live-Facts / der Orphan-Check blockte den family-Write). Form-getrieben ueber den
--       reservierten Core-Key persons[] statt des Literals finance_profile (bewusst nicht registry-getrieben:
--       das Bundle ist Daten, die Registry kann zum Restore-Zeitpunkt abweichen). Immer geschrieben werden description,
--       agent_name, load_strategy, content und metadata ({} ohne Schluessel), jede weitere Spalte nur, wenn die Zeile
--       ihren Schluessel traegt; id, created_at und updated_at nie.
--     * agent.monitor_triggers (origin='user'): DELETE origin='user' (observations CASCADE) + Fresh-id-
--       Insert (kein UNIQUE(domain,lower(label))-Bruch gegen bestehende user-Zeilen; nichts referenziert
--       Trigger-ids ausser den ausgeschlossenen observations).
--       Absturz-Waechter kommen ohne max_jump_pct zurueck (CHECK monitor_triggers_drawdown_no_jump, Bundles vor core:V041).
--     * core.llm_usage (KI-Kostenverlauf): zusammenfuehren (INSERT ON CONFLICT (id) DO NOTHING) statt ersetzen -> die Kosten
--       des Ziels seit seiner Installation bleiben; der Count-Verify der CLI prueft hier nur ">=".
--     * core.notification_state ("schon gezeigt"-Merker): die Zeilen ausser denen dieser Installation
--       (core.fn_notify_installation_source) ersetzen; die Installations-Merker des neuen Bots bleiben.
--   Fehlt ein Schluessel im Bundle (aeltere Sicherung), bleibt die Tabelle unberuehrt.
--   Was das Bundle nicht kennt (Schluessel "packages" = Pakete der Sicherung, die CLI nimmt sie aus manifest.json; fehlt er,
--   bleibt jeder Kontext, den das Bundle nicht nennt):
--     * Kontext eines dieser Pakete, der dem Bundle fehlt (spaeter angelegtes Profil, Plan-Dokument): loeschen, Loeschschutz dafuer in
--       derselben TX heben und unveraendert zurueckschreiben (Muster core.fn_reset_user_data); ein Haushalts-Geruest wird geleert.
--     * Kontext eines anderen Pakets: bleibt, nur sein Plan-Dokument geht (agent.advisor_plans ist im Bulk schon ersetzt).
--     * Personen, die dem Bundle fehlen, an denen aber noch Behaltenes haengt (sperrender Fremdschluessel auf agent.persons aus dem
--       Katalog, persons[] oder Endung __<person_id> eines behaltenen Kontexts), bleiben im Haushalt und stehen in kept_persons.
--       <paket>.onboarding_state zaehlt nicht (die Einrichtung legt die Zeilen selbst an): die Zeilen einer gehenden Person gehen mit.
--       Sie sind zugleich der Abschnitts-Katalog (core.fn_ensure_onboarding_person): fehlt dem Inhaber danach einer, bekommt er ihn offen
--       (nur bei Paketen, die das Bundle nicht kennt).
--       Der Bulk ist beim Aufruf schon eingespielt, ersetzte Tabellen verweisen also nur auf Personen der Sicherung. Ergaebe das
--       zwei Inhaber oder zweimal dasselbe Telegram-Konto: RAISE ohne die Nummer.
--   filtered_tables ist strukturell Core-Sache: das Schema agent ist geteilter Host-Raum; Domaenen-Pakete
--   besitzen ihr eigenes Schema voll (Voll-Wipe).
--
--   Bringt das Bundle einen Trigger mit, dessen acquisition_method auf der Ziel-Instanz nicht in
--   core.monitor_acquisition_methods steht (z. B. fx_rate, aber finance nicht installiert), bricht der Restore
--   vorher mit einer verstaendlichen Meldung ab (welche Methoden, Paket zuerst installieren) statt mit einem
--   kryptischen FK-Fehler. Ueberspringen scheidet aus: der Count-Verify der CLI (verify_counts) fiele dann
--   ohnehin; die alte Welt bleibt durch die eine Restore-TX intakt.
--   Eingabe p (jsonb, Schluessel = qualifizierte Tabellennamen wie im core-Manifest backup.filtered_tables):
--     { "agent.core_contexts": [...], "agent.monitor_triggers": [...], "core.llm_usage": [...], "core.notification_state": [...],
--       "packages": ["core", ...] }
--     (Keys optional)
--   Rueckgabe: { ok:true, core_contexts:n, monitor_triggers:n, llm_usage:n, notification_state:n, kept_persons:[person_id...] };
--     Fehler sind RAISE (keine ok:false-Rueckgabe). An kept_persons erkennt die CLI, dass diese Fassung "packages" beachtet.
--   Atomar via die aufrufende TX (SECURITY INVOKER): jeder Fehler -> RAISE -> die TX der CLI (BEGIN/COMMIT im Skript)
--   rollt alles (inkl. pg_restore-Bulk + TRUNCATE) zurueck. Laeuft als postgres-Superuser (CLI).
--   search_path=pg_catalog gepinnt (alle Objekte schema-qualifiziert, CVE-2018-1058).
-- ============================================================
-- core.fn_notify_installation_source(source, key) -> boolean: true = ein Merker in core.notification_state, der zu dieser
--   Installation gehoert und darum nie mit Sicherung oder Umzug reist: app_button/* (Menue-Knopf dieses Bots belegt), app_intro/legacy_checked
--   (einmalige Pruefung des Installers), heartbeat/* (Waechter des Hintergrund-Teils), release_update/* (Update-Karten dieser
--   Installation), learn/* und morning_note/* (laufende Nummern nicht gesicherter Tabellen: ein fremder Merker hielte Neues mit derselben Nummer fuer gezeigt). Die eine Adresse fuer den Filter im core-Manifest (backup.filtered_tables) und fuer den Restore unten.
--   Setzer: provisioning/lib/deploy_workflows.sh (app_button, app_intro), core.fn_heartbeat_claim, core.fn_release_card_sent.
CREATE OR REPLACE FUNCTION core.fn_notify_installation_source(p_source text, p_key text)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
SET search_path = pg_catalog
AS $$
    SELECT p_source IN ('app_button', 'heartbeat', 'release_update', 'learn', 'morning_note') OR (p_source = 'app_intro' AND p_key = 'legacy_checked');
$$;

CREATE OR REPLACE FUNCTION core.fn_backup_restore_filtered(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog
AS $$
DECLARE
    v_cc      JSONB := p->'agent.core_contexts';
    v_mt      JSONB := p->'agent.monitor_triggers';
    v_lu      JSONB := p->'core.llm_usage';
    v_ns      JSONB := p->'core.notification_state';
    v_lu_n    INT := 0;
    v_ns_n    INT := 0;
    v_row     JSONB;
    v_cc_n    INT := 0;
    v_mt_n    INT := 0;
    v_cols    TEXT;
    v_missing TEXT;
    v_new     BOOLEAN;
    v_known   TEXT[];
    v_fam     JSONB;
    v_pc      JSONB;
    v_q       TEXT;
    v_refs    TEXT[] := '{}';
    v_keep    JSONB := '[]'::jsonb;
    v_gone    TEXT[];
    v_onb     JSONB := '{}'::jsonb;
BEGIN
    -- agent.monitor_triggers: user-Zeilen wipen + Fresh-id-Insert.
    IF jsonb_typeof(v_mt) = 'array' THEN
        SELECT string_agg(DISTINCT r->>'acquisition_method', ', ') INTO v_missing
          FROM jsonb_array_elements(v_mt) r
         WHERE NOT EXISTS (SELECT 1 FROM core.monitor_acquisition_methods m
                            WHERE m.method = r->>'acquisition_method');
        IF v_missing IS NOT NULL THEN
            RAISE EXCEPTION 'restore aborted: the bundle contains monitor triggers for acquisition methods not available on this instance (%) — install the package that provides them first (lifeagents package install <pkg>), then restore again', v_missing;
        END IF;
        -- nur user-Trigger (core-Seeds bleiben; observations CASCADE)
        DELETE FROM agent.monitor_triggers WHERE origin = 'user';
        IF jsonb_array_length(v_mt) > 0 THEN
            -- Bundles von vor core:V041 koennen Absturz-Waechter mit Sprung-Grenze tragen; dieselbe Bereinigung wie V041,
            -- sonst rollte die CHECK monitor_triggers_drawdown_no_jump den ganzen Restore zurueck.
            SELECT jsonb_agg(CASE WHEN r->>'trigger_type' = 'drawdown' THEN r - 'max_jump_pct' ELSE r END)
              INTO v_mt FROM jsonb_array_elements(v_mt) r;
            -- Spaltenliste aus dem Katalog (nur is_generated='NEVER', ohne id = frisch gemintet):
            -- schema-evolutionsfest, keine handgepflegte Spaltenliste.
            SELECT string_agg(quote_ident(column_name), ', ' ORDER BY ordinal_position)
            INTO v_cols
            FROM information_schema.columns
            WHERE table_schema = 'agent' AND table_name = 'monitor_triggers'
              AND is_generated = 'NEVER' AND column_name <> 'id';
            EXECUTE format(
                'INSERT INTO agent.monitor_triggers (%s) SELECT %s FROM jsonb_populate_recordset(NULL::agent.monitor_triggers, $1)',
                v_cols, v_cols)
            USING v_mt;
            GET DIAGNOSTICS v_mt_n = ROW_COUNT;
        END IF;
    END IF;

    -- agent.core_contexts: managed_by='agent' (PII) per UPDATE/INSERT.
    IF jsonb_typeof(v_cc) = 'array' THEN
        IF jsonb_typeof(p->'packages') = 'array' THEN
            SELECT c->'metadata'->'facts'->'persons' INTO v_fam FROM jsonb_array_elements(v_cc) c WHERE c->>'name' = 'family';
            IF v_fam IS NULL THEN
                RAISE EXCEPTION 'restore aborted: the backup does not contain the household (family), it is incomplete';
            END IF;
            v_known := ARRAY(SELECT jsonb_array_elements_text(p->'packages')) || ARRAY['core', ''];

            SELECT COALESCE(jsonb_agg(to_jsonb(pc)), '[]'::jsonb) INTO v_pc FROM core.protected_contexts pc;
            DELETE FROM core.protected_contexts;
            DELETE FROM agent.core_contexts lc
             WHERE lc.managed_by = 'agent' AND lc.name <> 'family'
               AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_cc) c WHERE c->>'name' = lc.name)
               AND CASE WHEN lc.package = ANY (v_known)
                        THEN NOT EXISTS (SELECT 1 FROM core.context_validators v
                                           LEFT JOIN core.context_scopes s ON s.context_name = v.context_name
                                          WHERE v.context_name = lc.name AND COALESCE(s.scope, 'household') = 'household')
                        ELSE EXISTS (SELECT 1 FROM core.advisors a
                                      WHERE lc.name = a.plan_context
                                         OR left(lc.name, length(a.plan_context) + 2) = a.plan_context || '__') END;
            INSERT INTO core.protected_contexts SELECT * FROM jsonb_populate_recordset(NULL::core.protected_contexts, v_pc);
            -- Uebrig aus bekannten Paketen sind nur Haushalts-Gerueste (die Zeile gehoert zur Einrichtung): leeren.
            UPDATE agent.core_contexts lc
               SET content  = core.fn_context_placeholder(lc.name),
                   metadata = jsonb_set(lc.metadata, '{facts}',
                                        CASE WHEN lc.metadata->'facts' ? 'persons' THEN '{"persons": []}'::jsonb ELSE '{}'::jsonb END)
             WHERE lc.managed_by = 'agent' AND lc.name <> 'family' AND lc.package = ANY (v_known)
               AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_cc) c WHERE c->>'name' = lc.name);

            FOR v_q IN SELECT format('SELECT $1 || ARRAY(SELECT DISTINCT %1$I::text FROM %2$s WHERE %1$I IS NOT NULL)', a.attname, k.conrelid::regclass)
                         FROM pg_constraint k JOIN pg_attribute a ON a.attrelid = k.conrelid AND a.attnum = k.conkey[1]
                         JOIN pg_class r ON r.oid = k.conrelid AND r.relname <> 'onboarding_state'
                        WHERE k.contype = 'f' AND k.confrelid = 'agent.persons'::regclass AND k.confdeltype IN ('a', 'r') LOOP
                EXECUTE v_q INTO v_refs USING v_refs;
            END LOOP;
            SELECT COALESCE(jsonb_agg(lp.pp ORDER BY lp.pp->>'person_id'), '[]'::jsonb) INTO v_keep
              FROM agent.core_contexts f, jsonb_array_elements(f.metadata->'facts'->'persons') lp(pp)
             WHERE f.name = 'family'
               AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_fam) b WHERE b->>'person_id' = lp.pp->>'person_id')
               AND (lp.pp->>'person_id' = ANY (v_refs)
                    OR EXISTS (SELECT 1 FROM agent.core_contexts c
                                WHERE c.managed_by = 'agent' AND c.name <> 'family'
                                  AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_cc) b WHERE b->>'name' = c.name)
                                  AND (right(c.name, length(lp.pp->>'person_id') + 2) = '__' || (lp.pp->>'person_id')
                                       OR c.metadata->'facts'->'persons' @> jsonb_build_array(jsonb_build_object('person_id', lp.pp->>'person_id')))));
            SELECT k->>'person_id' INTO v_q FROM jsonb_array_elements(v_keep) k
             WHERE k->>'role' = 'owner' AND v_fam @> '[{"role": "owner"}]'::jsonb LIMIT 1;
            IF v_q IS NOT NULL THEN
                RAISE EXCEPTION 'restore aborted: the household would have two owners. "%" is not in the backup, but an area the backup does not know still has entries for this person. Remove those entries first, then restore again', v_q;
            END IF;
            SELECT k->>'person_id' INTO v_q FROM jsonb_array_elements(v_keep) k, jsonb_array_elements(v_fam) b
             WHERE k->>'telegram_user_id' = b->>'telegram_user_id' LIMIT 1;
            IF v_q IS NOT NULL THEN
                RAISE EXCEPTION 'restore aborted: two people would have the same Telegram account. "%" is not in the backup, but an area the backup does not know still has entries for this person. Remove those entries first, then restore again', v_q;
            END IF;

            -- Vor dem family-Write: der Fremdschluessel dieser Zeilen hielte die gehende Person sonst fest.
            v_gone := ARRAY(SELECT x.person_id FROM agent.persons x
                             WHERE NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_fam || v_keep) b WHERE b->>'person_id' = x.person_id));
            FOR v_q IN SELECT s.pkg FROM core.fn_package_schemas() AS s(pkg)
                        WHERE EXISTS (SELECT 1 FROM pg_attribute a WHERE a.attrelid = to_regclass(format('%I.onboarding_state', s.pkg))
                                         AND a.attname = 'person_id' AND NOT a.attisdropped) LOOP
                -- Der SELECT sieht den Stand vor dem DELETE, also alle Zeilen (auch eines bisherigen Inhabers, der Mitglied bleibt).
                EXECUTE format('WITH d AS (DELETE FROM %1$I.onboarding_state WHERE person_id = ANY ($1))
                                SELECT $2 || jsonb_build_object($3, COALESCE(jsonb_agg(to_jsonb(o)), ''[]'')) FROM %1$I.onboarding_state o', v_q)
                   INTO v_onb USING v_gone, v_onb, v_q;
            END LOOP;
        END IF;

        -- Phase 0: die Live-Personen jedes Nicht-family-Kontexts mit persons[] leeren, nur wenn das Bundle
        -- diesen Kontext selbst mitbringt (sonst verloere ein Bundle ohne ihn die Live-Facts). Bedingung auf der
        -- Live-Zeile (persons[] vorhanden), nicht auf der Bundle-Zeile: auch ein aelteres Bundle-Exemplar ohne
        -- persons ersetzt die Zeile, die Live-Referenzen muessen also vor dem family-Write weg. Der bidirektionale
        -- Facts-Check prueft ein family-UPDATE gegen alle Live-persons[]-Referenzen; ohne dieses Leeren blockte eine
        -- Live-Person, die das (aeltere) Bundle nicht kennt, den Restore. Personen eines Live-Kontexts, den das Bundle nicht
        -- mitbringt, haelt v_keep; ohne "packages" rollt der Restore dann laut zurueck.
        UPDATE agent.core_contexts lc
        SET metadata = jsonb_set(lc.metadata, '{facts,persons}', '[]'::jsonb)
        WHERE lc.name <> 'family'
          AND jsonb_typeof(lc.metadata->'facts'->'persons') = 'array'
          AND EXISTS (SELECT 1 FROM jsonb_array_elements(v_cc) c WHERE c->>'name' = lc.name);

        -- Phase 1+2: family zuerst (ORDER BY name <> 'family'), dann die uebrigen Kontexte. Protected/
        -- managed Contexts werden per UPDATE ersetzt (nie DELETE, der Protect-Trigger blockte).
        FOR v_row IN SELECT * FROM jsonb_array_elements(v_cc) c
                     ORDER BY (c->>'name' <> 'family'), c->>'name' LOOP
            -- Backups von vor dem Textkatalog (core:V027) tragen Freitext-Sprachen ("Deutsch"): vor dem Write
            -- normieren, sonst lehnte der Validator (Wertevorrat core.ui_languages) den family-Restore ab.
            IF v_row->>'name' = 'family' AND jsonb_typeof(v_row->'metadata'->'facts'->'persons') = 'array' THEN
                v_row := jsonb_set(v_row, '{metadata,facts,persons}',
                                   agent.fn_normalize_person_languages(v_row->'metadata'->'facts'->'persons'));
                -- Persona aus einem aelteren/neueren Bundle, die diese Instanz nicht kennt (oder 'neutral'): nur
                -- den Key verwerfen, statt den ganzen family-Restore am Validator scheitern zu lassen.
                v_row := jsonb_set(v_row, '{metadata,facts,persons}', (
                    SELECT COALESCE(jsonb_agg(
                             CASE WHEN jsonb_typeof(e.pp) = 'object' AND e.pp ? 'persona'
                                       AND (e.pp->>'persona' IS NULL OR e.pp->>'persona' = 'neutral'
                                            OR NOT EXISTS (SELECT 1 FROM core.ui_personas x WHERE x.code = e.pp->>'persona'))
                                  THEN e.pp - 'persona' ELSE e.pp END ORDER BY e.ord), '[]'::jsonb)
                      FROM jsonb_array_elements(v_row->'metadata'->'facts'->'persons') WITH ORDINALITY AS e(pp, ord)) || v_keep);
            END IF;
            -- Fester Teil: diese Spalten werden immer geschrieben, auch wenn der Schluessel fehlt. Leeres managed_by/package
            -- faellt weg (UPDATE haelt den Bestand, INSERT nimmt unten agent/core).
            IF COALESCE(v_row->>'managed_by', '') = '' THEN v_row := v_row - 'managed_by'; END IF;
            IF COALESCE(v_row->>'package', '') = '' THEN v_row := v_row - 'package'; END IF;
            v_row := v_row || jsonb_build_object('description', v_row->>'description', 'agent_name', NULLIF(v_row->>'agent_name',''),
                                           'load_strategy', v_row->>'load_strategy', 'content', v_row->>'content',
                                           'metadata', COALESCE(v_row->'metadata', '{}'::jsonb));
            IF NOT EXISTS (SELECT 1 FROM agent.core_contexts c WHERE c.name = v_row->>'name') THEN
                v_row := '{"managed_by":"agent","package":"core"}'::jsonb || v_row;
                v_new := true;
            ELSE
                v_new := false;
            END IF;
            -- Spaltenliste aus dem Katalog, begrenzt auf die Schluessel der Zeile: eine spaeter ergaenzte Spalte reist ohne
            -- Aenderung hier mit; fehlt ihr Schluessel (aeltere Sicherung), bleibt der Bestand bzw. greift der Standard.
            SELECT string_agg(quote_ident(column_name), ', ' ORDER BY ordinal_position)
            INTO v_cols
            FROM information_schema.columns
            WHERE table_schema = 'agent' AND table_name = 'core_contexts'
              AND is_generated = 'NEVER' AND column_name NOT IN ('id', 'created_at', 'updated_at')
              AND v_row ? column_name;
            EXECUTE format(
                CASE WHEN v_new
                     THEN 'INSERT INTO agent.core_contexts (%1$s) SELECT %1$s FROM jsonb_populate_record(NULL::agent.core_contexts, $1)'
                     ELSE 'UPDATE agent.core_contexts SET (%1$s) = (SELECT %1$s FROM jsonb_populate_record(NULL::agent.core_contexts, $1))'
                          ' WHERE name = $1->>''name'''
                END, v_cols)
            USING v_row;
            v_cc_n := v_cc_n + 1;
        END LOOP;

        -- Katalog fuer den (neuen) Inhaber: fehlende Abschnitte offen anlegen, nie den Stand einer anderen Person uebernehmen. Nur
        -- Pakete, die das Bundle nicht kennt: die Zeilen der uebrigen zaehlt die CLI genau nach (dort legt _bkp_converge sie an).
        FOR v_q, v_row IN SELECT o.key, jsonb_agg(e || jsonb_build_object('person_id', agent.fn_owner_person_id(), 'status', 'unknown',
                                                                          'updated_at', now(), 'status_changed_at', now()))
                            FROM jsonb_each(v_onb) o, jsonb_array_elements(o.value) e
                           WHERE agent.fn_owner_person_id() IS NOT NULL AND o.key <> ALL (v_known) GROUP BY o.key LOOP
            EXECUTE format('INSERT INTO %1$I.onboarding_state SELECT * FROM jsonb_populate_recordset(NULL::%1$I.onboarding_state, $1)
                            ON CONFLICT DO NOTHING', v_q) USING v_row;
        END LOOP;
    END IF;

    -- core.llm_usage: zusammenfuehren (id = Gateway-Schluessel, idempotent wie core.fn_import_llm_usage).
    IF jsonb_typeof(v_lu) = 'array' THEN
        INSERT INTO core.llm_usage SELECT * FROM jsonb_populate_recordset(NULL::core.llm_usage, v_lu) ON CONFLICT (id) DO NOTHING;
        GET DIAGNOSTICS v_lu_n = ROW_COUNT;
    END IF;

    -- core.notification_state: Nutzer-Merker = Stand der Sicherung, Installations-Merker dieses Bots bleiben.
    IF jsonb_typeof(v_ns) = 'array' THEN
        DELETE FROM core.notification_state WHERE NOT core.fn_notify_installation_source(source, key);
        INSERT INTO core.notification_state
        SELECT * FROM jsonb_populate_recordset(NULL::core.notification_state, v_ns) r
         WHERE NOT core.fn_notify_installation_source(r.source, r.key)
        ON CONFLICT (source, key) DO NOTHING;
        GET DIAGNOSTICS v_ns_n = ROW_COUNT;
    END IF;

    RETURN jsonb_build_object('ok', true, 'core_contexts', v_cc_n, 'monitor_triggers', v_mt_n,
                              'llm_usage', v_lu_n, 'notification_state', v_ns_n,
                              'kept_persons', (SELECT COALESCE(jsonb_agg(k->'person_id'), '[]'::jsonb) FROM jsonb_array_elements(v_keep) k));
END;
$$;

-- core.fn_backup_has_own_rows() -> boolean: true = in den gefilterten Tabellen stehen eigene Daten (eine Wiederherstellung sichert sie
--   dann vorher). Leer sind der Haushalt aus der Einrichtung (util_seed_owner_skeleton.sql bzw. core.fn_reset_user_data: nur der
--   Inhaber mit diesen Feldern, auch schon mit Telegram verbunden) und unberuehrte Fakten-Gerueste (Manifest context_skeletons).
--   plpgsql: core.fn_context_placeholder steht in der spaeter angewandten R__fn_reset_user_data.sql.
CREATE OR REPLACE FUNCTION core.fn_backup_has_own_rows()
RETURNS boolean
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog
AS $$
BEGIN
    RETURN EXISTS (SELECT 1 FROM agent.monitor_triggers WHERE origin = 'user')
        OR EXISTS (
            SELECT 1
              FROM (SELECT name, content, COALESCE(metadata->'facts', '{}'::jsonb) - '_meta' AS facts
                      FROM agent.core_contexts WHERE managed_by = 'agent') c
             WHERE c.content <> core.fn_context_placeholder(c.name)
                OR CASE WHEN c.name = 'family'
                        THEN c.facts - 'persons' <> '{}'::jsonb OR jsonb_array_length(c.facts->'persons') <> 1
                             OR (c.facts->'persons'->0) - ARRAY['person_id', 'first_name', 'last_name', 'role', 'birth_date', 'language',
                                                                'persona', 'as_of', 'telegram_user_id'] <> '{}'::jsonb
                        ELSE c.facts NOT IN ('{}'::jsonb, '{"persons": []}'::jsonb) END);
END;
$$;

-- Restore-Primitive: nie fuer die Paket-Leserollen (laeuft nur ueber den CLI-Superuser).
REVOKE ALL ON FUNCTION core.fn_backup_restore_filtered(jsonb) FROM public;
REVOKE ALL ON FUNCTION core.fn_backup_has_own_rows() FROM public;
REVOKE ALL ON FUNCTION core.fn_notify_installation_source(text, text) FROM public;
