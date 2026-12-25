// Werkzeuge der Job-Suche über den echten Werkzeug-Lauf; extract_cv misst sich an den Knoten des gebauten n8n-Ablaufs.
import assert from 'node:assert/strict';
import { after, afterEach, before, test } from 'node:test';
import { KernError } from '../src/types.ts';
import type { CallContext, FileReply, JsonObject, ModelReply, ModelRequest, StopReason } from '../src/types.ts';
import { runCode } from './cron_bench.ts';
import { hang, OWNER, ownModel, PARTNER, seedRegistries, STRANGER } from './helpers.ts';
import { builtNodes, evaluate, nodeOf, toolBench } from './tool_bench.ts';
import type { ToolBench } from './tool_bench.ts';

let b: ToolBench;
before(async () => {
  b = await toolBench('career', 'career_advisor');
  await seedRegistries(b.admin, 'career');
});
after(async () => { await b?.drop(); });
afterEach(() => { assert.deepEqual(b.alerts, []); });

test('postgres_select: liest als career_ro', async () => {
  assert.deepEqual(await b.result('postgres_select', { query: 'SELECT current_user::text AS u, count(*)::int AS n FROM career.market_signals' }), [{ u: 'career_ro', n: 0 }]);
});

// ---- T7: read_plan ------------------------------------------------------------------------------------------------
test('read_plan: gültige Fassung und ganzer Entwurf der eigenen Person; Unverändertes trägt carried, die Merkliste gone fehlt', async () => {
  const plan = async (fn: 'fn_advisor_save_section' | 'fn_advisor_publish_plan', more: JsonObject) => {
    const r = await b.admin.fn(`agent.${fn}`, { domain: 'career', chat_id: String(OWNER), ...more });
    assert.equal(r.ok, true, JSON.stringify(r));
  };
  const save = (section_key: string, topic: string, section_content: string, more: JsonObject = {}) => plan('fn_advisor_save_section', { section_key, topic, section_content, ...more });
  await save('situation', 'Heute', 'Gärtnerin.');
  await save('targets', 'Rolle', 'Leitung.');
  await save('targets', 'Ort', 'Leipzig.');
  await plan('fn_advisor_publish_plan', { check_findings: '[]', check_passes: 1, reminders: '[]' });
  await save('targets', 'Ort', 'Der Ort ist egal.', { remove: true });
  assert.ok((await b.admin.one<{ s: string }>("SELECT interview_state::text AS s FROM agent.advisor_plans WHERE domain = 'career' AND status = 'draft'"))!.s.includes('"gone"'), 'gespeichert ist die Merkliste');

  const rows = await b.result('read_plan', {}) as unknown as { status: string; version: number; interview_state: Record<string, JsonObject>; plan_md: string | null }[];
  assert.deepEqual(rows.map((r) => [Object.keys(r), r.status, r.version]), [['active', 1], ['draft', 2]].map((r) => [['status', 'version', 'interview_state', 'plan_md'], ...r]));
  const [active, draft] = rows.map((r) => r.interview_state);
  assert.deepEqual([active!.situation!.content, active!.targets!.content, draft!.situation!.content, draft!.targets!.content],
    ['Heute: Gärtnerin.', 'Rolle: Leitung.\n\nOrt: Leipzig.', 'Heute: Gärtnerin.', 'Rolle: Leitung.']);
  assert.ok(JSON.stringify(draft!.situation).includes('"carried"'));
  assert.ok(!JSON.stringify(rows).includes('"gone"'));
  assert.deepEqual([await b.result('read_plan', {}, PARTNER), await b.result('read_plan', {}, STRANGER)], [[], []]);
});

test('read_plan: Schreib-Proben sehen nur ihren eigenen Plan', async () => {
  await b.admin.many("INSERT INTO agent.advisor_plans (domain, plan_name, status, version, interview_state, plan_md) VALUES ('__e2e_career__', 'Probe', 'active', 7, '{}', 'P')");
  assert.deepEqual(await b.result('read_plan', {}, await b.context(OWNER, { chatId: 'test_e2e_1' })), [{ status: 'active', version: 7, interview_state: {}, plan_md: 'P' }]);
});

// ---- T5: extract_cv -----------------------------------------------------------------------------------------------
const CV = builtNodes('career', 'agent.career.tool_extract_cv');
const PDF = Buffer.from('%PDF-1.4\n');
const PNG = Buffer.from('iVBORw0KGgo=', 'base64');
const USAGE = { input_tokens: 0, cache_creation_input_tokens: 0, ephemeral_1h_input_tokens: 0, cache_read_input_tokens: 0, output_tokens: 0, web_search_requests: 0 };
const TWO = { file_id: 'cv_1', more_file_ids: 'cv_2' };
type Answer = (req: ModelRequest) => Promise<ModelReply>;
const says = (text: string, stop: StopReason = 'end_turn'): Answer => async () => ({ content: [{ type: 'text', text }], stop, usage: USAGE, ms: 1 });

async function extract(input: JsonObject, answer: Answer, change: Partial<CallContext> = {}): Promise<{ value: JsonObject; asked: ModelRequest[] }> {
  const asked: ModelRequest[] = [];
  const fetch = async (id: string): Promise<FileReply> => (id === 'lost' ? { ok: false, error: 'empty file' } : { ok: true, bytes: id === 'cv_2' ? PDF : PNG, mime: null });
  const ctx = await b.context(OWNER, { files: { fetch }, model: { create: (req) => { asked.push(req); return answer(req); }, close: async () => {} }, ...change });
  return { value: await b.result('extract_cv', input, ctx), asked };
}
const failed = (why: string): JsonObject => ({ ok: false, error: `CV extraction failed (${why}) - ask the user for a sharper photo or to dictate the facts instead.` });

test('extract_cv: dieselbe Anfrage wie der gebaute Ablauf, ohne thinking und unter seinem Kostennamen', async () => {
  const model = await ownModel(b.admin, 'cv_extract');
  const { jsonBody } = nodeOf(CV, 'Vision extract').parameters as { jsonBody?: string };
  const files = [{ mime: 'image/png', b64: PNG.toString('base64') }, { mime: 'application/pdf', b64: PDF.toString('base64') }];
  for (const [input, count] of [[{ ...TWO, doc_hint: 'Lebenslauf, Englisch' }, 2], [{ file_id: 'cv_1' }, 1], [{ file_id: 'cv_1', doc_hint: '' }, 1]] as const) {
    const items = { Start: input, 'Load model config': { model: { cv_extract: 'claude-sonnet-latest' } }, 'Fetch telegram file': files.slice(0, count) };
    const want = JSON.parse(String(evaluate(jsonBody!, items))) as JsonObject;
    const { asked: [r, ...more] } = await extract(input, says('{}'));
    assert.deepEqual({ model: r!.model, max_tokens: r!.maxTokens, system: r!.system, messages: r!.messages, output_config: { effort: r!.effort } }, { ...want, model });
    assert.deepEqual([r!.usageName, r!.noThinking, r!.tools, r!.webSearch, r!.outputSchema, more], [b.tool('extract_cv').workflow, true, undefined, undefined, undefined, []]);
  }
});

const skills = (n: number): JsonObject[] => Array.from({ length: n }, (_, i) => (i === 3 ? { level: 'expert' } : { name: `F${i}` }));
test('extract_cv: Ergebnis und Absage wie der gebaute Ablauf; höchstens 20 Fähigkeiten, fremde Dateien mit Kennung (ic43k)', async () => {
  const answers = ['{"industry":"Gartenbau","career_start_date":"2014"}', 'Hier:\n```json\n{"current_title":"Gärtnerin"}\n```', '```json\n{"industry":"x"}\n```', JSON.stringify({ skills: skills(25), ignored_files: [2] }),
    '{"industry":"x","ignored_files":["1",0,9,null]}', '{"industry":"x","ignored_files":2}', '{"industry":null,"skills":[null,"x",{"level":"expert"}],"current_title":""}', '{"ignored_files":[1]}', '{}', '[1]', 'null', 'Kein Lebenslauf.', '{"industry":', ' '];
  for (const text of answers) for (const stop of ['end_turn', 'max_tokens', 'refusal', 'pause_turn'] as const) {
    const want = runCode(CV, 'Shape profile', [{ content: [{ type: 'text', text }], stop_reason: stop }], { 'Collect files': [{ file_ids: ['cv_1', 'cv_2'] }] })[0];
    assert.deepEqual((await extract(TWO, says(text, stop))).value, want, `${text} (${stop})`);
  }
  const { value } = await extract(TWO, says(answers[3]!));
  assert.deepEqual([(JSON.parse(String(value.profile)) as { skills: unknown[] }).skills.length, value.field_count, value.ignored_files], [19, 1, ['cv_2']]);
});

test('extract_cv: unbrauchbare oder zu viele Dateien kosten keinen Modell-Aufruf', async () => {
  const eleven = Array.from({ length: 10 }, (_, i) => `f${i}`).join(',');
  for (const [input, error] of [[{ file_id: 'cv_1', more_file_ids: eleven }, 'More than 10 files in one call - call this tool in several groups of at most 10 files.'], [{ file_id: 'lost' }, 'empty file'],
    [{ file_id: 'cv_1', more_file_ids: 'lost' }, 'File lost: empty file Nothing was read - call this tool again without this file_id.']] as const) {
    assert.deepEqual(await extract(input, says('{}')), { value: { ok: false, error }, asked: [] });
  }
});

test('extract_cv: Ausfall des Anbieters und Ablauf der 180 Sekunden sind eine Absage; ein abgebrochener Lauf wirft', async (t) => {
  assert.deepEqual((await extract(TWO, async () => { throw new KernError('model', 'overloaded'); })).value, failed('overloaded'));
  const run = new AbortController();
  await assert.rejects(extract(TWO, (req) => { setTimeout(() => { run.abort(new KernError('run', 'stopped')); }, 20); return hang(req); }, { signal: run.signal }), { code: 'stopped' });
  const real = AbortSignal.timeout.bind(AbortSignal);
  const limits: number[] = [];
  t.mock.method(AbortSignal, 'timeout', (ms: number) => { limits.push(ms); return real(20); });
  assert.deepEqual((await extract(TWO, hang)).value, failed('timeout'));
  assert.deepEqual(limits, [180_000]);
});

// ---- T6, S8: set_onboarding_section -------------------------------------------------------------------------------
test('set_onboarding_section: nur die Zeilen der eigenen Person; genau ein Schritt meldet den Bereich als fertig, das Modell sieht es nicht', async () => {
  const mark = (section_key: string, status: string, chat = PARTNER) => b.result('set_onboarding_section', { section_key, status }, chat);
  // Die offenen Abschnitte liest auch der Einrichtungs-Zusatz des Agenten.
  const open = async (chat: number) => (await b.admin.one<{ s: { package: { open: { key: string }[] } } }>("SELECT core.fn_onboarding_status('career', $1) AS s", [String(chat)]))!.s.package.open.map((o) => o.key);
  const all = ['profile_basics', 'skills_overview', 'goals_targets'];
  assert.deepEqual(await open(PARTNER), all);
  assert.deepEqual(await mark('situation', 'completed'), { ok: false, reason: 'unknown onboarding section situation' });
  assert.deepEqual(await mark('profile_basics', 'done'), { ok: false, reason: 'invalid status done (expected completed/skipped/unknown)' });
  assert.deepEqual(await mark('profile_basics', 'completed', STRANGER), { ok: false, reason: 'unresolved_sender' });
  assert.deepEqual(await mark('profile_basics', 'completed'), { ok: true, section_key: 'profile_basics', status: 'completed', onboarding_complete: false });
  assert.deepEqual(await open(PARTNER), all.slice(1));
  await mark('skills_overview', 'skipped');
  assert.deepEqual(await mark('goals_targets', 'completed'), { ok: true, section_key: 'goals_targets', status: 'completed', onboarding_complete: true });
  await mark('goals_targets', 'completed');
  assert.deepEqual([await open(PARTNER), await open(OWNER)], [[], all]);
  const steps = await b.admin.many<{ now: boolean }>("SELECT (content->>'area_completed_now')::boolean AS now FROM agent.run_steps WHERE kind = 'write_finished' AND ok AND name = 'career:set_onboarding_section' ORDER BY created_at");
  assert.deepEqual([steps.map((s) => s.now), b.sent], [[false, false, true, false], []]);
});

// ---- T14: record_job_match ----------------------------------------------------------------------------------------
test('record_job_match: dieselbe Kennung ändert die vorhandene Zeile; der Feldtext ist der des gebauten Agenten', async () => {
  const text = nodeOf(builtNodes('career', 'agent.career_advisor'), 'tool_record_job_match').parameters.workflowInputs!.value!.external_id!;
  assert.ok(text.includes(`'external_id', '${b.tool('record_job_match').def.fields.external_id!.description}', 'string'`), text);
  const save = async (title: string) => b.commit(await b.card('record_job_match', { title, external_id: 'KT-14' }));
  const [first, second] = [await save('Gärtnerin'), await save('Gärtnerin (Teilzeit)')];
  assert.deepEqual([first.created, second], [true, { ok: true, job_match_id: first.job_match_id, created: false }]);
});
