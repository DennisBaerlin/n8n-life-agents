// Fotos und PDFs einer Bestandsaufnahme: Ein Modell liest nur gedruckte Werte, die Datenbank prüft sie in einer Mappe. Sind alle Zeilen gültig,
// kommt die Karte im selben Aufruf; dem Modell überlassen, fragte es im Text nach. Ein Steuerbescheid hat ein eigenes Schema und eine eigene Karte.
import { defineWriteTool, instead, withCard } from '../../../../provisioning/kern/src/types.ts';
import type { CardLine, ContentBlock, Instead, Json, JsonObject, ReadContext, ToolRefusal, WithCard } from '../../../../provisioning/kern/src/types.ts';
import { COMMIT_ACTION, commitAfter, commitCard, commitWrite, failure, prepareCommit } from '../lib/import_commit.ts';
import type { ImportRow } from '../lib/import_lines.ts';
import { aside } from '../lib/statement_gate.ts';
import { groupsOf, readPhotos, readWithModel, strict } from '../lib/vision.ts';

const TAX = 'finance.fn_import_tax_assessment';
const TOOL = 'extract_finance_document';
type Photos = { fileIds: string[]; blocks: ContentBlock[] };
type Raw = Record<string, any>;

// ---- Bestände, Verträge, Renten -----------------------------------------------------------------------------------
const SYSTEM = 'You extract structured finance data from a photographed or scanned German finance document (Depotauszug, insurance policy, Renteninformation, Rentenauskunft, Standmitteilung, a document listing accounts). Output ONLY a JSON array, no prose. Several files may come together, labelled File 1 of N and so on: pages or overlapping screenshots of one document, or different documents. Read every file completely. Give each element source_file = the number of its file (1 for a single file), keep the printed order within each file, and output a row again if it is printed in two files - never merge or drop rows across files, the system removes overlaps. Details printed in one file (depot, holder, account) apply to another file only if it clearly continues the same document. If the document or one of the files is a bank account statement with individual booking lines and an opening and closing balance (Kontoauszug, credit card statement), return exactly [{"entity_type":"bank_statement"}] and nothing else - it belongs to the monthly check, not to this import. If the document or one of the files is a German income tax assessment or an assessment of advance tax payments (Einkommensteuerbescheid, Vorauszahlungsbescheid), return exactly [{"entity_type":"tax_assessment"}] and nothing else. Each element has entity_type plus RAW printed values - never compute, never estimate; omit fields that are not printed or unreadable. German number format 1.234,56 means 1234.56; output plain numbers. Dates as YYYY-MM-DD. Supported entity_type and fields: account {name, account_type one of cash|p2p|stocks_depot|crypto_depot|fixed_deposit, bank, opening_balance = the printed CURRENT or closing balance, account_number, currency}; stock_buy {depot = depot account name if known, depot_number = the printed depot or account number of the depot (Depot, Depotnummer), depot_holder = the printed depot holder (first and last name), symbol = the ticker ONLY if a ticker is printed (an ISIN is not a ticker; never derive a ticker from the name), isin, name, shares, price_per_share = printed purchase price PER UNIT (labels: Einstandskurs, durchschnittlicher Einstandskurs, Ø Einstand, Kaufkurs, Einstandspreis), cost_basis_total = printed TOTAL purchase value of the position (labels: Einstandswert, Einstand gesamt, Kaufwert) - give whichever is printed (both if both), NEVER the current market price or market value (Kurswert, Marktwert, aktueller Kurs); omit both only if neither is printed} one element PER POSITION of a Depotauszug; insurance {name, annual_premium, insurance_company, policy_number}; pension {name, pension_type one of statutory|occupational|riester|ruerup|private, provider, current_value (never for statutory), contract_number, owner_person = the printed first and last name of the insured person}; recurring_payment {name, direction one of income|expense, amount, schedule_unit one of day|week|month|year}; real_estate {name, current_value}; pension_statement {pension = name of the pension this statement belongs to, statement_date = the date of the letter, reached_claim = monthly pension from the claim reached so far (bislang erreichte Rentenanwartschaft), projection = monthly pension if contributions continue, without pension adjustments (Hochrechnung), scenario_1pct and scenario_2pct = the printed monthly pension at a yearly adjustment rate of 1 percent and 2 percent, em_monthly = Rente wegen voller Erwerbsminderung, earning_points = Entgeltpunkte, regular_retirement_date = the printed start date of the Regelaltersrente} for a Renteninformation, Rentenauskunft or Standmitteilung - for a statutory pension also emit the pension row (pension_type statutory, provider, owner_person); settlement_balance {depot = depot account name if known, depot_number, depot_holder, balance = the printed cash balance, balance_date = the printed as-of date of that balance (labels: zum, Stand, Datum)} for the cash or settlement line of a depot overview (labels: Cash, Cashkonto, Verrechnungskonto, Guthaben) - NEVER output that cash line as an account. If the document is not a finance document, return [].';
interface Document { rows: JsonObject[]; balances: JsonObject[]; files_without_data: string[]; overlap_removed: number }

async function readDocument(ctx: ReadContext, { fileIds, blocks }: Photos, hint?: string): Promise<{ ok: true; document: Document } | ToolRefusal> {
  const refuse = (error: string, code = ''): ToolRefusal => ({ ok: false, error, code });
  const fail = (why: string) => refuse(`Extraction failed (${why}) - ask the user for a sharper photo, fewer files at once, or to dictate the data instead.`);
  const answer = await readWithModel(ctx, { tool: TOOL, system: SYSTEM, blocks, maxTokens: 32_000, timeoutMs: 240_000,
    ask: `Document context from the user (applies only where a file does not contradict it): ${hint || 'none'}. Extract the finance data now.` });
  if (!answer.ok) return fail(answer.error);
  const [from, to] = [answer.text.indexOf('['), answer.text.lastIndexOf(']')];
  let read: unknown;
  try { read = JSON.parse(from >= 0 && to > from ? answer.text.slice(from, to + 1) : answer.text); } catch { return fail('unparseable model output'); }
  if (!Array.isArray(read)) return fail('model did not return an array');
  const has = (type: string) => read.some((x: Raw | null) => x?.entity_type === type);
  if (has('bank_statement')) {
    return refuse('This is a bank account statement with booking lines - call tool_reconcile_bank_statement with the same file_id and more_file_ids instead (nothing was staged).', 'use_reconcile_bank_statement');
  }
  if (has('tax_assessment')) return refuse('This is a tax assessment.', 'tax_assessment');
  if (!read.length) return refuse('No finance data recognized - is this really a statement? Ask the user, then enter via chat if needed.');

  let rows = (read as (Raw | null)[]).filter((x): x is Raw => !!x && typeof x === 'object' && !!x.entity_type);
  const inFile = (n: number) => rows.filter((x) => Number(x.source_file) === n);
  const tagged = rows.some((x) => Number(x.source_file) >= 1);
  const files_without_data = tagged && fileIds.length > 1 ? fileIds.filter((_, i) => !inFile(i + 1).length) : [];
  // Überlappende Bildschirmfotos: Weg fällt nur, womit eine Datei beginnt, wenn die vorige genau damit endet. Gleiche Zeilen in einer Datei bleiben.
  const key = ({ source_file, ...x }: Raw): string => JSON.stringify(Object.keys(x).sort().map((k) => [k, x[k]]));
  let overlap_removed = 0;
  let previous = 1;
  for (let n = 2; n <= fileIds.length; n++) {
    const before = inFile(previous).map(key);
    const here = inFile(n);
    const own = here.map(key);
    let len = Math.min(before.length, own.length);
    while (len > 0 && before.slice(-len).join() !== own.slice(0, len).join()) len--;
    const twice = here.slice(0, len);
    rows = rows.filter((x) => !twice.includes(x));
    overlap_removed += len;
    if (inFile(n).length) previous = n;
  }
  if (rows.length > 200) return refuse('The files hold more than 200 entries - nothing was staged. Ask the user to send fewer files at once.', 'too_many_rows');
  // Der Geld-Stand einer Depot-Übersicht gehört zum Verrechnungskonto und kommt nicht in die Mappe.
  const isBalance = (x: Raw) => x.entity_type === 'settlement_balance';
  const balances = rows.filter(isBalance).map(({ source_file, entity_type, ...x }): JsonObject => x);
  const staged = rows.filter((x) => !isBalance(x)).map(({ source_file, ...x }): JsonObject => x);
  return staged.length || balances.length ? { ok: true, document: { rows: staged, balances, files_without_data, overlap_removed } } : fail('rows without entity_type');
}

// Reist mit den Schreib-Werten bis zum Ergebnis; das Schreiben übergeht den Schlüssel.
type Report = { batch_id: string; extracted_rows: number; balances: Json; files_without_data: string[]; overlap_removed: number };
type Batch = JsonObject & { report: Report };
type Assessment = JsonObject & { assessment_date: string | null };
const isBatch = (p: Batch | Assessment): p is Batch => 'report' in p;
const NO_CARD = { committed: 0, created: [], cancelled: false, errors: [], error_summary: '', positions_without_price: [], positions_without_asset_class: [] };

async function stageDocument(ctx: ReadContext, { rows, balances: printed, files_without_data, overlap_removed }: Document, batchId?: string): Promise<ToolRefusal | Instead | WithCard<Batch, ImportRow[]>> {
  const db = ctx.db.as('finance_rw');
  const staged = rows.length ? await db.fn('finance.fn_import_stage', { rows, batch_id: batchId ?? null, source: 'vision', chat_id: ctx.chatId }) : null;
  if (staged && staged.ok !== true) return { ok: false, error: String(staged.reason) };
  const balances = (await db.one<{ b: Json }>('SELECT finance.fn_import_balance_targets($1::uuid, $2::jsonb) AS b', [staged?.batch_id ?? null, JSON.stringify(printed)]))!.b || [];
  // Mit dem Angebot nimmt tool_reconcile_account den gedruckten Stand an, ohne nachzufragen.
  await aside(ctx, 'finance.fn_offer_balance_targets', () => db.one('SELECT finance.fn_offer_balance_targets($1::jsonb, $2) AS r', [JSON.stringify(balances), ctx.chatId]));
  const found = { extracted_rows: rows.length, balances, files_without_data, overlap_removed };
  if (!staged) return instead(async () => ({ ok: true, valid: 0, invalid: 0, errors: [], ...found }));
  const { batch_id, valid, invalid, errors } = staged as { batch_id: string; valid: number; invalid: number; errors: Json };
  if (invalid !== 0 || !(valid > 0)) return instead(async () => ({ ok: true, batch_id, valid, invalid, errors, ...found }));
  const report: Report = { batch_id, ...found };
  const batch = await prepareCommit(ctx, batch_id);
  if (batch.ok) return withCard({ batch_id, report }, batch.rows);
  const { error, errors: failed = [], error_summary = '' } = batch;
  return instead(async () => ({ ok: false, approval_card_sent: false, ...NO_CARD, message: error, errors: failed, error_summary, ...report }));
}

// ---- Steuerbescheid -----------------------------------------------------------------------------------------------
// Kennnummern und IBAN fehlen im Schema: Was nicht gelesen wird, kann nirgends landen.
const TAX_SYSTEM = 'You read a German income tax assessment (Einkommensteuerbescheid, also with Solidaritaetszuschlag and Kirchensteuer) and/or an assessment of advance payments (Vorauszahlungsbescheid) and output only printed raw values - never compute, never guess; use null or an empty value for what is not printed or not readable. '
  + 'is_tax_assessment = true only for such an assessment letter of a tax office (Finanzamt) about income tax; false for anything else (wage tax certificate / Lohnsteuerbescheinigung, tax certificate of a bank, tax return or ELSTER calculation, assessment of trade tax, property tax or vehicle tax, reminder letter). '
  + 'Never output tax numbers, identification numbers, bank details or addresses. assessment_date = the date of the letter (Bescheid vom / Datum) as YYYY-MM-DD, not the date of an earlier assessment it changes. recipients = first and last name of every person the assessment is for (both spouses for a joint assessment), without titles. German number format 1.234,56 means 1234.56. '
  + 'income_tax: present = true if the letter assesses the tax of a past year. tax_year = that year. The settlement table has columns (Einkommensteuer, Solidaritaetszuschlag, Kirchensteuer per person, Zinsen) and often a last column Insgesamt. assessed_parts = the amounts of the row of the assessed tax (Festgesetzt werden) from every single column, without Insgesamt; assessed_total = the amount of that row in the column Insgesamt, null if there is none. '
  + 'paid = one entry per printed row that reduces the tax: wage tax withheld (Abzug vom Lohn, one row per person), withheld capital gains tax, already paid (bereits getilgt / bereits gezahlt), advance payments. Take the amount of the row in the column Insgesamt; if a row has no such amount, give each of its column amounts as its own entry. All positive. Never include subtotals (verbleibende Beträge, abzurechnen) or the result row. '
  + 'refunded = the total already refunded earlier (bereits erstattet), positive, 0 if not printed. result_amount = the printed final amount, always positive: result_kind pay = still to be paid (zu wenig entrichtet, noch zu zahlen, Nachzahlung), refund = paid too much (zu viel entrichtet, Guthaben, Erstattung), zero = nothing left, unknown = not readable. due_date = the printed last day for paying the back payment (Bitte zahlen Sie spätestens am) as YYYY-MM-DD, otherwise empty. '
  + 'direct_debit = yes if the letter says the tax office collects the amount from the bank account (Einzugsermächtigung, SEPA-Lastschrift, wird abgebucht), no if it asks to transfer it, unknown otherwise. For a refund use unknown. '
  + 'prepayment: present = true if the letter sets advance payments (Vorauszahlungen) for current or coming quarters. dates = one entry per single due date. A row that names a year or several days (e.g. für 2027 jeweils zum 10.03., 10.06., 10.09., 10.12.) stands for one entry per day, each with the amounts of that row. Go through every printed row, none may be missing. For each entry: date as YYYY-MM-DD, parts = the column amounts (Einkommensteuer, Solidaritaetszuschlag, Kirchensteuer) without the sum, total = the printed sum, null if none. ongoing = only the row without an end, the amount that applies from then on for each quarter (ab 2028 jeweils zum 10.03., 10.06., 10.09., 10.12.); rows for the time before it belong to dates even if the amount is the same: from_date = the first of these days in the first year it applies, parts and total as above; from_date empty if not printed. Advance payments that were already paid for the past year belong to income_tax.paid, not here. '
  + 'Several files may come together, labelled File 1 of N and so on: usually the pages of one letter - read them as one. groups = the file numbers per letter, e.g. [[1,2,3]] for three pages of one letter or [[1],[2]] for two different letters; an income tax assessment and the advance payment assessment of the same day for the same people count as one letter. One file: [[1]].';
const [string, number, numberOrNull, boolean] = [{ type: 'string' }, { type: 'number' }, { type: ['number', 'null'] }, { type: 'boolean' }];
const list = (items: JsonObject): JsonObject => ({ type: 'array', items });
const direct_debit = { type: 'string', enum: ['yes', 'no', 'unknown'] };
const TAX_SCHEMA = strict({
  groups: list(list({ type: 'integer' })), is_tax_assessment: boolean, assessment_date: string, recipients: list(string),
  income_tax: strict({
    present: boolean, tax_year: { type: 'integer' }, assessed_parts: list(number), assessed_total: numberOrNull, paid: list(number), refunded: number, result_amount: numberOrNull,
    result_kind: { type: 'string', enum: ['pay', 'refund', 'zero', 'unknown'] }, due_date: string, direct_debit,
  }),
  prepayment: strict({
    present: boolean, dates: list(strict({ date: string, parts: list(number), total: numberOrNull })), ongoing: strict({ from_date: string, parts: list(number), total: numberOrNull }), direct_debit,
  }),
});

// Unlesbares wird null, dann fragt die Datenbank nach.
const amount = (v: unknown): number | null => (typeof v === 'number' && Number.isFinite(v) ? Math.round(v * 100) / 100 : null);
const amounts = (v: unknown): number[] => (Array.isArray(v) ? v : []).map(amount).filter((x) => x !== null);
function day(v: unknown): string | null {
  const text = typeof v === 'string' ? v.trim() : '';
  const at = new Date(`${text}T00:00:00Z`);
  return /^20\d\d-\d\d-\d\d$/.test(text) && !Number.isNaN(at.getTime()) && at.toISOString().slice(0, 10) === text ? text : null;
}

async function taxGate(ctx: ReadContext, { fileIds, blocks }: Photos, i: { doc_hint?: string; person?: string; account_name?: string; replace_payment?: string }): Promise<ToolRefusal | WithCard<Assessment, null>> {
  const refuse = (code: string, error: string, groups: string[][] = []): ToolRefusal & { groups: string[][] } => ({ ok: false, code, error, groups });
  const again = 'The tax assessment could not be read - ask the user for the PDF or a sharper photo of all pages.';
  const answer = await readWithModel(ctx, { tool: TOOL, system: TAX_SYSTEM, blocks, maxTokens: 16_000, timeoutMs: 240_000, outputSchema: TAX_SCHEMA,
    ask: `Context from the user (a correction the user gives for a printed value applies): ${i.doc_hint || 'none'}. Read the printed values of this tax assessment now.` });
  if (!answer.ok) return refuse('unreadable', `${again} (${answer.error})`);
  let s: Raw | null;
  try { s = JSON.parse(answer.text) as Raw | null; } catch { return refuse('unreadable', again); }
  const groups = groupsOf(s?.groups, fileIds);
  if (groups.length > 1) {
    return refuse('several_documents', 'These files are different letters - nothing was saved. Call this tool once per entry of groups, one after the other: file_id = the first id of the group, more_file_ids = its other ids.', groups);
  }
  const tax = s?.income_tax?.present ? s.income_tax as Raw : null;
  const pre = s?.prepayment?.present ? s.prepayment as Raw : null;
  if (s?.is_tax_assessment !== true || !(tax || pre)) {
    return refuse('not_a_tax_assessment', 'This is not an income tax assessment or an assessment of advance payments - nothing was saved. Other tax letters (wage tax certificate, tax certificate of a bank, trade or property tax) are not read; a single payment from them can be entered with tool_create_recurring_payment.');
  }
  const from_date = day(pre?.ongoing?.from_date);
  return withCard<Assessment, null>({
    chat_id: ctx.chatId, person: i.person, account_name: i.account_name, replace_payment: i.replace_payment, assessment_date: day(s.assessment_date),
    recipients: (Array.isArray(s.recipients) ? s.recipients : []).filter((x: unknown): x is string => typeof x === 'string' && x.trim() !== '').map((x: string) => x.trim()),
    income_tax: tax && {
      tax_year: Number.isInteger(tax.tax_year) && tax.tax_year > 2000 && tax.tax_year < 2100 ? tax.tax_year : null, assessed: { parts: amounts(tax.assessed_parts), total: amount(tax.assessed_total) },
      paid: amounts(tax.paid).map(Math.abs), refunded: Math.abs(amount(tax.refunded) || 0), result_amount: amount(tax.result_amount), result_kind: tax.result_kind, due_date: day(tax.due_date), direct_debit: tax.direct_debit,
    },
    prepayment: pre && {
      dates: (Array.isArray(pre.dates) ? pre.dates as Raw[] : []).map((d) => ({ date: day(d.date), parts: amounts(d.parts), total: amount(d.total) })),
      ongoing: from_date ? { from_date, parts: amounts(pre.ongoing.parts), total: amount(pre.ongoing.total) } : null, direct_debit: pre.direct_debit,
    },
  }, null, { fn: TAX, action: 'the tax assessment import (nothing was saved)' });
}

export default defineWriteTool({
  description: 'BULK IMPORT vision path — extract finance data from a PHOTO or PDF the user sent (Depotauszug, Versicherungspolice, Renteninformation/Standmitteilung, a document to set up NEW accounts) or a TAX ASSESSMENT (below). A bank account statement with booking lines (Kontoauszug, credit card statement) goes to tool_reconcile_bank_statement instead. Call this when the task contains an [attachment file_id=... type=photo|document] marker; pass that file_id verbatim. The marker\'s ext names the file type: ext=csv, ext=xlsx or ext=xls is a bank export file -> call tool_import_bank_export directly, never this tool first (the section Bank export file in this message names its bank and account). If the kind of a photo or PDF is unclear (e.g. no caption), call THIS tool first instead of asking - it recognises a bank statement and answers code=use_reconcile_bank_statement (then call tool_reconcile_bank_statement with the same file_id and more_file_ids). Several photos or PDFs in one message: pass ALL of them in ONE call, file_id = the first, more_file_ids = the others; files_without_data in the result names a file that held nothing usable - say so; overlap_removed above 0 = that many rows repeated at the edge of overlapping screenshots and were left out - say so in half a sentence. doc_hint = one sentence of context from the user (e.g. "Depotauszug Trade Republic, Depot heisst Testbroker Depot"). The tool stages the printed values. If ALL rows are valid, it sends the approval card itself (tool_commit_import runs inside it) and returns its outcome with approval_card_sent=true: ok:true + committed = the user already approved and everything is written (report it as done; do NOT call tool_commit_import again); cancelled:true = the user cancelled (the staging stays; ask what to change, fix via tool_update_staging_row, then tool_commit_import). If some rows are invalid, no card is sent: the result has batch_id + valid/invalid + errors -> relay the invalid rows, fix via tool_update_staging_row, then tool_commit_import. Each row error carries row = the values read (name, isin, shares, depot, ...): use them, never ask the user for a value that is in row. PURCHASE PRICE MISSING (an asset overview prints only the current price): ask ONCE for all affected positions together, each by name and number of shares, for its purchase price per unit OR its total purchase value; set it raw as the user says it via tool_update_staging_row (price_per_share or cost_basis_total; to replace a price already in the row with a total, also send price_per_share: null), then tool_commit_import. DEPOT MISMATCH (the error names a printed depot number or holder): ask which depot the document belongs to, then set depot via tool_update_staging_row. If that depot does not exist yet, add it to THIS batch (tool_import_stage_rows with this batch_id: an account row with account_type stocks_depot, settlement_account, owner_person and the printed depot number as account_number) instead of creating it separately, and point the positions to it; when you tell the user, say whether its settlement account already exists or is created with the import. Before the card a dry run of the write checks every row; if it fails, approval_card_sent=false and errors/error_summary name the row and the problem (no card was sent) -> relay them in plain words, fix via tool_update_staging_row, then tool_commit_import. CASH BALANCE of a depot overview (the settlement cash line) is never staged; it comes back in balances[] (account_name, balance, balance_date, balance_before, difference, skip_count): for each entry with ok:true and a difference other than 0, call tool_reconcile_account(account_name, confirmed_balance = balance, reconciliation_date = balance_date) - after the import card if there is one, otherwise right away; it shows its own card. A difference of 0 needs no call (say the balance matches). An entry with ok:false: relay its error in plain words. Never ask in text to confirm extracted values - the card is the review. TAX ASSESSMENT (Einkommensteuerbescheid, Vorauszahlungsbescheid): the tool checks the figures, shows its own card and plans back payment, refund and advance payments, replacing earlier ones - never enter payments of this letter with other tools, no tax advice. ok:true with tax_assessment_id -> relay tell_user, add nothing to it. ok:false -> do what error says; if it asks, call again with the same file_ids and person, account_name or replace_payment. Questions on a saved one (objection_deadline = Einspruchsfrist): finance.tax_assessment_overview.',
  confidential: true,
  fields: {
    file_id: { type: 'string', required: true, description: 'Telegram file_id from the [attachment ...] marker in the task' },
    more_file_ids: { type: 'string', description: 'When several photos or PDFs came together: the file_ids of the other markers, comma separated; empty for one file' },
    doc_hint: { type: 'string', description: 'Short user context about the document (type, bank, which depot/pension it belongs to)' },
    batch_id: { type: 'string', description: 'Existing batch UUID to add the rows to. Empty = new batch.' },
    person: { type: 'string', description: 'Tax assessment only, after the tool asked: first name, or joint' },
    account_name: { type: 'string', description: 'Tax assessment only, after the tool asked: account the tax is paid from' },
    replace_payment: { type: 'string', description: 'Tax assessment only, after the tool asked: payment it replaces, or none' },
  },
  action: COMMIT_ACTION,
  write: commitWrite,
  alsoWrites: [TAX],
  async params(i, ctx): Promise<ToolRefusal | Instead | WithCard<Batch | Assessment, ImportRow[] | null>> {
    const photos = await readPhotos(ctx, i);
    if (!photos.ok) return photos;
    // Antwort auf eine Rückfrage zum Steuerbescheid: Es ist schon klar, was das Dokument ist.
    if (i.person || i.account_name || i.replace_payment) return taxGate(ctx, photos, i);
    const read = await readDocument(ctx, photos, i.doc_hint);
    if (read.ok) return stageDocument(ctx, read.document, i.batch_id);
    return read.code === 'tax_assessment' ? taxGate(ctx, photos, i) : read;
  },
  card: (p, preview, rows) => (rows ? commitCard(rows) : {
    title: p.income_tax ? 'finance.hitl.import_tax_assessment' : 'finance.hitl.import_tax_prepayment', card_kind: 'create', approve_key: 'finance.hitl.btn_take_over',
    lines: (preview.card_lines ?? []) as unknown as CardLine[],
  }),
  cancel: { extra: ({ params: p }) => (isBatch(p) ? { approval_card_sent: true, ...NO_CARD, cancelled: true, ...p.report } : {}) },
  rejected: (r, p) => (isBatch(p) ? { ok: false, approval_card_sent: true, ...NO_CARD, message: failure(r), ...p.report } : { ok: false, error: r.reason }),
  result(r, p) {
    if (!isBatch(p)) return { tax_assessment_id: r.tax_assessment_id, tell_user: r.tell_user, new_payment_ids: ((r.payments ?? []) as JsonObject[]).map((x) => x.recurring_payment_id!) };
    return { approval_card_sent: true, committed: r.committed, created: r.created, cancelled: false, message: '', errors: [], error_summary: '', ...p.report };
  },
  after: async (p, r, ctx) => (isBatch(p) ? commitAfter(r, ctx) : undefined),
});
