// Agenten finance und finance_advisor als Ganzes: gegen ihre letzten n8n-Abläufe (fixtures/shipped/finance_agent.json), ihr wechselnder Prompt-Teil und das Tor des Beraters.
import assert from 'node:assert/strict';
import { after, before, test } from 'node:test';
import { KernError } from '../src/types.ts';
import type { CallContext, FileReply, JsonObject } from '../src/types.ts';
import { collectLog, OWNER, PARTNER, seedRegistries } from './helpers.ts';
import { builtAgent, builtNodes, evaluate, nodeOf, toolBench } from './tool_bench.ts';
import type { ToolBench } from './tool_bench.ts';

// b hält die Sollwerte beider Agenten: Zwei Werkbänke mit derselben Datei überschrieben einander beim Aufzeichnen.
let b: ToolBench;
let advisor: ToolBench;
before(async () => {
  [b, advisor] = await Promise.all([toolBench('finance', 'finance', { shipped: 'finance_agent' }), toolBench('finance', 'finance_advisor')]);
  await Promise.all([b, advisor].map((x) => seedRegistries(x.admin, 'finance')));
});
after(async () => { await Promise.all([b?.drop(), advisor?.drop()]); });

// Der wechselnde Prompt-Teil. Beim Aufzeichnen vergleicht sameTail den ganzen System-Prompt mit dem gebauten; sein Ergebnis ist damit dessen Wert.
async function sameTail(x: ToolBench, node: string, ctx: CallContext, given?: () => Promise<Record<string, JsonObject | null>>): Promise<string> {
  const got = await x.registry.agents.get(ctx.agent)!.def.promptTail!(ctx);
  assert.equal(got, await b.recorded(`${node} von ${ctx.chatId}: ${ctx.task}`, async () => x.sameTail(node, ctx, await given?.())));
  return got;
}

test('Beide Agenten gleichen den letzten aus n8n', async () => {
  b.sameAgent(undefined, await b.recorded('finance', () => builtAgent('finance', 'finance')));
  // Welche Felder beim Veröffentlichen Pflicht sind, prüft im Kern die Datenbank: career_advisor kennt sie nicht.
  advisor.sameAgent(/"check_findings","check_passes","reminders"(?=\])/, await b.recorded('finance_advisor', () => builtAgent('finance', 'finance_advisor')));
});

// ---- finance ------------------------------------------------------------------------------------------------------
const day = new Date(Date.now() - 9 * 86_400_000).toISOString().slice(0, 10);
const HEAD = 'datetime,date,account_type,category,type,asset_class,name,symbol,shares,price,amount,fee,tax,currency,original_amount,original_currency,fx_rate,description,transaction_id,counterparty_name,counterparty_iban,payment_reference,mcc_code';
const EXPORT = `${HEAD}\n${day}T10:00:00Z,${day},DEFAULT,CASH,CUSTOMER_INPAYMENT,,,,,,5000.00,,,EUR,,,,,t1,,,,\n`;
const FILES: Record<string, FileReply> = {
  export: { ok: true, mime: 'text/csv', bytes: Buffer.from(EXPORT) }, liste: { ok: true, mime: 'text/csv', bytes: Buffer.from('a,b\n1,2\n') }, weg: { ok: false, error: 'file_expired' } as FileReply,
};
const marker = (id: string, ext = 'csv') => `[attachment file_id=${id} type=document ext=${ext}]`;
const context = (task: string, change: Partial<CallContext> = {}, chat = OWNER) => b.context(chat, { task, files: { fetch: async (id) => FILES[id] ?? assert.fail(id) }, ...change });
// file: welche Datei der gebaute Agent gelesen hätte.
async function tail(task: string, file: string | null, chat = OWNER): Promise<string> {
  const ctx = await context(task, {}, chat);
  return sameTail(b, 'Finance Agent', ctx, async () => ({ 'Read bank export facts': file ? await b.result('get_bank_export_facts', { file_id: file }, ctx) : null }));
}
const remember = (task: string, steps: JsonObject[] = []) => b.admin.fn('agent.fn_memory_append', { memory: 'finance', session: String(OWNER), user: task, steps, assistant: 'Gelesen.' });
const headings = (text: string) => [...text.matchAll(/^## (.+)$/gm)].map((m) => m[1]);

test('Einrichtung, offene Ersteinrichtung und offene Vorschläge stehen im Prompt wie im letzten n8n-Agenten; ein Mitglied hört nichts von der Einrichtung', async () => {
  const [onboarding, setup, orders] = ['Onboarding ausstehend', 'Open first-time setup', 'Open standing-order suggestions'];
  assert.deepEqual([headings(await tail('Hallo', null)), headings(await tail('Hallo', null, PARTNER))], [[onboarding], []]);
  for (const section_key of ['accounts', 'investments', 'liabilities', 'protection', 'emergency_reserve', 'goals', 'monthly_check']) await b.result('set_onboarding_section', { section_key, status: 'completed' });
  assert.equal(await tail('Hallo', null), '');
  assert.equal((await b.admin.fn('finance.fn_setup_begin', { chat_id: String(OWNER), file_id: 'export', table: { rows: EXPORT.trim().split('\n').map((r) => r.split(',')) } })).setup, true);
  await remember(marker('export'));
  assert.deepEqual(headings(await tail('1234,56', null)), [setup], 'die Antwort gehört zur offenen Einrichtung, nicht zur Datei');
  await b.admin.many('DELETE FROM finance.setup_session');
  await b.admin.many('DELETE FROM agent.finance_chat_memory');
  for (const sent of [null, 1]) {
    await b.admin.many(`INSERT INTO finance.import_staging (batch_id, row_no, entity_type, payload, status, source, origin, chat_id, version, sent_version)
      VALUES (gen_random_uuid(), 1, 'recurring_payment', '{"name":"Strom Muster"}', 'staged', 'vision', 'recurring_suggestion', $1, 1, $2)`, [String(OWNER), sent]);
  }
  const open = await tail('Hallo', null);
  assert.deepEqual([headings(open), open.includes('\n2 standing-order suggestions') && open.includes(', 1 of them not sent yet')], [[orders], true]);
  await b.admin.many('DELETE FROM finance.import_staging');
});

test('Bank-Export: Die Fakten der Datei stehen vor dem Modell im Prompt, aus dieser Nachricht oder aus einer früheren, solange kein Werkzeug sie erledigt hat', async () => {
  const [now, earlier] = ['Bank export file in this message', 'Bank export file from an earlier message'];
  const got = await tail(`Bitte prüfen ${marker('export')}`, 'export');
  assert.deepEqual(headings(got), [now]);
  assert.ok(got.includes('"file_id":"export"') && !got.includes('CUSTOMER_INPAYMENT') && !got.includes('5000'), 'nie eine Zeile der Datei');
  assert.equal(await tail(marker('liste'), 'liste'), '', 'keine Bank erkannt');
  assert.equal(await tail(marker('weg', 'xlsx'), 'weg'), '');
  assert.equal(await tail(marker('foto', 'pdf'), null), '');
  await remember(marker('export', 'CSV'));
  assert.deepEqual(headings(await tail('Es ist das Girokonto', 'export')), [earlier]);
  assert.equal(await tail('[attachment file_id=neu type=photo]', null), '', 'ein eigener Anhang geht vor');
  const step = (ok: boolean) => ({ id: 'toolu_1', tool: 'tool_import_bank_export', input: {}, result: { ok } });
  await remember('Es ist das Girokonto', [step(false)]);
  assert.deepEqual(headings(await tail('Nochmal', 'export')), [earlier]);
  await remember('Jetzt aber', [step(true)]);
  assert.equal(await tail('Danke', null), '');
});

test('Lesefehler: Nur der betroffene Teil fehlt; ohne Gedächtnis-Tabelle steht nichts im Protokoll', async () => {
  const def = b.registry.agents.get('finance')!.def;
  const { log, rows } = collectLog();
  const down = async () => { throw new KernError('db', 'db_unreachable'); };
  const failing = (role: string): CallContext['db'] => ({ ...b.db, as: (r) => (r === role ? { one: down, fn: down } as never : b.db.as(r)) });
  assert.equal(await def.promptTail!(await context(marker('export'), { log, db: failing('finance_ro') })), '');
  assert.equal(await def.promptTail!(await context('Danke', { log, db: failing('host') })), '');
  await b.admin.many('DROP TABLE agent.finance_chat_memory');
  assert.equal(await def.promptTail!(await context('Danke', { log })), '');
  assert.deepEqual(rows.map((r) => [r.event, r.fields.where ?? r.fields.tool, r.fields.code]),
    [['db_error', 'onboarding_status', 'db_unreachable'], ['tool_error', 'finance:get_bank_export_facts', 'db_unreachable'], ['db_error', 'earlier_table', 'db_unreachable']]);
});

// ---- finance_advisor ----------------------------------------------------------------------------------------------
// Satz des Tors, null = es lässt durch.
async function shippedGate(chat: number): Promise<{ refused: string | null }> {
  const nodes = builtNodes('finance', 'agent.finance_advisor');
  const gate = (await advisor.admin.one<JsonObject>(nodeOf(nodes, 'Onboarding gate read').parameters.query!.slice(1), [JSON.stringify({ chat_id: String(chat) })]))!;
  const field = (node: string) => evaluate(nodeOf(nodes, node).parameters.assignments!.assignments.find((a) => a.name === 'output')!.value, { 'Onboarding gate read': gate }) as string;
  return { refused: gate.gate_on === 'true' && gate.complete === false ? field('Onboarding required') : null };
}
async function refused(chat: number): Promise<string | null> {
  const got = await advisor.registry.agents.get('finance_advisor')!.def.refuse!(await advisor.context(chat));
  assert.deepEqual({ refused: got }, await b.recorded(`Tor des Beraters für ${chat}`, () => shippedGate(chat)));
  return got;
}
const advice = async (chat = OWNER) => sameTail(advisor, 'Advisor Agent', await advisor.context(chat));

test('Tor des Beraters wie im letzten n8n-Agenten: offene Abschnitte beim Namen, ein Mitglied wird an den Owner verwiesen, Plan-Abschnitte halten nicht auf', async () => {
  const gate = (value: string) => advisor.admin.many("UPDATE core.config SET value = $1 WHERE package = 'finance' AND key = 'onboarding_gate'", [value]);
  await gate('true');
  const [owner, member] = [await refused(OWNER), await refused(PARTNER)];
  assert.ok(owner && member && owner !== member, JSON.stringify([owner, member]));
  await gate('false');
  assert.equal(await refused(OWNER), null);
  await gate('true');
  for (const section_key of ['accounts', 'investments', 'liabilities', 'protection']) await advisor.result('set_onboarding_section', { section_key, status: 'completed' });
  assert.ok((await refused(OWNER))!.length < owner.length);
  await advisor.result('set_onboarding_section', { section_key: 'goals', status: 'completed' });
  assert.deepEqual([await refused(OWNER), await refused(PARTNER)], [null, null]);
});

test('Gesprächs-Kopf des Beraters: wer fragt, Stand des Plans und was dafür noch fehlt', async () => {
  assert.match(await advice(), /^## Conversation context\nviewer: owner\nplan: none\n[\s\S]*\n\n## Plan readiness\nMissing for a meaningful financial plan, in this order: accounts, /);
  assert.match(await advice(PARTNER), /^## Conversation context\nviewer: member\nplan: none\n/);
  await advisor.admin.fn('agent.fn_advisor_save_section', { domain: 'finance', chat_id: String(OWNER), section_key: 'household_basics', topic: 'Haushalt', section_content: 'Zwei Verdiener.' });
  assert.match(await advice(), /\nplan: draft\n/);
  // Ohne die Zeile viewer gälte ein Mitglied als Owner: lieber kein Lauf.
  const db = { as: () => ({ one: async () => { throw new KernError('db', 'db_unreachable'); } }) } as never;
  const { def } = advisor.registry.agents.get('finance_advisor')!;
  for (const read of [def.refuse!, def.promptTail!]) await assert.rejects(read(await advisor.context(PARTNER, { db })), { code: 'db_unreachable' });
});
