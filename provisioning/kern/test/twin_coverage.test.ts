// Was die Fall-Dateien (tests/agent) je Paket prüfen: Werkzeuge, Karten-Ausgänge, Zeitpläne, Knöpfe. Was der Kern davon hat, zählt
// coverage.test.ts. Ein Bericht; rot nur für ein Paket mit "runtime": "kern" im Manifest.
// Gezählt ist, was ein Fall verlangt, nicht was im Lauf geschah: Lehnt ein Werkzeug vor der Karte ab, zählt sein Fall trotzdem als Nein.
import assert from 'node:assert/strict';
import { existsSync, mkdtempSync, readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { basename, dirname, join } from 'node:path';
import { test } from 'node:test';
import { firstStep, nextStep } from '../src/gate.ts';
import { loadRegistry } from '../src/loader.ts';
import type { ApprovalTier, CardOutcome, CardStage, JsonObject, Registry } from '../src/types.ts';
import { CASE_OWNER, loadCases, loadScenarios, pickScenario, readList } from './case_runner.ts';
import type { AgentCase, CaseOutcome, LoadedCase, Scenario } from './case_runner.ts';
import { loadE2eCases, loadE2eScenarios } from './e2e_runner.ts';
import type { E2eCase, LoadedE2eCase } from './e2e_runner.ts';
import { REPO } from './helpers.ts';

interface Manifest {
  name: string;
  runtime?: string;
  provides?: { agents?: (string | { name: string })[]; tools?: string[]; crons?: string[] };
  approval_matrix?: Record<string, { tier: ApprovalTier } | string>;
  callback_handlers?: Record<string, unknown>;
}
interface FileCase { pkg: string; spec: JsonObject }
// Ein Fall des Vergleichs-Laufs. outcome: was mit jeder Karte geschieht, null ohne Karte. red: mit eingebautem Fehler.
type TwinCase = Omit<AgentCase, 'outcome'> & { agent?: string; outcome?: CaseOutcome | null; scenarios?: Scenario[]; red?: unknown };
interface OwnTest { item: string; file: string; title: string }
interface Sources {
  cases: Pick<LoadedCase, 'agent' | 'spec'>[]; scenarios: Scenario[];
  e2e: Pick<LoadedE2eCase, 'agent' | 'spec'>[]; e2eScenarios: Scenario[];
  crons: FileCase[]; ingress: FileCase[];
  twins: { pkg: string; spec: TwinCase }[]; ownTests: OwnTest[];
}

// ---- Karten-Ausgänge ----------------------------------------------------------------------------------------------
const OUTCOMES: CardOutcome[] = ['approved', 'declined', 'expired'];

// Karten, die ein Aufruf nacheinander öffnet, mit ihrer Antwort: überall dieselbe, bei owner_… erst auf der des Owners.
function answered(tier: ApprovalTier, member: boolean, outcome: CaseOutcome): [CardStage, CardOutcome][] {
  const [byOwner, last] = [outcome.startsWith('owner_'), outcome.replace('owner_', '') as CardOutcome];
  const out: [CardStage, CardOutcome][] = [];
  let step = firstStep(tier, { chat_id: '1', person_id: member ? 'lena' : null, role: null, is_owner: false, lang: 'de' });
  while (step.do === 'card') {
    const answer = byOwner && step.to !== 'owner' ? 'approved' : last;
    out.push([step.stage, answer]);
    step = nextStep(tier, step.stage, answer);
  }
  return out;
}

const stages = (tier: ApprovalTier, member: boolean): CardStage[] => answered(tier, member, 'approved').map(([stage]) => stage);
const twoStage = (tier: ApprovalTier): boolean => stages(tier, true).length > 1;
const exit = (tool: string, tier: ApprovalTier, stage: CardStage, outcome: CardOutcome): string => `${tool} ${twoStage(tier) ? `${stage} ` : ''}${outcome}`;

const tiersOf = (m: Manifest): Map<string, ApprovalTier> => new Map(Object.entries(m.approval_matrix ?? {})
  .flatMap(([workflow, entry]) => (typeof entry === 'object' ? [[`${m.name}:${workflow.split('.tool_')[1]}`, entry.tier] as const] : [])));

// ---- Soll und Ist -------------------------------------------------------------------------------------------------
const KINDS = { tools: 'Werkzeuge', cards: 'Karten-Ausgänge', crons: 'Zeitpläne', buttons: 'Knöpfe' };
type Kind = keyof typeof KINDS;

function wanted(m: Manifest): Record<Kind, string[]> {
  return {
    tools: (m.provides?.tools ?? []).map((t) => `${m.name}:${t}`),
    cards: [...new Set([...tiersOf(m)].flatMap(([tool, tier]) => [false, true].flatMap((member) => stages(tier, member)
      .flatMap((stage) => OUTCOMES.map((outcome) => exit(tool, tier, stage, outcome))))))],
    crons: (m.provides?.crons ?? []).map((c) => `${m.name}.${c.replace(/^cron_/, '')}`),
    buttons: Object.keys(m.callback_handlers ?? {}).filter((prefix) => !prefix.startsWith('_')),
  };
}

const callbacks = (v: unknown): string[] => (typeof v !== 'object' || v === null ? [] : Object.entries(v)
  .flatMap(([key, value]) => (key === 'callback_data' && typeof value === 'string' ? [value.split(':')[0]!] : callbacks(value))));

function covered(manifests: Manifest[], registry: Pick<Registry, 'agents'>, src: Sources): Set<string> {
  const seen = new Set<string>();
  const tiers = new Map(manifests.flatMap((m) => [...tiersOf(m)]));
  const home = (agent: string): Manifest | undefined => manifests.find((m) => m.provides?.agents?.some((a) => (typeof a === 'string' ? a : a.name) === agent));

  // Ein geladener Agent nennt das Werkzeug hinter dem Namen beim Modell (tool_set_household_facts ist core:set_context_facts). Sonst gilt der
  // Name selbst: erst das eigene Paket, dann der Core, dann ein fremder Dienst.
  const toolKey = (agent: string, called: string): string | undefined => {
    const loaded = registry.agents.get(agent);
    if (loaded) return loaded.tools.flatMap((t) => ('tool' in t && (t.binding.as ?? `tool_${t.tool.name}`) === called ? [t.tool.key] : []))[0];
    const name = called.replace(/^tool_/, '');
    const owner = [home(agent), manifests.find((m) => m.name === 'core'), ...manifests].find((m) => m?.provides?.tools?.includes(name));
    return owner && `${owner.name}:${name}`;
  };
  const count = (agent: string, spec: Pick<AgentCase, 'quarantined' | 'chat_id'>, called: string, outcome: CaseOutcome | null): void => {
    // Ein Fall ohne geladenen Agenten läuft im Kern nicht und belegt für ein umgezogenes Paket nichts.
    if (spec.quarantined || (home(agent)?.runtime === 'kern' && !registry.agents.has(agent))) return;
    const tool = toolKey(agent, called);
    if (!tool) return;
    seen.add(tool);
    const tier = tiers.get(tool);
    if (!tier || !outcome) return;
    // Test-Chats (test_e2e_…) fragen den Owner; nur eine andere Zahl ist ein Mitglied.
    const member = /^\d+$/.test(String(spec.chat_id ?? '')) && Number(spec.chat_id) !== CASE_OWNER;
    for (const [stage, answer] of answered(tier, member, outcome)) seen.add(exit(tool, tier, stage, answer));
  };

  // Der Fall-Läufer lehnt jede Karte ab. Die Schreib-Probe bestätigt jede, bei adjust die zweite, außer outcome sagt es anders; ein Aufruf,
  // der ohne outcome abgelehnt werden soll, bekommt keine Karte. Ohne Szenario läuft ein Fall nicht.
  const played = (spec: E2eCase): Scenario | undefined => pickScenario({ ...spec, task: spec.adjust?.text ?? spec.task }, src.e2eScenarios);
  for (const { agent, spec } of src.cases) if (spec.expected_tool && pickScenario(spec, src.scenarios)) count(agent, spec, spec.expected_tool, 'declined');
  for (const { agent, spec } of src.e2e) for (const call of played(spec)?.calls ?? []) count(agent, spec, call.tool, spec.is_negative ? null : spec.outcome ?? (call.refused ? null : 'approved'));
  // Den Vergleichs-Lauf und die Text-Fälle der Zeitpläne spielt nur n8n: Für ein umgezogenes Paket belegen sie nichts.
  const inKern = (pkg: string): boolean => manifests.find((m) => m.name === pkg)?.runtime === 'kern';
  // Hier trägt jeder Fall seine Szenarien selbst; ohne Angabe spricht der erste Agent des Pakets.
  for (const { pkg, spec } of src.twins) {
    const outcome = spec.outcome ?? null;
    assert.ok(outcome === null || OUTCOMES.some((o) => o === outcome), `${spec.id}: outcome ${outcome}`);
    const agent = spec.agent ?? manifests.find((m) => m.name === pkg)?.provides?.agents?.[0];
    if (!agent || spec.red || inKern(pkg)) continue;
    for (const call of (spec.scenarios ?? []).flatMap((s) => s.calls ?? [])) count(typeof agent === 'string' ? agent : agent.name, spec, call.tool, outcome);
  }
  for (const { item, file, title } of src.ownTests) {
    assert.ok(readFileSync(join(import.meta.dirname, file), 'utf8').includes(`\ntest('${title}', `), `${item}: ${file} hat keinen Test „${title}“`);
    seen.add(item);
  }
  // Fälle mit harness statt workflow prüfen einen Baustein, nicht den Zeitplan.
  for (const { pkg, spec } of src.crons) {
    const name = /\.cron_(\w+)$/.exec(String(spec.workflow ?? ''))?.[1];
    if (name && !spec.quarantined && !inKern(pkg)) seen.add(`${pkg}.${name}`);
  }
  for (const { spec } of src.ingress) {
    // Der Tipp eines Fremden erreicht den Handler nicht.
    if (spec.quarantined || spec.expect_node === 'Discard non-owner callback') continue;
    for (const prefix of callbacks(spec)) seen.add(prefix);
    // Diese beiden Arten bauen callback_data erst im Treiber.
    if (spec.gate_decision) seen.add('hitl');
    if (spec.kind === 'llm_pause') seen.add('llm');
  }
  return seen;
}

const gaps = (m: Manifest, seen: ReadonlySet<string>): string[] => Object.values(wanted(m)).flat().filter((item) => !seen.has(item));
const problems = (manifests: Manifest[], seen: ReadonlySet<string>): string[] => manifests.filter((m) => m.runtime === 'kern').flatMap((m) => gaps(m, seen));

function report(m: Manifest, seen: ReadonlySet<string>): string[] {
  const want = wanted(m);
  const open = (Object.keys(KINDS) as Kind[]).map((kind) => ({ kind, all: want[kind].length, missing: want[kind].filter((item) => !seen.has(item)) }));
  // Karten je Ausgang in einer Zeile, sonst stünde jedes Werkzeug bis zu neunmal da.
  const lines = open.flatMap(({ kind, missing }) => (kind !== 'cards' ? (missing.length ? [`  ${KINDS[kind]} ohne Fall: ${missing.join(', ')}`] : [])
    : Object.entries(Object.groupBy(missing, (item) => item.slice(item.indexOf(' ') + 1))).map(([outcome, items]) => {
      const all = want.cards.filter((item) => item.slice(item.indexOf(' ') + 1) === outcome).length;
      return `  Karten „${outcome}“ ohne Fall: ${items!.length === all ? `alle ${all}` : items!.map((item) => item.split(' ')[0]).join(', ')}`;
    })));
  return [`${m.name}: ${open.map((o) => `${KINDS[o.kind]} ${o.all - o.missing.length} von ${o.all}`).join(', ')}`, ...lines];
}

// Was kein Fall erreicht, sondern ein eigener Test prüft: Zeitpläne, dazu einzelne Werkzeuge.
const OWN_TESTS: OwnTest[] = [
  { item: 'core.check_triggers', file: 'monitor.test.ts', title: 'Zeitplan: eine Nachricht wie in n8n über alle Arten; ausgelöst wird einmal, ein stiller Lauf sendet nichts' },
  { item: 'core.review', file: 'core_crons.test.ts', title: 'review: Bericht wie in n8n, ohne Ton, je Person mit Namen; setzt nie Merker, ohne Modell geht der fertige Text hinaus, Berater mit eigenem Zeitplan fehlen' },
  { item: 'core.learn_context', file: 'core_crons.test.ts', title: 'learn_context: Auftrag wie in n8n, speichert nur Vorschläge und schickt nichts; ohne Neues kein Modell' },
  { item: 'core.heartbeat_watch', file: 'core_crons.test.ts', title: 'heartbeat_watch: Fälle des n8n-Laufs; genau ein Versuch je Nachricht, ein Sendefehler lässt den Lauf nicht scheitern' },
  { item: 'core.llm_probe', file: 'core_crons.test.ts', title: 'llm_probe: Ohne fällige Pause keine Anfrage; eine Antwort, auch abgeschnitten, beendet sie, und jede Nachricht geht für sich hinaus' },
  { item: 'core.morning', file: 'core_crons.test.ts', title: 'morning: je Person eine Nachricht in ihrer Sprache wie in n8n; nicht angekommen gilt nicht als gesagt und kommt am nächsten Tag, heute gibt es keinen zweiten Versuch' },
  { item: 'core:list_monitor_triggers', file: 'monitor.test.ts', title: 'Auflisten: jeder Status des Bereichs, ohne Freitext; leer ist eine leere Liste' },
  { item: 'core:defer_hint', file: 'handoff_tools.test.ts', title: 'defer_hint und record_handoff_check: ein Vermerk ohne Karte, die Absage im Wortlaut des gebauten Ablaufs' },
  { item: 'career.score_jobs', file: 'career_jobs.test.ts', title: 'Zwei Personen: ganze Anfrage, gespeicherte und vorgemerkte Stellen, jede in ihrer Sprache; der zweite Lauf fragt das Modell nicht' },
  { item: 'career.refresh_market_signals', file: 'career_jobs.test.ts', title: 'Markt-Zahlen: Such-Paare, Adressen und Zahlen; ein Ausfall kostet nur sein Paar' },
  { item: 'estate.remind_case_tasks', file: 'estate_send_cron.test.ts', title: 'Fristen im Ereignisfall: eine Nachricht wie in n8n, Dringendes zuerst, Knöpfe für die erste Aufgabe; danach still bis zum dritten Tag, auch die Pause hält sie nicht auf' },
  { item: 'finance.refresh_fx_rates', file: 'finance_prices.test.ts', title: 'refresh_fx_rates: Tages-Kurse mit dem Stand der Quelle, dann die Metalle; heute kein zweiter Abruf, aufgeräumt wird immer' },
  { item: 'finance.refresh_market_prices', file: 'finance_prices.test.ts', title: 'refresh_market_prices: ein Ausfall kostet nur sein Symbol, Pence in Pfund, Handelstag der Börse, einmal je Tag' },
  { item: 'finance.refresh_catchup', file: 'finance_crons.test.ts', title: 'Nachholen: je Abruf nur bei dessen Schalter und nur, wenn heute etwas fehlt; ein Fehler im ersten hält den zweiten nicht auf' },
  { item: 'finance.networth_snapshot', file: 'finance_prices.test.ts', title: 'networth_snapshot: hält den Stand von heute fest, den Betrag nennt das Protokoll nicht' },
  { item: 'finance.remind_interest', file: 'finance_crons.test.ts', title: 'Zinsen: Wer selbst bucht, bekommt jede Periode einmal gebucht, ohne Nachricht; nach dem anderen Konto fragt die Morgen-Nachricht (ctf02)' },
  { item: 'finance.remind_tax_objection', file: 'finance_crons.test.ts', title: 'Einspruchsfrist wie in n8n in der Sprache des Owners mit Abschalt-Knopf; danach still' },
  { item: 'finance.remind_account_short', file: 'finance_crons.test.ts', title: 'Konto wird knapp: offene Frage als Bild an den Owner, jede Lage einmal' },
  { item: 'finance:get_bank_export_facts', file: 'bank_table.test.ts', title: 'get_bank_export_facts: liest nur mit dem Lese-Zugang und nennt Bank und Konto, nie eine Zeile' },
];

// ---- Repo ---------------------------------------------------------------------------------------------------------
test('Repo: Bericht je Paket, ohne Lücke bei jedem Paket mit runtime kern', async (t) => {
  const packagesDir = join(REPO, 'packages');
  const casesDir = join(REPO, 'tests', 'agent');
  const manifests = readdirSync(packagesDir).map((name) => join(packagesDir, name, 'manifest.json')).filter((f) => existsSync(f)).flatMap((f) => readList<Manifest>(f));
  const files = (name: RegExp): FileCase[] => readdirSync(casesDir, { recursive: true, encoding: 'utf8' }).filter((f) => name.test(basename(f)))
    .flatMap((f) => readList<JsonObject>(join(casesDir, f)).filter((spec) => spec.id).map((spec) => ({ pkg: dirname(f), spec })));
  const src: Sources = {
    cases: loadCases(), scenarios: loadScenarios(), e2e: loadE2eCases(), e2eScenarios: loadE2eScenarios(),
    twins: files(/^twin_cases(_\w+)?\.json$/) as unknown as Sources['twins'], ownTests: OWN_TESTS,
    crons: files(/^cron_text_cases(_\w+)?\.json$/), ingress: files(/^real_ingress_cases(_\w+)?\.json$/),
  };
  for (const [name, list] of Object.entries(src)) assert.ok(list.length > 0, `${name}: nichts gelesen`);
  const seen = covered(manifests, await loadRegistry({ packagesDir, log: () => {} }), src);
  for (const m of manifests) for (const line of report(m, seen)) t.diagnostic(line);
  t.diagnostic(`Schreib-Fälle ohne Szenario, nicht gezählt: ${src.e2e.filter((c) => !pickScenario(c.spec, src.e2eScenarios)).length} von ${src.e2e.length}`);
  assert.deepEqual(problems(manifests, seen), []);
});

// ---- Gegenprobe ---------------------------------------------------------------------------------------------------
const CORE: Manifest = {
  name: 'core', provides: { tools: ['facts'] }, approval_matrix: { _comment: 'x', 'agent.tool_facts': { tier: 'self' } }, callback_handlers: { _comment: 'x', hitl: {}, llm: {} },
};
const DEMO: Manifest = {
  name: 'demo', runtime: 'kern', provides: { agents: [{ name: 'a1' }, 'a2'], tools: ['look', 'add', 'change'], crons: ['cron_daily'] },
  approval_matrix: { 'agent.demo.tool_add': { tier: 'owner_info' }, 'agent.demo.tool_change': { tier: 'owner_approval' } }, callback_handlers: { dm: {} },
};
const tool = (key: string, as?: string) => ({ binding: { use: key, as }, tool: { key, name: key.split(':')[1] } });
const REGISTRY = {
  agents: new Map([['a1', { tools: [tool('demo:look'), tool('demo:add'), tool('demo:change'), tool('core:facts', 'tool_my_facts')] }]]),
} as unknown as Pick<Registry, 'agents'>;
const MEMBER = 880055200;
const routed = (expected_tool: string, more: Partial<AgentCase> = {}, agent = 'a1') => ({ agent, spec: { id: 'c', task: 'Hallo', expected_tool, ...more } });
const written = (task: string, more: Partial<E2eCase> = {}) => ({ agent: 'a1', spec: { id: 'e', task, chat_id: 'test_e2e_e', verify_sql: 'SELECT 1', expect: 1, ...more } });
const calling = (match: string, ...tools: string[]): Scenario => ({ match, calls: tools.map((name) => ({ tool: name })) });
const twin = (more: Partial<TwinCase>): { pkg: string; spec: TwinCase } => ({ pkg: 'demo', spec: { id: 'tw', scenarios: [calling('los', 'tool_add')], ...more } });
const N8N: Manifest = { ...DEMO, runtime: undefined };
const see = (src: Partial<Sources>, demo = DEMO): Set<string> => covered([CORE, demo], REGISTRY, { cases: [], scenarios: [{ match: 'hallo' }], e2e: [], e2eScenarios: [], crons: [], ingress: [], twins: [], ownTests: [], ...src });

test('Gegenprobe: jede Quelle zählt genau das, was ihr Fall prüft', () => {
  const change = (stage: string, outcome: string): string => `demo:change ${stage} ${outcome}`;
  const rows: [string, Partial<Sources>, string[], Manifest?][] = [
    ['Lese-Werkzeug', { cases: [routed('tool_look')] }, ['demo:look']],
    ['Ablehnung', { cases: [routed('tool_add')] }, ['demo:add', 'demo:add declined']],
    ['zweistufig, der Owner fragt', { cases: [routed('tool_change', { chat_id: CASE_OWNER })] }, ['demo:change', change('owner', 'declined')]],
    ['zweistufig, ein Mitglied fragt: Nein beendet den Weg vor dem Owner', { cases: [routed('tool_change', { chat_id: MEMBER })] }, ['demo:change', change('member', 'declined')]],
    ['zweistufig bestätigt', { e2e: [written('Los', { chat_id: MEMBER })], e2eScenarios: [calling('los', 'tool_change')] }, ['demo:change', change('co', 'approved'), change('member', 'approved')]],
    ['zweistufig, das Mitglied sagt Ja, der Owner Nein', { e2e: [written('Los', { chat_id: MEMBER, outcome: 'owner_declined' })], e2eScenarios: [calling('los', 'tool_change')] }, ['demo:change', change('co', 'declined'), change('member', 'approved')]],
    ['zweistufig, ein Test-Chat fragt: zählt als Owner', { e2e: [written('Los')], e2eScenarios: [calling('los', 'tool_change')] }, ['demo:change', change('owner', 'approved')]],
    ['anderer Name beim Modell', { cases: [routed('tool_my_facts')] }, ['core:facts', 'core:facts declined']],
    ['Anpassen: es zählt die zweite Karte', { e2e: [written('Los', { adjust: { text: 'Lieber morgen', changes: [] } })], e2eScenarios: [calling('los', 'tool_look'), calling('lieber', 'tool_add')] }, ['demo:add', 'demo:add approved']],
    ['ohne Szenario', { cases: [routed('tool_look')], scenarios: [], e2e: [written('Los')] }, []],
    ['in Quarantäne', { cases: [routed('tool_look', { quarantined: true })] }, []],
    ['Zeitplan in Quarantäne', { crons: [{ pkg: 'demo', spec: { workflow: 'agent.demo.cron_daily', quarantined: true } }] }, [], N8N],
    ['Knopf in Quarantäne', { ingress: [{ pkg: 'core', spec: { callback_data: 'dm:1', quarantined: true } }] }, []],
    ['Agent eines umgezogenen Pakets nicht geladen', { cases: [routed('tool_look', {}, 'a2')] }, []],
    ['Schreib-Fall, der nichts schreiben darf', { e2e: [written('Los', { is_negative: true })], e2eScenarios: [calling('los', 'tool_add')] }, ['demo:add']],
    ['Schreib-Fall, Karte läuft ab', { e2e: [written('Los', { outcome: 'expired' })], e2eScenarios: [{ match: 'los', calls: [{ tool: 'tool_add', refused: true }] }] }, ['demo:add', 'demo:add expired']],
    ['Schreib-Fall, ohne Karte abgelehnt', { e2e: [written('Los')], e2eScenarios: [{ match: 'los', calls: [{ tool: 'tool_look' }, { tool: 'tool_add', refused: true }] }] }, ['demo:look', 'demo:add']],
    // Beide Szenarien passen; die Attrappe nimmt das längere, auch wenn das kürzere vorn steht.
    ['zwei passende Szenarien', { e2e: [written('Bitte lege die Probe an')], e2eScenarios: [calling('lege', 'tool_look'), calling('Lege die Probe', 'tool_add')] }, ['demo:add', 'demo:add approved']],
    ['Zeitplan', { crons: [{ pkg: 'demo', spec: { workflow: 'agent.demo.cron_daily' } }, { pkg: 'demo', spec: { harness: 'card-test' } }] }, ['demo.daily'], N8N],
    ['Zeitplan eines umgezogenen Pakets als Text-Fall', { crons: [{ pkg: 'demo', spec: { workflow: 'agent.demo.cron_daily' } }] }, []],
    ['Vergleichs-Fall, Karte läuft ab', { twins: [twin({ outcome: 'expired' })] }, ['demo:add', 'demo:add expired'], N8N],
    ['Vergleichs-Fall eines umgezogenen Pakets', { twins: [twin({ outcome: 'expired' })] }, []],
    ['Vergleichs-Fall eines Mitglieds, bestätigt', { twins: [twin({ outcome: 'approved', chat_id: MEMBER, scenarios: [calling('los', 'tool_look', 'tool_change')] })] },
      ['demo:look', 'demo:change', change('co', 'approved'), change('member', 'approved')], N8N],
    ['Vergleichs-Fall ohne Karte', { twins: [twin({ outcome: null })] }, ['demo:add'], N8N],
    ['Vergleichs-Fall mit eingebautem Fehler und in Quarantäne', { twins: [twin({ outcome: 'approved', red: {} }), twin({ outcome: 'approved', quarantined: true })] }, [], N8N],
    ['Zeitplan mit eigenem Test', { ownTests: [{ item: 'demo.daily', file: 'twin_coverage.test.ts', title: 'Gegenprobe: eine Lücke ist nur bei runtime kern rot' }] }, ['demo.daily']],
    ['Knöpfe', { ingress: [{ pkg: 'core', spec: { before: [{ callback_data: 'dm:1' }] } }, { pkg: 'core', spec: { gate_decision: 'approve' } }, { pkg: 'core', spec: { kind: 'llm_pause' } }] }, ['dm', 'hitl', 'llm']],
    ['Knopf eines Fremden', { ingress: [{ pkg: 'core', spec: { callback_data: 'dm:1', expect_node: 'Discard non-owner callback' } }] }, []],
  ];
  for (const [name, src, expected, demo] of rows) assert.deepEqual([...see(src, demo)].sort(), expected.toSorted(), name);
  // Noch nicht umgezogen: Der Fall zählt auch ohne geladenen Agenten, mit dem Namen aus dem Manifest.
  assert.deepEqual([...see({ cases: [routed('tool_look', {}, 'a2')] }, N8N)], ['demo:look']);
});

test('Gegenprobe: ein Zeitplan mit falschem Titel oder ein Vergleichs-Fall mit unbekanntem Ausgang ist rot', () => {
  assert.throws(() => see({ ownTests: [{ item: 'demo.daily', file: 'twin_coverage.test.ts', title: 'Gegenprobe: eine Lücke' }] }), /demo\.daily/);
  assert.throws(() => see({ twins: [twin({ outcome: 'abgelaufen' as CaseOutcome })] }), /tw: outcome/);
});

test('Vergleichs-Fälle nennen ein Werkzeug, der Fall-Läufer übergeht sie trotzdem', () => {
  const dir = mkdtempSync(join(tmpdir(), 'twin-'));
  writeFileSync(join(dir, 'twin_cases.json'), JSON.stringify([{ id: 'tw01', expected_tool: 'tool_add' }]));
  assert.deepEqual(loadCases(dir), []);
});

test('Gegenprobe: eine Lücke ist nur bei runtime kern rot', () => {
  const all = new Set([...Object.values(wanted(DEMO)).flat()]);
  assert.deepEqual([...all], ['demo:look', 'demo:add', 'demo:change', 'demo:add approved', 'demo:add declined', 'demo:add expired',
    ...['owner', 'member', 'co'].flatMap((stage) => OUTCOMES.map((outcome) => `demo:change ${stage} ${outcome}`)), 'demo.daily', 'dm']);
  assert.deepEqual(problems([CORE, DEMO], all), [], 'die Lücken von core zählen nicht');
  for (const item of all) {
    const seen = new Set([...all].filter((other) => other !== item));
    assert.deepEqual(problems([CORE, DEMO], seen), [item]);
    assert.deepEqual(problems([CORE, N8N], seen), [], item);
  }
});
