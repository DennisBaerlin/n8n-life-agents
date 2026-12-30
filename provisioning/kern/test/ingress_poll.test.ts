// Abholen: Bestätigt wird erst, was abgelegt oder gemeldet ist; keine Störung verliert eine Nachricht oder hält die übrigen auf.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { test } from 'node:test';
import { setImmediate as turn } from 'node:timers/promises';
import { makePoller } from '../src/ingress/poll.ts';
import type { PollStatus, TgUpdate } from '../src/ingress/types.ts';
import { codeOf } from '../src/log.ts';
import { KernError } from '../src/types.ts';
import type { Db, JsonObject } from '../src/types.ts';
import { collectLog, freshDb, until } from './helpers.ts';

const CHAT = 900501;
const message = (id: number, text = `Notiz ${id}`, more: JsonObject = {}): TgUpdate => ({ update_id: id, message: { message_id: id, chat: { id: CHAT, type: 'private' }, from: { id: CHAT }, text, ...more } });
const tg = (code: string, retryAfterS?: number) => new KernError('telegram', code, { retryAfterS });
const dbErr = (code: string) => new KernError('db', code);
const times = <T>(n: number, x: T): T[] => Array.from({ length: n }, () => x);

interface World {
  // Antworten der Abrufe der Reihe nach; danach hängt der Abruf wie beim echten Telegram.
  next: (TgUpdate[] | KernError)[];
  // Antworten auf die Frage nach der Webadresse; danach ''.
  webhook?: (string | KernError | Promise<string>)[];
  // Fehler beim Ablegen je Kennung, der Reihe nach.
  bad?: Record<number, string[]>;
  record?: (u: TgUpdate) => Promise<void>;
  db?: Db;
}
function setup(w: World) {
  const seen = { offsets: [] as (number | undefined)[], waits: [] as number[], alerts: [] as string[], places: [] as string[], stored: [] as number[], nudged: [] as (string | number)[], acks: [] as string[], webhooks: 0, blocked: [] as PollStatus['blocked'][] };
  let clock = Date.parse('2026-06-01T08:00:00Z');
  const fake = { as: () => ({ async fn(_name: string, { update }: { update: TgUpdate }) {
    await w.record?.(update);
    const code = w.bad?.[update.update_id]?.shift();
    if (code) throw dbErr(code);
    seen.stored.push(update.update_id);
    return { ok: true, stored: true, chat_id: String(CHAT) };
  } }) } as unknown as Db;
  const { log, rows } = collectLog();
  const poller = makePoller({
    db: w.db ?? fake, log, now: () => clock,
    alert: async (where, err) => { seen.alerts.push(codeOf(err)); seen.places.push(where); },
    ack: async (id) => { seen.acks.push(id); },
    queue: { message: (chat) => { seen.nudged.push(chat); }, tap: (id) => { seen.nudged.push(id); }, stop: async () => {} },
    async wait(ms) { seen.waits.push(ms / 1000); seen.blocked.push(poller.status().blocked); clock += ms; await turn(); },
    source: {
      async next(offset, signal) {
        seen.offsets.push(offset);
        const answer = w.next.shift();
        if (answer instanceof KernError) throw answer;
        return answer ?? new Promise((_resolve, reject) => { signal.addEventListener('abort', () => { reject(signal.reason as Error); }); });
      },
      async webhookUrl() {
        seen.webhooks++;
        const answer = await w.webhook?.shift();
        if (answer instanceof KernError) throw answer;
        return answer ?? '';
      },
    },
  });
  // Läuft, bis alle Antworten verbraucht sind und der letzte Abruf hängt.
  const drained = async () => { const n = w.next.length; await poller.start(); await until(() => seen.offsets.length === n + 1, 'alle Abrufe'); await poller.stop(); };
  return { poller, seen, rows, drained };
}

test('Bestätigt wird erst nach der Ablage, angestoßen direkt nach jeder; nach einer leeren Antwort zählt auch eine kleinere Kennung', async () => {
  let release!: () => void;
  const held = new Promise<void>((resolve) => { release = resolve; });
  const tap: TgUpdate = { update_id: 9, callback_query: { id: 'q9', data: 'x', from: { id: CHAT }, message: message(1).message! } };
  const group = { update_id: 10, callback_query: { ...tap.callback_query!, id: 'q10', message: { message_id: 1, chat: { id: -5, type: 'group' } } } };
  const s = setup({ next: [[message(8), tap, group], [], [message(3)]], record: async (u) => { if (u.update_id === 9) await held; } });
  const all = s.drained();
  await until(() => s.seen.nudged.length === 1, 'die erste ist angestoßen');
  await turn();
  assert.deepEqual([s.seen.offsets, s.seen.stored, s.poller.status().last_ok_at], [[undefined], [8], null], 'solange eine Ablage offen ist, kommt kein Abruf');
  release();
  await all;
  assert.deepEqual(s.seen, { ...s.seen, offsets: [undefined, 11, undefined, 4], stored: [8, 9, 3], nudged: [String(CHAT), 9, String(CHAT)], acks: ['q10'], waits: [], alerts: [] });
});

test('Störungen: Wartezeiten, was bestätigt wird und wann ein Alarm kommt', async () => {
  const two = () => [message(1), message(2)];
  type Row = [string, World, { offsets?: unknown[]; waits: number[]; alerts: string[]; stored?: number[]; nudged?: number; webhooks?: number; blocked?: unknown[] }];
  const table: Row[] = [
    ...['db_unreachable', 'db_closed', 'db_08006', 'db_53300', 'db_57p01'].map((code): Row => [`Datenbank weg (${code}): derselbe Abruf noch einmal, nichts bestätigt`,
      { next: times(7, null).map(two), bad: { 2: times(6, code) } }, { offsets: [...times(7, undefined), 3], waits: [1, 2, 5, 10, 30, 30], alerts: [], stored: [...times(7, 1), 2], nudged: 8 }]),
    ...['db_22p05', 'db_23514', 'db_p0001'].map((code): Row => [`Unlesbar (${code}): ein Alarm, die nächste wird bearbeitet`,
      { next: [two()], bad: { 1: [code] } }, { offsets: [undefined, 3], waits: [], alerts: [code], stored: [2] }]),
    ['Unlesbar, danach ist die Datenbank weg: Der zweite Abruf versucht es nicht noch einmal', { next: [two(), two()], bad: { 1: ['db_23514', 'db_23514'], 2: ['db_unreachable'] } }, { waits: [1], alerts: ['db_23514'], stored: [2] }],
    ['Anderer Fehler beim Ablegen: fünf Versuche, dann wie unlesbar', { next: times(5, null).map(two), bad: { 1: times(9, 'db_42883') } }, { offsets: [...times(5, undefined), 3], waits: [1, 2, 5, 10], alerts: ['db_42883'], stored: [2] }],
    ['Netz weg: ein Alarm nach fünf Minuten, der offset bleibt', { next: [[message(4)], ...times(20, tg('tg_unreachable'))] }, { offsets: [undefined, ...times(21, 5)], waits: [1, 2, 5, 10, ...times(16, 30)], alerts: ['tg_unreachable'] }],
    ['Kurz weg: kein Alarm, danach beginnt die Zählung neu', { next: [...times(9, tg('tg_502')), [], tg('tg_502')] }, { waits: [1, 2, 5, 10, ...times(5, 30), 1], alerts: [] }],
    ['Sperre wegen zu vieler Aufrufe: Wartezeit aus der Antwort', { next: [tg('tg_429', 9)] }, { waits: [9], alerts: [] }],
    ['Anderer Empfänger: nach dreien in Folge gemeldet, danach seltener gefragt', { next: [...times(4, tg('tg_409')), []] }, { waits: [5, 5, 30, 30], alerts: ['conflict'], webhooks: 5, blocked: [null, null, 'conflict', 'conflict'] }],
    ['Dazwischen ein anderer Fehler: nicht in Folge', { next: [tg('tg_409'), tg('tg_409'), tg('tg_502'), tg('tg_409')] }, { waits: [5, 5, 5, 5], alerts: [], webhooks: 4 }],
    ['Webadresse gesetzt: kein Abruf, ein Alarm, jede Minute neu geprüft', { webhook: ['https://example.org/hook', 'https://example.org/hook'], next: [[]] }, { offsets: [undefined, undefined], waits: [60, 60], alerts: ['webhook_set'], webhooks: 3, blocked: times(2, 'webhook_set') }],
    ['Webadresse kam im Betrieb dazu', { webhook: ['', 'https://example.org/hook'], next: [tg('tg_409'), []] }, { waits: [5, 60], alerts: ['webhook_set'], webhooks: 3, blocked: [null, 'webhook_set'] }],
    ['Frage nach der Webadresse scheitert: noch kein Abruf', { webhook: [tg('tg_unreachable')], next: [] }, { offsets: [undefined], waits: [1], alerts: [], webhooks: 2 }],
  ];
  for (const [what, w, want] of table) {
    const s = setup(w);
    await s.drained();
    const got = { ...s.seen, nudged: s.seen.nudged.length };
    assert.deepEqual(got, { ...got, ...want }, what);
    // Der eigene Ort entscheidet, dass der Owner es sofort erfährt (error_notify.ts).
    assert.deepEqual(got.places, want.alerts.map((code) => (['webhook_set', 'conflict'].includes(code) ? 'kern.ingress.blocked' : 'kern.ingress')), what);
    assert.deepEqual(s.poller.status().blocked, null, what);
    assert.ok(!JSON.stringify(s.rows).includes('Notiz'), `${what}: kein Inhalt im Protokoll`);
  }
});

test('Zustand für /health: Fehler in Folge, letzter Erfolg', async () => {
  const s = setup({ next: [tg('tg_502'), tg('tg_502')] });
  assert.deepEqual(s.poller.status(), { on: false, last_ok_at: null, failures: 0, blocked: null });
  await s.poller.start();
  await until(() => s.seen.offsets.length === 3, 'zwei Fehler');
  assert.deepEqual(s.poller.status(), { on: true, last_ok_at: null, failures: 2, blocked: null });
  await s.poller.stop();
  const ok = setup({ next: [tg('tg_502'), []] });
  await ok.drained();
  assert.deepEqual(ok.poller.status(), { on: false, last_ok_at: '2026-06-01T08:00:01.000Z', failures: 0, blocked: null });
});

test('Anhalten beendet den hängenden Abruf und die Frage nach der Webadresse; der Rest eines Abrufs bleibt unbestätigt', async () => {
  const hanging = setup({ next: [] });
  await hanging.poller.start();
  await until(() => hanging.seen.offsets.length === 1, 'Abruf hängt');
  await hanging.poller.stop();
  const asking = setup({ next: [], webhook: [new Promise(() => {})] });
  await asking.poller.start();
  await asking.poller.stop();
  assert.equal(asking.seen.offsets.length, 0);
  let stopping: Promise<void> | undefined;
  const middle = setup({ next: [[message(1), message(2)]], record: async () => { stopping = middle.poller.stop(); } });
  await middle.poller.start();
  await until(() => stopping !== undefined, 'angehalten');
  await stopping;
  assert.deepEqual([middle.seen.stored, middle.seen.offsets], [[1], [undefined]]);
});

test('Gegen die Datenbank: Was fast einen Tag gewartet hat, wird abgelegt und bearbeitet, wie core.heartbeat.lookback es verspricht', async (t) => {
  const { db, drop } = await freshDb();
  t.after(drop);
  const now = Math.floor(Date.now() / 1000);
  const s = setup({ db, next: [[message(1, 'gestern', { date: now - 86_000 }), message(2, 'eben', { date: now - 60 })]] });
  await s.drained();
  assert.deepEqual([s.seen.alerts, s.seen.offsets], [[], [undefined, 3]]);
  let got: JsonObject = {};
  await until(async () => (got = await db.as('host').fn<JsonObject>('agent.fn_claim_update', { chat_id: String(CHAT) })).action === 'process', 'die alte Nachricht');
  assert.equal((got.update as unknown as TgUpdate).message!.text, 'gestern');
  for (const lang of ['de', 'en', 'ko']) {
    const texts = JSON.parse(await readFile(new URL(`../../../packages/core/locales/${lang}.json`, import.meta.url), 'utf8')) as Record<string, string>;
    assert.match(texts['core.heartbeat.lookback']!, /24/, lang);
  }
});

test('Gegen die Datenbank: Nullzeichen wird entfernt, ein verbotener Wert gemeldet, der Rest abgelegt', async (t) => {
  const { db, admin, drop } = await freshDb();
  t.after(drop);
  const s = setup({ db, next: [[message(1, 'vor\0nach'), { ...message(2), message: { ...message(2).message!, chat: { id: -7, type: 'private' } } }, message(3)]] });
  await s.drained();
  assert.equal(s.seen.alerts.length, 1);
  assert.match(s.seen.alerts[0]!, /^db_(22|23|p0)/);
  assert.deepEqual(s.seen.offsets, [undefined, 4]);
  assert.deepEqual(await admin.many("SELECT update_id::int AS id, payload->'message'->>'text' AS text FROM agent.tg_updates ORDER BY 1"), [{ id: 1, text: 'vornach' }, { id: 3, text: 'Notiz 3' }]);
});
