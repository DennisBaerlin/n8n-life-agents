// Neustart und Absturz: Der Zustand eines Laufs steht nur in der Datenbank (Regel R9). Fälle E5 bis E7, E11 und E13 des Vertrags.
// kill() trennt den Kern an der genannten Stelle von allem ab; danach startet auf derselben Datenbank ein neuer. Die letzten beiden Tests
// belegen dasselbe mit echten Prozessen und Signalen.
import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, readdirSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import pg from 'pg';
import { after, afterEach, before, test } from 'node:test';
import { finishTurn } from '../src/ingress/deliver.ts';
import type { KernUnderTest } from '../src/main.ts';
import type { Db, FnName, JsonObject, Queryable } from '../src/types.ts';
import { FIXTURE_PACKAGES, OWNER, PARTNER, begin, breakWrite, call, commandIngress, dbConfig, faultyDb, freshDb, household, kern, lastCard, launchKern, messageUpdate, mocks, stopKerns, tap, tapUpdate, text, until } from './helpers.ts';
import type { KernProcess, Mocks } from './helpers.ts';

const say = (title: string): string => `Notiz ${title}`;
const note = (title: string): JsonObject => ({ tool: 'tool_note_info', args: { title } });
const scenario = (title: string, more: JsonObject = {}): JsonObject => ({ match: say(title), per_run: true, calls: [note(title)], final: `Antwort zu ${title}.`, ...more });
const SCENARIOS: JsonObject[] = [
  scenario('Zweiebenen', { calls: [{ tool: 'Call_agent_demo_agent', args: {} }, note('Zweiebenen')], final_router: 'Antwort über zwei Ebenen.' }),
  scenario('Absturzvorher'), scenario('Absturznachher'),
  scenario('Zweikarten', { calls: [note('Zweikarten eins'), note('Zweikarten zwei')] }),
  scenario('Stoppfrist', { delay_ms: 2_500 }),
  scenario('Neuerprozess', { calls: [{ tool: 'Call_agent_demo_agent', args: {} }, note('Neuerprozess')], final_router: 'FRAME' }),
  scenario('Harterabbruch', { calls: [{ tool: 'Call_agent_demo_agent', args: {} }, note('Harterabbruch')], final_router: 'Antwort zu Harterabbruch.', delay_ms: 2_500 }),
  scenario('Ohneweckruf', { calls: [{ tool: 'Call_agent_demo_agent', args: {} }, note('Ohneweckruf')], final_router: 'Antwort zu Ohneweckruf.' }),
  scenario('Kartebleibt', { calls: [{ tool: 'Call_agent_demo_agent', args: {} }, note('Kartebleibt')], final_router: 'Antwort zu Kartebleibt.' }),
  ...['Abgelegt', 'Beansprucht', 'Begonnen', 'Ungesendet', 'Unvermerkt'].map((title) => scenario(title, { calls: [] })), scenario('Erste', { calls: [], delay_ms: 1_500 }), scenario('Zweite', { calls: [] }),
];
const MESSAGES = ['core.run.interrupted', 'core.run.interrupted_saved', 'core.run.interrupted_partly', 'core.run.interrupted_unclear'] as const;

let m: Mocks;
let db: Db;
let admin: Queryable;
let drop: () => Promise<void>;
before(async () => {
  m = await mocks(SCENARIOS);
  ({ db, admin, drop } = await freshDb());
  await household(admin);
});
afterEach(stopKerns);
after(async () => { await m?.stop(); await drop?.(); });

const rows = async (title: string): Promise<number> => (await admin.one<{ n: number }>('SELECT count(*)::int AS n FROM career.job_matches WHERE title LIKE $1', [`${title}%`]))!.n;
const run = async (runId: string) => (await admin.one<{ state: string; error_code: string | null }>('SELECT state, error_code FROM agent.runs WHERE run_id = $1', [runId]))!;
const sent = (needle: string, chat = OWNER): number => m.tgCalls('sendMessage').filter((c) => String(c.body.chat_id) === String(chat) && String(c.body.text).includes(needle)).length;
const cardFor = (title: string) => until(() => { const c = lastCard(m.tgCalls(), OWNER); return c?.text.includes(title) ? c : null; }, `Karte zu ${title}`);
const pendingState = async () => (await admin.one<{ s: string | null }>('SELECT agent.fn_get_hitl_pending_state($1) AS s', [OWNER]))!.s;
const counts = () => MESSAGES.map((key) => sent(text(key)));

async function parked(k: KernUnderTest, title: string, agent = 'demo_agent'): Promise<string> {
  const run_id = await begin(k, admin, { agent, task: say(title), chat: OWNER });
  await until(async () => (await run(run_id)).state === 'waiting', `${title} wartet auf die Karte`);
  return run_id;
}
// In den eigenen Prozess führt nur der Eingang: Nachricht und Tipp kommen von Telegram, die Nachricht geht über den Verteiler. Der gehört zum
// Paket core, darum steht hier dessen Manifest neben den Test-Paketen.
const withRouter = mkdtempSync(join(tmpdir(), 'kern-restart-'));
for (const name of ['demo', 'demo_svc', 'core']) mkdirSync(join(withRouter, name));
// Verweise statt Kopien: Die Dateien nennen den Dienst mit einem Weg relativ zu ihrem Ort.
for (const name of ['demo', 'demo_svc']) for (const part of readdirSync(join(FIXTURE_PACKAGES, name))) symlinkSync(join(FIXTURE_PACKAGES, name, part), join(withRouter, name, part));
writeFileSync(join(withRouter, 'core', 'manifest.json'), '{"name":"core","provides":{"agents":[{"name":"orchestrator"}]}}');
const ownProcess = (): Promise<KernProcess> => launchKern({ db, packagesDir: withRouter, mocks: m }, { KERN_INGRESS: 'on' });
async function parkedByMessage(id: number, title: string): Promise<string> {
  await m.tgPush(messageUpdate(id, OWNER, say(title)));
  const row = await until(() => admin.one<{ run_id: string }>("SELECT run_id FROM agent.runs WHERE parent_run_id IS NULL AND state = 'waiting' AND task LIKE $1", [`%${say(title)}%`]), `${title} wartet auf die Karte`);
  return row.run_id;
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
    assert.deepEqual(counts(), [0, 0, 0, 0]);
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
  const first = await ownProcess();
  t.after(() => { first.child.kill('SIGKILL'); });
  await first.ready();
  const runId = await parkedByMessage(8001, 'Neuerprozess');
  const card = await cardFor('Neuerprozess');
  first.child.kill('SIGTERM');
  assert.equal(await first.code, 0);
  await assert.rejects(fetch(`${first.url}/health`), 'der erste Prozess ist weg');
  assert.equal((await run(runId)).state, 'waiting');

  const second = await ownProcess();
  t.after(() => { second.child.kill('SIGKILL'); });
  await second.ready();
  assert.equal(await rows('Neuerprozess'), 0);
  await Promise.all([8002, 8003, 8004].map((id) => m.tgPush(tapUpdate(id, OWNER, `hitl:${card.token}:a`))));
  await until(async () => (await run(runId)).state === 'done', 'der Verteiler wird fertig');
  await until(() => sent('Antwort zu Neuerprozess.') === 1, 'Antwort im Chat');
  await m.tgPush(tapUpdate(8005, OWNER, `hitl:${card.token}:a`));
  await handled(8005);
  second.child.kill('SIGTERM');
  assert.equal(await second.code, 0);
  assert.equal(await rows('Neuerprozess'), 1);
  assert.deepEqual(await admin.many(`SELECT s.kind, count(*)::int AS n FROM agent.run_steps s JOIN agent.runs r USING (run_id) WHERE r.parent_run_id = $1 AND s.kind IN ('resume', 'write_started', 'write_finished') GROUP BY s.kind ORDER BY s.kind`, [runId]),
    [{ kind: 'resume', n: 1 }, { kind: 'write_finished', n: 1 }, { kind: 'write_started', n: 1 }]);
  assert.equal(sent('Antwort zu Neuerprozess.'), 1);
  assert.deepEqual(counts(), seen, 'kein Lauf galt als unterbrochen');
});

test('Eigener Prozess, SIGKILL nach dem Speichern: Der nächste Prozess beendet den hängenden Lauf und sagt es einmal', async (t) => {
  const seen = counts();
  const first = await ownProcess();
  t.after(() => { first.child.kill('SIGKILL'); });
  await first.ready();
  const runId = await parkedByMessage(8011, 'Harterabbruch');
  await m.tgPush(tapUpdate(8012, OWNER, `hitl:${(await cardFor('Harterabbruch')).token}:a`));
  await until(async () => (await rows('Harterabbruch')) === 1, 'gespeichert');
  first.child.kill('SIGKILL');
  assert.equal(await first.code, null, 'durch das Signal beendet');
  await until(async () => (await admin.one<{ n: number }>("SELECT count(*)::int AS n FROM pg_stat_activity WHERE application_name = 'kern_lock' AND datname = current_database()"))!.n === 0, 'Sperre des toten Prozesses frei');
  await restartReports(runId, 'core.run.interrupted_saved', seen);
  assert.equal(await rows('Harterabbruch'), 1);
  assert.equal(sent('Antwort zu Harterabbruch.'), 0);
});

test('Eigener Prozess ohne Weckruf: sein Minuten-Takt findet die vermerkte Wahl und macht weiter', async (t) => {
  const first = await ownProcess();
  t.after(() => { first.child.kill('SIGKILL'); });
  await first.ready();
  const runId = await parkedByMessage(8021, 'Ohneweckruf');
  const { token } = await cardFor('Ohneweckruf');
  assert.equal((await admin.fn('agent.fn_tap_hitl_card', { data: `hitl:${token}:a`, chat_id: String(OWNER), chat_type: 'private' })).ok, true);
  await until(async () => (await run(runId)).state === 'done', 'der Takt macht weiter', 25_000);
  assert.equal(await rows('Ohneweckruf'), 1);
  first.child.kill('SIGTERM');
  assert.equal(await first.code, 0);
});

test('Eigener Prozess verliert die Sperre an einen anderen: er endet mit 1', async (t) => {
  const first = await ownProcess();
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

// ---- Eingang ------------------------------------------------------------------------------------------------------
const ingress = commandIngress(Object.fromEntries(['Abgelegt', 'Beansprucht', 'Begonnen', 'Erste', 'Zweite', 'Ungesendet', 'Unvermerkt', 'Kartebleibt'].map((title) => [`/${title.toLowerCase()}`, say(title)])));
const update = (id: number) => admin.one<{ state: string; code: string | null }>('SELECT state, code FROM agent.tg_updates WHERE update_id = $1', [id]);
const handled = (id: number) => until(async () => (await update(id))?.state === 'done', `Update ${id} erledigt`);
const runsOf = async (title: string) => (await admin.one<{ n: number }>('SELECT count(*)::int AS n FROM agent.runs WHERE task = $1', [say(title)]))!.n;
const HELP = text('core.help.unavailable');

for (const [title, fn, done, runs, id] of [
  ['Abgelegt', 'agent.fn_claim_update', false, 1, 8101], ['Beansprucht', 'agent.fn_claim_update', true, 1, 8111], ['Begonnen', 'agent.fn_run_start', true, 1, 8121],
] as const) {
  test(`Absturz im Eingang, Stelle „${title}“: Nachricht und Tipp gehen nicht verloren, nichts geschieht zweimal`, async () => {
    const seen = counts();
    const helped = sent(HELP);
    // Nach dem Lauf-Start gibt es keinen Tipp zu prüfen: Dieser Knopf startet keinen.
    for (const u of [messageUpdate(id, OWNER, `/${title.toLowerCase()}`), ...(title === 'Begonnen' ? [] : [tapUpdate(id + 1, OWNER, 'help:overview')])]) {
      let k: KernUnderTest | undefined;
      let crashed = false;
      const dying = faultyDb(db, (real) => ({ as: (role) => {
        const q = real.as(role);
        return { ...q, async fn<T>(name: FnName, p: JsonObject): Promise<T> {
          if (name !== fn) return q.fn<T>(name, p);
          if (done) await q.fn(name, p);
          await k!.kill();
          crashed = true;
          throw new Error('Absturz');
        } };
      } }));
      k = await kern({ db: dying, mocks: m, ingress });
      await m.tgPush(u);
      await until(() => crashed, 'Absturz');
      assert.equal((await update(u.update_id))!.state, done ? 'working' : 'new');
      // Telegram hat die Nachricht noch und schickt sie wieder.
      const next = await kern({ db, mocks: m, ingress });
      try { await handled(u.update_id); } finally { await next.stop(); }
    }
    const lost = title === 'Begonnen';
    assert.deepEqual([await runsOf(title), sent(`Antwort zu ${title}.`), (await update(id))!.code], [runs, lost ? 0 : 1, lost ? 'interrupted' : null]);
    assert.deepEqual(counts().map((n, i) => n - seen[i]!), [lost ? 1 : 0, 0, 0, 0]);
    if (!lost) assert.deepEqual([sent(HELP) - helped, (await update(id + 1))!.code], [1, null]);
  });
}

test('Stopp des Eingangs: Die begonnene Nachricht wird fertig, die nächste bleibt liegen und kommt nach dem Start dran', async () => {
  let stopped: Promise<void> | undefined;
  // Der Stopp beginnt, wenn die erste Nachricht in Arbeit ist, ihr Lauf aber noch nicht, und die zweite schon abgeholt.
  const slow = faultyDb(db, (real) => ({ as: (role) => {
    const q = real.as(role);
    return { ...q, async fn(name, p) {
      if (name === 'agent.fn_ingress_context' && !stopped) { await until(() => update(8202), 'zweite Nachricht abgeholt'); stopped ??= k.stop(); }
      return q.fn(name, p);
    } };
  } }));
  const k: KernUnderTest = await kern({ db: slow, mocks: m, ingress });
  const health = await until(async () => {
    const { ingress: now } = (await call(k, 'GET', '/health')).body as { ingress: JsonObject };
    return now.last_ok_at ? now : null;
  }, 'erster Abruf');
  assert.deepEqual([health.on, health.failures, health.blocked], [true, 0, null]);
  await m.tgPush(messageUpdate(8201, OWNER, '/erste'));
  await m.tgPush(messageUpdate(8202, OWNER, '/zweite'));
  await until(() => stopped !== undefined, 'Stopp begonnen');
  await stopped;
  assert.deepEqual([await update(8201), await update(8202), sent('Antwort zu Erste.'), await runsOf('Zweite')], [{ state: 'done', code: null }, { state: 'new', code: null }, 1, 0]);

  // Ohne Frist: Der abgebrochene Lauf gibt seine Nachricht nicht als erledigt aus, das entscheidet der nächste Start.
  const second = await kern({ db, mocks: m, ingress });
  await handled(8202);
  await m.tgPush(messageUpdate(8203, OWNER, '/erste'));
  await until(async () => (await runsOf('Erste')) === 2, 'noch einmal begonnen');
  await second.stop({ waitMs: 0 });
  assert.equal((await update(8203))!.state, 'working');
  // Drei Anläufe ohne Lauf: Der nächste Start gibt auf und sagt es.
  await admin.fn('agent.fn_record_update', { update: messageUpdate(8204, PARTNER, '/zweite') as unknown as JsonObject });
  await admin.many("UPDATE agent.tg_updates SET state = 'working', lead_id = update_id, claimed_at = now(), attempts = 3 WHERE update_id = 8204");
  const before = [...counts(), sent(text('core.dispatch.no_answer'), PARTNER)];
  await (await kern({ db, mocks: m, ingress })).stop();
  assert.deepEqual([await update(8203), await update(8204), await runsOf('Erste'), sent('Antwort zu Zweite.')], [{ state: 'done', code: 'interrupted' }, { state: 'done', code: 'gave_up' }, 2, 1]);
  assert.deepEqual([...counts(), sent(text('core.dispatch.no_answer'), PARTNER)].map((n, i) => n - before[i]!), [1, 0, 0, 0, 1]);
});

// Ab hier mit dem echten Ausgang.
const answering = { ...ingress, finishTurn };
for (const [title, id, answers] of [['Ungesendet', 8301, 0], ['Unvermerkt', 8302, 1]] as const) {
  test(`Absturz ${answers ? 'nach dem Senden, bevor es vermerkt ist' : 'vor dem Senden'}: Der Bot meldet den Abbruch genau einmal`, async () => {
    const seen = counts();
    let k: KernUnderTest | undefined;
    let crashed = false;
    const crash = async (): Promise<never> => { await k!.kill(); crashed = true; throw new Error('Absturz'); };
    const dying = faultyDb(db, (real) => ({ as: (role) => {
      const q = real.as(role);
      return { ...q, fn: (name, p) => (answers && name === 'agent.fn_finish_turn' && !crashed ? crash() : q.fn(name, p)) };
    } }));
    k = await kern({ db: dying, mocks: m, ingress: answers ? answering : { ...answering, finishTurn: crash } });
    await m.tgPush(messageUpdate(id, OWNER, `/${title.toLowerCase()}`));
    await until(() => crashed, 'Absturz');
    // Der zweite Start findet nichts mehr zu melden.
    for (let start = 0; start < 2; start++) await (await kern({ db, mocks: m, ingress: answering })).stop();
    assert.deepEqual([await runsOf(title), sent(`Antwort zu ${title}.`), counts().map((n, i) => n - seen[i]!)], [1, answers, [1, 0, 0, 0]]);
  });
}

test('Zwei Einträge hinter einem Tipp, Absturz beim zweiten: eine Meldung, und sie nennt den ersten nicht als offen', async () => {
  const seen = counts();
  const row = async (state: string, turn: JsonObject): Promise<string> => (await admin.one<{ run_id: string }>(
    "INSERT INTO agent.runs (kind, name, chat_id, person_id, deliver, state, finished_at, turn) VALUES ('agent', 'demo_agent', $1, agent.fn_run_sender($1)->>'person_id', 'telegram', $2, CASE $2 WHEN 'done' THEN now() END, $3::jsonb) RETURNING run_id", [String(OWNER), state, JSON.stringify(turn)]))!.run_id;
  const first = await row('done', { v: 1 });
  await admin.many("INSERT INTO agent.run_steps (run_id, seq, kind, name, ref, ok) VALUES ($1, 1, 'card', 'x:y', 'toolu_1', NULL), ($1, 2, 'write_finished', 'x:y', 'toolu_1', true)", [first]);
  await row('running', { v: 1, earlier: [first] });
  for (let start = 0; start < 2; start++) await (await kern({ db, mocks: m, ingress: answering })).stop();
  assert.deepEqual(counts().map((n, i) => n - seen[i]!), [0, 1, 0, 0]);
});

test('ri211: Neustart bei offener Karte einer Nachricht: Nach dem Tipp eine Zeile, eine Antwort, Knöpfe und Sperre weg, gemeldet wird nichts', async () => {
  const seen = counts();
  const routed = { ...commandIngress({ '/kartebleibt': say('Kartebleibt') }, 'demo_router'), finishTurn };
  const first = await kern({ db, mocks: m, ingress: routed });
  await m.tgPush(messageUpdate(8303, OWNER, '/kartebleibt'));
  const { token, messageId } = await cardFor('Kartebleibt');
  assert.notEqual(await pendingState(), null, 'die Karte sperrt den Chat');
  await first.kill();
  const second = await kern({ db, mocks: m, ingress: routed });
  await m.tgPush(tapUpdate(8304, OWNER, `hitl:${token}:a`));
  const left = async () => (await admin.one<{ n: number }>('SELECT count(*)::int AS n FROM agent.runs WHERE task = $1 AND turn IS NOT NULL', [say('Kartebleibt')]))!.n;
  await until(async () => await left() === 0 && sent('Antwort zu Kartebleibt.') === 1, 'Antwort nach dem Tipp');
  await second.stop();
  const edit = m.tgCalls().findLast((c) => /^editMessage/.test(c.method) && Number(c.body.message_id) === messageId);
  assert.deepEqual([await rows('Kartebleibt'), sent('Antwort zu Kartebleibt.'), counts(), await pendingState(), edit !== undefined && !edit.body.reply_markup], [1, 1, seen, null, true]);
});
