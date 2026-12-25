// Themen eines Plan-Teils als Karten vorschlagen; Senden und Speichern hängen am Tipp (agent.fn_prompt_answer_topic). Zwilling von
// agent.tool_propose_plan_topics. topics geht unverändert durch: Prüfen, Streichen und Zahlen übernimmt allein die fn.
import { defineActionTool } from '../../../../provisioning/kern/src/types.ts';

export default defineActionTool({
  noCard: 'der Plan ändert sich erst beim Tipp auf die Themen-Karte',
  description: 'Propose the topics of ONE plan part as cards the user taps (one or more short topics per part). Nothing is saved before the tap, and the tap saves exactly what the card shows. Your reply after the call is empty - no summary, no hint how to change it (the card says that); ok:true means the card is shown, not saved. One call per part: topics = the topics of this part (one card each), or one_card=true for one card with all of them (going through an existing plan). A new proposal replaces the waiting card of this agent. The database dry-runs every topic first: ok:false names the code (topic_too_long, why_too_long, mixed_script, unknown_topic, too_long, ...) and the topic number; nothing reached the user - fix exactly that and call again. Each topic: topic (short label, 1-60 characters, conversation language; the same label again replaces that topic), content (what applies and why: the decision, rule and reason in the user language, plain sentences, no markdown, no figures of today from the data, no sentence that something is open or decided later), why (optional background with its source, max 400 characters), open_points (optional, what this topic leaves open on purpose, ["one short sentence", ...]), resolves (optional ids of open points from the conversation context that this topic settles), replaces_topic (optional label of an existing topic this one replaces under a new label), remove (true = strike this topic; content = the reason), section_data (optional JSON object with the figures of this topic, raw values only; omitted = its figures stay, {} clears them).',
  fields: {
    domain: { type: 'string', required: true, description: 'Advisor domain of the plan' },
    section_key: { type: 'string', required: true, description: 'Catalog section key of this part from your instructions' },
    topics: { type: 'string', required: true, description: 'JSON array string of 1-8 topic objects of this part, fields as in the tool description' },
    one_card: { type: 'boolean', required: true, description: 'true = all topics on one card (going through an existing plan); false = one card per topic' },
    more_in_part: { type: 'boolean', required: true, description: 'true = this part gets further topics in a later proposal (it is not complete with these cards); false = these cards complete the part' },
  },
  write: { fn: 'agent.fn_advisor_propose_topics', role: 'host' },
  params: (input, ctx) => ({
    domain: input.domain, chat_id: ctx.chatId, section_key: input.section_key, topics: input.topics,
    one_card: String(input.one_card), more_in_part: String(input.more_in_part),
  }),
  result: (r) => ({ cards: r.cards, prompt_ids: r.prompt_ids, deferred_entries: r.deferred_entries || [] }),
  rejected: (r) => ({ ok: false, error: `Not proposed (${r.code || 'error'})${r.topic_index ? `, topic ${r.topic_index}` : ''}: ${r.reason || ''}` }),
});
