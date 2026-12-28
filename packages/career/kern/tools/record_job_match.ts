// Merkt eine weitergeleitete Stelle vor (source fest 'forwarded', nie vom Modell). Zwilling von
// packages/career/build/workflows/tools/record_job_match.ps1. UPSERT und Eigentümer der Zeile: career.fn_record_job_match.
// Rolle host: die fn löst die Person über agent.fn_resolve_sender auf, und career_rw hat kein USAGE auf agent.
import { defineWriteTool } from '../../../../provisioning/kern/src/types.ts';

export default defineWriteTool({
  description: 'Bookmark a job posting the user forwarded or pasted, as a tracked match (it is saved as source forwarded). CALL when the user shares a concrete job opening they want noted/remembered. Extract the fields from the forwarded text/link. title is required; employer/location/url/external_id are optional - omit what is not clearly stated, never invent. Shows a short button confirmation; after saving, the tool may offer to switch on the weekday auto-scan. Do NOT use this for matches from the automatic scan (the cron saves those itself).',
  action: 'the record_job_match action',
  fields: {
    title: { type: 'string', required: true, description: 'The job title of the forwarded posting' },
    employer: { type: 'string', description: 'The employer / company name, if stated' },
    location: { type: 'string', description: 'The work location (city), if stated' },
    url: { type: 'string', description: 'The link to the posting, if present' },
    external_id: { type: 'string', description: 'The external reference or ID of the posting if present (e.g. a Bundesagentur refnr), else omit' },
  },
  write: { fn: 'career.fn_record_job_match', role: 'host' },
  params: (i, ctx) => ({
    source: 'forwarded', title: i.title, employer: i.employer, location: i.location, url: i.url,
    external_id: i.external_id, chat_id: ctx.chatId,
  }),
  card: (p) => ({
    title: 'career.hitl.record_job_match', card_kind: 'create',
    lines: [
      { label: 'career.label.job_title', kind: 'text', value: p.title },
      { label: 'career.label.employer', kind: 'text', value: p.employer, omit_empty: true },
      { label: 'career.label.location', kind: 'text', value: p.location, omit_empty: true },
      { label: 'career.label.link', kind: 'text', value: p.url, omit_empty: true },
    ],
  }),
  result: (r) => ({ job_match_id: r.job_match_id, created: r.created }),
  // Angebot, den werktäglichen Scan einzuschalten: nur wenn der Notschalter an und der Scan dieser Person aus ist.
  async after(p, _r, ctx) {
    const o = await ctx.db.as('host').one<{ offer: boolean; t: Record<string, string> }>(
      `SELECT COALESCE(core.fn_config_get('career', 'cron_enable', 'score_jobs'), 'false') = 'true'
              AND NOT COALESCE(core.fn_reminder_allowed('score_jobs', $1), false) AS offer,
              core.fn_ui_texts($2, ARRAY['career.offer.scan', 'career.offer.btn_scan']) AS t`,
      [ctx.sender.person_id, ctx.sender.lang]);
    const text = o?.t['career.offer.scan'];
    const button = o?.t['career.offer.btn_scan'];
    if (!o?.offer || !text || !button) return;
    await ctx.tg.sendText(String(p.chat_id), text, { buttons: [[{ text: button, data: 'rem:on:score_jobs' }]] });
  },
});
