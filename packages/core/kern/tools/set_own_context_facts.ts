// Fakten der fragenden Person in ihr eigenes Dokument (Lebenslauf-Daten, Vorlieben). Die Person bestätigt selbst, der Owner erfährt nichts;
// darum kennt das Werkzeug weder scope noch persons oder household. Zwilling von agent.tool_set_own_context_facts.
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import type { Json } from '../../../../provisioning/kern/src/types.ts';
import { factsCard } from '../lib/facts_card.ts';

// Kaputtes JSON geht als dieser Text an die fn, die es mit ihrem eigenen Satz ablehnt; {} zählt als nicht angegeben.
const INVALID_JSON = '__invalid_json__';
function parseFacts(text: string): Json | undefined {
  try {
    const facts = JSON.parse(text);
    return Object.keys(facts).length ? facts : undefined;
  } catch { return INVALID_JSON; }
}

export default defineWriteTool({
  action: 'the set_context_facts action',
  description: 'Persist confirmed facts of the asking person into their own context document (per-entry button confirmation by that person). CALL ONLY AFTER the user confirmed the fact(s) in chat. facts is a JSON object string with only the top-level fields that changed; the other fields are preserved, an array is REPLACED as a whole. Raw values only, never compute. The database resolves relative dates. ok:false with a reason means rejected (e.g. a derived/invalid field) - fix and retry, or ask the user.',
  fields: {
    context_name: { type: 'string', required: true, description: 'Name of the personal facts context' },
    facts: { type: 'string', required: true, description: 'JSON object string of RAW fields to merge, only the changed ones' },
    content: { type: 'string', description: 'Optional prose description stored alongside the facts; omit to keep the existing prose.' },
  },
  write: { fn: 'agent.fn_set_own_context_facts', role: 'host' },
  async params(input, ctx) {
    const facts = parseFacts(input.facts);
    // Karte und Schreibvorgang nutzen dieses eine Ergebnis: „-12 years“ steht als Datum auf der Karte.
    const row = await ctx.db.as('host').one<{ facts: Json | null; package: string | null }>(
      `SELECT core.fn_resolve_fact_dates($1::jsonb) AS facts,
              (SELECT v.package FROM core.context_validators v WHERE v.context_name = $2) AS package`,
      [facts === undefined ? null : JSON.stringify(facts), input.context_name]);
    // Nur Leerraum ersetzte die gespeicherte Beschreibung, ohne dass die Karte es sagt: Die fn behält sie nur bei ''.
    const content = input.content?.trim() ? input.content : '';
    return withCard(
      { context_name: input.context_name, facts: facts === undefined ? undefined : row?.facts ?? undefined, content, chat_id: ctx.chatId },
      { package: row?.package || 'core' });
  },
  card: (params, _preview, extra) => factsCard({ contextName: params.context_name, package: extra.package, facts: params.facts, content: params.content }),
  result: (r) => ({ context_name: r.context_name, created: r.created, persons_count: r.persons_count, last_confirmed_at: r.last_confirmed_at }),
});
