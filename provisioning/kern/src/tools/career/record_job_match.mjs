// tool_record_job_match: merkt eine weitergeleitete Stelle vor (source fest forwarded, nie vom Modell).
// Zwilling von packages/career/build/workflows/tools/record_job_match.ps1 (105 Zeilen, 12 Knoten + 2 Notizzettel).
// Idempotenter Eintrag der Person des Absenders: UPSERT auf (source, external_id, person_id) in career.fn_record_job_match.
// Nach dem Schreiben das Angebot, den werktäglichen Job-Scan einzuschalten: nur wenn der Notschalter an ist und der
// Scan für diese Person aus (Knopf rem:on:score_jobs -> core.fn_handle_reminder_cb).
import { writeTool } from '../../write_tool.mjs';

const OFFER_SQL = `
  SELECT CASE WHEN COALESCE(core.fn_config_get('career', 'cron_enable', 'score_jobs'), 'false') <> 'true'
              OR COALESCE(core.fn_reminder_allowed('score_jobs', agent.fn_resolve_sender(($1::jsonb->>'chat_id')::bigint)->>'person_id'), false)
         THEN false ELSE true END AS offer,
         core.fn_ui_texts($1::jsonb->>'lang', ARRAY['career.offer.scan', 'career.offer.btn_scan']) AS t`;

export default writeTool({
  name: 'tool_record_job_match',
  action: 'the record_job_match action',
  description: 'Remember a concrete job opening the user forwarded or named. Pass only what the message states; never invent a link or reference number.',
  input: {
    title: { type: 'string', description: 'Job title as stated.', required: true },
    employer: { type: 'string', description: 'Employer name, if stated.' },
    location: { type: 'string', description: 'Place of work, if stated.' },
    url: { type: 'string', description: 'Link to the posting, if stated.' },
    external_id: { type: 'string', description: 'Reference number of the posting, if stated.' },
  },
  card: (i) => ({ kind: 'create', titleKey: 'career.hitl.record_job_match', lines: [
    ['career.label.job_title', i.title], ['career.label.employer', i.employer],
    ['career.label.location', i.location], ['career.label.link', i.url],
  ] }),
  fn: 'career.fn_record_job_match',
  params: (i, ctx) => ({ source: 'forwarded', title: i.title, employer: i.employer, location: i.location, url: i.url,
    external_id: i.external_id, chat_id: String(ctx.sender.chat_id) }),
  result: (r) => ({ job_match_id: r.job_match_id, created: r.created }),
  async after(_input, ctx) {
    const o = await ctx.db.one(OFFER_SQL, [{ chat_id: String(ctx.sender.chat_id), lang: ctx.sender.language }]);
    if (!o.offer) return;
    await ctx.tg.sendMessage(ctx.sender.chat_id, o.t['career.offer.scan'],
      { inline_keyboard: [[{ text: o.t['career.offer.btn_scan'], callback_data: 'rem:on:score_jobs' }]] });
  },
});
