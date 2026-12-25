// Rolle host: Der Bereich gehört der Person, und die fn liest dafür agent.*, was career_rw nicht darf.
import { defineActionTool } from '../../../../provisioning/kern/src/types.ts';

export default defineActionTool({
  description: 'Mark ONE career ONBOARDING section as done - ONLY while onboarding (the task names an onboarding section), NEVER during normal advice or a plan interview. CALL this right after you captured a section (status=completed) or the user deliberately skipped it (status=skipped). section_key is one of the CAREER ONBOARDING sections: profile_basics, skills_overview, goals_targets - these are ONBOARDING sections, NOT the plan sections situation/targets/path (do not confuse them). No confirmation button: this only flips a progress flag, it writes NO profile data - persist confirmed facts separately via tool_set_profile_facts first.',
  fields: {
    section_key: { type: 'string', required: true, description: 'The career onboarding section to mark: profile_basics, skills_overview, or goals_targets' },
    status: { type: 'string', required: true, description: 'completed when you captured the section, or skipped if the user deliberately skipped it' },
  },
  noCard: 'setzt nur den Fortschritts-Merker, keine Daten',
  write: { fn: 'core.fn_set_onboarding_section', role: 'host' },
  params: (i, ctx) => ({ package: 'career', section_key: i.section_key, status: i.status, chat_id: ctx.chatId }),
  result: (r) => ({ section_key: r.section_key, status: r.status, onboarding_complete: r.complete }),
});
