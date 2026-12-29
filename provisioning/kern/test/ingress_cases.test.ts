// Alle Eingangs-Fälle des Repos und ausgewählte Verteiler-Fälle gegen den ganzen Kern (Runner: ingress_runner.ts, Knoten-Namen: ingress_steps.ts).
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { test } from 'node:test';
import { loadE2eCases, specProblem } from './e2e_runner.ts';
import { checkNodes, checkRoute, checkTexts, loadIngressCases, pickRouteCases, routeCase, startIngress } from './ingress_runner.ts';
import type { IngressCase } from './ingress_runner.ts';
import { nodesOf, probeOf } from './ingress_steps.ts';
import type { Observed } from './ingress_steps.ts';

// Fälle nur für den Kern: In real_ingress_cases*.json spielte sie auch der Treiber für n8n.
const OWN: IngressCase[] = [
  { id: 'draft-fail', name: 'Telegram lehnt die Denk-Anzeige ab: Die Antwort kommt trotzdem', kind: 'node_ran', text: '__mock_slow_answer_short__', fail_tg: { method: 'sendMessageDraft' },
    expect_tg_method: 'sendMessageDraft', expected_node: 'Send a text message', expect_texts: ['Kurz nachgedacht.'] },
  { id: 'memory-all-rounds', name: 'Zwei Werkzeug-Runden in einer Nachricht: beide im Gedächtnis, die nächste Nachricht liest sie', kind: 'node_ran',
    before: [{ text: '__mock_two_tool_rounds__', answer: 'Zwei Runden ok' }], text: '__mock_thinking_binding__', expect_texts: ['Bindung ok'],
    check_sql: `SELECT count(*) FILTER (WHERE id < last AND message #> '{tool_calls,0}' IS NOT NULL) = 2
        AND count(*) FILTER (WHERE id < last AND message->>'type' = 'tool' AND message::text LIKE '%Zwei Runden ok%') = 2
      FROM (SELECT *, max(id) FILTER (WHERE message->>'type' = 'human') OVER () AS last FROM agent.orchestrator_chat_memory WHERE session_id = '880055071') h` },
  { id: 'gt05', name: 'Ein Kind kommt nicht zu den Erinnerungen: Der Vermittler antwortet selbst', kind: 'node_ran', as_child: true, chat_id: 880055201, text: 'Erinnere mich bitte morgen an die Schule.',
    scenarios: [{ match: 'morgen an die Schule', calls: [{ tool: 'Call_agent_monitor_' }] }],
    expected_sub: 'agent.monitor', expected_node: 'Household only', expected_not_ran: ['Monitor Agent'], expect_texts: ['nur den Erwachsenen'] },
  { id: 'ri210', name: 'Karte über den Eingang, Ja: eine Zeile, Knöpfe und Sperre weg, eine Antwort', kind: 'hitl', text: 'Kernprobe eins Stelle vormerken', gate_decision: 'approve',
    scenarios: [{ match: 'Kernprobe eins', calls: [{ tool: 'Call_agent_career_advisor_' }, { tool: 'tool_record_job_match', args: { title: 'Kernprobe eins Stelle vormerken', employer: 'Beispiel GmbH' } }], final: 'Kernprobe eins steht auf der Liste.' }],
    expect_answer: 'Kernprobe eins steht auf der Liste.', check_sql: "SELECT count(*) = 1 FROM career.job_matches WHERE title = 'Kernprobe eins Stelle vormerken' AND employer = 'Beispiel GmbH'",
    post_sql: "DELETE FROM career.job_matches WHERE title = 'Kernprobe eins Stelle vormerken'; DELETE FROM agent.chat_prompts WHERE chat_id = '880055071';" },
];
const CASES = [...loadIngressCases(), ...OWN];
const SHARDS = 5;

// Fälle, denen im Kern noch etwas fehlt. Sie laufen mit und zählen als ungeprüft; wird einer grün, ist der Test rot und die Zeile muss weg.
const UNCHECKED: Record<string, string[]> = {
  'ein Befehl trennt das Bündel (agent.fn_claim_update); heute bleibt es zusammen': ['ri49'],
  'die Karte des Falls ist leer; der Kern sendet nichts Leeres': ['ri136'],
};
// ri52 prüft einen Knoten-Fehler, den es im Kern nicht gibt; ersetzt durch „Datenbank weg“ (ingress_poll) und „Beanspruchen scheitert, dann klappt es“ (ingress_queue).
const REPLACED = ['ri52'];
const reasonOf = (id: string): string | undefined => Object.entries(UNCHECKED).find(([, ids]) => ids.includes(id))?.[0];

test('jeder Fall ist geladen, jede Ausnahme nennt einen Fall genau einmal', () => {
  assert.equal(CASES.length, 264);
  const listed = [...Object.values(UNCHECKED).flat(), ...REPLACED];
  assert.deepEqual(listed.filter((id, i) => listed.indexOf(id) !== i || !CASES.some((c) => c.id === id)), []);
});

// Fälle, die vorher nur gegen gebaute Abläufe liefen (Vergleichs-Lauf, infra_cases.json, feste Fälle von mock_route_test.ps1).
const RESCUED = ['draft-fail', 'memory-all-rounds', 'gt01', 'gt03', 'gt04', 'gt05', 'gt06', 'gt07', 'gt08', 'ri210', 'ri211', 'oc84', 'oc85', 'oc86',
  'me01', 'me02', 'me03', 'me04', 'me05', 'se01', 'se02', 'se03'];
test('jeder gerettete Fall läuft im Kern: als Eingangs-Fall, als Schreib-Fall mit seinen Nachrichten oder als Test mit seiner Kennung', () => {
  const titles = [...readFileSync(join(import.meta.dirname, 'restart.test.ts'), 'utf8').matchAll(/^test\('(\w+): /gm)].map((m) => m[1]!);
  const played = [...CASES.map((c) => c.id), ...loadE2eCases().filter((c) => !specProblem(c.spec, 'kern')).map((c) => c.spec.id), ...titles];
  assert.deepEqual(RESCUED.filter((id) => !played.includes(id)), []);
});

test('Verteiler-Fälle: jedes Ziel ist dabei, die Felder kommen übersetzt an, ein unbekanntes Feld bricht ab', () => {
  assert.deepEqual([...new Set(CASES.filter((c) => c.kind === 'route').map((c) => c.expected_route ?? 'ohne'))].toSorted(),
    ['career_advisor', 'estate_advisor', 'finance', 'finance_advisor', 'guide', 'monitor', 'ohne', 'paperless_assistant']);
  const turn = { human: 'Hallo', agent: 'agent.finance', output: 'Ja?' };
  assert.deepEqual(routeCase({ id: 'x', name: 'n', task: 'Frage', chat_id: 'test_x', expected_route: null, setup_sql: 'A', precondition_sql: 'B', teardown_sql: 'C', router_history: turn, notes: 'egal' }),
    { id: 'x', name: 'n', kind: 'route', text: 'Frage', pre_sql: 'A', precondition_sql: 'B', post_sql: 'C', router_history: [turn] });
  assert.throws(() => routeCase({ id: 'x', task: 'Frage', expected_rout: 'finance' }), /x: unbekanntes Feld expected_rout/);
});

test('Verteiler-Fälle: eine Reaktion ohne Text ist nicht dabei, ein ausgewählter Fall ohne Drehbuch bricht ab', () => {
  const pick = (...all: Record<string, unknown>[]): string[] => pickRouteCases(all, [{ match: 'kontostand' }]).map((c) => c.id);
  const known = { id: 'a', task: 'Mein Kontostand?', expected_route: 'finance' };
  const file = { id: 'datei', task: 'Kontostand [attachment file_id=x type=document ext=csv]', expected_route: 'finance' };
  assert.deepEqual(pick(file, known, { ...file, id: 'vorbereitet', setup_sql: 'A' }), ['a', 'vorbereitet']);
  assert.deepEqual(pick({ id: 'leer', task: 'Danke', expected_route: null, setup_sql: 'A', expect_body_empty: true }, known, { ...known, id: 'zweiter', task: 'Ohne Drehbuch' }), ['a']);
  assert.throws(() => pick(known, { id: 'b', task: 'Wetter?', expected_route: null }, { id: 'c', task: 'Termin?', expected_route: 'monitor' }), /ohne Drehbuch.*: b, c$/);
});

test('der Prüfer meldet ein falsches Ziel, eine Denk-Anzeige nach der Antwort und eine Folge-Bindung, die der Verteiler nicht sah', () => {
  const run = (name: string): Observed['runs'][number] => ({ run_id: name, parent_run_id: null, name, chat_id: '1', state: 'done', error_code: null, task: '', answered: true, steps: [] });
  const draft: Observed['calls'][number] = { method: 'sendMessageDraft', body: { chat_id: '1', text: '' } };
  const answer = { ...draft, method: 'sendMessage' };
  const seen = (agents: string[], calls = [draft, answer]): Observed => ({ chat: '1', owner: '1', data: '', steps: [], runs: ['orchestrator', ...agents].map(run), finished: [], calls, models: [], reactions: [], followup: null, routerMemory: null });
  const wrong = (route: string | null, o: Observed): number => checkRoute({ id: 'x', kind: 'route', ...(route ? { expected_route: route } : {}) }, o).length;
  assert.deepEqual([wrong('finance', seen(['finance'])), wrong(null, seen([]))], [0, 0]);
  assert.deepEqual([wrong('monitor', seen(['finance'])), wrong('finance', seen(['finance', 'monitor'])), wrong('finance', seen([])), wrong(null, seen(['finance']))], [1, 1, 1, 1]);
  assert.deepEqual([wrong(null, seen([], [draft, answer, draft])), wrong(null, seen([], [answer]))], [1, 1]);
  const bound = (...prompts: string[]): number => checkRoute({ id: 'x', kind: 'route', followup_agent: 'agent.finance' }, { ...seen([]), models: prompts.map((system) => ({ system, tools: [] })) }).length;
  const flag = 'open_prompt_agent: none\nfollowup_agent: agent.finance\n';
  assert.deepEqual([bound(flag), bound('followup_agent: none\n', flag), bound('followup_agent: agent.finance_advisor\n'), bound()], [0, 1, 1, 1]);
});

test('jeder Knoten-Name der Fälle hat einen Eintrag', () => {
  assert.deepEqual([...new Set(CASES.flatMap(nodesOf))].filter((n) => !probeOf(n)), []);
});

test('der Prüfer meldet fehlende Knoten, falsche Ausgaben und falsche Texte', () => {
  const call = { method: 'sendMessage', body: { chat_id: '1', text: 'Hallo' }, messageId: 1 };
  const o: Observed = { chat: '1', owner: '1', data: '', steps: [{ update_id: 1, step: 'help' }], runs: [], finished: [], calls: [call], models: [], reactions: [], followup: null, routerMemory: null };
  const c = (more: Partial<IngressCase>): IngressCase => ({ id: 'x', kind: 'node_ran', ...more });
  assert.deepEqual(checkNodes(c({ expected_node: 'Send help', expected_not_node: 'React heart' }), o), []);
  assert.equal(checkNodes(c({ expected_node: 'React heart', expected_not_node: 'Send help' }), o).length, 2);
  assert.equal(checkNodes(c({ expected_node: 'Send help', expected_output_contains: 'nicht da' }), o).length, 1);
  assert.throws(() => checkNodes(c({ expected_node: 'Unbekannter Knoten' }), o), /ohne Eintrag/);
  assert.deepEqual(checkTexts([call], ['Hallo'], ['Tschüss']), []);
  assert.equal(checkTexts([call], ['Tschüss'], ['Hallo']).length, 3);
});

// Zusammenhängende Stücke: Manche Fälle bauen auf dem vorigen auf.
const PART = Math.ceil(CASES.length / SHARDS);
// Eigene Zeitgrenze: Alle Fälle zusammen brauchen auf einem vollen Rechner mehr als die 240 s eines Tests (test.ps1).
test('Fälle', { concurrency: SHARDS, timeout: 900_000 }, async (all) => {
  await Promise.all(Array.from({ length: SHARDS }, (_, i) => all.test(`Teil ${i + 1} von ${SHARDS}`, { concurrency: 1 }, async (t) => {
    const bench = await startIngress();
    try {
      for (const c of CASES.slice(i * PART, (i + 1) * PART)) {
        await t.test(`${c.id} ${c.name ?? ''}`, REPLACED.includes(c.id) ? { skip: 'im Kern durch andere Prüfungen ersetzt' } : {}, async (s) => {
          const errors = await bench.run(c);
          const reason = reasonOf(c.id);
          if (!reason) assert.deepEqual(errors, [], errors.join('\n'));
          else if (errors.length) s.skip(`ungeprüft: ${reason}`);
          else assert.fail(`${c.id} ist grün: Zeile „${reason}“ streichen`);
        });
      }
    } finally { await bench.stop(); }
  })));
});
