// Schreib-Probe: spielt die *_e2e_cases*.json des Repos gegen den Kern und die Claude-Attrappe, tippt auf jeder Karte Ja und prüft danach
// die Datenbank (verify_sql gegen expect). Vorbereiten, Ausführen und Aufräumen macht der Fall-Läufer (case_runner.ts).
// Ob das echte Modell die Werkzeuge so ruft, zeigt sie nicht: Diese Läufe kosten Geld und gehören ins Owner-Fenster.
import { readdirSync } from 'node:fs';
import { basename, dirname, join } from 'node:path';
import type { Queryable } from '../src/types.ts';
import { judge, loadScenarios, pickScenario, readList, resolveDatePlaceholders } from './case_runner.ts';
import type { AgentCase, CaseDeps, CaseRun, LoadedCase, Scenario } from './case_runner.ts';
import { REPO } from './helpers.ts';

// is_negative: Die Datenbank muss ablehnen. adjust („Anpassen“ statt Ja) kennt nur ein Fall der Finanzen.
export interface E2eCase extends AgentCase { verify_sql: string; expect: number; is_negative?: boolean; adjust?: unknown }
export interface LoadedE2eCase { file: string; agent: string; spec: E2eCase }

// Mit Ordner, denn e2e_cases gibt es bei zwei Paketen. Teile (e2e_cases_loan) gehören zur selben Suite.
const E2E_SUITE_AGENT: Record<string, string> = {
  'career/career_e2e_cases': 'career_advisor', 'core/monitor_e2e_cases': 'monitor', 'core/services_e2e_cases': 'guide',
  'estate/e2e_cases': 'estate_advisor', 'finance/e2e_cases': 'finance', 'finance/advisor_e2e_cases': 'finance_advisor',
};

export function loadE2eCases(): LoadedE2eCase[] {
  const root = join(REPO, 'tests', 'agent');
  const seen = new Set<string>();
  return readdirSync(root, { recursive: true, encoding: 'utf8' }).filter((f) => /e2e_cases(_[a-z0-9_]+)?\.json$/.test(f)).sort().flatMap((path) => {
    const file = path.replaceAll('\\', '/');
    const agent = E2E_SUITE_AGENT[`${dirname(file)}/${basename(file).replace(/(e2e_cases)(_[a-z0-9_]+)?\.json$/, '$1')}`];
    if (!agent) throw new Error(`${file}: steht nicht in E2E_SUITE_AGENT`);
    return readList<E2eCase>(join(root, path)).map((raw) => {
      const spec = resolveDatePlaceholders(raw);
      if (!spec.task || !spec.verify_sql || typeof spec.expect !== 'number') throw new Error(`${file}: ${spec.id} braucht task, verify_sql und expect`);
      if (seen.has(`${agent}/${spec.id}`)) throw new Error(`${file}: Fall-id ${spec.id} doppelt`);
      seen.add(`${agent}/${spec.id}`);
      return { file, agent, spec };
    });
  });
}

// Eigene Szenarien nur, wo das Repo keins hat, das bis zum Schreiben führt. In tests/mock_llm/ gälten sie als verwaist (mock_lint C2).
export const loadE2eScenarios = (): Scenario[] =>
  [...loadScenarios(), ...readList<Scenario>(join(import.meta.dirname, 'fixtures', 'cases', 'e2e_scenarios.json')).map((s) => resolveDatePlaceholders(s))];

// Schreib-Fälle nennen kein erwartetes Werkzeug, der Fall-Läufer ließe sie ohne Szenario still aus. Es gilt darum das erste des Szenarios.
export const asCases = (cases: readonly LoadedE2eCase[], scenarios: readonly Scenario[]): LoadedCase[] =>
  cases.map((c) => ({ ...c, spec: { ...c.spec, expected_tool: pickScenario(c.spec, scenarios)?.calls?.[0]?.tool ?? 'ein Werkzeug' } }));

const isRefusal = (c: CaseRun['calls'][number]): boolean => typeof c.result === 'object' && c.result !== null && (c.result as { ok?: unknown }).ok === false;

// Fingerabdruck jeder Tabelle, ohne Zeitstempel der letzten Änderung. Nicht dabei: was der Fall-Läufer vor jedem Fall leert (Gedächtnis,
// Karten), die Mitschrift der Läufe und ihrer Kosten, der Zähler für den Menü-Knopf.
async function fingerprint(admin: Queryable): Promise<Map<string, string>> {
  const tables = await admin.many<{ name: string }>(`SELECT format('%I.%I', schemaname, tablename) AS name FROM pg_tables
    WHERE schemaname NOT IN ('pg_catalog', 'information_schema') AND schemaname !~ '^pg_' AND tablename !~ '_chat_memory$'
      AND (schemaname, tablename) NOT IN (('agent', 'runs'), ('agent', 'run_steps'), ('agent', 'hitl_cards'), ('agent', 'hitl_pending'), ('core', 'llm_usage'), ('core', 'menu_refresh'))`);
  const rows = await admin.many<{ name: string; hash: string }>(tables.map(({ name }) =>
    `SELECT '${name}' AS name, md5(string_agg(x.r, '' ORDER BY x.r)) AS hash FROM (SELECT (to_jsonb(t) - '{updated_at,status_changed_at,projected_at}'::text[])::text AS r FROM ${name} t) x`).join(' UNION ALL '));
  return new Map(rows.map((r) => [r.name, r.hash]));
}

// Ergänzt den Fall-Läufer um den Blick in die Datenbank: nach dem Lauf verify_sql, nach dem Aufräumen der Vergleich mit dem Stand davor.
export function e2eDeps(base: CaseDeps, admin: Queryable): CaseDeps {
  let before = new Map<string, string>();
  return {
    ...base,
    async prepare(spec) {
      if ((spec as E2eCase).adjust !== undefined) throw new Error('adjust spielt dieser Läufer noch nicht');
      // Erst der leere Stand dieses Falls (Absender, Einrichtung), dann die eigentliche Vorbereitung.
      const { setup_sql: _setup, precondition_sql: _precondition, ...bare } = spec;
      await base.prepare(bare);
      before = await fingerprint(admin);
      await base.prepare(spec);
    },
    async execute(agent, spec) {
      const { verify_sql, expect, is_negative } = spec as E2eCase;
      const run = await base.execute(agent, spec);
      const errors: string[] = [];
      const refused = run.calls.filter(isRefusal);
      if (is_negative && !refused.length) errors.push('Ablehnung erwartet, keine erhalten');
      if (!is_negative) errors.push(...refused.map((c) => `${c.tool} lehnte ab: ${JSON.stringify(c.result)}`));
      const planned = (pickScenario(spec, base.scenarios)?.calls ?? []).map((c) => c.tool).join(', ');
      const called = run.calls.map((c) => c.tool).join(', ');
      if (called !== planned) errors.push(`gerufen: ${called || 'nichts'}, geplant: ${planned}`);
      const found = Number(Object.values((await admin.one<Record<string, string | number>>(verify_sql.replace(/;\s*$/, ''))) ?? {})[0]);
      if (found !== expect) errors.push(`verify_sql: erwartet ${expect}, gefunden ${found}`);
      if (errors.length) throw new Error([...judge(spec, run), ...errors].join(' | '));
      return run;
    },
    async cleanup(spec) {
      await base.cleanup(spec);
      const after = await fingerprint(admin);
      const left = [...new Set([...before.keys(), ...after.keys()])].filter((name) => before.get(name) !== after.get(name));
      if (left.length) throw new Error(`nicht wie vorher: ${left.join(', ')}`);
    },
  };
}
