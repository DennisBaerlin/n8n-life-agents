// Werkzeuge gegen eine echte Datenbank: Probelauf, Wiederhol-Sperre, Stufen, Schreibvorgang mit Protokoll und jede Störung dabei.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { secretsFor } from '../src/secrets.ts';
import { makeToolRunner } from '../src/write_tool.ts';
import { defineActionTool, defineReadTool, defineSendNowTool, defineSendTool, defineWriteTool, instead, KernError, withCard } from '../src/types.ts';
import type { AfterContext, ApprovalTier, CallContext, CancelRules, CardSummary, Db, Json, JsonObject, LoadedTool, PendingWrite, Queryable, Registry, Sender, TelegramOut, ToolDef } from '../src/types.ts';
import { collectLog, freshDb, household, OWNER, PARTNER, STRANGER } from './helpers.ts';

let db: Db;
let admin: Queryable;
let drop: () => Promise<void>;
let account: number;
before(async () => {
  ({ db, admin, drop } = await freshDb());
  await household(admin);
  const r = await admin.fn('finance.fn_create_account', { name: 'Testkonto Lindenbank', account_type: 'cash', currency: 'EUR' });
  account = Number(r.account_id ?? r.id);
  assert.ok(account > 0, JSON.stringify(r));
});
after(async () => { await drop(); });

type Rules = CancelRules<any, any>;
const book = (over: { cancel?: Rules; result?(r: JsonObject): JsonObject; after?(p: JsonObject, r: JsonObject, ctx: AfterContext): Promise<JsonObject | void>; fn?: 'finance.fn_book_transaction' | 'finance.fn_gibt_es_nicht' } = {}): ToolDef => defineWriteTool({
  description: 'Book', action: 'the booking', fields: { amount: { type: 'string', required: true, description: 'x' } },
  write: { fn: over.fn ?? 'finance.fn_book_transaction', role: 'finance_rw' },
  params: (i) => (i.amount === 'nein' ? { ok: false as const, error: 'not_a_number' } : { account_id: account, amount: i.amount, direction: 'inflow', description: 'Kern-Test' }),
  card: (p: JsonObject, preview) => ({ title: 'finance.hitl.book_transaction', card_kind: 'book', lines: [
    { label: 'finance.label.amount', kind: 'money', value: p.amount, currency: 'EUR' },
    { label: 'core.label.date', kind: 'date', value: p.transaction_date },
    { label: 'finance.label.leer', kind: 'text', value: '', omit_empty: true },
    { label: 'finance.label.leer', kind: 'tpl', value: 'zz.tpl', params: { a: '', b: null }, omit_empty: true },
    { label: 'finance.label.voll', kind: 'tpl', value: 'zz.tpl', params: { a: '', b: 'x' }, omit_empty: true },
    { label: 'finance.label.bleibt', kind: 'text', value: '' },
    { kind: 'raw', value: preview.dry_run === true ? 'Probelauf' : 'kein Probelauf' },
  ] }),
  result: over.result ?? ((r) => ({ tx_id: r.tx_id })), cancel: over.cancel, after: over.after,
});
const load = (def: ToolDef, tier: ApprovalTier | null = 'owner_approval', name = 'book'): LoadedTool => ({ key: `finance:${name}`, package: 'finance', name, workflow: 'x', def, tier });
const registry = (...tools: LoadedTool[]): Registry => ({ agents: new Map(), crons: new Map(), services: new Map(), problems: [], tools: new Map(tools.map((t) => [t.key, t])),
  secrets: new Map([['finance', new Set(['BANK_TOKEN', 'BANK_EMPTY'])], ['demo', new Set(['DEMO_KEY'])]]) });

const SECRETS: Record<string, string> = { BANK_TOKEN: 'test-fake-bank-token', BANK_EMPTY: '', DEMO_KEY: 'test-fake-demo-key' };
const alerts: { where: string; code: string }[] = [];
function runner(tool: LoadedTool, useDb: Db = db) {
  const { log, rows } = collectLog();
  alerts.length = 0;
  const reg = registry(tool);
  return { rows, ...makeToolRunner({ registry: reg, db: useDb, log, settlePausesMs: [5, 5, 5], secrets: secretsFor(reg, (name) => SECRETS[name]),
    alert: async (where, err) => { alerts.push({ where, code: err instanceof KernError ? err.code : 'fremd' }); throw new Error('auch ein kaputter Alarm hält nichts auf'); } }) };
}
async function context(chat: number | string, tg: Partial<TelegramOut> = {}): Promise<CallContext> {
  const r = await admin.fn<{ run_id: string; sender: Sender }>('agent.fn_run_start', { kind: 'agent', name: 'demo', chat_id: String(chat), task: 'Frage' });
  return { runId: r.run_id, agent: 'demo', package: 'finance', chatId: String(chat), sender: r.sender, task: 'Frage', depth: 0, db, signal: new AbortController().signal,
    http: null as never, model: null as never, log: () => {}, tg: tg as TelegramOut, pictures: async () => null, household: true, files: null as never, texts: null as never, renderer: null as never,
    secret: () => { throw new Error('Zugang des Agenten-Pakets'); } };
}
const count = async (): Promise<number> => Number((await admin.one<{ n: string }>('SELECT count(*) AS n FROM finance.transactions'))!.n);
const steps = (runId: string) => admin.many<{ kind: string; ref: string; ok: boolean | null; code: string | null; name: string; content: Json }>(
  'SELECT kind, ref, ok, code, name, content FROM agent.run_steps WHERE run_id = $1 ORDER BY seq', [runId]);
async function parked(r: ReturnType<typeof runner>, tool: LoadedTool, ctx: CallContext, id = 'toolu_1', amount = '12.50'): Promise<PendingWrite> {
  const o = await r.runTool(tool, { amount }, ctx, id);
  assert.equal(o.kind, 'park', JSON.stringify(o));
  return (o as { request: PendingWrite }).request;
}

// Die Datenbank antwortet auf genau eine Funktion wie vorgegeben.
const answering = (fn: string, answer: (p: JsonObject) => Json): Db => ({ ...db, as: (role) => ({ ...db.as(role),
  fn: (async (name: string, params: JsonObject) => (name === fn ? answer(params) : db.as(role).fn(name as never, params))) as Queryable['fn'] }) });

test('Buchung ohne Datum: Das Datum aus dem Probelauf steht in den Schreib-Werten und auf der Karte; gespeichert wird genau das', async () => {
  const tool = load(book());
  const r = runner(tool);
  const ctx = await context(OWNER);
  const before = await count();
  const p = await parked(r, tool, ctx);
  const today = (await admin.one<{ d: string }>('SELECT core.fn_today()::text AS d'))!.d;
  assert.equal(p.params.transaction_date, today);
  assert.equal(p.input.transaction_date, undefined, 'die Eingabe des Modells bleibt, wie sie war');
  assert.equal(p.summary.lines[1]!.value, today);
  assert.deepEqual(p.summary.lines.map((l) => l.label ?? l.value), ['finance.label.amount', 'core.label.date', 'finance.label.voll', 'finance.label.bleibt', 'Probelauf']);
  assert.ok(p.summary.lines.every((l) => !('omit_empty' in l)));
  assert.deepEqual([p.stage, p.tier, p.gate_id, p.tool_use_id], ['owner', 'owner_approval', `kern-${ctx.runId}-1`, 'toolu_1']);
  assert.equal(await count(), before, 'der Probelauf schreibt nichts');
  // Mitternacht zwischen Karte und Ja: Es gilt der Tag der Karte.
  const value = await r.commit({ ...p, params: { ...p.params, transaction_date: '2026-11-30' } }, ctx) as JsonObject;
  assert.equal(value.ok, true, 'wie Build-Return der n8n-Fassung');
  assert.equal(await count(), before + 1);
  const row = await admin.one<{ transaction_date: string; amount: string }>('SELECT transaction_date, amount FROM finance.transactions WHERE id = $1', [value.tx_id]);
  assert.equal(row!.transaction_date, '2026-11-30');
  assert.equal(Number(row!.amount), 12.5);
  const s = await steps(ctx.runId);
  assert.deepEqual(s.map((x) => [x.kind, x.ref, x.ok, x.name]), [['card', 'toolu_1', null, 'finance:book'], ['write_started', 'toolu_1', null, 'finance:book'], ['write_finished', 'toolu_1', true, 'finance:book']]);
  assert.equal((s[2]!.content as JsonObject).tx_id, value.tx_id);
  await assert.rejects(r.commit(p, ctx), 'ein Ja, ein Schreibvorgang');
  assert.equal(await count(), before + 1);
});

test('Ablehnung vor der Karte: aus params, aus der Datenbank, mit Zusatzfeldern', async () => {
  const tool = load(book());
  const r = runner(tool);
  const ctx = await context(OWNER);
  assert.deepEqual(await r.runTool(tool, { amount: 'nein' }, ctx, 'toolu_1'), { kind: 'result', value: { ok: false, error: 'not_a_number' } });
  const o = await r.runTool(tool, { amount: '-5' }, ctx, 'toolu_2') as { kind: string; value: JsonObject };
  assert.equal(o.kind, 'result');
  assert.deepEqual(Object.keys(o.value), ['ok', 'card_sent', 'error', 'code', 'candidates']);
  assert.match(String(o.value.error), /Amount must be a positive number/);
  assert.deepEqual([o.value.ok, o.value.card_sent, o.value.code, o.value.candidates], [false, false, '', []]);
  assert.deepEqual(await steps(ctx.runId), [], 'keine Karte, kein Schritt');
  assert.deepEqual(alerts, []);
});

test('Ausnahme im Probelauf: Werkzeug-Fehler und Alarm; ohne Stufe keine Karte', async () => {
  const broken = load(book({ fn: 'finance.fn_gibt_es_nicht' }));
  const r = runner(broken);
  await assert.rejects(r.runTool(broken, { amount: '1' }, await context(OWNER), 'toolu_1'), { code: 'db_42883' });
  assert.deepEqual(alerts, [{ where: 'finance:book', code: 'db_42883' }]);
  const loose = load(book(), null);
  await assert.rejects(runner(loose).runTool(loose, { amount: '1' }, await context(OWNER), 'toolu_1'), { code: 'approval_tier_missing' });
});

test('Stufen: Mitglied bei owner_only bekommt keine Karte, Unbekannte fragen den Owner; aufgeräumt wird auch ohne Karte', async () => {
  const released: string[] = [];
  const cancel: Rules = { release: (o) => { released.push(`${o.outcome}/${o.chatId}`); return null; } };
  const only = load(book({ cancel }), 'owner_only');
  const ctx = await context(PARTNER);
  const o = await runner(only).runTool(only, { amount: '1' }, ctx, 'toolu_1') as { value: JsonObject };
  assert.match(String(o.value.message), /^Only the household owner may do the booking/);
  assert.deepEqual(released, [`owner_only/${PARTNER}`]);
  assert.deepEqual(await steps(ctx.runId), []);
  for (const [chat, tier, stage] of [[PARTNER, 'owner_approval', 'member'], [PARTNER, 'owner_info', 'member_info'], [PARTNER, 'self', 'self'], [STRANGER, 'self', 'owner'], ['test_kern', 'owner_info', 'owner'], [OWNER, 'owner_only', 'owner']] as const) {
    const tool = load(book(), tier);
    assert.equal((await parked(runner(tool), tool, await context(chat))).stage, stage, `${chat} ${tier}`);
  }
});

test('dieselbe Karte kommt im selben Vorgang nicht noch einmal', async () => {
  const released: string[] = [];
  const tool = load(book({ cancel: { release: (o) => { released.push(o.outcome); return null; } } }));
  const r = runner(tool);
  const ctx = await context(OWNER);
  const p = await parked(r, tool, ctx);
  await admin.fn('agent.fn_create_hitl_pending', { chat_id: String(OWNER), execution_id: p.gate_id, ttl_minutes: 16, own_card: true });
  await admin.fn('agent.fn_set_hitl_pending_declined', { execution_id: p.gate_id, summary: p.summary as unknown as JsonObject });
  // Träfen beide Abfragen zu, gewinnt die Sperre: Sonst wäre der einmalige Freiversuch im selben Vorgang verbraucht.
  let claims = 0;
  const both = answering('agent.fn_claim_hitl_unchanged', () => { claims++; return { unchanged: true, hint: false }; });
  const o = await runner(tool, both).runTool(tool, { amount: '12.50' }, ctx, 'toolu_2') as { kind: string; value: JsonObject };
  assert.equal(o.kind, 'result');
  assert.match(String(o.value.message), /^The same confirmation card for the booking was already not confirmed/);
  assert.deepEqual(released, ['repeat_blocked']);
  assert.equal(claims, 0);
  assert.equal((await r.runTool(tool, { amount: '13' }, ctx, 'toolu_3')).kind, 'park', 'andere Werte, neue Karte');
  // Fällt die Sperre aus, kostet das höchstens eine zweite Karte.
  const deaf = answering('agent.fn_get_hitl_repeat_blocked', () => { throw new KernError('db', 'db_57014'); });
  assert.equal((await runner(tool, deaf).runTool(tool, { amount: '12.50' }, ctx, 'toolu_4')).kind, 'park');
  // Der Satz zu „Anpassen“ fällt weg, wo das Modell danach nicht fragen darf oder die Domain eine zweite Karte aufhält.
  for (const [cancel, asks] of [[undefined, true], [{ adjustAsks: true }, false], [{ handoff: () => true }, false], [{ handoff: () => false }, true]] as [Rules | undefined, boolean][]) {
    const again = load(book({ cancel }));
    const { value } = await runner(again).runTool(again, { amount: '12.50' }, ctx, 'toolu_5') as { value: JsonObject };
    assert.equal(/their change did not get through/.test(String(value.message)), asks, JSON.stringify(Object.keys(cancel ?? {})));
  }
  await admin.many('DELETE FROM agent.hitl_pending');
});

test('gleiche Karte nach „Anpassen“: einmal zurück ans Modell ohne Karte, sonst mit Hinweis; scheitert die Abfrage, kommt die Karte ohne', async () => {
  const released: string[] = [];
  const tool = load(book({ cancel: { release: (o) => { released.push(o.outcome); return null; } } }), 'owner_only');
  const cases: [string, number, () => Json][] = [
    ['unchanged', OWNER, () => ({ unchanged: true, hint: false })],
    ['unchanged', PARTNER, () => ({ unchanged: true, hint: false })],   // vor der Stufe: Sonst hieße es, nur der Owner dürfe das
    ['hint', OWNER, () => ({ unchanged: false, hint: true })],
    ['card', OWNER, () => ({ unchanged: false, hint: false })],
    ['card', OWNER, () => { throw new KernError('db', 'db_57014'); }],
  ];
  for (const [want, chat, answer] of cases) {
    released.length = 0;
    let asked: JsonObject | undefined;
    const r = runner(tool, answering('agent.fn_claim_hitl_unchanged', (p) => { asked = p; return answer(); }));
    const ctx = await context(chat);
    const o = await r.runTool(tool, { amount: '12.50' }, ctx, 'toolu_1') as { kind: string; value: JsonObject; request: PendingWrite };
    if (want === 'unchanged') {
      assert.match(String(o.value.message), /^No new card was sent: this call for the booking would save the same/);
      assert.deepEqual([o.value.ok, o.value.cancelled, o.value.outcome, o.value.proposal], [false, false, '', '{"amount":"12.50"}']);
      assert.deepEqual([released, await steps(ctx.runId)], [['unchanged'], []], 'keine Karte, kein Schritt');
      continue;
    }
    assert.equal(o.kind, 'park', want);
    assert.equal(o.request.unchanged_hint, want === 'hint' ? true : undefined);
    assert.deepEqual(asked, { chat_id: String(chat), summary: o.request.summary }, 'verglichen wird, was auch auf der Karte steht');
    assert.deepEqual([released, alerts], [[], []]);
  }
});

test('Ablehnung beim echten Schreiben wird festgehalten und gemeldet', async () => {
  const tool = load(book());
  const r = runner(tool);
  const ctx = await context(OWNER);
  const p = await parked(r, tool, ctx);
  const o = await r.commit({ ...p, params: { ...p.params, amount: '-1' } }, ctx) as JsonObject;
  assert.deepEqual(Object.keys(o), ['ok', 'reason']);
  assert.match(String(o.reason), /positive number/);
  assert.equal((await steps(ctx.runId)).at(-1)!.ok, false);
});

test('Fehler beim Schreiben: nichts gespeichert, endgültig aufgegeben, Alarm, kein zweiter Versuch', async () => {
  const tool = load(book());
  const r = runner(tool);
  const ctx = await context(OWNER);
  const p = await parked(r, tool, ctx);
  const n = await count();
  assert.deepEqual(await r.commit({ ...p, params: { ...p.params, account_id: 'kein Konto' } }, ctx), { ok: false, error: 'write_failed' });
  assert.equal(await count(), n);
  assert.deepEqual((await steps(ctx.runId)).map((s) => [s.kind, s.code]), [['card', null], ['write_started', null], ['error', 'write_void']]);
  assert.equal(alerts.length, 1);
  await assert.rejects(r.commit(p, ctx));
  assert.equal(await count(), n);
});

test('Uhr springt während des Schreibens zurück: der bestätigte Eintrag bleibt', async (t) => {
  const tool = load(book());
  const r = runner(tool);
  const ctx = await context(OWNER);
  const p = await parked(r, tool, ctx);
  const n = await count();
  let now = Date.now();
  t.mock.method(Date, 'now', () => (now -= 2000));
  assert.equal((await r.commit(p, ctx) as JsonObject).ok, true);
  assert.equal(await count(), n + 1);
});

test('Daten und ihr Vermerk gehören in eine Transaktion: Ohne Vermerk ist auch nichts gespeichert', async () => {
  const tool = load(book());
  const ctx = await context(OWNER);
  const p = await parked(runner(tool), tool, ctx);
  const n = await count();
  const noMark = (q: Queryable): Queryable => ({ ...q, fn: async (name, params) => { if (name === 'core.fn_run_write_finished') throw new KernError('db', 'db_57014'); return q.fn(name, params); } });
  const lame: Db = { ...db, tx: (role, work) => db.tx(role, (q) => work(noMark(q))) };
  assert.deepEqual(await runner(tool, lame).commit(p, ctx), { ok: false, error: 'write_failed' });
  assert.equal(await count(), n);
});

const lateBreak = (from: Db): Db => ({ ...from, async tx(role, work) {
  const value = await from.tx(role, work);
  if (role !== 'host') throw new KernError('db', 'db_unreachable');
  return value;
} });

test('Abriss nach dem COMMIT: gespeichert, und das Werkzeug sagt es auch', async () => {
  const tool = load(book());
  const ctx = await context(OWNER);
  const p = await parked(runner(tool), tool, ctx);
  const n = await count();
  const o = await runner(tool, lateBreak(db)).commit(p, ctx) as JsonObject;
  assert.ok(Number(o.tx_id) > 0);
  assert.equal(await count(), n + 1);
  assert.deepEqual(alerts, []);
});

test('Vertrauliches Werkzeug: Im Schritt stehen nur ok und code, auch bei Folge-Daten; das Modell bekommt alles, auch nach einem Abriss', async () => {
  const more: JsonObject = { account_id: account, amount: '1', direction: 'inflow' };
  const tool = load({ ...book({ after: async (_p, _r, ctx) => ({ later: (await ctx.write({ fn: 'finance.fn_book_transaction', role: 'finance_rw' }, more)).tx_id! }) }), confidential: true });
  const ctx = await context(OWNER);
  const o = await runner(tool, lateBreak(db)).commit(await parked(runner(tool), tool, ctx), ctx) as JsonObject;
  assert.ok(Number(o.tx_id) > 0 && Number(o.later) > Number(o.tx_id), JSON.stringify(o));
  const own = await context(OWNER);
  const p = await parked(runner(tool), tool, own);
  assert.match(String((await runner(tool).commit({ ...p, params: { ...p.params, amount: '-1' } }, own) as JsonObject).reason), /positive number/);
  const contents = [...await steps(ctx.runId), ...await steps(own.runId)].filter((s) => s.kind === 'write_finished').map((s) => s.content);
  assert.deepEqual(contents, [{ ok: true }, { ok: true }, { ok: false }]);
});

test('Datenbank bleibt weg: write_unknown, drei Versuche, keine Aussage', async () => {
  const tool = load(book());
  const ctx = await context(OWNER);
  const p = await parked(runner(tool), tool, ctx);
  let tries = 0;
  const gone: Db = { ...db, async tx(role) { if (role === 'host') tries++; throw new KernError('db', 'db_unreachable'); } };
  await assert.rejects(runner(tool, gone).commit(p, ctx), { kind: 'run', code: 'write_unknown' });
  assert.equal(tries, 3);
  assert.deepEqual(alerts, [], 'den Alarm gibt, wer den Lauf beendet');
});

test('Ohne Karte bleibt die Datenbank weg: write_unknown, und auch hier kein eigener Alarm', async () => {
  const action = load(defineActionTool({ description: 'x', noCard: 'Test', fields: { amount: { type: 'string', required: true, description: 'x' } }, write: { fn: 'finance.fn_book_transaction', role: 'finance_rw' },
    params: (i): JsonObject => ({ account_id: account, amount: i.amount, direction: 'inflow' }), result: () => ({}) }), null, 'note');
  const n = await count();
  const gone: Db = { ...db, tx: async () => { throw new KernError('db', 'db_unreachable'); } };
  await assert.rejects(runner(action, gone).runTool(action, { amount: '1' }, await context(OWNER), 'toolu_1'), { kind: 'run', code: 'write_unknown' });
  assert.deepEqual([alerts, await count()], [[], n], 'den Alarm gibt, wer den Lauf beendet');
});

test('nach dem Speichern: Fehler in result und after ändern den Erfolg nicht', async () => {
  const seen: Json[] = [];
  const tool = load(book({ result: () => { throw new Error('kaputt'); }, after: async (p, r) => { seen.push([p.amount ?? null, r.ok ?? null]); throw new Error('auch'); } }));
  const r = runner(tool);
  const ctx = await context(OWNER);
  const n = await count();
  assert.deepEqual(await r.commit(await parked(r, tool, ctx), ctx), { ok: true });
  assert.equal(await count(), n + 1);
  assert.deepEqual(seen, [[12.5, true]]);
  assert.equal(alerts.length, 2);
});

test('nicht bestätigt: aufräumen mit eigener fn, Fehler dabei egal, Eintrage-Modus, weggefallenes Werkzeug', async () => {
  const calls: JsonObject[] = [];
  const spy: Db = { ...db, as: (role) => ({ ...db.as(role), fn: async (name, params) => {
    if (name !== 'career.fn_aufraeumen') return db.as(role).fn(name, params);
    calls.push({ role, ...params });
    throw new KernError('db', 'db_p0001');
  } }) };
  const tool = load(book({ cancel: { handoff: (i) => i.task === '7', handoffMore: true, release: (o) => ({ call: { fn: 'career.fn_aufraeumen', role: 'career_rw' }, params: { outcome: o.outcome, amount: o.params.amount } }) } }));
  const r = runner(tool, spy);
  const ctx = await context(OWNER);
  const p = await parked(r, tool, ctx);
  const one = await r.cancelled(p, 'adjust', 'lieber 20', ctx);
  assert.match(String(one.message), /"lieber 20"\. If it says what to change/);
  assert.equal(one.proposal, '{"amount":"12.50"}');
  const two = await r.cancelled({ ...p, input: { ...p.input, task: '7' } }, 'declined', undefined, ctx);
  assert.match(String(two.message), /Nothing was saved for this entry\./);
  assert.deepEqual(calls, [{ role: 'career_rw', outcome: 'adjust', amount: 12.5 }, { role: 'career_rw', outcome: 'declined', amount: 12.5 }]);
  assert.equal(alerts.length, 2);
  assert.match(String((await r.cancelled({ ...p, tool: 'finance:weg' }, 'expired', undefined, ctx)).message), /^The confirmation card for this action expired/);
  await assert.rejects(r.commit({ ...p, tool: 'finance:weg' }, ctx), { code: 'tool_not_loaded' });
});

test('Lesen und Schreiben ohne Karte', async () => {
  const read = load(defineReadTool({ description: 'x', fields: {}, run: async () => ({ n: 1 }) }), null, 'read');
  const ctx = await context(OWNER);
  assert.deepEqual(await runner(read).runTool(read, {}, ctx, 'toolu_1'), { kind: 'result', value: { n: 1 } });
  let afterRan = 0;
  const action = load(defineActionTool({ description: 'x', noCard: 'Test', fields: { amount: { type: 'string', required: true, description: 'x' } }, write: { fn: 'finance.fn_book_transaction', role: 'finance_rw' },
    params: (i): JsonObject => ({ account_id: account, amount: i.amount, direction: 'inflow' }), result: (r) => ({ tx_id: r.tx_id }), after: async () => { afterRan++; } }), null, 'note');
  const r = runner(action);
  const n = await count();
  const o = await r.runTool(action, { amount: '3' }, ctx, 'toolu_2') as { value: JsonObject };
  assert.ok(Number(o.value.tx_id) > 0);
  assert.equal(o.value.ok, true);
  assert.equal(await count(), n + 1);
  assert.equal(afterRan, 1);
  const refused = await r.runTool(action, { amount: '0' }, ctx, 'toolu_3') as { value: JsonObject };
  assert.equal(refused.value.ok, false);
  assert.equal(afterRan, 1, 'nach einer Ablehnung läuft after nicht');
  const web = load(defineReadTool({ description: 'x', fields: {}, run: async () => { throw new KernError('http', 'http_timeout'); } }), null, 'web');
  await assert.rejects(runner(web).runTool(web, {}, ctx, 'toolu_4'), { code: 'http_timeout' });
  assert.deepEqual(alerts, [], 'eine fremde Seite ist kein Fall für den Owner');
});

// ---- Karten-Werte, Ergebnis, Ablehnung ------------------------------------------------------------------------------
const HINT = 'Nur-Karte-Wert 4711';
const inLog = (r: { rows: unknown }, needle: string): boolean => JSON.stringify(r.rows).includes(needle);
const amountField = { amount: { type: 'string', required: true, description: 'x' } } as const;
const base = { description: 'Book', action: 'the booking', fields: amountField, write: { fn: 'finance.fn_book_transaction', role: 'finance_rw' } } as const;
const values = (amount: string): JsonObject => ({ account_id: account, amount, direction: 'inflow', description: 'Kern-Test' });
const plainCard = (p: JsonObject): CardSummary => ({ title: 'finance.hitl.book_transaction', card_kind: 'book', lines: [{ label: 'finance.label.amount', kind: 'money', value: p.amount, currency: 'EUR' }] });

test('Karten-Werte: nur auf der Karte, nie in Schreib-Werten, Schritten oder Protokoll; effective ändert nur die Schreib-Werte', async () => {
  const seen: Json[] = [];
  const tool = load(defineWriteTool({ ...base,
    params: (i) => withCard(values(i.amount), { hint: HINT, transaction_date: 'alt' }),
    card: (p: JsonObject, _preview, extra) => { seen.push({ ...extra }); return { title: 'finance.hitl.book_transaction', card_kind: 'book', lines: [{ kind: 'raw', value: extra.hint }, { label: 'core.label.date', kind: 'date', value: p.transaction_date }] }; },
    result: (r) => ({ tx_id: r.tx_id }) }));
  const r = runner(tool);
  const ctx = await context(OWNER);
  const p = await parked(r, tool, ctx);
  assert.deepEqual(seen, [{ hint: HINT, transaction_date: 'alt' }]);
  assert.equal(p.summary.lines[0]!.value, HINT);
  const today = (await admin.one<{ d: string }>('SELECT core.fn_today()::text AS d'))!.d;
  assert.deepEqual([p.params.transaction_date, p.summary.lines[1]!.value], [today, today]);
  assert.deepEqual([Object.keys(p.params).includes('card'), Object.keys(p.params).includes('kind'), JSON.stringify([p.params, p.input]).includes(HINT)], [false, false, false]);
  const n = await count();
  assert.equal((await r.commit(p, ctx) as JsonObject).ok, true);
  assert.equal(await count(), n + 1);
  assert.equal(JSON.stringify(await steps(ctx.runId)).includes(HINT), false);
  assert.equal(inLog(r, HINT), false);
});

test('Karte nur bei Bedarf: ohne Karte wird sofort und einmal geschrieben, am Tor vorbei; mit Karte wie bisher', async () => {
  const released: string[] = [];
  const tool = load(defineWriteTool({ ...base, params: (i) => values(i.amount), card: (p: JsonObject) => (p.amount === 5 ? null : plainCard(p)),
    result: (r, p) => ({ tx_id: r.tx_id, day: p.transaction_date }), cancel: { release: (o) => { released.push(o.outcome); return null; } } }), 'owner_only');
  const asked: string[] = [];
  const spy: Db = { ...db, as: (role) => ({ ...db.as(role), fn: async (name, params) => { asked.push(name); return db.as(role).fn(name, params); } }) };
  const cards = async (): Promise<Json> => (await admin.one<{ n: Json }>('SELECT jsonb_build_array((SELECT count(*) FROM agent.hitl_cards), (SELECT count(*) FROM agent.hitl_pending)) AS n'))!.n;
  const [n, open] = [await count(), await cards()];
  const today = (await admin.one<{ d: string }>('SELECT core.fn_today()::text AS d'))!.d;
  // Ein Mitglied: Mit Karte dürfte das nur der Owner.
  const ctx = await context(PARTNER);
  const r = runner(tool, spy);
  const { kind, value } = await r.runTool(tool, { amount: '5' }, ctx, 'toolu_1') as { kind: string; value: JsonObject };
  assert.deepEqual([kind, value.ok, value.day], ['result', true, today], 'geschrieben werden die Werte aus dem Probelauf');
  assert.deepEqual((await steps(ctx.runId)).map((s) => [s.kind, s.ref, s.ok, s.name]), [['write_started', 'toolu_1', null, 'finance:book'], ['write_finished', 'toolu_1', true, 'finance:book']]);
  assert.deepEqual([await count(), await cards(), asked, released, alerts], [n + 1, open, ['agent.fn_run_step'], [], []]);
  assert.match(String((await r.runTool(tool, { amount: '6' }, ctx, 'toolu_2') as { value: JsonObject }).value.message), /^Only the household owner may do the booking/);
  await parked(r, tool, await context(OWNER));
  assert.equal(await count(), n + 1);
});

test('Ablehnung in params behält Code und Vorschläge', async () => {
  const no = { ok: false as const, error: 'Several entries match.', code: 'ambiguous', candidates: [{ id: 1, name: 'Tagesgeld' }], hint: 'Ask which one.' };
  const tool = load(defineWriteTool({ ...base, params: (): JsonObject | typeof no => no, card: plainCard, result: () => ({}) }));
  const ctx = await context(OWNER);
  assert.deepEqual(await runner(tool).runTool(tool, { amount: '1' }, ctx, 'toolu_1'), { kind: 'result', value: no });
  assert.deepEqual(await steps(ctx.runId), []);
});

test('rejected formt nur die Absage der fn, nie einen technischen Fehler', async () => {
  const got: JsonObject[] = [];
  const make = (rejected: (r: JsonObject) => JsonObject) => load(defineWriteTool({ ...base, params: (i) => values(i.amount), card: plainCard, result: () => ({}), rejected }));
  const tool = make((r) => { got.push(r); return { ok: true, error: 'Not booked', code: 'amount' }; });
  const r = runner(tool);
  const ctx = await context(OWNER);
  const p = await parked(r, tool, ctx);
  assert.deepEqual(await r.commit({ ...p, params: { ...p.params, amount: '-1' } }, ctx), { ok: false, error: 'Not booked', code: 'amount' }, 'ok bleibt false');
  assert.match(String(got[0]!.reason), /positive number/);
  assert.deepEqual(alerts, []);
  const p2 = await parked(r, tool, ctx, 'toolu_2');
  assert.deepEqual(await r.commit({ ...p2, params: { ...p2.params, account_id: 'kein Konto' } }, ctx), { ok: false, error: 'write_failed' });
  assert.equal(got.length, 1);
  assert.equal(alerts.length, 1);

  // Ein Fehler darin lässt die übliche Absage stehen.
  const broken = make(() => { throw new Error('kaputt'); });
  const b = runner(broken);
  const p3 = await parked(b, broken, ctx, 'toolu_3');
  const plain = await b.commit({ ...p3, params: { ...p3.params, amount: '-1' } }, ctx) as JsonObject;
  assert.deepEqual([Object.keys(plain), plain.ok, alerts.length], [['ok', 'reason'], false, 1]);

  const action = load(defineActionTool({ ...base, noCard: 'Test', params: (i) => values(i.amount), result: () => ({}), rejected: () => ({ error: 'Not noted', code: 'x1' }) }), null, 'note');
  assert.deepEqual(await runner(action).runTool(action, { amount: '-1' }, await context(OWNER), 'toolu_4'), { kind: 'result', value: { ok: false, error: 'Not noted', code: 'x1' } });
});

test('result sieht die Schreib-Werte; after ergänzt nur und schreibt Folge-Daten mit eigenem Schritt', async () => {
  const back: JsonObject[] = [];
  const tool = load(defineWriteTool({ ...base, params: (i) => values(i.amount), card: plainCard, result: (r, p) => ({ tx_id: r.tx_id, amount: p.amount }),
    async after(p, _r, ctx) {
      back.push(await ctx.write({ fn: 'finance.fn_book_transaction', role: 'finance_rw' }, { ...p, amount: '1' }));
      back.push(await ctx.write({ fn: 'finance.fn_book_transaction', role: 'finance_rw' }, { ...p, amount: '-1' }));
      return { ok: false, amount: 'anders', price_status: 'fresh' };
    } }));
  const r = runner(tool);
  const ctx = await context(OWNER);
  const n = await count();
  const value = await r.commit(await parked(r, tool, ctx), ctx) as JsonObject;
  assert.deepEqual([value.ok, value.amount, value.price_status], [true, 12.5, 'fresh']);
  assert.equal(await count(), n + 2);
  assert.deepEqual(back.map((b) => b.ok !== false), [true, false], 'eine Absage der fn ist ein Rückgabewert');
  assert.deepEqual((await steps(ctx.runId)).filter((s) => s.kind === 'write_finished').map((s) => [s.ref, s.ok, s.name]),
    [['toolu_1', true, 'finance:book'], ['toolu_1:a1', true, 'finance:book'], ['toolu_1:a2', false, 'finance:book']]);
  assert.deepEqual(alerts, []);
});

test('Fehler in after: Ergebnis bleibt, genau ein Alarm; fremde Rolle schreibt nichts', async () => {
  const cases: [string, (ctx: AfterContext, p: JsonObject) => Promise<unknown>][] = [
    ['write_failed', (ctx, p) => ctx.write({ fn: 'finance.fn_book_transaction', role: 'finance_rw' }, { ...p, account_id: 'kein Konto' })],
    ['write_role_of_other_package', (ctx) => ctx.write({ fn: 'career.fn_record_job_match', role: 'career_rw' }, {})],
    ['fremd', async () => { throw new Error('kaputt'); }],
  ];
  for (const [code, act] of cases) {
    const tool = load(defineWriteTool({ ...base, params: (i) => values(i.amount), card: plainCard, result: () => ({ saved: 1 }), async after(p, _r, ctx) { await act(ctx, p); return { more: 1 }; } }));
    const r = runner(tool);
    const ctx = await context(OWNER);
    const n = await count();
    assert.deepEqual(await r.commit(await parked(r, tool, ctx), ctx), { ok: true, saved: 1 }, code);
    assert.equal(await count(), n + 1);
    assert.deepEqual(alerts, [{ where: 'finance:book', code }]);
    assert.deepEqual((await steps(ctx.runId)).filter((s) => s.ref !== 'toolu_1').map((s) => [s.kind, s.ref]), code === 'write_failed' ? [['write_started', 'toolu_1:a1'], ['error', 'toolu_1:a1']] : []);
  }
});

test('quiet: der technische Fehler wird geworfen, ohne Alarm; eine Absage der fn bleibt ein Wert', async () => {
  const tool = load(book());
  const call = { fn: 'finance.fn_book_transaction', role: 'finance_rw' } as const;
  const r = runner(tool);
  const { runId } = await context(OWNER);
  await assert.rejects(r.write({ runId, ref: 'w1', name: 'finance.x', call, params: { ...values('1'), account_id: 'kein Konto' }, quiet: true }), { kind: 'run', code: 'write_failed' });
  assert.equal((await r.write({ runId, ref: 'w2', name: 'finance.x', call, params: values('-1'), quiet: true })).ok, false);
  await assert.rejects(r.write({ runId, ref: 'w2', name: 'finance.x', call, params: values('1'), quiet: true }), { kind: 'run', code: 'write_failed' }, 'schon der Beginn scheitert');
  assert.deepEqual(alerts, []);
  assert.deepEqual(await r.write({ runId, ref: 'w3', name: 'finance.x', call, params: { ...values('1'), account_id: 'kein Konto' } }), { ok: false, error: 'write_failed' });
  assert.equal(alerts.length, 1);
  const gone: Db = { ...db, async tx() { throw new KernError('db', 'db_unreachable'); } };
  await assert.rejects(runner(tool, gone).write({ runId, ref: 'w4', name: 'finance.x', call, params: values('1'), quiet: true }), { code: 'write_unknown' });
});

// ---- Zugangsdaten ---------------------------------------------------------------------------------------------------
test('Zugangsdaten: das Paket des Werkzeugs zählt, beim Lauf und nach dem Ja; der Wert steht nirgends im Protokoll', async () => {
  const seen: (string | undefined)[] = [];
  const use = (ctx: { secret(name: string): string | undefined }): void => { seen.push(ctx.secret('BANK_TOKEN'), ctx.secret('BANK_EMPTY')); };
  // Der Agent gehört zu einem anderen Paket als das Werkzeug.
  const agentOf = async (): Promise<CallContext> => ({ ...await context(OWNER), package: 'demo' });
  const read = load(defineReadTool({ description: 'x', fields: {}, async run(_i, ctx) { use(ctx); return { package: ctx.package }; } }), null, 'read');
  assert.deepEqual(await runner(read).runTool(read, {}, await agentOf(), 'toolu_1'), { kind: 'result', value: { package: 'demo' } });
  const tool = load(defineWriteTool({ ...base, params: (i, ctx) => { use(ctx); return values(i.amount); }, card: plainCard, result: () => ({}), async after(_p, _r, ctx) { use(ctx); } }));
  const r = runner(tool);
  const ctx = await agentOf();
  await r.commit(await parked(r, tool, ctx), ctx);
  assert.deepEqual(seen, ['test-fake-bank-token', undefined, 'test-fake-bank-token', undefined, 'test-fake-bank-token', undefined]);
  assert.deepEqual([inLog(r, 'test-fake'), JSON.stringify(await steps(ctx.runId)).includes('test-fake')], [false, false]);

  const foreign = load(defineReadTool({ description: 'x', fields: {}, run: async (_i, c) => ({ key: c.secret('DEMO_KEY') }) }), null, 'read');
  await assert.rejects(runner(foreign).runTool(foreign, {}, await agentOf(), 'toolu_1'), { kind: 'definition', code: 'secret_not_declared' });
  assert.deepEqual(alerts, [{ where: 'finance:read', code: 'secret_not_declared' }]);
});

// ---- Senden nach dem Ja ---------------------------------------------------------------------------------------------
const CONTENT = 'Inhalt der Mappe 0815';
interface Sending { fail?: () => Promise<never>; receipt?: JsonObject; cancel?: CancelRules<typeof amountField, { scope: string }> }
function sendTool(o: Sending = {}): LoadedTool {
  const def = defineSendTool({ description: 'x', action: 'the export', fields: amountField,
    params: (i) => (i.amount === 'nein' ? { ok: false as const, error: 'adults only', code: 'role' } : withCard({ scope: i.amount }, { hint: HINT })),
    card: (p, extra) => ({ title: 'estate.hitl.x', card_kind: 'create', lines: [{ kind: 'raw', value: p.scope }, { kind: 'raw', value: extra.hint }, { label: 'core.label.name', kind: 'text', value: '', omit_empty: true }] }),
    async send(_p, ctx) { await ctx.tg.sendText(ctx.chatId, CONTENT); if (o.fail) await o.fail(); return o.receipt ?? { sent: true }; },
    cancel: o.cancel });
  return load(def, 'self', 'send');
}
function chat() {
  const sent: string[] = [];
  return { sent, tg: { sendText: async (_c: string, t: string) => { sent.push(t); return [1]; } } };
}

test('Senden: Karte ohne Probelauf, nach dem Ja genau eine Nachricht; der Inhalt steht in keinem Schritt', async () => {
  const tool = sendTool();
  const out = chat();
  const probes: string[] = [];
  const spy: Db = { ...db, as: (role) => ({ ...db.as(role), one: async (sql, params) => { probes.push(sql); return db.as(role).one(sql, params); } }) };
  const r = runner(tool, spy);
  const ctx = await context(OWNER, out.tg);
  assert.deepEqual(await r.runTool(tool, { amount: 'nein' }, ctx, 'toolu_0'), { kind: 'result', value: { ok: false, error: 'adults only', code: 'role' } });
  const p = await parked(r, tool, ctx);
  assert.deepEqual([p.kind, p.params, p.tier, p.stage, p.summary.lines.map((l) => l.value)], ['write', { scope: '12.50' }, 'self', 'owner', ['12.50', HINT]]);
  assert.deepEqual([probes.filter((q) => q.includes('fn_dry_run')).length, out.sent.length], [0, 0]);
  assert.deepEqual(await r.commit(p, ctx), { ok: true, sent: true });
  assert.deepEqual(out.sent, [CONTENT]);
  const s = await steps(ctx.runId);
  assert.deepEqual(s.map((x) => [x.kind, x.ref, x.ok, x.name]), [['card', 'toolu_1', null, 'finance:send'], ['write_started', 'toolu_1', null, 'finance:send'], ['write_finished', 'toolu_1', true, 'finance:send']]);
  assert.deepEqual(s[2]!.content, { ok: true, sent: true });
  for (const needle of [CONTENT, HINT]) assert.deepEqual([JSON.stringify(s).includes(needle), inLog(r, needle)], [false, false]);
  await assert.rejects(r.commit(p, ctx));
  assert.equal(out.sent.length, 1, 'ein Ja, eine Nachricht');
  assert.deepEqual(alerts, []);
});

test('Senden scheitert: ein Alarm, keine Wiederholung, auch nicht in einem neuen Dienst', async () => {
  const tool = sendTool({ fail: async () => { throw new KernError('telegram', 'tg_502'); } });
  const out = chat();
  const r = runner(tool);
  const ctx = await context(OWNER, out.tg);
  const p = await parked(r, tool, ctx);
  assert.deepEqual(await r.commit(p, ctx), { ok: false, error: 'send_failed' });
  assert.deepEqual(alerts, [{ where: 'finance:send', code: 'tg_502' }]);
  const last = (await steps(ctx.runId)).at(-1)!;
  assert.deepEqual([last.kind, last.ok, last.content], ['write_finished', false, { ok: false, error: 'send_failed' }]);
  assert.equal((await admin.fn<{ saved: string }>('agent.fn_run_saved', { run_id: ctx.runId })).saved, 'none');
  await assert.rejects(runner(tool).commit(p, ctx));
  assert.equal(out.sent.length, 1);
});

test('Absturz mitten im Senden: Der nächste Start beendet den Lauf und sendet nicht noch einmal', async () => {
  const hanging = sendTool({ fail: () => new Promise<never>(() => {}) });
  const out = chat();
  const ctx = await context(OWNER, out.tg);
  const p = await parked(runner(hanging), hanging, ctx);
  void runner(hanging).commit(p, ctx);
  while (!out.sent.length) await new Promise((resolve) => { setTimeout(resolve, 5); });
  assert.equal((await admin.fn<{ failed: number }>('agent.fn_run_recover', { run_id: ctx.runId })).failed, 1);
  assert.equal((await admin.fn<{ saved: string }>('agent.fn_run_saved', { run_id: ctx.runId })).saved, 'unclear', 'gesendet, aber nicht vermerkt');
  await assert.rejects(runner(sendTool()).commit(p, ctx));
  assert.equal(out.sent.length, 1);
});

test('Gesendet, aber der Vermerk geht verloren: Erfolg bleibt Erfolg, gesendet wird einmal', async () => {
  // Wie oft der Vermerk scheitert, und ob er dabei doch ankam (nur die Bestätigung fehlt).
  for (const [fails, arrives, marked, alarms] of [[1, false, 1, 0], [1, true, 1, 0], [9, false, 0, 1]] as const) {
    let left: number = fails;
    const flaky: Db = { ...db, as: (role) => ({ ...db.as(role), fn: async (name, params) => {
      if (name !== 'core.fn_run_write_finished' || left-- <= 0) return db.as(role).fn(name, params);
      if (arrives) await db.as(role).fn(name, params);
      throw new KernError('db', 'db_unreachable');
    } }) };
    const tool = sendTool();
    const out = chat();
    const r = runner(tool, flaky);
    const ctx = await context(OWNER, out.tg);
    assert.deepEqual(await r.commit(await parked(r, tool, ctx), ctx), { ok: true, sent: true });
    assert.deepEqual([out.sent.length, (await steps(ctx.runId)).filter((s) => s.kind === 'write_finished').length, alerts.length], [1, marked, alarms], `${fails} ${arrives}`);
  }
});

test('Senden: eigene Absage ohne Alarm; nicht bestätigt räumt auf und sendet nichts', async () => {
  const released: string[] = [];
  const tool = sendTool({ receipt: { ok: false, error: 'nothing to send' }, cancel: { release: (o) => { released.push(o.outcome); return null; } } });
  const out = chat();
  const r = runner(tool);
  const ctx = await context(OWNER, out.tg);
  const p = await parked(r, tool, ctx);
  const no = await r.cancelled(p, 'declined', undefined, ctx);
  assert.match(String(no.message), /^The user tapped the cancel button on the confirmation card for the export\./);
  assert.deepEqual([released, out.sent], [['declined'], []]);
  assert.deepEqual(await r.commit(p, ctx), { ok: false, error: 'nothing to send' });
  assert.deepEqual([(await steps(ctx.runId)).at(-1)!.ok, alerts], [false, []]);
});

// ---- Senden ohne Karte ----------------------------------------------------------------------------------------------
test('Senden ohne Karte: Das Ergebnis geht unverändert ans Modell, ein Vermerk hat seinen eigenen Schritt, ein Wurf alarmiert', async () => {
  const mark = (ctx: AfterContext, over: JsonObject = {}) => ctx.write({ fn: 'finance.fn_book_transaction', role: 'finance_rw' }, { ...values('1'), ...over });
  const run = async (act: (ctx: AfterContext) => Promise<Json>) => {
    const tool = load(defineSendNowTool({ description: 'x', noCard: 'Test', fields: {}, run: async (_i, ctx) => { await ctx.tg.sendText(ctx.chatId, CONTENT); return act(ctx); } }), null, 'show');
    const out = chat();
    const ctx = await context(OWNER, out.tg);
    const outcome = await runner(tool).runTool(tool, {}, ctx, 'toolu_1').catch((err: KernError) => err.code);
    assert.deepEqual(out.sent, [CONTENT]);
    return { outcome, alerts: [...alerts], steps: (await steps(ctx.runId)).map((s) => [s.kind, s.ref]) };
  };
  const failed = { sent: false, reason: 'send_failed' };
  assert.deepEqual(await run(async () => failed), { outcome: { kind: 'result', value: failed }, alerts: [], steps: [] });
  assert.deepEqual(await run(async (ctx) => ({ sent: (await mark(ctx)).ok !== false })),
    { outcome: { kind: 'result', value: { sent: true } }, alerts: [], steps: [['write_started', 'toolu_1:a1'], ['write_finished', 'toolu_1:a1']] });
  assert.deepEqual(await run(async () => { throw new KernError('telegram', 'tg_502'); }), { outcome: 'tg_502', alerts: [{ where: 'finance:show', code: 'tg_502' }], steps: [] });
  assert.deepEqual(await run((ctx) => mark(ctx, { account_id: 'kein Konto' })),
    { outcome: 'write_failed', alerts: [{ where: 'finance:show', code: 'write_failed' }], steps: [['write_started', 'toolu_1:a1'], ['error', 'toolu_1:a1']] });
});

test('Rückfrage statt Karte: gesendet, das Ergebnis geht unverändert ans Modell, nichts geprüft und nichts geschrieben; ein Wurf alarmiert', async () => {
  const asked = { ok: true, booked: false, note: 'asked' };
  const tool = load(defineWriteTool({ ...base, card: plainCard, result: () => ({}), params: (i) => (i.amount === '1' ? { ...values(i.amount), kind: 'instead' } : instead(async (ctx) => {
    await ctx.tg.sendText(ctx.chatId, CONTENT);
    if (i.amount === 'kaputt') throw new KernError('telegram', 'tg_502');
    return asked;
  })) }));
  const out = chat();
  const probes: string[] = [];
  const r = runner(tool, { ...db, as: (role) => { probes.push(role); return db.as(role); } });
  const ctx = await context(OWNER, out.tg);
  assert.deepEqual(await r.runTool(tool, { amount: 'bar' }, ctx, 'toolu_1'), { kind: 'result', value: asked });
  assert.deepEqual([out.sent, probes, await steps(ctx.runId), alerts], [[CONTENT], [], [], []]);
  await assert.rejects(r.runTool(tool, { amount: 'kaputt' }, ctx, 'toolu_2'), { code: 'tg_502' });
  assert.deepEqual([await steps(ctx.runId), alerts], [[], [{ where: 'finance:book', code: 'tg_502' }]]);
  // Ein Schreib-Wert darf kind heißen.
  assert.equal((await parked(r, tool, ctx, 'toolu_3', '1')).params.kind, 'instead');
});

test('Zusätze eines Werkzeugs stehen bei jedem Ausgang ohne Ja; ein Fehler darin lässt nur sie weg', async () => {
  const more = ' Name the open payments.';
  const seen: Json[] = [];
  const extra: Rules['extra'] = (o) => { seen.push([o.outcome, o.input.amount ?? null, o.params.amount ?? null]); return { open: o.outcome }; };
  const tool = load(book({ cancel: { adjustAskMore: more, extra } }), 'owner_only');
  const [r, ctx] = [runner(tool), await context(OWNER)];
  const p = await parked(r, tool, ctx);
  const gate = async (name: string, answer: Json, chat = OWNER) =>
    (await runner(tool, answering(name, () => answer)).runTool(tool, { amount: '12.50' }, await context(chat), 'toolu_1') as { value: JsonObject }).value;
  const ways: [string, () => Promise<JsonObject>, boolean][] = [
    ...(['declined', 'expired', 'owner_declined', 'card_failed'] as const).map((o): [string, () => Promise<JsonObject>, boolean] => [o, () => r.cancelled(p, o, undefined, ctx), false]),
    ['adjust', () => r.cancelled(p, 'adjust', undefined, ctx), true],
    ['repeat_blocked', () => gate('agent.fn_get_hitl_repeat_blocked', true), false],
    ['unchanged', () => gate('agent.fn_claim_hitl_unchanged', { unchanged: true, hint: false }), true],
    ['owner_only', () => gate('agent.fn_claim_hitl_unchanged', null, PARTNER), false],
  ];
  for (const [outcome, go, asks] of ways) {
    seen.length = 0;
    const value = await go();
    assert.deepEqual([value.open, seen, String(value.message).endsWith(more)], [outcome, [[outcome, '12.50', 12.5]], asks], outcome);
  }
  const broken = load(book({ cancel: { extra: () => { throw new Error('kaputt'); } } }));
  const b = runner(broken);
  const value = await b.cancelled(await parked(b, broken, ctx, 'toolu_2'), 'declined', undefined, ctx);
  assert.match(String(value.message), /tapped the cancel button/);
  assert.equal(alerts.length, 1);
});

test('Zweite Schreib-Funktion: Probelauf, Schreiben und jeder Satz nehmen sie; eine nicht angemeldete gibt es nicht', async () => {
  const both = (alsoWrites?: ['finance.fn_create_account']) => load(defineWriteTool({ ...base, card: plainCard, result: (x) => ({ account_id: x.account_id ?? null }), alsoWrites,
    params: (i) => (i.amount === '1' ? values(i.amount) : withCard({ name: `Kern-Konto ${i.amount}`, account_type: 'cash', currency: 'EUR' }, undefined, { fn: 'finance.fn_create_account', action: 'the new account' })) }));
  const tool = both(['finance.fn_create_account']);
  const [r, ctx, n] = [runner(tool), await context(OWNER), await count()];
  const p = await parked(r, tool, ctx, 'toolu_1', '7');
  assert.deepEqual([p.fn, p.action], ['finance.fn_create_account', 'the new account']);
  assert.match(String((await r.cancelled(p, 'declined', undefined, ctx)).message), /card for the new account\./);
  const saved = await r.commit(p, ctx) as JsonObject;
  assert.equal((await admin.one<{ name: string }>('SELECT name FROM finance.accounts WHERE id = $1', [saved.account_id]))!.name, 'Kern-Konto 7');
  const usual = await parked(r, tool, ctx, 'toolu_2', '1');
  assert.deepEqual([usual.fn, usual.action, await count()], [undefined, undefined, n]);
  await assert.rejects(runner(both()).runTool(both(), { amount: '7' }, ctx, 'toolu_3'), { code: 'write_fn_not_declared' });
  // Nach einem Update kennt das Werkzeug die Funktion der wartenden Karte vielleicht nicht mehr.
  await assert.rejects(runner(both()).commit({ ...p, tool_use_id: 'toolu_4' }, ctx), { code: 'write_fn_not_declared' });
});

// Erste Karte = der genannte Betrag, zweite = 7 Euro.
const twoCards = (over: { next?: () => JsonObject; second?: () => JsonObject } = {}) => defineWriteTool({ ...base, card: plainCard, result: (x) => ({ tx_id: x.tx_id ?? null }),
  params: (i, _ctx, again) => (again ? over.second?.() ?? { ...values('7'), description: JSON.stringify(again) } : values(i.amount)),
  next: over.next ?? ((o) => ({ outcome: o.outcome, saved: o.result.ok === true, amount: o.input.amount ?? null, params: o.params.amount ?? null })) });

test('Zweite Karte: nach Ja und nach jedem Nein genau eine, mit eigener Schritt-Nummer; nie nach einer Absage der fn oder einer nicht zugestellten Karte', async () => {
  const tool = load(twoCards());
  const [r, ctx, n] = [runner(tool), await context(OWNER), await count()];
  const p = await parked(r, tool, ctx);
  const asked = (o: Awaited<ReturnType<typeof r.follow>>): PendingWrite => { assert.ok(o.kind === 'park', JSON.stringify(o)); return o.request; };
  const saved = await r.commit(p, ctx);
  const q = asked(await r.follow(p, 'approved', saved, ctx));
  assert.deepEqual([q.tool_use_id, q.ref, q.params.amount, q.gate_id !== p.gate_id], ['toolu_1', 'toolu_1:r2', 7, true]);
  assert.deepEqual(JSON.parse(String(q.params.description)), { outcome: 'approved', saved: true, amount: '12.50', params: 12.5 });
  const second = await r.commit(q, ctx);
  assert.deepEqual(await r.follow(q, 'approved', second, ctx), { kind: 'result', value: second }, 'höchstens eine Wiederholung');
  assert.equal(await count(), n + 2);
  assert.deepEqual((await steps(ctx.runId)).map((x) => [x.kind, x.ref]), ['toolu_1', 'toolu_1:r2'].flatMap((ref) => ['card', 'write_started', 'write_finished'].map((kind) => [kind, ref])));

  for (const outcome of ['declined', 'adjust', 'expired', 'owner_expired']) {
    const own = await context(OWNER);
    const first = await parked(r, tool, own);
    assert.equal(JSON.parse(String(asked(await r.follow(first, outcome, await r.cancelled(first, outcome, undefined, own), own)).params.description)).outcome, outcome);
  }
  // Ohne gestellte Karte: gesperrte Wiederholung, unveränderte Werte.
  for (const [name, answer, outcome] of [['agent.fn_get_hitl_repeat_blocked', true, 'repeat_blocked'], ['agent.fn_claim_hitl_unchanged', { unchanged: true, hint: false }, 'unchanged']] as [string, Json, string][]) {
    let first = true;
    const once = answering(name, () => { const hit = first; first = false; return hit ? answer : null; });
    const o = asked(await runner(tool, once).runTool(tool, { amount: '12.50' }, await context(OWNER), 'toolu_1'));
    assert.deepEqual([o.ref, JSON.parse(String(o.params.description)).outcome], ['toolu_1:r2', outcome]);
  }
  const own = await context(OWNER);
  const refused = await parked(r, tool, own);
  const no = await r.commit({ ...refused, params: { ...refused.params, amount: '-5' } }, own);
  assert.equal((no as JsonObject).ok, false);
  assert.deepEqual(await r.follow(refused, 'approved', no, own), { kind: 'result', value: no });
  const lost = await r.cancelled(refused, 'card_failed', undefined, own);
  assert.deepEqual(await r.follow(refused, 'card_failed', lost, own), { kind: 'result', value: lost });
  assert.deepEqual(alerts, []);
});

test('Zweite Karte scheitert vor dem Stellen: Der Ausgang der ersten bleibt, ein Alarm; eine Absage geht ans Modell', async () => {
  const boom = (): never => { throw new Error('kaputt'); };
  for (const [over, want] of [[{ next: boom }, { ok: true }], [{ second: boom }, { ok: true, error: 'tool_failed' }], [{ second: () => ({ ok: false, error: 'no_statement' }) }, { ok: false, error: 'no_statement' }]] as const) {
    const tool = load(twoCards(over));
    const [r, ctx] = [runner(tool), await context(OWNER)];
    const p = await parked(r, tool, ctx);
    const o = await r.follow(p, 'approved', { ok: true }, ctx);
    assert.deepEqual([o, alerts.length], [{ kind: 'result', value: want }, want.ok ? 1 : 0]);
  }
});
