import { defineActionTool } from '../../../../provisioning/kern/src/types.ts';

export default defineActionTool({
  description: 'Mark the household onboarding section done. Call AFTER you finished (or the user chose to skip) the household. section_key is ALWAYS "household" (the sections of installed packages belong to those packages agents, which mark their own). status = completed (captured) or skipped (user consciously declined - legitimate, recorded) or unknown (reset). Returns onboarding_complete = whether the core (household) part is now resolved.',
  fields: {
    section_key: { type: 'string', required: true, description: 'always "household" (the only section the guide owns)' },
    status: { type: 'string', required: true, description: 'completed | skipped | unknown' },
  },
  noCard: 'setzt nur den Fortschritts-Merker, keine Daten',
  write: { fn: 'core.fn_set_onboarding_section', role: 'host' },
  params: (i, ctx) => ({ package: 'core', section_key: i.section_key, status: i.status, chat_id: ctx.chatId }),
  result: (r) => ({ section_key: r.section_key, status: r.status, onboarding_complete: r.complete }),
});
