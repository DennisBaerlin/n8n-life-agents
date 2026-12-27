// Alle Eingangs-Fälle des Repos gegen den ganzen Kern (Runner: ingress_runner.ts, Knoten-Namen: ingress_steps.ts).
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { checkNodes, checkTexts, loadIngressCases, startIngress } from './ingress_runner.ts';
import type { IngressCase } from './ingress_runner.ts';
import { nodesOf, probeOf } from './ingress_steps.ts';
import type { Observed } from './ingress_steps.ts';

const CASES = loadIngressCases();
const SHARDS = 5;

// Fälle, denen im Kern noch etwas fehlt. Sie laufen mit und zählen als ungeprüft; wird einer grün, ist der Test rot und die Zeile muss weg.
const UNCHECKED: Record<string, string[]> = {
  'Welle M: llm_probe fehlt': ['ri115', 'ri116'],
  'ein Befehl trennt das Bündel (agent.fn_claim_update); heute bleibt es zusammen': ['ri49'],
  'die Karte des Falls ist leer; der Kern sendet nichts Leeres': ['ri136'],
};
// ri52 prüft einen Knoten-Fehler, den es im Kern nicht gibt; ersetzt durch „Datenbank weg“ (ingress_poll) und „Beanspruchen scheitert, dann klappt es“ (ingress_queue).
const REPLACED = ['ri52'];
const reasonOf = (id: string): string | undefined => Object.entries(UNCHECKED).find(([, ids]) => ids.includes(id))?.[0];

test('jeder Fall ist geladen, jede Ausnahme nennt einen Fall genau einmal', () => {
  assert.equal(CASES.length, 221);
  const listed = [...Object.values(UNCHECKED).flat(), ...REPLACED];
  assert.deepEqual(listed.filter((id, i) => listed.indexOf(id) !== i || !CASES.some((c) => c.id === id)), []);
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
