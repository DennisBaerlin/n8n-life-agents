// Der Vergleicher an zwei echten Läufen: dasselbe Muster-Paket auf zwei Klonen der Datenbank, also mit wirklich verschiedenen Kennungen und
// Zeiten. Jeder Fehler und jeder erlaubte Unterschied wird danach in die zweite Spur eingebaut.
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { after, before, test } from 'node:test';
import type { Json, JsonObject, Queryable } from '../src/types.ts';
import { call, freshDb, household, kern, lastCard, mocks, OWNER, PARTNER, tap, until } from './helpers.ts';
import type { Mocks } from './helpers.ts';
import { startRecorder } from './recorder.ts';
import type { Recorder } from './recorder.ts';
import { compareTraces } from './twin_compare.ts';
import type { Comparison, Trace } from './twin_compare.ts';

const note = (title: string, tool = 'tool_note_self'): JsonObject => ({ match: `Notiz ${title}`, per_run: true, calls: [{ tool, args: { title, employer: 'Beispiel GmbH' } }], final: `Antwort zu ${title}.` });
// Sortiert nach der ersten Zeit einer Zeile und bei Gleichstand nach ihrem Inhalt: Die Stelle in der Tabelle ändert sich mit jedem UPDATE.
const born = (row: JsonObject): number => Math.min(...Object.values(row).flatMap((v) => (typeof v === 'string' && /^\d{4}-\d\d-\d\dT/.test(v) ? [Date.parse(v)] : [])), Infinity);
// Dienste melden sich beim Start gleichzeitig an, ihre Folge bedeutet nichts: Sie stehen nach Namen.
const ordered = (table: string, rows: JsonObject[]): JsonObject[] => rows.sort((x, y) => { if (table === 'core.services') return String(x.name) < String(y.name) ? -1 : 1; const [i, j] = [born(x), born(y)]; return i === j ? (JSON.stringify(x) < JSON.stringify(y) ? -1 : 1) : i - j; });
async function readTables(admin: Queryable): Promise<Trace['tables']> {
  const names = await admin.many<{ name: string }>(`SELECT format('%I.%I', schemaname, tablename) AS name FROM pg_tables WHERE schemaname NOT IN ('pg_catalog', 'information_schema') ORDER BY 1`);
  const rowsOf: Trace['tables'] = {};
  for (const { name } of names) {
    const rows = (await admin.many<{ row: JsonObject }>(`SELECT to_jsonb(t) AS row FROM ${name} t`)).map((r) => r.row);
    rowsOf[name] = ordered(name, rows);
  }
  return rowsOf;
}

let m: Mocks;
let model: Recorder;
let painter: Recorder;
let left: Trace;
let right: Trace;

// Eine Karte als Bild an den Owner, bestätigt; eine an die Partnerin, bestätigt, mit Info-Karte an den Owner, die offen bleibt; eine als Text an
// die Partnerin, abgelehnt. Das Muster-Paket ruft nichts nach außen.
async function record(): Promise<Trace> {
  const startedAt = new Date().toISOString();
  const { db, admin, drop } = await freshDb();
  try {
    await household(admin);
    model.calls.length = painter.calls.length = 0;
    const sent = m.tgCalls().length;
    const returned: Json[] = [];
    const k = await kern({ db, mocks: { ...m, modelUrl: model.url }, cardUrl: painter.url });
    try {
      for (const [chat, title, choice, picture] of [[OWNER, 'Erle', 'a', true], [PARTNER, 'Linde', 'a', true], [PARTNER, 'Birke', 'd', false]] as const) {
        await admin.many("UPDATE core.config SET value = $1 WHERE category = 'cards' AND key = 'confirm_picture'", [String(picture)]);
        const run_id = randomUUID();
        const asked = m.tgCalls().length;
        assert.equal((await call(k, 'POST', '/runs', { run_id, agent: 'demo_agent', task: `Notiz ${title}`, chat_id: String(chat) })).status, 202);
        const card = await until(() => lastCard(m.tgCalls().slice(asked), chat), `Karte zu ${title}`);
        await tap(k, chat, `hitl:${card.token}:${choice}`);
        const { body } = await call(k, 'POST', `/runs/${run_id}/collect?wait=25`);
        assert.equal(body.output, `Antwort zu ${title}.`);
        returned.push(body);
      }
    } finally { await k.stop({ waitMs: 5_000 }); }
    return structuredClone({ startedAt, model: model.calls.map((c) => c.body), telegram: m.tgCalls().slice(sent), pictures: painter.calls.map((c) => c.body), calls: [], tables: await readTables(admin), returned });
  } finally { await drop(); }
}

before(async () => {
  m = await mocks([note('Erle'), note('Linde', 'tool_note_info'), note('Birke')]);
  [model, painter] = [await startRecorder(m.modelUrl), await startRecorder()];
  left = await record();
  right = await record();
});
after(async () => { await Promise.all([m?.stop(), model?.stop(), painter?.stop()]); });

// Orte der ersten Unterschiede. Tausende (eine ganze Tabelle anders) sprengten beim Vergleichen den Speicher: Der Lauf endete ohne Grund.
const first = ({ differences }: Comparison): string[] => differences.slice(0, 20).map((d) => `${d.at}: ${JSON.stringify(d.left)} / ${JSON.stringify(d.right)}`);

// Ändert einen vorhandenen Ort der Spur; undefined entfernt ihn. Ein Ort, den es nicht gibt, wäre ein anderer Fehler als der genannte.
function edit(trace: Trace, at: string, change: (old: any) => Json | undefined): void {
  const path = at.split('/');
  const last = path.pop()!;
  const holder = path.reduce<any>((node, key) => node[key] ?? assert.fail(`${at} gibt es nicht`), trace);
  assert.ok(last in holder, `${at} gibt es nicht`);
  const value = change(holder[last]);
  if (value === undefined) delete holder[last]; else holder[last] = value;
}

test('Zwei echte Läufe sind gleich, obwohl jede Kennung und jede Zeit anders ist; ungenutzte Zeilen der Liste werden gemeldet', () => {
  const cards = (t: Trace) => t.tables['agent.hitl_cards']!;
  assert.deepEqual([cards(left).length, cards(right).length, left.pictures.length, left.model.length, left.returned.length], [4, 4, 3, 6, 3]);
  assert.ok(cards(left).every((c, i) => c.token !== cards(right)[i]!.token && c.created_at !== cards(right)[i]!.created_at));
  const result = compareTraces(left, right);
  assert.deepEqual(first(result), []);
  assert.deepEqual(result.unused.map((r) => r.at), ['model/*/system/*/text', 'model/*/cache_control', 'model/*/system/*/cache_control', 'model/*/tools/*/cache_control', 'returned/*/error']);
  assert.ok(compareTraces(left, right, []).differences.some((d) => d.at === 'tables/agent.hitl_cards/0/resume_url'), 'ohne die Liste ist derselbe Unterschied rot');
});

const TAG = '<<la-wf:agent.demo_agent>>\n';
const GATE = 'core_onboarding_required';
const system = (t: Trace, text: string, more: JsonObject = {}): void => { Object.assign(t.model[0]!, { system: [{ type: 'text', text, ...more }] }); };
const swap = (t: Trace, one: string, other: string): void => { edit(t, one, (x) => { let y: Json = null; edit(t, other, (old) => { y = old; return x; }); return y; }); };
// batch_id vergibt die Datenbank zufällig, und kein erlaubter Ort deckt sie ab. Im Muster-Lauf entsteht keine solche Zeile.
const batches = (t: Trace, of: number[]): void => { const ids = [randomUUID(), randomUUID()]; edit(t, 'tables/agent.chat_prompts', () => of.map((i) => ({ batch_id: ids[i]! }))); };
const later = (text: string, minutes: number): string => text.replace(/\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?(?:Z|[+-]\d\d:\d\d)/g, (time) => new Date(Date.parse(time) + minutes * 60_000).toISOString());
// Eingebaut in die zweite Spur (r) oder in beide; want = Orte, die dann rot sind; leer = erlaubt.
const CHANGES: [title: string, change: (r: Trace, l: Trace) => void, want: string[]][] = [
  ['falsche Zeile der Text-Karte', (r) => { edit(r, 'telegram/7/body/text', (v) => v.replace('Firma: Beispiel', 'Firma: Muster')); }, ['telegram/7/body/text']],
  ['falsche Zeile der Bild-Karte', (r) => { edit(r, 'pictures/0/data/sections/0/fields/1/value', () => 'Muster GmbH'); }, ['pictures/0/data/sections/0/fields/1/value']],
  ['fehlender Parameter', (r) => { edit(r, 'model/3/messages/1/content/1/input/employer', () => undefined); }, ['model/3/messages/1/content/1/input/employer']],
  ['zweite Nachricht', (r) => { edit(r, 'telegram', (v) => v.toSpliced(3, 0, { method: 'sendMessage', body: { chat_id: String(OWNER), text: 'Antwort zu Erle.' }, messageId: 999_999 })); }, ['telegram/3']],
  ['Knopf der zweiten Karte zeigt auf die erste', (r) => { edit(r, 'telegram/7/body/reply_markup/inline_keyboard/0/0/callback_data', () => `hitl:${String(r.tables['agent.hitl_cards']![0]!.token)}:a`); },
    ['telegram/7/body/reply_markup/inline_keyboard/0/0/callback_data']],
  // Auch die richtige Nachricht fällt auf: Sie wird nirgends mehr bearbeitet.
  ['falsche Nachricht bearbeitet', (r) => { edit(r, 'telegram/9/body/message_id', () => r.telegram[0]!.messageId); }, ['telegram/7/messageId', 'telegram/9/body/message_id']],
  // Die Info-Karte kommt so schon in der Bearbeitung vor, also vor der Kennung in ihrem Knopf: Auch diese zwei tauschen ihre Nummern.
  ['Info-Karte und bearbeitete Karte vertauscht', (r) => { swap(r, 'telegram/5/body/message_id', 'tables/agent.hitl_cards/2/messages/0/id'); },
    ['telegram/5/body/message_id', 'telegram/6/body/reply_markup/inline_keyboard/0/0/callback_data', 'telegram/6/messageId', 'tables/agent.hitl_cards/2/token', 'tables/agent.hitl_cards/2/messages/0/id']],
  ['Zeilen mit eigener Kennung je Stapel', (r, l) => { batches(l, [0, 0, 1]); batches(r, [0, 0, 1]); }, []],
  ['Zeile im falschen Stapel', (r, l) => { batches(l, [0, 0, 1]); batches(r, [0, 0, 0]); }, ['tables/agent.chat_prompts/2/batch_id']],
  ['Aufruf nach außen zu viel', (r) => { edit(r, 'calls', () => [{ method: 'GET', path: '/stellen' }]); }, ['calls/0']],
  ['Zeile nicht gespeichert', (r) => { edit(r, 'tables/career.job_matches', (v) => v.slice(0, 1)); }, ['tables/career.job_matches/1']],
  ['ganzer Durchgang zwei Stunden später', (r) => { Object.assign(r, JSON.parse(later(JSON.stringify(r), 120))); }, []],
  ['Karte gilt 16 statt 10 Minuten', (r) => { edit(r, 'tables/agent.hitl_cards/0/expires_at', (v) => later(v, 6)); }, ['tables/agent.hitl_cards/0/expires_at']],
  ['Zeitpunkt fehlt', (r) => { edit(r, 'tables/agent.hitl_cards/0/decided_at', () => null); }, ['tables/agent.hitl_cards/0/decided_at']],

  ['Kennung des Laufs', (r) => { for (const t of ['hitl_cards', 'hitl_pending']) edit(r, `tables/agent.${t}/0/execution_id`, () => '4711'); }, []],
  ['Kennung des Laufs an anderer Stelle', (r) => { edit(r, 'tables/agent.hitl_cards/0/caption', () => '4711'); }, ['tables/agent.hitl_cards/0/caption']],
  ['Zustand der Läufe', (r) => { edit(r, 'tables/agent.runs', () => []); edit(r, 'tables/agent.run_steps', () => []); }, []],
  ['Kennzeile', (r, l) => { system(l, 'Regeln'); system(r, `${TAG}Regeln`); }, []],
  ['Kennzeile vor anderem Text', (r, l) => { system(l, 'Regeln'); system(r, `${TAG}Regel`); }, ['model/0/system/0/text']],
  ['Kennzeile an anderer Stelle', (r) => { edit(r, 'model/0/messages/0/content', (v) => TAG + v); }, ['model/0/messages/0/content']],
  ['Cache-Marken', (r, l) => { system(l, 'Regeln', { cache_control: { type: 'ephemeral' } }); system(r, 'Regeln'); for (const at of ['cache_control', 'tools/4/cache_control']) edit(r, `model/0/${at}`, () => undefined); }, []],
  ['Cache-Marke an anderer Stelle', (r) => { edit(r, 'model/0/tool_choice', (v) => ({ ...v, cache_control: { type: 'ephemeral' } })); }, ['model/0/tool_choice/cache_control']],
  ['Code des Tors fehlt', (r, l) => { edit(l, 'returned/0/error', () => undefined); edit(r, 'returned/0/error', () => GATE); }, []],
  ['anderer Code fehlt', (r, l) => { edit(l, 'returned/0/error', () => undefined); edit(r, 'returned/0/error', () => 'model_failed'); }, ['returned/0/error']],
  ['Code des Tors statt eines anderen', (r, l) => { edit(l, 'returned/0/error', () => 'model_failed'); edit(r, 'returned/0/error', () => GATE); }, ['returned/0/error']],
];

test('Dienste, die sich gleichzeitig anmelden, sind in jeder Reihenfolge gleich', () => {
  const swapped = structuredClone(left);
  const services = swapped.tables['core.services']!;
  assert.ok(services.length > 1);
  const start = Date.parse(swapped.startedAt);
  services.reverse().forEach((s, i) => { s.updated_at = new Date(start + 100 + i).toISOString(); });
  swapped.tables['core.services'] = ordered('core.services', services);
  assert.deepEqual(first(compareTraces(left, swapped)), []);
});

test('Jeder eingebaute Fehler ist genau an seinem Ort rot; ein erlaubter Unterschied ist grün, derselbe an anderer Stelle rot', () => {
  const never = new Set(compareTraces(left, right).unused);
  for (const [title, change, want] of CHANGES) {
    const [l, r] = [structuredClone(left), structuredClone(right)];
    change(r, l);
    const result = compareTraces(l, r);
    assert.deepEqual(result.differences.slice(0, 20).map((d) => d.at), want, title);
    for (const rule of never) if (!result.unused.includes(rule)) never.delete(rule);
  }
  assert.deepEqual([...never].map((r) => r.at), [], 'jede Zeile der Liste hat hier einen Fall');
});
