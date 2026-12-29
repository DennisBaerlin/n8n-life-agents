// Abgleich-Wächter: Solange ein Paket noch in n8n läuft, ändert sich dort weiter, was der Kern schon nachgebaut hat. Je Kern-Datei stehen in
// fixtures/source_state.json ihre Quellen im gebauten n8n-Ablauf, "<Ablauf>" oder "<Ablauf>#<Knoten>", mit Prüfsumme. Wird der Test rot:
// die Änderung in der genannten Datei nachziehen, dann die Zeile durch die ausgegebene ersetzen. Neue Kern-Datei: Zeile mit leeren Summen
// eintragen, der Test nennt sie. Eine Datei in provisioning/kern/src braucht eine Zeile mit jedem gebauten Ablauf, den sie nennt. Von einem
// umgezogenen Paket gilt das nur noch für Abläufe, die es gibt (Dienste aus provides.services bleiben in n8n); sonst schützen feste Werte in
// seinen eigenen Tests.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { join, posix } from 'node:path';
import type { Json, JsonObject } from '../src/types.ts';
import { REPO } from './helpers.ts';
import { packagesIn } from './tool_bench.ts';

type State = Record<string, Record<string, string>>;
interface Node { name: string; type: string; parameters: JsonObject; [key: string]: Json }
interface Workflow { id: string; name: string; pkg: string; nodes: Node[]; connections: JsonObject; settings: JsonObject }

const STATE = JSON.parse(readFileSync(join(import.meta.dirname, 'fixtures', 'source_state.json'), 'utf8')) as State;
const list = (dir: string): string[] => (existsSync(join(REPO, dir)) ? readdirSync(join(REPO, dir)).sort().map((f) => `${dir}/${f}`) : []);
const MOVED = packagesIn('kern');
const kernFiles = (...kinds: string[]): string[] => packagesIn('n8n').flatMap((p) => kinds.flatMap((k) => list(`packages/${p}/kern/${k}`))).filter((f) => f.endsWith('.ts'));

function loadWorkflows(): Map<string, Workflow> {
  const files = [...packagesIn('n8n'), ...MOVED].flatMap((pkg) => list(`packages/${pkg}/workflows`).map((file) => ({ pkg, file }))).filter(({ file }) => file.endsWith('.json') && !file.includes('test_harness'));
  return new Map(files.map(({ pkg, file }) => {
    const wf = { ...JSON.parse(readFileSync(join(REPO, file), 'utf8')) as Workflow, pkg };
    return [wf.name, wf];
  }));
}

// Notizen, Kennung und Lage eines Knotens ändern nichts am Verhalten.
const essence = ({ id: _id, position: _position, ...node }: Node): JsonObject => node;

// Ein einzeln genannter Knoten zählt beim ganzen Ablauf nicht mit: Eine geänderte Beschreibung nennt so das Werkzeug, nicht auch den Agenten.
function sumOf(source: string, workflows: Map<string, Workflow>, named: Set<string>): string {
  const [name, node] = source.split('#') as [string, string?];
  const wf = workflows.get(name);
  const nodes = wf?.nodes.filter((n) => (node ? n.name === node : n.type !== 'n8n-nodes-base.stickyNote' && !named.has(`${name}#${n.name}`))).map(essence);
  if (!wf || !nodes?.length) return 'fehlt';
  return createHash('sha256').update(JSON.stringify(node ? nodes : [nodes, wf.connections, wf.settings])).digest('hex').slice(0, 10);
}

function imports(file: string): string[] {
  const seen = new Set<string>();
  const visit = (from: string): void => {
    for (const m of readFileSync(join(REPO, from), 'utf8').matchAll(/from '(\.[^']*\/lib\/[^']+|\.\/[^']+)'/g)) {
      const f = posix.join(posix.dirname(from), m[1]!);
      if (!seen.has(f)) { seen.add(f); visit(f); }
    }
  };
  visit(file);
  return [...seen];
}

// Dieselben Zeilen mit den Summen von heute.
function current(state: State, workflows: Map<string, Workflow>): State {
  const named = new Set(Object.values(state).flatMap((row) => Object.keys(row)));
  return Object.fromEntries(Object.entries(state).map(([file, row]) => [file, Object.fromEntries(Object.keys(row).map((s) => [s, sumOf(s, workflows, named)]))]));
}
const changed = (file: string, then: State, now: State): string[] => Object.keys(then[file]!).filter((s) => now[file]![s] !== then[file]![s] || now[file]![s] === 'fehlt');

// Umgezogene Pakete: Es zählt, was noch in n8n liegt, nicht das Paket. Pflicht ist die Zeile nur bei Diensten: Was sonst bleibt
// ($KernStaysInN8n in agent_routing.ps1), hat nicht immer eine Kern-Datei.
const servicesOf = (pkg: string): string[] => Object.values((JSON.parse(readFileSync(join(REPO, 'packages', pkg, 'manifest.json'), 'utf8')) as { provides?: { services?: Record<string, string | { workflow: string }> } }).provides?.services ?? {})
  .map((v) => (typeof v === 'string' ? v : v.workflow));
function movedProblems(state: State, workflows: Map<string, Workflow>, moved: readonly string[], services = moved.flatMap(servicesOf)): string[] {
  const named = new Set(Object.values(state).flatMap((row) => Object.keys(row).map((source) => source.split('#')[0]!)));
  return [
    ...Object.entries(state).filter(([file]) => moved.some((p) => file.startsWith(`packages/${p}/`)))
      .flatMap(([file, row]) => Object.keys(row).filter((s) => !workflows.has(s.split('#')[0]!)).map((s) => `${file}: ${s} gibt es nicht mehr`)),
    ...[...workflows.values()].filter((wf) => moved.includes(wf.pkg) && services.includes(wf.name) && !named.has(wf.name)).map((wf) => `${wf.name}: läuft noch in n8n, ohne Zeile`),
  ];
}

test('jede Kern-Datei nennt ihre n8n-Quelle', () => {
  const rows = Object.keys(STATE);
  assert.deepEqual(rows.filter((f) => !existsSync(join(REPO, f))), [], 'Zeile ohne Kern-Datei');
  assert.deepEqual(rows.filter((f) => !Object.keys(STATE[f]!).length), [], 'Zeile ohne Quelle');
  assert.deepEqual(kernFiles('agents', 'tools', 'crons', 'services').filter((f) => !STATE[f]), [], 'Kern-Datei ohne Zeile');
  // Eine Hilfsdatei ohne eigenen Ablauf steckt in den Abläufen der Dateien, die sie einbinden; deren Meldung nennt sie mit.
  const reached = new Set(rows.flatMap((f) => imports(f)));
  assert.deepEqual(kernFiles('lib').filter((f) => !STATE[f] && !reached.has(f)), [], 'Hilfsdatei, die keine Zeile erreicht');

  const workflows = loadWorkflows();
  assert.deepEqual(movedProblems(STATE, workflows, MOVED), [], 'umgezogenes Paket');
  const unlisted = readdirSync(join(REPO, 'provisioning/kern/src'), { recursive: true, encoding: 'utf8' }).filter((f) => f.endsWith('.ts')).map((f) => posix.join('provisioning/kern/src', f)).flatMap((f) => {
    const copied = new Set([...readFileSync(join(REPO, f), 'utf8').matchAll(/\b(?:agent|core)\.sub_\w+|\bagent\.tool_\w+/g)].map(([name]) => name).filter((name) => workflows.has(name)));
    const listed = new Set(Object.keys(STATE[f] ?? {}).map((s) => s.split('#')[0]!));
    return [...copied].filter((name) => !listed.has(name)).map((name) => `${f}: ${name}`);
  });
  assert.deepEqual(unlisted, [], 'im Text genannter Ablauf ohne Zeile');
});

test('zu jedem Werkzeug steht auch der Knoten im Agenten, mit Beschreibung und Feldern', () => {
  const workflows = loadWorkflows();
  const sources = new Set(Object.values(STATE).flatMap((row) => Object.keys(row)));
  const missing = [...workflows.values()].filter((wf) => !sources.has(wf.name)).flatMap((agent) => agent.nodes.flatMap((n) => {
    if (n.type !== '@n8n/n8n-nodes-langchain.toolWorkflow') return [];
    const called = [...workflows.values()].find((w) => w.id === (n.parameters.workflowId as { value?: string }).value);
    // Geteilte Werkzeuge beschreibt der Agent selbst; seine Datei nennt später den ganzen Ablauf.
    return called?.pkg === agent.pkg && called.name.includes('.tool_') && sources.has(called.name) && !sources.has(`${agent.name}#${n.name}`) ? [`${agent.name}#${n.name}`] : [];
  }));
  assert.deepEqual(missing, []);
});

test('keine n8n-Quelle hat sich seit dem Nachbau geändert', () => {
  const now = current(STATE, loadWorkflows());
  const stale = Object.keys(STATE).filter((f) => changed(f, STATE, now).length);
  const report = stale.map((f) => {
    const libs = imports(f).filter((i) => i.includes('/lib/'));
    return `${f}: geändert ${changed(f, STATE, now).join(', ')}${libs.length ? ` (bindet ein: ${libs.join(', ')})` : ''}`;
  });
  const lines = stale.map((f) => `  "${f}": { ${Object.entries(now[f]!).map(([s, sum]) => `"${s}": "${sum}"`).join(', ')} },`);
  assert.ok(!stale.length, `Erst nachziehen, dann diese Zeilen in test/fixtures/source_state.json ersetzen.\n${report.join('\n')}\n\n${lines.join('\n')}`);
});

test('Gegenprobe: ein verfälschtes Zeichen nennt genau die betroffene Kern-Datei', () => {
  const falsify = (workflow: string, change: (nodes: Node[]) => void): string[] => {
    const workflows = loadWorkflows();
    const before = current(STATE, workflows);
    change(workflows.get(workflow)!.nodes);
    const after = current(STATE, workflows);
    return Object.keys(STATE).filter((f) => changed(f, before, after).length);
  };
  const edit = (name: string, key: string) => (nodes: Node[]): void => {
    const p = nodes.find((n) => n.name === name)!.parameters;
    assert.equal(typeof p[key], 'string');
    p[key] = `${(p[key] as string).slice(0, -1)}~`;
  };
  assert.deepEqual(falsify('agent.finance.tool_extract_finance_document', edit('List files', 'jsCode')), ['packages/finance/kern/tools/extract_finance_document.ts']);
  assert.deepEqual(falsify('agent.finance', edit('tool_delete_loan', 'description')), ['packages/finance/kern/tools/delete_loan.ts']);
  assert.deepEqual(falsify('agent.finance_advisor', edit('web_search', 'description')), ['packages/finance/kern/agents/finance_advisor.ts']);
  assert.deepEqual(falsify('agent.finance.tool_extract_finance_document', (nodes) => {
    for (const n of nodes) n.position = [1, 1];
    nodes.push({ name: 'Notiz', type: 'n8n-nodes-base.stickyNote', parameters: { content: 'neu' } });
  }), []);
});

test('Gegenprobe Umzug: Zeile und Ablauf eines Dienstes bleiben, die des Agenten fallen weg', () => {
  const service = (name: string): Workflow => ({ id: name, name, pkg: 'p', nodes: [], connections: {}, settings: {} });
  const workflows = new Map([service('agent.p.tool_read')].map((wf) => [wf.name, wf]));
  const before: State = { 'packages/p/kern/agents/a.ts': { 'agent.a': '1' }, 'packages/p/kern/tools/read.ts': { 'agent.p.tool_read': '2', 'agent.a#tool_read': '3' }, 'packages/q/kern/tools/x.ts': { 'agent.q.tool_x': '4' } };
  assert.deepEqual(movedProblems(before, workflows, ['p'], ['agent.p.tool_read']), ['packages/p/kern/agents/a.ts: agent.a gibt es nicht mehr', 'packages/p/kern/tools/read.ts: agent.a#tool_read gibt es nicht mehr']);
  assert.deepEqual(movedProblems({ 'packages/p/kern/tools/read.ts': { 'agent.p.tool_read': '2' } }, workflows, ['p'], ['agent.p.tool_read']), []);
  assert.deepEqual(movedProblems({ 'packages/p/kern/tools/read.ts': { 'agent.p.tool_read#Lesen': '2' } }, workflows, ['p'], ['agent.p.tool_read']), []);
  assert.deepEqual(movedProblems({}, workflows, ['p'], ['agent.p.tool_read']), ['agent.p.tool_read: läuft noch in n8n, ohne Zeile']);
  assert.deepEqual(movedProblems({}, workflows, ['p'], []), [], 'kein Dienst');
  assert.deepEqual(movedProblems({}, workflows, [], []), []);
});
