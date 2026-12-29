// Spielt die Eingangs-Fälle des Repos (tests/agent/core/real_ingress_cases*.json) gegen den ganzen Kern: Das Update liegt in der
// Telegram-Attrappe, der Kern holt es ab, das Modell ist die Claude-Attrappe. Bedeutung der Felder wie im Treiber für n8n
// (scripts/dev/real_ingress_test.ps1), damit ein Fall in beiden Läufen dasselbe prüft. Kein Fall wird für den Kern geändert.
// Dazu eine Auswahl der Verteiler-Fälle (orch_cases*.json). Ihr Ziel gibt das Drehbuch der Modell-Attrappe vor: Geprüft sind Weiterleitung und
// Reihenfolge, die Wahl des Agenten nur im bezahlten Lauf.
import { existsSync, readFileSync, readdirSync } from 'node:fs';
import { createServer } from 'node:http';
import type { RequestListener } from 'node:http';
import type { AddressInfo } from 'node:net';
import { join } from 'node:path';
import { text as readAll } from 'node:stream/consumers';
import { textAccess } from '../src/card_text.ts';
import type { IngressParts } from '../src/ingress/ingress.ts';
import { coreRoutes } from '../src/ingress/callbacks/routes.ts';
import { finishTurn, stickerSender } from '../src/ingress/deliver.ts';
import { manifestView } from '../src/ingress/manifest_view.ts';
import { routerAgent } from '../src/ingress/router.ts';
import type { TgMessage, TgUpdate } from '../src/ingress/types.ts';
import { makeHttp } from '../src/http.ts';
import { loadRegistry } from '../src/loader.ts';
import type { KernUnderTest } from '../src/main.ts';
import { makeModel } from '../src/model.ts';
import { makeTelegram } from '../src/telegram.ts';
import type { HttpClient, JsonObject, LoadedAgent, Message, Queryable } from '../src/types.ts';
import { CASE_OWNER, caseHousehold, kernDeps, loadScenarios, pickScenario, readList } from './case_runner.ts';
import type { Scenario } from './case_runner.ts';
import { collectLog, freshDb, kern, lastCard, mocks, REPO, runSql, sleep, text, until } from './helpers.ts';
import type { TgCall } from './helpers.ts';
import { buttons, inSub, keyboard, outputs } from './ingress_steps.ts';
import type { Finish, NodeNames, Observed, SeenRun } from './ingress_steps.ts';
import { startRecorder } from './recorder.ts';

const PACKAGES = join(REPO, 'packages');
const LENA = 880055200;
const LISA = 880055201;
const WAIT_MS = 15_000;

// ---- Fälle ------------------------------------------------------------------------------------------------------------
interface Expect { texts?: string[]; forbid?: string[]; buttons?: string[]; none?: boolean }
interface Step { send?: 'owner' | 'member'; tap?: 'owner' | 'member'; text?: string; action?: string; recover?: boolean; timeout_s?: number; expect?: { owner?: Expect; member?: Expect }; doc?: string; caption?: string; tap_sql?: string; expect_toast?: string; check_sql?: string }
interface BurstPart { type?: 'text' | 'doc' | 'photo'; text?: string; file_id?: string; caption?: string; forward?: boolean; file_name?: string; from_uid?: number; same_as?: number }
interface RouterTurn { human?: string; agent: string; output: string; button?: boolean; handover?: { agent: string; output: string } }
export interface IngressCase extends NodeNames {
  id: string; name?: string; kind: 'route' | 'hitl' | 'knock' | 'callback' | 'node_ran' | 'burst' | 'llm_pause' | 'pairing_lang' | 'sequence';
  chat_id?: number; from_uid?: number; update?: 'message' | 'callback'; text?: string; callback_data?: string; callback_caption?: string;
  voice_file_id?: string; message_extra?: Partial<TgMessage>; from_is_bot?: boolean; language_code?: string;
  onboarding?: string; as_child?: boolean; persona_person?: string; persona_before?: string; cards?: 'on' | 'off'; card_picture?: boolean; owner_lang?: string;
  hitl_pending?: { chat?: number; expired?: boolean; own_card?: boolean }; pre_sql?: string; post_sql?: string; check_sql?: string; diag_sql?: string;
  // answer: genau eine Antwort mit diesem Text.
  before?: { text: string; chat_id?: number; from_uid?: number; answer?: string }[]; fail_tg?: Record<string, string | number | boolean>;
  expected_output_contains?: string; expected_output_not_contains?: string; expect_task_contains?: string[]; expected_status?: 'error'; expected_error?: { contains: string };
  expect_texts?: string[]; forbid_texts?: string[]; text_chat?: number; expect_tg_method?: string; expect_system_tail?: string; expect_router_memory?: string;
  expect_keyboard?: { chat: string; buttons: number }; forbid_keyboard?: boolean; expect_next_button?: boolean; expect_answer_callbacks?: number;
  expect_photos?: { count: number; button?: string; buttons?: string[]; texts: number };
  expected_route?: string; router_history?: RouterTurn[]; followup_agent?: string; precondition_sql?: string; package_onboarding?: Record<string, string>; action?: string; cron_key?: string; target_uid?: number; sender_uid?: number;
  lang_person?: string; lang_before?: string; expect_lang?: string; expect_persona?: string;
  gate_decision?: 'approve' | 'decline' | 'adjust'; probe_card_open?: string; expect_probe_text?: string; probe_entry_open?: boolean; expect_task_verbatim?: boolean; expect_repeat_block?: boolean; expect_answer?: string;
  updates?: BurstPart[]; expect_processed?: number; expect_together?: string[]; forbid_together?: string[];
  // Antworten der Attrappe, die nur dieser Fall braucht.
  scenarios?: Scenario[];
  fixture?: string; steps?: Step[]; person_id?: string; first_name?: string; expect_hint?: string;
}

// Felder der Verteiler-Fälle; null = hier bewusst nicht geprüft: Sie bewerten, was ein echtes Modell wählt und schreibt, oder gelten nur dem
// anderen Treiber. Ein Feld, das einen Vorzustand setzt, ist nie null: Der Fall wäre grün, ohne seine Lage zu prüfen.
const ROUTE_FIELDS: Record<string, keyof IngressCase | null> = {
  id: 'id', name: 'name', task: 'text', expected_route: 'expected_route', router_history: 'router_history', followup_agent: 'followup_agent', package_onboarding: 'package_onboarding',
  setup_sql: 'pre_sql', precondition_sql: 'precondition_sql', teardown_sql: 'post_sql',
  chat_id: null, expected_route_via: null, expected_mood: null, expected_signal: null, expected_behavior: null, timeout_s: null, notes: null,
};
export function routeCase(raw: Record<string, unknown>): IngressCase {
  const out: Record<string, unknown> = { kind: 'route' };
  for (const [field, value] of Object.entries(raw)) {
    const to = ROUTE_FIELDS[field];
    if (to === undefined) throw new Error(`${String(raw.id)}: unbekanntes Feld ${field}`);
    if (to && value !== null) out[to] = to === 'router_history' ? [value].flat() : value;
  }
  return out as unknown as IngressCase;
}

// Der erste Fall je Ziel und jeder mit Vorgeschichte, Folge-Bindung oder setup_sql; eine Reaktion ohne Text prüft ri80, eine Datei ohne Vorzustand
// die Eingangs-Fälle.
// Ohne Drehbuch antwortet die Attrappe mit ihrem Standard-Text, und der Fall wäre grün, ohne etwas zu beweisen.
export function pickRouteCases(all: readonly Record<string, unknown>[], scenarios: readonly Scenario[]): IngressCase[] {
  const targets = new Set<unknown>();
  const picked = all.filter((c) => {
    if (!c.id || c.expect_body_empty === true) return false;
    const prepared = c.setup_sql !== undefined || c.router_history !== undefined || c.followup_agent !== undefined;
    if (String(c.task).includes('[attachment')) return prepared;
    const first = !targets.has(c.expected_route);
    targets.add(c.expected_route);
    return first || prepared;
  });
  const bare = picked.filter((c) => !pickScenario({ task: String(c.task) }, scenarios)).map((c) => c.id);
  if (bare.length) throw new Error(`Verteiler-Fälle ohne Drehbuch in tests/mock_llm/scenarios*.json: ${bare.join(', ')}`);
  return picked.map(routeCase);
}

export function loadIngressCases(): IngressCase[] {
  const dir = join(REPO, 'tests', 'agent', 'core');
  const read = <T>(name: string): T[] => readdirSync(dir).filter((f) => new RegExp(`^${name}(_[a-z0-9_]+)?\\.json$`).test(f)).sort().flatMap((f) => readList<T>(join(dir, f)));
  // Einträge ohne id sind Kommentare.
  const cases = [...read<IngressCase>('real_ingress_cases').filter((c) => c.id), ...pickRouteCases(read('orch_cases'), loadScenarios())];
  const twice = cases.find((c, i) => cases.findIndex((x) => x.id === c.id) !== i);
  if (twice) throw new Error(`Fall-id doppelt: ${twice.id}`);
  return cases;
}

// ---- Registrier-Zeilen --------------------------------------------------------------------------------------------------
// Wie provisioning/lib/seed_data.sh: Block des Manifests -> gleichnamige Tabelle in core; key = Spalte des Schlüssels, value = Spalte eines
// Eintrags, der nur ein Name ist. Felder ohne Spalte liest nur der Build.
const REGISTRIES = [
  { block: 'advisors', key: 'domain' }, { block: 'callback_handlers', key: 'prefix' }, { block: 'chat_lists', key: 'list_key' }, { block: 'prompt_kinds', key: 'kind' },
  { block: 'context_scopes', key: 'context_name' }, { block: 'context_validators', key: 'context_name', value: 'validate_fn' }, { block: 'context_renderers', key: 'context_name', value: 'render_fn' },
];
async function seedManifests(admin: Queryable): Promise<void> {
  for (const pkg of readdirSync(PACKAGES).filter((p) => existsSync(join(PACKAGES, p, 'manifest.json')))) {
    const m = JSON.parse(readFileSync(join(PACKAGES, pkg, 'manifest.json'), 'utf8')) as Record<string, JsonObject | undefined>;
    for (const { block, key, value } of REGISTRIES) {
      const known = new Set((await admin.many<{ name: string }>("SELECT column_name AS name FROM information_schema.columns WHERE table_schema = 'core' AND table_name = $1", [block])).map((c) => c.name));
      for (const [name, entry] of Object.entries(m[block] ?? {}).filter(([k]) => k !== '_comment')) {
        const row = Object.entries({ ...(value ? { [value]: entry } : entry as JsonObject), [key]: name, package: pkg }).filter(([c]) => known.has(c));
        const cols = row.map(([c]) => c).join(', ');
        await admin.many(`DELETE FROM core.${block} WHERE ${key} = $1`, [name]);
        await admin.many(`INSERT INTO core.${block} (${cols}) SELECT ${cols} FROM jsonb_populate_record(NULL::core.${block}, $1::jsonb)`, [JSON.stringify(Object.fromEntries(row))]);
      }
    }
    await admin.many(`INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled, mandatory)
      SELECT k, $1, 'household', true, false FROM jsonb_array_elements_text($2::jsonb->'list') k
      UNION ALL SELECT k, $1, 'household', true, true FROM jsonb_array_elements_text($2::jsonb->'mandatory') k
      UNION ALL SELECT k, $1, 'person', (v->>'default_enabled')::boolean, false FROM jsonb_each($2::jsonb->'person') e(k, v) WHERE k <> '_comment'`, [pkg, JSON.stringify(m.cron_labels ?? {})]);
    for (const [name, c] of Object.entries(m.context_skeletons ?? {}).filter(([k]) => k !== '_comment') as [string, JsonObject][]) {
      await admin.many(`INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, managed_by, package, metadata)
        VALUES ($1, $2, $3, 'lazy', $4, 'agent', $5, jsonb_build_object('facts', $6::jsonb)) ON CONFLICT (name) DO NOTHING`, [name, c.description, c.agent_name ?? null, c.content, pkg, JSON.stringify(c.facts ?? {})]);
    }
    // Anweisungen der Agenten: Kopf mit description, agent_name, load_strategy, danach der Text.
    const docs = join(PACKAGES, pkg, 'contexts');
    for (const file of existsSync(docs) ? readdirSync(docs).filter((f) => f.endsWith('.md')) : []) {
      const [, head = '', body = ''] = /^\uFEFF?---\r?\n([\s\S]*?)\r?\n---\r?\n([\s\S]*)$/.exec(readFileSync(join(docs, file), 'utf8')) ?? [];
      const field = (name: string): string | null => new RegExp(`^${name}:[ \\t]*(.+?)\\s*$`, 'm').exec(head)?.[1] ?? null;
      await admin.many(`INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, managed_by, package) VALUES ($1, $2, $3, $4, $5, 'seed', $6) ON CONFLICT (name) DO NOTHING`,
        [file.slice(0, -3), field('description'), field('agent_name'), field('load_strategy') ?? 'lazy', body, pkg]);
    }
  }
  const { languages } = JSON.parse(readFileSync(join(PACKAGES, 'core', 'manifest.json'), 'utf8')) as { languages: { list: JsonObject[] } };
  await admin.many("UPDATE core.ui_languages l SET date_pattern = x->>'date_pattern' FROM jsonb_array_elements($1::jsonb) x WHERE l.code = x->>'code'", [JSON.stringify(languages.list)]);
  await admin.many("UPDATE agent.core_contexts SET managed_by = 'agent' WHERE name = 'family'");
  for (const lang of ['de', 'en', 'ko']) {
    await admin.many('INSERT INTO core.help_catalog (lang, content) VALUES ($1, $2) ON CONFLICT (lang) DO UPDATE SET content = EXCLUDED.content',
      [lang, readFileSync(join(PACKAGES, 'core', 'seed', 'capabilities_catalog', `${lang}.md`), 'utf8')]);
  }
}

// ---- Prüfungen ----------------------------------------------------------------------------------------------------------
// Alle Texte einer Anfrage, auch in einem als Text geschickten JSON (reply_markup).
function leaves(v: unknown): string[] {
  if (typeof v === 'string') {
    if (!/^\s*[[{]/.test(v)) return [v];
    try { return [v, ...leaves(JSON.parse(v))]; } catch { return [v]; }
  }
  return typeof v === 'object' && v !== null ? Object.values(v).flatMap(leaves) : [];
}
const shown = (calls: readonly TgCall[]): string => calls.map((c) => `${c.method} -> ${String(c.body.chat_id ?? '')}: ${leaves(c.body).join(' | ').slice(0, 300)}`).join('\n      ') || 'nichts';
const inChat = (c: TgCall, chat: unknown): boolean => String(c.body.chat_id) === String(chat);

export function checkTexts(calls: readonly TgCall[], wanted: readonly string[] = [], forbidden: readonly string[] = []): string[] {
  const said = calls.flatMap((c) => leaves(c.body)).join('\n');
  const errors = [...wanted.filter((t) => !said.includes(t)).map((t) => `Text fehlt: „${t}“`), ...forbidden.filter((t) => said.includes(t)).map((t) => `Text darf nicht vorkommen: „${t}“`)];
  return errors.length ? [...errors, `gesendet: ${shown(calls)}`] : [];
}

function checkSends(c: IngressCase, calls: readonly TgCall[], nextButton: string | null): string[] {
  const errors = checkTexts(c.text_chat ? calls.filter((x) => inChat(x, c.text_chat)) : calls, c.expect_texts, c.forbid_texts);
  const boards = (chat: unknown): string[][] => calls.filter((x) => inChat(x, chat) && keyboard(x)).map(buttons);
  const own = boards(c.chat_id);
  if (c.forbid_keyboard && own.length) errors.push(`unerwartete Knöpfe: ${JSON.stringify(own)}`);
  if (c.expect_next_button && (!nextButton || JSON.stringify(own) !== JSON.stringify([[nextButton]]))) errors.push(`Vorschlags-Knopf: erwartet ${nextButton}, gesendet ${JSON.stringify(own)}`);
  if (c.expect_keyboard) {
    const sizes = boards(c.expect_keyboard.chat).map((b) => b.length);
    if (sizes.length !== 1 || sizes[0] !== c.expect_keyboard.buttons) errors.push(`Tastaturen mit ${sizes.join(',') || 'keinen'} Knöpfen, erwartet eine mit ${c.expect_keyboard.buttons}`);
  }
  const count = (method: string): number => calls.filter((x) => x.method === method).length;
  if (c.expect_answer_callbacks !== undefined && count('answerCallbackQuery') !== c.expect_answer_callbacks) errors.push(`${count('answerCallbackQuery')} Quittungen, erwartet ${c.expect_answer_callbacks}`);
  if (c.expect_tg_method && !count(c.expect_tg_method)) errors.push(`keine Anfrage ${c.expect_tg_method}`);
  if (c.expect_photos) {
    const { count: n, button, buttons: each, texts } = c.expect_photos;
    const photos = calls.filter((x) => x.method === 'sendPhoto' && inChat(x, c.chat_id));
    if (photos.length !== n || count('sendMessage') !== texts) errors.push(`${photos.length} Fotos und ${count('sendMessage')} Texte, erwartet ${n} und ${texts}`);
    photos.forEach((p, i) => {
      const want = each ? each[i] : i === photos.length - 1 ? button : undefined;
      if (String(p.body.protect_content) !== 'true' || p.body.doc_png !== true) errors.push(`Foto ${i + 1} ist nicht geschützt oder kein PNG`);
      if ((buttons(p)[0] ?? '') !== (want ?? '')) errors.push(`Foto ${i + 1}: Knopf ${buttons(p)[0] ?? 'keiner'}, erwartet ${want ?? 'keiner'}`);
    });
  }
  return errors;
}

export function checkNodes(c: IngressCase, o: Observed): string[] {
  const errors: string[] = [];
  const ran = (node: string): boolean => outputs(node, o).length > 0;
  for (const [node, sub] of [[c.expected_node, true], [c.expect_node, false]] as const) {
    if (node === undefined) continue;
    const name = sub ? inSub(c, node) : node;
    const out = outputs(name, o);
    if (!out.length) { errors.push(`lief nicht: ${name}`); continue; }
    if (!sub) continue;
    const all = out.join('\n');
    const missing = [c.expected_output_contains, ...(c.expect_task_contains ?? [])].filter((t) => t !== undefined && !all.includes(t));
    if (missing.length) errors.push(`${name} ohne ${JSON.stringify(missing)}: ${all.slice(0, 400)}`);
    if (c.expected_output_not_contains && (!all || all.includes(c.expected_output_not_contains))) errors.push(`${name} leer oder mit „${c.expected_output_not_contains}“`);
  }
  for (const node of [c.expected_not_node, c.forbid_node, ...(c.expected_not_ran ?? []).map((n) => inSub(c, n))]) if (node !== undefined && ran(node)) errors.push(`lief, darf aber nicht: ${node}`);
  for (const [node, times] of Object.entries(c.expected_node_runs ?? {})) if (outputs(node, o).length !== times) errors.push(`${node} lief ${outputs(node, o).length}-mal, erwartet ${times}`);
  return errors;
}

export function checkRoute(c: IngressCase, o: Observed): string[] {
  const called = [...new Set(o.runs.map((r) => r.name).filter((name) => name !== 'orchestrator'))].join(', ');
  const mine = o.calls.filter((x) => inChat(x, o.chat)).map((x) => x.method);
  const [draft, answer] = [mine.lastIndexOf('sendMessageDraft'), mine.indexOf('sendMessage')];
  return [
    ...(called === (c.expected_route ?? '') ? [] : [`gerufen: ${called || 'niemand'}, erwartet ${c.expected_route ?? 'niemand'}`]),
    ...(draft >= 0 && draft < answer ? [] : [`Denk-Anzeige endet nicht vor der Antwort: ${mine.join(', ') || 'nichts gesendet'}`]),
    ...(!c.followup_agent || o.models[0]?.system.split('\n').includes(`followup_agent: ${c.followup_agent}`) ? [] : [`der Verteiler sah die Folge-Bindung an ${c.followup_agent} nicht`]),
  ];
}

// Entspricht „Ausführung war erfolgreich“ in n8n: Ein Fehler in einem Lauf darunter ist abgefangen und zählt nicht.
function checkStatus(c: IngressCase, o: Observed, troubles: readonly string[]): string[] {
  const codes = [...o.runs.filter((r) => !r.parent_run_id).flatMap((r) => [...r.steps.filter((s) => s.kind === 'error' && s.name !== 'refused').map((s) => `${r.name}: ${s.code}`), ...(r.state === 'failed' ? [`${r.name}: ${r.error_code}`] : [])]), ...troubles];
  if (c.expected_status !== 'error') return codes.length ? [`Fehler im Lauf: ${[...new Set(codes)].join(', ')}`] : [];
  const want = (c.expected_error?.contains ?? '').toLowerCase().replaceAll(' ', '_');
  return codes.some((code) => code.includes(want)) ? [] : [`erwarteter Fehler ${want} fehlt: ${codes.join(', ') || 'keiner'}`];
}

// ---- Kleine Attrappen ---------------------------------------------------------------------------------------------------
async function serve(handler: RequestListener): Promise<{ url: string; stop(): void }> {
  const server = createServer(handler);
  await new Promise<void>((resolve) => { server.listen(0, '127.0.0.1', resolve); });
  server.unref();
  return { url: `http://127.0.0.1:${(server.address() as AddressInfo).port}`, stop() { server.closeAllConnections(); server.close(); } };
}

// Die gemeinsamen Drehbücher der Modell-Attrappe rufen einen Agenten so, wie n8n ihn anbietet: mit Unterstrich am Namen und einem Feld task,
// das n8n verwirft. Der Kern bietet das Werkzeug ohne beides an; hier wird übersetzt.
// lastTurnOnly: Die Attrappe sieht nur den laufenden Zug. Sie zählt Aufrufe und Stichworte der Vorgeschichte mit und riefe sonst niemanden mehr.
const n8nNames = (target: string, lastTurnOnly: () => boolean) => serve(async (req, res) => {
  let asked = await readAll(req);
  if (asked && lastTurnOnly()) {
    const { messages = [], ...rest } = JSON.parse(asked) as { messages?: Message[] };
    const from = messages.findLastIndex((x) => x.role === 'user' && (typeof x.content === 'string' || x.content.some((b) => b.type === 'text')));
    asked = JSON.stringify({ ...rest, messages: messages.slice(Math.max(from, 0)) });
  }
  const body = asked.replace(/("name":"Call_agent_\w+)"/g, '$1_"');
  const r = await fetch(`${target}${req.url}`, { method: req.method, ...(body ? { body } : {}) }).catch(() => null);
  if (!r) { res.destroy(); return; }
  let agentCall = false;
  const lines = (await r.text()).split('\n').map((line) => {
    if (!line.startsWith('data: ')) return line;
    const event = JSON.parse(line.slice(6)) as { content_block?: { name?: string }; delta?: { partial_json?: string } };
    if (event.content_block) {
      agentCall = event.content_block.name?.startsWith('Call_agent_') === true;
      if (agentCall) event.content_block.name = event.content_block.name!.replace(/_$/, '');
    }
    if (agentCall && event.delta?.partial_json) event.delta.partial_json = '{}';
    return `data: ${JSON.stringify(event)}`;
  });
  res.writeHead(r.status, { 'content-type': r.headers.get('content-type') ?? 'text/plain' }).end(lines.join('\n'));
});

// ---- Der laufende Dienst --------------------------------------------------------------------------------------------------
export interface IngressBench { run(c: IngressCase): Promise<string[]>; stop(): Promise<void> }

export async function startIngress(): Promise<IngressBench> {
  const { db, admin, drop } = await freshDb();
  const installed = new Set(readdirSync(PACKAGES).filter((p) => existsSync(join(PACKAGES, p, 'manifest.json'))));
  await caseHousehold(db, admin, PACKAGES);
  await seedManifests(admin);
  const schemas = (await admin.many<{ s: string }>("SELECT table_schema AS s FROM information_schema.tables WHERE table_name = 'onboarding_state' AND table_schema <> 'agent'")).map((r) => r.s);
  for (const s of schemas) await admin.many(`UPDATE ${s}.onboarding_state SET status = 'completed'`);

  const setPerson = async (id: string, facts: JsonObject): Promise<void> => {
    await admin.many(`UPDATE agent.core_contexts SET metadata = jsonb_set(metadata, '{facts,persons}', (
      SELECT jsonb_agg(CASE WHEN p->>'person_id' = $1 THEN jsonb_strip_nulls(p || $2::jsonb) ELSE p END) FROM jsonb_array_elements(metadata #> '{facts,persons}') p)) WHERE name = 'family'`, [id, JSON.stringify(facts)]);
  };
  const personFact = async (id: string, field: string): Promise<string> =>
    (await admin.one<{ v: string | null }>("SELECT p->>$2 AS v FROM agent.core_contexts c, jsonb_array_elements(c.metadata #> '{facts,persons}') p WHERE c.name = 'family' AND p->>'person_id' = $1", [id, field]))?.v ?? '';
  await setPerson('lena', { telegram_user_id: LENA, language: 'en' });

  const m = await mocks();
  let lastTurnOnly = false;
  const names = await n8nNames(m.modelUrl, () => lastTurnOnly);
  const model = await startRecorder(names.url);
  let painting = true;
  const painter = await serve((_req, res) => { res.writeHead(painting ? 200 : 503, { 'content-type': 'image/png' }).end(Buffer.from('89504e470d0a1a0a', 'hex')); });

  const { log, rows } = collectLog();
  const view = manifestView({ packagesDir: PACKAGES, installed });
  const finishes: Finish[] = [];
  let finishing = 0;
  // Für die Nachschau hinter dem Knopf „Erledigt“.
  const probe = makeModel({ baseUrl: model.url, apiKey: 'test-fake-key', keepAliveHours: 0 }, { db, log });
  const tg = makeTelegram({ baseUrl: m.tgUrl, token: 'test-fake-bot' }, { log, quiet: async () => true });
  const sendSticker = stickerSender({ tg, log });
  // An Telegram geht nur das Bild; welches es war, sagt der angeforderte Name.
  const stickers: string[] = [];
  const sticker = (chatId: string, name: string): Promise<void> => { stickers.push(name); return sendSticker(chatId, name); };
  const parts: IngressParts = {
    manifests: view, routes: coreRoutes({ db, tg, log, model: probe, ...textAccess(db.as('host')) }), sticker,
    async finishTurn(turn, o, x, d) {
      const from = m.tgCalls().length;
      finishing++;
      try { await finishTurn(turn, o, x, d); } finally {
        finishes.push({ runId: x.runId, turn, result: o, calls: m.tgCalls().slice(from) });
        finishing--;
      }
    },
  };
  // Die Abschrift bei Google spielt die Modell-Attrappe.
  const net = makeHttp({ allow: [painter.url, m.modelUrl] }, { log });
  const http: HttpClient = { request: (req) => net.request({ ...req, url: req.url.replace('https://generativelanguage.googleapis.com', m.modelUrl) }) };
  const k: KernUnderTest = await kern({ db, http, googleApiKey: 'test-fake-g', packagesDir: PACKAGES, mocks: { ...m, modelUrl: model.url }, log, ownerChatId: CASE_OWNER, cardUrl: painter.url, ingress: parts });
  // Bringt ein Test seine Teile selbst mit, baut der Dienst keinen Verteiler. Agenten, die es im Kern noch nicht gibt, lässt der Lader weg.
  if (!k.registry.agents.has('orchestrator')) {
    const built = await loadRegistry({ packagesDir: PACKAGES, installed, log, built: [{ package: 'core', audience: 'all', def: routerAgent(view) }] });
    (k.registry.agents as Map<string, LoadedAgent>).set('orchestrator', built.agents.get('orchestrator')!);
  }

  // Vor- und Nachbereitung der Verteiler-Fälle wie bei den Fällen der Agenten.
  const stage = kernDeps({ kern: k, db, admin, mocks: m, scenarios: [] });

  // ---- Senden und warten ----
  let updateId = 1000;
  const mark = { calls: 0, stickers: 0, rows: 0, models: 0, finishes: 0, since: new Date(0), data: '', tapper: 0 };
  const calls = (): TgCall[] => {
    const names = stickers.slice(mark.stickers);
    return m.tgCalls().slice(mark.calls).filter((c) => c.method !== 'getUpdates').map((c) => (c.method === 'sendSticker' ? { ...c, body: { ...c.body, name: names.shift() ?? '' } } : c));
  };
  async function begin(): Promise<void> {
    mark.calls = m.tgCalls().length; mark.stickers = stickers.length; mark.rows = rows.length; mark.models = model.calls.length; mark.finishes = finishes.length; mark.data = ''; mark.tapper = 0;
    mark.since = (await admin.one<{ t: Date }>('SELECT clock_timestamp() AS t'))!.t;
  }
  const person = (id: number, more: JsonObject = {}) => ({ id, is_bot: false, first_name: 'IngressTest', ...more });
  const chatOf = (id: number) => ({ id, type: id < 0 ? 'group' : 'private' });
  const message = (chat: number, from: number, body: Partial<TgMessage>, more?: JsonObject): TgUpdate => {
    const id = ++updateId;
    return { update_id: id, message: { message_id: id, date: Math.floor(Date.now() / 1000), chat: chatOf(chat), from: person(from, more), ...body } };
  };
  const callback = (chat: number, from: number, data: string, caption?: string): TgUpdate => {
    const { update_id: id, message: shownIn } = message(chat, CASE_OWNER, caption ? { caption } : { text: 'knock notice' });
    return { update_id: id, callback_query: { id: `cb${id}`, data, from: person(from, { first_name: 'OwnerTap' }), message: { ...shownIn!, reply_markup: { inline_keyboard: [[{ text: 'Tap', callback_data: data }]] } } } };
  };

  // Ruhe: jedes Update ist verworfen oder abgeschlossen, auch ein nach der KI-Pause zurückgelegtes, kein Lauf rechnet, und an Telegram kommt nichts mehr nach.
  async function settle(ids: number[], waitMs = WAIT_MS): Promise<void> {
    await until(async () => {
      const dropped = rows.slice(mark.rows).filter((r) => r.event === 'ingress_step' && /^(filtered|ack_group)$/.test(String(r.fields.step)) && ids.includes(Number(r.fields.update_id))).length;
      const s = await admin.one<{ done: number; busy: number }>(`SELECT (SELECT count(*)::int FROM agent.tg_updates WHERE update_id = ANY($1::bigint[]) AND state = 'done') AS done,
        (SELECT count(*)::int FROM agent.runs WHERE state = 'running' OR (turn IS NOT NULL AND state <> 'waiting')) + (SELECT count(*)::int FROM agent.tg_updates WHERE state <> 'done') AS busy`, [ids]);
      return s!.done + dropped >= new Set(ids).size && s!.busy === 0 && finishing === 0;
    }, 'Ruhe nach dem Update', waitMs);
    for (let seen = -1; seen !== m.tgCalls().length;) { seen = m.tgCalls().length; await sleep(50); }
  }
  async function send(updates: TgUpdate[], waitMs?: number): Promise<void> {
    for (const u of updates) await m.tgPush(u);
    await settle(updates.map((u) => u.update_id), waitMs);
  }
  const say = (chat: number, body: string): Promise<void> => send([message(chat, chat, { text: body })]);
  const tap = (chat: number, from: number, data: string, caption?: string): Promise<void> => { Object.assign(mark, { data, tapper: from }); return send([callback(chat, from, data, caption)]); };

  async function observe(chat: number): Promise<Observed> {
    const finished = finishes.slice(mark.finishes);
    const runs = await admin.many<SeenRun>(`SELECT r.run_id, r.parent_run_id, r.name, r.chat_id, r.state, r.error_code, r.task, r.turn IS NULL AS answered,
        COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', s.kind, 'name', s.name, 'ref', s.ref, 'ok', s.ok, 'code', s.code, 'content', s.content) ORDER BY s.seq) FROM agent.run_steps s WHERE s.run_id = r.run_id), '[]') AS steps
      FROM agent.runs r WHERE r.kind = 'agent' AND r.started_at >= $1 ORDER BY r.started_at`, [mark.since]);
    const memory = await admin.one<{ there: boolean }>("SELECT to_regclass('agent.orchestrator_chat_memory') IS NOT NULL AS there");
    return {
      chat: String(mark.tapper || chat), owner: String(CASE_OWNER), data: mark.data, runs, finished, calls: calls(),
      steps: rows.slice(mark.rows).filter((r) => r.event === 'ingress_step').map((r) => ({ update_id: Number(r.fields.update_id), step: String(r.fields.step) })),
      models: model.calls.slice(mark.models).filter((c) => c.path.startsWith('/v1/messages')).map(({ body }) => ({
        system: typeof body.system === 'string' ? body.system : ((body.system ?? []) as { text?: string }[]).map((b) => b.text ?? '').join('\n'),
        tools: ((body.tools ?? []) as { name: string }[]).map((t) => t.name) })),
      reactions: (await admin.many<{ r: JsonObject }>('SELECT to_jsonb(l) AS r FROM agent.reaction_log l WHERE created_at >= $1', [mark.since])).map((r) => r.r),
      followup: (await admin.one<{ agent: string }>('SELECT agent FROM agent.dispatch_followup WHERE chat_id = $1', [String(chat)]))?.agent ?? null,
      routerMemory: memory?.there ? (await admin.one<{ c: string }>("SELECT message->>'content' AS c FROM agent.orchestrator_chat_memory WHERE session_id = $1 AND message->>'type' = 'ai' ORDER BY id DESC LIMIT 1", [String(chat)]))?.c ?? null : null,
    };
  }
  const troubles = (): string[] => rows.slice(mark.rows).filter((r) => r.event === 'ingress_error').map((r) => `${String(r.fields.where)}: ${String(r.fields.code)}`);

  async function checkSql(sql: string | undefined, diag?: string): Promise<string[]> {
    if (!sql) return [];
    // Werkzeug-Namen im Gedächtnis wie in n8nNames: dort mit Unterstrich am Ende.
    const value = Object.values((await admin.many(sql.replace(/;\s*$/, '').replace(/(Call_agent_[a-z_]+)_(?=true|')/g, '$1')))[0] ?? {})[0];
    return value === true || value === 't' ? [] : [`check_sql ergab ${String(value)}: ${sql.slice(0, 200)}${diag ? ` (${JSON.stringify(await admin.many(diag))})` : ''}`];
  }
  const forget = (chat: number) => runSql(db, `DO $$ DECLARE t text; BEGIN FOR t IN SELECT table_name FROM information_schema.tables WHERE table_schema = 'agent' AND table_name LIKE '%\\_chat\\_memory' LOOP
    EXECUTE format('DELETE FROM agent.%I WHERE session_id = ''${chat}''', t); END LOOP; END $$`);

  // ---- Arten von Fällen ----
  async function judge(c: IngressCase, chat: number): Promise<string[]> {
    const o = await observe(chat);
    const next = c.expect_next_button ? await admin.one<{ d: string | null }>("SELECT core.fn_get_next_step(jsonb_build_object('chat_id', $1::text, 'order', $2::jsonb, 'plan_order', $3::jsonb))->>'data' AS d", [String(chat), JSON.stringify(view.nextStepOrder), JSON.stringify(view.planOrder)]) : null;
    return [
      ...checkNodes(c, o), ...checkStatus(c, o, c.fail_tg ? [] : troubles()), ...checkSends(c, o.calls, next?.d ?? null), ...(await checkSql(c.check_sql, c.diag_sql)),
      ...(c.expect_system_tail && !o.models.some((x) => x.system.includes(c.expect_system_tail!)) ? [`System-Prompt ohne „${c.expect_system_tail}“`] : []),
      ...(c.expect_router_memory && o.routerMemory !== c.expect_router_memory ? [`Gedächtnis des Verteilers: „${o.routerMemory}“`] : []),
    ];
  }

  async function nodeRan(c: IngressCase, chat: number, from: number): Promise<string[]> {
    if (c.hitl_pending) {
      const { chat: lockChat = chat, expired, own_card: own = true } = c.hitl_pending;
      await admin.many(`INSERT INTO agent.hitl_pending (chat_id, execution_id, own_card, opened_at, expires_at) VALUES ($1, $2, $3, now() - $4::interval, now() + $5::interval)`,
        [lockChat, `ingress-${c.id}`, own, expired ? '30 minutes' : '0', expired ? '-1 minute' : '15 minutes']);
    }
    for (const b of c.before ?? []) {
      const at = b.chat_id ?? chat;
      if (at !== chat) await forget(at);
      const from = m.tgCalls().length;
      await say(at, b.text);
      if (troubles().length) return [`früherer Zug scheiterte: ${troubles().join(', ')}`];
      const said = m.tgCalls().slice(from).filter((x) => x.method === 'sendMessage' && inChat(x, at));
      if (b.answer && said.filter((x) => String(x.body.text).includes(b.answer!)).length !== 1) return [`früherer Zug: nicht genau eine Antwort „${b.answer}“: ${shown(said)}`];
    }
    await begin();
    if (c.fail_tg) await m.tgSwitch('fail', Object.fromEntries(Object.entries(c.fail_tg).map(([key, v]) => [key, v === true ? 1 : String(v)])));
    try {
      if (c.update === 'callback') await tap(chat, from, c.callback_data!, c.callback_caption);
      else {
        const voice = c.voice_file_id ? { voice: { file_id: c.voice_file_id, file_unique_id: 'ingress', duration: 2, mime_type: 'audio/ogg' } } : null;
        await send([message(chat, from, voice ?? c.message_extra ?? { text: c.text ?? '' }, { ...(c.from_is_bot ? { is_bot: true } : {}) })]);
      }
    } finally { if (c.fail_tg) await m.tgSwitch('fail', { method: String(c.fail_tg.method), off: 1 }); }
    return judge(c, chat);
  }

  // Zeilen wie im Betrieb: Name des Werkzeugs mit Unterstrich, denn so sucht ihn agent.fn_set_router_handover_turn.
  async function writeRouterHistory(turns: readonly RouterTurn[]): Promise<void> {
    const chat = String(CASE_OWNER);
    const add = async (fn: `agent.fn_${string}`, p: JsonObject): Promise<void> => {
      if ((await admin.fn<{ recorded?: boolean }>(fn, { chat_id: chat, ...p })).recorded !== true) throw new Error(`${fn}: nicht eingetragen`);
    };
    for (const [i, t] of turns.entries()) {
      if (t.button) { await add('agent.fn_set_router_button_turn', { agent: t.agent, output: t.output }); continue; }
      const call = { id: `toolu_test_router_history_${i}`, tool: `Call_${t.agent.replace('.', '_')}_`, input: { input: t.human! }, result: [{ output: t.output }], ok: true };
      await admin.fn('agent.fn_memory_append', { memory: 'orchestrator', session: chat, user: t.human!, assistant: 'NOFRAME', steps: [call] });
      if (t.handover) await add('agent.fn_set_router_handover_turn', { ...t.handover, from_agent: t.agent, from_output: t.output, raw: 'NOFRAME' });
    }
  }

  async function route(c: IngressCase, chat: number): Promise<string[]> {
    const turns = c.router_history ?? [];
    await writeRouterHistory(turns);
    // Leer löscht die Bindung, die ein früherer Fall diesem Chat hinterließ.
    await admin.fn('agent.fn_set_dispatch_followup', { chat_id: String(chat), agent: c.followup_agent ?? '' });
    await begin();
    lastTurnOnly = turns.length > 0;
    // Den Auftrag mit der Datei-Marke baut der Eingang; er muss dem des Falls gleichen.
    const [, file_id, ext] = /\[attachment file_id=(\S+) type=document ext=(\w+)\]$/.exec(c.text!) ?? [];
    try { await send([message(chat, chat, file_id ? { document: { file_id, file_name: `beleg.${ext}` } } : { text: c.text! })]); } finally { lastTurnOnly = false; }
    const heard = new Set(leaves(model.calls[mark.models]?.body.messages));
    const missing = turns.flatMap((t) => [t.output, ...(t.handover ? [t.handover.output] : [])]).filter((said) => !heard.has(said));
    const o = await observe(chat);
    const task = o.runs.find((r) => !r.parent_run_id)?.task;
    return [...await judge(c, chat), ...checkRoute(c, o), ...(!file_id || task === c.text ? [] : [`Auftrag an den Verteiler: „${task}“`]), ...missing.map((said) => `der Verteiler sah nicht: „${said}“`)];
  }

  // Feste Knöpfe: Vorzustand, Tipp, Wirkung in der Datenbank.
  async function button(c: IngressCase): Promise<string[]> {
    const cronValue = async () => (await admin.one<{ value: string }>("SELECT value FROM core.config WHERE category = 'cron_enable' AND key = $1", [c.cron_key]))?.value;
    const wrong = (what: string, got: unknown, want: unknown): string[] => (got === want ? [] : [`${what}: ${String(got)}, erwartet ${String(want)}`]);
    const press = async (from: number, data: string, node: string, more: Partial<IngressCase> = {}): Promise<string[]> => {
      await begin();
      await tap(from, from, data);
      return judge({ ...c, chat_id: from, expect_node: node, ...more }, from);
    };
    if (c.cron_key) {
      await admin.many(`INSERT INTO core.config (package, category, key, value) VALUES ('core', 'cron_enable', $1, $2) ON CONFLICT (category, key) DO UPDATE SET value = EXCLUDED.value`, [c.cron_key, String(c.action !== 'cron_on')]);
    }
    switch (c.action) {
      case 'cron_on': case 'cron_off':
        return [...await press(CASE_OWNER, `${c.action}:${c.cron_key}`, `Run ${c.action.replace('_', ' ')}`), ...wrong('Schalter', await cronValue(), String(c.action === 'cron_on'))];
      case 'block': case 'unblock': {
        await admin.many('DELETE FROM agent.access_blocks WHERE telegram_user_id = $1', [c.target_uid]);
        if (c.action === 'unblock') await admin.many('INSERT INTO agent.access_blocks (telegram_user_id) VALUES ($1)', [c.target_uid]);
        const errors = await press(CASE_OWNER, `${c.action}:${c.target_uid}`, `Run ${c.action} knocker`);
        const { n } = (await admin.one<{ n: number }>('SELECT count(*)::int AS n FROM agent.access_blocks WHERE telegram_user_id = $1', [c.target_uid]))!;
        return [...errors, ...wrong('Sperren', n, c.action === 'block' ? 1 : 0)];
      }
      case 'job_feedback': {
        const row = await admin.one<{ id: number }>(`INSERT INTO career.job_matches (source, external_id, person_id, title, score) VALUES ('bundesagentur', 'RI_JOB_FEEDBACK', agent.fn_owner_person_id(), 'RI Data Analyst', 3) RETURNING id`);
        const errors = await press(CASE_OWNER, `job:up:${row!.id}`, 'Dispatch callback');
        return [...errors, ...wrong('Stelle', (await admin.one<{ status: string }>('SELECT status FROM career.job_matches WHERE id = $1', [row!.id]))?.status, 'interested')];
      }
      case 'member_route': {
        if (c.lang_person) await setPerson(c.lang_person, { language: c.lang_before! });
        const errors = await press(c.sender_uid!, c.callback_data!, c.expect_node!);
        if (c.cron_key) errors.push(...wrong('Schalter', await cronValue(), 'true'));
        if (c.lang_person) {
          errors.push(...wrong('Sprache', await personFact(c.lang_person, 'language'), c.expect_lang));
          await setPerson(c.lang_person, { language: c.lang_person === 'lena' ? 'en' : 'de' });
        }
        if (c.persona_person) errors.push(...wrong('Charakter', (await personFact(c.persona_person, 'persona')).replace('neutral', ''), c.expect_persona));
        return errors;
      }
      default: throw new Error(`Aktion ${c.action} gibt es nicht`);
    }
  }

  const cardFor = (chat: number) => lastCard(calls(), chat);
  // Tipp auf die Karte; weiter geht es, sobald der Lauf nicht mehr auf genau diese Karte wartet.
  async function answer(chat: number, token: string, choice: string): Promise<void> {
    await tap(chat, chat, `hitl:${token}:${choice}`);
    await until(async () => !(await admin.many("SELECT 1 AS x FROM agent.runs WHERE state = 'waiting' AND card_token = $1", [token])).length, 'Karte beantwortet');
    await settle([]);
  }

  async function hitl(c: IngressCase, chat: number, from: number): Promise<string[]> {
    const errors: string[] = [];
    if (c.probe_entry_open) {
      await admin.many(`INSERT INTO agent.handoff_tasks (id, domain, package, person_id, section_key, kind, text, status, claimed_at)
        SELECT 990092, domain, package, core.fn_handoff_person($1), 'wealth_building', 'other', '__E2E__ Probe in Arbeit', 'working', now() FROM core.advisors WHERE handoff_check_fn IS NOT NULL ORDER BY domain LIMIT 1`, [String(chat)]);
    }
    await begin();
    if (c.update === 'callback') await tap(chat, from, c.callback_data!); else await say(chat, c.text!);
    if (c.owner_lang) await setPerson('owner', { language: 'de' });
    const card = cardFor(chat);
    if (!card) return ['keine Karte', `gesendet: ${shown(calls())}`, ...troubles()];
    const method = calls().find((x) => buttons(x).some((b) => b.startsWith(`hitl:${card.token}:`)))!.method;
    if (method !== (c.card_picture ? 'sendPhoto' : 'sendMessage')) errors.push(`Karte kam als ${method}`);
    if (!(await admin.many('SELECT 1 AS x FROM agent.hitl_pending WHERE chat_id = $1', [chat])).length) errors.push('keine Karten-Sperre');
    const started = { ...mark };

    if (c.probe_card_open) {
      await begin();
      await say(chat, c.probe_card_open);
      const o = await observe(chat);
      errors.push(...checkNodes({ ...c, expected_node: 'Reply card open', expected_not_node: 'Orchestrator agent' }, o));
      if (!o.calls.some((x) => !keyboard(x) && x.body.text === text(c.expect_probe_text!))) errors.push(`Hinweis zur offenen Karte fehlt: ${shown(o.calls)}`);
      await admin.many('DELETE FROM agent.handoff_tasks WHERE id = 990092');
    }

    const before = m.tgCalls().length;
    await answer(chat, card.token, c.gate_decision === 'approve' ? 'a' : c.gate_decision === 'adjust' ? 'e' : 'd');
    Object.assign(mark, started);
    errors.push(...await judge(c, chat));
    const { runs } = await observe(chat);
    const left = m.tgCalls().slice(before).findLast((x) => /^editMessage/.test(x.method) && Number(x.body.message_id) === card.messageId);
    if (!left || keyboard(left)?.length) errors.push('die beantwortete Karte behielt ihre Knöpfe');
    if (c.expect_task_verbatim && !runs.some((r) => r.parent_run_id && r.task === c.text)) errors.push('der Fach-Agent bekam nicht die wörtliche Nachricht');
    if ((await admin.many('SELECT 1 AS x FROM agent.hitl_pending WHERE chat_id = $1', [chat])).length && !cardFor(chat)) errors.push('Karten-Sperre blieb liegen');
    const answers = m.tgCalls().slice(before).filter((x) => x.method === 'sendMessage' && !keyboard(x));
    if (c.expect_answer && answers.filter((x) => String(x.body.text).includes(c.expect_answer!)).length !== 1) errors.push(`nicht genau eine Antwort „${c.expect_answer}“: ${shown(answers)}`);
    if (c.expect_repeat_block) {
      const cards = new Set(calls().flatMap(buttons).filter((b) => b.startsWith('hitl:')).map((b) => b.split(':')[1]));
      const results = runs.flatMap((r) => r.steps).filter((s) => s.kind === 'tool' && !s.name?.startsWith('Call_agent_')).map((s) => JSON.stringify(s.content?.result ?? null));
      if (cards.size !== 1 || results.length !== 2 || !results[1]!.includes('no new card was sent')) errors.push(`Wiederholung nicht gesperrt: ${cards.size} Karten, Ergebnisse ${results.join(' ')}`);
      if (!answers.length) errors.push('keine Antwort nach der Sperre');
      await forget(chat);
      await begin();
      await say(chat, c.text!);
      const second = cardFor(chat);
      if (!second) errors.push('die nächste Nachricht bekam keine Karte');
      else { await answer(chat, second.token, 'd'); errors.push(...troubles()); }
    }
    return errors;
  }

  async function burst(c: IngressCase, chat: number, from: number): Promise<string[]> {
    const updates: TgUpdate[] = [];
    const date = Math.floor(Date.now() / 1000);
    for (const u of c.updates!) {
      if (u.same_as !== undefined) { updates.push(updates[u.same_as]!); continue; }
      const body: Partial<TgMessage> = u.type === 'text' ? { text: u.text } : u.type === 'photo' ? { photo: [{ file_id: `${u.file_id}_s`, width: 90 }, { file_id: u.file_id!, width: 1280 }] }
        : { document: { file_id: u.file_id!, file_name: u.file_name ?? 'beleg.pdf' } };
      updates.push(message(chat, u.from_uid ?? from, { ...body, date, ...(u.caption ? { caption: u.caption } : {}), ...(u.forward ? { forward_origin: { type: 'hidden_user', sender_user_name: 'Bank', date: date - 3600 } } : {}) }));
    }
    await begin();
    await send(updates);
    const o = await observe(chat);
    const errors = checkStatus(c, o, troubles());
    const processed = outputs('Trigger normalize', o).length;
    if (processed !== c.expect_processed) errors.push(`${processed} Bündel, erwartet ${c.expect_processed}`);
    const together = outputs(c.together_node ?? 'Trigger normalize', o);
    if (c.expect_together && !together.some((t) => c.expect_together!.every((x) => t.includes(x)) && !(c.forbid_together ?? []).some((x) => t.includes(x)))) errors.push(`nicht zusammen: ${JSON.stringify(together)}`);
    return errors;
  }

  const upstream = async (query: string): Promise<void> => { await (await fetch(`${m.modelUrl}/__upstream_error?${query}`)).text(); };
  async function llmPause(c: IngressCase): Promise<string[]> {
    const who = { owner: CASE_OWNER, member: LENA };
    const errors: string[] = [];
    const clear = 'DELETE FROM agent.llm_held_messages; DELETE FROM core.llm_incidents;';
    await runSql(db, clear);
    await upstream(`name=${c.fixture}`);
    try {
      for (const [i, s] of c.steps!.entries()) {
        await begin();
        if (s.recover) { await upstream('off=1'); continue; }
        const waitMs = (s.timeout_s ?? 60) * 1000;
        if (s.send) {
          await forget(who[s.send]);
          await send([message(who[s.send], who[s.send], { text: s.text! })], waitMs);
        } else {
          const incident = await admin.one<{ id: number }>('SELECT id FROM core.llm_incidents ORDER BY (closed_at IS NULL) DESC, id DESC LIMIT 1');
          await tap(who[s.tap!], who[s.tap!], `llm:${s.action}:${incident?.id}`);
        }
        const said = calls().filter((x) => x.method === 'sendMessage');
        const found = said.some((x) => leaves(x.body).join('\n').includes('Bad request')) ? ['roher Fehlertext'] : [];
        for (const role of ['owner', 'member'] as const) {
          const e = s.expect?.[role];
          if (!e) continue;
          const mine = said.filter((x) => inChat(x, who[role]));
          if (e.none && mine.length) found.push(`${role} bekam eine Nachricht: ${shown(mine)}`);
          found.push(...checkTexts(mine, e.texts, e.forbid));
          const got = mine.flatMap(buttons).map((b) => b.replace(/:\d+$/, '')).sort().join();
          if (e.buttons && got !== [...e.buttons].sort().join()) found.push(`${role}: Knöpfe ${got}, erwartet ${e.buttons.join()}`);
        }
        found.push(...await checkSql(s.check_sql));
        if (found.length) { errors.push(...found.map((f) => `Schritt ${i + 1}: ${f}`)); break; }
      }
    } finally { await upstream('off=1'); await runSql(db, clear); }
    return errors;
  }

  async function pairingLanguage(c: IngressCase, from: number): Promise<string[]> {
    const challenge = `RIP${updateId}LANG`;
    await runSql(db, `DELETE FROM agent.pairing_state WHERE person_id = '${c.person_id}';
      SELECT agent.fn_set_context_facts('${JSON.stringify({ context_name: 'family', facts: { persons: [{ person_id: c.person_id, first_name: c.first_name, last_name: 'Ingress', role: 'partner', birth_date: '1990-01-01' }] } })}');`);
    await setPerson(c.person_id!, { telegram_user_id: null, language: null });
    await admin.many('SELECT agent.fn_arm_pairing_challenge($1::jsonb) AS r', [JSON.stringify({ role: 'partner', challenge, person_id: c.person_id })]);
    await begin();
    await send([message(from, from, { text: `/start ${challenge}` }, { language_code: c.language_code! })]);
    const row = await admin.one<{ id: number; language_hint: string | null }>('SELECT id, language_hint FROM agent.pairing_state WHERE challenge = $1', [challenge]);
    if (row?.language_hint !== c.expect_hint) return [`Sprach-Vorschlag ${row?.language_hint}, erwartet ${c.expect_hint}`];
    await begin();
    await tap(CASE_OWNER, CASE_OWNER, `confirm:${row!.id}`);
    const language = await personFact(c.person_id!, 'language');
    return [...await judge({ ...c, expected_node: 'Send member language picker' }, from), ...(language ? [`Sprache still gesetzt: ${language}`] : [])];
  }

  async function sequence(c: IngressCase, chat: number, from: number): Promise<string[]> {
    for (const [i, s] of c.steps!.entries()) {
      await forget(chat);
      await begin();
      if (s.doc) await send([message(chat, from, { document: { file_id: s.doc, file_name: 'beleg.pdf' }, caption: s.caption })]);
      else {
        const data = Object.values((await admin.many(s.tap_sql!.replace(/;\s*$/, '')))[0] ?? {})[0];
        if (!data) return [`Schritt ${i + 1}: tap_sql ohne Knopf-Daten`];
        await tap(chat, from, String(data));
      }
      const errors = [...checkStatus(c, await observe(chat), troubles()), ...(s.expect_toast ? checkTexts(calls().filter((x) => x.method === 'answerCallbackQuery'), [s.expect_toast]) : []), ...await checkSql(s.check_sql)];
      if (errors.length) return errors.map((e) => `Schritt ${i + 1}: ${e}`);
    }
    return [];
  }

  async function play(c: IngressCase): Promise<string[]> {
    const chat = c.chat_id ?? CASE_OWNER;
    const from = c.from_uid ?? chat;
    switch (c.kind) {
      case 'node_ran': return nodeRan(c, chat, from);
      case 'callback': return button(c);
      case 'hitl': return hitl(c, chat, from);
      case 'burst': return burst(c, chat, from);
      case 'llm_pause': return llmPause(c);
      case 'pairing_lang': return pairingLanguage(c, from);
      case 'sequence': return sequence(c, chat, from);
      case 'route': return route(c, chat);
      case 'knock': {
        await begin();
        await say(chat, c.text!);
        const o = await observe(chat);
        return [...(o.steps.some((s) => s.step === 'knock') ? [] : ['kein Klopfen']), ...(o.runs.length ? ['ein Fremder startete einen Lauf'] : []), ...checkStatus(c, o, troubles())];
      }
      default: throw new Error(`Art ${String(c.kind)} gibt es nicht`);
    }
  }

  return {
    async run(c) {
      const scripted = m.modelCalls().length;
      await forget(c.chat_id ?? CASE_OWNER);
      // Karten und wartende Läufe eines abgebrochenen Falls sperrten sonst den nächsten.
      await runSql(db, "DELETE FROM agent.hitl_pending; DELETE FROM agent.runs WHERE state = 'waiting'; DELETE FROM agent.hitl_cards; DELETE FROM agent.handoff_tasks WHERE id = 990092;");
      await admin.many('UPDATE agent.guide_onboarding_state SET status = $1', [c.onboarding ?? 'completed']);
      const [gap, quiet] = c.kind === 'burst' ? [1500, 1000] : [1, 1];
      await admin.many(`UPDATE core.config c SET value = x.value FROM (VALUES ('runtime', 'burst_gap_ms', $1), ('runtime', 'burst_quiet_ms', $2), ('cards', 'confirm_picture', $3)) x(category, key, value)
        WHERE (c.category, c.key) = (x.category, x.key)`, [String(gap), String(quiet), String(c.card_picture === true)]);
      painting = c.cards !== 'off';
      if (c.persona_person) await setPerson(c.persona_person, { persona: c.persona_before || null });
      if (c.owner_lang) await setPerson('owner', { language: c.owner_lang });
      if (c.as_child) await setPerson('lisa', { telegram_user_id: LISA, language: 'de' });
      const errors: string[] = [];
      await m.scenarios((c.scenarios ?? []) as unknown as JsonObject[]);
      try {
        if (c.kind === 'route') {
          await stage.prepare({ id: c.id, setup_sql: c.pre_sql, precondition_sql: c.precondition_sql, package_onboarding: c.package_onboarding });
          // prepare lässt nur dem Absender seine Kennung.
          await setPerson('lena', { telegram_user_id: LENA });
        } else if (c.pre_sql) await runSql(db, c.pre_sql);
        errors.push(...await play(c));
      } catch (err) { errors.push(`${(err as Error).message}; ${troubles().join(', ')}`); }
      try {
        // Wie im Treiber für n8n: Scheitert das Aufräumen eines Falls, ändert das sein Ergebnis nicht.
        if (c.kind === 'route') await stage.cleanup({ id: c.id, teardown_sql: c.post_sql });
        else if (c.post_sql) await runSql(db, c.post_sql).catch(() => {});
        if (c.persona_person) await setPerson(c.persona_person, { persona: null });
        if (c.owner_lang) await setPerson('owner', { language: 'de' });
        if (c.as_child) await setPerson('lisa', { telegram_user_id: null });
      } catch (err) { errors.push(`Aufräumen: ${(err as Error).message}`); }
      if (errors.length) errors.push(`Modell: ${m.modelCalls().slice(scripted).map((l) => String(l.decision)).join(', ') || 'nicht gefragt'}`);
      return errors;
    },
    async stop() {
      await k.stop({ waitMs: 0 });
      await probe.close();
      await model.stop();
      names.stop();
      painter.stop();
      await m.stop();
      await drop();
    },
  };
}
