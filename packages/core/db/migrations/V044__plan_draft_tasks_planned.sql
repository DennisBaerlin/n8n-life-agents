-- ============================================================
-- V044 (core) — Vormerkungen eines Entwurfs neben gueltigem Plan auf planned stellen
--   Bis hier legte ein Entwurf seine Vormerkungen sofort als open an; neben einem gueltigen Plan zaehlt aber bis zum
--   Veroeffentlichen nur dieser. Dieselbe Regel wie agent.fn_advisor_fill_draft (die den Inhalt des Entwurfs beim naechsten
--   Speichern auffuellt), hier nur der Status. Abgelaufenes working geht ueber open; der Abstand steht fest, weil eine Migration
--   keine Tool-fn ruft: 7 Tage sind sicher laenger als jeder laufende Durchgang (advisor.handoff_claim_ttl_minutes, hoechstens 10080).
--   Re-run-sicher. Test: tests/db/core/test_advisor_plan_carry_upgrade.sql
-- ============================================================
WITH draft AS (
    SELECT d.domain, d.person_id, d.created_at
      FROM agent.advisor_plans d
      JOIN agent.advisor_plans a ON a.domain = d.domain AND a.person_id IS NOT DISTINCT FROM d.person_id AND a.status = 'active'
     WHERE d.status = 'draft' AND d.base_plan_id IS NULL
)
UPDATE agent.handoff_tasks t SET status = 'open'
  FROM draft d
 WHERE t.domain = d.domain AND (d.person_id IS NULL OR t.person_id = d.person_id) AND t.created_at >= d.created_at
   AND t.follows_task_id IS NULL AND t.status = 'working' AND t.claimed_at < now() - interval '7 days';

-- clone-lint: ok Migration ohne eigene fn; das zweite UPDATE braucht das Ergebnis des ersten und dieselbe Auswahl
WITH draft AS (
    SELECT d.domain, d.person_id, d.created_at
      FROM agent.advisor_plans d
      JOIN agent.advisor_plans a ON a.domain = d.domain AND a.person_id IS NOT DISTINCT FROM d.person_id AND a.status = 'active'
     WHERE d.status = 'draft' AND d.base_plan_id IS NULL
)
UPDATE agent.handoff_tasks t SET status = 'planned', claimed_at = NULL
  FROM draft d
 WHERE t.domain = d.domain AND (d.person_id IS NULL OR t.person_id = d.person_id) AND t.created_at >= d.created_at
   AND t.follows_task_id IS NULL AND (t.status = 'open' OR (t.status = 'deferred' AND t.claimed_at IS NULL));
