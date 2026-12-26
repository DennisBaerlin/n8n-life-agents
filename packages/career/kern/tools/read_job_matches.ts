// Eigene Stellen-Treffer der fragenden Person. Gebundenes Fenster statt Frei-SQL: career.job_matches ist für career_ro gesperrt
// (core.fn_provision_package_roles), EXECUTE auf die DEFINER-fn hat nur career_rw.
import { defineReadTool } from '../../../../provisioning/kern/src/types.ts';

export default defineReadTool({
  description: 'Read your own job matches (the weekday scan + forwarded postings), automatically scoped to the asking person - up to 20, alternating rated (feedback_at set), forwarded and new unrated ones, newest first per group; the first row with feedback_at is the most-recently-rated match. Returns id, source, title, employer, location, url, score, is_serendipity, status, feedback_at, created_at. Takes NO arguments - it is scoped to the current user for you.',
  fields: {},
  run: (_input, ctx) => ctx.db.as('career_rw').many(
    `SELECT id, source, title, employer, location, url, score, is_serendipity, status, feedback_at, created_at
       FROM career.fn_read_job_matches($1, 20)`, [ctx.chatId]),
});
