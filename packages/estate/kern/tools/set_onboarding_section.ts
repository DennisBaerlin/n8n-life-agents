import { defineActionTool } from '../../../../provisioning/kern/src/types.ts';

export default defineActionTool({
  description: 'Mark ONE estate ONBOARDING section as done - ONLY while onboarding (the task names an onboarding section), NEVER during normal advice or an event conversation. CALL this right after you walked a section through with the user (status=completed) or the user deliberately skipped it (status=skipped). section_key is one of the ESTATE ONBOARDING sections: documents, insurance_check, contracts, digital_accounts, contacts, wishes, system_profile. No confirmation button: this only flips a progress flag, it writes NO register data.',
  fields: {
    section_key: { type: 'string', required: true, description: 'The estate onboarding section to mark, one of: documents, insurance_check, contracts, digital_accounts, contacts, wishes, system_profile' },
    status: { type: 'string', required: true, description: 'completed when you walked the section through, or skipped if the user deliberately skipped it' },
  },
  noCard: 'setzt nur den Fortschritts-Merker, keine Daten',
  write: { fn: 'core.fn_set_onboarding_section', role: 'estate_rw' },
  params: (i, ctx) => ({ package: 'estate', section_key: i.section_key, status: i.status, chat_id: ctx.chatId }),
  result: (r) => ({ section_key: r.section_key, status: r.status, onboarding_complete: r.complete }),
});
