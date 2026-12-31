// Zeitplaner gegen die echte Datenbank: höchstens ein Start je Termin, Schalter, Zeitgrenze, Stopp. Die Zeitpläne selbst sind Attrappen.
import assert from 'node:assert/strict';
import { after, before, test } from 'node:test';
import { parseCron } from '../src/cron_expr.ts';
import { makeScheduler } from '../src/scheduler.ts';
import type { SchedulerDeps } from '../src/scheduler.ts';
import { KernError } from '../src/types.ts';
import type { CronContext, CronDef, Db, JsonObject, LoadedCron, Queryable, Registry } from '../src/types.ts';
import { collectLog, freshDb, sleep, until } from './helpers.ts';

let db: Db;
let admin: Queryable;
let drop: () => Promise<void>;
before(async () => {
  ({ db, admin, drop } = await freshDb());
  await admin.many(`INSERT INTO core.package_registry (package, version, status) VALUES ('demo', '0.0.0', 'active'), ('aus', '0.0.0', 'inactive')`);
});
after(async () => { await drop(); });

const setting = (category: string, key: string, value: string, pkg = 'demo') =>
  admin.many(`INSERT INTO core.config (category, key, value, package) VALUES ($1, $2, $3, $4) ON CONFLICT (category, key) DO UPDATE SET value = EXCLUDED.value`, [category, key, value, pkg]);
const state = (key: string) => admin.one<{ ok: boolean | null; error_code: string | null; claimed: boolean; finished: boolean }>(
  'SELECT ok, error_code, claimed_at IS NOT NULL AS claimed, finished_at IS NOT NULL AS finished FROM core.schedule_state WHERE key = $1', [key]);
const runs = (key: string) => admin.many<{ run_id: string; state: string; output: string | null; error_code: string | null }>(
  'SELECT run_id, state, output, error_code FROM agent.runs WHERE name = $1 ORDER BY started_at', [key]);

// Zeitplan jede Minute, seit einer Stunde angemeldet: Der Termin der laufenden Minute ist fällig.
async function cron(name: string, run: CronDef['run'], o: { pkg?: string; expr?: string; enable?: string | null; timeoutS?: number; since?: string } = {}): Promise<LoadedCron> {
  const { pkg = 'demo', expr = '* * * * *', enable = 'true', timeoutS = 30, since = '1 hour' } = o;
  const key = `${pkg}.${name}`;
  await setting('schedule', name, expr, pkg);
  if (enable !== null) await setting('cron_enable', name, enable, pkg);
  await admin.many('INSERT INTO core.schedule_state (key, last_due_at) VALUES ($1, now() - $2::interval)', [key, since]);
  return { key, package: pkg, name, def: { scheduleKey: name, enableKey: enable === null ? null : name, timeoutS, run } };
}

function scheduler(crons: LoadedCron[], more: Partial<SchedulerDeps> = {}) {
  const alerts: [string, string, string | undefined][] = [];
  const { log, rows } = collectLog();
  const s = makeScheduler({
    registry: { crons: new Map(crons.map((c) => [c.key, c])) } as unknown as Registry, db, log, enabled: crons.map((c) => c.key), timeZone: 'Europe/Berlin', sweep: async () => 0,
    context: (c, runId, dueAt, signal) => ({ runId, key: c.key, package: c.package, dueAt, signal, tg: {}, model: {}, write: async () => ({ ok: true }) }) as unknown as CronContext,
    alert: async (where, err, runId) => { alerts.push([where, (err as KernError).code, runId]); }, ...more,
  });
  return { s, alerts, rows };
}

test('Ein Termin läuft genau einmal, auch mit zwei Zeitplanern gleichzeitig', async () => {
  const dues: string[] = [];
  const c = await cron('einmal', async (ctx) => { dues.push(ctx.dueAt.toISOString()); return { n: 3 }; });
  const [a, b] = [scheduler([c]), scheduler([c])];
  const now = new Date();
  await Promise.all([a.s.tick(now), b.s.tick(now)]);
  await a.s.tick(now);
  const minute = new Date(Math.floor(now.getTime() / 60_000) * 60_000).toISOString();
  assert.deepEqual(dues, [minute]);
  assert.deepEqual((await runs(c.key)).map((r) => [r.state, r.output]), [['done', '{"n":3}']]);
  assert.deepEqual(await state(c.key), { ok: true, error_code: null, claimed: true, finished: true });
});

// core.fn_schedule_claim prüft gegen die Uhr der Datenbank, und die lässt sich nicht stellen: Hier vergibt sie eine Attrappe mit derselben
// Regel (nur vorwärts). Alles andere ist echt.
test('Zeitumstellung: fester Termin läuft in beiden Nächten einmal, ein Takt nach echten Minuten', async () => {
  const last = new Map<string, number>();
  const shifted: Db = { ...db, as: (role) => ({ ...db.as(role), fn: async (name, p) => {
    if (name !== 'core.fn_schedule_claim') return db.as(role).fn(name, p);
    const [key, at] = [String(p.key), Date.parse(String(p.due_at))];
    if (at <= (last.get(key) ?? 0)) return { claimed: false, reason: 'already' } as never;
    last.set(key, at);
    return { claimed: true } as never;
  } }) };
  const dues: Record<string, string[]> = { fest: [], takt: [] };
  const fixed = await cron('umstellung_fest', async (ctx) => { dues.fest!.push(ctx.dueAt.toISOString().slice(0, 16)); return {}; }, { expr: '30 2 * * *' });
  const steady = await cron('umstellung_takt', async (ctx) => { dues.takt!.push(ctx.dueAt.toISOString().slice(11, 16)); return {}; }, { expr: '*/30 * * * *' });
  // Berlin: am 28.03.2027 fehlt 02:00 bis 03:00 (ab 01:00 UTC), am 31.10.2027 gibt es sie zweimal.
  for (const [from, once] of [['2027-03-28T00:10:00Z', '2027-03-28T01:00'], ['2027-10-31T00:10:00Z', '2027-10-31T00:30']] as const) {
    dues.fest = []; dues.takt = [];
    const { s, alerts } = scheduler([fixed, steady], { db: shifted });
    // Je Minute ein Blick, zwei Stunden lang.
    for (let i = 0; i <= 120; i++) await s.tick(new Date(Date.parse(from) + i * 60_000));
    assert.deepEqual(dues.fest, [once]);
    assert.deepEqual(dues.takt, ['00:30', '01:00', '01:30', '02:00'], from);
    assert.deepEqual(alerts, []);
  }
});

test('Beginn des letzten Durchgangs: nach der echten Uhr, nicht nach dem übergebenen Zeitpunkt', async () => {
  let release: () => void = () => {};
  const gate = new Promise<void>((r) => { release = r; });
  const { s } = scheduler([], { sweep: () => gate.then(() => 0) });
  assert.equal(s.lastTickAt(), null);
  const from = Date.now();
  const first = s.tick(new Date('2020-01-01T00:00:00Z'));
  const began = s.lastTickAt()!.getTime();
  assert.ok(began >= from && began <= Date.now());
  await sleep(20);
  release();
  await first;
  assert.equal(s.lastTickAt()!.getTime(), began, 'es zählt der Beginn');
  await s.tick(new Date('2020-01-01T00:01:00Z'));
  assert.ok(s.lastTickAt()!.getTime() > began);
});

test('Ausgeschaltet, Paket inaktiv, nicht freigegeben: kein Lauf, der Termin gilt als vorbei', async () => {
  let ran = 0;
  const run = async () => { ran++; return {}; };
  const off = await cron('schalter', run, { enable: 'false' });
  const inactive = await cron('paketaus', run, { pkg: 'aus' });
  const noKey = await cron('ohnewert', run);
  await admin.many(`DELETE FROM core.config WHERE category = 'cron_enable' AND key = 'ohnewert'`);
  const other = await cron('fremd', run);
  const { s, alerts } = scheduler([off, inactive, noKey, other], { enabled: [off.key, inactive.key, noKey.key] });
  const now = new Date();
  await s.tick(now);
  assert.deepEqual([ran, alerts.length], [0, 0]);
  assert.equal((await runs(off.key)).length, 0);
  assert.deepEqual(await state(off.key), { ok: true, error_code: null, claimed: true, finished: true });
  assert.equal((await state(other.key))!.claimed, false);
  await setting('cron_enable', 'schalter', 'true');
  await scheduler([off]).s.tick(now);
  assert.equal(ran, 0);
});

test('Ohne Schalter zählt nur das Paket', async () => {
  let ran = 0;
  const c = await cron('immer', async () => { ran++; return {}; }, { enable: null });
  await scheduler([c]).s.tick();
  assert.equal(ran, 1);
});

test('Neu angemeldet oder zu alt: nichts wird nachgeholt', async () => {
  let ran = 0;
  const run = async () => { ran++; return {}; };
  const fresh = await cron('neu', run, { since: '0 seconds' });
  // Fällig war dieser Termin vor 5 Minuten, gültig ist er 2 Minuten.
  const at = new Date(Date.now() - 5 * 60_000);
  const stale = await cron('alt', run, { expr: `${at.getUTCMinutes()} * * * *` });
  const { s, rows } = scheduler([fresh, stale]);
  await s.tick();
  assert.equal(ran, 0);
  assert.deepEqual(rows.filter((r) => r.event === 'schedule_skipped').map((r) => [r.fields.key, r.fields.reason]), [[stale.key, 'stale']]);
});

test('Ein Fehler alarmiert einmal, beendet den Lauf und hält keinen anderen auf', async () => {
  let ran = 0;
  const bad = await cron('a_kaputt', async () => { throw new KernError('http', 'http_timeout'); });
  const ugly = await cron('b_fremd', async () => { throw new TypeError('Inhalt der Zeile'); });
  const good = await cron('c_gut', async () => { ran++; return {}; });
  const { s, alerts, rows } = scheduler([bad, ugly, good]);
  const now = new Date();
  await s.tick(now); await s.tick(now);
  assert.equal(ran, 1);
  const [run] = await runs(bad.key);
  assert.deepEqual([run!.state, run!.error_code], ['failed', 'http_timeout']);
  assert.deepEqual(alerts.sort(), [[`cron ${bad.key}`, 'http_timeout', run!.run_id], [`cron ${ugly.key}`, undefined, (await runs(ugly.key))[0]!.run_id]].sort());
  assert.deepEqual(await state(ugly.key), { ok: false, error_code: 'internal_error', claimed: true, finished: true });
  assert.ok(!JSON.stringify(rows).includes('Inhalt'));
});

test('Zeitgrenze: Lauf scheitert, danach wird nicht mehr geschrieben, ein begonnener Schreibvorgang läuft zu Ende', async () => {
  const seen: string[] = [];
  let late: unknown = null;
  let stateDuringWrite = '';
  const c = await cron('lang', async (ctx) => {
    void ctx.write({ fn: 'demo.fn_x', role: 'host' }, {}).then(() => { seen.push('gespeichert'); });
    await sleep(1300);
    await ctx.write({ fn: 'demo.fn_x', role: 'host' }, {}).catch((err) => { late = err; });
    return {};
  }, { timeoutS: 1 });
  const { s, alerts } = scheduler([c], {
    context: (l, runId, dueAt, signal) => ({ runId, key: l.key, dueAt, signal, tg: {}, model: {}, async write() {
      seen.push('beginnt'); await sleep(1150);
      stateDuringWrite = (await runs(c.key))[0]!.state;
      return { ok: true };
    } }) as unknown as CronContext,
  });
  await s.tick();
  await until(() => late, 'später Schreibversuch');
  assert.deepEqual([seen, stateDuringWrite, (late as KernError).code], [['beginnt', 'gespeichert'], 'running', 'run_timeout']);
  assert.deepEqual([(await runs(c.key))[0]!.state, (await runs(c.key))[0]!.error_code, alerts.length], ['failed', 'run_timeout', 1]);
});

test('Nach dem Abbruch geht keine Nachricht, kein Modell-Aufruf und kein Merker mehr hinaus, davor schon', async () => {
  const out: string[] = [];
  const late: string[] = [];
  const tg = { name: 'tg', async sendText(_chat: string, text: string) { out.push(`${this.name} ${text}`); return [1]; }, async react() { out.push('react'); } };
  const model = { create: async () => { out.push('model'); return {}; } };
  const marks = { as: (role: string) => ({ one: async (sql: string) => { out.push(`${role} ${sql}`); return null; } }) };
  let over = false;
  const c = await cron('nachzuegler', async (ctx) => {
    await ctx.tg.sendText('1', 'vorher');
    await ctx.model.create({} as never);
    const host = ctx.db.as('host');
    await host.one('vorher');
    await sleep(1300);
    for (const call of [() => ctx.tg.sendText('1', 'danach'), () => ctx.tg.react('1', 1, 'x'), () => ctx.model.create({} as never), () => host.one('danach'), () => ctx.db.as('host').one('danach')]) await call().catch((err: KernError) => { late.push(err.code); });
    over = true;
    return {};
  }, { timeoutS: 1 });
  const { s, alerts } = scheduler([c], { context: (l, runId, dueAt, signal) => ({ runId, key: l.key, dueAt, signal, tg, model, db: marks, write: async () => ({ ok: true }) }) as unknown as CronContext });
  await s.tick();
  await until(() => over, 'Zeitplan zu Ende');
  assert.deepEqual([out, late, alerts.map((a) => a[1])], [['tg vorher', 'model', 'host vorher'], Array(5).fill('run_timeout'), ['run_timeout']]);
});

// Zugang, bei dem das Anlegen des Laufs dauert.
const slowStart = (ms: number, entered = (): void => {}): Db => ({ ...db, as: (role) => ({ ...db.as(role), fn: async (name, p) => { if (name === 'agent.fn_run_start') { entered(); await sleep(ms); } return db.as(role).fn(name, p); } }) });

test('Abbruch, während der Lauf noch angelegt wird: der Zeitplan beginnt nicht mehr', async () => {
  let began = 0;
  const run = async () => { began++; await sleep(3000); return {}; };
  const stopping = await cron('abbruch_frueh', run);
  let creating = false;
  const a = scheduler([stopping], { db: slowStart(300, () => { creating = true; }) });
  void a.s.tick();
  await until(() => creating, 'Lauf wird angelegt');
  const started = performance.now();
  await a.s.stop({ waitMs: 0 });
  assert.ok(performance.now() - started < 2000, 'der Stopp wartet nicht auf den Zeitplan');
  assert.deepEqual([began, (await runs(stopping.key)).map((r) => r.state), a.alerts.length], [0, ['running'], 0]);

  // Die Zeitgrenze zählt ab dem Termin, nicht erst ab dem angelegten Lauf.
  const slow = await cron('grenze_frueh', run, { timeoutS: 1 });
  const b = scheduler([slow], { db: slowStart(1300) });
  await b.s.tick();
  assert.deepEqual([began, (await runs(slow.key))[0]!.error_code, b.alerts.map((x) => x[1])], [0, 'run_timeout', ['run_timeout']]);
});

test('Läuft der vorige Termin noch, wartet der nächste', async () => {
  let release: () => void = () => {};
  const gate = new Promise<void>((r) => { release = r; });
  const dues: string[] = [];
  const c = await cron('ueberlang', async (ctx) => { dues.push(ctx.dueAt.toISOString().slice(11, 16)); if (dues.length === 1) await gate; return {}; });
  // Vergibt jeden Termin, der nach dem letzten liegt; die echte fn prüft gegen die Uhr der Datenbank.
  let last = 0;
  const claims: Db = { ...db, as: (role) => ({ ...db.as(role), fn: async (name, p) => {
    if (name !== 'core.fn_schedule_claim') return db.as(role).fn(name, p);
    const at = Date.parse(String(p.due_at));
    if (at <= last) return { claimed: false, reason: 'already' } as never;
    last = at;
    return { claimed: true } as never;
  } }) };
  const { s } = scheduler([c], { db: claims });
  const at = (minute: number) => new Date(Date.parse('2027-06-01T10:00:05Z') + minute * 60_000);
  const first = s.tick(at(0));
  await until(() => dues.length === 1, 'erster Termin läuft');
  await s.tick(at(1));
  await sleep(200);
  assert.deepEqual(dues, ['10:00']);
  release();
  await first;
  await s.tick(at(1));
  assert.deepEqual(dues, ['10:00', '10:01'], 'danach kommt er dran');
});

test('Unklarer Schreibvorgang: Lauf bleibt offen, auch wenn der Zeitplan den Fehler verschluckt', async () => {
  const c = await cron('unklar', async (ctx) => { try { await ctx.write({ fn: 'demo.fn_x', role: 'host' }, {}); } catch { /* verschluckt */ } return {}; });
  const { s, alerts } = scheduler([c], { context: () => ({ tg: {}, model: {}, write: async () => { throw new KernError('run', 'write_unknown'); } }) as unknown as CronContext });
  await s.tick();
  assert.equal((await runs(c.key))[0]!.state, 'running');
  assert.deepEqual([alerts.map((a) => a[1]), (await state(c.key))!.error_code], [['write_unknown'], 'write_unknown']);
});

test('Geänderter Ausdruck wirkt ohne Neustart, ein falscher meldet sich einmal', async () => {
  let ran = 0;
  const c = await cron('wechsel', async () => { ran++; return {}; }, { expr: '0 0 30 2 *' });
  const { s, alerts } = scheduler([c]);
  await s.tick(); await s.tick();
  assert.deepEqual([ran, alerts.map((a) => a[1])], [0, ['cron_never']]);
  await setting('schedule', 'wechsel', 'jeden Tag');
  await s.tick(); await s.tick();
  assert.deepEqual(alerts.map((a) => a[1]), ['cron_never', 'cron_invalid']);
  await setting('schedule', 'wechsel', '* * * * *');
  await s.tick();
  assert.equal(ran, 1);
});

test('Ein langer Zeitplan oder Durchgang hält den nächsten Durchgang nicht auf', async () => {
  let release: () => void = () => {};
  const gate = new Promise<void>((r) => { release = r; });
  let [longRuns, sweeps, ran] = [0, 0, 0];
  const long = await cron('zaeh', async () => { longRuns++; await gate; return {}; });
  const second = await cron('spaeter', async () => { ran++; return {}; }, { enable: null });
  await admin.many(`UPDATE core.schedule_state SET last_due_at = now() + interval '1 hour' WHERE key = $1`, [second.key]);
  const { s } = scheduler([long, second], { sweep: async () => { sweeps++; await gate; return 0; } });
  const now = new Date();
  const first = s.tick(now);
  await until(() => longRuns === 1 && sweeps === 1, 'erster Durchgang');
  // Neuer Termin eines anderen Zeitplans, während der erste noch läuft. Die Zeile neu anlegen: Zurückstellen verbietet die Datenbank.
  await admin.many('DELETE FROM core.schedule_state WHERE key = $1', [second.key]);
  await admin.many(`INSERT INTO core.schedule_state (key, last_due_at) VALUES ($1, now() - interval '1 hour')`, [second.key]);
  const again = scheduler([second]).s;
  await again.tick(now);
  assert.equal(ran, 1);
  const parallel = s.tick(new Date(now.getTime() + 1));
  await sleep(300);
  assert.deepEqual([longRuns, sweeps], [1, 1]);
  release();
  await Promise.all([first, parallel]);
});

test('Stopp: wartet auf laufende, bricht nach der Frist ab und meldet nichts; der Lauf bleibt offen', async () => {
  let done = 0;
  const quick = await cron('kurz', async () => { await sleep(200); done++; return {}; });
  const a = scheduler([quick]);
  void a.s.tick();
  await until(async () => (await runs(quick.key)).length > 0, 'Lauf begonnen');
  await a.s.stop({ waitMs: 5000 });
  assert.deepEqual([done, (await runs(quick.key))[0]!.state], [1, 'done']);

  const stuck = await cron('fest', () => new Promise(() => {}));
  const b = scheduler([stuck]);
  void b.s.tick();
  await until(async () => (await runs(stuck.key)).length > 0, 'Lauf begonnen');
  await b.s.stop({ waitMs: 0 });
  assert.deepEqual([(await runs(stuck.key))[0]!.state, b.alerts.length, (await state(stuck.key))!.finished], ['running', 0, false]);
  await b.s.tick();
  assert.equal((await runs(stuck.key)).length, 1);
});

test('Leeren alter Inhalte: einmal je Tag, der Tag beginnt um 03:00 Haushalts-Zeit; ein Fehler dort alarmiert', async () => {
  const prunes: Record<string, number> = {};
  const both = (n: number) => ({ 'agent.fn_run_prune': n, 'agent.fn_prune_updates': n });
  let down = false;
  const counting: Db = { ...db, as: () => ({ fn: async (name: string) => { assert.match(name, /^agent\.fn_(run_prune|prune_updates)$/); if (down) throw new KernError('db', 'db_unreachable'); prunes[name] = (prunes[name] ?? 0) + 1; return { ok: true } as JsonObject; } }) as unknown as Queryable };
  const { s, alerts } = scheduler([], { db: counting });
  for (const [at, expected] of [['2026-06-01T00:59:00Z', 1], ['2026-06-01T00:59:30Z', 1], ['2026-06-01T01:00:00Z', 2], ['2026-06-01T22:30:00Z', 2], ['2026-06-02T00:59:00Z', 2], ['2026-06-02T01:00:00Z', 3]] as const) {
    await s.tick(new Date(at));
    assert.deepEqual(prunes, both(expected), at);
  }
  down = true;
  await s.tick(new Date('2026-06-03T10:00:00Z'));
  assert.deepEqual(alerts.map((a) => a.slice(0, 2)), [['kern prune', 'db_unreachable']]);
  down = false;
  await s.tick(new Date('2026-06-03T10:01:00Z'));
  assert.deepEqual(prunes, both(4));
});

test('Fehler im Durchgang über die wartenden Läufe alarmiert und hält nichts auf', async () => {
  const { s, alerts } = scheduler([], { sweep: async () => { throw new KernError('db', 'db_unreachable'); } });
  await s.tick();
  assert.deepEqual(alerts.map((a) => a.slice(0, 2)), [['kern sweep', 'db_unreachable']]);
});

test('Grammatik: der Kern nimmt genau an, was core.fn_config_cron_valid annimmt', async () => {
  const fields = ['*', '0', '5', '07', '59', '60', '23', '24', '31', '32', '7', '8', '12', '13', '*/2', '*/0', '*/99', '*/100', '1-5', '5-1', '1-5/2', '3/4', '1,2', '1,', ',1', '1,,2', '-1', '1-', 'MON', '1.5', '**', '*/', '1-5-7', '*,3', '*-3', '１'];
  const list: string[] = ['', ' ', '* * * *', '* * * * * * *', '\t*  * *\t* * ', '5 * * * * *', '60 * * * * *', '*/5 * * * * *', '* * * * *\n'];
  for (const f of fields) for (let i = 0; i < 5; i++) list.push(['*', '*', '*', '*', '*'].map((x, j) => (i === j ? f : x)).join(' '));
  const rows = await admin.many<{ expr: string; ok: boolean }>('SELECT e AS expr, core.fn_config_cron_valid(e) AS ok FROM unnest($1::text[]) e', [list]);
  assert.equal(rows.length, list.length);
  for (const { expr, ok } of rows) {
    let mine = true;
    try { parseCron(expr); } catch { mine = false; }
    assert.equal(mine, ok, JSON.stringify(expr));
  }
});
