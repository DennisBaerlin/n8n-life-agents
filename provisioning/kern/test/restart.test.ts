// Neustart und Absturz: Der Zustand eines Laufs steht nur in der Datenbank (Regel R9). Fälle E5 bis E7, E11 und E13 des Vertrags.
// kill() trennt den Kern an der genannten Stelle von allem ab; danach startet auf derselben Datenbank ein neuer. Die letzten beiden Tests
// belegen dasselbe mit echten Prozessen und Signalen.
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import pg from 'pg';
import { after, before, test } from 'node:test';
import type { KernUnderTest } from '../src/main.ts';
import type { Db, JsonObject, Queryable } from '../src/types.ts';
import { OWNER, breakWrite, call, dbConfig, freshDb, household, kern, lastCard, launchKern, mocks, tap, text, until } from './helpers.ts';
import type { Mocks } from './helpers.ts';

const say = (title: string): string => `Notiz ${title}`;
const note = (title: string): JsonObject => ({ tool: 'tool_note_info', args: { title } });
const scenario = (title: string, more: JsonObject = {}): JsonObject => ({ match: say(title), per_run: true, calls: [note(title)], final: `Antwort zu ${title}.`, ...more });
const SCENARIOS: JsonObject[] = [
  scenario('Zweiebenen', { calls: [{ tool: 'Call_agent_demo_agent', args: {} }, note('Zweiebenen')], final_router: 'Antwort über zwei Ebenen.' }),
  scenario('Absturzvorher'), scenario('Absturznachher'),
  scenario('Zweikarten', { calls: [note('Zweikarten eins'), note('Zweikarten zwei')] }),
  scenario('Stoppfrist', { delay_ms: 2_500 }),
  scenario('Neuerprozess', { calls: [{ tool: 'Call_agent_demo_agent', args: {} }, note('Neuerprozess')], final_router: 'Antwort nach dem neuen Prozess.' }),
  scenario('Harterabbruch', { delay_ms: 2_500 }),
  scenario('Ohneweckruf'),
];
const MESSAGES = ['core.run.interrupted', 'core.run.interrupted_saved', 'core.run.interrupted_partly'] as const;

let m: Mocks;
let db: Db;
let admin: Queryable;
let drop: () => Promise<void>;
before(async () => {
  m = await mocks(SCENARIOS);
  ({ db, admin, drop } = await freshDb());
  await household(admin);
});
after(async () => { await m?.stop(); await drop?.(); });

const rows = async (title: string): Promise<number> => (await admin.one<{ n: number }>('SELECT count(*)::int AS n FROM career.job_matches WHERE title LIKE $1', [`${title}%`]))!.n;
const run = async (runId: string) => (await admin.one<{ state: string; error_code: string | null }>('SELECT state, error_code FROM agent.runs WHERE run_id = $1', [runId]))!;
const sent = (needle: string): number => m.tgCalls('sendMessage').filter((c) => String(c.body.chat_id) === String(OWNER) && String(c.body.text).includes(needle)).length;
const cardFor = (title: string) => until(() => { const c = lastCard(m.tgCalls(), OWNER); return c?.text.includes(title) ? c : null; }, `Karte zu ${title}`);
const pendingState = async () => (await admin.one<{ s: string | null }>('SELECT agent.fn_get_hitl_pending_state($1) AS s', [OWNER]))!.s;
const counts = () => MESSAGES.map((key) => sent(text(key)));

async function parked(k: Pick<KernUnderTest, 'url'>, title: string, agent = 'demo_agent'): Promise<string> {
  const run_id = randomUUID();
  const r = await call(k, 'POST', '/runs', { run_id, agent, task: say(title), chat_id: String(OWNER), deliver: 'telegram' });
  assert.deepEqual([r.status, r.body], [202, { ok: true, run_id }]);
  await until(async () => (await run(run_id)).state === 'waiting', `${title} wartet auf die Karte`);
  return run_id;
}

// Startet neu und prüft, dass genau eine Meldung ankam, und zwar die erwartete.
async function restartReports(runId: string, expected: (typeof MESSAGES)[number], before: number[]): Promise<void> {
  assert.equal((await run(runId)).state, 'running', 'der abgestürzte Lauf steht noch auf running');
  const k = await kern({ db, mocks: m });
  try {
    assert.deepEqual(await run(runId), { state: 'failed', error_code: 'interrupted' });
    assert.deepEqual(counts().map((n, i) => n - before[i]!), MESSAGES.map((key) => (key === expected ? 1 : 0)), expected);
    assert.equal(await pendingState(), null, 'keine Sperre im Chat');
  } finally { await k.stop({ waitMs: 0 }); }
  // Ein weiterer Start meldet nichts noch einmal.
  const again = await kern({ db, mocks: m });
  await again.stop({ waitMs: 0 });
  assert.equal(counts().reduce((a, b) => a + b, 0), before.reduce((a, b) => a + b, 0) + 1);
}

test('E5 Neustart, während eine Karte über zwei Ebenen offen ist: der Tipp danach wirkt', async () => {
  const first = await kern({ db, mocks: m });
  const runId = await parked(first, 'Zweiebenen', 'demo_router');
  const card = await cardFor('Zweiebenen');
  await first.stop();
  const open = await admin.many<{ name: string; state: string }>("SELECT name, state FROM agent.runs WHERE state <> 'done' ORDER BY depth");
  assert.deepEqual(open, [{ name: 'demo_router', state: 'waiting' }, { name: 'demo_agent', state: 'waiting' }]);
  const second = await kern({ db, mocks: m });
  try {
    assert.equal(await rows('Zweiebenen'), 0);
    await tap(second, OWNER, `hitl:${card.token}:a`);
    await until(async () => (await run(runId)).state === 'done', 'der Verteiler wird fertig');
    assert.equal(await rows('Zweiebenen'), 1);
    await until(() => sent('Antwort über zwei Ebenen.') === 1, 'Antwort im Chat');
    assert.deepEqual(counts(), [0, 0, 0]);
  } finally { await second.stop(); }
});

for (const [name, title, point, expected, saved] of [
  ['E6 Absturz nach dem Ja vor dem Schreiben: nichts gespeichert, und das sagt der Bot', 'Absturzvorher', 'before', 'core.run.interrupted', 0],
  ['E7 Absturz nach dem Schreiben vor der Antwort: gespeichert, und das sagt der Bot', 'Absturznachher', 'afterCommit', 'core.run.interrupted_saved', 1],
] as const) {
  test(name, async () => {
    const seen = counts();
    let k: KernUnderTest | undefined;
    let crashed = false;
    const crash = async (): Promise<void> => { await k!.kill(); crashed = true; throw new Error('Absturz'); };
    k = await kern({ db: breakWrite(db, { [point]: crash }), mocks: m });
    const runId = await parked(k, title);
    const card = await cardFor(title);
    void tap(k, OWNER, `hitl:${card.token}:a`).catch(() => {});
    await until(() => crashed, 'Absturz');
    assert.equal(await rows(title), saved);
    await restartReports(runId, expected, seen);
    assert.equal(await rows(title), saved);
    assert.equal(sent(`Antwort zu ${title}.`), 0);
  });
}

test('E11 zwei Karten, die erste gespeichert, Absturz nach dem zweiten Ja: der Bot sagt, dass der letzte Eintrag fehlt', async () => {
  const seen = counts();
  let k: KernUnderTest | undefined;
  let writes = 0;
  let crashed = false;
  const before = async (): Promise<void> => { if (++writes === 2) { await k!.kill(); crashed = true; throw new Error('Absturz'); } };
  k = await kern({ db: breakWrite(db, { before }), mocks: m });
  const runId = await parked(k, 'Zweikarten');
  await tap(k, OWNER, `hitl:${(await cardFor('Zweikarten eins')).token}:a`);
  const second = await cardFor('Zweikarten zwei');
  assert.equal(await rows('Zweikarten'), 1);
  void tap(k, OWNER, `hitl:${second.token}:a`).catch(() => {});
  await until(() => crashed, 'Absturz');
  await restartReports(runId, 'core.run.interrupted_partly', seen);
  assert.equal(await rows('Zweikarten'), 1);
});

test('E13 Stopp ohne Frist, während der Lauf nach dem Speichern noch rechnet: der nächste Start meldet es', async () => {
  const seen = counts();
  const k = await kern({ db, mocks: m });
  const runId = await parked(k, 'Stoppfrist');
  const card = await cardFor('Stoppfrist');
  await tap(k, OWNER, `hitl:${card.token}:a`);
  await until(async () => (await rows('Stoppfrist')) === 1, 'gespeichert');
  await k.stop({ waitMs: 0 });
  assert.equal(sent('Antwort zu Stoppfrist.'), 0);
  await restartReports(runId, 'core.run.interrupted_saved', seen);
});

test('Eigener Prozess, SIGTERM bei offener Karte: Der nächste Prozess setzt den Lauf genau einmal fort und schreibt genau einmal', async (t) => {
  const seen = counts();
  const first = await launchKern({ db, mocks: m });
  t.after(() => { first.child.kill('SIGKILL'); });
  await first.ready();
  const runId = await parked(first, 'Neuerprozess', 'demo_router');
  const card = await cardFor('Neuerprozess');
  first.child.kill('SIGTERM');
  assert.equal(await first.code, 0);
  await assert.rejects(fetch(`${first.url}/health`), 'der erste Prozess ist weg');
  assert.equal((await run(runId)).state, 'waiting');

  const second = await launchKern({ db, mocks: m });
  t.after(() => { second.child.kill('SIGKILL'); });
  await second.ready();
  assert.equal(await rows('Neuerprozess'), 0);
  await Promise.all([1, 2, 3].map(() => tap(second, OWNER, `hitl:${card.token}:a`)));
  await until(async () => (await run(runId)).state === 'done', 'der Verteiler wird fertig');
  await until(() => sent('Antwort nach dem neuen Prozess.') === 1, 'Antwort im Chat');
  await tap(second, OWNER, `hitl:${card.token}:a`);
  second.child.kill('SIGTERM');
  assert.equal(await second.code, 0);
  assert.equal(await rows('Neuerprozess'), 1);
  assert.deepEqual(await admin.many(`SELECT s.kind, count(*)::int AS n FROM agent.run_steps s JOIN agent.runs r USING (run_id) WHERE r.parent_run_id = $1 AND s.kind IN ('resume', 'write_started', 'write_finished') GROUP BY s.kind ORDER BY s.kind`, [runId]),
    [{ kind: 'resume', n: 1 }, { kind: 'write_finished', n: 1 }, { kind: 'write_started', n: 1 }]);
  assert.equal(sent('Antwort nach dem neuen Prozess.'), 1);
  assert.deepEqual(counts(), seen, 'kein Lauf galt als unterbrochen');
});

test('Eigener Prozess, SIGKILL nach dem Speichern: Der nächste Prozess beendet den hängenden Lauf und sagt es einmal', async (t) => {
  const seen = counts();
  const first = await launchKern({ db, mocks: m });
  t.after(() => { first.child.kill('SIGKILL'); });
  await first.ready();
  const runId = await parked(first, 'Harterabbruch');
  await tap(first, OWNER, `hitl:${(await cardFor('Harterabbruch')).token}:a`);
  await until(async () => (await rows('Harterabbruch')) === 1, 'gespeichert');
  first.child.kill('SIGKILL');
  assert.equal(await first.code, null, 'durch das Signal beendet');
  await until(async () => (await admin.one<{ n: number }>("SELECT count(*)::int AS n FROM pg_stat_activity WHERE application_name = 'kern_lock' AND datname = current_database()"))!.n === 0, 'Sperre des toten Prozesses frei');
  await restartReports(runId, 'core.run.interrupted_saved', seen);
  assert.equal(await rows('Harterabbruch'), 1);
  assert.equal(sent('Antwort zu Harterabbruch.'), 0);
});

test('Eigener Prozess ohne Weckruf: sein Minuten-Takt findet die vermerkte Wahl und macht weiter', async (t) => {
  const first = await launchKern({ db, mocks: m });
  t.after(() => { first.child.kill('SIGKILL'); });
  await first.ready();
  const runId = await parked(first, 'Ohneweckruf');
  const { token } = await cardFor('Ohneweckruf');
  assert.equal((await admin.fn('agent.fn_tap_hitl_card', { data: `hitl:${token}:a`, chat_id: String(OWNER), chat_type: 'private' })).ok, true);
  await until(async () => (await run(runId)).state === 'done', 'der Takt macht weiter', 25_000);
  assert.equal(await rows('Ohneweckruf'), 1);
  first.child.kill('SIGTERM');
  assert.equal(await first.code, 0);
});

test('Eigener Prozess verliert die Sperre an einen anderen: er endet mit 1', async (t) => {
  const first = await launchKern({ db, mocks: m });
  t.after(() => { first.child.kill('SIGKILL'); });
  await first.ready();
  const { host, port, user, database } = dbConfig(db);
  const other = new pg.Client({ host, port, user, database });
  await other.connect();
  t.after(() => other.end());
  await admin.many("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'kern_lock' AND datname = current_database()");
  await until(async () => (await other.query<{ held: boolean }>("SELECT pg_try_advisory_lock(hashtext('lifeagents.kern')) AS held")).rows[0]!.held, 'Sperre übernommen');
  const code = await Promise.race([first.code, new Promise((r) => { setTimeout(r, 25_000, 'läuft noch').unref(); })]);
  assert.equal(code, 1);
  assert.ok(first.out().includes('"already_running"'));
});
