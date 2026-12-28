// Ein Schreib-Werkzeug je Stufe: Sie unterscheiden sich nur in Beschreibung und Zeile der approval_matrix.
import { defineWriteTool } from '../../../../../../src/types.ts';

export const noteTool = (name: string, purpose: string) => defineWriteTool({
  description: `${purpose} Never invent a value.`,
  action: `the ${name} action`,
  fields: {
    title: { type: 'string', required: true, description: 'The job title of the posting' },
    employer: { type: 'string', description: 'The employer, if stated' },
    score: { type: 'integer', description: 'A rating from 1 to 4, only if the user states one' },
  },
  write: { fn: 'career.fn_record_job_match', role: 'host' },
  params: (i, ctx) => ({ source: 'forwarded', title: i.title, employer: i.employer, score: i.score, chat_id: ctx.chatId }),
  card: (p) => ({
    title: 'demo.hitl.note', card_kind: 'create',
    lines: [
      { label: 'demo.label.title', kind: 'text', value: p.title },
      { label: 'demo.label.employer', kind: 'text', value: p.employer, omit_empty: true },
    ],
  }),
  result: (r) => ({ job_match_id: r.job_match_id, created: r.created }),
});
