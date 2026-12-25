// Tipp auf eine Karte: Zuständigkeit, Quittung, Weckruf. Den ganzen Weg mit Datenbank prüft park.test.ts.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { handleTap } from '../src/tap.ts';
import type { TapDeps } from '../src/tap.ts';
import { KernError } from '../src/types.ts';
import type { Db, Json, JsonObject, TelegramOut } from '../src/types.ts';
import { collectLog } from './helpers.ts';

const TOKEN = 'abcdefghijklmnopqrstuv';
// person null = der Chat gehört zu keinem Haushaltsmitglied.
function setup(fns: Record<string, Json | Error>, over: { wake?: TapDeps['wake']; sendText?: TelegramOut['sendText']; person?: string | null } = {}) {
  const { log, rows } = collectLog();
  const calls: { name: string; params: JsonObject }[] = [];
  const answers: (string | undefined)[][] = [];
  const sent: { chat: string; text: string; opts: unknown }[] = [];
  const woken: string[] = [];
  const db = { as: () => ({ one: async () => ({ person_id: over.person === undefined ? 'kern_erika' : over.person, toast: 'Absender unbekannt' }), fn: async (name: string, params: JsonObject) => {
    calls.push({ name, params });
    const r = fns[name];
    if (r === undefined || r instanceof Error) throw r ?? new Error(`unerwartet: ${name}`);
    return r;
  } }) } as unknown as Db;
  const tg = { answerCallback: async (id: string, toast?: string) => { answers.push([id, toast]); },
    sendText: over.sendText ?? (async (chat: string, text: string, opts: unknown) => { sent.push({ chat, text, opts }); return [40 + sent.length]; }) } as unknown as TelegramOut;
  const deps: TapDeps = { db, tg, log, wake: over.wake ?? (async (ref) => { woken.push(ref.token); }) };
  return { deps, rows, calls, answers, sent, woken, tap: (data: string, callback_id: string | undefined = 'cb1') => handleTap({ data, chat_id: '900501', chat_type: 'private', callback_id }, deps) };
}

test('fremde Knöpfe bleiben beim bisherigen Weg', async () => {
  const s = setup({});
  for (const data of ['rem:on:score_jobs', 'upd:yes', 'xhitl:a:b', '']) assert.deepEqual(await s.tap(data), { handled: false });
  assert.deepEqual([s.calls, s.answers], [[], []]);
});

test('Entscheidung: vermerkt mit Chat und Chat-Art, geweckt mit der Kennung, ohne auf den Lauf zu warten', async () => {
  let ran = false;
  const s = setup({ 'agent.fn_tap_hitl_card': { ok: true, action: 'decide' } }, { wake: () => new Promise((resolve) => { setTimeout(() => { ran = true; resolve(); }, 50); }) });
  assert.deepEqual(await s.tap(`hitl:${TOKEN}:a`), { handled: true });
  assert.equal(ran, false);
  assert.deepEqual(s.calls, [{ name: 'agent.fn_tap_hitl_card', params: { data: `hitl:${TOKEN}:a`, chat_id: '900501', chat_type: 'private' } }]);
  assert.deepEqual(s.answers, [['cb1', undefined]]);
  // Der Weckruf scheitert: Der Tipp ist trotzdem vermerkt.
  const lost = setup({ 'agent.fn_tap_hitl_card': { ok: true, action: 'decide' } }, { wake: async () => { throw new KernError('db', 'db_unreachable'); } });
  assert.deepEqual(await lost.tap(`hitl:${TOKEN}:a`), { handled: true });
  await new Promise((resolve) => { setImmediate(resolve); });
  assert.deepEqual(lost.rows.map((r) => [r.event, r.fields.code]), [['run_failed', 'db_unreachable']]);
});

test('Ablehnung zeigt den Hinweis der Datenbank und weckt niemanden', async () => {
  const s = setup({ 'agent.fn_tap_hitl_card': { ok: false, toast: 'Diese Karte gilt nicht mehr.' } });
  assert.deepEqual(await s.tap(`hitl:${TOKEN}:a`), { handled: true });
  assert.deepEqual([s.answers, s.woken], [[['cb1', 'Diese Karte gilt nicht mehr.']], []]);
  await handleTap({ data: `hitl:${TOKEN}:a`, chat_id: '900501', chat_type: 'private' }, s.deps);
  assert.equal(s.answers.length, 1, 'ohne Rückruf-Kennung keine Quittung');
});

test('Chat gehört zu keinem Mitglied mehr: Hinweis, nichts vermerkt, niemand geweckt', async () => {
  const s = setup({ 'agent.fn_tap_hitl_card': { ok: true, action: 'decide' } }, { person: null });
  for (const choice of ['a', 'd', 't']) assert.deepEqual(await s.tap(`hitl:${TOKEN}:${choice}`), { handled: true });
  assert.deepEqual([s.calls, s.woken, s.answers], [[], [], Array.from({ length: 3 }, () => ['cb1', 'Absender unbekannt'])]);
});

test('Datenbank weg: quittiert, nichts geweckt, kein Wurf', async () => {
  const s = setup({ 'agent.fn_tap_hitl_card': new KernError('db', 'db_unreachable') });
  assert.deepEqual(await s.tap(`hitl:${TOKEN}:a`), { handled: true });
  assert.deepEqual([s.answers, s.woken], [[['cb1', undefined]], []]);
  assert.equal(s.rows[0]!.fields.code, 'db_unreachable');
});

test('Als Text zeigen: alle Teile in Reihenfolge, Knöpfe nur am letzten und ohne sich selbst, an die Karte angehängt', async () => {
  const card = { card_chat_id: '900502', card_parts: ['Teil 1 & <b>', ' ', 'Teil 2'], buttons: [[{ text: 'Ja', choice: 'a' }, { text: 'Nein', choice: 'd' }], [{ text: 'Als Text', choice: 't' }]] };
  const s = setup({ 'agent.fn_tap_hitl_card': { ok: true, action: 'text' }, 'agent.fn_get_hitl_card_message': card, 'agent.fn_set_hitl_card_message': { ok: true } });
  assert.deepEqual(await s.tap(`hitl:${TOKEN}:t`), { handled: true });
  assert.deepEqual(s.sent, [{ chat: '900502', text: 'Teil 1 &amp; &lt;b&gt;', opts: { html: true } },
    { chat: '900502', text: 'Teil 2', opts: { html: true, buttons: [[{ text: 'Ja', data: `hitl:${TOKEN}:a` }, { text: 'Nein', data: `hitl:${TOKEN}:d` }]] } }]);
  assert.deepEqual(s.calls.at(-1)!.params, { token: TOKEN, messages: [{ id: 42, kind: 'text', text: 'Teil 2' }] });
  assert.deepEqual(s.woken, []);
  // Die Info an den Owner hat nur diesen einen Knopf: Ihre Text-Fassung hat keinen und wird nicht angehängt.
  const info = setup({ 'agent.fn_tap_hitl_card': { ok: true, action: 'text' }, 'agent.fn_get_hitl_card_message': { ...card, buttons: [[{ text: 'Als Text', choice: 't' }]] } });
  await info.tap(`hitl:${TOKEN}:t`);
  assert.deepEqual(info.sent.map((x) => x.opts), [{ html: true }, { html: true }]);
  assert.equal(info.calls.length, 2);
});

test('Text-Fassung kommt nicht an: nur protokolliert, die Karte bleibt offen', async () => {
  const s = setup({ 'agent.fn_tap_hitl_card': { ok: true, action: 'text' }, 'agent.fn_get_hitl_card_message': { card_chat_id: '1', card_parts: ['x'], buttons: [] } }, { sendText: async () => { throw new KernError('telegram', 'tg_500'); } });
  assert.deepEqual(await s.tap(`hitl:${TOKEN}:t`), { handled: true });
  assert.deepEqual(s.rows.map((r) => [r.event, r.fields.code]), [['telegram_error', 'tg_500']]);
});
