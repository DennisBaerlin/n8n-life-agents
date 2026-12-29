// Tabellen-Dateien der Banken: lesen, vorab erkennen, Daueraufträge vorschlagen. Maßstab sind die Knoten der letzten n8n-Abläufe
// (fixtures/shipped/bank_table.json), für die Datei-Art der Baustein des Kerns (bank_files.json). Eine lesbare Excel-Mappe prüft xlsx.test.ts.
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { after, before, test } from 'node:test';
import { readBankTable } from '../../../packages/finance/kern/lib/bank_table.ts';
import { toolSchema } from '../src/check_input.ts';
import { KernError } from '../src/types.ts';
import type { CallContext, DbRole, FileReply, JsonObject } from '../src/types.ts';
import { OWNER } from './helpers.ts';
import { namedValues } from './shipped_names.ts';
import type { NamedValues } from './shipped_names.ts';
import { builtNodes, coreValues, evaluate, nodeOf, shippedTool, toolBench } from './tool_bench.ts';
import type { ToolBench } from './tool_bench.ts';

let b: ToolBench;
let v: NamedValues;
before(async () => { b = await toolBench('finance', 'finance', { shipped: 'bank_table' }); v = namedValues(b, Object.fromEntries([0, 1, 2, 3, 4, 5, 6].map((k) => [`Buchungstag -${k}`, fifth(k)]))); });
const files = coreValues('bank_files');
after(async () => { await b?.drop(); files.check(); });

const XLSX = 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';
const NO_EXCEL = 'the Excel file could not be read';
const plain = (v: unknown): JsonObject => JSON.parse(JSON.stringify(v)) as JsonObject;
const withFile = (reply: FileReply | Error, more: Partial<CallContext> = {}): Promise<CallContext> =>
  b.context(OWNER, { files: { fetch: async () => { if (reply instanceof Error) throw reply; return reply; } }, ...more });
const csv = (text: string): FileReply => ({ ok: true, bytes: Buffer.from(text), mime: 'text/csv' });

// Datei-Baustein und Tabellen-Leser hintereinander wie im gebauten Ablauf.
const codeOf = (pkg: string, workflow: string, node: string) => {
  const AsyncFunction = (async () => {}).constructor as new (...args: string[]) => (this: unknown, ...args: unknown[]) => Promise<{ json: JsonObject }[]>;
  return new AsyncFunction('$', 'items', nodeOf(builtNodes(pkg, workflow), node).parameters.jsCode!);
};
// Zwanzigtausend Zeilen gehören nicht in die Datei der Sollwerte; die Prüfsumme vergleicht sie genauso streng.
const brief = (r: JsonObject): JsonObject => {
  const rows = JSON.stringify(r.rows ?? null);
  return rows.length > 2000 ? { ...r, rows: `sha256 ${createHash('sha256').update(rows).digest('hex')}` } : r;
};
async function shipped(what: string, bytes: Buffer, ext: string, mime: string | null): Promise<JsonObject> {
  const run = async (code: ReturnType<typeof codeOf>, before: JsonObject, item: JsonObject = {}) =>
    (await code.call({ helpers: { getBinaryDataBuffer: async () => bytes } }, () => ({ first: () => ({ json: before }) }), [item]))[0]!.json;
  const file = await files.recorded(what, async (): Promise<JsonObject> => {
    const { ok, error, sheet } = await run(codeOf('core', 'tool_fetch_telegram_file', 'To base64'), { accept: 'table' }, { json: {}, binary: { data: { mimeType: mime ?? 'application/octet-stream', fileName: `file_1${ext}`, fileExtension: ext.slice(1) } } });
    return { ok: ok!, error: error ?? null, sheet: Boolean(sheet) };
  });
  // Hier kommen nur kaputte Mappen an.
  if (file.sheet) return { ok: false, error: NO_EXCEL };
  if (!file.ok) return { ok: false, error: file.error };
  return await b.recorded(`Tabelle ${what}`, async () => {
    const table = await run(codeOf('finance', 'tool_import_recurring_suggestions', 'Read table'), file);
    return brief(plain(table.ok ? { ok: true, rows: table.rows } : { ok: false, code: table.code, error: table.error }));
  });
}

test('CSV: Trenner, Anführungszeichen und Zeilenenden wie im gebauten Leser, samt seinen Absagen', async () => {
  const codes: unknown[] = [];
  for (const text of ['a;b\n1;2\n', 'a,b\r\n1,2', 'a;b,c\n1;2,3\n', `${'x,y\n'.repeat(20)}${'1;2;3\n'.repeat(30)}`, 'a,b\r1,2\r', '\uFEFFDatum;Größe\n1;ä\n', '\n\na;b\n\n1;\n',
    'a,b\n"x,1","er sagte ""ja"""\n"zwei\r\nZeilen",3\n', 'a,b\nvor"mitten,drin"nach,2\n', 'a;b\n1;"offen\n2;3', 'a;b\n1;', `a;b\n${'1;2\n'.repeat(19_999)}`,
    `a;b\n${'1;2\n'.repeat(20_000)}`, 'a;b', 'a\nb\n', 'a;b\n""', '\uFEFF \n\t\n']) {
    const want = await shipped(JSON.stringify(text.slice(0, 40)), Buffer.from(text), '.csv', 'text/csv');
    codes.push(want.code ?? 'ok');
    const got = brief(plain(await readBankTable(await withFile(csv(text)), 'f1')));
    // Zuerst das Kürzel: Es sagt mehr als eine andere Prüfsumme.
    assert.equal(got.code, want.code, JSON.stringify(text.slice(0, 40)));
    assert.deepEqual(got, want, JSON.stringify(text.slice(0, 40)));
  }
  assert.deepEqual(codes, [...Array<string>(12).fill('ok'), 'export_invalid', 'export_invalid', 'export_invalid', 'export_invalid', 'not_an_export']);
});

test('Datei-Art: jede Endung mit jedem Inhalt wie im gebauten Baustein', async () => {
  assert.equal(await files.recorded('Excel nicht lesbar', () => new RegExp(`'(${NO_EXCEL})'`).exec(nodeOf(builtNodes('core', 'tool_fetch_telegram_file'), 'Collect rows').parameters.jsCode!)?.[1]), NO_EXCEL, 'der Satz ist kein neuer');
  const ole = (word: string) => Buffer.concat([Buffer.from([0xD0, 0xCF, 0x11, 0xE0]), Buffer.alloc(8), Buffer.from(word, 'utf16le')]);
  const png = Buffer.from('iVBORw0KGgo=', 'base64');
  const contents: Record<string, Buffer> = { table: Buffer.from('Datum;Betrag\n01.10.2026;5\n'), nul: Buffer.from('a;b\n1;\0\n'), text: Buffer.from('Hallo, ein Satz.\nNoch einer ohne.\n'), book: Buffer.from('PK\x03\x04...xl/workbook.xml'),
    zip: Buffer.from('PK\x03\x04word/document.xml'), xls: ole('Workbook'), doc: ole('WordDocument'), pdf: Buffer.from('%PDF-1.4\n'), png, big: Buffer.concat([png, Buffer.alloc(4 * 1024 * 1024)]), heic: Buffer.from('\0\0\0\x18ftypheic') };
  const named: [string, string | null][] = [['', null], ['.dat', 'application/octet-stream'], ['.csv', 'text/csv'], ['.xlsx', XLSX], ['.xls', 'application/vnd.ms-excel'], ['.pdf', 'application/pdf'], ['.png', 'image/png'], ['.heic', 'image/heic'], ['.txt', 'text/plain']];
  const said = new Set<unknown>();
  for (const [name, bytes] of Object.entries(contents)) for (const [ext, mime] of named) {
    const want = await shipped(name + ext, bytes, ext, mime);
    said.add(want.code ?? want.error ?? 'ok');
    assert.deepEqual(brief(plain(await readBankTable(await withFile({ ok: true, bytes, mime }), 'f1'))), want, name + ext);
  }
  assert.deepEqual([...said].map((s) => String(s).slice(0, 26)).sort(), ['HEIC/HEIF images are not su', 'export_invalid', 'image too large (max 5 MB)', 'not_an_export', 'ok', 'old Excel format (.xls) - ', 'the CSV file is not a text',
    'the Excel file could not b', 'the Excel file is damaged ', 'unsupported file type appl', 'unsupported file type text'].map((s) => s.slice(0, 26)).sort());

  // Der Datei-Zugang sagt selbst ab; ein Programmfehler bleibt einer.
  const lost = { ok: false as const, error: 'no binary file received from Telegram' };
  for (const reply of [lost, new KernError('telegram', 'tg_unreachable')]) assert.deepEqual(await readBankTable(await withFile(reply), 'f1'), lost);
  await assert.rejects(readBankTable(await withFile(new TypeError('Programmfehler')), 'f1'), TypeError);
});

// ---- Ein erfundener Export ----------------------------------------------------------------------------------------
const IBAN = 'DE67000000000000000024';
const HEAD = '"Booking Date","Value Date","Partner Name","Partner Iban","Type","Payment Reference","Account Name","Amount (EUR)","Original Amount","Original Currency","Exchange Rate"';
// Der 5. eines Monats, der jüngste mindestens vier Tage her: nie in der Zukunft, nie zu alt für einen Vorschlag.
const fifth = (back: number): string => { const now = new Date(Date.now() - 8 * 86_400_000); return new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth() - back, 5)).toISOString().slice(0, 10); };
const line = (day: string, amount = '2400.00', partner = 'Musterfirma GmbH', iban = IBAN): string => `${day},${day},"${partner}",${iban},"Credit Transfer","Zweck nur in der Datei","Hauptkonto",${amount},"","",""`;
const exported = (...lines: string[]): FileReply => csv([HEAD, ...lines, ''].join('\n'));
const months = exported(...[4, 3, 2, 1, 0].map((k) => line(fifth(k))));
const account = async (name: string): Promise<void> => {
  const r = await b.admin.fn('finance.fn_create_account', { name, account_type: 'cash', currency: 'EUR', bank: 'N26', opening_balance: '100', opening_balance_date: fifth(6) });
  assert.equal(r.ok, true, JSON.stringify(r));
};
// Rückgabe des Knotens node im gebauten Ablauf zur Antwort r der Datenbank.
const answer = (workflow: string, node: string, r: JsonObject): Promise<JsonObject> => v.recorded(`${workflow}: ${node}`, () => plain(Object.fromEntries(nodeOf(builtNodes('finance', workflow), node).parameters.assignments!.assignments
  .map((a) => [a.name, a.name === 'ok' && !a.value.startsWith('=') ? a.value === 'true' : evaluate(a.value, { 'Stage suggestions': { r } }, { $json: { r } })]))));

test('get_bank_export_facts: liest nur mit dem Lese-Zugang und nennt Bank und Konto, nie eine Zeile', async () => {
  const roles: DbRole[] = [];
  const facts = async (reply: FileReply) => plain(await b.result('get_bank_export_facts', { file_id: 'f1' }, await withFile(reply, { db: { ...b.db, as: (role) => { roles.push(role); return b.db.as(role); } } })));
  assert.deepEqual(await facts(csv('a;b\n1;2\n')), { ok: true, recognised: false, facts: { ok: true, recognised: false, code: 'export_profile_unknown' } });
  assert.deepEqual(await facts({ ok: true, bytes: Buffer.from('%PDF-1.4\n'), mime: 'application/pdf' }), await shipped('PDF', Buffer.from('%PDF-1.4\n'), '.pdf', 'application/pdf'));
  assert.deepEqual(await facts({ ok: false, error: 'empty file' }), { ok: false, error: 'empty file' });

  await account('Giro Eins');
  const known = await facts(months);
  const table = await readBankTable(await withFile(months), 'f1');
  assert.ok(table.ok);
  assert.deepEqual(known, await answer('tool_get_bank_export_facts', 'Return', await b.admin.fn('finance.fn_bank_export_facts', { table: { rows: table.rows } })));
  const { bank, account_name, row_count } = known.facts as JsonObject;
  assert.deepEqual([known.recognised, bank, account_name, row_count], [true, 'N26', 'Giro Eins', 5]);
  assert.doesNotMatch(JSON.stringify(known), /Musterfirma|Zweck|DE67|2400/);
  assert.deepEqual([[...new Set(roles)], b.alerts], [['finance_ro'], []]);
});

test('import_recurring_suggestions: schlägt ohne Karte vor; eine Absage trägt Zeile und Kandidaten; keine Zeile der Datei im Protokoll', async () => {
  const tool = b.tool('import_recurring_suggestions');
  assert.deepEqual(toolSchema('tool_import_recurring_suggestions', tool, { use: tool.key }, false), await b.recorded('import_recurring_suggestions, wie das Modell es sieht', () => shippedTool(nodeOf(builtNodes('finance', 'agent.finance'), 'tool_import_recurring_suggestions'))));
  const suggest = async (reply: FileReply, input: JsonObject = {}, node = 'Return') => {
    const ctx = await withFile(reply);
    const got = plain(await b.result('import_recurring_suggestions', { file_id: 'f1', ...input }, ctx));
    const steps = await b.admin.many<{ kind: string; content: JsonObject | null }>('SELECT kind, content FROM agent.run_steps WHERE run_id = $1 ORDER BY seq', [ctx.runId]);
    const [r] = b.written(ctx.runId);
    if (r) assert.deepEqual(got, await answer('tool_import_recurring_suggestions', node, r));
    assert.doesNotMatch(JSON.stringify([steps, b.log]), /Zweck nur|DE67|Booking Date|Musterfirma/);
    return { got, kinds: steps.map((s) => s.kind) };
  };
  const stack = () => b.admin.many("SELECT chat_id, status, payload->>'name' AS name, payload->>'account' AS account, (payload->>'amount')::float8 AS amount FROM finance.import_staging");

  const unread = await suggest(csv('a;b'));
  assert.deepEqual(unread, { got: { ok: false, code: 'export_invalid', error: 'The file has no readable table (header row missing).' }, kinds: [] });
  const short = await suggest(exported(line(fifth(0))));
  assert.deepEqual([short.got.ok, short.got.hint, short.got.staged, await stack()], [true, 'export_too_short', 0, []]);
  const { got, kinds } = await suggest(months);
  assert.deepEqual([got.ok, got.account_name, got.staged, got.open_count, got.unsent_count, got.names, kinds], [true, 'Giro Eins', 1, 1, 1, ['Musterfirma GmbH'], ['write_started', 'write_finished']]);
  const staged = [{ chat_id: String(OWNER), status: 'staged', name: 'Musterfirma GmbH', account: 'Giro Eins', amount: 2400 }];
  assert.deepEqual(await stack(), staged);

  const broken = await suggest(exported(line(fifth(1)), line(fifth(0), 'viel')), {}, 'Export not usable');
  assert.deepEqual([broken.got.ok, broken.got.code, broken.got.row_no], [false, 'export_invalid', '3']);
  await account('Giro Zwei');
  const names = (x: JsonObject) => (x.candidates as JsonObject[]).map((c) => c.name).sort();
  const open = await suggest(months, {}, 'Export not usable');
  assert.deepEqual([open.got.ok, open.got.code, open.got.bank, names(open.got)], [false, 'account_ambiguous', 'N26', ['Giro Eins', 'Giro Zwei']]);
  const chosen = await suggest(months, { account_name: 'Giro Eins' });
  assert.deepEqual([chosen.got.ok, chosen.got.staged, await stack()], [true, 0, staged]);

  // Kein Vorschlag, sondern ein Hinweis: Name schon vergeben (anderer Betrag), auf dem anderen Konto schon erfasst, Zahlung an ein Haushaltsmitglied.
  for (const [name, on, amount] of [['Musikdienst Test', 'Giro Eins', 40], ['Zeitung Test Verlag', 'Giro Zwei', 25]] as const) {
    const { id } = (await b.admin.one<{ id: number }>('SELECT id FROM finance.accounts WHERE name = $1', [on]))!;
    const r = await b.admin.fn('finance.fn_create_recurring_payment', { name, account_id: id, direction: 'expense', amount, schedule_unit: 'month', schedule_day_of_month: 5, first_payment_date: fifth(0) });
    assert.equal(r.ok, true, JSON.stringify(r));
  }
  const paid = [['Musikdienst Test', '-9.99'], ['Zeitung Test Verlag', '-25.00'], ['Kim Beispiel', '-30.00']] as const;
  const told = (await suggest(exported(...[4, 3, 2, 1, 0].flatMap((k) => paid.map(([name, amount]) => line(fifth(k), amount, name, '')))), { account_name: 'Giro Eins' })).got;
  assert.deepEqual([told.staged, told.hints, (told.known_elsewhere as JsonObject[]).map((x) => x.name), told.household],
    [0, [{ kind: 'name_taken', name: 'Musikdienst Test' }], ['Zeitung Test Verlag'], [{ name: 'Kim Beispiel', amount: 30 }]]);
  assert.deepEqual([b.alerts, b.sent], [[], []]);
});
