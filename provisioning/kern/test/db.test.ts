// Zugang zur Datenbank (src/db.ts) und die Teile der Lauf-Funktionen, die zwei gleichzeitige Sitzungen brauchen. Alles Übrige der
// Funktionen prüft tests/db/core/test_fn_run_*.sql, test_fn_memory.sql und test_fn_schedule_state.sql.
import assert from 'node:assert/strict';
import { after, before, test } from 'node:test';
import { makeDb } from '../src/db.ts';
import { KernError } from '../src/types.ts';
import type { Db, JsonObject, Queryable } from '../src/types.ts';
import { collectLog, dbConfig, freshDb, sleep, until } from './helpers.ts';

let db: Db;
let admin: Queryable;
let drop: () => Promise<void>;
before(async () => { ({ db, admin, drop } = await freshDb()); });
after(async () => { await drop(); });

const code = (kind: string, value: string) => (err: unknown): boolean => err instanceof KernError && err.kind === kind && err.code === value;
const run = async (name = 'demo_agent', chat = 'test_db', deliver = 'poll'): Promise<string> =>
  (await db.as('host').fn<{ run_id: string }>('agent.fn_run_start', { kind: 'agent', name, chat_id: chat, task: 'Auftrag', deliver })).run_id;
const step = (run_id: string, kind: string, ref: string) =>
  db.as('host').fn<{ seq: number }>('agent.fn_run_step', { run_id, kind, name: 'career:record_job_match', ref });
// Wartet, bis eine andere Sitzung an einer Sperre hängt: Erst dann ist der Wettlauf wirklich gestellt.
const blocked = () => until(async () => Number((await admin.one<{ n: string }>(
  `SELECT count(*) AS n FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'`))?.n) > 0, 'eine Sitzung wartet auf eine Sperre');

// Schreib-Transaktion einer Paket-Rolle, die write_finished schon angelegt, aber noch nicht festgeschrieben hat.
async function openWrite(run_id: string, content?: JsonObject): Promise<{ commit(): Promise<void> }> {
  let release!: () => void;
  const hold = new Promise<void>((resolve) => { release = resolve; });
  let done!: Promise<void>;
  await new Promise<void>((ready, reject) => {
    done = db.tx('career_rw', async (q) => {
      await q.fn('core.fn_run_write_finished', { run_id, ref: 'toolu_1', ok: true, content });
      ready();
      await hold;
    });
    done.catch(reject);
  });
  return { commit() { release(); return done; } };
}

test('Beträge, große Zahlen, Datum und Zeit bleiben der Text der Datenbank', async () => {
  const row = await db.as('host').one(`SELECT 12.50::numeric AS money, 9007199254740993::bigint AS big, DATE '2026-03-01' AS day,
    TIMESTAMP '2026-03-01 08:00' AS local, TIMESTAMPTZ '2026-07-01 00:30+02' AS at, ARRAY[1.10, 2]::numeric[] AS moneys, ARRAY[DATE '2026-03-01'] AS days,
    ARRAY[9007199254740993]::bigint[] AS bigs, 7::int AS n, 1.5::float8 AS f, true AS yes, '{"a":[1,null]}'::jsonb AS j`);
  assert.deepEqual(row, { money: '12.50', big: '9007199254740993', day: '2026-03-01', local: '2026-03-01 08:00:00', at: '2026-07-01 00:30:00+02',
    moneys: ['1.10', '2'], days: ['2026-03-01'], bigs: ['9007199254740993'], n: 7, f: 1.5, yes: true, j: { a: [1, null] } });
});

test('Sitzung: Haushalts-Zeitzone, Name kern, je Rolle eine eigene Anmeldung', async () => {
  const sql = `SELECT session_user::text AS who, current_setting('TimeZone') AS tz, current_setting('application_name') AS app`;
  assert.deepEqual(await db.as('host').one(sql), { who: 'postgres', tz: 'Europe/Berlin', app: 'kern' });
  assert.deepEqual(await db.as('core_ro').one(sql), { who: 'core_ro', tz: 'Europe/Berlin', app: 'kern' });
  await db.ping();
});

test('Rolle ohne Passwort: hasRole ist false, der Zugriff scheitert vor der Verbindung', async () => {
  const strict = makeDb({ ...dbConfig(db), trust: false, rolePassword: (role) => (role === 'career_rw' ? 'test-fake' : undefined) }, () => {});
  assert.deepEqual([strict.hasRole('host'), strict.hasRole('career_rw'), strict.hasRole('career_ro')], [true, true, false]);
  assert.equal(strict.hasRole('postgres' as 'host'), false);
  await assert.rejects(strict.as('career_ro').many('SELECT 1'), code('definition', 'role_missing'));
  await strict.close();
});

test('Fehler tragen nur den Code der Datenbank; im Protokoll steht nie die abgelehnte Zeile', async () => {
  const { log, rows } = collectLog();
  const own = makeDb(dbConfig(db), log);
  const secret = 'geheimer Inhalt';
  await assert.rejects(own.as('host').many(`INSERT INTO agent.runs (kind, name, chat_id, task) VALUES ('agent', 'Falsch', '1', $1)`, [secret]), (err: unknown) => {
    assert.ok(code('db', 'db_23514')(err));
    assert.ok(!(err as Error).message.includes(secret));
    assert.ok((err as Error).cause);
    return true;
  });
  assert.deepEqual(rows, [{ event: 'db_error', fields: { role: 'host', code: 'db_23514' } }]);
  await own.close();
  await assert.rejects(own.as('host').many('SELECT 1'), code('db', 'db_closed'));
  const gone = makeDb({ ...dbConfig(db), port: 1 }, () => {});
  await assert.rejects(gone.ping(), code('db', 'db_unreachable'));
  await gone.close();
});

test('fn: nur <schema>.fn_<name>, undefined entfällt', async () => {
  const start = await db.as('host').fn<JsonObject>('agent.fn_run_start', { kind: 'cron', name: 'core.demo', chat_id: undefined });
  assert.equal(start.ok, true);
  await assert.rejects(db.as('host').fn('agent.fn_run_get(NULL); --' as 'a.fn_b', {}), code('definition', 'fn_name_invalid'));
});

test('tx: Fehler rollt zurück, ein verschluckter Datenbank-Fehler gilt nie als gespeichert', async () => {
  const count = async () => Number((await admin.one<{ n: string }>(`SELECT count(*) AS n FROM core.schedule_state WHERE key LIKE 'txtest.%'`))?.n);
  const sync = (q: Queryable, key: string) => q.fn('core.fn_schedule_sync', { keys: [key] });
  await assert.rejects(db.tx('host', async (q) => { await sync(q, 'txtest.a'); throw new Error('eigener Fehler'); }), /eigener Fehler/);
  assert.equal(await count(), 0);
  await assert.rejects(db.tx('host', async (q) => { await sync(q, 'txtest.b'); await q.many('SELECT 1/0').catch(() => {}); }), code('db', 'db_25p02'));
  assert.equal(await count(), 0);
  assert.equal(await db.tx('host', async (q) => { await sync(q, 'txtest.c'); return 'fertig'; }), 'fertig');
  assert.equal(await count(), 1);
});

test('tx: reißt die Verbindung ab, meldet sie db-Fehler und der Dienst läuft weiter', async () => {
  await assert.rejects(db.tx('host', async (q) => {
    const me = await q.one<{ pid: number }>('SELECT pg_backend_pid() AS pid');
    await admin.many('SELECT pg_terminate_backend($1)', [me!.pid]);
    await sleep(100);
    await q.many('SELECT 1');
  }), (err: unknown) => err instanceof KernError && err.kind === 'db');
  assert.deepEqual(await db.as('host').one('SELECT 1 AS n'), { n: 1 });
});

test('freeSql: genau eine lesende Anweisung, begrenzte Zeilen, keine Spuren in der nächsten Sitzung', async () => {
  assert.deepEqual(await db.freeSql('core_ro', `SELECT 1 AS n; -- Kommentar`), [{ n: 1 }]);
  for (const sql of ['COMMIT; SELECT 1', 'SELECT 1; COMMIT', 'SELECT 1; SELECT 2', `SET default_transaction_read_only = off`]) {
    await assert.rejects(db.freeSql('core_ro', sql), code('db', 'db_42601'), sql);
  }
  await assert.rejects(db.freeSql('career_ro', `WITH x AS (DELETE FROM career.job_matches RETURNING 1) SELECT * FROM x`), (err: unknown) => err instanceof KernError && err.kind === 'db');
  await assert.rejects(db.freeSql('career_ro', `SELECT nextval('career.job_matches_id_seq')`), (err: unknown) => err instanceof KernError && err.kind === 'db');
  const started = Date.now();
  const rows = await db.freeSql('core_ro', 'SELECT a, b FROM generate_series(1, 100000) a, generate_series(1, 100000) b');
  assert.equal(rows.length, 200);
  assert.ok(Date.now() - started < 2000, `dauerte ${Date.now() - started} ms`);
  assert.equal((await db.freeSql('core_ro', 'SELECT * FROM generate_series(1, 9)', { maxRows: 3 })).length, 3);
  await db.freeSql('core_ro', `SELECT set_config('application_name', 'fremd', false)`);
  assert.deepEqual(await db.freeSql('core_ro', `SELECT current_setting('application_name') AS app`), [{ app: 'kern' }]);
  await assert.rejects(db.freeSql('career_rw' as 'x_ro', 'SELECT 1'), code('definition', 'role_not_readonly'));
});

test('settle wartet auf ein laufendes COMMIT und meldet es als gespeichert', async () => {
  const id = await run();
  await step(id, 'write_started', 'toolu_1');
  const write = await openWrite(id, { job_match_id: 7 });
  const settled = db.as('host').fn<JsonObject>('agent.fn_run_settle_write', { run_id: id, ref: 'toolu_1' });
  await blocked();
  await write.commit();
  assert.deepEqual(await settled, { ok: true, finished: true, result_ok: true, content: { job_match_id: 7 } });
});

test('nach settle scheitert die liegen gebliebene Schreib-Transaktion samt ihrer Änderung', async () => {
  const id = await run();
  await step(id, 'write_started', 'toolu_1');
  await assert.rejects(db.tx('host', async (q) => {
    await q.fn('core.fn_schedule_sync', { keys: ['late.write'] });
    const settled = await admin.fn<JsonObject>('agent.fn_run_settle_write', { run_id: id, ref: 'toolu_1' });
    assert.deepEqual(settled, { ok: true, finished: false });
    await q.fn('core.fn_run_write_finished', { run_id: id, ref: 'toolu_1', ok: true });
  }), code('db', 'db_p0001'));
  assert.equal(await admin.one(`SELECT 1 FROM core.schedule_state WHERE key = 'late.write'`), null);
});

test('recover zählt ein COMMIT mit, das beim Absturz noch lief', async () => {
  const id = await run('demo_agent', '900501', 'telegram');
  await step(id, 'card', 'toolu_1');
  await step(id, 'write_started', 'toolu_1');
  const write = await openWrite(id);
  const recovered = db.as('host').fn<{ failed: number; messages: { chat_id: string; text: string }[] }>('agent.fn_run_recover', { run_id: id });
  await blocked();
  await write.commit();
  const { failed, messages } = await recovered;
  const text = await admin.one<{ t: string }>(`SELECT core.fn_ui_text('core.run.interrupted_saved', agent.fn_person_lang(NULL)->>'lang') AS t`);
  assert.equal(failed, 1);
  assert.notEqual(text?.t, 'core.run.interrupted_saved');
  assert.deepEqual(messages, [{ chat_id: '900501', text: text?.t }]);
});

test('zwei gleichzeitige Übernahmen: genau eine bekommt die Wahl', async () => {
  for (let round = 0; round < 5; round++) {
    const id = await run('demo_agent', '900501');
    const { token } = await db.as('host').fn<{ token: string }>('agent.fn_open_hitl_card', { execution_id: `race-${round}`, stage: 'owner', approver_uid: '900501',
      origin_chat_id: '900501', card_chat_id: '900501', choices: ['a', 'd'], ttl_minutes: 10, resume_url: 'http://127.0.0.1:1/x' });
    await db.as('host').fn('agent.fn_run_park', { token, frames: [{ run_id: id, snapshot: {}, history: [], notes: [], pending: { kind: 'write', tool_use_id: 'toolu_1' } }] });
    await db.as('host').fn('agent.fn_tap_hitl_card', { data: `hitl:${token}:a`, chat_id: '900501', chat_type: 'private' });
    const claims = await Promise.all([1, 2, 3, 4].map(() => db.as('host').fn<JsonObject>('agent.fn_run_claim_resume', { run_id: id })));
    assert.deepEqual(claims.filter((c) => c.ok).map((c) => (c.card as JsonObject).outcome), ['approved']);
    assert.equal(claims.filter((c) => c.reason === 'not_waiting').length, 3);
  }
});

test('recover mit claim_id wartet auf eine Übernahme, deren COMMIT noch läuft, und beendet nur genau sie', async () => {
  const id = await run('demo_agent', '900501');
  const { token } = await db.as('host').fn<{ token: string }>('agent.fn_open_hitl_card', { execution_id: 'claim-lost', stage: 'owner', approver_uid: '900501',
    origin_chat_id: '900501', card_chat_id: '900501', choices: ['a', 'd'], ttl_minutes: 10, resume_url: 'http://127.0.0.1:1/x' });
  await db.as('host').fn('agent.fn_run_park', { token, frames: [{ run_id: id, snapshot: {}, history: [], notes: [], pending: { kind: 'write', tool_use_id: 'toolu_1' } }] });
  const [mine, other] = ['00000000-0000-4000-8000-0000000000a1', '00000000-0000-4000-8000-0000000000a2'];
  const recover = (claim_id: string) => db.as('host').fn<{ failed: number }>('agent.fn_run_recover', { run_id: id, claim_id });
  assert.equal((await recover(mine)).failed, 0, 'noch nicht übernommen');
  let release!: () => void;
  const hold = new Promise<void>((r) => { release = r; });
  let claimed!: () => void;
  const ready = new Promise<void>((r) => { claimed = r; });
  const claim = db.tx('host', async (q) => { await q.fn('agent.fn_run_claim_resume', { run_id: id, abort: true, claim_id: mine }); claimed(); await hold; });
  await ready;
  const recovered = recover(mine);
  try { await blocked(); } finally { release(); }
  await claim;
  const left = await recovered;
  assert.equal(left.failed, 1);
  assert.equal((await recover(other)).failed, 0);
});

test('gleichzeitige Dienste: ein Termin wird einmal vergeben, Schritte bekommen verschiedene Zahlen, die Gedächtnis-Tabelle entsteht einmal', async () => {
  await admin.many(`INSERT INTO core.schedule_state (key, last_due_at) VALUES ('race.cron', now() - interval '1 day')`);
  const due = new Date(Math.floor(Date.now() / 60_000) * 60_000).toISOString();
  const claims = await Promise.all([1, 2, 3, 4].map(() => db.as('host').fn<JsonObject>('core.fn_schedule_claim', { key: 'race.cron', due_at: due })));
  assert.equal(claims.filter((c) => c.claimed === true).length, 1);
  assert.equal(claims.filter((c) => c.reason === 'already').length, 3);

  const id = await run();
  const steps = await Promise.all([1, 2, 3, 4, 5].map((n) => step(id, 'tool', `toolu_${n}`)));
  assert.deepEqual(steps.map((s) => s.seq).sort(), [1, 2, 3, 4, 5]);

  await Promise.all([1, 2, 3, 4].map((n) => db.as('host').fn('agent.fn_memory_append', { memory: 'zz_race', session: `s${n}`, user: 'Frage', assistant: 'Antwort' })));
  assert.deepEqual(await admin.one('SELECT count(*) AS n FROM agent.zz_race_chat_memory'), { n: '8' });
});
