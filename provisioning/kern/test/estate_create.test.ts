// Nachlass-Register: Anlegen bis zum gespeicherten Eintrag. Karten und Ablehnungen sind mit dem letzten n8n-Ablauf verglichen (fixtures/shipped/estate_create.json).
import assert from 'node:assert/strict';
import { after, before, test } from 'node:test';
import type { JsonObject } from '../src/types.ts';
import { PARTNER } from './helpers.ts';
import { toolBench } from './tool_bench.ts';
import type { ToolBench } from './tool_bench.ts';

let bench: ToolBench;
before(async () => { bench = await toolBench('estate', 'estate_advisor', { shipped: 'estate_create' }); });
after(async () => { await bench?.drop(); });

const row = async (table: string, id: unknown): Promise<JsonObject> =>
  (await bench.admin.one<{ r: JsonObject }>(`SELECT to_jsonb(t) AS r FROM estate.${table} t WHERE id = $1`, [id]))?.r ?? assert.fail(`${table}: kein Eintrag ${String(id)}`);

interface Case {
  tool: string; table: string; id: string;
  // Alle Felder außer owner_person bzw. nur die Pflichtfelder eines anderen Eintrags.
  full: JsonObject; min: JsonObject;
  // Eingabe, die full noch einmal anlegen würde, und der Fehler-Knoten dazu.
  again?: JsonObject; exists?: string;
  // Die Dublette zählt für alle und wird vor der Person geprüft; sonst erst die Person, und die Dublette nur bei ihr.
  dupFirst?: true;
  // Was die Datenbank anders ablegt als eingegeben, je Eintrag.
  storedFull?: JsonObject; storedMin?: JsonObject;
  // Weitere Rückgabe-Felder beim vollen Eintrag.
  more?: JsonObject;
}
const CASES: Case[] = [
  { tool: 'create_storage_place', table: 'storage_places', id: 'storage_place_id', exists: 'Place exists', dupFirst: true,
    full: { name: 'Muster-Tresor', kind: 'safe', location: 'Keller', access_hint: 'Schlüssel im Schreibtisch', notes: 'feuerfest' },
    again: { name: 'Muster-Tresor', kind: 'folder' }, min: { name: 'Musterordner', kind: 'folder' } },
  { tool: 'create_provider_contract', table: 'provider_contracts', id: 'provider_contract_id', exists: 'Contract exists',
    full: { provider: 'Musterstrom', category: 'utilities', customer_no: 'K-1', contract_no: 'V-2', contact_info: 'Kundenportal', death_action: 'cancel', notes: 'Zähler im Flur' },
    again: { provider: 'Musterstrom', category: 'utilities' }, min: { provider: 'Musterstrom', category: 'telecom' } },
  // Ohne Nutzername zählt jedes Konto beim selben Anbieter.
  { tool: 'create_digital_account', table: 'digital_accounts', id: 'digital_account_id', exists: 'Account exists', dupFirst: true,
    full: { provider: 'Musterbörse', category: 'crypto', username: 'lena.beispiel', is_key_account: 'Yes', desired_action: 'transfer', access_path: 'Passwortmanager, Zugang im Tresor',
      legacy_contact_status: 'not_configured', twofa_hint: 'altes Handy', seed_backup_location: 'Umschlag im Tresor', notes: 'nur Altbestand' },
    storedFull: { is_key_account: true }, more: { is_key_account: true }, storedMin: { is_key_account: false },
    again: { provider: 'Musterbörse', category: 'crypto' }, min: { provider: 'Mustermail', category: 'email' } },
  { tool: 'create_contact', table: 'contacts', id: 'contact_id', exists: 'Contact exists',
    full: { name: 'Nora Notarin', role: 'notary', organization: 'Kanzlei Muster', phone: 'siehe Visitenkarte', email: 'kanzlei@example.com', address: 'Musterweg 1', notes: 'hat das Testament' },
    again: { name: 'Nora Notarin', role: 'notary' }, min: { name: 'Nora Notarin', role: 'trusted_person' } },
  { tool: 'create_special_asset', table: 'special_assets', id: 'special_asset_id', exists: 'Asset exists',
    full: { asset_type: 'vehicle', description: 'Musterauto', notes: 'Brief im Ordner' },
    again: { asset_type: 'vehicle', description: 'Musterauto' }, min: { asset_type: 'pet', description: 'Musterkatze' } },
  { tool: 'record_directive', table: 'directives', id: 'directive_id',
    full: { doc_type: 'testament', doc_status: 'exists', form: 'notariell', registry: 'ztr', storage_place_name: 'Muster-Tresor', location_note: 'oberstes Fach', authorized_person: 'Nora Notarin', notes: 'von 2020' },
    more: { created: true, doc_status: 'exists' }, min: { doc_type: 'testament', doc_status: 'planned' } },
];

for (const c of CASES) {
  test(`${c.tool}: Karte wie in n8n, gespeichert wie eingegeben; Person ohne Treffer${c.dupFirst ? ', Dublette davor' : c.exists ? ', danach eine Dublette nur bei derselben Person' : ''}`, async () => {
    const unknown = { owner_person: 'Niemand' };
    const full = await bench.sameCard(c.tool, { ...c.full, owner_person: 'ich' }, PARTNER);
    const saved = await bench.commit(full);
    assert.deepEqual(saved, { ok: true, [c.id]: saved[c.id], ...c.more });
    const { storage_place_name: place, ...own } = c.full;
    const stored = await row(c.table, saved[c.id]);
    const wanted = { ...own, owner_person_id: 'kern_lena', ...c.storedFull,
      ...(place ? { storage_place_id: (await bench.admin.one<{ id: number }>('SELECT id::int FROM estate.storage_places WHERE name = $1', [place]))!.id } : {}) };
    assert.deepEqual(Object.fromEntries(Object.keys(wanted).map((k) => [k, stored[k]])), wanted);

    await bench.sameRefusal(c.tool, { ...c.min, ...unknown }, 'Person unresolved');
    const { id: _id, created_at: _created, updated_at: _updated, ...household } = await row(c.table, (await bench.commit(await bench.sameCard(c.tool, c.min)))[c.id]);
    const empty = Object.fromEntries(Object.keys(household).map((k) => [k, null]));
    assert.deepEqual(household, { ...empty, ...c.min, ...c.storedMin }, 'ohne Person gehört der Eintrag dem Haushalt, Ungenanntes bleibt leer');

    if (c.exists && c.dupFirst) await bench.sameRefusal(c.tool, { ...c.again, ...unknown }, c.exists);
    else if (c.exists) {
      await bench.sameRefusal(c.tool, { ...c.again, ...unknown }, 'Person unresolved');
      await bench.sameRefusal(c.tool, { ...c.again, owner_person: 'Lena' }, c.exists);
      await bench.sameRefusal(c.tool, c.min, c.exists);
      await bench.sameCard(c.tool, c.again!);
    }
    assert.deepEqual(bench.alerts, []);
  });
}

test('create_provider_contract: eine Dublette in anderer Schreibweise hält der Probelauf auf', async () => {
  const r = await bench.result('create_provider_contract', { provider: 'Musterstrom', category: 'Utilities', owner_person: 'Lena' });
  assert.deepEqual([r.ok, r.card_sent, r.code, (r.candidates as JsonObject[]).map((c) => c.category)], [false, false, 'duplicate', ['utilities']]);
});

test('record_directive: noch einmal erfasst ergänzt den Eintrag; ohne Fundstelle zeigt die Karte die freie Notiz', async () => {
  const parked = await bench.sameCard('record_directive', { doc_type: 'testament', doc_status: 'does_not_exist', owner_person: 'Lena', location_note: 'beim Gericht' });
  const r = await bench.commit(parked);
  assert.deepEqual([r.created, r.doc_status], [false, 'does_not_exist']);
  const { doc_status, form, registry, location_note } = await row('directives', r.directive_id);
  assert.deepEqual({ doc_status, form, registry, location_note }, { doc_status: 'does_not_exist', form: 'notariell', registry: 'ztr', location_note: 'beim Gericht' });
  const place = await bench.card('record_directive', { doc_type: 'testament', doc_status: 'exists', owner_person: 'Lena', storage_place_name: 'Muster-Tresor' });
  assert.equal(place.request.summary.lines.find((l) => l.label === 'estate.label.storage_place')?.value, 'Muster-Tresor');
});

test('postgres_select: liest das Register mit den Abfragen aus der Beschreibung, sonst nichts', async () => {
  const select = (query: string) => bench.result('postgres_select', { query }) as Promise<unknown>;
  assert.deepEqual(await select("SELECT id, case_type, status FROM cases WHERE status = 'open'"), []);
  assert.deepEqual(await select('SELECT id, title, status, due_date FROM case_tasks WHERE case_id = 1 ORDER BY due_date'), []);
  assert.deepEqual(await select("SELECT name FROM storage_places WHERE kind = 'safe'"), [{ name: 'Muster-Tresor' }]);
  assert.equal((await select('SELECT person_id, full_name, role FROM core.fn_household_persons()') as unknown[]).length, 3);
  assert.match((await select('SELECT 1 FROM finance.accounts') as { error: string }).error, /permission denied/);
  assert.match((await select("DELETE FROM storage_places WHERE kind = 'safe'") as { error: string }).error, /syntax error|cannot/);
});
