// Vergleicher des Zwillings-Laufs: zwei Spuren hinein, Unterschiede heraus. Eine Spur hält fest, was ein Durchgang nach außen getan hat, sei es
// unter n8n oder im Kern; wie sie entsteht, ist Sache des Aufrufers. Kein Zugriff auf Netz, Datenbank oder Dateien.
import type { Json, JsonObject } from '../src/types.ts';
import type { TgCall } from './helpers.ts';

export interface Trace {
  // Beginn des Durchgangs, vor dem Anlegen seiner Daten: Bezug aller Zeitpunkte, selbst nicht verglichen.
  startedAt: string;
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
  // Nur dieser Wert, und nur gegen „fehlt“.
  only?: Json;
  // Nur, wenn der Ort links (n8n) fehlt.
  added?: true;
}
// n8n gegen Kern, aus kern-spec-seam.md 8.4. Zeitpunkte stehen nicht hier: Für sie gilt TOLERANCE_MS.
export const ALLOWED: readonly Allowed[] = [
  { at: 'tables/agent.hitl_cards/*/execution_id', reason: 'Kennung des Laufs: n8n zählt, der Kern trägt kern-<Lauf> ein' },
  { at: 'tables/agent.hitl_pending/*/execution_id', reason: 'wie agent.hitl_cards' },
  { at: 'tables/agent.hitl_cards/*/resume_url', reason: 'Weck-Adresse: Wait-Knoten von n8n oder Dienst des Kerns' },
  { at: 'tables/agent.runs', reason: 'Zustand der Läufe, den nur der Kern führt' },
  { at: 'tables/agent.run_steps', reason: 'Protokoll der Läufe, das nur der Kern führt' },
  { at: 'model/*/system/*/text', cut: /^<<la-wf:[^>\n]{0,120}>>(?:\n|$)/, reason: 'Kennzeile, an der der LLM-Gateway den n8n-Ablauf erkennt' },
  { at: 'model/*/cache_control', reason: 'Cache-Marke: für n8n setzt sie der LLM-Gateway' },
  { at: 'model/*/system/*/cache_control', reason: 'Cache-Marke, wie oben' },
  { at: 'model/*/tools/*/cache_control', reason: 'Cache-Marke, wie oben' },
  { at: 'returned/*/error', only: 'core_onboarding_required', reason: 'Das Tor in n8n liefert den Text ohne Code' },
  { at: 'model/*/tools/tool_set_onboarding_section', added: true, reason: 'In n8n gebaut, aber nicht mit dem Berater verbunden' },
];

export interface Difference { at: string; left: Json | undefined; right: Json | undefined }
export interface Comparison { differences: Difference[]; unused: Allowed[] }

// ---- Form ---------------------------------------------------------------------------------------------------------
// Beim Anbieter gleich: Text als Zeichenkette oder als ein Block, Werkzeuge in jeder Folge. Nach Namen abgelegt, verschiebt ein fehlendes
// Werkzeug die übrigen nicht. Ein doppelter Name ginge dabei verloren, dann bleibt die Liste.
const blocks = (text: Json | undefined): Json | undefined => (typeof text === 'string' ? [{ type: 'text', text }] : text);
const byName = (tools: JsonObject[]): Json => (new Set(tools.map((t) => t.name)).size === tools.length ? Object.fromEntries(tools.map((t) => [String(t.name), t])) : tools);
const aligned = (request: JsonObject): JsonObject => ({
  ...request, system: blocks(request.system),
  messages: Array.isArray(request.messages) ? request.messages.map((m) => ({ ...(m as JsonObject), content: blocks((m as JsonObject).content) })) : request.messages,
  tools: Array.isArray(request.tools) ? byName(request.tools as JsonObject[]) : request.tools,
});

// ---- Kennungen ----------------------------------------------------------------------------------------------------
// Kennung eines Laufs und Karte in einem Knopf. Andere 32 Hex-Zeichen sind Prüfsummen über Inhalt und bleiben stehen, ebenso fortlaufende
// Nummern der Datenbank: Beide Durchgänge beginnen mit denselben Daten.
const ID = /\b[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\b|(?<=\b[a-z_]+:)[0-9a-f]{32}\b/g;
const ID_FIELD = /\/(?:token|messageId|message_id|callback_query_id)$|^tables\/(?:core\.llm_usage\/\d+|agent\.hitl_cards\/\d+\/messages\/\d+)\/id$/;

type Rule = Allowed & { place: RegExp };
const compiled = (rule: Allowed): Rule => ({ ...rule, place: new RegExp(`^${rule.at.replace(/[.*]/g, (c) => (c === '*' ? '[^/]+' : '\\.'))}$`) });

// Ersetzt jede Kennung durch ihre Reihenfolge in dieser Spur: Zeigt ein Knopf auf die falsche Karte, passt sie nicht mehr. Ohne Nummer bleibt
// eine Kennung, die nur einmal vorkommt; ganz erlaubte Orte zählen nicht mit. Sonst verschöbe eine Nachricht zu viel alle Nummern danach.
// Gezählt wird nach dem Alphabet der Schlüssel: Beide Seiten schreiben sie in eigener Folge.
function numbered(trace: Trace, rules: readonly Rule[]): JsonObject {
  const whole = rules.filter((r) => !r.cut && r.only === undefined && !r.added);
  const count = new Map<string, number>();
  const order = new Map<string, number>();
  let id = (key: string): string => { count.set(key, (count.get(key) ?? 0) + 1); return key; };
  const walk = (value: Json | undefined, at: string): Json | undefined => {
    if (whole.some((r) => r.place.test(at))) return value;
    if (Array.isArray(value)) return value.map((v, i) => walk(v, `${at}/${i}`) ?? null);
    if (typeof value === 'object' && value) return Object.fromEntries(Object.keys(value).sort().map((k) => [k, walk(value[k], `${at}/${k}`)]));
    if ((typeof value === 'string' || typeof value === 'number') && ID_FIELD.test(at)) return id(String(value));
    return typeof value === 'string' ? value.replace(ID, (key) => id(key)) : value;
  };
  const all = (): JsonObject => Object.fromEntries(PARTS.map((part) => [part, walk((part === 'model' ? trace.model.map(aligned) : trace[part]) as unknown as Json, part)]));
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
    if (rule.added) return a === undefined;
    return rule.only === undefined || (a === undefined && b === rule.only) || (a === rule.only && b === undefined);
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

  const [a, b] = [numbered(left, rules), numbered(right, rules)];
  const differences = PARTS.flatMap((part) => walk(a[part], b[part], part));
  return { differences, unused: allowed.filter((_, i) => !used.has(rules[i]!)) };
}

// ---- Für die Aufrufer ---------------------------------------------------------------------------------------------
// Sortiert nach der ersten Zeit einer Zeile und bei Gleichstand nach ihrem Inhalt: Die Stelle in der Tabelle ändert sich mit jedem UPDATE.
const born = (row: JsonObject): number => Math.min(...Object.values(row).flatMap((v) => (typeof v === 'string' && /^\d{4}-\d\d-\d\dT/.test(v) ? [Date.parse(v)] : [])), Infinity);
// Dienste melden sich beim Start gleichzeitig an, ihre Folge bedeutet nichts: Sie stehen nach Namen.
export const ordered = (table: string, rows: JsonObject[]): JsonObject[] => rows.sort((x, y) => { if (table === 'core.services') return String(x.name) < String(y.name) ? -1 : 1; const [i, j] = [born(x), born(y)]; return i === j ? (JSON.stringify(x) < JSON.stringify(y) ? -1 : 1) : i - j; });

// Fasst gleiche Orte zusammen: Stellen in Listen, Werkzeuge und Felder eines Schemas. Fehlt ein Werkzeug oder Feld ganz, bleibt sein Name stehen.
export interface Place { at: string; count: number; first: Difference }
export const places = (differences: readonly Difference[]): Place[] =>
  Object.entries(Object.groupBy(differences, ({ at }) => at.replace(/\/(tools|properties)\/[^/]+(?=\/)/g, '/$1/*').replace(/\/\d+(?=\/|$)/g, '/*')))
    .map(([at, all]) => ({ at, count: all!.length, first: all![0]! }));
