// sync_plan, show_list und send_handoff_overview: gegen die echte Datenbank und gegen die Knoten der n8n-Abläufe (fixtures/shipped/send_core.json); wie die Finanz-Agenten
// die Werkzeuge beschrieben, steht in fixtures/shipped/send_tools.json.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { after, before, beforeEach, test } from 'node:test';
import { listSenders, sendHandoffPicture } from '../../../packages/core/kern/lib/send_lists.ts';
import { textAccess } from '../src/card_text.ts';
import { toolSchema } from '../src/check_input.ts';
import { sendPictures } from '../src/pictures.ts';
import { KernError } from '../src/types.ts';
import type { CallContext, FnName, HttpClient, Json, JsonObject, TelegramOut } from '../src/types.ts';
import { runCode, shippedSend } from './cron_bench.ts';
import { CHILD, faultyDb, OWNER, PARTNER, REPO, runSql, seedRegistries } from './helpers.ts';
import { pairs, shippedPictures } from './shipped_pictures.ts';
import { builtNodes, builtWorkflow, evaluate, manifestOf, nodeOf, shippedTool, shippedValues, toolBench } from './tool_bench.ts';
import type { Items, Node, ToolBench } from './tool_bench.ts';

const LIST = 'agent.tool_show_list';
const OVERVIEW = 'agent.tool_send_handoff_overview';
const D = 'finance';
const TRIGGERS = `SELECT label, due_date::text FROM agent.monitor_triggers WHERE domain = '${D}'`;

let b: ToolBench;
before(async () => {
  b = await toolBench('core', 'finance_advisor', { shipped: 'send_core' });
  await seedRegistries(b.admin, D);
  await b.admin.many("UPDATE core.advisors SET handoff_item_fn = 'finance.fn_handoff_item' WHERE domain = $1", [D]);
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
const told = new Map<string, Promise<string>>();
function fixed(workflow: string, node: string, field: string): Promise<string> {
  const what = `${workflow}: ${node}, ${field}`;
  if (!told.has(what)) told.set(what, b.recorded(what, () => nodeOf(builtNodes('core', workflow), node).parameters.assignments!.assignments.find((a) => a.name === field)!.value));
  return told.get(what)!;
}

test('Beschreibung und Felder wie beim letzten n8n-Agenten', async () => {
  const { recorded, unasked } = shippedValues('send_tools', manifestOf(D).runtime === 'kern', await dayOf());
  for (const [agent, name, bound] of [['finance', 'show_list', { package: D }], ['finance_advisor', 'sync_plan', { domain: D }], ['finance_advisor', 'send_handoff_overview', { domain: D }]] as const) {
    assert.deepEqual(toolSchema(`tool_${name}`, b.tool(name), { use: `core:${name}`, fixed: bound }, false),
      await recorded(`${agent}: ${name}`, () => shippedTool(nodeOf(builtNodes(D, `agent.${agent}`), `tool_${name}`))));
  }
  assert.deepEqual(unasked(), []);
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
  assert.equal(def.cancel?.adjustAsks === true, !(await fixed('agent.tool_sync_plan', 'Return cancelled', 'message')).includes('do not ask: call this tool again now'));
});

test('sync_plan ohne Änderung: nur der Stempel, ohne Karte, wie am Tor des gebauten Ablaufs vorbei', async () => {
  const plan = (await publish())!.id;
  const ctx = await b.context();
  const { synced_at, ...rest } = await b.result('sync_plan', { domain: D, reminders: '[]' }, ctx);
  assert.ok(synced_at);
  assert.deepEqual(rest, { ok: true, plan_id: plan, created: [], moved: [], retired: [], skipped: [], accepted: [], unaccepted: [], changes: 0 });
  assert.deepEqual((await steps(ctx.runId)).map((s) => s.kind), ['write_started', 'write_finished']);

  const gate = await b.recorded('sync_plan: Tor „Anything to confirm?“', () => {
    const { nodes, connections } = builtWorkflow('core', 'agent.tool_sync_plan');
    const { name, parameters } = nodeOf(nodes, 'Anything to confirm?') as Node & { parameters: { conditions: { conditions: { leftValue: string; rightValue: number; operator: { operation: string } }[] } } };
    const [{ leftValue, rightValue, operator }] = parameters.conditions.conditions as [{ leftValue: string; rightValue: number; operator: { operation: string } }];
    return { changes: evaluate(leftValue, { 'Dry run': { r: { changes: 0 } } }), operation: operator.operation, than: rightValue, to: connections[name]!.main!.map((to) => to!.map((t) => t.node)) };
  });
  assert.deepEqual(gate, { changes: 0, operation: 'gt', than: 0, to: [['Build Approval Summary'], ['Sync plan (atomic)']] });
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
test('show_list, Beispiel aus docs/package-contract.md: Die Karte geht durch den Verteiler und wird zu diesem Text', async () => {
  await offer(JSON.parse(readFileSync(join(REPO, 'tests/fixtures/list_card_v1.json'), 'utf8')) as JsonObject);
  assert.equal((await b.result('show_list', probe)).sent, true);
  assert.equal(b.sent[0]!.args[0], ['<b>3 Versicherungen</b>', '', 'Beiträge umgerechnet zusammen 42,30\u00a0€ im Monat (ohne Kinder)', '',
    '<b>Versicherungen</b>', '🚗 <b>Kfz Beispiel</b> · 123,90\u00a0€ · vierteljährlich, nächster Termin 01.03.2000', '📜 <b>Rechtsschutz Beispiel</b> · ⚠️ Beitrag fehlt',
    '<blockquote expandable><b>Einzelheiten</b>', 'Kfz Beispiel: Beispiel Versicherung · gemeinsam</blockquote>',
    '<b>Kinder</b>', '🩹 <b>Unfall Kind Beispiel</b> · 5,00\u00a0€ · monatlich', '<blockquote expandable><b>Einzelheiten</b>', 'Unfall Kind Beispiel: Kind Beispiel</blockquote>',
    'Bei einem Eintrag fehlt noch etwas (⚠️). Soll ich das mit dir ergänzen?'].join('\n'));
});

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
    const want = await b.recorded(title, () => runCode(builtNodes('core', LIST), 'Render list', [{}], { 'Read list': { r: JSON.stringify(r) } })[0]!);
    assert.deepEqual(await b.result('show_list', probe), { ok: true, sent: true, count: want.count, gaps: want.gaps, note: await fixed(LIST, 'Return sent', 'note') });
    assert.deepEqual(b.sent, [{ method: 'sendText', chat: String(OWNER), args: [want.html, { html: true }] }]);
    assert.match(String(want.html), has);
    assert.ok(String(want.html).length <= 4096);
  });
}

test('show_list, leer und Sende-Fehler: Der Satz sagt, dass nichts ankam', async () => {
  await offer(listDoc([]));
  assert.deepEqual(await b.result('show_list', probe), { ok: true, sent: false, count: 0, note: await fixed(LIST, 'Return empty', 'note') });
  assert.deepEqual(b.sent, []);
  await offer(listDoc([{ key: 'a', rows: [row('Haushalt')] }]));
  assert.deepEqual(await b.result('show_list', probe, await b.context(OWNER, { tg: down })), { ok: true, sent: false, reason: 'send_failed', note: await fixed(LIST, 'Return not sent', 'note') });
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
  const want = await b.recorded('Übersicht als Text', async () => {
    const { ov, ui } = (await b.admin.one<{ ov: string; ui: string }>(nodeOf(builtNodes('core', OVERVIEW), 'Read overview').parameters.query!.replace(/^=/, ''), [JSON.stringify({ domain: D, chat_id: String(OWNER) })]))!;
    const items = { Start: { domain: D, chat_id: String(OWNER) }, 'Read overview': { ov, ui } };
    return shippedSend('core', OVERVIEW, 'Send overview', { ...items, 'Render overview': runCode(builtNodes('core', OVERVIEW), 'Render overview', [{}], items)[0]! });
  });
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

// ---- Beide als Bild -----------------------------------------------------------------------------------------------
const HANDOFF = 'core.sub_send_handoff_picture';
const dayOf = async () => String((await b.admin.one<{ d: string }>('SELECT core.fn_today()::text AS d'))!.d);
// Zugang zu einem Maler, der jedes Bild annimmt oder mit refuse ablehnt; ohne Wartezeit zwischen den Bildern.
async function painting(refuse: string | null = null, change: Partial<CallContext> = {}) {
  const painted: Json[] = [];
  const http: HttpClient = { async request(req) {
    painted.push((req.json as { data: Json }).data);
    return { status: refuse ? 422 : 200, contentType: 'image/png', body: Buffer.from('png'), json: <T>() => ({ reason: refuse }) as T };
  } };
  const ctx = await b.context(OWNER, change);
  const { tg, log } = ctx;
  return { painted, ctx: { ...ctx, pictures: (o) => sendPictures({ db: b.db, tg, http, log, painterUrl: 'http://painter.invalid' }, { ...o, gapMs: 1 }) } satisfies CallContext };
}
// Was hinausging, in der Form von shippedPictures().sent.
const out = () => b.sent.map(({ method, chat, args }) => {
  const o = args[1] as { caption?: string; buttons?: { text: string; data: string }[][] };
  return { method: method === 'sendText' ? 'sendMessage' : method, chat, text: o.caption ?? String(args[0]), buttons: pairs(o.buttons) };
});
// Leere Felder, die nur eine der beiden Fassungen mitschickt; die Vorlagen behandeln sie wie fehlende.
const tidy = (data: unknown): Json => JSON.parse(JSON.stringify(data, (_k, x: unknown) => (x === '' || x === null ? undefined : x))) as Json;
const shippedSequence = async (what: string, workflow: string, items: () => Promise<Items>) => b.recorded(`${what}, als Bild`, async () => {
  const { sent, painted, out: { effect } } = await shippedPictures('core', workflow, await items(), await dayOf());
  return { sent, painted: tidy(painted.map((p) => p.data)), effect: effect ?? '' };
});
const cards = async () => (await b.admin.one<JsonObject>(nodeOf(builtNodes('core', LIST), 'Read cards config').parameters.query!.replace(/^=/, '')))!;
const drawable = (doc: JsonObject): JsonObject => ({ ...doc, card: { title: 'Titel', stamp: { kind: 'date', value: '2035-11-28' }, ...doc.card as JsonObject } });
const goals = (n: number, more: JsonObject = {}): JsonObject => ({ key: `g${n}`, label: tpl('finance.list.group.goals'), rows: rows(n, `Ziel ${n}.`), ...more });
const kids = { key: 'k', label: tpl('core.list.group_kids'), kid: true, rows: rows(2, 'Kind', { kid: true }) };
const spending = { sum: money(2216.63), sum_note: tpl('finance.list.sum_note.spending') };

test('show_list als Bild: Bilder, Unterschriften, Ankündigung und Knöpfe wie in n8n; zu wenig oder zu viel kommt als Text', async () => {
  await b.admin.many("UPDATE core.chat_lists SET picture = 'list' WHERE list_key = 'probe'");
  try {
    for (const [title, doc, photos] of [
      ['ein Bild, Kopfzeile mit Notiz', listDoc([{ key: 'a', rows: rows(6, 'Konto', { note: 'Notiz', detail: ['Musterbank', tpl('core.list.joint')] }) }], { headline_note: 'zusammen 7.203,00 €' }), 1],
      ['Gruppen mit Summe, Kinder, Marke und Balken', listDoc([goals(3, spending), { ...kids, rows: [row('Kind', { kid: true, flag: { text: 'Betrag fehlt', tone: 'alert' }, progress: { pct: 33.3 } })] }], spending), 1],
      ['Lücken: Die Nachfrage steht unter dem letzten Bild', listDoc([goals(6), goals(4)], { picture_question: tpl('core.list.picture_gaps_other', { n: 2, title: 'Titel' }), question: 'lang' }, 2), 2],
      ['geteilte Gruppe neben einer zweiten, mit eigener Summe', listDoc([goals(10, spending), kids]), 3],
      ['eine Gruppe trägt die Summe der Karte, daneben Kinder', listDoc([goals(7), kids], spending), 2],
      ['ohne Gruppen-Namen: zwei Teile, Summe der Karte', listDoc([{ key: 'a', rows: rows(14, 'Konto') }], spending), 2],
      ['Teile mit eigener Anzahl und Hinweis auf den Rest', { ...listDoc([goals(12, { count: 14, sum: money(5) })], { more: tpl('core.list.more', { n: { kind: 'number', value: 2, digits: 0 } }) }), count: 14 }, 2],
      ['ein Eintrag', listDoc([goals(1)]), 0],
      ['mehr als vier Bilder', listDoc([1, 2, 3, 4, 5].map(() => goals(3))), 0],
      ['zu viele Einträge', { ...listDoc([goals(28)]), count: 45 }, 0],
    ] as [string, JsonObject, number][]) {
      b.sent.length = 0;
      await offer(drawable(doc));
      const r = await b.admin.fn('core.fn_list_card', { list: 'probe', package: D, chat_id: String(OWNER) });
      const want = await shippedSequence(title, LIST, async () => ({ Start: probe, 'Read list': { r: JSON.stringify(r) }, 'Read cards config': await cards() }));
      assert.equal(want.sent.filter((s) => s.method === 'sendPhoto').length, photos, title);
      const { ctx, painted } = await painting();
      const answer = await b.result('show_list', probe, ctx);
      assert.deepEqual([answer.ok, answer.sent, answer.note], [true, true, await fixed(LIST, 'Return sent', 'note')], title);
      assert.deepEqual(tidy(painted), want.painted, title);
      if (photos) assert.deepEqual(out(), want.sent, title);
      else assert.deepEqual(b.sent.map((s) => [s.method, s.args[1]]), [['sendText', { html: true }]], title);
    }
    // Kein Maler, eine Einstellung fehlt, oder Telegram lehnt das Foto ab: die Text-Liste.
    await offer(drawable(listDoc([goals(3)])));
    const noPhoto = (await b.context()).tg;
    const refused = new Proxy(noPhoto, { get: (t, k) => (k === 'sendPhoto' ? async () => { throw new KernError('telegram', 'tg_400', { status: 400 }); } : Reflect.get(t, k)) });
    for (const [title, ready] of [['Maler lehnt ab', () => painting('missing_glyph')], ['Telegram lehnt ab', () => painting(null, { tg: refused })]] as const) {
      b.sent.length = 0;
      assert.equal((await b.result('show_list', probe, (await ready()).ctx)).sent, true, title);
      assert.deepEqual(b.sent.map((s) => [s.method, s.args[1]]), [['sendText', { html: true }]], title);
    }
    b.sent.length = 0;
    assert.equal((await listSenders((await painting()).ctx).list({ ...probe, chatId: String(OWNER) })).sent, true);
    assert.deepEqual(b.sent.map((s) => s.method), ['sendText'], 'der Knopf „Als Text zeigen“ holt nie noch ein Bild');
    const rename = (from: string, to: string) => b.admin.many("UPDATE core.config SET key = $2 WHERE category = 'cards' AND key = $1", [from, to]);
    await rename('list_max_rows', 'kern_away');
    try {
      b.sent.length = 0;
      const { ctx, painted } = await painting();
      assert.equal((await b.result('show_list', probe, ctx)).sent, true);
      assert.deepEqual([painted, b.sent.map((s) => s.method)], [[], ['sendText']], 'Einstellung fehlt');
    } finally { await rename('kern_away', 'list_max_rows'); }
  } finally { await b.admin.many("UPDATE core.chat_lists SET picture = '' WHERE list_key = 'probe'"); }
});

test('Übersicht als Bild: wie in n8n, danach der Merker; für die Abfolge andere Zeile und kein Merker, ohne Bild sendet sie nichts', async () => {
  for (const [count, photos] of [[2, 1], [9, 2], [1, 0]] as const) {
    await b.admin.many('DELETE FROM agent.handoff_tasks');
    await b.admin.many('DELETE FROM core.notification_state');
    let max = 0;
    for (let i = 1; i <= count; i++) max = await agree(`Sparziel ${i}`);
    for (const via of ['advisor', 'rollout'] as const) {
      const want = await shippedSequence(`${count} Einträge für ${via}`, HANDOFF, async () => {
        const start = { domain: D, chat_id: String(OWNER), via, with_effect: String(via === 'rollout') };
        const read = (await b.admin.one<JsonObject>(nodeOf(builtNodes('core', HANDOFF), 'Read overview').parameters.query!.replace(/^=/, ''), [JSON.stringify(start)]))!;
        return { Start: start, 'Read overview': read, 'Read cards config': await cards() };
      });
      assert.equal(want.sent.filter((s) => s.method === 'sendPhoto').length, photos);
      b.sent.length = 0;
      const { ctx, painted } = await painting();
      if (via === 'advisor') {
        assert.deepEqual(await b.result('send_handoff_overview', { domain: D }, ctx), { ok: true, sent: true, open_count: count });
        assert.deepEqual(await shown(), [`${D}:household:0:handoff:${max}`]);
        await b.admin.many('DELETE FROM core.notification_state');
      } else {
        assert.equal(await sendHandoffPicture({ domain: D, chatId: String(OWNER) }, ctx), photos > 0);
        assert.deepEqual(await shown(), []);
      }
      assert.deepEqual(tidy(painted), want.painted, `${count} ${via}`);
      const effect = via === 'rollout' && want.effect ? [{ method: 'sendMessage', chat: String(OWNER), text: want.effect, buttons: [] }] : [];
      if (photos) assert.deepEqual(out(), [...want.sent, ...effect], `${count} ${via}`);
      else assert.deepEqual(b.sent.map((s) => s.method), via === 'advisor' ? ['sendText'] : []);
    }
  }
});

test('Übersicht für die Abfolge: Was die Einträge bewirken, kommt nach dem Bild als eigene Nachricht', async () => {
  for (const name of ['Rad', 'Reise']) await agree(`Sparziel ${name}`);
  const fn: FnName = 'core.fn_handoff_overview';
  const { ctx } = await painting();
  const effect = tpl('core.handoff.effect', { n: 2 });
  const db = faultyDb(b.db, (real) => ({ as: (role) => ({ ...real.as(role), fn: async (name, params) => ({ ...await real.as(role).fn<JsonObject>(name, params), ...(name === fn ? { effect } : {}) }) as never }) }));
  assert.equal(await sendHandoffPicture({ domain: D, chatId: String(OWNER) }, { ...ctx, db }), true);
  assert.deepEqual(out().map((s) => s.method), ['sendPhoto', 'sendMessage']);
  assert.equal(out()[1]!.text, (await ctx.texts({ chatId: ctx.chatId, keys: [], doc: effect })).msg([effect]));
  b.sent.length = 0;
  assert.equal((await listSenders(ctx).handoffText({ domain: D, chatId: String(OWNER) })).sent, true);
  assert.deepEqual(b.sent.map((s) => s.method), ['sendText'], 'der Knopf „Als Text zeigen“ holt nie noch ein Bild');
});
