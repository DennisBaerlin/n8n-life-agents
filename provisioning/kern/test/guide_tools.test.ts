// Haushalts-Fakten, Einladung und Einrichtungs-Haken des guide: Karten und Ablehnungen gegen den n8n-Ablauf
// (fixtures/shipped/guide_tools.json), Gespeichertes gegen die Karte.
import assert from 'node:assert/strict';
import { after, before, test } from 'node:test';
import type { JsonObject, TelegramOut } from '../src/types.ts';
import { OWNER, PARTNER, text, writeFamily } from './helpers.ts';
import { toolBench } from './tool_bench.ts';
import type { ToolBench } from './tool_bench.ts';

let bench: ToolBench;
before(async () => { bench = await toolBench('core', 'guide', { shipped: 'guide_tools' }); });
after(async () => { await bench?.drop(); });

const facts = async (context: string) => (await bench.admin.one<{ facts: { persons: JsonObject[]; household?: JsonObject } }>("SELECT metadata->'facts' AS facts FROM agent.core_contexts WHERE name = $1", [context]))!.facts;
const person = async (first_name: string) => (await facts('family')).persons.find((p) => p.first_name === first_name);
const newcomer = (first_name: string, more: JsonObject = {}) => ({ first_name, last_name: 'Beispiel', birth_date: '2015-02-03', role: 'child', ...more });
const pickers = () => bench.sent.filter((s) => s.method === 'sendText').map((s) => ({ chat: s.chat, text: s.args[0], options: s.args[1] }));
const picker = (first_name: string, id: string) => ({
  chat: String(OWNER), text: text('core.lang.picker').replace('{name}', first_name),
  options: { buttons: [[['Deutsch', 'de'], ['English', 'en'], ['한국어', 'ko']].map(([label, code]) => ({ text: label, data: `lang:${id}:${code}` }))] },
});

test('set_context_facts: gespeichert ist, was die Karte zeigt; nur eine neue Person ohne Sprache bringt dem Owner die Sprach-Auswahl', async () => {
  assert.equal(bench.tool('set_context_facts').tier, await bench.shippedTier('set_context_facts'));
  bench.sent.length = 0;
  const parked = await bench.sameCard('set_context_facts', {
    persons: JSON.stringify([newcomer('Mira', { school_start_date: '-10 days', hobby: 'Klettern' }), newcomer('Jonas', { language: 'en' }), { person_id: 'kern_lena', employment_status: 'part_time', citizenships: null }]),
    household: JSON.stringify({ joint_finances: true }), content: 'Neuer Text.',
  });
  const want = parked.request.params.facts as { persons: JsonObject[] };
  assert.match(String(want.persons[0]!.school_start_date), /^\d{4}-\d\d-\d\d$/);
  assert.deepEqual([bench.sent, await person('Mira')], [[], undefined], 'vor dem Ja passiert nichts');

  const r = await bench.commit(parked);
  assert.deepEqual(r, { ok: true, context_name: 'family', created: false, persons_count: 5, last_confirmed_at: r.last_confirmed_at });
  const mira = (await person('Mira'))!;
  assert.deepEqual(mira, { ...want.persons[0], person_id: mira.person_id, as_of: mira.as_of });
  assert.equal((await person('Lena'))!.employment_status, 'part_time');
  assert.equal((await facts('family')).household!.joint_finances, true);
  assert.deepEqual(pickers(), [picker('Mira', String(mira.person_id))]);
  assert.deepEqual(bench.alerts, []);
});

test('set_context_facts: scheitert eine Sprach-Auswahl, bleibt das Ergebnis gleich, und die nächste Person bekommt ihre', async () => {
  bench.sent.length = 0;
  const { tg } = await bench.context();
  let calls = 0;
  const flaky: TelegramOut = { ...tg, sendText: async (...args) => { if (++calls === 1) throw new Error('Telegram antwortet nicht'); return tg.sendText(...args); } };
  const r = await bench.commit(await bench.card('set_context_facts', { persons: JSON.stringify([newcomer('Ida'), newcomer('Paul')]) }, await bench.context(OWNER, { tg: flaky })));
  assert.deepEqual([r.ok, r.persons_count], [true, 7]);
  assert.deepEqual(pickers(), [picker('Paul', String((await person('Paul'))!.person_id))]);
  assert.equal(bench.alerts.splice(0).length, 1);
});

test('set_context_facts: Haushalts-Dokument eines Pakets mit dessen Beschriftungen, nie ein persönliches', async () => {
  await bench.admin.many(`INSERT INTO core.context_validators (context_name, validate_fn, package) VALUES ('finance_profile', 'finance.fn_validate_finance_profile', 'finance') ON CONFLICT DO NOTHING`);
  await bench.admin.many(`INSERT INTO core.context_scopes (context_name, scope, write_permission, package) VALUES ('finance_profile', 'household', 'owner_only', 'finance'), ('career_profile', 'per_user', 'own_user_only', 'career') ON CONFLICT DO NOTHING`);
  await bench.admin.many(`INSERT INTO agent.core_contexts (name, description, load_strategy, content) VALUES ('finance_profile', 't', 'lazy', 'f') ON CONFLICT DO NOTHING`);
  const persons = JSON.stringify([{ person_id: 'kern_erika', steuerklasse: 3 }]);
  const parked = await bench.sameCard('set_context_facts', { context_name: 'finance_profile', persons });
  assert.ok(parked.request.summary.lines.some((l) => l.label === 'finance.facts.finance_profile.steuerklasse'));
  assert.equal((await bench.commit(parked)).ok, true);
  assert.equal((await facts('finance_profile')).persons[0]!.steuerklasse, 3);
  assert.equal((await bench.result('set_context_facts', { context_name: 'career_profile', household: '{"a":"b"}' })).error,
    'context "career_profile" is per_user-scoped; this binding writes only household contexts');
});

test('set_context_facts: Ablehnungen ohne Karte; ein kaputtes Feld verwirft alle', async () => {
  const good = JSON.stringify([{ person_id: 'kern_lena', hobby: 'Garten' }]);
  const cases: [JsonObject, string | RegExp, number?][] = [
    [{ persons: '[{"first_name":' }, 'facts must be a JSON object of raw facts'],
    [{ persons: good, household: '{kaputt' }, 'facts must be a JSON object of raw facts'],
    [{ persons: '{"first_name":"Mira"}' }, 'persons must be an array of partial person objects'],
    [{ household: '[1]' }, 'household must be a JSON object'],
    [{}, 'nothing to write (facts or content required)'],
    // Nur Leerraum ersetzte sonst den Text des Dokuments, ohne dass die Karte es sagt.
    [{ content: ' \n' }, 'nothing to write (facts or content required)'],
    [{ persons: '[{"person_id":"erfunden","hobby":"Garten"}]' }, 'unknown person_id "erfunden" — omit person_id to add a new household member (the system assigns it)'],
    [{ persons: JSON.stringify([newcomer('Nora', { birth_date: '2015' })]) }, /birth_date/],
    [{ persons: good }, 'owner_only', PARTNER],
  ];
  for (const [input, reason, chat] of cases) {
    const r = await bench.result('set_context_facts', input, chat);
    assert.deepEqual([r.ok, r.card_sent], [false, false], JSON.stringify(input));
    if (typeof reason === 'string') assert.equal(r.error, reason); else assert.match(String(r.error), reason);
  }
  assert.deepEqual(bench.alerts, []);
});

test('invite_household_member: ohne Ja kein offener Code, ein älterer gilt weiter; danach genau ein Link mit dem neuen', async () => {
  await writeFamily(bench.admin, [
    { person_id: 'kern_erika', first_name: 'Erika', last_name: 'Mustermann', role: 'owner', birth_date: '1980-05-20', telegram_user_id: OWNER, language: 'de' },
    { person_id: 'kern_lena', first_name: 'Lena', last_name: 'Beispiel', role: 'partner', birth_date: '1985-06-21', telegram_user_id: PARTNER, language: 'de' },
    { person_id: 'kern_kim', first_name: 'Kim', last_name: 'Beispiel', role: 'child', birth_date: '2012-04-03', language: 'de' },
  ]);
  const NAME = 'invite_household_member';
  const refused = async (person_name: string, chat = OWNER) => {
    const r = await bench.result(NAME, { person_name }, chat);
    assert.deepEqual([r.ok, r.error], [false, await bench.recorded(`${NAME} „${person_name}“ von ${chat}`, () => bench.shipped(NAME, { person_name }, chat)('Invite invalid', 'error'))], person_name);
  };
  const setBot = (name: string) => bench.admin.many("UPDATE core.config SET value = $1 WHERE category = 'telegram' AND key = 'bot_username'", [name]);
  await setBot('your_bot');
  await refused('Kim');
  await setBot('muster_bot');
  for (const name of ['Niemand', 'Beispiel', 'Erika', 'Lena']) await refused(name);
  await refused('Kim', PARTNER);

  const open = async () => (await bench.admin.many<{ challenge: string }>('SELECT challenge FROM agent.pairing_state WHERE consumed_at IS NULL')).map((row) => row.challenge);
  assert.equal(bench.tool(NAME).tier, await bench.shippedTier(NAME));
  const first = await bench.sameCard(NAME, { person_name: 'kim' });
  assert.deepEqual(await open(), []);
  assert.deepEqual(first.request.params, { chat_id: String(OWNER), person_name: 'kim' });
  const r = await bench.commit(first);
  const [code] = await open();
  assert.deepEqual(r, { ok: true, person: 'Kim Beispiel', role: 'child', deep_link: `https://t.me/muster_bot?start=${code}`, expires_at: r.expires_at });
  assert.ok(Date.parse(String(r.expires_at)) > Date.now());

  const second = await bench.card(NAME, { person_name: 'Kim Beispiel' });
  assert.deepEqual(await open(), [code]);
  const again = await bench.commit(second);
  assert.deepEqual([(await open()).length, String(again.deep_link).endsWith(`=${code}`)], [1, false]);
  assert.deepEqual(bench.alerts, []);
});

test('set_onboarding_section: nur der Owner; der Schritt meldet genau einmal, dass der Haushalt fertig ist, das Modell sieht es nicht', async () => {
  await bench.admin.many("UPDATE agent.guide_onboarding_state SET status = 'unknown'");
  const mark = (status: string, chat = OWNER, section_key = 'household') => bench.result('set_onboarding_section', { section_key, status }, chat);
  for (const [status, chat, key] of [['completed', PARTNER, 'household'], ['fertig', OWNER, 'household'], ['completed', OWNER, 'accounts']] as const) {
    const reason = (await bench.admin.one<{ r: JsonObject }>("SELECT core.fn_set_onboarding_section(jsonb_build_object('package', 'core', 'section_key', $1::text, 'status', $2::text, 'chat_id', $3::text)) AS r", [key, status, String(chat)]))!.r.reason;
    assert.equal(typeof reason, 'string');
    assert.deepEqual(await mark(status, chat, key), { ok: false, reason });
  }
  assert.deepEqual(await mark('completed'), { ok: true, section_key: 'household', status: 'completed', onboarding_complete: true });
  await mark('skipped');
  const steps = await bench.admin.many<{ now: boolean }>("SELECT (content->>'area_completed_now')::boolean AS now FROM agent.run_steps WHERE kind = 'write_finished' AND ok AND name = 'core:set_onboarding_section' ORDER BY created_at");
  assert.deepEqual(steps.map((s) => s.now), [true, false]);
  assert.deepEqual(bench.alerts, []);
});
