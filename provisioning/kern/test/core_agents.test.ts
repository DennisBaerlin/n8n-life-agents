// Agenten guide und monitor als Ganzes: gegen die n8n-Agenten (fixtures/shipped/core_guide.json, core_monitor.json), und was ein Absender ohne Haushalts-Sicht bekommt.
import assert from 'node:assert/strict';
import { join } from 'node:path';
import { after, before, test } from 'node:test';
import { REPLY_LANGUAGE_RULE } from '../src/prompt.ts';
import { KernError } from '../src/types.ts';
import type { Db, JsonObject } from '../src/types.ts';
import { CHILD, collectLog, faultyDb, kern, mocks, OWNER, PARTNER, REPO, seedRegistries, STRANGER, text } from './helpers.ts';
import type { Mocks } from './helpers.ts';
import { startRecorder } from './recorder.ts';
import type { Recorder } from './recorder.ts';
import { builtAgent, builtNodes, nodeOf, toolBench } from './tool_bench.ts';
import type { ToolBench } from './tool_bench.ts';

let guide: ToolBench;
let monitor: ToolBench;
let m: Mocks;
// Die Attrappe schreibt nur das Ende des Prompts mit, und dort steht die Sprachregel.
let model: Recorder;
before(async () => {
  guide = await toolBench('core', 'guide', { shipped: 'core_guide' });
  for (const pkg of ['finance', 'career', 'estate']) await seedRegistries(guide.admin, pkg);
  monitor = await toolBench('core', 'monitor', { shipped: 'core_monitor' });
  m = await mocks([{ match: 'kern: endlos', calls: Array(20).fill({ tool: 'load_context', args: { context_name: 'family' } }) as JsonObject[], final: 'Fertig.' }]);
  model = await startRecorder(m.modelUrl);
});
after(async () => { await model?.stop(); await m?.stop(); await guide?.drop(); await monitor?.drop(); });

test('guide und monitor gleichen den gebauten; ohne Haushalts-Sicht bleiben guide das Laden von Texten und weniger Runden', async () => {
  guide.sameAgent(undefined, await guide.recorded('guide', () => builtAgent('core', 'guide')));
  monitor.sameAgent(undefined, await monitor.recorded('monitor', () => builtAgent('core', 'monitor')));
  const maxIterations = await guide.recorded('Runden ohne Haushalts-Sicht', () => nodeOf(builtNodes('core', 'agent.guide'), 'Guide Agent (personal)').parameters.options!.maxIterations);
  assert.deepEqual(guide.registry.agents.get('guide')!.def.noHousehold, { tools: ['load_context'], maxIterations });
});

test('Zusatz am Prompt wie im gebauten Agenten: für jeden Absender, ein Kind sieht keine Geburtsdaten und keine Ziele der Übergabe', async () => {
  const [owner, partner, child, stranger] = [await guide.context(OWNER), await guide.context(PARTNER), await guide.context(CHILD, { household: false }), await guide.context(STRANGER, { household: false })];
  const tails = [await guide.sameTail('Guide Agent', owner), await guide.sameTail('Guide Agent', partner),
    await guide.sameTail('Guide Agent (personal)', child), await guide.sameTail('Guide Agent (personal)', stranger)];
  assert.deepEqual(tails.map((t) => ['birth date stored', 'Current user: ', '## Hand-over targets'].map((x) => t.includes(x))), [[true, true, true], [true, true, true], [false, true, false], [false, false, false]]);
  assert.match(tails[0]!, /\nnext_step: "[^"]+" \(setup area\)\noffer: yes\nnext_example: "[^"]+"\n/);
  assert.match(tails[1]!, /\nnext_step: "[^"]+" \(own setup area, not related to any plan\)\n/);
  assert.match(await monitor.sameTail('Monitor Agent', await monitor.context()), /^## Hand-over targets\n/);
});

test('Nächster Schritt: jede Zeile wie im gebauten Agenten, Zeilenumbrüche und Anführungszeichen in Namen verschwinden', async () => {
  const sender = { found: true, first_name: 'Eri"ka\nM', role: 'owner' };
  const step = { kind: 'section', label: 'Konten "A"\r\nB', state: 'open', offer: true, example: 'Ich habe\n"zwei"' };
  const row = (change: JsonObject): JsonObject => ({ sees: true, sender, step, household_status: 'completed', persons: '- Erika', ...change });
  const seen = new Set<string>();
  for (const given of [
    row({}), row({ step: { ...step, state: 'first' } }), row({ step: { ...step, kind: 'plan', state: 'first' } }), row({ step: { ...step, kind: 'plan' } }),
    row({ sender: { ...sender, role: 'partner' } }), row({ step: { kind: 'wait', offer: false } }), row({ step: null }), row({ step: { kind: 'plan' } }),
    row({ sees: null, sender: { found: true }, persons: '' }), row({ sender: { found: false } }), row({ sender: null, household_status: null }), row({ household_status: '' }),
  ]) {
    const db = { as: (role: string) => ({ one: async () => { assert.equal(role, 'host'); return given; } }) } as unknown as Db;
    const tail = await guide.sameTail('Guide Agent', await guide.context(OWNER, { db }), { 'Household status read': given });
    seen.add(/\nnext_step: (.*)/.exec(tail)?.[1] ?? '');
  }
  assert.deepEqual([...seen], ['"Konten  A B" (setup area)', '"Konten  A B" (needed first, before the plan)', '"Konten  A B" (the plan)',
    '"Konten  A B" (own setup area, not related to any plan)', 'wait', 'none', '"" (the plan)', '']);
});

test('guide im echten Lauf: Kind und unlesbarer Haushalt bekommen die enge Fassung, der Lesefehler dazu keinen Zusatz; monitor lehnt das Kind ohne Modell ab', async () => {
  const { log, rows } = collectLog();
  const broken = faultyDb(guide.db, (real) => ({ as: (role) => {
    const q = real.as(role);
    return { ...q, one: (sql, params) => (sql.includes('fn_sender_sees_household') ? Promise.reject(new KernError('db', 'db_unreachable')) : q.one(sql, params)) };
  } }));
  await guide.admin.many('DELETE FROM agent.runs');
  const run = async (db: Db, chat: number, agent = 'guide') => {
    const [from, first] = [m.modelCalls().length, model.calls.length];
    const k = await kern({ db, packagesDir: join(REPO, 'packages'), agents: ['guide', 'monitor'], mocks: { ...m, modelUrl: model.url }, log });
    try {
      const r = await k.runner.start({ agent, task: 'kern: endlos', chat_id: String(chat), deliver: 'poll' });
      return { r, asked: m.modelCalls().slice(from), system: (model.calls[first]?.body.system as { text: string }[] | undefined)?.map((s) => s.text).join('') ?? '' };
    } finally { await k.stop({ waitMs: 0 }); }
  };
  for (const [what, db, chat, rounds, tools, tail] of [
    ['Owner', guide.db, OWNER, 12, 5, 'Reminders and watchers: monitor.'], ['Kind', guide.db, CHILD, 6, 1, 'next_example: '], ['Lesefehler', broken, OWNER, 6, 1, ''],
  ] as const) {
    const { r, asked, system } = await run(db, chat);
    assert.ok(r.status === 'failed' && r.code === 'max_iterations', `${what}: ${JSON.stringify(r)}`);
    const offered = asked[0]!.offered as string[];
    assert.deepEqual([asked.length, offered.length, offered.includes('load_context')], [rounds, tools, true], what);
    const [prompt, ...after] = system.split(`\n\n${REPLY_LANGUAGE_RULE}`);
    assert.deepEqual(after, [''], what);
    if (tail) assert.ok(prompt!.slice(-300).includes(tail), `${what}: ${prompt!.slice(-300)}`);
    else assert.doesNotMatch(prompt!, /^(next_example: |Household onboarding status: |## Hand-over targets)/m);
  }
  assert.ok(rows.some((x) => x.event === 'db_error' && x.fields.where === 'guide_household'));
  const child = await run(guide.db, CHILD, 'monitor');
  assert.deepEqual([child.r, child.asked], [{ status: 'refused', error: 'household_only', output: text('core.dispatch.household_only') }, []]);
});
