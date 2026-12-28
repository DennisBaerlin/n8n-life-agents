// Paket estate als Ganzes: der Berater gegen den gebauten n8n-Agenten, Rechte über alle Werkzeuge, ganze Läufe und der Textkatalog.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { after, before, test } from 'node:test';
import type { EnumGroup } from '../../../packages/estate/kern/lib/card.ts';
import { CASE_FLAGS, STATES } from '../../../packages/estate/kern/lib/register.ts';
import { KernError } from '../src/types.ts';
import type { JsonObject } from '../src/types.ts';
import { CHILD, collectLog, kern, lastCard, mocks, OWNER, PARTNER, REPO, STRANGER, tap, text, until } from './helpers.ts';
import { toolBench } from './tool_bench.ts';
import type { ToolBench } from './tool_bench.ts';

let b: ToolBench;
before(async () => { b = await toolBench('estate', 'estate_advisor'); });
after(async () => { await b?.drop(); });

// ---- Der Berater --------------------------------------------------------------------------------------------------
test('Der Berater gleicht dem gebauten: 31 Werkzeuge, Texte, Felder, Kontext und Grenzen; die Anweisung nennt nur Werkzeuge, die er hat', () => {
  b.sameAgent();
  const names = b.registry.agents.get('estate_advisor')!.tools.map((t) => ('tool' in t ? t.binding.as ?? `tool_${t.tool.name}` : t.agent));
  assert.equal(names.length, 31);
  const prompt = readFileSync(join(REPO, 'packages', 'estate', 'contexts', 'estate_advisor_instructions.md'), 'utf8');
  const named = new Set([...prompt.matchAll(/`(tool_\w+|postgres_select|load_context|web_search)`/g)].map((m) => m[1]!));
  // Die drei Paperless-Werkzeuge beschreibt ihr eigenes Paket.
  assert.deepEqual([...named].sort(), names.filter((n) => !/_documents?$/.test(n)).sort());
  const sections = JSON.parse(readFileSync(join(REPO, 'packages', 'estate', 'onboarding', 'sections.json'), 'utf8')) as { key: string }[];
  const { description, fields } = b.tool('set_onboarding_section').def;
  for (const told of [description, fields.section_key!.description]) assert.ok(told.includes(`: ${sections.map((x) => x.key).join(', ')}`), told);
});

// Der Hinweis entsteht nur, wenn die Fristen dadurch neu an den Fragenden gehen: Dafür braucht es außer dem Betroffenen zwei Erwachsene.
test('Wer nach einem offenen Fall fragt, bekommt dessen Fristen und hört es einmal, wortgleich im gebauten Agenten; ein Lesefehler hält den Lauf nicht auf', async () => {
  const family = (change: string, params: unknown[] = []) => b.admin.many(`UPDATE agent.core_contexts SET metadata = jsonb_set(metadata, '{facts,persons}', (metadata #> '{facts,persons}') ${change}) WHERE name = 'family'`, params);
  await family('|| $1::jsonb', [JSON.stringify({ person_id: 'kern_mia', first_name: 'Mia', last_name: 'Beispiel', role: 'partner', birth_date: '1950-02-02', telegram_user_id: STRANGER, language: 'de', as_of: '2026-06-11' })]);
  await b.admin.many("INSERT INTO estate.cases (case_type, subject_person_id, event_date, knowledge_date, bundesland) VALUES ('death', 'kern_erika', current_date, current_date, 'berlin')");
  const contact = async () => (await b.admin.one<{ who: string | null }>('SELECT contact_person_id AS who FROM estate.cases'))!.who;
  const asks = async (chat: number, given?: { 'Note case contact': JsonObject }) => b.sameTail('Advisor Agent', await b.context(chat), given);

  // Beide Fassungen schreiben: Die Antwort der gebauten kommt vorweg, danach steht alles wieder wie zuvor.
  const { notice } = await b.admin.fn<{ notice: string }>('estate.fn_note_case_contact', { chat_id: String(STRANGER) });
  await b.admin.many('UPDATE estate.cases SET contact_person_id = NULL');
  assert.match(notice, /\(Erika Mustermann\) are sent to the user you are talking to/);
  assert.deepEqual([await asks(STRANGER, { 'Note case contact': { notice } }), await contact()], [notice, 'kern_mia']);
  for (const chat of [STRANGER, CHILD, OWNER]) assert.deepEqual([await asks(chat), await contact()], ['', 'kern_mia'], String(chat));

  const { log, rows } = collectLog();
  const db = { as: () => ({ fn: async () => { throw new KernError('db', 'db_unreachable'); } }) } as never;
  assert.equal(await b.registry.agents.get('estate_advisor')!.def.promptTail!(await b.context(PARTNER, { db, log })), '');
  assert.deepEqual(rows.map((r) => [r.event, r.fields.where, r.fields.code]), [['db_error', 'case_contact', 'db_unreachable']]);
  await b.admin.many('DELETE FROM estate.cases');
  await family('- 3');
});

// ---- Rechte -------------------------------------------------------------------------------------------------------
test('Kind: jedes Werkzeug lehnt ohne Karte ab; dieselbe Eingabe führt bei Erwachsenen zur Karte mit der Stufe des gebauten Ablaufs', async () => {
  await b.admin.many("INSERT INTO estate.provider_contracts (provider, category) VALUES ('Muster', 'utilities')");
  await b.admin.many("INSERT INTO estate.digital_accounts (provider, category) VALUES ('Muster', 'cloud')");
  await b.admin.many("INSERT INTO estate.contacts (name, role) VALUES ('Muster', 'lawyer')");
  await b.admin.many("INSERT INTO estate.storage_places (name, kind) VALUES ('Muster', 'safe')");
  await b.admin.many("INSERT INTO estate.special_assets (description, asset_type) VALUES ('Muster', 'pet')");
  await b.admin.many("INSERT INTO estate.onboarding_state (section_key, ord, label) VALUES ('documents', 1, 'x') ON CONFLICT (section_key) DO NOTHING");
  const { case_id } = await b.admin.fn<{ case_id: number }>('estate.fn_create_case', { chat_id: String(OWNER), case_type: 'incapacity', subject_person_id: 'kern_kim', event_date: 'today', bundesland: 'bayern' });
  const task = await b.admin.one<{ id: string }>('SELECT id FROM estate.case_tasks WHERE case_id = $1 LIMIT 1', [case_id]);
  const inputs: Record<string, JsonObject> = {
    set_onboarding_section: { section_key: 'documents', status: 'completed' }, record_directive: { doc_type: 'testament', doc_status: 'exists' },
    create_provider_contract: { provider: 'Neu', category: 'utilities' }, create_digital_account: { provider: 'Neu', category: 'cloud' }, create_contact: { name: 'Neu', role: 'lawyer' },
    create_storage_place: { name: 'Neu', kind: 'safe' }, create_special_asset: { description: 'Neu', asset_type: 'pet' },
    set_provider_contract: { provider: 'Muster' }, set_digital_account: { provider: 'Muster' }, set_contact: { name: 'Muster' }, set_storage_place: { name: 'Muster' },
    set_person_record: { person: 'Lena' }, set_funeral_preferences: { person: 'Lena' }, confirm_review: { person: 'Lena' },
    delete_provider_contract: { provider: 'Muster' }, delete_digital_account: { provider: 'Muster' }, delete_contact: { name: 'Muster' }, delete_special_asset: { description: 'Muster' },
    create_case: { subject_person: 'Erika', case_type: 'death', event_date: 'today', bundesland: 'bayern' }, set_case: { case_id }, cancel_case: { case_id },
    set_case_task: { case_task_id: task!.id, status: 'done' }, create_case_task: { case_id, title: 'Neu' }, set_system_profile: {}, export_emergency_binder: {},
  };
  const writing = [...b.registry.tools.values()].filter((t) => t.package === 'estate' && t.def.kind !== 'read');
  assert.deepEqual(Object.keys(inputs).sort(), writing.map((t) => t.name).sort());
  for (const { name, def } of writing) {
    const refused = await b.result(name, inputs[name]!, CHILD);
    assert.equal(refused.ok, false, name);
    assert.match(String(refused.error ?? refused.reason), /only (adult household members|the household owner)/i, name);
    if (def.kind === 'action') assert.equal((await b.result(name, inputs[name]!, OWNER)).ok, true, name);
    else assert.equal((await b.card(name, inputs[name]!, PARTNER)).request.tier, b.shippedTier(name), name);
  }
  assert.deepEqual(b.alerts, []);
});

// ---- Ganze Läufe --------------------------------------------------------------------------------------------------
test('Partnerin im echten Lauf: Anlegen und Mappe mit einem Tipp und Hinweis an den Owner, Ändern erst nach seinem Ja; ein Kind erreicht den Berater nicht', async () => {
  const say = (tool: string, args: JsonObject): JsonObject => ({ match: `kern: ${tool}`, per_run: true, calls: [{ tool, args }], final: `Fertig mit ${tool}.` });
  const m = await mocks([say('tool_create_contact', { name: 'Nora Notarin', role: 'notary' }), say('tool_set_contact', { name: 'Nora Notarin', organization: 'Kanzlei Muster' }), say('tool_export_emergency_binder', {})]);
  // Die Werkbank beendet ihre Läufe nicht; der Dienst meldete sie sonst beim Start als unterbrochen.
  await b.admin.many('DELETE FROM agent.runs');
  const k = await kern({ db: b.db, packagesDir: join(REPO, 'packages'), agents: ['estate_advisor'], mocks: m });
  try {
    const start = (tool: string, chat = PARTNER) => k.runner.start({ agent: 'estate_advisor', task: `kern: ${tool}`, chat_id: String(chat), deliver: 'telegram' });
    const yes = async (chat: number, token?: string) => {
      const card = await until(() => { const c = lastCard(m.tgCalls(), chat); return c && c.token !== token ? c : null; }, `Karte an ${chat}`);
      await tap(k, chat, `hitl:${card.token}:a`);
      return card.token;
    };
    const answered = (tool: string) => until(() => m.tgCalls('sendMessage').some((c) => String(c.body.chat_id) === String(PARTNER) && c.body.text === `Fertig mit ${tool}.`), `Antwort zu ${tool}`);
    const toOwner = (needle: string) => m.tgCalls('sendMessage').filter((c) => String(c.body.chat_id) === String(OWNER) && String(c.body.text).includes(needle)).length;
    const organization = async () => (await b.admin.one<{ o: string | null }>("SELECT organization AS o FROM estate.contacts WHERE name = 'Nora Notarin'"))?.o;

    await start('tool_create_contact');
    assert.equal(await organization(), undefined, 'vor dem Ja ist nichts gespeichert');
    const first = await yes(PARTNER);
    await answered('tool_create_contact');
    assert.deepEqual([await organization(), toOwner('Nora Notarin')], [null, 1]);

    await start('tool_set_contact');
    const second = await yes(PARTNER, first);
    await until(() => lastCard(m.tgCalls(), OWNER), 'Karte an den Owner');
    assert.equal(await organization(), null, 'ein Ja von zweien genügt nicht');
    await yes(OWNER);
    await answered('tool_set_contact');
    assert.equal(await organization(), 'Kanzlei Muster');

    await start('tool_export_emergency_binder');
    await yes(PARTNER, second);
    await answered('tool_export_emergency_binder');
    assert.deepEqual(m.tgCalls('sendDocument').map((c) => [String(c.body.chat_id), c.body.doc_name]), [[String(PARTNER), text('estate.binder.file_name')]]);
    const stored = JSON.stringify(await b.admin.many('SELECT to_jsonb(r) AS r FROM agent.runs r UNION ALL SELECT to_jsonb(s) FROM agent.run_steps s'));
    assert.ok(stored.includes('tool_export_emergency_binder') && !stored.includes(text('estate.binder.title')), 'der Inhalt der Mappe steht in keinem Lauf');

    const asked = m.modelCalls().length;
    assert.deepEqual(await k.runner.start({ agent: 'estate_advisor', task: 'kern: tool_export_emergency_binder', chat_id: String(CHILD), deliver: 'poll' }),
      { status: 'refused', error: 'household_only', output: text('core.dispatch.household_only') });
    assert.equal(m.modelCalls().length, asked);
  } finally { await k.stop({ waitMs: 5_000 }); await m.stop(); }
});

// ---- Textkatalog --------------------------------------------------------------------------------------------------

// Spalte mit den erlaubten Werten; der Typ verlangt für jede Gruppe einen Eintrag.
const VALUES: Record<EnumGroup, string | readonly string[]> = {
  'estate.enum.asset_type': 'special_assets.asset_type', 'estate.enum.burial_type': 'funeral_preferences.burial_type', 'estate.enum.case_flag': CASE_FLAGS, 'estate.enum.case_flag_open': CASE_FLAGS,
  'estate.enum.case_phase': 'case_tasks.phase', 'estate.enum.case_type': 'cases.case_type', 'estate.enum.contact_role': 'contacts.role',
  'estate.enum.contract_action': 'provider_contracts.death_action', 'estate.enum.contract_category': 'provider_contracts.category',
  'estate.enum.digital_action': 'digital_accounts.desired_action', 'estate.enum.digital_category': 'digital_accounts.category', 'estate.enum.doc_form': 'directives.form',
  'estate.enum.doc_status': 'directives.doc_status', 'estate.enum.doc_type': 'directive_types.doc_type', 'estate.enum.health_insurance_type': 'person_records.health_insurance_type',
  'estate.enum.legacy_status': 'digital_accounts.legacy_contact_status', 'estate.enum.state': 'cases.bundesland', 'estate.enum.storage_kind': 'storage_places.kind',
  'estate.enum.task_status': 'case_tasks.status',
};
async function allowed(column: string): Promise<string[]> {
  if (column === 'directive_types.doc_type') return (await b.admin.many<{ v: string }>('SELECT doc_type AS v FROM estate.directive_types')).map((r) => r.v);
  const [table, name] = column.split('.');
  const rows = await b.admin.many<{ def: string }>(`SELECT pg_get_constraintdef(c.oid) AS def FROM pg_constraint c
    JOIN pg_attribute a ON a.attrelid = c.conrelid AND c.conkey = ARRAY[a.attnum]
    WHERE c.contype = 'c' AND c.conrelid = ('estate.' || $1::text)::regclass AND a.attname = $2`, [table, name]);
  return rows.flatMap((r) => [...r.def.matchAll(/'([a-z_]+)'::text/g)].map((m) => m[1]!));
}

test('Jeder Wert, den die Datenbank erlaubt, hat in jeder Sprache einen Text für die Karte', async () => {
  const catalogs = ['de', 'en', 'ko'].map((lang) => [lang, JSON.parse(readFileSync(join(REPO, 'packages', 'estate', 'locales', `${lang}.json`), 'utf8')) as Record<string, string>] as const);
  const missing: string[] = [];
  for (const [group, source] of Object.entries(VALUES)) {
    const values = typeof source === 'string' ? await allowed(source) : source;
    assert.ok(values.length >= 2, `${group}: keine Werte in ${String(source)}`);
    for (const [lang, texts] of catalogs) missing.push(...values.filter((v) => !texts[`${group}.${v}`]).map((v) => `${group}.${v} (${lang})`));
  }
  assert.deepEqual(missing, []);
  assert.deepEqual(STATES.split(', ').sort(), (await allowed('cases.bundesland')).sort(), 'die Liste fürs Modell');
});
