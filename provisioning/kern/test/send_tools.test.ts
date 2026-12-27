// sync_plan, show_list und send_handoff_overview: gegen die echte Datenbank und gegen die Knoten der gebauten n8n-Abläufe.
import assert from 'node:assert/strict';
import { after, before, beforeEach, test } from 'node:test';
import { listSenders } from '../../../packages/core/kern/lib/send_lists.ts';
import { textAccess } from '../src/card_text.ts';
import { toolSchema } from '../src/check_input.ts';
import { KernError } from '../src/types.ts';
import type { FnName, Json, JsonObject, TelegramOut } from '../src/types.ts';
import { runCode, shippedSend } from './cron_bench.ts';
import { CHILD, faultyDb, OWNER, PARTNER, runSql, seedRegistries } from './helpers.ts';
import { builtNodes, builtWorkflow, evaluate, nodeOf, shippedTool, toolBench } from './tool_bench.ts';
import type { Node, ToolBench } from './tool_bench.ts';

const LIST = 'agent.tool_show_list';
const OVERVIEW = 'agent.tool_send_handoff_overview';
const D = 'finance';
const TRIGGERS = `SELECT label, due_date::text FROM agent.monitor_triggers WHERE domain = '${D}'`;

let b: ToolBench;
before(async () => {
  b = await toolBench('core', 'finance_advisor');
  await seedRegistries(b.admin, D);
  await b.admin.many("INSERT INTO core.chat_lists (list_key, package, handler_fn, ord) VALUES ('probe', 'finance', 'core.fn_kern_probe_list', 1)");
});
after(async () => { await b?.drop(); });
beforeEach(async () => {
  for (const seen of [b.alerts, b.sent, b.log]) seen.length = 0;
  for (const table of [`agent.monitor_triggers WHERE domain = '${D}'`, 'agent.advisor_plans', 'agent.handoff_tasks', 'core.notification_state']) await b.admin.many(`DELETE FROM ${table}`);
});

const down = { sendText: async () => { throw new KernError('telegram', 'tg_403', { status: 403 }); } } as unknown as TelegramOut;
const steps = (runId: string) => b.admin.many<{ kind: string; ref: string }>('SELECT kind, ref FROM agent.run_steps WHERE run_id = $1 ORDER BY seq', [runId]);
// Feste Angabe eines Antwort-Knotens.
const fixed = (workflow: string, node: string, field: string) => nodeOf(builtNodes('core', workflow), node).parameters.assignments!.assignments.find((a) => a.name === field)!.value;

test('Beschreibung und Felder wie beim gebauten Agenten', () => {
  for (const [agent, name, bound] of [['finance', 'show_list', { package: D }], ['finance_advisor', 'sync_plan', { domain: D }], ['finance_advisor', 'send_handoff_overview', { domain: D }]] as const) {
    assert.deepEqual(toolSchema(`tool_${name}`, b.tool(name), { use: `core:${name}`, fixed: bound }, false), shippedTool(nodeOf(builtNodes('finance', `agent.${agent}`), `tool_${name}`)));
  }
});

// ---- sync_plan ----------------------------------------------------------------------------------------------------
const publish = () => b.admin.one<{ id: number }>("INSERT INTO agent.advisor_plans (domain, plan_name, status, version) VALUES ($1, 'p', 'active', 1) RETURNING id", [D]);
const reminders = JSON.stringify([{ label: 'Zinsbindung prüfen', remind_on: '2035-04-01' }]);

test('sync_plan mit Änderung: Karte wie in n8n; nach einem Nein steht nichts da, nach dem Ja die Erinnerung', async () => {
  const plan = (await publish())!.id;
  const parked = await b.sameCard('sync_plan', { domain: D, reminders });
  assert.equal(parked.request.summary.repeat_key, D);
  assert.match(String(parked.request.params.reminders_checked_on), /^\d{4}-\d{2}-\d{2}$/, 'der Tag der Prüfung steht fest, bevor getippt wird');
  await b.cancelled(parked, 'declined');
  const kinds = async () => (await steps(parked.ctx.runId)).map((s) => s.kind);
  assert.deepEqual([await b.admin.many(TRIGGERS), await kinds()], [[], ['card']]);
  const { synced_at, created, ...rest } = await b.commit(parked);
  assert.ok(synced_at);
  assert.deepEqual((created as JsonObject[]).map((c) => [c.label, c.due_date]), [['Zinsbindung prüfen', '2035-04-01']]);
  assert.deepEqual(rest, { ok: true, plan_id: plan, moved: [], retired: [], skipped: [], accepted: [], unaccepted: [], changes: 1 });
  assert.deepEqual(await b.admin.many(TRIGGERS), [{ label: 'Zinsbindung prüfen', due_date: '2035-04-01' }]);
  assert.deepEqual(await kinds(), ['card', 'write_started', 'write_finished']);
  assert.equal((await b.result('sync_plan', { domain: D, reminders })).changes, 0, 'schon da: keine zweite Karte');
  // Nach „Anpassen“ mit Notiz erst fragen, wie in n8n.
  const { def } = b.tool('sync_plan');
  assert.ok(def.kind === 'write');
  assert.equal(def.cancel?.adjustAsks === true, !fixed('agent.tool_sync_plan', 'Return cancelled', 'message').includes('do not ask: call this tool again now'));
});

test('sync_plan ohne Änderung: nur der Stempel, ohne Karte, wie am Tor des gebauten Ablaufs vorbei', async () => {
  const plan = (await publish())!.id;
  const ctx = await b.context();
  const { synced_at, ...rest } = await b.result('sync_plan', { domain: D, reminders: '[]' }, ctx);
  assert.ok(synced_at);
  assert.deepEqual(rest, { ok: true, plan_id: plan, created: [], moved: [], retired: [], skipped: [], accepted: [], unaccepted: [], changes: 0 });
  assert.deepEqual((await steps(ctx.runId)).map((s) => s.kind), ['write_started', 'write_finished']);

  const { nodes, connections } = builtWorkflow('core', 'agent.tool_sync_plan');
  const gate = nodeOf(nodes, 'Anything to confirm?') as Node & { parameters: { conditions: { conditions: { leftValue: string; rightValue: number; operator: { operation: string } }[] } } };
  const [{ leftValue, rightValue, operator }] = gate.parameters.conditions.conditions as [{ leftValue: string; rightValue: number; operator: { operation: string } }];
  assert.deepEqual([evaluate(leftValue, { 'Dry run': { r: { changes: 0 } } }), operator.operation, rightValue], [0, 'gt', 0]);
  assert.deepEqual(connections[gate.name]!.main!.map((to) => to!.map((t) => t.node)), [['Build Approval Summary'], ['Sync plan (atomic)']]);
});

test('sync_plan ohne gültigen Plan, oder ohne Karte vom Partner: Ablehnung, nichts geschrieben', async () => {
  const r = await b.result('sync_plan', { domain: D, reminders });
  assert.deepEqual([r.ok, r.card_sent, r.code, r.error], [false, false, 'no_active_plan', `no published plan exists for domain ${D}`]);
  // Ohne Karte prüft keine Stufe: Nur die Datenbank hält den Partner auf.
  await publish();
  const ctx = await b.context(PARTNER);
  const no = await b.result('sync_plan', { domain: D, reminders: '[]' }, ctx);
  assert.deepEqual([no.ok, no.error, await steps(ctx.runId)], [false, 'owner_only', []]);
});

// ---- show_list ----------------------------------------------------------------------------------------------------
const money = (value: number) => ({ kind: 'money', value, currency: 'EUR' });
const tpl = (value: string, params: JsonObject = {}) => ({ kind: 'tpl', value, params });
const row = (name: string, more: JsonObject = {}): JsonObject => ({ symbol: '🔹', name, value: money(1200.5), ...more });
const listDoc = (groups: JsonObject[], more: JsonObject = {}, gaps = 0): JsonObject =>
  ({ ok: true, v: 1, count: groups.reduce((n, g) => n + (g.rows as Json[]).length, 0), gaps: { total: gaps }, card: { headline: tpl('finance.list.count.account_other', { n: 3 }), groups, ...more } });
const rows = (n: number, name: string, more: JsonObject = {}) => Array.from({ length: n }, (_, i) => row(`${name} ${i + 1}`, more));
// Die Liste, die der Verteiler der Datenbank beim nächsten Aufruf liefert.
const offer = (doc: JsonObject) => runSql(b.db, `CREATE OR REPLACE FUNCTION core.fn_kern_probe_list(p jsonb) RETURNS jsonb LANGUAGE sql AS $f$ SELECT $doc$${JSON.stringify(doc)}$doc$::jsonb $f$`);
const probe = { package: D, list: ' Probe ' };

const LONG = [{ key: 'a', rows: rows(38, 'Ein langer Name für ein Konto bei der Musterbank', { note: 'eine Notiz, die jede Zeile noch länger macht' }) }];
const LISTS: [title: string, doc: JsonObject, has: RegExp][] = [
  ['mehrere Gruppen mit Summe, Marke, Einzelheiten und Frage', listDoc([
    { key: 'a', label: tpl('finance.list.group.accounts'), sum: money(2401), sum_note: tpl('finance.list.sum_note.balance'), rows: [row('Haushalt <1>', { note: 'Notiz & mehr', detail: ['Musterbank', tpl('core.list.joint')] }), row('Reise')] },
    { key: 'b', label: tpl('core.list.group_kids'), rows: [row('Taschengeld', { value: null, flag: { text: 'Betrag fehlt' } })] }], { headline_note: 'Stand heute' }, 2),
  /<b>Haushalt &lt;1&gt;<\/b>[\s\S]*<blockquote expandable>[\s\S]*⚠️ Betrag fehlt/],
  ['ein Eintrag: Einzelheiten offen', listDoc([{ key: 'a', rows: [row('Haushalt', { detail: ['Musterbank', 'Lena Beispiel'] })] }]), /\n\nMusterbank · Lena Beispiel$/],
  ['zwei Gruppen mit je einem Eintrag: Einzelheiten zugeklappt', listDoc(['Haushalt', 'Reise'].map((name) => ({ key: name, rows: [row(name, { detail: ['Musterbank'] })] }))), /(<blockquote expandable>[\s\S]*){2}/],
  ['mehr als 40 Einträge: Der Hinweis zählt den Rest', listDoc([{ key: 'a', rows: rows(45, 'Konto') }]), /und 5 weitere/],
  ['zu lang: Zeilen fallen weg und stehen im Hinweis, die Frage bleibt', listDoc(LONG, {}, 38), /und \d+ weitere<\/i>\n\nBei 38 Einträgen/],
  ['zu lang, ohne Frage: Der Hinweis zählt trotzdem', listDoc(LONG), /und \d+ weitere<\/i>$/],
];
for (const [title, doc, has] of LISTS) {
  test(`show_list, ${title}`, async () => {
    await offer(doc);
    const r = await b.admin.fn('core.fn_list_card', { list: 'probe', package: D, chat_id: String(OWNER) });
    const want = runCode(builtNodes('core', LIST), 'Render list', [{}], { 'Read list': { r: JSON.stringify(r) } })[0]!;
    assert.deepEqual(await b.result('show_list', probe), { ok: true, sent: true, count: want.count, gaps: want.gaps, note: fixed(LIST, 'Return sent', 'note') });
    assert.deepEqual(b.sent, [{ method: 'sendText', chat: String(OWNER), args: [want.html, { html: true }] }]);
    assert.match(String(want.html), has);
    assert.ok(String(want.html).length <= 4096);
  });
}

test('show_list, leer und Sende-Fehler: Der Satz sagt, dass nichts ankam', async () => {
  await offer(listDoc([]));
  assert.deepEqual(await b.result('show_list', probe), { ok: true, sent: false, count: 0, note: fixed(LIST, 'Return empty', 'note') });
  assert.deepEqual(b.sent, []);
  await offer(listDoc([{ key: 'a', rows: [row('Haushalt')] }]));
  assert.deepEqual(await b.result('show_list', probe, await b.context(OWNER, { tg: down })), { ok: true, sent: false, reason: 'send_failed', note: fixed(LIST, 'Return not sent', 'note') });
  assert.deepEqual(b.alerts, []);
});

test('show_list, abgelehnt: Schlüssel, Rolle und Datenbank-Fehler in den Worten des gebauten Ablaufs', async () => {
  await b.sameRefusal('show_list', { package: D, list: 'nirgends' }, 'List refused');
  await b.sameRefusal('show_list', probe, 'List refused', CHILD);
  const broken = faultyDb(b.db, (real) => ({ as: (role) => ({ ...real.as(role), fn: async () => { throw new KernError('db', 'db_unreachable'); } }) }));
  await b.sameRefusal('show_list', probe, 'List refused', await b.context(OWNER, { db: broken }), { 'Read list': {} });
  assert.deepEqual([b.sent, b.alerts, b.log.map((l) => [l.event, l.fields.code])], [[], [], [['db_error', 'db_unreachable']]]);
});

// ---- send_handoff_overview ----------------------------------------------------------------------------------------
const agree = async (what: string, status = 'open') => (await b.admin.one<{ id: number }>(
  `INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, kind, text, status) VALUES ($1, $1, 'kern_erika', 'goals_triggers', 'other', $2, $3) RETURNING id`, [D, what, status]))!.id;
const shown = async () => (await b.admin.many<{ key: string }>("SELECT key FROM core.notification_state WHERE source = 'plan_rollout'")).map((n) => n.key);

test('Übersicht: Text und Knopf wie in n8n, danach der Merker', async () => {
  await agree('Sparziel „Rad“ über 1.200 €');
  const max = await agree('Dauerauftrag <Miete>');
  const ctx = await b.context();
  assert.deepEqual(await b.result('send_handoff_overview', { domain: D }, ctx), { ok: true, sent: true, open_count: 2 });
  const { ov, ui } = (await b.admin.one<{ ov: string; ui: string }>(nodeOf(builtNodes('core', OVERVIEW), 'Read overview').parameters.query!.replace(/^=/, ''), [JSON.stringify({ domain: D, chat_id: String(OWNER) })]))!;
  const items = { Start: { domain: D, chat_id: String(OWNER) }, 'Read overview': { ov, ui } };
  const want = shippedSend('core', OVERVIEW, 'Send overview', { ...items, 'Render overview': runCode(builtNodes('core', OVERVIEW), 'Render overview', [{}], items)[0]! });
  assert.deepEqual(b.sent.map((s) => [s.chat, s.args[0], (s.args[1] as { buttons: { text: string; data: string }[][] }).buttons.map((r) => r.map((x) => [x.text, x.data]))]), [[want.chat, want.text, want.buttons]]);
  assert.deepEqual(want.buttons, [[['Jetzt eintragen', `handoff:${D}:${max}`]]]);
  assert.deepEqual(await shown(), [`${D}:household:0:handoff:${max}`]);
  assert.deepEqual((await steps(ctx.runId)).map((s) => [s.kind, s.ref]), [['write_started', 'toolu_1:a1'], ['write_finished', 'toolu_1:a1']]);
});

test('Übersicht: nichts offen, erst nach dem Veröffentlichen, Sende-Fehler; nie ein Merker', async () => {
  assert.deepEqual(await b.result('send_handoff_overview', { domain: D }), { ok: true, sent: false, open_count: 0, reason: 'nothing_open' });
  await agree('Dauerauftrag', 'planned');
  assert.deepEqual(await b.result('send_handoff_overview', { domain: D }), { ok: true, sent: false, open_count: 0, reason: 'after_publishing' });
  await agree('Sparziel');
  assert.deepEqual(await b.result('send_handoff_overview', { domain: D }, PARTNER), { ok: true, sent: false, open_count: 0, reason: 'nothing_open' }, 'nur die eigenen Einträge');
  assert.deepEqual(await b.result('send_handoff_overview', { domain: D }, await b.context(OWNER, { tg: down })), { ok: true, sent: false, open_count: 1, reason: 'send_failed' });
  assert.deepEqual([b.sent, await shown(), b.alerts], [[], [], []]);
});

test('Übersicht: Scheitert nur der Merker, gilt die Liste als gesendet und eine Zeile steht im Protokoll', async () => {
  await agree('Sparziel');
  const mark: FnName = 'core.fn_handoff_overview_mark';
  await runSql(b.db, `ALTER FUNCTION ${mark}(jsonb) RENAME TO fn_kern_away`);
  try {
    assert.deepEqual(await b.result('send_handoff_overview', { domain: D }), { ok: true, sent: true, open_count: 1 });
  } finally { await runSql(b.db, 'ALTER FUNCTION core.fn_kern_away(jsonb) RENAME TO fn_handoff_overview_mark'); }
  assert.deepEqual([b.sent.length, b.alerts, b.log.filter((l) => l.event === 'tool_error').map((l) => l.fields.code)], [1, [], ['write_failed']]);
});

// Dieselben Sender hinter „Als Text zeigen“, ohne Werkzeug-Lauf.
test('Knopf-Weg: gleiche Nachrichten, kein Merker; eine Ablehnung ist kein Versand', async () => {
  const { tg, log } = await b.context();
  const senders = listSenders({ db: b.db, tg, log, ...textAccess(b.db.as('host')) });
  await agree('Sparziel');
  await offer(listDoc([{ key: 'a', rows: [row('Haushalt')] }]));
  await b.result('show_list', probe);
  await b.result('send_handoff_overview', { domain: D });
  await b.admin.many('DELETE FROM core.notification_state');
  const [list, overview] = b.sent.splice(0);
  assert.equal((await senders.list({ ...probe, chatId: String(OWNER) })).sent, true);
  assert.equal((await senders.handoffText({ domain: D, chatId: String(OWNER) })).sent, true);
  assert.deepEqual([b.sent, await shown()], [[list, overview], []]);
  const refused = await senders.list({ package: D, list: 'nirgends', chatId: String(OWNER) });
  assert.deepEqual([refused.ok, refused.sent], [false, false]);
});
