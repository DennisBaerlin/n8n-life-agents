-- tests/db/core/test_core_ro_deny_acl.sql
-- Die Deny-Liste in util_create_core_ro.sql haelt den Frei-SQL-Pfad
-- (core_ro: guide/monitor-LLM, Monitor-Specs) von fremden Gespraechen, Einmal-Codes, rohen Eingaengen und offenen
-- Auftragstexten fern; context_ro liest agent.core_contexts nicht direkt (nur ueber core.fn_fetch_context).
-- Faengt die Drift-Klasse "ein Rollen-Re-Apply re-grantet still" (Muster test_core_backup_key_acl.sql).
BEGIN;

DO $$
DECLARE v_bad text;
BEGIN
  SELECT string_agg(format('%I.%I', schemaname, tablename), ', ') INTO v_bad
    FROM pg_tables
   WHERE schemaname = 'agent'
     AND (right(tablename, 12) = '_chat_memory' OR tablename IN ('pairing_state', 'ingress_buffer', 'hitl_pending', 'hitl_cards', 'advisor_plan_wishes', 'dispatch_followup', 'handoff_tasks', 'plan_reminder_declines', 'advisor_accepted_alerts'))
     AND has_table_privilege('core_ro', format('%I.%I', schemaname, tablename), 'SELECT');
  IF v_bad IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL acl [core_ro kann % lesen — Deny-Liste in util_create_core_ro.sql pruefen]', v_bad;
  END IF;
  IF to_regclass('agent.pairing_state') IS NULL OR to_regclass('agent.ingress_buffer') IS NULL
     OR to_regclass('agent.hitl_pending') IS NULL OR to_regclass('agent.hitl_cards') IS NULL OR to_regclass('agent.advisor_plan_wishes') IS NULL
     OR to_regclass('agent.dispatch_followup') IS NULL OR to_regclass('agent.handoff_tasks') IS NULL THEN
    RAISE EXCEPTION 'FAIL acl [Deny-Listen-Tabelle fehlt — Test prueft ins Leere]';
  END IF;
  -- /kosten: die KI-Nutzung je Workflow (verraet den Tagesablauf) nur ueber core.fn_get_llm_cost_report (Owner-Gate)
  IF to_regclass('core.llm_usage') IS NULL OR has_table_privilege('core_ro', 'core.llm_usage', 'SELECT') THEN
    RAISE EXCEPTION 'FAIL acl [core_ro liest core.llm_usage direkt (oder Tabelle fehlt) — Deny-Liste pruefen]';
  END IF;
  -- ... und auch das Fenster nicht: im Frei-SQL-Pfad waehlt das Modell die chat_id selbst, ein Mitglied kaeme so ueber
  -- den Guide an die Kosten des Owners. /kosten liest mit der Haupt-Credential.
  IF to_regprocedure('core.fn_get_llm_cost_report(jsonb)') IS NULL THEN RAISE EXCEPTION 'FAIL acl [Kosten-fn fehlt — Test prueft ins Leere]'; END IF;
  SELECT string_agg(rolname, ', ') INTO v_bad FROM pg_roles
   WHERE rolname IN ('core_ro', 'core_ro_eval', 'context_ro') AND has_function_privilege(rolname, 'core.fn_get_llm_cost_report(jsonb)', 'EXECUTE');
  IF v_bad IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL acl [% darf core.fn_get_llm_cost_report ausfuehren — util_create_core_ro.sql pruefen]', v_bad;
  END IF;
  -- Menue-Fenster je Person: Plan-Stand (auch des persoenlichen Karriereplans), naechster Schritt, Einrichtung und eingeschaltete
  -- Erinnerungen haengen an der uebergebenen chat_id -> gleiches Gesetz. Menue, Vermittler und Hilfe lesen mit der Haupt-Credential.
  SELECT string_agg(f, ', ') INTO v_bad
    FROM unnest(ARRAY['core.fn_advisor_plan_status(text)', 'core.fn_get_next_step(jsonb)', 'core.fn_onboarding_overview(text)',
                      'core.fn_reminders_overview(text)']) f
   WHERE to_regprocedure(f) IS NULL
      OR EXISTS (SELECT 1 FROM pg_roles WHERE rolname IN ('core_ro', 'core_ro_eval', 'context_ro') AND has_function_privilege(rolname, to_regprocedure(f), 'EXECUTE'));
  IF v_bad IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL acl [Frei-SQL-Rolle darf % ausfuehren (oder fn fehlt) — util_create_core_ro.sql pruefen]', v_bad;
  END IF;
  IF has_table_privilege('context_ro', 'agent.core_contexts', 'SELECT') THEN
    RAISE EXCEPTION 'FAIL acl [context_ro liest agent.core_contexts direkt — util_create_context_ro.sql pruefen]';
  END IF;
  RAISE NOTICE 'PASS core_ro_deny_acl [Deny-Liste dicht, context_ro nur ueber das Fenster]';
END $$;

ROLLBACK;
