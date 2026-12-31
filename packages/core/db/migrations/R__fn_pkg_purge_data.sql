-- ============================================================
-- fn_pkg_purge_data (ATOMIC — Cross-Schema-Host-Daten eines Pakets purgen, --purge)
--   Loescht die paket-besessenen Zeilen, die ausserhalb des Paket-Schemas liegen und daher von
--   `DROP SCHEMA <pkg> CASCADE` nicht erfasst werden (Host-Registries in core/agent). Alles
--   `WHERE package=<pkg>`. Aufgerufen vom CLI-Uninstall (`pkg_cmd_uninstall --purge`) innerhalb
--   einer psql-Transaktion zusammen mit DROP SCHEMA/ROLE/Registry-Dereg (PG-DDL ist transaktional
--   -> all-or-nothing). Paket-eigene Tabellen (z. B. finance.onboarding_state) fallen mit
--   DROP SCHEMA <pkg> CASCADE, nicht hier.
--   Eingabe: p jsonb {package (Pflicht, ^[a-z][a-z0-9_]*$)}.
--
--   Reihenfolge (Finalizer-Muster, docs/package-contract.md §6):
--     1. core.protected_contexts — Schutz-Registry zuerst: hebt den BEFORE-DELETE-Trigger
--        agent.trg_core_contexts_protect fuer Schritt 2 (der un-committete DELETE ist der eigenen
--        Transaktion sichtbar -> der Trigger findet kein EXISTS mehr).
--     2. agent.core_contexts — Instructions + facts-Sidecars + agent-Plan-Docs.
--     3. core.context_validators + core.context_scopes + core.context_renderers + core.advisors +
--        core.cron_labels + core.callback_handlers + core.app_screens + core.chat_lists + core.rate_providers + core.prompt_kinds (samt ihrer
--        offenen Fragen) — vor dem (CLI-seitigen) DROP SCHEMA,
--        sonst zeigen validate_fn/render_fn/review_fn/handler_fn auf eine gedroppte fn (Orphan-Dispatch-Ziel
--        in den generischen Core-Wrappern).
--        Nicht core.ui_texts: der Textkatalog bildet die gebuendelten Dateien ab, unabhaengig vom Installationsstand
--        (Onboarding-Menue und Absagen des Dienstes nennen auch nicht installierte Pakete beim Namen); Pakete, die das Release
--        verlassen, raeumt der Seed (seed_data.sh _seed_ui_texts).
--        Vor core.cron_labels: agent.reminder_prefs der cron_keys des Pakets (kein FK, nicht gezaehlt).
--     3b. agent.monitor_triggers WHERE package=<pkg> AND origin='user' — paket-erzeugte Monitor-Trigger
--        (z. B. advisor-Plan-Trigger). Host-Tabelle, von DROP SCHEMA <pkg> nicht erreicht. `origin='user'`-
--        Guard: ein origin='core'-Trigger blockt sonst den Protect-Trigger -> Abbruch der Purge-Transaktion.
--     3b'. agent.handoff_tasks WHERE package=<pkg> — vereinbarte Plan-Aufgaben (Uebergabe Berater -> Buchhalter);
--        agent.plan_reminder_declines + agent.advisor_accepted_alerts WHERE package=<pkg>; core.notification_state unter <pkg>[:<sub>] (schon vor
--        Schritt 1), advisor:<domain> und plan_rollout mit Key <domain>:* der Paket-Domains (core.advisors);
--        agent.advisor_plans dieser Domains (Count advisor_plans).
--     3c. Trigger, die eine Monitor-Methode des Pakets benutzen (acquisition_method in
--        core.monitor_acquisition_methods WHERE package=<pkg>, origin='user'), auch die vom Core-Monitor-
--        Agenten angelegten (package='core', daher von 3b nicht erfasst), explizit und gezaehlt; danach die
--        Methoden-Zeilen selbst (der FK auf method ist NO ACTION -> Reihenfolge tragend). Ein origin='core'-
--        Trigger auf einer Paket-Methode bricht die Purge laut ab (Protect-Trigger), kein stilles Loeschen.
--     4. core.services + core.config — Alias-Map + Config-Zeilen des Pakets.
--     5. core.schema_version — Migrations-Ledger des Pakets (Flyway-`clean`-Muster): ohne diese Raeumung
--        ueberspringt ein Re-Install die versionierten Paket-Migrationen, deren Effekt mit `DROP SCHEMA <pkg>`
--        verschwunden ist.
--
--   Guards: leerer/ungueltiger package -> {ok:false, reason}; package='core' -> {ok:false} (der
--     privilegierte Host ist nie purgebar, Backstop zusaetzlich zum CLI-Reject).
--   SECURITY INVOKER: laeuft mit den Rechten des aufrufenden Superuser-CLI, kein DEFINER-Eskalations-
--     Fenster (es loescht in core und agent, beide gehoeren dem Host). search_path=pg_catalog gepinnt.
--   Rueckgabe: {ok:true, package, protected, contexts, validators, scopes, renderers, advisors, cron_labels,
--     callback_handlers, app_screens, chat_lists, rate_providers, prompt_kinds (Arten; ihre offenen Fragen gehen mit), monitor_triggers, advisor_plans, method_triggers, acquisition_methods, services, config,
--     schema_version} (Loesch-Counts).
--   Atomar: RAISE -> Rollback (Trigger laufen in derselben Transaktion).
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_pkg_purge_data(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog
AS $$
DECLARE
    v_pkg        TEXT := trim(COALESCE(p->>'package', ''));
    v_protected  INT;
    v_contexts   INT;
    v_validators INT;
    v_scopes     INT;
    v_renderers  INT;
    v_advisors   INT;
    v_cronlabels INT;
    v_cbhandlers INT;
    v_appscreens INT;
    v_chatlists  INT;
    v_rateprov   INT;
    v_promptkinds INT;
    v_triggers   INT;
    v_mtriggers  INT;
    v_methods    INT;
    v_services   INT;
    v_config     INT;
    v_ledger     INT;
    v_domains    TEXT[];
    v_plans      INT;
BEGIN
    IF v_pkg = '' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'package must be non-empty');
    END IF;
    IF v_pkg !~ '^[a-z][a-z0-9_]*$' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'invalid package name (expect ^[a-z][a-z0-9_]*$): ' || v_pkg);
    END IF;
    IF v_pkg = 'core' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'the privileged core host cannot be purged');
    END IF;

    -- 0. Merker unter <pkg> und <pkg>:<sub> haengen an IDs, die eine Neuinstallation neu vergibt.
    DELETE FROM core.notification_state WHERE split_part(source, ':', 1) = v_pkg;

    -- core.advisors faellt in Schritt 3; die Domains werden danach noch gebraucht.
    v_domains := ARRAY(SELECT a.domain FROM core.advisors a WHERE a.package = v_pkg);

    -- 1. Schutz-Registry zuerst (Finalizer loesen).
    DELETE FROM core.protected_contexts WHERE package = v_pkg;
    GET DIAGNOSTICS v_protected = ROW_COUNT;

    -- 2. paket-besessene Context-Zeilen.
    DELETE FROM agent.core_contexts WHERE package = v_pkg;
    GET DIAGNOSTICS v_contexts = ROW_COUNT;

    -- 3. Validator-/Renderer-/Advisor-Registries (vor DROP SCHEMA, sonst Orphan-validate_fn/render_fn/review_fn).
    DELETE FROM core.context_validators WHERE package = v_pkg;
    GET DIAGNOSTICS v_validators = ROW_COUNT;
    -- core.context_scopes: Scope-/Permission-Registry, von DROP SCHEMA <pkg> nicht erreicht (Core-Tabelle);
    -- keine fn-Bezeichner, aber sonst bliebe eine tote Scope-Zeile zurueck.
    DELETE FROM core.context_scopes WHERE package = v_pkg;
    GET DIAGNOSTICS v_scopes = ROW_COUNT;
    DELETE FROM core.context_renderers WHERE package = v_pkg;
    GET DIAGNOSTICS v_renderers = ROW_COUNT;
    DELETE FROM core.advisors WHERE package = v_pkg;
    GET DIAGNOSTICS v_advisors = ROW_COUNT;
    -- core.cron_labels: Chat-Toggle-Registry der opt-in Crons, von DROP SCHEMA <pkg> nicht erreicht (Core-Tabelle);
    -- sonst bliebe eine tote Toggle-/Label-Zeile.
    -- Personen-Einstellungen der Reminder dieses Pakets zuerst (kein FK auf cron_labels, s. agent.reminder_prefs_init).
    DELETE FROM agent.reminder_prefs rp USING core.cron_labels l WHERE l.cron_key = rp.cron_key AND l.package = v_pkg;
    DELETE FROM core.cron_labels WHERE package = v_pkg;
    GET DIAGNOSTICS v_cronlabels = ROW_COUNT;
    -- core.callback_handlers: Callback-Dispatch-Registry, vor DROP SCHEMA, sonst zeigt handler_fn auf eine
    -- gedroppte Paket-fn (Orphan-Dispatch-Ziel im generischen Dispatcher).
    DELETE FROM core.callback_handlers WHERE package = v_pkg;
    GET DIAGNOSTICS v_cbhandlers = ROW_COUNT;
    -- core.app_screens (Mini-App, §3.12): Bildschirm-Registry; gleiche Begruendung wie callback_handlers.
    DELETE FROM core.app_screens WHERE package = v_pkg;
    GET DIAGNOSTICS v_appscreens = ROW_COUNT;
    -- core.chat_lists (Listen im Chat, §3.13): gleiche Begruendung wie callback_handlers.
    DELETE FROM core.chat_lists WHERE package = v_pkg;
    GET DIAGNOSTICS v_chatlists = ROW_COUNT;
    -- core.rate_providers (Wechselkurs-Anbieter, §3.14): gleiche Begruendung (rate_fn zeigte auf eine gedroppte Paket-fn).
    DELETE FROM core.rate_providers WHERE package = v_pkg;
    GET DIAGNOSTICS v_rateprov = ROW_COUNT;
    -- core.prompt_kinds (offene Frage, Paket-Arten): erst die Fragen dieser Arten (agent.chat_prompts.kind zeigt ohne
    -- CASCADE auf die Art), dann die Arten; sonst zeigte answer_fn auf eine gedroppte Paket-fn.
    DELETE FROM agent.chat_prompts c USING core.prompt_kinds k WHERE k.kind = c.kind AND k.package = v_pkg;
    DELETE FROM core.prompt_kinds WHERE package = v_pkg;
    GET DIAGNOSTICS v_promptkinds = ROW_COUNT;

    -- 3b. Paket-besessene Monitor-Trigger (Host-Tabelle agent.monitor_triggers, von DROP SCHEMA <pkg>
    --     nicht erreicht). `AND origin='user'` ist Pflicht: ein origin='core'-Trigger loest den
    --     BEFORE-DELETE-Block (agent.trg_monitor_triggers_protect) aus und bricht die gesamte atomare
    --     Purge-Transaktion ab. Paket-Trigger sind immer 'user'.
    DELETE FROM agent.monitor_triggers WHERE package = v_pkg AND origin = 'user';
    GET DIAGNOSTICS v_triggers = ROW_COUNT;
    -- 3b'. Vereinbarte Plan-Aufgaben des Pakets (Uebergabe Berater -> Buchhalter, Host-Tabelle agent.handoff_tasks,
    --      package = Purge-Owner). Der Endzustand-Trigger sperrt nur UPDATE, DELETE geht durch.
    DELETE FROM agent.handoff_tasks WHERE package = v_pkg;
    DELETE FROM agent.plan_reminder_declines WHERE package = v_pkg;
    DELETE FROM agent.advisor_accepted_alerts WHERE package = v_pkg;
    -- Merker des Pakets und der Berater-Engine seiner Domains, sonst fragen sie nach einem Re-Install nie wieder.
    DELETE FROM core.notification_state n
     WHERE split_part(n.source, ':', 1) = v_pkg
        OR (split_part(n.source, ':', 1) = 'advisor' AND split_part(n.source, ':', 2) = ANY (v_domains))
        OR (n.source = 'plan_rollout' AND split_part(n.key, ':', 1) = ANY (v_domains))
        OR (n.source = 'plan_rollout_row' AND split_part(n.key, ':', 2) = ANY (v_domains))
        OR (n.source = 'advisor_row' AND split_part(split_part(n.key, '/', 1), ':', 2) = ANY (v_domains));
    -- Das Plan-Dokument faellt in Schritt 2 mit; ohne diese Zeile bliebe ein aktiver Plan ohne Dokument (Wuensche per CASCADE).
    DELETE FROM agent.advisor_plans WHERE domain = ANY (v_domains);
    GET DIAGNOSTICS v_plans = ROW_COUNT;

    -- 3c. Trigger auf den Monitor-Methoden des Pakets (auch package='core'), dann die Methoden (FK NO ACTION).
    DELETE FROM agent.monitor_triggers t
     USING core.monitor_acquisition_methods m
     WHERE m.method = t.acquisition_method AND m.package = v_pkg AND t.origin = 'user';
    GET DIAGNOSTICS v_mtriggers = ROW_COUNT;
    DELETE FROM core.monitor_acquisition_methods WHERE package = v_pkg;
    GET DIAGNOSTICS v_methods = ROW_COUNT;

    -- 4. Service-Alias-Map + Config-Zeilen.
    DELETE FROM core.services WHERE package = v_pkg;
    GET DIAGNOSTICS v_services = ROW_COUNT;
    DELETE FROM core.config WHERE package = v_pkg;
    GET DIAGNOSTICS v_config = ROW_COUNT;

    -- 5. Migrations-Ledger (Flyway-clean): damit der Re-Install die Paket-V-Migrationen erneut sieht.
    DELETE FROM core.schema_version WHERE package = v_pkg;
    GET DIAGNOSTICS v_ledger = ROW_COUNT;

    RETURN jsonb_build_object(
        'ok',               true,
        'package',          v_pkg,
        'protected',        v_protected,
        'contexts',         v_contexts,
        'validators',       v_validators,
        'scopes',           v_scopes,
        'renderers',        v_renderers,
        'advisors',         v_advisors,
        'cron_labels',      v_cronlabels,
        'callback_handlers', v_cbhandlers,
        'app_screens',      v_appscreens,
        'chat_lists',       v_chatlists,
        'rate_providers',   v_rateprov,
        'prompt_kinds',     v_promptkinds,
        'monitor_triggers', v_triggers,
        'advisor_plans',    v_plans,
        'method_triggers',  v_mtriggers,
        'acquisition_methods', v_methods,
        'services',         v_services,
        'config',           v_config,
        'schema_version',   v_ledger
    );
END;
$$;
