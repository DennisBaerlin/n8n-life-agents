// true/false = Aussage des Nutzers, register = Aussage vergessen (null), fehlt = unverändert.
import { defineWriteTool, type JsonObject } from '../../../../provisioning/kern/src/types.ts';
import { DATE_HINT } from '../../../core/kern/lib/date_hint.ts';
import { enumLine, enumValue, textLine } from '../lib/card.ts';
import { CASE_FLAGS, isNumber, NOT_A_CASE, refuse, STATES } from '../lib/register.ts';

export default defineWriteTool({
  description: 'Correct or extend an OPEN event case: change the knowledge date or the German state, or correct intake facts (true = applies, false = does not apply, register = forget the earlier statement and use the register again). The database recomputes deadlines and re-checks the checklist; steps the user finished or marked as not applicable stay as they are. The result case_status tells you if the case is now complete. Identify the case by case_id (find it via a SELECT on estate.cases).',
  fields: {
    case_id: { type: 'string', required: true, description: 'The id of the open case (from estate.cases)' },
    knowledge_date: { type: 'string', description: `New knowledge date: ${DATE_HINT}; empty to leave unchanged` },
    bundesland: { type: 'string', description: `New German state, exactly one of these slugs: ${STATES}; empty to leave unchanged` },
    tenant: { type: 'string', description: 'true / false / register (forget the statement); empty = unchanged. The affected person rented a home' },
    employed: { type: 'string', description: 'true / false / register; empty = unchanged. The affected person was employed' },
    pension_relevant: { type: 'string', description: 'true / false / register; empty = unchanged. A statutory pension is involved' },
    has_will: { type: 'string', description: 'true / false / register; empty = unchanged. A will exists' },
    no_poa: { type: 'string', description: 'true / false / register; empty = unchanged. Incapacity: there is NO Vorsorgevollmacht' },
    abroad_or_work_accident: { type: 'string', description: 'true / false / register; empty = unchanged. Death abroad or work accident' },
  },
  action: 'the set_case action',
  write: { fn: 'estate.fn_set_case', role: 'estate_rw' },
  params(i, ctx) {
    if (!isNumber(i.case_id)) return refuse(NOT_A_CASE);
    const flags: JsonObject = {};
    for (const k of CASE_FLAGS) {
      const said = i[k]?.toLowerCase();
      if (said === 'true' || said === 'false') flags[k] = said === 'true';
      if (said === 'register') flags[k] = null;
    }
    // effective.knowledge_date des Probelaufs ersetzt eine Angabe wie „yesterday“ vor Karte und Schreibvorgang.
    return { chat_id: ctx.chatId, case_id: i.case_id, knowledge_date: i.knowledge_date, bundesland: i.bundesland, flags };
  },
  card(p) {
    const said = (v: boolean | null) => CASE_FLAGS.filter((k) => p.flags[k] === v).map((k) => enumValue('estate.enum.case_flag', k));
    return {
      title: 'estate.hitl.set_case', card_kind: 'change',
      lines: [
        textLine('estate.label.case_no', p.case_id),
        p.knowledge_date ? { label: 'estate.label.new_knowledge_date', kind: 'date', value: p.knowledge_date }
          : { label: 'estate.label.new_knowledge_date', kind: 'key', value: 'estate.value.unchanged' },
        p.bundesland ? enumLine('estate.label.new_state', 'estate.enum.state', p.bundesland)
          : { label: 'estate.label.new_state', kind: 'key', value: 'estate.value.unchanged' },
        { label: 'estate.label.flags_apply', kind: 'list', value: said(true), omit_empty: true },
        { label: 'estate.label.flags_not_apply', kind: 'list', value: said(false), omit_empty: true },
        { label: 'estate.label.flags_from_register', kind: 'list', value: said(null), omit_empty: true },
      ],
    };
  },
  result: (r) => ({ case_id: r.case_id, total_open: r.total_open, case_status: r.case_status }),
});
