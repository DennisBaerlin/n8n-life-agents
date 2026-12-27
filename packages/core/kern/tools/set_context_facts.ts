// Fakten in ein Haushalts-Dokument (family oder das eines Pakets). Den Geltungsbereich setzt die Datei selbst, damit keine Bindung ihn
// vergessen kann. Zwilling von agent.tool_set_context_facts; eigene Fakten einer Person schreibt set_own_context_facts.
import { defineWriteTool } from '../../../../provisioning/kern/src/types.ts';
import type { Json } from '../../../../provisioning/kern/src/types.ts';
import { factsCard } from '../lib/facts_card.ts';
import { packageKnowledge } from '../lib/manifests.ts';

const { languages, householdContexts, contextPackage } = packageKnowledge();
const packageContexts = householdContexts.length ? `; or a package household profile (${householdContexts.join(', ')}) only if that package is active per installed_packages` : '';

// Ist ein Feld kaputt, wird nichts davon gespeichert: Die fn lehnt diesen Text mit ihrem eigenen Satz ab.
const INVALID_JSON = '__invalid_json__';
function compose(persons: string | undefined, household: string | undefined): Json | undefined {
  if (!persons && !household) return undefined;
  try { return { ...(persons && { persons: JSON.parse(persons) }), ...(household && { household: JSON.parse(household) }) }; } catch { return INVALID_JSON; }
}

export default defineWriteTool({
  action: 'the set_context_facts action',
  description: `SECTION 0 (household) — capture household members and facts into the family context. Pass persons as a JSON ARRAY string and household as a JSON OBJECT string. A NEW person: omit person_id (the system assigns it) and pass first_name AND last_name (always both), birth_date (exact YYYY-MM-DD), role (owner|partner|child), and employment/insurance facts if known (free text stored verbatim in the words the user used, never translated). language = the code of the language for the bot fixed messages, ONLY one of ${languages.join('|')} and ONLY if the user states it - do not ask for it (after a new person is saved the owner gets a language button card automatically). Persons already listed in Household so far exist: to add facts to them, pass ONLY their person_id from that list + the new keys (never invent a person_id; the internal id is never shown to the user). Play back values you assembled over several turns before calling; if the user just gave the values with an explicit save instruction, call directly - the tool shows a short button confirmation and merges atomically (ok:false with a reason = rejected, fix and ask).`,
  fields: {
    persons: { type: 'string', description: 'JSON array string of person objects: new person {first_name, last_name, birth_date, role, ...} without person_id; existing person {person_id, ...new keys}' },
    household: { type: 'string', description: 'JSON object string of household-level facts (e.g. {"joint_finances": true})' },
    context_name: { type: 'string', default: 'family', description: `family (default)${packageContexts}` },
    content: { type: 'string', description: 'Optional prose body to replace the context document text' },
  },
  write: { fn: 'agent.fn_set_context_facts', role: 'host' },
  async params(input, ctx) {
    const facts = compose(input.persons, input.household);
    // Karte und Schreibvorgang nutzen dieses eine Ergebnis: „-10 days“ steht als Datum auf der Karte.
    const row = await ctx.db.as('host').one<{ facts: Json | null }>('SELECT core.fn_resolve_fact_dates($1::jsonb) AS facts', [facts === undefined ? null : JSON.stringify(facts)]);
    // Nur Leerraum ersetzte den gespeicherten Text, ohne dass die Karte es sagt: Die fn behält ihn nur bei ''.
    const content = input.content?.trim() ? input.content : '';
    return { context_name: input.context_name, facts: row?.facts ?? undefined, content, scope: 'household', chat_id: ctx.chatId };
  },
  card: (p) => factsCard({ contextName: p.context_name, package: contextPackage(p.context_name), facts: p.facts, content: p.content }),
  result: (r) => ({ context_name: r.context_name, created: r.created, persons_count: r.persons_count, last_confirmed_at: r.last_confirmed_at }),
  // Sprach-Auswahl für jede neue Person ohne Sprache, immer an den Owner. Den Tipp auf lang:<person_id>:<code> bedient der Verteiler.
  async after(_p, r, ctx) {
    const missing = Array.isArray(r.language_missing) ? r.language_missing : [];
    if (!missing.length) return;
    const row = await ctx.db.as('host').one<{ owner: string | null; languages: { code: string; name: string }[]; persons: { id: string; name: string }[] | null }>(
      `SELECT core.fn_person_chat_id(agent.fn_owner_person_id())::text AS owner,
              (SELECT jsonb_agg(jsonb_build_object('code', l.code, 'name', l.name) ORDER BY l.ord) FROM core.ui_languages l) AS languages,
              (SELECT jsonb_agg(jsonb_build_object('id', p->>'person_id', 'name', p->>'first_name') ORDER BY ord)
                 FROM agent.core_contexts c, jsonb_array_elements(c.metadata->'facts'->'persons') WITH ORDINALITY AS x(p, ord)
                WHERE c.name = 'family' AND p->>'person_id' = ANY($1::text[])) AS persons`, [missing]);
    if (!row?.owner) return;
    const texts = await ctx.texts({ chatId: row.owner, keys: ['core.lang.picker'] });
    let failed: unknown;
    for (const { id, name } of row.persons ?? []) {
      const buttons = [row.languages.map((l) => ({ text: l.name, data: `lang:${id}:${l.code}` }))];
      try { await ctx.tg.sendText(row.owner, texts.fill('core.lang.picker', { name }), { buttons }); } catch (err) { failed ??= err; }
    }
    if (failed) throw failed;
  },
});
