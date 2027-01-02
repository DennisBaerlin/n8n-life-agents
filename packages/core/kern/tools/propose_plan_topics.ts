// Themen eines Plan-Teils als Karten vorschlagen; Senden und Speichern hängen am Tipp (agent.fn_prompt_answer_topic). topics geht unverändert durch:
// Prüfen, Streichen und Zahlen übernimmt allein die fn.
import { defineActionTool } from '../../../../provisioning/kern/src/types.ts';
import { ALSO_ASKED, replyFor } from '../lib/final_reply.ts';
import type { Json } from '../../../../provisioning/kern/src/types.ts';

export default defineActionTool({
  noCard: 'der Plan ändert sich erst beim Tipp auf die Themen-Karte',
  description: 'Propose the topics of ONE plan part as cards the user taps. Nothing applies before the tap, and the tap takes exactly what the card shows. ok:true means the card is shown; then answer only what else the user asked, otherwise your reply is empty. Small change to a published plan (progress phase change): the card is the one question whether the change applies; cards 0 = no card needed, say what next says. One call per part, a small change in one call: one card per topic, or one_card=true for one card with all. A new proposal replaces the waiting card. ok:false names the code and the topic number; nothing reached the user - fix exactly that and call again. Each topic: topic (short label, 1-60 characters, conversation language; the same label again replaces that topic), content (what applies and why: the decision, rule and reason in the user language, plain sentences, no markdown, no figures of today from the data, no sentence that something is open or decided later), why (optional background with its source, max 400 characters), open_points (optional, what this topic leaves open on purpose, ["one short sentence", ...]), resolves (optional ids of open points from the conversation context that this topic settles), replaces_topic (optional label of an existing topic this one replaces under a new label), remove (true = strike this topic; reason = why), section_data (optional JSON object with the figures of this topic, raw values only; omitted = its figures stay, {} clears them).',
  fields: {
    domain: { type: 'string', required: true, description: 'Advisor domain of the plan' },
    section_key: { type: 'string', required: true, description: 'Catalog section key of this part from your instructions' },
    topics: { type: 'string', required: true, description: 'JSON array string of 1-8 topic objects of this part, fields as in the tool description. Only for a small change: topics of other parts go into the same call, each with its own section_key; a topic the change carries along also has reason = why it has to change too: one short clause in the user language, no figure of today, max 120 characters, shown on the card behind the topic (e.g. "because the higher instalment raises your fixed costs"). The topic the user asked for has no reason. Saving a topic again without reason drops it, so send it again. restore true = take back the change of this topic (send only topic, section_key and restore): text, figures, entries and open points are again as if it had never been made, a new topic is gone; what the change of another topic did to it stays' },
    one_card: { type: 'boolean', required: true, description: 'true = all topics on one card (going through an existing plan); false = one card per topic' },
    more_in_part: { type: 'boolean', required: true, description: 'true = this part gets further topics in a later proposal (it is not complete with these cards); false = these cards complete the part' },
    full_review: { type: 'boolean', default: false, description: 'true in every call once the user asked to go through the whole published plan or said yes to your recommendation to do so; false for every other change' },
    user_also_asked: { ...ALSO_ASKED.user_also_asked, required: true },
    check_findings: { type: 'string', description: 'Only for a small change (progress phase change): what comparing it with the rest of the plan brought, same shape as in tool_publish_plan; [] when nothing contradicts. A deferred one stays until you send its text as resolved' },
    reminders: { type: 'string', description: 'Only for a small change: the dated reminders the changed topics bring, same shape as in tool_publish_plan; [] when none. Agreed ones stay' },
    declined: { type: 'string', description: 'Only for a small change: as in tool_publish_plan' },
    retire: { type: 'string', description: 'Only for a small change: as in tool_publish_plan' },
  },
  write: { fn: 'agent.fn_advisor_propose_topics', role: 'host' },
  params: (input, ctx) => ({
    domain: input.domain, chat_id: ctx.chatId, section_key: input.section_key, topics: input.topics,
    one_card: String(input.one_card), more_in_part: String(input.more_in_part), full_review: String(input.full_review),
    check_findings: input.check_findings, reminders: input.reminders, declined: input.declined, retire: input.retire,
    // Nur für die Antwort, die fn übergeht es.
    user_also_asked: input.user_also_asked,
  }),
  result: (r, sent) => {
    const deferred = (r.deferred_entries || []) as Json[];
    const shown = Number(r.cards) > 0 && !deferred.length;
    return { cards: r.cards, prompt_ids: r.prompt_ids, deferred_entries: deferred,
      next: r.next || (shown ? 'The card is in the chat and says everything. No announcement, no summary: answer only what else the user asked, otherwise end with an empty reply.' : ''),
      final_reply: replyFor(sent, '', shown && !r.next) };
  },
  rejected: (r) => ({ ok: false, error: `Not proposed (${r.code || 'error'})${r.topic_index ? `, topic ${r.topic_index}` : ''}: ${r.reason || ''}` }),
});
