// Abgleich-Wächter: Drei Abläufe bleiben in n8n, weil die Übersicht-App und die Fehler-Meldung sie rufen, und haben im Dienst einen Zwilling. In
// fixtures/source_state.json steht je Dienst-Datei ihr Ablauf mit Prüfsumme. Wird der Test rot: die Änderung in der genannten Datei
// nachziehen, dann die Zeile durch die ausgegebene ersetzen.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import type { Json, JsonObject } from '../src/types.ts';
import { REPO } from './helpers.ts';

type State = Record<string, Record<string, string>>;
interface Node { type: string; [key: string]: Json }
interface Workflow { name: string; nodes: Node[]; connections: JsonObject; settings: JsonObject }

const json = (...path: string[]): unknown => JSON.parse(readFileSync(join(REPO, ...path), 'utf8'));
const STATE = json('provisioning', 'kern', 'test', 'fixtures', 'source_state.json') as State;
const FLOWS = ['packages', 'core', 'workflows'];
const loadFlows = (): Workflow[] => readdirSync(join(REPO, ...FLOWS)).map((f) => json(...FLOWS, f) as Workflow);

// Notizen, Kennung und Lage eines Knotens ändern nichts am Verhalten.
const essence = ({ id: _id, position: _position, ...node }: Node): JsonObject => node;
function sumOf(name: string, flows: Workflow[]): string {
  const wf = flows.find((w) => w.name === name);
  if (!wf) return 'fehlt';
  const nodes = wf.nodes.filter((n) => n.type !== 'n8n-nodes-base.stickyNote').map(essence);
  return createHash('sha256').update(JSON.stringify([nodes, wf.connections, wf.settings])).digest('hex').slice(0, 10);
}
const stale = (flows: Workflow[]): string[] => Object.entries(STATE).flatMap(([file, row]) => Object.entries(row)
  .filter(([name, sum]) => sumOf(name, flows) !== sum).map(([name]) => `  "${file}": { "${name}": "${sumOf(name, flows)}" }`));

test('jeder Ablauf, der in n8n bleibt, hat eine Zeile mit seiner Dienst-Datei, nur die Übersicht-App nicht', () => {
  const { doubleForm } = json('scripts', 'build', 'layout_lint_allowlist.json') as { doubleForm: { name: string }[] };
  assert.deepEqual(Object.values(STATE).flatMap((row) => Object.keys(row)).sort(), doubleForm.map((d) => d.name).filter((name) => name !== 'core.main_app_serve').sort());
  assert.deepEqual(Object.keys(STATE).filter((f) => !existsSync(join(REPO, f))), [], 'Zeile ohne Dienst-Datei');
});

test('keiner dieser Abläufe hat sich seit dem Nachbau geändert', () => {
  const lines = stale(loadFlows());
  assert.ok(!lines.length, `Erst nachziehen, dann diese Zeilen in test/fixtures/source_state.json ersetzen.\n${lines.join('\n')}`);
});

test('Gegenprobe: ein verfälschtes Zeichen nennt genau die betroffene Datei, eine Notiz oder eine andere Lage keine', () => {
  const change = (edit: (wf: Workflow) => void): string[] => {
    const flows = loadFlows();
    edit(flows.find((w) => w.name === 'core.sub_send_messages')!);
    return stale(flows).map((line) => /"([^"]+)"/.exec(line)![1]!);
  };
  assert.deepEqual(change((wf) => { const p = wf.nodes.find((n) => n.name === 'Split messages')!.parameters as JsonObject; p.jsCode = `${String(p.jsCode)}~`; }), ['provisioning/kern/src/ready.ts']);
  assert.deepEqual(change((wf) => { for (const n of wf.nodes) n.position = [1, 1]; wf.nodes.push({ name: 'Notiz', type: 'n8n-nodes-base.stickyNote', parameters: { content: 'neu' } }); }), []);
});
