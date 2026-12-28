// „Bot denkt nach …“ gegen die Datenbank: erneuern, über einer Karte still sein, vor der Antwort enden, nie stören.
import assert from 'node:assert/strict';
import { after, before, test } from 'node:test';
import { makeThinking } from '../src/ingress/thinking.ts';
import { KernError } from '../src/types.ts';
import type { Db, Queryable } from '../src/types.ts';
import { collectLog, faultyDb, freshDb, sleep, until } from './helpers.ts';

let db: Db;
let admin: Queryable;
let drop: () => Promise<void>;
before(async () => { ({ db, admin, drop } = await freshDb()); });
after(async () => { await drop?.(); });

function setup(over: Db = db) {
  const drafts: string[] = [];
  const waits: { ms: number; go(): void }[] = [];
  const { log, rows } = collectLog();
  const thinking = makeThinking({
    db: over, log, tg: { showThinking: async (chat) => { drafts.push(chat); return false; } },
    wait: (ms, signal) => new Promise<void>((resolve, reject) => { waits.push({ ms, go: resolve }); signal!.addEventListener('abort', () => { reject(signal!.reason as Error); }); }),
  });
  const round = (n: number) => until(() => waits.length === n, `Runde ${n}`);
  return { thinking, drafts, waits, rows, round };
}
const leases = () => admin.many<{ k: string }>('SELECT execution_id AS k FROM agent.thinking_lease ORDER BY 1');

test('Zeigt sofort und alle fünf Sekunden an, pausiert über einer offenen Karte, endet mit close', async () => {
  const s = setup();
  await s.thinking.open('900501', 'kern-1');
  assert.deepEqual(await leases(), [{ k: 'kern-1' }]);
  await s.round(1);
  s.waits[0]!.go();
  await s.round(2);
  assert.deepEqual([s.drafts, s.waits.map((w) => w.ms)], [['900501', '900501'], [5000, 5000]]);
  await admin.many("INSERT INTO agent.hitl_pending (chat_id, execution_id, expires_at) VALUES (900501, 'x', now() + interval '1 hour')");
  s.waits[1]!.go();
  await s.round(3);
  assert.equal(s.drafts.length, 2, 'keine Anzeige über der Karte');
  await s.thinking.close('kern-1');
  assert.deepEqual(await leases(), []);
  assert.deepEqual(s.rows, [], 'das Ende ist kein Fehler');
  await admin.many('DELETE FROM agent.hitl_pending');
});

test('Eine neue Nachricht im selben Chat löst die alte Anzeige ab', async () => {
  const s = setup();
  await s.thinking.open('900501', 'kern-1');
  await s.round(1);
  await s.thinking.open('900501', 'kern-2');
  await s.round(2);
  s.waits[0]!.go();
  await sleep(200);
  assert.deepEqual([s.drafts.length, s.waits.length], [2, 2], 'die alte Schleife ist zu Ende');
  await s.thinking.close('kern-2');
});

test('Zweimal dieselbe Anzeige, wie bei jeder Sprachnachricht: eine Schleife', async () => {
  const s = setup();
  for (let i = 0; i < 2; i++) await s.thinking.open('900501', 'kern-1');
  await s.round(1);
  await sleep(200);
  assert.deepEqual([s.drafts.length, s.waits.length], [1, 1]);
  await s.thinking.close('kern-1');
});

test('Datenbank weg: weder open noch close noch die Schleife stören; danach zeigt open wieder an, und nach close kommt nichts mehr', async () => {
  let down = true;
  const real = (q: Queryable): Queryable => ({ ...q, fn: (name, p) => (down ? Promise.reject(new KernError('db', 'db_unreachable')) : q.fn(name, p)) });
  const s = setup(faultyDb(db, (d) => ({ as: (role) => real(d.as(role)) })));
  await s.thinking.open('900501', 'kern-3');
  assert.equal(s.drafts.length, 0);
  down = false;
  await s.thinking.open('900501', 'kern-3');
  await s.round(1);
  down = true;
  s.waits[0]!.go();
  await until(() => s.rows.length === 2, 'die Schleife endet mit einer Zeile im Protokoll');
  down = false;
  await s.thinking.open('900501', 'kern-3');
  await s.round(2);
  down = true;
  await s.thinking.close('kern-3');
  down = false;
  s.waits[1]!.go();
  await sleep(200);
  assert.deepEqual([s.drafts.length, s.waits.length], [2, 2], 'kein Entwurf unter der Antwort');
  assert.deepEqual(s.rows.map((r) => [r.event, r.fields.code]), Array.from({ length: 3 }, () => ['ingress_error', 'db_unreachable']));
});
