// Karte öffnen, parken, senden, weitermachen: echte Datenbank, Telegram-Attrappe des Repos, echtes write_tool. Nur der Agenten-Lauf dahinter
// ist nachgebaut; er merkt sich, was er bekommt.
import { after, before, beforeEach, test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { makeParking, markedHtml } from '../src/park.ts';
import type { Parking, ParkingDeps } from '../src/park.ts';
import { handleTap } from '../src/tap.ts';
import { makeTelegram } from '../src/telegram.ts';
import { makeToolRunner } from '../src/write_tool.ts';
import { defineSendTool, defineWriteTool, KernError, withCard } from '../src/types.ts';
import { escapeHtml } from '../src/telegram.ts';
import type { Turn } from '../src/ingress/turn.ts';
import type { ApprovalTier, CallContext, Db, HttpClient, HttpReply, Json, JsonObject, LoadedTool, Queryable, RunFrame, Sender, TelegramOut, ToolDef } from '../src/types.ts';
import { collectLog, freshDb, household, lastCard, mocks, OWNER, PARTNER, REPO, STRANGER, text, until } from './helpers.ts';
import type { LogRow, Mocks } from './helpers.ts';

let db: Db;
let admin: Queryable;
let drop: () => Promise<void>;
let m: Mocks;
let account: number;
before(async () => {
  const started = await Promise.all([freshDb(), mocks()]);
  ({ db, admin, drop } = started[0]);
  m = started[1];
  await household(admin);
  account = Number((await admin.fn('finance.fn_create_account', { name: 'Testkonto Lindenbank', account_type: 'cash', currency: 'EUR' })).account_id);
});
after(async () => { await m?.stop(); await drop?.(); });
let seen = 0;
beforeEach(async () => {
  await admin.many('DELETE FROM agent.runs'); await admin.many('DELETE FROM agent.hitl_cards'); await admin.many('DELETE FROM agent.hitl_pending');
  await admin.many("UPDATE core.config SET value = 'false' WHERE category = 'cards' AND key = 'confirm_picture'");
  for (const method of ['sendMessage', 'sendPhoto', 'editMessageText']) await m.tgSwitch('fail', { method, off: 1 });
  seen = m.tgCalls().length;
});
const calls = (method?: string) => m.tgCalls().slice(seen).filter((c) => !method || c.method === method);

const bookTool = defineWriteTool({
  description: 'Book', action: 'the booking', fields: { amount: { type: 'string', required: true, description: 'x' } },
  write: { fn: 'finance.fn_book_transaction', role: 'finance_rw' },
  params: (i): JsonObject => ({ account_id: account, amount: i.amount, direction: 'inflow' }),
  card: (p) => ({ title: 'finance.hitl.book_transaction', card_kind: 'book', lines: [{ label: 'core.label.name', kind: 'text', value: 'A & B' }, { label: 'finance.label.amount', kind: 'money', value: p.amount, currency: 'EUR' }] }),
  result: (r) => ({ tx_id: r.tx_id }),
});
const count = async (): Promise<number> => Number((await admin.one<{ n: string }>('SELECT count(*) AS n FROM finance.transactions'))!.n);

class NoCard extends Error { value: JsonObject; constructor(value: JsonObject) { super(`keine Karte: ${JSON.stringify(value)}`); this.value = value; } }
interface Setup { parking: Parking; rows: LogRow[]; alerts: string[]; continued: { frames: RunFrame[]; sender: Sender; deliver: string; value: Json; isError?: boolean; unlinkAlerted?: true }[]; deps: ParkingDeps; tap(chat: number, data: string): Promise<void>;
  start(chat: number | string, tier: ApprovalTier, amount?: string): Promise<{ frames: RunFrame[]; sender: Sender }>; tg: TelegramOut }
function setup(over: { db?: Db; tg?(real: TelegramOut): Partial<TelegramOut>; http?: HttpClient; tool?: ToolDef } = {}): Setup {
  const { log, rows } = collectLog();
  const alerts: string[] = [];
  const alert = async (where: string, err: unknown): Promise<void> => { alerts.push(`${where} ${err instanceof KernError ? err.code : 'fremd'}`); };
  const useDb = over.db ?? db;
  const real = makeTelegram({ baseUrl: m.tgUrl, token: 'test-fake-bot' }, { log, quiet: async () => true, wait: async () => {} });
  const tg = { ...real, ...over.tg?.(real) };
  const tools: Record<string, LoadedTool> = Object.fromEntries((['owner_info', 'owner_approval', 'owner_only', 'self'] as const).map((tier) =>
    [tier, { key: `finance:${tier}`, package: 'finance', name: tier, workflow: 'x', def: over.tool ?? bookTool, tier } satisfies LoadedTool]));
  const runner = makeToolRunner({ registry: { agents: new Map(), crons: new Map(), services: new Map(), secrets: new Map(), problems: [], tools: new Map(Object.values(tools).map((t) => [t.key, t])) }, db: useDb, log, alert, secrets: () => () => undefined, settlePausesMs: [5, 5, 5] });
  const continued: Setup['continued'] = [];
  const context = (frame: { run_id: string; agent: string; depth: number; task: string }, sender: Sender): CallContext => ({ runId: frame.run_id, agent: frame.agent, package: 'finance', chatId: sender.chat_id, sender, task: frame.task,
    depth: frame.depth, db: useDb, http: null as never, model: null as never, log, signal: new AbortController().signal, tg,
    pictures: async () => null, household: true, files: null as never, texts: null as never, renderer: null as never, secret: () => undefined });
  const deps: ParkingDeps = { db: useDb, log, tg, http: over.http ?? { request: async () => { throw new KernError('http', 'http_unreachable'); } }, ownerChatId: String(OWNER), painterUrl: 'http://127.0.0.1:1',
    wakeUrl: (id) => `http://127.0.0.1:1/hitl/wake?run=${id}`, context, tools: runner, alert,
    runner: () => ({ open: async () => { throw new Error('nicht hier'); }, start: async () => { throw new Error('nicht hier'); }, async continueChain(frames, sender, deliver, result) {
      continued.push({ frames, sender, deliver, ...result });
      return { status: 'done', run_id: frames[0]!.run_id, output: 'fertig', steps: [] };
    } }) };
  const parking = makeParking(deps);
  return { parking, rows, alerts, continued, deps, tg,
    tap: async (chat, data) => {
      let woken: Promise<void> | null = null;
      assert.deepEqual(await handleTap({ data, chat_id: String(chat), chat_type: 'private', callback_id: '1' }, { db: useDb, tg, log, wake: (ref) => (woken = parking.wake(ref)) }), { handled: true });
      await woken;
    },
    // Zwei Ebenen: Verteiler und Fach-Agent, wie es im Betrieb die Regel ist.
    async start(chat, tier, amount = '12.50') {
      const root = await admin.fn<{ run_id: string; sender: Sender }>('agent.fn_run_start', { kind: 'agent', name: 'demo_router', chat_id: String(chat), task: 'Bitte buchen', deliver: 'telegram' });
      const leaf = await admin.fn<{ run_id: string }>('agent.fn_run_start', { kind: 'agent', name: 'demo_agent', chat_id: String(chat), task: 'Buche 12,50', parent_run_id: root.run_id });
      const o = await runner.runTool(tools[tier]!, { amount }, context({ run_id: leaf.run_id, agent: 'demo_agent', depth: 1, task: 'Buche 12,50' }, root.sender), 'toolu_leaf');
      if (o.kind !== 'park') throw new NoCard(o.value as JsonObject);
      const frame = (run_id: string, agent: string, depth: number, task: string, pending: RunFrame['pending']): RunFrame => ({ run_id, agent, depth, task, pending, notes: [],
        snapshot: { system: 's', model: 'm', iterations: 1, maxIterations: 5, household: false }, history: [{ role: 'user', content: task }] });
      return { sender: root.sender, frames: [frame(root.run_id, 'demo_router', 0, 'Bitte buchen', { kind: 'agent', tool_use_id: 'toolu_root', agent: 'demo_agent' }),
        frame(leaf.run_id, 'demo_agent', 1, 'Buche 12,50', (o as { request: RunFrame['pending'] }).request)] };
    } };
}
const card = (chat: number) => { const c = lastCard(calls(), chat); assert.ok(c, `keine Karte an ${chat}`); return c; };
const states = async (): Promise<string[]> => (await admin.many<{ state: string }>('SELECT state FROM agent.runs ORDER BY depth')).map((r) => r.state);
const locked = async (chat: number): Promise<Json> => (await admin.one<{ s: Json }>('SELECT agent.fn_get_hitl_pending_state($1::bigint) AS s', [String(chat)]))!.s;
const message = (s: Setup): string => String((s.continued.at(-1)!.value as JsonObject).message);
async function park(s: Setup, chat: number | string, tier: ApprovalTier, amount?: string) {
  const st = await s.start(chat, tier, amount);
  const o = await s.parking.parkAndSend(st.frames, st.sender);
  assert.ok(o.parked, JSON.stringify(o));
  return { ...st, token: o.token };
}
const expire = () => admin.many("UPDATE agent.hitl_cards SET created_at = now() - interval '1 hour', expires_at = now() - interval '1 minute' WHERE status = 'open'");

test('Owner sagt Ja: erst geparkt, dann gesendet; ein Schreibvorgang, Karte markiert, Kette geht weiter', async () => {
  const atSend: string[][] = [];
  const s = setup({ tg: (real) => ({ sendText: async (...a) => { atSend.push(await states()); return real.sendText(...a); } }) });
  const n = await count();
  const { frames, token } = await park(s, OWNER, 'owner_info');
  assert.deepEqual(atSend, [['waiting', 'waiting']]);
  const c = card(OWNER);
  assert.deepEqual([c.token, c.choices], [token, ['a', 'e', 'd']]);
  assert.match(c.text, /A &amp; B/);
  assert.match(c.text, /12,50/);
  assert.equal(await locked(OWNER), 'own');
  assert.equal(await s.parking.resume(frames[1]!.run_id), null, 'offene Karte: noch nicht dran');
  assert.equal(await s.parking.sweep(), 0);
  await s.tap(OWNER, `hitl:${token}:a`);
  assert.equal(await count(), n + 1);
  assert.equal(s.continued.length, 1);
  const got = s.continued[0]!;
  assert.ok(Number((got.value as JsonObject).tx_id) > 0);
  assert.equal(got.deliver, 'telegram');
  assert.deepEqual(got.frames.map((f) => [f.agent, f.depth, f.task, f.history]), frames.map((f) => [f.agent, f.depth, f.task, f.history]));
  assert.deepEqual(got.frames.map((f) => f.snapshot), frames.map((f) => f.snapshot), 'auch die enge Fassung gilt nach der Karte weiter');
  const edit = await until(() => calls('editMessageText')[0], 'Karte markiert');
  assert.equal(edit.body.message_id, c.messageId);
  assert.equal(edit.body.text, `${c.text}\n\n${text('core.hitl.btn_book_done')}`);
  assert.equal(edit.body.reply_markup, undefined);
  const steps = await admin.many<{ kind: string; code: string }>('SELECT kind, code FROM agent.run_steps ORDER BY seq');
  assert.deepEqual(steps.map((x) => x.kind), ['card', 'resume', 'write_started', 'write_finished']);
  assert.equal(steps[1]!.code, 'approved');
  assert.equal((await admin.one<{ approved: boolean }>('SELECT approved FROM agent.hitl_pending'))!.approved, true);
  // Zweiter Tipp: Hinweis, kein zweiter Schreibvorgang.
  await s.tap(OWNER, `hitl:${token}:a`);
  assert.equal(calls('answerCallbackQuery').at(-1)!.body.text, text('core.hitl.tap_done'));
  assert.equal(await count(), n + 1);
  assert.equal(s.continued.length, 1);
  assert.deepEqual(s.alerts, []);
});

test('Abbrechen, Anpassen mit Notiz, Ablauf: nichts gespeichert, der passende Satz', async () => {
  const n = await count();
  const s = setup();
  let p = await park(s, OWNER, 'owner_info');
  await s.tap(OWNER, `hitl:${p.token}:d`);
  assert.match(message(s), /tapped the cancel button/);
  assert.equal(s.continued[0]!.unlinkAlerted, undefined, 'ohne Alarm von hier meldet der Runner eine spätere Trennung selbst');
  assert.ok((await admin.one<{ k: string }>('SELECT decline_key AS k FROM agent.hitl_pending'))!.k, 'Wiederhol-Sperre gesetzt');
  await admin.many('DELETE FROM agent.hitl_pending');

  p = await park(s, OWNER, 'owner_info');
  await admin.fn('agent.fn_stash_hitl_note', { chat_id: String(OWNER), text: 'lieber 20 Euro' });
  await s.tap(OWNER, `hitl:${p.token}:e`);
  assert.match(message(s), /"lieber 20 Euro"\. If it says what to change/);
  assert.equal((s.continued.at(-1)!.value as JsonObject).proposal, '{"amount":"12.50"}');
  await admin.many('DELETE FROM agent.hitl_pending');

  await until(() => calls('editMessageText').length === 2 || null, 'beide markiert');
  p = await park(s, OWNER, 'owner_info');
  await expire();
  assert.equal(await s.parking.sweep(), 1);
  assert.match(message(s), /expired: nobody tapped/);
  assert.equal(s.continued.at(-1)!.unlinkAlerted, undefined);
  assert.equal(calls('editMessageText').length, 2, 'eine abgelaufene Karte bleibt, wie sie ist');
  await s.tap(OWNER, `hitl:${p.token}:a`);
  assert.equal(await count(), n);
  assert.equal(s.continued.length, 3);
});

test('Vier Augen: Mitglied, dann Owner, eine Kennung für beide Karten; Sperre im Chat des Mitglieds', async () => {
  const n = await count();
  const s = setup();
  const p = await park(s, PARTNER, 'owner_approval');
  assert.equal(calls('sendMessage').length, 1);
  await s.tap(OWNER, `hitl:${p.token}:a`);
  assert.equal(calls('answerCallbackQuery').at(-1)!.body.text, text('core.hitl.unauthorized'), 'der Owner kann die Karte des Mitglieds nicht tippen');
  await s.tap(PARTNER, `hitl:${p.token}:a`);
  assert.deepEqual(await states(), ['waiting', 'waiting'], 'wartet jetzt auf den Owner');
  assert.equal(s.continued.length, 0);
  assert.equal(await count(), n);
  const co = card(OWNER);
  assert.notEqual(co.token, p.token);
  assert.deepEqual(co.choices, ['a', 'd'], 'der Owner kann nicht anpassen');
  assert.match(co.text, /Lena/);
  const cards = await admin.many<{ execution_id: string; stage: string }>('SELECT execution_id, stage FROM agent.hitl_cards ORDER BY created_at');
  assert.deepEqual(cards.map((c) => c.stage), ['member', 'co']);
  assert.equal(cards[0]!.execution_id, cards[1]!.execution_id);
  assert.equal(await locked(PARTNER), 'other');
  await s.tap(OWNER, `hitl:${co.token}:a`);
  assert.equal(await count(), n + 1);
  assert.equal(s.continued[0]!.sender.chat_id, String(PARTNER));
  const edits = await until(() => (calls('editMessageText').length === 2 ? calls('editMessageText') : null), 'beide Karten markiert');
  assert.match(String(edits.find((e) => String(e.body.chat_id) === String(PARTNER))!.body.text), /ging an Erika/);
  const own = edits.find((e) => String(e.body.chat_id) === String(OWNER));
  assert.deepEqual([own?.body.message_id, String(own?.body.text).startsWith(co.text)], [co.messageId, true], 'die Karte des Owners in seinem Chat');
});

test('Vier Augen: Nein oder Schweigen des Owners bekommt den Vorsatz owner_', async () => {
  const n = await count();
  for (const way of ['declined', 'expired']) {
    const s = setup();
    const p = await park(s, PARTNER, 'owner_approval');
    await s.tap(PARTNER, `hitl:${p.token}:a`);
    if (way === 'declined') await s.tap(OWNER, `hitl:${card(OWNER).token}:d`);
    else { await expire(); await s.parking.sweep(); }
    assert.equal((s.continued[0]!.value as JsonObject).outcome, `owner_${way}`);
    await admin.many('DELETE FROM agent.hitl_pending');
  }
  assert.equal(await count(), n);
});

test('Mitglied mit Info an den Owner: erst nach zugestellter Info gespeichert', async () => {
  const n = await count();
  let s = setup();
  let p = await park(s, PARTNER, 'owner_info');
  await s.tap(PARTNER, `hitl:${p.token}:a`);
  assert.equal(await count(), n + 1);
  const info = calls('sendMessage').at(-1)!;
  assert.equal(String(info.body.chat_id), String(OWNER));
  assert.match(String(info.body.text), /Lena/);
  assert.equal(info.body.reply_markup, undefined, 'die Text-Fassung der Info hat keinen Knopf');
  await admin.many('DELETE FROM agent.hitl_pending'); await admin.many('DELETE FROM agent.hitl_cards');

  s = setup({ tg: (real) => ({ sendText: (chat, ...rest) => (chat === String(OWNER) ? Promise.reject(new KernError('telegram', 'tg_403')) : real.sendText(chat, ...rest)) }) });
  p = await park(s, PARTNER, 'owner_info');
  await s.tap(PARTNER, `hitl:${p.token}:a`);
  assert.equal(await count(), n + 1);
  assert.equal((s.continued[0]!.value as JsonObject).outcome, 'card_failed');
  assert.deepEqual(s.alerts, ['finance:owner_info tg_403']);
  assert.equal((await admin.one<{ n: string }>("SELECT count(*) AS n FROM agent.hitl_cards WHERE status = 'open'"))!.n, '0', 'keine offene Info-Karte');
  assert.equal(await locked(PARTNER), null);
});

test('Stufe self: das Mitglied allein', async () => {
  const n = await count();
  const s = setup();
  const p = await park(s, PARTNER, 'self');
  await s.tap(PARTNER, `hitl:${p.token}:a`);
  assert.equal(await count(), n + 1);
  assert.ok(calls('sendMessage').every((c) => String(c.body.chat_id) === String(PARTNER)));
});

test('Test-Chat: Karte an den Owner, der echte Chat des Laufs bekommt nichts', async () => {
  const s = setup();
  const p = await park(s, 'test_kern_1', 'self');
  assert.equal(card(OWNER).token, p.token);
  await s.tap(OWNER, `hitl:${p.token}:d`);
  assert.equal((s.continued[0]!.value as JsonObject).outcome, 'declined');
});

test('Senden scheitert: nichts gespeichert, keine offene Karte, keine Sperre, der Lauf geht weiter', async () => {
  const n = await count();
  await m.tgSwitch('fail', { method: 'sendMessage', code: 500 });
  const s = setup();
  const st = await s.start(OWNER, 'owner_info');
  const o = await s.parking.parkAndSend(st.frames, st.sender);
  assert.equal(o.parked, false);
  assert.match(String(((o as { result: JsonObject }).result).message), /could not be delivered/);
  assert.deepEqual(await states(), ['running', 'running']);
  assert.equal(await locked(OWNER), null);
  assert.equal((await admin.one<{ status: string }>('SELECT status FROM agent.hitl_cards'))!.status, 'expired');
  assert.deepEqual(s.alerts, ['finance:owner_info tg_500']);
  assert.equal(s.continued.length, 0, 'weiter macht der Aufrufer');
  assert.equal(await count(), n);
});

test('Karte lässt sich nicht öffnen oder bauen: dasselbe Ergebnis, nichts gesendet', async () => {
  for (const broken of ['agent.fn_run_park', 'core.fn_hitl_texts']) {
    const wrap = (q: Queryable): Queryable => ({ ...q, fn: async (name, params) => { if (name === broken) throw new KernError('db', 'db_57014'); return q.fn(name, params); } });
    const s = setup({ db: { ...db, as: (r) => wrap(db.as(r)), tx: (r, work) => db.tx(r, (q) => work(wrap(q))) } });
    const st = await s.start(OWNER, 'owner_info');
    const o = await s.parking.parkAndSend(st.frames, st.sender);
    assert.equal(o.parked, false, broken);
    assert.deepEqual(await states(), ['running', 'running']);
    assert.equal((await admin.one<{ n: string }>("SELECT count(*) AS n FROM agent.hitl_cards"))!.n, '0');
    assert.equal(await locked(OWNER), null);
    assert.equal(calls('sendMessage').length, 0);
    await admin.many('DELETE FROM agent.runs');
  }
});

test('Bestätigung des Parkens geht verloren: der Lauf wartet nicht auf eine Karte, die niemand sieht', async () => {
  const s = setup({ db: { ...db, async tx(role, work) { await db.tx(role, work); throw new KernError('db', 'db_unreachable'); } } });
  const st = await s.start(OWNER, 'owner_info');
  const o = await s.parking.parkAndSend(st.frames, st.sender);
  assert.equal(o.parked, false);
  assert.deepEqual(await states(), ['running', 'running']);
  assert.equal(calls('sendMessage').length, 0);
});

test('Karte kam trotz Fehlermeldung an und wurde getippt: das Ja gilt, geschrieben wird einmal', async () => {
  const n = await count();
  const late = (wake: boolean) => {
    const s: Setup = setup({ tg: (real) => ({ sendText: async (chat, body, opts) => {
      await real.sendText(chat, body, opts);
      const c = card(OWNER);
      if (wake) await s.tap(OWNER, `hitl:${c.token}:a`);
      else await admin.fn('agent.fn_tap_hitl_card', { data: `hitl:${c.token}:a`, chat_id: String(OWNER), chat_type: 'private' });
      throw new KernError('telegram', 'tg_unreachable');
    } }) });
    return s;
  };
  let s = late(false);
  let st = await s.start(OWNER, 'owner_info');
  const o = await s.parking.parkAndSend(st.frames, st.sender);
  assert.ok(!o.parked && Number((o.result as JsonObject).tx_id) > 0, JSON.stringify(o));
  assert.equal(o.unlinkAlerted, undefined);
  assert.equal(await count(), n + 1);
  // Hat der Weckruf die Kette schon weitergeführt, macht dieser Aufruf nichts mehr.
  await admin.many('DELETE FROM agent.runs'); await admin.many('DELETE FROM agent.hitl_cards'); await admin.many('DELETE FROM agent.hitl_pending');
  s = late(true);
  st = await s.start(OWNER, 'owner_info');
  assert.equal((await s.parking.parkAndSend(st.frames, st.sender)).parked, true);
  assert.equal(await count(), n + 2);
  assert.equal(s.continued.length, 1);
  assert.deepEqual(s.alerts, []);
});

test('gleichzeitig getippt, geweckt und abgelaufen: genau einer macht weiter', async () => {
  const n = await count();
  const s = setup();
  const p = await park(s, OWNER, 'owner_info');
  const leaf = p.frames[1]!.run_id;
  await admin.fn('agent.fn_tap_hitl_card', { data: `hitl:${p.token}:a`, chat_id: String(OWNER), chat_type: 'private' });
  await expire();
  const all = await Promise.all([s.parking.resume(leaf), s.parking.resume(leaf, { abort: true }), s.parking.resume(leaf), s.parking.wake({ run_id: leaf }), s.parking.wake({ token: p.token }), s.parking.sweep()]);
  assert.ok(all.slice(0, 3).filter(Boolean).length <= 1);
  await until(() => s.continued.length || null, 'weitergemacht');
  assert.equal(s.continued.length, 1);
  assert.equal(await count(), n + 1);
});

test('verlorener Weckruf: der Minuten-Durchgang findet die Wahl; ein leerer Weckruf weckt niemanden', async () => {
  const s = setup();
  const p = await park(s, OWNER, 'owner_info');
  await admin.fn('agent.fn_tap_hitl_card', { data: `hitl:${p.token}:d`, chat_id: String(OWNER), chat_type: 'private' });
  await s.parking.wake({});
  assert.equal(s.continued.length, 0);
  assert.equal(await s.parking.sweep(), 1);
  assert.equal(s.continued.length, 1);
  assert.equal(await s.parking.sweep(), 0);
});

test('ein langer Lauf hält den nächsten Durchgang nicht auf', async () => {
  let finish: () => void = () => {};
  const s = setup();
  s.deps.runner = () => ({ open: async () => { throw new Error('nicht hier'); }, start: async () => { throw new Error('nicht hier'); }, continueChain: (frames) => new Promise((resolve) => { finish = () => resolve({ status: 'done', run_id: frames[0]!.run_id, output: '', steps: [] }); }) } as ReturnType<ParkingDeps['runner']>);
  s.deps.sweepWaitMs = 300;
  await park(s, OWNER, 'owner_info');
  await expire();
  const started = Date.now();
  await s.parking.sweep();
  assert.ok(Date.now() - started < 5_000);
  assert.deepEqual(await states(), ['running', 'running']);
  finish();
});

test('Abbrechen von außen gibt eine offene Karte nie frei', async () => {
  const n = await count();
  const s = setup();
  const p = await park(s, OWNER, 'owner_info');
  const o = await s.parking.resume(p.frames[1]!.run_id, { abort: true });
  assert.equal(o?.status, 'done');
  assert.equal((s.continued[0]!.value as JsonObject).outcome, 'expired');
  assert.equal(await count(), n);
});

const png = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==', 'base64');
const painter = (answer: (n: number) => { status: number; body: Buffer }): { http: HttpClient; sent: JsonObject[] } => {
  const sent: JsonObject[] = [];
  return { sent, http: { request: async (r) => { sent.push(r.json as JsonObject); const a = answer(sent.length); return { ...a, contentType: '', json: () => JSON.parse(a.body.toString('utf8')) } as HttpReply; } } };
};

test('Karte als Bild: Knöpfe am Bild, „Als Text zeigen“ schickt die Text-Fassung und entscheidet nichts; beide verlieren ihre Knöpfe', async () => {
  await admin.many("UPDATE core.config SET value = 'true' WHERE category = 'cards' AND key = 'confirm_picture'");
  const paint = painter(() => ({ status: 200, body: png }));
  const s = setup({ http: paint.http });
  const p = await park(s, OWNER, 'owner_info');
  const photo = calls('sendPhoto');
  assert.equal(photo.length, 1);
  assert.equal(calls('sendMessage').length, 0);
  assert.deepEqual(card(OWNER).choices, ['a', 'e', 'd', 't']);
  assert.deepEqual([paint.sent[0]!.template, paint.sent[0]!.theme, paint.sent[0]!.lang], ['object', 'light', 'de']);
  await s.tap(OWNER, `hitl:${p.token}:t`);
  assert.deepEqual(await states(), ['waiting', 'waiting']);
  const c = card(OWNER);
  assert.deepEqual([c.token, c.choices], [p.token, ['a', 'e', 'd']]);
  await s.tap(OWNER, `hitl:${p.token}:d`);
  const line = text('core.hitl.out_decline_book');
  const edits = await until(() => (calls('editMessageCaption').length && calls('editMessageText').length ? [...calls('editMessageCaption'), ...calls('editMessageText')] : null), 'beide markiert');
  assert.deepEqual(edits.map((e) => e.body.message_id), [photo[0]!.messageId, c.messageId]);
  for (const e of edits) assert.ok(String(e.body.caption ?? e.body.text).endsWith(`\n\n${line}`));
});

test('Bild geht nicht: Text-Fassung, nie keine Karte', async () => {
  const cases: [string, (n: number) => { status: number; body: Buffer }, () => Promise<unknown>][] = [
    ['paint_failed', () => ({ status: 500, body: Buffer.from('') }), async () => {}],
    ['too_tall', () => ({ status: 422, body: Buffer.from('{"reason":"too_tall"}') }), async () => {}],
    ['tg_500', () => ({ status: 200, body: png }), () => m.tgSwitch('fail', { method: 'sendPhoto', code: 500 })],
    ['switched_off', () => ({ status: 200, body: png }), () => admin.many("UPDATE core.config SET value = 'false' WHERE category = 'cards' AND key = 'confirm_picture'")],
  ];
  for (const [reason, answer, prepare] of cases) {
    await admin.many("UPDATE core.config SET value = 'true' WHERE category = 'cards' AND key = 'confirm_picture'");
    await prepare();
    const s = setup({ http: painter(answer).http });
    const p = await park(s, OWNER, 'owner_info');
    assert.deepEqual(s.rows.filter((r) => r.event === 'card_text_fallback').map((r) => r.fields.reason), [reason]);
    const c = card(OWNER);
    assert.deepEqual([c.token, c.choices], [p.token, ['a', 'e', 'd']], reason);
    await admin.many('DELETE FROM agent.runs'); await admin.many('DELETE FROM agent.hitl_pending');
  }
});

test('Schreibvorgang bleibt unklar: keine Aussage ans Modell; der Durchgang klärt es und meldet den wahren Stand', async () => {
  for (const saved of [true, false]) {
    const n = await count();
    let down = false;
    const gone = () => { throw new KernError('db', 'db_unreachable'); };
    const flaky: Db = { ...db,
      as: (r) => { const q = db.as(r); return { ...q, fn: async (name, params) => (down ? gone() : q.fn(name, params)) }; },
      async tx(role, work) {
        if (down) gone();
        if (role === 'host') return db.tx(role, work);
        if (saved) await db.tx(role, work);
        down = true;
        return gone();
      } };
    const s = setup({ db: flaky });
    const p = await park(s, OWNER, 'owner_info');
    await admin.fn('agent.fn_tap_hitl_card', { data: `hitl:${p.token}:a`, chat_id: String(OWNER), chat_type: 'private' });
    const o = await s.parking.resume(p.frames[1]!.run_id);
    assert.deepEqual(o, { status: 'failed', run_id: p.frames[0]!.run_id, code: 'write_unknown' });
    assert.equal(s.continued.length, 0);
    assert.deepEqual(s.alerts, ['kern resume write_unknown']);
    assert.deepEqual(await states(), ['running', 'running']);
    const sent = calls('sendMessage').length;
    await assert.rejects(s.parking.sweep());
    assert.equal(calls('sendMessage').length, sent, 'solange die Datenbank weg ist, keine Aussage');
    down = false;
    await s.parking.sweep();
    assert.deepEqual(await states(), ['failed', 'failed']);
    assert.equal(calls('sendMessage').length, sent + 1);
    assert.equal(calls('sendMessage').at(-1)!.body.text, text(saved ? 'core.run.interrupted_saved' : 'core.run.interrupted'));
    assert.equal(await count(), n + (saved ? 1 : 0));
    await s.parking.sweep();
    assert.equal(calls('sendMessage').length, sent + 1, 'nur einmal gemeldet');
    await admin.many('DELETE FROM agent.runs'); await admin.many('DELETE FROM agent.hitl_pending');
  }
});

test('Sperre und Merker fallen aus: Karte und Schreibvorgang laufen trotzdem', async () => {
  const n = await count();
  const lame: Db = { ...db, as: (r) => { const q = db.as(r); return { ...q, fn: async (name, params) => { if (/pending|hitl_note|card_message/.test(name)) { if (name !== 'agent.fn_get_hitl_card_message') throw new KernError('db', 'db_57014'); } return q.fn(name, params); } }; } };
  const s = setup({ db: lame });
  const p = await park(s, OWNER, 'owner_info');
  await s.tap(OWNER, `hitl:${p.token}:a`);
  assert.equal(await count(), n + 1);
  assert.deepEqual(s.alerts, []);
});

test('markierte Nachricht wie core.sub_mark_tapped, auch an den Längen-Grenzen', () => {
  const dir = path.join(REPO, 'packages', 'core', 'workflows');
  const wf = JSON.parse(fs.readFileSync(path.join(dir, fs.readdirSync(dir).find((f) => f.endsWith('-core.sub_mark_tapped.json'))!), 'utf8'));
  const code = wf.nodes.find((n: { name: string }) => n.name === 'Build mark').parameters.jsCode as string;
  const shipped = (kind: 'photo' | 'text', body: string, append: string, marks: Json[] = []): string => {
    const msg = { message_id: 5, chat: { id: 1 }, reply_markup: { inline_keyboard: [[{ text: 'card', callback_data: 'card' }]] }, ...(kind === 'photo' ? { caption: body, caption_entities: marks } : { text: body, entities: marks }) };
    const nodes: Record<string, unknown> = { Start: { message_json: JSON.stringify(msg), data: 'card', append, mode: '' }, 'Tap line': { r: { line: null } } };
    const $ = (name: string) => ({ first: () => ({ json: nodes[name] }), item: { json: nodes[name] } });
    return (new Function('$', '$json', code)($, {}) as { json: { html: string } }).json.html;
  };
  const words = 'Wort & <mehr> '.repeat(400);
  for (const kind of ['photo', 'text'] as const) for (const len of [10, 900, 1010, 1022, 1024, 3000, 3900, 4000]) for (const outcome of ['✅ Gebucht', '', 'x < y'.repeat(300)]) {
    for (const body of [words.slice(0, len), 'y'.repeat(len)]) {
      const got = markedHtml(kind, body, outcome);
      assert.equal(got, shipped(kind, body, outcome), `${kind} ${len}`);
      const bold = `<b>${escapeHtml(body.slice(0, 4))}</b>${escapeHtml(body.slice(4))}`;
      assert.equal(markedHtml(kind, body, outcome, bold), shipped(kind, body, outcome, [{ type: 'bold', offset: 0, length: 4 }]), `${kind} ${len} fett`);
    }
  }
});

// Zugang, der die Übernahme genau einmal stört: vor der Anweisung oder nach ihrem COMMIT.
function claimLost(when: 'before' | 'after'): { db: Db; arm(): void } {
  let armed = false;
  const lost = (): never => { armed = false; throw new KernError('db', 'db_unreachable'); };
  return { arm: () => { armed = true; }, db: { ...db, as: (role) => ({ ...db.as(role), async fn(name, params) {
    const hit = armed && name === 'agent.fn_run_claim_resume';
    if (hit && when === 'before') lost();
    const r = await db.as(role).fn(name, params);
    if (hit) lost();
    return r as never;
  } }) } };
}

test('Lauf aus dem Eingang: Die Übernahme gibt der Wurzel ihre Angaben für die Antwort zurück', async () => {
  const turn: Turn = { v: 1, mode: 'router', update_id: 7, message_id: 3, run_at: '2026-06-11 10:00', lang: 'de', smalltalk: null, has_file: false, next: null, previous: null };
  const s = setup({ db: { ...db, as: (role) => ({ ...db.as(role), async fn(name, params) {
    const r = await db.as(role).fn<JsonObject>(name, params);
    return (name === 'agent.fn_run_claim_resume' && r.ok ? { ...r, turn } : r) as never;
  } }) } });
  const { token } = await park(s, OWNER, 'owner_info');
  await s.tap(OWNER, `hitl:${token}:d`);
  assert.deepEqual(s.continued.map((c) => c.frames.map((f) => f.turn)), [[turn, undefined]]);
});

test('Bestätigung der Übernahme geht verloren: der nächste Durchgang beendet die Kette und sagt es einmal', async () => {
  const n = await count();
  const broken = claimLost('after');
  const s = setup({ db: broken.db });
  const p = await park(s, OWNER, 'owner_info');
  broken.arm();
  await s.tap(OWNER, `hitl:${p.token}:a`);
  assert.deepEqual([await states(), s.continued.length, s.alerts], [['running', 'running'], 0, ['kern resume db_unreachable']]);
  const sent = calls('sendMessage').length;
  await s.parking.sweep();
  assert.deepEqual(await states(), ['failed', 'failed']);
  assert.deepEqual(calls('sendMessage').slice(sent).map((c) => c.body.text), [text('core.run.interrupted')]);
  assert.equal(await locked(OWNER), null);
  await s.parking.sweep();
  assert.equal(calls('sendMessage').length, sent + 1);
  assert.equal(await count(), n);
});

test('Übernahme kam nie an und ein anderer Aufruf führt die Kette weiter: der Durchgang lässt sie in Ruhe', async () => {
  const broken = claimLost('before');
  const s = setup({ db: broken.db });
  let finish: () => void = () => {};
  let resumed = 0;
  s.deps.runner = () => ({ open: async () => { throw new Error('nicht hier'); }, start: async () => { throw new Error('nicht hier'); }, continueChain: (frames) => { resumed++; return new Promise((resolve) => { finish = () => resolve({ status: 'done', run_id: frames[0]!.run_id, output: '', steps: [] }); }); } } as ReturnType<ParkingDeps['runner']>);
  s.deps.sweepWaitMs = 200;
  const p = await park(s, OWNER, 'owner_info');
  broken.arm();
  await s.tap(OWNER, `hitl:${p.token}:d`);
  assert.deepEqual(await states(), ['waiting', 'waiting']);
  const sent = calls('sendMessage').length;
  // Ein zweiter Tipp oder Weckruf kommt dem Durchgang zuvor.
  void s.parking.wake({ run_id: p.frames[1]!.run_id });
  await until(() => resumed === 1, 'der Weckruf übernimmt');
  await s.parking.sweep();
  await s.parking.sweep();
  assert.deepEqual([await states(), resumed, calls('sendMessage').length], [['running', 'running'], 1, sent]);
  finish();
});

test('Karte gilt als nicht gesendet und auch die Rücknahme scheitert: ein Tipp vor dem Durchgang führt die Kette ungestört weiter', async () => {
  const broken = claimLost('before');
  const s = setup({ db: broken.db, tg: (real) => ({ sendText: async (...a) => { await real.sendText(...a); broken.arm(); throw new KernError('telegram', 'tg_unreachable'); } }) });
  let finish: () => void = () => {};
  let resumed = 0;
  s.deps.runner = () => ({ open: async () => { throw new Error('nicht hier'); }, start: async () => { throw new Error('nicht hier'); }, continueChain: (frames) => { resumed++; return new Promise((resolve) => { finish = () => resolve({ status: 'done', run_id: frames[0]!.run_id, output: '', steps: [] }); }); } } as ReturnType<ParkingDeps['runner']>);
  s.deps.sweepWaitMs = 200;
  const p = await park(s, OWNER, 'owner_info');
  assert.deepEqual([await states(), s.alerts], [['waiting', 'waiting'], ['finance:owner_info tg_unreachable']]);
  const sent = calls('sendMessage').length;
  void s.tap(OWNER, `hitl:${p.token}:d`);
  await until(() => resumed === 1, 'der Tipp führt die Kette weiter');
  await s.parking.sweep();
  await s.parking.sweep();
  assert.deepEqual([await states(), resumed, calls('sendMessage').length], [['running', 'running'], 1, sent]);
  finish();
});

test('Karte nicht gesendet und die Bestätigung der Rücknahme geht verloren: der Durchgang beendet die Kette und sagt es einmal', async () => {
  const broken = claimLost('after');
  let fails = 1;
  const s = setup({ db: broken.db, tg: (real) => ({ sendText: async (...a) => { if (fails-- > 0) { broken.arm(); throw new KernError('telegram', 'tg_500'); } return real.sendText(...a); } }) });
  await park(s, OWNER, 'owner_info');
  assert.deepEqual(await states(), ['running', 'running']);
  await s.parking.sweep();
  await s.parking.sweep();
  assert.deepEqual(await states(), ['failed', 'failed']);
  assert.deepEqual(calls('sendMessage').map((c) => c.body.text), [text('core.run.interrupted')]);
  assert.equal(await locked(OWNER), null);
});

// Der Owner trennt ein Konto; danach ist dessen Chat unbekannt.
async function unlinked(work: () => Promise<void>, person = 'kern_lena'): Promise<void> {
  const r = await admin.fn('agent.fn_unlink_member_identity', { person_id: person });
  assert.equal(r.ok, true, JSON.stringify(r));
  try { await work(); } finally { await household(admin); }
}

test('Konto zwischen Karte und Tipp getrennt: der Tipp zählt nicht', async () => {
  const n = await count();
  const s = setup();
  for (const tier of ['self', 'owner_info', 'owner_approval'] as const) {
    const p = await park(s, PARTNER, tier);
    await unlinked(async () => {
      await s.tap(PARTNER, `hitl:${p.token}:a`);
      assert.equal(calls('answerCallbackQuery').at(-1)!.body.text, text('core.toast.unresolved_sender'), tier);
      assert.deepEqual(await states(), ['waiting', 'waiting']);
      assert.equal((await admin.one<{ status: string }>('SELECT status FROM agent.hitl_cards WHERE token = $1', [p.token]))!.status, 'open');
    });
    await admin.many('DELETE FROM agent.runs'); await admin.many('DELETE FROM agent.hitl_pending');
  }
  assert.deepEqual([await count(), s.continued.length], [n, 0]);
});

test('Konto nach dem Ja getrennt: weder der offene Tipp noch das Ja des Owners schreibt; der Owner erfährt es', async () => {
  const n = await count();
  for (const tier of ['self', 'owner_info', 'owner_approval'] as const) {
    const s = setup();
    const p = await park(s, PARTNER, tier);
    let token = p.token;
    let chat = PARTNER;
    if (tier === 'owner_approval') { await s.tap(PARTNER, `hitl:${p.token}:a`); token = card(OWNER).token; chat = OWNER; }
    // Vermerkt, aber noch nicht geweckt.
    const before = calls('sendMessage').length;
    await admin.fn('agent.fn_tap_hitl_card', { data: `hitl:${token}:a`, chat_id: String(chat), chat_type: 'private' });
    await unlinked(async () => { await s.parking.wake({ token }); });
    assert.equal(await count(), n, tier);
    assert.equal((s.continued[0]!.value as JsonObject).outcome, tier === 'owner_approval' ? 'owner_expired' : 'expired');
    assert.deepEqual([s.alerts, calls('sendMessage').length], [[`finance:${tier} sender_unlinked`], before], 'keine weitere Karte und keine Info');
    await notBooked(chat);
    await admin.many('DELETE FROM agent.hitl_pending');
  }
});

test('Karte kam trotz Fehlermeldung an, getippt, dann das Konto getrennt: nichts gespeichert, und der Runner erfährt vom Alarm', async () => {
  const n = await count();
  const s: Setup = setup({ tg: (real) => ({ sendText: async (chat, body, opts) => {
    await real.sendText(chat, body, opts);
    await admin.fn('agent.fn_tap_hitl_card', { data: `hitl:${card(PARTNER).token}:a`, chat_id: String(PARTNER), chat_type: 'private' });
    await admin.fn('agent.fn_unlink_member_identity', { person_id: 'kern_lena' });
    throw new KernError('telegram', 'tg_unreachable');
  } }) });
  const st = await s.start(PARTNER, 'self');
  try {
    const o = await s.parking.parkAndSend(st.frames, st.sender);
    assert.ok(!o.parked, JSON.stringify(o));
    assert.deepEqual([(o.result as JsonObject).outcome, o.unlinkAlerted], ['expired', true]);
  } finally { await household(admin); }
  assert.deepEqual([await count(), s.alerts], [n, ['finance:self sender_unlinked']]);
});

// Die Karte verliert ihre Knöpfe, behauptet aber nicht, es sei gebucht.
async function notBooked(chat: number): Promise<void> {
  const { messageId } = card(chat);
  const edit = await until(() => calls('editMessageText').find((c) => String(c.body.chat_id) === String(chat) && c.body.message_id === messageId), 'Karte markiert');
  assert.ok(String(edit.body.text).endsWith(`\n\n${text('core.hitl.tap_expired')}`), String(edit.body.text));
  assert.equal(edit.body.reply_markup, undefined);
}

test('Konto des Owners nach seinem Ja getrennt: weder seine eigene Karte noch die Mitfreigabe noch die Karte zu einem fremden Chat schreibt', async () => {
  const n = await count();
  for (const [chat, tier, outcome] of [[OWNER, 'owner_info', 'expired'], [PARTNER, 'owner_approval', 'owner_expired'], [STRANGER, 'owner_approval', 'expired'], ['test_kern_1', 'owner_approval', 'expired']] as const) {
    const s = setup();
    let { token } = await park(s, chat, tier);
    if (chat === PARTNER) { await s.tap(PARTNER, `hitl:${token}:a`); token = card(OWNER).token; }
    await admin.fn('agent.fn_tap_hitl_card', { data: `hitl:${token}:a`, chat_id: String(OWNER), chat_type: 'private' });
    await unlinked(async () => { await s.parking.wake({ token }); }, 'kern_erika');
    assert.equal(await count(), n, `${chat} ${tier}`);
    assert.equal((s.continued[0]!.value as JsonObject).outcome, outcome);
    assert.deepEqual([s.alerts, s.continued[0]!.unlinkAlerted], [[`finance:${tier} sender_unlinked`], true], `${chat}: der Runner meldet es nicht noch einmal`);
    await notBooked(OWNER);
    await admin.many('DELETE FROM agent.hitl_pending');
  }
});

test('Chat ohne Konto (fremd oder Test): das Ja des Owners schreibt, auf jeder Stufe', async () => {
  for (const chat of [STRANGER, 'test_kern_1']) for (const tier of ['self', 'owner_info', 'owner_approval', 'owner_only'] as const) {
    const n = await count();
    const s = setup();
    const p = await park(s, chat, tier);
    await s.tap(OWNER, `hitl:${p.token}:a`);
    assert.equal(await count(), n + 1, `${chat} ${tier}`);
    assert.ok(Number((s.continued[0]!.value as JsonObject).tx_id) > 0);
    assert.deepEqual(s.alerts, []);
    await admin.many('DELETE FROM agent.hitl_pending');
  }
});

test('Schreib-Werkzeug nach dem Ja weg: Fehler ans Modell, nie ein Erfolg; ein Schritt, ein Alarm', async () => {
  const n = await count();
  const s = setup();
  const p = await park(s, OWNER, 'owner_info');
  s.deps.tools = { ...s.deps.tools, commit: async () => { throw new KernError('definition', 'tool_not_loaded'); } };
  await s.tap(OWNER, `hitl:${p.token}:a`);
  const got = s.continued[0]!;
  assert.deepEqual([got.value, got.isError], [{ ok: false, error: 'tool_failed' }, true]);
  assert.deepEqual(await admin.many("SELECT code, ref, ok FROM agent.run_steps WHERE kind = 'error'"), [{ code: 'tool_not_loaded', ref: 'toolu_leaf', ok: false }]);
  assert.deepEqual(s.alerts, ['finance:owner_info tool_not_loaded']);
  assert.equal(await count(), n);
});

test('Fristen: Karte 10 Minuten, die Sperre im Chat hält länger, nach dem Tipp noch 2 Minuten', async () => {
  const s = setup();
  const p = await park(s, OWNER, 'owner_info');
  const times = await admin.one<{ card: number; longer: boolean }>(`SELECT extract(epoch FROM c.expires_at - c.created_at)::int AS card, h.expires_at > c.expires_at + interval '5 minutes' AS longer
    FROM agent.hitl_cards c JOIN agent.hitl_pending h USING (execution_id)`);
  assert.deepEqual(times, { card: 600, longer: true });
  await s.tap(OWNER, `hitl:${p.token}:d`);
  const left = (await admin.one<{ s: number }>('SELECT extract(epoch FROM expires_at - now())::int AS s FROM agent.hitl_pending'))!.s;
  assert.ok(left > 60 && left <= 120, String(left));
});

// Was der Kern über einen Lauf speichert, ohne die fertige Karte: Dort stehen die Karten-Werte mit Absicht.
const stored = async (): Promise<string> => JSON.stringify([await admin.many("SELECT to_jsonb(r) - 'pending' || jsonb_build_object('pending', r.pending - 'summary') AS r FROM agent.runs r"), await admin.many('SELECT to_jsonb(s) AS s FROM agent.run_steps s')]);

test('Karten-Werte: in der Datenbank nur in der fertigen Karte, beim Nutzer sichtbar', async () => {
  const hint = 'Nur-Karte-Wert 4711';
  const tool = defineWriteTool({ description: 'x', action: 'the booking', fields: bookTool.fields, write: bookTool.write,
    params: (i) => withCard({ account_id: account, amount: i.amount, direction: 'inflow' }, { hint }), result: () => ({}),
    card: (p: JsonObject, _preview, extra) => ({ title: 'finance.hitl.book_transaction', card_kind: 'book', lines: [{ label: 'core.label.name', kind: 'text', value: extra.hint }, { label: 'finance.label.amount', kind: 'money', value: p.amount, currency: 'EUR' }] }) });
  const s = setup({ tool });
  const n = await count();
  const p = await park(s, OWNER, 'owner_info');
  assert.ok(card(OWNER).text.includes(hint));
  const row = await admin.one<{ params: JsonObject; summary: Json }>("SELECT pending->'params' AS params, pending->'summary' AS summary FROM agent.runs WHERE pending->>'kind' = 'write'");
  assert.ok(JSON.stringify(row!.summary).includes(hint));
  assert.equal(row!.params.amount, 12.5);
  assert.equal((await stored()).includes(hint), false);
  await s.tap(OWNER, `hitl:${p.token}:a`);
  assert.equal(await count(), n + 1);
  assert.deepEqual([(await stored()).includes(hint), JSON.stringify(s.rows).includes(hint)], [false, false]);
});

const CONTENT = 'Inhalt der Mappe 0815';
const exportTool = defineSendTool({ description: 'x', action: 'the export', fields: bookTool.fields, params: (i) => ({ scope: i.amount }),
  card: (p: JsonObject) => ({ title: 'finance.hitl.book_transaction', card_kind: 'create', lines: [{ label: 'core.label.name', kind: 'text', value: p.scope }] }),
  async send(_p, ctx) { await ctx.tg.sendDocument(ctx.chatId, { name: 'mappe.md', mime: 'text/markdown', bytes: Buffer.from(CONTENT) }); return { sent: true }; } });
const reset = async () => { await admin.many('DELETE FROM agent.runs'); await admin.many('DELETE FROM agent.hitl_cards'); await admin.many('DELETE FROM agent.hitl_pending'); };

test('Senden nach dem Ja: erst dann geht die Datei an den Fragenden; ihr Inhalt steht weder im Lauf noch in den Schritten', async () => {
  const files: string[][] = [];
  const s = setup({ tool: exportTool, tg: () => ({ sendDocument: async (chat, f) => { files.push([chat, f.name, f.bytes.toString()]); return 1; } }) });
  for (const [chat, choice, want] of [[PARTNER, 'd', 0], [PARTNER, 'a', 1], [OWNER, 'a', 1]] as const) {
    files.length = 0;
    const p = await park(s, chat, 'self');
    assert.equal((await admin.one<{ k: string }>("SELECT pending->>'kind' AS k FROM agent.runs WHERE depth = 1"))!.k, 'write', 'die Prüfregel der Datenbank kennt nur diese Art');
    assert.equal(files.length, 0);
    await s.tap(chat, `hitl:${p.token}:${choice}`);
    assert.deepEqual(files, want ? [[String(chat), 'mappe.md', CONTENT]] : []);
    if (want) assert.deepEqual(s.continued.at(-1)!.value, { ok: true, sent: true });
    await s.tap(chat, `hitl:${p.token}:a`);
    assert.equal(files.length, want, 'ein zweiter Tipp sendet nicht noch einmal');
    assert.deepEqual([(await stored()).includes(CONTENT), JSON.stringify(s.rows).includes(CONTENT)], [false, false]);
    await reset();
  }
  assert.deepEqual(s.alerts, []);
});

test('Senden scheitert nach dem Ja oder bricht ab: ein Alarm, der nächste Dienst sendet nicht noch einmal', async () => {
  let tries = 0;
  const s = setup({ tool: exportTool, tg: () => ({ sendDocument: async () => { tries++; throw new KernError('telegram', 'tg_502'); } }) });
  const p = await park(s, OWNER, 'self');
  await s.tap(OWNER, `hitl:${p.token}:a`);
  assert.deepEqual([s.continued[0]!.value, s.continued[0]!.isError, s.alerts, tries], [{ ok: false, error: 'send_failed' }, undefined, ['finance:self tg_502'], 1]);
  await s.parking.sweep();
  assert.equal(tries, 1);
  await reset();

  const stuck = setup({ tool: exportTool, tg: () => ({ sendDocument: () => { tries++; return new Promise(() => {}); } }) });
  const q = await park(stuck, OWNER, 'self');
  void stuck.tap(OWNER, `hitl:${q.token}:a`);
  await until(() => tries === 2, 'Senden begonnen');
  await admin.fn('agent.fn_run_recover', {});
  const next = setup({ tool: exportTool, tg: () => ({ sendDocument: async () => { tries++; return 1; } }) });
  assert.equal(await next.parking.sweep(), 0);
  await next.parking.wake({ token: q.token });
  assert.deepEqual([await states(), next.continued.length, tries], [['failed', 'failed'], 0, 2]);
});

// Jeder Schritt läuft in einem neuen Dienst: Was die nächste Karte wissen muss, steht in der Datenbank.
test('Anpassen, dann dieselbe Karte: mit Hinweis, mit adjust_key vorher einmal zurück ans Modell; geändert, bestätigt oder ohne Abfrage kommt sie ohne', async () => {
  const keyed = defineWriteTool({ ...bookTool, card: (p, preview) => ({ ...bookTool.card(p, preview, undefined)!, adjust_key: `lage-${String(p.amount)}` }) });
  const broken: Db = { ...db, as: (r) => { const q = db.as(r); return { ...q, fn: async (name, params) => { if (name === 'agent.fn_claim_hitl_unchanged') throw new KernError('db', 'db_57014'); return q.fn(name, params); } }; } };
  const note = text('core.hitl.note_unchanged');
  type Step = [amount: string, want: 'card' | 'hint' | 'unchanged', choice?: 'e' | 'a', db?: Db];
  const paths: [ToolDef, Step[]][] = [
    [bookTool, [['12.50', 'card', 'e'], ['12.50', 'hint', 'a'], ['12.50', 'card', 'e'], ['20', 'card', 'a']]],
    [keyed, [['12.50', 'card', 'e'], ['12.50', 'unchanged'], ['12.50', 'hint', 'e'], ['20', 'card', 'a']]],
    [bookTool, [['12.50', 'card', 'e'], ['12.50', 'card', 'a', broken]]],
  ];
  for (const [chat, tier] of [[OWNER, 'owner_info'], [PARTNER, 'owner_info'], [PARTNER, 'owner_approval']] as const) {
    for (const [i, [tool, steps]] of paths.entries()) {
      await reset();
      for (const [j, [amount, want, choice, useDb]] of steps.entries()) {
        const what = `${chat} ${tier}, Weg ${i + 1}, Schritt ${j + 1}`;
        await admin.many('DELETE FROM agent.hitl_pending');   // wie eine neue Nachricht
        const [n, sentBefore] = [await count(), calls('sendMessage').length];
        const s = setup({ tool, ...(useDb ? { db: useDb } : {}) });
        if (want === 'unchanged') {
          await assert.rejects(park(s, chat, tier, amount), (err) => err instanceof NoCard && err.value.cancelled === false && err.value.proposal === `{"amount":"${amount}"}`, what);
          assert.equal(calls('sendMessage').length, sentBefore, what);
          continue;
        }
        const p = await park(s, chat, tier, amount);
        const asked = await admin.one<{ caption: string }>('SELECT caption FROM agent.hitl_cards WHERE token = $1', [p.token]);
        assert.deepEqual([card(chat).text.includes(note), asked!.caption.startsWith(`${note} `)], [want === 'hint', want === 'hint'], what);
        await s.tap(chat, `hitl:${p.token}:${choice}`);
        if (choice === 'a' && tier === 'owner_approval') {
          assert.equal(card(OWNER).text.includes(note), false, `${what}: der Mitentscheider hat nichts angepasst`);
          await s.tap(OWNER, `hitl:${card(OWNER).token}:a`);
        }
        assert.equal(await count(), n + (choice === 'a' ? 1 : 0), what);
        assert.deepEqual(s.alerts, [], what);
      }
      const cards = await admin.many<{ stage: string; keys: number }>('SELECT stage, cardinality(summary_keys) AS keys FROM agent.hitl_cards');
      assert.ok(cards.every((c) => c.keys === (tool === keyed ? 2 : 1)), `jede Karte ist wiederzufinden: ${JSON.stringify(cards)}`);
      if (chat === PARTNER) assert.ok(cards.some((c) => c.stage === (tier === 'owner_info' ? 'info' : 'co')), 'auch die zweite Karte');
    }
  }
});

// ---- Zweite Karte im selben Aufruf ----------------------------------------------------------------------------------
// Erste Karte = der genannte Betrag, zweite = 7 Euro.
const twoCards = defineWriteTool({ ...bookTool,
  params: (i, _ctx, again): JsonObject => ({ account_id: account, amount: again ? '7' : i.amount, direction: 'inflow', description: again ? String(again.outcome) : 'erste' }),
  next: ({ outcome }) => ({ outcome }) });
const booked = async (after: number): Promise<string[]> => (await admin.many<{ d: string }>('SELECT description AS d FROM finance.transactions WHERE id > $1 ORDER BY id', [after])).map((r) => r.d);
const lastId = async (): Promise<number> => Number((await admin.one<{ n: string }>('SELECT coalesce(max(id), 0) AS n FROM finance.transactions'))!.n);

test('Zwei Karten in einem Aufruf: Jede Wahl der ersten führt zur zweiten, das Modell bekommt nur deren Ergebnis; mit Vier-Augen je Karte', async () => {
  for (const [chat, tier] of [[OWNER, 'owner_info'], [PARTNER, 'owner_approval']] as const) {
    for (const [first, second, want] of [['a', 'a', ['erste', 'approved']], ['d', 'a', ['declined']], ['e', 'a', ['adjust']], ['a', 'd', ['erste']]] as const) {
      await reset();
      const [s, n] = [setup({ tool: twoCards }), await lastId()];
      const answer = async (token: string, choice: string): Promise<void> => {
        await s.tap(chat, `hitl:${token}:${choice}`);
        if (choice === 'a' && tier === 'owner_approval') await s.tap(OWNER, `hitl:${card(OWNER).token}:a`);
      };
      const { token } = await park(s, chat, tier);
      await answer(token, first);
      assert.deepEqual([s.continued.length, card(chat).token === token], [0, false], 'die zweite Karte');
      await answer(card(chat).token, second);
      const what = `${tier} ${first} ${second}`;
      assert.deepEqual([await booked(n), s.continued.length, s.alerts], [want, 1, []], what);
      const value = s.continued[0]!.value as JsonObject;
      assert.deepEqual([value.ok, s.continued[0]!.frames.at(-1)!.pending.tool_use_id], [second === 'a', 'toolu_leaf'], what);
    }
  }
});

test('Konto nach dem Ja zur ersten Karte getrennt: keine zweite', async () => {
  const s = setup({ tool: twoCards });
  const { token } = await park(s, PARTNER, 'self');
  await admin.fn('agent.fn_tap_hitl_card', { data: `hitl:${token}:a`, chat_id: String(PARTNER), chat_type: 'private' });
  const sent = calls('sendMessage').length;
  await unlinked(async () => { await s.parking.wake({ token }); });
  assert.deepEqual([s.continued.length, calls('sendMessage').length], [1, sent]);
});

test('Absturz nach dem Speichern der ersten, bevor die zweite steht: kein zweites Schreiben, eine Meldung', async () => {
  let dead = false;
  const live = <T>(work: () => Promise<T>): Promise<T> => (dead ? new Promise(() => {}) : work());
  const dying: Db = { ...db,
    as: (r) => { const q = db.as(r); return { many: (...a) => live(() => q.many(...a)), one: (...a) => live(() => q.one(...a)), fn: (...a) => live(() => q.fn(...a)) }; },
    async tx(role, work) { const v = await live(() => db.tx(role, work)); if (role === 'finance_rw') dead = true; return v; } };
  const [s, n] = [setup({ tool: twoCards, db: dying }), await lastId()];
  const { token } = await park(s, OWNER, 'owner_info');
  await admin.fn('agent.fn_tap_hitl_card', { data: `hitl:${token}:a`, chat_id: String(OWNER), chat_type: 'private' });
  void s.parking.wake({ token });
  await until(() => dead, 'erste gespeichert');
  const next = setup({ tool: twoCards });
  const { failed, messages } = await admin.fn<{ failed: number; messages: { text: string }[] }>('agent.fn_run_recover', {});
  assert.deepEqual([failed, messages.map((x) => x.text)], [2, [text('core.run.interrupted_saved')]]);
  await next.parking.sweep();
  await next.tap(OWNER, `hitl:${token}:a`);
  assert.deepEqual([await booked(n), await states(), next.continued.length], [['erste'], ['failed', 'failed'], 0]);
});

test('Neustart bei offener zweiter Karte: der nächste Dienst schreibt sie genau einmal', async () => {
  const [s, n] = [setup({ tool: twoCards }), await lastId()];
  const { token } = await park(s, OWNER, 'owner_info');
  await s.tap(OWNER, `hitl:${token}:a`);
  const next = setup({ tool: twoCards });
  const second = card(OWNER).token;
  for (const _ of [1, 2]) await next.tap(OWNER, `hitl:${second}:a`);
  assert.deepEqual([await booked(n), next.continued.length], [['erste', 'approved'], 1]);
});
