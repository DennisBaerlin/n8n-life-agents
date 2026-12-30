// Schreib-Probe: spielt die *_e2e_cases*.json des Repos gegen den Kern und die Claude-Attrappe, tippt auf jeder Karte Ja (oder was outcome sagt)
// und prüft danach die Datenbank (verify_sql gegen expect). Vorbereiten, Ausführen und Aufräumen macht der Fall-Läufer (case_runner.ts).
// Ob das echte Modell die Werkzeuge so ruft, zeigt sie nicht: Diese Läufe kosten Geld und gehören ins Owner-Fenster.
import assert from 'node:assert/strict';
import { existsSync, readdirSync } from 'node:fs';
import { basename, dirname, join } from 'node:path';
import type { TestContext } from 'node:test';
import { isDeepStrictEqual } from 'node:util';
import { makeHttp } from '../src/http.ts';
import { KernError } from '../src/types.ts';
import type { HttpClient, HttpReply, Json, JsonObject, Queryable } from '../src/types.ts';
import { CASE_OWNER, caseHousehold, formatReport, judge, kernDeps, loadCases, loadScenarios, pickScenario, readList, runCases } from './case_runner.ts';
import type { AgentCase, CaseDeps, CaseRun, LoadedCase, Scenario, SentMessage } from './case_runner.ts';
import { REPO, collectLog, freshDb, kern, mocks, resolveDatePlaceholders } from './helpers.ts';
import { absoluteDays } from './tool_bench.ts';

// is_negative: Die Datenbank muss ablehnen. adjust: „Anpassen“ statt Ja, dann dieser Text; auf der zweiten Karte sind nur diese Zeilen anders.
// scenarios: Antworten der Attrappe, die nur dieser Fall braucht. sent: alle Nachrichten des Laufs mit ganzem Text, in dieser Reihenfolge;
// eine mehr oder eine weniger ist rot; ein Tag steht dort als {{heute-1|de}} (tool_bench.ts) oder, wo der Abstand wandert, als
// {{tag:0d@1|de}} bzw. {{tag:+14m@1|monat}} (Ausdruck wie in {{date:…}}). Pflicht, sobald das Paket im Dienst läuft: Dort vergleicht kein n8n-Lauf mehr die Karten.
export interface E2eCase extends AgentCase {
  verify_sql: string; expect: number; is_negative?: boolean; adjust?: { text: string; changes: string[] }; scenarios?: Scenario[]; sent?: SentMessage[];
}
export interface LoadedE2eCase { file: string; agent: string; spec: E2eCase }

// Mit Ordner, denn e2e_cases gibt es bei zwei Paketen. Teile (e2e_cases_loan) gehören zur selben Suite.
const E2E_SUITE_AGENT: Record<string, string> = {
  'career/career_e2e_cases': 'career_advisor', 'core/monitor_e2e_cases': 'monitor', 'core/services_e2e_cases': 'guide',
  // Die Plan-Werkzeuge des Kerns, die nur dieser Berater führt.
  'core/plan_e2e_cases': 'finance_advisor',
  'estate/e2e_cases': 'estate_advisor', 'finance/e2e_cases': 'finance', 'finance/advisor_e2e_cases': 'finance_advisor',
};

const MONTHS = ['Januar', 'Februar', 'März', 'April', 'Mai', 'Juni', 'Juli', 'August', 'September', 'Oktober', 'November', 'Dezember'];
export const spokenDays = (text: string): string => text.replace(/\{\{tag:([^}|]+)\|(de|monat)\}\}/g, (_all, day: string, form: string) => {
  const [y, m, d] = resolveDatePlaceholders(`{{date:${day}}}`).split('-') as [string, string, string];
  return form === 'de' ? `${d}.${m}.${y}` : `${MONTHS[Number(m) - 1]} ${y}`;
});

export function specProblem(spec: Partial<E2eCase>, runtime: string | undefined): string | null {
  if (!spec.task || !spec.verify_sql || typeof spec.expect !== 'number') return 'braucht task, verify_sql und expect';
  return runtime === 'kern' && !spec.sent ? 'braucht sent (Paket läuft im Dienst)' : null;
}

export function loadE2eCases(): LoadedE2eCase[] {
  const root = join(REPO, 'tests', 'agent');
  const seen = new Set<string>();
  return readdirSync(root, { recursive: true, encoding: 'utf8' }).filter((f) => /e2e_cases(_[a-z0-9_]+)?\.json$/.test(f)).sort().flatMap((path) => {
    const file = path.replaceAll('\\', '/');
    const agent = E2E_SUITE_AGENT[`${dirname(file)}/${basename(file).replace(/(e2e_cases)(_[a-z0-9_]+)?\.json$/, '$1')}`];
    if (!agent) throw new Error(`${file}: steht nicht in E2E_SUITE_AGENT`);
    const manifest = join(REPO, 'packages', dirname(file), 'manifest.json');
    const runtime = existsSync(manifest) ? readList<{ runtime?: string }>(manifest)[0]!.runtime : undefined;
    return readList<E2eCase>(join(root, path)).map((raw) => {
      const spec = resolveDatePlaceholders(raw);
      if (spec.sent) spec.sent = JSON.parse(spokenDays(absoluteDays(JSON.stringify(spec.sent), process.env.MOCK_LLM_TODAY!))) as SentMessage[];
      const problem = specProblem(spec, runtime);
      if (problem) throw new Error(`${file}: ${spec.id} ${problem}`);
      if (seen.has(`${agent}/${spec.id}`)) throw new Error(`${file}: Fall-id ${spec.id} doppelt`);
      seen.add(`${agent}/${spec.id}`);
      return { file, agent, spec };
    });
  });
}

// Eigene Szenarien nur, wo das Repo keins hat, das bis zum Schreiben führt. In tests/mock_llm/ gälten sie als verwaist (mock_lint C2).
export const loadE2eScenarios = (): Scenario[] =>
  [...loadScenarios(), ...loadE2eCases().flatMap((c) => c.spec.scenarios ?? []), ...readList<Scenario>(join(import.meta.dirname, 'fixtures', 'cases', 'e2e_scenarios.json')).map((s) => resolveDatePlaceholders(s))];

// Die *_cases*.json des Repos (ohne Schreiben) für die gewählten Agenten.
export async function repoCases(t: TestContext, wanted: (agent: string) => boolean): Promise<void> {
  const packagesDir = join(REPO, 'packages');
  // Mit den eigenen Szenarien: Das der Ruerup-Rente (tc25) nennt im Repo die geprüften Werte nicht.
  const scenarios = loadE2eScenarios();
  const m = await mocks(scenarios as unknown as JsonObject[]);
  t.after(() => m.stop());
  const { db, admin, drop } = await freshDb();
  t.after(drop);
  await caseHousehold(db, admin, packagesDir);
  const k = await kern({ db, packagesDir, ownerChatId: CASE_OWNER, mocks: m, http: quietMarket().http });
  try {
    const report = await runCases(loadCases().filter((c) => wanted(c.agent)), kernDeps({ kern: k, db, admin, mocks: m, scenarios }));
    t.diagnostic(formatReport(report));
    assert.ok(report.ok && report.passed.length > 0, formatReport(report));
  } finally { await k.stop({ waitMs: 0 }); }
}

// Ein echter Kurs stünde jeden Tag anders auf der Karte: Yahoo kennt hier genau ein Papier, und kein Fall kommt sonst ins Netz. asked nennt,
// was darüber hinaus gefragt wurde.
export function quietMarket(painterUrl?: string): { http: HttpClient; asked: string[] } {
  const asked: string[] = [];
  const own = makeHttp({ allow: painterUrl ? [painterUrl] : [] }, { log: collectLog().log });
  const reply = (body: Json): HttpReply => ({ status: 200, contentType: 'application/json', body: Buffer.from(JSON.stringify(body)), json: <T>() => body as T });
  return { asked, http: { async request(req) {
    if (painterUrl && req.url.startsWith(painterUrl)) return own.request(req);
    const url = new URL(req.url);
    if (url.hostname !== 'query1.finance.yahoo.com') { asked.push(url.host); throw new KernError('http', 'http_unreachable'); }
    if (url.pathname.endsWith('/search')) return reply({ quotes: url.searchParams.get('q') === 'IE00BK5BQT80' ? [{ symbol: 'VWCE.DE' }] : [] });
    return url.pathname.endsWith('/VWCE.DE')
      ? reply({ chart: { result: [{ meta: { currency: 'EUR', regularMarketPrice: 110, exchangeName: 'GER', longName: 'Vanguard FTSE All-World' } }] } })
      : reply({ chart: { result: null } });
  } } };
}

// Schreib-Fälle nennen kein erwartetes Werkzeug, der Fall-Läufer ließe sie ohne Szenario still aus. Es gilt darum das erste des Szenarios.
export const asCases = (cases: readonly LoadedE2eCase[], scenarios: readonly Scenario[]): LoadedCase[] => cases.map((c) => {
  const scenario = pickScenario(c.spec, scenarios);
  return { ...c, spec: { ...c.spec, expected_tool: scenario ? scenario.calls?.map((call) => call.tool).find((tool) => tool.startsWith('tool_')) ?? null : 'ein Werkzeug' } };
});

// Nur die Zeilen, die sich unterscheiden; liegt es nur an Reihenfolge oder Zahl, alles.
export function sentDiff(wanted: readonly SentMessage[], got: readonly SentMessage[]): string {
  const [a, b] = [wanted, got].map((list) => list.flatMap((m) => m.text.split('\n').map((line) => `${m.to}: ${line}`))) as [string[], string[]];
  const [gone, added] = [a.filter((l) => !b.includes(l)), b.filter((l) => !a.includes(l))];
  return gone.length + added.length ? `erwartet ${JSON.stringify(gone)}, gesendet ${JSON.stringify(added)}` : `erwartet ${JSON.stringify(wanted)}, gesendet ${JSON.stringify(got)}`;
}

const isRefusal = (c: CaseRun['calls'][number]): boolean => typeof c.result === 'object' && c.result !== null && (c.result as { ok?: unknown }).ok === false;

// Fingerabdruck jeder Tabelle, ohne Zeitstempel der letzten Änderung. Nicht dabei: was der Fall-Läufer vor jedem Fall leert (Gedächtnis,
// Karten, Fragen), die Mitschriften (Läufe und ihre Kosten, gelöschte Buchungen), der Zähler für den Menü-Knopf.
async function fingerprint(admin: Queryable): Promise<Map<string, string>> {
  const tables = await admin.many<{ name: string }>(`SELECT format('%I.%I', schemaname, tablename) AS name FROM pg_tables
    WHERE schemaname NOT IN ('pg_catalog', 'information_schema') AND schemaname !~ '^pg_' AND tablename !~ '_chat_memory$'
      AND (schemaname, tablename) NOT IN (('agent', 'runs'), ('agent', 'run_steps'), ('agent', 'hitl_cards'), ('agent', 'hitl_pending'), ('agent', 'chat_prompts'),
        ('core', 'llm_usage'), ('core', 'menu_refresh'), ('finance', 'transaction_audit'))`);
  const rows = await admin.many<{ name: string; hash: string }>(tables.map(({ name }) =>
    `SELECT '${name}' AS name, md5(string_agg(x.r, '' ORDER BY x.r)) AS hash FROM (SELECT (to_jsonb(t) - '{updated_at,status_changed_at,projected_at}'::text[])::text AS r FROM ${name} t) x`).join(' UNION ALL '));
  return new Map(rows.map((r) => [r.name, r.hash]));
}

// Was agent.fn_clear_e2e_data nach den Fällen der Finanzen stehen lässt, weil dort keine Probe-Marke steht: von Hand genannte Kurse und die
// Merker gesendeter Hinweise.
const FINANCE_REST = ['core.notification_state', 'finance.currencies', 'finance.fx_rates', 'finance.market_prices'];

// Ergänzt den Fall-Läufer um den Blick in die Datenbank: nach dem Lauf verify_sql, nach dem Aufräumen der Vergleich mit dem Stand davor.
// adjusting tippt auf jeder Karte „Anpassen“.
export function e2eDeps(base: CaseDeps, adjusting: CaseDeps, admin: Queryable): CaseDeps {
  let before = new Map<string, string>();
  let rest: string[] = [];
  const planned = (spec: AgentCase) => pickScenario(spec, base.scenarios)?.calls ?? [];

  // Welche Zeilen sich zwischen den Karten ändern: genau die genannten, jede steht auf beiden.
  async function cardChange(first: CaseRun, second: CaseRun, changes: readonly string[]): Promise<string[]> {
    const [a, b] = [first.cards, second.cards].map((cards) => (cards[0] ?? '').split('\n'));
    const labels = (await admin.many<{ text: string }>("SELECT text FROM core.ui_texts WHERE lang = 'de' AND key = ANY($1)", [changes])).map((r) => r.text);
    const label = (line: string): string => labels.find((l) => line.includes(l)) ?? line;
    const [gone, added] = [a!.filter((l) => !b!.includes(l)).map(label).sort(), b!.filter((l) => !a!.includes(l)).map(label).sort()];
    const wanted = JSON.stringify(labels.toSorted());
    return JSON.stringify(gone) === wanted && JSON.stringify(added) === wanted ? [] : [`zweite Karte: weg ${JSON.stringify(gone)}, neu ${JSON.stringify(added)}, erwartet ${wanted}`];
  }

  return {
    ...base,
    async prepare(spec) {
      // Erst der leere Stand dieses Falls (Absender, Einrichtung), dann die eigentliche Vorbereitung.
      const { setup_sql: _setup, precondition_sql: _precondition, ...bare } = spec;
      await base.prepare(bare);
      before = await fingerprint(admin);
      await base.prepare(spec);
    },
    async execute(agent, spec) {
      rest = agent.startsWith('finance') ? FINANCE_REST : [];
      const { verify_sql, expect, is_negative, adjust, sent } = spec as E2eCase;
      const { outcome: _outcome, ...undecided } = spec;
      const first = adjust ? await adjusting.execute(agent, undecided) : null;
      const run = await base.execute(agent, adjust ? { ...spec, task: adjust.text } : spec);
      const errors = first ? await cardChange(first, run, adjust!.changes) : [];
      const plan = planned(adjust ? { ...spec, task: adjust.text } : spec);
      if (is_negative && !run.calls.some(isRefusal)) errors.push('Ablehnung erwartet, keine erhalten');
      if (!is_negative) {
        run.calls.forEach((c, i) => {
          if (isRefusal(c) !== (plan[i]?.refused ?? false)) errors.push(isRefusal(c) ? `${c.tool} lehnte ab: ${JSON.stringify(c.result)}` : `${c.tool} sollte ablehnen`);
        });
      }
      run.calls.forEach((c, i) => {
        for (const part of plan[i]?.result ?? []) if (!c.told?.includes(part)) errors.push(`${c.tool}: Ergebnis ohne „${part}“: ${c.told}`);
      });
      const got = [...(first?.sent ?? []), ...(run.sent ?? [])];
      if (sent && !isDeepStrictEqual(got, sent)) errors.push(`Nachrichten: ${sentDiff(sent, got)}`);
      const wanted = plan.map((c) => c.tool).join(', ');
      const called = run.calls.map((c) => c.tool).join(', ');
      if (called !== wanted) errors.push(`gerufen: ${called || 'nichts'}, geplant: ${wanted}`);
      const found = Number(Object.values((await admin.one<Record<string, string | number>>(verify_sql.replace(/;\s*$/, ''))) ?? {})[0]);
      if (found !== expect) errors.push(`verify_sql: erwartet ${expect}, gefunden ${found}`);
      if (errors.length) throw new Error([...judge(spec, run), ...errors].join(' | '));
      return run;
    },
    async cleanup(spec) {
      await base.cleanup(spec);
      const after = await fingerprint(admin);
      const left = [...new Set([...before.keys(), ...after.keys()])].filter((name) => before.get(name) !== after.get(name) && !rest.includes(name));
      if (left.length) throw new Error(`nicht wie vorher: ${left.join(', ')}`);
    },
  };
}
