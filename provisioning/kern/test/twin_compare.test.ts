// Der Vergleicher an zwei echten Läufen: dasselbe Muster-Paket auf zwei Klonen der Datenbank, also mit wirklich verschiedenen Kennungen und
// Zeiten. Jeder Fehler und jeder erlaubte Unterschied wird danach in die zweite Spur eingebaut.
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { after, before, test } from 'node:test';
import { isDeepStrictEqual } from 'node:util';
import type { Json, JsonObject, Queryable } from '../src/types.ts';
import { call, freshDb, household, kern, lastCard, mocks, OWNER, PARTNER, tap, until } from './helpers.ts';
import type { Mocks } from './helpers.ts';
import { startRecorder } from './recorder.ts';
import type { Recorder } from './recorder.ts';
import { ALLOWED, compareTraces, ordered, places } from './twin_compare.ts';
import type { Comparison, Trace } from './twin_compare.ts';

const note = (title: string, tool = 'tool_note_self'): JsonObject => ({ match: `Notiz ${title}`, per_run: true, calls: [{ tool, args: { title, employer: 'Beispiel GmbH' } }], final: `Antwort zu ${title}.` });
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
    return structuredClone({ startedAt, side: 'kern' as const, model: model.calls.map((c) => c.body), telegram: m.tgCalls().slice(sent), pictures: painter.calls.map((c) => c.body), calls: [], tables: await readTables(admin), returned });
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
  // Genutzt sind nur die Kennungen, die jeder Lauf mit einer Karte verschieden vergibt.
  assert.deepEqual(ALLOWED.filter((r) => !result.unused.includes(r)).map((r) => r.at), [
    'tables/agent.hitl_cards/*/execution_id', 'tables/agent.hitl_pending/*/execution_id', 'tables/agent.hitl_cards/*/resume_url', 'tables/agent.runs', 'tables/agent.run_steps']);
  assert.ok(compareTraces(left, right, []).differences.some((d) => d.at === 'tables/agent.hitl_cards/0/resume_url'), 'ohne die Liste ist derselbe Unterschied rot');
});

const GATE = 'core_onboarding_required';
const system = (t: Trace, text: string, more: JsonObject = {}): void => { Object.assign(t.model[0]!, { system: [{ type: 'text', text, ...more }] }); };
const swap = (t: Trace, one: string, other: string): void => { edit(t, one, (x) => { let y: Json = null; edit(t, other, (old) => { y = old; return x; }); return y; }); };
// batch_id vergibt die Datenbank zufällig, und kein erlaubter Ort deckt sie ab. Im Muster-Lauf entsteht keine solche Zeile.
const batches = (t: Trace, of: number[]): void => { const ids = [randomUUID(), randomUUID()]; edit(t, 'tables/agent.chat_prompts', () => of.map((i) => ({ batch_id: ids[i]! }))); };
// Ein Werkzeug, das nur eine der Spuren anbietet.
const offer = (t: Trace, name: string, description = 'x'): void => { edit(t, 'model/0/tools', (v) => [...v, { name, description }]); };
const NEW = 'tool_set_onboarding_section';
const backwards = (v: Json): Json => (Array.isArray(v) ? v.map(backwards) : typeof v === 'object' && v ? Object.fromEntries(Object.entries(v).toReversed().map(([k, x]) => [k, backwards(x!)])) : v);
// Je Seite dieselbe Stelle, in ihrer eigenen Schreibweise.
const N8N = (l: Trace): Trace => Object.assign(l, { side: 'n8n' });
const said = (t: Trace, text: string, parse_mode?: string, method = 'sendMessage'): void => { t.telegram.push({ method, body: { chat_id: '1', text, parse_mode } }); };
const remembered = (t: Trace, message: JsonObject): void => { t.tables['agent.zz_chat_memory'] = [{ id: 1, message }]; };
const talk = (t: Trace, said: JsonObject[]): void => { t.tables['agent.zz_chat_memory'] = said.map((message, i) => ({ id: i + 1, message })); };
const ASKED = { type: 'human', content: 'Und jetzt?' };
const WORDLESS = { type: 'ai', content: '', tool_calls: [], invalid_tool_calls: [], additional_kwargs: {}, response_metadata: {} };
const CALL = { id: 'toolu_1', name: 'tool_a', args: { title: 'Erle' } };
const inCalls = (args: JsonObject = CALL.args): JsonObject => ({ type: 'ai', content: [], tool_calls: [{ ...CALL, args, type: 'tool_call' }] });
const inBlocks = (...tool_calls: Json[]): JsonObject => ({ type: 'ai', content: [{ type: 'tool_use', id: CALL.id, name: CALL.name, input: CALL.args }], tool_calls });
// Zwei gleichzeitig entstandene Zeilen und zwei Verweise auf eine davon.
function numbers(t: Trace, ids: [number, number], ref: number): void {
  const created_at = new Date(Date.parse(t.startedAt) + 1_000).toISOString();
  t.tables['demo.zz_notes'] = ordered('demo.zz_notes', ids.map((id, i) => ({ id, title: `Notiz ${i}`, created_at })));
  t.tables['demo.zz_marks'] = [{ zz_note_id: ref }];
  t.returned.push({ zz_note_id: ref });
}
const code = (): string => randomUUID().replaceAll('-', '');
function invited(t: Trace, stored = code(), linked = stored): void {
  t.tables['agent.pairing_state'] = [{ id: 1, challenge: stored }];
  t.returned.push({ deep_link: `https://t.me/muster_bot?start=${linked}` });
}
const RESULT = 'model/1/messages/2/content/0/content';
const SCHEMA = 'model/0/tools/tool_note_self/input_schema';
const schema = (t: Trace, change: (s: any) => void): void => { edit(t, 'model/0/tools', (v) => { change(v.find((x: any) => x.name === 'tool_note_self').input_schema); return v; }); };
const PANEL = (roles: string, rest = 'Pass personas as a JSON array string.'): string => `Pick personas with complementary viewpoints (e.g. ${roles}). ${rest}`;
const later = (text: string, minutes: number): string => text.replace(/\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?(?:Z|[+-]\d\d:\d\d)/g, (time) => new Date(Date.parse(time) + minutes * 60_000).toISOString());
const answers = (t: Trace, content: string): void => { edit(t, RESULT, () => content); remembered(t, { type: 'tool', content }); };
const MEMORY = 'tables/agent.zz_chat_memory/0/message/content';
const UNKNOWN = 'No context document with this name is available for this user. Use a name from the manifest.';
// Beide Spuren führen die Tabelle, nur t hat eine Notiz.
const alarm = (t: Trace, other: Trace, code: string): void => {
  other.tables['agent.morning_notes'] = [];
  t.tables['agent.morning_notes'] = [{ id: 1, grp: 'error', details: [{ value: 'core.note.error_detail', params: { workflow: 'agent.demo_agent', step: 'model', error: `${code} (${randomUUID()})`, time: '10:00' } }] }];
};
const priced = (t: Trace, price: number): void => { answers(t, JSON.stringify({ ok: true, price_status: { price } })); t.tables['finance.market_prices'] = [{ symbol: 'X', price }]; };
const refused = (t: Trace, change: JsonObject): void => { edit(t, 'returned/0', ({ ok: _, ...rest }) => ({ ...rest, ...change })); };
// Eingebaut in die zweite Spur (r) oder in beide; want = Orte, die dann rot sind; leer = erlaubt.
const CHANGES: [title: string, change: (r: Trace, l: Trace) => void, want: string[]][] = [
  ['Code der Einladung', (r, l) => { invited(l); invited(r); }, []],
  ['Link mit einem anderen Code als dem gespeicherten', (r, l) => { invited(l); invited(r, code(), code()); }, ['tables/agent.pairing_state/0/challenge', 'returned/3/deep_link']],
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
    ['telegram/5/body/message_id', 'telegram/6/body/reply_markup/inline_keyboard/0/0/callback_data', 'telegram/6/messageId', 'tables/agent.hitl_cards/2/messages/0/id', 'tables/agent.hitl_cards/2/token']],
  ['Zeilen mit eigener Kennung je Stapel', (r, l) => { batches(l, [0, 0, 1]); batches(r, [0, 0, 1]); }, []],
  ['Zeile im falschen Stapel', (r, l) => { batches(l, [0, 0, 1]); batches(r, [0, 0, 0]); }, ['tables/agent.chat_prompts/2/batch_id']],
  ['Aufruf nach außen zu viel', (r) => { edit(r, 'calls', () => [{ method: 'GET', path: '/stellen' }]); }, ['calls/0']],
  ['Zeile nicht gespeichert', (r) => { edit(r, 'tables/career.job_matches', (v) => v.slice(0, 1)); },
    // Auch jeder Verweis auf sie fällt auf.
    ['model/3', 'model/4', 'model/5'].map((at) => `${at}/messages/2/content/0/content/job_match_id`).concat('tables/agent.demo_agent_chat_memory/6/message/content/job_match_id', 'tables/career.job_matches/1')],
  ['ganzer Durchgang zwei Stunden später', (r) => { Object.assign(r, JSON.parse(later(JSON.stringify(r), 120))); }, []],
  ['Karte gilt 16 statt 10 Minuten', (r) => { edit(r, 'tables/agent.hitl_cards/0/expires_at', (v) => later(v, 6)); }, ['tables/agent.hitl_cards/0/expires_at']],
  ['Zeitpunkt fehlt', (r) => { edit(r, 'tables/agent.hitl_cards/0/decided_at', () => null); }, ['tables/agent.hitl_cards/0/decided_at']],

  ['Kennung des Laufs', (r) => { for (const t of ['hitl_cards', 'hitl_pending']) edit(r, `tables/agent.${t}/0/execution_id`, () => '4711'); }, []],
  ['Nummer eines Tipps im Eingang', (r, l) => { for (const [t, n] of [[l, 1], [r, 2]] as const) t.tables['agent.ingress_buffer'] = [{ update_id: n, exec_id: String(n), claimed_by: n, chat_id: 900501, kind: 'solo' }]; }, []],
  ['Tipp im Eingang aus anderem Chat', (r, l) => { for (const [t, n] of [[l, 1], [r, 2]] as const) t.tables['agent.ingress_buffer'] = [{ update_id: n, chat_id: n }]; }, ['tables/agent.ingress_buffer/0/chat_id']],
  ['Kennung des Laufs an anderer Stelle', (r) => { edit(r, 'tables/agent.hitl_cards/0/caption', () => '4711'); }, ['tables/agent.hitl_cards/0/caption']],
  ['Zustand der Läufe', (r) => { edit(r, 'tables/agent.runs', () => []); edit(r, 'tables/agent.run_steps', () => []); }, []],
  ['Kennzeile', (r, l) => { system(l, 'Regeln'); system(r, '<<la-wf:agent.demo_agent>>\nRegeln'); }, ['model/0/system/0/text']],
  ['Cache-Marke am letzten Werkzeug', (r) => { edit(r, 'model/0/tools/4/cache_control', () => undefined); }, []],
  ['Cache-Marke der Anfrage', (r) => { edit(r, 'model/0/cache_control', () => undefined); }, ['model/0/cache_control']],
  ['Cache-Marke an anderer Stelle', (r) => { edit(r, 'model/0/tool_choice', (v) => ({ ...v, cache_control: { type: 'ephemeral' } })); }, ['model/0/tool_choice/cache_control']],
  ['Code des Tors fehlt', (r, l) => { edit(l, 'returned/0/error', () => undefined); edit(r, 'returned/0/error', () => GATE); }, []],
  ['anderer Code fehlt', (r, l) => { edit(l, 'returned/0/error', () => undefined); edit(r, 'returned/0/error', () => 'model_failed'); }, ['returned/0/error']],
  ['Code des Tors statt eines anderen', (r, l) => { edit(l, 'returned/0/error', () => 'model_failed'); edit(r, 'returned/0/error', () => GATE); }, ['returned/0/error']],

  ['Text als Zeichenkette statt als ein Block', (r, l) => { system(l, 'Regeln'); edit(r, 'model/0/system', () => 'Regeln'); edit(r, 'model/0/messages/0/content', (text) => [{ type: 'text', text }]); }, []],
  ['anderer Text in anderer Form', (r, l) => { system(l, 'Regeln'); edit(r, 'model/0/system', () => 'Regel'); edit(r, 'model/0/messages/0/content', (text) => [{ type: 'text', text: `${text}!` }]); },
    ['model/0/messages/0/content/0/text', 'model/0/system/0/text']],
  ['derselbe Text in zwei Blöcken', (r) => { edit(r, 'model/0/messages/0/content', (v) => [v.slice(0, 3), v.slice(3)].map((text) => ({ type: 'text', text }))); }, ['model/0/messages/0/content/0/text', 'model/0/messages/0/content/1']],
  ['Schlüssel in anderer Folge', (r) => { Object.assign(r, backwards(r as unknown as Json)); }, []],
  ['Werkzeuge in anderer Folge', (r) => { edit(r, 'model/0/tools', (v) => v.toReversed()); }, []],
  ['Werkzeuge in anderer Folge, eines mit anderem Schema und ohne ein Pflichtfeld', (r) => {
    edit(r, 'model/0/tools', (v) => v.toReversed().map((t: any) => (t.name === 'tool_note_self' ? { ...t, input_schema: { ...t.input_schema, additionalProperties: true, required: [] } } : t)));
  }, ['model/0/tools/tool_note_self/input_schema/additionalProperties', 'model/0/tools/tool_note_self/input_schema/required/0']],
  ['Werkzeug doppelt', (r) => { edit(r, 'model/0/tools', (v) => [...v, v[0]]); }, ['model/0/tools']],
  ['erlaubtes Werkzeug nur rechts', (r) => { offer(r, NEW); }, []],
  ['anderes Werkzeug nur rechts', (r) => { offer(r, 'tool_set_onboarding'); }, ['model/0/tools/tool_set_onboarding']],
  ['erlaubtes Werkzeug nur links', (_r, l) => { offer(l, NEW); }, [`model/0/tools/${NEW}`]],
  ['erlaubtes Werkzeug auf beiden Seiten verschieden', (r, l) => { offer(l, NEW); offer(r, NEW, 'y'); }, [`model/0/tools/${NEW}/description`]],

  ['Schema mit $schema, ohne leeres required, mit leerer Vorgabe', (r, l) => { schema(l, (s) => { s.$schema = 'x'; s.properties.employer.default = ''; delete s.required; }); schema(r, (s) => { s.required = []; }); }, []],
  ['Pflichtfeld fehlt links', (_r, l) => { schema(l, (s) => { delete s.required; }); }, [`${SCHEMA}/required/0`]],
  ['andere Vorgabe', (_r, l) => { schema(l, (s) => { s.properties.employer.default = 'x'; }); }, [`${SCHEMA}/properties/employer/default`]],
  ['leere Vorgabe an einem Pflichtfeld', (_r, l) => { schema(l, (s) => { s.properties.title.default = ''; }); }, [`${SCHEMA}/properties/title/default`]],

  ['Ergebnis als Liste mit einem Objekt', (_r, l) => { edit(l, RESULT, (v) => JSON.stringify([JSON.parse(v)], null, 1)); }, []],
  ['Ergebnis mit anderem Wert', (_r, l) => { edit(l, RESULT, (v) => JSON.stringify([{ ...JSON.parse(v), ok: 'x' }])); }, [`${RESULT}/ok`]],
  ['Ergebnis als Liste mit zwei Objekten', (_r, l) => { edit(l, RESULT, (v) => JSON.stringify([JSON.parse(v), {}])); }, [RESULT]],
  ['Ergebnis doppelt verpackt', (_r, l) => { edit(l, RESULT, (v) => JSON.stringify(v)); }, [RESULT]],

  ['Vorschlag mit und ohne leere Angaben', (r, l) => { answers(l, '[{"ok":false,"proposal":"{\\"title\\":\\"Erle\\",\\"url\\":\\"\\"}"}]'); answers(r, '{"ok":false,"proposal":"{\\"title\\":\\"Erle\\"}"}'); }, []],
  ['Vorschlag mit anderer Angabe', (r, l) => { answers(l, '{"proposal":"{\\"title\\":\\"Erle\\"}"}'); answers(r, '{"proposal":"{\\"title\\":\\"Linde\\"}"}'); }, [`${RESULT}/proposal/title`, `${MEMORY}/proposal/title`]],
  ['nichts gefunden: leerer Text und leere Liste', (r, l) => { answers(l, '""'); answers(r, '[]'); }, []],
  ['nichts gefunden, der Kern aber schon', (r, l) => { answers(l, '""'); answers(r, '[{"n":1},{"n":2}]'); }, [RESULT, MEMORY]],
  ['nichts gefunden nur im Kern', (r, l) => { answers(l, '[{"n":1},{"n":2}]'); answers(r, '[]'); }, [`${RESULT}/0`, `${RESULT}/1`, `${MEMORY}/0`, `${MEMORY}/1`]],
  ['unbekanntes Dokument: n8n schweigt', (r, l) => { answers(l, '""'); answers(r, JSON.stringify({ ok: false, error: UNKNOWN })); }, []],
  ['anderer Fehler, n8n schweigt', (r, l) => { answers(l, '""'); answers(r, '{"ok":false,"error":"tool_failed"}'); }, [RESULT, MEMORY]],
  ['Zahl der Personen null statt weggelassen', (r, l) => { answers(l, '{"ok":true,"persons_count":null}'); answers(r, '{"ok":true}'); }, []],
  ['Zieldatum als Zeitpunkt und als Tag', (r, l) => { answers(l, '{"ok":true,"target_date":"\\"2031-03-15T00:00:00.000Z\\""}'); answers(r, '{"ok":true,"target_date":"2031-03-15"}'); }, []],
  ['anderes Zieldatum', (r, l) => { answers(l, '{"ok":true,"target_date":"\\"2031-03-15T00:00:00.000Z\\""}'); answers(r, '{"ok":true,"target_date":"2031-03-14"}'); }, [`${RESULT}/target_date`, `${MEMORY}/target_date`]],
  ['Nummer einer angelegten Zeile', (r, l) => { answers(l, '{"ok":true,"created":[{"type":"holding","id":4}]}'); answers(r, '{"ok":true,"created":[{"type":"holding","id":6}]}'); }, []],
  ['andere Art einer angelegten Zeile', (r, l) => { answers(l, '{"ok":true,"created":[{"type":"holding","id":4}]}'); answers(r, '{"ok":true,"created":[{"type":"account","id":4}]}'); }, [`${RESULT}/created/0/type`, `${MEMORY}/created/0/type`]],
  ['Zahl der Personen fehlt', (r, l) => { answers(l, '{"ok":true,"persons_count":2}'); answers(r, '{"ok":true}'); }, [`${RESULT}/persons_count`, `${MEMORY}/persons_count`]],

  ['Bild-Karte mit anderem Dateinamen', (r, l) => { for (const [t, doc_name] of [[l, 'liste.png'], [r, 'card.png']] as const) edit(t, 'telegram/0/body', (v) => ({ ...v, doc_name })); }, []],
  ['mit Ton gesendet, einmal ausdrücklich', (_r, l) => { edit(l, 'telegram/0/body', (v) => ({ ...v, disable_notification: 'false' })); }, []],
  ['mit Ton gesendet, als Wahrheitswert', (_r, l) => { edit(l, 'telegram/0/body', (v) => ({ ...v, disable_notification: false })); }, []],
  ['ohne Ton nur links', (_r, l) => { edit(l, 'telegram/0/body', (v) => ({ ...v, disable_notification: 'true' })); }, ['telegram/0/body/disable_notification']],
  ['anderer Dateiname', (r, l) => { for (const [t, doc_name] of [[l, 'plan.pdf'], [r, 'card.png']] as const) edit(t, 'telegram/0/body', (v) => ({ ...v, doc_name })); }, ['telegram/0/body/doc_name']],
  ['Anbieter lehnt ab: Überschrift, Code und Alarm', (r, l) => { refused(l, { error: 'Bad request - please check your parameters' }); refused(r, { ok: false, error: 'other' }); alarm(r, l, 'other'); }, []],
  ['Störungs-Notiz mit anderem Code', (r, l) => { alarm(r, l, 'db_23514'); }, ['tables/agent.morning_notes/0']],
  ['Störungs-Notiz nur in n8n', (r, l) => { alarm(l, r, 'other'); }, ['tables/agent.morning_notes/0']],
  ['Börsenkurs bewegt', (r, l) => { priced(l, 171.26); priced(r, 171.2); }, []],
  ['Börsenkurs weit daneben', (r, l) => { priced(l, 171.26); priced(r, 17.12); }, [`${RESULT}/price_status/price`, `${MEMORY}/price_status/price`, 'tables/finance.market_prices/0/price']],
  ['anderer Fehler des Anbieters', (r, l) => { refused(l, { error: 'Bad request - please check your parameters' }); refused(r, { ok: false, error: 'overloaded' }); }, ['returned/0/error']],
  ['gescheitert nur im Kern', (r) => { refused(r, { ok: false, error: 'other' }); }, ['returned/0/error', 'returned/0/ok']],

  ['Gedächtnis: Aufruf als Block', (r, l) => { remembered(l, inBlocks()); remembered(r, inCalls()); }, []],
  ['Gedächtnis: Aufruf in beiden Formen zugleich', (r, l) => { remembered(l, inBlocks({ ...CALL, type: 'tool_call' })); remembered(r, inCalls()); }, []],
  ['Gedächtnis: anderer Aufruf', (r, l) => { remembered(l, inBlocks()); remembered(r, inCalls({ title: 'Linde' })); }, ['tables/agent.zz_chat_memory/0/message/tool_calls/0/args/title']],
  ['Gedächtnis: beide Formen widersprechen sich', (r, l) => { remembered(l, inBlocks({ ...CALL, args: {}, type: 'tool_call' })); remembered(r, inCalls({})); }, ['tables/agent.zz_chat_memory/0/message/tool_calls/1']],
  ['Gedächtnis: Aufruf fehlt', (r, l) => { remembered(l, inBlocks()); remembered(r, { type: 'ai', content: [], tool_calls: [] }); }, ['tables/agent.zz_chat_memory/0/message/tool_calls/0']],
  ['Gedächtnis: Ergebnis als Liste mit einem Objekt', (r, l) => { remembered(l, { type: 'tool', content: '[{"ok":true,"n":1}]' }); remembered(r, { type: 'tool', content: '{"n": 1, "ok": true}' }); }, []],
  ['Gedächtnis: anderes Ergebnis', (r, l) => { remembered(l, { type: 'tool', content: '[{"ok":true}]' }); remembered(r, { type: 'tool', content: '{"ok": false}' }); }, ['tables/agent.zz_chat_memory/0/message/content/ok']],
  ['Gedächtnis: leere Zeile nach einer Antwort ohne Text', (r, l) => { talk(N8N(l), [ASKED, WORDLESS, ASKED]); talk(r, [ASKED, ASKED]); }, []],
  ['Gedächtnis: leere Zeile nur im Kern', (r, l) => { talk(N8N(l), [ASKED]); talk(r, [ASKED, WORDLESS]); }, ['tables/agent.zz_chat_memory/1']],
  ['Gedächtnis: Antwort mit Text fehlt', (r, l) => { talk(N8N(l), [ASKED, { ...WORDLESS, content: 'Gern.' }]); talk(r, [ASKED]); }, ['tables/agent.zz_chat_memory/1']],
  ['Gedächtnis: Aufruf ohne Text fehlt', (r, l) => { talk(N8N(l), [ASKED, { ...WORDLESS, tool_calls: [{ ...CALL, type: 'tool_call' }] }]); talk(r, [ASKED]); }, ['tables/agent.zz_chat_memory/1']],
  ['Gedächtnis: Nutzer-Text, der wie ein Ergebnis aussieht', (r, l) => { remembered(l, { type: 'human', content: '[{"ok":true}]' }); remembered(r, { type: 'human', content: '{"ok":true}' }); }, ['tables/agent.zz_chat_memory/0/message/content']],

  ['Text in Markdown und in HTML', (r, l) => {
    said(l, '*Titel* a\\_b\\*c \\[x] [Seite](https://example.org/?a=1&b=2) `x_y` _schräg_ 1 < 2 & "gut"', 'Markdown');
    said(r, '<b>Titel</b> a_b*c [x] <a href="https://example.org/?a=1&amp;b=2">Seite</a> <code>x_y</code> <i>schräg</i> 1 &lt; 2 &amp; &quot;gut&quot;', 'HTML');
  }, []],
  ['Text in Markdown und ohne Auszeichnung', (r, l) => { said(l, 'Notiz\\_1 & mehr', 'Markdown'); said(r, 'Notiz_1 & mehr'); }, []],
  ['Fett verloren', (r, l) => { said(l, '*Titel* da', 'Markdown'); said(r, 'Titel da', 'HTML'); }, ['telegram/10/body/text']],
  ['Fett als Sternchen zu sehen', (r, l) => { said(l, '*Titel* da', 'Markdown'); said(r, '*Titel* da'); }, ['telegram/10/body/text']],
  ['anderes Ziel eines Links', (r, l) => { said(l, '[Seite](https://example.org/a)', 'Markdown'); said(r, '<a href="https://example.org/b">Seite</a>', 'HTML'); }, ['telegram/10/body/text']],
  ['Vorschau der Links nur auf einer Seite aus', (r, l) => { said(l, 'x'); said(r, 'x'); edit(l, 'telegram/10/body', (v) => ({ ...v, disable_web_page_preview: true })); }, ['telegram/10/body/disable_web_page_preview']],
  ['Karte nach dem Tipp ohne Vorschau der Links nur im Kern', (r, l) => { said(N8N(l), 'x', 'HTML', 'editMessageText'); said(r, 'x', 'HTML', 'editMessageText'); edit(r, 'telegram/10/body', (v) => ({ ...v, disable_web_page_preview: true })); }, []],
  ['Karte nach dem Tipp: n8n zeigt Schutzzeichen', (r, l) => { said(N8N(l), 'Titel: a\\_b', 'HTML', 'editMessageText'); said(r, 'Titel: a_b', 'HTML', 'editMessageText'); }, []],
  ['Karte nach dem Tipp: der Kern zeigt Schutzzeichen', (r, l) => { said(N8N(l), 'Titel: a_b', 'HTML', 'editMessageText'); said(r, 'Titel: a\\_b', 'HTML', 'editMessageText'); }, ['telegram/10/body/text']],
  ['Schutzzeichen von n8n in einer neuen Nachricht', (r, l) => { said(N8N(l), 'a\\_b', 'HTML'); said(r, 'a_b', 'HTML'); }, ['telegram/10/body/text']],

  ['Nummern verschoben, Verweise passen', (r, l) => { numbers(l, [9, 10], 10); numbers(r, [10, 11], 11); }, []],
  ['Verweis auf die falsche Zeile', (r, l) => { numbers(l, [9, 10], 10); numbers(r, [10, 11], 10); }, ['tables/demo.zz_marks/0/zz_note_id', 'returned/3/zz_note_id']],
  ['Verweis auf keine Zeile', (r, l) => { numbers(l, [1, 2], 2); numbers(r, [2, 3], 1); }, ['tables/demo.zz_marks/0/zz_note_id', 'returned/3/zz_note_id']],

  ['Buchung mit verschobener Nummer, als Text und als Zahl', (r, l) => { for (const [t, id, ref] of [[l, 8, '8'], [r, 10, 10]] as const) { t.tables['finance.transactions'] = [{ id }]; t.returned.push({ reconciliation_tx_id: ref, tx_ids: [ref] }); } }, []],
  ['Verweis auf keine Buchung', (r, l) => { for (const [t, id, ref] of [[l, 8, 8], [r, 10, 9]] as const) { t.tables['finance.transactions'] = [{ id }]; t.returned.push({ reconciliation_tx_id: ref }); } }, ['returned/3/reconciliation_tx_id']],
  ['Aufgabe zu einem Gegenstand', (r, l) => { l.tables['estate.case_tasks'] = [{ subject_ref: 'asset:1' }]; r.tables['estate.case_tasks'] = [{ subject_ref: 'asset:2' }]; }, []],
  ['Aufgabe zu einem anderen Ding', (r, l) => { l.tables['estate.case_tasks'] = [{ subject_ref: 'asset:1' }]; r.tables['estate.case_tasks'] = [{ subject_ref: 'contact:1' }]; }, ['tables/estate.case_tasks/0/subject_ref']],
  ['Prüfsummen der Karte', (r) => { edit(r, 'tables/agent.hitl_cards/0', (v) => ({ ...v, summary_keys: ['x'], summary_subject: 'x' })); }, []],
  ['Kauf-Karte mit Kurs', (r, l) => { said(l, '• Kurs-Symbol: AAPL\n• Datum: 1'); said(r, '• Kurs-Symbol: AAPL – Yahoo-Kurs 3 $ (NMS)\n• Datum: 1'); }, []],
  ['Kauf-Karte mit anderem Datum', (r, l) => { said(l, '• Kurs-Symbol: AAPL\n• Datum: 1'); said(r, '• Kurs-Symbol: AAPL\n• Datum: 2'); }, ['telegram/10/body/text']],
  ['Werkzeug ohne Angaben mit Feld input', (_r, l) => { schema(l, (s) => { s.properties.input = { type: 'string' }; }); }, []],
  ['Feld input mit eigener Bedeutung', (_r, l) => { schema(l, (s) => { s.properties.input = { type: 'string', description: 'x' }; }); }, [`${SCHEMA}/properties/input`]],

  ['Antwort als Datenstrom', (_r, l) => { edit(l, 'model/0', (v) => ({ ...v, stream: false })); }, []],
  ['Verbrauch, den nur der Kern schon kennt', (r) => { edit(r, 'tables/core.llm_usage', (v) => [...v, { ...v[0], id: 'neu' }]); }, []],
  ['Verbrauch, den nur n8n kennt', (_r, l) => { edit(l, 'tables/core.llm_usage', (v) => [...v, { ...v.at(-1), id: 'neu' }]); }, ['tables/core.llm_usage/6']],
  ['anderer Verbrauch', (r) => { edit(r, 'tables/core.llm_usage/0/input_tokens', (v) => v + 1); }, ['tables/core.llm_usage/0/input_tokens']],
  ['Experten-Rat, andere Beispiel-Rollen', (r, l) => { offer(l, 'expert_panel', PANEL('gardener, potter')); offer(r, 'expert_panel', PANEL('baker')); }, []],
  ['Experten-Rat, anderer Satz', (r, l) => { offer(l, 'expert_panel', PANEL('gardener')); offer(r, 'expert_panel', PANEL('gardener', 'Pass them as text.')); }, ['model/0/tools/expert_panel/description']],
];

test('Gleiche Orte sind eine Zeile mit Anzahl und erstem Beispiel; ein fehlendes Werkzeug behält seinen Namen', () => {
  const differ = (at: string) => ({ at, left: 'a', right: undefined });
  const all = [...Array.from({ length: 34 }, (_, i) => differ(`model/${i % 2}/tools/tool_${i}/input_schema/$schema`)), differ('model/0/tools/tool_a'), differ('model/0/tools/tool_b/input_schema/properties/title/type'),
    differ('model/0/tools/tool_b/input_schema/properties/title/description'), differ('model/1/tools/tool_c/input_schema/properties/city/type'), differ('tables/career.job_matches/0'), differ('tables/career.job_matches/12')];
  assert.deepEqual(places(all).map((p) => [p.count, p.at, p.first.at]), [
    [34, 'model/*/tools/*/input_schema/$schema', 'model/0/tools/tool_0/input_schema/$schema'], [1, 'model/*/tools/tool_a', 'model/0/tools/tool_a'],
    [2, 'model/*/tools/*/input_schema/properties/*/type', 'model/0/tools/tool_b/input_schema/properties/title/type'],
    [1, 'model/*/tools/*/input_schema/properties/*/description', 'model/0/tools/tool_b/input_schema/properties/title/description'], [2, 'tables/career.job_matches/*', 'tables/career.job_matches/0']]);
});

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
  const wrong: [title: string, got: string[]][] = [];
  for (const [title, change, want] of CHANGES) {
    const [l, r] = [structuredClone(left), structuredClone(right)];
    change(r, l);
    const result = compareTraces(l, r);
    const got = result.differences.slice(0, 20).map((d) => d.at);
    if (!isDeepStrictEqual(got, want)) wrong.push([title, got]);
    for (const rule of never) if (!result.unused.includes(rule)) never.delete(rule);
  }
  assert.deepEqual(wrong, []);
  assert.deepEqual([...never].map((r) => r.at), [], 'jede Zeile der Liste hat hier einen Fall');
});
