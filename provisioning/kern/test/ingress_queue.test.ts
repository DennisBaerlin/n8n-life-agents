// Schlange und once gegen die Datenbank: Reihenfolge je Chat, Tipps nebenher, Störungen ohne Verlust und ohne zweite Bearbeitung.
import assert from 'node:assert/strict';
import { after, before, beforeEach, test } from 'node:test';
import { setTimeout as pauseFor } from 'node:timers/promises';
import { makeQueue, once } from '../src/ingress/queue.ts';
import type { QueueDeps } from '../src/ingress/queue.ts';
import type { Claimed, TgUpdate } from '../src/ingress/types.ts';
import { codeOf } from '../src/log.ts';
import { KernError } from '../src/types.ts';
import type { Db, FnName, JsonObject, Queryable } from '../src/types.ts';
import { breakWrite, collectLog, faultyDb, freshDb, sleep, until } from './helpers.ts';

let db: Db;
let admin: Queryable;
let drop: () => Promise<void>;
before(async () => {
  ({ db, admin, drop } = await freshDb());
  await admin.many('CREATE TABLE public.effect (note text)');
});
after(async () => { await drop?.(); });
beforeEach(async () => { await admin.many('DELETE FROM agent.tg_updates'); await admin.many('DELETE FROM public.effect'); });

const A = 900501;
const B = 900502;
const down = () => new KernError('db', 'db_unreachable');
// Ein Befehl wartet nicht auf weitere Nachrichten.
const message = (id: number, chat = A, text = `/n${id}`): TgUpdate => ({ update_id: id, message: { message_id: id, date: 1_780_000_000, chat: { id: chat, type: 'private' }, from: { id: chat }, text } });
const tap = (id: number, data = 'x'): TgUpdate => ({ update_id: id, callback_query: { id: `q${id}`, data, from: { id: A }, message: message(id).message! } });
const record = (...updates: TgUpdate[]) => Promise.all(updates.map((update) => admin.fn('agent.fn_record_update', { update: update as unknown as JsonObject })));
const state = async (id: number) => { const r = await admin.one<{ state: string; code: string | null }>('SELECT state, code FROM agent.tg_updates WHERE update_id = $1', [id]); return r && [r.state, r.code]; };
const finished = (...ids: number[]) => until(async () => (await Promise.all(ids.map(state))).every((s) => s?.[0] === 'done'), `fertig: ${ids.join(', ')}`);

// Jede Bearbeitung hängt, bis der Test sie mit end beendet; auto beendet sie sofort.
function setup(o: { db?: Db; auto?: true; release?: boolean; wait?: QueueDeps['wait']; onError?: QueueDeps['onError'] } = {}) {
  const started: number[] = [];
  const got: Claimed[] = [];
  const alerts: string[] = [];
  const errors: [number, string][] = [];
  const waits: number[] = [];
  const open = new Map<number, (r: string | undefined | Error) => void>();
  const { log, rows } = collectLog();
  const work = (c: Claimed): Promise<string | undefined> => {
    started.push(c.updateId);
    got.push(c);
    return o.auto ? Promise.resolve(undefined) : new Promise((resolve, reject) => { open.set(c.updateId, (r) => { if (r instanceof Error) reject(r); else resolve(r); }); });
  };
  const queue = makeQueue({
    db: o.db ?? db, log, alert: async (_where, err) => { alerts.push(codeOf(err)); },
    wait: o.wait ?? (async (ms) => { waits.push(ms / 1000); }),
    onMessage: work, onTap: (c, freeSlot) => { if (o.release) freeSlot(); return work(c); },
    onError: o.onError ?? (async (c, err) => { errors.push([c.updateId, codeOf(err)]); }),
  });
  const end = (id: number, r?: string | Error): void => { open.get(id)!(r); };
  return { queue, started, got, alerts, errors, waits, rows, end, runs: (...ids: number[]) => until(() => ids.every((id) => started.includes(id)), `begonnen: ${ids.join(', ')}`) };
}
// Die ersten times Aufrufe von fn scheitern; done: erst nachdem die Datenbank sie ausgeführt hat.
const failing = (fn: string, times: number, done = false): Db => faultyDb(db, (real) => ({ as: (role) => {
  const q = real.as(role);
  return { ...q, async fn<T>(name: FnName, p: JsonObject): Promise<T> {
    const fail = name === fn && times-- > 0;
    if (fail && !done) throw down();
    const r = await q.fn<T>(name, p);
    if (fail) throw down();
    return r;
  } };
} }));

test('Je Chat der Reihe nach, andere Chats und Tipps laufen daneben; ein Anstoß während der Arbeit geht nicht verloren', async () => {
  const s = setup();
  await record(message(1), message(3, B), tap(4));
  s.queue.message(String(A));
  await s.runs(1);
  s.queue.message(String(B));
  s.queue.tap(4);
  await s.runs(3, 4);
  await record(message(2));
  s.queue.message(String(A));
  await sleep(200);
  assert.ok(!s.started.includes(2), 'die zweite wartet');
  s.end(1, 'interrupted');
  await s.runs(2);
  assert.deepEqual(await state(1), ['done', 'interrupted']);
  for (const id of [2, 3, 4]) s.end(id);
  await finished(2, 3, 4);
  assert.deepEqual([s.started.toSorted(), s.alerts], [[1, 2, 3, 4], []]);
});

test('Ein Anstoß, während die Schlange gerade „nichts da“ erfährt, geht nicht verloren', async () => {
  const s = setup({ auto: true, db: faultyDb(db, (real) => ({ as: (role) => {
    const q = real.as(role);
    return { ...q, async fn<T>(name: FnName, p: JsonObject): Promise<T> {
      const r = await q.fn<T>(name, p);
      if ((r as { action?: string }).action === 'none' && !s.started.length) { await record(message(1)); s.queue.message(String(A)); }
      return r;
    } };
  } })) });
  s.queue.message(String(A));
  await finished(1);
  assert.deepEqual(s.started, [1]);
});

test('Zehn Tipps vor dem Lauf-Start halten den elften auf, zehn lange Läufe nicht; derselbe Tipp läuft einmal', async () => {
  const ids = Array.from({ length: 11 }, (_x, i) => i + 1);
  for (const release of [false, true]) {
    await admin.many('DELETE FROM agent.tg_updates');
    const s = setup({ release });
    await record(...ids.map((id) => tap(id, id === 11 ? 'hitl:abc:a' : 'advisor:x')));
    for (const id of [...ids, 1]) s.queue.tap(id);
    await s.runs(...ids.slice(0, 10));
    if (!release) {
      await sleep(200);
      assert.equal(s.started.length, 10);
      s.end(3);
    }
    await s.runs(11);
    for (const id of ids) if (release || id !== 3) s.end(id);
    await finished(...ids);
    s.queue.tap(1);
    await s.queue.stop(5_000);
    assert.deepEqual(s.started.toSorted((a, b) => a - b), ids, `Platz frei: ${release}`);
  }
});

test('Jeder fertige Tipp gibt seinen Platz zurück, auch wenn gerade keiner wartet', async () => {
  const s = setup({ auto: true });
  for (let id = 1; id <= 11; id++) {
    await record(tap(id));
    s.queue.tap(id);
    await finished(id);
  }
});

test('Datenbank weg beim Beanspruchen oder Abschließen: Wiederholung, ein Alarm, genau eine Bearbeitung', async () => {
  for (const [fn, times, waits] of [['agent.fn_claim_update', 2, [1, 2]], ['agent.fn_finish_update', 6, [1, 2, 5, 10, 30, 30]]] as const) {
    await admin.many('DELETE FROM agent.tg_updates');
    const s = setup({ db: failing(fn, times), auto: true });
    await record(message(1), message(2));
    s.queue.message(String(A));
    await finished(1, 2);
    assert.deepEqual([s.started, s.waits, s.alerts], [[1, 2], waits, ['db_unreachable']], fn);
  }
});

test('Nur die Bestätigung des Beanspruchens verloren: Die Wiederholung bekommt dieselbe Arbeit, auch bei doppeltem Anstoß genau einmal', async () => {
  // Vier: Auch jeder überzählige Anstoß verlöre seine Bestätigung und fragte noch einmal.
  const s = setup({ db: failing('agent.fn_claim_update', 4, true), auto: true });
  await record(message(1), tap(2));
  s.queue.message(String(A));
  for (let i = 0; i < 3; i++) s.queue.tap(2);
  await finished(1, 2);
  assert.deepEqual([s.got.map((c) => [c.updateId, c.attempts]).toSorted(), s.alerts], [[[1, 1], [2, 1]], ['db_unreachable', 'db_unreachable']]);
});

test('Dicht aufeinander folgende Texte: Die Schlange wartet, wie lange die Datenbank sagt, und bearbeitet sie als eine', async () => {
  const waits: number[] = [];
  const s = setup({ auto: true, wait: async (ms) => { waits.push(ms); await sleep(ms); } });
  await record(message(1, A, 'Erster Teil'));
  s.queue.message(String(A));
  await record(message(2, A, 'Zweiter Teil'));
  s.queue.message(String(A));
  await finished(1, 2);
  assert.ok(waits.length > 0 && waits.every((ms) => ms > 0 && ms <= 1500), `Wartezeiten ${waits.join(', ')}`);
  assert.deepEqual(s.got.map((c) => [c.updateId, c.update.message?.text, c.attempts]), [[1, 'Erster Teil\n\nZweiter Teil', 1]]);
});

test('Fehler im Weg: gemeldet, Code am Update, die nächste kommt dran', async () => {
  const s = setup();
  await record(message(1), message(2));
  s.queue.message(String(A));
  await s.runs(1);
  s.end(1, new KernError('telegram', 'tg_400'));
  await s.runs(2);
  s.end(2);
  await finished(1, 2);
  assert.deepEqual([s.errors, await state(1), await state(2)], [[[1, 'tg_400']], ['done', 'tg_400'], ['done', null]]);
});

test('Meldung an den Nutzer: Sie wartet auf die Datenbank, ein anderer Fehler hält nicht auf; hält der Dienst vorher an, bleibt die Nachricht offen', async () => {
  for (const [code, times, reads, want] of [['db_57p03', 3, 4, ['done', 'tg_400']], ['db_42501', 9, 1, ['done', 'tg_400']], ['db_unreachable', Infinity, 0, ['working', null]]] as const) {
    await admin.many('DELETE FROM agent.tg_updates');
    let n = 0;
    const s = setup({ wait: (_ms, signal) => pauseFor(5, undefined, { signal }), onError: async (_c, _err, read) => {
      await read(async () => { if (++n <= times) throw new KernError('db', code); });
    } });
    await record(message(1));
    s.queue.message(String(A));
    await s.runs(1);
    s.end(1, new KernError('telegram', 'tg_400'));
    if (reads) await finished(1); else await until(() => n > 2, 'wiederholt');
    await s.queue.stop(50);
    await sleep(50);
    assert.deepEqual([await state(1), reads ? n : 0], [want, reads], code);
  }
});

test('Anhalten: Begonnenes wird fertig, auch wenn das Abschließen erst beim zweiten Mal klappt, Neues bleibt liegen, Abgebrochenes bleibt für den nächsten Start offen', async () => {
  const s = setup({ db: failing('agent.fn_finish_update', 1) });
  await record(message(1), message(2), message(3, B), tap(4));
  s.queue.message(String(A));
  s.queue.message(String(B));
  s.queue.tap(4);
  await s.runs(1, 3, 4);
  const stopped = s.queue.stop(5_000);
  s.end(1);
  s.end(3, new KernError('run', 'stopped'));
  s.end(4, 'stopped');
  await stopped;
  assert.deepEqual(await Promise.all([1, 2, 3, 4].map(state)), [['done', null], ['new', null], ['working', null], ['working', null]]);
  s.queue.message(String(A));
  await sleep(100);
  assert.deepEqual([s.started.length, s.errors], [3, []], 'nach dem Anhalten beginnt nichts, und niemand bekommt einen Fehlertext');

  await admin.many('DELETE FROM agent.tg_updates');
  const long = setup();
  await record(message(5));
  long.queue.message(String(A));
  await long.runs(5);
  const from = Date.now();
  await long.queue.stop(200);
  assert.ok(Date.now() - from < 3_000, 'nach der Frist wartet stop nicht weiter');
});

// ---- once ----------------------------------------------------------------------------------------------------------
const claimed = async (id: number): Promise<Claimed> => {
  await record(tap(id));
  const r = await admin.fn<{ action: string; update: TgUpdate; attempts: number }>('agent.fn_claim_update', { update_id: id });
  assert.equal(r.action, 'process');
  return { updateId: id, update: r.update, attempts: r.attempts };
};
const effects = async () => (await admin.one<{ n: number }>('SELECT count(*)::int AS n FROM public.effect'))!.n;
// Wie core.fn_dispatch_callback: Beim zweiten Mal ist nichts mehr da.
const take = async (q: Queryable): Promise<JsonObject> => {
  const first = await q.one("INSERT INTO public.effect SELECT 'x' WHERE NOT EXISTS (SELECT 1 FROM public.effect) RETURNING note");
  return { taken: first !== null };
};

test('once: Nach einem Absturz liest der zweite Versuch das Ergebnis des ersten, auch über die Schlange', async () => {
  const c = await claimed(1);
  assert.deepEqual(await once(c, db, take), { taken: true });
  // Absturz: Der Neustart stellt die Zeile zurück.
  await admin.fn('agent.fn_recover_updates', {});
  assert.deepEqual(await state(1), ['new', null]);
  const s = setup({ auto: true });
  s.queue.tap(1);
  await s.runs(1);
  assert.deepEqual([s.got[0]!.attempts, s.got[0]!.result], [2, { taken: true }]);
  await finished(1);

  const other = await claimed(2);
  assert.deepEqual(await once(other, db, take), { taken: false }, 'jede Nachricht hat ihr eigenes Ergebnis');
});

test('once: Bestätigung des COMMIT verloren, die Wiederholung liefert das gespeicherte Ergebnis', async () => {
  const c = await claimed(1);
  let lost = 0;
  const waits: number[] = [];
  const flaky = breakWrite(db, { fn: 'agent.fn_save_update_result', afterCommit: async () => { if (lost++ === 0) throw down(); } });
  assert.deepEqual(await once(c, flaky, take, async (ms) => { waits.push(ms); }), { taken: true });
  assert.deepEqual([waits, await effects()], [[1000], 1]);
});

test('once: Nur eine fehlende Verbindung wird wiederholt, und nicht endlos; ein Fehler speichert nichts', async () => {
  const c = await claimed(1);
  const waits: number[] = [];
  const pause = async (ms: number) => { waits.push(ms / 1000); };
  for (const code of ['db_unreachable', 'db_57p01', 'db_57p03']) {
    waits.length = 0;
    await assert.rejects(once(c, faultyDb(db, () => ({ tx: () => Promise.reject(new KernError('db', code)) })), take, pause), { code });
    assert.deepEqual(waits, [1, 2, 5, 10], code);
  }
  await assert.rejects(once(c, db, async (q) => { await take(q); await q.many('SELECT 1/0'); return {}; }, pause), (e: KernError) => e.code === 'db_22012');
  assert.deepEqual([waits.length, await effects()], [4, 0]);
  assert.deepEqual(await once(c, db, take), { taken: true });
});

test('Eine gemerkte Nachricht läuft noch einmal durch die Schlange, ihr Zurücklegen steht in derselben Transaktion', async () => {
  const s = setup({ auto: true });
  await record(message(1));
  s.queue.message(String(A));
  await finished(1);
  const c = await claimed(2);
  const r = await once(c, db, (q) => q.fn<JsonObject>('agent.fn_requeue_update', { update: message(1) as unknown as JsonObject }));
  s.queue.message(String(r.chat_id));
  await until(() => s.started.length === 2, 'zweite Bearbeitung');
  await finished(1);
  assert.deepEqual(s.got.map((g) => [g.updateId, g.update.message?.text]), [[1, '/n1'], [1, '/n1']]);
});
