// gen.test.mjs: die erzeugten Quellen (src/gen) passen zu den gebauten n8n-Abläufen des Repos. Rot heißt: ein Ablauf wurde
// neu gebaut, scripts/dev/build_kern.ps1 aber nicht. Den zeichengenauen Vergleich macht build_kern.ps1 -Verify.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import careerAdvisor from '../src/gen/agents/career_advisor.gen.mjs';
import { REPO } from './helpers.mjs';

function workflow(name) {
  for (const pkg of readdirSync(join(REPO, 'packages'))) {
    let files = [];
    try { files = readdirSync(join(REPO, 'packages', pkg, 'workflows')); } catch { continue; }
    const hit = files.find((f) => f.endsWith(`-${name}.json`));
    if (hit) return JSON.parse(readFileSync(join(REPO, 'packages', pkg, 'workflows', hit), 'utf8'));
  }
  throw new Error('Ablauf fehlt: ' + name);
}

test('Karten-Renderer ist der Code des Knotens Compose messages', () => {
  const node = workflow('agent.tool_human_approval').nodes.find((n) => n.name === 'Compose messages');
  const gen = readFileSync(new URL('../src/gen/hitl_compose.gen.mjs', import.meta.url), 'utf8');
  assert.ok(gen.includes(node.parameters.jsCode.replace(/\r\n/g, '\n')));
});

test('Agent career_advisor: Einstellungen, Werkzeuge, Beschreibungen und Karten-Stufen wie im gebauten Ablauf', () => {
  const wf = workflow(careerAdvisor.workflow);
  const byType = (suffix) => wf.nodes.filter((n) => n.type.endsWith(suffix));
  assert.equal(careerAdvisor.maxIterations, byType('.agent')[0].parameters.options.maxIterations);
  assert.equal(careerAdvisor.memory.table, byType('.memoryPostgresChat')[0].parameters.tableName);
  assert.equal(careerAdvisor.memory.window, byType('.memoryPostgresChat')[0].parameters.contextWindowLength);
  const nodes = wf.nodes.filter((n) => /\.(toolWorkflow|postgresTool)$/.test(n.type));
  assert.deepEqual(careerAdvisor.tools.map((t) => t.name), nodes.map((n) => n.name));
  for (const node of nodes) {
    const tool = careerAdvisor.tools.find((t) => t.name === node.name);
    assert.equal(tool.description, node.parameters.description ?? node.parameters.toolDescription, node.name);
    if (!tool.workflow || tool.workflow === 'agent.sub_dispatch_tool') continue;
    const approval = workflow(tool.workflow).nodes.find((n) => n.name === 'Request Approval');
    const gate = careerAdvisor.workflows[tool.workflow].nodes['Request Approval'];
    assert.equal(gate ? gate.inputs.approval_tier : undefined, approval ? approval.parameters.workflowInputs.value.approval_tier : undefined, node.name);
  }
});

test('erzeugte Abläufe: keine leeren Einträge in Kopfzeilen, Such-Parametern und Knöpfen', () => {
  for (const [name, graph] of Object.entries(careerAdvisor.workflows)) {
    for (const [nodeName, node] of Object.entries(graph.nodes)) {
      const where = `${name}#${nodeName}`;
      if (node.type === 'http') for (const [key] of [...node.headers, ...node.query]) assert.ok(key, where);
      if (node.type === 'tgSend') for (const b of node.buttons.flat()) assert.ok(b.text && b.data, where);
    }
  }
});
