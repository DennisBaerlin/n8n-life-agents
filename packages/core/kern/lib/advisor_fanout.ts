// Welche Berater für welche Personen geprüft werden. Zwilling von Get-AdvisorFanoutCte (packages/core/build/workflows/cron.advisor_common.ps1).
// Eine Adresse für alle Berater-Zeitpläne: Wählte einer anders aus, nähme er einem anderen dessen Merker weg.

// Zwei Tabellen-Ausdrücke für WITH; pids(domain, person_id, person_name) hat person_id null beim Haushalts-Plan. Berater mit eigenem Zeitplan
// (own_review_cron) laufen hier nicht mit.
export const ADVISOR_PERSONS = `adv AS (
  SELECT a.domain, a.plan_context, COALESCE(cs.scope, 'household') AS scope
  FROM core.advisors a
  LEFT JOIN core.context_scopes cs ON cs.context_name = a.plan_context
  WHERE NOT a.own_review_cron
),
pids AS (
  SELECT a.domain, p.person_id,
         (SELECT split_part(ap.full_name, ' ', 1) FROM agent.persons ap WHERE ap.person_id = p.person_id) AS person_name
  FROM adv a
  CROSS JOIN LATERAL (
    SELECT person_id FROM agent.fn_context_persons(a.plan_context) WHERE a.scope = 'per_user'
    UNION ALL
    SELECT NULL::text WHERE a.scope <> 'per_user'
  ) p
)`;
