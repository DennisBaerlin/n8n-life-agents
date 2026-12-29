// n8n-Seite der Naht: Der gebaute Vermittler agent.sub_dispatch_agent und der Knopf-Ablauf core.sub_run_tapped laufen hier Knoten für Knoten durch, in der Reihenfolge von n8n (Ausgänge von
// oben nach unten, jeder Zweig zu Ende). Seine Abfragen und Ausdrücke sind echt, die Antworten des Kerns und der Unter-Abläufe gibt der Test vor.
// Ob n8n die Knoten mit diesen Parametern annimmt, belegt nur ein laufendes n8n.
import assert from 'node:assert/strict';
import { readdirSync } from 'node:fs';
import { join } from 'node:path';
import { after, before, test } from 'node:test';
import type { JsonObject, Queryable } from '../src/types.ts';
import { runCode } from './cron_bench.ts';
import { freshDb, household, OWNER, REPO, text } from './helpers.ts';
import { builtWorkflow, evaluate, manifestOf, packagesIn } from './tool_bench.ts';
import type { Items, Node } from './tool_bench.ts';

interface Condition { leftValue: string; rightValue: unknown; operator: JsonObject }
type N8nNode = Node & { onError?: string; retryOnFail?: boolean; executeOnce?: boolean; alwaysOutputData?: boolean; credentials?: Record<string, { name: string }>;
  parameters: { conditions?: { conditions: [Condition, ...Condition[]] }; mode?: string; url?: string; jsonBody?: string; options?: { timeout?: number | string; response?: unknown; waitForSubWorkflow?: boolean };
    workflowId?: { value: string }; workflowInputs?: { value?: Record<string, string>; values?: { name: string }[] } } };
interface Flow { nodes: N8nNode[]; connections: ReturnType<typeof builtWorkflow>['connections']; byName: Map<string, N8nNode> }
const flow = (name: string): Flow => {
  const { nodes, connections } = builtWorkflow('core', name) as Omit<Flow, 'byName'>;
  return { nodes, connections, byName: new Map(nodes.map((n) => [n.name, n])) };
};
const DISPATCH = flow('agent.sub_dispatch_agent');
const { nodes, connections, byName } = DISPATCH;
const kind = (n: N8nNode): string => n.type.replace('n8n-nodes-base.', '');
const https = nodes.filter((n) => kind(n) === 'httpRequest');

let admin: Queryable;
let drop: () => Promise<void>;
const noAnswer = text('core.dispatch.no_answer');
before(async () => {
  ({ admin, drop } = await freshDb());
  await household(admin);
});
after(() => drop?.());

const LOST = 'verbindung weg';
interface Call { to: 'start' | 'collect' | 'service'; url: string; timeout: unknown; body?: JsonObject }
interface Sub { node: string; input: JsonObject }
interface Walk { ran: string[]; calls: Call[]; subs: Sub[]; output: JsonObject[] }
// start, collect: Antwort je Aufruf; die letzte gilt für alle weiteren. agent: Ausgabe von Run agent. fails: dieser Knoten scheitert.
interface Given { start?: Reply[]; collect?: Reply[]; service?: Reply[]; agent?: JsonObject[]; fails?: string }
type Reply = JsonObject | typeof LOST | ((c: Call) => Promise<JsonObject>);
// Ein Start-Knoten gibt nur die Eingaben weiter, die er nennt.
const received = (start: N8nNode, input: JsonObject): JsonObject => Object.fromEntries(start.parameters.workflowInputs!.values!.map(({ name }) => [name, input[name]!]));
const status = (statusCode: number, body?: JsonObject): JsonObject => ({ statusCode, ...(body && { body }) });

async function walk(input: JsonObject, given: Given = {}, { nodes, connections, byName }: Flow = DISPATCH): Promise<Walk> {
  const items: Items = Object.fromEntries(nodes.map((n) => [n.name, null]));
  const w: Walk = { ran: [], calls: [], subs: [], output: [] };
  const runs = new Map<string, number>();
  const answer = async (c: Call): Promise<JsonObject> => {
    const list = given[c.to] ?? assert.fail(`${c.url} war nicht erwartet`);
    const r = list[Math.min(w.calls.filter(({ to }) => to === c.to).length, list.length) - 1]!;
    return r === LOST ? { error: LOST } : typeof r === 'function' ? r(c) : r as JsonObject;
  };
  async function output(n: N8nNode, input: JsonObject[], $runIndex: number): Promise<JsonObject[][]> {
    const p = n.parameters;
    const val = (v: unknown, $json: JsonObject) => (typeof v === 'string' ? evaluate(v, items, { $json, $runIndex, $execution: { id: 'exec-1' } }) : v);
    const each = async (work: (row: JsonObject) => JsonObject | Promise<JsonObject>) => { const out: JsonObject[] = []; for (const row of input) out.push(await work(row)); return [out]; };
    const failed = (message: string): JsonObject => { assert.equal(n.onError, 'continueRegularOutput', `${n.name}: ${message}`); return { error: message }; };
    if (given.fails === n.name) return each(() => failed('ausgefallen'));
    switch (kind(n)) {
      case 'executeWorkflowTrigger': return each((row) => received(n, row));
      case 'wait': assert.deepEqual(p, { amount: 3, unit: 'seconds' }, n.name); return [input];
      case 'if': {
        const [{ leftValue, rightValue, operator }, ...more] = p.conditions!.conditions;
        assert.deepEqual([rightValue, operator, more], [true, { type: 'boolean', operation: 'equals' }, []], n.name);
        const yes = input.map((row) => val(leftValue, row));
        return [true, false].map((side) => input.filter((_, i) => yes[i] === side));
      }
      case 'code': return [runCode(nodes, n.name, input, items)];
      case 'set': return each((row) => Object.fromEntries(p.assignments!.assignments.map((a) => [a.name, val(a.value, row)])) as JsonObject);
      case 'postgres': return each(async (row) => {
        try { return (await admin.one<JsonObject>(p.query!.replace(/^=/, ''), p.options!.queryReplacement ? [val(p.options!.queryReplacement, row)] : []))!; } catch (err) { return failed((err as Error).message); }
      });
      case 'httpRequest': return each((row) => {
        const url = String(val(p.url, row));
        const c: Call = { to: url.endsWith('/runs') ? 'start' : url.endsWith('/services') ? 'service' : 'collect', url, timeout: val(p.options!.timeout, row), ...(p.jsonBody && { body: JSON.parse(String(val(p.jsonBody, row))) as JsonObject }) };
        w.calls.push(c);
        return answer(c);
      });
      case 'executeWorkflow': {
        const values = p.workflowInputs!.value!;
        const waits = p.options?.waitForSubWorkflow !== false;
        // Auf diese zwei darf der Lauf nicht warten: Die Anzeige endet erst mit ihm, und die Meldung an den Owner hielte die Antwort auf.
        assert.equal(waits, !['Show thinking', 'Send kern alarm'].includes(n.name), `${n.name}: wartet ${waits}`);
        for (const row of p.mode === 'each' ? input : input.slice(0, 1)) w.subs.push({ node: n.name, input: Object.fromEntries(Object.entries(values).map(([k, v]) => [k, val(v, row)])) as JsonObject });
        return [n.name === 'Run agent' ? given.agent ?? assert.fail('Run agent war nicht erwartet') : waits ? [] : input];
      }
      default: return assert.fail(`${n.name}: ${n.type} kennt der Test nicht`);
    }
  }
  // Schleife statt Selbstaufruf: 700 Runden Abholen. Oben auf dem Stapel liegt, was als Nächstes läuft.
  const stack: { node: string; input: JsonObject[] }[] = [{ node: 'Start', input: [input] }];
  for (let next = stack.pop(); next; next = stack.pop()) {
    const n = byName.get(next.node)!;
    const nth = runs.get(n.name) ?? 0;
    runs.set(n.name, nth + 1);
    const out = (await output(n, n.executeOnce ? next.input.slice(0, 1) : next.input, nth)).map((rows) => (rows.length || !n.alwaysOutputData ? rows : [{}]));
    items[n.name] = out.find((rows) => rows.length) ?? [];
    w.ran.push(n.name);
    w.output = out[0]!;
    const targets = out.flatMap((rows, i) => (rows.length ? (connections[n.name]?.main?.[i] ?? []).map((t) => ({ node: t.node, input: rows })) : []));
    const [y, x] = [1, 0] as const;
    const at = (t: { node: string }) => byName.get(t.node)!.position;
    stack.push(...targets.sort((a, b) => at(b)[y] - at(a)[y] || at(b)[x] - at(a)[x]));
  }
  if (items['Close thinking lease']) assert.equal([items['Close thinking lease']].flat().length, 1, 'Die Anzeige wird einmal geschlossen, auch bei mehreren Einträgen');
  if (byName.has('Ensure output')) assert.deepEqual([w.ran.at(-1), w.ran.filter((n) => n === 'Ensure output').length], ['Ensure output', 1], `Rückgabe ist die Ausgabe des letzten Knotens: ${w.ran.slice(-6).join(' > ')}`);
  return w;
}

const START = { workflow_id: 'wf-career', package: 'career', agent: 'career_advisor', runtime: '', task: 'Zeig mir neue Stellen', chat_id: String(OWNER), call_depth: '2', thinking: '', audience: 'adults', empty_ok: 'false' };
const KERN = { ...START, runtime: 'kern', workflow_id: '' };
const final = (more: JsonObject): JsonObject => status(200, { ok: true, final: true, state: 'done', output: '', error: null, events: [], ...more });
const pending = status(200, { ok: true, final: false, state: 'running' });
const started = status(202, { ok: true });
const setPackages = (value: string) => admin.many(`UPDATE core.config SET value = $1 WHERE category = 'runtime' AND key = 'kern_packages'`, [value]);

test('Weiche: Manifest vor Einstellung, alles Unklare bleibt in n8n; ohne Kern kein einziger Aufruf dorthin', async () => {
  const via = async (runtime: string) => {
    const w = await walk({ ...START, runtime }, { start: [started], collect: [final({ output: 'aus dem Kern' })], agent: [{ output: 'aus n8n' }] });
    const kern = w.ran.includes('Kern answer');
    assert.equal(w.calls.length > 0, kern);
    assert.deepEqual(w.subs, kern ? [] : [{ node: 'Run agent', input: { task: START.task, chat_id: START.chat_id, call_depth: '2' } }]);
    return w.output[0]!.output;
  };
  assert.equal(evaluate(byName.get('Run agent')!.parameters.workflowId!.value, { Start: START }), START.workflow_id);
  for (const [packages, runtime, from] of [
    ['none', '', 'aus n8n'], ['estate,career', '', 'aus dem Kern'], ['careers', '', 'aus n8n'], ['none', 'kern', 'aus dem Kern'],
  ] as const) {
    await setPackages(packages);
    assert.equal(await via(runtime), from, `${packages} / ${runtime}`);
  }
  await setPackages('none');
  // Fehlende Zeile: core.fn_config_require wirft.
  await admin.many(`UPDATE core.config SET key = 'kern_packages_away' WHERE category = 'runtime' AND key = 'kern_packages'`);
  try { assert.deepEqual([await via(''), await via('kern')], ['aus n8n', 'aus dem Kern']); } finally {
    await admin.many(`UPDATE core.config SET key = 'kern_packages' WHERE category = 'runtime' AND key = 'kern_packages_away'`);
  }
  // Im Graphen, nicht nur in diesem Lauf: Hinter „nein“ liegt kein HTTP-Knoten.
  const seen = new Set<string>();
  const reach = (name: string): void => { if (!seen.has(name)) { seen.add(name); connections[name]?.main?.flat().forEach((t) => t && reach(t.node)); } };
  reach(connections['In kern?']!.main![1]![0]!.node);
  assert.deepEqual([...seen], ['Run agent', 'Close thinking lease', 'Ensure output']);
});

test('Anfragen: Zugang statt Geheimnis im Ablauf, eine Kennung für alle Versuche, nach einem Fehler kurz gefragt; Anzeige zuerst', async () => {
  assert.deepEqual(https.map((n) => n.name), ['Start kern run', 'Collect kern answer']);
  const post = { method: 'POST', authentication: 'genericCredentialType', genericAuthType: 'httpHeaderAuth' };
  for (const [n, want] of [[https[0]!, { ...post, sendBody: true, specifyBody: 'json' }], [https[1]!, post]] as const) {
    // Adresse, Inhalt und Zeitgrenze prüft unten der Lauf.
    const { url: _url, jsonBody: _body, options: { timeout: _timeout, ...options } = {}, ...rest } = n.parameters;
    assert.deepEqual([rest, options], [want, { response: { response: { fullResponse: true, neverError: true, responseFormat: 'autodetect' } } }], n.name);
    assert.deepEqual([n.credentials, n.onError, n.retryOnFail, n.alwaysOutputData], [{ httpHeaderAuth: { id: '__CRED_KERN__', name: 'Kern access' } }, 'continueRegularOutput', undefined, true], n.name);
  }
  const w = await walk({ ...KERN, thinking: 'loop' }, { start: [LOST, status(503), started], collect: [pending, LOST, pending, final({ output: 'Da.' })] });
  const run = w.calls[0]!.body!.run_id;
  assert.match(String(run), /^[0-9a-f-]{36}$/);
  const start = { to: 'start', url: 'http://127.0.0.1:8095/runs', timeout: 10_000, body: { run_id: run, agent: 'career_advisor', task: START.task, chat_id: String(OWNER) } };
  const collect = (wait: number, timeout: number) => ({ to: 'collect', url: `http://127.0.0.1:8095/runs/${run}/collect?wait=${wait}`, timeout });
  assert.deepEqual(w.calls, [start, start, start, collect(25, 40_000), collect(25, 40_000), collect(0, 5_000), collect(25, 40_000)]);
  assert.deepEqual(w.output, [{ output: 'Da.' }]);
  assert.ok(w.ran.indexOf('Show thinking') > 0 && w.ran.indexOf('Show thinking') < w.ran.indexOf('Runtime'));
  const rows = await admin.many('SELECT 1 AS x FROM agent.thinking_lease WHERE chat_id::text = $1', [String(OWNER)]);
  assert.equal(rows.length, 0, 'Anzeige geschlossen');
});

test('Aufgeben: wie oft gefragt wird, je Antwort des Kerns; danach fester Text, und der Owner erfährt den Code', async () => {
  // Ohne Vermerk, sonst hielte die Pause gleicher Meldungen die zweite zurück.
  const lost = async (given: Given) => {
    await admin.many(`DELETE FROM core.notification_state WHERE source = 'kern'`);
    const w = await walk(KERN, given);
    assert.deepEqual(w.output, [{ ok: false, error: 'kern_unreachable', output: noAnswer }]);
    const { input } = w.subs.at(-1)!;
    const [m, ...rest] = JSON.parse(String(input.messages)) as JsonObject[];
    assert.deepEqual([w.subs.length, rest.length, m!.chat_id], [1, 0, String(OWNER)]);
    return [w.calls.filter((c) => c.to === 'start').length, w.calls.filter((c) => c.to === 'collect').length, /: ([a-z_]+)\n/.exec(String(m!.text).split('kern\n')[1]!)?.[1]];
  };
  const err = (code: number, error: string): JsonObject => status(code, { ok: false, error });
  for (const [reply, starts, code] of [
    [LOST, 10, 'kern_unreachable'], [err(500, 'db_unreachable'), 10, 'db_unreachable'], [err(503, 'stopping'), 10, 'stopping'], [status(200), 10, 'kern_unreachable'],
    [status(401), 1, 'kern_unreachable'], [err(404, 'unknown_agent'), 1, 'unknown_agent'], [err(409, 'run_id_conflict'), 1, 'run_id_conflict'],
  ] as const) assert.deepEqual(await lost({ start: [reply] }), [starts, 0, code], `Start ${JSON.stringify(reply)}`);
  // 701: 600 Runden Geduld, dann zählt auch „rechnet noch“ als Fehlversuch.
  for (const [reply, collects, code] of [
    [LOST, 101, 'kern_unreachable'], [err(500, 'db_unreachable'), 101, 'db_unreachable'], [err(503, 'stopping'), 101, 'stopping'], [err(409, 'x_y'), 101, 'x_y'],
    [status(404, { ok: false, reason: 'not_found' }), 1, 'not_found'], [pending, 701, 'kern_unreachable'],
  ] as const) assert.deepEqual(await lost({ start: [started], collect: [reply] }), [1, collects, code], `Abholen ${JSON.stringify(reply)}`);
  // Gleicher Code kurz danach: keine zweite Meldung, die Antwort bleibt.
  const again = await walk(KERN, { start: [started], collect: [pending] });
  assert.deepEqual([again.subs.map((s) => s.input.messages), again.output[0]!.error], [['[]'], 'kern_unreachable']);
});

test('Aufgeben, aber die Datenbank kennt den Lauf: Eine fertige Antwort kommt noch an, ein offener Lauf gilt als verloren', async () => {
  for (const [done, output, by] of [
    [true, { output: 'Doch fertig.' }, 'caller'], [false, { ok: false, error: 'kern_unreachable', output: noAnswer }, 'lost'],
  ] as const) {
    const row = async ({ body }: Call): Promise<JsonObject> => {
      await admin.fn('agent.fn_run_start', { run_id: body!.run_id, kind: 'agent', name: body!.agent, chat_id: body!.chat_id, task: body!.task, deliver: 'poll' });
      if (done) await admin.fn('agent.fn_run_finish', { run_id: body!.run_id, state: 'done', output: 'Doch fertig.' });
      return started;
    };
    const w = await walk(KERN, { start: [row], collect: [LOST] });
    assert.deepEqual(w.output, [output]);
    assert.equal((await admin.one<{ by: string }>('SELECT collected_by AS by FROM agent.runs WHERE run_id = $1', [w.calls[0]!.body!.run_id]))!.by, by);
  }
});

test('Ein Ausfall neben der Antwort ändert sie nicht: Anzeige, Datenbank beim Aufgeben, Meldung an den Owner, Weiter-Karte', async () => {
  const input = { ...KERN, thinking: 'loop' };
  const lost = { given: { start: [started], collect: [LOST] } as Given, want: { ok: false, error: 'kern_unreachable', output: noAnswer } };
  const events = { given: { start: [started], collect: [final({ output: 'Eingerichtet.', events: [{ package: 'career' }] })] } as Given, want: { output: 'Eingerichtet.' } };
  for (const [fails, { given, want }] of [
    ['Open thinking lease', lost], ['Show thinking', lost], ['Read lost run', lost], ['Kern alarm', lost], ['Send kern alarm', lost],
    ['Onboarding progress', events], ['Close thinking lease', events],
  ] as const) {
    const w = await walk(input, { ...given, fails });
    assert.deepEqual([w.ran.includes(fails), w.output], [true, [want]], fails);
  }
});

test('Rückgabe: nur output, ok und error; eine leere Antwort gilt nur beim Berater; über n8n wie bisher', async () => {
  for (const [agent, plain, advisor] of [
    [[{ output: 'Text', note: 1 }], [{ output: 'Text', note: 1 }]],
    [[{ output: ' ' }], [{ output: noAnswer }], [{ output: '' }]],
    [[{ ok: false, error: 'max_call_depth' }], [{ ok: false, error: 'max_call_depth', output: noAnswer }]],
    [[{ output: 'a' }, { output: 'b' }], [{ output: 'a' }, { output: 'b' }]],
  ] as [JsonObject[], JsonObject[], JsonObject[]?][]) {
    assert.deepEqual((await walk(START, { agent })).output, plain);
    assert.deepEqual((await walk({ ...START, empty_ok: 'true' }, { agent })).output, advisor ?? plain);
  }
  for (const [body, plain, advisor] of [
    [{ output: 'Drei Stellen.\nCHOICES Ja | Nein', state: 'done' }, { output: 'Drei Stellen.\nCHOICES Ja | Nein' }],
    [{ output: '' }, { output: noAnswer }, { output: '' }],
    [{ output: 'Erst einrichten.', error: 'core_onboarding_required' }, { ok: false, error: 'core_onboarding_required', output: 'Erst einrichten.' }],
    [{ output: '', error: 'expired' }, { ok: false, error: 'expired', output: noAnswer }],
  ] as [JsonObject, JsonObject, JsonObject?][]) {
    for (const [empty_ok, want] of [['false', plain], ['true', advisor ?? plain]] as const) {
      const w = await walk({ ...KERN, empty_ok }, { start: [started], collect: [final(body)] });
      assert.deepEqual([w.output, w.subs], [[want], []], JSON.stringify([body, empty_ok]));
    }
  }
});

test('Weiter-Karte: ein Aufruf je Ereignis, vor der Antwort, und die Antwort bleibt eine', async () => {
  const w = await walk(KERN, { start: [started], collect: [final({ output: 'Eingerichtet.', events: [{ package: 'career', area_all_skipped: false }, { package: 'core', area_all_skipped: true }] })] });
  const input = (pkg: string, skipped: string) => ({ node: 'Onboarding progress', input: { chat_id: String(OWNER), package: pkg, area_completed_now: 'true', area_all_skipped: skipped } });
  assert.deepEqual([w.subs, w.output], [[input('career', 'false'), input('core', 'true')], [{ output: 'Eingerichtet.' }]]);
});

test('Jeder Aufrufer nennt dem Vermittler Agent und Laufzeit; das Abgabe-Netz reicht den Namen weiter und behält den vollen für die Bindung', () => {
  const files = readdirSync(join(REPO, 'packages', 'core', 'workflows'));
  const agentOf = new Map(packagesIn('n8n').flatMap((p) => readdirSync(join(REPO, 'packages', p, 'workflows'))).map((f) => [f.slice(0, 16), f.slice(17, -5)]));
  const target = files.find((f) => f.endsWith('-agent.sub_dispatch_agent.json'))!.slice(0, 16);
  const [route, next, entry] = ['agent.orchestrator.main_route', 'core.sub_handoff_next', 'agent.sub_dispatch_agent.test_harness'].map((name) => builtWorkflow('core', name).nodes as N8nNode[]) as [N8nNode[], N8nNode[], N8nNode[]];
  const callers = [...route, ...next, ...entry].filter((n) => n.parameters.workflowId?.value === target);
  assert.ok(callers.length > 15, `${callers.length} Aufrufer`);
  const given = { agent: 'career_advisor', runtime: 'kern' };
  const check = { name: given.agent, agent: `agent.${given.agent}`, runtime: given.runtime };
  const items = { Start: received(next.find((n) => n.name === 'Start')!, given), 'Test Webhook': { body: given }, 'Handover check': check, 'Button handover check': check };
  const agentsOf = (pkg: string): string[] => (manifestOf(pkg).provides?.agents ?? []).map((a) => a.name);
  const [passed, moved]: [string[], Set<string>] = [[], new Set()];
  for (const n of [...callers, ...route.filter((r) => r.name.startsWith('Run handoff chain '))]) {
    const v = n.parameters.workflowInputs!.value!;
    assert.ok(v.agent !== undefined && v.runtime !== undefined, n.name);
    // Ein umgezogener Agent hat keinen Ablauf mehr, und ohne 'kern' suchte der Vermittler ihn in n8n.
    if (packagesIn('kern').includes(v.package!)) {
      assert.deepEqual([v.workflow_id, v.runtime, agentsOf(v.package!).includes(v.agent!)], ['', 'kern', true], n.name);
      moved.add(v.agent!);
      continue;
    }
    if (!v.workflow_id!.startsWith('=')) { assert.deepEqual([`agent.${v.agent}`, v.runtime], [agentOf.get(v.workflow_id!), ''], n.name); continue; }
    assert.deepEqual({ agent: evaluate(v.agent, items), runtime: evaluate(v.runtime, items) }, given, n.name);
    passed.push(n.name);
  }
  assert.deepEqual(passed.sort(), ['Button handover run', 'Run agent.sub_dispatch_agent', 'Run handover', 'Run next']);
  assert.deepEqual([...moved].sort(), packagesIn('kern').flatMap(agentsOf).sort(), 'jeder umgezogene Agent hat einen Aufrufer');
  for (const [pkg, target] of [['career', 'career_advisor'], ['estate', 'estate_advisor']] as const) {
    for (const [name, input, before] of [
      ['Handover check', {}, { 'Orchestrator agent': { output: `Das macht die andere Beratung.\nHANDOVER ${target}` } }],
      ['Button handover check', { from_agent: 'agent.finance_advisor', target }, {}],
    ] as [string, JsonObject, Items][]) {
      const [picked] = runCode(route, name, [input], before);
      assert.deepEqual([picked!.net, picked!.agent, picked!.name, picked!.runtime], [true, `agent.${target}`, target, packagesIn('kern').includes(pkg) ? 'kern' : ''], `${name}: ${target}`);
    }
  }
});

const TAPPED = flow('core.sub_run_tapped');
const tappedRun = { service: 'finance:search_price', args: '{"holding_id":7,"step":"search"}', tap: 'm:price_gap:7', chat_id: String(OWNER) };
test('Knopf-Ablauf: fragt mit einer Kennung, bis der Dienst antwortet, sendet genau einmal und gibt den Knopf danach frei', async () => {
  const key = `${OWNER}:${tappedRun.tap}`;
  const failed = text('core.open.run_failed');
  const row = (await admin.one<{ row: JsonObject }>("SELECT core.fn_ui_tpl('core.open.toast_coming') AS row"))!.row;
  const found = `${text('core.open.toast_coming')}\n\n${text('core.open.toast_coming')}`;
  for (const [service, tries, lines] of [
    [[status(200, { ok: true, lines: [row, row] })], 1, found],
    [[LOST, status(503, { ok: false, error: 'stopping' }), status(200, { ok: true, lines: [row, row] })], 3, found],
    [[status(200, { ok: false, error: 'not_permitted' })], 1, failed],
    [[status(404, { ok: false, error: 'not_found' })], 1, failed], [[status(401)], 1, failed], [[LOST], 10, failed], [[status(500, { ok: false, error: 'db_unreachable' })], 10, failed],
  ] as [Reply[], number, string][]) {
    assert.equal((await admin.one<{ ok: boolean }>("SELECT core.fn_morning_reserve('tap_run', $1) AS ok", [key]))!.ok, true, 'Knopf ist frei');
    const w = await walk(tappedRun, { service }, TAPPED);
    const bodies = w.calls.map((c) => c.body!);
    assert.match(String(bodies[0]!.run_id), /^[0-9a-f-]{36}$/);
    assert.deepEqual(w.calls, Array(tries).fill({ to: 'service', url: 'http://127.0.0.1:8095/services', timeout: 330_000, body: { run_id: bodies[0]!.run_id, service: 'finance:search_price', args: { holding_id: 7, step: 'search' }, chat_id: String(OWNER) } }), JSON.stringify(service));
    assert.deepEqual(w.subs.map((s) => [s.node, (JSON.parse(String(s.input.messages)) as JsonObject[]).map((m) => m.text)]), [['Send answer', [lines]]]);
  }
});

test('Knopf-Ablauf: Eine bereitgelegte Frage geht als Frage hinaus; ohne Knopf (Antwort auf die Kurs-Frage) läuft er genauso', async () => {
await admin.many("INSERT INTO core.prompt_kinds (kind, answer_fn, package) VALUES ('kern', 'core.fn_kern_cb', 'core') ON CONFLICT DO NOTHING");
  const { id } = (await admin.one<{ id: string }>(`INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options) VALUES ($1, 'kern_erika', 'agent.rat', 'kern', 'queued', '{}', '[{"key": "yes", "label": "Ja"}]') RETURNING id`, [String(OWNER)]))!;
  const w = await walk({ ...tappedRun, tap: '' }, { service: [status(200, { ok: true, prompt_id: Number(id) })] }, TAPPED);
  assert.deepEqual(w.subs.map((s) => [s.node, s.input.chat_id, s.input.send_next]), [['Send question', String(OWNER), 'true']]);
});
