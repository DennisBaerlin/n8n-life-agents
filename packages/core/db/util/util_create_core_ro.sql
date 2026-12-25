-- ============================================================
-- util_create_core_ro.sql — Read-Only-Login-Rolle fuer den Lesepfad der Core-Agenten
--   Anwenden via: db_apply.ps1 -File packages/core/db/util/util_create_core_ro.sql
--
--   Zweck (Core/Package-Architektur, D10): die Core-Agenten
--   (agent.monitor, agent.guide) lassen das LLM freies SELECT-SQL formulieren
--   (postgres_select). Sie lesen quer ueber ihre eigenen Core-Tabellen (agent.monitor_*,
--   agent.guide_onboarding_state) und ueber die Finance-Uebersichten. Die enge Paket-Rolle
--   `finance_ro` (schema-scoped, via core.fn_provision_package_roles) reicht dafuer nicht —
--   sie sieht nur `finance`. `core_ro` ist die Leserolle des privilegierten Core-Hosts:
--   read-only auf die Erlaubnisliste in agent + core (unten); den Finance-Lesezugriff oeffnet das
--   Finance-Paket selbst bei der Provisionierung (core.fn_provision_package_roles grantet
--   core_ro SELECT auf `finance` — own-schema-scoped, faellt bei Deinstall weg).
--
--   Abgrenzung zu den Paket-Isolations-Rollen: `core_ro` ist keine Isolations-Paketrolle
--   (Core ist der privilegierte, isolations-ausgenommene Host — er darf jedes Paket
--   read-only sehen; das ist ein System-Invariant, kein Paket-Opt-in). Core bekommt keine
--   Isolations-Paketrollen core_rw/core_ro; `core_ro` ist davon getrennt: die Schreibschutz-Leserolle
--   des Frei-SQL-Pfads.
--
--   Schreibschutz ist der Kern: das LLM formuliert beliebiges SQL → eine read-only-Rolle
--   stellt strukturell sicher, dass ein halluziniertes DELETE/UPDATE physisch scheitert.
--
--   Kein Passwort hier (kein Secret im Repo). Der Installer setzt es out-of-band
--   (bootstrap_owner._provision_ro_secrets) + hinterlegt es in der n8n-Credential.
-- ============================================================

DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'core_ro') THEN
        CREATE ROLE core_ro LOGIN;
    END IF;
END $$;

-- Sicherheits-Defaults der Rolle (greifen beim Connect)
ALTER ROLE core_ro SET default_transaction_read_only = on;          -- jeder Write scheitert
ALTER ROLE core_ro SET statement_timeout = '15s';                   -- kein Query-DoS
ALTER ROLE core_ro SET idle_in_transaction_session_timeout = '30s';
-- search_path: nur die Host-Basis (pg_catalog, agent, core). Der Paket-Tail (finance/career/…) kommt
-- generisch je Paket-Install ueber core.fn_sync_role_search_paths('core_ro') in fn_provision_package_roles
-- (Desired-State aus core.package_registry), kein finance-Hardcode. Bei Core-Apply
-- existiert noch kein Paket -> reine Basis; jeder Paket-Install recomputet den Tail dazu.
ALTER ROLE core_ro SET search_path = pg_catalog, agent, core;

-- Erlaubnisliste ("Nur Freigegebenes lesen"): in agent/core liest core_ro nur die hier
-- benannten Relationen; eine neue Tabelle ist unsichtbar, bis sie hier steht. Jeder Eintrag braucht einen belegten
-- Lesepfad (Workflow-Knoten unter __CRED_POSTGRES_CORE_RO__, Guide/Monitor-Frei-SQL, Monitor-Spec oder eine INVOKER-fn,
-- die core_ro aufruft); DEFINER-Fenster brauchen keinen Tabellen-Grant. Re-Apply: erst alles entziehen (Bestands-DBs
-- tragen noch einen Sammel-Grant + Default-Privilegien), dann die Liste grantieren -> nichts wird still neu lesbar.
-- Paket-Schemata oeffnet core.fn_provision_package_roles (eigenes Lesefenster, hier unberuehrt).
-- Gegenprobe: tests/db/core/test_core_ro_allowlist.sql (traegt die Liste bewusst ein zweites Mal).
GRANT USAGE ON SCHEMA agent, core TO core_ro;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA agent REVOKE SELECT ON TABLES FROM core_ro;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA core  REVOKE SELECT ON TABLES FROM core_ro;
REVOKE ALL ON ALL TABLES IN SCHEMA agent FROM core_ro;
REVOKE ALL ON ALL TABLES IN SCHEMA core  FROM core_ro;
DO $$
DECLARE v_t text;
BEGIN
    FOREACH v_t IN ARRAY ARRAY[
        'agent.core_contexts',           -- family-Leser (Orchestrator, Guide, Picker) + fn_resolve_sender/fn_person_lang; per_user-Zeilen sperrt RLS
        'agent.guide_onboarding_state',  -- Orchestrator 'Onboarding pin', Guide 'Household status read', fn_render_welcome
        'agent.monitor_triggers',        -- Monitor-Frei-SQL (Heimtabelle)
        'agent.monitor_observations',    -- Monitor-Frei-SQL (Audit-Log, Reparatur-Pfad)
        'core.config',                   -- reminders_menu liest reminders_from/until direkt; keine Secrets in config
        'core.help_catalog',             -- Orchestrator 'Load capabilities'
        'core.ui_texts',                 -- cost_report (wf-Labels) direkt; fn_ui_text(s), fn_hitl_texts
        'core.ui_languages',             -- cost_report/language_picker direkt; fn_person_lang, fn_ui_text(s)
        'core.package_registry',         -- fn_render_welcome, fn_stale_facts_count
        'core.context_validators',       -- fn_stale_facts_count (Monitor-Spec household_facts_freshness)
        'core.context_scopes'            -- dito
    ] LOOP
        IF to_regclass(v_t) IS NOT NULL THEN
            EXECUTE format('GRANT SELECT ON %s TO core_ro', v_t);
        END IF;
    END LOOP;
END $$;

-- Ausnahme: core.backup_key traegt den Backup-Schluessel und darf nie an eine
-- LLM-Leserolle. Der REVOKE lebt hier (wo der breite core-GRANT entsteht), damit ein
-- Routine-Re-Apply die ACL nicht still re-grantet. test_core_backup_key_acl.sql asserted das.
DO $$ BEGIN
    IF to_regclass('core.backup_key') IS NOT NULL THEN
        REVOKE ALL ON core.backup_key FROM core_ro;
    END IF;
    -- Gleiches Gesetz fuer den Pruef-Schluessel der Mini-App (wer ihn liest, faelscht jede Telegram-initData).
    -- test_core_app_secret_acl.sql asserted das.
    IF to_regclass('core.app_secret') IS NOT NULL THEN
        REVOKE ALL ON core.app_secret FROM core_ro;
    END IF;
END $$;

-- Deny-Liste ("strikt privat"): Tabellen mit fremden Gespraechen, Einmal-Codes
-- oder rohen Eingaengen sind fuer den Frei-SQL-Pfad (guide/monitor-LLM, Monitor-Specs) tabu. Zweiter Riegel hinter der
-- Erlaubnisliste: rutscht eine dieser Tabellen versehentlich auf die Liste, nimmt dieser REVOKE sie wieder zurueck. Die
-- *_chat_memory-Tabellen legt n8n zur Laufzeit an -> dynamisch ueber pg_tables. Die per_user-Kontext- und
-- Personen-Plan-Zeilen sperrt RLS (agent.core_init.sql / agent.advisor_init.sql). Test: test_core_ro_deny_acl.sql.
DO $$
DECLARE v_t text;
BEGIN
    FOR v_t IN
        SELECT format('%I.%I', schemaname, tablename) FROM pg_tables
         WHERE schemaname = 'agent'
           AND (right(tablename, 12) = '_chat_memory'
                OR tablename IN ('pairing_state', 'ingress_buffer', 'hitl_pending', 'hitl_cards',
                                 'advisor_plan_wishes', 'dispatch_followup',   -- Mitglieder-Wuensche (Wortlaut einer Person) + Knopf-Folge-Bindung
                                 'handoff_tasks',    -- vereinbarte Plan-Aufgaben (Wortlaut + Werte einer Person)
                                 'plan_reminder_declines',
                                 'advisor_accepted_alerts'))   -- Begruendung im Wortlaut des Owners
    LOOP
        EXECUTE format('REVOKE ALL ON %s FROM core_ro', v_t);
    END LOOP;
    -- /kosten: core.llm_usage zeigt, wann welcher Assistent lief (Tagesablauf des Owners) -> nur ueber
    -- core.fn_get_llm_cost_report, nie fuer den Frei-SQL-Pfad (ein Mitglied fragt den Guide); REVOKE der fn unten.
    IF to_regclass('core.llm_usage') IS NOT NULL THEN
        REVOKE ALL ON core.llm_usage FROM core_ro;
    END IF;
END $$;

-- Monitor-Specs: agent.fn_monitor_ro_eval fuehrt die gespeicherte Trigger-Abfrage als
-- SECURITY DEFINER mit Eigentuemer core_ro_eval aus — in einer DEFINER-fn lehnt PostgreSQL jeden Rollenwechsel ab, die
-- Abfrage kann die Leserechte also nicht ablegen. core_ro_eval ist NOLOGIN und erbt nur die Leserechte von core_ro
-- (Deny-Liste + RLS gelten mit); eigener Eigentuemer statt core_ro, damit eine Frei-SQL-Sitzung unter core_ro die fn
-- weder aendern noch droppen kann (nur der Eigentuemer darf das). Der Eigentuemerwechsel lebt hier (die Rolle existiert
-- erst ab hier; ein Superuser darf OWNER TO ohne CREATE-Recht, CREATE OR REPLACE in der R__ behaelt den Eigentuemer).
-- Kein EXECUTE an core_ro (die Frei-SQL-Sitzung braucht die fn nicht); die App-Rolle (Cron) hat EXECUTE per
-- Sammel-Grant in apply_schema.sh, die Paket-Rollen nicht.
DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'core_ro_eval') THEN
        CREATE ROLE core_ro_eval NOLOGIN;
    END IF;
END $$;
GRANT core_ro TO core_ro_eval;
DO $$ BEGIN
    IF to_regprocedure('agent.fn_monitor_ro_eval(text, text)') IS NOT NULL THEN
        ALTER FUNCTION agent.fn_monitor_ro_eval(text, text) OWNER TO core_ro_eval;
        REVOKE ALL ON FUNCTION agent.fn_monitor_ro_eval(text, text) FROM public, core_ro;
    END IF;
END $$;


-- EXECUTE auf das kombinierte Onboarding-Lesefenster core.fn_onboarding_status(text, text)
-- fuer core_ro. Der Guide (Core-Agent, core_ro) zeigt die frische Wiedereinstiegs-Checkliste ueber diese
-- eine fn (statt eines rohen UNION ueber agent.guide_onboarding_state + finance.onboarding_state) —
-- zentralisiert die Paket-Absenz-to_regclass-Logik. Das DEFINER-Fenster REVOKEt
-- PUBLIC in seiner R__ und grantet sonst nur die Paket-Rollen; der core_ro-Grant lebt deshalb hier am
-- Rollen-Ort (nicht in der fn-R__: die re-REVOKEt PUBLIC bei jedem Apply und wuerde diesen Grant nicht
-- erfassen). DEFINER-Hygiene bleibt: das Lesefenster ist strukturell auf *.onboarding_state begrenzt.
-- Guarded auf fn-Existenz (Apply-Order Baseline->V->R->util garantiert sie; Guard = idempotenter Backstop).
DO $$ BEGIN
    IF to_regprocedure('core.fn_onboarding_status(text, text)') IS NOT NULL THEN
        GRANT EXECUTE ON FUNCTION core.fn_onboarding_status(text, text) TO core_ro;   -- Grant muss auf die aktuelle Arity zeigen, sonst stiller permission denied
    END IF;
END $$;

-- EXECUTE auf das Discovery-Fenster core.fn_onboarding_pending_packages()
-- fuer core_ro. Der Guide bietet nach Haushalts-Abschluss generisch die offenen Paket-Onboardings an (liest
-- die fn unter core_ro). Das DEFINER-Fenster REVOKEt PUBLIC in seiner R__ und grantet sonst nichts -> der
-- core_ro-Grant lebt hier am Rollen-Ort (nicht in der fn-R__: die re-REVOKEt PUBLIC bei jedem Apply und
-- wuerde diesen Grant nicht erfassen). Keine Paket-Rollen (kein Paket-Agent konsumiert die Liste). Guarded
-- auf fn-Existenz (idempotenter Backstop; Apply-Order Baseline->V->R->util garantiert sie).
DO $$ BEGIN
    IF to_regprocedure('core.fn_onboarding_pending_packages()') IS NOT NULL THEN
        GRANT EXECUTE ON FUNCTION core.fn_onboarding_pending_packages() TO core_ro;
    END IF;
END $$;

-- EXECUTE auf das DB-getriebene Menue-Lesefenster
-- core.fn_onboarding_overview(text) fuer core_ro (V016 droppt die no-arg-Form). core.sub_send_onboarding_menu (laeuft unter
-- __CRED_POSTGRES_CORE_RO__) liest damit den kompletten Menue-Zustand (Core-Haushalt + alle aktiven
-- Pakete) ueber eine fn — kein build-time-Sektions-Read, kein Paket-Literal (core_literal #5).
-- Grant lebt hier am Rollen-Ort (nicht in der fn-R__: die re-REVOKEt PUBLIC bei jedem Apply und wuerde
-- diesen Grant nicht erfassen). Keine Paket-Rollen (nur der Core-Host-Menue-Sub konsumiert die fn).
-- Guarded auf fn-Existenz (idempotenter Backstop; Apply-Order Baseline->V->R->util garantiert sie).
DO $$ BEGIN
    IF to_regprocedure('core.fn_onboarding_overview(text)') IS NOT NULL THEN
        GRANT EXECUTE ON FUNCTION core.fn_onboarding_overview(text) TO core_ro;   -- Grant muss auf die aktuelle Arity zeigen
    END IF;
END $$;

-- Onboarding-Plan-Schritt: derselbe Menue-Sub liest den Plan-Zustand je Berater-Domaene ueber das
-- DEFINER-Fenster core.fn_advisor_plan_status(text) (eigene fn, nicht in der Overview: deren Cron-/Karten-Aufrufer
-- brauchen nur die Abschnitte). Grant am Rollen-Ort (die R__ re-REVOKEt PUBLIC). Keine Paket-Rollen.
DO $$ BEGIN
    IF to_regprocedure('core.fn_advisor_plan_status(text)') IS NOT NULL THEN
        GRANT EXECUTE ON FUNCTION core.fn_advisor_plan_status(text) TO core_ro;
    END IF;
    -- Stand des Plan-Gespraechs ("fortsetzen, Teil 4 von 9", "noch 2 Eintraege") fuer Menue und Erinnerungstexte (DEFINER-Fenster,
    -- Personen-Regel und Frei-SQL-Schutz in der fn; nur Zaehlwerte, keine Plan-Texte).
    IF to_regprocedure('core.fn_advisor_progress(jsonb)') IS NOT NULL THEN
        GRANT EXECUTE ON FUNCTION core.fn_advisor_progress(jsonb) TO core_ro;
    END IF;
END $$;

-- Naechster Schritt: Orchestrator, Guide und Menue lesen den einen naechsten Schritt bzw. die
-- Beispielfrage unter core_ro ueber die DEFINER-Fenster. Grant am Rollen-Ort (die R__ re-REVOKEn PUBLIC). Keine Paket-Rollen.
DO $$ BEGIN
    IF to_regprocedure('core.fn_get_next_step(jsonb)') IS NOT NULL THEN
        GRANT EXECUTE ON FUNCTION core.fn_get_next_step(jsonb) TO core_ro;
    END IF;
    IF to_regprocedure('core.fn_get_next_step_example(text,jsonb)') IS NOT NULL THEN
        GRANT EXECUTE ON FUNCTION core.fn_get_next_step_example(text, jsonb) TO core_ro;
    END IF;
    -- Kinder-Sicht: Hilfe-Agent (Knotenwahl) und Monitor-Eingang fragen die eine Regel unter core_ro.
    IF to_regprocedure('core.fn_sender_sees_household(text)') IS NOT NULL THEN
        GRANT EXECUTE ON FUNCTION core.fn_sender_sees_household(text) TO core_ro;
    END IF;
END $$;

-- Roter Faden: das /reminders-Menue (core.sub_send_reminders_menu, unter __CRED_POSTGRES_CORE_RO__) liest sein
-- Datenmodell ueber das DEFINER-Fenster core.fn_reminders_overview(text). Grant am Rollen-Ort (die R__ re-REVOKEt PUBLIC).
DO $$ BEGIN
    IF to_regprocedure('core.fn_reminders_overview(text)') IS NOT NULL THEN
        GRANT EXECUTE ON FUNCTION core.fn_reminders_overview(text) TO core_ro;
    END IF;
END $$;

-- EXECUTE auf die Owner-Begruessung core.fn_render_welcome(text) fuer core_ro (der Orchestrator
-- liest sie im /start-Zweig 'Start onboarding read' unter __CRED_POSTGRES_CORE_RO__, mit der Owner-Sprache). Die fn
-- REVOKEt PUBLIC in ihrer R__ -> Grant hier am Rollen-Ort (Muster oben). Guarded auf fn-Existenz.
DO $$ BEGIN
    IF to_regprocedure('core.fn_render_welcome(text)') IS NOT NULL THEN
        GRANT EXECUTE ON FUNCTION core.fn_render_welcome(text) TO core_ro;
    END IF;
END $$;

-- Karte-offen-Sperre: EXECUTE auf agent.fn_get_hitl_pending_state(bigint) fuer core_ro — der Orchestrator-
-- Pre-Router ('Card open check') liest unter __CRED_POSTGRES_CORE_RO__. DEFINER (agent.hitl_pending steht auf der
-- Deny-Liste oben); die fn REVOKEt PUBLIC in ihrer R__ -> Grant hier am Rollen-Ort (Muster oben). Guarded auf fn-Existenz.
DO $$ BEGIN
    IF to_regprocedure('agent.fn_get_hitl_pending_state(bigint)') IS NOT NULL THEN
        GRANT EXECUTE ON FUNCTION agent.fn_get_hitl_pending_state(bigint) TO core_ro;
    END IF;
END $$;

-- Router-Flag user_style: 'Resolve sender' (core_ro) ruft das DEFINER-Fenster agent.fn_chat_style(bigint); *_chat_memory steht auf
-- der Deny-Liste oben, nur die Stil-Stufe verlaesst die fn. Die fn REVOKEt PUBLIC -> Grant hier am Rollen-Ort.
DO $$ BEGIN
    IF to_regprocedure('agent.fn_chat_style(bigint)') IS NOT NULL THEN
        GRANT EXECUTE ON FUNCTION agent.fn_chat_style(bigint) TO core_ro;
    END IF;
END $$;

-- /kosten: das Owner-Gate von core.fn_get_llm_cost_report(jsonb) haengt an der uebergebenen chat_id; im Frei-SQL-Pfad waehlt
-- das Modell sie selbst. Darum kein EXECUTE fuer core_ro (core_ro_eval erbt); core.sub_send_cost_report liest mit der
-- Haupt-Credential. Ausdruecklicher REVOKE: Bestands-Installationen tragen den frueheren Grant.
DO $$ BEGIN
    IF to_regprocedure('core.fn_get_llm_cost_report(jsonb)') IS NOT NULL THEN
        REVOKE ALL ON FUNCTION core.fn_get_llm_cost_report(jsonb) FROM core_ro;
    END IF;
END $$;

-- EXECUTE auf den Aktualitaets-Waechter core.fn_stale_facts_count() fuer core_ro — fn_monitor_acquire
-- fuehrt die gespeicherte Spec 'SELECT core.fn_stale_facts_count()' als core_ro aus (agent.fn_monitor_ro_eval). Expliziter
-- Grant am Rollen-Ort (nicht auf den PUBLIC-Default verlassen). Guarded auf fn-Existenz.
DO $$ BEGIN
    IF to_regprocedure('core.fn_stale_facts_count()') IS NOT NULL THEN
        GRANT EXECUTE ON FUNCTION core.fn_stale_facts_count() TO core_ro;
    END IF;
END $$;

-- Instandhaltungsruecklage: die Paket-View finance.maintenance_reserve_status ruft (ueber die INVOKER-fn
-- finance.fn_maintenance_reserve_rate) core.fn_config_require. core_ro liest core.config ohnehin direkt (Erlaubnisliste oben,
-- keine Secrets in config) -> EXECUTE auf das read-all-Fenster gibt keine neue Sicht frei, verhindert aber den stillen
-- "permission denied for function fn_config_require", wenn der Monitor (core_ro / core_ro_eval) eine Paket-View mit
-- Config-Lesezugriff abfragt. Grant am Rollen-Ort (die fn-R__ re-REVOKEt PUBLIC). Guarded auf fn-Existenz.
DO $$ BEGIN
    IF to_regprocedure('core.fn_config_get(text, text, text)') IS NOT NULL THEN
        GRANT EXECUTE ON FUNCTION core.fn_config_get(text, text, text) TO core_ro;
    END IF;
    IF to_regprocedure('core.fn_config_require(text, text, text)') IS NOT NULL THEN
        GRANT EXECUTE ON FUNCTION core.fn_config_require(text, text, text) TO core_ro;
    END IF;
END $$;
