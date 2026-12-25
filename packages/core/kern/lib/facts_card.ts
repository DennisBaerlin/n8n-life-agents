// Karte für Fakten eines Kontext-Dokuments: dieselbe Rechnung wie die Summary von agent.tool_set_context_facts, verglichen in
// core_plan_tools.test.ts. Die Beschriftungen stehen im Textkatalog des Pakets, dem der Kontext gehört: <pkg>.facts.<kontext>.<feld>.
import type { CardLine, CardSummary, Json, JsonObject, PackageName } from '../../../../provisioning/kern/src/types.ts';

const ORDER = ['role', 'birth_date', 'employment_status', 'citizenships', 'language', 'persona'];
const SKIP = ['person_id', 'first_name', 'last_name', 'as_of', '_meta'];

const isObject = (v: Json | undefined): v is JsonObject => typeof v === 'object' && v !== null && !Array.isArray(v);
const human = (key: string): string => (key.charAt(0).toUpperCase() + key.slice(1)).replace(/_/g, ' ');
const rank = (key: string): number => (ORDER.includes(key) ? ORDER.indexOf(key) : ORDER.length);
const sorted = (o: JsonObject): string[] => Object.keys(o).filter((k) => !SKIP.includes(k)).sort((a, b) => rank(a) - rank(b));

function entry(it: Json | undefined): string {
  if (it === null || it === undefined) return '?';
  if (typeof it !== 'object') return String(it);
  const o: JsonObject = Array.isArray(it) ? {} : it;
  const name = o.name || o.title || JSON.stringify(it);
  const detail = o.level || (o.salary_expectation_eur !== null && o.salary_expectation_eur !== undefined ? `~${o.salary_expectation_eur} €` : '');
  return detail ? `${name} (${detail})` : String(name);
}

function factLine(pre: string, key: string, v: Json | undefined): CardLine {
  const base = { label: pre + key, label_fallback: human(key) };
  if (v === null) return { ...base, kind: 'removed', value: null };
  if (key === 'role') return { ...base, kind: 'enum', enum: 'core.enum.role', value: v };
  if (key === 'language') return { ...base, kind: 'language', value: v };
  if (key === 'persona') return { ...base, kind: 'enum', enum: 'core.persona.name', value: v };
  if (typeof v === 'boolean') return { ...base, kind: 'bool', value: v };
  if (typeof v === 'string' && /^\d{4}-\d{2}-\d{2}$/.test(v)) return { ...base, kind: 'date', value: v };
  // Codes wie month oder gross haben einen eigenen Katalog-Text; ohne ihn steht der Code da.
  if (typeof v === 'string' && /^[a-z][a-z_]*$/.test(v)) return { ...base, kind: 'key', value: `${pre}${key}.${v}`, fallback: v };
  if (Array.isArray(v)) return { ...base, kind: 'text', value: v.map(entry).join(', ') };
  if (isObject(v)) return { ...base, kind: 'text', value: JSON.stringify(v) };
  return { ...base, kind: 'text', value: v };
}

// facts = genau das, was gespeichert wird (nach core.fn_resolve_fact_dates). persons und household kennt nur das Haushalts-Dokument.
export function factsCard(o: { contextName: string; package: PackageName; facts: Json | undefined; content: string }): CardSummary {
  const pre = `${o.package}.facts.${o.contextName}.`;
  const facts = isObject(o.facts) ? o.facts : {};
  const lines: CardLine[] = [];
  for (const p of Array.isArray(facts.persons) ? facts.persons : []) {
    const person = isObject(p) ? p : {};
    lines.push({ kind: 'heading', label: 'core.label.person', value: [person.first_name, person.last_name].filter(Boolean).join(' ') || person.person_id || '?' });
    lines.push(...sorted(person).map((k) => factLine(pre, k, person[k])));
  }
  const household = isObject(facts.household) ? facts.household : {};
  const own = sorted(household);
  if (own.length) lines.push({ kind: 'heading', label: 'core.facts.family.household', value: '' }, ...own.map((k) => factLine(pre, k, household[k])));
  lines.push(...sorted(facts).filter((k) => k !== 'persons' && k !== 'household').map((k) => factLine(pre, k, facts[k])));
  if (o.content.trim()) lines.push({ kind: 'note', value: 'core.hitl.note.prose_replaced' });
  if (!lines.length) lines.push({ kind: 'note', value: 'core.hitl.note.no_facts' });
  return {
    title: 'core.hitl.set_context_facts', title_params: { context: { kind: 'key', value: `${pre}title`, fallback: o.contextName } },
    card_kind: 'change', lines,
  };
}
