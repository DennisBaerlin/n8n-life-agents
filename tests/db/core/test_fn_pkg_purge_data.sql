-- tests/db/core/test_fn_pkg_purge_data.sql
-- core.fn_pkg_purge_data — atomarer Cross-Schema-Daten-Purge eines Pakets.
--   Loescht in Finalizer-Reihenfolge die paket-besessenen Host-Zeilen (alle WHERE package=<pkg>):
--     protected_contexts -> core_contexts (Trigger entschaerft) -> context_validators/_renderers/advisors/
--     cron_labels/callback_handlers -> core.services + core.config + core.schema_version. Nicht: DROP SCHEMA/ROLE.
--   Atomar (RAISE->Rollback), SECURITY INVOKER (Superuser-CLI), package='core' -> {ok:false}.
-- db_test hat kein seed_data -> der Test seedet ein Fake-Paket 'zz' selbst in allen betroffenen Tabellen
--   (finance allein hat 0 core.services-Zeilen -> ohne eigene zz-Zeile bliebe der services-DELETE
--   ungeprueft) + eine 'core'-Zeile als Ueberlebens-Beweis.
BEGIN;

DO $$
DECLARE
  v_res JSONB;
BEGIN
  -- ---- Setup: Fake-Paket 'zz' in allen betroffenen Tabellen ----
  -- 2x core_contexts (eine geschuetzt/registriert, eine frei) + 1 'core'-Context als Ueberlebens-Beweis.
  INSERT INTO agent.core_contexts (name, description, load_strategy, content, package)
  VALUES ('zz_agent_instructions', 'x', 'static', 'body', 'zz'),
         ('zz_lazy_doc',           'x', 'lazy',   'body', 'zz'),
         ('zz_keep_core',          'x', 'lazy',   'body', 'core');   -- package='core' -> muss ueberleben
  INSERT INTO core.protected_contexts (context_name, package)
  VALUES ('zz_agent_instructions', 'zz'),
         ('zz_keep_core',          'core');                          -- core-Schutz -> MUSS ueberleben
  INSERT INTO core.context_validators (context_name, validate_fn, package)
  VALUES ('zz_profile', 'zz.fn_validate_zz', 'zz');
  -- Scope-/Permission-Registry; package-besessen -> muss mitgepurgt werden.
  INSERT INTO core.context_scopes (context_name, scope, write_permission, package)
  VALUES ('zz_scope', 'household', 'owner_only', 'zz');
  -- Render- + Advisor-Registry (sonst Orphan-Zeilen nach dem Uninstall).
  INSERT INTO core.context_renderers (context_name, render_fn, package)
  VALUES ('zz_render', 'zz.fn_render_zz', 'zz');
  INSERT INTO core.advisors (domain, plan_context, review_fn, package)
  VALUES ('zz', 'zz_planning', 'zz.fn_advisor_review_zz', 'zz'),
         ('core_keep', 'core_planning', 'core.fn_keep_advisor', 'core');   -- core-Advisor -> muss ueberleben
  -- Cron-Toggle-/Label-Registry + Callback-Dispatch-Registry; package-besessen -> muss mitgepurgt werden.
  INSERT INTO core.cron_labels (cron_key, package)
  VALUES ('zz_cron', 'zz');
  INSERT INTO core.callback_handlers (prefix, handler_fn, package)
  VALUES ('zz', 'zz.fn_handle_zz', 'zz');
  INSERT INTO core.app_screens (screen, package, handler_fn)
  VALUES ('zz_screen', 'zz', 'zz.fn_app_screen_zz');
  INSERT INTO core.chat_lists (list_key, package, handler_fn)
  VALUES ('zz_list', 'zz', 'zz.fn_list_card_zz');
  INSERT INTO core.rate_providers (package, rate_fn) VALUES ('zz', 'zz.fn_rate_zz');
  INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply) VALUES ('zz_kind', 'zz.fn_prompt_answer_zz', 'zz', 'supersede');
  INSERT INTO agent.chat_prompts (chat_id, agent, kind, status) VALUES ('test_zz_purge', 'agent.zz', 'zz_kind', 'open');
  -- Textkatalog: Abbild der gebuendelten Dateien, unabhaengig vom Installationsstand (Menue und Absagen des Dienstes nennen auch
  -- nicht installierte Pakete beim Namen) -> muss die Purge ueberleben (der Seed raeumt Pakete, die das Release verlassen).
  INSERT INTO core.ui_texts (key, lang, text, package)
  VALUES ('zz.hitl.x', 'de', 'x', 'zz'), ('zz.hitl.x', 'en', 'x', 'zz');
  INSERT INTO core.services (name, workflow_id, description, package)
  VALUES ('zz:service', 'wf_zz', 'x', 'zz');   -- Nicht-Core = qualifiziert '<pkg>:<alias>' (services_name_package_check)
  INSERT INTO core.config (category, key, value, package)
  VALUES ('zz', 'k1', 'v1', 'zz');
  -- Migrations-Ledger: eine zz-Zeile (muss weg, sonst ueberspringt der
  -- Re-Install die V-Migrationen) + eine core-Zeile (muss ueberleben).
  INSERT INTO core.schema_version (version, filename, kind, package)
  VALUES ('Vzz001', 'Vzz001__zz.sql', 'versioned', 'zz'),
         ('Vzz_keep_core', 'x.sql',   'versioned', 'core');
  -- Advisor<->Monitor: paket-besessene Monitor-Trigger (Host-Tabelle). zz-user -> muss weg;
  -- core -> muss ueberleben; ein als package='zz' fehl-getaggter origin='core' -> muss ueberleben
  -- und darf die Purge nicht abbrechen (Protect-Trigger blockt nur, wenn der DELETE ihn trifft).
  INSERT INTO agent.monitor_triggers (domain, package, origin, label, trigger_type,
       acquisition_method, due_date, check_interval)
  VALUES ('zz',  'zz',   'user', 'zz_user_trigger',  'date', 'none', '2099-01-01', interval '7 days'),
         ('zz',  'core', 'core', 'zz_core_keep',     'date', 'none', '2099-01-01', interval '7 days'),
         ('zz',  'zz',   'core', 'zz_mistag_core',   'date', 'none', '2099-01-01', interval '7 days');

  -- ---- (1) Finalizer-Order-Beweis (warum protected_contexts zuerst muss):
  --      solange die Schutz-Registry-Zeile steht, blockt der BEFORE-DELETE-Trigger. ----
  BEGIN
    DELETE FROM agent.core_contexts WHERE name = 'zz_agent_instructions';
    RAISE EXCEPTION 'FAIL purge [finalizer]: DELETE eines geschuetzten Contexts vor Registry-Entfernung akzeptiert';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF;   -- erwartet: Protect-Trigger blockt
  END;

  -- ---- (2) Guard: package='core' -> {ok:false}, kein DELETE ----
  v_res := core.fn_pkg_purge_data(jsonb_build_object('package', 'core'));
  IF (v_res->>'ok')::bool THEN RAISE EXCEPTION 'FAIL purge [core-guard]: package=core gab ok=true (%)', v_res; END IF;
  IF NOT EXISTS (SELECT 1 FROM agent.core_contexts WHERE name = 'zz_keep_core')
     THEN RAISE EXCEPTION 'FAIL purge [core-guard]: core-Zeile faelschlich geloescht'; END IF;

  -- ---- (3) Guard: leerer/ungueltiger package -> {ok:false} ----
  v_res := core.fn_pkg_purge_data(jsonb_build_object('package', ''));
  IF (v_res->>'ok')::bool THEN RAISE EXCEPTION 'FAIL purge [empty]: leerer package gab ok=true (%)', v_res; END IF;
  v_res := core.fn_pkg_purge_data(jsonb_build_object('package', 'ZZ-bad'));
  IF (v_res->>'ok')::bool THEN RAISE EXCEPTION 'FAIL purge [invalid]: ungueltiger Name gab ok=true (%)', v_res; END IF;

  -- ---- (4) Purge 'zz': loescht alle Mengen, Counts == geseedete Zeilen, Trigger blockt nicht ----
  v_res := core.fn_pkg_purge_data(jsonb_build_object('package', 'zz'));
  IF NOT (v_res->>'ok')::bool THEN RAISE EXCEPTION 'FAIL purge: ok=false (%)', v_res; END IF;
  IF (v_res->>'protected')::int  <> 1 THEN RAISE EXCEPTION 'FAIL purge: protected-Count != 1 (%)', v_res; END IF;
  IF (v_res->>'contexts')::int   <> 2 THEN RAISE EXCEPTION 'FAIL purge: contexts-Count != 2 (%)', v_res; END IF;
  IF (v_res->>'validators')::int <> 1 THEN RAISE EXCEPTION 'FAIL purge: validators-Count != 1 (%)', v_res; END IF;
  IF (v_res->>'scopes')::int     <> 1 THEN RAISE EXCEPTION 'FAIL purge: scopes-Count != 1 (%)', v_res; END IF;
  IF (v_res->>'renderers')::int  <> 1 THEN RAISE EXCEPTION 'FAIL purge: renderers-Count != 1 (%)', v_res; END IF;
  IF (v_res->>'advisors')::int   <> 1 THEN RAISE EXCEPTION 'FAIL purge: advisors-Count != 1 (%)', v_res; END IF;
  IF (v_res->>'cron_labels')::int <> 1 THEN RAISE EXCEPTION 'FAIL purge: cron_labels-Count != 1 (%)', v_res; END IF;
  IF (v_res->>'callback_handlers')::int <> 1 THEN RAISE EXCEPTION 'FAIL purge: callback_handlers-Count != 1 (%)', v_res; END IF;
  IF (v_res->>'app_screens')::int <> 1 THEN RAISE EXCEPTION 'FAIL purge: app_screens-Count != 1 (%)', v_res; END IF;
  IF (v_res->>'chat_lists')::int <> 1 THEN RAISE EXCEPTION 'FAIL purge: chat_lists-Count != 1 (%)', v_res; END IF;
  IF (v_res->>'rate_providers')::int <> 1 THEN RAISE EXCEPTION 'FAIL purge: rate_providers-Count != 1 (%)', v_res; END IF;
  IF (v_res->>'prompt_kinds')::int <> 1 THEN RAISE EXCEPTION 'FAIL purge: prompt_kinds-Count != 1 (%)', v_res; END IF;
  IF v_res ? 'ui_texts' THEN RAISE EXCEPTION 'FAIL purge: ui_texts gehoert nicht mehr zur Purge (%)', v_res; END IF;
  IF (v_res->>'services')::int   <> 1 THEN RAISE EXCEPTION 'FAIL purge: services-Count != 1 (%)', v_res; END IF;
  IF (v_res->>'config')::int     <> 1 THEN RAISE EXCEPTION 'FAIL purge: config-Count != 1 (%)', v_res; END IF;
  IF (v_res->>'schema_version')::int <> 1 THEN RAISE EXCEPTION 'FAIL purge: schema_version-Count != 1 (%)', v_res; END IF;
  -- M1: nur der origin='user'-zz-Trigger wird geraeumt (1); die mistag-core-Zeile nicht (origin-Guard).
  IF (v_res->>'monitor_triggers')::int <> 1 THEN RAISE EXCEPTION 'FAIL purge: monitor_triggers-Count != 1 (%)', v_res; END IF;

  -- nichts mit package='zz' bleibt (inkl. Ledger) — ausser der origin='core'-mistag (s. Assert [M1] unten)
  IF EXISTS (SELECT 1 FROM agent.monitor_triggers WHERE package='zz' AND origin='user')
     THEN RAISE EXCEPTION 'FAIL purge: zz-user-Trigger nach Purge noch da'; END IF;
  IF EXISTS (SELECT 1 FROM agent.core_contexts      WHERE package='zz')
  OR EXISTS (SELECT 1 FROM core.protected_contexts  WHERE package='zz')
  OR EXISTS (SELECT 1 FROM core.context_validators  WHERE package='zz')
  OR EXISTS (SELECT 1 FROM core.context_scopes      WHERE package='zz')
  OR EXISTS (SELECT 1 FROM core.context_renderers   WHERE package='zz')
  OR EXISTS (SELECT 1 FROM core.advisors            WHERE package='zz')
  OR EXISTS (SELECT 1 FROM core.cron_labels         WHERE package='zz')
  OR EXISTS (SELECT 1 FROM core.callback_handlers   WHERE package='zz')
  OR EXISTS (SELECT 1 FROM core.app_screens         WHERE package='zz')
  OR EXISTS (SELECT 1 FROM core.chat_lists          WHERE package='zz')
  OR EXISTS (SELECT 1 FROM core.rate_providers      WHERE package='zz')
  OR EXISTS (SELECT 1 FROM core.prompt_kinds        WHERE package='zz')
  OR EXISTS (SELECT 1 FROM agent.chat_prompts       WHERE kind='zz_kind')
  OR EXISTS (SELECT 1 FROM core.services            WHERE package='zz')
  OR EXISTS (SELECT 1 FROM core.config              WHERE package='zz')
  OR EXISTS (SELECT 1 FROM core.schema_version      WHERE package='zz')
     THEN RAISE EXCEPTION 'FAIL purge: zz-Restzeilen nach Purge vorhanden'; END IF;

  -- ---- (5) Core-Zeilen ueberleben (Scope ist exakt package=<pkg>) ----
  IF NOT EXISTS (SELECT 1 FROM agent.core_contexts     WHERE name='zz_keep_core' AND package='core')
     THEN RAISE EXCEPTION 'FAIL purge: core-Context geloescht (Scope-Leck)'; END IF;
  IF NOT EXISTS (SELECT 1 FROM core.protected_contexts WHERE context_name='zz_keep_core' AND package='core')
     THEN RAISE EXCEPTION 'FAIL purge: core-Schutzzeile geloescht (Scope-Leck)'; END IF;
  IF NOT EXISTS (SELECT 1 FROM core.schema_version WHERE version='Vzz_keep_core' AND package='core')
     THEN RAISE EXCEPTION 'FAIL purge: core-Ledger-Zeile geloescht (Scope-Leck)'; END IF;
  IF NOT EXISTS (SELECT 1 FROM core.advisors WHERE domain='core_keep' AND package='core')
     THEN RAISE EXCEPTION 'FAIL purge: core-Advisor-Zeile geloescht (Scope-Leck)'; END IF;
  IF (SELECT count(*) FROM core.ui_texts WHERE package = 'zz') <> 2
     THEN RAISE EXCEPTION 'FAIL purge: Katalog-Texte des Pakets geloescht (Menue zeigte rohe Keys)'; END IF;
  -- M1: der core-Trigger und der als package='zz' fehl-getaggte origin='core'-Trigger ueberleben
  -- (origin-Guard) -> die Purge ist nicht am Protect-Trigger abgebrochen.
  IF NOT EXISTS (SELECT 1 FROM agent.monitor_triggers WHERE label='zz_core_keep' AND package='core')
     THEN RAISE EXCEPTION 'FAIL purge: core-Monitor-Trigger geloescht (Scope-Leck)'; END IF;
  IF NOT EXISTS (SELECT 1 FROM agent.monitor_triggers WHERE label='zz_mistag_core' AND origin='core')
     THEN RAISE EXCEPTION 'FAIL purge [M1]: origin=core-mistag geloescht ODER Purge abgebrochen'; END IF;

  -- ---- (6) Idempotenter Doppel-Purge: 2. Lauf = alle Counts 0, kein Fehler ----
  v_res := core.fn_pkg_purge_data(jsonb_build_object('package', 'zz'));
  IF NOT (v_res->>'ok')::bool THEN RAISE EXCEPTION 'FAIL purge [idempotent]: ok=false (%)', v_res; END IF;
  IF (v_res->>'protected')::int + (v_res->>'contexts')::int + (v_res->>'validators')::int
   + (v_res->>'scopes')::int + (v_res->>'renderers')::int + (v_res->>'advisors')::int + (v_res->>'cron_labels')::int
   + (v_res->>'callback_handlers')::int + (v_res->>'app_screens')::int + (v_res->>'chat_lists')::int + (v_res->>'rate_providers')::int + (v_res->>'prompt_kinds')::int + (v_res->>'monitor_triggers')::int
   + (v_res->>'services')::int + (v_res->>'config')::int + (v_res->>'schema_version')::int <> 0
     THEN RAISE EXCEPTION 'FAIL purge [idempotent]: 2. Lauf loeschte noch Zeilen (%)', v_res; END IF;

  RAISE NOTICE 'PASS core.fn_pkg_purge_data: Finalizer-Order, core-Guard, Scope-genau, Counts (inkl. Ledger), idempotent';
END $$;


-- Merker haengen an IDs, die eine Neuinstallation neu vergibt: Purge raeumt <pkg>:<sub>, fremde Quellen bleiben.
DO $$
BEGIN
  PERFORM core.fn_should_notify('prgpkg:bank_todo', '1:r0:owner');
  PERFORM core.fn_should_notify('prgpkg2:bank_todo', '1:r0:owner');
  PERFORM core.fn_should_notify('prgpkg', 'reserve_breach:1');
  PERFORM core.fn_pkg_purge_data('{"package":"prgpkg"}'::jsonb);
  IF EXISTS (SELECT 1 FROM core.notification_state WHERE source IN ('prgpkg:bank_todo', 'prgpkg')) THEN RAISE EXCEPTION 'FAIL purge [Paket-Merker]'; END IF;
  IF NOT EXISTS (SELECT 1 FROM core.notification_state WHERE source = 'prgpkg2:bank_todo') THEN RAISE EXCEPTION 'FAIL purge [fremde Quelle]'; END IF;
END $$;

DO $$
DECLARE v JSONB;
BEGIN
  INSERT INTO agent.plan_reminder_declines (domain, package, label) VALUES ('zzd', 'zz', 'x'), ('yyd', 'yy', 'x');
  INSERT INTO agent.advisor_accepted_alerts (domain, package, metric_key, note) VALUES ('zzd', 'zz', 'k', 'n'), ('yyd', 'yy', 'k', 'n');
  INSERT INTO agent.advisor_plans (domain, plan_name, status, version) VALUES ('zzd', 'p', 'draft', 3), ('zzd', 'p', 'active', 2), ('zzd', 'p', 'superseded', 1), ('yyd', 'q', 'active', 1);
  INSERT INTO core.notification_state (source, key, state) VALUES ('zz', 'a', 'fired'), ('advisor:zzd', 'b', 'fired'), ('yy', 'c', 'fired'), ('advisor:other', 'd', 'fired'),
    ('advisor_row', 'advisor:zzd:p1/x', 'fired'), ('plan_rollout_row', 'p1:zzd:0', 'fired'), ('advisor_row', 'advisor:other/x', 'fired'), ('plan_rollout_row', 'p1:other:0', 'fired');
  INSERT INTO core.advisors (domain, package, plan_context, review_fn) VALUES ('zzd', 'zz', 'zzd_planning', 'zz.fn_review');
  v := core.fn_pkg_purge_data('{"package":"zz"}'::jsonb);
  IF (v->>'advisor_plans')::int <> 3 THEN RAISE EXCEPTION 'FAIL [purge plans] %', v; END IF;
  IF EXISTS (SELECT 1 FROM agent.advisor_plans WHERE domain = 'zzd') OR NOT EXISTS (SELECT 1 FROM agent.advisor_plans WHERE domain = 'yyd') THEN RAISE EXCEPTION 'FAIL [purge plans scope]'; END IF;
  IF EXISTS (SELECT 1 FROM core.notification_state WHERE source IN ('zz', 'advisor:zzd')) THEN RAISE EXCEPTION 'FAIL [purge state]'; END IF;
  IF (SELECT string_agg(key, ',' ORDER BY key) FROM core.notification_state WHERE source IN ('advisor_row', 'plan_rollout_row')) IS DISTINCT FROM 'advisor:other/x,p1:other:0' THEN
    RAISE EXCEPTION 'FAIL [purge Zeilen-Merker]'; END IF;
  IF (SELECT count(*) FROM core.notification_state WHERE source IN ('yy', 'advisor:other')) <> 2 THEN RAISE EXCEPTION 'FAIL [purge fremd]'; END IF;
  IF EXISTS (SELECT 1 FROM agent.plan_reminder_declines WHERE package = 'zz') OR NOT EXISTS (SELECT 1 FROM agent.plan_reminder_declines WHERE package = 'yy') THEN RAISE EXCEPTION 'FAIL [purge declines]'; END IF;
  IF EXISTS (SELECT 1 FROM agent.advisor_accepted_alerts WHERE package = 'zz') OR NOT EXISTS (SELECT 1 FROM agent.advisor_accepted_alerts WHERE package = 'yy') THEN RAISE EXCEPTION 'FAIL [purge accepted]'; END IF;
END $$;

ROLLBACK;
