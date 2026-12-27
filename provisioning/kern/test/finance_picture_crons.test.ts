// Erinnerungen der Finanzen mit Bild: fehlende Auszüge und Renten-Schreiben, bald abbezahlte Kredite. Maßstab sind die Knoten der gebauten
// Abläufe, die Ausgangslagen kommen aus tests/agent/finance/cron_text_cases.json. Der Bild-Maler ist eine Attrappe.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { after, before, beforeEach, test } from 'node:test';
import { loanPicture } from '../../../packages/finance/kern/crons/remind_loan_end.ts';
import { remindDocsDue } from '../../../packages/finance/kern/lib/docs_due.ts';
import { textAccess } from '../src/card_text.ts';
import { sendPictures } from '../src/pictures.ts';
import type { CronContext, HttpClient, Json, JsonObject } from '../src/types.ts';
import { cronBench, runCode, shippedSend } from './cron_bench.ts';
import type { CronBench } from './cron_bench.ts';
import { collectLog, mocks, OWNER, REPO, runSql, text } from './helpers.ts';
import type { Mocks } from './helpers.ts';
import { startRecorder } from './recorder.ts';
import type { Recorder } from './recorder.ts';
import { pairs, shippedPictures } from './shipped_pictures.ts';
import { builtNodes, nodeOf, toolBench } from './tool_bench.ts';
import type { Items, ToolBench } from './tool_bench.ts';

let b: ToolBench;
let m: Mocks;
let painter: Recorder;
let drawn: CronBench;
let plain: CronBench;   // ohne Maler
let today: string;
before(async () => {
  b = await toolBench('finance', 'finance');
  m = await mocks();
  painter = await startRecorder();
  [drawn, plain] = [cronBench(b, m, { painter }), cronBench(b, m)];
  // Diese Registrier-Zeilen füllt sonst der Installer aus dem Manifest.
  await many("INSERT INTO core.cron_labels (cron_key, package, scope) SELECT k, 'finance', 'household' FROM jsonb_array_elements_text($1::jsonb->'cron_labels'->'list') k",
    [readFileSync(join(REPO, 'packages/finance/manifest.json'), 'utf8')]);
  await many("INSERT INTO finance.accounts (name, account_type, currency, status, bank) VALUES ('Lindenbank Giro', 'cash', 'EUR', 'active', 'Lindenbank')");
  // Die Tabelle legt sonst der erste Lauf des Agenten an.
  await many('CREATE TABLE IF NOT EXISTS agent.finance_advisor_chat_memory (id serial PRIMARY KEY, session_id varchar(255) NOT NULL, message jsonb NOT NULL)');
  today = String((await many('SELECT core.fn_today()::text AS d'))[0]!.d);
});
after(async () => { await m?.stop(); await painter?.stop(); await b?.drop(); });
beforeEach(async () => { await drawn.reset(); });

const many = (sql: string, values: Json[] = []) => b.admin.many<JsonObject>(sql, values);
interface Case { id: string; seed_sql: string[]; reset_sql: string[]; expect_sql?: { sql: string; expect: string }[] }
const CASES = new Map((JSON.parse(readFileSync(join(REPO, 'tests/agent/finance/cron_text_cases.json'), 'utf8')) as Case[]).map((one) => [one.id, one]));
async function inCase(id: string, work: () => Promise<void>): Promise<void> {
  const one = CASES.get(id) ?? assert.fail(id);
  for (const sql of [...one.reset_sql, ...one.seed_sql]) await runSql(b.db, sql);
  try {
    await work();
    for (const { sql, expect } of one.expect_sql ?? []) assert.equal(Object.values((await many(sql))[0]!)[0], expect, `${id}: ${sql}`);
  } finally { for (const sql of one.reset_sql) await runSql(b.db, sql); }
}
const query = (workflow: string, name: string, param?: JsonObject): Promise<JsonObject[]> =>
  many(nodeOf(builtNodes('finance', workflow), name).parameters.query!.replace(/^=/, ''), param ? [JSON.stringify(param)] : []);

// ---- Auszüge und Renten-Schreiben ---------------------------------------------------------------------------------
type Docs = 'reconcile_accounts' | 'remind_pension_statement';
// Eingaben des Mal-Knotens im gebauten Ablauf.
const docsItems = async (cron: Docs): Promise<Items> => ({ 'Find due': (await query(`cron_${cron}`, 'Find due'))[0]!, 'Read cards config': (await query(`cron_${cron}`, 'Read cards config'))[0]! });
// Text-Fassung, die der gebaute Ablauf ohne Bild sendet.
async function docsText(cron: Docs) {
  const items = await docsItems(cron);
  const { out } = await shippedPictures('finance', `cron_${cron}`, items, today, () => 'kein Bild');
  return shippedSend('finance', `cron_${cron}`, 'Send text', { ...items, 'Paint pictures': { text: out.text! } });
}

test('Text ohne Maler wie in n8n (ctf03, ctf04, ctf05); abgeschaltet und in einer Pause kommt nichts', async () => {
  for (const [id, cron, lang] of [['ctf03', 'reconcile_accounts', 'ko'], ['ctf04', 'reconcile_accounts', 'de'], ['ctf05', 'remind_pension_statement', 'ko']] as const) {
    await inCase(id, async () => {
      await plain.setLang(0, lang);
      const want = await docsText(cron);
      assert.deepEqual(want.buttons, [[[text('core.reminders.btn_off', lang), `cron_off:${cron}`]]]);
      const { sent, code } = await plain.run(`finance.${cron}`);
      assert.deepEqual([sent, code], [[want], undefined], id);
      await plain.setConfig('cron_enable', cron, 'false');
      try { assert.deepEqual((await plain.run(`finance.${cron}`)).sent, [], `${id}: abgeschaltet`); } finally { await plain.setConfig('cron_enable', cron, 'true'); }
      await many("INSERT INTO agent.reminder_pause (person_id, until_date) VALUES ('kern_erika', current_date + 7)");
      assert.deepEqual((await plain.run(`finance.${cron}`)).sent, [], `${id}: Pause`);
      await many('DELETE FROM agent.reminder_pause');
    });
  }
  assert.deepEqual((await plain.run('finance.reconcile_accounts')).sent, [], 'nichts fällig');
});

test('Bilder, Unterschriften und Knöpfe wie in n8n (ctf_docs_one, ctf_docs_nine, ctf_docs_pensions)', async () => {
  for (const [id, cron, lang, photos] of [['ctf_docs_one', 'reconcile_accounts', 'ko', 1], ['ctf_docs_nine', 'reconcile_accounts', 'de', 2], ['ctf_docs_pensions', 'remind_pension_statement', 'ko', 1]] as const) {
    await inCase(id, async () => {
      await drawn.setLang(0, lang);
      const want = await shippedPictures('finance', `cron_${cron}`, await docsItems(cron), today);
      assert.equal(want.sent.filter((s) => s.method === 'sendPhoto').length, photos, id);
      const { sent, painted, code } = await drawn.run(`finance.${cron}`);
      assert.deepEqual([sent, code], [want.sent, undefined], id);
      assert.deepEqual(painted.map(({ data, ...rest }) => ({ ...rest, data: tidy(data as JsonObject) })), want.painted.map(({ data, ...rest }) => ({ ...rest, data: tidy(data) })), id);
      assert.deepEqual(sent.at(-1)!.buttons.map(([one]) => one![1]), [`docs:text:${cron === 'reconcile_accounts' ? 'statements' : 'pensions'}`, `cron_off:${cron}`]);
    });
  }
});
// Leere Felder, die nur eine der beiden Fassungen mitschickt; die Vorlagen behandeln sie wie fehlende.
const tidy = (data: JsonObject): Json => JSON.parse(JSON.stringify(data, (_k, x: unknown) => (x === '' || x === null || (Array.isArray(x) && !x.length) ? undefined : x))) as Json;

test('Foto abgelehnt oder ohne Antwort: danach kommt der Text; scheitert auch er, endet der Lauf als Fehler (ctf_docs_rejected, ctf_docs_unclear)', async () => {
  for (const [id, code, attempts] of [['ctf_docs_rejected', 400, 1], ['ctf_docs_unclear', 504, 2]] as const) {
    await inCase(id, async () => {
      const want = await docsText('reconcile_accounts');
      await m.tgSwitch('fail', { method: 'sendPhoto', code });
      try {
        const { sent, code: failure, rows } = await drawn.run('finance.reconcile_accounts');
        assert.deepEqual([sent.map((s) => s.method), failure], [[...Array<string>(attempts).fill('sendPhoto'), 'sendMessage'], undefined], id);
        assert.deepEqual(sent.at(-1), want);
        assert.equal(rows.filter((r) => r.event === 'card_text_fallback').length, 1);
        await m.tgSwitch('fail', { method: 'sendMessage', times: 1 });
        assert.equal((await drawn.run('finance.reconcile_accounts')).code, 'tg_400');
      } finally { await m.tgSwitch('fail', { method: 'sendPhoto', off: 1 }); }
    });
  }
});

// Ohne Zeitplaner, damit der Maler ablehnen kann. rows: Einträge der fn.
const tpl = (value: string, params: JsonObject = {}) => ({ kind: 'tpl', value, params });
const due = (n: number, file: (i: number) => boolean): JsonObject => ({
  ok: true, count: n, title: tpl('finance.dialog.monthly_check_pic_title'), head: tpl('finance.dialog.monthly_check_pic_head', { n }), note: tpl('finance.dialog.monthly_check_pic_note'),
  cap: tpl('finance.dialog.monthly_check_cap', { n }), head_part_key: 'finance.dialog.monthly_check_pic_head_part',
  cap_part_keys: Object.fromEntries(['', '_file', '_mixed'].map((k) => [k.slice(1) || 'pdf', `finance.dialog.monthly_check_cap_part${k}`])),
  rows: Array.from({ length: n }, (_, i) => ({ id: i, symbol: '🏦', name: `Konto ${i + 1}`, file_export: file(i), detail: ['kurz'], probe_details: [['kurz'], ['eine viel längere Zeile', 'Zusatz']] })),
  text: [[tpl('finance.dialog.monthly_check_pic_title')], ['Konto 1', 'Konto 2']], off_key: 'reconcile_accounts', text_data: 'docs:text:statements',
});
test('Höhen-Probe, zu hohe Bilder und die Art der Teile (Auszug, Umsatz-Datei, gemischt) entscheiden wie in n8n', async () => {
  const cards = (await query('cron_reconcile_accounts', 'Read cards config'))[0]!;
  const tall = (data: JsonObject): boolean => JSON.stringify(data).includes('eine viel längere Zeile');
  const size = (data: JsonObject): number => (data.groups as { rows: Json[] }[])[0]!.rows.length;
  for (const [name, n, file, refuse] of [
    ['Probe zu hoch: der nächste Kandidat', 6, () => false, (d) => (tall(d) && size(d) > 5 ? 'too_tall' : null)],
    ['Probe überall zu hoch: der letzte passende bleibt', 6, () => false, (d) => (tall(d) ? 'too_tall' : null)],
    ['das Bild selbst zu hoch', 7, () => false, (d) => (size(d) > 5 ? 'too_tall' : null)],
    ['jedes Bild zu hoch: Text', 6, () => false, () => 'too_tall'],
    ['der Maler lehnt ab: Text', 6, () => false, () => 'missing_glyph'],
    ['Budget in der Probe aufgebraucht: das Bild bleibt', 6, () => false, (d) => (tall(d) ? 'paint_failed' : null)],
    ['drei Teile: nur Dateien, gemischt, nur Auszüge', 15, (i) => i < 7, () => null],
    ['zu viele Einträge: Text', 40, () => false, () => null],
  ] as [string, number, (i: number) => boolean, (d: JsonObject) => string | null][]) {
    const doc = due(n, file);
    const ui = (await many("SELECT core.fn_ui_texts_for(jsonb_build_object('keys', (SELECT jsonb_agg(DISTINCT key) FROM core.ui_texts WHERE key ~ '^(core\\.(list|fmt|reminders)|finance\\.dialog)\\.'))) AS ui"))[0]!.ui!;
    const want = await shippedPictures('finance', 'cron_reconcile_accounts', { 'Find due': { m: JSON.stringify(doc), ui }, 'Read cards config': cards }, today, refuse);
    const painted: JsonObject[] = [];
    const sent: JsonObject[] = [];
    const http: HttpClient = { async request(req) {
      const order = req.json as { data: JsonObject };
      painted.push(order.data);
      const reason = refuse(order.data);
      return { status: reason ? 422 : 200, contentType: reason ? 'application/json' : 'image/png', body: Buffer.from('png'), json: <T>() => ({ reason }) as T };
    } };
    const note = (method: string) => async (chat: string, a: unknown, o: { caption?: string; buttons?: { text: string; data: string }[][] }) => {
      sent.push({ method, chat, text: o.caption ?? String(a), buttons: pairs(o.buttons) });
      return method === 'sendMessage' ? [1] : 1;
    };
    const tg = { sendText: note('sendMessage'), sendPhoto: note('sendPhoto') } as unknown as CronContext['tg'];
    const { log } = collectLog();
    const db: CronContext['db'] = { as: (role) => (role === 'finance_ro' ? { ...b.db.as(role), fn: async <T>() => doc as T } : b.db.as(role)) };
    const ctx = { db, tg, log, ownerChatId: String(OWNER), ...textAccess(b.db.as('host')),
      pictures: (o) => sendPictures({ db: b.db, tg, http, log, painterUrl: 'http://painter.invalid' }, { ...o, gapMs: 1 }) } as Partial<CronContext> as CronContext;
    const result = await remindDocsDue(ctx, 'statements');
    assert.equal(result.images, want.sent.filter((s) => s.method === 'sendPhoto').length, name);
    if (want.out.form === 'pictures') assert.deepEqual(sent, want.sent, name);
    else assert.deepEqual(sent, [{ method: 'sendMessage', chat: String(OWNER), text: `${text('finance.dialog.monthly_check_pic_title')}\n\nKonto 1\nKonto 2`, buttons: [[[text('core.reminders.btn_off'), 'cron_off:reconcile_accounts']]] }], name);
    assert.deepEqual(painted.map(tidy), want.painted.map((p) => tidy(p.data)), name);
  }
});

// ---- Kredit bald abbezahlt ----------------------------------------------------------------------------------------
const LOAN = 'cron_remind_loan_end';
// Alles, was der gebaute Ablauf für den fälligen Kredit sendet; seine Merker fallen danach weg.
async function shippedLoan() {
  const nodes = builtNodes('finance', LOAN);
  const claim = (await query(LOAN, 'Claim due'))[0]!;
  await many('DELETE FROM core.notification_state');
  await many('DELETE FROM core.proactive_budget');
  const one = runCode(nodes, 'Split messages', [claim], { 'Claim due': claim })[0]!;
  const message = (await query(LOAN, 'Build message', { chat_id: String(one.chat_id), loan_id: one.loan_id! }))[0]!;
  const ui = (await query(LOAN, 'Load picture texts', { chat_id: String(one.chat_id) }))[0]!;
  return { message, picture: shippedLoanPicture(ui, one.runoff as JsonObject), asText: shippedSend('finance', LOAN, 'Send owner', { 'Build message': message }) };
}
function shippedLoanPicture(ui: JsonObject, runoff: JsonObject): JsonObject {
  const code = new Function('$', '$now', nodeOf(builtNodes('finance', LOAN), 'Build picture').parameters.jsCode!) as (...a: unknown[]) => { json: JsonObject };
  const $ = (from: string) => { const json = from === 'Load picture texts' ? ui : { runoff }; return { first: () => ({ json }), item: { json } }; };
  return code($, { toFormat: () => today }).json;
}
const noted = async () => (await many("SELECT 1 AS x FROM agent.finance_advisor_chat_memory WHERE session_id = $1 AND message::text LIKE '%loan_end_title%'", [String(OWNER)])).length;

test('Kredit bald abbezahlt: Text ohne Maler (ctf10, ctf11), Bild (ctf12), Text nach zwei Foto-Versuchen (ctf13); danach still', async () => {
  for (const [id, bench, lang, methods] of [['ctf10', plain, 'ko', ['sendMessage']], ['ctf11', plain, 'de', ['sendMessage']], ['ctf12', drawn, 'ko', ['sendPhoto']],
    ['ctf13', drawn, 'de', ['sendPhoto', 'sendPhoto', 'sendMessage']]] as const) {
    await inCase(id, async () => {
      await many('DELETE FROM agent.finance_advisor_chat_memory');
      await bench.setLang(0, lang);
      const { message, picture, asText } = await shippedLoan();
      if (id === 'ctf13') await m.tgSwitch('fail', { method: 'sendPhoto', code: 502 });
      try {
        const { sent, painted, code } = await bench.run('finance.remind_loan_end');
        assert.deepEqual([sent.map((s) => s.method), code], [methods, undefined], id);
        const photo = { method: 'sendPhoto', chat: String(OWNER), text: picture.caption,
          buttons: [[[message.btn_ask, message.ask_data]], [[picture.btn_text, `loan:text:${message.loan_id}`]], [[message.btn_off, 'cron_off:remind_loan_end']]] };
        assert.deepEqual(sent, methods.map((method) => (method === 'sendPhoto' ? photo : asText)), id);
        if (bench === drawn) assert.deepEqual(painted.map((p) => [p.template, tidy(p.data as JsonObject)]), [['progress', tidy(picture.pic as JsonObject)]], id);
      } finally { await m.tgSwitch('fail', { method: 'sendPhoto', off: 1 }); }
      assert.ok(await noted() > 0, `${id}: der Berater kennt die Nachricht`);
      assert.deepEqual((await bench.run('finance.remind_loan_end')).sent, [], `${id}: je Kredit einmal`);
    });
  }
});

test('Kredit: abgeschaltet bleibt der Merker frei; ein Sende-Fehler beendet den Lauf nicht und die Meldung kommt nicht wieder', async () => {
  await inCase('ctf10', async () => {
    await plain.setConfig('cron_enable', 'remind_loan_end', 'false');
    try { assert.deepEqual([(await plain.run('finance.remind_loan_end')).sent, await plain.latches('finance:loan_end')], [[], []]); } finally { await plain.setConfig('cron_enable', 'remind_loan_end', 'true'); }
    await m.tgSwitch('fail', { method: 'sendMessage', times: 1 });
    const { sent, code } = await plain.run('finance.remind_loan_end');
    assert.deepEqual([sent.length, code], [1, undefined]);
    assert.deepEqual((await plain.run('finance.remind_loan_end')).sent, []);
  });
});

test('Kredit-Bild wie in n8n: mit und ohne Felder, eine Rate, größere letzte Rate mit und ohne genug Geld', async () => {
  const ui = (await query(LOAN, 'Load picture texts', { chat_id: String(OWNER) }))[0]!;
  const r = textAccess(b.db.as('host')).renderer(ui.ui as never);
  const base = { remaining: 2, fields: 3, filled: 1, last_due: '2027-01-01', last_amount: 348.27, monthly_freed: 348.27, free_from: '2027-02', currency: 'EUR', name: 'Autokredit', lender: 'Beispielbank', end_kind: 'full' };
  const final = { ...base, end_kind: 'final', last_amount: 8200 };
  for (const change of [base, { ...base, field_dates: ['2026-09-01', '2026-10-01', '2026-12-01'], account_label: '🧾 Autokredit' }, { ...base, field_dates: ['2026-09-01'] }, { ...base, remaining: 1, lender: null },
    { ...base, fields: null, filled: null }, { ...final, free_eur: 9400, final_missing_eur: 0 }, { ...final, remaining: 1, free_eur: 3100, final_missing_eur: 5100 }, { ...final, free_eur: null, final_missing_eur: null }] as JsonObject[]) {
    const { template, caption, data } = loanPicture(r, change as never, today);
    const want = shippedLoanPicture(ui, change);
    assert.deepEqual([template, caption, tidy(data)], ['progress', want.caption, tidy(want.pic as JsonObject)], JSON.stringify(change));
  }
});
