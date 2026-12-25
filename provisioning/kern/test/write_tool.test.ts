// Werkzeuge gegen eine echte Datenbank: Probelauf, Wiederhol-Sperre, Stufen, Schreibvorgang mit Protokoll und jede Störung dabei.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { makeToolRunner } from '../src/write_tool.ts';
import { defineActionTool, defineReadTool, defineWriteTool, KernError } from '../src/types.ts';
import type { AfterContext, ApprovalTier, CancelRules, Db, Json, JsonObject, LoadedTool, PendingWrite, Queryable, Registry, Sender, ToolDef } from '../src/types.ts';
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
const book = (over: { cancel?: Rules; result?(r: JsonObject): JsonObject; after?(p: JsonObject, r: JsonObject, ctx: AfterContext): Promise<void>; fn?: 'finance.fn_book_transaction' | 'finance.fn_gibt_es_nicht' } = {}): ToolDef => defineWriteTool({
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
const registry = (...tools: LoadedTool[]): Registry => ({ agents: new Map(), crons: new Map(), problems: [], tools: new Map(tools.map((t) => [t.key, t])) });

const alerts: { where: string; code: string }[] = [];
function runner(tool: LoadedTool, useDb: Db = db) {
  const { log, rows } = collectLog();
  alerts.length = 0;
  return { rows, ...makeToolRunner({ registry: registry(tool), db: useDb, log, settlePausesMs: [5, 5, 5],
    alert: async (where, err) => { alerts.push({ where, code: err instanceof KernError ? err.code : 'fremd' }); throw new Error('auch ein kaputter Alarm hält nichts auf'); } }) };
}
async function context(chat: number | string): Promise<AfterContext> {
  const r = await admin.fn<{ run_id: string; sender: Sender }>('agent.fn_run_start', { kind: 'agent', name: 'demo', chat_id: String(chat), task: 'Frage' });
  return { runId: r.run_id, agent: 'demo', package: 'finance', chatId: String(chat), sender: r.sender, task: 'Frage', depth: 0, db, signal: new AbortController().signal,
    http: null as never, model: null as never, log: () => {}, tg: null as never };
}
const count = async (): Promise<number> => Number((await admin.one<{ n: string }>('SELECT count(*) AS n FROM finance.transactions'))!.n);
const steps = (runId: string) => admin.many<{ kind: string; ref: string; ok: boolean | null; code: string | null; name: string; content: Json }>(
  'SELECT kind, ref, ok, code, name, content FROM agent.run_steps WHERE run_id = $1 ORDER BY seq', [runId]);
async function parked(r: ReturnType<typeof runner>, tool: LoadedTool, ctx: AfterContext, id = 'toolu_1'): Promise<PendingWrite> {
  const o = await r.runTool(tool, { amount: '12.50' }, ctx, id);
  assert.equal(o.kind, 'park', JSON.stringify(o));
  return (o as { request: PendingWrite }).request;
}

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
  const o = await r.runTool(tool, { amount: '12.50' }, ctx, 'toolu_2') as { kind: string; value: JsonObject };
  assert.equal(o.kind, 'result');
  assert.match(String(o.value.message), /^The same confirmation card for the booking was already not confirmed/);
  assert.deepEqual(released, ['repeat_blocked']);
  assert.equal((await r.runTool(tool, { amount: '13' }, ctx, 'toolu_3')).kind, 'park', 'andere Werte, neue Karte');
  // Fällt die Sperre aus, kostet das höchstens eine zweite Karte.
  const deaf: Db = { ...db, as: (role) => ({ ...db.as(role), fn: async (name, params) => { if (name === 'agent.fn_get_hitl_repeat_blocked') throw new KernError('db', 'db_57014'); return db.as(role).fn(name, params); } }) };
  assert.equal((await runner(tool, deaf).runTool(tool, { amount: '12.50' }, ctx, 'toolu_4')).kind, 'park');
  await admin.many('DELETE FROM agent.hitl_pending');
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

test('nach dem Speichern: Fehler in result und after ändern den Erfolg nicht', async () => {
  const seen: Json[] = [];
  const tool = load(book({ result: () => { throw new Error('kaputt'); }, after: async (p, r) => { seen.push([p.amount ?? null, r.ok ?? null]); throw new Error('auch'); } }));
  const r = runner(tool);
  const ctx = await context(OWNER);
  const n = await count();
  assert.deepEqual(await r.commit(await parked(r, tool, ctx), ctx), { ok: true });
  assert.equal(await count(), n + 1);
  assert.deepEqual(seen, [['12.50', true]]);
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
  assert.deepEqual(calls, [{ role: 'career_rw', outcome: 'adjust', amount: '12.50' }, { role: 'career_rw', outcome: 'declined', amount: '12.50' }]);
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
