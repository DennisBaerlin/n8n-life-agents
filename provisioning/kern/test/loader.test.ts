// Lader: Muster-Pakete als Dateien in einem Wegwerf-Ordner, dazu die echten Pakete des Repos.
import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { test } from 'node:test';
import { loadRegistry, withoutTools } from '../src/loader.ts';
import type { AgentDef, Json, JsonObject, LoadedAgent, LoadedBinding, LogFields, Registry } from '../src/types.ts';

const REPO = process.env.KERN_REPO ?? '/repo';
const read = (fields = '{}') => `export default { kind: 'read', description: 'd', fields: ${fields}, run: async () => ({}) };`;
const write = (more = '') => `export default { kind: 'write', description: 'd', action: 'a', fields: {}, write: { fn: 'demo.fn_x', role: 'host' }, params: () => ({}), card: () => ({}), result: (r) => r, ${more} };`;
const action = `export default { kind: 'action', description: 'd', noCard: 'grund', fields: {}, write: { fn: 'demo.fn_x', role: 'host' }, params: () => ({}), result: (r) => r };`;
const send = (more = '') => `export default { kind: 'send', description: 'd', action: 'a', fields: {}, params: () => ({}), card: () => ({}), send: async () => ({}), ${more} };`;
const sendNow = (more = '') => `export default { kind: 'send_now', description: 'd', noCard: 'grund', fields: {}, run: async () => ({}), ${more} };`;
const cron = (more = '') => `export default { scheduleKey: 's', enableKey: 'e', timeoutS: 5, run: async () => ({}), ${more} };`;
const agent = (name: string, tools: string, more = '') => `export default { name: '${name}', usageName: 'u', model: { configKey: 'm', effort: 'low', maxTokens: 10 }, maxIterations: 3,
  memory: null, gates: { packageActive: true, coreOnboarding: false }, context: { agentName: 'x', manifest: false }, tools: ${tools}, ${more} };`;

const manifest = (more: JsonObject = {}): JsonObject => ({
  provides: { agents: [{ name: 'a1', router_description: 'Agent one' }] },
  config: { schedule: { s: { value: '0 6 * * *' } }, cron_enable: { e: { value: 'true' } } },
  approval_matrix: { _comment: 'x', 'agent.demo.tool_w': { tier: 'owner_info' } }, ...more,
});

async function load(packages: Record<string, { manifest: JsonObject; files?: Record<string, string> }>, installed?: ReadonlySet<string>, built?: Parameters<typeof loadRegistry>[0]['built']): Promise<{ registry: Registry; logs: LogFields[]; problems: Record<string, string> }> {
  const dir = mkdtempSync(join(tmpdir(), 'kern-pkg-'));
  for (const [pkg, { manifest: m, files = {} }] of Object.entries(packages)) {
    for (const [file, content] of Object.entries({ 'manifest.json': JSON.stringify(m), 'kern/package.json': '{"private":true,"type":"module"}', ...files })) {
      mkdirSync(dirname(join(dir, pkg, file)), { recursive: true });
      writeFileSync(join(dir, pkg, file), content);
    }
  }
  const logs: LogFields[] = [];
  const registry = await loadRegistry({ packagesDir: dir, installed, built, log: (event, f = {}) => { assert.equal(event, 'definition_problem'); logs.push(f); } });
  return { registry, logs, problems: Object.fromEntries(registry.problems.map((p) => [p.where, p.problem])) };
}
const demo = (files: Record<string, string>, m = manifest()) => load({ demo: { manifest: m, files } });

test('Ein gutes Paket: Schlüssel, Workflow-Name, Stufe, Bindungen in Reihenfolge', async () => {
  const { registry, problems } = await demo({
    'kern/tools/w.ts': write(), 'kern/tools/r.ts': read(), 'kern/tools/act.ts': action, 'kern/crons/daily.ts': cron(), 'kern/lib/helfer.ts': 'throw new Error();',
    'kern/agents/a1.ts': agent('a1', "[{ use: 'demo:w' }, { use: 'demo:r', as: 'lesen' }]"),
  });
  assert.deepEqual(problems, {});
  const w = registry.tools.get('demo:w')!;
  assert.deepEqual([w.workflow, w.tier, w.package, w.name], ['agent.demo.tool_w', 'owner_info', 'demo', 'w']);
  assert.equal(registry.tools.get('demo:act')!.tier, null);
  assert.deepEqual([...registry.crons.keys()], ['demo.daily']);
  const a = registry.agents.get('a1')!;
  assert.deepEqual([a.routerDescription, a.audience, a.tools.map((t) => (t as LoadedBinding).tool.key)], ['Agent one', 'adults', ['demo:w', 'demo:r']]);
});

test('Jedes Problem schaltet nur sein Teil ab und steht im Protokoll', async () => {
  const { registry, problems, logs } = await demo({
    'kern/tools/good.ts': read(),
    'kern/tools/Bad.ts': read(), 'kern/tools/leer.ts': 'export const x = 1;', 'kern/tools/kaputt.ts': 'export default {;', 'kern/tools/wirft.ts': "throw new TypeError('innen');",
    'kern/tools/falsch.ts': cron(), 'kern/tools/nocard.ts': write(), 'kern/tools/feld.ts': read("{ a: { type: 'date', description: 'd' } }"),
    'kern/tools/vorgabe.ts': read("{ a: { type: 'number', default: '5', description: 'd' } }"), 'kern/tools/wahl.ts': read("{ a: { type: 'string', enum: ['x'], default: 'y', description: 'd' } }"),
    'kern/tools/pflicht.ts': read("{ a: { type: 'string', required: true, default: 'y', description: 'd' } }"),
    'kern/tools/fremd.ts': write().replace("role: 'host'", "role: 'finance_rw'"), 'kern/tools/sql.ts': action.replace('demo.fn_x', 'DELETE'),
    'kern/crons/ohne.ts': cron("scheduleKey: 'gibtsnicht'"), 'kern/crons/schalter.ts': cron("enableKey: 'gibtsnicht'"), 'kern/crons/immer.ts': cron('enableKey: null'), 'kern/crons/tool.ts': read(),
    'kern/agents/a1.ts': agent('a1', "[{ use: 'demo:good' }]"), 'kern/agents/unbekannt.ts': agent('unbekannt', '[]'), 'kern/agents/name.ts': agent('anders', '[]'), 'kern/agents/tool.ts': read(),
  });
  assert.deepEqual(problems, {
    'demo/tools/Bad.ts': 'file_name_invalid', 'demo/tools/leer.ts': 'default_export_missing', 'demo/tools/kaputt.ts': 'import_failed: SyntaxError', 'demo/tools/wirft.ts': 'import_failed: TypeError',
    'demo/tools/falsch.ts': 'kind_does_not_match_folder', 'demo/tools/nocard.ts': 'write_without_approval_tier', 'demo/tools/feld.ts': 'field_invalid: a',
    'demo/tools/vorgabe.ts': 'field_default_invalid: a', 'demo/tools/wahl.ts': 'field_default_invalid: a', 'demo/tools/pflicht.ts': 'field_default_invalid: a',
    'demo/tools/fremd.ts': 'write_role_of_other_package', 'demo/tools/sql.ts': 'write_fn_invalid',
    'demo/crons/ohne.ts': 'schedule_not_in_config', 'demo/crons/schalter.ts': 'enable_key_not_in_config', 'demo/crons/tool.ts': 'kind_does_not_match_folder',
    'demo/agents/unbekannt.ts': 'agent_not_in_manifest', 'demo/agents/name.ts': 'agent_name_is_not_file_name', 'demo/agents/tool.ts': 'kind_does_not_match_folder',
  });
  assert.deepEqual([[...registry.tools.keys()], [...registry.agents.keys()], [...registry.crons.keys()]], [['demo:good'], ['a1'], ['demo.immer']]);
  assert.equal(logs.length, registry.problems.length);
});

test('Dienst hinter einem Knopf: nur mit Zeitgrenze und unter dem Namen aus dem Manifest', async () => {
  const service = (more = '') => `export default { timeoutS: 5, run: async () => ({}), ${more} };`;
  const provides = { agents: [], services: { find: { workflow: 'agent.demo.sub_find' }, anders: { workflow: 'agent.demo.tool_anders' }, ewig: { workflow: 'agent.demo.sub_ewig' }, falsch: { workflow: 'agent.demo.sub_falsch' } } };
  const { registry, problems } = await demo({
    'kern/services/find.ts': service(), 'kern/services/anders.ts': service(), 'kern/services/fremd.ts': service(), 'kern/services/ewig.ts': service('timeoutS: 0'), 'kern/services/falsch.ts': read(),
  }, manifest({ provides }));
  assert.deepEqual([...registry.services].map(([key, s]) => [key, s.package, s.name]), [['demo:find', 'demo', 'find']]);
  assert.deepEqual(Object.entries(problems).map(([where, problem]) => [where.match(/(\w+)(\.ts)?$/)![1], problem]).sort(),
    [['anders', 'service_not_in_manifest'], ['ewig', 'timeout_invalid'], ['falsch', 'kind_does_not_match_folder'], ['fremd', 'service_not_in_manifest']]);
});

test('Stufe und Aufräumen: was die Karte unsicher machte, lädt nicht', async () => {
  const tiers = manifest({ approval_matrix: { 'agent.demo.tool_w': { tier: 'jeder' }, 'agent.demo.tool_r': { tier: 'self' }, 'agent.demo.tool_c': { tier: 'self' }, 'agent.demo.tool_d': { tier: 'self' }, 'agent.demo.tool_ok': { tier: 'self' } } });
  const { registry, problems } = await demo({ 'kern/tools/w.ts': write(), 'kern/tools/r.ts': read(), 'kern/tools/c.ts': write("cancel: { release: 'x' }"), 'kern/tools/d.ts': write('cancel: 1'), 'kern/tools/ok.ts': write('cancel: { release: () => null }') }, tiers);
  assert.deepEqual(problems, { 'demo/tools/w.ts': 'approval_tier_unknown', 'demo/tools/r.ts': 'read_tool_with_approval_tier', 'demo/tools/c.ts': 'cancel_invalid', 'demo/tools/d.ts': 'cancel_invalid' });
  assert.deepEqual([...registry.tools.keys()], ['demo:ok']);
});

test('Zielgruppe eines Agenten: nur bekannte Wörter', async () => {
  const m = manifest({ provides: { agents: [{ name: 'a1', audience: 'alle' }] } });
  const { registry, problems } = await demo({ 'kern/agents/a1.ts': agent('a1', '[]') }, m);
  assert.deepEqual([problems, registry.agents.size], [{ 'demo/agents/a1.ts': 'audience_unknown' }, 0]);
});

test('action mit Stufe ist ungültig', async () => {
  assert.deepEqual((await demo({ 'kern/tools/w.ts': action })).problems, { 'demo/tools/w.ts': 'action_with_approval_tier' });
});

test('Form „senden“: nur mit Stufe, mit Karte und mit send', async () => {
  const tiers = manifest({ approval_matrix: Object.fromEntries(['w', 's1', 's2', 's3', 's4'].map((n) => [`agent.demo.tool_${n}`, { tier: 'self' }])) });
  const { registry, problems } = await demo({ 'kern/tools/w.ts': send(), 'kern/tools/ohne.ts': send(), 'kern/tools/s1.ts': send('send: 1'), 'kern/tools/s2.ts': send('card: undefined'), 'kern/tools/s3.ts': send('cancel: 1'), 'kern/tools/s4.ts': send("action: ''") }, tiers);
  assert.deepEqual(problems, { 'demo/tools/ohne.ts': 'send_without_approval_tier', 'demo/tools/s1.ts': 'params_or_send_missing', 'demo/tools/s2.ts': 'action_or_card_missing', 'demo/tools/s3.ts': 'cancel_invalid', 'demo/tools/s4.ts': 'action_or_card_missing' });
  assert.deepEqual([[...registry.tools.keys()], registry.tools.get('demo:w')!.tier], [['demo:w'], 'self']);
});

test('Form „sofort senden“: nur ohne Stufe, mit Grund und mit run', async () => {
  const { registry, problems } = await demo({ 'kern/tools/gut.ts': sendNow(), 'kern/tools/w.ts': sendNow(), 'kern/tools/grund.ts': sendNow("noCard: ' '"), 'kern/tools/ohne.ts': sendNow('run: undefined') });
  assert.deepEqual(problems, { 'demo/tools/w.ts': 'send_now_with_approval_tier', 'demo/tools/grund.ts': 'no_card_reason_missing', 'demo/tools/ohne.ts': 'run_missing' });
  assert.deepEqual([[...registry.tools.keys()], registry.tools.get('demo:gut')!.tier], [['demo:gut'], null]);
});

test('rejected und die Rolle eines Lese-Werkzeugs werden geprüft', async () => {
  const { problems } = await demo({ 'kern/tools/w.ts': write("rejected: 'x'"), 'kern/tools/gut.ts': `${read().slice(0, -2)}, role: 'demo_ro' };`, 'kern/tools/rw.ts': `${read().slice(0, -2)}, role: 'demo_rw' };` });
  assert.deepEqual(problems, { 'demo/tools/w.ts': 'params_or_result_missing', 'demo/tools/rw.ts': 'read_role_invalid' });
});

test('Zusätze der Karte, zweite Schreib-Funktion und zweite Karte werden geprüft', async () => {
  const cases: [string, string | undefined][] = [
    ["cancel: { extra: () => ({}), adjustAskMore: ' Mehr.' }, alsoWrites: ['demo.fn_y'], next: () => null", undefined],
    ['cancel: { extra: 1 }', 'cancel_invalid'], ["cancel: { adjustAskMore: ' ' }", 'cancel_invalid'],
    ["alsoWrites: 'demo.fn_y'", 'also_writes_invalid'], ["alsoWrites: ['DELETE']", 'also_writes_invalid'], ['next: 1', 'next_invalid'],
  ];
  for (const [more, problem] of cases) assert.deepEqual((await demo({ 'kern/tools/w.ts': write(more) })).problems, problem ? { 'demo/tools/w.ts': problem } : {}, more);
});

test('Zugangsdaten: die Namen aus dem Manifest, je Paket getrennt', async () => {
  const env = { DEMO_KEY: { field: 'k', secret: true }, DEMO_ID: { field: 'i' } };
  const { registry, problems } = await load({
    demo: { manifest: manifest({ credentials: { _comment: 'Text', eins: { env }, zwei: { env: { DEMO_MORE: {} } }, ohne: {}, _alt: { env: { DEMO_OLD: {} } } } as unknown as Json }) },
    still: { manifest: {} },
  });
  assert.deepEqual(problems, {});
  assert.deepEqual([[...registry.secrets.get('demo')!].sort(), registry.secrets.get('still')!.size, registry.secrets.size], [['DEMO_ID', 'DEMO_KEY', 'DEMO_MORE'], 0, 2]);
});

test('Enge Fassung ohne Haushalts-Sicht: nur Werkzeuge, die der Agent hat', async () => {
  const m = manifest({ provides: { agents: [{ name: 'a1', router_description: 'r', audience: 'all' }, { name: 'unter', router_description: 'r' }] } });
  const go = async (narrow: string) => (await demo({ 'kern/tools/r.ts': read(), 'kern/agents/unter.ts': agent('unter', '[]'),
    'kern/agents/a1.ts': agent('a1', "[{ use: 'demo:r' }, { use: 'demo:r', as: 'lesen' }, { agent: 'unter' }]", `noHousehold: ${narrow}`) }, m)).problems;
  assert.deepEqual(await go("{ tools: ['lesen', 'Call_agent_unter'], maxIterations: 2 }"), {});
  assert.deepEqual(await go('{ tools: [], maxIterations: 1 }'), {});
  for (const [narrow, problem] of [
    // Der Name beim Modell zählt, nicht der Schlüssel der Datei.
    ["{ tools: ['demo:r'], maxIterations: 2 }", 'no_household_unknown_tool: demo:r'], ["{ tools: ['tool_weg'], maxIterations: 2 }", 'no_household_unknown_tool: tool_weg'],
    ["{ tools: ['lesen'], maxIterations: 0 }", 'no_household_invalid'], ["{ tools: ['lesen'] }", 'no_household_invalid'], ["{ tools: 'lesen', maxIterations: 2 }", 'no_household_invalid'], ['true', 'no_household_invalid'], ['null', 'no_household_invalid'],
  ] as const) assert.deepEqual(await go(narrow), { 'demo/agents/a1.ts': problem }, narrow);
});

test('Agent: jede falsche Bindung verhindert das Laden', async () => {
  const many = Object.fromEntries(Array.from({ length: 21 }, (_, i) => [`kern/tools/t${i}.ts`, read()]));
  const optional = `{${Array.from({ length: 25 }, (_, i) => `f${i}: { type: 'string', description: 'd' }`).join(',')}}`;
  const cases: [string, string, string?][] = [
    ["[{ use: 'demo:fehlt' }]", 'tool_missing: demo:fehlt'],
    ["[{ use: 'demo:r' }, { use: 'demo:r' }]", 'tool_name_twice: tool_r'],
    ["[{ use: 'demo:r', as: 'mit leer' }]", 'tool_name_invalid: mit leer'],
    ["[{ use: 'demo:r', fixed: { x: 1 } }]", 'unknown_field: demo:r.x'],
    ["[{ use: 'demo:r', fieldHints: { y: 'h' } }]", 'unknown_field: demo:r.y'],
    ["[{ use: 'demo:r', must: ['z'] }]", 'unknown_field: demo:r.z'],
    ["[{ use: 'core:web' }]", 'service_not_in_consumes: core:web'],
    ["[{ agent: 'weg' }]", 'tool_missing: weg'],
    [`[${Array.from({ length: 21 }, (_, i) => `{ use: 'demo:t${i}' }`)}]`, 'strict_tools_over_limit', 'strictTools: true'],
    ["[{ use: 'demo:viel' }]", 'strict_tools_over_limit', 'strictTools: true'],
    ['[]', 'max_iterations_invalid', 'maxIterations: 0'],
    ['[]', 'model_invalid', "model: { configKey: 'm', effort: 'max', maxTokens: 1 }"],
    ['[]', 'memory_invalid', "memory: { name: 'x; DROP', turns: 1 }"],
  ];
  for (const [tools, problem, more] of cases) {
    const { problems } = await demo({ 'kern/tools/r.ts': read(), 'kern/tools/viel.ts': read(optional), ...many, 'kern/agents/a1.ts': agent('a1', tools, more) });
    assert.deepEqual(problems, { 'demo/agents/a1.ts': problem }, tools);
  }
  // Ein festgesetztes Feld zählt für die Grenze nicht mit.
  const { problems } = await demo({ 'kern/tools/viel.ts': read(optional), 'kern/agents/a1.ts': agent('a1', "[{ use: 'demo:viel', fixed: { f0: 'x' } }]", 'strictTools: true') });
  assert.deepEqual(problems, {});
});

test('Verteiler: fällt ein Unter-Agent weg, fällt er über alle Ebenen mit', async () => {
  const m = manifest({ provides: { agents: ['oben', 'mitte', 'unten', 'frei', 'stumm'].map((name) => ({ name, ...(name === 'frei' ? {} : { router_description: 'r' }), ...(name === 'oben' ? { audience: 'all' } : {}) })) } });
  const files = { 'kern/agents/oben.ts': agent('oben', "[{ agent: 'mitte' }]"), 'kern/agents/mitte.ts': agent('mitte', "[{ agent: 'unten' }]"), 'kern/agents/frei.ts': agent('frei', '[]'), 'kern/agents/stumm.ts': agent('stumm', "[{ agent: 'frei' }]") };
  const bad = await demo({ ...files, 'kern/agents/unten.ts': agent('unten', "[{ use: 'demo:weg' }]") }, m);
  assert.deepEqual([...bad.registry.agents.keys()], ['frei']);
  assert.equal(bad.problems['demo/agents/stumm.ts'], 'router_description_missing: frei');
  const good = await demo({ ...files, 'kern/agents/unten.ts': agent('unten', '[]') }, m);
  assert.deepEqual([...good.registry.agents.keys()].sort(), ['frei', 'mitte', 'oben', 'unten']);
  assert.equal(good.registry.agents.get('oben')!.audience, 'all');
});

test('Core-Werkzeug: Name aus dem Manifest, Alias über provides.services, Nennung in consumes', async () => {
  const core = {
    manifest: { provides: { services: { web: 'agent.tool_web_search', other: 'core.sub_x' } }, approval_matrix: { 'agent.guide.tool_invite': { tier: 'owner_only' }, 'agent.tool_twice': { tier: 'self' }, 'agent.guide.tool_twice': { tier: 'self' } } },
    files: { 'kern/tools/web_search.ts': read(), 'kern/tools/invite.ts': write(), 'kern/tools/twice.ts': write(), 'kern/tools/plain.ts': read() },
  };
  const m = manifest({ consumes: { services: ['core:web', 'core:other'] } });
  const { registry, problems } = await load({ core, demo: { manifest: m, files: { 'kern/agents/a1.ts': agent('a1', "[{ use: 'core:web' }]") } } });
  assert.deepEqual(problems, { 'core/tools/twice.ts': 'workflow_name_ambiguous' });
  assert.deepEqual([registry.tools.get('core:invite')!.workflow, registry.tools.get('core:invite')!.tier, registry.tools.get('core:plain')!.workflow], ['agent.guide.tool_invite', 'owner_only', 'agent.tool_plain']);
  assert.equal((registry.agents.get('a1')!.tools[0] as LoadedBinding).tool.key, 'core:web_search');
  const sub = await load({ core, demo: { manifest: m, files: { 'kern/agents/a1.ts': agent('a1', "[{ use: 'core:other' }]") } } });
  assert.equal(sub.problems['demo/agents/a1.ts'], 'tool_missing: core:other');
});

test('Fremder Dienst: Texte und Felder aus dem Manifest des Anbieters, die Registry behält die der Datei', async () => {
  const service = (inputs: JsonObject) => ({ provides: { services: { find: { workflow: 'agent.docs.tool_search', permission: 'adults_only', description: 'From the manifest', inputs } } } });
  const files = { 'kern/tools/search.ts': read("{ q: { type: 'string', required: true, description: 'own' }, n: { type: 'integer', description: 'own' }, intern: { type: 'string', description: 'own' } }") };
  const m = manifest({ consumes: { services: ['docs:find'] } });
  const go = (inputs: JsonObject, tools = "[{ use: 'docs:find' }]") => load({ docs: { manifest: service(inputs), files }, demo: { manifest: m, files: { 'kern/agents/a1.ts': agent('a1', tools) } } });

  const q = { type: 'string', required: true, description: 'Query' };
  const { registry, problems } = await go({ q, n: { type: 'number', required: false, description: 'Count' } });
  assert.deepEqual(problems, {});
  const { tool } = registry.agents.get('a1')!.tools[0] as LoadedBinding;
  assert.deepEqual([tool.key, tool.def.description, Object.keys(tool.def.fields), tool.def.fields.q.description, tool.def.fields.n.required], ['docs:search', 'From the manifest', ['q', 'n'], 'Query', undefined]);
  assert.equal(registry.tools.get('docs:search')!.def.description, 'd');

  assert.equal((await go({ q, x: q })).problems['demo/agents/a1.ts'], 'service_input_invalid: docs:find.x');
  assert.equal((await go({ q: { ...q, type: 'boolean' } })).problems['demo/agents/a1.ts'], 'service_input_invalid: docs:find.q');
  // Eine Vorgabe nennen Werkzeug und Vertrag gleich; ohne das Feld im Vertrag käme sie nie an.
  const limited = { 'kern/tools/search.ts': read("{ n: { type: 'number', default: 5, description: 'own' } }") };
  const n = { type: 'number', description: 'Count' };
  for (const [inputs, problem] of [[{ n: { ...n, default: 5 } }, undefined], [{ n }, 'service_input_invalid: docs:find.n'], [{ n: { ...n, default: 6 } }, 'service_input_invalid: docs:find.n'], [{}, 'service_input_missing: docs:find.n']] as [JsonObject, string | undefined][]) {
    const { problems: found } = await load({ docs: { manifest: service(inputs), files: limited }, demo: { manifest: m, files: { 'kern/agents/a1.ts': agent('a1', "[{ use: 'docs:find' }]") } } });
    assert.equal(found['demo/agents/a1.ts'], problem);
  }
  assert.equal((await go({ q: { ...q, required: false } })).problems['demo/agents/a1.ts'], 'service_input_missing: docs:find.q');
  // Der Dienst zeigt auf einen anderen Workflow als das gleichnamige Werkzeug.
  const other = service({ q }) as { provides: { services: { find: JsonObject } } };
  other.provides.services.find.workflow = 'agent.other.tool_search';
  const moved = await load({ docs: { manifest: other as unknown as JsonObject, files }, demo: { manifest: m, files: { 'kern/agents/a1.ts': agent('a1', "[{ use: 'docs:find' }]") } } });
  assert.equal(moved.problems['demo/agents/a1.ts'], 'tool_missing: docs:find');
  assert.equal((await go({ q }, "[{ use: 'docs:search' }]")).problems['demo/agents/a1.ts'], 'service_not_in_consumes: docs:search');
});

test('Nicht installiertes Paket: weder Agent noch Zeitplan und kein Problem; seine Werkzeuge bleiben für fremde Agenten', async () => {
  const inputs = { q: { type: 'string', required: true, description: 'Query' } };
  const docs = {
    manifest: manifest({ provides: { agents: [{ name: 'a2' }], services: { find: { workflow: 'agent.docs.tool_search', permission: 'adults_only', description: 'd', inputs } } }, approval_matrix: {} }),
    // Ohne Paket wird die kaputte Zeitplan-Datei nicht einmal gelesen.
    files: { 'kern/tools/search.ts': read("{ q: { type: 'string', required: true, description: 'own' } }"), 'kern/agents/a2.ts': agent('a2', '[]'), 'kern/crons/daily.ts': cron(), 'kern/crons/kaputt.ts': 'export default {;' },
  };
  const all = { docs, demo: { manifest: manifest({ consumes: { services: ['docs:find'] } }), files: { 'kern/agents/a1.ts': agent('a1', "[{ use: 'docs:find' }]"), 'kern/crons/daily.ts': cron() } } };
  for (const [installed, agents, crons, broken] of [
    [new Set(['demo']), ['a1'], ['demo.daily'], {}],
    [new Set(['demo', 'docs']), ['a1', 'a2'], ['demo.daily', 'docs.daily'], { 'docs/crons/kaputt.ts': 'import_failed: SyntaxError' }],
    [new Set<string>(), [], [], {}],
  ] as const) {
    const { registry, problems } = await load(all, installed);
    assert.deepEqual([[...registry.agents.keys()].sort(), [...registry.crons.keys()].sort(), problems, [...registry.tools.keys()]], [agents, crons, broken, ['docs:search']]);
  }
});

test('Unlesbares Manifest schaltet nur sein Paket ab', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'kern-pkg-'));
  mkdirSync(join(dir, 'ohne_manifest')); mkdirSync(join(dir, 'kaputt')); writeFileSync(join(dir, 'kaputt', 'manifest.json'), '{');
  const quiet = () => {};
  assert.deepEqual((await loadRegistry({ packagesDir: dir, log: quiet })).problems, [{ where: 'kaputt', problem: 'manifest_unreadable' }]);
  assert.deepEqual((await loadRegistry({ packagesDir: dir, packages: ['gibtsnicht'], log: quiet })).problems, [{ where: 'gibtsnicht', problem: 'manifest_unreadable' }]);
});

test('Nachträglich gesperrte Werkzeuge nehmen ihre Agenten mit', async () => {
  const m = manifest({ provides: { agents: [{ name: 'a1', router_description: 'r' }, { name: 'top' }, { name: 'frei' }] } });
  const { registry } = await demo({ 'kern/tools/w.ts': write(), 'kern/agents/a1.ts': agent('a1', "[{ use: 'demo:w' }]"), 'kern/agents/top.ts': agent('top', "[{ agent: 'a1' }]"), 'kern/agents/frei.ts': agent('frei', '[]') }, m);
  const cut = withoutTools(registry, new Map([['demo:w', 'role_login_missing']]), () => {});
  assert.deepEqual([[...cut.agents.keys()], cut.tools.size], [['frei'], 0]);
  assert.deepEqual(cut.problems.map((p) => p.problem), ['role_login_missing', 'tool_missing: demo:w', 'tool_missing: a1']);
  assert.equal(withoutTools(registry, new Map(), () => {}), registry);
  assert.equal(cut.secrets, registry.secrets);
});

test('Im Speicher gebauter Verteiler: geprüft wie eine Datei; ein fehlender Unter-Agent kostet nur seine Bindung', async () => {
  const m = manifest({ provides: { agents: ['top', 'a1', 'a2', 'weg'].map((name) => ({ name, router_description: 'r' })) } });
  const files = { 'kern/tools/w.ts': write(), 'kern/agents/a1.ts': agent('a1', '[]'), 'kern/agents/a2.ts': agent('a2', "[{ use: 'demo:w' }]") };
  const def = { name: 'top', usageName: 'u', model: { configKey: 'm', effort: 'low', maxTokens: 10 }, maxIterations: 3, memory: null, gates: { packageActive: false, coreOnboarding: false },
    context: { agentName: 'x', manifest: false }, tools: [{ agent: 'a1' }, { agent: 'a2' }, { agent: 'weg' }] } satisfies AgentDef;
  const build = (change: object = {}) => load({ demo: { manifest: m, files } }, undefined, [{ package: 'demo', audience: 'all', def: { ...def, ...change } as AgentDef }]);
  const { registry, problems } = await build();
  const bound = (r: Registry): string[] => r.agents.get('top')!.tools.map((x) => ('agent' in x ? x.agent : ''));
  assert.deepEqual([bound(registry), registry.agents.get('top')!.audience, problems], [['a1', 'a2'], 'all', { 'demo/agents/top.ts': 'tool_missing: weg' }]);
  const cut = withoutTools(registry, new Map([['demo:w', 'role_login_missing']]), () => {});
  assert.deepEqual([[...cut.agents.keys()].sort(), bound(cut)], [['a1', 'top'], ['a1']]);
  for (const [change, problem] of [[{ name: 'fremd' }, 'agent_not_in_manifest'], [{ name: 'a1' }, 'agent_name_taken'], [{ usageName: '' }, 'usage_name_missing'], [{ afterLoop: 'x' }, 'loop_hook_invalid'], [{ onLoopFailure: 'weiter' }, 'loop_hook_invalid']] as const) {
    const bad = await build(change);
    assert.deepEqual([bad.registry.agents.has('top'), Object.values(bad.problems)], [false, [problem]], problem);
  }
});

test('Echte Pakete: laden ohne Problem, die career-Muster sind da', async () => {
  const registry = await loadRegistry({ packagesDir: join(REPO, 'packages'), log: () => {} });
  assert.deepEqual(registry.problems, []);
  assert.deepEqual([registry.tools.get('career:record_job_match')!.tier, registry.tools.get('career:read_job_matches')!.tier], ['owner_info', null]);
  assert.ok(registry.crons.has('career.refresh_market_signals'));
  const names = (pkg: string): string[] => [...registry.secrets.get(pkg)!].sort();
  assert.deepEqual([names('career'), names('paperless'), names('finance')], [['ADZUNA_APP_ID', 'ADZUNA_APP_KEY', 'JSEARCH_API_KEY'], ['PAPERLESS_API_TOKEN'], []]);
});

test('Muster-Paket der Tests lädt ohne Problem', async () => {
  const registry = await loadRegistry({ packagesDir: join(import.meta.dirname, 'fixtures', 'packages'), log: () => {} });
  assert.deepEqual(registry.problems, []);
  const names = (a: LoadedAgent): string[] => a.tools.map((t) => ('tool' in t ? t.tool.key : t.agent));
  assert.ok(names(registry.agents.get('demo_router')!).includes('demo_svc:lookup'));
  assert.deepEqual([registry.agents.get('demo_router')!.audience, registry.agents.get('demo_agent')!.audience], ['all', 'adults']);
  assert.ok((registry.agents.get('demo_agent')!.def as AgentDef).name);
});
