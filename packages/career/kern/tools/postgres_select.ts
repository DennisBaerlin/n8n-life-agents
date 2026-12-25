import { postgresSelect } from '../../../core/kern/lib/postgres_select.ts';

export default postgresSelect({
  role: 'career_ro',
  description: 'Run read-only SELECT queries (role career_ro: schema `career` only, e.g. career.market_signals) to ground recommendations. Personal data is NOT reachable here: read your own plan with read_plan, your own job matches with read_job_matches, the CV-style profile with load_context (career_profile). If a recommendation depends on the household, resolve members via SELECT person_id, full_name, role FROM core.fn_household_persons(). No finance data is reachable (different role/schema). If a query fails you receive the database error back — read it and retry. You have NO write access here.',
});
