// Vergleicher des Zwillings-Laufs: zwei Spuren hinein, Unterschiede heraus. Eine Spur hält fest, was ein Durchgang nach außen getan hat, sei es
// unter n8n oder im Kern; wie sie entsteht, ist Sache des Aufrufers. Kein Zugriff auf Netz, Datenbank oder Dateien.
import type { Json, JsonObject } from '../src/types.ts';
import { isDeepStrictEqual } from 'node:util';
import type { TgCall } from './helpers.ts';

export interface Trace {
  // Beginn des Durchgangs, vor dem Anlegen seiner Daten: Bezug aller Zeitpunkte, selbst nicht verglichen.
  startedAt: string;
  // Nur für den einen Fehler von n8n, den der Vergleich ausgleicht (shown).
  side: 'n8n' | 'kern';
  // Ganze Anfragen ans Modell, Aufträge an den Bild-Maler und übrige Aufrufe nach außen, je in der Reihenfolge, in der sie hinausgingen.
  model: JsonObject[];
  telegram: TgCall[];
  pictures: JsonObject[];
  calls: JsonObject[];
  // Alle Zeilen je Tabelle (schema.tabelle) nach dem Durchgang, in der Reihenfolge ihres Entstehens, nie nach einer Zufalls-Kennung sortiert.
  tables: Record<string, JsonObject[]>;
  // Was der Aufrufer (Verteiler) zurückbekam.
  returned: Json[];
}
const PARTS = ['model', 'telegram', 'pictures', 'calls', 'tables', 'returned'] as const;

export interface Allowed {
  // Teil und Ort, mit / getrennt; * steht für genau eine Stelle oder einen Schlüssel. Gilt auch für alles darunter.
  at: `${(typeof PARTS)[number]}/${string}`;
  reason: string;
  // Nur dieser Teil des Textes darf abweichen oder fehlen, der Rest muss gleich sein.
  cut?: RegExp;
  // Nur genau dieser Wert links (n8n) gegen genau diesen rechts; undefined = fehlt.
  pair?: readonly [Json | undefined, Json | undefined];
  // Nur, wenn der Ort links fehlt; ein Muster muss dazu auf das JSON rechts passen.
  added?: true | RegExp;
  // Zwei Zahlen, höchstens um diesen Anteil auseinander.
  near?: number;
}
// Ergebnis eines Werkzeugs, wie das Modell es sieht und wie es im Gedächtnis steht.
const TOLD = ['model/*/messages/*/content/*/content', 'tables/agent.*_chat_memory/*/message/content'] as const;
// n8n gegen Kern, aus kern-spec-seam.md 8.4. Zeitpunkte stehen nicht hier: Für sie gilt TOLERANCE_MS.
export const ALLOWED: readonly Allowed[] = [
  { at: 'tables/agent.hitl_cards/*/execution_id', reason: 'Kennung des Laufs: n8n zählt, der Kern trägt kern-<Lauf> ein' },
  { at: 'tables/agent.hitl_pending/*/execution_id', reason: 'wie agent.hitl_cards' },
  { at: 'tables/agent.hitl_cards/*/resume_url', reason: 'Weck-Adresse: Wait-Knoten von n8n oder Dienst des Kerns' },
  ...(['update_id', 'exec_id', 'claimed_by'] as const).map((key): Allowed => ({ at: `tables/agent.ingress_buffer/*/${key}`, reason: 'Nummer der Nachricht oder des Tipps, je Durchgang neu; den Eingang führt auf beiden Seiten n8n' })),
  { at: 'tables/agent.runs', reason: 'Zustand der Läufe, den nur der Kern führt' },
  { at: 'tables/agent.run_steps', reason: 'Protokoll der Läufe, das nur der Kern führt' },
  { at: 'tables/core.llm_usage/*', added: true, reason: 'Der Kern schreibt den Verbrauch sofort, n8n holt ihn nachts beim Gateway ab' },
  { at: 'model/*/stream', reason: 'Der Kern liest die Antwort als Datenstrom, der Inhalt ist derselbe' },
  { at: 'model/*/tools/*/cache_control', reason: 'Cache-Marke am letzten Werkzeug; die Folge der Werkzeuge ist auf beiden Seiten anders' },
  { at: 'model/*/tools/*/input_schema/properties/input', pair: [{ type: 'string' }, undefined], reason: 'Werkzeug ohne Angaben: n8n schreibt ein Feld input dazu, das niemand liest' },
  { at: 'tables/agent.hitl_cards/*/summary_keys/*', reason: 'Prüfsumme über die innere Form der Karte, verglichen nur mit Karten derselben Seite; was auf der Karte steht, zeigt telegram' },
  { at: 'tables/agent.hitl_cards/*/summary_subject', reason: 'wie summary_keys: n8n schreibt eine leere Notiz als leeren Text, der Kern gar nicht' },
  { at: 'telegram/*/body/text', cut: /(?<=• Kurs-Symbol: )[^\n]+/, reason: 'Kauf-Karte: n8n zeigt nur das genannte Kürzel, der Kern das gespeicherte samt geprüftem Kurs' },
  { at: 'tables/estate.case_tasks/*/subject_ref', cut: /(?<=^asset:)\d+/, reason: 'Fortlaufende Nummer in einem Text' },
  { at: 'model/*/tools/expert_panel/description', cut: /(?<=complementary viewpoints) \(e\.g\. [^()]*\)/, reason: 'Beispiel-Rollen, im Kern neutral' },
  { at: 'model/*/tools/tool_set_onboarding_section', added: true, reason: 'In n8n gebaut, aber nicht mit dem Berater verbunden' },
  ...TOLD.flatMap((at): Allowed[] => [
    { at, pair: ['""', []], reason: 'Lesendes Werkzeug ohne Zeile: n8n schickt einen leeren Text, der Kern die leere Liste' },
    { at, pair: ['""', { ok: false, error: 'No context document with this name is available for this user. Use a name from the manifest.' }], reason: 'load_context mit unbekanntem Namen: n8n schweigt, der Kern sagt, woran es liegt' },
    { at: `${at}/*`, pair: [null, undefined], reason: 'Ein Wert, den die Datenbank-Funktion nicht nennt: n8n schreibt null, der Kern lässt das Feld weg' },
    { at: `${at}/target_date`, cut: /^"|T00:00:00\.000Z"$/g, reason: 'Zieldatum: n8n schreibt es als Zeitpunkt mit Anführungszeichen, der Kern als Tag' },
    { at: `${at}/price_status/price`, near: 0.02, reason: 'Echter Börsenkurs, zwischen den Durchgängen bewegt' },
    { at: `${at}/created/*/id`, reason: 'Fortlaufende Nummer; welche Tabelle gemeint ist, sagt nur die Art daneben' },
  ]),
  ...['false', false].map((value): Allowed => ({ at: 'telegram/*/body/disable_notification', pair: [value, undefined], reason: 'Mit Ton senden: n8n schreibt es dazu, der Kern lässt die Vorgabe weg' })),
  { at: 'telegram/*/body/disable_web_page_preview', pair: [undefined, true], reason: 'Karte nach dem Tipp: n8n klappt die Vorschau eines Links auf, der Kern nicht' },
  { at: 'telegram/*/body/doc_name', pair: ['liste.png', 'card.png'], reason: 'Dateiname der Bild-Karte, bei einem Foto nicht zu sehen' },
  { at: 'tables/finance.market_prices/*/price', near: 0.02, reason: 'wie price_status' },
  { at: 'tables/agent.morning_notes/*', added: /"error":"other \(<Kennung[^"]*","step":"model","time":"[\d:]+","workflow":"agent\.\w+"/, reason: 'Störungs-Notiz an den Owner, wenn der Anbieter eine Anfrage ablehnt: n8n legt sie auch an, nur nicht bei Läufen über den Test-Eingang' },
  { at: 'returned/*/error', pair: ['Bad request - please check your parameters', 'other'], reason: 'Derselbe Fehler des Anbieters: n8n nennt seine Überschrift, der Kern den Code; der Nutzer liest output' },
  { at: 'returned/*/ok', pair: [undefined, false], reason: 'n8n nennt bei einem gescheiterten Lauf nur error' },
  { at: 'returned/*/error', pair: [undefined, 'core_onboarding_required'], reason: 'Das Tor in n8n liefert den Text ohne Code' },
];

export interface Difference { at: string; left: Json | undefined; right: Json | undefined }
export interface Comparison { differences: Difference[]; unused: Allowed[] }

// ---- Form ---------------------------------------------------------------------------------------------------------
// Gleichwertige Schreibweisen werden auf beiden Seiten eine. Was Modell oder Nutzer anders sähen, bleibt verschieden.
const isObject = (v: unknown): v is JsonObject => typeof v === 'object' && v !== null && !Array.isArray(v);
const mapped = (v: Json | undefined, change: (x: JsonObject) => JsonObject): Json | undefined => (Array.isArray(v) ? v.map((x) => (isObject(x) ? change(x) : x)) : v);
const blocks = (text: Json | undefined): Json | undefined => (typeof text === 'string' ? [{ type: 'text', text }] : text);

// Ergebnis eines Werkzeugs: n8n packt ein Objekt in eine Liste. Nur Objekt und Liste werden gelesen, ein doppelt verpackter Text bleibt Text.
// proposal sind die Angaben einer Karte nach „Anpassen“; n8n schreibt dort auch die leeren hinein.
function result(text: Json | undefined): Json | undefined {
  if (typeof text !== 'string') return text;
  try {
    const value = JSON.parse(text) as Json;
    const one = Array.isArray(value) && value.length === 1 && isObject(value[0]) ? value[0] : value;
    if (isObject(one) && typeof one.proposal === 'string') return { ...one, proposal: proposal(one.proposal) };
    return typeof one === 'object' && one ? one : text;
  } catch { return text; }
}
function proposal(text: string): Json {
  try {
    const given = JSON.parse(text) as Json;
    return isObject(given) ? Object.fromEntries(Object.entries(given).filter(([, v]) => v !== '')) : text;
  } catch { return text; }
}

// Ohne required ist nichts Pflicht. Die leere Vorgabe setzt n8n an jedes freiwillige Feld.
function schema({ $schema: _, ...s }: JsonObject): JsonObject {
  const required = s.required ?? [];
  const plain = ([name, field]: [string, Json | undefined]): [string, Json | undefined] => {
    if (!isObject(field) || field.default !== '' || (Array.isArray(required) && required.includes(name))) return [name, field];
    const { default: _empty, ...rest } = field;
    return [name, rest];
  };
  return { ...s, required, ...(isObject(s.properties) ? { properties: Object.fromEntries(Object.entries(s.properties).map(plain)) } : {}) };
}

// Werkzeuge gelten in jeder Folge. Nach Namen abgelegt, verschiebt ein fehlendes die übrigen nicht. Ein doppelter Name ginge dabei verloren,
// dann bleibt die Liste.
const byName = (tools: JsonObject[]): Json => (new Set(tools.map((t) => t.name)).size === tools.length ? Object.fromEntries(tools.map((t) => [String(t.name), t])) : tools);
const request = (r: JsonObject): JsonObject => ({
  ...r, system: blocks(r.system),
  messages: mapped(r.messages, (m) => ({ ...m, content: mapped(blocks(m.content), (b) => (b.type === 'tool_result' ? { ...b, content: result(b.content) } : b)) })),
  tools: Array.isArray(r.tools) ? byName(mapped(r.tools, (t) => (isObject(t.input_schema) ? { ...t, input_schema: schema(t.input_schema) } : t)) as JsonObject[]) : r.tools,
});

// Zeile eines Gedächtnisses: Aufrufe stehen in tool_calls oder als Block in content (agent.fn_memory_window liest beide).
function memory(message: JsonObject): JsonObject {
  if (message.type === 'tool') return { ...message, content: result(message.content) };
  if (message.type !== 'ai' || !Array.isArray(message.content)) return message;
  const calls = Array.isArray(message.tool_calls) ? [...message.tool_calls] : [];
  const content = message.content.filter((b) => {
    if (!isObject(b) || b.type !== 'tool_use') return true;
    const { id, name, input: args } = b;
    if (!calls.some((c) => isObject(c) && isDeepStrictEqual([c.id, c.name, c.args], [id, name, args]))) calls.push({ id, name, args, type: 'tool_call' });
    return false;
  });
  return { ...message, content, tool_calls: calls };
}

// Text an Telegram als HTML, wie der Nutzer ihn sieht: aus Markdown (alte Fassung, ohne Verschachtelung), HTML oder reinem Text.
const escaped = (s: string): string => s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
const MARKDOWN = /\\([_*`[])|```(?:\w+\n)?([\s\S]*?)```|`([^`]*)`|\*([^*]*)\*|_([^_]*)_|\[([^\]]*)\]\(([^)]*)\)|\[([^\]]*)\]|[&<>]/g;
const fromMarkdown = (s: string): string => s.replace(MARKDOWN, (all: string, literal?: string, pre?: string, code?: string, bold?: string, italic?: string, label?: string, url?: string, bare?: string) => {
  for (const [tag, text] of [['pre', pre], ['code', code], ['b', bold], ['i', italic]] as const) if (text !== undefined) return `<${tag}>${escaped(text)}</${tag}>`;
  return label === undefined ? escaped(literal ?? bare ?? all) : `<a href="${escaped(url!)}">${escaped(label)}</a>`;
});
const fromHtml = (s: string): string => s.replace(/&quot;/g, '"').replace(/&(?!(?:amp|lt|gt);)/g, '&amp;');
function shown(line: JsonObject, side: Trace['side']): JsonObject {
  if (!isObject(line.body)) return line;
  const { parse_mode: mode, ...body } = line.body;
  if (mode !== undefined && mode !== 'HTML' && mode !== 'Markdown') return line;
  // Nach dem Tipp sendet n8n den für Markdown geschützten Text als HTML: Der Nutzer sieht \_ statt _. Der Kern zeigt es richtig, darum nur hier und nur bei n8n.
  const edited = side === 'n8n' && mode === 'HTML' && /^editMessage(?:Text|Caption)$/.test(String(line.method));
  for (const key of ['text', 'caption']) {
    const text = body[key];
    if (typeof text === 'string') body[key] = mode === 'Markdown' ? fromMarkdown(text) : mode === 'HTML' ? fromHtml(edited ? text.replace(/\\([_*`[])/g, '$1') : text) : escaped(text);
  }
  return { ...line, body };
}

// Nach einer Antwort ohne Text legt n8n eine leere Zeile ins Gedächtnis, der Kern keine. agent.fn_memory_window lässt sie beim Lesen weg. Sie fällt
// vor dem Zählen der Zeilen heraus, sonst hätten alle danach eine andere Nummer.
const wordless = (m: Json | undefined): boolean => isObject(m) && m.type === 'ai' && m.content === '' && !(Array.isArray(m.tool_calls) && m.tool_calls.length);
const spoken = (t: Trace): Trace => (t.side === 'kern' ? t : { ...t, tables: Object.fromEntries(Object.entries(t.tables).map(([table, rows]) =>
  [table, table.endsWith('_chat_memory') ? rows.filter((row) => !wordless(row.message)) : rows])) });

const aligned = (t: Trace): Record<(typeof PARTS)[number], Json> => ({
  model: t.model.map(request), telegram: t.telegram.map((line) => shown(line as unknown as JsonObject, t.side)), pictures: t.pictures, calls: t.calls, returned: t.returned,
  tables: Object.fromEntries(Object.entries(t.tables).map(([table, rows]) => [table,
    table.endsWith('_chat_memory') ? rows.map((row) => (isObject(row.message) ? { ...row, message: memory(row.message) } : row)) : rows])),
});

// ---- Kennungen ----------------------------------------------------------------------------------------------------
// Kennung eines Laufs, Karte in einem Knopf und Code einer Einladung. Andere 32 Hex-Zeichen sind Prüfsummen über Inhalt und bleiben stehen.
const ID = /\b[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\b|(?<=\b[a-z_]+:|\?start=)[0-9a-f]{32}\b/g;
const ID_FIELD = /\/(?:token|messageId|message_id|callback_query_id)$|^tables\/(?:core\.llm_usage\/\d+|agent\.hitl_cards\/\d+\/messages\/\d+)\/id$|^tables\/agent\.pairing_state\/\d+\/challenge$/;

// Fortlaufende Nummern der Datenbank: Der Probelauf vor der Karte verbraucht im Kern eine. An ihre Stelle tritt der Platz der Zeile in ihrer
// Tabelle, auch in jedem Verweis: job_match_id zeigt auf die eine Tabelle, die job_matches heißt. Gibt es sie nicht genau einmal oder die Zeile
// nicht, bleibt die Zahl. Nummern in Texten und Knöpfen bleiben immer.
const NAMED = /(?:^|_)(tx|holding|statement)$/;
const TABLE: Record<string, string> = { tx: 'finance.transactions', holding: 'finance.depot_holdings', statement: 'finance.bank_statements' };
function rowNumbers(tables: Trace['tables']): (at: string, value: number) => Json {
  const rows = new Map(Object.entries(tables).map(([table, list]) => [table, new Map(list.map((row, i) => [row.id, `<${table} ${i + 1}>`]))]));
  const targets = new Map<string, string | undefined>();
  const target = (field: string): string | undefined => {
    if (!targets.has(field)) {
      const names = [field, `${field}s`, `${field}es`, field.replace(/y$/, 'ies')];
      const found = [...rows.keys()].filter((table) => names.includes(table.slice(table.indexOf('.') + 1)));
      targets.set(field, TABLE[NAMED.exec(field)?.[1] ?? ''] ?? (found.length === 1 ? found[0] : undefined));
    }
    return targets.get(field);
  };
  return (at, value) => {
    const table = /^tables\/([^/]+)\/\d+\/id$/.exec(at)?.[1] ?? target(/([^/]+)_ids?(?:\/\d+)?$/.exec(at)?.[1] ?? '');
    return (table && rows.get(table)?.get(value)) || value;
  };
}

type Rule = Allowed & { place: RegExp };
const compiled = (rule: Allowed): Rule => ({ ...rule, place: new RegExp(`^${rule.at.replace(/[.*]/g, (c) => (c === '*' ? '[^/]+' : '\\.'))}$`) });

// Ersetzt jede Kennung durch ihre Reihenfolge in dieser Spur: Zeigt ein Knopf auf die falsche Karte, passt sie nicht mehr. Ohne Nummer bleibt
// eine Kennung, die nur einmal vorkommt; ganz erlaubte Orte zählen nicht mit. Sonst verschöbe eine Nachricht zu viel alle Nummern danach.
// Gezählt wird nach dem Alphabet der Schlüssel: Beide Seiten schreiben sie in eigener Folge.
function numbered(trace: Trace, rules: readonly Rule[]): JsonObject {
  const whole = rules.filter((r) => !r.cut && !r.pair && !r.added && !r.near);
  const count = new Map<string, number>();
  const order = new Map<string, number>();
  const parts = aligned(trace);
  const numberOf = rowNumbers(trace.tables);
  let id = (key: string): string => { count.set(key, (count.get(key) ?? 0) + 1); return key; };
  const walk = (value: Json | undefined, at: string): Json | undefined => {
    if (whole.some((r) => r.place.test(at))) return value;
    if (Array.isArray(value)) return value.map((v, i) => walk(v, `${at}/${i}`) ?? null);
    if (typeof value === 'object' && value) return Object.fromEntries(Object.keys(value).sort().map((k) => [k, walk(value[k], `${at}/${k}`)]));
    if ((typeof value === 'string' || typeof value === 'number') && ID_FIELD.test(at)) return id(String(value));
    if (typeof value === 'number') return numberOf(at, value);
    // n8n schreibt manche Nummer als Text.
    if (typeof value === 'string' && /^\d+$/.test(value) && /_ids?(?:\/\d+)?$/.test(at)) { const row = numberOf(at, Number(value)); return typeof row === 'string' ? row : value; }
    return typeof value === 'string' ? value.replace(ID, (key) => id(key)) : value;
  };
  const all = (): JsonObject => Object.fromEntries(PARTS.map((part) => [part, walk(parts[part], part)]));
  all();
  id = (key) => {
    if (count.get(key) === 1) return '<Kennung>';
    if (!order.has(key)) order.set(key, order.size + 1);
    return `<Kennung ${order.get(key)}>`;
  };
  return all();
}

// ---- Vergleich ----------------------------------------------------------------------------------------------------
// Ein Zeitpunkt gilt als gleich, wenn sein Abstand zum Beginn des Durchgangs stimmt; n8n braucht für dieselbe Arbeit länger. Kleiner als der
// Unterschied zwischen Karte (10 min) und Sperre (16 min).
const TOLERANCE_MS = 5 * 60_000;
const INSTANT = /(\d{4}-\d\d-\d\d[T ]\d\d:\d\d:\d\d(?:\.\d+)?(?:Z|[+-]\d\d(?::?\d\d)?)?)/;

export function compareTraces(left: Trace, right: Trace, allowed: readonly Allowed[] = ALLOWED): Comparison {
  const rules = allowed.map(compiled);
  const used = new Set<Rule>();
  const gap = Date.parse(right.startedAt) - Date.parse(left.startedAt);

  const same = (a: Json | undefined, b: Json | undefined): boolean => {
    if (a === b) return true;
    if (typeof a !== 'string' || typeof b !== 'string') return false;
    const [x, y] = [a.split(INSTANT), b.split(INSTANT)];
    return x.length === y.length && x.every((s, i) => s === y[i] || (i % 2 === 1 && Math.abs(Date.parse(y[i]!) - Date.parse(s) - gap) <= TOLERANCE_MS));
  };
  const excused = (rule: Allowed, a: Json | undefined, b: Json | undefined): boolean => {
    if (rule.cut) return typeof a === 'string' && typeof b === 'string' && same(a.replace(rule.cut, ''), b.replace(rule.cut, ''));
    if (rule.near) return typeof a === 'number' && typeof b === 'number' && Math.abs(a - b) <= rule.near * Math.abs(a);
    if (rule.added) return a === undefined && (rule.added === true || rule.added.test(JSON.stringify(b)));
    return !rule.pair || isDeepStrictEqual([a, b], rule.pair);
  };

  const walk = (a: Json | undefined, b: Json | undefined, at: string): Difference[] => {
    const found = inside(a, b, at);
    const rule = found.length ? rules.find((r) => r.place.test(at) && excused(r, a, b)) : undefined;
    if (!rule) return found;
    used.add(rule);
    return [];
  };
  const inside = (a: Json | undefined, b: Json | undefined, at: string): Difference[] => {
    if (Array.isArray(a) && Array.isArray(b)) return lists(a, b, at);
    if (typeof a === 'object' && a && typeof b === 'object' && b && !Array.isArray(a) && !Array.isArray(b)) {
      return [...new Set([...Object.keys(a), ...Object.keys(b)])].flatMap((k) => walk(a[k], b[k], `${at}/${k}`));
    }
    return same(a, b) ? [] : [{ at, left: a, right: b }];
  };
  // Gleicher Anfang und gleiches Ende fallen weg: Eine Nachricht zu viel ist ein Unterschied und nicht jede danach.
  const lists = (a: Json[], b: Json[], at: string): Difference[] => {
    const equal = (i: number, j: number): boolean => walk(a[i], b[j], `${at}/${i}`).length === 0;
    const shorter = Math.min(a.length, b.length);
    let head = 0;
    while (head < shorter && equal(head, head)) head++;
    let tail = 0;
    while (tail < shorter - head && equal(a.length - 1 - tail, b.length - 1 - tail)) tail++;
    const found: Difference[] = [];
    for (let i = head; i < Math.max(a.length, b.length) - tail; i++) {
      found.push(...walk(i < a.length - tail ? a[i] : undefined, i < b.length - tail ? b[i] : undefined, `${at}/${i}`));
    }
    return found;
  };

  const [a, b] = [numbered(spoken(left), rules), numbered(spoken(right), rules)];
  const differences = PARTS.flatMap((part) => walk(a[part], b[part], part));
  return { differences, unused: allowed.filter((_, i) => !used.has(rules[i]!)) };
}

// ---- Für die Aufrufer ---------------------------------------------------------------------------------------------
// Sortiert nach der ersten Zeit einer Zeile, bei Gleichstand nach ihrer Nummer, sonst nach ihrem Inhalt: Die Stelle in der Tabelle ändert sich mit jedem UPDATE.
const born = (row: JsonObject): number => Math.min(...Object.values(row).flatMap((v) => (typeof v === 'string' && /^\d{4}-\d\d-\d\dT/.test(v) ? [Date.parse(v)] : [])), Infinity);
// Dienste melden sich beim Start gleichzeitig an, ihre Folge bedeutet nichts: Sie stehen nach Namen.
export const ordered = (table: string, rows: JsonObject[]): JsonObject[] => rows.sort((x, y) => {
  if (table === 'core.services') return String(x.name) < String(y.name) ? -1 : 1;
  const [i, j] = [born(x), born(y)];
  if (i !== j) return i - j;
  return typeof x.id === 'number' && typeof y.id === 'number' ? x.id - y.id : JSON.stringify(x) < JSON.stringify(y) ? -1 : 1;
});

// Fasst gleiche Orte zusammen: Stellen in Listen, Werkzeuge und Felder eines Schemas. Fehlt ein Werkzeug oder Feld ganz, bleibt sein Name stehen.
export interface Place { at: string; count: number; first: Difference }
export const places = (differences: readonly Difference[]): Place[] =>
  Object.entries(Object.groupBy(differences, ({ at }) => at.replace(/\/(tools|properties)\/[^/]+(?=\/)/g, '/$1/*').replace(/\/\d+(?=\/|$)/g, '/*')))
    .map(([at, all]) => ({ at, count: all!.length, first: all![0]! }));
