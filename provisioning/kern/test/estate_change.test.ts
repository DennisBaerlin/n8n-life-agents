// Ändern und Löschen im Nachlass-Register: Karte wie im letzten n8n-Ablauf (fixtures/shipped/estate_change.json), danach der gespeicherte Stand.
import assert from 'node:assert/strict';
import { after, before, test } from 'node:test';
import type { JsonObject } from '../src/types.ts';
import { OWNER } from './helpers.ts';
import { toolBench } from './tool_bench.ts';
import type { ToolBench } from './tool_bench.ts';

let b: ToolBench;
before(async () => {
  b = await toolBench('estate', 'estate_advisor', { shipped: 'estate_change' });
  // Je Register ein eindeutiger Name und zwei Namen, die es doppelt gibt: „Doppelt“ wird geändert, „Weg“ gelöscht.
  for (const [table, name, kind, values] of [
    ['provider_contracts', 'provider', 'category', ['utilities', 'telecom']], ['contacts', 'name', 'role', ['lawyer', 'landlord']],
    ['special_assets', 'description', 'asset_type', ['vehicle', 'firearm']], ['storage_places', 'name', 'kind', ['safe', 'other']],
    ['digital_accounts', 'provider', 'username', ['erika', 'lena']],
  ] as const) {
    const [columns, extra] = table === 'digital_accounts' ? [', category', ", 'cloud'"] : ['', ''];
    await b.admin.many(`INSERT INTO estate.${table} (${name}, ${kind}${columns}) SELECT n, k${extra} FROM unnest(ARRAY['Doppelt', 'Weg']) n, unnest($1::text[]) k UNION ALL SELECT 'Einzeln', $2${extra}`, [values, values[0]]);
  }
});
after(async () => { await b?.drop(); });

const row = (table: string, where: string) => b.admin.one<{ r: JsonObject }>(`SELECT to_jsonb(t) - '{scope,person_id,owner_person_id,finance_recurring_payment_id,last_reviewed_at,created_at,updated_at}'::text[] AS r FROM estate.${table} t WHERE ${where}`);

// Eingabe nur mit Pflichtfeldern, Eingabe mit allen Feldern, danach die Zeile; result = Rückgabe-Feld mit ihrer Nummer oder die Rückgabe selbst. Die Großschreibung prüft, dass Karte und Datenbank dasselbe lesen.
const SETS: { tool: string; least: JsonObject; full: JsonObject; table: string; where: string; stored: JsonObject; result: string | JsonObject }[] = [
  { tool: 'set_provider_contract', least: { provider: 'Einzeln' }, table: 'provider_contracts', where: "provider = 'Musterstrom'", result: 'provider_contract_id',
    full: { provider: 'Doppelt', category: 'utilities', new_provider: 'Musterstrom', new_category: 'housing', customer_no: 'K-1', contract_no: 'V-2', contact_info: 'Portal', death_action: 'cancel', notes: 'Notiz' },
    stored: { provider: 'Musterstrom', category: 'housing', customer_no: 'K-1', contract_no: 'V-2', contact_info: 'Portal', death_action: 'cancel', notes: 'Notiz' } },
  { tool: 'set_digital_account', least: { provider: 'Einzeln' }, table: 'digital_accounts', where: "provider = 'Musterboerse'", result: 'digital_account_id',
    full: { provider: 'Doppelt', username: 'erika', new_provider: 'Musterboerse', new_username: 'erika2', new_category: 'crypto', is_key_account: 'Yes', desired_action: 'transfer',
      access_path: 'Ordner', legacy_contact_status: 'configured', twofa_hint: 'Schublade', seed_backup_location: 'Tresor', notes: 'Notiz' },
    stored: { provider: 'Musterboerse', username: 'erika2', category: 'crypto', is_key_account: true, desired_action: 'transfer', access_path: 'Ordner', legacy_contact_status: 'configured',
      twofa_hint: 'Schublade', seed_backup_location: 'Tresor', notes: 'Notiz' } },
  { tool: 'set_contact', least: { name: 'Einzeln' }, table: 'contacts', where: "name = 'Kanzlei Muster'", result: 'contact_id',
    full: { name: 'Doppelt', role: 'lawyer', new_name: 'Kanzlei Muster', new_role: 'tax_advisor', organization: 'Muster GbR', phone: '0000', email: 'kanzlei@example.com', address: 'Musterweg 1', notes: 'Notiz' },
    stored: { name: 'Kanzlei Muster', role: 'tax_advisor', organization: 'Muster GbR', phone: '0000', email: 'kanzlei@example.com', address: 'Musterweg 1', notes: 'Notiz' } },
  { tool: 'set_storage_place', least: { name: 'Einzeln' }, table: 'storage_places', where: "name = 'Mappe'", result: 'storage_place_id',
    full: { name: 'Einzeln', new_name: 'Mappe', new_kind: 'safe', location: 'Keller', access_hint: 'Lena fragen', notes: 'Notiz' },
    stored: { name: 'Mappe', kind: 'safe', location: 'Keller', access_hint: 'Lena fragen', notes: 'Notiz' } },
  { tool: 'set_person_record', least: { person: 'ich' }, table: 'person_records', where: "person_id = 'kern_lena'", result: { person_id: 'kern_lena', created: true },
    full: { person: 'Lena', tax_id: '12 345 678 901', pension_insurance_no: '12345678 a 123', health_insurance_type: 'GKV', health_insurance_name: 'Musterkasse', health_insurance_no: 'M-1', employer: 'Musterfirma',
      certificates_location: 'Ordner', notes: 'Notiz' },
    stored: { tax_id: '12345678901', pension_insurance_no: '12345678A123', health_insurance_type: 'gkv', health_insurance_name: 'Musterkasse', health_insurance_no: 'M-1', employer: 'Musterfirma',
      certificates_location: 'Ordner', notes: 'Notiz' } },
  { tool: 'set_funeral_preferences', least: { person: 'ich' }, table: 'funeral_preferences', where: "person_id = 'kern_lena'", result: { person_id: 'kern_lena', created: true },
    full: { person: 'Lena', burial_type: 'Seebestattung', has_prepaid_contract: 'Ja', prepaid_contract_provider: 'Musterhaus', wishes: 'Musik' },
    stored: { burial_type: 'seebestattung', has_prepaid_contract: true, prepaid_contract_provider: 'Musterhaus', wishes: 'Musik' } },
  { tool: 'set_system_profile', least: {}, table: 'system_profile', where: 'true', result: { created: true },
    full: { backup_key_location: 'Umschlag im Tresor', system_location: 'Keller', admin_access: 'Lena', restore_hint: 'Ordner', notes: 'Notiz' },
    stored: { backup_key_location: 'Umschlag im Tresor', system_location: 'Keller', admin_access: 'Lena', restore_hint: 'Ordner', notes: 'Notiz' } },
];

test('Nicht eindeutig oder unbekannt: dieselbe Absage wie n8n, keine Karte', async () => {
  for (const [tool, input, node] of [
    ['set_provider_contract', { provider: 'Weg' }, 'Contract ambiguous'], ['delete_provider_contract', { provider: 'Weg' }, 'Contract ambiguous'],
    ['set_digital_account', { provider: 'Weg' }, 'Account ambiguous'], ['delete_digital_account', { provider: 'Weg' }, 'Account ambiguous'],
    ['set_contact', { name: 'Weg' }, 'Contact ambiguous'], ['delete_contact', { name: 'Weg' }, 'Contact ambiguous'],
    ['delete_special_asset', { description: 'Weg' }, 'Asset ambiguous'],
    ['set_storage_place', { name: 'Weg' }, 'Place ambiguous'], ['set_storage_place', { name: 'Nirgendwo' }, 'Place ambiguous'],
    ['set_person_record', { person: 'Unbekannt' }, 'Person unresolved'], ['set_funeral_preferences', { person: 'Unbekannt' }, 'Person unresolved'],
  ] as const) await b.sameRefusal(tool, input, node);
});

for (const c of SETS) test(`${c.tool}: Karte wie in n8n; nach dem Ja steht genau das im Register`, async () => {
  const least = await b.sameCard(c.tool, c.least);
  assert.equal(least.request.tier, 'owner_approval');
  const parked = await b.sameCard(c.tool, c.full);
  assert.equal(await row(c.table, c.where), null, 'vor dem Ja ist nichts gespeichert');
  const result = await b.commit(parked);
  const { id, ...stored } = (await row(c.table, c.where))!.r;
  assert.deepEqual(stored, c.stored);
  assert.deepEqual(result, { ok: true, ...(typeof c.result === 'string' ? { [c.result]: id } : c.result) });
});

for (const [tool, table, name, filter, value, id] of [
  ['delete_provider_contract', 'provider_contracts', 'provider', 'category', 'utilities', 'provider_contract_id'],
  ['delete_digital_account', 'digital_accounts', 'provider', 'username', 'erika', 'digital_account_id'],
  ['delete_contact', 'contacts', 'name', 'role', 'lawyer', 'contact_id'],
  ['delete_special_asset', 'special_assets', 'description', 'asset_type', 'vehicle', 'special_asset_id'],
] as const) test(`${tool}: Karte wie in n8n; nach dem Ja fehlt genau dieser Eintrag`, async () => {
  const left = async (entry: string) => (await b.admin.many<{ v: string }>(`SELECT ${filter} AS v FROM estate.${table} WHERE ${name} = $1`, [entry])).map((r) => r.v);
  const least = await b.sameCard(tool, { [name]: 'Einzeln' });
  assert.equal(least.request.tier, 'owner_approval');
  const parked = await b.sameCard(tool, { [name]: 'Weg', [filter]: value });
  assert.equal((await left('Weg')).length, 2, 'vor dem Ja ist nichts gelöscht');
  const gone = await b.admin.one<{ id: number }>(`SELECT id::int FROM estate.${table} WHERE ${name} = 'Weg' AND ${filter} = $1`, [value]);
  assert.deepEqual(await b.commit(parked), { ok: true, action: 'deleted', [id]: gone!.id });
  assert.deepEqual([(await left('Weg')).includes(value), (await left('Weg')).length], [false, 1]);

  // Zwischen Karte und Ja schon gelöscht: eine Absage der Datenbank, kein Alarm.
  await b.admin.many(`DELETE FROM estate.${table} WHERE ${name} = 'Einzeln'`);
  const late = await b.commit(least);
  assert.deepEqual([late.ok, String(late.reason).endsWith('"Einzeln" not found - ask the user for the exact name.')], [false, true]);
  assert.deepEqual(b.alerts, []);
});

test('Gleicher Name bei zwei Personen und im Haushalt: erst nachfragen, dann genau der Eintrag der genannten Person; Karte und Schreibvorgang meinen denselben', async () => {
  const [name, shared] = ['Geteilt', "SELECT 'Geteilt', $1::text, p FROM unnest(ARRAY['kern_erika', 'kern_lena', NULL]) p"];
  for (const [entry, table, field, filter, kind, ambiguous] of [
    ['provider_contract', 'provider_contracts', 'provider', 'category', 'media', 'Contract ambiguous'], ['contact', 'contacts', 'name', 'role', 'notary', 'Contact ambiguous'],
    ['special_asset', 'special_assets', 'description', 'asset_type', 'pet', 'Asset ambiguous'],
  ] as const) {
    await b.admin.many(`INSERT INTO estate.${table} (${field}, ${filter}, owner_person_id) ${shared}`, [kind]);
    const rows = () => b.admin.many<{ who: string | null; notes: string | null }>(`SELECT owner_person_id AS who, notes FROM estate.${table} WHERE ${field} = $1 ORDER BY owner_person_id`, [name]);
    const input = { [field]: name };
    const [change, remove] = [`set_${entry}`, `delete_${entry}`];
    const tools = b.registry.tools.has(`estate:${change}`) ? [change, remove] : [remove];
    for (const tool of tools) {
      await b.sameRefusal(tool, input, ambiguous);
      await b.sameRefusal(tool, { [field]: 'Nirgendwo', owner_person: 'Niemand' }, 'Person unresolved');
      await b.sameRefusal(tool, { [field]: 'Nirgendwo', owner_person: 'Lena' }, ambiguous);
    }
    if (tools.length === 2) {
      await b.commit(await b.sameCard(change, { ...input, owner_person: 'Lena', notes: 'von Lena' }));
      await b.commit(await b.sameCard(change, { ...input, owner_person: ' Household ', notes: 'für alle' }));
      assert.deepEqual(await rows(), [{ who: 'kern_erika', notes: null }, { who: 'kern_lena', notes: 'von Lena' }, { who: null, notes: 'für alle' }]);
    }
    await b.commit(await b.sameCard(remove, { ...input, owner_person: 'Lena' }));
    assert.deepEqual((await rows()).map((r) => r.who), ['kern_erika', null]);
    await b.commit(await b.sameCard(remove, { ...input, owner_person: 'household' }));
    // Ohne Angabe nennt die Karte die Person trotzdem, und ein neuer Eintrag gleichen Namens ändert nicht, wen das Ja trifft.
    const parked = await b.sameCard(remove, input);
    assert.equal(parked.request.summary.lines[1]!.value, 'Erika Mustermann');
    await b.admin.many(`INSERT INTO estate.${table} (${field}, ${filter}) VALUES ($1, $2)`, [name, kind]);
    assert.equal((await b.commit(parked)).ok, true, remove);
    assert.deepEqual((await rows()).map((r) => r.who), [null]);
  }
  assert.deepEqual(b.alerts, []);
});

test('Ein geänderter Eintrag, den es nach dem Ja nicht mehr gibt: nicht gespeichert und genau ein Alarm', async () => {
  const parked = await b.card('set_contact', { name: 'Doppelt', phone: '0000' });
  await b.admin.many("DELETE FROM estate.contacts WHERE name = 'Doppelt'");
  assert.equal((await b.commit(parked)).ok, false);
  assert.equal(b.alerts.length, 1);
  b.alerts.length = 0;
});

test('Was die Datenbank ablehnt, kommt vor der Karte zurück', async () => {
  const r = await b.result('set_digital_account', { provider: 'Weg', seed_backup_location: 'Tresor' });
  assert.deepEqual([r.ok, r.card_sent, r.error], [false, false, 'seed_backup_location is only valid for category crypto (effective category is cloud).']);
  assert.deepEqual(b.alerts, []);
});

test('set_funeral_preferences: Ungenanntes bleibt; „kein Vertrag“ leert den gespeicherten Anbieter', async () => {
  const save = async (input: JsonObject) => {
    const { created } = await b.commit(await b.card('set_funeral_preferences', { person: 'ich', ...input }));
    return [created, (await row('funeral_preferences', "person_id = 'kern_erika'"))?.r];
  };
  assert.deepEqual(await save({ prepaid_contract_provider: 'Musterhaus', wishes: 'Musik' }), [true, { burial_type: null, has_prepaid_contract: true, prepaid_contract_provider: 'Musterhaus', wishes: 'Musik' }]);
  assert.deepEqual(await save({ has_prepaid_contract: 'nein' }), [false, { burial_type: null, has_prepaid_contract: false, prepaid_contract_provider: null, wishes: 'Musik' }]);
});

test('delete_special_asset: die offene Aufgabe zum Gegenstand entfällt, das Modell erfährt es wie in n8n nicht', async () => {
  const made = await b.admin.fn<{ case_id: number; special_asset_ids: number[] }>('estate.fn_create_case', { chat_id: String(OWNER), case_type: 'death', subject_person_id: 'kern_lena', event_date: 'yesterday',
    bundesland: 'bayern', special_assets: [{ asset_type: 'firearm', description: 'Beispiel-Waffe' }] });
  const result = await b.commit(await b.card('delete_special_asset', { description: 'Beispiel-Waffe' }));
  assert.deepEqual(result, { ok: true, action: 'deleted', special_asset_id: made.special_asset_ids[0] });
  const tasks = await b.admin.many<{ status: string }>('SELECT status FROM estate.case_tasks WHERE case_id = $1 AND subject_ref = $2', [made.case_id, `asset:${made.special_asset_ids[0]}`]);
  assert.deepEqual(tasks.map((t) => t.status), ['not_applicable']);
});
