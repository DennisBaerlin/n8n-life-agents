// Eigener Karriereplan, gültige Fassung und Entwurf. chat_id und Domäne kommen aus dem Lauf: Über freies SQL könnte das Modell eine fremde
// chat_id nennen. Rolle host: Einer Frei-SQL-Rolle gibt core.fn_advisor_read_plan keine persönlichen Pläne.
import { defineReadTool } from '../../../../provisioning/kern/src/types.ts';

export default defineReadTool({
  description: 'Read your own career plan (the draft you are building AND the published active version), automatically scoped to the asking person. CALL THIS to resume an in-progress interview (inspect interview_state for what is already captured) or to check the currently published version before advising. Returns rows with status (draft/active), version, interview_state (the saved interview sections), plan_md. Takes NO arguments - it is scoped to the current user for you. Use this instead of any raw SELECT for the plan.',
  fields: {},
  // Schreib-Proben (test_e2e…) haben einen eigenen Plan, damit sie nie den echten berühren.
  run: (_input, ctx) => ctx.db.as('host').many('SELECT status, version, interview_state, plan_md FROM core.fn_advisor_read_plan($1, $2)',
    [ctx.chatId.startsWith('test_e2e') ? '__e2e_career__' : 'career', ctx.chatId]),
});
