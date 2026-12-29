// Die drei Paperless-Werkzeuge gegen tests/mock_paperless und einen kleinen eigenen Server, mit echter Datenbank und echtem HTTP-Zugang.
// Maßstab ist der gebaute n8n-Ablauf: Er läuft mit derselben Eingabe gegen dieselbe Gegenstelle; Anfragen und Antwort müssen gleich sein.
import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, readFileSync, symlinkSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import type { IncomingMessage, Server, ServerResponse } from 'node:http';
import type { AddressInfo } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, before, beforeEach, test } from 'node:test';
import { makeHttp } from '../src/http.ts';
import { KernError } from '../src/types.ts';
import type { Fields, HttpRequest, JsonObject } from '../src/types.ts';
import { CHILD, collectLog, kern, mocks, OWNER, PARTNER, REPO, startMock, STRANGER, text, until } from './helpers.ts';
import { builtNodes, toolBench } from './tool_bench.ts';
import type { ToolBench } from './tool_bench.ts';

const TOKEN = 'mock-paperless-token';
const PAPERLESS = join(REPO, 'packages', 'paperless');
const manifest = JSON.parse(readFileSync(join(PAPERLESS, 'manifest.json'), 'utf8')) as { provides: { services: Record<string, { description: string; inputs: Record<string, { type: string; required: boolean; description: string }> }> } };

let bench: ToolBench;
let mock: Awaited<ReturnType<typeof startMock>>;
// Eigener Server für Antworten, die die Attrappe nicht kennt.
let odd: { server: Server; url: string; hits: string[] };
let foreign: typeof odd;
let handler: (req: IncomingMessage, res: ServerResponse) => void;
const seen: HttpRequest[] = [];
const { log, rows } = collectLog();
const real = makeHttp({ allow: [] }, { log });
const secrets: Record<string, string> = {};

async function serve(answer: (req: IncomingMessage, res: ServerResponse) => void): Promise<typeof odd> {
  const hits: string[] = [];
  const server = createServer((req, res) => { hits.push(req.url!); req.resume(); req.on('end', () => answer(req, res)); });
  await new Promise<void>((resolve) => { server.listen(0, '127.0.0.1', resolve); });
  return { server, hits, url: `http://127.0.0.1:${(server.address() as AddressInfo).port}` };
}
const setUrl = (value: string) => bench.admin.many("UPDATE core.config SET value = $1 WHERE package = 'paperless' AND category = 'general' AND key = 'paperless_url'", [value]);

before(async () => {
  bench = await toolBench('paperless', 'paperless_assistant', { secrets, http: { request: (req) => { seen.push(req); return real.request(req); } } });
  mock = await startMock('tests/mock_paperless/server.js', (port, logFile) => ({ N8NTEST_MOCK_PL_PORT: String(port), N8NTEST_MOCK_PL_LOG: logFile, N8NTEST_MOCK_PL_TOKEN: TOKEN }), '"listening"');
  odd = await serve((req, res) => handler(req, res));
  foreign = await serve((_req, res) => { res.end('{}'); });
});
after(async () => {
  mock?.child.kill('SIGKILL');
  for (const s of [odd, foreign]) { s?.server.closeAllConnections(); s?.server.close(); }
  await bench?.drop();
});
beforeEach(async () => { secrets.PAPERLESS_API_TOKEN = TOKEN; await setUrl(mock.url); seen.length = 0; odd.hits.length = 0; });

// ---- Gebauter Ablauf ----------------------------------------------------------------------------------------------
interface Node { name: string; type: string; maxTries?: number; parameters: {
  jsCode?: string; method?: 'GET' | 'POST'; url?: string; jsonBody?: string; queryParameters?: { parameters: { name: string; value: string }[] };
  headerParameters?: { parameters: { name: string; value: string }[] }; options?: { timeout: number; response: { response: { responseFormat: string } } };
  assignments?: { assignments: { name: string; value: string }[] } } }
const wire = (r: HttpRequest) => ({ method: r.method ?? 'GET', url: r.url, timeoutMs: r.timeoutMs, json: r.json, headers: Object.fromEntries(Object.entries(r.headers ?? {}).map(([k, v]) => [k.toLowerCase(), v])) });

async function shipped(name: string, input: JsonObject): Promise<{ value: JsonObject; requests: ReturnType<typeof wire>[] }> {
  const nodes = builtNodes('paperless', `agent.paperless.tool_${name}`) as unknown as Node[];
  const node = (n: string) => nodes.find((x) => x.name === n) ?? assert.fail(`Knoten ${n} fehlt`);
  const data: Record<string, JsonObject> = { Start: { args: JSON.stringify(input) } };
  const $ = (n: string) => ({ first: () => ({ json: data[n] ?? assert.fail(`Knoten ${n} lief noch nicht`) }) });
  const evaluate = (v: string): unknown => (v.startsWith('={{') ? new Function('$', `return (${v.slice(3, -2)});`)($) : v);
  const code = (n: string) => (new Function('$', node(n).parameters.jsCode!)($) as { json: JsonObject }[])[0]!.json;
  const requests: ReturnType<typeof wire>[] = [];

  data['Parse args'] = code('Parse args');
  if (data['Parse args'].args_ok !== true) return { value: { ok: false, error: 'invalid_args', hint: data['Parse args'].hint }, requests };
  data['Load config'] = (await bench.db.as('paperless_ro').one("SELECT core.fn_config_get('paperless', 'general', 'paperless_url') AS url"))!;
  if (!String(data['Load config'].url ?? '').trim()) {
    const set = Object.fromEntries(node('Not configured').parameters.assignments!.assignments.map((a) => [a.name, a.value]));
    return { value: { ...set, ok: false }, requests };
  }
  const failed = nodes.find((n) => n.name.endsWith(' failed'));
  for (const [i, { name: at, maxTries = 1, parameters: p }] of nodes.filter((n) => n.type.endsWith('.httpRequest')).entries()) {
    const query = p.queryParameters ? `?${new URLSearchParams(p.queryParameters.parameters.map((q): [string, string] => [q.name, String(evaluate(q.value))]))}` : '';
    const headers = Object.fromEntries(p.headerParameters!.parameters.map((h) => [h.name, h.value]));
    const request: HttpRequest = { method: p.method!, url: `${String(evaluate(p.url!))}${query}`, timeoutMs: p.options!.timeout, headers: { ...headers, Authorization: `Token ${TOKEN}` },
      ...(p.jsonBody ? { json: JSON.parse(String(evaluate(p.jsonBody))) as JsonObject } : {}) };
    for (let attempt = 1; attempt <= maxTries; attempt++) {
      if (!secrets.PAPERLESS_API_TOKEN) { data[at] = { error: { message: 'Credentials not found' } }; break; }
      requests.push(wire(request));
      try {
        const r = await real.request({ ...request, trustedOrigin: new URL(request.url).origin });
        const raw = r.body.toString('utf8');
        const content = p.options!.response.response.responseFormat === 'text' ? { data: raw } : { body: /json/.test(r.contentType) ? r.json<JsonObject>() : raw };
        data[at] = { statusCode: r.status, headers: { 'content-type': r.contentType }, ...content };
        break;
      } catch (err) { data[at] = { error: { message: (err as KernError).code } }; }
    }
    if (failed && i === 0 && data[at]!.statusCode !== 200) return { value: code(failed.name), requests };
  }
  return { value: code(nodes.find((n) => n.name.startsWith('Shape '))!.name), requests };
}

// Antwort des Werkzeugs, verglichen mit dem gebauten Ablauf. Bei einem Fehler spart der Kern die Abfragen der Namen.
async function same(name: string, input: JsonObject, label = JSON.stringify(input)): Promise<{ value: JsonObject; requests: ReturnType<typeof wire>[] }> {
  seen.length = 0;
  const value = await bench.result(name, input);
  const requests = seen.map(wire);
  const want = await shipped(name, input);
  assert.deepEqual(value, want.value, `${name} ${label}`);
  assert.deepEqual(Object.keys(value), Object.keys(want.value), `${name} ${label}: Reihenfolge der Felder`);
  assert.deepEqual(requests, value.ok ? want.requests : want.requests.filter((r) => !r.url.includes('id__in=')), `${name} ${label}: Anfragen`);
  return { value, requests };
}

// ---- Vergleich ----------------------------------------------------------------------------------------------------
interface InfraCase { id: string; harness_path: string; target_name: string; body: { args: string }; check_field: string; must_be_nonempty: true | null; must_contain: string | null; must_not_contain: string | null; must_equal: unknown }
const at = (value: unknown, path: string[]): unknown[] => (Array.isArray(value) ? value.flatMap((v) => at(v, path)) : path.length ? at((value as JsonObject | undefined)?.[path[0]!], path.slice(1)) : value === undefined ? [] : [value]);

test('P1: die Fälle ic18 bis ic30 und ic34 der n8n-Fassung', async () => {
  const cases = (JSON.parse(readFileSync(join(REPO, 'tests/agent/core/infra_cases.json'), 'utf8')) as InfraCase[]).filter((c) => /^paperless-(search|get|ask)-test$/.test(c.harness_path));
  assert.deepEqual(cases.map((c) => c.id).sort(), [...Array.from({ length: 13 }, (_, i) => `ic${18 + i}`), 'ic34']);
  for (const c of cases) {
    const { value } = await same(c.target_name.split('.tool_')[1]!, JSON.parse(c.body.args) as JsonObject, c.id);
    const found = at(value, c.check_field.split('.'));
    if (c.must_equal !== null) assert.deepEqual(found, [c.must_equal], c.id);
    if (c.must_be_nonempty) assert.ok(found.length > 0 && found.every((v) => v !== ''), c.id);
    if (c.must_contain) assert.ok(found.join('\n').includes(c.must_contain), c.id);
    if (c.must_not_contain) assert.ok(!found.join('\n').includes(c.must_not_contain), c.id);
  }
  assert.deepEqual(bench.alerts, [], 'eine Absage von Paperless ist kein Alarm');
});

test('P3, P4, P9: Eingaben, Anfragen und Rückgabe', async () => {
  for (const [limit, size] of [[0, 5], [2.6, 3], [-3, 1], [99, 20], [undefined, 5]] as const) {
    const { requests } = await same('search_documents', { query: ' Miete & Strom ', ...(limit === undefined ? {} : { limit }) });
    assert.deepEqual(['query', 'page_size'].map((k) => new URL(requests[0]!.url).searchParams.get(k)), ['Miete & Strom', String(size)]);
  }
  // Was ein Dokument im Wortlaut liefert, bleibt aus dem Lauf-Protokoll.
  assert.deepEqual(['search_documents', 'get_document', 'ask_documents'].map((name) => bench.tool(name).def.confidential), [undefined, true, true]);
  const { value, requests } = await same('get_document', { document_id: ' 12 ' });
  assert.deepEqual([value.correspondent, value.document_type, value.tags, value.truncated, value.note], ['Finanzamt Musterstadt', undefined, undefined, false, undefined], 'unsichtbarer Typ und unsichtbares Schlagwort fehlen');
  assert.deepEqual(requests.map((r) => r.url.slice(mock.url.length)), ['/api/documents/12/', '/api/correspondents/?id__in=4&page_size=100', '/api/document_types/?id__in=95&page_size=100', '/api/tags/?id__in=77&page_size=100']);
  assert.deepEqual(requests[0]!.headers, { accept: 'application/json; version=10', authorization: `Token ${TOKEN}` });
  assert.deepEqual((await same('ask_documents', { question: ' Frist? ', document_id: '11' })).requests, [{ ...requests[0], method: 'POST', url: `${mock.url}/api/documents/chat/`, timeoutMs: 180_000, json: { q: 'Frist?', document_id: 11 } }]);

  for (const [name, input] of [['search_documents', { query: '  ' }], ['ask_documents', { question: '  ' }], ...['  ', '0', '../users', '1234567890123'].map((document_id) => ['get_document', { document_id }] as const),
    ...['0', '../users', '1234567890123'].map((document_id) => ['ask_documents', { question: 'x', document_id }] as const)] as const) {
    const refused = await same(name, input);
    assert.deepEqual([refused.value.error, refused.requests], ['invalid_args', []], `${name} ${JSON.stringify(input)}`);
  }
});

test('P2: ohne Adresse und ohne Token zwei verschiedene Hinweise, keine Anfrage', async () => {
  delete secrets.PAPERLESS_API_TOKEN;
  const noToken = await same('search_documents', { query: 'x' });
  await setUrl('  ');
  const noUrl = await same('search_documents', { query: 'x' });
  assert.deepEqual([noToken, noUrl].map((r) => [r.value.error, r.requests]), [['not_configured', []], ['not_configured', []]]);
  assert.notEqual(noToken.value.hint, noUrl.value.hint);
});

test('P5: kein Treffer und Fehler der Gegenstelle', async () => {
  const none = await same('search_documents', { query: '__empty__' });
  assert.match(String(none.value.note), /^No document matched/);
  assert.equal(none.requests.filter((r) => r.url.includes('id__in=0')).length, 3);
  assert.equal((await same('search_documents', { query: '__500__' })).value.error, 'paperless_error');
});

const json = (value: unknown, status = 200) => (_req: IncomingMessage, res: ServerResponse) => { res.writeHead(status, { 'content-type': 'application/json' }); res.end(JSON.stringify(value)); };
const body = (content: string, type = 'text/event-stream', status = 200) => (_req: IncomingMessage, res: ServerResponse) => { res.writeHead(status, { 'content-type': type }); res.end(content); };
const MARK = '__PAPERLESS_CHAT_METADATA__';

test('P7, P8: Antworten, die nicht wie Paperless aussehen, und gescheiterte Abfragen der Namen', async () => {
  // Adresse mit Unterpfad, Leerraum und Schrägstrichen am Ende.
  await setUrl(` ${odd.url}/archiv// `);
  const HTML = body('<html>Login</html>', 'text/html; charset=utf-8');
  const doc = { id: 7, title: 'Police', created: '2024-01-02T00:00:00', correspondent: 3, document_type: 5, tags: [1], content: 'x' };
  const table: [string, JsonObject, typeof handler, JsonObject][] = [
    ['get_document', { document_id: '7' }, HTML, { error: 'paperless_error' }],
    ['get_document', { document_id: '7' }, json({ detail: 'x' }), { error: 'paperless_error' }],
    ['get_document', { document_id: '7' }, json(doc, 203), { error: 'paperless_error' }],
    ['get_document', { document_id: '7' }, json({}, 403), { error: 'paperless_auth_failed' }],
    ['get_document', { document_id: '7' }, (req, res) => (req.url!.includes('/documents/') ? json(doc) : json({ detail: 'x' }, 500))(req, res), { ok: true, id: '7', created: '2024-01-02', correspondent: undefined, tags: undefined, link: `${odd.url}/archiv/documents/7/details` }],
    ['search_documents', { query: 'x' }, json({ results: [] }, 201), { error: 'paperless_error' }],
    ['search_documents', { query: 'x' }, (req, res) => (req.url!.includes('/documents/') ? json({ count: 9, results: [doc] }) : HTML)(req, res), { ok: true, total: 9, returned: 1 }],
    ['ask_documents', { question: 'x' }, HTML, { error: 'paperless_error' }],
    ['ask_documents', { question: 'x' }, body(` \n${MARK}{"references":[]}`), { error: 'paperless_error' }],
    ['ask_documents', { question: 'x' }, body('AI is required', 'text/plain', 503), { error: 'paperless_error' }],
    ['ask_documents', { question: 'x' }, body(`${'a'.repeat(6001)}${MARK}{"references":[{"title":"ohne Nummer"},{"id":7}]}`), { ok: true, truncated: true, answer: 'a'.repeat(6000), references: [{ id: '7', title: '', link: `${odd.url}/archiv/documents/7/details` }] }],
    ['ask_documents', { question: 'x' }, body(`Antwort${MARK}{"references":`), { ok: true, answer: 'Antwort', truncated: false, references: [] }],
    ['ask_documents', { question: 'x' }, body('Antwort', 'text/event-stream', 201), { ok: true, answer: 'Antwort' }],
  ];
  for (const [i, [name, input, answer, want]] of table.entries()) {
    handler = answer;
    const { value } = await same(name, input, `Zeile ${i + 1}`);
    assert.deepEqual(Object.fromEntries(Object.keys(want).map((k) => [k, value[k]])), want, `Zeile ${i + 1}`);
  }
});

test('P6, P16: Suche zweimal, KI-Frage einmal; ein Abbruch wirkt sofort, auch in der Pause', async () => {
  assert.equal((await same('search_documents', { query: '__reset__' })).requests.length, 2);
  await setUrl(odd.url);
  handler = (req) => { req.socket.destroy(); };
  const asked = await same('ask_documents', { question: 'x' });
  assert.deepEqual([asked.value.error, asked.requests.length], ['paperless_unreachable', 1]);

  for (const [name, input, answer] of [['ask_documents', { question: 'x' }, () => {}], ['search_documents', { query: 'x' }, handler]] as const) {
    handler = answer;
    odd.hits.length = 0;
    const stop = new AbortController();
    const running = bench.result(name, input, await bench.context(OWNER, { signal: stop.signal }));
    const ended = assert.rejects(running);
    await until(() => odd.hits.length === 1, 'Anfrage unterwegs');
    await new Promise((resolve) => { setTimeout(resolve, 100); });
    const started = performance.now();
    stop.abort(new KernError('run', 'stopped'));
    await ended;
    assert.ok(performance.now() - started < 1000, name);
    assert.equal(odd.hits.length, 1, name);
  }
  assert.deepEqual(bench.alerts, []);
});

test('P10: eine Umleitung in ein anderes Ziel im Heimnetz und eine Adresse ohne http werden nie abgerufen', async () => {
  await setUrl(odd.url);
  handler = (_req, res) => { res.writeHead(302, { location: `${foreign.url}/x` }); res.end(); };
  const blocked = await bench.result('search_documents', { query: 'x' });
  await setUrl('dokumente');
  const noScheme = await bench.result('search_documents', { query: 'x' });
  for (const r of [blocked, noScheme]) assert.deepEqual([r.error, String(r.hint).includes('(http_blocked)')], ['paperless_unreachable', true]);
  assert.deepEqual([odd.hits.length, foreign.hits.length], [1, 0]);
});

test('P14: Beschreibung und Felder stehen gleich im Manifest', () => {
  for (const [name, service] of Object.entries(manifest.provides.services)) {
    const { def } = bench.tool(name);
    assert.equal(def.kind, 'read');
    assert.equal(def.description, service.description, name);
    assert.deepEqual(Object.fromEntries(Object.entries(def.fields as Fields).map(([f, d]) => [f, [d.type, d.required === true, d.description]])),
      Object.fromEntries(Object.entries(service.inputs).map(([f, d]) => [f, [d.type, d.required, d.description]])), name);
  }
});

// ---- Ganze Läufe --------------------------------------------------------------------------------------------------
// Die Werkbank beendet ihre Läufe nicht; der Dienst meldete sonst beim Start jeden einzeln als unterbrochen.
const service = async (o: Omit<Parameters<typeof kern>[0], 'db'>) => { await bench.admin.many('DELETE FROM agent.runs'); return kern({ db: bench.db, ...o }); };

test('P11, P12: ein fremder Agent bekommt Adresse und Token, Kind und Unbekannter nicht; das Token steht nirgends', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'kern-paperless-'));
  for (const pkg of ['paperless', 'demo']) mkdirSync(join(dir, pkg));
  for (const part of ['manifest.json', 'kern']) symlinkSync(join(PAPERLESS, part), join(dir, 'paperless', part));
  mkdirSync(join(dir, 'demo', 'kern', 'agents'), { recursive: true });
  writeFileSync(join(dir, 'demo', 'kern', 'package.json'), '{"private":true,"type":"module"}');
  writeFileSync(join(dir, 'demo', 'manifest.json'), JSON.stringify({ name: 'demo', provides: { agents: [{ name: 'demo_agent', router_description: 'x', audience: 'all' }] }, consumes: { services: ['paperless:search_documents'] } }));
  writeFileSync(join(dir, 'demo', 'kern', 'agents', 'demo_agent.ts'), `export default { name: 'demo_agent', usageName: 'agent.demo_agent', model: { configKey: 'demo_agent', effort: 'low', maxTokens: 1024 }, maxIterations: 3,
    memory: null, gates: { packageActive: true, coreOnboarding: true }, context: { agentName: 'demo_agent', manifest: false }, tools: [{ use: 'paperless:search_documents' }] };`);
  const m = await mocks([{ match: 'kern: police', per_run: true, calls: [{ tool: 'tool_search_documents', args: { query: 'Police' } }], final: 'Fertig.' }]);
  const k = await service({ packagesDir: dir, mocks: m, secrets: { PAPERLESS_API_TOKEN: TOKEN }, log });
  try {
    const lines = () => readFileSync(mock.logFile, 'utf8').split('\n').length;
    const results: JsonObject[] = [];
    for (const [chat, asks] of [[OWNER, 4], [PARTNER, 4], [CHILD, 0], [STRANGER, 0]] as const) {
      const start = lines();
      const r = await k.runner.start({ agent: 'demo_agent', task: 'kern: police', chat_id: String(chat), deliver: 'poll' });
      assert.ok(r.status === 'done', JSON.stringify(r));
      assert.equal(lines() - start, asks, `Anfragen für ${chat}`);
      results.push(r.steps[0]!.result as JsonObject);
    }
    assert.deepEqual(results.map((r) => r.ok === true || r.error), [true, true, 'not_permitted', 'not_permitted']);
    const stored = await bench.admin.many("SELECT row_to_json(s)::text AS s FROM agent.run_steps s UNION ALL SELECT row_to_json(r)::text FROM agent.runs r");
    assert.ok(JSON.stringify(stored).includes('Mietvertrag Wohnung'), 'die Schritte sind lesbar');
    assert.ok(rows.some((r) => r.event === 'http_request'), 'das Protokoll läuft mit');
    for (const [where, content] of Object.entries({ Datenbank: stored, Protokoll: [...rows, ...bench.log], Rückgabe: results, Modell: m.modelCalls() })) assert.ok(!JSON.stringify(content).includes(TOKEN), where);
  } finally { await k.stop({ waitMs: 0 }); await m.stop(); }
});

test('P13, P15: der Assistent gleicht dem gebauten, hat genau die Werkzeuge seiner Anweisung und antwortet keinem Kind', async () => {
  bench.sameAgent();
  const agent = bench.registry.agents.get('paperless_assistant')!;
  const instructions = readFileSync(join(PAPERLESS, 'contexts', 'paperless_assistant_instructions.md'), 'utf8');
  assert.deepEqual(agent.tools.map((t) => ('tool' in t ? t.binding.as ?? `tool_${t.tool.name}` : t.agent)).sort(), [...instructions.matchAll(/^- `([a-z_]+)` —/gm)].map((x) => x[1]).sort());
  const m = await mocks();
  const k = await service({ packagesDir: join(REPO, 'packages'), agents: ['paperless_assistant'], mocks: m });
  try {
    assert.deepEqual(await k.runner.start({ agent: 'paperless_assistant', task: 'Finde meinen Mietvertrag', chat_id: String(CHILD), deliver: 'poll' }),
      { status: 'refused', error: 'household_only', output: text('core.dispatch.household_only') });
    assert.deepEqual(m.modelCalls(), []);
  } finally { await k.stop({ waitMs: 0 }); await m.stop(); }
});
