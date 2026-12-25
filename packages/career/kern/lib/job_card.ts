// Karte zu einer gefundenen Stelle, in der Sprache der Person. Zwilling von packages/career/build/workflows/sub.send_job_card.ps1.
// Die Knöpfe beantwortet der Verteiler (career.fn_handle_job_feedback, core.fn_handle_reminder_cb).
import type { InlineButton, Renderer } from '../../../../provisioning/kern/src/types.ts';

export const JOB_CARD_KEYS = ['career.jobcard.match', 'career.jobcard.stretch', 'career.jobcard.via', 'career.jobcard.feedback_hint', 'career.jobcard.btn_off'] as const;

export interface JobCard {
  id: number; stretch: boolean; score: number; title: string;
  employer: string | null; location: string | null; board: string | null; url: string | null; reasoning: string | null;
}

export function jobCard(r: Renderer, c: JobCard): { text: string; buttons: InlineButton[][] } {
  const lines = [
    c.stretch ? r.text('career.jobcard.stretch') : r.fill('career.jobcard.match', { score: c.score }),
    c.title + (c.employer ? ` – ${c.employer}` : ''),
    c.location && `📍 ${c.location}`,
    c.board && r.fill('career.jobcard.via', { board: c.board }),
    c.url,
    c.reasoning,
  ].filter(Boolean);
  return {
    text: `${lines.join('\n')}\n\n${r.text('career.jobcard.feedback_hint')}`,
    buttons: [[
      { text: '👍', data: `job:up:${c.id}` }, { text: '👎', data: `job:down:${c.id}` }, { text: r.text('career.jobcard.btn_off'), data: 'rem:off:score_jobs' },
    ]],
  };
}
