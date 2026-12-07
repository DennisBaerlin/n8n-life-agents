// parity.test.mjs: die Fälle des Karriere-Beraters (tests/agent/career/career_cases.json) laufen durch den Kern, mit denselben
// Antworten der KI-Attrappe (tests/mock_llm/scenarios*.json) und derselben Wertung wie der gratis n8n-Lauf
// (scripts/dev/mock_route_test.ps1): das erwartete Werkzeug wird gerufen, seine Eingaben passen; ohne erwartetes Werkzeug
// läuft kein tool_*. Jede Karte wird wie dort abgelehnt, geschrieben wird also nichts.
// Fälle ohne Szenario brauchen das echte Modell und laufen nur im bezahlten Lauf (README, Abschnitt Bezahlte Fälle).
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { makeAgentRunner } from '../src/agent.mjs';
import { makeHitl } from '../src/hitl.mjs';
import { custom, services } from '../src/tools/index.mjs';
import careerAdvisor from '../src/gen/agents/career_advisor.gen.mjs';
import { OWNER, REPO, lastCard, setup, sleep, tgCalls } from './helpers.mjs';

const cases = JSON.parse(readFileSync(join(REPO, 'tests/agent/career/career_cases.json'), 'utf8'));
const scenarios = readdirSync(join(REPO, 'tests/mock_llm')).filter((f) => /^scenarios(_\w+)?\.json$/.test(f))
  .flatMap((f) => JSON.parse(readFileSync(join(REPO, 'tests/mock_llm', f), 'utf8')));
// Das Szenario eines Falls wie in der Attrappe: längster match, der im Auftrag steht.
function scenarioOf(c) {
  const hits = scenarios.filter((s) => typeof s.match === 'string' && c.task.toLowerCase().includes(s.match.toLowerCase()));
  return hits.sort((a, b) => b.match.length - a.match.length)[0] || null;
}
const offered = new Set(careerAdvisor.tools.map((t) => t.name));
// Im Kern prüfbar: Szenario vorhanden und es ruft nur Werkzeuge des Beraters (Übergaben an andere Agenten wählt der Router in n8n).
const runnable = cases.filter((c) => { const s = scenarioOf(c); return s && (s.calls || []).every((k) => offered.has(k.tool)); });

// Eingabe-Vergleich wie Test-ToolArgs der n8n-Suiten: ohne Groß-/Kleinschreibung, Teilstring in beide Richtungen, Zahlen mit Toleranz.
function argsMatch(expected, actual) {
  return Object.entries(expected || {}).every(([key, want]) => {
    const have = actual ? actual[key] : undefined;
    if (have === undefined || have === null || have === '') return false;
    if (typeof want === 'number') return Math.abs(Number(have) - want) <= 0.0001;
    const a = String(want).toLowerCase(); const b = String(have).toLowerCase();
    return a.includes(b) || b.includes(a);
  });
}

let env; let runner; let stopTapping = false; const bundle = [];
before(async () => {
  env = await setup(null, { llmPort: 8098, tgPort: 8099 });
  const hitl = makeHitl({ db: env.db, tg: env.tg, ownerChatId: OWNER, waitMs: 5000 });
  runner = makeAgentRunner({ db: env.db, llm: env.llm, tg: env.tg, hitl, services, custom });
  // Lehnt jede neue Karte ab, wie der Routing-Lauf der n8n-Suiten.
  (async () => {
    const seen = new Set();
    while (!stopTapping) {
      const card = lastCard(0, OWNER);
      if (card && !seen.has(card.token)) { seen.add(card.token); await hitl.onTap({ data: `hitl:${card.token}:d`, chatId: OWNER, chatType: 'private' }); }
      await sleep(25);
    }
  })();
});
after(async () => {
  stopTapping = true;
  writeFileSync('/tmp/kern_judge_bundle.json', JSON.stringify(bundle, null, 2));
  if (env) await env.stop();
});

test('es gibt prüfbare Fälle, und kein Fall wird still ausgelassen', () => {
  assert.ok(runnable.length >= 6, `nur ${runnable.length} Fälle prüfbar`);
});

for (const c of runnable) {
  test(`${c.id}: ${c.name}`, async () => {
    if (c.chat_history) {
      for (const m of c.chat_history.messages) {
        await env.db.one(`INSERT INTO agent.${c.chat_history.table} (session_id, message) VALUES ($1, $2::jsonb)`, [c.chat_id, m]);
      }
    }
    const result = await runner.run(careerAdvisor, { task: c.task, chat_id: c.chat_id, call_depth: '1' });
    const steps = (result.steps || []).filter((s) => s.input);
    const hit = steps.find((s) => s.tool === c.expected_tool);
    // Zeile im Format von tests/agent/judge_bundle.json: dieselbe Vorlage bewertet später n8n- und Kern-Antworten.
    bundle.push({ id: c.id, name: c.name, task: c.task, expected_behavior: c.expected_behavior, expected_tool: c.expected_tool,
      det_pass: null, actual_tool: hit ? hit.tool : (steps[0] ? steps[0].tool : null), actual_tool_input: hit ? hit.input : null,
      actual_tool_output: hit ? hit.result : null, other_write_tools: steps.filter((s) => s !== hit && /^tool_/.test(s.tool)).map((s) => s.tool),
      read_tools: steps.filter((s) => !/^tool_/.test(s.tool)).map((s) => s.tool), actual_output: result.output ?? null, suite: 'career-kern' });
    if (c.expected_tool === null) {
      assert.deepEqual(steps.filter((s) => /^tool_/.test(s.tool)).map((s) => s.tool), [], 'kein Schreib-Werkzeug erwartet');
    } else {
      assert.ok(hit, `erwartet ${c.expected_tool}, gerufen: ${steps.map((s) => s.tool).join(', ') || 'nichts'}`);
      assert.ok(argsMatch(c.expected_tool_args, hit.input), `Eingaben passen nicht: ${JSON.stringify(hit.input)}`);
      assert.notEqual(hit.result && hit.result.reason, 'tool_failed', 'das Werkzeug ist im Kern nicht abgestürzt');
    }
    assert.equal(typeof result.output, 'string');
    bundle[bundle.length - 1].det_pass = true;
  });
}
