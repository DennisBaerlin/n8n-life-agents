// Schreib-Probe: jeder Fall der *_e2e_cases*.json, dessen Agent im Kern geladen ist, schreibt einmal wirklich und räumt wieder auf.
import assert from 'node:assert/strict';
import { join } from 'node:path';
import { test } from 'node:test';
import { CASE_OWNER, caseHousehold, formatReport, kernDeps, runCases } from './case_runner.ts';
import { asCases, e2eDeps, loadE2eCases, loadE2eScenarios, quietMarket, specProblem, spokenDays } from './e2e_runner.ts';
import type { E2eCase, LoadedE2eCase } from './e2e_runner.ts';
import { REPO, freshDb, kern, mocks } from './helpers.ts';
import { startRecorder } from './recorder.ts';
import type { JsonObject } from '../src/types.ts';
import { keyWatch, unreadKeys } from './tool_bench.ts';

const PACKAGES = join(REPO, 'packages');
const cases = loadE2eCases();
// Dieselbe Stelle wie ce01, einmal mit falscher Firma, einmal ohne Ort.
const note = (match: string, args: JsonObject) => ({ match, calls: [{ tool: 'tool_record_job_match', args: { title: '__E2E__ Lagerleitung', ...args } }], final: 'Erledigt.' });
const scenarios = [...loadE2eScenarios(), note('Probe mit falscher Firma', { employer: 'Muster Logistik GmbH', location: 'Leipzig' }), note('Probe ohne Ort', { employer: 'Beispiel Spedition GmbH' })];

type Specs = readonly LoadedE2eCase[];
// Ein Dienst mit eigener Datenbank; jeder Teil und die Gegenproben haben ihren.
async function bench() {
  const ends: (() => Promise<void>)[] = [];
  const stop = async (): Promise<void> => { for (const end of ends.splice(0)) await end(); };
  try {
    const m = await mocks(scenarios as unknown as JsonObject[]);
    ends.push(() => m.stop());
    const { db, admin, drop } = await freshDb();
    ends.unshift(drop);
    await caseHousehold(db, admin, PACKAGES);
    // Was sonst der Installer einträgt: Name des Bots, Kurs-Quelle der Wächter, Löschschutz der persönlichen Dokumente.
    await admin.many("UPDATE core.config SET value = 'muster_test_bot' WHERE category = 'telegram' AND key = 'bot_username'");
    await admin.many("INSERT INTO core.monitor_acquisition_methods (method, acquire_fn, validate_fn, package) VALUES ('fx_rate', 'finance.fn_monitor_acquire_fx_rate', 'finance.fn_monitor_validate_fx_rate', 'finance') ON CONFLICT DO NOTHING");
    await admin.many("INSERT INTO core.protected_contexts (context_name, package) VALUES ('career_profile', 'career'), ('career_preferences', 'career') ON CONFLICT DO NOTHING");
    const model = await startRecorder(m.modelUrl);
    ends.push(() => model.stop());
    const painter = await startRecorder();
    ends.push(() => painter.stop());
    const market = quietMarket(painter.url);
    const watched = keyWatch(db);
    ends.unshift(() => watched.db.close());
    const k = await kern({ db: watched.db, packagesDir: PACKAGES, ownerChatId: CASE_OWNER, cardUrl: painter.url, http: market.http, mocks: { ...m, modelUrl: model.url }, unpaced: true });
    ends.unshift(() => k.stop({ waitMs: 0 }));
    const deps = (answer: 'd' | 'a' | 'e') => kernDeps({ kern: k, db, admin, mocks: m, scenarios, answer, keepChat: true, asked: () => model.calls });
    const play = (specs: Specs, answer: 'd' | 'a' = 'a') => runCases(asCases(specs, scenarios), e2eDeps(deps(answer), deps('e'), admin));
    return { play, watched, market, stop };
  } catch (err) { await stop(); throw err; }
}

// Nebeneinander, denn die Zeitgrenze gilt auch für alle Teile zusammen.
const SHARDS = 4;
const PART = Math.ceil(cases.length / SHARDS);
test('Jeder Schreib-Fall der geladenen Agenten schreibt nach dem Ja und hinterlässt nichts, jeder genau einmal', { concurrency: SHARDS }, async (all) => {
  const played: string[] = [];
  await Promise.all(Array.from({ length: SHARDS }, (_, i) => all.test(`Teil ${i + 1} von ${SHARDS}`, async (t) => {
    const { play, watched, market, stop } = await bench();
    try {
      const part = cases.slice(i * PART, (i + 1) * PART);
      const report = await play(part);
      t.diagnostic(formatReport(report));
      assert.ok(report.ok, formatReport(report));
      assert.deepEqual([report.passed.length, report.skipped], [part.length, { no_task: [], agent_not_loaded: [], no_scenario: [] }]);
      assert.ok(watched.given.size > 0, 'kein Schreibvorgang gesehen');
      assert.deepEqual(await watched.unread(), []);
      assert.deepEqual(market.asked, [], 'ein Fall wollte ins Netz');
      played.push(...report.passed);
    } finally { await stop(); }
  })));
  assert.deepEqual(played.toSorted(), cases.map((c) => `${c.agent}/${c.spec.id}`).toSorted(), 'gelaufen gegen geladen');
});

test('Gegenprobe Angaben: ein Schlüssel, den die Funktion nie liest, wird genannt', () => {
  const bodies = new Map([['a.fn_x', "SELECT p->>'title', a.fn_y(p); -- p->>'employr'"], ['a.fn_y', "IF p ? 'chat_id' THEN RETURN a.fn_x(p); END IF;"]]);
  const given = (...keys: string[]) => new Map([['a.fn_x', new Set(keys)]]);
  assert.deepEqual(unreadKeys(given('title', 'chat_id'), bodies), []);
  assert.deepEqual(unreadKeys(given('amount', 'amout'), new Map([['a.fn_x', "v numeric := b.fn_parse_numeric_or_null(p, 'amount', true);"]])), ['a.fn_x liest amout nie'], 'über den Zahlen-Helfer gelesen');
  assert.deepEqual(unreadKeys(given('title', 'employr'), bodies), ['a.fn_x liest employr nie'], 'auch nicht, wenn nur ein Kommentar ihn nennt');
});

// Lena sucht schon selbst: Dann fehlt nach dem Speichern das Angebot dazu.
const SCAN_ON = "INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled) VALUES ('score_jobs', 'career', 'person', false);INSERT INTO agent.reminder_prefs (person_id, cron_key, enabled) VALUES ('lena', 'score_jobs', true);";
const SCAN_REST = "DELETE FROM agent.reminder_prefs WHERE person_id = 'lena' AND cron_key = 'score_jobs';DELETE FROM core.cron_labels WHERE cron_key = 'score_jobs';";

test('Ein Schreib-Fall eines Pakets im Dienst nennt seine Nachrichten', () => {
  const spec = { task: 'x', verify_sql: 'SELECT 1', expect: 1 };
  assert.deepEqual([specProblem(spec, undefined), specProblem({ ...spec, sent: [] }, 'kern'), specProblem({ task: 'x' }, undefined)], [null, null, 'braucht task, verify_sql und expect']);
  assert.match(specProblem(spec, 'kern')!, /^braucht sent/);
});

test('Ein Tag in sent folgt dem Kalender: der nächste Monatserste, ein Monat beim Namen', () => {
  const [y, m, d] = process.env.MOCK_LLM_TODAY!.split('-').map(Number) as [number, number, number];
  const first = new Date(Date.UTC(y, d === 1 ? m - 1 : m, 1));
  assert.equal(spokenDays('ab {{tag:0d@1|de}}'), `ab 01.${String(first.getUTCMonth() + 1).padStart(2, '0')}.${first.getUTCFullYear()}`);
  assert.equal(spokenDays('{{tag:0d@1|monat}}'), new Intl.DateTimeFormat('de-DE', { month: 'long', year: 'numeric', timeZone: 'UTC' }).format(first));
  assert.throws(() => spokenDays('{{tag:bald|de}}'), /Platzhalter/);
});

test('Rot aus dem richtigen Grund', async () => {
  const variant = (id: string, change: Partial<E2eCase>) => { const c = cases.find((x) => x.spec.id === id)!; return { ...c, spec: { ...c.spec, ...change } }; };
  const table: [string, ReturnType<typeof variant>, RegExp, 'd'?][] = [
    ['ohne Ja entsteht keine Zeile', variant('ce01', {}), /tool_record_job_match lehnte ab: .*verify_sql: erwartet 1, gefunden 0/, 'd'],
    ['falsche Zahl', variant('ce01', { expect: 2 }), /verify_sql: erwartet 2, gefunden 1/],
    ['Ablehnung bleibt aus', variant('ce01', { is_negative: true }), /Ablehnung erwartet, keine erhalten/],
    ['unerwartete Ablehnung bei passender Zahl', variant('ee04', { is_negative: false }), /^tool_delete_provider_contract lehnte ab/],
    ['Rest nach dem Aufräumen', variant('se03', { teardown_sql: '' }), /Aufräumen: nicht wie vorher: agent\.pairing_state$/],
    ['falsche Karten-Zeile', variant('ce01', { task: 'Probe mit falscher Firma' }), /Nachrichten: .*gesendet .*Muster Logistik GmbH/],
    ['fehlende Angabe', variant('ce01', { task: 'Probe ohne Ort' }), /Nachrichten: erwartet .*Leipzig.*, gesendet (?!.*Leipzig)/],
    ['eine Nachricht zu viel', variant('ce01', { sent: cases.find((x) => x.spec.id === 'ce01')!.spec.sent!.slice(0, 1) }), /^Nachrichten: .*Vorgemerkt\. Möchtest du/],
    ['eine Nachricht zu wenig', variant('ce09', { setup_sql: SCAN_ON, teardown_sql: SCAN_REST }), /^Nachrichten: .*Vorgemerkt\. .*, gesendet (?!.*Vorgemerkt)/],
    ['Ja statt Ablauf', variant('ce08', { outcome: 'approved' }), /tool_record_job_match sollte ablehnen.*verify_sql: erwartet 0, gefunden 1/],
    ['Ablauf statt Nein', variant('ce11', { outcome: 'expired' }), /^tool_publish_plan: Ergebnis ohne „tapped the cancel button“/],
    ['kein Szenario', variant('ce01', { task: 'Dazu gibt es kein Szenario.' }), /^ohne Szenario$/],
  ];
  const { play, stop } = await bench();
  try {
    for (const [what, c, wanted, answer] of table) {
      const r = await play([c], answer);
      assert.deepEqual([r.ok, r.passed], [false, []], what);
      assert.match(r.uncovered.length ? 'ohne Szenario' : r.failed[0]!.errors.join(' | '), wanted, what);
    }
  } finally { await stop(); }
});
