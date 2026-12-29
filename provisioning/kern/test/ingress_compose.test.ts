// Antwort des Verteilers: jede Regel einmal mit festem Ergebnis, dazu dieselben Eingaben durch den Text des n8n-Knotens
// (fixtures/shipped/ingress_compose.json).
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { after, test } from 'node:test';
import { compose, composeInput } from '../src/ingress/compose.ts';
import type { Composed } from '../src/ingress/compose.ts';
import type { ManifestView } from '../src/ingress/types.ts';
import type { JsonObject, LoopEnd, StepNote } from '../src/types.ts';
import { runCode } from './cron_bench.ts';
import { REPO } from './helpers.ts';
import { builtNodes, coreValues, nodeOf, once } from './tool_bench.ts';

const values = coreValues('ingress_compose');
after(() => { values.check(); });
const nodes = once(() => builtNodes('core', 'agent.orchestrator.main_route'));
// Rechte aus dem gebauten Ablauf: Beide Seiten der Probe sehen so dieselben Agenten.
const targets = await values.recorded('Rechte', () => JSON.parse(/const T = (\{.*?\}\}); const F/.exec(nodeOf(nodes(), 'Handover check').parameters.jsCode!)![1]!) as Record<string, { empty_ok: string; choices: boolean }>);
const advisors = Object.keys(targets).filter((a) => targets[a]!.empty_ok === 'true');
const entry = Object.keys(targets).find((a) => targets[a]!.choices && !advisors.includes(a))!;
const view = {
  routed: Object.entries(targets).map(([name, a]) => ({ name, package: 'p', description: '', audience: 'all', emptyOk: a.empty_ok === 'true' })),
  advisors: new Map(advisors.map((a, i) => [a, { domain: a, agent: a, handoffAgent: i ? null : entry, planStep: false }])),
} as unknown as ManifestView;
const t = { text: (key: string): string => key };
const [ADVISOR, OTHER] = advisors as [string, string];
const MUTE = Object.keys(targets).find((a) => !targets[a]!.choices && a !== 'guide')!;

type Said = [agent: string, output: string | JsonObject];
interface Case { router?: string; steps?: Said[]; net?: Said; end?: LoopEnd['kind'] }
const note = (id: string, [agent, output]: Said): StepNote => {
  const result = typeof output === 'string' ? { output } : output;
  return { id, tool: `Call_agent_${agent}`, input: {}, result, ok: result.ok !== false };
};
const run = (c: Case): Composed => compose(composeInput({
  kind: c.end ?? 'answer', text: c.router ?? '',
  steps: [...(c.steps ?? []).map((s, i) => note(`toolu_${i}`, s)), ...(c.net ? [note('toolu_handover_00000001', c.net)] : [])],
}, view, t));

const OPEN = 'core.orch.handover_open';
const PART = 'core.orch.handover_part';
const EMPTY = 'core.orch.relay_empty';
const HAND = 'Ich gebe das an die Buchhaltung weiter.';
const FAILED = { ok: false, error: 'overloaded', output: 'Gerade geht es nicht.' };
// Nur die Felder, um die es dem Fall geht.
const RULES: [name: string, c: Case, want: Partial<Composed>][] = [
  ['Worte des Spezialisten gehen wörtlich hinaus, der Verteiler gibt nur das Signal', { router: 'FRAME CHEER', steps: [[entry, 'Gebucht: 12,50 €.']] },
    { body: 'Gebucht: 12,50 €.', signal: 'FRAME', mood: 'CHEER', replyOk: true, hasParts: true, answerAgent: entry, memory: 'FRAME' }],
  ['NOFRAME verwirft die Stimmung', { router: 'NOFRAME CHEER', steps: [[entry, 'Gut.']] }, { signal: 'NOFRAME', mood: null, memory: 'NOFRAME' }],
  ['Prosa hinter dem Signal: Das Signal zählt, die Stimmung nicht', { router: 'FRAME - gern, FUN', steps: [[entry, 'Gut.']] }, { body: 'Gut.', signal: 'FRAME', mood: null }],
  ['zwei Spezialisten: Leerzeile dazwischen, je Agent nur die letzte Antwort an ihrer Stelle', { steps: [[entry, 'alt'], [MUTE, 'Zwei.'], [entry, 'neu']] }, { body: 'Zwei.\n\nneu', answerAgent: entry, memory: 'NOFRAME' }],
  ['Abgabe mit Übernahme: nur die Antwort', { steps: [[ADVISOR, `${HAND}\nHANDOVER: ${entry}`], [entry, 'Erledigt.']] }, { body: 'Erledigt.', open: false, answerAgent: entry }],
  ['eine Abgabe überschreibt keine Antwort desselben Spezialisten', { steps: [[ADVISOR, 'Mein Rat.'], [ADVISOR, `${HAND}\nHANDOVER: ${entry}`]] }, { body: 'Mein Rat.' }],
  ['niemand übernimmt: fester Text', { steps: [[ADVISOR, `${HAND}\nHANDOVER: ${entry}`]] }, { body: OPEN, open: true, replyOk: false, hasParts: false, answerAgent: null }],
  ['niemand übernimmt, aber halb beantwortet: Der Rest bleibt, auch der des Netz-Ziels', { steps: [[ADVISOR, `Eins. Zwei ist offen.\nHANDOVER`]], net: [entry, 'Welches Konto?\nHANDOVER'] }, { body: `${PART}\nEins. Zwei ist offen.\n\nWelches Konto?`, open: true }],
  ['zweifelhafte Abgabe ohne Übernahme: der erste Satz bleibt', { steps: [[ADVISOR, 'Dazu später.\nHandover: morgen'], [OTHER, 'Auch später.\nHandover: morgen']] }, { body: 'Dazu später.', open: false, replyOk: true, answerAgent: ADVISOR }],
  ['der Verteiler gibt selbst ab, das Ziel gibt es nicht', { router: `${HAND}\nHANDOVER: gibtesnicht` }, { body: OPEN, open: true, memory: OPEN }],
  ['der Verteiler gibt selbst ab, das Ziel antwortet', { router: `${HAND}\nHANDOVER: ${entry}`, net: [entry, 'Ab wann?\nCHOICES Heute | Morgen'] }, { body: 'Ab wann?', open: false, choices: ['Heute', 'Morgen'], choiceAgent: entry, memory: 'NOFRAME' }],
  ['der Verteiler gibt selbst ab, das Ziel scheitert: Sein Satz steht nicht im Gedächtnis', { router: `${HAND}\nHANDOVER: ${entry}`, net: [entry, { ok: false, error: 'overloaded' }] }, { body: 'core.orch.agent_unavailable', memory: 'NOFRAME' }],
  ['Netz-Ziel antwortet: zählt wie ein weiterer Schritt', { router: 'FRAME', steps: [[ADVISOR, `${HAND}\nHANDOVER`]], net: [entry, 'Eingetragen.'] }, { body: 'Eingetragen.', answerAgent: entry, memory: 'FRAME' }],
  ['Netz scheitert ohne Text', { steps: [[ADVISOR, `${HAND}\nHANDOVER`]], net: [entry, { ok: false, error: 'overloaded' }] }, { body: 'core.orch.agent_unavailable', open: false }],
  ['leere Antwort eines Beraters: Die Karte sagt es', { steps: [[ADVISOR, '']] }, { body: '', awaitPrompt: true, replyOk: true, silent: false, hasParts: false, answerAgent: ADVISOR }],
  ['leere Antwort eines Fach-Agenten ist keine', { steps: [[entry, '']] }, { body: EMPTY, awaitPrompt: false, replyOk: false }],
  ['leere Antwort nach einem Fehler auch nicht', { steps: [[ADVISOR, { ok: false, error: 'overloaded' }]] }, { body: EMPTY, awaitPrompt: false }],
  ['bewusstes Schweigen', { router: 'FRAME', steps: [[entry, 'NO_REPLY']] }, { body: '', silent: true, replyOk: true, signal: 'NOFRAME' }],
  ['nur eine Reaktion', { router: 'REACT LOVE' }, { body: '', reactOnly: true, mood: 'LOVE', replyOk: true, memory: 'REACT LOVE' }],
  ['Reaktion mit Text', { router: 'REACT FUN\nDer war gut.' }, { body: 'Der war gut.', reactOnly: false, mood: 'FUN' }],
  ['REACT ohne Stimmung und Text', { router: 'REACT' }, { body: '', replyOk: false, reactOnly: false }],
  ['eigene Antwort des Verteilers', { router: 'Gern!\nNEXT_STEP' }, { body: 'Gern!', nextMarker: true, hasParts: false, memory: 'Gern!' }],
  ['nächster Schritt mitten im Text wirkt nicht', { router: 'Gern!\nNEXT_STEP\nBis dann.' }, { body: 'Gern!\nBis dann.', nextMarker: false, memory: 'Gern!\nBis dann.' }],
  ['nächster Schritt: von den Spezialisten nur guide', { steps: [[entry, 'Gut.\nNEXT_STEP']] }, { body: 'Gut.', nextMarker: false }],
  ['nächster Schritt von guide', { steps: [['guide', 'Gut.\nNEXT_STEP']] }, { nextMarker: true, answerAgent: 'guide' }],
  ['nächster Schritt nie am festen Hinweis', { router: `${HAND}\nHANDOVER\nNEXT_STEP` }, { body: OPEN, nextMarker: false }],
  ['nur ein Signal ohne Werkzeug', { router: 'FRAME' }, { body: EMPTY, replyOk: false, memory: 'FRAME' }],
  ['kein Text des Verteilers neben einem Werkzeug, das nichts sagte', { router: 'Du hast 500 Euro.', steps: [[entry, '']] }, { body: EMPTY, replyOk: false, memory: 'NOFRAME' }],
  ['Schweigen des Verteilers ist kein Text', { router: 'NO_REPLY' }, { body: EMPTY, replyOk: false }],
  ['Knöpfe vom letzten Teil', { steps: [[ADVISOR, 'A?\nCHOICES a | b'], [entry, 'B?\nCHOICES c | d']] }, { body: 'A?\n\nB?', choices: ['c', 'd'], choiceAgent: entry }],
  ['Knöpfe nur mit Recht', { steps: [[ADVISOR, 'A?\nCHOICES a | b'], [MUTE, 'B?\nCHOICES c | d']] }, { body: 'A?\n\nB?', choices: null, choiceAgent: null }],
  ['Knöpfe gehen vor den nächsten Schritt und passen in eine Nachricht', { steps: [[entry, `${'x'.repeat(3795)}?\nCHOICES a | b`]] }, { choices: ['a', 'b'], nextMarker: false }],
  ['zu lang für Knöpfe', { steps: [[entry, `${'x'.repeat(3800)}?\nCHOICES a | b`]] }, { choices: null, choiceAgent: null }],
  ['Runden-Grenze: Hinweis, auch wenn schon jemand antwortete; nichts ins Gedächtnis', { end: 'exhausted', steps: [[entry, 'Teil eins.']] }, { body: 'core.orch.step_limit', replyOk: false, hasParts: false, memory: null }],
  ['anderer Fehler des Verteilers', { end: 'failed', steps: [[entry, 'Teil eins.']] }, { body: EMPTY, memory: null }],
  ['nach einem Fehler zählt das Datei-Netz', { end: 'failed', net: [entry, 'Beleg erkannt.'] }, { body: 'Beleg erkannt.', replyOk: true, answerAgent: entry, memory: null }],
  // Gewollt anders als n8n: Der Aufruf steht als Schritt daneben, eine eigene Fassung des Verteilers nicht.
  ['Verteiler antwortete, das Datei-Netz lief trotzdem', { router: 'Danke für das Foto.', net: [entry, 'Beleg erkannt.'] }, { body: 'Beleg erkannt.', memory: 'NOFRAME' }],
];
for (const [name, c, want] of RULES) {
  test(`Antwort: ${name}`, () => {
    const got = run(c);
    assert.deepEqual(Object.fromEntries(Object.keys(want).map((k) => [k, got[k as keyof Composed]])), want);
  });
}

// Was der gebaute Knoten zu derselben Eingabe sagt, in der Form von Composed.
function shipped(c: Case): Composed {
  const steps = (c.steps ?? []).map(([agent, output]) => ({ action: { tool: `Call_agent_${agent}_` }, observation: JSON.stringify([typeof output === 'string' ? { output } : output]) }));
  const [net, reply] = c.net ? [c.net[0], typeof c.net[1] === 'string' ? { output: c.net[1] } : c.net[1]] : [null, {} as JsonObject];
  const failed = c.end !== undefined && c.end !== 'answer';
  const [r] = runCode(nodes(), 'Relay compose', [net ? { net_run: true, net_output: reply.output ?? '', net_error: !!reply.error } : {}], {
    ...(failed ? { 'Agent error reply': [{ step_limit: c.end === 'exhausted' }], 'Orchestrator agent': [{}] } : { 'Agent error reply': [{}], 'Orchestrator agent': [{ output: c.router ?? '', intermediateSteps: steps }] }),
    'Resolve sender': [{ t: {} }], 'Handover check': [net ? { net_tool: `Call_agent_${net}_`, empty_ok: targets[net]!.empty_ok } : {}],
  }) as [JsonObject];
  const bare = (v: unknown): string | null => String(v).replace(/^agent\./, '') || null;
  return {
    body: r.body, replyOk: r.reply_ok, silent: r.silent, awaitPrompt: r.await_prompt, open: r.open, signal: r.signal || null, mood: r.mood || null, reactOnly: r.react_only, hasParts: r.has_parts,
    choices: (r.choices as string[]).length ? r.choices : null, choiceAgent: bare(r.choice_agent), nextMarker: r.next_marker, answerAgent: bare(r.answer_agent),
    memory: failed ? null : r.memory_signal || r.memory_content || (c.router ?? '').trim(),
  } as unknown as Composed;
}

test('Zwillings-Probe: dieselbe Antwort wie der gebaute Knoten „Relay compose“', async () => {
  const texts = ['', 'Gut.', 'Eins. Zwei?', `${HAND}\nHANDOVER: ${entry}`, 'Eins. Zwei.\nHANDOVER', 'Später.\nHandover: morgen', 'HANDOVER', 'NO_REPLY', 'Gut.\nNEXT_STEP', 'Ab wann?\nCHOICES Heute | Morgen', `Weiter.\nHANDOVER\nCHOICES a | b`];
  const outputs: (string | JsonObject)[] = [...texts, FAILED, { ok: false, error: 'overloaded' }];
  const said = [ADVISOR, entry, 'guide'].flatMap((a) => outputs.map((o): Said => [a, o]));
  const routers = ['', 'FRAME', 'NOFRAME FUN', '**FRAME CHEER**', 'FRAME\nDu hast 500 Euro.', 'FRAME gern RELIEF', 'REACT', 'react love!', 'REACT FUN\nDer war gut.', ...texts.filter((s) => s && s !== 'NO_REPLY')];
  const cases: [what: string, Case[]][] = [
    ...routers.map((router): [string, Case[]] => [`Verteiler sagt ${JSON.stringify(router)}`, [{ router }, ...said.map((s): Case => ({ router, steps: [s] })), ...said.map((net): Case => ({ router, net }))]]),
    ['zwei Schritte', said.flatMap((a) => said.flatMap((b): Case[] => [{ router: 'FRAME', steps: [a, b] }, { router: 'FRAME', steps: [a], net: b }]))],
    ['drei Schritte', said.flatMap((a) => outputs.map((o): Case => ({ router: 'FRAME', steps: [a, [entry, 'Mitte.'], [a[0], o]] })))],
    ['gescheitert', (['exhausted', 'failed'] as const).flatMap((end) => said.flatMap((s): Case[] => [{ end, steps: [s] }, { end, net: s }]))],
  ];
  // Was die Modell-Attrappe in den Fällen des Verteilers sagt. Die Datei wächst mit jedem neuen Fall, darum gibt es dazu keinen Sollwert.
  const drills: Case[] = values.moved ? [] : (JSON.parse(readFileSync(join(REPO, 'tests/mock_llm/scenarios.json'), 'utf8')) as { final?: string; final_router?: string; calls?: { tool: string }[] }[]).flatMap((s): Case[] => {
      const agents = (s.calls ?? []).map((c) => c.tool.replace(/^Call_agent_/, '').replace(/_$/, '')).filter((a) => a in targets);
      return typeof s.final !== 'string' ? [] : [{ router: s.final_router ?? 'FRAME', steps: (agents.length ? agents : [entry]).map((a): Said => [a, s.final!]) }, { router: s.final_router ?? s.final }];
    }).filter((c) => !/^\s*NO_REPLY\s*$/m.test(c.router!));
  const seen: Record<string, number> = { open: 0, choices: 0, silent: 0, awaitPrompt: 0, reactOnly: 0, nextMarker: 0, replyOk: 0 };
  // Nur das Netz lief: Das Gedächtnis weicht gewollt ab, siehe oben.
  const shape = (c: Case, { memory, ...rest }: Composed) => ({ ...rest, ...(c.net && !c.steps && !c.end ? {} : { memory }) });
  for (const [what, some] of cases) {
    const compared = values.group(what);
    for (const c of some) {
      const got = run(c);
      await compared.same(shape(c, got), () => shape(c, shipped(c)), JSON.stringify(c));
      for (const k of Object.keys(seen)) if (got[k as keyof Composed]) seen[k]!++;
    }
    compared.end();
  }
  for (const c of drills) assert.deepEqual(shape(c, run(c)), shape(c, shipped(c)), JSON.stringify(c));
  const total = cases.reduce((n, [, some]) => n + some.length, 0);
  assert.ok(total > 4000 && Object.values(seen).every((n) => n > 5), `${total} ${JSON.stringify(seen)}`);
});
