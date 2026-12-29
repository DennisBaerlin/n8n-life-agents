// Fehler-Fänger: Texte, Wiederholungen, Test-Läufe, Datenbank oder Telegram weg.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { makeErrorNotifier } from '../src/error_notify.ts';
import { KernError } from '../src/types.ts';
import type { Db, JsonObject, LogFields, SendOptions, TelegramOut } from '../src/types.ts';

interface World { texts?: JsonObject; dbDown?: boolean; note?: JsonObject; tgDown?: boolean; test?: boolean; pause?: JsonObject }
function setup(w: World = {}) {
  const sent: { chat: string; text: string; opts: SendOptions | undefined }[] = [];
  const logs: [string, LogFields][] = [];
  const calls: [string, JsonObject][] = [];
  const notes: unknown[][] = [];
  let now = Date.parse('2026-06-01T08:00:00Z');
  const guard = () => { if (w.dbDown) throw new KernError('db', 'db_unreachable'); };
  const db = { as: () => ({
    // Ohne note merkt sich die Datenbank nichts, und der Alarm geht sofort hinaus.
    one: async (sql: string, values: unknown[]) => { guard(); if (!sql.includes('fn_morning_note')) return { test: w.test === true }; notes.push(values); return { r: w.note ?? { ok: false, reason: 'invalid' } }; },
    fn: async (name: string, p: JsonObject) => {
      guard(); calls.push([name, p]);
      return name === 'core.fn_llm_incident_note' ? w.pause ?? { ok: true, suppress_alert: false } : { t: w.texts ?? {}, locale: 'de-DE' };
    },
  }) } as unknown as Db;
  const tg = { sendText: async (chat: string, text: string, opts?: SendOptions) => { if (w.tgDown) throw new KernError('telegram', 'tg_unreachable'); sent.push({ chat, text, opts }); return [1]; } } as unknown as TelegramOut;
  const alert = makeErrorNotifier({ db, tg, log: (e, f = {}) => { logs.push([e, f]); }, ownerChatId: '900501', timeZone: 'Europe/Berlin', now: () => now });
  return { alert, sent, logs, calls, notes, w, wait: (ms: number) => { now += ms; } };
}
const RUN = '11111111-2222-3333-4444-555555555555';

test('Alarm: Texte aus dem Katalog, Ort, Code, Lauf, Ortszeit; nie der Text der Ausnahme', async () => {
  const s = setup({ texts: { 'core.error.title': 'Titel', 'core.error.workflow': 'Aufgabe', 'core.error.error': 'Fehler', 'core.error.time': 'core.error.time' } });
  await s.alert('cron career.x', new KernError('db', 'db_23514', { message: 'Zeile (Erika, 1200)', cause: new Error('Erika') }), RUN);
  assert.equal(s.sent.length, 1);
  assert.equal(s.sent[0]!.chat, '900501');
  assert.equal(s.sent[0]!.text, `\u26A0\uFE0F Titel\n\nAufgabe: cron career.x\nFehler: db_23514 (${RUN})\nTime: 1.6.2026, 10:00:00`);
  assert.ok(!JSON.stringify([s.sent, s.logs]).includes('Erika'));
});

test('Derselbe Alarm höchstens einmal in 10 Minuten, ein anderer sofort', async () => {
  const s = setup();
  const err = new KernError('db', 'db_42501');
  await Promise.all([s.alert('a', err), s.alert('a', err)]);
  assert.equal(s.sent.length, 1);
  await s.alert('b', err);
  await s.alert('a', new Error('x'));
  assert.equal(s.sent.length, 3);
  s.wait(599_999); await s.alert('a', err);
  assert.equal(s.sent.length, 3);
  s.wait(1); await s.alert('a', err);
  assert.equal(s.sent.length, 4);
});

test('Eine Störung wartet auf die Morgen-Nachricht; betrifft sie diese selbst, ist der Eingang blockiert oder hat der Owner keinen Chat, kommt sie sofort', async () => {
  const err = new KernError('db', 'db_42501');
  const s = setup({ note: { ok: true, id: 1 } });
  await s.alert('cron career.x', err, RUN);
  assert.deepEqual([s.sent.length, s.notes.length], [0, 1]);
  const [note, , detail] = s.notes[0]!.map((v) => (String(v).startsWith('{') ? JSON.parse(String(v)) as JsonObject : v)) as [JsonObject, string, JsonObject];
  assert.deepEqual([note.role, note.grp, note.key, note.quiet], ['owner', 'error', 'error:cron career.x:db_42501', true]);
  assert.deepEqual(detail, { workflow: 'cron career.x', step: 'db', error: `db_42501 (${RUN})` });
  for (const where of ['cron core.morning', 'kern start']) await s.alert(where, err);
  assert.deepEqual([s.sent.length, s.notes.length], [2, 1]);
  await s.alert('kern.ingress.blocked', new KernError('telegram', 'webhook_set'));
  assert.deepEqual([s.sent.length, s.notes.length], [3, 1]);
  // Derselbe Weg, aber jede gescheiterte Nachricht und jeder Aussetzer: Das hält den Bot nicht an.
  await s.alert('kern.ingress', new KernError('db', 'db_unreachable'));
  assert.deepEqual([s.sent.length, s.notes.length], [3, 2]);

  const alone = setup({ note: { ok: false, reason: 'no_chat' } });
  await alone.alert('cron career.x', err);
  assert.equal(alone.sent.length, 1);
});

test('Lauf mit Test-Kennung alarmiert nie und verbraucht den Alarm eines echten nicht', async () => {
  const s = setup({ test: true });
  await s.alert('a', new Error('x'), RUN);
  assert.equal(s.sent.length, 0);
  s.w.test = false;
  await s.alert('a', new Error('x'), RUN);
  assert.equal(s.sent.length, 1);
});

test('Datenbank weg: englische Ersatztexte, der Alarm geht trotzdem raus', async () => {
  const s = setup({ dbDown: true });
  await s.alert('kern sweep', new KernError('db', 'db_unreachable'), RUN);
  assert.match(s.sent[0]!.text, /A task in the background failed\n\nTask: kern sweep\nError: db_unreachable/);
});

test('Telegram weg: wirft nicht, der nächste gleiche Fehler versucht es wieder', async () => {
  const s = setup({ tgDown: true });
  await s.alert('a', new Error('x'));
  assert.equal(s.logs.at(-1)![0], 'error_notify_failed');
  s.w.tgDown = false;
  await s.alert('a', new Error('x'));
  assert.equal(s.sent.length, 1);
});

test('Pause des Anbieters: eigene Karte statt Roh-Alarm', async () => {
  const buttons = [[{ text: 'Nachsehen', data: 'llm:check' }]];
  const s = setup({ pause: { ok: true, suppress_alert: true, messages: [{ chat_id: '900501', text: 'Pause', buttons }] } });
  await s.alert('cron a.b', new KernError('model', 'spend_limit', { resumeAt: '2026-07-01T00:00:00Z' }));
  assert.deepEqual(s.calls[0], ['core.fn_llm_incident_note', { code: 'spend_limit', resume_at: '2026-07-01T00:00:00Z', source: 'error_notify' }]);
  assert.deepEqual(s.sent, [{ chat: '900501', text: 'Pause', opts: { buttons } }]);
  const other = setup();
  await other.alert('cron a.b', new KernError('model', 'other'));
  assert.equal(other.sent.length, 1);
});
