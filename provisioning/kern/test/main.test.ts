// Zusammenbau: Start, Aufräumen nach einem Absturz, nur ein Kern je Datenbank, Zeitplan mit echtem Schreibweg, Stopp, eigener Prozess.
import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:net';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { after, afterEach, before, test } from 'node:test';
import { KernError } from '../src/types.ts';
import type { Db, FnName, HttpClient, JsonObject, Log, Queryable, ReadContext } from '../src/types.ts';
import { breakWrite, call, CHILD, collectLog, commandIngress, faultyDb, freePort, freshDb, household, kern as assembled, launchKern, messageUpdate, mocks, OWNER, PARTNER, REPO, runSql, SECRET, seedRegistries, sleep, STRANGER, tapUpdate, text, until, waitingAlarms, writeFamily } from './helpers.ts';
import type { KernOptions, Mocks } from './helpers.ts';
import { keyWatch } from './tool_bench.ts';
import { ABORT_WAIT_MS, STOP_WAIT_MS } from '../src/main.ts';
import type { KernUnderTest } from '../src/main.ts';

let db: Db;
let admin: Queryable;
let drop: () => Promise<void>;
let m: Mocks;
before(async () => {
  ({ db, admin, drop } = await freshDb());
  await household(admin);
  m = await mocks();
});
// Ein gescheiterter Test darf den Platz nicht belegt lassen.
const open = new Set<KernUnderTest>();
async function kern(o: KernOptions): Promise<KernUnderTest> { const k = await assembled(o); open.add(k); return k; }
afterEach(async () => { for (const k of open) await k.stop({ waitMs: 0 }); open.clear(); });
after(async () => { await m?.stop(); await drop?.(); });

const sentTo = (chat: number): string[] => m.tgCalls('sendMessage').filter((c) => String(c.body.chat_id) === String(chat)).map((c) => String(c.body.text));
const runOf = (name: string) => admin.one<{ run_id: string; state: string; error_code: string | null; output: string | null }>('SELECT run_id, state, error_code, output FROM agent.runs WHERE name = $1 ORDER BY started_at DESC LIMIT 1', [name]);
// Jede Minute fällig, seit einer Stunde angemeldet.
async function due(pkg: string, name: string): Promise<void> {
  await admin.many(`INSERT INTO core.config (category, key, value, package) VALUES ('schedule', $1, '* * * * *', $2), ('cron_enable', $1, 'true', $2) ON CONFLICT (category, key) DO UPDATE SET value = EXCLUDED.value`, [name, pkg]);
  await admin.many('DELETE FROM core.schedule_state WHERE key = $1', [`${pkg}.${name}`]);
  await admin.many(`INSERT INTO core.schedule_state (key, last_due_at) VALUES ($1, now() - interval '1 hour')`, [`${pkg}.${name}`]);
}
// Paket career mit eigenen Dateien: Der Name muss zu einem aktiven Paket mit eigener Rolle gehören.
function packages(files: Record<string, string>, more: JsonObject = {}): string {
  const dir = mkdtempSync(join(tmpdir(), 'kern-main-'));
  const names = ['fest', 'fremd'];
  const manifest = { name: 'career', config: { schedule: Object.fromEntries(names.map((n) => [n, { value: '* * * * *' }])), cron_enable: Object.fromEntries(names.map((n) => [n, { value: 'true' }])) }, ...more };
  for (const [file, content] of Object.entries({ 'manifest.json': JSON.stringify(manifest), 'kern/package.json': '{"private":true,"type":"module"}', ...files })) {
    mkdirSync(dirname(join(dir, 'career', file)), { recursive: true });
    writeFileSync(join(dir, 'career', file), content);
  }
  return dir;
}
const cronFile = (name: string, run: string): Record<string, string> => ({ [`kern/crons/${name}.ts`]: `export default { scheduleKey: '${name}', enableKey: '${name}', timeoutS: 30, run: ${run} };` });

test('Nur ein Kern je Datenbank; nach dem Stopp ist der Platz frei', async () => {
  const k = await kern({ db });
  const h = await call(k, 'GET', '/health', undefined, {});
  assert.deepEqual([h.status, h.body.ok, h.body.agents, h.body.problems, h.body.waiting], [200, true, 2, 0, 0]);
  await assert.rejects(kern({ db }), (e: KernError) => e.kind === 'config' && e.code === 'already_running');
  assert.equal((await call(k, 'GET', '/health', undefined, {})).status, 200);
  await Promise.all([k.stop(), k.stop()]);
  await assert.rejects(fetch(`${k.url}/health`));
  const next = await kern({ db });
  await next.kill();
  await assert.rejects(next.db.ping(), (e: KernError) => e.code === 'stopped');
  await (await kern({ db })).stop();
});

test('Reißt die Verbindung der Sperre ab, holt der nächste Durchgang sie zurück; hat sie inzwischen ein anderer, meldet er das', async () => {
  const k = await kern({ db });
  let lost = false;
  void k.lockLost.then(() => { lost = true; });
  const cutLock = () => admin.many("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'kern_lock' AND datname = current_database()");
  const holders = async () => (await admin.one<{ n: number }>("SELECT count(*)::int AS n FROM pg_locks WHERE locktype = 'advisory' AND granted AND database = (SELECT oid FROM pg_database WHERE datname = current_database())"))!.n;
  await cutLock();
  await until(async () => (await holders()) === 0, 'Sperre frei');
  await until(async () => { await k.scheduler.tick(); return (await holders()) === 1; }, 'Sperre zurück');
  assert.equal(lost, false);
  await cutLock();
  await until(async () => (await holders()) === 0, 'Sperre frei');
  const other = await kern({ db });
  await until(async () => { await k.scheduler.tick(); return lost; }, 'Verlust gemeldet');
  await other.stop();
});

test('Start räumt hängende Läufe auf und sagt es jedem einmal; wartende und Zeitpläne bleiben still', async () => {
  const begin = (p: JsonObject) => admin.fn<{ run_id: string }>('agent.fn_run_start', p);
  await begin({ kind: 'agent', name: 'demo_agent', chat_id: String(OWNER), task: 'x', deliver: 'telegram' });
  await begin({ kind: 'agent', name: 'demo_agent', chat_id: 'test_absturz', task: 'x', deliver: 'telegram' });
  await begin({ kind: 'cron', name: 'career.fest' });
  const before = [sentTo(OWNER).length, sentTo(PARTNER).length];
  const { log, rows } = collectLog();
  const k = await kern({ db, log });
  assert.deepEqual(sentTo(OWNER).slice(before[0]), [text('core.run.interrupted')]);
  assert.equal(sentTo(PARTNER).length, before[1]);
  assert.equal(rows.find((r) => r.event === 'run_recovered')!.fields.failed, 3);
  assert.equal((await admin.one<{ n: number }>("SELECT count(*)::int AS n FROM agent.runs WHERE state = 'running'"))!.n, 0);
  await k.stop();
  await (await kern({ db })).stop();
  assert.equal(sentTo(OWNER).length, before[0]! + 1);
});

test('Zeitplan career.refresh_market_signals: holt, schreibt über den einen Schreibweg, läuft je Termin einmal', async (t) => {
  await admin.many(`INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, managed_by, metadata) VALUES ('career_planning__kern_erika', 't', NULL, 'lazy', 'x', 'agent', $1::jsonb)`,
    [JSON.stringify({ facts: { target_roles: [{ title: 'Kern-Test Gärtnerin' }], target_locations: ['Musterstadt'] } })]);
  const urls: string[] = [];
  const http: HttpClient = { request: async (req) => { urls.push(req.url); return { status: 200, contentType: 'application/json', body: Buffer.from(''), json: <T>() => ({ maxErgebnisse: 42 }) as T }; } };
  await due('career', 'refresh_market_signals');
  await admin.many("DELETE FROM core.schedule_state WHERE key = 'career.refresh_market_signals'");
  const watched = keyWatch(db);
  t.after(() => watched.db.close());
  const k = await kern({ db: watched.db, packagesDir: join(REPO, 'packages'), crons: ['career.refresh_market_signals'], http });
  // Der Start meldet den eingeschalteten Schlüssel an, ohne Vergangenes nachzuholen.
  assert.equal((await admin.one<{ n: number }>("SELECT count(*)::int AS n FROM core.schedule_state WHERE key = 'career.refresh_market_signals'"))!.n, 1);
  await due('career', 'refresh_market_signals');
  const now = new Date();
  assert.deepEqual((({ cron_keys, last_tick_at }) => [cron_keys, last_tick_at])((await call(k, 'GET', '/health')).body), [[{ key: 'career.refresh_market_signals', enable_key: 'refresh_market_signals' }], null]);
  await k.scheduler.tick(now);
  await k.scheduler.tick(now);
  assert.ok(Date.parse(String((await call(k, 'GET', '/health')).body.last_tick_at)) >= now.getTime());
  assert.equal(urls.length, 1);
  assert.equal(new URL(urls[0]!).searchParams.get('was'), 'Kern-Test Gärtnerin');
  assert.deepEqual(await admin.many("SELECT postings_count, raw FROM career.market_signals WHERE scope_key ILIKE '%rtnerin%'"), [{ postings_count: 42, raw: { maxErgebnisse: 42 } }]);
  const run = (await runOf('career.refresh_market_signals'))!;
  assert.deepEqual([run.state, JSON.parse(run.output!)], ['done', { pairs: 1, upserted: 1 }]);
  assert.deepEqual(await admin.many('SELECT kind, name, ref, ok FROM agent.run_steps WHERE run_id = $1 ORDER BY seq', [run.run_id]), [
    { kind: 'write_started', name: 'career.refresh_market_signals', ref: 'w1', ok: null }, { kind: 'write_finished', name: 'career.refresh_market_signals', ref: 'w1', ok: true }]);
  assert.deepEqual([[...watched.given.keys()], await watched.unread()], [['career.fn_upsert_market_signals'], []]);
  await k.stop();
});

test('Schalter eines Zeitplans heißt anders als der Zeitplan: /health nennt ihn, und core.fn_kern_status liest damit ein und aus', async () => {
  const k = await kern({ db, packagesDir: join(REPO, 'packages'), crons: ['core.check_triggers', 'core.review'] });
  const { cron_keys } = (await call(k, 'GET', '/health')).body;
  await k.stop();
  assert.deepEqual(cron_keys, [{ key: 'core.check_triggers', enable_key: null }, { key: 'core.review', enable_key: 'plan_review' }]);
  const { crons } = await admin.fn<{ crons: JsonObject[] }>('core.fn_kern_status', { keys: cron_keys! });
  assert.deepEqual(crons.map((c) => [c.key, c.enabled]), [['core.check_triggers', null], ['core.review', false]]);
});

test('Zeitplan career.refresh_market_signals: eine Stelle ohne Antwort kostet nur ihr Paar; lehnt die Datenbank ab, gilt der Lauf als gescheitert', async () => {
  for (const [person, role] of [['kern_erika', 'Muster Töpferin'], ['kern_lena', 'Muster Glaserin'], ['kern_kim', 'Muster Webering']]) {
    await admin.many(`INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, managed_by, metadata) VALUES ($1, 't', NULL, 'lazy', 'x', 'agent', $2::jsonb)
      ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata`, [`career_planning__${person}`, JSON.stringify({ facts: { target_roles: [{ title: role }], target_locations: ['Musterstadt'] } })]);
  }
  const http: HttpClient = { request: async (req) => {
    const what = new URL(req.url).searchParams.get('was')!;
    if (what.includes('Töpferin')) throw new KernError('http', 'http_timeout');
    return { status: what.includes('Glaserin') ? 500 : 200, contentType: 'application/json', body: Buffer.from(''), json: <T>() => ({ maxErgebnisse: 7 }) as T };
  } };
  await due('career', 'refresh_market_signals');
  const k = await kern({ db, packagesDir: join(REPO, 'packages'), crons: ['career.refresh_market_signals'], http });
  await k.scheduler.tick();
  const run = (await runOf('career.refresh_market_signals'))!;
  assert.deepEqual([run.state, JSON.parse(run.output!)], ['done', { pairs: 3, upserted: 1 }]);
  assert.deepEqual(await admin.many("SELECT postings_count FROM career.market_signals WHERE scope_key ILIKE '%muster%erin%' OR scope_key ILIKE '%muster%webering%'"), [{ postings_count: 7 }]);
  await k.stop();

  const refusing = faultyDb(db, (real) => ({ tx: (role, work) => real.tx(role, (q) => work({ ...q, many: q.many, one: q.one, fn: (name, p) => (name === 'career.fn_upsert_market_signals' ? Promise.resolve({ ok: false, reason: 'nein' } as never) : q.fn(name, p)) })) }));
  await due('career', 'refresh_market_signals');
  const no = await kern({ db: refusing, packagesDir: join(REPO, 'packages'), crons: ['career.refresh_market_signals'], http });
  await no.scheduler.tick();
  const failed = (await runOf('career.refresh_market_signals'))!;
  assert.deepEqual([failed.state, failed.error_code], ['failed', 'write_rejected']);
  await no.stop();
});

// Der Kern wartet zwischen seinen drei Versuchen 1, 5 und 15 Sekunden.
test('Zeitplan mit unklarem Schreibvorgang: der nächste Durchgang klärt den Lauf', async () => {
  let down = false;
  let cuts = 0;
  const broken = breakWrite(db, { fn: 'core.fn_schedule_sync', afterCommit: async () => { if (cuts++ === 0) { down = true; throw new Error('Verbindung weg'); } }, down: () => down });
  const dir = packages(cronFile('fest', "async (ctx) => { await ctx.write({ fn: 'core.fn_schedule_sync', role: 'host' }, { keys: ['career.unklar'] }); return {}; }"));
  await due('career', 'fest');
  const k = await kern({ db: broken, packagesDir: dir, crons: ['career.fest'] });
  const running = k.scheduler.tick();
  await until(() => down, 'Datenbank fällt weg');
  await running;
  const unclear = (await runOf('career.fest'))!;
  assert.equal(unclear.state, 'running');
  down = false;
  // Inzwischen kann der nächste Termin fällig sein; geprüft wird genau der unklare Lauf.
  await k.scheduler.tick();
  assert.equal((await admin.one<{ error_code: string | null }>('SELECT error_code FROM agent.runs WHERE run_id = $1', [unclear.run_id]))!.error_code, 'interrupted');
  await k.stop();
});

test('Zeitplan darf nicht mit der Rolle eines fremden Pakets schreiben', async () => {
  await due('career', 'fremd');
  const before = sentTo(OWNER).length;
  await admin.many('DELETE FROM agent.morning_notes');
  const k = await kern({ db, packagesDir: packages(cronFile('fremd', "async (ctx) => { await ctx.write({ fn: 'finance.fn_x', role: 'finance_rw' }, {}); return {}; }")), crons: ['career.fremd'] });
  await k.scheduler.tick();
  assert.equal((await runOf('career.fremd'))!.error_code, 'write_role_of_other_package');
  assert.deepEqual([sentTo(OWNER).slice(before), await waitingAlarms(admin)], [[], ['cron career.fremd write_role_of_other_package']]);
  await k.stop();
});

test('Zeitplan: Schreiben scheitert technisch, genau ein Alarm vom Zeitplaner', async () => {
  await due('career', 'fest');
  const before = sentTo(OWNER).length;
  await admin.many('DELETE FROM agent.morning_notes');
  const k = await kern({ db, packagesDir: packages(cronFile('fest', "async (ctx) => { await ctx.write({ fn: 'core.fn_gibt_es_nicht', role: 'host' }, {}); return {}; }")), crons: ['career.fest'] });
  await k.scheduler.tick();
  const run = (await runOf('career.fest'))!;
  assert.deepEqual([run.state, run.error_code], ['failed', 'write_failed']);
  assert.deepEqual([sentTo(OWNER).slice(before), await waitingAlarms(admin)], [[], ['cron career.fest write_failed']]);
  await k.stop();
});

test('Zeitplan bekommt den Chat des Owners, Texte in dessen Sprache und nur die Zugangsdaten seines Pakets', async () => {
  await due('career', 'fest');
  const run = `async (ctx) => {
    const r = await ctx.texts({ keys: ['core.run.interrupted'] });
    let foreign = false;
    try { ctx.secret('DEMO_FREMD'); } catch (err) { foreign = err.code === 'secret_not_declared'; }
    await ctx.tg.sendText(ctx.ownerChatId, r.text('core.run.interrupted') + ' ' + r.val({ kind: 'bool', value: true }));
    return { own: ctx.secret('DEMO_TOKEN') === 'test-fake-token', empty: ctx.secret('DEMO_LEER') === undefined, foreign, pure: ctx.renderer({ lang: 'ko', locale: 'ko-KR', t: {} }).lang === 'ko' };
  }`;
  const dir = packages(cronFile('fest', run), { credentials: { demo: { env: { DEMO_TOKEN: {}, DEMO_LEER: {} } } } });
  const before = sentTo(OWNER).length;
  const { log, rows } = collectLog();
  const k = await kern({ db, packagesDir: dir, crons: ['career.fest'], secrets: { DEMO_TOKEN: 'test-fake-token', DEMO_FREMD: 'test-fake-fremd' }, log });
  await k.scheduler.tick();
  const done = (await runOf('career.fest'))!;
  assert.deepEqual([done.state, JSON.parse(done.output ?? '{}')], ['done', { own: true, empty: true, foreign: true, pure: true }], JSON.stringify(done));
  assert.deepEqual(sentTo(OWNER).slice(before), [`${text('core.run.interrupted')} ${text('core.fmt.yes')}`]);
  assert.ok(!JSON.stringify(rows).includes('test-fake'));
  await k.stop();
});

test('Stopp mit Frist 0: der Lauf bleibt offen, der nächste Start beendet ihn', async () => {
  await due('career', 'fest');
  const dir = packages(cronFile('fest', '() => new Promise(() => {})'));
  const k = await kern({ db, packagesDir: dir, crons: ['career.fest'] });
  const before = sentTo(OWNER).length;
  void k.scheduler.tick();
  await until(async () => (await runOf('career.fest'))?.state === 'running', 'Zeitplan läuft');
  await k.stop({ waitMs: 0 });
  assert.equal((await runOf('career.fest'))!.state, 'running');
  await (await kern({ db, packagesDir: dir })).stop();
  assert.deepEqual([(await runOf('career.fest'))!.error_code, sentTo(OWNER).length], ['interrupted', before]);
});

test('Falsche Namen und fehlende Rechte: Teil abgeschaltet, eine Meldung an den Owner', async () => {
  const tool = `export default { kind: 'write', description: 'd', action: 'a', fields: {}, write: { fn: 'career.fn_x', role: 'career_rw' }, params: () => ({}), card: () => ({}), result: (r) => r };`;
  const dir = packages({ 'kern/tools/w.ts': tool }, { approval_matrix: { 'agent.career.tool_w': { tier: 'self' } } });
  const good = await kern({ db, packagesDir: dir });
  assert.deepEqual([good.registry.problems, good.registry.tools.size], [[], 1]);
  await good.stop();
  await admin.many('REVOKE EXECUTE ON FUNCTION core.fn_run_write_finished(jsonb) FROM career_rw');
  const before = sentTo(OWNER).length;
  try {
    const bad = await kern({ db, packagesDir: dir, crons: ['career.tippfehler'], agents: ['niemand'] });
    assert.deepEqual(bad.registry.problems.map((p) => p.problem), ['role_may_not_finish_write', 'not_loaded: niemand', 'not_loaded: career.tippfehler']);
    assert.equal(bad.registry.tools.size, 0);
    await bad.stop();
    assert.equal(sentTo(OWNER).slice(before).filter((t) => t.includes('definition_problem')).length, 1);
  } finally { await admin.many('GRANT EXECUTE ON FUNCTION core.fn_run_write_finished(jsonb) TO career_rw'); }
});

test('KERN_AGENTS gilt für jedes Gerät: Der Agent eines nicht installierten Pakets ist kein Problem, ein Tippfehler und ein fehlender Agent eines installierten schon', async () => {
  const packagesDir = packages({}, { provides: { agents: [{ name: 'ohne_datei', router_description: 'x' }] } });
  mkdirSync(join(packagesDir, 'beta'));
  writeFileSync(join(packagesDir, 'beta', 'manifest.json'), '{"name":"beta","provides":{"agents":[{"name":"nicht_da"}]}}');
  for (const [agents, want] of [[['nicht_da'], []], [['nicht_da', 'niemand', 'ohne_datei'], ['not_loaded: niemand', 'not_loaded: ohne_datei']]] as const) {
    const before = sentTo(OWNER).length;
    const k = await kern({ db, packagesDir, agents: [...agents] });
    assert.deepEqual(k.registry.problems, want.map((problem) => ({ where: 'KERN_AGENTS', problem })));
    await k.stop();
    assert.equal(sentTo(OWNER).length - before, want.length ? 1 : 0);
  }
});

test('Eingang aus, oder ein Agent eines installierten Pakets fehlt: Der Dienst läuft und holt nichts ab; nur bei KERN_INGRESS=on sagt er es, einmal und mit Namen', async () => {
  // Liegt nichts bereit, schreibt die Attrappe einen Abruf nicht mit.
  await m.tgPush(messageUpdate(9001, PARTNER, '/help'));
  const packagesDir = packages({}, { provides: { agents: [{ name: 'fehlt', router_description: 'x' }] } });
  mkdirSync(join(packagesDir, 'core'));
  writeFileSync(join(packagesDir, 'core', 'manifest.json'), '{"name":"core","provides":{"agents":[{"name":"orchestrator"}]}}');
  const problems = [{ where: 'core/agents/orchestrator.ts', problem: 'tool_missing: fehlt' }, { where: 'KERN_INGRESS', problem: 'ingress_agents_missing: fehlt' }];
  for (const [name, o, missing] of [['an, Agenten fehlen', { ingress: true, packagesDir }, ['fehlt']], ['aus', { packagesDir }, []], ['aus, mit Teilen', { ingress: commandIngress({}), ingressOff: true }, []]] as const) {
    const before = sentTo(OWNER).length;
    const k = await kern({ db, ...o });
    const { body } = await call(k, 'GET', '/health');
    await k.stop();
    assert.deepEqual([body.ok, body.ingress], [true, { on: false, last_ok_at: null, failures: 0, blocked: null, ...(missing.length ? { agents_missing: missing } : {}) }], name);
    assert.deepEqual([k.registry.problems, k.registry.agents.has('orchestrator')], [missing.length ? problems : [], false], name);
    assert.equal(sentTo(OWNER).slice(before).filter((t) => t.includes('definition_problem')).length, missing.length ? 1 : 0, name);
    assert.deepEqual([m.tgCalls('getUpdates'), await admin.many('SELECT 1 FROM agent.tg_updates')], [[], []], name);
  }
  const fetched = async (offset?: number) => (await (await fetch(`${m.tgUrl}/bottest-fake-bot/getUpdates`, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ offset }) })).json() as { result: unknown[] }).result.length;
  assert.deepEqual([await fetched(), await fetched(9002)], [1, 0], 'die Nachricht lag noch bereit; der nächste Test beginnt leer');
});

test('Scheitert der Weg einer Nachricht oder eines Tipps, erfährt es der Owner, und wer schrieb, bekommt eine Antwort, auch wenn die Datenbank gerade weg ist; ein Fremder nicht', async () => {
  let away = 1;
  const broken = faultyDb(db, (real) => ({ as: (role) => {
    const q = real.as(role);
    const bad = (code: string) => Promise.reject(new KernError('db', code));
    return { ...q,
      one: (sql, p) => (sql.includes("'transcription'") ? bad('db_57014') : sql.includes('fn_run_sender') && away-- > 0 ? bad('db_unreachable') : q.one(sql, p)),
      fn: (name, p) => (name === 'agent.fn_ingress_context' && Number(p.telegram_user_id) !== CHILD ? bad('db_57014') : q.fn(name, p)) };
  } }));
  await admin.many('DELETE FROM agent.morning_notes');
  const k = await kern({ db: broken, ingress: commandIngress({}) });
  const voice = messageUpdate(9104, CHILD, '');
  delete voice.message!.text;
  voice.message!.voice = { file_id: 'kern_ton' };
  const updates = [messageUpdate(9101, PARTNER, '/help'), tapUpdate(9102, PARTNER, 'help:overview'), messageUpdate(9103, STRANGER, '/help'), voice];
  for (const u of updates) await m.tgPush(u);
  const codes = () => admin.many<{ code: string }>("SELECT code FROM agent.tg_updates WHERE state = 'done' AND update_id BETWEEN 9101 AND 9104");
  await until(async () => (await codes()).length === 4, 'alle vier erledigt');
  await k.stop();
  assert.deepEqual(await codes(), updates.map(() => ({ code: 'db_57014' })));
  assert.deepEqual([sentTo(PARTNER), sentTo(CHILD), sentTo(STRANGER)], [Array(2).fill(text('core.dispatch.no_answer')), [text('core.dispatch.no_answer')], []]);
  assert.deepEqual(await admin.many('SELECT execution_id FROM agent.thinking_lease'), [], 'keine Anzeige unter der Absage');
  assert.ok((await waitingAlarms(admin)).some((a) => a.endsWith(' db_57014')), 'Meldung an den Owner');
});

test('Ohne Owner nimmt der Dienst den Code zum Koppeln an und schickt nichts an ein leeres Konto; der Neustart mit Owner antwortet auf dieselbe Nachricht nicht noch einmal', async (t) => {
  const own = await freshDb();
  t.after(own.drop);
  await household(own.admin);
  const person = { last_name: 'Muster', birth_date: '1980-05-20', language: 'de' };
  await writeFamily(own.admin, [{ ...person, person_id: 'kern_erika', first_name: 'Erika', role: 'owner' }, { ...person, person_id: 'kern_nora', first_name: 'Nora', role: 'partner' }]);
  await own.admin.many(`INSERT INTO agent.pairing_state (role, person_id, challenge, expires_at)
    VALUES ('owner', NULL, 'ErfundenerCode7', now() + interval '1 hour'), ('partner', 'kern_nora', 'ErfundeneEinladung7', now() + interval '1 hour')`);
  const before = m.tgCalls('sendMessage').length;
  const sent = () => m.tgCalls('sendMessage').slice(before).map((c) => [String(c.body.chat_id), String(c.body.text)]);
  const done = async (...ids: number[]) => {
    await until(async () => (await own.admin.many("SELECT 1 FROM agent.tg_updates WHERE state = 'done' AND code IS NULL AND update_id = ANY($1::bigint[])", [ids])).length === ids.length, `erledigt: ${ids.join(', ')}`);
  };
  const [guest, member, owner] = [900701, 900702, 900703];

  const alone = await kern({ db: own.db, ingress: commandIngress({}), ownerChatId: '' });
  await m.tgPush(messageUpdate(9201, guest, 'Hallo'));
  await m.tgPush(messageUpdate(9202, member, '/start ErfundeneEinladung7'));
  await done(9201, 9202);
  const waiting = [String(member), text('core.orch.member_waiting').replace('{owner}', 'Erika')];
  assert.deepEqual(sent(), [waiting], 'der Fremde hört nichts, das Mitglied wartet, und nichts geht an ein leeres Konto');
  const pair = messageUpdate(9203, owner, '/start ErfundenerCode7');
  await m.tgPush(pair);
  await done(9203);
  const paired = [String(owner), text('core.orch.pairing_ok')];
  assert.deepEqual(sent(), [waiting, paired]);
  await alone.stop();

  const next = await kern({ db: own.db, ingress: commandIngress({}), ownerChatId: owner });
  await m.tgPush(pair);
  await m.tgPush(messageUpdate(9204, guest + 10, 'Hallo'));
  await done(9203, 9204);
  await next.stop();
  assert.deepEqual(sent().slice(2).map(([chat]) => chat), [String(owner)], 'nur die Meldung über den zweiten Fremden');
  assert.deepEqual(sent().filter(([, body]) => body === paired[1]), [paired]);
});

test('KERN_INGRESS=on ohne fremde Teile: Der Dienst baut Verteiler, Antwort und Knopf-Wege selbst; ein Fach-Agent eines nicht installierten Pakets wird nicht angeboten', async () => {
  await admin.many("UPDATE core.package_registry SET status = 'installing' WHERE package = 'finance'");
  await runSql(db, `CREATE FUNCTION core.fn_kern_list(p jsonb) RETURNS jsonb LANGUAGE sql AS $$ SELECT '{"ok":true,"route":"list","package":"career","list":"x"}'::jsonb $$;
    CREATE FUNCTION core.fn_kern_rows(p jsonb) RETURNS jsonb LANGUAGE sql AS $$ SELECT '{"ok":true,"v":1,"count":1,"gaps":{"total":0},"card":{"headline":"Liste","groups":[{"key":"a","rows":[{"name":"Musterfirma"}]}]}}'::jsonb $$;
    INSERT INTO core.chat_lists (list_key, package, handler_fn, ord) VALUES ('x', 'career', 'core.fn_kern_rows', 99);
    INSERT INTO core.callback_handlers (prefix, handler_fn, member_permeable, package) VALUES ('list', 'core.fn_kern_list', true, 'core') ON CONFLICT (prefix) DO UPDATE SET handler_fn = EXCLUDED.handler_fn, member_permeable = true;
    INSERT INTO core.callback_handlers (prefix, handler_fn, member_permeable, package) VALUES ('handoff', 'core.fn_handle_handoff_cb', true, 'core') ON CONFLICT DO NOTHING;
    INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, kind, text, status) VALUES ('career', 'career', 'kern_lena', 's', 'other', 'Kern-Test Kurs', 'open')`);
  await seedRegistries(admin, 'career');
  await m.scenarios([{ match: 'Verdrahtung', calls: [{ tool: 'Call_agent_guide', args: {} }], final: 'Antwort der Einrichtung.', final_router: 'NOFRAME' }, { match: 'Hallo', calls: [], final: 'Hallo Erika!' }]);
  try {
    const k = await kern({ db, ingress: true, packagesDir: join(REPO, 'packages') });
    assert.deepEqual([k.registry.problems, k.registry.agents.get('orchestrator')?.tools.map((t) => 'agent' in t && t.agent)], [[], ['monitor', 'guide', 'career_advisor', 'estate_advisor', 'paperless_assistant']]);
    const before = sentTo(PARTNER).length;
    await m.tgPush(messageUpdate(9051, PARTNER, 'Verdrahtung'));
    await m.tgPush(tapUpdate(9052, PARTNER, 'list:career:x'));
    await m.tgPush(messageUpdate(9053, OWNER, 'Hallo'));
    await m.tgPush(tapUpdate(9054, PARTNER, 'handoff:career:1:text'));
    await until(async () => (await admin.many("SELECT 1 FROM agent.tg_updates WHERE update_id IN (9051, 9052, 9053, 9054) AND state = 'done'")).length === 4
      && !(await admin.many('SELECT 1 FROM agent.runs WHERE turn IS NOT NULL')).length, 'alle beantwortet');
    await k.stop();
    const got = sentTo(PARTNER).slice(before);
    const overview = got.filter((x) => x.includes('Kern-Test Kurs'));
    assert.equal(overview.length, 1, 'Übersicht der vereinbarten Einträge als Text');
    assert.deepEqual(got.filter((x) => !overview.includes(x)).sort(), ['Antwort der Einrichtung.', '<b>Liste</b>\n\n<b>Musterfirma</b>'].sort());
    assert.deepEqual(m.tgCalls('sendSticker').map((c) => String(c.body.chat_id)), [String(OWNER)], 'Sticker zum Gruß');
  } finally { await admin.many("UPDATE core.package_registry SET status = 'active' WHERE package = 'finance'"); }
});

test('Werkzeug, das sendet: nach der Karte braucht es nur die Anmeldung für die Karten-Texte, ohne Karte gar keine', async () => {
  const tool = `export default { kind: 'send', description: 'd', action: 'a', fields: {}, params: () => ({}), card: () => ({}), send: async () => ({}) };`;
  const now = `export default { kind: 'send_now', description: 'd', noCard: 'grund', fields: {}, run: async () => ({}) };`;
  const dir = packages({ 'kern/tools/s.ts': tool, 'kern/tools/sofort.ts': now }, { approval_matrix: { 'agent.career.tool_s': { tier: 'self' } } });
  const good = await kern({ db, packagesDir: dir });
  assert.deepEqual([good.registry.problems, [...good.registry.tools.keys()]], [[], ['career:s', 'career:sofort']]);
  await good.stop();
  const mute = await kern({ db: faultyDb(db, (real) => ({ hasRole: (role) => role !== 'core_ro' && real.hasRole(role) })), packagesDir: dir });
  assert.deepEqual([mute.registry.problems, [...mute.registry.tools.keys()]], [[{ where: 'career:s', problem: 'card_role_login_missing' }], ['career:sofort']]);
  await mute.stop();
});

test('Nicht installiertes Paket: weder Agent noch Zeitplan, kein Problem und keine Meldung, obwohl seine Rollen fehlen', async () => {
  const dir = packages({
    ...cronFile('fest', 'async () => ({})'),
    'kern/tools/w.ts': `export default { kind: 'write', description: 'd', action: 'a', fields: {}, write: { fn: 'career.fn_x', role: 'career_rw' }, params: () => ({}), card: () => ({}), result: (r) => r };`,
    'kern/tools/sql.ts': `export default { kind: 'read', description: 'd', fields: {}, role: 'career_ro', run: async () => null };`,
    'kern/agents/berater.ts': `export default { name: 'berater', usageName: 'u', model: { configKey: 'm', effort: 'low', maxTokens: 10 }, maxIterations: 3, memory: null, gates: { packageActive: true, coreOnboarding: false }, context: { agentName: 'x', manifest: false }, tools: [{ use: 'career:w' }] };`,
  }, { approval_matrix: { 'agent.career.tool_w': { tier: 'self' } }, provides: { agents: [{ name: 'berater', router_description: 'r' }] } });
  const noRoles = () => faultyDb(db, (real) => ({ hasRole: (role) => !role.startsWith('career_') && real.hasRole(role) }));
  const before = sentTo(OWNER).length;
  const seen = async (status: string, o: Partial<KernOptions> = {}) => {
    await admin.many("UPDATE core.package_registry SET status = $1 WHERE package = 'career'", [status]);
    const k = await kern({ db, packagesDir: dir, ...o });
    await k.stop();
    return [[...k.registry.agents.keys()], [...k.registry.crons.keys()], k.registry.problems.map((p) => p.problem)];
  };
  try {
    // Ein abgebrochener Einbau zählt noch nicht als installiert.
    assert.deepEqual(await seen('installing', { db: noRoles() }), [[], [], []]);
    assert.equal(sentTo(OWNER).length, before);
    assert.deepEqual(await seen('inactive'), [['berater'], ['career.fest'], []]);
    assert.deepEqual(await seen('active', { db: noRoles() }), [[], ['career.fest'], ['role_login_missing', 'tool_missing: career:w', 'role_login_missing']]);
  } finally { await admin.many("UPDATE core.package_registry SET status = 'active' WHERE package = 'career'"); }
});

test('Dienst eines nicht installierten Pakets: der Agent bleibt und bekommt den Hinweis', async () => {
  await m.scenarios([{ match: 'kern: dienst fehlt', per_run: true, calls: [{ tool: 'tool_lookup', args: { query: 'Erle' } }], final: 'fertig' }]);
  const services = await admin.many<{ row: JsonObject }>("DELETE FROM core.services s WHERE s.package = 'demo_svc' RETURNING to_jsonb(s) AS row");
  const registered = await admin.many<{ row: JsonObject }>("DELETE FROM core.package_registry p WHERE p.package = 'demo_svc' RETURNING to_jsonb(p) AS row");
  assert.deepEqual([services.length, registered.length], [1, 1]);
  try {
    const k = await kern({ db });
    assert.deepEqual([[...k.registry.agents.keys()].sort(), k.registry.problems], [['demo_agent', 'demo_router'], []]);
    const r = await k.runner.start({ agent: 'demo_router', task: 'kern: dienst fehlt', chat_id: String(OWNER), deliver: 'poll' });
    assert.ok(r.status === 'done', JSON.stringify(r));
    assert.deepEqual(r.steps.map((x) => x.result), [{ ok: false, error: 'unknown_service', hint: 'The tool "demo_svc:lookup" is not registered on this installation. Do not retry; tell the user the feature is currently not available.' }]);
    await k.stop();
  } finally {
    await admin.many('INSERT INTO core.package_registry SELECT * FROM jsonb_populate_record(NULL::core.package_registry, $1::jsonb)', [JSON.stringify(registered[0]!.row)]);
    await admin.many('INSERT INTO core.services SELECT * FROM jsonb_populate_record(NULL::core.services, $1::jsonb)', [JSON.stringify(services[0]!.row)]);
  }
});

// Fertige Antwort, die seit fünf Minuten niemand abholt.
async function leftOver(output: string): Promise<string> {
  const { run_id } = await admin.fn<{ run_id: string }>('agent.fn_run_start', { kind: 'agent', name: 'demo_agent', chat_id: String(OWNER), task: 'x', deliver: 'poll' });
  await admin.fn('agent.fn_run_finish', { run_id, state: 'done', output });
  await admin.many("UPDATE agent.runs SET finished_at = now() - interval '5 minutes' WHERE run_id = $1", [run_id]);
  return run_id;
}

test('Antwort, die niemand abholt: der Durchgang sendet sie, aber erst nach der eingestellten Wartezeit ab dem Start', async (t) => {
  await leftOver('Kern-Test: liegen geblieben');
  const wait = (s: number) => admin.many("UPDATE core.config SET value = $1 WHERE category = 'runtime' AND key = 'uncollected_after_s'", [String(s)]);
  await wait(120);
  t.after(() => wait(90));
  const k = await kern({ db });
  const left = (): number => sentTo(OWNER).filter((x) => x === 'Kern-Test: liegen geblieben').length;
  t.mock.timers.enable({ apis: ['Date'], now: Date.now() });
  t.mock.timers.tick(115_000);
  await k.scheduler.tick();
  await sleep(300);
  assert.equal(left(), 0);
  t.mock.timers.tick(10_000);
  await k.scheduler.tick();
  t.mock.timers.reset();
  await until(() => left() === 1, 'Antwort gesendet');
  await k.stop();
});

test('Selbst senden und Stopp: Nach dem Stopp beginnt es nicht mehr; begonnen wartet es nicht auf die Karten, und der Stopp wartet darauf', async (t) => {
  const output = 'Kern-Test: beim Stopp unterwegs';
  const id = await leftOver(output);
  const taken = async () => (await admin.one<{ by: string | null }>('SELECT collected_by AS by FROM agent.runs WHERE run_id = $1', [id]))!.by === 'kern';
  // Vermerkt, aber noch nicht gesendet: Wer jetzt endet, verliert die Antwort.
  const slow = faultyDb(db, (real) => ({ as: (role) => {
    const q = real.as(role);
    return { ...q, fn: async <T>(name: FnName, p: JsonObject): Promise<T> => {
      const r = await q.fn<T>(name, p);
      if (name === 'agent.fn_run_take_uncollected') await sleep(1_000);
      return r;
    } };
  } }));
  let ahead = 0;
  const real = Date.now.bind(Date);
  t.mock.method(Date, 'now', () => real() + ahead);

  const first = await kern({ db: slow });
  ahead += 91_000;
  void first.scheduler.tick();
  await first.stop();
  assert.deepEqual([await taken(), sentTo(OWNER).includes(output)], [false, false]);

  const k = await kern({ db: slow });
  ahead += 91_000;
  const cards = Promise.withResolvers<number>();
  t.mock.method(k.parking, 'sweep', () => cards.promise);
  void k.scheduler.tick();
  await until(taken, 'Antwort vermerkt, während der Durchgang über die Karten noch läuft');
  assert.equal(sentTo(OWNER).includes(output), false);
  cards.resolve(0);
  await k.stop();
  assert.equal(sentTo(OWNER).filter((x) => x === output).length, 1);
});

test('Lese-Werkzeug mit eigener Rolle ohne Anmeldung: der Start meldet es, das Werkzeug bleibt', async () => {
  const read = (role: string) => `export default { kind: 'read', description: 'd', fields: {}, ${role} run: async () => null };`;
  const dir = packages({ 'kern/tools/frei.ts': read(''), 'kern/tools/sql.ts': read("role: 'career_ro',") });
  const good = await kern({ db, packagesDir: dir });
  assert.deepEqual(good.registry.problems, []);
  await good.stop();
  const before = sentTo(OWNER).length;
  const { log, rows } = collectLog();
  const k = await kern({ db: faultyDb(db, (real) => ({ hasRole: (role) => role !== 'career_ro' && real.hasRole(role) })), packagesDir: dir, log });
  assert.deepEqual([k.registry.problems, k.registry.tools.size], [[{ where: 'career:sql', problem: 'role_login_missing' }], 2]);
  assert.deepEqual(rows.filter((r) => r.event === 'definition_problem').map((r) => r.fields), [{ where: 'career:sql', problem: 'role_login_missing' }]);
  await k.stop();
  assert.equal(sentTo(OWNER).slice(before).filter((t) => t.includes('definition_problem')).length, 1);
});

test('Werkzeug im laufenden Dienst: Datei von Telegram, Texte und Zugangsdaten kommen an', async (t) => {
  await m.scenarios([{ match: 'kern: verdrahtet', per_run: true, calls: [{ tool: 'tool_list_notes', args: {} }], final: 'fertig' }]);
  const k = await kern({ db });
  const { def } = k.registry.tools.get('demo:list_notes')!;
  assert.ok(def.kind === 'read');
  t.mock.method(def, 'run', async (_input: unknown, ctx: ReadContext) => {
    const file = await ctx.files.fetch('kern_datei');
    let secret = 'gelesen';
    try { ctx.secret('DEMO_TOKEN'); } catch (err) { secret = (err as KernError).code; }
    return { file: file.ok && file.bytes.length > 0, secret, text: (await ctx.texts({ chatId: ctx.chatId, keys: ['core.fmt.no'] })).text('core.fmt.no'), household: ctx.household };
  });
  const r = await k.runner.start({ agent: 'demo_agent', task: 'kern: verdrahtet', chat_id: String(OWNER), deliver: 'poll' });
  assert.ok(r.status === 'done', JSON.stringify(r));
  assert.deepEqual(r.steps.map((x) => x.result), [{ file: true, secret: 'secret_not_declared', text: text('core.fmt.no'), household: true }]);
  await k.stop();
});

test('Gescheiterter Start gibt den Platz wieder frei', async () => {
  await assert.rejects(kern({ db, packagesDir: '/gibt/es/nicht' }));
  await (await kern({ db })).stop();
});

const APP = 'app-11111111-2222-4333-8444-555555555555';
const appStatus = (port: number): Promise<number> => fetch(`http://127.0.0.1:${port}/webhook/${APP}`, { headers: { connection: 'close' } }).then(async (r) => { await r.text(); return r.status; }, () => 0);

test('Übersicht: Ist ihr Port belegt, läuft der Bot trotzdem, und sie kommt von selbst, sobald er frei ist; ohne Schalter lauscht nichts', async (t) => {
  const port = await freePort();
  const off = await kern({ db });
  assert.deepEqual(['app' in (await call(off, 'GET', '/health')).body, await appStatus(5678)], [false, 0]);
  await off.stop();

  // Wie n8n: alle Adressen des Verbunds.
  const other = createServer((c) => { c.destroy(); });
  t.after(() => { other.close(); });
  await new Promise<void>((resolve) => { other.listen(port, resolve); });
  const { log, rows } = collectLog();
  const k = await kern({ db, log, packagesDir: join(REPO, 'packages'), app: { path: APP, port }, ingress: commandIngress({}) });
  const health = async () => { const { status, body } = await call(k, 'GET', '/health'); return [status, body.ok, body.app]; };
  assert.deepEqual(await health(), [200, true, { listening: false }]);
  await m.tgPush(messageUpdate(9301, PARTNER, '/help'));
  await until(async () => (await admin.many("SELECT 1 FROM agent.tg_updates WHERE update_id = 9301 AND state = 'done'")).length === 1, 'Nachricht bearbeitet');
  await sleep(2_500);
  assert.deepEqual(rows.filter((r) => r.fields.where === 'app').map((r) => r.fields.code), ['app_port_busy'], 'einmal, nicht je Versuch');
  await new Promise((resolve) => { other.close(resolve); });
  await until(async () => (await appStatus(port)) === 200, 'Übersicht kommt', 8_000);
  assert.deepEqual(await health(), [200, true, { listening: true }]);
  await k.stop();
  assert.ok(!JSON.stringify(rows).includes(APP));
});

test('Übersicht beim Beenden: Sie antwortet, solange eine Antwort ausläuft, und schließt nach dem inneren Eingang', async () => {
  const port = await freePort();
  const gate = Promise.withResolvers<void>();
  let held = 0;
  // Der Zustand hängt: So lange schließt der innere Eingang noch, neue Anfragen nimmt er nicht mehr an.
  const slow = faultyDb(db, (real) => ({ as: (role) => {
    const q = real.as(role);
    return { ...q, one: async (sql, p) => { if (sql.includes("state = 'waiting'")) { held++; await gate.promise; } return q.one(sql, p); } };
  } }));
  const k = await kern({ db: slow, packagesDir: join(REPO, 'packages'), app: { path: APP, port } });
  assert.equal(await appStatus(port), 200);
  const hanging = fetch(`${k.url}/health`).then((r) => r.status, () => 0);
  await until(() => held === 1, 'Zustand hängt');
  const ended = k.stop();
  await until(() => fetch(`${k.url}/gibt-es-nicht`).then(() => false, () => true), 'innerer Eingang zu');
  assert.equal(await appStatus(port), 200, 'die Übersicht ist noch da');
  gate.resolve();
  await Promise.all([ended, hanging]);
  assert.equal(await appStatus(port), 0);
});

test('Übersicht beim Beenden: Eine gerade gespeicherte Aktion schickt ihre Nachricht noch, auch wenn der Bot sonst nichts zu tun hat', async (t) => {
  const port = await freePort();
  const gate = Promise.withResolvers<void>();
  t.after(() => { gate.resolve(); });
  let asked = false;
  const slow = faultyDb(db, (real) => ({ tx: (role, work) => real.tx(role, (q) => work({ ...q, one: async <T extends object>(sql: string, p?: readonly unknown[]) => {
    if (!sql.includes('core.fn_app_screen')) return q.one<T>(sql, p);
    asked = true;
    await gate.promise;
    return { r: { ok: true, toast: 'Kommt.', close: true, send: { kind: 'message', messages: [{ chat_id: String(OWNER), text: 'Aus der Übersicht 77' }], failed_toast: 'Ging nicht.' } } } as unknown as T;
  } })) }));
  const k = await kern({ db: slow, packagesDir: join(REPO, 'packages'), app: { path: APP, port } });
  const reply = fetch(`http://127.0.0.1:${port}/webhook/${APP}`, { method: 'POST', body: '{}' }).then((r) => r.status, () => 0);
  await until(() => asked, 'Abfrage läuft');
  let over = false;
  const ended = k.stop().then(() => { over = true; });
  // Länger als die Sekunde, nach der die Leitung gekappt wird.
  await sleep(1_500);
  assert.equal(over, false, 'der Dienst wartet auf die Aktion');
  gate.resolve();
  await Promise.all([ended, reply]);
  assert.equal(m.tgCalls('sendMessage').filter((c) => c.body.text === 'Aus der Übersicht 77').length, 1);
});

test('Übersicht: Absturz und gescheiterter Start geben ihren Port frei', async () => {
  const port = await freePort();
  const o = { db, packagesDir: join(REPO, 'packages'), app: { path: APP, port } };
  await (await kern(o)).kill();
  assert.equal(await appStatus(port), 0);
  const steps: unknown[] = [];
  const log: Log = (event, f = {}) => { if (f.where === 'app') steps.push(f.step); if (event === 'kern_ready') throw new Error('Start scheitert nach dem Öffnen'); };
  await assert.rejects(kern({ ...o, log }), /nach dem Öffnen/);
  assert.deepEqual([steps, await appStatus(port)], [['listening'], 0]);
});

// Wie viele Millisekunden stop_grace_period des Dienstes kern zu kurz ist; null bei ausgeschaltetem Eingang. 10 s bleiben für begonnene Schreibvorgänge.
function graceMissing(compose: string): number | null {
  const service = /^ {2}kern:\r?\n((?: {3,}.*\r?\n|\s*\r?\n)*)/m.exec(compose)?.[1] ?? '';
  const ingress = /^ {6}KERN_INGRESS: "(on|off)"/m.exec(service)?.[1];
  const grace = /^ {4}stop_grace_period: (\d+)s(?!\S)/m.exec(service)?.[1];
  assert.ok(ingress && grace, 'KERN_INGRESS oder stop_grace_period (in Sekunden) des Dienstes kern in compose.yml nicht gefunden');
  return ingress === 'off' ? null : Math.max(0, STOP_WAIT_MS + ABORT_WAIT_MS + 10_000 - Number(grace) * 1000);
}

test('Docker lässt dem Dienst beim Stopp genug Zeit für laufende Antworten', (t) => {
  const missing = graceMissing(readFileSync(join(REPO, 'provisioning', 'compose', 'compose.yml'), 'utf8'));
  if (missing === null) { t.skip('Eingang aus: Die Antworten sendet noch n8n'); return; }
  assert.equal(missing, 0, 'stop_grace_period ist um so viele Millisekunden zu kurz');
});

// Laufende Antworten bekommen 120 s wie bei n8n (UPGRADE_DRAIN_SECS), dazu 5 s und 10 s: 135 s.
test('Eine zu kurze Frist in compose.yml fällt auf, sobald der Eingang an ist', () => {
  const compose = (ingress: string, grace: string): string =>
    `services:\n  kern:\n    stop_grace_period: ${grace}   # Rest\n    environment:\n      KERN_INGRESS: "${ingress}"\n\n  master:\n    stop_grace_period: 300s\n`;
  for (const [ingress, grace, want] of [['on', '40s', 95_000], ['on', '134s', 1000], ['on', '135s', 0], ['on', '150s', 0], ['off', '40s', null]] as const) {
    assert.equal(graceMissing(compose(ingress, grace)), want, `${ingress} ${grace}`);
  }
  assert.throws(() => graceMissing(compose('on', '2m30s')), /nicht gefunden/);
});

test('Eigener Prozess: meldet sich, endet auf SIGTERM mit 0, bei falscher Einstellung mit 1', async (t) => {
  const bad = await launchKern({ db }, { KERN_SECRET: 'zu-kurz' });
  assert.equal(await bad.code, 1);
  assert.ok(bad.out().includes('"invalid_kern_secret"') && !bad.out().includes('zu-kurz'));

  // Ohne Anmeldung für core_ro hat keine Karte einen Text: Das meldet der Start, nicht erst der erste Eintrag.
  const mute = await launchKern({ db }, { CORE_RO_PASSWORD: '' });
  t.after(() => { mute.child.kill('SIGKILL'); });
  await mute.ready();
  const health = await (await fetch(`${mute.url}/health`)).json() as JsonObject;
  assert.ok(Number(health.problems) >= 4 && mute.out().includes('"card_role_login_missing"'), JSON.stringify(health));
  mute.child.kill('SIGTERM');
  assert.equal(await mute.code, 0);

  const main = await launchKern({ db });
  t.after(() => { main.child.kill('SIGKILL'); });
  await main.ready();
  assert.equal((await fetch(`${main.url}/health`)).status, 200);
  const second = await launchKern({ db });
  assert.equal(await second.code, 1);
  assert.ok(second.out().includes('"already_running"'));
  main.child.kill('SIGTERM');
  assert.equal(await main.code, 0);
  for (const line of main.out().trim().split('\n')) assert.ok((JSON.parse(line) as { event: string }).event, line);
  assert.ok(!main.out().includes('test-fake') && !main.out().includes(SECRET));
});
