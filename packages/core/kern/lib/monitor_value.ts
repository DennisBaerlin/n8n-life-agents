// Gemeinsames der Wächter: Wert aus dem Netz beschaffen und den Test vor der Karte zeigen. Werkzeuge und Zeitplan rufen dasselbe, damit der
// Test prüft, was später läuft. Zwilling von scripts/build/lib/monitor_helpers.ps1.
import { KernError } from '../../../../provisioning/kern/src/types.ts';
import type { CardLine, CardValue, CronContext, Json, JsonObject, ModelReply, ReadContext, ToolRefusal } from '../../../../provisioning/kern/src/types.ts';
import { answerText, lostSearch, stripFences } from './model_answer.ts';
import { packageKnowledge } from './manifests.ts';

const SYSTEM = 'You retrieve exactly ONE metric value via web search. Respond with ONLY a single JSON object, no prose, no markdown fences: {"ok": true|false, "value": number|null, "unit": "unit exactly as requested in the query", "as_of": "date the value refers to (YYYY-MM-DD)", "source_url": "best source url", "reason": "only when ok=false"}. Rules: (1) Find the primary source first (central bank, agency, exchange, issuer itself, statute, official calendar) and read value and date from its page content, not from a snippet. If sources conflict, the primary one wins. If the page shows no date, set ok=false and say so in reason instead of inventing one. (2) as_of contains ONLY a date in the form YYYY-MM-DD, nothing else: the date the value refers to in the source, not today; for a time series read the newest row; if the source gives only a month, use the best day-level date it states (publication or announcement date); put every caveat into reason. as_of is never after today. (3) The value must be the one in force or observed as of today. A decision that is announced but takes effect after today is not the current value: report the value still in force, as_of = the date it took effect. (4) Prices: use the newest dated value you can read (a quote that shows its own timestamp, or the latest dated close), never an older close when a newer dated value is available; market values must be at most about a week old. (5) Never guess or compute. If no current value can be read from a source, or the instrument or series is discontinued, or the date is not yet published, set ok=false with a concrete reason. Check year and scope (tax year vs filing year, single vs joint, announced vs effective date). value is a plain number with dot decimal, no thousands separators, no units inside value.';
const TIMEOUT_MS = 120_000;

export type Observation = { ok: true; value: number; unit: string; as_of: string; source_url: string } | { ok: false; reason: string };
const failed = (reason: string): Observation => ({ ok: false, reason: reason.slice(0, 300) });

// Die Antwort darf Text um das JSON tragen: Es gilt der erste ausgeglichene Block.
function readValue(reply: ModelReply): Observation {
  const lost = lostSearch(reply);
  if (lost) return failed(lost);
  const answer = answerText(reply);
  if (!answer.ok) return failed(answer.error);
  const text = stripFences(answer.text);
  const start = text.indexOf('{');
  if (start < 0) return failed('no JSON object in model output');
  let depth = 0;
  let end = start;
  do {
    if (text[end] === '{') depth++;
    else if (text[end] === '}') depth--;
    end++;
  } while (depth > 0 && end < text.length);
  if (depth > 0) return failed('unbalanced JSON in model output');
  let o: JsonObject;
  try { o = JSON.parse(text.slice(start, end)) as JsonObject; } catch { return failed('unparseable model output'); }
  if (o.ok !== true) return failed(String(o.reason || 'model reported cannot_determine'));
  if (typeof o.value !== 'number' || !Number.isFinite(o.value)) return failed('value is not a finite number');
  return { ok: true, value: o.value, unit: String(o.unit || ''), as_of: String(o.as_of || ''), source_url: String(o.source_url || '') };
}

// prompt = gespeicherter Auftrag, wörtlich. Ein Ausfall des Modells ist ein Ergebnis; nur ein abgebrochener Lauf wirft.
export async function webValue(ctx: Pick<CronContext, 'runId' | 'db' | 'model' | 'log' | 'signal'>, o: { usageName: string; model: string; prompt: string }): Promise<Observation> {
  const day = await ctx.db.as('host').one<{ today: string }>('SELECT core.fn_today()::text AS today');
  const slow = AbortSignal.timeout(TIMEOUT_MS);
  try {
    return readValue(await ctx.model.create({
      usageName: o.usageName, model: o.model, system: SYSTEM, messages: [{ role: 'user', content: `Today is ${day!.today}. ${o.prompt}` }],
      maxTokens: 16_000, effort: 'medium', noThinking: true, webSearch: { maxUses: 3 }, signal: AbortSignal.any([ctx.signal, slow]),
    }));
  } catch (err) {
    if (ctx.signal.aborted || !(slow.aborted || err instanceof KernError)) throw err;
    if (err instanceof KernError) return failed(err.code);
    // Der Modell-Zugang hält jeden Abbruch für gewollt und vermerkt keinen Fehler.
    ctx.log('model_error', { run_id: ctx.runId, wf: o.usageName, model: o.model, code: 'timeout' });
    return failed('timeout');
  }
}

// ---- Eingaben der Werkzeuge ---------------------------------------------------------------------------------------
export const DOMAINS = [...packageKnowledge().advisorDomains, 'general'].join(' | ');

// Läufe der Test-Chats bekommen einen eigenen Bereich, den core.fn_clear_e2e_data räumt.
export const triggerDomain = (ctx: ReadContext, domain: string): string => (ctx.chatId.startsWith('test_e2e') ? '__e2e_monitor__' : domain);

// Kaputtes JSON geht als dieser Text an die fn, die es mit ihrem eigenen Satz ablehnt.
export function methodParams(text: string | undefined): Json {
  try { return text ? JSON.parse(text) as Json : null; } catch { return '__invalid_json__'; }
}

export interface Resolved { hit_count: number; candidates: string }
export function notFound(r: Resolved): ToolRefusal | null {
  if (r.hit_count === 1) return null;
  return { ok: false, error: r.hit_count === 0 ? 'No trigger with this label in this domain. List existing triggers via postgres_select on agent.monitor_triggers and ask the user.'
    : `Label is ambiguous across domains - specify the domain. Candidates: ${r.candidates}` };
}

// ---- Test vor der Karte -------------------------------------------------------------------------------------------
// Zeile zu einem r = agent.fn_monitor_probe(…); value als Text, damit die Karte die Stellen des Wertes behält.
export const PROBE_COLUMNS = "r->>'value' AS value, r->>'unit' AS unit, r->>'as_of' AS as_of, r->>'source_url' AS source, r->'display' AS display";
export interface Probe { value: string | null; unit: string | null; as_of: string | null; source: string | null; display: Json }

export const withUnit = (unit: string | null | undefined): string => (unit ? ` ${unit}` : '');
export const comparator = (op: string | null | undefined): CardValue => ({ kind: 'enum', enum: 'core.enum.comparator', value: op === 'lte' ? 'lte' : 'gte' });
export const cut = (text: string): string => (text.length > 200 ? `${text.slice(0, 200)}…` : text);

export function probeLine(label: string, p: Probe): CardLine {
  if (p.value === null) return { label, kind: 'text', value: '' };
  if (!p.source) return { label, kind: 'text', value: p.value + withUnit(p.unit) };
  return { label, kind: 'tpl', value: p.as_of ? 'core.tpl.monitor_probe_source_asof' : 'core.tpl.monitor_probe_source',
    params: { value: p.value, unit: withUnit(p.unit), source: p.source, asof: p.as_of ?? '' } };
}
export const rangeLine = (min: string | undefined, max: string | undefined): CardLine =>
  ({ label: 'core.label.plausible', kind: 'tpl', value: 'core.tpl.range', params: { min: min ?? '-', max: max ?? '-' } });
