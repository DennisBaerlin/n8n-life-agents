// Funde eines Durchgangs der Schlussprüfung ablegen; die Karten dazu baut und zählt die fn. Zwilling von agent.tool_record_check_findings.
import { defineActionTool } from '../../../../provisioning/kern/src/types.ts';
import { ALSO_ASKED, replyFor } from '../lib/final_reply.ts';

export default defineActionTool({
  noCard: 'Arbeitsnotiz; ein Vorschlag wird erst beim Tipp gespeichert',
  description: 'Record the findings of ONE final-check pass over the whole draft: every real contradiction between two topics (or against the data) and every topic covered only halfway. The database adds open points and missing parts itself, brings an overview and then one card per point, and asks you for a second (last) pass only when a point changed topics. Write nothing about the findings in the chat, never count or number them. Each finding: category contradiction|missing, ref_a {"section_key":"...","topic":"..."} and quote_a (max 300 characters); for a contradiction also ref_b and quote_b. quote_a/quote_b: copy a short passage character for character from that topic text (same case, punctuation and umlauts; never paraphrase or translate). ref.topic is required whenever the part has topics and must be that topic exact name; then proposal (the changed topic: section_key, topic, content and the other topic fields) or question (max 300 characters). [] when nothing was found. ok:false invalid_finding or quote_not_found with index: fix that finding and call again; check_passes_exhausted: no further pass, offer to publish; no_draft: there is nothing to check.',
  fields: {
    domain: { type: 'string', required: true, description: 'Advisor domain of the plan' },
    findings: { type: 'string', required: true, description: 'JSON array string of all findings of this pass, fields as in the tool description; [] when none' },
    user_also_asked: { ...ALSO_ASKED.user_also_asked, required: true },
  },
  write: { fn: 'agent.fn_advisor_record_check_findings', role: 'host' },
  // user_also_asked gilt nur der Antwort, die fn übergeht es.
  params: (input, ctx) => ({ domain: input.domain, chat_id: ctx.chatId, findings: input.findings, user_also_asked: input.user_also_asked }),
  // prompt_ids bleibt weg: Das Modell soll die Karten nicht ankündigen.
  result: (r, sent) => ({ pass: r.pass, last_pass: r.last_pass, counts: r.counts, final_reply: replyFor(sent) }),
  rejected: (r) => ({ ok: false, error: `Not recorded (${r.code || 'error'})${r.index === undefined || r.index === null ? '' : `, finding ${r.index}`}: ${r.reason || ''}` }),
});
