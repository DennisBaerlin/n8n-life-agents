import assert from 'node:assert/strict';
import { after, before, test } from 'node:test';
import { saidNothing } from '../src/ingress/markers.ts';
import { codeOf } from '../src/log.ts';
import { answerUses, ModelFailed, RunLeftOpen, runLoop, type LoopTool } from '../src/loop.ts';
import { makeModel } from '../src/model.ts';
import type { RunLog, RunStep } from '../src/runlog.ts';
import { KernError, type ContentBlock, type Db, type JsonObject, type Message, type ModelClient, type ModelReply, type ModelRequest, type PendingWrite, type ToolOutcome, type ToolUseBlock } from '../src/types.ts';
import { emptyUsage } from '../src/usage.ts';
import { collectLog, mocks, type Mocks } from './helpers.ts';

let m: Mocks;
let mockModel: ModelClient;
before(async () => {
  m = await mocks([
    { match: 'loop: zwei schritte', calls: [{ tool: 'tool_a', args: { n: 1 } }, { tool: 'tool_b', args: { n: 2 } }], final: 'Fertig.', thinking_binding: true },
    { match: 'loop: parallel', calls: [{ tool: 'tool_a', args: { n: 1 } }, { tool: 'tool_b', args: { n: 2 } }], final: 'Beides.', parallel: true },
    { match: 'loop: verboten', final: 'Nein', stop_reason: 'refusal' },
  ]);
  const db = { as: () => ({ fn: () => Promise.resolve({}) }) } as unknown as Db;
  mockModel = makeModel({ baseUrl: m.modelUrl, apiKey: 'test-fake-key', keepAliveHours: 0 }, { db, log: () => {} });
});
after(async () => { await mockModel.close(); await m.stop(); });

const schema = (name: string) => ({ name, description: 'd', input_schema: { type: 'object' as const, properties: {}, required: [], additionalProperties: false as const } });
const result = (value: ToolOutcome): LoopTool['run'] => () => Promise.resolve(value);
const user = (content: string): Message => ({ role: 'user', content });
const text = (t: string): ContentBlock => ({ type: 'text', text: t });
const use = (name: string, input: JsonObject = {}, id = 'toolu_x'): ToolUseBlock => ({ type: 'tool_use', id, name, input });
const thought = { type: 'thinking', thinking: '', signature: 's1' } as ContentBlock;
const answer = (stop: ModelReply['stop'], ...content: ContentBlock[]): ModelReply => ({ stop, content, usage: emptyUsage(), ms: 1 });

// Spielt feste Antworten ab und hält je Anfrage eine Kopie fest.
function script(...replies: (ModelReply | Error)[]) {
  const asked: ModelRequest[] = [];
  const model: ModelClient = {
    create: (r) => {
      const { signal: _s, ...rest } = r;
      asked.push(structuredClone(rest) as ModelRequest);
      const next = replies.shift();
      return next instanceof Error ? Promise.reject(next) : next ? Promise.resolve(next) : Promise.reject(new Error('keine Antwort mehr'));
    },
    close: () => Promise.resolve(),
  };
  return { model, asked };
}
type Options = Partial<Parameters<typeof runLoop>[0]>;
async function loop(o: Options & { model: ModelClient }) {
  const steps: RunStep[] = [];
  const { log, rows } = collectLog();
  const run: RunLog = { runId: 'r1', step: (s) => { steps.push(s); return Promise.resolve(steps.length); }, finish: () => Promise.resolve() };
  const outcome = runLoop({
    request: { usageName: 'agent.demo', model: 'claude-test', maxTokens: 100, system: 'S' }, tools: [], history: [user('Frage')], emptyOk: false,
    maxIterations: 6, signal: new AbortController().signal, run, log, ...o,
  });
  return { outcome, steps, rows };
}
const code = async (p: Promise<unknown>): Promise<string> => { try { await p; } catch (e) { return e instanceof KernError ? e.code : String(e); } return 'kein Fehler'; };

test('Attrappe: zwei Werkzeuge nacheinander, Denkblöcke bleiben gültig', async () => {
  const got: unknown[] = [];
  const tools = ['tool_a', 'tool_b'].map((n): LoopTool => ({ schema: schema(n), run: (input, id) => { got.push([n, input, id]); return Promise.resolve({ kind: 'result', value: { ok: true, n } }); } }));
  const r = await loop({ model: mockModel, tools, history: [user('loop: zwei schritte')] });
  const o = await r.outcome;
  assert.deepEqual(got, [['tool_a', { n: 1 }, 'toolu_0'], ['tool_b', { n: 2 }, 'toolu_1']]);
  assert.deepEqual(o, { kind: 'text', text: 'Fertig.', notes: [
    { id: 'toolu_0', tool: 'tool_a', input: { n: 1 }, result: { ok: true, n: 'tool_a' }, ok: true },
    { id: 'toolu_1', tool: 'tool_b', input: { n: 2 }, result: { ok: true, n: 'tool_b' }, ok: true }] });
  assert.deepEqual(r.steps.map((s) => [s.kind, s.name, s.ok]), [['model', 'claude-test', true], ['tool', 'tool_a', true], ['model', 'claude-test', true], ['tool', 'tool_b', true], ['model', 'claude-test', true]]);
  assert.deepEqual(r.steps[0]!.usage?.cache_read_input_tokens, 50);
});

test('Attrappe: mehrere Aufrufe in einer Antwort, nur der erste läuft, der andere bekommt eine Absage', async () => {
  let ran = 0;
  const tools = ['tool_a', 'tool_b'].map((n): LoopTool => ({ schema: schema(n), run: () => { ran++; return Promise.resolve({ kind: 'result', value: 1 }); } }));
  const o = await (await loop({ model: mockModel, tools, history: [user('loop: parallel')] })).outcome;
  assert.equal(o.kind === 'text' && o.text, 'Beides.');
  assert.equal(ran, 1);
  assert.deepEqual(m.modelCalls().filter((c) => String(c.task).includes('loop: parallel')).flatMap((c) => c.replay_lost ?? []), []);
  assert.deepEqual(answerUses([use('a', {}, '1'), use('b', {}, '2')], '1', { x: 1 }, false).content, [
    { type: 'tool_result', tool_use_id: '1', content: '{"x":1}' },
    { type: 'tool_result', tool_use_id: '2', content: '{"ok":false,"error":"one_tool_per_turn"}', is_error: true }]);
});

test('Attrappe: Ablehnung des Modells und leere Antworten', async () => {
  assert.equal(await code((await loop({ model: mockModel, history: [user('loop: verboten')] })).outcome), 'model_refusal');
  assert.equal(await code((await loop({ model: mockModel, history: [user('__mock_empty_always_maxtokens__')] })).outcome), 'model_truncated');
  const before = m.modelCalls().length;
  for (const kind of ['', '_blank', '_thinking', '_tooluse']) {
    const o = await (await loop({ model: mockModel, history: [user(`__mock_empty_always${kind}__`)] })).outcome;
    assert.deepEqual(o, { kind: 'text', text: '', notes: [] }, kind);
  }
  assert.equal(m.modelCalls().length - before, 8, 'je einmal wiederholt');
  const once = await (await loop({ model: mockModel, history: [user('__mock_empty_once__ bitte')] })).outcome;
  assert.equal(once.kind === 'text' && once.text !== '', true);
});

test('Attrappe: Was der Agent als unbrauchbar meldet, zählt wie leer: ein zweiter Versuch, danach gilt die Antwort', async () => {
  for (const [kind, asked, want] of [
    ['once_signal', 2, null], ['once_signalmood', 2, null], ['once_toolname', 2, null], ['always_signal', 2, 'FRAME'],
    ['always_signaltext', 1, 'FRAME\nIch schaue nach.'], ['always_signalhand', 1, 'FRAME\nHANDOVER: finance']] as const) {
    const before = m.modelCalls().length;
    const o = await (await loop({ model: mockModel, history: [user(`__mock_empty_${kind}__`)], unusable: saidNothing })).outcome;
    assert.equal(m.modelCalls().length - before, asked, kind);
    assert.ok(o.kind === 'text' && (want === null ? o.text && !saidNothing(o.text) : o.text === want), `${kind}: ${JSON.stringify(o)}`);
  }
  const s = script(answer('tool_use', use('a')), answer('end_turn', text('FRAME')));
  const o = await (await loop({ model: s.model, tools: [{ schema: schema('a'), run: result({ kind: 'result', value: { ok: true } }) }], unusable: saidNothing })).outcome;
  assert.deepEqual([o.kind === 'text' && o.text, s.asked.length], ['FRAME', 2], 'nach einem Werkzeug-Ergebnis nie');
  const cut = script(answer('max_tokens', text('FRAME')));
  const o2 = await (await loop({ model: cut.model, unusable: saidNothing })).outcome;
  assert.deepEqual([o2.kind === 'text' && o2.text, cut.asked.length], ['FRAME', 1], 'nur bei end_turn');
});

test('leer nach einem Werkzeug-Ergebnis oder mit emptyOk: kein zweiter Versuch', async () => {
  const s = script(answer('tool_use', use('a')), answer('end_turn'));
  const o = await (await loop({ model: s.model, tools: [{ schema: schema('a'), run: result({ kind: 'result', value: { ok: true } }) }] })).outcome;
  assert.equal(o.kind === 'text' && o.text, '');
  assert.equal(s.asked.length, 2);
  const e = script(answer('end_turn'));
  await (await loop({ model: e.model, emptyOk: true })).outcome;
  assert.equal(e.asked.length, 1);
});

test('Verlauf wird nur verlängert, Denkblöcke gehen unverändert zurück', async () => {
  const s = script(answer('tool_use', thought, text('Moment'), use('a', { zz: 1, b: 2, a: { yy: 1, x: 2 } })), answer('end_turn', text('ok')));
  await (await loop({ model: s.model, tools: [{ schema: schema('a'), run: result({ kind: 'result', value: { ok: true } }) }] })).outcome;
  const [first, second] = s.asked.map((r) => r.messages);
  assert.deepEqual(second!.slice(0, 1), first);
  assert.deepEqual((second![1]!.content as ContentBlock[]).slice(0, 2), [thought, text('Moment')]);
  // Dieselbe Ordnung wie jsonb, damit eine Karte dazwischen nichts ändert.
  assert.equal(JSON.stringify((second![1]!.content as ToolUseBlock[])[2]!.input), '{"a":{"x":2,"yy":1},"b":2,"zz":1}');
});

test('unbekanntes Werkzeug: Absage ans Modell, Name nur bei bekanntem Werkzeug im Protokoll', async () => {
  const s = script(answer('tool_use', use('Geheimwort')), answer('tool_use', use('tool_other', {}, 'toolu_y')), answer('end_turn', text('ok')));
  const r = await loop({ model: s.model, isKnownTool: (n) => n === 'tool_other' });
  const o = await r.outcome;
  assert.deepEqual(r.rows.map((x) => [x.event, x.fields.tool]), [['tool_miss', 'invalid'], ['tool_miss', 'tool_other']]);
  assert.equal(JSON.stringify([r.rows, r.steps]).includes('Geheimwort'), false);
  assert.deepEqual(o.notes, []);
  const back = (s.asked[1]!.messages.at(-1)!.content as { content: string; is_error?: boolean }[])[0]!;
  assert.equal(back.is_error, true);
  assert.equal(JSON.parse(back.content).error, 'unknown_tool');
});

test('Name mit verbotenen Zeichen macht das Gespräch nicht unbrauchbar', async () => {
  const s = script(answer('tool_use', use('a b!')), answer('end_turn', text('ok')));
  await (await loop({ model: s.model })).outcome;
  assert.equal((s.asked[1]!.messages[1]!.content as ToolUseBlock[])[0]!.name, 'invalid');
});

test('Werkzeug wirft: fester Fehler ans Modell, kein Ausnahme-Text, Schritt error', async () => {
  const s = script(answer('tool_use', use('a')), answer('end_turn', text('ok')));
  const r = await loop({ model: s.model, tools: [{ schema: schema('a'), run: () => Promise.reject(new Error('Kontonummer 123')) }] });
  const o = await r.outcome;
  assert.deepEqual(r.steps.map((x) => [x.kind, x.code]), [['model', undefined], ['error', codeOf(new Error())], ['tool', codeOf(new Error())], ['model', undefined]]);
  assert.equal(JSON.stringify([s.asked, r.steps, r.rows, o]).includes('Kontonummer'), false);
  assert.deepEqual(o.notes.map((n) => [n.ok, n.result]), [[false, { ok: false, error: 'tool_failed' }]]);
});

test('Zeichen, die PostgreSQL nicht speichert, kommen nie in Schritt, Notiz oder Verlauf', async () => {
  const bad = { 'a\u0000b': ['x\u0000y', { t: 'halb \ud83d' }], gut: '\u{1F600} \u00e4', n: 1, leer: null };
  const clean = { ab: ['xy', { t: 'halb \ufffd' }], gut: '\u{1F600} \u00e4', n: 1, leer: null };
  let got: unknown;
  const s = script(answer('tool_use', use('a', { q: 'x\u0000\udc00' })), answer('end_turn', text('ok')));
  const r = await loop({ model: s.model, tools: [{ schema: schema('a'), run: (input) => { got = input; return Promise.resolve({ kind: 'result', value: bad }); } }] });
  const o = await r.outcome;
  assert.deepEqual(got, { q: 'x\ufffd' });
  assert.deepEqual(o.notes.map((n) => [n.input, n.result]), [[{ q: 'x\ufffd' }, clean]]);
  assert.deepEqual(r.steps.find((x) => x.kind === 'tool')!.content, { input: { q: 'x\ufffd' }, result: clean });
  const back = s.asked[1]!.messages.at(-1)!.content as { content: string }[];
  assert.deepEqual(JSON.parse(back[0]!.content), clean);
  assert.equal(/\\u0000|\\ud[89a-f]/.test(JSON.stringify(s.asked[1]!.messages)), false);
});

test('Text des Modells und Ergebnis mit nur einem solchen Zeichen: gesäubert in Antwort, Verlauf der Karte und Schritt', async () => {
  for (const [bad, clean] of [['a\u0000b', 'ab'], ['halb \ud83d', 'halb \ufffd']] as const) {
    const last = await (await loop({ model: script(answer('end_turn', text(bad))).model })).outcome;
    assert.equal(last.kind === 'text' && last.text, clean);
    const waiting = await (await loop({ model: script(answer('tool_use', text(bad), use('a'))).model, tools: [{ schema: schema('a'), run: result({ kind: 'park', request: {} as PendingWrite, frames: [] }) }] })).outcome;
    assert.deepEqual(waiting.kind === 'park' && (waiting.history[1]!.content as ContentBlock[])[0], text(clean));
    const r = await loop({ model: script(answer('tool_use', use('a')), answer('end_turn', text('ok'))).model, tools: [{ schema: schema('a'), run: result({ kind: 'result', value: { t: bad } }) }] });
    assert.deepEqual((await r.outcome).notes[0]!.result, { t: clean });
  }
});

test('Uhr springt zurück: Dauer eines Werkzeugs ist nie negativ', async (t) => {
  let now = Date.now();
  t.mock.method(Date, 'now', () => (now -= 1000));
  const s = script(answer('tool_use', use('a')), answer('end_turn', text('ok')));
  const r = await loop({ model: s.model, tools: [{ schema: schema('a'), run: result({ kind: 'result', value: 1 }) }] });
  await r.outcome;
  const ms = [r.steps.find((x) => x.kind === 'tool')!.ms, r.rows.find((x) => x.event === 'tool_call')!.fields.ms];
  assert.ok(ms.every((x) => Number.isInteger(x) && Number(x) >= 0), JSON.stringify(ms));
});

test('unklarer Schreibvorgang und offener Unter-Lauf gehen durch, ohne dass das Modell etwas erfährt', async () => {
  for (const err of [new KernError('run', 'write_unknown'), new RunLeftOpen('run', 'stopped')]) {
    const s = script(answer('tool_use', use('a')));
    const r = await loop({ model: s.model, tools: [{ schema: schema('a'), run: () => Promise.reject(err) }] });
    await assert.rejects(r.outcome, (e) => e === err);
    assert.equal(s.asked.length, 1);
    assert.deepEqual(r.steps.map((x) => x.kind), ['model']);
  }
});

test('Fehler des Modells nach einem Werkzeug: Code und Angaben wie bisher, dazu die Notizen davor', async () => {
  for (const [last, want] of [[new KernError('model', 'rate_limited', { status: 429, retryAfterS: 7 }), ['rate_limited', 429, 7]], [answer('refusal'), ['model_refusal', null, null]], [answer('max_tokens'), ['model_truncated', null, null]]] as const) {
    const r = await loop({ model: script(answer('tool_use', use('a')), last).model, tools: [{ schema: schema('a'), run: result({ kind: 'result', value: 1 }) }] });
    const e = await r.outcome.then(() => null, (err: unknown) => err);
    assert.ok(e instanceof ModelFailed && e.kind === 'model', want[0]);
    assert.deepEqual([[e.code, e.status, e.retryAfterS], e.notes.map((n) => [n.tool, n.result])], [want, [['a', 1]]]);
  }
});

test('Karte: Verlauf endet mit dem Aufruf, Runden zählen mit', async () => {
  const request = { kind: 'write', tool_use_id: 'toolu_x' } as unknown as PendingWrite;
  const s = script(answer('tool_use', use('b', {}, 'toolu_1')), answer('tool_use', use('a')));
  const o = await (await loop({ model: s.model, tools: [{ schema: schema('a'), run: result({ kind: 'park', request, frames: [] }) }, { schema: schema('b'), run: result({ kind: 'result', value: { ok: false, reason: 'x' } }) }] })).outcome;
  assert.ok(o.kind === 'park');
  assert.deepEqual([o.request, o.toolUseId, o.iterations, o.history.length], [request, 'toolu_x', 2, 4]);
  assert.deepEqual(o.history.at(-1), { role: 'assistant', content: [use('a')] });
  assert.deepEqual(o.notes.map((n) => n.ok), [false]);
});

test('Runden aufgebraucht, auch über eine Karte hinweg', async () => {
  const tools: LoopTool[] = [{ schema: schema('a'), run: result({ kind: 'result', value: 1 }) }];
  const s = script(...Array.from({ length: 9 }, () => answer('tool_use', use('a'))));
  assert.equal((await (await loop({ model: s.model, tools, maxIterations: 3 })).outcome).kind, 'exhausted');
  assert.equal(s.asked.length, 3);
  assert.equal((await (await loop({ model: s.model, tools, maxIterations: 3, startIteration: 2 })).outcome).kind, 'exhausted');
  assert.equal(s.asked.length, 4);
});

test('pause_turn setzt fort und behält den Text; abgeschnittener Aufruf läuft nie', async () => {
  const s = script(answer('pause_turn', text('Teil 1. ')), answer('end_turn', text('Teil 2.')));
  const o = await (await loop({ model: s.model })).outcome;
  assert.equal(o.kind === 'text' && o.text, 'Teil 1. Teil 2.');
  assert.deepEqual(s.asked[1]!.messages.at(-1), { role: 'assistant', content: [text('Teil 1. ')] });
  let ran = false;
  const cut = script(answer('max_tokens', text('Ich trage ein'), use('a')));
  assert.equal(await code((await loop({ model: cut.model, tools: [{ schema: schema('a'), run: () => { ran = true; return Promise.resolve({ kind: 'result', value: 1 }); } }] })).outcome), 'model_truncated');
  assert.equal(ran, false);
  const odd = script(answer('other', use('a')), answer('end_turn', text('ok')));
  const o2 = await (await loop({ model: odd.model, tools: [{ schema: schema('a'), run: () => { ran = true; return Promise.resolve({ kind: 'result', value: 1 }); } }] })).outcome;
  assert.deepEqual([o2.kind === 'text' && o2.text, ran], ['ok', false]);
  const long = await (await loop({ model: script(answer('max_tokens', text('lang'))).model })).outcome;
  assert.equal(long.kind === 'text' && long.text, 'lang');
});

test('400 nach einer Karte: einmal ohne Denkblöcke; sonst nie', async () => {
  const bad = () => new KernError('model', 'other', { status: 400 });
  const history: Message[] = [user('Frage'), { role: 'assistant', content: [thought, use('a')] }, answerUses([use('a')], 'toolu_x', 1, false), { role: 'assistant', content: [thought] }, user('x')];
  const s = script(bad(), answer('end_turn', text('ok')));
  await (await loop({ model: s.model, history, startIteration: 1 })).outcome;
  assert.equal(s.asked[1]!.noThinking, true);
  assert.equal(JSON.stringify(s.asked[1]!.messages).includes('thinking'), false);
  assert.equal(s.asked[1]!.messages.length, 4);
  assert.equal(await code((await loop({ model: script(bad(), bad()).model, history, startIteration: 1 })).outcome), 'other');
  const fresh = script(bad());
  assert.equal(await code((await loop({ model: fresh.model, history })).outcome), 'other');
  assert.equal(fresh.asked.length, 1);
  const limit = script(new KernError('model', 'spend_limit', { status: 400 }));
  assert.equal(await code((await loop({ model: limit.model, history, startIteration: 1 })).outcome), 'spend_limit');
});

test('Attrappe: geänderter Gesprächsanfang nach der Karte heilt sich', async () => {
  const history: Message[] = [user('loop: zwei schritte'), { role: 'assistant', content: [{ ...thought, signature: 'fremd' } as ContentBlock, use('tool_a', { n: 1 }, 'toolu_0')] }, answerUses([use('tool_a', {}, 'toolu_0')], 'toolu_0', { ok: true }, false)];
  const tools = ['tool_a', 'tool_b'].map((n): LoopTool => ({ schema: schema(n), run: result({ kind: 'result', value: 1 }) }));
  const o = await (await loop({ model: mockModel, tools, history, startIteration: 1 })).outcome;
  assert.equal(o.kind === 'text' && o.text, 'Fertig.');
});

test('Abbruch während eines Werkzeugs endet mit dem Grund, nicht mit tool_failed', async () => {
  const stop = new AbortController();
  const s = script(answer('tool_use', use('a')));
  const r = await loop({ model: s.model, signal: stop.signal, tools: [{ schema: schema('a'), run: () => { stop.abort(new KernError('run', 'run_timeout')); return Promise.reject(new Error('x')); } }] });
  assert.equal(await code(r.outcome), 'run_timeout');
});
