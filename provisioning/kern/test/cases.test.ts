// Fall-Läufer: Beweis, dass er rot wird, und der Lauf der echten Fall-Dateien für jeden Agenten, der im Kern schon geladen ist.
import assert from 'node:assert/strict';
import { join } from 'node:path';
import { test } from 'node:test';
import { caseHousehold, formatReport, hasScenario, judge, kernDeps, loadCases, loadScenarios, runCases, sameArg, CASE_OWNER } from './case_runner.ts';
import type { AgentCase, CaseDeps, CaseRun, LoadedCase } from './case_runner.ts';
import { loadE2eScenarios } from './e2e_runner.ts';
import { FIXTURE_PACKAGES, REPO, freshDb, kern, mocks } from './helpers.ts';
import type { JsonObject } from '../src/types.ts';

const DEMO = join(import.meta.dirname, 'fixtures', 'cases');
const DEMO_SUITES = { demo_cases: 'demo_agent', demo_red_cases: 'demo_agent' };
const demoCases = loadCases(DEMO, DEMO_SUITES);
const demoScenarios = loadScenarios(DEMO);
const suite = (name: string): LoadedCase[] => demoCases.filter((c) => c.file === `${name}.json`);

const run = (tool: string, input: JsonObject, more: Partial<CaseRun> = {}): CaseRun => ({ status: 'done', calls: [{ tool, input }], cards: [], ...more });
const one = (spec: Partial<AgentCase>, answer: CaseRun, more: Partial<CaseDeps> = {}) => runCases(
  [{ file: 'x_cases.json', agent: 'demo_agent', spec: { id: 'c1', task: 'Hallo', expected_tool: 'tool_a', ...spec } }],
  { loaded: () => true, scenarios: [{ match: 'hallo' }], prepare: async () => {}, cleanup: async () => {}, execute: async () => answer, ...more });

test('Vergleich der Werte: Zahlen genau, Text als Teil, Leeres nie', () => {
  assert.ok(sameArg('12.50', 12.5));
  assert.ok(sameArg('Lindenbank Giro', 'lindenbank'));
  assert.ok(sameArg(true, 'true'));
  assert.ok(!sameArg(12.6, 12.5));
  assert.ok(!sameArg('12 Euro', 12));
  assert.ok(!sameArg(undefined, 'x'));
  assert.ok(!sameArg('', 'x'));
  assert.ok(!sameArg(null, 'null'));
});

test('grün nur mit richtigem Werkzeug und richtigen Werten', async () => {
  const good = await one({ expected_tool_args: { amount: 5 } }, run('tool_a', { amount: '5', note: 'x' }));
  assert.deepEqual([good.ok, good.passed.length], [true, 1]);
  const wrongTool = await one({}, run('tool_b', {}));
  assert.deepEqual([wrongTool.ok, wrongTool.passed.length, wrongTool.failed.length], [false, 0, 1]);
  const wrongArgs = await one({ expected_tool_args: { amount: 5 } }, run('tool_a', { amount: 6 }));
  assert.deepEqual([wrongArgs.ok, wrongArgs.failed[0]?.errors], [false, ['amount: erwartet 5, erhalten 6']]);
});

test('nur das erste Werkzeug zählt', () => {
  const calls = [{ tool: 'tool_b', input: {} }, { tool: 'tool_a', input: {} }];
  assert.match(judge({ id: 'c', expected_tool: 'tool_a' }, { status: 'done', calls, cards: [] }).join(), /zuerst tool_a, gerufen: tool_b, tool_a/);
  assert.deepEqual(judge({ id: 'c', expected_tool: 'tool_a' }, { status: 'done', calls: [{ tool: 'postgres_select', input: {} }, calls[1]!], cards: [] }), []);
  // Nur was das Szenario selbst davor ruft, darf davor stehen.
  assert.deepEqual(judge({ id: 'c', expected_tool: 'tool_a' }, { status: 'done', calls, cards: [] }, ['tool_b']), []);
  assert.match(judge({ id: 'c', expected_tool: 'tool_a' }, { status: 'done', calls: calls.toReversed(), cards: [] }, ['tool_b']).join(), /zuerst tool_b, tool_a, gerufen: tool_a, tool_b/);
});

test('fehlendes Szenario: nie grün, der Lauf ist rot', async () => {
  const gap = await one({}, run('tool_a', {}), { scenarios: [{ match: 'tschüss' }] });
  assert.deepEqual([gap.ok, gap.passed.length, gap.skipped.no_scenario, gap.uncovered], [false, 0, ['demo_agent/c1'], ['demo_agent/c1']]);
  assert.match(formatReport(gap), /0 gelaufen.*no_scenario 1[\s\S]*OHNE SZENARIO: demo_agent\/c1/);
  // Ohne erwartetes Werkzeug ist das Szenario freiwillig (mock_lint C1): übersprungen, aber keine Lücke.
  const none = await one({ expected_tool: null }, run('tool_a', {}), { scenarios: [] });
  assert.deepEqual([none.ok, none.passed.length, none.skipped.no_scenario.length], [true, 0, 1]);
});

test('Fehler des Werkzeugs, der Vorbereitung und des Aufräumens machen rot', async () => {
  const toolFailed = await one({}, { status: 'done', cards: [], calls: [{ tool: 'tool_a', input: {}, code: 'db_23514' }] });
  assert.match(toolFailed.failed[0]!.errors.join(), /tool_a scheiterte: db_23514/);
  const helperFailed = await one({}, { status: 'done', cards: [], calls: [{ tool: 'postgres_select', input: {}, code: 'unexpected' }, { tool: 'tool_a', input: {} }] });
  assert.equal(helperFailed.ok, false);
  let cleaned = 0;
  const setup = await one({}, run('tool_a', {}), { prepare: () => Promise.reject(new Error('kaputt')), cleanup: async () => { cleaned++; } });
  assert.deepEqual([setup.ok, setup.failed[0]?.errors, cleaned], [false, ['kaputt'], 1]);
  assert.equal((await one({}, run('tool_a', {}), { cleanup: () => Promise.reject(new Error('Rest')) })).ok, false);
  assert.equal((await one({}, run('tool_a', {}, { status: 'failed', detail: 'max_iterations' }))).ok, false);
});

test('Quarantäne und nicht geladene Agenten zählen nie als grün', async () => {
  const q = await one({ quarantined: true }, run('tool_b', {}));
  assert.deepEqual([q.ok, q.passed.length, q.quarantined.length], [true, 0, 1]);
  const off = await one({}, run('tool_a', {}), { loaded: () => false });
  assert.deepEqual([off.passed.length, off.skipped.agent_not_loaded.length], [0, 1]);
});

test('jede Fall-Datei des Repos hat einen Agenten, jeder Fall mit erwartetem Werkzeug ein Szenario', () => {
  const cases = loadCases();
  const scenarios = loadScenarios();
  assert.ok(cases.length > 300 && scenarios.length > 300, `${cases.length} Fälle, ${scenarios.length} Szenarien`);
  assert.deepEqual(cases.filter((c) => c.spec.task && c.spec.expected_tool && !c.spec.quarantined && !hasScenario(c.spec, scenarios)).map((c) => c.spec.id), []);
  assert.throws(() => loadCases(DEMO, {}), /steht nicht in SUITE_AGENT/);
});

test('Muster-Paket: grüne Fälle grün, rote Fälle rot aus dem richtigen Grund', async (t) => {
  const m = await mocks(demoScenarios as unknown as JsonObject[]);
  t.after(() => m.stop());
  const { db, admin, drop } = await freshDb();
  t.after(drop);
  await caseHousehold(db, admin, FIXTURE_PACKAGES);
  const k = await kern({ db, ownerChatId: CASE_OWNER, mocks: m });
  try {
    const deps = kernDeps({ kern: k, db, admin, mocks: m, scenarios: demoScenarios });
    const green = await runCases(suite('demo_cases'), deps);
    t.diagnostic(formatReport(green));
    assert.deepEqual([green.ok, green.passed.length, green.quarantined.length, green.skipped.no_task.length], [true, 7, 1, 1], formatReport(green));
    assert.equal((await admin.one<{ n: number }>('SELECT count(*)::int AS n FROM career.job_matches'))?.n, 0, 'abgelehnte Karten und Aufräumen lassen nichts zurück');

    const red = await runCases(suite('demo_red_cases'), deps);
    assert.deepEqual([red.ok, red.passed], [false, []], formatReport(red));
    for (const { spec } of suite('demo_red_cases')) {
      const errors = red.failed.find((f) => f.id === `demo_agent/${spec.id}`)?.errors.join(' | ') ?? 'nicht rot';
      const wanted = (spec as AgentCase & { expect_red: string }).expect_red;
      assert.ok(errors.includes(wanted), `${spec.id}: erwartet „${wanted}“, erhalten: ${errors}`);
    }
  } finally { await k.stop({ waitMs: 0 }); }
});

test('Fall-Dateien des Repos gegen die geladenen Agenten', async (t) => {
  const packagesDir = join(REPO, 'packages');
  // Mit den eigenen Szenarien: Das der Ruerup-Rente (tc25) nennt im Repo die geprüften Werte nicht.
  const scenarios = loadE2eScenarios();
  const m = await mocks(scenarios as unknown as JsonObject[]);
  t.after(() => m.stop());
  const { db, admin, drop } = await freshDb();
  t.after(drop);
  await caseHousehold(db, admin, packagesDir);
  const k = await kern({ db, packagesDir, ownerChatId: CASE_OWNER, mocks: m });
  try {
    const report = await runCases(loadCases(), kernDeps({ kern: k, db, admin, mocks: m, scenarios }));
    t.diagnostic(`${k.registry.agents.size} Agenten geladen. ${formatReport(report)}`);
    assert.ok(report.ok, formatReport(report));
  } finally { await k.stop({ waitMs: 0 }); }
});
