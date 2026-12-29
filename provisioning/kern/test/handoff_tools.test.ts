// Werkzeuge für vereinbarte Plan-Einträge, „Eintrag prüfen“, Wünsche und Kontohinweise. Karten, Absagen und Antworten sind mit dem
// n8n-Ablauf verglichen: bei core fixtures/shipped/handoff_core.json, bei den Finanzen handoff_tools.json.
// Beschreibung und Felder der zwei Finanz-Werkzeuge vergleicht finance_lib.test.ts.
import assert from 'node:assert/strict';
import { after, before, test } from 'node:test';
import { toolSchema } from '../src/check_input.ts';
import type { CallContext, CardSummary, JsonObject } from '../src/types.ts';
import { OWNER, PARTNER, seedRegistries } from './helpers.ts';
import { builtNodes, nodeOf, renderCard, shippedTool, toolBench } from './tool_bench.ts';
import type { ToolBench } from './tool_bench.ts';

const bench = {} as Record<'finance' | 'core', ToolBench>;
const HINTS = ['account_coverage:12', 'statement_stale:14'];
before(async () => {
  bench.finance = await toolBench('finance', 'finance', { shipped: 'handoff_tools' });
  await bench.finance.admin.many("INSERT INTO finance.accounts (name, account_type) VALUES ('Musterkonto', 'cash')");
  bench.core = await toolBench('core', 'finance_advisor', { shipped: 'handoff_core' });
  const { admin } = bench.core;
  await seedRegistries(admin, 'finance');
  await admin.many(`CREATE FUNCTION core.fn_t_hints(text) RETURNS jsonb LANGUAGE sql AS $f$ SELECT '${JSON.stringify(HINTS.map((key) => ({ key })))}'::jsonb $f$`);
  await admin.many("UPDATE core.advisors SET hints_fn = 'core.fn_t_hints', handoff_check_fn = 'finance.fn_handoff_precheck' WHERE domain = 'finance'");
  await admin.many("INSERT INTO agent.advisor_plans (domain, plan_name, status, version, interview_state, plan_md) VALUES ('finance', 'Plan', 'active', 3, '{}', 'p')");
});
after(async () => { for (const b of Object.values(bench)) await b.drop(); });

type Status = 'working' | 'done';
// done = Altbestand, der gerade beim Berater zur Prüfung liegt.
async function newEntry({ admin }: ToolBench, status: Status): Promise<string> {
  const { id } = (await admin.one<{ id: string }>(`INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, kind, text, status, claimed_at, closed_at)
    VALUES ('finance', 'finance', 'kern_erika', 'goals_triggers', 'other', 'Rücklage 50 € im Monat', $1, now(), CASE WHEN $1 = 'done' THEN now() END) RETURNING id::text`, [status]))!;
  if (status === 'done') await admin.many("INSERT INTO core.notification_state (source, key, state, last_fired_at) VALUES ('plan_rollout', 'finance:household:checked:' || $1, 'fired', now())", [id]);
  return id;
}
const stateOf = async ({ admin }: ToolBench, sql: string, entry: string): Promise<JsonObject> => (await admin.one<{ r: JsonObject }>(sql, [entry]))!.r;
const writesOf = async ({ admin }: ToolBench, ctx: CallContext): Promise<string[]> =>
  (await admin.many<{ kind: string }>("SELECT kind FROM agent.run_steps WHERE run_id = $1 AND kind LIKE 'write%' ORDER BY seq", [ctx.runId])).map((s) => s.kind);
const WRITTEN = ['write_started', 'write_finished'];

// id = was die Antwort des Werkzeugs nennt; $1 = der Eintrag.
const ENTRY = "SELECT jsonb_build_object('id', id, 'status', status, 'code', blocked_code, 'closed', close_reason, 'refs', jsonb_array_length(entered_refs)) AS r FROM agent.handoff_tasks WHERE id = $1::int";
const FOLLOW = `SELECT jsonb_build_object('id', f.id, 'kept', core.fn_plan_rollout_latch('finance:household:check_done:' || h.id), 'status', f.status, 'code', f.blocked_code, 'text', f.text, 'why', f.why) AS r
  FROM agent.handoff_tasks h LEFT JOIN agent.handoff_tasks f ON f.follows_task_id = h.id WHERE h.id = $1::int`;
const WISH = "SELECT jsonb_build_object('id', max(id), 'wishes', jsonb_agg(person_id || ': ' || wish_text)) AS r FROM agent.advisor_plan_wishes WHERE $1 <> ''";

const OPEN = { status: 'open', code: null, closed: null, refs: null };
const NO_FOLLOW = { status: null, code: null, text: null, why: null };
interface Case {
  title: string; pkg: 'finance' | 'core'; tool: string; input: JsonObject; who?: number; entry?: Status; state: string;
  // Knoten der Karte, wenn der Ablauf mehrere hat.
  node?: string;
  // Stand nach jedem Ausgang ohne Ja, der Reihe nach; danach kommt das Ja.
  no: [outcome: string, state: JsonObject][];
  result: JsonObject; saved: JsonObject;
}
const CORRECTION: Omit<Case, 'title' | 'input' | 'result' | 'saved'> = { pkg: 'core', tool: 'record_handoff_correction', entry: 'done', state: FOLLOW,
  no: [['expired', { ...NO_FOLLOW, kept: 'free' }], ['declined', { ...NO_FOLLOW, kept: 'done' }]] };
const CASES: Case[] = [
  { title: 'abhaken, die Sache steht schon im System', pkg: 'finance', tool: 'cancel_handoff_task', input: { reason: ' Done_Elsewhere ', ref_type: 'account', ref_name: 'Musterkonto' }, state: ENTRY,
    no: [['declined', OPEN]], result: { status: 'done' }, saved: { status: 'done', code: null, closed: 'done_elsewhere', refs: 1 } },
  { title: 'streichen', pkg: 'finance', tool: 'cancel_handoff_task', input: { reason: 'dropped' }, state: ENTRY, node: 'Build Approval Summary dropped',
    no: [['declined', OPEN]], result: { status: 'cancelled' }, saved: { status: 'cancelled', code: null, closed: 'dropped', refs: null } },
  { title: 'zurückstellen', pkg: 'finance', tool: 'defer_handoff_task', input: { blocked_code: 'pay_until_amount' }, state: ENTRY,
    no: [['declined', OPEN]], result: { status: 'deferred', blocked_code: 'pay_until_amount' }, saved: { status: 'deferred', code: 'pay_until_amount', closed: null, refs: null } },
  { ...CORRECTION, title: 'Korrektur, nur Pflichtfelder', input: { kind: 'other', text: 'Rücklage 60 € im Monat' },
    result: { status: 'open', blocked_code: '' }, saved: { kept: 'done', status: 'open', code: null, text: 'Rücklage 60 € im Monat', why: null } },
  { ...CORRECTION, title: 'Korrektur, die sich noch nicht eintragen lässt', input: { kind: 'recurring_payment', text: 'Rate 60 € im Monat', why: 'So steht es im Plan.',
    payload: JSON.stringify({ name: 'Rate', account_name: 'Nirgends', direction: 'expense', amount: 60, schedule_unit: 'month', first_payment_date: '2035-01-15' }) },
    result: { status: 'deferred', blocked_code: 'target_missing' }, saved: { kept: 'done', status: 'deferred', code: 'target_missing', text: 'Rate 60 € im Monat', why: 'So steht es im Plan.' } },
  { title: 'Wunsch an den Owner', pkg: 'core', tool: 'record_plan_wish', who: PARTNER, input: { domain: 'finance', wish_text: 'Bitte mehr Rücklage' }, state: WISH,
    no: [['declined', { wishes: null }]], result: { plan_version: 3 }, saved: { wishes: ['kern_lena: Bitte mehr Rücklage'] } },
];
const shown = (s: CardSummary): string[] => ['de', 'en', 'ko'].map((lang) => JSON.stringify(renderCard(s, 'finance', lang)));

for (const c of CASES) {
  test(`${c.title}: Karte wie in n8n, ohne Ja nichts gespeichert, mit Ja genau einmal`, async () => {
    const b = bench[c.pkg];
    const entry = await newEntry(b, c.entry ?? 'working');
    const input = c.tool === 'record_plan_wish' ? c.input : { ...c.input, handoff_task_id: entry };
    const who = c.who ?? OWNER;
    for (const [outcome, state] of c.no) {
      const parked = c.node ? await b.card(c.tool, input, who) : await b.sameCard(c.tool, input, who);
      const { summary, params } = parked.request;
      if (c.node) assert.deepEqual(shown(summary), shown(await b.recorded(`${c.title}: ${c.node}`, () => b.shipped(c.tool, input, who)(c.node!, 'summary') as Promise<CardSummary>)));
      assert.ok(!Object.values(params).includes(''), 'leerer Text statt fehlender Angabe');
      const gate = { approved: false, outcome, card_kind: summary.card_kind };
      assert.equal((await b.cancelled(parked, outcome)).message, await b.recorded(`${c.title}: ${outcome}`, () => b.shipped(c.tool, input, who, { 'Request Approval': gate, $json: gate })('Return cancelled', 'message')));
      const { id: _id, ...now } = await stateOf(b, c.state, entry);
      assert.deepEqual([now, await writesOf(b, parked.ctx)], [state, []], outcome);
    }
    const parked = await b.card(c.tool, input, who);
    const { ok, handoff_task_id, wish_id, note, ...rest } = await b.commit(parked);
    assert.deepEqual([ok, rest], [true, c.result]);
    if (c.tool === 'record_handoff_correction') assert.equal(note, await b.recorded(`${c.title}: Antwort`, () => b.shipped(c.tool, input)('Return', 'note')));
    else assert.equal(note, undefined);
    assert.deepEqual([await stateOf(b, c.state, entry), await writesOf(b, parked.ctx)], [{ id: handoff_task_id ?? wish_id, ...c.saved }, WRITTEN]);
    assert.deepEqual(b.alerts, []);
  });
}

test('cancel_handoff_task: Überspringen, auch ohne Grund, läuft ohne Karte und lässt den Eintrag offen; ein geschlossener wird abgelehnt', async () => {
  const b = bench.finance;
  for (const reason of [undefined, ' Skipped ']) {
    const input = { handoff_task_id: await newEntry(b, 'working'), ...(reason ? { reason } : {}) };
    const ctx = await b.context();
    const note = await b.recorded(`Überspringen, Grund „${reason ?? ''}“`, () => b.shipped('cancel_handoff_task', input)('Return skipped', 'note'));
    assert.deepEqual(await b.result('cancel_handoff_task', input, ctx), { ok: true, handoff_task_id: Number(input.handoff_task_id), status: 'open', note });
    const { id: _id, ...now } = await stateOf(b, ENTRY, input.handoff_task_id);
    assert.deepEqual([now, await writesOf(b, ctx)], [OPEN, WRITTEN]);
  }
  const closed = { handoff_task_id: await newEntry(b, 'done') };
  const error = await b.recorded('Überspringen, geschlossen', () => b.shipped('cancel_handoff_task', closed)('Skip rejected', 'error'));
  assert.deepEqual(await b.result('cancel_handoff_task', closed), { ok: false, card_sent: false, error, code: 'handoff_task_closed', candidates: [] });
});

test('Absage der Datenbank kommt vor der Karte, im Wortlaut des n8n-Ablaufs', async () => {
  const REFUSED: [pkg: 'finance' | 'core', tool: string, input: JsonObject, code: string, entry: Status][] = [
    ['finance', 'cancel_handoff_task', { reason: 'done_elsewhere' }, 'nothing_to_tick', 'working'],
    ['finance', 'defer_handoff_task', { blocked_code: 'kein_code' }, 'unknown_blocked_code', 'working'],
    // So heißt im Kern auch eine Rückgabe-Form von params.
    ['core', 'record_handoff_correction', { kind: 'with_card', text: 'x' }, 'handoff_kind_invalid', 'done'],
    ['core', 'record_plan_wish', { domain: 'finance', wish_text: 'x' }, '', 'done'],
  ];
  for (const [pkg, tool, own, code, entry] of REFUSED) {
    const b = bench[pkg];
    const input = tool === 'record_plan_wish' ? own : { ...own, handoff_task_id: await newEntry(b, entry) };
    const error = await b.recorded(`${tool}: Absage`, () => b.shipped(tool, input)('Dry run rejected', 'error'));
    assert.deepEqual(await b.result(tool, input), { ok: false, card_sent: false, error, code, candidates: [] }, tool);
  }
});

test('defer_hint und record_handoff_check: ein Vermerk ohne Karte, die Absage im Wortlaut des gebauten Ablaufs', async () => {
  const b = bench.core;
  const ids = [await newEntry(b, 'done'), await newEntry(b, 'done')];
  // Feste Nummer: Sie steht im Sollwert, und jeder Vergleich davor verbraucht welche.
  await b.admin.many("SELECT setval(pg_get_serial_sequence('agent.handoff_tasks', 'id'), 9000)");
  const open = await newEntry(b, 'working');
  const DONE: [tool: string, input: JsonObject, result: JsonObject, state: string, want: unknown][] = [
    ['defer_hint', { key: HINTS[0]! }, { key: HINTS[0]! }, "SELECT core.fn_advisor_hint_state('finance')->'deferred' AS r", [HINTS[0]]],
    ['record_handoff_check', { handoff_task_ids: ids.join(', ') }, { recorded: 2 }, `SELECT jsonb_agg(core.fn_plan_rollout_latch('finance:household:check_done:' || x)) AS r FROM unnest(ARRAY[${ids.join(',')}]) x`, ['done', 'done']],
  ];
  for (const [tool, input, result, state, want] of DONE) {
    const ctx = await b.context();
    assert.deepEqual(await b.result(tool, { domain: 'finance', ...input }, ctx), { ok: true, ...result });
    assert.deepEqual([(await b.admin.one<{ r: unknown }>(state))!.r, await writesOf(b, ctx)], [want, WRITTEN], tool);
  }
  const REFUSED: [tool: string, node: string, input: JsonObject, who: number][] = [
    ['defer_hint', 'Hint not deferred', { key: 'erfunden:1' }, OWNER],
    ['defer_hint', 'Hint not deferred', { key: HINTS[1]! }, PARTNER],
    ['record_handoff_check', 'Check rejected', { handoff_task_ids: open }, OWNER],
  ];
  for (const [tool, node, own, who] of REFUSED) {
    const { def } = b.tool(tool);
    assert.ok(def.kind === 'action');
    const input = { domain: 'finance', ...own };
    const r = await b.admin.fn<JsonObject>(def.write.fn, { ...input, chat_id: String(who), outcome: 'matches' });
    assert.equal(r.ok, false);
    await b.sameRefusal(tool, input, node, who, { $json: { r } });
  }
  assert.deepEqual(b.alerts, []);
});

test('Beschreibung und Felder der Kern-Werkzeuge: Wort für Wort wie im letzten n8n-Finanz-Berater', async () => {
  for (const name of ['record_plan_wish', 'defer_hint', 'record_handoff_check', 'record_handoff_correction']) {
    const tool = bench.core.tool(name);
    const own = toolSchema(`tool_${name}`, tool, { use: tool.key, ...('domain' in tool.def.fields ? { fixed: { domain: 'finance' } } : {}) }, false);
    assert.deepEqual(own, await bench.finance.recorded(`Berater: ${name}`, () => shippedTool(nodeOf(builtNodes('finance', 'agent.finance_advisor'), `tool_${name}`))));
  }
});
