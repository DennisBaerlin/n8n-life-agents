// Ereignisfall und die drei Aktionen ohne Karte: Karten und Ablehnungen gegen den letzten n8n-Ablauf (fixtures/shipped/estate_case.json), Gespeichertes gegen die Karte.
import assert from 'node:assert/strict';
import { after, before, test } from 'node:test';
import { NOT_A_CASE, NOT_A_TASK } from '../../../packages/estate/kern/lib/register.ts';
import type { JsonObject } from '../src/types.ts';
import { OWNER, PARTNER } from './helpers.ts';
import { toolBench } from './tool_bench.ts';
import type { Parked, ToolBench } from './tool_bench.ts';

let bench: ToolBench;
before(async () => { bench = await toolBench('estate', 'estate_advisor', { shipped: 'estate_case' }); });
after(async () => { await bench?.drop(); });

const setToday = (shift: number) => bench.admin.many(`CREATE OR REPLACE FUNCTION core.fn_today(p_at timestamptz DEFAULT pg_catalog.now()) RETURNS date LANGUAGE sql STABLE AS $$
  SELECT (p_at AT TIME ZONE pg_catalog.current_setting('TimeZone'))::date + ${shift} $$`);
// Das Ja kommt erst am nächsten Tag.
async function commitTomorrow(parked: Parked): Promise<JsonObject> {
  await setToday(1);
  try { return await bench.commit(parked); } finally { await setToday(0); }
}
const setState = (slug: string) => bench.admin.many("UPDATE core.config SET value = $1 WHERE package = 'estate' AND key = 'bundesland'", [slug]);
const open = async (input: JsonObject): Promise<string> => String((await bench.commit(await bench.card('create_case', input))).case_id);
const caseRow = (id: string) => bench.admin.one('SELECT case_type, subject_person_id, event_date, knowledge_date, bundesland, flags, status FROM estate.cases WHERE id = $1', [id]);
const openTasks = async (id: string) => Number((await bench.admin.one<{ n: string }>("SELECT count(*) AS n FROM estate.case_tasks WHERE case_id = $1 AND status = 'open'", [id]))!.n);

test('create_case: Ablehnungen vor der Karte, wörtlich wie heute', async () => {
  const lena = { subject_person: 'Lena', case_type: 'death', event_date: 'yesterday' };
  const state = { bundesland: 'bayern' };
  await bench.sameRefusal('create_case', { ...lena, ...state, subject_person: 'Niemand' }, 'Subject unresolved');
  for (const input of [lena, { ...lena, ...state, subject_person: 'ich' }, { ...lena, ...state, pet: 'keine' }, { ...lena, ...state, event_date: 'tomorrow' }]) {
    await bench.sameRefusal('create_case', input, 'Preview rejected');
  }
});

test('create_case: gespeichert ist, was die Karte zeigt, auch nach Mitternacht und nach einer neuen Einstellung', async () => {
  await setState('bayern');
  const short = await bench.sameCard('create_case', { subject_person: 'Lena', case_type: 'incapacity', event_date: 'yesterday' });
  await setState('berlin');
  const first = await commitTomorrow(short);
  const { event_date } = short.request.params;
  assert.match(String(event_date), /^\d{4}-\d\d-\d\d$/);
  assert.deepEqual(await caseRow(String(first.case_id)), { case_type: 'incapacity', subject_person_id: 'kern_lena', event_date, knowledge_date: event_date, bundesland: 'bayern', flags: {}, status: 'open' });
  assert.deepEqual(first, { ok: true, case_id: first.case_id, total_open: await openTasks(String(first.case_id)), superseded_case_id: null, unknown_flags: ['employed', 'no_poa'], special_asset_ids: [] });

  const full = await bench.sameCard('create_case', {
    subject_person: 'Lena', case_type: 'death', event_date: '-3 days', knowledge_date: 'yesterday', bundesland: 'hessen',
    tenant: 'true', employed: 'FALSE', pension_relevant: 'true', has_will: 'true', no_poa: 'perhaps', abroad_or_work_accident: 'true',
    firearm: 'Jagdgewehr; Luftgewehr;', pet: 'Katze Mimi', vehicle: 'blauer Kombi', business: 'GmbH-Anteil',
  });
  assert.ok(full.request.summary.lines.some((l) => l.value === 'estate.note.supersede_incapacity'));
  const second = await commitTomorrow(full);
  assert.equal(second.superseded_case_id, first.case_id);
  assert.equal((await caseRow(String(first.case_id)))!.status, 'superseded');
  assert.deepEqual(await caseRow(String(second.case_id)), {
    case_type: 'death', subject_person_id: 'kern_lena', event_date: full.request.params.event_date, knowledge_date: full.request.params.knowledge_date, bundesland: 'hessen',
    flags: { tenant: true, employed: false, pension_relevant: true, has_will: true, abroad_or_work_accident: true }, status: 'open' });
  const assets = await bench.admin.many<{ id: string; asset_type: string; description: string }>("SELECT id, asset_type, description FROM estate.special_assets WHERE owner_person_id = 'kern_lena' ORDER BY id");
  assert.deepEqual(assets.map((a) => [a.asset_type, a.description]), [['firearm', 'Jagdgewehr'], ['firearm', 'Luftgewehr'], ['pet', 'Katze Mimi'], ['vehicle', 'blauer Kombi'], ['business_interest', 'GmbH-Anteil']]);
  assert.deepEqual(second.special_asset_ids, assets.map((a) => Number(a.id)));
});

test('set_case: aufgelöstes Datum auf der Karte und gespeichert; register löscht die Aussage; ohne Angabe unverändert', async () => {
  const id = await open({ subject_person: 'Kim', case_type: 'incapacity', event_date: '-5 days', bundesland: 'bayern', tenant: 'true', employed: 'true' });
  await bench.sameCard('set_case', { case_id: id });
  const parked = await bench.sameCard('set_case', { case_id: id, knowledge_date: 'yesterday', bundesland: 'berlin', tenant: 'register', employed: 'False', pension_relevant: 'maybe', has_will: 'true', no_poa: 'true', abroad_or_work_accident: 'false' });
  const before = (await caseRow(id))!;
  const result = await commitTomorrow(parked);
  assert.match(String(parked.request.params.knowledge_date), /^\d{4}-\d\d-\d\d$/);
  assert.deepEqual(await caseRow(id), { ...before, knowledge_date: parked.request.params.knowledge_date, bundesland: 'berlin', flags: { employed: false, has_will: true, no_poa: true, abroad_or_work_accident: false } });
  assert.deepEqual(result, { ok: true, case_id: Number(id), total_open: await openTasks(id), case_status: 'open' });
  await bench.commit(await bench.sameCard('cancel_case', { case_id: id }));
});

test('Aufgaben: eine eigene ohne Karte, der letzte Haken schließt den Fall', async () => {
  const id = await open({ subject_person: 'Kim', case_type: 'incapacity', event_date: 'today', bundesland: 'bayern' });
  const made = await bench.result('create_case_task', { case_id: id, title: 'Auto aus der Werkstatt holen', phase: 'later', detail: 'Schein liegt im Flur', due_date: 'in 2 weeks' });
  assert.deepEqual(made, { ok: true, case_task_id: made.case_task_id, case_id: Number(id) });
  assert.deepEqual(await bench.admin.one('SELECT title, phase, detail, due_date - core.fn_today() AS days FROM estate.case_tasks WHERE id = $1', [made.case_task_id]),
    { title: 'Auto aus der Werkstatt holen', phase: 'later', detail: 'Schein liegt im Flur', days: 14 });
  await bench.admin.many("UPDATE estate.case_tasks SET status = 'done', done_at = now() WHERE case_id = $1 AND status = 'open' AND id <> $2", [id, made.case_task_id]);

  const parked = await bench.sameCard('set_case_task', { case_task_id: String(made.case_task_id), status: 'done' });
  assert.equal((await caseRow(id))!.status, 'open');
  assert.deepEqual(await bench.commit(parked), { ok: true, case_task_id: made.case_task_id, status: 'done', case_status: 'completed', case_completed: true });
  assert.deepEqual(await bench.result('set_case_task', { case_task_id: '999999', status: 'done' }), { ok: false, card_sent: false, error: 'task not found.', code: '', candidates: [] });
});

test('cancel_case: der Verlauf bleibt; kein offener oder kein solcher Fall wird vor der Karte abgelehnt', async () => {
  const id = await open({ subject_person: 'Kim', case_type: 'death', event_date: 'today', bundesland: 'bayern' });
  const tasks = await openTasks(id);
  assert.ok(tasks > 0);
  assert.deepEqual(await bench.commit(await bench.sameCard('cancel_case', { case_id: id })), { ok: true, case_id: Number(id), status: 'cancelled' });
  assert.deepEqual([(await caseRow(id))!.status, await openTasks(id)], ['cancelled', tasks]);
  await bench.sameRefusal('cancel_case', { case_id: id }, 'Case not open');
  await bench.sameRefusal('cancel_case', { case_id: '999999' }, 'Case not found');
});

test('Ein Wort statt der Nummer: Ablehnung ohne Alarm', async () => {
  const calls: [string, JsonObject, string][] = [
    ['set_case', { case_id: 'eins' }, NOT_A_CASE], ['cancel_case', { case_id: 'eins' }, NOT_A_CASE],
    ['create_case_task', { case_id: 'eins', title: 'x' }, NOT_A_CASE], ['set_case_task', { case_task_id: 'eins', status: 'done' }, NOT_A_TASK]];
  for (const [name, input, error] of calls) assert.deepEqual(await bench.result(name, input), { ok: false, error }, name);
  assert.deepEqual(bench.alerts, []);
});

test('confirm_review: „ich“ ist die schreibende Person', async () => {
  const r = await bench.result('confirm_review', { person: 'ich' }, PARTNER);
  assert.deepEqual([r.ok, r.person_id, Number.isNaN(Date.parse(String(r.last_reviewed_at)))], [true, 'kern_lena', false]);
  assert.deepEqual(await bench.admin.many('SELECT person_id FROM estate.person_records WHERE last_reviewed_at IS NOT NULL'), [{ person_id: 'kern_lena' }]);
  await bench.sameRefusal('confirm_review', { person: 'Niemand' }, 'Person unresolved');
});

test('set_onboarding_section: nur der Owner; der Schritt meldet genau einmal, dass der Bereich fertig ist, das Modell sieht es nicht', async () => {
  await bench.admin.many("INSERT INTO estate.onboarding_state (section_key, ord, label) VALUES ('documents', 1, 'x'), ('wishes', 2, 'x') ON CONFLICT (section_key) DO UPDATE SET status = 'unknown'");
  const mark = (section_key: string, status: string, chat = OWNER) => bench.result('set_onboarding_section', { section_key, status }, chat);
  const refused = await mark('documents', 'completed', PARTNER);
  assert.deepEqual([refused.ok, String(refused.reason).startsWith('Only the household owner can change the shared estate setup step "documents".')], [false, true]);
  assert.deepEqual(await mark('documents', 'completed'), { ok: true, section_key: 'documents', status: 'completed', onboarding_complete: false });
  assert.deepEqual(await mark('wishes', 'skipped'), { ok: true, section_key: 'wishes', status: 'skipped', onboarding_complete: true });
  await mark('wishes', 'skipped');
  const steps = await bench.admin.many<{ now: boolean }>("SELECT (content->>'area_completed_now')::boolean AS now FROM agent.run_steps WHERE kind = 'write_finished' AND ok AND name = 'estate:set_onboarding_section' ORDER BY created_at");
  assert.deepEqual(steps.map((s) => s.now), [false, true, false]);
  assert.deepEqual([bench.alerts, bench.sent], [[], []]);
});
