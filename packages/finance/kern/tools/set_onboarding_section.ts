import { defineActionTool } from '../../../../provisioning/kern/src/types.ts';

export default defineActionTool({
  description: 'Mark a finance onboarding section as captured or deliberately skipped - a PROGRESS MARKER ONLY (no financial write, no confirmation). Call this only after the user confirmed nothing is missing in that area (completed), or when the user explicitly wants to leave it out (skipped). After skipping, say in ONE short sentence that skipped areas can be captured later at any time (no command name, no extra paragraph). section_key is one of: accounts, investments, liabilities, protection, emergency_reserve, goals, monthly_check. status is "completed" or "skipped".',
  fields: {
    section_key: { type: 'string', required: true, description: 'One of: accounts, investments, liabilities, protection, emergency_reserve, goals, monthly_check' },
    status: { type: 'string', required: true, description: 'completed (area captured) or skipped (user deliberately omits it)' },
  },
  noCard: 'setzt nur den Fortschritts-Merker, keine Daten',
  write: { fn: 'core.fn_set_onboarding_section', role: 'finance_rw' },
  params: (i, ctx) => ({ package: 'finance', section_key: i.section_key, status: i.status, chat_id: ctx.chatId }),
  result: (r) => ({ section_key: r.section_key, status: r.status, onboarding_complete: r.complete }),
});
