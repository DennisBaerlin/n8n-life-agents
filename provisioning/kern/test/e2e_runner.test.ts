// Schreib-Probe: jeder Fall der *_e2e_cases*.json, dessen Agent im Kern geladen ist, schreibt einmal wirklich und räumt wieder auf.
import assert from 'node:assert/strict';
import { join } from 'node:path';
import { after, before, test } from 'node:test';
import { CASE_OWNER, caseHousehold, formatReport, kernDeps, runCases } from './case_runner.ts';
import { asCases, e2eDeps, fillResults, loadE2eCases, loadE2eScenarios } from './e2e_runner.ts';
import type { E2eCase } from './e2e_runner.ts';
import { REPO, freshDb, kern, mocks } from './helpers.ts';
import { startRecorder } from './recorder.ts';
import type { JsonObject } from '../src/types.ts';

const PACKAGES = join(REPO, 'packages');
const cases = loadE2eCases();
const scenarios = loadE2eScenarios();

let stop: (() => Promise<void>)[] = [];
let play: (specs: typeof cases, answer?: 'd' | 'a') => ReturnType<typeof runCases>;
before(async () => {
  const m = await mocks(scenarios as unknown as JsonObject[]);
  stop.push(() => m.stop());
  const { db, admin, drop } = await freshDb();
  stop.unshift(drop);
  await caseHousehold(db, admin, PACKAGES);
  // Was sonst der Installer einträgt: Name des Bots, Kurs-Quelle der Wächter, Löschschutz der persönlichen Dokumente.
  await admin.many("UPDATE core.config SET value = 'muster_test_bot' WHERE category = 'telegram' AND key = 'bot_username'");
  await admin.many("INSERT INTO core.monitor_acquisition_methods (method, acquire_fn, validate_fn, package) VALUES ('fx_rate', 'finance.fn_monitor_acquire_fx_rate', 'finance.fn_monitor_validate_fx_rate', 'finance') ON CONFLICT DO NOTHING");
  await admin.many("INSERT INTO core.protected_contexts (context_name, package) VALUES ('career_profile', 'career'), ('career_preferences', 'career') ON CONFLICT DO NOTHING");
  const model = await startRecorder(m.modelUrl, fillResults);
  stop.push(() => model.stop());
  const k = await kern({ db, packagesDir: PACKAGES, ownerChatId: CASE_OWNER, mocks: { ...m, modelUrl: model.url } });
  stop.unshift(() => k.stop({ waitMs: 0 }));
  const deps = (answer: 'd' | 'a' | 'e') => kernDeps({ kern: k, db, admin, mocks: m, scenarios, answer, keepChat: true });
  play = (specs, answer = 'a') => runCases(asCases(specs, scenarios), e2eDeps(deps(answer), deps('e'), admin));
});
after(async () => { for (const end of stop) await end(); stop = []; });

test('Jeder Schreib-Fall der geladenen Agenten schreibt nach dem Ja und hinterlässt nichts', async (t) => {
  const report = await play(cases);
  t.diagnostic(formatReport(report));
  assert.ok(report.ok, formatReport(report));
  assert.deepEqual([report.passed.length, report.skipped], [cases.length, { no_task: [], agent_not_loaded: [], no_scenario: [] }]);
});

test('Rot aus dem richtigen Grund', async () => {
  const variant = (id: string, change: Partial<E2eCase>) => { const c = cases.find((x) => x.spec.id === id)!; return { ...c, spec: { ...c.spec, ...change } }; };
  const table: [string, ReturnType<typeof variant>, RegExp, 'd'?][] = [
    ['ohne Ja entsteht keine Zeile', variant('ce01', {}), /tool_record_job_match lehnte ab: .*verify_sql: erwartet 1, gefunden 0/, 'd'],
    ['falsche Zahl', variant('ce01', { expect: 2 }), /verify_sql: erwartet 2, gefunden 1/],
    ['Ablehnung bleibt aus', variant('ce01', { is_negative: true }), /Ablehnung erwartet, keine erhalten/],
    ['unerwartete Ablehnung bei passender Zahl', variant('ee04', { is_negative: false }), /^tool_delete_provider_contract lehnte ab/],
    ['Rest nach dem Aufräumen', variant('se03', { teardown_sql: '' }), /Aufräumen: nicht wie vorher: agent\.pairing_state$/],
    ['kein Szenario', variant('ce01', { task: 'Dazu gibt es kein Szenario.' }), /^ohne Szenario$/],
  ];
  for (const [what, c, wanted, answer] of table) {
    const r = await play([c], answer);
    assert.deepEqual([r.ok, r.passed], [false, []], what);
    assert.match(r.uncovered.length ? 'ohne Szenario' : r.failed[0]!.errors.join(' | '), wanted, what);
  }
});
