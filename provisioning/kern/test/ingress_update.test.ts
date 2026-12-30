// Reine Regeln des Eingangs: was wegfällt, welche Art eine Nachricht hat, Auftrag für Dateien, Befehle.
import assert from 'node:assert/strict';
import { after, test } from 'node:test';
import { attachmentTask, commandOf, intakeOf, messageKind } from '../src/ingress/update.ts';
import type { TgMessage, TgUpdate } from '../src/ingress/types.ts';
import { builtNodes, coreValues, evaluate, nodeOf } from './tool_bench.ts';

const values = coreValues('ingress_update');
after(() => { values.check(); });

const chat = { id: 900501, type: 'private' };
const from = { id: 900501 };
const msg = (more: Partial<TgMessage> & Record<string, unknown> = {}): TgMessage => ({ message_id: 1, chat, from, ...more });
const update = (more: Record<string, unknown>): TgUpdate => ({ update_id: 1, ...more });

test('Angenommen werden nur Nachrichten von Menschen und Tipps im Einzelchat', () => {
  const tap = (more: Record<string, unknown> = {}) => update({ callback_query: { id: 'q1', data: 'x', from, message: msg(), ...more } });
  const drop = { kind: 'drop' };
  const cases: [string, TgUpdate, unknown][] = [
    ['Text', update({ message: msg({ text: 'Hallo' }) }), { kind: 'message' }],
    ['unbekannte Art geht weiter, erst der Nachrichten-Weg beendet sie', update({ message: msg({ sticker: {} }) }), { kind: 'message' }],
    ['Tipp', tap(), { kind: 'callback' }],
    ['Gruppe', update({ message: msg({ text: 'Hallo', chat: { id: -5, type: 'group' } }) }), drop],
    ['Tipp in einer Gruppe wird quittiert', tap({ message: msg({ chat: { id: -5, type: 'supergroup' } }) }), { kind: 'drop', answerCallbackId: 'q1' }],
    ['Tipp ohne Nachricht', tap({ message: undefined }), { kind: 'drop', answerCallbackId: 'q1' }],
    ['ohne Chat', update({ message: msg({ chat: undefined }) }), drop],
    ['Bot', update({ message: msg({ text: 'x', from: { id: 1, is_bot: true } }) }), drop],
    ['andere Art von Update', update({ edited_message: msg({ text: 'x' }) }), drop],
    ...['pinned_message', 'forum_topic_created', 'message_auto_delete_timer_changed', 'chat_background_set', 'write_access_allowed', 'connected_website', 'proximity_alert_triggered',
      'successful_payment', 'refunded_payment', 'gift', 'unique_gift', 'checklist_tasks_done'].map((key): [string, TgUpdate, unknown] => [key, update({ message: msg({ [key]: {} }) }), drop]),
  ];
  for (const [what, u, want] of cases) assert.deepEqual(intakeOf(u), want, what);
});

test('Art der Nachricht, in fester Reihenfolge', async () => {
  const all = { audio: { file_id: 'a' }, voice: { file_id: 'v' }, text: 't', photo: [{ file_id: 'p' }], document: { file_id: 'd' } };
  const order = ['audio', 'voice', 'text', 'photo', 'document'] as const;
  for (const [i, kind] of order.entries()) assert.equal(messageKind(msg(Object.fromEntries(order.slice(i).map((k) => [k, all[k]])))), kind);
  // Was kein Agent lesen kann, bekommt eine feste Antwort; Sticker und Ähnliches bleiben still.
  const kinds = ['video', 'video_note', 'location', 'contact', 'sticker', 'poll', 'dice', 'story'].map((key) => [key, messageKind(msg({ [key]: {} }))]);
  assert.deepEqual(kinds.map(([, kind]) => kind), [...Array(4).fill('unsupported'), ...Array(4).fill('none')]);
  assert.deepEqual(Object.fromEntries(kinds.map(([key, kind]) => [key, kind === 'unsupported'])), await values.recorded('Feste Antwort', () => {
    const rule = nodeOf(builtNodes('core', 'agent.orchestrator.main_route'), 'Unsupported type?').parameters.conditions!.conditions[0]!.leftValue;
    return Object.fromEntries(kinds.map(([key]) => [key, evaluate(rule, { 'Trigger normalize': { message: msg({ [key!]: {} }) } as never }) as boolean]));
  }));
  // Neuere Arten mit Text darin, etwa die weitergeleitete Antwort eines anderen Bots. n8n schweigt dazu.
  assert.deepEqual(['rich_message', 'checklist'].map((key) => messageKind(msg({ [key]: {} }))), ['unsupported', 'unsupported']);
});

test('Auftrag für Dateien: Unterschrift oder fester Satz, je Datei ein Marker, nie der Dateiname', () => {
  const photo = [{ file_id: 'klein' }, { file_id: 'gross' }];
  const doc = (file_name?: string) => ({ document: { file_id: 'd1', file_name } });
  const cases: [Partial<TgMessage>, string][] = [
    [{ photo }, 'Der Nutzer hat ein Foto ohne Bildunterschrift gesendet. [attachment file_id=gross type=photo]'],
    [{ photo, caption: 'Beleg' }, 'Beleg [attachment file_id=gross type=photo]'],
    [doc('Umsätze.Mai.CSV'), 'Der Nutzer hat ein Dokument ohne Bildunterschrift gesendet. [attachment file_id=d1 type=document ext=csv]'],
    ...[undefined, 'ohne', 'a.', 'a.zu_lang', 'a.neunstell', 'a.p f', 'a.] type=photo'].map((n): [Partial<TgMessage>, string] => [{ ...doc(n), caption: 'x' }, 'x [attachment file_id=d1 type=document]']),
    [{ photo, extra_files: [{ file_id: 'e1', type: 'photo' }, { file_id: 'e2', type: 'document', file_name: 'b.pdf' }] },
      'Der Nutzer hat mehrere Dateien ohne Bildunterschrift gesendet. [attachment file_id=gross type=photo] [attachment file_id=e1 type=photo] [attachment file_id=e2 type=document ext=pdf]'],
  ];
  for (const [m, want] of cases) assert.equal(attachmentTask(msg(m)), want);
});

test('Befehl: erstes Wort klein, der Rest unverändert', () => {
  const cases: [string, unknown][] = [
    ['/help', { name: '/help', rest: '' }], ['  /Start  AbC-1 \n', { name: '/start', rest: 'AbC-1' }], ['/x\nzwei Zeilen\nText', { name: '/x', rest: 'zwei Zeilen\nText' }],
    ['Hallo /help', null], ['', null],
  ];
  for (const [text, want] of cases) assert.deepEqual(commandOf(text), want, text);
});
