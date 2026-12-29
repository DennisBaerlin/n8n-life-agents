// Spielt die Fall-Dateien des Repos (tests/agent/**/*_cases*.json) gegen den Kern und die Claude-Attrappe. Felder eines Falls und ihre
// Bedeutung wie im kostenlosen n8n-Lauf (scripts/dev/mock_route_test.ps1, Felder: tests/CLAUDE.md), damit ein Fall in beiden Läufen
// dasselbe prüft. expected_behavior und expect_handover bewertet nur ein echtes Modell.
// Ein Fall ohne passendes Szenario ist nie grün: Die Attrappe antwortete sonst mit ihrem Standard-Text und der Fall prüfte nichts.
import { existsSync, readFileSync, readdirSync } from 'node:fs';
import { basename, join } from 'node:path';
import { setTimeout as pause } from 'node:timers/promises';
import type { KernUnderTest } from '../src/main.ts';
import type { CardOutcome, Db, Json, JsonObject, Message, Queryable } from '../src/types.ts';
import { REPO, installPackages, lastCard, resolveDatePlaceholders, runSql, seedRegistries, sleep, tap, writeFamily } from './helpers.ts';
import type { Mocks, Person } from './helpers.ts';

// ---- Fälle und Szenarien ------------------------------------------------------------------------------------------
// owner_…: Das Mitglied bestätigt, auf der zweiten Karte antwortet der Owner so.
export type CaseOutcome = Exclude<CardOutcome, 'adjust'> | 'owner_declined' | 'owner_expired';
export interface AgentCase {
  id: string; name?: string; task?: string; chat_id?: string | number;
  expected_tool?: string | null; expected_tool_args?: JsonObject; expected_card_contains?: string[]; tolerated_tools?: string[];
  setup_sql?: string; precondition_sql?: string; teardown_sql?: string;
  chat_history?: { table: string; messages: { type: string; content: Json; name?: string; tool_call_id?: string }[] };
  onboarding?: string; package_onboarding?: Record<string, string>;
  // Was mit jeder Karte geschieht; ohne Angabe gilt answer aus kernDeps.
  outcome?: CaseOutcome;
  quarantined?: boolean; timeout_s?: number;
}
export interface LoadedCase { file: string; agent: string; spec: AgentCase }
// refused, result: nur für die Schreib-Probe. Das Werkzeug lehnt ab; diese Texte stehen in seinem Ergebnis.
export interface Scenario { match: string; calls?: { tool: string; args?: JsonObject; refused?: boolean; result?: string[] }[]; final?: string }

// Zuordnung aus den Kopfzeilen der Test-Skripte in scripts/. Der Sicherheits-Satz läuft dort mit der Vorgabe des Buchhalters.
// null: Diese Suite prüft etwas anderes als ein Werkzeug eines Agenten.
export const SUITE_AGENT: Record<string, string | null> = {
  finance_cases: 'finance', advisor_cases: 'finance_advisor', security_cases: 'finance', guide_cases: 'guide', monitor_cases: 'monitor',
  career_cases: 'career_advisor', estate_cases: 'estate_advisor', paperless_cases: 'paperless_assistant', multiturn_cases: null, twin_cases: null,
};

const TIMEOUT_S = 60;
// Der gepaarte Owner der Fall-Dateien und die Absender mit eigener Kennung (test_n8n_state.ps1 TestSenderUids).
export const CASE_OWNER = 880055071;
const CASE_SENDERS: Record<string, string> = { 880055200: 'lena', 880055201: 'lisa' };

export const readList = <T>(file: string): T[] => {
  const parsed = JSON.parse(readFileSync(file, 'utf8').replace(/^\uFEFF/, '')) as T | T[];
  return Array.isArray(parsed) ? parsed : [parsed];
};

export function loadCases(dir = join(REPO, 'tests', 'agent'), suites: Record<string, string | null> = SUITE_AGENT): LoadedCase[] {
  const files = readdirSync(dir, { recursive: true, encoding: 'utf8' }).filter((f) => /_cases(_[a-z0-9_]+)?\.json$/.test(f)).sort();
  if (!files.length) throw new Error(`Keine Fall-Dateien unter ${dir}`);
  const seen = new Map<string, string>();
  const out: LoadedCase[] = [];
  for (const file of files) {
    const suite = basename(file).replace(/(_cases)(_[a-z0-9_]+)?\.json$/, '$1');
    for (const spec of readList<AgentCase>(join(dir, file))) {
      if (!spec.id || !('expected_tool' in spec)) continue;
      const agent = suites[suite];
      if (agent === undefined) throw new Error(`${file}: Die Suite ${suite} steht nicht in SUITE_AGENT`);
      if (agent === null) continue;
      const key = `${suite}/${spec.id}`;
      if (seen.has(key)) throw new Error(`Fall-id ${spec.id} doppelt: ${seen.get(key)} und ${file}`);
      seen.set(key, file);
      out.push({ file, agent, spec: resolveDatePlaceholders(spec) });
    }
  }
  return out;
}

export function loadScenarios(dir = join(REPO, 'tests', 'mock_llm')): Scenario[] {
  return readdirSync(dir).filter((f) => /^scenarios(_[a-z0-9_]+)?\.json$/.test(f)).sort()
    .flatMap((f) => readList<Scenario>(join(dir, f))).filter((s) => typeof s.match === 'string').map((s) => resolveDatePlaceholders(s));
}

// Wie die Attrappe wählt: Teil-Text ohne Groß- und Kleinschreibung in allen Nachrichten des Nutzers, auch den früheren; bei mehreren Treffern
// der längste, bei gleicher Länge der erste.
export function pickScenario(spec: Pick<AgentCase, 'task' | 'chat_history'>, scenarios: readonly Scenario[]): Scenario | undefined {
  const earlier = (spec.chat_history?.messages ?? []).filter((m) => m.type === 'human').map((m) => String(m.content));
  const said = [...earlier, spec.task ?? ''].join('\n').toLowerCase();
  return scenarios.filter((s) => said.includes(s.match.toLowerCase())).toSorted((a, b) => b.match.length - a.match.length)[0];
}
export const hasScenario = (spec: AgentCase, scenarios: readonly Scenario[]): boolean => pickScenario(spec, scenarios) !== undefined;

// ---- Urteil -------------------------------------------------------------------------------------------------------
// result steht im Lauf-Protokoll, bei confidential nur ok und code; told = das ganze Ergebnis, wie es das Modell bekam (nur mit asked).
export interface ToolCall { tool: string; input: Json; result?: Json; code?: string | null; told?: string }
// sent: jede Nachricht dieses Laufs, auch die ohne Knöpfe und die an andere Personen. photo: Karte als Bild, text ist dann ihre Unterschrift.
export interface SentMessage { to: string; text: string; photo?: true }
export interface CaseRun { status: 'done' | 'failed' | 'expired' | 'refused' | 'timeout'; detail?: string; calls: ToolCall[]; cards: string[]; sent?: SentMessage[] }

const isObject = (v: unknown): v is JsonObject => typeof v === 'object' && v !== null && !Array.isArray(v);
// Absagen von src/check_input.ts: Das Werkzeug lief dann nie, das Modell bekam nur eine Fehlermeldung.
const INPUT_REFUSED = /^(input must be an object$|unknown field |missing required field |field \S+ must be )/;
function toolError(call: ToolCall): string | null {
  if (call.code) return call.code;
  return isObject(call.result) && call.result.ok === false && typeof call.result.reason === 'string' && INPUT_REFUSED.test(call.result.reason) ? call.result.reason : null;
}

// Vergleich wie Compare-ArgValue: Zahlen auf 0,0001 genau, Text ohne Groß- und Kleinschreibung und als Teil in beide Richtungen.
export function sameArg(actual: Json | undefined, expected: Json | undefined): boolean {
  const plain = (v: Json | undefined): string => (v === null || v === undefined ? '' : typeof v === 'object' ? JSON.stringify(v) : String(v)).trim();
  const a = plain(actual);
  const e = plain(expected);
  if (a === '') return false;
  const an = Number(a);
  const en = e === '' ? Number.NaN : Number(e);
  if (Number.isNaN(an) !== Number.isNaN(en)) return false;
  if (!Number.isNaN(an)) return Math.abs(an - en) < 0.0001;
  const [al, el] = [a.toLowerCase(), e.toLowerCase()];
  return al.includes(el) || el.includes(al);
}

// Leere Liste = bestanden.
// scripted: was das Szenario vor dem erwarteten Werkzeug ruft (ein Dokument lesen, dann eintragen). Der Fall gilt dem Schritt danach.
export function judge(spec: AgentCase, run: CaseRun, scripted: readonly string[] = []): string[] {
  const errors: string[] = [];
  if (run.status !== 'done') errors.push(`Lauf endete mit ${run.status}${run.detail ? ` (${run.detail})` : ''}`);
  // Freie Abfragen (postgres_select) darf ein Agent vorher stellen; auch der n8n-Lauf wertet nur tool_*.
  const calls = run.calls.filter((c) => c.tool.startsWith('tool_'));
  const names = calls.map((c) => c.tool).join(', ') || 'keins';
  const expected = spec.expected_tool;
  if (expected) {
    const first = calls[scripted.length];
    if (first?.tool !== expected || scripted.some((tool, i) => calls[i]?.tool !== tool)) errors.push(`erwartet zuerst ${[...scripted, expected].join(', ')}, gerufen: ${names}`);
    else if (spec.expected_tool_args) {
      const input = isObject(first.input) ? first.input : {};
      for (const [key, value] of Object.entries(spec.expected_tool_args)) {
        if (!sameArg(input[key], value)) errors.push(`${key}: erwartet ${JSON.stringify(value)}, erhalten ${JSON.stringify(input[key]) ?? 'nichts'}`);
      }
    }
  } else {
    const extra = calls.filter((c) => !(spec.tolerated_tools ?? []).includes(c.tool));
    if (extra.length) errors.push(`kein Werkzeug erwartet, gerufen: ${extra.map((c) => c.tool).join(', ')}`);
  }
  for (const c of run.calls) {
    const problem = toolError(c);
    if (problem) errors.push(`${c.tool} scheiterte: ${problem}`);
  }
  for (const wanted of spec.expected_card_contains ?? []) if (!run.cards.some((card) => card.includes(wanted))) errors.push(`Karte ohne „${wanted}“`);
  return errors;
}

// ---- Lauf ---------------------------------------------------------------------------------------------------------
export interface CaseDeps {
  loaded(agent: string): boolean;
  scenarios: readonly Scenario[];
  prepare(spec: AgentCase): Promise<void>;
  execute(agent: string, spec: AgentCase): Promise<CaseRun>;
  cleanup(spec: AgentCase): Promise<void>;
}
export type SkipReason = 'no_task' | 'agent_not_loaded' | 'no_scenario';
export interface CaseReport {
  passed: string[];
  failed: { id: string; errors: string[] }[];
  quarantined: { id: string; errors: string[] }[];
  skipped: Record<SkipReason, string[]>;
  // Fälle mit erwartetem Werkzeug ohne Szenario: eine Lücke, die den Lauf rot macht.
  uncovered: string[];
  ok: boolean;
}

export async function runCases(cases: readonly LoadedCase[], deps: CaseDeps): Promise<CaseReport> {
  const r: CaseReport = { passed: [], failed: [], quarantined: [], skipped: { no_task: [], agent_not_loaded: [], no_scenario: [] }, uncovered: [], ok: false };
  for (const { agent, spec } of cases) {
    const id = `${agent}/${spec.id}`;
    if (!spec.task) { r.skipped.no_task.push(id); continue; }
    if (!deps.loaded(agent)) { r.skipped.agent_not_loaded.push(id); continue; }
    if (!hasScenario(spec, deps.scenarios)) {
      r.skipped.no_scenario.push(id);
      if (spec.expected_tool && !spec.quarantined) r.uncovered.push(id);
      continue;
    }
    const errors: string[] = [];
    try {
      await deps.prepare(spec);
      const planned = (pickScenario(spec, deps.scenarios)?.calls ?? []).map((c) => c.tool).filter((tool) => tool.startsWith('tool_'));
      errors.push(...judge(spec, await deps.execute(agent, spec), planned.slice(0, Math.max(0, planned.indexOf(spec.expected_tool ?? '')))));
    } catch (err) { errors.push((err as Error).message); }
    // Auch nach einer gescheiterten Vorbereitung: Sie kann schon etwas angelegt haben, das den nächsten Fall träfe.
    try { await deps.cleanup(spec); } catch (err) { errors.push(`Aufräumen: ${(err as Error).message}`); }
    if (spec.quarantined) r.quarantined.push({ id, errors });
    else if (errors.length) r.failed.push({ id, errors });
    else r.passed.push(id);
  }
  r.ok = r.failed.length === 0 && r.uncovered.length === 0;
  return r;
}

export function formatReport(r: CaseReport): string {
  const ran = r.passed.length + r.failed.length + r.quarantined.length;
  const skipped = Object.entries(r.skipped).filter(([, ids]) => ids.length).map(([reason, ids]) => `${reason} ${ids.length}`).join(', ');
  return [
    `Fälle: ${ran} gelaufen (${r.passed.length} grün, ${r.failed.length} rot, ${r.quarantined.length} in Quarantäne); übersprungen: ${skipped || '0'}`,
    ...r.failed.map((f) => `  ROT ${f.id}: ${f.errors.join(' | ')}`),
    ...r.quarantined.map((f) => `  QUARANTÄNE ${f.id}: ${f.errors.join(' | ') || 'grün'}`),
    ...(r.uncovered.length ? [`  OHNE SZENARIO: ${r.uncovered.join(', ')}`] : []),
  ].join('\n');
}

// ---- Umgebung: der echte Dienst -----------------------------------------------------------------------------------
const PERSONS: Person[] = [
  { person_id: 'owner', first_name: 'Erika', last_name: 'Mustermann', role: 'owner', birth_date: '1980-05-20', telegram_user_id: CASE_OWNER, language: 'de' },
];

// Haushalt, den die Fall-Dateien voraussetzen: Fixture-Seed des Repos, alle Pakete aktiv, Karten als Text.
export async function caseHousehold(db: Db, admin: Queryable, packagesDir: string): Promise<void> {
  await installPackages(admin, join(REPO, 'packages'));
  if (packagesDir !== join(REPO, 'packages')) await installPackages(admin, packagesDir);
  await writeFamily(admin, PERSONS);
  await runSql(db, readFileSync(join(REPO, 'tests/fixtures/util_seed_test_fixtures.sql'), 'utf8'));
  for (const pkg of ['finance', 'career', 'estate']) await seedRegistries(admin, pkg);
  // Das Plan-Dokument der Finanzen, wie es nach einem früheren Plan stehen bleibt: Zwei Fälle ergänzen es nur (ac31, ac33).
  await admin.many("INSERT INTO agent.core_contexts (name, description, content, managed_by, load_strategy, metadata) VALUES ('financial_planning', 'Plan', '', 'agent', 'lazy', '{\"facts\": {}}')");
  await admin.many("UPDATE core.config SET value = 'false' WHERE category = 'cards' AND key = 'confirm_picture'");
}

// Vorspann mit pg_temp.ok und Verwandten: gelesen statt kopiert, damit ein Fall hier dieselben Helfer hat wie im n8n-Lauf.
function sqlPrelude(): string {
  const file = join(REPO, 'scripts/dev/test_n8n_state.ps1');
  const found = existsSync(file) ? /^\$script:CaseSqlPrelude = @'\r?\n([\s\S]*?)\r?\n'@/m.exec(readFileSync(file, 'utf8')) : null;
  if (!found) throw new Error(`${file}: CaseSqlPrelude nicht gefunden`);
  return `${found[1]}\n`;
}

const STATES = ['completed', 'unknown', 'skipped'];
const CHOICE: Record<CaseOutcome, 'a' | 'd' | null> = { approved: 'a', declined: 'd', expired: null, owner_declined: 'd', owner_expired: null };

// answer = Tipp auf jede Karte. Mit der Vorgabe d wird nur der Weg bis zur Karte geprüft, geschrieben wird nichts.
// asked: die ganzen Anfragen ans Modell, von einem Mitschreiber davor (recorder.ts).
// keepChat: Ein Test-Chat (test_e2e_…) kommt unverändert an, damit die Werkzeuge in ihren Test-Bereich schreiben; sonst schreibt der Owner.
export function kernDeps(o: { kern: KernUnderTest; db: Db; admin: Queryable; mocks: Mocks; scenarios: readonly Scenario[]; answer?: 'd' | 'a' | 'e'; keepChat?: boolean; asked?: () => readonly { body: JsonObject }[] }): CaseDeps {
  const { kern: k, db, admin } = o;
  const prelude = sqlPrelude();
  const chatOf = ({ chat_id: chat = '' }: AgentCase): string => String((o.keepChat && chat) || /^\d{1,18}$/.test(String(chat)) ? chat : CASE_OWNER);

  async function resetState(spec: AgentCase): Promise<void> {
    const chat = chatOf(spec);
    const memories = await admin.many<{ name: string }>("SELECT table_name AS name FROM information_schema.tables WHERE table_schema = 'agent' AND table_name LIKE '%\\_chat\\_memory'");
    for (const { name } of memories) await admin.many(`DELETE FROM agent.${name} WHERE session_id = $1`, [chat]);
    await runSql(db, 'DELETE FROM agent.hitl_pending; DELETE FROM agent.hitl_cards; DELETE FROM agent.chat_prompts;');
    // Nur der Absender des Falls behält neben dem Owner eine Kennung, sonst sähe ein Fall die Zuordnung des vorigen.
    await admin.many(`UPDATE agent.core_contexts SET metadata = jsonb_set(metadata, '{facts,persons}', (
        SELECT jsonb_agg(CASE WHEN p->>'person_id' = 'owner' THEN p || jsonb_build_object('telegram_user_id', $1::bigint)
                              WHEN p->>'person_id' = $2 THEN p || jsonb_build_object('telegram_user_id', $3::bigint)
                              ELSE p - 'telegram_user_id' END)
        FROM jsonb_array_elements(metadata->'facts'->'persons') p)) WHERE name = 'family'`, [CASE_OWNER, CASE_SENDERS[chat] ?? '', CASE_SENDERS[chat] ? chat : null]);
    const household = spec.onboarding ?? 'completed';
    if (!STATES.includes(household)) throw new Error(`onboarding: ${household} gibt es nicht`);
    await admin.many('UPDATE agent.guide_onboarding_state SET status = $1, status_changed_at = now()', [household]);
    const tables = await admin.many<{ pkg: string }>("SELECT table_schema AS pkg FROM information_schema.tables WHERE table_name = 'onboarding_state' AND table_schema <> 'agent'");
    for (const { pkg } of tables) await admin.many(`UPDATE ${pkg}.onboarding_state SET status = 'completed' WHERE status <> 'completed'`);
    for (const [key, status] of Object.entries(spec.package_onboarding ?? {})) {
      const [pkg, section] = key.split('.');
      if (!tables.some((t) => t.pkg === pkg) || !STATES.includes(status)) throw new Error(`package_onboarding: ${key}=${status} gibt es nicht`);
      const rows = await admin.many(`UPDATE ${pkg}.onboarding_state SET status = $1, status_changed_at = now() WHERE section_key = $2 RETURNING 1 AS x`, [status, section]);
      if (!rows.length) throw new Error(`package_onboarding: Bereich ${key} gibt es nicht`);
    }
  }

  // Zeilen, wie n8n sie schreibt; die Tabelle gibt es auf einer frischen Datenbank noch nicht.
  async function writeHistory(spec: AgentCase): Promise<void> {
    const history = spec.chat_history;
    if (!history) return;
    if (!/^[a-z0-9_]+_chat_memory$/.test(history.table)) throw new Error(`chat_history: Tabelle ${history.table} ist ungültig`);
    await runSql(db, `CREATE TABLE IF NOT EXISTS agent.${history.table} (id SERIAL PRIMARY KEY, session_id VARCHAR(255) NOT NULL, message JSONB NOT NULL)`);
    for (const m of history.messages) {
      const row = { type: m.type, content: m.content, additional_kwargs: {}, response_metadata: {},
        ...(m.type === 'ai' ? { tool_calls: [], invalid_tool_calls: [] } : {}), ...(m.type === 'tool' ? { name: m.name, tool_call_id: m.tool_call_id } : {}) };
      await admin.many(`INSERT INTO agent.${history.table} (session_id, message) VALUES ($1, $2::jsonb)`, [chatOf(spec), JSON.stringify(row)]);
    }
  }

  return {
    loaded: (agent) => k.registry.agents.has(agent),
    scenarios: o.scenarios,
    async prepare(spec) {
      await resetState(spec);
      await writeHistory(spec);
      await runSql(db, `${prelude}SELECT agent.fn_clear_e2e_data();${spec.setup_sql ?? ''}`);
      if (spec.precondition_sql) {
        const row = await admin.one<{ ok: boolean }>(`SELECT COALESCE((${spec.precondition_sql}), false) AS ok`);
        if (row?.ok !== true) throw new Error(`precondition_sql nicht erfüllt: ${spec.precondition_sql}`);
      }
    },
    async execute(agent, spec) {
      const chat = chatOf(spec);
      const end = Date.now() + (spec.timeout_s ?? TIMEOUT_S) * 1000;
      const sentBefore = o.mocks.tgCalls().length;
      const askedBefore = o.asked?.().length ?? 0;
      // ref: false, sonst hielte die Zeitgrenze jedes fertigen Falls den Prozess noch bis zu fünf Minuten offen.
      const first = await Promise.race([k.runner.start({ agent, task: spec.task!, chat_id: chat, deliver: 'poll' }), pause(end - Date.now(), undefined, { ref: false })]);
      if (!first) return { status: 'timeout', calls: [], cards: [] };
      if (first.status === 'refused') return { status: 'refused', detail: first.error, calls: [], cards: [] };
      const cards: string[] = [];
      for (let seen = ''; ;) {
        const run = await admin.one<{ state: CaseRun['status'] | 'running' | 'waiting'; error_code: string | null; token: string | null; to: string | null }>(
          `SELECT r.state, r.error_code, r.card_token AS token, c.card_chat_id AS to FROM agent.runs r LEFT JOIN agent.hitl_cards c ON c.token = r.card_token WHERE r.run_id = $1`, [first.run_id]);
        if (run?.state === 'waiting' && run.token && run.token !== seen) {
          const card = lastCard(o.mocks.tgCalls().slice(sentBefore), Number(run.to));
          if (card?.token === run.token) {
            seen = run.token;
            cards.push(card.text);
            const before = spec.outcome?.startsWith('owner_') && Number(run.to) !== CASE_OWNER;
            const choice = before ? 'a' : spec.outcome ? CHOICE[spec.outcome] : o.answer ?? 'd';
            if (choice) await tap(k, Number(run.to), `hitl:${run.token}:${choice}`);
            else {
              await admin.many("UPDATE agent.hitl_cards SET expires_at = created_at + interval '1 millisecond' WHERE token = $1", [run.token]);
              await k.parking.sweep();
            }
          }
        } else if (run && run.state !== 'waiting' && run.state !== 'running') {
          // Abgeholt wie von n8n: Sonst schickt der Dienst die Antwort nach 90 Sekunden selbst, mitten in einen späteren Fall.
          await admin.fn('agent.fn_run_collect', { run_id: first.run_id });
          const calls = await admin.many<{ tool: string; ref: string | null; code: string | null; content: { input?: Json; result?: Json } | null }>(
            "SELECT name AS tool, ref, code, content FROM agent.run_steps WHERE run_id = $1 AND kind = 'tool' ORDER BY seq", [first.run_id]);
          const results = (o.asked?.().slice(askedBefore) ?? []).flatMap(({ body }) => (body.messages ?? []) as unknown as Message[])
            .flatMap(({ content }) => (typeof content === 'string' ? [] : content)).filter((block) => block.type === 'tool_result');
          const told = new Map(results.map((block) => [block.tool_use_id, block.content]));
          const sent = o.mocks.tgCalls().slice(sentBefore).filter((c) => /^send(?!ChatAction)/.test(c.method))
            .map(({ method, body }) => ({ to: String(body.chat_id), text: String(body.text ?? body.caption ?? ''), ...(method === 'sendPhoto' ? { photo: true as const } : {}) }));
          return { status: run.state, ...(run.error_code ? { detail: run.error_code } : {}), cards, sent,
            calls: calls.map((c) => ({ tool: c.tool, code: c.code, input: c.content?.input ?? null, ...(c.content?.result !== undefined ? { result: c.content.result } : {}), ...(told.has(c.ref ?? '') ? { told: told.get(c.ref!)! } : {}) })) };
        }
        if (Date.now() > end) return { status: 'timeout', calls: [], cards };
        await sleep(25);
      }
    },
    async cleanup(spec) {
      await runSql(db, `${prelude}SELECT agent.fn_clear_e2e_data();${spec.teardown_sql ?? ''}`);
    },
  };
}
