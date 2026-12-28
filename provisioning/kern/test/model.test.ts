import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createServer, type IncomingMessage, type ServerResponse } from 'node:http';
import type { AddressInfo } from 'node:net';
import { join } from 'node:path';
import { after, afterEach, before, test } from 'node:test';
import { classifyModelError, makeModel } from '../src/model.ts';
import { KernError, type Db, type JsonObject, type ModelRequest, type ToolSchema } from '../src/types.ts';
import { collectLog, mocks, REPO, type Mocks } from './helpers.ts';

// Kleiner Gegenpart, der die Anfragen wörtlich festhält: Die Attrappe des Repos schreibt keine Inhalte mit.
interface Seen { body: JsonObject; headers: IncomingMessage['headers'] }
type Answer = (body: JsonObject, res: ServerResponse) => void;
let seen: Seen[] = [];
let answers: Answer[] = [];
let url = '';
const server = createServer((req, res) => {
  let raw = '';
  req.on('data', (c) => { raw += c; });
  req.on('end', () => {
    const body = JSON.parse(raw) as JsonObject;
    seen.push({ body, headers: req.headers });
    (answers.shift() ?? reply())(body, res);
  });
});
let repo: Mocks;
before(async () => {
  await new Promise<void>((r) => { server.listen(0, '127.0.0.1', r); });
  url = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
  repo = await mocks();
});
after(async () => { server.closeAllConnections(); server.close(); await repo.stop(); });
afterEach(() => { seen = []; answers = []; });

const USAGE = { input_tokens: 5, cache_creation_input_tokens: 100, cache_read_input_tokens: 50, output_tokens: 1, cache_creation: { ephemeral_1h_input_tokens: 80, ephemeral_5m_input_tokens: 20 } };
const event = (e: JsonObject) => `event: ${String(e.type)}\ndata: ${JSON.stringify(e)}\n\n`;
function reply(o: { content?: JsonObject[]; stop?: string } = {}): Answer {
  const content = o.content ?? [{ type: 'text', text: 'Hallo' }];
  const message = { id: 'msg_1', type: 'message', role: 'assistant', model: 'claude-test', stop_sequence: null };
  return (body, res) => {
    if (!body.stream) { res.writeHead(200, { 'content-type': 'application/json' }); res.end(JSON.stringify({ ...message, content, stop_reason: 'end_turn', usage: USAGE })); return; }
    res.writeHead(200, { 'content-type': 'text/event-stream' });
    res.write(event({ type: 'message_start', message: { ...message, content: [], stop_reason: null, usage: USAGE } }));
    content.forEach((block, index) => {
      const { text, input, ...rest } = block;
      res.write(event({ type: 'content_block_start', index, content_block: { ...rest, ...(text !== undefined ? { text: '' } : {}), ...(input !== undefined ? { input: {} } : {}) } }));
      if (text !== undefined) res.write(event({ type: 'content_block_delta', index, delta: { type: 'text_delta', text } }));
      if (input !== undefined) res.write(event({ type: 'content_block_delta', index, delta: { type: 'input_json_delta', partial_json: JSON.stringify(input) } }));
      res.write(event({ type: 'content_block_stop', index }));
    });
    res.write(event({ type: 'message_delta', delta: { stop_reason: o.stop ?? 'end_turn', stop_sequence: null }, usage: { output_tokens: 9 } }));
    res.end(event({ type: 'message_stop' }));
  };
}
const refuse = (status: number, message: string, type = 'invalid_request_error'): Answer => (_b, res) => {
  res.writeHead(status, { 'content-type': 'application/json' });
  res.end(JSON.stringify({ type: 'error', error: { type, message } }));
};

function setup(baseUrl = url, keepAliveHours = 0) {
  const { log, rows } = collectLog();
  const usage: JsonObject[] = [];
  const db = { as: () => ({ fn: (_n: string, p: JsonObject) => { usage.push(...p.rows as JsonObject[]); return Promise.resolve({}); } }) } as unknown as Db;
  return { model: makeModel({ baseUrl, apiKey: 'test-fake-key', keepAliveHours }, { db, log }), usage, rows };
}
const tool = (name: string, strict = false): ToolSchema => ({ name, description: 'd', input_schema: { type: 'object', properties: {}, required: [], additionalProperties: false }, ...(strict ? { strict: true } : {}) });
const request = (more: Partial<ModelRequest> = {}): ModelRequest => ({ usageName: 'agent.demo', model: 'claude-test', maxTokens: 100, effort: 'low', system: 'Anfang', messages: [{ role: 'user', content: 'Frage' }], ...more });
const fails = async (p: Promise<unknown>): Promise<KernError> => {
  try { await p; } catch (e) { assert.ok(e instanceof KernError, String(e)); return e; }
  return assert.fail('kein Fehler');
};

test('Uhr springt zurück: Dauer einer Anfrage ist eine ganze Zahl und nie negativ', async (t) => {
  let now = Date.now();
  t.mock.method(Date, 'now', () => (now -= 1000));
  const s = setup();
  answers = [reply(), refuse(400, 'kaputt')];
  const { ms } = await s.model.create(request());
  await fails(s.model.create(request()));
  const all = [ms, ...s.rows.filter((r) => /^model_/.test(r.event)).map((r) => r.fields.ms)];
  assert.ok(all.length === 3 && all.every((x) => Number.isInteger(x) && Number(x) >= 0), JSON.stringify(all));
});

test('Fehler-Codes der aufgezeichneten Antworten', () => {
  const recorded = JSON.parse(readFileSync(join(REPO, 'tests/mock_llm/anthropic_errors.json'), 'utf8')) as Record<string, { status: number; body: unknown }>;
  const want: Record<string, [string, string | null]> = {
    spend_limit: ['spend_limit', '2026-12-01T00:00:00Z'], spend_limit_workspace: ['spend_limit', '2026-12-01T00:00:00Z'], tier_cap: ['spend_limit', null],
    credit_400: ['credit_empty', null], billing_402: ['credit_empty', null], overloaded_529: ['overloaded', null], api_500: ['upstream_error', null],
    timeout_504: ['upstream_error', null], rate_429: ['rate_limited', null], auth_401: ['auth', null], invalid_400: ['other', null],
  };
  for (const [name, [code, resumeAt]] of Object.entries(want)) assert.deepEqual(classifyModelError(recorded[name]!.status, recorded[name]!.body), { code, resumeAt }, name);
  assert.equal(classifyModelError(null, null).code, 'unreachable');
  assert.equal(classifyModelError(529, 'kein json').code, 'overloaded');
});

test('Codes gleichen denen des Gateways', () => {
  const src = readFileSync(join(REPO, 'provisioning/llm_gateway/server.js'), 'utf8');
  for (const pattern of ['regain access on (\\d{4}-\\d{2}-\\d{2}) at (\\d{2}):(\\d{2}) UTC', 'You have reached your (specified )?(workspace )?API usage limits', 'credit balance is too low']) {
    assert.equal(src.includes(pattern), true, pattern);
  }
});

test('Adresse: nur Anthropic oder Loopback', () => {
  for (const good of ['https://api.anthropic.com', 'https://api.anthropic.com/', 'http://127.0.0.1:8099', 'http://localhost:1', 'http://[::1]:1']) setup(good);
  for (const bad of ['http://api.anthropic.com', 'https://api.anthropic.com.example.org', 'https://example.org', 'https://api.anthropic.com/v2', 'https://x@api.anthropic.com', 'http://127.0.0.1.example.org', 'ftp://127.0.0.1', 'kaputt', '']) {
    assert.throws(() => setup(bad), (e) => e instanceof KernError && e.kind === 'config' && e.code === 'model_url_not_allowed', bad);
  }
});

test('Anfrage mit Werkzeugen: Cache-Marken, ein Werkzeug je Antwort, Denken, kein Sampling', async () => {
  const { model, usage, rows } = setup();
  const r = await model.create(request({ tools: [tool('a', true), tool('b')] }));
  const { body, headers } = seen[0]!;
  assert.equal(headers.authorization, 'Bearer test-fake-key');
  assert.deepEqual(body, {
    model: 'claude-test', max_tokens: 100, stream: true, thinking: { type: 'adaptive' }, output_config: { effort: 'low' },
    system: [{ type: 'text', text: 'Anfang', cache_control: { type: 'ephemeral', ttl: '1h' } }],
    tools: [{ ...tool('a', true) }, { ...tool('b'), cache_control: { type: 'ephemeral', ttl: '1h' } }],
    tool_choice: { type: 'auto', disable_parallel_tool_use: true }, cache_control: { type: 'ephemeral' }, messages: [{ role: 'user', content: 'Frage' }],
  });
  assert.deepEqual(r.content, [{ type: 'text', text: 'Hallo' }]);
  assert.equal(r.stop, 'end_turn');
  assert.deepEqual(r.usage, { input_tokens: 5, cache_creation_input_tokens: 100, ephemeral_1h_input_tokens: 80, cache_read_input_tokens: 50, output_tokens: 9, web_search_requests: 0 });
  await model.close();
  assert.equal(usage.length, 1);
  assert.equal(usage[0]!.wf, 'agent.demo');
  assert.equal(rows[0]!.event, 'model_call');
  assert.equal(JSON.stringify(rows).includes('Frage') || JSON.stringify(rows).includes('Hallo') || JSON.stringify(rows).includes('test-fake-key'), false);
});

test('Direkter Aufruf ohne Werkzeuge: keine Marken, kein tool_choice; Schema und Websuche', async () => {
  const { model } = setup();
  const schema = { type: 'object', properties: {}, additionalProperties: false } as unknown as NonNullable<ModelRequest['outputSchema']>;
  await model.create(request({ system: ' ', outputSchema: schema, noThinking: true }));
  await model.create(request({ webSearch: { maxUses: 3 } }));
  assert.deepEqual(seen[0]!.body, { model: 'claude-test', max_tokens: 100, stream: true, output_config: { effort: 'low', format: { type: 'json_schema', schema } }, messages: [{ role: 'user', content: 'Frage' }] });
  assert.deepEqual(seen[1]!.body.tools, [{ type: 'web_search_20260209', name: 'web_search', max_uses: 3 }]);
  assert.equal(JSON.stringify(seen[1]!.body).includes('cache_control'), false);
});

test('400 wegen strict: einmal ohne strict, Marken bleiben; danach noch einmal ganz ohne', async () => {
  const { model, usage } = setup();
  answers = [refuse(400, 'tools: strict schema too complex'), refuse(400, 'cache_control: too many blocks'), reply()];
  await model.create(request({ tools: [tool('a', true)] }));
  const flat = seen.map((s) => JSON.stringify(s.body));
  assert.deepEqual(flat.map((b) => [b.includes('"strict":true'), b.includes('cache_control'), b.includes('tool_choice')]), [[true, true, true], [false, true, true], [false, false, false]]);
  await model.close();
  assert.equal(usage.length, 1, 'eine Zeile je Anfrage');
});

test('400 wegen tool_choice: sofort ohne Marken, tool_choice und strict; kein endloses Wiederholen', async () => {
  const { model } = setup();
  answers = [refuse(400, 'tool_choice: not supported, schema'), refuse(400, 'cache_control and strict schema again')];
  const e = await fails(model.create(request({ tools: [tool('a', true)] })));
  assert.equal(seen.length, 2);
  assert.equal(/strict|cache_control|tool_choice/.test(JSON.stringify(seen[1]!.body)), false);
  assert.deepEqual([e.kind, e.code, e.status], ['model', 'other', 400]);
});

test('anderer 400 und Monatslimit werden nicht wiederholt; der Fehlertext bleibt aus dem Protokoll', async () => {
  const { model, rows, usage } = setup();
  answers = [refuse(400, 'messages: Geheimnis'), refuse(400, 'You have reached your specified API usage limits. cache_control. You will regain access on 2026-12-01 at 08:30 UTC.')];
  assert.equal((await fails(model.create(request({ tools: [tool('a')] })))).code, 'other');
  const e = await fails(model.create(request({ tools: [tool('a')] })));
  assert.deepEqual([e.code, e.resumeAt, e.status], ['spend_limit', '2026-12-01T08:30:00Z', 400]);
  assert.equal(seen.length, 2);
  await model.close();
  assert.deepEqual(usage.map((u) => [u.status, u.err]), [[400, 'other'], [400, 'spend_limit']]);
  assert.equal(JSON.stringify([rows, e.message]).includes('Geheimnis'), false);
});

test('Ende der Antwort: Unbekanntes wird other', async () => {
  const { model } = setup();
  answers = [reply({ stop: 'schema_enforcement_failed' }), reply({ stop: 'refusal' }), reply({ stop: 'tool_use', content: [{ type: 'tool_use', id: 'toolu_1', name: 'a', input: { x: 1 } }] })];
  assert.equal((await model.create(request())).stop, 'other');
  assert.equal((await model.create(request())).stop, 'refusal');
  const r = await model.create(request());
  assert.deepEqual([r.stop, r.content], ['tool_use', [{ type: 'tool_use', id: 'toolu_1', name: 'a', input: { x: 1 } }]]);
});

test('Abbruch: Grund kommt an, verbrauchte Eingabe wird mitgeschrieben', async () => {
  const { model, usage } = setup();
  const stop = new AbortController();
  answers = [(_b, res) => {
    res.writeHead(200, { 'content-type': 'text/event-stream' });
    res.write(event({ type: 'message_start', message: { id: 'm', type: 'message', role: 'assistant', model: 'x', content: [], stop_reason: null, stop_sequence: null, usage: USAGE } }));
    setTimeout(() => stop.abort(new KernError('run', 'run_timeout')), 100);
  }];
  const e = await fails(model.create(request({ signal: stop.signal })));
  assert.equal(e.code, 'run_timeout');
  await model.close();
  assert.equal(usage[0]!.cache_read_input_tokens, 50);
  assert.equal(usage[0]!.err, undefined);
  assert.equal((await fails(model.create(request({ signal: stop.signal })))).code, 'run_timeout');
  assert.equal(seen.length, 1);
});

test('Keep-Alive geht ohne Datenstrom hinaus und nur nach einer Antwort mit Marken', async (t) => {
  t.mock.timers.enable({ apis: ['setInterval', 'Date'], now: Date.now() });
  const { model, usage } = setup(url, 24);
  answers = [refuse(400, 'cache_control: no'), reply(), reply()];
  await model.create(request({ tools: [tool('a')], system: 'ohne Marken' }));
  await model.create(request({ tools: [tool('a')], system: 'mit Marken' }));
  await model.create(request({ system: 'ohne Werkzeug' }));
  seen = [];
  t.mock.timers.tick(56 * 60_000);
  for (let i = 0; i < 40 && !seen.length; i++) await new Promise((r) => { setTimeout(r, 25); });
  await new Promise((r) => { setTimeout(r, 100); });
  assert.equal(seen.length, 1);
  assert.deepEqual([seen[0]!.body.max_tokens, seen[0]!.body.stream], [0, undefined]);
  assert.equal(JSON.stringify(seen[0]!.body).includes('mit Marken'), true);
  await model.close();
  assert.equal(usage.at(-1)!.keepalive, true);
});

// Attrappe des Repos: aufgezeichnete Anbieter-Fehler durch die echte Bibliothek samt deren Wiederholungen.
for (const [name, code, status] of [['spend_limit', 'spend_limit', 400], ['credit_400', 'credit_empty', 400], ['auth_401', 'auth', 401], ['api_500_noretry', 'upstream_error', 500], ['overloaded_529', 'overloaded', 529], ['sse_overloaded', 'overloaded', null]] as const) {
  test(`Anbieter-Fehler ${name}`, async () => {
    const { model } = setup(repo.modelUrl);
    const e = await fails(model.create(request({ messages: [{ role: 'user', content: `__mock_upstream_err_${name}__` }], tools: [tool('a')] })));
    assert.deepEqual([e.kind, e.code, e.status], ['model', code, status]);
  });
}

test('Attrappe: Marken kommen an, 400 auf Marken und strict wird geheilt', async () => {
  const { model } = setup(repo.modelUrl);
  await model.create(request({ tools: [tool('a')] }));
  for (const marker of ['cache_control', 'strict']) await model.create(request({ tools: [tool('a', true)], messages: [{ role: 'user', content: `__mock_400_${marker}__` }] }));
  assert.deepEqual(Object.values(repo.modelCalls().find((c) => (c.markers as JsonObject)?.system)!.markers as JsonObject).filter(Boolean).length, 3);
});

test('nicht erreichbar', async () => {
  const { model } = setup('http://127.0.0.1:1');
  const e = await fails(model.create(request()));
  assert.deepEqual([e.code, e.status], ['unreachable', null]);
});
