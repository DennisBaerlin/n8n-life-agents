// Finanzen: Löschen, Anlageklassen, Sammel-Import und Einrichtung. Karte und Absage wie im letzten n8n-Ablauf (fixtures/shipped/finance_small.json), danach der gespeicherte Stand.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { after, before, test } from 'node:test';
import type { Db, FnName, JsonObject, Queryable } from '../src/types.ts';
import { OWNER, PARTNER, REPO, seedRegistries } from './helpers.ts';
import { toolBench } from './tool_bench.ts';
import type { ToolBench } from './tool_bench.ts';

let b: ToolBench;
// In jeder Tabelle: „Weg“ mit allen Angaben, „Karg“ nur mit den nötigsten, „Doppelt“ zweimal, „Belegt“ mit Verweisen darauf.
before(async () => {
  b = await toolBench('finance', 'finance', { shipped: 'finance_small' });
  await seedRegistries(b.admin, 'finance');
  await b.admin.many("INSERT INTO finance.currencies (code) VALUES ('USD') ON CONFLICT DO NOTHING");
  await b.admin.many(`INSERT INTO finance.accounts (name, account_type, bank, currency, status) VALUES
    ('Weg', 'cash', 'Lindenbank', 'USD', 'closed'), ('Karg', 'cash', NULL, 'EUR', 'active'), ('Doppelt', 'cash', NULL, 'EUR', 'active'), ('Doppelt', 'p2p', NULL, 'EUR', 'active'), ('Belegt', 'cash', NULL, 'EUR', 'active')`);
  await b.admin.many("INSERT INTO finance.accounts (name, account_type, settlement_account_id) SELECT 'Depot', 'stocks_depot', id FROM finance.accounts WHERE name = 'Belegt'");
  await b.admin.many(`INSERT INTO finance.real_estate (name, current_value, owner_person_id, status) VALUES
    ('Weg', 250000.5, 'kern_lena', 'sold'), ('Karg', NULL, NULL, 'active'), ('Doppelt', 1, NULL, 'active'), ('Doppelt', 2, NULL, 'active'), ('Belegt', 1, NULL, 'active')`);
  const debit = (await b.admin.one<{ id: number }>("SELECT id FROM finance.accounts WHERE name = 'Belegt'"))!.id;
  for (const [i, name] of ['Weg', 'Karg', 'Doppelt', 'Doppelt', 'Belegt'].entries()) {
    const loan = await b.admin.fn('finance.fn_create_loan', { name: `Kredit ${i}`, original_amount: '10000', current_balance: '8000', disbursement_date: 'today', interest_rate: '3', debit_account_id: debit,
      ...(name === 'Karg' ? {} : { lender: 'Musterbank', monthly_annuity: '250', schedule_day_of_month: '1', first_payment_date: 'today' }) });
    assert.equal(loan.ok, true, JSON.stringify(loan));
    if (name === 'Belegt') {
      await b.admin.many("UPDATE finance.loans SET real_estate_id = (SELECT id FROM finance.real_estate WHERE name = 'Belegt') WHERE id = $1", [loan.loan_id]);
      const paid = await b.admin.fn('finance.fn_book_loan_payment', { loan_id: loan.loan_id, loan_account_id: loan.loan_account_id, debit_account_id: debit, payment_amount: '250', payment_date: 'today' });
      assert.equal(paid.ok, true, JSON.stringify(paid));
    }
    await b.admin.many('UPDATE finance.loans SET name = $2 WHERE id = $1', [loan.loan_id, name]);
  }
  await b.admin.many(`INSERT INTO finance.depot_holdings (account_id, isin, symbol, name, asset_class) SELECT id, isin, symbol, n, cls FROM finance.accounts,
    (VALUES ('IE00BK5BQT80', 'WEG', 'Welt-Fonds', NULL), (NULL, 'KARG', '', NULL), ('IE00B5BMR087', 'BELEGT', 'Index-Fonds', 'alt')) h(isin, symbol, n, cls) WHERE name = 'Depot'`);
  await b.admin.many(`INSERT INTO finance.transactions (account_id, amount, transaction_date, category, holding_id, shares, order_fee, description)
    SELECT $1, -101, current_date, 'buy', id, 2, 1, 'Kauf' FROM finance.depot_holdings WHERE symbol = 'BELEGT'`, [debit]);
});
after(async () => { await b?.drop(); });

// Was die fn selbst ablehnt, kommt vor der Karte zurück: Grund, Kürzel und Kandidaten unverändert.
async function sameAsFn(tool: string, input: JsonObject, fn: FnName, params: JsonObject = input): Promise<void> {
  const r = await b.admin.fn(fn, params);
  assert.equal(r.ok, false);
  assert.deepEqual(await b.result(tool, input), { ok: false, card_sent: false, error: r.reason, code: r.code ?? '', candidates: r.candidates ?? [] }, `${tool} ${JSON.stringify(input)}`);
}

// ---- Löschen ------------------------------------------------------------------------------------------------------
for (const [tool, field, table, node, ids] of [
  ['delete_account', 'account_name', 'accounts', 'Account not found', 'id AS account_id'],
  ['delete_loan', 'loan_name', 'loans', 'Loan not found', 'id AS loan_id, loan_account_id'],
  ['delete_real_estate', 'real_estate_name', 'real_estate', 'Property not found', 'id AS real_estate_id'],
] as const) test(`${tool}: Karte wie in n8n; nach dem Ja fehlt genau dieser Eintrag`, async () => {
  const fn: FnName = `finance.fn_${tool}`;
  const rows = (name: string) => b.admin.many<JsonObject>(`SELECT ${ids} FROM finance.${table} WHERE name = $1`, [name]);
  const all = async () => (await b.admin.many<{ name: string }>(`SELECT name FROM finance.${table} WHERE name IN ('Weg', 'Karg', 'Doppelt', 'Belegt') ORDER BY name`)).map((r) => r.name);
  await b.sameRefusal(tool, { [field]: 'Nirgendwo' }, node);
  await sameAsFn(tool, { [field]: 'Doppelt' }, fn);
  await sameAsFn(tool, { [field]: 'Belegt' }, fn);

  const least = await b.sameCard(tool, { [field]: 'Karg' });
  const parked = await b.sameCard(tool, { [field]: 'Weg' });
  assert.deepEqual(await all(), ['Belegt', 'Doppelt', 'Doppelt', 'Karg', 'Weg'], 'vor dem Ja ist nichts gelöscht');
  const [gone] = await rows('Weg');
  assert.deepEqual(await b.commit(parked), { ok: true, action: 'deleted', ...gone });
  assert.deepEqual(await all(), ['Belegt', 'Doppelt', 'Doppelt', 'Karg']);

  // Zwischen Karte und Ja schon gelöscht: eine Absage der Datenbank, kein Alarm.
  assert.equal((await b.admin.fn(fn, { [field]: 'Karg' })).ok, true);
  const late = await b.commit(least);
  assert.deepEqual([late.ok, String(late.reason).endsWith('"Karg" not found - ask the user for the exact name.')], [false, true]);
  assert.deepEqual(b.alerts, []);
});

test('delete_holding: Position nach Symbol oder ISIN; mit Käufen keine Karte, nach dem Ja fehlt genau diese Position', async () => {
  const symbols = async () => (await b.admin.many<{ symbol: string }>('SELECT symbol FROM finance.depot_holdings ORDER BY symbol')).map((r) => r.symbol);
  const idOf = async (symbol: string) => (await b.admin.one<{ id: number }>('SELECT id FROM finance.depot_holdings WHERE symbol = $1', [symbol]))!.id;
  for (const input of [{ depot_name: 'Nirgendwo', position: 'WEG' }, { depot_name: 'Depot', position: 'NICHTS' }]) {
    const [error, code, candidates] = await b.recorded(`delete_holding: Holding not found, ${input.depot_name}`, () => {
      const shipped = b.shipped('delete_holding', input);
      return Promise.all(['error', 'code', 'candidates'].map((f) => shipped('Holding not found', f)));
    });
    assert.ok(code);
    assert.deepEqual(await b.result('delete_holding', input), { ok: false, error, code, candidates });
  }
  await sameAsFn('delete_holding', { depot_name: 'Depot', position: 'BELEGT' }, 'finance.fn_delete_holding', { holding_id: await idOf('BELEGT') });

  // Zwischen Suchen und Lesen verschwunden.
  const lost = (real: Queryable): Queryable => ({ ...real, fn: async <T>() => ({ ok: true, holding_id: 0, symbol: 'WEG' }) as T });
  const db: Db = { ...b.db, as: (role) => lost(b.db.as(role)) };
  await b.sameRefusal('delete_holding', { depot_name: 'Depot', position: 'WEG' }, 'Holding gone', await b.context(OWNER, { db }));

  await b.sameCard('delete_holding', { depot_name: 'Depot', position: 'karg' });
  const parked = await b.sameCard('delete_holding', { depot_name: 'Depot', position: 'IE00BK5BQT80' });
  assert.deepEqual(await symbols(), ['BELEGT', 'KARG', 'WEG']);
  const holding_id = await idOf('WEG');
  assert.deepEqual(await b.commit(parked), { ok: true, action: 'deleted', holding_id });
  assert.deepEqual(await symbols(), ['BELEGT', 'KARG']);
  assert.deepEqual(b.alerts, []);
});

// ---- Anlageklassen ------------------------------------------------------------------------------------------------
test('set_asset_classes: eine Karte für alle Positionen; eine falsche Zeile oder kaputtes JSON verhindert sie', async () => {
  await b.admin.many("INSERT INTO finance.depot_holdings (account_id, symbol, name) SELECT id, s, s FROM finance.accounts, unnest(ARRAY['NEU', 'KIND']) s WHERE name = 'Depot'");
  const row = (position: string, asset_class: string) => ({ depot_name: 'Depot', position, asset_class });
  const good = [row('NEU', 'welt'), row('IE00B5BMR087', 'sp500'), row('KIND', 'outside_plan')];
  const bad = [...good, row('NICHTS', 'welt')];
  await sameAsFn('set_asset_classes', { assignments: JSON.stringify(bad) }, 'finance.fn_set_asset_classes', { assignments: bad });
  await sameAsFn('set_asset_classes', { assignments: '[{' }, 'finance.fn_set_asset_classes', { assignments: '__invalid_json__' });

  const parked = await b.sameCard('set_asset_classes', { assignments: JSON.stringify(good) });
  const stored = () => b.admin.many("SELECT symbol, asset_class FROM finance.depot_holdings WHERE symbol IN ('NEU', 'BELEGT', 'KIND') ORDER BY symbol");
  assert.deepEqual(await stored(), [{ symbol: 'BELEGT', asset_class: 'alt' }, { symbol: 'KIND', asset_class: null }, { symbol: 'NEU', asset_class: null }], 'vor dem Ja ist nichts gespeichert');
  const r = await b.commit(parked);
  assert.deepEqual([r.ok, r.count, (r.updated as JsonObject[]).map((u) => [u.name, u.asset_class_before, u.asset_class])],
    [true, 3, [['NEU', null, 'welt'], ['Index-Fonds', 'alt', 'sp500'], ['KIND', null, 'outside_plan']]]);
  assert.deepEqual(await stored(), [{ symbol: 'BELEGT', asset_class: 'sp500' }, { symbol: 'KIND', asset_class: 'outside_plan' }, { symbol: 'NEU', asset_class: 'welt' }]);
  assert.deepEqual(b.alerts, []);
});

// ---- Sammel-Import ------------------------------------------------------------------------------------------------
test('import_stage_rows und update_staging_row: nur Werte aus der Nachricht, „ich“ ist die schreibende Person, Kaputtes lehnt die Datenbank ab', async () => {
  const says = (task: string, chat = OWNER) => b.context(chat, { task });
  const stage = (rows: JsonObject[]) => ({ rows: JSON.stringify(rows) });
  const giro = { entity_type: 'account', name: 'Giro Nord', account_type: 'cash', opening_balance: '1.250,50', owner_person: 'ich' };
  const first = await b.result('import_stage_rows', stage([giro, { ...giro, name: 'Sparen Nord', opening_balance: '300' }]), await says('Giro Nord 1.250,50 Euro, Sparen Nord 300 Euro, beide von mir', PARTNER));
  const drawn = String(first.batch_id);
  assert.deepEqual(first, { ok: true, batch_id: drawn, staged: 2, total: 2, valid: 2, invalid: 0, errors: [] });
  // Ab hier eine feste Nummer: Sie steht in den Eingaben und damit im Schlüssel der Sollwerte.
  const batch_id = '00000000-0000-4000-8000-000000000001';
  await b.admin.many('UPDATE finance.import_staging SET batch_id = $1 WHERE batch_id = $2', [batch_id, drawn]);
  const rows = () => b.admin.many("SELECT row_no, source, payload->>'owner_person' AS who, payload->>'opening_balance' AS balance FROM finance.import_staging WHERE batch_id = $1 ORDER BY row_no", [batch_id]);
  assert.deepEqual(await rows(), [{ row_no: 1, source: 'chat', who: 'Lena Beispiel', balance: '1250.50' }, { row_no: 2, source: 'chat', who: 'Lena Beispiel', balance: '300' }]);

  // Derselbe Stapel wächst; ein Fehler in einer Zeile ist keine Absage.
  const more = await b.result('import_stage_rows', { ...stage([{ entity_type: 'real_estate' }]), batch_id });
  assert.deepEqual([more.ok, more.batch_id, more.staged, more.total, more.valid, more.invalid, (more.errors as JsonObject[]).map((e) => e.row_no)], [true, batch_id, 1, 3, 2, 1, [3]]);

  const update = async (input: JsonObject, task = 'x') => JSON.parse(JSON.stringify(await b.result('update_staging_row', { batch_id, ...input }, await says(task)))) as JsonObject;
  assert.deepEqual(await update({ row_no: '3', delete_row: 'true' }), { ok: true, deleted_row: 3, valid: 2, invalid: 0 });
  assert.deepEqual(await update({ row_no: '1', payload_merge: '{"opening_balance":"1.300,75"}' }, 'Giro Nord: Saldo 1.300,75'), { ok: true, row_no: 1, status: 'valid', validation_error: null, valid: 2, invalid: 0 });
  assert.equal((await rows())[0]!.balance, '1300.75');
  // Ein Wert aus einem Dokument dieses Chats gilt auch ohne Nennung.
  await b.admin.fn('finance.fn_offer_user_value' as FnName, { chat_id: String(OWNER), batch_id, amount: 1400, origin: 'statement' });
  assert.equal((await update({ row_no: '1', payload_merge: '{"opening_balance":"1400"}' })).ok, true);

  const before = await rows();
  for (const input of [{ rows: '[{' }, stage([{ entity_type: 'boat' }]), stage([giro]), { ...stage([giro]), batch_id: 'x' }]) await b.sameRefusal('import_stage_rows', input, 'Stage failed');
  for (const input of [{ batch_id: 'x', row_no: '1' }, { batch_id, row_no: 'eins' }, { batch_id, row_no: '99', delete_row: 'true' }, { batch_id, row_no: '1' }, { batch_id, row_no: '1', delete_row: 'ja' },
    { batch_id, row_no: '1', payload_merge: '{"opening_balance":' }, { batch_id, row_no: '1', payload_merge: '{"opening_balance":"77"}' }]) await b.sameRefusal('update_staging_row', input, 'Update failed');
  assert.deepEqual(await rows(), before);
  assert.deepEqual([b.alerts, b.sent], [[], []]);
  // Der Stapel kann Zeilen aus einem Dokument tragen: Kein Schritt hält mehr als den Ausgang.
  assert.deepEqual(await b.admin.many(`SELECT DISTINCT name, k FROM agent.run_steps, jsonb_object_keys(content) k WHERE kind = 'write_finished' AND k NOT IN ('ok', 'code')
    AND name IN ('finance:import_stage_rows', 'finance:update_staging_row')`), []);
});

// ---- Einrichtung --------------------------------------------------------------------------------------------------
test('set_onboarding_section: nennt genau die Abschnitte aus sections.json; nur der Owner, der letzte schließt den Bereich', async () => {
  const keys = (JSON.parse(readFileSync(join(REPO, 'packages/finance/onboarding/sections.json'), 'utf8')) as { key: string }[]).map((s) => s.key);
  const { description, fields } = b.tool('set_onboarding_section').def;
  assert.deepEqual([/section_key is one of: ([a-z_, ]+)\./.exec(description)?.[1], fields.section_key?.description], [keys.join(', '), `One of: ${keys.join(', ')}`]);
  const mark = (section_key: string, chat = OWNER) => b.result('set_onboarding_section', { section_key, status: 'completed' }, chat);
  const refused = await mark(keys[0]!, PARTNER);
  assert.deepEqual([refused.ok, String(refused.reason).startsWith(`Only the household owner can change the shared finance setup step "${keys[0]}".`)], [false, true]);
  for (const key of keys) assert.deepEqual(await mark(key), { ok: true, section_key: key, status: 'completed', onboarding_complete: key === keys.at(-1) });
});
