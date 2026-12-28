// Wunsch eines erwachsenen Mitglieds zum Haushalts-Plan. Den Wortlaut bekommt der Owner über die Stufe owner_info, ein eigenes Senden gibt es
// nicht. Zwilling von agent.tool_record_plan_wish.
import { defineWriteTool } from '../../../../provisioning/kern/src/types.ts';

export default defineWriteTool({
  description: 'Send the owner a household member wish about the published household plan (wish mode). Only an adult household member (partner) can use it, and only while a published household plan exists - the tool checks this first and returns ok:false with a reason otherwise (then explain it in plain words). wish_text = the member own words, verbatim and in their language (no translation, no rewording beyond fixing an obvious typo they confirm). A button confirmation follows for the member; after the tap the owner receives the wish. The wish does NOT change the plan - the owner decides. Do not call it for the owner.',
  fields: {
    domain: { type: 'string', required: true, description: 'Advisor domain of the plan' },
    wish_text: { type: 'string', required: true, description: 'The member wish in their own words and language, verbatim (at most 2000 characters)' },
  },
  action: 'the record_plan_wish action',
  write: { fn: 'agent.fn_record_plan_wish', role: 'host' },
  params: (i, ctx) => ({ ...i, chat_id: ctx.chatId }),
  card: (p, v) => ({
    title: 'core.hitl.record_plan_wish', card_kind: 'create', approve_key: 'core.hitl.btn_send_wish', lines: [
      { label: 'core.label.version', kind: 'text', value: v.plan_version },
      { label: 'core.label.wish', kind: 'text', value: p.wish_text },
      { kind: 'note', value: 'core.note.plan_wish_owner_decides' },
    ],
  }),
  result: (r) => ({ wish_id: r.wish_id, plan_version: r.plan_version }),
});
