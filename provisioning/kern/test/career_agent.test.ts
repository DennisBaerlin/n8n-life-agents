// Berater career_advisor als Ganzes: gegen die festen Werte aus seinem letzten n8n-Ablauf (fixtures/career_advisor.json, nicht aus dem Kern
// abgeschrieben), sein wechselnder Prompt-Teil und ganze Läufe. Wer Werkzeug-Texte oder Felder bewusst ändert, ändert die Datei von Hand mit.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { after, before, test } from 'node:test';
import { KernError } from '../src/types.ts';
import type { JsonObject } from '../src/types.ts';
import { collectLog, kern, lastCard, mocks, OWNER, PARTNER, REPO, seedRegistries, STRANGER, text } from './helpers.ts';
import { startRecorder } from './recorder.ts';
import { toolBench } from './tool_bench.ts';
import type { AgentFacts, ToolBench } from './tool_bench.ts';

let b: ToolBench;
before(async () => {
  b = await toolBench('career', 'career_advisor');
  await seedRegistries(b.admin, 'career');
});
after(async () => { await b?.drop(); });

// Letzter Absatz des System-Prompts im alten Ablauf, wörtlich.
const LANGUAGE_RULE = "## Language of your reply\n\nWrite the whole reply in the language of the user's latest message, even when earlier messages, stored data, tool results or examples above are in another language. A message without a clear language (an OK, a number, an emoji) keeps the language the user last wrote in. When the task names a language with its ISO code, that language applies.";

// Ohne den Gesprächs-Kopf davor; ihn prüft core_plan_tools.test.ts.
const tail = async (chat: number) => (await b.registry.agents.get('career_advisor')!.def.promptTail!(await b.context(chat))).replace(/^## Conversation context\nprogress: [^\n]+(\n\n|$)/, '');

test('Der Berater gleicht dem letzten aus n8n', () => {
  // Eigene Beispiel-Rollen in der Beschreibung des Experten-Rats.
  b.sameAgent(/(?<=complementary viewpoints )\(e\.g\. [^()]*\)/, JSON.parse(readFileSync(join(import.meta.dirname, 'fixtures', 'career_advisor.json'), 'utf8')) as AgentFacts);
  assert.equal(b.registry.agents.get('career_advisor')!.tools.length, 17);
});

test('Einrichtungs-Zusatz: nur eigene offene Abschnitte, keiner ohne Schalter oder wenn alles fertig ist', async () => {
  const mark = (section_key: string) => b.result('set_onboarding_section', { section_key, status: 'completed' });
  const required = (open: string) => `## Career onboarding required\nThe asking person has not finished their career onboarding yet. Open sections, in this order: ${open}.`;
  const [first, second, third] = ['profile_basics', 'skills_overview', 'goals_targets'].map((key) => `${key} (${text(`career.onboarding.${key}`)})`);
  const all = `${first}, ${second}, ${third}`;
  const household = (status: string) => b.admin.many('UPDATE agent.guide_onboarding_state SET status = $1', [status]);
  await household('unknown');
  assert.equal(await tail(OWNER), required(all), 'der offene Haushalt gehört nicht dazu');
  await household('completed');
  await mark('skills_overview');
  assert.deepEqual([await tail(OWNER), await tail(PARTNER), await tail(STRANGER)], [required(`${first}, ${third}`), required(all), required(all)]);
  const gate = (value: string) => b.admin.many("UPDATE core.config SET value = $1 WHERE package = 'career' AND key = 'career_onboarding_gate'", [value]);
  await gate('false');
  assert.equal(await tail(OWNER), '');
  await gate('true');
  await mark('profile_basics');
  await mark('goals_targets');
  assert.equal(await tail(OWNER), '');
});

// Anders als in n8n: Dort bricht der Lesefehler den Lauf ab.
test('Lesefehler: Der Prompt bleibt ohne Zusatz, der Lauf geht weiter; im Protokoll steht der Code', async () => {
  const { log, rows } = collectLog();
  const db = { as: () => ({ one: async () => { throw new KernError('db', 'db_unreachable'); } }) } as never;
  assert.equal(await b.registry.agents.get('career_advisor')!.def.promptTail!(await b.context(PARTNER, { db, log })), '');
  assert.deepEqual(rows.map((r) => [r.event, r.fields.where, r.fields.code]), [['db_error', 'conversation_head', 'db_unreachable'], ['db_error', 'career_onboarding', 'db_unreachable']]);
});

test('Ganze Läufe: Ein fertiger Abschnitt fehlt im nächsten Prompt; keine Karte, wo ein Mitglied nicht darf oder die Datenbank ablehnt', async () => {
  const say = (tool: string, args: JsonObject): JsonObject => ({ match: `kern: ${tool}`, per_run: true, calls: [{ tool, args }], final: 'Fertig.' });
  const m = await mocks([say('tool_set_onboarding_section', { section_key: 'profile_basics', status: 'completed' }), say('tool_publish_plan', { user_also_asked: false }),
    say('tool_record_job_match', { title: '   ', employer: 'Beispiel GmbH' }), say('tool_set_career_preferences', { facts: '{"commute_max_km":5000}' })]);
  await b.admin.fn('agent.fn_advisor_save_section', { domain: 'career', chat_id: String(PARTNER), section_key: 'targets', topic: 'Rolle', section_content: 'Leitung.' });
  // Die Werkbank beendet ihre Läufe nicht; der Dienst meldete sie sonst beim Start als unterbrochen.
  await b.admin.many('DELETE FROM agent.runs');
  const rec = await startRecorder(m.modelUrl);
  const k = await kern({ db: b.db, packagesDir: join(REPO, 'packages'), agents: ['career_advisor'], mocks: { ...m, modelUrl: rec.url } });
  try {
    const run = async (tool: string) => {
      const r = await k.runner.start({ agent: 'career_advisor', task: `kern: ${tool}`, chat_id: String(PARTNER), deliver: 'poll' });
      assert.equal(r.status, 'done', JSON.stringify(r));
      const steps = await b.admin.many<{ name: string; result: JsonObject }>("SELECT name, content->'result' AS result FROM agent.run_steps WHERE run_id = $1 AND kind = 'tool'", [(r as { run_id: string }).run_id]);
      assert.deepEqual(steps.map((s) => s.name), [tool]);
      return steps[0]!.result;
    };
    const system = () => (rec.calls.at(-1)!.body.system as { text: string }[])[0]!.text;
    assert.equal((await run('tool_set_onboarding_section')).ok, true);
    assert.match(system(), /in this order: profile_basics \(/);
    assert.ok(system().endsWith(`${text('career.onboarding.goals_targets')}).\n\n${LANGUAGE_RULE}`), system().slice(-900));
    const refused = await run('tool_publish_plan');
    assert.match(system(), /in this order: skills_overview \(/);
    assert.match(String(refused.message), /^Only the household owner may do the publish_plan action; no card was sent\./, JSON.stringify(refused));
    // Wie ce10 und ce14 in tests/agent/career/career_e2e_cases.json, hier für ein Mitglied.
    for (const [tool, error] of [['tool_record_job_match', 'title is required (non-empty)'], ['tool_set_career_preferences', 'career_preferences.commute_max_km 5000 out of range (0..2000)']] as const) {
      assert.deepEqual(await run(tool), { ok: false, card_sent: false, error, code: '', candidates: [] });
    }
    assert.deepEqual([lastCard(m.tgCalls(), PARTNER), lastCard(m.tgCalls(), OWNER)], [null, null]);
    assert.deepEqual(await b.admin.many("SELECT status FROM agent.advisor_plans WHERE domain = 'career'"), [{ status: 'draft' }]);
  } finally { await k.stop({ waitMs: 5_000 }); await rec.stop(); await m.stop(); }
});
